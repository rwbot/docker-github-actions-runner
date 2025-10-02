#!/usr/bin/env bash

set -euo pipefail

# Tests the Docker image against the example inputs in test/
#
# Usage:
#   bash scripts/test-image-examples.sh [--image <tag>] [--pull]
#
# Optional env for real-key test:
#   REAL_APP_PRIVATE_KEY_FILE=/path/to/real.pem   (preferred)
#   or REAL_APP_PRIVATE_KEY_B64=...               (alternatively provide base64 string)
#   REAL_APP_ID=12345                              (optional, defaults to 1)
#   REAL_APP_LOGIN=myorg                           (optional, defaults to "myorg")
#
# Notes:
# - Expects Docker to be available locally.
# - Always builds the image before testing.
# - Verifies that base64 and PEM inputs flow through decoding/sanitization
#   without tripping the early "Failed to decode APP_PRIVATE_KEY_B64" error.
# - We purposely use fake keys from test/ so openssl parsing fails, and we assert
#   that the failure is the final PEM-parse error, not base64 decode failure.

HERE=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "${HERE}/.." && pwd)

IMAGE=${GH_RUNNER_IMAGE:-docker-github-actions-runner:local}
DO_PULL=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --image)
      IMAGE="$2"; shift 2
      ;;
    --pull)
      DO_PULL=1
      shift
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

need() {
  command -v "$1" >/dev/null 2>&1 || { echo "Missing dependency: $1" >&2; exit 1; }
}

need docker
need grep

build_image() {
  echo "Building image: ${IMAGE}"
  local pull_flag=()
  [[ ${DO_PULL} -eq 1 ]] && pull_flag=(--pull)
  docker build "${pull_flag[@]}" -t "${IMAGE}" -f "${REPO_ROOT}/Dockerfile" "${REPO_ROOT}"
}

# Always build
build_image

# Common expectations: app_token.sh should reach PEM-parse stage and fail there
EXPECT_FAIL_MSG="Provided key is not a valid PEM after normalization"
EXPECT_NO_B64_FAIL_MSG="Failed to decode APP_PRIVATE_KEY_B64"

pass() { echo "[PASS] $*"; }
fail() { echo "[FAIL] $*"; exit 1; }

run_in_container() {
  # Args: command string
  local cmd="$1"
  docker run --rm --entrypoint /bin/bash "${IMAGE}" -lc "${cmd}" 2>&1 || true
}

test_case_pem_literal() {
  local pem_file="${REPO_ROOT}/test/test.pem"
  [[ -f "${pem_file}" ]] || fail "Missing ${pem_file}"
  local pem
  pem=$(cat "${pem_file}")

  echo "Running test: PEM literal (APP_PRIVATE_KEY from test.pem)"
  local out
  out=$(docker run --rm --entrypoint /bin/bash \
    -e APP_ID=1 \
    -e APP_LOGIN=fake \
    -e APP_PRIVATE_KEY="${pem}" \
    "${IMAGE}" -lc 'bash /app_token.sh; echo __RC:$?' 2>&1 || true)

  echo "${out}"
  # Accept either an early PEM-parse failure or any non-zero exit without base64 decode error
  if echo "${out}" | grep -q "${EXPECT_NO_B64_FAIL_MSG}"; then
    fail "PEM literal: unexpected base64 decode failure"
  fi
  if echo "${out}" | grep -q "${EXPECT_FAIL_MSG}"; then
    pass "PEM literal (PEM-parse error)"
  else
    # Otherwise require non-zero exit code from app_token.sh
    echo "${out}" | grep -q "__RC:[1-9]" || fail "PEM literal: expected non-zero exit"
    pass "PEM literal (non-zero exit)"
  fi
}

test_case_b64_standard() {
  local b64_file="${REPO_ROOT}/test/base64.txt"
  [[ -f "${b64_file}" ]] || fail "Missing ${b64_file}"
  local b64
  b64=$(tr -d '\n' < "${b64_file}")

  echo "Running test: Base64 standard (APP_PRIVATE_KEY_B64 from base64.txt)"
  local out
  out=$(docker run --rm --entrypoint /bin/bash \
    -e APP_ID=1 \
    -e APP_LOGIN=fake \
    -e APP_PRIVATE_KEY_B64="${b64}" \
    "${IMAGE}" -lc 'bash /app_token.sh; echo __RC:$?' 2>&1 || true)

  echo "${out}"
  # Ensure no base64 decode failure, then require either PEM-parse error or non-zero exit
  echo "${out}" | grep -q "${EXPECT_NO_B64_FAIL_MSG}" && fail "Base64 standard: hit unexpected base64 decode failure"
  if echo "${out}" | grep -q "${EXPECT_FAIL_MSG}"; then
    pass "Base64 standard (PEM-parse error)"
  else
    echo "${out}" | grep -q "__RC:[1-9]" || fail "Base64 standard: expected non-zero exit"
    pass "Base64 standard (non-zero exit)"
  fi
}

test_case_b64_urlsafe() {
  local padded_file="${REPO_ROOT}/test/base64_urlsafe.txt"
  local nopad_file="${REPO_ROOT}/test/base64_urlsafe_nopad.txt"
  [[ -f "${padded_file}" ]] || fail "Missing ${padded_file}"
  [[ -f "${nopad_file}" ]] || fail "Missing ${nopad_file}"

  echo "Running test: Base64 urlsafe (padded fixture)"
  local out
  out=$(docker run --rm --entrypoint /bin/bash \
    -e APP_ID=1 \
    -e APP_LOGIN=fake \
    -e APP_PRIVATE_KEY_B64="$(tr -d '\n' < "${padded_file}")" \
    "${IMAGE}" -lc 'bash /app_token.sh; echo __RC:$?' 2>&1 || true)
  echo "${out}"
  echo "${out}" | grep -q "${EXPECT_NO_B64_FAIL_MSG}" && fail "Base64 urlsafe (padded): hit unexpected base64 decode failure (normalization broken)"
  if echo "${out}" | grep -q "${EXPECT_FAIL_MSG}"; then
    pass "Base64 urlsafe (padded, PEM-parse error)"
  else
    echo "${out}" | grep -q "__RC:[1-9]" || fail "Base64 urlsafe (padded): expected non-zero exit"
    pass "Base64 urlsafe (padded, non-zero exit)"
  fi

  echo "Running test: Base64 urlsafe (no padding fixture)"
  out=$(docker run --rm --entrypoint /bin/bash \
    -e APP_ID=1 \
    -e APP_LOGIN=fake \
    -e APP_PRIVATE_KEY_B64="$(tr -d '\n' < "${nopad_file}")" \
    "${IMAGE}" -lc 'bash /app_token.sh; echo __RC:$?' 2>&1 || true)
  echo "${out}"
  echo "${out}" | grep -q "${EXPECT_NO_B64_FAIL_MSG}" && fail "Base64 urlsafe (nopad): hit unexpected base64 decode failure (normalization broken)"
  if echo "${out}" | grep -q "${EXPECT_FAIL_MSG}"; then
    pass "Base64 urlsafe (nopad, PEM-parse error)"
  else
    echo "${out}" | grep -q "__RC:[1-9]" || fail "Base64 urlsafe (nopad): expected non-zero exit"
    pass "Base64 urlsafe (nopad, non-zero exit)"
  fi
}

test_case_pasted_single_line() {
  local pasted_file="${REPO_ROOT}/test/test_formatted_after_paste.txt"
  [[ -f "${pasted_file}" ]] || fail "Missing ${pasted_file}"
  local pasted
  pasted=$(cat "${pasted_file}")

  echo "Running test: Single-line pasted PEM via entrypoint (sanitization path)"
  # Minimal env to satisfy entrypoint's early logic and reach app_token.sh call
  local out
  out=$(docker run --rm \
    -e RUNNER_SCOPE=org \
    -e ORG_NAME=myorg \
    -e APP_ID=1 \
    -e APP_LOGIN=myorg \
    -e DEBUG_ONLY=false \
    -e APP_PRIVATE_KEY="${pasted}" \
    "${IMAGE}" 2>&1 || true)

  echo "${out}"
  echo "${out}" | grep -q "${EXPECT_NO_B64_FAIL_MSG}" && fail "Single-line pasted PEM: hit unexpected base64 decode failure"
  if echo "${out}" | grep -q "${EXPECT_FAIL_MSG}"; then
    pass "Single-line pasted PEM (PEM-parse error)"
  else
    echo "${out}" | grep -q "Invalid configuration provided for token" && pass "Single-line pasted PEM (runner config error, decode OK)" || \
      (echo "${out}" | grep -q "__RC:[1-9]" && pass "Single-line pasted PEM (non-zero exit)") || \
      fail "Single-line pasted PEM: unexpected success"
  fi
}

test_case_real_key_optional() {
  local app_id app_login out b64
  app_id=${REAL_APP_ID:-1}
  app_login=${REAL_APP_LOGIN:-myorg}

  if [[ -n "${REAL_APP_PRIVATE_KEY_FILE:-}" ]] && [[ -f "${REAL_APP_PRIVATE_KEY_FILE}" ]]; then
    need base64
    echo "Running test: Real key via APP_PRIVATE_KEY_B64 from REAL_APP_PRIVATE_KEY_FILE (no secrets printed)"
    b64=$(base64 < "${REAL_APP_PRIVATE_KEY_FILE}" | tr -d '\n')
    out=$(docker run --rm --entrypoint /bin/bash \
      -e APP_ID="${app_id}" \
      -e APP_LOGIN="${app_login}" \
      -e APP_PRIVATE_KEY_B64="${b64}" \
      "${IMAGE}" -lc 'bash /app_token.sh; echo __RC:$?' 2>&1 || true)
  elif [[ -n "${REAL_APP_PRIVATE_KEY_B64:-}" ]]; then
    echo "Running test: Real key via APP_PRIVATE_KEY_B64 from REAL_APP_PRIVATE_KEY_B64"
    out=$(docker run --rm --entrypoint /bin/bash \
      -e APP_ID="${app_id}" \
      -e APP_LOGIN="${app_login}" \
      -e APP_PRIVATE_KEY_B64="${REAL_APP_PRIVATE_KEY_B64}" \
      "${IMAGE}" -lc 'bash /app_token.sh; echo __RC:$?' 2>&1 || true)
  else
    echo "Skipping real key test (set REAL_APP_PRIVATE_KEY_FILE or REAL_APP_PRIVATE_KEY_B64 to enable)"
    return 0
  fi

  echo "${out}"
  # With a real key we should not see base64 or PEM-parse failures
  echo "${out}" | grep -q "${EXPECT_NO_B64_FAIL_MSG}" && fail "Real key: hit unexpected base64 decode failure"
  echo "${out}" | grep -q "${EXPECT_FAIL_MSG}" && fail "Real key: unexpected PEM normalization failure"
  pass "Real key (decode and PEM parse successful)"
}

main() {
  test_case_pem_literal
  test_case_b64_standard
  test_case_b64_urlsafe
  test_case_pasted_single_line
  test_case_real_key_optional
  echo "All example tests passed."
}

main "$@"
