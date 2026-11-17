// tests/unit/main-test.q — core/utils/main.q: the shared bootstrap. Path helpers (.ra.path /
// .ra.corePath), CLI/env extension-file resolution (.ra.i.extFiles / .ra.loadExtensions /
// .ra.extend), fail-loud directory loading (.main.loadDir), the core version read, the
// log-level and logging configuration it applies, and the bootstrap order's observable results.
// main.q is loaded FOR REAL (it needs kx.log, which ships with KDB-X; the suite skips when it is
// absent) against the fixture catalog with LOG_FILE=0 (console sinks only, set by the runner).
// The cases live in tests/unit/fixtures/main-cases.q and run at top level once main.q is in:
// a top-level if[...] block wrapping lambdas that assign globals does not behave (see README).
// @args -procName UT_MAIN -logLevel debug
// Run through: q tests/unit/run-unit.q -suite tests/unit/main -q
setenv[`RA_HOME; .ut.home];
setenv[`CATALOG_FILE; .ut.home,"/tests/unit/fixtures/catalog.q"];
setenv[`RA_EXT_ALL; ""]; setenv[`RA_EXT_UT_MAIN; ""];
// q truncates signalled text at 254 chars, and the fatal messages end in a path plus the part asserted:
// keep the scratch dir short (pid-scoped, removed at the end) so the result doesn't depend on the checkout depth.
tmp:"/tmp/utm",string .z.i; system"rm -rf ",tmp; system"mkdir -p ",tmp;
LOADED:@[{system"l ",.ut.home,"/core/utils/main.q"; 1b}; ::; {LOADERR::x; 0b}];
if[not LOADED; .ut.skip["main.q did not load (kx.log missing?)"; "main.q load failed: ",LOADERR]];
if[LOADED; system"l ",.ut.home,"/tests/unit/fixtures/main-cases.q"];
system"rm -rf ",tmp;
