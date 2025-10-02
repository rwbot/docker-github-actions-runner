#!/bin/bash
#
# Request an ACCESS_TOKEN to be used by a GitHub APP
# Environment variable that need to be set up:
# * APP_ID, the GitHub's app ID
# * APP_PRIVATE_KEY, the content of the GitHub app's private key in PEM format.
#     Alternatively, set APP_PRIVATE_KEY_B64 to the base64-encoded PEM content.
# * APP_LOGIN, the login name used to install GitHub's app
#
# https://github.com/orgs/community/discussions/24743#discussioncomment-3245300
#

set -o pipefail

_GITHUB_HOST=${GITHUB_HOST:="github.com"}

# If URL is not github.com then use the enterprise api endpoint
if [[ ${GITHUB_HOST} = "github.com" ]]; then
  URI="https://api.${_GITHUB_HOST}"
else
  URI="https://${_GITHUB_HOST}/api/v3"
fi

API_VERSION=v3
API_HEADER="Accept: application/vnd.github.${API_VERSION}+json"
CONTENT_LENGTH_HEADER="Content-Length: 0"
APP_INSTALLATIONS_URI="${URI}/app/installations"

# Determine which private key to use and materialize it to a temp file
# Accept GH_APP_PRIVATE_KEY_B64 as a backward-compatible alias
if [[ -z "${APP_PRIVATE_KEY_B64}" && -n "${GH_APP_PRIVATE_KEY_B64}" ]]; then
    APP_PRIVATE_KEY_B64="${GH_APP_PRIVATE_KEY_B64}"
fi

CLEANUP_FILES=()
cleanup() {
  for f in "${CLEANUP_FILES[@]}"; do
    [ -n "$f" ] && [ -f "$f" ] && rm -f "$f"
  done
}
trap cleanup EXIT

# Create a temp file for the incoming key
_tmp_in=$(mktemp)
CLEANUP_FILES+=("${_tmp_in}")

# Robust base64 decode helper (prefers coreutils base64, falls back to OpenSSL)
decode_b64_to_file() {
  # $1: base64 string, $2: dest file
  if command -v base64 >/dev/null 2>&1; then
    if printf '%s' "$1" | base64 -d >"$2" 2>/dev/null; then return 0; fi
    # macOS compatibility (-D)
    if printf '%s' "$1" | base64 -D >"$2" 2>/dev/null; then return 0; fi
  fi
  if command -v openssl >/dev/null 2>&1; then
    if printf '%s' "$1" | openssl enc -d -base64 >"$2" 2>/dev/null; then return 0; fi
    if printf '%s' "$1" | openssl base64 -d >"$2" 2>/dev/null; then return 0; fi
  fi
  return 1
}

if [[ -n "${APP_PRIVATE_KEY_B64}" ]]; then
    # Decode base64 into temp file (accept both standard and URL-safe by normalizing -_/ to +/)
    # Normalize URL-safe base64 to standard base64 without using tr (busybox compat)
    _b64_norm="${APP_PRIVATE_KEY_B64//-/+}"
    _b64_norm="${_b64_norm//_//}"
    # Add padding if missing (base64 length must be multiple of 4)
    _len=${#_b64_norm}
    _rem=$((_len % 4))
    if [ ${_rem} -ne 0 ]; then
      _pad=$((4 - _rem))
      while [ ${_pad} -gt 0 ]; do _b64_norm="${_b64_norm}="; _pad=$((_pad - 1)); done
    fi
    if ! decode_b64_to_file "${_b64_norm}" "${_tmp_in}"; then
        echo "ERROR: Failed to decode APP_PRIVATE_KEY_B64" >&2
        exit 1
    fi
elif [[ -n "${APP_PRIVATE_KEY}" ]]; then
    # Write literal PEM
    printf '%s' "${APP_PRIVATE_KEY}" >"${_tmp_in}"
else
    echo "ERROR: No app private key provided. Set APP_PRIVATE_KEY_B64 (or GH_APP_PRIVATE_KEY_B64) or APP_PRIVATE_KEY." >&2
    exit 1
fi

# Normalize PEM content in file: strip CR, trim trailing spaces, ensure newline at EOF
tr -d '\r' <"${_tmp_in}" | sed -E 's/[[:space:]]+$//' >"${_tmp_in}.norm" && mv "${_tmp_in}.norm" "${_tmp_in}"
if [ "$(tail -c1 "${_tmp_in}" | wc -c | tr -d ' ')" != "0" ]; then printf '\n' >>"${_tmp_in}"; fi

# Strip UTF-8 BOM if present
if [ "$(head -c3 "${_tmp_in}" | od -An -t x1 | tr -d ' \n')" = "efbbbf" ]; then
  tail -c +4 "${_tmp_in}" >"${_tmp_in}.nobom" && mv "${_tmp_in}.nobom" "${_tmp_in}"
fi

# If PEM header missing, try common recoveries
if ! grep -q "^-\{5\}BEGIN " "${_tmp_in}"; then
  # 1) Replace literal \n with real newlines
  sed 's/\\n/\n/g' "${_tmp_in}" >"${_tmp_in}.fix1" && mv "${_tmp_in}.fix1" "${_tmp_in}"
fi
if ! grep -q "^-\{5\}BEGIN " "${_tmp_in}"; then
  # 2) Attempt base64 re-decode if content itself looks base64
  if tr -d '\n' <"${_tmp_in}" | grep -Eq '^[A-Za-z0-9+/=]+$'; then
    tr -d '\n' <"${_tmp_in}" | openssl base64 -d >"${_tmp_in}.fix2" 2>/dev/null && mv "${_tmp_in}.fix2" "${_tmp_in}"
  fi
fi

# Normalize to PKCS#8 into EFFECTIVE_APP_PRIVATE_KEY_FILE
_tmp_norm=$(mktemp)
CLEANUP_FILES+=("${_tmp_norm}")
if openssl pkey -in "${_tmp_in}" -out "${_tmp_norm}" >/dev/null 2>&1; then
  :
elif openssl pkcs8 -topk8 -nocrypt -in "${_tmp_in}" -out "${_tmp_norm}" >/dev/null 2>&1; then
  :
elif openssl pkey -inform DER -in "${_tmp_in}" -out "${_tmp_norm}" >/dev/null 2>&1; then
  :
else
  # Fallback to original
  cp -f "${_tmp_in}" "${_tmp_norm}"
fi

# Validate the final key parses
if ! openssl pkey -in "${_tmp_norm}" -noout >/dev/null 2>&1; then
  echo "ERROR: Provided key is not a valid PEM after normalization" >&2
  exit 1
fi

EFFECTIVE_APP_PRIVATE_KEY_FILE="${_tmp_norm}"

# JWT parameters based off
# https://docs.github.com/en/developers/apps/building-github-apps/authenticating-with-github-apps#authenticating-as-a-github-app
#
# JWT token issuance and expiration parameters
JWT_IAT_DRIFT=60
JWT_EXP_DELTA=600

JWT_JOSE_HEADER='{
    "alg": "RS256",
    "typ": "JWT"
}'


build_jwt_payload() {
    now=$(date +%s)
    iat=$((now - JWT_IAT_DRIFT))
    jq -c \
        --arg iat_str "${iat}" \
        --arg exp_delta_str "${JWT_EXP_DELTA}" \
        --arg app_id_str "${APP_ID}" \
    '
        ($iat_str | tonumber) as $iat
        | ($exp_delta_str | tonumber) as $exp_delta
        | ($app_id_str | tonumber) as $app_id
        | .iat = $iat
        | .exp = ($iat + $exp_delta)
        | .iss = $app_id
    ' <<< "{}" | tr -d '\n'
}

base64url() {
    base64 | tr '+/' '-_' | tr -d '=\n'
}

rs256_sign() {
    # $1: path to PEM file
    openssl dgst -binary -sha256 -sign "$1"
}

request_access_token() {
    jwt_payload=$(build_jwt_payload)
    encoded_jwt_parts=$(base64url <<<"${JWT_JOSE_HEADER}").$(base64url <<<"${jwt_payload}")
    encoded_mac=$(echo -n "${encoded_jwt_parts}" | rs256_sign "${EFFECTIVE_APP_PRIVATE_KEY_FILE}" | base64url)
    generated_jwt="${encoded_jwt_parts}.${encoded_mac}"

    auth_header="Authorization: Bearer ${generated_jwt}"

    app_installations_response=$(curl -sX GET \
        -H "${auth_header}" \
        -H "${API_HEADER}" \
        "${APP_INSTALLATIONS_URI}" \
    )
    access_token_url=$(echo "${app_installations_response}" | jq --raw-output '.[] | select (.account.login == "'"${APP_LOGIN}"'" and .app_id  == '"${APP_ID}"') .access_tokens_url')
    curl -sX POST \
        -H "${CONTENT_LENGTH_HEADER}" \
        -H "${auth_header}" \
        -H "${API_HEADER}" \
        "${access_token_url}" | \
        jq --raw-output .token
}

request_access_token
