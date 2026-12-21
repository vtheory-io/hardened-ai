# shellcheck shell=bash
# ----------------------------------------------------------------------------
# shellkit-hardened-ai.sh – run AI coding agents in hardened containers
# ----------------------------------------------------------------------------
# Source from ~/.bashrc or ~/.zshrc:
#
#   source /path/to/hardened-ai/shellkit-hardened-ai.sh
#
# Provides:
#   claude [args]          Claude Code in hardened-ai/claude
#   agy [args]             Antigravity CLI in hardened-ai/antigravity
#   hai <agent> [args]     any agent by name
#   hai shell <agent>      bash in that agent's container, same hardening
#   hai update [agent]     rebuild images (also: claude --update)
#   hai explain <agent>    print the docker command instead of running it
#
# Defaults are the zero-friction hardened set. Opt-ins (see docs/hardening.md):
#   HAI_NETWORK=none|<name>   docker network (default: docker's default bridge)
#   HAI_LOCK_SETTINGS=1       mount agent settings/hooks files read-only
#   HAI_GIT_CONFIG_RW=1       allow writes to .git/hooks and .git/config
#   HAI_ALLOW_BROAD=1         allow running with $HOME or / as the project root
#   HAI_TRIPWIRE=0            skip the post-session git metadata check (D16)
#   HAI_MEMORY=8g HAI_PIDS=1024 HAI_TMP_SIZE=2g   resource limits
#   HAI_RUNTIME=runsc         alternative OCI runtime, e.g. gVisor (Linux)
#   HAI_USER=0:0              container user; 0:0 for rootless Docker (Linux)
#   HAI_PREFIX=hardened-ai    local image prefix
#   HAI_IMAGE=<image>         run a variant image, e.g. hardened-ai/claude-node
#   HAI_REPO=<path>           this repo, for `hai update` (default: where this file lives)
#   HAI_SCOPE=<name>|global   agent state scope (D17): unset = per project;
#                             <name> = shared by every project using that name,
#                             memory included; global = all of ~/.claude, unscoped
# ----------------------------------------------------------------------------

# Default HAI_REPO: the directory this file was sourced from (bash or zsh).
if [[ -z "${HAI_REPO:-}" ]]; then
  if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
    HAI_REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
  elif [[ -n "${ZSH_VERSION:-}" ]]; then
    eval 'HAI_REPO="$(cd "$(dirname "${(%):-%x}")" && pwd -P)"'
  fi
fi

# --- agent table ------------------------------------------------------------
# Each agent defines: command, host config dir, container config dir, env vars
# forwarded by name, and config files (relative to the config dir) that
# HAI_LOCK_SETTINGS mounts read-only.

_hai_spec() {
  # usage: _hai_spec <agent> <field>
  case "$1:$2" in
    claude:cmd)        echo claude ;;
    claude:config)     echo "${HAI_CLAUDE_CONFIG:-$HOME/.claude}" ;;
    claude:mount)      echo /home/agent/.claude ;;
    claude:env)        echo ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL \
                            ANTHROPIC_MODEL ANTHROPIC_DEFAULT_SONNET_MODEL \
                            ANTHROPIC_DEFAULT_OPUS_MODEL ANTHROPIC_DEFAULT_HAIKU_MODEL \
                            CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS \
                            CLAUDE_CODE_SKIP_FAST_MODE_ORG_CHECK ;;
    claude:lock)       echo settings.json ;;
    # Per-scope state (D17), relative to the config dir. *.jsonl entries are files.
    claude:state)      echo projects history.jsonl file-history todos plans \
                            shell-snapshots session-env debug ;;

    antigravity:cmd)   echo agy ;;
    antigravity:config) echo "${HAI_GEMINI_CONFIG:-$HOME/.gemini}" ;;
    antigravity:mount) echo /home/agent/.gemini ;;
    antigravity:env)   echo GEMINI_API_KEY GOOGLE_GEMINI_BASE_URL AGY_ADC_AUTH \
                            GOOGLE_CLOUD_QUOTA_PROJECT GOOGLE_CLOUD_LOCATION ;;
    antigravity:lock)  echo antigravity-cli/settings.json config/hooks.json config/mcp_config.json ;;

    *) return 1 ;;
  esac
}

_hai_agents() { echo claude antigravity; }

# Walk up from $PWD to the nearest directory containing .git, without running
# git on the host (a repo's own git config is not trusted).
_hai_project_root() {
  local d
  d="$(pwd -P)"
  while [[ "$d" != "/" ]]; do
    if [[ -e "$d/.git" ]]; then
      printf '%s\n' "$d"
      return 0
    fi
    d="$(dirname "$d")"
  done
  pwd -P
}

# Refuse if .noai exists in $PWD or any directory up to the project root (D13).
_hai_noai_check() {
  local root="$1" d
  d="$(pwd -P)"
  while :; do
    if [[ -e "$d/.noai" ]]; then
      echo "hai: AI tools disabled here ($d/.noai)" >&2
      return 1
    fi
    [[ "$d" == "$root" || "$d" == "/" ]] && return 0
    d="$(dirname "$d")"
  done
}

_hai_refuse() {
  echo "hai: $1" >&2
  echo "hai: refusing to run; inspect it, or set HAI_GIT_CONFIG_RW=1 to skip git protection" >&2
  return 1
}

# Mount an existing path read-only at the same location. Symlinks are refused:
# the mount source would follow them, possibly to a host path outside the repo.
_hai_ro() {
  local p="$1"
  [[ -L "$p" ]] && { _hai_refuse "'$p' is a symlink"; return 1; }
  [[ -e "$p" ]] && _HAI_ARGS+=(-v "$p:$p:ro")
  return 0
}

# core.hooksPath from the repo config, else the global config, as an absolute
# path. Read with --file from / so no repository config is loaded or executed.
_hai_hooks_path() {
  local root="$1" hp
  hp="$(cd / && git config --file "$root/.git/config" --get core.hooksPath 2>/dev/null)"
  [[ -z "$hp" ]] && hp="$(cd / && git config --global --get core.hooksPath 2>/dev/null)"
  [[ -z "$hp" ]] && return 0
  case "$hp" in
    "~/"*) hp="$HOME/${hp#"~/"}" ;;
    /*) ;;
    *) hp="$root/$hp" ;;   # relative paths resolve against the worktree root
  esac
  printf '%s\n' "$hp"
}

# D6: keep the host-executed parts of git out of the agent's reach.
_hai_protect_git() {
  local root="$1" git="$1/.git" hp
  [[ -e "$git" || -L "$git" ]] || return 0
  [[ -L "$git" ]] && { _hai_refuse "'$git' is a symlink"; return 1; }
  # A .git file (worktree or submodule checkout) points at a git dir that is
  # not mounted, so there is nothing writable to protect.
  [[ -d "$git" ]] || return 0

  # .git as its own mount: a mount point cannot be renamed or removed, so the
  # agent cannot swap in a replacement .git with its own config and hooks.
  _HAI_ARGS+=(-v "$git:$git")

  mkdir -p "$git/hooks"
  _hai_ro "$git/hooks" || return 1
  _hai_ro "$git/config" || return 1

  # core.hooksPath inside the working tree (husky, custom .githooks dirs).
  hp="$(_hai_hooks_path "$root")"
  [[ -n "$hp" ]] || return 0
  case "$hp" in "$root"/*) ;; *) return 0 ;; esac   # outside the repo: not mounted
  if [[ ! -e "$hp" && ! -L "$hp" ]]; then
    case "/$hp/" in */../*) _hai_refuse "core.hooksPath '$hp' does not exist"; return 1 ;; esac
    mkdir -p "$hp"   # otherwise the agent could create it and fill it with hooks
  fi
  [[ -L "$hp" ]] && { _hai_refuse "core.hooksPath '$hp' is a symlink"; return 1; }
  hp="$(cd "$hp" && pwd -P)"
  case "$hp" in "$root"/*) ;; *) return 0 ;; esac
  # husky v9 sets hooksPath to .husky/_, whose runner sources the hook scripts
  # in .husky/ itself, so protect the parent.
  [[ "${hp##*/}" == "_" && "${hp%/_}" != "$root" ]] && hp="${hp%/_}"
  [[ "$hp" == "$git/hooks" || "$hp" == "$git" ]] && return 0
  _hai_ro "$hp"
}

# D16: after the session, report git metadata the agent created or changed that
# the host could execute: nested or bare repositories (a shell prompt running
# `git status` there runs core.fsmonitor), submodule/worktree configs and hooks
# inside .git, and hook-manager configs. Uses ctime, which cannot be backdated.
_hai_tripwire() {
  local root="$1" marker="$2" f d
  local -a hits=()
  while IFS= read -r f; do
    case "$f" in
      "$root/.git") continue ;;
      */HEAD)
        case "$f" in "$root/.git/"*) continue ;; esac
        d="${f%/HEAD}"
        [[ -d "$d/objects" && -d "$d/refs" ]] || continue
        ;;
    esac
    hits+=("$f")
  done < <(find "$root" \
      \( -path "$root/.git/objects" -o -path "$root/.git/lfs" \) -prune -o \
      -cnewer "$marker" \( \
        -name .git -o -name HEAD \
        -o \( -path "$root/.git/*" \( -name config -o -name config.worktree -o -path '*/hooks/*' \) \) \
        -o -name '.pre-commit-config.y*ml' -o -name '*lefthook*.y*ml' \
      \) -print 2>/dev/null)

  (( ${#hits[@]} )) || return 0
  {
    echo
    echo "hai: WARNING: this session created or changed git metadata your host may execute:"
    printf '  %s\n' "${hits[@]}"
    echo "hai: review these before running git (or a git-aware prompt) in those directories:"
    echo "hai: look for hooks, core.fsmonitor, core.pager, diff.external and hook-manager commands."
  } >&2
}

# Encode a path the way Claude Code names its per-project state directories.
_hai_key() { printf '%s' "$1" | sed 's/[^A-Za-z0-9]/-/g'; }

_hai_state_home() { printf '%s\n' "${XDG_STATE_HOME:-$HOME/.local/state}/hardened-ai"; }

# D17: mount the agent's history-like state from a per-scope store outside the
# config dir, over the shared config mount. A session then sees only its own
# scope's transcripts, prompt history and memory. The store must live outside
# the config dir, or other scopes would be reachable through the parent mount.
_hai_scope_state() {
  local agent="$1" config="$2" mount="$3" root="$4" cwd="$5"
  local state sdir f k
  state="$(_hai_spec "$agent" state 2>/dev/null)"
  [[ -n "$state" && "${HAI_SCOPE:-}" != global ]] || return 0

  if [[ -n "${HAI_SCOPE:-}" ]]; then
    [[ "$HAI_SCOPE" =~ ^[A-Za-z0-9._-]+$ && "$HAI_SCOPE" != .* ]] || {
      echo "hai: HAI_SCOPE may only contain letters, digits, '.', '_' and '-'" >&2
      return 1
    }
    sdir="$(_hai_state_home)/$agent/named/$HAI_SCOPE"
  else
    sdir="$(_hai_state_home)/$agent/project/$(_hai_key "$root")"
  fi

  for f in $state; do
    # Create both ends first: Docker would otherwise create missing mount
    # points as directories, owned by root on Linux.
    if [[ "$f" == *.jsonl ]]; then
      mkdir -p "$sdir"; touch "$sdir/$f" "$config/$f"
    else
      mkdir -p "$sdir/$f" "$config/$f"
    fi
    _HAI_ARGS+=(-v "$sdir/$f:$mount/$f")
  done

  # Named scopes share one memory directory across all their projects. Claude
  # keys memory by project path, so mount it at the key for the working
  # directory and, if different, for the repo root.
  if [[ -n "${HAI_SCOPE:-}" ]]; then
    local kcwd kroot
    kcwd="$(_hai_key "$cwd")"
    kroot="$(_hai_key "$root")"
    mkdir -p "$sdir/memory"
    for k in "$kcwd" "$kroot"; do
      mkdir -p "$sdir/projects/$k/memory"
      _HAI_ARGS+=(-v "$sdir/memory:$mount/projects/$k/memory")
      [[ "$kcwd" == "$kroot" ]] && break
    done
  fi
  return 0
}

# Build the `docker run` argument list into the global array _HAI_ARGS.
_hai_build_args() {
  local agent="$1" shell_mode="$2"
  shift 2

  local prefix="${HAI_PREFIX:-hardened-ai}"
  local image="${HAI_IMAGE:-$prefix/$agent:latest}"
  local home=/home/agent
  local cmd config mount root cwd v f

  cmd="$(_hai_spec "$agent" cmd)" || { echo "hai: unknown agent '$agent' (known: $(_hai_agents))" >&2; return 1; }
  config="$(_hai_spec "$agent" config)"
  mount="$(_hai_spec "$agent" mount)"
  root="$(_hai_project_root)"
  cwd="$(pwd -P)"

  # Blast-radius guard: never mount the whole home directory or filesystem.
  if [[ "${HAI_ALLOW_BROAD:-0}" != 1 ]] && { [[ "$root" == "/" ]] || [[ "$root" == "$(cd "$HOME" && pwd -P)" ]]; }; then
    echo "hai: refusing to mount '$root' as the project (set HAI_ALLOW_BROAD=1 to override)" >&2
    return 1
  fi

  _HAI_ARGS=(run --rm -i --pull=never)
  [[ -t 0 && -t 1 ]] && _HAI_ARGS+=(-t)

  # Hardening (D3, D4)
  _HAI_ARGS+=(
    --user "${HAI_USER:-$(id -u):$(id -g)}"
    --cap-drop=ALL
    --security-opt=no-new-privileges
    --read-only
    --tmpfs "/tmp:rw,exec,nosuid,nodev,mode=1777,size=${HAI_TMP_SIZE:-2g}"
    --tmpfs "$home:rw,exec,nosuid,nodev,mode=1777,size=${HAI_TMP_SIZE:-2g}"
    --pids-limit "${HAI_PIDS:-1024}"
    --memory "${HAI_MEMORY:-8g}"
    -e "HOME=$home"
  )
  [[ -n "${HAI_NETWORK:-}" ]] && _HAI_ARGS+=(--network "$HAI_NETWORK")
  [[ -n "${HAI_RUNTIME:-}" ]] && _HAI_ARGS+=(--runtime "$HAI_RUNTIME")

  # Project at its real host path (D5)
  _HAI_ARGS+=(-v "$root:$root" -w "$cwd")

  # Host-executed git files read-only (D6)
  if [[ "${HAI_GIT_CONFIG_RW:-0}" != 1 ]]; then
    _hai_protect_git "$root" || return 1
  fi

  # Commit identity from the host's global config (values, not files) (D7)
  local gname gemail
  gname="$(git config --global user.name 2>/dev/null)"
  gemail="$(git config --global user.email 2>/dev/null)"
  [[ -n "$gname" ]] && _HAI_ARGS+=(-e "GIT_AUTHOR_NAME=$gname" -e "GIT_COMMITTER_NAME=$gname")
  [[ -n "$gemail" ]] && _HAI_ARGS+=(-e "GIT_AUTHOR_EMAIL=$gemail" -e "GIT_COMMITTER_EMAIL=$gemail")

  # Agent config dir: writable for login, token refresh and memory (D8)
  mkdir -p "$config"
  _HAI_ARGS+=(-v "$config:$mount")
  if [[ "${HAI_LOCK_SETTINGS:-0}" == 1 ]]; then
    for f in $(_hai_spec "$agent" lock); do
      [[ -f "$config/$f" ]] && _HAI_ARGS+=(-v "$config/$f:$mount/$f:ro")
    done
  fi
  _hai_scope_state "$agent" "$config" "$mount" "$root" "$cwd" || return 1

  # Secrets forwarded by name only: values stay out of the host process list (D9)
  for v in $(_hai_spec "$agent" env); do
    [[ -n "$(printenv "$v" 2>/dev/null)" ]] && _HAI_ARGS+=(-e "$v")
  done

  # Antigravity ADC: mount only the credentials file, read-only
  if [[ "$agent" == antigravity && -n "${AGY_ADC_AUTH:-}" ]]; then
    local adc="${CLOUDSDK_CONFIG:-$HOME/.config/gcloud}/application_default_credentials.json"
    [[ -f "$adc" ]] && _HAI_ARGS+=(
      -v "$adc:$home/.config/gcloud/application_default_credentials.json:ro"
      -e "GOOGLE_APPLICATION_CREDENTIALS=$home/.config/gcloud/application_default_credentials.json"
    )
  fi

  _HAI_ARGS+=("$image")

  if [[ "$shell_mode" == 1 ]]; then
    _HAI_ARGS+=(bash)
  elif [[ "$agent" == claude ]]; then
    # Keep ~/.claude.json inside the persisted config dir, as the original
    # claude-code-contained wrapper does.
    _HAI_ARGS+=(sh -c 'ln -sf "$HOME/.claude/claude.json" "$HOME/.claude.json" 2>/dev/null; exec claude "$@"' hai "$@")
  else
    _HAI_ARGS+=("$cmd" "$@")
  fi
}

_hai_run() {
  local agent="$1" shell_mode="${2:-0}"
  shift 2
  local root marker="" rc
  root="$(_hai_project_root)"
  _hai_noai_check "$root" || return 1

  local -a _HAI_ARGS
  _hai_build_args "$agent" "$shell_mode" "$@" || return 1

  if [[ "${HAI_TRIPWIRE:-1}" == 1 ]]; then
    marker="$(mktemp "${TMPDIR:-/tmp}/hai-tripwire.XXXXXX")" || marker=""
    # File timestamps come from a coarse kernel clock: a file created in the
    # same tick as the marker would not be "newer". Backdate the marker 2s.
    if [[ -n "$marker" ]]; then
      local t=$(( $(date +%s) - 2 )) stamp
      stamp="$(date -d "@$t" +%Y%m%d%H%M.%S 2>/dev/null || date -r "$t" +%Y%m%d%H%M.%S)"
      touch -m -t "$stamp" "$marker"
    fi
  fi
  docker "${_HAI_ARGS[@]}"
  rc=$?
  if [[ -n "$marker" ]]; then
    _hai_tripwire "$root" "$marker"
    rm -f "$marker"
  fi
  return $rc
}

hai() {
  case "${1:-}" in
    ""|-h|--help)
      echo "usage: hai <agent> [args] | hai shell <agent> | hai update [agent] | hai explain <agent> [args] | hai scopes"
      echo "agents: $(_hai_agents)"
      ;;
    scopes)
      local d
      for d in "$(_hai_state_home)"/*/named/*; do
        [[ -d "$d" ]] && printf '%s\n' "${d#"$(_hai_state_home)"/}"
      done
      ;;
    update)
      shift
      (cd "$HAI_REPO" && make "${@:-all}")
      ;;
    shell)
      shift
      [[ -n "${1:-}" ]] || { echo "usage: hai shell <agent>" >&2; return 1; }
      local agent="$1"; shift
      _hai_run "$agent" 1 "$@"
      ;;
    explain)
      shift
      local agent="$1"; shift
      local -a _HAI_ARGS
      _hai_build_args "$agent" 0 "$@" || return 1
      printf 'docker'; printf ' %q' "${_HAI_ARGS[@]}"; printf '\n'
      ;;
    *)
      local agent="$1"; shift
      _hai_run "$agent" 0 "$@"
      ;;
  esac
}

claude() {
  if [[ "${1:-}" == "--update" ]]; then hai update claude; return; fi
  _hai_run claude 0 "$@"
}

agy() {
  if [[ "${1:-}" == "--update" ]]; then hai update antigravity; return; fi
  _hai_run antigravity 0 "$@"
}
