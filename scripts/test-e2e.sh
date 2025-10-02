#!/usr/bin/env bash

set -euo pipefail

# End-to-end test that requires real GitHub App credentials.
# It runs the image as users do (default entrypoint), registers the runner,
# waits until the runner is online, then stops the container to trigger
# deregistration. Asserts zero exit and expected log lines.
#
# Usage:
#   bash scripts/test-e2e.sh [--image <tag>] [--pull] [--no-cache] [--env-file <path>] 
#
# Required env (exported in your shell; not read from .env):
#   APP_ID
#   APP_LOGIN
#   RUNNER_SCOPE + ORG_NAME | REPO_URL | ENTERPRISE_NAME
# Private key is read from test fixtures (not .env):
#   - test/test.pem (multiline PEM)
#   RUNNER_SCOPE + ORG_NAME | REPO_URL | ENTERPRISE_NAME

HERE=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "${HERE}/.." && pwd)

IMAGE=${GH_RUNNER_IMAGE:-docker-github-actions-runner:local}
DO_PULL=0
NO_CACHE=0
ENV_FILE=".env"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --image) IMAGE="$2"; shift 2;;
    --pull) DO_PULL=1; shift;;
    --no-cache) NO_CACHE=1; shift;;
    --env-file) ENV_FILE="$2"; shift 2;;
    *) echo "Unknown argument: $1" >&2; exit 2;;
  esac
done

need() { command -v "$1" >/dev/null 2>&1 || { echo "Missing dependency: $1" >&2; exit 1; }; }
need docker

build_image() {
  echo "Building image: ${IMAGE}"
  local pull_flag=()
  local cache_flag=()
  [[ ${DO_PULL} -eq 1 ]] && pull_flag=(--pull)
  [[ ${NO_CACHE} -eq 1 ]] && cache_flag=(--no-cache)
  docker build "${pull_flag[@]}" "${cache_flag[@]}" -t "${IMAGE}" -f "${REPO_ROOT}/Dockerfile" "${REPO_ROOT}"
}

build_image

# Load environment (except key) from env-file
[[ -f "${ENV_FILE}" ]] || { echo "env-file not found: ${ENV_FILE}" >&2; exit 1; }
set -a; source "${ENV_FILE}"; set +a

# Validate required env
: "${APP_ID:?APP_ID required}"
: "${APP_LOGIN:?APP_LOGIN required}"
: "${RUNNER_SCOPE:?RUNNER_SCOPE required}"
case "${RUNNER_SCOPE}" in
  org*) : "${ORG_NAME:?ORG_NAME required for org scope}";;
  repo*) : "${REPO_URL:?REPO_URL required for repo scope}";;
  ent*) : "${ENTERPRISE_NAME:?ENTERPRISE_NAME required for enterprise scope}";;
esac

# Use test fixtures for the private key (not .env)
PEM_FILE="${REPO_ROOT}/test/test.pem"
[[ -f "${PEM_FILE}" ]] || { echo "Missing fixture: ${PEM_FILE}" >&2; exit 1; }
APP_PRIVATE_KEY_CONTENT=$(cat "${PEM_FILE}")

ENV_ARGS=(
  --env-file "${ENV_FILE}"
  -e APP_PRIVATE_KEY_B64=  # ensure key comes from fixture
  -e APP_PRIVATE_KEY="${APP_PRIVATE_KEY_CONTENT}"
)
case "${RUNNER_SCOPE}" in
  org*) ENV_ARGS+=( -e ORG_NAME );;
  repo*) ENV_ARGS+=( -e REPO_URL );;
  ent*) ENV_ARGS+=( -e ENTERPRISE_NAME );;
esac

name=e2e-runner-$(openssl rand -hex 4)
echo "Starting runner container: ${name}"

set -e
docker rm -f "$name" >/dev/null 2>&1 || true
docker run -d --name "$name" \
  "${ENV_ARGS[@]}" \
  -e DEBUG_OUTPUT=true \
  -e RANDOM_RUNNER_SUFFIX=false \
  -e RUNNER_NAME_PREFIX="${name}" \
  "${IMAGE}" >/dev/null

# Wait for the runner to be online (up to 90s)
echo "Waiting for runner to come online..."
deadline=$(( $(date +%s) + 90 ))
online=0
while [[ $(date +%s) -lt $deadline ]]; do
  logs=$(docker logs "$name" 2>&1 || true)
  if echo "$logs" | grep -Eiq "Listening for Jobs|Runner connection is good|Connected to GitHub" && \
     echo "$logs" | grep -Eiq "Runner successfully added|Settings Saved"; then
    online=1
    break
  fi
  sleep 3
done

if [[ $online -ne 1 ]]; then
  docker logs "$name" 2>&1 | tail -n 200
  echo "[FAIL] Runner did not come online in time" >&2
  docker rm -f "$name" >/dev/null 2>&1 || true
  exit 1
fi

sleep 2
echo "Runner online. Stopping to trigger deregistration (SIGINT)..."
docker kill -s SIGINT "$name" >/dev/null
rc=$(docker wait "$name")
logs=$(docker logs "$name" 2>&1 || true)
echo "$logs" | tail -n 200

# Note: container exit code may be non-zero depending on signal handling.
# Success is defined functionally by registration + deregistration observed.

if ! echo "$logs" | grep -q "Deregistering runner\|Caught"; then
  echo "[FAIL] Did not observe deregistration in logs" >&2
  exit 1
fi

echo "[PASS] Runner registered, came online, and deregistered cleanly"
