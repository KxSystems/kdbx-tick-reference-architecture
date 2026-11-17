# 2026-11-05 — unit layer: the known failures from the 2026-11-04 checkpoint

Scope: `q tests/unit/run-unit.q -q` and `python3 -m unittest discover -s tests`, no stack.
Branch `architecture-decomposition-by-component`, nothing committed.

Before: 1223 assertions, 1205 passed, 2 failed, 5 errors, 11 skipped (FAIL).
After: 1320 assertions, 1306 passed, 0 failed, 0 errors, 14 skipped (PASS); python 35/35 OK.
(The extra 97 assertions are the two suites that could not load before plus the ones added below.)

## 1. dual-mode `search-params-test.q` and gpu `api-ext-test.q` failed to load

Cause: both suites take `api.q` through `components/query-api/tests/unit/api-stub.q`, whose
gateway stub predates core 1.2.0. `components/dual-mode/src/gw-ext.q` now calls
`.kxgw.addEntryPoint` at load (as does `components/query-api/src/gw-ext.q`), so the load
signalled `.kxgw.addEntryPoint` and every assertion after it errored.

Fix (test stub, not product code): `api-stub.q` loads the two real one-line definitions from
`core/src/gw.q` with `.ut.loadDefs["core/src/gw.q"; `.kxgw.entryPoints`.kxgw.addEntryPoint]`,
so an extension registers exactly as it does on a GW (distinct, order-preserving) instead of
against a hand-written copy. No other unit stub of gw.q exists: `routing-test.q` and
`gw-dispatch-test.q` load the real `core/src/gw.q`.

Added: `search-params-test.q` asserts `.api.searchVec`.api.searchTokens`.api.listIndexes` reach
`.kxgw.entryPoints`, once each although the suite reloads gw-ext.q several times;
`api-ext-test.q` asserts they survive loading the gpu `api-ext.q`. Query-api's own
`gw-ext.q` is not unit-loadable (it needs `.main.loadDir` and a schema dir) and is not loaded by
the stub; its registration is covered by `core/tests/fixtures/gw-local-target-test.q` and
`tests/unit/gw-dispatch-test.q` (the core's own names). `query-build` (139) and `qsql-check`
(70) still load and pass with the changed stub.

## 2. query-scaling `failover-test.q` — the two open assertions

### (a) "... and logged the peer list" — the test was wrong

`.u.qs.promote` (tp-ext.q) reports the peer list it handed the new leader with `.log.info`
(`"Promoted RDB on handle %d reloads %d HDB peer(s) at EOD: %s"`); the promotion itself is
already a `.log.warn`. The suite stubbed `.log.info` to a no-op, so the line could never be
seen. The level is right for what it is (detail under a warn that already announces the
event), so the stub now captures info into `LOGS` like warn and error. Every other `logged`
check in the suite is a positive check, and every `.log.info` call in the rdb.q definitions
the suite loads (`.u.end`, `.rdb.addHdb`) is a string or a format list the stub's joiner
handles, so nothing else moved.

### (b) "closing the promoted leader promotes ... the returned core RDB" — the test was wrong

Sequence: `RDB` leader on 40i, followers `RDB_0` 41i and `RDB_1` 42i; close 40i promotes 41i;
`RDB` reconnects on 43i and is correctly registered as a follower; close 41i. The alive
candidates in `.u.RDB_CONNECTIONS` key order are 42i (`RDB_1`) then 43i (`RDB`), and
`.u.failoverRDB` takes `first cands`. That is exactly the documented policy — tp-ext.q header
"the first alive follower is promoted", README line 125 "promotes the first alive follower" —
and the registry does not even record the role a process *asked* for (only the flag it was
granted), so a returned `-role leader` RDB cannot have precedence. The expectation `` `RDB `` was
the error; the code is right and was not changed.

The checkpoint's second worry (the promoted row's procName came back as the empty symbol,
suggesting `.u.RDB_CONNECTIONS[newH;`leader]:1b` created a new row) does not reproduce: the
run before any change already returned `` `RDB_1 ``. To pin it, the suite now also asserts the
promotion amended the existing 42i row (leader handle is exactly `,42i`, row count stays 4),
that the returned RDB on 43i is still a follower, and that closing 42i in turn promotes 43i
(`RDB`), with the MAIN_FLAG call sent to 43i.

### Namespace move picked up mid-run (not mine, product change by the e2e agent)

While this work was in progress `components/query-scaling/src/tp-ext.q` moved its helpers from
`.u.i.*` to `.u.qs.*` because tick.q reassigns `.u.i` as the TP message counter at boot (which
would wipe the helpers on a real TP). Behaviour is otherwise identical to the version this
report started from. The suite's seams (`.u.qs.caller`, `.u.qs.rdbCall`, `.u.qs.allHdbPeers`,
`.u.qs.regRDBCore`) follow the rename and a new assertion pins the namespace.

## 3. Everything else

Nothing else failed in either runner. Not touched but worth a docs pass (outside my ownership):
`components/query-scaling/README.md` lines 145-148 still describe the pre-1.2.0 behaviour
("a restart of the original leader registers it as leader again while the promoted follower
keeps MAIN_FLAG"), which the registration wrapper under test now prevents; the resume file's
step 6 docs sweep should catch it.

## Files changed

- `components/query-api/tests/unit/api-stub.q` — real `.kxgw.entryPoints` / `.kxgw.addEntryPoint` via `.ut.loadDefs`
- `components/dual-mode/tests/unit/search-params-test.q` — 2 entry-point assertions
- `components/gpu/tests/unit/api-ext-test.q` — 1 entry-point assertion
- `components/query-scaling/tests/unit/failover-test.q` — capture `.log.info`; corrected second-failover expectation plus 3 follow-on assertions; `.u.i` -> `.u.qs` seams; 1 namespace assertion
- `reports/2026-11-05-unit-known-failures.md` — this file

## 4. Unit coverage for F1 (later on 2026-11-05): `tp-state-names-test.q`

F1 (`reports/2026-11-05-e2e-verification.md`): query-scaling's `tp-ext.q` kept its helpers under
`.u.i.*`; `core/src/tick.q` runs `.ra.extend[]` first and then `.u.tick` -> `.u.ld` assigns
`i::j::-11!(-2;L)`, replacing the dictionary with a long, so every RDB registration died with
`'caller`. The unit layer was green because the stubbed TP never boots. New suite
`components/query-scaling/tests/unit/tp-state-names-test.q` (51 assertions, 0 skips, ~40 ms):

**Reserved names.** `.u.i .u.j .u.L .u.l .u.d .u.t .u.w` plus anything under them. Read from
the source, not remembered: tick.q's header ("Globals used") documents exactly these seven;
tick.q assigns `.u.i .u.j .u.L .u.l .u.d` (`.u.ld`, `.u.tick`, `.u.endofday`, both `upd`
variants and the timer function), u.q assigns `.u.w .u.t` (`.u.init`). The suite asserts all
three facts with its own scanner, and that the `.u.tick[...]` call sits after `.ra.extend[]`.

**1. Static guard.** A small q scanner (`.tsn.*`, in the suite) strips strings and comments,
tracks `\d`, and lists every assignment target (`name:`, `name::`, `name+:` ...; a bracketed
amend `x[k]:v` is not a definition). It runs over every file the TP loads, derived rather than
listed: the core utils `main.q` loads through `.ra.corePath"utils/..."` (main, timer, hooks,
logging, tls, metrics, catalog) and the `ra_add_ext TP` and early `ra_add_ext ALL` lines of
every `components/*/scripts/hooks.sh` with `$X_DIR` expanded (dual-mode and intraday-writedown
`catalog-ext.q`, intraday-writedown and query-scaling `tp-ext.q`; commented lines skipped, so
`_template` contributes nothing). One assertion per file, 11 today; a new TP or ALL extension
is scanned automatically. The scanner is itself tested: a 15-line bad fixture (reserved names in
a comment, in a string, as `.u.i.caller:`, `.u.j::`, bare `i::j::` and `d+:` under `\d .u`,
`.u.L.x:` with a trailing comment, a bracketed amend, an adverb `/`) yields exactly the expected
clashes and nothing else, and the real `tp-ext.q` with `.u.qs.` rewritten back to `.u.i.` is
flagged on all five helpers — the pre-fix file would have failed the suite.

**2. Behavioural guard.** `tp-ext.q` is loaded as `failover-test.q` loads it (main.q, u.q, the
core `.u.regRDB` keyed on a `CUR` handle, the two `.u.qs` seams stubbed). Then the REAL
`.u.ld` / `.u.tick` / `.u.endofday` are lifted out of tick.q's `\d .u` section (a local
`loadNsDefs`, since `.ut.loadDefs` loads at the root) and `.u.tick["sym"; .ut.tmpdir[]]` runs for
real: no port, no timer, an empty tplog under the suite's scratch directory, replayed to 0.
A probe helper placed under `.u.i` before the boot (the F1 shape) signals its own name
afterwards, nothing can be defined under `.u.i` any more, and `.u.i`/`.u.j` are longs. The
extension's registration path is then exercised post-boot (leader kept, second leader demoted
with the warning, HDB announcements, close -> promotion with MAIN_FLAG then both peers, the
core close hook on the rebuilt `.u.w`), then `.u.endofday[]` rolls date and tplog and the
registration is exercised again.

**Counts.** `q tests/unit/run-unit.q -q`: 1400 assertions in 30 suites, 1386 passed, 0 failed,
0 errors, 14 skipped (the morning's baseline on this tree was already 1349/29, not 1320/23 as in
the brief — other suites landed since; +51 are this suite). `python3 -m unittest discover -s
tests`: 35 OK. `failover-test.q` untouched, 40/40.

**Clash search elsewhere.** `grep` over every `.q`, `.sh`, `.py`, `.md` for `.u.i.`/`.u.j.` and
for assignments to any reserved name (or a child) outside `core/src/tick.q`/`u.q`: nothing in
product code. The hits are the unit stubs' deliberate `.u.t:` (failover-test.q:14, this suite),
this suite's fixture strings, the tp-ext.q header comment, the reports, and `tick/src/tick.q`
and `tick-x/src/tick.q` (tracked copies of the original tickerplant, definers not extensions,
not loaded by the launcher). No other extension defines under a reserved name.

Not done: `tests/unit/README.md`'s "Current suites" table was not extended (docs were out of
scope; the table already lags the tree at 23 suites).

Files: `components/query-scaling/tests/unit/tp-state-names-test.q` (new); this section.
