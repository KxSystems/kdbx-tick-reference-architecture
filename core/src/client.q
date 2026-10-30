// core/src/client.q - Interactive Q Client
//
// Opens IPC handles to each process in the stack so the running q session can issue
// queries directly. Failed connections log a warning and leave the handle null; the
// process continues so partial-stack scenarios are still usable.
//
// Example usage (once running):
//   GW_H (`.kxgw.query; `rdb; "select from energy")
//   GW_H (`.kxgw.query; `hdb; ({[tab;d] select from tab where date=d}; `energy; 2026.04.17))
//   GW_H (`.kxgw.query; `all; "select from energy")                       / every tier
//   GW_H (`.kxgw.query; `all; `rdb`hdb!("select from energy"; "select from energy where date=2026.04.17"))
//   GW_H ".kxgw.tiers[]"
//   RDB_H "tables[]"
//   HDB_H "tables[]"
//
// Usage: source samples/env/core.env && q core/src/client.q -gwPort $GW_PORT -rtePort $RTE_PORT \
//          -rdbPort $RDB_PORT -hdbPort $HDB_PORT -tpPort $TICK_PORT -fhPort $FH_PORT -procName client1

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

.log.info["Initializing Q client"];

.client.dial:{[name;arg] @[hopen; .tls.dial[.cli.host`$(string arg),"Host"; first CLI_ARGS arg]; {[n;e] .log.warn["Failed to connect to ",n,": ",e]; 0N}[name]]};

FH_H: .client.dial["FH"; `fhPort];
GW_H: .client.dial["GW"; `gwPort];
TP_H: .client.dial["TP"; `tpPort];
RTE_H:.client.dial["RTE";`rtePort];
RDB_H:.client.dial["RDB";`rdbPort];
HDB_H:.client.dial["HDB";`hdbPort];

.log.info["Successfully initialized Q client"];
{.log.info[("  %s: %s"; x; $[null y; "NOT CONNECTED"; string y])]}'[("FH_H";"GW_H";"TP_H";"RTE_H";"RDB_H";"HDB_H"); (FH_H;GW_H;TP_H;RTE_H;RDB_H;HDB_H)];
