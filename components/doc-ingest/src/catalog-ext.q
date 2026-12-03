// components/doc-ingest/src/catalog-ext.q — early extension (RA_EXT_ALL), every process
//
// Table ownership: with the document ingest listener attached, the content and vectors role
// tables are written by the INGEST process (writer role `ingest), so it owns them. Without this
// component they fall to the core default (`batch: the bulk loader and the embedding loader).
// Loaded in every process so that every writer agrees on the owner: the batch loader and
// dual-mode's enrich-load.q (role `batch) are then refused on these tables for an open date and
// may only write a closed date as a delegate (core/utils/part.q, .part.check).
//
// The selectors are the catalog role names, resolved at .catalog.validate, so the load order
// against dual-mode's catalog-ext.q (which sets .catalog.roles`content`vectors) does not matter.
.catalog.claim[`ingest; `content; `$"doc-ingest"];
.catalog.claim[`ingest; `vectors; `$"doc-ingest"];
