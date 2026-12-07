# Volvo Selekt (selekt.volvocars.se) scraper: used electric Volvos, per model year.
#
# The search page is an Angular app that loads its results from the Codeweavers API
# (services.codeweavers.net/api/vehicles/search-with-facets/groups) as JSON, 23 cars a
# page. A headless Chrome loads the normal search pages and a small script recorded
# in the page keeps the JSON each page receives, so the car data and the reported
# number of matches are read from that instead of from the rendered cards (same
# values; checked card by card on 2026-12-07).
#
# The site's default sort, "Relevance", is not stable between page requests: paging
# through one model year returns some cars twice and skips others (on 2026-12-06
# three passes over 2026 got 224, 233 and 244 distinct cars of 256, every page full;
# on 2026-12-07 the first pass missed 41 of 383 cars of 2025). Cars that tie on the
# sort key can still swap places, so the search is sorted by mileage, which has few
# ties (unlike price), and a model year that comes up short is paged through again,
# combining the cars of all passes until the reported count is reached (MAX_PASSES).
#
# Appends to data/volvo_price_tracker.csv; re-running on the same day replaces that
# day's rows. Counts per model year go to data/scrape_log.csv (R/scrape_log.R). An
# incomplete scrape is saved but fails the run with ::error:: annotations.

suppressPackageStartupMessages({
  library(tidyverse)
  library(chromote)
  library(jsonlite)
})
source("R/scrape_log.R")

csv_path <- "data/volvo_price_tracker.csv"
# Sorted by mileage: few ties, so the order holds between page requests (see top)
SEARCH_URL <- "https://selekt.volvocars.se/sv-se/store/all/vehicles?franchiseApproved=true&fuel=Electric&sortByRule=MileageAscending"
FIRST_MODEL_YEAR <- 2020
MAX_PASSES <- 4        # passes over one model year before it's reported incomplete
PAGE_TIMEOUT <- 25     # seconds to wait for a page's results
PAUSE <- 1             # seconds between page loads, to be polite
MAX_FAIL_STREAK <- 6   # pages in a row without results: the site is down or changed; stop

`%||%` <- function(a, b) if (is.null(a)) b else a

# Runs in every page before the site's own scripts: keeps each search response
recorder <- r"---(
window.__cwSearch = [];
(() => {
  const open = XMLHttpRequest.prototype.open, send = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.open = function (method, url) {
    this.__cwUrl = String(url);
    return open.apply(this, arguments);
  };
  XMLHttpRequest.prototype.send = function (body) {
    if (/\/api\/vehicles\/search-with-facets\/groups/.test(this.__cwUrl)) {
      this.addEventListener('load', () =>
        window.__cwSearch.push({ request: body, status: this.status, response: this.responseText }));
    }
    return send.apply(this, arguments);
  };
})();
)---"

b <- ChromoteSession$new()
b$Page$enable()
b$Page$addScriptToEvaluateOnNewDocument(source = recorder)
# Car photos aren't needed: don't download them (less load on the site, faster pages)
b$Network$enable()
try(b$Network$setBlockedURLs(urls = list("*.jpg", "*.jpeg", "*.png", "*.webp", "*.gif",
                                         "*imgix.net*", "*picserver*")), silent = TRUE)

# The results JSON the page received for this model year and page ("" if none yet).
# Matching on the request means a response left over from the previous page is never used.
response_js <- function(model_year, page_num) sprintf(r"---(
(() => {
  const hits = (window.__cwSearch || []).filter(x => {
    try {
      const r = JSON.parse(x.request);
      return x.status === 200 && r.Page === %d &&
        String(r.Filters.Vehicle.SelectedFacets.ModelYearAbove) === "%d";
    } catch (e) { return false; }
  });
  return hits.length ? hits[hits.length - 1].response : "";
})()
)---", page_num, model_year)

# First number in a display value such as "2 689 mil" or "251 Hk"
first_number <- function(x) as.numeric(str_remove_all(str_extract(x, "\\d[\\d\\s]*"), "\\D"))

# One row per car. The card fields are the marketing features the card shows.
parse_groups <- function(groups, model_year) {
  map_dfr(groups, function(g) {
    v <- g$HeadlineVehicle$Vehicle
    ph <- v$Physical
    sp <- v$Specification
    feature <- function(label) {
      f <- keep(v$Marketing$Features %||% list(), ~ identical(.x$Label, label))
      if (length(f) > 0) f[[1]]$DisplayValue %||% NA_character_ else NA_character_
    }
    tibble(
      # Codeweavers stock UUID: the key in the vehicle detail URL
      listing_id   = ph$CodeweaversStockIdentifier %||% NA_character_,
      model        = sp$Model %||% NA_character_,
      price        = as.numeric(ph$OnTheRoadPrice %||% NA),
      description  = na_if(sp$Variant %||% NA_character_, ""),
      engine_hk    = first_number(feature("Engine Power")),
      mil          = first_number(feature("Mileage")),
      color        = feature("Colour Description"),
      fuel         = feature("Fuel"),
      automatic    = feature("Transmission") == "Automatisk",
      model_year   = model_year,
      # Not shown on the cards; captured from 2026-12-07 on
      licenseplate = ph$Registration$RegistrationNumber %||% NA_character_,
      vin          = ph$Vin %||% NA_character_,
      location     = v$Retailer$Name %||% NA_character_,
      range_km     = as.numeric(ph$EnvironmentalData$Battery$RangeConsumption$Combined %||% NA),
      received_at  = as.Date(substr(ph$DateRetailerReceivedVehicle %||% NA_character_, 1, 10)),
      scrape_date  = Sys.Date()
    )
  })
}

# Load one search page; returns its cars, the reported total and the number of pages,
# or NULL if no results arrived within PAGE_TIMEOUT
fetch_page <- function(model_year, page_num) {
  url <- paste0(SEARCH_URL, "&modelYearAbove=", model_year, "&modelYearBelow=", model_year,
                "&pageNumber=", page_num)
  # Don't wait on the navigation itself: the results JSON is what we wait for
  promises::catch(b$Page$navigate(url, wait_ = FALSE), function(e) NULL)
  start <- Sys.time()
  repeat {
    Sys.sleep(0.5)
    resp <- tryCatch(b$Runtime$evaluate(response_js(model_year, page_num))$result$value,
                     error = function(e) "")
    if (is.character(resp) && nzchar(resp)) break
    if (difftime(Sys.time(), start, units = "secs") > PAGE_TIMEOUT) return(NULL)
  }
  r <- fromJSON(resp, simplifyVector = FALSE)
  list(data = parse_groups(r$Groups, model_year),
       total = as.numeric(r$NumberOfMatchingVehiclesAcrossAllGroups %||% NA),
       pages = as.numeric(r$TotalPages %||% 1))
}

fail_streak <- 0

# Page through one model year, repeating passes until the cars of all passes together
# reach the reported count
scrape_model_year <- function(model_year) {
  seen <- list()
  total <- NA
  n_have <- function() n_distinct(unlist(map(seen, "listing_id")))
  for (pass in seq_len(MAX_PASSES)) {
    page <- 1
    n_pages <- 1
    while (page <= n_pages) {
      res <- fetch_page(model_year, page)
      if (is.null(res)) { Sys.sleep(5); res <- fetch_page(model_year, page) }
      if (is.null(res)) {
        message(sprintf("  page %d: no results within %d s", page, PAGE_TIMEOUT))
        fail_streak <<- fail_streak + 1
        if (fail_streak >= MAX_FAIL_STREAK) break
      } else {
        fail_streak <<- 0
        total <- res$total
        n_pages <- res$pages
        seen[[length(seen) + 1]] <- res$data
        if (n_have() >= total) break
      }
      page <- page + 1
      Sys.sleep(PAUSE)
    }
    message(sprintf("Model year %d pass %d: %d distinct cars so far, site reports %s",
                    model_year, pass, n_have(), total))
    if ((!is.na(total) && n_have() >= total) || fail_streak >= MAX_FAIL_STREAK) break
    Sys.sleep(5)
  }
  cars <- bind_rows(seen)
  if (nrow(cars) > 0) cars <- distinct(cars, listing_id, .keep_all = TRUE)
  list(data = cars, total = total)
}

# Next year's models are sold from the spring before, so include current year + 1
current_year <- as.numeric(format(Sys.Date(), "%Y"))
model_years <- FIRST_MODEL_YEAR:(current_year + 1)

all_cars <- list()
counts <- list()
problems <- character()

for (model_year in model_years) {
  message(paste("Scraping model year", model_year))
  res <- scrape_model_year(model_year)
  counts[[length(counts) + 1]] <- tibble(group = model_year, collected = nrow(res$data),
                                         reported = res$total)
  if (is.na(res$total) || nrow(res$data) < res$total) {
    problems <- c(problems, sprintf("Model year %d incomplete: %d cars collected, site reports %s",
                                    model_year, nrow(res$data), res$total))
    # Keep what the browser saw, for diagnosis (uploaded by the workflow on failure)
    dir.create("debug", showWarnings = FALSE)
    try(b$screenshot(sprintf("debug/model_year_%d.png", model_year)), silent = TRUE)
    try(writeLines(b$Runtime$evaluate("document.documentElement.outerHTML")$result$value,
                   sprintf("debug/model_year_%d.html", model_year)), silent = TRUE)
  }
  all_cars[[as.character(model_year)]] <- res$data
  if (fail_streak >= MAX_FAIL_STREAK) {
    problems <- c(problems, sprintf("Stopped after %d pages in a row without results (site down or changed?)",
                                    MAX_FAIL_STREAK))
    break
  }
}
b$close()

log_scrape("volvo", bind_rows(counts))

final_df <- bind_rows(all_cars)

# Fail the run visibly: "::error::" lines show up as annotations on the GitHub run
fail_run <- function(msgs) {
  cat(paste0("::error::", msgs, "\n"), sep = "")
  quit(status = 1)
}

if (nrow(final_df) == 0) fail_run(c(problems, "Scrape returned no cars; leaving the CSV untouched."))
message(sprintf("Scraped %d cars", nrow(final_df)))

# Save: rewrite the whole CSV, replacing any rows already saved for today's date,
# so running the scraper twice on one day can't duplicate that day's data.
# (Rows from before a column was captured have NA in it.)
if (file.exists(csv_path)) {
  spec <- cols(
    listing_id = col_character(), model = col_character(), price = col_double(),
    description = col_character(), engine_hk = col_double(), mil = col_double(),
    color = col_character(), fuel = col_character(), automatic = col_logical(),
    model_year = col_double(), licenseplate = col_character(), vin = col_character(),
    location = col_character(), range_km = col_double(), received_at = col_date(),
    scrape_date = col_date()
  )
  header <- names(read_csv(csv_path, n_max = 0, show_col_types = FALSE))
  spec$cols <- spec$cols[names(spec$cols) %in% header]
  existing <- read_csv(csv_path, col_types = spec) %>% filter(scrape_date != Sys.Date())
  final_df <- bind_rows(existing, final_df)
}

final_df <- final_df %>% relocate(listing_id) %>% relocate(scrape_date, .after = last_col())
write_excel_csv(final_df, csv_path)

# Partial data is saved (the processing script flags incomplete scrapes), but the run fails
if (length(problems) > 0) fail_run(problems)
