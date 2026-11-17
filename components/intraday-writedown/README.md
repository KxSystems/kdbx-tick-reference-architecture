# Intraday writedown

Bounds the realtime database's memory and its data-loss window by flushing today's data to
disk every few minutes, and keeps queries off the writedown path. It is the `tick-x`
configuration of this repository re-expressed as a pluggable component: attach it to the core
and you have tick-x; detach it and you have the core.

## Value to the system

In the core, one RDB ingests, serves queries and does the whole day's writedown at midnight.
Its memory grows all day, a crash at 3pm loses the day's buffer (only the tickerplant log saves
you), every query competes with ingest, and end of day is one big `.Q.hdpf` from RAM.

With this component attached:

- **Query path never blocks on writedown.** A dedicated chained RDB serves the `rdb` tier and
  never touches disk; the writedown RDB never serves a query.
- **Bounded RDB memory.** The writedown RDB sheds everything older than `FLUSH_INTV_MIN` on
  every flush, so the same process absorbs a higher message rate or a longer day.
- **Tighter data-loss window.** A writedown RDB crash loses at most one flush interval;
  everything older is already durable under `IDB_DIR/today/`.
- **Cheaper end of day.** A sorted merge of int-partitions already on disk instead of a
  one-shot save of the whole day from memory.

Costs: two more processes (the chained RDB doubles the realtime memory footprint because both
subscribe to the TP), doubled TP fan-out, continuous disk I/O every flush interval, a
three-tier query model (`rdb` holds only the un-flushed tail; "all of today" is `rdb` +
`idb`), and four more settings. Do not attach it for a low-volume demo whose overnight
writedown comfortably fits the window.

## What it adds

| | Core alone | With intraday-writedown |
| --- | --- | --- |
| Processes | 6 (TP, RDB, HDB, FH, RTE, GW) | 8: + **IDB**, **CHAINED_RDB**; RDB runs in the *writedown* role |
| Query tiers | `rdb`, `hdb` | `rdb` (chained RDB, un-flushed tail), **`idb`** (flushed today), `hdb` |
| Writedown | once per day at EOD | every `FLUSH_INTV_MIN` minutes to int-partitions + EOD merge |
| Runtime directories | `app/tplogs`, `app/hdb`, `app/proclogs` | + `app/idb/today/<i>/<table>/` and `app/idb/.watermark` |
| Configuration | core settings | + `IDB_DIR`, `IDB_PORT`, `CHAINED_RDB_PORT`, `FLUSH_INTV_MIN` |

## How it attaches

Nothing in `core/` is edited. `scripts/hooks.sh`:

- gives the core RDB `-role writedown` and attaches `src/rdb-writedown.q` through `RA_EXT_RDB`
  (reassigns `.rdb.eod` — the leader action — and `.rdb.eodPast`, sets the end-of-day priority
  to 0, adds the flush timer, registers `.rdb.hooks.afterReplay`);
- starts the **IDB** before the core RDB (`pre_core`) so the first flush signal lands on a live
  IDB, and a **CHAINED_RDB** after the core (the core `rdb.q` with `-role chained` and
  `src/rdb-chained.q`);
- attaches `src/tp-ext.q` to the TP (`.u.regShed`, `.u.broadcastWatermark` on top of
  `.u.broadcast`, cleanup on `.hooks.pc`);
- points the GW's `rdb` tier at `CHAINED_RDB_PORT` (`GW_RDB_PORT`) and attaches `src/gw-ext.q`,
  which calls `.kxgw.addTier[`idb; …]`;
- loads `src/catalog-ext.q` early in every process (`RA_EXT_ALL`): `.catalog.addTier[`idb]`
  and placement of every persisted table on `idb`, so the shared catalog needs no edit;
- with query-scaling attached, gives every QP worker `-idbPort` (the IDB is a third peer of
  each worker) and every replica `RDB_i` `-idbDir` plus `src/rdb-chained.q` through `-ext`
  (`core_args`, so `scale.sh` workers get it too): a replica sheds on the watermark like the
  chained RDB and registers ineligible for end of day.

```bash
./core/scripts/startup.sh -e .env -c intraday-writedown
./core/scripts/restart.sh IDB -e .env          # or CHAINED_RDB, RDB, ...
```

## Mechanics

### Intraday flush

```
                          ┌─> CHAINED_RDB ─ sheds time < W ─> (serves `rdb`: un-flushed tail)
TP ─(sub)─┬─> RDB ─ flush ─┼─> <IDB_DIR>/today/<i>/<table>/ ─ reload ─> IDB ─> (serves `idb`: flushed)
          │   every N min  │
          │               └─ watermark W (flush cutoff) ─ relayed via TP ─> CHAINED_RDB
          └ EOD: RDB merges int-partitions into <HDB_DIR>/<date>/, signals HDB.reload[]
```

Every `FLUSH_INTV_MIN` minutes the writedown RDB writes rows older than `now - FLUSH_INTV_MIN`
for every catalog-persisted table to a fresh int-partition under `<IDB_DIR>/today/<i>/`, drops
them from memory, persists the watermark atomically, signals the IDB to reload, and relays the
watermark to the chained RDBs through the TP.

The clock is the TP's: the TP's day is the local date and rolls at local midnight, every feed
and loader stamps `time` with the local time of day (`.z.N`, or `"n"$.z.P` when the TP stamps),
and the cutoff and watermark are local times of day too (`.rdb.i.cutoff`, from `.z.P`), floored
at `0D00:00` in the first interval after midnight. A UTC cutoff (`"n"$.z.p`, the tick-x
behaviour) wraps at UTC midnight in the middle of the TP's day on any host west of UTC, after
which the flush writes the wrong rows and the watermark sheds rows that were never written.

### Flushed watermark

The `rdb` and `idb` tiers are kept **disjoint** by one watermark `W`: every row with
`time < W` is on disk. The relay goes through the TP so it rides the same ordered connection
as the data: the chained RDB has provably received every to-be-shed row before it is told to
shed. A periodic backstop re-reads the watermark file in case a push was missed. `W` is also
the floor of the flush itself, so a restart, log replay or re-delivery never re-flushes rows
already persisted. `W` is reset when staging is cleared at end of day.

Query consequence: `rdb` returns only the most recent rows. "All of today" is `rdb` + `idb`,
which the `all` target returns as one dictionary without double counting — on every path:
the GW's own tiers (the chained RDB) and, under query-scaling, a worker's peers (a replica
that sheds to the same watermark). Every RDB that serves queries holds the same tail.

### End of day

The writedown RDB flushes the remaining rows as the final int-partition, merges every
int-partition into a sorted `p#sym` date partition under `HDB_DIR`, removes the staging dir
and the watermark, runs the core's `.rdb.fillPartitions` and only then tells every HDB peer
and the IDB to reload. The chained RDB clears memory only.

The fill is what keeps the HDB consistent when more than one writer shares `HDB_DIR`. An HDB
takes its table list from the latest date partition, so a date that carries only some of the
partitioned tables (a one-table batch load, a document-ingest date, a merge that had no rows
for a table today) makes every query on the missing tables fail with
`./<date>/<table>. OS reports: No such file` as soon as another partition holds them. The fill
writes an empty splay for every catalog-partitioned table a partition lacks, taking the schema
from the latest partition that has it; it never touches a table dir that exists, never invents
a table no partition holds, and leaves the sym file alone. It is the catalog-aware form of
`.Q.chk`, which `batch-load.sh`, `enrich.sh` and the doc-ingest writer already run after their
own writes.

The flush timer entry rate-limits itself to one flush per `FLUSH_INTV_MIN`: the core RDB lowers
its housekeeping period to `TP_RECONNECT_MS` (2 s by default) while the tickerplant is
unreachable, and without the limit each fast tick would stage one tiny int-partition. The
flush also runs only while the RDB holds `MAIN_FLAG` (staging written by a non-leader is merged
by nobody) — with the core TP alone that is always, under query-scaling's election from the
moment it is promoted.

### Leadership and the staging stamp

The writedown RDB asks the TP for the leader role at end-of-day priority 0 (`RDB_EOD_PRIORITY`
pins another). With the core TP alone that is the whole story. Under query-scaling's election
it is the **only saver**: the chained RDB and the replicas all run `rdb-chained.q`, hold only
the un-flushed tail and register ineligible (priority null; `rdb-chained.q` overrides a
follower's 100 and refuses the leader action, so even a pinned or hand-run save on one of them
fails loudly instead of writing a partial day). While the writedown RDB is down nobody leads
(`tp_leader_present` 0, "No eligible RDB" in the TP log), nothing is flushed, and the query
RDBs hold everything since the last watermark; it reclaims the role when it returns. End of
day is fenced (`.u.endAs`): the leader confirms its save and the chained RDB and the replicas
hold the day until it does; an end of day with no leader is held by every RDB and stays
pending on the TP.

Staging is stamped with the day it belongs to (`<IDB_DIR>/.today-date`, the TP's date at the
flush) so a merge never folds one day's int-partitions into another date partition. When the
writedown RDB was down at an end of day, the staging it left is stamped with that day: on
return (and before every flush) the writedown RDB moves it, its watermark and its final-flush
mark to `<IDB_DIR>/stale-<date>/` with an error log instead of merging it into today, the IDB
reloads empty, and the chained RDB ignores a watermark whose stamp is older than the TP's day.
The TP then asks the returning writedown RDB to save the pending day through `.rdb.eodPast`:
it merges that day's staged int-partitions (from `today/` or from `stale-<date>/`) with the
day's **un-flushed tail recovered from the day's TP log** (`<TPLOG_DIR>/<TPLOG_NAME><date>`,
replayed through a filtering `upd` that keeps only rows at or after the staging's watermark —
the whole day when nothing was flushed) into the partition, without touching the new day in
memory, then confirms so every holder releases. Nothing is lost; the tail is lost only when
that log is missing or unreadable (said in the log, at most `FLUSH_INTV_MIN`). The merge sets
`<IDB_DIR>/.final-flushed` before it stages the in-memory tail as the last int-partition, so a
recovery after a death mid-merge does not replay a tail that is already on disk (a death
between the mark and that write loses the tail rather than duplicating it); an int-partition
left unreadable by a death mid-write is skipped with an error, never fatal. When the writedown
RDB saves a held day while already flushing the next one, the held rows go straight to the
partition and the newer staging is left alone.

## Composed with

- **query-scaling**: the IDB becomes a third peer of every query worker, so `all` through
  the router is keyed `rdb`idb`hdb`, and every replica `RDB_i` runs `rdb-chained.q` (through
  `-ext` from this component's `core_args`): it sheds on the watermark, so a worker's `rdb`
  tier is the same un-flushed tail as the chained RDB's and `all` counts every row once on the
  router path as on the GW's own (`.api.query`'s per-tier dictionary form included). Replicas
  are therefore bounded in memory like the chained RDB and are not savers: the writedown RDB
  is the only one, and a day it misses waits for it (see Leadership). The composition e2e
  asserts the counts after a flush, after an end of day and after a replica restart.
- **batch-ingest**, **dual-mode**: no interaction with the flush path; both write and read
  date partitions on the HDB.

## Trade-offs

Failure modes, all recoverable without data loss or duplication:

- Writedown RDB dies mid-flush: at most a partial int-partition; on restart it continues the
  partition sequence and the watermark prevents re-flushing. A partial dir that cannot be read
  is skipped by the merge with an error (its rows were re-flushed after the restart, since the
  watermark had not moved).
- Writedown RDB down at end of day (core TP alone): nobody saves; its staging and the TP log
  are intact, and the day is saved when it returns and the operator runs `.u.end[date]` on it
  after the replay — which replays the TP's *current* log, so run it before the next day's rows
  arrive or accept that the un-flushed tail is lost. Under query-scaling the TP holds the day
  on every RDB and re-issues it to the returning writedown RDB, which saves it complete from
  its staging and the day's TP log (see Leadership above) — no operator step.
- IDB is down when signalled: it keeps its stale view until the next signal or its restart,
  which reloads every int-partition.
- Chained RDB falls behind: queries are briefly stale; both catch up (independent subscribers).

When to pick it: high publish rate, a query-latency SLA, intraday durability, and the budget
for two more processes.

## Testing

```bash
python3 components/intraday-writedown/tests/run_e2e.py
```

Runs core + this component on free ports with `FLUSH_INTV_MIN=1` and a 1-second feed (two to
three minutes, mostly waiting for flushes): three tiers and `all`, registries (leader, shed
relay, catalog placement), the first flush (int-partition, watermark, disjoint tiers, chained
RDB shed), the core `api-test.q`, restarts of the writedown RDB, IDB and chained RDB, end of
day equal to closing `rdb` + `idb` with both tiers empty and staging, stamp and watermark
cleared (including a one-table partition written by a foreign writer beforehand: after the
merge every partitioned table answers on every date), and the REST suite with
`-tiers rdb,idb,hdb`. Needs only the core. The composition with query-scaling — the replica
sheds and `all` through the router counts every row once (after a flush, after an end of day,
after a replica restart), the writedown RDB is the only saver in every order of failure and
return, a day closed while it was down is held and then saved complete (staging plus the tail
recovered from the TP log), the stale staging moved aside — is
`python3 components/query-scaling/tests/run_composition_e2e.py`.
`q tests/unit/run-unit.q -suite writedown -q` covers the shedding follower, the refused
leader action, the TP-log tail recovery and the final-flush mark without a stack;
`-suite eod-fill` the merge-path fill and the flush rate limit.

## Diagram

![intraday-writedown](../../arch/intraday-writedown.drawio.png)

Generated from `arch/fragment.drawio` by `arch/compose.sh`.
