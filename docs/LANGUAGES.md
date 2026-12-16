# Language versions

How to set up each language in agent-shadow sessions, with
[mise](https://mise.jdx.dev). Commands marked *host* run on your Mac or Linux
machine; the others run in a session, in the project folder.

## Python

**Default for every project** (host, once):

```bash
agent-shadow tools use -g python@3.13 uv
```

If sessions are running, `tools` asks to stop them first; start them again
afterwards. Every project without its own version now has `python` and `uv`.
Later: `agent-shadow tools upgrade python`, or `tools use -g python@3.14` to
switch.

**A project that needs another version:** if the repo has a `mise.toml`, run
`mise trust` and `mise install` once. Otherwise pin one with
`mise use python@3.11`. A version that isn't the default is downloaded for this
project only (about 10 seconds); the default stays as it is.

**Packages and the virtual environment:** add this to the project's
`mise.toml`:

```toml
[tools]
python = "3.12"
uv = "latest"

[env]
# The venv lives in /home/agent, not in the project folder.
UV_PROJECT_ENVIRONMENT = "{{ env.HOME }}/.venvs/{{ config_root | basename }}"
# Use mise's Python; don't let uv download another one.
UV_PYTHON_DOWNLOADS = "never"
# Create the venv if needed and activate it in this folder.
_.python.venv = { path = "{{ env.HOME }}/.venvs/{{ config_root | basename }}", create = true }
```

```bash
mise trust          # once
uv init --bare      # new project only: writes pyproject.toml
uv add httpx        # adds to pyproject.toml and uv.lock, installs into the venv
uv run pytest       # or just python, pytest, …: the venv is active
```

The project folder keeps only `mise.toml`, `pyproject.toml` and `uv.lock`.
Keeping the venv outside it matters on a Mac: the folder is shared with the
Mac, and a venv built in a session doesn't run there (or the other way round).
After `agent-shadow wash`, `uv sync` rebuilds the venv.

Without uv, leave out the two `UV_` lines: the venv is still created and
active, and `pip install -r requirements.txt` installs into it.

## Node

**Default for every project** (host, once):

```bash
agent-shadow tools use -g node@24
```

**A project that needs another version:** `mise trust` and `mise install` if
the repo has a `mise.toml`, otherwise `mise use node@22`.

**Packages:** `npm install` as usual. `node_modules` stays in the project
folder, which on a Mac is shared with the Mac: packages with native parts
(esbuild, sharp, …) installed in a session don't run on the Mac, and the other
way round. Install where you run the project.

**Global packages:** `npm install -g` fails with the default Node, because
shared toolchains are read-only in sessions. Install them into `/home/agent`
instead:

```bash
npm config set prefix ~/.local   # once per project
npm install -g some-cli          # lands in ~/.local/bin, already on PATH
```

`npx some-cli` needs neither.

## Ruby

**Default for every project** (host, once):

```bash
agent-shadow tools use -g ruby@3.4
```

Ruby is downloaded prebuilt (about 20 seconds); nothing is compiled.

**A project that needs another version:** `mise trust` and `mise install` if
the repo has a `mise.toml`, otherwise `mise use ruby@3.3`.

**Gems:** the default Ruby is read-only in sessions, so give gems a folder in
`/home/agent`, in the project's `mise.toml`:

```toml
[tools]
ruby = "3.4"

[env]
GEM_HOME = "{{ env.HOME }}/.gems/{{ config_root | basename }}"
_.path = ["{{ env.HOME }}/.gems/{{ config_root | basename }}/bin"]
```

Then `mise trust`, `bundle install` and `bundle exec …` as usual. Gems that
compile native code (such as `bcrypt`) need a compiler: see
[Packages that compile](#packages-that-compile).

## Java

**Default for every project** (host, once):

```bash
agent-shadow tools use -g java@temurin-21 maven
```

`temurin-21` is Eclipse Temurin's JDK 21 (`mise ls-remote java` lists the others).
mise sets `JAVA_HOME`.

**A project that needs another version:** `mise trust` and `mise install` if
the repo has a `mise.toml`, otherwise `mise use java@temurin-17`.

**Builds:** `mvn package` as usual. Downloaded dependencies go to `~/.m2` in
`/home/agent`, so they are kept between sessions and never land in the project
folder.

## .NET

**Default for every project** (host, once):

```bash
agent-shadow tools use -g dotnet@9
```

**A project that needs another version:** `mise trust` and `mise install` if
the repo has a `mise.toml`, otherwise `mise use dotnet@8`.

**It needs ICU, which the image doesn't have.** Without it, every `dotnet`
command stops with "Couldn't find a valid ICU package". Either run without
culture-specific formatting, in the project's `mise.toml`:

```toml
[env]
DOTNET_SYSTEM_GLOBALIZATION_INVARIANT = "1"
```

or, if the app needs culture-specific dates, numbers or sorting, add the ICU
library (`libicu74` on Ubuntu 24.04) with an
[append file](../README.md#customizing-the-image).

Then `dotnet new`, `dotnet run` and `dotnet build` work as usual; NuGet
packages go to `~/.nuget` in `/home/agent`.

## Rust

```bash
agent-shadow tools use -g rust       # host, once
agent-shadow tools upgrade rust      # host, later
```

## Go

```bash
agent-shadow tools use -g go         # host, once
agent-shadow tools upgrade go        # host, later
```

A project that pins a version: `mise use go@1.24`.

## Packages that compile

Some packages build native code when installed: Ruby gems such as `bcrypt`,
Python packages without a prebuilt wheel for Linux, and npm packages that use
`node-gyp`. The image has no compiler. Add `build-essential` (and any library
the error names) with an [append file](../README.md#customizing-the-image).

## Headless browsers (Playwright)

Sessions run as `agent` without `sudo`, so `playwright install-deps` cannot run
inside a container. Instead, add Chromium's shared libraries in an
[append file](../README.md#customizing-the-image) (`~/.config/agent-shadow/Dockerfile.ubuntu24.append`):

```dockerfile
RUN apt-get update && apt-get install -y --no-install-recommends \
      libasound2t64 libatk-bridge2.0-0t64 libatk1.0-0t64 libatspi2.0-0t64 \
      libcairo2 libcups2t64 libdbus-1-3 libdrm2 libgbm1 libglib2.0-0t64 \
      libnspr4 libnss3 libpango-1.0-0 libx11-6 libxcb1 libxcomposite1 \
      libxdamage1 libxext6 libxfixes3 libxkbcommon0 libxrandr2 \
      libfontconfig1 libfreetype6 fonts-liberation && \
    rm -rf /var/lib/apt/lists/*
```

Rebuild the shared `ubuntu24` base image once on the host so every registered
`ubuntu24` project gets those libraries (if a project already has a background
container running from `agent-shadow start`, `stop` it so the next `start` or
`run` uses the rebuilt image):

```bash
agent-shadow init --force              # host: updates agent-base:ubuntu24 for all ubuntu24 projects
agent-shadow stop                      # only if this project has a running `start` container
```

Then install the browser binary per project inside a session (not `install-deps`):

```bash
npx playwright install chromium   # or: playwright install chromium
```

The browser downloads into `/home/agent/.cache/ms-playwright`, so it persists
across sessions and is removed by `agent-shadow wash`.

- **With `--isolated`:** Playwright's download CDN is not in the default
  allowlist, so either approve those hosts at the prompt or run
  `playwright install chromium` in a non-isolated session first.
- **Crashes on large pages:** containers have a small `/dev/shm`; launch
  Chromium with `--disable-dev-shm-usage` if needed.
- **Other distros or missing libraries:** if Chromium names another missing
  `.so` (for example on `ubuntu26`), add that package to the append file and
  re-run `agent-shadow init --force`.

## Which version is in use?

```bash
mise ls           # every tool, and "(shared)" when it is the default
mise where python # where it is installed
mise doctor       # when something isn't found
```
