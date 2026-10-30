# components/deploy/docker/ingest.Dockerfile — the INGEST listener (doc-ingest component).
#
# WHY A SEPARATE IMAGE: the listener tokenizes on write (INGEST_TOKENIZE=1) with the embedding
# model's tokenizer through pykx, so the q process needs Python + pykx + transformers on hand.
# This is a TOKENIZER-only path: no torch (the external pipeline embeds), so none of the
# multi-GB wheels the mcp/enrich images carry. With INGEST_TOKENIZE=0 (dense-only) the plain
# kdbx-tick:dev image runs `run-proc.sh INGEST` just as well and this image is unnecessary. The
# listener degrades to dense-only automatically if the tokenizer cannot load.
#
# Build (from the repository root):
#   docker build -f components/deploy/docker/ingest.Dockerfile -t kdbx-tick-ingest:dev .
# Build-context prerequisite: components/deploy/docker/kdb-x.tgz (see core.Dockerfile).
# Licence: mounted at $QLIC at run time; PyKX runs licensed inside the licensed q process.

ARG BASE_IMAGE=debian:bookworm-slim
FROM ${BASE_IMAGE}

ARG QHOME=/opt/kx
ENV QHOME=${QHOME} \
    VIRTUAL_ENV=/opt/venv \
    PATH="/opt/venv/bin:${QHOME}/bin:${QHOME}/l64:/opt/ra/components/deploy/docker/entrypoints:${PATH}" \
    QLIC=/opt/kx

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates libssl3 rlwrap curl procps \
      python3 python3-venv python3-pip \
 && rm -rf /var/lib/apt/lists/* \
 && useradd -r -m -d /opt/ra -s /usr/sbin/nologin kx \
 && chmod o+rx /opt/ra \
 && mkdir -p /opt/kx

COPY components/deploy/docker/kdb-x.tgz /tmp/kdb-x.tgz
RUN tar -xzf /tmp/kdb-x.tgz -C /opt/kx && rm /tmp/kdb-x.tgz \
 && chown -R kx:kx /opt/kx && chmod -R o+rX /opt/kx

# pykx + transformers for tokenize-on-write. The listener loads <site-packages>/pykx/pykx.q from
# INGEST_PYTHON (this venv), so nothing is copied into QHOME.
ARG PIP_INDEX_URL=""
ENV PIP_INDEX_URL=${PIP_INDEX_URL}
RUN python3 -m venv "$VIRTUAL_ENV" \
 && pip install --no-cache-dir --upgrade pip \
 && pip install --no-cache-dir 'pykx>=4.0' 'transformers>=4.40'

WORKDIR /opt/ra
COPY --chown=kx:kx core/                 core/
COPY --chown=kx:kx components/           components/
COPY --chown=kx:kx config/               config/
COPY --chown=kx:kx samples/schemas/      samples/schemas/
COPY --chown=kx:kx samples/env/          samples/env/
RUN chmod -R o+rX core components config samples \
 && chmod +x components/deploy/docker/entrypoints/*.sh core/scripts/*.sh components/*/scripts/*.sh \
 && mkdir -p app/hdb app/tplogs app/proclogs \
 && chown -R kx:kx app \
 && chmod -R 0777 app

USER kx

ENV RA_HOME=/opt/ra \
    CATALOG_FILE=/opt/ra/config/catalog.q \
    SCHEMA_DIR=/opt/ra/samples/schemas \
    HDB_DIR=/opt/ra/app/hdb \
    PROCESS_LOG_DIR=/opt/ra/app/proclogs \
    LOG_LEVEL=info \
    LOG_FILE=0 \
    LOG_STDOUT=1 \
    TLS_MODE=0 \
    RA_STACK="query-api,batch-ingest,dual-mode,doc-ingest" \
    # Embedding geometry the listener writes into vectors (mirrors the index HDBs and the MCP image)
    EMBED_MODEL=sentence-transformers/all-MiniLM-L6-v2 \
    EMBED_DIMS=384 \
    EMBED_METRIC=CS \
    INGEST_TOKENIZE=1 \
    INGEST_PYTHON=/opt/venv/bin/python \
    HF_HUB_OFFLINE=1 \
    TRANSFORMERS_OFFLINE=1

EXPOSE 5018
CMD ["run-proc.sh", "INGEST"]
