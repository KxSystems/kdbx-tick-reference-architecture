// components/dual-mode/src/qp-ext.q — query-worker extension (only with query-scaling attached)
// Executes the search targets against the worker's paired HDB, which holds the indexes.
.qp.handlers[`searchVec]:   {[reqID;params] .qp.execSingle[reqID; (`.hdb.search; params); `hdb]};
.qp.handlers[`searchTokens]:{[reqID;params] .qp.execSingle[reqID; (`.hdb.searchTokens; params); `hdb]};
