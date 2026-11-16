# Contributing

How to add a component or change the core without breaking anything. Every rule below is
enforced by a script or a test named next to it; the design behind the rules is in
[ARCHITECTURE.md §5](ARCHITECTURE.md#5-the-component-contract), the operator's view in
[OPERATIONS.md](OPERATIONS.md). Custom components live inside the checkout, under
`components/<name>/`, exactly like the shipped ones.

The running example is `energy-alerts`: one q process that subscribes to the TP's `energy`
table, keeps a threshold per meter in memory and answers through a gateway target `alerts`.
It was built from `components/_template` in about an hour; this page is what that hour had to
learn by reading `launch.sh`, `rte.q` and `gw.q`.

## 1. Layout and the contract

```
core/                       the hardened tick stack: never edited by a component
  src/      tick.q u.q rdb.q hdb.q fh.q rte.q gw.q client.q
  utils/    main.q hooks.q timer.q logging.q tls.q metrics.q catalog.q rest.q
  scripts/  startup.sh shutdown.sh restart.sh monitor.sh ... lib/launch.sh
  tests/    run_e2e.py e2e-test.q api-test.q rest-test.q
  VERSION   contract version (semver)
components/<name>/          one directory per component, same shape as the core
  component.q               manifest (pure data)
  component.env             configuration fragment (defaults only)
  README.md                 required sections, see §2.7
  src/                      the component's q: its own processes and -ext files for core ones
  scripts/hooks.sh          lifecycle hooks, sourced by launch.sh
  tests/run_e2e.py          wrapper over core/tests/run_e2e.py; tests/e2e-test.q its q suite
  tests/unit/*-test.q       optional pure-function suites for tests/unit/run-unit.q
  arch/fragment.drawio      diagram fragment composed by arch/compose.sh
components/_template/       the skeleton to copy
config/catalog.q            the deployment catalog for the shipped samples
samples/                    schemas, analytics, enrichments, data, env/core.env
tests/                      contract tests, unit runner, oracle
scripts/                    gen-docs-symlinks.sh, mkdocs_hooks.py (docs site)
```

A component may create and edit anything under its own directory. It attaches to the core
through the hooks below and nothing else. `tests/test_components.py` fails a component that
references `tick/`, `tick-x/` or `dual-mode/` load paths; a core change is a separate kind of
contribution (§9) with its own version rules.

### 1.1 Core hooks

| Where | Hook | What it does | Source |
| --- | --- | --- | --- |
| launcher | `ra_add_ext PROC file` → `RA_EXT_<PROC>` env, or `-ext f [f ...]` on the q line | files loaded when the process calls `.ra.extend[]`: after its definitions, before its first connect or boot and before its timer starts | `core/scripts/lib/launch.sh`, `core/utils/main.q` |
| launcher | `ra_add_ext ALL file` → `RA_EXT_ALL`, or `-extAll` | early extensions, loaded in every process right after the catalog and before `.catalog.validate[]`; the place for `.catalog.addTier`, placements, validators | `core/utils/main.q` |
| every process | `.timer.funcs[`name]:{[] ...}` | one entry on the shared `.z.ts`, each protected | `core/utils/timer.q` |
| every process | `.hooks.pc[`name]:{[h] ...}` | the shared `.z.pc` chain; never assign `.z.pc` | `core/utils/hooks.q` |
| every process | `.metrics.collectors[`name]:{[] ...}` | Prometheus rows when `METRICS_ENABLED=1` | `core/utils/metrics.q` |
| TP | `.u.sub[table;syms]` over IPC; `.u.hooks.sub[`name]`, `.u.broadcast[fn;args;handles]`, `.u.RDB_CONNECTIONS` | subscribe; run after every subscription; relay to handles; leader/follower registry | `core/src/u.q` |
| RDB | `-role leader\|follower\|writedown\|chained` (launcher variable `RDB_ROLE`), `.rdb.hooks.eod[`name]:{[date] ...}`, `.rdb.hooks.afterReplay[`name]:{[] ...}`, `.rdb.addHdb[host;port]`, `.rdb.fillPartitions[root]`, `.rdb.eodFailed` | role flag, hooks after EOD and after every connect + replay, runtime HDB peers (accepted on any role, announced to the TP), the partition fill a replacement `.rdb.eod` calls after its writes and before the reload signals (core 1.2.0), the date of the last failed save | `core/src/rdb.q` |
| HDB | `.hdb.hooks.afterLoad[`name]:{[mode] ...}`, `.hdb.capabilities[`name]:{[] boolean}`, `.hdb.indexList`, `.hdb.reload[]` / `.hdb.refresh[]`, `.hdb.tmo.disarm[]` / `.hdb.tmo.restore[]` | reload hooks, capability flags the router reads, index advertisement, long-operation timeout handling | `core/src/hdb.q` |
| GW | `.kxgw.addTier[tier;label;hosts;ports]`, `.kxgw.addTarget[target;handler]`, `.kxgw.addRoutedTarget[target;handler]`, `.kxgw.queryThen[target;query;cb]`, `.kxgw.addEntryPoint[name]`, `.kxgw.dispatch` / `.kxgw.dispatchThen` | a new query tier (must also be in `.catalog.tiers`); a GW-local target; a worker-executed target (§3); composing on a tier result without blocking the GW (§3, core 1.2.0); declaring a GW function whose return value is the `.kxgw.query` result it ends in, so a deferring strategy may suspend a direct call of it (§3); the replaceable dispatch strategies | `core/src/gw.q` |
| catalog | `.catalog.addTier[tier]`, `.catalog.placement[table]`, `.catalog.partitioned`, `.catalog.streaming`, `.catalog.roles`, `.catalog.validators[`name]:{[] 1b}` | register tiers, place the component's own tables, declare roles and rules; all from an `ALL` extension | `core/utils/catalog.q` |
| scripts | `comp_<name>_<hook>` functions in `scripts/hooks.sh` | §2.6 | `core/scripts/lib/launch.sh` header |

Startup order, from `core/scripts/startup.sh`: resolve `-c` (manifest contract check, dependencies
added) → compose env (your `-e` file, `samples/env/core.env`, then each attached
`component.env` in dependency order) → source every `hooks.sh` → `env` hooks → `pre_core` hooks
→ TP, RDB, HDB, FH, RTE, GW (each asking every component for `core_args` and `core_env`) →
`start` hooks → liveness check of core + every `processes` hook → `verify` hooks.

## 2. Add a component

### 2.1 Copy the template

```bash
cd ~/Git/reference-architectures/kdbx-tick-reference-architecture
cp -R components/_template components/energy-alerts
mkdir -p components/energy-alerts/src components/energy-alerts/tests components/energy-alerts/arch
```

Directory names are lower-case with dashes. Function names in `hooks.sh` use the same name
with dashes turned into underscores: `comp_energy_alerts_*`. Rename every `comp_template_`
in the copied `scripts/hooks.sh`:

```bash
sed -i.bak 's/comp_template_/comp_energy_alerts_/g; s#components/template#components/energy-alerts#g' \
  components/energy-alerts/scripts/hooks.sh && rm components/energy-alerts/scripts/hooks.sh.bak
```

### 2.2 Fill in `component.q`

One definition per line, no expressions: the launcher reads it with `sed`, the tests with a
regular expression.

```q
.comp.name:`energy-alerts;          / must equal the directory name
.comp.requires:`symbol$();          / components it needs; the launcher attaches them for you
.comp.processes:enlist `ALERTS;     / processes it launches, as passed to -procName
.comp.overrides:`symbol$();         / core processes whose behaviour it replaces (-role, reassignment)
.comp.extends:enlist `GW;           / core processes it adds code to with ra_add_ext
.comp.env:`ALERTS_PORT`ALERTS_THRESHOLD;   / every variable component.env exports
.comp.tiers:`symbol$();             / GW tiers it registers (also appended to .catalog.tiers)
.comp.version:"0.1.0";              / its own semver; bump when what it declares or exposes changes
.comp.core:"1.0.0";                 / minimum core/VERSION it was built against; MAJOR must equal the core's
.comp.modules:`symbol$();           / KDB-X modules its sources `use` beyond kx.log/kx.rest; kx.* names only
```

Rules checked by `tests/test_components.py` and the launcher (`ra_check_component_contract`):

- empty list is `` `symbol$() ``, one element is `` enlist `x ``, more is `` `a`b ``;
- `.comp.version` and `.comp.core` are `"x.y.z"` strings; the major of `.comp.core` equals the
  major of `core/VERSION`, or `startup.sh` refuses the component before anything starts;
- `.comp.modules` lists exactly the `` use`kx.* `` calls in the component's runtime sources
  (`tests/` excluded); only KX-shipped `kx.*` names; the launcher checks each is installed
  under `$QPATH`, `$QHOME/mod/kx` or `~/.kx/mod/kx` (`RA_SKIP_MODULE_CHECK=1` skips that);
- `requires` names existing components and the graph is acyclic. The launcher enforces this
  too: a cycle (`a -> b -> a`, or a component that requires itself) stops `startup.sh` with the
  path printed, before anything is composed; `_*` directories and `deploy` are refused as not
  attachable, also when pulled in through `requires` (`tests/test_launcher.py`).

### 2.3 Fill in `component.env`

Sourced after your `-e` file and `samples/env/core.env`, so every line is a default that an
earlier export overrides:

```bash
export ALERTS_PORT="${ALERTS_PORT:-5021}"
export ALERTS_THRESHOLD="${ALERTS_THRESHOLD:-1000}"
```

Every `export X=` here must appear in `.comp.env`. Paths default under `$RA_HOME`, absolute,
because processes `cd` into the HDB root. Pick a port nobody ships: the core uses 5010 to 5014
and 5016, the shipped components 5015, 5017 to 5020, 5040 upward (`PARALLEL_PORT_RANGE_START`,
three per query worker) and 8000 (MCP); the full table is in
[OPERATIONS.md](OPERATIONS.md#components-processes-ports-settings). `lsof -nP -i :5021` must
print nothing on your host.

### 2.4 Write the q

A component process bootstraps exactly like a core one, then defines itself, then opens its
extension point, then starts its timer:

```q
// components/energy-alerts/src/alerts.q
.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";    / CLI_ARGS, .log, .timer.funcs, .hooks.pc, .tls.dial, catalog
.log.info["Initializing ALERTS"];
...                                        / your definitions
.ra.extend[];                              / -ext / RA_EXT_ALERTS files load here
if[not system"t"; system"t 60000"];
```

Namespace everything under `.<short name>` (`.alerts.*`). Never assign `.z.ts`, `.z.pc` or
`.z.exit`; use `.timer.funcs` and `.hooks.pc`. Errors go back as `` `error`msg!(...) ``
dictionaries, the convention every GW target follows.

Code that goes into a core process is an extension file (`src/gw-ext.q`, `src/tp-ext.q`,
...), attached from the `env` hook with `ra_add_ext GW "components/energy-alerts/src/gw-ext.q"`.
It runs after that process's definitions, so it may call `.kxgw.addTarget`, register hooks and
read `CLI_ARGS`. Extra command-line arguments for a core process come from the `core_args`
hook; a missing extension file is fatal, by design.

If the component defines tables of its own: put the schema files in a directory the component
owns and append it (`export SCHEMA_DIR="$SCHEMA_DIR:$RA_HOME/components/energy-alerts/schemas"`
in the `env` hook), then place the tables in the catalog from an `ALL` extension
(`.catalog.placement[`alerts]:enlist `rdb;` and so on, see `components/dual-mode/src/catalog-ext.q`).
Every process validates the catalog against the schema at start, fail-loud.

### 2.5 Subscribing to the tickerplant

There is no shared subscriber helper yet (one is specified, not built, in
`reports/2026-11-04-subscriber-helper-spec.md`). Copy the RTE's pattern from `core/src/rte.q`:

- `TP_H:0N` and `.rte.connectTP` (lines 76 to 84): `hopen` through `.tls.dial[.cli.host`tpHost;
  first CLI_ARGS`tpPort]`, then `TP_H (`.u.sub; table; syms)` per table;
- `.rte.connectTPWithRetry[10]` (lines 87 to 100): exponential backoff with jitter at startup;
- `.rte.tpReconnectMs`, `.rte.i.tpFastOn[]` / `.rte.i.tpFastOff[]` (lines 187 to 204): while
  `TP_H` is null the housekeeping period is lowered to `TP_RECONNECT_MS` (default 2000, floor
  250) and restored on the first successful reconnect, so a process is back on the TP within
  seconds rather than at the next 60 s tick; copy these too, or wait for the helper;
- `.timer.funcs[`rteReconnectTP]` (line 207): arm the fast cadence and reconnect when `TP_H` is
  null, restore the period when the connect succeeds;
- `.hooks.pc[`rteTp]` (line 213): clear `TP_H` when that handle closes and arm the fast cadence;
- `upd:{[t;x] ...}` (line 150) receives the published rows.

The RTE is stateless, so it does not replay the TP log and discards the snapshot `.u.sub`
returns. A component that keeps state (the `energy-alerts` thresholds, running aggregates)
loses it on restart unless it replays: `core/src/rdb.q` `.rdb.connectTP` (line 217) shows the
`.u.rep` call that replays today's log before going live. State that must survive a restart is
either rebuilt from the TP log that way or persisted by the component itself.

A TP extension (`src/tp-ext.q`) must not define anything under the tickerplant's own state
names: `.u.i`, `.u.j`, `.u.L`, `.u.l`, `.u.d`, `.u.t` and `.u.w`. `tick.q` loads extensions
before `.u.tick` boots, and the boot then assigns those names (`.u.i` and `.u.j` become the
message counters, `.u.L` and `.u.l` the log file and its handle, `.u.d` the date, `.u.t` the
table list, `.u.w` the subscription map), which replaces whatever the extension put there.
query-scaling's `tp-ext.q` had its helpers under `.u.i` and every RDB registration failed with
`'caller` on a live stack (found 2026-11-05, `reports/2026-11-05-e2e-verification.md` F1); they
now live under `.u.qs`. Use a sub-namespace the component owns, and remember that a unit
suite with a stubbed TP does not run the boot, so only a live stack shows the collision.

### 2.6 Lifecycle hooks

All optional; define the ones you need in `scripts/hooks.sh`. Bash 3.2 (macOS `/bin/bash`):
no associative arrays. Every function in the file, helpers included, is named
`comp_energy_alerts_*` (`comp_energy_alerts_i_*` is the convention for internals); the test
rejects anything else.

| Hook | Called | Use it for |
| --- | --- | --- |
| `env` | before anything starts | `ra_add_ext`, launch variables (`GW_RDB_PORT`, `RDB_ROLE`, `SCHEMA_DIR`), one summary line |
| `pre_core` | before TP | processes the core needs first (an IDB the RDB signals) |
| `core_args PROC` | per core process launch | `echo` extra q arguments for `PROC` (TP, RDB, HDB, FH, RTE, GW, and QP_i, HDB_i when query-scaling is attached) |
| `core_env PROC` | per core process launch | `echo VAR=value` words placed in front of that q only; no whitespace in values |
| `start` | after GW | `launch_q NAME script -p "$PORT" ...` for the component's processes |
| `processes` | verify, monitor, shutdown | `echo "ALERTS"` |
| `port PROC` | process discovery | `echo "$ALERTS_PORT"`; return 1 for others |
| `owns PROC` | restart.sh, monitor.sh | return 0 for your processes |
| `restart PROC` | restart.sh, watchdog | `ra_kill "$1"` then relaunch |
| `verify` | after liveness | readiness wait; print a line. `startup.sh` ignores the return status; `restart.sh` passes it on (mcp returns 1 when `/health` never answers) |
| `stop` | shutdown.sh | anything that is not a `-procName` q process (a Python server) |
| `scales` | startup.sh | return 0 when the component sizes itself from `RA_SCALE` (`-m`); `startup.sh` warns when `-m` is given and no attached component defines it |
| `topology` | startup.sh, scale.sh | echo `KEY=value` lines for the topology record; the scripts that act on a running stack read them back as `RA_TOPO_<KEY>` (query-scaling: `REST_GW_COUNT`) |

`RA_SCALE` is the only source of the worker count: `startup.sh` sets it from `-m` or the default
(1) and never from the previous run's `.topology`; `restart.sh`, `monitor.sh`, `shutdown.sh` and
`scale.sh` load it from the record because they act on the running stack. A hook reads
`RA_SCALE` and `RA_TOPO_<KEY>` and never opens the record itself. `components/_template/scripts/hooks.sh`
carries commented stubs for `scales` and `topology`.

`launch_q NAME ...` adds `-s`, TLS, the `core_args` of every component and `-procName NAME`,
and logs to `$PROCESS_LOG_DIR/startup.log`. Discovery (`ra_proc_pids`) matches a q process by
`-procName NAME`, a script path under `$RA_HOME/` and `-p PORT` where PORT is what your `port`
hook prints, so launch with `"$RA_HOME/components/energy-alerts/src/alerts.q"` and `-p
"$ALERTS_PORT"`. Scaled processes end in `_N`. `components/intraday-writedown/scripts/hooks.sh`
is the shortest complete example; `components/mcp/scripts/hooks.sh` shows a non-q process.

### 2.7 README

`README.md` starts with a `# <Component name>` title (it becomes the docs nav entry) and
contains these second-level sections, checked by `tests/test_components.py`:

```
## Value to the system      for a reader deciding whether to attach it: gain, cost, when not to
## How it attaches          hooks used, processes launched and their order, env variables, the -c line
## Composed with            what changes with each other component, or "no interaction"
## Trade-offs               benefits, costs, failure modes
## Testing                  the run_e2e.py line, what it covers, what it needs
```

The template also has "What it adds", "Mechanics" and "Diagram"; keep them. Add a row to the
table in `components/README.md`. The docs nav picks the README up on its own (§8).

### 2.8 Tests

Copy a wrapper, for instance `components/query-scaling/tests/run_e2e.py`, into
`components/energy-alerts/tests/run_e2e.py`: it calls `core/tests/run_e2e.py -c energy-alerts
--suite components/energy-alerts/tests/e2e-test.q --port ALERTS_PORT`, so the component runs
on free ports in a temporary data directory and is shut down afterwards. `e2e-test.q` asserts
through the GW (`.kxgw.query[`alerts; ...]`) and the component's own port. The suite runs
against core + this component + its declared dependencies and nothing else. §5 has the flags.

### 2.9 Diagram

Write `components/energy-alerts/arch/fragment.drawio` (added cells and edges to core cell ids,
format in `arch/compose.py`, style in `arch/STYLE.md`) and render:

```bash
./arch/compose.sh -c energy-alerts        # arch/energy-alerts.drawio.png; needs the draw.io desktop CLI
```

### 2.10 Run it

```bash
python3 -m unittest discover -s tests                        # contract: manifest, env, README, hooks, nav
./core/scripts/startup.sh -e .env -c energy-alerts
./core/scripts/monitor.sh status -e .env
q -q <<< '(hopen `::5013) ".kxgw.query[`alerts; ::]"'        # or whatever the target takes
./core/scripts/shutdown.sh -e .env
python3 components/energy-alerts/tests/run_e2e.py
```

## 3. Gateway targets

A target is a name a client passes to `.kxgw.query[target; params]` that is not a tier. Two
kinds:

**`.kxgw.addTarget[target; {[params] ...}]`: GW-local.** The handler runs inside the GW
process under every dispatch strategy, including query-scaling's deferred-sync dispatch. Use
it when the GW itself holds the answer or can compute it from its own connections.
Registration adds the name to `.kxgw.targets`.

**`.kxgw.addRoutedTarget[target; {[params] ...}]`: worker-executed.** Under the core's
synchronous dispatch (no workers exist) the handler you pass is the implementation, usually a
tier call such as `{[p] .kxgw.i.one[`hdb; (`.alerts.eval; p)]}`. With query-scaling attached
the GW skips that handler and the router hands the request to a QP worker, so the component
must also ship the executor the worker runs:

```q
// components/energy-alerts/src/qp-ext.q, attached to every QP_i
.qp.handlers[`alerts]:{[reqID;params] .qp.execSingle[reqID; (`.alerts.eval; params); `rdb]};
```

`.qp.handlers[target]` takes `[reqID;params]` and must end by calling `.qp.sendResult[reqID;res]`
(`.qp.execSingle` does); a worker with no handler answers `` `error`msg!("Unknown target: alerts";"") ``.
`components/dual-mode/src/qp-ext.q` is the shipped example (its GW side is
`components/dual-mode/src/gw-ext.q`, the `addRoutedTarget` lines). Attach the executor per
worker from the `env` hook, the way dual-mode does:

```bash
case " $RA_COMPONENTS " in
  *" query-scaling "*)
    n=$(comp_query_scaling_i_workers)
    for ((i=0; i<n; i++)); do ra_add_ext "QP_$i" "components/energy-alerts/src/qp-ext.q"; done ;;
esac
```

If the target needs a worker with a particular capability (an HDB flag from
`.hdb.capabilities`), add a QR extension with `.qr.targetRequires[`alerts]:enlist `someCap;`
(see `components/dual-mode/src/qr-ext.q`). Without query-scaling, a routed target with no
worker is executed by the core's synchronous dispatch on the tier the component names.

`addRoutedTarget` arrives with core 1.1.0 (`core/src/gw.q`, `.kxgw.routed`). Before it, only
`addTarget` existed and query-scaling routed every registered target to workers, handler or
not; that is the defect the split fixes.

**Composing on a tier result.** A GW-local handler that needs a tier result uses
`.kxgw.queryThen[target;query;{[r] ...}]` (core 1.2.0). The continuation runs in the GW when the
result arrives and its return value is the reply; it may return another `.kxgw.queryThen`, which
makes a chain. With the core alone the continuation runs at once (`.kxgw.dispatchThen` is
`cb .kxgw.dispatch[...]`). Under query-scaling the client is suspended with `-30!`, the worker
runs the query, the GW keeps serving, and `.kxgw.callback` runs the continuation and resumes
the client with its value; a signal inside the continuation reaches the client as the same
error text the synchronous strategy would raise, and each chain step is its own request row,
so `REQ_TIMEOUT` applies per step. An unknown target reaches the continuation as the
`` `error`msg `` dictionary `.kxgw.query` returns. A handler passes a `.kxgw.queryThen` result
through as its tail value and never computes on it: under query-scaling it is the marker
`.kxgw.deferred` (`.kxgw.isDeferred`), not the reply.

```q
.kxgw.addTarget[`alertCount; {[p] .kxgw.queryThen[`rdb; "count energy"; {[n] `n`at!(n;.z.p)}]}];
```

A plain nested `.kxgw.query` still works as a safety net: `.gw.i.syncReason[]` is non-empty
(nested in a handler, called from a continuation, no client sync message, already suspended, or
the message is not a direct call of an entry point), so the GW runs the core's synchronous
strategy over its own `rdb`/`hdb` connections (the leader RDB and the core HDB), which bypasses
the workers, blocks the GW until it returns, and logs a warning naming `.kxgw.queryThen`. Do
not rely on it for anything heavy.

**Which messages are deferred.** query-scaling's `.z.pg` suspends a client's sync message only
when it is a direct call of an entry point: a name in `.kxgw.entryPoints`, sent as a
symbol-headed list, the string-headed list pykx produces, the function value, or a string that
parses to such a call. The core registers `.kxgw.query`, `.kxgw.queryThen` and `.restgw.query`;
query-api adds `.api.query .api.qsql .api.meta .api.compareWindows` and dual-mode adds
`.api.searchVec .api.searchTokens .api.listIndexes`. A component whose API function ends in
`.kxgw.query` or `.kxgw.queryThen`, so that its return value is that result, registers it with
`.kxgw.addEntryPoint[`.my.api]` from its `gw-ext.q`. Any other message, such as a client lambda
that computes on a `.kxgw.query` result (`1+.kxgw.query[`rdb;"count energy"]`), is evaluated
synchronously so it keeps its own value (a suspension defers the whole reply of the message, so
the client would otherwise receive the worker's raw result in place of its own; measured in
`reports/2026-11-04-gw-routing-fix.md`). Such clients should call a GW-local target built on
`.kxgw.queryThen` or an `.api.*` entry point instead. Console and timer calls run synchronously.
Covered by `components/query-scaling/tests/unit/routing-test.q` (100 assertions),
`tests/unit/gw-dispatch-test.q` (46) and `python3 components/query-scaling/tests/run_routing_e2e.py`
(55 checks core alone, 62 scaled, including "GW not blocked while a slow handler waits").

## 4. Stateful component processes

See §2.5 for the subscribe and reconnect pattern. The rules:

- reconnect on a timer (`.timer.funcs`) and clear the handle in `.hooks.pc`, never block the
  process waiting for a peer after startup;
- startup retry with backoff is fine (`connectTPWithRetry[10]`), then fall back to the timer;
- in-memory state is gone after `restart.sh`. Replay the TP log on connect (`rdb.q` `.u.rep`)
  if the state can be rebuilt from it, persist it under a directory the component owns if not,
  and say which in the README's Trade-offs.

## 5. Testing

| Suite | Command | What it proves | Needs |
| --- | --- | --- | --- |
| contract | `python3 -m unittest discover -s tests` | manifest fields and semver, env declared, README title and sections, generated nav, hooks namespaced and parseable, no legacy paths, modules match sources; plus `test_lifecycle.py` (scripts never kill another stack) | Python 3 |
| unit | `q tests/unit/run-unit.q -q` (`-suite name`, `-timeout s`, `-junit path`) | pure functions in `tests/unit/*-test.q` and `components/*/tests/unit/*-test.q`, one child q per suite; see [tests/unit/README.md](tests/unit/README.md) | q |
| core e2e | `python3 core/tests/run_e2e.py [--keep] [-c list] [-m N] [--suite path] [--env K=V ...] [--port VAR ...] [--port-range N]` | disposable stack on free ports through the lifecycle scripts: fail-loud configuration, startup, `e2e-test.q` (runs `api-test.q`, `rest-test.q`), shutdown scoping, watchdog flag | q with kx.log, kx.printf, kx.rest; curl |
| component e2e | `python3 components/<c>/tests/run_e2e.py [--keep]` | the wrapper pattern of §2.8: core + `<c>` + declared dependencies, that component's `e2e-test.q` | as above plus the component's prerequisites (OPERATIONS.md) |
| oracle | `python3 tests/oracle/run_oracle.py [--with-mcp] [--no-intraday]` | the fully composed stack against the dual-mode reference's recorded baselines ([tests/oracle/README.md](tests/oracle/README.md)); about ten minutes | kx.ai, the dual-mode venv with cached model |
| docs | `./scripts/gen-docs-symlinks.sh && mkdocs build --strict` | every link resolves, every nav page exists | `pip install -r requirements-docs.txt` |

`--keep` leaves the temporary stack running for inspection; stop it with `shutdown.sh -e
<work dir>/env`. Results land in `*/tests/e2e-results/` (gitignored). Each harness allocates
its own ports, so suites can follow one another; two at once compete for the same q processes
by `-procName`, so run them serially.

Before a change is merged: contract and unit green; the component e2e green for the component
changed and for every component that `requires` it; the core e2e and the oracle green when
the core changed (§9); the docs build strict-clean; `bash -n` on every shell file touched and
`git diff --check`. A change to the lifecycle scripts also runs
`python3 components/query-scaling/tests/run_lifecycle_e2e.py` (the scale rule and the
double-start guard against real stacks). The shipped components were proven on macOS and on the
Linux host named in `CLAUDE.md`; run a Linux pass when the change touches scripts or process
launch.

## 6. Composing with other components

- `requires` is attached for you: `-c energy-alerts` brings its dependencies, in dependency
  order, and `component.env` files are sourced in that order, so a dependency's defaults are
  visible to yours.
- `overrides` names a core process whose behaviour you replace (`RDB_ROLE`, `GW_RDB_PORT`);
  two components overriding the same thing is a conflict you document under "Composed with".
- Detect a sibling at launch time with `case " $RA_COMPONENTS " in *" query-scaling "*)`; in
  q, test for the namespace (`` `handlers in key `.qp ``) rather than assuming load order.
- An MCP tool module (`components/mcp/kdb-x-mcp-server/src/mcp_server/tools/`) declares what
  the connected gateway must provide with a module-level `REQUIRES_<CAP> = True` flag
  (`SEARCH` for `.api.searchVec`, `SQL` for `.s.e`, `AI_LIBS` for `.ai`); the capability table
  and the probes live in `tools/__init__.py`, and a module naming an unknown capability is
  refused at startup rather than registered. A tool sends a direct call of a registered entry
  point (`conn('.api.query', params)`), never a wrapper lambda, so it rides the router under
  query-scaling.
- Known limits of the shipped set are listed in
  [OPERATIONS.md](OPERATIONS.md#known-limits): `intraday-writedown` with `query-scaling` double
  counts `all` after the first flush; `gpu` degrades without `kx.cuvs`; `deploy` is not
  attachable; more than one REST adapter is Linux-only behaviour.
- Test the composition you claim: the component harness takes `-c a,b`, and every row in
  OPERATIONS.md "Compositions run through this path" was produced that way.

## 7. Versioning

| Field | Bump when |
| --- | --- |
| `core/VERSION` | MAJOR: a hook, manifest field or launcher function changes incompatibly. MINOR: one is added (1.1.0 adds `.kxgw.addRoutedTarget`; 1.2.0 adds `.kxgw.queryThen`, `.kxgw.dispatchThen`, `.kxgw.deferred` / `.kxgw.isDeferred`, `.kxgw.addEntryPoint`, `.rdb.fillPartitions`, `.rdb.eodFailed`, `.rdb.addHdb` on any role and the `comp_<name>_scales` / `comp_<name>_topology` hooks). PATCH: behaviour fix, no contract change. The shipped manifests still pin `.comp.core:"1.0.0"` because only the major has to match. |
| `.comp.version` | anything the component declares or exposes changes (manifest, env variables, targets, tiers, processes) |
| `.comp.core` | the component starts relying on a newer core hook; set it to that core version. Its MAJOR must equal the core's or the launcher refuses the component |

The core exposes its version to every process as `.ra.coreVersion`.

## 8. Documentation

- Component README: §2.7. `components/README.md`: add a catalogue row (it also fixes the nav
  order). OPERATIONS.md: add a row to the ports table and, once run end to end, to the
  compositions table.
- Diagrams are generated, never hand-edited: change `arch/fragment.drawio` (or
  `arch/base/core.drawio` for the core) and run `./arch/compose.sh -c <name>`, or
  `./arch/compose.sh --all 2` for everything. Commit the `.drawio.png`.
- The docs site is built from the markdown next to the code. `scripts/gen-docs-symlinks.sh`
  links every `*.md` and image into the gitignored `docs/`; `scripts/mkdocs_hooks.py` generates
  the Components section of the nav from `components/*/README.md` (title from the H1). Nothing
  in `mkdocs.yml` needs editing for a component. Check with:

  ```bash
  pip install -r requirements-docs.txt
  ./scripts/gen-docs-symlinks.sh && mkdocs build --strict
  ```

## 9. Changing the core

The core is `core/src`, `core/utils`, `core/scripts` and `config/catalog.q`'s rules. Before
editing, check whether a hook would do: most needs that look like core changes are an `-ext`
file plus a `core_args` hook.

1. Keep every existing hook's name and arguments. Adding a hook is a MINOR bump of
   `core/VERSION`; changing or removing one is a MAJOR bump and every shipped component's
   `.comp.core` moves with it.
2. New hooks are documented in three places: the file header of the process that exposes
   them, the table in `core/README.md` "Extension points", and ARCHITECTURE.md §5.2. Add them
   to `components/_template/README.md` "How it attaches" and to §1.1 of this page.
3. Rerun, in this order: `python3 -m unittest discover -s tests`; `q tests/unit/run-unit.q -q`;
   `python3 core/tests/run_e2e.py`; the e2e of every component whose `extends` or `overrides`
   names the process you changed (a GW change: query-scaling, query-api, dual-mode, mcp at
   least); `python3 tests/oracle/run_oracle.py` for anything in `gw.q`, `rdb.q`, `hdb.q`,
   `u.q`, `main.q` or `launch.sh`; then the Linux pass.
4. Scripts stay Bash 3.2 and BSD/GNU portable (`sed -i.bak`, no `grep -P`, no `readlink -f`).
   `tests/test_lifecycle.py` guards the process-scoping rules; keep it green.
5. `tick/` and `tick-x/` are frozen; do not port core changes into them.

## 10. Pre-merge checklist

- [ ] `components/<name>/component.q`: name equals directory, lists one per line, semver
      strings, `.comp.core` major equals `core/VERSION` major, `.comp.modules` matches the
      `` use`kx.* `` calls
- [ ] `component.env`: every line `${X:-default}`, every variable in `.comp.env`, port free
      and listed in OPERATIONS.md
- [ ] `scripts/hooks.sh`: `bash -n` clean, every function `comp_<name>_*`, `processes` /
      `port` / `owns` / `restart` cover every process you launch, processes launched with
      `launch_q` under `$RA_HOME` with `-p`
- [ ] no `.z.ts` / `.z.pc` assignment; `.timer.funcs`, `.hooks.pc`, `.ra.extend[]` used
- [ ] GW target: `addTarget` for GW-local, `addRoutedTarget` plus a `.qp.handlers` entry
      attached to every `QP_i` for worker-executed; a handler that composes on a tier result
      uses `.kxgw.queryThen`; an API function that ends in `.kxgw.query` is registered with
      `.kxgw.addEntryPoint`
- [ ] TP extension: nothing defined under `.u.i .u.j .u.L .u.l .u.d .u.t .u.w` (§2.5)
- [ ] MCP tool module: `REQUIRES_<CAP>` flag named in `tools/__init__.py`, direct entry-point
      dispatch (§6)
- [ ] README: `# Title`, the five required sections, "Composed with" names every shipped
      component you interact with; catalogue row in `components/README.md`
- [ ] `tests/run_e2e.py` wrapper and `e2e-test.q`; `python3 components/<name>/tests/run_e2e.py`
      green, plus the e2e of each dependant
- [ ] `python3 -m unittest discover -s tests` green; `q tests/unit/run-unit.q -q` green
- [ ] `arch/fragment.drawio` and the rendered `arch/<name>.drawio.png`
- [ ] `./scripts/gen-docs-symlinks.sh && mkdocs build --strict` clean
- [ ] core touched: `core/VERSION` bumped per §7, core e2e and oracle green, docs tables
      updated, Linux pass done
- [ ] `git diff --check` clean; no edits under `core/` from a component change; nothing
      committed under `docs/`, `site/`, `app/` or `*/e2e-results/`
