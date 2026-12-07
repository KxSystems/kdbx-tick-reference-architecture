# Contributing

How to add a component, change the core and prove the change. The system is one core tick
stack (`core/`, contract version 1.5.0 in `core/VERSION`) and components that attach to it at
start-up with `-c` (`components/<name>/`). A component never edits a core file: it attaches
through the hooks in §1.1. Every rule on this page is enforced by a script or a test named
next to it.

| To | Read |
| --- | --- |
| add a component | §2, then §3 (gateway targets), §4 (state and HDB writes), §6 (composition) |
| run the tests, or see what CI runs | §5 |
| change the core | §9, with §7 for the version bump |
| check a change before merging | §10 |

The design behind the rules is in [ARCHITECTURE.md](ARCHITECTURE.md), the operator's view
(prerequisites, ports, settings, troubleshooting) in [OPERATIONS.md](OPERATIONS.md). Components
live inside the checkout, under `components/<name>/`: the launcher resolves `-c` names there
and nowhere else.

The running example is `energy-alerts`: one q process that subscribes to the TP's `energy`
table, keeps a threshold per meter in memory and answers through a gateway target `alerts`.
It is not shipped; `components/_template` is the skeleton it starts from.

## 1. Layout and the contract

```
core/                       the tick stack: never edited by a component
  src/      tick.q u.q rdb.q hdb.q fh.q rte.q gw.q client.q
  utils/    main.q hooks.q timer.q logging.q tls.q metrics.q sub.q catalog.q catalog-gen.q rest.q part.q
  scripts/  startup.sh shutdown.sh restart.sh monitor.sh rotate-logs.sh fh-timer.sh makeCerts.sh
            lib/launch.sh (the shared library), lib/wait-sub.q (the launcher's wait for a subscriber)
  tests/    run_e2e.py e2e-test.q api-test.q rest-test.q run_sub_e2e.py
            fixtures/ (gw-local-target, sub-fixture)
  VERSION   contract version (semver)
components/<name>/          one directory per component, same shape as the core
  component.q               manifest (pure data read by sed and Python; not loadable q, see the template comment)
  component.env             configuration fragment (defaults only)
  README.md                 required sections, see §2.7
  src/                      the component's q: its own processes and -ext files for core ones
  scripts/hooks.sh          lifecycle hooks, sourced by launch.sh
  tests/run_e2e.py          wrapper over core/tests/run_e2e.py; tests/e2e-test.q its q suite
  tests/unit/*-test.q       optional suites for tests/unit/run-unit.q
  arch/fragment.drawio      diagram fragment composed by arch/compose.sh
components/_template/       the skeleton to copy (manifest, env, hooks, README, src/subscriber.q)
config/catalog.q            the deployment catalog for the shipped samples (the default CATALOG_FILE)
samples/                    schemas, analytics, enrichments, data, env/core.env
tests/                      test_*.py (contract), unit/ (q unit runner), oracle/, ci/ (CI wrappers), live/
arch/                       compose.sh, compose.py, base/core.drawio and the rendered diagrams
scripts/                    gen-docs-symlinks.sh, mkdocs_hooks.py (docs site)
```

A component may create and edit anything under its own directory. It attaches to the core
through the hooks below and nothing else. `tests/test_components.py` fails a component that
references a root-level `tick/`, `tick-x/` or `dual-mode/` load path: sources load from `core/`
and `components/` only. A core change is a separate kind of contribution (§9) with its own
version rules.

### 1.1 Core hooks

| Where | Hook | What it does | Source |
| --- | --- | --- | --- |
| launcher | `ra_add_ext PROC file` → `RA_EXT_<PROC>` env, or `-ext f [f ...]` on the q line | files loaded when the process calls `.ra.extend[]`: after its definitions, before its first connect or boot and before its timer starts | `core/scripts/lib/launch.sh`, `core/utils/main.q` |
| launcher | `ra_add_ext ALL file` → `RA_EXT_ALL`, or `-extAll` | early extensions, loaded in every process right after the catalog and before `.catalog.validate[]`; the place for `.catalog.addTier`, placements, validators and ownership claims (`.catalog.claim`) | `core/utils/main.q` |
| every process | `.timer.funcs[`name]:{[] ...}` | one entry on the shared `.z.ts`, each protected | `core/utils/timer.q` |
| every process | `.hooks.pc[`name]:{[h] ...}` | the shared `.z.pc` chain; never assign `.z.pc` | `core/utils/hooks.q` |
| every process | `.metrics.collectors[`name]:{[] ...}` | Prometheus rows when `METRICS_ENABLED=1` | `core/utils/metrics.q` |
| every process | `.sub.add[name;opts]`, `.sub.extend[name;table;syms]`, `.sub.remove[name]`, `.sub.status[]`, `.sub.h[name]`, `.sub.connect[name]` / `.sub.reconnect[name]` | the shared TP subscriber (§2.5): connect with retries, subscribe, replay the TP log without gap or duplicate, reconnect on one timer entry, chain `.u.end`; the process supplies a handler, a replay mode and optionally `reset` / `onEnd` | `core/utils/sub.q` |
| TP | `.u.sub[table;syms]` over IPC; `.u.hooks.sub[`name]`, `.u.broadcast[fn;args;handles]`, `.u.RDB_CONNECTIONS`, `.u.regRDB[pn;spec]` / `.u.rdbReady[pn]` / `.u.eodAck[pn;date;ok]` (wrap or replace to elect and fence), `.u.eodOwner` (`` `rdb `` or `` `saver ``; read it as ``@[value;`.u.eodOwner;`rdb]``), `.u.subInfo[pn;spec]` (define it and every RDB's connect handshake returns its result as `.rdb.tpInfo`) | subscribe; run after every subscription; relay to handles; the RDB registry (role, end-of-day priority, readiness, leader flag) and the three RDB-to-TP messages an electing extension builds on (query-scaling's `tp-ext.q` is the reference); who owns the end-of-day save, and a TP extension's say in the RDB handshake (intraday-writedown's `tp-ext.q` is the reference for a standalone saver) | `core/src/u.q` |
| RDB | `-role leader\|follower\|query` or a component-defined name (launcher variable `RDB_ROLE`; `query` is a query-only RDB under a standalone saver), `-eodPriority n` / `.rdb.eodPriority` (set it in the extension when `.rdb.i.priorityPinned` is 0b), `.rdb.eod` (the LEADER action: save and reload the HDBs, leave the tables empty), `.rdb.eodClear[]` (the follower action, call it from a role that only clears), `.rdb.eodPast[date]` (save a day that closed before this RDB connected, from whatever the role keeps on disk; the default refuses), `.rdb.hooks.eod[`name]:{[date] ...}`, `.rdb.hooks.afterReplay[`name]:{[] ...}`, `.rdb.addHdb[host;port]`, `.rdb.fillPartitions[root]`, `.rdb.eodFailed`, `.rdb.tpDate`, `.rdb.tpInfo` and a wrappable `.u.rep` and `.rdb.eodHold` | role flag and election priority (component roles default to null: never elected — set 0 for a role that owns persistence; a pinned priority on intraday-writedown's query RDBs is fatal, because its saver is not an RDB), the end-of-day actions (`.rdb.eod` runs only on the leader: a replacement must not branch on `MAIN_FLAG` or `NO_PERSIST`, the core does), hooks after EOD and after every connect + replay, runtime HDB peers (accepted on any role, announced to the TP), the partition fill a replacement `.rdb.eod` calls after its writes and before the reload signals, the date of the last failed save, the TP's current day (stamp anything you stage by day with it) | `core/src/rdb.q` |
| HDB | `.hdb.hooks.afterLoad[`name]:{[mode] ...}`, `.hdb.capabilities[`name]:{[] boolean}`, `.hdb.indexList`, `.hdb.reload[]` / `.hdb.refresh[]`, `.hdb.tmo.disarm[]` / `.hdb.tmo.restore[]` | reload hooks, capability flags the router reads, index advertisement, long-operation timeout handling | `core/src/hdb.q` |
| GW | `.kxgw.addTier[tier;label;hosts;ports]`, `.kxgw.addTarget[target;handler]`, `.kxgw.addRoutedTarget[target;handler]`, `.kxgw.queryThen[target;query;cb]`, `.kxgw.addEntryPoint[name]`, `.kxgw.dispatch` / `.kxgw.dispatchThen` | a new query tier (must also be in `.catalog.tiers`); a GW-local target; a worker-executed target (§3); composing on a tier result without blocking the GW (§3); declaring a GW function whose return value is the `.kxgw.query` result it ends in, so a deferring strategy may suspend a direct call of it (§3); the replaceable dispatch strategies | `core/src/gw.q` |
| catalog | `.catalog.addTier[tier]`, `.catalog.placement[table]`, `.catalog.partitioned`, `.catalog.streaming`, `.catalog.roles`, `.catalog.validators[`name]:{[] 1b}`, `.catalog.claim[role;selector;by]`, `.catalog.owner[table]`, `.catalog.owned[role]` | register tiers, place the component's own tables, declare roles and rules, claim the tables a writer role owns; all from an `ALL` extension | `core/utils/catalog.q` |
| every writer | `.part.setRole[role]`, `.part.check[root;date;table]`, `.part.begin[root;date]` / `.part.touch[staged]` / `.part.end[root;date;staged;opts]` / `.part.abort[staged]`, `.part.write[root;date;table;data;opts]`, `.part.fill[root;tabs]`, `.part.close[root;date;info]` and the readers `.part.closed` / `.part.complete` / `.part.closure` / `.part.isOpen` / `.part.owner` | the only way to write an HDB partition (§4.1): state the role, check ownership, build aside, commit by rename, close the day | `core/utils/part.q` |
| scripts | `comp_<name>_<hook>` functions in `scripts/hooks.sh` | §2.6 | `core/scripts/lib/launch.sh` header |

Startup order, from `core/scripts/startup.sh`: resolve `-c` (manifest contract check, dependencies
added) → compose env (your `-e` file, `samples/env/core.env`, then each attached
`component.env` in dependency order) → source every `hooks.sh` → `env` hooks → `pre_core` hooks
→ TP → `post_tp` hooks → RDB, HDB, FH, RTE, GW (each asking every component for `core_args` and `core_env`) →
`start` hooks → liveness check of core + every `processes` hook → `verify` hooks.

## 2. Add a component

### 2.1 Copy the template

```bash
cd <the checkout>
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
.comp.core:"1.0.0";                 / minimum core/VERSION it needs (§7); MAJOR must equal the core's
.comp.modules:`symbol$();           / KDB-X modules its sources `use` beyond kx.log/kx.rest; kx.* names only
.comp.writers:`symbol$();           / writer roles it brings (processes that write HDB partitions)
.comp.owns:`symbol$();              / the tables those roles own, as <role>.<selector>
```

Rules checked by `tests/test_components.py` and the launcher (`ra_check_component_contract`):

- empty list is `` `symbol$() ``, one element is `` enlist `x ``, more is `` `a`b ``;
- `.comp.version` and `.comp.core` are `"x.y.z"` strings; the major of `.comp.core` equals the
  major of `core/VERSION`, or `startup.sh` refuses the component before anything starts;
- `.comp.modules` lists exactly the `` use`kx.* `` calls in the component's runtime sources
  (`tests/` excluded); only KX-shipped `kx.*` names; the launcher checks each is installed
  under `$QPATH`, `$QHOME/mod/kx` or `~/.kx/mod/kx` (`RA_SKIP_MODULE_CHECK=1` skips that);
- `.comp.writers` and `.comp.owns` are symbol lists (twelve fields in all). Every role in
  `owns` is listed in `writers`; a selector is `persisted`, `rest`, a key of `.catalog.roles` or
  a table name. A component that owns anything beyond the core defaults ships
  `src/catalog-ext.q` with one matching `.catalog.claim[`role;`selector;`$"<name>"];` line per
  entry and a `ra_add_ext ALL` line for it in `hooks.sh` (`tests/unit/manifests-test.q`
  checks the three agree). Most components bring no writer and leave both empty; §4.1;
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
three per query worker) and 8000 (MCP); the full table of
processes, ports and settings is in [OPERATIONS.md](OPERATIONS.md). `lsof -nP -i :5021` must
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
dictionaries, the convention every GW target and every `.api.*` entry point follows: a
validation failure is returned as `` `error`msg!(text;"") `` (query-api's `.api.i.guard` traps the
signalling body at the entry-point boundary; a component's own entry point does the same, or
goes through `.api.i.guard` when query-api is loaded), a tier failure keeps the tier's
`` `error`msg!("RDB query failed";"type") ``, and nothing signals to the client. Direct callers
check `` `error in key r ``. The one exception is a signal inside a `.kxgw.queryThen`
continuation (below).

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

Use the shared subscriber helper, `core/utils/sub.q` (loaded by `main.q` in every process,
inert until used). A stateful process is then its schema, a handler and one call:

```q
.main.loadDir["Schema"; getenv`SCHEMA_DIR];                 / the tables the handler inserts into
.alerts.upd:{[t;x] t insert x; .alerts.evaluate x};           / x is a TABLE, live and replayed alike
.sub.add[`tp; `tables`handler`onEnd!(enlist `energy; .alerts.upd; {[d] .alerts.rollDay d})];
if[not system"t"; system"t 60000"];                          / the helper's reconnect runs on the timer
```

What the helper does for you:

- connects through `.tls.dial[-tpHost; -tpPort]` with the RDB's backoff-and-jitter retry
  (`maxRetries`, default 10); `required:1b` makes a connect that never succeeds fatal,
  otherwise one `.timer.funcs[`subReconnect]` entry keeps trying and lowers the housekeeping
  period to `TP_RECONNECT_MS` while any subscription is down, as the RDB does;
- subscribes with the TP's `.u.sub[table;syms]` semantics (`` ` `` = all; `.sub.extend` merges
  syms with the union rule and resubscribes at once when live);
- **replays** the day's TP log at every connect (`replay:`log`, the default): the subscribe
  and the capture of `.u.i`/`.u.L` are one synchronous call, exactly `.u.i` messages are
  replayed and live messages start after them, so nothing is missed or doubled; before the
  replay the subscription's `reset` runs (default: empty the subscribed tables) so a reconnect
  during the day never double counts. Replayed rows are sym-filtered and reshaped to the table
  the handler sees live. `replay:`none` is live-only (the RTE), `replay:`custom` calls your
  `replayFn[.u.i;.u.L]`. A `-noPersist` TP has no log: the replay is skipped and
  `.sub.status[]` says so (`replayStatus` `skipped`, `replayReason` "no tplog"); the same for
  a log file this process cannot read (another host, a container without the volume);
- routes `upd` by subscription: the first `.sub.add` installs the root `upd` as a router, so two
  subscriptions in one process (two TPs, or a chained TP) never see each other's rows. A root
  `upd` the process defined itself is kept for messages no subscription claims, with a
  warning: give each subscription a handler instead;
- chains `.u.end`: the process's own `.u.end`, if any, runs first, then every subscription's
  `onEnd[date]` through the hook runner;
- reports: `.sub.status[]` (one keyed row per subscription: host, port, handle, state, tables,
  syms, replayMode, replayed, replayStatus, replayReason, msgs, lastMsg, connectedAt,
  reconnects, tplog), `.sub.h[name]`, and the `sub_*` Prometheus series (`sub_connected`,
  `sub_msgs_total`, `sub_replayed_rows`, `sub_replay_ok`, `sub_reconnects_total`,
  `sub_bad_rows_total`, `sub_fast_reconnect`) labelled by subscription.

Options of `.sub.add[name; opts]`: `host`, `port`, `tables`, `syms` (symbols, or a `table!syms`
dictionary), `handler`, `replay`, `replayFn`, `reset`, `onEnd`, `onConnect[h]`,
`onDisconnect[h]`, `required`, `maxRetries`, `connect` (`0b` registers only; `.sub.connect[name]`
later, the RTE's pattern because its tables are registered while the enrichment file loads).
`core/tests/fixtures/sub-fixture.q` is the smallest complete subscriber and
`core/tests/fixtures/sub-fixture-test.q` proves it against the RDB through process kills, a TP
restart and a forced end of day (`python3 core/tests/run_sub_e2e.py`); `core/src/rte.q` is the
core process that runs on it, and `components/_template/src/subscriber.q` is a commented
starting point. Two kinds of process are not on the helper. The RDB roles keep their own
connect and `.u.rep` (`.rdb.connectTP` in `core/src/rdb.q`), which carry the end-of-day and
shed logic. Intraday-writedown's WDB keeps its own TP connection (`.wdb.connect`): it registers
as the saver, recovers unclosed days before it subscribes and replays by message index from a
watermark, none of which the helper does.

A TP extension (`src/tp-ext.q`) must not define anything under the tickerplant's own state
names: `.u.i`, `.u.j`, `.u.L`, `.u.l`, `.u.d`, `.u.t` and `.u.w`. `tick.q` loads extensions
before `.u.tick` boots, and the boot then assigns those names (`.u.i` and `.u.j` become the
message counters, `.u.L` and `.u.l` the log file and its handle, `.u.d` the date, `.u.t` the
table list, `.u.w` the subscription map), which replaces whatever the extension put there, and
the extension's callers then fail on a live stack. Use a sub-namespace the component owns
(query-scaling's helpers are under `.u.qs`;
`components/query-scaling/tests/unit/tp-state-names-test.q` checks the rule). A unit suite with
a stubbed TP does not run the boot, so only a live stack shows the collision. The RDB-to-TP protocol names are the core's and are not redefined by an
extension either: `.u.regRDB`, `.u.rdbReady`, `.u.rdbHdbs`, `.u.eodAck` on the TP (wrap them),
`.u.end`, `.u.endAs`, `.u.eodConfirmed` on the RDB.

### 2.6 Lifecycle hooks

All optional; define the ones you need in `scripts/hooks.sh`. Bash 3.2 (macOS `/bin/bash`):
no associative arrays. Every function in the file, helpers included, is named
`comp_energy_alerts_*` (`comp_energy_alerts_i_*` is the convention for internals); the test
rejects anything else.

| Hook | Called | Use it for |
| --- | --- | --- |
| `env` | before anything starts | `ra_add_ext`, launch variables (`RDB_ROLE`, `RDB_HDB_PORTS`, `SCHEMA_DIR`), one summary line |
| `pre_core` | before TP | processes the core needs first (an IDB the RDB signals) |
| `post_tp` | `startup.sh` only, right after TP and before every other core process | rarely needed: a subscriber that must be on the TP before any publisher starts (intraday-writedown's WDB when `REALTIME_PERSIST=0`). An RDB of your own started here is waited for with `ra_wait_subscribed NAME [secs] "$RA_LAUNCHED_PID"`. `restart.sh` and the containers do not call it |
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

The GW records worker-executed targets in `.kxgw.routed` (`core/src/gw.q`); query-scaling
sends only those to workers and runs every other registered target in the GW.

**Composing on a tier result.** A GW-local handler that needs a tier result uses
`.kxgw.queryThen[target;query;{[r] ...}]`. The continuation runs in the GW when the
result arrives and its return value is the reply; it may return another `.kxgw.queryThen`, which
makes a chain. With the core alone the continuation runs at once (`.kxgw.dispatchThen` is
`cb .kxgw.dispatch[...]`). Under query-scaling the client is suspended with `-30!`, the worker
runs the query, the GW keeps serving, and `.kxgw.callback` runs the continuation and resumes
the client with its value; a signal inside the continuation reaches the client as the same
error text the synchronous strategy would raise — the one place a client can receive a signal
rather than an `` `error`msg `` dictionary, so a continuation that validates should return the
dictionary itself — and each chain step is its own request row,
so `REQ_TIMEOUT` applies per step. An unknown target reaches the continuation as the
`` `error`msg `` dictionary `.kxgw.query` returns. A handler passes a `.kxgw.queryThen` result
through as its tail value and never computes on it: under query-scaling it is the marker
`.kxgw.deferred` (`.kxgw.isDeferred`), not the reply.

```q
.kxgw.addTarget[`alertCount; {[p] .kxgw.queryThen[`rdb; "count energy"; {[n] `n`at!(n;.z.p)}]}];
```

A plain nested `.kxgw.query` works as a safety net: `.gw.i.syncReason[]` is non-empty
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
the client would otherwise receive the worker's raw result in place of its own). Such clients should call a GW-local target built on
`.kxgw.queryThen` or an `.api.*` entry point instead. Console and timer calls run synchronously.
Covered by `components/query-scaling/tests/unit/routing-test.q`, `tests/unit/gw-dispatch-test.q`
and `python3 components/query-scaling/tests/run_routing_e2e.py`, which runs the same checks
against the core alone and against a scaled stack.

## 4. Stateful component processes

See §2.5: subscribe through `core/utils/sub.q` and let it own connect, retry, reconnect,
replay and `.u.end`. The rules:

- never block the process waiting for a peer after startup: the helper's startup retry
  (`maxRetries`, backoff with jitter) is the only place a `sleep` is allowed, after that the
  shared timer entry reconnects; set `\t` (or arm `.sub.fastOn[]` after setting it) so the
  timer runs;
- in-memory state is gone after `restart.sh`. Rebuild it from the TP log with `replay:`log`
  when the state is a function of the day's rows (the default), give the helper a `reset` that
  clears your derived state too (the default empties only the subscribed tables), or persist
  the state under a directory the component owns and replay with `replay:`custom`; say which
  in the README's Trade-offs. A `-noPersist` deployment has no log to replay: the status says
  `skipped`, design for it (the fixture subscriber is simply live-only there);
- use `replay:`none` only for a process that republishes what it receives (the RTE): a replay
  would publish every enriched row of the day a second time;
- handle rows as tables (`t insert x`); never define a root `upd` beside the helper (it is
  kept as a fallback and warned about), and let `onEnd` do your end-of-day work instead of
  assigning `.u.end`;
- `.sub.status[]` and the `sub_*` metrics are the operator's view; mention the subscription
  name in the README's Mechanics.

### 4.1 A component that writes the HDB

Every partitioned table has one owning writer role, and nothing writes a partition except
through `core/utils/part.q` (loaded in every process by `main.q`). The core RDB owns the
streamed and partitioned tables by default; with intraday-writedown attached its WDB claims
them instead. A role writes only tables it owns, with one exception: a batch loader may write
a table it does not own for a date that is already closed. The design is in
[ARCHITECTURE.md](ARCHITECTURE.md) (storage ownership), the operator's view in
[OPERATIONS.md](OPERATIONS.md) (who writes what, and when a day is saved). For a process of
yours that writes:

1. **State the role once**, at start: `.part.setRole`alerts;`. A process with no role is
   refused at its first write.
2. **Claim the tables** from `src/catalog-ext.q`, attached with `ra_add_ext ALL` so every
   process resolves the same owners: `.catalog.claim[`alerts; `alertHistory; `$"energy-alerts"];`.
   Mirror it in `.comp.writers` and `.comp.owns`. Refuse to start when
   `.catalog.owner` of a table you need is not your role (`components/doc-ingest/src/ingest.q`
   is the model). Two roles claiming one table stops every process of the stack at start-up,
   so say in "Composed with" which components yours cannot share a table with.
3. **Build aside and commit.** `staged:.part.begin[root;date]`, write complete splayed tables
   under it (``(` sv staged,t,`) set ...``, enumerated against the root with `.Q.en`), call
   `.part.touch staged` between tables of a long build, then
   `.part.end[root;date;staged;()!()]`; `.part.abort staged` if your own write fails.
   `.part.write[root;date;table;data;()!()]` does all of it for one table.
   `components/batch-ingest/utils/hdbwrite.q` wraps the same calls for chunked loads.
   `.part.end` checks ownership again, writes the `.owner` marker, fills the other partitioned
   tables with stubs and removes the build. Reload the HDBs afterwards.
4. **Never** `set`, `upsert` or `.Q.dpft` onto a live `<HDB_DIR>/<date>/<table>` that does not
   exist yet, never `.Q.chk`, never `rm -rf` a live partition. The one in-place write allowed
   is the owner appending to its own existing table that is not a stub.
5. **Close the day only if you are the saver.** `.part.close[root;date;info]` writes the
   closure record; the process that owns the persisted tables (the core RDB, or the WDB) calls
   it, a loader does not.
6. **Anything you add to the HDB root that is not a partition ends in `$`.** q's `\l` walks
   every other entry, dot-directories included, and a text file or a half-written column
   there fails an HDB reload. Text markers are safe only inside a splayed table directory.
7. **Create nothing before `<HDB_DIR>/sym` exists.** The launcher makes it (`ra_ensure_dirs`
   calls `ra_ensure_sym`); a process started outside the launcher calls
   `.part.ensureSym[root]`, and a container command runs
   `components/deploy/docker/entrypoints/ensure-sym.sh <HDB_DIR>` first.

Test a writer with a unit suite that runs the real process against a scratch HDB
(`components/batch-ingest/tests/unit/batch-ownership-test.q`): the allow and refuse cases, the
markers, and a kill mid-build that leaves the live partition untouched.

## 5. Testing

The layers, from seconds to minutes. Every command runs from the repository root.

| Layer | Command | What it proves | Needs |
| --- | --- | --- | --- |
| contract | `python3 -m unittest discover -s tests` | `test_components.py`: manifest fields and semver, env declared, README title and sections, generated nav, hooks namespaced and parseable, load paths, modules match sources. `test_launcher.py`: component resolution, `-m`, the topology record, the refusals of `startup.sh`, start order. `test_sym_init.py`: creation of the HDB sym file. `test_deploy_chart.py`: the Helm chart's command lines | Python 3 and bash; the tests that need `q` or `helm` skip without them |
| unit | `q tests/unit/run-unit.q -q` (`-suite name`, `-timeout s`, `-junit path`) | every `tests/unit/*-test.q` and `components/*/tests/unit/*-test.q`, one child q per suite; see [tests/unit/README.md](tests/unit/README.md) | q |
| core e2e | `python3 core/tests/run_e2e.py [--keep] [-c list] [-m N] [--suite path] [--env K=V ...] [--port VAR ...] [--port-range N]` | a disposable stack on free ports through the lifecycle scripts: fail-loud configuration, startup, `e2e-test.q` (runs `api-test.q`, `rest-test.q`), shutdown scoping, watchdog flag. `python3 core/tests/run_sub_e2e.py` proves the shared subscriber against live stacks | q with kx.log, kx.printf, kx.rest; curl |
| component e2e | `python3 components/<c>/tests/run_e2e.py [--keep]` | the wrapper pattern of §2.8: core + `<c>` + declared dependencies, that component's `e2e-test.q`. Some wrappers take a composition flag (`--scaled`, `--strict`, `--with-dual-mode`); query-scaling also ships `run_routing_e2e.py`, `run_lifecycle_e2e.py` and `run_composition_e2e.py` | as above plus the component's prerequisites (OPERATIONS.md) |
| oracle | `python3 tests/oracle/run_oracle.py [--with-mcp] [--no-intraday]` | the fully composed stack against the dual-mode reference's recorded baselines ([tests/oracle/README.md](tests/oracle/README.md)) | kx.ai, the dual-mode venv with cached model; `uv` for `--with-mcp` |
| docs | `./scripts/gen-docs-symlinks.sh && mkdocs build --strict` | every link resolves, every nav page exists | `pip install -r requirements-docs.txt` |

Two checks sit outside those layers. `q tests/heat-index-test.q` checks the sample enrichment
`samples/enrichments/enrich-sample.q` numerically and needs no stack. `tests/live/` holds two
shell drivers that observe a real UTC midnight on a long-running stack; they are run by hand.

`--keep` leaves the temporary stack running for inspection; stop it with `shutdown.sh -e
<work dir>/env`. Results land in `*/tests/e2e-results/` (ignored by Git). Each harness
allocates its own ports, so suites can follow one another; two at once compete for the same q
processes by `-procName`, so run them serially.

Before a change is merged: contract and unit green; the component e2e green for the component
changed and for every component that `requires` it; the core e2e and the oracle green when
the core changed (§9); the docs build strict-clean; `bash -n` on every shell file touched and
`git diff --check`. A change to the lifecycle scripts also runs
`python3 components/query-scaling/tests/run_lifecycle_e2e.py` (the scale rule and the
double-start guard against real stacks). The scripts support macOS and Linux; run the suites
on both when the change touches scripts or process launch.

### 5.1 Continuous integration

`.gitlab-ci.yml` runs the whole suite in stage `test` and publishes the documentation site in
stage `deploy`.

| Job | Runs | When |
| --- | --- | --- |
| `contract` | `python3 -m unittest discover -s tests -v` in a `python:3.12-slim` image, no KDB-X | every branch push and merge request |
| `unit` | `q tests/unit/run-unit.q -q`, JUnit report from `tests/unit/results/junit.xml` | every branch push and merge request |
| `e2e: [core]` | `core/tests/run_e2e.py`, `core/tests/run_sub_e2e.py` | merge requests and the default branch; manual on other branches |
| `e2e: [intraday-writedown]` | the component's `run_e2e.py` | same |
| `e2e: [query-scaling]` | its `run_e2e.py`, `run_routing_e2e.py`, `run_lifecycle_e2e.py` | same |
| `e2e: [query-api]` | the component's `run_e2e.py` | same |
| `e2e: [batch-ingest]` | the component's `run_e2e.py` | same |
| `e2e: [composition]` | `run_composition_e2e.py` (intraday-writedown + query-scaling), query-api `--scaled` | same |
| `e2e-ai: [dual-mode]` | the component's `run_e2e.py`, then `run_e2e.py --strict` | same |
| `e2e-ai: [doc-ingest]` | the component's `run_e2e.py` | same |
| `e2e-ai: [mcp]` | the component's `run_e2e.py` | same |
| `e2e-ai: [composition-ai]` | dual-mode `--scaled`, doc-ingest `--scaled`, mcp `--with-dual-mode` | same |
| `oracle` | `tests/oracle/run_oracle.py --with-mcp` | same |
| `pages` (stage `deploy`) | `gen-docs-symlinks.sh`, `mkdocs build --strict -d public` | the default branch, after `contract` and, where it exists, `unit` |

- **One script per stack job.** Every `e2e`, `e2e-ai` and `oracle` job runs
  `python3 tests/ci/run_suite.py <suite>`, which calls the harnesses above one after another
  exactly as a developer does, keeps going after a failed run and writes
  `ci-results/junit-<suite>.xml`. `python3 tests/ci/run_suite.py --list` prints the suites; run
  one locally the same way to reproduce a job.
- **Runner.** Every job except `contract` and `pages` runs on a runner tagged `kdbx` and exists
  only when the CI/CD variable `KDBX_RUNNER` is `"1"`; without it the pipeline is `contract`
  (and `pages`) alone. The runner provides bash, `q` on PATH with kx.log, kx.printf and kx.rest,
  python3 and curl. `e2e-ai` and `oracle` also need kx.ai, `uv` and, the first time, network
  access to the package index and the model hub; `KDBX_RUNNER_AI` set to `"0"` leaves those
  jobs out. The licence is installed on the runner or passed as the base64 of `kc.lic` in
  `KDB_LICENSE_B64`. `tests/ci/setup.sh` checks all of this at the start of each job and says
  what is missing.
- **One pipeline per push.** `workflow:rules` drops the branch pipeline of a branch that has an
  open merge request, so each push runs every job once.
- **Serial KDB-X jobs.** `unit` and the stack jobs share the resource group `kdbx-stack`, so
  one runs at a time. `tests/ci/cleanup.sh` stops only stacks the job itself started.
- **Artifacts.** `unit` keeps `tests/unit/results/`; the stack jobs keep `ci-results/` (results,
  process logs, JUnit) for two weeks, whether the job passed or not.
- **Timeouts.** `unit` 15 minutes, every stack job one hour. `run_suite.py` keeps a suite
  inside that: 25 minutes for each harness run (40 for the oracle) and 45 for the suite
  (`CI_SUITE_BUDGET`, seconds). A run that is stopped, or that the suite has no time left to
  start, is reported as failed, and the JUnit report is rewritten after every run. A suite
  that gains a run keeps the sum of its usual run times under the suite budget.
- **Not in CI.** The gpu component's e2e (it needs kx.cuvs and an NVIDIA GPU), image builds and
  cluster installs of the deploy component, and `tests/live`. The gpu and deploy contract and
  unit suites do run, in `contract` and `unit`.

## 6. Composing with other components

- `requires` is attached for you: `-c energy-alerts` brings its dependencies, in dependency
  order, and `component.env` files are sourced in that order, so a dependency's defaults are
  visible to yours.
- `overrides` names a core process whose behaviour you replace (query-scaling replaces the
  GW's dispatch). Giving a process a role and an extension file without taking over its job
  (intraday-writedown's query RDB: `RDB_ROLE`, `ra_add_ext RDB`) is `extends`;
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
- Known limits of the shipped set are listed in [OPERATIONS.md](OPERATIONS.md):
  `intraday-writedown` with `query-scaling` is
  exact (every RDB sheds on the WDB's cuts and nobody is elected: the WDB is the only saver);
  `gpu` degrades without `kx.cuvs`; `deploy` is not
  attachable; more than one REST adapter is Linux-only behaviour.
- Test the composition you claim: the component harness takes `-c a,b`.

## 7. Versioning

| Field | Bump when |
| --- | --- |
| `core/VERSION` | MAJOR: a hook, manifest field or launcher function changes incompatibly. MINOR: one is added. PATCH: behaviour fix, no contract change |
| `.comp.version` | anything the component declares or exposes changes (manifest, env variables, targets, tiers, processes) |
| `.comp.core` | the set of core hooks the component uses changes; set it to the highest version the table below gives for any of them. Its MAJOR must equal the core's or the launcher refuses the component |

Only the major has to match, so a manifest may name a lower core version than the one it runs
on. `.comp.core` is the lowest core version that has everything the component uses. Each row
gives the minimum core for a group of hooks; a component that uses hooks from several rows
names the highest:

| The component uses | Minimum `.comp.core` |
| --- | --- |
| the hooks of §1.1 that no other row names | `"1.0.0"` |
| `.kxgw.addRoutedTarget` | `"1.1.0"` |
| `.kxgw.queryThen`, `.kxgw.dispatchThen`, `.kxgw.deferred` / `.kxgw.isDeferred`, `.kxgw.addEntryPoint`, `.rdb.fillPartitions`, `.rdb.eodFailed`, `.rdb.addHdb` on any role, the `scales` and `topology` hooks | `"1.2.0"` |
| the RDB election and the fenced end of day: `.u.regRDB` with a role and priority, `.u.rdbReady`, `.u.eodAck`, `.rdb.eodPriority`, `.rdb.eodClear`, `.rdb.eodPast`, `.rdb.tpDate`, `.rdb.held` / `.rdb.eodConfirmed`, `.u.endAs` | `"1.3.0"` |
| the shared subscriber `.sub.*` and its `sub_*` metrics | `"1.4.0"` |
| storage ownership and the partition primitives: `.catalog.claim` / `.catalog.owner` / `.catalog.owned` / `.catalog.owners`, `.part.*`, the manifest fields `.comp.writers` and `.comp.owns`, `.u.eodOwner`, `.u.subInfo`, `.rdb.tpInfo`, the RDB role `query`, `ra_ensure_sym`, `PART_STAGE_MAX_AGE_HOURS` | `"1.5.0"` |

Of the shipped components, intraday-writedown, query-scaling, batch-ingest, doc-ingest and
dual-mode name `"1.5.0"`; query-api, gpu, mcp and deploy name `"1.0.0"`. The core exposes its
version to every process as `.ra.coreVersion`.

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
   `u.q`, `main.q` or `launch.sh`; then the same on Linux.
4. Scripts stay Bash 3.2 and BSD/GNU portable (`sed -i.bak`, no `grep -P`, no `readlink -f`).
   They act only on processes of their own stack (same checkout, same configured port);
   `tests/test_launcher.py` and the core e2e's shutdown-scoping checks guard that.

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
- [ ] a process that writes the HDB: role set, tables claimed in `src/catalog-ext.q` and
      mirrored in `.comp.writers` / `.comp.owns`, every write through `.part.begin` /
      `.part.end`, no `.Q.chk`, no `.Q.dpft` or `set` onto a live path (§4.1)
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
      updated, suites run on Linux as well as macOS
- [ ] `git diff --check` clean; no edits under `core/` from a component change; nothing
      committed under `docs/`, `site/`, `public/`, `app/`, `ci-results/`, `tests/unit/results/`
      or `*/e2e-results/`
