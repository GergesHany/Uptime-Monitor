# Uptime Monitor — an end-to-end DevOps project, built live

A self-hosted uptime monitor and status page, built and operated live on YouTube while applying
DevOps practices end to end. Everything runs locally, so the total cloud cost is **$0**.

```
            ┌──────────┐   status page / API   ┌─────────────┐
 browser ──▶│   api    │──────────────────────▶│             │
            │ FastAPI  │                       │  Postgres   │
            └──────────┘                       │             │
            ┌──────────┐  checks URLs every Ns │             │
            │  worker  │──────────────────────▶│             │
            └──────────┘                       └─────────────┘
            ┌──────────┐
            │ migrate  │  one-shot: creates the schema before api/worker start
            └──────────┘
```

One image, three roles (`api`, `worker`, `migrate`).

## Quick start

Requirements: [uv](https://docs.astral.sh/uv/), Docker or Podman (with compose), make.

```bash
make install   # dependencies
make check     # lint + security scan + tests (same as CI)
make up        # full stack on http://localhost:8000
curl -X POST localhost:8000/api/monitors -H 'content-type: application/json' \
     -d '{"name": "Example", "url": "https://example.com"}'
make logs      # watch the worker check it
make clean     # stop and wipe data
```

Run `make` to list every target.

## Observability (Prometheus, Loki, Tempo, Grafana)

`make up-obs` starts the stack together with a full observability stack
([docker-compose.observability.yml](docker-compose.observability.yml)). The api and worker send
all three signals over OpenTelemetry (OTLP) to one collector, which passes each one to its store:

```
api ────┐                          ┌─ metrics → Prometheus (remote-write) ─┐
        ├─ OTLP :4317 → otel-collector ─ logs  → Loki (OTLP/HTTP)          ├─→ Grafana :3000
worker ─┘                          └─ traces  → Tempo (OTLP/gRPC)         ─┘
```

| Tool | Answers | Example |
|---|---|---|
| Prometheus | *Is something wrong, and how much?* | Monitors down, checks per second, API error rate |
| Loki | *What exactly happened?* | `DOWN https://x -> ConnectError ...` |
| Tempo | *Where did the time go?* | One check cycle: SQL queries plus each HTTP check |

```bash
make up-obs      # app + observability
# Grafana:    http://localhost:3000 (dashboard "Uptime Monitor", anonymous admin)
# Prometheus: http://localhost:9090 (Alerts tab: UptimeMonitorDown)
make down-obs    # stop (keeps data); make clean-obs also wipes it
```

To get something to look at, generate traffic with
[loadgen/generate_traffic.py](loadgen/generate_traffic.py) (standard library only):

```bash
make traffic            # normal browsing: 2xx requests
make traffic-errors     # 404 and 422 responses
make traffic-outage     # adds unreachable "loadgen-*" monitors: DOWN in logs, alert fires
make traffic-incident   # all of the above at once
make traffic ARGS="--duration 60 --rate 10"   # extra options; see --help
```

The `loadgen-*` monitors are deleted when the script exits (Ctrl-C), unless you pass `--keep`.
If `UPTIME_ADMIN_TOKEN` is set, also pass `ARGS="--admin-token <token>"`.

Telemetry is off unless `OTEL_EXPORTER_OTLP_ENDPOINT` is set, so `make test`, `make api` and
`make worker` run without it. Configuration lives in [observability/](observability/).

Example queries (Grafana → Explore):

| Store | Query |
|---|---|
| Prometheus | `sum by (result) (rate(uptime_checks_total[5m]))` |
| Prometheus | `uptime_monitor_up == 0` (monitors that are down) |
| Prometheus | `histogram_quantile(0.95, sum by (le, http_route) (rate(http_server_request_duration_seconds_bucket{job="uptime-api"}[5m])))` |
| Loki | `{service_name="uptime-worker"} \|= "DOWN"` (click **TraceID** on a line to open its trace) |
| Tempo | `{resource.service.name="uptime-api" && duration > 200ms}` |

Application metrics:

| Metric | Type | Labels |
|---|---|---|
| `uptime_checks_total` | counter | `result` (`up` / `down`) |
| `uptime_check_duration_seconds` | histogram | `result` |
| `uptime_monitor_up` | gauge (1 / 0) | `monitor`, `url` |
| `uptime_check_cycle_failures_total` | counter | |
| `http_server_request_duration_seconds` | histogram (API) | `http_route`, `http_request_method`, `http_response_status_code` |

The design is based on [david-wagih/yt-live-obs-stack](https://github.com/david-wagih/yt-live-obs-stack).

## Run on Kubernetes (kind)

Requirements: [kind](https://kind.sigs.k8s.io/), [kubectl](https://kubernetes.io/docs/tasks/tools/),
[Helm](https://helm.sh/docs/intro/install/), Docker, make.

Secrets live in [Vault](https://developer.hashicorp.com/vault) and are synced into the cluster by the
[Vault Secrets Operator](https://developer.hashicorp.com/vault/docs/platform/k8s/vso) as the
`uptime-db` Secret.

1. Create the cluster (1 control plane, 2 workers) and install Vault and the operator:

   ```bash
   make run-cluster
   ```

2. Open the Vault UI in a second terminal and keep it running:

   ```bash
   make vault-ui   # http://localhost:8200
   ```

   Sign in with the token `root`. In the `secret` engine, create a secret whose path is exactly
   `my-app/config` (not `my-app`) with these keys:

   | Key | Example |
   |---|---|
   | `POSTGRES_USER` | `uptime` |
   | `POSTGRES_PASSWORD` | `change-me` |
   | `POSTGRES_DB` | `uptime` |
   | `UPTIME_DATABASE_URL` | `postgresql+psycopg://uptime:change-me@db:5432/uptime` |

   The host in the URL is `db` (the in-cluster Service), not `localhost`. URL-encode special
   characters in the password, for example `@` becomes `%40`.

3. Deploy the database, run the migration, then start the api and worker:

   ```bash
   make deploy-app
   ```

4. Reach the app:

   ```bash
   kubectl --context kind-up-time-monitor -n uptime-monitor port-forward svc/api 8000:8000
   # http://localhost:8000
   ```

5. Tear everything down (cluster, pods, volumes and Vault data):

   ```bash
   make cluster-clean
   ```

> Vault runs in **dev mode**: its data is in memory only. If the `vault-0` pod restarts, run
> `make deploy-cluster` and enter the keys again.

## Configuration

All configuration comes from environment variables (twelve-factor):

| Variable | Default | Purpose |
|---|---|---|
| `UPTIME_DATABASE_URL` | `postgresql+psycopg://uptime:uptime@localhost:5432/uptime` | SQLAlchemy URL |
| `UPTIME_CHECK_INTERVAL_SECONDS` | `30` | Time between check cycles |
| `UPTIME_CHECK_TIMEOUT_SECONDS` | `10` | Per-request timeout |
| `UPTIME_ADMIN_TOKEN` | *(empty)* | If set, creating or deleting monitors needs `Authorization: Bearer <token>` |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | *(empty)* | If set, send traces, metrics and logs over OTLP (for example `http://otel-collector:4317`) |
| `OTEL_SERVICE_NAME` | `uptime-api` / `uptime-worker` | Service name in Grafana (`job` label in Prometheus) |

> ⚠️ Set `UPTIME_ADMIN_TOKEN` before exposing the app publicly. Otherwise anyone can make the
> worker request arbitrary URLs (SSRF).

## Endpoints

| Path | Purpose |
|---|---|
| `GET /` | Status page (htmx, refreshes every 10 s) |
| `GET /healthz` | Liveness: the process is up |
| `GET /readyz` | Readiness: the database is reachable |
| `GET/POST /api/monitors`, `DELETE /api/monitors/{id}` | Manage monitors |
