# Egress approval proxy for --isolated workspaces. Its config is not baked in: agent-shadow mounts
# ~/.config/agent-shadow/egress/<slug>/ read-only at /cfg and reloads it with SIGUSR1.
ARG BASE_IMAGE
FROM ${BASE_IMAGE}
RUN apt-get update && \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends tinyproxy && \
    cp -p /usr/bin/tinyproxy /usr/local/bin/agent-proxy && \
    rm -rf /var/lib/apt/lists/*
# PID 1 is tinyproxy itself (via exec), so `kill -USR1 1` reloads the allowlist.
# Cap NOFILE before exec: tinyproxy on high-RLIMIT_NOFILE hosts (e.g. CI runners) can stall closing fds.
# Run from /usr/local/bin/agent-proxy so rootless Podman's unconfined AppArmor label cannot auto-attach a host tinyproxy profile on exec.
ENTRYPOINT ["sh", "-c", "ulimit -n 65536 2>/dev/null || true; exec /usr/local/bin/agent-proxy -d -c /cfg/tinyproxy.conf"]
