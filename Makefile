.DEFAULT_GOAL := help
COMPOSE ?= docker compose
CLUSTER ?= up-time-monitor
KUBECTL ?= kubectl --context kind-$(CLUSTER)

VAULT_DEV_ROOT_TOKEN ?= root
VAULT_KV_PATH ?= secret/my-app/config
VAULT_DB_USER ?= postgres
VAULT_DB_PASSWORD ?= gerges1020
VAULT_DB_NAME ?= uptime
VAULT_DB_HOST ?= db

.PHONY: help install fmt lint test check run api worker up down logs ps clean run-cluster deploy-cluster install-vault seed-vault configure-vault-auth deploy-vault vault-ui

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
	@$(MAKE) deploy-cluster

install-vault: ## Install Vault (dev mode) and the Vault Secrets Operator
	helm repo add hashicorp https://helm.releases.hashicorp.com
	helm repo update hashicorp
	helm upgrade --install vault hashicorp/vault --namespace vault --create-namespace \
		--set server.dev.enabled=true \
		--set server.dev.devRootToken=$(VAULT_DEV_ROOT_TOKEN) \
		--set injector.enabled=false \
		--wait --timeout 5m
	helm upgrade --install vault-secrets-operator hashicorp/vault-secrets-operator \
		--namespace vault-secrets-operator --create-namespace \
		--wait --timeout 5m

seed-vault: ## Seed the uptime DB credentials into Vault KV
	$(KUBECTL) -n vault exec vault-0 -- vault kv put $(VAULT_KV_PATH) \
		UPTIME_DATABASE_URL='postgresql+psycopg://$(VAULT_DB_USER):$(VAULT_DB_PASSWORD)@$(VAULT_DB_HOST):5432/$(VAULT_DB_NAME)' \
		POSTGRES_USER='$(VAULT_DB_USER)' \
		POSTGRES_PASSWORD='$(VAULT_DB_PASSWORD)' \
		POSTGRES_DB='$(VAULT_DB_NAME)'

configure-vault-auth: ## Enable Vault Kubernetes auth + policy/role for VSO
	$(KUBECTL) -n vault exec vault-0 -- vault auth enable kubernetes || true
	$(KUBECTL) -n vault exec vault-0 -- sh -c 'vault write auth/kubernetes/config \
		kubernetes_host="https://kubernetes.default.svc:443" \
		token_reviewer_jwt="$$(cat /var/run/secrets/kubernetes.io/serviceaccount/token)" \
		kubernetes_ca_cert=@/var/run/secrets/kubernetes.io/serviceaccount/ca.crt \
		disable_iss_validation=true'
	printf '%s' 'path "secret/data/my-app/config" { capabilities = ["read"] }' | \
		$(KUBECTL) -n vault exec -i vault-0 -- vault policy write uptime -
	$(KUBECTL) -n vault exec vault-0 -- vault write auth/kubernetes/role/uptime \
		bound_service_account_names=default \
		bound_service_account_namespaces=uptime-monitor \
		policies=uptime ttl=1h

deploy-vault: install-vault seed-vault configure-vault-auth ## Install Vault/VSO, seed KV, and sync uptime-db
	$(KUBECTL) apply -f k8s/secrets/
	$(KUBECTL) -n uptime-monitor wait --for=condition=SecretSynced vaultstaticsecret/vault-secrets --timeout=120s

vault-ui: ## Port-forward the Vault UI to http://localhost:8200
	$(KUBECTL) -n vault port-forward svc/vault 8200:8200

deploy-cluster: ## Deploy api, worker, migrate, and dependencies to the local cluster
	$(KUBECTL) apply -f k8s/api/namespace.yaml
	@$(MAKE) deploy-vault
	$(KUBECTL) apply -f k8s/db/
	$(KUBECTL) -n uptime-monitor rollout status statefulset/db --timeout=180s
	$(KUBECTL) -n uptime-monitor delete job migrate --ignore-not-found
	$(KUBECTL) apply -f k8s/migrate/
	$(KUBECTL) -n uptime-monitor wait --for=condition=complete job/migrate --timeout=180s
	$(KUBECTL) apply -f k8s/api/
	$(KUBECTL) -n uptime-monitor rollout status deployment/api --timeout=180s
	$(KUBECTL) apply -f k8s/worker/
	$(KUBECTL) -n uptime-monitor rollout status deployment/worker --timeout=180s
