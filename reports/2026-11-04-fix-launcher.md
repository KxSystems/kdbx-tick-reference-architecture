# Launcher fixes — 2026-11-04

Fixes for the shell-launcher findings of [2026-11-04-deployment-combos.md](2026-11-04-deployment-combos.md):
B5, B7, B9, B10, B11, B12 and the four "minor" items that concern the scripts. Nothing in q
changed; the q-side findings (B1–B4, B6, B8, B13) are out of scope here. Branch
`architecture-decomposition-by-component`, uncommitted.

**Files changed**

| File | Change |
|---|---|
| `core/scripts/lib/launch.sh` | caller-relative `-e`; attachability guard; cycle detection; `all` mixed in `-c`; `ra_validate_scale`; `ra_scaling_components`; `ra_port_in_use`; `ra_alive_processes`; component lines in the topology record (`comp_<n>_topology`) read back as `RA_TOPO_<KEY>`; the scale rule documented in the header; a latent stderr-silencing bug in `ra_wait_port` fixed (see B12) |
| `core/scripts/startup.sh` | `-m` validated and marked explicit; warning when `-m` is given and nothing scales; already-running and port-in-use refusals before anything launches; `-n` dry run; the header says when the scale is the default; after a `[DEAD]` the live processes and the way out are printed |
| `core/scripts/shutdown.sh` | never creates directories (pause flag only when the log directory exists); rejects stray arguments |
| `core/scripts/restart.sh` | options and the process name in any order |
| `core/scripts/monitor.sh` | usage on bad options; rejects stray arguments |
| `components/query-scaling/scripts/hooks.sh` | counts come from `RA_SCALE` / `RA_TOPO_REST_GW_COUNT`, never from the record; `comp_query_scaling_scales`, `comp_query_scaling_topology`; readiness predicate can no longer pass vacuously |
| `components/query-scaling/scripts/scale.sh` | options in any position; header states that the record describes the running stack only |
| `tests/test_launcher.py` (new) | 24 q-free tests of the above |
| `components/query-scaling/tests/run_lifecycle_e2e.py` (new) | 35 checks with real stacks: B5 and B12 end to end |
| `components/_template/scripts/hooks.sh` | commented stubs for the two optional hooks |
| `components/query-scaling/README.md`, `core/README.md` | `## Testing`: the two new one-liners |

## B5 (medium): startup reused the previous run's worker and REST counts

- **Root cause.** `comp_query_scaling_i_workers` / `_i_rest_count` read `SCALE=` and
  `REST_GW_COUNT=` from `$PROCESS_LOG_DIR/.topology` in preference to `RA_SCALE` / the env, and
  `startup.sh` ran the `env` hooks (which compute the leader's `-hdbPort` list, the dual-mode
  reader links and the header line) before `ra_record_topology` overwrote the record. So the
  header, the leader's reload list and dual-mode's links followed the OLD record while
  `comp_query_scaling_start` ran later against the NEW one.
- **Rule chosen** (documented in the `launch.sh` header and the hooks):
  * `RA_SCALE` is the single source of the worker count. **An explicit `-m` always wins.**
  * With no `-m`, a **fresh start uses the environment/default (1)** — never the record. The same
    holds for the REST adapter count (`REST_GW_COUNT` from the env files).
  * The record describes the **running** stack. Only the scripts that act on one — `restart.sh`,
    `monitor.sh`, `shutdown.sh`, `scale.sh`, `mcp.sh`, `batch-load.sh`, ... — load it, through
    `ra_read_topology`, which sets `RA_SCALE`, `S_FLAG`, `RA_COMPONENTS` and exports every other
    `KEY=value` line as `RA_TOPO_<KEY>`. `scale.sh` keeps the record current (`SCALE`,
    `REST_GW_COUNT`), as before.
  * Hooks never open the record. `comp_query_scaling_i_workers` is `${RA_SCALE:-1}`;
    `_i_rest_count` is `${RA_TOPO_REST_GW_COUNT:-${REST_GW_COUNT:-1}}`. dual-mode (reader links,
    per-worker extensions), gpu (designated HDBs) and doc-ingest (refresh list) already go
    through `comp_query_scaling_i_workers`, so every consumer agrees without further edits.
  * A component contributes its own lines to the record with a new optional hook
    `comp_<n>_topology` (query-scaling: `REST_GW_COUNT=<n>`), and declares that it sizes itself
    from `-m` with `comp_<n>_scales`.
- **Evidence.** `run_lifecycle_e2e.py` (35/35, macOS and Linux): after a `-m 2` run (and a
  `scale.sh up 1` that left `SCALE=3`), `-m 3` prints `[3 worker triplet(s), 1 REST adapter(s)`,
  verifies `RDB_2 HDB_2 QP_2` and the leader RDB's `CLI_ARGS[`hdbPort]` is base + HDB_0 + HDB_1 +
  HDB_2 (four entries; the end-of-day reload reaches HDB_2). After `scale.sh rest-up 1`
  (`REST_GW_COUNT=2`), a start with no `-m` prints `[1 worker triplet(s), 1 REST adapter(s)`,
  runs exactly one triplet and one adapter (11 `[OK]`), the leader's list is base + HDB_0, and
  the record is rewritten `SCALE=1 REST_GW_COUNT=1`. `monitor.sh status` and `scale.sh status`
  follow the record of the running stack (RDB_2 expected after `scale.sh up 1`).
  `test_launcher.py`: `test_explicit_scale_wins_over_the_previous_runs_record`,
  `test_default_scale_ignores_the_previous_runs_record`, `test_topology_record_roundtrip`,
  `test_monitor_follows_the_record_of_the_running_stack`.

## B7 (low/medium): `-c deploy` and `-c _template` were accepted

- **Root cause.** `ra_add_component` only checked for a directory and a `component.q`; the `_*` /
  `deploy` skip lived in the `all` branch alone.
- **Change.** `ra_attachable_or_die` runs for every name, including names pulled in through
  `requires`: `_*` → "Component _x is not attachable: components/_* are templates to copy
  (CONTRIBUTING.md §2.1), not components"; `deploy` → "Component deploy is not attachable — it
  is the packaging layer, not a runtime component; see components/deploy/README.md". Exit 1
  before anything is composed or started.
- **Evidence.** `test_deploy_and_templates_are_not_attachable`, `test_deploy_and_template_refused_by_the_script`
  (also `-c query-scaling,deploy` and `-c _mine`).

## B9 (low): a `requires` cycle recursed forever

- **Root cause.** A component was appended to `RA_COMPONENTS` only after its requirements had
  resolved, so `a → b → a` (or `a → a`) never hit the "already attached" early return.
- **Change.** `RA_RESOLVING` holds the chain being walked; re-entering a name on it fails with
  the path: `Component requires cycle: a -> b -> c -> a (fix .comp.requires in
  components/<name>/component.q)`. Diamonds (`top → left,right → base`) still resolve to
  `base left right top`.
- **Evidence.** `test_requires_cycle_is_reported_with_its_path`, `test_self_requires_is_a_cycle`,
  `test_diamond_dependencies_are_not_a_cycle`.

## B10 (low): `-m 0` and non-numeric `-m` accepted; readiness always passed

- **Root cause.** No validation of `OPTARG`; the predicate `0<=count select from WORKERS where
  alive` is vacuously true.
- **Change.** `ra_validate_scale`: `-m` must match a positive integer with no leading zero
  (`0`, `01`, `abc`, `-1`, `2x`, `''` → `Invalid -m '<v>': the scale must be a positive integer
  (1, 2, 3 ...)`, exit 1, nothing created). The readiness predicate is now
  `(N>0)and N<=count select from WORKERS where alive`, and `comp_query_scaling_verify` refuses a
  non-positive `N` outright.
- **Decision: `-m` with no scaling component is a warning, not an error** — `WARN: -m 2 has no
  effect: none of the attached components scales (query-scaling does)` on stderr, exit 0. An
  error would break `-c all -m N` the moment a host skips query-scaling, and would turn a harmless
  flag in a saved command line into a failed start; the warning names the only component that
  honours it. The check is generic: a component opts in with `comp_<n>_scales`.
- **Evidence.** `test_scale_validation`, `test_bad_scale_is_refused_before_anything_starts`,
  `test_scale_without_a_scaling_component_warns`.

## B11 (low): a relative `-e` resolved against the repo root

- **Root cause.** `ra_init` does `cd "$RA_HOME"` before any script looks at `-e`.
- **Change.** `ra_init` records `RA_CALLER_PWD=$PWD` first; `ra_env_compose` resolves a
  non-absolute path against it (`ra_resolve_caller_path`), and the not-found message says where it
  looked. Every script goes through `ra_env_compose`, so startup, shutdown, restart, monitor,
  scale.sh, mcp.sh, batch-load.sh, reload-hdb.sh and enrich.sh are all covered. The header's
  `Config:` line and the record's `ENV_FILE=` now show the absolute path.
- **Evidence.** `test_relative_env_path_is_resolved_against_the_callers_cwd`,
  `test_relative_env_from_another_directory`, `test_relative_env_in_every_script` (shutdown,
  monitor, restart, scale.sh from another directory).

## B12 (low): a second startup on a live stack reported success

- **Root cause.** Nothing checked for a running stack; the duplicates died with "Address already
  in use" after the fork, the two-pass liveness check then found the originals (same `-procName`,
  same port, same checkout) and exit was 0.
- **Decision: refuse up front, exit 1, launch nothing.** After the `env` hooks (so every port is
  known) `startup.sh` lists `ra_alive_processes` over the expected set: a process counts only if it
  is this user's, from this checkout, with the port this configuration gives it — so a second
  stack of the checkout on other ports is still allowed. On a hit it prints `ERROR: this stack is
  already running (config [...]). Up now:` with one `[UP] NAME port P` line each, then the three
  ways out (`monitor.sh -e` to relaunch dead members, `restart.sh NAME -e`, `shutdown.sh -e &&
  startup.sh ...`), and exits 1 without touching the record or the pause flag. A second check
  connects to every expected port and refuses with `[BUSY] NAME port P is already in use by
  another process` when a foreign holder has it (the "port held by a foreign process" row of the
  combos report now fails before anything starts instead of after 14 s).
- **Decision on a genuine `[DEAD]`: no rollback.** The live processes are left running — their
  logs and state are the evidence — and startup prints `Left running (not rolled back ...)`, the
  `[UP] NAME port P` list, `monitor.sh -e` to relaunch the dead ones or `shutdown.sh -e` to stop
  everything; exit 1 as before.
- **Found on the way.** `ra_wait_port` (and my first `ra_port_in_use`) ended with
  `exec 3>&- 2>/dev/null`: an `exec` with only redirections applies them to the *script*, so
  the moment the QR bound its port, startup.sh's stderr was redirected to `/dev/null` for the
  rest of the run — every later `WARN`/`[DEAD]` line of a query-scaling start was lost. Now
  `exec 3>&-`.
- **Evidence.** `run_lifecycle_e2e.py` B12 block (6 checks): second `startup.sh -m 2` exits 1,
  names the running processes and the way out, launches nothing (no `Started` line, record
  byte-identical), `monitor.sh status` shows all 14 `[OK]`, the GW's `.z.i` is unchanged and
  `startup.log` has no "Address already in use". `test_already_running_stack_is_refused` (faked
  `pgrep`/`ps`, no `-n`: the script refuses on its own, a same-name process on another port is
  ignored, the record is not written), `test_port_held_by_another_process_is_refused` (a Python
  listener on `HDB_PORT`).

## Minor

- **`restart.sh -e E RDB` → "Unknown procName: -e".** `$1` was taken before `getopts`. The
  script now walks its arguments itself: the name and `-e`/`-s` in any order, one name only,
  usage on stderr otherwise. `scale.sh` got the same treatment (`scale.sh -e E status`,
  `scale.sh up 2 -e E`, stray arguments rejected). `startup.sh`, `shutdown.sh` and `monitor.sh`
  have no positional arguments; they now reject stray ones instead of ignoring them.
  Tests: `test_restart_accepts_options_in_any_position`, `test_scale_accepts_options_in_any_position`,
  lifecycle check `A: scale.sh -e E status (option first)`.
- **`-c all,mcp` → "Unknown component: all".** `all` may now stand alone or appear anywhere in
  the list; it expands to every attachable component and duplicates collapse (`-c all,mcp` ≡
  `-c all`). Tests: `test_all_skips_them_and_mixes_with_names`, `test_all_mixed_with_a_name`.
- **`shutdown.sh` with no `-e` created `app/proclogs`.** The `mkdir -p` for the pause flag is
  gone: the flag is written only when the log directory already exists (a directory that was never
  started in has no watchdog to pause). Test: `test_shutdown_never_creates_directories`.
- **New: `startup.sh -n` (dry run).** Resolves, composes, validates, runs the running/port checks,
  prints the header and `Would start: [...]`, exits 0 without starting anything. It is what most of
  `test_launcher.py` drives and a cheap way to check a `-c`/`-e`/`-m` line before a real start.

## Test evidence

macOS 26 (`/bin/bash` 3.2.57), KDB-X q on PATH; other agents' harnesses ran concurrently.

| Suite | Result |
|---|---|
| `bash -n` on every touched script, `/bin/bash` 3.2 (macOS) and bash 5.3 (Linux) | all parse |
| `python3 -m unittest discover -s tests` | 35 tests OK (24 new in `test_launcher.py` + 11 existing) |
| `python3 -m unittest tests.test_launcher` on Linux (bash 5.3, repo copied to `/tmp/ktra-launcher`) | 24 OK |
| `python3 components/query-scaling/tests/run_lifecycle_e2e.py` | 35/35 macOS; 35/35 Linux |
| `python3 core/tests/run_e2e.py` | 55/55 |
| `python3 components/query-scaling/tests/run_e2e.py` | 69/69 |
| `python3 components/query-scaling/tests/run_routing_e2e.py` | 42/42 (core 20 + scaled 22; the brief said 41/42) |
| `python3 components/intraday-writedown/tests/run_e2e.py` | 56/56 |
| `python3 components/dual-mode/tests/run_e2e.py --scaled` | see below |
| `python3 components/doc-ingest/tests/run_e2e.py --scaled` | see below |
| `python3 components/query-api/tests/run_e2e.py --scaled` | see below |

Nothing of mine was left running on either host (checked with `pgrep -f` on the work-dir names
after every run); the Linux copy under `/tmp/ktra-launcher` was removed afterwards.

**The three `--scaled` suites are blocked by a concurrent q edit, not by this change.**
`dual-mode --scaled`, `doc-ingest --scaled` and `query-api --scaled` each stop at 19/23 because
the GW dies at load with

```
'assign
  [10] components/query-scaling/src/gw-ext.q:156: .gw.i.compose:{[reqID;cb]
    prev:REQUESTS[reqID;`cont];
        ^
```

`prev` is a q keyword; the line belongs to the B8 fix another agent is writing in
`components/query-scaling/src/gw-ext.q` (file mtime 16:51–16:52 local, i.e. during this run;
the file is q source and not mine to touch). Evidence that the launcher is not the cause:
`query-scaling/run_e2e.py` (the same composition, same launcher) passed 69/69 at 16:49, one
minute before that edit landed; `dual-mode/run_e2e.py` without `--scaled` (which does not load
that file) passed 73/73 at 16:55 with every launcher change in place; the three failures were
retried three times (16:52, 16:53, 16:55) with the same `'assign`. Rerun once that file loads:

```bash
python3 components/dual-mode/tests/run_e2e.py --scaled      # expected 76/76
python3 components/doc-ingest/tests/run_e2e.py --scaled     # expected 71/71
python3 components/query-api/tests/run_e2e.py --scaled      # expected 59/59
```

## Recommended documentation changes (for the docs agent)

**OPERATIONS.md**

- §2 "Start", after the `.topology` sentence (line ~92): replace "The attached set, scale and
  env file are recorded in `$PROCESS_LOG_DIR/.topology`, so the other scripts only need the same
  `-e`." with:
  > The attached set, scale, REST adapter count and env file are recorded in
  > `$PROCESS_LOG_DIR/.topology`, so `restart.sh`, `monitor.sh`, `shutdown.sh` and `scale.sh`
  > only need the same `-e`. The record describes the **running** stack: `scale.sh` keeps it
  > current, and the next `startup.sh` does not read it — a fresh start sizes itself from its own
  > `-m` (or 1, and `REST_GW_COUNT` from the env) every time.
- §2, new paragraph on refusals:
  > `startup.sh` exits 1 and starts nothing when: `-m` is not a positive integer; a `-c` name is
  > unknown, a template (`_*`), `deploy`, or part of a `requires` cycle (the path is printed); a
  > process of this stack — same checkout, same configured port — is already running (the `[UP]`
  > list and the way out are printed: `monitor.sh -e` relaunches dead members, `shutdown.sh -e`
  > stops everything); or a stack port is held by another process (`[BUSY]`). `-m` with no
  > attached component that scales is a warning. `startup.sh -n` performs all of these checks
  > and prints what would start, without starting it.
- §2, after the `[OK]`/`[DEAD]` paragraph (line ~89): add
  > When a process dies during initialisation the others are left running (no rollback); the
  > output lists them as `[UP] NAME port P` with the `monitor.sh` / `shutdown.sh` commands.
- §5 "Restart": note that `restart.sh` and `scale.sh` accept their options in any position
  (`restart.sh -e E RDB` works), and that a relative `-e` is relative to the current directory in
  every script.
- Line ~190: "`-c deploy` is rejected and `-c all` skips it" — now true; add "`-c _template`
  (any `_*`) is rejected the same way, and `all` may be combined with names (`-c all,mcp`)".
- §7 troubleshooting table: add
  | `this stack is already running` from `startup.sh` | the stack (or part of it) is up on these ports: `monitor.sh -e` to fill in dead members, `shutdown.sh -e` first to start over |
  | `port ... is already in use by another process` | a foreign process holds a stack port: `lsof -nP -i :PORT`, or change the port in the env file |
  | `Invalid -m` | `-m` takes a positive integer |
  | `-m N has no effect` | no attached component scales; attach query-scaling or drop `-m` |

**core/README.md** (beyond the `## Testing` lines already added): the sample startup output
near line 113 shows `Config: [.env]`; it is now the absolute path. The `startup.sh` usage block
should list `-n` and the `-m` rule; the `.topology` sentence at line ~134 should carry the
"running stack only" clause above.

**CONTRIBUTING.md** §2.6 (lifecycle hooks table): two optional hooks —
`comp_<name>_scales` (return 0 when the component sizes itself from `RA_SCALE`; `startup.sh`
warns when `-m` is given and no attached component defines it) and `comp_<name>_topology`
(echo `KEY=value` lines for the topology record; read back as `RA_TOPO_<KEY>` by the scripts
that act on a running stack). Also §2.2: "the graph is acyclic" is now enforced by the launcher
with the cycle path, not only by the test.

**components/query-scaling/README.md** "How it attaches": "worker count from `-m`" → "worker
count from `-m` (default 1) at startup; `scale.sh` changes it on the running stack and records
it, but the next start uses its own `-m` again".

**components/_template/scripts/hooks.sh**: commented stubs for `comp_template_scales` and
`comp_template_topology` are already added (this report's diff); CONTRIBUTING §2.6 should
mention them.

## Unresolved / out of scope

- B1–B4, B6, B8, B13 (q source) are untouched.
- `monitor.sh` relaunches a dead process without the already-running refinement (that is its
  job); it still relies on the record, as designed.
- The port-in-use pre-check connects to each expected port once; a service that accepts and
  immediately closes would still be reported `[BUSY]`, which is the right answer.
