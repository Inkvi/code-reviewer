FROM oven/bun:1.3.14 AS bun

FROM node:22-slim AS web-builder
COPY --from=bun /usr/local/bin/bun /usr/local/bin/bun
WORKDIR /web
COPY web/package.json web/bun.lock ./
RUN bun install --frozen-lockfile
COPY web/ ./
RUN bun run build

FROM python:3.12-slim AS base
COPY --from=bun /usr/local/bin/bun /usr/local/bin/bun
ENV BUN_INSTALL=/usr/local

RUN apt-get update && apt-get install -y --no-install-recommends \
    git \
    curl \
    openssl \
    && rm -rf /var/lib/apt/lists/*

# Install GitHub CLI
ARG GH_VERSION=2.102.0
RUN curl -fsSL "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_$(dpkg --print-architecture).tar.gz" \
    | tar -xz --strip-components=1 -C /usr/local

# Install Node.js (required for Claude and Codex CLIs)
RUN curl -fsSL https://deb.nodesource.com/setup_22.x | bash - \
    && apt-get install -y --no-install-recommends nodejs \
    && rm -rf /var/lib/apt/lists/*

# Install reviewer CLIs. Old versions reject newer models, so bump these with the models.
ARG CLAUDE_CODE_VERSION=2.1.358
ARG CODEX_VERSION=0.180.0
ARG OPENCODE_VERSION=1.18.34
ARG PI_VERSION=0.73.1
# Claude and OpenCode need postinstall scripts to link their native binaries.
RUN mkdir -p /usr/local/install/global \
    && printf '{"trustedDependencies":["@anthropic-ai/claude-code","opencode-ai"]}\n' \
        > /usr/local/install/global/package.json \
    && bun add --global --exact \
        @anthropic-ai/claude-code@${CLAUDE_CODE_VERSION} @openai/codex@${CODEX_VERSION} \
        opencode-ai@${OPENCODE_VERSION} @mariozechner/pi-coding-agent@${PI_VERSION} \
    && cd /usr/local/install/global \
    # Debian uses glibc, so discard musl-only optional packages and the download cache.
    && find node_modules -mindepth 1 -maxdepth 2 -type d -name '*-musl' -prune -exec rm -rf {} + \
    && bun pm cache rm

# Install uv for fast Python dependency management
COPY --from=ghcr.io/astral-sh/uv:latest /uv /usr/local/bin/uv

# Allow git operations in any directory and use gh for HTTPS auth
RUN git config --system --add safe.directory '*' \
    && git config --system credential.https://github.com.helper '!/usr/local/bin/gh auth git-credential'

# Create non-root user
RUN groupadd -g 1000 appuser && useradd -u 1000 -g 1000 -m appuser

WORKDIR /app

# Install Python dependencies
COPY pyproject.toml README.md ./
RUN uv sync --no-dev --no-install-project

# Copy application source
COPY src/ src/
COPY config.example.toml config.example.toml
RUN uv sync --no-dev

# Copy built frontend
COPY --from=web-builder /web/dist web/dist/

# Set ownership for non-root user
RUN chown -R 1000:1000 /app

USER 1000

# Install Antigravity CLI (agy) and seed headless-safe settings.
# artifactReviewPolicy=always-proceed is required: without it agy generates the
# review as an artifact and waits forever for interactive approval in -p mode.
RUN curl -fsSL https://antigravity.google/cli/install.sh | bash \
    && /home/appuser/.local/bin/agy --version \
    && mkdir -p /home/appuser/.gemini/antigravity-cli \
    && printf '{"toolPermission": "always-proceed", "artifactReviewPolicy": "always-proceed", "enableTelemetry": false}\n' \
        > /home/appuser/.gemini/antigravity-cli/settings.json
ENV PATH="/home/appuser/.local/bin:${PATH}"

ENTRYPOINT ["uv", "run", "code-reviewer"]
CMD ["start"]
