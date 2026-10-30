// components/dual-mode/schemas/dual-mode-schemas.q — the normalized text contract.
//
// Appended to SCHEMA_DIR by the component's env hook (colon-separated list). These are role
// tables, not an application schema: every adapter (PDF chunker, document ingest listener, an
// application's own exporter) maps its source into them. Identifiers are opaque strings;
// partitioned tables carry no `date` column of their own.
//
// content  one row per text record: who/where it came from (sourceID/recordID/sourceType/
//          sourceURI/page/chunkType/metadata), when (eventTime), the text, and the list of
//          vectorIDs embedded from it (backfilled by enrich-load.q; many-to-many).
// vectors  one row per embedded chunk: the dense vector (float32, EMBED_DIMS) and model, the
//          sparse token bag (`long$id -> `long$count) and tokenizer.
content:([] time:`timespan$(); sym:`symbol$(); sourceID:(); recordID:(); eventTime:`timestamp$(); content:(); vectorID:(); sourceType:`symbol$(); sourceURI:(); page:`long$(); chunkType:`symbol$(); metadata:());
vectors:([] time:`timespan$(); sym:`symbol$(); vectorID:(); denseVector:(); denseModel:`symbol$(); tokens:(); tokenModel:`symbol$());
