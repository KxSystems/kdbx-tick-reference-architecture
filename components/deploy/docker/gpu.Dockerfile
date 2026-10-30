# components/deploy/docker/gpu.Dockerfile — the q image for a GPU-serving HDB (gpu component).
#
# Same layout and entrypoint as core.Dockerfile, on a CUDA runtime base, plus the two GPU
# payloads the CPU image deliberately lacks. Only the designated HDB (the core HDB, or worker
# HDB_0 with query-scaling) runs from this image; every other container stays on kdbx-tick:dev.
#
# Build (from the repository root):
#   docker build -f components/deploy/docker/gpu.Dockerfile -t kdbx-tick-gpu:dev .
#
# Build-context prerequisites (components/deploy/docker/):
#   kdb-x.tgz       the same slim KDB-X tarball core.Dockerfile uses
#   kdb-x-gpu.tgz   ./mod/kx/gpu.li64.so — the kx.gpu module, a bare file beside mod/kx/ai
#                   (tar -C "$QHOME" -czf kdb-x-gpu.tgz ./mod/kx/gpu.li64.so)
#   kdb-x-cuvs.tgz  ./mod/kx/cuvs (the kx.cuvs module, from $QHOME) and ./lib (the Miniforge/conda
#                   environment the module's installer created: libcuvs.so, libcuvs_c.so, RAFT,
#                   RMM, the CUDA runtime libraries)
#                   (tar -czf kdb-x-cuvs.tgz -C "$QHOME" ./mod/kx/cuvs -C "$CONDA_PREFIX" ./lib)
# The conda lib/ is unpacked to a DEDICATED directory (/opt/kx/cuvs-libs, CUVS_LIB_PATH) and
# never put on a global LD_LIBRARY_PATH: it ships libtinfo/libncurses/libssl that shadow the
# system ones. The gpu component's hook injects LD_LIBRARY_PATH into the designated HDB's q
# only (comp_gpu_core_env via scripts/cuvs-env.sh), which run-proc.sh applies.

ARG CUDA_IMAGE=nvidia/cuda:13.1.2-cudnn-runtime-ubuntu24.04
FROM ${CUDA_IMAGE}

ARG QHOME=/opt/kx
ENV QHOME=${QHOME} \
    PATH="${QHOME}/bin:${QHOME}/l64:/opt/ra/components/deploy/docker/entrypoints:${PATH}" \
    QLIC=/opt/kx

# libgomp1: cuVS's CPU-side work is OpenMP and the CUDA runtime base does not ship it
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates libssl3 rlwrap curl procps libgomp1 \
 && rm -rf /var/lib/apt/lists/* \
 && useradd -r -m -d /opt/ra -s /usr/sbin/nologin kx \
 && chmod o+rx /opt/ra \
 && mkdir -p /opt/kx

COPY components/deploy/docker/kdb-x.tgz /tmp/kdb-x.tgz
RUN tar -xzf /tmp/kdb-x.tgz -C /opt/kx && rm /tmp/kdb-x.tgz
COPY components/deploy/docker/kdb-x-gpu.tgz /tmp/kdb-x-gpu.tgz
RUN tar -xzf /tmp/kdb-x-gpu.tgz -C /opt/kx && rm /tmp/kdb-x-gpu.tgz
COPY components/deploy/docker/kdb-x-cuvs.tgz /tmp/kdb-x-cuvs.tgz
RUN mkdir -p /opt/kx/cuvs-libs /opt/kx/mod/kx /tmp/cuvs-unpack \
 && tar -xzf /tmp/kdb-x-cuvs.tgz -C /tmp/cuvs-unpack \
 && cp -a /tmp/cuvs-unpack/mod/kx/cuvs /opt/kx/mod/kx/ \
 && cp -a /tmp/cuvs-unpack/lib/. /opt/kx/cuvs-libs/ \
 && rm -rf /tmp/kdb-x-cuvs.tgz /tmp/cuvs-unpack \
 && chown -R kx:kx /opt/kx && chmod -R o+rX /opt/kx

WORKDIR /opt/ra
COPY --chown=kx:kx core/                           core/
COPY --chown=kx:kx components/                     components/
COPY --chown=kx:kx config/                         config/
COPY --chown=kx:kx samples/schemas/                samples/schemas/
COPY --chown=kx:kx samples/analytics/              samples/analytics/
COPY --chown=kx:kx samples/enrichments/            samples/enrichments/
COPY --chown=kx:kx samples/env/                    samples/env/
COPY --chown=kx:kx samples/data/fh-analytics/      samples/data/fh-analytics/
COPY --chown=kx:kx samples/data/fh-analytics-csv/  samples/data/fh-analytics-csv/
RUN chmod -R o+rX core components config samples \
 && chmod +x components/deploy/docker/entrypoints/*.sh core/scripts/*.sh components/*/scripts/*.sh \
 # app/cagra holds the persisted CAGRA artifact (<name>.cagra + .kdb + .maps); mount it
 && mkdir -p app/hdb app/tplogs app/proclogs app/aiu app/cagra \
 && chown -R kx:kx app \
 && chmod -R 0777 app

USER kx

ENV RA_HOME=/opt/ra \
    CATALOG_FILE=/opt/ra/config/catalog.q \
    SCHEMA_DIR=/opt/ra/samples/schemas \
    HDB_DIR=/opt/ra/app/hdb \
    TPLOG_DIR=/opt/ra/app/tplogs \
    PROCESS_LOG_DIR=/opt/ra/app/proclogs \
    LOG_LEVEL=info \
    LOG_FILE=0 \
    LOG_STDOUT=1 \
    TLS_MODE=0 \
    # a GPU HDB is a dual-mode vector HDB with the gpu component attached
    RA_STACK="query-api,batch-ingest,dual-mode,gpu" \
    EMBED_DIMS=384 \
    EMBED_METRIC=CS \
    CUVS_ENABLE=1 \
    CAGRA_INDEX_HOME=/opt/ra/app/cagra \
    CUVS_LIB_PATH=/opt/kx/cuvs-libs

EXPOSE 5012
CMD ["run-proc.sh", "HDB"]
