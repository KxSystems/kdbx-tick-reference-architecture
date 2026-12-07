# Oracle suites

IMPLEMENTATION.md verification plan, item 4: run the dual-mode reference architecture's own
test suites against the fully composed Tick-X stack and compare with the numbers the reference
recorded for itself. The reference repository (`dual-mode-reference-architecture`, a separate
repository) is read-only and is not needed to run the oracle; the suites here are copies of its
files with the minimum edits needed to run against Tick-X (paths, ports, environment names, the renames Tick-X made on purpose), each edit
listed below. If the composed stack reproduces the monolith's behaviour, every check that still
has a subject passes, and the recorded defects the reference failed on (D1–D7) now pass.

```bash
python3 tests/oracle/run_oracle.py                 # task composition: dual-mode,query-scaling,intraday-writedown,query-api,batch-ingest,doc-ingest -m 2
python3 tests/oracle/run_oracle.py --with-mcp      # + the mcp component, so the reference's MCP phase runs too
python3 tests/oracle/run_oracle.py --no-intraday   # the reference's own shape (it never had an IDB)
```

Needs `q` on PATH (kx.ai, kx.rest), `components/dual-mode/.venv` (sentence-transformers, pypdf,
pykx, transformers — the model weights cached offline) and, for `--with-mcp`, `uv` and the MCP
server venv. One stack at a time, on free ports allocated by `core/tests/run_e2e.py`; a startup
port race with another stack on the host is retried once. About ten minutes. Results land in
`tests/oracle/e2e-results/` (`ORACLE_OUT`, gitignored like the component result dirs): `comparison.txt`, `results.json`, the retained suites'
outputs, `e2e.out`, `startup.out`, `proclogs/`.

## Which suite produced which baseline

| Baseline | Reference suite | Where recorded | Oracle copy |
| --- | --- | --- | --- |
| 72/72 | `dual-mode/tests/api-test.q` | `docs/validation.md`, `app/e2e-results-2026-10-12/REPORT.md` §4 | `api-test.q` |
| 19/19 | `dual-mode/tests/ingest-test.q` | REPORT.md §4 (smoke runner and e2e stack) | `ingest-test.q` |
| ALL PASS | `dual-mode/tests/qsql-security-test.q` (standalone) | `docs/validation.md`, REPORT.md §4 | `qsql-security-test.q` |
| 140/147 | `tests/run_e2e.py` (extended e2e, real MiniLM embeddings) | REPORT.md §4–5, `e2e-run3.log` | `e2e_oracle.py` (+ `oracle-suite.q` wrapper, `client.q`) |

The seven baseline failures are the recorded defects, not environment skips in the strict
sense: D6 `grep -P` on macOS, D3 `api-cmp.q` never loaded, D7 lenient REST date parsing, D4 the
stale `rest-test.q` (4 of its 13 cases), D1 the QR phantom in-flight count (two checks), and D2
the q-SQL allowlist rejecting a single-column `exec` (one MCP suite case). Tick-X claims fixes
for D1–D7 (IMPLEMENTATION.md "Known defects"), so the oracle is expected to pass these.

## How it runs

`run_oracle.py` runs the standalone security suite, then drives `core/tests/run_e2e.py` with the
component list, `-m 2`, `--port QR_PORT REST_PORT INGEST_PORT [IDB_PORT WDB_PORT] [MCP_PORT]`,
`--port-range 12`, the reference e2e stack's settings (`QUERY_TIMEOUT=3`, `REQ_TIMEOUT=6`,
`MAX_QUEUE_DEPTH=2`, `VECTOR_HDB_COUNT=2`, MiniLM 384d CS, tokenize-on-write) and
`--suite tests/oracle/oracle-suite.q`. The wrapper suite starts `e2e_oracle.py` against the running
stack and relays its `PASS`/`FAIL`/`SKIP` lines; the Python runs the retained `api-test.q`,
`rest-test.q` and `ingest-test.q` copies in its Phase 5, exactly where the reference harness ran
them, and writes `results.json`. The driver then prints the comparison table.

A `SKIP` is a reference check that has no subject on Tick-X. Each carries a classification:
`deliberate` (a documented design change: ARCHITECTURE §9.2 schema normalisation, §9.3 `all`,
the gpu component), `environment` (not attached / not available here), or `gap` (something the
plan promised that is not shipped; none remain). Skips are reported, never counted as passes.

## Edits, file by file

### `qsql-security-test.q` (checks unchanged)

- Loads `components/query-api/src/api.q` via `RA_HOME` instead of `dual-mode/src/api.q`.
- Adds the stubs the Tick-X `api.q` reads at load: `.kxgw.targets`, `.kxgw.tiers`,
  `.catalog.partitioned/placement/allowed`, `.api.schema` + `.api.i.refreshCols[]` (the D2 fix
  resolves bare column names from the schema).

### `api-test.q`

- Table and columns (§9.2): `` `trade `` → `` `energy ``; `` `time`notional `` → `` `time`consumption ``;
  `price`/`notional` aggregates → `consumption`; `` `sym`tradeDate `` → `` `sym`timeWindow ``;
  syms `AAPL`/`MSFT`/`GOOG` → `BLOWER78_1/2/3`.
- `` `both `` → `` `all `` (§9.3): the `` `both `` expectation compared keys to `` `rdb`hdb ``; the oracle
  compares to `.kxgw.tiers[]` as the architecture prescribes. The raw fan-out used the positional
  2-list form, which no longer exists; it sends a `tier!query` dictionary covering every tier.
- `apiEmits` drops `` `searchVecGpu `` (registered by the gpu component only) and reads `` `all ``.
- "searchVec: missing table", "searchVec: missing index", "searchTokens: missing table" follow
  `SEARCH_PARAM_MODE` (`components/dual-mode/component.env`, read by `gw-ext.q`, queried from the
  GW as `.api.searchParamMode`): under `strict` they expect the reference's rejection and exact
  message; under `permissive` (the default) they assert the default resolution instead — a
  successful search envelope for the vectors role / `hnsw0` (a `dims?1f` probe, `EMBED_DIMS` or
  384) and a result table for BM25. The `run` helper accepts a predicate as `expected` for these.
  Run the oracle with `SEARCH_PARAM_MODE=strict` in the stack env to take the reference's path.
- `SKIP` (gpu component not attached): "allowlist: searchVecGpu reaches QR, not rejected at the GW".
- Adds a `Skip:` line to the summary. 71 of the 72 checks run.
- Error contract (2026-11-16): the Tick-X entry points **return** a validation failure as
  `` `error`msg!(text;"") `` and never signal, where the reference signalled a string. The `run`
  helper's trap now records a signal under `` `signalled ``, which the `` `error `` expectation
  does not accept, so every rejection case passes only when the dictionary arrives;
  `isMissing` reads the text from `` `error `` (not `` `msg ``); "cast: invalid literal" calls the
  helper `.api.i.castScalar` directly, which still signals by design, so it expects the signal
  through a predicate.

### `rest-test.q`

- `/trade/*` → `/energy/*`; the meta check looks for `consumption` instead of `source`; the
  `?client=Apollo%20Capital` narrowing filter becomes `?s=BLOWER78_1` (energy has no client
  column; the check is that a filter narrows); the warm-up and concurrency calls use `/energy/rdb`.
- `/content/meta` ×2 and `/content/hdb` run against `samples/analytics/content-analytics.q`
  (registered when dual-mode is attached). `SKIP` (deliberate): the two `/content/rdb` cases —
  that route exists in neither design (they were two of the reference's D4 stale-route
  failures) and content is hdb-only by catalog placement.
- 10 cases run, 2 skipped (the reference recorded its own total as 13).

### `ingest-test.q`, `client.q`

Unchanged apart from the usage comment (ports come from the harness).

### `e2e_oracle.py` (port of `tests/run_e2e.py`)

Structure, phase order and check names are the reference's. Edits:

- Error contract (2026-11-16): `safe` tags a signal (`` `signalled ``) and `isRej` asserts the
  dictionary an `.api.*` entry point returns for a validation failure, with the exact text
  (placement on `.api.query` / `.api.qsql` / `.api.compareWindows`, the date rule, `delete`
  rejected, BM25 on a non-vector table, a missing vector, `.api.meta (::)`, and `limit` as an
  unknown `.api.query` key — the streaming check no longer passes `limit`, which Tick-X rejects
  rather than ignores).

- **Stack lifecycle.** The reference's `Stack` class started every process itself; here the stack
  is already up (started by `startup.sh` through the core harness), so process control goes
  through the Tick-X lifecycle: kills by pid found from `-p <port> ... -procName <name>` (never
  by name alone — other stacks share this user), relaunches with `core/scripts/restart.sh`.
  Ports and directories come from the harness environment.
- **Fixtures.** `gen-sample-data.q` (trade/content/annotations generator) is not part of Tick-X:
  energy rows (30 per date, three blower syms) are written by the script and the content rows are
  the DUKES PDF chunks from `chunk-pdf.py`, split over the two dates. Loads go through
  `batch-load.sh -e <env> --skip-reload` and `enrich.sh --reuse-embeddings --skip-reload`
  (they compose the catalog/schema environment the loaders need), then one `reload-hdb.sh`
  (writer first) makes the partitions visible — the reference loaded before starting the stack.
  `embed_text.py` is called directly, as in the reference.
- **Schema normalisation (§9.2).** `trade` → `energy` and `price`/`notional` → `consumption`
  everywhere (counts, aggregation, `compareWindows` columns `consumption_cur/_prior/d_consumption`,
  REST routes `/energy/*`, `?s=BLOWER78_1`). `SKIP` (deliberate): the annotations generator/load/REST
  checks (5) and the three `-symCol` checks that derived `sym` from `trade.source` and checked
  null-filled `trade.currency` (energy has no second symbol column).
- **Corpus.** The reference's synthetic "cooling system temperature" / "scheduled maintenance"
  records become two DUKES chunks: the HNSW and BM25 "top hit is the X record" checks query with
  the chunk's own text and expect that chunk back. The ingest phase's fan document is unchanged
  (it is inserted through INGEST, not generated).
- **`both` → `all` (§9.3).** The fan-out check expects a dictionary keyed by `.kxgw.tiers[]`.
- **Worker capabilities.** `WORKERS` carries a `caps` list, not `vectorCapable`/`cuvsCapable`
  columns: `all exec vectorCapable from w` becomes `all {`vectorCapable in x} each exec caps from w`.
- **GPU.** `cagra0 ... fails cleanly` accepts the HDB's `success=0b` envelope as the clean
  failure (the reference's GW retargeted `cagra0` to `searchVecGpu` and the QR answered); `SKIP`
  (deliberate) for "cagra0 error names the missing GPU capability" — the GPU index belongs to the
  gpu component, which is not attached.
- **Strings.** `batch-load.sh` with a missing env file: the launcher says "Config file not found"
  (reference: "Env file not found"); the check accepts either. `-T` re-arm compares to
  `QUERY_TIMEOUT` (one value for every HDB in Tick-X; the reference gave HDB_0 `-T 10`).
- **REST content routes.** `/content/hdb` and `/content/meta` are checked as in the reference
  (row count of the D1 partition is the chunk count, `content` column in the meta).
- **MCP.** Runs only with `--with-mcp` (the mcp component's hooks start the server; the reference
  started it by hand). Search probes ask about renewable electricity (DUKES) instead of cooling;
  the TOON restart goes through `mcp.sh restart` with an env copy setting `MCP_TOON_OUTPUT=1`;
  the canned-suite filter is `on rdb` (Tick-X cases are named after energy). `SKIP` (deliberate):
  the two raw-TOON assertions — the Tick-X `test_client.py` parses TOON back into the JSON shape
  (`_extract_json` → `_parse_toon`), so the raw text is not observable through it and the
  "validators are NOT TOON-aware" defect the reference recorded is fixed (the suite passes under
  TOON; the run prints both outcomes as DETAIL lines). Without `--with-mcp` the 11 MCP checks are
  `SKIP` (environment).

## Composition note

With `intraday-writedown` and `query-scaling` attached together the intraday hooks give every
QP worker `-idbPort`, so the IDB is a third peer of each worker and `all` through the router
is keyed `` `rdb`hdb`idb `` like `.kxgw.tiers[]` on the GW. The oracle runs the task's
five-component list by default and `--no-intraday` reproduces the reference's own shape; the
comparison table says which was used.
