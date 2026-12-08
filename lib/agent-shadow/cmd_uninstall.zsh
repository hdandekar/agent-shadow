# cmd_uninstall.zsh — `agent-shadow uninstall [--purge] [--yes]`
# Removes what agent-shadow created for the registered workspaces, and its config, one step at a time
# (containers, volumes, networks, images, config), each asked separately; --yes answers yes to all.
# Only resources of registered workspaces are touched: other tools' containers, volumes and networks
# may also be called agent-*, home-* or shadow-*. Images, toolchains and shadow-net are kept unless
# --purge. A removal that fails is reported, and then the config (the workspace registry: the only
# way to find these again) is kept, so running uninstall again finishes the job.
# Homebrew: run this first, then `brew uninstall agent-shadow` (Homebrew can't remove containers).

# _uninstall_step <title> <names…> : show one group and ask whether to remove it (yes with --yes).
# 0 = remove it; 1 = nothing to remove, or kept (remembered in UNINSTALL_KEPT).
_uninstall_step() {
  local title="$1"; shift
  (( $# )) || return 1
  _info "${title}: $*"
  (( UNINSTALL_YES )) && return 0
  print -n "  Remove? [y/N]: " >&2
  local ans; read -r ans || ans=n
  [[ "$ans" == [Yy] ]] && return 0
  _info "  Kept."
  UNINSTALL_KEPT+=("$@")
  return 1
}

# _uninstall_rm <kind> <name> <command…> : one removal; a failure is reported and remembered
_uninstall_rm() {
  local kind="$1" name="$2" out
  shift 2
  if out="$("$@" 2>&1)"; then
    _ok "Removed ${kind} ${name}"
  else
    out="${out##*$'\n'}"
    _warn "Could not remove ${kind} ${name}${out:+: ${out//\%/%%}}"
    UNINSTALL_FAILED+=("$name")
  fi
}

cmd_uninstall() {
  local purge=0
  typeset -g UNINSTALL_YES=0
  typeset -ga UNINSTALL_KEPT=() UNINSTALL_FAILED=()
  while (( $# )); do
    case "$1" in
      --purge) purge=1 ;;
      --yes|-y) UNINSTALL_YES=1 ;;
      *) _die "Unknown option for 'uninstall': $1\n  Usage: agent-shadow uninstall [--purge] [--yes]" ;;
    esac
    shift
  done
  (( UNINSTALL_YES )) || [[ -t 0 ]] || _die "Not a terminal: re-run with --yes to confirm."

  local -a slugs=() nets=()
  local slug abspath distro net
  if [[ -f "$REGISTRY" ]]; then
    while IFS='|' read -r slug abspath distro net; do
      [[ -z "$slug" || "$slug" == \#* ]] && continue
      slugs+=("$slug")
      [[ "$net" == "shadow-${slug}-net" ]] && nets+=("$net")
    done < "$REGISTRY"
  fi

  local -a cnames=() vnames=() mnames=() nnames=() inames=() existing
  local c v img
  for c in ${(f)"$(_container_names -a)"}; do _shadow_owns_container "$c" && cnames+=("$c"); done
  existing=(${(f)"$(_volume_names)"})
  for slug in "${slugs[@]}"; do (( ${existing[(Ie)home-${slug}]} )) && vnames+=("home-${slug}"); done
  if (( purge )); then
    # The toolchains, and the test suite's own (tests/e2e_test.zsh), by their exact names
    for v in ${(u)MISE_VOLUME} shadow-e2e-mise; do
      (( ${existing[(Ie)$v]} && ! ${mnames[(Ie)$v]} )) && mnames+=("$v")
    done
  fi
  existing=(${(f)"$(_network_names)"})
  for net in "${nets[@]}"; do (( ${existing[(Ie)$net]} )) && nnames+=("$net"); done
  (( purge )) && (( ${existing[(Ie)shadow-net]} )) && nnames+=(shadow-net)
  if (( purge )); then
    local -a candidates=("$PROXY_IMAGE" shadow-e2e-proxy:latest)
    for distro in "${SUPPORTED_DISTROS[@]}"; do candidates+=("$(_base_tag "$distro")" "shadow-e2e-base:${distro}"); done
    for img in ${(u)candidates}; do _image_exists "$img" && inames+=("$img"); done
  fi

  # A copy installed by ./install.sh is removed too; Homebrew's and a checkout's are not.
  local data_dir="${XDG_DATA_HOME:-$HOME/.local/share}/agent-shadow"
  local bin_link="${XDG_BIN_HOME:-$HOME/.local/bin}/agent-shadow"
  local local_install=0
  [[ "${_SCRIPT_DIR:h}" == "${data_dir:A}" ]] && local_install=1

  _heading "agent-shadow uninstall"
  (( UNINSTALL_YES )) || _info "One step at a time; each asks first. Your project folders are not touched."
  (( purge )) || _info "Images, the toolchain volume and shadow-net are kept (no re-download needed); --purge removes them too."

  # Containers first: they keep the volumes and networks in use
  if _uninstall_step "Containers (stopped first)" "${cnames[@]}"; then
    for c in "${cnames[@]}"; do
      _eng_stop "$c"
      _uninstall_rm container "$c" _eng rm -f "$c"
    done
  fi
  if _uninstall_step "Home volumes (agent logins, history, home state)" "${vnames[@]}"; then
    for v in "${vnames[@]}"; do _uninstall_rm volume "$v" _eng volume rm "$v"; done
  fi
  if _uninstall_step "Toolchain volumes (installed tools)" "${mnames[@]}"; then
    for v in "${mnames[@]}"; do _uninstall_rm volume "$v" _eng volume rm "$v"; done
  fi
  if _uninstall_step "Networks" "${nnames[@]}"; then
    for net in "${nnames[@]}"; do _uninstall_rm network "$net" _eng network rm "$net"; done
  fi
  if _uninstall_step "Images" "${inames[@]}"; then
    for img in "${inames[@]}"; do
      _uninstall_rm image "$img" _eng image rm "$img"
      rm -f "$(_image_stamp_file "$img")"
    done
  fi

  # The registry is the only way to find the workspaces' volumes and networks again: keep it while
  # any of them is left, so `uninstall` can be run again.
  local left=0
  for v in "${vnames[@]}" "${nnames[@]}" "${cnames[@]}"; do
    (( ${UNINSTALL_KEPT[(Ie)$v]} || ${UNINSTALL_FAILED[(Ie)$v]} )) && left=1
  done
  if (( left )); then
    _warn "Config kept (${CONF_DIR}): it lists the workspaces, so 'agent-shadow uninstall' can remove what is left later."
  else
    local -a what=("$CONF_DIR")
    (( local_install )) && what+=("$data_dir" "$bin_link")
    if _uninstall_step "Config (workspace registry, egress approvals)$( (( local_install )) && print ' and the program')" "${what[@]}"; then
      rm -rf "$CONF_DIR"
      if (( local_install )); then
        rm -rf "$data_dir"
        rm -f "$bin_link" "${XDG_DATA_HOME:-$HOME/.local/share}/zsh/site-functions/_agent-shadow"
      fi
      _ok "Removed the config$( (( local_install )) && print ' and the program')"
    fi
  fi

  if (( ${#UNINSTALL_FAILED} )); then
    _err "Some could not be removed: ${UNINSTALL_FAILED[*]}\n  Fix what the messages above say (e.g. a container still using them), then run 'agent-shadow uninstall' again."
    return 1
  fi
  if (( ${#UNINSTALL_KEPT} )); then
    _ok "Done; kept what you chose to keep."
  else
    _ok "agent-shadow removed."
  fi
  # Not while the config is kept: the program is what removes the rest later
  (( ! left )) && [[ "$_SCRIPT_DIR" == */Cellar/* ]] && _info "Now remove the program: brew uninstall agent-shadow"
  return 0
}
