// components/dual-mode/component.q — manifest (pure data, one definition per line)
//
// Dual mode: unstructured text and its embeddings stored beside the structured tables in the
// same KDB-X database, searched with dense (HNSW), lexical (BM25) and hybrid retrieval through
// the same gateway API. Adds the content/vectors role tables, index build/load on vector HDBs,
// the search entry points, and the offline embedding pipeline. No new long-running process.
.comp.name:`dual-mode;
.comp.requires:`query-api`batch-ingest;
.comp.processes:`symbol$();
.comp.overrides:`symbol$();
.comp.extends:`HDB`GW;
.comp.env:`AIU_LIB`EMBED_MODEL`EMBED_DIMS`EMBED_METRIC`EMBED_PASSAGE_PREFIX`EMBED_QUERY_PREFIX`EMBED_HNSW_M`EMBED_HNSW_EFC`EMBED_HNSW_EFSEARCH`SEARCH_PARAM_MODE`VECTOR_HDB_COUNT`INDEX_PER_HDB`DM_PYTHON`HF_HUB_OFFLINE`TRANSFORMERS_OFFLINE;
.comp.tiers:`symbol$();
.comp.version:"0.2.0";
.comp.core:"1.5.0";
.comp.modules:enlist `kx.ai;
.comp.writers:`symbol$();
.comp.owns:`symbol$();
