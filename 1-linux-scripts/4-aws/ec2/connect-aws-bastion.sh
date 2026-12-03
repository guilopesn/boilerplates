#!/bin/sh
#
# Opens an SSH tunnel (port forwarding) from this machine to a private AWS
# IP/port through a bastion EC2 instance, using AWS Systems Manager (SSM) as
# transport.
#
# The bastion needs no public IP and no inbound port 22: ssh runs on top of an
# SSM session (AWS-StartSSHSession), and the public key is pushed on demand
# with EC2 Instance Connect (valid for 60s, only to authenticate this ssh).
#
# Finds the bastion instance (by id or by Name tag); if it is stopped, starts
# it and waits for it to be running and registered in SSM. Then starts ssh -L
# in the background, prints "Connected" and blocks until the tunnel drops
# (or Ctrl+C).
#
# The "Connected" log and the "Error while connecting" messages follow the
# same contract as connect-oci-bastion.sh, so a wrapper like
# oke-generate-kube-token.sh can drive this script the same way.
# They are always printed; the progress messages only with -v/--verbose.
#
# Requirements: aws CLI v2 and session-manager-plugin installed locally; the
# bastion needs the SSM agent and EC2 Instance Connect (both preinstalled on
# Amazon Linux 2023) and an instance profile with AmazonSSMManagedInstanceCore.
#
# Usage:
#   ./connect-aws-bastion.sh --target-ip <ip> --target-port <port> [options]
#
# AWS options:
#   --profile <profile>       Profile of the aws CLI config used by every aws call
#                             and by the SSM session. Default: default or $AWS_PROFILE.
#   --region <region>         Region where the bastion instance lives.
#                             Default: us-east-1.
#
# Bastion options:
#   --bastion-id <id>         Id of the bastion EC2 instance. When omitted, the
#                             instance is looked up by --bastion-name.
#   --bastion-name <name>     Value of the Name tag used to look up the bastion
#                             instance when --bastion-id is omitted. Default: bastion.
#   --bastion-user <user>     OS user of the bastion that receives the SSH key
#                             (ec2-user on Amazon Linux, ubuntu on Ubuntu).
#                             Default: ec2-user.
#   --ssh-public-key <file>   Public key pushed to the bastion with EC2 Instance
#                             Connect. Default: ~/.ssh/id_rsa.pub.
#   --ssh-private-key <file>  Private key ssh uses to authenticate in the bastion.
#                             Default: ~/.ssh/id_rsa.
#   --target-ip <ip>          Private IP (inside the VPC) to be exposed on this
#                             machine. Required.
#   --target-port <port>      Private port (inside the VPC) to be exposed on this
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
#   ./connect-aws-bastion.sh --target-ip 10.0.1.25 --target-port 5432
#   ./connect-aws-bastion.sh --profile prd --bastion-id i-0123456789abcdef0 \
#     --target-ip 10.0.1.25 --target-port 5432 --local-ip 127.0.0.1 --local-port 15432
#
# If --local-ip is not 127.0.0.1, it must exist as a loopback alias:
#   sudo ifconfig lo0 alias <local_ip> up        (macOS)
#   sudo ip addr add <local_ip>/32 dev lo        (Linux)
#

# ---------- Configuration ----------
# AWS settings (AWS_CLI_PROFILE, not AWS_PROFILE: assigning the aws CLI's own
# variable here would wipe the profile already set in the environment)
AWS_CLI_PROFILE=
AWS_REGION=us-east-1

# Bastion settings
AWS_BASTION_INSTANCE_ID=
AWS_BASTION_NAME=bastion
BASTION_OS_USER=ec2-user
BASTION_SSH_PUBLIC_KEY="${HOME}/.ssh/id_rsa.pub"
BASTION_SSH_PRIVATE_KEY="${HOME}/.ssh/id_rsa"
BASTION_TARGET_IP=
BASTION_TARGET_PORT=
BASTION_LOCAL_IP=
BASTION_LOCAL_PORT=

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
    --profile)         AWS_CLI_PROFILE=$2 ;;
    --region)          AWS_REGION=$2 ;;
    --bastion-id)      AWS_BASTION_INSTANCE_ID=$2 ;;
    --bastion-name)    AWS_BASTION_NAME=$2 ;;
    --bastion-user)    BASTION_OS_USER=$2 ;;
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
for opt in target-ip target-port; do
  case "${opt}" in
    target-ip)   value="${BASTION_TARGET_IP}" ;;
    target-port) value="${BASTION_TARGET_PORT}" ;;
  esac

  if [ -z "${value}" ]; then
    echo "Error while connecting. Message: --${opt} is required (see --help)" >&2

    exit 2
  fi
done

# The local address defaults to the same IP/port as the target, so the
# certificates and configs issued for the private IP stay valid
BASTION_LOCAL_IP="${BASTION_LOCAL_IP:-${BASTION_TARGET_IP}}"
BASTION_LOCAL_PORT="${BASTION_LOCAL_PORT:-${BASTION_TARGET_PORT}}"

# The aws CLI reads the profile from AWS_PROFILE; exporting it makes every aws
# call below (and the ssh ProxyCommand) use the given profile
if [ -n "${AWS_CLI_PROFILE}" ]; then
  export AWS_PROFILE="${AWS_CLI_PROFILE}"
fi

# Checks that the required tools are installed before doing any work
for cmd in aws session-manager-plugin ssh; do
  if ! command -v ${cmd} >/dev/null 2>&1; then
    die "${cmd} not found in PATH"
  fi
done

# ---------- 1. Bastion instance ----------
# Prints the state (pending, running, stopping, stopped, ...) of the bastion
# instance
instance_state() {
  aws ec2 describe-instances \
    --region "${AWS_REGION}" \
    --instance-ids "${AWS_BASTION_INSTANCE_ID}" \
    --query 'Reservations[0].Instances[0].State.Name' \
    --output text
}

# Prints the SSM agent status of the bastion instance; SSM only accepts
# sessions once it reports "Online"
ssm_status() {
  aws ssm describe-instance-information \
    --region "${AWS_REGION}" \
    --filters "Key=InstanceIds,Values=${AWS_BASTION_INSTANCE_ID}" \
    --query 'InstanceInformationList[0].PingStatus' \
    --output text
}

if [ -z "${AWS_BASTION_INSTANCE_ID}" ]; then
  log "Looking for the bastion instance tagged Name=${AWS_BASTION_NAME}..."

  # Ignores terminated and shutting-down instances, and takes the first match
  AWS_BASTION_INSTANCE_ID=$(aws ec2 describe-instances \
                              --region "${AWS_REGION}" \
                              --filters "Name=tag:Name,Values=${AWS_BASTION_NAME}" \
                                        "Name=instance-state-name,Values=pending,running,stopping,stopped" \
                              --query 'Reservations[].Instances[].InstanceId | [0]' \
                              --output text)

  if [ -z "${AWS_BASTION_INSTANCE_ID}" ] || [ "${AWS_BASTION_INSTANCE_ID}" = "None" ]; then
    die "no instance found with tag Name=${AWS_BASTION_NAME}"
  fi
fi

AWS_BASTION_STATE=$(instance_state)

if [ "${AWS_BASTION_STATE}" = "running" ]; then
  log "Bastion ${AWS_BASTION_INSTANCE_ID} is running! Connecting..."
else
  log "Bastion ${AWS_BASTION_INSTANCE_ID} is ${AWS_BASTION_STATE}. Starting it..."

  # A stopping instance cannot be started yet, so waits for it to be stopped
  if [ "${AWS_BASTION_STATE}" = "stopping" ]; then
    aws ec2 wait instance-stopped \
      --region "${AWS_REGION}" \
      --instance-ids "${AWS_BASTION_INSTANCE_ID}"

    AWS_BASTION_STATE=stopped
  fi

  if [ "${AWS_BASTION_STATE}" = "stopped" ]; then
    aws ec2 start-instances \
      --region "${AWS_REGION}" \
      --instance-ids "${AWS_BASTION_INSTANCE_ID}" >/dev/null
  fi

  log "Bastion started! Waiting to be running..."

  while [ "$(instance_state)" != "running" ]; do
    log "Bastion not running yet. Waiting..."

    sleep 5
  done

  # After booting, the SSM agent takes a while to register again
  while [ "$(ssm_status)" != "Online" ]; do
    log "SSM agent not online yet. Waiting..."

    sleep 5
  done

  log "Bastion ready. Connecting..."
fi

# ---------- 2. SSH public key ----------
# EC2 Instance Connect authorizes the key for only 60s, so it is pushed right
# before ssh; once authenticated, the tunnel stays up past that window
if ! SEND_KEY_ERROR=$(aws ec2-instance-connect send-ssh-public-key \
                        --region "${AWS_REGION}" \
                        --instance-id "${AWS_BASTION_INSTANCE_ID}" \
                        --instance-os-user "${BASTION_OS_USER}" \
                        --ssh-public-key "file://${BASTION_SSH_PUBLIC_KEY}" 2>&1 >/dev/null); then
  die "${SEND_KEY_ERROR}"
fi

# ---------- 3. SSH tunnel ----------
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
# wrappers when restarting the tunnel) exit with 128+signal
trap 'cleanup' EXIT
trap 'log ""; log "Disconnecting..."; cleanup; trap - INT; exit 130' INT
trap 'cleanup; exit 143' TERM

# Opens the tunnel in the background:
#   ProxyCommand: ssh talks to the bastion through an SSM session instead of
#     TCP (%h = instance id, %p = 22)
#   -N: Port forwarding only, no remote shell
#   ExitOnForwardFailure: Aborts if the local port cannot be opened (e.g. port
#     already in use or local IP not assigned)
#   StrictHostKeyChecking=accept-new: Trusts the bastion host key on first use,
#     since ssh runs in the background with no terminal to answer the prompt
#   -vvvvv: Maximum debug, written to SSH_ERROR_FILE to diagnose failures
ssh -i "${BASTION_SSH_PRIVATE_KEY}" -N -o ExitOnForwardFailure=yes \
    -o StrictHostKeyChecking=accept-new \
    -o "ProxyCommand=aws ssm start-session --region ${AWS_REGION} --target %h --document-name AWS-StartSSHSession --parameters portNumber=%p" \
    -L "${BASTION_LOCAL_IP}:${BASTION_LOCAL_PORT}:${BASTION_TARGET_IP}:${BASTION_TARGET_PORT}" \
    -p 22 "${BASTION_OS_USER}@${AWS_BASTION_INSTANCE_ID}" 2>"${SSH_ERROR_FILE}" -vvvvv &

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
