// components/gpu/src/qp-ext.q — query-worker extension (only with query-scaling attached)
// The GPU search target runs the same HDB entry point as a dense search: .hdb.search dispatches
// by index name to the CAGRA backend registered in .hdb.searchBackends on the paired HDB.
.qp.handlers[`searchVecGpu]:{[reqID;params] .qp.execSingle[reqID; (`.hdb.search; params); `hdb]};
