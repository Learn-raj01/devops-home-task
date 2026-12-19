#!/usr/bin/env bash
set -euo pipefail

TRAEFIK_URL="${TRAEFIK_URL:-http://localhost:80}"
DURATION="${DURATION:-30}"
CONCURRENCY="${CONCURRENCY:-8}"
WORK_MS="${WORK_MS:-150}"
ERROR_RATE="${ERROR_RATE:-0}" # percentage 0..100

if ! command -v curl >/dev/null 2>&1; then
  echo "ERROR: curl is required" >&2
  exit 1
fi

END_TIME=$((SECONDS + DURATION))
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "Starting load: url=${TRAEFIK_URL} duration=${DURATION}s concurrency=${CONCURRENCY} work_ms=${WORK_MS} error_rate=${ERROR_RATE}%"

worker() {
  local id="$1"
  local ok=0 err=0 other=0
  local req_num=0

  while [ "$SECONDS" -lt "$END_TIME" ]; do
    req_num=$((req_num + 1))
    req_id="load-${id}-${req_num}-$$"
    roll=$((RANDOM % 100))

    if [ "$ERROR_RATE" -gt 0 ] && [ "$roll" -lt "$ERROR_RATE" ]; then
      path="/error"
    elif [ $((req_num % 3)) -eq 0 ]; then
      path="/work?ms=${WORK_MS}"
    else
      path="/health"
    fi

    code="$(curl -s -o /dev/null -w '%{http_code}' -H "X-Request-Id: ${req_id}" --max-time 10 "${TRAEFIK_URL}${path}" || echo "000")"
    if [ "$code" -ge 200 ] && [ "$code" -lt 300 ]; then
      ok=$((ok + 1))
    elif [ "$code" -ge 500 ]; then
      err=$((err + 1))
    else
      other=$((other + 1))
    fi
  done

  printf "%s %s %s\n" "$ok" "$err" "$other" > "${TMP_DIR}/worker_${id}.stats"
}

pids=()
for i in $(seq 1 "$CONCURRENCY"); do
  worker "$i" &
  pids+=("$!")
done

for pid in "${pids[@]}"; do
  wait "$pid"
done

total_ok=0
total_err=0
total_other=0
for f in "${TMP_DIR}"/worker_*.stats; do
  read -r ok err other < "$f"
  total_ok=$((total_ok + ok))
  total_err=$((total_err + err))
  total_other=$((total_other + other))
done

echo "Load finished: 2xx=${total_ok} 5xx=${total_err} other=${total_other}"