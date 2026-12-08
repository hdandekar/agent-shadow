# /etc/profile.d/mise.sh — environment for every shell in an agent-shadow container
#
# Toolchains, mise's own way (https://mise.jdx.dev/configuration/settings.html#shared_install_dirs):
#   /opt/mise                      the shared store, read-only in sessions (written by `agent-shadow tools`)
#   MISE_DATA_DIR (session)        /home/agent/.local/share/mise: this project's own installs, in its
#                                  /home/agent volume (never on the Mac)
#   MISE_SHARED_INSTALL_DIRS       /opt/mise/installs: versions mise finds there are used, not installed again
# So `mise use node@22` in a project uses the shared node@22 if there is one, and otherwise installs it
# for this project only. Sessions set the two variables; `tools` (and images' defaults) use /opt/mise.
export MISE_DATA_DIR="${MISE_DATA_DIR:-/opt/mise}"
export PATH="/opt/mise/shims:/opt/mise/bin:/usr/local/bin:$PATH"
case "$MISE_DATA_DIR" in
  /opt/mise) ;;
  *) case ":$PATH:" in *":$MISE_DATA_DIR/shims:"*) ;; *) export PATH="$MISE_DATA_DIR/shims:$PATH" ;; esac ;;
esac
case ":$PATH:" in
  *:/home/agent/.local/bin:*) ;;
  *) export PATH="$PATH:/home/agent/.local/bin" ;;
esac
export MISE_GLOBAL_CONFIG_FILE=/opt/mise/config.toml
export RUSTUP_HOME=/opt/mise/rustup
export CARGO_HOME=/home/agent/.cargo

# The shared store is read-only in sessions: changes to it (global tools, upgrades) go through
# `agent-shadow tools` on the host. Everything for this project alone is plain mise.
mise() {
  local store="${AGENT_SHADOW_STORE:-/opt/mise}" global=0 a
  if [ -w "$store" ]; then command mise "$@"; return; fi
  for a in "$@"; do case "$a" in -g|--global) global=1 ;; esac; done
  local shared=0
  case "$1" in
    upgrade|up|prune|self-update) shared=1 ;;
    use|u|install|i|unuse|uninstall|rm|remove)
      [ "$global" = 1 ] && shared=1 ;;
  esac
  if [ "$shared" = 1 ]; then
    local cmd="$1"; shift
    printf "\033[1;33m⚠️  [agent-shadow notice]\033[0m\n" >&2
    printf "   Tools for all your projects live in \033[1m/opt/mise\033[0m, which sessions can only read.\n" >&2
    printf "   👉 Change them on your host:  \033[1;32magent-shadow tools %s%s\033[0m\n" "$cmd" "${*:+ $*}" >&2
    printf "   For this project only (installed into it, not shared):  \033[1mmise use <tool>@<version>\033[0m\n" >&2
    printf "\n" >&2
    return 1
  fi
  command mise "$@"
}

# Git identity fallback from the Mac's global ~/.gitconfig (passed in by run/start)
if [ -n "${GIT_FALLBACK_NAME:-}" ] && ! git config --global user.name >/dev/null 2>&1; then
  git config --global user.name "$GIT_FALLBACK_NAME"
fi
if [ -n "${GIT_FALLBACK_EMAIL:-}" ] && ! git config --global user.email >/dev/null 2>&1; then
  git config --global user.email "$GIT_FALLBACK_EMAIL"
fi

# Interactive bash: a prompt that can't be mistaken for a Mac terminal, in the orange of the
# Mac-side [agent-shadow] output (256-colour 208). A PS1 set in ~/.bashrc (read later) wins.
if [ -n "${BASH_VERSION:-}" ]; then
  case "$-" in
    *i*) PS1='\[\e[38;5;208m\][agent-shadow:${AGENT_SHADOW_WORKSPACE:-?}]\[\e[0m\] \[\e[1;34m\]\w\[\e[0m\] \$ ' ;;
  esac
fi
