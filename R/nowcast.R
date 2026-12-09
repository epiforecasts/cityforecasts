#' Prepare the hub's data vintages for nowcasting
#'
#' The hub's target-data/time-series.csv holds every vintage (`as_of`) of the
#' target data. Keeps vintages up to the forecast date (so past-date reruns
#' only see the data available then), drops duplicate rows (the file has a
#' few, e.g. two values for the same week in one vintage) and assigns each
#' vintage a weekly report date: the Saturday on or before its `as_of`. When
#' a week has two vintages (e.g. 2026-11-11 and 2026-11-12) the later one is
#' kept.
#'
#' @param time_series The hub's time-series.csv.
#' @param forecast_date The forecast date (YYYY-MM-DD).
#' @param targets Targets to keep.
#'
#' @returns A tibble with columns target, location, target_end_date,
#'   report_date, as_of and observation.
prepare_vintages <- function(time_series,
                             forecast_date,
                             targets = c(
                               "Flu ED visits pct", "Flu hosp admits"
                             )) {
  time_series |>
    filter(
      target %in% targets,
      as_of <= ymd(forecast_date),
      !is.na(observation)
    ) |>
    # Duplicate rows: keep the last row in the file
    group_by(target, location, target_end_date, as_of) |>
    slice_tail(n = 1) |>
    ungroup() |>
    # Saturday on or before as_of (wday: Sunday = 1, Saturday = 7)
    mutate(report_date = as_of - days(wday(as_of) %% 7)) |>
    group_by(target, location, target_end_date, report_date) |>
    slice_max(as_of, n = 1, with_ties = FALSE) |>
    ungroup() |>
    select(target, location, target_end_date, report_date, as_of, observation)
}

#' Add each week's reporting history to the vintages
#'
#' Keeps only weeks first reported in real time, within 13 days of the week
#' ending: each vintage holds the whole history, so weeks from before the
#' first vintage would otherwise look like first reports of long-settled
#' data. Delays are counted in weeks from each location's usual first
#' report, so the first report is delay 0 even where data come a week late
#' (e.g. NYC).
#'
#' @param vintages Output of `prepare_vintages()`.
#'
#' @returns `vintages` for real-time weeks, with columns `delay`, `report`
#'   (0 = first report), `n_reports`, `first` and `settled` (the latest
#'   report).
add_report_history <- function(vintages) {
  vintages |>
    group_by(target, location, target_end_date) |>
    arrange(report_date, .by_group = TRUE) |>
    filter(as.numeric(min(as_of) - target_end_date) <= 13) |>
    mutate(
      raw_delay = as.numeric(report_date - target_end_date) / 7,
      report = row_number() - 1,
      n_reports = n(),
      first = first(observation),
      settled = last(observation)
    ) |>
    group_by(target, location) |>
    mutate(delay = raw_delay - min(raw_delay)) |>
    ungroup() |>
    select(-raw_delay)
}

#' Choose which locations to nowcast
#'
#' A location is nowcast only if its first reports are consistently revised
#' up and it doesn't report many zeros:
#' - at least `min_weeks` real-time weeks with 6 or more reports;
#' - first reports at least `-max_mean_rel` below the settled value on
#'   average, and below it in at least `min_share_below` of weeks;
#' - no more than `max_zero_share` of its values in the last
#'   `zero_window_weeks` weeks are zero (a nowcast scales up what has been
#'   reported, which can't correct a zero, and ratios from small,
#'   zero-heavy values are unstable).
#' Locations in `include` or `exclude` override the rule.
#'
#' @param history Output of `add_report_history()`.
#' @param vintages Output of `prepare_vintages()`, for the zero rule.
#' @param rule A list with elements `min_weeks`, `max_mean_rel`,
#'   `min_share_below`, `max_zero_share` and `zero_window_weeks`.
#' @param include,exclude Locations to always or never nowcast.
#'
#' @returns A tibble with one row per target and location: the statistics,
#'   `selected` and `reason`.
select_nowcast_locations <- function(history,
                                     vintages,
                                     rule,
                                     include = character(),
                                     exclude = character()) {
  revision <- history |>
    filter(report == 0, n_reports >= 6) |>
    group_by(target, location) |>
    summarise(
      n_weeks = n(),
      mean_rel = mean(first[settled > 0] / settled[settled > 0] - 1),
      share_below = mean(first < settled),
      .groups = "drop"
    )

  zeros <- vintages |>
    group_by(target, location) |>
    filter(report_date == max(report_date)) |>
    filter(
      target_end_date > max(target_end_date) - weeks(rule$zero_window_weeks)
    ) |>
    summarise(zero_share = mean(observation == 0), .groups = "drop")

  full_join(revision, zeros, by = c("target", "location")) |>
    mutate(
      n_weeks = coalesce(n_weeks, 0L),
      meets_history = n_weeks >= rule$min_weeks,
      meets_revision = meets_history &
        coalesce(mean_rel, 0) <= rule$max_mean_rel &
        coalesce(share_below, 0) >= rule$min_share_below,
      meets_zeros = coalesce(zero_share, 1) <= rule$max_zero_share,
      selected = case_when(
        location %in% exclude ~ FALSE,
        location %in% include ~ TRUE,
        TRUE ~ meets_revision & meets_zeros
      ),
      reason = case_when(
        location %in% exclude ~ "excluded in config",
        location %in% include ~ "included in config",
        !meets_history ~ glue("too little history ({n_weeks} weeks)"),
        !meets_revision ~ "first reports not consistently revised up",
        !meets_zeros ~ glue(
          "too many zeros ({round(100 * zero_share)}% of recent weeks)"
        ),
        TRUE ~ "first reports consistently revised up"
      )
    ) |>
    select(-starts_with("meets_")) |>
    arrange(target, desc(selected), mean_rel)
}

#' Point nowcast of the latest weeks for the selected locations
#'
#' Runs baselinenowcast's point nowcast for each selected target and
#' location separately (so delays are estimated from each location's own
#' reporting), keeping negative revisions and non-integer values
#' (`preprocess = NULL`). Locations where the nowcast fails keep their
#' reported values, with the error in `reason`.
#'
#' @param history Output of `add_report_history()`.
#' @param selection Output of `select_nowcast_locations()`.
#' @param max_delay Named vector: the maximum delay in weeks for each target.
#'   The nowcast covers each location's last `max_delay` weeks.
#'
#' @returns A tibble with columns target, location, target_end_date,
#'   reported, nowcast and reason.
run_point_nowcast <- function(history, selection, max_delay) {
  to_run <- selection |> filter(selected)
  results <- map(seq_len(nrow(to_run)), function(i) {
    tgt <- to_run$target[i]
    loc <- to_run$location[i]
    md <- max_delay[[tgt]]
    loc_history <- history |>
      filter(target == tgt, location == loc, delay <= md)
    reporting_data <- incremental_counts(loc_history)
    latest_report <- max(reporting_data$report_date)
    reported <- loc_history |>
      group_by(target_end_date) |>
      filter(report_date == max(report_date)) |>
      ungroup() |>
      select(target_end_date, reported = observation)

    nowcast <- tryCatch(
      suppressMessages(suppressWarnings(baselinenowcast(
        as.data.frame(reporting_data),
        output_type = "point",
        preprocess = NULL,
        delays_unit = "weeks",
        max_delay = md
      ))),
      error = function(e) e
    )
    if (inherits(nowcast, "error")) {
      return(tibble(
        target = tgt, location = loc, target_end_date = as.Date(NA),
        reported = NA_real_, nowcast = NA_real_,
        reason = paste("nowcast failed:", conditionMessage(nowcast))
      ))
    }
    as_tibble(nowcast) |>
      transmute(target_end_date = reference_date, nowcast = pred_count) |>
      # Only the weeks still being revised: those reported for less than
      # max_delay weeks
      filter(target_end_date > latest_report - weeks(md)) |>
      inner_join(reported, by = "target_end_date") |>
      mutate(
        target = tgt, location = loc,
        nowcast = pmax(nowcast, 0),
        reason = NA_character_
      )
  })
  bind_rows(
    tibble(
      target = character(), location = character(),
      target_end_date = as.Date(character()), reported = numeric(),
      nowcast = numeric(), reason = character()
    ),
    results
  ) |>
    select(target, location, target_end_date, reported, nowcast, reason)
}

#' Convert a location's reporting history to incremental counts
#'
#' baselinenowcast takes the amount newly reported at each reference and
#' report date. Fills in report weeks where the location was missing from a
#' vintage (carrying its last value forward, so nothing new is reported),
#' then takes differences between successive reports. Differences can be
#' negative (downward revisions) and non-integer (percentages).
#'
#' @param loc_history One target and location from `add_report_history()`,
#'   already limited to the delays to use.
#'
#' @returns A tibble with columns reference_date, report_date and count.
incremental_counts <- function(loc_history) {
  loc_history |>
    group_by(target_end_date) |>
    complete(delay = seq(min(delay), max(delay))) |>
    arrange(delay, .by_group = TRUE) |>
    fill(observation, .direction = "down") |>
    mutate(count = observation - lag(observation, default = 0)) |>
    ungroup() |>
    # Report dates count from the location's usual first report (see
    # add_report_history())
    transmute(
      reference_date = target_end_date,
      report_date = target_end_date + weeks(delay),
      count
    )
}

#' Use the nowcasts in place of the reported values
#'
#' Keeps the reported value in `observation_reported`. A week reported as 0
#' is never replaced. Nothing is replaced unless `use_nowcast` is TRUE, so
#' the nowcasts can be reviewed in the report before the model uses them.
#'
#' @param data Data in the hub's latest-data format.
#' @param nowcast Output of `run_point_nowcast()`.
#' @param use_nowcast Whether to replace the reported values.
#'
#' @returns `data` with columns observation_reported and nowcast (TRUE for
#'   weeks where observation is a nowcast).
apply_nowcast <- function(data, nowcast, use_nowcast) {
  to_use <- nowcast |>
    filter(!is.na(nowcast), reported > 0) |>
    select(target, location, target_end_date, nowcast_value = nowcast)
  data |>
    left_join(to_use, by = c("target", "location", "target_end_date")) |>
    mutate(
      observation_reported = observation,
      nowcast = use_nowcast & !is.na(nowcast_value),
      observation = if_else(nowcast, nowcast_value, observation)
    ) |>
    select(-nowcast_value)
}

#' Plot the reported data against the point nowcasts
#'
#' @param nowcast Output of `run_point_nowcast()`.
#' @param vintages Output of `prepare_vintages()`.
#' @param tgt The target to plot.
#' @param use_nowcast Whether the model was fit to the nowcasts.
#' @param weeks_to_show Weeks of data to show.
#'
#' @returns A ggplot, or NULL if no location of `tgt` was nowcast.
plot_nowcast <- function(nowcast, vintages, tgt, use_nowcast,
                         weeks_to_show = 10) {
  nc <- nowcast |> filter(target == tgt, !is.na(nowcast))
  if (nrow(nc) == 0) {
    return(NULL)
  }
  latest <- vintages |>
    filter(target == tgt, location %in% nc$location) |>
    group_by(location) |>
    filter(report_date == max(report_date)) |>
    filter(target_end_date > max(target_end_date) - weeks(weeks_to_show)) |>
    ungroup()
  joined <- nc
  # Lines from the last fully reported week to the nowcasts
  nowcast_line <- bind_rows(
    latest |>
      semi_join(nc, by = "location") |>
      anti_join(nc, by = c("location", "target_end_date")) |>
      group_by(location) |>
      slice_max(target_end_date, n = 1) |>
      ungroup() |>
      transmute(location, target_end_date, value = observation),
    nc |> transmute(location, target_end_date, value = nowcast)
  )
  ggplot() +
    geom_line(
      data = latest, aes(target_end_date, observation),
      colour = "black"
    ) +
    geom_point(
      data = latest, aes(target_end_date, observation),
      colour = "black", size = 1.2
    ) +
    geom_line(
      data = nowcast_line, aes(target_end_date, value),
      colour = "#d6604d", linetype = "dashed"
    ) +
    geom_point(
      data = joined, aes(target_end_date, nowcast),
      colour = "#d6604d", shape = 21, fill = "white", size = 2, stroke = 1
    ) +
    facet_wrap(~location, scales = "free_y") +
    labs(
      title = glue("{tgt}: reported data and point nowcasts"),
      subtitle = paste0(
        "Black: reported (latest vintage). Red open points: point nowcast. ",
        if (use_nowcast) {
          "The model was fit to the nowcasts."
        } else {
          "Not used by the model (use_nowcast is FALSE)."
        }
      ),
      x = NULL, y = tgt
    ) +
    theme_bw()
}

#' Zoomed forecast plot for the nowcast locations
#'
#' The forecast plots with draws have y-axes set by the upper tails of the
#' draws, so the gap between a reported value and its nowcast is hard to
#' see. This shows only the locations the model was fit to nowcasts for,
#' the last `weeks_to_show` weeks and the forecast, with the median and
#' 50% and 90% intervals rather than draws.
#'
#' @param model_draws Draws from `fit_ar_mod()` for all model runs, with
#'   values on the model scale (proportions for pct targets).
#' @param hub_data The hub's latest-data.csv (reported values).
#' @param hub_data_for_model Output of `apply_nowcast()`.
#' @param tgt The target to plot.
#' @param weeks_to_show Weeks of data before the forecast to show.
#'
#' @returns A ggplot, or NULL if the model wasn't fit to any nowcast for
#'   `tgt`.
plot_nowcast_forecasts <- function(model_draws, hub_data, hub_data_for_model,
                                   tgt, weeks_to_show = 8) {
  nowcast_weeks <- hub_data_for_model |>
    filter(target == tgt, nowcast) |>
    select(location, target_end_date, nowcast = observation)
  if (nrow(nowcast_weeks) == 0) {
    return(NULL)
  }
  locs <- unique(nowcast_weeks$location)
  scale <- if (str_detect(tgt, "pct")) 100 else 1
  start <- min(nowcast_weeks$target_end_date) - weeks(weeks_to_show - 3)

  intervals <- model_draws |>
    filter(target == tgt, location %in% locs, target_end_date >= start) |>
    group_by(location, target_end_date, period) |>
    summarise(
      q05 = quantile(scale * value, 0.05),
      q25 = quantile(scale * value, 0.25),
      q50 = median(scale * value),
      q75 = quantile(scale * value, 0.75),
      q95 = quantile(scale * value, 0.95),
      .groups = "drop"
    )
  reported <- hub_data |>
    filter(target == tgt, location %in% locs, target_end_date >= start)
  adjustments <- nowcast_weeks |>
    left_join(
      reported |> select(location, target_end_date, observation),
      by = c("location", "target_end_date")
    )
  # Cut the bands off at 1.5 times the largest reported value, nowcast or
  # median, so the gap between the reported value and nowcast is visible
  caps <- bind_rows(
    reported |> select(location, y = observation),
    adjustments |> select(location, y = nowcast),
    intervals |> select(location, y = q50)
  ) |>
    summarise(cap = 1.5 * max(y, na.rm = TRUE), .by = location)
  intervals <- intervals |>
    left_join(caps, by = "location") |>
    mutate(across(c(q05, q25, q75, q95), ~ pmin(.x, cap)))

  ggplot(intervals, aes(target_end_date)) +
    geom_ribbon(aes(ymin = q05, ymax = q95, fill = period), alpha = 0.2) +
    geom_ribbon(aes(ymin = q25, ymax = q75, fill = period), alpha = 0.3) +
    geom_line(aes(y = q50, colour = period)) +
    geom_line(data = reported, aes(y = observation), colour = "black") +
    geom_point(
      data = reported, aes(y = observation), colour = "black",
      size = 1.2
    ) +
    geom_segment(
      data = adjustments,
      aes(xend = target_end_date, y = observation, yend = nowcast),
      colour = "#d6604d", linetype = "dashed"
    ) +
    geom_point(
      data = adjustments, aes(y = nowcast),
      colour = "#d6604d", shape = 21, fill = "white", size = 2.2, stroke = 1
    ) +
    scale_colour_manual(
      values = c(hindcast = "grey40", forecast = "#2166ac"), guide = "none"
    ) +
    scale_fill_manual(
      values = c(hindcast = "grey40", forecast = "#2166ac"), guide = "none"
    ) +
    facet_wrap(~location, scales = "free_y") +
    labs(
      title = glue("{tgt}: forecasts for the nowcast locations"),
      subtitle = paste(
        "Black: reported. Red open circles: nowcasts the model was fit to.",
        "\nBands: 50% and 90% intervals (grey: fit, blue: forecast),",
        "cut off at 1.5 times the largest reported value, nowcast or median."
      ),
      x = NULL, y = tgt
    ) +
    theme_bw()
}
