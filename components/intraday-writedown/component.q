// components/intraday-writedown/component.q — manifest (pure data, one definition per line)
//
// Intraday writedown: the RDB flushes int-partitions to disk every FLUSH_INTV_MIN minutes
// (writedown role), a chained RDB serves the un-flushed tail on the `rdb tier, and an IDB
// serves the flushed partitions on a new `idb tier. End of day merges the int-partitions into
// the HDB date partition.
.comp.name:`intraday-writedown;
.comp.requires:`symbol$();
.comp.processes:`IDB`CHAINED_RDB;
.comp.overrides:`RDB;
.comp.extends:`TP`GW;
.comp.env:`IDB_DIR`IDB_PORT`CHAINED_RDB_PORT`FLUSH_INTV_MIN;
.comp.tiers:enlist `idb;
.comp.version:"0.1.0";
.comp.core:"1.0.0";
.comp.modules:`symbol$();
