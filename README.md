# Uptime Monitor — an end-to-end DevOps project, built live

A self-hosted uptime monitor and status page, built and operated live on YouTube while applying
DevOps practices end to end: CI/CD, containers, observability, Kubernetes and secrets management.
Everything runs locally, so the total cloud cost is **$0**.

![Architecture](docs/articheture.png)

One image, three roles:

| Role | What it does |
|---|---|
| `migrate` | One-shot job: creates the database schema before the others start |
| `api` | FastAPI app on `:8000`: status page and REST API |
| `worker` | Loop that checks every monitored URL every N seconds and stores the result |

All three share one Postgres database.

## Contents

- [How to run it](#how-to-run-it)
  - [1. Set up and run the checks](#1-set-up-and-run-the-checks)
  - [2. Run the app with Docker Compose](#2-run-the-app-with-docker-compose)
  - [3. Add observability](#3-add-observability)
  - [4. Deploy to Kubernetes](#4-deploy-to-kubernetes-kind)
  - [Run the api or worker without containers](#run-the-api-or-worker-without-containers)
- [CI/CD](#cicd)
- [Observability reference](#observability-reference)
- [Configuration](#configuration)
- [Endpoints](#endpoints)
- [Project layout](#project-layout)

## How to run it

Each step builds on the one before it. Stop at whichever step you need. Run `make` at any
time to list every target.

| Step | Needs |
|---|---|
| 1. Set up | [uv](https://docs.astral.sh/uv/), make |
| 2. Docker Compose | Docker or Podman, with compose |
| 3. Observability | Same as step 2 |
| 4. Kubernetes | [kind](https://kind.sigs.k8s.io/), [kubectl](https://kubernetes.io/docs/tasks/tools/), [Helm](https://helm.sh/docs/intro/install/), Docker |

### 1. Set up and run the checks

```bash
make install   # install dependencies into .venv
make check     # lint + format check + security scan + tests (same as CI)
```

### 2. Run the app with Docker Compose

```bash
make up        # build the image, start db → migrate → api + worker
```

Open the status page at <http://localhost:8000>, then add a monitor:

```bash
curl -X POST localhost:8000/api/monitors -H 'content-type: application/json' \
     -d '{"name": "Example", "url": "https://example.com"}'

make logs      # watch the worker check it
make ps        # running services and memory use
make down      # stop (keeps data)
make clean     # stop and delete data
```

> With plain `make up` there is no OpenTelemetry collector, so the app logs exporter warnings.
> That is expected; the app keeps working. Step 3 adds the collector.

### 3. Add observability

`make up-obs` starts the same app together with Prometheus, Loki, Tempo and Grafana
([docker-compose.observability.yml](docker-compose.observability.yml)):

```bash
make up-obs
```

| UI | URL |
|---|---|
| Status page / API | <http://localhost:8000> |
| Grafana | <http://localhost:3000> (dashboard **Uptime Monitor**, anonymous admin) |
| Prometheus | <http://localhost:9090> (Alerts tab: `UptimeMonitorDown`) |

An empty dashboard is not much to look at, so generate traffic with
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

After a few minutes of `make traffic-incident`, the Grafana dashboard looks like this:

![Grafana dashboard](docs/full-dashboard.png)

When you are done:

```bash
make down-obs    # stop (keeps data)
make clean-obs   # stop and delete all data
```

See [Observability reference](#observability-reference) for the queries and metrics.

### 4. Deploy to Kubernetes (kind)

The cluster runs the image that CI pushed to GHCR (see [CI/CD](#cicd)), not a local build.
Secrets live in [Vault](https://developer.hashicorp.com/vault) and are synced into the cluster by
the [Vault Secrets Operator](https://developer.hashicorp.com/vault/docs/platform/k8s/vso) as the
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

   This waits for the secret to sync, then rolls out `db` → `migrate` → `api` (2 replicas) →
   `worker` (1 replica), waiting for each to be ready before the next.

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
> `make deploy-cluster`, enter the keys again, then run `make deploy-app`.

### Run the api or worker without containers

Useful for fast edits with auto-reload. Start only the database from compose (it listens on
host port `5433`), point the app at it, create the schema, then run each part in its own terminal:

```bash
docker compose up -d db
export UPTIME_DATABASE_URL=postgresql+psycopg://postgres:gerges1020@localhost:5433/uptime
uv run python -m uptime.migrate

make api       # terminal 1: http://localhost:8000, reloads on change
make worker    # terminal 2
```

Telemetry is off unless `OTEL_EXPORTER_OTLP_ENDPOINT` is set, so `make test`, `make api` and
`make worker` run without the observability stack.

## CI/CD

[.github/workflows/CI.yml](.github/workflows/CI.yml) runs on every pull request and every push to `main`:

1. **Lint and test**: `ruff check` and `pytest`.
2. **Build the image** with Docker Buildx.
3. **Scan it with Trivy**: any fixable HIGH or CRITICAL vulnerability fails the build.
4. **Push to GHCR** (`ghcr.io/<owner>/uptime-monitor`), on `main` only.

The Kubernetes manifests pin an image tag such as `sha-e3a8e5e`. To deploy a newer build, update
the tag in [k8s/api](k8s/api/deployment.yaml), [k8s/worker](k8s/worker/deployment.yaml) and
[k8s/migrate](k8s/migrate/job.yaml).

## Observability reference

The api and worker send all three signals over OpenTelemetry (OTLP) to one collector, which
passes each one to its store:

![Observability pipeline](docs/Observability%20pipeline.png)

| Tool | Answers | Example |
|---|---|---|
| Prometheus | *Is something wrong, and how much?* | Monitors down, checks per second, API error rate |
| Loki | *What exactly happened?* | `DOWN https://x -> ConnectError ...` |
| Tempo | *Where did the time go?* | One check cycle: SQL queries plus each HTTP check |

Configuration for every tool lives in [observability/](observability/).

### Example queries (Grafana → Explore)

| Store | Query |
|---|---|
| Prometheus | `sum by (result) (rate(uptime_checks_total[5m]))` |
| Prometheus | `uptime_monitor_up == 0` (monitors that are down) |
| Prometheus | `histogram_quantile(0.95, sum by (le, http_route) (rate(http_server_request_duration_seconds_bucket{job="uptime-api"}[5m])))` |
| Loki | `{service_name="uptime-worker"} \|= "DOWN"` (click **TraceID** on a line to open its trace) |
| Tempo | `{resource.service.name="uptime-api" && duration > 200ms}` |

<table>
  <tr>
    <td><b>Prometheus</b>: metrics<br><img src="docs/prometheus.png" alt="Prometheus"></td>
    <td><b>Loki</b>: worker logs, linked to traces<br><img src="docs/Loki.png" alt="Loki"></td>
  </tr>
  <tr>
    <td colspan="2"><b>Tempo</b>: one trace, with each SQL query and HTTP check as a span<br><img src="docs/Tempo.png" alt="Tempo"></td>
  </tr>
</table>

### Application metrics

| Metric | Type | Labels |
|---|---|---|
| `uptime_checks_total` | counter | `result` (`up` / `down`) |
| `uptime_check_duration_seconds` | histogram | `result` |
| `uptime_monitor_up` | gauge (1 / 0) | `monitor`, `url` |
| `uptime_check_cycle_failures_total` | counter | |
| `http_server_request_duration_seconds` | histogram (API) | `http_route`, `http_request_method`, `http_response_status_code` |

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
