# Agent profiles

One directory per supported agent. `sandbox new --agent <name>` (or
`SANDBOX_AGENT=<name>` in a project's `sandbox.env`) selects one; the default
comes from `SANDBOX_DEFAULT_AGENT` in the machine config (`claude`).

A profile is plain data plus an install snippet — no code. `bin/sandbox`
sources `profile.env`, validates every value, and interpolates them into the
generated `.devcontainer/devcontainer.json` and `Containerfile`.

## Files

| File | Purpose |
|---|---|
| `profile.env` | The contract (below). Sourced by `bin/sandbox`. |
| `Containerfile.snippet` | Inserted into the generated per-project `Containerfile` (runs as root at image build, on the host network). Installs the agent CLI and shims it through `sandbox-guard`. `__AGENT_VERSION__` is substituted with `SANDBOX_AGENT_VERSION` (sandbox.env) or `AGENT_DEFAULT_VERSION`. |
| `allowlist.txt` | Extra egress hosts for this agent. Render copies it to `<config-dir>/allowlist.agents.txt`, which the firewall sidecar merges (same entry forms as the other allowlists). |
| `README.md` | Agent-specific notes: login flow, token scopes, quirks. |

## profile.env contract

| Variable | Meaning |
|---|---|
| `AGENT_STATE_DIR` (required) | Absolute path of the agent's state dir in the container. Render mounts the named volume `sandbox-<project>-agent-<profile>` there. |
| `AGENT_STATE_ENV` | Env var name pointing the agent at its state dir; render emits `"NAME": "<AGENT_STATE_DIR>"` into `containerEnv`. Empty = none. |
| `AGENT_EXTENSIONS` | Space-separated VS Code extension ids (validated against the extension-id regex). |
| `AGENT_SETTINGS` | Newline-separated `"key": value` lines (JSON literal values) added to the devcontainer.json `settings` object. |
| `AGENT_EXTRA_ENV` | Newline-separated `KEY=VALUE` lines added to `containerEnv`. |
| `AGENT_VERIFY_HOSTS` | Space-separated hosts that must be reachable; `sandbox verify` passes them to `sandbox-verify` as `SANDBOX_VERIFY_OPEN`. |
| `AGENT_DEFAULT_VERSION` | Version substituted for `__AGENT_VERSION__` in the snippet. |
| `AGENT_LOGIN_HINT` | One line printed by `sandbox new` (e.g. the login command). |

## Rules for snippets

- Install the CLI, then move the real binary off `PATH` (e.g. to
  `/usr/local/libexec/<agent>-real`) and install `/usr/local/bin/<agent>` as a
  shim: `exec /usr/local/bin/sandbox-guard /usr/local/libexec/<agent>-real "$@"`.
  That way every terminal launch passes the isolation guard.
- If the agent has a VS Code extension with a process-wrapper setting (like
  `claudeCode.claudeProcessWrapper`), point it at `/usr/local/bin/sandbox-guard`
  via `AGENT_SETTINGS` so extension launches are guarded too.
- Do not install gnupg/gpg-agent or sudo (the guard refuses to start when
  `gpgconf` exists; sudo would give the agent root).
- Image-level `ENV` the agent needs (e.g. `DISABLE_AUTOUPDATER=1`) belongs in
  the snippet; per-container env belongs in `AGENT_EXTRA_ENV`/`AGENT_STATE_ENV`.