# NatureGap — single-season occupancy model, shared by the opportunity gap stage
# (05_opportunity/opportunity_gap.R) and the sensitivity prototypes that
# validated it (sensitivity/prototype_occupancy_gap.R,
# sensitivity/prototype_opportunity_gap.R). Functions and constants only:
# sourcing this runs nothing.
#
# Per species, per site s and visit v:
#
#   occupied_s ~ Bernoulli(psi_s),  logit psi_s = X_s · beta  (site covariates)
#   recorded_sv | occupied ~ Bernoulli(p_v),
#                logit p_v = Z_v · alpha  (log list length + season)
#
# A visit is one observer on one date at one site; its list is the species of
# one taxon group recorded on it. List length as the detection covariate is the
# standard treatment of opportunistic records that are not complete lists
# (van Strien et al. 2013, J. Appl. Ecol. 50:1450; MacKenzie et al. 2002).

# Seen overhead, these say nothing about the site below: swifts, swallows and
# martins, gulls, cormorant, grey heron.
AERIAL_BIRDS <- "^(Apus|Tachymarptis|Hirundo|Cecropis|Delichon|Ptyonoprogne|Riparia|Larus|Chroicocephalus|Ichthyaetus)( |$)|^(Phalacrocorax carbo|Ardea cinerea)$"

# Observations joined to cells (cell_id, taxon_name, iconic_taxon_name,
# observed_on, observer_id) -> the records the model reads. `classify` is the
# pipeline's classify_taxon_group(); records it leaves unclassified (molluscs,
# algae, ...) are kept as "other".
prepare_records <- function(obs, period_start, classify) {
  obs |>
    dplyr::transmute(
      cell_id, taxon_name,
      group = dplyr::coalesce(classify(iconic_taxon_name), "other"),
      date = as.Date(observed_on),
      observer_id = dplyr::if_else(is.na(observer_id) | !nzchar(observer_id), NA_character_, observer_id),
      # A record with no observer cannot be grouped into anyone's list, so it is
      # a visit of its own.
      observer_key = dplyr::coalesce(observer_id, paste0("record-", dplyr::row_number()))
    ) |>
    # Species only: a genus-level name would overlap the species under it.
    dplyr::filter(!is.na(taxon_name), grepl(" ", taxon_name), !is.na(date), date >= period_start) |>
    dplyr::filter(!(group == "bird" & grepl(AERIAL_BIRDS, taxon_name)))
}

# Visits and detections, with `site_lookup` a named vector cell_id -> site.
build_site_visits <- function(records, site_lookup) {
  r <- records |>
    dplyr::mutate(site = unname(site_lookup[cell_id])) |>
    dplyr::filter(!is.na(site)) |>
    dplyr::distinct(group, site, observer_key, date, taxon_name)
  visits <- r |>
    dplyr::group_by(group, site, observer_key, date) |>
    dplyr::summarise(list_length = dplyr::n(), .groups = "drop") |>
    dplyr::mutate(visit_id = dplyr::row_number(),
                  doy = as.integer(format(date, "%j")))
  det <- r |>
    dplyr::inner_join(visits |> dplyr::select(group, site, observer_key, date, visit_id),
                      by = c("group", "site", "observer_key", "date")) |>
    dplyr::select(group, site, taxon_name, visit_id)
  list(visits = visits, det = det)
}

softplus <- function(z) pmax(z, 0) + log1p(exp(-abs(z)))
logsumexp2 <- function(a, b) { m <- pmax(a, b); m + log1p(exp(-abs(a - b))) }

# Negative penalised log-likelihood and its gradient. With w_s the posterior
# probability that site s is occupied (1 where the species was recorded), the
# gradients reduce to X'(w - psi) for occupancy and Z'(y - p w) for detection.
# `weight` counts each site that many times (NULL: once).
occ_fn <- function(par, X, Z, site, y, detected, prior_sd, weight = NULL) {
  kb <- ncol(X)
  eta <- drop(X %*% par[seq_len(kb)])
  zeta <- drop(Z %*% par[-seq_len(kb)])
  log_q <- -softplus(zeta)                       # log(1 - p)
  ll_visit <- ifelse(y == 1, -softplus(-zeta), log_q)
  S <- rowsum(ll_visit, site, reorder = TRUE)[, 1]
  log_psi <- -softplus(-eta)
  log_1m_psi <- -softplus(eta)
  ll_absent <- logsumexp2(log_psi + S, log_1m_psi)
  ll <- ifelse(detected, log_psi + S, ll_absent)
  w <- ifelse(detected, 1, exp(log_psi + S - ll_absent))
  psi <- exp(log_psi)
  p <- exp(-softplus(-zeta))
  if (is.null(weight)) {
    g <- c(crossprod(X, w - psi), crossprod(Z, y - p * w[site]))
  } else {
    ll <- ll * weight
    g <- c(crossprod(X, weight * (w - psi)), crossprod(Z, weight[site] * (y - p * w[site])))
  }
  list(value = -sum(ll) + sum(par^2 / (2 * prior_sd^2)),
       gradient = -g + par / prior_sd^2)
}

# Weakly informative normal penalties on the logit scale (covariates are
# standardised). They only keep sparse species from running to a boundary.
fit_occupancy <- function(X, Z, site, y, detected,
                          prior_sd_intercept = 5, prior_sd_slope = 2.5) {
  prior_sd <- c(prior_sd_intercept, rep(prior_sd_slope, ncol(X) - 1L),
                prior_sd_intercept, rep(prior_sd_slope, ncol(Z) - 1L))
  start <- c(qlogis(min(0.95, max(0.05, mean(detected)))), rep(0, ncol(X) - 1L),
             qlogis(min(0.5, max(1e-3, mean(y)))), rep(0, ncol(Z) - 1L))
  # Value and gradient come from one pass; reuse it when optim asks for both
  # at the same parameters.
  last_par <- NULL
  last <- NULL
  at <- function(par) {
    if (!identical(par, last_par)) {
      last <<- occ_fn(par, X, Z, site, y, detected, prior_sd)
      last_par <<- par
    }
    last
  }
  o <- optim(start, function(p) at(p)$value, function(p) at(p)$gradient,
             method = "BFGS", control = list(maxit = 500))
  list(par = o$par, converged = o$convergence == 0L, kb = ncol(X))
}

# Expected occupancy, posterior occupancy, and P(recorded at least once | present)
# at held-out sites, from a fit that did not see them.
predict_sites <- function(fit, X, Z, site, y) {
  kb <- fit$kb
  eta <- drop(X %*% fit$par[seq_len(kb)])
  zeta <- drop(Z %*% fit$par[-seq_len(kb)])
  log_q <- -softplus(zeta)
  A <- rowsum(log_q, site, reorder = TRUE)[, 1]
  detected <- rowsum(y, site, reorder = TRUE)[, 1] > 0
  log_psi <- -softplus(-eta)
  post <- ifelse(detected, 1, exp(log_psi + A - logsumexp2(log_psi + A, -softplus(eta))))
  data.frame(psi = exp(log_psi), post = post, detected = detected, pstar = 1 - exp(A))
}

detection_design <- function(v) {
  cbind(1, log(v$list_length), sin(2 * pi * v$doy / 365.25), cos(2 * pi * v$doy / 365.25))
}

assign_folds <- function(sites, k, seed) {
  set.seed(seed)
  setNames(sample(rep(seq_len(k), length.out = length(sites))), sites)
}

# Folds of whole squares: every block of a square is held out together.
assign_square_folds <- function(blocks, squares, k, seed) {
  fold_of_square <- assign_folds(sort(unique(squares)), k, seed)
  setNames(unname(fold_of_square[squares]), blocks)
}

# Spearman correlation of expected and recorded species once the number of
# visits is accounted for. NA where either side does not vary.
partial_rho <- function(expected, recorded, n_visits) {
  z <- rank(log(n_visits))
  a <- resid(lm(rank(expected) ~ z))
  b <- resid(lm(rank(recorded) ~ z))
  if (sd(a) < 1e-8 || sd(b) < 1e-8) return(NA_real_)
  cor(a, b)
}

# Its range when whole squares are resampled with replacement.
partial_rho_range <- function(expected, recorded, n_visits, squares, level, draws, seed) {
  set.seed(seed)
  members <- split(seq_along(squares), squares)
  rho <- replicate(draws, {
    i <- unlist(members[sample(length(members), replace = TRUE)], use.names = FALSE)
    partial_rho(expected[i], recorded[i], n_visits[i])
  })
  if (mean(is.finite(rho)) < 0.9) return(c(NA_real_, NA_real_))
  unname(quantile(rho, c((1 - level) / 2, (1 + level) / 2), na.rm = TRUE))
}

# The label a group's records test earns:
#   insufficient  too few well-recorded blocks to test
#   checked       rho reaches pass_rho and its whole range is above zero
#   mismatch      its whole range is below pass_rho
#   unclear       tested, but neither can be said
records_label <- function(tested, rho, low, high, pass_rho) {
  if (!isTRUE(tested)) return("insufficient")
  if (isTRUE(rho >= pass_rho && low > 0)) return("checked")
  if (isTRUE(high < pass_rho)) return("mismatch")
  "unclear"
}

# How sure a fitted species' occupancy coefficients are, two ways:
#   shifts  how far each square of the city moves them, one row per coefficient
#           and one column per square: a first-order version of refitting with
#           the square given more or less weight (the parts of a cluster-robust
#           variance). Kept apart so species recorded in the same squares keep
#           moving together when their gaps are added up. Cheap enough for
#           every cell, and as wide as refitting there.
#   draws   the coefficients refitted on squares resampled with replacement, one
#           column per column of `counts` (squares x draws: how often each was
#           drawn). For citywide means, where first order is too narrow
#           (methodology §15.4). Each refit starts from the first-order answer.
# `square` is each site's square, a row of `counts`. NULL where the fit has no
# usable curvature.
occupancy_uncertainty <- function(fit, X, Z, site, y, detected, square, counts,
                                  prior_sd_intercept = 5, prior_sd_slope = 2.5) {
  kb <- fit$kb
  n_squares <- nrow(counts)
  prior_sd <- c(prior_sd_intercept, rep(prior_sd_slope, kb - 1L),
                prior_sd_intercept, rep(prior_sd_slope, ncol(Z) - 1L))
  value <- function(p) occ_fn(p, X, Z, site, y, detected, prior_sd)$value
  gradient <- function(p) occ_fn(p, X, Z, site, y, detected, prior_sd)$gradient
  # fit_occupancy() can stop just short of the optimum along a flat direction
  # (Amsterdam's coots and honeybees) or on a saddle beside it (Gent's
  # blackcaps), where the curvature is not usable. So the fit is finished here
  # first, stepping off a saddle along its downhill direction. The caller's fit
  # is left as it is.
  R <- tryCatch({
    finish <- function(par) optim(par, value, gradient, method = "BFGS",
                                  control = list(maxit = 2000, reltol = 1e-12))$par
    fit$par <- finish(fit$par)
    for (attempt in 1:5) {
      H <- optimHess(fit$par, value, gradient)
      curvature <- eigen((H + t(H)) / 2, symmetric = TRUE)
      if (min(curvature$values) > 1e-6) break
      downhill <- curvature$vectors[, which.min(curvature$values)] / 2
      sides <- list(fit$par + downhill, fit$par - downhill)
      fit$par <- finish(sides[[which.min(vapply(sides, value, numeric(1)))]])
    }
    if (min(curvature$values) <= 1e-6) stop("no optimum with usable curvature")
    chol((H + t(H)) / 2)
  }, error = function(e) NULL)
  if (is.null(R)) return(NULL)

  # Each site's part of the gradient, as in occ_fn(), summed by square.
  eta <- drop(X %*% fit$par[seq_len(kb)])
  zeta <- drop(Z %*% fit$par[-seq_len(kb)])
  S <- rowsum(ifelse(y == 1, -softplus(-zeta), -softplus(zeta)), site, reorder = TRUE)[, 1]
  log_psi <- -softplus(-eta)
  w <- ifelse(detected, 1, exp(log_psi + S - logsumexp2(log_psi + S, -softplus(eta))))
  scores <- cbind(X * (w - exp(log_psi)),
                  rowsum(Z * (y - exp(-softplus(-zeta)) * w[site]), site, reorder = TRUE))
  by_square <- matrix(0, n_squares, ncol(scores))
  summed <- rowsum(scores, square, reorder = TRUE)
  by_square[as.integer(rownames(summed)), ] <- summed
  by_square <- sweep(by_square, 2, colMeans(by_square))
  # In units of the fit's own curvature (par = fit + R^-1 u) every direction is
  # equally steep, so a refit needs few steps.
  u_square <- backsolve(R, t(by_square), transpose = TRUE)
  shifts <- backsolve(R, u_square)[seq_len(kb), , drop = FALSE]

  draws <- vapply(seq_len(ncol(counts)), function(r) {
    # Sites in squares not drawn weigh nothing, so they are left out.
    keep <- counts[square, r] > 0
    v <- keep[site]
    X_r <- X[keep, , drop = FALSE]
    Z_r <- Z[v, , drop = FALSE]
    site_r <- cumsum(keep)[site[v]]
    y_r <- y[v]
    detected_r <- detected[keep]
    weight <- counts[square[keep], r]
    last_u <- NULL
    last <- NULL
    at <- function(u) {
      if (!identical(u, last_u)) {
        last <<- occ_fn(fit$par + backsolve(R, u), X_r, Z_r, site_r, y_r, detected_r, prior_sd, weight)
        last_u <<- u
      }
      last
    }
    zero <- numeric(length(fit$par))
    start <- drop(u_square %*% (counts[, r] - 1))
    if (!isTRUE(at(start)$value < at(zero)$value)) start <- zero
    o <- optim(start, function(u) at(u)$value,
               function(u) backsolve(R, at(u)$gradient, transpose = TRUE),
               method = "BFGS", control = list(maxit = 500))
    (fit$par + backsolve(R, o$par))[seq_len(kb)]
  }, numeric(kb))
  list(shifts = shifts * sqrt(n_squares / (n_squares - 1)), draws = draws)
}

# The variance of each cell's gap, from every species' square shifts: a cell's
# gap is the mean over its donors minus its own expected species, so its shift
# per square is that difference in slopes times the coefficients' shifts, summed
# over species before squaring. Cells are shared out over `cores` processes; the
# result does not depend on how many.
gap_variance <- function(beta, shifts, X, cells, donors, cores = 1L) {
  part_of <- ceiling(seq_along(cells) * cores / length(cells))
  parts <- parallel::mclapply(split(seq_along(cells), part_of), function(i) {
    used <- unique(c(cells[i], donors[i, ]))
    X_used <- X[used, , drop = FALSE]
    own <- match(cells[i], used)
    from <- match(donors[i, ], used)
    total <- matrix(0, length(i), ncol(shifts[[1]]))
    for (s in seq_len(nrow(beta))) {
      p <- plogis(drop(X_used %*% beta[s, ]))
      slope <- p * (1 - p) * X_used
      diff <- matrix(0, length(i), ncol(X_used))
      for (j in seq_len(ncol(X_used))) {
        diff[, j] <- rowMeans(matrix(slope[from, j], ncol = ncol(donors))) - slope[own, j]
      }
      total <- total + diff %*% shifts[[s]]
    }
    rowSums(total^2)
  }, mc.cores = cores)
  if (!all(vapply(parts, is.numeric, logical(1)))) stop("the gap's ranges could not be computed")
  unlist(parts, use.names = FALSE)
}

# The gap of each given cell under every refit: a cells x draws matrix over all
# species, and each group's mean gap per draw (groups x draws).
gap_draws <- function(draws, group, X, cells, donors, cores = 1L) {
  groups <- unique(group)
  n_draws <- ncol(draws[[1]])
  used <- unique(c(cells, donors))
  X_used <- X[used, , drop = FALSE]
  own <- match(cells, used)
  from <- match(donors, used)
  part_of <- rep_len(seq_len(cores), length(draws))
  parts <- parallel::mclapply(split(seq_along(draws), part_of), function(species) {
    total <- matrix(0, length(cells), n_draws)
    by_group <- matrix(0, length(groups), n_draws, dimnames = list(groups, NULL))
    for (s in species) {
      p <- plogis(X_used %*% draws[[s]])
      gap <- vapply(seq_len(n_draws), function(r) {
        rowMeans(matrix(p[from, r], ncol = ncol(donors))) - p[own, r]
      }, numeric(length(cells)))
      gap <- matrix(gap, ncol = n_draws)
      total <- total + gap
      by_group[group[s], ] <- by_group[group[s], ] + colMeans(gap)
    }
    list(total = total, by_group = by_group)
  }, mc.cores = cores)
  if (!all(vapply(parts, is.list, logical(1)))) stop("the gap's ranges could not be computed")
  list(total = Reduce(`+`, lapply(parts, `[[`, "total")),
       by_group = Reduce(`+`, lapply(parts, `[[`, "by_group")))
}
