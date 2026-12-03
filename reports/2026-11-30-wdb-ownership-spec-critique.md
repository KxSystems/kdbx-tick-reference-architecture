# Critique of the WDB role and per-table ownership spec (2026-11-30)

Reviewer: completeness critic, read-only. Branch `architecture-decomposition-by-component`, HEAD `8621ca8`, core 1.4.0.
No repo file was changed except this report. Nothing was committed.

Basis. `reports/2026-11-30-wdb-ownership-spec.md` is not in `reports/` (the spec's own hand-back says it was not
saved), so I read the spec text handed to me and checked every file:line it cites. Scratch work (q probes) is under
`/private/tmp/claude-501/-Users-nsansone-Git-reference-architectures-dual-mode-reference-architecture/031d083b-1a6f-401b-b601-f7c28412bf29/scratchpad/crit/`.
No stack was started, no port was listened on, no process was killed.

Verdict: the protocol core (index cuts, atomic registration, `\r` commits) is sound as far as the prototypes go, but
the spec is **not ready to brief agents**. Three items would lose or corrupt data on the first real run
(F1, F2, F5), two contradict the code (F3, F4), and the work breakdown leaves several files that must change with
no owner (section 4).

Severity: S1 = data loss or wrong data, S2 = broken composition or contradiction, S3 = gap to close before build.

---

## 1. Findings against the spec

### F1 (S1). "Unclosed day" is detected by `.owner` on every owned table, but empty tables never get one

Spec section 6 rows 3 and 4: staging is deleted only when "every owned table of the date has `.owner`"; an unclosed
date is "a TP log dated before the TP's date whose owned tables lack `.owner`"; `rotate-logs.sh` refuses to delete a
log whose date is not closed.

The code never writes a table that has no rows. `core/src/rdb.q:135-143` (`.rdb.i.eodTables`) skips empty tables when a
partition exists, and the merge only writes `if[count raw;...]` (`rdb-writedown.q:237,245,321,338`). The gaps are
then filled by `.rdb.fillPartitions` (`rdb.q:159-178`) with empty stubs. In the spec the stubs carry `.stub`, not
`.owner`. So:
- a table with no rows for the day never gets `.owner`, the day never counts as closed, the staging directory is never
  deleted, the IDB serves it forever, and `rotate-logs.sh` can never remove that day's log;
- a day with no traffic at all (weekend, holiday; the TP still opens a log whenever it runs, `tick.q:47`) is "unclosed"
  on every WDB start, replays an empty log and commits nothing.

Needed: one per-date closure record written last (for example `stage/<date>/.closed` or a date marker in the HDB), which
all of the above key on. `.owner` stays a per-table ownership marker only.

### F2 (S1). First start after the upgrade replays up to seven days of already-saved logs over the HDB

`rotate-logs.sh` keeps TP logs 7 days by default (`rotate-logs.sh:8`, `TP_KEEP_DAYS=7`). Existing HDB partitions have no
`.owner` marker (the spec admits this in section 13). By the F1 rule, every retained log older than today is
"unclosed". The new WDB would replay each one, build `_end` partitions and commit them. The spec's legacy rule says a
legacy directory with rows "counts as the catalog owner's", so the WDB's commit is allowed to replace it.

Effect: `-mode overwrite` batch loads and corrections made to those dates (the oracle loads `energy` for two past dates
by batch, `tests/oracle/README.md:118-126`) are silently overwritten by the log's version of the day.

Needed: a migration step that marks existing dates closed (or an explicit "first start: close everything older than the
newest staged date without replay" rule), and a unit test for it. The spec lists "legacy rule has no test" as unverified
but does not see that the recovery rule itself triggers on it.

### F3 (S2). Option D2(b) "keep the existing hold" cannot run under `.u.eodOwner=`saver`

Spec sections 2 and 5: with `.u.eodOwner=`saver` the query-scaling `.u.end` delegates to `.u.qs.endCore`, which is the
core `.u.end`; the core sends a plain `(.u.end; d)` to every subscriber (`core/src/u.q:107`). A query RDB receiving the
plain `.u.end` runs `.rdb.i.endOfDay[x;0b]` (`rdb.q:348`). `fenced` is `0b`, so the branch at `rdb.q:353`
(`fenced and not NO_PERSIST; [.rdb.eodHold x; 1b]`) is not taken and the RDB runs `.rdb.eodClear`. The hold exists only
for `.u.endAs` from a fencing TP, which the spec turns off.

So the "capped hold plus tail donor" has no way to start. The spec has to say how a query RDB holds on a plain
`.u.end` (a new entry point in `rdb-query.q`, or the component's TP sending `.u.endAs`), and how `.u.eodConfirmed`
(`rdb.q:273`) reaches the holders (the spec's relay of `(.u.eodConfirmed; date)` does). Until then option (a), no
hold, is the only thing the design supports. The recommendation in D2 rests on the wrong premise.

### F4 (S1, existing defect that the new layout inherits). int-partitions are merged in lexicographic order

`rdb-writedown.q:241` and `:313` (`asc key .rdb.tmp`) and `idb.q:43` sort the directory names as symbols. Verified:

```
q) asc `$("0";"1";"2";"9";"10";"11";"100")
`s#`0`1`10`100`11`2`9
```

With `FLUSH_INTV_MIN=5` (`samples/sample_env:35`) there are 288 partitions a day, so after the 11th flush the merge
concatenates 10 before 2. `sym xasc` is stable, so within one sym the HDB rows end up out of time order from about
an hour into the day, and the IDB serves them in that order too. I read the path but did not run a 12-flush merge end to
end: unverified as an observed HDB defect, confirmed as the sort order the code uses.

The spec's new name `<seq>_<lo>_<hi>` has the same problem unless `seq` is zero-padded or parsed to a number, and the
"ranges contiguous" check (section 6 row 5) depends on parsing `lo`/`hi` anyway. State the rule (fixed-width
`seq`, or numeric sort on parsed `lo`), and add a test with more than 10 and more than 100 partitions.

### F5 (S1). The delegate rule for the batch loader is wrong for the closing day, and `enrich-load.q` writes into a table another role owns

D4: the batch loader may write a table it does not own "for a closed date, meaning `DATE < .z.D`". The closing day is
`< .z.D` from midnight, but the WDB is still merging it (that is the whole merge window, and it is unbounded when the WDB
is down, spec row 6). A batch `-mode overwrite` of `energy` for that date does `rm -rf` of the partition
(`batch.q:457-470`) while the WDB renames its merged table in. The test must be "the date is closed in the WDB sense"
(F1's closure record, which the batch process can read from disk), not a clock comparison. The same applies to the TP
being a day ahead of the calendar after a forced `.u.endofday[]` (`tick.q:88`, `endofday`): `.z.D` is the wrong clock.

Second owner problem: `components/dual-mode/src/enrich-load.q:96` rewrites a column file in place:
`(` sv cPath,`vectorID) set newVID`, where `cPath` is `<HDB>/<date>/content`. In the spec `content` is claimed by
`ingest`, and enrich-load runs as `batch`. The table in section 7 lists enrich-load only as the writer of `vectors`
(`:59-60`). A single-column rewrite is not a directory commit, so `.part.commit`, `.owner` and the rename scheme do not
apply to it, and the file's own comment at `:81-85` already says it is unsafe beside INGEST. The spec needs either a
delegate rule that covers this write, or an explicit statement that enrich-load keeps its current behaviour and its
current "no concurrent writers" caveat.

### F6 (S1). The scaled stack's HDB reload list has no home in the WDB design

Today the EOD saver reloads every HDB serving the root: `RDB_HDB_PORTS` is the leader RDB's `-hdbPort` list
(`query-scaling/scripts/hooks.sh:40`, `core/scripts/lib/launch.sh:294`); at runtime `scale.sh:62-64` registers a new
`HDB_i` with the leader by `add-hdb-peer.q -leaderPort "$RDB_PORT"`, which calls `.rdb.addHdb` (`rdb.q:198`); the TP also
hands the union of announced lists to a promoted leader (`tp-ext.q:126-136`, `.u.rdbHdbs`).

In the spec `RDB_PORT` is a query RDB that never saves, and the WDB is not an RDB (no `.rdb.addHdb`, no `.u.rdbHdbs`
announcement, no promotion). Nothing says how the WDB learns the HDB ports at start or after `scale.sh up`. Result: after
the first scale-up every new `HDB_i` misses the end-of-day reload and serves a stale date list until restarted. The spec's
`start` hook for the WDB also has to pass `RDB_HDB_PORTS` (`hooks.sh` `core_args`/`start_one` give it nothing today).
Needed: a WDB entry point equivalent to `.rdb.addHdb`, `scale.sh` and `utils/add-hdb-peer.q` pointed at it (both files
are unowned, section 4), and a test in the composition suite.

### F7 (S1). No check that the watermark is at or below the TP's log count

`tick.q:47-49` shows the TP's recovery path: on a corrupt log it prints "Truncate to length N and restart". After the
operator truncates, `.u.i` can be lower than the `hi` already staged by the WDB and already counted by the query RDBs.
Also `pub` runs before the log write in the default variant (`tick.q:110` pub, then `if[l;l enlist...;i+:1]`), so a TP
killed in between has delivered a message the log does not hold. In both cases new messages reuse indices below `W`; the
counting replay "inserts only from message W on" (spec section 3) skips real rows, the cut ranges go backwards, and the
shed relay drops the wrong rows from the query RDBs.

Needed: `.u.wdb.reg` and the query RDB handshake compare `W` with the TP's index and fail loudly (error, metric, no flush)
when `W > .u.i`, with a documented operator action. Not covered by the failure matrix.

### F8 (S2). The saver handshake loses the acknowledgement on a WDB crash after the merge

Row 4 and section 4: the TP keeps no durable end-of-day state, the WDB finds unclosed days from disk, and the relay is
stateless. If the WDB merges date D, writes the closure record and dies before `.u.wdb.eodAck`, the restarted WDB sees
nothing unclosed and sends no ack. The TP's `.u.wdb.unacked` keeps D (alert fires forever until a TP restart) and the
query RDBs keep their hold for D (option b) until the cap drops it, which is the memory the spec is trying to bound. The
old code solved this with `.rdb.i.pendingAck` and `.rdb.i.resendAck` (`rdb.q:316-321`). `.u.wdb.reg` should send the dates
the WDB has closed (or the TP should accept a `closedThrough` date) and the TP should relay the confirmation for them.

### F9 (S2). A long merge makes the WDB look dead, and the HDB `.stage` directory is shared

- q is single threaded: during the end-of-day merge the WDB sends no marks and no heartbeat. `WDB_SAVER_TIMEOUT_MS`
  default 30000 (section 4) is far below a real merge. A supervisor or operator starting a second WDB inside that window
  evicts the first (spec: "A silent saver is evicted"), and both then merge the same date. The `.saver` epoch check only
  runs "before every commit", not atomically with the rename, and both write to `<HDB_DIR>/.stage/` with a name the spec
  does not make unique per instance. Say: heartbeat between tables, a merge-aware timeout, a per-instance staging name.
- `<HDB_DIR>/.stage/` is used by every writer (stubs, INGEST, batch, RDB). Section 6 says the WDB discards `wip/` "at
  start"; if the same applies to `.stage/` it deletes another process's build. A crash of a non-WDB writer leaves debris
  that nobody removes. Specify who cleans what, and by what age or owner file.
- `tp_wdb_flush_age_seconds` will alarm during every merge. Gate it on "merging".

### F10 (S2). End-of-day ordering of reload, staging removal, IDB signal and ack is unspecified, and D6 opens a visibility gap

`rdb-writedown.q:213-226` removes staging, reloads the HDBs, then signals the IDB (fire and forget,
`.rdb.sigIDB`, called at `:117,199,225,328`); the query RDBs hold or clear at `.u.end`, long before. The spec replaces this
flow and does not give the order. Consequences:
- the IDB reload is asynchronous (`neg[h]".idb.reload[]"`), and `.idb.reload` re-reads every int-partition
  (`idb.q:44-50`), so after `flushed` a query can see rows in neither tier (RDB already shed, IDB not yet reloaded) or in
  both (shed late). The spec's "shed after commit" gives no ordering against the IDB. Make the IDB reload a sync call, or
  have the IDB confirm, before the WDB reports `flushed`.
- at EOD the closed day exists only in `stage/<date>` until the HDB has reloaded. With D6 "IDB serves the current day
  only" the closed day is invisible to every tier from midnight to the end of the merge (and for good when a day is
  closed `complete:0b` and merged late). Today the IDB serves it undated beside the new day, which is wrong but visible.
  `all` fans out by tier, not by date (`api.q:467-476`: only the HDB leg has `date`), so the closing-day window is the
  one place a date predicate cannot help. D6 needs this stated as the price, or the alternative (closed days served with a
  `date` column) costed.
- a reload by another writer during the merge: INGEST refreshes every HDB after each write
  (`doc-ingest/scripts/hooks.sh:15-17`). The spec makes each table directory appear atomically, but the date
  directory gains its tables one at a time, and the HDB takes its table list from the last partition
  (`rdb.q:147-153`). A refresh in the middle exposes a last date with only some tables. Unverified for `incr` mode; the
  fix is to build the whole date under `.stage` and rename the date directory (or write the date's tables in the order
  the table list will tolerate) and to run `.part.fill` before the rename, not after.

### F11 (S2). Cut and shed need a date, a message-count check, and a statement for TP variant A

- The query RDB records per-table counts at `.rdb.cut` and drops that many from the head on `.rdb.shedTo`. After a
  `.u.end` those tables hold the next day. A `shedTo` that arrives after the end-of-day clear (the WDB's `flushed` for
  the last cut of the day can) must be dropped by date; the spec's "unknown cut sheds nothing" covers it only if the cut
  table is cleared at `.u.end`. State that, and test it.
- Index consumption versus delivery: `pub` sends nothing for an empty batch (`u.q:88`, `if[count x:sel[x]w 1;...]`) while
  the log still advances `i` (`tick.q:110`). So a subscriber cannot count messages from the live stream and compare with
  `.u.i`; only replay counts agree. Fine for the data path, but the WDB then has no desync check at all. Add one on rows
  (per table, rows written versus rows the cut expects) or on the replay count.
- The default TP runs variant B (immediate publish). Started with `-t` it runs variant A (`tick.q:95-103`): `upd` bumps
  `j`, the timer publishes then sets `i::j`. A cut taken from `.u.i` is still consistent (it is only set after the
  publish), but the `-noPersist` own counter must be advanced at the publish point, not in `upd`. The spec's "keeps its own
  counter" does not say where.
- `.u.rep` replays the whole log through `upd` and cannot skip (`rdb.q:385`): "A restart no longer loads the whole day"
  holds for memory, not for CPU or disk read. Say so, or give the query RDB a counted skip.

### F12 (S2). Query-scaling interaction: the election is switched off and the operator surface still says it is on

With `.u.eodOwner=`saver`, `.u.qs.settle` returns at once, so `.u.qs.leader[]` is always null. Then:
- `tp_leader_present` is 0 for the life of the stack (`tp-ext.q:264`), and `OPERATIONS.md:209` and `:368` document 0 as an
  error ("No eligible RDB"); `rdb_leader` is 0 on every RDB (`rdb.q:510`). Alerts built on the runbook will fire permanently.
  The metrics must be gated on `.u.eodOwner`.
- `.u.eodOwner` is defined in core (A), set by the component (B) and read by query-scaling (C1). If query-scaling loads
  on a core that has no `.u.eodOwner` yet it must read it with a default, or the launcher must refuse the pair; the
  launcher checks only the major version (`launch.sh:169`).
- Replicas under query-scaling register as followers (`rdb.q:42-48`: priority 100, not null). With the election off that is
  harmless, but with `-role follower` and `rdb-query.q` loaded the spec says the priority becomes fatal only when "pinned";
  the default must still be null, as `rdb-chained.q:25-31` does.

### F13 (S3). Ownership of the core RDB's own save, and the `.Q.dpft` path

Section 1 says "every table directory is built aside and renamed in". The core RDB's save is `.Q.dpft[dir;pt;fld;t]`
(`rdb.q:186`), which writes in place and cannot be renamed. Section 7 says A makes the RDB save "limited to owned tables
and writing `.owner`", which is not the same guarantee. Either the RDB without writedown also builds under `.stage`
(then `.Q.dpft` is replaced by `.part.commit` of a built table, with its `p#` and sorted `sym`), or the spec states that
this configuration keeps in-place writes and the old `.Q.chk` race window. Decide, then size A's work (it is not a
small seam).

### F14 (S3). The "rename fails on a non-empty directory" argument leaves one window

The prototype shows `\r` onto an empty directory succeeds. Every in-place writer creates its directory empty and then
fills it: INGEST (`hdbwrite.q:30` `upsert` onto a new splay path) and the batch loader (`batch.q`). A stub rename that lands
in that window replaces the writer's directory; its remaining column writes go by path into the stub. This is a reasoned
risk, not observed. Either those two writers also move to build-aside (the spec defers INGEST), or the stub creator must
treat "directory exists" (empty or not) as "someone is writing" and back off.

### F15 (S3). Other points

- Start order and the TP's date. Recovery needs "the TP's date" to decide what is unclosed (section 6 row 4). The WDB starts
  after the core (`hooks.sh` `start`), but nothing says what it does when the TP is down at start, or when the TP is a
  day ahead of the calendar. Use the log directory plus the closure record only, or require the TP before recovery.
- Legacy rule cost. `.rdb.fillPartitions` today costs one `key` per partition (`rdb.q:159-178`). The legacy rule ("zero rows
  counts as a stub") needs a column read per table directory without a marker, on every fill, forever (legacy
  directories are never marked). Mark them during migration (F2).
- `.u.regShed` and `.u.broadcastWatermark` aliases for one release (spec section 3): the aliases would send a time
  watermark where the new `.rdb.shedTo` takes `(date; i)`. Make them no-ops with a warning, not aliases.
- Stale `.saver` on a volume that loses a WDB host: say how an operator clears it, and what `WDB_SAVER_TIMEOUT_MS` does to a
  half-open TCP handle after a host power loss.
- Under `-noPersist` the donor idea is the only way to avoid shedding rows the WDB never received after an outage. A cheaper
  rule is available now: after a WDB outage, the first `flushed` reports the lowest index it actually held, and the TP
  relays the shed only from there. The query tier then keeps the gap rows until end of day instead of dropping them from
  both disk and memory. This answers D3 without the donor.

---

## 2. Writers of the HDB path (the question asked)

Searched `core/`, `components/`, `tests/`, `samples/` for `.Q.dpft`, `.Q.dpfts`, `.Q.hdpf`, `.Q.en`, `.Q.chk`, `set`, `upsert`
and `rm -rf`/`mv` on HDB paths. `tick/` and `tick-x/` excluded as legacy.

| Writer | Where | In the spec? |
|---|---|---|
| Core RDB EOD save | `rdb.q:186` `.Q.dpft`, `:187` fill, `:161-176` stubs | yes (F13: in place) |
| Writedown flush, merge, recovery | `rdb-writedown.q:191,238,245,321,339` | yes |
| INGEST | `ingest.q:257,261` via `hdbwrite.q:29-32,41-50,53` (`.Q.en`, `upsert`, `xasc`, `p#`, `.Q.chk`) | yes (in place, deferred) |
| Batch loader | `batch.q:270,457-470,529,534` (`rm -rf` of a partition, `.Q.chk`) | yes |
| Dual-mode enrich | `enrich-load.q:59-60,64,67,96,99` (`vectors` append, **`content/vectorID` column rewrite**, `.Q.chk`) | partly: the `content` write is missed (F5) |
| INGEST state | `ingest.q:147-151` `ingestState/` directory under `HDB_DIR` | no. Not a table, so no ownership conflict, but it is a second non-date directory in the HDB root: `hdb-ext.q:88-94` records an earlier incident where a non-date directory in the root was mis-loaded by `\l .`. I confirmed on macOS that a dot-directory `.stage` holding an empty table directory, a data file and an empty directory is ignored by `\l` (`tables[]` unchanged, query correct). Linux is untested. |
| `.aiu.i.enSafe` (`ai_utilities.q:2883`) | `.Q.en` with a directory inside AIUROOT | the spec leaves it "not examined". Examined: AIUROOT is `<parent of HDB_DIR>/aiu/<procName>` (`hdb-ext.q:94`, `dual-mode/scripts/hooks.sh:37`), so its `sym` is a separate domain and it does not touch `HDB_DIR/sym`. It saves and restores the process's global `sym` around the call (`:2883-2930`), and that is single-threaded. Item 7 can close, with the proviso that AIUROOT stays outside the HDB (a mis-set value would make it a sym writer on the shared file). |
| gpu / cagra index files | `gpu/component.env:11` `CAGRA_INDEX_HOME` = sibling of `HDB_DIR`; `hdb-gpu-ext.q:284,297` | outside the HDB root, no conflict |
| bm25 index | `hdb-ext.q:360-368` writes under AIUROOT | outside the HDB root, no conflict |
| MCP | `components/mcp/kdb-x-mcp-server/src/**` | read-only: the tools reject `insert/upsert/...` (`kdbx_run_q_sql_query.py:110`, `kdbx_run_sql_query.py:19`); no write path |
| Tests only | `core/tests/e2e-test.q:116-118`, `intraday-writedown/tests/unit/eod-fill-test.q:35`, `tests/unit/rdb-partition-fill-test.q:24`, batch-ingest tests | fixtures; they use `.Q.chk`/`.Q.en` directly and must follow the `.Q.chk` removal |

No `.Q.dpfts` or `.Q.hdpf` call exists outside comments and `.rdb.i.hdpf` (`rdb.q:184`, a restricted copy).

## 3. Spec claims checked against the code

Confirmed:
- `u.q:107` sends a plain `.u.end` to every subscriber; query-scaling `tp-ext.q:198` sends it to subscribers that are not
  RDBs. A WDB that subscribes and is not in `.u.RDB_CONNECTIONS` receives it on both TPs.
- `tick.q:110` (`i+:1` inside `if[l;...]`): no counter without a log; `-noPersist` leaves `l` 0 (`tick.q:84` region).
- `rdb.q:408-411` handshake is one synchronous lambda returning a 5-element list (positions 0-4 are consumed by name),
  so a sixth element is a compatible addition.
- `idb.q:40` swallows a failed sym read (`@[{`sym set get`:sym};`;{}]`); `idb.q:33` logs it on start only.
- `launch.sh:169` compares only the major version.
- `hooks.sh:19` (`GW_RDB_PORT`), `:38` (`RDB_[0-9]*` with `rdb-chained.q`) as cited.
- `tests/unit/README.md` baseline 2232 assertions, 2227 passed, 5 skipped.
- An 8-byte `ff 01 0b 00 00 00 00 00` sym file loads as `` `symbol$() `` and `.Q.en` appends to it (probe, macOS).
- The TP keeps no rows in the default variant (variant B inserts nothing locally).

Contradicted or incomplete: F3 (hold), F4 (ordering), F5 (delegate rule, enrich), F6 (HDB reload list), F7, F8, F12.

## 4. Work breakdown: file ownership

Files that must change and are not in any agent's list:

| File | Why | Suggested owner |
|---|---|---|
| `components/query-scaling/scripts/scale.sh` (`:62-64`), `components/query-scaling/utils/add-hdb-peer.q` | register new `HDB_i` with the saver (F6) | C1 |
| `components/doc-ingest/scripts/hooks.sh`, `component.q`, new `src/catalog-ext.q` | the ownership claim must load in every process (`ra_add_ext ALL`); today the hook adds no extension (header: "Nothing in a core process changes"); C2 only owns `src/ingest.q` | C2 |
| `components/dual-mode/scripts/hooks.sh`, `component.q` | `.comp.writers`, the claim ordering relative to `catalog-ext.q` (`hooks.sh:16`); C2 owns only two `src/` files | C2 |
| `components/batch-ingest/scripts/*` (`batch-load.sh`, `reload-hdb.sh`) | covered by `batch-ingest/**` if C2 | C2 (already) |
| `tests/system-test.q`, `tests/recovery-test.q`, `tests/run-e2e.sh` | they restart `RDB` and count `rdb`+`idb` (`system-test.q:4-5,40-48`, `recovery-test.q:15-23`); after the split "RDB" is the query RDB and the durable process is `WDB` | D or E; needs a brief |
| `tests/oracle/e2e_oracle.py` | names the composition and process set; D lists `run_oracle.py` and the README only | D |
| `core/utils/catalog-gen.q` and `tests/unit/catalog-gen-test.q` | if `.catalog.owners` is to be generated or checked | A |
| `arch/*.drawio`, `arch/compose.sh`, `components/*/arch/*.drawio`, `components/README.md`, per-component READMEs that name CHAINED_RDB | docs; only the writedown fragment is B's | delegating session |
| `OPERATIONS.md:209,218-223,299,366-368` | runbook states `tp_leader_present` 0 is an error (F12) | delegating session |

Dependencies that are not file conflicts but break "A, B, C in parallel":
- B's `rdb-query.q` and tests need A's `.u.subInfo` / `.rdb.tpInfo` seam in `rdb.q`; C1's composition suite
  (`query-scaling/tests/run_composition_e2e.py`) needs B's `hooks.sh` and WDB. Run C1's e2e after B hands back, and say
  so in the brief (AGENT.md rule: development does not verify its own change).
- D's renames (`CHAINED_RDB_PORT` to `WDB_PORT`, manifests) depend on B's names; brief B first on names and ports.
- `.comp.writers` is defined by A (`launch.sh` parser), written by B and C2 (and the unowned doc-ingest and dual-mode
  manifests), asserted by D (`manifests-test.q`). Four agents on one contract with no owner of the contract text.
- `.u.eodOwner` has three owners (A defines, B sets, C1 reads). Fix the name, the default and the missing-flag behaviour in
  the brief.
- New suite files are discovered by `run-unit.q` (`*-test.q` under `tests/unit/` and `components/*/tests/unit/`), so no
  registration file conflicts; but `tests/unit/README.md` counts are the delegating session's.
- `test_launcher.py` is A's, but the WDB-in-expected-set assertion needs B's process list; `tests/test_components.py` and
  `tests/live/utc-midnight-observe.sh` (D) also depend on B.

## 5. Not covered or not verifiable here

- Linux, NFS, segmented roots (`par.txt`): the `\r` and dot-directory results are macOS only; `fillPartitions` already
  delegates `par.txt` roots to `.Q.chk` (`rdb.q:163`) and the new `.stage` cannot rename across segment filesystems.
- Not run: any stack, the unit layer, any e2e. The F4 and F10 effects are read from code plus a q sort probe.
- The k8s deployment: with WDB, IDB and query RDB the volumes needed are HDB (rw), IDB (rw), TP log (ro for the WDB), and
  IDB (ro) for each query RDB (it reads `W` from the staging names). `components/deploy/**` is D's; the brief should list
  these mounts.
- `lockf` behaviour of `.Q.en` (spec section 8) was not re-verified; the sym-creation primitive was.

## 6. Smallest set of changes to the spec before it goes to agents

1. A per-date closure record; rebase F1, F2, rotation guard, staging deletion and the batch delegate rule (F5) on it.
2. A migration rule for existing dates.
3. Zero-padded or numerically parsed partition names.
4. State how the hold starts under a plain `.u.end`, or drop D2(b) phase 1.
5. A WDB path for the HDB reload list and `scale.sh`.
6. `W <= TP index` check at registration and handshake.
7. Closed-date list in `.u.wdb.reg`; merge-aware heartbeat; per-instance `.stage` names and an owner for cleaning them.
8. The end-of-day order (HDB reload, IDB sync reload, staging removal, ack, release) written down.
9. Add the unowned files to the breakdown; name one owner for `.comp.writers` and `.u.eodOwner`.
