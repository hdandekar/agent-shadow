# cmd_usage.zsh — `agent-shadow usage`: disk space taken by agent-shadow's images, volumes and containers.
# Only what agent-shadow owns is listed and counted: its images (by their names), the toolchain
# volume, and the registered workspaces' home volumes and containers (by the registry, never by a
# bare agent-*/home-* prefix: other tools use those names too). The engine's other images,
# containers and volumes are listed apart, with their sizes and their own total, and never counted
# as agent-shadow's or removed by it; the engine's own total for everything follows, so the rest of
# the space is accounted for.
# How each size is measured is in engine.zsh (_eng_image_parts and the helpers after it).

# _usage_pick_volumes : volume names on stdin -> "<name>\t<workspace>" for agent-shadow's own
_usage_pick_volumes() {
  local -a slugs=() mise=(${(u)MISE_VOLUME})
  local slug rest v
  if [[ -f "$REGISTRY" ]]; then
    while IFS='|' read -r slug rest; do
      [[ -z "$slug" || "$slug" == \#* ]] || slugs+=("$slug")
    done < "$REGISTRY"
  fi
  while IFS= read -r v; do
    [[ -n "$v" ]] || continue
    if (( ${mise[(Ie)$v]} )); then
      print -r -- "${v}"$'\t'"(toolchains, shared)"
    elif [[ "$v" == home-?* ]] && (( ${slugs[(Ie)${v#home-}]} )); then
      print -r -- "${v}"$'\t'"${v#home-}"
    fi
  done
}

# _usage_pick_containers : container names on stdin -> "<name>\t<workspace>" for agent-shadow's own
_usage_pick_containers() {
  local c
  while IFS= read -r c; do
    [[ -n "$c" ]] && _container_owner "$c" && print -r -- "${c}"$'\t'"${REPLY_SLUG}"
  done
  return 0
}

# _usage_others <owned name…> : names on stdin -> those agent-shadow doesn't own (not among the
# arguments), except Apple's image builder `buildkit`, which has its own line
_usage_others() {
  local -a owned=("$@")
  local n
  while IFS= read -r n; do
    [[ -n "$n" ]] || continue
    (( ${owned[(Ie)$n]} )) && continue
    [[ "$AGENT_ENGINE" == container && "$n" == buildkit ]] && continue
    print -r -- "$n"
  done
  return 0
}

# _usage_image_is <name> <tag…> : the stored image name is one of the tags, with or without a registry
# (Podman stores local builds as localhost/agent-base:ubuntu24, Apple pulled ones as docker.io/…)
_usage_image_is() {
  local n="$1" t; shift
  for t in "$@"; do [[ "$n" == "$t" || "$n" == */"$t" ]] && return 0; done
  return 1
}

# _usage_image_label <stored name> : shorter name for display: no docker.io/library/, a digest cut to 12
_usage_image_label() {
  local n="${1#docker.io/library/}"
  [[ "$n" == *@sha256:* ]] && n="${n%%@sha256:*}@${${n#*@sha256:}[1,12]}"
  print -r -- "$n"
}

# _usage_sum : "<key> <bytes>" lines on stdin -> their total, each key counted once
_usage_sum() {
  awk 'NF == 2 && $2 ~ /^[0-9]+$/ && !seen[$1]++ { t += $2 } END { printf "%.0f\n", t }'
}

# _usage_parts_size <"key bytes" lines> : their size for display, ? if there are none
_usage_parts_size() {
  if [[ -n "$1" ]]; then _human_bytes "$(print -r -- "$1" | _usage_sum)"; else print "?"; fi
}
_usage_row() { printf "%-38s %-26s %10s\n" "$1" "$2" "$(_human_bytes "${3:-}")"; }
_usage_head() { print -P "\n%B── $1 ──%b"; printf "%-38s %-26s %10s\n" NAME "${2:-WORKSPACE}" SIZE; }

cmd_usage() {
  (( $# == 0 )) || _die "Unknown option for 'usage': $1\n  Usage: agent-shadow usage"
  _registry_init

  local -a parts=() names=() own_imgs=() own_vols=() own_ctrs=() all_vols=() all_ctrs=() others=()
  local unknown=0 own_img_bytes=0 img distro p b line name ws
  if [[ "$AGENT_ENGINE" == container && ! -d "$(_apple_data_dir)" ]]; then
    _warn "Apple container's data folder was not found ($(_apple_data_dir)): sizes are unknown."
  fi

  _usage_head "Images"
  for distro in "${SUPPORTED_DISTROS[@]}"; do names+=("$(_base_tag "$distro")"); done
  names+=("$PROXY_IMAGE")
  for img in "${names[@]}"; do
    _image_exists "$img" || continue
    own_imgs+=("$img")
    p="$(_eng_image_parts "$img")"
    if [[ -n "$p" ]]; then
      parts+=(${(f)p}); b="$(print -r -- "$p" | _usage_sum)"; own_img_bytes=$(( own_img_bytes + b ))
    else
      b=""; unknown=1
    fi
    _usage_row "$img" "(shared)" "$b"
  done

  _usage_head "Volumes"
  all_vols=(${(f)"$(_volume_names)"})
  for line in ${(f)"$(print -rl -- "${all_vols[@]}" | _usage_pick_volumes)"}; do
    name="${line%%$'\t'*}" ws="${line#*$'\t'}"; own_vols+=("$name")
    b="$(_eng_volume_bytes "$name")"
    [[ -n "$b" ]] && parts+=("volume:${name} ${b}") || unknown=1
    _usage_row "$name" "$ws" "$b"
  done

  _usage_head "Containers"
  all_ctrs=(${(f)"$(_container_names -a)"})
  for line in ${(f)"$(print -rl -- "${all_ctrs[@]}" | _usage_pick_containers)"}; do
    name="${line%%$'\t'*}" ws="${line#*$'\t'}"; own_ctrs+=("$name")
    b="$(_eng_container_bytes "$name")"
    [[ -n "$b" ]] && parts+=("container:${name} ${b}") || unknown=1
    _usage_row "$name" "$ws" "$b"
  done

  print
  local total; total="$(print -rl -- "${parts[@]}" | _usage_sum)"
  # Docker/Podman report each image's size with the layers it shares with other images, and nothing
  # per layer: two images of agent-shadow's on one base count that base twice. Said, not guessed away.
  local own_note=""
  [[ "$AGENT_ENGINE" != container ]] && (( ${#own_imgs} > 1 )) && own_note=" (${AGENT_ENGINE} image sizes include layers they share, so this can be a little high)"
  print -r -- "agent-shadow uses $(_human_bytes "$total")$( (( unknown )) && print ' (sizes shown as ? are not included)')${own_note}"

  local -A all=()
  local k v
  while read -r k v; do [[ -n "$k" ]] && all[$k]="$v"; done < <(_eng_df_totals)

  # The engine's other images, containers and volumes: shown so the space is explained, never
  # counted above. Each row has the item's own size; the total counts an image part once, and not
  # at all if agent-shadow's images hold it (e2e's proxy and agent-proxy are one snapshot on Apple).
  # Docker/Podman give an image's size with the layers it shares with other images, so there the
  # images' part of the total is the engine's images total (each layer once) less agent-shadow's.
  local other_unknown=0 shared=0 kind key vminit="" boot i n_imgs=0 layers=""
  local -a oparts=() pk=()
  local -A counted=()
  for key in "${parts[@]%% *}"; do counted[$key]=1; done
  # Apple's own images: the ones in use get their own lines below; an older one is just an image to remove
  local used_vminit="" used_builder="" vminit_parts="" builder_parts="" old
  local -a old_refs=()
  if [[ "$AGENT_ENGINE" == container ]]; then
    while read -r k v; do
      case "$k" in vminit) used_vminit="$v" ;; builder) used_builder="$v" ;; esac
    done < <(_apple_used_images)
  fi
  for line in ${(f)"$(_eng_images_all)"}; do
    name="${line%%$'\t'*}" p="${line#*$'\t'}"
    _usage_image_is "$name" "${own_imgs[@]}" && continue
    [[ -n "$name" && ( "$name" == "$used_vminit" || "$name" == "$used_builder" ) ]] && continue
    old=0
    [[ -n "$used_vminit" && "$name" == "${used_vminit%:*}":* ]] && old=1
    [[ -n "$used_builder" && "$name" == "${used_builder%:*}":* ]] && old=1
    # Which boot image is in use is unknown: its own line, never offered for removal
    boot=0; [[ "$AGENT_ENGINE" == container && -z "$used_vminit" && "$name" == */apple/containerization/vminit:* ]] && boot=1
    pk=(${=p}) b="" kind=image
    if (( ${#pk} )); then
      b=0
      for (( i = 1; i < ${#pk}; i += 2 )); do
        b=$(( b + pk[i+1] ))
        (( boot )) && continue
        if (( ${+counted[${pk[i]}]} )); then kind="image, shared"; shared=1
        elif [[ "$AGENT_ENGINE" != container ]]; then counted[${pk[i]}]=1
        else counted[${pk[i]}]=1; oparts+=("${pk[i]} ${pk[i+1]}"); fi
      done
    fi
    if (( boot )); then vminit="${b:-?}"; continue; fi
    if (( old )); then
      old_refs+=("$name"); name="${name##*/}"
      [[ "$kind" == image ]] && kind="image, old"
    fi
    others+=("${kind}"$'\t'"$(_usage_image_label "$name")"$'\t'"${b}"); n_imgs=$(( n_imgs + 1 ))
  done
  if [[ "$AGENT_ENGINE" != container ]] && (( n_imgs )); then
    if [[ "${all[images]:-}" == <-> ]]; then
      oparts+=("images:others $(( all[images] > own_img_bytes ? all[images] - own_img_bytes : 0 ))")
      layers=" (images: ${AGENT_ENGINE}'s images total less agent-shadow's image sizes, so this can be a little low)"
    else
      other_unknown=1 layers=" (the images' part is unknown: ${AGENT_ENGINE} gave no total)"
    fi
  fi
  for name in ${(f)"$(print -rl -- "${all_vols[@]}" | _usage_others "${own_vols[@]}")"}; do
    b="$(_eng_volume_bytes "$name")"; others+=("volume"$'\t'"${name}"$'\t'"${b}")
    [[ -n "$b" ]] && oparts+=("volume:${name} ${b}")
  done
  for name in ${(f)"$(print -rl -- "${all_ctrs[@]}" | _usage_others "${own_ctrs[@]}")"}; do
    b="$(_eng_container_bytes "$name")"; others+=("container"$'\t'"${name}"$'\t'"${b}")
    [[ -n "$b" ]] && oparts+=("container:${name} ${b}")
  done
  if (( ${#others} )); then
    local eng_label="$AGENT_ENGINE"; [[ "$eng_label" == container ]] && eng_label="Apple container"
    _usage_head "Not agent-shadow's (other images, containers and volumes in ${eng_label})" KIND
    for line in "${others[@]}"; do
      kind="${line%%$'\t'*}" line="${line#*$'\t'}"; name="${line%%$'\t'*}" b="${line#*$'\t'}"
      [[ -n "$b" ]] || other_unknown=1
      _usage_row "$name" "$kind" "$b"
    done
    print
    print -r -- "Not agent-shadow's: $(_human_bytes "$(print -rl -- "${oparts[@]}" | _usage_sum)")$( (( other_unknown )) && print ' (sizes shown as ? are not included)')$( (( shared )) && print ' (an image marked shared holds data already counted: it is counted once)')${layers}; agent-shadow never removes these ('${AGENT_ENGINE} image rm NAME', '${AGENT_ENGINE} rm NAME', '${AGENT_ENGINE} volume rm NAME')."
    (( ${#old_refs} )) && print -r -- "Left by an older Apple container, no longer used: 'container image rm ${old_refs[*]}' removes it."
  fi

  if (( ${#all} )); then
    local engine_name="$AGENT_ENGINE"
    [[ "$engine_name" == container ]] && engine_name="Apple container"
    print -r -- "All of ${engine_name}: $(_human_bytes $(( ${all[images]:-0} + ${all[containers]:-0} + ${all[volumes]:-0} ))) (images $(_human_bytes "${all[images]:-}"), containers $(_human_bytes "${all[containers]:-}"), volumes $(_human_bytes "${all[volumes]:-}"))"
  fi
  # Apple's image builder (started by `container build`, so by init) is often the largest item
  if [[ "$AGENT_ENGINE" == container ]]; then
    b="$(_dir_bytes "$(_apple_data_dir)/containers/buildkit")"
    [[ -n "$b" ]] && print -r -- "Apple's image builder (used by init, not counted above): $(_human_bytes "$b"); 'container builder delete --force' frees it (init starts it again)."
    [[ -n "$vminit" ]] && print -r -- "Apple's VM boot image (vminit, starts every container; keep it, not counted above): $(_human_bytes "$vminit")."
    if [[ -n "$used_vminit" ]] && vminit_parts="$(_apple_hidden_image_parts "$used_vminit")"; then
      print -r -- "Apple's VM boot image (${used_vminit##*/}, starts every container; keep it, not counted above): $(_usage_parts_size "$vminit_parts")."
    fi
    if [[ -n "$used_builder" ]] && builder_parts="$(_apple_hidden_image_parts "$used_builder")"; then
      print -r -- "Apple's builder image (${used_builder##*/}, used by init; keep it, not counted above): $(_usage_parts_size "$builder_parts")."
    fi
    b="$(_dir_bytes "$(_apple_data_dir)/content")"
    [[ -n "$b" ]] && print -r -- "Compressed copies Apple container keeps of all images (not counted above): $(_human_bytes "$b")."
  fi
  return 0
}
