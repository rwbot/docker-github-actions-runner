#!/usr/bin/env bash

set -euo pipefail

# E2E across all private key representations using your real credentials.
# Runs the image via its default entrypoint for each variant and verifies:
# - Runner connects ("Connected to GitHub" and "Runner successfully added")
# - Deregistration observed after sending SIGINT
#
# Variants exercised:
# 1) APP_PRIVATE_KEY_B64 (standard) — from provided env or .env
# 2) APP_PRIVATE_KEY (multiline PEM) — decoded from APP_PRIVATE_KEY_B64
# 3) APP_PRIVATE_KEY (single-line pasted) — PEM with spaces
# 4) APP_PRIVATE_KEY_B64 (urlsafe padded) — +/ -> -_
# 5) APP_PRIVATE_KEY_B64 (urlsafe no padding) — urlsafe with '=' stripped
#
# Usage:
#   bash scripts/test-e2e-variants.sh [--image <tag>] [--pull] [--env-file <path>]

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
[[ -f "${ENV_FILE}" ]] || { echo "env-file not found: ${ENV_FILE}" >&2; exit 1; }

build_image() {
  echo "Building image: ${IMAGE}"
  local pull_flag=()
  local cache_flag=()
  [[ ${DO_PULL} -eq 1 ]] && pull_flag=(--pull)
  [[ ${NO_CACHE} -eq 1 ]] && cache_flag=(--no-cache)
  docker build "${pull_flag[@]}" "${cache_flag[@]}" -t "${IMAGE}" -f "${REPO_ROOT}/Dockerfile" "${REPO_ROOT}"
}

build_image

load_env() {
  # Load non-key configuration from env file into current shell
  set -a; source "${ENV_FILE}"; set +a
  : "${APP_ID:?APP_ID required}"
  : "${APP_LOGIN:?APP_LOGIN required}"
  : "${RUNNER_SCOPE:?RUNNER_SCOPE required}"
  case "${RUNNER_SCOPE}" in
    org*) : "${ORG_NAME:?ORG_NAME required for org scope}";;
    repo*) : "${REPO_URL:?REPO_URL required for repo scope}";;
    ent*) : "${ENTERPRISE_NAME:?ENTERPRISE_NAME required for enterprise scope}";;
  esac
}

decode_b64() {
  # input via stdin; outputs decoded or fails
  if base64 -d 2>/dev/null; then return 0; fi
  if base64 -D 2>/dev/null; then return 0; fi
  return 1
}

mk_pasted_from_pem() {
  # $1: pem string
  printf '%s' "$1" | tr '\n' ' '
}

run_once() {
  # args: label, env array
  local label="$1"; shift
  local -a envs=("$@")
  local name="e2e-$(echo "$label" | tr -cd 'a-zA-Z0-9' | tr '[:upper:]' '[:lower:]')-$(openssl rand -hex 3)"

  echo "=== Variant: ${label} ==="
  docker rm -f "$name" >/dev/null 2>&1 || true
  docker run -d --name "$name" \
    -e DEBUG_OUTPUT=true \
    -e RANDOM_RUNNER_SUFFIX=false \
    -e RUNNER_NAME_PREFIX="${name}" \
    --env-file "${ENV_FILE}" \
    "${envs[@]}" \
    "${IMAGE}" >/dev/null

  echo "Waiting for runner to come online..."
  local deadline=$(( $(date +%s) + 90 ))
  local online=0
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
    docker logs "$name" | tail -n 200
    echo "[FAIL] ${label}: runner not online" >&2
    docker rm -f "$name" >/dev/null 2>&1 || true
    exit 1
  fi

  # Give the runner a moment to settle
  sleep 2
  echo "Stopping (SIGINT) to deregister..."
  docker kill -s SIGINT "$name" >/dev/null || true
  rc=$(docker wait "$name")
  logs=$(docker logs "$name" 2>&1 || true)
  echo "$logs" | tail -n 150
  if ! echo "$logs" | grep -q "Deregistering runner\|Caught"; then
    echo "[FAIL] ${label}: deregistration not observed" >&2
    exit 1
  fi
  echo "[PASS] ${label}"
}

main() {
  load_env

  # Base env shared across runs
  base_env=(
    -e APP_ID="${APP_ID}"
    -e APP_LOGIN="${APP_LOGIN}"
    -e RUNNER_SCOPE="${RUNNER_SCOPE}"
  )
  case "${RUNNER_SCOPE}" in
    org*) base_env+=( -e ORG_NAME="${ORG_NAME}" );;
    repo*) base_env+=( -e REPO_URL="${REPO_URL}" );;
    ent*) base_env+=( -e ENTERPRISE_NAME="${ENTERPRISE_NAME}" );;
  esac

  # Load fixtures from test/
  pem_file="${REPO_ROOT}/test/test.pem"
  b64_std_file="${REPO_ROOT}/test/base64.txt"
  b64_url_file="${REPO_ROOT}/test/base64_urlsafe.txt"
  b64_url_nopad_file="${REPO_ROOT}/test/base64_urlsafe_nopad.txt"
  pasted_file="${REPO_ROOT}/test/test_formatted_after_paste.txt"

  [[ -f "$pem_file" ]] || { echo "Missing $pem_file" >&2; exit 1; }
  [[ -f "$b64_std_file" ]] || { echo "Missing $b64_std_file" >&2; exit 1; }
  [[ -f "$b64_url_file" ]] || { echo "Missing $b64_url_file" >&2; exit 1; }
  [[ -f "$b64_url_nopad_file" ]] || { echo "Missing $b64_url_nopad_file" >&2; exit 1; }
  [[ -f "$pasted_file" ]] || { echo "Missing $pasted_file" >&2; exit 1; }

  pem=$(cat "$pem_file")
  pasted=$(cat "$pasted_file")
  b64_std=$(tr -d '\n' < "$b64_std_file")
  b64_url=$(tr -d '\n' < "$b64_url_file")
  b64_url_nopad=$(tr -d '\n' < "$b64_url_nopad_file")

  # For each variant, explicitly override both key envs so only the intended input is used
  run_once "pem-multiline" "${base_env[@]}" -e APP_PRIVATE_KEY_B64= -e APP_PRIVATE_KEY="${pem}"
  run_once "b64-standard" "${base_env[@]}" -e APP_PRIVATE_KEY= -e APP_PRIVATE_KEY_B64="${b64_std}"
  run_once "pem-pasted-single-line" "${base_env[@]}" -e APP_PRIVATE_KEY_B64= -e APP_PRIVATE_KEY="${pasted}"
  run_once "b64-urlsafe-padded" "${base_env[@]}" -e APP_PRIVATE_KEY= -e APP_PRIVATE_KEY_B64="${b64_url}"
  run_once "b64-urlsafe-nopad" "${base_env[@]}" -e APP_PRIVATE_KEY= -e APP_PRIVATE_KEY_B64="${b64_url_nopad}"

  echo "All variants passed."
}

main "$@"
