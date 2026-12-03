# Rancher Generate Kube Token

Generates a kubectl token for a Rancher managed cluster through the Rancher CLI

## How it works

The script prints an `ExecCredential` (`client.authentication.k8s.io/v1beta1`) ready to be used by kubectl as an exec plugin. The token comes from `rancher token`.

The Rancher CLI reads the password straight from the terminal, so the script answers its prompts with `expect`. The password is looked up in this order:

1. The `RANCHER_PASSWORD` environment variable.
2. The system keychain, in the item with service `--keychain-service` and account `--user`: the macOS Keychain (`security`) or, on Linux, the Secret Service keyring, such as GNOME Keyring or KWallet (`secret-tool`).
3. A prompt in the terminal.

The password is the only setting read from the environment instead of an option, since command line arguments are visible to other processes and kept in the shell history. Without `expect`, the script falls back to the regular interactive login of the CLI.

The generated token is cached per user and server and reused while it is valid, so kubectl does not log in to Rancher on every command.

## Usage

```bash
./rancher-generate-kube-token.sh --server <url> --user <user> [options]
```

## Options

### Rancher options

| Option | Description | Default |
|---|---|---|
| `--server <url>` | URL of the Rancher server the token is generated in (e.g. `https://rancher.example.com`) | Required |
| `--user <user>` | Rancher user that logs in to generate the token | Required |
| `--auth-provider <name>` | Authentication provider of the user in Rancher (`local`, `activeDirectory`, `openLdap`, ...) | `local` |

### Script options

| Option | Description | Default |
|---|---|---|
| `--keychain-service <name>` | Service name of the keychain item that stores the password of `--user` (the item account is `--user`): a generic password in the macOS Keychain or a Secret Service item on Linux | `rancher` |
| `--token-cache-dir <dir>` | Directory where the last generated token of each user and server is cached (`kube-token-<user>@<server host>.json`) | `~/.rancher` |
| `--token-skew <seconds>` | Safety margin before the token expiration; a cached token closer than this to expiring is renewed | `300` |
| `-f`, `--force` | Ignores the cached token and always generates a new one | |
| `-t`, `--print-token` | Prints only the raw token instead of the whole ExecCredential JSON | |
| `-v`, `--verbose` | Shows the progress of every step on stderr; errors are always shown | |
| `-h`, `--help` | Shows the help and exits | |

## Keychain

To store the password in the keychain once (prompts for it):

```bash
# macOS
security add-generic-password -s rancher -a <user> -w

# Linux
secret-tool store --label=Rancher service rancher account <user>
```

## kubeconfig

Use the script as the exec plugin of the kubeconfig user:

```yaml
users:
  - name: rancher-user
    user:
      exec:
        apiVersion: client.authentication.k8s.io/v1beta1
        command: /path/to/rancher-generate-kube-token.sh
        args: [--server, https://rancher.example.com, --user, my-user]
```

kubectl runs the plugin without a terminal, so the password must come from `RANCHER_PASSWORD` or the keychain. To check what the script is doing, run it by hand with `-v`:

```bash
./rancher-generate-kube-token.sh --server https://rancher.example.com --user my-user -v -t
```

## Exit codes

| Code | Meaning |
|---|---|
| `0` | The token was printed (cached or newly generated) |
| `1` | A required tool is missing, no password was found or the token could not be generated |
| `2` | Invalid usage (unknown option, missing value or missing required option) |

## Requirements

- [Rancher CLI](https://ranchermanager.docs.rancher.com/reference-guides/cli-with-rancher/rancher-cli)
- `jq`
- `expect`, to log in without a terminal (preinstalled on macOS; on Linux, install the `expect` package)
- Optionally, to read the password from the keychain: `security` (preinstalled on macOS) or, on Linux, `secret-tool` (the `libsecret-tools` package on Debian and Ubuntu, `libsecret` on Fedora and Arch)
