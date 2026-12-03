# STUB agent hand-back: race-safe "create an empty table where missing"

Branch `architecture-decomposition-by-component`, HEAD 8621ca8, nothing committed. Port range 42500-42999 was assigned, but the e2e harness allocates its own free loopback ports and takes no base port, so the range was not used.

## Outcome

Every stub is now built aside and renamed into place only where nothing exists; no writer I own calls `.Q.chk` any more. The unit layer, the Python tests and the four e2e harnesses that cover my files pass on macOS. The Linux host was unreachable (ssh timed out), so Linux is BLOCKED.

- **Stress:** 12,000 owner date-writes against a concurrent stub creator lost no rows, duplicated none and raised no error on either side (120 trials of 100 dates; the last 60 on the final code).
- **Sensitivity:** the same harness with the old `.Q.chk` filler lost owner rows in 2 of 12 trials (3 date-writes).

## Files changed

| File | Why |
|---|---|
| `core/utils/part.q` (new) | The one home for stub creation: `.part.stub`, `.part.scan`, `.part.fillFrom`, `.part.fill`, `.part.sweep`. |
| `core/src/rdb.q` (stub paths only) | `.rdb.fillPartitions` now runs on `.part.*`; `.rdb.i.hdpf` makes an empty table's partition as a stub (new `.rdb.i.eodStub`) instead of `.Q.dpft` in place. |
| `components/batch-ingest/utils/hdbwrite.q` | `.Q.chk` replaced by new `.hdbw.fill`; `savePart` logs a fill failure instead of signalling it. |
| `components/doc-ingest/src/ingest.q` | Comment only, at the two `savePart` calls; the behaviour change arrives through `hdbwrite.q`. |
| `tests/unit/part-test.q` (new) | 70 assertions on the helper. |
| `tests/unit/part-race-test.q` (new) | 61 assertions; two real processes, both orders. |
| `tests/unit/fixtures/part-race-worker.q` (new) | One side of the race; `-fill chk` reproduces the old defect by hand. |
| `tests/unit/rdb-partition-fill-test.q` | 24 to 37 assertions. |
| `components/batch-ingest/tests/unit/hdbwrite-test.q` | 23 to 30 assertions. |

## Design

- **Build location:** `<root>/.stub$/<host>-<pid>-<seq>-<clock>`, renamed onto `<root>/<partition>/<table>` with q's `\r` (a bare rename(2)).
- **Refusal:** the kernel refuses the rename when the target directory holds anything, so an existing table directory and its `.d` are never touched. The loser removes its own build and returns `` `exists ``, logged at debug only.
- **Pre-check:** `.part.stub` also returns `` `exists `` up front when the target exists in any form, including an empty directory.
- **Schema source:** `.part.fillFrom` reads the latest partition's copy that reads. A half-written copy is passed over; a table with no readable copy is skipped with a warning. One failing stub does not stop the rest.
- **Abandoned builds:** `.part.fill` removes builds older than `.part.staleMin` (60 minutes).
- **`savePart`:** the fill runs after the rows are committed, so its failure is logged, never signalled. This closes the "raises after the rows were written" defect, which made doc-ingest report a committed batch as failed.

### Why the build directory is named `.stub$`

- A hidden directory inside a partition is listed by `key`, so an HDB reloading at that moment would take it as a table (`.Q.pt` showed it).
- A plain hidden directory inside a `par.txt` segment makes `\l` of the root fail with `'part`.
- q's loaders skip entries named `*$` at the root and in segments. With that name the segmented root mounts with builds present, and each stub is built inside its own segment so the rename stays on one filesystem.

### The one window rename(2) leaves open

If the owner's bare `mkdir` lands between the pre-check and the rename, the stub replaces the empty directory. The owner then writes its columns by path over the stub's empty files and finishes with its own `.d`. Its rows are intact for `upsert`, `set` and `.Q.dpft`; this is tested deterministically and in the two-process runs.

## Deviations from the brief

- **Segmented roots are filled, not delegated.** `.rdb.fillPartitions` used to hand a `par.txt` root to `.Q.chk`. It now fills segment by segment, because the delegation was itself an in-place write.
- **`.rdb.i.hdpf` changed, not only `fillPartitions`/`eodTables`.** `.rdb.i.eodTables` returns the same list as before. The in-place write was the `.Q.dpft` of an empty table in `hdpf`, which truncated a partition another writer created after `eodTables` looked. Empty tables now go through `.rdb.i.eodStub`, laid out as `.Q.dpft` would (parted field first, `p#`).
- **`.rdb.fillPartitions` loads `part.q` itself when `.part.stub` is missing.** `components/intraday-writedown/tests/unit/eod-fill-test.q` (not mine) extracts the function alone; this keeps it green without editing that file.
- **Partitions are any directory named `[0-9]*`** (`.Q.chk`'s rule), no longer dates only. "Latest" is ordered by value: date, then long, then month.
- **Paths with whitespace or a single quote are refused with an error**, because `\r` splits on blanks.
- **`ingest.q` got a comment only.**
- No ownership checks or markers were added, as instructed.

## Tests run (macOS)

| Run | Result |
|---|---|
| `q tests/unit/run-unit.q -q` in the checkout | 2397 assertions in 40 suites: 2392 passed, 0 failed, 5 skipped |
| `python3 -m unittest discover -s tests` in the checkout | 61 tests OK, 1 skipped |
| `core/tests/run_e2e.py` | 83/83 |
| `components/batch-ingest/tests/run_e2e.py` | 57/57 |
| `components/intraday-writedown/tests/run_e2e.py` | 66/66 |
| `components/doc-ingest/tests/run_e2e.py` | 79/79 |

- Both checkout runs include other agents' in-flight files (`sym-init-test.q`, `test_sym_init.py`, `launch.sh`).
- The e2e harnesses ran from a private copy at `/private/tmp/tickx-stub-agent`, built from `git archive HEAD` plus my nine files, so other agents' edits are not in it. The copy is still there and can be deleted.
- Core and batch-ingest e2e were rerun after the last `rdb.q` change. Intraday-writedown and doc-ingest ran before it; neither goes through `.rdb.i.hdpf`.
- Mutation check in a throwaway copy: with the stub written in place and `hdpf` restored to `.Q.dpft` for every table, `part-test` fails 5, `rdb-partition-fill-test` fails 3 and `hdbwrite-test` fails 1.
- Stress scripts and logs are in `/private/tmp/claude-501/-Users-nsansone-Git-reference-architectures-dual-mode-reference-architecture/031d083b-1a6f-401b-b601-f7c28412bf29/scratchpad/stub-agent` (`race.sh`, `stress.sh`, `chk.q`, `stress.log`, `stress_prelim.log`).

## Unverified

- **Linux: BLOCKED.** Not run there: rename onto an empty or non-empty directory on ext4/xfs, the `*$` skip in q's loaders, GNU `find -mmin`.
- **NFS** and a segment on a different filesystem from its own `.stub$` are untested.
- **Race coverage is thin on the stub-first side.** Across the 12,000 stress date-writes the stub landed first only 303 times. The unit race suite forces that order with a 20 ms lag and asserts it happened at least once per trial.
- **The earlier duplicated-rows result was not reproduced with the old code** (two writers both running `savePart` with `.Q.chk`); my harness has one owner and one filler. The new path never writes in place.
- The full regression and the oracle were not run; that is the regression agent's.

## Follow-ups for other owners

1. **`components/batch-ingest/src/batch.q:534-535`** still calls `.Q.chk[HDB_DIR]`. Replace with `.hdbw.fill HDB_DIR;` and reword the log line. Lines 457-470 `rm -rf` an "empty stub" before loading; that is an in-place replace for the ownership phase.
2. **`components/dual-mode/src/enrich-load.q:67,99`** still calls `.Q.chk HDB_DIR`. Replace with `.hdbw.fill HDB_DIR`.
3. **`components/intraday-writedown/src/rdb-writedown.q:222,326`** (and the new `wdb.q`): the error text says "until .Q.chk runs"; it should say "until the next fill". The `.rdb.fillPartitions` calls there already get the safe path.
4. **`core/utils/main.q`** could load `utils/part.q` beside `sub.q`; the two guarded loads in `rdb.q` and `hdbwrite.q` then become no-ops.
5. **Docs (delegating session):**
   - `OPERATIONS.md:315-320,363`, `core/README.md:252`, `components/batch-ingest/README.md:74,105` and `components/intraday-writedown/README.md:120` say the loaders run `.Q.chk` and tell operators to run it by hand.
   - Suggested operator text: "Stubs are built in `<HDB_DIR>/.stub$/` and renamed in only where no table directory exists; an existing table is never modified. To fill by hand: `q core/utils/part.q -q <<< '.part.fill[`:'$HDB_DIR';::]; exit 0'`, then `reload-hdb.sh`. `.Q.chk` writes in place and must not be run while any writer is active."
   - `<HDB_DIR>/.stub$` is a new permanent directory in the root; backup and rotate scripts should ignore it.
   - `tests/unit/README.md` needs rows for `part-test.q` and `part-race-test.q` and the new counts (row 256).
   - Core 1.5.0 notes: `.part.*` is additive.
6. **`part-race-test.q` takes about 28 s of wall clock** (8 trials of 40 dates at 40 ms), which the "under ten seconds" line in `tests/unit/README.md` no longer covers.
7. **Ownership phase:** the owner's own first write is still in place (`upsert`, `.Q.dpft`), so a reader can see it half-written. `.part.fill` tolerates that as a writer, but HDB readers do not.