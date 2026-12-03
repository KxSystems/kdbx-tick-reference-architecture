# Sym file locking, verification (2026-11-30)

The delegating session should save this hand-back as `reports/2026-11-30-sym-file-locking-verify.md`. Following the subagent rule, I did not write that file myself.

## Verdict: core claim confirmed; the recommendation needs three corrections

**What holds.** Once `<HDB>/sym` exists, concurrent `.Q.en` / `.Q.dpft` on a local filesystem is safe. I tried to break this with:
- different N (3, 6, 12, 16);
- writers adding the *same new* symbols at the same moment, and 80-240 char symbols;
- 300-500 iterations;
- three filesystems: the scratch APFS volume, an HFS+J disk image and a separate APFS disk image;
- random kill -9 of writers.

Nothing broke. The missing-file creation race is real, and I traced exactly how it happens.

**What needs correcting:**
1. **`mv -n` is not a safe way to create the file.**
   - On macOS `mv -n` is check-then-`rename` (`/bin/mv` imports only `_rename` and `_access`/`_lstat`).
   - It silently corrupted 2 of 353 trials.
   - Only `link(2)` (`ln`) is safe: 0 of 253 trials.
   - This matters because `ra_ensure_dirs` runs per process and per container (`components/deploy/docker/entrypoints/run-proc.sh:30`), so the init step does **not** run "once before any writer".
2. **The file must contain the 8-byte empty-list header.** The bytes are `ff 01 0b 00 00 00 00 00`. A zero-byte file (`touch` or `: >`) makes every `.Q.en` fail with `'parse`.
3. **"Readers never see the file unreadable" only holds while the disk has space.**
   - When the disk fills, lock-free readers see a torn tail (54 `'parse` errors).
   - A crash inside q's rollback window leaves the file permanently unreadable for every writer, `\l` and IDB reload (shown with injected faults).

**Two new windows outside the sym file itself bear on the owner's decision (b):**
- **Owner rows lost.** A non-owner's "create empty where missing" (`.Q.chk`) racing the owner's first write of a date lost the owner's rows in 10 of 3000 date-writes.
- **Silent nulls.** Readers that reload while another writer writes a different table into an existing date decode silent nulls (1295 cases in 17 of 18 trials).

## Tested snapshot

- Repo `/Users/nsansone/Git/reference-architectures/kdbx-tick-reference-architecture`, branch `architecture-decomposition-by-component`.
- HEAD `8621ca8558d0a33bf1ebb5e6bf45c51523f43da6`.
- `git diff | shasum -a 256` = `e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855` (empty diff) at start and at end. Two untracked `reports/2026-11-30-wdb-down-closing-day*.md` from other agents were present; I did not touch them.
- Private copy: `/private/tmp/claude-501/-Users-nsansone-Git-reference-architectures-dual-mode-reference-architecture/031d083b-1a6f-401b-b601-f7c28412bf29/scratchpad/symlock-verify/tree` (COPYFILE_DISABLE tar, excluding .git, app, .venv, site). Real-code loads (`hdbwrite.q`) came from this copy.
- q: `~/.kx/bin/q`, `.z.K`=5f, `.z.k`=2026.01.22, m64. The binary is ad-hoc signed and not hardened, so `DYLD_INSERT_LIBRARIES` works on it.
- No ports were used (nothing listened). Every process I started was waited on or stopped through its own pid. I touched no q or MCP process I did not start.
- I created three disk images in scratch and detached and deleted them at the end.
- Load average ranged from 3 to 24, because my own matrices overlapped. Latencies are therefore not comparable, and I did not re-measure them.

## Method: an I/O interposer instead of strace

Root was not available and the Linux host was BLOCKED. Instead I built `trace/iotrace.dylib`, a DYLD interposer that logs q's open, stat, unlink, rename, read, write, lseek, ftruncate, fcntl, flock and lockf calls with timestamps. It can also inject `SIGKILL` after a short write or after the Nth write.

One caveat: each line is timestamped after the call returns.

### What enum-extend does (traces `trace/t1.log`, `t2.log`, `cr/tr.log`)

**When the file exists:**
1. `open(sym, O_RDWR|O_CREAT)`
2. `read` the 8-byte header
3. `lseek 0`, then **`lockf(fd, F_LOCK, 0)`**, a POSIX record lock on the whole file
4. re-read the whole file in 2 MB chunks to EOF
5. append with `write()` calls that each end on a NUL (25 of 25 boundaries checked on a 3M-symbol append)
6. `close`, which releases the lock; there is no explicit unlock

This settles two items the first agent left unverified:
- q uses **lockf (fcntl semantics), not flock**;
- **the lock covers the re-read**.

A call with no new symbols also locks. `get` opens read-only and takes no lock.

**When the file is missing:**
1. `stat(sym)` returns -1
2. `unlink("sym$")`
3. `open("sym$")` and write the 8-byte header
4. `rename("sym$","sym")`
5. then the locked extend as above

The temp name `sym$` is shared by all processes, and the rename replaces whatever is there. q's `set` of a sym list uses the same `sym$` + rename.

**Traced failure, 4 processes** (`trace/cr/tr.log`):
- **First loud failure:** p28893 unlinked p28891's `sym$`, so p28891's rename failed: `sym. OS reports: No such file`.
- **Second loud failure:** p28892's rename failed for the same reason.
- **Silent clobber:** p28890 had seen `stat` = -1 before p28893 created the file and appended `c3_*`. p28890 then renamed a fresh empty file over it. w3 printed OK, but its column now decodes to `c0_*`.

This is the mechanism behind both of the first agent's failure modes, and behind the guardset result: a `set` replaces a file that another writer has already extended.

**When the disk fills:**
- q handles short writes (`write n=2097106 -> 3256`, which is not NUL-aligned).
- On ENOSPC it **`ftruncate`s back to the original length** while still holding the lock. The writer gets `sym. OS reports: No space left on device` and the file is intact.

**Threads:** a secondary-thread `.Q.en` (`peach`, `-s 4`) fails with `'noupdate`, so lockf's lack of exclusion between threads cannot be reached.

## Results

| Suite (scripts in scratch `symlock-verify/`) | Expected | Observed | Verdict |
|---|---|---|---|
| **Seeded stress**, first agent's reader/check/summ plus my `writer.q -pattern`. splay and dpft; patterns overlap, long and orig; N=3/6/12/16; I=300-500; rows 200; scratch, HFS+ image and APFS image | 0 bad | 50 trials, 139,800 partitions: 0 bad, 0 missing, 0 writer errors, 0 duplicate syms, sym count = expected union in every trial; readers 2,404,944 polls with 0 errors, 0 non-prefix, 0 shrink | PASS (confirms) |
| **Fresh stress, no pre-create**, orig, N=12, I=200 | fail expected | 5/5 trials bad: 48 writer ENOENT errors, 9 partitions silently mis-decoded, 189 symbols missing from the file, reader saw 2 non-prefix and 1 shrink | FAIL reproduced (confirms F1) |
| **Fresh stress, mitigation** (8-byte header + `ln` before writers): splay overlap N=12 and N=16 × 10; dpft long N=8 on HFS+ × 5 | 0 bad | 25 trials, 64,000 partitions, 0 bad, 0 errors, readers 921k polls clean | PASS |
| **Creation race with init in every process at the barrier** (`create/create2.sh`): none | fail | N=8: 525 failed processes, 100/100 trials with errors, **30/100 silently wrong decode**. N=16: 1090 failed, **37/100 silent**. HFS+ N=8: 346 failed, 4/50 silent | FAIL (confirms, at a higher rate than the first agent's 1/20) |
| same, init = header + `ln` | 0 | N=8 0/100, N=16 0/100, HFS+ 0/50, smoke 0/3 | PASS |
| same, init = header + **`mv -n`** | 0 | N=8 **2/100 silent corruption** (`create/c_mvn_8_keep18`: 3 OK writers decode to other writers' symbols; `keep75`: 1); N=16 0/100; HFS+ 0/50; re-run N=8 0/100 → **2/353** | FAIL (refutes `mv -n`) |
| same, init = `touch` (zero bytes) | works? | 8/8 processes `'parse` | FAIL: a pre-created file must hold the header |
| **Torn read during big appends** (`torn/`): 4 writers × 8 × 300k long symbols (9.6M total), 4 `get` readers, on 3 filesystems | 0 | 12 trials, 1,014,239 reads, 0 errors, 0 bad tails, 0 shrink; final 9,600,100 distinct | PASS |
| **Disk full** (8 MB HFS+ image, `full/`) | | writer errors cleanly and the file rolls back (3/3) | PASS (writer) |
| same, 3 `get` readers while appends roll back (`full/fullrd.sh`); control with free space | 0 | **16 + 38 = 54 `'parse`** across 6 trials (run plus re-run); control 0 errors | FAIL (new N4) |
| **Injected crash right after the short write** | | file left torn (tail `N36406_y` with no NUL). `get`, a later `.Q.en` and `\l` all fail with `'parse`; an IDB-style `@[{`sym set get`:sym};...]` swallows the error | FAIL (new N4) |
| Injected crash after write #2 or #3 of a large append | readable | readable partial prefix (37,350 and 61,000 syms); a later extend succeeds | PASS |
| **kill -9 during a 1M × 200-char append** (`crash/crash2.sh`, delay 0.2-1.2 s), scratch × 100 + HFS+ × 50 | readable | 0 unreadable; 96 untouched, 39 complete, 15 partial-readable | PASS (confirms) |
| **Random kill -9 of writers during seeded stress** (`kill/`), N=8/8/6, 125 writers killed in 40 trials | sym intact | 0 bad partitions, 0 dup/null/missing syms, survivors 0 errors, no hang (lock is released on death). **3/40 trials: HDB `\l` failed** with `./<lastdate>/t/.d. No such file`, because the killed writer owned the last partition | sym PASS; new N5 |
| **HDB reader loops `\l` + full decode while writers write** (`reader/`). "same" = writer W owns `t<W>` on shared dates (decision b); "own" = own dates | 0 nulls | same: **1295 null decodes in 28,412 checks, 17/18 trials** (N=2/4/8, scratch + HFS+); row counts complete, 0 wrong non-null decodes. own: 0 in 13,440 checks, 10 trials. same: 38 (+207 in a re-run) `\l` failures `.d. No such file`; own: 0 | FAIL (refutes "the order is safe" for multi-writer dates; new N3) |
| **Owner vs non-owner "create empty where missing"** (`fill/`): owner writes `t1` via `.hdbw.append` + `.hdbw.finalise` (real code), non-owner writes `t0` then `.Q.chk`; lockstep dates with jitter, 30 × 100 dates | 0 loss | non-owner filled first 234 times (benign). **10 owner date-writes lost all 200 rows, in 8/30 trials** (`fill/keep_t1`: `2001.01.08/t1` has `.d` and empty columns). Every loss was reported to the owner as `.d. No such file`, so 0 silent; 0 duplicates; 35 non-owner `.Q.chk` errors (`v`/`.d` missing) | FAIL (new N2) |
| Secondary-thread `.Q.en` | | `'noupdate` | n/a |

## Findings

**F1 confirmed (high).** A concurrent first enumeration against a missing sym file fails, loudly and silently. The mechanism is traced above: q's shared temp `sym$` plus a replacing `rename` after a stale `stat`.

**N1 (high; affects how F1 is fixed).** The fix must be a header-carrying file created with `link(2)`.
- Write `ff 01 0b 00 00 00 00 00` to a unique temp file and `ln` it to `sym` (EEXIST is a no-op), then `rm` the temp.
- Not acceptable:
  - `mv -n`: TOCTOU on macOS, 2/353 silent;
  - q `set`: it replaces the file;
  - a zero-byte file: `'parse`.
- `ra_ensure_dirs` is the natural home (`core/scripts/lib/launch.sh:103`). It runs on every launch path: `core/scripts/startup.sh:103`, `components/deploy/docker/entrypoints/run-proc.sh:30` (every container, and compose starts them in parallel), `components/batch-ingest/scripts/batch-load.sh:54`, `components/intraday-writedown/scripts/hooks.sh:29` and `components/dual-mode/scripts/enrich.sh:49`. So it runs while other writers are already running, and the primitive must be atomic no-clobber.
- k8s `initContainers` (`components/deploy/k8s/helm/kdbx-tick/templates/_helpers.tpl:388`) were not examined.

**N2 (medium; decision b).** "Non-owner creates an empty table where missing", done as check-then-write (`.Q.chk`), destroys the owner's concurrent first write of that date.
- Seen: 10/3000 date-writes, 8/30 trials.
- The owner is told (`.d` error), so a retry is possible, but the rows are gone from disk.
- Sites: `components/batch-ingest/utils/hdbwrite.q:53` (`.Q.chk` in `savePart`); by reading only, the same check-then-write gap exists in `.rdb.fillPartitions` (`core/src/rdb.q:167-176`).
- The empty-create has to be atomic against the owner: for example, build in a temp dir and `rename` only if the target is absent, or have the owner write to temp and rename. That is a design choice; it is not tested here.
- I did **not** reproduce the first agent's duplicated rows: 0 duplicates in 3000. Their duplication came from both writers running `savePart` with `.Q.chk`, a setup I did not re-run.

**N3 (medium-low; decision b).** A reader that reloads while another writer is writing a different table into an already-existing date decodes the new rows' symbols as **null**, silently.
- Why: `\l` lists the root before it reads `sym` (`trace/l.log`: `opendir` then `open ./sym`), and columns are read at query time. Rows whose symbols were appended after the reader's sym load come back null.
- Relevant code: `core/src/hdb.q:58` (`system "l ."`) and the IDB reload `components/intraday-writedown/src/idb.q:40`.
- It is transient, until the next reload.
- Separately, `\l` itself fails with `.d. No such file` while the **last** partition is being written.
- Not seen when each writer creates its own dates. The first agent's "the order the code uses is safe" holds only for that layout.

**N4 (low).** On ENOSPC:
- lock-free readers can read a torn tail (`'parse`); `get` takes no lock;
- `idb.q:40` swallows that error, keeps a stale `sym` and serves nulls;
- a crash between the short write and q's `ftruncate` leaves the file permanently unreadable for all writers and readers (shown by injected fault; 0/30 by random kill -9, because the window is microseconds).

This refutes the first agent's "only a power loss could produce a torn tail". Monitor free disk space on the HDB volume, and keep a repair procedure: truncate to the last NUL.

**N5 (low; not sym).** kill -9 of the writer of the newest partition mid-write leaves `<lastdate>/<t>/.d` missing, and the whole HDB `\l` then fails (3/40 kill trials).

**F3 confirmed by trace.** Every call re-reads the whole file under the lock. I did not re-time it.

## BLOCKED and unverified

- **BLOCKED:** Linux host `10.216.208.153:22`, "Operation timed out" during this run. So there is no Linux re-run and no check of GNU `mv -n`. Newer coreutils may use `renameat2(RENAME_NOREPLACE)`; that is not verified, and `ln` is safe regardless.
- **Unverified:**
  - NFS, EFS, SMB or object-store mounts, and filesystems without hard links or POSIX locks;
  - the interposer only sees libc entry points that q calls (e.g. `lockf`, not the `fcntl` inside libsystem);
  - the first agent's duplicate-row mechanism, and its real `savePart` and EOD-simulation runs (not re-run);
  - latency figures (not re-measured, machine loaded);
  - the k8s init path;
  - `ai_utilities.q` `.aiu.i.enSafe` (`:2883`, enumerating against the parent of a staging dir) as a further sym writer; it is on the hold list and was not examined;
  - N3's and N2's impact on the real stack end to end (shown with synthetic writers plus the real `hdbwrite.q` primitives, not with a running stack).
- **One M1 trial differs in shape** (splay overlap N=12, I=500): the M1 driver was stopped after 11 trials and the remaining shapes were re-run in M2 at I=300 to fit the time available.

## Files (all under `/private/tmp/claude-501/-Users-nsansone-Git-reference-architectures-dual-mode-reference-architecture/031d083b-1a6f-401b-b601-f7c28412bf29/scratchpad/symlock-verify/`)

**Scripts:**
- interposer: `trace/iotrace.c`, `trace/iotrace.dylib`
- stress: `stress/writer.q`, `stress/trial2.sh`, `stress/m1.sh`, `stress/m2.sh`, `stress/agg2.py`
- creation race: `create/create2.q`, `create/create2.sh`
- torn reads: `torn/bigw.q`, `torn/bigr.q`, `torn/torn.sh`
- disk full: `full/full.q`, `full/fullrd.sh`, `full/fullrd_ctl.sh`, `full/fullkill.sh`, `full/after.q`
- kill -9: `crash/crash2.sh`, `kill/kill.sh`, `kill/killcheck.q`
- HDB reader: `reader/sdw.q`, `reader/hdbr.q`, `reader/rd.sh`
- owner vs filler: `fill/owner.q`, `fill/filler2.q`, `fill/fcheck.q`, `fill/fill2.sh`

**Logs:** `stress/m1.log`, `stress/m2.log`, `create/create.log`, `create/mvn_rerun.log`, `torn/torn.log`, `kill/kill.log`, `reader/rd.log`, `crash/crash.log`, `fill/fill.log`, `trace/t1.log`, `trace/t2.log`, `trace/l.log`, `trace/inj*.log`, `trace/cr/tr.log`

**Kept evidence:** `create/c_mvn_8_keep18`, `create/c_mvn_8_keep75`, `create/c_none_*_keep*`, `fill/keep_t*`