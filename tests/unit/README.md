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
an extension registers its entry points exactly as on a GW; also used by the dual-mode and gpu
suites).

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
reason names the finding and the report that tracks it, and adds a `(Xn repro)` assertion that
pins the current behaviour so the fix flips a visible line. The findings pinned today are listed
in `reports/2026-10-30-contract-unit.md` ("Runtime findings").

### kx.test-native path

When KDB-X's `kx.test` module is installed, the child loads it as `.test` before the suite, so a
suite may use `.test.mock` / `.test.unmock` and the native assertions directly; the rows of
`.test.getReport[]` are counted into the summary as one pass line (their schema is not pinned
here). On hosts without it (the macOS development hosts as of 2026-11), nothing changes: `.ut`
is self-contained and every suite in the table below runs the same way. The presence check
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

`.gitlab-ci.yml` runs two jobs in the `test` stage on every push and merge request:

- `contract` — `python3 -m unittest discover -s tests` on a plain Python image: the manifest and
  load-path contract tests. No q needed.
- `unit` — `q tests/unit/run-unit.q -q`, publishing `tests/unit/results/junit.xml` as the job's
  JUnit report (GitLab shows the assertions in the MR widget) and the whole results directory as
  an artifact. It needs a runner with KDB-X and a licence, so it runs only on pipelines where the
  CI/CD variable `KDBX_RUNNER` is `1` (set it at project or group level once such a runner,
  tagged `kdbx`, exists); otherwise the job is absent and the pipeline does not fail. The
  licence reaches the runner through its own variables (`QLIC` / `KDB_LICENSE_B64`, see the
  comment in the YAML).

The `pages` job is unchanged.

## Current suites

Counts from `q tests/unit/run-unit.q -q` on 2026-11-05 (29 suites, 1349 assertions, 1335 passed,
14 skipped, 0 failed, about 8 s wall).

| Suite | Under test | Assertions |
| --- | --- | --- |
| `tests/unit/catalog-test.q` | `core/utils/catalog.q`: validate and every rejection, staging/persisted/allowed/addTier/checkSchemas, validators | 51 |
| `tests/unit/catalog-gen-test.q` | `core/utils/catalog-gen.q` CLI: generated catalog, staging detection, validates, usage/missing-dir exits | 24 (1 skip: G1) |
| `tests/unit/gw-dispatch-test.q` | `core/src/gw.q` target dispatch (GW-local vs routed), the entry-point registry, the marker, synchronous `.kxgw.queryThen` and chains, replaceable `.kxgw.dispatchThen` | 46 |
| `tests/unit/hooks-timer-test.q` | `core/utils/hooks.q`, `core/utils/timer.q`: ordering, protected evaluation, logging fallbacks | 14 |
| `tests/unit/main-test.q` (+ `fixtures/main-cases.q`) | `core/utils/main.q`: paths, extension resolution/loading, `.main.loadDir`, core version, bootstrap results | 46 |
| `tests/unit/manifests-test.q` | every `components/*/component.q`: fields, types, names, requires graph, semver, core major, kx.* modules, component.env exports | 172 (1 skip: M1) |
| `tests/unit/metrics-test.q` | `core/utils/metrics.q`: samples, escaping/formatting, render, null drop, failing collectors, routes, install | 58 |
| `tests/unit/rdb-partition-fill-test.q` | `core/src/rdb.q` `.rdb.fillPartitions` and `.rdb.i.eodTables` against a scratch root written by three writers: stubs, strays, idempotence, the filled root mounted and queried | 24 |
| `tests/unit/rest-test.q` | `core/utils/rest.q`: requireDate, the 500->400 rewrite and its pass-throughs | 28 (1 skip: R2) |
| `tests/unit/tls-test.q` | `core/utils/tls.q`: `.tls.dial` plaintext/TLS/pinned, `.cli.host*` | 23 |
| `tests/unit/tp-reconnect-test.q` | the `TP_RECONNECT_MS` fast cadence of `rdb.q` and `rte.q`: parsing, arm/restore, periods left alone, the reconnect timer entry, the two namespaces independent | 22 |
| `components/batch-ingest/tests/unit/batch-helpers-test.q` | `src/batch.q` helpers by definition: delimiter, type string, cell parsers, epoch detection/lock, nullFor, colMap, quote merging | 60 (1 skip: B1) |
| `components/batch-ingest/tests/unit/cellparsers-test.q` | `utils/cellparsers.q` | 16 |
| `components/batch-ingest/tests/unit/hdbwrite-test.q` | `utils/hdbwrite.q`: append/finalise/savePart/clearPartition on a scratch HDB | 23 |
| `components/doc-ingest/tests/unit/coerce-test.q` | `src/ingest.q` by definition: coercion helpers, tokenizer wrapper, collection catalogue rules and persistence, fixed `.rag.*` | 74 (3 skips: D2, D3, e2e) |
| `components/dual-mode/tests/unit/catalog-ext-test.q` | `src/catalog-ext.q` (default and renamed roles), `.enrich.parseTokens`, hdb-ext path/env helpers | 35 (1 skip: e2e) |
| `components/dual-mode/tests/unit/index-rebuild-test.q` | `src/hdb-ext.q` rebuild policy: every branch of `.hdb.aiu.rebuildDecision`, `.hdb.aiu.verifiedEmpty` under stub/mounted/failing reads, degrade and status | 22 |
| `components/dual-mode/tests/unit/search-params-test.q` | `src/gw-ext.q`: SEARCH_PARAM_MODE permissive/strict, every searchVec/searchTokens check, post-search where, listIndexes, the three entry points registered once | 67 |
| `components/gpu/tests/unit/api-ext-test.q` | `src/api-ext.q` routing and searchParams validation; `hdb-gpu-ext.q` env/searchParams/collapse helpers; dual-mode's entry points survive the load | 46 (3 skips: G2, G3, e2e) |
| `components/intraday-writedown/tests/unit/catalog-ext-test.q` | `src/catalog-ext.q`: idb tier, placement, validator | 15 |
| `components/intraday-writedown/tests/unit/eod-fill-test.q` | the writedown EOD merge against a root another writer wrote to: stubs both ways, fill logged before the reload signal, back-fill on a later day, `-noPersist` untouched, the flush rate limit | 18 |
| `components/intraday-writedown/tests/unit/writedown-test.q` | `rdb-chained.q`, `rdb-writedown.q` (watermark, flush, EOD merge, -noPersist), `idb.q` reload, `tp-ext.q`, guards | 56 (1 skip: IPC relay) |
| `components/mcp/tests/unit/gating-test.q` | the MCP tool contract in the sources: `REQUIRES_<CAP>` flags, the registry's capability table and probes, direct entry-point dispatch, `mcp.sh` scoped to one stack, `restart.sh MCP` waits for `/health`; runs `mcp-tests/test_gating.py` when the server venv exists | 29 |
| `components/mcp/tests/unit/manifest-test.q` | manifest, component.env exports/defaults, scripts, vendored server | 18 |
| `components/query-api/tests/unit/qsql-check-test.q` | `.api.qsql` allowlist walk, builders, `.func` namespace, dispatch rules | 70 |
| `components/query-api/tests/unit/query-build-test.q` | schema registry, casts, where clauses (built and executed), buildQuery, `.api.query`, `.api.meta`, `api-cmp.q` (executed) | 139 (2 skips: Q3, Q4) |
| `components/query-scaling/tests/unit/failover-test.q` | `src/tp-ext.q` registration wrapper (one leader, stale rows superseded), promotion with the union of announced HDB lists, a second failover, the `.u.qs` namespace, `rdb.q`'s loud EOD failure | 40 |
| `components/query-scaling/tests/unit/rest-tag-test.q` | `.restgw.tag` | 13 |
| `components/query-scaling/tests/unit/routing-test.q` | query-scaling dispatch: the direct-call rule per message shape, GW-local vs routed, `.kxgw.queryThen` steps and chains, the synchronous safety net and its warning, callback/timeout/cancel/QR-loss/client-gone cleanup | 100 |
