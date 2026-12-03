# AKE Generate Kube Token

Generates a kubectl token for an EKS (AWS) cluster, optionally through a bastion EC2 tunnel

## How it works

The script prints an `ExecCredential` (`client.authentication.k8s.io/v1beta1`) ready to be used by kubectl as an exec plugin. The token comes from `aws eks get-token`. It works in two modes:

- **Direct** (default): kubectl calls the cluster directly. Use it when the Kubernetes API endpoint is reachable from this machine (public endpoint, VPN, etc.).
- **Through the bastion** (`--bastion`): before generating the token, makes sure the tunnel to the private Kubernetes API is up. It reuses a working tunnel, restarts a stuck one or starts a new one with [connect-aws-bastion.sh](../ec2/README.md) in the background, and waits for its `Connected` log.

The generated token is cached per cluster and reused while it is valid, so kubectl does not call the aws CLI on every command.

## Usage

```bash
# Direct
./ake-generate-kube-token.sh --cluster-name <name> [options]

# Through the bastion
./ake-generate-kube-token.sh --cluster-name <name> --bastion --target-ip <ip> [options]
```

## Options

### AWS options

| Option | Description | Default |
|---|---|---|
| `--profile <profile>` | Profile of the aws CLI config used by every aws call and by the bastion | `default` or `$AWS_PROFILE` |
| `--region <region>` | Region where the cluster (and the bastion) live | `us-east-1` |
| `--cluster-name <name>` | Name of the EKS cluster the token is generated for (EKS > Clusters) | Required |

### Bastion options

All but `--bastion` are only accepted together with `--bastion`.

| Option | Description | Default |
|---|---|---|
| `--bastion` | Reaches the private Kubernetes API through a bastion EC2 tunnel opened by connect-aws-bastion | Off |
| `--bastion-id <id>` | Id of the bastion EC2 instance | The one connect-aws-bastion looks up by `--bastion-name` |
| `--bastion-name <name>` | Value of the `Name` tag used to look up the bastion instance | connect-aws-bastion's (`bastion`) |
| `--bastion-user <user>` | OS user of the bastion that receives the SSH key | connect-aws-bastion's (`ec2-user`) |
| `--ssh-public-key <file>` | Public key pushed to the bastion with EC2 Instance Connect | connect-aws-bastion's (`~/.ssh/id_rsa.pub`) |
| `--ssh-private-key <file>` | Private key ssh uses to open the tunnel | connect-aws-bastion's (`~/.ssh/id_rsa`) |
| `--target-ip <ip>` | Private IP of the cluster's Kubernetes API endpoint (one of the IPs its hostname resolves to inside the VPC); the tunnel listens on this same IP locally | Required with `--bastion` |
| `--target-port <port>` | Port of the cluster's Kubernetes API endpoint | `443` |
| `--bastion-cmd <file>` | Path of the connect-aws-bastion script that opens the tunnel | `~/Scripts/connect-aws-bastion` |
| `--timeout <seconds>` | Maximum time to wait for the tunnel to print `Connected` before giving up (the bastion instance may need to be started) | `300` |
| `--bastion-state-dir <dir>` | Directory for the tunnel log and PID file | `~/.aws/bastion` |

### Script options

| Option | Description | Default |
|---|---|---|
| `--token-cache-dir <dir>` | Directory where the last generated token of each cluster is cached (`kube-token-<profile>-<region>-<cluster>.json`) | `~/.aws/eks` |
| `--token-skew <seconds>` | Safety margin before the token expiration; a cached token closer than this to expiring is renewed | `60` |
| `-f`, `--force` | Ignores the cached token and always generates a new one | |
| `-t`, `--print-token` | Prints only the raw token instead of the whole ExecCredential JSON | |
| `-v`, `--verbose` | Shows the progress of every step on stderr; errors are always shown | |
| `-h`, `--help` | Shows the help and exits | |

## kubeconfig

Use the script as the exec plugin of the kubeconfig user.

Direct:

```yaml
users:
  - name: eks-user
    user:
      exec:
        apiVersion: client.authentication.k8s.io/v1beta1
        command: /path/to/ake-generate-kube-token.sh
        args: [--cluster-name, my-cluster]
```

Through the bastion:

```yaml
users:
  - name: eks-user
    user:
      exec:
        apiVersion: client.authentication.k8s.io/v1beta1
        command: /path/to/ake-generate-kube-token.sh
        args: [--cluster-name, my-cluster, --bastion, --target-ip, 10.0.1.25]
```

Through the bastion, the cluster must also point to the tunnel and keep validating the certificate against the endpoint hostname, since the EKS certificate is issued for the hostname, not for its private IPs:

```yaml
clusters:
  - name: my-cluster
    cluster:
      server: https://10.0.1.25
      tls-server-name: <hostname of the cluster API server endpoint>
      certificate-authority-data: <cluster CA>
```

To find a private IP of the endpoint, resolve its hostname from inside the VPC (for example, from the bastion).

To check what the script is doing, run it by hand with `-v`:

```bash
./ake-generate-kube-token.sh --cluster-name my-cluster --bastion --target-ip 10.0.1.25 -v -t
```

## Local IP alias

With `--bastion`, the tunnel listens on the target IP itself. Unless it is `127.0.0.1`, that IP must be assigned to this machine, as a loopback alias.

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
| `0` | The token was printed (cached or newly generated) |
| `1` | A required tool is missing, the tunnel could not be opened or the token could not be generated |
| `2` | Invalid usage (unknown option, missing value, missing required option or bastion option without `--bastion`) |

## Requirements

- [AWS CLI v2](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html), configured with access to the cluster
- `jq`
- With `--bastion`: [connect-aws-bastion.sh](../ec2/README.md) (and its requirements), `nc`, and `ifconfig` on macOS or `ip` (iproute2) on Linux. The script picks the flavor of these tools for the system it runs on.
