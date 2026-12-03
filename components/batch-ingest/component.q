// components/batch-ingest/component.q — manifest (pure data, one definition per line)
//
// Batch ingest: load historical structured data from delimited files straight into date
// partitions (bypassing the tickerplant) and make it visible to the running HDBs through
// their reload hooks. One-shot processes only; no change to any core process.
.comp.name:`batch-ingest;
.comp.requires:`symbol$();
.comp.processes:`symbol$();
.comp.overrides:`symbol$();
.comp.extends:`symbol$();
.comp.env:`RELOAD_CONCURRENCY`RELOAD_STAGGER_SECS;
.comp.tiers:`symbol$();
.comp.version:"0.2.0";
.comp.core:"1.5.0";
.comp.modules:`symbol$();
.comp.writers:enlist `batch;
.comp.owns:enlist `batch.rest;
