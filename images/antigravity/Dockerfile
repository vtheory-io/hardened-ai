# syntax=docker/dockerfile:1.7
# ----------------------------------------------------------------------------
# hardened-ai/antigravity – Google Antigravity CLI (`agy`)
# ----------------------------------------------------------------------------
# Google documents only an installer script (no direct download URL and no
# version pinning), so the fetch stage runs it and keeps the resulting binary.
# The `/agy --version` check after copying confirms the binary runs on its own.
#
# Supply chain: the installer is fetched unpinned. Set AGY_INSTALLER_SHA256 to
# fail the build if the script changes from the one you reviewed.
# ----------------------------------------------------------------------------

ARG BASE_IMAGE=hardened-ai/base:latest

# ---------- fetch (discarded) ----------
FROM debian:bookworm-slim AS fetch
RUN apt-get update -qq && \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      ca-certificates curl unzip xz-utils && \
    rm -rf /var/lib/apt/lists/*

# Changing this value (the Makefile passes the date) re-runs the installer.
ARG AGY_CACHE_BUST=
ARG AGY_INSTALLER_SHA256=
RUN curl -fsSL https://antigravity.google/cli/install.sh -o /tmp/install.sh && \
    if [ -n "$AGY_INSTALLER_SHA256" ]; then \
      echo "$AGY_INSTALLER_SHA256  /tmp/install.sh" | sha256sum -c -; \
    else \
      echo "installer sha256: $(sha256sum /tmp/install.sh | cut -d' ' -f1)"; \
    fi && \
    bash /tmp/install.sh && \
    cp --dereference /root/.local/bin/agy /agy && \
    /agy --version

# ---------- runtime ----------
FROM ${BASE_IMAGE}
LABEL org.opencontainers.image.title="hardened-ai/antigravity" \
      hardened-ai.agent="antigravity"

COPY --from=fetch --chmod=755 /agy /usr/local/bin/agy

CMD ["agy"]
