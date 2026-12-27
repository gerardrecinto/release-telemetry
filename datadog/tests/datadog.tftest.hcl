# Mocked provider. Checks the wiring, not Datadog's own query parser.
mock_provider "datadog" {
  mock_resource "datadog_service_level_objective" {
    defaults = { id = "slo-mock" }
  }
}

run "threshold_and_query_agree" {
  assert {
    condition     = alltrue([for m in datadog_monitor.this : endswith(m.query, "> ${m.monitor_thresholds[0].critical}")])
    error_message = "The number in the query and the critical threshold must match, or Datadog rejects the monitor."
  }
}

run "every_monitor_is_tagged_and_has_a_runbook" {
  assert {
    condition = alltrue([
      for m in datadog_monitor.this : alltrue([for t in ["env:prod", "service:orders-api", "team:orders"] : contains(m.tags, t)])
      && strcontains(m.message, "docs/DATADOG.md#")
    ])
    error_message = "Each monitor needs env, service and team tags and a runbook link."
  }
}

run "only_user_pain_pages" {
  assert {
    condition = (
      toset([for k, m in datadog_monitor.this : k if strcontains(m.message, "@pagerduty")])
      == toset(["error-rate", "latency", "db-connections"])
    )
    error_message = "Causes go to a ticket. Only errors, latency and a full connection pool page."
  }
}

run "burn_alert_watches_the_slo" {
  assert {
    condition     = strcontains(datadog_monitor.fast_burn.query, "burn_rate(\"slo-mock\")")
    error_message = "The burn alert must point at this SLO."
  }
}
