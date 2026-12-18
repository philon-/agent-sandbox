# agent-sandbox

Run an AI coding agent (Claude Code, Mistral Vibe, …) in a VS Code dev container
that **can't reach your host**: no home directory, SSH keys, git or registry
credentials, container engine, display, LAN or host services. Only the one
project folder you choose is shared, at `/workspace`. Egress is allowlist-only,
enforced by a firewall sidecar that owns the network namespace.

The repo is a reusable template: a polyglot base image, **agent profiles**
(`agents/` — one directory per agent: CLI install, allowlist, VS Code extension,
state volume; see `agents/README.md` for the contract), the `sandbox` host CLI,
a hardened VS Code launcher (`code-sandbox`), and a smoke test (`tests/smoke.sh`).

## How it works

```
you → sandbox open <name> → code-sandbox (separate, credential-free VS Code)
     → dev container (user dev, no capabilities, /workspace = your project)
     → network namespace owned by sandbox-<name>-net (firewall sidecar)
```

- The **sidecar** blocks everything except DNS, then allows only the resolved
  allowlist (base + agent profile + project). LAN, host and IPv6 stay blocked.
  If it isn't running, the container has no network at all — it fails closed.
- The **dev container** joins the sidecar's network namespace with zero
  capabilities, so it can't change the rules. Rootless Podman, `--cap-drop=ALL`,
  `no-new-privileges`, resource limits.
- **code-sandbox** starts VS Code without SSH agent, display forwarding, git
  credential helpers or Docker credential helpers, so the Dev Containers
  extension's credential relay comes back empty.
- Agent CLIs start through `sandbox-guard`, a fail-closed shim that refuses to
  launch in a leaky environment (forwarded agent/display/socket, open egress).
  It is a safety net, not the boundary — the container is.
- Configs live in `~/Documents/Development/devcontainers/<name>/`, outside the
  project, so the agent can't edit its own `devcontainer.json`.

What it does **not** protect: anything inside the project folder (use git as
your undo), tokens you give the container, data sent to allowlisted hosts, and
inline registry passwords in `~/.docker/config.json` (`sandbox doctor` warns).

## Setup (one time per machine)

### Linux

- Rootless Podman and a **Wayland** session. On X11, `code-sandbox` refuses to
  start — Dev Containers would forward your X server into the container.
- If you're in the `docker` group, remove yourself: any process you run
  (including an AI agent on the host) can become root via the Docker socket.
  ```bash
  sudo gpasswd -d "$USER" docker
  ```

### macOS

Containers run in a Linux VM that by default sees **all of `$HOME`**. Restrict it:

```bash
brew install podman
podman machine init --cpus 6 --memory 12288 \
  --volume "$HOME/Documents/Development:$HOME/Documents/Development"
podman machine start
```

(Docker Desktop instead: *Settings → Resources → File sharing* → only
`~/Documents/Development`, and set `SANDBOX_RUNTIME=docker` in the machine config.
Install VS Code into `/Applications`, or set `CODE_BIN`.)

### All machines

```bash
git clone <your remote>/agent-sandbox.git ~/Documents/Development/agent-sandbox
cd ~/Documents/Development/agent-sandbox
bin/sandbox setup      # launchers, machine config, sandbox VS Code instance, base image (~5 min)
sandbox doctor         # should be all OK
tests/smoke.sh         # ~3 min end-to-end check, cleans up after itself
                        # macOS: SMOKE_DIR=~/Documents/Development/.smoke tests/smoke.sh
```

`~/.local/bin` must be on your `PATH`. Use `code-sandbox` **only** for sandboxed
projects, and don't sign in to GitHub or Settings Sync in it — being a clean,
credential-free instance is what makes it safe.

## Usage

### Add a project

```bash
sandbox new myproject --agent vibe \
  --extensions "dbaeumer.vscode-eslint esbenp.prettier-vscode"
sandbox open myproject
```

- Source lives in `~/Documents/Development/<project>` (or pass `--path`);
  config is generated into `~/Documents/Development/devcontainers/<name>/`.
- Options: `--agent claude|vibe` (default: `SANDBOX_DEFAULT_AGENT` in
  `~/.config/agent-sandbox/config.env`, initially `claude`), `--cpus 4`,
  `--memory 8g`, `--networks 'net1 net2'`.
- The first `sandbox open` builds the project image (base + agent CLI) and
  starts the firewall sidecar.

### First time inside

In the container terminal:

```bash
sandbox-verify     # every line should be PASS
```

Then log in to the agent (details in `agents/<agent>/README.md`):

- **claude**: run `claude`; the login persists in the `sandbox-<name>-agent-claude` volume.
- **vibe**: run `vibe` and use the device flow (open the printed URL on your
  **host** browser), or put `MISTRAL_API_KEY` in `~/.vibe/.env`. The first-run
  config seeds telemetry off and `default_approval_policy = "auto-approve"`.

Install dependencies inside the container (on macOS, delete host-built
`node_modules` first — native modules differ; for Python use a venv, Debian
blocks system `pip`).

To let the agent push, give it a fine-grained GitHub token (this repo only,
Contents: read/write, short expiry) and, in the container:

```bash
gh auth login && gh auth setup-git
git config --global url."https://github.com/".insteadOf git@github.com:
```

Protect the default branch on GitHub (block force pushes and deletions).

### Daily workflow and the rules

```bash
sandbox open <name>    # editor, terminal, tests, agent — all run in the container
```

1. **Never open a sandboxed project on the host** — no normal `code`, no host
   git or yarn in that folder. The agent can write hooks and scripts that would
   then run with your host privileges. Read-only host tools (`less`, `diff`,
   github.com) are fine.
2. **Never run the app you're building on the host.** Run such services as
   separate containers (see Networking).
3. **One project folder per sandbox**, never the parent `Development` folder.
4. **Only open sandboxes with `sandbox open`**, and decline unexpected prompts
   (extension installs, "rebuild?", trust dialogs) — the agent can write files
   that make VS Code ask, but it can't edit the config folder. Install
   extensions via `sandbox.env`, not prompts.

## Networking

Default: **allowlist-only egress**. The base list (`image/allowlist.txt`)
covers GitHub, npm, PyPI, Go, crates and VS Code; each agent profile adds its
API hosts. LAN, host and private addresses are blocked unless listed.

**Allow an extra host or a LAN device** — edit the project's `allowlist.txt`
(invisible to the agent), then apply without restarting:

```bash
echo 192.168.1.50   >> ~/Documents/Development/devcontainers/myproject/allowlist.txt
echo api.example.com >> ~/Documents/Development/devcontainers/myproject/allowlist.txt
sandbox firewall myproject refresh
```

**Reach other containers** — put them on a podman network and list it in
`devcontainers/<name>/sandbox.env`:

```bash
podman network create myproject-net
podman run -d --name mydb --network myproject-net <image>
# sandbox.env:
SANDBOX_ADDITIONAL_NETWORKS='myproject-net'
```

Then `sandbox regen myproject`, close the window, `sandbox down myproject`, and
open again. Inside the sandbox the service is at `mydb:<port>`. Every address on
those subnets is reachable **except each network's gateway (your host)**, which
stays blocked. Only list networks whose containers the agent may reach.

**Run a service the agent writes** (e.g. a Companion module) as its own
container, not on the host — module mounted read-only, capabilities dropped,
port published to localhost only:

```bash
podman run -d --name companion-dev \
  --cap-drop=ALL --security-opt=no-new-privileges \
  -p 127.0.0.1:8000:8000 \
  -v ~/Documents/Development/Companion/module:/opt/modules/module:ro,z \
  <companion-image>:<pinned-version>
```

## Customizing a project

All in `~/Documents/Development/devcontainers/<name>/` (invisible to the agent):

| File | What | Apply with |
|---|---|---|
| `sandbox.env` | project path, `SANDBOX_AGENT`, `SANDBOX_AGENT_VERSION`, CPUs/memory/PIDs, extensions, git identity, `SANDBOX_ADDITIONAL_NETWORKS` | `sandbox regen <name>` + Rebuild Container |
| `allowlist.txt` | extra hosts, IPs, LAN devices | `sandbox firewall <name> refresh` |
| `Containerfile.extra` | extra packages (root, at build time) | `sandbox regen <name>` + Rebuild Container |
| `allowlist.agents.txt`, `.devcontainer/*` | generated — don't edit | `sandbox regen <name>` |

Agent versions are pinned per profile (`AGENT_DEFAULT_VERSION`); override per
project with `SANDBOX_AGENT_VERSION`. Note: the vibe VS Code extension runs its
own bundled binary, independent of this pin (see `agents/vibe/README.md`).

## Updating / another machine

The repo is shared across machines. Generated configs write host paths under
`$HOME` as `${localEnv:HOME}/…`, which Dev Containers resolves on the machine
that opens the config — so they can be synced between machines with the same
layout. Paths outside `$HOME` and runtime-specific flags (podman vs docker)
still differ per machine.

```bash
cd ~/Documents/Development/agent-sandbox && git pull
sandbox build-base --pull     # refresh the base image
sandbox regen --all           # re-render every project config
# per project: close the window, sandbox down <name>, sandbox open <name>,
# then "Dev Containers: Rebuild Container"
```

New machine: clone, `bin/sandbox setup`, `sandbox new <name>` per project, and
log in to the agent and `gh` again (volumes aren't synced).

Migrating from the old `claude-sandbox` naming: run `bin/sandbox migrate` once
(re-runnable, refuses to clobber), then `sandbox regen --all` and `sandbox doctor`.

## Commands

```bash
sandbox setup [--no-build]         # launchers, settings, extension, base image
sandbox doctor                     # check this machine
sandbox migrate                    # one-time claude-sandbox → agent-sandbox migration
sandbox build-base [--pull] [--no-cache] [--build-arg NAME=VALUE]...
                                   # build args: INSTALL_GO=0, INSTALL_RUST=0, NODE_IMAGE=…, UV_IMAGE=…
sandbox new <name> [--path DIR] [--agent NAME] [--cpus N] [--memory 8g] [--extensions '…'] [--networks '…']
sandbox open <name>                # open in the sandbox VS Code, inside the container
sandbox verify <name>              # run sandbox-verify in the running container
sandbox regen <name>|--all         # re-render generated configs
sandbox firewall <name> refresh|status|logs
sandbox list
sandbox down <name>                # stop the dev container and sidecar
sandbox rm <name> [--volumes]      # remove containers (and login/token/cache volumes)
tests/smoke.sh [--keep]            # end-to-end check of this machine
```

Inside the container: `sandbox-verify`, `sandbox-guard`, `sandbox-credential-probe`,
and the agent CLI — always through the guard shim.

## Troubleshooting

- **"no Wayland session"**: log out and pick a Wayland session (Linux).
- **Agent refuses to start ("not isolated")**: read the listed reasons — usually
  the window wasn't started by `code-sandbox`. Close all sandbox windows and use
  `sandbox open <name>`. Registry-credential reasons: run `sandbox doctor`.
- **Sidecar failed to start**: `sandbox firewall <name> logs`. It refuses to
  report ready on open egress in its self-test, or if an allowlist entry covers
  `1.1.1.1` (reserved probe). Fix and reopen.
- **A download fails**: add the host to `allowlist.txt` and
  `sandbox firewall <name> refresh`. If something that worked stops working, its
  CDN IPs probably rotated — refresh re-resolves them.
- **Sidecar "outdated" warning**: close the window, `sandbox down <name>`, open again.
- **`sandbox new` rejects the path**: the project must be a non-hidden folder
  inside the projects dir (default `~/Documents/Development`; change
  `SANDBOX_PROJECTS_DIR` in `~/.config/agent-sandbox/config.env`).
- **Login didn't survive a rebuild**: logins live in `sandbox-<name>-agent-<agent>`
  volumes, which survive rebuilds — unless you ran `sandbox rm --volumes`.

## Known limitations

- **The allowlist is IP-based and broader than the names suggest**: resolved
  addresses often sit on shared CDNs (npm on Cloudflare, PyPI on Fastly), and
  DNS tunnelling is possible. Treat the firewall as "no LAN, no host, no
  arbitrary IPs", not as an exfiltration guarantee. Don't put secrets in
  sandboxed projects.
- **VS Code is a bridge**: the container's VS Code server talks to the host UI
  over a large channel. This setup closes the known credential paths and
  `sandbox-verify` tests them, but a new VS Code feature could add another.
  Re-run `sandbox-verify` and `tests/smoke.sh` after updates.
- **The guard only guards the agent's own start** — code the agent writes that
  you later run isn't checked; the container and firewall are the protection.
- **Tokens you give the container are the agent's tokens**: keep the GitHub PAT
  fine-grained, short-lived and backed by branch protection. Permission bypass
  is in effect inside the project — commit often.
- Kernel and container-runtime bugs can allow escapes; rootless Podman + SELinux
  (Linux) or the VM (macOS) limit what an escape gets you.

## Uninstalling

```bash
sandbox rm <name> --volumes                  # per project: containers + volumes
rm -rf ~/Documents/Development/devcontainers  # generated configs
podman rmi localhost/agent-sandbox-base:latest
rm ~/.local/bin/sandbox ~/.local/bin/code-sandbox
rm -rf ~/.config/agent-sandbox ~/.config/Code-agent-sandbox ~/.vscode-agent-sandbox
```

Project folders stay as they are.

## Repo layout

```
bin/         sandbox (host CLI), code-sandbox (hardened VS Code launcher)
image/       base image Containerfile, base allowlist.txt, sandbox-firewall,
             sandbox-guard, sandbox-verify, sandbox-credential-probe
agents/      one profile per agent (profile.env, Containerfile.snippet,
             allowlist.txt, README.md); README.md = the profile contract
templates/   machine config, VS Code settings, starter project files
tests/       smoke.sh — end-to-end check
```
