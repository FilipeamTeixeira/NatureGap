# NatureGap — iNaturalist observations for one city
#
# Downloads every verifiable record inside BBOX_FETCH and writes RAW_INAT. Run by
# ingest.R, or alone to refresh only these records:
#   cd pipeline && NATUREGAP_CITY=gent Rscript --vanilla 01_ingest/ingest_inat.R
#
# All or nothing: an incomplete download stops with an error and leaves the
# current file untouched. A complete one replaces it, and the previous file stays
# beside it with its own date in the name.
#
# rinat only accepts quality=c("casual","research") and silently drops needs_id.
# The public API supports quality_grade=research,needs_id (iNat “Verifiable”).

library(sf)
library(tidyverse)

if (!exists("CONFIG_LOADED")) source(here::here("config.R"))

dir.create(DATA_RAW, recursive = TRUE, showWarnings = FALSE)

# iNaturalist asks for at most about one request per second.
INAT_REQUEST_DELAY_S <- 1
# Records can be deleted or moved while a download runs, so the final count may
# fall slightly short of the total announced at the start.
INAT_MIN_COMPLETE <- 0.99

parse_inat_location <- function(loc) {
  if (length(loc) == 0L || is.na(loc[1])) {
    return(c(lat = NA_real_, lon = NA_real_))
  }
  if (is.numeric(loc) && length(loc) >= 2L) {
    return(c(lat = as.numeric(loc[1]), lon = as.numeric(loc[2])))
  }
  text <- as.character(loc[1])
  if (!nzchar(text)) return(c(lat = NA_real_, lon = NA_real_))
  parts <- strsplit(text, ",", fixed = TRUE)[[1]]
  if (length(parts) < 2L) return(c(lat = NA_real_, lon = NA_real_))
  c(lat = as.numeric(parts[1]), lon = as.numeric(parts[2]))
}

# Observers are pseudonymised before they are written: observer ids reach public
# outputs such as top_interventions.json (docs/methodology.md §3), and an
# iNaturalist user id is a public profile. A plain hash of a sequential id is
# reversed by hashing every id, so the hash is keyed with a random secret drawn
# once per run and never stored. One person's records share a pseudonym within
# a run — which is what groups them into visits — and pseudonyms change between
# runs, which costs nothing because every run refetches the whole bbox.
INAT_OBSERVER_KEY <- openssl::rand_bytes(32)

inat_observer_pseudonym <- function(user_id) {
  id <- ifelse(is.na(user_id), NA_character_, format(user_id, scientific = FALSE, trim = TRUE))
  out <- rep(NA_character_, length(id))
  ok <- !is.na(id) & nzchar(id)
  out[ok] <- paste0("inat:", substr(as.character(openssl::sha256(id[ok], key = INAT_OBSERVER_KEY)), 1, 32))
  out
}

normalize_inat_results <- function(df) {
  coords <- lapply(df$location, parse_inat_location)
  common <- if ("taxon.preferred_common_name" %in% names(df)) {
    coalesce(df$taxon.preferred_common_name, df$species_guess)
  } else {
    df$species_guess
  }

  # Fields the v1 API returns but flatten() leaves optional, so read them
  # defensively: a bbox where no record is obscured comes back without the
  # geoprivacy columns at all.
  col <- function(name, default) {
    if (name %in% names(df)) df[[name]] else rep(default, nrow(df))
  }

  # Two accuracies are reported. positional_accuracy is the observer's own GPS
  # figure; public_positional_accuracy is the radius of what the API actually
  # published, and the two diverge exactly when a record is obscured. The
  # coordinates above are the published ones, so the published radius is the
  # one that describes them.
  accuracy <- suppressWarnings(dplyr::coalesce(
    as.numeric(col("public_positional_accuracy", NA_real_)),
    as.numeric(col("positional_accuracy", NA_real_))
  ))

  tibble(
    id                = df$id,
    scientific_name   = df$taxon.name,
    common_name       = common,
    iconic_taxon_name = df$taxon.iconic_taxon_name,
    observed_on       = df$observed_on,
    latitude          = vapply(coords, `[[`, numeric(1), "lat"),
    longitude         = vapply(coords, `[[`, numeric(1), "lon"),
    quality_grade     = df$quality_grade,
    positional_accuracy = accuracy,
    geoprivacy        = as.character(col("geoprivacy", NA_character_)),
    taxon_geoprivacy  = as.character(col("taxon_geoprivacy", NA_character_)),
    obscured          = as.logical(col("obscured", NA)),
    observer_id       = inat_observer_pseudonym(col("user.id", NA))
  )
}

inat_get_page <- function(url) {
  httr2::request(url) |>
    httr2::req_timeout(60) |>
    httr2::req_retry(
      max_tries = 5, retry_on_failure = TRUE,
      is_transient = \(resp) httr2::resp_status(resp) %in% c(429, 500, 502, 503, 504)
    ) |>
    httr2::req_perform() |>
    httr2::resp_body_string() |>
    jsonlite::fromJSON(flatten = TRUE)
}

# Every verifiable record in the box, or an error; never part of them.
fetch_inat_for_bbox <- function(bounds) {
  grades <- if (exists("INAT_QUALITY_GRADES")) INAT_QUALITY_GRADES else c("research", "needs_id")
  max_total <- if (exists("INAT_MAX_RESULTS")) INAT_MAX_RESULTS else 100000L
  per_page <- 200L

  parts <- list()
  # Cursor pagination, not page numbers. The v1 API rejects any request where
  # page * per_page > 10000, so &page= silently caps a bbox at 10,000 records
  # however high INAT_MAX_RESULTS is set — Porto has 20,806 verifiable
  # observations and was ingesting exactly 10,000 of them, losing everything
  # after 2024-06-06. id_above walks the full set: ask for ids above the highest
  # one seen so far, with the ascending id sort this query already used.
  id_above <- 0
  fetched <- 0L
  api_total <- NA_integer_

  repeat {
    cursor <- format(id_above, scientific = FALSE)
    url <- paste0(
      "https://api.inaturalist.org/v1/observations?",
      "swlat=", bounds[["ymin"]], "&swlng=", bounds[["xmin"]],
      "&nelat=", bounds[["ymax"]], "&nelng=", bounds[["xmax"]],
      "&quality_grade=", utils::URLencode(paste(grades, collapse = ","), reserved = TRUE),
      "&per_page=", per_page, "&id_above=", cursor, "&order=asc&order_by=id"
    )
    resp <- tryCatch(inat_get_page(url), error = function(e) {
      stop(sprintf("iNaturalist request failed after %d records (id_above=%s): %s",
                   fetched, cursor, conditionMessage(e)), call. = FALSE)
    })
    if (is.null(resp$total_results) || !"results" %in% names(resp)) {
      stop("iNaturalist sent an unexpected answer at id_above=", cursor, call. = FALSE)
    }
    # Captured on the first request only: with id_above set, total_results counts
    # what is left above the cursor, not the whole bbox.
    if (is.na(api_total)) {
      api_total <- as.integer(resp$total_results)
      if (api_total > max_total) {
        stop(sprintf("iNaturalist has %d records here, above INAT_MAX_RESULTS=%d. Raise it in config.R.",
                     api_total, max_total), call. = FALSE)
      }
    }
    # Only an empty page ends the walk; a short one can still have more behind it.
    if (length(resp$results) == 0L) break

    batch <- normalize_inat_results(resp$results)
    parts[[length(parts) + 1L]] <- batch
    fetched <- fetched + nrow(batch)
    if (length(parts) %% 25L == 0L) {
      cat(sprintf("  → iNaturalist: %d of about %d records\n", fetched, api_total))
    }

    next_cursor <- suppressWarnings(max(as.numeric(batch$id), na.rm = TRUE))
    if (!is.finite(next_cursor) || next_cursor <= id_above) {
      stop("iNaturalist paging did not advance past id ", cursor, call. = FALSE)
    }
    id_above <- next_cursor
    Sys.sleep(INAT_REQUEST_DELAY_S)
  }

  if (length(parts) == 0L && api_total == 0L) return(NULL)
  combined <- bind_rows(parts)
  if (nrow(combined) > 0L) combined <- distinct(combined, id, .keep_all = TRUE)
  if (nrow(combined) < INAT_MIN_COMPLETE * api_total) {
    stop(sprintf("iNaturalist download is incomplete: %d of %d records.",
                 nrow(combined), api_total), call. = FALSE)
  }
  cat(sprintf("  → iNaturalist: %d records (%d announced at the start)\n", nrow(combined), api_total))
  combined
}

# Write beside the target, check it reads back whole, then swap it in.
replace_inat_file <- function(inat_sf, path = RAW_INAT) {
  tmp <- sub("\\.gpkg$", ".incoming.gpkg", path)
  on.exit(unlink(tmp), add = TRUE)
  st_write(inat_sf, tmp, delete_dsn = TRUE, quiet = TRUE)
  written <- nrow(st_read(tmp, quiet = TRUE))
  if (written != nrow(inat_sf)) {
    stop(sprintf("Only %d of %d iNaturalist records were written.", written, nrow(inat_sf)), call. = FALSE)
  }

  previous <- NULL
  if (file.exists(path)) {
    previous <- sub("\\.gpkg$", format(file.mtime(path), "_%Y%m%dT%H%M%S.gpkg"), path)
    if (file.exists(previous)) stop("Already exists: ", previous, call. = FALSE)
    if (!file.rename(path, previous)) stop("Could not set aside ", path, call. = FALSE)
  }
  if (!file.rename(tmp, path)) {
    if (!is.null(previous)) file.rename(previous, path)
    stop("Could not write ", path, call. = FALSE)
  }
  if (!is.null(previous)) cat(sprintf("  → previous file kept as %s\n", basename(previous)))
  invisible(previous)
}

run_inat_ingest <- function() {
  cat("Fetching iNaturalist observations…\n")
  inat_obs <- fetch_inat_for_bbox(BBOX_FETCH)

  if (is.null(inat_obs)) {
    if (file.exists(RAW_INAT)) {
      stop("iNaturalist returned no records for this bbox; keeping the current file.", call. = FALSE)
    }
    warning("No iNaturalist observations returned for this bbox")
    inat_sf <- st_sf(geometry = st_sfc(crs = 4326))
  } else {
    inat_sf <- inat_obs |>
      filter(!is.na(longitude), !is.na(latitude)) |>
      st_as_sf(coords = c("longitude", "latitude"), crs = 4326) |>
      st_transform(CRS_LOCAL)
  }

  replace_inat_file(inat_sf)
  cat(sprintf("  → %d iNaturalist records written\n", nrow(inat_sf)))
  if ("quality_grade" %in% names(inat_sf)) {
    print(table(inat_sf$quality_grade))
  }
  invisible(NULL)
}

run_inat_ingest()
