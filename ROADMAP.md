# `agent-shadow` Roadmap

Planned work, written so each item can become a GitHub issue.

---

### Issue 1: More Linux distributions (Fedora, AlmaLinux, Alpine, …)

- **Status:** Planned (design agreed: one Containerfile + `packages.sh`)

#### Goal
Today the images are `ubuntu24` (`ubuntu:24.04`, default) and `ubuntu26` (`ubuntu:26.04`). Add distros from three
families: Debian (`debian`), RHEL (`fedora`, `almalinux`, `rocky`) and Alpine (`alpine`).

#### What differs between distros, and what doesn't
- **Shared, unchanged:** `profile.sh`, `rm-guard.sh`, `entrypoint.sh`, `traffic-monitor.sh` and `traffic-filter.awk`
  are POSIX `sh`/`awk`; tcpdump exists everywhere. The egress proxy image stays Ubuntu (internal, not user-facing).
- **Packages:** `apt-get` vs `dnf` vs `apk`, and some names differ (`xz-utils` vs `xz`; on Alpine `chattr` comes
  from `e2fsprogs-extra`). Alpine has no `bash`, which `run` uses: it must be installed.
- **C library:** Alpine uses musl, so it needs mise's musl build (`mise-v<version>-linux-arm64-musl`, its own
  SHA-256 pin) and its own toolchain volume: tools built for glibc don't run on musl. Fedora/AlmaLinux are glibc
  but ship older versions than Ubuntu 24.04 (AlmaLinux 9: 2.34, Ubuntu 24.04: 2.39), and tools built against a
  newer glibc fail on an older one, so each family gets its own toolchain volume rather than sharing `mise-store`.

#### Design: one Containerfile, distro logic in one script
Keep the single `lib/agent-shadow/image/Containerfile`: the parts agent-shadow depends on (mise and its paths,
the COPYs, the entrypoint) stay in one place, the same reason `run`/`start` share `session.zsh`. Replace its
`apt-get install` line with:
```dockerfile
COPY packages.sh /tmp/packages.sh
RUN sh /tmp/packages.sh && rm /tmp/packages.sh
```
`packages.sh` reads `/etc/os-release` (`ID`, `ID_LIKE`) and installs the same set with the family's manager:

| Family | Manager | Packages |
| :--- | :--- | :--- |
| debian (ubuntu, debian) | `apt-get` | `ca-certificates curl git unzip xz-utils tcpdump e2fsprogs` |
| rhel (fedora, almalinux, rocky) | `dnf` | `ca-certificates curl git unzip xz tcpdump e2fsprogs` |
| alpine | `apk` | `ca-certificates curl git unzip xz tcpdump e2fsprogs-extra bash` |

It fails the build with a clear message for an unknown family. Per distro, `helpers.zsh` gains one table row:
base image + digest, family, libc (selects the mise build and its SHA-256, passed as build arguments) and
toolchain volume (`mise-store`, `mise-store-rhel`, `mise-store-musl`). The user's `Dockerfile.<distro>.append`
works as today, in that distro's own package manager.

#### Steps
1. Add `image/packages.sh`; use it in the Containerfile (Ubuntu first, so the existing images and tests prove it).
2. Extend `SUPPORTED_DISTROS`/`BASE_IMAGE`/`BASE_IMAGE_SHA` with family, libc and toolchain volume per distro;
   add the musl mise pin. `init`/`run`/`start`/`tools` already pick the volume from `MISE_VOLUME[$distro]`.
3. Unit tests: `packages.sh` picks the right manager and list for sample `/etc/os-release` files (run on the host
   with a stub for the package manager that records its arguments); every family's toolchain volume differs
   where the libc differs.
4. Mac: `make e2e DISTRO=<name>` runs the suite against `shadow-e2e-base:<name>` (setup registers with `--distro`),
   so node from mise, `traffic`, `rm` guard and the rest are checked on that distro. Add one mutant per family
   (e.g. drop `bash` from the Alpine list) to prove the suite notices.

---

### Issue 2: Linux (Podman or Docker) and Windows (WSL2) hosts

- **Status:** Linux (`podman` and `docker`) implemented; WSL2 next

#### Implemented for Linux
1. **Engine abstraction (`engine.zsh`):** Apple `container` on macOS, `podman` (preferred, rootless with `--userns=keep-id`) or `docker` (`AGENT_SHADOW_ENGINE` overrides) on Linux, including Docker's two-step proxy network attach (`create` + `network connect` + `start`), multi-arch `mise` checksums (`arm64` + `x64`), host UID alignment, `zenity`/`kdialog` egress dialog fallback, and Linux `install.sh` / `doctor`.

#### Remaining for Windows (WSL2)
On Windows, WSL2 mounts the Windows drives under `/mnt/c/Users/<user>/` by default. An agent running directly
in WSL2 can read Windows credentials (`.ssh`, `.aws`), browser data and personal files, and can delete them.
- Detect WSL2 (`/proc/sys/fs/binfmt_misc/WSLInterop` / `WSL_DISTRO_NAME`).
- Refuse `/mnt/<drive>`, `/mnt/<drive>/Users`, etc. in `cmd_register.zsh`, and warn when registering projects on slow `/mnt/<drive>` DrvFs mounts.

---

### Issue 3: Remote editing over SSH (Zed, VS Code)

- **Status:** Idea, needs more thought. A probe of the transport is pending on Mac and Linux.

#### Goal
Edit a workspace from Zed or VS Code on the Mac while the editor's server and language servers run inside the
workspace VM, next to the project's toolchains. The Mac then needs only the editor: no language servers, SDKs or
libraries installed on the host. `agent-shadow connect` already gives a shell; this is for editors that work
over SSH (Zed remote projects, VS Code Remote-SSH). Connecting *out* to remote servers is not part of this:
SSH keys stay off the VM (docs/SECURITY.md §1).

#### Proposed approach: SSH through `exec`, no listening port
```
# ~/.ssh/config
Host shadow-<slug>
  ProxyCommand agent-shadow ssh-proxy <slug>
```
`ssh-proxy` joins the workspace VM the way `run`/`connect` do (`_vm_joinable`, so the session is counted and
the VM doesn't close under the editor) and runs `sshd -i` as `agent` through `<engine> exec -i`. Nothing listens
on the network, so the loopback-only port rule is untouched and `--isolated` works the same.
- Image: `openssh-server`; key login only, with the user's **public** key; `sshd` runs as `agent`, not root.
- Host key kept in the workspace's `/home/agent` volume, so the fingerprint doesn't change between VMs.
- PATH and mise variables set with `sshd`'s `SetEnv`, so language servers find the toolchains without relying on
  the editor starting a login shell.
- Files changed during an SSH session reported like `connect`'s.

#### Where the editor's pieces live
- **Editor server** (`~/.zed_server`, `~/.vscode-server`): per workspace in `/home/agent`. It must match the
  editor version on the Mac exactly and needs writable state, so it can't live in the read-only `/opt/mise`
  or the base image. `wash` removes it; the editor reinstalls it.
- **Language servers** (`rust-analyzer`, `gopls`, `pyright`, …): shared, installed once with `agent-shadow tools`
  into `mise-store`, with the editor pointed at the one on PATH (per-language settings in Zed and VS Code).

#### Requirement: keep disk usage flat
Editor support must not keep growing disk use per workspace or per editor update.
- **Where it grows:** an editor server copy in every workspace's `/home/agent`; old server versions left behind
  after each editor update (VS Code keeps one folder per release under `~/.vscode-server/bin/`); language
  servers and extensions each editor downloads for itself.
- **Language servers:** shared only, installed once with `agent-shadow tools` into `mise-store`; turn off the
  editors' own downloads and point them at PATH. Nothing language-specific per workspace.
- **Editor server:** options to weigh:
  1. One read-only shared copy per editor version (a store like `mise-store`, filled by a gated command the
     way `tools` is), with the editor's install path pointed at it (VS Code `remote.SSH.serverInstallPath`;
     Zed: unknown). A writable volume can't be shared, because Apple `container` attaches it to one VM at a time.
     Cost: a manual step after each editor update.
  2. Per workspace, but only the current version: `ssh-proxy` removes older server versions when a newer one
     is in use. Simple; still one copy per workspace.
- **Extensions and editor state:** per workspace and writable; keep them out of the shared stores.
- **Image:** only `openssh-server` (once, shared by all workspaces); nothing editor-specific in the base image.
- **Visible:** `agent-shadow usage` lists editor servers per workspace, and `wash` removes them.

#### Target layout to test against
One workspace per customer, several repos inside: e.g. `custA/` (4 repos, one language each) and `custB/`
(3 repos, one language, different Python versions per repo), each registered once. Expected: one editor
server per customer (not per repo); each repo opened as its own editor window on the same host
(`shadow-custA:/workspace/repo1`), so language servers start in that repo and mise picks its versions.
To verify: what happens when the whole customer folder is opened as one window (language servers start at
`/workspace`, so per-repo versions of one language may not be picked).

#### Open questions
- Does `container exec -i` carry SSH's binary stream reliably (bulk transfer, several sessions at once, TCP
  forwarding for VS Code)? How long does a fresh connection take?
- Editor downloads: both editors fetch their server (and often language servers) from the internet inside the
  VM. On `--isolated` these hosts need allowlisting, or the editor uploads the server from the Mac (both have
  a setting; not yet verified).
- Memory: editor server plus language servers may need more than the default VM memory.
- Trust: the editor server lives where the agent can write, so it is as untrusted as the agent, and the editor
  on the Mac talks to it (same concern as docs/SECURITY.md §4).
- Tests: unit test for the generated `sshd` config and proxy command, an e2e check with a real `ssh` login on
  Mac and Linux, a mutant, and README / SECURITY.md / TESTING.md updates.
