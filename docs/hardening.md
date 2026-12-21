# Hardening decisions

Each decision records what we do, why, what it costs in day-to-day use, and how to opt out or go further. Decisions are numbered so the wrapper and Dockerfiles can refer to them.

**Guiding rule:** adoption favours zero friction. Hardening that nobody notices is on by default. Hardening that changes how people work is an opt-in.

## D1 – Threat model: limit the blast radius, don't build a jail

**In scope (defended by default):**

- **An agent that runs amok:** a mistaken `rm -rf`, a wrong `git reset --hard`, overwriting files outside the project.
- **Damage to the host:** the agent changing anything on the machine beyond the project and its own config directory.
- **Code that runs later on the host:** files the agent writes inside the repo that the host then executes on its own (git hooks, git config).
- **Image substitution:** a registry image silently replacing a local build.

**Out of scope by default (opt-in mitigations exist):**

- **Data exfiltration:** a prompt-injected agent sending repo contents or tokens over the network. See D11.
- **Persistence through agent config:** a compromised session planting hooks, permission rules or memory that later sessions pick up. See D8.

**Accepted:**

- **Everything inside the repo is fair game.** The agent can write any file in the repo, and that's the point of a coding agent. Git history protects what has been pushed. Destroying `.git` locally loses only unpushed work. The container has no push credentials.
- **Shared kernel.** A container shares the kernel it runs on.
  - **macOS:** OrbStack and Docker Desktop run containers inside a Linux VM, so a container escape lands in the VM, not in macOS.
  - **Linux:** there is no VM. Containers share the host kernel, so a kernel-level escape compromises the host. If that matters, use gVisor (`HAI_RUNTIME=runsc`), which intercepts system calls in user space, and run the Docker daemon rootless (see D15).

## D2 – Binary-only images

**Decision:** each agent image is `hardened-ai/base` plus one agent binary. Package managers such as npm or an installer script run only in a discarded fetch stage.

**Why:**

- **Smaller image:** measured on Claude Code, content size dropped from 817 MB to 254 MB and disk usage from 2.5 GB to 887 MB.
- **Smaller attack surface:** no Node.js, no `node_modules`, no npm cache in the final image.
- **One pattern for every agent:** it works for any vendor that ships a native binary.

**Friction:** none for Claude Code or Antigravity, which never need Node. Projects that need Node, such as JS/TS work or MCP servers started with `npx`, need an add-on image (see `docs/adding-an-agent.md`).

## D3 – Unprivileged process

**Decision:** `--user $(id -u):$(id -g)`, `--cap-drop=ALL` and `--security-opt=no-new-privileges`.

**Why:**

- **File ownership:** files the agent writes are owned by the host user.
- **No capabilities:** dropping every capability removes the kernel attack surface a non-root process doesn't need.
- **No escalation:** setuid binaries can't raise privileges.

**Friction:** none. Coding agents don't need capabilities. `apt-get install` inside the container was never possible without root anyway: add tools to the image instead.

## D4 – Read-only root filesystem, tmpfs scratch, resource limits

**Decision:**

- **Read-only image:** `--read-only`.
- **Scratch space:** tmpfs mounts at `/tmp` and `$HOME` (`/home/agent`), 2 GB each.
- **Limits:** `--pids-limit 1024` and `--memory 8g`.

**Why:**

- **Nothing persists or tampers:** the agent can't modify the image or leave anything behind outside the mounts, and every run starts clean.
- **No runaway processes:** a fork bomb or runaway build can't take down the host (Linux) or the VM (macOS).

**How the limits behave:** they are cgroup ceilings, not reservations. Memory is allocated as processes ask for it, and an idle container uses almost none. Going over `--memory` triggers the out-of-memory killer inside the container. Files in the tmpfs mounts live in RAM and count toward the limit. On Docker Desktop for macOS, the VM's fixed size is also a ceiling. OrbStack and Linux size memory dynamically.

**Friction:** low. `pip install --user` and `uv` caches go to the tmpfs `$HOME` and are lost when the run ends. Override sizes with `HAI_TMP_SIZE`, `HAI_MEMORY` and `HAI_PIDS`.

## D5 – Project root mounted at its real host path

**Decision:**

- **Root detection:** the project root is the nearest ancestor of `$PWD` that contains `.git`, found by walking directories. Git is not run on the host for this, because a repo's own git config is not trusted.
- **Mount:** the root is mounted at the same absolute path, and the working directory is set to `$PWD`.
- **Guard:** the wrapper refuses a root of `$HOME` or `/` unless `HAI_ALLOW_BROAD=1` is set.

**Why:**

- **Separate state per project:** agents key their memory, session history and per-project settings by absolute path. The original wrapper mounted every project at `/app`, so all projects shared one memory and history (`projects/-app/`).
- **Matching paths:** paths in agent output match host paths, so they're clickable in the terminal and IDE.
- **Whole repo visible:** starting the agent in a subdirectory still mounts the whole repo.
- **No accidental home mount:** the guard stops someone from mounting their entire home directory by starting an agent in `~`.

**Friction:** none. Memory and history saved under the old `/app` key don't carry over. Copy or rename `~/.claude/projects/-app` to the new path key if you want to keep them.

## D6 – Host-executed git files are read-only

**Decision:** when `<root>/.git` is a directory, the wrapper:

1. **Mounts `.git` as its own read-write bind mount.** A mount point can't be renamed or removed, so the agent can't move `.git` aside and create a replacement with its own config and hooks. Without this, `mv .git .git-old && mkdir .git` would get around every other protection here.
2. **Mounts `.git/hooks` and `.git/config` read-only.**
3. **Mounts `core.hooksPath` read-only when it points inside the repo.** The value is read from the repo config, falling back to the global config. For husky v9, whose hooks path is `.husky/_` but which runs the scripts in `.husky/`, the whole `.husky/` directory is protected. If the configured directory doesn't exist yet, it's created empty first, so the agent can't create it and fill it.
4. **Refuses to run if any of these paths is a symlink.** A bind mount follows symlinks, so a symlinked `.git/hooks` could expose a host path outside the repo to the container.

`core.hooksPath` is read with `git config --file` from `/`, so no repository config is loaded or executed on the host. `HAI_GIT_CONFIG_RW=1` turns all of this off.

**Why:** these are the places where the agent could plant code that the host runs later without anyone noticing:

- **Hook scripts** (`.git/hooks/*`, or the `core.hooksPath` directory): run on the host at the next `git commit`, `checkout` or `push`.
- **`.git/config`:** `core.hooksPath` can point hooks at any writable directory, and `core.fsmonitor` runs a command on every `git status`. Git-aware shell prompts run `git status` on every `cd`.

**Friction:** near zero. Commits, branches, rebases, stashes and resets all work, because they write objects, refs and the index. Only these fail inside the container: `git config` writes, `git remote add`, hook installers (`pre-commit install`, `husky init`) and edits to husky hook scripts. Run those on the host.

**Limits:**

- **Worktrees and checkouts where `.git` is a file:** the git directory is elsewhere and isn't mounted, so there's nothing writable to protect, but git also doesn't work inside the container there.
- **Submodule git directories** (`.git/modules/*/config`, `.git/modules/*/hooks`) stay writable so submodule commands work. D16 reports changes to them.
- **Hook-manager configs in the working tree** (`.pre-commit-config.yaml`, `lefthook*.yml`) stay writable, because agents edit them legitimately. Their commands run on the host at the next commit. D16 reports changes to them. Other `package.json`-based hook configs, such as lint-staged, aren't tracked.
- **Other run-on-open files** aren't covered: `.envrc`, `.vscode/tasks.json`, `Makefile` and package scripts. direnv and VS Code workspace trust already ask before running changed files. Review diffs to files that run things before you run them.

## D7 – Commit identity passed as values

**Decision:** the wrapper reads `git config --global user.name` and `user.email` on the host and passes them as `GIT_AUTHOR_*` and `GIT_COMMITTER_*`.

**Why:** without an identity, commits inside the container fail. Mounting `~/.gitconfig` would also bring in credential helpers, include paths and host-specific settings. Passing the two values carries only what's needed.

**Friction:** none.

## D8 – Agent config directory writable; settings lock is opt-in

**Decision:**

- **Writable config dir:** each agent's config directory (`~/.claude` or `~/.gemini`) is mounted read-write. For Claude, transcripts, prompt history and memory are then replaced with per-scope copies (D17).
- **Opt-in lock:** `HAI_LOCK_SETTINGS=1` additionally mounts settings, hook and MCP config files read-only.
  - Claude: `settings.json`.
  - Antigravity: `antigravity-cli/settings.json`, `config/hooks.json` and `config/mcp_config.json`.

**Why writable:**

- **Login and token refresh:** these write credentials (Claude's `.credentials.json`, for example).
- **Agent state:** memory, session history and per-project state live there. D17 limits which of it a session can see.

**What the lock protects against:** a compromised session adding hooks, permission rules or MCP servers that every later session in every project picks up. Settings stay shared across scopes, so D17 doesn't cover this. Hooks run *inside* the container, so this is about persistence, not escaping to the host.

**Friction with the lock on:** changing settings from inside the agent fails, because a bind-mounted file can't be replaced atomically. Edit those files on the host.

## D9 – Secrets forwarded by name

**Decision:** API keys and tokens are passed as `-e NAME`, never `-e NAME=value`, and only when set and non-empty.

**Why:**

- **Out of the process list:** values stay out of the host's process list and shell history.
- **Clean environment:** empty variables don't clutter the agent's environment.

**Limit:** values are still visible to `docker inspect` on the host while the container runs. That's inherent to environment variables. Use the agent's login flow or a credentials file if that matters.

## D10 – Local image prefix and `--pull=never`

**Decision:** images are tagged `hardened-ai/<agent>` and run with `--pull=never`.

**Why:**

- **No silent substitution:** the forked repo tagged local builds as `ghcr.io/<upstream>/...:latest`, so any `docker pull` or `compose pull` would replace the local build with a third party's image.
- **Explicit failure:** with a local-only prefix and `--pull=never`, a missing image is an error, never a download.

**Friction:** none. Run `hai update` to build the images.

## D11 – Network open by default

**Decision:** containers use Docker's default bridge network. `HAI_NETWORK=none` or `HAI_NETWORK=<network>` changes it.

**Why:**

- **Agents need the internet:** they fetch docs and install packages, and so do git clones and `curl`.
- **Allowlists are high-friction:** an allowlist breaks these constantly, and it defends against exfiltration, which is out of scope by default (D1).

**Planned middle ground:** allow the internet but block local destinations: RFC1918 ranges, `169.254.169.254` (cloud metadata) and the host itself. How the host is reached differs by platform:
- **Linux:** the bridge gateway (usually `172.17.0.1`). Any host service listening on `0.0.0.0` is reachable from containers. `host.docker.internal` only exists if added with `--add-host`.
- **macOS:** `host.docker.internal`, plus `*.orb.local` on OrbStack.

The middle ground stops a compromised agent from probing LAN or host services with almost no friction. It needs a dedicated network with firewall rules, so it's tracked separately.

**Strict mode:**

- **Offline:** `HAI_NETWORK=none`, for audit or offline work.
- **Allowlist:** a user-defined `--internal` network plus an allowlisting proxy, for exfiltration resistance.

## D12 – Rebuilding the image is the update path

**Decision:** agent self-updates are off (`DISABLE_AUTOUPDATER=1` for Claude), and the binary is root-owned and read-only. `hai update` or `<agent> --update` rebuilds the images.

**Why:**

- **Reproducible:** an image corresponds to one version.
- **No unvetted code:** a running session can't swap in an unvetted binary.
- **Explicit rebuilds:** the Makefile resolves Claude's latest npm version, so a rebuild happens exactly when a release ships. Antigravity has no documented version endpoint, so its installer re-runs at most once a day.

## D13 – `.noai` opt-out

**Decision:** the wrapper refuses to start if `.noai` exists in the current directory or any directory above it up to the project root. Starting in `repo/src/` respects a `.noai` at `repo/`.

**Why:** a cheap guard for directories that must never be touched by an agent, such as client work or secrets repos. This is a convenience that relies on the wrapper being used, not a security control.

## D14 – Agents' own sandboxes are not relied on

Claude Code and Antigravity both have built-in sandboxes. Antigravity uses Linux namespaces, which its docs say are unavailable in "containers that block unprivileged user namespaces", and Docker's defaults do block them. The container is the security boundary. Built-in sandboxes are extra protection where they happen to work, never the foundation.

## D15 – Linux: daemon mode and runtime

These choices only exist on Linux, where Docker runs directly on the host.

**Rootful Docker (the default install):**

- **Docker access is root access.** Membership in the `docker` group lets you start a container that mounts `/`. That's a property of the host setup, not of this wrapper: the wrapper never mounts the socket or `/`.
- **The wrapper works unchanged.** `--user $(id -u):$(id -g)` makes repo files owned by you.

**Rootless Docker (recommended on Linux):**

- **The daemon runs as your user,** so even a full container escape only gets your user's privileges, not root's.
- **Set `HAI_USER=0:0`.** In rootless mode, UID 0 inside the container maps to *your* UID on the host. The default `--user $(id -u)` would instead map to a subordinate UID, and files the agent writes would be owned by an unfamiliar UID. The container is still unprivileged on the host: capabilities are dropped and `no-new-privileges` applies.

**gVisor (`HAI_RUNTIME=runsc`, opt-in):**

- **Stronger isolation:** system calls go to a user-space kernel, which closes most kernel-escape routes.
- **Costs:** you have to install and register `runsc` with Docker. I/O-heavy builds run slower, and occasionally a program uses a system call gVisor doesn't support.

**Podman:** the wrapper calls `docker`. Podman's Docker-compatible CLI should work with `HAI_USER=0:0` (rootless), but this hasn't been tested.

## D16 – Post-session tripwire for git metadata

**Decision:** after each session, the wrapper scans the project for git metadata created or changed during the session, and prints a warning listing what it found. It looks for:

- **Nested repositories:** a new `.git` directory or file anywhere below the root.
- **Bare repositories:** a `HEAD` file with `objects/` and `refs/` next to it.
- **Submodule and worktree git config and hooks** inside the root's `.git`.
- **Hook-manager configs:** `.pre-commit-config.y*ml` and `*lefthook*.y*ml`.

The scan uses file ctime, which programs can't backdate with `touch`. The marker it compares against is set two seconds before the session starts, because file timestamps come from a coarse kernel clock. `HAI_TRIPWIRE=0` turns the check off.

**Why:** the agent can create a git directory anywhere it can write, and git runs a repository's `core.fsmonitor`, `core.pager` or `diff.external` command when you use git there. A git-aware shell prompt does that just by `cd`-ing into the directory. The wrapper can't prevent this without blocking legitimate clones, so it makes it visible instead.

**Friction:** none for normal sessions. The scan is one `find` over the repo, skipping `.git/objects`. Sessions that legitimately clone a repo, initialize submodules or edit hook-manager configs get a warning to review.

**Limits:**

- **The scan runs only when `docker` returns.** Killing the wrapper's shell skips it. Ctrl-C inside the agent doesn't, because the agent receives it as a keypress.
- **It warns but doesn't undo anything.**

**Recommended host setting:** `git config --global safe.bareRepository explicit`. Git then ignores bare repositories it finds by itself, which removes the bare-repo variant entirely. Note: this also affects legitimate bare repos you `cd` into, which then need `--git-dir`.

## D17 – Agent state isolated per scope

**Decision:** by default, each project sees only its own Claude transcripts, prompt history and memory. The per-session and per-project parts of `~/.claude` are mounted from a store outside it, one directory per *scope*:

- `projects/`: transcripts and memory.
- `history.jsonl`: prompt history.
- `file-history/`, `todos/`, `plans/`, `shell-snapshots/`, `session-env/`, `debug/`.

The store lives at `${XDG_STATE_HOME:-~/.local/state}/hardened-ai/<agent>/`:

| `HAI_SCOPE` | Store | Who shares it |
|---|---|---|
| unset (default) | `project/<encoded repo root>/` | Only this repo, including launches from its subdirectories |
| `<name>` | `named/<name>/` | Every project run with that name. Memory is one directory shared by all of them. |
| `global` | none: the real `~/.claude` | Everything, as in the original unhardened setup |

Credentials, `.claude.json`, settings, plugins and skills stay in `~/.claude` and are shared, so login and configuration work the same everywhere.

**Why:** with the whole config dir mounted, every session can read every project's transcripts and `history.jsonl` (which holds every prompt ever typed). It can also write into any project's `memory/`, which then loads automatically there. Mounting projects at their real path (D5) only changed what's *loaded*, not what's *reachable*. With scopes, other scopes' state isn't in the container at all. The store must sit outside the config dir, or it would be reachable through the parent mount.

**Named scopes** fit work that really does share context, such as a set of related repos. Claude keys memory by project path, so a named scope mounts its single `memory/` at the key for both the working directory and the repo root. Poisoned memory can then spread only within that scope.

**Friction:** low.
- `--resume` was already per project, and up-arrow history becomes per scope.
- Existing state under `~/.claude/projects` isn't visible from scoped sessions. Migrate what you want to keep (see the README), or use `HAI_SCOPE=global`.

**Limits:**

- **`.claude.json` is shared:** it lists every project path and per-project settings, including user-scope MCP server config. It's rewritten often, probably by replacing the whole file, so it can't safely be mounted per scope. Real separation would need a separate config directory and login per scope.
- **Settings, plugins, skills and credentials are shared:** they're readable by every session, and writable unless `HAI_LOCK_SETTINGS=1` (D8).
- **Antigravity isn't scoped yet:** where `agy` keeps its per-project state isn't documented, so `~/.gemini` is mounted whole.
- **Not yet verified against a real session:** Claude must not write per-project data anywhere else, and `history.jsonl` must be appended to, not replaced (replacing a bind-mounted single file fails). Run a session and check `~/.claude` for new files and errors.

## Residual risks

| Risk | Status |
|---|---|
| Exfiltration of repo contents or tokens after prompt injection | Open by default; mitigated by D11 strict mode |
| Persistence via agent config | Mitigated by `HAI_LOCK_SETTINGS=1` (D8) |
| Reading or poisoning other projects' transcripts, prompt history and memory | Isolated per scope by default (D17); a named scope shares within itself |
| Cross-project metadata in `.claude.json` | Shared (D17); separate config dirs would be needed |
| Host executes other agent-written files (`Makefile`, `.envrc`, `package.json` scripts) | Review diffs; direnv and VS Code trust prompts help |
| Agent-planted git directories run code on the host via prompts or git commands | Detected by the D16 tripwire; bare repos neutralized by `safe.bareRepository=explicit` |
| Hook-manager configs (`pre-commit`, `lefthook`) edited to run commands at the next host commit | Detected by D16; lint-staged and other `package.json` configs aren't tracked |
| Probing of LAN, host and metadata services | Open; middle-ground network planned (D11) |
| Container escape through a kernel bug | Accepted. macOS: contained by the VM. Linux: reaches the host; mitigate with `HAI_RUNTIME=runsc` and rootless Docker (D15) |
| Unpinned Antigravity installer | `AGY_INSTALLER_SHA256` build arg verifies the script |
