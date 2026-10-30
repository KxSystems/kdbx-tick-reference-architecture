# Review of components/doc-ingest, gpu, mcp, deploy — 2026-10-29

Scope: independent correctness review of the four Phase 8/9 components, reconciled afterwards
with `reports/2026-10-28-phase8-9.md`, plus fixes. Everything edited is inside the four component
directories (and their `arch/fragment.drawio`); core/, config/, samples/, the other components,
IMPLEMENTATION.md/ARCHITECTURE.md/reports/ and memory were not touched. The reference repo and
bmo-ai were read-only. No q or MCP process of mine is left running (the two stacks under
`/var/folders/.../core-e2e-cejdw_i1` belong to the regression agent and were left alone).

## Findings, ranked by severity

### High

1. **deploy `docker/entrypoints/run-proc.sh:26,36-37` — every non-trivial compose stack died
   before exec'ing q.** The script runs under `set -euo pipefail`; `ra_call` returns 1 when a
   component simply lacks a hook, and `extra="$extra $(ra_call "$c" core_args "$name")"` makes the
   assignment take that status. query-api/batch-ingest/doc-ingest/mcp define no `core_args`, most
   define no `core_env`, so with the default `RA_STACK=query-api,batch-ingest` every q container
   exited silently (reproduced with a fake `q`: no output, no exec). **Fixed**: `|| true` on the
   `env`, `core_args` and `core_env` calls; `core_args` of an unknown process and a component
   without `start_one` now print why and exit 1. Re-smoked with the fake q over four stacks and
   with a real q HDB (`RA_STACK=query-api,batch-ingest`, port 47012: q was pid 1 of the exec,
   answered IPC, killed). Same class as the coordinator's report.

2. **mcp `scripts/mcp.sh:67` — server env passed as a word list.** `exec env $(server_env | tr
   '\n' ' ') nohup …` word-splits values: `EMBED_QUERY_PREFIX="query: "` (any asymmetric model) or
   a server name with a space makes `env` treat the rest of the value as the command to run, so
   the server never starts. **Fixed**: `server_env` now `export`s inside the launch subshell;
   `exec nohup mcp-server` inherits it. Also: `is_running` verifies the pid is this checkout's
   `mcp-server` (pid reuse), `stop` no longer `kill -9`s an already-dead pid, and a hand-run
   `mcp.sh status|stop` without `-e` reads `ENV_FILE` from the topology record so it sees the
   stack's ports instead of the defaults.

3. **deploy Helm overlays `values-gpu-shared.yaml`, `values-cuvs-test.yaml`, `values-gpu-mcp.yaml`
   were still the reference chart's.** They set `realtime.enabled`, `cuvs.enabled: true`,
   `mcp.enabled: true`, `cuvs.image.repository: dual-mode-gpu` and never touched
   `components.*.enabled`, so under the new gates they rendered **no** GPU HDB, no MCP, no
   triplets — a silent no-op (`helm template … -f values-cuvs-test.yaml | grep -c cuvsServe` was 0).
   **Fixed** with the sub-switch decision below: each overlay now enables the components it is
   about (`components.{queryApi,batchIngest,queryScaling,dualMode,gpu,mcp}.enabled`), paths and
   image names re-pointed, `values-eks.yaml`/`values-prod.yaml` headers and the stale
   `dual-mode-ca` issuer / `containerization/` paths corrected (`values-eks` keeps the `dual-mode*`
   ECR names because `aws/ecr.tf` — unchanged by instruction — creates those; commented).

### Medium

4. **Helm sub-switches `cuvs.enabled` / `ingest.enabled` / `mcp.enabled` (report doubt).**
   Decision: removed. `components.<name>.enabled` is the one switch per component ("exactly the
   `startup.sh -c` list"); a second `enabled` that defaults true under the gate is redundant, and
   defaulting it true while overlays set it independently is exactly what produced finding 3.
   Kept the `enabled` keys that are optional pieces *within* a component (`restGw`, `enrichJob`,
   `batchLoad`, `ingestCron`, probes/gpu/autoscaling). Edited `values.yaml` (header + the three
   blocks), `templates/{ingest,edge,autoscaling,observability,query,core}.yaml`, `NOTES.txt`,
   `README.md`; `helm lint` 0 failed; `helm template` OK for defaults, every overlay, eks+prod and
   with every gate on (53 objects, `-cuvsServe 1` rendered, ingest Service/Deployment and mcp
   present).

5. **gpu `src/hdb-gpu-ext.q:357-364` (`.hdb.hooks.afterLoad[`gpuCagra]`) — the writer never
   loaded an artifact it did not have resident.** The writer branch only rebuilt when the artifact
   was absent; if its startup load had failed (torn pair, transient CUDA error) or the artifact
   appeared later, it stayed `cuvsCapable=0b` until restart, while readers had a load path.
   **Fixed**: build-if-absent for the writer, then load-if-exists-and-not-loaded for everyone.
   Compared against hdb-cuvs.q otherwise: gates, capability, search envelope, dup-collapse, `.maps`
   sidecar, sentinel-row filtering, trapped init, normalisation assertion — all carried; the
   `dupCount`/posting-list trimming moved from the reference's qp.q projection into dual-mode's
   `.hdb.search` with identical semantics (`vectorIDs`/`dates` dropped unless `includeDuplicates`,
   `dupCount` kept); the non-writer "unavailable until restart" of the reference became a retry
   timer (improvement, kept). Verified on macOS only (no kx.cuvs): the extension loads behind the
   gates and degrades with the documented message.

6. **doc-ingest `src/ingest.q` — GW handle leak on a failed call.** `.rag.search` and
   `.ingest.gwq` set `.ingest.gwH:0Ni` on error without `hclose`; a remote error (the common case:
   a `'type` from the GW) leaves the socket open, one descriptor per failure, forever (same in the
   reference). **Fixed** with `.ingest.dropGw` (hclose + null). Also `.ingest.i.refreshOne` now
   restores the HDB's `-T` on the failure path too (it previously relied on the HDB's `.hooks.pc`
   restoring when the handle closed — correct but one hop more fragile).
   Reviewed and left as is: `-T` disarm protocol (disarm → refresh → restore over one handle;
   HDB restores on disconnect), writer detection via `.hdb.capability`vectorWriter` (core
   returns 0b for unknown names so a non-dual-mode HDB is a reader), content-before-vectors
   ordering, the `exec name from` keyed-table fix, vectorID kept as the caller's string (the
   reference's `(texts;texts)` tuple collapsed to one list — no positional rewrite exists any
   more, which is the safe outcome), `date in dts` first in the partitioned where clause.

7. **deploy `k8s/populate-data.sh` still targeted the reference chart.** Namespace `dual-mode`,
   `/opt/dual-mode/app/hdb`, `dual-mode/utils/reload-hdb-helper.q`, `REALTIME_ENABLED`, the
   nemotron model, `containerization/` paths. **Rewritten** for this chart: `hdb-0` (always,
   5012) + `hdb-replica-0..N-1` (5041) under `QUERY_SCALING=1`/`TRIPLET_COUNT`, writer = core HDB
   or `hdb-replica-0`, `components/batch-ingest/utils/reload-hdb-helper.q`, HF cache derived from
   `EMBED_MODEL`, `KDBX_NS` default `kdbx-tick`, failures propagate.

8. **deploy compose `query` profile hardcodes two triplets (report doubt).** Compose cannot loop,
   so documented rather than parameterised: a "Worker count" block in `docker-compose.yaml`, the
   same note in `sample_env` and the README (RA_SCALE must equal the triplets defined; copy the
   `*_1` blocks for a third; `RELOAD_WRITER_PORT=5041` with `query`+dual-mode). The gpu overlay's
   `hdb_0` block stays commented as the report left it (documented).

### Low

9. deploy `entrypoints/reload-ports.sh:17,31` header said the writer default is 5041 while the
   code defaults 5012 — comment corrected (5012 core HDB; 5041 with the `query` profile).
10. deploy `k8s/argocd/application.yaml` name/namespace `dual-mode*` → `kdbx-tick*`; Grafana
    dashboard file renamed `kdbx-tick-overview.json` (the report claimed it already was; the
    template globs `dashboards/*.json`), two stale descriptions in it fixed.
11. gpu `README.md:35` advertised `.gpu.xtx`/`.gpu.lj`, which do not exist in kx.gpu 2.x —
    corrected to the API `gpu-benchmark.q` now uses; added the L4 proof (51/51, 1 SKIP, aj 21x,
    sort 5.6x, VWAP 2.5x) and the macOS expectation (50/50, 2 SKIPs). I did not touch
    `tests/gpu-benchmark.q` or `tests/e2e-test.q` (the Linux agent's edits were kept).
12. mcp `kdb-x-mcp-server`: ruff default rules (F, E4/E7/E9) now clean — 19 unused imports /
    placeholder-less f-strings removed, three `__init__.py` imports pruned by hand, the seven
    deliberate post-`load_dotenv()` imports in `server.py` marked `# noqa: E402` (they must stay
    after it: pykx reads the TLS env at import). Package re-imported OK; harness green.
13. Diagrams: `gpu/arch/fragment.drawio` — GPU box moved right-below the HDB (clears the GW query
    label), the artifact cylinder folded into its label (it collided with the query-scaling
    callback edge), edge label dropped; `doc-ingest/arch/fragment.drawio` — INGEST and the RAG
    cloud moved to the free zone right of the QR / below the QP stack, edges routed up the
    x=990/1010 corridor with labels on the vertical segments. `./arch/compose.sh --all 2` rerun;
    composed, gpu and doc-ingest PNGs inspected — no overlapping labels remain.

### Reviewed and found correct (no change)

- Hook names: every function in the four `hooks.sh` is `comp_<name>_<hook>` or a
  `comp_<name>_i_*` helper (the convention query-scaling/dual-mode already use; the unit test
  enforces the prefix). Env fragments all `${X:-default}` (`${X-}` where empty is meaningful).
- Ports: INGEST 5020 avoids query-scaling's 5018/5019; MCP 8000; intraday 5015/5017; triplets
  from 5040 — no collisions across components.
- No extension file redefines a core or dual-mode function: gpu attaches through
  `.hdb.searchBackends`, `.hdb.indexSources`, `.hdb.capabilities`, `.hdb.hooks.afterLoad`,
  `.api.validateSearchParams`, `.api.searchTargetFor`, `.kxgw.addTarget`, `.qr.targetRequires`,
  `.qp.handlers` — the last two confirmed present in query-scaling's qr.q/qp.q and the QP
  forwards `.hdb.capabilityFlags[]` so `cuvsCapable` reaches the router.
- mcp degradation: `server.py` probes `.api.searchVec` once, `REQUIRES_SEARCH` modules are
  skipped, `/ready` drops the embedder requirement, `kdbx_schemas.py` guards `.catalog.roles`;
  `both` is gone everywhere except a deliberate negative test case; `HDB_TARGETS={"hdb","all"}`.
- mcp.sh descriptor-leak fix (subshell exec with all three descriptors redirected) is sound.
- `-ext` lists travel as `RA_EXT_<PROC>` env, so run-proc.sh's `exec env … q` carries them.

## Reconciliation with reports/2026-10-28-phase8-9.md

Agreed and acted on: the Helm sub-switch doubt (removed, see 4), populate-data.sh (7), compose
triplets (8), diagram crowding (13). Confirmed by inspection, not reproducible here: the CAGRA
path (5) — the column trimming the report worried about is correct. Not in the report: findings
1, 2, 3, 5 (writer load), 6, 9-12. The report's "dashboards renamed" claim was inaccurate (10).

## Files changed (all under components/)

| File | Why |
| --- | --- |
| `deploy/docker/entrypoints/run-proc.sh` | finding 1 |
| `deploy/docker/entrypoints/reload-ports.sh` | 9 (comment) |
| `deploy/docker/docker-compose.yaml`, `deploy/docker/sample_env` | 8 (docs) |
| `deploy/k8s/helm/kdbx-tick/values.yaml`, `templates/{ingest,edge,autoscaling,observability,query,core}.yaml`, `templates/NOTES.txt` | 4 |
| `deploy/k8s/helm/kdbx-tick/values-{gpu-mcp,gpu-shared,cuvs-test,prod,eks}.yaml` | 3, 4 |
| `deploy/k8s/helm/kdbx-tick/dashboards/kdbx-tick-overview.json` (renamed from dual-mode-overview.json) | 10 |
| `deploy/k8s/populate-data.sh` | 7 |
| `deploy/k8s/argocd/application.yaml` | 10 |
| `deploy/README.md` | 4, 7, 8 |
| `mcp/scripts/mcp.sh` | 2 |
| `mcp/kdb-x-mcp-server/src/mcp_server/{server.py,tools/__init__.py,prompts/__init__.py,resources/__init__.py,…}`, `mcp-tests/{stress,test_client}.py` | 12 (ruff) |
| `doc-ingest/src/ingest.q` | 6 |
| `doc-ingest/arch/fragment.drawio` | 13 |
| `gpu/src/hdb-gpu-ext.q` | 5 |
| `gpu/arch/fragment.drawio` | 13 |
| `gpu/README.md` | 11 |
| `arch/*.drawio(.png)` | regenerated by `arch/compose.sh --all 2` (outputs, not sources) |

## Verification after the changes (macOS, q at ~/.kx/bin)

| Check | Result |
| --- | --- |
| `python3 components/doc-ingest/tests/run_e2e.py` | **69/69** (tokenizer via dual-mode venv) |
| `python3 components/gpu/tests/run_e2e.py` | **50/50**, 2 SKIPs (CAGRA, cpu-vs-gpu — no kx.cuvs/kx.gpu here) |
| `python3 components/mcp/tests/run_e2e.py --with-dual-mode` | **51/51** (search tools registered, real MiniLM corpus, mcp.sh restart + status checks pass with the rewritten start/is_running) |
| `python3 components/mcp/tests/run_e2e.py` | **45/45** (search tools absent without dual-mode) |
| `python3 -m unittest discover -s tests` | 8/8 OK |
| `helm lint components/deploy/k8s/helm/kdbx-tick` | 0 failed |
| `helm template` defaults / eks / gpu-mcp / gpu-shared / cuvs-test / prod(+bucket) / eks+prod / all gates on | all OK |
| `docker compose … config` core + intraday/query/batch/enrich/ingest/mcp + gpu overlay | all rc=0 |
| `./scripts/gen-docs-symlinks.sh && /tmp/mkdocs-venv/bin/mkdocs build --strict` | passes |
| `run-proc.sh` dry runs (fake q, 4 stacks × 6 processes) + real-q HDB smoke | exec reached in every valid case |
| `uvx ruff check --isolated --select F,E4,E7,E9` on the MCP server | all checks passed |
| `bash -n` every edited script; both edited q files loaded in a real q (INGEST ready; HDB + dual-mode + gpu ext initialised) | clean |

## Defects outside my allowed directories (not changed)

- `core/scripts/lib/launch.sh` `launch_q`: `env $penv q …` word-splits the `comp_<n>_core_env`
  output, so a hook value containing a space (an `LD_LIBRARY_PATH` with a space, say) would break
  the launch — same class as finding 2. Today's only producer (gpu) emits space-free words;
  worth a note in the header contract ("values must not contain whitespace").
- `components/deploy/aws/ecr.tf` creates repositories `dual-mode` and `dual-mode-mcp` (and no
  gpu/ingest/enrich repos); the chart's images are `kdbx-tick*`. Terraform was "unchanged" by
  instruction, so `values-eks.yaml` keeps the `dual-mode*` ECR names and says so — rename both
  together when Terraform is next touched.
- `components/dual-mode/component.env` documents `EMBED_QUERY_PREFIX` as e.g. `"query: "` — with
  the mcp.sh fix that value now works; before it would have broken the MCP start.
- No defect found in `core/src/hdb.q` / `gw.q` hook points or in dual-mode's `hdb-ext.q`
  `.hdb.search` / `gw-ext.q` for the review focus items.

## Part 2 — Terraform ECR repositories (coordinator follow-up)

`components/deploy/aws/ecr.tf` created only the reference's `dual-mode` and `dual-mode-mcp`
repositories while the deploy component builds five `kdbx-tick*` images.

Files changed:
- `components/deploy/aws/variables.tf` — new `variable "ecr_images"` (list(string)), default
  `["kdbx-tick", "kdbx-tick-gpu", "kdbx-tick-ingest", "kdbx-tick-enrich", "kdbx-tick-mcp"]`,
  i.e. one per `docker/{core,gpu,ingest,enrich,mcp}.Dockerfile` and matching the chart's
  `image.repository` defaults.
- `components/deploy/aws/ecr.tf` — `for_each = toset(var.ecr_images)` (the hardcoded local list
  is gone); `IMMUTABLE` tags, scan-on-push, AES256 encryption, `local.tags` and the lifecycle
  policy (untagged 7 days, keep 20 tagged) kept exactly as before and applied to every repo.
- `components/deploy/aws/outputs.tf` — `ecr_repository_urls` description now names the five
  chart keys it feeds (`image`, `cuvs.image`, `ingest.image`, `enrichJob.image`, `mcpImage`).
- `components/deploy/aws/terraform.tfvars.example` — documented `ecr_images` override.
- `components/deploy/k8s/helm/kdbx-tick/values-eks.yaml` — all five repositories now
  `…amazonaws.com/kdbx-tick{,-gpu,-ingest,-enrich,-mcp}`; the "keeps dual-mode names" comment
  replaced by a pointer to `var.ecr_images` / the `ecr_repository_urls` output.

Checks:
- `terraform`/`tofu` are not installed locally, so `terraform fmt -check` / `init -backend=false`
  / `validate` could not run. Instead every `aws/*.tf` was parsed with python-hcl2 (all parse),
  `ecr.tf` resolves to exactly the two resources, `var.ecr_images` is declared once,
  `local.tags` exists in `main.tf`, and the only cross-file reference to the ECR resource
  (`outputs.tf` `for k, r in aws_ecr_repository.this`) is unchanged and still valid for a
  `for_each` set keyed by name. Alignment follows `terraform fmt` conventions by hand.
- `helm lint` 0 failed; `helm template -f values-eks.yaml` renders (12 ECR image refs, the core
  image `…/kdbx-tick:1.0.0`; gpu/ingest/enrich/mcp refs appear when their components are
  enabled) and `-f values-eks.yaml -f values-prod.yaml --set ingestCron.source.bucket=b` renders.

Left as is (noted): `var.project` still defaults to `dual-mode` (it prefixes every AWS resource
name and the licence secret path `dual-mode/k4-license`; renaming it is a resource-recreating
change for an existing stack, out of this follow-up's scope), and `values-eks.yaml`'s ingress
hosts `rest.dual-mode.internal` / `mcp.dual-mode.internal` follow that project name.
