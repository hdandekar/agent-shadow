# engine.zsh — container engine abstraction: Apple `container` (macOS), `podman` / `docker` (Linux)
[[ -n "${_AGENT_SHADOW_ENGINE_LOADED:-}" ]] && return 0
typeset -g _AGENT_SHADOW_ENGINE_LOADED=1

# _detect_engine : select container engine (AGENT_SHADOW_ENGINE overrides auto-detection)
_detect_engine() {
  if [[ -n "${AGENT_SHADOW_ENGINE:-}" ]]; then
    case "$AGENT_SHADOW_ENGINE" in
      container|podman|docker) AGENT_ENGINE="$AGENT_SHADOW_ENGINE"; return 0 ;;
      *) _die "Unsupported AGENT_SHADOW_ENGINE '${AGENT_SHADOW_ENGINE}'. Expected: container, podman, or docker." ;;
    esac
  fi
  if [[ "$(uname -s)" == Darwin ]]; then
    AGENT_ENGINE="container"
  elif command -v podman >/dev/null 2>&1; then
    AGENT_ENGINE="podman"
  elif command -v docker >/dev/null 2>&1; then
    AGENT_ENGINE="docker"
  elif command -v container >/dev/null 2>&1; then
    AGENT_ENGINE="container"
  else
    AGENT_ENGINE="podman"
  fi
}

typeset -g AGENT_ENGINE=""
_detect_engine

_eng() {
  command "$AGENT_ENGINE" "$@"
}

_run() {
  _eng "$@"
}

_eng_needs_label_disable() {
  [[ "$AGENT_ENGINE" == (podman|docker) && "$(uname -s)" == Linux ]] || return 1
  [[ -r /sys/fs/selinux/enforce && "$(</sys/fs/selinux/enforce 2>/dev/null)" == 1 ]]
}

# Engine-specific container runtime args appended for workspace/store sessions (sets reply)
_eng_session_args() {
  reply=()
  [[ "$AGENT_ENGINE" == (podman|docker) ]] || return 0
  _eng_needs_label_disable && reply+=(--security-opt label=disable)
  local uid gid
  uid="$(id -u)"
  gid="$(id -g)"
  if [[ "$AGENT_ENGINE" == podman ]] && (( uid != 0 )); then
    reply+=(--userns=keep-id:uid=1000,gid=1000 --user 0:0 --cap-add=NET_RAW)
  elif [[ "$AGENT_ENGINE" == podman ]]; then
    reply+=(--cap-add=NET_RAW)
  elif (( uid != 0 )); then
    reply+=(--env "AGENT_HOST_UID=${uid}" --env "AGENT_HOST_GID=${gid}")
  fi
}

# Ensure container engine is installed and running.
_ensure_container_system() {
  case "$AGENT_ENGINE" in
    container)
      command -v container &>/dev/null || return 0
      if ! command container system status &>/dev/null; then
        _info "Starting container system service (container system start)…"
        command container system start || true
      fi
      ;;
    podman)
      command -v podman &>/dev/null || \
        _die "No container engine found. Install Podman (recommended, rootless) or Docker, e.g.:\n  sudo apt-get install -y podman"
      if ! command podman info >/dev/null 2>&1; then
        _die "Podman is installed but not ready ('podman info' failed).\n  Check 'podman info' or start the Podman service/machine."
      fi
      ;;
    docker)
      command -v docker &>/dev/null || \
        _die "Docker CLI not found. Install Docker or Podman."
      if ! command docker info >/dev/null 2>&1; then
        _die "Docker daemon is not running or not accessible.\n  Start Docker (e.g. 'sudo systemctl start docker') and ensure your user can access it."
      fi
      ;;
  esac
}

# Names of running containers, one per line (pass -a to include stopped ones).
# Apple `container` 1.x has no Go-template --format; its table's first column (ID)
# is the name given with --name.
_container_names() {
  if [[ "$AGENT_ENGINE" == container ]]; then
    command container ls "$@" 2>/dev/null | awk 'NR == 1 && $1 ~ /^[A-Z]+$/ { next } NF { print $1 }'
  else
    _eng ps "$@" --format '{{.Names}}' 2>/dev/null
  fi
}

# "<name> <ip>[,<ip>…]" per running container for Apple `container`, IPv4 masks stripped.
# Collects EVERY address on the row, however the runtime separates them ("a,b", "a, b", "a b").
_container_addrs() {
  command container ls 2>/dev/null | awk '
    NR == 1 && $1 ~ /^[A-Z]+$/ { next }
    NF {
      addrs = ""
      for (i = 2; i <= NF; i++) {
        n = split($i, part, ",")
        for (j = 1; j <= n; j++) {
          a = part[j]
          if (a == "") continue
          v4 = (a ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/)
          v6 = 0
          if (a ~ /^[0-9a-fA-F:]+(\/[0-9]+)?$/) { t = a; c = gsub(/:/, ":", t); v6 = (a ~ /::/ || c == 7) }
          if (!v4 && !v6) continue
          sub(/\/[0-9]+$/, "", a)
          addrs = addrs (addrs == "" ? "" : ",") a
        }
      }
      print $1, addrs
    }'
}

# Addresses of a running container ("ip,ip"), empty if not running / none listed.
_container_ips() {
  if [[ "$AGENT_ENGINE" == container ]]; then
    _container_addrs | awk -v n="$1" '$1 == n { print $2; exit }'
  else
    _eng inspect -f '{{range .NetworkSettings.Networks}}{{println .IPAddress}}{{println .GlobalIPv6Address}}{{end}}' "$1" 2>/dev/null | awk '
      NF {
        a = $1
        v4 = (a ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/)
        t = a; c = gsub(/:/, ":", t)
        v6 = (a ~ /^[0-9a-fA-F:]+$/ && (a ~ /::/ || c == 7))
        if (v4 || v6) out = out (out == "" ? "" : ",") a
      }
      END { print out }'
  fi
}

# _format_uptime <seconds> : compact duration ("12s", "5m", "2h 15m", "1d 11h")
_format_uptime() {
  local s="$1"
  [[ "$s" == <-> ]] || return 0
  if (( s < 60 )); then
    print -r -- "${s}s"
  elif (( s < 3600 )); then
    print -r -- "$(( s / 60 ))m"
  elif (( s < 86400 )); then
    local h=$(( s / 3600 )) m=$(( (s % 3600) / 60 ))
    (( m > 0 )) && print -r -- "${h}h ${m}m" || print -r -- "${h}h"
  else
    local d=$(( s / 86400 )) h=$(( (s % 86400) / 3600 ))
    (( h > 0 )) && print -r -- "${d}d ${h}h" || print -r -- "${d}d"
  fi
}

# _iso_uptime <utc-iso-timestamp> : "up <duration>" from an ISO-8601 UTC timestamp, empty if unparseable
_iso_uptime() {
  local raw="$1" clean ts diff
  [[ "$raw" == *Z ]] || return 0
  clean="${raw%Z}"
  clean="${clean%%.*}"
  zmodload zsh/datetime 2>/dev/null || return 0
  ts="$(TZ=UTC0 strftime -r "%Y-%m-%dT%H:%M:%S" "$clean" 2>/dev/null || true)"
  [[ "$ts" == <-> ]] || return 0
  diff=$(( EPOCHSECONDS - ts ))
  (( diff >= 0 )) || return 0
  print -r -- "up $(_format_uptime "$diff")"
}

# _format_res <cpus> <mem> : compact resource string ("4c / 4G"), empty if neither is set
_format_res() {
  local cpus="$1" mem="$2" c="" m=""
  if [[ -n "$cpus" && "$cpus" != "0" ]]; then
    c="$(awk -v v="$cpus" 'BEGIN { if (v + 0 > 0) printf "%g", v + 0 }')"
    [[ -n "$c" ]] && c="${c}c"
  fi
  if [[ "$mem" == <-> ]]; then
    if (( mem >= 1073741824 )); then
      m="$(awk -v b="$mem" 'BEGIN { g = b / 1073741824; if (b % 1073741824 == 0) printf "%dG", g; else printf "%.1fG", g }')"
    elif (( mem >= 1048576 )); then
      m="$(( mem / 1048576 ))M"
    elif (( mem > 0 )); then
      m="${mem}B"
    fi
  elif [[ -n "$mem" ]]; then
    m="$(print -r -- "$mem" | awk '{
      s = $0; gsub(/[[:space:]]/, "", s)
      if (!match(s, /^[0-9]+(\.[0-9]+)?/)) exit
      n = substr(s, 1, RLENGTH) + 0; u = toupper(substr(s, RLENGTH + 1))
      if (n <= 0) exit
      if (u == "MB" || u == "MIB") {
        if (n >= 1024) { if (n % 1024 == 0) printf "%dG", n / 1024; else printf "%.1fG", n / 1024 }
        else printf "%gM", n
      } else if (u == "GB" || u == "GIB") {
        printf "%gG", n
      } else if (u == "KB" || u == "KIB") {
        printf "%gK", n
      } else if (u == "TB" || u == "TIB") {
        printf "%gT", n
      }
    }')"
  fi
  if [[ -n "$c" && -n "$m" ]]; then
    print -r -- "${c} / ${m}"
  elif [[ -n "${c}${m}" ]]; then
    print -r -- "${c:-$m}"
  fi
}

# _format_docker_status <status> : compact uptime from Docker/Podman Status ("Up 2 hours" -> "up 2h")
_format_docker_status() {
  local s="$1"
  s="${s%% \(*}"
  if [[ "$s" == Up\ * ]]; then
    s="${s#Up }"
    s="${s/Less than a second/<1s}"
    s="${s/About a minute/~1m}"
    s="${s/About an hour/~1h}"
    s="${s/a minute/1m}"
    s="${s/an hour/1h}"
    s="$(print -r -- "$s" | sed -E 's/ seconds?/s/g; s/ minutes?/m/g; s/ hours?/h/g; s/ days?/d/g; s/ weeks?/w/g; s/ months?/mo/g')"
    print -r -- "up ${s}"
  else
    print -r -- "${s:l}"
  fi
}

# _format_ports <ports> : compact published ports ("127.0.0.1:3000->3000/tcp" -> "127.0.0.1:3000->3000")
_format_ports() {
  local p="$1"
  [[ -n "$p" ]] || return 0
  print -r -- "$p" | sed -E 's|/tcp||g; s/[[:space:]]*,[[:space:]]*/, /g'
}

# _apple_ls_parse : parse `container ls` table lines on stdin into |-delimited info rows
_apple_ls_parse() {
  local name state ips cpus mem started up res
  awk '
    NR == 1 && $1 ~ /^[A-Z]+$/ { next }
    NF {
      name = $1; state = ""; ips = ""; cpus = ""; mem = ""; started = ""
      for (i = 2; i <= NF; i++) {
        if ($i ~ /^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}/) {
          started = $i
          continue
        }
        if ($i ~ /^[0-9]+(\.[0-9]+)?$/ && (i + 1) <= NF && toupper($(i + 1)) ~ /^(B|KB|KIB|MB|MIB|GB|GIB|TB|TIB)$/) {
          mem = $i " " $(i + 1)
          if (i > 2 && $(i - 1) ~ /^[0-9]+(\.[0-9]+)?$/) cpus = $(i - 1)
          i++
          continue
        }
        if (toupper($i) ~ /^[0-9]+(\.[0-9]+)?(B|KB|KIB|MB|MIB|GB|GIB|TB|TIB)$/) {
          mem = $i
          if (i > 2 && $(i - 1) ~ /^[0-9]+(\.[0-9]+)?$/) cpus = $(i - 1)
          continue
        }
        if (state == "" && $i ~ /^(running|stopped|exited|starting|stopping|created)$/) {
          state = $i
          continue
        }
        n = split($i, part, ",")
        for (j = 1; j <= n; j++) {
          a = part[j]
          if (a == "") continue
          v4 = (a ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/)
          v6 = 0
          if (a ~ /^[0-9a-fA-F:]+(\/[0-9]+)?$/) { t = a; c = gsub(/:/, ":", t); v6 = (a ~ /::/ || c == 7) }
          if (!v4 && !v6) continue
          sub(/\/[0-9]+$/, "", a)
          ips = ips (ips == "" ? "" : ",") a
        }
      }
      printf "%s|%s|%s|%s|%s|%s|_\n", name, state, ips, cpus, mem, started
    }' | while IFS='|' read -r name state ips cpus mem started _; do
    up="$(_iso_uptime "$started")"
    [[ -n "$up" ]] && state="$up" || state="${state:-running}"
    res="$(_format_res "$cpus" "$mem")"
    printf '%s|%s|%s|%s|||_\n' "$name" "$state" "$ips" "$res"
  done
}

# _container_list_info : one |-delimited line per running container:
#   <name>|<state>|<ips>|<res>|<network>|<ports>|_
# Apple `container` uses one `container ls` table parse; Docker/Podman use `ps` plus `inspect`
# only for owned workspace containers.
_container_list_info() {
  if [[ "$AGENT_ENGINE" == container ]]; then
    command container ls 2>/dev/null | _apple_ls_parse || true
    return 0
  fi

  local name cstatus nets ports state ips nano mem res
  _eng ps --format '{{.Names}}|{{.Status}}|{{.Networks}}|{{.Ports}}|_' 2>/dev/null | \
    while IFS='|' read -r name cstatus nets ports _; do
      [[ -n "$name" ]] || continue
      state="$(_format_docker_status "$cstatus")"
      [[ -n "$state" ]] || state="running"
      ports="$(_format_ports "$ports")"
      ips="" res=""
      if _container_owner "$name" 2>/dev/null; then
        ips="$(_container_ips "$name")"
        IFS='|' read -r nano mem <<< "$(_eng inspect --format '{{.HostConfig.NanoCpus}}|{{.HostConfig.Memory}}' "$name" 2>/dev/null || true)"
        if [[ "$nano" == <-> ]] && (( nano > 0 )); then
          nano="$(awk -v n="$nano" 'BEGIN { printf "%g", n / 1e9 }')"
        else
          nano=""
        fi
        res="$(_format_res "$nano" "$mem")"
      fi
      printf '%s|%s|%s|%s|%s|%s|_\n' "$name" "$state" "$ips" "$res" "$nets" "$ports"
    done || true
}

_volume_names() {
  if [[ "$AGENT_ENGINE" == container ]]; then
    command container volume ls 2>/dev/null | awk 'NR == 1 && $1 ~ /^[A-Z]+$/ { next } NF { print $1 }'
  else
    _eng volume ls --format '{{.Name}}' 2>/dev/null
  fi
}

_network_names() {
  if [[ "$AGENT_ENGINE" == container ]]; then
    command container network ls 2>/dev/null | awk 'NR == 1 && $1 ~ /^[A-Z]+$/ { next } NF { print $1 }'
  else
    _eng network ls --format '{{.Name}}' 2>/dev/null
  fi
}

_net_exists() {
  case "$AGENT_ENGINE" in
    container) [[ -n "$(command container network inspect "$1" 2>/dev/null | grep '"id"')" ]] ;;
    *)         _eng network inspect "$1" >/dev/null 2>&1 ;;
  esac
}

_net_subnet() {
  case "$AGENT_ENGINE" in
    container)
      command container network inspect "$1" 2>/dev/null | grep -m1 '"ipv4Subnet"' | cut -d'"' -f4
      ;;
    docker)
      _eng network inspect "$1" --format '{{range .IPAM.Config}}{{if .Subnet}}{{.Subnet}}{{"\n"}}{{end}}{{end}}' 2>/dev/null | head -n1
      ;;
    podman)
      local sn
      sn="$(_eng network inspect "$1" --format '{{range .Subnets}}{{if .Subnet}}{{.Subnet}}{{"\n"}}{{end}}{{end}}' 2>/dev/null | head -n1)"
      [[ -n "$sn" ]] || sn="$(_eng network inspect "$1" 2>/dev/null | grep -m1 -i '"subnet"' | cut -d'"' -f4)"
      print -r -- "$sn"
      ;;
  esac
}

_net_gateway() {
  case "$AGENT_ENGINE" in
    container)
      command container network inspect "$1" 2>/dev/null | grep -m1 '"ipv4Gateway"' | cut -d'"' -f4
      ;;
    docker)
      _eng network inspect "$1" --format '{{range .IPAM.Config}}{{if .Gateway}}{{.Gateway}}{{"\n"}}{{end}}{{end}}' 2>/dev/null | head -n1
      ;;
    podman)
      local gw
      gw="$(_eng network inspect "$1" --format '{{range .Subnets}}{{if .Gateway}}{{.Gateway}}{{"\n"}}{{end}}{{end}}' 2>/dev/null | head -n1)"
      [[ -n "$gw" ]] || gw="$(_eng network inspect "$1" 2>/dev/null | grep -m1 -i '"gateway"' | cut -d'"' -f4)"
      print -r -- "$gw"
      ;;
  esac
}

_net_is_internal() {
  case "$AGENT_ENGINE" in
    container)
      command container network inspect "$1" 2>/dev/null | grep '"mode"[[:space:]]*:[[:space:]]*"hostOnly"' >/dev/null
      ;;
    docker)
      [[ "$(_eng network inspect "$1" --format '{{.Internal}}' 2>/dev/null)" == "true" ]]
      ;;
    podman)
      _eng network inspect "$1" --format '{{.Internal}}' 2>/dev/null | grep -ixF 'true' >/dev/null || \
        _eng network inspect "$1" 2>/dev/null | grep -E '"internal"[[:space:]]*:[[:space:]]*true' >/dev/null
      ;;
  esac
}

_eng_stop() {
  if [[ "$AGENT_ENGINE" == container ]]; then
    command container stop "$1" >/dev/null 2>&1 || true
  else
    _eng stop -t 2 "$1" >/dev/null 2>&1 || true
  fi
}

_eng_rm() {
  _eng rm "$@" >/dev/null 2>&1 || true
}

# _eng_rm_reported <kind> <name> <command…> : run a resource removal, print status, return 1 on error
_eng_rm_reported() {
  local kind="$1" name="$2" out
  shift 2
  if out="$("$@" 2>&1)"; then
    _ok "Removed ${kind} ${name}"
    return 0
  else
    out="${out##*$'\n'}"
    _warn "Could not remove ${kind} ${name}${out:+: ${out//\%/%%}}"
    return 1
  fi
}

_eng_proxy_start() {
  local pname="$1" net="$2" dir="$3"
  local -a common_args=(
    --name "$pname"
    --volume "${dir}:/cfg:ro"
    --cpus 1
    --memory 512m
  )
  _eng_needs_label_disable && common_args+=(--security-opt label=disable)
  if [[ "$AGENT_ENGINE" == docker ]]; then
    _eng create --network shadow-net "${common_args[@]}" "$PROXY_IMAGE" >/dev/null || return 1
    _eng network connect "$net" "$pname" >/dev/null || { _eng_rm -f "$pname"; return 1; }
    _eng start "$pname" >/dev/null || { _eng_rm -f "$pname"; return 1; }
  else
    _eng run --detach --network shadow-net --network "$net" "${common_args[@]}" "$PROXY_IMAGE" >/dev/null
  fi
}

# ---------------------------------------------------------------------------
# Disk use (`agent-shadow usage`). Sizes are bytes; no output means unknown.
# Apple `container` 1.x reports no size per image, container or volume: `image ls` has only the
# compressed variant size, `volume ls` the volume's capacity (512 GiB), and `system df` only totals
# for everything. So on macOS they are measured with du in its data folder, where each item has
# its own folder: containers/<name>, volumes/<name>, snapshots/<variant digest> (an image unpacked).
# That layout is Apple's and undocumented: whatever is not found there is reported as unknown,
# never guessed. Docker and Podman report every size themselves (their folders are root's).
# ---------------------------------------------------------------------------
_apple_data_dir() {
  print -r -- "${AGENT_SHADOW_CONTAINER_DATA:-$HOME/Library/Application Support/com.apple.container}"
}

# _dir_bytes <dir> : space a folder takes on disk (allocated blocks: a sparse disk image counts
# what it holds, not its capacity); nothing if there is no such folder
_dir_bytes() {
  [[ -d "$1" ]] || return 0
  local kb
  kb="$(command du -sk -x "$1" 2>/dev/null | awk 'NR == 1 { print $1 }')" || true
  [[ "$kb" == <-> ]] && print -r -- $(( kb * 1024 ))
  return 0
}

# _size_to_bytes <size> : a size as engines print it ("852.1MB", "4.33 GB", "1.5GiB", "0B") in bytes
_size_to_bytes() {
  print -r -- "$1" | awk '{
    s = $0; gsub(/[[:space:]]/, "", s)
    if (!match(s, /^[0-9]+(\.[0-9]+)?/)) exit
    n = substr(s, 1, RLENGTH); u = toupper(substr(s, RLENGTH + 1))
    m[""] = 1; m["B"] = 1
    m["K"] = m["KB"] = 1e3; m["M"] = m["MB"] = 1e6; m["G"] = m["GB"] = 1e9; m["T"] = m["TB"] = 1e12
    m["KIB"] = 1024; m["MIB"] = 1048576; m["GIB"] = 1073741824; m["TIB"] = 1099511627776
    if (!(u in m)) exit
    printf "%.0f\n", n * m[u]
  }'
}

# _human_bytes <bytes> : "189 MB", "1.66 GB" (decimal units, as the engines print them); "?" if unknown
_human_bytes() {
  [[ "$1" == <-> ]] || { print -r -- "?"; return 0; }
  awk -v b="$1" 'BEGIN {
    split("B kB MB GB TB PB", u, " "); i = 1
    while (b >= 1000 && i < 6) { b /= 1000; i++ }
    if (i == 1) printf "%d B\n", b
    else if (b < 10) printf "%.2f %s\n", b, u[i]
    else if (b < 100) printf "%.1f %s\n", b, u[i]
    else printf "%.0f %s\n", b, u[i]
  }'
}

# _eng_image_parts <name:tag> : "<key> <bytes>" per stored part of an image. Images can share a part
# (agent-proxy and shadow-e2e-proxy are one snapshot on Apple container): totals count a key once.
_eng_image_parts() {
  local tag="$1" d b
  if [[ "$AGENT_ENGINE" == container ]]; then
    command -v jq >/dev/null 2>&1 || return 0   # part of macOS since 15
    [[ -n "${_APPLE_IMAGES_JSON:-}" ]] || typeset -g _APPLE_IMAGES_JSON="$(command container image ls --format json 2>/dev/null || true)"
    for d in ${(f)"$(print -r -- "$_APPLE_IMAGES_JSON" | jq -r --arg t "$tag" '
        .[]? | select(.configuration.name as $n | $n == $t or ($n | endswith("/" + $t)))
        | .variants[]?.digest // empty' 2>/dev/null || true)"}; do
      d="${d#sha256:}"
      b="$(_dir_bytes "$(_apple_data_dir)/snapshots/${d}")"
      [[ -n "$b" ]] && print -r -- "${d} ${b}"
    done
    return 0
  fi
  _eng image inspect --format '{{.Id}} {{.Size}}' "$tag" 2>/dev/null | awk 'NF == 2 && $2 ~ /^[0-9]+$/' || true
}

# _eng_images_all : every image in the engine, one line each: "<name>\t<key> <bytes>[ <key> <bytes>…]",
# keys as _eng_image_parts gives them, so a part shared with another image is recognised. An image
# whose size is not found has nothing after the tab. Names are as the engine stores them (with
# their registry: docker.io/library/ubuntu:24.04, localhost/agent-base:ubuntu24).
_eng_images_all() {
  local n ds d b out
  if [[ "$AGENT_ENGINE" == container ]]; then
    command -v jq >/dev/null 2>&1 || return 0
    [[ -n "${_APPLE_IMAGES_JSON:-}" ]] || typeset -g _APPLE_IMAGES_JSON="$(command container image ls --format json 2>/dev/null || true)"
    print -r -- "$_APPLE_IMAGES_JSON" | jq -r '.[]? | (.configuration.name // empty) + "\t" + ([.variants[]?.digest // empty] | join(" "))' 2>/dev/null |
    while IFS=$'\t' read -r n ds; do
      [[ -n "$n" ]] || continue
      out=""
      for d in ${=ds}; do   # only the variants unpacked here have a snapshot (one platform of a multi-platform image)
        d="${d#sha256:}"; b="$(_dir_bytes "$(_apple_data_dir)/snapshots/${d}")"
        [[ -n "$b" ]] && out+="${out:+ }${d} ${b}"
      done
      print -r -- "${n}"$'\t'"${out}"
    done || true
    return 0
  fi
  local -a names=() ids=()
  local id
  while IFS='|' read -r n id; do
    [[ -n "$id" ]] || continue
    [[ "$n" == *"<none>"* ]] && n="<none>@${${id#sha256:}[1,12]}"
    names+=("$n"); ids+=("$id")
  done < <(_eng image ls --no-trunc --format '{{.Repository}}:{{.Tag}}|{{.ID}}' 2>/dev/null || true)
  (( ${#ids} )) || return 0
  local -A size=()
  while read -r id b; do
    [[ "$b" == <-> ]] && size[${id#sha256:}]="${id} ${b}"
  done < <(_eng image inspect --format '{{.Id}} {{.Size}}' "${(u)ids[@]}" 2>/dev/null || true)
  local i
  for (( i = 1; i <= ${#ids}; i++ )); do
    print -r -- "${names[i]}"$'\t'"${size[${ids[i]#sha256:}]:-}"
  done
}

# Apple container uses two images itself, which `image ls` hides: the VM boot image (vminit) and the
# image builder's. Only the versions in use are hidden: after an upgrade the old one shows up in
# `image ls`. Each container has its own copy of the boot image, so none needs the old image.
# _apple_used_images : "vminit <ref>" and "builder <ref>", the ones in use; nothing if unknown
_apple_used_images() {
  command -v jq >/dev/null 2>&1 || return 0
  command container system property list --format json 2>/dev/null | jq -r '
    "vminit \(.vminit.image // empty)", "builder \(.build.image // empty)"' 2>/dev/null || true
}

# _apple_hidden_image_parts <ref> : "<snapshot> <bytes>" per unpacked part, as _eng_image_parts, for
# an image the CLI doesn't list: read from Apple's data folder (state.json: reference -> index
# digest; the index lists the variants). Fails if the image isn't stored here.
_apple_hidden_image_parts() {
  local dir="$(_apple_data_dir)" idx d b
  idx="$(jq -r --arg r "$1" '.[$r].digest // empty' "${dir}/state.json" 2>/dev/null)" || return 1
  [[ -n "$idx" ]] || return 1
  for d in ${(f)"$(jq -r '.manifests[]?.digest // empty' "${dir}/content/blobs/sha256/${idx#sha256:}" 2>/dev/null || true)"}; do
    d="${d#sha256:}"; b="$(_dir_bytes "${dir}/snapshots/${d}")"
    [[ -n "$b" ]] && print -r -- "${d} ${b}"
  done
  return 0
}

# _eng_container_bytes <name> : on Apple container the VM's whole disk (its copy of the image's
# filesystem included); on Docker/Podman what the container wrote on top of its image
_eng_container_bytes() {
  if [[ "$AGENT_ENGINE" == container ]]; then
    _dir_bytes "$(_apple_data_dir)/containers/$1"
  else
    _eng container inspect --size --format '{{.SizeRw}}' "$1" 2>/dev/null | awk 'NR == 1 && /^[0-9]+$/' || true
  fi
}

# _eng_volume_bytes <name> : space the volume uses (not its capacity)
_eng_volume_bytes() {
  if [[ "$AGENT_ENGINE" == container ]]; then
    _dir_bytes "$(_apple_data_dir)/volumes/$1"
    return 0
  fi
  # Docker and Podman give volume sizes only in `system df -v` (one call for all volumes)
  [[ -n "${_ENG_DF_VERBOSE+x}" ]] || typeset -g _ENG_DF_VERBOSE="$(_eng system df -v 2>/dev/null || true)"
  local s
  s="$(print -r -- "$_ENG_DF_VERBOSE" | awk -v n="$1" '
    /^Local Volumes space usage/ { on = 1; next }
    on && /:[[:space:]]*$/       { on = 0 }          # the next section title
    on && NF >= 3 && $1 == n     { print $NF; exit }')"
  [[ -n "$s" ]] && _size_to_bytes "$s"
  return 0
}

# _eng_df_totals : "images|containers|volumes <bytes>": the engine's own totals, for everything in it
_eng_df_totals() {
  if [[ "$AGENT_ENGINE" == container ]]; then
    command -v jq >/dev/null 2>&1 || return 0
    command container system df --format json 2>/dev/null | jq -r '
      "images \(.images.sizeInBytes)", "containers \(.containers.sizeInBytes)", "volumes \(.volumes.sizeInBytes)"' \
      2>/dev/null | awk '$2 ~ /^[0-9]+$/' || true
    return 0
  fi
  local t s b k
  _eng system df --format '{{.Type}}|{{.Size}}' 2>/dev/null | while IFS='|' read -r t s; do
    case "$t" in
      Images) k=images ;;
      Containers) k=containers ;;
      "Local Volumes") k=volumes ;;
      *) continue ;;
    esac
    b="$(_size_to_bytes "$s")"
    [[ -n "$b" ]] && print -r -- "$k $b"
  done || true
}
