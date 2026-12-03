#!/bin/sh
#
# Opens an SSH tunnel (port forwarding) from this machine to a private OCI
# IP/port through the OCI Bastion.
#
# Reuses an ACTIVE bastion session for the same target, if there is one;
# otherwise creates a new port forwarding session and waits for it to become
# ACTIVE. Then starts ssh -L in the background, prints "Connected" and blocks
# until the tunnel drops (or Ctrl+C).
#
# The "Connected" log and the "Error while connecting" messages are parsed by
# oke-generate-kube-token.sh: do not change these texts without updating it.
# They are always printed; the progress messages only with -v/--verbose.
#
# Usage:
#   ./connect-oci-bastion.sh --bastion-id <ocid> --target-ip <ip> --target-port <port> [options]
#
# OCI options:
#   --profile <profile>       Profile of the oci CLI config file used by every oci
#                             call. Default: DEFAULT or $OCI_CLI_PROFILE.
#   --region <region>         Region where the bastion lives; also used to derive
#                             its SSH endpoint. Default: sa-saopaulo-1.
#
# Bastion options:
#   --bastion-id <ocid>       OCID of the OCI Bastion the session is created in
#                             (Identity & Security > Bastion). Required.
#   --bastion-host <host>     SSH endpoint of the bastion.
#                             Default: host.bastion.<region>.oci.oraclecloud.com.
#   --ssh-public-key <file>   Public key registered in the bastion session.
#                             Default: ~/.ssh/id_rsa.pub.
#   --ssh-private-key <file>  Private key ssh uses to authenticate in the session.
#                             Default: ~/.ssh/id_rsa.
#   --target-ip <ip>          Private IP (inside the VCN) to be exposed on this
#                             machine. Required.
#   --target-port <port>      Private port (inside the VCN) to be exposed on this
#                             machine. Required.
#   --local-ip <ip>           Local IP where ssh -L listens; keeping the target IP
#                             keeps certificates issued for it valid.
#                             Default: --target-ip.
#   --local-port <port>       Local port where ssh -L listens.
#                             Default: --target-port.
#
# Script options:
#   -v, --verbose             Shows the progress of every step on stderr; errors
#                             and "Connected" are always shown.
#   -h, --help                Shows this help and exits.
#
# Examples:
#   ./connect-oci-bastion.sh --bastion-id ocid1.bastion... --target-ip 10.0.1.25 --target-port 6443
#   ./connect-oci-bastion.sh --bastion-id ocid1.bastion... --target-ip 10.0.1.25 --target-port 6443 \
#     --local-ip 127.0.0.1 --local-port 16443
#
# If --local-ip is not 127.0.0.1, it must exist as a loopback alias:
#   sudo ifconfig lo0 alias <local_ip> up        (macOS)
#   sudo ip addr add <local_ip>/32 dev lo        (Linux)
#

# ---------- Configuration ----------
# OCI settings
OCI_PROFILE=
OCI_REGION=sa-saopaulo-1

# Bastion settings
OCI_BASTION_OCID=
OCI_BASTION_HOST=
BASTION_SSH_PUBLIC_KEY="${HOME}/.ssh/id_rsa.pub"
BASTION_SSH_PRIVATE_KEY="${HOME}/.ssh/id_rsa"
BASTION_TARGET_IP=
BASTION_TARGET_PORT=
BASTION_LOCAL_IP=
BASTION_LOCAL_PORT=

# Type of the key registered in a new bastion session and its duration in
# seconds (10800 = 3h, the maximum allowed by OCI). Not exposed as options
OCI_BASTION_SESSION_KEY_TYPE=PUB
OCI_BASTION_SESSION_TTL=10800

# Script settings
VERBOSE=0

usage() {
  # Prints the header comment of this file (from line 2 up to the first blank
  # line) without the leading "# ", so the help never drifts from the docs
  sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
}

# Parses the arguments: flags consume one argument, options consume two (the
# option and its value). An option without a value fails instead of silently
# taking the next option as the value
while [ $# -gt 0 ]; do
  case "$1" in
    -v|--verbose|-h|--help)
      ;;
    --*)
      if [ $# -lt 2 ] || [ -z "$2" ] || [ "${2#--}" != "$2" ]; then
        echo "Error while connecting. Message: option $1 requires a value" >&2

        exit 2
      fi
      ;;
  esac

  case "$1" in
    --profile)         OCI_PROFILE=$2 ;;
    --region)          OCI_REGION=$2 ;;
    --bastion-id)      OCI_BASTION_OCID=$2 ;;
    --bastion-host)    OCI_BASTION_HOST=$2 ;;
    --ssh-public-key)  BASTION_SSH_PUBLIC_KEY=$2 ;;
    --ssh-private-key) BASTION_SSH_PRIVATE_KEY=$2 ;;
    --target-ip)       BASTION_TARGET_IP=$2 ;;
    --target-port)     BASTION_TARGET_PORT=$2 ;;
    --local-ip)        BASTION_LOCAL_IP=$2 ;;
    --local-port)      BASTION_LOCAL_PORT=$2 ;;
    -v|--verbose)      VERBOSE=1; shift; continue ;;
    -h|--help)         usage; exit 0 ;;
    *)
      echo "Error while connecting. Message: unknown option: $1 (see --help)" >&2

      exit 2
      ;;
  esac

  shift 2
done

# Prints a progress message only with -v/--verbose. Always goes to stderr, so
# stdout carries only "Connected", which wrappers parse
log() {
  if [ "${VERBOSE}" -eq 1 ]; then
    echo "$*" >&2
  fi
}

# Prints an error message on stderr (always, regardless of -v), prefixed with
# the text wrappers look for, and exits with status 1
die() {
  echo "Error while connecting. Message: $*" >&2

  exit 1
}

# Validates the required options; exits with status 2 (usage error) on the
# first one missing
for opt in bastion-id target-ip target-port; do
  case "${opt}" in
    bastion-id)  value="${OCI_BASTION_OCID}" ;;
    target-ip)   value="${BASTION_TARGET_IP}" ;;
    target-port) value="${BASTION_TARGET_PORT}" ;;
  esac

  if [ -z "${value}" ]; then
    echo "Error while connecting. Message: --${opt} is required (see --help)" >&2

    exit 2
  fi
done

# The local address defaults to the same IP/port as the target, so the
# certificates and configs (e.g. the cluster kubeconfig) issued for the private
# IP stay valid
BASTION_LOCAL_IP="${BASTION_LOCAL_IP:-${BASTION_TARGET_IP}}"
BASTION_LOCAL_PORT="${BASTION_LOCAL_PORT:-${BASTION_TARGET_PORT}}"

# The bastion SSH endpoint is regional, so it is derived from the region unless
# given explicitly
OCI_BASTION_HOST="${OCI_BASTION_HOST:-host.bastion.${OCI_REGION}.oci.oraclecloud.com}"

# The oci CLI reads the profile from OCI_CLI_PROFILE; exporting it makes every
# oci call below use the given profile
if [ -n "${OCI_PROFILE}" ]; then
  export OCI_CLI_PROFILE="${OCI_PROFILE}"
fi

# Checks that the required tools are installed before doing any work
for cmd in oci jq ssh; do
  if ! command -v ${cmd} >/dev/null 2>&1; then
    die "${cmd} not found in PATH"
  fi
done

# ---------- 1. Bastion session ----------
# Prints the lifecycle state (CREATING, ACTIVE, ...) of the session given in $1
session_state() {
  oci bastion session get \
    --region "${OCI_REGION}" \
    --session-id "$1" \
    | jq -r '.data."lifecycle-state"'
}

log "Looking for an existing session for ${BASTION_TARGET_IP}:${BASTION_TARGET_PORT}..."

# Looks for an ACTIVE session already pointing to the same IP and port, to avoid
# creating (and waiting to activate) a new session on every run
OCI_BASTION_SESSION_ID=$(oci bastion session list \
                           --region "${OCI_REGION}" \
                           --bastion-id "${OCI_BASTION_OCID}" \
                           --all \
                         | jq -r --arg ip "${BASTION_TARGET_IP}" --arg port "${BASTION_TARGET_PORT}" '
                             [ .data[]
                               | select(."lifecycle-state" == "ACTIVE")
                               | select(."target-resource-details"."target-resource-private-ip-address" == $ip)
                               | select((."target-resource-details"."target-resource-port" | tostring) == $port)
                             ] | first | .id // empty')

if [ -n "${OCI_BASTION_SESSION_ID}" ]; then
  log "Existing session found! Connecting..."
else
  log "No existing session found. Creating a new one..."

  OCI_BASTION_SESSION_ID=$(oci bastion session create-port-forwarding \
                             --region "${OCI_REGION}" \
                             --bastion-id "${OCI_BASTION_OCID}" \
                             --key-type "${OCI_BASTION_SESSION_KEY_TYPE}" \
                             --session-ttl "${OCI_BASTION_SESSION_TTL}" \
                             --ssh-public-key-file "${BASTION_SSH_PUBLIC_KEY}" \
                             --target-private-ip "${BASTION_TARGET_IP}" \
                             --target-port "${BASTION_TARGET_PORT}" \
                           | jq -r '.data.id')

  log "Session created! Waiting to be activated..."

  # The session starts as CREATING; the bastion only accepts ssh once it is
  # ACTIVE
  while [ "$(session_state "${OCI_BASTION_SESSION_ID}")" != "ACTIVE" ]; do
    log "Session not activated yet. Waiting..."

    sleep 5
  done

  log "Session activated. Connecting..."

  # Extra margin: right after becoming ACTIVE the bastion may still refuse ssh
  sleep 5
fi

# ---------- 2. SSH tunnel ----------
# The ssh stderr goes to a temporary file, shown only when the tunnel fails
SSH_ERROR_FILE=$(mktemp)
SSH_PID=

# Stops ssh (if still alive) and deletes the temporary file
cleanup() {
  if [ -n "${SSH_PID}" ] && kill -0 "${SSH_PID}" 2>/dev/null; then
    kill -TERM "${SSH_PID}" 2>/dev/null

    wait "${SSH_PID}" 2>/dev/null
  fi

  rm -f "${SSH_ERROR_FILE}"
}

# Ensures the cleanup on any exit; INT (Ctrl+C) and TERM (kill, used by
# oke-generate-kube-token.sh when restarting the tunnel) exit with 128+signal
trap 'cleanup' EXIT
trap 'log ""; log "Disconnecting..."; cleanup; trap - INT; exit 130' INT
trap 'cleanup; exit 143' TERM

# Opens the tunnel in the background:
#   -N: Port forwarding only, no remote shell
#   ExitOnForwardFailure: Aborts if the local port cannot be opened (e.g. port
#     already in use or local IP not assigned)
#   -vvvvv: Maximum debug, written to SSH_ERROR_FILE to diagnose failures
#   The ssh user is the bastion session id itself
ssh -i "${BASTION_SSH_PRIVATE_KEY}" -N -o ExitOnForwardFailure=yes \
    -L "${BASTION_LOCAL_IP}:${BASTION_LOCAL_PORT}:${BASTION_TARGET_IP}:${BASTION_TARGET_PORT}" \
    -p 22 "${OCI_BASTION_SESSION_ID}@${OCI_BASTION_HOST}" 2>"${SSH_ERROR_FILE}" -vvvvv &

SSH_PID=$!

# If ssh is still alive after 5s, the tunnel is considered established
sleep 5

if kill -0 "${SSH_PID}" 2>/dev/null; then
  echo "Connected"
fi

# Blocks until the tunnel drops; this process must stay alive for the tunnel to
# exist
wait "${SSH_PID}"

SSH_STATUS=$?

if [ "${SSH_STATUS}" -ne 0 ] && [ -s "${SSH_ERROR_FILE}" ]; then
  echo "Error while connecting. Message: $(cat "${SSH_ERROR_FILE}")" >&2
fi

exit "${SSH_STATUS}"
