# image.zsh — builds agent-shadow's images from lib/agent-shadow/image/ and tells when one is
# older than its template.
#
# The base image is image/Containerfile plus the user's ~/.config/agent-shadow/Dockerfile.<distro>.append,
# inserted at the marker line. Pins (BASE_IMAGE_SHA, MISE_VERSION, MISE_SHA256_LINUX_ARM64) are passed
# as build arguments. After a build, the template's hash is stored per image tag; `run`, `start`,
# `doctor` and `init` warn (never rebuild) when the template has changed since.

typeset -g IMAGE_SRC="${${(%):-%x}:A:h}/image"
typeset -g IMAGE_STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/agent-shadow/images"
typeset -g IMAGE_APPEND_MARKER='# --- Dockerfile.<distro>.append is inserted here ---'

_base_tag()     { print -r -- "${AGENT_SHADOW_IMAGE_PREFIX}-base:$1"; }
_append_file()  { print -r -- "${CONF_DIR}/Dockerfile.$1.append"; }

# _default_distro_from_images : infer distro when --distro was omitted.
# Uses DEFAULT_DISTRO if its image exists (or if 0 or >=2 supported distros are built);
# if DEFAULT_DISTRO isn't built and exactly one supported distro image exists, uses that one.
_default_distro_from_images() {
  _image_exists "$(_base_tag "$DEFAULT_DISTRO")" && { print -r -- "$DEFAULT_DISTRO"; return 0; }
  local d
  local -a built=()
  for d in "${SUPPORTED_DISTROS[@]}"; do
    _image_exists "$(_base_tag "$d")" && built+=("$d")
  done
  if (( ${#built} == 1 )); then
    print -r -- "${built[1]}"
  else
    print -r -- "$DEFAULT_DISTRO"
  fi
}

# _image_exists <name:tag> : the image is in the local store (NAME may carry a registry prefix)
_image_exists() {
  if [[ "$AGENT_ENGINE" == container ]]; then
    command container image ls 2>/dev/null | awk -v n="${1%%:*}" -v t="${1##*:}" '
      NR == 1 && $1 ~ /^[A-Z]+$/ { next }
      ($1 == n || $1 ~ ("/" n "$")) && $2 == t { found = 1 }
      END { exit !found }'
  else
    _eng image inspect "$1" >/dev/null 2>&1
  fi
}

# _image_context <distro|proxy> <dir> : write the build context (Containerfile + scripts) to <dir>
_image_context() {
  local name="$1" dir="$2" line append
  rm -rf "$dir"; mkdir -p "$dir"
  if [[ "$name" == proxy ]]; then
    cp "${IMAGE_SRC}/proxy.Containerfile" "${dir}/Containerfile"
    return 0
  fi
  cp "${IMAGE_SRC}"/{as-agent,profile.sh,rm-guard.sh,entrypoint.sh,traffic-monitor.sh,traffic-filter.awk} "$dir/"
  append="$(_append_file "$name")"
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" == "$IMAGE_APPEND_MARKER" ]]; then
      [[ -f "$append" ]] || continue
      print -r -- "# --- from ${append} ---"
      cat "$append"; print
    else
      print -r -- "$line"
    fi
  done < "${IMAGE_SRC}/Containerfile" > "${dir}/Containerfile"
}

# _image_build_args <distro|proxy> : --build-arg list (sets reply)
_image_build_args() {
  local d="$1"; [[ "$d" == proxy ]] && d=ubuntu24
  local base="${BASE_IMAGE[$d]}"
  [[ -n "${BASE_IMAGE_SHA[$d]:-}" ]] && base="${base}@${BASE_IMAGE_SHA[$d]}"
  reply=(--build-arg "BASE_IMAGE=${base}")
  [[ "$1" == proxy ]] || reply+=(--build-arg "MISE_VERSION=${MISE_VERSION}" --build-arg "MISE_SHA256=${MISE_SHA256_LINUX_ARM64}" --build-arg "MISE_SHA256_X64=${MISE_SHA256_LINUX_X64}")
}

# _image_template_hash <distro|proxy> : SHA-256 of everything the build would use
_image_template_hash() {
  local ctx; ctx="$(mktemp -d "${TMPDIR:-/tmp}/agent-shadow-ctx.XXXXXX")"
  _image_context "$1" "$ctx"
  _image_build_args "$1"
  local f
  { for f in "$ctx"/*(N.on); do print -r -- "== ${f:t}"; cat "$f"; done; print -r -- "${reply[*]}"; } \
    | if command -v shasum >/dev/null 2>&1; then shasum -a 256; else sha256sum; fi | awk '{print $1}'
  rm -rf "$ctx"
}

_image_stamp_file() { print -r -- "${IMAGE_STATE_DIR}/${1//[:\/]/_}.template"; }

# _image_is_current <distro|proxy> <tag> : built by agent-shadow from the current template
_image_is_current() {
  local stamp; stamp="$(_image_stamp_file "$2")"
  [[ -f "$stamp" && "$(<"$stamp")" == "$(_image_template_hash "$1")" ]]
}

# _image_warn_if_stale <distro|proxy> <tag> : one warning line; never rebuilds
_image_warn_if_stale() {
  _image_is_current "$1" "$2" && return 0
  local how="agent-shadow init --force" why="agent-shadow was updated"
  if [[ "$1" != proxy ]]; then
    how+=" --distro $1"; why+=", or $(_append_file "$1") changed"
  fi
  _warn "Image '$2' was built from an older template (${why})."
  _warn "  It still works; to use the new template: ${how}"
  return 0
}

# _image_ensure <distro|proxy> <tag> <force> : build if missing (or forced), then record the template
_image_ensure() {
  local name="$1" tag="$2" force="${3:-0}"
  if _image_exists "$tag" && (( ! force )); then
    _ok "Image '${tag}' is already built."
    _image_warn_if_stale "$name" "$tag"
    return 0
  fi
  local ctx="${CONF_DIR}/build/${name}"
  _image_context "$name" "$ctx"
  [[ "$name" != proxy && -f "$(_append_file "$name")" ]] && _info "Adding your layers from $(_append_file "$name")"
  _image_build_args "$name"
  _info "Building image ${tag} (the first build downloads the base image and packages; this takes a few minutes)…"
  local rc=0 build_log=""
  if [[ "$AGENT_ENGINE" == container ]]; then
    build_log="$(mktemp "${TMPDIR:-/tmp}/agent-shadow-build.XXXXXX")"
    _eng build --tag "$tag" --file "${ctx}/Containerfile" "${reply[@]}" "$ctx" 2>&1 | tee "$build_log" || \
      rc=$(( ${pipestatus[1]:-1} ? ${pipestatus[1]:-1} : 1 ))
    # Apple container's internal BuildKit builder VM can remount /tmp read-only (e.g. after upgrades or disk glitches).
    # Reset the builder once and retry so users don't have to clean it up manually.
    if (( rc != 0 )) && grep -qi 'read-only file system' "$build_log" 2>/dev/null; then
      _warn "Apple 'container' builder hit a read-only filesystem error — resetting builder and retrying…"
      command container builder stop >/dev/null 2>&1 || true
      command container builder delete --force >/dev/null 2>&1 || true
      rc=0
      _eng build --tag "$tag" --file "${ctx}/Containerfile" "${reply[@]}" "$ctx" || rc=$?
    fi
    rm -f "$build_log"
  else
    _eng build --tag "$tag" --file "${ctx}/Containerfile" "${reply[@]}" "$ctx" || rc=$?
  fi
  (( rc == 0 )) || _die "Building '${tag}' failed (see the output above). Build files: ${ctx}"
  typeset -g IMAGE_BUILT=1
  mkdir -p "$IMAGE_STATE_DIR"
  _image_template_hash "$name" > "$(_image_stamp_file "$tag")"
  _ok "Image '${tag}' built."
}
