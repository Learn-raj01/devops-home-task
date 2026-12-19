#!/usr/bin/env bash
set -euo pipefail

VERSION="${VERSION:?Set VERSION, e.g. VERSION=0.2.0}"
PREV="${PREV:-}"
SERVICE="${SERVICE:-app}"
REPO_IMAGE="${REPO_IMAGE:-devops-app}"
COMPOSE_PROJECT="${COMPOSE_PROJECT:-platform}"
COMPOSE_FILE="${COMPOSE_FILE:-docker-compose.yml}"
HEALTH_URL="${HEALTH_URL:-http://localhost:80/health}"
RETRIES="${RETRIES:-20}"
SLEEP_SEC="${SLEEP_SEC:-2}"
LOCK_FILE="${LOCK_FILE:-/tmp/devops-deploy-${COMPOSE_PROJECT}-${SERVICE}.lock}"

COMPOSE=(docker compose -p "${COMPOSE_PROJECT}" -f "${COMPOSE_FILE}")

log() { printf '[deploy %s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
fail() { log "ERROR: $*" >&2; exit 1; }

command -v docker >/dev/null 2>&1 || fail "docker not found in PATH"
"${COMPOSE[@]}" version >/dev/null 2>&1 || fail "docker compose plugin not available"

# 1. Prevent overlapping deploys
exec 9>"${LOCK_FILE}"
flock -n 9 || fail "Another deployment is already running (lock: ${LOCK_FILE})"

resolve_current_tag() {
  local cid img
  cid="$("${COMPOSE[@]}" ps -q "${SERVICE}" 2>/dev/null | head -n1 || true)"
  if [ -n "${cid}" ]; then
    img="$(docker inspect --format '{{.Config.Image}}' "${cid}" 2>/dev/null || true)"
    if [[ "${img}" == "${REPO_IMAGE}:"* ]]; then
      echo "${img#*:}"
      return 0
    fi
  fi
  echo ""
}

if [ -z "${PREV}" ]; then
  PREV="$(resolve_current_tag)"
fi

NEW_REF="${REPO_IMAGE}:${VERSION}"
OLD_REF=""
if [ -n "${PREV}" ]; then
  OLD_REF="${REPO_IMAGE}:${PREV}"
fi

# Snapshot the currently running image under OLD_REF before building/replacing
CURRENT_CID="$("${COMPOSE[@]}" ps -q "${SERVICE}" 2>/dev/null | head -n1 || true)"
if [ -n "${CURRENT_CID}" ] && [ -n "${OLD_REF}" ]; then
  CURRENT_IMG="$(docker inspect --format '{{.Image}}' "${CURRENT_CID}" 2>/dev/null || true)"
  if [ -n "${CURRENT_IMG}" ] && docker image inspect "${CURRENT_IMG}" >/dev/null 2>&1; then
    if ! docker image inspect "${OLD_REF}" >/dev/null 2>&1; then
      docker tag "${CURRENT_IMG}" "${OLD_REF}" || true
    fi
  fi
fi

wait_for_health() {
  local expected_version="$1"
  local body i
  for i in $(seq 1 "${RETRIES}"); do
    if body="$(curl -fsS --max-time 3 "${HEALTH_URL}" 2>/dev/null)"; then
      if [ -z "${expected_version}" ] || echo "${body}" | grep -qE "\"version\"[[:space:]]*:[[:space:]]*\"${expected_version}\"|${expected_version}"; then
        log "Health check passed on attempt ${i}/${RETRIES}: ${body}"
        return 0
      fi
      log "Attempt ${i}/${RETRIES}: /health up, waiting for version '${expected_version}' (got: ${body})"
    else
      log "Attempt ${i}/${RETRIES}: waiting for ${HEALTH_URL}..."
    fi
    sleep "${SLEEP_SEC}"
  done
  return 1
}

rollback() {
  log "Rolling back ${SERVICE}..."
  if [ -n "${OLD_REF}" ] && docker image inspect "${OLD_REF}" >/dev/null 2>&1; then
    APP_IMAGE="${OLD_REF}" APP_VERSION="${PREV}" "${COMPOSE[@]}" up -d --no-deps --force-recreate "${SERVICE}"
    if wait_for_health "${PREV}"; then
      log "Rollback to ${OLD_REF} succeeded."
    else
      log "WARNING: Rollback to ${OLD_REF} did not pass health gate; inspect logs." >&2
    fi
  else
    log "No prior image tag (${OLD_REF:-none}) available for automatic rollback." >&2
  fi
}

# 2. Build immutable versioned image directly to NEW_REF when possible
log "Building ${NEW_REF} (previous: ${OLD_REF:-none})"
APP_IMAGE="${NEW_REF}" APP_VERSION="${VERSION}" "${COMPOSE[@]}" build --build-arg "APP_VERSION=${VERSION}" "${SERVICE}"

if ! docker image inspect "${NEW_REF}" >/dev/null 2>&1; then
  RESOLVED_REF="$("${COMPOSE[@]}" images --format '{{.Repository}}:{{.Tag}}' "${SERVICE}" 2>/dev/null | grep -v '<none>' | head -n1 || true)"
  if [ -z "${RESOLVED_REF}" ] || ! docker image inspect "${RESOLVED_REF}" >/dev/null 2>&1; then
    RESOLVED_REF="$(docker image ls --filter "label=com.docker.compose.service=${SERVICE}" --format '{{.Repository}}:{{.Tag}}' | grep -v '<none>' | head -n1 || true)"
  fi
  [ -n "${RESOLVED_REF}" ] && docker image inspect "${RESOLVED_REF}" >/dev/null 2>&1 \
    || fail "Could not resolve a valid built image for service '${SERVICE}'"
  if [ "${RESOLVED_REF}" != "${NEW_REF}" ]; then
    docker tag "${RESOLVED_REF}" "${NEW_REF}"
  fi
fi

# 3. Rolling recreate with health gate
log "Deploying ${NEW_REF}..."
if ! APP_IMAGE="${NEW_REF}" APP_VERSION="${VERSION}" "${COMPOSE[@]}" up -d --no-deps --force-recreate "${SERVICE}"; then
  rollback
  exit 1
fi

if ! wait_for_health "${VERSION}"; then
  log "Health gate failed for ${NEW_REF}."
  "${COMPOSE[@]}" logs --tail=40 "${SERVICE}" >&2 || true
  rollback
  exit 1
fi

# 4. Optional post-deploy verification hook
if [ "${RUN_VERIFY:-0}" = "1" ] && [ -x "./scripts/verify.sh" ]; then
  log "Running post-deploy verification..."
  if ! COMPOSE_PROJECT="${COMPOSE_PROJECT}" COMPOSE_FILE="${COMPOSE_FILE}" ./scripts/verify.sh; then
    log "Post-deploy verification failed."
    rollback
    exit 1
  fi
fi

log "Deployment of ${NEW_REF} complete."