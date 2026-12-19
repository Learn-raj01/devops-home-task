# Verification & Walkthrough Answers

## How the Platform Is Built & Run
- **Stack:** Go HTTP service (`app`), Traefik (`:8080`), Python autoscaler (2–6 replicas), cAdvisor, Prometheus (`:9090`), Alertmanager (`:9093`), `alert-webhook`, Loki (`:3100`), Alloy, Grafana (`:3000`), and Jenkins (`:8081`) on `platform_net`.
- **Bring-up:** `make up` builds and starts services from Compose; `make ps` confirms container state.

## Testing the Go Service
- **Routing & correlation:** Send repeated `curl -H "X-Request-Id: ..."` calls to `http://localhost:8080/health` to confirm `200` responses across multiple replica hosts and consistent `version` output.
- **Load & scaling:** Run `DURATION=20 CONCURRENCY=8 WORK_MS=250 make load` to exercise `/work`, p95 latency histograms, and autoscaler replica adjustments.
- **Alerts & logs:** Hit `/error` to push 5xx rate above threshold, confirm `High5xxErrorRate` in Prometheus/Alertmanager and `alert-webhook` logs, and query Loki for `{service="app"} | json | request_id="<id>"`.

## Zero-Downtime Rolling Deploy & `BAD_VERSION` Rollback
- **Happy path:** `VERSION=0.2.0 PREV=0.1.0 make deploy` (or Jenkins `platform-ci-cd` with `SIMULATE_BAD_VERSION=false`) surges `app`, waits for readiness, drains back to steady state, verifies `/health` version, and syncs `autoscaler`.
- **Rollback path:** `BAD_VERSION=0.9.9-bad PREV=0.2.0 make bad-deploy` (or Jenkins with `SIMULATE_BAD_VERSION=true`) fails the health/version gate, executes `rollback()` to restore `PREVIOUS_VERSION` with `--no-deps --force-recreate`, re-aligns `autoscaler`, and leaves `/health` healthy on the prior release.

## CI/CD & Trivy Policy
- **Gate:** `Jenkinsfile` runs `go test`, builds the image, and runs Trivy with `--severity HIGH,CRITICAL --ignore-unfixed --exit-code 1`.
- **Exceptions:** Prefer multi-stage minimal/distroless base images and pinned digests first; use scoped, expiring `.trivyignore.yaml` entries only when documented and reviewed.

## End-to-End Verification
- **Command:** `make verify` (`scripts/verify.sh`).
- **Checks:** Service readiness, multi-replica load balancing, `app_http_*` metrics, Prometheus target `up` status (`app`, `cadvisor`, `autoscaler`), provisioned `platform-overview` Grafana dashboard, Loki log lookup, and autoscaler self-healing after killing an `app` container.