# ---------------------------------------------------------------------------
# hardened-ai – build the local agent images
# ---------------------------------------------------------------------------
#   make            build base + every agent
#   make claude     build base + one agent
#   make sizes      show image sizes
#
# Images are tagged under a local-only prefix. The wrapper runs them with
# --pull=never, so a registry image can never replace a local build.
# ---------------------------------------------------------------------------

PREFIX ?= hardened-ai
AGENTS := claude antigravity
BASE   := $(PREFIX)/base:latest

# Resolved only when the claude target runs (recursive expansion).
CLAUDE_VERSION ?= $(shell curl -fsSL https://registry.npmjs.org/@anthropic-ai/claude-code/latest | jq -r .version)

# agy has no documented version endpoint: re-run its installer at most daily.
AGY_CACHE_BUST ?= $(shell date +%Y%m%d)
AGY_INSTALLER_SHA256 ?=

.PHONY: all base $(AGENTS) sizes prune

all: $(AGENTS)

base:
	docker build -t $(BASE) images/base

claude: base
	@v="$(CLAUDE_VERSION)"; test -n "$$v" || { echo "could not resolve CLAUDE_VERSION" >&2; exit 1; }; \
	docker build \
	  --build-arg BASE_IMAGE=$(BASE) \
	  --build-arg CLAUDE_VERSION=$$v \
	  -t $(PREFIX)/claude:latest -t $(PREFIX)/claude:$$v \
	  images/claude

antigravity: base
	docker build \
	  --build-arg BASE_IMAGE=$(BASE) \
	  --build-arg AGY_CACHE_BUST=$(AGY_CACHE_BUST) \
	  --build-arg AGY_INSTALLER_SHA256=$(AGY_INSTALLER_SHA256) \
	  -t $(PREFIX)/antigravity:latest \
	  images/antigravity

sizes:
	@docker images --format '{{.Repository}}:{{.Tag}}\t{{.Size}}' | grep '^$(PREFIX)/' | sort

# Remove dangling layers left behind by rebuilds.
prune:
	docker image prune -f
