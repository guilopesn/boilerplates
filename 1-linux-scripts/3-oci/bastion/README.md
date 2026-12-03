# Connect OCI Bastion

Opens an SSH tunnel from this machine to a private OCI IP/port through the OCI Bastion

## How it works

1. Looks for an `ACTIVE` bastion session that already points to the same target IP and port, so a new session is not created on every run.
2. When there is none, creates a port forwarding session and waits for it to become `ACTIVE`.
3. Starts `ssh -L` in the background, prints `Connected` and blocks until the tunnel drops (or `Ctrl+C`).

The `Connected` line and the `Error while connecting` messages are parsed by [oke-generate-kube-token.sh](../oke/README.md), so they are always printed. The progress messages are only shown with `-v`/`--verbose`.

## Usage

```bash
./connect-oci-bastion.sh --bastion-id <ocid> --target-ip <ip> --target-port <port> [options]
```

## Options

### OCI options

| Option | Description | Default |
|---|---|---|
| `--profile <profile>` | Profile of the oci CLI config file used by every oci call | `DEFAULT` or `$OCI_CLI_PROFILE` |
| `--region <region>` | Region where the bastion lives; also used to derive its SSH endpoint | `sa-saopaulo-1` |

### Bastion options

| Option | Description | Default |
|---|---|---|
| `--bastion-id <ocid>` | OCID of the OCI Bastion the session is created in (Identity & Security > Bastion) | Required |
| `--bastion-host <host>` | SSH endpoint of the bastion | `host.bastion.<region>.oci.oraclecloud.com` |
| `--ssh-public-key <file>` | Public key registered in the bastion session | `~/.ssh/id_rsa.pub` |
| `--ssh-private-key <file>` | Private key ssh uses to authenticate in the session | `~/.ssh/id_rsa` |
| `--target-ip <ip>` | Private IP (inside the VCN) to be exposed on this machine | Required |
| `--target-port <port>` | Private port (inside the VCN) to be exposed on this machine | Required |
| `--local-ip <ip>` | Local IP where `ssh -L` listens; keeping the target IP keeps certificates issued for it valid | `--target-ip` |
| `--local-port <port>` | Local port where `ssh -L` listens | `--target-port` |

### Script options

| Option | Description |
|---|---|
| `-v`, `--verbose` | Shows the progress of every step on stderr; errors and `Connected` are always shown |
| `-h`, `--help` | Shows the help and exits |

## Examples

Exposes a private Kubernetes API on the same IP and port locally:

```bash
./connect-oci-bastion.sh --bastion-id ocid1.bastion... --target-ip 10.0.1.25 --target-port 6443
```

Exposes it on `127.0.0.1:16443` instead, showing the progress:

```bash
./connect-oci-bastion.sh --bastion-id ocid1.bastion... --target-ip 10.0.1.25 --target-port 6443 \
  --local-ip 127.0.0.1 --local-port 16443 -v
```

## Local IP alias

When `--local-ip` is not `127.0.0.1` (by default it is the target IP), the IP must be assigned to this machine so `ssh -L` can listen on it, as a loopback alias.

On macOS:

```bash
sudo ifconfig lo0 alias 10.0.1.25 up

# To remove it
sudo ifconfig lo0 -alias 10.0.1.25
```

On Linux:

```bash
sudo ip addr add 10.0.1.25/32 dev lo

# To remove it
sudo ip addr del 10.0.1.25/32 dev lo
```

The alias does not survive a reboot.

## Exit codes

| Code | Meaning |
|---|---|
| `0` | The tunnel was closed normally |
| `1` | A required tool is missing or the bastion session could not be used |
| `2` | Invalid usage (unknown option, missing value or missing required option) |
| `130` / `143` | Interrupted by `Ctrl+C` (INT) / stopped by `kill` (TERM) |
| Other | Exit code of `ssh` when the tunnel fails |

## Requirements

- [OCI CLI](https://docs.oracle.com/en-us/iaas/Content/API/SDKDocs/cliinstall.htm), configured with access to the bastion
- `jq`
- `ssh`
