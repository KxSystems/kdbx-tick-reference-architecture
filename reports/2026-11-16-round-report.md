# 2026-11-16 round: commit 45ff1dc pushed, then N1, G2/G3, N2, N3, mcp.sh and test hardening

Base: 45ff1dc (pushed to origin/architecture-decomposition-by-component). Everything below is uncommitted.

## Fixed and verified
| Item | Change | Evidence |
|---|---|---|
| N1 | `.u.bootDate` in core/src/tick.q; core e2e Phase 7c reworked, 7d added; tests/unit/tp-bootdate-test.q (30 assertions) | pre-fix 71/75 with the three N1 assertions failing; post-fix 75/75 x5 macOS, 8/8 Linux |
| G2 | `.hdb.cuvs.i.envB` parses the number | live: `(,\`persistent)!,1b`, cagra0 search succeeds |
| G3 | normalize falls back to q when the module function is absent | live: `(0.6 0.8e;0 1e)` in an HDB and standalone |
| N3 | gpu e2e benchmark through `cuvs_run` | gpu 61 / 66 with no LD_LIBRARY_PATH |
| N2 | oracle expects exactly 8 MCP tools, parsing only the Tools section | oracle 158/158 |
| mcp.sh | no or unknown action prints usage, exit 1; test_launcher test | unittest 36 OK |
| pattern kills | query-scaling e2e uses pid-based kills (`.t.pidAt`, `.t.killPids`) | qs 79/79; no other pattern kills in tests |
| path length | catalog and main unit suites independent of checkout path (q truncates signal text at 254 chars) | 0 failures at 197-char root |
| AGENT.md | model roles (fable 5.2 / opus 5.5 / sonnet 5.5 by alias) and standing rules | new file |

Final counts: unit 1448 assertions / 31 suites / 12 skipped / 0 failed; unittest 36 OK; core 75; query-scaling 79;
Linux all harnesses at or above baseline; oracle 158/158.

## Analyses delivered (no code)
- Query-api error contract: `.api.*` validation signals a string (README correct); `.kxgw.query`/`queryThen` and tier or worker
  runtime errors return `error`msg dicts. Docs gw.q:13-15, core/README.md:267-269, CONTRIBUTING.md:149 overstate. MCP
  tools report dict errors as `status: success`. `.api.qsql`/`.api.meta` skip `.catalog.allowed`.
- Duplicate MCP tool name: `kdbx_hybrid_search.py` (gateway, dense+BM25 RRF) wins; `kdbx_sim_search.py` copy
  (raw-table, `.ai`) is dropped. Recommend renaming the latter to `kdbx_similarity_hybrid_search`.
- Leader election: Raft not warranted; recommend priority election plus fenced `.u.end` (eligibility, readiness,
  `.u.endAs`). Open gaps F4-F7 (no leader after TP restart, unready follower promoted, chained RDB promoted,
  writedown double save) are unreproduced and should be reproduced first.

## Decisions pending
1. Query-api contract: docs only (recommended), code, or both; MCP tier-error-as-success fix either way.
2. Rename of the second `kdbx_hybrid_search`.
3. Build the priority election; returning core RDB reclaims leadership or sticky.
4. Commit and push of this round.

## Held (not started)
Subscriber helper, 13 remaining unit findings (Q1-Q4, R1-R3, B1, D1-D3, M1, G1) plus coverage gaps, ai_utilities.q replacement.
