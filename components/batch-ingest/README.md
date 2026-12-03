# Batch ingest

Loads historical structured data from delimited files straight into date partitions,
bypassing the tickerplant, and makes the result visible to the running HDBs without a
restart. One-shot processes only; no core process changes.

## Value to the system

The core persists exactly what flowed through the tickerplant today. Backfilling history,
loading a vendor extract, or replacing a bad day means writing partitions directly, and doing
that by hand gets the enumeration, sort order and attributes subtly wrong. This component
adds:

- **A schema-driven loader.** Column types come from the table's schema, source headers are
  mapped with `-C Src:tgt`, missing columns are backfilled with typed nulls, `time` and `sym`
  are supplied when absent (`-s`, `-y`), timestamp columns given as epoch numbers are
  converted (unit detected once per file or pinned with `-E`), quoted multi-line cells are
  merged, and large files are read in chunks.
- **Partitions identical to the realtime path.** The shared splay primitives
  (`utils/hdbwrite.q`: `.Q.en`, `sym xasc`, `p#`, `.d`) produce the same on-disk layout as the
  RDB's end of day, so queries, attributes and other components behave the same whichever
  writer produced the partition.
- **Append or overwrite, loudly.** Append is the default; `-m overwrite` replaces a partition;
  an unknown table, a non-partitioned (staging) table, a bad date, a missing file, a wrong
  delimiter or a missing `sym` stop the load before anything is written.
- **A load that fails changes nothing.** The partition is built aside under
  `$HDB_DIR/stage$/` and renamed into place at the end, so a load that fails or is killed
  part-way leaves the live partition exactly as it was.
- **It stays out of another writer's day.** Every partitioned table has one owning writer
  role. The loader owns the tables no other writer claims; for a table another role owns it
  writes closed dates only (see [Table ownership](#table-ownership)).
- **Refresh without restart.** `reload-hdb.sh` finds every HDB of the stack and calls
  `.hdb.refresh` (or `.hdb.reload` with `--rebuild`), writer-first when a component advertises
  a `vectorWriter` capability, with bounded concurrency; the HDB's per-query timeout is
  disarmed for the duration and restored even if the tool dies.
- **An extension point for nested columns.** A component that owns list-valued columns
  registers per-column cell parsers (`.batch.cellParsers`) through the loader's `-ext`
  mechanism; the dual-mode component uses it for dense vectors and token bags.

Cost: none at runtime. Two loads of the same table and date at once still need operational
coordination (the later commit wins); a load can no longer collide with the end-of-day save,
because the loader is refused on a day that is still open.

## What it adds

| | Core alone | With batch-ingest |
| --- | --- | --- |
| Writers of date partitions | the leader RDB at end of day | + the `BATCH` one-shot loader (writer role `batch`) |
| Table ownership | `rdb` owns the persisted tables, `batch` the rest (core defaults) | unchanged: `.comp.owns` restates `batch.rest` |
| HDB refresh | `.hdb.reload` over IPC by hand | `reload-hdb.sh` (all HDBs, writer-first, bounded) |
| Processes, ports | | none persistent |
| Configuration | | `RELOAD_CONCURRENCY`, `RELOAD_STAGGER_SECS` |

## How it attaches

No core extension and no long-running process. Attaching it (`-c batch-ingest`) records it in
the stack topology so other components can register loader parsers through `RA_EXT_BATCH`
and the docs and tests know it is present.

```bash
./core/scripts/startup.sh -e .env -c batch-ingest
./components/batch-ingest/scripts/batch-load.sh -e .env \
    -f samples/data/structured/KwhConsumptionBlower78_1.csv -t energy -d 2022.01.01 \
    -C "TxnTime:timeWindow,Consumption:consumption" -s BLOWER78_1
./components/batch-ingest/scripts/reload-hdb.sh -e .env [--rebuild]
```

## Mechanics

`batch-load.sh` validates its arguments, composes the environment exactly as the lifecycle
scripts do, runs `src/batch.q` as process `BATCH`, and on success runs `reload-hdb.sh` unless
`--skip-reload` was given (bulk loaders refresh once at the end).

`src/batch.q` loads the schema files (checked against the catalog), refuses a table the
catalog does not list as partitioned, reads the header, derives a `0:` type string from the
schema (source columns outside the schema are read raw and dropped), reads the file in one
pass or in `.Q.fsn` chunks with quote-aware record merging, then per chunk: applies the column
map, derives or injects `sym`, backfills `time`, backfills missing schema columns with typed
nulls, reorders to the schema, applies registered cell parsers, converts epoch columns, and
appends to the splay. The splay it appends to is a build under
`$HDB_DIR/stage$/<op>/<date>/<table>`, not the live partition. After the last chunk it writes
`.d`, sorts by `sym` on disk, applies `p#`, and commits (`.part.end` in `core/utils/part.q`):
the table is renamed into place with an `.owner` marker, a new date is exposed in one rename
with empty stubs of the other partitioned tables, and every other partition is given a stub
of whatever it lacks. `.Q.chk` is no longer used and nothing removes a live partition:
`-m overwrite` replaces the directory by rename, and `-m append` commits a copy of the
existing partition plus the new rows.

### Table ownership

Each partitioned table has exactly one owning writer role (`.catalog.owners`, resolved by
`core/utils/catalog.q` at start-up; two roles claiming one table stops every process). The
loader runs as role `batch`:

| Table | Date | Result |
| --- | --- | --- |
| owned by `batch` (a partitioned table nobody else claims) | any | written as the owner |
| owned by another role (the persisted tables: `rdb`, or `wdb` with intraday-writedown; `content`/`vectors`: `ingest` with doc-ingest) | closed | written as a delegate; the `.owner` marker records `delegate=1` |
| owned by another role | the current day, a future day, or a day that is still open | refused before the file is read, exit code 3, nothing written |

A date is open when it is today or later, or when its tickerplant log (`$TPLOG_DIR`) or
intraday staging (`$IDB_DIR/stage/<date>`) exists and the saver has not written the day's
closure record (`$HDB_DIR/closed$/<date>`) yet. A date the stack never saw, and a date closed
`complete=0` (a partial day), are closed: that is the historical backfill and the repair
case. The owner never overwrites a delegate's directory in a later recovery, so a correction
survives. An owner's write that the commit skips for that reason is reported as not
committed, never as written: `.hdbw.write` and `.hdbw.savePart` (`utils/hdbwrite.q`) signal
`hdbw.write: ... NOT committed`, and `batch.q` exits 1.

A streaming table cannot be given to the loader: a persisted table (streaming and
partitioned) must be owned by a role that saves the stream, and `core/utils/catalog.q`
refuses any other owner at start-up. Take a table out of `.catalog.streaming` before
claiming it for `batch`.

The open-date check (`.part.isOpen` in `core/utils/part.q`) needs the stack environment. It
reads `TPLOG_DIR` and `TPLOG_NAME` to find the day's tickerplant log and `IDB_DIR` to find the
day's intraday staging; `HDB_DIR` holds the closure records. `batch-load.sh` composes that
environment and loads the ownership claims of the attached components (`RA_EXT_ALL`), so
always load through the script.

A bare `q components/batch-ingest/src/batch.q ...` with no stack environment cannot see a
log or staging. It applies only the calendar rule (today or later) and the closure record,
and knows only the core's default owners. The consequence: a past day that is still closing
(its log exists and the saver has not written the closure record yet, for example a long
end-of-day merge or a day waiting for recovery after an outage) is not seen as open, and the
load is written as a delegate while the owner is still saving that day. With only part of
the environment the check is partial in the same way: without `TPLOG_DIR` or `TPLOG_NAME`
the log rule is off, and without `IDB_DIR` the staging rule is off.

Exit codes of `batch.q`: 0 loaded, 1 a bad argument, file or write, 2 `-stream`, 3 refused by
table ownership.

`reload-hdb.sh` discovers the stack's HDB processes from the topology-aware process registry,
asks each whether it is a writer (`.hdb.capability[`vectorWriter]`), refreshes writers first
and synchronously, then the rest in waves of `RELOAD_CONCURRENCY`.

## Composed with

- **query-scaling**: `reload-hdb.sh` refreshes the worker HDBs too (they are `HDB_i`
  processes of the stack).
- **intraday-writedown**: the WDB owns the persisted tables. The loader writes them for
  closed dates only, as a delegate; a day whose staging or log is still waiting for the WDB's
  closure record is refused.
- **dual-mode**: registers `.batch.cellParsers` for its vector table and relies on the
  writer-first refresh ordering; its embedding loader uses the same `hdbwrite.q` and runs as
  the same `batch` role.
- **doc-ingest**: the listener owns `content` and `vectors`; a load of those tables is a
  delegate's and needs a closed date.

## Trade-offs

- A streamed table cannot be loaded for the current day: it belongs to the end-of-day saver
  and the loader is refused (exit 3). Load it once the day is closed.
- `-m append` copies the existing partition into the build before appending, so appending a
  few rows to a large partition costs a copy of that partition.
- A build abandoned by a failed load stays under `$HDB_DIR/stage$/` (invisible to the HDBs)
  until the next writer's sweep removes it.
- `-stream` (FIFO input) is unsupported and rejected; write the feed to a file.
- Epoch unit detection is by magnitude; pin it with `-E` for feeds whose values are
  ambiguous.

## Testing

```bash
python3 components/batch-ingest/tests/run_e2e.py
```

Loads the sample energy CSV into an old partition with column mapping and a constant sym,
checks visibility through the GW without a restart, append and overwrite, the stubs and the
`.owner` marker the commit writes, every rejection path including the ownership refusal on
the current day, `--skip-reload` followed by `reload-hdb.sh`, and an end of day with the
batch partition present.

Without a stack, `q tests/unit/run-unit.q -suite batch-ingest -q` runs the loader as a real
process against a scratch HDB (`batch-ownership-test.q`: owner, delegate on closed and
historical dates, refusals, append and overwrite, a load that dies part-way) and the
allow/refuse matrix of the write primitives (`hdbwrite-test.q`).

## Diagram

![batch-ingest](../../arch/batch-ingest.drawio.png)

Generated from `arch/fragment.drawio` by `arch/compose.sh -c batch-ingest`.
