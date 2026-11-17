# Implementation Notes: Core + Pluggable Components

Working notes for whoever (human or assistant) implements [ARCHITECTURE.md](ARCHITECTURE.md).
This file lists the changes that were needed, in dependency order, with the source of every
piece of code carried over. Phases 0 to 11 have landed (core 1.2.0, nine components, deploy,
docs site); the phase sections below are kept as the plan they were, the progress log at the
end records what landed and when, and "Open items" lists what is still outstanding.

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

`` `both `` is removed, not aliased (ARCHITECTURE §9.3). `` `all `` with an atom query
fans out to every registered tier; with a `tier!query` dictionary it evaluates each named
tier (unknown keys are an error, unnamed tiers are omitted); a tier with no live handle
contributes its own `` `error`msg `` entry rather than failing the call. Add
`.kxgw.tiers[]` as a public niladic returning the tier names. Update in the same commit:
`core/tests/api-test.q` (`expected~`all` → `(key res)~.kxgw.tiers[]`), `e2e-test.q`,
`client.q` comments, `samples/endpoints-examples.q`, `core/README.md`. The reconnect
timer iterates `.kxgw.tiers`. REST bootstrap (`.rest:use`kx.rest`, analytics load, `.rest.register`) moves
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

### 1.4 RTE: support both conventions (decided, ARCHITECTURE §9.2)

Keep `T/src/rte.q` as the base (registration API). Add the raw/final default from
`DM/dual-mode/src/rte.q` as a function `.rte.autoPairRaw[]` that, for every `<X>Raw`
whose `<X>` exists in the loaded schemas, registers an enrichment that calls
`.rte.enrich.<X>` (identity when undefined) and publishes to `<X>`, and subscribes to
`<X>Raw`; call it after `-enrichFile` is loaded. The RTE must therefore load schemas
(dual-mode's RTE does; tick's does not). Raw tables are excluded from RDB subscription and
EOD through the catalog (empty placement = staging), never by name matching in the RDB.
Port dual-mode's column-major publish (`value flip`) and the `(::)` "drop this batch"
return convention into `.rte.pub`.

Core samples demonstrate both conventions (ARCHITECTURE §9.2): `samples/schemas` gains
`energyRaw` (energy without `timeWindow`), the FH publishes `energyRaw`, and
`samples/enrichments/enrich-sample.q` defines `.rte.enrich.energy` (derive `timeWindow`
from `time`) beside the existing registered heat-index enrichment. `config/catalog.q`
marks `energyRaw` as staging. `samples/data/fh-analytics/` holds the FH publisher in the
`.fh.upsert.*` form.

### 1.8 Mandatory deployment catalog (decided, ARCHITECTURE §9.4)

New `core/utils/catalog.q`, loaded by `core/utils/main.q` before any `cd`, from
`CATALOG_FILE` (default `$RA_HOME/config/catalog.q`). Required definitions:
`.catalog.tiers`, `.catalog.placement`, `.catalog.partitioned`, `.catalog.streaming`.
Validation (all fatal with a message naming the offending table):

1. file exists and defines the four names;
2. `key .catalog.placement` equals the set of tables defined by the `.q` files in
   `SCHEMA_DIR` (load them into a throwaway namespace to compare; the TP already loads
   them, other processes load them for this check only);
3. every tier in `raze value .catalog.placement` is in `.catalog.tiers`;
4. `partitioned` and `streaming` are subsets of the placement keys; each partitioned
   table has `` `hdb ``; each streaming table has `` `rdb ``; a table with empty placement
   (staging) is in neither;
5. every function in `.catalog.validators` returns `1b` (components register theirs from
   their `-ext` files, which load **before** validation runs, so main.q must defer
   validation to a `.catalog.validate[]` call made after extensions load; order: catalog
   file → extensions → validate).

Provide `.catalog.allowed[t;target]` (`` `all `` means "any registered tier"),
`.catalog.staging[]`, `.catalog.roles` (`()!()` default; dual-mode requires
`` `content`vectors ``). Consumers in the core: RDB subscription list and EOD table list
(`streaming inter partitioned`, keeping `.rdb.i.eodTables`), HDB virtual `date` column,
GW target check, RTE staging detection. `core/utils/catalog-gen.q -schemaDir D` prints a
catalog with every table on every tier and `*Raw` tables as staging. Ship
`config/catalog.q` for the tick samples (energy, weather, weatherHeatIndex) and, when
the dual-mode component lands, `components/dual-mode/config/catalog.q` for its samples;
the launcher points `CATALOG_FILE` at the composed one. Tests: `tests/test_catalog.py`
(port from `DM/tests/test_catalog.py`) with cases for each validation rule.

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
| `src/catalog-ext.q` | new | `.catalog.tiers,:`idb`; validator: every streaming table is also placed on `idb` (the IDB serves exactly the flushed streaming tables). Loaded by every process via `RA_EXT_ALL`. |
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
| (catalog) | `DM/dual-mode/utils/catalog.q`, `DM/config/catalog.q` | Already in the core (Phase 1.8). `api.q` reads `.catalog.allowed`, `.catalog.partitioned`; its own `.api.partitionedTables` becomes a view on the catalog. |
| `tests/` | `DM/dual-mode/tests/qsql-security-test.q` (add the two D2 ALLOW cases), structured subset of `api-test.q` | |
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
| `samples/schemas/` | `DM/samples/schemas/sample-schemas.q` content/vectors only | Add as `samples/schemas/dual-mode-schemas.q` with **`content` and `vectors` only** (ARCHITECTURE §9.2: `annotations` dropped, no trade/chat shapes), loaded only when the component is attached (the launcher composes `SCHEMA_DIR` from core + component schema dirs). The sample corpus is the DUKES PDF under `samples/data/unstructured/`, chunked by a small `scripts/chunk-pdf.py` (pypdf) into a `content` CSV for `batch-load.sh`; `sample-generators.q`/`gen-sample-data.q` lose their trade/content generators and keep only what the energy/weather samples need. Replace `annotation-analytics.q`/`content-analytics.q`/`trade-analytics.q` with `content-analytics.q` over the energy document corpus. |
| `config/catalog.q`, `src/catalog-ext.q` | `DM/config/catalog.q` | Component catalog for its samples (ARCHITECTURE §9.4 second example); `catalog-ext.q` registers the validator requiring `.catalog.roles[`content`vectors]`, both partitioned on `hdb`. Replace every `.catalog.contentTable`/`.catalog.vectorTable` read in the extracted code with `.catalog.roles`content` / `.catalog.roles`vectors` (also in the MCP server's `kdbx_search_content.py` and `kdbx_schemas.py`). |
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
- Diagram composer (ARCHITECTURE §9.5). `arch/base/core.drawio` with stable cell IDs
  (`core.tp`, `core.rdb`, `core.hdb`, `core.fh`, `core.rte`, `core.gw`, `core.tplog`,
  `core.hdbdisk`) and reserved layout zones per component; each component's
  `arch/fragment.drawio` holding only its added cells, edges to core IDs, and
  `replaces="core.rdb" label="RDB (writedown)"` / `stack="core.hdb"` attributes;
  `arch/compose.sh -c <list> [-m N] -o <name>` (bash + a small Python XML merger: insert
  fragment cells, rewrite edge sources/targets to core IDs, apply relabels, expand
  `stack` cells with the back-boxes/mask/front pattern, then export with
  `/Applications/draw.io.app/Contents/MacOS/draw.io -x -f png -e`); `--mermaid` emits a
  flowchart. Regenerate every committed PNG through the composer so styles match.
  Amend `CLAUDE.md`: `.drawio` base and fragment files are committed sources consumed by
  the composer (the only exception to the PNG-only rule); the diagram style rules apply to
  fragments. Start the base from the existing `arch/tick.drawio.png` XML.
- One `arch/<component>.drawio.png` per component and `arch/composed.drawio.png`
  (`-c all -m 2`), all produced by the composer; the composed one replaces the hand-drawn
  dual-mode diagram.
- Carry the generic parts of bmo-ai's design documentation (via dual-mode's docs and the
  comparison report) into `core/README.md` and the component READMEs: error contract,
  reconnection table, runbook, DR drill, capacity method, multi-tenancy staging. Fix the
  37 dangling doc references noted in the comparison report as the text is carried.
- Add `NOTICE.md` for the Apache-2.0 MCP upstream when `mcp` lands.

---

## Phase 11: documentation site (mkdocs)

Template: bmo-ai commit `fe8c2756823f7fb023c77b237960d3c4198588ac` (read-only reference;
files `mkdocs.yml`, `requirements-docs.txt`, `scripts/gen-docs-symlinks.sh`,
`.gitlab-ci.yml` `pages` job, `.gitignore` entries for `/docs/ /site/ /public/`).

1. `requirements-docs.txt`: `mkdocs-material>=9.5`.
2. `scripts/gen-docs-symlinks.sh`: prune `.git .venv node_modules docs site public app`,
   symlink every `*.md` under `docs/<same path>` with a relative link, and (unlike the
   template's hand list) symlink every `*.png` under `arch/` and `components/*/arch/`
   plus any image referenced by a markdown file (`grep -oE '\]\([^)]+\.(png|svg|jpg)\)'`).
   Print the symlink count. Must work with BSD and GNU `find`/`ln`.
3. `mkdocs.yml`: material theme, same features/palette/extensions as the template, plus
   `pymdownx.superfences` custom fence for Mermaid so `arch/compose.sh --mermaid` output
   renders. Nav skeleton:
   - Home: `README.md`
   - Architecture: `ARCHITECTURE.md`, `IMPLEMENTATION.md`
   - Core: `core/README.md`
   - Components: one entry per `components/<name>/README.md` in dependency order
   - Samples: `samples/README.md`
   - Deploy: `components/deploy/README.md`
   - Reference: `CLAUDE.md` (diagram style and working rules)
4. `.gitlab-ci.yml`: `pages` job as in the template (python:3.12-slim, install, generate,
   `mkdocs build -d public`, artifacts `public`, default branch only). The repository's
   GitLab remote is `kxdev/csi/delivery/x-starter`; a GitHub Pages workflow for the
   `backup` remote is optional and not part of this phase.
5. `.gitignore`: add `/docs/`, `/site/`, `/public/`.
6. Component README skeleton (`components/_template/README.md`) gains the required
   sections **Value to the system** and **Composed with**; `tests/test_components.py`
   checks both exist and that the README is listed in `mkdocs.yml` nav. (Superseded
   2026-11-04: the Components nav is generated by `scripts/mkdocs_hooks.py`, and the test
   checks the README is picked up by that generator instead.)
7. Verify locally: `pip install -r requirements-docs.txt`, generate, `mkdocs build
   --strict` (strict fails on broken links, which also catches the dangling references
   the comparison report counted).

Can start as soon as Phase 1 has a `core/README.md`; grows one nav entry per component.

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
| 10 docs/diagrams | all | medium, ongoing (the composer can be built right after Phase 1, since it only needs the base diagram) |

Phases 3 and 4 are independent of each other and can proceed in parallel once Phase 2
lands; so can 5 and 6.

## Decision log

| Date | Decision | Where recorded |
| --- | --- | --- |
| 2026-10-22 | query-api stays separate from dual-mode; MCP attaches to either | ARCHITECTURE §9.1 |
| 2026-10-22 | RTE keeps the registration API as primitive with raw/final as a built-in default | ARCHITECTURE §9.2, Phase 1.4 |
| 2026-10-22 | `` `both `` removed; `` `all `` is tier-count independent (atom or dict query, per-tier error slots) | ARCHITECTURE §9.3, Phase 1.2 |
| 2026-10-22 | Catalog is mandatory and lives in the core; `catalog-gen.q` produces the default | ARCHITECTURE §9.4, Phase 1.8 |
| 2026-10-22 | Diagrams per component + composed, all generated from fragments by `arch/compose.sh` | ARCHITECTURE §9.5, Phase 10 |
| 2026-10-22 | Sample schemas normalised: `annotations` dropped, no trade/chat shapes; energy/weather + DUKES PDF corpus | ARCHITECTURE §9.2, Phases 1.4 and 7 |
| 2026-10-22 | mkdocs-material documentation site with symlink generation, GitLab Pages job | ARCHITECTURE §10, Phase 11 |
| 2026-10-22 | Implementation phases approved to start | this file |
| 2026-10-30 | `.api.searchVec`/`searchTokens` parameter defaults become configurable: permissive (table→vectors role, index→hnsw0) or strict (reference behaviour, omission rejected); chosen per deployment, surfaced by the requirements-interview skill | this file, components/dual-mode README |
| 2026-10-30 | Keep QR/QP (query-scaling) as the readable reference gateway; a differential run against `di.torq.proc.gateway` is wanted for a holistic view (dev-time only) | reports/2026-10-28-torqx-alignment.md §6 step 6 |
| 2026-10-30 | Dependency footprint: only modules shipped with the KDB-X installation (`kx.*`), plus `kx.gpu`/`kx.cuvs` where a component needs them; no Data Intellect `di.*` runtime modules, no module lock file | alignment §3 (steps 3 and 5 dropped) |
| 2026-10-30 | Unit tests on `kx.test` with a thin runner wrapper (exit code, timeout, report) | alignment §6 step 2 |
| 2026-10-30 | Manifest stays `component.q` (q data), extended with version/core-min/modules fields | alignment §7 item 4 |
| 2026-10-30 | Discovery stays static ports; `discovery` recorded as an optional future component (TorQ's implementation a candidate) | ARCHITECTURE component inventory |
| 2026-10-30 | Audit `components/dual-mode/utils/ai_utilities.q` against `kx.ai` 1.0.0 before anything else builds on it | alignment §7 item 6 |
| 2026-10-30 | CLAUDE.md trimmed: diagram style moves to the `kdb-arch-style` skill / `arch/STYLE.md` | CLAUDE.md |
| 2026-10-30 | Data Intellect Modularisation Plan and `torqx-wdb` interop not pursued; `terraform validate` deferred | this file |
| 2026-10-30 | Requirements-interview skill ("grill me" pattern) to precede construction, starting with the dual-mode search dependencies; later every component | .claude/skills/ |
| 2026-11-04 | GW targets split into GW-local (`.kxgw.addTarget`) and routed (`.kxgw.addRoutedTarget`); core 1.1.0 | reports/2026-11-04-gw-routing-fix.md |
| 2026-11-04 | Direct-call rule: a deferring GW suspends a client's sync message only when it is a direct call of a registered entry point (`.kxgw.addEntryPoint`); composition on a tier result is `.kxgw.queryThen`; a nested or composing `.kxgw.query` runs synchronously with a warning; core 1.2.0 | reports/2026-11-04-checkpoint-qs-mcp.md §1, §2; CONTRIBUTING §3 |
| 2026-11-04 | The TP registry is authoritative for RDB leadership: a returning `-role leader` rejoins as a follower, leadership moves only on leader loss, the promoted RDB receives the union of announced HDB lists | reports/2026-11-04-checkpoint-qs-mcp.md §1 (B3) |
| 2026-11-04 | Every EOD path runs `.rdb.fillPartitions` (catalog-aware `.Q.chk`) before the HDB reload signals; a degraded vector index is served, flagged `vectorIndexDegraded`, never rebuilt empty over an unverified live table | reports/2026-11-04-fix-eod-index.md |
| 2026-11-04 | `RA_SCALE` is the only source of the worker count: `-m` or the default, never the previous run's topology record; `-m` with nothing that scales is a warning; a running stack or a held port refuses `startup.sh`; a dead process is not rolled back | reports/2026-11-04-fix-launcher.md |
| 2026-11-05 | MCP: hide, do not enable, SQL (`kdbx_run_sql_query` gated on `.s.e`, never present on the GW); generic `REQUIRES_<CAP>` gating; tools dispatch entry points directly; `mcp.sh` scoped to the stack's pid file and `MCP_PORT` | reports/2026-11-05-fix-mcp.md |

## Open items (2026-11-05)

Specified or recommended, not built; each needs Nick's go-ahead or decision:

- **Subscriber helper** (replay mode for stateful subscribers, the real fix for the RTE's
  TP-restart gap): `reports/2026-11-04-subscriber-helper-spec.md`. `TP_RECONNECT_MS` is the
  mitigation in place.
- **Fifteen unit-layer runtime findings** (G1-G3, M1, Q1-Q4, R1-R3, B1, D1-D3), pinned as
  `.ut.skip` lines: `reports/2026-11-04-unit-findings-requirements.md`.
- **`ai_utilities.q` replacement** (option c: a ~300-line `hdb-index.q` over `kx.ai`):
  `reports/2026-10-30-ai-utilities-audit.md`, awaiting go-ahead.
- **Leader choice on failover**: closed 2026-11-16 (priority election with a fenced EOD, see the
  2026-11-16 entry below).
- **doc-ingest collection catalogue** and the **MCP `LOG_LEVEL` import failure**: closed 2026-11-16.
- **MCP tool name clash**: closed 2026-11-16 (`kdbx_raw_hybrid_search`).
- **Regression on core 1.2.0**: done 2026-11-05 and again 2026-11-16 (`reports/2026-11-05-final-regression.md`,
  `reports/2026-11-16-round-report.md`).
- **Deferred since 2026-10-30**: `.hooks` generalised to every `.z.*` event; the `RA_APP`
  app-outside-repo layout (not approved); gateway differential against `di.torq.proc.gateway`;
  a discovery component; `terraform validate`; deletion of `tick/` and `tick-x/`.

## Progress log

### 2026-11-05 — bug-hunt fixes verified end to end; core 1.2.0

Resume point `reports/2026-11-04-RESUME.md`; verification `reports/2026-11-05-e2e-verification.md`.
The thirteen findings of `reports/2026-11-04-deployment-combos.md` are closed except where noted:
B1 `.rdb.fillPartitions`, B2 index rebuild policy (`vectorIndexDegraded`), B6 mitigated with
`TP_RECONNECT_MS` (`reports/2026-11-04-fix-eod-index.md`); B5, B7, B9-B12 and the launcher
minors, with `tests/test_launcher.py` (24) and `run_lifecycle_e2e.py` (35)
(`reports/2026-11-04-fix-launcher.md`); B3 TP-authoritative leadership and B8 through the
direct-call rule plus `.kxgw.queryThen` / `.kxgw.addEntryPoint`, core **1.2.0**, `energyRaw` out
of `.api.tables` (`reports/2026-11-04-checkpoint-qs-mcp.md`); B4 and B13 in the MCP component
with generic `REQUIRES_<CAP>` gating and direct entry-point dispatch
(`reports/2026-11-05-fix-mcp.md`). One product bug found by the first live runs: `tp-ext.q`'s
helpers sat under `.u.i`, which `.u.tick` reassigns at boot, so every RDB died at registration
under query-scaling; moved to `.u.qs` (F1). Unit layer 29 suites / 1349 assertions, 1335 passed,
14 skipped, 0 failed (`reports/2026-11-05-unit-known-failures.md`). Harnesses on 2026-11-05:
core 69, query-scaling 79 (Phase 7 now covers restart-as-follower and a second EOD), routing
55 + 62, query-api 60 plain and scaled, intraday-writedown 60, batch-ingest 57, dual-mode 84 /
84 strict / 87 scaled (Phase 7: EOD then writer restart keeps the index), doc-ingest 69 / 71
scaled, mcp 73 / 79 with dual-mode, contract 35. Docs swept (`reports/2026-11-05-docs-sweep.md`).
Still open: the list above.

### 2026-11-04 — unit-test layer completed (torqx-alignment §6 step 2)

`reports/2026-10-30-contract-unit.md` Step 2, all boxes ticked. `tests/unit/run-unit.q` as
shipped could not record a single assertion (eight defects: `setenv` char atom, `system"q ..."`
intercepted as a q command so the child pid was never captured, atom-vs-vector liveness probe
so timeouts never fired and hung children were orphaned, report `upsert` of a list read as
columns, JUnit assembly precedence/enlist/count bugs, `.ut.eq` arity, one-char `.ut.err`
pattern, `use`kx.test` path noise); all fixed with the CLI and suite format unchanged, plus
`.ut.like` / `.ut.loadDefs` / `.ut.tmpdir` / `.ut.home`. Proved with deliberately failing and
hanging throwaway suites: exit 1, kill after the budget, well-formed JUnit. **21 suites written**
(core: catalog, catalog-gen, hooks-timer, main, manifests, metrics, rest, tls; components:
batch-ingest ×2, doc-ingest, dual-mode ×2, gpu, intraday-writedown ×2, mcp, query-api ×2,
query-scaling rest-tag) → with the routing work's two and the existing cellparsers suite,
**23 suites / 1113 assertions, 1099 passed, 14 skipped, 0 failed, 4.5 s wall**; the built query
parse trees and the writedown flush/EOD merge are executed in-process against sample rows and a
scratch HDB. `tests/unit/README.md` (API, stubbing patterns, pitfalls, suite table) and a
`.gitlab-ci.yml` `test` stage (`contract` on every push; `unit` gated on `$KDBX_RUNNER == "1"`
with JUnit artifact) added; `pages` unchanged; `unittest discover -s tests` 35/35. **Fifteen
runtime findings** pinned (not fixed; runtime sources untouched): G1 catalog-gen emits an invalid
placement for a one-table schema dir, G2 `.hdb.cuvs.i.envB` always 0b (`"1"~v`; **fixed 2026-11-16**), G3
`.hdb.cuvs.normalize` q fallback runs on the error string (**fixed 2026-11-16**), M1 hyphenated manifest names are not
valid q, Q3 `.api.meta (::)` 'type, Q4 compareWindows skips `.catalog.allowed`, and nine smaller
robustness gaps (Q1, Q2, R1–R3, B1, D1–D3); each sits in its suite as a `.ut.skip` + `(Xn repro)`.

### 2026-11-04 — GW target routing: GW-local vs routed targets (audit defect fixed)

`reports/2026-11-04-gw-routing-fix.md`. A `.kxgw.addTarget` target worked core-only but came back
`Unknown target` under query-scaling, whose dispatch forwarded every target to the QR. Core 1.0.0 →
**1.1.0** (additive): `.kxgw.addTarget` is now explicitly GW-local (handler runs in the GW under every
strategy); new `.kxgw.addRoutedTarget` + `.kxgw.routed` for targets a dispatch-replacing component sends
to its workers (`.qp.handlers` executor required). query-scaling's dispatch runs GW-local handlers in the
GW and, while one runs, dispatches nested `.kxgw.query` calls through the core's synchronous strategy
(measured pre-fix: the client silently received the worker's raw result, the handler saw `::`). dual-mode
and gpu switched their search targets to `addRoutedTarget`; manifests stay at `.comp.core "1.0.0"`.
New tests: `tests/unit/gw-dispatch-test.q` (32), `components/query-scaling/tests/unit/routing-test.q`
(36), fixture `core/tests/fixtures/gw-local-target{,-test}.q` run core-only and `-c query-scaling -m 2` by
`components/query-scaling/tests/run_routing_e2e.py` (41 + 42). Regression all green: contract 11, core 55,
qs 69, qa 59/59 scaled, dm 73/76 scaled/73 strict, di 69/71 scaled. Harness fix: `--port-range` now
allocates below the ephemeral port range (three scaled runs had lost a worker to a port collision).

### 2026-10-30 — decisions taken; six-step path started (usage-capped session)

Decisions recorded in the decision log (10 rows dated 2026-10-30). Work launched, each agent
checkpointing into `reports/2026-10-30-*.md` so a hard stop loses nothing:
- CAGRA on the L4 with the user-installed `kx.cuvs` (gpu harness, validate, bench, recall vs HNSW).
- Operator attach validation of every component + `OPERATIONS.md`.
- `.api.searchVec` strict/permissive mode + requirements-interview skill for the dual-mode search deps.
- `ai_utilities.q` audit vs `kx.ai` 1.0.0 (report + cut list; no rewrite yet).
- Path step 1 (version the contract: `core/VERSION`, `.comp.version/.comp.core/.comp.modules`, contract
  tests, launcher check) and step 2 (`kx.test` runner + GitLab CI unit/contract jobs).
- Deferred to the next session: `.hooks` generalised to every `.z.*` event with phases; `RA_APP`
  app-outside-repo layout; gateway differential vs `di.torq.proc.gateway`; discovery component.
- **Attach validation landed** (`reports/2026-10-30-attach-validation.md`): 11 compositions started the
  operator's way; defects fixed: `-c all` resolved `components/README.md` as a component (launcher
  now iterates directories with a `component.q`), enrich.sh default output polluted the checkout,
  startup/shutdown/restart/monitor output ordering and repeated hook lines, README gaps (doc-ingest
  insert keys, dual-mode pipeline `-e`/venv python). New top-level `OPERATIONS.md` in the docs nav.
  **Measured caveat**: intraday-writedown + query-scaling double counts via `all` after the first flush
  (replicas are followers, not chained) — ARCHITECTURE §7 row corrected; chained replicas remain future.
  Harnesses after fixes all green (core 55, iw 56, qs 69, qa 59, bi 53, dm 66, di 69, gpu 50, mcp 45, unit 8).
- **CAGRA proven on the L4** (`reports/2026-10-30-cagra.md`): `kx.cuvs` loads (licence feature present);
  gpu harness 61/61 plain and 66/66 scaled on Linux with 0 SKIPs (macOS 50/50 + 2 SKIPs unchanged).
  IVF_PQ build of 100k 384-d vectors 2.85 s incl. persist (179 MB artifact, 516 MiB VRAM); bench
  23k QPS batched, recall@10 0.52→0.80 with itopk 128→512, nn_descent 0.87; GW cagra0 vs hnsw0 top-1
  agreement 1.0, real-embedding overlap 0.97. Defects fixed: only the designated HDB listed the CAGRA
  index (router-dependent `.api.listIndexes`), float promotion in the q normalise fallback, and
  `cuvs-validate.q` had never run (non-short-circuit `and`, mixed-list string, sampling and
  partition-order bugs). Test gap closed: the routed path waits for the QP's 5 s capability tick.
- **`ai_utilities.q` audit** (`reports/2026-10-30-ai-utilities-audit.md`): Tick-X uses 10 of the
  library's 353 definitions (one hnsw index, one table, no WAL/partitions/options), yet the
  transitive closure is 53% of the file, so trimming does not pay; the HNSW graph is plain q data
  (`set`/`get`, `-8!` round-trip verified) and `.ai.hnsw.put` appends synchronously; the "local
  efSearch patch" the reference warns about is upstream 1.2.9 (all three copies byte-identical).
  **Recommendation: option (c)** — delete the 6,485 vendored lines and add a ~300-line Tick-X-owned
  `components/dual-mode/src/hdb-index.q` (`.hdb.index.build/append/persist/load/setEfSearch/search`)
  over `kx.ai`, keeping the `.hdb.aiu.*` names, the `aiu/<procName>` root and the writer/reader
  protocol; 3–4 days incl. Linux reruns; parity proven by the existing suites plus a one-off
  recall-overlap comparison (>=0.95 expected). **Awaiting Nick's go-ahead before implementation.**
- **`SEARCH_PARAM_MODE` + interview skill landed** (`reports/2026-10-30-searchvec-interview.md`):
  `permissive` (default; table→vectors role, index→hnsw0) | `strict` (reference messages), read once into
  `.api.searchParamMode`, discoverable via `.api.searchConfig[]`; dual-mode harness 73/73 default,
  73/73 `--strict`, 76/76 scaled; mcp 51/51; the three oracle skips are now mode-aware checks; MCP tools
  already pass table and index so they are strict-safe. Project skill `.claude/skills/tickx-interview/`
  ("grill me" procedure, 12-question dual-mode search tree with defaults → settings, build-brief
  template); pointers in components/README.md and CLAUDE.md. Open: a `kdbx_search_config` MCP tool;
  one index set per vectors role (multi-corpus needs an hdb-ext extension).
- **HALTED at 97% usage (2026-10-30 evening).** Contract/unit agent stopped mid Step 2
  (`reports/2026-10-30-contract-unit.md` is its checkpoint). Landed and verified: `core/VERSION` 1.0.0,
  `.comp.version/.comp.core/.comp.modules` in all 10 manifests, `tests/test_components.py` 10/10 (semver,
  core-major match, `kx.*`-only modules), launcher `ra_check_component_contract` (core-major mismatch and
  missing `kx.*` module refuse to start; `RA_SKIP_MODULE_CHECK=1` bypass) with the negative check
  transcript in the report. **Unverified**: core and query-api harnesses after the launcher edit (were
  running when stopped). **Not done**: `tests/unit/run-unit.q` exists as a skeleton only — no suites,
  no `tests/unit/README.md`, no `.gitlab-ci.yml` unit/contract jobs. No q processes left; tree parses.
**Halt protocol** (usage cap at ~92% when this started): if a session ends abruptly, resume by
reading this entry, `reports/2026-10-30-*.md` (agents write them incrementally), `git status`, then
rerun `python3 core/tests/run_e2e.py` and the harness of every component whose files changed;
kill any leftover q with `pgrep -fl procName`.

### 2026-10-29 — Phase 8+9 verified (macOS + Linux + GPU), reviewed and hardened; oracle passes

Reports: `reports/2026-10-29-{macos-regression,phase8-9-review,linux-gpu,oracle,oracle-fixes}.md`.

- **Regression after the launcher change**: core 55/55, intraday 56/56, query-scaling 69/69,
  query-api 59/59 plain+scaled, batch-ingest 53/53, dual-mode 66/66 + 69/69 (real MiniLM), unit 8/8,
  ruff clean on in-scope Python, docs strict. Unused `pandas` dropped from dual-mode requirements.
- **Independent review of doc-ingest/gpu/mcp/deploy** — 13 findings fixed, three high: deploy
  `run-proc.sh` died under `set -e` before exec'ing q whenever a component lacked `core_args`/`core_env`
  (every default compose stack); `mcp.sh` word-split the server env (a `"query: "` prefix killed the
  start); three Helm overlays were still the reference chart's and rendered no GPU HDB/MCP/workers.
  Medium: Helm sub-switches removed (`components.<n>.enabled` is the one gate), GPU writer never loaded
  an artifact it had not built, ingest GW handle leak, `populate-data.sh` rewritten, compose worker
  count documented. Terraform now provisions one ECR repo per built image (`var.ecr_images`;
  `terraform validate` NOT run — no terraform locally; HCL parse-checked). Launcher contract now says
  `core_env` values must not contain whitespace.
- **Linux (EC2 L4) at full parity** once the host volume was grown to 193 GB: all harnesses equal the
  macOS counts with real embeddings and the pykx tokenizer; mcp 45/45 + 51/51. **GPU proven** with
  kx.gpu 2.8: aj 21x warm, sort 5.6x, VWAP 2.5x, CPU==GPU. Fix: `gpu-benchmark.q` was written against
  a dead pre-release API and silently fell back to CPU everywhere (same defect in the reference, left
  untouched); the e2e check that should have caught it could never pass (`like` pattern) — both fixed,
  gpu 51/51 Linux (1 SKIP: CAGRA) / 50/50 macOS (2 SKIPs). **kx.cuvs** downloads anonymously from the KX
  portal (zip at `~/tick-ref-test/tmp/l64-cuvs.zip` on the host) but installing/loading a downloaded
  native module was refused by the permission classifier — Nick to run the 4 steps in
  `reports/2026-10-29-linux-gpu.md` (unzip to `~/.kx/mod/kx/cuvs`, `install_deps.sh`, load, rerun gpu).
- **Oracle (verification plan item 4)**: `tests/oracle/` carries the reference suites with path/schema
  edits only (`run_oracle.py --with-mcp`). Against the composed stack `-c dual-mode,query-scaling,
  intraday-writedown,query-api,batch-ingest,doc-ingest,mcp -m 2`: api-test 68/68 (+4 deliberate skips),
  ingest 19/19, security ALL PASS, e2e 135/135 (+11 deliberate skips), rest 10/10 (+2). Reference
  defects D1,D2,D3,D4,D6,D7 all PASS on Tick-X. Fixes it drove: intraday-writedown now hands `-idbPort`
  to QP_i (intraday+query-scaling composes; ARCHITECTURE §7 row updated); D7 via new `core/utils/rest.q`
  (`.restgw.requireDate`, 500→400 rewrite because kx.rest has no 4xx helper) used by every HDB `d`
  route; `shutdown.sh` no longer kills processes its topology cannot resolve (other stacks in the same
  checkout); `samples/analytics/content-analytics.q` adds `/content/{hdb,meta}` when dual-mode is
  attached; `.api.searchVec` defaults (table→vectors role, index→hnsw0; the reference rejected omission)
  documented in the dual-mode README — **a deliberate API change for Nick to confirm**.
- **Linux rerun after the fixes** (`reports/2026-10-29-linux-rerun.md`): core 55/55, intraday 56/56,
  query-scaling 69/69, dual-mode 66/66 real, oracle 68/68 / 19/19 / ALL PASS / 135/135 / 10/10, unit
  8/8 — identical to macOS, no file changed.
- Open: kx.cuvs install (above); `terraform validate`; Nick's decisions from the alignment report §7;
  confirm the `.api.searchVec` defaults; `tick/`/`tick-x/` deletion.

### 2026-10-28 — Linux parity, Phase 8+9 built and verified on macOS, TorqX alignment study

- Linux parity for phases 0–7 recorded in the 10-26 entry below (all green; dual-mode in fake mode).
- **Phase 8 + 9 built** by a subagent (full report: `reports/2026-10-28-phase8-9.md`):
  `components/doc-ingest` (ingest.q carried with `.catalog.roles`, hdbwrite.q, `.hdb.refresh` + `-T`
  disarm, writer via `.hdb.capability`vectorWriter`, pykx tokenizer; reference bug fixed in
  `createCollection`; INGEST_PORT default 5020 to avoid QR_PORT), `components/gpu` (hdb-cuvs.q carried
  as `hdb-gpu-ext.q` behind trapped gates, `cuvsCapable`, `searchVecGpu` target, D9 applied, cuvs tests
  + cpu-vs-gpu + vbench carried), `components/mcp` (server moved whole; search tools registered only
  when `.api.searchVec` exists; `both`→`all`; client suite rewritten for the sample schema),
  `components/deploy` (Dockerfiles + `run-proc.sh` foreground launcher, compose with per-component
  profiles and a gpu overlay, Helm chart `kdbx-tick` with component gates, ArgoCD app, Terraform).
  Core/shared edits: launcher hook `comp_<n>_core_env PROC` (per-process env such as
  `LD_LIBRARY_PATH`/OMP for the gpu HDB) in `core/scripts/lib/launch.sh`; dual-mode extension points
  `.hdb.searchBackends`, `.hdb.indexSources`, `.api.validateSearchParams`, `includeDuplicates`;
  `tests/test_components.py` prunes `.venv`/`node_modules`/`__pycache__`.
- **Verified on macOS**: doc-ingest 69/69 and 71/71 scaled (real pykx+transformers tokenizer);
  gpu 50/50 and 52/52 scaled (2 SKIPs each: no kx.cuvs/GPU on macOS); mcp 45/45 and 51/51
  `--with-dual-mode` (real MiniLM both sides); unit tests 8/8; `docker compose config` for every
  profile; `helm lint` 0 failed and `helm template` for every overlay; diagrams; mkdocs strict.
- **Verification gaps at session end** (see the report's resume checklist): core harness after the
  `launch_q` edit; regression of the six existing component harnesses; Linux reruns (host disk full,
  python 3.14 there, no kx.cuvs); kx.gpu proof on the L4; oracle suites (verification plan item 4);
  deploy `run-proc.sh` execution; known defects listed in the report (populate-data.sh pod names,
  compose `query` profile hardcodes two triplets, Helm sub-switch semantics, diagram crowding).
- **Alignment study** (`reports/2026-10-28-torqx-alignment.md`): Tick-X vs TorQ/kdbx-modules/TorqX;
  verdict ~40% of q code duplicates TorQ (router/workers, writedown, loader), ~60% new (catalog,
  component contract, metrics, capabilities, dual-mode, harness); five-layer coexistence model;
  six-step path (version the contract, kx.test + CI, `.timer`/`.hooks` module swaps, app-outside-repo,
  `torqx-wdb` interop component, gateway differential). Decisions open for Nick are listed in its §7.
- Housekeeping pending: drop unused `pandas` from `components/dual-mode/requirements.txt`.

### 2026-10-26 (later) — Phases 4–7 landed; 7 verified with real embeddings

- **Phase 4 verified**: `components/query-scaling/tests/run_e2e.py` = 69/69 after the core harness
  gained a single port pool (`--port VAR`, `--port-range N`; component wrappers use it).
- **Phase 5 done**: `components/query-api/` (api.q with D2 bare-column allowlisting via
  `.api.allCols`, string filters cast by `.api.castFilters`, `compareWindows` uses `value` not
  `eval`; api-cmp.q; gw-ext.q loads the schemas before api.q and checks only the tables it added;
  qsql security suite). Harness 59/59 plain and 59/59 with query-scaling `-m 2`.
- **Phase 6 done**: `components/batch-ingest/` (batch.q with `.batch.cellParsers` extension point,
  refuses non-partitioned tables; `utils/hdbwrite.q` shared splay primitives; `batch-load.sh`,
  `reload-hdb.sh` writer-first with bounded waves, `reload-hdb-helper.q`). Harness 53/53.
- **Core changes for 7**: `.main.loadDir` and `catalog-gen.q` accept colon-separated directory
  lists (a component appends its schema dir to `SCHEMA_DIR`); gw.q gained `.kxgw.handlers` +
  `.kxgw.addTarget[target;handler]`, consulted first by `.kxgw.dispatch`, so a component can add a
  target without replacing dispatch. Core harness still 55/55.
- **Phase 7 done**: `components/dual-mode/` — `schemas/dual-mode-schemas.q` (`content`, `vectors`
  only), `src/catalog-ext.q` (roles, hdb-only, partitioned, validator), `src/hdb-ext.q` (index
  block carried from DM hdb.q 13–441 minus the cuVS gates; `indexVectors`; capabilities through
  `.hdb.capabilities`; refresh via `.hdb.hooks.afterLoad`; **D5 reader retry**; `.hdb.search` /
  `.hdb.searchTokens` moved here from qp.q so the core's synchronous GW serves them), `src/gw-ext.q`
  (`.api.searchVec/searchTokens/listIndexes`, `.api.heavyCols`, `.kxgw.addTarget` for both
  targets), `src/qp-ext.q`, `src/qr-ext.q`, `src/batch-ext.q`, `src/enrich-load.q` (uses
  batch-ingest's hdbwrite.q), `scripts/{hooks,enrich,prestage-models}.sh`, `scripts/chunk-pdf.py`
  (pypdf, sentence-aware packing), vendored `utils/ai_utilities.q`, `scripts/embed_{text,query}.py`
  (defaults now `sentence-transformers/all-MiniLM-L6-v2`, 384 dims, no prefixes, env-driven;
  `embed_query.py --query-file`), `requirements.txt` (+ `.venv`, gitignored), README, fragment.
  Not carried: `enrich-batch.sh`, vbench/recall tooling, `annotations`, trade/chat generators.
  Harness `components/dual-mode/tests/run_e2e.py` (real MiniLM when `.venv` exists, else `--fake`):
  66/66 plain, 69/69 with query-scaling `-m 2` and `VECTOR_HDB_COUNT=2` (reader loads the
  writer's shared index and becomes capable; search routes only to capable workers).
- Diagrams regenerated (`./arch/compose.sh --all 2`): dual-mode fragment relabels/resizes the HDB,
  adds the index store, the enrichment pipeline and the search-API box under `.api`.
- Lessons: `sv` is a q keyword (do not use it as a variable); `"1"~getenv`X` is always false
  (atom vs list — use `"1"=first getenv`X`); a one-shot q tool logs to its own `PROCESS_LOG_DIR`
  file once `.log.initFile` runs, so tests must read `BATCH_*.log`, not the tee'd console; chunked
  CSV cells span lines, so count rows from the producer's summary, not `read0`; passing document
  text on a shell command line breaks on quotes — hand files to Python instead.
- **Linux rerun (2026-10-28, EC2 `10.216.208.153`)**: core 55/55, intraday-writedown 56/56,
  query-scaling 69/69, query-api 59/59 plain and scaled, batch-ingest 53/53, dual-mode 62/62 and
  65/65 scaled in `--fake` embedding mode (the host disk is full with other users' data, so no
  torch venv; the 4 model-dependent checks are the difference from the macOS 66/69), contract tests
  OK. Two portability fixes: `embed_text.py`'s `--fake`/`--reuse-embeddings` paths are now
  stdlib-only (the module-level numpy/pandas imports crashed the advertised fallback on a bare
  Python), and the dual-mode/query-scaling suites honour `TMPDIR` for their work dirs. Real-embedding
  dual-mode on Linux still pending until space is freed (needs ~3 GB).
- Not yet: Phase 8 (doc-ingest, gpu, mcp), Phase 9 deploy; `tick/`/`tick-x/` deletion awaits the
  parity decision.

### 2026-10-26 — resumed; Phases 3, 4, 10, 11 landed

- **Phase 3 verified**: `components/intraday-writedown/tests/run_e2e.py` = 56/56 on macOS (test
  predicates fixed: `asc` of procNames, re-measured baseline before the IDB restart).
- **Phase 10 done**: `arch/compose.py` + `arch/compose.sh` (fragment format in the module docstring),
  `arch/base/core.drawio` (stable ids), fragments for intraday-writedown and query-scaling,
  generated `arch/{core,intraday-writedown,query-scaling,composed}.drawio.png`. CLAUDE.md amended
  (composed sources are the one exception to the PNG-only rule). Zones: intraday left of RDB and
  right of HDB (x<400, 880..1050), query-scaling column at x>=1110 and QR below the GW.
- **Phase 11 done**: `mkdocs build --strict` passes (symlink generator links every relatively
  referenced file; `samples/README.md` added; nav lists both components).
- **Phase 4 built**: `components/query-scaling/` — qr.q (generic `caps` + `.qr.targetRequires`,
  D1 applied), qp.q (peers as data from `-<tier>Port`, `all` fan-out via `.db.execAsync` with a
  flat pending dictionary, `.qp.handlers` extension point, D8 applied, trapped `.z.ps`),
  gw-ext.q (deferred-sync dispatch, REQUESTS, callback/cancel/timeout, `.kxgw.inflight`),
  tp-ext.q (leader failover), rest-gw.q (tagged errors, `-p rp,PORT`), utils/{wait-ready,
  add-hdb-peer}.q, scripts/{hooks,scale}.sh (helpers namespaced `comp_query_scaling_i_*`),
  tests/{e2e-test.q,slow-client.q,run_e2e.py}, README, fragment. Manual smoke on ephemeral ports
  passed: fan-out, dictionary form, per-tier errors, -T timeout as error, 4 concurrent slow
  queries -> 1 BUSY with MAX_QUEUE_DEPTH=1, worker death -> GW timeout -> relaunch with zero
  in-flight, scale up/down with leader EOD list widening, scoped shutdown of 14 processes.
  **Harness `components/query-scaling/tests/run_e2e.py` first run failed at startup (likely raced
  the helper rename) — rerun pending.** Core harness still 55/55 with the gw.q `(),key query` fix.
- Lessons: q dictionaries cannot have an atom key (`` `a!x `` is 'type) so no "atom key" case
  exists; `keys` is a q keyword (use another local name); a dictionary of result dictionaries
  collapses into a table and later amends fail with 'mismatch (keep flat dictionaries keyed by a
  composite symbol); `@[f;(a;b);..]` applies a dyadic f to one argument — use `.[f;(a;b);..]`.

### 2026-10-22 — session paused mid-Phase 10 (resume here)

Done, all uncommitted on branch `core-functionality-improvements` (the user commits):

- **Phase 0 + 1 (core)**: `core/` built from `tick/` with `RA_HOME`/`RA_CORE` path resolution,
  `-ext`/`RA_EXT_<PROC>` and `-extAll`/`RA_EXT_ALL` extension stages, `.hooks.pc` chain,
  protected timer, logging/tls/metrics backports, mandatory catalog (`core/utils/catalog.q`,
  `config/catalog.q`, `catalog-gen.q`), tier registry + `all` (no `both`), RDB roles/hooks,
  HDB hooks/capabilities/`-T` disarm, FH `.fh.upsert.*` publishers, RTE with both
  conventions (`.rte.autoPairRaw`), scripts (`lib/launch.sh`, startup/shutdown/restart/
  monitor/rotate-logs/fh-timer/makeCerts, topology record, portable), `core/README.md`.
  Samples: `energyRaw`→`energy` raw/final demo, no `date` column on partitioned tables,
  `samples/env/core.env`, `fh-analytics/publish-synthetic.q`, `fh-analytics-csv/`.
  Tests: `core/tests/{api,rest,e2e}-test.q`, `core/tests/run_e2e.py` (`--suite`, `--env`, `-c`).
  **Verified 55/55 on macOS and 55/55 on the Linux host** (`~/tick-ref-test` rsync copy).
- **Phase 2**: `components/_template/` (component.q, component.env, hooks.sh, README skeleton),
  `components/README.md`, `tests/test_components.py` (6 tests pass).
- **Phase 3 (intraday-writedown)**: `components/intraday-writedown/` complete
  (component.q/.env, hooks.sh, src/{catalog-ext,tp-ext,gw-ext,rdb-writedown,rdb-chained,idb}.q,
  tests/{e2e-test.q,run_e2e.py}, README.md). Manual smoke on ephemeral ports passed end to
  end (flush, disjoint tiers, chained restart re-registers, EOD 65=65, staging cleared,
  8 processes shut down). **The component harness `components/intraday-writedown/tests/run_e2e.py`
  has NOT yet been run** (it was about to start when the session paused; ~3 min).
- **Phase 11 (mkdocs)**: `mkdocs.yml`, `requirements-docs.txt`, `scripts/gen-docs-symlinks.sh`,
  `.gitlab-ci.yml` pages job, `.gitignore` entries. `mkdocs build --strict` (venv at
  `/tmp/mkdocs-venv`, may be gone) fails only on the missing `arch/core.drawio.png`.
- `tick/` and `tick-x/` are untouched and still runnable (shared `samples/schemas` gained
  `energyRaw` and lost `date` on energy; their tests were not re-run after that).

In flight when paused:

- **Phase 10 composer**: `arch/compose.py` was being written (rejected/unsaved — nothing on
  disk). Design: base `arch/base/core.drawio` = the XML embedded in `arch/tick.drawio.png`
  (zTXt chunk, zlib; cell ids fh/tp/rte/tplog/rdb/hdb/hdb-disk/gw/e-*), fragments at
  `components/<c>/arch/fragment.drawio` with new cells plus base-cell modifications via
  attributes `relabel/restyle/move/resize/remove/stack`, `{m}` scale substitution, stack-of-N
  expansion per CLAUDE.md, `--mermaid` output, export via
  `/Applications/draw.io.app/Contents/MacOS/draw.io -x -f png -e -o out.png in.drawio`.
  Planned base layout (wider than tick): FH(450,80) TP(470,240) RTE(640,240) tplog(350,251)
  RDB(460,440) HDB(700,441) disk(771,476) GW(550,660); intraday zone IDB(250,440),
  CHAINED_RDB(880,440); remove e-rdb-hdb and e-gw-rdb, add rdb→idb "flush", idb→hdb "EOD
  merge", tp→crdb "pub", gw→crdb "rdb", gw→idb "idb", relabel rdb "RDB (writedown)".
  Outputs needed: `arch/core.drawio.png`, `arch/intraday-writedown.drawio.png`,
  `arch/composed.drawio.png`; then `mkdocs build --strict` passes; amend CLAUDE.md PNG-only rule.

Next after that: Phase 4 query-scaling, 5 query-api, 6 batch-ingest, 7 dual-mode, 8, 9; delete
`tick/`/`tick-x/` once `core + intraday-writedown` is accepted as tick-x parity.

### 2026-11-16 — post-batch fixes (N1, G2/G3, N2, N3, mcp.sh, test hardening)

- **N1:** the TP now takes its boot date from the newest `<prefix>yyyy.mm.dd` log when that is dated
  today or later (`.u.bootDate` in `core/src/tick.q`), so a restart after a forced `.u.endofday[]` no
  longer reopens the saved day's log. Core Phase 7c reworked to be independent of that edge; Phase 7d
  added. Core e2e 75/75 on 8 of 8 Linux runs (was 67/69 in 3 of 6).
- **G2/G3:** `.hdb.cuvs.i.envB` parses the env var as a number; `.hdb.cuvs.normalize` falls back to q when
  `.cuvs.cagra.normalize` is absent. Verified live on the GPU host (`persistent -> 1b`, normalize matches).
- **N3:** the gpu e2e benchmark runs through `cuvs_run` (gpu 61 / 66 without `LD_LIBRARY_PATH`).
- **N2:** oracle expects exactly the 8 gated MCP tools, reading only the Tools section of `test_client.py list`.
- **`mcp.sh`** with no or an unknown action prints usage and exits 1.
- **Test hardening:** query-scaling e2e kills by pid, not by pattern; catalog and main unit suites no
  longer depend on the checkout path length (q truncates signalled text at 254 characters).
- Unit layer 31 suites / 1448 assertions, 12 skipped, 0 failed; `unittest` 36 OK; oracle 158/158.
- Open items from this entry were closed in the 2026-11-16 round 3 entry below.

### 2026-11-16 (round 3) - error contract, REST/MCP errors, priority election, double count

- **Tool rename:** the raw-table `.ai` search tool is `kdbx_raw_hybrid_search`; `kdbx_hybrid_search` is the
  gateway tool only. `register_tools()` refuses and logs a repeated name; tests fail on any clash.
- **Error contract:** every `.api.*` entry point (query-api, dual-mode search, gpu validation) returns
  `` `error`msg!(text;"") `` for validation failures and never signals; tier or worker runtime errors keep
  `` `error`msg!("RDB query failed";"type") ``. `.api.qsql`, `.api.meta` and `.api.compareWindows` check
  `.catalog.allowed`; `.api.query` rejects unknown keys; `.api.meta (::)` works (Q3, Q4). Docs aligned.
- **REST:** one status mapping in `core/utils/rest.q` for the core GW and the query-scaling adapters
  (400 validation, 503 unavailable/busy, 504 timeout, 500 query failed; partial `all` is 200 with per-tier
  errors); bad `t1`/`t2` return 400; R1-R3 fixed.
- **MCP:** `utils/errors.py` classifies error dicts and tier results; error dicts are `status: error`,
  partial tier failures `success` with `partial: true`.
- **GW reconnect:** `GW_RECONNECT_MS` (default 5000) replaces the 31-59 s wait after a tier restart (N4).
- **Priority election with a fenced EOD** (core 1.3.0, query-scaling 0.2.0, intraday-writedown 0.3.0): the TP elects by (priority, shortlex name, handle), only a strictly lower priority
  preempts, `.u.endAs` tells each RDB whether it is the saver, followers hold the closing day until the
  leader acks (re-issue to the next leader when the save fails or the leader dies), staging is date
  stamped. Report: `reports/2026-11-16-priority-election-fenced-eod.md`.
- **Regression:** the macOS full regression passed: core 83/83, query-scaling 98/98, composition 81/81, routing 55/62,
  lifecycle 35, intraday 66, batch 57, query-api 86/86 plain and scaled, dual-mode 85/85 plain, 85/85 strict, 88/88 scaled, doc-ingest 79/81,
  mcp 73/79, gpu 50 (`RA_SKIP_MODULE_CHECK`), oracle 163/163, unit 1835 / 34 suites / 9 skipped, unittest 37.
- **Intraday-writedown + query-scaling double count fixed:** replicas shed like the chained RDB and are
  ineligible to lead; a day with the writedown RDB down is saved on its return from staging plus the TP-log tail.
- **Launcher:** `ra_init` resolves physical paths (`pwd -P`), fixing restart/shutdown/reload-hdb through a
  symlinked checkout; the lifecycle test no longer writes `app/` into the checkout.
- **Housekeeping:** doc-ingest catalogue is read-only after a failed load; MCP settings read only the server's
  own `.env`; `cagra-stack` and stray proclogs removed; kx.test confirmed absent on the Linux host.
- **One clock (2026-11-17 follow-up, found by a regression on an EST host between 19:00 and
  midnight local):** the TP's day is the local date (`.z.D`, rolled from `.z.P` at local midnight),
  but the sample feeds, the batch loader, doc-ingest and enrich-load stamped `time` with UTC
  `.z.n`, and the intraday-writedown cutoff / watermark was UTC `"n"$.z.p`, so the time of day
  wrapped at UTC midnight in the middle of the TP's day: the flush wrote the wrong rows and the
  watermark shed unwritten ones. Everything now uses the TP's local clock: feeds and loaders stamp
  `.z.N` (`.z.Z` for the weather `dateTime`), doc-ingest writes the `.z.D` partition, the cutoff is
  `.rdb.i.cutoff[.z.P]` (local time of day minus the interval, floored at `0D00:00` so the first
  interval after midnight neither flushes the whole new day nor sheds the next one unwritten), and
  the QR / GW age metrics subtract `.z.P` from the `.z.P` they stored. The e2e, REST and oracle
  suites take "today" from the TP (`tph ".u.d"` before `.u.endofday[]`) or `.z.D`, never UTC `.z.d`,
  which failed every evening west of UTC. Unit assertions with an injected clock
  (`.rdb.i.flushAt`) cover the cutoff in `components/intraday-writedown/tests/unit/writedown-test.q`.
  `tick-x/` keeps its UTC cutoff as the frozen predecessor.
- **Still held:** `ai_utilities.q` replacement; RA_COMPONENT_PATH/RA_APP; unit coverage items 3 and 4
  (qp/qr, core process bodies); migrating the RDB roles onto the subscriber helper. The subscriber
  helper, the unit findings and coverage items 1 and 2 were released and done on 2026-11-17 (next entries).

### 2026-11-17 — shared TP subscriber helper; core 1.4.0

- **`core/utils/sub.q`** (loaded by `main.q` in every process, inert until a process calls
  `.sub.add`): one implementation of connect with the RDB's backoff-and-jitter retry, `.u.sub`
  semantics with the union rule, replay of the day's TP log captured in the same synchronous
  call as the subscribe (exactly `.u.i` messages, so no gap and no duplicate), a `reset` before
  every replay, one `.hooks.pc` and one `.timer.funcs[`subReconnect]` entry for every
  subscription at the `TP_RECONNECT_MS` cadence, the root `upd` installed as a router keyed by
  subscription (a process's own `upd` is kept as the fallback and warned about: spec D2 option
  a), `.u.end` chained to each subscription's `onEnd`, `.sub.status[]` and the `sub_*` metrics.
  Replay is skipped with the reason on a `-noPersist` TP ("no tplog") or an unreachable log
  file (D1, D3 as recommended; the snapshot pull from the RDB is a follow-up), marked `failed`
  when `-11!` fails on a corrupt tail. API: `.sub.add` / `.sub.extend` / `.sub.remove` /
  `.sub.status` / `.sub.h` plus `.sub.connect` / `.sub.reconnect` and the optional
  `onConnect` / `onDisconnect` / `connect` keys the RTE needed. `core/VERSION` 1.3.0 -> 1.4.0
  (additive); no manifest changed its `.comp.core`.
- **RTE migrated** (D4: only the RTE): `.rte.addSubscription` / `.rte.addEnrichment` /
  `.rte.pub` unchanged, `.rte.upd` is the handler, replay `none` (the RTE republishes what it
  enriches, so the residual gap of a TP restart stays and is documented), `TP_H` kept as a
  mirror for operators and the e2e suite, the RTE's cadence functions plugged into
  `.sub.fastOn` / `.sub.fastOff` so the pinned `tp-reconnect` suite and the operator message
  are unchanged; about 50 lines of connect / retry / reconnect code removed. The RDB, writedown
  RDB and chained RDB are not migrated.
- **Tests:** `tests/unit/sub-test.q` (102 assertions, the wire stubbed at the helper's seams, a
  fixture TP log written in the suite); `core/tests/fixtures/sub-fixture.q` (the smallest
  complete stateful subscriber) and `sub-fixture-test.q` through the core harness
  (`core/tests/run_sub_e2e.py`: a logging stack and a `-noPersist` stack): per-sym counts equal
  the RDB's after the first connect, after a kill and restart of the subscriber, after
  `restart.sh TP` and after a forced end of day whose `onEnd` ran, replay from the new log
  after the roll, replay=skipped on `-noPersist`. Results in
  `reports/2026-11-17-subscriber-helper.md`.
- **Docs:** CONTRIBUTING §1.1, §2.5, §4, §7; ARCHITECTURE §5.2; core/README extension points;
  OPERATIONS §5 and Known limits; `components/_template/src/subscriber.q` (commented example);
  the `tickx-interview` skill asks the replay mode of every subscribing process.

### 2026-11-17 — unit findings, coverage suites, Linux/GPU close-out, live clock observation

- **Unit findings** (`reports/2026-11-17-unit-findings-fix.md`): of the 15 pinned findings, G2, G3, Q3, Q4 and
  R1-R3 were already fixed by round 3; G1, Q1, Q2, B1, D1-D3 were fixed now (`catalog-gen.q`, `api.q`,
  `batch.q`, `ingest.q`) and M1 was settled as data-only manifests (template comment, ARCHITECTURE 5.1).
  A sweep also fixed `.rag.search` signalling on a failed gateway call.
- **Coverage suites** (`reports/2026-11-17-coverage-suites.md`): `hdb-index-test.q` (dual-mode index build,
  persist, reload, stale-index and degraded-index decisions, search shapes) and `insert-search-test.q`
  (doc-ingest insert and search). They exposed V1 to V3, D4 and D5, fixed in `hdb-ext.q` and `ingest.q`
  (`.hdb.search` on a data-only HDB, `.hdb.indexList` row shapes, an empty BM25 index on a verifiably empty
  vectors role, `.rag.search` returning hits without text when the content join fails, a latent `cols` signal).
  Unit layer: 37 suites, 2232 assertions, 2227 passed, 5 skipped, 0 failed.
- **Linux/GPU** (`reports/2026-11-17-linux-regression.md`, `fin-1117`): the full regression on the round 3 plus
  clock-fix tree passed at every expected count including the oracle 163/163 and CAGRA live; G2, G3 and the REST
  status codes (400, 404, 500, 503 busy and unavailable, 504) were probed live; kx.test is not installed on the
  host. A final pass on the tree with today's edits follows.
- **Writedown clock** (`reports/2026-11-17-writedown-clock-observation.md`): the local-midnight wrap was observed
  live (47 of 47: cutoff floored at 0 through the first interval, rows exact across the roll). The UTC-midnight
  script `tests/live/utc-midnight-observe.sh` passed its dry run; the real run at 19:00 EST is still to do.
- **Agents:** the delegation model is now part of the repository (AGENT.md sections 3 and 6,
  `.claude/agents/`, `.claude/skills/tickx-batch/`).
