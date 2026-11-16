// core/tests/fixtures/gw-local-target.q — GW extension fixture for the target-routing test
//
// Registers one target of each kind so gw-local-target-test.q can prove, with the core alone
// and with query-scaling attached, that a GW-local target answers in the GW and a routed one
// goes to the workers, and that a GW-local handler composing on a tier result through
// .kxgw.queryThen (core 1.2.0) gives the same reply under both strategies without blocking the
// deferred GW. Attach it through the env file of a harness run:
//   RA_EXT_GW=core/tests/fixtures/gw-local-target.q
// (a component's hooks.sh appends its own GW extension after it, so query-scaling's gw-ext.q
// replaces the dispatch strategy after these registrations — the order a deployment has).

// GW-local, no tier involved: who ran it and the query it was given
.kxgw.addTarget[`fixtureEcho; {[q] `target`proc`echo!(`fixtureEcho; `$.ra.procName; q)}];

// GW-local, composes on a tier result: .kxgw.queryThen hands the result to the continuation,
// whose return value is the reply. Under query-scaling the worker runs q while the GW serves
// other clients; with the core alone the continuation runs at once.
.kxgw.addTarget[`fixtureCount; {[q] .kxgw.queryThen[`rdb; q; {[r] `via`proc`n!(`gwLocal; `$.ra.procName; r)}]}];

// GW-local, a two-step chain: the first continuation returns a second .kxgw.queryThen
.kxgw.addTarget[`fixtureChain; {[q]
    .kxgw.queryThen[`rdb; q; {[q;r1] .kxgw.queryThen[`hdb; q; {[r1;r2] `via`steps!(`gwLocal; (r1;r2))}[r1]]}[q]]}];

// GW-local, a continuation that signals: the client must get the signal, nothing may leak
.kxgw.addTarget[`fixtureCbBoom; {[q] .kxgw.queryThen[`rdb; q; {[r] 'fixtureCbBoom}]}];

// GW-local, a slow tier query behind queryThen (the test sends a sleep): under query-scaling
// the GW must keep answering other clients while the worker sleeps
.kxgw.addTarget[`fixtureSlow; {[q] .kxgw.queryThen[`rdb; q; {[r] `via`n!(`gwLocal; r)}]}];

// GW-local through queryThen onto another GW-local target that itself defers: the outer
// continuation must run on the inner one's final value
.kxgw.addTarget[`fixtureOuter; {[q] .kxgw.queryThen[`fixtureCount; q; {[r] `outer`inner!(`gwLocal; r)}]}];

// GW-local, wraps an `all fan-out through queryThen
.kxgw.addTarget[`fixtureAll; {[q] .kxgw.queryThen[`all; q; {[r] `via`tiers!(`gwLocal; r)}]}];

// GW-local, the pre-1.2.0 pattern kept on purpose: a plain nested .kxgw.query. Under
// query-scaling this is the synchronous safety net (correct value, GW blocked, warning logged
// naming .kxgw.queryThen); the suite asserts it still answers from the GW's own connection.
.kxgw.addTarget[`fixtureNested; {[q] `via`proc`n!(`gwLocalSync; `$.ra.procName; .kxgw.query[`rdb; q])}];

// GW-local handler that fails: the signal must reach the client and leave the GW usable
.kxgw.addTarget[`fixtureBoom; {[q] 'fixtureBoom}];

// Routed: this handler is only the fallback of the core's synchronous strategy. With
// query-scaling the target goes to a worker, which has no .qp.handlers[`fixtureRouted] and so
// answers `error`msg!("Unknown target: fixtureRouted";"") — the documented contract, asserted
// by the suite.
.kxgw.addRoutedTarget[`fixtureRouted; {[q] `via`proc!(`gwFallback; `$.ra.procName)}];

.log.info["Fixture gw-local-target.q: fixtureEcho fixtureCount fixtureChain fixtureCbBoom fixtureSlow fixtureOuter fixtureAll fixtureNested fixtureBoom (GW-local), fixtureRouted (routed)"];
