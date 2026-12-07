# Unit tests

Pure-logic tests for the core and every component, run by `tests/unit/run-unit.q` without a
stack: no tickerplant, no database, no ports. A suite loads the file under test (or just the
definitions it needs), stubs what that file touches at load time, and asserts through the
`.ut.*` API. Every suite runs in its own child `q` under a wall-clock budget; the parent prints a
summary, writes JUnit XML and exits non-zero on any failure, error or timeout.

The full-stack suites (`core/tests`, `components/*/tests/e2e-test.q`, `tests/oracle`) remain the
behavioural proof of a composed deployment. This layer exists so a change to a validator, a
parser, a query builder or a parameter check is checked in seconds, on any host with `q`,
before the harness runs.

## Running

From the repository root (or with `RA_HOME` pointing at it):

```
q tests/unit/run-unit.q -q                        # every suite
q tests/unit/run-unit.q -suite catalog -q         # suites whose path contains "catalog"
q tests/unit/run-unit.q -suite query-api -q       # one component's suites
q tests/unit/run-unit.q -timeout 60 -q            # per-suite budget in seconds (default 120)
q tests/unit/run-unit.q -junit out/junit.xml -q   # JUnit path (default tests/unit/results/junit.xml)
```

Exit codes: `0` all passed (skips allowed), `1` any fail / error / timeout, `2` no suites found
or not run from the repository root. The whole layer runs in under ten seconds on a laptop.

Results land under `tests/unit/results/` (git-ignored):

| File | What |
| --- | --- |
| `junit.xml` | one `<testsuite>` per suite file, one `<testcase>` per assertion (`classname` = feature, `name` = assertion name); `<failure>`, `<error type="error|timeout">`, `<skipped>` |
| `<path>__<suite>.log` | the child's console output (load errors, backtraces, `.log.*` lines when a core file logs through kx.log) |
| `<path>__<suite>.res` | the child's report table (`.ut.REPORT`) as a q binary file |
| `scratch/<suite>/` | the suite's scratch directory from `.ut.tmpdir[]`, emptied at the start of each run |
| `proclogs/` | where logging.q would put per-process log files; empty because the runner sets `LOG_FILE=0` |

Timeouts are enforced by the parent with `kill -9` after the budget, so a hung suite can never
hang the pipeline. The kill is a plain POSIX `kill`; no `timeout` binary is needed (macOS has
none).

## Where suites live and what they are called

| Code under test | Suite location |
| --- | --- |
| `core/utils/*.q`, `core/src/*.q`, repository-wide contracts | `tests/unit/<name>-test.q` |
| `components/<c>/src/*.q`, `components/<c>/utils/*.q` | `components/<c>/tests/unit/<name>-test.q` |

Discovery is by name: every `*-test.q` directly under those two directory patterns is a suite.
Helper files a suite loads (stubs, fixtures, case files) go in the same directory or in
`tests/unit/fixtures/` without the `-test.q` suffix; they are never run on their own. Current
helpers: `tests/unit/fixtures/catalog.q` (a small valid catalog), `tests/unit/fixtures/main-cases.q`
(the assertions of `main-test.q`), `components/query-api/tests/unit/api-stub.q` (loads
`api.q` + `api-cmp.q` with the catalog, logging and gateway dispatch stubbed, and the real
`.kxgw.entryPoints` / `.kxgw.addEntryPoint` pulled from `core/src/gw.q` with `.ut.loadDefs` so
an extension registers its entry points exactly as on a GW; it also defines `.ut.errDict[name;
input; pattern]`, the assertion for the entry-point error contract — the input **returns**
`` `error`msg!(text;"") `` with the text matching the glob, and a signal is an evaluation error —
and places `content` on `hdb` only and `weatherHeatIndex` on `rdb` only so placement rules can be
asserted; also used by the dual-mode and gpu suites).

## Writing a suite

A suite is an ordinary q file. It is loaded by the child after `.ut` is defined, with the
working directory at the repository root and `RA_HOME` set, so it can reference files as
`.ut.home,"/core/utils/catalog.q"`.

```q
// components/batch-ingest/tests/unit/cellparsers-test.q — what is under test, how it is loaded
// Run through: q tests/unit/run-unit.q -suite cellparsers -q
system"l ",.ut.home,"/components/batch-ingest/utils/cellparsers.q";

.ut.feature ".batch.parse.floats";
.ut.match["space-separated floats -> real vector"; {.batch.parse.floats "1.5 2.5 -3"}; 1.5 2.5 -3e];
.ut.type["result is a real vector"; {.batch.parse.floats "0.1 0.2"}; 8h];
.ut.err["a non-string signals"; {.batch.parse.floats 42}; "type"];
```

Conventions: one feature block per function or behaviour (`.ut.feature` sets the JUnit
classname for the assertions that follow); assertion names read as sentences that state the
rule, so a failure line is self-explanatory; one assertion per rule; negative cases next to the
positive ones. Nothing in a suite may open a port, connect, start a timer that matters, or touch
files outside `.ut.tmpdir[]`.

### `@args`: CLI arguments for the child

A line `// @args -procName UT_MAIN -logLevel debug` anywhere in the suite is appended to the
child's command line, so code that reads `CLI_ARGS` (`.Q.opt .z.x`) at load sees it. Used by
`main-test.q`.

### The `.ut` API

Inputs are evaluated under protection: a **string** is evaluated with `value`, a **function**
is applied to `::`, anything else is taken as the value itself. An evaluation error is recorded
as `error` (never aborts the suite); a predicate mismatch is a `fail`. Prefer nullary lambdas
(`{expr}`) over eager values: `{f[x]}` is evaluated inside the trap, `f[x]` written directly is
evaluated while the suite loads and an error there kills the whole suite.

| Call | Passes when |
| --- | --- |
| `.ut.feature "name"` | (sets the feature for the following assertions) |
| `.ut.match[name; input; expected]` | `result ~ expected` (exact: type, shape, attributes) |
| `.ut.eq[name; input; expected]` | `all raze result = expected` (atoms / same-shape lists; shape mismatch is a fail) |
| `.ut.true[name; input]` / `.ut.false[name; input]` | result is exactly `1b` / `0b` |
| `.ut.null[name; input]` | `all null result` |
| `.ut.type[name; input; t]` | `t = type result` (`8h`, `-11h`, `99h`, `98h` ...) |
| `.ut.err[name; input; pattern]` | the input **signals**, and the signal text matches the glob (`""` or `"*"`: any signal) |
| `.ut.skip[name; reason]` | (records a skip; use for behaviour that needs a GPU, a module or a handle, or for a pinned runtime gap) |

Helpers for conditions and set-up:

| Helper | Does |
| --- | --- |
| `.ut.like[s; pattern]` | glob match for use inside `.ut.true` conditions; handles `"a*b*c"` (q's `like` signals `'nyi` on a second `*` unless the first is leading) and stringifies symbols. `[` keeps its `like` meaning (character class): write `"?x?"` to match a literal `[x]` |
| `.ut.loadDefs[file; names]` | loads only the named top-level definitions from a q file (the line whose trimmed text starts with `name:` plus every line indented deeper than it). For process scripts (`batch.q`, `ingest.q`, `idb.q`, `hdb-gpu-ext.q`) whose pure helpers sit beside CLI parsing, `main.q` and connects. Signals naming any definition it cannot find; a definition written with a space before the colon (`x :v`) is not found |
| `.ut.tmpdir[]` | the suite's scratch directory (created and emptied on first call); for splays, watermark files, schema dirs |
| `.ut.home` | the repository root |
| `.ut.i.str x` | string / symbol / anything to a string (what the runner uses for names and messages) |
| `.ut.REPORT` | the report table so far (`file feature name status msg ms`) |

### Stubbing patterns

The runner defines nothing of the core's; each suite stubs exactly what the file under test
touches at load time. The recurring shapes:

```q
// a core util that logs and may call .ra.fatal (which exits): make fatal signal instead
.ra.home:.ut.home; .ra.fatal:{[m] 'm};
.log.info:{[x]}; .log.warn:{[x]}; .log.error:{[x]};
// ... or record what was logged
LOGS:(); .log.warn:{[m] LOGS,:enlist m};

// the deployment catalog: load the real catalog.q against the fixture
setenv[`CATALOG_FILE; .ut.home,"/tests/unit/fixtures/catalog.q"];
system"l ",.ut.home,"/core/utils/catalog.q";

// CLI arguments a file reads at load
CLI_ARGS:(enlist `procName)!enlist enlist "UT_0";          // enlist: .Q.opt values are lists of strings

// gateway dispatch: record instead of sending (see components/query-api/tests/unit/api-stub.q)
LAST:(); .kxgw.query:{[target;q] LAST::(target;q); `dispatched};
.kxgw.targets:`all`rdb`hdb; .kxgw.tiers:{[] `rdb`hdb};
.kxgw.addTarget / .kxgw.addRoutedTarget                       // as in core/src/gw.q

// a handle: a lambda in place of the int, when the code applies it (TP_H "query")
TP_H::{[q] REG::q; `ok};                                     // (neg TP_H) cannot be stubbed this way: skip those
// kx.rest's .z.ph owner: a lambda returning the HTTP string kx.rest would
.z.ph:{[x] .h.hn["500 Internal Server Error"; `json; .j.j `code`details!("500";"BAD_REQUEST: ...")]};

// a table standing in for a schema file
trade:([] time:`timespan$(); sym:`symbol$(); price:`float$());

// env-driven load-time settings: set, load, assert, reset
setenv[`SEARCH_PARAM_MODE; "strict"]; system"l ",gwext;
```

Load the file under test once at the top; when load-time behaviour itself is under test (an
env mode, a guard that must signal), reload it inside the assertion with the env or globals
changed and restore afterwards. The q-process state is per suite, so one suite's stubs never
leak into another.

### Pitfalls that cost time

- **Char atom vs string.** `"7"` is a char atom, `enlist "7"` and `"77"` are strings. Functions
  that `vs`, `like`, `ss` or `setenv` a value need a string; a CSV or JSON cell is always a
  string, so test with strings (`"AA"`, `enlist "A"`), never one-character literals. The
  same trap sits in `.Q.opt`: `CLI_ARGS` values are lists of strings (`enlist "5"`).
- **Lists of one-char strings.** `("a";"b")` is the string `"ab"`. Write `(enlist "a";enlist "b")`.
- **Symbol literals with hyphens.** `` `batch-ingest `` is `` `batch `` minus `ingest`. Use `` `$"batch-ingest" ``.
- **q's `like`.** `"a*b*c"` signals `'nyi`; `[x]` is a character class. Use `.ut.like` in
  conditions (`.ut.err` already does) and `?x?` for brackets.
- **Eager inputs.** `.ut.match["..."; f[x]; e]` evaluates `f[x]` at load; an error there is a
  suite load error, not an assertion error. Use `{f[x]}`.
- **Top-level `if[...]` blocks.** Do not wrap the body of a suite in one: lambdas inside such a
  block that assign a name also used as a global misbehave at load. Guard, then load a cases
  file (`main-test.q` + `fixtures/main-cases.q`).
- **Globals assigned inside a lambda are locals.** `{X[`a]:1; X:X _ `a}` makes `X` local; use
  `X::` for the assignment or `@[`X; ...]`.
- **Enumerated columns.** A splay read back has `` `sym$`A`B `` (type `20h`); compare
  `value exec sym from t`, and strip attributes with `` `# `` before an exact match.
- **Shelling out to q.** A `system` string that starts with `q ` is intercepted by q as one of
  its own `\` commands; prefix with `env ` or run a shell script. A q grandchild's console
  output does not land in `system`'s pipe: redirect it to a file (`catalog-gen-test.q`).
- **Table literals.** `([] a:1f)` signals `'rank`; columns are lists: `([] a:enlist 1f)`.

### Pinned runtime gaps

When a suite finds behaviour in runtime code that is wrong but out of scope to change, it does
not assert the wrong behaviour as right and does not stay red. It records a `.ut.skip` whose
reason names the finding, and adds a `(Xn repro)` assertion that pins the current behaviour so
the fix flips a visible line. No gap is pinned today: every finding the suites recorded is
fixed, and the labels that remain in assertion names (`R1`, `G1`, `V1` and so on) mark the
regression case of a fixed finding.

### kx.test-native path

When KDB-X's `kx.test` module is installed, the child loads it as `.test` before the suite, so a
suite may use `.test.mock` / `.test.unmock` and the native assertions directly; the rows of
`.test.getReport[]` are counted into the summary as one pass line (their schema is not pinned
here). On hosts without it, nothing changes: `.ut` is self-contained and every suite in the
table below runs the same way. None of the hosts this repository is tested on ships the
module (`` use`kx.test `` answers `notfound: kx.test` on the macOS development hosts and on the
Linux GPU host), so the native path is unexercised and the counts below are `.ut` shim
results. The presence check
looks for `test/` or `test.*` under the module roots `use` resolves (`$QPATH/*/kx`,
`$QHOME/mod/kx`, `~/.kx/mod/kx`, `~/q/mod/kx`), so a missing module never prints `use`'s
path-list noise.

## Unit vs e2e

| Belongs here | Belongs in a full-stack suite |
| --- | --- |
| validation and rejection rules (`.catalog.validate`, `.api.query` params, `.api.qsqlCheck`, search params) | a query travelling GW -> tier -> result |
| builders and parsers (where clauses, parse trees, cell parsers, epoch columns, quote merging) | TP replay, RDB EOD, HDB reload |
| pure file I/O against a scratch root (splay writes, watermark files, int-partition flush and EOD merge) | the same against the real HDB with live readers |
| formatting and routing tables (`/metrics` exposition, `.restgw.tag`, `.tls.dial`) | REST over kx.rest, TLS handshakes |
| manifest and env-fragment contracts | `startup.sh -c ...` composition, launch-time module checks |
| anything that needs kx.ai, kx.cuvs, a GPU, pykx, a peer process: `.ut.skip` with the reason | the component's `tests/e2e-test.q` |

## CI

`.gitlab-ci.yml` runs this layer in its `test` stage, next to the contract tests
(`python3 -m unittest discover -s tests`, which need Python only). The unit job runs
`q tests/unit/run-unit.q -q` and publishes `tests/unit/results/junit.xml` as the job's JUnit
report, so GitLab lists the assertions in the merge-request widget, with the whole results
directory kept as an artifact. It needs a runner that has KDB-X and a licence; the comments in
`.gitlab-ci.yml` say how the job is enabled and how the licence reaches it.

## Current suites

Counts from `q tests/unit/run-unit.q -q` on macOS: 51 suites, 3525 assertions, 3521 passed,
4 skipped, 0 failed, about three minutes of wall time, most of it in the four `*-live-test.q`
suites of intraday-writedown, which start real q processes, and in `wdb-test.q`. A skip is a case that needs
something a unit run does not have (a GPU, a live peer); on a host without kx.ai every case of
`hdb-index-test.q` is a skip as well.

| Suite | Under test | Assertions |
| --- | --- | --- |
| `tests/unit/catalog-test.q` | `core/utils/catalog.q`: validate and every rejection, staging/persisted/allowed/addTier/checkSchemas, validators, and table ownership (`.catalog.claim`, `.catalog.owners`, `.catalog.owner`, `.catalog.owned`; two owners refused) | 96 |
| `tests/unit/catalog-gen-test.q` | `core/utils/catalog-gen.q` CLI: generated catalog, staging detection, validates, usage/missing-dir/no-table exits, the one-table `flip enlist` form (G1 fixed) and its 0/1/2-table and table-plus-staging boundaries | 41 |
| `tests/unit/gw-dispatch-test.q` | `core/src/gw.q` target dispatch (GW-local vs routed), the entry-point registry, the marker, synchronous `.kxgw.queryThen` and chains, replaceable `.kxgw.dispatchThen` | 46 |
| `tests/unit/gw-reconnect-test.q` | `core/src/gw.q` tier reconnect: the `GW_RECONNECT_MS` cadence (N4) | 28 |
| `tests/unit/hooks-timer-test.q` | `core/utils/hooks.q`, `core/utils/timer.q`: ordering, protected evaluation, logging fallbacks | 14 |
| `tests/unit/main-test.q` (+ `fixtures/main-cases.q`) | `core/utils/main.q`: paths, extension resolution/loading, `.main.loadDir`, core version, bootstrap results | 46 |
| `tests/unit/manifests-test.q` | every `components/*/component.q`: fields, types, names, requires graph, semver, core major, kx.* modules, component.env exports, and the table-ownership declaration (`.comp.writers` / `.comp.owns`) with its run-time claim; the manifests are data, not loadable q (documented in the template; launch.sh's sed reader agrees with the suite's parse) | 243 |
| `tests/unit/metrics-test.q` | `core/utils/metrics.q`: samples, escaping/formatting, render, null drop, failing collectors, routes, install | 58 |
| `tests/unit/rdb-eod-test.q` | `core/src/rdb.q` leadership and the fenced end of day: the end-of-day priority (CLI, per-process env, env, role defaults), `.rdb.replayOk` from `.u.rep`, `.rdb.eodClear`, a core TP's `.u.end` (leader saves, follower clears, failure keeps the rows), a fencing TP's `.u.endAs` (leader saves and acks, follower holds), `.rdb.eodHold` / `.rdb.eodConfirmed`, the save of a held day by a newly elected leader, the pending ack re-sent on reconnect, the overdue-hold report, the HDB list announced only to a TP that consumes it; the default `.rdb.eod` itself (the save built aside under `stage$` and committed by rename through `core/utils/part.q`, `.owner` on each table, the closure record written last, an empty table never written over an existing partition, a role that owns nothing writes nothing), `.rdb.i.migrate`, and the connect handshake's sixth element (`.rdb.tpInfo`) | 84 |
| `tests/unit/rdb-partition-fill-test.q` | `core/src/rdb.q` `.rdb.fillPartitions` and `.rdb.i.eodTables` against a scratch root written by three writers: stubs made by `core/utils/part.q` (built aside, renamed in, `.stub` marker), strays, idempotence, an existing table directory never touched, the in-place save of a segmented root, the filled root mounted and queried | 37 |
| `tests/unit/rest-test.q` | `core/utils/rest.q`: requireDate, the 500->400 rewrite and its pass-throughs | 121 |
| `tests/unit/tls-test.q` | `core/utils/tls.q`: `.tls.dial` plaintext/TLS/pinned, `.cli.host*` | 23 |
| `tests/unit/tp-bootdate-test.q` | `core/src/tick.q` `.u.bootDate` (the pure rule) and the real `.u.tick` booted on seeded scratch tplog dirs: first start, same day, after midnight, after one and two forced EODs (N1), stray files, EOD then reboot, `-noPersist` | 30 |
| `tests/unit/tp-reconnect-test.q` | the `TP_RECONNECT_MS` fast cadence of `rdb.q` and `rte.q`: parsing, arm/restore, periods left alone, the reconnect timer entry, the two namespaces independent | 22 |
| `components/batch-ingest/tests/unit/batch-helpers-test.q` | `src/batch.q` helpers by definition: delimiter, type string, cell parsers, epoch detection/lock, nullFor, colMap (a missing source column named with the data's columns, B1 fixed), quote merging | 63 |
| `components/batch-ingest/tests/unit/cellparsers-test.q` | `utils/cellparsers.q` | 16 |
| `components/batch-ingest/tests/unit/hdbwrite-test.q` | `utils/hdbwrite.q`, the splay-write primitives every component writer shares, on a scratch HDB with the real `core/utils/part.q`: path helpers, the ownership guard `.hdbw.check` as an allow / refuse matrix over role, table and date (the delegate rule decided by closure records, TP logs and intraday staging), the in-place primitives, the build-aside path (`.hdbw.open` / `.put` / `.commit` / `.abort` / `.write`: the live partition untouched until the commit), `.hdbw.savePart` choosing between the two | 110 |
| `components/doc-ingest/tests/unit/coerce-test.q` | `src/ingest.q` by definition: coercion helpers (string-keyed metadata D2, non-dict guards D3, parsed numeric text D1: all fixed), tokenizer wrapper, collection catalogue rules and persistence, fixed `.rag.*`, `.rag.search`'s failure path against a signalling GW handle | 101 (1 skip: e2e) |
| `components/dual-mode/tests/unit/catalog-ext-test.q` | `src/catalog-ext.q` (default and renamed roles), `.enrich.parseTokens`, hdb-ext path/env helpers | 35 (1 skip: e2e) |
| `components/dual-mode/tests/unit/index-rebuild-test.q` | `src/hdb-ext.q` rebuild policy: every branch of `.hdb.aiu.rebuildDecision`, `.hdb.aiu.verifiedEmpty` under stub/mounted/failing reads, degrade and status | 22 |
| `components/dual-mode/tests/unit/search-params-test.q` | `src/gw-ext.q`: SEARCH_PARAM_MODE permissive/strict, every searchVec/searchTokens check, post-search where, listIndexes, the three entry points registered once | 67 |
| `components/gpu/tests/unit/api-ext-test.q` | `src/api-ext.q` routing and searchParams validation; `hdb-gpu-ext.q` env/searchParams/collapse helpers, the boolean env reader (G2 fixed) and the q normalise fallback with a stubbed `.cuvs.cagra.normalize` (G3 fixed); dual-mode's entry points survive the load | 66 (1 skip: CAGRA, needs a GPU) |
| `components/intraday-writedown/tests/unit/catalog-ext-test.q` | `src/catalog-ext.q`: the `idb` tier, placement, the validator, and the claim of the persisted tables for the writer role `wdb` (the core RDB owns nothing and never saves) | 22 |
| `components/intraday-writedown/tests/unit/eod-fill-test.q` | the WDB's end-of-day merge (`src/wdb.q`, `.wdb.mergeDay`) against a root another writer wrote to: after the merge every date partition carries every catalog-partitioned table (`.part.end` stubs the new date before its one rename, `.part.fill` back-fills the others), the mounted root queries every table on every date | 13 |
| `components/mcp/tests/unit/errors-test.q` | `utils/errors.py` error-dict and tier-result classification | 18 |
| `components/mcp/tests/unit/gating-test.q` | the MCP tool contract in the sources: `REQUIRES_<CAP>` flags, the registry's capability table and probes, direct entry-point dispatch, `mcp.sh` scoped to one stack, `restart.sh MCP` waits for `/health`; `settings.py` reads the server's own `.env` with the dotenv source filtered to the `KDBX_*` prefix and a case-insensitive `log_level`; runs `mcp-tests/test_gating.py` and `mcp-tests/test_settings.py` when the server venv exists | 37 |
| `components/mcp/tests/unit/manifest-test.q` | manifest, component.env exports/defaults, scripts, vendored server | 18 |
| `components/query-api/tests/unit/qsql-check-test.q` | `.api.qsql` allowlist walk, builders (an unresolved name dropped with a warning, Q1; the namespace `::` entry excluded, Q2), `.func` namespace, dispatch rules | 102 |
| `components/query-api/tests/unit/query-build-test.q` | schema registry, casts, where clauses (built and executed), buildQuery, `.api.query`, `.api.meta`, `api-cmp.q` (executed) | 165 |
| `components/query-scaling/tests/unit/failover-test.q` | `src/tp-ext.q`: the registration spec, the election order (alive, ready, non-null priority; priority, shortlex name, handle), leadership following readiness, the strict-priority preemption rule and pins, stale rows superseded, promotion with the union of announced HDB lists, the close-hook failover, the fenced `.u.end` / `.u.eodAck` / `.u.eodConfirmed` protocol, the re-issue of an unconfirmed day to the next leader (failed or dead saver, no leader at all, a slow save never re-issued), the ack timeout and `.u.qs.resolveEod`, the intraday-writedown composition orders (F2, F4-F7), and the composition as deployed (a replica that sheds registers ineligible: nobody is promoted while the writedown RDB is down, the day is held and re-issued to it on return) | 127 |
| `components/query-scaling/tests/unit/rest-tag-test.q` | `.restgw.tag` | 29 |
| `components/query-scaling/tests/unit/routing-test.q` | query-scaling dispatch: the direct-call rule per message shape, GW-local vs routed, `.kxgw.queryThen` steps and chains, the synchronous safety net and its warning, callback/timeout/cancel/QR-loss/client-gone cleanup | 100 |
| `components/query-scaling/tests/unit/tp-state-names-test.q` | `src/tp-ext.q` TP state naming | 56 |
| `components/dual-mode/tests/unit/hdb-index-test.q` (+ `hdb-index-cases.q`, `hdb-index-skips.q`) | `src/hdb-ext.q` loaded whole, three times (data-only HDB, vector writer, reader) over an in-memory `vectors` corpus with the real `ai_utilities.q` and kx.ai under a scratch AIUROOT: settings and AIUROOT derivation, the first HNSW + BM25 build and persist, `.hdb.search` / `.hdb.searchTokens` result shape and ordering (CS ranks by similarity descending), the `.hdb.searchBackends` seam, BM25 persist/load/corrupt file, a simulated restart (keep), stale -> rebuild, the B2 guard as executed (0 live rows or a failing read -> the persisted index served degraded; nothing persisted -> unavailable), verifiably empty -> empty rebuild, no row of the configured width, incremental dense and BM25 appends (noccurs repair, idempotence, fallbacks), BM25 loadOrBuild, efSearch, the afterLoad hook, the reader's load-only split and its lag / empty / failed-load decisions, the retry timer, `.hdb.indexList` sources (one bare row, a dict row, a table, enlisted rows, malformed rows), the metrics collector; the fixed V1/V2/V3 defects, the empty BM25 index over a verifiably empty role, a non-table AIU image on writer and reader, a backend success envelope without a table. Every case is a skip when kx.ai is absent | 176 |
| `components/doc-ingest/tests/unit/insert-search-test.q` | `src/ingest.q` by definition with the real `hdbwrite.q` splay writer into a scratch HDB root: `.rag.insert` (content then vectors partitions, the on-disk rows and provenance, payload shapes, the empty batch, cross-batch resends appended, in-batch duplicate / empty / single-string ids, dimension and length rejections leaving the partitions untouched, the two write failures and what each commits), `.rag.search` over a lambda GW handle (request shape, hit order kept from the dense search, the content join and its provenance, every empty-hit path, the failed join degrading to hits without text/provenance with the GW's `error` text logged: the fixed D4/D5), `.rag.getDocuments*`, `.ingest.hdbTargets`, `.ingest.i.refreshOne` disarm/refresh/restore against lambda handles, `.ingest.refreshHDBs` no-target and unreachable guards | 93 (1 skip: live HDB handles) |
| `tests/unit/sub-test.q` | `core/utils/sub.q`, the shared TP subscriber, with the wire stubbed at its seams (`.sub.i.open` / `.sub.i.close` for the `hopen` / `hclose` keywords, `.sub.i.send`, `.sub.i.from` for `.z.w`): option validation and defaults, the sym-union rule and `.sub.extend` (resubscribe only when live), connect / handshake / retries / `required` fatal / a handshake the TP rejects, disconnect through `.hooks.pc` and the reconnect timer with the `TP_RECONNECT_MS` cadence, routing of the root `upd` by handle, to a process's own `upd`, and the unhandled case, reset before replay (default, custom, failing, never for `none`), replay from a fixture TP log written in the suite (the `.u.i` cap, the sym filter, a malformed row counted as bad, a missing log, a `-noPersist` TP, a corrupt tail, custom replay with and without a log), `.u.end` chained before every `onEnd` and re-chained after a late definition, the `.sub.status[]` shape and the `sub_*` collector through `.metrics.render` | 103 |
| `tests/unit/part-test.q` | `core/utils/part.q`, the partition primitives every writer shares, on date-partitioned, int-partitioned and segmented scratch roots: stubs (`.part.stub`, `.part.scan`, `.part.fillFrom` / `.part.fill`, `.part.sweep`: an existing table directory is never modified, losing a race is not an error), the sym file (`.part.ensureSym`), the owner's build-aside commit (`.part.begin` / `.end` / `.write` / `.abort` / `.touch`), the ownership rule (`.part.check`, `.part.isOpen`, the `.owner` and `.stub` markers, the batch delegate), the closure record, the sweep of dead and old builds, the migration of a pre-1.5 root, and the q rule it rests on (`\l` skips names ending in `$`); both windows of the stub race made deterministic | 199 |
| `tests/unit/part-race-test.q` | `core/utils/part.q` under a real two-process race (`fixtures/part-race-worker.q`): a table's owner writing its first rows of a date while another process creates the empty table for the same date, in both orders and with three kinds of first write (`.hdbw.savePart`, in-place `.Q.dpft`, in-place `set`); every owner row present exactly once, no error on either side, nothing left under `stage$` | 61 |
| `tests/unit/sym-init-test.q` | the HDB sym file the launcher creates (`ra_ensure_sym` in `core/scripts/lib/launch.sh`) seen from q: a valid empty symbol list, `.Q.en` extends it, the temp and lock names are invisible to `\l`, and N concurrent first writers of a fresh HDB (`fixtures/sym-writer.q`) lose nothing | 14 |
| `tests/unit/wdb-tp-test.q` | `components/intraday-writedown/src/tp-ext.q`, the tickerplant side of the standalone saver: the saver registry (`.u.wdb.claim`, `.u.wdb.reg`: one saver at a time, eviction of a silent one, epochs, the `wdb-ahead` refusal, the closed-date relay, the deferred shed), the cut relay (`.u.wdb.mark`, `.u.wdb.flushed`), the heartbeat, the end-of-day acknowledgement and its relay, `.u.subInfo`, the replaced `.u.end`, the close hook, the overdue report, the metrics, the `-noPersist` message counter | 103 |
| `tests/unit/wdb-rdb-query-test.q` | `components/intraday-writedown/src/rdb-query.q`, the RDB extension of the query roles under the WDB: what the file requires at load, the refusing `.rdb.eod`, cuts and sheds by message index (`.rdb.cut` / `.rdb.shedTo`), the counting replay that keeps flushed messages out of memory, the capped end-of-day hold, the release of held days the WDB has closed, telling the IDB the day | 129 |
| `components/batch-ingest/tests/unit/batch-ownership-test.q` | `src/batch.q` as a writer under per-table ownership, run as the real one-shot process against a scratch HDB, schema directory and catalog: its own table on any date; another role's table refused on the current and on a closing day before the file is read (exit 3, nothing written); the delegate rule on a closed and on a historical date; `-mode append` and `-mode overwrite` | 66 |
| `components/doc-ingest/tests/unit/ownership-test.q` | the component's table-ownership claim (`src/catalog-ext.q`) against the real `core/utils/catalog.q` and dual-mode's catalog extension: the claim in either load order, a conflicting claim refused at validation, the guard as each writer role sees the two role tables, and the listener's start-up refusal without the claim | 23 |
| `components/dual-mode/tests/unit/enrich-ownership-test.q` | `src/enrich-load.q` as a writer under per-table ownership, run as the real one-shot process (writer role `batch`): the role tables as its own without document ingest; with another role claiming them, refused on the current and on a closing day before either write (exit 3, both tables untouched); the delegate rule on a closed or historical date; the content check made before the vectors write; `-mode append` / `overwrite`; a stub content partition skipped | 34 |
| `components/intraday-writedown/tests/unit/wdb-test.q` | the WDB (`src/wdb.q`) loaded as a library, with the real catalog, `core/utils/part.q`, disk and TP log files, and a faked tickerplant, IDB, HDB, clock and fault points: taking the saver role and the lease, recovery of unclosed days from the TP log, the flush and its cuts, the end-of-day merge and closure record, a hung or refusing IDB, restarts at each fault point, migration of an older staging layout, an unrelated process with a matching command line | 331 |
| `components/intraday-writedown/tests/unit/idb-test.q` | the IDB (`src/idb.q`) loaded as a library against the real staging layout: the current day only, the cold-start date, incremental loads bound by `hi`, numeric partition order, the full reload when a name disappears, `wip/` and malformed names never read, a failed sym read keeping the tables | 38 |
| `components/intraday-writedown/tests/unit/hooks-wait-test.q` | `scripts/hooks.sh` `comp_intraday_writedown_wait_saver`, sourced into a real bash: under `REALTIME_PERSIST=0` the launcher holds the feed until the WDB has registered (`state=registered` in `<IDB_DIR>/.saver`), not merely claimed | 5 |
| `components/intraday-writedown/tests/unit/wdb-live-test.q` | the WDB against real peers (four q processes: a stand-in tickerplant running the real `tp-ext.q`, the real `idb.q`, two real `wdb.q`): a second WDB refused before it recovers or merges anything; a hung IDB (SIGSTOP) never blocks the flush or the end of day | 18 |
| `components/intraday-writedown/tests/unit/wdb-lease-live-test.q` | the saver lease between real processes sharing one disk: a tickerplant restart during a merge does not let a WDB on another host merge the same day; a saver that hangs in a merge, is evicted and resumes does not replace the new saver's tables; a holder cut off from the tickerplant for longer than the idle limit keeps its lease moving | 34 |
| `components/intraday-writedown/tests/unit/wdb-lease-fault-live-test.q` | the saver lease when something is wrong with it: a lease directory that cannot be written (the WDB claims nothing, says why, and takes the role once it can), `.wdb.resetDay` on a standby, a holder alive but unreachable from the tickerplant (kept until `.wdb.breakLease[]`), a same-host WDB that cannot examine the holder's pid (it waits) | 26 |
| `components/intraday-writedown/tests/unit/rdb-idb-live-test.q` | a query RDB (the real `rdb-query.q`) against a real IDB that is slow or hung: the IDB load after a tickerplant connect is asynchronous and bounded, so the `rdb` tier keeps answering; a late load is reported and the IDB is told again | 16 |
