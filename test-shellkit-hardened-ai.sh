#!/usr/bin/env bash
# ----------------------------------------------------------------------------
# test-shellkit-hardened-ai.sh – tests for shellkit-hardened-ai.sh
# ----------------------------------------------------------------------------
# Runs without Docker: it checks the `docker run` argument list that
# _hai_build_args produces. Everything happens under a temporary HOME and
# project directory, so no real config is read or written.
#
#   bash test-shellkit-hardened-ai.sh
# ----------------------------------------------------------------------------

set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

export HOME="$TMP/home"
export GIT_CONFIG_GLOBAL="$TMP/gitconfig"
mkdir -p "$HOME"
git config --global user.name "Test User"
git config --global user.email "test@example.com"

# Clear any opt-ins inherited from the caller's environment.
unset HAI_NETWORK HAI_LOCK_SETTINGS HAI_GIT_CONFIG_RW HAI_ALLOW_BROAD \
      HAI_MEMORY HAI_PIDS HAI_TMP_SIZE HAI_RUNTIME HAI_USER HAI_PREFIX \
      HAI_IMAGE HAI_CLAUDE_CONFIG HAI_GEMINI_CONFIG AGY_ADC_AUTH \
      HAI_SCOPE HAI_TRIPWIRE XDG_STATE_HOME \
      ANTHROPIC_API_KEY GEMINI_API_KEY

# shellcheck source=shellkit-hardened-ai.sh
source "$HERE/shellkit-hardened-ai.sh"

PROJECT="$TMP/project"
mkdir -p "$PROJECT/.git" "$PROJECT/sub/dir"
touch "$PROJECT/.git/config"
PROJECT="$(cd "$PROJECT" && pwd -P)"

pass=0 fail=0

ok()   { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
fail() { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; }

# build <agent> [shell_mode] -> fills ARGS (one string, space-joined)
build() {
  local -a _HAI_ARGS
  _hai_build_args "$1" "${2:-0}" "${@:3}" || return 1
  ARGS=" ${_HAI_ARGS[*]} "
}

has()    { [[ "$ARGS" == *" $2 "* ]] && ok "$1" || fail "$1 (missing: $2)"; }
hasnt()  { [[ "$ARGS" != *" $2 "* ]] && ok "$1" || fail "$1 (unexpected: $2)"; }

echo "hardening defaults"
cd "$PROJECT/sub/dir"
build claude
has   "removes the container on exit"  "--rm"
has   "never pulls from a registry"    "--pull=never"
has   "drops all capabilities"         "--cap-drop=ALL"
has   "sets no-new-privileges"         "--security-opt=no-new-privileges"
has   "read-only root filesystem"      "--read-only"
has   "default pids limit"             "--pids-limit 1024"
has   "default memory limit"           "--memory 8g"
has   "runs as host uid:gid"           "--user $(id -u):$(id -g)"
hasnt "no network flag by default"     "--network"
hasnt "no runtime flag by default"     "--runtime"
has   "uses local image"               "hardened-ai/claude:latest"

echo "project mounts"
has   "mounts project root at its host path" "-v $PROJECT:$PROJECT"
has   "workdir is the current directory"     "-w $PROJECT/sub/dir"
has   "git hooks are read-only"  "-v $PROJECT/.git/hooks:$PROJECT/.git/hooks:ro"
has   "git config is read-only"  "-v $PROJECT/.git/config:$PROJECT/.git/config:ro"
has   ".git is its own mount (can't be swapped out)"  "-v $PROJECT/.git:$PROJECT/.git"
[[ -d "$PROJECT/.git/hooks" ]] && ok "creates .git/hooks if missing" || fail "creates .git/hooks if missing"

echo "git identity"
has   "forwards author name"   "GIT_AUTHOR_NAME=Test User"
has   "forwards author email"  "GIT_AUTHOR_EMAIL=test@example.com"

echo "agent config"
has   "mounts claude config dir"  "-v $HOME/.claude:/home/agent/.claude"
[[ -d "$HOME/.claude" ]] && ok "creates claude config dir" || fail "creates claude config dir"

echo "secrets forwarded by name only"
ANTHROPIC_API_KEY=sk-secret-value build claude
has   "forwards ANTHROPIC_API_KEY by name"  "-e ANTHROPIC_API_KEY"
[[ "$ARGS" != *sk-secret-value* ]] && ok "secret value not in args" || fail "secret value not in args"
build claude
hasnt "unset key is not forwarded"  "ANTHROPIC_API_KEY"

echo "opt-ins"
HAI_NETWORK=none HAI_RUNTIME=runsc HAI_MEMORY=2g HAI_PIDS=64 build claude
has   "HAI_NETWORK"  "--network none"
has   "HAI_RUNTIME"  "--runtime runsc"
has   "HAI_MEMORY"   "--memory 2g"
has   "HAI_PIDS"     "--pids-limit 64"

HAI_GIT_CONFIG_RW=1 build claude
hasnt "HAI_GIT_CONFIG_RW skips ro git config" "-v $PROJECT/.git/config:$PROJECT/.git/config:ro"

echo '{}' > "$HOME/.claude/settings.json"
HAI_LOCK_SETTINGS=1 build claude
has   "HAI_LOCK_SETTINGS mounts settings ro" \
      "-v $HOME/.claude/settings.json:/home/agent/.claude/settings.json:ro"

HAI_IMAGE=hardened-ai/claude-node build claude
has   "HAI_IMAGE overrides image"  "hardened-ai/claude-node"

echo "modes and agents"
build claude 1
has   "shell mode runs bash"  "bash"
build antigravity 0 --foo
has   "antigravity runs agy with args"  "hardened-ai/antigravity:latest agy --foo"
has   "mounts gemini config dir"        "-v $HOME/.gemini:/home/agent/.gemini"

echo "guards"
if build nosuchagent 2>/dev/null; then fail "rejects unknown agent"; else ok "rejects unknown agent"; fi

cd "$HOME"
if build claude 2>/dev/null; then fail "refuses \$HOME as project"; else ok "refuses \$HOME as project"; fi
if HAI_ALLOW_BROAD=1 build claude 2>/dev/null; then ok "HAI_ALLOW_BROAD overrides guard"; else fail "HAI_ALLOW_BROAD overrides guard"; fi

# A stub docker records whether it ran; without it, _hai_run would fail for
# lack of Docker and the .noai tests would pass vacuously.
docker() { RAN=1; }
touch "$PROJECT/.noai"
cd "$PROJECT"
RAN=0; _hai_run claude 0 2>/dev/null
[[ $RAN == 0 ]] && ok ".noai disables agents" || fail ".noai disables agents"
rm "$PROJECT/.noai"
RAN=0; HAI_TRIPWIRE=0 _hai_run claude 0 2>/dev/null
[[ $RAN == 1 ]] && ok "runs docker when there is no .noai" || fail "runs docker when there is no .noai"
unset -f docker

echo "core.hooksPath (D6)"
cd "$PROJECT"
gcfg() { git config --file "$PROJECT/.git/config" "$@"; }

gcfg core.hooksPath .githooks
build claude
has   "relative hooksPath is read-only"  "-v $PROJECT/.githooks:$PROJECT/.githooks:ro"
[[ -d "$PROJECT/.githooks" ]] && ok "creates missing hooksPath dir" || fail "creates missing hooksPath dir"

gcfg core.hooksPath .husky/_
build claude
has   "husky v9 protects all of .husky/"  "-v $PROJECT/.husky:$PROJECT/.husky:ro"
hasnt "husky: not just .husky/_"          "-v $PROJECT/.husky/_:$PROJECT/.husky/_:ro"

gcfg core.hooksPath "$TMP/outside-hooks"
build claude
[[ "$ARGS" != *"$TMP/outside-hooks"* ]] && ok "hooksPath outside the repo is ignored" || fail "hooksPath outside the repo is ignored"

gcfg core.hooksPath .git/hooks
build claude
n="$(grep -o -- "-v $PROJECT/.git/hooks:" <<<"$ARGS" | wc -l | tr -d ' ')"
[[ "$n" == 1 ]] && ok "hooksPath = .git/hooks is not mounted twice" || fail "hooksPath = .git/hooks is not mounted twice ($n mounts)"

gcfg --unset core.hooksPath
git config --global core.hooksPath .globalhooks
build claude
has   "falls back to global hooksPath"  "-v $PROJECT/.globalhooks:$PROJECT/.globalhooks:ro"
git config --global --unset core.hooksPath

echo "symlinked git paths are refused (D6)"
rm -rf "$PROJECT/.githooks"; ln -s /etc "$PROJECT/.githooks"
gcfg core.hooksPath .githooks
if build claude 2>/dev/null; then fail "refuses symlinked hooksPath"; else ok "refuses symlinked hooksPath"; fi
rm "$PROJECT/.githooks"; gcfg --unset core.hooksPath

mv "$PROJECT/.git/hooks" "$PROJECT/.git/hooks.real"; ln -s /etc "$PROJECT/.git/hooks"
if build claude 2>/dev/null; then fail "refuses symlinked .git/hooks"; else ok "refuses symlinked .git/hooks"; fi
HAI_GIT_CONFIG_RW=1 build claude 2>/dev/null && ok "HAI_GIT_CONFIG_RW=1 skips the symlink check" || fail "HAI_GIT_CONFIG_RW=1 skips the symlink check"
rm "$PROJECT/.git/hooks"; mv "$PROJECT/.git/hooks.real" "$PROJECT/.git/hooks"

echo ".noai above the working directory (D13)"
docker() { RAN=1; }
touch "$PROJECT/.noai"
cd "$PROJECT/sub/dir"
RAN=0; _hai_run claude 0 2>/dev/null
[[ $RAN == 0 ]] && ok ".noai at the root blocks a subdirectory launch" || fail ".noai at the root blocks a subdirectory launch"
rm "$PROJECT/.noai"
unset -f docker

echo "agent state scopes (D17)"
key() { printf '%s' "$1" | sed 's/[^A-Za-z0-9]/-/g'; }
ST="$HOME/.local/state/hardened-ai/claude"
C=/home/agent/.claude
cd "$PROJECT/sub/dir"

build claude
PS="$ST/project/$(key "$PROJECT")"
has   "per-project transcripts"     "-v $PS/projects:$C/projects"
has   "per-project prompt history"  "-v $PS/history.jsonl:$C/history.jsonl"
has   "per-project file history"    "-v $PS/file-history:$C/file-history"
[[ -f "$PS/history.jsonl" && -f "$HOME/.claude/history.jsonl" ]] && ok "pre-creates history.jsonl at both ends" || fail "pre-creates history.jsonl at both ends"
[[ "$ARGS" != *"/memory:"* ]] && ok "default scope adds no shared memory mount" || fail "default scope adds no shared memory mount"
[[ "$PS" != "$HOME/.claude/"* ]] && ok "store is outside the config dir" || fail "store is outside the config dir"

XDG_STATE_HOME="$TMP/xdg" build claude
has   "honours XDG_STATE_HOME"  "-v $TMP/xdg/hardened-ai/claude/project/$(key "$PROJECT")/projects:$C/projects"

HAI_SCOPE=work build claude
NS="$ST/named/work"
has   "named scope transcripts"           "-v $NS/projects:$C/projects"
has   "named memory at the cwd key"       "-v $NS/memory:$C/projects/$(key "$PROJECT/sub/dir")/memory"
has   "named memory at the repo-root key" "-v $NS/memory:$C/projects/$(key "$PROJECT")/memory"

OTHER="$TMP/other"; mkdir -p "$OTHER/.git"; touch "$OTHER/.git/config"; OTHER="$(cd "$OTHER" && pwd -P)"
cd "$OTHER"
HAI_SCOPE=work build claude
has   "a second repo shares the named memory" "-v $NS/memory:$C/projects/$(key "$OTHER")/memory"
cd "$PROJECT"

HAI_SCOPE=global build claude
hasnt "global scope uses the real config dir only" "-v $PS/projects:$C/projects"
[[ "$ARGS" != *"/.local/state/hardened-ai/"* ]] && ok "global scope mounts no store" || fail "global scope mounts no store"

for bad in ../x .hidden 'a b' 'a/b'; do
  if HAI_SCOPE="$bad" build claude 2>/dev/null; then fail "rejects scope name '$bad'"; else ok "rejects scope name '$bad'"; fi
done

[[ "$(hai scopes)" == *"claude/named/work"* ]] && ok "hai scopes lists named scopes" || fail "hai scopes lists named scopes"

build antigravity
[[ "$ARGS" != *"/.local/state/hardened-ai/"* ]] && ok "antigravity is not scoped (layout unknown)" || fail "antigravity is not scoped (layout unknown)"

echo "post-session tripwire (D16)"
TW="$TMP/tw"; mkdir -p "$TW/.git/modules/lib" "$TW/src"
echo "[core]" > "$TW/.git/config"; echo "[core]" > "$TW/.git/modules/lib/config"
TW="$(cd "$TW" && pwd -P)"
sleep 3   # older than the tripwire's 2-second marker backdate
cd "$TW/src"

tw() { OUT="$(_hai_run claude 0 2>&1)"; RC=$?; }
docker() { echo edit >> "$TW/src/file.txt"; echo x > "$TW/.git/ORIG_HEAD"; mkdir -p "$TW/.git/logs"; echo y >> "$TW/.git/logs/HEAD"; }
tw
[[ "$OUT" != *WARNING* ]] && ok "quiet for source edits and normal git activity" || fail "quiet for source edits and normal git activity"

docker() { mkdir -p "$TW/src/evil/.git"; return 3; }
tw
[[ "$OUT" == *"$TW/src/evil/.git"* ]] && ok "reports a nested .git" || fail "reports a nested .git"
[[ $RC == 3 ]] && ok "returns the agent's exit status" || fail "returns the agent's exit status (got $RC)"
rm -rf "$TW/src/evil"

docker() { mkdir -p "$TW/bare/objects" "$TW/bare/refs"; echo "ref: refs/heads/main" > "$TW/bare/HEAD"; }
tw
[[ "$OUT" == *"$TW/bare/HEAD"* ]] && ok "reports a bare repository" || fail "reports a bare repository"
rm -rf "$TW/bare"

docker() { echo "  fsmonitor = x" >> "$TW/.git/modules/lib/config"; }
tw
[[ "$OUT" == *"$TW/.git/modules/lib/config"* ]] && ok "reports submodule config changes" || fail "reports submodule config changes"

docker() { echo "pre-commit: {}" > "$TW/lefthook-local.yml"; echo "repos: []" > "$TW/.pre-commit-config.yaml"; }
tw
[[ "$OUT" == *lefthook-local.yml* && "$OUT" == *.pre-commit-config.yaml* ]] && ok "reports hook-manager configs" || fail "reports hook-manager configs"
rm -f "$TW/lefthook-local.yml" "$TW/.pre-commit-config.yaml"

docker() { mkdir -p "$TW/old/.git"; touch -t 202001010000 "$TW/old/.git" "$TW/old"; }
tw
[[ "$OUT" == *"$TW/old/.git"* ]] && ok "catches backdated files (ctime)" || fail "catches backdated files (ctime)"
rm -rf "$TW/old"

docker() { mkdir -p "$TW/off/.git"; }
OUT="$(HAI_TRIPWIRE=0 _hai_run claude 0 2>&1)"
[[ "$OUT" != *WARNING* ]] && ok "HAI_TRIPWIRE=0 turns it off" || fail "HAI_TRIPWIRE=0 turns it off"
rm -rf "$TW/off"
unset -f docker

echo
echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
