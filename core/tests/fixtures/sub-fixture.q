// core/tests/fixtures/sub-fixture.q — a stateful TP subscriber built on the shared helper
// (core/utils/sub.q), the fixture process of sub-fixture-test.q.
//
// It is what a component's own stateful process reduces to: load the schemas, give the
// helper a handler and an end-of-day action, set the timer. It holds the RDB's streaming
// tables and must end up with the RDB's exact per-sym counts after any sequence of its own
// restarts, TP restarts and forced ends of day — which is what the test asserts.
//
// Started by the test (not by the lifecycle scripts) with:
//   q core/tests/fixtures/sub-fixture.q -p $SUB_PORT -tpPort $TICK_PORT -schemaDir <dir> -procName SUBFIX

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

.log.info["Initializing the subscriber fixture"];
.main.loadDir["Schema"; first CLI_ARGS`schemaDir];

// @desc The tables held (the RDB's streaming set), the ends of day seen, the connects made
.fix.tables:`energy`weather`weatherHeatIndex;
.fix.ends:`date$();
.fix.connects:0;

// @desc The handler: rows arrive as a table, live and replayed alike
.fix.upd:{[t;x] t insert x};

// @desc Per-sym row counts of every held table (what the test compares with the RDB)
.fix.counts:{[] .fix.tables!{exec count i by sym from value x} each .fix.tables};

// Default replay (`log): the day's TP log is replayed at every connect after the default
// reset emptied the tables, so a restart or a TP restart never loses or doubles a row. On a
// -noPersist TP the helper reports replay=skipped (no tplog) and the fixture is live-only.
.sub.add[`tp; `tables`handler`onEnd`onConnect!(
    .fix.tables; .fix.upd;
    {[d] .fix.ends,:d; {@[`.;x;0#]} each .fix.tables; .log.info[("fixture: end of day %s, tables cleared"; string d)]};
    {[h] .fix.connects+:1})];

if[not system"t"; system"t 60000"];
if[null .sub.h`tp; .sub.fastOn[]];
.log.info[("Subscriber fixture initialized on port [%s]"; `long$first system"p")];
