// components/<name>/component.q — component manifest: pure data, not loadable q. It is read line
// by line by the launcher (sed: ra_manifest_field in core/scripts/lib/launch.sh), by
// tests/test_components.py and by tests/unit/manifests-test.q, so keep one definition per line
// and no expressions. Never `\l` a manifest: a hyphenated name such as `batch-ingest is a bare
// symbol literal that q would parse as `batch minus ingest (M1, decision D1 in
// reports/2026-11-04-unit-findings-requirements.md: the manifests stay data; a q reader
// rewrites `a-b to `$"a-b", as manifests-test.q does).
//
//   name        the directory name
//   requires    other components this one needs (the dependency graph is a tree rooted at core)
//   processes   processes it launches (names as passed to -procName; scaled ones end in _N)
//   overrides   core processes whose behaviour it replaces through -role / reassignment
//   extends     core processes it adds code to through extension files
//   env         variables its component.env defines
//   tiers       GW query tiers it registers (also appended to .catalog.tiers)
//   version     this component's own semver (bump on any change to what it declares or exposes)
//   core        minimum core/VERSION it was built against; the launcher refuses the component
//               when the MAJOR differs from core/VERSION (contract break), minor/patch may lag
//   modules     KDB-X modules it `use`s or loads beyond the core's own (kx.log, kx.rest); only
//               KX-shipped `kx.*` names are allowed (kx.ai, kx.rest, kx.gpu, kx.cuvs, ...), the
//               launcher checks each is installed under $QHOME/mod/kx (RA_SKIP_MODULE_CHECK=1
//               skips that), tests/test_components.py cross-checks them against the sources
.comp.name:`template;
.comp.requires:`symbol$();
.comp.processes:`symbol$();
.comp.overrides:`symbol$();
.comp.extends:`symbol$();
.comp.env:`symbol$();
.comp.tiers:`symbol$();
.comp.version:"0.1.0";
.comp.core:"1.0.0";
.comp.modules:`symbol$();
