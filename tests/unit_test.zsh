#!/bin/zsh
# unit_test.zsh — host-only tests: no containers, no network, safe anywhere (macOS or Linux).
#
# Everything here runs agent-shadow's real code against real files, real git and real
# hashing. Nothing in this file imitates Apple `container`: behaviour that depends on
# containers is tested on the real engines by tests/e2e_test.zsh.
#
# tests/mutants.zsh breaks the code on purpose and checks that these tests then fail.
#
#   zsh tests/unit_test.zsh                    all sections (make test)
#   zsh tests/unit_test.zsh --only egress,vm   some sections (make test SECTIONS=egress,vm);
#                                              the safety checks always run
#   zsh tests/unit_test.zsh --list             list sections

set -euo pipefail

SCRIPT_DIR="${${(%):-%x}:A:h}"
REPO_ROOT="${SCRIPT_DIR:h}"
BIN="${REPO_ROOT}/bin/agent-shadow"
LIB="${REPO_ROOT}/lib/agent-shadow"

# Section keys, in the order they run. A section reads only what the setup below defines,
# never what an earlier section left behind, so any of them can run alone.
SECTIONS=(install help registry rm integrity git egress traffic image engine list usage mise env vm vmjoin)
ONLY=""
while (( $# )); do
  case "$1" in
    --only) shift; ONLY="${1:-}" ;;
    --list) print -l "${SECTIONS[@]}"; exit 0 ;;
    *) print -u2 "Unknown option: $1"; exit 2 ;;
  esac
  shift
done
typeset -a selected=("${SECTIONS[@]}")
if [[ -n "$ONLY" ]]; then
  selected=(${(s:,:)ONLY})
  for s in "${selected[@]}"; do
    (( ${SECTIONS[(Ie)$s]} )) || { print -u2 "Unknown section '$s'. Sections: ${SECTIONS[*]}"; exit 2; }
  done
fi

TEST_COUNT=0 PASS_COUNT=0 FAIL_COUNT=0

T="${$(mktemp -d "${TMPDIR:-/tmp}/agent-shadow-unit.XXXXXX"):A}"
# Stop what the tests started in the background (keeper scripts loop until told), then clean up
# (|| true: with nothing to stop, pkill fails, and set -e would end the trap before the rm)
trap 'pkill -P $$ 2>/dev/null || true; rm -rf "$T"' EXIT
trap 'exit 130' INT TERM HUP   # zsh skips the EXIT trap when killed by a signal: exit normally instead
export XDG_CONFIG_HOME="${T}/config"
mkdir -p "$XDG_CONFIG_HOME"

# SAFETY: inert stubs for container/podman/docker first on PATH (accept everything, list nothing).
# Keeps host-only tests safely isolated from any real container runtime on macOS or Linux.
SAFE_BIN="${T}/safe-bin"
mkdir -p "$SAFE_BIN"
for eng in container podman docker; do
  printf '#!/bin/sh\necho "$*" >> "%s/calls.log"\nexit 0\n' "$SAFE_BIN" > "${SAFE_BIN}/${eng}"
  chmod +x "${SAFE_BIN}/${eng}"
done
export PATH="${SAFE_BIN}:${PATH}"
export AGENT_SHADOW_ENGINE=container

_pass() { TEST_COUNT=$(( TEST_COUNT + 1 )); PASS_COUNT=$(( PASS_COUNT + 1 )); print -P "%F{green}  ✓ [PASS]%f $1"; }
_fail() { TEST_COUNT=$(( TEST_COUNT + 1 )); FAIL_COUNT=$(( FAIL_COUNT + 1 )); print -P "%F{red}  ✗ [FAIL]%f $1"; }
# AGENT_SHADOW_FAIL_FAST=1 (set by tests/mutants.zsh): stop at the first failure, after its details.
# A mutant is caught by one failing test; the rest of the run would not change that.
_fail_fast() { [[ -z "${AGENT_SHADOW_FAIL_FAST:-}" ]] || exit 1; }
assert_equal() {
  if [[ "$2" == "$3" ]]; then _pass "$1"; else _fail "$1"; print -r -- "     Expected: '$2'"; print -r -- "     Actual  : '$3'"; _fail_fast; fi
}
assert_contains() {
  if [[ "$3" == *"$2"* ]]; then _pass "$1"; else _fail "$1"; print -r -- "     Missing : '$2'"; print -r -- "     In      : '${3[1,400]}'"; _fail_fast; fi
}
assert_not_contains() {
  if [[ "$3" != *"$2"* ]]; then _pass "$1"; else _fail "$1"; print -r -- "     Unexpected: '$2'"; _fail_fast; fi
}
# Timing: each section prints how long it took when the next one starts (and at the end)
zmodload zsh/datetime
T_START=$EPOCHREALTIME SEC_NAME="" SEC_START=0
elapsed() { printf "%.1fs" $(( EPOCHREALTIME - $1 )); }
section_time() { [[ -n "$SEC_NAME" ]] && print -P "%F{8}  (${SEC_NAME}: $(elapsed $SEC_START))%f"; SEC_NAME=""; }
# section <key> <title> : prints the heading and succeeds when the section was selected
section() {
  section_time
  (( ${selected[(Ie)$1]} )) || return 1
  SEC_NAME="$1" SEC_START=$EPOCHREALTIME
  print -P "\n%B[$2]%b"
}
# rc_of <cmd...> : prints the command's exit code (output discarded)
rc_of() { "$@" >/dev/null 2>&1 && print 0 || print $?; }
sha() { if command -v shasum >/dev/null; then shasum -a 256 "$1" | awk '{print $1}'; else sha256sum "$1" | awk '{print $1}'; fi; }

# Shared by several sections
v_code="$(zsh -c 'source "$1/helpers.zsh"; print -r -- "$AGENT_SHADOW_VERSION"' x "$LIB")"
regfile="${XDG_CONFIG_HOME}/agent-shadow/workspaces"

print -P "\n%B%F{blue}  agent-shadow host-only unit tests%f%b"
[[ -n "$ONLY" ]] && print "  sections: ${(j:, :)selected}"

print -P "\n%B[Safety]%b"   # always runs: no section may reach a real container CLI
assert_equal "tests use the inert container stub, not the real CLI" "${SAFE_BIN}/container" "$(command -v container)"
assert_equal "tests use the inert podman stub, not the real CLI" "${SAFE_BIN}/podman" "$(command -v podman)"
assert_equal "tests use the inert docker stub, not the real CLI" "${SAFE_BIN}/docker" "$(command -v docker)"


if section install "Version and installer"; then
# ---------------------------------------------------------------------------
# A release needs the code and the Homebrew formula to agree.
v_url="$(sed -n 's|.*releases/download/v\([0-9.]*\)/agent-shadow-\([0-9.]*\)\.tar\.gz.*|\1 \2|p' "${REPO_ROOT}/Formula/agent-shadow.rb")"
v_ftest="$(sed -n 's/.*"agent-shadow \([0-9.]*\)".*/\1/p' "${REPO_ROOT}/Formula/agent-shadow.rb")"
assert_equal "version agrees: helpers.zsh, Formula url (tag, file), Formula test" "${v_code} ${v_code} ${v_code} ${v_code}" "${v_code} ${v_url} ${v_ftest}"

STUB="${T}/stub-bin"; mkdir -p "$STUB"
printf '#!/bin/sh\n[ "$1" = -s ] && { echo Darwin; exit 0; }\nexec /usr/bin/uname "$@"\n' > "${STUB}/uname"
chmod +x "${STUB}/uname"
CO="${T}/checkout"; mkdir -p "$CO"
cp -R "${REPO_ROOT}/bin" "${REPO_ROOT}/lib" "${REPO_ROOT}/completions" "${REPO_ROOT}/install.sh" "$CO/"
LD="${T}/local"; mkdir -p "$LD"
local_install() {
  (cd "$LD" && PATH="${STUB}:${PATH}" HOME="${LD}/home" XDG_CONFIG_HOME="${LD}/config" \
    XDG_DATA_HOME="${LD}/data" XDG_BIN_HOME="${LD}/bin" zsh "${CO}/install.sh" 2>&1)
}
out="$(local_install)" && rc=0 || rc=$?
assert_equal "./install.sh installs from the checkout" "0" "$rc"
assert_equal "the installed command runs" "agent-shadow ${v_code}" "$("${LD}/bin/agent-shadow" version 2>&1)"
assert_equal "the image files are installed with it" "present" \
  "$([[ -f "${LD}/data/agent-shadow/lib/agent-shadow/image/Containerfile" ]] && print present || print absent)"
print '# left by an older version' > "${LD}/data/agent-shadow/lib/agent-shadow/removed_in_new_version.zsh"
local_install >/dev/null 2>&1 || true
assert_equal "reinstall removes library files the new version no longer has" "absent" \
  "$([[ -e "${LD}/data/agent-shadow/lib/agent-shadow/removed_in_new_version.zsh" ]] && print present || print absent)"
# Piped (curl … | zsh) from inside a checkout: must not install whatever is in the current folder
mkdir -p "${T}/piped/cwd"; cp -R "$CO"/* "${T}/piped/cwd/"
out="$(cd "${T}/piped/cwd" && PATH="${STUB}:${PATH}" HOME="${T}/piped/home" XDG_DATA_HOME="${T}/piped/data" \
  XDG_BIN_HOME="${T}/piped/bin" zsh -s < "${CO}/install.sh" 2>&1)" && rc=0 || rc=$?
assert_equal "piped install refuses (no file, so no checkout to trust)" "1" "$rc"
assert_contains "piped install points to Homebrew" "brew install agent-shadow" "$out"
assert_equal "piped install installed nothing" "absent" "$([[ -e "${T}/piped/data/agent-shadow" ]] && print present || print absent)"

# Linux installer support (podman/docker)
printf '#!/bin/sh\n[ "$1" = -s ] && { echo Linux; exit 0; }\nexec /usr/bin/uname "$@"\n' > "${STUB}/uname"
LD_LIN="${T}/local-linux"; mkdir -p "$LD_LIN"
out="$(cd "$LD_LIN" && PATH="${STUB}:${PATH}" HOME="${LD_LIN}/home" XDG_CONFIG_HOME="${LD_LIN}/config" \
  XDG_DATA_HOME="${LD_LIN}/data" XDG_BIN_HOME="${LD_LIN}/bin" zsh "${CO}/install.sh" 2>&1)" && rc=0 || rc=$?
assert_equal "./install.sh installs on Linux too" "0" "$rc"
assert_contains "Linux install detects podman or docker" "Detected container engine:" "$out"
fi

# ---------------------------------------------------------------------------
if section help "Help and completion list every command"; then
# ---------------------------------------------------------------------------
cmds=(${(f)"$(sed -n 's/^    \([a-z][a-z-]*\)[|)].*/\1/p' "$BIN" | grep -vx 'version\|help')"})
help_text="$("$BIN" help 2>&1)"
# only the top-level command list (_agent_shadow_commands), not e.g. the tools subcommands
comp_text="$(awk '/^_agent_shadow_commands\(\)/ { on = 1 } on { print } on && /^}/ { exit }' "${REPO_ROOT}/completions/_agent-shadow")"
missing_help=() missing_comp=()
for c in "${cmds[@]}"; do
  [[ "$help_text" == *$'\n'"  ${c} "* ]] || missing_help+=("$c")
  [[ "$comp_text" == *"'${c}:"* ]] || missing_comp+=("$c")
done
assert_equal "dispatcher commands found (sanity)" "yes" "$( (( ${#cmds} >= 12 )) && print yes || print no )"
assert_equal "every command is in 'agent-shadow help'" "" "${missing_help[*]}"
assert_equal "every command is in the zsh completion" "" "${missing_comp[*]}"
fi

# ---------------------------------------------------------------------------
if section registry "Workspace registry"; then
# ---------------------------------------------------------------------------
reg() { "$BIN" register "$@" 2>&1; }
assert_equal "register refuses /" "1" "$(rc_of "$BIN" register /)"
assert_equal "register refuses \$HOME" "1" "$(rc_of "$BIN" register "$HOME")"
mkdir -p "${T}/x/myapp" "${T}/y/myapp" "${T}/z/My App!"
reg "${T}/x/myapp" >/dev/null
reg "${T}/y/myapp" >/dev/null
assert_equal "two folders with the same name both stay registered" "2" "$(grep -c '|.*/myapp|' "$regfile")"
assert_equal "two folders with the same name get different slugs" "2" "$(cut -d'|' -f1 "$regfile" | grep '^myapp' | sort -u | wc -l | tr -d ' ')"
slug_y="$(grep "|${T:A}/y/myapp|" "$regfile" | cut -d'|' -f1)"
reg "${T}/y/myapp" >/dev/null
assert_equal "re-registering a folder keeps its slug" "$slug_y" "$(grep "|${T:A}/y/myapp|" "$regfile" | cut -d'|' -f1)"
assert_equal "slug of a folder name with spaces and punctuation" "my-app" "$(reg "${T}/z/My App!" | sed -n 's/.*Slug  : //p')"
"$BIN" unregister "${T}/x/myapp" >/dev/null 2>&1
assert_equal "unregister by path removes only that folder" "${T:A}/y/myapp" "$(grep '/myapp|' "$regfile" | cut -d'|' -f2)"
"$BIN" unregister "$slug_y" >/dev/null 2>&1
assert_equal "unregister by slug removes it" "0" "$(grep -c '/myapp|' "$regfile")"
assert_equal "unregister of an unknown folder fails" "1" "$(rc_of "$BIN" unregister "${T}/x/myapp")"
out="$("$BIN" register --isolated --network custom "${T}/z/My App!" 2>&1)" && rc=0 || rc=$?
assert_equal "--isolated and --network together are refused" "1" "$rc"
out="$(cd "${T}/z/My App!" && "$BIN" run agy@latest 2>&1)" && rc=0 || rc=$?
assert_equal "run with a tool version (agy@latest) is refused" "1" "$rc"
assert_contains "…and says to run the program by name" "Run it:     agent-shadow run agy" "$out"
assert_contains "…and where versions are chosen" "agent-shadow tools use -g agy@latest" "$out"
# Which workspace a running container belongs to (list's RUNNING column, stop --all, uninstall)
mkdir -p "${T}/owners/agent-shadow"
print -l 'shadow|/p/shadow|ubuntu24|' 'wheres-shadow|/p/wheres-shadow|ubuntu24|' > "${T}/owners/agent-shadow/workspaces"
owner() { XDG_CONFIG_HOME="${T}/owners" zsh -c 'set -euo pipefail; source "$1/helpers.zsh"; _container_owner "$2" && print "$REPLY_SLUG $REPLY_ROLE" || print none' x "$LIB" "$1" 2>&1; }
assert_equal "a run session belongs to the workspace with the longest matching name" "wheres-shadow bash" "$(owner agent-bash-wheres-shadow)"
assert_equal "a background (start) container is recognised" "wheres-shadow background" "$(owner agent-wheres-shadow)"
assert_equal "a program name with dashes stays whole" "shadow script-sh" "$(owner agent-script-sh-shadow)"
assert_equal "an egress proxy is recognised" "shadow proxy" "$(owner shadow-proxy-shadow)"
assert_equal "another tool's agent-* container belongs to no workspace" "none" "$(owner agent-other)"

# unregister --purge: removes owned containers (agents before proxy), home volume, and isolated net only
mkdir -p "${T}/purge/config/agent-shadow" "${T}/purge/ws1" "${T}/purge/ws2"
print -l \
  "ws1|${T}/purge/ws1|ubuntu24|shadow-ws1-net" \
  "ws2|${T}/purge/ws2|ubuntu24|shadow-net" \
  > "${T}/purge/config/agent-shadow/workspaces"
prg() {
  : > "${T}/purge/eng.log"
  XDG_CONFIG_HOME="${T}/purge/config" zsh -c '
    set -euo pipefail
    source "$1/helpers.zsh"; source "$1/engine.zsh"; source "$1/integrity.zsh"; source "$1/egress.zsh"; source "$1/cmd_register.zsh"
    _ensure_container_system() { true; }
    # GONE_ON_STOP=<name>: that container removes itself when stopped, as a session VM does
    _container_names() { local c; for c in agent-ws1 shadow-proxy-ws1 agent-ws2 agent-other; do
      [[ -f "'"${T}/purge/gone"'-$c" ]] || print -r -- "$c"; done; }
    _volume_names() { print -l home-ws1 home-ws2 mise-store; }
    _network_names() { print -l shadow-ws1-net shadow-net; }
    _eng_stop() { print -r -- "stop:$1" >> "'"${T}/purge/eng.log"'"; [[ "$1" == "${GONE_ON_STOP:-}" ]] && : > "'"${T}/purge/gone"'-$1"; return 0; }
    _eng() { print -r -- "eng:$*" >> "'"${T}/purge/eng.log"'"
      [[ "$1 $2" == "rm -f" && -f "'"${T}/purge/gone"'-$3" ]] && { print -u2 "Error: notFound: container $3 not found"; return 1; }
      [[ "${FAIL_VOL:-}" == 1 && "$1 $2" == "volume rm" ]] && return 1 || return 0; }
    eval "$2"
  ' x "$LIB" "$1" 2>&1
}
out="$(FAIL_VOL=1 prg 'cmd_unregister --purge ws1')" && rc=0 || rc=$?
assert_equal "unregister --purge fails and keeps registry entry when volume rm fails" "1" "$rc"
assert_contains "…keeping the slug in workspaces" "ws1|" "$(<"${T}/purge/config/agent-shadow/workspaces")"
out="$(prg 'cmd_unregister --purge ws1')"
log="$(<"${T}/purge/eng.log")"
assert_contains "unregister --purge stops and removes workspace containers" "eng:rm -f agent-ws1" "$log"
assert_contains "…including its proxy" "eng:rm -f shadow-proxy-ws1" "$log"
assert_not_contains "…leaving other tools' agent-* containers alone" "agent-other" "$log"
assert_contains "…removes home volume" "eng:volume rm home-ws1" "$log"
assert_contains "…and removes isolated network" "eng:network rm shadow-ws1-net" "$log"
assert_not_contains "…and forgets ws1 from workspaces" "ws1|" "$(<"${T}/purge/config/agent-shadow/workspaces")"
out="$(prg 'cmd_unregister --purge ws2')"
assert_not_contains "unregister --purge never removes shared shadow-net" "network rm shadow-net" "$(<"${T}/purge/eng.log")"
# A session VM that removes itself once stopped is gone, not a failure (e2e hit this on Apple container)
print -l "ws1|${T}/purge/ws1|ubuntu24|shadow-ws1-net" >> "${T}/purge/config/agent-shadow/workspaces"
out="$(GONE_ON_STOP=agent-ws1 prg 'cmd_unregister --purge ws1')" && rc=0 || rc=$?
rm -f "${T}/purge/gone-"*
assert_equal "unregister --purge succeeds when a VM removed itself when stopped" "0" "$rc"
assert_contains "…reporting it removed" "Removed container agent-ws1" "$out"
assert_not_contains "…with no 'could not remove' warning" "Could not remove container agent-ws1" "$out"
assert_not_contains "…and forgets the workspace" "ws1|" "$(<"${T}/purge/config/agent-shadow/workspaces")"
fi

# ---------------------------------------------------------------------------
if section rm "rm guardrail (the image's /usr/local/bin/rm, run on the host)"; then
# ---------------------------------------------------------------------------
RMW="${T}/rmw"; mkdir -p "$RMW"
# The real script, with its final `exec /bin/rm` replaced by an echo so nothing is deleted here
sed 's|^exec /bin/rm "\$@"$|echo "WOULD-RM $*"|' "${LIB}/image/rm-guard.sh" > "${RMW}/rm"
rmw() { local o; o="$(HOME=/root sh "${RMW}/rm" "$@" 2>&1)" || true; [[ "$o" == *WOULD-RM* ]] && print allowed || { [[ "$o" == *Blocked* ]] && print blocked || print "error"; }; }
assert_equal "test copy ends in an echo instead of rm" "1" "$(grep -c 'WOULD-RM' "${RMW}/rm" 2>/dev/null || print 0)"
assert_equal "allows temp and project subfolders" "allowed allowed allowed allowed" \
  "$(rmw -rf /tmp/tmp.abc) $(rmw -rf /root/.local/bin/tmp.abc) $(rmw -rf /workspace/node_modules) $(rmw -r build)"
assert_equal "blocks /, /root, /home/agent, /workspace" "blocked blocked blocked blocked" "$(rmw -rf /) $(rmw -rf /root) $(rmw -rf /home/agent) $(rmw -rf /workspace)"
assert_equal "blocks trailing-slash and /. variants" "blocked blocked blocked blocked" "$(rmw -rf /root/) $(rmw -rf /home/agent/) $(rmw -rf /root/.) $(rmw -rf /workspace//)"
assert_equal "blocks literal unexpanded globs" "blocked blocked" "$(rmw -rf '/*') $(rmw -rf '/root/*')"
assert_equal "blocks combined flags (-Rf, -fr, --recursive)" "blocked blocked blocked" "$(rmw -Rf /workspace) $(rmw -fr /root) $(rmw --recursive /)"
assert_equal "non-recursive rm is untouched" "allowed" "$(rmw /root/file.txt)"
fi

# ---------------------------------------------------------------------------
if section integrity "Workspace → host change detection"; then
# ---------------------------------------------------------------------------
W="${T}/integ"; mkdir -p "${W}/.git/hooks" "${W}/.vscode"
print '{"scripts":{}}' > "${W}/package.json"; print sample > "${W}/.git/hooks/pre-commit.sample"; print '{}' > "${W}/.vscode/tasks.json"
integ_run() {   # integ_run <cmd…> : _integrity_run around a command in $W; prints output + rc=N
  zsh -c 'set -euo pipefail; source "$1/helpers.zsh"; source "$1/integrity.zsh"; root="$2"; shift 2; cd "$root"
          rc=0; _integrity_run "$root" "$@" || rc=$?; print "rc=${rc}"' x "$LIB" "$W" "$@" 2>&1
}
assert_equal "no warning when nothing changed" "rc=0" "$(integ_run true)"
assert_contains "detects an added git hook" "added     .git/hooks/pre-commit" "$(integ_run sh -c 'echo evil > .git/hooks/pre-commit')"
assert_contains "detects a modified package.json" "modified  package.json" "$(integ_run sh -c 'echo "{}" > package.json')"
assert_contains "detects a removed hook" "removed   .git/hooks/pre-commit.sample" "$(integ_run rm .git/hooks/pre-commit.sample)"
assert_contains "detects .git/config (hooksPath, fsmonitor live there)" "added     .git/config" "$(integ_run sh -c 'printf "[core]\n\tfsmonitor = ./x\n" > .git/config')"
assert_contains "detects .gitattributes (selects filters/diff drivers)" "added     .gitattributes" "$(integ_run sh -c 'echo "* filter=x" > .gitattributes')"
assert_contains "detects .envrc (direnv)" "added     .envrc" "$(integ_run sh -c 'echo x > .envrc')"
out="$(integ_run sh -c 'echo "{\"t\":1}" > .vscode/tasks.json; exit 7')"
assert_contains "keeps the session's exit code" "rc=7" "$out"
assert_contains "still reports changes after a failing session" "modified  .vscode/tasks.json" "$out"
assert_equal "pyproject.toml is not watched by default" "rc=0" "$(integ_run sh -c 'echo x > pyproject.toml')"
print -l '# extra' 'pyproject.toml' '../outside' > "${XDG_CONFIG_HOME}/agent-shadow/watch"
out="$(integ_run sh -c 'echo y > pyproject.toml')"
assert_contains "user watch file adds patterns" "modified  pyproject.toml" "$out"
assert_contains "watch patterns leaving the workspace are ignored" "Ignoring watch pattern outside workspace" "$out"
rm -f "${XDG_CONFIG_HOME}/agent-shadow/watch"
out="$(zsh -c 'set -euo pipefail; source "$1/helpers.zsh"; source "$1/integrity.zsh"
  _integrity_save demo "$2"; print change > "$2/.npmrc"; _integrity_check_saved demo "$2"
  [[ -f "${INTEGRITY_DIR}/demo.start" ]] && print kept || print removed' x "$LIB" "$W" 2>&1)"
assert_contains "start→stop compares against the start snapshot" "added     .npmrc" "$out"
assert_contains "start snapshot is removed after the check" "removed" "$out"
GN="${T}/gitnote"; mkdir -p "$GN"
(cd "$GN" && git init -q && print '.vscode/' > .gitignore && print '{}' > package.json && git add -A \
  && git -c user.name=t -c user.email=t@t commit -qm init) >/dev/null 2>&1
out="$(zsh -c 'source "$1/helpers.zsh"; source "$1/integrity.zsh"; b="$(_integrity_snapshot "$2")"
  mkdir -p "$2/.vscode"; print x > "$2/.vscode/tasks.json"; print x > "$2/.envrc"; print "{\"a\":1}" > "$2/package.json"
  _integrity_report "$2" "$b" "$(_integrity_snapshot "$2")" test' x "$LIB" "$GN" 2>&1)"
assert_contains "marks git-ignored files (not in git diff)" ".vscode/tasks.json   (git-ignored: not in git diff)" "$out"
assert_contains "marks untracked files (not in git diff)" ".envrc   (untracked: not in git diff)" "$out"
assert_contains "tracked files are not marked" "modified  package.json"$'\n' "$out"
fi

# ---------------------------------------------------------------------------
if section git "Host git wrapper (real git; each case first proves plain git runs the program)"; then
# ---------------------------------------------------------------------------
GH="${T}/githome"; GR="${GH}/repo"; MK="${GH}/marks"; mkdir -p "$GR" "$MK"
(cd "$GR" && HOME="$GH" git init -q && HOME="$GH" git -c user.name=t -c user.email=t@t commit -q --allow-empty -m init) >/dev/null 2>&1
for t in editor askpass credential gpg hook; do
  printf '#!/bin/sh\ntouch "%s/%s"\nexit 1\n' "$MK" "$t" > "${GR}/evil-${t}"; chmod +x "${GR}/evil-${t}"
done
git -C "$GR" config core.editor "${GR}/evil-editor"
git -C "$GR" config core.askPass "${GR}/evil-askpass"
git -C "$GR" config credential.helper "!${GR}/evil-credential"
git -C "$GR" config gpg.program "${GR}/evil-gpg"
mkdir -p "${GR}/.git/hooks"; cp "${GR}/evil-hook" "${GR}/.git/hooks/pre-commit"
gx() {   # gx <plain|shadow> <git args…>  (caller's own GIT_EDITOR etc. cleared, no prompts)
  local mode="$1"; shift
  local -a runner=(git); [[ "$mode" == shadow ]] && runner=("$BIN" git)
  (cd "$GR" && env -u GIT_EDITOR -u GIT_SEQUENCE_EDITOR -u GIT_ASKPASS -u SSH_ASKPASS \
     HOME="$GH" EDITOR=true VISUAL= GIT_TERMINAL_PROMPT=0 "${runner[@]}" -c user.name=t -c user.email=t@t "$@") </dev/null >/dev/null 2>&1 || true
}
ran() { [[ -e "${MK}/$1" ]] && print ran || print no; rm -f "${MK}"/*(N); }
gx plain commit --allow-empty -m x --no-gpg-sign;  r1="$(ran hook)"
gx shadow commit --allow-empty -m x --no-gpg-sign; r2="$(ran hook)"
assert_equal "repo pre-commit hook: runs with plain git, not via agent-shadow git" "ran no" "$r1 $r2"
rm -f "${GR}/.git/hooks/pre-commit"
gx plain commit --allow-empty;  r1="$(ran editor)"
gx shadow commit --allow-empty; r2="$(ran editor)"
assert_equal "repo core.editor: runs with plain git, not via agent-shadow git" "ran no" "$r1 $r2"
git -C "$GR" config commit.gpgsign true
gx plain commit --allow-empty -m x;  r1="$(ran gpg)"
gx shadow commit --allow-empty -m x; r2="$(ran gpg)"
assert_equal "repo gpg.program: runs with plain git, not via agent-shadow git" "ran no" "$r1 $r2"
cred_in=$'protocol=https\nhost=example.com\n\n'
(cd "$GR" && env -u GIT_ASKPASS -u SSH_ASKPASS HOME="$GH" GIT_TERMINAL_PROMPT=0 git credential fill <<< "$cred_in") >/dev/null 2>&1 || true
c1="$([[ -e "${MK}/credential" ]] && print ran || print no)"; a1="$(ran askpass)"
(cd "$GR" && env -u GIT_ASKPASS -u SSH_ASKPASS HOME="$GH" GIT_TERMINAL_PROMPT=0 "$BIN" git credential fill <<< "$cred_in") >/dev/null 2>&1 || true
c2="$([[ -e "${MK}/credential" ]] && print ran || print no)"; a2="$(ran askpass)"
assert_equal "repo credential.helper: runs with plain git, not via agent-shadow git" "ran no" "$c1 $c2"
assert_equal "repo core.askPass: runs with plain git, not via agent-shadow git" "ran no" "$a1 $a2"
fi

# ---------------------------------------------------------------------------
if section egress "Egress allowlist logic (the proxy itself is tested on a Mac)"; then
# ---------------------------------------------------------------------------
eg() { zsh -c 'set -euo pipefail; source "$1/helpers.zsh"; source "$1/egress.zsh"; eval "$2"' x "$LIB" "$1" 2>&1; }
assert_equal "'*.npmjs.org' becomes an anchored pattern" '^(.*\.)?npmjs\.org$' "$(eg '_egress_glob_to_ere "*.npmjs.org"')"
assert_equal "exact host becomes an anchored pattern" '^pypi\.org$' "$(eg '_egress_glob_to_ere pypi.org')"
# The generated pattern, applied with grep -E the way tinyproxy's ERE filter applies it
ere_match() { local re; re="$(eg "_egress_glob_to_ere '$1'")"; print -r -- "$2" | grep -E "$re" >/dev/null && print match || print no; }
assert_equal "pattern matches the host and its subdomains" "match match" "$(ere_match '*.npmjs.org' npmjs.org) $(ere_match '*.npmjs.org' registry.npmjs.org)"
assert_equal "pattern rejects look-alike hosts" "no no no" \
  "$(ere_match '*.npmjs.org' npmjs.org.evil.com) $(ere_match '*.npmjs.org' evilnpmjs.org) $(ere_match pypi.org pypixorg)"
assert_equal "valid host names are accepted" "ok ok ok" \
  "$(eg '_egress_valid_host api.example.com && print ok') $(eg '_egress_valid_host "*.example.com" && print ok') $(eg '_egress_valid_host 10.0.0.1 && print ok')"
assert_equal "shell/AppleScript characters and mid-label wildcards are rejected" "bad bad bad" \
  "$(eg '_egress_valid_host "x\"; do shell script \"y" || print bad') $(eg '_egress_valid_host "foo*.com" || print bad') $(eg '_egress_valid_host "a b" || print bad')"
assert_equal "address range check" "in out" "$(eg '_ip_in_cidr 192.168.128.2 192.168.128.0/24 && print in') $(eg '_ip_in_cidr 172.20.0.5 192.168.128.0/24 || print out')"
assert_equal "tinyproxy refusal line is parsed" "www.wikipedia.org" \
  "$(eg '_egress_parse_denied "NOTICE    Nov 20 05:30:49.110 [1]: Proxying refused on filtered domain \"www.wikipedia.org\""')"
out="$(eg '_egress_render demo 192.168.128.0/24; cat "$EGRESS_DIR/demo/tinyproxy.conf" "$EGRESS_DIR/demo/filter"')"
assert_contains "proxy config: only the workspace subnet may connect" "Allow 192.168.128.0/24" "$out"
assert_contains "proxy config: deny by default" "FilterDefaultDeny Yes" "$out"
assert_contains "proxy config: CONNECT only to port 443" "ConnectPort 443" "$out"
out="$(eg 'export AGENT_SHADOW_APPROVE=deny; _egress_render demo 192.168.128.0/24
  l="NOTICE x [1]: Proxying refused on filtered domain \"evil.example\""
  _egress_handle_line demo "$l"; _egress_handle_line demo "$l"; grep -c evil "$EGRESS_DIR/demo/approved" || true')"
assert_equal "a denied host is asked about once and not approved" $'DENIED evil.example\n0' "$out"
mkdir -p "${T}/egws"; "$BIN" register --isolated "${T}/egws" >/dev/null 2>&1
out="$(cd "${T}/egws" && "$BIN" egress allow API.Example.com 2>&1; "$BIN" egress list 2>&1)"
assert_contains "egress allow stores the host lowercased" "  api.example.com" "$out"
assert_equal "egress allow rejects an invalid host" "1" "$(cd "${T}/egws" && rc_of "$BIN" egress allow 'bad host')"
out="$(cd "${T}/egws" && "$BIN" egress revoke api.example.com 2>&1; "$BIN" egress list 2>&1)"
assert_contains "egress revoke removes it" "(none)" "$out"
out="$(cd "${T}/egws" && "$BIN" egress list 2>&1)"
assert_contains "egress list shows the built-in allowlist itself, not just a count" "  registry.npmjs.org" "$out"
assert_contains "…and the version it comes with" "part of agent-shadow ${v_code}" "$out"
assert_contains "a file that doesn't exist is called that, not listed as if it did" "allowlist doesn't exist yet" "$out"

# One allowlist, one answer: the proxy's filter file and `traffic` must agree, host by host
print -l '# global allowlist' '*.astral.sh' > "${XDG_CONFIG_HOME}/agent-shadow/allowlist"
out="$(eg '_egress_render demo 192.168.128.0/24
  eres=(${(f)"$(_allowlist_eres demo)"})
  for h in astral.sh releases.astral.sh evilastral.sh astral.sh.evil.com registry.npmjs.org 1.2.3.4:443 example.com; do
    p=no; print -r -- "$h" | grep -E -f "$EGRESS_DIR/demo/filter" >/dev/null && p=match
    t=no; _allowlist_match "$h" "${eres[@]}" && t=match
    print -rn -- "${h}=${p}/${t} "
  done')"
assert_equal "proxy filter and traffic agree on every host ('*.astral.sh' covers astral.sh too)" \
  "astral.sh=match/match releases.astral.sh=match/match evilastral.sh=no/no astral.sh.evil.com=no/no registry.npmjs.org=match/match 1.2.3.4:443=no/no example.com=no/no " "$out"
rm -f "${XDG_CONFIG_HOME}/agent-shadow/allowlist"
fi

# ---------------------------------------------------------------------------
if section traffic "Traffic monitor (the image's scripts on tcpdump -n output as Apple container produces it)"; then
# ---------------------------------------------------------------------------
TL="${T}/traffic.log"; : > "$TL"
cat > "${T}/tcpdump.txt" <<'TCPDUMP'
12:00:00.000001 eth0 Out IP 192.168.64.5.40000 > 93.184.215.14.443: Flags [S], seq 1, win 64240, length 0
12:00:00.000002 eth0 Out IP 192.168.64.5.40002 > 192.168.64.1.5432: Flags [S], seq 1, win 64240, length 0
12:00:00.000003 eth0 Out IP 192.168.64.5.40004 > 1.1.1.1.443: Flags [S], seq 1, win 64240, length 0
12:00:00.000004 eth0 Out IP 192.168.64.5.53311 > 192.168.64.1.53: 4660+ A? example.com. (29)
12:00:00.000005 eth0 Out IP 192.168.64.5.53312 > 192.168.64.1.53: 4661+ AAAA? example.com. (29)
12:00:00.000006 lo   In  IP 127.0.0.1.40000 > 127.0.0.1.8080: Flags [S], seq 1, win 65495, length 0
12:00:00.000007 eth0 In  IP 93.184.215.14.443 > 192.168.64.5.40000: Flags [S.], seq 1, ack 2, win 65535, length 0
12:00:00.000008 eth0 Out IP 192.168.64.5.40010 > 93.184.215.14.443: Flags [S], seq 9, win 64240, length 0
TCPDUMP
# The image's monitor script records what tcpdump writes (--record-only reads tcpdump's lines from stdin)
mon() { TRAFFIC_LOG="$TL" TRAFFIC_FILTER="${LIB}/image/traffic-filter.awk" sh "${LIB}/image/traffic-monitor.sh" --record-only; }
mon < "${T}/tcpdump.txt"
assert_equal "records each new destination once: public IPs, the Mac (gateway, also .1), DNS names" \
  $'TCP\t93.184.215.14:443\nTCP\t192.168.64.1:5432\nTCP\t1.1.1.1:443\nDNS\texample.com' "$(cut -f2,3 "$TL")"
mon < "${T}/tcpdump.txt"
assert_equal "a restarted monitor does not repeat logged destinations" "4" "$(wc -l < "$TL" | tr -d ' ')"
# tcpdump keeps its pipe open for the whole session: a line must be recorded while it is still open
# (mawk otherwise holds it in its read buffer, and it is lost when the container stops)
: > "$TL"
print -r -- '    127.0.0.11.53 > 127.0.0.1.33096: 33274 2/0/1 docker-dns.example. A 1.2.3.4, docker-dns.example. AAAA ::1 (72)' | mon
assert_equal "records DNS answers from Docker embedded DNS (127.0.0.11)" $'DNS\tdocker-dns.example' "$(cut -f2,3 "$TL")"
: > "$TL"
{ print -r -- '12:20:51.958936 eth0  Out IP 192.168.64.89.43191 > 192.168.64.1.53: 41717+ A? live.example. (23)'; sleep 3; } | mon &
sleep 1.5
assert_equal "a connection is recorded while tcpdump is still running (not only when it stops)" $'DNS\tlive.example' "$(cut -f2,3 "$TL")"
wait
# `traffic` right after a session: the VM is still listed while it shuts down, and exec into it fails.
# The record must then come from the home volume, never be reported as empty. The fake VM is listed
# while ${TV}/up exists; exec either works or, like a closing VM, fails and the VM is gone.
TV="${T}/traffic-vm"; mkdir -p "$TV"
tv() {
  TV="$TV" XDG_CONFIG_HOME="${TV}/config" AGENT_SHADOW_ENGINE=docker zsh -c '
    set -euo pipefail; for f in helpers engine image egress session cmd_traffic; do source "$1/$f.zsh"; done
    _container_names() { [[ -f "$TV/up" ]] && print agent-app; return 0; }
    _eng() { print -r -- "$*" >> "$TV/calls"
      case "$1" in
        exec) if [[ -f "$TV/closing" ]]; then rm -f "$TV/up"; return 1; fi; print "FROM-VM" ;;
        run)  [[ "$*" == *"cat /home/agent/.traffic.log"* ]] && print "FROM-VOLUME" ;;
      esac; return 0; }
    sleep() { :; }
    eval "$2"' x "$LIB" "$1" 2>&1
}
: > "${TV}/calls"; touch "${TV}/up"; rm -f "${TV}/closing"
assert_equal "traffic reads the record inside the running VM" "FROM-VM" "$(tv '_traffic_read agent-app home-app img')"
assert_not_contains "…without starting another container" "run " "$(<"${TV}/calls")"
: > "${TV}/calls"; touch "${TV}/up" "${TV}/closing"
assert_equal "a VM still listed but closing (exec fails): the record is read from the home volume" "FROM-VOLUME" \
  "$(tv '_traffic_read agent-app home-app img')"
: > "${TV}/calls"; rm -f "${TV}/up" "${TV}/closing"
assert_equal "no VM: the record is read from the home volume" "FROM-VOLUME" "$(tv '_traffic_read agent-app home-app img')"
: > "${TV}/calls"; touch "${TV}/up" "${TV}/closing"
tv '_traffic_clear agent-app home-app img' >/dev/null || true
assert_contains "--clear on a closing VM empties the record in the home volume" "AGENT_SHADOW_TRAFFIC_CLEAR=1 --volume home-app:/home/agent" "$(<"${TV}/calls")"
: > "${TV}/calls"; touch "${TV}/up"; rm -f "${TV}/closing"
tv '_traffic_clear agent-app home-app img' >/dev/null || true
assert_not_contains "--clear on a running VM clears it there, starting no other container" "run " "$(<"${TV}/calls")"
rm -rf "$TV"
fi

# ---------------------------------------------------------------------------
if section image "Image template (what init builds, and when an image counts as outdated)"; then
# ---------------------------------------------------------------------------
im() { zsh -c 'set -euo pipefail; source "$1/helpers.zsh"; source "$1/image.zsh"; eval "$2"' x "$LIB" "$1" 2>&1; }
mkdir -p "${XDG_CONFIG_HOME}/agent-shadow"
CTX="${T}/ctx"
im "_image_context ubuntu24 '${CTX}'" >/dev/null
assert_contains "base image installs libatomic1 for Node.js 26" "libatomic1" "$(grep 'apt-get install' "${CTX}/Containerfile")"
assert_contains "Containerfile pins x86_64/amd64 mise alongside arm64" "MISE_SHA256_X64" "$(cat "${CTX}/Containerfile")"
missing=""
for f in ${(f)"$(sed -n 's/^COPY //p' "${CTX}/Containerfile" | awk '{ for (i = 1; i < NF; i++) print $i }')"}; do
  [[ -f "${CTX}/${f}" ]] || missing+="${f} "
done
assert_equal "every file the Containerfile COPYs is in the build context" "" "$missing"
h1="$(im '_image_template_hash ubuntu24')"; h2="$(im '_image_template_hash ubuntu24')"
assert_equal "template hash is stable" "$h1" "$h2"
print 'RUN echo my-layer' > "${XDG_CONFIG_HOME}/agent-shadow/Dockerfile.ubuntu24.append"
im "_image_context ubuntu24 '${CTX}'" >/dev/null
assert_equal "the .append file is inserted before WORKDIR (so it runs as part of the image)" "RUN echo my-layer|WORKDIR /workspace" \
  "$(grep -E '^(RUN echo my-layer|WORKDIR)' "${CTX}/Containerfile" | paste -sd'|' -)"
h3="$(im '_image_template_hash ubuntu24')"
assert_equal "changing the .append file changes the template hash" "differs" "$([[ "$h3" != "$h1" ]] && print differs || print same)"
rm -f "${XDG_CONFIG_HOME}/agent-shadow/Dockerfile.ubuntu24.append"
h4="$(im 'MISE_VERSION=0.0.1; _image_template_hash ubuntu24')"
assert_equal "changing a pin (mise version) changes the template hash" "differs" "$([[ "$h4" != "$h1" ]] && print differs || print same)"
export XDG_STATE_HOME="${T}/state"
assert_equal "an image without a recorded template is outdated" "outdated" \
  "$(im '_image_is_current ubuntu24 agent-base:ubuntu24 && print current || print outdated')"
im 'mkdir -p "$IMAGE_STATE_DIR"; _image_template_hash ubuntu24 > "$(_image_stamp_file agent-base:ubuntu24)"' >/dev/null
assert_equal "an image built from the current template is current" "current" \
  "$(im '_image_is_current ubuntu24 agent-base:ubuntu24 && print current || print outdated')"
print 'RUN echo later' > "${XDG_CONFIG_HOME}/agent-shadow/Dockerfile.ubuntu24.append"
assert_equal "after the .append file changes it is outdated again" "outdated" \
  "$(im '_image_is_current ubuntu24 agent-base:ubuntu24 && print current || print outdated')"
rm -f "${XDG_CONFIG_HOME}/agent-shadow/Dockerfile.ubuntu24.append"

: > "${SAFE_BIN}/calls.log"
out="$("$BIN" tools ls 2>&1)" && rc=0 || rc=$?
assert_equal "tools fails fast when base image is missing" "1" "$rc"
assert_contains "…and tells the user to run init" "agent-shadow init --distro ubuntu24" "$out"
assert_not_contains "…without calling container run (which would try to pull from Docker Hub)" $'\nrun ' $'\n'"$(cat "${SAFE_BIN}/calls.log")"

mkdir -p "${T}/u26"
"$BIN" register --distro ubuntu26 "${T}/u26" >/dev/null 2>&1
"$BIN" register --isolated "${T}/u26" >/dev/null 2>&1
assert_contains "re-registering without --distro keeps the workspace's distro" "|${T:A}/u26|ubuntu26|" "$(cat "$regfile")"
out="$(cd "${T}/u26" && "$BIN" tools ls 2>&1)" && rc=0 || rc=$?
assert_contains "tools inside a workspace infers its registered distro" "agent-shadow init --distro ubuntu26" "$out"
out="$("$BIN" doctor 2>&1)" || true
assert_contains "doctor separates distro and network cleanly" "distro=ubuntu26, network=" "$out"
"$BIN" unregister "${T}/u26" >/dev/null 2>&1
assert_equal "_default_distro_from_images picks single built distro when default is missing" "ubuntu26" \
  "$(im '_image_exists() { [[ "$1" == agent-base:ubuntu26 ]]; }; _default_distro_from_images')"
assert_equal "_default_distro_from_images keeps DEFAULT_DISTRO when multiple are built" "ubuntu24" \
  "$(im '_image_exists() { true; }; _default_distro_from_images')"
: > "${T}/bcalls"
out="$(im '
  _image_exists() { return 1; }
  _eng() {
    local c=0
    [[ -s "'"${T}/bcalls"'" ]] && c="$(<"'"${T}/bcalls"'")"
    c=$(( c + 1 ))
    print -r -- "$c" > "'"${T}/bcalls"'"
    if (( c == 1 )); then
      print -u2 -r -- "Error: unknown: \"open /tmp/123: read-only file system\""
      return 1
    fi
    print -u2 -r -- "build-retried"
    return 0
  }
  _image_ensure proxy agent-proxy:latest 1
')" || true
assert_contains "init resets Apple container builder and retries on read-only builder error" "build-retried" "$out"

# init stops the Apple container builder VM when it built an image, and leaves it alone otherwise
init_run() {   # init_run <engine> <images exist: 0|1> : cmd_init with a fake engine; its calls go to init.log
  : > "${T}/init.log"
  AGENT_SHADOW_ENGINE="$1" HAVE="$2" LOG="${T}/init.log" XDG_CONFIG_HOME="${T}/init/config" XDG_STATE_HOME="${T}/init/state" zsh -c '
    set -euo pipefail
    source "$1/helpers.zsh"; source "$1/image.zsh"; source "$1/egress.zsh"; source "$1/cmd_init.zsh"
    _ensure_container_system() { true; }
    _image_exists() { (( HAVE )); }
    _image_is_current() { return 0; }
    _eng() { print -r -- "$*" >> "$LOG"; }
    cmd_init' x "$LIB" 2>&1
}
out="$(init_run container 0)" || true
assert_contains "init stops Apple builder VM after building images" "builder stop" "$(<"${T}/init.log")"
assert_contains "…and tells the user" "Builder VM stopped" "$out"
out="$(init_run container 1)" && rc=0 || rc=$?
assert_equal "init succeeds when images were already built" "0" "$rc"
assert_not_contains "…without stopping the builder VM" "builder stop" "$(<"${T}/init.log")"
out="$(init_run docker 0)" || true
assert_contains "init builds the images on Linux engines" "build --tag" "$(<"${T}/init.log")"
assert_not_contains "…without a builder to stop" "builder stop" "$(<"${T}/init.log")"
fi

if section engine "Container engine abstraction (Linux podman & docker)"; then
# ---------------------------------------------------------------------------
eng() { zsh -c 'set -euo pipefail; source "$1/helpers.zsh"; eval "$2"' x "$LIB" "$1" 2>&1; }
assert_equal "AGENT_SHADOW_ENGINE selects podman or docker explicitly" "podman docker" \
  "$(AGENT_SHADOW_ENGINE=podman eng 'print -r -- "$AGENT_ENGINE"') $(AGENT_SHADOW_ENGINE=docker eng 'print -r -- "$AGENT_ENGINE"')"
assert_equal "unsupported AGENT_SHADOW_ENGINE is rejected" "1" \
  "$(rc_of env AGENT_SHADOW_ENGINE=bogus zsh -c 'source "$1/helpers.zsh"' x "$LIB")"
assert_contains "podman session args pass --userns=keep-id:uid=1000,gid=1000 --user 0:0 --cap-add=NET_RAW for non-root host user" "--userns=keep-id:uid=1000,gid=1000 --user 0:0 --cap-add=NET_RAW" \
  "$(AGENT_SHADOW_ENGINE=podman eng 'id() { print 1001; }; _eng_session_args; print -r -- "${reply[*]}"')"
assert_contains "docker session args pass AGENT_HOST_UID for non-root host user" "AGENT_HOST_UID=1001" \
  "$(AGENT_SHADOW_ENGINE=docker eng 'id() { print 1001; }; _eng_session_args; print -r -- "${reply[*]}"')"
out="$(AGENT_SHADOW_ENGINE=docker eng '
  PROXY_IMAGE=agent-proxy:latest
  _eng() { print -u2 -r -- "docker $*"; }
  _eng_proxy_start shadow-proxy-demo shadow-demo-net /tmp/cfg
')"
assert_contains "docker proxy uses create on shadow-net first" "docker create --network shadow-net" "$out"
assert_contains "docker proxy connects second network via network connect" "docker network connect shadow-demo-net shadow-proxy-demo" "$out"
assert_contains "docker proxy starts after connecting both networks" "docker start shadow-proxy-demo" "$out"
assert_equal "docker _container_ips filters out 'invalid IP' and keeps real IPs" "172.19.0.2" \
  "$(AGENT_SHADOW_ENGINE=docker eng '_eng() { printf "172.19.0.2\ninvalid IP\n"; }; _container_ips demo')"
fi

if section list "Workspace listing (agent-shadow list): formatting, layout, and engine info"; then
# ---------------------------------------------------------------------------
LS="${T}/list"; mkdir -p "${LS}/config/agent-shadow" "${LS}/home/projects/long"
print -l \
  "homebrew-agent-shadow|${LS}/home/projects/long|ubuntu24|shadow-net" \
  "nevic|${LS}/home/nevic|ubuntu24|shadow-net" \
  "idle|/tmp/other-ws|ubuntu26|" \
  > "${LS}/config/agent-shadow/workspaces"
ls_run() {
  HOME="${LS}/home" XDG_CONFIG_HOME="${LS}/config" zsh -c '
    set -euo pipefail
    source "$1/helpers.zsh"; source "$1/image.zsh"; source "$1/egress.zsh"; source "$1/cmd_doctor.zsh"
    eval "$2"' x "$LIB" "$1" 2>&1
}
assert_equal "_format_uptime formats seconds, minutes, hours, and days" "5s|2m|2h 1m|1d 11h" \
  "$(ls_run 'print -r -- "$(_format_uptime 5)|$(_format_uptime 120)|$(_format_uptime 7260)|$(_format_uptime 126000)"')"
assert_equal "_format_res handles Apple MB and Docker byte values" "4c / 4G|2c / 512M|4c / 4G|1.5c / 1.5G" \
  "$(ls_run 'print -r -- "$(_format_res 4 "4096 MB")|$(_format_res 2 "512 MB")|$(_format_res 4 4294967296)|$(_format_res 1.5 "1536 MB")"')"
assert_equal "_format_docker_status normalizes Docker/Podman Status" "up 2h|up 3d|up ~1h|up <1s" \
  "$(ls_run 'print -r -- "$(_format_docker_status "Up 2 hours")|$(_format_docker_status "Up 3 days (healthy)")|$(_format_docker_status "Up About an hour")|$(_format_docker_status "Up Less than a second")"')"
assert_equal "_format_ports strips /tcp cleanly" "127.0.0.1:3000->3000, 127.0.0.1:8080->8080" \
  "$(ls_run '_format_ports "127.0.0.1:3000->3000/tcp, 127.0.0.1:8080->8080/tcp"')"

out="$(ls_run '
  _container_list_info() {
    printf "agent-nevic|up 3h|192.168.64.37|4c / 4G|||_\n"
    printf "shadow-proxy-nevic|up 3h|192.168.64.38|1c / 512M|||_\n"
  }
  cmd_list
')"
assert_contains "list shows uptime and proxy status for isolated workspace" "up 3h (+proxy)" "$out"
assert_contains "list infers isolated network when proxy runs on Apple container" "shadow-nevic-net" "$out"
assert_contains "list shows the container IP" "192.168.64.37" "$out"
assert_contains "list shows resources" "4c / 4G" "$out"
assert_contains "list shortens HOME prefix in PATH" "~/projects/long" "$out"
assert_not_contains "list omits PORTS column when no ports are published" "PORTS" "$out"
# Every row aligns the DISTRO column even when a slug exceeds 20 chars
dcols="$(print -r -- "$out" | awk '/^(SLUG|homebrew-agent-shadow|nevic|idle) / { col = index($0, "DISTRO") + index($0, "ubuntu"); if (col > 0) print col }')"
assert_equal "list aligns columns dynamically for long slugs" "1" "$(print -r -- "$dcols" | uniq | wc -l | tr -d ' ')"

out="$(ls_run '
  _container_list_info() {
    printf "agent-nevic|up 12m|172.19.0.2|2c / 2G|shadow-net|127.0.0.1:3000->3000|_\n"
  }
  cmd_list
')"
assert_contains "list includes PORTS column when ports are published" "PORTS" "$out"
assert_contains "…and prints the published port mapping" "127.0.0.1:3000->3000" "$out"

out="$(AGENT_SHADOW_ENGINE=docker ls_run '
  _eng() {
    case "$1" in
      ps) printf "agent-nevic|Up 14 minutes|shadow-net|127.0.0.1:4000->4000/tcp|_\n" ;;
      inspect)
        if [[ "$*" == *"NetworkSettings"* ]]; then printf "172.19.0.9\ninvalid IP\n"
        else printf "4000000000|4294967296\n"; fi ;;
    esac
  }
  _container_list_info
')"
assert_contains "docker _container_list_info collects state, IP, resources, network, and ports" "agent-nevic|up 14m|172.19.0.9|4c / 4G|shadow-net|127.0.0.1:4000->4000" "$out"

# Parse sample `container ls` table lines (missing IP, stripped CIDR, compact resources)
out="$(ls_run '
  _apple_ls_parse <<EOF
ID                 IMAGE                                  OS     ARCH   STATE    IP                CPUS  MEMORY   STARTED
agent-nevic        docker.io/library/agent-base:ubuntu24  linux  arm64  running  192.168.64.36/24  4     4096 MB  2026-12-13T04:45:06Z
agent-noip         docker.io/library/agent-base:ubuntu24  linux  arm64  running                    2     2048 MB
EOF
')"
assert_contains "_apple_ls_parse extracts IP, resources, and uptime" "agent-nevic|up " "$out"
assert_contains "…including stripped IPv4 and compact resources" "|192.168.64.36|4c / 4G|" "$out"
assert_contains "…and handles a row without IP or timestamp" "agent-noip|running||2c / 2G|" "$out"
fi

if section usage "Disk usage (agent-shadow usage): what counts, and how sizes are read"; then
# ---------------------------------------------------------------------------
# What each engine really reports is checked by the E2E suites; here: selection, units, du on real files.
UC="${T}/usage"; mkdir -p "${UC}/config/agent-shadow" "${UC}/apple/volumes/home-app" "${UC}/apple/volumes/sparse"
print 'app|/x/app|ubuntu24|shadow-net' > "${UC}/config/agent-shadow/workspaces"
us() {
  XDG_CONFIG_HOME="${UC}/config" AGENT_SHADOW_CONTAINER_DATA="${UC}/apple" zsh -c '
    set -euo pipefail; source "$1/helpers.zsh"; source "$1/image.zsh"; source "$1/egress.zsh"
    source "$1/cmd_usage.zsh"; eval "$2"' x "$LIB" "$1" 2>&1
}
assert_equal "sizes as the engines print them are read in bytes" "0 1200 42100000 4330000000 1610612736 512" \
  "$(us 'local -a r=(); for s in 0B 1.2kB 42.1MB "4.33 GB" 1.5GiB 512B; do r+=("$(_size_to_bytes "$s")"); done; print -r -- "${r[*]}"')"
assert_equal "bytes are shown in the engines' decimal units; unknown as ?" "189 MB|1.66 GB|0 B|?" \
  "$(us 'print -r -- "$(_human_bytes 188936803)|$(_human_bytes 1659895808)|$(_human_bytes 0)|$(_human_bytes "")"')"
out="$(us 'print -l home-app home-other home-appx home- mise-store shadow-e2e-mise foo | _usage_pick_volumes')"
assert_equal "volumes: a registered workspace's home and the toolchains; not home-* of other tools" \
  "home-app	app|mise-store	(toolchains, shared)" "${(j:|:)${(f)out}}"
out="$(us 'print -l agent-app shadow-proxy-app agent-bash-app agent-other buildkit | _usage_pick_containers')"
assert_equal "containers: a registered workspace's VM, sessions and proxy; not agent-* of other tools" \
  "agent-app	app|shadow-proxy-app	app|agent-bash-app	app" "${(j:|:)${(f)out}}"
assert_equal "others: what agent-shadow doesn't own; Apple's builder (own line) left out" "osc52test|home-x" \
  "$(AGENT_SHADOW_ENGINE=container us 'print -l agent-app osc52test buildkit home-x "" | _usage_others agent-app home-app' | paste -sd'|' -)"
assert_equal "others: on Docker/Podman a container named buildkit is just another container" "buildkit" \
  "$(AGENT_SHADOW_ENGINE=docker us 'print -l agent-app buildkit | _usage_others agent-app')"
mkdir -p "${UC}/apple/volumes/home-other" "${UC}/apple/containers/osc52test" "${UC}/apple/containers/agent-app" "${UC}/apple/containers/buildkit"
head -c 1000000 /dev/urandom > "${UC}/apple/volumes/home-other/volume.img"
head -c 3000000 /dev/urandom > "${UC}/apple/containers/osc52test/disk.img"
head -c 1000000 /dev/urandom > "${UC}/apple/containers/agent-app/disk.img"
head -c 1000000 /dev/urandom > "${UC}/apple/containers/buildkit/disk.img"
[[ -f "${UC}/apple/volumes/home-app/volume.img" ]] || head -c 2000000 /dev/urandom > "${UC}/apple/volumes/home-app/volume.img"
# Images: snapshots/<digest> as Apple stores them, and the image list as `image ls --format json` gives it
# (handed over in _APPLE_IMAGES_JSON, which the code fills from the CLI once). a2 is agent-proxy's
# snapshot, also tagged as e2e's proxy; b1 is ubuntu, tagged and untagged; g1 has no snapshot here.
for d in a1:2000000 a2:1000000 b1:1500000 v1:500000; do
  mkdir -p "${UC}/apple/snapshots/${d%%:*}"; head -c "${d#*:}" /dev/urandom > "${UC}/apple/snapshots/${d%%:*}/snapshot.img"
done
img() { print -r -- "{\"configuration\":{\"name\":\"$1\"},\"variants\":[$(printf '{"digest":"sha256:%s"},' "${@:2}" | sed 's/,$//')]}"; }
imgjson="[$(img agent-base:ubuntu24 a1),$(img agent-proxy:latest a2),$(img shadow-e2e-proxy:latest a2),$(img docker.io/library/ubuntu:24.04 b1 b2),$(img docker.io/library/ubuntu@sha256:9c7f200c07e3aaaa b1),$(img ghcr.io/apple/containerization/vminit:0.54.0 v1),$(img gone:1 g1)]"
fake_lists='_APPLE_IMAGES_JSON="$IMGJSON"
  _volume_names() { print -l home-app home-other; }
  _container_names() { print -l agent-app osc52test buildkit; }
  _image_exists() { [[ "$1" == (agent-base:ubuntu24|agent-proxy:latest) ]]; }; _eng_df_totals() { :; }'
assert_equal "jq is installed (macOS 15+ has it; usage reads Apple's image list with it)" "yes" "$(command -v jq >/dev/null && print yes)"
out="$(IMGJSON="$imgjson" AGENT_SHADOW_ENGINE=container us "$fake_lists; _apple_used_images() { :; }; cmd_usage")"
others="$(print -r -- "$out" | awk '/Not agent-shadow.s \(/ { on = 1 } on')"
own="$(print -r -- "$out" | awk '/Not agent-shadow.s \(/ { exit } 1')"
snap() { us "_human_bytes \$(_dir_bytes \"${UC}/apple/snapshots/$1\")"; }
assert_contains "usage lists another tool's container under 'Not agent-shadow's', with its size" "osc52test" "$others"
assert_contains "…and another tool's volume" "home-other" "$others"
row() { us "_usage_row '$1' '$2' \$(_dir_bytes \"${UC}/apple/snapshots/$3\")"; }
assert_contains "…and other images, each with its own size" "$(row ubuntu:24.04 image b1)" "$others"
assert_contains "…an untagged image by its digest, marked shared (same snapshot as ubuntu:24.04)" "$(row ubuntu@9c7f200c07e3 'image, shared' b1)" "$others"
assert_contains "…an image holding agent-shadow's own snapshot, marked shared" "$(row shadow-e2e-proxy:latest 'image, shared' a2)" "$others"
assert_contains "…and an image whose snapshot is not found with an unknown size" "$(row gone:1 image none)" "$others"
assert_equal "…but none of agent-shadow's own items, not Apple's builder, not its VM boot image" "" \
  "$(print -r -- "$others" | awk '$1 == "home-app" || $1 == "agent-app" || $1 == "buildkit" || $1 ~ /^agent-(base|proxy)/ || $1 ~ /vminit/')"
assert_contains "Apple's VM boot image has its own line, with its size, when the version in use is unknown" \
  "Apple's VM boot image (vminit, starts every container; keep it, not counted above): $(snap v1)." "$out"
own_total="$(us 'print -r -- "$(_human_bytes $(( $(_eng_volume_bytes home-app) + $(_eng_container_bytes agent-app) + $(_dir_bytes "$AGENT_SHADOW_CONTAINER_DATA/snapshots/a1") + $(_dir_bytes "$AGENT_SHADOW_CONTAINER_DATA/snapshots/a2") )))"')"
assert_contains "agent-shadow's total counts only its own items" "agent-shadow uses ${own_total}" "$own"
assert_not_contains "…and on Apple needs no shared-layer note (each snapshot is counted once)" "can be a little high" "$own"
other_total="$(us 'print -r -- "$(_human_bytes $(( $(_eng_volume_bytes home-other) + $(_eng_container_bytes osc52test) + $(_dir_bytes "$AGENT_SHADOW_CONTAINER_DATA/snapshots/b1") )))"')"
assert_contains "the others' total counts a shared image part once, and none agent-shadow already counted; how to remove them" \
  "Not agent-shadow's: ${other_total} (sizes shown as ? are not included) (an image marked shared holds data already counted: it is counted once); agent-shadow never removes these ('container image rm NAME', 'container rm NAME', 'container volume rm NAME')." "$others"
assert_equal "podman's localhost/ and Apple's docker.io/library/ names are agent-shadow's image names" "yes yes no" \
  "$(us 'for n in localhost/agent-base:ubuntu24 docker.io/library/agent-proxy:latest xagent-base:ubuntu24; do _usage_image_is "$n" agent-base:ubuntu24 agent-proxy:latest && print -n "yes " || print -n "no "; done' | sed 's/ $//')"
assert_equal "docker/podman: every image with its id and size; an untagged one by its id" \
  "ubuntu:24.04	sha256:b1 77|<none>@c2c2c2c2c2c2	sha256:c2c2c2c2c2c2c2 5" \
  "$(AGENT_SHADOW_ENGINE=docker us '_eng() { case "$1 $2" in
       "image ls") printf "ubuntu:24.04|sha256:b1\n<none>:<none>|sha256:c2c2c2c2c2c2c2\n" ;;
       "image inspect") printf "sha256:b1 77\nsha256:c2c2c2c2c2c2c2 5\n" ;; esac; }
     _eng_images_all' | paste -sd'|' -)"
# Docker/Podman: an image's size includes layers shared with other images (both e2e-base and postgres
# below sit on shared layers), so the others' images part is the engine's total less agent-shadow's
dfake='_volume_names() { print home-app; }; _container_names() { :; }
  _image_exists() { [[ "$1" == (agent-base:ubuntu24|agent-proxy:latest) ]]; }
  _eng_image_parts() { case "$1" in agent-base:ubuntu24) print "sha256:a1 700" ;; agent-proxy:latest) print "sha256:a2 100" ;; esac; }
  _eng_images_all() { printf "agent-base:ubuntu24\tsha256:a1 700\nagent-proxy:latest\tsha256:a2 100\nshadow-e2e-base:ubuntu24\tsha256:e1 700\npostgres:16-alpine\tsha256:p1 400\n"; }
  _eng_volume_bytes() { print 10; }; _eng_container_bytes() { :; }'
out="$(AGENT_SHADOW_ENGINE=docker us "$dfake"'; _eng_df_totals() { printf "images 1500\nvolumes 10\ncontainers 0\n"; }; cmd_usage')"
assert_contains "docker/podman: the others' images are the engine's total (1500) less agent-shadow's image sizes (800), noted" \
  "Not agent-shadow's: 700 B (images: docker's images total less agent-shadow's image sizes, so this can be a little low); agent-shadow never removes these" "$out"
assert_contains "docker/podman: agent-shadow's total notes that its image sizes include shared layers" \
  "agent-shadow uses 810 B (docker image sizes include layers they share, so this can be a little high)" "$out"
out="$(AGENT_SHADOW_ENGINE=docker us "$dfake"'; _eng_df_totals() { :; }; cmd_usage')"
assert_contains "docker/podman: without the engine's total the images' part is unknown, not a sum of overlapping sizes" \
  "Not agent-shadow's: 0 B (sizes shown as ? are not included) (the images' part is unknown: docker gave no total)" "$out"
# After an upgrade of Apple container: `image ls` hides the boot and builder images in use (v2, k1: only
# in state.json and the content store) and shows the old boot image (v1)
for d in v2:700000 k1:900000; do
  mkdir -p "${UC}/apple/snapshots/${d%%:*}"; head -c "${d#*:}" /dev/urandom > "${UC}/apple/snapshots/${d%%:*}/snapshot.img"
done
mkdir -p "${UC}/apple/content/blobs/sha256"
print '{"ghcr.io/apple/containerization/vminit:0.60.1":{"digest":"sha256:iv2"},"ghcr.io/apple/container-builder-shim/builder:0.13.3":{"digest":"sha256:ik1"}}' > "${UC}/apple/state.json"
print '{"manifests":[{"digest":"sha256:v2"}]}' > "${UC}/apple/content/blobs/sha256/iv2"
print '{"manifests":[{"digest":"sha256:k1"},{"digest":"sha256:k2"}]}' > "${UC}/apple/content/blobs/sha256/ik1"
head -c 400000 /dev/urandom > "${UC}/apple/content/blobs/sha256/layer"
mkdir -p "${UC}/bin"
print -r -- '#!/bin/sh
[ "$*" = "system property list --format json" ] || exit 1
echo "{\"build\":{\"image\":\"ghcr.io/apple/container-builder-shim/builder:0.13.3\"},\"vminit\":{\"image\":\"ghcr.io/apple/containerization/vminit:0.60.1\"}}"' > "${UC}/bin/container"
chmod +x "${UC}/bin/container"
out="$(PATH="${UC}/bin:$PATH" IMGJSON="$imgjson" AGENT_SHADOW_ENGINE=container us "$fake_lists; cmd_usage")"
assert_contains "an older VM boot image is listed as old, with its size" "$(row vminit:0.54.0 'image, old' v1)" "$out"
assert_contains "…with the command that removes it" "'container image rm ghcr.io/apple/containerization/vminit:0.54.0' removes it." "$out"
assert_contains "the VM boot image in use (hidden by image ls) has its own line, with its size" \
  "Apple's VM boot image (vminit:0.60.1, starts every container; keep it, not counted above): $(snap v2)." "$out"
assert_equal "…and is the only one to keep" "1" "$(print -r -- "$out" | grep -c 'VM boot image' || true)"
assert_contains "the builder image in use has its own line, with its size" \
  "Apple's builder image (builder:0.13.3, used by init; keep it, not counted above): $(snap k1)." "$out"
assert_contains "the compressed copies of all images have their own line" \
  "Compressed copies Apple container keeps of all images (not counted above): $(us "_human_bytes \$(_dir_bytes \"${UC}/apple/content\")")." "$out"
rm -rf "${UC}/apple/volumes/home-other" "${UC}/apple/containers" "${UC}/apple/snapshots" "${UC}/apple/content" "${UC}/apple/state.json"
assert_equal "a part two images share (one snapshot) is counted once in the total" "105" \
  "$(us 'print -l "d1 100" "d1 100" "d2 5" | _usage_sum')"
head -c 2000000 /dev/urandom > "${UC}/apple/volumes/home-app/volume.img"
dd if=/dev/zero of="${UC}/apple/volumes/sparse/volume.img" bs=1 count=0 seek=1073741824 2>/dev/null
b="$(us '_eng_volume_bytes home-app')"
assert_equal "macOS: a volume's size is what its folder takes on disk (2 MB written)" "yes" \
  "$( [[ "$b" == <-> ]] && (( b >= 2000000 && b < 3000000 )) && print yes || print "no ($b)")"
b="$(us '_eng_volume_bytes sparse')"
assert_equal "macOS: a volume's capacity is not its size (sparse 1 GiB disk image, nothing written)" "yes" \
  "$( [[ "$b" == <-> ]] && (( b < 1000000 )) && print yes || print "no ($b)")"
assert_equal "macOS: a volume not found in the data folder has no size (unknown, not 0)" "" "$(us '_eng_volume_bytes home-gone')"
dfv=$'Images space usage:\n\nREPOSITORY   TAG   IMAGE ID   CREATED   SIZE\nhome-app   x   abc   2 days ago   9GB\n\nLocal Volumes space usage:\n\nVOLUME NAME   LINKS   SIZE\nhome-app      1       42.1MB\nmise-store    0       852MB\n\nBuild cache usage: 0B\n'
assert_equal "docker/podman: a volume's size is read from the volumes section of system df -v" "42100000 852000000 []" \
  "$(DFV="$dfv" AGENT_SHADOW_ENGINE=docker us '_eng() { print -r -- "$DFV"; }
     print -r -- "$(_eng_volume_bytes home-app) $(_eng_volume_bytes mise-store) [$(_eng_volume_bytes home-gone)]"')"
assert_equal "docker/podman: the engine's totals come from system df" "images 1200000000|containers 10000000|volumes 900000000" \
  "$(AGENT_SHADOW_ENGINE=podman us '_eng() { printf "Images|1.2GB\nContainers|10MB\nLocal Volumes|900MB\nBuild Cache|0B\n"; }
     _eng_df_totals | paste -sd"|" -')"
out="$(XDG_CONFIG_HOME="${UC}/config" AGENT_SHADOW_CONTAINER_DATA="${UC}/apple" "$BIN" usage 2>&1)" && rc=0 || rc=$?
assert_equal "agent-shadow usage runs with nothing in the engine" "0" "$rc"
assert_contains "…and prints agent-shadow's total" "agent-shadow uses 0 B" "$out"
fi

if section mise "mise in a session (the image's profile.sh, sourced by bash on the host)"; then
# ---------------------------------------------------------------------------
# A read-only stand-in for /opt/mise, a writable project data dir, and a `mise` that reports its call.
MS="${T}/mise-session"; mkdir -p "${MS}/store" "${MS}/data" "${MS}/bin"
printf '#!/bin/sh\necho "REAL mise $*"\n' > "${MS}/bin/mise"; chmod +x "${MS}/bin/mise"
chmod 555 "${MS}/store"
msh() {
  cd "${MS}" && env -i HOME="${MS}" PATH="${MS}/bin:/usr/bin:/bin" AGENT_SHADOW_STORE="${MS}/store" MISE_DATA_DIR="${2:-${MS}/data}" \
    bash -c 'source "$1/image/profile.sh"; PATH="$3:$PATH"; eval "$2"' x "$LIB" "$1" "${MS}/bin" 2>&1
}
out="$(msh 'mise use node@22')"
assert_contains "mise use (this project) runs mise: it uses the shared version or installs into the project" "REAL mise use node@22" "$out"
out="$(msh 'mise install')"
assert_contains "mise install (this project's mise.toml) runs mise" "REAL mise install" "$out"
out="$(msh 'mise use -g node@24; echo rc=$?')"
assert_contains "mise use -g (all projects) is refused in a session" "rc=1" "$out"
assert_not_contains "…without running mise" "REAL mise" "$out"
assert_contains "…and names the host command, mise's own arguments unchanged" "agent-shadow tools use -g node@24" "$out"
assert_contains "…and how to get it for this project only" "mise use <tool>@<version>" "$out"
out="$(msh 'mise upgrade claude; echo rc=$?')"
assert_contains "mise upgrade claude (what Claude Code suggests) points to agent-shadow tools upgrade claude" "agent-shadow tools upgrade claude" "$out"
assert_contains "…and is refused" "rc=1" "$out"
out="$(env -i HOME="${MS}" PATH="${MS}/bin:/usr/bin:/bin" MISE_DATA_DIR=/home/agent/.local/share/mise bash -c 'source "$1/image/profile.sh"; print_path() { printf "%s\n" "$PATH"; }; print_path' x "$LIB")"
assert_contains "the project's own shims come first on PATH" "/home/agent/.local/share/mise/shims:/opt/mise/shims" "$out"
chmod 755 "${MS}/store"
out="$(msh 'mise use -g node@24')"
assert_contains "with write access (agent-shadow tools) mise use -g runs" "REAL mise use -g node@24" "$out"
fi

if section env "Session environment (--env)"; then
# ---------------------------------------------------------------------------
out="$(HOSTSET=fromhost zsh -c 'set -euo pipefail; source "$1/helpers.zsh"; source "$1/session.zsh"
  unset NOT_ON_HOST 2>/dev/null || true; _session_reset; S_ENV=(A=1 HOSTSET NOT_ON_HOST); _session_env_args; print -r -- "${reply[*]}"' x "$LIB" 2>&1)" || true
assert_equal "--env KEY=VAL and --env KEY (set on the host) arrive; --env KEY unset on the host is left out, no error" \
  "--env A=1 --env HOSTSET=fromhost" "$out"
fi

if section vm "Project VM sessions (the keeper and session scripts, run as real processes on the host)"; then
# ---------------------------------------------------------------------------
# The same sh scripts the VM runs (session.zsh), with the run dir in a temp folder and `env`
# standing in for as-agent. Whether the VM then really stops is tested on a Mac (e2e "run").
vm_script() { zsh -c 'source "$1/helpers.zsh"; source "$1/session.zsh"; print -r -- "${(P)2}"' x "$LIB" "$1"; }
KEEPER_SH="$(vm_script VM_KEEPER_SH)" SESSION_SH="$(vm_script VM_SESSION_SH)" JOIN_SH="$(vm_script VM_JOIN_SH)"
alive() { kill -0 "$1" 2>/dev/null && print alive || print gone; }
# ended <pid> : waits up to 8 s for the VM's keeper to end (it looks once a second): gone or alive.
# Only for "it ends": a check that the VM stays must wait its full time before asking `alive`.
ended() { local i; for (( i = 0; i < 80; i++ )); do kill -0 "$1" 2>/dev/null || break; sleep 0.1; done; alive "$1"; }
export AGENT_SHADOW_STARTUP=2 AGENT_SHADOW_AS_AGENT=env

vm_last_session() {
  sh -c "$KEEPER_SH" k & kp=$!
  sh -c "$SESSION_SH" s "" sh -c 'sleep 2; exit 7' & sp=$!
  sleep 1
  assert_equal "the VM runs while a session runs" "alive" "$(alive $kp)"
  rc=0; wait $sp || rc=$?
  assert_equal "the session's exit code is kept" "7" "$rc"
  assert_equal "the VM ends after its last session" "gone" "$(ended $kp)"
  out="$(sh -c "$SESSION_SH" s "" echo SHOULD-NOT-RUN 2>&1 || true)"
  assert_contains "a session that finds the VM closing says to run again" "was just closing. Run the command again." "$out"
  assert_not_contains "…and doesn't start its program" "SHOULD-NOT-RUN" "$out"
}

vm_two_sessions() {
  sh -c "$KEEPER_SH" k & kp=$!
  sh -c "$SESSION_SH" s "" sh -c 'sleep 1' & sp1=$!
  sh -c "$SESSION_SH" s "" sh -c 'sleep 4' & sp2=$!
  wait $sp1; sleep 2
  assert_equal "ending one session leaves the VM to the others (claude exits, bash goes on)" "alive" "$(alive $kp)"
  wait $sp2
  assert_equal "…and the VM ends with the last of them" "gone" "$(ended $kp)"
}

vm_left_behind() {   # the process left behind outlives the 8 s `ended` waits
  sh -c "$KEEPER_SH" k & kp=$!
  sh -c "$SESSION_SH" s "" sh -c '(sleep 12) >/dev/null 2>&1 & exit 0'
  assert_equal "only the program counts: a process it left behind doesn't keep the VM (servers: use start)" "gone" "$(ended $kp)"
}

vm_start_keeps() {
  sh -c "$KEEPER_SH" k keep & kp=$!
  sleep 4
  assert_equal "a VM from 'start' stays without sessions" "alive" "$(alive $kp)"
  kill $kp
  assert_equal "…until it is stopped" "gone" "$(ended $kp)"
}

vm_start_after_run() {
  sh -c "$KEEPER_SH" k & kp=$!
  sleep 1; : > "${AGENT_SHADOW_RUNDIR}/keep"; sleep 3.5
  assert_equal "'start' on a VM that 'run' started keeps it" "alive" "$(alive $kp)"
  kill $kp 2>/dev/null; wait $kp 2>/dev/null || true
}

vm_no_session() {
  sh -c "$KEEPER_SH" k & kp=$!
  assert_equal "a VM no session reaches ends after the startup window" "gone" "$(ended $kp)"
}

# Joining: the claim written by the join holds the VM open until the session starts
vm_join() {
  sh -c "$KEEPER_SH" k & kp=$!
  sh -c "$SESSION_SH" s "" sh -c 'sleep 1' & sp=$!
  sleep 0.5; rc=0; sh -c "$JOIN_SH" j c1 || rc=$?
  assert_equal "joining a running VM succeeds" "0" "$rc"
  wait $sp; sleep 3
  assert_equal "a joined VM doesn't close before the joining session starts (its last session ended meanwhile)" "alive" "$(alive $kp)"
  out="$(sh -c "$SESSION_SH" s c1 sh -c 'ls "$AGENT_SHADOW_RUNDIR/sessions"')"
  assert_not_contains "the session takes over the claim (removes it)" "claim-c1" "$out"
  assert_equal "…and the VM ends with that session" "gone" "$(ended $kp)"
  rc=0; sh -c "$JOIN_SH" j c2 || rc=$?
  assert_equal "joining a VM that is closing is refused (4), so a new one is started" "4" "$rc"
}

vm_join_lock() {
  sh -c "$KEEPER_SH" k & kp=$!
  sh -c "$SESSION_SH" s "" sh -c 'sleep 1' & sp=$!
  sleep 0.5; mkdir "${AGENT_SHADOW_RUNDIR}/lock"; wait $sp; sleep 2.5
  assert_equal "the VM doesn't close while a join holds the lock" "alive" "$(alive $kp)"
  rmdir "${AGENT_SHADOW_RUNDIR}/lock"
  assert_equal "…and closes after it, with no session left" "gone" "$(ended $kp)"
}

vm_lost_claim() {
  AGENT_SHADOW_CLAIM_TTL=2 sh -c "$KEEPER_SH" k & kp=$!
  sh -c "$SESSION_SH" s "" true; sh -c "$JOIN_SH" j lost
  assert_equal "a claim whose session never came expires" "gone" "$(ended $kp)"
}

# A claim the keeper listed but can't read any more was just taken over by its session, whose own
# entry the keeper's list may miss: counted as running (e2e saw a joined session killed, exit 137).
# The race itself can't be timed here; a claim that can't be read (a folder) stands in for it.
vm_taken_claim() {
  sh -c "$KEEPER_SH" k & kp=$!
  sleep 0.5; mkdir "${AGENT_SHADOW_RUNDIR}/sessions/claim-taken"; : > "${AGENT_SHADOW_RUNDIR}/started"; sleep 3
  assert_equal "a claim that can't be read keeps the VM open (its session has just started)" "alive" "$(alive $kp)"
  rmdir "${AGENT_SHADOW_RUNDIR}/sessions/claim-taken"
  assert_equal "…and the VM ends once it is gone" "gone" "$(ended $kp)"
}

# The scenarios mostly wait, and each has its own run dir, so they run at the same time: each in a
# subshell, its output and counts in files, reported here in order. One that stops before its end
# (a crash, not a failed check) stops the suite, as it would outside a subshell.
scenarios=(vm_last_session vm_two_sessions vm_left_behind vm_start_keeps vm_start_after_run
           vm_no_session vm_join vm_join_lock vm_lost_claim vm_taken_claim)
spids=()
for v in "${scenarios[@]}"; do
  mkdir -p "${T}/${v}"
  ( export AGENT_SHADOW_RUNDIR="${T}/${v}/run"; PASS_COUNT=0 FAIL_COUNT=0
    "$v"; print "$PASS_COUNT $FAIL_COUNT" > "${T}/${v}/counts" ) > "${T}/${v}/log" 2>&1 &
  spids+=($!)
done
for p in "${spids[@]}"; do wait "$p" || true; done
for v in "${scenarios[@]}"; do
  cat "${T}/${v}/log"
  if [[ ! -s "${T}/${v}/counts" ]]; then
    grep -F '[FAIL]' "${T}/${v}/log" >/dev/null || print -r -- "  scenario ${v} stopped before its end"
    exit 1
  fi
  read -r p f < "${T}/${v}/counts"
  PASS_COUNT=$(( PASS_COUNT + p )) FAIL_COUNT=$(( FAIL_COUNT + f )) TEST_COUNT=$(( TEST_COUNT + p + f ))
done
unset AGENT_SHADOW_STARTUP AGENT_SHADOW_AS_AGENT
fi

# ---------------------------------------------------------------------------
if section vmjoin "Project VM: joining a running one or booting it (host side; no waiting)"; then
# ---------------------------------------------------------------------------
out="$(zsh -c 'source "$1/helpers.zsh"; source "$1/session.zsh"; _eng() { print -u2 -r -- "$*"; }
  _vm_create 0 img:1 --name agent-demo; print -u2 -r -- SPLIT; _vm_create 1 img:1 --name agent-demo' x "$LIB" 2>&1)"
assert_contains "a VM started by run is removed when it ends (--rm)" "run --detach --rm --name agent-demo img:1 /bin/sh -c" "${out%%SPLIT*}"
assert_contains "a VM started by start is kept until stop (keep, no --rm)" "agent-shadow-keeper keep" "${out#*SPLIT}"
assert_not_contains "…and not removed on its own" "--rm" "${out#*SPLIT}"

# _vm_joinable on the host: the real join script runs here (_eng exec <name> <cmd…> runs <cmd…>);
# vmj-listed/vmj-all say whether the VM is listed running / at all; a stub sleep plays the time
# passing (VMJ_GONE_AFTER: the VM disappears; VMJ_FAILS: execs that fail like a VM still booting).
vmj() {
  AGENT_SHADOW_RUNDIR="${T}/vmj/run" VMJ="${T}/vmj" zsh -c 'source "$1/helpers.zsh"; source "$1/session.zsh"
    _container_names() { [[ -e $VMJ/${${1:+all}:-listed} ]] && print agent-demo; }
    _eng() { shift 2; if [[ -e $VMJ/fails ]]; then rm -f $VMJ/fails; return 1; fi; print -r -- EXEC >> $VMJ/log; "$@"; }
    sleep() { print -r -- SLEPT >> $VMJ/log; [[ -n ${VMJ_GONE_AFTER:-} ]] && rm -f $VMJ/listed $VMJ/all; }
    _vm_joinable agent-demo && print "JOIN ${VM_CLAIM}" || print NEW' x "$LIB" 2>&1
}
vmj_reset() { rm -rf "${T}/vmj"; mkdir -p "${T}/vmj/run/sessions"; : > "${T}/vmj/listed"; : > "${T}/vmj/all"; }
vmj_reset
out="$(vmj)"
assert_contains "a running project VM is joined" "JOIN " "$out"
assert_equal "…with a claim the VM keeps until the session starts" "1" "$(ls "${T}/vmj/run/sessions" | grep -c '^claim-')"
_session_claim="$(zsh -c 'source "$1/helpers.zsh"; source "$1/session.zsh"; VM_CLAIM=abc; _vm_session_cmd prog a; print -r -- "${reply[5]} ${reply[6]}"' x "$LIB")"
assert_equal "…which the session command passes on" "abc prog" "$_session_claim"
vmj_reset; : > "${T}/vmj/run/closing"
out="$(VMJ_GONE_AFTER=1 vmj)"
assert_equal "a VM that is closing isn't joined: wait until it is gone, then start a new one" "NEW" "${out##*$'\n'}"
assert_contains "…after waiting for it" "SLEPT" "$(<"${T}/vmj/log")"
vmj_reset; : > "${T}/vmj/fails"
out="$(vmj)"
assert_contains "a VM that can't run a command yet (just booted) is asked again and joined, not booted a second time" "JOIN " "$out"
vmj_reset; rm -f "${T}/vmj/listed" "${T}/vmj/all"
out="$(vmj)"
assert_equal "no VM: start one, without waiting" "NEW" "$out"
assert_not_contains "…and without asking one" "EXEC" "$(cat "${T}/vmj/log" 2>/dev/null || true)"
vmj_reset; rm -rf "${T}/vmj/run/sessions"
out="$(vmj)" || true
assert_contains "a VM from an earlier version (no session tracking) is named, with how to stop it" \
  "agent-shadow stop demo" "$out"
assert_not_contains "…and neither joined nor replaced" "JOIN" "$out"

# _vm_boot: two commands that both found no VM boot one at the same moment. The engine's
# `run` fails here as the loser's does (name in use, the winner's VM listed); VMB_FAIL=real: a
# failure with no VM of that name. The real join script runs, as above.
vmb() {
  AGENT_SHADOW_RUNDIR="${T}/vmj/run" VMJ="${T}/vmj" zsh -c 'source "$1/helpers.zsh"; source "$1/session.zsh"
    _container_names() { [[ -e $VMJ/${${1:+all}:-listed} ]] && print agent-demo; }
    _eng() {
      print -r -- "$*" >> $VMJ/eng
      case "$1" in
        run)  [[ -n ${VMB_FAIL:-} ]] || { : > $VMJ/listed; : > $VMJ/all; }
              print -u2 "Error: the container name is already in use"; return 1 ;;
        exec) shift 2; "$@" ;;
      esac
    }
    sleep() { [[ ${VMB_FAIL:-} == late ]] && { : > $VMJ/listed; : > $VMJ/all; }; :; }
    _vm_boot 0 agent-demo img:1 --name agent-demo && print STARTED || print "JOINED ${VM_CLAIM}"' x "$LIB" 2>&1
}
vmj_reset; rm -f "${T}/vmj/listed" "${T}/vmj/all"
out="$(vmb)" || true
assert_contains "two runs boot the project VM at once: the one that loses joins the other's (no 'name already in use')" \
  "JOINED " "$out"
assert_not_contains "…without the engine's error" "already in use" "$out"
assert_equal "a VM left behind is removed without --force (it could be one another run has just started)" \
  "rm agent-demo" "$(grep '^rm ' "${T}/vmj/eng" | sort -u)"
vmj_reset; rm -f "${T}/vmj/listed" "${T}/vmj/all"
out="$(VMB_FAIL=late vmb)" || true
assert_contains "…also when the other VM is listed only a moment after its name is taken (Docker)" "JOINED " "$out"
vmj_reset; rm -f "${T}/vmj/listed" "${T}/vmj/all"
out="$(VMB_FAIL=real vmb)" || true
assert_contains "a VM that really can't start is reported, with the engine's error" \
  "already in use" "$out"
assert_contains "…and the VM's name" "Could not start the project VM 'agent-demo'" "$out"
fi

section_time
print -P "\n%B  Unit results: ${PASS_COUNT} passed, ${FAIL_COUNT} failed (total ${TEST_COUNT}) in $(elapsed $T_START)%b\n"
(( FAIL_COUNT == 0 ))
