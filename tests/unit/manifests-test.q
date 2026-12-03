// tests/unit/manifests-test.q — every components/<name>/component.q manifest, checked from q
// (the launcher reads them with sed and tests/test_components.py checks them from Python; this
// pins the same contract where a q process would read it): the twelve fields, their types, the
// name/directory agreement, requires pointing at real components, overrides/extends naming core
// processes, semver strings, a core major that matches core/VERSION, kx.* module names, and
// every declared env var exported by component.env, and the table-ownership declaration
// (.comp.writers / .comp.owns) with its run-time claim (src/catalog-ext.q, ra_add_ext ALL).
// Run through: q tests/unit/run-unit.q -suite manifests -q
compDir:.ut.home,"/components";
names:string (key hsym `$compDir) except `README.md;
names:names where {not ()~key hsym `$x} each (compDir,"/"),/:names,\:"/component.q";
fields:`name`requires`processes`overrides`extends`env`tiers`version`core`modules`writers`owns;
coreProcs:`TP`RDB`HDB`GW`FH`RTE;
coreMajor:"J"$first "." vs trim first read0 hsym `$.ut.home,"/core/VERSION";
isSemver:{[v] $[not 10h=type v; 0b; not 3=count p:"." vs v; 0b; all (0<count each p) and all each p in\: "0123456789"]};
// Read one manifest the way the launcher does (one `.comp.<field>:<value>;` per line) and
// evaluate each value. M1 (see the report): a hyphenated component name is written as a bare
// symbol literal (`batch-ingest), which q parses as `batch minus ingest — so the files are not
// loadable with \l. The values are rewritten `a-b -> `$"a-b" before evaluation.
fixSyms:{[v]
    if[not "`" in v; :v];
    p:"`" vs v;
    syms:1_p;
    last_:(count[syms]-1)=til count syms;
    (first p),raze {[s;isLast] n:sum mins s in .Q.an,"-."; w:n#s; r:n _ s;
        tok:$["-" in w; "(`$\"",w,"\")"; "`",w];
        tok,$[(0=count r) and not isLast; ","; r]}'[syms; last_]
 };
manifest:{[n]
    ls:trim each read0 hsym `$compDir,"/",n,"/component.q";
    ls:ls where ls like ".comp.*";
    ls:{[l] $[";"=last l; -1_l; l]} each ls;
    k:`${(x?":")#x} each 6_/:ls;
    v:{(1+x?":")_x} each ls;
    k!value each fixSyms each v
 };
// Ownership declaration. An entry of .comp.owns is `<role>.<selector>: split at the first dot.
ownRole:{[o] `$(s?".")#s:string o};
ownSel:{[o] `$(1+s?".")_s:string o};
// The core's own defaults (core/utils/catalog.q): restating one needs no run-time claim; every
// other entry is a level-1 claim the component must make from an early extension.
coreDefaults:`rdb.persisted`batch.rest;
needsClaim:{[owns] $[11h=type owns; owns where not owns in coreDefaults; `symbol$()]};
// Selectors a list of owns entries names for more than one role
dupSel:{[owns] if[not 11h=type owns; :enlist `$"<owns is not a symbol list>"]; o:distinct owns; s:ownSel each o; (`symbol$()),distinct s where 1<sum each s=/:s};
// Roles of owns entries that are not among `writers`
strayRoles:{[owns;writers] if[not all 11h=type each (owns;writers); :enlist `$"<not symbol lists>"]; (`symbol$()),(distinct ownRole each owns) except writers};
isPrefix:{[p;l] p~(count p)#l};
// Lines of a component file with blanks removed ("" list when the file is absent)
squashed:{[n;rel] f:hsym `$compDir,"/",n,"/",rel; $[()~key f; (); {x except " \t"} each read0 f]};
// Does src/catalog-ext.q hold `.catalog.claim[`<role>;`<selector>;...` for this entry?
hasClaim:{[n;o] any isPrefix[".catalog.claim[`",string[ownRole o],";`",string[ownSel o],";"] each squashed[n;"src/catalog-ext.q"]};
// Does hooks.sh add that file as an early extension (every process)?
hasExtAll:{[n] any {isPrefix["ra_add_extALL";x] and 0<count ss[x;"catalog-ext.q"]} each squashed[n;"scripts/hooks.sh"]};
// Variables component.env exports
envExports:{[n]
    f:hsym `$compDir,"/",n,"/component.env";
    if[()~key f; :`symbol$()];
    ls:trim each read0 f;
    ls:ls where ls like "export *";
    `${(x?"=")#x} each 7_/:ls
 };

.ut.feature "discovery";
.ut.true["the template and every real component have a manifest"; {all ("_template";"query-api";"dual-mode";"mcp";"deploy") in names}];
.ut.eq["ten manifests"; {count names}; 10];

check:{[n]
    .ut.feature "components/",n,"/component.q";
    N::n;
    .ut.true["the manifest loads"; {M::manifest N; 99h=type M}];
    .ut.match["defines exactly the twelve contract fields"; {asc key M}; asc fields];
    .ut.type["name is a symbol atom"; {M`name}; -11h];
    $[n~"_template";
        .ut.match["the template's name is `template"; {M`name}; `template];
        .ut.match["name is the directory name"; {M`name}; `$n]];
    .ut.true["requires / processes / overrides / extends / tiers / env / modules are symbols (atom or list)"; {all 11h=abs type each M`requires`processes`overrides`extends`tiers`env`modules}];
    .ut.true["requires name real components"; {all M[`requires] in `$names}];
    .ut.false["a component does not require itself"; {M[`name] in M`requires}];
    .ut.true["overrides name core processes"; {all M[`overrides] in coreProcs}];
    .ut.true["extends name core processes"; {all M[`extends] in coreProcs}];
    .ut.false["a component does not launch a process it also overrides"; {any M[`processes] in M`overrides}];
    .ut.true["version is a semver string"; {isSemver M`version}];
    .ut.true["core is a semver string"; {isSemver M`core}];
    .ut.eq["core major matches core/VERSION"; {"J"$first "." vs M`core}; coreMajor];
    .ut.true["modules are kx.* names"; {all {x like "kx.*"} each string M`modules}];
    .ut.type["writers is a symbol list"; {M`writers}; 11h];
    .ut.type["owns is a symbol list"; {M`owns}; 11h];
    .ut.true["every owns entry is <role>.<selector>, both non-empty"; {$[11h=type M`owns; all {(not null ownRole x) and not null ownSel x} each M`owns; 0b]}];
    .ut.match["every role in owns is one of the component's writers"; {strayRoles[M`owns; M`writers]}; `symbol$()];
    .ut.match["no table selector is claimed for two roles by one manifest"; {dupSel M`owns}; `symbol$()];
    $[count needsClaim M`owns;
        [.ut.match["every claim beyond the core defaults is made by src/catalog-ext.q (.catalog.claim[`role;`selector;...])"; {(`symbol$()),o where not hasClaim[N] each o:needsClaim M`owns}; `symbol$()];
         .ut.true["and hooks.sh loads it in every process (ra_add_ext ALL ...catalog-ext.q)"; {hasExtAll N}]];
        .ut.true["no claim beyond the core defaults: nothing to register at run time"; {1b}]];
    $[count M`env;
        [.ut.true["component.env exists when env vars are declared"; {not ()~key hsym `$compDir,"/",N,"/component.env"}];
         .ut.match["every declared env var is exported by component.env"; {M[`env] except envExports N}; `symbol$()]];
        .ut.match["an empty env list means component.env exports nothing undeclared"; {envExports N}; `symbol$()]];
 };
check each names;

.ut.feature "cross-component";
// M1 (decided: D1 option (a) in reports/2026-11-04-unit-findings-requirements.md): the manifests
// stay sed/Python-readable DATA and the template documents that they are not loadable q — a
// hyphenated name is a bare symbol literal that q parses as a subtraction. The three readers
// (launch.sh's ra_manifest_field, tests/test_components.py, this suite's `manifest`) parse every
// manifest; \l is not one of them, and that is asserted as the documented behaviour, not pinned
// as a gap.
.ut.err["(M1, by decision) a manifest is data, not loadable q: \\l on batch-ingest's signals"; {system"l ",compDir,"/batch-ingest/component.q"}; "ingest"];
.ut.true["(M1) the template says so (not loadable q, never \\l)"; {ls:read0 hsym `$compDir,"/_template/component.q"; (any ls like "*not loadable q*") and any ls like "*Never `\\l` a manifest*"}];
// ra_manifest_field as the launcher runs it (sourced launch.sh), one field of one manifest; the
// field's words come back on system's stdout (a `> file` redirect inside system is not reliable)
sedField:{[n;f]
    r:system"RA_HOME=",.ut.home," bash -c '. \"$RA_HOME/core/scripts/lib/launch.sh\"; ra_manifest_field ",n," ",string[f],"' 2>/dev/null";
    s:$[0=count r; ""; trim first r];
    $[0=count s; `symbol$(); `$" " vs s]};
.ut.match["(M1) the launcher's sed reader agrees with this suite on every manifest's name"; {{(sedField[x;`name]; (),(manifest x)`name)} each names}; {2#enlist (),(manifest x)`name} each names];
.ut.match["(M1) ...and on every manifest's requires"; {{(sedField[x;`requires]; (),(manifest x)`requires)} each names}; {2#enlist (),(manifest x)`requires} each names];
.ut.match["(M1) the hyphen rewrite the suite applies"; {fixSyms "enlist `query-api"}; "enlist (`$\"query-api\")"];
.ut.match["(M1) consecutive symbols are joined with a comma"; {value fixSyms "`query-api`batch-ingest"}; `$("query-api";"batch-ingest")];
.ut.match["(M1) symbol lists without hyphens evaluate unchanged"; {value fixSyms "`IDB`CHAINED_RDB"}; `IDB`CHAINED_RDB];
.ut.match["(M1) `symbol$() survives the rewrite"; {value fixSyms "`symbol$()"}; `symbol$()];
MF:manifest each names;                        / one dict per manifest, in `names` order
mf:{[n] MF names?n};                            / manifest by directory name (string)
.ut.true["names are unique"; {n:{x`name} each MF; count[n]=count distinct n}];
.ut.true["the dependency graph is acyclic (requires resolves in finite steps)"; {
    g:(`$names)!{(),x`requires} each MF;
    walk:{[g;seen;n] if[n in seen; '"cycle at ",string n]; raze (enlist n),.z.s[g;seen,n] each g n};
    .[{[g;walk] walk[g;`symbol$()] each key g; 1b}; (g;walk); {0b}]}];
.ut.true["a cycle would be detected (self-check of the walk)"; {
    g:`a`b!(enlist `b;enlist `a);
    walk:{[g;seen;n] if[n in seen; '"cycle at ",string n]; raze (enlist n),.z.s[g;seen,n] each g n};
    `cycle~.[{[g;walk] walk[g;`symbol$()] each key g; 1b}; (g;walk); {`cycle}]}];
.ut.match["every query tier a component registers is a non-core tier name"; {t:raze {(),x`tiers} each MF; t except `rdb`hdb}; raze {(),x`tiers} each MF];
.ut.true["mcp is q-free: no processes, no overrides, no extends, requires query-api"; {m:mf "mcp"; (0=count m`processes) and (0=count m`overrides) and (0=count m`extends) and ((),m`requires)~enlist `$"query-api"}];
.ut.true["deploy is a packaging layer: no processes, no extends, no env"; {m:mf "deploy"; all 0=count each m`processes`extends`env}];
.ut.match["ownership helpers: role and selector split at the first dot"; {(ownRole `ingest.content; ownSel `ingest.content; ownSel `batch.rest)}; `ingest`content`rest];
.ut.match["ownership helpers: the core defaults need no run-time claim, anything else does"; {needsClaim `rdb.persisted`batch.rest`wdb.persisted`ingest.content}; `wdb.persisted`ingest.content];
.ut.true["ownership self-check: doc-ingest's claims are found, a claim it does not make is not"; {(all hasClaim["doc-ingest"] each `ingest.content`ingest.vectors) and (not hasClaim["doc-ingest";`ingest.nosuch]) and not hasClaim["batch-ingest";`batch.rest]}];
.ut.match["the writer roles the components bring (batch, ingest and the intraday saver)"; {asc distinct raze {(),x`writers} each MF}; asc `batch`ingest`wdb];
.ut.match["no two components declare the same <role>.<selector>, and no selector is declared for two roles"; {o:(`symbol$()),raze {(),x`owns} each MF; (count[o]-count distinct o; dupSel o)}; (0; `symbol$())];
.ut.match["ownership self-check: a selector declared for two roles is reported"; {dupSel `wdb.persisted`rdb.persisted`batch.rest}; enlist `persisted];
.ut.match["batch-ingest restates the core default (batch owns the rest); doc-ingest owns the content and vectors roles"; {((mf "batch-ingest")`owns; (mf "doc-ingest")`owns)}; (enlist `batch.rest; `ingest.content`ingest.vectors)];
.ut.true["requires form a tree rooted at core: query-api, batch-ingest, intraday-writedown and query-scaling need nothing"; {all 0=count each {(mf x)`requires} each ("query-api";"batch-ingest";"intraday-writedown";"query-scaling")}];
