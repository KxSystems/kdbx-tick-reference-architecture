// components/query-scaling/tests/unit/routing-test.q — the deferred-sync .kxgw.dispatch and
// .kxgw.dispatchThen that src/gw-ext.q installs over the core GW
//
// GW-local targets (.kxgw.addTarget) run in the GW and never reach the QR; routed targets
// (.kxgw.addRoutedTarget), tiers and `all are handed to the QR and the client is suspended —
// but only when the sync message is a direct call of an entry point (.kxgw.entryPoints); any
// other message (a lambda composing on the result) runs synchronously and keeps its own value
// (B8). .kxgw.queryThen defers a GW-local handler's composition: the continuation runs in
// .kxgw.callback, may chain, and its value (or signal) reaches the client once. No stack: the
// GW loads with ports nobody listens on; for the load QR_H is a handle to /dev/null (the
// connect succeeds without a QR); then the seams gw-ext.q exposes are stubbed — .gw.i.send
// records what would go to the QR, .gw.i.suspend (-30!(::)) returns a marker, .gw.i.resume
// records what the client would receive. A client's sync message is simulated by calling the
// installed .z.pg with the message, as q-IPC would.
// Run through: q tests/unit/run-unit.q -suite routing -q
// @args -noRest 1 -rdbPort 1 -hdbPort 2 -analyticsDir samples/analytics -qrPort 3 -reqTimeout 1
home:$[count h:getenv`RA_HOME; h; first system"pwd"];
setenv[`RA_EXT_GW; ""];
system"l ",home,"/core/src/gw.q";
realDial:.tls.dial;
.tls.dial:{[host;port] `:/dev/null};
system"l ",home,"/components/query-scaling/src/gw-ext.q";
.tls.dial:realDial;

SENT:(); RESUMED:(); FALLBACK:0b; WARNS:();
.gw.i.send:{[reqID;query;target] SENT,:enlist (reqID;query;target)};
.gw.i.suspend:{[] `suspended};
.gw.i.resume:{[handle;isError;result] RESUMED,:enlist (handle;isError;result)};
.kxgw.i.one:{[tier;query] (`sync;tier;query)};
realWarn:.log.warn;
.log.warn:{[m] WARNS,:enlist $[10h=type m; m; " " sv {$[10h=type x; x; .Q.s1 x]} each m]};
warned:{[s] any 0<count each WARNS ss\: s};        / did a warning mention s?
reset:{SENT::(); RESUMED::(); FALLBACK::0b; WARNS::(); delete from `REQUESTS;};
withQRDown:{[f] h:QR_H; QR_H::0N; r:@[f; ::; {[e] QR_H::h; 'e}]; QR_H::h; r};
msg:{[x] .z.pg x};                                / a client's sync message
lastReq:{first last SENT};                        / reqID of the last request sent to the QR
answer:{[res] .kxgw.callback[lastReq[]; res]};    / the worker answers the last request
flagsClear:{not any (.gw.i.inLocal; .gw.i.inSync; .gw.i.suspended; .gw.i.canDefer; .gw.i.inCont)};

.ut.feature "the strategies were replaced";
.ut.true["gw-ext.q replaced .kxgw.dispatch and kept the core's as .gw.i.syncDispatch"; {not .kxgw.dispatch ~ .gw.i.syncDispatch}];
.ut.true["gw-ext.q installed .z.pg"; {`pg in key .z}];
.ut.true["QR_H looks live after the load"; {(not null QR_H) and QR_H>0i}];
.ut.match["REQUESTS starts empty, with a continuation column"; {(count REQUESTS; cols REQUESTS)}; (0; `reqID`clientHandle`ts`status`cont)];
.ut.true["every per-message flag starts clear"; flagsClear];

.ut.feature "direct-call rule (.gw.i.directCall)";
.ut.true["a list headed by `.kxgw.query is a direct call"; {.gw.i.directCall (`.kxgw.query; `rdb; "cq")}];
.ut.true["a list headed by the string \".kxgw.query\" (pykx form) is a direct call"; {.gw.i.directCall (".kxgw.query"; `rdb; "cq")}];
.ut.true["a list headed by the function value .kxgw.query is a direct call"; {.gw.i.directCall (.kxgw.query; `rdb; "cq")}];
.ut.true["a string that parses to a .kxgw.query call is a direct call"; {.gw.i.directCall ".kxgw.query[`rdb;\"count t\"]"}];
.ut.true["a direct .kxgw.queryThen call is a direct call"; {.gw.i.directCall (`.kxgw.queryThen; `rdb; "cq"; {x})}];
.ut.false["1+.kxgw.query[...] is not"; {.gw.i.directCall "1+.kxgw.query[`rdb;\"count t\"]"}];
.ut.false["count .kxgw.query[...] is not"; {.gw.i.directCall "count .kxgw.query[`rdb;\"t\"]"}];
.ut.false["a lambda head is not"; {.gw.i.directCall ({.kxgw.query[`rdb;x]}; "cq")}];
.ut.false["a lambda-text head is not"; {.gw.i.directCall ("{.api.query -9!x}"; 0x00)}];
.ut.false["an unregistered function name is not"; {.gw.i.directCall (`.kxgw.tiers; ::)}];
.ut.false["a bare symbol message is not"; {.gw.i.directCall `.kxgw.targets}];
.ut.false["an unparseable string is not"; {.gw.i.directCall "select from"}];
.kxgw.addEntryPoint[`myEntry];
.ut.true["a registered component entry point is a direct call"; {.gw.i.directCall (`myEntry; 1)}];

.ut.feature "GW-local target";
.kxgw.addTarget[`loc; {[q] (`local;q)}];
.ut.match["runs in the GW and answers synchronously"; {reset[]; msg (`.kxgw.query; `loc; `a`b!1 2)}; (`local; `a`b!1 2)];
.ut.match["nothing is sent to the QR"; {count SENT}; 0];
.ut.match["no REQUESTS row is created"; {count REQUESTS}; 0];
.ut.true["the flags are clear afterwards"; flagsClear];
.ut.match["still answers while the QR is down"; {reset[]; withQRDown {msg (`.kxgw.query; `loc; 1)}}; (`local;1)];

.ut.feature "routed target";
.kxgw.addRoutedTarget[`rt; {[q] FALLBACK::1b; `fallbackRan}];
.ut.match["the client is suspended, not answered"; {reset[]; msg (`.kxgw.query; `rt; 7)}; `suspended];
.ut.match["one request went to the QR"; {count SENT}; 1];
.ut.match["... carrying the query and the target"; {1_first SENT}; (7;`rt)];
.ut.type["... keyed by a guid reqID"; {first first SENT}; -2h];
.ut.match["a REQUESTS row tracks it as inflight, with no continuation"; {exec (status;cont) from REQUESTS}; (enlist `inflight; enlist (::))];
.ut.true["... under the reqID that was sent"; {(first first SENT)~first exec reqID from REQUESTS}];
.ut.false["the GW-side fallback handler did not run"; {FALLBACK}];
.ut.match[".kxgw.inflight[] shows the row"; {count .kxgw.inflight[]}; 1];

.ut.feature "tier targets as direct calls";
.ut.match["a tier target is suspended"; {reset[]; msg (`.kxgw.query; `rdb; "cq")}; `suspended];
.ut.match["... and sent to the QR with its target"; {1_first SENT}; ("cq";`rdb)];
.ut.match["a string message that is a direct call is suspended too"; {reset[]; msg ".kxgw.query[`rdb;\"cq\"]"}; `suspended];
.ut.match["... and reaches the QR"; {1_first SENT}; ("cq";`rdb)];
.ut.match["the pykx string-head form is suspended"; {reset[]; msg (".kxgw.query"; `rdb; "cq")}; `suspended];
.ut.match["all is suspended"; {reset[]; msg (`.kxgw.query; `all; "cq")}; `suspended];
.ut.match["... and sent to the QR as all"; {last first SENT}; `all];
.ut.match["a tier!query dictionary rides to the QR unchanged"; {reset[]; msg (`.kxgw.query; `all; `rdb`hdb!("rq";"hq")); SENT[0;1]}; `rdb`hdb!("rq";"hq")];
.ut.true["an unknown target is refused before the QR"; {reset[]; (((msg (`.kxgw.query; `nope; 1))`error) like "Unknown target: nope*") and 0=count SENT}];
.ut.match["QR down -> error, nothing sent"; {reset[]; (withQRDown {msg (`.kxgw.query; `rdb; "cq")}; count SENT)}; (`error`msg!("QR not connected";""); 0)];
.ut.true["the flags are clear after a suspension"; flagsClear];

.ut.feature "B8: a message that composes on .kxgw.query runs synchronously and keeps its value";
.kxgw.i.one:{[tier;query] 41};
.ut.match["1+.kxgw.query[`rdb;...] is 42, not the worker's 41"; {reset[]; msg "1+.kxgw.query[`rdb;\"cq\"]"}; 42];
.ut.match["... nothing went to the QR"; {count SENT}; 0];
.ut.match["... no REQUESTS row"; {count REQUESTS}; 0];
.ut.true["... and a warning named .kxgw.queryThen"; {warned["not a direct call"] and warned["queryThen"]}];
.ut.match["a lambda running two queries gets both"; {reset[]; msg ({(.kxgw.query[`rdb;x]; .kxgw.query[`hdb;y])}; "a"; "b")}; (41;41)];
.ut.match["count of a result is the count"; {reset[]; .kxgw.i.one:{[t;q] 1 2 3}; r:msg "count .kxgw.query[`rdb;\"t\"]"; .kxgw.i.one:{[t;q] 41}; r}; 3];
.ut.match["a direct call right after is deferred again"; {reset[]; msg (`.kxgw.query; `rdb; "cq")}; `suspended];
.ut.match[".kxgw.query from the console (no sync message) runs synchronously, no 'domain"; {reset[]; .kxgw.query[`rdb; "cq"]}; 41];
.ut.match["... sending nothing to the QR"; {count SENT}; 0];
.kxgw.i.one:{[tier;query] (`sync;tier;query)};

.ut.feature "re-entrancy safety net: a GW-local handler that calls plain .kxgw.query";
.kxgw.addTarget[`wrap; {[q] (`wrapped; .kxgw.query[`rdb; q])}];
.ut.match["the nested tier query runs synchronously over the GW's own tier connections"; {reset[]; msg (`.kxgw.query; `wrap; "cq")}; (`wrapped;(`sync;`rdb;"cq"))];
.ut.match["the router is bypassed for it"; {count SENT}; 0];
.ut.match["no REQUESTS row"; {count REQUESTS}; 0];
.ut.true["a warning names .kxgw.queryThen"; {warned["nested in a GW-local handler"] and warned["queryThen"]}];
.ut.true["the flags are clear afterwards"; flagsClear];
.kxgw.addTarget[`wrapAll; {[q] .kxgw.query[`all; q]}];
.ut.match["a nested all fans out synchronously, keyed by tier"; {reset[]; msg (`.kxgw.query; `wrapAll; "cq")}; `rdb`hdb!((`sync;`rdb;"cq");(`sync;`hdb;"cq"))];
.kxgw.addTarget[`wrapRt; {[q] .kxgw.query[`rt; q]}];
.ut.match["a nested routed target runs its GW-side fallback"; {reset[]; msg (`.kxgw.query; `wrapRt; 1)}; `fallbackRan];
.ut.match["... without reaching the QR"; {count SENT}; 0];
.kxgw.addTarget[`boom; {[q] 'bang}];
.ut.err["a failing handler's signal reaches the caller"; {reset[]; msg (`.kxgw.query; `boom; 1)}; "bang"];
.ut.true["... and the flags are cleared"; flagsClear];
.ut.match["a tier query after the failure goes to the QR again"; {reset[]; msg (`.kxgw.query; `rdb; "cq"); count SENT}; 1];

.ut.feature ".kxgw.queryThen: deferred single step";
.kxgw.addTarget[`then; {[q] .kxgw.queryThen[`rdb; q; {[r] (`composed; r)}]}];
.ut.true["the handler returns the deferred marker and the client is suspended"; {reset[]; r:msg (`.kxgw.query; `then; "cq"); .kxgw.isDeferred r}];
.ut.match["one request went to the QR with the tier query"; {(count SENT; 1_first SENT)}; (1; ("cq";`rdb))];
.ut.true["the REQUESTS row carries the continuation"; {100h=type first exec cont from REQUESTS}];
.ut.match["nothing has been sent to the client yet"; {count RESUMED}; 0];
.ut.match["the worker's answer runs the continuation and resumes the client with ITS value"; {answer 42; RESUMED}; enlist (0i;0b;(`composed;42))];
.ut.match["... exactly once, and the row is gone"; {(count RESUMED; count REQUESTS)}; (1;0)];
.ut.true["... flags clear"; flagsClear];
.ut.match["a worker error dictionary reaches the continuation as the result"; {reset[]; msg (`.kxgw.query; `then; "cq"); answer `error`msg!("RDB query failed";"boom"); RESUMED}; enlist (0i;0b;(`composed;`error`msg!("RDB query failed";"boom")))];
.ut.match["queryThen called directly by a client is deferred and its continuation answers"; {reset[]; msg (`.kxgw.queryThen; `hdb; "hq"; {[r] r*2}); answer 21; (1_first SENT; RESUMED)}; (("hq";`hdb); enlist (0i;0b;42))];
.ut.match["queryThen on an unknown target hands the error dictionary to the continuation, nothing sent"; {reset[]; (key msg (`.kxgw.queryThen; `nope; 1; {[r] r}); count SENT)}; (`error`msg; 0)];
.ut.match["queryThen while the QR is down hands the error to the continuation"; {reset[]; withQRDown {msg (`.kxgw.queryThen; `rdb; 1; {[r] (`cb;r)})}}; (`cb;`error`msg!("QR not connected";""))];

.ut.feature ".kxgw.queryThen: two-step chain";
.kxgw.addTarget[`chain; {[q] .kxgw.queryThen[`rdb; q; {[q;r1] .kxgw.queryThen[`hdb; q; {[r1;r2] (`steps; r1; r2)}[r1]]}[q]]}];
.ut.true["step 1 suspends the client"; {reset[]; .kxgw.isDeferred msg (`.kxgw.query; `chain; "cq")}];
.ut.match["step 1 went to rdb"; {1_first SENT}; ("cq";`rdb)];
.ut.match["the first answer chains: step 2 goes to hdb for the same client, the client is not resumed"; {answer 1; (count SENT; 1_last SENT; count RESUMED; exec clientHandle from REQUESTS)}; (2; ("cq";`hdb); 0; enlist 0i)];
.ut.match["step 1's row is gone, step 2's is live"; {(count REQUESTS; (lastReq[])~first exec reqID from REQUESTS)}; (1;1b)];
.ut.match["the second answer resumes the client once with the final value"; {answer 2; (RESUMED; count REQUESTS)}; (enlist (0i;0b;(`steps;1;2)); 0)];
.ut.true["flags clear"; flagsClear];

.ut.feature ".kxgw.queryThen: continuation errors and no double reply";
.kxgw.addTarget[`cbBoom; {[q] .kxgw.queryThen[`rdb; q; {[r] 'cbBang}]}];
.ut.match["a signalling continuation resumes the client with isError=1b and the signal"; {reset[]; msg (`.kxgw.query; `cbBoom; "cq"); answer 1; RESUMED}; enlist (0i;1b;"cbBang")];
.ut.match["... once, row gone, flags clear"; {(count RESUMED; count REQUESTS; flagsClear[])}; (1;0;1b)];
.ut.match["a second callback for the same reqID is ignored (unknown reqID)"; {reset[]; msg (`.kxgw.query; `then; "cq"); id:lastReq[]; .kxgw.callback[id; 1]; .kxgw.callback[id; 2]; (count RESUMED; warned "unknown reqID")}; (1;1b)];
.kxgw.addTarget[`thenTwice; {[q] a:.kxgw.queryThen[`rdb; q; {[r] r}]; b:.kxgw.query[`hdb; q]; (a;b)}];
.ut.match["a handler that dispatches again after suspending runs the second query synchronously (one suspension per message)";
    {reset[]; r:msg (`.kxgw.query; `thenTwice; "cq"); (.kxgw.isDeferred r 0; r 1; count SENT; warned "Synchronous .kxgw.query ")}; (1b; (`sync;`hdb;"cq"); 1; 1b)];
.ut.match["a client message that suspends and then dispatches again runs the second query synchronously";
    {reset[]; .kxgw.addEntryPoint[`twoCalls]; twoCalls::{[q] (.kxgw.query[`rdb;q]; .kxgw.query[`hdb;q])}; r:msg (`twoCalls; "cq"); (r; count SENT; warned "already suspended")}; (((`sync;`rdb;"cq");`suspended); 1; 1b)];   / q evaluates the list right to left: hdb suspends first

.ut.feature ".kxgw.queryThen onto a GW-local target that defers";
.kxgw.addTarget[`outer; {[q] .kxgw.queryThen[`then; q; {[r] (`outer; r)}]}];
.ut.true["the outer handler is deferred through the inner one"; {reset[]; .kxgw.isDeferred msg (`.kxgw.query; `outer; "cq")}];
.ut.match["one request (the inner tier query) is in flight"; {(count SENT; count REQUESTS)}; (1;1)];
.ut.match["the answer runs inner then outer and resumes once"; {answer 5; (RESUMED; count REQUESTS)}; (enlist (0i;0b;(`outer;(`composed;5))); 0)];
.kxgw.addTarget[`outerChain; {[q] .kxgw.queryThen[`chain; q; {[r] (`outer; r)}]}];
.ut.match["the outer continuation follows an inner chain to its final value"; {reset[]; msg (`.kxgw.query; `outerChain; "cq"); answer 1; answer 2; (RESUMED; count REQUESTS)}; (enlist (0i;0b;(`outer;(`steps;1;2))); 0)];
.ut.match["queryThen onto a GW-local target that answers at once runs the continuation at once"; {reset[]; msg (`.kxgw.queryThen; `loc; 3; {[r] (`cb;r)})}; (`cb;(`local;3))];

.ut.feature ".kxgw.queryThen outside a direct-call message runs synchronously";
.ut.match["from the console: the continuation's value is returned"; {reset[]; .kxgw.queryThen[`rdb; "cq"; {[r] (`cb;r)}]}; (`cb;(`sync;`rdb;"cq"))];
.ut.match["... nothing sent, warning logged"; {(count SENT; warned "Synchronous .kxgw.queryThen")}; (0;1b)];
.ut.match["inside a composing client lambda: synchronous, the lambda keeps its value"; {reset[]; msg ({1+.kxgw.queryThen[`rdb; x; {[r] 10}]}; "cq")}; 11];
.ut.match["... nothing sent"; {count SENT}; 0];

.ut.feature "timeout, cancel and QR loss clean the continuation up";
// the dequeue notice to the QR is skipped while QR_H is null, so these run with the handle
// parked (the /dev/null handle cannot take an async list)
qrOff:{[] h:QR_H; QR_H::0N; h}; qrOn:{[h] QR_H::h};
.ut.match["the timeout sweep fails a stale continuation request and drops its row"; {reset[]; msg (`.kxgw.query; `then; "cq"); h:qrOff[]; update ts:.z.P-0D00:01 from `REQUESTS; .timer.funcs[`gwTimeout][]; qrOn h; (RESUMED; count REQUESTS)}; (enlist (0i;1b;"Request timed out"); 0)];
.ut.match["... a late worker answer is then ignored"; {id:lastReq[]; .kxgw.callback[id; 1]; count RESUMED}; 1];
.ut.match["cancel fails the client and drops the row"; {reset[]; msg (`.kxgw.query; `then; "cq"); h:qrOff[]; r:.kxgw.cancel lastReq[]; qrOn h; (r; RESUMED; count REQUESTS)}; (`ok; enlist (0i;1b;"Request cancelled"); 0)];
.ut.match["QR loss fails every in-flight continuation and drops the rows"; {reset[]; msg (`.kxgw.query; `then; "cq"); h:QR_H; .hooks.pc[`gwQr] h; r:(RESUMED; count REQUESTS); qrOn h; r}; (enlist (0i;1b;"QR disconnected, request failed"); 0)];
.ut.match["a departing client's in-flight continuation is dropped without a resume"; {reset[]; msg (`.kxgw.query; `then; "cq"); .hooks.pc[`gwQr] 0i; (count RESUMED; count REQUESTS)}; (0;0)];

.ut.feature "callback for a plain request";
.ut.match["a callback for a tracked reqID resumes the client with the result and drops the row";
    {reset[]; msg (`.kxgw.query; `rdb; "cq"); answer 42; (RESUMED; count REQUESTS)}; (enlist (0i;0b;42); 0)];
.ut.match["a callback for an unknown reqID is ignored"; {reset[]; .kxgw.callback[first -1?0Ng; 1]; count RESUMED}; 0];
.log.warn:realWarn;
