# Intraday writedown

Flushes today's data to disk every few minutes from a dedicated writer, so the realtime
database holds only the rows not yet flushed and never does the end-of-day save.

## Value to the system

In the core, one RDB ingests, serves queries and writes the whole day at midnight. Its memory
grows all day, every query competes with ingest, and a day the RDB was down for at midnight is
not saved.

With this component attached:

- **One saver, outside the query path.** The WDB (writedown database) is the only process that
  writes the persisted tables. It serves no queries. The core RDB keeps serving the `rdb` tier
  and never touches disk.
- **Bounded RDB memory.** Every query RDB drops the rows the WDB has flushed, so it holds at
  most one flush interval of data while the WDB is healthy.
- **The WDB rebuilds what it missed.** On every start it finds the days it did not close, from
  disk alone, and rebuilds them from their tickerplant logs. A WDB crash mid-day, a crash
  mid-merge and a WDB that was down across two ends of day all end with every row in the HDB
  once.
- **Each day has a closure record.** `<HDB_DIR>/closed$/<date>` says whether the day was saved
  and whether it is complete. Log rotation, the batch loader and the recovery all key on it.

Costs: two more processes, a three-tier query model (`rdb` holds the un-flushed rows, "all of
today" is `rdb` + `idb`), continuous disk I/O, and a window after midnight in which the closed
day is in no query tier (see [The day roll](#the-day-roll)). Leave it off for a low-volume
demo whose overnight save fits the window.

## What it adds

| | Core alone | With intraday-writedown |
| --- | --- | --- |
| Processes | 6 (TP, RDB, HDB, FH, RTE, GW) | 8: + **IDB**, **WDB**; the RDB runs in the `query` role |
| Query tiers | `rdb`, `hdb` | `rdb` (un-flushed rows), **`idb`** (flushed today), `hdb` |
| Who saves | the leader RDB, at end of day | the WDB: every `FLUSH_INTV_MIN` minutes, and the merge at end of day |
| Table ownership | role `rdb` owns the persisted tables | role `wdb` owns them; `rdb` owns nothing |
| Runtime directories | `app/tplogs`, `app/hdb`, `app/proclogs` | + `app/idb/stage/<date>/<int-partition>/<table>/`, `app/idb/wip/`, `app/idb/.saver` |

| Process | File | Port | Role |
| --- | --- | --- | --- |
| TP | `core/src/tick.q` + `src/tp-ext.q` | `TICK_PORT` | saver registry, cut relay, confirmation relay |
| RDB | `core/src/rdb.q -role query` + `src/rdb-query.q` | `RDB_PORT` | serves `rdb`; holds only un-flushed rows; never saves |
| WDB | `src/wdb.q` | `WDB_PORT` (5017) | the only saver: flushes, merges, recovers |
| IDB | `src/idb.q` | `IDB_PORT` (5015) | serves the current day's flushed rows on `idb` |

## Settings

| Setting | Default | Meaning |
| --- | --- | --- |
| `IDB_DIR` | `$RA_HOME/app/idb` | staging root |
| `IDB_PORT` | 5015 | the IDB |
| `WDB_PORT` | 5017 | the WDB: health, metrics, `.wdb.status[]`, `.wdb.addHdb` |
| `FLUSH_INTV_MIN` | 5 | minutes between flushes |
| `RDB_EOD_HOLD_MAX_MB` | 1024 | cap on the closed-day rows one query RDB holds until the WDB confirms; 0 holds nothing |
| `WDB_SAVER_TIMEOUT_MS` | 30000 | silence after which the TP lets another WDB replace an idle one; the WDB beats at a third of it |
| `WDB_SAVER_BUSY_TIMEOUT_MS` | 1800000 | the same limit while the WDB reports merging or recovering |
| `WDB_REPLAY_CHUNK_ROWS` | 1000000 | rows a recovery replay holds before it commits an int-partition |
| `WDB_CLOSED_REPORT_DAYS` | 10 | days of closed dates a registration reports (not exported; code default) |
| `WDB_START_WAIT_S` | 30 | launcher only, with `REALTIME_PERSIST=0`: seconds `startup.sh` waits for the WDB to register before it starts the feed (not exported) |
| `PART_STAGE_MAX_AGE_HOURS` | 24 | a core setting: age at which an abandoned build under `<IDB_DIR>/wip/` or `<HDB_DIR>/stage$/` is swept |

The defaults of `RDB_EOD_HOLD_MAX_MB` and `WDB_SAVER_TIMEOUT_MS` are first values, not tuned
ones. Every reader carries the same default in code.

`CHAINED_RDB_PORT` no longer exists, with no alias and no warning. There is no chained RDB:
the GW's `rdb` tier is the core RDB on `RDB_PORT`, and the WDB took port 5017.

## How it attaches

Nothing in `core/` is edited. `scripts/hooks.sh`:

- sets `RDB_ROLE=query` and attaches `src/rdb-query.q` to the RDB (sheds on cuts, refuses to
  save, caps the end-of-day hold);
- attaches `src/tp-ext.q` to the TP (`.u.eodOwner` becomes `saver`; `.u.wdb.*`);
- attaches `src/gw-ext.q` to the GW (`.kxgw.addTier[`idb; …]`);
- loads `src/catalog-ext.q` early in every process: the `idb` tier, placement of every
  persisted table on it, and `.catalog.claim[`wdb;`persisted;…]`;
- starts the **IDB** before the core and the **WDB** after it;
- with query-scaling attached, gives every QP worker `-idbPort` and every replica `RDB_i`
  `-idbDir`, `-idbPort` and `src/rdb-query.q`, and starts the WDB with `RDB_HDB_PORTS` as its
  reload list so it reaches every worker HDB.

```bash
./core/scripts/startup.sh -e .env -c intraday-writedown
./core/scripts/restart.sh WDB -e .env          # or IDB, RDB, ...
```

## Mechanics

### Flush

```
TP ──(sub)──> RDB   holds messages since the last confirmed cut      (serves `rdb`)
 │
 └──(sub)──> WDB ── cut i ──> <IDB_DIR>/stage/<date>/<seq>_<lo>_<hi>/ ──> IDB   (serves `idb`)
```

A flush is cut by message index, not by time. Every `FLUSH_INTV_MIN` minutes the WDB sends
the TP a mark. The TP answers with the index `i` its publish stream has reached, sent in that
stream to every query RDB and then to the WDB, so each of them has received exactly the
messages below `i`. The WDB writes everything it holds as one int-partition, tells the IDB to
load it, and reports the flush. The TP then tells the RDBs to drop those rows. A row can be on
both tiers for the length of that relay and is never on neither.

An int-partition is built under `<IDB_DIR>/wip/` and renamed into
`<IDB_DIR>/stage/<date>/`. Its name is `<seq>_<lo>_<hi>`: a ten-digit sequence number and the
half-open range of message indices it holds. The day's last partition ends in `_end`. The
names carry all the state there is:

- the watermark of a date is the largest `hi`;
- a date is sealed when it has an `_end` partition;
- a date is contiguous when the ranges follow one another from 0.

There is no watermark file. Partitions are ordered by the parsed sequence number, never by
name.

### End of day

At midnight (or `.u.endofday[]`) the TP sends each query RDB `(.u.endAs; d; 0b)` and the WDB
`(.wdb.end; d; n)`, where `n` is the day's message count. The WDB:

1. tells the IDB the new day;
2. commits the seal, `<seq>_<W>_<n>_end`, holding whatever was still in memory;
3. refuses a date whose partitions are not contiguous;
4. builds each table aside under `<HDB_DIR>/stage$/` (partitions razed in sequence order,
   sorted by `sym` with `` `p# ``) and commits the date with `.part.end`: one rename when the
   date is new, otherwise table by table, with stubs for the other partitioned tables;
5. writes the closure record, reloads every HDB on its list, deletes the day's staging;
6. acknowledges to the TP, which tells the RDBs to release the day.

A day with no rows in any table gets a closure record and no date directory.

Each RDB holds its un-flushed rows for the closed day until that confirmation
(`.rdb.held[date]`). The hold is capped at `RDB_EOD_HOLD_MAX_MB`, strictly: what is kept
measures at or below the cap. Over the cap the oldest held
rows are dropped with an error and counted in `rdb_eod_hold_shed_rows_total`. Nothing is lost
by that while the day's TP log exists, because the WDB rebuilds the day from the log.

### The day roll

The IDB serves the current day only. The WDB and every query RDB tell it the new date at end
of day, so it stops serving the closed day at once, even when the WDB is down. From then until
the WDB has merged the day and the HDBs have reloaded, the closed day's rows are in no query
tier. With a healthy WDB that is the length of the merge. With the WDB down it lasts until the
WDB returns.

An IDB that starts asks the TP for its date (`-tpPort`), so one restarted after a midnight the
WDB missed serves the new day, not the closed one (whose staging is not sealed yet). When the
TP is not up, as on a stack start, it reads the day from the staging and the first
`.idb.setDate` corrects it.

After each replay a query RDB also has the IDB load the int-partitions below its flush point.
That point is the larger of what the TP reports and what the staging names say, so a WDB that
died between committing a partition and reporting it leaves that partition's rows on the
`idb` tier once, not on both tiers and not on neither.

### Recovery

On every start and every reconnect the WDB, before it registers:

1. sweeps abandoned builds;
2. asks the TP for its date;
3. on its first connect after an upgrade, runs `.part.migrate`;
4. recovers each past date that has staging or a TP log and no closure record, oldest first.

| State of the date | What the WDB does |
| --- | --- |
| sealed | merges; no replay |
| not sealed, log present | replays messages `W .. n-1` of the log, seals, merges |
| not sealed, log missing | merges what is staged; the record says `complete=0 reason=missing-log` |
| log corrupt | replays the valid prefix; `complete=0 reason=corrupt-log` |
| log present but unreadable | leaves the day unclosed; retried every 300 s |
| staging beyond the log | refuses; the day stays unclosed until `.wdb.resetDay[date]` |

A date that stays unclosed after an attempt (a failed merge, an unreadable log, staging
beyond the log) is attempted again at most every 300 s, also when the WDB reconnects every
`TP_RECONNECT_MS` because its registration keeps being refused. `.wdb.resetDay[date]` and
`.wdb.closeDay[date]` are not held back by that interval, and a restart starts without it.

It then registers, replays the current day's log from its watermark and sends a mark. The
registration reports the dates the WDB has closed, and the TP relays the confirmation for
each. A WDB that died between the closure record and the acknowledgement, and a TP restarted
while a day was pending, both end with the RDB holds released.

A `complete=0` day is not acknowledged as saved and is not retried automatically. Its staging
is kept and the RDB holds stay until the cap or `.u.wdb.resolve[date]` on the TP. Once the log is back, `.wdb.closeDay[date]`
replays it and replaces the record with `complete=1`.

### One saver

- The TP refuses a second registration while the first WDB has been heard within its limit.
  Each registration gets an epoch above every earlier one.
- The WDB writes `<IDB_DIR>/.saver` when it registers and reads it before every commit. A WDB
  that finds another instance there stops.
- The merge refuses non-contiguous staging.

A stale `.saver` left by a lost host needs no clean-up. The next WDB registers above its
epoch and overwrites it.

### Without a TP log

With `REALTIME_PERSIST=0` the flush and the merge still run. The setting now means "no TP
log", not "nothing on disk". Rows that arrive while the WDB is down are lost: one flush
interval plus the downtime. The indices are then a counter. A gap in them is recorded, and the
day closes `complete=0 reason=gap`. A WDB that registers after the TP has already published
rows that day starts with a gap, and says so in a warning. To keep a normal start from
producing one, `startup.sh` starts the WDB right after the TP when `REALTIME_PERSIST=0` (the
component's `post_tp` hook) and waits up to `WDB_START_WAIT_S` seconds (30) for it to register
before it starts the RDB, the feed handler and the rest. With a TP log the WDB starts after
the core as before, since the log gives it whatever it missed. A publisher outside the
launcher that reaches the TP before the WDB still loses those rows. The same holds for the
`rdb` tier: a query RDB has no log to replay either, so rows published before it subscribed
are not on the `rdb` tier and first appear on the `idb` tier with the next flush. The query
RDBs clear at end of day instead of holding.

## Supervision

Nothing in this component restarts a dead WDB. `core/scripts/monitor.sh` relaunches dead
processes through the component's `owns` and `restart` hooks when it is run, by hand or from
cron. It is not a daemon. Unattended restart on bare metal depends on the systemd units of a
later change. `wdb.q` recovers its own state whenever it starts. The operator's view (the
end-of-day sequence, the recovery table, what to alert on) is in
[OPERATIONS.md](../../OPERATIONS.md#intraday-writedown-the-wdb).

## Operating it

| Call | Where | Use |
| --- | --- | --- |
| `.wdb.status[]` | WDB | registration, epoch, state, date, watermark, unclosed dates, reload list |
| `.wdb.closeDay[date]` | WDB | run the recovery again for a date that is unclosed or closed `complete=0` |
| `.wdb.resetDay[date]` | WDB | move the date's staging to `<IDB_DIR>/quarantine/` so it is rebuilt from the log |
| `.wdb.addHdb[host;port]` | WDB | add an HDB to the reload list (`scale.sh up` does this) |
| `.u.wdb.evict[]` | TP | drop the registered WDB so another may register |
| `.u.wdb.resolve[date]` | TP | release the RDB holds of a day the WDB cannot confirm |
| `.idb.reload[]` | IDB | load everything committed for the day served |

Metrics on the WDB: `wdb_registered`, `wdb_epoch`, `wdb_state`, `wdb_watermark_index`,
`wdb_int_partitions`, `wdb_rows_in_memory`, `wdb_last_flush_age_seconds`, `wdb_enum_ms`,
`wdb_unclosed_days`, `wdb_incomplete_days`, `wdb_ahead`, `wdb_eod_failed`,
`wdb_hdb_reload_failures_total`, `wdb_flush_interval_minutes`. On the IDB: `idb_date`,
`idb_int_partitions`, `idb_rows`, `idb_sym_stale`. The TP's `tp_wdb_flush_age_seconds` is the
alert for a WDB that is down: a query RDB's memory grows without bound until it returns.

## Upgrading from an earlier core

Two behaviours of the upgrade are worth knowing before the first start.

- **The migration closes older dates as complete.** On its first connect after the upgrade the
  WDB runs `.part.migrate`, which writes a closure record with `complete=1` for every HDB date
  before the TP's date, unless the old writedown left a marker saying otherwise. A date that
  was written only by the feed or the batch loader while the old core RDB was down at midnight
  (a retained log, no marker) is therefore closed as complete, its log becomes eligible for
  rotation, and the rows of that day that never reached the HDB cannot be rebuilt afterwards.
  Check such a day before the first WDB start if you may have one, and rebuild it from its log
  first.
- **The log-rotation guard starts with the first connect.** `rotate-logs.sh` keeps a log whose
  date has no closure record, but only once `<HDB_DIR>/closed$` exists, and the first WDB
  connect creates it. On a stack where the WDB has not connected since the upgrade, logs older
  than the keep window are deleted by date alone. Start the WDB, and let it connect, before the
  first rotation.

## Composed with

- **query-scaling**: the IDB is a third peer of every worker and every replica `RDB_i` runs
  `rdb-query.q`, so `all` through the router counts every row once. The TP is in saver mode:
  nobody is elected. `scale.sh up` adds the new `HDB_i` to the WDB's reload list.
- **batch-ingest**: the batch loader may write a table the WDB owns only for a closed date, as
  a delegate. The WDB never overwrites a delegate's directory.

## Trade-offs

- The merge holds one whole table in memory.
- A long merge blocks the WDB; the TP buffers the new day for it.
- A query RDB's memory is unbounded while the WDB is down during the day. Only the end-of-day
  hold is capped.
- An IDB restarted during a WDB recovery replay double counts until the next cut.
- A segmented HDB root (`par.txt`) is refused.

## Testing

```bash
python3 components/intraday-writedown/tests/run_e2e.py
python3 components/query-scaling/tests/run_composition_e2e.py
q tests/unit/run-unit.q -suite intraday-writedown -q
```

The e2e runs core + this component with `FLUSH_INTV_MIN=1` (about two minutes). Its oracle is
the TP log: `rdb` + `idb` equals the log through several flushes, after the WDB is killed and
restarted, and after an IDB and an RDB restart; a forced end of day leaves the HDB equal to
the log with a `complete=1` record; with the WDB down across a forced end of day nothing is
written, and `monitor.sh` relaunches it to rebuild the day. The composition run adds
query-scaling. The unit suites are `wdb-test` (names, cuts, kill points, recovery, the merge,
the fence, `-noPersist`), `idb-test`, `eod-fill-test` and `catalog-ext-test`.

## Diagram

![intraday-writedown](../../arch/intraday-writedown.drawio.png)

Generated from `arch/fragment.drawio` by `arch/compose.sh`.
