// components/dual-mode/src/catalog-ext.q — early extension (RA_EXT_ALL), every process
//
// Registers the text contract in the deployment catalog: the content and vectors role tables
// are partitioned, served from hdb only, and never streamed. The role names default to the
// table names; a deployment that renames the tables sets .catalog.roles in its own catalog
// before this runs (the placement keys must match the schema files either way).
if[not `content in key .catalog.roles; .catalog.roles[`content]:`content];
if[not `vectors in key .catalog.roles; .catalog.roles[`vectors]:`vectors];
{[t] if[not t in key .catalog.placement; .catalog.placement[t]:enlist `hdb]} each .catalog.roles`content`vectors;
.catalog.partitioned:distinct .catalog.partitioned,.catalog.roles`content`vectors;
.catalog.validators[`dualMode]:{[]
    r:.catalog.roles`content`vectors;
    (all r in key .catalog.placement) and (all r in .catalog.partitioned) and all `hdb in/: .catalog.placement r
 };
