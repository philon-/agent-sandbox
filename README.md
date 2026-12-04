# claude-sandbox

Run Claude Code (with `--dangerously-skip-permissions` if you like) inside a
VS Code dev container that **can't reach your host**. It has no access to your
home directory, SSH keys, git or registry credentials, container engine,
display, LAN or host services. Only the one project folder you choose is shared.

This repo is a reusable template. It holds:

- a polyglot **base image** (Node 22, Python 3, Go, Rust, build tools, Claude Code CLI),
- a **host CLI** (`sandbox`) that generates a locked-down dev container config
  for each project and runs the firewall,
- a **hardened VS Code launcher** (`code-sandbox`) that starts a separate VS Code
  instance which doesn't hand your credentials to containers,
- a **smoke test** (`tests/smoke.sh`) that checks all of this on your machine.

---

## Contents

1. [What it protects against](#what-it-protects-against)
2. [How it works](#how-it-works)
3. [One-time machine setup](#one-time-machine-setup) ([Linux](#linux) · [macOS](#macos))
4. [Adding a project](#adding-a-project)
5. [First time inside a sandbox](#first-time-inside-a-sandbox)
6. [Daily workflow and the rules](#daily-workflow-and-the-rules)
7. [Customizing a project](#customizing-a-project)
8. [Updating the template / using it on another machine](#updating-the-template--using-it-on-another-machine)
9. [Command reference](#command-reference)
10. [Troubleshooting](#troubleshooting)
11. [Known limitations](#known-limitations)
12. [Uninstalling](#uninstalling)
13. [Repo layout](#repo-layout)

---

## What it protects against

The design assumes the agent may run *any* command, including malicious ones. It must not be able to:

| Threat | How it's stopped |
|---|---|
| Read/write files outside the project | Only `~/Documents/Development/<project>` is bind-mounted, at `/workspace`. `sandbox new` refuses anything outside the projects dir, hidden folders, the configs dir and this repo. Claude's state, `gh` and caches live in named volumes, not host directories. |
| Use your SSH keys or display | Separate VS Code instance (`code-sandbox`) started **without** `SSH_AUTH_SOCK`/`DISPLAY`: natively on Wayland on Linux; on macOS they're set to empty values, because the app otherwise gets launchd's ssh-agent. Git config copy, the git credential helper and Wayland socket forwarding are off (git config copy and the credential helper in the container's settings too). No GnuPG in the image (VS Code only forwards gpg-agent when `gpgconf` exists in the container). |
| Get your git or registry passwords | The Dev Containers extension puts a socket in every container that lets *any* process there ask the host to run `git credential fill` and Docker credential helpers. No setting turns it off. `code-sandbox` therefore starts VS Code with a git environment that has no credential helpers and no password prompts, and with stub Docker credential helpers, so those requests come back empty. `sandbox-verify` and the guard test this by actually asking. |
| Become root / escape | Rootless Podman, `--cap-drop=ALL`, `no-new-privileges`, seccomp, no sudo, no setuid binaries, SELinux labels on Linux. Process, memory and CPU limits. |
| Reach the LAN or host services | The firewall runs in a **separate sidecar container** that owns the network namespace. The dev container joins it with zero capabilities, so it can't change the rules. Private, link-local and host addresses are blocked. Egress is allowlist-only. IPv6 is off. If the sidecar isn't running there is no network at all. |
| Plant code that you then run on the host | Container config lives **outside** the project (the agent can't edit `devcontainer.json`, whose `initializeCommand` runs on the host). You never run git, yarn or the app on the host for sandboxed projects, and the sandbox VS Code instance doesn't offer to install extensions the project recommends (see [the rules](#daily-workflow-and-the-rules)). |
| Start Claude in a leaky environment | Safety net: Claude starts only through `sandbox-guard`, which **refuses to launch** if it finds a forwarded agent, a display socket, an engine socket, a VS Code credential relay that returns host credentials, capabilities, or open egress. It catches a misconfigured launch, e.g. a window opened from your normal VS Code. It is not the boundary itself: code the agent writes and *you* later run in a terminal doesn't pass through it. |

What it does **not** protect: anything inside the project folder (use git as
your undo), the Claude login token and the GitHub token you give the
container, data sent out through allowlisted hosts or DNS, and Docker registry
passwords stored *inline* in `~/.docker/config.json` (`sandbox doctor` warns about those).
See [Known limitations](#known-limitations).

## How it works

```
Host ─────────────────────────────────────────────────────────────────────────────
  code-sandbox (separate VS Code instance; no SSH_AUTH_SOCK/DISPLAY, no git
  │             credential helpers or askpass, stub Docker credential helpers,
  │             hardened settings, its own extensions dir)
  │
  │  opens  ~/Documents/Development/devcontainers/<name>/   ← config, NOT visible to the agent
  │           ├─ sandbox.env, allowlist.txt, Containerfile.extra   (you edit these)
  │           └─ .devcontainer/{devcontainer.json,Containerfile} (generated)
  │
  │  initializeCommand → sandbox net-up <name>  (host, trusted)
  ▼
  rootless Podman ───────────────────────────────────────────────────────────────
   ┌ sandbox-<name>-net (sidecar) ──────────┐   ┌ dev container ───────────────────┐
   │ root + NET_ADMIN only                  │   │ user dev, no capabilities,       │
   │ nftables: allowlist only; LAN, host,   │◄──┤ no-new-privileges, joins the     │
   │ IPv6 blocked                           │net│ sidecar's network namespace      │
   │ reads the config dir (read-only)       │ns │ /workspace ← your project (rw)   │
   └────────────────────────────────────────┘   │ ~/.claude, ~/.config, ~/.cache   │
                                                │   ← named volumes                │
                                                │ VS Code server + Claude extension│
                                                │   → sandbox-guard → claude       │
                                                └──────────────────────────────────┘
```

* **Base image** (`image/Containerfile`): built once per machine. It contains
  the security scripts too, so rebuilding it updates every project.
* **Per-project image**: `FROM` the base, plus your optional `Containerfile.extra`.
* **The firewall sidecar** first blocks everything except DNS, then resolves
  the allowlist to IPv4 addresses and installs the nftables rules. Before it
  reports ready it checks that `1.1.1.1` and `example.com` are blocked. If it
  isn't running, the dev container has no network at all, so it fails closed.
  `sandbox net-up` replaces a sidecar that was created from an older base image
  or an older version of this repo.

---

## One-time machine setup

Start with the steps for your OS, then do [Common steps](#common-steps-all-machines).

### Linux

Developed on Fedora 44 with rootless Podman 5.8 and SELinux enforcing. On that
setup `tests/smoke.sh` passes (CLI, image, firewall, dev container isolation,
failure cases). The VS Code GUI attach flow itself is not covered by the test.

1. **Install Podman and VS Code.** On Fedora, Podman is preinstalled. You need a
   **Wayland session** (the default on Fedora/GNOME/KDE). On X11, VS Code can't
   run without `DISPLAY` and Dev Containers would forward your X server into the
   container, so `code-sandbox` refuses to start.
2. **Close the host-root hole.** If you're in the `docker` group, any process
   you run (including Claude on the host) can become root via the Docker
   socket. Remove yourself and log out and back in:
   ```bash
   sudo gpasswd -d "$USER" docker
   # optional, if you don't need Docker at all:
   sudo systemctl disable --now docker.service docker.socket
   ```
3. Check that rootless Podman works: `podman info --format '{{.Host.Security.Rootless}}'` should print `true`.

### macOS

> Tested on an Apple silicon Mac with Podman (Docker Desktop is untested). The
> scripts are written for macOS's bash 3.2. Run `tests/smoke.sh` (see below) and
> `sandbox-verify`, and read their output carefully the first time.

On macOS, containers run in a Linux VM. That VM is an extra boundary, but by
default it can see **all of your home directory**. Restrict that.

**Option A: Podman (recommended)**
```bash
brew install podman
# Share ONLY the projects dir with the VM (the default shares all of $HOME):
podman machine init --cpus 6 --memory 12288 \
  --volume "$HOME/Documents/Development:$HOME/Documents/Development"
podman machine start
```
If you already have a machine, check `podman machine inspect` for its mounts,
and recreate it if it shares `/Users`.

**Option B: Docker Desktop.** Under *Settings → Resources → File sharing*,
remove `/Users` and add only `~/Documents/Development`. Then set
`SANDBOX_RUNTIME=docker` in the machine config (see below). Docker Desktop
keeps registry logins in the Keychain; `code-sandbox` stubs out its credential
helpers, so image pulls started from the sandbox VS Code instance are
anonymous. Podman avoids that question entirely.

Install VS Code into `/Applications`. If it's elsewhere, set `CODE_BIN` in the machine config.

### Common steps (all machines)

```bash
# 1. Get the template
git clone <your remote>/claude-sandbox.git ~/Documents/Development/claude-sandbox
cd ~/Documents/Development/claude-sandbox

# 2. Install it (symlinks into ~/.local/bin, sandbox VS Code settings,
#    the Dev Containers extension in the sandbox instance, base image build ~5 min)
bin/sandbox setup

# 3. Check
sandbox doctor
tests/smoke.sh        # ~2 min; uses a throwaway dir and cleans up after itself
                      # macOS: SMOKE_DIR=~/Documents/Development/.smoke tests/smoke.sh
```

`sandbox setup` does the following:

| Step | Result |
|---|---|
| Symlinks `sandbox`, `code-sandbox` | in `~/.local/bin` (make sure it's on your `PATH`) |
| Machine config | `~/.config/claude-sandbox/config.env`: projects dir, configs dir, runtime, defaults |
| Sandbox VS Code settings | `~/.config/Code-sandbox/User/settings.json` (from `templates/vscode-settings.json`). If the file already exists and differs, it writes `settings.json.claude-sandbox-new` for you to merge |
| Dev Containers extension | installed into `~/.vscode-sandbox/extensions` (the sandbox instance only) |
| Base image | `localhost/claude-sandbox-base:latest` (Podman) or `claude-sandbox-base:latest` (Docker) |

**Use `code-sandbox` only for sandboxed projects.** Don't sign in to Settings
Sync or GitHub in that instance. Being a clean, credential-free instance is what
makes it safe. Your normal `code` stays as it is.

**Docker registry credentials.** The Dev Containers extension answers
registry-credential requests from containers by reading `~/.docker/config.json`
on the host. `code-sandbox` stubs out the usual credential helpers, but
passwords stored *inline* in that file (`"auth": "…"`) are read directly.
`sandbox doctor` warns if it finds any. Log out of those registries
(`docker logout <registry>`), or keep them on a machine you don't run sandboxes on.

Optional: create a desktop launcher for `code-sandbox` (Linux:
`~/.local/share/applications/code-sandbox.desktop` with
`Exec=/home/<you>/.local/bin/code-sandbox %F`). Always start it through the
script. Starting it some other way brings back `SSH_AUTH_SOCK` and your git
credential helpers.

---

## Adding a project

Source code lives in `~/Documents/Development/<project>`. Configs are generated into
`~/Documents/Development/devcontainers/<name>/`.

```bash
sandbox new companion \
  --path ~/Documents/Development/Companion \
  --extensions "dbaeumer.vscode-eslint esbenp.prettier-vscode vitest.explorer"

sandbox open companion
```

* `--path` defaults to `~/Documents/Development/<name>`.
* Also accepted: `--cpus 4`, `--memory 8g`.
* The project folder is mounted as `/workspace`. A folder holding several repos
  (like `Companion/` with three modules) is fine. They all share one sandbox.

`sandbox new` (and `sandbox regen`) resolve symlinks and `..`, and then
**refuse** any path that isn't a folder *inside* the projects dir, the projects
dir itself, hidden folders (`.something`), the configs dir, this repo, or any
folder that contains them. The projects dir itself must not be `/`, your home
or a system directory.

On Linux with SELinux, the first start relabels the project folder
(`container_file_t`, the `:z` mount option) so containers may use it. That
label stays on the folder; host tools keep working.

`sandbox open <name>` launches `code-sandbox` straight into the container. It's
the same as opening the config folder in `code-sandbox` and choosing *Dev
Containers: Reopen in Container*. The first open builds the project image and
starts the firewall sidecar.

## First time inside a sandbox

Do these in the VS Code window that's connected to the container (the status
bar shows `Dev Container: sandbox-<name>`).

1. **Check the isolation.** Open a terminal (it runs in the container) and run:
   ```bash
   sandbox-verify
   ```
   Every line should be PASS (WARN lines explain themselves). Running it from a
   VS Code terminal matters, because that's where editor forwarding and the
   credential relay show up. `sandbox verify <name>` from the host checks the
   container itself and knows which LAN addresses you allowlisted.

2. **Log in to Claude.** Open the Claude panel and sign in, or run `claude` in the
   terminal and follow the login prompt. The login is stored in the
   `sandbox-<name>-claude` volume, separate from your host `~/.claude`, and
   survives rebuilds. To run without permission prompts, choose *Bypass
   permissions* in the panel's mode picker, or run `claude --dangerously-skip-permissions`.

3. **Give git a narrowly scoped GitHub token** (only if the agent should push).
   * On GitHub, go to *Settings → Developer settings → Fine-grained tokens → Generate*:
     * *Repository access*: **Only select repositories**, just this project's repos
     * *Permissions*: **Contents: Read and write**. Add *Pull requests: Read and
       write* only if you want `gh pr create`.
     * Short expiry (e.g. 30–90 days)
   * In the container:
     ```bash
     gh auth login            # GitHub.com → HTTPS → "Paste an authentication token"
     gh auth setup-git
     # if your remotes use SSH URLs (there are no SSH keys in here):
     git config --global url."https://github.com/".insteadOf git@github.com:
     ```
     The token and this git config live in the `sandbox-<name>-config` volume.
   * On GitHub, protect the default branch: *Repo → Settings → Rules → Rulesets →
     New branch ruleset*, target the default branch, and enable **Restrict
     deletions** and **Block force pushes**. Add *Require a pull request* if you
     want to review everything before it lands on `main`.

4. **Install dependencies inside the container**, e.g. `yarn install`. On macOS,
   first delete any `node_modules` built on the host, since native modules
   differ between macOS and Linux. For Python, use a virtual environment
   (`uv venv` / `python3 -m venv .venv`) or `uv`/`pipx`; Debian blocks
   `pip install` into the system Python.

## Daily workflow and the rules

```bash
sandbox open <name>          # or reopen the recent "[SANDBOX]" window in code-sandbox
```
Work as usual: editor, terminal, tests, debugger and Claude all run in the
container. Review diffs in the Source Control view, then commit and push from
there.

**The rules.** These close the "agent plants code, the host runs it" path and
the VS Code side doors:

1. **Never open a sandboxed project on the host.** That means no normal
   `code` window, no GitKraken, no host terminal git or yarn in that folder. Git hooks,
   `core.fsmonitor`, `.husky/*`, `package.json` scripts, `node_modules/.bin`
   and `.vscode/tasks.json` are all writable by the agent and would run with
   your full host privileges. If you must look from the host, use read-only
   tools (`less`, `diff`, a browser on GitHub).
2. **Never run the app or service you're building on the host.** For example,
   don't point a host-installed Bitfocus Companion at a module folder the agent
   writes to. Run such services in their own container instead (see
   [Running other services](#running-other-services-eg-companion)).
3. **Don't mount more than one project's folder**, and never the parent `Development` folder.
4. **Only use `code-sandbox` for these projects**, and don't sign in to GitHub or Settings Sync in it.
5. **Only open sandboxes with `sandbox open`** (or by reopening them). Don't use
   *Dev Containers: Clone Repository in Container Volume*, *Attach to Running
   Container* or *Open Folder in Container* on other folders in the sandbox
   instance: those use VS Code's own defaults, not this config (the clone
   command, for example, starts a helper container with the engine socket mounted).
6. **Decline prompts you didn't expect**: installing extensions, opening a URL
   or a local file, trusting a folder, "configuration changed, rebuild?" for a
   sandbox you didn't edit. The agent can write files in `/workspace` that make
   VS Code ask; it can't edit the config folder, so such a prompt came from
   somewhere else. Install extra extensions through `sandbox.env`, not from a prompt.

---

## Customizing a project

All per-project files live in `~/Documents/Development/devcontainers/<name>/`.
The agent can't see this folder.

| File | What | Apply with |
|---|---|---|
| `sandbox.env` | project path, CPUs, memory, PID limit, extra VS Code extensions, git author name and email, additional networks | `sandbox regen <name>`, then *Rebuild Container* |
| `allowlist.txt` | extra outbound hosts, IPs and **LAN devices** (private IPs must be listed explicitly) | `sandbox firewall <name> refresh` (no restart needed) |
| `Containerfile.extra` | extra packages for this project (runs as root at build time) | `sandbox regen <name>`, then *Rebuild Container* |
| `.devcontainer/*` | **generated**, don't edit | n/a |

Example: a Companion module that talks to a device at `192.168.1.50`:
```bash
echo 192.168.1.50 >> ~/Documents/Development/devcontainers/companion/allowlist.txt
sandbox firewall companion refresh
```
`refresh` re-resolves every name and replaces the rules atomically. It skips
invalid lines and prints a warning for each. If the new
rules fail the self-test, it blocks all egress except DNS until you fix the
list and refresh again.

The base allowlist (`image/allowlist.txt`) covers Claude, GitHub, npm/yarn,
PyPI, Go, crates.io and VS Code. Changing it needs `sandbox build-base`; then
close the project's window, run `sandbox down <name>`, and open it again. The
sidecar is replaced automatically.

### Connecting to other containers on additional networks

If you're running other containers on custom networks (using `podman network create`), 
you can connect your sandbox to those networks so the dev container can communicate with them.

Edit `~/Documents/Development/devcontainers/<name>/sandbox.env` and set:
```
SANDBOX_ADDITIONAL_NETWORKS='network1 network2 ...'
```

The networks will be created if they don't exist, and the sandbox's firewall sidecar will
be connected to them. The dev container will then be able to reach other containers on
those networks.

Example: connecting to a Companion container on a custom network:
```bash
# Create the network (if not already created)
podman network create companion-net

# Start a Companion service container on that network
podman run -d --name companion-service --network companion-net \
  --cap-drop=ALL --security-opt=no-new-privileges \
  -v ~/Documents/Development/Companion/companion-module-navori:/opt/modules/navori:ro,z \
  <companion-image>:<pinned-version>

# Update the sandbox config
echo "SANDBOX_ADDITIONAL_NETWORKS='companion-net'" >> ~/Documents/Development/devcontainers/myproject/sandbox.env

# Apply the changes
sandbox regen myproject
```

Inside the sandbox, you can then reach the Companion service at `companion-service:8000`.

### Running other services (e.g. Companion)


Run them as separate containers, not on the host. Treat such a container as
running agent-written code: the module folder is mounted read-only, nothing
else from the host is shared, it has no capabilities, and its port is published
to localhost only. It does have normal network access (it needs it to reach
your devices), so it isn't sandboxed like the dev container. Check the image
name, tag, module path and port against Companion's documentation; the values
below are placeholders.
```bash
podman run -d --name companion-dev \
  --cap-drop=ALL --security-opt=no-new-privileges \
  -p 127.0.0.1:8000:8000 \
  -v ~/Documents/Development/Companion/companion-module-navori:/opt/modules/navori:ro,z \
  <companion-image>:<pinned-version>
```
If it fails to start with `--cap-drop=ALL`, add back only the capability its
error names. Then open `http://localhost:8000` in your host browser. The
sandbox itself can't reach it, which is by design.

## Updating the template / using it on another machine

The **repo** is shared across machines. The **generated configs**
(`devcontainers/`) are per machine: they hold absolute paths and the
runtime-specific flags, so don't sync them.

```bash
# Update the template (any machine)
cd ~/Documents/Development/claude-sandbox && git pull
sandbox build-base --pull        # refresh the base image (new Claude Code, security fixes)
sandbox regen --all              # re-render every project config
tests/smoke.sh                   # optional: check the new version on this machine
# Then for each project: close its window, `sandbox down <name>`, `sandbox open <name>`
# (the firewall sidecar is replaced automatically), and run
# "Dev Containers: Rebuild Container" so the project image uses the new base.

# New machine
git clone … ~/Documents/Development/claude-sandbox
~/Documents/Development/claude-sandbox/bin/sandbox setup
sandbox new <name> [--path …]    # once per project
```
If `sandbox setup` reports that your sandbox VS Code settings differ from the
template, merge `settings.json.claude-sandbox-new` into them.

Logins are per machine and per project, since volumes aren't synced. On each
new machine, log in to Claude and `gh` again inside each sandbox.

## Command reference

```
sandbox setup [--no-build]               install launchers, settings, extension, base image
sandbox doctor                           check this machine (exit status 1 if something needs attention)
sandbox build-base [--pull] [--no-cache] [--build-arg NAME=VALUE]...
                                         (re)build the base image, e.g. --build-arg INSTALL_RUST=0
sandbox new <name> [--path DIR] [--cpus N] [--memory 8g] [--extensions '…']
sandbox open <name>                      open in the sandbox VS Code instance, inside the container
sandbox verify <name>                    run sandbox-verify in the running container
sandbox regen <name>|--all               re-render generated configs
sandbox firewall <name> refresh|status|logs
sandbox list
sandbox down <name>                      stop the dev container and sidecar
sandbox rm <name> [--volumes]            remove containers (and the login/token/cache volumes)
sandbox net-up <name>                    (internal) start the sidecar; run by initializeCommand
tests/smoke.sh [--keep]                  end-to-end check of this machine's setup
```
Inside the container: `sandbox-verify`, `sandbox-guard` (checks only),
`sandbox-credential-probe` (asks VS Code's credential relay), `claude` (always
goes through the guard).

Build arguments for the base image: `INSTALL_GO=0`, `INSTALL_RUST=0`,
`CLAUDE_CODE_VERSION=<version>`, `NODE_IMAGE=…`, `UV_IMAGE=…`. Debian's Rust is
1.85; if a crate needs a newer one, install it with rustup in that project's
`Containerfile.extra`.

## Troubleshooting

**`code-sandbox: no Wayland session`**
You're in an X11 session. Log out and pick a Wayland session at the login screen.

**The Claude panel or `claude` says "refusing to start, because this container is not isolated"**
Read the listed reasons.
* *SSH_AUTH_SOCK / vscode-ssh-auth*, *the host returned a git credential*,
  *the host ran a password prompt*: the window was opened from a VS Code that
  wasn't started by `code-sandbox`. Close all `code-sandbox` windows and start
  again with `sandbox open <name>` or `code-sandbox`.
* *Docker registry credentials*: your host `~/.docker/config.json` has inline
  credentials or a helper `code-sandbox` doesn't stub. Run `sandbox doctor`.
* *DISPLAY / X11 / Wayland socket*: you're in an X11 session, or the window
  wasn't started by `code-sandbox`.
* *gpgconf is installed*: your `Containerfile.extra` installed GnuPG
  (sometimes as a dependency). Remove it.
* *1.1.1.1 / example.com is reachable*: the container isn't on the sidecar's
  network. Run `sandbox firewall <name> logs`, then *Rebuild Container*.

**Opening fails with "firewall sidecar … failed to start"**
Run `sandbox firewall <name> logs`. The sidecar refuses to report ready if its
self-test finds open egress, or if an allowlist entry covers `1.1.1.1` (it's
reserved as the probe). Fix the cause, then open again.

**`sandbox net-up` warns that the firewall sidecar is outdated**
The base image or this repo changed since the sidecar was created. Close the
window, run `sandbox down <name>`, and open it again.

**A download fails (new package registry, CDN, API)**
Add the host to `allowlist.txt` and run `sandbox firewall <name> refresh`. If
something that worked before stops working, its CDN IPs probably rotated, and
`refresh` re-resolves them.

**VS Code can't install its server or extensions in the container**
The VS Code hosts are in the base allowlist, and extensions are downloaded on
the host (`remote.downloadExtensionsLocally`). Check `sandbox firewall <name> logs`
for "did not resolve" warnings.

**Terminal lost network after the sidecar restarted**
`sandbox net-up` restarts the dev container to join the new namespace. Run
*Developer: Reload Window*.

**`sandbox new` says the path is outside the projects dir**
Move or clone the project into `~/Documents/Development/`, or change
`SANDBOX_PROJECTS_DIR` in `~/.config/claude-sandbox/config.env`.

**Permission denied writing `/workspace`**
On Podman, the project is mapped so your host user is `dev` (uid 1000) in the
container. If you created the project folder as another user, `chown` it to
yourself on the host. On macOS, check that the VM or Docker Desktop shares the
projects dir.

## Known limitations

* **The allowlist is IP-based, so it is broader than the names suggest.**
  Domains are resolved to IPv4 addresses when the firewall starts or refreshes,
  and everything on those addresses is reachable. Several base entries sit on
  big shared CDNs: npm is served by Cloudflare, PyPI by Fastly, and the VS Code
  hosts by Microsoft's CDN, so allowing them also allows other sites hosted on
  the same edge addresses. DNS queries to your resolver are allowed, so DNS
  tunnelling is possible too. Treat the firewall as "no LAN, no host, no
  arbitrary IPs", not as a guarantee against exfiltration. Don't put secrets in
  sandboxed projects. (Filtering by name would need an HTTPS proxy that checks
  SNI; that's possible future work.)
* **VS Code is a bridge.** The VS Code server in the container talks to the
  host UI over a large, complex channel. This setup closes the credential paths
  that channel is known to offer (SSH agent, X11/Wayland, GPG, git and Docker
  credential relay, GitHub sign-in, extension recommendations), and
  `sandbox-verify` tests them. A new VS Code or Dev Containers feature could
  add another. Keep both updated and re-run `sandbox-verify` and
  `tests/smoke.sh` after updates.
* **The guard only guards Claude's own start.** A script the agent writes and
  you run in a VS Code terminal later isn't checked by it. The protection
  against that is the container, the firewall and `code-sandbox` itself.
* **Kernel and container-runtime bugs** can allow escapes. Rootless Podman and
  SELinux (Linux), or the VM (macOS), reduce what such an escape gets you.
* **Tokens you give the container are the agent's tokens.** Keep the GitHub PAT
  fine-grained, short-lived and backed by branch protection.
* **`--dangerously-skip-permissions` is still in effect.** Inside the project
  the agent can delete or rewrite anything. Commit often.
* **Only the VS Code workflow is covered by the tests up to the container.**
  `tests/smoke.sh` starts the containers with the generated configuration the
  way VS Code does, but doesn't drive the VS Code GUI.

## Uninstalling

```bash
sandbox list                                   # for each project:
sandbox rm <name> --volumes                    #   containers + login/token/cache volumes
rm -rf ~/Documents/Development/devcontainers   # generated configs
podman rmi localhost/claude-sandbox-base:latest   # and any localhost/vsc-* project images
rm ~/.local/bin/sandbox ~/.local/bin/code-sandbox
rm -rf ~/.config/claude-sandbox ~/.config/Code-sandbox ~/.vscode-sandbox
```
Project folders stay as they are. On SELinux hosts they keep the
`container_file_t` label, which is harmless; `restorecon -R <folder>` resets it.

## Repo layout

```
bin/
  sandbox                   host CLI (bash 3.2 compatible)
  code-sandbox              hardened, separate VS Code instance
image/
  Containerfile             polyglot base image (also used by the firewall sidecar)
  allowlist.txt             base egress allowlist
  sandbox-firewall          nftables setup, runs in the sidecar
  sandbox-guard             fail-closed launcher for Claude (CLI shim + VS Code processWrapper)
  sandbox-verify            isolation checks, run inside the container
  sandbox-credential-probe  asks VS Code's credential relay for host credentials
templates/
  vscode-settings.json      user settings for the code-sandbox instance
  config.env                machine config (~/.config/claude-sandbox/config.env)
  allowlist.txt             starter per-project allowlist
  Containerfile.extra       starter per-project image additions
tests/
  smoke.sh                  end-to-end check of a machine's setup
```
