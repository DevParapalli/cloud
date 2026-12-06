#!/usr/bin/env bash
# Sets up a new Ubuntu Server VM for development work. Runs as root, from
# cloud-init at first boot, or from "sandbox.sh stage". Reads its values from
# /opt/sandbox/setup.env, which sandbox.sh writes.
#
# Steps: time zone; Neovim (official release) with the LazyVim starter; uv;
# GitHub Copilot CLI; Nerd Font; Starship; pnpm (for the user); Catppuccin for
# tmux; git identity and token; clone the
# repositories to ~/projects; tmux at login; Foundry variables at login; the
# setup hook. Each step checks the current state first, so the script can run
# again. Log: /var/log/sandbox-setup.log.
set -uo pipefail

env_file=/opt/sandbox/setup.env
log_file=/var/log/sandbox-setup.log
exec > >(tee -a "$log_file") 2>&1

failed=0
step() { printf '==> %s\n' "$*"; }
fail() { printf 'FAILED %s\n' "$*"; failed=$((failed + 1)); }

[[ $EUID -eq 0 ]] || { echo "run as root"; exit 1; }
[[ -f "$env_file" ]] || { echo "not found: $env_file"; exit 1; }
# shellcheck source=/dev/null
source "$env_file"

user="$ADMIN_USER"
home="$(getent passwd "$user" | cut -d: -f6)"
[[ -n "$home" ]] || { echo "user not found: $user"; exit 1; }

case "$(uname -m)" in
  x86_64) nvim_arch=x86_64 ;;
  aarch64) nvim_arch=arm64 ;;
  *) echo "unsupported architecture: $(uname -m)"; exit 1 ;;
esac

# Prints the GitHub release download URL for repository $1, tag $2 ("latest"
# or a tag such as v0.12.5) and file $3.
release_url() {
  if [[ "$2" == latest ]]; then
    printf 'https://github.com/%s/releases/latest/download/%s\n' "$1" "$3"
  else
    printf 'https://github.com/%s/releases/download/%s/%s\n' "$1" "$2" "$3"
  fi
}

step "time zone $TIME_ZONE"
timedatectl set-timezone "$TIME_ZONE" || fail "time zone"

if [[ "$NEOVIM" == 1 ]]; then
  step "Neovim ($NEOVIM_VERSION)"
  tmp="$(mktemp -d)"
  if curl -fsSL -o "$tmp/nvim.tar.gz" "$(release_url neovim/neovim "$NEOVIM_VERSION" "nvim-linux-$nvim_arch.tar.gz")" &&
    tar -C "$tmp" -xzf "$tmp/nvim.tar.gz"; then
    rm -rf /opt/nvim
    mv "$tmp/nvim-linux-$nvim_arch" /opt/nvim
    ln -sf /opt/nvim/bin/nvim /usr/local/bin/nvim
    nvim --version | head -n 1
  else
    fail "Neovim download"
  fi
  rm -rf "$tmp"
fi

if [[ "$UV" == 1 ]]; then
  step "uv ${UV_VERSION:-latest}"
  installer="$(mktemp)"
  uv_url=https://astral.sh/uv/install.sh
  [[ -n "$UV_VERSION" ]] && uv_url="https://astral.sh/uv/$UV_VERSION/install.sh"
  if curl -LsSf -o "$installer" "$uv_url"; then
    UV_INSTALL_DIR=/usr/local/bin UV_NO_MODIFY_PATH=1 sh "$installer" || fail "uv install"
  else
    fail "uv installer download"
  fi
  rm -f "$installer"
fi

if [[ -n "$NERD_FONT" ]]; then
  font_dir="/usr/local/share/fonts/$NERD_FONT-nerd-font"
  if compgen -G "$font_dir/*.ttf" >/dev/null; then
    echo "present $NERD_FONT Nerd Font"
  else
    step "$NERD_FONT Nerd Font"
    tmp="$(mktemp -d)"
    if curl -fsSL -o "$tmp/font.zip" "https://github.com/ryanoasis/nerd-fonts/releases/latest/download/$NERD_FONT.zip" &&
      mkdir -p "$font_dir" && unzip -o -q "$tmp/font.zip" '*.ttf' -d "$font_dir"; then
      command -v fc-cache >/dev/null && fc-cache -f "$font_dir"
    else
      fail "$NERD_FONT Nerd Font"
    fi
    rm -rf "$tmp"
  fi
fi

if [[ "$STARSHIP" == 1 ]]; then
  step "Starship"
  installer="$(mktemp)"
  if curl -fsSL -o "$installer" https://starship.rs/install.sh; then
    sh "$installer" --yes --bin-dir /usr/local/bin || fail "Starship install"
  else
    fail "Starship installer download"
  fi
  rm -f "$installer"
fi

if [[ "$COPILOT_CLI" == 1 ]]; then
  step "GitHub Copilot CLI ${COPILOT_CLI_VERSION:-latest}"
  installer="$(mktemp)"
  if curl -fsSL -o "$installer" https://gh.io/copilot-install; then
    if [[ -n "$COPILOT_CLI_VERSION" ]]; then
      PREFIX=/usr/local VERSION="$COPILOT_CLI_VERSION" bash "$installer" || fail "Copilot CLI install"
    else
      PREFIX=/usr/local bash "$installer" || fail "Copilot CLI install"
    fi
  else
    fail "Copilot CLI installer download"
  fi
  rm -f "$installer"
fi

# Git credentials for each host in the repository list, in git's plain-text
# store (~/.git-credentials, mode 600). Values are URL-encoded.
credentials=""
if [[ -n "$GIT_TOKEN" ]]; then
  enc() { python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"; }
  git_user="${GIT_USERNAME:-git}"
  declare -A seen=()
  for url in "${GIT_REPOS[@]}"; do
    host="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.urlsplit(sys.argv[1]).hostname or "")' "$url")"
    [[ -n "$host" && -z "${seen[$host]:-}" ]] || continue
    seen[$host]=1
    credentials+="https://$(enc "$git_user"):$(enc "$GIT_TOKEN")@$host"$'\n'
  done
fi

step "user setup for $user"
repos_list="$(printf '%s\n' "${GIT_REPOS[@]}")"
runuser -u "$user" -- env HOME="$home" \
  GIT_AUTHOR_NAME="$GIT_AUTHOR_NAME" GIT_AUTHOR_EMAIL="$GIT_AUTHOR_EMAIL" \
  CREDENTIALS="$credentials" REPOS_LIST="$repos_list" \
  PNPM="$PNPM" PNPM_VERSION="$PNPM_VERSION" SHELL=/bin/bash \
  STARSHIP="$STARSHIP" STARSHIP_PRESET="$STARSHIP_PRESET" TMUX_CATPPUCCIN="$TMUX_CATPPUCCIN" \
  NEOVIM="$NEOVIM" LAZYVIM="$LAZYVIM" TMUX_AUTOATTACH="$TMUX_AUTOATTACH" SETUP_HOOK="$SETUP_HOOK" \
  bash -s <<'USER_SETUP'
set -uo pipefail
failed=0
fail() { printf 'FAILED %s\n' "$*"; failed=$((failed + 1)); }
cd "$HOME"

git config --global init.defaultBranch main
[[ -n "$GIT_AUTHOR_NAME" ]] && git config --global user.name "$GIT_AUTHOR_NAME"
[[ -n "$GIT_AUTHOR_EMAIL" ]] && git config --global user.email "$GIT_AUTHOR_EMAIL"
if [[ -n "$CREDENTIALS" ]]; then
  git config --global credential.helper store
  umask 077
  touch "$HOME/.git-credentials"
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    grep -qxF "$line" "$HOME/.git-credentials" || printf '%s\n' "$line" >>"$HOME/.git-credentials"
  done <<<"$CREDENTIALS"
  chmod 600 "$HOME/.git-credentials"
  umask 022
  echo "git credentials stored"
fi

if [[ "$NEOVIM" == 1 && "$LAZYVIM" == 1 && ! -e "$HOME/.config/nvim" ]]; then
  mkdir -p "$HOME/.config"
  if git clone --depth 1 https://github.com/LazyVim/starter "$HOME/.config/nvim"; then
    rm -rf "$HOME/.config/nvim/.git"
    echo "LazyVim starter installed; plugins install at the first start of nvim"
  else
    fail "LazyVim starter clone"
  fi
fi

# pnpm installs per user, to ~/.local/share/pnpm, and adds PNPM_HOME to
# ~/.bashrc. It manages Node.js: "pnpm env use --global lts".
if [[ "$PNPM" == 1 ]]; then
  if [[ -x "$HOME/.local/share/pnpm/pnpm" ]]; then
    echo "pnpm present"
  elif curl -fsSL https://get.pnpm.io/install.sh -o /tmp/pnpm-install.sh &&
    env ${PNPM_VERSION:+PNPM_VERSION="$PNPM_VERSION"} sh /tmp/pnpm-install.sh; then
    echo "pnpm installed"
  else
    fail "pnpm install"
  fi
  rm -f /tmp/pnpm-install.sh
fi

mkdir -p "$HOME/projects"
while IFS= read -r url; do
  [[ -z "$url" ]] && continue
  name="${url%/}"; name="${name##*/}"; name="${name%.git}"
  if [[ -e "$HOME/projects/$name" ]]; then
    echo "present $HOME/projects/$name"
  elif git clone "$url" "$HOME/projects/$name"; then
    echo "cloned $url"
  else
    fail "git clone $url"
  fi
done <<<"$REPOS_LIST"

# Login shell additions, each between markers so that a second run replaces it.
add_block() {
  local name=$1 body=$2 rc="$HOME/.bashrc"
  sed -i "/^# >>> sandbox $name >>>$/,/^# <<< sandbox $name <<<$/d" "$rc"
  printf '# >>> sandbox %s >>>\n%s\n# <<< sandbox %s <<<\n' "$name" "$body" "$name" >>"$rc"
}
# A Starship preset, for example no-nerd-font: a Bastion session draws text with
# the fonts of the client computer, which can have no Nerd Font. An existing
# ~/.config/starship.toml is kept.
if [[ "$STARSHIP" == 1 && -n "$STARSHIP_PRESET" && ! -e "$HOME/.config/starship.toml" ]]; then
  mkdir -p "$HOME/.config"
  starship preset "$STARSHIP_PRESET" -o "$HOME/.config/starship.toml" || fail "Starship preset $STARSHIP_PRESET"
fi
if [[ "$STARSHIP" == 1 ]]; then
  add_block starship 'command -v starship >/dev/null && eval "$(starship init bash)"'
fi
add_block foundry '[ -f "$HOME/.config/foundry/foundry-connection.env" ] && { set -a; . "$HOME/.config/foundry/foundry-connection.env"; set +a; }'
if [[ "$TMUX_AUTOATTACH" == 1 ]]; then
  # Each interactive SSH login joins the same tmux session, "main".
  add_block tmux 'if [ -z "${TMUX:-}" ] && [ -n "${SSH_CONNECTION:-}" ] && [[ $- == *i* ]] && command -v tmux >/dev/null; then exec tmux new -A -s main; fi'
else
  sed -i '/^# >>> sandbox tmux >>>$/,/^# <<< sandbox tmux <<<$/d' "$HOME/.bashrc"
fi

# Catppuccin for tmux, with its default settings.
if [[ "$TMUX_CATPPUCCIN" == 1 ]]; then
  theme="$HOME/.config/tmux/plugins/catppuccin/tmux"
  if [[ ! -d "$theme" ]]; then
    mkdir -p "${theme%/*}"
    git clone --depth 1 https://github.com/catppuccin/tmux "$theme" || fail "Catppuccin for tmux clone"
  fi
  touch "$HOME/.tmux.conf"
  sed -i '/^# >>> sandbox catppuccin >>>$/,/^# <<< sandbox catppuccin <<<$/d' "$HOME/.tmux.conf"
  printf '# >>> sandbox catppuccin >>>\nrun %s/catppuccin.tmux\n# <<< sandbox catppuccin <<<\n' "$theme" >>"$HOME/.tmux.conf"
fi

if [[ -n "$SETUP_HOOK" ]]; then
  hook="$HOME/projects/$SETUP_HOOK"
  if [[ -f "$hook" ]]; then
    echo "running setup hook $hook"
    bash "$hook" || fail "setup hook"
  else
    fail "setup hook not found: $hook"
  fi
fi
exit "$failed"
USER_SETUP
user_failed=$?
failed=$((failed + user_failed))

# The token is now in ~/.git-credentials; remove it from the setup values.
sed -i 's/^GIT_TOKEN=.*/GIT_TOKEN=/' "$env_file"

if (( failed > 0 )); then
  echo "setup finished with $failed failure(s); see the lines marked FAILED in $log_file"
  exit 1
fi
touch /opt/sandbox/setup.done
echo "setup finished"
