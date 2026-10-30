// components/dual-mode/src/qr-ext.q — query-router extension (only with query-scaling attached)
// Search targets go only to workers whose HDB advertises a resident index.
.qr.targetRequires[`searchVec]:   enlist `vectorCapable;
.qr.targetRequires[`searchTokens]:enlist `vectorCapable;
