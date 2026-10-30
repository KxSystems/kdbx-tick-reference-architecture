# Contract versioning and kx.test unit layer — 2026-10-30

Implements reports/2026-10-28-torqx-alignment.md §3.2 and §6 steps 1–2, minus kdbx-modules /
`di.*` / modules.lock / depcheck (decision: only KDB-X-shipped `kx.*` modules may be declared as
dependencies, plus `kx.gpu` / `kx.cuvs` for the gpu component).

Status: IN PROGRESS (checkpointed after every sub-step).

## kx.test availability

`use`kx.test` → `"notfound: kx.test"` on this macOS host (KDB-X 5.0 2026.01.22, modules under
`~/.kx/mod/kx`: ai, datagen, kurl, log, objstor, pq, taq, …; no `test/` dir, no `test.q_`).
The runner therefore implements the §6.2 "standard wrapper" API (`.ut.*`) itself and uses it
when kx.test is absent; kx.test, when installed, is loaded as `.test` and its assertions /
mocks are available to suites. The kx.test-native path is NOT EXECUTED here.

## Step 1 — version the contract

- [x] core/VERSION = 1.0.0
- [x] .ra.coreVersion in core/utils/main.q (after .ra.fatal; fatal if core/VERSION is missing)
- [x] .comp.version:"0.1.0" / .comp.core:"1.0.0" / .comp.modules in all 10 manifests (_template + 9).
  Modules derived by grepping `use`kx.` in runtime sources: dual-mode `kx.ai; gpu `kx.cuvs`kx.gpu;
  query-scaling `kx.rest (rest-gw.q); every other component `symbol$() (core itself loads kx.log, kx.rest)
- [x] tests/test_components.py: +test_contract_version_fields (semver, core major, kx.* only, template included)
  +test_modules_match_sources (every `use`kx.* in src is declared). unittest discover: 8/8 -> 10/10
- [x] launch.sh: ra_core_version / ra_semver_major / ra_is_semver / ra_module_roots / ra_module_present /
  ra_check_component_contract, called from ra_add_component before requires are resolved. RA_SKIP_MODULE_CHECK=1 honoured.
  NOTE: on a host without kx.cuvs/kx.gpu (this mac) `-c gpu` / `-c all` now refuse to start unless RA_SKIP_MODULE_CHECK=1
- [x] docs: components/_template/component.q header, components/README.md 'Contract version', ARCHITECTURE.md §5.1
- [x] negative check (query-api manifest temporarily set to .comp.core:"2.0.0", then reverted — grep confirms "1.0.0"):

```
$ ./core/scripts/startup.sh -c query-api   (with .comp.core:"2.0.0")
Component query-api requires core 2.0.0 (major 2) but this core is 1.0.0 (major 1): contract mismatch, refusing to start
exit code: 1
```
  No q process was started (the check runs in ra_resolve_components, before ra_env_compose).
  Module check on this host: `ra_check_component_contract gpu` -> "Component gpu needs KDB-X module kx.cuvs but
  no cuvs/ directory or cuvs.* file exists under: ~/.kx/mod/kx ~/q/mod/kx ... RA_SKIP_MODULE_CHECK=1 ..." (exit 1);
  passes with RA_SKIP_MODULE_CHECK=1; dual-mode (kx.ai), query-scaling (kx.rest) pass.
- [ ] e2e proofs (core, query-api) — running

## Step 2 — unit layer

- [ ] tests/unit/run-unit.q
- [ ] suites
- [ ] tests/unit/README.md
- [ ] .gitlab-ci.yml

## Files changed

(filled in as work lands)

## Open items

