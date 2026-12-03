#!/usr/bin/env bash
#
# Generates a kubectl token for a Rancher managed cluster through the Rancher
# CLI and prints an ExecCredential (client.authentication.k8s.io/v1beta1) ready
# to be used by kubectl.
#
# The Rancher CLI reads the password straight from the terminal, so the script
# answers its prompts with expect, using the password from RANCHER_PASSWORD,
# the system keychain (the macOS Keychain or, on Linux, the Secret Service
# keyring, e.g. GNOME Keyring or KWallet) or a prompt, in this order. Without
# expect, it falls back to the regular interactive login.
#
# The password is the only setting read from the environment (RANCHER_PASSWORD)
# instead of an option, since command line arguments are visible to other
# processes and kept in the shell history.
#
# Usage:
#   ./rancher-generate-kube-token.sh --server <url> --user <user> [options]
#
# Rancher options:
#   --server <url>            URL of the Rancher server the token is generated
#                             in (e.g. https://rancher.example.com). Required.
#   --user <user>             Rancher user that logs in to generate the token.
#                             Required.
#   --auth-provider <name>    Authentication provider of the user in Rancher
#                             (local, activeDirectory, openLdap, ...).
#                             Default: local.
#
# Script options:
#   --keychain-service <name> Service name of the keychain item that stores the
#                             password of --user (the item account is --user):
#                             a generic password in the macOS Keychain or a
#                             Secret Service item on Linux. Default: rancher.
#   --token-cache-dir <dir>   Directory where the last generated token of each
#                             user and server is cached
#                             (kube-token-<user>@<server host>.json).
#                             Default: ~/.rancher.
#   --token-skew <seconds>    Safety margin before the token expiration; a cached
#                             token closer than this to expiring is renewed.
#                             Default: 300.
#   -f, --force               Ignores the cached token and always generates a
#                             new one.
#   -t, --print-token         Prints only the raw token instead of the whole
#                             ExecCredential JSON.
#   -v, --verbose             Shows the progress of every step on stderr; errors
#                             are always shown.
#   -h, --help                Shows this help and exits.
#
# To store the password in the keychain once (prompts for it):
#   security add-generic-password -s rancher -a <user> -w             (macOS)
#   secret-tool store --label=Rancher service rancher account <user>  (Linux)
#
# Example (kubeconfig user):
#   exec:
#     apiVersion: client.authentication.k8s.io/v1beta1
#     command: /path/to/rancher-generate-kube-token.sh
#     args: [--server, https://rancher.example.com, --user, my-user]
#

set -euo pipefail

# ---------- Configuration ----------
# Rancher settings
RANCHER_SERVER_URL=
RANCHER_USER=
RANCHER_AUTH_PROVIDER=local

# Script settings
KEYCHAIN_SERVICE=rancher
TOKEN_CACHE_DIR="${HOME}/.rancher"
TOKEN_SKEW=300
FORCE_REFRESH=0
PRINT_TOKEN=0
VERBOSE=0

usage() {
  # Prints the header comment of this file (from line 2 up to the first blank
  # line) without the leading "# ", so the help never drifts from the docs
  sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
}

# Returns the value given to option $1 (the next argument, $2). Fails when the
# value is missing or is another option, instead of silently taking the next
# option as the value
value_of() {
  if [[ $# -lt 2 || -z "$2" || "$2" == --* ]]; then
    echo "Error: option $1 requires a value" >&2

    exit 2
  fi

  printf '%s' "$2"
}

# Parses the arguments: flags consume one argument, options consume two (the
# option and its value)
while [[ $# -gt 0 ]]; do
  case "$1" in
    --server)           RANCHER_SERVER_URL="$(value_of "$@")" ;;
    --user)             RANCHER_USER="$(value_of "$@")" ;;
    --auth-provider)    RANCHER_AUTH_PROVIDER="$(value_of "$@")" ;;
    --keychain-service) KEYCHAIN_SERVICE="$(value_of "$@")" ;;
    --token-cache-dir)  TOKEN_CACHE_DIR="$(value_of "$@")" ;;
    --token-skew)       TOKEN_SKEW="$(value_of "$@")" ;;
    -f|--force)         FORCE_REFRESH=1; shift; continue ;;
    -t|--print-token)   PRINT_TOKEN=1;   shift; continue ;;
    -v|--verbose)       VERBOSE=1;       shift; continue ;;
    -h|--help)          usage; exit 0 ;;
    *)
      echo "Error: unknown option: $1 (see --help)" >&2

      exit 2
      ;;
  esac

  shift 2
done

# Prints a progress message tagged with the step it comes from ($1: Token or
# Auth), only with -v/--verbose. Always goes to stderr, so it never pollutes
# the stdout that kubectl reads as the ExecCredential
log() {
  local tag="$1"

  shift

  if [[ ${VERBOSE} -eq 1 ]]; then
    echo "[${tag}] $*" >&2
  fi
}

# Prints an error message on stderr (always, regardless of -v) and exits with
# status 1
die() {
  echo "Error: $*" >&2

  exit 1
}

# Validates the required options; exits with status 2 (usage error) on the
# first one missing
for opt in server user; do
  case "${opt}" in
    server) value="${RANCHER_SERVER_URL}" ;;
    user)   value="${RANCHER_USER}" ;;
  esac

  if [[ -z "${value}" ]]; then
    echo "Error: --${opt} is required (see --help)" >&2

    exit 2
  fi
done

# The token cache has one file per user and server, identified by the server
# host (the URL without the scheme, with any "/" or ":" replaced)
RANCHER_SERVER_HOST="${RANCHER_SERVER_URL#*://}"
RANCHER_SERVER_HOST="${RANCHER_SERVER_HOST%/}"
RANCHER_SERVER_HOST="${RANCHER_SERVER_HOST//[\/:]/_}"
TOKEN_CACHE_FILE="${TOKEN_CACHE_DIR}/kube-token-${RANCHER_USER}@${RANCHER_SERVER_HOST}.json"

# Checks that the required tools are installed before doing any work
for cmd in rancher jq; do
  if ! command -v ${cmd} >/dev/null; then
    die "${cmd} not found in PATH"
  fi
done

mkdir -p "${TOKEN_CACHE_DIR}"

# ---------- 1. Token cache ----------
# Prints the ExecCredential JSON given in $1, or only its token with
# -t/--print-token
emit() {
  if [[ ${PRINT_TOKEN} -eq 1 ]]; then
    jq -r '.status.token' <<<"$1"
  else
    printf '%s\n' "$1"
  fi
}

# Converts an ISO 8601 UTC timestamp ($1, with or without fractional seconds)
# to epoch seconds. Tries the BSD date syntax (macOS) first, then GNU date (Linux)
epoch_of() {
  local ts="${1%%.*}"

  ts="${ts%Z}Z"

  date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "${ts}" '+%s' 2>/dev/null \
    || date -u -d "${ts}" '+%s' 2>/dev/null
}

# Reuses the cached token while it is valid for more than --token-skew seconds;
# otherwise falls through to generate a new one
if [[ ${FORCE_REFRESH} -eq 1 ]]; then
  log Token "--force given; ignoring the cache."
elif [[ ! -s "${TOKEN_CACHE_FILE}" ]]; then
  log Token "No cached token at ${TOKEN_CACHE_FILE}."
else
  exp="$(jq -r '.status.expirationTimestamp // empty' "${TOKEN_CACHE_FILE}" 2>/dev/null || true)"
  tok="$(jq -r '.status.token // empty' "${TOKEN_CACHE_FILE}" 2>/dev/null || true)"

  if [[ -n "${exp}" && -n "${tok}" ]]; then
    exp_epoch="$(epoch_of "${exp}" || true)"

    if [[ -n "${exp_epoch}" ]] && (( exp_epoch - TOKEN_SKEW > $(date -u '+%s') )); then
      log Token "Using the cached token (expires at ${exp})."

      emit "$(cat "${TOKEN_CACHE_FILE}")"

      exit 0
    fi

    log Token "Cached token expired or expires within ${TOKEN_SKEW}s (${exp})."
  else
    log Token "Cached token at ${TOKEN_CACHE_FILE} is invalid."
  fi
fi

# ---------- 2. Password ----------
# Keychain tool of this machine: security (macOS Keychain) or secret-tool
# (Secret Service keyring on Linux). Empty when there is none, so the keychain
# step is skipped
if command -v security >/dev/null 2>&1; then
  KEYCHAIN_TOOL=security
elif command -v secret-tool >/dev/null 2>&1; then
  KEYCHAIN_TOOL=secret-tool
else
  KEYCHAIN_TOOL=
fi

# Prints the password of --user stored in the keychain under --keychain-service,
# or nothing when there is no such item
keychain_password() {
  if [[ "${KEYCHAIN_TOOL}" == "security" ]]; then
    security find-generic-password \
      -s "${KEYCHAIN_SERVICE}" \
      -a "${RANCHER_USER}" \
      -w 2>/dev/null || true
  else
    secret-tool lookup \
      service "${KEYCHAIN_SERVICE}" \
      account "${RANCHER_USER}" 2>/dev/null || true
  fi
}

# Looks for the password in RANCHER_PASSWORD, then in the keychain, then
# prompts for it in the terminal
password="${RANCHER_PASSWORD:-}"

if [[ -n "${password}" ]]; then
  log Auth "Using the password from RANCHER_PASSWORD."
elif [[ -n "${KEYCHAIN_TOOL}" ]]; then
  password="$(keychain_password)"

  if [[ -n "${password}" ]]; then
    log Auth "Using the password from the keychain (${KEYCHAIN_TOOL}, service ${KEYCHAIN_SERVICE}, account ${RANCHER_USER})."
  else
    log Auth "No password in the keychain (${KEYCHAIN_TOOL}, service ${KEYCHAIN_SERVICE}, account ${RANCHER_USER})."
  fi
else
  log Auth "No keychain tool found (security or secret-tool)."
fi

if [[ -z "${password}" ]]; then
  if [[ ! -t 0 ]]; then
    die "No password (RANCHER_PASSWORD or keychain) and no terminal to prompt for it"
  fi

  read -rsp "Password for ${RANCHER_USER} (${RANCHER_AUTH_PROVIDER}): " password </dev/tty

  echo >&2
fi

if [[ -z "${password}" ]]; then
  die "Empty password"
fi

# ---------- 3. Token generation (rancher token) ----------
# Runs rancher token under expect, answering the username and password prompts
# (the CLI reads them straight from the terminal). The password goes through
# the environment, so it never shows up in the process list. Returns the exit
# status of rancher token
run_with_expect() {
  RANCHER_PW="${password}" expect -f - \
    "${RANCHER_SERVER_URL}" "${RANCHER_USER}" "${RANCHER_AUTH_PROVIDER}" <<'EXP' 2>/dev/null
log_user 1
set timeout 60
set server   [lindex $argv 0]
set user     [lindex $argv 1]
set provider [lindex $argv 2]
spawn -noecho rancher token --server $server --user $user --auth-provider $provider
expect {
  -re {Enter username.*: }  { send "$user\r"; exp_continue }
  -re {Enter password:\s*}  { send "$env(RANCHER_PW)\r"; exp_continue }
  eof
}
catch wait result
exit [lindex $result 3]
EXP
}

log Token "Generating a new token for ${RANCHER_USER} at ${RANCHER_SERVER_URL} (${RANCHER_AUTH_PROVIDER})..."

if command -v expect >/dev/null; then
  if ! out="$(run_with_expect)"; then
    die "rancher token failed:
${out}"
  fi

  log Token "Logged in through expect."
else
  # Falls back to the regular interactive login, where the CLI itself asks for
  # the password
  if [[ ! -t 0 ]]; then
    die "expect is not available and there is no interactive terminal"
  fi

  echo "Warning: 'expect' is not available, falling back to interactive mode" >&2

  out="$(rancher token \
           --server "${RANCHER_SERVER_URL}" \
           --user "${RANCHER_USER}" \
           --auth-provider "${RANCHER_AUTH_PROVIDER}" </dev/tty)"
fi

unset password RANCHER_PW

# The output has INFO and prompt lines before the JSON, so takes the last line
# that holds an ExecCredential
cred="$(printf '%s\n' "${out}" | tr -d '\r' | grep -o '{"kind":"ExecCredential".*}' | tail -n 1 || true)"

if [[ -z "${cred}" ]]; then
  die "Could not extract the ExecCredential from the rancher CLI output:
${out}"
fi

if ! jq -e '.status.token // empty' >/dev/null 2>&1 <<<"${cred}"; then
  die "Response has no token: ${cred}"
fi

# Saves the token readable only by the current user, since it grants access to
# the cluster
umask 077

printf '%s\n' "${cred}" > "${TOKEN_CACHE_FILE}"

chmod 600 "${TOKEN_CACHE_FILE}"

log Token "Token generated (expires at $(jq -r '.status.expirationTimestamp // "unknown"' <<<"${cred}")); cached at ${TOKEN_CACHE_FILE}."

emit "${cred}"
