// components/dual-mode/src/batch-ext.q — bulk-loader extension (RA_EXT_BATCH)
// The vectors role's nested columns arrive from a CSV as strings: space-separated floats for the
// dense vector, "id:count id:count ..." for the sparse token bag. Register their cell parsers.
.batch.cellParsers[.catalog.roles`vectors]:`denseVector`tokens!(.batch.parse.floats; .batch.parse.tokens);
