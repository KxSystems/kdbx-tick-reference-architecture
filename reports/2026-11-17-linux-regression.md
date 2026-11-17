# Linux/GPU regression, 2026-11-17 (fin-1117): round 3 plus the clock fix

Hand-back of the `opus` regression agent, saved by the delegating session. Claims are the agent's; the table is its own summary.

**Verdict: the round 3 Linux/GPU item is closed.** Every suite came in at its expected count, 0 failures, no reruns. CAGRA ran live in both gpu runs. G2, G3 and REST probes passed; kx.test is blocked (not installed on the host).

## Tested snapshot

Taken 2026-11-17 13:06:38 EST at `/private/tmp/tickx-regress-1117` (`COPYFILE_DISABLE=1 tar`, no `app/ .git .venv site`). Branch `architecture-decomposition-by-component`, HEAD `45ff1dcb7557fee54943ba556559e309a1c24081`, `git diff` sha256 `c3670479...326ae0` (7,571 lines, 131 status entries including untracked files), content hash over 2,590 files `f0b526f5...f9afa7b` (excluding `reports/`), recomputed on the host copy and matching. `core/VERSION` 1.3.0. This is the state BEFORE the day's subscriber-helper, unit-finding and coverage edits.

## Cleanup of fin-1116

Before: `/` 193G, 130G used, 67%. The host had rebooted about 8 minutes before the agent connected; pid 50069 was gone and nothing ran under fin-1116. The `components/dual-mode/.venv` entry was a symlink (checked with `test -L`) and was removed alone; then `rm -rf ~/tick-ref-test/fin-1116` (contents were the tree copy, `_run/`, temp, caches, `reports/` and the 5 GB MCP venv). The link's target is intact. The old `summary.txt` showed every suite passing (unit 1,821 assertions, 9 skipped, on the pre-clock-fix tree).

## Suites (sequential, 18:12:53Z to 18:40:28Z)

| Suite | Observed | Expected | Verdict |
|---|---|---|---|
| unit | 1835 assertions / 34 suites, 1826 passed, 0 failed, 9 skipped | 1835 / 34 / 0 | PASS |
| unittest | 37 OK | 37 | PASS |
| core x8 | 83/83 each | 83 | PASS |
| qs | 98/98 | 98 | PASS |
| routing | 55/55 and 62/62 | 55, 62 | PASS |
| lifecycle | 35/35 | 35 | PASS |
| composition x2 | 81/81 each | 81 | PASS |
| iw | 66/66 | 66 | PASS |
| batch | 57/57 | 57 | PASS |
| qapi, qapi-scaled | 86/86 each | 86 | PASS |
| dm, dm-strict, dm-scaled | 85, 85, 88 | 85, 85, 88 | PASS |
| di, di-scaled | 79, 81 | 79, 81 | PASS |
| mcp, mcp-dual | 73, 79 | 73, 79 | PASS |
| gpu, gpu-scaled | 61, 66 (CAGRA live; CPU and GPU VWAP match) | 61, 66 | PASS |
| oracle --with-mcp | 163/163 | 163 | PASS |

The agent built the MCP venv in the copy first, so the MCP Python unit cases ran (errors 18, gating 37, none skipped); in fin-1116 they had not. The 9 unit skips are the same set as before.

## Live probes

- **G2** (`CUVS_SEARCH_PERSISTENT=1`): PASS. The snapshot's `envB` is `1=first "J"$v` (round 3 had already fixed it, so there was no wrong behaviour to record). On the live designated HDB `envB[...;0b]` returned `1b` while the old `"1"~getenv` idiom returns `0b`; `searchDefaults` is `(,`persistent)!,1b`; a cagra0 search through the GW succeeded, 20 repeated searches succeeded, a per-call `persistent:0b` override succeeded (8/8). Values `"1"`, `" 1"`, `"1 "`, `"1\r"`, `"01"` read as on; `"0"`, `"2"`, `"11"`, `"true"`, `"yes"` read as off.
- **G3** (`.hdb.cuvs.normalize` without kx.cuvs): PASS. Standalone q that never loads the module returns `(0.6 0.8e;0 1e)` and `0N 0Ne` for a zero row. Live with kx.cuvs loaded: same result. On a non-designated HDB the function is not defined at all, so the live no-module case is not applicable there. Caveat: kx.cuvs is installed on the host, so "without" was simulated by a process that never loads it.
- **REST status codes** on a running scaled stack: PASS. 400 (bad date, bad parameter, missing date, unknown target), 404, 504 (all workers blocked, `TIMEOUT`), 503 busy (queue depth 1, ten concurrent: 5x 503, 3x 504, 2x 200), 500 (fault injected with `energy:42`, `QUERY: HDB query failed: type`), 503 unavailable (QP workers killed by pid after checking their command line). Core `rest-test.q` against the adapter exited 0. A natural 500 did not occur: an HDB date with no data returned 200 `[]`.
- **kx.test native path**: BLOCKED. `~/.kx/mod/kx` has no `test`; `use`kx.test` fails `notfound`; the unit run logged `kx.test not installed (.ut shim only)`.

## Findings

1. No regressions.
2. `core/tests/rest-test.q:89` comment says an HDB with no partitions returns 500; live on a scaled stack it returned 200 `[]`. Stale comment.
3. `system "q ... > file"` returned before the child started inside a process that had loaded `main.q`; the agent moved the nested run into a shell wrapper and did not investigate (unverified as a product issue).
4. The e2e harness allocates its own ports (free ephemeral plus a block in 20000-40000) and cannot be pinned to the assigned range without editing the harness.

## Final state

Both hand-started stacks stopped with `shutdown.sh` (exit 0); nothing listening on 47xxx; GPU memory 0 MiB. `/` after: 67%, about 92 MB more than before. `~/tick-ref-test/fin-1117` (5.1 GB, mostly the MCP venv) is left in place for the later pass; the local snapshot `/private/tmp/tickx-regress-1117` (122 MB) remains.
