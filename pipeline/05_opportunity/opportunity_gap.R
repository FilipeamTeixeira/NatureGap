# NatureGap — Step 05: Opportunity gap
#
# How many more native species the models expect in real places of this city
# that are like each 20 m cell's surroundings but greener. docs/methodology.md
# §15.
#
# Why not a measured gap: Porto's and Gent's records say what is present, not
# reliably what is missing — every per-place test of absence failed
# (sensitivity/prototype_spatial_gap.R, prototype_occupancy_gap.R). What they do
# support, pooled across the city, is which habitats go with which species, and
# the habitat layers cover every cell. Validated in
# sensitivity/prototype_opportunity_gap.R on Porto and Gent.
#
# Method (settings: "Opportunity gap" in config.R):
#   1. One occupancy model per native species of every group in
#      OPPORTUNITY_GROUPS recorded at OPPORTUNITY_MIN_SITES or more blocks of
#      OPPORTUNITY_BLOCK_M, with visit-based detection
#      (05_opportunity/occupancy_model.R). Occupancy covariates: habitat
#      (trees, grass/shrub, canopy height, 0.5 m vegetation, water, water
#      proximity, corridor importance, built cover, block size) and pressures
#      (heat anomaly, light, noise, traffic).
#   2. Each cell reads those covariates averaged within OPPORTUNITY_WINDOW_M.
#      Expected species = sum of psi over the counted species, per group and in
#      total.
#   3. Opportunity gap = mean expected species over the OPPORTUNITY_MATCH_K
#      windows most like this one (OPPORTUNITY_MATCH_VARS: water, water
#      proximity, noise, traffic, light, window size) among the greener quarter
#      of windows with the same land use (06_export/export.R land_use_class();
#      greenness = mean of the four standardised OPPORTUNITY_HABITAT_LEVER
#      measures, at or above OPPORTUNITY_HABITAT_Q), minus expected species
#      here. Windows already in the greener quarter have no gap. What comes
#      with greener places is left free to differ: the four measures, built
#      cover, heat and corridor importance. A negative gap means greener places
#      like this one hold fewer of the species expected here — in Gent, open
#      and rough ground whose species would lose out to trees.
#      Why matching, not raising each measure: the four move together (tree
#      cover and canopy height r = 0.84 in Porto), so raising them one at a
#      time built places that do not exist, where the models' partial effects
#      ran backwards — woodland birds lost species when trees were added, and
#      15% of Porto's cells and 32% of Gent's came out below -1. Pressures are
#      matched, not a lever: across blocks they cannot be told apart (noise and
#      traffic r > 0.8), and lowering them gave fewer species in places, which
#      is roads' verge habitat showing through, not harm undone.
#   4. Every recorded native species too rare to model is listed per cell as
#      found within the window, rarest first — a fact, not a prediction.
#
# Introduced species (introduced_species.R, cached by
# 01_ingest/introduced_species.R) are not fitted and are left out of every sum,
# gap, test and list. Their records still count towards each visit's list
# length, which measures everyone else's detection: visits are built from all
# records before any species is set aside. (Fitting them changed nothing and
# cost most of the run: 402 of Gent's 587 qualifying plants are introduced.)
#
# Every group counts. Each is labelled per city by its own records test, rerun
# every time, and the labels travel with the numbers (PROC_OPPORTUNITY_MODEL):
#   checked       per well-recorded block, the group's expected species predict
#                 its recorded species beyond effort: partial Spearman rho >=
#                 OPPORTUNITY_PASS_RHO after removing log visits, and its whole
#                 range above zero.
#   mismatch      tested, and the whole range is below OPPORTUNITY_PASS_RHO.
#   unclear       tested, but the range allows both a match and none.
#   insufficient  fewer than OPPORTUNITY_MIN_TEST_BLOCKS well-recorded blocks:
#                 too few records to test.
# Expectations come from models that did not see the block or its 1 km square
# (OPPORTUNITY_CV_SQUARE_M), averaged over OPPORTUNITY_CV_REPEATS ways of
# dealing squares into folds; the range resamples squares.
# Two citywide diagnostics are recorded beside them: signal (in well-recorded
# blocks, cross-validated psi separates recorded from unrecorded species better
# than psi permuted within species; also per group) and direction (woodland
# species gain with trees, built-up species have a positive built-cover
# coefficient).
#
# Never breaks a run: missing inputs or an error leave a warning and no outputs
# — the previous run's are removed first, so a stale gap can never be exported
# against a rebuilt grid.
#
# Outputs:
#   PROC_OPPORTUNITY        per cell: cell_id, land_use_window,
#                           expected_species, opportunity_gap, top_species,
#                           and per group g of OPPORTUNITY_GROUPS expected_<g>,
#                           gap_<g>, top_<g>; rare_species_n, rare_species;
#                           opportunity_gap_low/_high (range, NA where nothing
#                           greener was compared)
#   PROC_OPPORTUNITY_MODEL  settings, data window, species counted, introduced
#                           species left out and why, group labels, rare
#                           species summary, greener-quarter thresholds and
#                           match diagnostics, standardisation,
#                           coefficients, validation

if (!exists("CONFIG_LOADED")) source(here::here("config.R"))
suppressMessages({library(sf); library(dplyr); library(tidyr); library(terra)})

# load_obs_for_tiling() and classify_taxon_group(). Already loaded in a full
# run (step 2); process_tile.R defines functions only, so sourcing it alone
# runs nothing.
if (!exists("load_obs_for_tiling") || !exists("classify_taxon_group")) {
  suppressMessages(source(here::here("02_habitat", "process_tile.R"), local = FALSE))
}
source(here::here("05_opportunity", "occupancy_model.R"), local = FALSE)
source(here::here("introduced_species.R"), local = FALSE)

# land_use_class() lives in 06_export/export.R, which runs the whole export when
# sourced. Only its definition is evaluated, so "same land use" means exactly
# what the map's Land use layer means.
if (!exists("land_use_class")) {
  for (e in parse(here::here("06_export", "export.R"))) {
    if (is.call(e) && identical(e[[1]], as.name("<-")) &&
        identical(e[[2]], as.name("land_use_class"))) eval(e, envir = globalenv())
  }
}

OPPORTUNITY_HABITAT  <- c("tree", "grass_shrub", "canopy_height", "veg_fraction", "water",
                          "water_proximity", "corridor", "built")
OPPORTUNITY_PRESSURE <- c("heat", "light", "noise", "traffic")
OPPORTUNITY_COVARIATES <- c(OPPORTUNITY_HABITAT, OPPORTUNITY_PRESSURE, "log_cells")

opportunity_run <- function() {
  t_start <- Sys.time()
  if (OPPORTUNITY_CV_SQUARE_M %% OPPORTUNITY_BLOCK_M != 0) {
    stop("OPPORTUNITY_CV_SQUARE_M must be a multiple of OPPORTUNITY_BLOCK_M")
  }
  if (!exists("land_use_class")) stop("land_use_class() not found in 06_export/export.R")
  if (!requireNamespace("FNN", quietly = TRUE)) stop("package FNN is required: install.packages(\"FNN\")")
  # Fail fast, before any fitting, if the introduced-species caches are absent.
  intro <- introduced_species(CITY_COUNTRY, BBOX_FETCH, fetch = FALSE)

  grid <- st_read(PROC_GRID_RESID, quiet = TRUE, query = paste(
    "SELECT cell_id, tree_fraction, shrub_fraction, grass_fraction, water_fraction,",
    "built_fraction_wc, canopy_height_m, veg_fraction, water_proximity,",
    "corridor_importance, lst_celsius, light_pollution, noise, traffic_exposure, geom",
    "FROM grid_residuals"
  ))

  # The pipeline's own loader and quality gates, with the GPS gate at this
  # stage's scale. load_obs_for_tiling() reads the global, so it is swapped for
  # the call and always restored.
  saved_gate <- OBS_MAX_ACCURACY_M
  assign("OBS_MAX_ACCURACY_M", OPPORTUNITY_MAX_ACCURACY_M, envir = globalenv())
  obs_points <- tryCatch(
    load_obs_for_tiling(CRS_LOCAL),
    finally = assign("OBS_MAX_ACCURACY_M", saved_gate, envir = globalenv())
  )
  obs <- st_join(st_transform(obs_points, st_crs(grid)), grid["cell_id"],
                 join = st_within, left = FALSE) |>
    st_drop_geometry()
  rm(obs_points)

  xy <- st_coordinates(suppressWarnings(st_centroid(st_geometry(grid))))
  cells <- grid |>
    st_drop_geometry() |>
    transmute(
      cell_id,
      x = xy[, 1], y = xy[, 2],
      tree = tree_fraction, shrub = shrub_fraction, grass = grass_fraction,
      grass_shrub = grass_fraction + shrub_fraction,
      water = water_fraction,
      built = built_fraction_wc,
      canopy_height = canopy_height_m,
      veg_fraction,
      water_proximity,
      # NA where the connectivity stage scored no corridor; the pipeline reads
      # that as 0 too (connectivity_component in 05_residuals/residuals.R).
      corridor = replace_na(corridor_importance, 0),
      # A spatial anomaly in degrees from the city's mean, not a temperature.
      heat = lst_celsius,
      light = light_pollution,
      noise,
      traffic = traffic_exposure
    ) |>
    mutate(block = paste(floor(x / OPPORTUNITY_BLOCK_M), floor(y / OPPORTUNITY_BLOCK_M), sep = "_"),
           square = paste(floor(x / OPPORTUNITY_CV_SQUARE_M), floor(y / OPPORTUNITY_CV_SQUARE_M), sep = "_"))
  grid_crs <- st_crs(grid)
  rm(grid, xy); invisible(gc())

  # Every record passing the pipeline's gates feeds the rare-species list; the
  # models use the OPPORTUNITY_PERIOD_START window, over which each block's
  # community is assumed stable.
  all_records <- prepare_records(obs, as.Date("1900-01-01"), classify_taxon_group)
  all_records <- all_records[all_records$group %in% OPPORTUNITY_GROUPS, ]
  records <- all_records[all_records$date >= OPPORTUNITY_PERIOD_START, ]
  rm(obs); invisible(gc())
  if (nrow(records) == 0L) stop("no records of ", paste(OPPORTUNITY_GROUPS, collapse = ", "))

  raw_vars <- c(OPPORTUNITY_HABITAT, OPPORTUNITY_PRESSURE)
  blocks <- cells |>
    group_by(block) |>
    summarise(across(all_of(raw_vars), \(v) mean(v, na.rm = TRUE)), n_cells = n(),
              square = first(square), .groups = "drop") |>
    mutate(log_cells = log(n_cells))

  # Block statistics standardise both the blocks and the cell windows, so the
  # coefficients mean the same thing in both.
  scale_mu <- vapply(OPPORTUNITY_COVARIATES, \(v) mean(blocks[[v]], na.rm = TRUE), numeric(1))
  scale_sd <- vapply(OPPORTUNITY_COVARIATES, \(v) {
    s <- stats::sd(blocks[[v]], na.rm = TRUE); if (is.finite(s) && s > 0) s else 1
  }, numeric(1))
  design <- function(df) {
    z <- vapply(OPPORTUNITY_COVARIATES, \(v) {
      u <- (df[[v]] - scale_mu[[v]]) / scale_sd[[v]]; replace(u, !is.finite(u), 0)
    }, numeric(nrow(df)))
    cbind(1, matrix(z, nrow = nrow(df), dimnames = list(NULL, OPPORTUNITY_COVARIATES)))
  }

  vis <- build_site_visits(records, setNames(cells$block, cells$cell_id))
  folds_all <- lapply(seq_len(OPPORTUNITY_CV_REPEATS), function(r) {
    assign_square_folds(blocks$block, blocks$square, OPPORTUNITY_CV_FOLDS, OPPORTUNITY_SEED + r - 1L)
  })
  # How often each square is drawn in each refit: the same draws for every
  # species, so their gaps can be added up.
  squares <- sort(unique(blocks$square))
  set.seed(OPPORTUNITY_SEED)
  square_counts <- replicate(OPPORTUNITY_GAP_REFITS,
                             tabulate(sample(length(squares), replace = TRUE), length(squares)))
  cores <- if (.Platform$OS.type == "windows") 1L else max(1L, OPPORTUNITY_CORES, na.rm = TRUE)

  # ── 1. Species models: cross-validated for the tests, full for the map ────
  fit_group <- function(grp) {
    v <- vis$visits[vis$visits$group == grp, ]
    det <- vis$det[vis$det$group == grp, ]
    qualifying <- det |> distinct(site, taxon_name) |> count(taxon_name) |>
      filter(n >= OPPORTUNITY_MIN_SITES) |> pull(taxon_name)
    is_intro <- binomial(qualifying) %in% intro$taxon_name
    species <- qualifying[!is_intro]
    introduced_q <- data.frame(taxon_name = qualifying[is_intro], group = rep(grp, sum(is_intro)))
    if (length(species) == 0L) return(list(introduced = introduced_q))

    sites <- sort(unique(v$site))
    site_idx_all <- match(v$site, sites)
    X_all <- design(blocks[match(sites, blocks$block), ])
    Z_all <- detection_design(v)
    square_of_site <- match(blocks$square[match(sites, blocks$block)], squares)
    det_by_species <- split(match(det$visit_id, v$visit_id), det$taxon_name)

    # One entry per repeat and fold.
    fold_parts <- lapply(seq_len(OPPORTUNITY_CV_REPEATS * OPPORTUNITY_CV_FOLDS), function(i) {
      fold_of_site <- folds_all[[(i - 1L) %/% OPPORTUNITY_CV_FOLDS + 1L]][sites]
      k <- (i - 1L) %% OPPORTUNITY_CV_FOLDS + 1L
      tr_sites <- which(fold_of_site != k)
      te_sites <- which(fold_of_site == k)
      if (length(te_sites) == 0L || length(tr_sites) == 0L) return(NULL)
      tr_v <- which(site_idx_all %in% tr_sites)
      te_v <- which(site_idx_all %in% te_sites)
      list(te_sites = te_sites, tr_v = tr_v, te_v = te_v,
           tr_site = match(site_idx_all[tr_v], tr_sites),
           te_site = match(site_idx_all[te_v], te_sites),
           X_tr = X_all[tr_sites, , drop = FALSE], X_te = X_all[te_sites, , drop = FALSE],
           Z_tr = Z_all[tr_v, , drop = FALSE], Z_te = Z_all[te_v, , drop = FALSE])
    })

    per_species <- parallel::mclapply(species, function(sp) {
      y_all <- integer(nrow(v)); y_all[unique(det_by_species[[sp]])] <- 1L
      cv <- do.call(rbind, lapply(fold_parts, function(fp) {
        if (is.null(fp)) return(NULL)
        detected_tr <- rowsum(y_all[fp$tr_v], fp$tr_site, reorder = TRUE)[, 1] > 0
        fit <- fit_occupancy(fp$X_tr, fp$Z_tr, fp$tr_site, y_all[fp$tr_v], detected_tr)
        pr <- predict_sites(fit, fp$X_te, fp$Z_te, fp$te_site, y_all[fp$te_v])
        data.frame(block = sites[fp$te_sites], taxon_name = sp, group = grp, pr)
      })) |>
        # Each repeat predicts every block once; the test uses their mean.
        group_by(block, taxon_name, group) |>
        summarise(psi = mean(psi), pstar = mean(pstar), detected = first(detected), .groups = "drop") |>
        as.data.frame()
      detected_all <- rowsum(y_all, site_idx_all, reorder = TRUE)[, 1] > 0
      full <- fit_occupancy(X_all, Z_all, site_idx_all, y_all, detected_all)
      list(cv = cv, beta = full$par[seq_len(full$kb)], converged = full$converged,
           uncertainty = occupancy_uncertainty(full, X_all, Z_all, site_idx_all, y_all, detected_all,
                                               square_of_site, square_counts))
    }, mc.cores = cores)
    # mclapply returns a failed or killed worker's species as an error or NULL.
    failed <- !vapply(per_species, is.list, logical(1))
    if (any(failed)) {
      stop(sprintf("%d of %d %s species could not be fitted, first: %s",
                   sum(failed), length(species), grp, species[which(failed)[1]]))
    }
    list(
      cv = do.call(rbind, lapply(per_species, `[[`, "cv")),
      beta = do.call(rbind, lapply(per_species, `[[`, "beta")),
      uncertainty = lapply(per_species, `[[`, "uncertainty"),
      species = data.frame(taxon_name = species, group = grp,
                           converged = vapply(per_species, `[[`, logical(1), "converged")),
      visits = v |> count(site, name = "n_visits") |> rename(block = site) |> mutate(group = grp),
      introduced = introduced_q
    )
  }

  fitted <- lapply(sort(unique(vis$visits$group)), fit_group)
  excluded <- do.call(rbind, lapply(fitted, `[[`, "introduced"))
  excluded$source <- intro$source[match(binomial(excluded$taxon_name), intro$taxon_name)]
  fits <- Filter(function(f) !is.null(f$beta), fitted)
  if (length(fits) == 0L) stop("no native species recorded at ", OPPORTUNITY_MIN_SITES, " or more blocks")
  site_species <- do.call(rbind, lapply(fits, `[[`, "cv"))
  beta <- do.call(rbind, lapply(fits, `[[`, "beta"))
  colnames(beta) <- c("intercept", OPPORTUNITY_COVARIATES)
  species_tab <- do.call(rbind, lapply(fits, `[[`, "species"))
  block_visits <- do.call(rbind, lapply(fits, `[[`, "visits"))
  rownames(beta) <- species_tab$taxon_name
  uncertainty <- do.call(c, lapply(fits, `[[`, "uncertainty"))

  island_kept <- species_tab$taxon_name[binomial(species_tab$taxon_name) %in% attr(intro, "island_only")]

  # ── 2. Each cell's window ──────────────────────────────────────────────────
  # Window means through a 20 m raster: each raster cell holds the sum of its
  # cells' values and how many are non-missing; a circular focal sum adds both
  # up over the window, and their ratio is the window mean. Raster cells with
  # no grid cell contribute nothing, so the AOI edge is a partial window.
  r0 <- rast(xmin = min(cells$x) - 20, xmax = max(cells$x) + 20,
             ymin = min(cells$y) - 20, ymax = max(cells$y) + 20, resolution = 20)
  ri <- cellFromXY(r0, cbind(cells$x, cells$y))
  kernel <- focalMat(r0, OPPORTUNITY_WINDOW_M, "circle"); kernel[kernel > 0] <- 1
  focal_sum <- function(values) {
    r <- r0; vals <- numeric(ncell(r0))
    agg <- tapply(values, ri, sum)
    vals[as.integer(names(agg))] <- agg
    values(r) <- vals
    focal(r, w = kernel, fun = "sum", na.rm = TRUE, fillvalue = 0)[ri][, 1]
  }
  window_n <- focal_sum(rep(1, nrow(cells)))
  window_vars <- c(raw_vars, "shrub", "grass")
  W <- as.data.frame(lapply(setNames(window_vars, window_vars), function(v) {
    x <- cells[[v]]
    focal_sum(replace_na(x, 0)) / pmax(focal_sum(as.numeric(!is.na(x))), 1)
  }))
  # Block size in the block's units: the window's cell count scaled to a
  # block's area, so an interior window reads as a full block.
  W$log_cells <- log(pmax(window_n, 1) * OPPORTUNITY_BLOCK_M^2 / (pi * OPPORTUNITY_WINDOW_M^2))
  W$land_use <- land_use_class(W$tree, W$shrub, W$grass, W$water, W$built)

  # ── 3. Greener places like this one ────────────────────────────────────────
  # Matched on the models' standardised scale, so one unit is one block
  # standard deviation in every covariate.
  X_now <- design(W)
  n_cells <- nrow(cells)
  green <- rowMeans(X_now[, OPPORTUNITY_HABITAT_LEVER, drop = FALSE])
  green_q <- tapply(green, W$land_use, quantile, OPPORTUNITY_HABITAT_Q, names = FALSE)
  green_cut <- unname(green_q[W$land_use])
  below <- !is.na(green_cut) & green < green_cut
  match_idx <- matrix(NA_integer_, n_cells, OPPORTUNITY_MATCH_K)
  match_dist <- rep(NA_real_, n_cells)
  for (lu in names(green_q)) {
    q <- which(W$land_use == lu & below)
    donors <- which(W$land_use == lu & !below)
    if (length(q) == 0L || length(donors) < OPPORTUNITY_MATCH_K) next
    nn <- FNN::get.knnx(X_now[donors, OPPORTUNITY_MATCH_VARS, drop = FALSE],
                        X_now[q, OPPORTUNITY_MATCH_VARS, drop = FALSE],
                        k = OPPORTUNITY_MATCH_K)
    match_idx[q, ] <- donors[nn$nn.index]
    match_dist[q] <- rowMeans(nn$nn.dist)
  }
  matched <- !is.na(match_idx[, 1])
  # Below the greener quarter but with too few greener windows of its land use
  # to compare with: the gap is unknown, not zero.
  no_match <- below & !matched
  greener_quarter <- list(
    measures = OPPORTUNITY_HABITAT_LEVER, quantile = OPPORTUNITY_HABITAT_Q,
    thresholds = as.list(green_q), matchK = OPPORTUNITY_MATCH_K,
    matchedOn = OPPORTUNITY_MATCH_VARS,
    cellsCompared = sum(matched), cellsAlreadyGreener = sum(!below),
    cellsWithoutMatch = sum(no_match),
    matchDistanceMedian = if (any(matched)) median(match_dist, na.rm = TRUE) else NA_real_,
    matchDistanceP95 = if (any(matched)) unname(quantile(match_dist, 0.95, na.rm = TRUE)) else NA_real_
  )
  sp_group <- species_tab$group[match(rownames(beta), species_tab$taxon_name)]
  expected_g <- matrix(0, n_cells, length(OPPORTUNITY_GROUPS), dimnames = list(NULL, OPPORTUNITY_GROUPS))
  gap_g <- expected_g
  mean_gain <- setNames(numeric(nrow(beta)), rownames(beta))

  # Running top 3 species by gain per cell, overall and per group, without a
  # cells x species matrix.
  top_new <- function() list(v = matrix(-Inf, n_cells, 3), i = matrix(NA_integer_, n_cells, 3))
  top_push <- function(top, d, s) {
    v <- top$v; i <- top$i
    g1 <- d > v[, 1]; g2 <- !g1 & d > v[, 2]; g3 <- !g1 & !g2 & d > v[, 3]
    s12 <- g1 | g2
    v[s12, 3] <- v[s12, 2]; i[s12, 3] <- i[s12, 2]
    v[g1, 2] <- v[g1, 1];   i[g1, 2] <- i[g1, 1]
    v[g1, 1] <- d[g1];      i[g1, 1] <- s
    v[g2, 2] <- d[g2];      i[g2, 2] <- s
    v[g3, 3] <- d[g3];      i[g3, 3] <- s
    list(v = v, i = i)
  }
  # Only species gaining at least 0.01 in occupancy probability are named.
  top_names <- function(top) {
    out <- character(n_cells)
    for (k in 1:3) {
      ok <- !is.na(top$i[, k]) & top$v[, k] >= 0.01
      nm <- rownames(beta)[top$i[ok, k]]
      out[ok] <- ifelse(nzchar(out[ok]), paste0(out[ok], "; ", nm), nm)
    }
    out
  }
  top_all <- top_new()
  top_g <- setNames(lapply(OPPORTUNITY_GROUPS, function(g) top_new()), OPPORTUNITY_GROUPS)

  for (s in seq_len(nrow(beta))) {
    g <- sp_group[s]
    p_now <- plogis(drop(X_now %*% beta[s, ]))
    d <- numeric(n_cells)
    d[matched] <- rowMeans(matrix(p_now[match_idx[matched, ]], ncol = OPPORTUNITY_MATCH_K)) -
      p_now[matched]
    expected_g[, g] <- expected_g[, g] + p_now
    gap_g[, g] <- gap_g[, g] + d
    mean_gain[s] <- mean(d)
    top_all <- top_push(top_all, d, s)
    top_g[[g]] <- top_push(top_g[[g]], d, s)
  }

  # ── Ranges ─────────────────────────────────────────────────────────────────
  # Only where there is a comparison: a cell already in the greener quarter has
  # a gap of zero by definition, not a certain one, so it gets no range. All or
  # nothing: leaving out a species whose fit has no curvature would make every
  # range look narrower than it is.
  gap_z <- qnorm((1 + OPPORTUNITY_GAP_RANGE_LEVEL) / 2)
  gap_total <- rowSums(gap_g)
  gap_sd <- rep(NA_real_, n_cells)
  gap_mean <- function(g) list(mean = NA_real_, low = NA_real_, high = NA_real_)
  range_check <- NULL
  no_range <- species_tab$taxon_name[vapply(uncertainty, is.null, logical(1))]
  if (length(no_range) > 0L) {
    warning(sprintf("Opportunity gap ranges withheld for %s: no usable curvature for %s",
                    CITY_ID, paste(no_range, collapse = ", ")), call. = FALSE)
  } else if (any(matched)) {
    gap_sd[matched] <- sqrt(gap_variance(beta, lapply(uncertainty, `[[`, "shifts"), X_now,
                                         which(matched), match_idx[matched, , drop = FALSE], cores))
    set.seed(OPPORTUNITY_SEED)
    probe <- which(matched)
    probe <- probe[sample.int(length(probe), min(length(probe), OPPORTUNITY_GAP_REFIT_CELLS))]
    refits <- gap_draws(lapply(uncertainty, `[[`, "draws"), sp_group, X_now,
                        probe, match_idx[probe, , drop = FALSE], cores)
    # A citywide mean's range comes from the refits' own means: neighbouring
    # cells' gaps move together, so averaging the cells' ranges would be wrong.
    gap_mean <- function(g) {
      g <- intersect(g, rownames(refits$by_group))
      if (length(g) == 0L) return(list(mean = NA_real_, low = NA_real_, high = NA_real_))
      m <- mean(rowSums(gap_g[matched, g, drop = FALSE]))
      half <- gap_z * sd(colSums(refits$by_group[g, , drop = FALSE]))
      list(mean = m, low = m - half, high = m + half)
    }
    # First order can be too narrow for a cell too, most where records are few
    # (Yokohama), so the cells' ranges are widened until they hold their share of
    # the refits. Never narrowed.
    refit_sd <- apply(refits$total, 1, sd)
    away <- abs(refits$total - gap_total[probe]) / gap_sd[probe]
    widened <- max(1, unname(quantile(away, OPPORTUNITY_GAP_RANGE_LEVEL, na.rm = TRUE)) / gap_z)
    range_check <- list(
      cells = length(probe), refits = OPPORTUNITY_GAP_REFITS,
      widthRatio = median(gap_sd[probe] / refit_sd),
      refitsInside = mean(away <= gap_z, na.rm = TRUE),
      widened = widened
    )
    gap_sd <- gap_sd * widened
  }
  gap_low <- gap_total - gap_z * gap_sd
  gap_high <- gap_total + gap_z * gap_sd

  cells_out <- data.frame(
    cell_id = cells$cell_id,
    land_use_window = W$land_use,
    expected_species = round(rowSums(expected_g), 4),
    opportunity_gap = round(replace(gap_total, no_match, NA), 4),
    top_species = top_names(top_all)
  )
  # Every configured group gets its columns, zero where it has no species, so
  # the file's shape does not depend on the city.
  for (g in OPPORTUNITY_GROUPS) {
    cells_out[[paste0("expected_", g)]] <- round(expected_g[, g], 4)
    cells_out[[paste0("gap_", g)]] <- round(replace(gap_g[, g], no_match, NA), 4)
    cells_out[[paste0("top_", g)]] <- top_names(top_g[[g]])
  }
  rm(top_all, top_g, X_now, match_idx); invisible(gc())

  # ── Rare species recorded nearby ───────────────────────────────────────────
  # Every recorded native species the models do not count — too rarely recorded
  # to learn where it lives — listed per cell where recorded within the window,
  # rarest (fewest cells citywide) first.
  rare <- all_records |>
    filter(!binomial(taxon_name) %in% intro$taxon_name, !taxon_name %in% rownames(beta)) |>
    distinct(cell_id, taxon_name)
  sp_rank <- rare |> count(taxon_name, name = "n_cells") |> arrange(n_cells, taxon_name)
  rare_records <- sum(all_records$taxon_name %in% sp_rank$taxon_name)
  rare_n <- integer(n_cells)
  rare_names <- character(n_cells)
  if (nrow(rare) > 0L) {
    rare$sp <- match(rare$taxon_name, sp_rank$taxon_name)
    rec_cells <- unique(rare$cell_id)
    pts <- st_as_sf(data.frame(x = cells$x, y = cells$y), coords = c("x", "y"), crs = grid_crs)
    nb <- st_is_within_distance(pts[match(rec_cells, cells$cell_id), ], pts, dist = OPPORTUNITY_WINDOW_M)
    pairs <- data.frame(cell_id = rep(rec_cells, lengths(nb)), hex = unlist(nb))
    hex_sp <- inner_join(pairs, rare[, c("cell_id", "sp")], by = "cell_id",
                         relationship = "many-to-many") |>
      distinct(hex, sp) |>
      arrange(hex, sp)
    rare_n <- tabulate(hex_sp$hex, nbins = n_cells)
    first <- hex_sp[stats::ave(hex_sp$sp, hex_sp$hex, FUN = seq_along) <= OPPORTUNITY_RARE_LISTED, ]
    listed <- tapply(sp_rank$taxon_name[first$sp], first$hex, paste, collapse = "; ")
    rare_names[as.integer(names(listed))] <- listed
    rm(pairs, hex_sp, first, listed, nb, pts)
  }
  cells_out$rare_species_n <- rare_n
  cells_out$rare_species <- rare_names
  cells_out$opportunity_gap_low <- round(gap_low, 4)
  cells_out$opportunity_gap_high <- round(gap_high, 4)

  # ── 4. Validation ──────────────────────────────────────────────────────────
  auc <- function(score, y) {
    n1 <- sum(y); n0 <- length(y) - n1
    if (n1 == 0 || n0 == 0) return(NA_real_)
    (sum(rank(score)[y == 1]) - n1 * (n1 + 1) / 2) / (n1 * n0)
  }
  well <- site_species[site_species$pstar >= OPPORTUNITY_WELL_RECORDED_P, ]
  well_by_sp <- Filter(function(d) nrow(d) >= 15 && sum(d$detected) >= 3 && sum(!d$detected) >= 3,
                       split(well, well$taxon_name))
  sp_auc <- vapply(well_by_sp, function(d) auc(d$psi, d$detected), numeric(1))
  set.seed(OPPORTUNITY_SEED)
  null_median <- replicate(OPPORTUNITY_N_PERM, median(vapply(
    well_by_sp, function(d) auc(sample(d$psi), d$detected), numeric(1)
  )))
  signal <- list(
    speciesTested = length(sp_auc),
    medianAuc = if (length(sp_auc)) median(sp_auc) else NA_real_,
    nullQ975 = if (length(sp_auc)) unname(quantile(null_median, 0.975)) else NA_real_
  )
  signal$pass <- isTRUE(signal$medianAuc > signal$nullQ975)
  # Per group, against a per-group permutation null.
  auc_group <- species_tab$group[match(names(sp_auc), species_tab$taxon_name)]
  signal$byGroup <- list()
  if (length(sp_auc) > 0L) {
  set.seed(OPPORTUNITY_SEED)
  null_by_group <- replicate(OPPORTUNITY_N_PERM, tapply(vapply(
    well_by_sp, function(d) auc(sample(d$psi), d$detected), numeric(1)
  ), auc_group, median))
  null_by_group <- matrix(null_by_group, nrow = length(unique(auc_group)),
                          dimnames = list(sort(unique(auc_group)), NULL))
  signal$byGroup <- lapply(setNames(rownames(null_by_group), rownames(null_by_group)), function(g) {
    a <- sp_auc[auc_group == g]
    list(speciesTested = length(a), medianAuc = median(a),
         nullQ975 = unname(quantile(null_by_group[g, ], 0.975)),
         pass = median(a) > quantile(null_by_group[g, ], 0.975))
  })
  }

  block_scores <- site_species |>
    group_by(group, block) |>
    summarise(expected = sum(psi), recorded = sum(detected), median_pstar = median(pstar), .groups = "drop") |>
    left_join(block_visits, by = c("group", "block"))
  records_by_group <- lapply(split(block_scores, block_scores$group), function(d) {
    d <- d[d$median_pstar >= OPPORTUNITY_WELL_RECORDED_P, ]
    d$square <- blocks$square[match(d$block, blocks$block)]
    out <- list(blocks = nrow(d), squares = length(unique(d$square)),
                rho = NA_real_, rhoLow = NA_real_, rhoHigh = NA_real_,
                tested = nrow(d) >= OPPORTUNITY_MIN_TEST_BLOCKS)
    if (out$tested) {
      out$rho <- partial_rho(d$expected, d$recorded, d$n_visits)
      range <- partial_rho_range(d$expected, d$recorded, d$n_visits, d$square,
                                 OPPORTUNITY_RANGE_LEVEL, OPPORTUNITY_RANGE_DRAWS, OPPORTUNITY_SEED)
      out$rhoLow <- range[1]; out$rhoHigh <- range[2]
    }
    out$label <- records_label(out$tested, out$rho, out$rhoLow, out$rhoHigh, OPPORTUNITY_PASS_RHO)
    out$pass <- identical(out$label, "checked")
    out
  })
  tested <- Filter(function(r) r$tested, records_by_group)
  records_pass <- length(tested) > 0 && all(vapply(tested, `[[`, logical(1), "pass"))

  woodland_in <- intersect(OPPORTUNITY_WOODLAND, rownames(beta))
  built_in <- intersect(OPPORTUNITY_BUILT_UP, rownames(beta))
  direction <- rbind(
    data.frame(taxon_name = woodland_in, expect = rep("gains in greener places like it", length(woodland_in)),
               value = unname(mean_gain[woodland_in])),
    data.frame(taxon_name = built_in, expect = rep("positive built-cover coefficient", length(built_in)),
               value = unname(beta[built_in, "built"]))
  )
  direction$right <- direction$value > 0
  direction_pass <- nrow(direction) > 0 && sum(direction$right) > nrow(direction) / 2

  # The labels are what the map uses; pass is kept as a summary only: every
  # tested group checked, and both citywide diagnostics passed.
  # gapShare: the group's part of all change, gains and losses alike (absolute
  # per-cell group gaps), so it stays within 0-1 when groups pull in opposite
  # directions — a share of the net gap does not (Amsterdam's checked share
  # was -138%: the birds gain, the untested plants lose more).
  change_total <- sum(abs(gap_g))
  labels <- setNames(lapply(OPPORTUNITY_GROUPS, function(g) {
    r <- records_by_group[[g]]
    list(label = if (is.null(r)) "insufficient" else r$label,
         species = sum(species_tab$group == g),
         records = sum(records$group == g),
         wellRecordedBlocks = if (is.null(r)) 0L else r$blocks,
         squares = if (is.null(r)) 0L else r$squares,
         rho = if (is.null(r)) NA_real_ else r$rho,
         rhoLow = if (is.null(r)) NA_real_ else r$rhoLow,
         rhoHigh = if (is.null(r)) NA_real_ else r$rhoHigh,
         gapShare = if (change_total > 0) sum(abs(gap_g[, g])) / change_total else NA_real_,
         gapMean = gap_mean(g))
  }), OPPORTUNITY_GROUPS)

  validation <- list(
    pass = signal$pass && records_pass && direction_pass,
    labels = labels,
    signal = signal,
    gapRange = range_check,
    records = list(pass = records_pass, byGroup = records_by_group),
    direction = list(pass = direction_pass, checks = direction)
  )

  record <- list(
    cityId = CITY_ID,
    generatedAt = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
    method = "docs/methodology.md §15",
    settings = list(
      blockM = OPPORTUNITY_BLOCK_M, windowM = OPPORTUNITY_WINDOW_M,
      maxAccuracyM = OPPORTUNITY_MAX_ACCURACY_M, periodStart = format(OPPORTUNITY_PERIOD_START),
      minSites = OPPORTUNITY_MIN_SITES, cvFolds = OPPORTUNITY_CV_FOLDS, seed = OPPORTUNITY_SEED,
      cvRepeats = OPPORTUNITY_CV_REPEATS, cvSquareM = OPPORTUNITY_CV_SQUARE_M,
      passRho = OPPORTUNITY_PASS_RHO, rangeLevel = OPPORTUNITY_RANGE_LEVEL,
      gapRangeLevel = OPPORTUNITY_GAP_RANGE_LEVEL, gapRefits = OPPORTUNITY_GAP_REFITS,
      groups = OPPORTUNITY_GROUPS, habitatLever = OPPORTUNITY_HABITAT_LEVER,
      habitatQuantile = OPPORTUNITY_HABITAT_Q, matchK = OPPORTUNITY_MATCH_K,
      matchVars = OPPORTUNITY_MATCH_VARS, covariates = OPPORTUNITY_COVARIATES
    ),
    data = list(
      periodEnd = format(max(records$date)),
      records = as.list(table(records$group)),
      blocks = nrow(blocks),
      cells = n_cells
    ),
    species = list(
      counted = nrow(species_tab),
      byGroup = as.list(table(species_tab$group)),
      notConverged = species_tab$taxon_name[!species_tab$converged],
      introducedLeftOut = excluded,
      keptNativeIslandOnly = island_kept
    ),
    rare = list(
      species = nrow(sp_rank),
      records = rare_records,
      cellsWithAny = sum(rare_n > 0L),
      listedPerCell = OPPORTUNITY_RARE_LISTED
    ),
    greenerQuarter = greener_quarter,
    standardisation = list(mean = as.list(scale_mu), sd = as.list(scale_sd)),
    coefficients = lapply(split(beta, seq_len(nrow(beta))), function(b) as.list(setNames(b, colnames(beta)))) |>
      setNames(rownames(beta)),
    summary = list(
      expectedMedian = median(cells_out$expected_species),
      gapMedian = median(cells_out$opportunity_gap, na.rm = TRUE),
      gapP90 = unname(quantile(cells_out$opportunity_gap, 0.9, na.rm = TRUE)),
      gapNegativeShare = mean(cells_out$opportunity_gap < 0, na.rm = TRUE),
      checkedGapShare = sum(vapply(labels, function(l) if (l$label == "checked") l$gapShare else 0, numeric(1)), na.rm = TRUE),
      # Over the cells compared with greener places, like each label's gapMean.
      gapMean = gap_mean(OPPORTUNITY_GROUPS),
      # Cells whose whole range is a gain, or a loss.
      gapClearShare = mean((gap_low > 0 | gap_high < 0)[matched])
    ),
    validation = validation,
    runtimeMin = round(as.numeric(Sys.time() - t_start, units = "mins"), 2)
  )
  list(cells = cells_out, record = record)
}

# Stale outputs never survive a run.
unlink(c(PROC_OPPORTUNITY, PROC_OPPORTUNITY_MODEL))
opportunity_result <- tryCatch(opportunity_run(), error = function(e) {
  warning(sprintf("Opportunity gap skipped for %s: %s", CITY_ID, conditionMessage(e)), call. = FALSE)
  NULL
})

if (!is.null(opportunity_result)) {
  dir.create(dirname(PROC_OPPORTUNITY), recursive = TRUE, showWarnings = FALSE)
  if (requireNamespace("data.table", quietly = TRUE)) {
    data.table::fwrite(opportunity_result$cells, PROC_OPPORTUNITY)
  } else {
    utils::write.csv(opportunity_result$cells, PROC_OPPORTUNITY, row.names = FALSE)
  }
  jsonlite::write_json(opportunity_result$record, PROC_OPPORTUNITY_MODEL,
                       auto_unbox = TRUE, pretty = TRUE, digits = NA, null = "null", na = "null")
  rec <- opportunity_result$record
  cat(sprintf(
    "Opportunity gap (%s): %d native species counted (%s), %d introduced left out; expected median %.1f, gap median %.2f, p90 %.2f\n",
    CITY_ID, rec$species$counted,
    paste(sprintf("%s %d", names(rec$species$byGroup), unlist(rec$species$byGroup)), collapse = ", "),
    nrow(rec$species$introducedLeftOut),
    rec$summary$expectedMedian, rec$summary$gapMedian, rec$summary$gapP90
  ))
  v <- rec$validation
  cat("  labels: ", paste(vapply(names(v$labels), function(g) {
    l <- v$labels[[g]]
    sprintf("%s %s (%d species%s)", g, l$label, l$species,
            if (is.finite(l$rho)) sprintf(", rho %.2f [%.2f, %.2f]", l$rho, l$rhoLow, l$rhoHigh) else "")
  }, character(1)), collapse = "; "), "\n", sep = "")
  cat(sprintf(
    "  checked share of the change %.0f%%; signal AUC %.3f vs %.3f (%s); direction %d of %d (%s); rare species listed: %d (%d records)\n",
    100 * rec$summary$checkedGapShare,
    v$signal$medianAuc, v$signal$nullQ975, if (v$signal$pass) "pass" else "fail",
    sum(v$direction$checks$right), nrow(v$direction$checks), if (v$direction$pass) "pass" else "fail",
    rec$rare$species, rec$rare$records
  ))
  gm <- rec$summary$gapMean
  cat(sprintf("  mean gap where compared %.2f [%.2f, %.2f]; clear gain or loss in %.0f%% of those cells\n",
              gm$mean, gm$low, gm$high, 100 * rec$summary$gapClearShare))
  if (!is.null(v$gapRange)) {
    cat(sprintf("  cells' ranges against %d refits: width ratio %.2f, %.0f%% of refits inside, widened x%.2f to hold %.0f%%\n",
                v$gapRange$refits, v$gapRange$widthRatio, 100 * v$gapRange$refitsInside,
                v$gapRange$widened, 100 * rec$settings$gapRangeLevel))
  }
  gq <- rec$greenerQuarter
  cat(sprintf(
    "  greener places: %d cells compared (median match distance %.2f sd, p95 %.2f), %d already in the greener quarter, %d without a match; gap below zero in %.0f%%\n",
    gq$cellsCompared, gq$matchDistanceMedian, gq$matchDistanceP95, gq$cellsAlreadyGreener,
    gq$cellsWithoutMatch, 100 * rec$summary$gapNegativeShare
  ))
  cat(sprintf("Written: %s, %s (%.1f min)\n", basename(PROC_OPPORTUNITY),
              basename(PROC_OPPORTUNITY_MODEL), rec$runtimeMin))
  rm(rec, v, gq)
}
rm(opportunity_result); invisible(gc())
