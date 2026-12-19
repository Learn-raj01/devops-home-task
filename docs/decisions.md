# Architectural Decisions & Trade-Offs

## 1. Local-First Docker Compose Over Terraform / Cloud Provisioning
- **Decision:** Run the entire platform locally on Docker and Docker Compose with static, version-controlled configuration files; omit Terraform completely.
- **Why:** Eliminates cloud billing, account drift, and state-locking overhead while keeping every component deterministic and reproducible on a single machine.
- **Trade-Off:** Does not exercise cloud IAM, multi-AZ networking, or managed control planes live. Those boundaries are documented as design-only decisions rather than verified infrastructure.

## 2. Traefik as Dynamic Reverse Proxy & Load Balancer
- **Decision:** Use Traefik with Docker provider discovery and `/health` checks in front of the Go `app` replicas.
- **Why:** Automatically tracks scaled/recreated containers on `platform_net` without manual upstream reloads.
- **Trade-Off:** Requires consistent `COMPOSE_PROJECT_NAME` and network attachment so stale or orphaned containers do not linger behind the router.

## 3. Custom Python Autoscaler (2–6 Replicas) with Self-Healing
- **Decision:** Run a lightweight Python control loop against the Docker Engine API to enforce replica bounds (2–6), scale on load, and replace killed/unhealthy `app` containers.
- **Why:** Gives transparent, inspectable control over self-healing and scaling behavior in local tests.
- **Trade-Off:** Direct Docker API access from a control container is a local-harness convenience; deploy/rollback scripts must keep the autoscaler's `APP_IMAGE` and `APP_VERSION` aligned so self-healing does not resurrect an older tag.

## 4. LGTM-Style Local Observability (Prometheus, cAdvisor, Loki, Alloy, Grafana)
- **Decision:** Provision scrape configs, alert rules, Alertmanager webhook routing, Alloy Docker log collection, and Grafana dashboards as code.
- **Why:** Zero manual UI clicks; logs correlate with metrics via JSON fields (`request_id`, `version`) and alert payloads are observable locally in `alert-webhook`.
- **Trade-Off:** Mounting `/var/run/docker.sock` into `alloy` simplifies discovery at the cost of broader host visibility than a dedicated log agent in managed environments.

## 5. Single Deploy Script (`scripts/deploy.sh`) Shared by `make` and Jenkins
- **Decision:** Encapsulate surge/converge rolling deploys, `/health` + version gating, and automatic `PREVIOUS_VERSION` rollback in `scripts/deploy.sh`, invoked by both `Makefile` and `Jenkinsfile`.
- **Why:** Prevents drift between interactive CLI testing and CI runs; `BAD_VERSION` rollbacks are deterministic and repeatable.
- **Trade-Off:** Local Compose rolling updates are container-level rather than immutable registry-backed blue/green swaps.

## 6. Jenkins + JCasC + Trivy Security Gate
- **Decision:** Provision Jenkins via JCasC on port `8081` (avoiding Traefik's `8080`) and gate images with Trivy (`HIGH,CRITICAL`, `--ignore-unfixed`, `--exit-code 1`).
- **Why:** Enforces a reproducible CI contract while keeping the local stack self-contained.
- **Trade-Off:** Mounting `/var/run/docker.sock` into Jenkins is acceptable for a local lab harness only; any temporary CVE suppression requires an explicit, expiring `.trivyignore.yaml` entry reviewed in Git.