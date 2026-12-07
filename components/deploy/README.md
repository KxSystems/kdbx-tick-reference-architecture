# Deployment templates

Dockerfiles, a Compose stack with one profile per component, a Helm chart whose blocks are
gated by `components.<name>.enabled`, and AWS Terraform — the packaging of the core and its
components, grouped by the component each piece packages. This is a packaging layer, not a
runtime component: it adds no process, extends nothing and is excluded from `startup.sh -c all`.

## Value to the system

The lifecycle scripts run the stack on one host. This layer carries the same stack into
containers and clusters without re-describing it: the Compose containers run
`run-proc.sh <PROC>`, which reuses the lifecycle library and every component's `hooks.sh`
(`RA_STACK` is the attached-component list, exactly `startup.sh -c`), so a container gets the
arguments its bare-metal twin gets; the Helm chart expresses the same list as
`components.<name>.enabled` gates and derives the `-ext` files, tiers, index flags and GPU
designation from them (`templates/_helpers.tpl`: `kdbx-tick.extArgs`, `extAllEnv`,
`schemaDir`, `checkDeps`). Dependency mistakes fail the render (`components.gpu requires
components.dualMode`, ...). The gate is the only switch: the `cuvs`, `ingest` and `mcp` blocks
are that component's settings and carry no second `enabled` (the reference chart's
`cuvs.enabled` / `ingest.enabled` are gone); the `enabled` keys that remain (`restGw`,
`enrichJob`, `batchLoad`, `ingestCron`, probes/gpu/autoscaling) are optional pieces within a
component. Cost: images to build (the KDB-X tarballs are operator-supplied,
never committed), a licence to mount, and cluster storage decisions (`storage.mode`).

## What it adds

| Piece | Where | Packages |
|---|---|---|
| `docker/core.Dockerfile` | one q image for every core and component q process (`run-proc.sh`) | core, intraday-writedown, query-scaling, query-api, batch-ingest, dual-mode |
| `docker/gpu.Dockerfile` | CUDA base + `kx.gpu` + `kx.cuvs` + libcuvs (three tarballs) | gpu |
| `docker/ingest.Dockerfile` | q + pykx + transformers (tokenize on write) | doc-ingest |
| `docker/enrich.Dockerfile` | q + the embedding stack, `enrich-entrypoint.sh` | dual-mode enrichment job |
| `docker/mcp.Dockerfile` | the Python MCP server | mcp |
| `docker/docker-compose.yaml` | core services + profiles `intraday`, `query`, `batch`, `enrich`, `ingest`, `mcp`; `docker-compose.gpu.yaml` is the gpu overlay (it changes an existing service's image and device, which a profile cannot) | all |
| `k8s/helm/kdbx-tick/` | chart: `core.yaml` always; `intraday.yaml`, `query.yaml`, `ingest.yaml`, `edge.yaml` (rest-gw, mcp), `jobs/`, `cronjobs.yaml`, storage/observability/pdb/autoscaling/networkpolicy/tls/ingress behind the gates; overlays `values-eks/prod/gpu-mcp/gpu-shared/cuvs-test.yaml` | all |
| `k8s/gpu/`, `k8s/argocd/`, `k8s/populate-data.sh` | GPU time-slicing, ArgoCD Application, dev data seeding | gpu, ops |
| `aws/` | Terraform (VPC, EKS, storage, ECR, IAM, observability) — unchanged from the reference | ops |

## How it attaches

Not through runtime hooks: it consumes them. `run-proc.sh` sources `core/scripts/lib/launch.sh`,
resolves `RA_STACK`, runs each component's `env` hook and execs the process in the foreground
with `core_args`/`core_env` applied (so the gpu component's `LD_LIBRARY_PATH`/OMP pinning reach
only the designated HDB). The chart hardcodes one port per role (`kdbx-tick.rolePorts`) and
addresses peers by service DNS (`-tpHost tp.<ns>.svc`, `-hdbHost hdb-0.hdb...`).

```bash
# Compose (Linux host networking); keep RA_STACK and the profiles consistent
cp components/deploy/docker/sample_env components/deploy/docker/.env
docker compose --env-file components/deploy/docker/.env -f components/deploy/docker/docker-compose.yaml --profile query --profile mcp config
# Helm
helm lint components/deploy/k8s/helm/kdbx-tick
helm template t components/deploy/k8s/helm/kdbx-tick --set components.queryScaling.enabled=true,components.dualMode.enabled=true
```

## Mechanics

Images copy the repository layout under `/opt/ra` (`core/`, `components/`, `config/`,
`samples/{schemas,analytics,enrichments,env,data/fh-analytics}`) and set `RA_HOME=/opt/ra`,
`LOG_FILE=0 LOG_STDOUT=1`. The KDB-X distribution is supplied as `docker/kdb-x.tgz` (slim: no
`gpu.li64.so`, no `mod/kx/cuvs`, no licence); the GPU image adds `kdb-x-gpu.tgz` and
`kdb-x-cuvs.tgz` (see `components/gpu/README.md`, "Packaging the GPU stack"). The licence is
mounted at `/opt/kx/k4.lic` at run time. In the chart, `values-prod.yaml` renders only with
`--set ingestCron.source.bucket=<bucket>` (deliberately empty: it is Terraform's output).

## Composed with

Every component: the gates are the composition. `components.dualMode` appends the dual-mode
schemas to `SCHEMA_DIR`, flags the index writer, and enables `enrichJob`/`ingestCron.enrich`;
`components.queryScaling` renders the triplets, the router and the REST adapters and moves the
index writer to `hdb-replica-0`; `components.gpu` swaps the designated HDB's image and reserves
the device; `components.intradayWritedown` adds the IDB and WDB StatefulSets, the shared
`IDB_DIR` volume and switches the core RDB to `-role query` (the WDB is the only saver).

## Trade-offs

- `docker compose config`, `helm lint` and `helm template` are what this layer is validated
  with; no cluster apply was performed (out of scope), so probe timings and storage classes
  are starting points.
- Compose profiles cannot alter another service, so the gpu overlay must be passed explicitly
  and `RA_STACK` must include every attached component by hand.
- Compose cannot loop either: the `query` profile writes out two worker triplets and `RA_SCALE`
  (default 2) must equal the number defined — copy the `rdb_1/hdb_1/qp_1` blocks for a third
  (the hooks derive the ports from the index). With `query` + dual-mode the index writer is
  `hdb_0` (5041): set `RELOAD_WRITER_PORT=5041` for the batch/enrich jobs.
- `k8s/populate-data.sh` seeds a hostPath dev cluster; its pod list is configuration
  (`QUERY_SCALING`, `TRIPLET_COUNT`, `KDBX_NS`) and must match the release's values.
- The flat k8s manifests of the reference were not carried: `helm template` produces them.
- The launcher's start order is not applied. `run-proc.sh` starts one process per container
  and Compose orders by `depends_on` alone (`fh` depends on `tp`), so the two waits
  `startup.sh` makes when `REALTIME_PERSIST=0` (the WDB registered, then the RDB subscribed,
  before the feed) do not happen. Without a TP log the feed's first rows can miss the RDB or
  the WDB. With a TP log they are replayed.
- With intraday-writedown, the WDB keeps its saver lease under the HDB volume
  (`<HDB_DIR>/lease$/`). A container has its own pid namespace, so a new WDB container never
  judges the old one by its pid. It takes over at once when the old WDB exited on SIGTERM
  (`docker stop`, a pod deletion: q is pid 1 and releases the lease) or when the TP has not
  restarted. If the WDB was killed and the TP restarted too, the new WDB waits 30 s, or 30
  minutes when the old one was merging; `.wdb.breakLease[]` on it skips the wait (see
  `components/intraday-writedown/README.md`, "One saver"). If the old WDB container is still
  running and cannot reach the restarted TP, the new one waits for as long as it runs: stop
  the old container, or run `.wdb.breakLease[]` on the new one.
- The lease needs hard links on the HDB volume. A volume backed by SMB or Azure Files has
  none, and the WDB container exits at start with the reason. Use a local disk, a block
  volume or NFS for `HDB_DIR`.

## Testing

The commands below and `tests/test_deploy_chart.py` need only the `docker` and `helm` CLIs:
`docker compose config` does not talk to the daemon, and the chart tests are skipped when
`helm` is not installed. `tests/test_sym_init.py` runs `entrypoints/ensure-sym.sh` as a plain
script. Nothing in the repository builds an image, starts a container or applies the chart:
that needs a running docker daemon, the KDB-X tarballs and a cluster, and was not part of
the core 1.5 verification runs.

```bash
cd components/deploy/docker && for p in "" intraday query batch enrich ingest mcp; do docker compose --env-file sample_env -f docker-compose.yaml ${p:+--profile $p} config >/dev/null && echo "$p ok"; done
docker compose --env-file components/deploy/docker/sample_env -f components/deploy/docker/docker-compose.yaml -f components/deploy/docker/docker-compose.gpu.yaml config >/dev/null
helm lint components/deploy/k8s/helm/kdbx-tick && for v in values-eks values-gpu-mcp values-gpu-shared values-cuvs-test; do helm template t components/deploy/k8s/helm/kdbx-tick -f components/deploy/k8s/helm/kdbx-tick/$v.yaml >/dev/null; done
helm template t components/deploy/k8s/helm/kdbx-tick -f components/deploy/k8s/helm/kdbx-tick/values-prod.yaml --set ingestCron.source.bucket=b >/dev/null
```

## Diagram

The deployment packages the composed stack; see `arch/composed.drawio.png`.
