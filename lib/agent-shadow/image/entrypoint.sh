#!/bin/sh
# entrypoint.sh — runs once as root when the container starts (container exec does not run it)
if [ "${AGENT_SHADOW_TRAFFIC_CLEAR:-}" = "1" ]; then
  chattr -a /home/agent/.traffic.log 2>/dev/null || true
  truncate -s 0 /home/agent/.traffic.log 2>/dev/null || true
  chattr +a /home/agent/.traffic.log 2>/dev/null || true
  exit 0
fi

agent_uid="$(id -u agent 2>/dev/null || echo 1000)"
agent_gid="$(id -g agent 2>/dev/null || echo 1000)"
want_uid="${AGENT_HOST_UID:-$agent_uid}"
want_gid="${AGENT_HOST_GID:-$agent_gid}"

# Align 'agent' UID/GID with the Linux host user when needed (Docker/Podman bind mounts preserve UID)
if [ "$want_uid" -gt 0 ] 2>/dev/null && [ "$want_gid" -gt 0 ] 2>/dev/null; then
  if [ "$want_gid" != "$agent_gid" ]; then
    groupmod -o -g "$want_gid" agent 2>/dev/null || true
    agent_gid="$want_gid"
  fi
  if [ "$want_uid" != "$agent_uid" ]; then
    usermod -o -u "$want_uid" agent 2>/dev/null || true
    agent_uid="$want_uid"
    chown -R "${agent_uid}:${agent_gid}" /home/agent 2>/dev/null || true
  fi
fi

# Migrate / make writable persistent home, writable mise-store, and /tmp/mise
if [ -d /home/agent ] && [ "$(stat -c '%u:%g' /home/agent 2>/dev/null || echo 0:0)" != "${agent_uid}:${agent_gid}" ]; then
  chown -R "${agent_uid}:${agent_gid}" /home/agent 2>/dev/null || true
fi
if [ -w /opt/mise ] && [ "$(stat -c '%u:%g' /opt/mise 2>/dev/null || echo 0:0)" != "${agent_uid}:${agent_gid}" ]; then
  chown -R "${agent_uid}:${agent_gid}" /opt/mise 2>/dev/null || true
fi
if [ -d /tmp/mise ] && [ "$(stat -c '%u:%g' /tmp/mise 2>/dev/null || echo 0:0)" != "${agent_uid}:${agent_gid}" ]; then
  chown -R "${agent_uid}:${agent_gid}" /tmp/mise 2>/dev/null || true
fi

# Rust from the shared toolchains: rustup and its commands (cargo, rustc, …) are in
# /opt/mise/cargo/bin, but mise runs them from $CARGO_HOME/bin, which is in this project's
# /home/agent. Link the ones the project doesn't have itself, and drop links to removed ones.
cargo_bin=/home/agent/.cargo/bin
if [ -d /opt/mise/cargo/bin ]; then
  mkdir -p "$cargo_bin"
  for tool in /opt/mise/cargo/bin/*; do
    [ -e "$tool" ] || continue
    link="$cargo_bin/${tool##*/}"
    [ -e "$link" ] || [ -L "$link" ] || ln -s "$tool" "$link"
  done
fi
if [ -d "$cargo_bin" ]; then
  for link in "$cargo_bin"/*; do
    case "$(readlink "$link" 2>/dev/null)" in
      /opt/mise/cargo/bin/*) [ -e "$link" ] || rm -f "$link" ;;
    esac
  done
  chown -h "${agent_uid}:${agent_gid}" /home/agent/.cargo "$cargo_bin" "$cargo_bin"/* 2>/dev/null || true
fi

if [ "${AGENT_SHADOW_NO_TRAFFIC:-}" != "1" ]; then
  touch /home/agent/.traffic.log 2>/dev/null || true
  chown 0:0 /home/agent/.traffic.log 2>/dev/null || true
  chmod 644 /home/agent/.traffic.log 2>/dev/null || true
  chattr +a /home/agent/.traffic.log 2>/dev/null || true
  if command -v tcpdump >/dev/null 2>&1; then
    (/usr/local/bin/traffic-monitor.sh >/dev/null 2>&1 &)
  fi
elif [ -f /home/agent/.traffic.log ]; then
  chmod 644 /home/agent/.traffic.log 2>/dev/null || true
fi

exec /usr/local/bin/as-agent "$@"
