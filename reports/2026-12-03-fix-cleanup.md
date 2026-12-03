HAND-BACK: cleanup S3-2..S3-6 (sonnet helper)

FILES CHANGED
1. /Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture/README.md (after line 29, in the tick-x section): added a bullet. It says tick-x is the original stacked variant and is kept as is. It also says the component design replaces the writedown-only RDB and the chained RDB with the standalone WDB, links components/intraday-writedown/README.md, describes the core RDB, the WDB and the IDB roles, and says CHAINED_RDB_PORT does not exist in the component stack. The design text comes from the writedown README, which I read; I did not re-read the spec file.
2. /Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture/core/README.md (the `scripts` row of the extension-points table, around line 390): the row listed no launcher hooks by name. It now names `env`, `pre_core` and `post_tp`. For `post_tp` it says: startup.sh only, runs right after the TP and before every other core process, for a subscriber that must be registered before any publisher (the WDB when there is no TP log), and restart and docker go through start_one. I checked this against core/scripts/startup.sh:118, core/scripts/lib/launch.sh:40 and components/_template/scripts/hooks.sh:8,27-32.
3. /Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture/components/intraday-writedown/README.md: new section "Upgrading from an earlier core", placed before "Composed with". It covers S3-4 (the migration closes every HDB date before the TP date as complete=1 unless the old writedown left a marker, so a date written only by the feed or batch while the old RDB was down at midnight cannot be rebuilt) and S3-5 (the rotate-logs guard exists only once `<HDB_DIR>/closed$` exists, i.e. after the WDB's first connect, so logs older than the keep window are deleted by date alone until then). I did not edit any of the README's other text. Its existing CHAINED_RDB_PORT-removed paragraph was already there.
4. /Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture/components/query-scaling/tests/unit/failover-test.q (names and titles only, 22 lines): CHAINED_RDB became QUERY_RDB, the role symbol `chained became `query (and "chained" became "query"), "chained RDB" became "query RDB", and "rdb-chained.q" became "rdb-query.q" in titles. I also reworded the header comment on line 8 to say the label means a null-priority query RDB, formerly the chained RDB. I changed no values, no expected results and no assertions. The role is only a label in the fixture (tp-ext.q passes it through).

DESIGN NOTES AND DEVIATIONS
- S3-2: the root README's line 29 describes tick-x, and tick-x really does have a chained RDB (tick-x/src/chainedrdb.q, tick-x/README.md). It is the frozen variant. Rewriting that description would make it false, so I kept it and added the WDB design as a clearly separated bullet. The directory tree at README.md:92 still lists chainedrdb.q, which is correct for tick-x. If you want the tick-x description itself replaced, that is an owner call.
- core/README.md already had the 1.5 rows for part.q, the saver and so on. I changed only the scripts row.

TESTS RUN
- `q tests/unit/run-unit.q -suite failover -q` (q from ~/.kx/bin): 127 assertions, 0 failed, 0 errors, 0 skipped, PASS. The run rewrote tests/unit/results/junit.xml, which is a generated file.
- I ran no other suites; the changes are docs plus names in one test file.

S3-1: OWNER CALL (samples/sample_env NOT edited)
- samples/sample_env:30 is `export CHAINED_RDB_PORT=5017` (per the r2 review; I did not open the file). Under D7 this line should be removed, and `export WDB_PORT=5017` added in its place (the writedown README says the WDB took port 5017).
- The file is shared with the frozen tick and tick-x stacks, which still use CHAINED_RDB_PORT, so removing it breaks them. The alternative is to keep the line and add WDB_PORT beside it.

UNVERIFIED
- I did not run a doc-link check. The new links are relative: ./components/intraday-writedown/README.md exists.
- I did not verify the spec's exact wording on the migration. The upgrade notes follow the S3-4 and S3-5 descriptions in the r2 review and the README's existing recovery text. I did not read part.q or rotate-logs.sh myself.

FOLLOW-UPS (not mine)
- S3-9: the batch-ingest README should say that a bare `q batch.q` without the stack environment sees only .part.isOpen rule 1 plus the closure record (spec 5.5). It is not in my file list and is not done.
- tests/unit/README.md (counts, stale writedown-test.q row) and IMPLEMENTATION.md are left to the delegating session as instructed.
- I did not touch git state. The tree stays uncommitted.