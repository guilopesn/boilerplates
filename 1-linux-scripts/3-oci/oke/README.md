# OKE Generate Kube Token

Generates a kubectl token for an OKE (OCI) cluster, optionally through an OCI Bastion tunnel

## How it works

The script prints an `ExecCredential` (`client.authentication.k8s.io/v1beta1`) ready to be used by kubectl as an exec plugin. It works in two modes:

- **Direct** (default): the oci CLI calls the cluster directly. Use it when the Kubernetes API endpoint is reachable from this machine (public endpoint, VPN, etc.).
- **Through the bastion** (`--bastion`): before generating the token, makes sure the tunnel to the private Kubernetes API is up. It reuses a working tunnel, restarts a stuck one or starts a new one with [connect-oci-bastion.sh](../bastion/README.md) in the background, and waits for its `Connected` log.

The generated token is cached per cluster and reused while it is valid, so kubectl does not call the oci CLI on every command.

## Usage

```bash
# Direct
./oke-generate-kube-token.sh --cluster-id <ocid> [options]

# Through the bastion
./oke-generate-kube-token.sh --cluster-id <ocid> --bastion --bastion-id <ocid> --target-ip <ip> [options]
```

## Options

### OCI options

| Option                | Description                                                                                   | Default                         |
| --------------------- | --------------------------------------------------------------------------------------------- | ------------------------------- |
| `--profile <profile>` | Profile of the oci CLI config file used by every oci call                                     | `DEFAULT` or `$OCI_CLI_PROFILE` |
| `--region <region>`   | Region where the cluster (and the bastion) live                                               | `sa-saopaulo-1`                 |
| `--cluster-id <ocid>` | OCID of the OKE cluster the token is generated for (Developer Services > Kubernetes Clusters) | Required                        |

### Bastion options

All but `--bastion` are only accepted together with `--bastion`.

| Option                      | Description                                                                                      | Default                                             |
| --------------------------- | ------------------------------------------------------------------------------------------------ | --------------------------------------------------- |
| `--bastion`                 | Reaches the private Kubernetes API through an OCI Bastion tunnel opened by connect-oci-bastion   | Off                                                 |
| `--bastion-id <ocid>`       | OCID of the OCI Bastion used to reach the private Kubernetes API (Identity & Security > Bastion) | Required with `--bastion`                           |
| `--bastion-host <host>`     | SSH endpoint of the bastion                                                                      | The one connect-oci-bastion derives from the region |
| `--ssh-public-key <file>`   | Public key registered in the bastion session                                                     | connect-oci-bastion's (`~/.ssh/id_rsa.pub`)         |
| `--ssh-private-key <file>`  | Private key ssh uses to open the tunnel                                                          | connect-oci-bastion's (`~/.ssh/id_rsa`)             |
| `--target-ip <ip>`          | Private IP of the cluster's Kubernetes API endpoint; the tunnel listens on this same IP locally  | Required with `--bastion`                           |
| `--target-port <port>`      | Port of the cluster's Kubernetes API endpoint                                                    | `6443`                                              |
| `--bastion-cmd <file>`      | Path of the connect-oci-bastion script that opens the tunnel                                     | `~/Scripts/connect-oci-bastion`                     |
| `--timeout <seconds>`       | Maximum time to wait for the tunnel to print `Connected` before giving up                        | `180`                                               |
| `--bastion-state-dir <dir>` | Directory for the tunnel log and PID file                                                        | `~/.oci/bastion`                                    |

### Script options

| Option                    | Description                                                                                                | Default      |
| ------------------------- | ---------------------------------------------------------------------------------------------------------- | ------------ |
| `--token-cache-dir <dir>` | Directory where the last generated token of each cluster is cached (`kube-token-<cluster-id suffix>.json`) | `~/.oci/oke` |
| `--token-skew <seconds>`  | Safety margin before the token expiration; a cached token closer than this to expiring is renewed          | `60`         |
| `-f`, `--force`           | Ignores the cached token and always generates a new one                                                    |              |
| `-t`, `--print-token`     | Prints only the raw token instead of the whole ExecCredential JSON                                         |              |
| `-v`, `--verbose`         | Shows the progress of every step on stderr; errors are always shown                                        |              |
| `-h`, `--help`            | Shows the help and exits                                                                                   |              |

## kubeconfig

Use the script as the exec plugin of the kubeconfig user.

Direct:

```yaml
users:
  - name: oke-user
    user:
      exec:
        apiVersion: client.authentication.k8s.io/v1beta1
        command: /path/to/oke-generate-kube-token.sh
        args: [--cluster-id, ocid1.cluster...]
```

Through the bastion (the cluster `server` must point to `https://<target-ip>:<target-port>`):

```yaml
users:
  - name: oke-user
    user:
      exec:
        apiVersion: client.authentication.k8s.io/v1beta1
        command: /path/to/oke-generate-kube-token.sh
        args:
          [
            --cluster-id,
            ocid1.cluster...,
            --bastion,
            --bastion-id,
            ocid1.bastion...,
            --target-ip,
            10.0.1.25,
          ]
```

To check what the script is doing, run it by hand with `-v`:

```bash
./oke-generate-kube-token.sh --cluster-id ocid1.cluster... --bastion --bastion-id ocid1.bastion... --target-ip 10.0.1.25 -v -t
```

## Local IP alias

With `--bastion`, the tunnel listens on the target IP itself, so the cluster certificate stays valid. Unless it is `127.0.0.1`, that IP must be assigned to this machine, as a loopback alias.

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

| Code | Meaning                                                                                                      |
| ---- | ------------------------------------------------------------------------------------------------------------ |
| `0`  | The token was printed (cached or newly generated)                                                            |
| `1`  | A required tool is missing, the tunnel could not be opened or the token could not be generated               |
| `2`  | Invalid usage (unknown option, missing value, missing required option or bastion option without `--bastion`) |

## Requirements

- [OCI CLI](https://docs.oracle.com/en-us/iaas/Content/API/SDKDocs/cliinstall.htm), configured with access to the cluster
- `jq`
- With `--bastion`: [connect-oci-bastion.sh](../bastion/README.md) (and its requirements), `nc`, and `ifconfig` on macOS or `ip` (iproute2) on Linux. The script picks the flavor of these tools for the system it runs on.
