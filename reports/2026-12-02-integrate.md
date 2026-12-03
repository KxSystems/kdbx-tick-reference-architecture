# INTEGRATE hand-back: reconciliation and live exercise of the WDB / per-table ownership batch (2026-12-02)

Tree: `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture`, branch `architecture-decomposition-by-component`, on top of HEAD `8621ca8`, uncommitted. `git diff | shasum` of the final tree starts `1815b1921d27` (tracked files only; untracked files are not in that hash). Nothing committed, pushed, merged or rebased. Stacks ran only from a private copy (`/private/tmp/tickx-integ`, removed at the end) on ports 44500-44999. The Linux host was not used.

## Outcome

The three sides agree on every message name, arity, file name and setting; I found no interface mismatch between `wdb.q`, `tp-ext.q`, `rdb-query.q`, `idb.q`, the hooks and the catalog. Two defects were fixed (the `-noPersist` crash in `rdb-query.q` and the `sym-writer.q` fixture), and the deploy files, oracle runner and one README were moved off the old roles. Every scenario in the brief passed live, and the unit layer is green on the final tree: 3082 assertions, 3078 passed, 0 failed, 4 skipped.

Things the delegating session should know before regression:
- **The Helm chart changes are unrendered.** `helm` is not installed here. The compose file was checked with `docker compose --profile intraday config`.
- **`tests/live/utc-midnight-observe.sh` now refuses to run.** It observes the removed time-cutoff design; see deviations.
- **Top-level documents and the generated diagrams still name the old roles.** Listed under follow-ups.
- **Under `-noPersist` every day closes `complete=0 reason=gap`**, even with no outage, because the WDB starts after the TP (first partition seen live: `0000000000_2_54`). This is the WDB agent's open question, confirmed live.

## Files changed (absolute paths under the repo root above)

Fixes
- `components/intraday-writedown/src/rdb-query.q`: line 144 `if[hasLog and W>first y; ...]` became `if[$[hasLog; W>first y; 0b]; ...]`. `and` does not short-circuit and `first y` is not a number without a TP log, so the query RDB died at start under `-noPersist`.
- `tests/unit/fixtures/sym-writer.q`: gives the writer a role and a one-table catalog and writes through `.hdbw.write` / `.hdbw.savePart` (OWN's text). A first write through `.hdbw.append` is refused by design since this batch.
- `tests/unit/sym-init-test.q`: the "nothing else in the root" expectation allows `stage$`.
- `core/src/rdb.q`: comment only, at `.rdb.eodPast` (it said intraday-writedown overrides it; nothing does now).

Leftover references
- `components/deploy/docker/docker-compose.yaml`: service `chained_rdb` became `wdb` (`run-proc.sh WDB`, depends on tp, hdb, idb); header table reworded.
- `components/deploy/docker/entrypoints/run-proc.sh`: comment only (`CHAINED_RDB` to `WDB`).
- `components/deploy/k8s/helm/kdbx-tick/templates/intraday.yaml`: the chained-rdb Service and StatefulSet replaced by `wdb` (runs `wdb.q` on 5017 with the HDB reload list, `ensure-sym.sh` first, mounts HDB, IDB and TP logs); header rewritten.
- `components/deploy/k8s/helm/kdbx-tick/templates/core.yaml`: core RDB `-role query` with `-idbDir/-idbPort/-idbHost` (no `-flushIntvMin`); the GW's rdb tier always points at `rdb` on 5011.
- `components/deploy/k8s/helm/kdbx-tick/templates/_helpers.tpl`: `rolePorts` `wdb: 5017`; `extArgs` gives `rdb` and a new `rdb-replica` role `rdb-query.q`; `extAllEnv` adds doc-ingest's `catalog-ext.q` (OWN's text; without it INGEST is fatal under Helm).
- `components/deploy/k8s/helm/kdbx-tick/templates/query.yaml`: with intraday-writedown enabled a replica RDB gets `-idbDir/-idbPort/-idbHost`, `rdb-query.q` and a read-only IDB mount. Without this a replica would never shed.
- `components/deploy/k8s/helm/kdbx-tick/templates/observability.yaml`, `templates/tls.yaml`, `values.yaml`, `components/deploy/README.md`: `chained-rdb` to `wdb`, wording.
- `tests/oracle/run_oracle.py`, `tests/oracle/README.md`: `--port CHAINED_RDB_PORT` to `--port WDB_PORT`.
- `tests/live/utc-midnight-observe.sh`: header note and an early `exit 2` unless `UTCM_FORCE_LEGACY` is set.
- `components/query-scaling/README.md`: four passages reworded for the WDB (no owner in the split).

Reconciled and found consistent, no edit needed
- **Saver to TP:** `.u.wdb.date`, `.u.wdb.reg[spec]` (eight keys), `.u.wdb.mark[epoch]`, `.u.wdb.flushed[epoch;date;i]`, `.u.wdb.beat[epoch;state;date]`, `.u.wdb.eodAck[epoch;date;ok;info]`.
- **TP to saver and RDBs:** `.wdb.cut[date;i]`, `.wdb.end[date;n]`, `.rdb.cut[date;i]`, `.rdb.shedTo[date;i]`, `.u.endAs[d;0b]`, `.u.eodConfirmed[d]`, and `.u.subInfo`'s six keys against `.rdb.q.info`.
- **IDB:** `.idb.load[d;hi]`, `.idb.setDate[d]`, `.idb.reload[]` as called by `wdb.q` and `rdb-query.q`.
- **Launcher and scripts:** the hook's WDB command line against the arguments `wdb.q` reads; `scale.sh` / `add-hdb-peer.q -fn .wdb.addHdb`; the `component.env` exports against the code defaults (1024 and 30000).
- **Catalog:** the `.catalog.claim` in `catalog-ext.q` against `.comp.owns`.
- **Supervision (D1):** the note is in `hooks.sh`, the `wdb.q` header and the component README; nothing was built.

## Design notes and deviations

- **Helm goes beyond a rename.** The old chart ran the core RDB as the writedown role and a separate chained RDB; a minimal rename would have left a chart that cannot start. The replica RDB wiring under intraday-writedown was missing before this batch and is added.
- **`utc-midnight-observe.sh` is disabled, not ported.** It samples `.rdb.i.cutoff` and `.rdb.readWatermark` and asserts a time-cutoff cadence, none of which exists now. It is a manual live script in no automated suite. A rewrite against `.wdb.status[]` and the int-partition names is a follow-up.
- **One test expectation changed:** `sym-init-test.q` allows `stage$` in the HDB root, the build directory `.hdbw.write` creates. The concurrency assertions are unchanged.
- **Left alone on purpose:**
  - `samples/sample_env`, `tests/run-e2e.sh`, `tests/system-test.q`, `tests/recovery-test.q`: they drive the frozen `tick/` and `tick-x/` levels, where `CHAINED_RDB_PORT` is still real.
  - `components/query-scaling/tests/unit/failover-test.q` and `tests/unit/manifests-test.q`: `CHAINED_RDB` is only a fixture process name there.
  - `core/utils/part.q` and `part-test.q`: the old staging names are the migration's input.
  - committed `e2e-results/` logs and `tests/unit/results/junit.xml`.
- **Port range.** The harnesses pick free ports themselves, so in the private copy only I patched `core/tests/run_e2e.py` and `run_lifecycle_e2e.py` to allocate inside 44500-44999.

## Tests run (macOS, q 5.0)

Unit and Python, final tree, in the checkout:

| Run | Result |
|---|---|
| `q tests/unit/run-unit.q -q` | 46 suites, 3082 assertions: 3078 passed, 0 failed, 4 skipped |
| `python3 -m unittest discover -s tests` | 71 tests, OK, 1 skipped |

`sym-init-test.q` is 14/14 after the fixture fix. Both runs gave the same counts from the private copy.

e2e harnesses, from the private copy:

| Harness | Result |
|---|---|
| `core/tests/run_e2e.py` | 83/83 |
| `components/intraday-writedown/tests/run_e2e.py` | 106/106 |
| `components/query-scaling/tests/run_composition_e2e.py` (intraday-writedown + query-scaling, `-m 1`) | 81/81 |
| `components/query-scaling/tests/run_e2e.py` | 98/98 |
| `components/query-scaling/tests/run_lifecycle_e2e.py` | 35/35 |
| `components/batch-ingest/tests/run_e2e.py` | 72/72 |
| `components/doc-ingest/tests/run_e2e.py` (tokenizer on) | 89/89 |
| `components/dual-mode/tests/run_e2e.py` | 88/88 |

Live scenarios, my own drivers (in the scratchpad, see follow-ups).

**Stack A:** `-c intraday-writedown,query-scaling,batch-ingest,doc-ingest -m 2`, `FLUSH_INTV_MIN=1`, `RDB_EOD_HOLD_MAX_MB=1`, ports 44701-44725. 86 checks, 86 passed (60 + 26).
- **Registry and ownership:** WDB registered; `.u.eodOwner` is `saver`; the core RDB and both replicas are readers; nobody leads; the catalog owner of the persisted tables is `wdb` in the TP, GW, IDB, WDB, every RDB and every HDB; the WDB's reload list holds all three HDBs.
- **Flush cuts:** after each flush every RDB holds 0 persisted rows and the IDB equals the TP log; with a tail, rdb + idb equals the log on all three RDBs.
- **WDB killed mid-day** (`kill -9` on the pid read from my WDB port), `restart.sh WDB`: higher epoch, IDB equals the TP log exactly, staging contiguous from 0.
- **Ownership refusal:** `batch-load.sh -t energy` for the current day exits 3 and leaves no partition; `.rdb.eod` on the query RDB signals; `.part.check` refuses on the RDB and returns `owner` on the WDB.
- **Batch delegate, historical date** (2022.01.01): exit 0, `.owner` has `role=wdb writer=batch delegate=1`, visible on every HDB.
- **End of day, healthy WDB:** closure record `complete=1 by=wdb` with `msgs` equal to the log's count; every HDB equals the day's log; staging removed; holds released; TP shows the day acked.
- **IDB serves only the current day:** after each end of day `.idb.date` is the new day with 0 rows, including with the WDB down.
- **WDB down across an end of day, capped hold:** 120000 rows published to the TP while the WDB was down. Each RDB held 120004 energy rows before the end of day and shed 78077 rows to about 1 MB, with the error log and `rdb_eod_hold_shed_rows_total 78077`. Nothing was written until `restart.sh WDB`; the day then closed `complete=1`, every HDB equalled the day's TP log (the shed rows were not lost), the holds were released and the TP had nothing unacked.
- **A missed past day with its log:** a log for `.z.D-1` was planted with the WDB down. The batch load was refused (exit 3) while the day had a log and no record. The returning WDB closed it `complete=1`, and every HDB equalled the log.
- **Batch delegate on a date closed by the saver's record:** exit 0, `delegate=1`, the WDB's rows kept and the file's added, the record still `complete=1`. The correction survived another WDB kill and restart, and `.wdb.closeDay` refused the complete day.
- **D5, missing log:** staging planted for `.z.D-2` with no log closed `complete=0 reason=missing-log`; staging kept; `.owner` says `complete=0`; `wdb_incomplete_days` 1; a batch repair of that date was allowed.
- The gateway `all` tier counted every energy row once at the end.

**Stack B:** `-c intraday-writedown`, `REALTIME_PERSIST=0`, ports 44901-44908. 17 checks, 17 passed.
- The query RDB starts and replays (the fix); the WDB registers with `noPersist`; no TP log is written.
- A flush moves every row from the RDB to the IDB.
- WDB killed and restarted: the rows that arrived while it was down left the rdb tier at the first cut and are not on disk (22 before, 13 after: D3).
- End of day closes `complete=0 reason=gap`, the HDB holds what was flushed plus the sealed tail, the RDB keeps no hold, and the next day flushes normally.

All my stacks were shut down with `shutdown.sh -e <my env>`; no port in my range is listening from me.

## Unverified

- **Linux:** nothing run there.
- **Helm:** not rendered or linted; no cluster apply. The compose `wdb` service was config-checked, not started; no image was built.
- **Closing-day refusal on a live midnight:** the "log present, no record" rule was exercised with a planted past-day log, not across a real day roll with a slow merge.
- **The delegate rule on a day forced closed today:** a day closed by a forced `.u.endofday[]` on the same calendar date stays refused by the `date >= .z.D` rule (seen live, exit 3). That is the spec's rule 1, and it means such a day cannot be backfilled until the calendar moves.
- **Not exercised live:**
  - the fault points (`WDB_FAULT`) and the kill matrix of spec section 12;
  - two live WDBs and the eviction of a silent saver;
  - hold shedding across more than one held day (one day, trimmed from the head, was);
  - `.part.migrate` on a real pre-1.5 root;
  - a corrupt TP log and `'wdb-ahead` / `.wdb.resetDay`;
  - TLS and a segmented root.
- **doc-ingest in the composed stack:** INGEST started and passed ownership validation there, but no document was ingested in that stack; the doc-ingest harness covers ingestion on its own.
- **The oracle (`--with-mcp`), the combination sweep, and the gpu and mcp harnesses:** not run (the regression agent's). The oracle runner's port variable is fixed but the oracle itself was not run.

## Follow-ups

- **Documents still naming the old roles (delegating session):** `ARCHITECTURE.md`, `IMPLEMENTATION.md`, `OPERATIONS.md`, `CONTRIBUTING.md`, `README.md`, `AGENT.md` rule 8 ("writedown RDB and chained RDB"), and the `tests/unit/README.md` row for `writedown-test.q` (now `wdb-test.q`, `idb-test.q`, `catalog-ext-test.q`, `eod-fill-test.q`, 210 assertions; plus the new suites the builders listed).
- **`core/src/tick.q:76`:** a comment still says "intraday-writedown cutoff and watermark".
- **Diagrams:** `arch/intraday-writedown.drawio` and `arch/composed.drawio` still hold the `iw-crdb` cell; regenerate with `./arch/compose.sh --all 2` on a host with the draw.io CLI.
- **Helm:**
  - render and lint the chart;
  - add the `ensure-sym.sh` line to the other writer containers (SYM's list); I added it only to the WDB;
  - the batch and enrich jobs need `RA_EXT_ALL`, `TPLOG_DIR`, `IDB_DIR` and read-only log and IDB mounts (OWN's text);
  - `templates/networkpolicy.yaml:101` allows port 5017 for `rest-gw`, whose port is 5019; that predates this batch.
- **`-noPersist` gap:** decide whether the first registration of a day counts as a gap; today every `-noPersist` day closes `complete=0`.
- **Hold cap overshoot:** the trimmed hold sat 114 bytes over the 1 MB cap (PROTO's deviation 13, seen live).
- **`tests/live/utc-midnight-observe.sh`:** rewrite against the WDB, or delete.
- **Scratch left in place:** drivers and logs under `/private/tmp/claude-501/-Users-nsansone-Git-reference-architectures-dual-mode-reference-architecture/031d083b-1a6f-401b-b601-f7c28412bf29/scratchpad/integ` (`scen.q`, `scen2.q`, `scen3.q`, `run-scen.sh`, `refresh.sh`, `out/*.log`). The scenario stack directories went with the private copy.