# Local DevOps Platform Quickstart

Deterministic, local-first Docker Compose platform with Go `app` replicas, Traefik (`:8080`), Python autoscaler (2–6 replicas), cAdvisor, Prometheus (`:9090`), Alertmanager (`:9093`), `alert-webhook`, Loki (`:3100`), Alloy, Grafana (`:3000`), and Jenkins (`:8081`) with Trivy gating—no Terraform or cloud provisioning required.

## Prerequisites
- Docker Engine + Docker Compose v2
- Go toolchain (only if running `make test` outside containers)
- `curl` and `make`

## Quickstart Commands

```bash
# 1. Build and start the full stack
make up

# 2. Drive synthetic load (/health, /work, optional /error)
DURATION=20 CONCURRENCY=8 WORK_MS=250 make load

# 3. Zero-downtime rolling deploy (surge -> health gate -> drain)
VERSION=0.2.0 PREV=0.1.0 make deploy

# 4. Simulate a bad release to prove automatic rollback
BAD_VERSION=0.9.9-bad PREV=0.2.0 make bad-deploy

# 5. Run end-to-end verification (targets, logs, dashboard, self-healing)
make verify