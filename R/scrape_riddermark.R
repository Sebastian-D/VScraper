# Riddermark Bil (riddermarkbil.se) scraper: used cars of the series in SERIES.
#
# The search page is a Next.js page that embeds its results as JSON in
# <script id="__NEXT_DATA__">, 39 cars per page, so no browser is needed. The same
# JSON reports how many cars match the search (brandCount), which is used to check
# that every page was collected.
#
# Appends to data/riddermark_tracker.csv; counts per series go to data/scrape_log.csv.
# Like the Volvo scraper, re-running on the same day replaces that day's rows, and an
# incomplete scrape is saved but fails the run with ::error:: annotations.

suppressPackageStartupMessages({
  library(tidyverse)
  library(rvest)
  library(jsonlite)
})
source("R/scrape_log.R")

csv_path <- "data/riddermark_tracker.csv"
SERIES   <- c("Model Y")   # Riddermark's "series" names, e.g. add "Model 3" here
BASE_URL <- "https://www.riddermarkbil.se/kopa-bil/"
MAX_PAGES <- 50            # safety stop for the paging loop

`%||%` <- function(a, b) if (is.null(a)) b else a

# Fetch one search page; returns the parsed pageProps. Retries network errors.
fetch_page <- function(series, page, tries = 3) {
  url <- paste0(BASE_URL, "?forSale=true&series=", URLencode(series, reserved = TRUE),
                "&page=", page)
  for (i in seq_len(tries)) {
    res <- tryCatch({
      html <- read_html(url)
      json <- html %>% html_element("script#__NEXT_DATA__") %>% html_text()
      fromJSON(json, simplifyVector = FALSE)$props$pageProps
    }, error = function(e) { message("  ", conditionMessage(e)); NULL })
    if (!is.null(res$carsJson)) return(res)
    Sys.sleep(5 * i)
  }
  NULL
}

# One row per car. Fields missing on a car become NA.
parse_cars <- function(cars) {
  map_dfr(cars, function(x) {
    tibble(
      listing_id    = as.character(x$id),
      licenseplate  = x$licenseplate %||% NA_character_,
      vin           = x$vinNumber %||% NA_character_,
      make          = x$make %||% NA_character_,
      model         = x$series %||% NA_character_,
      price         = as.numeric(x$price %||% NA),
      initial_price = as.numeric(x$initialPrice %||% NA),
      description   = x$modelDescription %||% NA_character_,
      # Power is only given inside the name, e.g. "Tesla Model Y Long Range AWD, 514hk, 2023"
      engine_hk     = as.numeric(str_match(x$carName %||% "", ",\\s*(\\d+)\\s*hk")[, 2]),
      mil           = as.numeric(x$mileage %||% NA),   # Swedish mil, as on the Volvo site
      fuel          = x$fuelType %||% NA_character_,
      automatic     = identical(x$gearboxType, "Automatisk"),
      model_year    = as.numeric(x$modelYear %||% NA),
      location      = x$location$name %||% NA_character_,
      battery_kwh   = as.numeric(x$batteryCapacityGross %||% NA),
      range_km      = as.numeric(x$electricWltpRange %||% NA),
      published_at  = as.Date(substr(x$publishedAt %||% NA_character_, 1, 10)),
      views         = as.numeric(x$totalViewCount %||% NA),
      scrape_date   = Sys.Date()
    )
  })
}

# All pages of one series, plus the number of cars the site reports for it
scrape_series <- function(series) {
  pages <- list()
  total <- NA
  for (page in seq_len(MAX_PAGES)) {
    message(sprintf("%s: page %d", series, page))
    pp <- fetch_page(series, page)
    if (is.null(pp)) break
    if (is.na(total)) {
      counts <- map_dfr(pp$brandCount, \(b) map_dfr(b$series, \(s) tibble(series = s$series, n = s$count)))
      total <- sum(counts$n[counts$series == series])
    }
    if (length(pp$carsJson) == 0) break
    pages[[page]] <- parse_cars(pp$carsJson)
    if (n_distinct(bind_rows(pages)$listing_id) >= total) break
    Sys.sleep(1.5)   # be polite
  }
  cars <- bind_rows(pages)
  if (nrow(cars) > 0) cars <- distinct(cars, listing_id, .keep_all = TRUE)
  list(data = cars, total = total)
}

all_cars <- list()
counts <- list()
problems <- character()

for (series in SERIES) {
  best <- NULL
  for (attempt in 1:3) {
    res <- scrape_series(series)
    if (is.null(best) || nrow(res$data) > nrow(best$data)) best <- res
    if (!is.na(res$total) && nrow(res$data) >= res$total) break
    message(sprintf("%s attempt %d: got %d cars, site reports %s; retrying in 30 s",
                    series, attempt, nrow(res$data), res$total))
    Sys.sleep(30)
  }
  message(sprintf("%s: %d cars collected, site reports %s", series, nrow(best$data), best$total))
  if (is.na(best$total) || nrow(best$data) < best$total)
    problems <- c(problems, sprintf("Riddermark %s incomplete: %d cars collected, site reports %s",
                                    series, nrow(best$data), best$total))
  all_cars[[series]] <- best$data
  counts[[series]] <- tibble(group = series, collected = nrow(best$data), reported = best$total)
}

log_scrape("riddermark", bind_rows(counts))

final_df <- bind_rows(all_cars)

fail_run <- function(msgs) {
  cat(paste0("::error::", msgs, "\n"), sep = "")
  quit(status = 1)
}

if (nrow(final_df) == 0) fail_run(c(problems, "Riddermark scrape returned no cars; leaving the CSV untouched."))

# Save: rewrite the whole CSV, replacing any rows already saved for today
if (file.exists(csv_path)) {
  existing <- read_csv(csv_path, col_types = cols(
    listing_id = col_character(), licenseplate = col_character(), vin = col_character(),
    make = col_character(), model = col_character(), price = col_double(),
    initial_price = col_double(), description = col_character(), engine_hk = col_double(),
    mil = col_double(), fuel = col_character(), automatic = col_logical(),
    model_year = col_double(), location = col_character(), battery_kwh = col_double(),
    range_km = col_double(), published_at = col_date(), views = col_double(),
    scrape_date = col_date()
  ))
  final_df <- bind_rows(filter(existing, scrape_date != Sys.Date()), final_df)
}

write_excel_csv(final_df, csv_path)
message(sprintf("Saved %d cars to %s", sum(final_df$scrape_date == Sys.Date()), csv_path))

if (length(problems) > 0) fail_run(problems)
