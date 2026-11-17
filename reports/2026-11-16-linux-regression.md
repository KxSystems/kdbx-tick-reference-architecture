# 2026-11-16 Linux/GPU regression (opus verifier): PARTIAL, host went unreachable

Host nsansone@10.216.208.153, tree at ~/tick-ref-test/fin-1116 (pre-F1-F3 fixes: unit 1821 assertions).
The VPN dropped about 18:20 EST; SSH stayed unreachable for 65+ minutes (still unreachable when I probed afterwards).

## Passed (16 runs reported back, none failed)
| Step | Result |
|---|---|
| unit | 1821 / 34 suites / 0 failed / 9 skipped (same 9 as macOS) |
| unittest | 37 OK |
| core run_e2e x8 | 83/83 every run |
| query-scaling | 98/98 |
| routing | 55/55 and 62/62 |
| lifecycle | 35/35 |
| composition #1 | 81/81 (376 s) |

## BLOCKED (runner was started with setsid nohup; results should be in ~/tick-ref-test/fin-1116/_run/summary.txt)
composition #2, intraday-writedown, batch-ingest, query-api plain/scaled, dual-mode plain/strict/scaled, doc-ingest, mcp plain/with-dual-mode, gpu (+VWAP match), oracle --with-mcp, live G2/G3/dict-error/REST probes (live.sh not started), kx.test native path recheck.

## Cleanup still owed on the host (all ours, all inside ~/tick-ref-test/fin-1116)
1. check _run/runner.pid; kill only pids from that list that belong to the runner
2. rm ~/tick-ref-test/fin-1116/components/dual-mode/.venv (symlink only)
3. rm -rf ~/tick-ref-test/fin-1116
4. record `/` disk usage (start 138,479,403,008 B used; +135 MB after first steps, no repeat of the earlier 40 GB rise)

## Notes
The tree on the host predates the F1-F3 / waitFor changes; the Linux run should be repeated (or at least the changed suites) once the VPN is back.
