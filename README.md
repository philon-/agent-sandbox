# claude-sandbox

Run Claude Code (with `--dangerously-skip-permissions` if you like) inside a
VS Code dev container that **can't reach your host**. It has no access to your
home directory, SSH keys, git credentials, container engine, display, LAN or
host services. Only the one project folder you choose is shared.

This repo is a reusable template. It holds:

- a polyglot **base image** (Node 22, Python 3, Go, Rust, build tools, Claude Code CLI),
- a **host CLI** (`sandbox`) that generates a locked-down dev container config
  for each project and runs the firewall,
- a **hardened VS Code launcher** (`code-sandbox`) that starts a separate VS Code
  instance which doesn't forward your credentials into containers.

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
12. [Repo layout](#repo-layout)

---

## What it protects against

The design assumes the agent may run *any* command, including malicious ones. It must not be able to:

| Threat | How it's stopped |
|---|---|
| Read/write files outside the project | Only `~/Documents/Development/<project>` is bind-mounted, at `/workspace`. Claude's state, `gh` and caches live in named volumes, not host directories. |
| Use your credentials | Separate VS Code instance started **without** `SSH_AUTH_SOCK`/`DISPLAY`. Git config, credential helper, Docker credential and Wayland forwarding are off. No GnuPG in the image (VS Code only forwards gpg-agent when `gpgconf` exists in the container). |
| Become root / escape | Rootless Podman, `--cap-drop=ALL`, `no-new-privileges`, seccomp, no sudo, no setuid binaries, SELinux labels on Linux. Process, memory and CPU limits. |
| Reach the LAN or host services | The firewall runs in a **separate sidecar container** that owns the network namespace. The dev container joins it with zero capabilities, so it can't change the rules. Private, link-local and host addresses are blocked. Egress is allowlist-only. IPv6 is off. |
| Plant code that you then run on the host | Container config lives **outside** the project (the agent can't edit `devcontainer.json`, whose `initializeCommand` runs on the host). You never run git, yarn or the app on the host for sandboxed projects (see [the rules](#daily-workflow-and-the-rules)). |
| Start in a leaky environment | Claude starts only through `sandbox-guard`, which **refuses to launch** if it finds a forwarded agent, a display socket, an engine socket, a VS Code credential helper, capabilities, or open egress. |

What it does **not** protect: anything inside the project folder (use git as
your undo), the Claude login token and the GitHub token you give the
container, and data sent out through allowlisted hosts or DNS. See [Known limitations](#known-limitations).

## How it works

```
Host ─────────────────────────────────────────────────────────────────────────────
  code-sandbox (separate VS Code instance; started without SSH_AUTH_SOCK/DISPLAY,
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
   │ root + NET_ADMIN only                  │   │ user node, no capabilities,      │
   │ nftables: allowlist only; LAN, host,   │◄──┤ no-new-privileges, joins the     │
   │ IPv6 blocked                           │net│ sidecar's network namespace      │
   │ mounts allowlist.txt read-only         │ns │ /workspace ← your project (rw)   │
   └────────────────────────────────────────┘   │ ~/.claude, ~/.config, ~/.cache   │
                                                │   ← named volumes                │
                                                │ VS Code server + Claude extension│
                                                │   → sandbox-guard → claude       │
                                                └──────────────────────────────────┘
```

* **Base image** (`image/Containerfile`): built once per machine. It contains
  the security scripts too, so rebuilding it updates every project.
* **Per-project image**: `FROM` the base, plus your optional `Containerfile.extra`.
* **The firewall sidecar** resolves the allowlist to IPv4 addresses and installs
  nftables rules. If it isn't running, the dev container has no network at all,
  so it fails closed.

---

## One-time machine setup

Start with the steps for your OS, then do [Common steps](#common-steps-all-machines).

### Linux

Tested on Fedora 44 with rootless Podman 5.8 and SELinux enforcing.

1. **Install Podman and VS Code.** On Fedora, Podman is preinstalled. You need a
   **Wayland session** (the default on Fedora/GNOME/KDE). On X11, VS Code can't
   run without `DISPLAY`, Dev Containers would forward it, and the guard will
   refuse to start Claude.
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

> I haven't tested the macOS path. The scripts are written for macOS's bash 3.2
> and the platform differences are handled, but run `sandbox verify` and read
> its output carefully the first time.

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
`SANDBOX_RUNTIME=docker` in the machine config (see below).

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

Optional: create a desktop launcher for `code-sandbox` (Linux:
`~/.local/share/applications/code-sandbox.desktop` with
`Exec=/home/<you>/.local/bin/code-sandbox %F`). Always start it through the
script. Starting it some other way reintroduces `SSH_AUTH_SOCK`.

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

`sandbox new` **refuses** paths that would expose the sandbox machinery or too
much of your disk: `/`, your home, the whole projects dir, the configs dir, this
repo, or any folder that contains them.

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
   Every line should be PASS. Running it from a VS Code terminal matters,
   because that's where editor forwarding would show up. `sandbox verify <name>`
   from the host checks the container itself.

2. **Log in to Claude.** Open the Claude panel and sign in, or run `claude` in the
   terminal. The login is stored in the `sandbox-<name>-claude` volume, separate
   from your host `~/.claude`, and survives rebuilds. To run without permission
   prompts, choose *Bypass permissions* in the panel's mode picker, or run
   `claude --dangerously-skip-permissions`.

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
   differ between macOS and Linux.

## Daily workflow and the rules

```bash
sandbox open <name>          # or reopen the recent "[SANDBOX]" window in code-sandbox
```
Work as usual: editor, terminal, tests, debugger and Claude all run in the
container. Review diffs in the Source Control view, then commit and push from
there.

**The rules.** These close the "agent plants code, the host runs it" path:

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
5. If VS Code ever says *"configuration changed, rebuild?"* for a sandbox you
   didn't edit, stop and look. The agent can't edit the config folder, so the
   change came from somewhere else.

---

## Customizing a project

All per-project files live in `~/Documents/Development/devcontainers/<name>/`.
The agent can't see this folder.

| File | What | Apply with |
|---|---|---|
| `sandbox.env` | project path, CPUs, memory, PID limit, extra VS Code extensions, git author name and email | `sandbox regen <name>`, then *Rebuild Container* |
| `allowlist.txt` | extra outbound hosts, IPs and **LAN devices** (private IPs must be listed explicitly) | `sandbox firewall <name> refresh` (no restart needed) |
| `Containerfile.extra` | extra packages for this project (runs as root at build time) | `sandbox regen <name>`, then *Rebuild Container* |
| `.devcontainer/*` | **generated**, don't edit | n/a |

Example: a Companion module that talks to a device at `192.168.1.50`:
```bash
echo 192.168.1.50 >> ~/Documents/Development/devcontainers/companion/allowlist.txt
sandbox firewall companion refresh
```

The base allowlist (`image/allowlist.txt`) covers Claude, GitHub, npm/yarn,
PyPI, Go, crates.io and VS Code. Changing it needs `sandbox build-base` and
then restarting the sidecars (`sandbox down <name>`, then open again).

### Running other services (e.g. Companion)

Run them as separate containers, not on the host. For example, Bitfocus
Companion with your module folder mounted read-only (check the image name and
paths against Companion's docs):
```bash
podman run -d --name companion-dev -p 127.0.0.1:8000:8000 \
  -v ~/Documents/Development/Companion/companion-module-navori:/opt/modules/navori:ro,z \
  ghcr.io/bitfocus/companion/companion:<pinned-version>
```
Then open `http://localhost:8000` in your host browser. The sandbox itself
can't reach it, which is by design. Test from the browser.

## Updating the template / using it on another machine

The **repo** is shared across machines. The **generated configs**
(`devcontainers/`) are per machine: they hold absolute paths and the
runtime-specific flags, so don't sync them.

```bash
# Update the template (any machine)
cd ~/Documents/Development/claude-sandbox && git pull
sandbox build-base --pull        # refresh the base image (new Claude Code, security fixes)
sandbox regen --all              # re-render every project config
# then in each open sandbox window: "Dev Containers: Rebuild Container"

# New machine
git clone … ~/Documents/Development/claude-sandbox
~/Documents/Development/claude-sandbox/bin/sandbox setup
sandbox new <name> [--path …]    # once per project
```
Logins are per machine and per project, since volumes aren't synced. On each
new machine, log in to Claude and `gh` again inside each sandbox.

## Command reference

```
sandbox setup [--no-build]               install launchers, settings, extension, base image
sandbox doctor                           check this machine
sandbox build-base [--no-cache|--pull]   (re)build the base image
sandbox new <name> [--path DIR] [--cpus N] [--memory 8g] [--extensions '…']
sandbox open <name>                      open in the sandbox VS Code instance, inside the container
sandbox verify <name>                    run sandbox-verify in the running container
sandbox regen <name>|--all               re-render generated configs
sandbox firewall <name> refresh|status|logs
sandbox list
sandbox down <name>                      stop the dev container and sidecar
sandbox rm <name> [--volumes]            remove containers (and the login/token/cache volumes)
sandbox net-up <name>                    (internal) start the sidecar; run by initializeCommand
```
Inside the container: `sandbox-verify`, `sandbox-guard` (checks only), `claude`
(always goes through the guard).

## Troubleshooting

**The Claude panel or `claude` says "refusing to start, because this container is not isolated"**
Read the listed reasons.
* *SSH_AUTH_SOCK / vscode-ssh-auth*: the window was opened from a VS Code
  started some other way. Close all `code-sandbox` windows and start again with
  `sandbox open <name>` or `code-sandbox`.
* *DISPLAY / X11*: you're in an X11 session. Log in with Wayland.
* *gpgconf is installed*: your `Containerfile.extra` installed GnuPG
  (sometimes as a dependency). Remove it.
* *example.com is reachable*: the container isn't on the sidecar's network.
  Run `sandbox firewall <name> logs`, then *Rebuild Container*.

**Opening fails with "firewall sidecar … failed to start"**
Run `sandbox firewall <name> logs`. The sidecar refuses to report ready if its
self-test finds open egress. Fix the cause, then open again.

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

**Permission denied writing `/workspace`**
On Podman, the project is mapped so your host user is `node` (uid 1000) in the
container. If you created the project folder as another user, `chown` it to
yourself on the host. On macOS, check that the VM or Docker Desktop shares the
projects dir.

## Known limitations

* **The allowlist is IP-based.** Domains are resolved when the firewall starts
  or refreshes. Allowing a CDN-hosted name also allows other sites on the same
  CDN addresses. DNS queries to your resolver are allowed, so DNS tunnelling
  is possible. Treat the firewall as "no LAN, no host, no arbitrary internet",
  not as a guarantee against exfiltration. Don't put secrets in sandboxed projects.
* **VS Code is a bridge.** The VS Code server in the container talks to the
  host UI. The settings here turn off the credential paths it offers
  (git/SSH/GPG/Docker/GitHub/display), and the guard checks for them. But it's a
  large, complex channel, and a VS Code bug could expose more. Keep VS Code and
  the Dev Containers extension updated.
* **Kernel and container-runtime bugs** can allow escapes. Rootless Podman and
  SELinux (Linux), or the VM (macOS), reduce what such an escape gets you.
* **Tokens you give the container are the agent's tokens.** Keep the GitHub PAT
  fine-grained, short-lived and backed by branch protection.
* **`--dangerously-skip-permissions` is still in effect.** Inside the project
  the agent can delete or rewrite anything. Commit often.

## Repo layout

```
bin/
  sandbox              host CLI (bash 3.2 compatible)
  code-sandbox         hardened, separate VS Code instance
image/
  Containerfile        polyglot base image (also used by the firewall sidecar)
  allowlist.txt        base egress allowlist
  sandbox-firewall     nftables setup, runs in the sidecar
  sandbox-guard        fail-closed launcher for Claude (CLI shim + VS Code processWrapper)
  sandbox-verify       isolation checks, run inside the container
templates/
  vscode-settings.json user settings for the code-sandbox instance
  config.env           machine config (~/.config/claude-sandbox/config.env)
  allowlist.txt        starter per-project allowlist
  Containerfile.extra  starter per-project image additions
```
