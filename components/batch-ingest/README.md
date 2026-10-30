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
- **Refresh without restart.** `reload-hdb.sh` finds every HDB of the stack and calls
  `.hdb.refresh` (or `.hdb.reload` with `--rebuild`), writer-first when a component advertises
  a `vectorWriter` capability, with bounded concurrency; the HDB's per-query timeout is
  disarmed for the duration and restored even if the tool dies.
- **An extension point for nested columns.** A component that owns list-valued columns
  registers per-column cell parsers (`.batch.cellParsers`) through the loader's `-ext`
  mechanism; the dual-mode component uses it for dense vectors and token bags.

Cost: none at runtime. Concurrent writers to the same table and date (two loads, or a load
during the end-of-day save of today's partition) need operational coordination; the loader is
not a transactional multi-writer.

## What it adds

| | Core alone | With batch-ingest |
| --- | --- | --- |
| Writers of date partitions | the leader RDB at end of day | + the `BATCH` one-shot loader |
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
appends to the splay. After the last chunk it writes `.d`, sorts by `sym` on disk, applies
`p#`, and runs `.Q.chk` so other tables have empty stubs for the new date.

`reload-hdb.sh` discovers the stack's HDB processes from the topology-aware process registry,
asks each whether it is a writer (`.hdb.capability[`vectorWriter]`), refreshes writers first
and synchronously, then the rest in waves of `RELOAD_CONCURRENCY`.

## Composed with

- **query-scaling**: `reload-hdb.sh` refreshes the worker HDBs too (they are `HDB_i`
  processes of the stack).
- **intraday-writedown**: no interaction; the loader writes historical dates, the flush path
  writes today's int-partitions.
- **dual-mode**: registers `.batch.cellParsers` for its vector table and relies on the
  writer-first refresh ordering; its embedding loader uses the same `hdbwrite.q`.

## Trade-offs

- A load of today's partition for a streaming table races the end-of-day save: the RDB's
  `.Q.dpft` replaces the partition table with its in-memory rows. Load historical dates, or
  stop the feed and coordinate with end of day.
- `-stream` (FIFO input) is unsupported and rejected; write the feed to a file.
- Epoch unit detection is by magnitude; pin it with `-E` for feeds whose values are
  ambiguous.

## Testing

```bash
python3 components/batch-ingest/tests/run_e2e.py
```

Loads the sample energy CSV into an old partition with column mapping and a constant sym,
checks visibility through the GW without a restart, append and overwrite, `.Q.chk` stubs,
every rejection path, `--skip-reload` followed by `reload-hdb.sh`, and an end of day with the
batch partition present.

## Diagram

![batch-ingest](../../arch/batch-ingest.drawio.png)

Generated from `arch/fragment.drawio` by `arch/compose.sh -c batch-ingest`.
