# components/deploy/docker/core.Dockerfile — the q image for every core and component q process.
#
# One image, one process per container: the CMD is `run-proc.sh <PROC>`, which reuses the
# repository's lifecycle library and the components' hooks (RA_STACK = the attached components,
# the same meaning as `startup.sh -c`), so a container gets the same arguments as its
# bare-metal twin. Default role: HDB (no peer dependency at startup; it just reads $HDB_DIR).
#
# Build (from the repository root):
#   docker build -f components/deploy/docker/core.Dockerfile -t kdbx-tick:dev .
#
# Build-context prerequisite: components/deploy/docker/kdb-x.tgz — a SLIM KDB-X Linux x86_64
# distribution: bin/ q/ lib/ mod/ with kx.log, kx.printf, kx.rest and kx.ai (the dual-mode HDB
# index). Leave OUT mod/kx/gpu.li64.so (~360 MB, only a GPU HDB needs it: gpu.Dockerfile),
# mod/kx/cuvs (gpu.Dockerfile's kdb-x-cuvs.tgz), dashboards/, pykx.q (ingest.Dockerfile re-adds
# it from the pip package) and every *.lic:
#   tar -C "$QHOME" --exclude='./mod/kx/gpu.li64.so' --exclude='./mod/kx/gpu' \
#       --exclude='./mod/kx/cuvs' --exclude='./dashboards' --exclude='./pykx.q' \
#       --exclude='./pykx_init.q_' --exclude='./*.lic' -czf components/deploy/docker/kdb-x.tgz .
#
# Licence: never baked in. Mount it at $QLIC (/opt/kx) at run time; an on-demand kc.lic is the
# container-friendly choice (a node-locked k4.lic binds to host identity).
#
# Run (HDB, plaintext q-IPC on host port 5012):
#   docker run --rm --network host -e RA_STACK=query-api \
#     -v "$PWD/app/hdb:/opt/ra/app/hdb" -v "$HOME/.kx/k4.lic:/opt/kx/k4.lic:ro" kdbx-tick:dev
# Another role: override CMD, e.g.  kdbx-tick:dev run-proc.sh GW

ARG BASE_IMAGE=debian:bookworm-slim
FROM ${BASE_IMAGE}

ARG QHOME=/opt/kx
ENV QHOME=${QHOME} \
    PATH="${QHOME}/bin:${QHOME}/l64:/opt/ra/components/deploy/docker/entrypoints:${PATH}" \
    QLIC=/opt/kx

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates libssl3 rlwrap curl procps \
 && rm -rf /var/lib/apt/lists/* \
 && useradd -r -m -d /opt/ra -s /usr/sbin/nologin kx \
 && chmod o+rx /opt/ra \
 && mkdir -p /opt/kx

COPY components/deploy/docker/kdb-x.tgz /tmp/kdb-x.tgz
RUN tar -xzf /tmp/kdb-x.tgz -C /opt/kx && rm /tmp/kdb-x.tgz \
 && chown -R kx:kx /opt/kx && chmod -R o+rX /opt/kx

WORKDIR /opt/ra
# The repository layout the processes resolve from RA_HOME: core, every component's q sources
# and hooks (venvs, servers and test output are excluded by core.Dockerfile.dockerignore), the
# deployment catalog, the sample schemas/analytics/feed publishers and the env defaults.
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
 && mkdir -p app/hdb app/tplogs app/proclogs app/idb app/aiu \
 && chown -R kx:kx app \
 # 0777 so a compose `user: 1000:1000` (any host uid) can write the bind-mounted app/ dirs
 && chmod -R 0777 app

USER kx

ENV RA_HOME=/opt/ra \
    CATALOG_FILE=/opt/ra/config/catalog.q \
    SCHEMA_DIR=/opt/ra/samples/schemas \
    HDB_DIR=/opt/ra/app/hdb \
    TPLOG_DIR=/opt/ra/app/tplogs \
    IDB_DIR=/opt/ra/app/idb \
    PROCESS_LOG_DIR=/opt/ra/app/proclogs \
    LOG_LEVEL=info \
    LOG_FILE=0 \
    LOG_STDOUT=1 \
    TLS_MODE=0 \
    RA_STACK=""

EXPOSE 5012
CMD ["run-proc.sh", "HDB"]
