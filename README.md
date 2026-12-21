# hardened-ai

Run AI coding agents (Claude Code, Antigravity CLI and others) in hardened containers that all work the same way. Each agent can change the repo you start it in and nothing else on your machine.

- **Same shape for every agent:** each image is a shared base plus one native binary. No Node, no package managers at runtime.
- **Hardened by default, without friction:**
  - Read-only root filesystem, no capabilities, no privilege escalation, your own UID, resource limits.
  - `.git/hooks`, `.git/config` and `core.hooksPath` read-only; `.git` can't be swapped out.
  - A warning after each session if the agent planted or changed git metadata the host might execute.
  - Local-only images, never pulled from a registry.
- **Opt-in for more:** network isolation, locked agent settings, writable git config.

See [docs/architecture.md](docs/architecture.md) for diagrams and [docs/hardening.md](docs/hardening.md) for every decision, why it was made and what it costs.

## Quick start

```bash
git clone <this repo> ~/dev/github.com/<you>/hardened-ai
cd ~/dev/github.com/<you>/hardened-ai
make                 # builds hardened-ai/base, /claude, /antigravity

# in ~/.bashrc or ~/.zshrc (HAI_REPO defaults to this file's directory)
source ~/dev/github.com/<you>/hardened-ai/shellkit-hardened-ai.sh
```

Then, from inside any repo:

```bash
claude                  # Claude Code
agy                     # Antigravity CLI
hai explain claude      # show the exact docker command
hai shell claude        # bash in the same hardened container
claude --update         # rebuild when a new release ships (or: hai update)
make sizes              # image sizes
HAI_SCOPE=work claude   # share memory and history with other projects in scope "work"
hai scopes              # list named scopes
```

## Knobs

| Variable | Default | Effect |
|---|---|---|
| `HAI_NETWORK` | default bridge | `none` or a named network (D11) |
| `HAI_LOCK_SETTINGS` | `0` | mount agent settings, hooks and MCP config read-only (D8) |
| `HAI_GIT_CONFIG_RW` | `0` | turn off git protection: writable `.git/hooks`, `.git/config` and `core.hooksPath` (D6) |
| `HAI_ALLOW_BROAD` | `0` | allow `$HOME` or `/` as the project root (D5) |
| `HAI_SCOPE` | per project | agent state scope: a name shares memory and history across projects; `global` shares everything (D17) |
| `HAI_TRIPWIRE` | `1` | warn after each session about new or changed git metadata (D16) |
| `HAI_MEMORY` / `HAI_PIDS` / `HAI_TMP_SIZE` | `8g` / `1024` / `2g` | resource limits (D4) |
| `HAI_USER` | your `uid:gid` | container user; `0:0` for rootless Docker on Linux (D15) |
| `HAI_RUNTIME` | default runtime | e.g. `runsc` for gVisor on Linux (D15) |
| `HAI_IMAGE` | `hardened-ai/<agent>:latest` | run a variant image, such as one with Node |
| `HAI_PREFIX` | `hardened-ai` | local image prefix |
| `HAI_CLAUDE_CONFIG` / `HAI_GEMINI_CONFIG` | `~/.claude` / `~/.gemini` | host config directories |

## Platforms

Linux and macOS, with Docker Engine, OrbStack or Docker Desktop. The wrapper and images are the same on both; the security boundary isn't:

| | macOS (OrbStack / Docker Desktop) | Linux (Docker Engine) |
|---|---|---|
| Kernel | Inside a Linux VM; an escape stays in the VM | Host kernel; an escape reaches the host. Opt in to gVisor with `HAI_RUNTIME=runsc` |
| Memory | OrbStack: dynamic. Docker Desktop: capped by the VM size | Dynamic; `--memory` is a cgroup ceiling |
| Reaching the host from a container | `host.docker.internal`, `*.orb.local` | Bridge gateway (`172.17.0.1`); host services on `0.0.0.0` are reachable |
| Daemon | Runs inside the VM | Rootful by default; rootless recommended, with `HAI_USER=0:0` |
| File ownership in the repo | Mapped to your user | Your UID with `--user` (rootful), or `HAI_USER=0:0` (rootless) |

## Agents

| Agent | Command | Binary source | Auth in a container |
|---|---|---|---|
| Claude Code | `claude` | npm platform package (native Bun binary) | `/login` paste-code flow, or `ANTHROPIC_API_KEY` |
| Antigravity CLI | `agy` | `antigravity.google/cli/install.sh` | `agy login --no-browser`, `GEMINI_API_KEY` (plus `"modelProvider": "gemini"` in settings), or ADC with `AGY_ADC_AUTH=true` |

Adding another: [docs/adding-an-agent.md](docs/adding-an-agent.md).

## Status and open questions

The Claude image pattern has been tested by building and using it (from the `claude-code-contained` fork). These parts are written but **not yet run**:

- **Antigravity image:** the installer script's contents and output are undocumented. The build checks that `agy --version` works after copying the binary out of the installer's output. If `agy` depends on files next to it, the fetch stage needs to copy them too.
- **Antigravity login:** the docs say credentials go in the OS keyring (Secret Service/dbus), and a container has no keyring. If `agy login --no-browser` can't save its credentials, use the API-key or ADC path.
- **Read-only filesystem plus nested mounts:** this relies on Docker mounting the `$HOME` tmpfs before the config-dir bind mount inside it. Docker sorts mounts by path depth, so it should work, but it hasn't been checked on Docker Engine or OrbStack.
- **Local base image:** `FROM ${BASE_IMAGE}` expects a local `hardened-ai/base`. That works with the default `docker` buildx driver, but not with a `docker-container` builder.

## Migrating from claude-code-contained

- **Image:** replace the `claude` function and the `ghcr.io/meal/claude-code-cli:latest` image with this repo's wrapper and `hardened-ai/claude`.
- **State:** the old image kept every project's transcripts and memory in `~/.claude/projects/-app/`. Scoped sessions don't see `~/.claude/projects` at all (D17). To carry memory into a named scope:

  ```bash
  ST=~/.local/state/hardened-ai/claude
  mkdir -p "$ST/named/work/memory"
  cp -Rn ~/.claude/projects/-app/memory/. "$ST/named/work/memory/"
  ```

  To make an old session resumable in a project, copy its `<id>.jsonl` file (and its `<id>/` directory, if present) into `$ST/project/<encoded repo root>/projects/<encoded start dir>/`. The encoding replaces every non-alphanumeric character with `-`. Run `hai explain claude` from the project to see the exact store path. The transcript still refers to `/app/...` paths, which Claude corrects once it uses its tools.
