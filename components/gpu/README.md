# GPU acceleration

Adds a GPU-resident CAGRA dense index (NVIDIA cuVS through the `kx.cuvs` module) as a second
selectable backend beside dual-mode's HNSW, served only by designated HDBs and chosen by callers
purely by index name (`cagra0`) through the same `.api.searchVec`; and carries `kx.gpu`
benchmarks of structured analytics (as-of joins, VWAP, sorts, matrix products) that need only
the core. No new process.

## Value to the system

HNSW on the CPU answers a dense search in a few milliseconds and scales with cores. A GPU graph
index changes the shape of the trade: builds that take minutes on the CPU take seconds, and
batched queries reach throughputs no CPU process can match, at the cost of a card, a VRAM
budget per serving process and a library stack (cuVS, its CUDA runtime, the module's conda
environment) that the rest of the stack never needs. This component keeps that cost at the
edge: everything is gated three times (`-buildIndex 1`, `-cuvsServe 1`, `CUVS_ENABLE=1`) so
only the HDBs you designate load the module, hold the graph and see the device; every other
process is unchanged, and a host without `kx.cuvs` keeps serving `hnsw0`/`bm25` and says why
`cagra0` is unavailable. It adds:

- **A second dense backend.** `cagra0` is built once from the vectors role (exact-duplicate
  vectors collapsed into one row with a posting list, degenerate vectors dropped), persisted to
  `CAGRA_INDEX_HOME` with its row-to-vectorID map, loaded lazily into VRAM, and served through
  `.hdb.search` with the same envelope as `hnsw0` plus `dupCount` (and the `vectorIDs`/`dates`
  posting lists on request).
- **Routing by designation.** A request naming the GPU index goes out as `searchVecGpu`: the
  core's gateway sends it to the hdb tier (the designated HDB); with query-scaling the router
  sends it only to workers advertising `cuvsCapable`, so one copy of the graph per GPU, never a
  fan-out onto the same card.
- **Tuning that is deployable.** The build knobs (`CUVS_BUILD_ALGO`, graph degrees,
  `nn_descent` iterations) and the search knobs (`CUVS_SEARCH_*`, or a per-call
  `searchParams` dict validated on the gateway) are the ones `tests/vbench/bench-cagra.q`
  sweeps, so a sweep winner is a config change.
- **Structured-analytics benchmarks.** `tests/cpu-vs-gpu/` and `tests/gpu-benchmark.q`
  measure `kx.gpu` 2.x (`.gpu.to`/`.gpu.xto`/`.gpu.from`, `.gpu.select`, `.gpu.aj`,
  `.gpu.xasc`, `.gpu.cov`; devices via `.gpu.cntDev`/`.gpu.memDev`) against the CPU on
  synthetic tick data; they stand on their own against the core.

Cost: a GPU per serving process (the graph plus the working set is resident; `CUVS_HDB_COUNT`
defaults to 1), the cuVS packaging below, and a build that is `O(N²/CUVS_INS_BATCH)` because
only the first insert builds and the rest extend. `cagra0` has no incremental append: it serves
the snapshot it was built from until the artifact is deleted and the writer rebuilds. Attach it
when dense-search throughput or build time on the CPU is the bottleneck; not before.

## What it adds

| | Core + dual-mode | With gpu |
|---|---|---|
| Dense indexes | `hnsw0` (CPU, RAM) | + `cagra0` (GPU, VRAM) on the designated HDB(s) |
| HDB capabilities | `vectorCapable`, `vectorWriter` | + `cuvsCapable` |
| GW targets | `searchVec`, `searchTokens` | + `searchVecGpu` (chosen by index name) |
| `.api.searchVec` params | `vector index n where n_overfetch includeVector` | + `includeDuplicates`, `searchParams` (validated CAGRA keys/enums) |
| Runtime directories | `aiu/<procName>` | + `CAGRA_INDEX_HOME` (`<name>.cagra`, `.kdb`, `.maps`) |
| Launch | `-buildIndex 1 -vectorWriter 1` | + `-cuvsServe 1` and a per-process `LD_LIBRARY_PATH` / `OMP_*` on the designated HDB(s) |
| Tooling | — | `cuvs-env.sh`, `cuvs-validate.q`, `cuvs-diagnose.q`, `cuvs-cagra-bench.q`, `vbench/`, `cpu-vs-gpu/`, `gpu-benchmark.q` |

## How it attaches

| Hook | File | Effect |
|---|---|---|
| `RA_EXT_HDB` (after dual-mode's) | `src/hdb-gpu-ext.q` | gates, `kx.cuvs` load (trapped), build/persist/load, `.hdb.capabilities[`cuvsCapable]`, `.hdb.searchBackends[cagra0]`, `.hdb.indexSources`, `.hdb.hooks.afterLoad`, a reader retry timer, `.hdb.cuvs.status[]` |
| `RA_EXT_GW` (after dual-mode's) | `src/api-ext.q` | `.api.searchTargetFor` (index name → `searchVecGpu`), `.api.validateSearchParams`, `.kxgw.addRoutedTarget[`searchVecGpu]` (routed: the designated HDB with the core alone, a `cuvsCapable` worker's `.qp.handlers` executor from `src/qp-ext.q` with query-scaling) |
| `RA_EXT_QR` / `RA_EXT_QP_i` | `src/qr-ext.q`, `src/qp-ext.q` | (query-scaling) `.qr.targetRequires[`searchVecGpu]:`vectorCapable`cuvsCapable`; the worker executor |
| `core_args` | `scripts/hooks.sh` | `-cuvsServe 1` on the core HDB, or on the first `CUVS_HDB_COUNT` vector worker HDBs |
| `core_env` | `scripts/hooks.sh` + `scripts/cuvs-env.sh` | `LD_LIBRARY_PATH=<libcuvs dir>` and `OMP_NUM_THREADS/OMP_PLACES/OMP_PROC_BIND` for those processes only |
| `verify` | `scripts/hooks.sh` | prints each designated HDB's `.hdb.cuvs.status[]` (never fails the startup) |

Requires `dual-mode` (resolved automatically):

```bash
./core/scripts/startup.sh -e .env -c gpu                   # core HDB serves cagra0
./core/scripts/startup.sh -e .env -c gpu,query-scaling -m 2 # worker HDB_0 serves it; CUVS_HDB_COUNT widens
```

### Packaging the GPU stack (what a server needs)

The reference comparison found these undocumented; they are what makes `cagra0` come up.

1. **Three tarballs, not one.** Keep the KDB-X distribution slim (`bin/ q/ lib/ mod/` with
   `kx.ai`, `kx.log`, `kx.printf`, `kx.rest`), and ship the GPU pieces separately so CPU-only
   processes and images never carry them: `mod/kx/gpu.li64.so` (the `kx.gpu` module, a bare
   file beside `mod/kx/ai`, about 28 MB for the 2.8 ada build) and `mod/kx/cuvs` (the `kx.cuvs` module) together
   with the `lib/` directory of the Miniforge/conda environment its installer creates
   (`libcuvs.so`, `libcuvs_c.so`, RAFT/RMM/CUDA runtime libraries). The deploy component's
   `gpu.Dockerfile` consumes exactly these three (`kdb-x.tgz`, `kdb-x-gpu.tgz`,
   `kdb-x-cuvs.tgz`). On bare metal, the module's own `install_deps.sh` produces the conda env;
   note its location in `CUVS_LIB_PATH`.
2. **`LD_LIBRARY_PATH` is scoped to one process.** `kx.cuvs` needs the conda `lib/` on
   `LD_LIBRARY_PATH`, but that directory also ships `libtinfo`/`libncurses`/`libssl` that shadow
   the system ones and break `clear`, `top` and TLS for every process that inherits it. So the
   env never exports `LD_LIBRARY_PATH`; it sets `CUVS_LIB_PATH` (a directory) and the launcher
   injects the variable into the designated HDB's `q` only (`comp_gpu_core_env`, via
   `cuvs_ld_assign`). One-off tools use `cuvs_run q …`. The GPU container does the same with
   `exec env LD_LIBRARY_PATH=… q …`.
3. **VRAM is per serving process.** Every HDB that serves `cagra0` holds its own copy of the
   graph (and cuVS's working set) on `CUVS_GPU_ID`, which is environment-global. `CUVS_HDB_COUNT`
   therefore defaults to 1; raise it only with one GPU per designated server (or a
   time-sliced device, see `components/deploy/k8s/gpu/`). An embedding model on the same card
   (the MCP server's `EMBED_DEVICE=cuda`) shares that budget. Build-time memory on the host is
   the corpus plus its normalised copy; `CUVS_INS_BATCH × dims × 4 B` is on the card at once.
4. **`libgomp`.** cuVS's CPU-side work is OpenMP; the CUDA runtime base image does not include
   `libgomp1`. The OMP pinning (`CUVS_OMP_*`) is applied to the designated HDB only.

## Mechanics

**Gates.** `hdb-gpu-ext.q` computes `CUVS_ENABLED = BUILD_INDEX and CUVS_SERVE and
CUVS_ENABLE=1`; the last test parses the value because `"1"~getenv` is always false (a char atom
against a char vector) — `tests/cuvs-enable-test.q` pins the expression. A non-designated HDB
registers `cuvsCapable` as false and a backend for the index name that returns a clear envelope
error, so a `cagra0` request never surfaces as an `.aiu` "index not found".

**Build.** The writer (`-vectorWriter 1`) with no artifact at `CAGRA_INDEX_HOME` reads the
vectors role, keeps rows whose vector has `EMBED_DIMS` entries, drops zero-norm/non-finite
rows, collapses exact duplicates (md5 fingerprint, re-checked for exactness) into one row each
with the full `vectorIDs`/`dates` posting list, normalises to unit length (cosine ≡ inner
product), inserts in `CUVS_INS_BATCH` chunks and writes `<name>.cagra`, `.kdb` and the `.maps`
sidecar. The sidecar is part of the artifact: a graph without it reads as absent. On load the
graph's row count must equal the map's, or the index refuses to serve.

**Search.** `.hdb.search` dispatches by index name: `cagra0` → `.hdb.cuvs.search`, which
normalises the query, merges `CUVS_SEARCH_*` defaults with the per-call `searchParams`,
enforces `itopk_size >= n`, drops CAGRA's sentinel neighbours and maps rows back to
vectorID/date/dupCount. `.hdb.search` then renames `__distance`, drops the posting lists unless
`includeDuplicates`, applies the post-search `where` and trims to `n`.

**Reload.** `.hdb.hooks.afterLoad[`gpuCagra]`: the writer rebuilds only when the artifact is
absent (delete `CAGRA_INDEX_HOME/<name>.*` and run
`components/batch-ingest/scripts/reload-hdb.sh -e <env> --rebuild` to rebuild after new dates;
verified: 100k vectors x 384 dims rebuilt and resident in 3.8 s end to end); a reader loads it
once it appears, also from a timer, and advertises `cuvsCapable` only then. Every HDB,
designated or not, lists `cagra0` in `.hdb.indexList` once the artifact exists on disk, so
`.api.listIndexes` is the same whichever query-scaling worker answers it. With query-scaling the
router learns a worker's new `cuvsCapable` from the worker's capability re-probe (one QP timer
tick, 5 s), so a `cagra0` request can be refused for up to 5 s after the HDB itself reports the
graph resident. A build the library rejects (e.g. fewer than 2 distinct vectors, "Cagra index
requires at least 2 vectors") is logged and `cagra0` stays unavailable; `hnsw0`/`bm25` serve on.

From a q client connected to the GW:

```q
r:.api.searchVec `vector`index`n!(v; `cagra0; 5)                        / vectorID date distance dupCount
r:.api.searchVec `vector`index`n`includeDuplicates!(v; `cagra0; 5; 1b)  / + vectorIDs dates
r:.api.searchVec `vector`index`searchParams!(v; `cagra0; `algo`search_width!(`MULTI_CTA;4))
.api.listIndexes[]                                                      / hnsw0, bm25, cagra0
```

**Benchmarks.** `tests/gpu-benchmark.q` (as-of join, VWAP, sort, covariance; `-nogpu` for
CPU-only) and `tests/cpu-vs-gpu/*.q` (`\l common.q`; run from that directory) need only
`kx.gpu`. `tests/cuvs-cagra-bench.q`, `tests/cuvs-validate.q` (self-query, recall against brute
force, agreement with `hnsw0`) and `tests/cuvs-diagnose.q` (why a build fails on a corpus;
read-only) need `kx.cuvs` and run on the GPU host through `cuvs_run` (a shell function: put it
first, `cuvs_run timeout 300 q …`, never `timeout cuvs_run …`). `tests/vbench/` is the
comparable HNSW-vs-CAGRA harness (`make-fixture.q`, `bench-cagra.q`, shared `lib.q`).

```bash
source components/gpu/scripts/cuvs-env.sh
cuvs_run q components/gpu/tests/cuvs-validate.q -hdb $HDB_DIR -persisted $CAGRA_INDEX_HOME/cagra0 -queries 200 -kval 10
cuvs_run q components/gpu/tests/cuvs-validate.q -hdb $HDB_DIR -date 2025.07.02 -buildAlgo IVF_PQ     # in-process rebuild
cuvs_run q components/gpu/tests/cuvs-cagra-bench.q -hdb $HDB_DIR -date 2025.07.02 -queries 1000 -kval 10 -out :/path/stem
cuvs_run q components/gpu/tests/cuvs-diagnose.q -procName CUVS_DIAG -hdbDir $HDB_DIR -date 2025.07.02 -trybuild 50000
```

`cuvs-validate.q -persisted` reads the corpus the way the HDB build does (partitions oldest
first, degenerate rows dropped, exact duplicates collapsed to their first occurrence), so its row
positions line up with the artifact the component wrote; its HNSW-agreement step runs only inside
a process that holds the AIU library and SKIPs otherwise. `cuvs-cagra-bench.q -out` takes an
hsym-style stem (`:/path/stem`). Verified on an NVIDIA L4 (`kx.cuvs` 1.0.0, libcuvs 25.10,
CUDA 13.1) with 100k distinct 384-dim vectors (i.i.d. synthetic, from `enrich.sh --fake`):
IVF_PQ build 2.6 s, nn_descent 3.5 s; artifact 171 MB `.cagra` + 17 MB `.maps`; 516 MiB VRAM
resident in the serving HDB, 1.56 GiB peak during a build; batched search 23k QPS at k=10,
single query 0.44 ms (IVF_PQ) / 0.62 ms (nn_descent) in-process, 0.57 ms through the GW
(`hnsw0`: 0.33 ms); recall@10 against brute force 0.52 (IVF_PQ, itopk 128), 0.80 (itopk 512),
0.87 (nn_descent) — `hnsw0` scores 0.56 on the same structureless corpus, and on real MiniLM
embeddings both reach 0.96-0.98 with a 0.97 top-10 overlap and identical top-1 hits. The GPU
path wins on build time and batched throughput; `.api.searchVec` is one query per call, so a
single interactive search is not faster than `hnsw0`.

## Composed with

- **dual-mode**: required; `hnsw0`/`bm25` are unaffected whether or not `cagra0` is available.
- **query-scaling**: `CUVS_HDB_COUNT` of the first `VECTOR_HDB_COUNT` worker HDBs are designated
  (`HDB_0` first, the index writer); the router sends `searchVecGpu` only to `cuvsCapable`
  workers and reports "no QP workers available for target searchVecGpu" otherwise.
- **doc-ingest**: ingested chunks reach `hnsw0` incrementally; `cagra0` sees them after a
  rebuild.
- **mcp**: `kdbx_search … index="cagra0"` and `search_params` pass straight through.
- **deploy**: `gpu.Dockerfile`, the Compose GPU overlay and the chart's `cuvs` block package
  the three tarballs and the scoped library path.

## Trade-offs

- No incremental append: rebuild (minutes at scale) to see new dates in `cagra0`.
- One graph copy per serving process on one card; the designation, not the index name, decides
  who serves it.
- Duplicate collapse means `n` counts distinct contents; use `includeDuplicates` when the
  posting list matters ("who else received this note").
- The library stack is heavy and version-coupled (CUDA runtime, cuVS, RAFT); keep it in its
  own tarball and image.

## Testing

```bash
python3 components/gpu/tests/run_e2e.py            # core + query-api + batch-ingest + dual-mode + gpu
python3 components/gpu/tests/run_e2e.py --scaled   # + query-scaling, 2 workers; HDB_0 designated
q components/gpu/tests/cuvs-enable-test.q          # the gate logic alone, no stack
```

The suite checks the gate logic, the gateway routing and validation, the HDB designation, and
then — on a host with `kx.cuvs`, `libcuvs` and a GPU — the build, persistence, `cuvsCapable`,
`.api.listIndexes`, self-retrieval through `cagra0`, posting lists and per-call parameters;
without `kx.cuvs` those checks are skipped and the clean degradation is checked instead. The
`kx.gpu` benchmarks run on the GPU when the module loads and CPU-only otherwise. The scaled
variant also checks the router's `searchVecGpu` requirement and a non-designated worker.

Expected counts: on macOS (no `kx.gpu`, no `kx.cuvs`) 50/50 with 2 SKIPs (the CAGRA path and
the cpu-vs-gpu comparison), 52/52 with the same 2 SKIPs scaled. On an NVIDIA L4 with `kx.gpu`
2.8.0 and `kx.cuvs` 1.0.0 the suite proved 61/61 (plain) and 66/66 (scaled) with 0 SKIPs: the
writer built and persisted the graph on the refresh, the HDB became `cuvsCapable`, `cagra0`
listed beside `hnsw0` from every worker, the corpus vector retrieved itself through `cagra0`,
posting lists and per-call `searchParams` worked, the non-designated worker still answered a
clean envelope; `gpu-benchmark.q` ran on the device — `aj` 21x faster warm, sort 5.6x, VWAP
2.5x against the CPU — and the cpu-vs-gpu VWAP results matched.

## Diagram

![gpu](../../arch/gpu.drawio.png)

Generated from `arch/fragment.drawio` by `arch/compose.sh -c gpu`.
