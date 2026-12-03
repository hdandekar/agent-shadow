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
