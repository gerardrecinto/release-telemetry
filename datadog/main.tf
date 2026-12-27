terraform {
  required_version = ">= 1.7"

  required_providers {
    datadog = {
      source  = "DataDog/datadog"
      version = "~> 4.0"
    }
  }
}

# Reads DD_API_KEY and DD_APP_KEY from the environment.
provider "datadog" {}

locals {
  config = yamldecode(file("${path.module}/service.yml"))
  scope  = "env:${local.config.env},service:${local.config.service}"
  tags   = ["env:${local.config.env}", "service:${local.config.service}", "team:${local.config.team}", "managed_by:terraform"]

  hits   = "sum:trace.http.request.hits{${local.scope}}.as_count()"
  errors = "sum:trace.http.request.errors{${local.scope}}.as_count()"

  # page wakes someone up. ticket waits for morning.
  monitors = {
    error-rate = {
      name     = "error rate above 5%"
      type     = "query alert"
      query    = "sum(last_5m):${local.errors} / ${local.hits} > 0.05"
      critical = 0.05
      page     = true
    }
    latency = {
      name     = "p95 latency above 800 ms"
      type     = "query alert"
      query    = "percentile(last_10m):p95:trace.http.request{${local.scope}} > 0.8"
      critical = 0.8
      page     = true
    }
    cpu-throttling = {
      name     = "CPU throttled in over 25% of periods"
      type     = "query alert"
      query    = "avg(last_15m):sum:kubernetes.cpu.cfs.throttled.periods{${local.scope}} / sum:kubernetes.cpu.cfs.periods{${local.scope}} > 0.25"
      critical = 0.25
      page     = false
    }
    memory = {
      name     = "memory above 90% of its limit"
      type     = "query alert"
      query    = "avg(last_10m):max:kubernetes.memory.usage_pct{${local.scope}} by {pod_name} > 0.9"
      critical = 0.9
      page     = false
    }
    db-connections = {
      name     = "database connections above 85%"
      type     = "query alert"
      query    = "avg(last_5m):max:postgresql.percent_usage_connections{${local.scope}} > 0.85"
      critical = 0.85
      page     = true
    }
    kafka-lag = {
      name     = "more than 10,000 messages behind for 15 minutes"
      type     = "query alert"
      query    = "min(last_15m):sum:kafka.consumer_lag{env:${local.config.env},consumer_group:${local.config.kafka_group}} > 10000"
      critical = 10000
      page     = false
    }
  }
}

resource "datadog_monitor" "this" {
  for_each = local.monitors

  name     = "[${local.config.env}] ${local.config.service}: ${each.value.name}"
  type     = each.value.type
  query    = each.value.query
  priority = each.value.page ? 2 : 4
  tags     = concat(local.tags, ["symptom:${each.key}"])

  message = <<-EOT
    ${local.config.service} ${each.value.name}. Value: {{value}}
    First look: ${local.config.runbook}#${each.key}
    ${each.value.page ? "{{#is_alert}}${local.config.notify}{{/is_alert}} {{#is_recovery}}${local.config.notify}{{/is_recovery}}" : "Not paging. Handle in work hours."}
  EOT

  monitor_thresholds {
    critical = each.value.critical
  }

  # A service that sends nothing is a different alert from a slow one, so silence does not page here.
  on_missing_data     = "default"
  require_full_window = false
}

resource "datadog_service_level_objective" "availability" {
  name        = "${local.config.service} availability"
  type        = "metric"
  description = "Share of requests that did not fail, over ${local.config.slo.days} days."
  tags        = local.tags

  query {
    numerator   = "${local.hits} - ${local.errors}"
    denominator = local.hits
  }

  thresholds {
    timeframe = "${local.config.slo.days}d"
    target    = local.config.slo.target
  }
}

# 14.4 times the normal burn for an hour spends 2% of a 30 day budget. The 5 minute window clears it fast after a fix.
resource "datadog_monitor" "fast_burn" {
  name     = "[${local.config.env}] ${local.config.service}: error budget burning 14.4x too fast"
  type     = "slo alert"
  query    = "burn_rate(\"${datadog_service_level_objective.availability.id}\").over(\"${local.config.slo.days}d\").long_window(\"1h\").short_window(\"5m\") > 14.4"
  priority = 1
  tags     = concat(local.tags, ["symptom:slo-burn"])
  message  = "Users are seeing errors. If a deploy is on the graph, roll it back first. ${local.config.runbook}#error-rate ${local.config.notify}"

  monitor_thresholds {
    critical = 14.4
  }
}

resource "datadog_dashboard_json" "service" {
  dashboard = jsonencode({
    title       = "${local.config.service} (${local.config.env})"
    layout_type = "ordered"
    # Deploy events from relcheck and version tags draw on every graph.
    template_variables = [{ name = "version", prefix = "version", available_values = [], defaults = ["*"] }]
    widgets = [
      for w in [
        { title = "Requests by version", q = "sum:trace.http.request.hits{${local.scope},$version} by {version}.as_rate()" },
        { title = "Error rate", q = "${replace(local.errors, "}", ",$version}")} / ${replace(local.hits, "}", ",$version}")}" },
        { title = "p95 latency", q = "p95:trace.http.request{${local.scope},$version}" },
        { title = "Database connections in use", q = "max:postgresql.percent_usage_connections{${local.scope}}" },
        { title = "Consumer lag", q = "sum:kafka.consumer_lag{env:${local.config.env},consumer_group:${local.config.kafka_group}}" },
        ] : {
        definition = {
          type  = "timeseries"
          title = w.title
          requests = [{
            response_format = "timeseries"
            queries         = [{ name = "q", data_source = "metrics", query = w.q }]
            formulas        = [{ formula = "q" }]
            display_type    = "line"
          }]
          events = [{ q = "event_type:deploy ${local.scope}" }]
        }
      }
    ]
  })
}

output "slo_id" {
  description = "Use this in dashboards or a release gate."
  value       = datadog_service_level_objective.availability.id
}
