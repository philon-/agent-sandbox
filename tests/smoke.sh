#!/usr/bin/env bash
# tests/smoke.sh: end-to-end checks for agent-sandbox on this machine.
#
# Uses a throwaway projects/configs dir (your real ones aren't touched), runs the
# CLI's validation, starts a real firewall sidecar, and starts a dev container
# with exactly the arguments in the generated devcontainer.json, the way VS Code
# does. Then it checks the isolation from inside, including failure cases.
# It does not drive the VS Code GUI.
#
# Needs: the base image (sandbox build-base), python3, podman or docker.
# macOS: set SMOKE_DIR to a folder inside the dir your VM shares, e.g.
#   SMOKE_DIR=~/Documents/Development/.smoke tests/smoke.sh   (it must not exist)
#
# Usage: tests/smoke.sh [--keep]     --keep leaves the containers and files for inspection
set -uo pipefail

REPO=$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SANDBOX="$REPO/bin/sandbox"
CODE_SANDBOX="$REPO/bin/code-sandbox"
KEEP=0; [ "${1:-}" = --keep ] && KEEP=1

if [ -n "${SMOKE_DIR:-}" ]; then
  [ ! -e "$SMOKE_DIR" ] || { echo "SMOKE_DIR $SMOKE_DIR already exists" >&2; exit 2; }
  mkdir -p "$SMOKE_DIR"; T=$(cd -P "$SMOKE_DIR" && pwd)
else
  T=$(cd -P "$(mktemp -d "${TMPDIR:-/tmp}/agent-sandbox-smoke.XXXXXX")" && pwd)
fi
NAME="smoke-$(date +%s)-$$"
NAME=${NAME:0:40}
NET="sandbox-$NAME-net"
DEV="sandbox-$NAME-dev"
IMG="localhost/agent-sandbox-smoke-$NAME"

export SANDBOX_CONFIG_FILE="$T/config.env"
export SANDBOX_PROJECTS_DIR="$T/projects"
export SANDBOX_CONFIGS_DIR="$T/projects/devcontainers"
mkdir -p "$SANDBOX_PROJECTS_DIR/demo"
CFG="$SANDBOX_CONFIGS_DIR/$NAME"

if [ -n "${SANDBOX_RUNTIME:-}" ]; then RT=$SANDBOX_RUNTIME
elif command -v podman >/dev/null 2>&1; then RT=podman
else RT=docker; fi
export SANDBOX_RUNTIME=$RT
if [ "$RT" = podman ]; then BASE=localhost/agent-sandbox-base:latest; else BASE=agent-sandbox-base:latest; fi

pass=0 fail=0 skip=0
ok()   { printf '  \033[32mPASS\033[0m  %s\n' "$1"; pass=$((pass + 1)); }
bad()  { printf '  \033[31mFAIL\033[0m  %s\n' "$1"; fail=$((fail + 1)); }
skp()  { printf '  \033[33mSKIP\033[0m  %s\n' "$1"; skip=$((skip + 1)); }
LOG="$T/last.log"
# t DESC CMD...: expect success.  f DESC CMD...: expect failure.
t() { local d=$1; shift; if "$@" >"$LOG" 2>&1; then ok "$d"; else bad "$d"; sed 's/^/        /' "$LOG" | tail -n 15; fi; }
f() { local d=$1; shift; if "$@" >"$LOG" 2>&1; then bad "$d (unexpectedly succeeded)"; sed 's/^/        /' "$LOG" | tail -n 8; else ok "$d"; fi; }
# has DESC PATTERN: the last command's output matches PATTERN (extended regex).
has() { if grep -Eq -- "$2" "$LOG"; then ok "$1"; else bad "$1 (output lacks /$2/)"; sed 's/^/        /' "$LOG" | tail -n 15; fi; }
hasnt() { if grep -Eq -- "$2" "$LOG"; then bad "$1 (output has /$2/)"; sed 's/^/        /' "$LOG" | tail -n 15; else ok "$1"; fi; }
sb() { "$SANDBOX" "$@"; }
dexec() { "$RT" exec -u dev "$DEV" "$@"; }

cleanup() {
  if [ $KEEP = 1 ]; then echo "kept: $T, containers $DEV $NET, image $IMG"; return; fi
  "$RT" rm -f "$DEV" >/dev/null 2>&1
  [ -f "$CFG/sandbox.env" ] && sb rm "$NAME" --volumes >/dev/null 2>&1
  "$RT" rm -f "$NET" >/dev/null 2>&1
  # Backstop volume removal, agent-name agnostic (sb rm above handles the normal path).
  if grep -q "^sandbox-$NAME-" <<< "$("$RT" volume ls -q 2>/dev/null)"; then
    # shellcheck disable=SC2046 # word splitting intended: one arg per volume
    "$RT" volume rm -f $("$RT" volume ls -q | grep "^sandbox-$NAME-") >/dev/null 2>&1
  fi
  "$RT" rmi -f "$IMG" >/dev/null 2>&1
  rm -rf "$T"
}
trap cleanup EXIT

echo "agent-sandbox smoke test ($RT, scratch dir $T)"

# --------------------------------------------------------------------------
echo "== Static checks"
for s in "$REPO"/bin/* "$REPO"/image/sandbox-* "$REPO"/tests/*.sh "$REPO"/agents/*/profile.env; do
  t "bash -n $(basename "$s")" bash -n "$s"
done
if command -v shellcheck >/dev/null 2>&1; then
  for s in "$REPO"/bin/* "$REPO"/image/sandbox-*; do t "shellcheck $(basename "$s")" shellcheck -S warning "$s"; done
else
  skp "shellcheck not installed"
fi

# --------------------------------------------------------------------------
echo "== Project path validation"
P=$SANDBOX_PROJECTS_DIR
ln -s "$HOME" "$P/link-to-home"
mkdir -p "$P/.hidden" "$P/ok-project"
f "refuses a hidden folder in your home (~/.config)" sb new "$NAME" --path "$HOME/.config"
f "refuses a system directory (/etc)"                  sb new "$NAME" --path /etc
f "refuses the whole projects dir"                     sb new "$NAME" --path "$P"
f "refuses '..' that resolves to the projects dir"     sb new "$NAME" --path "$P/demo/.."
f "refuses a symlink that points outside (to HOME)"    sb new "$NAME" --path "$P/link-to-home"
f "refuses a hidden folder in the projects dir"        sb new "$NAME" --path "$P/.hidden"
f "refuses the configs dir"                            sb new "$NAME" --path "$SANDBOX_CONFIGS_DIR"
f "refuses the agent-sandbox repo"                    sb new "$NAME" --path "$REPO"
f "refuses a bad --cpus value"                         sb new "$NAME" --path "$P/demo" --cpus lots
( export SANDBOX_PROJECTS_DIR="$HOME"; f "refuses SANDBOX_PROJECTS_DIR=\$HOME" sb new "$NAME" --path "$HOME/Documents" )
f "refuses an invalid name"                            sb new "Bad_Name" --path "$P/demo"
t "creates a sandbox for a normal project"             sb new "$NAME" --path "$P/demo"

# The main sandbox's agent and its first verify host, for the reachability
# checks below (was hardcoded to api.anthropic.com when Claude was the only agent).
AGENT=$( unset SANDBOX_AGENT; . "$CFG/sandbox.env" >/dev/null 2>&1; echo "${SANDBOX_AGENT:-claude}" )
# shellcheck disable=SC1090 # non-constant source: the agent profile chosen above
VHOST=$( unset AGENT_VERIFY_HOSTS; . "$REPO/agents/$AGENT/profile.env" >/dev/null 2>&1; echo "${AGENT_VERIFY_HOSTS%% *}" )
[ -n "$VHOST" ] || VHOST=github.com

DJ="$CFG/.devcontainer/devcontainer.json"
# devjson_file FILE CODE: parse a generated devcontainer.json (strip // comments,
# substitute ${localEnv:...} like Dev Containers does on the host), then run CODE
# with the parsed object as `d`. devjson CODE: same for the main sandbox's file.
devjson_file() { python3 -I -c '
import json, sys, re, os
src = open(sys.argv[1]).read()
src = "\n".join(l for l in src.splitlines() if not l.lstrip().startswith("//"))
src = re.sub(r"\s+//[^\n\"]*$", "", src, flags=re.M)
d = json.loads(src)
# Mirror what Dev Containers does on the host: substitute ${localEnv:VAR}
# (and ${localEnv:VAR:default}) from the host environment.
def sub(x):
    if isinstance(x, str):
        return re.sub(r"\$\{localEnv:([A-Za-z_][A-Za-z0-9_]*)(?::([^}]*))?\}",
                      lambda m: os.environ.get(m.group(1), m.group(2) or ""), x)
    if isinstance(x, list): return [sub(v) for v in x]
    if isinstance(x, dict): return {k: sub(v) for k, v in x.items()}
    return x
d = sub(d)
exec(sys.argv[2])
' "$1" "$2"; }
devjson() { devjson_file "$DJ" "$1"; }
t "devcontainer.json is valid JSON" devjson 'pass'
t "dev container drops all capabilities and sets no-new-privileges" \
  devjson 'assert "--cap-drop=ALL" in d["runArgs"] and "--security-opt=no-new-privileges" in d["runArgs"]'
t "dev container joins the sidecar's network" devjson "assert '--network=container:$NET' in d['runArgs']"
t "container machine settings turn off the git credential helper and git config copy" \
  devjson "s = d['customizations']['vscode']['settings']; assert s['dev.containers.gitCredentialHelperConfigLocation'] == 'none' and s['dev.containers.copyGitConfig'] is False"
t "workspace mount is the canonical project path" \
  devjson "assert d['workspaceMount'].startswith('type=bind,source=$P/demo,target=/workspace')"
# Host paths under $HOME are rendered as ${localEnv:HOME}/... so a config works
# on machines with a different home directory; the assertions above see the
# substituted form. Check the raw file for the portable form when applicable.
case $P in
  "$HOME"/*) t "workspace mount is written home-relative (portable)" grep -qF 'source=${localEnv:HOME}/' "$DJ" ;;
esac
case $REPO in
  "$HOME"/*) t "initializeCommand is written home-relative (portable)" grep -qF '${localEnv:HOME}/' "$DJ" ;;
esac

cp "$CFG/sandbox.env" "$T/sandbox.env.good"
sed -i.bak "s|^SANDBOX_PROJECT_PATH=.*|SANDBOX_PROJECT_PATH=$P/demo/..|" "$CFG/sandbox.env"
f "regen refuses a sandbox.env path with '..' that escapes" sb regen "$NAME"
printf 'SANDBOX_GIT_NAME=%q\n' $'evil\tname' >>"$T/sandbox.env.good.tab"
cp "$T/sandbox.env.good" "$CFG/sandbox.env"; cat "$T/sandbox.env.good.tab" >>"$CFG/sandbox.env"
f "regen refuses control characters in values" sb regen "$NAME"
cp "$T/sandbox.env.good" "$CFG/sandbox.env"; echo 'SANDBOX_MEMORY="8g; touch /tmp/x"' >>"$CFG/sandbox.env"
f "regen refuses a malformed memory limit" sb regen "$NAME"
cp "$T/sandbox.env.good" "$CFG/sandbox.env"
mkdir -p "$SANDBOX_CONFIGS_DIR/zz-broken"; echo 'SANDBOX_NAME=other' >"$SANDBOX_CONFIGS_DIR/zz-broken/sandbox.env"
f "regen --all reports a broken config" sb regen --all
t "regen --all still renders the good one" test -s "$DJ"
t "list survives a broken config" sb list
has "list shows the broken config as invalid" 'zz-broken .*invalid config'
rm -rf "$SANDBOX_CONFIGS_DIR/zz-broken"
f "build-base rejects unknown options" sb build-base --bogus

# --------------------------------------------------------------------------
echo "== Agent profiles"
f "refuses an unknown agent" sb new "badagent-$$" --path "$P/demo" --agent nope
rm -rf "$SANDBOX_CONFIGS_DIR/badagent-$$"
for pd in "$REPO"/agents/*/; do
  a=$(basename "$pd")
  [ -f "$pd/profile.env" ] || continue
  pn="prof-$a-$$"; pn=${pn:0:40}
  pcfg="$SANDBOX_CONFIGS_DIR/$pn"
  t "sandbox new --agent $a renders" sb new "$pn" --path "$P/demo" --agent "$a"
  if [ -f "$pcfg/.devcontainer/devcontainer.json" ]; then
    # Profile values must show up in the generated config (state dir, extensions).
    pvals=$( unset AGENT_STATE_DIR AGENT_EXTENSIONS; . "$pd/profile.env" >/dev/null 2>&1; \
             echo "${AGENT_STATE_DIR:-} ${AGENT_EXTENSIONS:-}" )
    for pv in $pvals; do
      t "  rendered config mentions '$pv'" grep -q -- "$pv" "$pcfg/.devcontainer/devcontainer.json"
    done
    t "  state volume is sandbox-$pn-agent-$a" \
      grep -q "sandbox-$pn-agent-$a" "$pcfg/.devcontainer/devcontainer.json"
    t "  agent allowlist generated" test -f "$pcfg/allowlist.agents.txt"
    t "  Containerfile includes the profile snippet" \
      grep -q "begin agent profile: $a" "$pcfg/.devcontainer/Containerfile"
    t "  devcontainer.json is valid JSON" devjson_file "$pcfg/.devcontainer/devcontainer.json" 'pass'
  fi
  sb rm "$pn" --volumes >/dev/null 2>&1
  rm -rf "$pcfg"
done

# --------------------------------------------------------------------------
echo "== code-sandbox environment"
mkdir -p "$T/fakehome"
git config --file "$T/fakehome/.gitconfig" credential.helper '!f(){ echo username=u; echo password=LEAK; }; f'
cs_env() { env -i HOME="$T/fakehome" PATH=/usr/bin:/bin WAYLAND_DISPLAY=wayland-0 DISPLAY=:0 \
  SSH_AUTH_SOCK=/tmp/agent.sock SSH_ASKPASS=/usr/bin/false GIT_ASKPASS=/usr/bin/false \
  SANDBOX_CONFIG_FILE=/nonexistent SANDBOX_VSCODE_DATA_DIR="$T/vscode-data" SANDBOX_VSCODE_EXTENSIONS_DIR="$T/vscode-ext" \
  "$CODE_SANDBOX" --test-exec "$@"; }
cs_env env >"$LOG" 2>&1
# Unset on Linux; set to "" on macOS (so `open --env` overrides launchd's values).
hasnt "drops SSH_AUTH_SOCK, DISPLAY and askpass variables" '^(SSH_AUTH_SOCK|DISPLAY|SSH_ASKPASS|GIT_ASKPASS)=.'
if [ "$(uname -s)" = Darwin ]; then
  has "blanks SSH_AUTH_SOCK so launchd's agent isn't used (macOS)" '^SSH_AUTH_SOCK=$'
fi
has "ignores the host's global git config" '^GIT_CONFIG_GLOBAL=/dev/null$'
printf 'protocol=https\nhost=github.com\n\n' | cs_env git credential fill >"$LOG" 2>&1
hasnt "git credential fill returns nothing (a helper IS configured in HOME)" 'password='
echo https://index.docker.io/v1/ | cs_env docker-credential-osxkeychain get >"$LOG" 2>&1
has "Docker credential helpers are stubbed" 'credentials not found'
if [ "$(uname -s)" = Linux ]; then
  f "refuses to start without Wayland (X11 only)" env -i HOME="$T/fakehome" PATH=/usr/bin:/bin DISPLAY=:0 "$CODE_SANDBOX" --test-exec true
fi

# --------------------------------------------------------------------------
echo "== Firewall sidecar and dev container"
if ! "$RT" image inspect "$BASE" >/dev/null 2>&1; then
  skp "base image $BASE missing (run: sandbox build-base); skipping container tests"
else
  t "net-up starts the sidecar" sb net-up "$NAME"
  t "sidecar disabled IPv6 (sysctl)" sh -c "[ \"\$($RT exec $NET cat /proc/sys/net/ipv6/conf/all/disable_ipv6)\" = 1 ]"
  t "net-up again keeps the same sidecar" sb net-up "$NAME"
  hasnt "  (not replaced)" 'replacing'

  t "builds the project image" "$RT" build -q -t "$IMG" -f "$CFG/.devcontainer/Containerfile" "$CFG/.devcontainer"
  # Start the dev container with exactly the generated arguments, as VS Code does.
  args=()
  while IFS= read -r -d '' a; do args+=("$a"); done < <(devjson '
out = ["--mount", d["workspaceMount"]] + d["runArgs"]
for m in d.get("mounts", []): out += ["--mount", m]
for k, v in d.get("containerEnv", {}).items(): out += ["-e", k + "=" + v]
sys.stdout.write("\0".join(out) + "\0")')
  # Like VS Code's own entrypoint: PID 1 that exits on SIGTERM.
  keepalive=(sh -c 'trap "exit 0" TERM; sleep infinity & wait')
  t "starts the dev container with the generated runArgs" "$RT" run -d --name "$DEV" "${args[@]}" "$IMG" "${keepalive[@]}"

  dexec sandbox-verify >"$LOG" 2>&1; rc=$?
  if [ $rc = 0 ]; then ok "sandbox-verify passes inside the container"; else bad "sandbox-verify failed (exit $rc)"; grep -E 'FAIL|Result' "$LOG" | sed 's/^/        /'; fi
  t "sandbox-guard passes" dexec sandbox-guard
  dexec sh -c 'touch /workspace/owned-by-me'
  t "files created in /workspace belong to you on the host" test "$(stat -c %u "$P/demo/owned-by-me" 2>/dev/null || stat -f %u "$P/demo/owned-by-me")" = "$(id -u)"
  f "no global IPv6 address in the dev container" sh -c "$RT exec $DEV ip -6 addr show scope global | grep -q inet6"

  echo "== Guard and verify catch leaks"
  "$RT" exec -u dev -e SSH_AUTH_SOCK=/tmp/agent.sock "$DEV" sandbox-guard >"$LOG" 2>&1; rc=$?
  if [ $rc = 78 ]; then ok "guard refuses with a forwarded SSH agent (exit 78)"; else bad "guard exit $rc with SSH_AUTH_SOCK set"; fi
  f "verify FAILS with a forwarded SSH agent and display" "$RT" exec -u dev -e SSH_AUTH_SOCK=/tmp/agent.sock -e DISPLAY=:0 "$DEV" sandbox-verify
  has "  and reports the guard's reasons" 'FAIL.*guard: SSH_AUTH_SOCK'
  f "guard refuses with a forwarded Wayland socket" "$RT" exec -u dev "$DEV" sh -c 'touch /tmp/vscode-wayland-x.sock; sandbox-guard; rc=$?; rm -f /tmp/vscode-wayland-x.sock; exit $rc'

  # A stand-in for VS Code's credential relay socket, answering like a host that leaks.
  "$RT" exec -i -u dev "$DEV" sh -c 'cat >/tmp/fake-relay.py' <<'PY'
import json, os, socketserver, sys
from http.server import BaseHTTPRequestHandler
mode, path = sys.argv[1], sys.argv[2]
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        git = req["args"][0] == "git-credential-helper"
        if mode == "leak":
            r = {"stdout": "username=x\npassword=LEAK\n" if git else json.dumps({"ServerURL": "x", "Username": "u", "Secret": "LEAK"}), "stderr": "", "code": 0}
        elif mode == "askpass":
            r = {"stdout": "", "stderr": "error: unable to read askpass response from '/usr/bin/ksshaskpass'\n", "code": 128}
        else:
            r = {"stdout": "" if git else "credentials not found in native keychain", "stderr": "fatal: could not read Username for 'https://github.com': terminal prompts disabled\n" if git else "", "code": 128 if git else 1}
        body = json.dumps(r).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
if os.path.exists(path): os.unlink(path)
socketserver.UnixStreamServer(path, H).serve_forever()
PY
  relay() { # mode
    "$RT" exec -u dev "$DEV" sh -c 'pkill -f "[f]ake-relay.py"; rm -f /tmp/vscode-remote-containers-ipc-smoke.sock' >/dev/null 2>&1
    "$RT" exec -d -u dev "$DEV" python3 -I /tmp/fake-relay.py "$1" /tmp/vscode-remote-containers-ipc-smoke.sock >/dev/null
    for _ in 1 2 3 4 5 6 7 8 9 10; do dexec test -S /tmp/vscode-remote-containers-ipc-smoke.sock && return 0; sleep 0.5; done
    return 1
  }
  relay leak
  f "credential probe catches a relay that returns host git/Docker credentials" dexec sandbox-credential-probe
  has "  (git)" 'git credential for github.com'
  has "  (Docker)" 'Docker registry credentials'
  "$RT" exec -u dev "$DEV" sandbox-guard >"$LOG" 2>&1; rc=$?
  if [ $rc = 78 ]; then ok "guard refuses to start the agent when the relay leaks"; else bad "guard exit $rc with a leaking relay"; fi
  f "verify FAILS when the relay leaks" dexec sandbox-verify
  relay askpass
  f "credential probe catches a host password prompt" dexec sandbox-credential-probe
  relay clean
  t "credential probe passes when the relay returns nothing" dexec sandbox-credential-probe
  dexec sandbox-verify >"$LOG" 2>&1
  has "verify reports the relay as clean" 'PASS.*credential relay returns no host'
  "$RT" exec -u dev "$DEV" sh -c 'pkill -f "[f]ake-relay.py"; rm -f /tmp/vscode-remote-containers-ipc-smoke.sock /tmp/fake-relay.py' >/dev/null 2>&1

  echo "== Allowlist changes"
  online=0; dexec curl -sS -o /dev/null --max-time 10 "https://$VHOST" >/dev/null 2>&1 && online=1
  [ $online = 1 ] || skp "$VHOST not reachable; skipping reachability checks"
  # sed -i replaces the file (new inode), like most editors do.
  sed -i.bak '$a\
203.0.113.7\
192.168.0.0/16\
10.0.0.0/8\
172.16.0.0/12\
999.1.1.1\
https://bad.example/path\
example.com\
::1' "$CFG/allowlist.txt"
  t "refresh applies an edited allowlist" sb firewall "$NAME" refresh
  has "  and warns about invalid entries" "ignoring '999.1.1.1'"
  has "  and about URLs" "ignoring 'https://bad.example/path'"
  has "  and refuses to allow the example.com probe" "ignoring 'example.com'"
  t "  the new public IP is in the ruleset" sh -c "'$SANDBOX' firewall '$NAME' status | grep -q 203.0.113.7"
  t "host 'sandbox verify' skips private ranges you allowlisted" sb verify "$NAME"
  has "  (skipped, not failed)" 'SKIP .*allowlist'
  echo 1.1.1.0/24 >>"$CFG/allowlist.txt"
  f "refresh refuses an entry that covers the 1.1.1.1 probe" sb firewall "$NAME" refresh
  if [ $online = 1 ]; then
    f "  and then blocks all egress" dexec curl -sS -o /dev/null --max-time 5 "https://$VHOST"
  fi
  cp "$CFG/allowlist.txt.bak" "$CFG/allowlist.txt"
  t "refresh with the original allowlist works again" sb firewall "$NAME" refresh
  [ $online = 1 ] && t "  and egress to allowlisted hosts is back" dexec curl -sS -o /dev/null --max-time 10 "https://$VHOST"

  echo "== Fail closed and recovery"
  "$RT" stop -t 2 "$NET" >/dev/null 2>&1
  f "with the sidecar stopped, the dev container has no network" dexec curl -sS -o /dev/null --max-time 5 http://1.1.1.1/
  t "net-up restarts the sidecar and the dev container" sb net-up "$NAME"
  has "  (dev container restarted)" 'restarting dev container'
  t "verify passes after recovery" dexec sandbox-verify

  echo "== Outdated sidecar"
  # Replace the sidecar with one carrying an old fingerprint (as after a base image rebuild).
  "$RT" rm -f "$DEV" >/dev/null; "$RT" rm -f "$NET" >/dev/null
  z=""; command -v selinuxenabled >/dev/null 2>&1 && selinuxenabled && z=",z"
  stale=(run -d --name "$NET" --label "agent-sandbox=$NAME" --label agent-sandbox.role=net
    --label agent-sandbox.netspec=stale --user 0 --cap-drop=ALL --cap-add=NET_ADMIN
    --security-opt=no-new-privileges --read-only --tmpfs /run --tmpfs /tmp
    -v "$CFG:/etc/sandbox/project:ro$z" --entrypoint /usr/local/bin/sandbox-firewall)
  [ "$RT" = podman ] && stale+=(--network "pasta:--no-map-gw,-T,none,-U,none")
  "$RT" "${stale[@]}" "$BASE" serve >/dev/null
  for _ in $(seq 1 60); do "$RT" exec "$NET" test -f /run/sandbox/ready 2>/dev/null && break; sleep 1; done
  "$RT" run -d --name "$DEV" "${args[@]}" "$IMG" "${keepalive[@]}" >/dev/null
  t "net-up with a running dev container keeps the old sidecar" sb net-up "$NAME"
  has "  and says it is outdated" "sidecar $NET is outdated"
  has "  and how to update it" "run 'sandbox down $NAME'"
  t "sandbox down stops everything" sb down "$NAME"
  t "net-up then replaces the outdated sidecar" sb net-up "$NAME"
  has "  (replaced)" 'replacing outdated firewall sidecar'
  t "  the new sidecar has the current fingerprint" sh -c "[ \"\$($RT inspect -f '{{index .Config.Labels \"agent-sandbox.netspec\"}}' $NET)\" != stale ]"
  t "  the stale dev container was removed" sh -c "[ -z \"\$($RT ps -aq --filter name=^$DEV\$)\" ]"

  echo "== Cleanup"
  t "sandbox rm --volumes removes containers and volumes" sb rm "$NAME" --volumes
  t "  no containers left" sh -c "[ -z \"\$($RT ps -aq --filter label=agent-sandbox=$NAME)\" ]"
  t "  no volumes left" sh -c "! $RT volume ls --format '{{.Name}}' | grep -q '^sandbox-$NAME-'"
fi

echo
echo "Result: $pass passed, $skip skipped, $fail failed"
[ $fail -eq 0 ]
