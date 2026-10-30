# Linux harness run — kdbx-tick-reference-architecture (2026-10-28)

Host: nsansone@10.216.208.153 (Ubuntu, bash 5.3, Python 3.14.4, q from ~/.kx/bin, kx.ai module present).
Tree: rsync snapshot of the local repo (branch core-functionality-improvements, uncommitted) into
~/tick-ref-test, excluding components/{doc-ingest,gpu,mcp,deploy}, .venv, tick/, tick-x/, e2e-results,
site/, docs/, public/, .git. TMPDIR=~/tick-ref-test/tmp for every run. No git commands were run.

## Per-harness results

| Harness | macOS (recorded) | Linux | Embeddings | Notes |
| --- | --- | --- | --- | --- |
| core/tests/run_e2e.py | 55/55 | **55/55** | n/a | 21 s |
| components/intraday-writedown | 56/56 | **56/56** | n/a | 139 s (flush waits) |
| components/query-scaling | 69/69 | **69/69** | n/a | 68 s |
| components/query-api (plain) | 59/59 | **59/59** | n/a | qsql-security-test.q ALL PASS |
| components/query-api --scaled | 59/59 | **59/59** | n/a | |
| components/batch-ingest | 53/53 | **53/53** | n/a | only the 40 KB CSV is loaded; weather_data.csv (100 MB) is referenced but unused |
| components/dual-mode (plain) | 66/66 (real MiniLM) | **62/62** | fake | first run 38/45 (see fix); 2 q-suite SKIPs need a real model: "BM25 ... needs a real tokenizer", "semantic hit ... needs a real model" |
| components/dual-mode --scaled | 69/69 (real MiniLM) | **65/65** | fake | first run 38/45; same 2 SKIPs; reader HDB loaded the writer's shared index |
| tests/test_components.py | 6 pass | **6 pass (OK)** | n/a | |

Every FAIL line observed (first dual-mode run, before the fix; identical in plain and --scaled):

```
FAIL enrich.sh exits 0 — got: (1;,"os")                       <- embed_text.py: ModuleNotFoundError: No module named 'numpy'
FAIL vectors partition written with one row per chunk — got: 0
FAIL content.vectorID backfilled for every row — got: 0
FAIL .api.listIndexes shows hnsw0 and bm25 on the vectors table
FAIL searchVec returns a success envelope — got: `error`msg!("vector cannot be empty";"")
FAIL searchVec result has vectorID/date/distance columns and 5 rows — got: ""
FAIL e2e-test.q completed                                       <- suite aborted with 'type at e2e-test.q:126 (cascade)
```

After the fix both dual-mode runs are green with zero FAIL lines. All other harnesses had no FAIL lines on the first attempt.

## Local files changed (3)

| File | Reason |
| --- | --- |
| `components/dual-mode/scripts/embed_text.py` | Linux defect: `import numpy` / `import pandas` at module top made the advertised `--fake` fallback (plain `python3`, no `.venv`) crash on any machine without them; macOS passed only because its system Python has both. The `--fake`/`--reuse-embeddings` paths are now stdlib-only: CSV read/sort/group via `csv.DictReader` + `sorted` + `itertools.groupby` (same semantics as `read_csv(dtype=str, keep_default_na=False)`, stable multi-key sort, groups in sorted order), fake vectors via `random.Random(seed).gauss` with unit normalisation, fake token bags via `random.Random`. vectorIDs are unchanged (hash of date/source/group/k/text/model/dim). Real-model path untouched apart from the shared reader. |
| `components/dual-mode/tests/e2e-test.q` | `mktemp -d /tmp/dm-e2e.XXXXXX` hard-coded `/tmp`; now `"${TMPDIR:-/tmp}/dm-e2e.XXXXXX"` so the work dir follows TMPDIR (needed to keep run artefacts inside ~/tick-ref-test on the full host). Same default on macOS. |
| `components/query-scaling/tests/e2e-test.q` | Same TMPDIR change for `qs-e2e.XXXXXX`. |

Not edited: IMPLEMENTATION.md, ARCHITECTURE.md, READMEs, memory, the four new component dirs,
`components/dual-mode/requirements.txt` (still lists numpy/pandas; pandas is now unused by embed_text.py and
could be dropped — left for the owner to decide).

Verification of the fix beyond Linux:
- macOS, fake path forced (`DM_PYTHON=/usr/bin/python3`, pypdf-capable `python3` on PATH): **62/62**, same 2 SKIPs as Linux.
- macOS, real embeddings via `components/dual-mode/.venv` (shared CSV/grouping code exercised with the model): **66/66**, 0 SKIPs (matches the recorded baseline).
- Unit-level: grouped (`--group-col`) and ungrouped runs, `--reuse-embeddings`, byte-identical output across two runs, every vector 384-d with norm 1.0.

## Not verified / caveats

- **Real-embedding dual-mode on Linux**: not run. It needs torch + sentence-transformers (~3 GB) and a cached
  MiniLM model; the host root disk has ~323 MB free, and the brief forbids a venv/torch install. The two
  model-dependent checks (BM25 self-retrieval, semantic hit) are SKIPped in fake mode — they are 4 of the
  66/69 macOS checks, which is exactly the 62/65 Linux difference (2 q SKIPs each count as a PASS + SKIP pair in the harness).
- `pypdf` was not installable with `pip install --user` (PEP 668 externally-managed Python on Ubuntu). Instead it was
  installed with `pip install --target ~/tick-ref-test/pylib pypdf` (4.3 MB) and exposed via PYTHONPATH in my
  runner; nothing outside ~/tick-ref-test was written.
- Linux e2e work dirs for both failed dual-mode runs were left by the aborted q suite (expected: the suite's own
  `rm -rf WORK` runs at the end); they lived under ~/tick-ref-test/tmp thanks to the TMPDIR fix and were removed.
- Other users' q processes (blueprints-gpu-accelerated-tca stack on ports 5110–5121, dash.q on 10001) were running
  throughout and were never touched; all harness ports are ephemeral so there was no collision.

## Free space (df -h /)

| When | Avail |
| --- | --- |
| Before sync | 332 MB |
| After rsync of the snapshot (3 MB transferred; 100 MB CSV already identical) | 329 MB |
| After pypdf --target install | 324 MB |
| Before/after every harness run | 324 → 323 MB (never below 323 MB; stop threshold 100 MB never approached) |
| Final | 323 MB |

## Leftover state on the host

Only `~/tick-ref-test` was written to (109 MB, of which 100 MB is the pre-existing weather_data.csv):
- the synced tree (167 files) — `tick/` and `tick-x/` that the old copy contained were removed by `--delete` inside this directory only;
- `~/tick-ref-test/tmp/` (920 KB): `run-harness.sh`, one `<name>.log` per run (plus `dm-run1-failed.log`,
  `dm-scaled-run1-failed.log` for the pre-fix runs), and `results-<name>/` (summary.txt, e2e.out, startup.out, proclogs);
- `~/tick-ref-test/pylib/` (4.3 MB): pypdf for the dual-mode chunker (`PYTHONPATH=~/tick-ref-test/pylib`).
No stack processes remain (`pgrep -fa tick-ref-test` empty), no `*e2e*` directories in /tmp, nothing deleted or
modified outside ~/tick-ref-test. ~/dual-mode-ref-test and all other users' data untouched.

Local copies of every Linux log/summary: /private/tmp/claude-501/-Users-nsansone-Git-reference-architectures-dual-mode-reference-architecture/031d083b-1a6f-401b-b601-f7c28412bf29/scratchpad/linux-results/
Snapshot used for the sync: /private/tmp/claude-501/-Users-nsansone-Git-reference-architectures-dual-mode-reference-architecture/031d083b-1a6f-401b-b601-f7c28412bf29/scratchpad/linux-snapshot/
