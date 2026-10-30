# Manual attach validation — core + every component (macOS, 2026-10-30)

Repo: `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture` (uncommitted working tree; nothing committed).
Method: operator path only — a 5-line env file per composition pointing `TPLOG_DIR/HDB_DIR/IDB_DIR/PROCESS_LOG_DIR` into
`.../scratchpad/attach/<combo>/` (+ `FH_TIMER=5000`), default ports (checked free with `lsof -i :5010-5060 -i :8000`),
`core/scripts/startup.sh -e <env> -c <list>`, `monitor.sh status`, a smoke query through the GW, `restart.sh <PROC>`,
`shutdown.sh`, then `pgrep -x q` empty. Every composition started from an empty data dir. Not a single step was taken from
the test harnesses. Outputs per combo are in `scratchpad/attach/<combo>/{env,startup.out,smoke.out,proclogs/}`.

## Per-composition results

| # | `-c` | Procs | Startup | Smoke through GW | Restarted (OK) | Shutdown clean | Doc gaps / notes |
|---|---|---|---|---|---|---|---|
| 1 | core | 6 | 3 s | `` .kxgw.query[`all;"count energy"] -> `rdb`hdb!5 0 ``; `/energy/meta` REST | RDB | yes, 0 q left | After a DB restart the GW shows `No available RDB` for up to 60 s; `.kxgw.reconnect[]` fixes it instantly — documented in core README but not in components/README. Nothing says the first `rdb` count is 0 until the first `FH_TIMER` tick |
| 2 | intraday-writedown | 8 | 2 s | `` `rdb`hdb`idb!1 0 0 `` | IDB, RDB (writedown) | yes | None; README accurate |
| 3 | query-scaling -m 2 | 14 | 3 s | `` `rdb`hdb!2 0 `` via QR; REST on 5019; `scale.sh status`; WORKERS alive | QP_1 | yes | None |
| 4 | query-api | 6 | 3 s | `.api.query`, `.api.qsql`, `.api.tables`; `exec .q.system` rejected | GW (API present after restart) | yes | None |
| 5 | batch-ingest | 6 | 2 s | README's exact `batch-load.sh` command: 1228 rows in `2022.01.01` visible on `hdb` without restart; `reload-hdb.sh` OK | HDB | yes | None |
| 6 | dual-mode | 6 | 3 s | README pipeline: chunk-pdf (17 chunks) -> batch-load content -> enrich.sh real MiniLM (6 s) -> embed_query -> `.api.searchVec` returns pages 1,2,4; `.api.listIndexes` hnsw0+bm25; index reloaded from disk after HDB restart (vectorCapable in 1 s) | HDB | yes | (a) `enrich.sh` default output wrote `samples/data/embeddings/*.csv` INTO THE CHECKOUT — fixed. (b) README pipeline omitted `-e` on batch-load/enrich and gave `embed_query.py` only as a comment without the venv python — fixed |
| 7 | doc-ingest | 7 | 6 s | `.rag.ping/createCollection/insert/listCollections/search` all OK; today's content/vectors partitions written; tokens present (pykx tokenizer ready) | INGEST (ping after 1 s, catalogue persisted) | yes | README `.rag.insert` example named `m1`/`m2` without saying what JSON keys the listener reads (`source_id`, `source_name`, `page_number`, `type`) — fixed |
| 8 | gpu (macOS) | 6 | 3 s | Starts; prints `GPU index on HDB: kx.cuvs unavailable — cagra0 not served (hnsw0/bm25 unaffected)`; `cuvsCapable` 0b; `cagra0` request -> clear envelope error; `hnsw0` serves | HDB (same status after) | yes | None (degradation is explicit in startup output, `.hdb.cuvs.status[]`, HDB log) |
| 9 | mcp | 6 + py | 6 s | `/health` ok, `/ready` JSON, README `test_client.py list` (4 structured tools, no search tools), `kdbx_query` call, `mcp.sh status` | MCP (health after 5 s) | yes, server stopped | `Started MCP` line was not indented like the others — fixed (cosmetic) |
| 10 | all -m 2 | 17 + py | 15 s | **FAILED before fix**: `Unknown component: README.md (no components/README.md)` — `-c all` did `ls components/`. After fix: all readiness lines; `` `rdb`hdb`idb!4 0 0 `` via router; `.api.searchVec`; `searchVecGpu` -> "No QP workers available" (no GPU); `.rag.ping`; `/ready`; REST 5019 | CHAINED_RDB, QP_0 (+IDB in re-run) | yes, 17 q + MCP | Defect fixed in launch.sh; deploy correctly excluded |
| 11 | intraday-writedown,query-scaling -m 2 | 16 | 4 s | `` `rdb`hdb`idb!2 0 0 `` via workers; REST `/energy/idb` | RDB_1, IDB | yes | Starts and routes, BUT with `FLUSH_INTV_MIN=1` after the first flush: CHAINED_RDB 68 rows, RDB_0 (worker replica) 69, IDB 1, `all` via router -> `69 0 1` = double count. Replicas are followers, not chained RDBs (both READMEs said "future" but not the consequence) — documented in both READMEs and OPERATIONS.md |

Re-runs after the fixes (same path): core, dual-mode (enrich default output now `<parent of HDB_DIR>/embeddings/`, no repo pollution), mcp (indented line), all -m 2 (17 procs, restart IDB, clean shutdown) — all green.

## Defects found and fixed

| File | Symptom | Fix |
|---|---|---|
| `core/scripts/lib/launch.sh` `ra_resolve_components` (~l.104) | `startup.sh -c all` exits 1 with `Unknown component: README.md` because `ls -1 components/` includes the overview README | Iterate `components/*/` directories, skip `_*` and `deploy`, require `component.q` |
| `components/dual-mode/scripts/enrich.sh` l.6, l.52 | Default `-o` was `$SAMPLE_DATA/embeddings/...` = inside the checkout's `samples/data/`; running the README pipeline created untracked files in the repo | Default is now `<parent of HDB_DIR>/embeddings/content-<date>.csv` (same convention as `aiu/`, `cagra/`); header comment updated; dual-mode README states it |
| `core/scripts/startup.sh` | Component summary lines ("Intraday flush: ...", "Query scaling: ...") printed BEFORE the "Starting Tick Reference Architecture" header, so the header block read out of order | Header first, then component env hooks (whose lines now sit inside the block), then Schema dir/Catalog (which dual-mode's hook modifies) |
| `core/scripts/shutdown.sh`, `restart.sh`, `monitor.sh` | The same component summary lines were repeated on every shutdown/restart/monitor run (noise, e.g. in cron'd monitor output) | env hooks run with stdout to /dev/null in those three scripts (they only need the launch-variable side effects); batch-load/reload/enrich already did this |
| `components/mcp/scripts/hooks.sh` `comp_mcp_start` | `Started MCP [...]` line not aligned with the `  Started <PROC>` lines | Indented through `sed` |
| `components/doc-ingest/README.md` | `.rag.insert` example did not say which JSON keys populate `sourceID/sourceURI/page/chunkType` | Example now builds `m1` with `source_id/source_name` and `page_number/type`, plus a mapping sentence |
| `components/dual-mode/README.md` | Pipeline commands lacked `-e` (needed whenever the stack has a custom env), `embed_query.py` only in a comment without the venv python; no statement of where enrich output lands | Fixed |
| `components/intraday-writedown/README.md`, `components/query-scaling/README.md` "Composed with" | Said replicas-as-chained-RDBs was "future" without stating the operator-visible consequence | State the double count of `all` after the first flush and the workaround (query one tier) |
| `components/README.md` | Attach snippet gave only `startup.sh`; no verify/stop, no pointer to an operator guide | Added monitor/shutdown lines and the OPERATIONS.md pointer |
| `README.md` (top level) | Described only `tick/` and `tick-x/`; the core + components layout and the new guide were absent | Added a "core + components" entry with links to core, components, OPERATIONS.md, ARCHITECTURE.md |
| `mkdocs.yml` | — | `Operations: OPERATIONS.md` added to nav (strict build passes) |

New file: `OPERATIONS.md` (top level, in the mkdocs nav): prerequisites per component, the attach recipe (env file -> startup -> verify -> smoke -> restart/shutdown), the component/process/port/env table, the compositions run (table above, condensed), known limits (iw+qs double count, gpu without kx.cuvs, deploy, macOS REST adapters, MCP not watched by monitor.sh, two stacks per host, first feed tick), and a troubleshooting table.

Not touched: IMPLEMENTATION.md, ARCHITECTURE.md, reports/, ~/.claude memory, components/gpu/src, components/gpu/tests (gpu README untouched too).

## Harness results after the fixes

All run after every fix above (background, free ports, each in its own stack), all exit 0:

| Harness | Result | Expected |
|---|---|---|
| `python3 core/tests/run_e2e.py` | 55/55 (23 s) | 55/55 |
| `components/intraday-writedown/tests/run_e2e.py` | 56/56 (140 s) | 56/56 |
| `components/query-scaling/tests/run_e2e.py` | 69/69 (70 s) | 69/69 |
| `components/query-api/tests/run_e2e.py` | 59/59 (9 s) | 59/59 |
| `components/batch-ingest/tests/run_e2e.py` | 53/53 (11 s) | 53/53 |
| `components/dual-mode/tests/run_e2e.py` | 66/66 (30 s, real model) | 66/66 |
| `components/doc-ingest/tests/run_e2e.py` | 69/69 (15 s) | 69/69 |
| `components/gpu/tests/run_e2e.py` | 50/50 (7 s; CAGRA and cpu-vs-gpu on the CPU fallback — this run's log labels them PASS, no line reads SKIP) | 50/50 with 2 SKIPs |
| `components/mcp/tests/run_e2e.py` | 45/45 (17 s) | 45/45 |

After the harnesses: `pgrep -x q` empty, no `mcp-server`, nothing listening on 5010-5060 or 8000.

`python3 -m unittest discover -s tests`: 8/8 OK. `./scripts/gen-docs-symlinks.sh && mkdocs build --strict`: builds (70 symlinks, only the pre-existing INFO lines about CLAUDE.md directory links).

## Left as is / unsupported (and why)

- `intraday-writedown` + `query-scaling`: starts, routes and restarts fine, but `all` through the router double counts flushed rows (replica RDB_i keep the whole day; only CHAINED_RDB sheds). Making replicas chained RDBs is ARCHITECTURE.md §7 future work; documented, not changed.
- `gpu` on macOS: `cagra0` cannot be served (no `kx.cuvs`); clean degradation verified. The CAGRA path itself is another agent's job on the Linux host.
- `deploy` is not attachable by design (`-c all` skips it; `-c deploy` is rejected).
- More than one REST adapter on macOS is demonstrative (SO_REUSEPORT semantics) — already documented.
- `monitor.sh` does not watch the MCP server (not a q process) — documented; `mcp.sh status` does.
- Observed but not changed: the GW takes up to 60 s to reconnect to a restarted DB tier unless `.kxgw.reconnect[]` is called (documented behaviour; now also in OPERATIONS.md).
- Observed in `-c all`: INGEST is launched before the query-scaling worker HDBs (component order), which is harmless because it dials the HDBs lazily at refresh time; its startup log shows no warning.

## Tooling notes (not product defects)
Three times a q client I hand-wrote hung interactively after a parse error / SIGPIPE and the Bash call was backgrounded; stopping that task killed its process group. Once (dual-mode run 1) the restarted HDB had been launched inside that same task, so it died with it (`HDB process ended with exit code: 0` in its log) and `shutdown.sh` correctly listed 5 processes. This was my harness, not the scripts; the dual-mode composition was re-run cleanly afterwards.
