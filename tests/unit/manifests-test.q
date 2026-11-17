// tests/unit/manifests-test.q — every components/<name>/component.q manifest, checked from q
// (the launcher reads them with sed and tests/test_components.py checks them from Python; this
// pins the same contract where a q process would read it): the ten fields, their types, the
// name/directory agreement, requires pointing at real components, overrides/extends naming core
// processes, semver strings, a core major that matches core/VERSION, kx.* module names, and
// every declared env var exported by component.env.
// Run through: q tests/unit/run-unit.q -suite manifests -q
compDir:.ut.home,"/components";
names:string (key hsym `$compDir) except `README.md;
names:names where {not ()~key hsym `$x} each (compDir,"/"),/:names,\:"/component.q";
fields:`name`requires`processes`overrides`extends`env`tiers`version`core`modules;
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
    .ut.match["defines exactly the ten contract fields"; {asc key M}; asc fields];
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
.ut.true["requires form a tree rooted at core: query-api, batch-ingest, intraday-writedown and query-scaling need nothing"; {all 0=count each {(mf x)`requires} each ("query-api";"batch-ingest";"intraday-writedown";"query-scaling")}];
