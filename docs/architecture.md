# Architecture

hardened-ai has three parts:

1. **Images:** a shared base plus one thin image per agent, built locally (`images/`, `Makefile`).
2. **Wrapper:** a sourced shell file (`shellkit-hardened-ai.sh`) that builds a hardened `docker run` command for each agent invocation.
3. **Decisions:** documented in `docs/hardening.md` (D1–D17), which the code refers to.

## Build pipeline

Every agent follows the same pattern. A discarded fetch stage uses whatever the vendor ships (npm or an installer script) to produce one native binary, and that binary is copied onto the shared base image.

```mermaid
flowchart LR
  subgraph fetch["Fetch stages (discarded)"]
    direction TB
    npm["node:20-bookworm-slim<br/>npm install @anthropic-ai/claude-code"] --> cbin["/claude<br/>native binary"]
    inst["debian:bookworm-slim<br/>antigravity.google/cli/install.sh"] --> abin["/agy<br/>native binary"]
  end

  uv["ghcr.io/astral-sh/uv"] -->|COPY uv, uvx| base
  deb["debian:bookworm-slim"] --> base["hardened-ai/base<br/>git, python3, uv, jq, make, tini"]

  base --> cimg["hardened-ai/claude"]
  base --> aimg["hardened-ai/antigravity"]
  cbin -->|COPY --chmod=755| cimg
  abin -->|COPY --chmod=755| aimg
```

| Image | Contents | Update trigger |
|---|---|---|
| `hardened-ai/base` | debian-slim, apt tools, uv | Any `make` run (cached) |
| `hardened-ai/claude` | base + `claude` | New npm version (Makefile resolves `latest`) |
| `hardened-ai/antigravity` | base + `agy` | Daily cache bust (no version endpoint) |

## Runtime boundary

```mermaid
flowchart TB
  subgraph host["Host"]
    repo["Project root<br/>(nearest dir with .git)"]
    gitx[".git/hooks · .git/config<br/>core.hooksPath dir"]
    cfg["~/.claude or ~/.gemini<br/>(shared: credentials, settings)"]
    store["~/.local/state/hardened-ai<br/>(one scope per session)"]
    gid["git user.name / user.email"]
    subgraph vm["macOS only: Linux VM (OrbStack / Docker Desktop) · Linux: host kernel directly"]
      subgraph ctr["Container · read-only rootfs · cap-drop ALL · no-new-privileges · host UID · pids/memory limits"]
        agent["agent binary"]
        tmpfs["tmpfs: /tmp, /home/agent"]
      end
    end
  end

  agent <-->|"rw, same absolute path"| repo
  agent -.->|"ro"| gitx
  agent <-->|"rw: login, tokens, settings<br/>(settings ro if HAI_LOCK_SETTINGS=1)"| cfg
  agent <-->|"rw: transcripts, history, memory"| store
  gid -->|"env values"| agent
  agent -->|"egress (default bridge;<br/>HAI_NETWORK to restrict)"| net(("Internet"))
```

**What crosses the boundary:**

| Host resource | Container path | Mode | Decision |
|---|---|---|---|
| Project root | same absolute path | rw | D5 |
| `<root>/.git` (own mount, so it can't be replaced) | same absolute path | rw | D6 |
| `<root>/.git/hooks`, `<root>/.git/config` | same absolute path | **ro** | D6 |
| `core.hooksPath` directory inside the repo (`.husky/` for husky v9) | same absolute path | **ro** | D6 |
| `~/.claude` (credentials, `.claude.json`, settings, plugins) | `/home/agent/.claude` | rw | D8 |
| Scope store: `projects/`, `history.jsonl`, `file-history/`, `todos/`, `plans/`, `shell-snapshots/`, `session-env/`, `debug/` | over the same paths in `/home/agent/.claude` | rw | D17 |
| Named scope `memory/` | `/home/agent/.claude/projects/<key>/memory` | rw | D17 |
| `~/.gemini` | `/home/agent/.gemini` | rw | D8 |
| Settings and hook files (opt-in) | inside config dir | **ro** | D8 |
| gcloud ADC file (Antigravity, if `AGY_ADC_AUTH`) | `/home/agent/.config/gcloud/…` | **ro** | D8 |
| API keys | environment, by name | n/a | D9 |
| Git identity | `GIT_AUTHOR_*` and `GIT_COMMITTER_*` | n/a | D7 |
| Docker socket, `~/.ssh`, cloud credentials, the rest of `$HOME` | **not mounted** | n/a | D1 |

## Wrapper flow

```mermaid
flowchart TD
  start["claude · agy · hai &lt;agent&gt;"] --> upd{"--update?"}
  upd -->|yes| make["make &lt;agent&gt; in HAI_REPO"]
  upd -->|no| root["walk up for .git<br/>(no host git call)"]
  root --> noai{".noai from PWD<br/>up to root?"}
  noai -->|yes| stop["refuse"]
  noai -->|no| broad{"root is / or $HOME?"}
  broad -->|"yes, no HAI_ALLOW_BROAD"| stop
  broad -->|no| gitp{"any protected git<br/>path a symlink?"}
  gitp -->|yes| stop
  gitp -->|no| assemble["assemble docker run:<br/>hardening flags · mounts · .git own mount ·<br/>ro hooks, config, hooksPath ·<br/>git identity · env by name · opt-ins"]
  assemble --> run["docker run --pull=never hardened-ai/&lt;agent&gt;"]
  run --> trip{"tripwire: new or changed<br/>git metadata?"}
  trip -->|yes| warn["warn with the list of paths"]
  trip -->|no| done["exit with the agent's status"]
  warn --> done
```

`hai explain <agent> [args]` prints the assembled command without running it. Use it for review or debugging. `hai shell <agent>` opens bash in the same hardened container.

## Agent table

Per-agent differences live in one `case` statement, `_hai_spec`, in the wrapper:

| Field | Claude | Antigravity |
|---|---|---|
| `cmd` | `claude` | `agy` |
| `config` (host) | `~/.claude` | `~/.gemini` |
| `mount` (container) | `/home/agent/.claude` | `/home/agent/.gemini` |
| `env` (forwarded by name) | `ANTHROPIC_*`, selected `CLAUDE_CODE_*` | `GEMINI_API_KEY`, `GOOGLE_GEMINI_BASE_URL`, `AGY_ADC_AUTH`, `GOOGLE_CLOUD_*` |
| `lock` (ro with `HAI_LOCK_SETTINGS=1`) | `settings.json` | `antigravity-cli/settings.json`, `config/hooks.json`, `config/mcp_config.json` |
| `state` (per-scope, D17) | `projects`, `history.jsonl`, `file-history`, `todos`, `plans`, `shell-snapshots`, `session-env`, `debug` | none yet (layout undocumented) |

Adding an agent means adding one image directory, one Makefile target and one block in this table. See `docs/adding-an-agent.md`.
