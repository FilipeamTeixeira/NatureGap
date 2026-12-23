# NatureGap — Check that an uploaded dataset is complete before it goes live
#
# The site follows the active row in public.pipeline_datasets, so activating a
# dataset whose files are not in Storage takes the city offline. This compares
# the local export's manifest with what the public bucket serves: the manifest
# itself, then every file it lists, by size. Read-only; needs only
# NEXT_PUBLIC_SUPABASE_URL (the bucket is public-read).
#
# Uses PIPELINE_EXPORT_BUCKET and supabase_project_url() from
# prune_stale_storage.R; source that file first.

storage_public_url <- function(object_path, base_url = supabase_project_url()) {
  sprintf(
    "%s/storage/v1/object/public/%s/%s",
    sub("/$", "", base_url), PIPELINE_EXPORT_BUCKET, object_path
  )
}

# Status and size of each public object, in the order given. Status is NA when
# the request itself failed (network, timeout). Server errors and failed
# requests are tried again, so a hiccup is not reported as a missing file.
storage_object_heads <- function(object_paths, base_url = supabase_project_url(), attempts = 3L) {
  out <- data.frame(
    path = object_paths, status = NA_integer_, bytes = NA_real_,
    stringsAsFactors = FALSE
  )
  pending <- seq_along(object_paths)
  for (attempt in seq_len(attempts)) {
    if (attempt > 1L) Sys.sleep(2)
    requests <- lapply(object_paths[pending], function(path) {
      httr2::request(storage_public_url(path, base_url)) |>
        httr2::req_method("HEAD") |>
        # A compressed reply carries no content-length, so ask for a plain one.
        httr2::req_headers(`Accept-Encoding` = "identity") |>
        httr2::req_timeout(20) |>
        httr2::req_error(is_error = function(resp) FALSE)
    })
    responses <- httr2::req_perform_parallel(
      requests, on_error = "continue", progress = FALSE, max_active = 12
    )
    for (k in seq_along(pending)) {
      if (!inherits(responses[[k]], "httr2_response")) next
      i <- pending[[k]]
      size <- httr2::resp_header(responses[[k]], "content-length")
      out$status[[i]] <- httr2::resp_status(responses[[k]])
      out$bytes[[i]] <- if (is.null(size)) NA_real_ else as.numeric(size)
    }
    pending <- which(is.na(out$status) | out$status == 429L | out$status >= 500L)
    if (length(pending) == 0L) break
  }
  out
}

# NULL when the object is missing or cannot be read as JSON.
storage_json <- function(object_path, base_url = supabase_project_url()) {
  tryCatch({
    resp <- httr2::request(storage_public_url(object_path, base_url)) |>
      httr2::req_timeout(20) |>
      httr2::req_retry(max_tries = 3) |>
      httr2::req_perform()
    jsonlite::fromJSON(httr2::resp_body_string(resp), simplifyVector = FALSE)
  }, error = function(err) NULL)
}

# Named vector, file path -> bytes, from a manifest's `files` block.
manifest_file_sizes <- function(manifest) {
  files <- unname(manifest$files)
  if (length(files) == 0L) return(numeric(0))
  sizes <- vapply(files, function(f) as.numeric(f$bytes), numeric(1))
  names(sizes) <- vapply(files, function(f) as.character(f$path), character(1))
  sizes[order(names(sizes))]
}

# Everything that would stop this dataset from working once live, one line per
# problem; empty when it is safe to activate.
storage_upload_problems <- function(city_id, dataset_id, manifest, base_url = supabase_project_url()) {
  if (!requireNamespace("httr2", quietly = TRUE)) {
    return("package 'httr2' is not installed, so the upload cannot be checked")
  }
  if (!nzchar(base_url)) {
    return("NEXT_PUBLIC_SUPABASE_URL is not set, so the upload cannot be checked")
  }
  expected <- manifest_file_sizes(manifest)
  if (length(expected) == 0L) return("the local manifest.json lists no files")
  if (!any(endsWith(names(expected), ".pmtiles"))) {
    return("the local manifest.json lists no map tiles (.pmtiles)")
  }

  problems <- character(0)
  prefix <- paste0(city_id, "/", dataset_id, "/")
  online <- storage_json(paste0(prefix, "manifest.json"), base_url)
  if (is.null(online)) {
    problems <- "manifest.json: not in Storage, or not readable"
  } else if (!identical(online$datasetId, dataset_id) ||
             !identical(manifest_file_sizes(online), expected)) {
    problems <- "manifest.json: the copy in Storage differs from the local export"
  }

  heads <- storage_object_heads(paste0(prefix, names(expected)), base_url)
  # Storage answers 400, not 404, for a public object that does not exist.
  found <- heads$status %in% 200L
  missing <- heads$status %in% c(400L, 404L)
  wrong_size <- found & !(heads$bytes %in% NA_real_) & heads$bytes != expected
  unknown <- !found & !missing | found & is.na(heads$bytes)
  c(
    problems,
    sprintf("%s: not in Storage", names(expected)[missing]),
    sprintf(
      "%s: %.0f bytes in Storage, %.0f in the export",
      names(expected)[wrong_size], heads$bytes[wrong_size], expected[wrong_size]
    ),
    sprintf(
      "%s: could not be checked (HTTP %s)",
      names(expected)[unknown], heads$status[unknown]
    )
  )
}

# current.json is only the site's fallback and what sync:pipeline-from-storage
# follows, so a stale pointer is worth a warning, not a refusal.
warn_if_pointer_differs <- function(city_id, dataset_id, base_url = supabase_project_url()) {
  pointer <- storage_json(paste0(city_id, "/current.json"), base_url)
  online_id <- if (is.null(pointer)) "<missing>" else as.character(pointer$datasetId)
  if (!identical(online_id, dataset_id)) {
    message(sprintf(
      "Note: %s/current.json in Storage points to %s, not %s. Upload the matching current.json.",
      city_id, online_id, dataset_id
    ))
  }
  invisible(online_id)
}
