# ai_utilities.q audit — how much of the vendored `.aiu` layer Tick-X still needs

Date: 2026-10-30. Scope: `components/dual-mode/utils/ai_utilities.q` (6,485 lines, `.aiu.VERSION:"1.2.9"`, byte-identical to `/Users/nsansone/Git/delivery/bmo-ai/utils/ai_utilities.q` and to the dual-mode reference's `dual-mode/utils/ai_utilities.q`) versus the `kx.ai` module shipped with KDB-X (`~/.kx/mod/kx/ai`: `hnsw flat ivf pq bm25 fuzzy dtw hybrid tss`). Read-only audit; nothing outside this report was modified.

## 1. Summary and recommendation

**Verdict: replace, do not trim.** Tick-X touches 10 `.aiu` entry points (`AIUROOT`, `createDatabase`, `deleteTable`, `createTable`, `insertData`, `i.recover`, `registry`, `loadTable`, `setIndexParams`, `dbPath`, `search`), all from one file (`components/dual-mode/src/hdb-ext.q`), plus `search`/`registry` from the GPU fallback and a GPU validation script; the MCP server only mentions `.aiu` in comments and prose. For Tick-X's configuration — one `hnsw` index on one non-partitioned table, `inMemory:0b`, no WAL, no search options — every one of those calls reduces to `.ai.hnsw.put` / `.ai.hnsw.search` plus bookkeeping Tick-X already writes for itself for BM25 and CAGRA.

- A mechanical trim does not pay: the transitive closure from those entry points is 249 of 353 definitions, 3,428 of 4,214 definition lines (53% of the file, 81% of its code), because `insertData`/`loadTable`/`search` drag in WAL, partitions, the `.z.ts` tail-fold controller, segmented graphs, mmap levels and artefact digests. An `aiu-lite.q` would still be ~3,500-4,500 third-party lines and still not a shipped module.
- `kx.ai` 1.0 has no HNSW save/load API, but the graph is plain q data: `set`/`get` and `-8!`/`-9!` round-trip it with identical search results, and `.ai.hnsw.put[embs;hnsw;new;...]` appends synchronously (verified on this host, section 5a). `.ai.bm25.write` exists for BM25 (section 5b). So the only thing a wrapper must supply is ~250-350 lines of persist/load/append/envelope — option (c), a Tick-X-owned `.hdb.index` layer, estimated 3-4 days including Linux reruns.
- The "local patch" the reference `hdb.q:123` warns about (the `efs:n|...` floor in `.aiu.i.searchIndex`) is present at `ai_utilities.q:5220` in a copy that is byte-identical to the bmo-ai delivery and the reference — it is upstream 1.2.9 behaviour, not a Tick-X diff; nothing needs re-applying (section 6).
- Parity is proven by the existing suites (dual-mode 66/66 and 69/69, oracle api-test 68/68, doc-ingest 56, gpu 51/51 on Linux) because none of them pins `.aiu`-specific neighbour ids or messages; add one small unit test for the new layer and a one-off recall-overlap comparison (section 8).

## 2. Referenced-symbol inventory (true `.aiu.*` references outside ai_utilities.q)

Method: `grep -rnoP '(?<!hdb)\.aiu\.[A-Za-z0-9_.]+' core components tests samples`, excluding `ai_utilities.q` itself and the captured `e2e-results/proclogs/startup.log` files (those only echo the library's own startup banner, which advertises `.aiu.quickCreate/quickInsert/quickSearch`). The negative look-behind matters: a naive `\.aiu\.` grep returns ~110 hits in `hdb-ext.q`, but ~80 of them are Tick-X's own `.hdb.aiu.*` namespace (`.hdb.aiu.dims/metric/M/efC/efS/ready/schema/idxDef/indexedIDs/indexVectors/loadOrBuild/loadShared/addIncremental/applyEfSearch`), not library symbols.

| Symbol | Kind | Referenced at | Use |
|---|---|---|---|
| `.aiu.AIUROOT` | variable (set before `\l`) | `components/dual-mode/src/hdb-ext.q:45` | root dir `<parent of hdbDir>/aiu/<procName>`; library validates it and takes `AIUROOT/.lock` |
| `.aiu.createDatabase` | function | `hdb-ext.q:133` | `default` database (idempotent, errors swallowed) |
| `.aiu.deleteTable` | function | `hdb-ext.q:132` | wipe before full rebuild |
| `.aiu.createTable` | function | `hdb-ext.q:134` | schema `vectorID:C, date:d, vector:E`, one `hnsw` index `hnsw0` (dims/M/efConstruction/metric), `inMemory:0b` |
| `.aiu.insertData` | function | `hdb-ext.q:159` (full build), `hdb-ext.q:279` (incremental) | bulk insert → builds HNSW and persists splayed data + graph; incremental insert (rebuild:0b) |
| `.aiu.i.recover` | internal function | `hdb-ext.q:185`, `hdb-ext.q:218` | scan AIUROOT for persisted table metadata, repopulate `.aiu.registry` |
| `.aiu.registry` | variable (read) | `hdb-ext.q:186,187,195,219,220,227`; `components/gpu/tests/cuvs-validate.q:49,149,152` | existence check `default`/vectors table; read `[db][tbl]`data` for vectorID high-water mark; GPU test reads `indexObjects` |
| `.aiu.loadTable` | function | `hdb-ext.q:191`, `hdb-ext.q:224` | mmap persisted splay + load `aiuidx_hnsw0` graph (writer fast path, reader load) |
| `.aiu.setIndexParams` | function | `hdb-ext.q:108` | apply query-time `efSearch` to the loaded hnsw0 object |
| `.aiu.dbPath` | function | `hdb-ext.q:292` | `AIUROOT/default` directory for Tick-X's own BM25 file (`default/bm25`) |
| `.aiu.search` | function | `hdb-ext.q:482` (default backend), `components/gpu/src/hdb-gpu-ext.q:326` (fallback when CAGRA not resident), `components/gpu/tests/cuvs-validate.q:16,159`, MCP python/text (`components/mcp/kdb-x-mcp-server/src/mcp_server/tools/kdbx_search.py:46,53,190,213`, `kdbx_hybrid_search.py:44`, `resources/kdbx_query_guidance.txt:103`) | the search call: `database`table`vectors`n(`searchParams)` → envelope `success`result`error` with `__distance` |
| `.aiu.i.searchIndex` | internal (comment only) | `hdb-ext.q:96,362` | documents the `efs:n|...` floor and bm25 k clamp — no call |
| `.aiu.i.incInsertGlobalIdx` | internal (comment only) | `hdb-ext.q:261` | explains that incremental insert does NOT `.ai.hnsw.put` (tail + background fold) — no call |
| `.aiu.i.bm25AppendRepair` | internal (comment only) | `hdb-ext.q:393` | Tick-X re-implements the `noccurs` repair itself — no call |
| `.hdb.aiu.indexedIDs` (Tick-X, not library) | variable | `components/dual-mode/tests/e2e-test.q:172`, `components/doc-ingest/tests/e2e-test.q:119`, `tests/oracle/e2e_oracle.py:572-573`, helm dashboard json:154 | tests/metrics read Tick-X's own high-water mark; no library dependency |

Files that do NOT reference `.aiu` directly (they go through `.hdb.*`): `components/doc-ingest/src/ingest.q`, `components/dual-mode/src/enrich-load.q`, everything under `core/`, `samples/`. The BM25 index in `hdb-ext.q:288-413` is already built on raw `.ai.bm25.put/.score` with Tick-X's own `-8!` persistence — it does not use `.aiu` at all except `.aiu.dbPath` for the directory.

Net: **10 library entry points** (`AIUROOT`, `createDatabase`, `deleteTable`, `createTable`, `insertData`, `i.recover`, `registry`, `loadTable`, `setIndexParams`, `dbPath`, `search`) out of 52 public + 301 internal definitions; only one index type (`hnsw`), one database (`default`), one table, `inMemory:0b`.

## 3. Classification of each referenced function

Legend: **W** = thin wrapper over a `kx.ai` call; **P** = persistence/metadata layer (on-disk layout, registry, locks, sidecars); **E** = search envelope / result shaping; **A** = genuinely absent from `kx.ai`.

| `.aiu` symbol | Lines (def) | Class | What it actually does (ai_utilities.q) | `kx.ai` equivalent |
|---|---|---|---|---|
| `.aiu.AIUROOT` | 15-20 | P | root dir; `validatePath` rejects shell metacharacters; `acquireLock` writes `AIUROOT/.lock` (pid/host/ts) at load and chains `.z.exit` to release it | none (kx.ai has no notion of a data root) |
| `.aiu.registry` | 77 | P | in-memory dict `db -> tbl -> tMeta` (13 keys: schema, indexes, partitionColumn, indexObjects, partData, partIndexes, partRows, rowCount, data, inMemory, walMode, legacyNames, unloadedRows); `.hdb.aiu.loadOrBuild/loadShared` read `[db][tbl]`data` to get the vectorID list back | none |
| `.aiu.createDatabase` (1016-1035) | 20 | P | name validation (reserved words, case-fold collision), registry entry, `mkdir -p AIUROOT/<db>` | none |
| `.aiu.deleteTable` (1176-1195) | 20 | P | `rm -rf` table dir + partition subdirs, registry removal, WAL truncate, fold-rate clear | none |
| `.aiu.createTable` (1058-1159) | 102 | P | name/schema/index-def/index-param validation (M, efConstruction, efSearch int32 ceiling, dims, metric), partition/WAL options, builds tMeta, `rm -rf` stale dir, `mkdir`, writes `aiumeta` (schema, indexes, version, commit, rowCount, md5 fingerprint, colBytes) | none; the HNSW build itself happens later in insertData |
| `.aiu.insertData` (4208-4438) | 231 | P + W | payload shape/schema/dims/NaN validation, `"e"$` coercion, append to `tMeta`data`; first insert → `.aiu.rebuildIndexes` → `.aiu.i.buildIndexFromData` → **`.ai.hnsw.put[();();vecs;metric;M;1%log M;efC]`** (segmented above `hnswSegCap`); later inserts → `.aiu.i.incInsertGlobalIdx` which for hnsw does NOT call `.ai.hnsw.put` but appends to a searchable exact-scan tail and arms a `.z.ts` fold (AIS-112/125); then `.aiu.persistTable` (fold tail to completion, atomic staging-dir splay write, `aiuidx_hnsw0` object file, optional `aiuseg_`/`aiugraph_` sidecars by mmapLevel, `aiumeta`, WAL) | `.ai.hnsw.put` (new and append: `put[embs;hnsw;newVecs;...]` extends an existing graph) |
| `.aiu.i.recover` (2200-2460) | ~260 | P | walk `AIUROOT/*/*/aiumeta`, reconcile interrupted `.tmp`/`.old` swaps and partitioned stages, register tables as unloaded stubs, warn on case-fold collisions and orphan dirs; run unconditionally at library load | none |
| `.aiu.loadTable` (3897-4025) | 129 | P | `loadSplayed`: `.d`/`aiumeta` integrity checks (colBytes, rowCount, md5), `get` the splay, de-enumerate, `loadPersistedIndexes` → `loadOnePersistedIndex` → `hnswIdxFromPayload` (shape check of graph vs rowCount, rebuild fallback, mmap-level sidecars, segment reassembly), WAL replay, legacy-name warnings | none for load; the graph is a plain q object (see section 5) |
| `.aiu.setIndexParams` (1425-1480) | 56 | P | validates `efSearch` through the createTable validator, upserts the index def and every live index object, logs; durable only on next persist | none (`efs` is a per-call argument to `.ai.hnsw.search`) |
| `.aiu.dbPath` (881) | 1 | P | `` ` sv AIUROOT,db `` | none |
| `.aiu.search` (5506-5644) | 139 | E + W | param/width/option validation; per index name → `.aiu.i.searchAllIndexes` → `.aiu.i.searchOneIndex` → `.aiu.i.searchIndex` (5207-5320): `efs:n|efSearch default 2*n`, per-segment **`.ai.hnsw.search`/`.ai.hnsw.filterSearch`** fan-out under a peach guard, exact `tailScan` of unfolded rows, distance merge, exact backstop when filterSearch under-returns; result = `data ids ,' __distance` (or `idx`dist` when indexOnly); multi-index → `.ai.hybrid.rrf/wrrf`; envelope `success`result`error` | `.ai.hnsw.search`, `.ai.hnsw.filterSearch`, `.ai.hybrid.rrf/wrrf`, `.ai.flat.search` |

Not referenced by Tick-X at all but reachable through the above (and therefore carried along): partitioned tables (`partitionColumn`, `partData`, `partIndexes`), WAL mode (`walMode`, `.wal` files, replay/compaction generations), ivf/ivfpq/flat/qFlat/bm25 index types inside `.aiu`, `options.filter` / `partitions` / `weights` / `scores` / `indexOnly` search options, `mmapLevel` 1/2 sidecar files, the `.z.ts` background fold with its duty-cycle controller, peach guard, process lock, case-fold name collision rules (AIS-423/424/427/435/436), artefact digests (AIS-343).

Tick-X-side features that already bypass `.aiu`: the BM25 index (`hdb-ext.q:288-413`) uses raw `.ai.bm25.put/.score` with its own `-8!`/`mv` persistence and `noccurs` repair; the GPU CAGRA backend (`hdb-gpu-ext.q`) has its own build/persist/load and only falls back to `.aiu.search`; the `where`-filter, overfetch, `__distance` rename, `includeVector`/`includeDuplicates` trimming all happen in `.hdb.search` (`hdb-ext.q:469-497`), not in `.aiu`.

## 4. Reachability numbers

Method: `scratchpad/reach.py` parses every column-0 `.aiu.<name>:` definition (353 definitions = 52 public + 301 `.aiu.i.*`; 4,214 definition lines; the remaining 2,271 lines of the 6,485 are banner comments, blank lines and top-level statements such as knob defaults and the startup block) and follows `.aiu.*` references inside bodies (comments stripped) transitively from the 10 Tick-X entry points.

| | definitions | definition lines | share of 6,485 |
|---|---|---|---|
| Level 0 (entry points: createDatabase, deleteTable, createTable, insertData, i.recover, loadTable, setIndexParams, dbPath, search, registry) | 10 | 806 | 12% |
| + level 1 (direct callees: err/ok/log/dget/paramErr, validators, persistTable, rebuildIndexes, loadSplayed/loadPartitioned, incInsertGlobalIdx, searchAllIndexes, WAL replay/finish/truncate, tailArm, recoverSwap/recoverPartTable ...) | 79 | 1,625 | 25% |
| + level 2 (persistTableCore, atomicPersistSplayed, persistIndexToDir, loadOnePersistedIndex, hnswIdxFromPayload, buildIndexFromData, searchIndex, tailScan, flatScan, fold machinery, lock, artefact digests ...) | 141 | 2,404 | 37% |
| full transitive closure (7 levels) | 249 | 3,428 | 53% |
| **unreachable from Tick-X** | **104** | **786** | — |

Unreachable public API (32 of 52): `query`, `updateData`, `deleteData`, `batchSearch` (reachable only via a comment-free mention — it is referenced in `search`'s error text; counted at level 1 by the script), `getTable/getTableInfo/getIndexInfo/getDatabase/getDatabaseInfo/getAllDatabasesInfo/listTables/listDatabases/deleteDatabase`, `buildIndex`, `recover` (public envelope), `persistBM25Index`, `quickCreate/quickCreateMem/quickInsert/quickSearch`, `normalize`, `tssSearch/tssDist/dtwSearch/fuzzySearch/fuzzyDist/anomaly/anomalyi`, `health`, `gw/gwMap/serve/stop` (the IPC gateway and `.z.pg/.z.ps/.z.ph/.z.pp` lockdown).

Reading: a mechanical "trim to the reachable subset" still keeps ~3,400 definition lines plus the comments that explain them (realistically ~4,500-5,000 lines once banners are kept), because `insertData` and `search` drag in the whole WAL / partition / tail-fold / segment / mmap-level / artefact-digest machinery through `persistTable`, `loadTable` and `searchIndex`. The reachable set is 81% of the library's code even though Tick-X uses one index type, one table, no partitions, no WAL and no search options. The fraction of the reachable code that Tick-X's configuration actually *executes* is far smaller: non-partitioned, `inMemory:0b`, `walMode:0b`, hnsw only, no filter/partitions/weights/scores — on the order of 600-900 lines of real work (validation + hnsw build/append + splay write/read + graph object write/read + envelope).

## 5. kx.ai coverage (what the shipped module gives us, with citations)

Module present locally at `~/.kx/mod/kx/ai` (`init.q` exports `.ivf` and `hnsw flat tss bm25 fuzzy dtw hybrid`; `key .ai` → `` `ivf`pq`hnsw`flat`tss`bm25`fuzzy`dtw`hybrid ``). Sub-namespaces as loaded on this host:

- `.ai.hnsw`: `` `del`upd`put`search`filterSearch`normalize ``
- `.ai.bm25`: `` `put`score`search`psearch`write ``
- `.ai.flat`: `` `search`seq`normalize ``
- `.ai.ivf`: `` `train`predict`put`del`upd`search`topq ``
- `.ai.hybrid`: `` `wrrf`rrf ``
- `.ai.tss`: `` `tss`tssdist`anomaly`anomalyi ``; `.ai.fuzzy`: `` `utils`dist`search ``; `.ai.dtw`: `` `filterSearch`search`searchRange ``

From the `kdbx-knowledge:kdbx` skill's `ai-reference.md` (`/Users/nsansone/.claude/plugins/cache/kx-skills/kdbx-knowledge/0.2.0/skills/kdbx/ai-reference.md`):

- HNSW create/append: `.ai.hnsw.put[embs; hnsw; vecs; metric; M; ml; ef]` — "`embs` real[][] existing vectors (() for new index)", "`hnsw` existing HNSW object (() for new index)", returns `(dict[];dict[])`. Passing the existing `embs` and `hnsw` **appends** — this is the incremental insert `.aiu` chose not to call synchronously.
- HNSW search: `.ai.hnsw.search[embs; hnsw; q; k; metric; efs]`, `.ai.hnsw.filterSearch[...; ids]`, `.ai.hnsw.del`, `.ai.hnsw.upd`. Gotcha quoted: "`embs` and `hnsw` stored separately — hnsw is graph only", "Metric mismatch between put/search → silent wrong results".
- **HNSW persistence: there is no `.ai.hnsw.write/read`.** The graph is an ordinary q object (`(dict[];dict[])`), so `set`/`get` or `-8!`/`-9!` persist it; `embs` must be persisted alongside (that is exactly what `.aiu` does: `aiuidx_hnsw0` is `set` of a dict `obj`rowCount`type`artefacts`, and the vectors are the splayed `vector` column — `ai_utilities.q:2723-2830`, `3613-3700`). Empirical check in section 5a below.
- **BM25 persistence exists in kx.ai**: `.ai.bm25.write[path; index; indexName] → symbol[]` ("Persist to disk") and `.ai.bm25.psearch[indexName; q; k; ck; cb; parts]` ("Search partitioned on-disk index"). Tick-X's BM25 persist (`hdb-ext.q:299-320`, `-8!` tuple of idx/vectorIDs/dates) predates/ignores this; it is a candidate for simplification but not a dependency on `.aiu`.
- Hybrid: `.ai.hybrid.rrf[results; const]`, `.ai.hybrid.wrrf[results; weights; const]` — the fusion `.aiu.search` uses for multi-index requests; Tick-X's MCP `kdbx_hybrid_search` fuses in Python, and `.hdb.search` is always single-index, so this path is unused.
- Flat: `.ai.flat.search[embs; q; k; metric]` — what `.aiu.i.tailScan`/`flatScan` wrap for the unfolded tail and the exact backstop.

What kx.ai does **not** provide (the genuine value of a wrapper): a data root / table registry; schema + id column alongside the vectors; atomic persist/load of (vectors, ids, graph) with a staleness check; incremental append bookkeeping (which rows are already in the graph); multi-process reader/writer sharing of one on-disk copy; the `success`result`error` envelope; parameter validation (efSearch >= n floor, int32 ceiling, dims/metric match). All of these are small for Tick-X's single-table, non-partitioned, writer+readers layout, and Tick-X already implements most of them for BM25 (`hdb-ext.q:288-413`) and CAGRA (`hdb-gpu-ext.q`) without `.aiu`.

### 5a. Empirical check of kx.ai persistence (this host, kx.ai from `~/.kx/mod/kx/ai`, scratchpad `rt_probe.q`)

- `.ai.hnsw.put[();();vecs;`CS;32;1%log 32;64]` returns a 2-item general list (`type 0h`, parts `0 0h`), i.e. plain q data.
- `(path) set h` / `get` round trip: `.ai.hnsw.search` on the reloaded graph+embeddings returned results identical (`~`) to the live object. `set` writes the object as `hnsw0` + `hnsw0#` (anymap sidecar) — the same two-file shape `.aiu`'s `aiuidx_hnsw0` has, and the reason Tick-X's BM25 persist chose `-8!` into one file.
- `-8!`/`-9!` byte round trip: identical results too (1.18 MB for 2,000x16 — a single file, rename-atomic).
- Incremental `.ai.hnsw.put[vecs;h;more;`CS;32;1%log 32;64]` on the existing graph: the appended row's own vector returns itself as top-1 — the synchronous append works and needs no tail/fold layer.
- BM25: see the `bm_probe.q` note appended below.

## 6. The "local patch" in the dual-mode reference `hdb.q`

`/Users/nsansone/Git/reference-architectures/dual-mode-reference-architecture/dual-mode/src/hdb.q:117-123` says, about the efSearch default: "the library then defaults to 2*n at search time, floored at n — see .aiu.i.searchIndex: `efs:n|dget[idxObj;`efSearch;2*n]`, a floor we patch into the vendored ai_utilities.q ourselves — reapply on every vendor upgrade". Tick-X carried the same comment verbatim into `components/dual-mode/src/hdb-ext.q:95-97`.

Findings:

- The floor **is present** in Tick-X's copy: `components/dual-mode/utils/ai_utilities.q:5220` reads `efs:n|.aiu.i.dget[idxObj;`efSearch;2*n];   / never below n (HNSW requires efSearch>=n)`.
- All three copies are **byte-identical** (`diff -q` of Tick-X's, the reference's and `/Users/nsansone/Git/delivery/bmo-ai/utils/ai_utilities.q` prints nothing; all 6,485 lines, `.aiu.VERSION:"1.2.9"`). So the floor is in the upstream 1.2.9 delivery, not a Tick-X-only patch — the "reapply on every vendor upgrade" warning is stale and there is no local diff to carry. A vendor upgrade would still have to be checked for the floor, but there is nothing to re-apply today.
- Also stale in that comment block: the hand-rolled `indexObjects` amend it describes was already replaced by `.aiu.setIndexParams` (AIS-515) at `hdb-ext.q:106-112`.

Other library behaviours worth knowing because they run at `system"l ",AIU_LIB` time (`ai_utilities.q:6475-6485`): `.aiu.i.acquireLock[]` (creates `AIUROOT`, writes `.lock`, refuses to load if another live pid holds it — the reason each HDB gets its own `AIUROOT` with a `default/` symlink, `hdb-ext.q:32-45`), `.aiu.i.recover[]` (full disk walk), chaining of `.z.exit`, and a banner printed to stdout. The tail fold arms `.z.ts` only through `.aiu.i.armTimer`, which composes with Tick-X's `core/utils/timer.q` dispatcher rather than clobbering it; with `inMemory:0b` every `insertData` persists, and `persistTable` folds the tail to completion first, so in Tick-X's configuration the fold effectively runs synchronously inside `insertData` anyway (banner at `ai_utilities.q:1499-1503`).

### 5b. BM25 probe (`bm_probe.q`)

`.ai.bm25.put[()!(); 1.25e; 0.75e; docs]` returns a dict `` `token`document`stats ``; `.ai.bm25.write[root; idx; `bm25idx]` wrote three splayed files `bm25idxtoken`, `bm25idxdocument`, `bm25idxstats` under root (a `get` of each rebuilds the dict). `.ai.bm25.psearch` expects the index to be loaded as partitioned variables (it signalled `'bm25idx` against a flat directory), so it is aimed at a date-partitioned HDB layout, not Tick-X's single global BM25 file. Conclusion: kx.ai can replace Tick-X's `-8!` BM25 file with `.ai.bm25.write` + three `get`s if wanted, but that is optional and independent of the `.aiu` decision.

## 7. Risks

Risks of the status quo (keeping `ai_utilities.q`):

- Policy: it is a 6,485-line third-party layer outside the KDB-X distribution, sourced from a customer delivery (`bmo-ai`), with an "AIS-nnn" ticket history Tick-X cannot follow; upgrades land as a whole-file replacement that must be re-audited for the efSearch floor and the `.z.exit`/`.z.ts`/startup side effects.
- Side effects at load: process lock + `.lock` file, full disk walk, `.z.exit` chaining, stdout banner, optional `.z.ts` arm. The lock is why every HDB needs its own `AIUROOT` and a `default/` symlink dance in the launchers (`hooks.sh:37`, `docker-compose.yaml:81`, `_helpers.tpl`).
- Memory: `.aiu` keeps the whole payload (`tMeta`data`, including the `E` vectors) in the registry plus per-segment `gEmbs` caches, duplicating the HDB's own `denseVector` column.
- Surface mismatch: 81% of the reachable code (partitions, WAL, fold controller, mmap levels, artefact digests, ivf/ivfpq/flat/bm25 index types, search options) is never exercised by Tick-X's tests, so regressions there are invisible yet the code is shipped.

Risks of replacing it (option c):

- Result parity is *statistical*, not byte-exact: `.aiu` builds segmented graphs above `.aiu.i.hnswSegCap` (`ai_utilities.q:1563`, sized from `.aiu.hnswSegBytes`, default 805,306,368 bytes at line 1560, i.e. ~524k rows at 384-D or ~131k rows at 1536-D per segment — test corpora are single-segment) and merges per-segment results; a single `.ai.hnsw.put` graph over the same vectors gives the same recall class but not necessarily the same approximate neighbour set. The existing tests assert envelope shape, column set, ordering direction, top-1 self-hit of a known chunk, row counts and `where` filtering — none pins `.aiu`'s exact ids — and `cuvs-validate.q` compares CAGRA vs HNSW by a mean-overlap threshold. Parity is therefore provable with the existing suites.
- Incremental append semantics: `.ai.hnsw.put[embs;hnsw;new;...]` is synchronous and carries an O(covered rows) per-call cost (the library's own measurement, `ai_utilities.q:1536-1546`: ~17 ms at 950k x 1536-D). For doc-ingest batch sizes that is fine; `.aiu`'s tail/fold exists for 1K vectors/s streaming into an *inMemory* table, which Tick-X does not configure (with `inMemory:0b` the fold is already forced to completion inside every `insertData`, so the observable behaviour today is synchronous too).
- Readers mmap/load the writer's files: a reader must never see a half-written graph — reuse the `.tmp` + `mv` pattern already proven for BM25 (`hdb-ext.q:299-309`), writing `-8!` of `(graph; vectorIDs; dates; build params)` into one file plus the `E` matrix (or re-reading vectors from the HDB's own `denseVector` column, which avoids a second copy entirely).
- Touch points outside dual-mode: `components/gpu/src/hdb-gpu-ext.q:326` (fallback backend) and `components/gpu/tests/cuvs-validate.q:16,49,149-159` (reads `.aiu.registry`, calls `.aiu.search`) must be retargeted; the gpu 51/51 run is Linux-only, so that parity cannot be proven on this macOS host.
- Error-message parity: `tests/oracle` strict mode pins gateway-side messages (`Missing required param: table/index`, from `.api.searchVec`), not `.aiu` messages; `e2e-test.q:168` only requires `success:0b` for a non-indexed table. Low risk.

## 8. Recommendation and implementation plan

**Recommendation: (c) — replace `ai_utilities.q` with a thin Tick-X-owned `.hdb.index` layer directly over `kx.ai`.**

Why not (a) keep as is: it breaks the "runtime dependencies = modules shipped with KDB-X" rule for ~5,700 lines Tick-X never executes, and the vendored copy is byte-identical to a customer delivery with its own release train.

Why not (b) trim to the reachable subset: the transitive closure is 249 definitions / 3,428 definition lines (53% of the file, 81% of its code) because `insertData`, `loadTable` and `search` pull in WAL, partitions, tail-fold, segments, mmap levels and artefact digests. An `aiu-lite.q` would still be ~3,500-4,500 lines of someone else's code with the same lock/`.z.exit`/`.z.ts`/banner side effects, still not a shipped module, and now also a fork that cannot take upstream fixes cleanly. Estimated effort 2-3 days (prune, re-run the library's own semantics), risk low for parity but it does not satisfy the policy — it only shrinks the violation.

Why (c): Tick-X uses 10 entry points, one hnsw index, one non-partitioned table, no WAL, no search options. Everything `.aiu` adds over `kx.ai` for that configuration — build, atomic persist, load with staleness check, incremental append, envelope, efSearch handling, writer/reader sharing — is a few hundred lines, and Tick-X already owns identical patterns for BM25 (`hdb-ext.q:288-413`, ~125 lines) and CAGRA (`hdb-gpu-ext.q`). The HNSW graph is plain q data and round-trips through `set`/`get` and `-8!`/`-9!` with identical search results (section 5a).

### Sizing

| Option | Lines after | Effort | Parity risk | Policy |
|---|---|---|---|---|
| (a) keep | 6,485 vendored | 0 | none | fails |
| (b) `aiu-lite.q` | ~3,500-4,500 vendored | 2-3 days | low | fails (still third-party, now forked) |
| (c) `.hdb.index` over kx.ai | ~250-350 new Tick-X lines; delete 6,485; net change in `hdb-ext.q` roughly -120/+60 | 3-4 days incl. Linux reruns | medium (statistical neighbour parity; reader/writer file protocol) | passes |

### Proposed `.hdb.index` design (option c), kept inside the dual-mode component

New file `components/dual-mode/src/hdb-index.q` (loaded by `hdb-ext.q` in place of `system"l ",AIU_LIB`), namespace `.hdb.index`, ~250-350 lines:

- State: `.hdb.index.root` (today's `AIUROOT` path: `<parent of hdbDir>/aiu/<procName>`; keep the directory so launchers, compose and helm do not change; optionally rename later), `.hdb.index.hnsw` (graph), `.hdb.index.embs` (`E` matrix in insert order), `.hdb.index.vectorIDs`, `.hdb.index.dates`, `.hdb.index.params` (`dims`metric`M`efConstruction`efSearch`), `.hdb.index.ready`.
- `build[payload]`: `"e"$` vectors, `.ai.hnsw.put[();();vecs;metric;M;1%log M;efC]`, set state, `persist[]` on the writer. Replaces `createDatabase/deleteTable/createTable/insertData(first)`.
- `append[payload]`: `.ai.hnsw.put[embs;hnsw;new;metric;M;1%log M;efC]`, extend ids/dates/embs, `persist[]`. Replaces `insertData(incremental)` and removes the need for `.hdb.aiu.indexedIDs` as a separate structure (expose it as `.hdb.aiu.indexedIDs` alias for the oracle test, dashboards and metrics, or update those three call sites).
- `persist[]` (writer only): `-8!` of `(version; params; vectorIDs; dates; hnsw)` to `default/hnsw0.tmp` then `mv` to `default/hnsw0` (the BM25 pattern); vectors either as a second `set` file `default/embs` (same tmp+mv) or not persisted at all and re-read from the HDB's `denseVector` column on load, matched by `vectorID` — the second avoids a 2x vector copy on disk and is the recommended default, with the file as a fallback knob.
- `load[]`: read the file, check `params` match the env (dims/metric/M/efC — a mismatch forces a rebuild, exactly the staleness rule `.hdb.aiu.loadOrBuild` already applies on vectorID sets), set state, `ready:1b`. Replaces `i.recover` + `loadTable` + the registry read.
- `setEfSearch[n]`: store on `params`; `search` passes `efs:max(n; efSearch default 2*n)` to `.ai.hnsw.search` — the floor from `ai_utilities.q:5220`, with an int32 ceiling check. Replaces `setIndexParams`.
- `search[ps]`: accept the same `ps` dict `.hdb.search`/`hdb-gpu-ext.q`/`cuvs-validate.q` already build (`database`table`vectors`n`searchParams`), run `.ai.hnsw.search[embs;hnsw;q;n&count embs;metric;efs]`, return `` `success`result`error!(1b; ([] vectorID; date; vector; __distance); "") `` so `.hdb.search`'s rename/trim/where logic (`hdb-ext.q:488-495`) is untouched; empty index → empty table with the same columns; signals → `success:0b` envelope. Replaces `.aiu.search`.
- Writer/reader split and the housekeeping-timer retry stay exactly as in `hdb-ext.q:255-257, 444-459`.

Files to change (from `grep -rlE 'AIU_LIB|ai_utilities|AIUROOT|\.aiu\.'`):

- delete `components/dual-mode/utils/ai_utilities.q`
- add `components/dual-mode/src/hdb-index.q`
- `components/dual-mode/src/hdb-ext.q` — lines 29-47 (loader, `AIU_LIB`, `.aiu.AIUROOT`), 106-112 (`applyEfSearch`), 120-169 (`indexVectors`), 179-207 (`loadOrBuild`), 215-253 (`loadShared`), 268-286 (`addIncremental`), 292 (`.aiu.dbPath`), 482 (`.aiu.search` default backend); keep `.hdb.aiu.*` public names or alias them
- `components/dual-mode/component.q`, `components/dual-mode/component.env`, `components/dual-mode/scripts/hooks.sh:37`, `components/deploy/docker/docker-compose.yaml:81`, `components/deploy/docker/enrich.Dockerfile`, `components/deploy/k8s/helm/kdbx-tick/templates/_helpers.tpl` — drop `AIU_LIB`; keep the index-root path/symlink logic
- `components/gpu/src/hdb-gpu-ext.q:326` — fallback to `.hdb.index.search`; `components/gpu/tests/cuvs-validate.q:16,49,149-159` — replace the `.aiu.registry` probe with `.hdb.index.ready` and call `.hdb.index.search`; `components/gpu/tests/vbench/lib.q:27` comment
- MCP text only: `kdbx_search.py:46-53,190,213`, `kdbx_hybrid_search.py:44`, `resources/kdbx_query_guidance.txt:103`
- docs: `ARCHITECTURE.md`, `IMPLEMENTATION.md`, `components/dual-mode/README.md:65,133`, helm dashboard description `kdbx-tick-overview.json:154`; test label `components/dual-mode/tests/e2e-test.q:95`
- unchanged: `components/doc-ingest/src/ingest.q`, `components/dual-mode/src/enrich-load.q`, `core/` (they only call `.hdb.*`)

### Test plan (parity proof)

1. Unit-level, macOS: a small `tests/hdb-index-test.q` (new) that builds from 1k random vectors, persists, reloads in a second q process (reader), appends 200, and asserts: top-1 self-hit for every inserted row, identical results before/after reload, `where` filtering via `.hdb.search`, efSearch floor (n > efSearch), empty-index envelope, params-mismatch forces rebuild.
2. Dual-mode harness `components/dual-mode/tests/e2e-test.q` via `run_e2e.py` — must stay **66/66** (core layout) and **69/69** (scaled layout): covers hnsw0+bm25 listing, searchVec envelope/columns/ordering, top-1 chunk retrieval, incremental ingest reflected in `count .hdb.aiu.indexedIDs` (line 204), reader becomes vectorCapable from the shared copy (212-214), strict/permissive param handling.
3. Oracle `tests/oracle/e2e_oracle.py` (api-test 68/68): asserts 427-429 listIndexes, 440-458 searchVec incl. `cagra0` skip, 532-575 writer/reader index counts equal and reader capable after refresh, 713 MCP search round trip, 746-752 MCP hybrid search.
4. doc-ingest `components/doc-ingest/tests/e2e-test.q` (56 checks): line 119 waits on `count .hdb.aiu.indexedIDs` after an ingest push — proves `append` + reader visibility.
5. GPU, Linux host only (VPN): `components/gpu/tests/e2e-test.q` **51/51** and `cuvs-validate.q` section 3 (HNSW agreement by vectorID) with the HNSW side now served by `.hdb.index.search`; record the mean top-K overlap before and after the switch on the same corpus as the statistical-parity evidence.
6. Before/after neighbour comparison (one-off, not a kept test): with the vendored library still on disk, run the same 200 query vectors through `.aiu.search` and `.hdb.index.search` on the same HDB and report recall@10 overlap; expected >= 0.95 for a single-segment corpus, lower only if the corpus exceeds `.aiu.i.hnswSegCap` and `.aiu` was serving a segmented graph.
