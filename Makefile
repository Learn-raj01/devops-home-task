SHELL := /bin/bash
.DEFAULT_GOAL := help

COMPOSE_PROJECT ?= platform
COMPOSE_FILE ?= docker-compose.yml
COMPOSE := COMPOSE_PROJECT_NAME=$(COMPOSE_PROJECT) docker compose -f $(COMPOSE_FILE)

TRAEFIK_URL ?= http://localhost:80
PROM_URL ?= http://localhost:9090
GRAFANA_URL ?= http://localhost:3000
JENKINS_URL ?= http://localhost:8081
APP_VERSION ?= 0.1.0
APP_IMAGE ?= devops-app:$(APP_VERSION)

.PHONY: help up down ps logs test load verify rollback clean deploy bad-deploy break

help: ## Show available platform targets
	@awk 'BEGIN {FS = ":.*?## "} /^[a-zA-Z0-9_-]+:.*?## / {printf "  %-14s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

up: ## Build and start the full local platform stack
	@APP_IMAGE=$(APP_IMAGE) APP_VERSION=$(APP_VERSION) $(COMPOSE) up -d --build

down: ## Stop the stack while preserving named volumes
	@APP_IMAGE=$(APP_IMAGE) APP_VERSION=$(APP_VERSION) $(COMPOSE) down

ps: ## Show service status
	@$(COMPOSE) ps

logs: ## Tail logs across services (use SERVICE=app for one service)
	@if [ -n "$(SERVICE)" ]; then \
		$(COMPOSE) logs -f --tail=100 $(SERVICE); \
	else \
		$(COMPOSE) logs -f --tail=50; \
	fi

test: ## Run Go unit tests (in Docker, no local Go needed)
	@docker build --target test --progress=plain --no-cache ./app

load: ## Drive synthetic traffic (DURATION=30 CONCURRENCY=8 WORK_MS=150 ERROR_RATE=0)
	@TRAEFIK_URL=$(TRAEFIK_URL) \
	DURATION=$${DURATION:-30} \
	CONCURRENCY=$${CONCURRENCY:-8} \
	WORK_MS=$${WORK_MS:-150} \
	ERROR_RATE=$${ERROR_RATE:-0} \
	./scripts/load.sh

verify: ## Run end-to-end deterministic verification checks
	@COMPOSE_PROJECT=$(COMPOSE_PROJECT) \
	COMPOSE_FILE=$(COMPOSE_FILE) \
	TRAEFIK_URL=$(TRAEFIK_URL) \
	PROM_URL=$(PROM_URL) \
	GRAFANA_URL=$(GRAFANA_URL) \
	JENKINS_URL=$(JENKINS_URL) \
	./scripts/verify.sh

rollback: ## Roll back app to PREV_VERSION (default 0.1.0)
	@PREV_VERSION=$${PREV_VERSION:-0.1.0}; \
	echo "Rolling back app to devops-app:$$PREV_VERSION..."; \
	APP_IMAGE="devops-app:$$PREV_VERSION" APP_VERSION="$$PREV_VERSION" \
		$(COMPOSE) up -d --no-deps --force-recreate app

clean: ## Tear down stack and remove volumes + local test artifacts
	@$(COMPOSE) down -v --remove-orphans

deploy: ## Build, tag devops-app:$(VERSION), roll out, and gate on /health
	@VERSION=$${VERSION:?Set VERSION, e.g. VERSION=0.2.0}; \
	PREV=$${PREV:-$(APP_VERSION)}; \
	COMPOSE_PROJECT=$(COMPOSE_PROJECT) \
	COMPOSE_FILE=$(COMPOSE_FILE) \
	APP_IMAGE="devops-app:$$VERSION" \
	APP_VERSION="$$VERSION" \
	REPO_IMAGE=devops-app \
	HEALTH_URL=$(TRAEFIK_URL)/health \
	RETRIES=$${RETRIES:-20} \
	SLEEP_SEC=$${SLEEP_SEC:-2} \
	VERSION="$$VERSION" \
	PREV="$$PREV" \
	./scripts/deploy.sh

break: ## Trigger a bad version, verify rollback, and drive a firing alert
	@BAD_VERSION=$${BAD_VERSION:-0.9.9-bad}; \
	PREV=$${PREV:-$(APP_VERSION)}; \
	echo "=== 1. Attempting bad deploy ($$BAD_VERSION, fallback $$PREV) ==="; \
	if VERSION="$$BAD_VERSION" PREV="$$PREV" RETRIES=4 SLEEP_SEC=2 $(MAKE) --no-print-directory deploy; then \
		echo "ERROR: Expected $$BAD_VERSION to fail health gate"; \
		exit 1; \
	fi; \
	echo "=== 2. Confirming rollback to $$PREV ==="; \
	BODY=$$(curl -fsS "$(TRAEFIK_URL)/health"); \
	echo "$$BODY"; \
	echo "$$BODY" | grep -q "$$PREV" || { echo "ERROR: Rollback did not restore $$PREV"; exit 1; }; \
	echo "=== 3. Driving 5xx traffic to trigger alert ==="; \
	END=$$((SECONDS + 35)); \
	while [ "$$SECONDS" -lt "$$END" ]; do \
		curl -s -o /dev/null -H "X-Request-Id: break-drill-$$SECONDS-$$RANDOM" "$(TRAEFIK_URL)/error" || true; \
		sleep 0.1; \
	done; \
	echo "=== 4. Prometheus alerts & webhook status ==="; \
	curl -fsS "$(PROM_URL)/api/v1/alerts" | grep -o '"alertname":"[^"]*","state":"[^"]*"' || true; \
	$(COMPOSE) logs --tail=15 alert-webhook || true

bad-deploy: ## Attempt a failing deploy (BAD_VERSION=0.9.9-bad) and expect gate rejection
	@BAD_VERSION=$${BAD_VERSION:-0.9.9-bad}; \
	PREV=$${PREV:-$(APP_VERSION)}; \
	echo "Attempting bad deploy $$BAD_VERSION (rollback target: $$PREV)..."; \
	if VERSION="$$BAD_VERSION" PREV="$$PREV" RETRIES=$${RETRIES:-4} SLEEP_SEC=$${SLEEP_SEC:-2} $(MAKE) --no-print-directory deploy; then \
		echo "ERROR: Expected $$BAD_VERSION to fail health gate"; \
		exit 1; \
	fi