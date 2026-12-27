# When a Datadog monitor fires

Same order every time: **what changed, who is hurt, what is full.** A recent deploy on the graph means roll back first and look for the cause second.

Three tags make this work: `env`, `service` and `version`. Set them on the app (`DD_ENV`, `DD_SERVICE`, `DD_VERSION`), and a graph, a trace and a log line can be filtered the same way.

## error-rate

1. **Metric:** split `trace.http.request.errors` by `version`. Only the new version failing means it is the release.
2. **Trace:** open one failed request. The deepest red span is the service that broke.
3. **Log:** follow the trace ID to its log lines. For a pile of raw logs: `ruby/bin/relcheck logs app.log`.
4. **Stop it:** roll back, or turn off the call to the broken dependency.
5. **Check:** error rate under 5% for 10 minutes and the burn alert clears.

## latency

1. **Metric:** compare p50 with p95. Both up means everything is slow. Only p95 up means one path, one tenant or one pod.
2. **Trace:** sort by duration and see which span owns the time. Many short database spans in a row is an N+1 query.
3. **Full?** CPU throttling, connection pool, queue. Check the monitors below.
4. **Stop it:** add pods if CPU is the limit. Do not add pods if the database is the limit, because each one opens more connections.

## cpu-throttling

1. **Metric:** throttled periods over total periods. A pod can sit at 40% average CPU and still be throttled in bursts.
2. **Stop it:** raise the CPU limit or remove it and keep the request. Then find the hot code in a profile.

## memory

1. **Metric:** a slope that never comes down is a leak. A step that tracks traffic is load.
2. **Kubernetes:** `kubectl describe pod` shows `OOMKilled` and exit code 137 when the limit was hit.
3. **Stop it:** restart buys time for a leak. Raising the limit only makes the wait longer.

## db-connections

1. **Metric:** connections by state. Many `idle in transaction` means the app holds transactions open.
2. **Database:** find who blocks whom with `pg_blocking_pids()`. There is a tested query in [postgres-ops](https://github.com/gerardrecinto/postgres-ops/blob/main/labs/locks.py).
3. **Stop it:** end the blocking session. Then put a pooler in front, and size app pools so pods times pool size stays under the limit.

## kafka-lag

1. **Metric:** lag by partition. All partitions behind means slow consumers. One partition behind means a hot key or one stuck message.
2. **Log:** the same offset failing over and over is a poison message. Send it to a dead letter topic.
3. **Stop it:** add consumers up to the partition count. Past that, extra ones sit idle.

## A failed deploy

1. `relcheck health URL --version-is 1.4.2` exits 1 if the new version never answers.
2. On success it can send a deploy event, which draws a line on every graph in the dashboard.
3. Error rate by `version` tells you if the old pods are fine. If they are, roll back.
