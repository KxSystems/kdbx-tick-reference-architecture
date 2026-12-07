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
| Runtime directories | `app/tplogs`, `app/hdb`, `app/proclogs` | + `app/idb/stage/<date>/<int-partition>/<table>/`, `app/idb/wip/`, `app/idb/.saver`, `app/hdb/lease$/wdb.<epoch>` |

| Process | File | Port | Role |
| --- | --- | --- | --- |
| TP | `core/src/tick.q` + `src/tp-ext.q` | `TICK_PORT` | saver registry (claim, registration), cut relay, confirmation relay |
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
| `WDB_SAVER_TIMEOUT_MS` | 30000 | silence after which the TP lets another WDB replace an idle one. The WDB beats and rewrites its lease at a third of it. It is also how long an idle holder's lease must stay unchanged before a WDB the TP cannot vouch for takes it over. A sixth of it (5 s) bounds the wait for the IDB to confirm a load, on the WDB and on every query RDB |
| `WDB_SAVER_BUSY_TIMEOUT_MS` | 1800000 | the same two limits while the WDB reports merging or recovering |
| `WDB_LEASE_SETTLE_MS` | 2000 | wait after the WDB takes the lease from a holder that may still be alive, before it touches anything (not exported; code default in `wdb.q`) |
| `WDB_REPLAY_CHUNK_ROWS` | 1000000 | rows a recovery replay holds before it commits an int-partition |
| `WDB_CLOSED_REPORT_DAYS` | 10 | days of closed dates a registration reports (not exported; code default) |
| `WDB_START_WAIT_S` | 30 | launcher only, with `REALTIME_PERSIST=0`: seconds `startup.sh` waits for the WDB to register before it starts the RDB and the feed (not exported) |
| `RDB_START_WAIT_S` | 30 | a core launcher setting, with `REALTIME_PERSIST=0`: seconds `startup.sh` waits for the core RDB to subscribe before it starts the feed (not exported) |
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
- starts the **IDB** before the core (`pre_core`) and the **WDB** after it (`start`). With
  `REALTIME_PERSIST=0` the WDB starts right after the TP instead (`post_tp`), see
  [Without a TP log](#without-a-tp-log);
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
messages below `i`. The WDB writes everything it holds as one int-partition and asks the IDB to
load it. When the IDB confirms, the WDB reports the flush and the TP tells the RDBs to drop
those rows. A row can be on both tiers for the length of that relay. It is on neither only
when the IDB does not answer in time (see [The IDB is never waited for](#the-idb-is-never-waited-for)).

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

After each replay a query RDB also asks the IDB to load the int-partitions below its flush
point. That point is the larger of what the TP reports and what the staging names say, so a
WDB that died between committing a partition and reporting it leaves that partition's rows on
the `idb` tier once. The RDB does not wait for the load.

### The IDB is never waited for

q has no client-side call timeout, so a synchronous call to a slow or hung IDB would stall the
caller for as long as the IDB takes. Neither the WDB nor a query RDB makes one. Each keeps one
connection to the IDB, opened with a timeout, and sends every message on it asynchronously.
A load is sent as `.idb.loadAck` (WDB) or `.idb.loadAckTo` (RDB) and the IDB confirms on the
same connection (`.wdb.idbAck`, `.rdb.idbAck`).

| | WDB | Query RDB |
| --- | --- | --- |
| Connect bound | a sixth of `WDB_SAVER_TIMEOUT_MS` (5 s) | 2 s; after a failed connect none is tried for 10 s |
| Load not confirmed within a sixth of `WDB_SAVER_TIMEOUT_MS` | the flush is reported to the TP without it, with a warning | a warning and `rdb_idb_load_late_total`; the RDB serves on |
| IDB unreachable | told the day and the watermark again once per `WDB_SAVER_TIMEOUT_MS` | told the day and the load again once per `WDB_SAVER_TIMEOUT_MS` (`rdb_idb_stale` is 1 meanwhile) |

The cost is a window in which rows are on no tier:

- **A flush the IDB has not confirmed in time.** The RDBs shed the rows and the IDB serves them
  only once it answers. The `idb` tier is not answering queries in that state anyway.
- **After an RDB replay.** Rows below the flush point that the IDB had not loaded yet are on no
  tier until it loads them, which takes milliseconds when the IDB is well. This arises only
  where the IDB did not already have them: a WDB that died between the rename of a partition
  and its load.

The RDB used to make this call synchronously inside its TP connect handshake, where a slow
load, or an IDB that hung after accepting the connection, stopped the `rdb` tier.

### Recovery

On every start and every reconnect the WDB:

1. sweeps abandoned builds;
2. takes the saver role and the lease (see [One saver](#one-saver)). Until both are held it
   recovers, merges and commits nothing;
3. on its first connect after an upgrade, runs `.part.migrate`;
4. recovers each past date that has staging or a TP log and no closure record, oldest first;
5. registers, which subscribes it.

The role is taken with a claim (`.u.wdb.claim`) that does not subscribe, so the day's messages
do not queue in the TP behind a long recovery. The claim returns the TP's date.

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

After registering it replays the current day's log from its watermark and sends a mark. The
registration reports the dates the WDB has closed, and the TP relays the confirmation for
each. A WDB that died between the closure record and the acknowledgement, and a TP restarted
while a day was pending, both end with the RDB holds released.

The TP does not relay a shed at registration (the WDB registers with `deferShed`). Once it is
registered and has replayed, the WDB hands everything staged for the day to the IDB and then
reports it flushed up to the staged watermark. That covers replay chunks, a flush that was
committed but not reported, and the partition a `-noPersist` WDB wrote when it lost the TP.
Such a shed names an index for which the RDB recorded no cut. The RDB then looks for a
contiguous chain of int-partition names from its shed point to that index and drops those
partitions' row counts from the head of each table. With no such chain (a gap, staging moved
aside) it drops nothing, counts the shed in `rdb_unknown_cuts_total`, and the rows go with the
next cut it knows.

A `complete=0` day is not acknowledged as saved and is not retried automatically. Its staging
is kept and the RDB holds stay until the cap or `.u.wdb.resolve[date]` on the TP. Once the log is back, `.wdb.closeDay[date]`
replays it and replaces the record with `complete=1`.

### One saver

A WDB holds the role in two places before it touches the staging or the HDB.

- **At the TP.** `.u.wdb.claim` is one synchronous call. The TP refuses a second WDB, on any
  host, while the first has been heard within its limit, and gives each claim an epoch above
  every earlier one. The TP keeps this in memory only: one that restarts has forgotten a saver
  that may still be merging.
- **On disk.** The saver lease is a file per generation, `<HDB_DIR>/lease$/wdb.<epoch>`, under
  the one directory every WDB that could write this HDB shares. A new generation is created
  with `ln`, so exactly one WDB gets it. The holder rewrites its own file with every beat,
  with every change of state, and from its timer at a third of `WDB_SAVER_TIMEOUT_MS` for as
  long as the process runs, with or without a TP.

After both, the WDB writes `<IDB_DIR>/.saver` with `state=claimed`, and again with
`state=registered` once it is subscribed. A process that never held the role commits and
merges nothing.

Before it claims, a WDB reads the lease and asks the TP where it stands (`.u.wdb.standing[]`).
While another WDB's lease may be live it claims nothing: no epoch is used and nothing on disk
is touched.

| Verdict | Condition | Wait |
| --- | --- | --- |
| `free` | no lease, or the holder wrote `state=released` on a clean exit (exit or SIGTERM) | none |
| `mine` | this process's own lease (a reconnect) | none |
| `dead` | the holder ran on this host and pid namespace and is positively gone (see [Dead needs evidence](#dead-needs-evidence)) | none |
| `forced` | the operator ran `.wdb.breakLease[]` | the settle wait |
| `vouched` | the TP handed that generation to that instance itself (`issued` in `.u.wdb.standing[]`), so it has not restarted since; the TP's own rule decides | the settle wait |
| `stale` | the lease text did not change while this WDB watched it for the holder's limit | 30 s for an idle holder, 30 minutes for one merging or recovering, then the settle wait |
| `wait` | none of the above | claims nothing; looks again at the next reconnect |

So a restart on the same host, a restart by the stack scripts, and any failover where the TP
stayed up are immediate. The timed wait applies when the TP restarted and the old holder ran
on another host or in another container, did not exit cleanly, and is dead or hung. If that
holder is known to be dead, `.wdb.breakLease[]` on the waiting WDB skips the wait.

Clocks are never compared across hosts. The holder increments a `seq` in the lease at each
rewrite, and a watcher judges liveness by whether the text changes on its own clock. The limit
is the one the holder wrote for its state.

The holder checks the lease before every step that changes a live path: the rename that
publishes an int-partition, each table placed in the HDB, the whole-date rename, the closure
record, and every removal of staging (`.part.guard` in `core/utils/part.q`). **A WDB that
finds a higher generation exits at once, mid-merge included.** The disk is then as a crash at
that point leaves it, which the new holder's recovery handles. This is what stops a saver that
hung, was replaced and then resumed. A holder that has no TP when it finds the higher
generation has nothing in flight: it gives the lease up and stays up as a standby. No file can
close the instant between a check and its rename, so a WDB that takes the lease from a holder
that may be alive waits `WDB_LEASE_SETTLE_MS` before it touches anything.

Two older guards remain. Before the claim, a WDB that finds a live `wdb.q` of another instance
on this host in `.saver` leaves the role to it. The merge refuses non-contiguous staging.

#### A live holder keeps its lease

A holder that is alive keeps rewriting its lease, so its lease is never `stale`. If the TP
cannot vouch for it either, the verdict stays `wait` for as long as that holder runs. This
happens when the TP restarted (or came back at another address) and the holder cannot reach
it: a network partition, or a holder still attached to the old address. **No timeout takes a
live holder's lease.** Only `.wdb.breakLease[]` on the waiting WDB does, or stopping the
holder (a clean stop releases the lease).

The reason is that a TP outage or a partition is not the holder's death. A takeover after 30 s
of TP silence would turn every such outage into a failover on shared storage, with the old
holder possibly in the middle of a merge. The settle wait covers one step in flight, not a
merge that keeps going.

The cost is that the role does not move by itself in this case. Until an operator acts, the
waiting WDB flushes nothing for the new TP and the query RDBs on it grow. With a TP log the
rows stay in the log and are replayed after the takeover. With `REALTIME_PERSIST=0` the rows
published meanwhile are lost.

The waiting WDB shows it in three places:

- **The log.** A warning at once and then once a minute: `The saver lease (generation N) is
  held by <instance> on <host> and that WDB is ALIVE: it rewrote its lease while this WDB
  watched`. It ends with the call to paste: `call .wdb.breakLease[] on THIS process (port P):
  q) h:hopen P; h".wdb.breakLease[]"`. A holder not yet seen rewriting gets the other
  message, `... claiming nothing. The lease is taken over when it has not changed for N ms`.
- **The status and the metric.** `.wdb.status[]` has `leaseWaiting` at `1b`, and
  `wdb_lease_waiting` is 1.
- **The lease file.** `seq` in `<HDB_DIR>/lease$/wdb.<epoch>` keeps rising.

After `.wdb.breakLease[]` the waiting WDB takes a higher generation at its next connect and
waits the settle time. The old holder finds the higher generation at its next check. It exits
if it holds the role at a TP, and stands down as a standby if it has none.

#### Dead needs evidence

A holder on this host is `dead` only on positive evidence:

- the kernel reports no such pid (`kill -0` fails with "No such process");
- `ps` shows that pid running something that is not a `wdb.q` (the pid was reused);
- the lease names this process's own pid, or the port this process listens on.

`kill -0` refused with "Operation not permitted" means the process exists and belongs to
another user, so it is alive. When neither answer is available (`ps` is absent or restricted,
as in a minimal image or under `hidepid`) the holder is **unknown, which is not dead**. Its
lease is then watched like one held on another host, and the log adds `its process cannot be
examined from here ... it is NOT taken for dead`. The same rule applies to the `.saver`
record: an unexaminable saver on record is left to the lease, and when there is no lease on
disk to judge by, the WDB claims nothing until `.wdb.breakLease[]`.

#### When the lease cannot be created

The lease needs a writable `<HDB_DIR>/lease$` on a filesystem with hard links. SMB and Azure
Files have none, nor do some FUSE mounts. A read-only mount or a missing permission fails the
same way. **None of these is "another WDB has it"**, and the WDB does not treat them as one.
There is no setting that saves without a lease.

- **At start.** `wdb.q` probes the directory (a temp file and a hard link, both removed) and
  exits with `wdb.q does not start: no saver lease can be created ...` and the OS's reason.
- **Before every claim.** The same probe runs first, so a root that cannot carry a lease costs
  no epoch at the TP. On a failure the WDB claims nothing and logs an error at once and then
  once a minute: `The saver lease cannot be created under <HDB_DIR>: <reason>. This is NOT
  another WDB holding it.` It tries again every `TP_RECONNECT_MS` and becomes the saver as
  soon as the directory can carry a lease. `.wdb.status[]` carries the reason in `leaseError`
  and `wdb_lease_error` is 1. With a TP log the rows wait in the log. With
  `REALTIME_PERSIST=0` the rows published meanwhile are lost.
- **While it holds the lease.** If the lease file is removed by hand, the holder takes the
  same generation again at its next check. If it cannot, the check fails and the step is not
  taken: `The saver lease of generation N is gone and cannot be written again`.

Stale `.saver` and lease files need no clean-up. The next holder prunes lower lease
generations and overwrites `.saver`.

A staging that is ahead of the TP log (`wdb-ahead`) is also found before the claim, so a WDB
in that state no longer takes a new epoch every `TP_RECONNECT_MS`. It claims only when a past
day is due for recovery.

### Without a TP log

With `REALTIME_PERSIST=0` the flush and the merge still run. The setting now means "no TP
log", not "nothing on disk". Rows that arrive while the WDB is down are lost: one flush
interval plus the downtime. The indices are then a counter. A gap in them is recorded, and the
day closes `complete=0 reason=gap`. A WDB that registers after the TP has already published
rows that day starts with a gap, and says so in a warning. To keep a normal start from
producing one, `startup.sh` starts the WDB right after the TP when `REALTIME_PERSIST=0` (the
component's `post_tp` hook) and waits up to `WDB_START_WAIT_S` seconds (30) for it to register
before it starts the RDB, the feed handler and the rest. The wait ends at `state=registered`,
not at the claim, so the feed does not start while the WDB is still recovering. With a TP log
the WDB starts after the core as before, since the log gives it whatever it missed. A
publisher outside the launcher that reaches the TP before the WDB still loses those rows.

The same holds for the `rdb` tier: a query RDB has no log to replay either, so rows published
before it subscribed are not on the `rdb` tier and first appear on the `idb` tier with the
next flush. `startup.sh` therefore also waits, up to `RDB_START_WAIT_S` seconds (30), for the
core RDB to subscribe before it starts the FH and the RTE (see `core/README.md`, Start). Two
cases are not covered: query-scaling's replica `RDB_i`, which start after the feed, and the
docker and Kubernetes packaging, where each container starts on its own. The query RDBs clear
at end of day instead of holding.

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
| `.wdb.status[]` | WDB | registration, role held, lease generation, `leaseWaiting`, `leaseError`, epoch, state, date, watermark, unclosed dates, reload list |
| `.wdb.closeDay[date]` | WDB | run the recovery again for a date that is unclosed or closed `complete=0` |
| `.wdb.resetDay[date]` | WDB | move the date's staging to `<IDB_DIR>/quarantine/` so it is rebuilt from the log. Refused on a WDB that is not the saver while another WDB is or may be (see below) |
| `.wdb.resetDayUnfenced[date]` | WDB | the same move with no check of who the saver is. Only for a root whose lease or `.saver` record is wrong and cannot be put right |
| `.wdb.addHdb[host;port]` | WDB | add an HDB to the reload list (`scale.sh up` does this) |
| `.wdb.breakLease[]` | WDB | on a WDB that is waiting for another's lease: take it at the next connect. For a holder known to be dead, or one that is alive but cut off from this TP and must hand over |
| `.u.wdb.evict[]` | TP | drop the registered WDB so another may register |
| `.u.wdb.resolve[date]` | TP | release the RDB holds of a day the WDB cannot confirm |
| `.idb.reload[]` | IDB | load everything committed for the day served |

`.wdb.resetDay` moves staging, and the staging belongs to the saver. It runs when this WDB
holds the lease, or when nobody else can be the saver: there is no lease on disk, the lease
was released, or its holder ran on this host and is positively gone, and the saver in `.saver`
is not alive on this host. That second case is the WDB refused with `wdb-ahead` before it has
claimed anything, which is what the call exists for. It also runs after `.wdb.breakLease[]` on
this process. Otherwise it signals `resetDay: refused, nothing moved (this WDB is not the
saver; the override is .wdb.resetDayUnfenced): <who>` and the error log carries the advice:
call it on the saver.

Metrics on the WDB: `wdb_registered`, `wdb_epoch`, `wdb_lease_generation`,
`wdb_lease_waiting`, `wdb_lease_error`, `wdb_state`, `wdb_watermark_index`,
`wdb_int_partitions`, `wdb_rows_in_memory`, `wdb_last_flush_age_seconds`, `wdb_enum_ms`,
`wdb_unclosed_days`, `wdb_incomplete_days`, `wdb_ahead`, `wdb_eod_failed`,
`wdb_hdb_reload_failures_total`, `wdb_flush_interval_minutes`. On the IDB: `idb_date`,
`idb_int_partitions`, `idb_rows`, `idb_sym_stale`. On a query RDB: `rdb_cut_pending`,
`rdb_shed_index`, `rdb_unknown_cuts_total` (sheds no recorded cut and no chain of partitions
covers), `rdb_idb_load_late_total`, `rdb_idb_stale`, `rdb_cut_desync`. The TP's
`tp_wdb_flush_age_seconds` is the alert for a WDB that is down: a query RDB's memory grows
without bound until it returns. `wdb_lease_waiting` at 1 is a WDB kept out by another's lease.
`wdb_lease_error` at 1 is a WDB that cannot create a lease under the HDB root.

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
- Rows can be on no tier while the IDB is slow or hung (see
  [The IDB is never waited for](#the-idb-is-never-waited-for)).
- After a TP restart, a WDB on another host or in another container waits 30 s (30 minutes if
  the old holder was merging or recovering) before it takes over from a holder that did not
  exit cleanly. Nothing is flushed meanwhile.
- A holder that is alive but cut off from a restarted TP keeps its lease until an operator
  calls `.wdb.breakLease[]` on the waiting WDB. The role does not move by itself (see
  [A live holder keeps its lease](#a-live-holder-keeps-its-lease)).
- A holder on this host whose pid cannot be examined is not taken for dead, so a restart
  where `ps` is missing waits like a failover across hosts.
- A replaced WDB exits wherever it is, mid-merge included.
- The lease needs an HDB filesystem with hard links and with `link(2)` that fails on an
  existing name, which local disks and NFS provide. On one without (SMB, Azure Files, some
  FUSE mounts) the WDB does not start, and there is no mode that saves without a lease.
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
query-scaling. It also checks the lease after the start and after a WDB restart, and that
the RDB's load is confirmed after an RDB restart. The unit suites are `wdb-test` (names, cuts,
kill points, recovery, the merge, the fence, the lease and its takeover rules, `-noPersist`),
`idb-test`, `eod-fill-test`, `catalog-ext-test` and `hooks-wait-test` (the launcher's wait for
the WDB). Four suites start real q processes on system-picked ports: `wdb-live-test` (two
WDBs, a hung IDB), `wdb-lease-live-test` (a restarted TP, a WDB on another host tag, a WDB
paused mid-merge), `wdb-lease-fault-live-test` (a lease directory that cannot be written,
`.wdb.resetDay` on a standby, a live holder cut off from the TP, a holder whose pid cannot be
examined) and `rdb-idb-live-test` (a real `rdb-query.q` against a slow and a hung IDB).

Not covered by any suite: a real filesystem without hard links (the tests use a read-only
directory and a stubbed link), two physical hosts (another host is a second host tag on one
machine), and the docker and Kubernetes packaging.

## Diagram

![intraday-writedown](../../arch/intraday-writedown.drawio.png)

Generated from `arch/fragment.drawio` by `arch/compose.sh`.
