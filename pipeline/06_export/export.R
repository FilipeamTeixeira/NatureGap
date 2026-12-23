# NatureGap — Step 06: Export for Visualisation
# Converts processed outputs to Supabase-ready JSON + vector artifacts:
#   hexgrid.pmtiles, parks.geojson, park-stats.json
#
# Hex map layers are painted from PMTiles vector tiles. Full-city hex GeoJSON
# must not be uploaded or rendered by the frontend.

library(sf)
library(tidyverse)
library(jsonlite)
library(igraph)

if (!exists("CONFIG_LOADED")) source(here::here("config.R"))
source(here::here("score_scaling.R"), local = FALSE)
source(here::here("cell_taxa.R"), local = FALSE)
source(here::here("residual_diagnostics.R"), local = FALSE)

dir.create(DATA_EXPORT, recursive = TRUE, showWarnings = FALSE)

REPO_ROOT <- if (basename(PIPELINE_ROOT) == "pipeline") dirname(PIPELINE_ROOT) else PIPELINE_ROOT
DATA_VERSION <- Sys.getenv("NATUREGAP_DATA_VERSION", unset = "")
if (!nzchar(DATA_VERSION)) {
  DATA_VERSION <- format(Sys.time(), "%Y%m%dT%H%M%SZ", tz = "UTC")
}
GENERATED_AT <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")

STORAGE_EXPORT_ROOT <- file.path(REPO_ROOT, "pipeline-export")
VERSIONED_EXPORT_DIR <- file.path(STORAGE_EXPORT_ROOT, CITY_ID, DATA_VERSION)
CURRENT_POINTER_PATH <- file.path(STORAGE_EXPORT_ROOT, CITY_ID, "current.json")

PMTILES_SOURCE_LAYER <- "hexgrid"
PMTILES_REQUIRED_FIELDS <- c(
  "cellId",
  "parkId",
  "parkName",
  "impactScore",
  "natureGapScore",
  "expectedRichness",
  "ecologicalResidual",
  "ecologicalResidualNormalized",
  "habitatQuality",
  "observedRichness",
  "corridorImportance",
  "betweennessCentrality",
  "treeCover",
  "treeCoverNorm",
  "canopyHeightIdx",
  "heatExposure",
  "meanLst",
  "lstIdx",
  "landUseGreen",
  "landUseClass",
  "interventionRank",
  "ndviNorm",
  "lstNorm",
  "disturbanceNorm",
  "betweennessNorm",
  "corridorImportanceNorm",
  "residualNorm",
  "natureGapScoreNorm",
  "expectedNorm",
  "interventionRankNorm",
  "habitatQualityNorm",
  "nObs",
  # Tile-schema bump. Added together on purpose: each addition here invalidates
  # already-published datasets against validate_render_fields(), so the traffic
  # layer and the rank-stability field share one bump rather than forcing two.
  "trafficExposure",
  "rankStability",
  # Written only on unsampled cells (see hexgrid_tiles), so it is listed in the
  # tile metadata whenever a tileset holds at least one unsampled cell.
  "isUnsampled"
)

validate_render_fields <- function(value) {
  missing <- setdiff(PMTILES_REQUIRED_FIELDS, names(value))
  if (length(missing) > 0L) {
    stop(sprintf(
      "PMTiles render data is missing required fields: %s",
      paste(missing, collapse = ", ")
    ), call. = FALSE)
  }
  invisible(TRUE)
}

# Storage products are gzipped. These are text formats that repeat every key
# name on every one of ~250k features, so they compress 20-35x: uncompressed,
# a single city's export (0.25-0.8 GB) exceeds the entire Supabase free-tier
# storage budget, and one porto page load moves 16.6 MB of egress. Compression
# is not a speed tradeoff — writing 1.6 MB instead of 35 MB saves more I/O time
# than the compression costs, so gzipped writes measured *faster* than plain
# ones. Supabase Storage serves stored bytes verbatim with no Content-Encoding
# negotiation, so readers decompress explicitly and the ".gz" suffix is the
# signal that they must (see fetchStorageJson in src/lib/pipeline-manifest.ts).
#
# Manifests and current.json stay uncompressed: they are the bootstrap that
# tells a reader which files exist, so they cannot themselves require knowing
# how they were written. They are a few KB regardless.
gz_path <- function(path) paste0(path, ".gz")

write_json_gz <- function(obj, output_path, ...) {
  txt <- as.character(jsonlite::toJSON(obj, ...))
  con <- gzfile(output_path, "wb", compression = 6L)
  on.exit(close(con), add = TRUE)
  writeBin(charToRaw(enc2utf8(txt)), con)
  invisible(output_path)
}

write_geojson <- function(value, output_path, precise = TRUE) {
  if (file.exists(output_path)) unlink(output_path)
  # DATA_EXPORT persists between runs, so drop any uncompressed twin an earlier
  # export left behind — otherwise it would be staged and uploaded alongside the
  # compressed file, wasting the storage this change is meant to reclaim.
  if (endsWith(output_path, ".gz")) {
    plain <- sub("\\.gz$", "", output_path)
    if (file.exists(plain)) unlink(plain)
  }
  # GDAL's default GeoJSON coordinate precision is far higher than this
  # project needs — 7 decimal degrees is ~1.1cm at the equator, safely more
  # precise than anything meaningful at 20m hex resolution, but every vertex
  # in every hex/park/water polygon carries that many fewer digits. This is
  # the single shared write point for every GeoJSON this pipeline produces,
  # so this one change applies everywhere at once. Explicit precision control
  # is measurably slower than GDAL's default fast path (per-coordinate
  # rounding vs. raw double-to-string) — precise = FALSE skips it for
  # throwaway writes where only the byte count is used, not the file itself.
  #
  # A ".gz" target is compressed by GDAL as it serialises, in one pass. The
  # /vsigzip/ handler needs an absolute path and cannot infer a driver from
  # ".geojson.gz", so both are given explicitly. Callers that feed another
  # tool rather than Storage (tippecanoe) pass a plain path and are unaffected.
  target <- if (endsWith(output_path, ".gz")) {
    paste0("/vsigzip/", normalizePath(output_path, winslash = "/", mustWork = FALSE))
  } else {
    output_path
  }
  if (precise) {
    st_write(value, target, driver = "GeoJSON", delete_dsn = FALSE,
             layer_options = "COORDINATE_PRECISION=7")
  } else {
    st_write(value, target, driver = "GeoJSON", delete_dsn = FALSE)
  }
}

# Supabase Storage file limit — chunk outputs above this size (bytes).
MAX_UPLOAD_BYTES <- 45 * 1024^2

cleanup_chunked_outputs <- function(output_path, extension_pattern) {
  base_name <- tools::file_path_sans_ext(basename(output_path))
  out_dir <- dirname(output_path)
  stale <- c(
    file.path(out_dir, paste0(base_name, ".manifest.json")),
    # Sweep both the compressed products written today and any uncompressed
    # ones left by an earlier run into the same directory, so a re-export never
    # leaves a stale plain-text twin that readers could resolve in preference.
    file.path(out_dir, paste0(base_name, ".", extension_pattern)),
    list.files(
      out_dir,
      pattern = paste0("^", base_name, "-part-[0-9]+\\.", extension_pattern, "(\\.gz)?$"),
      full.names = TRUE
    )
  )
  stale <- stale[file.exists(stale)]
  if (length(stale) > 0L) unlink(stale)
}

write_json_chunked <- function(obj, output_path, ...) {
  args <- list(...)
  pretty_out <- isTRUE(args$pretty)
  args$pretty <- FALSE  # fast size probe and chunk writes

  tmp <- tempfile(fileext = ".json")
  jsonlite::write_json(obj, tmp, ...)
  total_size <- file.info(tmp)$size

  if (total_size <= MAX_UPLOAD_BYTES) {
    cleanup_chunked_outputs(output_path, "json")
    if (pretty_out) {
      unlink(tmp)
      jsonlite::write_json(obj, output_path, ...)
    } else {
      file.copy(tmp, output_path, overwrite = TRUE)
      unlink(tmp)
    }
    return(invisible(NULL))
  }
  unlink(tmp)

  keys <- names(obj)
  n_parts <- max(2L, as.integer(ceiling(total_size / MAX_UPLOAD_BYTES)))
  base_name <- tools::file_path_sans_ext(basename(output_path))
  out_dir <- dirname(output_path)
  cleanup_chunked_outputs(output_path, "json")
  key_groups <- split(keys, cut(seq_along(keys), breaks = n_parts, labels = FALSE))
  chunk_files <- character(length(key_groups))

  cat(sprintf("  → Chunking %s (%.1f MB) into %d parts...\n",
              basename(output_path), total_size / 1024^2, length(key_groups)))

  for (i in seq_along(key_groups)) {
    part_name <- sprintf("%s-part-%03d.json", base_name, i)
    part_path <- file.path(out_dir, part_name)
    jsonlite::write_json(obj[key_groups[[i]]], part_path, ...)
    chunk_files[i] <- part_name
  }

  manifest_path <- file.path(out_dir, paste0(base_name, ".manifest.json"))
  jsonlite::write_json(
    list(version = 1L, chunks = as.list(chunk_files)),
    manifest_path,
    auto_unbox = TRUE
  )
  cat(sprintf(
    "  → Split %s into %d chunks (manifest: %s)\n",
    basename(output_path), length(chunk_files), basename(manifest_path)
  ))
}

write_geojson_chunked <- function(value, output_path) {
  cleanup_chunked_outputs(output_path, "geojson")

  # Write the real compressed file once and keep it if it fits. The Storage
  # limit applies to stored bytes, and gzip puts every current city's
  # cell_attributes well under the cap, so the common path is now a single
  # write — the previous throwaway probe pass serialised the whole dataset a
  # second time (~900 MB of writes for yokohama) purely to measure it.
  out_gz <- gz_path(output_path)
  write_geojson(value, out_gz)
  total_size <- file.info(out_gz)$size
  if (total_size <= MAX_UPLOAD_BYTES) return(invisible(NULL))
  unlink(out_gz)

  n <- nrow(value)
  base_name <- tools::file_path_sans_ext(basename(output_path))
  out_dir <- dirname(output_path)

  # Row byte size varies (species/pressures are variable-length JSON arrays).
  # object.size() reflects R in-memory overhead, not serialized GeoJSON bytes,
  # and can be ~10x too large — use the measured full-file size instead.
  target_bytes <- MAX_UPLOAD_BYTES * 0.85
  avg_row_bytes <- total_size / n

  chunk_files <- character(0)
  row_start <- 1L
  running <- 0
  part_num <- 0L

  flush_chunk <- function(start, end) {
    part_num <<- part_num + 1L
    part_name <- sprintf("%s-part-%03d.geojson.gz", base_name, part_num)
    part_path <- file.path(out_dir, part_name)
    write_geojson(value[start:end, ], part_path)
    actual <- file.info(part_path)$size
    if (actual > MAX_UPLOAD_BYTES && end > start) {
      unlink(part_path)
      part_num <<- part_num - 1L
      mid <- start + floor((end - start) / 2L)
      flush_chunk(start, mid)
      flush_chunk(mid + 1L, end)
      return(invisible(NULL))
    }
    chunk_files[[part_num]] <<- part_name
    cat(sprintf("    part %d (%d rows, %.1f MB)\n", part_num, end - start + 1L, actual / 1024^2))
  }

  cat(sprintf("  → Chunking %s (%.1f MB) into ~%.0f MB parts...\n",
              basename(output_path), total_size / 1024^2, target_bytes / 1024^2))

  for (i in seq_len(n)) {
    running <- running + avg_row_bytes
    if (running >= target_bytes && i > row_start) {
      flush_chunk(row_start, i - 1L)
      row_start <- i
      running <- avg_row_bytes
    }
  }
  if (row_start <= n) flush_chunk(row_start, n)

  manifest_path <- file.path(out_dir, paste0(base_name, ".manifest.json"))
  jsonlite::write_json(
    list(version = 1L, chunks = as.list(chunk_files)),
    manifest_path,
    auto_unbox = TRUE
  )
  cat(sprintf(
    "  → Split %s into %d chunks (manifest: %s)\n",
    basename(output_path), length(chunk_files), basename(manifest_path)
  ))
}

validate_pmtiles_contract <- function(output_path, required_fields = PMTILES_REQUIRED_FIELDS) {
  node <- Sys.getenv("NODE_BIN", unset = "")
  if (!nzchar(node)) node <- Sys.which("node")
  if (node == "") {
    stop("node is required to validate hexgrid.pmtiles metadata. Set NODE_BIN if node is not on PATH.", call. = FALSE)
  }

  validator <- file.path(PIPELINE_ROOT, "06_export", "validate_pmtiles.mjs")
  if (!file.exists(validator)) {
    stop(sprintf("PMTiles validator not found: %s", validator), call. = FALSE)
  }

  args <- shQuote(c(
    normalizePath(validator, winslash = "/", mustWork = TRUE),
    normalizePath(output_path, winslash = "/", mustWork = TRUE),
    PMTILES_SOURCE_LAYER,
    required_fields
  ))
  result <- system2(node, args = args, stdout = TRUE, stderr = TRUE)
  status <- attr(result, "status")
  if (!is.null(status) && status != 0) {
    stop(sprintf(
      "PMTiles validation failed for %s:\n%s",
      output_path,
      paste(result, collapse = "\n")
    ), call. = FALSE)
  }

  cat(sprintf(
    "Validated: %s (source-layer: %s; fields: %s)\n",
    output_path,
    PMTILES_SOURCE_LAYER,
    paste(required_fields, collapse = ", ")
  ))
  jsonlite::fromJSON(paste(result, collapse = "\n"))
}

# Supabase Storage caps a single object at 50 MB, and hexgrid.pmtiles is the
# one product that cannot be chunked like the GeoJSON/JSON exports: PMTiles is
# read by HTTP range request straight off its public Storage URL, so byte parts
# would have to be reassembled before any tile could be decoded. It is also
# already compressed — tippecanoe gzips every tile inside the archive — so
# there is nothing left for gzip to reclaim.
#
# What does drive the size is the number of zoom levels. Every level carries a
# full copy of all render attributes for all cells, and those attributes are
# ~82% of the bytes (Amsterdam: 67 MB with them, 12 MB for geometry + cellId
# alone), so each extra level costs another whole attribute pass. Amsterdam
# measures 65 MB at zoom 18, 46 MB at 17, 34 MB at 16, 26 MB at 15.
#
# Capping the top zoom is invisible on this data and needs no frontend change:
# MapLibre overzooms above a source's maxzoom, and the frontend reads that
# maxzoom from the archive header (src/lib/pmtiles-storage.ts feeds it to the
# source in MapView.tsx), so a shorter pyramid is picked up automatically. At
# zoom 16 a tile's 4096-unit extent quantizes to ~15 cm against 20 m hexes.
PMTILES_MAX_ZOOM <- 18L
# Floor for the retiling ladder. Below this the quantization starts to be
# coarse relative to a 20 m hex (~30 cm at 15, ~60 cm at 14), and a city still
# over the cap here is too large to fix by dropping zooms at all.
PMTILES_MIN_MAX_ZOOM <- 15L

tile_hexgrid <- function(tippecanoe, source_path, output_path, max_zoom) {
  if (file.exists(output_path)) unlink(output_path)

  # Internal vector tile source-layer is exactly "hexgrid".
  # Frontend URL format:
  # pmtiles://<SUPABASE_URL>/storage/v1/object/public/pipeline-export/<CITY_ID>/<DATA_VERSION>/hexgrid.pmtiles
  args <- c(
    "--output", output_path,
    "--layer", PMTILES_SOURCE_LAYER,
    "--force",
    "--no-feature-limit",
    "--no-tile-size-limit",
    "--no-tiny-polygon-reduction",
    # Matches the frontend's own minzoom on this source (src/components/map/
    # MapView.tsx: DETAIL_ZOOM). Cutting this at 14 left MapLibre with no
    # analytical tiles at city/region zoom, so the map fell back to shading
    # OSM park polygons — a different geometry answering a different question
    # than the 20 m grid does. Zoom 11-13 is a rendering level of detail over
    # the same cells: every cell is still emitted with its own exported
    # values, nothing is aggregated or averaged for the wider view. It stays
    # cheap because at those zooms the whole city is a handful of tiles
    # (~4 MB for Porto's 21k cells against 13.5 MB for zoom 14-18).
    "--minimum-zoom", "11",
    "--maximum-zoom", as.character(max_zoom),
    source_path
  )
  status <- system2(tippecanoe, args = args)
  if (is.na(status) || status != 0) {
    stop(sprintf(
      "tippecanoe failed to generate hexgrid.pmtiles at zoom 11-%d (exit status: %s)",
      max_zoom, status
    ))
  }
  if (!file.exists(output_path) || file.info(output_path)$size <= 0) {
    stop(sprintf(
      "tippecanoe exited successfully but did not create a PMTiles file at %s",
      output_path
    ))
  }
  file.info(output_path)$size
}

# ── Optional tileset sharding ────────────────────────────────────────────────
# A city file may set SHARD_TILES <- "yes" to publish the hex tileset as several
# PMTiles archives instead of one. It exists for cities whose single archive
# cannot be brought under MAX_UPLOAD_BYTES by the zoom ladder alone: Gent's
# 120 km2 AOI renders 229k cells and lands at 73 MB even at the zoom floor,
# and PMTiles cannot be byte-split — it is read by HTTP range request, so a
# reader needs the whole file addressable.
#
# This is a *publishing* step and nothing else. Every statistic above is already
# computed city-wide — one hex lattice, one connectivity graph, one residual
# mean/sd, one set of city_layer_stats percentiles — so sharding cannot change a
# value, only which archive carries it. Running two city configs instead would
# split all of that: each config gets its own AOI, its own percentiles (so the
# legend would disagree across the seam) and its own CITY_ID, which is a
# primary-key prefix in Supabase.
#
# Cells are assigned to exactly one shard, so none is duplicated or lost. The
# frontend registers one MapLibre source per shard, each with its own bounds
# (src/lib/pmtiles-storage.ts), which is the same mechanism that already keeps
# several cities on one map.
shard_tiles_enabled <- function() {
  if (!exists("SHARD_TILES")) return(FALSE)
  value <- SHARD_TILES
  if (is.logical(value)) return(isTRUE(value))
  isTRUE(tolower(trimws(as.character(value)[1L])) %in% c("yes", "y", "true", "on"))
}

shard_tile_count <- function() {
  if (!exists("SHARD_TILES_N")) return(2L)
  n <- suppressWarnings(as.integer(SHARD_TILES_N))
  if (is.na(n) || n < 2L) {
    warning("SHARD_TILES_N must be 2 or more — using 2.", call. = FALSE)
    return(2L)
  }
  n
}

shard_file_name <- function(index) sprintf("hexgrid-shard-%02d.pmtiles", index)

# Cut along the longer axis at centroid quantiles, not at equal width: equal
# width would split Gent into a dense urban strip and a sparse rural one, and
# the archives would come out as lopsided as the cells are. Quantiles give every
# shard the same cell count, hence roughly equal bytes. The cut is a straight
# line across the extent, so each shard stays one contiguous block with a clean
# bbox for its source's `bounds`.
tile_shard_index <- function(value, n) {
  centroids <- suppressWarnings(
    sf::st_coordinates(sf::st_point_on_surface(sf::st_geometry(value)))
  )
  bb <- sf::st_bbox(value)
  axis <- if ((bb[["xmax"]] - bb[["xmin"]]) >= (bb[["ymax"]] - bb[["ymin"]])) "X" else "Y"
  coord <- centroids[, axis]
  breaks <- stats::quantile(coord, probs = seq(0, 1, length.out = n + 1L), names = FALSE)
  breaks <- unique(breaks)
  if (length(breaks) < 2L) {
    return(list(axis = axis, index = rep(1L, nrow(value)), shards = 1L))
  }
  breaks[[1L]] <- -Inf
  breaks[[length(breaks)]] <- Inf
  index <- as.integer(cut(coord, breaks = breaks, labels = FALSE, include.lowest = TRUE))
  list(axis = axis, index = index, shards = length(breaks) - 1L)
}

# One entry point for both modes, so the call site and the manifest do not have
# to know which one ran. Stale archives from a previous mode are removed first:
# a hexgrid.pmtiles left behind by an unsharded run would otherwise be staged
# and uploaded alongside the shards, and the frontend would read a whole extra
# copy of the city.
write_hexgrid_tilesets <- function(value, export_dir) {
  unlink(c(
    file.path(export_dir, "hexgrid.pmtiles"),
    list.files(export_dir, pattern = "^hexgrid-shard-[0-9]+\\.pmtiles$", full.names = TRUE)
  ))

  if (!shard_tiles_enabled()) {
    path <- file.path(export_dir, "hexgrid.pmtiles")
    validation <- write_hexgrid_pmtiles(value, path)
    return(list(sharded = FALSE, files = "hexgrid.pmtiles", validations = list(validation)))
  }

  split <- tile_shard_index(value, shard_tile_count())
  cat(sprintf(
    "  → SHARD_TILES is on: splitting %d render cells into %d archive(s) along %s\n",
    nrow(value), split$shards, if (split$axis == "X") "easting" else "northing"
  ))

  files <- character(0)
  validations <- list()
  for (i in seq_len(split$shards)) {
    part <- value[split$index == i, , drop = FALSE]
    if (nrow(part) == 0L) {
      warning(sprintf("Tile shard %d holds no cells — skipped.", i), call. = FALSE)
      next
    }
    file_name <- shard_file_name(i)
    cat(sprintf("  → shard %d/%d: %d cells\n", i, split$shards, nrow(part)))
    validations[[length(validations) + 1L]] <- write_hexgrid_pmtiles(
      part, file.path(export_dir, file_name)
    )
    files <- c(files, file_name)
  }

  if (length(files) == 0L) {
    stop("SHARD_TILES is on but no shard produced an archive.", call. = FALSE)
  }
  list(sharded = TRUE, files = files, validations = validations)
}

write_hexgrid_pmtiles <- function(value, output_path) {
  tippecanoe <- Sys.which("tippecanoe")
  if (tippecanoe == "") {
    stop("tippecanoe is required to generate hexgrid.pmtiles. Install tippecanoe and rerun the export step.")
  }
  validate_render_fields(value)

  tmp <- tempfile(fileext = ".geojson")
  on.exit(unlink(tmp), add = TRUE)
  # tippecanoe re-quantizes every coordinate into its own tile-relative
  # integer system, so the source GeoJSON's coordinate precision has no
  # effect on the final PMTiles output — precision control here is pure
  # wasted formatting cost on what's likely the largest dataset in the
  # pipeline, for zero benefit.
  write_geojson(value, tmp, precise = FALSE)

  tmp_pmtiles <- tempfile(fileext = ".pmtiles")
  on.exit(unlink(tmp_pmtiles), add = TRUE)
  if (file.exists(output_path)) unlink(output_path)

  # Retiling is cheap next to the rest of the export (~15s for Amsterdam's 75k
  # cells) and each retry does strictly less work than the one before, so the
  # ladder just measures rather than trying to predict the size.
  max_zoom <- PMTILES_MAX_ZOOM
  repeat {
    size <- tile_hexgrid(tippecanoe, tmp, tmp_pmtiles, max_zoom)
    cat(sprintf("  → %s zoom 11-%d: %.1f MB\n", basename(output_path), max_zoom, size / 1024^2))
    if (size <= MAX_UPLOAD_BYTES || max_zoom <= PMTILES_MIN_MAX_ZOOM) break
    max_zoom <- max_zoom - 1L
    cat(sprintf(
      "    over the %.0f MB upload cap — retiling at zoom 11-%d\n",
      MAX_UPLOAD_BYTES / 1024^2, max_zoom
    ))
  }
  if (size > MAX_UPLOAD_BYTES) {
    warning(sprintf(
      paste0(
        "hexgrid.pmtiles is %.1f MB at the zoom %d floor, still over the %.0f MB ",
        "upload cap — Storage will reject it. Reduce PMTILES_REQUIRED_FIELDS or the ",
        "exported cell count for this city."
      ),
      size / 1024^2, PMTILES_MIN_MAX_ZOOM, MAX_UPLOAD_BYTES / 1024^2
    ), call. = FALSE)
  }

  if (!file.copy(tmp_pmtiles, output_path, overwrite = TRUE)) {
    stop(sprintf("Failed to copy generated PMTiles to %s", output_path))
  }
  # A shard holding only opportunityOnly cells — in the tiles for the Nature
  # gap alone, every other field empty, so tippecanoe records none of them — is
  # checked for what it carries. Yokohama's eastern shard is all built ground.
  opportunity_only <- "opportunityOnly" %in% names(value) && nrow(value) > 0L &&
    all(value$opportunityOnly %in% TRUE)
  validation <- validate_pmtiles_contract(
    output_path,
    if (opportunity_only) c("cellId", "opportunityGap", "opportunityOnly") else PMTILES_REQUIRED_FIELDS
  )
  validation$opportunityOnly <- opportunity_only
  validation
}

# Fitted expected-richness model record written by 05_residuals / 05_patch.
# Carried into the manifest so a published dataset states the model that produced
# its expected values (docs/methodology.md §14). Absent for datasets exported
# before the fitted model landed.
# Nature Gap score centring parameters written by 05_residuals / 05_patch. The
# score is within-city relative, so these values are part of the published number
# and belong in the manifest (docs/methodology.md §14).
score_scaling_record <- function(path = PROC_SCORE_SCALING) {
  if (!file.exists(path)) {
    message(sprintf(
      "No score scaling record at %s — manifest will omit it", path
    ))
    return(NULL)
  }
  tryCatch(
    jsonlite::read_json(path, simplifyVector = FALSE),
    error = function(e) {
      warning(sprintf("Unreadable score scaling record: %s", conditionMessage(e)),
              call. = FALSE)
      NULL
    }
  )
}

expected_model_record <- function(path = PROC_EXPECTED_MODEL) {
  if (!file.exists(path)) {
    message(sprintf(
      "No expected-richness model record at %s — manifest will omit it", path
    ))
    return(NULL)
  }
  tryCatch(
    jsonlite::read_json(path, simplifyVector = FALSE),
    error = function(e) {
      warning(sprintf("Unreadable expected-richness model record: %s", conditionMessage(e)),
              call. = FALSE)
      NULL
    }
  )
}

# Opportunity gap (05_opportunity/opportunity_gap.R, docs/methodology.md §15):
# per-cell values and the run's record. Both are absent when the stage was
# skipped; the export then runs exactly as before and the manifest says so.
opportunity_record <- function(path = PROC_OPPORTUNITY_MODEL) {
  if (!exists("PROC_OPPORTUNITY_MODEL") || !file.exists(path)) return(NULL)
  tryCatch(
    jsonlite::read_json(path, simplifyVector = FALSE),
    error = function(e) {
      warning(sprintf("Unreadable opportunity record: %s", conditionMessage(e)), call. = FALSE)
      NULL
    }
  )
}

opportunity_cells <- function(path = PROC_OPPORTUNITY) {
  if (!exists("PROC_OPPORTUNITY") || !file.exists(path)) return(NULL)
  as.data.frame(data.table::fread(path, colClasses = list(character = "cell_id")))
}

# "a; b" -> ["a","b"]. Names come from taxon names, which carry no quotes or
# backslashes, but they are stripped so the JSON can never break.
opportunity_json_names <- function(x) {
  x <- gsub('["\\\\]', "", ifelse(is.na(x), "", x))
  ifelse(nzchar(x), paste0('["', gsub("; ", '","', x, fixed = TRUE), '"]'), "[]")
}

# The per-cell detail the panel reads, as one JSON string per cell (the
# cell-details convention, like species and interventions): totals, each
# group with its city label and top species, and the rare species found within
# the window. Built vectorised: 350k cells in Gent.
opportunity_detail_json <- function(opp, labels) {
  groups <- sub("^expected_", "", grep("^expected_", names(opp), value = TRUE))
  groups <- setdiff(groups, "species")
  # Null, never 0, where a cell has no value: a gap of 0 says the cell is already
  # among the greener quarter. A run from before the ranges has no such columns.
  num <- function(x) if (is.null(x)) "null" else ifelse(is.finite(x), sprintf("%.2f", x), "null")
  group_json <- vapply(groups, function(g) {
    label <- labels[[g]]$label %||% "insufficient"
    sprintf('{"group":"%s","label":"%s","expected":%s,"gap":%s,"top":%s}',
            g, label, num(opp[[paste0("expected_", g)]]), num(opp[[paste0("gap_", g)]]),
            opportunity_json_names(opp[[paste0("top_", g)]]))
  }, character(nrow(opp)))
  group_json <- matrix(group_json, nrow = nrow(opp))
  sprintf(
    '{"expected":%s,"gap":%s,"gapLow":%s,"gapHigh":%s,"gapChecked":%s,"groups":[%s],"top":%s,"rare":{"count":%d,"species":%s}}',
    num(opp$expected_species), num(opp$opportunity_gap),
    num(opp$opportunity_gap_low), num(opp$opportunity_gap_high), num(opp$gap_checked),
    apply(group_json, 1L, paste, collapse = ","),
    opportunity_json_names(opp$top_species),
    as.integer(replace(opp$rare_species_n, is.na(opp$rare_species_n), 0L)),
    opportunity_json_names(opp$rare_species)
  )
}

# The manifest block: what the map and panels need to label every number. The
# coefficients stay in the local record (opportunity_model.json).
opportunity_manifest <- function(record, opportunity_only_cells) {
  if (is.null(record)) {
    return(list(computed = FALSE,
                reason = "No 05_opportunity outputs for this run (stage skipped or not run)."))
  }
  checks <- record$validation$direction$checks
  list(
    computed = TRUE,
    definition = paste(
      "Expected native species each cell's surroundings support now, and how many",
      "more the same models expect in real places of this city that are alike",
      "(same land use; similar water, noise, traffic and light) but in the greener",
      "quarter. Negative where those greener places hold fewer of the species",
      "expected here. Summed occupancy probabilities over the city's commonly",
      "recorded native species — not a census, not a deficit.",
      "Every group counts; each carries a per-city label from its own records test:",
      "checked, mismatch (tested, did not match the records), unclear (tested,",
      "the records cannot tell yet) or insufficient (too few well-recorded",
      "blocks to test)."
    ),
    method = record$method,
    tileFields = list(expected = "expectedSpecies", gap = "opportunityGap",
                      gapChecked = "opportunityGapChecked", opportunityOnly = "opportunityOnly"),
    cellDetailField = "opportunity",
    parkStatsField = "opportunity",
    opportunityOnlyCells = as.integer(opportunity_only_cells),
    settings = record$settings,
    data = record$data,
    labels = record$validation$labels,
    summary = record$summary,
    species = list(
      counted = record$species$counted,
      byGroup = record$species$byGroup,
      introducedLeftOut = length(record$species$introducedLeftOut),
      keptNativeIslandOnly = record$species$keptNativeIslandOnly
    ),
    rare = record$rare,
    diagnostics = list(
      signal = record$validation$signal[c("speciesTested", "medianAuc", "nullQ975", "pass")],
      direction = list(
        pass = record$validation$direction$pass,
        right = sum(vapply(checks, function(x) isTRUE(x$right), logical(1))),
        total = length(checks)
      ),
      greenerPlaces = record$greenerQuarter[c("cellsCompared", "cellsAlreadyGreener", "cellsWithoutMatch",
                                              "matchDistanceMedian", "matchDistanceP95")]
    ),
    generatedAt = record$generatedAt
  )
}

# Green focus (05_opportunity/green_focus.R, docs/methodology.md §16): the
# Nature gap classes on green cells. Absent when the stage was skipped; the
# export then runs as before and the manifest says so.
green_focus_record <- function(path = PROC_GREEN_FOCUS_MODEL) {
  if (!exists("PROC_GREEN_FOCUS_MODEL") || !file.exists(path)) return(NULL)
  tryCatch(jsonlite::read_json(path, simplifyVector = FALSE), error = function(e) {
    warning(sprintf("Unreadable green focus record: %s", conditionMessage(e)), call. = FALSE)
    NULL
  })
}

green_focus_cells <- function(path = PROC_GREEN_FOCUS) {
  if (!exists("PROC_GREEN_FOCUS") || !file.exists(path)) return(NULL)
  as.data.frame(data.table::fread(path, colClasses = list(character = "cell_id")))
}

# The panel's per-cell detail, one JSON string per green cell (the cell-details
# convention): the class, which tests it passed and the facts behind them.
green_focus_detail_json <- function(f) {
  num <- function(x, d = 3) ifelse(is.finite(x), formatC(x, format = "f", digits = d), "null")
  lgl <- function(x) ifelse(x %in% TRUE, "true", "false")
  sprintf(paste0(
    '{"class":"%s","roles":{"stepping":%s,"corridor":%s,"bottleneck":%s,"thinCorridor":%s},',
    '"steppingPct":%s,"corridorImportance":%s,"thinCorridorPct":%s,',
    '"speciesNearby":%d,"speciesInCell":%d,"heatPct":%s,"disturbancePct":%s,',
    '"exposure":%s,"hint":"%s","inPark":%s}'),
    f$focus_class, lgl(f$role_stepping), lgl(f$role_corridor), lgl(f$role_bottleneck),
    lgl(f$role_thin_corridor), num(f$stepping_pct), num(f$corridor_importance), num(f$thin_corridor_pct),
    as.integer(f$species_nearby), as.integer(f$species_in_cell), num(f$heat_pct), num(f$disturbance_pct),
    num(f$exposure), ifelse(is.na(f$exposure_hint), "", f$exposure_hint), lgl(f$in_park))
}

green_focus_manifest <- function(record) {
  if (is.null(record)) {
    return(list(computed = FALSE,
                reason = "No 05_opportunity/green_focus.R outputs for this run (stage skipped or not run)."))
  }
  list(
    computed = TRUE,
    definition = paste(
      "Green places (the cells the Tree cover and Vegetation layers draw) classed by two",
      "tests: a connectivity role (a stepping-stone habitat patch, a top corridor cell, a corridor",
      "bottleneck, or thin green such as street trees that carries more corridor routes than most",
      "thin green) and at least one native species recorded nearby. focus = both; link = role, no",
      "species recorded yet; protect = species, no role, and calmer and cooler than most green",
      "places; green = the rest. Nothing here predicts species."
    ),
    method = record$method,
    tileFields = list(class = "focusClass", hint = "focusHint", speciesNearby = "speciesNearby"),
    cellDetailField = "focus",
    classes = record$classes,
    classesOutsideParks = record$classesOutsideParks,
    roles = record$roles,
    cells = record$cells,
    settings = record$settings,
    exposureByClass = record$exposureByClass,
    tests = record$tests,
    generatedAt = record$generatedAt
  )
}

export_upload_files <- function(export_dir = DATA_EXPORT) {
  # Both spellings are listed for the gzipped products and filtered by
  # existence below, so this keeps working if a product is ever written
  # uncompressed and while re-staging an export produced before compression.
  compressible <- c(
    "parks.geojson", "cell_attributes.geojson",
    "connectivity-network-edges.geojson", "connectivity-network-nodes.geojson"
  )
  files <- c(
    "hexgrid.pmtiles",
    list.files(export_dir, pattern = "^hexgrid-shard-[0-9]+\\.pmtiles$"),
    compressible, gz_path(compressible),
    "park-stats.json",
    "cell_attributes.manifest.json", "cell-details.manifest.json",
    "connectivity-network-edges.manifest.json",
    "connectivity-network-nodes.manifest.json",
    "top_interventions.json", "city_layer_stats.json"
  )
  for (base in c("cell_attributes", "connectivity-network-edges", "connectivity-network-nodes")) {
    parts <- list.files(export_dir, pattern = paste0("^", base, "-part-[0-9]+\\.(json|geojson)(\\.gz)?$"))
    files <- c(files, parts)
  }
  detail_parts <- list.files(
    file.path(export_dir, "cell-details"),
    pattern = "^cell-details-[0-9]+\\.json(\\.gz)?$",
    full.names = FALSE
  )
  files <- c(files, file.path("cell-details", detail_parts))
  unique(files[sapply(file.path(export_dir, files), file.exists)])
}

stage_versioned_exports <- function(validation, cell_count, park_count, tilesets = NULL) {
  sharded <- isTRUE(tilesets$sharded)
  tileset_files <- if (is.null(tilesets)) "hexgrid.pmtiles" else tilesets$files
  # One entry per archive, each with the bounds its own source needs.
  tileset_entries <- lapply(seq_along(tileset_files), function(i) {
    v <- tilesets$validations[[i]]
    list(
      path = tileset_files[[i]],
      sourceLayer = PMTILES_SOURCE_LAYER,
      minZoom = v$minZoom,
      maxZoom = v$maxZoom,
      bounds = as.list(v$bounds)
    )
  })

  dir.create(VERSIONED_EXPORT_DIR, recursive = TRUE, showWarnings = FALSE)

  files <- export_upload_files(DATA_EXPORT)
  for (file_name in files) {
    source_path <- file.path(DATA_EXPORT, file_name)
    target_path <- file.path(VERSIONED_EXPORT_DIR, file_name)
    dir.create(dirname(target_path), recursive = TRUE, showWarnings = FALSE)
    if (!file.copy(source_path, target_path, overwrite = TRUE)) {
      stop(sprintf("Failed to stage %s to %s", source_path, target_path), call. = FALSE)
    }
  }

  file_entries <- lapply(files, function(file_name) {
    path <- file.path(VERSIONED_EXPORT_DIR, file_name)
    list(
      path = file_name,
      bytes = unname(file.info(path)$size)
    )
  })
  names(file_entries) <- files

  manifest <- list(
    schemaVersion = 1L,
    cityId = CITY_ID,
    cityName = if (exists("CITY_NAME")) CITY_NAME else CITY_ID,
    cityCountry = if (exists("CITY_COUNTRY")) CITY_COUNTRY else NA_character_,
    datasetId = DATA_VERSION,
    dataVersion = DATA_VERSION,
    generatedAt = GENERATED_AT,
    cellSizeM = CELL_SIZE,
    crsLocal = CRS_LOCAL,
    sourceLayer = PMTILES_SOURCE_LAYER,
    requiredRenderFields = as.list(PMTILES_REQUIRED_FIELDS),
    metricDefinitions = list(
      observedRichness = list(
        sourceField = "observed_richness",
        definition = "Effort-normalised observed richness per survey effort unit.",
        formula = "species_richness / survey_effort_units",
        surveyEffortUnits = "log1p(path_local_m)",
        surveyEffortNeighbourhood = sprintf(
          "OSM pedestrian path length in metres within %d m of the cell centroid; a cell is unsampled below %d m.",
          PATH_RADIUS_M, MIN_PATH_M
        ),
        missingValueRule = "Unsampled cells keep observed_richness and survey_effort_units as null; sampled cells with no observations use 0.",
        # How much of the grid and of the record stream the admission rule leaves
        # the observation (docs/methodology.md §7.1).
        coverage = OBSERVATION_COVERAGE
      ),
      effortCorrectedRichness = list(
        sourceField = "effort_corrected_richness",
        definition = "Canonical alias of observed_richness for residual calculation and backwards-compatible consumers."
      ),
      expectedRichness = list(
        sourceField = "expected_richness",
        definition = paste(
          "Fitted conditional expectation of effort_corrected_richness for this city,",
          "in the same units as the observation it is subtracted from.",
          "Not a species count and not comparable across cities."
        ),
        model = expected_model_record()
      ),
      ecologicalResidual = list(
        sourceField = "ecological_residual",
        definition = paste(
          "expected_richness minus effort_corrected_richness, where expected_richness is",
          "the fitted expectation of that same quantity — so this is a statistical residual.",
          "The log-link fit guarantees a zero effort-weighted sum, not a symmetric spread:",
          "most sampled cells sit slightly above zero and a few far below (docs/methodology.md §7).",
          "Positive means fewer species recorded than the model predicts.",
          "`window` records whether it carries information beyond its two inputs.",
          "Separate from nature_gap_score."
        ),
        pressureCutoff = if (is.finite(RESIDUAL_PRESSURE_CUTOFF)) {
          round(RESIDUAL_PRESSURE_CUTOFF, 6)
        } else {
          NA_real_
        },
        # lambda and the variance the residual shares with each input, per scale
        # (docs/methodology.md §7.1).
        window = RESIDUAL_WINDOW_RECORD
      ),
      natureGapScore = list(
        sourceField = "nature_gap_score",
        definition = paste(
          "Composite headline: 0.50 biodiversity residual + 0.30 habitat deficit",
          "+ 0.20 connectivity deficit. Each term is centred on this city's median",
          "and scaled by a percentile half-spread, so the score is signed around a",
          "typical cell for this city: positive is worse than typical, negative better.",
          "Within-city relative and per-run — not comparable across cities or across",
          "dataset versions."
        ),
        bandBreaks = as.list(SCORE_BREAKS),
        scaling = score_scaling_record()
      ),
      opportunityGap = OPPORTUNITY_MANIFEST,
      greenFocus = GREEN_FOCUS_MANIFEST,
      ecologicalResidualNormalized = list(
        sourceField = "ecological_residual_normalized",
        definition = "City-wise z-score of raw ecological_residual using finite sampled cells.",
        formula = "(ecological_residual - city_mean(ecological_residual)) / city_stddev(ecological_residual)",
        visualizationRule = "Map render fields clamp ecologicalResidualNormalized * 25 to [-50, 50]; raw and normalized backend values are not clamped."
      )
    ),
    database = list(
      datasetTable = "pipeline_datasets",
      immutableCellTable = "pipeline_cell_attributes",
      immutableGreenSpaceTable = "pipeline_green_spaces",
      activeCellProjection = "cell_attributes",
      activeGreenSpaceProjection = "green_spaces",
      importFunction = "import_pipeline_dataset"
    ),
    products = list(
      pmtiles = list(path = "hexgrid.pmtiles", purpose = "MapLibre rendering only"),
      parks = list(path = "parks.geojson.gz", purpose = "Green-space polygons for Storage and PostgreSQL import (gzip)"),
      cellAttributes = list(path = "cell_attributes.geojson.gz", purpose = "Full ecological cell outputs for Storage/archive use (gzip)"),
      cellDetails = list(path = "cell-details.manifest.json", purpose = "Sharded per-cell detail lookup served from Storage; shards are gzip"),
      connectivityNetworkEdges = list(path = "connectivity-network-edges.geojson.gz", purpose = "Derived ecological corridor centrelines for MapLibre line rendering (gzip)"),
      connectivityNetworkNodes = list(path = "connectivity-network-nodes.geojson.gz", purpose = "Derived ecological network nodes, tiered major/secondary/stepping-stone (gzip)"),
      parkStats = list(path = "park-stats.json", purpose = "Frontend detail statistics"),
      topInterventions = list(path = "top_interventions.json", purpose = "Pipeline audit output"),
      cityLayerStats = list(path = "city_layer_stats.json", purpose = "Per-metric percentile bounds for city_layer_stats import (legend/render stretching)"),
      chunkManifest = list(path = "cell_attributes.manifest.json", purpose = "Large cell attribute chunk index when needed")
    ),
    counts = list(
      renderCells = as.integer(cell_count),
      parks = as.integer(park_count)
    ),
    # path stays NULL when sharded rather than naming one shard: a consumer that
    # predates sharding would otherwise load a single archive and render part of
    # the city as if it were all of it. Missing is loud; half is silent.
    pmtiles = list(
      path = if (sharded) NULL else "hexgrid.pmtiles",
      sourceLayer = PMTILES_SOURCE_LAYER,
      minZoom = validation$minZoom,
      maxZoom = validation$maxZoom,
      bounds = as.list(validation$bounds),
      shards = if (sharded) tileset_entries else NULL
    ),
    files = file_entries
  )

  manifest_path <- file.path(VERSIONED_EXPORT_DIR, "manifest.json")
  # digits = NA writes every number at full precision. jsonlite's default (4
  # decimal places) turned Yokohama's lambda of 0.000177 into 0.0002 and capped
  # the fitted coefficients at 4 decimals; digits = I(6) would instead round
  # large values, writing a 46,536,221-byte file size as 4.65362e+07. Values
  # the pipeline wants rounded are rounded before they get here.
  jsonlite::write_json(
    manifest,
    manifest_path,
    pretty = TRUE,
    auto_unbox = TRUE,
    null = "null",
    na = "null",
    digits = NA
  )

  current <- list(
    schemaVersion = 1L,
    cityId = CITY_ID,
    datasetId = DATA_VERSION,
    dataVersion = DATA_VERSION,
    generatedAt = manifest$generatedAt,
    manifest = paste0(DATA_VERSION, "/manifest.json"),
    sourceLayer = PMTILES_SOURCE_LAYER,
    hexgrid = if (sharded) NULL else paste0(DATA_VERSION, "/hexgrid.pmtiles"),
    hexgridShards = if (sharded) {
      as.list(paste0(DATA_VERSION, "/", tileset_files))
    } else {
      NULL
    }
  )

  # Drop the unused key outright instead of writing it as {} — write_json()
  # renders a NULL element as an empty object here, and the frontend reads
  # current.json with asString(), which would then see a value that is neither
  # a path nor absent.
  current <- Filter(Negate(is.null), current)

  dir.create(dirname(CURRENT_POINTER_PATH), recursive = TRUE, showWarnings = FALSE)
  jsonlite::write_json(
    current,
    CURRENT_POINTER_PATH,
    pretty = TRUE,
    auto_unbox = TRUE
  )

  cat(sprintf("Written: %s\n", manifest_path))
  cat(sprintf("Written: %s\n", CURRENT_POINTER_PATH))

  # Exporting does not publish. The site follows the active row in
  # pipeline_datasets, and these files are not online yet, so activating the
  # dataset here would take the city offline. 07_import/import_to_postgres.R
  # activates it once every file is in Storage.

  invisible(list(manifest = manifest_path, current = CURRENT_POINTER_PATH, files = files))
}

# Band breaks — the single source of truth for score_status() and score_color()
# below, and must stay in sync with SCORE_THRESHOLDS / SCORE_COLORS in
# src/lib/config.ts and IMPACT_LEGEND in src/lib/utils.ts.
#
# nature_gap_score is signed so that POSITIVE means further below expectation
# (docs/methodology.md §8): higher is worse. Both ladders here previously used
# the opposite convention — `score < -20` was labelled much-worse — which
# inverted every published verdict: all 1,058 scored Porto parks in the
# 2026-08-19 export carry status "much-better" at a median natureGapScore of
# +41.6. Keeping the breaks in one constant is what makes the next drift visible.
SCORE_BREAKS <- c(much_better = -15, better = -5, as_expected = 10, worse = 20)

score_color <- function(score) {
  case_when(
    is.na(score) ~ "#B8C9AE",                          # treat missing as "as expected"
    score < SCORE_BREAKS[["much_better"]] ~ "#2E6F40",  # much better than expected
    score < SCORE_BREAKS[["better"]]      ~ "#73A56D",  # better than expected
    score < SCORE_BREAKS[["as_expected"]] ~ "#B8C9AE",  # as expected
    score < SCORE_BREAKS[["worse"]]       ~ "#E8A44C",  # worse than expected
    TRUE                                  ~ "#C95B4B"   # much worse than expected
  )
}

make_slug <- function(value) {
  value |>
    stringr::str_to_lower() |>
    stringr::str_replace_all("[^a-z0-9]+", "-") |>
    stringr::str_replace_all("(^-|-$)", "")
}

cell_detail_shard_index <- function(cell_ids, shard_count) {
  local_ids <- sub(paste0("^", CITY_ID, "-"), "", as.character(cell_ids))
  numeric_ids <- suppressWarnings(as.integer(local_ids))
  fallback_ids <- vapply(
    local_ids,
    function(value) sum(utf8ToInt(value)),
    integer(1)
  )
  ids <- ifelse(is.na(numeric_ids), fallback_ids, numeric_ids)
  as.integer(ids %% shard_count)
}

write_cell_details_sharded <- function(value, output_dir, shard_count = 128L) {
  dir.create(output_dir, recursive = TRUE, showWarnings = FALSE)
  old_parts <- list.files(output_dir, pattern = "^cell-details-[0-9]+\\.json(\\.gz)?$", full.names = TRUE)
  if (length(old_parts) > 0L) unlink(old_parts)

  rows <- value |>
    st_drop_geometry() |>
    mutate(.shard = cell_detail_shard_index(cell_id, shard_count))

  shard_files <- character(shard_count)
  for (shard in seq.int(0L, shard_count - 1L)) {
    shard_name <- sprintf("cell-details-%03d.json.gz", shard)
    shard_path <- file.path(output_dir, shard_name)
    shard_rows <- rows |>
      filter(.shard == shard) |>
      select(-.shard)

    payload <- if (nrow(shard_rows) == 0L) {
      list()
    } else {
      records <- split(shard_rows, shard_rows$cell_id)
      lapply(records, function(row) as.list(row[1, , drop = TRUE]))
    }

    # This is the frontend's hot path — one shard is fetched per cell click.
    # Gzipped it drops from ~2.7 MB to ~78 KB, which is the difference between
    # ~1,800 and ~63,000 cell clicks per month of free-tier egress.
    write_json_gz(
      payload,
      shard_path,
      auto_unbox = TRUE,
      null = "null",
      na = "null"
    )
    shard_files[[shard + 1L]] <- file.path("cell-details", shard_name)
  }

  manifest_path <- file.path(dirname(output_dir), "cell-details.manifest.json")
  jsonlite::write_json(
    list(
      version = 1L,
      shardCount = shard_count,
      hash = "numeric-cell-id-mod",
      pathTemplate = "cell-details/cell-details-{shard}.json",
      shards = as.list(shard_files)
    ),
    manifest_path,
    auto_unbox = TRUE,
    pretty = TRUE
  )
  cat(sprintf("Written: %s (%d shards)\n", manifest_path, shard_count))
}

# ── Per-city normalisation helpers (for export) ────────────────────────────────

norm_sequential <- function(x) {
  finite_vals <- x[is.finite(x)]
  if (length(finite_vals) == 0L) return(rep(NA_real_, length(x)))
  p5  <- quantile(finite_vals, 0.05, names = FALSE)
  p95 <- quantile(finite_vals, 0.95, names = FALSE)
  if (!is.finite(p5) || !is.finite(p95) || p5 == p95) {
    return(rep(0.5, length(x)))
  }
  pmin(1, pmax(0, (x - p5) / (p95 - p5)))
}

# Diverging render scale, centred on the median rather than on zero. Dividing a
# distribution that never crosses zero by max(|p10|, |p90|) maps it almost
# entirely onto one arm of the ramp and renders near-uniform — the second half of
# the calibration problem in docs/methodology.md §8. This uses the same centring
# as the score itself (score_scaling.R) so legend and score cannot disagree.
# Unlike the previous version, a degenerate spread yields 0 only where a value
# exists and NA elsewhere, instead of 0 everywhere.
norm_diverging <- function(x) {
  robust_centre(x)
}

norm_rank <- function(x) {
  finite_vals <- x[is.finite(x)]
  if (length(finite_vals) == 0L) return(rep(NA_real_, length(x)))
  max_rank <- max(finite_vals)
  min_rank <- min(finite_vals)
  if (max_rank == min_rank) return(rep(1.0, length(x)))
  1 - ((x - min_rank) / (max_rank - min_rank))
}

# Per-city percentile bounds for legend/render stretching (city_layer_stats).
# One row per metric that src/lib/layer-styles.ts looks up via
# statForMetric(cityStats, '<metric_name>') — keep LAYER_STAT_METRICS below
# in sync with that file if a new metric/layer is added.
compute_city_stats <- function(values, metric_name, city_id) {
  values <- values[is.finite(values)]
  if (length(values) == 0) return(NULL)
  tibble(
    city_id = city_id,
    metric  = metric_name,
    min_val = min(values),
    max_val = max(values),
    p05 = quantile(values, 0.05, names = FALSE),
    p10 = quantile(values, 0.10, names = FALSE),
    p25 = quantile(values, 0.25, names = FALSE),
    p50 = quantile(values, 0.50, names = FALSE),
    p75 = quantile(values, 0.75, names = FALSE),
    p90 = quantile(values, 0.90, names = FALSE),
    p95 = quantile(values, 0.95, names = FALSE),
    bound = NA_real_
  )
}

# ── Shared helpers for JSON export ───────────────────────────────────────────

# See SCORE_BREAKS above: higher score = worse, matching config.ts.
# A missing score is "not-assessed", never "as-expected": mapping it to the
# middle band published 3,440 of Porto's 5,254 parks — every park with no
# usable data — as measured and typical (docs/methodology.md §8.2).
score_status <- function(score) {
  dplyr::case_when(
    is.na(score) ~ "not-assessed",
    score < SCORE_BREAKS[["much_better"]] ~ "much-better",
    score < SCORE_BREAKS[["better"]]      ~ "better",
    score < SCORE_BREAKS[["as_expected"]] ~ "as-expected",
    score < SCORE_BREAKS[["worse"]]       ~ "worse",
    TRUE                                  ~ "much-worse"
  )
}

habitat_potential <- function(hq_index) {
  dplyr::case_when(
    is.na(hq_index) ~ "moderate",
    hq_index >= 0.70 ~ "high",
    hq_index >= 0.40 ~ "moderate",
    TRUE             ~ "low"
  )
}

pct_index <- function(value) {
  as.integer(round(pmin(100, pmax(0, replace_na(value, 0) * 100))))
}

# Unit-interval render attributes are packed into the tiles as 0-100 integers
# rather than 4-dp floats. A 4-dp float carries ~10,000 distinct values per
# tile, each an 8-byte double in tippecanoe's value pool; a 0-100 integer has
# 101 and packs as a varint. On Gent (229k rendered cells) that is 76.2 MB ->
# 54.0 MB of hexgrid.pmtiles for a quantization step of 1%, against colour
# ramps whose five stops span the whole 0-1 interval — well below one 8-bit
# channel of fill colour. Full precision is untouched everywhere else: the
# .gpkg, the chunked cell_attributes GeoJSON, the cell-details shards and the
# PostGIS import all keep the original doubles.
#
# +/-1 is nudged to 0 deliberately. src/lib/layer-styles.ts tells a quantized
# integer from a legacy 0-1 float by magnitude (|v| > 1), so +/-1 is the single
# ambiguous value — and at the foot of a ramp 0.01 and 0.00 are the same pixel,
# where reading 1 as 1.0 would paint a bottom-of-scale cell at full intensity.
unit_index <- function(value) {
  out <- as.integer(round(pmin(100, pmax(0, replace_na(value, 0) * 100))))
  out[out == 1L] <- 0L
  out
}

# Signed twin for the diverging scales: norm_diverging() (robust_centre) returns
# [-1, 1], so clamping at 0 the way unit_index() does would erase the whole
# below-median arm of the ramp.
signed_unit_index <- function(value) {
  out <- as.integer(round(pmin(100, pmax(-100, replace_na(value, 0) * 100))))
  out[abs(out) == 1L] <- 0L
  out
}

index_or_pct <- function(value) {
  value <- replace_na(value, 0)
  scaled <- ifelse(abs(value) <= 1, value * 100, value)
  as.integer(round(pmin(100, pmax(0, scaled))))
}

finite_median <- function(value) {
  value <- as.numeric(value)
  value <- value[is.finite(value)]
  if (length(value) == 0L) return(NA_real_)
  stats::median(value)
}

finite_mean <- function(value) {
  value <- as.numeric(value)
  value <- value[is.finite(value)]
  if (length(value) == 0L) return(NA_real_)
  mean(value)
}

finite_max <- function(value) {
  value <- as.numeric(value)
  value <- value[is.finite(value)]
  if (length(value) == 0L) return(NA_real_)
  max(value)
}

finite_min <- function(value) {
  value <- as.numeric(value)
  value <- value[is.finite(value)]
  if (length(value) == 0L) return(NA_real_)
  min(value)
}

finite_first <- function(value) {
  value <- as.numeric(value)
  value <- value[is.finite(value)]
  if (length(value) == 0L) return(NA_real_)
  value[[1L]]
}

land_use_class <- function(tree, shrub, grass, water = NA_real_, built = NA_real_, bare = NA_real_) {
  tree_v <- replace_na(tree, -Inf)
  shrub_v <- replace_na(shrub, -Inf)
  grass_v <- replace_na(grass, -Inf)
  water_v <- replace_na(water, -Inf)
  built_v <- replace_na(built, -Inf)
  bare_v <- replace_na(bare, -Inf)
  fractions <- cbind(tree_v, shrub_v, grass_v, water_v, built_v, bare_v)
  max_v <- do.call(pmax, as.data.frame(fractions))
  second_v <- apply(
    fractions,
    1L,
    function(row) {
      vals <- sort(row[row > -Inf], decreasing = TRUE)
      if (length(vals) >= 2L) vals[[2L]] else 0
    }
  )

  case_when(
    !is.finite(max_v) | max_v <= 0 ~ "unknown",
    max_v < 0.50 ~ "mixed",
    (max_v - second_v) < 0.12 ~ "mixed",
    tree_v == max_v ~ "tree",
    shrub_v == max_v ~ "shrub",
    grass_v == max_v ~ "grass",
    water_v == max_v ~ "water",
    built_v == max_v ~ "built",
    bare_v == max_v ~ "bare",
    TRUE ~ "mixed"
  )
}

land_use_mode <- function(tree, shrub, grass, water = NA_real_, built = NA_real_, bare = NA_real_) {
  cls <- land_use_class(tree, shrub, grass, water, built, bare)
  cls <- cls[!is.na(cls) & cls != "unknown"]
  if (length(cls) == 0L) return("unknown")
  tab <- sort(table(cls), decreasing = TRUE)
  names(tab)[[1L]]
}

# Set from this city's sampled residual distribution once the grid is read (see
# below). An absolute threshold cannot work: ecological_residual is a fitted
# residual centred on zero, whose spread follows the city's own richness scale.
# The previous `> 20` test was calibrated against an index that ran to ~50 and
# can never fire now. Until the real value is known, any positive residual
# qualifies rather than none.
RESIDUAL_PRESSURE_CUTOFF <- NA_real_

derive_pressures <- function(n_obs, n_survey_dates, richness_corrected,
                             expected_richness, ecological_residual,
                             fragmentation_index, corridor_importance,
                             is_unsampled = FALSE, temporal_bias_flag = FALSE) {
  pressures <- character(0)
  if (isTRUE(is_unsampled)) {
    return(c(sprintf(
      "Unsampled cell — under %d m of OSM pedestrian path within %d m",
      MIN_PATH_M, PATH_RADIUS_M
    )))
  }
  if (replace_na(n_obs, 0L) == 0L) {
    pressures <- c(pressures, "No biodiversity observations recorded in this cell")
  }
  if (isTRUE(temporal_bias_flag)) {
    pressures <- c(pressures, "Temporal sampling bias — observations are weekend-only")
  }
  if (replace_na(n_survey_dates, 0L) < 2L && replace_na(n_obs, 0L) > 0L) {
    pressures <- c(pressures, "Low survey effort — fewer than 2 distinct survey dates")
  }
  residual_cutoff <- if (is.finite(RESIDUAL_PRESSURE_CUTOFF)) {
    RESIDUAL_PRESSURE_CUTOFF
  } else {
    0
  }
  if (!is.na(ecological_residual) && ecological_residual > residual_cutoff) {
    pressures <- c(
      pressures,
      sprintf(
        "Effort-corrected richness (%.2f) is below the habitat expectation (%.2f)",
        replace_na(richness_corrected, 0),
        replace_na(expected_richness, 0)
      )
    )
  }
  # fragmentation_index is a not-yet-computed placeholder (always null); it must
  # not drive a user-facing pressure until it is actually implemented.
  if (!is.na(corridor_importance) && corridor_importance > 0.25) {
    pressures <- c(pressures, "Lies on an important habitat connectivity corridor")
  }
  pressures
}

action_category <- function(action) {
  dplyr::case_when(
    grepl("corridor", action, ignore.case = TRUE) ~ "corridor",
    grepl("canopy|green cover|shade tree", action, ignore.case = TRUE) ~ "canopy",
    grepl("native plant|diversity", action, ignore.case = TRUE) ~ "pollinator",
    grepl("isolation|connect", action, ignore.case = TRUE) ~ "corridor",
    TRUE ~ "ground"
  )
}

action_impact <- function(rank) {
  dplyr::case_when(
    rank <= 5L  ~ "high",
    rank <= 12L ~ "medium",
    TRUE        ~ "low"
  )
}

build_intervention <- function(cell_id, rank, action, composite, note, gain = NA_real_) {
  entry <- list(
    id          = sprintf("%s-rank-%d", cell_id, rank),
    title       = action,
    description = sprintf(
      "Ranked #%d for intervention priority (composite score %.2f). %s",
      rank, replace_na(composite, 0), note
    ),
    impact      = unbox(action_impact(rank)),
    category    = unbox(action_category(action))
  )
  if (length(gain) == 1L && !is.na(gain)) {
    entry$connectivityGain <- as.integer(round(gain))
  }
  entry
}

# jsonlite::write_json needs scalars unboxed for some fields
unbox <- function(x) x

species_list <- function(plant, bird, insect, mammal, fungi) {
  types <- c("plant", "bird", "insect", "mammal", "fungi")
  counts <- list(plant, bird, insect, mammal, fungi)
  lapply(seq_along(types), function(i) {
    list(
      type  = types[i],
      count = as.integer(replace_na(counts[[i]], 0L))
    )
  })
}

# Export cell ids carry the CITY_ID prefix; the taxa lookup is keyed by the local
# id. Union and normalisation live in cell_taxa.R, shared with 05_patch.
merge_park_taxa <- function(cell_ids, cell_taxa_lookup) {
  union_cell_taxa(sub(paste0("^", CITY_ID, "-"), "", cell_ids), cell_taxa_lookup)
}

cell_stats_row <- function(row, max_expected, cell_taxa_lookup = list()) {
  hq <- replace_na(row$habitat_quality, 0)
  nature_gap <- if (isTRUE(row$is_unsampled)) NA_real_ else round(replace_na(row$nature_gap_score, 0), 1)
  list(
    parkId               = row$park_id,
    impactScore          = as.integer(round(replace_na(nature_gap, 0))),
    natureGapScore       = nature_gap,
    habitatQuality       = pct_index(hq),
    habitatQualityIndex  = round(hq, 4),
    speciesRichnessRaw   = as.integer(replace_na(row$species_richness, 0L)),
    observedRichness     = if (isTRUE(row$is_unsampled)) NA_real_ else round(replace_na(row$observed_richness, 0), 1),
    effortCorrectedRichness = if (isTRUE(row$is_unsampled)) NA_real_ else round(replace_na(row$effort_corrected_richness, row$richness_corrected), 1),
    expectedRichness     = round(replace_na(row$expected_richness, 0), 1),
    maxExpectedRichness  = as.integer(max_expected),
    ecologicalResidual   = if (isTRUE(row$is_unsampled)) NA_real_ else round(replace_na(row$ecological_residual, 0), 1),
    ecologicalResidualNormalized = if (isTRUE(row$is_unsampled)) NA_real_ else round(replace_na(row$ecological_residual_normalized, 0), 4),
    isUnsampled          = isTRUE(row$is_unsampled),
    temporalBiasFlag     = isTRUE(row$temporal_bias_flag),
    pathKm               = round(replace_na(row$path_km, 0), 4),
    nObs                 = as.integer(replace_na(row$n_obs, 0L)),
    nSurveyDates         = as.integer(replace_na(row$n_survey_dates, 0L)),
    status               = unbox(score_status(nature_gap)),
    habitatPotential     = unbox(habitat_potential(hq)),
    observerEffortScore  = round(
      replace_na(row$n_obs, 0) / pmax(replace_na(row$path_km, 0), 0.01),
      1
    ),
    taxonomicDiversity = round(replace_na(row$taxonomic_shannon, 0), 1),
    species            = species_list(
      row$plant, row$bird, row$insect, row$mammal, row$fungi
    ),
    corridorImportance = pct_index(row$corridor_importance),
    betweennessCentrality = pct_index(row$betweenness_centrality),
    fragmentationIndex = pct_index(row$fragmentation_index),
    treeCover          = pct_index(row$tree_fraction),
    heatExposure       = pct_index(row$lst_rank),
    trafficExposure    = unit_index(row$traffic_exposure),
    rankStability      = unit_index(row$rank_stability),
    meanLst            = index_or_pct(row$mean_lst),
    lstIdx             = pct_index(row$lst_idx),
    landUseGreen       = pct_index(row$green_fraction_wc),
    landUseClass       = unbox(land_use_class(
      row$tree_fraction, row$shrub_fraction, row$grass_fraction,
      row$water_fraction, row$built_fraction_wc, row$bare_fraction
    )),
    interventionRank   = as.integer(replace_na(row$intervention_rank, 50L)),
    pressures          = as.list(derive_pressures(
      row$n_obs, row$n_survey_dates, row$observed_richness,
      row$expected_richness, row$ecological_residual,
      row$fragmentation_index, row$corridor_importance,
      row$is_unsampled, row$temporal_bias_flag
    )),
    interventions      = list()
  )
}

aggregate_park_stats <- function(rows, max_expected, cell_taxa_lookup = list(), patch_metrics = NULL) {
  if (nrow(rows) == 0) return(NULL)
  sampled <- !rows$is_unsampled
  hq_mean <- finite_mean(rows$habitat_quality)
  patch_habitat_quality <- finite_first(patch_metrics$habitat_quality_index)
  patch_observed <- finite_first(patch_metrics$observed_richness)
  patch_effort_corrected <- finite_first(patch_metrics$effort_corrected_richness)
  patch_expected <- finite_first(patch_metrics$expected_richness)
  patch_residual <- finite_first(patch_metrics$ecological_residual)
  patch_residual_normalized <- finite_first(patch_metrics$ecological_residual_normalized)
  patch_data_availability <- finite_first(patch_metrics$data_availability_ratio)
  patch_nature_gap <- finite_first(patch_metrics$nature_gap_score)
  aggregate_nature_gap <- if (is.finite(patch_nature_gap)) {
    round(patch_nature_gap, 1)
  } else if (any(sampled)) {
    round(replace_na(finite_mean(rows$nature_gap_score[sampled]), 0), 1)
  } else {
    NA_real_
  }
  patch_species_richness <- finite_first(patch_metrics$species_richness_raw)
  patch_corridor <- finite_first(patch_metrics$corridor_importance)
  patch_betweenness <- finite_first(patch_metrics$betweenness_centrality)
  patch_rank <- finite_first(patch_metrics$intervention_rank)
  park_taxa <- merge_park_taxa(rows$cell_id, cell_taxa_lookup)
  list(
    impactScore          = as.integer(round(replace_na(aggregate_nature_gap, 0))),
    natureGapScore       = aggregate_nature_gap,
    habitatQuality       = pct_index(coalesce(patch_habitat_quality, hq_mean)),
    habitatQualityIndex  = round(replace_na(coalesce(patch_habitat_quality, hq_mean), 0), 4),
    # Distinct taxa pooled across the park. 05_patch is the source of truth; the
    # local union is the fallback. Neither is a sum of per-cell counts, which
    # counted a species once per cell it occupied (1,049 against 637 distinct for
    # Porto's largest park on the 2026-08-19 export).
    speciesRichnessRaw   = as.integer(if (is.finite(patch_species_richness)) {
      patch_species_richness
    } else {
      sum(lengths(park_taxa))
    }),
    # No sum fallback: summing per-cell ratios is a third, incompatible
    # definition of the same quantity. If 05_patch could not pool, the value is
    # missing rather than wrong.
    observedRichness     = if (is.finite(patch_observed)) round(patch_observed, 4) else NA_real_,
    effortCorrectedRichness = if (is.finite(patch_effort_corrected)) round(patch_effort_corrected, 4) else NA_real_,
    expectedRichness     = if (is.finite(patch_expected)) round(patch_expected, 1) else round(replace_na(finite_mean(rows$expected_richness), 0), 1),
    maxExpectedRichness  = as.integer(max_expected),
    ecologicalResidual   = if (is.finite(patch_residual)) round(patch_residual, 1) else if (any(sampled)) round(finite_mean(rows$ecological_residual[sampled]), 1) else NA_real_,
    ecologicalResidualNormalized = if (is.finite(patch_residual_normalized)) round(patch_residual_normalized, 4) else if (any(sampled)) round(finite_mean(rows$ecological_residual_normalized[sampled]), 4) else NA_real_,
    habitatQualityNorm = round(replace_na(finite_first(patch_metrics$habitat_quality_norm), 0.5), 4),
    effortCorrectedRichnessNorm = round(replace_na(finite_first(patch_metrics$effort_corrected_richness_norm), 0.5), 4),
    expectedRichnessNorm = round(replace_na(finite_first(patch_metrics$expected_richness_norm), 0.5), 4),
    corridorImportanceNorm = round(replace_na(finite_first(patch_metrics$corridor_importance_norm), 0.5), 4),
    treeCoverNorm = round(replace_na(finite_mean(rows$tree_cover_norm), replace_na(finite_first(patch_metrics$tree_cover_norm), 0.5)), 4),
    meanLstNorm = round(replace_na(finite_mean(rows$lst_norm), replace_na(finite_first(patch_metrics$mean_lst_norm), 0.5)), 4),
    ecologicalResidualNorm = round(replace_na(finite_first(patch_metrics$ecological_residual_norm), 0), 4),
    natureGapScoreNorm = round(replace_na(finite_first(patch_metrics$nature_gap_score_norm), 0), 4),
    interventionRankNorm = round(replace_na(finite_first(patch_metrics$intervention_rank_norm), 0.5), 4),
    dataAvailabilityRatio = if (is.finite(patch_data_availability)) round(patch_data_availability, 4) else if (nrow(rows) > 0) round(sum(sampled, na.rm = TRUE) / nrow(rows), 4) else NA_real_,
    isUnsampled          = !any(sampled, na.rm = TRUE),
    nObs                 = as.integer(sum(replace_na(rows$n_obs, 0L))),
    nSurveyDates         = as.integer(max(replace_na(rows$n_survey_dates, 0L))),
    status               = unbox(score_status(aggregate_nature_gap)),
    habitatPotential     = unbox(habitat_potential(hq_mean)),
    observerEffortScore  = round(
      replace_na(finite_mean(replace_na(rows$n_obs, 0) / pmax(replace_na(rows$path_km, 0), 0.01)), 0),
      1
    ),
    taxonomicDiversity = round(replace_na(finite_mean(rows$taxonomic_shannon), 0), 1),
    species = species_list(
      length(park_taxa$plant),
      length(park_taxa$bird),
      length(park_taxa$insect),
      length(park_taxa$mammal),
      length(park_taxa$fungi)
    ),
    corridorImportance = pct_index(if (is.finite(patch_corridor)) patch_corridor else finite_max(rows$corridor_importance)),
    betweennessCentrality = pct_index(if (is.finite(patch_betweenness)) patch_betweenness else finite_max(rows$betweenness_centrality)),
    fragmentationIndex = pct_index(finite_mean(rows$fragmentation_index)),
    treeCover          = pct_index(finite_mean(rows$tree_fraction)),
    canopyHeightIdx    = round(replace_na(finite_mean(rows$canopy_height_idx), 0), 4),
    heatExposure       = pct_index(finite_mean(rows$lst_rank)),
    trafficExposure    = unit_index(finite_mean(rows$traffic_exposure)),
    meanLst            = index_or_pct(finite_mean(rows$mean_lst)),
    lstIdx             = pct_index(finite_mean(rows$lst_idx)),
    lstNorm            = round(replace_na(finite_mean(rows$lst_norm), 0), 4),
    landUseGreen       = pct_index(finite_mean(rows$green_fraction_wc)),
    landUseClass       = unbox(land_use_mode(
      rows$tree_fraction,
      rows$shrub_fraction,
      rows$grass_fraction,
      rows$water_fraction,
      rows$built_fraction_wc,
      rows$bare_fraction
    )),
    interventionRank   = as.integer(if (is.finite(patch_rank)) patch_rank else finite_min(rows$intervention_rank)),
    pressures = unique(unlist(lapply(seq_len(nrow(rows)), function(i) {
      derive_pressures(
        rows$n_obs[i], rows$n_survey_dates[i], rows$observed_richness[i],
        rows$expected_richness[i], rows$ecological_residual[i],
        rows$fragmentation_index[i], rows$corridor_importance[i],
        rows$is_unsampled[i], rows$temporal_bias_flag[i]
      )
    }))),
    interventions = list()
  )
}

# ── 1. Park polygons → GeoJSON ───────────────────────────────────────────────

park_lookup <- tibble(park_id = character(), park_name = character())
green_metrics <- tibble(
  park_id = character(),
  habitat_quality_index = numeric(),
  observed_richness = numeric(),
  effort_corrected_richness = numeric(),
  survey_effort_units = numeric(),
  expected_richness = numeric(),
  species_richness_raw = numeric(),
  ecological_residual = numeric(),
  ecological_residual_normalized = numeric(),
  data_availability_ratio = numeric(),
  nature_gap_score = numeric(),
  corridor_importance = numeric(),
  betweenness_centrality = numeric(),
  intervention_rank = numeric()
)
green <- NULL
green_path <- if (file.exists(PROC_GREEN_SPACES_AGG)) {
  PROC_GREEN_SPACES_AGG
} else if (file.exists(PROC_GREEN_SPACES)) {
  PROC_GREEN_SPACES
} else {
  RAW_OSM_GREEN
}

if (file.exists(green_path)) {
  green_raw <- suppressWarnings(
    st_read(green_path, quiet = TRUE) |>
      st_transform(4326) |>
      st_collection_extract("POLYGON", warn = FALSE)
  )

  if (!"green_space_id" %in% names(green_raw)) green_raw$green_space_id <- NA_character_
  if (!"osm_id" %in% names(green_raw)) green_raw$osm_id <- seq_len(nrow(green_raw))
  if (!"source_feature_id" %in% names(green_raw)) green_raw$source_feature_id <- NA_character_
  if (!"name" %in% names(green_raw)) green_raw$name <- NA_character_
  if (!"name:ja" %in% names(green_raw)) green_raw[["name:ja"]] <- NA_character_
  if (!"nameJa" %in% names(green_raw)) green_raw$nameJa <- NA_character_
  if (!"wardId" %in% names(green_raw)) green_raw$wardId <- NA_character_
  for (col in c(
    "habitat_quality_index", "observed_richness", "effort_corrected_richness",
    "survey_effort_units", "expected_richness", "species_richness_raw",
    "ecological_residual", "ecological_residual_normalized",
    "data_availability_ratio", "nature_gap_score", "corridor_importance",
    "betweenness_centrality", "intervention_rank", "tree_fraction", "veg_fraction", "ndvi_texture", "canopy_height_idx", "mean_lst"
  )) {
    if (!col %in% names(green_raw)) green_raw[[col]] <- NA_real_
  }

  green <- green_raw |>
    mutate(
      source_id = coalesce(as.character(source_feature_id), as.character(osm_id), as.character(row_number())),
      name = coalesce(as.character(name), paste("Green space", source_id)),
      nameJa = coalesce(as.character(nameJa), as.character(.data[["name:ja"]]), name),
      id = if_else(
        !is.na(green_space_id) & nzchar(green_space_id),
        green_space_id,
        {
          slug <- make_slug(coalesce(name, source_id))
          dplyr::if_else(nchar(slug) > 0L, slug, paste0("park-", source_id))
        }
      ),
      wardId = coalesce(as.character(wardId), NA_character_)
    ) |>
    mutate(
      habitat_quality_norm           = norm_sequential(habitat_quality_index),
      effort_corrected_richness_norm = norm_sequential(effort_corrected_richness),
      expected_richness_norm         = norm_sequential(expected_richness),
      corridor_importance_norm       = norm_sequential(corridor_importance),
      tree_cover_norm                = norm_sequential(tree_fraction),
      mean_lst_norm                  = norm_sequential(mean_lst),
      ecological_residual_norm       = norm_diverging(ecological_residual),
      nature_gap_score_norm          = norm_diverging(nature_gap_score),
      intervention_rank_norm         = norm_rank(intervention_rank),
      is_unsampled                   = is.na(data_availability_ratio) | data_availability_ratio <= 0
    ) |>
    select(
      id, name, nameJa, wardId,
      habitat_quality_index, observed_richness, effort_corrected_richness,
      survey_effort_units, expected_richness, species_richness_raw,
      ecological_residual, ecological_residual_normalized,
      data_availability_ratio, nature_gap_score, corridor_importance,
      betweenness_centrality, intervention_rank,
      habitat_quality_norm, effort_corrected_richness_norm, expected_richness_norm,
      corridor_importance_norm, tree_cover_norm, mean_lst_norm,
      ecological_residual_norm, nature_gap_score_norm, intervention_rank_norm,
      is_unsampled
    )

  park_lookup <- green |>
    st_drop_geometry() |>
    transmute(park_id = id, park_name = name)

  green_metrics <- green |>
    st_drop_geometry() |>
    transmute(
      park_id = id,
      habitat_quality_index,
      observed_richness,
      effort_corrected_richness,
      survey_effort_units,
      expected_richness,
      species_richness_raw,
      ecological_residual,
      ecological_residual_normalized,
      data_availability_ratio,
      nature_gap_score,
      corridor_importance,
      betweenness_centrality,
      intervention_rank,
      habitat_quality_norm,
      effort_corrected_richness_norm,
      expected_richness_norm,
      corridor_importance_norm,
      tree_cover_norm,
      mean_lst_norm,
      ecological_residual_norm,
      nature_gap_score_norm,
      intervention_rank_norm,
      is_unsampled
    )

} else {
  message(sprintf("Skipping parks.geojson — %s not found", green_path))
}

# ── 3. Vector grid → PMTiles (frontend) + GeoJSON (PostGIS import) ───────────

grid_raw <- st_read(PROC_GRID_RESID, quiet = TRUE) |>
  st_transform(4326)

if (!exists("MAX_EXPECTED_RICHNESS")) MAX_EXPECTED_RICHNESS <- 350L

if (!"is_habitat" %in% names(grid_raw)) {
  grid_raw$is_habitat <- grid_raw$habitat_quality > 0
}
if (!"effort_corrected_richness" %in% names(grid_raw)) {
  grid_raw$effort_corrected_richness <- grid_raw$richness_corrected
}
if (!"species_richness" %in% names(grid_raw)) grid_raw$species_richness <- grid_raw$richness_corrected
if (!"path_km" %in% names(grid_raw)) grid_raw$path_km <- 0
if (!"path_local_m" %in% names(grid_raw)) grid_raw$path_local_m <- replace_na(grid_raw$path_km, 0) * 1000
if (!"observed_richness" %in% names(grid_raw)) grid_raw$observed_richness <- grid_raw$effort_corrected_richness
if (!"ecological_residual_normalized" %in% names(grid_raw)) grid_raw$ecological_residual_normalized <- NA_real_
if (!"ecological_residual_mean" %in% names(grid_raw)) grid_raw$ecological_residual_mean <- NA_real_
if (!"ecological_residual_std" %in% names(grid_raw)) grid_raw$ecological_residual_std <- NA_real_
if (!"survey_effort_units" %in% names(grid_raw)) {
  grid_raw$survey_effort_units <- if_else(
    replace_na(grid_raw$path_local_m, 0) < MIN_PATH_M,
    NA_real_,
    log1p(replace_na(grid_raw$path_local_m, 0))
  )
}
if (!"nature_gap_score" %in% names(grid_raw)) grid_raw$nature_gap_score <- NA_real_
if (!"mean_canopy" %in% names(grid_raw)) grid_raw$mean_canopy <- grid_raw$canopy_height_idx
if (!"mean_lst" %in% names(grid_raw)) {
  grid_raw$mean_lst <- grid_raw$lst_rank
}
if (!"lst_idx" %in% names(grid_raw)) grid_raw$lst_idx <- NA_real_
if (!"betweenness_centrality" %in% names(grid_raw)) grid_raw$betweenness_centrality <- grid_raw$corridor_importance
if (!"is_unsampled" %in% names(grid_raw)) {
  grid_raw$is_unsampled <- replace_na(grid_raw$path_local_m, 0) < MIN_PATH_M
}
if (!"temporal_bias_flag" %in% names(grid_raw)) grid_raw$temporal_bias_flag <- FALSE
if (!"taxonomic_shannon" %in% names(grid_raw) && "species_shannon" %in% names(grid_raw)) {
  grid_raw$taxonomic_shannon <- grid_raw$species_shannon
}
for (col in c("plant", "bird", "insect", "mammal", "fungi", "n_survey_dates", "path_km")) {
  if (!col %in% names(grid_raw)) grid_raw[[col]] <- 0
}
for (col in c(
  "tree_fraction", "shrub_fraction", "grass_fraction", "water_fraction",
  "ground_vegetation_fraction", "osm_water_fraction",
  "built_fraction_wc", "bare_fraction", "impervious_fraction",
  "green_fraction_wc", "lst_rank", "veg_fraction", "ndvi_texture"
)) {
  if (!col %in% names(grid_raw)) grid_raw[[col]] <- NA_real_
}

grid <- grid_raw |>
  select(
    cell_id, any_of("green_space_id"), habitat_quality, impact_score, nature_gap_score, composite, intervention_rank, is_habitat,
    any_of(c("tree_fraction", "shrub_fraction", "grass_fraction", "water_fraction",
             "ground_vegetation_fraction", "osm_water_fraction", "bare_fraction",
             "built_fraction_wc", "green_fraction_wc",
             "impervious_fraction", "osm_green_fraction",
             "osm_ground_veg_fraction", "osm_water_poly_fraction")),
    any_of(c("traffic_exposure", "rank_stability", "intervention_rank_ensemble")),
    any_of(c("ndvi_mean", "veg_fraction", "ndvi_texture", "lst_rank", "heat_exposure", "noise",
             "light_pollution", "disturbance_index", "water_proximity",
             "mean_canopy", "mean_lst",
             "canopy_height_idx", "lst_idx")),
    corridor_importance, connectivity_score, node_importance,
    betweenness_centrality,
    fragmentation_index, patch_area_ha,
    n_obs, species_richness, richness_corrected, observed_richness,
    effort_corrected_richness, survey_effort_units,
    taxonomic_shannon, is_unsampled, temporal_bias_flag,
    n_survey_dates, path_km, path_local_m,
    plant, bird, insect, mammal, fungi,
    expected_richness, ecological_residual, ecological_residual_normalized,
    ecological_residual_mean, ecological_residual_std
  )

n_total  <- nrow(grid_raw)
n_green  <- sum(replace_na(grid$habitat_quality, 0) > 0)
cat(sprintf("  → %d / %d cells retained (habitat_quality > 0)\n", n_green, n_total))

grid_all <- grid |> mutate(cell_id = paste0(CITY_ID, "-", cell_id))

# (Helpers defined globally above)

for (col in c(
  "ndvi_mean", "canopy_height_idx", "lst_idx", "lst_rank",
  "disturbance_index", "betweenness_centrality", "ecological_residual", "nature_gap_score",
  "expected_richness", "intervention_rank", "habitat_quality",
  "traffic_exposure", "rank_stability"
)) {
  if (!col %in% names(grid_all)) grid_all[[col]] <- NA_real_
}

grid_all <- grid_all |>
  mutate(
    ndvi_norm             = norm_sequential(ndvi_mean),
    tree_cover_norm       = norm_sequential(tree_fraction),
    # lst_rank is the heat rank (hot = high), matching heatExposure's sign.
    # lst_idx = 1 - lst_rank is a coolness index used intentionally in
    # habitat_quality; do not normalize the heat display field from it.
    lst_norm              = norm_sequential(lst_rank),
    disturbance_norm      = norm_sequential(disturbance_index),
    betweenness_norm      = norm_sequential(betweenness_centrality),
    residual_norm         = norm_diverging(ecological_residual),
    nature_gap_score_norm = norm_diverging(nature_gap_score),
    expected_richness_norm = norm_sequential(expected_richness),
    intervention_rank_norm = norm_rank(intervention_rank),
    habitat_quality_norm  = norm_sequential(habitat_quality)
  )

# ── City-wide legend stats (city_layer_stats) ───────────────────────────────
# Computed from grid_all (every cell in the city, not just habitat_quality > 0
# render cells) so percentiles reflect the full dataset each metric is drawn
# from. Metric list generated via:
#   grep -n "statForMetric(cityStats" src/lib/layer-styles.ts
LAYER_STAT_METRICS <- c(
  "nature_gap_score", "expected_richness", "ecological_residual",
  "intervention_rank", "habitat_quality", "canopy_height_idx",
  "n_obs", "betweenness_centrality", "lst_idx", "traffic_exposure"
)

city_layer_stats <- LAYER_STAT_METRICS |>
  lapply(function(metric) compute_city_stats(grid_all[[metric]], metric, CITY_ID)) |>
  bind_rows()

city_layer_stats_path <- file.path(DATA_EXPORT, "city_layer_stats.json")
jsonlite::write_json(
  city_layer_stats,
  city_layer_stats_path,
  pretty = TRUE, auto_unbox = TRUE, na = "null"
)
cat(sprintf(
  "Written: %s (%d/%d metrics with finite values)\n",
  city_layer_stats_path, nrow(city_layer_stats), length(LAYER_STAT_METRICS)
))

grid <- grid_all |> filter(habitat_quality > 0)

# ── Assign each cell to its canonical green-space patch ─────────────────────

osm_parks_path <- RAW_OSM_GREEN

if ("green_space_id" %in% names(grid) && nrow(park_lookup) > 0L) {
  grid <- grid |>
    left_join(park_lookup, by = c("green_space_id" = "park_id")) |>
    mutate(
      park_id = green_space_id,
      park_name = coalesce(park_name, green_space_id, "Green area")
    )
  cat(sprintf("  → Park attribution: %d cells linked by canonical green_space_id\n",
              sum(!is.na(grid$park_id), na.rm = TRUE)))
} else if (file.exists(osm_parks_path)) {
  osm_parks_4326 <- suppressWarnings(
    st_read(osm_parks_path, quiet = TRUE) |>
      st_transform(4326) |>
      st_collection_extract("POLYGON", warn = FALSE)
  ) |>
    transmute(
      park_id = {
        slug <- make_slug(coalesce(as.character(name), paste0("park-", row_number())))
        dplyr::if_else(nchar(slug) > 0L, slug, paste0("park-", row_number()))
      },
      park_name = coalesce(as.character(name), paste("Green area", row_number()))
    )

  park_assignment <- grid |>
    (\(x) suppressWarnings(st_centroid(x)))() |>
    st_join(osm_parks_4326, join = st_within, left = TRUE) |>
    st_drop_geometry() |>
    select(cell_id, park_id, park_name) |>
    group_by(cell_id) |>
    summarise(
      park_id = dplyr::first(park_id[!is.na(park_id)]),
      park_name = dplyr::first(park_name[!is.na(park_name)]),
      .groups = "drop"
    )

  grid <- grid |>
    left_join(park_assignment, by = "cell_id") |>
    mutate(
      park_id   = coalesce(park_id,   "city-green"),
      park_name = coalesce(park_name, "Green area")
    )
  cat(sprintf("  → Park attribution: %d cells assigned to named parks\n",
              sum(park_assignment$park_id != "city-green", na.rm = TRUE)))
} else {
  grid <- grid |>
    mutate(park_id = "city-green", park_name = "Green area")
  message("osm_green_spaces.gpkg not found — all cells assigned to 'city-green'")
}

grid_df <- st_drop_geometry(grid)

# Sampled 75th percentile of the fitted residual — the scale-free replacement for
# the old absolute `> 20` pressure threshold. See docs/methodology.md §7.
RESIDUAL_PRESSURE_CUTOFF <- local({
  r <- grid_df$ecological_residual[
    !replace_na(grid_df$is_unsampled, TRUE) & is.finite(grid_df$ecological_residual)
  ]
  if (length(r) == 0L) NA_real_ else as.numeric(stats::quantile(r, 0.75, na.rm = TRUE))
})
cat(sprintf(
  "Residual pressure cutoff (sampled p75): %s\n",
  if (is.finite(RESIDUAL_PRESSURE_CUTOFF)) {
    sprintf("%.4f", RESIDUAL_PRESSURE_CUTOFF)
  } else {
    "unavailable — any positive residual qualifies"
  }
))
n_cells <- nrow(grid_df)

cell_taxa_lookup <- read_cell_taxa()

# Top interventions with park attribution. Full intervention descriptions are
# stored in PostgreSQL for click-time detail, not in PMTiles.
top <- read_csv(PROC_TOP_INTER, show_col_types = FALSE) |>
  # Who recorded what, and when, stays in the pipeline: top_interventions.json
  # goes to a public bucket, and a GBIF observer id is the recordedBy name.
  select(-any_of(c("observer_ids_json", "observed_dates_json"))) |>
  mutate(cell_id = paste0(CITY_ID, "-", cell_id)) |>
  left_join(grid_df |> select(cell_id, park_id), by = "cell_id")

intervention_by_cell <- top |>
  mutate(
    intervention = pmap(
      list(cell_id, intervention_rank, primary_action, composite,
           counterfactual_note, connectivity_gain_pct),
      function(cid, rank, action, comp, note, gain) {
        build_intervention(cid, rank, action, comp, note, gain)
      }
    )
  ) |>
  select(cell_id, intervention)

intervention_lookup <- setNames(
  intervention_by_cell$intervention,
  intervention_by_cell$cell_id
)

park_interventions <- top |>
  group_by(park_id) |>
  summarise(
    interventions = list(lapply(seq_len(n()), function(i) {
      build_intervention(
        cell_id[i], intervention_rank[i], primary_action[i], composite[i],
        counterfactual_note[i], connectivity_gain_pct[i]
      )
    })),
    .groups = "drop"
  )
park_intervention_lookup <- setNames(park_interventions$interventions, park_interventions$park_id)

# Keep unmapped hexes only if they carry real measured vegetation cover — the
# same >= 0.10 tree/green-fraction presence bar residuals.R already uses to
# flag low-vegetation cells (see "Increase canopy and green cover" above).
# habitat_quality > 0 is NOT a vegetation test: it blends in lst_idx and
# disturbance_idx, both continuous and rarely exactly 0, so nearly every cell
# in the city clears it regardless of actual tree/shrub/grass cover.
#
# The WorldCover bar alone drops green that neither OSM nor a 10 m raster can
# see: a rooftop garden, a wildflower strip in front of a building, a courtyard
# lawn. On Porto that is ~5,700 cells (~2 km2) at >= 0.30 CIR veg_fraction,
# excluded from the tileset entirely rather than merely uncoloured. Admit them
# on the sub-metre CIR measurement where a city has one.
#
# pmax(), not coalesce(), across the WorldCover fractions. process_tile.R
# replace_na()s all six to 0 together whenever the landcover raster reads, so
# tree_fraction is never NA when the others are populated and coalesce()
# returned it every time — shrub, grass and green_fraction_wc were dead
# arguments and this was a tree bar wearing a green bar's name. A 20 m hex of
# pure WorldCover grassland (grass_fraction 1.0, tree_fraction 0) failed it.
# Citywide that wrongly excluded 12,287 Amsterdam land cells (~4.3 km2).
# pmax(na.rm = TRUE) still yields NA when every fraction is NA, so the
# coalesce(..., 0) around it keeps cities without a landcover raster unchanged.
#
# 0.15, not 0.30: the old bar assumed a low cut would admit dark roofs and wet
# asphalt. Sentinel-2 NDVI — an independent 10 m reflectance measurement — says
# otherwise. Mean S2 NDVI by CIR veg_fraction band on Amsterdam land cells:
# <0.05 -> 0.204, 0.05-0.10 -> 0.327, 0.10-0.15 -> 0.358, 0.15-0.20 -> 0.390,
# 0.20-0.25 -> 0.413, 0.25-0.30 -> 0.438, >=0.30 -> 0.651. Pure WorldCover
# built-up cells average 0.234. Everything from 0.15 up is well clear of the
# built baseline and rises monotonically, so the 0.15-0.30 band is real mixed
# green (verges, courtyard lawns, rooftop planting), not JPEG noise. Below
# 0.05 the S2 signal converges on the built baseline — that is where the noise
# floor actually is. 0.10 would also be defensible; 0.15 keeps a margin.
# 30% of a 346 m2 hex is ~104 m2, so the old bar rejected any 3 m verge
# crossing a cell (~60 m2 -> 0.17) — exactly the green this arm exists to catch.
# coalesce(veg_fraction, 0) leaves cities without CIR unchanged.
# The rule itself is in_render_grid() in config.R, shared with the Nature gap.
hexgrid_render <- grid |>
  filter(in_render_grid(park_id, tree_fraction, shrub_fraction, grass_fraction,
                        green_fraction_wc, veg_fraction))

if (!is.null(green)) {
  metric_park_ids <- unique(hexgrid_render$park_id)
  green_export <- green |>
    filter(id %in% metric_park_ids)

  parks_path <- gz_path(file.path(DATA_EXPORT, "parks.geojson"))
  write_geojson(green_export, parks_path)
  cat(sprintf("Written: %s (%d metric-backed parks)\n", parks_path, nrow(green_export)))
}

cat(sprintf(
  "  → PMTiles render grid: %d / %d cells retained (named green spaces + unmapped vegetated hexes)\n",
  nrow(hexgrid_render), nrow(grid)
))

# Opportunity gap: loaded here, needed by the tiles, cell details, park stats and
# manifest below. Its cell_id is the grid's, before the city prefix.
OPPORTUNITY_RECORD <- opportunity_record()
opportunity <- opportunity_cells()
if (!is.null(opportunity) && is.null(OPPORTUNITY_RECORD)) {
  warning("opportunity_gap.csv without opportunity_model.json — opportunity gap not exported.", call. = FALSE)
  opportunity <- NULL
}
if (!is.null(opportunity)) {
  opportunity$cell_id <- paste0(CITY_ID, "-", opportunity$cell_id)
  opportunity_labels <- OPPORTUNITY_RECORD$validation$labels
  checked_groups <- names(opportunity_labels)[vapply(
    opportunity_labels, function(l) identical(l$label, "checked"), logical(1)
  )]
  checked_cols <- intersect(paste0("gap_", checked_groups), names(opportunity))
  # The part of each cell's gap from groups labelled checked in this city, so
  # the map can show how much of a number has been checked against records.
  opportunity$gap_checked <- if (length(checked_cols)) {
    rowSums(opportunity[, checked_cols, drop = FALSE])
  } else 0
  opportunity_tile <- data.frame(
    cellId = opportunity$cell_id,
    expectedSpecies = round(opportunity$expected_species, 1),
    opportunityGap = round(opportunity$opportunity_gap, 1),
    opportunityGapChecked = round(opportunity$gap_checked, 1)
  )
  cat(sprintf("Opportunity gap: %d cells; checked groups: %s\n", nrow(opportunity),
              if (length(checked_groups)) paste(checked_groups, collapse = ", ") else "none"))
}

hexgrid_tiles <- hexgrid_render |>
  transmute(
    cellId             = cell_id,
    parkId             = park_id,
    parkName           = park_name,
    impactScore        = as.integer(round(replace_na(nature_gap_score, 0))),
    natureGapScore     = if_else(is_unsampled, 0, round(replace_na(nature_gap_score, 0), 1)),
    expectedRichness   = round(replace_na(expected_richness, 0), 1),
    ecologicalResidual = if_else(is_unsampled, 0, round(replace_na(ecological_residual, 0), 1)),
    # A z-score against the city mean, not a 0-1 index — it stays a float, at
    # 0.01 SD. Quantizing it to 0-100 would clamp Gent's -65..0.3 range to zero.
    ecologicalResidualNormalized = if_else(is_unsampled, 0, round(replace_na(ecological_residual_normalized, 0), 2)),
    habitatQuality     = pct_index(habitat_quality),
    observedRichness   = if_else(is_unsampled, 0, round(replace_na(observed_richness, 0), 1)),
    nObs               = as.integer(replace_na(n_obs, 0L)),
    corridorImportance = pct_index(corridor_importance),
    betweennessCentrality = pct_index(betweenness_centrality),
    treeCover          = pct_index(tree_fraction),
    canopyHeightIdx    = unit_index(canopy_height_idx),
    vegFraction        = unit_index(veg_fraction),
    ndviTexture        = unit_index(ndvi_texture),
    heatExposure       = pct_index(lst_rank),
    # unit_index(), NOT pct_index(): layer-styles.ts unitInterval() tells a
    # quantized integer from a legacy 0-1 float by magnitude, so a value of
    # exactly 1 reads as 1.0 and paints a 1%-exposure cell at full intensity.
    # traffic_exposure is bunched near zero (Porto p05 0.006, p10 0.016), so a
    # large share of cells land on that ambiguous value — pct_index() made the
    # whole low end render as maximum.
    trafficExposure    = unit_index(traffic_exposure),
    # Share of CONN_ENSEMBLE_R runs placing the cell in the top N. Filter the
    # intervention layer on this: interventionRank alone is a single-R result.
    rankStability      = unit_index(rank_stability),
    meanLst            = index_or_pct(mean_lst),
    lstIdx             = pct_index(lst_idx),
    landUseGreen       = pct_index(green_fraction_wc),
    landUseClass       = land_use_class(
      tree_fraction, shrub_fraction, grass_fraction,
      water_fraction, built_fraction_wc, bare_fraction
    ),
    interventionRank   = as.integer(replace_na(intervention_rank, 50L)),
    # Remote-sensing / structural layers are valid regardless of pedestrian
    # survey effort, so they are not masked by is_unsampled.
    ndviNorm           = unit_index(ndvi_norm),
    treeCoverNorm      = unit_index(tree_cover_norm),
    lstNorm            = unit_index(lst_norm),
    disturbanceNorm    = unit_index(disturbance_norm),
    betweennessNorm    = unit_index(betweenness_norm),
    # corridor_importance is already a 0-1 percentile rank from
    # 04_connectivity, so it needs no further normalisation — re-stretching it
    # by p05/p95 would only clip the tails of an intentionally uniform scale.
    # This is what the connectivity layer draws: betweennessNorm stretches raw
    # betweenness, which under a dispersal cutoff peaks around 8e-05 with a
    # median of 0 and carries almost no visible signal.
    corridorImportanceNorm = unit_index(corridor_importance),
    expectedNorm       = unit_index(expected_richness_norm),
    habitatQualityNorm = unit_index(habitat_quality_norm),
    # Biodiversity-inference layers stay excluded (zeroed) for unsampled cells.
    residualNorm       = if_else(is_unsampled, 0L, signed_unit_index(residual_norm)),
    natureGapScoreNorm = if_else(is_unsampled, 0L, signed_unit_index(nature_gap_score_norm)),
    interventionRankNorm = if_else(is_unsampled, 0L, unit_index(intervention_rank_norm)),
    # Those zeros sit on the diverging ramp's midpoint, so without this flag an
    # unsampled cell painted "near expected" — 70.7% of Porto's drawn hexes.
    # layer-styles.ts withUnsampledFallback() greys any feature carrying it.
    # TRUE only: NA is dropped from the tiles, so sampled cells cost no bytes.
    # Porto measured +0.30 MiB; Gent's tighter shard is estimated at ~+0.3 MiB,
    # leaving it ~0.3 MiB under MAX_UPLOAD_BYTES.
    isUnsampled        = if_else(is_unsampled, TRUE, NA)
  )

render_cell_count <- nrow(hexgrid_tiles)
opportunity_only_count <- 0L
if (!is.null(opportunity)) {
  hexgrid_tiles <- hexgrid_tiles |> left_join(opportunity_tile, by = "cellId")
  hexgrid_tiles$opportunityOnly <- NA
  # Every other cell joins the tiles for the opportunity layer alone: the built-
  # up cells the render filter above leaves out hold about half of Porto's gap.
  # They carry only the opportunity fields (the rest are null, so they cost no
  # bytes) and opportunityOnly = TRUE; every other layer must filter them out
  # (src/lib/layer-styles.ts). Size is held under MAX_UPLOAD_BYTES by sharding
  # (SHARD_TILES in the city file), never by the zoom ladder below.
  extra <- grid_all |>
    filter(!cell_id %in% hexgrid_render$cell_id) |>
    transmute(cellId = cell_id) |>
    inner_join(opportunity_tile, by = "cellId")
  extra$opportunityOnly <- TRUE
  for (col in setdiff(names(hexgrid_tiles), names(extra))) {
    extra[[col]] <- hexgrid_tiles[[col]][NA_integer_]
  }
  extra <- extra[, names(hexgrid_tiles)]
  opportunity_only_count <- nrow(extra)
  hexgrid_tiles <- rbind(hexgrid_tiles, extra)
  rm(extra)
  cat(sprintf("  → PMTiles opportunity-only cells: %d (tiles now %d cells)\n",
              opportunity_only_count, nrow(hexgrid_tiles)))
}
OPPORTUNITY_MANIFEST <- opportunity_manifest(OPPORTUNITY_RECORD, opportunity_only_count)

# Green focus: the Nature gap classes, on green cells only — the render cells
# themselves (in_render_grid(), shared with green_focus.R).
GREEN_FOCUS_RECORD <- green_focus_record()
green_focus <- green_focus_cells()
if (!is.null(green_focus) && is.null(GREEN_FOCUS_RECORD)) {
  warning("green_focus.csv without green_focus.json — green focus not exported.", call. = FALSE)
  green_focus <- NULL
}
if (!is.null(green_focus)) {
  green_focus$cell_id <- paste0(CITY_ID, "-", green_focus$cell_id)
  hexgrid_tiles <- hexgrid_tiles |>
    left_join(data.frame(cellId = green_focus$cell_id,
                         focusClass = green_focus$focus_class,
                         focusHint = green_focus$exposure_hint,
                         speciesNearby = as.integer(green_focus$species_nearby)),
              by = "cellId")
  cat(sprintf("Green focus: %d green cells, %d of them in the tiles\n",
              nrow(green_focus), sum(!is.na(hexgrid_tiles$focusClass))))
}
GREEN_FOCUS_MANIFEST <- green_focus_manifest(GREEN_FOCUS_RECORD)

hexgrid_tilesets <- write_hexgrid_tilesets(hexgrid_tiles, DATA_EXPORT)
# The first archive with the full render contract describes the tileset.
full_validations <- Filter(function(v) !isTRUE(v$opportunityOnly), hexgrid_tilesets$validations)
pmtiles_validation <- if (length(full_validations)) full_validations[[1L]] else hexgrid_tilesets$validations[[1L]]
for (tileset_file in hexgrid_tilesets$files) {
  cat(sprintf("Written: %s (source-layer: %s)\n",
              file.path(DATA_EXPORT, tileset_file), PMTILES_SOURCE_LAYER))
}

# Derived ecological network (04_connectivity/network_derive.R): habitat-core
# nodes and the least-cost corridors between them. A corridor is emitted as one
# or more sections sharing a corridorId — extra sections exist only where the
# route is genuinely interrupted, so `kind` can mark the break without the line
# changing quality class along its length. The cells themselves stay in
# hexgrid.pmtiles and carry the analytical detail at close zoom.
network_paths_present <- exists("PROC_NETWORK_EDGES") && exists("PROC_NETWORK_NODES") &&
  file.exists(PROC_NETWORK_EDGES) && file.exists(PROC_NETWORK_NODES)

if (network_paths_present) {
  network_edges <- st_read(PROC_NETWORK_EDGES, quiet = TRUE) |> st_transform(4326)
  network_nodes <- st_read(PROC_NETWORK_NODES, quiet = TRUE) |> st_transform(4326)

  network_edges_path <- file.path(DATA_EXPORT, "connectivity-network-edges.geojson")
  write_geojson_chunked(network_edges, network_edges_path)
  cat(sprintf(
    "Written: connectivity-network-edges.geojson.gz (%d sections across %d corridors)\n",
    nrow(network_edges), length(unique(network_edges$corridorId))
  ))

  network_nodes_path <- file.path(DATA_EXPORT, "connectivity-network-nodes.geojson")
  write_geojson_chunked(network_nodes, network_nodes_path)
  cat(sprintf(
    "Written: connectivity-network-nodes.geojson.gz (%d nodes: %d major, %d secondary, %d stepping stones)\n",
    nrow(network_nodes),
    sum(network_nodes$tier == "major"),
    sum(network_nodes$tier == "secondary"),
    sum(network_nodes$tier == "stepping-stone")
  ))
} else {
  message(sprintf(
    "Skipping connectivity network export — %s not found. Re-run 04_connectivity/connectivity.R.",
    PROC_NETWORK_EDGES
  ))
}

if (exists("PROC_CELL_ATTR") && file.exists(PROC_CELL_ATTR)) {
  cell_attr_base <- st_read(PROC_CELL_ATTR, quiet = TRUE) |>
    st_transform(4326) |>
    select(-any_of(c("nature_gap_score", "observed_richness")))
} else {
  cell_attr_base <- grid |>
    transmute(
      cell_id,
      expected_richness,
      effort_corrected_richness,
      survey_effort_units,
      ecological_residual,
      ecological_residual_normalized,
      ecological_residual_mean,
      ecological_residual_std,
      nature_gap_score,
      corridor_importance,
      intervention_rank,
      heat_exposure = lst_rank,
      noise = NA_real_,
      light_pollution = NA_real_,
      disturbance_index = NA_real_,
      fragmentation = fragmentation_index,
      fragmentation_index,
      water_proximity = NA_real_,
      connectivity_score = coalesce(connectivity_score, corridor_importance),
      node_importance = NA_real_,
      path_km,
      path_local_m,
      is_unsampled,
      temporal_bias_flag,
      last_updated = Sys.time()
    )
}

cell_detail_attrs <- grid_all |>
  rowwise() |>
  mutate(
    species = list(species_list(plant, bird, insect, mammal, fungi)),
    pressures = list(derive_pressures(
      n_obs, n_survey_dates, observed_richness,
      expected_richness, ecological_residual,
      fragmentation_index, corridor_importance,
      is_unsampled, temporal_bias_flag
    )),
    interventions = list({
      iv <- intervention_lookup[[cell_id]]
      if (is.null(iv)) list() else list(iv)
    })
  ) |>
  ungroup() |>
  st_drop_geometry() |>
  transmute(
    cell_id,
    impact_score = as.integer(round(replace_na(nature_gap_score, 0))),
    nature_gap_score = if_else(is_unsampled, NA_real_, round(replace_na(nature_gap_score, 0), 1)),
    # Order matters: mutate() evaluates sequentially, so the index must be taken
    # before pct_index() overwrites habitat_quality with an integer 0-100. The
    # previous order exported habitat_quality_index as that percentage (Porto
    # median 40 against a true index of 0.397), which the detail panel then
    # rendered as "40.000".
    habitat_quality_index = round(replace_na(habitat_quality, 0), 4),
    habitat_quality = pct_index(habitat_quality),
    species_richness_raw = as.integer(replace_na(species_richness, 0L)),
    observed_richness = if_else(is_unsampled, NA_real_, round(replace_na(observed_richness, 0), 1)),
    max_expected_richness = as.integer(MAX_EXPECTED_RICHNESS),
    n_obs = as.integer(replace_na(n_obs, 0L)),
    n_survey_dates = as.integer(replace_na(n_survey_dates, 0L)),
    # Reads the 0-1 index, not the overwritten percentage: habitat_potential()
    # thresholds at 0.70/0.40, so against a 0-100 value every cell scored "high"
    # (all 119,785 Porto cells in the 2026-08-19 export).
    habitat_potential = habitat_potential(habitat_quality_index),
    observer_effort_score = round(replace_na(n_obs, 0) / pmax(replace_na(path_km, 0), 0.01), 1),
    taxonomic_diversity = round(replace_na(taxonomic_shannon, 0), 1),
    species = vapply(
      species,
      jsonlite::toJSON,
      character(1),
      auto_unbox = TRUE, null = "null", na = "null"
    ),
    pressures = vapply(
      pressures,
      jsonlite::toJSON,
      character(1),
      auto_unbox = TRUE, null = "null", na = "null"
    ),
    interventions = vapply(
      interventions,
      jsonlite::toJSON,
      character(1),
      auto_unbox = TRUE, null = "null", na = "null"
    ),
    tree_cover = pct_index(tree_fraction),
    land_use_green = pct_index(green_fraction_wc),
    veg_fraction = round(veg_fraction, 4),
    ndvi_texture = round(ndvi_texture, 4)
  )

cell_attr <- cell_attr_base |>
  left_join(cell_detail_attrs, by = "cell_id") |>
  mutate(
    city_id = CITY_ID,
    dataset_id = DATA_VERSION,
    generated_at = GENERATED_AT
  )

cell_attr_path <- file.path(DATA_EXPORT, "cell_attributes.geojson")
write_geojson_chunked(cell_attr, cell_attr_path)
cat(sprintf("Written: %s (gzip, or -part-NNN.geojson.gz when chunked)\n", gz_path(cell_attr_path)))

# The opportunity block joins the panel's detail only, not cell_attributes: the
# database projection and its import are unchanged.
cell_details <- if (!is.null(opportunity)) {
  cell_attr |>
    left_join(data.frame(cell_id = opportunity$cell_id,
                         opportunity = opportunity_detail_json(opportunity, opportunity_labels)),
              by = "cell_id")
} else cell_attr
if (!is.null(green_focus)) {
  cell_details <- cell_details |>
    left_join(data.frame(cell_id = green_focus$cell_id, focus = green_focus_detail_json(green_focus)),
              by = "cell_id")
}
write_cell_details_sharded(cell_details, file.path(DATA_EXPORT, "cell-details"))
rm(cell_details)

# ── 4. Per-cell stats + park aggregates + interventions ───────────────────────

cat(sprintf("Building park aggregate stats from %d cells...\n", n_cells))

park_stats_out <- list()
for (pid in unique(grid_df$park_id)) {
  rows <- grid_df |> filter(park_id == pid)
  stats <- aggregate_park_stats(
    rows,
    MAX_EXPECTED_RICHNESS,
    cell_taxa_lookup,
    green_metrics |> filter(park_id == pid)
  )
  if (!is.null(stats) && !is.null(opportunity)) {
    m <- match(rows$cell_id, opportunity$cell_id)
    m <- m[!is.na(m)]
    if (length(m)) {
      stats$opportunity <- list(
        expected = round(mean(opportunity$expected_species[m]), 2),
        gap = round(mean(opportunity$opportunity_gap[m]), 2),
        gapChecked = round(mean(opportunity$gap_checked[m]), 2)
      )
    }
  }
  if (!is.null(stats)) {
    park_iv <- park_intervention_lookup[[pid]]
    if (!is.null(park_iv)) stats$interventions <- park_iv
    park_stats_out[[pid]] <- stats
  }
}

jsonlite::write_json(
  park_stats_out,
  file.path(DATA_EXPORT, "park-stats.json"),
  pretty = TRUE, auto_unbox = TRUE, null = "null", na = "null"
)
cat(sprintf("Written: park-stats.json (%d parks)\n", length(park_stats_out)))

jsonlite::write_json(top, file.path(DATA_EXPORT, "top_interventions.json"), pretty = TRUE)
cat("Written: top_interventions.json\n")

# ── 4b. Residual window and observation coverage (methodology §7.1) ─────────
# Measured on the published quantities, for the manifest. Hex: every cell
# (grid_all, not the habitat-filtered grid), sampled subset. Parks: the
# unrounded values in green_metrics — park-stats.json rounds expectedRichness
# to 0.1, which would move Porto's park lambda from 0.0129 to 0.0149.
hex_sampled <- !grid_all$is_unsampled
RESIDUAL_WINDOW_RECORD <- list(
  hex = residual_window(
    grid_all$expected_richness[hex_sampled],
    grid_all$effort_corrected_richness[hex_sampled]
  ),
  # Empty when parks.geojson was skipped, which records n = 0, "undetermined".
  patch = residual_window(green_metrics$expected_richness, green_metrics$effort_corrected_richness)
)
OBSERVATION_COVERAGE <- observation_coverage(
  grid_all$is_unsampled, grid_all$n_obs, grid_all$species_richness
)
for (scale in names(RESIDUAL_WINDOW_RECORD)) {
  cat(format_residual_window(scale, RESIDUAL_WINDOW_RECORD[[scale]]), "\n")
}
cat(sprintf(
  "Observation coverage: %d / %d cells admitted; %d hold >= 1 species; %.1f%% of %s records fall in excluded cells\n",
  OBSERVATION_COVERAGE$cellsAdmitted, OBSERVATION_COVERAGE$cellsTotal,
  OBSERVATION_COVERAGE$admittedWithSpecies,
  100 * OBSERVATION_COVERAGE$recordsDiscardedShare,
  format(OBSERVATION_COVERAGE$recordsTotal, big.mark = ",")
))

# ── 5. Summary ────────────────────────────────────────────────────────────────

staged <- stage_versioned_exports(
  pmtiles_validation,
  cell_count = render_cell_count,
  park_count = length(park_stats_out),
  tilesets = hexgrid_tilesets
)

storage_folder <- paste0("pipeline-export/", CITY_ID, "/", DATA_VERSION, "/")
cat(sprintf("\nExport complete for city: %s\n", CITY_ID))
cat(sprintf("Data version: %s\n", DATA_VERSION))
cat(sprintf("Upload these files to Supabase Storage folder '%s':\n", storage_folder))
for (f in staged$files) {
  p <- file.path(VERSIONED_EXPORT_DIR, f)
  sz <- file.info(p)$size / 1024^2
  cat(sprintf("  ✓ %s (%.1f MB)\n", f, sz))
}
cat(sprintf("Also upload/update stable pointer: pipeline-export/%s/current.json\n", CITY_ID))
cat("\nThis dataset is NOT live yet. Once everything is uploaded, publish it from pipeline/ with:\n")
cat(sprintf(
  "  NATUREGAP_CITY=%s NATUREGAP_DATA_VERSION=%s POSTGRES_IMPORT_REQUIRED=1 Rscript --vanilla 07_import/import_to_postgres.R\n",
  CITY_ID, DATA_VERSION
))
