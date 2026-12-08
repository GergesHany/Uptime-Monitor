.DEFAULT_GOAL := help
COMPOSE ?= docker compose
CLUSTER ?= up-time-monitor
KUBECTL ?= kubectl --context kind-$(CLUSTER)

VAULT_DEV_ROOT_TOKEN ?= root
VAULT_KV_PATH ?= secret/my-app/config

.PHONY: help install fmt lint test check run api worker up down logs ps clean run-cluster deploy-cluster install-vault configure-vault-auth deploy-vault vault-ui deploy-app cluster-clean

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


configure-vault-auth: ## Enable Vault Kubernetes auth + policy/role for VSO
	$(KUBECTL) -n vault wait --for=create pod/vault-0 --timeout=120s
	$(KUBECTL) -n vault wait --for=condition=Ready pod/vault-0 --timeout=300s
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

deploy-vault: install-vault configure-vault-auth ## Install Vault/VSO, apply VaultAuth/Connection/StaticSecret; then set keys in UI
	$(KUBECTL) apply -f k8s/secrets/
	@echo ""
	@echo "==> Vault is ready, but uptime-db is NOT synced yet."
	@echo "    1) Run: make vault-ui"
	@echo "    2) Sign in (Token: $(VAULT_DEV_ROOT_TOKEN)), go to Secrets engine 'secret', path 'my-app/config'"
	@echo "    3) Create/save these keys: POSTGRES_USER, POSTGRES_PASSWORD, POSTGRES_DB, UPTIME_DATABASE_URL"
	@echo "       Example UPTIME_DATABASE_URL: postgresql+psycopg://<user>:<pass>@db:5432/<db>"
	@echo "    4) Then: make deploy-app"


vault-ui: ## Port-forward the Vault UI to http://localhost:8200
	$(KUBECTL) -n vault port-forward svc/vault 8200:8200

deploy-cluster: ## Install Vault/VSO and apply secrets config (then set Vault keys in UI and run deploy-app)
	$(KUBECTL) apply -f k8s/api/namespace.yaml
	@$(MAKE) deploy-vault

deploy-app: ## Deploy db, migrate, api and worker (after Vault keys are set in the UI)
	$(KUBECTL) -n uptime-monitor wait --for=condition=SecretSynced vaultstaticsecret/vault-secrets --timeout=120s
	$(KUBECTL) apply -f k8s/db/
	$(KUBECTL) -n uptime-monitor rollout status statefulset/db --timeout=180s
	$(KUBECTL) -n uptime-monitor delete job migrate --ignore-not-found
	$(KUBECTL) apply -f k8s/migrate/
	$(KUBECTL) -n uptime-monitor wait --for=condition=complete job/migrate --timeout=180s
	$(KUBECTL) apply -f k8s/api/
	$(KUBECTL) -n uptime-monitor rollout status deployment/api --timeout=180s
	$(KUBECTL) apply -f k8s/worker/
	$(KUBECTL) -n uptime-monitor rollout status deployment/worker --timeout=180s

cluster-clean: ## Delete the local kind cluster (all pods, volumes, Vault data and secrets)
	kind delete cluster --name $(CLUSTER)
