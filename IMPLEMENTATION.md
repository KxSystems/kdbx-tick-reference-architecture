# Implementation Notes: Core + Pluggable Components

Working notes for whoever (human or assistant) implements [ARCHITECTURE.md](ARCHITECTURE.md).
This file lists the changes that are actually needed, in dependency order, with the
source of every piece of code to carry over. Nothing here has been done yet.

Ground rules that apply throughout:

- `~/Git/reference-architectures/dual-mode-reference-architecture` is **read-only**. It is
  the source of truth for extraction and the oracle for behaviour. Do not edit it, do not
  apply the cached D1–D9 patches there.
- `~/Git/delivery/bmo-ai` is **never touched**; it is in production elsewhere.
- Every phase ends with the relevant e2e suite green on **both macOS and Linux**
  (Linux via `ssh nsansone@10.216.208.153`, VPN required).
- Work on a branch off `main`; `tick/` and `tick-x/` stay in place until Phase 3 proves
  `core + intraday-writedown` reproduces `tick-x/`.

Source shorthand below: `DM/` is the dual-mode repository root, `T/` is `tick/`, `TX/` is
`tick-x/` in this repository.

---

## Phase 0: path independence (prerequisite for everything)

Problem: every q file hard-codes its variant prefix (`system"l tick/utils/main.q"`,
`system"l tick-x/utils/main.q"`, `system"l dual-mode/utils/main.q"`), and every script
hard-codes `tick/src/...`. A component cannot load core utilities from a different
directory until this is gone.

Changes:

1. Introduce `RA_HOME` in `samples/sample_env` (`export RA_HOME="${RA_HOME:-$(pwd)}"`;
   `ROOT_DIR` becomes an alias for it) and `RA_CORE="$RA_HOME/core"`.
2. In every core q file replace `system"l tick/utils/main.q"` with
   `system"l ",getenv[`RA_CORE],"/utils/main.q"` (one bootstrap line), and inside
   `utils/main.q` resolve all further loads from `.ra.home:getenv`RA_HOME` and
   `.ra.core:getenv`RA_CORE`. Provide `.ra.path[rel]` for components.
3. Add the `-ext` mechanism to `core/utils/main.q`: `CLI_ARGS[`ext]` is a list of q files
   loaded by `.ra.loadExtensions[]`, which each core process calls at the point marked
   "extension point" (after its own definitions, before `system"t"`). Also honour
   `RA_EXT_<PROCNAME>` env lists so the launcher can pass extensions without rewriting
   every launch line.
4. Scripts: replace `q tick/src/X.q` with `q "$RA_CORE/src/X.q"`; keep `-procName` as the
   process identity.

Verification: `tick/` tests pass unchanged when run from the new `core/` with `RA_HOME`
set.

---

## Phase 1: build `core/` and harden it

### 1.1 Move and rename

`git mv tick core`. Keep `tick/` as a symlink or leave a one-line README pointing at
`core/` until Phase 3.

### 1.2 Hook infrastructure (new `core/utils/hooks.q`)

```q
.hooks.pc:()!();                                  / name -> {[h] ...}
.z.pc:{[h] {[h;k;f] @[f;h;{[k;e] .log.error["pc hook [",string[k],"] failed: ",e]}[k]]}[h]'[key .hooks.pc;value .hooks.pc]};
```

Every core process that today sets `.z.pc` directly registers its handler under a name
instead (`rdb.q` `tpLost`, `gw.q` `dbLost`, `tick.q`/`u.q` `subDel`). Components append
their own without replacing the chain. Same pattern for `.z.exit` if a component needs
it.

TP (`u.q`): add `.u.hooks.sub:()!()` (called with `(table;syms;handle)` after `add`),
`.u.hooks.pc` (called with the closing handle), and a generic
`.u.broadcast:{[fn;args;hs] if[count hs; (neg hs)@\:(fn,args)]}`. Keep `.u.end` as is.

RDB (`rdb.q`): add `-role` (`leader` default; `follower`, `writedown` provided by
components), `.rdb.hooks.afterReplay:()!()` (called at the end of `.rdb.connectTP`),
`.rdb.hooks.eod:()!()` (called inside `.u.end` after the save, or **instead of** the save
when a component declares `.rdb.eodOwner`). The writedown role needs to replace `.u.end`
wholesale, so `.u.end` becomes `{.rdb.eod x}` with `.rdb.eod` the default `.Q.hdpf`
implementation that a component may reassign.

HDB (`hdb.q`): add `.hdb.hooks.afterLoad:()!()` (called at the end of `.hdb.reload` and
`.hdb.refresh`), `.hdb.capabilities:(`symbol$())!()` (dictionary of niladic functions;
`.hdb.capability[name]` returns `0b` for unknown names), and a default
`.hdb.indexList:{[] ([] table:`$(); index:`$(); kind:`$(); column:`$(); dims:`long$(); metric:`$())}`.
Carry `.hdb.refresh` (alias of `.hdb.reload` in core), `.hdb.tmo.disarm/restore` and its
`.z.pc` safety net from `DM/dual-mode/src/hdb.q` 538–589, and `.db.execAsync` from 601–606.

GW (`gw.q`): replace the hard-coded `.kxgw.targets` pairs with a **tier registry**:

```q
.kxgw.tiers:([tier:`symbol$()] label:(); ports:(); hosts:());
.kxgw.addTier:{[tier;label;ports;hosts] ...; .kxgw.tryConnect ...};
.kxgw.addTier[`rdb;"RDB_";CLI_ARGS`rdbPort;...]; .kxgw.addTier[`hdb;"HDB_";CLI_ARGS`hdbPort;...];
.kxgw.get:{[tier] first exec 1?handle from CONNECTIONS where alive, proc like (.kxgw.tiers[tier;`label]),"*"};
.kxgw.dispatch:{[target;query] ...sync @[h;query;...] per tier, `all fans over key .kxgw.tiers...};
.kxgw.query:{[target;query] .kxgw.dispatch[target;query]};
```

`` `both `` stays as an alias of `` `all `` for one release. The reconnect timer iterates
`.kxgw.tiers`. REST bootstrap (`.rest:use`kx.rest`, analytics load, `.rest.register`) moves
behind `if[not `noRest in key CLI_ARGS; ...]` so query-scaling can turn it off when
REST_GWs take over.

### 1.3 Hardening backports from dual-mode

| Backport | Source | Destination |
| --- | --- | --- |
| `.main.loadDir` fail-loud loader; use it for schemas, analytics, FH dir | `DM/dual-mode/utils/main.q` 92–118 | `core/utils/main.q`; call sites in tick.q, rdb.q, hdb.q, gw.q, rte.q, fh.q |
| Protected `.z.ts` with `.timer.i.onError` | `DM/dual-mode/utils/timer.q` | `core/utils/timer.q` |
| `LOG_STDOUT`/`LOG_FILE`, open-before-remove, rollover open-new-before-close | `DM/dual-mode/utils/logging.q` | `core/utils/logging.q` (keep tick's `app/proclogs` default when `PROCESS_LOG_DIR` unset) |
| `.tls.mode/.tls.host/.tls.dial`, `.cli.host/.cli.hostList`, `-E` flag in scripts | `DM/dual-mode/utils/main.q` 6–50; `startup.sh` TLS_FLAG | `core/utils/tls.q`, all `hopen` sites, `core/scripts/lib/launch.sh` |
| `metrics.q` (`/metrics /health /ready`, `.metrics.collectors`, shallow readiness) and the per-process collector blocks for TP, RDB, HDB, FH, RTE | `DM/dual-mode/utils/metrics.q`; foot of each `DM/dual-mode/src/*.q` | `core/utils/metrics.q`; foot of each core process |
| `-noPersist` on TP and RDB; `REALTIME_PERSIST` env | `DM/dual-mode/src/tick.q` 29–31, 118–126; `r.q` 21–26, 126–139 | `core/src/tick.q`, `core/src/rdb.q`, `core.env` |
| Trapped tplog replay in `.u.rep` | `DM/dual-mode/src/r.q` 142–152 | `core/src/rdb.q` |
| `.rdb.i.eodTables` / `.rdb.i.hdpf` (never truncate a partition another writer created) | `DM/dual-mode/src/r.q` 89–124 | `core/src/rdb.q` |
| `-T $QUERY_TIMEOUT` on RDB and HDB launches | `DM/dual-mode/scripts/startup.sh` | `core/scripts/lib/launch.sh` |
| FH: `.fh.upsert.*` namespace loaded from `-fhDir`, `.Q.trp`-protected timer with dyadic handler, `-fhTimer` default guard | `DM/dual-mode/src/fh.q` 27–61 | `core/src/fh.q` (keep tick's inline synthetic rows as the default `samples/data/fh-analytics/publish-sample.q`) |
| GW `-reqTimeout`-style explicit arg parsing with warnings | `DM/dual-mode/src/gw.q` 25–57 pattern | `core/src/fh.q`, `core/src/gw.q` argument reads |
| `.u.RDB_CONNECTIONS` registration (table and `upsert` on subscribe only; no failover action) | `DM/dual-mode/src/tick.q` 36–37; `r.q` 170–173 | `core/src/u.q`, `core/src/rdb.q` |
| Startup verification (appear/settle/re-check passes), directory pre-create, writable check | `DM/dual-mode/scripts/startup.sh` 103–127, 300–363 | `core/scripts/startup.sh` via `lib/launch.sh` |
| Shutdown scoped to current user and `-procName`, watchdog pause flag | `DM/dual-mode/scripts/shutdown.sh` | `core/scripts/shutdown.sh` (with D6 fix: warn and skip the pause file when `PROCESS_LOG_DIR` is unset) |
| Watchdog with `flock` single instance, pause file, `status` read-only mode | `DM/dual-mode/scripts/monitor.sh` | `core/scripts/monitor.sh` (topology from the recorded `-c` set, not fixed flags) |
| Log rotation | `DM/dual-mode/scripts/rotate-logs.sh` | `core/scripts/rotate-logs.sh` |
| Certificate generation | `DM/dual-mode/scripts/makeCerts.sh` | `core/scripts/makeCerts.sh` |

Portability (D6, applies to every script above as it is copied): `cat /proc/$pid/comm` →
`ps -o comm= -p "$pid" | xargs basename`; `grep -oP "(?<=-procName )X_\d+"` →
`grep -oE -- '-procName (RDB|HDB|QP)_[0-9]+' | awk '{print $2}'`; date validation
`grep -qE '^[0-9]{4}\.[0-9]{2}\.[0-9]{2}$'`; `restart.sh` must capture `-s` from the
running process. tick's `restart.sh`/`shutdown.sh` already use the portable
`pgrep -f` + `ps -o args=` idiom; keep that and port dual-mode's additions onto it, not
the other way round.

### 1.4 RTE: support both conventions

Keep `T/src/rte.q` as the base (registration API). Add the raw/final default from
`DM/dual-mode/src/rte.q` as a function `.rte.autoPairRaw[]` that, for every `<X>Raw`
whose `<X>` exists in the loaded schemas, registers an enrichment that calls
`.rte.enrich.<X>` (identity when undefined) and publishes to `<X>`; call it after
`-enrichFile` is loaded. RDB EOD must skip `*Raw` tables (dual-mode achieves this via
`.catalog.streaming`; the core does it by name pattern when no catalog is loaded).

### 1.5 Launcher library (new `core/scripts/lib/launch.sh`)

Functions: `ra_env_compose` (source `core.env`, then each requested component's
`component.env`, then the user's `-e` file), `launch_q NAME SCRIPT ARGS...` (adds `-p`,
`-s`, `-E`, `-T`, `-procName`, `RA_EXT_NAME` extensions, redirects to `startup.log`),
`proc_alive`, `kill_proc`, `wait_for`, `record_topology` (writes `-c`/`-m` to
`$PROCESS_LOG_DIR/.topology`), `read_topology`. `startup.sh`, `shutdown.sh`,
`restart.sh`, `monitor.sh` become thin drivers over this library. `startup.sh -c LIST`
reads each `components/<name>/component.q` with `q -q` to get `requires`/`processes`/
`overrides`/`extends`, orders them, and calls each component's `scripts/hooks.sh`
functions in order: `component_env`, `component_pre_core` (e.g. start IDB before RDB),
`component_core_args NAME` (extra args or `-ext` for a core process), `component_start`,
`component_verify`.

### 1.6 Core tests

- Port `T/tests/*` to `core/tests/`; add checks for every backport (loadDir failure is
  fatal, timer isolation, `-noPersist`, EOD does not truncate a foreign partition, TLS
  dial forms, metrics endpoints, verification pass detects a dead process).
- Add `core/tests/run_e2e.py` modelled on `DM/tests/run_e2e.py` (ephemeral ports,
  temporary dirs, real processes) but scoped to the core. Keep the q suites as the
  content; the Python harness owns isolation.
- Run on macOS and on the Linux host.

### 1.7 Core documentation

`core/README.md` from `T/README.md`, plus the reasoning sections the comparison report
found missing: error contract (`` `error`msg `` dictionary and the tags used by
components), reconnection and fallback table per process, runbook keyed to the metrics
and alert names, capacity method. `arch/core.drawio.png` from `arch/tick.drawio.png`.

---

## Phase 2: component scaffolding

Create `components/` with a template directory `components/_template/` containing
`component.q`, `component.env`, `scripts/hooks.sh` (no-op functions), `README.md`
skeleton, `tests/` and `src/`. Add `tests/test_components.py` at the repo root that, for
every component: parses `component.q`, checks `requires` is acyclic and names existing
components, checks every env var in `component.env` is declared in the manifest, checks
no file under `components/<name>/` references `tick/`, `tick-x/` or `dual-mode/` paths,
and checks the README has the required sections.

---

## Phase 3: component `intraday-writedown` (from `tick-x/`)

Files and their transformation:

| Destination | Source | Change |
| --- | --- | --- |
| `src/rdb-writedown.q` | `TX/src/rdb.q` | Becomes an `-ext` loaded by the core RDB with `-role writedown`: keep `.rdb.flush`, `.rdb.setWatermark`, `.rdb.readWatermark`, `.rdb.shedBelow`, `.rdb.applyWatermark`, `.rdb.sigIDB`, `.rdb.tmp`, `.rdb.idb`, `.rdb.flushIntv`; reassign `.rdb.eod` to the final-flush + merge implementation; register `.rdb.hooks.afterReplay[`watermark]:.rdb.applyWatermark`; register `.timer.funcs[`rdbFlush]`; drop everything the core already provides (connect/retry/`.z.pc`/`.z.ps`/schema fallback). |
| `src/chainedrdb.q` | `TX/src/chainedrdb.q` | Load the core RDB script with `-role chained` and `-ext src/rdb-chained.q`; the ext provides `.rdb.shedTo`, `.rdb.applyWatermark`, shed backstop timer, `.rdb.eod:{clear only}`, and calls `.u.regShed[]` from `.rdb.hooks.afterReplay`. Alternative: keep it a standalone script if the shared-core variant is harder to read; decide during implementation, prefer the ext. |
| `src/idb.q` | `TX/src/idb.q` | Path fixes only (`RA_CORE` main.q). Add `.metrics.collectors[`idb]` (partitions loaded, last reload time). |
| `src/tp-ext.q` | `TX/src/u.q` 12–16, 23, 67–78 | `shedSubs`, `.u.regShed`, `.u.broadcastWatermark` using `.u.broadcast`; register `.u.hooks.pc[`shed]:{shedSubs::shedSubs except x}`. |
| `src/gw-ext.q` | `TX/src/gw.q` diff | `.kxgw.addTier[`idb;"IDB_";CLI_ARGS`idbPort;...]`; nothing else (the `all` fan-out already iterates tiers). |
| `component.env` | `samples/sample_env` | `IDB_DIR`, `IDB_PORT`, `CHAINED_RDB_PORT`, `FLUSH_INTV_MIN`. |
| `scripts/hooks.sh` | `TX/scripts/startup.sh`, `restart.sh` | `component_pre_core` starts IDB; `component_core_args RDB` adds `-role writedown -idbDir -idbPort -flushIntvMin -ext src/rdb-writedown.q`; `component_core_args TP` adds `-ext src/tp-ext.q`; `component_core_args GW` adds `-idbPort $IDB_PORT -ext src/gw-ext.q` and rewrites `-rdbPort` to `$CHAINED_RDB_PORT`; `component_start` launches CHAINED_RDB; restart names `IDB`, `CHAINED_RDB`. |
| `tests/` | `TX/tests/*` | Diff against core tests is 2–22 lines; keep only the delta (idb tier, `all` shape, IDB reload after flush, watermark shedding, restart of RDB mid-day does not re-flush). |
| `README.md` | `TX/README.md` | Keep the Intraday Writedown Flow, Flushed watermark, Trade-offs and When-to-pick sections; drop everything duplicated from the core README. |
| `arch/intraday-writedown.drawio.png` | `arch/tick-x.drawio.png` | Redraw to show only RDB(writedown), CHAINED_RDB, IDB, the watermark relay via TP, and the `idb` tier on GW. |

Acceptance: `./core/scripts/startup.sh -e .env -c intraday-writedown` followed by the
component e2e suite reproduces `TX/tests/e2e-test.q` results on macOS and Linux; the
sample `/<table>/idb` endpoints work. Then delete `tick-x/` and `tick/` (or reduce them
to README pointers) in a dedicated commit.

---

## Phase 4: component `query-scaling` (from dual-mode `query` module)

| Destination | Source | Change |
| --- | --- | --- |
| `src/qr.q` | `DM/dual-mode/src/qr.q` | Path fix; **apply D1** (`.qr.register` uses `inf:0i` unless the existing row is alive; `.z.pc` zeroes `inflight`); make capability columns generic: `capabilities:()` dictionary column instead of fixed `vectorCapable`/`cuvsCapable`, with `.qr.canServe[target;caps]` consulting `.qr.targetRequires` (`()!()` in this component; dual-mode and gpu add entries). |
| `src/qp.q` | `DM/dual-mode/src/qp.q` | Path fix; **apply D8** (`.qp.sendResult` re-dials GW when `GW_H` is null, completes to QR on failure); capability probe becomes `.hdb.capabilities` lookup (`h".hdb.capabilityFlags[]"` returning the dictionary) so new capabilities need no QP change; search execution (`.qp.execSearchVec/execSearchTokens`) moves to the dual-mode component as a QP `-ext`. |
| `src/gw-ext.q` | `DM/dual-mode/src/gw.q` 17–57, 60–80, 110–228 | Reassigns `.kxgw.dispatch` to the deferred-sync QR path; installs `REQUESTS`, `.gw.i.resume`, `.kxgw.callback`, `.kxgw.cancel`, `gwTimeout`, `gwReconnect`, QR loss handling via `.hooks.pc[`qr]`; sets `system"t 1000"`; registers GW metrics. `.kxgw.targets` is extended from `.kxgw.tiers` so components adding targets (search) append to it. |
| `src/rdb-ext.q` | `DM/dual-mode/src/r.q` 28–32, 55–84, 126–139 | Follower role (`-role follower`: register as non-leader, no EOD save); leader EOD peer broadcast over `.rdb.hdbPeers[]`; `.rdb.addHdb`. |
| `src/tp-ext.q` | `DM/dual-mode/src/tick.q` 36–57 | `.u.failoverRDB` registered on `.u.hooks.pc`. |
| `src/rest-gw.q` | `DM/dual-mode/src/rest-gw.q` | Path fix; **apply D7** (`.restgw.requireDate`). |
| `utils/add-hdb-peer.q`, `utils/wait-ready.q` | same names under `DM/dual-mode/utils/` | `wait-ready.q` checks "at least one alive worker" here; the dual-mode component overrides the predicate to "alive and vectorCapable". |
| `scripts/hooks.sh` | `DM/dual-mode/scripts/startup.sh` `start_query`, `restart.sh`, `monitor.sh` | Triplet port scheme, RDB_N/HDB_N/QP_N launch after core (`-hdbPort` list for the leader), QR before GW before QPs, REST_GW pool with `-p rp,$REST_PORT`, `component_core_args GW` adds `-qrPort -reqTimeout -noRest -ext src/gw-ext.q`, `component_core_args RDB` adds `-ext src/rdb-ext.q -hdbPort <list>`, `component_core_args TP` adds `-ext src/tp-ext.q`. |
| `scripts/scale.sh` | `DM/dual-mode/scripts/scale.sh` | D6 portability; drop cuVS/vector branches (they become hook calls that dual-mode/gpu provide: `component_hdb_flags i`). |
| `component.env` | `DM/samples/sample_env` query section | `QR_PORT`, `REST_PORT`, `REST_GW_COUNT`, `PARALLEL_PORT_RANGE_START`, `QUERY_TIMEOUT`, `REQ_TIMEOUT`, `MAX_QUEUE_DEPTH`. |
| `tests/` | `DM/dual-mode/tests/api-test.q` (non-search cases), `load-test.sh`, `client.q`, `rest-test.q` (with D4 fixes) | Plus new cases: QR phantom-inflight regression, QP kill-recover, GW timeout on killed worker, backpressure at `MAX_QUEUE_DEPTH`, REST_GW scale up/down. These exist in `DM/tests/run_e2e.py`; port the relevant checks. |
| `README.md` | `DM/arch/README.md`, `DM/docs/operations.md`, `DM/docs/functionality-report.md` "Query execution and isolation" | Plus the trade-offs section (central GW/QR, replicas do not shard, memory per triplet). |
| `arch/query-scaling.drawio.png` | `DM/arch/dual-mode.drawio` query path | Sketch style. |

Design point to settle while extracting: `qp.q` today hard-codes `` `rdb``/`` `hdb`` /`` `both``. Make
its target → peer mapping data (`.qp.peers:`rdb`hdb!(RDB_H;HDB_H)`) so intraday-writedown
can later add `` `idb``.

Acceptance: `-c query-scaling -m 2` passes the ported `api-test.q` subset and the new
resilience cases; `-c query-scaling,intraday-writedown` is **not** claimed (see
ARCHITECTURE §7).

---

## Phase 5: component `query-api`

| Destination | Source | Change |
| --- | --- | --- |
| `src/api.q` | `DM/dual-mode/src/api.q` | Path fix; **apply D2** (`isCol` single-bare-column case in `.api.qsqlCheck`); split the search functions (`.api.searchVec`, `.api.searchTokens`, `.api.listIndexes`, `.api.cuvsIndexName`, result schemas) out into the dual-mode component's `src/api-search-ext.q`; make `.api.validateTarget` consult `.kxgw.targets` so added targets validate. |
| `src/api-cmp.q` | `DM/dual-mode/src/api-cmp.q` | **Apply D3** by loading it from `gw-ext.q`; add `compareWindows` to the required-API check in tests. |
| `src/gw-ext.q` | `DM/dual-mode/src/gw.q` 83–95 | Load schemas via `.main.loadDir`, load `api.q` and `api-cmp.q`, call `.api.init[]`. |
| `utils/catalog.q`, `config/catalog.q` | `DM/dual-mode/utils/catalog.q`, `DM/config/catalog.q` | Core `main.q` loads `catalog.q` only when `CATALOG_FILE` is set; `.catalog.allowed` falls back to "every table on every tier" when no catalog. RDB subscription/EOD honour `.catalog.streaming` when present. |
| `tests/` | `DM/dual-mode/tests/qsql-security-test.q` (add the two D2 ALLOW cases), `DM/tests/test_catalog.py`, structured subset of `api-test.q` | |
| `README.md` | `DM/docs/api.md`, `DM/docs/source-contracts.md` "Configuration" | |

Acceptance: works with the core sync GW and with query-scaling's GW; the security suite
is run standalone in CI.

---

## Phase 6: component `batch-ingest`

| Destination | Source | Change |
| --- | --- | --- |
| `src/batch.q`, `utils/hdbwrite.q`, `src/gen-sample-data.q`, `samples/data/sample-generators.q` | same names under `DM/` | Path fixes; `.catalog.*` references guarded (`$[`catalog in key `; ...; default]`). |
| `scripts/batch-load.sh`, `gen-and-load.sh`, `reload-hdb.sh`, `houseclean-data.sh`, `utils/reload-hdb-helper.q` | same names | D6 portability (date regex, `grep -E`); HDB discovery by `-procName` pattern `HDB( |_[0-9]+)`; writer-first ordering is a no-op unless an HDB reports `vectorWriter` in its capability flags. |
| `component.env` | | none beyond core paths; document `SAMPLE_DATA`. |
| `tests/` | `DM/tests/run_smoke.py` batch section, `DM/tests/run_e2e.py` batch edge cases (bad date, missing column map, overwrite vs append, reload visibility) | |

Acceptance: core + batch-ingest loads a partition and `.kxgw.query[`hdb;...]` sees it
after reload, on macOS and Linux.

---

## Phase 7: component `dual-mode`

| Destination | Source | Change |
| --- | --- | --- |
| `src/hdb-ext.q` | `DM/dual-mode/src/hdb.q` 13–454 | Everything inside `if[BUILD_INDEX; ...]` plus the BM25 block; registers `.hdb.capabilities[`vectorCapable]`, `.hdb.capabilities[`vectorWriter]`, overrides `.hdb.indexList`, registers `.hdb.hooks.afterLoad[`index]` to run `indexChatVector/addIncremental` (writer) or `loadShared` (reader); **apply D5** (reader retry timer `aiuReaderRetry`). Rename `indexChatVector` to `indexVectors` while moving. |
| `utils/ai_utilities.q` | `DM/dual-mode/utils/ai_utilities.q` | Vendored as is; record the local patch noted in hdb.q line 123 in the README. |
| `src/api-search-ext.q` | `DM/dual-mode/src/api.q` 774–1010 | `.api.searchVec/searchTokens/listIndexes` and result schemas; appends `` `searchVec`searchTokens `` to `.kxgw.targets`; with the core sync GW these targets dispatch to the `` `hdb `` tier with the query `(`.hdb.search; params)`; the HDB ext defines `.hdb.search` wrapping `.aiu.search`/BM25 (today that wrapping lives in `qp.q` `.qp.execSearchVec/execSearchTokens`; move it to the HDB so both GW strategies share it). |
| `src/qp-ext.q`, `src/qr-ext.q` | `DM/dual-mode/src/qp.q` 100–230, `qr.q` capability lines | Only when query-scaling is present: `.qr.targetRequires[`searchVec`searchTokens]:`vectorCapable`; `wait-ready.q` predicate override. |
| `scripts/enrich.sh`, `enrich-batch.sh`, `prestage-models.sh`, `embed_text.py`, `embed_query.py`, `src/enrich-load.q` | same names | Path fixes; `enrich-load.q` uses `hdbwrite.q` from batch-ingest. |
| `scripts/hooks.sh` | `DM/dual-mode/scripts/startup.sh` 185–246 | `component_hdb_flags i`: `-buildIndex 1` for `i < VECTOR_HDB_COUNT`, `-vectorWriter 1` for `i=0` or `INDEX_PER_HDB=1`, `AIUROOT` symlink creation for readers, `-ext src/hdb-ext.q`. With the core alone, `i=0` only. |
| `samples/schemas/` | `DM/samples/schemas/sample-schemas.q` content/vectors/annotations | Add as `samples/schemas/dual-mode-schemas.q`, loaded only when the component is attached (the launcher composes `SCHEMA_DIR` from core + component schema dirs, or the component's env points `SCHEMA_DIR` at a composed directory). |
| `pyproject.toml`, `uv.lock` | `DM/` root | Component-local Python project. |
| `component.env` | `DM/samples/sample_env` vector section | `AIU_LIB`, `EMBED_*`, `VECTOR_HDB_COUNT`, `INDEX_PER_HDB`, `RELOAD_*`, `XDG_CACHE_HOME`. |
| `tests/` | `DM/dual-mode/tests/vector-search.q`, `hnsw-verify.q`, `recall-eval.q`, `vbench/`, `DM/tests/test_embed_text.py`, search subset of `api-test.q`, HNSW/BM25 checks from `run_e2e.py` (real MiniLM embeddings via `E2E_MODEL`) | Fix the vbench `selftest.q` k-clamp minor. |
| `README.md` | `DM/docs/ingestion.md`, `source-contracts.md`, `functionality-report.md` "Unstructured storage and retrieval" | Plus GPU-free sizing guidance (index RAM per HDB). |

Acceptance: core + query-api + batch-ingest + dual-mode (single HDB as writer) answers
`.api.searchVec` and `.api.searchTokens` with semantic hits on real embeddings; then
the same with query-scaling `-m 2` and `VECTOR_HDB_COUNT=1` reproduces the dual-mode
writer/reader behaviour including the D5 reader catch-up.

---

## Phase 8: components `doc-ingest`, `gpu`, `mcp`

doc-ingest: `DM/dual-mode/src/ingest.q` (fix the `count ids` error text minor), `tests/ingest-test.q`,
`ingest-parity.py`, `hooks.sh` launch with `-hdbPort` list from the topology record;
README from `DM/docs/ingestion.md` "Document compatibility adapter" plus the `pykx.q`
prerequisite. Requires dual-mode.

gpu: `DM/dual-mode/src/hdb-cuvs.q` as `src/hdb-gpu-ext.q` (loaded by `hdb-ext.q` when the
three gates hold; registers `.hdb.capabilities[`cuvsCapable]`), `.qr.targetRequires[`searchVecGpu]:`vectorCapable`cuvsCapable`
in a `qr-ext.q`, `.api.cuvsIndexName` retarget in an `api-ext.q`, `scripts/cuvs-env.sh`,
OMP pinning in `hooks.sh`, `tests/cuvs-*.q`, `gpu-benchmark.q` (**apply D9**:
`.gpu:use`kx.gpu`), `cpu-vs-gpu/`, `vbench/bench-cagra.q`. README must carry the GPU
packaging notes the comparison report found missing (tarballs, `LD_LIBRARY_PATH` scoping,
VRAM per serving process). Requires dual-mode; `cpu-vs-gpu/` runs on core alone.
Hardware: Linux host has no `kx.cuvs` and about 1.2 GB free disk; CAGRA tests need a
different machine or a cleaned host.

mcp: `DM/kdb-x-mcp-server/` moved whole; `scripts/mcp.sh`; README from
`DM/kdb-x-mcp-server/README.md`; `mcp-tests/test_client.py`. Requires query-api; search
tools require dual-mode (the server should degrade: register search tools only when
`.api.searchVec` exists on the GW).

---

## Phase 9: `deploy`

Move `DM/containerization/` to `components/deploy/` and restructure by component:
`docker/core.Dockerfile` (today's `Dockerfile`), `docker/gpu.Dockerfile`,
`docker/enrich.Dockerfile`, `docker/ingest.Dockerfile`, `docker/mcp.Dockerfile`; Compose
with one profile per component (`intraday`, `query`, `batch`, `enrich`, `ingest`, `gpu`,
`mcp`); Helm chart with `components.<name>.enabled` gates in front of the existing
`tripletCount`, `vectorHdbCount`, `cuvs`, `ingest`, `mcp`, `restGw`, `batchLoad`,
`enrichJob` blocks and a new `intradayWritedown` block (IDB StatefulSet, CHAINED_RDB,
shared `IDB_DIR` volume); Terraform unchanged. `values-prod.yaml` needs
`ingestCron.source.bucket` set to template. Validate with `helm lint`/`helm template` for
every overlay and `docker compose config` for every profile; cluster apply remains
out of scope.

---

## Phase 10: documentation and diagrams

- Top-level `README.md`: what the core is, the component list with one line each, the
  composition examples, the matrix, a pointer to the dual-mode repository as the fully
  composed example.
- One `arch/<component>.drawio.png` per component in the sketch style from `CLAUDE.md`;
  `arch/composed.drawio.png` is the dual-mode diagram redrawn.
- Carry the generic parts of bmo-ai's design documentation (via dual-mode's docs and the
  comparison report) into `core/README.md` and the component READMEs: error contract,
  reconnection table, runbook, DR drill, capacity method, multi-tenancy staging. Fix the
  37 dangling doc references noted in the comparison report as the text is carried.
- Add `NOTICE.md` for the Apache-2.0 MCP upstream when `mcp` lands.

---

## Known defects to fix during extraction (do not copy them)

Full patch text: `DM/app/e2e-results-2026-10-12/PROPOSED-PATCHES.md` (also cached in the
assistant's memory as `dual-mode-proposed-patches`).

| ID | Where | Fix |
| --- | --- | --- |
| D1 | `qr.q` `.qr.register`, `.z.pc` | Preserve `inflight` only when the existing row is alive; zero it on disconnect. |
| D2 | `api.q` `.api.qsqlCheck` | Allow a single bare column as the `exec` head (`isCol`). |
| D3 | `gw.q` | Load `api-cmp.q`. |
| D4 | `rest-test.q` | Target `/trade/rdb`, `?source=`, `/annotations/hdb`, `/content/hdb?d=&s=`; assert 404 for `/content/rdb`. |
| D5 | `hdb.q` reader path | `aiuReaderRetry` timer until the shared index loads. |
| D6 | all scripts | macOS/Linux portability as listed in Phase 1.3. |
| D7 | `rest-gw.q` | `.restgw.requireDate` for HDB handlers. |
| D8 | `qp.q` `.qp.sendResult` | Re-dial GW when the handle is null; complete to QR on failure. |
| D9 | `gpu-benchmark.q` | `.gpu:use`kx.gpu`. |
| minor | `ingest.q` error text, vbench `selftest.q` k clamp, `restart.sh` `-s` capture, docs (pykx.q prerequisite, values-prod bucket, sample_env narrative) | as noted. |

---

## Verification plan (every phase)

1. `bash -n` every script; `q -q` parse-load every q file with stubbed `.log`.
2. Unit: `python3 -m unittest discover -s tests` at the repo root (component manifest
   checks, catalog, embedder contracts).
3. Component e2e: `python3 components/<name>/tests/run_e2e.py` against core + declared
   dependencies, on macOS and on the Linux host.
4. Oracle: for the fully composed stack, run the dual-mode suites with only path edits
   and compare against the recorded baselines (72/72, 19/19, security ALL PASS, e2e
   140/147 with the seven known environment-dependent skips, Linux lifecycle 24/28).
5. `git diff --check`; Ruff on Python; `helm lint` on every overlay.

## Order of work and rough size

| Phase | Depends on | Size |
| --- | --- | --- |
| 0 path independence | — | small, mechanical |
| 1 core hardening | 0 | large: the bulk of the backports and new hooks |
| 2 scaffolding | 1 | small |
| 3 intraday-writedown | 2 | medium; proves the hook model |
| 4 query-scaling | 2 | large; proves dispatch replacement |
| 5 query-api | 2 | medium |
| 6 batch-ingest | 2 | small |
| 7 dual-mode | 5, 6 | large; proves capability model with and without 4 |
| 8 doc-ingest, gpu, mcp | 7 | medium each; gpu needs hardware |
| 9 deploy | 3–8 | medium |
| 10 docs/diagrams | all | medium, ongoing |

Phases 3 and 4 are independent of each other and can proceed in parallel once Phase 2
lands; so can 5 and 6.
