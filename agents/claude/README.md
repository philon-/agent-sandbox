# Claude Code profile notes

- Login: run `claude` in a container terminal (or use the Claude panel) and
  follow the prompt. The login lives in the `sandbox-<project>-agent-claude`
  volume, separate from the host `~/.claude`, and survives rebuilds.
- Permission mode: choose *Bypass permissions* in the panel's mode picker, or
  run `claude --dangerously-skip-permissions`
  (`claudeCode.allowDangerouslySkipPermissions` is enabled by the profile).
- Both launch paths go through `sandbox-guard`: the `claude` shim (terminal)
  and `claudeCode.claudeProcessWrapper` (VS Code extension).
- Push access uses `gh auth login` with a fine-grained token, exactly as
  described in the top-level README; the token lives in the `-config` volume.