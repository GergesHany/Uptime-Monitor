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

> ⚠️ Set `UPTIME_ADMIN_TOKEN` before exposing the app publicly. Otherwise anyone can make the
> worker request arbitrary URLs (SSRF).

## Endpoints

| Path | Purpose |
|---|---|
| `GET /` | Status page (htmx, refreshes every 10 s) |
| `GET /healthz` | Liveness: the process is up |
| `GET /readyz` | Readiness: the database is reachable |
| `GET/POST /api/monitors`, `DELETE /api/monitors/{id}` | Manage monitors |
