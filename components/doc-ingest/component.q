// components/doc-ingest/component.q — manifest (pure data, one definition per line)
//
// Document ingest: a resident listener (INGEST) that accepts documents from an external RAG
// pipeline over the NVIDIA `.rag.*` q-IPC protocol (createCollection / insert / search /
// listCollections, explicit errors for the unsupported operations), tokenizes on write with
// the embedding model's tokenizer through pykx, writes content then vectors into today's
// partitions through the batch-ingest splay primitives, and refreshes every HDB's indexes
// incrementally, writer first. No core process is extended.
.comp.name:`doc-ingest;
.comp.requires:enlist `dual-mode;
.comp.processes:enlist `INGEST;
.comp.overrides:`symbol$();
.comp.extends:`symbol$();
.comp.env:`INGEST_PORT`INGEST_TOKENIZE`INGEST_PYTHON`PYKX_Q;
.comp.tiers:`symbol$();
.comp.version:"0.2.0";
.comp.core:"1.5.0";
.comp.modules:`symbol$();
.comp.writers:enlist `ingest;
.comp.owns:`ingest.content`ingest.vectors;
