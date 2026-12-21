# Adding an agent

1. **Find the binary.** Prefer a vendor-published native binary: a GitHub release asset, an installer script or a platform npm package. If the agent is a Node or Python app with no native build, the image must also carry that runtime. Copy only the runtime binary and the app directory from the fetch stage, never a package manager.

2. **Create `images/<agent>/Dockerfile`:**

   ```dockerfile
   # syntax=docker/dockerfile:1.7
   ARG BASE_IMAGE=hardened-ai/base:latest

   FROM debian:bookworm-slim AS fetch
   ARG AGENT_VERSION=latest
   RUN ... produce /agent ... && /agent --version   # prove it runs on its own

   FROM ${BASE_IMAGE}
   LABEL hardened-ai.agent="<agent>"
   ENV <AGENT>_DISABLE_AUTOUPDATE=1                  # if the agent supports it (D12)
   COPY --from=fetch --chmod=755 /agent /usr/local/bin/<cmd>
   CMD ["<cmd>"]
   ```

   Match the fetch stage's distribution to the base (bookworm) so glibc-linked binaries run.

3. **Add a Makefile target.** Add the agent to `AGENTS` and write a target that depends on `base`. If the vendor has a version endpoint, resolve it and pass it as a build argument so rebuilds happen exactly when a release ships. Otherwise use a date-based cache bust.

4. **Add a `_hai_spec` block** in `shellkit-hardened-ai.sh` with `cmd`, `config`, `mount`, `env`, `lock` and `state`, and add the agent name to `_hai_agents`. Add a convenience function (like `claude()` and `agy()`) if you want the bare command name.

5. **Check auth in a container:**
   - Does login work without a browser on the same machine (a paste-the-code flow)?
   - Where are credentials stored? Agents that use the OS keyring have none in a container, so they need an API-key or credentials-file path.
   - Does token refresh write into the config dir (which must then stay writable)?

6. **List lockable files and per-scope state.** Settings, hooks and MCP config go in `lock`. Transcripts, prompt history, memory and other per-project or per-session paths go in `state`, so D17 can isolate them; names ending in `.jsonl` are mounted as files. Leave `state` empty until you've confirmed where the agent writes them.

7. **Record anything agent-specific** in `docs/hardening.md`.

## Add-on runtimes (Node, etc.)

Keep runtimes out of the base. If a team needs Node, for JS/TS projects or MCP servers started with `npx`, build a variant on top of an agent image:

```dockerfile
FROM node:20-bookworm-slim AS node
FROM hardened-ai/claude:latest
COPY --from=node /usr/local/bin/node /usr/local/bin/
COPY --from=node /usr/local/lib/node_modules /usr/local/lib/node_modules
RUN ln -s ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm && \
    ln -s ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx
```

Tag it, for example, `hardened-ai/claude-node`, and run it with `HAI_IMAGE=hardened-ai/claude-node claude`. All of Claude's mounts and hardening still apply. Do the same for tools like Tectonic or d2: add a fetch stage, then `COPY` the binary in.
