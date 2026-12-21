# syntax=docker/dockerfile:1.7
# ----------------------------------------------------------------------------
# hardened-ai/claude – Claude Code
# ----------------------------------------------------------------------------
# Claude Code ships as a self-contained native binary inside its npm package.
# npm runs only in the discarded fetch stage; the final image is the base plus
# one file.
# ----------------------------------------------------------------------------

ARG BASE_IMAGE=hardened-ai/base:latest

# ---------- fetch (discarded) ----------
FROM node:20-bookworm-slim AS fetch
ARG CLAUDE_VERSION=latest
# npm picks the optional dependency for the target arch; its postinstall
# places the native binary at bin/claude.exe.
RUN --mount=type=cache,target=/root/.npm \
    npm install -g "@anthropic-ai/claude-code@${CLAUDE_VERSION}" && \
    cp --dereference "$(npm root -g)/@anthropic-ai/claude-code/bin/claude.exe" /claude && \
    /claude --version

# ---------- runtime ----------
FROM ${BASE_IMAGE}
ARG CLAUDE_VERSION=latest
LABEL org.opencontainers.image.title="hardened-ai/claude" \
      hardened-ai.agent="claude" \
      hardened-ai.agent.version="${CLAUDE_VERSION}"

# Image rebuilds are the update path; the binary is root-owned and read-only.
ENV DISABLE_AUTOUPDATER=1 \
    CLAUDE_CONFIG_DIR=/home/agent/.claude

COPY --from=fetch --chmod=755 /claude /usr/local/bin/claude

CMD ["claude"]
