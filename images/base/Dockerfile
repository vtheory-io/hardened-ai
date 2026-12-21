# syntax=docker/dockerfile:1.7
# ----------------------------------------------------------------------------
# hardened-ai/base – shared runtime for every agent image
# ----------------------------------------------------------------------------
# Holds only what an agent needs to run tools in a repo. No Node.js and no
# language-package managers beyond python3/uv. Agent images add a single
# binary on top (see images/<agent>/Dockerfile).
#
# No user is baked in: the wrapper runs the container as the host UID/GID
# (--user), so files written to the repo are owned by the host user.
# ----------------------------------------------------------------------------

ARG UV_IMAGE=ghcr.io/astral-sh/uv:latest
FROM ${UV_IMAGE} AS uv

FROM debian:bookworm-slim

LABEL org.opencontainers.image.title="hardened-ai/base" \
      org.opencontainers.image.description="Shared runtime for hardened AI agent images"

RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    apt-get update -qq && \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      bc ca-certificates curl git jq make python3 python3-pip tini && \
    rm -rf /var/lib/apt/lists/*

# uv / uvx: single static binaries (Python envs, Python-based MCP servers).
COPY --from=uv /uv /uvx /usr/local/bin/

# HOME is a tmpfs at run time (the root filesystem is read-only). The directory
# exists here so the image also works without the wrapper.
ENV HOME=/home/agent \
    USER=agent \
    LOGNAME=agent
RUN mkdir -m 1777 /home/agent

ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["bash"]
