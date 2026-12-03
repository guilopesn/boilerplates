#!/usr/bin/env bash
#
# Generates a kubectl token for an EKS (AWS) cluster and prints an ExecCredential
# (client.authentication.k8s.io/v1beta1) ready to be used by kubectl.
#
# Without --bastion, the aws CLI generates the token and kubectl calls the
# cluster directly, which works when the Kubernetes API endpoint is reachable
# from this machine (public endpoint, VPN, etc.).
#
# With --bastion, it first makes sure the tunnel to the private Kubernetes API
# is up: runs connect-aws-bastion in the background and waits for its
# "Connected" log.
#
# Usage:
#   ./ake-generate-kube-token.sh --cluster-name <name> [options]
#   ./ake-generate-kube-token.sh --cluster-name <name> --bastion --target-ip <ip> [options]
#
# AWS options:
#   --profile <profile>       Profile of the aws CLI config used by every aws call
#                             and by the bastion. Default: default or $AWS_PROFILE.
#   --region <region>         Region where the cluster (and the bastion) live.
#                             Default: us-east-1.
#   --cluster-name <name>     Name of the EKS cluster the token is generated for
#                             (EKS > Clusters). Required.
#
# Bastion options (all but --bastion are only accepted together with --bastion):
#   --bastion                 Reaches the private Kubernetes API through a bastion
#                             EC2 tunnel opened by connect-aws-bastion.
#   --bastion-id <id>         Id of the bastion EC2 instance. Default: the one
#                             connect-aws-bastion looks up by --bastion-name.
#   --bastion-name <name>     Value of the Name tag used to look up the bastion
#                             instance. Default: connect-aws-bastion's (bastion).
#   --bastion-user <user>     OS user of the bastion that receives the SSH key.
#                             Default: connect-aws-bastion's (ec2-user).
#   --ssh-public-key <file>   Public key pushed to the bastion with EC2 Instance
#                             Connect. Default: connect-aws-bastion's (~/.ssh/id_rsa.pub).
#   --ssh-private-key <file>  Private key ssh uses to open the tunnel.
#                             Default: connect-aws-bastion's (~/.ssh/id_rsa).
#   --target-ip <ip>          Private IP of the cluster's Kubernetes API endpoint
#                             (one of the IPs its hostname resolves to inside the
#                             VPC); the tunnel listens on this same IP locally.
#                             Required.
#   --target-port <port>      Port of the cluster's Kubernetes API endpoint.
#                             Default: 443.
#   --bastion-cmd <file>      Path of the connect-aws-bastion script that opens
#                             the tunnel. Default: ~/Scripts/connect-aws-bastion.
#   --timeout <seconds>       Maximum time to wait for the tunnel to print
#                             "Connected" before giving up. Default: 300 (the
#                             bastion instance may need to be started).
#   --bastion-state-dir <dir> Directory for the tunnel log and PID file.
#                             Default: ~/.aws/bastion.
#
# Script options:
#   --token-cache-dir <dir>   Directory where the last generated token of each
#                             cluster is cached (kube-token-<profile>-<region>-<cluster>.json).
#                             Default: ~/.aws/eks.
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
#     command: /path/to/ake-generate-kube-token.sh
#     args: [--cluster-name, my-cluster]
#
# Example (kubeconfig user, through the bastion):
#   exec:
#     apiVersion: client.authentication.k8s.io/v1beta1
#     command: /path/to/ake-generate-kube-token.sh
#     args: [--cluster-name, my-cluster, --bastion, --target-ip, 10.0.1.25]
#
# Through the bastion, the kubeconfig cluster must point to the tunnel and keep
# validating the certificate against the endpoint hostname, since the EKS
# certificate is issued for the hostname, not for its private IPs:
#   cluster:
#     server: https://10.0.1.25
#     tls-server-name: <hostname of the cluster API server endpoint>
#

set -euo pipefail

# ---------- Configuration ----------
# AWS settings (AWS_CLI_PROFILE, not AWS_PROFILE: assigning the aws CLI's own
# variable here would wipe the profile already set in the environment)
AWS_CLI_PROFILE=
AWS_REGION=us-east-1
AWS_EKS_CLUSTER_NAME=

# Bastion settings (only used with --bastion)
BASTION_ENABLED=0
AWS_BASTION_INSTANCE_ID=
AWS_BASTION_NAME=
BASTION_OS_USER=
BASTION_SSH_PUBLIC_KEY=
BASTION_SSH_PRIVATE_KEY=
BASTION_TARGET_IP=
BASTION_TARGET_PORT=443
BASTION_CMD="${HOME}/Scripts/connect-aws-bastion"
BASTION_TIMEOUT=300
BASTION_STATE_DIR="${HOME}/.aws/bastion"

# Last bastion option given; used to reject bastion options without --bastion
BASTION_OPTION_GIVEN=

# Script settings
TOKEN_CACHE_DIR="${HOME}/.aws/eks"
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
    --profile)           AWS_CLI_PROFILE="$(value_of "$@")" ;;
    --region)            AWS_REGION="$(value_of "$@")" ;;
    --cluster-name)      AWS_EKS_CLUSTER_NAME="$(value_of "$@")" ;;
    --bastion)           BASTION_ENABLED=1; shift; continue ;;
    --bastion-id)        AWS_BASTION_INSTANCE_ID="$(value_of "$@")" ;;
    --bastion-name)      AWS_BASTION_NAME="$(value_of "$@")" ;;
    --bastion-user)      BASTION_OS_USER="$(value_of "$@")" ;;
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
    --bastion-id|--bastion-name|--bastion-user|--ssh-public-key|--ssh-private-key|--target-ip|--target-port|--bastion-cmd|--timeout|--bastion-state-dir)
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
REQUIRED_OPTIONS="cluster-name"

if [[ ${BASTION_ENABLED} -eq 1 ]]; then
  REQUIRED_OPTIONS="${REQUIRED_OPTIONS} target-ip"
fi

for opt in ${REQUIRED_OPTIONS}; do
  case "${opt}" in
    cluster-name) value="${AWS_EKS_CLUSTER_NAME}" ;;
    target-ip)    value="${BASTION_TARGET_IP}" ;;
  esac

  if [[ -z "${value}" ]]; then
    echo "Error: --${opt} is required (see --help)" >&2

    exit 2
  fi
done

# The aws CLI reads the profile from AWS_PROFILE; exporting it makes both the
# token generation below and connect-aws-bastion use the given profile
if [[ -n "${AWS_CLI_PROFILE}" ]]; then
  export AWS_PROFILE="${AWS_CLI_PROFILE}"
fi

# Tunnel log/PID files are per target, so tunnels to different clusters do not
# clash; the token cache has one file per cluster, identified by the profile
# (account), region and cluster name, with or without the bastion
BASTION_TUNNEL_LOG="${BASTION_STATE_DIR}/tunnel-${BASTION_TARGET_IP}-${BASTION_TARGET_PORT}.log"
BASTION_TUNNEL_PID="${BASTION_STATE_DIR}/tunnel-${BASTION_TARGET_IP}-${BASTION_TARGET_PORT}.pid"
TOKEN_CACHE_FILE="${TOKEN_CACHE_DIR}/kube-token-${AWS_PROFILE:-default}-${AWS_REGION}-${AWS_EKS_CLUSTER_NAME}.json"

# Checks that the required tools are installed before doing any work
for cmd in aws jq; do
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

# Starts connect-aws-bastion in the background, writing its output to the
# tunnel log and its PID to the PID file
start_tunnel() {
  : > "${BASTION_TUNNEL_LOG}"

  log Bastion "Opening tunnel to ${BASTION_TARGET_IP}:${BASTION_TARGET_PORT}..."

  local args=(
    --region      "${AWS_REGION}"
    --target-ip   "${BASTION_TARGET_IP}"
    --target-port "${BASTION_TARGET_PORT}"
  )

  # Optional settings are forwarded only when given, so connect-aws-bastion's
  # own defaults apply otherwise
  if [[ -n "${AWS_CLI_PROFILE}" ]]; then
    args+=(--profile "${AWS_CLI_PROFILE}")
  fi

  if [[ -n "${AWS_BASTION_INSTANCE_ID}" ]]; then
    args+=(--bastion-id "${AWS_BASTION_INSTANCE_ID}")
  fi

  if [[ -n "${AWS_BASTION_NAME}" ]]; then
    args+=(--bastion-name "${AWS_BASTION_NAME}")
  fi

  if [[ -n "${BASTION_OS_USER}" ]]; then
    args+=(--bastion-user "${BASTION_OS_USER}")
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

# Follows the tunnel log until connect-aws-bastion prints "Connected". Fails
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
      die "connect-aws-bastion exited before connecting:
$(cat "${BASTION_TUNNEL_LOG}")"
    fi

    # Echoes each new progress line of the bastion script (instance lookup,
    # start and SSM registration), capitalized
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

# ---------- 3. Token generation (aws eks get-token) ----------
log Token "Generating a new token for cluster ${AWS_EKS_CLUSTER_NAME} (${AWS_REGION})..."

# The aws CLI may print warnings on stderr, so stderr goes to a temporary file
# (shown only on failure) and stdout is parsed alone
err_file="$(mktemp)"

trap 'rm -f "${err_file}"' EXIT

if ! out="$(aws eks get-token \
              --cluster-name "${AWS_EKS_CLUSTER_NAME}" \
              --region "${AWS_REGION}" \
              --output json 2>"${err_file}")"; then
  die "Failed to generate the token:
$(cat "${err_file}")"
fi

# The aws CLI prints pretty-printed JSON (multiple lines); jq validates it is an
# ExecCredential and compacts it to a single line
cred="$(jq -c 'select(.kind == "ExecCredential")' <<<"${out}" 2>/dev/null || true)"

if [[ -z "${cred}" ]]; then
  die "Unexpected output from the aws CLI:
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
