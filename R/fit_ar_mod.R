fit_ar_mod <- function(model_data,
                       forecast_data,
                       fp_base,
                       forecast_date) {
  model_run_location <- unique(model_data$model_run_location)
  character_id <- unique(model_data$character_id)
  target <- unique(model_data$target)[!is.na(unique(model_data$target))]

  model_data_fit <- model_data |>
    mutate(series = as.factor(location)) |>
    select(time, target_end_date, observation, series, location, year, season, week) |>
    group_by(target_end_date, location) |>
    mutate(observation = mean(observation)) |>
    ungroup() |>
    distinct()

  forecast_data_fit <- forecast_data |>
    mutate(series = as.factor(location)) |>
    select(time, target_end_date, observation, series, location, year, season, week)

  # mvgam >= 2.0: the AR(1) process is part of the trend formula, and
  # lv_axis() indexes the latent series (was `trend` in 1.x). The overall
  # level is the observation-model intercept (formula below), as the
  # trend has no intercept in 2.0
  if (length(unique(model_data_fit$series)) > 1) {
    trend_formula <-
      # Hierarchical intercepts capture variation in average count:
      # zero-mean location deviations around the observation intercept
      ~ s(lv_axis(), bs = "re") +
        # Hierarchical effects of year(shared smooth)
        # s(year, k = 3) +
        # # Borough level deviations
        # s(year, lv_axis(), bs = "sz", k = 3) -1 +

        # Hierarchical effects of seasonality (not time varying for now)
        s(week, k = 12, bs = "cc") +
        # Location level deviations
        s(week, k = 12, bs = "cc", by = lv_axis()) - 1 +
        AR(p = 1, centred = TRUE)
  } else {
    # Single location: no hierarchical structure needed
    trend_formula <- ~ s(week, k = 12, bs = "cc") - 1 + AR(p = 1, centred = TRUE)
  }


  if (str_detect(target, "pct")) {
    # Hurdle lognormal (#110): a zero with probability hu, otherwise a
    # lognormal draw. The zeros are modelled separately, so they don't pull
    # the lognormal's SD up (which gave the very wide upper tails when
    # zeros were shifted onto the log scale)

    # Centre the level prior on the typical log proportion (mean
    # log(observation) across pct locations is ~ -5.5)
    level_prior <- "normal(-5.5, 1)"
    obs_family <- hurdle_lognormal()
  } else {
    # Target is not a proportion but a count (e.g. hospital admissions) --
    # use a negative binomial observation model, as counts are overdispersed
    # relative to a Poisson

    # Centre the level prior on log(typical count): the log of each location's
    # median count (floored at 1 to avoid log(0)), averaged across locations.
    # SD of 2 on the log scale (~x7 either way) as counts are not stable
    log_typical_count <- model_data_fit |>
      group_by(location) |>
      summarise(log_median = log(max(median(observation, na.rm = TRUE), 1))) |>
      pull(log_median) |>
      mean()
    level_prior <- paste0("normal(", round(log_typical_count, 2), ", 2)")
    obs_family <- negbinomial()
  }

  # The level is the observation intercept. With several locations, their
  # deviations come from s(lv_axis(), bs = "re"), whose SD prior
  # (sds_trend) was sigma_raw_trend in mvgam 1.x
  level_priors <- prior_string(level_prior, class = "Intercept")
  if (length(unique(model_data_fit$series)) > 1) {
    level_priors <- c(
      level_priors,
      prior_string("exponential(0.33)",
        class = "sds_trend",
        coef = 's(lv_axis(), bs = "re")'
      )
    )
  }

  # Observation formula: just the overall level; everything else is in the
  # process model. mvgam 1.x estimated a separate observation SD (lognormal)
  # or dispersion (negative binomial) for each series, whereas
  # `observation ~ 1` in 2.0 shares one across them, so with several
  # locations give it a fixed effect per series (on the log scale)
  obs_formula <- bf(observation ~ 1)
  obs_priors <- NULL
  is_hurdle <- identical(obs_family$family, "hurdle_lognormal")
  if (is_hurdle) {
    # Zero probability: a baseline per location, a seasonal shape shared
    # across locations (zeros are mostly outside the flu season), and a
    # slow trend over time for each location, since in some locations zeros
    # have become much rarer as reporting has grown (e.g. MN: 33% of weeks
    # in 2022, 4% in 2026). Prior on logit(hu) centred on ~2%, 95% in
    # ~(0.1%, 25%), so locations that never report zero get a hu close to 0
    obs_formula <- bf(
      observation ~ 1,
      hu ~ s(week, k = 6, bs = "cc") + s(time, k = 4)
    )
    obs_priors <- prior(normal(-4, 1.5), class = Intercept, dpar = hu)
  }
  if (length(unique(model_data_fit$series)) > 1) {
    if (is_hurdle) {
      obs_formula <- bf(
        observation ~ 1,
        sigma ~ 0 + series,
        hu ~ 0 + series + s(week, k = 6, bs = "cc") +
          s(time, k = 4, by = series)
      )
      # Prior on log(sigma) for each series as for the lognormal below
      obs_priors <- c(
        prior(normal(-1, 1), class = b, dpar = sigma),
        prior(normal(-4, 1.5), class = b, dpar = hu)
      )
    } else if (identical(obs_family$family, "lognormal")) {
      obs_formula <- bf(observation ~ 1, sigma ~ 0 + series)
      # Prior on log(sigma) for each series: median ~0.37, 95% in
      # ~(0.05, 2.6), close to the inverse gamma mvgam 1.x used for sigma_obs
      obs_priors <- prior(normal(-1, 1), class = b, dpar = sigma)
    } else {
      obs_formula <- bf(observation ~ 1, shape ~ 0 + series)
      # Prior on log(phi) for each series: median ~55, 95% in ~(1, 2700).
      # Wide, as mvgam 1.x's estimates for the California regions were close
      # to Poisson (phi in the hundreds to thousands)
      obs_priors <- prior(normal(4, 2), class = b, dpar = shape)
    }
  }

  # For pct targets, a lognormal observation model: constant relative noise, so
  # the latent trend can track changes at low proportions (beta treats them as
  # noise)
  ar_mod <- mvgam(
    formula = obs_formula,

    # Process model formula that includes regional deviations and the AR(1)
    trend_formula = trend_formula,
    knots = list(week = c(1, 52)),
    # Adjust the priors (mvgam 2.0 names: sigma_trend and ar1_trend were
    # sigma and ar1 in 1.x). AR() fixes the AR(1) bounds at (-1, 1), so
    # the 1.x lower bound of 0 can't be set; this prior puts ~2% of its
    # mass below 0
    prior = c(
      level_priors,
      obs_priors,
      prior(exponential(1), class = sigma_trend),
      prior(normal(0.5, 0.25), class = ar1_trend)
    ),
    data = model_data_fit,
    newdata = forecast_data_fit,
    backend = "cmdstanr",
    family = obs_family,
    # Match mvgam 1.x's default of 500 warmup + 500 sampling per chain
    iter = 1000,
    warmup = 500
  )

  summary <- summary(ar_mod)
  fp_figs <- file.path(fp_base, "figures", forecast_date, model_run_location)
  fp_mod <- file.path(fp_base, "model", forecast_date, model_run_location)
  dir_create(fp_figs)
  dir_create(fp_mod)
  save(ar_mod, file = file.path(
    fp_mod,
    "ar_mod.rda"
  ))
  forecast_obj <- forecast(ar_mod,
    newdata = forecast_data_fit,
    type = "response"
  )
  dfall <- make_long_pred_df(
    forecast_obj = forecast_obj,
    model_data = model_data,
    pred_type = "value",
    timestep = "week"
  ) |>
    mutate(
      model_run_location = model_run_location,
      character_id = character_id,
      target = target
    )


  return(dfall)
}
