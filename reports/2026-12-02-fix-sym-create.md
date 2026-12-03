# SYM agent hand-back: atomic creation of <HDB_DIR>/sym (2026-12-02)

Repo `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture`, branch `architecture-decomposition-by-component`, HEAD 8621ca8. Nothing committed, pushed, merged or rebased.

## Outcome

`<HDB_DIR>/sym` is now created atomically by `ra_ensure_sym`, which `ra_ensure_dirs` calls, so every launch path that goes through the launcher library gets it. With the step, 16 real concurrent first writers lost nothing in 40 of 40 trials; without it, every one of 80 control trials was damaged.

One launch path is not covered: the Helm chart starts q with inline commands and never calls `ra_ensure_dirs`. I do not own those templates, so the text to add is under "Text for files I do not own".

Linux is BLOCKED (host unreachable, no local Docker daemon), so everything below is macOS only.

## Files changed

| File | Why |
|---|---|
| `core/scripts/lib/launch.sh` | New `ra_ensure_sym DIR`, called at the end of `ra_ensure_dirs` for `$HDB_DIR`; one header line added to the "Provides" list. |
| `components/deploy/docker/entrypoints/ensure-sym.sh` (new) | Thin wrapper (`ensure-sym.sh [HDB_DIR]`) for container commands that start q directly instead of through `run-proc.sh`. |
| `components/deploy/docker/entrypoints/batch-entrypoint.sh` | Calls `ensure-sym.sh /opt/ra/app/hdb` before `batch.q`; this job called q without `ra_ensure_dirs`. |
| `components/deploy/docker/entrypoints/enrich-entrypoint.sh` | Same call, placed before the embedding step so a damaged HDB is reported before GPU time is spent. |
| `components/deploy/docker/entrypoints/run-proc.sh` | Comment only; it already calls `ra_ensure_dirs`. |
| `tests/test_sym_init.py` (new) | 24 shell-level tests of the step. |
| `tests/unit/sym-init-test.q` (new) | 14 q-level assertions, including the concurrent first-writer check. |
| `tests/unit/fixtures/sym-writer.q` (new) | One first writer (helper for the suite; not a suite itself). |

`core/scripts/startup.sh`, `batch-load.sh`, `enrich.sh` and the intraday-writedown `pre_core` hook needed no change: they all call `ra_ensure_dirs`.

## Design notes

- **Sequence.** Fast path returns when `sym` is a regular non-empty file. Otherwise the 8-byte header is written to a private temp file opened with noclobber (O_EXCL), `ln` links it to `sym` (EEXIST is fine), and the temp is removed. No `mv -n`, no q `set`, no `touch`.
- **Temp and lock names end in `$`, not a leading dot.** I checked q's behaviour: `\l <hdb>` parses dot-prefixed files (a zero-byte `.x` fails the load) but skips names ending in `$`. The names are `sym.init.<host>.<pid>.<random>$` and `sym.repair.lock$`.
- **Only `HDB_DIR` gets a sym file**, not the IDB or the other directories.
- **Portability.** Uses only `ln`, `mv -f`, `mkdir`, `rmdir`, `wc -c`, `tr`, bash `printf` and `sleep 0.1`; bash 3.2 compatible; passes under `set -euo pipefail`.

## Deviations from the brief

1. **Zero-byte sym beside data is refused, not repaired.** If the HDB already holds any non-hidden subdirectory (not ending in `$`), `ra_ensure_sym` prints an error and exits 1, leaving the file as found. An empty sym there would silently decode existing symbol columns to the wrong symbols; today the same state fails loudly with `'parse`. A zero-byte sym in an HDB without data is repaired as the brief asked. Say if you want repair in all cases.
2. **Zero-byte repair uses a `mkdir` lock.** The repair is a rename over the file, re-checked under the lock, so a second repairer cannot wipe symbols a writer added after the first repair. A lock still present after 5 s is treated as left by a killed process and taken over.
3. **Missing sym beside data** is created with a WARN on stderr (same result as q's own behaviour, minus the race).
4. **Failure to create is a WARN, not fatal.** A read-only HDB directory is skipped silently; a filesystem without hard links warns and returns 0, and q then creates the file on first write as before. I did not add a non-atomic fallback.
5. **`sym` that is not a regular file** (a directory, say) gets a WARN and is left alone.
6. **No fixed-port stack was started.** The harnesses allocate their own free ports, so 42000-42499 went unused.

## Tests run (macOS, q 5.0 2026.01.22)

| What | Result |
|---|---|
| `python3 -m unittest discover -s tests` (checkout) | 61 run, 60 pass, 1 skip (the opt-in soak), 0 fail; 24 of the 61 are new |
| `q tests/unit/run-unit.q -suite sym-init -q` | 14 of 14 pass, about 5 s (4 trials of 8 writers) |
| `q tests/unit/run-unit.q -q` (checkout, other agents mid-edit) | 39 suites, 2307 assertions, 1 fail, 5 skipped |
| Same, private copy of HEAD plus my files | 38 suites, 2243 assertions, 0 fail, 8 skipped |
| `SYM_INIT_SOAK=1 python3 -m unittest tests.test_sym_init.QRace` (25 trials of 16 writers) | pass |
| Core e2e, private copy | 83 of 83 |
| batch-ingest e2e, private copy | 57 of 57 |
| intraday-writedown e2e, private copy | 66 of 66 |

- **The one unit failure is not mine.** `components/batch-ingest/tests/unit/hdbwrite-test.q` "a second date partition" expects the root listing without `.stub`; the STUB agent's in-flight `hdbwrite.q` / `core/utils/part.q` now leaves `<hdb>/.stub`. I did not touch it.
- **The private copy** was `git archive HEAD` plus my eight files, so the e2e results isolate my change from the other agents' edits.
- **Concurrent first writers (scratch driver, real `.hdbw.append` + `.hdbw.finalise`).** With the step: 0 bad trials in 40 of 16 writers and 30 of 8 writers, and 0 in 40 of 8 writers using `savePart`. Control with no step: 80 of 80 trials bad (10 and 40 of 16 writers, 30 of 8 writers), with 14 to 15 of 16 writers failing on `sym. OS reports: No such file`.
- **Mutation check.** Replacing `ln` with `mv -f` fails the concurrent-creation test; dropping the re-check under the lock fails the concurrent-repair test.
- **The unit suite now spawns child q processes** (no ports) and adds about 5 s to the unit layer. `SYM_INIT_TRIALS` and `SYM_INIT_WRITERS` resize it.

## The `.Q.chk` race in `.hdbw.savePart` (for the STUB agent)

HEAD's `savePart` runs `.Q.chk hdbDir` after append and finalise. `.Q.chk` walks every partition, so it raises when it meets another writer's half-written partition, after the caller's rows are already on disk.

- **Reproduced against HEAD's `hdbwrite.q`** (8 writers, 3 tables, 4 own dates each, 25 trials, sym pre-created): `savePart` raised in 560 of 800 date-writes, each with `<other date>/<table>/.d. OS reports: No such file or directory`.
- **Duplicates.** A single retry, as an append-mode loader re-run would do, left double rows in all 560 of those partitions; the retry itself raised again 294 times.
- **Lost rows.** I did not reproduce the verify report's N2 (owner rows lost, 10 of 3000); 0 partitions were short in this run.
- **Recommendation.** Drop `.Q.chk` from `savePart`. Fill missing tables with a build-aside-and-rename stub that never touches an existing directory. Run the fill as a separate, protected step so a fill failure is never reported as a failed write. Make a loader retry idempotent, or have the loader check for the partition before re-appending.
- **Status.** The working tree already has this in progress: `savePart` now calls `.hdbw.fill` on `core/utils/part.q` under protection. I have not tested that code.

## Text for files I do not own

**Helm templates** (`components/deploy/k8s/helm/kdbx-tick/templates/`). Add this line before the q command in every container that writes the HDB:

```
components/deploy/docker/entrypoints/ensure-sym.sh /opt/ra/app/hdb || exit 1
```

Sites: `core.yaml` (the RDB near line 231, the HDB near 93), `query.yaml` (lines 96 and 178), `intraday.yaml` (lines 53 and 110, and the new WDB), `ingest.yaml` (line 66), `cronjobs.yaml` (line 93). `jobs/batch-load.yaml` and `jobs/enrich.yaml` are already covered through the entrypoints. Without it, k8s first writers on a fresh volume keep the old race.

**OPERATIONS.md / ARCHITECTURE.md** (suggested paragraph):

"The launcher creates `<HDB_DIR>/sym` before any process starts (`ra_ensure_sym` in `core/scripts/lib/launch.sh`: an 8-byte empty symbol list written to a private temp file and hard-linked into place). It runs in every launch path and per container, and never touches an existing non-empty file. A zero-byte `sym` in an HDB that holds data stops the start with an error: restore `sym` from a backup. The HDB volume must support hard links; where it does not, a warning is printed and q creates the file on first write, which is unsafe with concurrent first writers. Commands that start q outside the launcher call `components/deploy/docker/entrypoints/ensure-sym.sh <HDB_DIR>` first."

**`tests/unit/README.md`**: add `tests/unit/sym-init-test.q` (14 assertions) and the helper `tests/unit/fixtures/sym-writer.q`; note that the suite spawns child q writers and that the "under ten seconds" claim needs updating.

**`components/deploy/README.md`**: list `ensure-sym.sh` among the entrypoints.

## Unverified and BLOCKED

- **BLOCKED: Linux.** `ssh nsansone@10.216.208.153` timed out, and no local Docker daemon is running. Nothing ran under GNU coreutils or in a container; the images were not built and the entrypoints were only syntax-checked (`bash -n`) and exercised through `tests/test_sym_init.py`.
- **Network and object-store filesystems** (NFS, EFS, SMB) and volumes without hard links: not tested; only the warn-and-continue path exists.
- **A q writer already running when sym is missing** can still replace the launcher's file through q's own `sym$` + rename. This needs a writer started before the launcher step; not addressed.
- **The stale-lock takeover** was tested with a planted lock, not with a repairer killed mid-flight.
- **Interaction with the STUB agent's `.stub` directory** was checked only for "hidden directories do not count as data".
- **Full regression, oracle, query-scaling, dual-mode and doc-ingest e2e**: not run (another agent's job).

## Follow-ups

1. Apply the Helm line above (owner of the chart).
2. Re-run `tests/test_sym_init.py` and the `sym-init` suite on Linux when the host is reachable.
3. Decide on deviation 1 (refuse versus repair a zero-byte sym beside data).
4. The STUB agent updates `hdbwrite-test.q` for the `.stub` directory.
5. Scratch left in place: `/private/tmp/claude-501/-Users-nsansone-Git-reference-architectures-dual-mode-reference-architecture/031d083b-1a6f-401b-b601-f7c28412bf29/scratchpad/symdev` (drivers, the private copy, e2e logs). One clean-up command there was blocked by a safety check, so I removed nothing; delete the directory when it is no longer wanted. The research harnesses in `symlock` and `symlock-verify` were not modified. Every process I started was waited on; no other process was touched.