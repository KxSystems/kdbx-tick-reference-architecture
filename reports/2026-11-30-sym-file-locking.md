# Sym file locking: is concurrent `.Q.en` against one HDB sym file safe on KDB-X? (2026-11-30)

The delegating session should save this hand-back as `reports/2026-11-30-sym-file-locking.md`. I did not write that file myself because the subagent rules say not to write `.md` reports.

## Answer

- **Once the sym file exists, `.Q.en` is safe across processes on a local POSIX filesystem.** In 640 seeded stress trials (N = 1, 2, 4, 8 processes, 200 iterations each) there was no corruption and no error. Readers polling the file 8.4M times never saw it unreadable, shrunk, or changed other than by appending.
- **While `<HDB>/sym` does not exist yet, it is not safe.** Concurrent first writers fail in two ways:
  - **Loud:** N-1 processes get `sym. OS reports: No such file or directory`, in 100% of trials.
  - **Silent:** two processes each create the file. One truncates the other's symbols, so a writer that reported OK has columns that decode entirely to another writer's strings.
  - The real `.hdbw.savePart` path lost or corrupted its first batch in every one of the 60 fresh-HDB trials.
- **Pre-creating an empty sym file once, before any writer starts, removed every failure (0 in 360 trials).** Making the file atomically in each writer (temp file plus `ln`) also gave 0 in 100. The obvious guard, `if[()~key f; f set `symbol$()]` in each writer, is itself unsafe: 8 of 100 trials were silently corrupted.
- **Recommendation:** keep one shared sym file with plain `.Q.en`. Create `<HDB_DIR>/sym` atomically in one place before any writer runs. Do not build an owner process, an extra lock, or per-writer domains. Runtime cost is zero.
- **Separate defect on the real path:** `.Q.chk` inside `.hdbw.savePart` races a concurrent writer of another table on the same date. It raises after the rows are already written (134 of 134 such errors had committed their rows), and twice it duplicated a partition's rows.

## Tested snapshot

- Repo: `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture`, branch `architecture-decomposition-by-component`.
- HEAD `8621ca8558d0a33bf1ebb5e6bf45c51523f43da6`. `git diff | shasum -a 256` = `e3b0c442…b855` (empty diff); the tree was clean at start.
- Private copy: `/private/tmp/claude-501/-Users-nsansone-Git-reference-architectures-dual-mode-reference-architecture/031d083b-1a6f-401b-b601-f7c28412bf29/scratchpad/symlock/tree` (made with tar, excluding `.git`, `app`, `.venv`, `site`). The real-code tests loaded functions from this copy.
- q: `~/.kx/bin/q`, KDB-X `.z.K`=5, `.z.k`=2026.01.22, m64, 10 cores, licence expiry 2027.07.13, `QHOME` unset.
- The repo was not changed. HEAD and the diff hash were re-checked at the end. Two untracked reports from other agents (`reports/2026-11-30-wdb-down-closing-day*.md`) appeared during the run; I did not touch them.
- Ports used: 42101-42320 (IPC owner) and 42450 (benchmark owner), all inside 42000-42499.
- Every process I started was stopped through its pid file. No q or MCP process I did not start was touched.

## 1. What q does

**Definitions.** `.Q.en`, `.Q.ens` and `.Q.dpft` are projections of `.Q.enxs`. Its body is:
```
k){[x;d;t;s]if[(~(::)~d)&#c:&{$[11h=@*x;&/11h=@:'x;11h=@x]}'+t;(`/:d,s)??,/(?,/)'t c];@[t;c;{$[@y;x y;(-1_+\0,#:'y)_x@,/y]}x s]}
```
- `(`/:d,s)?syms` is the built-in enum-extend on the sym file.
- `.Q.dpft` calls `enxs[$;d;r;s]`.
- There is no explicit locking in the q-level code.
- The q binary imports `_flock`, `_fcntl` and `_lockf`, and contains the string `Warning: file lock failed for %s: %s`.

**Locking, tested from outside the process:**
- I held an exclusive lock on `db/sym` from Python, using both flock and fcntl lockf. `` `:db/sym?`new `` blocked 2982 ms and 2950 ms behind a 3 s hold.
- An extend with no new symbol also blocks (1948 ms). A shared lock also blocks it (1953 ms), so q asks for an exclusive lock on every call.
- `get` of the sym file does not block (0-1 ms). Readers do not lock.
- On macOS, flock and fcntl locks conflict with each other (checked), so I could not tell which call q uses. That needs strace on Linux, which was BLOCKED.

**What extend does with the file:**
- It appends in place: same inode, size 14 → 18 → 588908 bytes. The format is an 8-byte header followed by NUL-terminated strings, with no count in the header.
- Every call re-reads the file and refreshes the in-memory domain:
  - after another process appended `p q r`, our next extend returned index 9 and our `sym` global contained them;
  - a deliberately shrunk `sym` global was reloaded.
- Cost on a 3M-symbol file is about the same as a full `get`: `file?syms` took 144.6 ms vs 142.7 ms for `get`, against 5.8 ms for an in-memory find. Each `.Q.en` therefore takes O(sym file size), and I assume it holds the lock for that long (not proven).

**Documentation.** None found locally. The q-knowledge skill reference only lists `.Q.en`/`.Q.ens`, and the KX docs MCP is not authorised. Everything here is from experiment.

## 2. Synthetic stress test

**Setup:**
- Each writer runs 200 iterations of a 200-row table. The `sym` column mixes 100 symbols shared by all writers with 20 symbols unique to that writer and iteration. The `ex` column mixes 20 shared values with one unique value.
- The ground truth is saved un-enumerated for each writer and iteration.
- Writers start together at a timestamp barrier.
- `splay` mode: `(root/date/t/) set .Q.en[root] t` (the WDB path). `dpft` mode: `.Q.dpft[root;d;`sym;`t]` (the RDB EOD path). Each writer and iteration writes its own date.
- A concurrent reader loops `get` on the sym file and checks it is readable, never shrinks, keeps the old contents as a prefix, and has no nulls.
- A fresh process then runs `\l` on the HDB and compares every row's decoded `sym` and `ex` with the ground truth. It also checks sym count against the expected distinct union, duplicates, missing and extra symbols, and writer errors.
- "Seeded" means the sym file already holds 100 symbols.

| Suite | Expected | Observed | Verdict |
|---|---|---|---|
| splay seeded, N=1/2/4/8 × 20 trials | 0 bad | 4k/8k/16k/32k partitions checked, 0 bad, 0 missing, 0 writer errors, 0 duplicates, sym count = union in all 80 trials, reader 0 errors and 0 non-prefix | PASS |
| dpft seeded, N=1/2/4/8 × 20 trials | 0 bad | same counts, all zero | PASS |
| splay fresh (no sym file), N=8 × 20 trials | 0 bad | 128 writer errors (`sym. OS reports: No such file`); 31 of 31,872 partitions silently decoded wrong, in 13 of 20 trials and at iterations 0 and 1; 645 symbols missing from the file; the reader saw the file shrink 4 times and lose its prefix 4 times | FAIL (re-run: fresh smoke runs and the creation runs below agree) |
| creation race: one `.Q.en`/`dpft`/raw extend per process on an empty root, 20 trials each at N=1/2/4/8 | 0 errors | N=1: 0. N=2/4/8: N-1 processes fail in every trial (20/60/139 en, 20/60/139 dpft, 20/60/140 ext). Silent loss: 1/20 en N=8 and 1/20 dpft N=8 | FAIL |
| creation race re-runs at N=8 | | en 0/50; en 0/150 and dpft 0/150 (quiet); en 27/400 silent under load (2776 failed processes) | FAIL reproduced |
| creation with an empty sym file made beforehand, N=2/4 × 20 and N=8 × 100, for en/dpft/ext | 0 | 0 failures, 0 mismatches in 360 trials | PASS |
| per-writer `if[()~key f; f set ...]` guard, N=8 × 100 | 0 | 8/100 silently corrupted; `set` itself also failed with ENOENT in some processes | FAIL |
| per-writer atomic create (temp file + `ln`), N=8 × 100 | 0 | 0/100 | PASS |
| kill -9 during a 3M-symbol `.Q.en`, 100 trials | readable | 64 untouched, 32 complete, 4 left a partial prefix that was still readable, 0 unreadable | PASS |

**Evidence of the silent case** (`create/run_en_8_keep4`, plus keep8/41/139 and the guardset keeps):
- The sym file holds 50 symbols, `c4_0..c4_49`.
- Writer w7 printed OK, but its `t.sym` decodes to `c4_*`, not `c7_*`.
- The guardset keep had all 8 writers report OK; w1's column decoded to w0's symbols, and the file had 350 symbols instead of 400.

**Hand-made torn tail.** I removed the final NUL from the file. `get` and every later `.Q.en` then failed with `'parse`. This is loud, but it blocks every writer until someone repairs the file. Only a power loss or similar could produce it; kill -9 did not.

**Stale reader.** A process holding an older `sym` (3 symbols) decoded new indices 3 and 4 as null symbols, silently, until `\l`. The order the code uses is safe: the sym append comes before the column write, the column write before the signal, and the signal before the reader refreshes (`idb.q:40`, the HDB `\l`). Any reader that maps new partitions without refreshing `sym` will see nulls.

## 3. Real code paths

**`.hdbw.savePart`** (`components/batch-ingest/utils/hdbwrite.q:50-54`, loaded from the snapshot). N processes write different tables `t<W>` for the same dates, 50 dates, 200 rows each.

| Suite | Expected | Observed | Verdict |
|---|---|---|---|
| fresh HDB, N=2, 60 trials (20 + 40 re-run) | 0 loss | every trial lost or corrupted its first batch: 43 trials with ENOENT and that batch's 200 rows lost; 17 trials where both "succeeded" and the first partition decoded wrong. Also 1744 writer errors, 1700 of which had already written their rows (`<date>/<table>/.d. OS reports: No such file`); 2 trials (t5, t202) with a partition's 200 rows written twice | FAIL |
| seeded HDB, N=2 × 80 and N=4 × 10 | 0 errors | 10,000 table-dates checked, 0 lost, 0 extra, 0 bad decodes. 134 `.d missing` errors in 11 of 80 N=2 trials, and all 134 had committed their rows | sym path PASS; `.Q.chk` FAIL |
| simulated RDB EOD (`.Q.dpft` + real `.rdb.fillPartitions`, `core/src/rdb.q:159-180`) colliding with a WDB doing 4 flushes plus the EOD merge (shapes from `rdb-writedown.q:191,234-247`, real `.rdb.get` from `:131`); 20 days × 40 trials, fresh and seeded | 0 loss | 1600 table-dates checked, all exact; 1 caught `.d missing` in `fillPartitions` (the real code logs it, `rdb-writedown.q:222`) | PASS |

The fresh EOD runs did not hit the creation race only because the WDB flushed before the RDB's first EOD.

**Duplicate rows.** In `real/runs/hdbw_N2_t202`, `2001.01.25/t1` has 400 rows; every `v` appears twice and all column files have length 400. The other writer was inside `.Q.chk` at the time. I did not pin down how this happens (no syscall tracing without root).

## 4. Mitigations, same stress test, seeded unless marked fresh

Medians across trials. Latency is per enumerate-and-save call, in µs.

| Mode | Correctness | p50 / p99 at N=8 (µs) | ms per writer for 200 iterations, N=8 | N=2 p50 | N=4 p50 |
|---|---|---|---|---|---|
| baseline `.Q.en` splay | 0 bad; fresh FAILS (above) | 12,510 / 34,816 | 2,642 | 2,918 | 4,920 |
| (a) one sym-owner process, writers send rows by sync IPC | 0 bad; fresh N=8 × 20: 0 bad | 20,039 / 49,748 | 4,453 | 3,292 | 7,922 |
| (b) mkdir mutex around `.Q.en` + set (fork per try) | 0 bad; fresh: 0 bad | 125,720 / 611,799 | 32,527 | 27,470 | 50,159 |
| (c) `.Q.ens` per-writer domain `sym<W>` | 0 bad; fresh: 0 bad | 9,612 / 51,911 | 2,497 | 3,040 | 4,963 |

Uncontended microbenchmarks (machine partly loaded):

| Operation | Cost |
|---|---|
| mkdir + rmdir mutex via `system` | 25.7 ms |
| `.Q.en`, no new symbols, 100k-symbol file | 2.8 ms |
| `.Q.en`, 200 new symbols, 100k-symbol file | 4.1 ms |
| `.Q.en`, no new symbols, 3M-symbol file | 141 ms |
| `.Q.en`, 200 new symbols, 3M-symbol file | 170 ms |
| IPC owner round trip | 1.5 ms |
| same work done locally | 1.35 ms |

**(a) Owner process.** Correct, but it gives nothing over q's own lock once the file exists. It costs about 1.6-1.7× the latency at N=8, adds a single point of failure, and makes the IPC payload as large as the batch.

**(b) Advisory lock.**
- Correct, but redundant with q's lock, and 10× slower at p50 here because a fork-per-try spin is expensive.
- A real flock would be cheap, but q has no native flock; it needs a C extension or a helper. Not measured.
- If anyone builds one, it must lock a separate file (`sym.lock`), never `sym` itself. With fcntl semantics, closing any handle to the file drops the process's lock; with flock semantics, a second handle in the same process would deadlock.
- mkdir locks leave a stale directory behind if the holder crashes.

**(c) Per-writer domains.**
- The HDB `\l` loads `symA` and `symB`.
- `where sym=` and `where sym in` work across domains, and `aj`/`lj` match by value (`symA$IBM = symB$IBM` is true; `~` is false).
- But `select by sym` across partitions written in different domains splits groups: IBM came out as two rows, `symA$IBM` (n=2) and `symA2$IBM` (n=1). That is a silently wrong aggregate.
- Mixed-domain columns come back as a general list.
- It would need a domain per table, not per process, plus changes wherever code assumes `sym`: `idb.q:33,40` loads only `` `:sym ``; the merge and `fillPartitions` keep the domain.
- Not worth it, because the shared file is already safe once it exists.

## Findings

**F1 (high): concurrent first enumeration against a missing sym file is unsafe.**
- Where: every writer path. No code creates `<HDB_DIR>/sym` up front. `core/scripts/lib/launch.sh:103` `ra_ensure_dirs` creates `HDB_DIR` but not `sym`. The writers are `rdb.q:186` (`.Q.dpft`), `rdb-writedown.q:191/238/320/339`, `hdbwrite.q:29`, and `ingest.q:257/261`.
- Effect: loud ENOENT in N-1 processes, and silent overwrites that corrupt the loser's columns. Seen in 17/60 real savePart trials, 27/400 raw N=8 trials under load, and 13/20 fresh N=8 stress trials.
- Exposure: a new install where the WDB first flush, a doc ingest, or parallel batch loads start together.
- Fix: create the file atomically, once, before any writer runs. Write a temp file and `ln`/`mv -n` it into place, in `ra_ensure_dirs` or an equivalent init step for compose/k8s. Do not use a per-writer `if missing then set` guard.
- Verified: pre-created file 0/360 failures; atomic link 0/100.

**F2 (medium): `.Q.chk` in `.hdbw.savePart` races a concurrent writer of the same date.**
- Where: `hdbwrite.q:53`.
- Effect: `.Q.chk` reads `<latest date>/<other table>/.d` while that table is half written and raises after this call's rows are already written (1834 of 1878 such errors across all savePart runs had committed their rows). In 2 of 60 fresh trials a partition's rows were duplicated.
- By code reading only (not run): `ingest.q:257-260` treats a content-write error as "nothing committed" and skips the vectors write. Content would then be stored with no vectors and reported as failed, and a retry would duplicate it.
- Relevant to the owner's decision (b), that non-owners may create empty tables: that creation must not run concurrently with the owner's write. `.rdb.fillPartitions` (`rdb.q:167-176`) has the same check-then-write gap but is trapped, and showed 1 error in 40 EOD trials.

**F3 (low): `.Q.en` costs O(sym file size) on every call (~141 ms at 3M symbols)**, because it re-reads the whole file each time, probably while holding the lock. A one-minute WDB flush and EOD can absorb this. Worth watching as the sym file grows.

**Operational note:** the safe behaviour assumes a local or lock-capable filesystem. q prints `Warning: file lock failed` and its behaviour then is unknown. FAT and ExFAT disk images supported locks and behaved normally. NFS, EFS and object-store mounts were not tested.

## BLOCKED and unverified

- **BLOCKED:** the Linux host (10.216.208.153:22 timed out). So there is no strace of which lock call q makes, and no Linux re-run.
- **Unverified:**
  - flock vs fcntl;
  - whether the lock covers the whole read;
  - behaviour on NFS/EFS/S3 or a filesystem without locks;
  - power loss leaving a torn tail;
  - the mechanism of the duplicated rows;
  - doc-ingest's end-to-end behaviour under F2;
  - a flock helper's latency.
- **Measurement caveat:** latencies were measured on a loaded laptop. Main-matrix N=1 numbers overlapped other runs. The mitigation runs (section 4) were run back to back on their own, so they are the ones to compare.

## Files

Everything is under `/private/tmp/claude-501/-Users-nsansone-Git-reference-architectures-dual-mode-reference-architecture/031d083b-1a6f-401b-b601-f7c28412bf29/scratchpad/symlock/`.

**Scripts:**
- stress test: `writer.q`, `owner.q`, `reader.q`, `check.q`, `summ.q`, `trial.sh`, `matrix.sh`, `phase2.sh`, `agg.py`
- creation race: `create/create.q`, `create/create.sh`, `create/inspect.q`
- real code paths: `real/extract.q`, `real/hdbw_writer.q`, `real/hdbw_check.q`, `real/hdbw_trial.sh`, `real/eod_sim.q`, `real/eod_check.q`, `real/eod_trial.sh`, `real/hunt_extra*.sh`, `real/inspect_extra.q`
- probes: `probe/*.q`, `probe/holdlock.py`, `probe/ens/ens*.q`, `probe/stale/`, `probe/bench/`, `crash/crash.sh`

**Raw logs:**
- `main_matrix.log`, `mit_matrix.log`, `mit_fresh.log`
- `create/{matrix,en8_50,n8_150,hunt_en8_400,pre_matrix,guard}.log`
- `real/{hdbw_matrix,hunt_extra,hunt_extra_fresh,eod_matrix}.log`

**Kept evidence:** `create/run_en_8_keep*`, `create/run_guardset_8_keep*`, `real/runs/hdbw_N2_t202`.