#!/bin/bash
# components/gpu/scripts/hooks.sh — lifecycle hooks (sourced by core/scripts/lib/launch.sh)
#
# Attaches by: extending the GW with the GPU routing (api-ext.q: a request naming the CAGRA
# index goes out as `searchVecGpu); extending the HDBs with the CAGRA backend (hdb-gpu-ext.q,
# which activates only behind its three gates: -buildIndex 1, -cuvsServe 1, CUVS_ENABLE=1);
# designating which HDBs serve the GPU index (-cuvsServe 1 on the core HDB, or on the first
# CUVS_HDB_COUNT vector worker HDBs when query-scaling is attached); and giving ONLY those
# processes the cuVS library path and OpenMP pinning through the launcher's per-process
# environment hook. With query-scaling the router learns the `searchVecGpu` requirement
# (qr-ext.q) and the workers the executor (qp-ext.q).

GPU_DIR="components/gpu"
GPU_SCALED=""
# shellcheck disable=SC1091
. "$RA_HOME/$GPU_DIR/scripts/cuvs-env.sh"

# Is HDB "$1" a designated cuVS server?
comp_gpu_i_designated() {
  local i
  case "$1" in
    HDB) [ -z "$GPU_SCALED" ] ;;
    HDB_[0-9]*)
      i=${1##*_}
      [ -n "$GPU_SCALED" ] && comp_dual_mode_i_is_vector "$i" && [ "$i" -lt "${CUVS_HDB_COUNT:-1}" ] ;;
    *) return 1 ;;
  esac
}

comp_gpu_i_designated_list() {
  local i n out=""
  if [ -z "$GPU_SCALED" ]; then out="HDB"; else
    n=$(comp_query_scaling_i_workers)
    for ((i=0; i<n; i++)); do comp_gpu_i_designated "HDB_$i" && out="$out HDB_$i"; done
  fi
  echo "${out# }"
}

comp_gpu_env() {
  local i n libdir
  ra_add_ext GW  "$GPU_DIR/src/api-ext.q"
  ra_add_ext HDB "$GPU_DIR/src/hdb-gpu-ext.q"
  case " $RA_COMPONENTS " in
    *" query-scaling "*)
      GPU_SCALED=1
      n=$(comp_query_scaling_i_workers)
      ra_add_ext QR "$GPU_DIR/src/qr-ext.q"
      for ((i=0; i<n; i++)); do
        ra_add_ext "HDB_$i" "$GPU_DIR/src/hdb-gpu-ext.q"
        ra_add_ext "QP_$i"  "$GPU_DIR/src/qp-ext.q"
      done ;;
  esac
  libdir=$(cuvs_lib_dir 2>/dev/null) || libdir="not found (set CUVS_LIB_PATH)"
  echo "  GPU:              [index $CUVS_INDEX_NAME on $(comp_gpu_i_designated_list), CUVS_ENABLE=$CUVS_ENABLE, GPU $CUVS_GPU_ID, libcuvs: $libdir]"
}

# The GPU-server designation for the designated HDBs only
comp_gpu_core_args() {
  if comp_gpu_i_designated "$1"; then echo "-cuvsServe 1"; fi
}

# Per-process environment for the designated HDBs only: libcuvs on LD_LIBRARY_PATH (never
# exported globally — conda's libtinfo/libncurses would shadow the system ones for every child)
# and the OpenMP pinning for the CPU side of the graph build
comp_gpu_core_env() {
  if comp_gpu_i_designated "$1"; then
    echo "OMP_NUM_THREADS=${CUVS_OMP_THREADS:-8} OMP_PLACES=${CUVS_OMP_PLACES:-cores} OMP_PROC_BIND=${CUVS_OMP_PROC_BIND:-spread} $(cuvs_ld_assign 2>/dev/null)"
  fi
}

# Report whether the designated HDB(s) serve the GPU index; never fail the startup (a host
# without kx.cuvs still runs hnsw0/bm25, and a cold writer builds the graph first)
comp_gpu_verify() {
  local n port r
  for n in $(comp_gpu_i_designated_list); do
    port=$(ra_port_of "$n" 2>/dev/null) || continue
    r=$(q -q <<EOF 2>/dev/null
h:@[hopen;\`::$port;0Ni]; r:\$[null h;"unreachable";@[h;".hdb.cuvs.status[]";"no gpu extension loaded"]]; -1 r; exit 0
EOF
)
    printf '  GPU index on %-8s %s\n' "$n:" "$r"
  done
}
