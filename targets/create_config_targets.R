create_config_targets <- list( # nolint
  # Config variables-----------------------------------------------------------
  # Wednesday forecast date. Set via the FORECAST_DATE env var (YYYY-MM-DD),
  # otherwise defaults to the most recent Wednesday in US Eastern time.
  # Always rerun since targets does not track env var values; downstream
  # targets only rebuild if the date changes.
  tar_target(
    name = forecast_date,
    command = Sys.getenv(
      "FORECAST_DATE",
      unset = as.character(floor_date(
        today(tzone = "America/New_York"), "week",
        week_start = 3
      ))
    ),
    cue = tar_cue(mode = "always")
  ),
  tar_target(
    name = reference_date,
    command = ymd(forecast_date) + days(3)
  ),
  tar_target(
    name = real_time,
    command = TRUE
  ),
  tar_target(
    name = filepath_forecasts,
    command = "output/cityforecasts"
  ),
  tar_target(
    name = exclude_covid,
    command = TRUE
  ),
  tar_target(
    name = covid_exclusion_period,
    command = c("2020-02-01", "2022-03-01")
  ),
  tar_target(
    name = forecast_horizons,
    command = 0:3
  ),
  # Earliest horizon to submit for each target. CA hospital admissions are a
  # week behind but the hub still accepts horizon -1 for them. Targets not
  # listed here start at min(forecast_horizons)
  tar_target(
    name = min_horizon_by_target,
    command = c("Flu ED visits pct" = 0L, "Flu hosp admits" = -1L)
  ),
  # Nowcasting the latest weeks (#117) ----------------------------------------
  # Whether the model is fit to point nowcasts of the latest weeks in place
  # of the reported values. The nowcasts are always made and shown in the
  # report; this switch only decides whether the model uses them
  tar_target(
    name = use_nowcast,
    command = TRUE
  ),
  # Weeks still being revised, nowcast for each target
  tar_target(
    name = nowcast_max_delay,
    command = c("Flu ED visits pct" = 3L, "Flu hosp admits" = 5L)
  ),
  # Which locations to nowcast (see select_nowcast_locations()): enough
  # history, first reports consistently revised up, and few zeros
  tar_target(
    name = nowcast_rule,
    command = list(
      min_weeks = 20,
      max_mean_rel = -0.03,
      min_share_below = 0.7,
      max_zero_share = 0.1,
      zero_window_weeks = 12
    )
  ),
  # Locations to always or never nowcast, overriding the rule
  tar_target(
    name = nowcast_include,
    command = character()
  ),
  tar_target(
    name = nowcast_exclude,
    command = character()
  ),
  # Local folder holding the private California historical data, cloned
  # alongside this repo. If it isn't there, California is skipped
  tar_target(
    name = ca_data_dir,
    command = here::here("..", "flu_metrocast_california_data")
  ),
  # Git ref (branch or commit SHA) of the flu-metrocast hub to pull data from.
  # Set via the HUB_REF env var, e.g. to a past commit SHA to reproduce the
  # data available on a past forecast date. Defaults to main.
  tar_target(
    name = hub_ref,
    command = Sys.getenv("HUB_REF", unset = "main"),
    cue = tar_cue(mode = "always")
  ),
  tar_target(
    name = hub_raw_url,
    command = paste0(
      "https://raw.githubusercontent.com/reichlab/flu-metrocast/", hub_ref
    )
  ),
  tar_target(
    name = locations_csv_path,
    command = file.path(hub_raw_url, "auxiliary-data", "locations.csv")
  ),
  # This is the table of all the locations we need to forecast. Sub-state
  # locations without a code in the hub (e.g. the California regions) use
  # their location ID, so they aren't mistaken for states (code "All")
  tar_target(
    name = location_data,
    command = read_csv(locations_csv_path) |>
      mutate(original_location_code = coalesce(
        as.character(original_location_code), location
      ))
  ),
  tar_target(
    name = state_codes,
    command = tidycensus::fips_codes |>
      select(state, state_code) |>
      distinct()
  ),
  tar_target(
    name = latest_data_url,
    command = file.path(hub_raw_url, "target-data", "latest-data.csv")
  ),
  tar_target(
    name = nssp_raw_data_url,
    command = "https://raw.githubusercontent.com/CDCgov/covid19-forecast-hub/refs/heads/main/auxiliary-data/nssp-raw-data/latest.csv" # nolint
  ),
  tar_target(
    name = nyc_data_url,
    command = file.path(hub_raw_url, "target-data", "time-series.csv")
  ),
  # All vintages of the target data, used for nowcasting
  tar_target(
    name = time_series_url,
    command = file.path(hub_raw_url, "target-data", "time-series.csv")
  ),
  tar_target(
    name = loc_data_w_state_code,
    command = location_data |>
      left_join(state_codes, by = c("state_abb" = "state"))
  ),
  # Make into separate targets based on how we will run the model
  # HSAs which will be grouped by state for model fitting-------------------
  tar_target(
    name = location_data_local_hsa,
    command = loc_data_w_state_code |>
      filter(
        location_type == "hsa_nci_id",
        original_location_code != "All"
      ) |>
      mutate(geo_value = paste(state_code, original_location_code, sep = ""))
  ),
  # States which will each be fit independently------------------------------
  tar_target(
    name = location_data_states,
    command = loc_data_w_state_code |>
      filter(original_location_code == "All")
  ),
  # Non-HSAs which will be grouped by state for model fitting--------------
  tar_target(
    name = location_data_local_fips,
    command = loc_data_w_state_code |>
      filter(location_type == "fips")
  ),
  # Locations to drop from this week's submission, e.g. for implausible
  # forecasts (#123). To drop locations after a run, set this in the
  # scheduled worktree and rerun with FORCE=1 bin/run_weekly_forecast.sh:
  # only the submission and config are rebuilt, and the next scheduled run
  # resets the worktree to main, so the exclusion applies to that week only
  tar_target(
    name = locations_exclude,
    command = character()
  ),
  # Every location in the hub's locations.csv. This is what the submission is
  # checked against in post-processing (see locations_missing), so it must not
  # depend on the forecasts
  tar_target(
    name = locations_forecasted,
    command = location_data$location
  ),
  tar_target(
    name = config,
    command = list(
      forecast_date = forecast_date,
      reference_date = reference_date,
      hub_ref = hub_ref,
      team_name = "epiforecasts",
      model_name = "dyngam",
      exclude_covid = exclude_covid,
      forecast_horizons = forecast_horizons,
      real_time = real_time,
      locations_forecasted = locations_forecasted,
      # What happened to each of those locations: in the submission file,
      # dropped on purpose, or missing from the submission for another reason
      locations_submitted = as.list(locations_submitted),
      locations_excluded = as.list(locations_exclude),
      locations_missing = as.list(locations_missing),
      for_submission = ifelse(real_time, TRUE, FALSE),
      use_nowcast = use_nowcast,
      nowcast_max_delay = as.list(nowcast_max_delay),
      nowcast_rule = nowcast_rule,
      nowcast_include = nowcast_include,
      nowcast_exclude = nowcast_exclude,
      # Locations with a nowcast, by target (the model is fit to these
      # nowcasts if use_nowcast is TRUE). Selected locations whose nowcast
      # failed aren't listed
      locations_nowcasted = nowcast_point |>
        filter(!is.na(nowcast)) |>
        distinct(target, location) |>
        with(split(location, target)) |>
        lapply(as.list)
    )
  ),
  tar_target(
    name = create_path,
    command = fs::dir_create(file.path(
      filepath_forecasts,
      forecast_date
    )),
    # Always rerun so the directory is recreated if it was removed
    cue = tar_cue(mode = "always")
  ),
  tar_target(
    name = save_config,
    command = yaml::write_yaml(config,
      file = file.path(create_path, "config.yaml")
    )
  )
)
