# cmd_register.zsh — `agent-shadow register` and `agent-shadow unregister`
# Creates an isolated network + persistent /root volume for a workspace.

# Safety: paths that must never be registered
readonly -a _FORBIDDEN_PATHS=("/" "$HOME" "/Users")

cmd_register() {
  local target_dir="" distro=""
  local isolated_flag=0 custom_net="" custom_subnet=""

  while (( $# )); do
    case "$1" in
      --distro|-d)   shift; distro="$1" ;;
      --isolated|-i) isolated_flag=1 ;;
      --network)     shift; custom_net="$1" ;;
      --subnet)      shift; custom_subnet="$1" ;;
      -*) _die "Unknown option for 'register': $1\n  Usage: agent-shadow register [dir] [--distro NAME] [--isolated | --network NAME] [--subnet CIDR]" ;;
      *)  target_dir="$1" ;;
    esac
    shift
  done

  _reject_isolated_custom_network "register" "$isolated_flag" "$custom_net"

  [[ -z "$target_dir" ]] && target_dir="$PWD"

  # Resolve symlinks + make absolute (zsh :A modifier)
  target_dir="${target_dir:A}"

  # Guardrails — refuse dangerous top-level paths
  for f in "${_FORBIDDEN_PATHS[@]}"; do
    [[ "$target_dir" == "$f" ]] && \
      _die "Refusing to register protected path: ${target_dir}\n  Registering '/', '\$HOME', or '/Users' is not allowed."
  done

  [[ ! -d "$target_dir" ]] && \
    _die "Directory does not exist: ${target_dir}"

  if [[ -z "$distro" ]]; then
    if _registry_lookup_path "$target_dir"; then
      distro="$REPLY_DISTRO"
    else
      distro="$(_default_distro_from_images)"
    fi
  fi
  distro="$(_resolve_distro "$distro")"

  local slug net vol_home
  slug="$(_registry_slug_for "$target_dir")"
  vol_home="home-${slug}"
  if [[ "$slug" != "$(_slugify "$target_dir")" ]] && ! _registry_lookup_path "$target_dir"; then
    _info "Another registered folder is already called '$(_slugify "$target_dir")'; this one gets '${slug}'."
  fi

  if [[ -n "$custom_net" ]]; then
    net="$custom_net"
  elif (( isolated_flag )); then
    net="shadow-${slug}-net"
  else
    net="shadow-net"
  fi

  _heading "agent-shadow register"
  _info "Path  : ${target_dir}"
  _info "Slug  : ${slug}"
  _info "Distro: ${distro}"
  _info "Net   : ${net} (isolated=${isolated_flag}${custom_subnet:+, subnet=${custom_subnet}})"
  _info "Home  : ${vol_home}"

  # Build network creation arguments
  local -a net_args=()
  # Isolated networks are host-only: no direct internet; egress goes through the approval proxy
  [[ -z "$custom_net" ]] && (( isolated_flag )) && net_args+=(--internal)
  [[ -n "$custom_subnet" ]] && net_args+=(--subnet "$custom_subnet")
  net_args+=("$net")

  # Create or ensure network exists
  _info "Ensuring network '${net}' exists…"
  _eng network create "${net_args[@]}" 2>/dev/null || \
    _warn "Network '${net}' may already exist — skipping."
  _ok "Network '${net}' ready."

  # Create persistent home volume
  _info "Creating volume '${vol_home}'…"
  _eng volume create "$vol_home" 2>/dev/null || \
    _warn "Volume '${vol_home}' may already exist — skipping."
  _ok "Volume '${vol_home}' ready."

  # Persist to registry
  _registry_add "$slug" "$target_dir" "$distro" "$net"
  _ok "Workspace registered: ${target_dir}"
  _info "  slug=${slug}  distro=${distro}  network=${net}"
  _info "Next: agent-shadow run <agent>"
}

cmd_unregister() {
  local target_dir="" purge=0
  while (( $# )); do
    case "$1" in
      --purge) purge=1 ;;
      -*) _die "Unknown option for 'unregister': $1\n  Usage: agent-shadow unregister [--purge] <dir>" ;;
      *)
        [[ -z "$target_dir" ]] || _die "Unexpected extra argument for 'unregister': $1"
        target_dir="$1" ;;
    esac
    shift
  done
  [[ -z "$target_dir" ]] && \
    _die "Usage: agent-shadow unregister [--purge] <dir>"

  # By registered path (the folder may already be deleted) or by slug.
  local slug reg_net
  if _registry_lookup_path "${target_dir:A}" || _registry_lookup_by_slug "$target_dir"; then
    slug="$REPLY_SLUG"; target_dir="$REPLY_ROOT"
    reg_net="$REPLY_NETWORK"   # remembered before the entry is gone (cleanup / --purge)
  else
    _die "'${target_dir}' is not a registered workspace (neither its path nor its slug).\n  Run 'agent-shadow list' to view registered workspaces."
  fi

  _heading "agent-shadow unregister"
  _info "Path: ${target_dir}"
  _info "Slug: ${slug}"

  # Start Apple's container service first, or a stopped service lists no
  # containers and the volume they hold stays in use.
  if (( purge )); then
    _ensure_container_system
  fi

  # _unregister_listed <name> : the container still exists (running or not)
  _unregister_listed() { _container_names -a | grep -xF -- "$1" >/dev/null; }

  # Own containers for this workspace (agents first, proxy last)
  local -a agents=() proxies=() leftovers=()
  local c
  for c in ${(f)"$(_container_names -a)"}; do
    _container_owner "$c" || continue
    [[ "$REPLY_SLUG" == "$slug" ]] || continue
    if [[ "$REPLY_ROLE" == proxy ]]; then proxies+=("$c"); else agents+=("$c"); fi
  done
  leftovers=("${agents[@]}" "${proxies[@]}")

  if (( purge )); then
    local -a failed=() existing=()
    for c in "${leftovers[@]}"; do
      _eng_stop "$c"
      # A session VM removes itself once stopped (or was already closing): gone is removed, and
      # only a container still listed after a failed rm is a failure.
      if ! _unregister_listed "$c"; then _ok "Removed container ${c}"; continue; fi
      _eng_rm_reported container "$c" _eng rm -f "$c" && continue
      if _unregister_listed "$c"; then failed+=("$c"); else _ok "Container ${c} is gone (it removed itself)"; fi
    done
    existing=(${(f)"$(_volume_names)"})
    if (( ${existing[(Ie)home-${slug}]} )); then
      _eng_rm_reported volume "home-${slug}" _eng volume rm "home-${slug}" || failed+=("home-${slug}")
    fi
    if [[ "$reg_net" == "shadow-${slug}-net" ]]; then
      existing=(${(f)"$(_network_names)"})
      if (( ${existing[(Ie)$reg_net]} )); then
        _eng_rm_reported network "$reg_net" _eng network rm "$reg_net" || failed+=("$reg_net")
      fi
    fi
    if (( ${#failed} )); then
      _warn "Registry entry kept for '${slug}' (${failed[*]} still left). Fix the issue above and re-run: agent-shadow unregister --purge ${slug}"
      return 1
    fi
    _registry_remove "$slug"
    _integrity_forget "$slug"
    rm -rf "$(_egress_ws_dir "$slug")" 2>/dev/null || true
    _ok "Workspace '${slug}' unregistered and purged."
    return 0
  fi

  _registry_remove "$slug"
  _integrity_forget "$slug"
  rm -rf "$(_egress_ws_dir "$slug")" 2>/dev/null || true
  _warn "Workspace removed from the registry."

  _info "Volumes and networks are NOT deleted automatically (pass --purge next time, or clean up manually):"
  (( ${#leftovers} )) && _info "  ${AGENT_ENGINE} rm -f ${leftovers[*]}      # first: they still use the volume"
  _info "  ${AGENT_ENGINE} volume rm home-${slug}"
  # Only a workspace-specific network (registered --isolated) is ours to delete;
  # never suggest deleting shadow-net or a custom shared network.
  if [[ "$reg_net" == "shadow-${slug}-net" ]]; then
    _info "  ${AGENT_ENGINE} network rm shadow-${slug}-net"
  fi
}
