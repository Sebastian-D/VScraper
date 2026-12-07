# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

An R pipeline that scrapes used electric Volvos from Volvo Selekt (selekt.volvocars.se) and used Tesla Model Ys from Riddermark Bil (riddermarkbil.se), both Swedish sites, every week, links the weekly rows into a per-car history, and publishes a Quarto dashboard to GitHub Pages. There is no test suite or linter; checking a change means running the scripts and reading `data/match_report.md` or the rendered dashboard.

## Commands

Run everything from the repo root (the R scripts use paths like `data/...`).

```sh
Rscript VolvoScraper.r            # scrape Volvo Selekt (needs Chrome via chromote); appends to data/volvo_price_tracker.csv
Rscript R/scrape_riddermark.R     # scrape Riddermark (plain HTTP); appends to data/riddermark_tracker.csv
Rscript R/process_data.R          # rebuild per-car history + match report from the raw CSVs
quarto render dashboard/index.qmd # build the dashboard into dashboard/_site/
```

R packages: tidyverse, rvest, chromote, jsonlite (scrapers); tidyverse, plotly, DT, crosstalk, rmarkdown, knitr (dashboard).

## Pipeline

1. **Scrape** — both scrapers run in [.github/workflows/weekly_scape.yml](.github/workflows/weekly_scape.yml) ("EV Price Scraper") on Sundays (00:00 UTC, plus a 14:00 fallback that skips a source only if `data/scrape_log.csv` shows a complete scrape of it today). The Riddermark step runs even if the Volvo step fails.
   - [VolvoScraper.r](VolvoScraper.r) loops model years 2020..current year + 1 in a headless Chrome session. It doesn't parse the rendered cards: a script injected into each page records the JSON the page gets from the Codeweavers API (`services.codeweavers.net/api/vehicles/search-with-facets/groups`, 23 cars/page), with the reported match count. The site's default "Relevance" order shuffles between page requests (cars repeat, others are skipped), so the URL sorts by mileage (`sortByRule=MileageAscending`, few ties), and a model year that comes up short is paged through again, combining all passes, up to `MAX_PASSES`. Since 2026-12-07 it also saves `licenseplate`, `vin`, `location` (dealer), `range_km`, and `received_at` (the date the dealer received the car; not used by processing yet). Incomplete years still get saved, but the run exits non-zero with `::error::` annotations and uploads screenshots/HTML from `debug/`. Calling the API directly (without the browser) was ruled out: it would mean using the site's API key outside the site.
   - [R/scrape_riddermark.R](R/scrape_riddermark.R) reads the search results JSON embedded in the Next.js page (`<script id="__NEXT_DATA__">`, `/kopa-bil/?forSale=true&series=Model+Y&page=N`, 39 cars/page) and checks the count against the reported `brandCount`. Add series to `SERIES` to track more models. It captures extras the Volvo site lacks: `initial_price`, `published_at`, `licenseplate`, `vin`, `location`, `battery_kwh`, `range_km`, `views`. No colour (only on detail pages).
   - Both: incomplete scrapes are saved but exit non-zero with `::error::`; re-running on the same day replaces that day's rows, never duplicates them. Both write collected vs reported counts per model year/series to `data/scrape_log.csv` via [R/scrape_log.R](R/scrape_log.R).
2. **Process** — [R/process_data.R](R/process_data.R) reads only the raw, append-only CSVs (`data/volvo_price_tracker.csv`, `data/riddermark_tracker.csv`; listed in `SOURCES`) and regenerates `cars_history.csv`, `car_observations.csv`, `scrape_dates.csv` and `match_report.md`. Never hand-edit those four outputs.
3. **Dashboard** — [dashboard/index.qmd](dashboard/index.qmd) reads the processed CSVs via `../data/`. [.github/workflows/dashboard.yml](.github/workflows/dashboard.yml) runs steps 2 and 3, commits the processed data, and deploys to Pages. It is triggered by `workflow_run` after the scraper (pushes made with `GITHUB_TOKEN` don't trigger other workflows), by pushes to main touching data/R/dashboard, and a Sunday 18:00 fallback.

## Car matching (the non-obvious part)

Each source is processed separately by `process_source()` (own scrape dates, completeness check, `car_id` prefix: `car` for Volvo, `rb` for Riddermark) and the results are combined with a `source` column. Volvo Selekt doesn't expose a stable car ID in older data, so rows are linked across weeks into `car_id` tracks:

- Rows scraped from 2026-11-29 on carry `listing_id` (the Codeweavers stock UUID from the card's compare checkbox) and link by ID. Older rows have NA there.
- Older rows link by fingerprint: an exact pass (model, model_year, engine_hk, color, description, mil), then a fuzzy pass (`creep`: mileage up by at most `MIL_PER_WEEK`; `desc_change`: description edited, same mileage, no conflicting trim level). Fuzzy links are made only when row and track are each other's only candidate; otherwise the row is flagged `ambiguous` and starts a new car.
- Riddermark rows always have `listing_id`, so they link by ID only. Their `published_at`/`initial_price` set the listing date (`days_on_market`, `listed_before_tracking` is FALSE) and first price (price cuts before tracking count).
- **Price is never used for matching**; it was used to validate the thresholds, as explained in the comments next to them.
- A scrape is "incomplete" for a model year when its count is below `INCOMPLETE_RATIO` of the neighbouring scrapes' median. Absence from incomplete scrapes doesn't count toward a car being sold; a car is `presumed_sold` after missing `MAX_MISSED` complete scrapes. Dashboard price medians exclude incomplete scrapes.
- `model_family` groups renamed models (XC40 Recharge → EX40, C40 Recharge → EC40); Teslas get "Tesla <model>". `variant` is the powertrain version in the maker's naming: Tesla's from the description (Long Range / Performance / Standard Range), Volvo's from `engine_hk` via the `volvo_variants` table (Single Motor, Single Motor Extended Range, Twin Motor, Twin Motor Performance; NA for unknown power outputs), because Volvo descriptions are dealer free text. Matching uses the listed `model`; the family is only for grouping.

Units: `mil` is Swedish miles (1 mil = 10 km); prices are SEK.

## Dashboard conventions

- Volvo and Tesla sit side by side as model families. Each source has its own latest scrape (`current` is per source), and `scrape_dates.csv` is per source; join on `source` + `scrape_date`. Tables show Variant and Colour as separate columns (Teslas have no colour); labels and tooltips use `spec` = variant + colour.
- Each model family has a fixed colour (`family_levels`/`family_cols`) and model years use an ordinal blue ramp (four newest years + one "or older" group). A new model family must be added to both `family_levels` and `family_cols`.
- Filters use crosstalk `SharedData`; Quarto dashboards switch DT paging off by default, so tables set `bPaginate`/`dom` explicitly.

## Environment gotcha

The repo lives in OneDrive. Branch switches can make OneDrive create duplicate folders like `R 2`; check for and remove these after a checkout.
