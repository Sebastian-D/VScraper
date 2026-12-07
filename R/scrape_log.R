# Shared by the scrapers: records, per scrape, how many cars were collected and how
# many the site reported, per group (model year for Volvo, series for Riddermark).
#
# data/scrape_log.csv is read by the scraper workflow: its fallback run skips a source
# only when today's rows for it are all complete, so a partial morning scrape is retried.
# Re-running a scraper on the same day replaces that source's rows for the day.

log_scrape <- function(src, counts, path = "data/scrape_log.csv") {
  # counts: tibble(group, collected, reported)
  rows <- counts %>%
    mutate(group = as.character(group), collected = as.numeric(collected),
           reported = as.numeric(reported)) %>%
    mutate(source = src, scrape_date = Sys.Date(), .before = 1)
  if (file.exists(path)) {
    old <- read_csv(path, col_types = cols(source = col_character(), scrape_date = col_date(),
                                           group = col_character(), collected = col_double(),
                                           reported = col_double()))
    rows <- bind_rows(filter(old, !(source == src & scrape_date == Sys.Date())), rows)
  }
  write_csv(arrange(rows, scrape_date, source, group), path)
}
