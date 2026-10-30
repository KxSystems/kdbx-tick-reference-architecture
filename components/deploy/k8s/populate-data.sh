#!/usr/bin/env bash
# components/deploy/k8s/populate-data.sh — seed a dev cluster (storage.mode: hostPath) with data
# the chart cannot see: HDB partitions and the Hugging Face model cache the MCP server embeds with.
#
# The HDB volume is one shared node-local hostPath, so a single `kubectl cp` into one HDB pod
# populates it for every HDB; the per-process `.hdb.refresh[]` is then triggered writer first
# (the same ordering components/deploy/docker/entrypoints/reload-ports.sh enforces). The HF cache
# is per pod (mcp.hfCache.mode: emptyDir by default), so that copy targets the mcp pod directly;
# with mcp.hfCache.mode: hostPath mount the node's cache instead and skip `hf`.
#
# In a cloud cluster the right shape is a ReadWriteMany PVC populated from object storage. This
# script is the dev-cluster equivalent.
#
# Usage (from the repository root, after the pods reach Running):
#   ./components/deploy/k8s/populate-data.sh        # HDB partitions and the HF model cache
#   ./components/deploy/k8s/populate-data.sh hdb    # only HDB partitions
#   ./components/deploy/k8s/populate-data.sh hf     # only the HF model cache (mcp component)
#
# The pod list is config, not discoverable from the cluster — it MUST match the release's values:
#   KDBX_NS        namespace of the release                             (default kdbx-tick)
#   QUERY_SCALING  1 when components.queryScaling.enabled               (default 0)
#   TRIPLET_COUNT  tripletCount, the hdb-replica-0..N-1 pods            (default 2; QUERY_SCALING=1 only)
#   HDB_SRC        local partition directory to copy                    (default $PWD/app/hdb)
#   EMBED_MODEL    the model whose HF cache to copy                     (default sentence-transformers/all-MiniLM-L6-v2)
#   HF_SRC         local cache dir of that model                        (default ~/.cache/huggingface/hub/models--<org>--<model>)
#
# The core HDB pod is hdb-0 (StatefulSet hdb, port 5012) and is always present. With query-scaling
# the worker HDBs are hdb-replica-0..N-1 (port 5041) and hdb-replica-0 is the dual-mode index
# writer; without it the core hdb-0 is the writer. Ports are the chart's fixed role ports
# (templates/_helpers.tpl kdbx-tick.rolePorts).

set -euo pipefail

NS="${KDBX_NS:-kdbx-tick}"
QUERY_SCALING="${QUERY_SCALING:-0}"
TRIPLET_COUNT="${TRIPLET_COUNT:-2}"
HDB_SRC="${HDB_SRC:-$PWD/app/hdb}"
EMBED_MODEL="${EMBED_MODEL:-sentence-transformers/all-MiniLM-L6-v2}"
HF_SRC="${HF_SRC:-$HOME/.cache/huggingface/hub/models--${EMBED_MODEL//\//--}}"
WHAT="${1:-all}"

HELPER=components/batch-ingest/utils/reload-hdb-helper.q     # inside the image, RA_HOME=/opt/ra

log() { printf '── %s\n' "$*"; }

# refresh_pod <pod> <port> — incremental .hdb.refresh[] through the helper the loaders use;
# a failure propagates (set -e) so a botched reload is never mistaken for success
refresh_pod() {
  kubectl -n "$NS" exec "$1" -- q "$HELPER" -port "$2" -fn refresh </dev/null
}

# ── HDB partitions ───────────────────────────────────────────────────────────
populate_hdb() {
  [ -d "$HDB_SRC" ] || { echo "HDB_SRC not found: $HDB_SRC" >&2; exit 1; }

  local -a hdb_pods=("hdb-0")
  local writer="hdb-0" writer_port=5012 i
  if [ "$QUERY_SCALING" = "1" ]; then
    for ((i = 0; i < TRIPLET_COUNT; i++)); do hdb_pods+=("hdb-replica-$i"); done
    writer="hdb-replica-0"; writer_port=5041
  fi

  log "wait for hdb pods Ready (${hdb_pods[*]})"
  local p
  for p in "${hdb_pods[@]}"; do
    kubectl -n "$NS" wait --for=condition=Ready "pod/$p" --timeout=120s
  done
  # Shared hostPath: one copy populates every HDB. `.` (not trailing /) so kubectl cp puts the
  # CONTENTS into the target dir. hdb-0 is always present, so it is the copy target.
  log "copy $HDB_SRC → shared hdb volume via hdb-0 ($(du -sh "$HDB_SRC" 2>/dev/null | cut -f1))"
  kubectl -n "$NS" cp "$HDB_SRC/." "hdb-0:/opt/ra/app/hdb/" >/dev/null

  # Writer first and synchronously; a failed writer refresh aborts before the reader pass (a
  # reader would otherwise load a stale or half-written shared index).
  log "trigger .hdb.refresh[] on $writer (writer, first)"
  refresh_pod "$writer" "$writer_port"
  for p in "${hdb_pods[@]}"; do
    [ "$p" = "$writer" ] && continue
    local port=5041
    [ "$p" = "hdb-0" ] && port=5012
    log "trigger .hdb.refresh[] on $p (reader)"
    refresh_pod "$p" "$port"
  done
  log "HDB populate done"
}

# ── HF model cache (mcp component) ───────────────────────────────────────────
populate_hf() {
  [ -d "$HF_SRC" ] || { echo "HF_SRC not found: $HF_SRC (EMBED_MODEL=$EMBED_MODEL; pre-stage it with components/dual-mode/scripts/prestage-models.sh)" >&2; exit 1; }
  log "wait for the mcp pod Ready"
  local mcp
  mcp="$(kubectl -n "$NS" get pod -l app=mcp -o jsonpath='{.items[0].metadata.name}')"
  [ -n "$mcp" ] || { echo "no mcp pod found in $NS (is components.mcp.enabled?)" >&2; exit 1; }
  kubectl -n "$NS" wait --for=condition=Ready "pod/$mcp" --timeout=120s

  log "copy $HF_SRC → $mcp:/opt/hf-cache/hub/ ($(du -sh "$HF_SRC" 2>/dev/null | cut -f1))"
  kubectl -n "$NS" exec "$mcp" -- mkdir -p /opt/hf-cache/hub
  kubectl -n "$NS" cp "$HF_SRC" "$mcp:/opt/hf-cache/hub/$(basename "$HF_SRC")" >/dev/null
  log "HF populate done — kdbx_search on the current mcp pod is now usable (an emptyDir cache does not survive a pod restart)"
}

case "$WHAT" in
  all) populate_hdb; populate_hf ;;
  hdb) populate_hdb ;;
  hf)  populate_hf ;;
  *)   echo "usage: $0 [all|hdb|hf]" >&2; exit 1 ;;
esac
