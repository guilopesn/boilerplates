# Operating system (Darwin on macOS, Linux on Linux)
OS_NAME="$(uname -s)"

# Set Homebrew directory, which depends on the system: /opt/homebrew on Apple
# Silicon Macs and /usr/local on Intel Macs. On Linux, the installer's default
# is /home/linuxbrew/.linuxbrew (shared by every user), but installs made
# without sudo or by older installers live in ~/.linuxbrew, which is used when
# it exists
if [[ "${OS_NAME}" == "Darwin" && "$(uname -m)" == "arm64" ]]; then
  BREW_DIR=/opt/homebrew
elif [[ "${OS_NAME}" == "Darwin" ]]; then
  BREW_DIR=/usr/local
elif [[ -x "${HOME}/.linuxbrew/bin/brew" ]]; then
  BREW_DIR="${HOME}/.linuxbrew"
else
  BREW_DIR=/home/linuxbrew/.linuxbrew
fi

# Install Homebrew when it is missing (asks for the sudo password; on Linux it
# also needs curl, git and the build tools, e.g. build-essential)
if [[ ! -x "${BREW_DIR}/bin/brew" ]]; then
  echo "Homebrew not found; installing it..."

  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
fi

# Stop loading this file when Homebrew is still missing, since everything below
# depends on it
if [[ ! -x "${BREW_DIR}/bin/brew" ]]; then
  echo "Error: Homebrew could not be installed; skipping the rest of ~/.zshrc" >&2

  return 1
fi

# Load Homebrew
eval "$(${BREW_DIR}/bin/brew shellenv)"

# Make sure a Homebrew package is installed before using it, installing it when
# missing. $1 is what proves it is installed: a path (starting with /) that
# must exist, or a command that must be in the PATH. $2 is the package and any
# other argument goes to brew install (e.g. --cask). Returns non-zero when the
# package could not be installed, so its section can be skipped. Casks only
# exist on macOS, so on Linux a missing cask is skipped without installing
brew_ensure() {
  local check="$1"
  local package="$2"

  shift 2

  if [[ "${check}" == /* ]]; then
    if [[ -e "${check}" ]]; then
      return 0
    fi
  elif command -v "${check}" &> /dev/null; then
    return 0
  fi

  if [[ "${OS_NAME}" != "Darwin" && " $* " == *" --cask "* ]]; then
    return 1
  fi

  echo "${package} not found; installing it with Homebrew..."

  brew install "$@" "${package}"
}

# Load Spaceship
if brew_ensure "${BREW_DIR}/opt/spaceship/spaceship.zsh" spaceship; then
  source "${BREW_DIR}/opt/spaceship/spaceship.zsh"
fi

# Set Spaceship configs
SPACESHIP_PROMPT_ORDER=(
  user
  dir
  host
  package
  git
  exec_time
  line_sep
  jobs
  exit_code
  char
)
SPACESHIP_USER_SHOW=always
SPACESHIP_PROMPT_ADD_NEWLINE=false
SPACESHIP_CHAR_SYMBOL=">"
SPACESHIP_CHAR_SUFFIX=" "

# Load Zinit and its plugins
if brew_ensure "${BREW_DIR}/opt/zinit/zinit.zsh" zinit; then
  source "${BREW_DIR}/opt/zinit/zinit.zsh"

  zinit light zdharma/fast-syntax-highlighting
  zinit light zsh-users/zsh-autosuggestions
  zinit light zsh-users/zsh-completions
fi

# Initialize the completion system once, before loading the completions of
# every tool below, since they register themselves with compdef
autoload -Uz compinit

compinit

# Load NVM and its completions
if brew_ensure "${BREW_DIR}/opt/nvm/nvm.sh" nvm; then
  source "${BREW_DIR}/opt/nvm/nvm.sh"

  source "${BREW_DIR}/opt/nvm/etc/bash_completion.d/nvm"
fi

# Load ngrok completions (installed with Homebrew only on macOS, where it is a
# cask; on Linux it is loaded when installed some other way)
if brew_ensure ngrok ngrok --cask; then
  eval "$(ngrok completion)"
fi

# Add the PostgreSQL client tools (psql, pg_dump, ...) to the PATH
if brew_ensure "${BREW_DIR}/opt/libpq/bin" libpq; then
  export PATH="${PATH}:${BREW_DIR}/opt/libpq/bin"
fi

# Add the scripts of this repository to the PATH
export PATH="${PATH}:${HOME}/Scripts"

# Load SDKMAN
if brew_ensure "${BREW_DIR}/opt/sdkman-cli/libexec/bin/sdkman-init.sh" sdkman/tap/sdkman-cli; then
  export SDKMAN_DIR="${BREW_DIR}/opt/sdkman-cli/libexec"

  source "${SDKMAN_DIR}/bin/sdkman-init.sh"
fi

# Install Docker Desktop on macOS. Docker Desktop only puts the docker CLI in
# the PATH on its first run, so the app is checked instead of the command. On
# Linux, Docker (Engine or Desktop) is installed from Docker's own packages,
# not from Homebrew
if [[ "${OS_NAME}" == "Darwin" ]]; then
  brew_ensure /Applications/Docker.app docker-desktop --cask
fi

# Load Docker completions, once the docker CLI is available
if command -v docker &> /dev/null; then
  source <(docker completion zsh)
fi

# Load kubectl completions
if brew_ensure kubectl kubernetes-cli; then
  source <(kubectl completion zsh)
fi

# Load ArgoCD CLI completions
if brew_ensure argocd argocd; then
  source <(argocd completion zsh)
fi

# Load OCI CLI completions
if brew_ensure "${BREW_DIR}/opt/oci-cli/etc/bash_completion.d/oci" oci-cli; then
  source "${BREW_DIR}/opt/oci-cli/etc/bash_completion.d/oci"
fi

# Disable OCI CLI config file permissions warning
export OCI_CLI_SUPPRESS_FILE_PERMISSIONS_WARNING=True
