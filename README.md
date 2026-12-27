# release-telemetry

**Live site:** [https://gerardrecinto.github.io/release-telemetry/](https://gerardrecinto.github.io/release-telemetry/)

[![CI](https://github.com/gerardrecinto/release-telemetry/actions/workflows/ci.yml/badge.svg)](https://github.com/gerardrecinto/release-telemetry/actions/workflows/ci.yml)

Checks to run around a release: a Ruby tool that reads logs, waits for the new version and lists Terraform drift, plus alerts as code for Datadog and New Relic.

## Try the Ruby tool

`relcheck` uses only the standard library, so there is nothing to install past Ruby 3.1. On a Mac, `brew install ruby`: the built-in one is 2.6.

```bash
git clone https://github.com/gerardrecinto/release-telemetry && cd release-telemetry
ruby/bin/relcheck logs ruby/spec/fixtures/orders-api.log
```

No Ruby? Use Docker:

```bash
docker run --rm -v "$PWD":/w -w /w ruby:3.4-slim ruby/bin/relcheck logs ruby/spec/fixtures/orders-api.log
```

```text
4 errors in 7 lines, 1 lines not understood
    3  orders-api: timeout after 3002 ms calling 10.0.4.17:5432
       first 2026-12-27T18:00:04Z | last 2026-12-27T18:00:09Z | version 1.4.2 | trace 7f3a9c
    1  billing-worker: login failed password=[hidden] for job 881
       first 2026-12-27T18:00:07Z | last 2026-12-27T18:00:07Z
```

| Command | What it answers |
|---|---|
| `relcheck logs FILE` | Which errors are the same problem, and which trace to open first. Hides passwords and tokens |
| `relcheck health URL --version-is 1.4.2` | Is the new version answering yet? Retries with backoff and a random wait |
| `relcheck drift plan.json` | What did someone change outside Terraform? Names only, never values |

Exit code 0 is all good, 1 found a problem, 2 could not run, so a pipeline can stop on it. Add `--json` for other tools, or `--statsd localhost:8125 --tag env:dev` to send counts to a Datadog Agent.

## Datadog as code

[`datadog/service.yml`](datadog/service.yml) names the service. Terraform turns it into six monitors, a 99.9% SLO, a fast-burn alert and a dashboard with deploy markers. Three symptoms page someone, plus the burn alert. Causes such as CPU throttling wait for work hours. Each alert links to its steps in the [runbook](docs/DATADOG.md).

```bash
cd datadog && terraform init -backend=false && terraform test     # mocked, no Datadog account
```

[`datadog/agent-values.yaml`](datadog/agent-values.yaml) holds the Helm values for the Agent with APM, logs, DogStatsD and OpenTelemetry input. To see metrics, logs and traces working together with no Datadog account, run [otel-observability](https://github.com/gerardrecinto/otel-observability).

## Run every test

```bash
(cd ruby && bundle install && bundle exec rspec && bundle exec rubocop && ruby bin/alert-audit)
(cd dotnet && dotnet test DeployMarker.Tests)          # .NET 8 SDK
(cd terraform && terraform init -backend=false && terraform validate)
```

## What is in it

| Piece | What it does |
|---|---|
| `ruby/bin/relcheck` | The three checks above. RSpec runs them against a real local web server and UDP socket. |
| `datadog/` | Monitors, SLO, burn alert, dashboard and Agent values. |
| `alerts/alerts.yml` | Three alert conditions: error rate, p95 latency, no deploys for 7 days. Each has a query, threshold, window and runbook link. |
| `ruby/bin/alert-audit` | `alert-audit` applies rules A0 to A9 to the YAML: https runbook, no `SELECT *`, query scoped to an app, numeric threshold, window of 3 to 120 minutes, no repeated names. Exits 1 on any finding. 10 RSpec examples. |
| `terraform/` | `newrelic_alert_policy` and one `newrelic_nrql_alert_condition` per entry in the YAML. |
| `dotnet/DeployMarker` | C# CLI that calls NerdGraph `changeTrackingCreateDeployment` with version, commit and user. `--dry-run` prints the request. Treats a 200 with an `errors` array as a failure. 4 xUnit tests against a local fake server. |

## Design choices

- **One YAML for alerts.** The audit and Terraform read the same file, so a rule that passes the audit is the rule that ships. Cost: the YAML only covers static NRQL conditions. Anomaly and baseline conditions would need a second shape.
- **Audit before apply.** A bad alert is cheap to catch in review and expensive at 3 a.m. Cost: another gate to keep current. The rules are about noise (windows under 3 minutes flap) and ownership (no runbook, no alert).
- **Deployment marker in C#.** It runs in a release job and fails the job when New Relic rejects the event, so a missing marker is noticed. Cost: a failed marker can fail a release. Make the step non-blocking if the team would rather ship without it.

## What is verified

- **Run here and in CI:** the Ruby audit passes the shipped file and refuses each bad case; the C# tests send the request to a local fake server and check the header, body and error handling; `terraform validate` accepts the configuration.
- **Datadog, not done:** nothing here has been applied to a Datadog account. `terraform test` uses a mocked provider, so Datadog has not parsed the queries. Metric names were checked against Datadog's integration files, and the Agent values render with the official chart. The Postgres and Kafka monitors need `env` and `service` tags on those integrations.
- **New Relic, not done:** no call to a real New Relic account, so the NerdGraph mutation shape and the Terraform provider arguments are checked against documentation and the validator, not against a live API. No entity GUIDs exist for the example app. No New Relic dashboards or agent.

MIT licensed.
