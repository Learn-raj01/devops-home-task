#!/usr/bin/env bash
set -euo pipefail

COMPOSE_PROJECT="${COMPOSE_PROJECT:-platform}"
COMPOSE_FILE="${COMPOSE_FILE:-docker-compose.yml}"
TRAEFIK_URL="${TRAEFIK_URL:-http://localhost:80}"
PROM_URL="${PROM_URL:-http://localhost:9090}"
GRAFANA_URL="${GRAFANA_URL:-http://localhost:3000}"
JENKINS_URL="${JENKINS_URL:-http://localhost:8081}"
LOKI_URL="${LOKI_URL:-http://localhost:3100}"

PASS=0
FAIL=0

pass() { echo "[PASS] $*"; PASS=$((PASS + 1)); }
fail() { echo "[FAIL] $*" >&2; FAIL=$((FAIL + 1)); }

wait_for_http() {
  local name="$1" url="$2" attempts="${3:-20}" sleep_s="${4:-2}"
  for _ in $(seq 1 "$attempts"); do
    if curl -fsS --max-time 3 "$url" >/dev/null 2>&1; then
      return 0
    fi
    sleep "$sleep_s"
  done
  return 1
}

echo "=== 1. Core Service Health ==="
if COMPOSE_PROJECT_NAME="$COMPOSE_PROJECT" docker compose -f "$COMPOSE_FILE" ps --format json 2>/dev/null | grep -q '"traefik"'; then
  pass "Compose services are registered"
else
  fail "Compose services missing or unreadable"
fi

wait_for_http "traefik /health" "${TRAEFIK_URL}/health" && pass "Traefik routes /health (200)" || fail "Traefik /health unreachable"
wait_for_http "prometheus" "${PROM_URL}/-/ready" && pass "Prometheus is ready" || fail "Prometheus not ready"
wait_for_http "grafana" "${GRAFANA_URL}/api/health" && pass "Grafana is healthy" || fail "Grafana not healthy"
wait_for_http "loki" "${LOKI_URL}/ready" && pass "Loki is ready" || fail "Loki not ready"

if curl -fsS --max-time 5 "${JENKINS_URL}/login" >/dev/null 2>&1; then
  pass "Jenkins UI reachable on ${JENKINS_URL}"
else
  echo "[WARN] Jenkins not reachable on ${JENKINS_URL} (verify if jenkins service is started)"
fi

echo "=== 2. Load Balancing & Metrics ==="
hosts_file="$(mktemp)"
trap 'rm -f "$hosts_file"' EXIT

for i in $(seq 1 10); do
  body="$(curl -fsS --max-time 5 -H "X-Request-Id: verify-lb-${i}" "${TRAEFIK_URL}/health")"
  host="$(printf '%s' "$body" | sed -n 's/.*"host"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
  [ -n "$host" ] && echo "$host" >> "$hosts_file"
done

distinct_hosts="$(sort -u "$hosts_file" | wc -l | tr -d ' ')"
if [ "$distinct_hosts" -ge 2 ]; then
  pass "Traffic distributed across ${distinct_hosts} app replicas"
else
  fail "Expected traffic across >=2 replicas, saw ${distinct_hosts}"
fi

metrics_body="$(curl -fsS --max-time 5 "${TRAEFIK_URL}/metrics")"
for m in app_http_requests_total app_http_errors_total app_http_request_duration_seconds_bucket app_build_info; do
  if grep -q "$m" <<< "$metrics_body"; then
    pass "Metric exposed: ${m}"
  else
    fail "Missing metric: ${m}"
  fi
done

echo "=== 3. Prometheus Scrape Targets ==="
targets_json="$(curl -fsS --max-time 5 "${PROM_URL}/api/v1/targets")"
for job in app cadvisor autoscaler; do
  if grep -q "\"job\":\"${job}\".*\"health\":\"up\"" <<< "$targets_json"; then
    pass "Prometheus target UP: ${job}"
  else
    fail "Prometheus target not UP: ${job}"
  fi
done

echo "=== 4. Grafana Provisioned Dashboard ==="
if curl -fsS --max-time 5 -u "${GRAFANA_ADMIN_USER:-admin}:${GRAFANA_ADMIN_PASSWORD:-admin}" \
  "${GRAFANA_URL}/api/dashboards/uid/platform-overview" | grep -q '"platform-overview"'; then
  pass "Grafana dashboard platform-overview provisioned"
else
  fail "Grafana dashboard platform-overview not found"
fi

echo "=== 5. Loki Log Correlation ==="
probe_id="verify-loki-$(date +%s)"
curl -fsS --max-time 5 -H "X-Request-Id: ${probe_id}" "${TRAEFIK_URL}/health" >/dev/null
sleep 4
loki_query="$(curl -fsS --max-time 5 --get "${LOKI_URL}/loki/api/v1/query_range" \
  --data-urlencode 'query={service="app"} |= "'"${probe_id}"'"' || true)"
if grep -q "$probe_id" <<< "$loki_query"; then
  pass "Loki contains log entry for request_id=${probe_id}"
else
  echo "[WARN] Log ${probe_id} not yet visible in Loki (check Alloy mount/permissions if persistent)"
fi

echo "=== 6. Autoscaler Self-Healing Check ==="
victim="$(docker ps --filter "label=com.docker.compose.project=${COMPOSE_PROJECT}" --filter "label=com.docker.compose.service=app" --format '{{.Names}}' | head -n 1 || true)"
if [ -n "$victim" ]; then
  echo "Killing one app replica (${victim}) to test self-healing..."
  docker kill "$victim" >/dev/null
  healed=0
  for _ in $(seq 1 12); do
    running="$(docker ps --filter "label=com.docker.compose.project=${COMPOSE_PROJECT}" --filter "label=com.docker.compose.service=app" --format '{{.Names}}' | wc -l | tr -d ' ')"
    if [ "$running" -ge 2 ]; then
      healed=1
      break
    fi
    sleep 3
  done
  if [ "$healed" -eq 1 ]; then
    pass "Autoscaler self-healed app replicas back to >=2"
  else
    fail "App replicas did not recover to >=2 after killing ${victim}"
  fi
else
  fail "No running app replica found for self-healing test"
fi

echo "=== Summary: ${PASS} passed, ${FAIL} failed ==="
[ "$FAIL" -eq 0 ]