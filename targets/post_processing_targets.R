post_processing_targets <- list(
  tar_target(
    name = df_draws,
    command = format_forecasts(
      model_draws,
      reference_date
    ),
    pattern = map(model_draws)
  ),
  tar_target(
    name = df_for_submission,
    # Only submit the hub's forecast horizons (relative to the reference
    # date): from min_horizon_by_target for each target (e.g. 0 for ED visits
    # pct, -1 for CA hospital admissions) to max(forecast_horizons).
    # Computed outside filter() since df_draws also has a reference_date
    # column.
    command = {
      ref_date <- ymd(reference_date)
      min_horizon <- function(target) {
        coalesce(unname(min_horizon_by_target[target]), min(forecast_horizons))
      }
      submission_dates <- function(target) {
        ref_date + weeks(seq(min_horizon(target), max(forecast_horizons)))
      }
      df_draws |>
        filter(!location %in% locations_exclude) |>
        filter(
          target_end_date %in% submission_dates(target[1]),
          .by = target
        ) |>
        # Draws are shared across locations fit jointly, but the hub requires
        # each sample ID to belong to a single location (compound_taskid_set
        # is reference_date, target, location), so append a location index.
        mutate(output_type_id = paste0(
          output_type_id, "_", as.integer(factor(location))
        )) |>
        select(
          reference_date, location, target, target_end_date,
          output_type, output_type_id, value
        )
    }
  ),
  tar_target(
    name = save_submission,
    command = save_draws(
      df_for_submission,
      forecast_date,
      reference_date,
      filepath_forecasts
    ),
    format = "file"
  ),
  # The locations in the saved submission file
  tar_target(
    name = locations_submitted,
    command = sort(unique(arrow::read_parquet(save_submission)$location))
  ),
  # Locations in the hub's locations.csv that are neither in the submission
  # nor excluded on purpose, e.g. because their data wasn't updated in time or
  # their model failed. Warn rather than error, so that a late state doesn't
  # block the submission
  tar_target(
    name = locations_missing,
    command = {
      missing <- setdiff(
        locations_forecasted, c(locations_submitted, locations_exclude)
      )
      if (length(missing) > 0) {
        warning(
          length(missing), " hub location(s) missing from the submission: ",
          paste(missing, collapse = ", "),
          call. = FALSE
        )
      }
      missing
    }
  )
)
