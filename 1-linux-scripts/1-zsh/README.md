# ZSH

My local zsh environment for macOS and Linux, with every tool installed through Homebrew

## How it works

The first thing the file does is install [Homebrew](https://brew.sh) when it is missing. If Homebrew still cannot be found after that, it stops loading the rest of the file.

Before a section exports or runs anything from a tool, the file checks that the tool is installed, by a file of the package or by its command, and installs it with Homebrew when it is missing. When an install fails, only that section is skipped. On a new machine, the first shell therefore installs everything and takes a few minutes. Later shells only run the checks.

## What it sets up

| Section | Homebrew package | Description |
|---|---|---|
| Homebrew | | Installs Homebrew when missing and loads its environment from `BREW_DIR`, chosen by the system: `/opt/homebrew` on Apple Silicon Macs, `/usr/local` on Intel Macs and, on Linux, `~/.linuxbrew` when it exists (installs made without sudo or by older installers), otherwise the installer default `/home/linuxbrew/.linuxbrew` |
| Spaceship | `spaceship` | Prompt with user, directory, host, package, git and execution time on the first line, and jobs, exit code and the `>` char on the second |
| Zinit | `zinit` | Plugin manager that loads `fast-syntax-highlighting`, `zsh-autosuggestions` and `zsh-completions` |
| Completions | | Initializes the zsh completion system once, before the completions of the tools below |
| NVM | `nvm` | Node.js version manager, with its completions |
| ngrok | `ngrok` (cask, macOS only) | Completions. On Linux, loaded only when ngrok was installed some other way |
| PostgreSQL | `libpq` | Adds the client tools (`psql`, `pg_dump`, ...) to the `PATH` |
| Scripts | | Adds `~/Scripts` to the `PATH`, where the scripts of this repository are installed (e.g. `connect-oci-bastion`, used by [oke-generate-kube-token.sh](../3-oci/oke/README.md)) |
| SDKMAN | `sdkman/tap/sdkman-cli` | Java (and other JVM tools) version manager |
| Docker | `docker-desktop` (cask, macOS only) | Completions, once the `docker` CLI is available. On Linux, Docker is not installed by the file |
| kubectl | `kubernetes-cli` | Completions |
| ArgoCD | `argocd` | Completions |
| OCI CLI | `oci-cli` | Completions, and turns off the config file permissions warning (`OCI_CLI_SUPPRESS_FILE_PERMISSIONS_WARNING`) |

A tool found by its command, such as ngrok, kubectl or ArgoCD, is not reinstalled when it came from somewhere else. For example, the kubectl that Docker Desktop provides counts as installed.

## Installation

Use the file as the zsh config, keeping a backup of the current one:

```bash
cp ~/.zshrc ~/.zshrc.bak
cp .zshrc ~/.zshrc

exec zsh
```

The first shell installs Homebrew and every missing tool. The Homebrew installer asks for the sudo password.

On macOS, open Docker Desktop once after it is installed, since it is on its first run that it puts the `docker` CLI in the `PATH`. Until then, the Docker completions are skipped.

On Linux, casks do not exist, so Docker and ngrok must be installed some other way: Docker from [Docker's own packages](https://docs.docker.com/engine/install/) and ngrok from [its download page](https://ngrok.com/download). Their completions load once they are installed.

To install a script of this repository in `~/Scripts`, copy it without the extension:

```bash
mkdir -p ~/Scripts
cp ../3-oci/bastion/connect-oci-bastion.sh ~/Scripts/connect-oci-bastion
chmod +x ~/Scripts/connect-oci-bastion
```

## Requirements

- macOS (Apple Silicon or Intel) or Linux
- On Linux, the Homebrew prerequisites: `curl`, `git` and the build tools (e.g. `build-essential` on Debian and Ubuntu), and a regular user with sudo, since Homebrew does not run as root
- Internet access on the first shell, to install Homebrew and the tools
- A [Nerd Font](https://www.nerdfonts.com) in the terminal, so the Spaceship prompt symbols render correctly
