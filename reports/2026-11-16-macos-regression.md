# 2026-11-16 macOS full regression (opus verifier, uncommitted work on 45ff1dc)

Private copy /private/tmp/tkxF1 (deleted afterwards). Checkout untouched.

## Results
| Item | Expected | Actual |
|---|---|---|
| unit | 1821 / 34 suites / 0 failed / 9 skipped | 1821 / 34 / 1 failed (F1, environment) / 9 |
| unittest | 37 | 37 OK |
| MCP venv tests | gating 19, errors 59, settings 9 | settings 1 FAIL (F1) |
| core (x3, plus symlinked path) | 83 | 83/83 |
| query-scaling / routing / lifecycle / composition | 98 / 55+62 / 35 / 81 | all pass |
| intraday / batch | 66 / 57 | pass |
| query-api plain / scaled | 86 / 86 | pass |
| dual-mode plain / strict / scaled | 85 / 85 / 88 | pass |
| doc-ingest plain / scaled | 79 / 81 | pass |
| mcp plain / with-dual-mode | 73 / 79 | pass (first run slow, F2) |
| gpu (RA_SKIP_MODULE_CHECK=1) | 50 | 50/50 |
| oracle --with-mcp | 163/163 | 163/163 |
| mkdocs --strict | clean | skipped, mkdocs not installed |

End-to-end cross-checks all as specified: REST 400 for bad t1 / unknown target, 503 with HDB down, GW timer 5000 while a tier is down and 60000 after reconnect, restart.sh HDB served again in 3.4 s, MCP validation/runtime error types, 8 gated tools against the gateway, kdbx_raw_hybrid_search only with `.ai`, leader killed mid-save: next leader saved the 49 held rows, followers released on confirmation, HDB counts = before + closing, symlinked-path restart/shutdown clean.

## Findings
- F1 (test infra): editable install in the MCP venv points at the checkout src, so servers started from a private copy run the checkout's Python. test_settings fails from copies. Fix: PYTHONPATH=$SERVER_DIR/src.
- F2: mcp --with-dual-mode run 1 took 667 s with two ~300 s stalls, not reproducible (rerun 42 s). `.t.waitFor` counts iterations, curls have no --max-time.
- F3: tp-ext.q:154 logs ERROR at every scaled startup before the first RDB is leader.
- Stale text: `both` target in api.q comments; server.py AI-libs warning names; rdb.q:6 60s timer; CONTRIBUTING double-count limit; tests/unit/README counts; ARCHITECTURE status table.
- test_settings.py leaked a temp dir per run.
- Cosmetic: restart.sh "Started RDB [port]" prints the port, not a pid.
