# Linux/GPU final regression, 2026-11-17 (fin-1117b): core 1.4.0

Hand-back of the `opus` regression agent, saved by the delegating session. Claims are the agent's.

**Verdict: PASS.** Every suite at its expected count on the first run, nothing re-run. CAGRA live in both gpu runs. Live G2, G3, REST and `.sub.status[]` probes passed. The `kx.test` native path is BLOCKED (not installed on the host; the unit layer ran on the shim only).

## Tested snapshot

Taken 14:01:53 EST to `/private/tmp/tickx-regress-1117b`; HEAD `45ff1dc`, `core/VERSION` 1.4.0, `git diff` sha256 `c4d97c1e...b7c692` (8,674 lines, identical to the macOS snapshot), 159 status entries, content hash over 2,671 files `a931e639...b28376`, recomputed on the host copy `~/tick-ref-test/fin-1117b` and matching. Afterwards only `tests/unit/README.md`, its docs copy and one report changed in the checkout; no code changed, so the tested code is the current code.

## Host setup

Tree copied by tar over ssh; `components/dual-mode/.venv` is a symlink to `~/tick-ref-test/components/dual-mode/.venv`; fresh MCP venv with `uv sync --frozen --no-dev` (the same command `mcp.sh` uses). The runner is the fin-1117 runner with paths changed plus the new `core/tests/run_sub_e2e.py` step.

## Suites (sequential, 19:03:54Z to 19:33:17Z)

| Suite | Expected | Observed | Verdict |
|---|---|---|---|
| unit | 37 suites, 2232, 2227 passed, 0 failed, 5 skipped | same (shim only) | PASS |
| unittest | 37 | 37 OK | PASS |
| core x8 | 83 each | 83/83 x8 | PASS |
| sub-e2e (new) | 53 / 49 | 53/53, 49/49 | PASS |
| qs, routing, lifecycle | 98; 55 and 62; 35 | 98, 55 and 62, 35 | PASS |
| composition x2, iw, batch | 81; 66; 57 | 81/81 x2, 66, 57 | PASS |
| qapi, qapi-scaled | 86, 86 | 86/86, 86/86 | PASS |
| dm, dm-strict, dm-scaled | 85, 85, 88 | 85, 85, 88 | PASS |
| di, di-scaled | 79, 81 | 79, 81 | PASS |
| mcp, mcp-dual | 73, 79 | 73, 79 | PASS |
| gpu, gpu-scaled | 61, 66, CAGRA live | 61, 66; CPU and GPU VWAP match | PASS |
| oracle `--with-mcp` | 163 | 163/163 | PASS |

The 5 unit skips are one each in doc-ingest coerce, doc-ingest insert-search, dual-mode catalog-ext, gpu api-ext and iw writedown. The oracle skip set (11 e2e, 1 api, 2 rest) is identical to fin-1117's.

## Live probes (hand-started stacks, ports 47000-47999)

- **`.sub.status[]` on the RTE of the gpu stack:** PASS 13/13 (second run; the first run's one failure was a bug in the probe predicate, both outputs kept). One subscription `tp`, state `live`, replay `none`, reconnects 0, handle equal to `TP_H` and to the TP port, messages advancing. The RDB's own status is empty, as expected while RDB migration is held. Reconnect and replay paths were not probed live (covered by the sub e2e).
- **G2** (`CUVS_SEARCH_PERSISTENT=1`): PASS 8/8 on the live designated HDB (envB 1b, `searchDefaults` persistent, cagra0 search first hit correct, 20 repeated searches, per-call override); the gpu e2e against the live stack passed 43/43.
- **G3** (`.hdb.cuvs.normalize`): PASS standalone and live with kx.cuvs. "Without kx.cuvs" was simulated because the module is installed.
- **REST** on the query-scaling adapter: 400 (bad date, bad parameter, missing date, unknown target), 404, 504 (workers blocked), 503 busy, 500 (injected fault), 503 unavailable (QP workers killed by pid after checking their command line). `rest-test.q` 21/21.
- **REST on the core GW's own listener** (new, because `core/utils/rest.q` is now shared): 200, 400, 404, 500 (injected), 503 (RDB killed by pid); `rest-test.q` 21/21. No 504 was produced: `core/src/gw.q` has no request timeout.

## Findings

1. No regressions.
2. Stale comment `core/tests/rest-test.q:88-90` says an HDB with no partitions returns 500; live it returns 200 `[]` on all three servers. The assertion is right; only the comment is wrong.
3. The core GW's own REST listener now answers in the shared error shape (behaviour change from fin-1117's `'notadate`; expected from the shared `rest.q`, not a defect).
4. The e2e harness still cannot be pinned to an assigned port range.

## Blocked or unverified

kx.test native path (not installed). 504 on the core GW's listener (no timeout path). G3 "without kx.cuvs" simulated. The post-snapshot README edits (documentation).

## Disk and cleanup

fin-1117 deleted (its dual-mode `.venv` symlink removed alone first; the target is intact). That freed only about 240 MB: the MCP venv's large files are hardlinks into `~/.cache/uv` (6.2 GB), which the agent did not touch because it did not create it. `/` is at 68% (about 130 GB used of 193 GB). `~/tick-ref-test/fin-1117b` (5.1 GB by `du`, mostly hardlinks) and the local snapshot `/private/tmp/tickx-regress-1117b` (122 MB) are left in place. All hand-started stacks were stopped; only QP_0, QP_1 and one RDB were killed, by pid after checking the command line; GPU memory is 0 MiB.
