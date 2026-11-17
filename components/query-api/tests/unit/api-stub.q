// components/query-api/tests/unit/api-stub.q — loads components/query-api/src/api.q and
// api-cmp.q standalone: the deployment catalog, logging and the gateway dispatch are stubbed,
// and four in-memory tables stand in for the schema files the GW reads from SCHEMA_DIR
// (content is hdb-only, weatherHeatIndex rdb-only, so placement rules can be asserted).
// Not a suite (no -test.q suffix): loaded by the query-api, dual-mode and gpu unit suites.
//
// After loading: LAST holds the (target; query) of the most recent .kxgw.query call (the stub
// records instead of sending and returns `dispatched); LOGS holds every .log.* message.
// .ut.errDict[name; input; pat] asserts the entry-point error contract: the input RETURNS
// `error`msg!(text;"") (a signal is recorded as an evaluation error) and text matches the glob.
.ut.errDict:{[name;input;pat]
    .ut.i.run[name;input;{[pat;r]
        $[not 99h=type r;        (0b;"expected an `error`msg dictionary, got ",.Q.s1 r);
          not `error`msg~key r;  (0b;"expected keys `error`msg, got ",.Q.s1 key r);
          not ""~r`msg;          (0b;"expected msg \"\", got ",.Q.s1 r`msg);
          .ut.like[r`error;pat]; (1b;"");
                                 (0b;"error '",(r`error),"' does not match ",pat)]}[pat]]};
.catalog.placement:`trade`quote`content`weatherHeatIndex!(`rdb`hdb;`rdb`hdb;enlist `hdb;enlist `rdb);
.catalog.partitioned:`trade`quote`content;
.catalog.streaming:`trade`quote`weatherHeatIndex;
.catalog.staging:{[] key[.catalog.placement] where 0=count each value .catalog.placement};   / as core/utils/catalog.q
if[not `roles in key `.catalog; .catalog.roles:(`symbol$())!`symbol$()];
.catalog.allowed:{[t;target] if[not t in key .catalog.placement; :0b]; p:.catalog.placement t; $[target=`all; 0<count p; target in p]};
LOGS:(); .log.info:{[x] LOGS,:enlist x}; .log.warn:{[x] LOGS,:enlist x}; .log.error:{[x] LOGS,:enlist x}; .log.debug:{[x]};
.ra.fatal:{[m] 'm};
.ra.path:{[rel] $[any rel[0] in "/:"; rel; .ut.home,"/",rel]};
// Gateway: the registered targets and tiers, a dispatch that records instead of sending
.kxgw.targets:`all`rdb`hdb;
.kxgw.tiers:{[] `rdb`hdb};
.kxgw.handlers:(`symbol$())!();
.kxgw.addTarget:{[target;handler] .kxgw.handlers[target]:handler; .kxgw.targets:distinct .kxgw.targets,target};
.kxgw.routed:`symbol$();
.kxgw.addRoutedTarget:{[target;handler] .kxgw.addTarget[target;handler]; .kxgw.routed:distinct .kxgw.routed,target};
// The entry-point registry (core 1.2.0): the real one-line definitions from gw.q, so a gateway
// extension's .kxgw.addEntryPoint calls (query-api, dual-mode) register exactly as on a GW
.ut.loadDefs["core/src/gw.q"; `.kxgw.entryPoints`.kxgw.addEntryPoint];
LAST:();
.kxgw.i.one:{[tier;query] LAST::(`one;tier;query); `one};
.kxgw.query:{[target;q] if[not target in .kxgw.targets; :`error`msg!("Unknown target: ",string target;"")]; LAST::(target;q); `dispatched};
// Tables standing in for SCHEMA_DIR. content carries nested (" "-typed) columns like the
// dual-mode role table; trade carries a real date column (day) so the two-window comparison can
// be executed in-process.
trade:([] time:`timespan$(); sym:`symbol$(); price:`float$(); size:`long$(); day:`date$());
quote:([] time:`timespan$(); sym:`symbol$(); bid:`float$(); ask:`float$());
content:([] time:`timespan$(); sym:`symbol$(); vectorID:(); content:(); eventTime:`timestamp$());
weatherHeatIndex:([] time:`timespan$(); sym:`symbol$(); heatIndex:`float$());
system"l ",.ut.home,"/components/query-api/src/api.q";
system"l ",.ut.home,"/components/query-api/src/api-cmp.q";
.api.init[];
