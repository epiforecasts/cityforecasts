# Backtest the hurdle lognormal (this branch, #110) against the shifted
# lognormal (main) for Flu ED visits pct.
#
# The models are versions of the production fit_ar_mod(): main's and the
# shared-seasonal hurdle's are read from git, and this branch's from
# R/fit_ar_mod.R. For each model group and forecast date, the data are cut
# off at the forecast date, each model is fit, and the 1-4 week ahead
# forecasts are scored against the data reported later.
#
# Caveats:
# - The data are the latest vintage, so reporting revisions aren't included,
#   and the nowcast isn't used.
# - The data come from the targets store, so run tar_make() for a recent
#   forecast date first.
#
# Run from the repo root with Homebrew R (mvgam >= 2.0.0.9001):
#   RENV_ACTIVATE_PROJECT=FALSE /opt/homebrew/bin/Rscript scratch/backtest_hurdle.R
# Fits are cached in scratch/backtest_hurdle_output/fits/, so a rerun only
# fits new group/date/model combinations.

suppressPackageStartupMessages({
  library(targets)
  library(dplyr)
  library(tidyr)
  library(purrr)
  library(readr)
  library(lubridate)
  library(stringr)
  library(fs)
  library(ggplot2)
  library(mvgam)
  library(scoringutils)
})

# ---- Settings ---------------------------------------------------------------

# Model groups (model_run_location). Groups with zeros since Sept 2025
# (UT ~30%, CO ~11%, ME, OR ~8%, MN, MA ~6%), and groups without zeros as a
# check that the hurdle doesn't do worse there (NC and NY: several
# locations; UT_state and MN_state: one location)
zero_groups <- c("UT", "CO", "ME", "OR", "MN", "MA")
control_groups <- c("NC", "NY", "UT_state", "MN_state")
groups <- c(zero_groups, control_groups)
# A subset of groups can be run with BACKTEST_GROUPS=MN,OR
if (nzchar(Sys.getenv("BACKTEST_GROUPS"))) {
  groups <- strsplit(Sys.getenv("BACKTEST_GROUPS"), ",")[[1]]
}

# Last observed week for each backtest (Saturdays): last season's onset,
# peak, decline and spring, the summer (most zeros), and this season's onset
forecast_dates <- ymd(c(
  "2025-11-01", "2025-12-20", "2026-01-17", "2026-03-07",
  "2026-05-02", "2026-07-25", "2026-10-03", "2026-11-14"
))
# A subset of dates can be run with BACKTEST_DATES=2025-11-01,2025-12-20
if (nzchar(Sys.getenv("BACKTEST_DATES"))) {
  forecast_dates <- ymd(strsplit(Sys.getenv("BACKTEST_DATES"), ",")[[1]])
}
n_weeks_ahead <- 4

# Fits run in parallel, each with 4 chains
n_workers <- 3

out_dir <- "scratch/backtest_hurdle_output"
fits_dir <- file.path(out_dir, "fits")
dir_create(fits_dir)

# ---- Models -----------------------------------------------------------------

# Helper functions used by fit_ar_mod() (make_long_pred_df() etc.)
walk(setdiff(dir_ls("R", glob = "*.R"), "R/fit_ar_mod.R"), source)

# Each version of fit_ar_mod() in its own environment
load_fit_fn <- function(file) {
  env <- new.env()
  sys.source(file, envir = env)
  env$fit_ar_mod
}
git_version <- function(ref) {
  f <- tempfile(fileext = ".R")
  system2("git", c("show", paste0(ref, ":R/fit_ar_mod.R")), stdout = f)
  f
}
# Zero-inflated beta (zeros with probability zi, otherwise a beta draw):
# this branch's fit_ar_mod() with the hurdle lognormal swapped for
# zero_inflated_beta(), a precision phi per location in place of sigma, and
# the same zero-probability formula. The level is on the logit scale, which
# is close to the log scale at these proportions, so the level prior is kept
zibeta_version <- function(file) {
  code <- readLines(file)
  swap <- function(code, from, to) {
    stopifnot(any(grepl(from, code, fixed = TRUE)))
    gsub(from, to, code, fixed = TRUE)
  }
  code <- code |>
    swap("obs_family <- hurdle_lognormal()", "obs_family <- zero_inflated_beta()") |>
    swap('"hurdle_lognormal")', '"zero_inflated_beta")') |>
    swap("sigma ~ 0 + series,", "phi ~ 0 + series,") |>
    # Prior on log(phi) for each series: median ~1100, 95% in ~(20, 60000).
    # At a proportion of 1%, phi ~1100 gives weekly noise of ~30%, similar to
    # the lognormal's sigma
    swap("prior(normal(-1, 1), class = b, dpar = sigma),", "prior(normal(7, 2), class = b, dpar = phi),") |>
    swap("hu ~ ", "zi ~ ") |>
    swap("dpar = hu)", "dpar = zi)")
  f <- tempfile(fileext = ".R")
  writeLines(code, f)
  f
}
models <- list(
  # main
  shifted_lognormal = load_fit_fn(git_version("origin/main")),
  # Hurdle with a seasonal zero probability shared across locations
  hurdle_lognormal = load_fit_fn(git_version("d779d25")),
  # Hurdle with a seasonal zero probability for each location
  hurdle_loc_season = load_fit_fn(git_version("68ee76a")),
  # Hurdle with a shared seasonal zero probability and a slow trend over
  # time for each location (this branch)
  hurdle_time_trend = load_fit_fn("R/fit_ar_mod.R"),
  # Zero-inflated beta with the same zero probability
  zi_beta = load_fit_fn(zibeta_version("R/fit_ar_mod.R"))
)

# ---- Data -------------------------------------------------------------------

# Filter by group rather than target: the rows filling the COVID gap have no
# target, and mvgam needs them for regularly spaced times
model_data <- tar_read(model_data)
pct_groups <- unique(model_data$model_run_location[str_detect(model_data$target, "pct")])
model_data <- filter(model_data, model_run_location %in% pct_groups)
stopifnot(all(groups %in% model_data$model_run_location))
# Each location's highest value up to each forecast date, for the tail check
running_max <- function(data, date) {
  data |>
    filter(target_end_date <= date) |>
    summarise(hist_max = max(observation, na.rm = TRUE), .by = location)
}

# ---- Run backtests ----------------------------------------------------------

run_backtest <- function(group, forecast_date, model_name) {
  train <- model_data |>
    filter(model_run_location == group, target_end_date <= forecast_date)
  # As in the pipeline: forecast from the week after the last observation
  # to 3 weeks after the Saturday following the (Wednesday) forecast date
  newdata <- get_forecast_data(
    train,
    forecast_date = forecast_date + days(4),
    forecast_horizon = n_weeks_ahead - 1
  )
  # fit_ar_mod() saves the model and figures; keep them out of the way
  fp_tmp <- tempfile("backtest_")
  on.exit(unlink(fp_tmp, recursive = TRUE))
  draws <- models[[model_name]](
    model_data = train,
    forecast_data = newdata,
    fp_base = fp_tmp,
    forecast_date = as.character(forecast_date)
  )
  draws |>
    filter(period == "forecast") |>
    select(location, target_end_date, draw, predicted = value) |>
    left_join(
      model_data |>
        filter(model_run_location == group) |>
        select(location, target_end_date, observed = observation),
      by = c("location", "target_end_date")
    ) |>
    left_join(running_max(train, forecast_date), by = "location") |>
    mutate(
      group = group, forecast_date = forecast_date, model = model_name,
      horizon = as.integer(target_end_date - forecast_date) / 7
    )
}

runs <- expand_grid(
  group = groups, forecast_date = forecast_dates, model_name = names(models)
) |>
  mutate(file = file.path(
    fits_dir, paste0(group, "_", forecast_date, "_", model_name, ".rds")
  ))
todo <- runs |> filter(!file_exists(file))
message(nrow(todo), " of ", nrow(runs), " fits to run")
# Separate R processes (forking R on macOS crashes), each with the packages
# and helper functions loaded
cl <- parallel::makeCluster(n_workers, outfile = "")
parallel::clusterExport(cl, c(
  "run_backtest", "models", "model_data", "running_max", "n_weeks_ahead",
  "todo"
))
parallel::clusterEvalQ(cl, {
  suppressPackageStartupMessages({
    library(dplyr)
    library(tidyr)
    library(purrr)
    library(lubridate)
    library(stringr)
    library(fs)
    library(mvgam)
  })
  walk(setdiff(dir_ls("R", glob = "*.R"), "R/fit_ar_mod.R"), source)
  NULL
})
status <- parallel::parLapplyLB(cl, seq_len(nrow(todo)), \(i) {
  r <- todo[i, ]
  message(Sys.time(), ": ", r$group, " ", r$forecast_date, " ", r$model_name)
  tryCatch(
    {
      saveRDS(run_backtest(r$group, r$forecast_date, r$model_name), r$file)
      "ok"
    },
    error = \(e) {
      msg <- paste(r$group, r$forecast_date, r$model_name, conditionMessage(e))
      message("FAILED: ", msg)
      msg
    }
  )
})
parallel::stopCluster(cl)
failed <- unlist(status)[unlist(status) != "ok"]
if (length(failed) > 0) message("Failed:\n", paste(failed, collapse = "\n"))

draws <- runs |>
  filter(file_exists(file)) |>
  pull(file) |>
  map(readRDS) |>
  list_rbind() |>
  filter(!is.na(observed)) |>
  mutate(
    group_type = if_else(group %in% zero_groups, "with zeros", "no zeros"),
    model = factor(model, levels = names(models))
  )

# ---- Score ------------------------------------------------------------------

# CRPS on the natural scale and on the log scale (relative errors, so low and
# high periods count more equally)
scores <- draws |>
  mutate(forecast_date = as.character(forecast_date), model = as.character(model)) |>
  select(-hist_max, -group_type) |>
  as_forecast_sample(
    forecast_unit = c(
      "group", "location", "forecast_date", "model", "target_end_date", "horizon"
    ),
    sample_id = "draw"
  ) |>
  transform_forecasts(fun = log_shift, offset = 0.0001) |>
  score(metrics = list(crps = crps_sample)) |>
  as_tibble()

# WIS from the hub's quantiles on the natural scale, split into dispersion
# (the spread of the forecast) and over- and under-prediction (the penalties
# for observations outside the intervals), with the 90% interval width
hub_quantiles <- c(0.025, 0.1, 0.25, 0.5, 0.75, 0.9, 0.975)
wis_scores <- draws |>
  mutate(forecast_date = as.character(forecast_date), model = as.character(model)) |>
  select(-hist_max, -group_type) |>
  as_forecast_sample(
    forecast_unit = c(
      "group", "location", "forecast_date", "model", "target_end_date", "horizon"
    ),
    sample_id = "draw"
  ) |>
  as_forecast_quantile(probs = hub_quantiles) |>
  score(metrics = list(
    wis = wis, dispersion = dispersion_quantile,
    overprediction = overprediction_quantile,
    underprediction = underprediction_quantile
  )) |>
  as_tibble()
width_90 <- draws |>
  summarise(
    width_90 = quantile(predicted, 0.95) - quantile(predicted, 0.05),
    .by = c(group, location, forecast_date, model, target_end_date)
  ) |>
  mutate(forecast_date = as.character(forecast_date), model = as.character(model))
wis_scores <- left_join(
  wis_scores, width_90,
  by = c("group", "location", "forecast_date", "model", "target_end_date")
)
write_csv(wis_scores, file.path(out_dir, "wis_per_forecast.csv"))

# Per forecast: interval coverage, the zero probability (Brier score against
# whether a zero was reported), and the upper tail relative to the
# location's highest value up to the forecast date
per_forecast <- draws |>
  group_by(
    group, group_type, location, forecast_date, model, target_end_date,
    horizon
  ) |>
  summarise(
    observed = first(observed),
    hist_max = first(hist_max),
    cov_50 = between(observed, quantile(predicted, 0.25), quantile(predicted, 0.75)),
    cov_90 = between(observed, quantile(predicted, 0.05), quantile(predicted, 0.95)),
    p_zero = mean(predicted == 0),
    q975 = quantile(predicted, 0.975),
    .groups = "drop"
  ) |>
  mutate(
    brier_zero = (p_zero - (observed == 0))^2,
    tail_ratio = q975 / hist_max,
    forecast_date = as.character(forecast_date),
    model = as.character(model)
  )

summarise_scores <- function(by) {
  crps <- scores |>
    left_join(distinct(per_forecast, group, group_type), by = "group") |>
    group_by(across(all_of(c("model", "scale", by)))) |>
    summarise(crps = mean(crps), .groups = "drop") |>
    group_by(across(all_of(c("scale", by)))) |>
    mutate(crps_ratio = crps / crps[model == "shifted_lognormal"]) |>
    ungroup() |>
    pivot_wider(names_from = scale, values_from = c(crps, crps_ratio))
  other <- per_forecast |>
    group_by(across(all_of(c("model", by)))) |>
    summarise(
      n = n(),
      cov_50 = mean(cov_50),
      cov_90 = mean(cov_90),
      brier_zero = mean(brier_zero),
      observed_zero = mean(observed == 0),
      mean_p_zero = mean(p_zero),
      tail_ratio_median = median(tail_ratio),
      n_tail_over_3 = sum(tail_ratio > 3),
      .groups = "drop"
    )
  left_join(crps, other, by = c("model", by)) |>
    arrange(across(all_of(c(by, "model"))))
}

overall <- summarise_scores("group_type")
by_group <- summarise_scores(c("group_type", "group"))
by_date <- summarise_scores(c("group_type", "forecast_date"))
by_horizon <- summarise_scores(c("group_type", "horizon"))

write_csv(overall, file.path(out_dir, "scores_overall.csv"))
write_csv(by_group, file.path(out_dir, "scores_by_group.csv"))
write_csv(by_date, file.path(out_dir, "scores_by_date.csv"))
write_csv(by_horizon, file.path(out_dir, "scores_by_horizon.csv"))
write_csv(per_forecast, file.path(out_dir, "per_forecast.csv"))

print(overall, width = Inf)
print(by_group, n = Inf, width = Inf)
print(by_date, n = Inf, width = Inf)

# ---- Plot -------------------------------------------------------------------

# Median and 90% interval of each backtest forecast against the reported
# data, for each group
model_colours <- c(
  shifted_lognormal = "#1baf7a", hurdle_lognormal = "#7b5cd6",
  hurdle_loc_season = "#eb6834",
  hurdle_time_trend = "#2b7bba", zi_beta = "#d6336c"
)
plot_group <- function(grp) {
  intervals <- draws |>
    filter(group == grp) |>
    group_by(model, location, forecast_date, target_end_date) |>
    summarise(
      q05 = quantile(predicted, 0.05), q50 = median(predicted),
      q95 = quantile(predicted, 0.95), .groups = "drop"
    )
  observed <- model_data |>
    filter(
      model_run_location == grp,
      between(
        target_end_date, min(forecast_dates) - weeks(8),
        max(forecast_dates) + weeks(n_weeks_ahead)
      )
    )
  ggplot() +
    geom_vline(
      xintercept = forecast_dates, linetype = "dashed",
      colour = "grey70", linewidth = 0.3
    ) +
    geom_line(
      data = observed, aes(target_end_date, 100 * observation),
      colour = "grey20", linewidth = 0.4
    ) +
    geom_ribbon(
      data = intervals,
      aes(target_end_date,
        ymin = 100 * q05, ymax = 100 * q95,
        fill = model, group = interaction(model, forecast_date)
      ),
      alpha = 0.25
    ) +
    geom_line(
      data = intervals,
      aes(target_end_date, 100 * q50,
        colour = model,
        group = interaction(model, forecast_date)
      )
    ) +
    scale_colour_manual(values = model_colours) +
    scale_fill_manual(values = model_colours) +
    facet_wrap(~location, scales = "free_y", ncol = 3) +
    theme_bw() +
    theme(legend.position = "bottom") +
    labs(
      x = NULL, y = "Flu ED visits (%)", colour = NULL, fill = NULL,
      title = paste0(grp, ": backtest forecasts (median and 90% interval)")
    )
}
for (grp in unique(draws$group)) {
  n_loc <- n_distinct(draws$location[draws$group == grp])
  ggsave(file.path(out_dir, paste0("backtest_", grp, ".png")), plot_group(grp),
    width = 12, height = 2.2 * ceiling(n_loc / 3) + 1.5, limitsize = FALSE
  )
}
