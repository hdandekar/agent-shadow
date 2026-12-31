#!/bin/zsh
# mutants.zsh — prove the tests catch real failures by breaking the code on purpose.
#
# Each mutant copies the repository to a temp folder, makes one deliberate change that
# re-introduces a bug (e.g. mounts /opt/mise read-write, drops the 127.0.0.1 binding), and runs
# the tests that should notice. A test run that FAILS means the mutant was caught: KILLED (good).
# A run that still passes means no test noticed: SURVIVED (bad, the test needs work).
# A run that ends without a failing check of its own sections (a crash, a container of yours in the
# way, no network during setup) proves nothing: ERROR, never KILLED. A Mac mutant that the suite's
# setup should catch says so with the pseudo-section "setup" (mac:setup,tools).
#
#   zsh tests/mutants.zsh --unit            host-only mutants (fast; any OS)
#   zsh tests/mutants.zsh --mac             mutants checked by the real-Mac suite (slow)
#   zsh tests/mutants.zsh --only NAME[,…]   just these mutants
#   zsh tests/mutants.zsh --check           only check every mutant still applies (no tests)
#   zsh tests/mutants.zsh --list
#   --jobs N                                unit mutants run N at a time (default: CPU cores);
#                                           Mac mutants always run one at a time (one engine)
#
# Your working tree is never modified. Before the mutants, the unmodified copy is tested once
# (baseline) — mutants only mean something if that passes. --no-baseline skips it.
# A mutant's run stops at its first failing test (AGENT_SHADOW_FAIL_FAST=1): one failure is what
# kills it, and a mutant that survives runs every test anyway. The baseline runs in full.
# Mutants that change the Containerfile are not listed: `init` keeps an existing image, so
# they would not reach the containers.

set -uo pipefail
zmodload zsh/datetime
T_START=$EPOCHREALTIME
elapsed() { printf "%.1fs" $(( EPOCHREALTIME - $1 )); }
REPO_ROOT="${${(%):-%x}:A:h:h}"

# name | suite (unit:<sections> or mac:<sections>, the sections that must catch it) | file | text to find (exact) | replacement | bug re-introduced
local -a M=()
m() { M+=("${(pj:\x1f:)@}"); }

# ---- host-only (tests/unit_test.zsh --only <sections>) -----------------------------------------
m slug-collision unit:registry lib/agent-shadow/helpers.zsh \
  '  if ! _registry_lookup_by_slug "$base"; then' '  if true; then' \
  "two folders with the same name share one slug (and one /root)"
m watch-no-hooks unit:integrity lib/agent-shadow/integrity.zsh \
  $'  ".git/hooks/*"\n' '' "new git hooks are not reported"
m watch-no-gitattributes unit:integrity lib/agent-shadow/integrity.zsh \
  $'  ".gitattributes"' $'  # ".gitattributes"' ".gitattributes changes are not reported"
m watch-no-envrc unit:integrity lib/agent-shadow/integrity.zsh \
  $'  ".envrc"\n' '' ".envrc changes are not reported"
m integrity-loses-exit-code unit:integrity lib/agent-shadow/integrity.zsh \
  $'  _integrity_report "$root" "$before" "$after" "this session"\n  return $rc' \
  $'  _integrity_report "$root" "$before" "$after" "this session"\n  return 0' \
  "the agent's exit code is replaced by 0"
m git-hooks-enabled unit:git lib/agent-shadow/cmd_git.zsh \
  $'    -c core.hooksPath=/dev/null\n' '' "agent-shadow git runs repository hooks"
m git-credential-kept unit:git lib/agent-shadow/cmd_git.zsh \
  '    -c credential.helper=          #' '    #' "the repository's credential.helper runs"
m git-editor-from-repo unit:git lib/agent-shadow/cmd_git.zsh \
  'GIT_PAGER="$pager" GIT_EDITOR="$editor" \' 'GIT_PAGER="$pager" \' "the repository's core.editor runs"
m egress-unanchored unit:egress lib/agent-shadow/egress.zsh \
  'print -r -- "^${prefix}${p}\$"' 'print -r -- "${prefix}${p}"' \
  "allowlist patterns match look-alike hosts (npmjs.org.evil.com)"
m egress-validator-open unit:egress lib/agent-shadow/egress.zsh \
  '  [[ -n "$h" && ${#h} -le 253 ]] || return 1' '  return 0' \
  "any string (incl. AppleScript) is accepted as a host"
m proxy-default-allow-unit unit:egress lib/agent-shadow/egress.zsh \
  'FilterDefaultDeny Yes' 'FilterDefaultDeny No' "the proxy allows every host"

m vm-ignores-sessions unit:vm lib/agent-shadow/session.zsh \
  '    if [ -d "/proc/${f##*/}" ] || kill -0 "${f##*/}" 2>/dev/null; then busy=1; else rm -f "$f"; fi' '    rm -f "$f"' \
  "the VM ends while sessions still run"
m vm-session-while-closing unit:vm lib/agent-shadow/session.zsh \
  'if [ -e "$d/closing" ]; then' 'if false; then' \
  "a session starts in a VM that is shutting down (and dies with it, without a word)"
m vm-run-kept unit:vmjoin lib/agent-shadow/session.zsh \
  'local -a mode=() rm=(--rm)' 'local -a mode=() rm=()' \
  "VMs started by run are left behind after their last session"

m vm-joins-closing unit:vmjoin lib/agent-shadow/session.zsh \
  '[ -e "$d/closing" ] && { rmdir "$d/lock"; exit 4; }' 'true' \
  "run joins a VM that is shutting down and fails (container is not running)"
m vm-claim-ignored unit:vm lib/agent-shadow/session.zsh \
  'if [ $((now - ${c:-0})) -lt "${AGENT_SHADOW_CLAIM_TTL:-60}" ]; then busy=1; else rm -f "$f"; fi' 'rm -f "$f"' \
  "a VM closes between run's join and its exec (failed to start process / container is stopped)"
m vm-taken-claim-closes unit:vm lib/agent-shadow/session.zsh \
  '        c=0; read -r c 2>/dev/null < "$f" || { busy=1; continue; }' '        c=0; read -r c 2>/dev/null < "$f"' \
  "the VM closes as a joined session starts (its claim gone, its entry not yet listed): exit 137"
m vm-join-unlocked unit:vm lib/agent-shadow/session.zsh \
  '  mkdir "$d/lock" 2>/dev/null || continue' '  mkdir -p "$d/lock"' \
  "the VM closes while a run is joining it"
m vm-probe-failure-is-gone unit:vmjoin lib/agent-shadow/session.zsh \
  '        0) VM_CLAIM="$claim"; return 0 ;;' '        0) VM_CLAIM="$claim"; return 0 ;; 1) return 1 ;;' \
  "a VM that can't run a command yet is taken as gone and a second one is booted (container already exists)"
m vm-boot-race-fails unit:vmjoin lib/agent-shadow/session.zsh \
  '    _vm_joinable "$name" && return 1' '    break' \
  "two runs that find no VM at the same moment: the second fails (container name already in use)"
m vm-boot-force-rm unit:vmjoin lib/agent-shadow/session.zsh \
  '    _eng_rm "$name"' '    _eng_rm -f "$name"' \
  "starting the project VM kills one another run has just started (and its session)"
m vm-boot-no-wait-for-listing unit:vmjoin lib/agent-shadow/session.zsh \
  '      sleep 0.5
    done
    (( listed )) || break' '      break
    done
    (( listed )) || break' \
  "two runs at once on Docker: the second fails because the first's VM isn't listed yet (name already in use)"

m mise-global-in-session unit:mise lib/agent-shadow/image/profile.sh \
  'for a in "$@"; do case "$a" in -g|--global) global=1 ;; esac; done' 'true' \
  "a session changes the shared toolchains of every project (mise use -g)"
m mise-upgrade-in-session unit:mise lib/agent-shadow/image/profile.sh \
  '    upgrade|up|prune|self-update) shared=1 ;;' '    prune|self-update) shared=1 ;;' \
  "mise upgrade in a session fails read-only instead of naming agent-shadow tools upgrade"

m egress-list-hides-builtins unit:egress lib/agent-shadow/egress.zsh \
  '      print -rl -- "${DEFAULT_ALLOWLIST[@]/#/  }" >&2' '      true' \
  "egress list shows only a count of the built-in allowlist, not what is allowed"
m env-unset-crashes unit:env lib/agent-shadow/session.zsh \
  '    elif (( ${(P)+item} )); then reply+=(--env "${item}=${(P)item}")' \
  '    else reply+=(--env "${item}=${(P)item}")' \
  "--env KEY for a variable not set on the host stops run with 'parameter not set'"

m install-uses-cwd unit:install install.sh \
  $'if ! [[ -f "$SCRIPT_PATH" && "${SCRIPT_PATH:t}" == install.sh && -f "${SCRIPT_PATH:A:h}/bin/agent-shadow" ]]; then' \
  $'if ! [[ -f "${PWD}/bin/agent-shadow" ]]; then' \
  "curl … | zsh inside a checkout installs the unverified local files"
m guardrail-allows-workspace unit:rm lib/agent-shadow/image/rm-guard.sh \
  '      /|/root|/home/agent|/workspace|"$HOME"|' '      /|/root|/home/agent|"$HOME"|' "rm -rf /workspace is no longer blocked"
m traffic-hides-dot1 unit:traffic lib/agent-shadow/image/traffic-filter.awk \
  'if (ip !~ /^127\./ && ip != "0.0.0.0")' 'if (ip !~ /^127\./ && ip !~ /\.1$/ && ip != "0.0.0.0")' \
  "traffic hides every address ending in .1, including the Mac (gateway) and 1.1.1.1"
m run-accepts-version unit:registry lib/agent-shadow/cmd_run.zsh \
  '  [[ "$agent" == *@* && "$agent" != */* ]] && \' '  false && \' \
  "run agy@latest gets no hint (and fails later with an invalid container name)"
m image-append-dropped unit:image lib/agent-shadow/image.zsh \
  '      cat "$append"; print' '      true' "the user's .append layers are left out of the image"
m image-hash-ignores-pins unit:image lib/agent-shadow/image.zsh \
  '; print -r -- "${reply[*]}"; }' '; }' "a changed pin (base digest, mise version) doesn't mark images outdated"
m image-always-current unit:image lib/agent-shadow/image.zsh \
  '  [[ -f "$stamp" && "$(<"$stamp")" == "$(_image_template_hash "$1")" ]]' '  true' \
  "outdated images are never reported"
m image-no-builder-reset unit:image lib/agent-shadow/image.zsh \
  '    if (( rc != 0 )) && grep -qi '\''read-only file system'\'' "$build_log" 2>/dev/null; then' \
  '    if false; then' \
  "init fails on a wedged read-only Apple builder instead of resetting and retrying"
m init-keeps-builder unit:image lib/agent-shadow/cmd_init.zsh \
  '    _eng builder stop >/dev/null 2>&1 && \' '    false && \' \
  "init leaves Apple container builder VM running after building images"
m completion-drift unit:help completions/_agent-shadow \
  "    'uninstall:Remove workspaces, their volumes and the config (--purge: images and toolchains too)'" '' \
  "a command is missing from the zsh completion"
m tools-missing-image unit:image lib/agent-shadow/cmd_tools.zsh \
  $'  _image_exists "$tag" || \\\n    _die "Base image \'${tag}\' not found.\\n  Run \'agent-shadow init --distro ${distro}\' first to build it."\n' \
  '' \
  "tools skips the local image check and tries to pull agent-base from Docker Hub"
m register-loses-distro unit:image lib/agent-shadow/cmd_register.zsh \
  '    if _registry_lookup_path "$target_dir"; then' '    if false; then' \
  "re-registering a workspace without --distro resets its distro to default"
m unregister-purge-drops-shared-net unit:registry lib/agent-shadow/cmd_register.zsh \
  '    if [[ "$reg_net" == "shadow-${slug}-net" ]]; then' '    if [[ -n "$reg_net" ]]; then' \
  "unregister --purge removes shared shadow-net instead of only isolated networks"
m unregister-purge-gone-vm-fails unit:registry lib/agent-shadow/cmd_register.zsh \
  '      if ! _unregister_listed "$c"; then _ok "Removed container ${c}"; continue; fi' '      true' \
  "unregister --purge fails when a session VM removed itself on stop (rm then finds nothing)"
m unregister-purge-keeps-failed-entry unit:registry lib/agent-shadow/cmd_register.zsh \
  '    if (( ${#failed} )); then' '    if false; then' \
  "unregister --purge deletes the registry entry even when volume removal failed"
m tools-ignores-workspace-distro unit:image lib/agent-shadow/cmd_tools.zsh \
  '    if _registry_lookup "${PWD:A}"; then' '    if false; then' \
  "tools inside a workspace ignores its registered distro"
m engine-docker-dual-network unit:engine lib/agent-shadow/engine.zsh \
  '    _eng network connect "$net" "$pname" >/dev/null || { _eng_rm -f "$pname"; return 1; }' \
  '    true' \
  "docker egress proxy is never connected to the isolated network"
m podman-skips-keep-id unit:engine lib/agent-shadow/engine.zsh \
  '    reply+=(--userns=keep-id:uid=1000,gid=1000 --user 0:0 --cap-add=NET_RAW)' '    true' \
  "podman sessions drop --userns=keep-id and hit bind-mount UID mismatch"
m docker-ips-keep-invalid unit:engine lib/agent-shadow/engine.zsh \
  '        if (v4 || v6) out = out (out == "" ? "" : ",") a' \
  '        out = out (out == "" ? "" : ",") $0' \
  "docker _container_ips leaks 'invalid IP' and breaks attach network check"
m install-blocks-linux unit:install install.sh \
  'if [[ "$host_os" != (Darwin|Linux) ]]; then' 'if [[ "$host_os" != Darwin ]]; then' \
  "install.sh refuses Linux hosts"
m usage-counts-foreign-volumes unit:usage lib/agent-shadow/cmd_usage.zsh \
  '    elif [[ "$v" == home-?* ]] && (( ${slugs[(Ie)${v#home-}]} )); then' '    elif [[ "$v" == home-?* ]]; then' \
  "usage counts other tools' home-* volumes as agent-shadow's"
m usage-others-lists-builder unit:usage lib/agent-shadow/cmd_usage.zsh \
  '    [[ "$AGENT_ENGINE" == container && "$n" == buildkit ]] && continue' '    true' \
  "usage lists Apple's image builder twice (its own line and under not agent-shadow's)"
m usage-others-lists-own unit:usage lib/agent-shadow/cmd_usage.zsh \
  '    (( ${owned[(Ie)$n]} )) && continue' '    true' \
  "usage lists agent-shadow's own volumes and containers again as not agent-shadow's"
m usage-others-lists-own-images unit:usage lib/agent-shadow/cmd_usage.zsh \
  '    _usage_image_is "$name" "${own_imgs[@]}" && continue' '    true' \
  "usage lists agent-shadow's own images again as not agent-shadow's"
m usage-others-image-part-twice unit:usage lib/agent-shadow/cmd_usage.zsh \
  '        if (( ${+counted[${pk[i]}]} )); then' '        if false; then' \
  "usage counts an image part again under not agent-shadow's when another image already holds it"
m usage-others-sums-docker-layers unit:usage lib/agent-shadow/cmd_usage.zsh \
  '        elif [[ "$AGENT_ENGINE" != container ]]; then counted[${pk[i]}]=1' '        elif false; then :' \
  "usage adds up Docker/Podman image sizes, counting shared layers once per image (more than the engine's total)"
m usage-own-total-hides-layer-note unit:usage lib/agent-shadow/cmd_usage.zsh \
  '  [[ "$AGENT_ENGINE" != container ]] && (( ${#own_imgs} > 1 )) && own_note=' '  false && own_note=' \
  "usage gives agent-shadow's Docker/Podman total without saying shared layers can make it high"
m usage-others-lists-vminit unit:usage lib/agent-shadow/cmd_usage.zsh \
  '    boot=0; [[ "$AGENT_ENGINE" == container && -z "$used_vminit" && "$name" == */apple/containerization/vminit:* ]] && boot=1' '    boot=0' \
  "usage offers Apple's VM boot image (vminit) for removal when it can't tell which one is in use"
m usage-keeps-old-vminit unit:usage lib/agent-shadow/cmd_usage.zsh \
  '    [[ -n "$used_vminit" && "$name" == "${used_vminit%:*}":* ]] && old=1' '    true' \
  "usage doesn't say that a VM boot image left by an older Apple container is no longer used"
m usage-hides-apple-images unit:usage lib/agent-shadow/engine.zsh \
  '  [[ -n "$idx" ]] || return 1' '  return 1' \
  "usage leaves out the boot and builder images Apple's image ls hides"
m usage-shared-part-twice unit:usage lib/agent-shadow/cmd_usage.zsh \
  'NF == 2 && $2 ~ /^[0-9]+$/ && !seen[$1]++ { t += $2 }' 'NF == 2 && $2 ~ /^[0-9]+$/ { t += $2 }' \
  "usage counts an image snapshot two images share twice"
m usage-volume-capacity unit:usage lib/agent-shadow/engine.zsh \
  $'kb="$(command du -sk -x "$1" 2>/dev/null | awk \'NR == 1 { print $1 }\')" || true' \
  $'kb="$(command find "$1" -type f -exec cat {} + 2>/dev/null | wc -c | awk \'{ print int($1 / 1024) }\')" || true' \
  "usage reports a volume's capacity (a sparse disk image's length) instead of what it holds"
m usage-unknown-as-zero unit:usage lib/agent-shadow/engine.zsh \
  $'_dir_bytes() {\n  [[ -d "$1" ]] || return 0' $'_dir_bytes() {\n  [[ -d "$1" ]] || { print 0; return 0; }' \
  "usage shows a size it could not find as 0 instead of unknown"

# ---- real Mac (tests/mac_e2e_test.zsh --only <sections>) -------------------------------------
m stop-skips-change-check mac:lifecycle lib/agent-shadow/cmd_stop.zsh \
  $'  _ok "Stopped workspace container \'${cname}\'."\n  _integrity_check_saved "$slug" "$workspace_root"' \
  $'  _ok "Stopped workspace container \'${cname}\'."' \
  "stop no longer reports files changed since start"
m second-program-new-vm mac:share lib/agent-shadow/cmd_run.zsh \
  '  if _vm_joinable "$cname"; then' '  if false; then' \
  "a second program in a workspace boots its own VM and fails on home-<slug>"
m reuse-unchecked mac:network lib/agent-shadow/egress.zsh \
  '  _container_only_on "$cname" "$net" && return 0' '  return 0' \
  "run/connect reuse a container that is on another network"
m isolated-not-internal mac:egress lib/agent-shadow/cmd_register.zsh \
  '[[ -z "$custom_net" ]] && (( isolated_flag )) && net_args+=(--internal)' 'true' \
  "--isolated networks get direct internet access"
m proxy-default-allow mac:egress lib/agent-shadow/egress.zsh \
  'FilterDefaultDeny Yes' 'FilterDefaultDeny No' "the proxy allows every host"
m proxy-left-running mac:egress lib/agent-shadow/egress.zsh \
  $'  _egress_stop_proxy_if_idle "$slug"\n  return $rc' '  return $rc' "the proxy keeps running after the session"
m tools-forces-tty mac:setup,tools lib/agent-shadow/cmd_tools.zsh \
  '  [[ -t 0 ]] && tty_arg=(--tty)' '  tty_arg=(--tty)' \
  "tools can't run without a terminal (scripts, CI)"
m tools-gate-off mac:tools lib/agent-shadow/cmd_tools.zsh \
  '  _tools_check_running_agents "$vol" "$stop" "${(j: :)${(q-)mise_args[@]}}"' '  true' "tools writes the store while sessions mount it"
m tools-stop-ignored mac:tools lib/agent-shadow/cmd_tools.zsh \
  '      --stop)      stop=1 ;;' '      --stop)      ;;' "tools --stop still refuses instead of stopping the sessions"
m tools-stops-foreign mac:stopall lib/agent-shadow/cmd_tools.zsh \
  '  if (( ${#others} )); then' '  if false; then' "tools writes the store while another agent-* container (maybe with it mounted) runs"
m wash-noop mac:wash lib/agent-shadow/cmd_wash.zsh \
  '  _eng volume rm "$vol_home" >/dev/null 2>&1 || true' '  true' "wash leaves the old /home/agent in place"
m stopall-unscoped mac:stopall lib/agent-shadow/cmd_stop.zsh \
  '      _shadow_owns_container "$c" || continue' '      [[ "$c" == agent-* || "$c" == shadow-proxy-* ]] || continue' \
  "stop --all stops other tools' agent-* containers"
m mise-writable mac:mounts lib/agent-shadow/session.zsh \
  '    --volume "${MISE_VOLUME[$distro]}:/opt/mise:ro"' '    --volume "${MISE_VOLUME[$distro]}:/opt/mise"' \
  "sessions can change the shared toolchains"
m workspace-readonly mac:mounts lib/agent-shadow/session.zsh \
  '    --volume "${root}:/workspace"' '    --volume "${root}:/workspace:ro"' "the agent cannot write the project"
m home-not-persistent mac:home lib/agent-shadow/session.zsh \
  $'    --volume "home-${slug}:/home/agent"\n' '' "/home/agent is lost after every session"
m env-file-ignored mac:env lib/agent-shadow/session.zsh \
  '      reply+=(--env "$line")' '      true' "--env-file never reaches the container"
m publish-all-interfaces mac:lifecycle lib/agent-shadow/session.zsh \
  '    a+=(--publish "127.0.0.1:${host_port}:${container_port}")' '    a+=(--publish "$pub")' \
  "the address given with -p (e.g. 0.0.0.0) is passed through instead of 127.0.0.1 (needs an address on en0/en1)"
m attach-drops-env mac:env lib/agent-shadow/cmd_run.zsh \
  '  exec_args+=("${env_args[@]}" "${egress_env[@]}")' '  exec_args+=("${egress_env[@]}")' \
  "--env/--env-file never reach the session (they only go to the exec, not into the shared VM)"
m traffic-closing-vm-reads-nothing unit:traffic lib/agent-shadow/cmd_traffic.zsh \
  $'    out="$(_eng exec "$vm" /bin/sh -c \'cat /home/agent/.traffic.log 2>/dev/null; exit 0\' 2>/dev/null)" && { print -r -- "$out"; return 0; }' \
  $'    out="$(_eng exec "$vm" /bin/sh -c \'cat /home/agent/.traffic.log 2>/dev/null; exit 0\' 2>/dev/null)"; print -r -- "$out"; return 0' \
  "traffic reports nothing recorded when the VM is closing (exec fails) instead of reading the home volume"
m traffic-closing-vm-clear-skipped unit:traffic lib/agent-shadow/cmd_traffic.zsh \
  '    _eng exec "$vm" /bin/sh -c "$clear_cmd" >/dev/null 2>&1 && return 0' \
  '    _eng exec "$vm" /bin/sh -c "$clear_cmd" >/dev/null 2>&1; return 0' \
  "traffic --clear says cleared when the VM is closing but clears nothing"
m traffic-own-matcher mac:traffic lib/agent-shadow/cmd_traffic.zsh \
  '_traffic_known() { _allowlist_match "$1" "${eres[@]}"; }' \
  '_traffic_known() { local p; for p in "${DEFAULT_ALLOWLIST[@]}" ${(f)"$(_egress_read_list "$ALLOWLIST_FILE")"}; do [[ "${1%:*}" == $~p ]] && return 0; done; return 1; }' \
  "traffic matches the allowlist differently from the proxy ('*.x' not covering x)"
m doctor-ignores-missing-folder mac:doctor lib/agent-shadow/cmd_doctor.zsh \
  '    if [[ -d "$abspath" ]]; then' '    if true; then' "doctor doesn't notice a registered folder that is gone"
m doctor-skips-outdated-image mac:doctor lib/agent-shadow/cmd_doctor.zsh \
  '      _image_is_current "$distro" "$tag" || { _image_warn_if_stale "$distro" "$tag"; all_ok=0; }' '      true' \
  "doctor doesn't report an image built from an older template"
# Running containers only: the suite refuses to start while any of yours run, so this mutant
# can only hit the test's own containers.
m uninstall-unscoped mac:uninstall lib/agent-shadow/cmd_uninstall.zsh \
  '  for c in ${(f)"$(_container_names -a)"}; do _shadow_owns_container "$c" && cnames+=("$c"); done' \
  '  for c in ${(f)"$(_container_names)"}; do [[ "$c" == agent-* ]] && cnames+=("$c"); done' \
  "uninstall removes other tools' agent-* containers"
m uninstall-forgets-leftovers mac:uninstall lib/agent-shadow/cmd_uninstall.zsh \
  '    (( ${UNINSTALL_KEPT[(Ie)$v]} || ${UNINSTALL_FAILED[(Ie)$v]} )) && left=1' '    true' \
  "uninstall deletes the registry while volumes it couldn't remove are left (nothing finds them again)"

m prompt-no-workspace mac:env lib/agent-shadow/session.zsh \
  '  a+=(--env "AGENT_SHADOW_WORKSPACE=${slug}")' '  true' \
  "run and start no longer pass the workspace name the prompt shows"
m owner-first-match unit:registry lib/agent-shadow/helpers.zsh \
  '    (( ${#slug} > ${#best} )) || continue' '    [[ -z "$best" ]] || continue' \
  "a session of 'wheres-shadow' is counted as one of 'shadow' (first matching name wins)"
m list-no-running mac:lifecycle lib/agent-shadow/cmd_doctor.zsh \
  '      background)
        c_state[$REPLY_SLUG]="$state"' '      background)
        true' \
  "list shows every workspace as not running"
m list-no-ip unit:list lib/agent-shadow/cmd_doctor.zsh \
  '        c_ips[$REPLY_SLUG]="$ips"' '        c_ips[$REPLY_SLUG]=""' \
  "list drops container IP addresses for running workspaces"
m runs-as-root mac:run lib/agent-shadow/session.zsh \
  'exec "${AGENT_SHADOW_AS_AGENT:-/usr/local/bin/as-agent}" "$@"' 'exec "$@"' \
  "sessions run as root instead of the non-root 'agent' user"
# Last on purpose: these change an image file, so the test image is rebuilt for each (and once more
# by the next normal run). Only the image's awk (mawk) buffers pipes; macOS's awk can't show it.
m traffic-awk-buffered mac:traffic lib/agent-shadow/image/traffic-monitor.sh \
  'awk -W version </dev/null 2>/dev/null | grep mawk >/dev/null && AWK="awk -W interactive"' 'true' \
  "connections of a short session are never recorded (mawk buffers the pipe)"
m prompt-missing mac:env lib/agent-shadow/image/profile.sh \
  "    *i*) PS1=" "    *i*) _PS1=" \
  "interactive shells get Ubuntu's plain prompt instead of the agent-shadow one"


# ---------------------------------------------------------------------------
MODE="unit" ONLY="" CHECK=0 BASELINE=1 JOBS=""
while (( $# )); do
  case "$1" in
    --unit) MODE=unit ;; --mac) MODE=mac ;; --all) MODE=all ;;
    --only) shift; ONLY="${1:-}"; MODE=all ;;
    --check) CHECK=1; MODE=all ;;
    --no-baseline) BASELINE=0 ;;
    --jobs) shift; JOBS="${1:-}"; [[ "$JOBS" == <1-> ]] || { print -u2 "--jobs needs a number"; exit 2; } ;;
    --list) for e in "${M[@]}"; do f=("${(@ps:\x1f:)e}"); printf '%-28s %-16s %s\n' "${f[1]}" "${f[2]}" "${f[6]}"; done; exit 0 ;;
    *) print -u2 "Unknown option: $1"; exit 2 ;;
  esac
  shift
done

T="${$(mktemp -d "${TMPDIR:-/tmp}/agent-shadow-mutants.XXXXXX"):A}"
LOGS="${REPO_ROOT}/tests/tmp/mutants-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$LOGS"
# Keep the 5 newest log folders (this run's included); nothing else in tests/tmp is touched
(( CHECK )) || rm -rf -- "${REPO_ROOT}"/tests/tmp/mutants-<->-<->(N/om[6,-1])
trap 'rm -rf "$T"' EXIT

# Copy of the working tree (uncommitted changes included), without .git and old logs
snapshot() {
  mkdir -p "$1"
  (cd "$REPO_ROOT" && tar -cf - --exclude ./.git --exclude ./tests/tmp .) | (cd "$1" && tar -xf -)
}
# apply <copy> <file> <from> <to> : exact text replacement of the first occurrence; 3 = not found
apply() {
  FROM="$3" TO="$4" perl -0777 -pi -e '$n += s/\Q$ENV{FROM}\E/$ENV{TO}/; END { exit($n ? 0 : 3) }' "$1/$2"
}
# run_suite <copy> <suite> <log> [fast] : 0 = tests passed; "fast" stops at the first failure
run_suite() {
  local dir="$1" suite="$2" log="$3" fast="${4:+1}"
  if [[ "$suite" == unit:* ]]; then
    AGENT_SHADOW_FAIL_FAST="$fast" zsh "${dir}/tests/unit_test.zsh" --only "${suite#unit:}" > "$log" 2>&1
  else
    AGENT_SHADOW_FAIL_FAST="$fast" zsh "${dir}/tests/mac_e2e_test.zsh" --only "${${suite#mac:}#setup,}" > "$log" 2>&1
  fi
}
wanted() {   # wanted <name> <suite>
  [[ -n "$ONLY" ]] && { (( ${${(s:,:)ONLY}[(Ie)$1]} )); return; }
  case "$MODE" in unit) [[ "$2" == unit:* ]] ;; mac) [[ "$2" == mac:* ]] ;; *) true ;; esac
}

BASE="${T}/base"; snapshot "$BASE"
local -a todo=()
for e in "${M[@]}"; do f=("${(@ps:\x1f:)e}"); wanted "${f[1]}" "${f[2]}" && todo+=("$e"); done
(( ${#todo} )) || { print "No mutants selected."; exit 2; }

# Every mutant names sections its suite has: a misspelt or renamed section would otherwise
# make the suite refuse to start (reported as ERROR, but only after a baseline).
local -a unit_known=(${(f)"$(zsh "${BASE}/tests/unit_test.zsh" --list)"})
local -a mac_known=(setup ${(f)"$(zsh "${BASE}/tests/e2e_test.zsh" --list)"})
local -a wrong=()
for e in "${todo[@]}"; do
  f=("${(@ps:\x1f:)e}")
  case "${f[2]}" in
    unit:?*) for s in ${(s:,:)${f[2]#unit:}}; do (( ${unit_known[(Ie)$s]} )) || wrong+=("${f[1]}: no unit section '${s}'"); done ;;
    mac:setup) wrong+=("${f[1]}: 'setup' needs a section after it (mac:setup,<section>)") ;;
    mac:?*)  for s in ${(s:,:)${f[2]#mac:}};  do (( ${mac_known[(Ie)$s]} ))  || wrong+=("${f[1]}: no Mac section '${s}'"); done ;;
    *) wrong+=("${f[1]}: suite '${f[2]}' names no sections (unit:<sections> or mac:<sections>)") ;;
  esac
done
if (( ${#wrong} )); then
  print -u2 "Mutants that name no valid section (sections: unit ${unit_known[*]}; mac ${mac_known[*]}):"
  print -u2 -l -- "${wrong[@]/#/  - }"
  exit 2
fi

if (( BASELINE && ! CHECK )); then
  local -a suites=()
  for e in "${todo[@]}"; do f=("${(@ps:\x1f:)e}"); suites+=("${f[2]}"); done
  local -a unit_secs=(${(u)${(s:,:)${(j:,:)${${(M)suites:#unit:*}#unit:}}}})
  local -a mac_secs=(${${(u)${(s:,:)${(j:,:)${${(M)suites:#mac:*}#mac:}}}}:#setup})
  print -P "%B── baseline: unmodified copy ──%b"
  if (( ${#unit_secs} )); then
    t0=$EPOCHREALTIME
    run_suite "$BASE" "unit:${(j:,:)unit_secs}" "${LOGS}/baseline-unit.log" || { print "Baseline unit tests FAIL — fix them first (${LOGS}/baseline-unit.log)."; exit 1; }
    print "  unit tests pass (${(j:,:)unit_secs}) in $(elapsed $t0)"
  fi
  if (( ${#mac_secs} )); then
    t0=$EPOCHREALTIME
    run_suite "$BASE" "mac:${(j:,:)mac_secs}" "${LOGS}/baseline-mac.log" || { print "Baseline Mac tests FAIL — fix them first (${LOGS}/baseline-mac.log)."; exit 1; }
    print "  Mac tests pass (${(j:,:)mac_secs}) in $(elapsed $t0)"
  fi
fi

# run_one <index> <entry> : apply one mutant to its own copy and run its suite; the result goes to
# ${T}/res/<index> as "stale", "applies" (--check) or "<exit code> <time>"
run_one() {
  local i="$1"; local -a f=("${(@ps:\x1f:)2}")
  local name="${f[1]}" suite="${f[2]}" file="${f[3]}" from="${f[4]}" to="${f[5]}"
  local copy="${T}/m-${i}" t0 rc
  rm -rf "$copy"; cp -R "$BASE" "$copy"
  if ! apply "$copy" "$file" "$from" "$to"; then
    rm -rf "$copy"; print stale > "${T}/res/${i}.tmp"
  elif (( CHECK )); then
    rm -rf "$copy"; print applies > "${T}/res/${i}.tmp"
  else
    t0=$EPOCHREALTIME
    run_suite "$copy" "$suite" "${LOGS}/${name}.log" fast; rc=$?
    rm -rf "$copy"; print -r -- "$rc $(elapsed $t0)" > "${T}/res/${i}.tmp"
  fi
  mv "${T}/res/${i}.tmp" "${T}/res/${i}"   # whole result or none
}
# caught_by <log> <suite> : the first failing check, if it belongs to the mutant's own sections;
# prints nothing for a run without one, or one that failed in the suite's setup or safety checks
caught_by() {
  local own_setup=0; [[ "$2" == mac:setup,* ]] && own_setup=1
  sed 's/\x1b\[[0-9;]*m//g' "$1" | awk -v own_setup="$own_setup" '
    /^── .* ──$/ || /^\[.*\]$/ { heading = $0 }
    /✗ (\[FAIL\]|FAIL) / {
      if (heading == "[Safety]" || (heading == "── setup ──" && !own_setup)) exit
      sub(/^ *✗ (\[FAIL\]|FAIL) */, ""); print "\"" $0 "\""; exit
    }'
}
# report <index> <entry> : print one mutant's result (in list order) and count it
report() {
  local i="$1"; local -a f=("${(@ps:\x1f:)2}")
  local name="${f[1]}" file="${f[3]}" why="${f[6]}" r rc took caught log="${LOGS}/${f[1]}.log"
  r="$(<"${T}/res/${i}")"
  case "$r" in
    stale)
      stale=$(( stale + 1 )); bad+=("${name}: STALE (text not found in ${file})")
      print -P "%F{yellow}  ? STALE%f    ${name}: the text to change is no longer in ${file}" ;;
    applies) print -P "%F{green}  ✓ applies%f  ${name}" ;;
    *)
      rc="${r%% *}" took="${r#* }"
      if (( rc == 0 )); then
        survived=$(( survived + 1 )); bad+=("${name}: SURVIVED — ${why}")
        print -P "%F{red}  ✗ SURVIVED%f ${name}  (${why}) — no test noticed; ${took}; log: ${log}"
      elif caught="$(caught_by "$log" "${f[2]}")"; [[ -n "$caught" ]]; then
        killed=$(( killed + 1 ))
        print -P "%F{green}  ✓ KILLED%f   ${name}  (${why})  %F{8}${took}%f"
        print -r -- "               caught by: ${caught}"
      else
        errors=$(( errors + 1 )); bad+=("${name}: ERROR — the run failed (exit ${rc}) without a failing check in ${f[2]}; log: ${log}")
        print -P "%F{red}  ! ERROR%f    ${name}  (exit ${rc}, no failing check in ${f[2]}: proves nothing); ${took}; log: ${log}"
      fi ;;
  esac
}

[[ -n "${JOBS:-}" ]] || JOBS="$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || print 1)"
[[ "$JOBS" == <1-> ]] || JOBS=1
print -P "\n%B── mutants ──%b%F{8}  (unit: ${JOBS} at a time; Mac: one at a time)%f"
killed=0 survived=0 stale=0 errors=0
local -a bad=() running=()
local -i next=1 i
mkdir -p "${T}/res"
# flush : print every finished result that is next in list order
flush() { while (( next <= ${#todo} )) && [[ -f "${T}/res/${next}" ]]; do report "$next" "${todo[next]}"; next+=1; done; }
# reap : forget finished jobs (a job is done once its result file is in place)
reap() { local j; local -a still=(); for j in "${running[@]}"; do [[ -f "${T}/res/${j}" ]] || still+=("$j"); done; running=("${still[@]}"); }
for (( i = 1; i <= ${#todo}; i++ )); do
  f=("${(@ps:\x1f:)todo[i]}")
  if [[ "${f[2]}" == mac:* ]] && (( ! CHECK )); then
    # the Mac suite uses the one engine and the workspace VMs: nothing else runs beside it
    while (( ${#running} )); do reap; flush; sleep 0.2; done
    run_one "$i" "${todo[i]}"; flush; continue
  fi
  while (( ${#running} >= JOBS )); do reap; flush; sleep 0.2; done
  run_one "$i" "${todo[i]}" &
  running+=("$i")
  flush
done
while (( ${#running} )); do reap; flush; sleep 0.2; done
wait
flush

if (( CHECK )); then
  print -P "\n%B  Mutants: $(( ${#todo} - stale )) apply, ${stale} stale%b"
  rm -rf "$LOGS"
else
  print -P "\n%B  Mutants: ${killed} killed, ${survived} survived, ${errors} errors, ${stale} stale in $(elapsed $T_START)%b  (logs: ${LOGS})"
fi
(( ${#bad} )) && print -l "${bad[@]/#/  - }"
(( survived == 0 && stale == 0 && errors == 0 ))
