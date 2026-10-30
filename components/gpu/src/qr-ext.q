// components/gpu/src/qr-ext.q — query-router extension (only with query-scaling attached)
// The GPU search target goes only to workers whose HDB holds both the HNSW indexes and the
// resident CAGRA graph (one copy of the graph per serving process on CUVS_GPU_ID, so the
// designation — not the index name — decides who serves it).
.qr.targetRequires[`searchVecGpu]:`vectorCapable`cuvsCapable;
