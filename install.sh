#!/usr/bin/env bash
#
# Idempotent installer: the same run handles a fresh machine and every later
# update. Each step checks current state and only installs what is missing,
# then upgrades what is already there.
#
set -uo pipefail

DOT="$HOME/.dotfiles"
REPO_HTTPS="https://github.com/tpai/dotfiles.git"
REPO_SSH="git@github.com:tpai/dotfiles.git"
ICLOUD="$HOME/Library/Mobile Documents/com~apple~CloudDocs"
ZSH="${ZSH:-$HOME/.oh-my-zsh}"
ZSH_CUSTOM="${ZSH_CUSTOM:-$ZSH/custom}"
PYTHON_VERSION=3.12
HTTPS_REWRITE="url.https://github.com/.insteadOf=git@github.com:"

FORMULAE=(
  git node pyenv zsh tmux neovim
  fzf ripgrep jq zoxide fd duf witr mole
  eza bat prettyping tldr mas httpie lazyssh
  ctop glances rustnet fastfetch onefetch
)
CASKS=(
  iterm2 raycast        # Required
  battery keycastr      # Good to have
  whatcable
)
# Third-party tap packages used above; Homebrew refuses to load them until
# trusted. Trust only the package, not the whole tap.
TRUSTED_FORMULAE=(adembc/tap/lazyssh)
TRUSTED_CASKS=(darrylmorley/whatcable/whatcable)
MAS_APPS=(
  441258766 1221250572 1352778147 # Magnet, Xnip, Bitwarden
  539883307 747648890             # Telegram, LINE
)

# Tap the package's tap and trust that one package: brew_trust <formula|cask> <user/repo/name>
brew_trust() {
  local kind=$1 name=$2
  { brew tap --quiet "${name%/*}" && brew trust "--$kind" "$name" &>/dev/null; } \
    || warn "Could not trust $name"
}

step() { printf '\n%s\n' "$*"; }
warn() { printf '⚠️  %s\n' "$*" >&2; }

# Symlink $1 -> $2. An existing symlink is replaced; a real file or directory
# is moved aside to a timestamped backup instead of being deleted.
link() {
  local src=$1 dst=$2
  if [[ ! -e "$src" ]]; then
    warn "Skip $dst: $src does not exist"
    return
  fi
  mkdir -p "$(dirname "$dst")"
  if [[ -e "$dst" && ! -L "$dst" ]]; then
    local backup
    backup="$dst.bak.$(date +%Y%m%d%H%M%S)"
    warn "Back up $dst -> $backup"
    mv "$dst" "$backup"
  fi
  ln -nfs "$src" "$dst"
}

# Clone a git repo, or fast-forward it if it is already there.
git_sync() {
  local url=$1 dir=$2
  if [[ -d "$dir/.git" ]]; then
    git -C "$dir" pull --ff-only --quiet || warn "Could not update $dir"
  else
    git clone --depth=1 "$url" "$dir" || warn "Could not clone $url"
  fi
}

# A cask counts as installed only if its Caskroom holds a version directory;
# `brew list --cask` also reports leftovers that contain nothing but metadata.
cask_installed() {
  local dir
  dir="$(brew --prefix)/Caskroom/$1"
  [[ -d "$dir" ]] && [[ -n "$(find "$dir" -mindepth 1 -maxdepth 1 -not -name '.*' -print -quit)" ]]
}

# Install the packages that are missing, upgrade the ones already installed.
brew_sync() {
  local kind=$1; shift
  local installed missing=() present=() pkg
  installed=$(brew list --formula -1 2>/dev/null)
  for pkg in "$@"; do
    if [[ "$kind" == cask ]]; then
      cask_installed "${pkg##*/}" && present+=("$pkg") || missing+=("$pkg")
    elif grep -qx "${pkg##*/}" <<<"$installed"; then
      present+=("$pkg")
    else
      missing+=("$pkg")
    fi
  done
  if (( ${#missing[@]} )); then
    echo "Install: ${missing[*]}"
    # --adopt takes over apps that were installed by hand (e.g. from a DMG).
    local adopt=()
    [[ "$kind" == cask ]] && adopt=(--adopt)
    brew install "--$kind" ${adopt[@]+"${adopt[@]}"} "${missing[@]}" || warn "Some $kind installs failed"
  fi
  if (( ${#present[@]} )); then
    brew upgrade "--$kind" "${present[@]}" || warn "Some $kind upgrades failed"
  fi
}

# ---------------------------------------------------------------------------

if [[ "$(uname)" != "Darwin" ]]; then
  echo "😬 This dotfiles only support MacOS"
  exit 1
fi

# Homebrew ------------------------------------------------------------------
if ! command -v brew &>/dev/null; then
  for prefix in /opt/homebrew /usr/local; do
    [[ -x "$prefix/bin/brew" ]] && eval "$("$prefix/bin/brew" shellenv)" && break
  done
fi
if ! command -v brew &>/dev/null; then
  step "🍺 Install brew"
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)" || exit 1
  for prefix in /opt/homebrew /usr/local; do
    [[ -x "$prefix/bin/brew" ]] && eval "$("$prefix/bin/brew" shellenv)" && break
  done
fi
SHELLENV="eval \"\$($(brew --prefix)/bin/brew shellenv)\""
grep -qsF "$SHELLENV" "$HOME/.zprofile" || echo "$SHELLENV" >> "$HOME/.zprofile"

# An unaccepted Xcode license makes every brew build/upgrade fail.
if [[ -d /Applications/Xcode.app ]] && ! xcodebuild -license check &>/dev/null; then
  step "📄 Accept Xcode license (needs sudo)"
  sudo xcodebuild -license accept || warn "Xcode license not accepted; brew steps may fail"
fi

command -v git &>/dev/null || brew install git

# Dotfiles repo -------------------------------------------------------------
if [[ -n "${DOTFILES_REEXEC:-}" ]]; then
  : # Already synced by the first pass.
elif [[ -d "$DOT/.git" ]]; then
  step "🚀 Update dotfiles"
  branch=$(git -C "$DOT" rev-parse --abbrev-ref HEAD)
  if [[ "$branch" == "master" ]]; then
    git -C "$DOT" pull --rebase --autostash || warn "Could not pull dotfiles"
  else
    warn "Dotfiles are on branch '$branch'; skipping pull"
  fi
else
  step "🌱 Clone dotfiles"
  # HTTPS works before any SSH key exists; switch the remote to SSH afterwards.
  git -c "$HTTPS_REWRITE" \
    clone --depth=1 --recurse-submodules "$REPO_HTTPS" "$DOT" || exit 1
  git -C "$DOT" remote set-url origin "$REPO_SSH"
fi

# Initialise submodules that are not checked out yet (leaves existing ones,
# and any branch checked out in them, alone).
if [[ -z "${DOTFILES_REEXEC:-}" ]] && git -C "$DOT" submodule status | grep -q '^-'; then
  git -C "$DOT" -c "$HTTPS_REWRITE" \
    submodule update --init --recursive || warn "Could not init submodules"
fi

# Re-run the freshly pulled script from the repo, so a curl-piped or outdated
# copy always finishes with the latest steps (the steps above are cheap no-ops
# the second time).
if [[ -z "${DOTFILES_REEXEC:-}" ]]; then
  DOTFILES_REEXEC=1 exec bash "$DOT/install.sh" "$@"
fi

# Packages ------------------------------------------------------------------
step "📦 Sync packages"
for name in "${TRUSTED_FORMULAE[@]}"; do brew_trust formula "$name"; done
for name in "${TRUSTED_CASKS[@]}"; do brew_trust cask "$name"; done
brew_sync formula "${FORMULAE[@]}"
brew_sync cask "${CASKS[@]}"

step "🍎 Install App Store apps"
mas install "${MAS_APPS[@]}" || warn "mas install failed (signed in to the App Store?)"

# Python --------------------------------------------------------------------
step "🐍 Python $PYTHON_VERSION"
eval "$(pyenv init -)"
if ! pyenv versions --bare | grep -q "^${PYTHON_VERSION//./\\.}\(\.\|$\)"; then
  pyenv install "$PYTHON_VERSION" || warn "pyenv install $PYTHON_VERSION failed"
fi
[[ "$(pyenv global)" == "system" ]] && pyenv global "$PYTHON_VERSION"

# Neovim --------------------------------------------------------------------
step "📝 Neovim"
git config --global core.editor "nvim"
python3 -m pip install --quiet --disable-pip-version-check --upgrade pynvim || warn "Could not install pynvim"
[[ -f "$DOT/vim/coc-settings.json" ]] || cp "$DOT/vim/settings/coc-settings.json" "$DOT/vim/coc-settings.json"

# Fonts ---------------------------------------------------------------------
step "📜 Copy fonts"
cp -Rf "$DOT"/fonts/* /Library/Fonts/ || warn "Could not copy fonts"

# oh-my-zsh -----------------------------------------------------------------
step "💲 oh-my-zsh"
if [[ -d "$ZSH" ]]; then
  export ZSH
  zsh -f "$ZSH/tools/upgrade.sh" || warn "oh-my-zsh upgrade failed"
else
  RUNZSH=no CHSH=no KEEP_ZSHRC=yes sh -c \
    "$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)" "" --unattended \
    || warn "oh-my-zsh install failed"
fi
git_sync https://github.com/matheusml/zsh-ai "$ZSH_CUSTOM/plugins/zsh-ai"

# Symlinks ------------------------------------------------------------------
step "🔗 Symlinks"
link "$DOT/zsh/zshrc"              "$HOME/.zshrc"
link "$DOT/vim/autoload/plug.vim"  "$HOME/.local/share/nvim/site/autoload/plug.vim"
link "$DOT/vim"                    "$HOME/.vim"
link "$DOT/vim/coc-settings.json"  "$HOME/.config/nvim/coc-settings.json"
link "$DOT/vim/vimrc"              "$HOME/.config/nvim/init.vim"
link "$DOT/tmux"                   "$HOME/.tmux"
link "$DOT/tmux/tmux.conf"         "$HOME/.tmux.conf"
link "$DOT/.gitconfig"             "$HOME/.gitconfig"

if [[ -d "$ICLOUD/Life-hacks" ]]; then
  link "$ICLOUD/Life-hacks" "$HOME/Life-hacks"
fi

if [[ -d "$ICLOUD/Sync" ]]; then
  link "$ICLOUD/Sync/.aws"     "$HOME/.aws"
  link "$ICLOUD/Sync/.creds"   "$HOME/.creds"
  link "$ICLOUD/Sync/.gcloud"  "$HOME/.config/gcloud/configurations"
  link "$ICLOUD/Sync/.scripts" "$HOME/.scripts"
  link "$ICLOUD/Sync/.ssh"     "$HOME/.ssh"
  link "$ICLOUD/Sync/.kube"    "$HOME/.kube"
else
  warn "iCloud Sync folder does not exist; skipping synced configs"
fi

# Vim plugins ---------------------------------------------------------------
step "🔌 Vim plugins"
# PlugUpdate also installs any plugin that is missing.
nvim --headless +PlugUpgrade '+PlugUpdate --sync' +qa || warn "Vim plugin update failed"
echo

step "✅ Done"
