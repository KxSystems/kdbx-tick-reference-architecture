# components/deploy/docker/mcp.Dockerfile — the MCP server (mcp component).
#
# Python only (no q): the server reaches the gateway over q-IPC with pykx and embeds query text
# locally with sentence-transformers. The search tools are registered only when the gateway
# exposes .api.searchVec (dual-mode attached), so the same image serves a core + query-api stack.
#
# Build (from the repository root):
#   docker build -f components/deploy/docker/mcp.Dockerfile -t kdbx-tick-mcp:dev .
# PyKX runs licensed (the server sets PYKX_LICENSED=true), so mount the KDB-X licence at $QLIC.
# Model weights are loaded offline: mount the Hugging Face cache read-only at /opt/hf-cache.

ARG BASE_IMAGE=python:3.12-slim
ARG UV_IMAGE=ghcr.io/astral-sh/uv:latest
FROM ${BASE_IMAGE}
ARG UV_IMAGE

COPY --from=${UV_IMAGE} /uv /uvx /bin/

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl libgomp1 libstdc++6 \
 && rm -rf /var/lib/apt/lists/* \
 && useradd -m -u 1000 -s /bin/sh mcp

ENV UV_LINK_MODE=copy \
    UV_PROJECT_ENVIRONMENT=/app/.venv \
    PATH="/app/.venv/bin:${PATH}"

WORKDIR /app
COPY components/mcp/kdb-x-mcp-server/pyproject.toml components/mcp/kdb-x-mcp-server/uv.lock components/mcp/kdb-x-mcp-server/README.md ./
COPY components/mcp/kdb-x-mcp-server/src ./src
RUN chmod -R o+rX ./src

ARG UV_INDEX_URL=""
ENV UV_INDEX_URL=${UV_INDEX_URL}
RUN uv sync --frozen --no-dev

# Server settings: the gateway address and the embedding geometry MUST match the stack
# (dual-mode's EMBED_*); override per deployment. KDBX_MCP_HOST=0.0.0.0 so clients outside the
# container reach it.
ENV QLIC=/opt/kx \
    HF_HOME=/opt/hf-cache \
    HF_HUB_OFFLINE=1 \
    TRANSFORMERS_OFFLINE=1 \
    KDBX_DB_HOST=127.0.0.1 \
    KDBX_DB_PORT=5013 \
    KDBX_MCP_HOST=0.0.0.0 \
    KDBX_MCP_PORT=8000 \
    KDBX_MCP_TRANSPORT=streamable-http \
    MCP_TOON_OUTPUT=1 \
    EMBED_MODEL=sentence-transformers/all-MiniLM-L6-v2 \
    EMBED_DIMS=384 \
    EMBED_QUERY_PREFIX= \
    EMBED_DEVICE=cpu

USER mcp
EXPOSE 8000
CMD ["mcp-server"]
