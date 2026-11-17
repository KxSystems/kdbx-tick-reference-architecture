# Checkpoint — query-scaling / MCP bug fixes (B3, B4, B8, B13, energyRaw) and the `.kxgw.queryThen` redesign (2026-11-04)

Work stopped mid-way on request so it can resume with nothing lost. Branch
`architecture-decomposition-by-component`, nothing committed. Bug numbers refer to
`reports/2026-11-04-deployment-combos.md`; the earlier routing fix is
`reports/2026-11-04-gw-routing-fix.md`. `core/VERSION` is **1.2.0** (was 1.1.0 after the
routing fix): the continuation API and the entry-point registry below are additive hooks.

The tree loads: `core/src/gw.q`, `components/query-scaling/src/gw-ext.q` (the `prev` keyword
`'assign` at the old line 156 that blocked the launcher agent's `--scaled` runs is fixed —
the variable is now `inner`), `components/query-scaling/src/tp-ext.q`, `core/src/rdb.q`
(`.rdb.connectTP` re-evaluated from source, the other four changed definitions loaded by the
unit suite), `components/query-api/src/api.q` and `gw-ext.q`, `components/dual-mode/src/gw-ext.q`
(one registration line). `bash -n components/mcp/scripts/mcp.sh` passes (unchanged anyway).
No q process, MCP server or listener of mine is left (`pgrep -fl -- '-procName'` shows only
another session's `tick/` stack on 5320–5324, untouched).

## 1. Status per item

| Item | Status | Root cause | Design chosen and why |
| --- | --- | --- | --- |
| **B8 + `.kxgw.queryThen` redesign** (GW) | **code done, unit-tested; e2e not yet run; docs not written** | query-scaling's `-30!(::)` defers the *whole* reply of the sync message being served, so any message that computes on a `.kxgw.query` result (`1+.kxgw.query[...]`, a two-query lambda, a handler nesting a query) hands the client the worker's raw result and drops its own value. The routing fix's `.gw.i.inLocal` sync fallback covered registered handlers only, and blocks the GW. | (a) **Direct-call rule**: the GW's `.z.pg` (installed by gw-ext.q) decides per message whether it may be suspended: only a direct call of a registered **entry point** (`.kxgw.entryPoints`, core 1.2.0 `.kxgw.addEntryPoint`; core registers `.kxgw.query .kxgw.queryThen .restgw.query`, query-api adds `.api.query .api.qsql .api.meta .api.compareWindows`, dual-mode adds `.api.searchVec .api.searchTokens .api.listIndexes`) — as a symbol-headed list, the pykx string-headed list, the function value, or a string that parses to such a call. Everything else runs the core's synchronous strategy over the GW's own tier connections (correct value, GW blocked, **warning logged naming `.kxgw.queryThen`**). This also replaces the old `'domain` from console/timer: those now run synchronously. (b) **Continuation API** `.kxgw.queryThen[target;query;cb]` (per Nick's decision): the non-blocking way to compose on a tier result; details in §2. Chosen over "probe-then-decide" (double evaluation of every composing message) and over hooks.sh/registry-free heuristics because it is deterministic, cheap (one `parse` per string message) and explainable in one sentence. |
| **B3** (RDB restart under query-scaling → two leaders, stale HDBs, failed save) | **code done, unit-tested (34/36); e2e phase 7 NOT extended; README trade-off text NOT updated** | `restart.sh RDB` relaunches `-role leader`, the core `.u.regRDB` records whatever is asked, and the promoted follower's `-hdbPort` list holds only its own HDB. Two leaders race `.Q.dpft` on the same root (`./sym. OS reports: No such file`), the loser keeps the day in memory silently; the promoted RDB_0 reloads only HDB_0. | **The TP registry is authoritative; leadership moves only on leader loss.** tp-ext.q wraps `.u.regRDB`: an RDB asking for leader while an alive leader exists is registered as a follower (a follower is never promoted at registration — an intraday-writedown RDB connecting late must not find a replica holding its role; with no alive leader the next `-role leader` takes it). rdb.q's handshake now returns the flag the TP recorded and sets `MAIN_FLAG` from it (synchronous, no window). Every RDB announces its HDB reload list to the TP (`.rdb.i.announceHdbs` → `.u.rdbHdbs[pn;hosts;ports]`, guarded so a core TP ignores it) after connect and after `.rdb.addHdb`; `.rdb.addHdb` is accepted on followers too. On failover the TP hands the promoted RDB the **union of every announced list** via `.rdb.addHdb`, so it reloads every HDB serving the root. `.u.end` traps `.rdb.eod`: a failed save logs an ERROR with the row count and tables still in memory, sets `.rdb.eodFailed` (metric `rdb_eod_failed`), keeps the rows (only copy) and still runs the EOD hooks. Alternative rejected: giving every RDB_i the full `-hdbPort` list in hooks.sh — correct and simpler, but hooks.sh belongs to the launcher agent (recommend it as a belt-and-braces follow-up). |
| **energyRaw in `.api.tables` but `.api.meta` errors** | **done (code + e2e assertions); unit suite green** | `.api.tables` was every catalog placement key, including the staging table (empty placement, no tier serves it), while `.api.meta` queried the hdb tier for it. | `.api.tables:(key .catalog.placement) except .catalog.staging[]` — staging tables are not exposed anywhere in the API (`.api.schema`, `.api.meta`, `.api.query` all say "Unknown table"), matching the catalog's definition of staging. The MCP `kdbx://schemas` resource ("QUERYABLE TABLES") therefore no longer advertises a table that cannot be queried. |
| **B4** (shutdown of stack A kills stack B's MCP) | **not started** (design settled) | `mcp.sh stop` always runs `pgrep -f "$SERVER_DIR/.venv/bin/mcp-server"` after the pid-file kill — it matches every stack's server from this checkout; `status` has the same fallback. `restart.sh MCP` does not wait for `/health`. | Remove the global pattern kill. Scope `stop`/`status` to this stack: the pid file (already per `PROCESS_LOG_DIR`) first, else the pid **listening on this stack's `MCP_PORT`** (`lsof -nP -iTCP:$MCP_PORT -sTCP:LISTEN -t`, `ss -ltnp` on Linux) verified by `ps -o args=` to be our server binary; stdio transport has no port, so pid file only. `comp_mcp_restart` calls `comp_mcp_verify` (the existing `/health` wait) after `mcp.sh restart`. |
| **B13** (`kdbx_run_sql_query` always fails) | **not started** (design settled) | The GW has no SQL interface (`.s.e`); the tool sends `{r:.s.e x;...}` to the GW. `server.py` already probes `2<count .s` and logs "tool will be unavailable" but `tools/__init__.py` gates only `REQUIRES_SEARCH`. KDB-X does ship SQL (`.s.init[]` loads `$QHOME/s.k_` / `~/.kx/mod/kx/sql.k_`; verified `.s.e "select count(*) from t"` works on this q 5.0), but loading it on the GW is pointless (the GW holds no data) and loading it on every RDB/HDB/worker is outside the MCP component's "nothing in q changes" stance. | **Hide the tool unless the connected process reports SQL**: `REQUIRES_SQL = True` in `kdbx_run_sql_query.py`, `set_sql_available/is_sql_available` in `server.py`, generic `REQUIRES_*` gating in `tools/__init__.py`. Also gate `kdbx_sim_search.py` (`REQUIRES_AI_LIBS`: it runs `.ai.flat.search` on the connected process, which the GW never has). README: drop `kdbx_sim_search` from the tool list, document that `kdbx_run_sql_query` appears only when the gateway process has `.s.e`, and keep the "never sees a failing tool" promise true. |

## 2. `.kxgw.queryThen` — design state

**API (core/src/gw.q, 1.2.0, all additive)**

- `.kxgw.queryThen[target;query;cb]` — `cb:{[result] ...}`; cb's return value is the client's
  reply; cb may return another `.kxgw.queryThen` (chain of N steps). An unknown target reaches
  cb as the same `` `error`msg `` dictionary `.kxgw.query` returns. Validation then
  `.kxgw.dispatchThen[target;query;cb]`.
- `.kxgw.dispatchThen` — the replaceable strategy; core default `cb .kxgw.dispatch[target;query]`
  (synchronous; chains evaluate naturally to the last cb's value).
- `.kxgw.deferred` = `enlist[`.kxgw.deferred]!enlist 1b`, `.kxgw.isDeferred[r]` = `r~.kxgw.deferred`
  — the marker a deferring strategy returns in place of the reply. A handler returns it as its
  tail value; it is compared with `~`, so no worker result can be mistaken for it short of a
  worker returning exactly that dictionary.
- `.kxgw.entryPoints` / `.kxgw.addEntryPoint[name]` — see §1 (B8).

**query-scaling strategy (components/query-scaling/src/gw-ext.q)**

- `REQUESTS` gained a `cont` column (`::` for a plain query, the continuation lambda for
  queryThen); `clientHandle` is `0Ni` for a request with no client to answer.
- Per-message state set by `.z.pg`: `.gw.i.inSync`, `.gw.i.canDefer` (direct-call rule),
  `.gw.i.suspended` (one `-30!` per message); plus `.gw.i.inLocal` (handler running),
  `.gw.i.inCont` / `.gw.i.client` (continuation running, for which client), `.gw.i.lastReq`.
- `.kxgw.dispatch`: local target → run handler; else if `.gw.i.syncReason[]` is non-empty
  (in a continuation, nested in a handler, no sync message, already suspended, not a direct
  call) → warn + `.gw.i.syncDispatch`; else track row (`cont::`), send to QR, `-30!(::)`.
- `.kxgw.dispatchThen`: local target → run handler; if it returned the marker, **compose** cb
  onto the row it created (`.gw.i.compose[.gw.i.lastReq;cb]`, follows a chain) else `cb r`.
  Inside a continuation → new row for `.gw.i.client` with cb, send, return marker (chain, no
  `-30!`). Not a direct-call message / console / already suspended → warn + `cb syncDispatch`.
  Otherwise row with cb, send, `-30!(::)`, return marker.
- `.kxgw.callback[reqID;result]`: row looked up (`null req`ts` = unknown), **deleted first**;
  no cont → resume client with result (as before). With cont: run under protected eval with
  `.gw.i.inCont` set; signal → `-30!(h;1b;signalText)` (same text the sync strategy raises, so
  core and scaled clients see the same error); marker → chained, nothing resumed; else resume
  with cb's value. A late or duplicate callback hits "unknown reqID" and resumes nothing.
- Timeout sweep, `.kxgw.cancel`, QR loss and client disconnect delete rows (continuation goes
  with the row) and resume with the existing error texts; `.gw.i.resume` skips a null handle.
  Each chain step is a new row, so `REQ_TIMEOUT` applies per step (document).
- Fixed in passing: the QR-loss path's functional delete used a bare `` `inflight `` in the
  parse tree (a column reference) — `enlist `inflight` now; it had been failing silently inside
  the protected `.hooks.pc` chain whenever the QR dropped with requests in flight.

**What works (unit-proven, 100/100 in routing-test.q):** direct-call rule for every message
shape; B8 lambdas keep their values with a warning; nested plain query in a handler → sync +
warning; queryThen single step, worker error dict to cb, direct client queryThen, unknown
target, QR down; two-step chain (one resume, rows cleaned); cb signal → isError, once; duplicate
callback ignored; second dispatch after a suspension runs sync (both inside a handler and in a
client entry point); queryThen onto a deferring local target, onto a chaining one, onto an
immediate one; console/composing-lambda queryThen → sync; timeout/cancel/QR-loss/client-gone
cleanup. Core side (gw-dispatch-test.q 46/46): registry, marker, sync queryThen/chain/error,
replaceable `dispatchThen`.

**What is not yet proven:** nothing has run against a live stack. The fixture + suite are
rewritten for it (see §4) but `run_routing_e2e.py` has not been executed; the three `--scaled`
suites have not been rerun since the GW changes.

## 3. Files changed (one line each)

- `core/VERSION` — 1.1.0 → 1.2.0.
- `core/src/gw.q` — header hook list; `.kxgw.entryPoints`/`.kxgw.addEntryPoint`; `.kxgw.deferred`/`.kxgw.isDeferred`; `.kxgw.dispatchThen`; `.kxgw.queryThen`; core entry points registered after `.restgw.query`.
- `components/query-scaling/src/gw-ext.q` — `REQUESTS.cont`; dispatch section rewritten: `.gw.i.directCall`, `.z.pg`, `.gw.i.syncReason`, `.gw.i.track`, `.gw.i.compose`, `.kxgw.dispatchThen`, continuation-aware `.kxgw.callback`, null-safe `.gw.i.resume`, cancel null check, QR-loss delete fix.
- `components/query-scaling/src/tp-ext.q` — rewritten: `.u.RDB_HDBS`/`.u.rdbHdbs`/`.u.i.allHdbPeers`, `.u.regRDB` wrapper (one leader, stale-row supersede), `.u.i.promote` (flag + union of HDB peers), seams `.u.i.rdbCall`/`.u.i.caller`, `.u.failoverRDB` using them.
- `core/src/rdb.q` (my parts only; the other agent's `.rdb.fillPartitions`/fast-reconnect edits are also in the file) — header roles text; `.rdb.addHdb` accepted on followers + announce; `.rdb.i.announceHdbs`; `.rdb.eodFailed`; `.u.end` protected with loud failure; `.rdb.connectTP` handshake returns and adopts the TP's leader flag, then announces; `rdb_eod_failed` metric.
- `components/query-api/src/api.q` — `.api.tables` excludes `.catalog.staging[]`; header comment.
- `components/query-api/src/gw-ext.q` — registers the four `.api.*` entry points.
- `components/dual-mode/src/gw-ext.q` — one line: registers `.api.searchVec .api.searchTokens .api.listIndexes` as entry points (outside my ownership list; needed so dual-mode search calls stay deferred under the direct-call rule — flagging it).
- `core/tests/fixtures/gw-local-target.q` — fixtureCount/fixtureAll on queryThen; new fixtureChain, fixtureCbBoom, fixtureSlow, fixtureOuter, fixtureNested (kept sync fallback).
- `core/tests/fixtures/gw-local-target-test.q` — rewritten: same-reply assertions under both strategies, B8 lambda cases, safety-net case, scaled-only "GW not blocked while a slow handler waits" (background `slow-client.q -target fixtureSlow`).
- `components/query-scaling/tests/unit/routing-test.q` — rewritten for `.z.pg`, direct-call rule, queryThen (100 assertions).
- `components/query-scaling/tests/unit/failover-test.q` — new (36 assertions, 34 pass).
- `tests/unit/gw-dispatch-test.q` — appended entry-point and sync queryThen features (46 total).
- `components/query-api/tests/unit/api-stub.q` — added `.catalog.staging` (one line) so `.api.init` loads under the stub.
- `components/query-api/tests/e2e-test.q` — `.api.tables` expectation without energyRaw; schema registry check; `.api.meta` on the staging table is an "Unknown table" error.
- `reports/2026-11-04-checkpoint-qs-mcp.md` — this file.

Not changed (planned): `components/mcp/*`, `components/query-scaling/tests/e2e-test.q`,
`components/query-scaling/tests/run_routing_e2e.py` (docstring only), all docs.

## 4. Test state

| Suite | Result | Notes |
| --- | --- | --- |
| `q tests/unit/run-unit.q -suite routing -q` | **100/100** | rewritten |
| `q tests/unit/run-unit.q -suite gw-dispatch -q` | **46/46** | 32 existing + 14 added |
| `q tests/unit/run-unit.q -suite query-build -q` | 137/139 | the 2 skips pre-exist (another agent's suite); confirms `.api.init` still loads with the staging change |
| `q tests/unit/run-unit.q -suite failover -q` | **34/36** | two assertions open, below |
| full `q tests/unit/run-unit.q -q` | not run after my changes (other agents' suites in flight) | |

Failing failover assertions and causes:

1. "... and logged the peer list" — test artefact: the peer-list line is `.log.info`, which the
   suite stubs to a no-op (`.log.info:{[m]}`); capture it into `LOGS` like warn/error.
2. "closing the promoted leader promotes the next alive RDB (the returned core RDB) — expected
   ,`RDB, got ,`" — the expectation is wrong (first alive candidate is RDB_1 on 42i, not the
   returned RDB on 43i), **and** the promoted row's procName came back as the empty symbol,
   which suggests `.u.RDB_CONNECTIONS[newH;`leader]:1b` created a new row rather than amending
   42i. Reproduce with the suite's `setup[]` sequence (`close 40i; connect[43i;`RDB;1b]; close
   41i`) and inspect `.u.RDB_CONNECTIONS` — check the type of `newH` from `exec handle ...`
   after the superseding `update` in the wrapper (an int/long mismatch would upsert a fresh key).
   Earlier in the same run the single-failover case passes, so this is specific to the second
   failover.

Earlier failures the coordinator saw in routing-test.q are all fixed: the chain case (test
helper answered the first request instead of the last), QR-loss `nyi` (the bare `` `inflight ``
parse-tree bug above, a real bug), callback-for-plain-request `type` (same helper).

## 5. Regression — run and not run

Run: the four unit suites above. Load checks of every changed q file (see top).

**Not run** (do these first when resuming; none of my code has met a live stack):
`python3 -m unittest discover -s tests`; `python3 core/tests/run_e2e.py` (55);
`python3 components/query-scaling/tests/run_e2e.py` (69 — Phase 7 still expects the OLD
two-leader behaviour at line 161: "restarted leader re-registers (note: promoted follower
keeps MAIN_FLAG)" — its predicate only checks `RDB` is present, so it should still pass, but
Phase 2 "leader RDB knows every worker HDB" and Phase 5 `scale.sh up` → `.rdb.addHdb` on the
core RDB are now also valid on a follower); `python3 components/query-scaling/tests/run_routing_e2e.py`
(was 41/42, now more assertions); `python3 components/query-api/tests/run_e2e.py` and
`--scaled` (59); `python3 components/dual-mode/tests/run_e2e.py --scaled` (76);
`python3 components/doc-ingest/tests/run_e2e.py --scaled` (71); `python3 components/mcp/tests/run_e2e.py`
(51). The launcher agent's new `tests/test_launcher.py` (24) and
`components/query-scaling/tests/run_lifecycle_e2e.py` (35) do not touch my files.

## 6. Open decisions and assumptions

- Worker **error dictionaries are passed to the continuation** (parity with the synchronous
  strategy and with gw.q's "errors are dictionaries, never thrown"), rather than short-circuiting
  to `isError=1b`. Only a *signal inside the continuation* resumes with `isError=1b`, carrying
  the raw signal text so core and scaled clients see the same error. Confirm with Nick.
- `.kxgw.queryThen` from a context with no client (console, timer, async `.z.ps`) runs
  synchronously and returns cb's value (chosen over fire-and-forget).
- Each chain step is its own `REQUESTS` row, so `REQ_TIMEOUT` is per step.
- A client lambda that composes on `.kxgw.query` cannot be made non-blocking (its code is
  the client's); it is correct and warned. Direct `(`.kxgw.queryThen; t; q; cb)` from a client
  is an entry point (the cb runs on the GW — same trust as `.kxgw.query`).
- The MCP tools `kdbx_query` and `kdbx_search` send `{.api.query -9!x}` lambdas (to dodge a
  pykx `nyi` on tag-dict params); under the direct-call rule they now run **synchronously**
  (correct, GW blocked). Plan: pass the GW-built params back as the pykx K object and call
  `.api.query` / `.api.searchVec` directly (kdbx_search_tokens and kdbx_meta already do), so
  LLM traffic stays on the workers.
- `scale.sh register_hdb` still targets only the core `RDB`; with the leader possibly being
  RDB_0, the TP union covers it only if the core RDB is alive to announce. Recommend (launcher
  agent) giving every RDB_i the full `RDB_HDB_PORTS` list in hooks.sh as well.
- Leader selection on failover is "first alive candidate"; a preference for a `-role leader`
  process (the core RDB, which has the full `-hdbPort` list) would be a one-line `xasc`.

## 7. Next steps, in order

1. Fix the two failover assertions (§4), then `q tests/unit/run-unit.q -suite failover -q`.
2. `python3 components/query-scaling/tests/run_routing_e2e.py` — first live run of the GW
   changes (core 41+ and scaled 42+ expected; the scaled run includes the GW-not-blocked check).
3. Rerun the three `--scaled` suites the `prev` bug blocked:
   `python3 components/query-api/tests/run_e2e.py --scaled` (59),
   `python3 components/dual-mode/tests/run_e2e.py --scaled` (76),
   `python3 components/doc-ingest/tests/run_e2e.py --scaled` (71); then
   `python3 components/query-api/tests/run_e2e.py` (59) for the energyRaw assertions.
4. `python3 components/query-scaling/tests/run_e2e.py` (69) and `python3 core/tests/run_e2e.py`
   (55) for the rdb.q/tp-ext.q changes. Then extend Phase 7 of
   `components/query-scaling/tests/e2e-test.q`: after `restart.sh RDB`, assert exactly one
   alive leader (`RDB_0`) and `RDB` a follower; restart the FH timer briefly, `.u.endofday[]`,
   assert the core HDB, HDB_0 and HDB_1 all hold the new closing count, `rdb` count is 0 on
   every RDB, repeated `.t.cnt`hdb` calls agree (no alternation), and no RDB log has
   "END OF DAY SAVE FAILED" / `.rdb.eodFailed` is null on all three.
5. B4: edit `components/mcp/scripts/mcp.sh` (`stop`/`status` as in §1) and
   `components/mcp/scripts/hooks.sh` (`comp_mcp_restart` → `comp_mcp_verify`). E2E in
   `components/mcp/tests/e2e-test.q`: copy the harness env to a second file with a free
   `MCP_PORT` and its own `PROCESS_LOG_DIR`, `mcp.sh start -e B`, both `/health` up,
   `mcp.sh stop -e B`, A's `/health` still up and `mcp.sh status -e A` running; and
   `restart.sh MCP` returns with `/health` up.
6. B13: `REQUIRES_SQL`/`REQUIRES_AI_LIBS` gating (§1); e2e asserts `kdbx_run_sql_query` and
   `kdbx_sim_search` absent from `test_client.py list`; `python3 components/mcp/tests/run_e2e.py`
   (51 + new). Fix the MCP tools' lambda dispatch (§6) and rerun.
7. Docs (§8), `./scripts/gen-docs-symlinks.sh && mkdocs build --strict`, `git diff --check`.
8. `python3 -m unittest discover -s tests`, `q tests/unit/run-unit.q -q`, write
   `reports/2026-11-04-fix-qs-mcp.md` (bug → root cause → change → evidence) and note
   core/VERSION 1.2.0.

## 8. Documentation changes — made and recommended

Made: none yet (code comments only).

Recommended / to write:

- **CONTRIBUTING.md §3 "Re-entrancy" paragraph** → replace with: "**Composing on a tier result.**
  A GW-local handler that needs a tier result uses `.kxgw.queryThen[target;query;{[r] ...}]`
  (core 1.2.0): the continuation runs in the GW when the result arrives and its return value is
  the reply; it may return another `.kxgw.queryThen` (a chain). With the core alone it runs at
  once; under query-scaling the client is suspended, the worker runs the query and the GW keeps
  serving. A plain nested `.kxgw.query` still works as a safety net but runs synchronously over
  the GW's own connections, **blocks the GW**, bypasses the workers and logs a warning — do not
  rely on it. **Which messages are deferred:** query-scaling suspends a client's sync message
  only when it is a direct call of an entry point (`.kxgw.entryPoints`: `.kxgw.query`,
  `.kxgw.queryThen`, `.restgw.query`, and what components register with `.kxgw.addEntryPoint` —
  functions whose return value *is* the `.kxgw.query`/`.kxgw.queryThen` result). Any other
  message, such as a client lambda that computes on a `.kxgw.query` result, is evaluated
  synchronously so it keeps its own value; such clients should call a GW-local target built on
  `.kxgw.queryThen` or an `.api.*` function instead. Console and timer calls run synchronously."
  Also §1.1 GW hook row and §7 (1.2.0 adds `.kxgw.queryThen`, `.kxgw.addEntryPoint`).
- **components/query-scaling/README.md**: "Component targets" paragraph → the text above;
  "query-api: rides the router unchanged" → "query-api: its entry points are registered with
  `.kxgw.addEntryPoint`, so direct calls ride the router; a client lambda composing on them runs
  synchronously (see Component targets)"; Trade-offs → remove the two-leader bullet, add "a
  returning `-role leader` RDB rejoins as a follower; leadership moves only on leader loss; the
  promoted follower is handed every announced HDB; a failed EOD save is an ERROR log +
  `rdb_eod_failed`, rows kept"; Leader failover paragraph → registration rule + HDB union;
  `REQ_TIMEOUT` is per chain step; Testing → failover unit suite and the new routing assertions.
- **core/README.md** GW row and **ARCHITECTURE.md §5.2** GW row: add `.kxgw.queryThen`,
  `.kxgw.dispatchThen`, `.kxgw.deferred`/`isDeferred`, `.kxgw.addEntryPoint`; RDB row: `.rdb.addHdb`
  on any RDB, `.rdb.eodFailed`; TP row: `.u.rdbHdbs` consumed by tp-ext.q.
- **components/_template/README.md** gw-ext example: replace the "may call .kxgw.query itself
  ... keep handlers light" comment with a `queryThen` example
  (`.kxgw.addTarget[`myCount; {[p] .kxgw.queryThen[`rdb; "count t"; {[n] `n`at!(n;.z.p)}]}]`)
  and `.kxgw.addEntryPoint[`.my.api]` for an API function that ends in `.kxgw.query`.
- **components/query-api/README.md**: `.api.tables` lists queryable tables (staging excluded);
  entry points registered.
- **components/mcp/README.md**: remove `kdbx_sim_search`; `kdbx_run_sql_query` only when the
  connected process has the SQL interface (never on the GW); `mcp.sh stop/status` are scoped to
  the stack's pid file and `MCP_PORT`; `restart.sh MCP` waits for `/health`.
- **OPERATIONS.md** (docs agent): line ~197 "a stack never kills the other's processes" holds
  again once B4 lands (say the MCP server is scoped by pid file + port); restarts section: under
  query-scaling `restart.sh RDB` makes the returning RDB a follower, the promoted RDB_i keeps
  end of day and reloads every HDB; a failed save is `rdb_eod_failed=1` and an "END OF DAY SAVE
  FAILED" error with the recovery command (`.u.end[date]` on that RDB after fixing the root);
  `.kxgw.query` from a GW console works again (synchronously).
