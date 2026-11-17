// core/tests/fixtures/gw-local-target-test.q — target routing through a live GW
//
// Needs the fixture extension gw-local-target.q on the GW. Run through the core harness:
//   core alone:      python3 core/tests/run_e2e.py --suite core/tests/fixtures/gw-local-target-test.q \
//                        --env RA_EXT_GW=core/tests/fixtures/gw-local-target.q
//   + query-scaling: the same, plus -c query-scaling -m 2 --port QR_PORT --port REST_PORT --port-range 12
//   both, one command: python3 components/query-scaling/tests/run_routing_e2e.py
//
// Asserts that a GW-local target (.kxgw.addTarget) answers in the GW under both dispatch
// strategies, that a GW-local handler composing on a tier result through .kxgw.queryThen (one
// step, a two-step chain, over `all, onto another deferring GW-local target, a signalling
// continuation) gives the client the SAME reply with the core alone and with query-scaling, and
// that under query-scaling the GW keeps answering while such a handler waits on a slow worker.
// A client-sent lambda that composes on .kxgw.query (`1+.kxgw.query[...]`) gets its own value
// under both strategies (the B8 defect of the 2026-11-04 audit). A routed target
// (.kxgw.addRoutedTarget) is served by its GW-side handler with the core alone but by a worker
// with query-scaling attached (the fixture ships no worker executor, so the worker answers
// Unknown target).
//
// Usage (the harness supplies these): q core/tests/fixtures/gw-local-target-test.q -gwPort N -procName e2e

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

GW_PORT:"I"$first CLI_ARGS[`gwPort];

.t.pass:0; .t.fail:0;
.t.check:{[name;pred;val]
    ok:1b~@[pred; val; {0b}];
    $[ok;
        [.log.info["[PASS] ",name];  .t.pass+:1; -1 "PASS ",name];
        [.log.error["[FAIL] ",name," — got: ",-3!val]; .t.fail+:1; -1 "FAIL ",name," — got: ",-3!val]
    ];
 };
.t.section:{.log.info["=== ",x," ==="]; -1 "=== ",x," ==="};
.t.waitFor:{[pred;secs] dl:.z.p+`timespan$1e9*secs; while[not ok:1b~@[pred;::;{0b}]; if[.z.p>dl; :0b]; system "sleep 0.5"]; ok};   / wall-clock deadline, not an iteration count
.t.trap:{[msg] @[gwh; msg; {(`signal;x)}]};

gwh:@[hopen; `$"::",string GW_PORT; {.log.error["Cannot connect to GW on port ",string GW_PORT]; exit 1}];
scaled:gwh "`QR_H in key `.";                       / query-scaling's gw-ext.q defines QR_H
tiers:gwh ".kxgw.tiers[]";
fixture:`fixtureEcho`fixtureCount`fixtureChain`fixtureCbBoom`fixtureSlow`fixtureOuter`fixtureAll`fixtureNested`fixtureBoom`fixtureRouted;
inflight:{$[scaled; count gwh ".kxgw.inflight[]"; 0]};   / the core dispatch is synchronous: no request tracking, nothing in flight

.t.section "Target routing (",$[scaled; "core + query-scaling"; "core alone"],")";
.t.check["fixture targets are registered on the GW"; {all fixture in x}; gwh ".kxgw.targets"];
.t.check["fixtureRouted is the only routed fixture target"; {x~enlist `fixtureRouted}; (gwh ".kxgw.routed") inter fixture];
.t.check["the core registers its entry points"; {all `.kxgw.query`.kxgw.queryThen`.restgw.query in x}; gwh ".kxgw.entryPoints"];
.t.check["a plain tier query works"; {x~2}; gwh (`.kxgw.query; `rdb; "1+1")];
.t.check["an unknown target is refused with an error dictionary"; {(x`error) like "Unknown target: nope*"}; gwh (`.kxgw.query; `nope; 1)];

r:gwh (`.kxgw.query; `fixtureEcho; `k`v!(1;"xq"));
.t.check["GW-local target answers in the GW"; {(x`proc)~`GW}; r];
.t.check["... with the query it was given"; {(x`echo)~`k`v!(1;"xq")}; r];

.t.section "GW-local handlers composing through .kxgw.queryThen (same reply under both strategies)";
r:gwh (`.kxgw.query; `fixtureCount; "40+2");
.t.check["queryThen: the continuation's value is the reply"; {x~`via`proc`n!(`gwLocal;`GW;42)}; r];
r:gwh (`.kxgw.query; `fixtureCount; "count energy");
.t.check["queryThen on a real table: the count arrives as a long, not an error"; {-7h=type x`n}; r];
r:gwh (`.kxgw.query; `fixtureCount; ".ra.procName");
$[scaled;
    .t.check["queryThen: the tier query ran on a worker replica (not the GW's own connection)"; {(x`n) like "RDB_[0-9]*"}; r];
    .t.check["queryThen: the tier query ran on the one RDB"; {(x`n)~"RDB"}; r]];
r:gwh (`.kxgw.query; `fixtureChain; "3*3");
.t.check["queryThen chain: two steps, the second continuation's value is the reply"; {x~`via`steps!(`gwLocal;(9;9))}; r];
r:gwh (`.kxgw.query; `fixtureAll; "1+1");
.t.check["queryThen over all: one result per registered tier"; {((x`via)~`gwLocal) and (key x`tiers)~tiers}; r];
.t.check["... and every tier answered"; {all 2=value x`tiers}; r];
r:gwh (`.kxgw.query; `fixtureOuter; "5+5");
.t.check["queryThen onto a GW-local target that defers: the outer continuation sees the inner final value"; {x~`outer`inner!(`gwLocal; `via`proc`n!(`gwLocal;`GW;10))}; r];
r:gwh (`.kxgw.query; `fixtureCount; "nosuchfn[]");
.t.check["queryThen: a tier error reaches the continuation as the error dictionary .kxgw.query returns"; {(99h=type x`n) and `error in key x`n}; r];
r:.t.trap (`.kxgw.query; `fixtureCbBoom; "1");
.t.check["queryThen: a signalling continuation signals to the client"; {x~(`signal;"fixtureCbBoom")}; r];
.t.check["... and the GW still answers afterwards"; {x~2}; gwh (`.kxgw.query; `rdb; "1+1")];
.t.check["no in-flight request is left behind by the queryThen calls"; {x}; .t.waitFor[{0=inflight[]}; 5]];

.t.section "Nested plain .kxgw.query (safety net) and client lambdas (B8)";
r:gwh (`.kxgw.query; `fixtureNested; ".ra.procName");
.t.check["a plain nested .kxgw.query still returns the handler's composed value"; {((x`via)~`gwLocalSync) and (x`proc)~`GW}; r];
.t.check["... served synchronously from the GW's own rdb connection (the leader RDB)"; {(x`n)~"RDB"}; r];
.t.check["a client lambda composing on .kxgw.query gets ITS value: 1+.kxgw.query[`rdb;\"41\"] is 42"; {x~42}; gwh "1+.kxgw.query[`rdb;\"41\"]"];
.t.check["a client lambda running two queries gets both results"; {x~(2;4)}; gwh ({(.kxgw.query[`rdb;x]; .kxgw.query[`hdb;y])}; "1+1"; "2+2")];
.t.check["count of a client-side .kxgw.query result is the count, not the table"; {x~3}; gwh "count .kxgw.query[`rdb;\"1 2 3\"]"];
.t.check["a direct call with a string head (pykx form) still answers"; {x~7}; gwh (".kxgw.query"; `rdb; "7")];
.t.check["a direct call as a string still answers"; {x~8}; gwh ".kxgw.query[`rdb;\"8\"]"];
.t.check["queryThen called directly by a client runs its continuation"; {x~(`client;6)}; gwh (`.kxgw.queryThen; `rdb; "2*3"; {(`client;x)})];

r:gwh (`.kxgw.query; `fixtureRouted; 1);
$[scaled;
    .t.check["routed target goes to a worker, which has no executor for it: Unknown target"; {((key x)~`error`msg) and (x`error) like "Unknown target: fixtureRouted*"}; r];
    [.t.check["routed target with the core alone runs its GW-side fallback handler"; {(x`via)~`gwFallback}; r];
     .t.check["... in the GW"; {(x`proc)~`GW}; r]]];

r:.t.trap (`.kxgw.query; `fixtureBoom; 1);
.t.check["a GW-local handler's signal reaches the client"; {x~(`signal;"fixtureBoom")}; r];
.t.check["a tier query still works after the failing handler"; {x~2}; gwh (`.kxgw.query; `rdb; "1+1")];
.t.check["and so does a GW-local target"; {(x`echo)~2}; gwh (`.kxgw.query; `fixtureEcho; 2)];

if[scaled;
    .t.section "The deferred GW is not blocked by a slow queryThen handler";
    slow:first system "mktemp \"${TMPDIR:-/tmp}/routing-slow.XXXXXX\"";
    system "rm -f ",slow;
    system "q ",.ra.home,"/components/query-scaling/tests/slow-client.q -gwPort ",string[GW_PORT]," -out ",slow," -sleep 4 -target fixtureSlow -procName slowclient > /dev/null 2>&1 &";
    .t.check["the slow handler's request is in flight (one worker is sleeping)"; {x}; .t.waitFor[{0<inflight[]}; 5]];
    t0:.z.p; quick:gwh (`.kxgw.query; `rdb; "1+1"); el:.z.p-t0;
    .t.check["a second client's quick query answered while the slow handler waits"; {x~2}; quick];
    .t.check["... promptly (under 1.5 s while the other worker sleeps 4 s)"; {x<0D00:00:01.5}; el];
    .t.check["the slow client got the handler's composed value"; {x}; .t.waitFor[{not ()~key hsym `$slow}; 15]];
    sres:@[get; hsym `$slow; {`result`elapsed!(`error`msg!("no result";"");0Nn)}];
    .t.check["... a count through fixtureSlow"; {((x[`result]`via)~`gwLocal) and -7h=type x[`result]`n}; sres];
    .t.check["... after about the sleep"; {(x>0D00:00:03.5) and x<0D00:00:10}; sres`elapsed];
    system "rm -f ",slow;
    .t.check["a plain tier query is served by a worker replica"; {x like "RDB_[0-9]*"}; gwh (`.kxgw.query; `rdb; ".ra.procName")];
    .t.check["no phantom in-flight request remains"; {x}; .t.waitFor[{0=inflight[]}; 5]];
    / this check is itself a sync message, so .gw.i.inSync is 1b while it is evaluated; every
    / other flag (and the deferral state) must be clear
    .t.check["the per-message flags are clear (inSync set only by this message itself)"; {x~01000b}; gwh "(.gw.i.inLocal; .gw.i.inSync; .gw.i.canDefer; .gw.i.suspended; .gw.i.inCont)"];
 ];
if[not scaled;
    .t.check["with the core alone a plain tier query is served by the one RDB"; {x~"RDB"}; gwh (`.kxgw.query; `rdb; ".ra.procName")];
 ];

.t.section "Summary";
-1 "RESULT pass=",string[.t.pass]," fail=",string .t.fail;
exit $[.t.fail>0; 1; 0];
