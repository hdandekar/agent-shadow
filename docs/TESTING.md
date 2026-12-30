# Testing agent-shadow end-to-end (Mac & Linux)

The real end-to-end suite lives in [tests/e2e_test.zsh](../tests/e2e_test.zsh) ([tests/mac_e2e_test.zsh](../tests/mac_e2e_test.zsh) wraps it for macOS). The checks cover what agent-shadow decides (the flags it passes, the files it writes, what it refuses, which containers it touches) against a real container engine (Apple `container` on macOS, or `podman` / `docker` on Linux). Host-only `make test` and `make mutants` run in CI on macOS and Linux, and `make e2e-linux` (Docker and Podman) runs in CI on Ubuntu; Apple `container` tests (`make e2e`) only run on a real Mac.

The host-only tests have sections too: `make test SECTIONS=egress,vm` runs only those
(`zsh tests/unit_test.zsh --list` names them; the safety checks always run). `make mutants` runs each
host-only mutant against just the sections named for it (`unit:egress` in tests/mutants.zsh), so
a mutant counts as caught only when the test meant for it fails. Host-only mutants run in parallel
(one per CPU core; `--jobs N` to change it), and each mutant's run stops at its first failing test,
which is what catches it; the baseline still runs in full.

## Before you start

- **macOS (`make e2e`):** macOS 26 or later, Apple `container` installed and running (`container system status`).
- **Linux (`make e2e-linux`):** `podman` (rootless) or `docker` running, plus `zsh` (`AGENT_SHADOW_ENGINE=podman|docker` selects which engine to test).
- Run from this repository checkout.
- No agent-shadow container running (`agent-shadow stop --all`): the suite refuses to start otherwise,
  because `tools` (which it tests) refuses to write toolchains while sessions use them.

## 1. `make e2e` / `make e2e-linux`

```zsh
make e2e                                      # Mac (Apple container): ~10 minutes, plus one image build the first time
make e2e-linux                                # Linux (prefers podman, else docker)
AGENT_SHADOW_ENGINE=docker make e2e-linux     # Linux: force Docker
make e2e SECTIONS=run,egress                  # only some sections (setup always runs)
```

**What it touches on your Mac:** everything it creates is named `e2e<random id>` (folders,
workspaces, containers, volumes, networks) and is removed when it exits, even after a failure or
Ctrl-C. It keeps its own registry and approvals in a temp folder, so your workspaces aren't read, and
its own toolchain volume `shadow-e2e-mise` (kept so node is downloaded once; `E2E_CLEAN_MISE=1` removes
it), so your `mise-store` isn't touched. It builds its own images `shadow-e2e-base:ubuntu24` and
`shadow-e2e-proxy:latest` from this checkout (the first time, and again whenever the template changed) and keeps
them (`E2E_CLEAN_IMAGES=1` removes them): your `agent-base`/`agent-proxy` images are never rebuilt. Which
template built them is recorded per engine in `~/.local/state/agent-shadow-e2e/<engine>/`, so Docker and Podman on
one machine each rebuild their own. `shadow-net`
is created if missing and never removed. Approval dialogs are suppressed.

| Section | agent-shadow behaviour each check protects |
| :--- | :--- |
| setup | `init`, `register`, `register --isolated`, `tools use -g` work without a terminal |
| tools | toolchains installed with `tools` are on PATH in a session; `tools` refuses while a session runs, names it, and stops nothing; `tools --stop` stops it and runs mise |
| run | the project VM is removed when the program exits (also an interactive shell); sessions run as non-root `agent`; project mounted read-write at `/workspace` (and owned by the host user on Linux); a subfolder maps to the same subfolder; `/opt/mise` read-only; `mise use -g` in a session is refused and names `agent-shadow tools`; `mise use` of a shared version uses it without copying, of another version installs it into the project's `/home/agent`; `/home/agent` persists per workspace; `--env`, `--env KEY`, `--env-file` arrive; the exit code is returned; an interactive shell's prompt names the workspace; a git hook written by the session is reported; a second program runs in the same project VM while another runs (once the first is running in it: it joins, the first goes on, its `--env` stays its own); another project runs at the same time with the shared read-only toolchains; the VM is removed after its last session |
| lifecycle | `list` shows the running workspace with uptime, IP and resources; `start -p` publishes on 127.0.0.1 only (not on the Mac's network address); `connect` and an attaching `run` run as `agent` and get the toolchains and `--env-file`; `stop` reports files changed since `start` and removes the container |
| network | a running container is reused only on the requested network (shared vs `--isolated`, for `run` and `connect`); a refused run starts no proxy; `stop` stops the workspace's proxy |
| egress | an `--isolated` network has no direct internet; an allowlisted registry works through the proxy; other hosts are refused and reported; `egress allow` takes effect; approval during a session works on retry and is stored for that workspace only; the proxy stops with the session |
| wash | state written in `/home/agent` (checked there first, in a new VM) is emptied by wash; project files are untouched |
| registry | two folders with the same name get separate slugs and separate `/home/agent`; `unregister` by path removes only that folder; `unregister --purge` also removes its containers and home volume |
| traffic | a host not on the allowlist is listed; `'*.example.org'` covers `example.org` exactly as in the proxy; a connection to the Mac (gateway) is listed and labelled; `--all`, `--clear` |
| usage | lists the images, the toolchain volume, both workspaces' home volumes and the running workspace container, each with a size found (none `?`; images and toolchains above zero); lists an unrelated `home-*` volume only under "Not agent-shadow's", with its size, and the base image under another name there too, as `image, shared`; prints agent-shadow's total, the others' total and the engine's total for everything |
| doctor | finds the images; reports a registered folder that is gone; reports an image built from an older template, and `run` warns about it but still runs |
| stopall | `stop --all` stops workspace containers and leaves another `agent-*` container running; `tools --stop` refuses while that container runs and leaves it alone |
| uninstall | `./install.sh` installs a working command; `agent-shadow uninstall --yes` reports a volume it can't remove (still in use) and then keeps the config and the program, and once run again removes the workspaces' containers, volumes and isolated networks, the CLI and config, and keeps unrelated `agent-*`/`home-*`/`shadow-*` resources, the images, the toolchain volume and `shadow-net` |

**Reading the result:** every line is `✓ PASS`, `✗ FAIL` or `- SKIP (reason)`; nothing only warns.
A failure prints the command, its exit code and the last 25 lines of its output. The run ends with
`Results: N passed, M failed, K skipped` and the path of a log in `tests/tmp/`.
A SKIP is expected only for "not reachable on the Mac's network address" when `en0`/`en1` has no address.

Logs are cleaned up by the suites themselves: `tests/tmp/` keeps the 10 newest e2e logs per engine and the
5 newest `mutants-*` folders. Copy a log elsewhere to keep it.

## 2. `make mutants-mac`: do these checks really fail?

`make e2e` tests the code; the mutants test the tests. Each one breaks the code on purpose, and the checks
must notice.

```zsh
zsh tests/mutants.zsh --list                       # what each mutant breaks
make mutants-mac                                   # all Mac mutants
zsh tests/mutants.zsh --only mise-writable,reuse-unchecked
```

Each mutant copies the repository to a temp folder (your checkout is never changed), puts back one
real bug (`/opt/mise` mounted read-write, ports published on every interface, `--env-file` dropped
on attach, the network check skipped, the proxy allowing every host, `stop --all` or uninstall
touching other tools' containers, …) and runs the `make e2e` sections that should catch it.

- `✓ KILLED`: a check failed, as it should; the line names the check that caught it.
- `✗ SURVIVED`: the bug went unnoticed, so that check needs work. Paste it.
- `! ERROR`: the run failed, but not in a check of the mutant's own sections (setup failed, a container
  of yours was in the way, the suite crashed). It proves nothing: see the log, then run it again.
- `? STALE`: the code changed and the mutant no longer applies.

The unmodified copy is run first; if that baseline fails, the mutant results mean nothing. Mac mutants
run one at a time (one engine), each stopping at its first failing check, so a killed mutant's log
shows only the check that caught it.

**How long it takes:** every mutant is a separate `make e2e` run of its sections, and most of its time is
the VMs booted before the check that catches it; setup and cleanup take only about 2 s. Each section prints
its time, so the logs show where it goes. Right after a passing `make e2e` of the same code, the baseline
only repeats it: `zsh tests/mutants.zsh --mac --no-baseline` skips it. Use `--only` to check a few mutants.
The last two mutants (`traffic-awk-buffered`, `prompt-missing`) change an image script, so the test image is
rebuilt for each, and once more by your next `make e2e`: a few extra minutes each.

## 3. Two checks a script can't judge

Do these after a change to egress approval or to how `run` starts an agent.

1. **Approval dialog.** `agent-shadow register --isolated <dir>`, then in it
   `agent-shadow run bash -c 'curl -sI https://example.org'`.
   A macOS dialog asks to allow `example.org` for that workspace (Deny after 30 s). Allow, re-run: it connects.
2. **Interactive agent.** `agent-shadow run claude` (or another agent) in a registered folder. The agent's
   screen is not garbled by agent-shadow output, and after you exit, a change to e.g. `package.json`
   made during the session is listed.

## 4. Reporting

Paste:
- the `make e2e` log from `tests/tmp/` (or at least every `✗ FAIL` block),
- the `make mutants-mac` summary and any `SURVIVED`/`STALE` lines,
- for section 3: what you saw,
- `sw_vers -productVersion` and `container --version`.
