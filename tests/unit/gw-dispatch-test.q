// tests/unit/gw-dispatch-test.q — core/src/gw.q: target registration and the synchronous dispatch
//
// Loads the core GW standalone: -noRest 1 (no kx.rest), tier ports nobody listens on (the
// connects fail with a warning — the GW's documented start-ahead-of-the-databases behaviour),
// the sample analytics dir only because the argument is required. No stack. The tier call
// .kxgw.i.one is stubbed where the test is about what dispatch hands it.
// Run through: q tests/unit/run-unit.q -suite gw-dispatch -q
// @args -noRest 1 -rdbPort 1 -hdbPort 2 -analyticsDir samples/analytics
home:$[count h:getenv`RA_HOME; h; first system"pwd"];
setenv[`RA_EXT_GW; ""];                          / a developer's shell must not attach anything
system"l ",home,"/core/src/gw.q";

.ut.feature "target registration";
.ut.match["core targets are all + the tiers, in registration order"; {.kxgw.targets}; `all`rdb`hdb];
.ut.match[".kxgw.tiers[] is the registered tiers"; {.kxgw.tiers[]}; `rdb`hdb];
.ut.match["no handlers by default"; {count .kxgw.handlers}; 0];
.ut.match["no routed targets by default"; {.kxgw.routed}; `symbol$()];
.kxgw.addTarget[`echo; {[q] (`echo;q)}];
.ut.true["addTarget adds the target to .kxgw.targets"; {`echo in .kxgw.targets}];
.ut.true["addTarget registers the handler"; {`echo in key .kxgw.handlers}];
.ut.false["addTarget does not mark the target routed"; {`echo in .kxgw.routed}];
.kxgw.addRoutedTarget[`rt; {[q] (`routed;q)}];
.ut.true["addRoutedTarget adds the target to .kxgw.targets"; {`rt in .kxgw.targets}];
.ut.true["addRoutedTarget registers the (fallback) handler"; {`rt in key .kxgw.handlers}];
.ut.match["addRoutedTarget marks the target routed"; {.kxgw.routed}; enlist `rt];
.kxgw.addTarget[`echo; {[q] (`echo2;q)}];
.kxgw.addRoutedTarget[`rt; {[q] (`routed;q)}];
.ut.match["re-registering does not duplicate targets"; {.kxgw.targets}; `all`rdb`hdb`echo`rt];
.ut.match["re-registering does not duplicate routed"; {.kxgw.routed}; enlist `rt];
.ut.match["re-registering replaces the handler"; {.kxgw.query[`echo; 1]}; (`echo2;1)];
.ut.true["a tier is not a handler target"; {not any `rdb`hdb`all in key .kxgw.handlers}];

.ut.feature ".kxgw.query target validation";
.ut.match["unknown target -> error dictionary, never a signal"; {key .kxgw.query[`nope; "1"]}; `error`msg];
.ut.true["the message names the target and the accepted ones";
    {(.kxgw.query[`nope; "1"]`error) like "Unknown target: nope; expected one of all, rdb, hdb, echo, rt"}];
.ut.match[".restgw.query is the same entry point"; {.restgw.query[`nope; "1"]}; .kxgw.query[`nope; "1"]];

.ut.feature "synchronous dispatch of handlers";
.ut.match["a GW-local handler runs in the GW and gets the query as-is"; {.kxgw.query[`echo; `a`b!1 2]}; (`echo2; `a`b!1 2)];
.ut.match["a routed handler runs too: with no workers it is the implementation"; {.kxgw.query[`rt; "xq"]}; (`routed;"xq")];
.kxgw.addTarget[`boom; {[q] 'bang}];
.ut.err["a handler's signal propagates to the caller"; {.kxgw.query[`boom; 1]}; "bang"];

.ut.feature "tier dispatch with no live connection";
.ut.match["one tier -> No available <TIER>"; {.kxgw.query[`rdb; "1"]}; `error`msg!("No available RDB";"")];
.ut.match["all -> one error slot per tier, the call itself succeeds"; {.kxgw.query[`all; "1"]};
    `rdb`hdb!(`error`msg!("No available RDB";""); `error`msg!("No available HDB";""))];

.ut.feature "tier dispatch with .kxgw.i.one stubbed";
.kxgw.i.one:{[tier;query] (tier;query)};
.ut.match["one tier -> .kxgw.i.one[tier;query]"; {.kxgw.query[`rdb; "cq"]}; (`rdb;"cq")];
.ut.match["a parse tree rides through untouched"; {.kxgw.query[`hdb; (count;`t)]}; (`hdb;(count;`t))];
.ut.match["all with an atom query -> tier!result in registration order"; {.kxgw.query[`all; "cq"]}; `rdb`hdb!((`rdb;"cq");(`hdb;"cq"))];
.ut.match["all with a tier!query dictionary -> each tier its own query, keyed in registration order";
    {.kxgw.query[`all; `hdb`rdb!("hq";"rq")]}; `rdb`hdb!((`rdb;"rq");(`hdb;"hq"))];
.ut.match["all with a partial dictionary -> only the named tiers"; {.kxgw.query[`all; enlist[`hdb]!enlist "hq"]}; enlist[`hdb]!enlist (`hdb;"hq")];
.ut.match["all with an unknown tier key -> error, nothing dispatched"; {.kxgw.query[`all; `rdb`idb!("rq";"iq")]};
    `error`msg!("Unknown tier(s) in query dictionary: idb";"")];
.ut.match["result keys equal .kxgw.tiers[]"; {key .kxgw.query[`all; "cq"]}; .kxgw.tiers[]];

.ut.feature "re-entrancy under the synchronous strategy";
.kxgw.addTarget[`wrap; {[q] (`wrapped; .kxgw.query[`rdb; q])}];
.ut.match["a GW-local handler may call .kxgw.query on a tier"; {.kxgw.query[`wrap; "cq"]}; (`wrapped;(`rdb;"cq"))];
.kxgw.addTarget[`wrapAll; {[q] .kxgw.query[`all; q]}];
.ut.match["... or on all"; {.kxgw.query[`wrapAll; "cq"]}; `rdb`hdb!((`rdb;"cq");(`hdb;"cq"))];
.kxgw.addTarget[`wrapRt; {[q] .kxgw.query[`rt; q]}];
.ut.match["... or on a routed target (its handler runs)"; {.kxgw.query[`wrapRt; "cq"]}; (`routed;"cq")];

.ut.feature "entry points (core 1.2.0)";
.ut.match["the core registers .kxgw.query, .kxgw.queryThen and .restgw.query"; {.kxgw.entryPoints}; `.kxgw.query`.kxgw.queryThen`.restgw.query];
.kxgw.addEntryPoint[`.api.query];
.ut.true["addEntryPoint adds a name"; {`.api.query in .kxgw.entryPoints}];
.kxgw.addEntryPoint[`.api.query];
.ut.match["... without duplicates"; {count where .kxgw.entryPoints=`.api.query}; 1];

.ut.feature ".kxgw.queryThen under the synchronous strategy";
.ut.match["the deferred marker is a tagged dictionary"; {.kxgw.deferred}; enlist[`.kxgw.deferred]!enlist 1b];
.ut.true["isDeferred recognises it"; {.kxgw.isDeferred .kxgw.deferred}];
.ut.false["... and nothing else"; {any .kxgw.isDeferred each (1; `.kxgw.deferred; ::; `error`msg!("x";""); enlist[`.kxgw.deferred]!enlist 0b)}];
.ut.match["queryThen runs the dispatch and hands the result to the continuation; its value is returned"; {.kxgw.queryThen[`rdb; "cq"; {[r] (`cb; r)}]}; (`cb;(`rdb;"cq"))];
.ut.match["queryThen over all hands the tier!result dictionary to the continuation"; {.kxgw.queryThen[`all; "cq"; {[r] key r}]}; `rdb`hdb];
.ut.match["a two-step chain evaluates to the last continuation's value"; {.kxgw.queryThen[`rdb; "a"; {[r1] .kxgw.queryThen[`hdb; "b"; {[r1;r2] (r1;r2)}[r1]]}]}; ((`rdb;"a");(`hdb;"b"))];
.ut.match["an unknown target reaches the continuation as the error dictionary"; {key .kxgw.queryThen[`nope; 1; {[r] r}]}; `error`msg];
.ut.err["a signalling continuation signals to the caller"; {.kxgw.queryThen[`rdb; 1; {[r] 'cbBang}]}; "cbBang"];
.ut.match["queryThen onto a GW-local target runs the handler, then the continuation"; {.kxgw.queryThen[`echo; 7; {[r] (`cb; r)}]}; (`cb;(`echo2;7))];
.ut.match["a GW-local handler built on queryThen returns the continuation's value"; {.kxgw.addTarget[`thenWrap; {[q] .kxgw.queryThen[`rdb; q; {[r] (`wrapped; r)}]}]; .kxgw.query[`thenWrap; "cq"]}; (`wrapped;(`rdb;"cq"))];
.ut.true["dispatchThen is replaceable: a strategy that returns the marker is seen by queryThen"; {saved:.kxgw.dispatchThen; .kxgw.dispatchThen:{[t;q;cb] .kxgw.deferred}; r:.kxgw.queryThen[`rdb; 1; {[r] r}]; .kxgw.dispatchThen:saved; .kxgw.isDeferred r}];
