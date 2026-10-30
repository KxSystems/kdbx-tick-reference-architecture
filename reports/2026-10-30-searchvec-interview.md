# 2026-10-30 — SEARCH_PARAM_MODE (searchVec/searchTokens) + tickx-interview skill

Status: DONE. Nothing committed; no q/MCP processes left running. Not touched: IMPLEMENTATION.md,
ARCHITECTURE.md, OPERATIONS.md, components/gpu, core/scripts, other reports, ~/.claude.

## A. SEARCH_PARAM_MODE — what changed

| File | Change |
| --- | --- |
| components/dual-mode/component.env:22-30 | new `SEARCH_PARAM_MODE="${SEARCH_PARAM_MODE:-permissive}"` (permissive \| strict) with the semantics in comments |
| components/dual-mode/component.q:12 | `.comp.env` declares `SEARCH_PARAM_MODE` (test_env_declared) |
| components/dual-mode/src/gw-ext.q:10-24 | `.api.searchParamMode` read once at load (`.ra.fatal` on an unknown value); `.api.searchConfig[]` returns `mode`defaultTable`defaultIndex`requiredVec`requiredTokens` |
| components/dual-mode/src/gw-ext.q:56-58 | `.api.i.searchCommon`: missing `table` → strict: `'"Missing required param: table"`, permissive: vectors role (both search functions) |
| components/dual-mode/src/gw-ext.q:78-80 | `.api.searchVec`: missing `index` → strict: `'"Missing required param: index"`, permissive: `hnsw0` |
| components/dual-mode/src/gw-ext.q:70-71, 93-94, 120 | @desc comments and install log line mention the mode |
| components/dual-mode/tests/e2e-test.q:13-16, 25-26, 34, 55-60 | header; `STRICT` from `SEARCH_PARAM_MODE`; `.t.sv/.t.st` wrappers add `table`vectors/`index`hnsw0 under strict (caller keys win) and replace the suite's own search calls |
| components/dual-mode/tests/e2e-test.q:152-173 | Phase 4: `.api.searchConfig` x2 + 5 mode-dependent checks — strict: exact reference messages for missing table / index / both / searchTokens table, explicit call still succeeds; permissive: bare, no-index and no-table calls return the same hits as the explicit `vectors`/`hnsw0` call, searchTokens without table returns a table, searchConfig advertises the defaults |
| components/dual-mode/tests/run_e2e.py:9-13, 30-32, 37-38 | `--strict` → `--env SEARCH_PARAM_MODE=strict` |
| tests/oracle/api-test.q:52 | `run` accepts a predicate (type 100-112h) as `expected` |
| tests/oracle/api-test.q:298-321, 357-359 | the three skips are now real checks keyed on `.api.searchParamMode` read from the GW: strict expects the reference's exact message; permissive asserts the resolution (success envelope with a `dims?1f` probe, EMBED_DIMS or 384; result table for BM25). Oracle runnable in both modes by setting `SEARCH_PARAM_MODE` in the stack env |
| tests/oracle/README.md:108-116 | skip classification replaced by the mode-aware description; "71 of the 72 checks run" |
| components/dual-mode/README.md:76-90, 147 | Mechanics/Search paragraph rewritten around `SEARCH_PARAM_MODE` and `.api.searchConfig[]`; Testing lists `--strict` |
| MCP (no code change) | kdbx_search_content.py, kdbx_search.py, kdbx_hybrid_search.py pass `table` (from `.catalog.roles`) and `index` (default `"hnsw0"`) explicitly; kdbx_search_tokens.py passes `table`; the "Missing required param" string is already in the validation-error classifier. Strict-safe as is |

## Harness counts (macOS, real MiniLM model)

| Command | Result |
| --- | --- |
| `python3 components/dual-mode/tests/run_e2e.py` | 73/73 (66 + 7 new) |
| `python3 components/dual-mode/tests/run_e2e.py --strict` | 73/73 (66 + 7 new, strict branch) |
| `python3 components/dual-mode/tests/run_e2e.py --scaled` | 76/76 (69 + 7 new) |
| `python3 components/mcp/tests/run_e2e.py --with-dual-mode` | 51/51 |
| `python3 -m unittest discover -s tests` | 8/8 OK |
| `./scripts/gen-docs-symlinks.sh && /tmp/mkdocs-venv/bin/mkdocs build --strict` | built (76 symlinks; only the pre-existing INFO lines) |
| block-wise `parse` of gw-ext.q, e2e-test.q, api-test.q | every edited block parses |

## B. tickx-interview skill

| File | Content |
| --- | --- |
| .claude/skills/tickx-interview/SKILL.md (94 lines) | frontmatter `name`/`description` (triggers: "implement dual mode for unstructured data", "add vector search", "attach a component", ...); the grilling procedure (design tree, rounds, frontier, numbered questions each with a recommended default, "yes" accepts it, facts looked up by the agent, decisions put to the user, done when the frontier is empty, no construction until confirmed); scopes table → `reference/`; fallback procedure for scopes without a tree; the build-brief template (`-c` list, env fragment, catalog additions, schema/data contract, proves-it commands, decisions, open items) |
| .claude/skills/tickx-interview/reference/dual-mode-search.md (163 lines) | facts to look up first; what the architecture fixes (not asked); the question tree below; a brief template for the scope |
| components/README.md:22-25 | pointer: the interview precedes composing a deployment |
| CLAUDE.md:43-46 | "Working rules" bullet: construction is preceded by the interview |

Question tree (defaults in parentheses, setting driven):
- Round 1 — Q1 corpora/tables (one, permissive; several → `SEARCH_PARAM_MODE=strict`, `.catalog.roles` lines, open item: one index set per role today); Q2 ingest path (offline enrich; live → `-c doc-ingest`, `INGEST_*`); Q3 embedding agreement (MiniLM 384 CS no prefixes; `EMBED_*`, offline flags, producer/consumer/MCP must match); Q4 corpus size and index RAM (<1M; ~2 GB per million 384-d vectors per vector HDB; `EMBED_HNSW_*`); Q7 GPU (not used; `-c gpu`, `CUVS_*`, `CAGRA_INDEX_HOME`, Linux only); Q9 platform.
- Round 2 — Q5 indexes/search kinds (dense + BM25, hybrid client-side; `INGEST_TOKENIZE`); Q6 concurrency and writer/reader split (dev: none; prod: `-c query-scaling -m 2`, `VECTOR_HDB_COUNT=2`, `INDEX_PER_HDB=0`, QR/REST settings); Q8 MCP exposure (`-c mcp`, `MCP_*`, `EMBED_DEVICE`; tools name table/index so mode-agnostic); Q10 HNSW tuning if large.
- Round 3 — Q11 acceptance (harness ladder per `-c` list: dual-mode run_e2e [--strict|--scaled], mcp --with-dual-mode, doc-ingest, gpu on the GPU host, oracle, unittest; operator checks `.api.listIndexes`, `.api.searchConfig`, `monitor.sh status`); Q12 read back every silently accepted default.

## Open items

- `tests/oracle/run_oracle.py` was not re-run (about ten minutes, heavy; not in the prove list). The edited api-test.q blocks parse and mirror the e2e checks that passed in both modes; the oracle's permissive check needs a populated vectors table, which the oracle stack provides.
- Linux rerun of the dual-mode harnesses (default/strict/scaled) not done here (the Linux host is in use by the gpu agent).
- The reference tree records that multiple vector tables need an hdb-ext.q extension (one index set per `.dm.vectors`); strict mode is the client-side guard until then.
- `grill-me` upstream is a two-file skill (`grill-me` → `grilling`); the procedure was taken from `grilling/SKILL.md`. The interview is a project skill, so it is only available inside this repo.
- The MCP server does not yet surface `.api.searchConfig[]` to the model (it does not need it — every tool names table and index); a `kdbx_search_config` tool would be a small follow-up if a client wants to discover the mode.
