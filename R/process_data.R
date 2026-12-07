# Build a per-car history from the weekly scrapes of each source:
#   Volvo Selekt  data/volvo_price_tracker.csv   (VolvoScraper.r)
#   Riddermark    data/riddermark_tracker.csv    (R/scrape_riddermark.R)
#
# Each source is processed on its own (own scrape dates, completeness check and
# car IDs) and the results are combined. Each car appears in every weekly scrape
# until it is sold. This script links those rows into one track per car:
#   - Rows with a listing_id are linked by that ID. Volvo rows have one from
#     2026-11-29 on; Riddermark rows always have one.
#   - Older Volvo rows have no ID and are linked by a fingerprint:
#       pass 1 (exact): model, model_year, engine_hk, color, description and mil identical
#       pass 2 (fuzzy): model, model_year, engine_hk, color identical and either
#         - same description, mileage up by at most MIL_PER_WEEK per week
#           (MIL_PER_WEEK_GAP if a complete scrape was missed) ("creep"), or
#         - description edited, mileage unchanged, and no conflicting trim level
#           (Core/Plus/Ultra/...) named ("desc_change").
#         A fuzzy link is made only when the row and the track are each other's
#         only candidate; otherwise the row is flagged ambiguous and starts a new car.
#   - The first rows with an ID are linked to the existing fingerprint tracks the
#     same way, so cars listed before the ID was captured keep their history.
# Price is never used for matching.
#
# Riddermark also gives each car's publication date and price at publication
# (published_at, initial_price). These set the listing date and first price, so
# time on market and price cuts are known even for cars listed before tracking.
#
# Outputs:
#   data/cars_history.csv     one row per car
#   data/car_observations.csv one row per car per scrape (raw rows + car_id)
#   data/scrape_dates.csv     one row per source and scrape date, incomplete scrapes flagged
#   data/match_report.md      counts for checking the matching logic

suppressPackageStartupMessages(library(tidyverse))

MAX_MISSED      <- 2     # complete scrapes a car may be absent and still be linked / count as active
MIL_PER_WEEK    <- 150   # max mileage increase per week for a "creep" link (1 mil = 10 km)...
MIL_PER_WEEK_GAP <- 10   # ...and when the car was missing from a complete scrape in between
# Thresholds were chosen by checking linked prices (not used for matching): links
# between consecutive scrapes were clean up to 150 mil/week, while links bridging
# a missed scrape above 10 mil/week, and description edits with any mileage change,
# often joined two different cars (trim level and price jumped).
INCOMPLETE_RATIO <- 0.5  # a model year's scrape is incomplete below this share of its neighbours' median
INCOMPLETE_MIN_REF <- 5  # ...only judged when the neighbours' median is at least this many cars

# path: raw CSV; prefix: car_id prefix (kept stable, the dashboard shows car IDs)
SOURCES <- tribble(
  ~source,        ~make,   ~path,                           ~prefix,
  "Volvo Selekt", "Volvo", "data/volvo_price_tracker.csv",  "car",
  "Riddermark",   "Tesla", "data/riddermark_tracker.csv",   "rb"
)

# Volvo renamed its electric models (XC40 Recharge -> EX40, C40 Recharge -> EC40);
# all cars here are electric, so "XC40" and "C40" are the same cars under older names.
# Matching still uses the listed model; the family is for grouping in the dashboard.
model_family <- function(make, model) {
  case_when(model %in% c("XC40", "XC40 Recharge", "EX40") ~ "EX40 / XC40",
            model %in% c("C40", "C40 Recharge", "EC40") ~ "EC40 / C40",
            make == "Tesla" ~ paste("Tesla", model),
            TRUE ~ model)
}

# Variant (powertrain version) in the maker's own naming, for comparing like with like.
# Tesla: named at the start of the description (Long Range / Performance / Standard Range).
# Volvo: descriptions are dealer free text ("M PerformUltraBlackE"), but each powertrain
#   has its own power output, so the variant follows from engine_hk (+-3 hk for the
#   small differences between model years, e.g. 238/237 hk, 252/251 hk):
#   EX40/EC40 231-238 Single Motor, 252 Single Motor Extended Range, 408 Twin Motor,
#   441 Twin Motor Performance; EX30 272 Single Motor (the 51 and 69 kWh versions both
#   have 272 hk, so Extended Range can't be told apart), 428 Twin Motor Performance;
#   EX90 408 Twin Motor, 517 Twin Motor Performance; ES90 333 Single Motor,
#   449 Twin Motor, 680 Twin Motor Performance. Other outputs give NA.
volvo_variants <- tribble(
  ~hk, ~volvo_variant,
  231, "Single Motor", 238, "Single Motor", 252, "Single Motor Extended Range",
  272, "Single Motor", 333, "Single Motor", 408, "Twin Motor", 449, "Twin Motor",
  428, "Twin Motor Performance", 441, "Twin Motor Performance",
  517, "Twin Motor Performance", 680, "Twin Motor Performance")
variant_of <- function(make, desc, engine_hk) {
  tesla <- str_to_title(str_extract(desc, regex("long range|performance|standard range|standard",
                                                 ignore_case = TRUE)))
  tesla <- recode(tesla, "Standard" = "Standard Range")
  nearest <- map_int(engine_hk, \(h) if (is.na(h)) NA_integer_ else which.min(abs(volvo_variants$hk - h)))
  volvo <- if_else(!is.na(nearest) & abs(volvo_variants$hk[coalesce(nearest, 1L)] - engine_hk) <= 3,
                   volvo_variants$volvo_variant[coalesce(nearest, 1L)], NA_character_)
  case_when(make == "Tesla" ~ tesla, make == "Volvo" ~ volvo)
}

# Trim level named in a free-text description (NA if none)
trim_of <- function(desc) {
  str_to_lower(str_extract(desc, regex("\\b(core|plus|ultra|ultimate|pro|start)\\b", ignore_case = TRUE)))
}

key_invariant <- c("model", "model_year", "engine_hk", "color")
key_exact     <- c(key_invariant, "description", "mil")

# Columns every source ends up with (missing ones are filled with NA)
std_cols <- list(listing_id = NA_character_, color = NA_character_, initial_price = NA_real_,
                 published_at = as.Date(NA), licenseplate = NA_character_,
                 location = NA_character_, battery_kwh = NA_real_, range_km = NA_real_)

# ---- Process one source ------------------------------------------------------
process_source <- function(source, make, path, prefix) {
  # guess_max = Inf: a column added later is NA in all early rows, and guessing from
  # those alone would read it as logical and drop its values
  raw <- read_csv(path, show_col_types = FALSE, guess_max = Inf, col_types = cols(
    listing_id = col_character(), scrape_date = col_date(), .default = col_guess()))
  for (col in names(std_cols)) if (!col %in% names(raw)) raw[[col]] <- std_cols[[col]]
  raw <- raw %>% mutate(listing_id = as.character(listing_id), color = as.character(color),
                        published_at = as.Date(published_at))
  n_raw <- nrow(raw)

  obs <- distinct(raw)
  n_exact_dups <- n_raw - nrow(obs)
  exact_dups_by_date <- raw %>% count(scrape_date, name = "rows") %>%
    left_join(count(obs, scrape_date, name = "kept"), by = "scrape_date") %>%
    mutate(removed = rows - kept) %>% filter(removed > 0)

  # A listing ID seen twice on one date (e.g. different price mid-scrape): keep one
  n_before <- nrow(obs)
  obs <- bind_rows(
    filter(obs, is.na(listing_id)),
    filter(obs, !is.na(listing_id)) %>% distinct(scrape_date, listing_id, .keep_all = TRUE)
  )
  n_id_dups <- n_before - nrow(obs)

  dates <- sort(unique(obs$scrape_date))
  obs <- obs %>%
    mutate(date_idx = match(scrape_date, dates)) %>%
    arrange(date_idx, model_year, model, price) %>%
    mutate(obs_id = row_number(), car_id = NA_character_,
           match_method = NA_character_, ambiguous = FALSE)

  # ---- Scrape completeness per model year -------------------------------------
  # Compare each (date, model year) count with the median of the two scrapes before
  # and after it. An incomplete scrape doesn't count as "the car disappeared".
  year_counts <- obs %>%
    count(date_idx, model_year) %>%
    complete(date_idx = seq_along(dates), model_year, fill = list(n = 0)) %>%
    group_by(model_year) %>% arrange(date_idx, .by_group = TRUE) %>%
    mutate(ref = map_dbl(date_idx, function(i) {
      nb <- n[date_idx %in% c(i - 2, i - 1, i + 1, i + 2)]
      if (length(nb) == 0) NA_real_ else median(nb)
    }),
    complete = !(ref >= INCOMPLETE_MIN_REF & n < INCOMPLETE_RATIO * ref)) %>%
    ungroup() %>%
    mutate(complete = replace_na(complete, TRUE), scrape_date = dates[date_idx])

  complete_idx <- year_counts %>% filter(complete) %>%
    group_by(model_year) %>% summarise(idx = list(sort(date_idx))) %>% deframe()

  # Number of complete scrapes of a model year strictly between two date indexes
  missed_between <- function(model_year, from_idx, to_idx) {
    map2_int(as.character(model_year), seq_along(from_idx), function(my, k) {
      ci <- complete_idx[[my]]
      if (is.null(ci)) return(0L)
      sum(ci > from_idx[k] & ci < to_idx[k])
    })
  }

  # ---- Link rows into tracks, one scrape at a time ---------------------------
  tracks <- tibble(car_id = character(), listing_id = character(), model = character(),
                   model_year = numeric(), engine_hk = numeric(), color = character(),
                   description = character(), mil = numeric(), last_idx = integer())
  next_car <- 1L
  ambiguous_cases <- list()

  assign_rows <- function(obs, ids, car_ids, method) {
    m <- match(obs$obs_id, ids)
    hit <- !is.na(m)
    obs$car_id[hit] <- car_ids[m[hit]]
    obs$match_method[hit] <- method
    obs
  }

  for (i in seq_along(dates)) {
    rows <- obs %>% filter(date_idx == i) %>% select(-car_id, -match_method, -ambiguous)
    open <- tracks %>%
      mutate(missed = missed_between(model_year, last_idx, rep(i, n()))) %>%
      filter(missed <= MAX_MISSED)
    pairs <- list()

    # A: listing ID (any earlier track with that ID, however long ago)
    a <- rows %>% filter(!is.na(listing_id)) %>%
      inner_join(select(tracks, car_id, listing_id), by = "listing_id")
    pairs$id <- select(a, obs_id, car_id)
    rows <- anti_join(rows, a, by = "obs_id")
    open_fp <- open %>% filter(is.na(listing_id))  # tracks still identified by fingerprint only

    # B: exact fingerprint, paired one-to-one within each identical key
    b <- inner_join(
      rows %>% group_by(across(all_of(key_exact))) %>% mutate(k = row_number()) %>% ungroup(),
      open_fp %>% arrange(desc(last_idx)) %>% group_by(across(all_of(key_exact))) %>%
        mutate(k = row_number()) %>% ungroup() %>% select(all_of(key_exact), k, car_id),
      by = c(key_exact, "k"))
    pairs$exact <- select(b, obs_id, car_id)
    rows <- anti_join(rows, b, by = "obs_id")
    open_fp <- filter(open_fp, !car_id %in% b$car_id)

    # C: fuzzy fingerprint, mutual-unique candidates only
    cand <- inner_join(rows, open_fp, by = key_invariant, suffix = c("", ".t"),
                       relationship = "many-to-many") %>%
      mutate(weeks = as.numeric(dates[i] - dates[last_idx]) / 7,
             dmil = mil - mil.t,
             same_desc = description == description.t,
             max_creep = if_else(missed == 0, MIL_PER_WEEK, MIL_PER_WEEK_GAP) * weeks,
             method = case_when(
               same_desc & dmil > 0 & dmil <= max_creep ~ "creep",
               # an edited description must not name a different trim level
               !same_desc & dmil == 0 &
                 !coalesce(trim_of(description) != trim_of(description.t), FALSE) ~ "desc_change")) %>%
      filter(!is.na(method)) %>%
      add_count(obs_id, name = "n_row") %>% add_count(car_id, name = "n_track")
    c_ok <- filter(cand, n_row == 1, n_track == 1)
    pairs$fuzzy <- select(c_ok, obs_id, car_id, method)
    c_amb <- filter(cand, n_row > 1 | n_track > 1)
    if (nrow(c_amb) > 0) {
      ambiguous_cases[[length(ambiguous_cases) + 1]] <- c_amb %>%
        transmute(scrape_date = dates[i], obs_id, candidate_car = car_id, model, model_year,
                  color, description, description.t, mil, mil.t, dmil, method)
      obs$ambiguous[obs$obs_id %in% c_amb$obs_id] <- TRUE
    }

    # Apply links and update the matched tracks
    obs <- assign_rows(obs, pairs$id$obs_id, pairs$id$car_id, "id")
    obs <- assign_rows(obs, pairs$exact$obs_id, pairs$exact$car_id, "exact")
    for (m in c("creep", "desc_change")) {
      p <- filter(pairs$fuzzy, method == m)
      obs <- assign_rows(obs, p$obs_id, p$car_id, m)
    }

    # D: everything else is a new car
    new_rows <- obs %>% filter(date_idx == i, is.na(car_id))
    if (nrow(new_rows) > 0) {
      new_ids <- sprintf("%s%05d", prefix, next_car:(next_car + nrow(new_rows) - 1))
      next_car <- next_car + nrow(new_rows)
      obs <- assign_rows(obs, new_rows$obs_id, new_ids, "new")
    }

    # Refresh track state from this scrape's rows
    seen <- obs %>% filter(date_idx == i) %>%
      transmute(car_id, listing_id, model, model_year, engine_hk, color, description, mil, last_idx = i)
    kept_ids <- tracks %>% semi_join(seen, by = "car_id") %>% select(car_id, old_id = listing_id)
    seen <- seen %>% left_join(kept_ids, by = "car_id") %>%
      mutate(listing_id = coalesce(listing_id, old_id)) %>% select(-old_id)
    tracks <- bind_rows(anti_join(tracks, seen, by = "car_id"), seen)
  }

  obs <- obs %>% mutate(source = source, make = make,
                        model_family = model_family(make, model),
                        variant = variant_of(make, description, engine_hk))

  # ---- Per-car history ------------------------------------------------------
  latest_idx <- length(dates)

  cars <- obs %>%
    arrange(car_id, date_idx) %>%
    group_by(car_id) %>%
    summarise(
      source = first(source), make = first(make),
      listing_id = last(na.omit(listing_id)) %||% NA_character_,
      licenseplate = last(licenseplate),
      model = first(model), model_family = first(model_family), variant = last(variant),
      model_year = first(model_year), engine_hk = first(engine_hk),
      color = first(color), description = last(description), location = last(location),
      battery_kwh = last(battery_kwh), range_km = last(range_km),
      published_at = first(published_at),
      first_seen = min(scrape_date), last_seen = max(scrape_date),
      last_idx = max(date_idx), n_scrapes = n(),
      # Price path: the price at publication when the source gives it, then each observed price
      prices = list(c(if (!is.na(first(initial_price))) first(initial_price), price)),
      last_price = last(price), min_price = min(price), max_price = max(price),
      first_mil = first(mil), last_mil = last(mil),
      fuzzy_links = sum(match_method %in% c("creep", "desc_change")),
      ambiguous = any(ambiguous),
      .groups = "drop") %>%
    mutate(
      first_price = map_dbl(prices, 1),
      n_price_drops = map_int(prices, ~ sum(diff(.x) < 0)),
      total_price_drop = map_dbl(prices, ~ sum(pmax(-diff(.x), 0))),
      n_price_increases = map_int(prices, ~ sum(diff(.x) > 0)),
      listing_id = if_else(listing_id == "", NA_character_, listing_id),
      missed_since = missed_between(model_year, last_idx, rep(latest_idx + 1L, n())),
      status = if_else(missed_since >= MAX_MISSED, "presumed_sold", "active"),
      # Listing date: publication date when known, else the first sighting
      listed = coalesce(published_at, first_seen),
      days_on_market = as.integer(last_seen - listed),
      # Already listed at the first scrape and no publication date: the true listing date is unknown
      listed_before_tracking = is.na(published_at) & first_seen == dates[1],
      price_change_pct = round(100 * (last_price - first_price) / first_price, 1)) %>%
    select(car_id, source, make, listing_id, licenseplate, model, model_family, variant,
           model_year, engine_hk, color, description, location, battery_kwh, range_km,
           published_at, first_seen, last_seen, n_scrapes, first_price, last_price,
           min_price, max_price, n_price_drops, total_price_drop, n_price_increases,
           first_mil, last_mil, fuzzy_links, ambiguous, status, days_on_market,
           listed_before_tracking, price_change_pct)

  list(source = source, path = path, obs = obs, cars = cars, dates = dates,
       year_counts = year_counts %>% mutate(source = source),
       amb = bind_rows(ambiguous_cases),
       stats = list(n_raw = n_raw, n_exact_dups = n_exact_dups, n_id_dups = n_id_dups,
                    exact_dups_by_date = exact_dups_by_date))
}

# ---- Run every source that has data -----------------------------------------
results <- SOURCES %>% filter(file.exists(path)) %>% pmap(process_source)

cars <- map_dfr(results, "cars") %>% arrange(first_seen, car_id)
obs  <- map_dfr(results, "obs")

write_csv(cars, "data/cars_history.csv", na = "")
obs %>%
  select(car_id, source, listing_id, scrape_date, model, model_family, variant, model_year,
         engine_hk, color, description, mil, price, match_method, ambiguous) %>%
  arrange(car_id, scrape_date) %>%
  write_csv("data/car_observations.csv", na = "")

# One row per source and scrape date, for marking incomplete scrapes in the dashboard
map_dfr(results, "year_counts") %>%
  group_by(source, scrape_date) %>%
  summarise(cars = sum(n),
            incomplete_model_years = paste(model_year[!complete], collapse = ", "),
            complete = all(complete), .groups = "drop") %>%
  write_csv("data/scrape_dates.csv", na = "")

# ---- Match report -----------------------------------------------------------
md_table <- function(df) {
  if (nrow(df) == 0) return("_none_\n")
  df <- mutate(df, across(everything(), as.character))
  paste0("| ", paste(names(df), collapse = " | "), " |\n",
         "|", paste(rep("---", ncol(df)), collapse = "|"), "|\n",
         paste0("| ", apply(df, 1, paste, collapse = " | "), " |", collapse = "\n"), "\n")
}

source_report <- function(r) {
  obs <- r$obs; cars <- r$cars; amb <- r$amb; dates <- r$dates; s <- r$stats
  methods <- count(obs, match_method) %>% deframe()
  m <- function(x) if (is.na(methods[x])) 0L else methods[[x]]
  incomplete <- r$year_counts %>% filter(!complete) %>%
    transmute(scrape_date, model_year, n, ref = round(ref))
  # Gaps between consecutive scrapes longer than 8 days
  gaps <- tibble(from = head(dates, -1), to = tail(dates, -1)) %>%
    mutate(days = as.integer(to - from)) %>% filter(days > 8)
  c(
    paste("#", r$source), "",
    sprintf("From `%s` (%d scrapes, %s to %s).", r$path, length(dates), min(dates), max(dates)), "",
    "## Input cleaning",
    sprintf("- Raw rows: %d", s$n_raw),
    sprintf("- Exact duplicate rows removed: %d", s$n_exact_dups),
    sprintf("- Same listing_id twice on one date, removed: %d", s$n_id_dups),
    sprintf("- Observations kept: %d", nrow(obs)), "",
    "Exact duplicates by date:", "", md_table(s$exact_dups_by_date), "",
    "Scrapes judged incomplete (absence there doesn't count towards \"sold\"):", "",
    md_table(incomplete), "",
    "Gaps of more than 8 days between scrapes:", "", md_table(gaps), "",
    "## Linking",
    sprintf("- Linked by listing_id: %d", m("id")),
    sprintf("- Linked by exact fingerprint: %d", m("exact")),
    sprintf("- Linked by mileage creep (same description, up to %d mil/week, %d if a scrape was missed): %d",
            MIL_PER_WEEK, MIL_PER_WEEK_GAP, m("creep")),
    sprintf("- Linked despite edited description (same mileage): %d", m("desc_change")),
    sprintf("- Started a new car: %d", m("new")),
    sprintf("- Of which ambiguous (several candidates, left unlinked): %d rows",
            if (nrow(amb) == 0) 0L else n_distinct(amb$obs_id)), "",
    "## Cars",
    sprintf("- Unique cars: %d", nrow(cars)),
    sprintf("- Active: %d, presumed sold: %d", sum(cars$status == "active"), sum(cars$status == "presumed_sold")),
    sprintf("- Cars with at least one fuzzy link: %d", sum(cars$fuzzy_links > 0)),
    sprintf("- Cars touched by an ambiguous match: %d", sum(cars$ambiguous)),
    sprintf("- Seen in only one scrape: %d", sum(cars$n_scrapes == 1)),
    sprintf("- Listing date unknown (already listed at first scrape, no publication date): %d",
            sum(cars$listed_before_tracking)),
    sprintf("- Cars with at least one price drop: %d", sum(cars$n_price_drops > 0)), "",
    "## Ambiguous cases (first 25)", "",
    md_table(head(select(amb, -any_of("obs_id")), 25)), "",
    "## Fuzzy links (first 25)", "",
    md_table(obs %>% filter(match_method %in% c("creep", "desc_change")) %>%
               group_by(car_id) %>% slice_head(n = 1) %>% ungroup() %>%
               left_join(obs %>% select(car_id, date_idx, prev_desc = description, prev_mil = mil),
                         by = "car_id", relationship = "many-to-many") %>%
               filter(date_idx.y < date_idx.x) %>% group_by(obs_id) %>% slice_max(date_idx.y, n = 1) %>%
               ungroup() %>%
               transmute(scrape_date, car_id, model, model_year, match_method,
                         prev_desc, description, prev_mil, mil) %>% head(25)), ""
  )
}

report <- c("# Match report", "", sprintf("Generated %s.", Sys.Date()), "",
            map(results, source_report) %>% map(~ sub("^# ", "## ", sub("^## ", "### ", .x))) %>% unlist())
writeLines(report, "data/match_report.md")
cat(report[!str_detect(report, "^\\|")], sep = "\n")
