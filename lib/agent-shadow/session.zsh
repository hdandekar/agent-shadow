# session.zsh — what `run` and `start` share: their options and the container arguments built
# from them. One copy, so a fix (or a test) covers both commands.

# _session_reset : clear the shared options (`connect` calls `start`, so always reset first)
_session_reset() {
  typeset -g S_DISTRO="" S_NET="" S_CPUS="$DEFAULT_CPUS" S_MEMORY="$DEFAULT_MEMORY" S_ISOLATED=0
  typeset -ga S_PUBLISH=() S_ENV=() S_ENV_FILES=()
}

# _session_opt <args…> : take one shared option; REPLY = arguments used (returns 1 if not one)
_session_opt() {
  case "$1" in
    --isolated|-i) S_ISOLATED=1; REPLY=1; return 0 ;;
    --distro|-d|--cpus|--memory|-m|--publish|-p|--network|--env|--env-file)
      (( $# >= 2 )) || _die "Option '$1' needs a value." ;;
    *) REPLY=0; return 1 ;;
  esac
  case "$1" in
    --distro|-d)  S_DISTRO="$2" ;;
    --cpus)       S_CPUS="$2" ;;
    --memory|-m)  S_MEMORY="$2" ;;
    --publish|-p) S_PUBLISH+=("$2") ;;
    --network)    S_NET="$2" ;;
    --env)        S_ENV+=("$2") ;;
    --env-file)   S_ENV_FILES+=("$2") ;;
  esac
  REPLY=2
}

# _session_network <slug> <registered-network> : the network the options ask for
_session_network() {
  if [[ -n "$S_NET" ]]; then print -r -- "$S_NET"
  elif (( S_ISOLATED )); then print -r -- "shadow-$1-net"
  else print -r -- "$2"
  fi
}

# _session_env_args : --env KEY=VAL / --env KEY / --env-file as container arguments (sets reply).
# Used for a new container and when attaching to a running one.
_session_env_args() {
  local item file line
  reply=()
  for item in "${S_ENV[@]}"; do
    if [[ "$item" == *=* ]]; then reply+=(--env "$item")
    elif (( ${(P)+item} )); then reply+=(--env "${item}=${(P)item}")
    fi   # --env KEY that isn't set on the host is left out, as with docker run -e KEY
  done
  for file in "${S_ENV_FILES[@]}"; do
    [[ -f "$file" ]] || _die "Environment file not found: ${file}"
    while IFS= read -r line || [[ -n "$line" ]]; do
      line="${line#"${line%%[![:space:]]*}"}"
      [[ -z "$line" || "$line" == \#* ]] && continue
      reply+=(--env "$line")
    done < "$file"
  done
}

# _session_container_args <name> <network> <root> <slug> <distro> <workdir> [with-env:1|0] : the
# arguments every new workspace container gets (sets reply). With 0, --env/--env-file stay out of the
# container: a project VM started by `run` is shared, so they go to that session only (on exec).
# Published ports are always bound to the Mac's 127.0.0.1, whatever address was given.
_session_container_args() {
  local name="$1" net="$2" root="$3" slug="$4" distro="$5" workdir="$6" with_env="${7:-1}"
  local -a a=(
    --name "$name"
    --network "$net"
    --volume "${root}:/workspace"
    --volume "home-${slug}:/home/agent"
    --volume "${MISE_VOLUME[$distro]}:/opt/mise:ro"
    --workdir "$workdir"
    --cpus "$S_CPUS"
    --memory "$S_MEMORY"
  )
  local git_name git_email
  git_name="$(git config --global user.name 2>/dev/null || true)"
  git_email="$(git config --global user.email 2>/dev/null || true)"
  [[ -n "$git_name" ]] && a+=(--env "GIT_FALLBACK_NAME=${git_name}")
  [[ -n "$git_email" ]] && a+=(--env "GIT_FALLBACK_EMAIL=${git_email}")
  # /home/agent/.local/bin last: user-level installs (pip --user, uv tool, install scripts) live in the
  # persistent /home/agent volume and should be found next session, without shadowing system tools.
  # mise, its own way: shared versions from the read-only store, anything else installed for this
  # project into its /home/agent volume (see image/profile.sh).
  a+=(--env "PATH=/home/agent/.local/share/mise/shims:/opt/mise/shims:/opt/mise/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:/home/agent/.local/bin")
  a+=(--env "MISE_DATA_DIR=/home/agent/.local/share/mise" --env "MISE_SHARED_INSTALL_DIRS=/opt/mise/installs")
  a+=(--env "MISE_GLOBAL_CONFIG_FILE=/opt/mise/config.toml" --env "TERM=${TERM:-xterm-256color}")
  # Agents can't update themselves here (the store is read-only): `agent-shadow tools upgrade <agent>`
  a+=(--env "DISABLE_AUTOUPDATER=1")
  a+=(--env "AGENT_SHADOW_WORKSPACE=${slug}")   # shown in the shell prompt (profile.sh)
  local pub host_port container_port
  for pub in "${S_PUBLISH[@]}"; do
    case "$pub" in
      *:*:*) host_port="${pub#*:}"; host_port="${host_port%%:*}"; container_port="${pub##*:}" ;;
      *:*)   host_port="${pub%%:*}"; container_port="${pub##*:}" ;;
      *)     _die "Invalid --publish format '${pub}'. Expected HOST:CONTAINER or IP:HOST:CONTAINER." ;;
    esac
    a+=(--publish "127.0.0.1:${host_port}:${container_port}")
  done
  _eng_session_args
  a+=("${reply[@]}")
  reply=()
  (( with_env )) && _session_env_args
  reply=("${a[@]}" "${reply[@]}")
}

# ---------------------------------------------------------------------------
# The project VM: one container per workspace (agent-<slug>), shared by all its sessions.
#
# Apple `container` runs each container in its own VM and attaches a named volume to one VM
# at a time, so two VMs of one workspace would fight over home-<slug> ("The storage device
# attachment is invalid"). So every `run`/`connect` of a workspace runs in that workspace's one
# VM, whichever program started it, and the VM ends when its last session does (unless `start`
# made it a background VM, kept until `stop`).
#
# The VM tracks its own sessions (plain sh inside the VM; nothing is counted on the Mac):
#   - session (`exec`): writes sessions/<its PID> and execs the program as 'agent', so the PID is the
#     program's for its whole life. Only that program counts: a process it leaves running doesn't
#     keep the VM (servers that should outlive a session: `start`).
#   - keeper (the VM's main process): every second drops entries whose process is gone. Once a
#     session has started and none is left, and there is no keep file (`start`), it exits and --rm
#     removes the VM.
#   - joining (`_vm_joinable`, before the session's exec): a short exec that, under the keeper's
#     lock, checks the VM isn't closing and writes sessions/claim-<id>, which keeps the VM open
#     (up to 60 s) until that session starts and removes it. Without it the VM could close between
#     "it's running" and the session's exec, which then fails ("container is not running").
# The scripts are passed on the command line, not baked into the image: no rebuild needed.
# ---------------------------------------------------------------------------
typeset -g VM_KEEPER_SH='d="${AGENT_SHADOW_RUNDIR:-/tmp/.agent-shadow}"
mkdir -p "$d/sessions" && chmod 777 "$d" "$d/sessions" || exit 1
[ "${1:-}" = keep ] && : > "$d/keep"
trap "exit 0" TERM INT
t=0
while :; do
  sleep 1 & wait $!
  t=$((t + 1))
  [ -d "$d/sessions" ] || exit 0          # run dir removed: nothing left to keep
  [ -e "$d/keep" ] && continue
  [ -e "$d/started" ] || [ "$t" -ge "${AGENT_SHADOW_STARTUP:-60}" ] || continue
  mkdir "$d/lock" 2>/dev/null || continue  # a session is joining right now: look again next second
  busy=0 now=$(date +%s)
  for f in "$d"/sessions/*; do
    case "${f##*/}" in
      claim-*)                               # joined, its program not started yet
        # A claim listed above but unreadable now was just taken over: its session writes its own
        # entry, then removes the claim, without the lock. That entry may be missing from the list
        # made above, so the session is counted here, or the VM would close under it.
        c=0; read -r c 2>/dev/null < "$f" || { busy=1; continue; }
        if [ $((now - ${c:-0})) -lt "${AGENT_SHADOW_CLAIM_TTL:-60}" ]; then busy=1; else rm -f "$f"; fi ;;
      *)
        [ -e "$f" ] || continue              # no sessions/* at all
        if [ -d "/proc/${f##*/}" ] || kill -0 "${f##*/}" 2>/dev/null; then busy=1; else rm -f "$f"; fi ;;
    esac
  done
  [ "$busy" = 1 ] && { rmdir "$d/lock"; continue; }
  : > "$d/closing"                         # the lock stays: nothing joins from now on
  exit 0
done'

# Joining (run on the host before the session's exec): 0 = joined, with claim-<id> holding the VM
# open until the session starts; 3 = no run dir (yet, or an earlier version); 4 = closing;
# 5 = couldn't get the lock. Under the keeper's lock, so the VM can't close in between.
typeset -g VM_JOIN_SH='d="${AGENT_SHADOW_RUNDIR:-/tmp/.agent-shadow}"
[ -d "$d/sessions" ] || exit 3
i=0
until mkdir "$d/lock" 2>/dev/null; do
  [ -e "$d/closing" ] && exit 4
  i=$((i + 1)); [ "$i" -gt 50 ] && exit 5
  sleep 0.1
done
[ -e "$d/closing" ] && { rmdir "$d/lock"; exit 4; }
date +%s > "$d/sessions/claim-$1" || { rmdir "$d/lock"; exit 5; }
rmdir "$d/lock"
exit 0'

typeset -g VM_SESSION_SH='d="${AGENT_SHADOW_RUNDIR:-/tmp/.agent-shadow}"
claim="$1"; shift
i=0
while [ ! -d "$d/sessions" ]; do             # a VM that has just been created
  i=$((i + 1))
  if [ "$i" -gt 50 ]; then
    echo "agent-shadow: this project VM does not track sessions (from an earlier version?). Stop it (agent-shadow stop) and run again." >&2
    exit 75
  fi
  sleep 0.2
done
if [ -e "$d/closing" ]; then
  echo "agent-shadow: this project VM was just closing. Run the command again." >&2
  exit 75
fi
: > "$d/sessions/$$" && : > "$d/started" || exit 75
[ -n "$claim" ] && rm -f "$d/sessions/claim-$claim"
exec "${AGENT_SHADOW_AS_AGENT:-/usr/local/bin/as-agent}" "$@"'

_vm_name()    { print -r -- "agent-$1"; }
_vm_running() { _container_names | grep -xF -- "$1" >/dev/null; }

# _vm_wait_gone <name> <seconds> : wait until the VM no longer runs (0 if it is gone)
_vm_wait_gone() {
  local name="$1" i
  for (( i = 0; i < $2 * 2; i++ )); do
    _vm_running "$name" || return 0
    sleep 0.5
  done
  ! _vm_running "$name"
}

# _vm_joinable <name> : 0 = joined VM <name> (VM_CLAIM holds it open for this session's exec);
# 1 = there is none to join: start one (a stopped one left behind is for the caller to remove).
# A VM whose last session just ended is still listed as running for a few seconds while it shuts
# down, and one just created can't run a command yet: both are waited for. Gone means no longer
# listed at all, seen twice, so that one empty `ls` doesn't boot a second VM next to it.
_vm_joinable() {
  local name="$1" claim="${$}-${RANDOM}${RANDOM}" rc i seen=0 absent=0 stopped=0 untracked=0
  typeset -g VM_CLAIM=""
  for (( i = 0; i < 60; i++ )); do
    if _vm_running "$name"; then
      seen=1 absent=0 stopped=0 rc=0
      _eng exec "$name" /bin/sh -c "$VM_JOIN_SH" agent-shadow-join "$claim" >/dev/null 2>&1 || rc=$?
      (( rc == 3 )) || untracked=0
      case "$rc" in
        0) VM_CLAIM="$claim"; return 0 ;;
        3) (( ++untracked < 10 )) || _die "Container '${name}' was started by an earlier agent-shadow version and doesn't track sessions.\n  Stop it and run again:  agent-shadow stop ${name#agent-}" ;;
      esac
      # 3 for a few seconds: just created, its keeper hasn't made the run dir yet. 4: closing.
      # Otherwise it can't run a command yet (booting) or any more (shutting down).
    elif ! _container_names -a | grep -xF -- "$name" >/dev/null; then
      (( ! seen || ++absent >= 2 )) && return 1
    else
      (( ++stopped >= 3 )) && return 1
    fi
    sleep 0.5
  done
  _die "Container '${name}' is still starting or shutting down after 30 seconds.\n  Stop it and run again:  agent-shadow stop ${name#agent-}"
}

# _vm_create <keep:0|1> <tag> <container args…> : start the project VM in the background.
# keep=0 (run/connect): removed when its last session ends. keep=1 (start): kept until `stop`.
_vm_create() {
  local keep="$1" tag="$2"; shift 2
  local -a mode=() rm=(--rm)
  (( keep )) && { mode=(keep); rm=(); }
  _run run --detach "${rm[@]}" "$@" "$tag" /bin/sh -c "$VM_KEEPER_SH" agent-shadow-keeper "${mode[@]}" >/dev/null
}

# _vm_boot <keep:0|1> <name> <tag> <container args…> : start project VM <name> when _vm_joinable
# found none. 0 = started; 1 = another `run`/`start` of the workspace started it at the same moment
# (both saw no VM), and this one joined it instead (VM_CLAIM set, as after _vm_joinable).
# A stopped one left behind is removed first, never with --force: that would kill a VM another
# command has just started, with its session.
_vm_boot() {
  local keep="$1" name="$2" tag="$3" err="" i j listed
  shift 3
  for (( i = 0; i < 3; i++ )); do
    _eng_rm "$name"
    err="$(_vm_create "$keep" "$tag" "$@" 2>&1)" && return 0
    # Lost to another command's VM? The engine takes the name before it lists that container
    # (Docker: "name already in use", while `ps -a` doesn't show it yet), so give it 3 s to appear.
    listed=0
    for (( j = 0; j < 6; j++ )); do
      _container_names -a | grep -xF -- "$name" >/dev/null && { listed=1; break; }
      sleep 0.5
    done
    (( listed )) || break                 # no other VM: a real failure
    _vm_joinable "$name" && return 1
  done
  [[ -n "$err" ]] && print -u2 -r -- "$err"
  _die "Could not start the project VM '${name}'."
}

# _vm_keep <name> : make a running VM a background one, kept until `stop`
_vm_keep() { _eng exec "$1" /bin/sh -c ': > "${AGENT_SHADOW_RUNDIR:-/tmp/.agent-shadow}/keep"' >/dev/null 2>&1 || true; }

# _vm_session_cmd <program> [args…] : the command for `exec` that runs a session (sets reply);
# it takes over this run's join claim (VM_CLAIM), if any
_vm_session_cmd() { reply=(/bin/sh -c "$VM_SESSION_SH" agent-shadow-session "${VM_CLAIM:-}" "$@"); }

# _vm_exec_session <wait-seconds> <name> <exec args…> : run a session, keep its exit code; then wait
# up to <wait-seconds> for VM <name> to end (if that was its last session), so the egress proxy can
# stop too.
_vm_exec_session() {
  local wait_s="$1" name="$2"; shift 2
  local rc=0
  _run exec "$@" || rc=$?
  (( wait_s > 0 )) && { _vm_wait_gone "$name" "$wait_s" || true; }
  return $rc
}
