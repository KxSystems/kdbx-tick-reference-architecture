// components/intraday-writedown/component.q — manifest (pure data, one definition per line)
//
// Intraday writedown: a standalone writedown database (WDB) flushes int-partitions to disk
// every FLUSH_INTV_MIN minutes and is the only saver of the persisted tables; the core RDB
// keeps the query role and serves the un-flushed tail on the `rdb tier; an IDB serves the
// current day's flushed partitions on a new `idb tier. End of day merges the int-partitions
// into the HDB date partition and writes the day's closure record.
.comp.name:`intraday-writedown;
.comp.requires:`symbol$();
.comp.processes:`IDB`WDB;
.comp.overrides:`symbol$();
.comp.extends:`TP`RDB`GW;
.comp.env:`IDB_DIR`IDB_PORT`WDB_PORT`FLUSH_INTV_MIN`RDB_EOD_HOLD_MAX_MB`WDB_SAVER_TIMEOUT_MS`WDB_SAVER_BUSY_TIMEOUT_MS`WDB_REPLAY_CHUNK_ROWS;
.comp.tiers:enlist `idb;
.comp.version:"0.4.0";
.comp.core:"1.5.0";
.comp.modules:`symbol$();
.comp.writers:enlist `wdb;
.comp.owns:enlist `wdb.persisted;
