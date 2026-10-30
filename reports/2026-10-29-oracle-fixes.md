# Oracle findings 1-4 + "Real gap" + searchVec doc — fixes and proof

Repo `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture`, branch `core-functionality-improvements`, 2026-10-29, macOS. No git commands run. Not touched: IMPLEMENTATION.md, reports/, ~/.claude memory, the reference repo. No q/MCP/probe processes left running (`pgrep -f -procName` empty at the end).

## Task 1 — intraday-writedown + query-scaling composition (finding 1)

Root cause confirmed: `qp.q` was already generic (`.qp.peerTiers:.catalog.tiers where (`$string[.catalog.tiers],\:"Port") in key CLI_ARGS`, line 41; `.qp.execAll` fans out over `.qp.peerTiers`, per-tier error slots kept; `.qp.i.dispatch` serves any peer tier as a single target). The intraday hooks simply never handed the QP workers `-idbPort`. No change to qp.q, QR (`.qr.canServe` needs no capability for a plain tier) or the GW was needed.

- `components/intraday-writedown/scripts/hooks.sh:34` — new `QP_[0-9]*) echo "-idbPort $IDB_PORT" ;;` case in `comp_intraday_writedown_core_args` (launch_q applies every component's core_args to every launched name, so QP_i picks it up); header comment lines 9-10 explain the third peer. No `-idbHost` pattern exists in the component (the GW gets none either), so none added; `.cli.host` falls back to localhost generically.
- `ARCHITECTURE.md:504` — only the §7 matrix row changed: "future; not implemented anywhere today" -> works, proven by the oracle composition; "chained replicas that shed" explicitly kept as future.
- `components/query-scaling/README.md:113-117` — the "Composed with / intraday-writedown (future)" bullet was the same now-false statement; reworded to match.
- `tests/oracle/README.md` "Composition note" rewritten accordingly.

Proof: `components/intraday-writedown/tests/run_e2e.py` **56/56** (was 56/56), `components/query-scaling/tests/run_e2e.py` **69/69** (was 69/69), oracle below: api-test.q **68/68** (was 64/68), the e2e `all` check and "retained api-test.q passes" now PASS.

## Task 2 — D7, malformed date on REST HDB routes (finding 2)

kx.rest (locked module, probed empirically) casts `d=notadate` to `0Nd`, maps any handler signal to HTTP 500 `{"code":"500","text":"internal_error","details":...}` and has no 4xx path from a handler (only its own "missing" 400). So the guard has two halves in one shared file:

- NEW `core/utils/rest.q` (46 lines): `.restgw.requireDate[d]` signals `"BAD_REQUEST: d must be a valid partition date (YYYY.MM.DD)"` when the date is null/not a date; `.restgw.installBadRequest[]` wraps kx.rest's `.z.ph` (idempotent, same pattern as `.metrics.install`) and rewrites a 500 whose `details` carry the `BAD_REQUEST:` tag into `400 Bad Request {"code":"400","text":"bad_request","details":"BAD_REQUEST: ..."}`. Tag style follows `.restgw.tag` (BUSY/TIMEOUT/UNAVAIL/CANCEL/QUERY).
- `core/src/gw.q:161,168` — loads rest.q before the analytics, calls `.restgw.installBadRequest[]` after `.rest.register` and before `.metrics.install[]` (core GW REST path).
- `components/query-scaling/src/rest-gw.q:73,80` (+ header line 11) — same two calls in the REST adapter.
- `samples/analytics/energy-analytics.q:39`, `weather-analytics.q:40`, `content-analytics.q:21` — every HDB route that takes `d` uses `(=;`date;.restgw.requireDate d)`.
- `core/tests/rest-test.q:121-129` — two new checks: `/energy/hdb?d=notadate` is 400 with `text=bad_request` and a `BAD_REQUEST:` details tag; `/weather/hdb?d=2025-13-99` is 400 too. (Internal rest-test count 14 -> 16; it is one check in the harness, so core stays 55.)

Proof: core `python3 core/tests/run_e2e.py` **55/55** (was 55/55; e2e.out shows both new rest-test cases PASS, Total 16 Pass 16). Oracle e2e "REST malformed date parameter is not a 200" (D7) **PASS** (was FAIL); comparison table lists D7 as PASS. Smoke-probed standalone through kx.rest as well: missing `d` still 400 "missing", valid `d` 200, malformed 400 bad_request, on energy/weather/content.

## Task 3 — shutdown.sh scope (finding 3)

- `core/scripts/shutdown.sh:34-53` — a name `ra_port_of` cannot resolve in the current topology is printed as `skipped: not in this topology (components: ...)` and never killed; a resolved name is still killed only when its `-p PORT`/`-p rp,PORT` matches (unchanged); a summary line counts the skipped processes. Header comment lines 10-15 document the scope. launch.sh untouched.

Proof: `python3 core/tests/run_e2e.py` **55/55** (Phase 3: stopped every stack port, left the unrelated q named TP alone, pause flag, monitor). Manual two-stack check (scratchpad `twostack/`): stack A = `startup.sh -c query-scaling -m 1` on its own env, stack B = core-only on other ports; `shutdown.sh -e B/env` printed `QR/RDB_0/HDB_0/QP_0/REST_GW_0 ... skipped: not in this topology` and killed only B's six; afterwards A's QR, QP_0, RDB_0, HDB_0, REST_GW_0, GW, TP were alive and the QR answered `WORKERS` = QP_0 alive; `shutdown.sh -e A/env` then killed all eleven of A; `pgrep -f -procName` empty.

Side effect to be aware of: if `.topology` is missing (wrong `-e`/PROCESS_LOG_DIR), a stack's component processes are now left running with a notice instead of being swept up with everybody else's.

## Task 4 — content REST routes ("Real gap")

- NEW `samples/analytics/content-analytics.q` (54 lines): `/content/hdb` (`d` required + `requireDate`, `t1`/`t2`, optional `s`) and `/content/meta` (`0!meta` of the role table), over `.catalog.roles`content` in the energy-analytics.q style. With no `content` role it registers nothing and logs one info line (seen in the core and query-scaling GW/REST logs: "content-analytics.q: no `content role in .catalog.roles (dual-mode not attached) - no /content/* routes registered"). Loaded by the existing `ANALYTIC_DIR` directory mechanism (`.main.loadDir`), no registration change needed.
- `samples/README.md:16` — mentions `/content/{hdb,meta}` when dual-mode is attached.
- `tests/oracle/rest-test.q:79-86,108-110` — the three content cases with a subject now run (content meta 200 JSON, meta has `time` column of type n, content hdb reachable); `tests/oracle/e2e_oracle.py:485-489` — `/content/hdb?d=D1` returns the DUKES chunk count of that partition, `/content/meta` has a `content` column. The two `/content/rdb` cases stay SKIP, reclassified `deliberate`: that route exists in neither design (they were two of the reference's D4 stale-route failures) and content is hdb-only by catalog placement. `tests/oracle/README.md` edit list updated; no `gap` skips remain.

Proof: oracle rest-test.q **10/10 + 2 skipped** (was 7/7 + 5 skipped), e2e content checks PASS; core **55/55** without dual-mode.

## Task 5 — searchVec default documented

- `components/dual-mode/README.md:80-84` (Mechanics / Search) — two sentences: unlike the reference (which rejected the omission) `.api.searchVec`/`.api.searchTokens` default `table` to the vectors role and `.api.searchVec` defaults `index` to `hnsw0`; explicit parameters override.

## Oracle comparison after the fixes (`python3 tests/oracle/run_oracle.py --with-mcp`, task composition dual-mode,query-scaling,intraday-writedown,query-api,batch-ingest,doc-ingest,mcp -m 2; exit 0; harness 158/158)

| Suite | Baseline | Before fixes | After fixes | Skips |
| --- | --- | --- | --- | --- |
| api-test.q | 72/72 | 64/68 (4 FAIL: `Unknown tier(s)... idb`) | **68/68, 0 fail** | 4 (3 searchVec/searchTokens defaults — deliberate, now documented; 1 gpu not attached) |
| ingest-test.q | 19/19 | 19/19 | **19/19** | 0 |
| qsql-security-test.q | ALL PASS | ALL PASS | **ALL PASS** | 0 |
| e2e (tests/run_e2e.py) | 140/147 | 130/133 (3 FAIL: all/idb x2, D7) | **135/135, 0 fail** | 11 (all `deliberate`: annotations x5, trade sym columns x3, cagra0 capability name, TOON raw text x2); no `gap` left |
| rest-test.q (inside e2e) | 9/13 | 7/7 (+5 skipped) | **10/10 (+2 skipped)** | 2 (`/content/rdb` — no such route in either design) |

Baseline failures D1 (x2), D2, D3, D4, D6, **D7** all PASS on Tick-X. MCP phase: all checks pass (10 tools, canned suite 33 cases 0 failures, content/hybrid search, kdbx://schemas).

## Other final checks

- `python3 -m unittest discover -s tests` **8/8 OK**.
- `./scripts/gen-docs-symlinks.sh && /tmp/mkdocs-venv/bin/mkdocs build --strict` — built clean (67 symlinks; only the pre-existing INFO notes about CLAUDE.md directory links).
- bash 3.2 compatible (no new constructs; `bash -n` on the edited scripts).

## Left open / notes

- The 400 for a malformed date is produced by rewriting kx.rest's 500 at the `.z.ph` layer because the locked module exposes no 4xx response helper; if a future kx.rest version adds one, `.restgw.installBadRequest` can go and `.restgw.requireDate` can call it directly.
- Only the stale-topology case changes behaviour in shutdown.sh (component processes left running with a notice, see Task 3).
- Linux reruns of the three suites and the oracle were not done here (macOS only, per the run instructions).
- `tests/oracle/README.md` previously said "8 of the 13 checks run" when 7 ran; the rest-test file has 12 cases, the reference recorded 13 — noted in the README line rather than reconciled.
