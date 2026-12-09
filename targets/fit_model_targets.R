fit_model_targets <- list(
  tar_target(
    name = model_draws,
    command = fit_ar_mod(
      model_data = model_data_grouped,
      forecast_data = forecast_data_grouped,
      fp_base = "output",
      forecast_date = forecast_date
    ),
    pattern = map(model_data_grouped, forecast_data_grouped)
  ),
  tar_target(
    name = plot_forecast_draws,
    command = get_plot_forecasts(
      dfall = model_draws,
      hub_data = hub_data,
      hub_data_for_model = hub_data_for_model,
      forecast_date = forecast_date,
      fp_figs = file.path("output", "figures")
    ),
    pattern = map(model_draws),
    format = "rds",
    iteration = "list"
  ),
  # Zoomed forecasts for the locations the model was fit to nowcasts for
  tar_target(
    name = plot_nowcast_forecasts_list,
    command = compact(map(
      unique(model_draws$target),
      ~ plot_nowcast_forecasts(model_draws, hub_data, hub_data_for_model, .x)
    )),
    format = "rds"
  )
)
