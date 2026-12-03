# PROTO hand-back: protocol and RDB side of the WDB / per-table ownership batch (2026-12-02)

Tree: `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture`, branch `architecture-decomposition-by-component`, on top of HEAD `8621ca8`. Nothing committed, pushed, merged or rebased. The only index change is the `git mv` the spec asked for (`rdb-chained.q` -> `rdb-query.q` is staged as a rename).

## Outcome

Everything in the PROTO brief is built and its own suites are green. The unit layer is 3077 of 3082 passing with one failure in a file I do not own (`tests/unit/sym-init-test.q`, cause and a tested patch below); `python3 -m unittest discover -s tests` is OK (71 tests, 1 skipped). The three e2e harnesses that cover my files passed from private copies: core 83/83, query-scaling 98/98, intraday-writedown 106/106 (that last one runs the WDB agent's real `wdb.q` against my `tp-ext.q` and `rdb-query.q`). The Linux host was unreachable, so Linux is BLOCKED.

## Files changed (absolute paths, one-line why)

Core
- `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture/core/VERSION`: 1.4.0 -> 1.5.0 (done first).
- `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture/core/utils/part.q`: extended per spec 5.3: builds move to `stage$/<op>`, stubs carry `.stub`, plus `.part.setRole/.role`, `.ensureSym`, `.begin/.touch/.end/.write`, `.check`, `.owner`, `.isStub`, `.isOpen`, `.close/.closure/.closed/.complete/.closedDates`, `.migrate`, and the new sweep rule.
- `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture/core/utils/main.q`: loads `part.q` right after `catalog.q`, so every process has it.
- `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture/core/src/u.q`: `.u.eodOwner:`rdb` seam with header text.
- `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture/core/src/rdb.q`: role `rdb`, `.part.ensureSym`, the save on `.part.begin/.end/.close` (`.rdb.i.save`), refusal when the role owns nothing, `.rdb.i.migrate`, the handshake's sixth element stored as `.rdb.tpInfo` before the replay, header text for the `query` role.
- `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture/core/scripts/rotate-logs.sh`: closure-record guard on tplog deletion and `--force`.
- `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture/samples/env/core.env`: `PART_STAGE_MAX_AGE_HOURS` (default 24).

Components
- `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture/components/intraday-writedown/src/tp-ext.q`: rewritten: saver registry, cut relay, confirmation relay, `.u.subInfo`, replaced `.u.end`, metrics; `.u.regShed` and `.u.broadcastWatermark` deleted.
- `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture/components/intraday-writedown/src/rdb-query.q`: `git mv` from `rdb-chained.q`, rewritten: cut and shed by message index, counting replay, desync state, capped end-of-day hold, refusing `.rdb.eod`, pinned priority fatal, tells the IDB the day.
- `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture/components/query-scaling/src/tp-ext.q`: saver mode: `.u.qs.settle` returns at once, `.u.end` delegates, three metrics gated.

Tests
- `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture/tests/unit/part-test.q`: extended for everything new in `part.q` (56 -> 164 assertions).
- `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture/tests/unit/part-race-test.q`: `stage$`, and the race now runs against build-aside commits.
- `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture/tests/unit/fixtures/part-race-worker.q`: gives the worker a role and a catalog; first writes go through `.hdbw.savePart`.
- `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture/tests/unit/rdb-eod-test.q`: the real `.rdb.eod`, ownership, migrate, handshake (46 -> 71).
- `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture/tests/unit/rdb-partition-fill-test.q`: header text only (37, unchanged).
- `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture/tests/unit/wdb-tp-test.q`: new, 80 assertions for `tp-ext.q`.
- `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture/tests/unit/wdb-rdb-query-test.q`: new, 72 assertions for `rdb-query.q`.
- `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture/components/query-scaling/tests/unit/failover-test.q`: saver mode in both load orders (108 -> 127); every earlier assertion unchanged.
- `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture/tests/test_launcher.py`: process set `IDB WDB`, the rotation guard (26 -> 35 tests).

Not touched: `core/scripts/lib/launch.sh` (the spec says no further change; its `M` is the phase-1 SYM work), `samples/sample_env` (it is the env of the frozen `tick/` and `tick-x/` scripts, so its `CHAINED_RDB_PORT` stays), `wdb.q`, `idb.q`, `hooks.sh`, `component.env`, `component.q`.

## Design notes and deviations

Deviations from the brief or the spec
1. **`.u.wdb.flushed` is both a state variable and a function in spec 6.2.** The function keeps the name, because the WDB sends `(`.u.wdb.flushed; epoch; date; i)`. The state `(date; index)` is `.u.wdb.flushedTo`.
2. **`RDB_EOD_HOLD_MAX_MB` is not in `core.env` or the launcher.** The brief asked for a core default; spec 13 exports it from the component's `component.env` and 7.4 says the cap must not live in the core. The code default 1024 is in `rdb-query.q`, and the WDB agent's `component.env` exports it. The only core setting added is `PART_STAGE_MAX_AGE_HOURS`.
3. **`.part.end` and `.part.write` take `opts`, not `meta`.** `meta` is a q keyword and cannot be a parameter name. The keys are as specified (`complete`, `force`).
4. **Additions beyond the spec list:**
   - `.part.abort[staged]`, for a writer whose own build fails;
   - `.rdb.q.capBytes[]`, a seam for the unit suite;
   - `.part.i.owner` / `.part.i.owned`, which use `.catalog.owner` / `.catalog.owned` and fall back to the two built-in rules when a catalog without them is loaded.
5. **The working tree built under `.stub$`, not `.stub` as the spec states.** It now builds under `stage$`. The variable `.part.wip` keeps its name with the new value.
6. **`.part.end` creates no empty date directory.** With nothing staged and no stub to add, the rename is skipped.
7. **A commit over an existing directory retries (up to 5 times).** Another process's fill can land a stub between the two renames; that stub is moved aside in turn instead of failing the owner's commit.
8. **The on-disk refusal names `<date>/<table>`, not the full path.** q cuts a signal at about 254 characters; with a deep root the reason was lost, which is what failed OWN's `hdbwrite-test.q` here. That suite is now 100/100.
9. **The RDB handshake is split into `.rdb.i.handshake` (sent to the TP) and `.rdb.i.onHandshake` (applied here)** so both are unit-testable. Behaviour is unchanged; a five-element result leaves `.rdb.tpInfo` as `()`.
10. **`.rdb.eod` details the spec leaves open:**
    - a role owning nothing signals `ownership: ...`, so the core reports a failed save and keeps the rows;
    - when the role owns some persisted tables, the others are cleared from memory;
    - a closure record that cannot be written is an error log, not a failed save (the rows are on disk);
    - a date already closed complete keeps its record on a re-run.
11. **`.rdb.i.hdpf` stays for a segmented root** and now removes a `.stub` marker left under rows it wrote in place.
12. **`tp_wdb_flush_age_seconds` is 0 only while the saver reports merging or recovering.** Spec 6.2 says 0 whenever the state is not idle, but 7.3 names this metric as the alert for a WDB that is down, so it keeps growing when no saver is registered.
13. **The single-day trim can exceed the cap by a few hundred bytes.** It keeps `floor (cap%size)*count` rows per table as specified; the fixed serialisation overhead of each table is not proportional.
14. **`rdb-query.q` guards:**
    - `.rdb.shedTo` never moves the shed point backwards;
    - the end-of-day hook resets the cut table only for the current day (not for an older date run by hand);
    - loading the file twice does not wrap the wrappers.
15. **`.u.wdb.reg` extras:**
    - an evicted saver's subscriptions are removed (q does not run `.z.pc` for a handle the process closes itself);
    - the same handle may re-register;
    - `flushedAt` is set at registration.
16. **The `-noPersist` counter is installed only when the TP runs without a log.** The tick.q variant is told from whether the timer entry's text contains `pub`; a unit assertion pins that against tick.q's two timer lines.
17. **`.part.ensureSym` failing in `rdb.q` is an error log, not fatal.** The launcher's `ra_ensure_sym` is the primary path.

Test expectations changed, with the reason
- `part-test.q`: a stub directory now lists `.stub`; two paths changed from `.stub$` to `stage$`.
- `part-race-test.q` and its worker: OWN's `hdbwrite.q` now refuses a first write through `.hdbw.append` and checks ownership, so both sides write through `.hdbw.savePart`, and the worker states a role and a two-table catalog. The row-integrity assertions are unchanged and pass in all eight trials. One assertion changed meaning: "the stub creator reached dates first" is now measured as "the owner's table was absent when the stub creator started the date", because the stub now arrives inside the date rename and is no longer reported by the fill.
- `rdb-eod-test.q`: the role labels `chained` / `writedown` in two priority tests became `query` / `custom`; same assertions.

## Tests run

Unit, `q tests/unit/run-unit.q -q` (46 suites): 3082 assertions, 3077 passed, 1 failed, 4 skipped.

| Suite | Assertions | Result |
|---|---|---|
| `tests/unit/part-test.q` | 164 | pass |
| `tests/unit/part-race-test.q` | 61 | pass |
| `tests/unit/rdb-eod-test.q` | 71 | pass |
| `tests/unit/rdb-partition-fill-test.q` | 37 | pass |
| `tests/unit/wdb-tp-test.q` | 80 | pass |
| `tests/unit/wdb-rdb-query-test.q` | 72 | pass |
| `components/query-scaling/tests/unit/failover-test.q` | 127 | pass |
| `components/intraday-writedown/tests/unit/wdb-test.q` (WDB agent's, runs on my `part.q`) | 150 | pass |
| `components/batch-ingest/tests/unit/hdbwrite-test.q` (OWN's) | 100 | pass after deviation 8 |
| `tests/unit/sym-init-test.q` (not mine) | 14 | 1 FAIL, below |

Python, `python3 -m unittest discover -s tests`: 71 tests, OK, 1 skipped. An earlier run had one failure in `test_components` (the intraday-writedown README lacked `## Trade-offs`, the WDB agent's file); it was gone by the final run.

e2e, each from a private `tar` copy under `/private/tmp/claude-501/` on harness-allocated free ports, copies removed afterwards, no process left behind:
- `python3 core/tests/run_e2e.py`: 83/83. The forced end of day went through the new build-aside save and the HDB reloaded with `stage$` and `closed$` present.
- `python3 components/query-scaling/tests/run_e2e.py`: 98/98.
- `python3 components/intraday-writedown/tests/run_e2e.py`: 106/106 (flushes, WDB kill and restart, IDB and RDB restart, forced end of day, WDB down across an end of day).

The harness picks free ports itself; it has no option for a fixed range, so the 43500-43999 range was not used.

The one failure
- `tests/unit/sym-init-test.q`, "N concurrent first writers": all 8 writers get `ERR ownership: a process with no writer role (.part.setRole) may not write t ...`. The fixture `tests/unit/fixtures/sym-writer.q` loads `hdbwrite.q` with no catalog and no role, and its `-save 0` branch uses `.hdbw.append` for a first write, which OWN's `hdbwrite.q` now refuses. Neither file is in my list, so I did not edit them. This patch gives `OK` for both `-save 0` and `-save 1` when run by hand on a scratch copy; I did not run the suite itself with it:
  - after the `system"l ",home,"/components/batch-ingest/utils/hdbwrite.q";` line add
    `.catalog.partitioned:enlist `t; .catalog.persisted:{[] `symbol$()}; .catalog.owner:{[t] $[t=`t; `batch; `]};` and `.part.setRole`batch;`
  - replace `[.hdbw.append[root;d;`t;t]; .hdbw.finalise[root;d;`t;cols t]]` with `.hdbw.write[root;d;`t;t;cols t;`overwrite]`.

## Unverified

- **Linux: BLOCKED.** `ssh nsansone@10.216.208.153` timed out (VPN). The `$`-suffix rule, `\r`, `ln` and the `/proc` branch of the sweep's liveness check are unrun there. `part-test.q` asserts the `$` rule and will fail loudly if it differs.
- The e2e runs used snapshots taken while other agents were still editing; a different agent owns the regression on the final tree.
- Not run:
  - the intraday-writedown + query-scaling composition e2e;
  - the oracle;
  - the kill matrix;
  - any live `-noPersist` stack (the counter, including tick.q variant A, is unit-tested only);
  - a live upgrade of a real pre-1.5 root (`.part.migrate` is unit-tested only);
  - a segmented root at end of day;
  - TLS.
- The sweep treats a build as dead when its pid is not alive on this host; a reused pid keeps it until the age limit.

## Follow-ups and text for other owners

- **Fixture patch** for `tests/unit/fixtures/sym-writer.q` (above): needs an owner.
- **A legacy in-place writer that writes over a stub leaves the `.stub` marker on a directory that holds rows.** OWN's `.hdbw.live` then reads it as "not live", and a later append-mode `savePart` would not copy those rows. This affects only writers that bypass `.part.end` (the RDB on a segmented root is handled, deviation 11). Suggest `.hdbw.finaliseDir` remove the marker, or `.part.isStub` also require no `.owner`.
- **`components/query-scaling/README.md:194-196, 315-319`** still describe `rdb-chained.q` and the CHAINED_RDB. The file has no owner in the split.
- **The core hold warning** says "held in memory until the leader confirms the save"; under a saver it is the WDB that confirms. I left the text because other suites match on it.
- **`tests/unit/README.md`**: add rows for `wdb-tp-test.q` (80) and `wdb-rdb-query-test.q` (72), and update the counts in the table above.
- **For `OPERATIONS.md`:**
  - `rotate-logs.sh` keeps a tplog older than the cutoff unless `$HDB_DIR/closed$/<date>` has the line `complete=1`, lists what it kept on stderr, and `--force` restores deletion by date;
  - under a saver `tp_leader_present` means "a saver is registered", `tp_eod_pending` and `tp_eod_unconfirmed` are 0, `rdb_leader` is 0 on every RDB, and the `tp_wdb_*` and `rdb_eod_hold_*` / `rdb_cut_*` metrics carry the state;
  - operator calls on the TP are `.u.wdb.evict[]` and `.u.wdb.resolve[date]`;
  - `PART_STAGE_MAX_AGE_HOURS` (24);
  - the first 1.5 start writes closure records for existing dates and `closed$/.migrated`.
- **For the WDB agent:** the TP state name is `.u.wdb.flushedTo` (deviation 1); nothing in `wdb.q` reads it today.
- Open from the spec, not built: on-disk merge, launcher ownership preflight, recovery of a missed day by a core RDB.