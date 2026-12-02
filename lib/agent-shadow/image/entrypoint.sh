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

# Migrate / make writable persistent home and writable mise-store volumes (new volumes start root-owned)
if [ -d /home/agent ] && [ "$(stat -c '%u' /home/agent 2>/dev/null || echo 0)" != "$agent_uid" ]; then
  chown -R "${agent_uid}:${agent_gid}" /home/agent 2>/dev/null || true
fi
if [ -w /opt/mise ] && [ "$(stat -c '%u' /opt/mise 2>/dev/null || echo 0)" != "$agent_uid" ]; then
  chown -R "${agent_uid}:${agent_gid}" /opt/mise 2>/dev/null || true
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
