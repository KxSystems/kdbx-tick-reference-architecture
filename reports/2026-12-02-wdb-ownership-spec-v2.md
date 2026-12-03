# WDB role and per-table storage ownership: design spec v2 (2026-12-02)

Status: for the three development agents (PROTO, WDB, OWN). Read-only work: no repository file was changed by this task. Tick-X repo, branch `architecture-decomposition-by-component`, HEAD `8621ca8`, core 1.4.0, target core 1.5.0. The launcher stays the orchestrator.

Baseline. Line numbers are HEAD `8621ca8` unless marked "wt" (working tree). While this spec was written another agent's fix batch was already uncommitted in the tree: `core/utils/part.q` (new: `.part.stub`, `.part.scan`, `.part.fillFrom`, `.part.fill[root;tabs]`, `.part.sweep[root;mins]`), `ra_ensure_sym` in `core/scripts/lib/launch.sh`, `.hdbw.fill` in `components/batch-ingest/utils/hdbwrite.q`, a stub-based `.rdb.i.hdpf` in `core/src/rdb.q`, `components/deploy/docker/entrypoints/ensure-sym.sh`, and tests for them. This spec builds on those names and does not redefine them. Re-read each file before editing it.

Scratch probes (q 5.0 2026.01.22, macOS/APFS only) are in `/private/tmp/claude-501/-Users-nsansone-Git-reference-architectures-dual-mode-reference-architecture/031d083b-1a6f-401b-b601-f7c28412bf29/scratchpad/specv2/` (`probe.q`, `p3.q`, `mk.q`, `ld.q`).

## 0. Three facts that change v1 and the critique

Probed on this machine, and binding on everything below:

1. **`\l <hdb>` walks dot-directories.** A directory `<HDB_DIR>/.closed` or `.stage` or `.stub` is loaded as a namespace, and every file under it must be a valid q object. A text file there fails the load (`LOADERR ./.closed/2026.01.01`); a truncated column file there fails it with `'length`. The critique's "a dot-directory is ignored by `\l`" (section 2) and the header of the working-tree `core/utils/part.q` ("`\l` of the root ... never see it") are both wrong. A build caught half-written by an HDB reload makes that reload fail.
2. **A root entry whose name ends in `$` is skipped by `\l`**, with anything inside it (junk text, truncated files, nested splays). `ra_ensure_sym` already relies on this. So every non-partition directory this design adds to the HDB root ends in `$`: `stage$` and `closed$`. Linux is unverified (section 19).
3. **Text files are safe in exactly one other place: inside a splayed table directory** (`.owner`, `.stub` beside `.d`). A text file directly inside a date directory breaks the load when that date is the last partition (q takes it for a table).

Also confirmed by probe: `\r` onto a non-empty directory fails and leaves it untouched; `\r` onto an empty directory or a missing path succeeds; `key` of a missing path is `()` and of an empty directory is `` `symbol$() ``; int-partition names parse and sort numerically.

## 1. Decisions applied

| Item | Applied as | Section |
|---|---|---|
| D1 standalone WDB, recovers its own state, no process restart built | `wdb.q` with its own TP connection (no `sub.q`, no `rdb.q`); restart is `monitor.sh` when run, systemd later | 2, 8, 14 |
| D2 capped hold, no donor, log assumed | hold started by `.u.endAs[d;0b]`; cap in `rdb-query.q` | 7.4 |
| D3 `-noPersist` loss accepted | flush and merge run without a log; gaps recorded | 8.8 |
| D4 batch delegate for closed dates only | `.part.check` and `.part.isOpen` on the closure record | 5.5 |
| D5 missing log gives `complete=0` | closure record and `.owner` | 4.4, 8.6 |
| D6 IDB serves the current day only | `.idb.setDate`, told by the WDB and by every query RDB | 9 |
| D7 `CHAINED_RDB*` and the redirect removed; defaults | no alias; `RDB_EOD_HOLD_MAX_MB=1024`, `WDB_SAVER_TIMEOUT_MS=30000` | 13, 14 |
| Critique 1 (F1, F2, rotation, staging deletion, F5) | closure record `closed$/<date>` | 4.4, 5.5, 5.6, 14.4 |
| Critique 2 migration | `.part.migrate` | 5.6 |
| Critique 3 (F4) | `<seq10>_<lo>_<hi>[_end]`, numeric parse | 4.2 |
| Critique 4 (F3) | the component's TP sends `.u.endAs[d;0b]` to RDBs | 6.4 |
| Critique 5 (F6) | `.wdb.addHdb`, `scale.sh`, `add-hdb-peer.q -fn` | 8.9, 14.3 |
| Critique 6 (F7) | `'wdb-ahead` at registration; RDB desync state | 6.2, 7.2 |
| Critique 7 (F8, F9) | `closed` list in `.u.wdb.reg` and `.u.subInfo`; `.u.wdb.beat`; per-operation build names; sweep owner | 6.2, 6.3, 5.3 |
| Critique 8 (F10) | section 10 | 10 |
| Critique 9 (F12, F13, F15) | section 3; `.u.eodOwner` is PROTO's, `.comp.writers`/`.comp.owns` is OWN's | 3 |

W1 against W2: W1. `wdb.q` is a standalone process resurfaced from `rdb-writedown.q`. It does not use `core/utils/sub.q`: migrating RDB roles onto the helper is held, and the WDB's connect is custom anyway (register, counting replay from a watermark, recovery before going live). It does not load `rdb.q`: that file carries the election and hold logic (`rdb.q:69-86,248-379`) the WDB must not have, and its handshake hard-codes `.u.regRDB` (`rdb.q:408-411`).

## 2. Process model

With `-c intraday-writedown`:

| Process | File | Port | Role |
|---|---|---|---|
| TP | `core/src/tick.q` + `components/intraday-writedown/src/tp-ext.q` | `TICK_PORT` | saver registry, cut relay, confirmation relay |
| RDB | `core/src/rdb.q -role query` + `rdb-query.q` | `RDB_PORT` | serves the `rdb` tier; holds only un-flushed rows; never saves |
| WDB | `components/intraday-writedown/src/wdb.q` | `WDB_PORT` (5017) | the only saver; flushes, merges, recovers; serves no queries |
| IDB | `components/intraday-writedown/src/idb.q` | `IDB_PORT` | serves the current day's flushed rows on the `idb` tier |
| RDB_i (query-scaling) | `rdb.q -role follower -ext rdb-query.q` | as today | as RDB |

`CHAINED_RDB`, `CHAINED_RDB_PORT` and the `GW_RDB_PORT` redirect (`hooks.sh:19`) are removed. The GW's `rdb` tier points at `RDB_PORT` (`launch.sh:298` default). The generic `GW_RDB_PORT` launch variable in `launch.sh` stays; nothing sets it.

No RDB saves when the component is attached:
- the catalog gives role `rdb` no table (section 5), so `.part.check` refuses;
- `rdb-query.q` keeps the refusing `.rdb.eod` and makes a pinned end-of-day priority fatal;
- `.u.eodOwner` is `` `saver ``, so query-scaling elects and promotes nobody.

Start order is unchanged (`startup.sh:113-122`): `pre_core` starts IDB, then the core, then `start` starts WDB.

## 3. File ownership

Exactly as briefed. An agent edits only its own files and hands text for other files back in its report.

**PROTO**
- `core/src/rdb.q`, `core/src/u.q`, `core/utils/main.q`, `core/utils/part.q` (a `core/utils` seam; already in the tree from the fix batch), `core/VERSION`, `samples/env/core.env`, `core/scripts/lib/launch.sh`, `core/scripts/rotate-logs.sh`
- `components/intraday-writedown/src/tp-ext.q` (rewritten), `components/intraday-writedown/src/rdb-query.q` (`git mv` from `rdb-chained.q`, no commit)
- `components/query-scaling/src/*`
- Tests: `tests/unit/part-test.q` (new), `tests/unit/part-race-test.q`, `tests/unit/rdb-eod-test.q`, `tests/unit/rdb-partition-fill-test.q`, `tests/unit/wdb-tp-test.q` (new), `tests/unit/wdb-rdb-query-test.q` (new), `components/query-scaling/tests/unit/failover-test.q`, `tests/test_launcher.py`
- PROTO's suites for `tp-ext.q` and `rdb-query.q` live in `tests/unit/`, because `components/intraday-writedown/tests/*` is the WDB agent's.

**WDB**
- `components/intraday-writedown/`: `src/wdb.q` (new), `src/idb.q`, `src/catalog-ext.q`, `src/gw-ext.q` (unchanged), `scripts/*`, `component.env`, `component.q`, `README.md`, `arch/fragment.drawio`, `tests/*`; removes `src/rdb-writedown.q`
- `components/query-scaling/scripts/*`, `components/query-scaling/utils/*`, `components/query-scaling/component.q`, and `components/query-scaling/tests/` except `unit/failover-test.q`

**OWN**
- `core/utils/catalog.q`, `core/utils/catalog-gen.q`
- `components/batch-ingest/**`, `components/doc-ingest/**`, `components/dual-mode/**`
- `component.q` of `_template`, `gpu`, `mcp`, `query-api`, `deploy` (the two new fields only)
- Tests: `tests/unit/catalog-test.q`, `tests/unit/catalog-gen-test.q`, `tests/unit/manifests-test.q`, `tests/test_components.py`, and the unit and e2e tests under its components

**One owner per shared contract**
- `.u.eodOwner`: PROTO defines it (`u.q`), sets it (`tp-ext.q`) and reads it (query-scaling `tp-ext.q`).
- `.comp.writers`, `.comp.owns`, `.catalog.claim`, `.catalog.owners`: OWN defines the format (section 5.1, 5.2). The WDB agent writes the two lines in the intraday-writedown and query-scaling manifests from that format.
- `.part.*`: PROTO.

**Files the briefed split does not name.** Suggested owner in brackets; the delegating session decides.
- `components/deploy/**` (`CHAINED_RDB` to `WDB` in `docker-compose.yaml`, `helm/.../intraday.yaml`, `values.yaml`, `run-proc.sh`; mounts in section 19) [helper, after WDB hands back]
- `samples/sample_env:30` (`CHAINED_RDB_PORT`) [PROTO]
- `tests/system-test.q`, `tests/recovery-test.q`, `tests/run-e2e.sh`, `tests/oracle/{run_oracle.py,e2e_oracle.py,README.md}`, `tests/live/utc-midnight-observe.sh` [regression agent or helper]
- `components/_template/scripts/hooks.sh` (mentions `GW_RDB_PORT`) [OWN]
- `ARCHITECTURE.md`, `IMPLEMENTATION.md`, `OPERATIONS.md`, `CONTRIBUTING.md`, `components/README.md`, `tests/unit/README.md`, `arch/*.drawio` [delegating session]
- `tick/`, `tick-x/`: frozen, untouched.

## 4. On-disk formats

### 4.1 `IDB_DIR`

```
<IDB_DIR>/stage/<yyyy.mm.dd>/<intpart>/<table>/    committed int-partitions of that date
<IDB_DIR>/wip/<op>/<intpart>/<table>/              a build in progress, renamed into stage/<date>/
<IDB_DIR>/.saver                                   the saver fence (text)
<IDB_DIR>/quarantine/<date>.<yyyymmddThhmmss>/     staging moved aside by .wdb.resetDay
<IDB_DIR>/legacy-<yyyymmddThhmmss>/                pre-1.5 staging moved aside by the migration
```

The IDB process never `\l`s `IDB_DIR`, so names here are free. `.today-date`, `.watermark`, `.final-flushed`, `today/` and `stale-<date>` (`rdb-writedown.q:69-83,104-119`) no longer exist.

`.saver` is `key=value` lines, written to `.saver.<op>` and `mv`'d over: `epoch=`, `instance=`, `procName=`, `host=`, `pid=`, `at=`.

`<op>` everywhere is `<procName>-<host>-<pid>-<seq>-<nanos>`, the working tree's `.part.i.uniq` with the process name in front.

### 4.2 int-partition name

`<seq>_<lo>_<hi>` or `<seq>_<lo>_<hi>_end`.
- `seq`: 10 digits, zero-padded, from 0, one more than the highest `seq` in `stage/<date>/`.
- `lo`, `hi`: decimal message indices into that date's TP log, half-open: the partition holds messages `lo .. hi-1`. Index 0 is the first message of the log; `.u.i` is the count of logged messages (`tick.q:48,110`).
- `_end`: the day's final partition. It is committed even when it holds no table directory. Its `hi` is the day's message count.
- Parse with `"J"$3#"_" vs string name`. Order by parsed `seq`, never by name as a symbol (F4: `rdb-writedown.q:241,313` and `idb.q:43` sort symbols today).
- Entries that do not parse to three longs are ignored and logged once.

Derived, per date, from the names alone:
- **W** (watermark): the largest `hi`; 0 when the date has no partition.
- **sealed**: a partition with `_end` exists.
- **contiguous**: sorted by `seq`, `lo` of the first is 0 and each `lo` equals the previous `hi`.

There is no separate watermark file. The rename that publishes the partition moves the watermark.

A partition's tables are written as `.Q.en[<HDB_DIR>] 0!rows`, no attribute, in arrival order.

### 4.3 `HDB_DIR`

```
<HDB_DIR>/sym                              created by ra_ensure_sym / .part.ensureSym
<HDB_DIR>/<date>/<table>/                  a splayed table, with .d and one of:
<HDB_DIR>/<date>/<table>/.owner            written by an owner or delegate commit
<HDB_DIR>/<date>/<table>/.stub             written by a stub
<HDB_DIR>/stage$/<op>/...                  every build-aside: stubs and owner builds
<HDB_DIR>/closed$/<yyyy.mm.dd>             closure record (text)
<HDB_DIR>/closed$/.migrated                migration marker (text)
<HDB_DIR>/ingestState/                     unchanged (doc-ingest)
```

The working tree's `<root>/.stub/<uniq>` moves to `<root>/stage$/<op>` (section 0, fact 1).

`.owner` (`key=value` lines):
```
role=wdb            the table's catalog owner when it was written
writer=wdb          the role of the process that wrote it
proc=WDB
delegate=0          1 when writer is not the owner
complete=1          0 for a partial day (D5)
at=2026.12.02D10:00:00.000000000
```
`.stub`: `by=<procName>` and `at=`.

A table directory with neither marker is legacy data and belongs to the table's catalog owner. No rows are read to decide that.

### 4.4 Closure record

`<HDB_DIR>/closed$/<yyyy.mm.dd>`, `key=value` lines, written to `closed$/.tmp.<op>` and `mv`'d into place (probed). Readable from bash (`grep '^complete=1$'`) and from q (`read0`).

```
date=2026.12.01
complete=1
reason=                        empty | missing-log | corrupt-log | gap | no-log | migration
by=wdb                         role
proc=WDB
epoch=7                        -1 when by=rdb or migration
msgs=1124                      the day's message count, -1 unknown
rows=energy:281,weather:281,weatherHeatIndex:281
skipped=                       tables left alone because a delegate rewrote them
at=2026.12.02D00:00:07.000000000
```

Rules:
- A date is **closed** when the file exists; **complete** when it says `complete=1`.
- The record is written last, after every table of the date is committed and the stubs are filled. It is the commit point of "this day is saved".
- A `complete=0` record may be replaced by a later record (`.wdb.closeDay`). A `complete=1` record is never replaced by the code.
- An empty day (no rows in any table) still gets a record. That removes F1.
- Everything else keys on it: unclosed-day discovery (8.6), staging deletion (10), the rotation guard (14.4), the batch delegate (5.5), the hold release (6.3).

## 5. Ownership

### 5.1 The catalog (OWN, `core/utils/catalog.q`)

```q
.catalog.claims:([] role:`symbol$(); selector:`symbol$(); by:`symbol$(); level:`long$());
.catalog.claim:{[role;selector;by] ...}        / level 1; called from an early extension or the catalog file
.catalog.owners                                 / ([table:`symbol$()] owner:`symbol$(); by:`symbol$(); level:`long$())
.catalog.owner:{[t] ...}                        / symbol; ` when the table has no owner
.catalog.owned:{[role] ...}                     / symbol list
```

Selectors: `` `persisted `` (`.catalog.persisted[]`), `` `rest `` (every partitioned table no other claim covers), a key of `.catalog.roles` (that role's table), or a table name in `.catalog.placement`. Anything else fails validation: `unknown ownership selector`.

Built-in claims, registered by `catalog.q` itself: `(`rdb;`persisted;`core;0)` and `(`batch;`rest;`core;-1)`.

`.catalog.validate` (after the early extensions, as now, `main.q:137-139`) resolves `.catalog.owners` for every table in `.catalog.partitioned`:
1. the level-1 claims covering the table: two different roles is fatal in every process, `table X has two owners: A (from <by>) and B (from <by>)`; one is the owner;
2. else `rdb` when the table is persisted;
3. else `batch`.

It logs the resolved table at info. `catalog-gen.q` prints a commented `.catalog.claim` example and the two defaults.

### 5.2 `component.q` (format by OWN)

Two new one-line fields in every manifest, twelve fields in all (`manifests-test.q:11` asserts ten today):

```q
.comp.writers:enlist `wdb;            / writer roles the component brings; `symbol$() for none
.comp.owns:enlist `wdb.persisted;     / <role>.<selector> symbols; `symbol$() for none
```

| Component | `.comp.writers` | `.comp.owns` | Claim at run time |
|---|---|---|---|
| intraday-writedown (WDB agent writes) | `` enlist `wdb `` | `` enlist `wdb.persisted `` | `src/catalog-ext.q`: `` .catalog.claim[`wdb;`persisted;`$"intraday-writedown"]; `` |
| query-scaling (WDB agent writes) | `` `symbol$() `` | `` `symbol$() `` | none |
| batch-ingest | `` enlist `batch `` | `` enlist `batch.rest `` | none: the core default |
| doc-ingest | `` enlist `ingest `` | `` `ingest.content`ingest.vectors `` | new `src/catalog-ext.q`, added with `ra_add_ext ALL` in `hooks.sh`: two `.catalog.claim` calls with by `` `$"doc-ingest" `` |
| dual-mode, gpu, mcp, query-api, deploy, _template | `` `symbol$() `` | `` `symbol$() `` | none (`enrich-load.q` runs as role `batch`) |

`manifests-test.q` asserts: both fields are symbol lists; every role in `.comp.owns` is in `.comp.writers`; every selector is `persisted`, `rest` or a symbol; a component with a level-1 selector has a `src/catalog-ext.q` holding a matching `.catalog.claim[` line and a `ra_add_ext ALL` line in `hooks.sh`.

The launcher keeps reading only `core`, `requires` and `modules` (`launch.sh:165,173,206`). The refusal for two owners is the q-side fatal.

### 5.3 `core/utils/part.q` (PROTO), added to the working-tree file

Loaded by `main.q` right after `catalog.q` (so every process has it); the existing "load when missing" guards in `rdb.q` (wt) and `hdbwrite.q` (wt) stay for standalone loads.

Kept as they are: `.part.stub[root;part;table;schema]`, `.part.scan[root]`, `.part.fillFrom[sc;tabs]`, `.part.fill[root;tabs]`, `.part.sweep[root;mins]`. Changes to them: build under `stage$` instead of `.stub`; `.part.stub` writes a `.stub` file into the build before the rename; `.part.sweep` uses the rule below.

New:

| Function | Contract |
|---|---|
| `.part.role` / `.part.setRole[role]` | the writer role of this process; `` ` `` until set. `rdb.q` sets `` `rdb ``, `wdb.q` `` `wdb ``, `ingest.q` `` `ingest ``, `batch.q` and `enrich-load.q` `` `batch `` |
| `.part.ensureSym[root]` | `` `created `` or `` `exists ``. The settled recipe: `1:` the bytes `0xff010b0000000000` to `<root>/sym.init.<op>$`, `system "ln <tmp> <root>/sym"` trapped (already exists is fine), `hdel` the temp. Never `set`, never `mv -n`, never a zero-byte file. Signals when `sym` exists with zero bytes. Every writer process calls it once at start, for starts that bypass the launcher |
| `.part.begin[root;date]` | makes and returns `<root>/stage$/<op>/<date>` (hsym). Signals `'par.txt` on a segmented root |
| `.part.touch[staged]` | updates the mtime of the `<op>` directory; a long build calls it between tables or chunks |
| `.part.end[root;date;staged;meta]` | commits every table directory under `staged`; returns `` `committed`skipped!(tables;tables) ``. Steps below |
| `.part.write[root;date;table;data;meta]` | `begin`, then `(` sv staged,table,`) set @[`sym xasc .Q.en[root] 0!data;`sym;`p#]`, then `end`; returns the row count |
| `.part.check[root;date;table]` | `` `owner `` or `` `delegate ``, or signals `'ownership: ...` (5.5) |
| `.part.owner[root;date;table]` | the `.owner` file as a dictionary of strings; `()!()` when absent |
| `.part.isStub[root;date;table]` | 1b when the directory has a `.stub` file |
| `.part.isOpen[root;date]` | 5.5 |
| `.part.close[root;date;info]` | writes the closure record from the dictionary `info` (4.4 keys); refuses to replace a `complete=1` record |
| `.part.closure[root;date]` | the record as a dictionary of strings; `()!()` when absent |
| `.part.closed[root;date]`, `.part.complete[root;date]` | booleans |
| `.part.closedDates[root]` | dates with a record, ascending |
| `.part.migrate[root;idbDir;curDate]` | 5.6 |

`.part.end`, in order:
1. For each table directory under `staged`: it must have `.d`; `.part.check[root;date;table]` must pass; write `.owner` into it (`complete` from `meta`, default 1).
2. If `<root>/<date>` does not exist: add to `staged` a stub (with `.stub`) for every table of `.catalog.partitioned` that some partition holds and that is not staged, then `\r staged <root>/<date>`. One rename exposes the whole date (F10, third point). If the rename fails because the date appeared meanwhile, go to step 3.
3. Otherwise, per table: target missing, `\r src target`; target present, read its markers:
   - `.owner` with a `role` that is not the table's catalog owner: signal (the on-disk refusal);
   - `delegate=1`, the committer is the owner and `meta` has no `` `force `` set: skip, report it in `skipped`;
   - else `\r target stage$/<op>/old.<table>` then `\r src target`. Between the two renames the table directory is missing for microseconds; the committer reloads the HDBs afterwards.
4. `.part.fill[root; .catalog.partitioned]`.
5. Remove `stage$/<op>`.

Nobody creates a table directory at a live path except by renaming a complete directory. In-place appends are allowed only by the owner onto an existing directory that is not a stub (INGEST's later appends to today's partition, the batch loader's append to its own table). That closes F14: no writer leaves an empty directory at a live path for a stub to land on.

Sweep (F9). An `<op>` directory under `stage$` is removed when its process is this host's and no longer alive, or when its mtime is older than `.part.staleMin` (60) for a stub build, or older than `PART_STAGE_MAX_AGE_HOURS` (24) for a `begin` build. Every writer calls `.part.sweep` at start and from `.part.fill`; the saver (WDB, or the RDB without the component) calls it at each end of day. `wdb.q` applies the same rule to `<IDB_DIR>/wip`. Nobody deletes a build by name pattern alone.

### 5.4 Writers

| Writer | Role | Owns | Write path after this change |
|---|---|---|---|
| Core RDB, no writedown | `rdb` | persisted tables | `.rdb.eod`: `.part.begin`, one `set` per table of `.rdb.i.eodTables` inter `.catalog.owned[`rdb]`, `.part.end`, `.part.close` (`by=rdb`), reload. Replaces the in-place `.Q.dpft` (`rdb.q:186`, F13). A segmented root keeps `.Q.dpft` with a warning |
| Core RDB, writedown attached | `rdb` | nothing | refuses |
| WDB | `wdb` | persisted tables | sections 8 and 10 |
| INGEST | `ingest` | `content`, `vectors` | `.hdbw.savePart`: target missing or a stub, `.part.write`; else the in-place append and finalise as now (`hdbwrite.q:28-45`), then `.hdbw.fill` |
| Batch loader | `batch` | the rest | `batch.q`: `.part.check` before reading the file; builds under `.part.begin` (for `-mode append` onto an existing non-stub partition it first copies that directory into the build with `cp -Rp`), `.part.touch` per chunk, `.part.end`. The `rm -rf` of a live partition (`batch.q:457-470`) and `.Q.chk` (`batch.q:534`) go |
| `enrich-load.q` | `batch` | `vectors` when doc-ingest is absent | `vectors`: `.part.check`, then build and `.part.end`. `content/vectorID` (`enrich-load.q:96`): `.part.check[HDB_DIR;DATE;CONTENT_T]` is added; the write stays in place with its re-read guard and its "no concurrent writers" caveat, because the nested column is two files and cannot be renamed as one. `.Q.chk` (`:67,99`) becomes `.hdbw.fill` |

Three refusals: start-up (`.catalog.validate`; `wdb.q` is fatal when `.catalog.owned[`wdb]` is empty), each write (`.part.check`), on disk (`.part.end` step 3).

### 5.5 The delegate rule (D4, F5)

`.part.check[root;date;table]`, with `role:.part.role` and `owner:.catalog.owner table`:
- `role=owner`: `` `owner ``.
- `role=`batch`, the table has an owner, and `not .part.isOpen[root;date]`: `` `delegate ``. The commit writes `role=<owner>`, `writer=batch`, `delegate=1`.
- anything else: signal `'ownership: <role> may not write <table> for <date>: owned by <owner>` plus, for batch, `(the date is open)`.

`.part.isOpen[root;date]` is 1b when any of these holds:
1. `date >= .z.D` (the TP's clock is local, `tick.q:83,91`);
2. `TPLOG_DIR` is set, `<TPLOG_DIR>/<TPLOG_NAME><date>` exists and the date has no closure record;
3. `IDB_DIR` is set, `<IDB_DIR>/stage/<date>` exists and the date has no closure record.

So the current day is always refused. The closing day is refused until the saver has written its record, however long the merge or the outage (rule 2), and that also covers a TP that is a day ahead of the calendar after a forced `.u.endofday[]` (its new log exists). A historical date the stack never saw has no log and no staging and is allowed. A date closed `complete=0` is closed: the batch loader may repair it.

The owner never overwrites a delegate's directory unless forced (`.part.end` step 3), so a late recovery cannot undo a correction.

`batch-load.sh` composes the stack environment (`batch-load.sh:49-53`), so `TPLOG_DIR` and `IDB_DIR` are set. A bare `q batch.q` has rule 1 and the closure record only; say so in the batch-ingest README.

### 5.6 Migration of existing dates (F2, F15)

`.part.migrate[root;idbDir;curDate]`, run by the process that owns the persisted tables (the WDB; the core RDB when the component is absent and it is not `-noPersist`), once, when `<root>/closed$/.migrated` is absent, before any recovery:
1. `L`: dates the old code left unsaved: the date in `<idbDir>/.today-date` when it is before `curDate`, and every `<d>` with a `<idbDir>/stale-<d>` directory. Empty when `idbDir` is null.
2. For every date directory `d` under `root` with `d < curDate` and `d` not in `L`: write a closure record `complete=1 reason=migration by=<role> epoch=-1 msgs=-1`.
3. Move `today/`, `.watermark`, `.today-date`, `.final-flushed` and every `stale-*` under `idbDir` into `<idbDir>/legacy-<stamp>/`, with a warning. They are not merged: the day's TP log is the source (D2).
4. Write `closed$/.migrated`.

Dates in `L`, and dates with a retained log and no HDB directory, are left unclosed and recovered from their logs by the normal path (8.6). A retained log whose date has an HDB directory is never replayed, so batch corrections to those dates survive the upgrade. `curDate` is the TP's date (8.3), never `.z.D`. The step is idempotent; concurrent RDBs running it write identical records.

## 6. TP side (PROTO)

### 6.1 Core seam

`core/src/u.q`: `.u.eodOwner:`rdb;` with a header line. Read everywhere as `@[value;`.u.eodOwner;`rdb]`.

### 6.2 `components/intraday-writedown/src/tp-ext.q`

Sets `.u.eodOwner:`saver`. State under `.u.wdb` (never under `.u.i .u.j .u.L .u.l .u.d .u.t .u.w`, which `tick.q` assigns at boot):

```q
.u.wdb.h:0Ni;  .u.wdb.epoch:0;  .u.wdb.saver:()!();     / handle, epoch, `procName`instance`host`pid
.u.wdb.heard:0Np;  .u.wdb.state:`none;                  / `none`idle`recovering`merging
.u.wdb.flushedAt:0Np;  .u.wdb.flushed:(0Nd;0N);         / (date; index)
.u.wdb.pending:`long$();                                / cut indices issued, not yet confirmed
.u.wdb.unacked:(`date$())!`timestamp$();                / closed days awaiting the ack -> when they closed
.u.wdb.closed:`date$();                                 / complete closed dates last reported by a saver
.u.wdb.readers:`int$();                                 / query RDB handles
.u.wdb.n:0;                                             / message counter under -noPersist
.u.wdb.timeoutMs      / WDB_SAVER_TIMEOUT_MS, default 30000
.u.wdb.busyTimeoutMs  / WDB_SAVER_BUSY_TIMEOUT_MS, default 1800000
```

Seams for the unit suite: `.u.wdb.send[h;msg]` (async, flushed), `.u.wdb.caller[]` (`.z.w`), `.u.wdb.now[]`, `.u.wdb.close[h]`.

The cut token, `.u.wdb.idx[]`: `.u.i` when `.u.l` is a handle, else `.u.wdb.n`. Under `-noPersist` the TP never advances `.u.i` (`tick.q:110`), so the extension counts at the publish point: variant B (`tick.q:105-111`, the default, `launch.sh:293` passes no `-t`) wraps `.u.upd` to add 1 after the core `upd`; variant A (`tick.q:95-101`) wraps `.timer.funcs[`tick]` to set `.u.wdb.n` to the count of `upd` calls after the publish.

| Function | Caller, mode | Behaviour |
|---|---|---|
| `.u.wdb.date[]` | anyone, sync | `.u.d` |
| `.u.wdb.reg[spec]` | WDB, sync | below |
| `.u.wdb.mark[epoch]` | saver, async | ignored unless from `.u.wdb.h` at the current epoch. `i:.u.wdb.idx[]`; add `i` to `pending`; send `(`.rdb.cut; .u.d; i)` to every reader, then `(`.wdb.cut; .u.d; i)` to the saver |
| `.u.wdb.flushed[epoch;date;i]` | saver, async | ignored unless handle, epoch and `date=.u.d` match. Set `flushed:(date;i)` and `flushedAt`; drop `pending` at or below `i`; send `(`.rdb.shedTo; date; i)` to every reader |
| `.u.wdb.beat[epoch;state;date]` | saver, async | set `heard` and `state` |
| `.u.wdb.eodAck[epoch;date;ok;info]` | saver, async | `ok`: send `(`.u.eodConfirmed; date)` to every alive RDB in `.u.RDB_CONNECTIONS`, drop the date from `unacked`, add it to `closed`. Not `ok`: `.log.error` with `info`; the date stays |
| `.u.subInfo[pn;spec]` | RDB handshake, sync | add `.z.w` to `readers`; return `` `date`idx`flushed`pending`closed`saver!(.u.d; .u.wdb.idx[]; $[.u.d=first .u.wdb.flushed; last .u.wdb.flushed; 0N]; .u.wdb.pending; .u.wdb.closed; not null .u.wdb.h) `` |
| `.u.wdb.evict[]` | operator | close the saver's handle |
| `.u.wdb.resolve[date]` | operator | send `.u.eodConfirmed` for the date to every alive RDB and drop it from `unacked` |
| `.u.end[d]` | `.u.endofday` | 6.4 |

`.u.regShed` and `.u.broadcastWatermark` (`tp-ext.q:11,16` today) are deleted, not aliased: their only caller, `rdb-chained.q:72`, is gone, and a time watermark has no meaning to the new `.rdb.shedTo[date;i]`.

`.u.wdb.reg[spec]`, where `spec` is `` `procName`instance`host`pid`lastEpoch`tables`staged`closed!(sym; sym; sym; long; long; symbol list; date!long; date list) ``. `staged` maps each staged, unclosed date to its W; `closed` is the complete closed dates of the last `WDB_CLOSED_REPORT_DAYS`. One synchronous call:
1. Exclusivity. If `.u.wdb.h` is open and is not the caller: silence is `now - heard`; the limit is `busyTimeoutMs` when `state` is `` `recovering `` or `` `merging ``, else `timeoutMs`. Within the limit, signal `'saver: <procName> (<instance>) is registered and was heard <ms> ms ago`. Past it, log an error, close that handle and continue.
2. F7. With a log: `W:0^spec[`staged] .u.d`; if `W > .u.i`, or any staged date is after `.u.d`, signal `'wdb-ahead: staged index <W> of <date> is beyond the tickerplant's <.u.i> (date <.u.d>)`. Without a log: `.u.wdb.n|:W`.
3. `epoch:1+max(.u.wdb.epoch; spec`lastEpoch)`. Record handle, saver, `heard`, `state:`idle`.
4. `flushed:(.u.d;W)`; `pending` emptied; if `W>0`, send `(`.rdb.shedTo; .u.d; W)` to the readers. That covers a flush committed but not reported before a crash.
5. F8. `closed:spec`closed`; for each date in it, send `(`.u.eodConfirmed; date)` to every alive RDB and drop it from `unacked`.
6. Subscribe the caller: `.u.sub[;`] each spec[`tables] inter .u.t`.
7. Return `` `epoch`date`i`L`schemas`noPersist!(epoch; .u.d; .u.wdb.idx[]; $[.u.l; .u.L; `]; <the .u.sub results>; not .u.l) ``.

Because subscribe and index are taken in the same call, the log is replayed for exactly `i` messages and live messages start at `i`.

Close hook `.hooks.pc[`uWdb]`: the saver's handle clears `.u.wdb.h` and sets `state:`none` (epoch, `flushed`, `unacked` are kept); a reader's handle leaves `readers`.

Timer `.timer.funcs[`uWdb]`: an `unacked` date older than `RDB_EOD_ACK_TIMEOUT_MS` (300000, the existing setting) is an error once per date.

Metrics (they outlive the WDB): `tp_wdb_saver_present`, `tp_wdb_epoch`, `tp_wdb_saver_silent` (1 when the saver's silence is past its limit), `tp_wdb_flush_age_seconds` (since `flushedAt`; 0 while `state` is not `` `idle ``, so a merge does not alarm), `tp_wdb_eod_unacked_days`, `tp_wdb_readers`.

### 6.3 Why the relay needs no durable TP state

The TP re-issues nothing. The WDB finds unclosed days from disk (8.6) and reports its closed dates at every registration; the TP relays the confirmation for each, and hands the list to every RDB that connects later through `.u.subInfo`. So a WDB that dies between the closure record and the ack, a TP restart while a day is pending, and two missed days all end with the holds released. `unacked` only feeds the metric and the overdue error.

### 6.4 `.u.end[d]` in saver mode (F3)

The extension replaces `.u.end` (it does not chain):
1. `n:.u.wdb.idx[]`, the day's message count.
2. To every alive handle in `.u.RDB_CONNECTIONS`: `(`.u.endAs; d; 0b)`. In `rdb.q` that is `.rdb.i.endOfDay[d;1b]` with `MAIN_FLAG` 0b, which takes the hold branch (`rdb.q:353`) or, under `-noPersist`, the clear. This is how the hold starts; a plain `.u.end` would clear (`rdb.q:365`, F3).
3. To the saver, when registered: `(`.wdb.end; d; n)`.
4. To every other subscriber (`union/[.u.w[;;0]]` less the RDBs and the saver): `(`.u.end; d)`.
5. `.u.wdb.unacked[d]:now`; `pending` emptied; `flushed:(d+1;0)`; under `-noPersist`, `.u.wdb.n:0`.

Every send is trapped, as `query-scaling/src/tp-ext.q:198-199` does, so one dead handle cannot stop `.u.endofday` (`tick.q:88`).

### 6.5 `components/query-scaling/src/tp-ext.q`

With `saver:{`saver~@[value;`.u.eodOwner;`rdb]}`:
- `.u.qs.settle` returns at once when `saver[]`. Nothing is elected, promoted or demoted; no "No eligible RDB" line.
- `.u.regRDB` keeps superseding a stale row of the same name (`:90-93`) and records `leader:0b`.
- `.u.end`: `if[saver[]; :.u.qs.endCore d]` as its first line. If the writedown extension loaded first, `endCore` is its `.u.end`; if it loaded second, its `.u.end` is the one in force and this line is never reached. Either load order gives the same result.
- Metrics: when `saver[]`, `tp_leader_present` is "a saver is registered" (`not null .u.wdb.h`), and `tp_eod_pending` and `tp_eod_unconfirmed` are 0 (the `tp_wdb_*` metrics carry them). `rdb_leader` stays 0 on every RDB; text for `OPERATIONS.md:209,368` goes to the delegating session.
- A core without `.u.eodOwner` reads as `` `rdb ``, today's behaviour.

## 7. Query RDB (PROTO)

### 7.1 `core/src/rdb.q`

- Handshake lambda (`:408-411`): a sixth element, `$[`subInfo in key `.u; .u.subInfo[pn;spec]; ()]`. It is stored as `.rdb.tpInfo` before `.u.rep . 2#r` (`:418`). A core TP returns `()`.
- `.part.setRole`rdb`; `.part.ensureSym`; `.part.migrate[hsym `$.rdb.hdbDir; `; .rdb.tpDate]` after the first successful handshake, when `.catalog.owned[`rdb]` is not empty and not `NO_PERSIST`.
- `.rdb.eod` on `.part.begin` / `.part.end` / `.part.close` (5.4). `.rdb.i.eodTables` and its "never write an empty table over an existing partition" rule stay.
- Header text for the `query` role and the two new seams.

### 7.2 `components/intraday-writedown/src/rdb-query.q`

Requires `-role query` or `-role follower`, `-idbDir`, `-idbPort`. `MAIN_FLAG:0b`. Priority null unless pinned; a pinned priority is fatal (`rdb-chained.q:30-31` only warns). `.rdb.eod` keeps the refusal (`rdb-chained.q:66-68`), reworded for the WDB.

State:
```q
.rdb.q.shed:0;                 / messages below this index are not held here
.rdb.q.cuts:(`long$())!();     / cut index -> (table!row count at that cut)
.rdb.q.desync:0b;
.rdb.q.tables:{.catalog.persisted[] inter tables`.}
```

Replay. The extension wraps `.u.rep`: `.rdb.q.repCore:.u.rep; .u.rep:{[x;y] ...}`.
1. `info:.rdb.tpInfo`. `W`: `info`flushed` when not null; else the W read from the names under `<idbDir>/stage/<info`date>/` (a TP that restarted has forgotten `flushed` until the WDB re-registers; without this the day would be counted twice).
2. F7. If `W > first y` (the log's message count): `.log.error`, `.rdb.q.desync:1b`, `W:0`. In that state the RDB keeps every row and ignores `.rdb.shedTo` until its next connect or end of day. The `all` tier may double count; nothing is hidden.
3. Install a counting `upd` around the core one: a message below `W` is not inserted; after message `p-1` for each `p` in `info`pending`, record `.rdb.q.cuts[p]`. Every logged message counts, whatever its table. Run `.rdb.q.repCore[x;y]`, restore `upd`.
4. `.rdb.q.shed:W`.

The whole log is still read from disk (`-11!` cannot seek), so a restart costs the same I/O as today; what changes is that rows below `W` never enter memory (F11).

Under `-noPersist` there is no log: `W` is `info`flushed` or 0, nothing is replayed.

Cut and shed:
- `.rdb.cut[date;i]`: if `date=.rdb.tpDate`, `.rdb.q.cuts[i]:t!count each value each t` over `.rdb.q.tables[]`. Everything in memory then came from messages `shed .. i-1`.
- `.rdb.shedTo[date;i]`: ignored when `date<>.rdb.tpDate` or `desync`. No record for `i`: nothing is dropped; if `i>.rdb.q.shed` count `rdb_unknown_cuts_total` and warn. Else drop that many rows from the head of each table, re-apply `` `g#sym ``, subtract the counts from every later cut, delete the cuts at or below `i`, `.rdb.q.shed:i`.

`.rdb.hooks.afterReplay[`query]`: release every held date in `.rdb.tpInfo`closed` (`.rdb.eodConfirmed`); tell the IDB the date (7.5).

`.rdb.hooks.eod[`query]` (after the hold): empty `cuts`, `shed:0`, `desync:0b`; tell the IDB `x+1`. A `.rdb.shedTo` for the closed day that arrives after this is dropped by its date (F11).

### 7.3 What a query RDB holds

- WDB healthy: the rows since the last confirmed cut, at most one flush interval plus the flush.
- WDB down: it grows at the full message rate with no bound. `tp_wdb_flush_age_seconds` is the alert.
- At end of day: the hold below.

### 7.4 The capped hold (D2)

The hold is the existing `.rdb.eodHold` (`rdb.q:258-269`), started by `.u.endAs[d;0b]`, released by `.u.eodConfirmed` (`rdb.q:273-279`). It holds only the un-flushed tail. Held rows are not served to queries; they are a last in-memory copy an operator can read (`.rdb.held[date]`). There is no donor.

`rdb-query.q` wraps it: `.rdb.q.holdCore:.rdb.eodHold; .rdb.eodHold:{[x] .rdb.q.holdCore x; .rdb.q.capHold[]}`.

`.rdb.q.capHold[]`:
- `cap:1048576*RDB_EOD_HOLD_MAX_MB` (default 1024; 0 holds nothing).
- size: `sum -22!'` over every held table.
- over the cap: drop whole held dates, oldest first, while more than one is held; if the single remaining date is still over, keep the newest `floor (cap%size)*count` rows of each of its tables.
- each shed is a `.log.error` naming the date and the rows dropped per table, and adds to `rdb_eod_hold_shed_rows_total`.

With the day's TP log present the WDB rebuilds the day from the log, so a shed loses nothing. With the log missing the shed rows are gone; that is the D5 outcome and nothing more is built. The cap lives in the component, not in `rdb.q`: under query-scaling alone a follower's hold is the failover copy of a whole day and must not be shed.

Metrics: `rdb_eod_hold_bytes`, `rdb_eod_hold_max_bytes`, `rdb_eod_hold_shed_rows_total`, `rdb_cut_pending`, `rdb_shed_index`, `rdb_unknown_cuts_total`, `rdb_cut_desync`.

### 7.5 Telling the IDB the day (D6)

`.rdb.q.tellIdb[d]`: a trapped one-shot `hopen`, `neg[h](`.idb.setDate;d)`, flush, `hclose` to `-idbHost`/`-idbPort`. Called from the two hooks above. The RDBs are alive when the WDB is down at midnight, so the IDB stops serving the closed day at once in that case too.

## 8. The WDB (`components/intraday-writedown/src/wdb.q`, WDB agent)

### 8.1 Command line and settings

```
q components/intraday-writedown/src/wdb.q -p $WDB_PORT -tpPort $TICK_PORT [-tpHost h] \
   -hdbDir $HDB_DIR -idbDir $IDB_DIR -idbPort $IDB_PORT [-idbHost h] -tplogDir $TPLOG_DIR \
   -schemaDir $SCHEMA_DIR -hdbPort <p0 p1 ...> [-hdbHost <h0 h1 ...>] -flushIntvMin $FLUSH_INTV_MIN \
   [-noPersist 1] -procName WDB
```

It loads `main.q`, the schemas, `.catalog.checkSchemas`. Fatal when: `.catalog.owned[`wdb]` is empty; `<HDB_DIR>/par.txt` exists; `IDB_DIR` and `HDB_DIR` are missing. `.part.setRole`wdb`; `.part.ensureSym`. `\t 1000`.

### 8.2 State and entry points

```q
.wdb.tables      / .catalog.owned[`wdb] inter tables`.
.wdb.h:0Ni; .wdb.epoch:0; .wdb.instance; .wdb.date:0Nd; .wdb.W:0; .wdb.state:`starting;
.wdb.hdbs        / ([] host; port)
.wdb.noPersist; .wdb.markSent:0Np; .wdb.m:0   / -noPersist only: messages received since the last cut
```

| Function | Purpose |
|---|---|
| `upd[t;x]` | insert when `t in .wdb.tables`; under `-noPersist` `.wdb.m+:1` |
| `.wdb.cut[date;i]` | 8.4 |
| `.wdb.end[date;n]` | section 10 |
| `.wdb.connect[]` | 8.3; also the reconnect, on the timer every `TP_RECONNECT_MS` while `.wdb.h` is null |
| `.wdb.parts[date]` | `([] name; seq; lo; hi; end)` in `seq` order |
| `.wdb.wmark[date]`, `.wdb.sealed[date]`, `.wdb.contiguous[date]` | 4.2 |
| `.wdb.unclosed[before]` | dates before `before` with a `stage/<d>` directory or a TP log, and no closure record, ascending |
| `.wdb.commitPart[date;lo;hi;final;data]` | 8.4 |
| `.wdb.recoverDay[d]` | 8.6 |
| `.wdb.mergeDay[d;complete;reason]` | section 10, steps 4 to 11 |
| `.wdb.closeDay[d]` | operator: run `.wdb.recoverDay` again for a date that is unclosed or closed `complete=0` |
| `.wdb.resetDay[d]` | operator, after `'wdb-ahead`: move `stage/<d>` to `quarantine/`, so the next recovery or connect replays the date's log from 0 |
| `.wdb.addHdb[host;port]` | 8.9 |
| `.wdb.status[]` | a dictionary of the state above plus the unclosed dates |
| `.wdb.i.tpSend`, `.wdb.i.tpSync`, `.wdb.i.idbSync`, `.wdb.i.hdbSync`, `.wdb.i.now`, `.wdb.i.fault` | seams for the unit suite |

`.wdb.i.fault[point]`: when `WDB_FAULT` names the point, `exit 1`. Points: `beforeRename`, `afterRename`, `beforeSeal`, `midMerge:<table>`, `afterClose`, `beforeAck`. For the live kill tests only.

### 8.3 Start-up and every reconnect

1. **Disk, no TP needed.** Sweep `<IDB_DIR>/wip` and `<HDB_DIR>/stage$`. Read `.saver` for `lastEpoch`.
2. **Connect** to the TP (10 tries with backoff, then the timer). Without a TP nothing below runs: the TP's date decides what is past (F15). If the TP lacks `.u.wdb.reg`, log an error and keep retrying.
3. `D:h(`.u.wdb.date;::)`.
4. First connect only: `.part.migrate[hdb; idbDir; D]`.
5. **Recover** every date in `.wdb.unclosed[D]`, oldest first (8.6). The WDB is not subscribed yet, so nothing queues behind this. It beats `(`.u.wdb.beat; epoch; `recovering; d)`... only once registered; before registration there is nobody to evict it.
6. A closed date that still has a `stage/<d>` directory and is `complete=1`: delete the directory. If any was found, or any date was closed in step 5, reload the HDBs once (8.9).
7. **Register**: `r:h(`.u.wdb.reg; spec)`. `'saver`: log, stay unregistered, retry on the timer. `'wdb-ahead`: `.log.error` naming `.wdb.resetDay`, metric `wdb_ahead` 1, no flush, retry on the timer.
8. If `r`date > D` (midnight passed during step 5): recover the new past dates now, before step 9.
9. Write `.saver`. Set the schemas from `r`schemas`, emptying the live tables. `.wdb.date:r`date`; `.wdb.W:.wdb.wmark .wdb.date`.
10. **Replay the current day** from `W`: `-11!(r`i; r`L)` with a counting `upd` that inserts only from message `W` on. Whenever the rows in memory reach `WDB_REPLAY_CHUNK_ROWS`, `.wdb.commitPart[date;W;k;0b;...]` at the message count `k` reached, and beat. The remainder stays in memory. Under `-noPersist`: no replay; the next partition's `lo` is `r`i`, and a `lo` above `W` is the recorded gap.
11. `(`.idb.setDate; .wdb.date)` to the IDB. State `idle`. Send a mark at once, so the query RDBs shed the backlog at the first cut instead of one interval later.

A TP disconnect with a log: nothing is flushed; the reconnect empties memory and replays from `W`. Under `-noPersist`: memory is committed at the disconnect as `[W, W+.wdb.m)`.

### 8.4 Flush

Timer, when registered and idle and `FLUSH_INTV_MIN` minutes have passed since the last mark: `(`.u.wdb.mark; epoch)`. One mark is outstanding at a time; after two intervals without a cut it is logged and re-sent. A beat goes out whenever nothing was sent for `WDB_SAVER_TIMEOUT_MS % 3`.

`.wdb.cut[date;i]` (in-stream, so memory holds exactly the messages `W .. i-1`):
1. `date<>.wdb.date` or `i<W`: ignore with a warning.
2. `i=W` or no rows: skip to step 5.
3. `.wdb.commitPart[date;W;i;0b;<the live tables>]`; empty the live tables; `.wdb.W:i`.
4. `.wdb.i.idbSync(`.idb.load; date; i)`, trapped: an IDB that is down is a warning; it loads on start.
5. `(`.u.wdb.flushed; epoch; date; i)`.

The IDB is loaded before the shed is relayed, so a row may be in both tiers for the length of the relay and is never in neither (F10).

`.wdb.commitPart[date;lo;hi;final;data]`:
1. Re-read `.saver`; if its `instance` is not this process's, `.ra.fatal` (it was replaced).
2. Build `<IDB_DIR>/wip/<op>/<name>/<table>/` for every table with rows, `.Q.en[hdb]`. Time it into `wdb_enum_ms`.
3. `.wdb.i.fault`beforeRename`; `mkdir -p stage/<date>`; `\r wip/<op>/<name> stage/<date>/<name>`; `.wdb.i.fault`afterRename`; remove `wip/<op>`.

A failed write (disk full) leaves `wip/` debris and the rows in memory; the next cut covers the wider range and the unconfirmed cut is superseded on the RDBs.

### 8.5 The seal

The final partition `<seq>_<W>_<n>_end` is one rename that commits the tail and the fact that the day is complete on disk. It replaces `.final-flushed` and its "death between the mark and the write loses the tail" case (`rdb-writedown.q:46-49,236`).

### 8.6 Recovering a day the WDB did not close

`.wdb.recoverDay[d]`. It accumulates into its own dictionary (as `.rdb.i.tailAcc` does today, `rdb-writedown.q:265-274`) and never touches the live tables.

| State of `d` | Action |
|---|---|
| sealed | no replay; `.wdb.mergeDay[d;1b;""]` |
| not sealed, log present | `n:-11!(-2;f)`. A list (corrupt tail) means replay the valid prefix and close `complete=0 reason=corrupt-log`. `W>n`: refuse, error, `wdb_ahead` 1, the day stays unclosed until `.wdb.resetDay[d]`. Else replay messages `W .. n-1` with the counting `upd`, a partition per `WDB_REPLAY_CHUNK_ROWS`, then the `_end` partition, then `.wdb.mergeDay[d;1b;""]` |
| not sealed, log missing, with a log expected | D5: `.wdb.mergeDay[d;0b;"missing-log"]` over what is staged |
| not sealed, `-noPersist` | `.wdb.mergeDay[d;0b;"no-log"]` over what is staged |

An empty log gives an empty `_end` partition and a `complete=1` record with no rows. A long outage is the same loop, one date at a time, so a day with nothing flushed is never held whole in memory beyond one chunk.

Retry: when registered and idle, the timer re-runs the recovery of any unclosed past date every 300 s (a merge that failed on a full disk).

### 8.7 Double WDB

1. The TP refuses a second registration while the first is heard (6.2).
2. A replaced WDB stops at its next commit (`.saver`).
3. The merge refuses a date whose partitions are not contiguous.

A lost host leaves a stale `.saver`; the next WDB registers above its epoch and overwrites it. An operator never has to clear it. A half-open handle after a power loss is evicted by the next registration once the silence limit passes.

### 8.8 `-noPersist` (D3)

- Flush and merge run (today both are skipped, `rdb-writedown.q:181,215`). With the component attached `-noPersist` now means "no TP log", not "nothing on disk". `comp_intraday_writedown_env` prints one line saying so when `REALTIME_PERSIST=0`.
- A WDB crash loses the rows since its last committed cut. Rows that arrive while it is down are lost from disk, and from the `rdb` tier at the first cut after it returns. The window is one flush interval plus the downtime. Accepted.
- Indices are a monotone label, not a log offset. A gap in the names is recorded, not refused: the day closes `complete=0 reason=gap`. With no gap it closes `complete=1`.
- Query RDBs clear at end of day (`rdb.q:353`); there is no hold.

### 8.9 The HDB reload list (F6)

- `.wdb.hdbs` starts from `-hdbHost`/`-hdbPort`. The hook passes `${RDB_HDB_PORTS:-$HDB_PORT}`, the list query-scaling builds from the topology record (`query-scaling/scripts/hooks.sh:40`), so a WDB restarted by `monitor.sh` or `restart.sh` gets every worker HDB.
- `.wdb.addHdb[host;port]`: sync, returns `` `ok `` or `` `exists ``, strings or symbols accepted, as `.rdb.addHdb` (`rdb.q:198-206`).
- `.wdb.reloadHdbs[]`: for each, `.tls.dial`, `"system \"l .\""`, trapped with a warning and `wdb_hdb_reload_failures_total`. The message is the one the RDB sends today (`rdb-writedown.q:224`), so the HDB-side behaviour does not change.

### 8.10 Metrics

`wdb_registered`, `wdb_epoch`, `wdb_state` (0 idle, 1 recovering, 2 merging), `wdb_watermark_index`, `wdb_int_partitions`, `wdb_rows_in_memory`, `wdb_last_flush_age_seconds`, `wdb_enum_ms`, `wdb_unclosed_days`, `wdb_incomplete_days`, `wdb_ahead`, `wdb_eod_failed`, `wdb_hdb_reload_failures_total`, `wdb_flush_interval_minutes`.

## 9. The IDB (`idb.q`, WDB agent)

It serves `<IDB_DIR>/stage/<.idb.date>/` and nothing else.

| Function | Behaviour |
|---|---|
| `.idb.setDate[d]` | `d<=.idb.date`: nothing. Else `.idb.date:d`, empty the tables, forget the loaded names |
| `.idb.load[d;hi]` | `d>.idb.date`: `.idb.setDate d` first. `d<.idb.date`: return `` `stale ``. Refresh `sym`; load, in `seq` order, the partitions of `d` not yet loaded whose `hi<=hi`; append; `` `g#sym ``. A loaded name that has gone means a full reload of the date. Returns `` `ok `` |
| `.idb.reload[]` | operator: `.idb.load[.idb.date; 0W]` |

- Cold start: `.idb.date` is the newest date under `stage/` that is not sealed; if the newest is sealed, the day after it; `.z.D` when there is none. Then `.idb.load[.idb.date;0W]`.
- A failed `sym` read (`idb.q:40` swallows it today) keeps the previous tables, logs an error and sets `idb_sym_stale` 1.
- Names under `wip/`, and names that do not parse, are never read.
- Metrics: `idb_date` (days since 2000.01.01), `idb_int_partitions`, `idb_rows{table}`, `idb_sym_stale`.

Consequence of D6, stated once: from midnight until the WDB has merged the closing day and the HDBs have reloaded, that day's rows are in no query tier. With a healthy WDB that is the length of the merge; with the WDB down it lasts until it returns. The closed day is never served undated beside the new day, which is what happens today.

## 10. End of day, in order

At midnight (or `.u.endofday[]`) the TP runs 6.4, then rotates its log.

On each query RDB, at `(`.u.endAs; d; 0b)`: hold the tail under `d`, cap it, advance `.rdb.tpDate`, empty the cut table, tell the IDB `d+1`.

On the WDB, at `(`.wdb.end; d; n)`:
1. `(`.idb.setDate; d+1)`, sync.
2. `.wdb.commitPart[d;W;n;1b;<live tables>]` (the seal); empty the live tables; `.wdb.date:d+1; .wdb.W:0`. New-day messages queue behind the merge, as they do today.
3. Beat `` `merging ``.
4. Contiguity. Not contiguous with a log: error, `wdb_eod_failed` 1, `eodAck` with `ok=0b`, the day stays unclosed. (Under `-noPersist`: carry on, `complete=0 reason=gap`.)
5. `staged:.part.begin[hdb;d]`. For each table of `.wdb.tables` with rows in any partition: raze its partitions in `seq` order, `` `sym xasc ``, `` `p# ``, `set` under `staged`; `.wdb.i.fault`midMerge:<table>`; `.part.touch`; beat. A table with no rows is not written (the fill stubs it).
6. `.part.end[hdb;d;staged;meta]`: the whole date in one rename when the date directory is new, else per table; then the stub fill.
7. `.part.close[hdb;d;info]`. `.wdb.i.fault`afterClose`.
8. `.wdb.reloadHdbs[]`.
9. Remove `<IDB_DIR>/stage/<d>` (kept when `complete=0`, so `.wdb.closeDay` can run again once the log is back).
10. `.wdb.i.fault`beforeAck`; `(`.u.wdb.eodAck; epoch; d; complete; info)`.
11. The TP relays `(`.u.eodConfirmed; d)`; the RDBs release the hold. State `idle`; a mark goes out for the new day.

A `complete=0` day sends `ok=0b`: the holds are not released by the code. They wait for the cap or for `.u.wdb.resolve[d]`.

## 11. Restart paths

| Event | What happens |
|---|---|
| WDB restart mid-day | 8.3: `W` from the names, replay from `W`, register (the TP relays the shed for `W`), mark at once |
| WDB restart after it missed one or more ends of day | 8.3 step 5: each unclosed date, oldest first, from its own log; then today |
| WDB restart after it closed a day but before the ack | the date is in `spec`closed`; the TP relays the confirmation (F8). Leftover staging is deleted and the HDBs reloaded (8.3 step 6) |
| TP restart mid-day | `.u.i` and the date come back from the log (`tick.q:48,66`). WDB and RDBs reconnect; the WDB replays from `W`; an RDB that connects before the WDB reads `W` from the staging names (7.2) |
| TP restart while a day is unacked | nothing is lost: the state is on disk. `unacked` restarts empty; the WDB's `closed` list releases the holds |
| Query RDB restart | counting replay from `W`; pending cuts re-recorded; holds are gone with the process (they were a copy) |
| IDB restart | cold start (section 9). During a WDB recovery replay it may load chunks the RDBs have not shed yet, a double count until the first cut after the recovery |
| HDB restart | loads the disk; `stage$` and `closed$` are skipped |
| Whole stack restart | as the WDB and RDB rows above |
| `scale.sh up` | the new `HDB_i` is added with `.wdb.addHdb` (14.3) |
| First start after the upgrade | 5.6 |

## 12. Failure matrix

| Failure | Outcome | Data |
|---|---|---|
| WDB killed mid-day | restart path | none lost |
| Killed before the int-partition rename | `wip/` swept; rows return from the log | none lost, none duplicated |
| Killed after the rename, before `flushed` | `W` already covers them; registration relays the shed | none lost, none duplicated |
| Killed before the seal | not sealed: replay `W .. n-1` from the log, seal | none lost |
| Killed mid-merge | sealed: merge again; per-table commits are idempotent; the build is swept | none lost |
| Killed after the closure record | staging deleted, HDBs reloaded, confirmation relayed at registration | none lost |
| Down at one or several ends of day | each day recovered from its log on return, on a core TP or a fencing one | none lost |
| Closed day, log missing (D5) | staged rows merged, `complete=0 reason=missing-log`, `ok=0b`, `wdb_incomplete_days`, holds kept | the un-flushed tail is lost unless still held |
| Closed day, log corrupt | valid prefix replayed, `complete=0 reason=corrupt-log` | the tail past the corruption |
| `W` beyond the TP's index (truncated log, or a message published but not logged before a TP kill) | `'wdb-ahead`: no flush, error, metric; operator runs `.wdb.resetDay[d]` | none silently skipped |
| Second WDB started | refused; a replaced one stops at `.saver`; non-contiguous staging is not merged | none |
| Disk full at a flush | rows stay in memory, next cut retries | none |
| Disk full at the merge | day stays unclosed, retried every 300 s | none |
| IDB down | `.idb.load` warns; rows stay visible on the RDBs only until shed, then on neither tier until the IDB starts | none lost, a visibility gap |
| HDB down at end of day | reload fails with a warning and a metric; the HDB loads the date on start | none |
| Long WDB outage | query RDB memory unbounded; recovery in chunks on return | none (with logs kept: 14.4) |
| Hold over the cap | oldest held rows shed, error and metric | none while the log exists |
| `-noPersist`, WDB crash or outage | 8.8 | one flush interval plus the downtime |
| Batch load onto the current or closing day of a table it does not own | refused before reading the file | none |
| Writer killed mid-build | `stage$/<op>` swept; the live path was never touched | none |

## 13. Settings

| Setting | Default | Read by | Exported in | Meaning |
|---|---|---|---|---|
| `IDB_DIR` | `$RA_HOME/app/idb` | hooks | intraday-writedown `component.env` | staging root |
| `IDB_PORT` | 5015 | hooks | same | the IDB |
| `WDB_PORT` | 5017 | hooks | same | the WDB (health, metrics, `.wdb.addHdb`); the port `CHAINED_RDB_PORT` had |
| `FLUSH_INTV_MIN` | 5 | `wdb.q` | same | minutes between marks |
| `RDB_EOD_HOLD_MAX_MB` | 1024 | `rdb-query.q` | same | cap on the held tails of one query RDB, MB; 0 holds nothing |
| `WDB_SAVER_TIMEOUT_MS` | 30000 | `tp-ext.q`, `wdb.q` | same | silence after which an idle saver may be replaced; the WDB beats at a third of it |
| `WDB_SAVER_BUSY_TIMEOUT_MS` | 1800000 | `tp-ext.q` | same | the same limit while the saver reports merging or recovering; it beats between tables and chunks |
| `WDB_REPLAY_CHUNK_ROWS` | 1000000 | `wdb.q` | same | rows in memory before a recovery replay commits a partition |
| `WDB_CLOSED_REPORT_DAYS` | 10 | `wdb.q` | not exported (code default) | how many days of closed dates a registration reports |
| `WDB_FAULT` | unset | `wdb.q` | never | test fault points |
| `PART_STAGE_MAX_AGE_HOURS` | 24 | `part.q` | `samples/env/core.env` | age at which an abandoned build is swept |
| `RDB_EOD_ACK_TIMEOUT_MS` | 300000 | existing | existing | also the quiet period for an unacked day on the TP |
| `CHAINED_RDB_PORT` | removed | | | no alias, no warning |

Each reader also carries the default in code, so a process started by hand behaves the same. `.comp.env` of intraday-writedown: `` `IDB_DIR`IDB_PORT`WDB_PORT`FLUSH_INTV_MIN`RDB_EOD_HOLD_MAX_MB`WDB_SAVER_TIMEOUT_MS`WDB_SAVER_BUSY_TIMEOUT_MS`WDB_REPLAY_CHUNK_ROWS ``.

## 14. Launcher and scripts

### 14.1 `components/intraday-writedown/scripts/hooks.sh` (WDB agent)

- `env`: `export RDB_ROLE=query`; no `GW_RDB_PORT`; `ra_add_ext ALL catalog-ext.q`, `TP tp-ext.q`, `RDB rdb-query.q`, `GW gw-ext.q`; the `-noPersist` line (8.8).
- `core_args`: `RDB)` `-idbDir $IDB_DIR -idbPort $IDB_PORT`; `RDB_[0-9]*)` the same plus `-ext $RA_HOME/$IW_DIR/src/rdb-query.q`; `GW)` and `QP_[0-9]*)` `-idbPort $IDB_PORT` as now.
- `pre_core`: `ra_ensure_dirs "$IDB_DIR"`, start IDB.
- `start`: start WDB with the command line of 8.1, `$PERSIST_FLAG` included.
- `processes`: `IDB WDB`; `port`, `owns`, `restart` for both.
- A comment block above `start`: "Supervision. Nothing here restarts a dead WDB. `core/scripts/monitor.sh` relaunches dead processes through `owns`/`restart` when it is run, by hand or from cron (`monitor.sh:64-83`). Unattended restart on bare metal depends on the systemd units of the later MR. `wdb.q` recovers its own state whenever it starts."

`component.q`: `.comp.processes:`IDB`WDB; .comp.overrides:`symbol$(); .comp.extends:`TP`RDB`GW; .comp.version:"0.4.0"; .comp.core:"1.5.0";` plus the two fields of 5.2 and `.comp.env` of section 13.

### 14.2 Supervision (D1)

Verified: `monitor.sh` does relaunch a dead component process (`monitor.sh:64-83`, through `comp_<n>_owns` and `comp_<n>_restart`), and `restart.sh` uses the same hooks (`restart.sh:47-54`). It only runs when someone or cron runs it. Nothing is built here. The same note goes in the component README and in the text handed to the delegating session for `OPERATIONS.md`.

### 14.3 query-scaling scripts (WDB agent)

- `scale.sh` `register_hdb` (`:61-68`): when ` intraday-writedown ` is in `$RA_COMPONENTS`, the target is `WDB` on `$WDB_PORT` with `-fn .wdb.addHdb`; otherwise `RDB` on `$RDB_PORT` as now. The messages say "the saver".
- `utils/add-hdb-peer.q`: a new `-fn` argument, default `.rdb.addHdb`; `-leaderPort`/`-leaderHost` keep their names.
- `hooks.sh`: `RDB_HDB_PORTS` unchanged; a header line that the WDB reads it when attached. `component.q`: `.comp.core:"1.5.0"`, `.comp.version:"0.3.0"`, the two fields.

### 14.4 `core/scripts` (PROTO)

- `ra_ensure_dirs` / `ra_ensure_sym`: already in the working tree; it matches the settled recipe. No further change.
- `rotate-logs.sh` `cleanup_tplogs` (`:45-57`): when `"$HDB_DIR/closed\$"` exists, a log older than the cutoff is deleted only if `"$HDB_DIR/closed\$/<date>"` contains the line `complete=1`. Logs kept for that reason are listed with a warning. `--force` restores deletion by date alone. When the directory does not exist (a stack that has not run 1.5 yet), behaviour is today's.
- `core/VERSION`: `1.5.0`. `core.env`: `PART_STAGE_MAX_AGE_HOURS`.

## 15. The sym file

- One shared `<HDB_DIR>/sym`, plain `.Q.en`; q locks it on every extend. No owner process.
- Created once: `ra_ensure_sym` on every launch path, `ensure-sym.sh` in the containers, `.part.ensureSym` in every writer process.
- Enumerate before the rename that publishes; reload readers after it. The WDB does both (8.4, section 10).
- The IDB does not swallow a failed sym read (section 9).
- `.aiu.i.enSafe` enumerates against AIUROOT, outside the HDB root (critique section 2); nothing to do while AIUROOT stays there.

## 16. Tests, per file

Unit runner: `q tests/unit/run-unit.q -q` (it discovers `*-test.q` under `tests/unit/` and `components/*/tests/unit/`), and `python3 -m unittest discover -s tests`. Other agents' suites will be red in passing; say so, do not fix their files.

**PROTO**
- `tests/unit/part-test.q`: `\l` skips `stage$` holding a junk file and a truncated column, and `closed$` holding text (the assertion that catches a q build where the `$` rule differs); `.part.ensureSym` writes the eight bytes, is idempotent, signals on a zero-byte file; `begin`/`end` onto a missing date (one rename, stubs included), onto a missing table, over a stub, over the owner's own directory, over another role's marker (refused), over a delegate's directory (skipped, then replaced with `force`); a staged table without `.d` is refused; `.part.check` for owner, delegate on a closed date, delegate on an open date by each of the three rules, a role that owns nothing; closure record written, read, `complete=0` replaced, `complete=1` not replaced; `.part.migrate`: dates with an HDB directory closed, a `stale-<d>` date and the `.today-date` date left unclosed, legacy staging moved, second run a no-op; the sweep keeps a live same-host build, removes a dead one and an old one; stubs carry `.stub`.
- `tests/unit/part-race-test.q`, `rdb-partition-fill-test.q`: updated for `stage$` and the markers.
- `tests/unit/rdb-eod-test.q`: the save goes through `begin`/`end`, writes `.owner` and the closure record, an empty table is not written over an existing partition, role `rdb` owning nothing writes nothing; the handshake stores a sixth element and tolerates a TP without `.u.subInfo`.
- `tests/unit/wdb-tp-test.q` (loads `tp-ext.q` with `.u` stubbed): exclusive registration, refusal text, eviction of a silent idle saver, no eviction of a silent merging saver inside the busy limit; epoch above `lastEpoch`; `'wdb-ahead` for `W>.u.i` and for a future staged date; the `-noPersist` counter raised to `W`; cut to readers and saver at one index, readers first; `flushed` relays the shed and prunes `pending`; a mark or `flushed` from a stale epoch or a foreign handle ignored; `reg` relays `.u.eodConfirmed` for each closed date; `.u.subInfo` registers the reader and returns the six keys; `.u.end` sends `.u.endAs[d;0b]` to RDBs, `.wdb.end[d;n]` to the saver, `.u.end` to the rest, and one failing handle does not stop the others; `eodAck` ok and not ok; the close hook; `.u.regShed` and `.u.broadcastWatermark` no longer exist; the variant A and B counters.
- `tests/unit/wdb-rdb-query-test.q`: shed by recorded counts across two tables; two cuts, the second confirmed first; a later cut's counts reduced after a shed; unknown cut below and above the shed point; shed for another date ignored; counting replay skips below `W` and records a pending cut at the right message; `W` from the staging names when the TP has none; desync when `W` exceeds the log count; the cut table emptied at end of day; hold cap: under, whole oldest day shed, single day trimmed from the head, cap 0; holds released from `closed`; pinned priority fatal; `.rdb.eod` refuses; the IDB is told the date at end of day and after a replay.
- `components/query-scaling/tests/unit/failover-test.q`: with `.u.eodOwner` `` `saver `` nothing is elected, promoted or demoted, `.u.end` delegates in both load orders, the three metrics are gated; without the flag every existing assertion holds.
- `tests/test_launcher.py`: the expected process set with the component is `IDB WDB`; the rotation guard (kept without `complete=1`, deleted with it, `--force`, no `closed$` directory).

**WDB**
- `components/intraday-writedown/tests/unit/wdb-test.q` (replaces `writedown-test.q`): name build and parse, ordering with 12 and with 120 partitions; W, sealed, contiguous; a cut writes everything in memory whatever the row times (the out-of-order case that loses a row today); cut with no rows; kill points before and after the rename give no duplicate and no loss on restart; replay skips by index and chunks; the seal with and without rows; recovery of a sealed day, an unsealed day, an empty day, two missed days in order; missing log gives `complete=0` and `ok=0b`; corrupt log; `W` beyond the log count refused and `.wdb.resetDay`; merge order and `` `p# ``; whole-date rename against per-table commit; idempotent re-merge; a delegate's table skipped and listed; staging kept on `complete=0`, deleted on `complete=1`; the `.saver` fence; non-contiguous staging refused; `-noPersist`: flush writes, disconnect commits, gap gives `complete=0`; `.wdb.addHdb`; reload list from the command line; a failed HDB reload is a warning; migration called once.
- `tests/unit/idb-test.q` (new, in the component): date selection on a cold start; `setDate` monotonic; incremental load, bound by `hi`; full reload when a name disappears; `wip/` and malformed names ignored; a failed sym read keeps the tables.
- `tests/unit/catalog-ext-test.q`: the claim; `tests/unit/eod-fill-test.q`: on `.part.fill`.
- `tests/e2e-test.q`, `tests/run_e2e.py`: process set, `rdb`+`idb` counts each row once through several flushes, a forced end of day lands the day in the HDB with a `complete=1` record and an empty `idb`, the WDB killed and restarted mid-day, the WDB down across a forced end of day.
- `components/query-scaling/tests/composition-test.q`, `run_composition_e2e.py`: replicas shed on cuts; `scale.sh up` then a forced end of day and the new `HDB_i` sees the date; `tp_leader_present` 1 with a saver.

**OWN**
- `tests/unit/catalog-test.q`: defaults, a claim, two claims on one table fatal with both names, unknown selector, `rest`, `.catalog.owner`/`.catalog.owned`. `catalog-gen-test.q`: the generated comment block.
- `tests/unit/manifests-test.q`, `tests/test_components.py`: twelve fields and the rules of 5.2.
- batch-ingest unit and e2e: refused on the current day and on a closing day with a log and no record; delegate on a closed and on a historical date writes `delegate=1`; own table on any date; append copies then commits; a kill mid-load leaves the live partition untouched; no `.Q.chk`.
- doc-ingest: the claim loads in every process; first write of a date is a rename, later writes append; dual-mode: `enrich-load.q` checks before both writes and is refused on an open date of a table `ingest` owns.

**Regression agent, after all three hand back** (not claimed by the developers): the e2e harness of every touched component, the combination sweep, the oracle with `--with-mcp`, and the live kill matrix: every row of section 12 with `WDB_FAULT`, on a core TP and with query-scaling, each again under `-noPersist`, plus a fresh-HDB start with WDB, INGEST and two batch loads together. Oracle for those: HDB rows per table equal the rows in that day's TP log, and the gateway `all` tier counts every row once outside the two stated windows.

## 17. Sequencing

- All three start at once from this spec. The names in sections 4 to 9 are the contract.
- PROTO lands `core/utils/part.q` and the `main.q` load line first; WDB and OWN code against the signatures of 5.3 until it is there.
- OWN lands `.catalog.claim` / `.catalog.owner` / `.catalog.owned` first; `part.q` and `wdb.q` call them.
- The WDB agent's `hooks.sh` names `tp-ext.q` and `rdb-query.q`; PROTO does the `git mv` early.
- The WDB agent removes `rdb-writedown.q` once `wdb-test.q` passes; PROTO removes nothing else.
- e2e and the kill matrix wait for all three hand-backs.

## 18. Versions and text for other owners

- Core 1.5.0: `part.q` extended, `.u.eodOwner`, the handshake's sixth element, `.catalog.owners`, the RDB save built aside. intraday-writedown 0.4.0, query-scaling 0.3.0, batch-ingest, doc-ingest and dual-mode 0.2.0, each with `.comp.core:"1.5.0"`. The launcher compares only the major (`launch.sh:169`).
- For the delegating session's documents: the process table of section 2; the D6 consequence (section 9); the supervision note (14.2); `tp_leader_present` and `rdb_leader` under a saver (6.5); the rotation guard and `--force` (14.4); `.wdb.resetDay`, `.wdb.closeDay`, `.u.wdb.evict`, `.u.wdb.resolve`; the upgrade step (5.6); the `-noPersist` change (8.8).

## 19. Unverified, and risks

- **Linux.** The `$`-suffix rule, `\r` semantics, `ln` and the dot-directory behaviour were probed on macOS/APFS only. `part-test.q` asserts the `$` rule, so the Linux run fails loudly if it differs. NFS and segmented roots are untested; the WDB refuses `par.txt`.
- **Not run:** the unit layer, `python3 -m unittest`, any e2e, any stack. This task changed no file.
- **The working-tree `part.q` builds under `<root>/.stub`**, which `\l` loads (section 0). Until PROTO moves it to `stage$`, an HDB reload that lands during a stub build can fail.
- **Two renames to replace an existing table directory** leave it missing for microseconds; an HDB reload in that gap errors on that table until the next reload.
- **The merge holds a whole table in memory** (as today). An on-disk merge is a follow-up.
- **A long merge blocks the WDB**; the TP buffers the new day for it (as today).
- **Query RDB memory is unbounded while the WDB is down** intraday; only the end-of-day hold is capped.
- **IDB restart during a WDB recovery replay** double counts until the next cut.
- **A core RDB without the component still loses a day it was down for**; the log is then kept by the rotation guard and the date stays open to the batch delegate rule. Not in this batch.
- **k8s mounts** for `components/deploy/**`: WDB needs HDB rw, IDB rw, TP log ro; IDB needs IDB ro and HDB ro; each query RDB needs IDB ro.
- **The launcher refuses nothing for two owners**; every q process dies at validation instead.
- Line numbers for `batch.q:270,457-470,529,534` are taken from the critique, which checked them; I read the code but not with numbers.

## Hand-back (AGENT.md section 6)

- **Files changed:** none. `git status` shows only other agents' uncommitted work and the untracked reports.
- **Design notes and deviations from v1:**
  - closure records and build-aside live in `closed$` and `stage$`, not dot-directories, after probing how `\l` treats them;
  - the hold starts from `.u.endAs[d;0b]` sent by the component's `.u.end`, so `rdb.q` needs no new hold entry point;
  - the cap sits in `rdb-query.q`, not `rdb.q`;
  - the day's final partition carries `_end` and the message count, sent by the TP in `.wdb.end[d;n]`;
  - every query RDB tells the IDB the date, so D6 holds when the WDB is down;
  - legacy directories need no marker and no row read;
  - the core RDB's save moves to build-aside (F13);
  - `.u.regShed` and `.u.broadcastWatermark` are deleted rather than made no-ops;
  - one setting was added beyond the brief, `WDB_SAVER_BUSY_TIMEOUT_MS`;
  - `core/utils/part.q` is assigned to PROTO, by the brief's "any core/utils seam".
- **Tests run:** scratch probes only (section 0). No repo suite.
- **Unverified:** section 19.
- **Follow-ups:** on-disk merge; INGEST's in-place append still visible mid-write; launcher minor-version check and an ownership preflight; recovery of a missed day by a core RDB; the k8s mounts.
