# E2E verification of the 2026-11-04 batch (core 1.2.0): 2026-11-05

Branch `architecture-decomposition-by-component`, nothing committed. Scope: the first end-to-end
runs on the 2026-11-04 changes (`.kxgw.queryThen`, `.kxgw.addEntryPoint`, the direct-call rule,
TP-registry-authoritative leadership (B3), `.rdb.fillPartitions` (B1), the index rebuild policy
(B2), `TP_RECONNECT_MS` (B6), the energyRaw/staging change). Harnesses ran one at a time on macOS,
with run logs under `E2E_OUT` in the session scratchpad. The routing wrapper always writes to
`components/query-scaling/tests/e2e-results/routing-*`, which is gitignored. The MCP harness and
all unit suites were out of scope. The one unit suite I ran read-only is noted below.

## Results

| # | Command | Result | Baseline | Status | Notes |
|---|---|---|---|---|---|
| 1 | `python3 core/tests/run_e2e.py` | 69/69 | 69 | pass | first run |
| 2 | `python3 components/query-scaling/tests/run_e2e.py` | **79/79** | 69 (+10 new B3 checks) | pass after fix | run 1: 23/34, real product bug F1; run 2: 76/79, wrong assertion T1 |
| 3 | `python3 components/query-scaling/tests/run_routing_e2e.py` | core **55/55**, scaled **62/62** | 41 / 42 (suite rewritten 11-04) | pass after fix | run 1: 53/55 and 60/62, two wrong assertions (T2, T3); "GW not blocked" check passes |
| 4 | `python3 components/query-api/tests/run_e2e.py` | 60/60 | 59 (+1 staging-table check) | pass | first run |
| 5 | `python3 components/query-api/tests/run_e2e.py --scaled` | 60/60 | 59 | pass | first run since the `prev` fix; no "Synchronous .kxgw.query" warning in the GW log, so every `.api.*` call was deferred |
| 6 | `python3 components/intraday-writedown/tests/run_e2e.py` | 60/60 | 60 | pass | first run |
| 7 | `python3 components/batch-ingest/tests/run_e2e.py` | 57/57 | 57 | pass | first run |
| 8 | `python3 components/dual-mode/tests/run_e2e.py` | **84/84** | 73 (+11 Phase 7) | pass after fix | run 1: 81/84, wrong assertion T4 (debugged in 2 scratch runs); real model (`.venv`) |
| 9 | `python3 components/dual-mode/tests/run_e2e.py --strict` | 84/84 | 73 (+11) | pass | |
| 10 | `python3 components/dual-mode/tests/run_e2e.py --scaled` | 87/87 | 76 (+11) | pass | Phase 7 restarts HDB_0 (writer): it reloaded the persisted index (29 rows, "skipped HNSW rebuild"), not degraded, BM25 kept, QP_0 logged "Reconnected to DB peer hdb"; the 90 s wait was not needed (whole run 68.6 s) |
| 11 | `python3 components/doc-ingest/tests/run_e2e.py` | 69/69 | 69 | pass | |
| 12 | `python3 components/doc-ingest/tests/run_e2e.py --scaled` | 71/71 | 71 | pass | first run since the `prev` fix |
| 13 | `python3 -m unittest discover -s tests` | 35 OK | 35 | pass | |
| (ro) | `q tests/unit/run-unit.q -suite failover -q` | 40/40 | | pass | read-only check after F1 renamed the seams. The suite already stubs `.u.qs.*` (updated concurrently by the unit-test owner); I did not edit it |

I saw no load-sensitive flakes. Every failure reproduced deterministically and has a root cause
below. Every suite that F1's file feeds (query-scaling, routing scaled, and the query-api,
dual-mode and doc-ingest `--scaled` runs) ran **after** the fix. Every suite whose test file I
edited was rerun after the edit.

## Failures, root causes and fixes

### F1 (real product bug, high): every RDB died at startup under query-scaling

- **Symptom.** Run 1 of the query-scaling suite: `startup.sh` showed `[DEAD] RDB`, `RDB_0` and
  `RDB_1`, then "No available QP workers" everywhere. The RDB logs show
  `'caller` at `core/src/rdb.q:223` (`.rdb.connectTP`, the registration handshake).
- **Root cause.** The rewritten `components/query-scaling/src/tp-ext.q` defined its helpers
  under `.u.i.*` (`.u.i.caller`, `.u.i.rdbCall`, `.u.i.regRDBCore`, `.u.i.promote`,
  `.u.i.allHdbPeers`). But `.u.i` is the tickerplant's log message counter. `tick.q` runs
  extensions through `.ra.extend[]` before `.u.tick` boots, and the boot then sets
  `i::j::-11!(-2;L)`, which replaces the dictionary with a long. The `.u.regRDB` wrapper's first
  line, `.u.i.caller[]`, therefore signalled `'caller` for every RDB. The result: a query-scaling
  stack could not start at all. The unit suite missed it because its stubbed TP never runs the
  `.u.tick` boot. (A standalone repro confirmed that defining `.u.i.x` while `.u.i` is a long
  also signals.)
- **Fix.** I renamed the five helpers to `.u.qs.*` and added a header note on why they are not
  under `.u.i`. Nothing else uses those names. The public names (`.u.regRDB`, `.u.rdbHdbs`,
  `.u.RDB_HDBS`, `.u.failoverRDB`) are unchanged.
- **File.** `components/query-scaling/src/tp-ext.q`
- **Evidence.** query-scaling 79/79, routing scaled 62/62, query-api `--scaled` 60/60,
  dual-mode `--scaled` 87/87, doc-ingest `--scaled` 71/71, failover unit 40/40.

### B3 Phase 7 extension (requested; written and green)

`components/query-scaling/tests/e2e-test.q` Phase 7 gained 10 checks after `restart.sh RDB`:

- the restarted RDB rejoins as a follower, leaving exactly one alive leader;
- the promoted follower is still the only leader;
- `MAIN_FLAG` on all three RDBs matches the registry;
- with the FH timer restarted briefly, every RDB holds the same new rows;
- after `.u.endofday[]`, the core HDB, HDB_0 and HDB_1 all hold `hdbBefore + closing`;
- the rdb count is 0 on every RDB;
- six repeated `hdb`-tier counts agree;
- `.rdb.eodFailed` is null on every RDB;
- no `RDB*.log` contains "END OF DAY SAVE FAILED".

I also relabelled the old "restarted leader re-registers (note: promoted follower keeps
MAIN_FLAG; see README)" check, because that note described the pre-B3 behaviour. Its predicate is
unchanged. The header now lists the new coverage.

**T1, a corrected assumption, not a weaker one.** checkpoint-qs-mcp §7 step 4 said the leader
after the restart is `RDB_0`. In run 2 it was `RDB_1`. `tp-ext.q` promotes "the first alive
follower" in handle order, and RDB_0 and RDB_1 start together, so whichever connects to the TP
first wins. The check now asserts that the follower promoted at the kill (`promoted`, which must
be RDB_0 or RDB_1) is still the only leader. Whether promotion should be deterministic is a
design question (see Unresolved).

### T2 (wrong assertion): routing, core alone, "no in-flight request is left behind"

`core/tests/fixtures/gw-local-target-test.q` called `.kxgw.inflight[]`. That function exists only
in query-scaling's `gw-ext.q`. The core dispatch is synchronous and has no request tracking, so
the call signalled and the check failed. I changed the `inflight` helper to return 0 when the GW
is not scaled. The check still applies in full under query-scaling. File:
`core/tests/fixtures/gw-local-target-test.q`.

### T3 (wrong assertion): routing, scaled, "the per-message flags are clear"

The check evaluated `any (.gw.i.inLocal; .gw.i.inSync; .gw.i.suspended; .gw.i.inCont)` as a
**sync message**, and `.z.pg` sets `.gw.i.inSync` to 1b for the message being served, so the
check could never pass. It now reads `(inLocal; inSync; canDefer; suspended; inCont)` and expects
`01000b`. That is stricter than before: it adds `canDefer`, and only the message's own `inSync`
may be set. Same file as T2.

### T4 (wrong assertion): dual-mode Phase 7 "search still finds the probe chunk after EOD" and "… after the restart"

Phase 5 loads date D2 from the first three pages of the **same PDF**. The probe chunk therefore
has a D2 copy with identical text (so an identical vector) and a date-dependent vectorID. Two
scratch debug runs showed the D2 copy ranked first in the unfiltered search **before** EOD too:
pre-EOD and post-EOD top-5 lists were identical, with `v_743b…` (D2) ahead of the probe
`v_f9c6…` (D1). So EOD and the restart lost nothing: the index survived both. Both checks now
search with `where date=D1`, which names the probe exactly. In that search the probe is first
after EOD and after the restart, in all three modes. File:
`components/dual-mode/tests/e2e-test.q`.

## Files changed by this verification

- `components/query-scaling/src/tp-ext.q`: F1, product fix.
- `components/query-scaling/tests/e2e-test.q`: B3 Phase 7 extension (+10 checks), header,
  relabelled check.
- `core/tests/fixtures/gw-local-target-test.q`: T2 and T3.
- `components/dual-mode/tests/e2e-test.q`: T4.
- `reports/2026-11-05-e2e-verification.md`: this file.

No other file was touched. No q processes of mine are left: `pgrep -fl -- '-procName'` and
`pgrep -fl slow-client` both returned nothing at the end.

## Unresolved

1. **Leader choice on failover is non-deterministic (design question).** "First alive
   candidate" follows the order in which the RDBs connected to the TP. RDB_0 and RDB_1 race at
   startup. Possible fixes:
   - a stable order, such as `xasc procName` over the candidates;
   - preferring a `-role leader` RDB when one is alive, although B3 deliberately keeps a
     restarted leader as a follower.

   Correctness does not depend on the choice: either way the TP hands the promoted RDB the union
   of every announced HDB list, and the new checks prove one save with every HDB reloaded. The
   only effect is on operators, who cannot predict which replica owns EOD. This is for Nick to
   decide. The Phase 7 check works for either replica.
2. **Unit-suite gap behind F1.** `failover-test.q` stubs the TP without running the `.u.tick`
   boot, so a namespace collision with TP state cannot show up there. A unit check that loads
   `tp-ext.q` and then runs the boot's `.u.i` assignment would catch a recurrence. The unit
   suites belong to another agent, so I am recommending this, not doing it.
3. Not run here: the MCP harness, which was excluded (B4/B13 are in progress); the Linux and gpu
   reruns; and the oracle. RESUME step 7 still needs them.

## Documentation changes needed (for the docs agent; I made none)

- `components/query-scaling/README.md`:
  - **Known limits, lines ~145-148.** These lines say a restarted leader "registers it as leader
    again while the promoted follower keeps `MAIN_FLAG`; both save the same partition", which B3
    made false. Replace them with: the TP registry is authoritative; a restarted `-role leader`
    RDB rejoins as a follower; leadership moves only when the leader is lost; the promoted RDB
    gets the union of announced HDB lists. Add Unresolved item 1, which replica is promoted, as
    the remaining limit.
  - **Mechanics "Leader failover", line ~124.** Mention the registration-time demotion and the
    HDB-list union.
  - **Testing.** Phase 7 now covers restart-as-follower and the second EOD.
- `CONTRIBUTING.md` (TP extension guidance): warn component authors not to define anything under
  the tickerplant's state names (`.u.i`, `.u.j`, `.u.L`, `.u.l`, `.u.d`, `.u.t`, `.u.w`), because
  `.u.tick` reassigns them after extensions load. Use a component-owned sub-namespace instead
  (`tp-ext.q` uses `.u.qs`).
- `reports/2026-11-04-fix-eod-index.md`: its §Test evidence TBDs can now be filled with the
  counts from this report: dual-mode 84/84/87, doc-ingest 69/71, query-scaling 79, core 69,
  batch 57, intraday 60.
- core/README or CONTRIBUTING "suite counts", wherever baselines are quoted: core 69,
  query-scaling 79, routing 55/62, query-api 60/60, dual-mode 84/84/87.
