// components/gpu/component.q — manifest (pure data, one definition per line)
//
// GPU acceleration: a GPU-resident CAGRA dense index (kx.cuvs) as a second selectable backend
// beside dual-mode's HNSW — callers pick it purely by index name (`cagra0) through the same
// .api.searchVec — served only by designated HDBs (-cuvsServe 1), built once and persisted to
// CAGRA_INDEX_HOME, loaded lazily into VRAM; plus kx.gpu benchmarks of structured analytics
// (cpu-vs-gpu/, gpu-benchmark.q) that need only the core. No new process.
.comp.name:`gpu;
.comp.requires:enlist `dual-mode;
.comp.processes:`symbol$();
.comp.overrides:`symbol$();
.comp.extends:`HDB`GW;
.comp.env:`CUVS_ENABLE`CUVS_HDB_COUNT`CAGRA_INDEX_HOME`CUVS_LIB_PATH`CUVS_GPU_ID`CUVS_INDEX_NAME`CUVS_BUILD_ALGO`CUVS_INS_BATCH`CUVS_GRAPH_DEGREE`CUVS_INT_GRAPH_DEGREE`CUVS_NN_DESCENT_NITER`CUVS_OMP_THREADS`CUVS_OMP_PLACES`CUVS_OMP_PROC_BIND;
.comp.tiers:`symbol$();
.comp.version:"0.1.0";
.comp.core:"1.0.0";
.comp.modules:`kx.cuvs`kx.gpu;
.comp.writers:`symbol$();
.comp.owns:`symbol$();
