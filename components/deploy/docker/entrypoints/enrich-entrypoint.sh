#!/usr/bin/env bash
# components/deploy/docker/entrypoints/enrich-entrypoint.sh — container entrypoint (carried from the reference
# containerization/scripts; paths resolve under RA_HOME=/opt/ra, HDBs default to the core HDB port 5012).
#
# ENTRYPOINT for the dual-mode-enrich image. Baked into the image (not supplied by
# compose's `command:`) so `docker run dual-mode-enrich:dev`, the compose `enrich`
# service, and a k8s Job all drive the SAME tested path (containerization
# deployment configuration). Previously this ~30-line runbook lived only in
# docker-compose.yaml's inline `command:` — untestable outside compose and
# unavailable to k8s.
#
# Requires bash (not POSIX sh): per-date job arrays and manifest looping need
# it. python:3.12-slim is Debian bookworm-derived and ships /bin/bash — the
# check below fails loudly if a future base image drops it, rather than
# failing on the first array reference.
#
# Env vars — single-file mode:
#   ENRICH_INPUT      — absolute path to a content CSV (mounted at input.csv)
#   ENRICH_DATE       — partition date, e.g. 2026.04.17
# Env vars — multi-date mode (P3): a directory of <YYYY.MM.DD>.csv files
#   ENRICH_INPUT_DIR  — directory mounted read-only; filenames ARE the dates
# Common:
#   ENRICH_MODE       — append (default) | overwrite, for the vectors write
#   ENRICH_MAX_TOKENS — split conversations longer than N tokens (default 8000)
#   ENRICH_FAKE       — "1" for synthetic vectors (no model/GPU)
#   ENRICH_REUSE      — "1" to reuse cached vectors, regenerate maps only
#   ENRICH_EXTRA_ARGS — passthrough flags for embed_text.py (e.g. "--dtype bf16")
#   ENRICH_KEEP       — "1" to KEEP the output pair after a successful load
#   ENRICH_REBUILD    — "1" forces a full index rebuild instead of incremental
#   RELOAD_PORTS      — HDB ports to reload after the load
#   RELOAD_WRITER_PORT, RELOAD_FORCE, RELOAD_CONCURRENCY, RELOAD_STAGGER_SECS
#                     — see reload-ports.sh (writer-first ordering, the
#                       writer-health gate, and rolling reader concurrency)
#
# ── SCRATCH DIR — must NOT be the HDB root ──────────────────────────────────
# embed_text.py's output (vectors CSV + <name>.map.csv, plus .part in-flight
# temporaries) goes to app/enrich, a DEDICATED volume/mount — never a subdir of
# app/hdb. hdb.q opens with `\l <hdbDir>`, and that walk PARSES every
# non-partition entry it finds, so a scratch file left in the HDB root makes
# every HDB start and .hdb.reload/.hdb.refresh fail with `'parse ...`. A
# leading dot does not hide it from the walk.
set -uo pipefail

if [ -z "${BASH_VERSION:-}" ]; then
  echo "ERROR: enrich-entrypoint.sh requires bash, not sh" >&2
  exit 1
fi

: "${ENRICH_INPUT:=}"
: "${ENRICH_INPUT_DIR:=}"
: "${ENRICH_DATE:=}"
: "${ENRICH_MODE:=append}"
: "${ENRICH_MAX_TOKENS:=8000}"
: "${ENRICH_FAKE:=}"
: "${ENRICH_REUSE:=}"
: "${ENRICH_EXTRA_ARGS:=}"
: "${ENRICH_KEEP:=}"
: "${ENRICH_REBUILD:=}"
: "${RELOAD_PORTS:=5012}"

# Sourced early (not just before use) so its RELOAD_WRITER_PORT/RELOAD_FORCE/
# RELOAD_CONCURRENCY/RELOAD_STAGGER_SECS default-assignments run before this
# script's `set -u` would otherwise reject referencing them unset.
# shellcheck source=./reload-ports.sh
source "$(dirname "${BASH_SOURCE[0]}")/reload-ports.sh"

SCRATCH=/opt/ra/app/enrich
[ -w "$SCRATCH" ] || {
  echo "ERROR: $SCRATCH is not writable by uid $(id -u) — run:" >&2
  echo "       mkdir -p \"\$RA_DATA_ROOT/enrich\" && chown 1000:1000 \"\$RA_DATA_ROOT/enrich\"" >&2
  exit 1
}

# The HDB sym file must exist before enrich-load.q's first .Q.en: this job can be a first writer
# of a fresh HDB alongside the stack's own writers (ensure-sym.sh: atomic, a no-op when sym is
# in place). Done before the embedding step so a damaged HDB is reported before the GPU time.
"$(dirname "${BASH_SOURCE[0]}")/ensure-sym.sh" /opt/ra/app/hdb || exit 1

FAKE_ARGS=()
[ "$ENRICH_FAKE" = "1" ] && FAKE_ARGS=(--fake)
REUSE_ARGS=()
[ "$ENRICH_REUSE" = "1" ] && REUSE_ARGS=(--reuse-embeddings)
# shellcheck disable=SC2206
EXTRA_ARGS=($ENRICH_EXTRA_ARGS)

reload_all() {
  local fn=refresh
  [ "$ENRICH_REBUILD" = "1" ] && fn=reload
  echo "── Reloading HDBs ($fn: $RELOAD_PORTS, writer=$RELOAD_WRITER_PORT) ──"
  reload_ports "$fn" "$RELOAD_PORTS"
}

# ── Multi-date mode (ENRICH_INPUT_DIR set) ──────────────────────────────────
# ENRICH_INPUT_DIR is a presence flag — the directory itself is always mounted
# at the fixed container path below (same convention as ENRICH_INPUT ->
# input.csv), so the host-side env var need not be readable inside the
# container (it usually names a host path compose already used to mount it).
INPUT_DIR=/opt/ra/input-dir
if [ -n "$ENRICH_INPUT_DIR" ]; then
  [ -d "$INPUT_DIR" ] || { echo "ERROR: ENRICH_INPUT_DIR is set but $INPUT_DIR is not a mounted directory" >&2; exit 1; }

  job_dates=()
  job_inputs=()
  job_outputs=()
  for csv in "$INPUT_DIR"/*.csv; do
    [ -e "$csv" ] || continue
    d="$(basename "$csv" .csv)"
    if [[ "$d" =~ ^[0-9]{4}\.[0-9]{2}\.[0-9]{2}$ ]]; then
      job_dates+=("$d"); job_inputs+=("$csv")
    else
      echo "  SKIP  $csv (filename is not YYYY.MM.DD)"
    fi
  done
  [ "${#job_dates[@]}" -gt 0 ] || { echo "ERROR: no <YYYY.MM.DD>.csv files in $INPUT_DIR" >&2; exit 1; }

  manifest="$SCRATCH/enrich-manifest-$$.tsv"
  # Cleanup on every exit path. .part temporaries are ALWAYS removed (partial
  # garbage that would poison a later --reuse-embeddings); the finished pairs
  # are removed on SUCCESS only, unless ENRICH_KEEP=1 — a failed run keeps them
  # so a step-2 error doesn't discard GPU time already spent.
  cleanup() {
    local rc=$?
    for out in "${job_outputs[@]+"${job_outputs[@]}"}"; do
      local mapout="${out%.csv}.map.csv"
      rm -f "$out.part" "$mapout.part"
      if [ "$rc" -eq 0 ] && [ "$ENRICH_KEEP" != "1" ]; then
        rm -f "$out" "$mapout"
      elif [ -f "$out" ]; then
        echo "     kept for re-run: $out (+ $mapout)"
      fi
    done
    rm -f "$manifest"
    exit "$rc"
  }
  trap cleanup EXIT

  for idx in "${!job_dates[@]}"; do
    d="${job_dates[$idx]}"
    out="$SCRATCH/enrich-$d.csv"
    job_outputs+=("$out")
    printf '%s\t%s\t%s\n' "$d" "${job_inputs[$idx]}" "$out" >> "$manifest"
  done

  echo "── Step 1/2: embed_text.py --manifest (model loaded ONCE, ${#job_dates[@]} dates) ──"
  python components/dual-mode/scripts/embed_text.py \
    --manifest "$manifest" \
    --max-tokens "$ENRICH_MAX_TOKENS" \
    "${FAKE_ARGS[@]+"${FAKE_ARGS[@]}"}" "${REUSE_ARGS[@]+"${REUSE_ARGS[@]}"}" \
    "${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}"
  embed_rc=$?
  [ "$embed_rc" -ne 0 ] && echo "(embed_text.py exited $embed_rc — loading whatever partitions did complete)"

  echo "── Step 2/2: enrich-load.q per partition ──"
  loaded=0
  failed=0
  for idx in "${!job_dates[@]}"; do
    d="${job_dates[$idx]}"
    out="${job_outputs[$idx]}"
    # A failed embed step leaves the PREVIOUS run's file at this fixed path —
    # only accept output actually written by THIS run (mtime newer than the
    # manifest), else we'd load stale vectors against new recordIDs.
    if [ "$embed_rc" != "0" ] && [ -f "$out" ] && [ "$out" -ot "$manifest" ]; then
      echo "  SKIP  $d (embed failed and $out predates this run — refusing stale vectors)"
      continue
    fi
    if [ ! -s "$out" ]; then
      echo "  SKIP  $d (no embed output — partition failed in step 1)"
      failed=$((failed + 1))
      continue
    fi
    echo -n "  LOAD  $d ... "
    if q components/dual-mode/src/enrich-load.q \
          -file "$out" -date "$d" -mode "$ENRICH_MODE" \
          -procName ENRICH_LOAD -hdbDir /opt/ra/app/hdb -schemaDir "${SCHEMA_DIR:-/opt/ra/samples/schemas:/opt/ra/components/dual-mode/schemas}" \
          < /dev/null; then
      echo "OK"; loaded=$((loaded + 1))
    else
      echo "FAILED"; failed=$((failed + 1))
    fi
  done

  if [ "$loaded" -gt 0 ]; then
    reload_all
  else
    echo "(nothing loaded — skipping reload)"
  fi

  echo "✓ enrich-batch complete: $loaded loaded, $failed failed (of ${#job_dates[@]})"
  [ "$failed" -eq 0 ] && [ "$embed_rc" -eq 0 ]
  exit $?
fi

# ── Single-file mode ─────────────────────────────────────────────────────────
[ -n "$ENRICH_DATE" ] || { echo "ERROR: set ENRICH_DATE env var (e.g. ENRICH_DATE=2026.04.17)" >&2; exit 1; }
[ -s /opt/ra/input.csv ] || { echo "ERROR: set ENRICH_INPUT env var to a non-empty host CSV path" >&2; exit 1; }

OUTPUT="$SCRATCH/enrich-$ENRICH_DATE.csv"
# embed_text.py names the map file by REPLACING the .csv suffix (and its
# in-flight temporaries by appending .part to each) — see
# components/dual-mode/scripts/embed_text.py process_file() and enrich-load.q's
# MAPFILE:(-4_FILE),".map.csv". Derive them the same way so cleanup actually
# matches what was written — NOT "$OUTPUT.map.csv", which is a different path
# and was never deleted by the original inline command.
MAPOUT="${OUTPUT%.csv}.map.csv"

trap 'rc=$?; rm -f "$OUTPUT.part" "$MAPOUT.part"; if [ "$rc" -eq 0 ] && [ "$ENRICH_KEEP" != "1" ]; then rm -f "$OUTPUT" "$MAPOUT"; elif [ -f "$OUTPUT" ]; then echo "     kept for re-run: $OUTPUT (+ $MAPOUT)"; fi; exit "$rc"' EXIT

echo "── Step 1/2: embed_text.py: $ENRICH_DATE (mode=$ENRICH_MODE) ──"
echo "     scratch: $OUTPUT (+ $MAPOUT)"
python components/dual-mode/scripts/embed_text.py \
  --input /opt/ra/input.csv \
  --output "$OUTPUT" \
  --date "$ENRICH_DATE" \
  --max-tokens "$ENRICH_MAX_TOKENS" \
  "${FAKE_ARGS[@]+"${FAKE_ARGS[@]}"}" "${REUSE_ARGS[@]+"${REUSE_ARGS[@]}"}" \
  "${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}"
embed_rc=$?
[ "$embed_rc" -eq 0 ] || { echo "ERROR: embed_text.py exited $embed_rc" >&2; exit "$embed_rc"; }

echo "── Step 2/2: enrich-load.q + reload HDBs ──"
q components/dual-mode/src/enrich-load.q \
  -file "$OUTPUT" \
  -date "$ENRICH_DATE" \
  -mode "$ENRICH_MODE" \
  -hdbDir /opt/ra/app/hdb \
  -schemaDir "${SCHEMA_DIR:-/opt/ra/samples/schemas:/opt/ra/components/dual-mode/schemas}" \
  -procName ENRICH_LOAD < /dev/null
load_rc=$?
[ "$load_rc" -eq 0 ] || { echo "ERROR: enrich-load.q exited $load_rc" >&2; exit "$load_rc"; }

reload_all
