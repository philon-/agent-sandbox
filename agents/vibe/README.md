# Mistral Vibe profile notes

- Install: `python3 -m venv /opt/vibe-venv && pip install mistral-vibe==<version>`
  (PyPI, using the base image's Python 3.13; pip rather than `uv tool install`
  because the musl-static uv binary's DNS resolver fails against some podman
  machine VMs' DNS), run at project image build by the profile snippet.
  Pinned version: `AGENT_DEFAULT_VERSION` in profile.env; override per project
  with `SANDBOX_AGENT_VERSION` in sandbox.env.
- State: `/home/dev/.vibe` (volume `sandbox-<project>-agent-vibe`), located via
  `VIBE_HOME`. Holds config.toml, `.env` (API keys), custom agents, logs.
- First-run seed: `enable_telemetry = false` and
  `default_approval_policy = "auto-approve"` are written to config.toml when
  the state volume is first populated (and re-seeded by the `vibe` shim if the
  config is missing). `auto-approve` is Vibe's equivalent of
  `--dangerously-skip-permissions` — appropriate inside this sandbox, whose
  container is the boundary. Change it anytime: edit `~/.vibe/config.toml`,
  press Shift+Tab in a session, or run `vibe --approval-policy ask`.
- Login, two options:
  - Device flow: run `vibe`, open the printed URL on your HOST browser, enter
    the code. (The browser flow's localhost callback can't work from inside
    the container; Vibe falls back to device flow automatically.)
  - API key: put `MISTRAL_API_KEY=...` in `/home/dev/.vibe/.env` (create a
    key in console.mistral.ai). Fine-grained and short-lived, like the GitHub
    token advice in the top-level README.
- Launch paths: the `vibe` shim (terminal, and the VS Code extension, which
  drives the `vibe` binary on PATH) always goes through `sandbox-guard`.
  Open item to verify on first use: whether the extension spawns the PATH
  binary or a bundled one — if bundled, extension-launched sessions bypass the
  guard (the container boundary still holds; the guard is only a safety net).
- Egress: api.mistral.ai plus the auth/web/regional hosts in allowlist.txt
  (from Vibe's OIDC config). Model catalog and API calls go to api.mistral.ai.
