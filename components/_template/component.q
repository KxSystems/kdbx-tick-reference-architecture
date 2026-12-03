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
//   writers     writer roles the component brings: the roles of its processes that write HDB
//               partitions (`wdb, `ingest, `batch); `symbol$() for none
//   owns        the tables those roles own, as <role>.<selector> symbols; `symbol$() for none.
//               A selector is persisted (the streamed and partitioned tables), rest (every
//               partitioned table no other claim covers), a key of .catalog.roles (that role's
//               table) or a table name. Every role here is listed in writers. persisted and rest
//               restate the core defaults' selectors; any other claim (and persisted for a role
//               other than rdb) is made at run time by src/catalog-ext.q, an early extension
//               (ra_add_ext ALL in scripts/hooks.sh) holding one
//               .catalog.claim[`<role>; `<selector>; `$"<name>"]; per entry. Each partitioned table
//               has exactly one owning role: two roles claiming one table stops every process at
//               start-up (core/utils/catalog.q), and a role never writes a table it does not own
//               (core/utils/part.q)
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
.comp.writers:`symbol$();
.comp.owns:`symbol$();
