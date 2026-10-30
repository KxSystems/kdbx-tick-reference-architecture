# Tick-X and TorqX: coexistence, two SDLCs, and an honest duplication audit

Prepared for Nick Sansone, 28 Oct 2026. Read-only analysis. Sources: `~/KDB-X/aiNativeSdlcKbdxSystems.md` (cited below as "the pointer doc", by section), `~/KDB-X/kdb-core-dev-coding-agent.pdf` (13 pages, April 2026), the Tick-X repo at `~/Git/reference-architectures/kdbx-tick-reference-architecture` (branch `architecture-resurface`, HEAD `1416563`), the public `DataIntellectTech/kdbx-modules` tree (`main`, 46 modules with `init.q`), `TorqX-POC` README and `di/torq/torq.md`, `consistency.md`, the Data Intellect blog, and the KDB-X module index and framework quickstart on code.kx.com. No local copy of TorQ core or kdbx-modules exists under `~/Git` or `~/KDB-X`; `~/Git/dataIntellectTech/Dev-Training` holds only app-level TorQ training repos (TorQ-FX, TorQ-Custom, TorQ-DataQuality).

## 1. Where I agree with the pointer doc, and where I would sharpen it

The pointer doc's central move (§2, §2.4) is right: components are the outer contract, modules are the inner unit, and a Tick-X component should become "a manifest, its hooks and a set of modules". The kx.test position (§6.2) is right, and the seven gates (§8.1) with gate 4 as the one that matters are the correct frame for both SDLCs below. Four points need sharpening, because they change the path forward.

1. **"Named hooks remove the ordering dependency" (§2.3 item 2) is only true for `.z.pc`.** `core/utils/hooks.q` chains exactly one event, `.z.pc` (24 lines). `.z.ph` is still wrap-by-load-order: `core/utils/metrics.q:185` hands back to "whatever owned .z.ph before us", and `components/query-scaling/src/rest-gw.q:76` has to "put the metrics routes back in front" of kx.rest. The intraday-writedown component "reassigns `.rdb.eod`" (its README, "How it attaches"), which is reassignment, not a hook. TorqX's `di.torq.handlers` covers every `.z.*` event with pre/exec/post phases. On this axis TorqX is ahead, not behind.
2. **The modules-first recommendation (§2.2 item 1) targets the wrong files.** `core/utils/timer.q` is 21 lines, `tls.q` 35, `hooks.q` 24. Turning them into modules is packaging work with no behavioural payoff. The duplicated units that matter are the gateway and router (about 650 lines across `core/src/gw.q`, `qr.q`, `qp.q`, `gw-ext.q`), the writedown path (282 lines) and the batch loader. That is where a module swap or a differential test changes the economics.
3. **kdbx-modules is less versioned than §1.2 implies.** Of the 46 module directories, 13 have no `VERSION` file (including `di.timer`, `di.api`, `di.cache`, `di.dataloader`, `di.querylog`, `di.tz`, `di.k4unit`) and only 12 carry `deps.toml`. `di.torq.proc.rdb/deps.toml` pins `di.torq.servers` 0.5.0, `di.subscriptions` 0.2.0, `di.dbwrite` 0.1.0, all pre-1.0. `depcheck` therefore covers under half the graph, and "a missing `deps.toml` is a silent no-op" (`consistency.md`). Pinning by commit is not a precaution, it is the only pin available.
4. **Tick-X has no story for an application outside the repository.** TorqX separates framework (`TORQXHOME`, a kdbx-modules checkout) from application (`TorqX-POC`, 37 files of config and two custom process types). In Tick-X the application is the repo: `config/catalog.q`, `samples/env/core.env`, `samples/schemas`, `samples/analytics` all live beside `core/`. The pointer doc's §9.1 layout keeps that shape. For the "building on it" SDLC (section 5) this is the largest gap.

Two smaller corrections: the module index lists Unit Test at 1.0.1, not 1.0.0 (§6.2); and `ARCHITECTURE.md` lines 3 to 5 still read "No code in this repository has been changed to match this document yet" at HEAD, which the pointer doc already flags (§7.1 item 6) and which is still true.

The PDF is relevant in one way: its thesis that "the gap is metadata, not connectivity" and its `.ai.meta` / `kx-meta` plan give Tick-X's query-api and catalog an official discovery surface to target (`aimeta` `/meta` route), rather than inventing a fourth.

## 2. Reinventing the wheel: item by item

Verdicts: **reuse** (take the existing thing as is), **wrap** (keep the Tick-X interface, implement over the existing thing), **keep** (own it, with the reason), **new** (nothing comparable exists).

| Tick-X capability (where) | TorQ / kdbx-modules / TorqX | Official KDB-X | Verdict |
| --- | --- | --- | --- |
| Bootstrap and extension loading: `core/utils/main.q` steps 1 to 10, `-ext`/`RA_EXT_<PROC>`, `-extAll`/`RA_EXT_ALL`, `.ra.extend[]` | `torq.q` code cascade (`common`, proctype, procname, `order.txt`); `di.torq.init` steps 1 to 13 with `loadappcode`; custom proctypes via `\l code/processes/X.q`, "not `use`" (`torq.md`) | `use`, `export`, `QPATH`, `.z.m` | **keep**, but it is a partial duplicate: `-ext` is TorQ's per-proctype cascade keyed by component instead of by directory. Keep because it is the capability-level seam; add `use` for the inner unit. |
| Deployment catalog: `core/utils/catalog.q` (88 lines), `config/catalog.q`, `.catalog.placement/partitioned/streaming/tiers/roles/validators`, fail-loud validation in every process | Nothing equivalent as a single validated placement contract. `di.dataaccess` table properties and gateway routing attributes cover parts. | `aimeta` `/meta` (discovery, not placement) | **new**. The one Tick-X idea TorqX genuinely lacks. Expose it through `aimeta` rather than a fifth surface. |
| Launcher library: `core/scripts/lib/launch.sh` (291 lines; `ra_resolve_components`, hooks `comp_<n>_*`, two-pass verify, topology record, Bash 3.2, macOS) | `torq.sh` + `process.csv`; `torqx.sh` start/stop/restart/status/export-systemd/tmux; start order manual (TorqX README) | none | **keep** now; converge later. Portability and composition are real advances. `process.csv` as a process registry is the more reusable idea; Tick-X derives topology from env and manifests. |
| Logging: `core/utils/logging.q` (`.logger:use`kx.log`, line 12) | `.lg`; `di.util.log` "modelled on kx.log" | `kx.log` 1.0.0 | **reuse** (already done). Good. |
| Timer: `core/utils/timer.q` (21 lines, protected `.z.ts` dispatcher over `.timer.funcs`) | `di.timer`: jobs table, five scheduling modes, enable/disable, `setcp` for backtests; no `VERSION` | none | **wrap**. Keep `.timer.funcs` as the facade, implement over `di.timer`. Tick-X's is a dispatcher, not a scheduler. Cheapest first swap. |
| Hook chains: `core/utils/hooks.q` (`.hooks.pc`, `.hooks.run`) | `.dotz.set` onion; `di.torq.handlers` registry with pre/exec/post for all `.z.*` | none | **wrap**. Generalise `.hooks` to every `.z.*` event with phases, or adopt `di.torq.handlers` outright. See §1 item 1. |
| TLS dial and host awareness: `core/utils/tls.q` (35 lines) | `.servers` handles `tcps`, `-E`, attributes, discovery | none | **keep** (tiny, k8s-aware). Fold into a servers module if one is adopted. |
| Metrics endpoint: `core/utils/metrics.q` (205 lines; `/metrics /health /ready` on the process port, `.metrics.collectors`) | monitor process, `di.datadog`, `di.memstats`; no Prometheus exposition on the existing port | none | **new**. Keep. Shallow-readiness reasoning in the header is good design. |
| Gateway tier registry and dispatch: `core/src/gw.q` lines 40 to 130 (`.kxgw.TIERS`, `addTier`, `addTarget`, sync `dispatch`, `all` fan-out) | TorQ gateway: async queue, free-server selection, attribute routing, join function, `-30!`, EOD reload blocking; `di.torq.proc.gateway`, `di.serverselect`, `di.asyncdispatch` | none | **keep** the sync core GW (teaching value, 187 lines, `all` semantics in ARCHITECTURE §9.3 are a clean idea). The tier registry is a thin subset of attribute routing. |
| Query router and workers: `components/query-scaling` (QR, QP_N, RDB_N, HDB_N, deferred-sync `gw-ext.q`, REST_GW pool) | The same problem is what TorQ's gateway plus discovery plus `.servers` solve, and have for a decade. Capability routing (`vectorCapable`) maps onto attribute routing. | `kx.rest` (used) | **largest duplication**. Honest verdict: a second async gateway. Keep only if it stays the "simple enough to read" variant; run a differential test against `di.torq.proc.gateway` and decide. |
| RDB roles and EOD hooks: `core/src/rdb.q` (`-role leader/follower/writedown/chained`, `.rdb.hooks.eod/afterReplay`) | `di.torq.proc.rdb` exports `init;endofday;reload;version` (its `init.q`); TorQ RDB defers EOD to WDB | none | **keep** core RDB; roles as data is good. Hook set is smaller than TorQ's `.save.*` hooks. |
| Intraday writedown: `components/intraday-writedown` (282 lines: flush, watermark relay via TP, chained RDB shed, EOD merge) | TorQ WDB `saveandsort`/`save`/`sort` modes + IDB + sort worker; `di.torq.proc.wdb`, `di.torq.proc.idb`, `di.merge`, `di.dbwrite` | none | **duplicate**; keep for pedagogy and differential-test it. This is the best candidate for "a TorqX process as a Tick-X component" (section 3.3). |
| HDB capabilities and refresh: `core/src/hdb.q` (`.hdb.capabilities`, `.hdb.hooks.afterLoad`, `-T` disarm) | TorQ HDB reload; no capability dictionary | none | **keep**; capabilities are new and needed by dual-mode and gpu. |
| Query API: `components/query-api` (`.api.query` validated functional select, `.api.qsqlCheck` parse-tree allowlist, `.api.meta`) | `.api.add` self-describing registry; `di.dataaccess` (`getdata` with validated args and table properties); `di.permissions` | `aimeta` for metadata | **wrap or compare**. `.api.query` and `di.dataaccess.getdata` solve the same problem; the qsql allowlist is closer to new. Publish `.api.meta` through `aimeta`. |
| Batch loader: `components/batch-ingest` (`batch.q`, `utils/hdbwrite.q`, `reload-hdb.sh`) | `.loader.loadallfiles`, `di.dataloader`, `di.dbwrite`, `di.merge` | `kx.pq` for Parquet | **duplicate**. Differential test against `di.dataloader` + `di.dbwrite`; keep `hdbwrite.q` only if the EOD layout parity argument holds. |
| Dual-mode indexes and search: `components/dual-mode` (HNSW, BM25, writer/reader split, `.api.searchVec`) | none; `di.pqx` is Parquet export only | `kx.ai` 1.0.0, `kx.cuvs` 1.0.0 | **new**. One caveat: `components/dual-mode/utils/ai_utilities.q` is 6,485 vendored lines of `.aiu` helpers; check how much `kx.ai` 1.0.0 now covers before carrying it further. |
| Doc-ingest, GPU, MCP (planned Phase 8) | none | `kx.gpu` 2.9.0, `kx.cuvs` | **new**. |
| Discovery | TorQ discovery process; `di.torq.proc.discovery`, `di.torq.servers` | none | Not reinvented: **missing**. Tick-X is static-port only; k8s DNS papers over it. |
| Config | `core.env` + `component.env` fragments | TOML cascade, two roots by three levels (TorqX README calls executable `.q` settings "a footgun") | **keep** for now; env files are inert data, which is the same argument TorqX makes for TOML. |
| Unit tests | none in q; hand-rolled `.t.check` in each `e2e-test.q` | `di.k4unit` per module (1,327 checks), differential vs legacy TorQ | `kx.test` 1.0.1 | **reuse** `kx.test` (pointer doc §6.2). |
| Contract tests | `tests/test_components.py` (6 tests, no q) | `di.torq.depcheck` (manifest-only, pre-load) | none | **new** at the component level; adopt depcheck at the module level. |
| E2e harness | `core/tests/run_e2e.py` (temp dirs, free ports, `--suite`, `--port`, `--port-range`), wrappers per component (53 to 69 checks each) | `run.sh` + `sleep`; integration suites need a commercial licence | none | **new** and better. Keep; make it the shared harness. |

Net: roughly 40 percent of Tick-X q code (gateway/router/workers, writedown, loader) re-solves problems TorQ solved, in simpler form. The remaining 60 percent (catalog, hooks-plus-manifest contract, metrics, capabilities, dual-mode, harness, contract tests, portability) is either new or a real improvement. The duplication is defensible only if the simpler versions stay readable reference implementations and are tested against the mature ones.

## 3. Coexistence architecture

### 3.1 Layers and ownership

| Layer | Owns | Examples | Load mechanism |
| --- | --- | --- | --- |
| L0 KDB-X runtime and official modules | language, IPC, official libraries | `kx.log`, `kx.rest`, `kx.test`, `kx.ai`, `kx.pq`, `kx.gpu`, `kx.cuvs`, `kx.kurl`, `kx.objstor`, `aimeta` | `use` from `QHOME/mod` |
| L1 Community modules | reusable q libraries and process types with `VERSION` and `deps.toml` | `di.timer`, `di.dbwrite`, `di.merge`, `di.tplogmgr`, `di.dataaccess`, `di.torq.proc.wdb`, `di.torq.handlers` | `use` from `QPATH`, pinned by commit via a lock file |
| L2 Tick-X core | bootstrap order, hook chains, catalog, tier registry, launcher, harness; thin facades over L1 | `main.q`, `hooks.q`, `catalog.q`, `gw.q`, `launch.sh`, `run_e2e.py` | `system"l"` at root (keeps IPC entry points at root; no write-boundary problem) |
| L3 Tick-X components | one capability each: manifest, `hooks.sh`, extension files, tests, README | `intraday-writedown`, `query-scaling`, `dual-mode`, a future `torqx-wdb` | `-ext` files at the process's extension point; extension files `use` L1 modules |
| L4 Application | catalog, schemas, analytics, enrichments, env, custom components | today `config/`, `samples/`; should be its own repo | `RA_HOME` installed, app dir referenced by env |

Rule of thumb, extending the pointer doc §2.4: **a component may `use` a module; a module never knows about components.** The core never `use`s a `di.*` module directly except behind a facade (`.timer`, `.hooks`) so the core stays runnable with official modules alone.

### 3.2 A Tick-X component depending on a TorqX module

Example: `components/batch-ingest/src/batch.q` replacing its splay primitives.

```q
// components/batch-ingest/src/batch.q (extension loaded at root by .ra.extend)
.dbw:use`di.dbwrite;                      / L1, pinned via modules.lock
.mrg:use`di.merge;
.batch.save:{[d;t;data] .dbw.savetable[d;t;data]};   / facade keeps the Tick-X name
.rdb.hooks.eod[`batchMerge]:{[dt] .mrg.mergebypart[dt]};
```

Because extension files are loaded with `system"l"` in the root namespace, `.rdb.hooks.eod`, `upd` and `.u.end` stay root entry points and the namespace write boundary in `consistency.md` does not bite. It bites only when Tick-X turns its own files into modules (pointer doc §2.2 item 2); then every IPC entry point needs `set` or `@[`.;name;:;fn]`.

What has to change for this to work:

- `component.q` gains `.comp.version:"0.3.0";` and `.comp.modules:`di.dbwrite`di.merge;` with a sibling `deps.toml` (`[dependencies] "di.dbwrite" = "0.1.0"`) so `di.torq.depcheck` can read it unchanged. `tests/test_components.py` already parses one-line symbol fields (`manifest()` at line 31); add the two fields to `FIELDS` and a check that `deps.toml` names the same modules.
- `core/VERSION` and `.comp.core:"1.0.0"` (minimum core) so the component-to-core contract is pinned, which ARCHITECTURE §5.1 currently leaves unversioned.
- `core/scripts/lib/launch.sh` `ra_env_compose` exports `QPATH="$RA_HOME/modules:$RA_HOME/components/<c>/modules:${QPATH}"`; `ra_add_component` fails fast when a declared module directory is absent; a new `ra_depcheck` runs one `q -q` with `di.torq.depcheck` over every attached component's manifest before any process starts (TorqX runs it as `di.torq.init` step 1).
- `modules.lock`: kdbx-modules commit hash plus the expected `VERSION` per module, because the repo has no tags, no releases and no CI. Vendor as a git submodule or via `qmamba` (0.0.2 on the index, too early to depend on).

### 3.3 A TorqX process as a Tick-X component

The proving case is `torqx-wdb`: run `di.torq.proc.wdb` and `di.torq.proc.idb` against the Tick-X tickerplant as an alternative to `intraday-writedown`. Feasibility rests on wire compatibility: Tick-X's TP is kdb-tick (`core/src/u.q`, 76 lines), TorQ's subscription protocol (`.u.sub`, `upd`, `.u.end`) descends from the same lineage, and `consistency.md` says the framework modules republish the TorQ root names for exactly this reason.

```bash
# components/torqx-wdb/scripts/hooks.sh
comp_torqx_wdb_env() {
  export QPATH="$RA_HOME/modules:$QPATH"
  ra_add_ext ALL "components/torqx-wdb/src/catalog-ext.q"    # .catalog.addTier[`idb]
  ra_add_ext GW  "components/torqx-wdb/src/gw-ext.q"         # .kxgw.addTier[`idb; "IDB_"; (); IDB_PORT]
}
comp_torqx_wdb_start() {
  QINIT="$RA_HOME/modules/di/torq/bin/torqx_init.q" TORQXAPPCONFIG="$RA_HOME/components/torqx-wdb/appconfig" \
    launch_q WDB q -proctype wdb -procname wdb1 -p "$WDB_PORT"
}
```

The component ships `appconfig/settings/{default,wdb,idb}.toml` and a generated `process.csv` (TorqX resolves identity from it by port), and sets the TorQ `.servers` static connection list to the Tick-X TP and HDB ports so no discovery process is required. The Tick-X GW then queries the IDB as tier `idb` exactly as it queries the intraday-writedown IDB; `.kxgw.i.one` is just `h query`.

Known friction, each a test to write before code (gate 4): TP log format and replay (`di.subscriptions` replays from the log; Tick-X writes the kdb-tick log, which should match); `.u.end` argument shape; TorqX processes expecting `.proc.getattributes` (the POC README logs one error per client connection without it); logging to `/tmp/torqx_<stackid>_<proc>.log` versus `PROCESS_LOG_DIR`; and Community Edition process limits once the stack has 9 or 10 q processes.

The reverse direction (a Tick-X component inside a TorqX app) is a custom proctype `code/processes/<x>.q` exposing `.<x>.init[config;deps]` that maps the injected `timer.addjob` and `handlers` onto `.timer.funcs` and `.hooks.*`. It is possible and lower value; the TorQ estate adoption story in the pointer doc §2.4 is better served by offering dual-mode and query-api as `di.*`-shaped modules than by porting the launcher.

## 4. SDLC for building the reference architecture

Phases, gates (pointer doc §8.1 numbering), artefacts and tests. The last column says who has it today.

| Phase | Gate | Artefacts | Tests and checks | Exists today |
| --- | --- | --- | --- | --- |
| A. Intent | 1 Requirements, 2 Architecture | ADR or decision-log row (`IMPLEMENTATION.md` "Decision log"), ARCHITECTURE §9 entry, composition-matrix row | document-freshness check (status lines, README sections) | Tick-X: decision log, matrix. TorqX: RFC-0001, Trello. TorQ: none visible. |
| B. Contract first | 3 Plan, 4 Test assertions | `component.q` (+ version, modules, core min), `component.env`, `deps.toml`, hook list, e2e `check[]` names written before code | `tests/test_components.py`; `di.torq.depcheck`-style manifest check; reviewed test diff | Tick-X: contract tests (6). TorqX: depcheck, k4unit `test.csv` per module. TorQ: k4unit CSVs. |
| C. Build loop (no gate) | | extension files, module facades, README sections | `bash -n`, `q -q` parse-load, qlint; **kx.test** units on pure functions (`.api.qsqlCheck`, `.catalog.validate`, `.kxgw.dispatch` fan-out, `.batch.cellParsers`); mutation spot checks | Tick-X: static only, no q units. TorqX: 1,327 k4unit checks. TorQ: k4unit. |
| D. Component e2e | | `components/<c>/tests/e2e-test.q` + `run_e2e.py` wrapper, `summary.txt` | disposable stack, free ports, PASS/FAIL lines, exit status; macOS and Linux | Tick-X: yes, 53 to 69 checks per component. TorQ: `run.sh` + `sleep`. TorqX: none in the POC. |
| E. Composition and differential | | matrix rows green; oracle baselines (dual-mode 72/72, 19/19); **differential run vs TorqX module** (`~` exact match where semantics are identical, tolerance where not) | same harness with `-c` lists and `-m`; differential script | Tick-X: two rows run with query-scaling. TorqX: differential vs legacy TorQ (PR #147). TorQ: none. |
| F. Review | 5 PR | self-review summary, risky-change list, AI spec check against the ticket | reviewer checklist (pointer doc §8.3) | TorqX: DIReview. Tick-X and TorQ: none. |
| G. Merge and release | 6, 7 | commit by the engineer; `core/VERSION` bump; `modules.lock` update; CHANGELOG; docs site | CI: unit + contract on push, e2e matrix on MR with licensed runner, pages on default branch | Tick-X: pages job only (`.gitlab-ci.yml`). TorQ, TorqX: no CI. |

Definition of done is the pointer doc §9.2 list plus two lines: "differential test against the TorqX equivalent exists or is explicitly waived in the ADR" and "`modules.lock` unchanged or its change is in the PR description".

## 5. SDLC for building on it (an application team)

This is where Tick-X is weakest today, because the application and the framework share one repository.

| Phase | Gate | Team does | Artefacts | Tests | Exists today |
| --- | --- | --- | --- | --- | --- |
| 1. Scope as selection | 1 | pick a matrix row (`core + intraday-writedown + query-api`), state the non-functional envelope | `REQUIREMENTS.md`, chosen `-c` list | manifest resolution (`ra_resolve_components`) | matrix yes; `REQUIREMENTS.md` template no |
| 2. Scaffold | | create the app repo from a template; install Tick-X at a pinned `core/VERSION` as `RA_HOME` | `app/.env`, `app/config/catalog.q`, `app/schemas/`, `app/analytics/`, `app/enrichments/` | `catalog-gen.q` then `.catalog.validate` fail-loud | **no**: `catalog-gen.q` exists, the scaffold and the installed-dependency layout do not. TorqX has it (`TORQXHOME` + app repo). |
| 3. Data contract | 2, 4 | schemas and catalog; acceptance checks per table | catalog, schema files, test stubs | `.catalog.checkSchemas`, contract tests, qsql security suite | catalog and security suite yes |
| 4. Analytics and enrichments | | FH publishers (`.fh.upsert.*`), RTE enrichments (both conventions, ARCHITECTURE §9.2), GW `.endpoints`, `.api.*` consumers, MCP | q files in the app dir | kx.test units on enrichment functions; app `e2e-test.q` run through `core/tests/run_e2e.py --suite` | harness `--suite` yes; kx.test no |
| 5. Custom component (optional) | 3, 4 | copy `components/_template`, declare manifest, write checks first | `component.q`, `hooks.sh`, extensions | `test_components.py` on the app's `components/` dir | template yes; the contract test is hard-wired to the repo's `components/` (`COMPONENTS = ROOT / 'components'`) |
| 6. Deploy and operate | 7 | compose or Helm overlay per component; `/metrics` scrape; runbook | deploy component (Phase 9), observability rules | smoke in the target environment; `monitor.sh` | not built (Phase 9 pending) |
| 7. Upgrade | 5, 6 | bump `core/VERSION` and `modules.lock`; re-run the matrix row | CHANGELOG diff | the same e2e row, differential against the previous release | no versions yet, so no upgrade path |

Minimum change to make this SDLC real: an `RA_APP` directory (or repo) that `ra_env_compose` sources after `core.env` and before component envs, `SCHEMA_DIR`/`CATALOG_FILE`/`ANALYTIC_DIR` defaulting into it, a `tests/test_components.py --components-dir` option, and a one-command scaffold. That is the TorqX `TORQXHOME` pattern applied to Tick-X; it is also what the TorQ "install side by side, never edit the core" rule (pointer doc §1.1) already does.

## 6. Recommended path

| Step | What | Effort | Risk |
| --- | --- | --- | --- |
| 1. Version the contract | `core/VERSION`; `.comp.version`, `.comp.core`, `.comp.modules` in every manifest; `deps.toml` beside `component.q`; `modules.lock` pinning kdbx-modules by commit; `QPATH` export and `ra_depcheck` in `launch.sh`; `test_components.py` extended. | Small, 2 to 3 days | Low |
| 2. Unit layer and CI | `tests/run-unit.q` over `kx.test` 1.0.1 (exit code, timeout, JUnit); first targets `.api.qsqlCheck`, `.catalog.validate`, `.kxgw.dispatch`, `.batch.cellParsers`; GitLab jobs for unit + contract on push, one component e2e row on MR. | Medium, 1 to 2 weeks | Low for unit; medium for e2e (licensed runner, Community Edition process limits) |
| 3. First module swaps, differential tested | `.timer` over `di.timer`; `.hooks` generalised to all `.z.*` with phases (own implementation or `di.torq.handlers`); `hdbwrite.q` compared with `di.dbwrite` + `di.merge` by exact-match differential on the EOD layout. | Medium, 2 weeks | Medium: `di.timer` has no `VERSION`; write-boundary rules if any Tick-X file becomes a module |
| 4. App-outside-repo | `RA_APP`, scaffold command, contract test over an external components dir, move `config/` and `samples/` into an example app. | Medium, 1 week | Low; mostly path plumbing already centralised in `main.q` and `launch.sh` |
| 5. `torqx-wdb` interop component | `di.torq.proc.wdb` + `idb` against the Tick-X TP as an alternative to `intraday-writedown`; e2e row `core + torqx-wdb` must pass the same `idb` tier checks. Proves "TorQ process as a Tick-X component" and gives TorQ users a migration foothold. | Large, 2 to 3 weeks | High: TP log and `.u.end` compatibility, `.proc.getattributes`, discovery assumptions, licence limits |
| 6. Decide the gateway question with data | Differential run of `query-scaling` against `di.torq.proc.gateway` + `di.serverselect` on the same RDB/HDB pair: latency, failure handling (worker death, GW handle loss, D1/D8 cases), backpressure. Then either keep QR/QP as the readable variant or replace it. | Medium, 1 to 2 weeks | Medium; outcome may retire 650 lines |

Start steps 1 and 2 together; 3 and 4 can run in parallel worktrees; 5 and 6 depend on 1.

## 7. Open decisions for Nick

1. **Gateway ownership.** Is a second async gateway (QR/QP/deferred-sync GW) worth maintaining as a reference, or does Tick-X adopt `di.torq.proc.gateway` and spend the effort on capability routing as attributes? Step 6 produces the evidence.
2. **Pinning policy for kdbx-modules.** Commit-pinned submodule now, with a request to Data Intellect for tags and `VERSION` files on the 13 unversioned modules, or wait for their RFC phase 6 (governance, release tags)?
3. **Unit framework.** `kx.test` with the wrapper (pointer doc §10.1 item 1, which I agree with) versus `di.k4unit` for parity with the modules you would consume. Running both is cheap; mandating one is the decision.
4. **Manifest format.** Keep `component.q` as sed-parsed q data (`launch.sh` `ra_manifest_field`) or move to TOML like TorqX, so one manifest serves `depcheck`, the launcher and the contract tests?
5. **Discovery.** Stay static-port (k8s DNS in production) or adopt `di.torq.proc.discovery` as an optional component? This decides whether `torqx-wdb` needs a discovery shim.
6. **`ai_utilities.q`.** 6,485 vendored lines versus `kx.ai` 1.0.0 and `kx.cuvs` 1.0.0: audit what the vendored `.aiu` adds before Phase 8 builds on it.
7. **Context hygiene.** `CLAUDE.md` is 145 lines, of which the first 90 are diagram style; the `kdb-arch-style` skill already exists. Move the style out and keep `CLAUDE.md` as the short index the pointer doc §5 recommends.
8. **The Modularisation Plan.** Still unread (pointer doc §10.1 item 5). Steps 3, 5 and 6 are cheaper with it; ask before starting them.

## Sources

- Pointer doc: `/Users/nsansone/KDB-X/aiNativeSdlcKbdxSystems.md` §1.1 to §1.3, §2.2 to §2.4, §6.2, §8.1, §9.1 to §9.2, §10.1
- PDF: `/Users/nsansone/KDB-X/kdb-core-dev-coding-agent.pdf` pp. 3 to 6 (`.ai.meta`, "the gap is metadata, not connectivity")
- Tick-X: `ARCHITECTURE.md` §5.1 to §5.4, §9.3, §9.4; `IMPLEMENTATION.md` progress log 2026-10-22 and 2026-10-26; `core/utils/main.q` (load order lines 3 to 24, extensions lines 95 to 130); `core/utils/hooks.q`; `core/utils/timer.q`; `core/utils/catalog.q`; `core/src/gw.q` lines 40 to 130; `core/scripts/lib/launch.sh` lines 1 to 140; `components/intraday-writedown/{component.q,scripts/hooks.sh,src/tp-ext.q,src/gw-ext.q}`; `components/{query-scaling,query-api,batch-ingest,dual-mode}/component.q`; `tests/test_components.py`; `.gitlab-ci.yml`
- kdbx-modules: `https://github.com/DataIntellectTech/kdbx-modules` (tree at `main`, 46 `init.q` modules), `consistency.md`, `di/torq/torq.md`, `di/torq/proc/rdb/{init.q,deps.toml}`, `di/timer/init.q`
- TorqX-POC: `https://github.com/DataIntellectTech/TorqX-POC` README
- Data Intellect blog: `https://dataintellect.com/blog/can-claude-talk-torq/`
- KX: `https://code.kx.com/kdb-x/modules/module-index.html` (Unit Test 1.0.1, Logging 1.0.0, REST Server 1.0.2, AI Libraries 1.0.0, cuVS 1.0.0, GPU 2.9.0, qmamba 0.0.2), `https://code.kx.com/kdb-x/modules/module-framework/quickstart.html` (`use`, `export`, `QPATH`, `.z.m`/`.z.M`, `\l ::`), `https://code.kx.com/kdb-x/modules/unit-test/overview.html`
