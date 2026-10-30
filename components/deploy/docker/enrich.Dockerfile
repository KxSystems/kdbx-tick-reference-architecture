# components/deploy/docker/enrich.Dockerfile — the one-shot enrichment job (dual-mode component).
#
# q (enrich-load.q, the reload helper) plus the Python embedding stack (embed_text.py with
# sentence-transformers), driven by entrypoints/enrich-entrypoint.sh so `docker run`, the
# Compose `enrich` profile and the Helm Job/CronJob all run the same tested path.
#
# Build (from the repository root):
#   docker build -f components/deploy/docker/enrich.Dockerfile -t kdbx-tick-enrich:dev .
# Build-context prerequisite: components/deploy/docker/kdb-x.tgz (see core.Dockerfile).
# The CPU torch wheel is enough for the default MiniLM model; reserve a GPU (Compose GPU overlay,
# chart enrichJob.gpu) for a large model and set EMBED_DEVICE=cuda.

ARG BASE_IMAGE=python:3.12-slim
ARG UV_IMAGE=ghcr.io/astral-sh/uv:latest
FROM ${BASE_IMAGE}
ARG UV_IMAGE

ARG QHOME=/opt/kx
ENV QHOME=${QHOME} \
    QLIC=/opt/kx \
    UV_LINK_MODE=copy \
    PATH="/opt/venv/bin:${QHOME}/bin:${QHOME}/l64:/opt/ra/components/deploy/docker/entrypoints:${PATH}"

COPY --from=${UV_IMAGE} /uv /uvx /bin/

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates libssl3 rlwrap curl procps libgomp1 libstdc++6 \
 && rm -rf /var/lib/apt/lists/* \
 && useradd -m -u 1000 -s /bin/sh kx \
 && mkdir -p /opt/kx

COPY components/deploy/docker/kdb-x.tgz /tmp/kdb-x.tgz
RUN tar -xzf /tmp/kdb-x.tgz -C /opt/kx && rm /tmp/kdb-x.tgz \
 && chown -R kx:kx /opt/kx && chmod -R o+rX /opt/kx

WORKDIR /opt/ra
# The dual-mode component's requirements are the enrichment stack's dependency source
COPY components/dual-mode/requirements.txt /tmp/requirements.txt
ARG UV_INDEX_URL=""
ENV UV_INDEX_URL=${UV_INDEX_URL}
RUN uv venv /opt/venv && uv pip install --python /opt/venv/bin/python -r /tmp/requirements.txt

COPY --chown=kx:kx core/                 core/
COPY --chown=kx:kx components/           components/
COPY --chown=kx:kx config/               config/
COPY --chown=kx:kx samples/schemas/      samples/schemas/
COPY --chown=kx:kx samples/env/          samples/env/
RUN chmod -R o+rX core components config samples \
 && chmod +x components/deploy/docker/entrypoints/*.sh core/scripts/*.sh components/*/scripts/*.sh \
 # app/enrich is embed_text.py's scratch dir — never a subdirectory of app/hdb (the HDB's `\l`
 # parses any stray top-level file in its root)
 && mkdir -p app/hdb app/proclogs app/enrich \
 && chown -R kx:kx app \
 && chmod -R 0777 app

USER kx

ENV RA_HOME=/opt/ra \
    CATALOG_FILE=/opt/ra/config/catalog.q \
    SCHEMA_DIR=/opt/ra/samples/schemas:/opt/ra/components/dual-mode/schemas \
    HDB_DIR=/opt/ra/app/hdb \
    PROCESS_LOG_DIR=/opt/ra/app/proclogs \
    LOG_LEVEL=info \
    LOG_FILE=0 \
    LOG_STDOUT=1 \
    TLS_MODE=0 \
    DM_PYTHON=/opt/venv/bin/python \
    AIU_LIB=/opt/ra/components/dual-mode/utils/ai_utilities.q \
    EMBED_MODEL=sentence-transformers/all-MiniLM-L6-v2 \
    EMBED_DIMS=384 \
    EMBED_METRIC=CS \
    HF_HUB_OFFLINE=1 \
    TRANSFORMERS_OFFLINE=1

ENTRYPOINT ["enrich-entrypoint.sh"]
