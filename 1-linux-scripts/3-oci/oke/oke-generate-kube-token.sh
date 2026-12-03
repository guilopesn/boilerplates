#!/usr/bin/env bash
#
# Generates a kubectl token for the OKE (OCI) cluster and prints an ExecCredential
# (client.authentication.k8s.io/v1beta1) ready to be used by kubectl.
#
# Without --bastion, the oci CLI calls the cluster directly, which works when
# the Kubernetes API endpoint is reachable from this machine (public endpoint,
# VPN, etc.).
#
# With --bastion, it first makes sure the OCI Bastion tunnel to the private
# Kubernetes API is up: runs connect-oci-bastion in the background and waits
# for its "Connected" log.
#
# Usage:
#   ./oke-generate-kube-token.sh --cluster-id <ocid> [options]
#   ./oke-generate-kube-token.sh --cluster-id <ocid> --bastion --bastion-id <ocid> --target-ip <ip> [options]
#
# OCI options:
#   --profile <profile>       Profile of the oci CLI config file used by every oci
#                             call. Default: DEFAULT or $OCI_CLI_PROFILE.
#   --region <region>         Region where the cluster (and the bastion) live.
#                             Default: sa-saopaulo-1.
#   --cluster-id <ocid>       OCID of the OKE cluster the token is generated for
#                             (Developer Services > Kubernetes Clusters). Required.
#
# Bastion options (all but --bastion are only accepted together with --bastion):
#   --bastion                 Reaches the private Kubernetes API through an OCI
#                             Bastion tunnel opened by connect-oci-bastion.
#   --bastion-id <ocid>       OCID of the OCI Bastion used to reach the private
#                             Kubernetes API (Identity & Security > Bastion). Required.
#   --bastion-host <host>     SSH endpoint of the bastion. Default: the one
#                             connect-oci-bastion derives from the region.
#   --ssh-public-key <file>   Public key registered in the bastion session.
#                             Default: connect-oci-bastion's (~/.ssh/id_rsa.pub).
#   --ssh-private-key <file>  Private key ssh uses to open the tunnel.
#                             Default: connect-oci-bastion's (~/.ssh/id_rsa).
#   --target-ip <ip>          Private IP of the cluster's Kubernetes API endpoint;
#                             the tunnel listens on this same IP locally. Required.
#   --target-port <port>      Port of the cluster's Kubernetes API endpoint.
#                             Default: 6443.
#   --bastion-cmd <file>      Path of the connect-oci-bastion script that opens
#                             the tunnel. Default: ~/Scripts/connect-oci-bastion.
#   --timeout <seconds>       Maximum time to wait for the tunnel to print
#                             "Connected" before giving up. Default: 180.
#   --bastion-state-dir <dir> Directory for the tunnel log and PID file.
#                             Default: ~/.oci/bastion.
#
# Script options:
#   --token-cache-dir <dir>   Directory where the last generated token of each
#                             cluster is cached (kube-token-<cluster-id suffix>.json).
#                             Default: ~/.oci/oke.
#   --token-skew <seconds>    Safety margin before the token expiration; a cached
#                             token closer than this to expiring is renewed.
#                             Default: 60.
#   -f, --force               Ignores the cached token and always generates a
#                             new one.
#   -t, --print-token         Prints only the raw token instead of the whole
#                             ExecCredential JSON.
#   -v, --verbose             Shows the progress of every step on stderr; errors
#                             are always shown.
#   -h, --help                Shows this help and exits.
#
# Example (kubeconfig user):
#   exec:
#     apiVersion: client.authentication.k8s.io/v1beta1
#     command: /path/to/oke-generate-kube-token.sh
#     args: [--cluster-id, ocid1.cluster...]
#
# Example (kubeconfig user, through the bastion):
#   exec:
#     apiVersion: client.authentication.k8s.io/v1beta1
#     command: /path/to/oke-generate-kube-token.sh
#     args: [--cluster-id, ocid1.cluster..., --bastion, --bastion-id, ocid1.bastion..., --target-ip, 10.0.1.25]
#

set -euo pipefail

# ---------- Configuration ----------
# OCI settings
OCI_PROFILE=
OCI_REGION=sa-saopaulo-1
OCI_CLUSTER_OCID=

# Bastion settings (only used with --bastion)
BASTION_ENABLED=0
OCI_BASTION_OCID=
OCI_BASTION_HOST=
BASTION_SSH_PUBLIC_KEY=
BASTION_SSH_PRIVATE_KEY=
BASTION_TARGET_IP=
BASTION_TARGET_PORT=6443
BASTION_CMD="${HOME}/Scripts/connect-oci-bastion"
BASTION_TIMEOUT=180
BASTION_STATE_DIR="${HOME}/.oci/bastion"

# Last bastion option given; used to reject bastion options without --bastion
BASTION_OPTION_GIVEN=

# Script settings
TOKEN_CACHE_DIR="${HOME}/.oci/oke"
TOKEN_SKEW=60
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
    --profile)           OCI_PROFILE="$(value_of "$@")" ;;
    --region)            OCI_REGION="$(value_of "$@")" ;;
    --cluster-id)        OCI_CLUSTER_OCID="$(value_of "$@")" ;;
    --bastion)           BASTION_ENABLED=1; shift; continue ;;
    --bastion-id)        OCI_BASTION_OCID="$(value_of "$@")" ;;
    --bastion-host)      OCI_BASTION_HOST="$(value_of "$@")" ;;
    --ssh-public-key)    BASTION_SSH_PUBLIC_KEY="$(value_of "$@")" ;;
    --ssh-private-key)   BASTION_SSH_PRIVATE_KEY="$(value_of "$@")" ;;
    --target-ip)         BASTION_TARGET_IP="$(value_of "$@")" ;;
    --target-port)       BASTION_TARGET_PORT="$(value_of "$@")" ;;
    --bastion-cmd)       BASTION_CMD="$(value_of "$@")" ;;
    --timeout)           BASTION_TIMEOUT="$(value_of "$@")" ;;
    --bastion-state-dir) BASTION_STATE_DIR="$(value_of "$@")" ;;
    --token-cache-dir)   TOKEN_CACHE_DIR="$(value_of "$@")" ;;
    --token-skew)        TOKEN_SKEW="$(value_of "$@")" ;;
    -f|--force)          FORCE_REFRESH=1;   shift; continue ;;
    -t|--print-token)    PRINT_TOKEN=1;     shift; continue ;;
    -v|--verbose)        VERBOSE=1;         shift; continue ;;
    -h|--help)           usage; exit 0 ;;
    *)
      echo "Error: unknown option: $1 (see --help)" >&2

      exit 2
      ;;
  esac

  case "$1" in
    --bastion-id|--bastion-host|--ssh-public-key|--ssh-private-key|--target-ip|--target-port|--bastion-cmd|--timeout|--bastion-state-dir)
      BASTION_OPTION_GIVEN="$1"
      ;;
  esac

  shift 2
done

# Prints a progress message tagged with the step it comes from ($1: Bastion or
# Token), only with -v/--verbose. Always goes to stderr, so it never pollutes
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

# Rejects bastion options without --bastion, since they would be silently
# ignored and the cluster called directly
if [[ ${BASTION_ENABLED} -eq 0 && -n "${BASTION_OPTION_GIVEN}" ]]; then
  echo "Error: ${BASTION_OPTION_GIVEN} is only accepted together with --bastion (see --help)" >&2

  exit 2
fi

# Validates the required options (the bastion ones only with --bastion); exits
# with status 2 (usage error) on the first one missing
REQUIRED_OPTIONS="cluster-id"

if [[ ${BASTION_ENABLED} -eq 1 ]]; then
  REQUIRED_OPTIONS="${REQUIRED_OPTIONS} bastion-id target-ip"
fi

for opt in ${REQUIRED_OPTIONS}; do
  case "${opt}" in
    cluster-id) value="${OCI_CLUSTER_OCID}" ;;
    bastion-id) value="${OCI_BASTION_OCID}" ;;
    target-ip)  value="${BASTION_TARGET_IP}" ;;
  esac

  if [[ -z "${value}" ]]; then
    echo "Error: --${opt} is required (see --help)" >&2

    exit 2
  fi
done

# The oci CLI reads the profile from OCI_CLI_PROFILE; exporting it makes both
# the token generation below and connect-oci-bastion use the same profile
if [[ -n "${OCI_PROFILE}" ]]; then
  export OCI_CLI_PROFILE="${OCI_PROFILE}"
fi

# Tunnel log/PID files are per target, so tunnels to different clusters do not
# clash; the token cache has one file per cluster (the unique suffix of its
# OCID), with or without the bastion
BASTION_TUNNEL_LOG="${BASTION_STATE_DIR}/tunnel-${BASTION_TARGET_IP}-${BASTION_TARGET_PORT}.log"
BASTION_TUNNEL_PID="${BASTION_STATE_DIR}/tunnel-${BASTION_TARGET_IP}-${BASTION_TARGET_PORT}.pid"
TOKEN_CACHE_FILE="${TOKEN_CACHE_DIR}/kube-token-${OCI_CLUSTER_OCID##*.}.json"

# Checks that the required tools are installed before doing any work
for cmd in oci jq; do
  if ! command -v ${cmd} >/dev/null; then
    die "${cmd} not found in PATH"
  fi
done

if [[ ${BASTION_ENABLED} -eq 1 && ! -x "${BASTION_CMD}" ]]; then
  die "Bastion script not found: ${BASTION_CMD}"
fi

mkdir -p "${TOKEN_CACHE_DIR}"

if [[ ${BASTION_ENABLED} -eq 1 ]]; then
  mkdir -p "${BASTION_STATE_DIR}"
fi

# Operating system (Darwin on macOS, Linux on Linux), used by the tunnel checks
# where the tools differ between them
OS_NAME="$(uname -s)"

# ---------- 1. Bastion tunnel (only with --bastion) ----------
# Tells whether something already accepts connections on the tunnel's local
# address, i.e. the tunnel is up and working. The macOS nc takes the connection
# timeout from -G, while the Linux ones (OpenBSD nc and ncat) take it from -w
port_open() {
  if [[ "${OS_NAME}" == "Darwin" ]]; then
    nc -z -G 2 -w 2 "${BASTION_TARGET_IP}" "${BASTION_TARGET_PORT}" >/dev/null 2>&1
  else
    nc -z -w 2 "${BASTION_TARGET_IP}" "${BASTION_TARGET_PORT}" >/dev/null 2>&1
  fi
}

# Prints the PID of the tunnel started by a previous run, if it was recorded
tunnel_pid() {
  if [[ -s "${BASTION_TUNNEL_PID}" ]]; then
    cat "${BASTION_TUNNEL_PID}"
  fi
}

# Tells whether the recorded tunnel process is still running (it may be alive
# while the port is not responding yet, or anymore)
tunnel_alive() {
  local pid

  pid="$(tunnel_pid)"

  [[ -n "${pid}" ]] && kill -0 "${pid}" 2>/dev/null
}

# Starts connect-oci-bastion in the background, writing its output to the
# tunnel log and its PID to the PID file
start_tunnel() {
  : > "${BASTION_TUNNEL_LOG}"

  log Bastion "Opening tunnel to ${BASTION_TARGET_IP}:${BASTION_TARGET_PORT}..."

  local args=(
    --region      "${OCI_REGION}"
    --bastion-id  "${OCI_BASTION_OCID}"
    --target-ip   "${BASTION_TARGET_IP}"
    --target-port "${BASTION_TARGET_PORT}"
  )

  # Optional settings are forwarded only when given, so connect-oci-bastion's
  # own defaults apply otherwise
  if [[ -n "${OCI_PROFILE}" ]]; then
    args+=(--profile "${OCI_PROFILE}")
  fi

  if [[ -n "${OCI_BASTION_HOST}" ]]; then
    args+=(--bastion-host "${OCI_BASTION_HOST}")
  fi

  if [[ -n "${BASTION_SSH_PUBLIC_KEY}" ]]; then
    args+=(--ssh-public-key "${BASTION_SSH_PUBLIC_KEY}")
  fi

  if [[ -n "${BASTION_SSH_PRIVATE_KEY}" ]]; then
    args+=(--ssh-private-key "${BASTION_SSH_PRIVATE_KEY}")
  fi

  # The bastion prints its progress only with -v; wait_connected echoes it
  if [[ ${VERBOSE} -eq 1 ]]; then
    args+=(--verbose)
  fi

  # The tunnel must outlive this process (hence nohup + disown), because
  # kubectl kills the exec plugin as soon as it prints the ExecCredential
  nohup "${BASTION_CMD}" "${args[@]}" >>"${BASTION_TUNNEL_LOG}" 2>&1 </dev/null &

  echo $! > "${BASTION_TUNNEL_PID}"

  disown || true
}

# Follows the tunnel log until connect-oci-bastion prints "Connected". Fails
# when it reports an error, exits early or does not connect within --timeout
wait_connected() {
  local deadline=$(( $(date +%s) + BASTION_TIMEOUT ))
  local last=""
  local line

  while (( $(date +%s) < deadline )); do
    if grep -q '^Connected' "${BASTION_TUNNEL_LOG}" 2>/dev/null; then
      log Bastion "Connected."

      return 0
    fi

    if grep -qi 'Error while connecting' "${BASTION_TUNNEL_LOG}" 2>/dev/null; then
      die "Failed to connect to the bastion:
$(cat "${BASTION_TUNNEL_LOG}")"
    fi

    if ! tunnel_alive; then
      die "connect-oci-bastion exited before connecting:
$(cat "${BASTION_TUNNEL_LOG}")"
    fi

    # Echoes each new progress line of the bastion script (session lookup,
    # creation and activation), capitalized
    line="$(tail -n 1 "${BASTION_TUNNEL_LOG}" 2>/dev/null || true)"

    if [[ -n "${line}" && "${line}" != "${last}" ]]; then
      log Bastion "$(tr "[:lower:]" "[:upper:]" <<<"${line:0:1}")${line:1}"

      last="${line}"
    fi

    sleep 1
  done

  die "Timed out after ${BASTION_TIMEOUT}s waiting for 'Connected'. Log: ${BASTION_TUNNEL_LOG}"
}

# Tells whether the target IP is assigned to a local interface, which ssh -L
# needs in order to listen on it. Uses ip on Linux, and ifconfig on macOS (where
# an ip from iproute2mac may not support -o) and on Linux systems without ip
# (older ifconfig output reads "inet addr:<ip>")
local_ip_assigned() {
  if [[ "${OS_NAME}" != "Darwin" ]] && command -v ip >/dev/null 2>&1; then
    ip -o addr show 2>/dev/null | grep -qwF "inet ${BASTION_TARGET_IP}"
  else
    ifconfig 2>/dev/null | grep -qwF -e "inet ${BASTION_TARGET_IP}" -e "inet addr:${BASTION_TARGET_IP}"
  fi
}

# Fails with instructions to create the loopback alias when the target IP
# cannot be used locally (127.0.0.1 always can). The loopback interface and
# the commands differ: lo0 with ifconfig on macOS, lo with ip on Linux
check_local_ip() {
  local add_cmd
  local remove_cmd

  if [[ "${BASTION_TARGET_IP}" == "127.0.0.1" ]] || local_ip_assigned; then
    return 0
  fi

  if [[ "${OS_NAME}" == "Darwin" ]]; then
    add_cmd="sudo ifconfig lo0 alias ${BASTION_TARGET_IP} up"
    remove_cmd="sudo ifconfig lo0 -alias ${BASTION_TARGET_IP}"
  else
    add_cmd="sudo ip addr add ${BASTION_TARGET_IP}/32 dev lo"
    remove_cmd="sudo ip addr del ${BASTION_TARGET_IP}/32 dev lo"
  fi

  die "IP ${BASTION_TARGET_IP} is not assigned on this machine, so ssh -L
  cannot bind to it. Create the loopback alias first:
      ${add_cmd}
  (to remove it: ${remove_cmd})"
}

# Makes sure the tunnel is up: reuses a working one, restarts a stuck one or
# starts a new one and waits for it to connect
ensure_tunnel() {
  if port_open; then
    log Bastion "Tunnel already up on ${BASTION_TARGET_IP}:${BASTION_TARGET_PORT}."

    return 0
  fi

  check_local_ip

  if tunnel_alive; then
    log Bastion "Tunnel process exists but the port is not responding; restarting it."

    kill "$(tunnel_pid)" 2>/dev/null || true

    sleep 1
  fi

  start_tunnel

  wait_connected
}

if [[ ${BASTION_ENABLED} -eq 1 ]]; then
  ensure_tunnel
else
  log Bastion "No --bastion given; calling the cluster directly."
fi

# ---------- 2. Token cache ----------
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

# ---------- 3. Token generation (oci ce cluster generate-token) ----------
log Token "Generating a new token for cluster ${OCI_CLUSTER_OCID} (${OCI_REGION})..."

if ! out="$(oci ce cluster generate-token \
              --cluster-id "${OCI_CLUSTER_OCID}" \
              --region "${OCI_REGION}" 2>&1)"; then
  die "Failed to generate the token:
${out}"
fi

# The oci CLI prints pretty-printed JSON (multiple lines); jq validates it is an
# ExecCredential and compacts it to a single line
cred="$(jq -c 'select(.kind == "ExecCredential")' <<<"${out}" 2>/dev/null || true)"

if [[ -z "${cred}" ]]; then
  die "Unexpected output from the oci CLI:
${out}"
fi

if ! jq -e '.status.token // empty' >/dev/null 2>&1 <<<"${cred}"; then
  die "Response has no token:
${out}"
fi

# Saves the token readable only by the current user, since it grants access to
# the cluster
umask 077

printf '%s\n' "${cred}" > "${TOKEN_CACHE_FILE}"

chmod 600 "${TOKEN_CACHE_FILE}"

log Token "Token generated (expires at $(jq -r '.status.expirationTimestamp // "unknown"' <<<"${cred}")); cached at ${TOKEN_CACHE_FILE}."

emit "${cred}"
