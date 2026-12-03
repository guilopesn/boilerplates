# Connect AWS Bastion

Opens an SSH tunnel from this machine to a private AWS IP/port through a bastion EC2 instance, using AWS Systems Manager (SSM) as transport

## How it works

The bastion needs no public IP and no inbound port 22: ssh runs on top of an SSM session (`AWS-StartSSHSession`), and the public key is pushed on demand with EC2 Instance Connect (valid for 60s, only to authenticate this ssh).

1. Finds the bastion instance, by `--bastion-id` or by its `Name` tag (`--bastion-name`).
2. When the instance is stopped, starts it and waits for it to be running and registered in SSM.
3. Pushes the public key with EC2 Instance Connect.
4. Starts `ssh -L` in the background, prints `Connected` and blocks until the tunnel drops (or `Ctrl+C`).

The `Connected` line and the `Error while connecting` messages follow the same contract as [connect-oci-bastion.sh](../../3-oci/bastion/README.md), so they are always printed and wrappers such as [ake-generate-kube-token.sh](../ake/README.md) can parse them. The progress messages are only shown with `-v`/`--verbose`.

## Usage

```bash
./connect-aws-bastion.sh --target-ip <ip> --target-port <port> [options]
```

## Options

### AWS options

| Option | Description | Default |
|---|---|---|
| `--profile <profile>` | Profile of the aws CLI config used by every aws call and by the SSM session | `default` or `$AWS_PROFILE` |
| `--region <region>` | Region where the bastion instance lives | `us-east-1` |

### Bastion options

| Option | Description | Default |
|---|---|---|
| `--bastion-id <id>` | Id of the bastion EC2 instance | Looked up by `--bastion-name` |
| `--bastion-name <name>` | Value of the `Name` tag used to look up the bastion instance when `--bastion-id` is omitted | `bastion` |
| `--bastion-user <user>` | OS user of the bastion that receives the SSH key (`ec2-user` on Amazon Linux, `ubuntu` on Ubuntu) | `ec2-user` |
| `--ssh-public-key <file>` | Public key pushed to the bastion with EC2 Instance Connect | `~/.ssh/id_rsa.pub` |
| `--ssh-private-key <file>` | Private key ssh uses to authenticate in the bastion | `~/.ssh/id_rsa` |
| `--target-ip <ip>` | Private IP (inside the VPC) to be exposed on this machine | Required |
| `--target-port <port>` | Private port (inside the VPC) to be exposed on this machine | Required |
| `--local-ip <ip>` | Local IP where `ssh -L` listens; keeping the target IP keeps certificates issued for it valid | `--target-ip` |
| `--local-port <port>` | Local port where `ssh -L` listens | `--target-port` |

### Script options

| Option | Description |
|---|---|
| `-v`, `--verbose` | Shows the progress of every step on stderr; errors and `Connected` are always shown |
| `-h`, `--help` | Shows the help and exits |

## Examples

Exposes a private database on the same IP and port locally, finding the bastion by the `bastion` Name tag:

```bash
./connect-aws-bastion.sh --target-ip 10.0.1.25 --target-port 5432
```

Uses another profile and a known instance, exposing it on `127.0.0.1:15432` and showing the progress:

```bash
./connect-aws-bastion.sh --profile prd --bastion-id i-0123456789abcdef0 \
  --target-ip 10.0.1.25 --target-port 5432 --local-ip 127.0.0.1 --local-port 15432 -v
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
| `1` | A required tool is missing, the bastion instance was not found or the SSH key could not be pushed |
| `2` | Invalid usage (unknown option, missing value or missing required option) |
| `130` / `143` | Interrupted by `Ctrl+C` (INT) / stopped by `kill` (TERM) |
| Other | Exit code of `ssh` when the tunnel fails |

## Requirements

- Local:
  - [AWS CLI v2](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html), configured with access to the bastion
  - [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html)
  - `ssh`
- Bastion instance:
  - SSM agent and EC2 Instance Connect (both preinstalled on Amazon Linux 2023)
  - An instance profile with the `AmazonSSMManagedInstanceCore` policy
