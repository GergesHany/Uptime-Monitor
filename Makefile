.DEFAULT_GOAL := help
COMPOSE ?= docker compose
CLUSTER ?= up-time-monitor
KUBECTL ?= kubectl --context kind-$(CLUSTER)

.PHONY: help install fmt lint test check run api worker up down logs ps clean run-cluster

help: ## Show this help
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*## "}; {printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}'

install: ## Install dependencies into .venv
	uv sync

fmt: ## Auto-format code
	uv run ruff format .
	uv run ruff check --fix .

lint: ## Lint, format check, security scan
	uv run ruff check .
	uv run ruff format --check .
	uv run bandit -q -r src

test: ## Run tests
	uv run pytest -q

check: lint test ## Everything CI runs on code

run: ## Run a local component: make run api | make run worker
	@true

api: ## Run the API locally
	uv run uvicorn uptime.api:app --reload --port 8000

worker: ## Run the worker locally
	uv run python -m uptime.worker

# Compose targets below work once compose.yaml exists (we write it live).
up: ## Start the full stack (db, migrate, api, worker)
	$(COMPOSE) up --build -d

down: ## Stop the stack (keeps data)
	$(COMPOSE) down

logs: ## Follow api + worker logs
	$(COMPOSE) logs -f api worker

ps: ## Show running services and memory usage
	$(COMPOSE) ps
	docker stats --no-stream

clean: ## Stop the stack and delete data
	$(COMPOSE) down -v

run-cluster: ## Run a local cluster with 3 nodes
	@kind get clusters | grep -qx '$(CLUSTER)' || kind create cluster --config k8s/cluster.yaml
	$(KUBECTL) apply -f k8s/api/namespace.yaml
	$(KUBECTL) apply -f k8s/secrets/
	$(KUBECTL) apply -f k8s/db/
	$(KUBECTL) -n uptime-monitor rollout status statefulset/db --timeout=180s
	$(KUBECTL) -n uptime-monitor delete job migrate --ignore-not-found
	$(KUBECTL) apply -f k8s/migrate/
	$(KUBECTL) -n uptime-monitor wait --for=condition=complete job/migrate --timeout=180s
	$(KUBECTL) apply -f k8s/api/
	$(KUBECTL) -n uptime-monitor rollout status deployment/api --timeout=180s
	$(KUBECTL) apply -f k8s/worker/
	$(KUBECTL) -n uptime-monitor rollout status deployment/worker --timeout=180s
