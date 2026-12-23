# NatureGap — Shared pipeline configuration
#
# Everything that is identical for every city lives in this file. The handful of
# values that actually change per city live in one small file each under
# pipeline/cities/ (CITY_ID, CRS, OSM relation, regional PBF, extra downloaders).
#
# Run a city:
#   CITY <- "porto"
#   source("config.R")
#   source("run_pipeline.R")
#
#   # or from the shell, without editing anything:
#   NATUREGAP_CITY=porto Rscript run_pipeline.R
#
# Add a city:
#   1. Copy pipeline/cities/porto.R to pipeline/cities/<city-id>.R
#   2. Edit the values in it (nothing else needs editing)
#   3. Run it as above

# A shell without LANG (cron, some editors) starts R in the C locale, where every
# dash or accent is written out as "<e2><80><94>". Character type only: sorting
# is unchanged.
if (!isTRUE(l10n_info()[["UTF-8"]])) {
  for (loc in c("en_US.UTF-8", "C.UTF-8")) {
    if (nzchar(suppressWarnings(Sys.setlocale("LC_CTYPE", loc)))) break
  }
  if (!isTRUE(l10n_info()[["UTF-8"]])) {
    warning("No UTF-8 locale: accents and dashes in the exports will be garbled.", call. = FALSE)
  }
  rm(loc)
}

library(here)
library(sf)
library(jsonlite)

# pipeline.Rproj lives in pipeline/, so here() may be the pipeline folder or the
# repo root. Resolve paths from the directory that contains 01_ingest/.
PIPELINE_ROOT <- local({
  root <- here::here()
  if (dir.exists(file.path(root, "01_ingest"))) return(root)
  nested <- file.path(root, "pipeline")
  if (dir.exists(file.path(nested, "01_ingest"))) return(nested)
  stop("Cannot locate pipeline directory (expected 01_ingest/)")
})

REPO_ROOT <- if (basename(PIPELINE_ROOT) == "pipeline") dirname(PIPELINE_ROOT) else PIPELINE_ROOT

load_env_file <- function(path) {
  if (!file.exists(path)) return(invisible(FALSE))
  lines <- readLines(path, warn = FALSE)
  lines <- trimws(lines)
  lines <- lines[nzchar(lines) & !startsWith(lines, "#")]
  for (line in lines) {
    line <- sub("^export[[:space:]]+", "", line)
    key <- sub("=.*$", "", line)
    value <- sub("^[^=]*=", "", line)
    key <- trimws(key)
    value <- trimws(value)
    value <- sub("^['\"]", "", value)
    value <- sub("['\"]$", "", value)
    if (nzchar(key) && !nzchar(Sys.getenv(key, unset = ""))) {
      do.call(Sys.setenv, stats::setNames(list(value), key))
    }
  }
  invisible(TRUE)
}

database_url <- function() {
  value <- Sys.getenv("DATABASE_URL", unset = "")
  if (!nzchar(value)) value <- Sys.getenv("database_URL", unset = "")
  trimws(value)
}

describe_database_url <- function(value = database_url()) {
  if (!nzchar(value)) return("<not set>")
  redacted <- sub("://([^:/@]+):([^@]+)@", "://\\1:***@", value)
  if (nchar(redacted) > 90) {
    paste0(substr(redacted, 1, 87), "...")
  } else {
    redacted
  }
}

parse_database_url <- function(value = database_url()) {
  if (!nzchar(value)) stop("DATABASE_URL is not set", call. = FALSE)
  match <- regexec("^postgres(?:ql)?://([^:]+):([^@]+)@([^:/?]+)(?::([0-9]+))?/([^?]+)(?:\\?(.*))?$", value)
  parts <- regmatches(value, match)[[1]]
  if (length(parts) == 0L) {
    stop("DATABASE_URL must look like postgresql://user:password@host:port/database?sslmode=require", call. = FALSE)
  }

  query <- if (length(parts) >= 7L) parts[[7L]] else ""
  params <- list()
  if (nzchar(query)) {
    for (item in strsplit(query, "&", fixed = TRUE)[[1]]) {
      kv <- strsplit(item, "=", fixed = TRUE)[[1]]
      if (length(kv) == 2L) params[[kv[[1L]]]] <- kv[[2L]]
    }
  }

  list(
    user = utils::URLdecode(parts[[2L]]),
    password = utils::URLdecode(parts[[3L]]),
    host = parts[[4L]],
    port = if (nzchar(parts[[5L]])) as.integer(parts[[5L]]) else 5432L,
    dbname = parts[[6L]],
    sslmode = if (!is.null(params$sslmode) && nzchar(params$sslmode)) params$sslmode else "require"
  )
}

connect_database <- function(value = database_url()) {
  if (!requireNamespace("DBI", quietly = TRUE) || !requireNamespace("RPostgres", quietly = TRUE)) {
    stop("Packages 'DBI' and 'RPostgres' are required for PostgreSQL access.", call. = FALSE)
  }

  cfg <- parse_database_url(value)
  DBI::dbConnect(
    RPostgres::Postgres(),
    dbname = cfg$dbname,
    host = cfg$host,
    port = cfg$port,
    user = cfg$user,
    password = cfg$password,
    sslmode = cfg$sslmode,
    gssencmode = "disable"
  )
}

for (env_file in c(
  file.path(REPO_ROOT, ".env.local"),
  file.path(REPO_ROOT, ".env"),
  file.path(PIPELINE_ROOT, ".env.local"),
  file.path(PIPELINE_ROOT, ".env")
)) {
  load_env_file(env_file)
}

DATA_IMPORT <- file.path(PIPELINE_ROOT, "data", "raw")

#START_STEP <- 1

# ── City selection ────────────────────────────────────────────────────────────
# The city is chosen by the CITY variable if it is already defined, otherwise by
# the NATUREGAP_CITY environment variable, otherwise DEFAULT_CITY. CITY is the
# file name (without .R) under pipeline/cities/ and matches CITY_ID.

CITIES_DIR   <- file.path(PIPELINE_ROOT, "cities")
DEFAULT_CITY <- "yokohama"

CITY <- local({
  if (exists("CITY", envir = globalenv(), inherits = FALSE)) {
    slug <- get("CITY", envir = globalenv())
    if (is.character(slug) && length(slug) == 1L && nzchar(slug)) return(slug)
  }
  slug <- trimws(Sys.getenv("NATUREGAP_CITY", unset = ""))
  if (nzchar(slug)) slug else DEFAULT_CITY
})

CITY_FILE <- file.path(CITIES_DIR, paste0(CITY, ".R"))
if (!file.exists(CITY_FILE)) {
  stop(sprintf(
    "Unknown city '%s'. Available: %s",
    CITY,
    paste(sub("\\.R$", "", list.files(CITIES_DIR, pattern = "\\.R$")), collapse = ", ")
  ), call. = FALSE)
}

# Drop optional values left behind by a previously loaded city, so switching
# cities in one R session cannot inherit the previous city's settings.
local({
  optional <- c("relation_id", "bbox", "aoi_file", "aoi_layer", "BBOX_CITY",
                "halo_m", "tile_size_m", "RASTER_DOWNLOADERS_EXTRA",
                "SHARD_TILES", "SHARD_TILES_N", "AIR_QUALITY_WCS")
  stale <- intersect(optional, ls(envir = globalenv()))
  if (length(stale)) rm(list = stale, envir = globalenv())
})

source(CITY_FILE)

local({
  required <- c("CITY_ID", "CITY_NAME", "CITY_COUNTRY", "CRS_LOCAL", "city",
                "REGIONAL_PBF", "aoi_mode")
  missing <- required[!vapply(required, exists, logical(1))]
  if (length(missing)) {
    stop(sprintf("%s does not define: %s", CITY_FILE, paste(missing, collapse = ", ")),
         call. = FALSE)
  }
})

# ── OSM regional extract (aoi + osmium) ───────────────────────────────────────
# The AOI polygon drives tiling (01_ingest/tile_registry.R) and the analysis
# bounding box below. Boundaries are cached under data/boundaries/.

if (!exists("halo_m"))      halo_m      <- 750    # buffer used for tile halos
if (!exists("tile_size_m")) tile_size_m <- 2000   # core tile edge length before buffering

regional_pbf <- file.path(PIPELINE_ROOT, "data", "raw", "regional", REGIONAL_PBF)

BOUNDARIES_DIR <- file.path(PIPELINE_ROOT, "data", "boundaries")
dir.create(BOUNDARIES_DIR, recursive = TRUE, showWarnings = FALSE)
if (!exists("CONFIG_AOI_HELPERS_LOADED")) {
  source(file.path(PIPELINE_ROOT, "config_aoi_helpers.R"))
}

aoi <- load_city_aoi(
  city = city,
  aoi_mode = aoi_mode,
  boundaries_dir = BOUNDARIES_DIR,
  relation_id = if (aoi_mode == "relation" && exists("relation_id")) relation_id else NULL,
  bbox = if (aoi_mode == "bbox" && exists("bbox")) bbox else NULL,
  aoi_file = if (aoi_mode == "file" && exists("aoi_file")) aoi_file else NULL,
  aoi_layer = if (aoi_mode == "file" && exists("aoi_layer")) aoi_layer else NULL,
  regional_pbf = regional_pbf,
  pipeline_root = PIPELINE_ROOT
)

if (!file.exists(regional_pbf)) {
  warning("[config] regional_pbf not found: ", regional_pbf, call. = FALSE)
}

# ── Spatial extent (WGS84) ────────────────────────────────────────────────────
# BBOX_CITY  — the analysis domain; the hex grid is built inside this box.
# BBOX_FETCH — the window for iNaturalist / GBIF API calls.
#              Can be wider than BBOX_CITY to capture edge observations.
# Derived from aoi's own extent (not hardcoded) so raster downloads, which are
# all bbox-scoped, cover the same area build_core_tiles() clips from the
# relation — otherwise tiles outside a smaller hardcoded box get no raster
# data and drop out of habitat_quality entirely. A city file may still set
# BBOX_CITY itself to analyse a sub-area of its AOI.

if (!exists("BBOX_CITY")) {
  aoi_bbox <- sf::st_bbox(sf::st_transform(aoi, 4326))
  BBOX_CITY <- c(
    xmin = unname(aoi_bbox["xmin"]),
    ymin = unname(aoi_bbox["ymin"]),
    xmax = unname(aoi_bbox["xmax"]),
    ymax = unname(aoi_bbox["ymax"])
  )
}

BBOX_FETCH <- c(
  xmin = unname(BBOX_CITY["xmin"]) - 0.004,
  ymin = unname(BBOX_CITY["ymin"]) - 0.004,
  xmax = unname(BBOX_CITY["xmax"]) + 0.004,
  ymax = unname(BBOX_CITY["ymax"]) + 0.004
)   # slightly wider than analysis domain to capture edge observations

# ── Observation ingest ────────────────────────────────────────────────────────
# iNaturalist "Verifiable" on the website ≈ research + needs_id (not casual).
# Fetched via api.inaturalist.org (rinat does not support needs_id).
INAT_QUALITY_GRADES <- c("research", "needs_id")
# Fetched with id_above cursor pagination, so these are real ceilings rather
# than aspirations: the previous &page= paging hit the v1 API's hard limit of
# page * per_page <= 10000 and silently truncated every city to 10,000 records
# (Porto's bbox holds 20,806 verifiable observations). GBIF warns when a bbox
# holds more than was downloaded; iNaturalist stops and keeps the current file.
INAT_MAX_RESULTS    <- 100000L  # total cap for bbox cursor pagination
# occ_search cannot page past offset 100,000; beyond that GBIF needs a
# credentialed occ_download. This is that ceiling, not a chosen sample size.
# At 300 records per request a full 100k fetch is ~334 sequential calls, so
# lower it deliberately if ingest runtime matters more than completeness.
# Only used when GBIF_USE_DOWNLOAD is FALSE or credentials are missing.
GBIF_MAX_RESULTS    <- 100000L

# GBIF's occ_search paging degrades badly with depth — measured on Amsterdam's
# bbox, one 300-record page costs ~4.5 s at offset 0 and ~42 s at offset 45,000
# (server-side deep paging), so a full 100k fetch runs ~4 hours. Worse, 100,000
# is a fraction of what a large bbox holds (Amsterdam's four boroughs: ~1.1M
# records), and it is the *first* 100k in GBIF's internal result order, not a
# random sample. occ_download runs the query server-side instead: one request,
# no offset ceiling, full coverage, and a citable DOI.
#
# Needs a free GBIF account (https://www.gbif.org/user/profile) exported as
# GBIF_USER / GBIF_PWD / GBIF_EMAIL, normally in ~/.Renviron. Without them
# ingest falls back to occ_search paging and warns.
GBIF_USE_DOWNLOAD <- TRUE
# Minutes to wait for GBIF to prepare the archive. Queue time is usually a few
# minutes; large requests can take longer at busy times.
GBIF_DOWNLOAD_TIMEOUT_MIN <- 90L
# Scope filters. Lossless with respect to the current pipeline: process_tile.R
# drops any record whose taxon_name (GBIF `species`) is NA, so keeping only
# species-or-finer ranks discards nothing that was ever used. Absence records
# and coordinate-flagged records are excluded server-side for the same reason.
# The download API has no taxonRank predicate, so this one is applied on import.
GBIF_TAXON_RANKS <- c("SPECIES", "SUBSPECIES", "VARIETY", "FORM")
# Download-side year predicate, and part of the occ_download cache key. Left
# unset so cached archives stay valid: the analysis-side recency window is
# OBS_YEAR_MIN below, which is applied to all three observation streams at once
# and can be re-tuned without a fresh download. Set this only to shrink what
# GBIF is asked to prepare in the first place.
GBIF_YEAR_MIN <- NULL
# Amsterdam's bbox turns up records that are not field observations of urban
# biota: 27,642 MATERIAL_SAMPLE rows are 16S microbial sequences (MiCoDa),
# FOSSIL_SPECIMEN is self-explanatory, and LIVING_SPECIMEN would place zoo and
# botanical-garden animals in whichever hex holds Artis. Excluding them keeps
# richness a measure of what lives in a cell. Set to NULL to keep everything.
# PRESERVED_SPECIMEN is kept here but excluded downstream by OBS_EXCLUDE_BASIS:
# this vector feeds gbif_predicate_hash(), so narrowing it would invalidate every
# cached archive and force a re-download of ~2 GB across the four cities.
GBIF_BASIS_OF_RECORD <- c("HUMAN_OBSERVATION", "PRESERVED_SPECIMEN", "OCCURRENCE")

# ── Observation quality gates ───────────────────────────────────────────────
# Applied once, to all three streams together, in load_obs_for_tiling()
# (02_habitat/process_tile.R). One place rather than three, so iNaturalist, GBIF
# and app records are held to the same standard instead of to whatever each
# upstream API happened to offer, and so re-tuning any of these needs a stage-2
# re-run rather than a fresh download.
#
# Positional accuracy. The analytical cell is 20 m across, so a record whose own
# metadata says it cannot be placed within 20 m is not evidence about a
# particular hexagon. Measured on the current GBIF archives: stated uncertainty
# is worse than 1 km for 71.2% of Amsterdam's records, 42.9% of Gent's and 9.4%
# of Yokohama's, and the worst stated values run to 2,700 km — country
# centroids, currently assigned to a named hex.
OBS_MAX_ACCURACY_M <- 30
# Most records state no accuracy at all: 91.6% in Porto, 83.4% in Yokohama.
# Dropping those would discard the GBIF stream in two of four cities, so unknown
# accuracy is downweighted rather than deleted. This multiplies
# observation_weight, and process_tile.R takes the *maximum* weight per
# (cell, taxon), so a species also recorded precisely is not penalised — the
# discount bites only where every record of that species in that cell is of
# unknown precision. Uncalibrated, like the habitat weights: sweep it before
# citing anything that depends on it.
OBS_UNKNOWN_ACCURACY_WEIGHT <- 0.5
# iNaturalist randomises the coordinates of obscured records within roughly a
# 0.2-degree box — tens of kilometres. That is not imprecision a threshold can
# filter, because the published point is not where the organism was, so these
# are dropped outright. Requires a stage-1 re-run: archives fetched before the
# geoprivacy fields were captured cannot be screened retrospectively.
OBS_DROP_OBSCURED <- TRUE
# Recency. Records are matched against Sentinel-2 NDVI and Landsat LST, so one
# predating that imagery is compared to a landscape that did not exist when it
# was made. 2015 is the Sentinel-2 MSI operational start, which is why the floor
# sits there rather than at a round number. Retains 94.6% of Porto's GBIF
# records, 81.9% of Amsterdam's, 54.4% of Gent's, 34.0% of Yokohama's. Yokohama
# is already the sparsest city and the weakest fit; override per city in
# pipeline/cities/<city>.R if that cost leaves too few rows to fit.
OBS_YEAR_MIN <- 2015L
# Excluded on import (01_ingest/ingest.R) rather than at the choke point,
# because basisOfRecord is a GBIF-only field and is dropped before the streams
# are bound. Preserved specimens are museum and herbarium material, routinely
# georeferenced from a place name, which cannot support a 20 m cell.
OBS_EXCLUDE_BASIS <- c("PRESERVED_SPECIMEN")
# osmdata defaults to overpass.kumi.systems, which is often overloaded and
# retries with 60 s backoff. Prefer overpass-api.de; fall back if it is busy:
# https://wiki.openstreetmap.org/wiki/Overpass_API#Public_Overpass_API_instances

OVERPASS_URL <- "https://overpass-api.de/api/interpreter"
OVERPASS_FALLBACK_URLS <- c(
  "https://lz4.overpass-api.de/api/interpreter",
  "https://z.overpass-api.de/api/interpreter",
  "https://overpass.kumi.systems/api/interpreter",
  "https://maps.mail.ru/osm/tools/overpass/api/interpreter"
)
OVERPASS_RETRIES      <- 5L    # attempts per endpoint before moving on
OVERPASS_RETRY_WAIT   <- 45L   # seconds between retries (Overpass rate-limits)
OVERPASS_QUERY_DELAY  <- 20L   # pause between successive Overpass queries

# Re-use existing OSM extracts on re-runs instead of hitting Overpass again.
OSM_SKIP_IF_EXISTS   <- TRUE

# ── Grid resolution ───────────────────────────────────────────────────────────
# Primary spatial unit. All modelling, analysis, storage, and display use this
# single 20 m hex grid; do not introduce secondary analytical grid resolutions.

CELL_SIZE <- 20   # metres

# ── Path accessibility / survey effort ───────────────────────────────────────
# Effort correction uses OSM pedestrian path density. A 20 m hex is ~350 m², so
# a path centreline only clips a narrow ribbon of cells: testing for a strict
# intersection marks a cell one hex off a footway as unsampled even though it is
# plainly observable from that footway. Measure path length in a neighbourhood
# around the cell centroid instead, and require a real minimum length so a stray
# OSM geometry fragment cannot pass as an access point.
PATH_RADIUS_M <- 40   # neighbourhood radius for path length (~2 hex rings)
MIN_PATH_M    <- 50   # minimum path length in that neighbourhood to count as sampled

# ── Traffic emissions exposure ───────────────────────────────────────────────
# Road-traffic emissions proxy, built only from OSM geometry so it is available
# for every city. This is a DEMAND-side pressure indicator (who is exposed), not
# a habitat input: it must never feed habitat_quality or intervention_score, or
# it contaminates the ecological residual. See docs/methodology.md.
#
# Deliberately distinct from `noise`, which also blends road density and
# proximity but answers a different question:
#   - emissions scale with traffic volume and heavy-vehicle share, not with
#     speed, so motorways/trunks carry far more relative weight here than in
#     road_weight()
#   - the near-road increment for NO2 decays to background within tens of
#     metres, hence a 40 m decay against road_proximity's 60 m
#   - rail is excluded outright: electrified rail, tram and metro emit
#     essentially nothing, where `noise` weights rail at 3
#   - a street-canyon term has no equivalent in `noise` — the same emissions
#     trapped between buildings produce higher concentrations than in the open
#
# UNCALIBRATED. These weights are reasoned defaults, replaced in Phase B by
# values fitted to Telraam counts in Gent, and swept in
# pipeline/sensitivity/sweep_traffic_exposure.R.
TRAFFIC_EMISSION_WEIGHTS <- c(
  motorway      = 10,
  trunk         = 10,
  primary       = 6,
  secondary     = 4,
  tertiary      = 2.5,
  residential   = 1,
  unclassified  = 1,
  service       = 0.4,
  living_street = 0.4
)
TRAFFIC_EMISSION_WEIGHT_DEFAULT <- 1

TRAFFIC_NEAR_ROAD_RADIUS_M <- 150  # beyond this, treat the near-road increment as zero
TRAFFIC_NEAR_ROAD_DECAY_M  <- 40   # e-folding distance of the near-road increment

# Fixed reference values, NOT city-wide min/max. rescale01() is relative, so a
# layer built on it makes every city's worst cell 1.0 and cross-city comparison
# meaningless — which would also make the Gent/Amsterdam calibration
# untransferable to Porto and Yokohama. These divisors give an absolute scale.
TRAFFIC_NEAR_ROAD_REF <- 10    # near-road units: a cell on a motorway edge
TRAFFIC_DENSITY_REF   <- 6000  # weighted road metres per hectare
# 6000, not 3000: a 20 m hex is ~0.0346 ha, so a single centreline crossing it
# contributes ~578 weighted m/ha per unit of emission weight. At a 3000
# reference both a primary road (~3470) and a motorway (~5780) saturate the
# density term at 1.0, erasing the distinction exactly where an emissions
# layer most needs it. At 6000 they separate (~0.58 vs ~0.96).

# Set from evidence, not judgement. Regressing modelled NO2 on these predictors
# across Gent (ATMO-Street) and Amsterdam (RIVM) and standardising by each
# predictor's spread gives the effect of a 1-SD change, in ug/m3:
#
#                  near_road_em   road_density_em   canyon
#   gent                  1.351            -0.025    0.743
#   amsterdam             1.092            -0.250    0.209
#   share of |effect|     0.671             0.087    0.243
#
# The first weights here were 0.45 / 0.35 / 0.20, reasoned before that evidence
# existed. Density was not merely over-weighted: its measured effect is
# NEGATIVE in both cities, so a positive 0.35 was wrong-signed. It keeps a small
# positive weight rather than zero because this layer is a traffic-pressure
# index, not an NO2 estimate, and road quantity within a cell is part of what it
# is meant to express — zeroing it would overfit the index to air quality.
#
# Effect of the change (sensitivity/sweep_traffic_exposure.R): Spearman 0.985
# (Porto) and 0.994 (Gent) against the old weights, with 80% and 87% of the top
# decile retained — the ranking survives, the top end reshuffles somewhat.
TRAFFIC_W_NEAR    <- 0.65
TRAFFIC_W_DENSITY <- 0.10
TRAFFIC_W_CANYON  <- 0.25

# ── Telraam calibration (Gent only) ──────────────────────────────────────────
# Telraam is a citizen-science traffic-counting network, dense in Flanders. It
# is used ONCE, offline, to replace the reasoned TRAFFIC_EMISSION_WEIGHTS above
# with values fitted to measured counts (pipeline/calibration/). The counts are
# never exported; only the fitted weights are committed.
#
# Sensors are volunteer-mounted in windows, so coverage is heavily biased
# toward residential streets. Motorway and trunk classes will have few or no
# sensors — by construction, since you cannot mount one facing a motorway. The
# fit therefore MERGES with the defaults above rather than replacing them, and
# records per class which source won.
TELRAAM_WINDOW_DAYS <- 90L        # length of the count window
TELRAAM_WINDOW_END  <- NA_character_  # "YYYY-MM-DD" to pin the window, NA = today
TELRAAM_CHUNK_DAYS  <- 30L        # request size; per-hour reports get large fast
TELRAAM_QUERY_DELAY <- 0.5        # seconds between calls; be a good citizen
TELRAAM_RETRY_WAIT  <- 5L         # seconds, multiplied by attempt number
TELRAAM_MIN_UPTIME  <- 0.5        # drop hours where the sensor watched < half the hour
TELRAAM_MIN_HOURS   <- 200L       # minimum qualifying hours for a segment to count
TELRAAM_MIN_SEGMENTS_PER_CLASS <- 5L  # below this, keep the reasoned default
TELRAAM_MATCH_TOLERANCE_M <- 25   # max distance when matching a segment to an OSM way
# Heavy vehicles emit far more NOx and PM per vehicle than cars. This converts
# a heavy count into car-equivalents before volumes are compared across road
# classes. Order-of-magnitude, not calibrated — swept alongside the composite
# weights in pipeline/sensitivity/sweep_traffic_exposure.R.
TELRAAM_HEAVY_FACTOR <- 10

# Fitted weights, when calibration has been run, override the reasoned defaults
# above — per class, so a class the fit could not cover keeps its default.
local({
  path <- file.path(PIPELINE_ROOT, "calibration", "emission_weights.json")
  if (!file.exists(path)) return(invisible(NULL))
  fitted <- tryCatch(jsonlite::fromJSON(path), error = function(e) NULL)
  if (is.null(fitted) || is.null(fitted$weights)) {
    warning("calibration/emission_weights.json unreadable — keeping default emission weights.",
            call. = FALSE)
    return(invisible(NULL))
  }
  w <- unlist(fitted$weights)
  src <- unlist(fitted$source)
  known <- intersect(names(w), names(TRAFFIC_EMISSION_WEIGHTS))
  if (length(known) == 0L) {
    warning(
      "calibration/emission_weights.json has no recognisable road-class names ",
      "(is `weights` a JSON object rather than an array?) — keeping defaults.",
      call. = FALSE
    )
    return(invisible(NULL))
  }
  updated <- TRAFFIC_EMISSION_WEIGHTS
  updated[known] <- as.numeric(w[known])
  assign("TRAFFIC_EMISSION_WEIGHTS", updated, envir = globalenv())
  n_fit <- if (is.null(src)) NA_integer_ else sum(src[known] == "telraam")
  message(sprintf(
    "[config] Emission weights from calibration: %d of %d classes measured, rest default",
    n_fit, length(known)
  ))
})

# ── Habitat-resistance connectivity ──────────────────────────────────────────
# Corridors run on a hex-adjacency graph weighted by habitat resistance, NOT on
# the pedestrian path network. Paths model *observer effort* (where people walk,
# hence where records come from) and stay confined to the effort correction
# above; they are not a model of where wildlife can move. Reusing them for
# corridors ranked busy streets as prime habitat links and made green space with
# no footway invisible. See docs/methodology.md section 9.
#
# Permeability is the cell's vegetated share:
#   permeability = vegetation
# (until 2026-10-07 vegetation * (1 - built_fraction_wc), which counted built
# ground twice — see cell_permeability() in 04_connectivity/connectivity_load.R).
# docs/methodology.md originally specified resistance as 1 - habitat_quality.
# That does not work: habitat_quality is an NDVI-led blend with almost no
# dynamic range (Amsterdam IQR 0.436-0.598) and it scores a cell that is 87.5%
# built and 3.3% vegetated at 0.515. Resistance built from it spans only ~8.6
# to ~11.7 city-wide — a near-uniform lattice, on which betweenness degenerates
# into geometry and scatters isolated "corridor" cells. Measured on Amsterdam:
# 1 - habitat_quality left 205 isolated top-decile cells; the formula above
# leaves 5.
#
# Resistance is floored at 1 so ideal habitat still costs its real length in
# metres, rising linearly to CONN_MAX_RESISTANCE at zero permeability.
# Zero-cost edges would make shortest paths degenerate, so the floor is
# structural, not cosmetic.
CONN_MAX_RESISTANCE   <- 20    # step cost at permeability = 0, relative to ideal = 1

# Shape of the permeability -> resistance curve: negative exponential,
#   resistance = R - (R - 1) * (1 - exp(-c p)) / (1 - exp(-c)),
# after Keeley, Beier & Gagnon (2016, Landscape Ecology 31:2151), who found
# nonlinear transforms of habitat suitability fit movement better than linear
# ones. 0 is linear. Linear made partial cover nearly a wall: a cell with a line
# of trees over 8% of it cost 18.5 of 20, so routes could not follow street
# trees, quays or verges. Tested 2026-10-07 (c = 0 / 4 / 8): cells with
# vegetation in mostly built ground carrying a route went 14% -> 41% -> 42% in
# Amsterdam, 15 -> 41 -> 43% Porto, 6 -> 28 -> 30% Gent, 17 -> 22 -> 33%
# Yokohama, with corridor ranks agreeing with linear at rho 0.86-0.94 for c = 4
# and 0.79-0.89 for c = 8. c = 8 added little beyond 4 and spread importance
# thinly (isolated top-decile cells in Gent 88 -> 235 -> 428). Uncalibrated,
# like CONN_MAX_RESISTANCE.
CONN_RESISTANCE_SHAPE <- 4

# CONN_MAX_RESISTANCE is uncalibrated and the published ranking is highly
# sensitive to it: sweeping 5-100 leaves only 5% of Amsterdam's baseline top-20
# intact at R = 100 (docs/sensitivity-analysis.md section 1). There is no single
# right value — a fox crosses a road at low cost, a ground beetle at very high
# cost, and this graph stands in for every taxon at once.
#
# So the ranking is reported with a robustness measure rather than as a single
# authoritative list. corridor_importance is recomputed across this set, and
# 05_residuals/residuals.R derives rank_stability from it.
#
# This does NOT make the ranking more accurate — there is no ground truth to
# move closer to. It identifies which cells rank highly regardless of the
# assumption, which is a different and weaker claim, and the honest one.
# intervention_rank itself stays at CONN_MAX_RESISTANCE for continuity.
CONN_ENSEMBLE_R <- c(5, 10, 20, 30, 50, 100)

# A cell counts as "top" at a given R if it is in the top N by intervention
# score at that R. A FIXED COUNT, not a fraction: the number of scored cells
# collapses as R rises (Porto: 32,551 cells carry routes at R = 5, 7,142 at
# R = 100), so a 10% threshold meant "top 3,255" in one run and "top 714" in
# another, and a cell sitting 700th counted as stable. That produced a
# reassuring 18-of-20 for Porto while docs/sensitivity-analysis.md reports only
# 0.45 top-20 retention at R = 100 — the metric was measuring nothing.
#
# Match TOP_N in 05_residuals/residuals.R: the short-list is the decision, so
# the stability question is "would this cell be on the short-list whatever R
# turns out to be?"
RANK_STABILITY_TOP_N <- 20L

# Cells at or below this permeability are walls: nothing disperses through
# them, so they are dropped from the graph rather than carried as very-high-cost
# nodes. In a dense city this is most of the grid (Amsterdam keeps 16.5k of
# 53.9k cells), which is both ecologically correct and what makes the job cheap.
# Walls leave the corridor ranking as NA, not as a weak-but-present value.
CONN_MIN_PERMEABILITY <- 0.05

# Dispersal cutoff in effective metres (1 unit = 1 m through ideal habitat).
# Unbounded betweenness assumes an organism routes across the entire AOI to
# reach anywhere else; real dispersal is limited, and on a 259k-cell grid the
# unbounded computation does not finish. 500 m suits small urban birds,
# pollinators and generalist mammals — roughly 25 cells of ideal habitat.
CONN_DISPERSAL_M      <- 500


# ── Derived ecological network (nodes + corridor centrelines) ─────────────────
# The 20 m cells remain the analytical surface; this is the simplified network
# drawn on top of them at overview and transition zooms.
#
# Nodes are habitat cores — connected areas of high-corridor-importance cells,
# one node per core, tiered by area. Corridors are least-cost routes between
# neighbouring nodes across the *whole* resistance surface, so a route may pass
# through degraded ground; the cost ceilings below are what stop that becoming a
# fictional connection across the city.
#
# The earlier version cut the graph at NET_CORE_IMPORTANCE *before* deriving any
# topology, which made a city-scale network structurally impossible: Porto came
# out as 130 disconnected islands and 420 segments with a median length of 84 m.
NET_CORE_IMPORTANCE     <- 0.5   # corridor_importance floor for habitat-core membership
NET_CORE_MIN_AREA_HA    <- 0.4   # smaller cores cannot anchor a node at all
NET_MAJOR_AREA_HA       <- 8     # core area that earns a major node
NET_SECONDARY_AREA_HA   <- 2     # ... and a secondary node

# Node count scales with AOI extent, not with how green the city happens to be.
# Keyed to a cell-count threshold instead, Porto drew 160 secondary nodes against
# Amsterdam's 84 for no ecological reason, and the two maps stopped being
# comparable.
NET_NODES_PER_KM2       <- 1.5
NET_NODES_MIN           <- 12
NET_NODES_MAX           <- 40

# Candidate connections: Delaunay neighbours only (k-nearest as a fallback when
# triangulation is unavailable). All-pairs routing would be affordable at this
# node count but produces a bundle of near-parallel routes between everything,
# which pruning then has to undo. Delaunay also guarantees the candidate set is
# connected before the distance ceiling is applied.
NET_CANDIDATE_K         <- 4     # fallback neighbours per node
NET_MAX_LINK_M          <- 2500  # straight-line ceiling on a candidate pair

# Cost ceilings — the counterweight to routing through degraded ground. Cost is
# in effective metres (1 = 1 m of ideal habitat, up to CONN_MAX_RESISTANCE
# through a near-wall), so cost / geometric length is the route's mean
# resistance. Without a ceiling, every node pair has *some* least-cost path and
# the map trades true-but-trivial fragments for clean-looking fictions.
NET_MAX_ROUTE_RESISTANCE <- 14     # reject a route whose mean resistance exceeds this
NET_MAX_ROUTE_COST_M     <- 40000  # ... or whose absolute effective cost does

# Pruning. The backbone is a minimum spanning tree over route cost; a non-tree
# link survives only if it is much cheaper than the detour the tree forces, and
# only if it does not retrace a route already kept.
NET_REDUNDANCY_RATIO    <- 0.6   # keep an extra link at < this fraction of the tree detour
NET_MAX_ROUTE_OVERLAP   <- 0.5   # ... unless it reuses more than this share of kept cells

# Corridor quality, as the mean vegetation share (permeability) of the route's
# cells. Interpretive breaks, not sourced: a route at least 80% vegetated is
# "strongest", 65% "strong", 50% "moderate", below that "weak". There is no
# "fragmented" class — NET_MAX_ROUTE_RESISTANCE rejects a route that bad, and a
# corridor that is broken rather than merely poor is described by its
# bottleneck sections instead of by its average.
# Until 2026-10-07 these were mean-resistance breaks (3, 6, 10). Resistance
# depends on CONN_RESISTANCE_SHAPE: under the nonlinear curve 44 of Gent's 46
# corridors were "strongest" and Amsterdam's moderate and weak classes fell from
# 30 sections to 1. A vegetation share means the same under any curve.
NET_STRENGTH_BREAKS     <- c(0.8, 0.65, 0.5)  # strongest | strong | moderate | weak

# Bottlenecks: a run of genuinely hostile cells inside an otherwise useful
# corridor. Carved out of the line as its own section, so the corridor keeps one
# dominant colour and the interruption is explicit rather than being averaged
# away or repainted every few metres.
# 120 m is ~6 cells: an arterial road and its verges, not a gap between shrubs.
# At 60 m two thirds of corridors carried a break and the line went back to
# changing colour every few hundred metres.
NET_BOTTLENECK_PERMEABILITY <- 0.2
NET_BOTTLENECK_MIN_M        <- 120
NET_MIN_SECTION_M           <- 40  # absorb shorter sections into their neighbour

# Geometry. The simplify tolerance has to stay well under the 20 m cell pitch:
# at 6 m Douglas-Peucker ate the curvature the smoother had just produced and
# left a 240 m corridor as four vertices, i.e. a polyline of straight dashes.
NET_SMOOTH_PASSES       <- 2     # corner-cutting passes on centreline geometry
NET_SIMPLIFY_M          <- 2     # Douglas-Peucker tolerance after smoothing

# ── Patch connectivity: dPC and its connector fraction ───────────────────────
# Each habitat patch's share of the city's habitat availability (probability of
# connectivity, PC: Saura & Pascual-Hortal 2007), split into intra, flux and
# connector fractions (Saura & Rubio 2010). The connector fraction is how much
# connectivity between *other* patches runs through this one — its role as a
# stepping stone. 04_connectivity/patch_connectivity.R; docs/methodology.md §9b.
#
# Patches are connected cells at or above PATCH_MIN_VEGETATION, kept at
# PATCH_MIN_AREA_HA or more (about 3 cells), which holds 91-96% of such cells in
# the four cities. Thinner green — street trees, verges — is not a patch: it is
# the cheap ground between patches that CONN_RESISTANCE_SHAPE opened up, and the
# cell-level corridor_importance scores it.
#
# Distances are least-cost, edge to edge, over the corridors' resistance
# surface (build_routing_graph()). Only the two end patches are free to cross;
# any other patch costs its own resistance — otherwise removing it would never
# lengthen a path and no patch could score as a connector. Link probability
# exp(-theta d), with p = PATCH_P_AT_DISPERSAL at CONN_DISPERSAL_M, so patches
# and corridors share one dispersal assumption; links beyond PATCH_MAX_LINK_M
# (p < 0.0025) are dropped. Choices, not calibrations: sensitivity-tested.
PATCH_MIN_VEGETATION  <- 0.5
PATCH_MIN_AREA_HA     <- 0.1
PATCH_P_AT_DISPERSAL  <- 0.05
PATCH_MAX_LINK_M      <- 1000

# Shared st_make_grid() phase anchor. spatial_base.R (whole-AOI grid) and
# process_tile.R (per-tile halo grid) must both offset from this exact point,
# or adjacent tiles' hexagons fall out of phase and leave a seam along every
# core_tiles.gpkg boundary.
HEX_GRID_ORIGIN <- sf::st_bbox(
  sf::st_transform(
    sf::st_as_sfc(sf::st_bbox(c(
      xmin = unname(BBOX_CITY["xmin"]), ymin = unname(BBOX_CITY["ymin"]),
      xmax = unname(BBOX_CITY["xmax"]), ymax = unname(BBOX_CITY["ymax"])
    ), crs = 4326)),
    CRS_LOCAL
  )
)[c("xmin", "ymin")]

# ...but offset alone is NOT enough to pin the phase, which is why the seam
# survived HEX_GRID_ORIGIN. sf:::make_hex_grid() reduces the anchor modulo
# dx (= cellsize/sqrt(3)) while the hex *centre* lattice repeats every 3*dx,
# so the surviving phase is floor((anchor - extent_corner)/dx) %% 3 — a
# function of each tile's own extent, not of the anchor. With flat_topped =
# FALSE (st_make_grid's default) that axis is output Y, so north-south
# neighbouring tiles drift by 5.77 m or 11.55 m. Snap the extent corner onto
# the lattice period first and offset then lands at phase zero everywhere.
#
# Pass the result straight to st_make_grid(square = FALSE, offset = origin).
# Takes origin/cell_size explicitly rather than reading the globals so it
# stays safe to call inside the furrr tile workers.
hex_lattice_extent <- function(x, origin, cell_size) {
  bb <- sf::st_bbox(x)
  # x period is 2*dy = cell_size; y period is 3*dx = sqrt(3)*cell_size.
  period <- c(cell_size, sqrt(3) * cell_size)
  # The -0.5 keeps the corner half a period away from make_hex_grid()'s own
  # floor() boundary: sqrt(3)*cell_size / (cell_size/sqrt(3)) is not exactly
  # 3 in doubles, so landing on an exact multiple flips the phase back on
  # floating-point noise. Grow the far corner so the snap never clips cells.
  sf::st_as_sfc(sf::st_bbox(
    c(
      xmin = origin[[1]] + (floor((bb[["xmin"]] - origin[[1]]) / period[1]) - 0.5) * period[1],
      ymin = origin[[2]] + (floor((bb[["ymin"]] - origin[[2]]) / period[2]) - 0.5) * period[2],
      xmax = bb[["xmax"]] + period[1],
      ymax = bb[["ymax"]] + period[2]
    ),
    crs = sf::st_crs(bb)
  ))
}

# ── Biodiversity index parameters ───────────────────────────────────────────
# Legacy transparency field only. It no longer scales expected richness at
# either scale; it is exported so consumers can see the historical ceiling.
# This is an index, not a calibrated species distribution model.

MAX_EXPECTED_RICHNESS <- 350L

# ── Expected richness model ──────────────────────────────────────────────────
# expected_richness is the *conditional expectation of the observed quantity*,
# fitted per city, so that ecological_residual = expected - observed is a real
# residual with the same units on both sides.
#
# The fit is a quasi-Poisson GLM with a log link and log(effort) as an offset —
# the standard form for a count observed under varying effort. It replaced OLS on
# the pre-divided ratio, which predicted a negative richness for 19.5% of Porto's
# sampled cells (clamped to 0, making the residual there just -observed) and
# understated the relationship badly: OLS R² 0.0148 against explained deviance
# 0.1987 at hex scale, 0.0532 against 0.2771 at patch scale. Note that because a
# log link minimises deviance rather than squared error, the raw gap is NOT
# centred on the response scale — it is positive in ~90% of sampled cells, which
# is why nature_gap_score centres each term itself (score_scaling.R) and why
# underperformance is floored at the sampled median rather than at zero.
#
# It replaces a fixed weighted-index formula that multiplied a [0,1] quality
# blend by an arbitrary constant. At hex scale that constant was
# SPECIES_AREA_C * (CELL_SIZE^2)^SPECIES_AREA_Z ≈ 53.7, which put "expected" on
# a ~20-per-cell scale while observed richness (species per log-metre of path)
# sits near 0.05. Subtracting the second from the first is not a leftover of
# anything: measured on the 2026-08-19 exports, ecological_residual correlated
# with expected_richness at 0.999 in all three cities, observations accounted
# for 0.1-0.3% of its variance, and it was positive in 99.99% of sampled cells.
# See docs/methodology.md §6 and §7.
#
# Below these sample sizes the fit is refused and a constant rate is used
# instead (sum(response) / sum(exposure), the constant-rate MLE). That keeps both
# sides in the same units and is recorded as a fallback in PROC_EXPECTED_MODEL
# rather than failing silently.
EXPECTED_MODEL_MIN_CELLS   <- 30L   # sampled hexes required to fit at hex scale
EXPECTED_MODEL_MIN_PATCHES <- 8L    # sampled patches required to fit at patch scale

# Residual window (docs/methodology.md §7.1). For R = expected - observed, the
# variance R shares with each side is fixed by lambda = Var(expected) /
# Var(observed): below the lower bound R is mostly the observation with its sign
# flipped, above the upper bound mostly the model. Reported per run in the
# export manifest (residual_diagnostics.R); nothing is gated on it.
RESIDUAL_WINDOW_LAMBDA <- c(lower = 0.25, upper = 4)

# Species-area power law parameters. Used by patch_aggregation.R only: patch
# area genuinely varies, so an area term is meaningful there. SPECIES_AREA_Z is
# retained as the documented ASSUMPTION for the exponent (it sits within the
# general 0.2–0.3 species-area range and is not calibrated or sourced here —
# see docs/methodology.md §6.2). SPECIES_AREA_C is no longer used: the patch
# model fits the area term's coefficient from the data instead of asserting a
# tuning constant. It is kept for reproducibility records and back-compatibility.
SPECIES_AREA_Z <- 0.25
SPECIES_AREA_C <- 12

# ── Opportunity gap (05_opportunity/opportunity_gap.R) ──────────────────────
# How many more native species a place's surroundings would support with the
# tree and vegetation cover that similar places in the city already reach. Per
# species occupancy models, fitted on blocks from visit-based detection, then
# read per 20 m cell over a window (docs/methodology.md §15). Settings are the
# ones validated in pipeline/sensitivity/prototype_opportunity_gap.R on Porto and
# Gent; change them only with a rerun of that script.
OPPORTUNITY_BLOCK_M        <- 250    # model sites: square blocks
OPPORTUNITY_WINDOW_M       <- 125    # each cell reads the habitat within this radius
# A record placed to within half a block is evidence about the block. The 30 m
# OBS_MAX_ACCURACY_M is set for the 20 m cell and drops half of Porto's
# iNaturalist records, so this stage gates at its own scale.
OPPORTUNITY_MAX_ACCURACY_M <- 125
OPPORTUNITY_PERIOD_START   <- as.Date("2019-01-01")
OPPORTUNITY_MIN_SITES      <- 10L    # blocks a species must be recorded at to be modelled
OPPORTUNITY_CV_FOLDS       <- 5L
# The records test holds out whole squares, so a block is never predicted from
# the blocks beside it, and averages several ways of dealing the squares into
# folds: with one, the label could turn on the seed (Amsterdam's birds passed
# 1 of 5 random splits and 5 of 5 by square). A multiple of the block size.
OPPORTUNITY_CV_SQUARE_M    <- 1000
OPPORTUNITY_CV_REPEATS     <- 5L
# Processes that share the species fits; each holds a copy of the visits.
OPPORTUNITY_CORES          <- as.integer(Sys.getenv("OPPORTUNITY_CORES", unset = "4"))
OPPORTUNITY_SEED           <- 20261005L
# Every group counts. classify_taxon_group() labels; "mammal" there is every
# vertebrate but birds (mammals, reptiles, amphibians, fish) and "other" is
# what it leaves unclassified (molluscs, crustaceans, myriapods, worms, ...). Each group is
# labelled per city by its own records test rather than left out: "checked",
# "mismatch" (tested, did not match the records), "unclear" (tested, too
# uncertain to say either) or "insufficient" (too few well-recorded blocks to
# test). Native species too rarely recorded to model are listed per cell as
# recorded instead (OPPORTUNITY_RARE_LISTED).
OPPORTUNITY_GROUPS         <- c("bird", "mammal", "plant", "insect", "fungi", "other")
OPPORTUNITY_RARE_LISTED    <- 10L    # rare species named per cell, rarest first
# The gap compares each window with real windows that are alike but greener:
# greenness is the mean of these four measures (standardised as in the
# models); "greener" is the top quarter of windows with the same land use;
# "alike" is the OPPORTUNITY_MATCH_K nearest of those in the covariates
# greening does not change.
OPPORTUNITY_HABITAT_LEVER  <- c("tree", "grass_shrub", "canopy_height", "veg_fraction")
OPPORTUNITY_HABITAT_Q      <- 0.75   # greener quarter: at or above this quantile of the same land use
OPPORTUNITY_MATCH_K        <- 25L
OPPORTUNITY_MATCH_VARS     <- c("water", "water_proximity", "noise", "traffic", "light", "log_cells")
# Validation, rerun every time (pass/fail recorded in PROC_OPPORTUNITY_MODEL).
OPPORTUNITY_WELL_RECORDED_P <- 0.5   # P(recorded at least once | present) for a well-recorded block
OPPORTUNITY_N_PERM         <- 200L
OPPORTUNITY_PASS_RHO       <- 0.2
# Range of rho: squares resampled with replacement, since neighbouring blocks
# are not independent evidence. records_label() turns rho and range into a label.
OPPORTUNITY_RANGE_LEVEL    <- 0.95
OPPORTUNITY_RANGE_DRAWS    <- 1000L
# Range given with each gap: how far it could move had other squares of the city
# been recorded more or less. Each cell's is first-order (gap_variance());
# citywide means need refits (gap_draws()), read on a sample of cells.
OPPORTUNITY_GAP_RANGE_LEVEL <- 0.80
OPPORTUNITY_GAP_REFITS      <- 100L
OPPORTUNITY_GAP_REFIT_CELLS <- 2000L
OPPORTUNITY_MIN_TEST_BLOCKS <- 20L
OPPORTUNITY_WOODLAND <- c("Erithacus rubecula", "Parus major", "Cyanistes caeruleus",
                          "Sylvia atricapilla", "Certhia brachydactyla",
                          "Aegithalos caudatus", "Columba palumbus")
OPPORTUNITY_BUILT_UP <- c("Passer domesticus", "Columba livia")

# ── Green focus: where councils should look among green places ───────────────
# 05_opportunity/green_focus.R; docs/methodology.md §16. Every green cell — one
# the map draws, in_render_grid() — gets two yes/no tests:
#   connectivity role  its patch is a stepping stone in the top FOCUS_STEPPING_PCT
#                      (dPC connector percentile, §9b), or the cell is in the
#                      top FOCUS_CORRIDOR_PCT of corridor_importance, or it lies
#                      on a corridor bottleneck, or — for thin green outside
#                      habitat patches (street trees, quays, verges) — it is in
#                      the top FOCUS_THIN_CORRIDOR_PCT of corridor_importance
#                      among thin green cells that carry routes. Ranked against
#                      the whole city, the big green areas take the top quartile
#                      and no canal-belt cell in Amsterdam had a role.
#   species recorded   at least one native species recorded within
#                      FOCUS_SPECIES_RADIUS_M (cell centroids), through the
#                      pipeline's own record gates (OBS_MAX_ACCURACY_M). 50 m:
#                      a record can sit 30 m from where it was made, so the
#                      cell alone would claim a precision the records lack.
# and an exposure hint, not a test: heat and disturbance (noise and traffic
# together — they move together, rho 0.76 in Amsterdam) ranked among the city's
# green cells, low below the first FOCUS_EXPOSURE_BREAKS, high above the second.
# Light is left out: it is an OSM tagging artefact, zero in 85% of Amsterdam's
# cells. Parks (OSM park, nature_reserve) are context, never a test.
# "Worth protecting" (species, no connectivity role) also needs exposure at or
# below FOCUS_PROTECT_MAX_EXPOSURE: a species within 50 m alone covered 46% of
# Amsterdam's green cells, the whole canal belt included. That rests on the
# literature on noise, roads and heat, not on the city's own species models,
# which show no clear sign (§16).
# Choices, not calibrations: green_focus.R reports class agreement when each moves.
# Green is in_render_grid() — the cells the Tree cover and Vegetation layers
# draw. Until 2026-10-07 any vegetated 0.5 m pixel or any canopy height above
# zero counted: 65% of Amsterdam's cells, rooftops and streets among them
# (canopy-only cells had a median canopy of 0.08 m — model noise).
FOCUS_STEPPING_PCT     <- 0.5
FOCUS_CORRIDOR_PCT     <- 0.75
FOCUS_THIN_CORRIDOR_PCT <- 0.5
FOCUS_PROTECT_MAX_EXPOSURE <- 0.5
FOCUS_SPECIES_RADIUS_M <- 50
FOCUS_EXPOSURE_BREAKS  <- c(1/3, 2/3)

# Introduced-species registers: the Global Register of Introduced and Invasive
# Species checklist per country (GBIF checklist datasets), and the island
# registers a national list folds in. Fetched by 01_ingest/introduced_species.R;
# the rule that combines them is introduced_species.R.
GRIIS_DATASET_BY_COUNTRY <- c(
  "Portugal"        = "61b67ae8-c623-42a9-9172-3283f2f1473b",
  "Belgium"         = "6d9e952f-948c-4483-9807-575348147c7e",
  "The Netherlands" = "6e74aa5e-d156-4fd9-9299-049307da6fe8",
  "Japan"           = "5c5a6e45-d510-45ed-b7bf-6d0624fac056"
)
GRIIS_ISLANDS_BY_COUNTRY <- list(
  "Portugal" = c(
    "Azores"  = "e69281bf-debf-4443-812f-3fb130673273",
    "Madeira" = "7c822f4a-3eb7-4956-af71-052a2c0167bc"
  )
)

# ── Input raster files ────────────────────────────────────────────────────────
# Raster inputs are downloaded/prepared by the scripts listed below before
# ingest reads them. Shared raster inputs live under pipeline/data/raw/.
# A city adds optional sources (canopy height, PlanetScope) through
# RASTER_DOWNLOADERS_EXTRA in its own file.

# AUTO_DOWNLOAD_RASTER_INPUTS=0 on the command line turns this off for a run
# that only refreshes observations. Ingest's raster sections then reuse the
# city's existing raw rasters and skip any shared source that is absent, rather
# than fetching it (Porto's ortho NDVI is 28 WMS tiles from DGT).
AUTO_DOWNLOAD_RASTER_INPUTS <- !identical(Sys.getenv("AUTO_DOWNLOAD_RASTER_INPUTS", "1"), "0")

if (!exists("RASTER_DOWNLOADERS_EXTRA")) RASTER_DOWNLOADERS_EXTRA <- character(0)

# National CIR orthophoto coverage is a property of the country, not of the
# city, so a city file should not have to remember it. Keyed on a normalised
# CITY_COUNTRY; every entry must be a real script carrying that country's own
# endpoint, layer/coverage name and band order — there is no generic "fetch
# CIR" path.
#
# Belgium is keyed here as one country but is covered only for Flanders: its
# orthophotos are regional (Digitaal Vlaanderen and SPW Wallonia are separate
# agencies) and this map has no room for a sub-national key. A Walloon city
# would therefore be routed to the Flemish downloader, which refuses AOIs
# outside its coverage envelope rather than fetching nodata. Brussels-Capital
# sits inside that envelope but is a hole in the Flemish mosaic; the downloader
# warns when an AOI comes back mostly nodata. Wallonia needs its own script.
#
# Countries absent here simply get no CIR. veg_fraction and ndvi_texture stay
# NA and connectivity falls back to the WorldCover tree/shrub/grass fractions —
# a handled, documented path (see 04_connectivity/connectivity_load.R).
#
# PlanetScope is deliberately NOT an automatic fallback for those countries.
# Ingest reads RAW_NDVI from S2_NDVI_FILE / S2_SAFE_DIR only, so its output
# would go unread, and with AUTO_DOWNLOAD_RASTER_INPUTS = TRUE it would place a
# paid Planet order on first run merely because a city file was added. It stays
# an explicit, per-city opt-in.
CIR_DOWNLOADER_BY_COUNTRY <- c(
  "netherlands" = "00_download/download_nl_cir_ndvi.R",
  "portugal"    = "00_download/download_pt_ortho_ndvi.R",
  "belgium"     = "00_download/download_be_flanders_cir_ndvi.R"
)

# Each CIR script hardcodes its service CRS and assigns ext()/crs() from the requested
# bbox with no reprojection, so a CRS_LOCAL mismatch misplaces the raster
# silently instead of erroring. Assert the pairing up front.
CIR_EXPECTED_CRS <- c(
  "netherlands" = "EPSG:28992",
  "portugal"    = "EPSG:3763",
  "belgium"     = "EPSG:31370"
)

# Trim and lowercase before stripping the article: doing it the other way
# round lets a leading space defeat the "The " strip and silently skip CIR.
cir_country_key <- sub("^the[[:space:]]+", "", tolower(trimws(CITY_COUNTRY)))

if (cir_country_key %in% names(CIR_DOWNLOADER_BY_COUNTRY)) {
  if (!identical(CRS_LOCAL, CIR_EXPECTED_CRS[[cir_country_key]])) {
    stop(sprintf(
      paste0(
        "%s has national CIR coverage, which requires CRS_LOCAL = \"%s\", ",
        "but %s sets \"%s\". Either correct CRS_LOCAL or drop the country ",
        "from CIR_DOWNLOADER_BY_COUNTRY."
      ),
      CITY_COUNTRY, CIR_EXPECTED_CRS[[cir_country_key]],
      basename(CITY_FILE), CRS_LOCAL
    ), call. = FALSE)
  }
  RASTER_DOWNLOADERS_EXTRA <- union(
    RASTER_DOWNLOADERS_EXTRA,
    CIR_DOWNLOADER_BY_COUNTRY[[cir_country_key]]
  )
}

RASTER_INPUT_DOWNLOADERS <- file.path(
  PIPELINE_ROOT,
  c(
    "00_download/download_worldcover.R",
    "00_download/download_sentinel2.R",
    "00_download/download_landsat_temp.R",
    RASTER_DOWNLOADERS_EXTRA
  )
)

# PLANETSCOPE NDVI Data

PLANET_NDVI_FILE <- file.path(
  DATA_IMPORT, "planetscope",
  paste0("planet_ndvi_", CITY_ID, ".tif")
)

# CANOPY HEIGHT META/WRI Data

CANOPY_HEIGHT_FILE <- file.path(
  DATA_IMPORT, "canopy_height",
  paste0("canopy_height_", CITY_ID, ".tif")
)

WC_FILE <- file.path(
  DATA_IMPORT, "worldcover",
  paste0("worldcover_", CITY_ID, ".tif")
)

# EMC-BUILT (Copernicus impervious surface fraction):
#   Download manually: https://human-settlement.emergency.copernicus.eu/dataDownload.php?ds=EMCbuiltS
#   File name expected by the pipeline: EMC_CITY_ID.tif
#   Example: EMC_porto.tif

EMC_FILE <- file.path(
  PIPELINE_ROOT, "data", "raw", "emc_built",
  paste0("EMC_", CITY_ID, ".tif")
)

NDVI_RES_M <- 10L

S2_NDVI_FILE <- file.path(
  DATA_IMPORT, "sentinel2",
  paste0("ndvi_", CITY_ID, ".tif")
)

# Country CIR orthophoto NDVI (Portugal DGT / Netherlands PDOK). DN-based,
# not reflectance-based — do not write this over RAW_NDVI / ndvi_idx.
# Produced by download_pt_ortho_ndvi.R or download_nl_cir_ndvi.R.
CIR_NDVI_FILE <- file.path(
  DATA_IMPORT, "nir",
  paste0("ndvi_", CITY_ID, ".tif")
)
# Pixels with CIR NDVI >= this count as vegetated when building veg_fraction.
# This is a DN threshold on an 8-bit visual product, not a reflectance NDVI cut.
CIR_VEG_NDVI_THRESHOLD <- 0.2

# Share of a cell's 0.5 m CIR pixels that must be vegetated for an otherwise
# unmapped hex to enter hexgrid.pmtiles at all. Distinct from the per-pixel
# threshold above: this is the per-cell coverage bar. See the justification at
# the hexgrid_render filter in 06_export/export.R before changing it.
CIR_VEG_RENDER_THRESHOLD <- 0.15

# The cells the map draws (hexgrid_render in 06_export/export.R): a named green
# space, WorldCover tree / shrub / grass / green at 10% or more, or CIR
# vegetation at CIR_VEG_RENDER_THRESHOLD or more — what the Tree cover and
# Vegetation layers show. The export filters with it, and
# 05_opportunity/green_focus.R takes it as "green", so the two cannot drift.
# Callers apply habitat_quality > 0 first, as the export does.
in_render_grid <- function(park_id, tree, shrub, grass, green_wc, veg) {
  wc <- suppressWarnings(pmax(tree, shrub, grass, green_wc, na.rm = TRUE))
  (!is.na(park_id) & park_id != "city-green") |
    dplyr::coalesce(wc, 0) >= 0.10 |
    dplyr::coalesce(veg, 0) >= CIR_VEG_RENDER_THRESHOLD
}

S2_SAFE_DIR <- file.path(DATA_IMPORT, "sentinel2")
S2_RED_BAND_PATTERN <- "B04_10m\\.jp2$"
S2_NIR_BAND_PATTERN <- "B08_10m\\.jp2$"

LST_FILE <- file.path(
  DATA_IMPORT, "landsat",
  paste0("lst_", CITY_ID, ".tif")
)

LST_DIR           <- file.path(DATA_IMPORT, "landsat")
LST_BAND_PATTERN  <- "(^[Ll][Ss][Tt]_.*\\.tif$|ST_B10\\.TIF$)"
LST_DN_SCALE      <- 0.00341802
LST_DN_OFFSET     <- 149

# Sub-windows of the same growing season used for Sentinel-2 NDVI
# (2023-04-01–2023-09-30, see download_sentinel2.R). Split into seasons so a
# single unusual weather event on one acquisition date can't dominate the
# thermal composite — each window is queried and processed independently.
LST_SEASON_WINDOWS <- c(
  "2023-04-01/2023-05-31",  # spring
  "2023-06-01/2023-08-31",  # summer
  "2023-09-01/2023-09-30"   # early autumn
)

# ── Derived data paths ────────────────────────────────────────────────────────
# Each city gets its own sub-folder so cities never overwrite each other's data.
# data/raw/ is shared for source rasters; city-specific outputs live under
# data/CITY_ID/.

DATA_ROOT   <- file.path(PIPELINE_ROOT, "data", CITY_ID)
DATA_RAW    <- file.path(DATA_ROOT, "raw")
DATA_PROC   <- file.path(DATA_ROOT, "processed")
DATA_EXPORT <- file.path(DATA_ROOT, "export")

for (d in c(DATA_RAW, DATA_PROC, DATA_EXPORT)) {
  dir.create(d, recursive = TRUE, showWarnings = FALSE)
}

# Processed ingest outputs (written by 01_ingest, read by 02+)
RAW_LANDCOVER  <- file.path(DATA_RAW, "landcover.tif")
RAW_IMPERVIOUS <- file.path(DATA_RAW, "impervious.tif")
RAW_NDVI       <- file.path(DATA_RAW, "ndvi.tif")
RAW_CIR_NDVI   <- file.path(DATA_RAW, "cir_ndvi.tif")
RAW_VEG_FRACTION <- file.path(DATA_RAW, "veg_fraction.tif")
RAW_LST        <- file.path(DATA_RAW, "lst.tif")
RAW_INAT       <- file.path(DATA_RAW, "inat_observations.gpkg")
RAW_GBIF       <- file.path(DATA_RAW, "gbif_observations.gpkg")
# Requested occ_download archives, cached by predicate hash so a re-run reuses
# the zip instead of queueing a fresh job on GBIF's side.
GBIF_DOWNLOAD_DIR <- file.path(DATA_RAW, "gbif_downloads")
# Download key + DOI of the archive behind RAW_GBIF, for citation.
GBIF_DOWNLOAD_META <- file.path(DATA_RAW, "gbif_download_meta.json")
RAW_SUPABASE_OBS <- file.path(DATA_RAW, "supabase_observations.gpkg")
RAW_OSM_GREEN  <- file.path(DATA_RAW, "osm_green_spaces.gpkg")
RAW_OSM_GROUND_VEG <- file.path(DATA_RAW, "osm_ground_veg.gpkg")
RAW_NATIONAL_GREEN <- file.path(DATA_RAW, "national_green_spaces.gpkg")
RAW_OSM_PATHS  <- file.path(DATA_RAW, "osm_paths.gpkg")
RAW_OSM_ROADS  <- file.path(DATA_RAW, "osm_roads.gpkg")
RAW_TELRAAM_SEGMENTS <- file.path(DATA_RAW, "telraam_segments.gpkg")
RAW_TELRAAM_TRAFFIC  <- file.path(DATA_RAW, "telraam_traffic.rds")
# Reference air-quality surface for the LUR calibration (Gent, Amsterdam only).
# Read locally, never exported — see pipeline/calibration/.
RAW_AIR_QUALITY <- file.path(DATA_RAW, "air_quality_reference.tif")
RAW_OSM_RAIL   <- file.path(DATA_RAW, "osm_rail.gpkg")
RAW_OSM_LAMPS  <- file.path(DATA_RAW, "osm_street_lamps.gpkg")
RAW_OSM_LIT_ROADS <- file.path(DATA_RAW, "osm_lit_roads.gpkg")
RAW_OSM_AMENITIES <- file.path(DATA_RAW, "osm_amenities.gpkg")
RAW_OSM_WATER  <- file.path(DATA_RAW, "osm_water.gpkg")
RAW_OSM_WATER_POLY <- file.path(DATA_RAW, "osm_water_poly.gpkg")

# Processed pipeline outputs
PROC_HEX_CELLS <- file.path(DATA_PROC, "hex_cells.gpkg")
PROC_HEX_CELLS_DISPLAY <- file.path(DATA_PROC, "hex_cells_display.gpkg")
PROC_GREEN_SPACES <- file.path(DATA_PROC, "green_spaces.gpkg")
PROC_GRID_HABITAT <- file.path(DATA_PROC, "grid_habitat.gpkg")
# Steps 02 and 03 both write get_tiled_results(), which carries habitat and
# observation columns together, so they share one file instead of two copies.
PROC_GRID_OBS     <- PROC_GRID_HABITAT
PROC_GRID_CONN    <- file.path(DATA_PROC, "grid_connectivity.gpkg")
PROC_CONNECTIVITY_GRAPH <- file.path(DATA_PROC, "connectivity_graph.rds")
PROC_NETWORK_NODES <- file.path(DATA_PROC, "connectivity_network_nodes.gpkg")
PROC_NETWORK_EDGES <- file.path(DATA_PROC, "connectivity_network_edges.gpkg")
PROC_PATCH_CONN    <- file.path(DATA_PROC, "patch_connectivity.parquet")
PROC_PATCH_CELLS   <- file.path(DATA_PROC, "patch_connectivity_cells.parquet")
PROC_PATCH_META    <- file.path(DATA_PROC, "patch_connectivity.json")
PROC_GREEN_SPACES_AGG <- file.path(DATA_PROC, "green_spaces_agg.gpkg")
PROC_GRID_RESID   <- file.path(DATA_PROC, "grid_residuals.gpkg")
PROC_CELL_ATTR    <- file.path(DATA_PROC, "cell_attributes.gpkg")
PROC_TOP_INTER    <- file.path(DATA_PROC, "top_interventions.csv")
PROC_HABITAT_TIF  <- file.path(DATA_PROC, "habitat_quality.tif")
PROC_CELL_TAXA    <- file.path(DATA_PROC, "cell_taxa.json")
# Fitted expected-richness model record (hex + patch blocks), written by
# 05_residuals and 05_patch, read by 06_export for the manifest.
PROC_EXPECTED_MODEL <- file.path(DATA_PROC, "expected_richness_model.json")
# Nature Gap score centring parameters (hex + patch blocks), written by
# 05_residuals and 05_patch, read by 06_export for the manifest. The score is
# within-city relative, so these are part of the published number.
PROC_SCORE_SCALING <- file.path(DATA_PROC, "score_scaling.json")
# Opportunity gap per cell, and its auditable record (settings, species, the
# introduced species left out and why, coefficients, validation). Written by
# 05_opportunity, read by 06_export.
PROC_OPPORTUNITY       <- file.path(DATA_PROC, "opportunity_gap.csv")
PROC_OPPORTUNITY_MODEL <- file.path(DATA_PROC, "opportunity_model.json")
PROC_GREEN_FOCUS       <- file.path(DATA_PROC, "green_focus.csv")
PROC_GREEN_FOCUS_MODEL <- file.path(DATA_PROC, "green_focus.json")
# Introduced-species caches, written by 01_ingest/introduced_species.R. The
# registers are per country and shared across cities; the iNaturalist flags
# are per city.
GRIIS_CACHE_DIR       <- file.path(DATA_IMPORT, "griis")
RAW_INAT_INTRODUCED   <- file.path(DATA_RAW, "inat_introduced.csv")

# ── Robust geometry helpers ────────────────────────────────────────────────────
# st_intersection()/st_union() on real-world OSM geometry against the hex grid
# can throw a GEOS TopologyException ("Ring edge missing") even when both
# inputs pass st_is_valid() — this is a numerical precision issue in the
# intersection algorithm itself (OSM coordinates carry far more decimal
# precision than a 20m hex grid needs), not just an input-validity problem.
# Snapping both operands to 1mm precision before validating fixes this in
# nearly all cases; a zero-width buffer is a last-resort fallback that forces
# GEOS to rebuild geometry topology from scratch. Available everywhere via
# config.R rather than duplicated per-file — use these in place of raw
# st_intersection()/st_union() wherever hex cells meet OSM-derived polygons.

# No leading dot: future/globals treats dot-prefixed names as hidden and
# won't auto-export them to multisession workers.
geom_precision_snap <- function(x, snap_precision_m = 0.001) {
  x |>
    sf::st_set_precision(1 / snap_precision_m) |>
    sf::st_make_valid()
}

safe_st_intersection <- function(x, y, snap_precision_m = 0.001, y_prepared = FALSE) {
  x_safe <- geom_precision_snap(x, snap_precision_m)
  # y_prepared lets callers reuse an already validity/precision-fixed y across
  # many calls (e.g. the same hex grid) instead of repeating that work each time.
  y_safe <- if (y_prepared) y else geom_precision_snap(y, snap_precision_m)
  tryCatch(
    sf::st_intersection(x_safe, y_safe),
    error = function(e) {
      message(
        "[safe_st_intersection] failed after validity+precision fix: ",
        conditionMessage(e), " — retrying with a zero-width buffer."
      )
      sf::st_intersection(sf::st_buffer(x_safe, 0), sf::st_buffer(y_safe, 0))
    }
  )
}

safe_st_union <- function(x, snap_precision_m = 0.001) {
  x_safe <- geom_precision_snap(x, snap_precision_m)
  tryCatch(
    sf::st_union(x_safe),
    error = function(e) {
      message(
        "[safe_st_union] failed after validity+precision fix: ",
        conditionMessage(e), " — retrying with a zero-width buffer."
      )
      sf::st_union(sf::st_buffer(x_safe, 0))
    }
  )
}

# ── Raster write options ───────────────────────────────────────────────────────
# GeoTIFF allows a tile larger than the image, and GDAL/terra read such a file
# without complaint — but Apple's ImageIO hangs on one, so a small output (a
# 30 m LST composite over a compact AOI is ~180 rows) becomes impossible to
# preview in Finder/QuickLook. Clamp each block dimension to the largest
# power-of-two tile that fits the raster; TIFF requires multiples of 16, so 16
# is the floor.
tiled_gdal_opts <- function(x, max_block = 256L, compress = "DEFLATE") {
  nr <- terra::nrow(x)
  nc <- terra::ncol(x)

  # Below 16 rows/cols no legal tile fits, so tiling can't be made safe —
  # write those striped instead.
  if (nr < 16L || nc < 16L) {
    return(c("TILED=NO", paste0("COMPRESS=", compress)))
  }

  fit_block <- function(n) {
    candidates <- c(256L, 128L, 64L, 32L, 16L)
    candidates <- candidates[candidates <= max_block]
    ok <- candidates[candidates <= n]
    if (length(ok) > 0L) ok[1L] else 16L
  }
  c(
    "TILED=YES",
    sprintf("BLOCKXSIZE=%d", fit_block(nc)),
    sprintf("BLOCKYSIZE=%d", fit_block(nr)),
    paste0("COMPRESS=", compress)
  )
}

# ── Mark config as loaded ─────────────────────────────────────────────────────
# Each pipeline script checks for this flag before re-sourcing config.
CONFIG_LOADED <- TRUE

message(sprintf("[config] City: %s (%s) | Cell size: %d m | CITY_ID: %s | aoi_mode: %s",
                CITY_NAME, CRS_LOCAL, CELL_SIZE, CITY_ID, aoi_mode))
