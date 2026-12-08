# cmd_run.zsh — `agent-shadow run [opts] <agent> [args…]`
# Runs a program in the project VM of the workspace of the current folder (agent-<slug>): joins it
# when it runs (another session, or `start`), starts it otherwise. See "The project VM" in session.zsh.

cmd_run() {
  _session_reset
  local agent=""
  local -a extra_args=()
  while (( $# )); do
    _session_opt "$@" && { shift "$REPLY"; continue; }
    case "$1" in
      --) shift; extra_args+=("$@"); break ;;
      -*) _die "Unknown option for 'run': $1\n  Run 'agent-shadow --help' for usage." ;;
      *)
        # Everything after the agent name belongs to the agent (e.g. `run bash -c '…'`,
        # `run claude --resume`); a leading `--` is accepted and dropped.
        agent="$1"; shift
        [[ "${1:-}" == "--" ]] && shift
        extra_args+=("$@")
        break ;;
    esac
  done
  _reject_isolated_custom_network "run" "$S_ISOLATED" "$S_NET"
  [[ -n "$agent" ]] || \
    _die "Usage: agent-shadow run [opts] <agent> [args...]\n  Example: agent-shadow run claude\n           agent-shadow run bash"
  # `run` starts a program; versions are chosen when installing it
  [[ "$agent" == *@* && "$agent" != */* ]] && \
    _die "'${agent}' looks like a tool version: run takes the program's name.\n  Run it:     agent-shadow run ${agent%%@*}\n  Pick the version with: agent-shadow tools use -g ${agent}"

  # Find the registered workspace from $PWD upward. Resolve symlinks: register stores ${dir:A}.
  local cwd="${PWD:A}"
  _registry_lookup "$cwd" || \
    _die "No registered workspace found for '${cwd}' or any parent directory.\n  Run 'agent-shadow register <dir>' first."
  local slug="$REPLY_SLUG" workspace_root="$REPLY_ROOT"
  local distro; distro="$(_resolve_distro "${S_DISTRO:-$REPLY_DISTRO}")"
  local net; net="$(_session_network "$slug" "${REPLY_NETWORK:-shadow-net}")"
  local tag; tag="$(_base_tag "$distro")"

  local rel="${${cwd#${workspace_root}}#/}"
  local container_cwd="/workspace${rel:+/${rel}}"
  local -a tty_arg=()
  [[ -t 0 ]] && tty_arg=(--tty)

  local -a exec_cmd=("$agent" "${extra_args[@]}")
  [[ "$agent" == bash ]] && exec_cmd=(/bin/bash --login "${extra_args[@]}")
  # Shell-quoted copy for display (e.g. -w "%{http_code}"); keep literal backslashes
  local shown="${(j: :)${(q-)exec_cmd[@]}}"
  shown="${shown//\\/\\\\}"

  _session_env_args                       # validates --env-file before anything starts
  local -a env_args=("${reply[@]}")
  _ensure_container_system

  # Every session of a workspace runs in its one project VM (see "The project VM" in session.zsh).
  # A running one is only joined if it is on exactly the requested network (shared vs --isolated):
  # otherwise this session would get that access.
  local cname; cname="$(_vm_name "$slug")"
  local joining=0
  if _vm_joinable "$cname"; then
    _require_same_network "$cname" "$net" "Stop it and run again:  agent-shadow stop ${slug}"
    joining=1
  fi

  # Egress approval proxy for isolated workspaces (shadow-<slug>-net, --internal)
  local -a egress_env=()
  local egress_active=0
  if _egress_is_isolated "$net" "$slug" && _egress_check_internal "$net" "$slug"; then
    _egress_ensure_proxy "$slug" "$net"
    egress_env=("${REPLY_EGRESS_ENV[@]}")
    egress_active=1
  fi

  local -a vm_args=()
  if (( joining )); then
    _heading "agent-shadow run (attaching to ${cname})"
    # These shape the VM itself, so they only apply when it starts
    local -a fixed=()
    (( ${#S_PUBLISH} )) && fixed+=(--publish)
    [[ "$S_CPUS" != "$DEFAULT_CPUS" ]] && fixed+=(--cpus)
    [[ "$S_MEMORY" != "$DEFAULT_MEMORY" ]] && fixed+=(--memory)
    [[ -n "$S_DISTRO" ]] && fixed+=(--distro)
    (( ${#fixed} )) && _warn "${(j:, :)fixed} only apply when the project VM starts; it is already running. To change them: exit its sessions (or: agent-shadow stop ${slug}), then run again."
  else
    _image_exists "$tag" || \
      _die "Base image '${tag}' not found.\n  Run 'agent-shadow init --distro ${distro}' first to build it."
    _image_warn_if_stale "$distro" "$tag"

    _heading "agent-shadow run"
    _info "Agent     : ${agent}"
    _info "Image     : ${tag}"
    _info "Workspace : ${workspace_root} → /workspace"
    _info "CWD inside: ${container_cwd}"
    _info "Network   : ${net}"
    (( egress_active )) && _info "Egress    : approval proxy (denied hosts open an Allow/Deny dialog)"
    _info "Home vol  : home-${slug} → /home/agent (rw)"
    _info "Mise vol  : ${MISE_VOLUME[$distro]} → /opt/mise (ro)"
    _info "VM        : ${cname} (shared by this workspace's sessions; ends with the last one)"

    # --env/--env-file go to this session only (on exec), not into the shared VM
    _session_container_args "$cname" "$net" "$workspace_root" "$slug" "$distro" /workspace 0
    vm_args=("${reply[@]}" "${egress_env[@]}")
    _info "Starting sandbox container…"   # the VM boot is silent and takes a few seconds
    if ! _vm_boot 0 "$cname" "$tag" "${vm_args[@]}"; then
      # Another session of this workspace started it at the same moment: this one joined it
      _require_same_network "$cname" "$net" "Stop it and run again:  agent-shadow stop ${slug}"
      _info "Attaching to ${cname} (another session of this workspace started it just now)"
    fi
  fi

  # Non-interactive commands (`run bash -c …`) get live egress progress lines;
  # interactive agents/shells don't (they would garble a full-screen UI).
  [[ "$agent" == bash && "${extra_args[1]:-}" == -c ]] && EGRESS_LIVE=1
  _info "Executing: ${shown//\%/%%}"   # %% so print -P shows % literally

  local -a exec_args=(--interactive "${tty_arg[@]}" --workdir "$container_cwd" --env "TERM=${TERM:-xterm-256color}")
  exec_args+=("${env_args[@]}" "${egress_env[@]}")
  _vm_session_cmd "${exec_cmd[@]}"
  # Isolated: after the last session, wait for the VM to end so its egress proxy stops too.
  local wait_s=0
  (( egress_active )) && wait_s=10

  # Warn on exit if files that can run code on the host changed; for isolated workspaces,
  # watch the proxy for hosts needing approval.
  _egress_session_run "$egress_active" "$slug" \
    _integrity_run "$workspace_root" _vm_exec_session "$wait_s" "$cname" "${exec_args[@]}" "$cname" "${reply[@]}"
}
