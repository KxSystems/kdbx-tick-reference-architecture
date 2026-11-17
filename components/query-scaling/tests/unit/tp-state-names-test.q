// components/query-scaling/tests/unit/tp-state-names-test.q — the tickerplant's reserved state
// names versus the extensions loaded into it (reports/2026-11-05-e2e-verification.md F1).
//
// core/src/tick.q boots AFTER .ra.extend[] has loaded every TP extension, and the boot assigns
// the pub/sub state: .u.i .u.j .u.L .u.l .u.d in .u.tick / .u.ld (again in .u.endofday and upd),
// .u.w .u.t in .u.init. A helper an extension defines under one of those names (the first
// query-scaling tp-ext.q used .u.i.caller, .u.i.rdbCall, ...) is therefore replaced by a long
// before the first RDB calls it: every registration died with 'caller and no scaled stack
// started. failover-test.q never saw it because its stubbed TP does not boot. Two guards here:
//
//   1. static  — every file the TP loads (core/utils via main.q, the RA_EXT_ALL and RA_EXT_TP
//                files from each component's scripts/hooks.sh) is scanned for a definition of a
//                reserved name or of anything under it (.u.i.*, .u.j.*, ...). The scanner is
//                itself checked: against a bad fixture, against the pre-fix shape of tp-ext.q,
//                and against tick.q/u.q, where it must find the real assignments (so the
//                reserved list is tied to the source, not to this file's memory of it).
//   2. behaviour — tp-ext.q is loaded as failover-test.q loads it, then the REAL .u.ld / .u.tick /
//                .u.endofday from core/src/tick.q are loaded under .u and run against a scratch
//                tplog (no port, no timer), and the registration / failover path is exercised
//                after the boot and again after an end of day. A probe helper under .u.i shows
//                the mechanism the boot triggers.
//
// Run through: q tests/unit/run-unit.q -suite tp-state-names -q
home:$[count h:getenv`RA_HOME; h; first system"pwd"];
absPath:{[p] $[any p[0] in "/:"; p; home,"/",p]};

// ── 1. the static scanner ────────────────────────────────────────────────
// @desc The TP's state names (tick.q header, "Globals used"); anything under them is reserved too
.tsn.reserved:(".u.i";".u.j";".u.L";".u.l";".u.d";".u.t";".u.w");
.tsn.isReserved:{[n] any (n~/:.tsn.reserved) or n like/: .tsn.reserved,\:".*"};

// @desc One source line with string contents blanked and the trailing comment dropped
// ("" for a comment-only line). A `/` after whitespace or at column 0 opens a comment; a `/`
// glued to its left operand (an adverb) does not.
.tsn.clean:{[ln]
    t:ltrim ln;
    if[(0=count t) or "/"=first t; :""];
    q:("\""=ln) and not "\\"=" ",-1_ln;                / quote characters, escaped ones excluded
    ins:(<>\)q;                                        / 1 from an opening quote to just before its close
    ln:@[ln; where ins or q; :; " "];
    c:where ("/"=ln) and " "=" ",-1_ln;
    $[count c; (first c)#ln; ln]
 };

// @desc The assignment targets on one cleaned line: identifiers directly followed by `:` / `::`
// or by an amend-assignment (`+:` `,:` ...). Bracketed amends (x[k]:v) are not definitions.
.tsn.targets:{[ln]
    if[0=count ln; :()];
    b:ln in .Q.a,.Q.A,.Q.n,"._";
    s:where b and not 0b,-1_b; e:where b and not (1_b),0b;
    nm:ln s+til each 1+e-s;
    rest:{[ln;e] ltrim (e+1)_ln}[ln] each e;
    isA:{[r] (r like ":*") or ((r 0) in "+,-*%&|^#_") and ":"=r 1} each rest;
    ok:{[n] ((n 0) in .Q.a,.Q.A) or ((n 0)=".") and (1<count n) and (n 1) in .Q.a,.Q.A} each nm;
    nm where isA and ok
 };

// @desc Every definition in a list of source lines as `([] line; name)`, names qualified by the
// `\d` namespace in force (a bare `i:` under `\d .u` is `.u.i`; `\d .` ends it)
.tsn.scan:{[lines]
    ns:{[ns;ln] t:ltrim ln; $[(2#t)~"\\d"; $[(n:trim 2_t)~enlist "."; ""; n]; ns]}\[""; lines];
    pairs:raze {[ns;ln;i] {[ns;i;n] (i; $[("."=n 0) or 0=count ns; n; ns,".",n])}[ns;i] each .tsn.targets .tsn.clean ln}'[ns;lines;1+til count lines];
    $[count pairs; ([] line:pairs[;0]; name:pairs[;1]); ([] line:`long$(); name:())]
 };
.tsn.scanFile:{[f] .tsn.scan read0 hsym `$absPath f};
.tsn.clashes:{[lines] select from .tsn.scan[lines] where .tsn.isReserved each name};
.tsn.clashesIn:{[f] .tsn.clashes read0 hsym `$absPath f};
// @desc "name@line; name@line" ("" when the table is empty) — what a failing assertion prints
.tsn.fmt:{[t] "; " sv {x[`name],"@",string x`line} each t};
// @desc The `.u.X` names tick.q's header documents as "Globals used"
.tsn.headerNames:{[f] {first " " vs ltrim 2_x} each read0[hsym `$absPath f] where read0[hsym `$absPath f] like "//   .u.? - *"};

// @desc The core utils main.q loads into every process (so into the TP), repository-relative
.tsn.coreUtils:{[]
    ls:read0 hsym `$absPath "core/utils/main.q";
    ls:ls where ls like "*corePath\"*";
    fs:{[l] r:(9+first l ss "corePath\"")_l; (r?"\"")#r} each ls;
    (enlist "core/utils/main.q"),"core/",/:fs where fs like "*.q"
 };
// @desc The extension files every component's scripts/hooks.sh attaches to the TP: the
// `ra_add_ext TP ...` lines plus the early `ra_add_ext ALL ...` ones (loaded by every process).
// `$X_DIR` is expanded from the `X_DIR="..."` line of the same file; commented lines are skipped.
.tsn.hookExts:{[]
    fs:{"components/",x,"/scripts/hooks.sh"} each string key hsym `$home,"/components";
    raze .tsn.i.hookExts each fs where {not ()~key hsym `$absPath x} each fs
 };
.tsn.i.hookExts:{[f]
    ls:read0 hsym `$absPath f;
    ls:ls where not (ltrim each ls) like "#*";
    vd:{[l] k:(l?"=")#l; v:(1+l?"=")_l; (`$trim k; v except "\"")} each ls where ls like "*_DIR=\"*";
    vd:$[count vd; (!/) flip vd; (`symbol$())!()];
    ex:ls where ls like "*ra_add_ext *";
    tk:{[l] t:" " vs trim l; t where 0<count each t} each ex;
    pf:{[tk] i:tk?"ra_add_ext"; (tk[i+1] except "\""; tk[i+2] except "\"")} each tk;
    if[0=count pf; :()];
    pf:pf where pf[;0] in ("TP";"ALL");
    if[0=count pf; :()];
    {[vd;p] $[p like "$*"; vd[`$1_(p?"/")#p],(p?"/")_p; p]}[vd] each pf[;1]
 };

.ut.feature ".tsn scanner: definitions found, comments and strings ignored, namespaces tracked";
BAD:(
    "// .u.i: in a comment is not a definition";
    ".u.i.caller:{[] .z.w};                       / the F1 shape";
    "x:\".u.j:\";";
    ".u.j::7;";
    "\\d .u";
    "i::j::-11!(-2;L);";
    "qs.ok:{1b};";
    "d+:1;";
    "\\d .";
    ".u.L.x:1;  / .u.t.y: in a trailing comment";
    ".u.qs.fine:1;";
    ".u.RDB_HDBS:([procName:`$()] hosts:(); ports:());";
    ".u.w[`trade],:enlist (1i;`);";
    "w:1;";
    "r:(+/) x; s:x like \"*/*\"");
.ut.match["a comment-only line yields nothing; a reserved name inside a string is masked"; {.tsn.fmt select from .tsn.scan[BAD] where line in 1 3}; "x@3"];
.ut.match["bare names under \\d .u are qualified, \\d . ends it; `+:` and `::` count as assignments"; {.tsn.fmt select from .tsn.scan[BAD] where line in 6 7 8 14}; ".u.i@6; .u.j@6; .u.qs.ok@7; .u.d@8; w@14"];
.ut.match["a trailing comment is dropped, an adverb's / and a / in a string are not comments"; {.tsn.fmt select from .tsn.scan[BAD] where line in 10 15}; ".u.L.x@10; r@15; s@15"];
.ut.match["a bracketed amend is not a definition; table-literal columns are root names, never .u ones"; {.tsn.fmt select from .tsn.scan[BAD] where line in 12 13}; ".u.RDB_HDBS@12; procName@12; hosts@12; ports@12"];
.ut.match["the clashes: the exact names, anything under them, in every form — nothing else"; {.tsn.fmt .tsn.clashes BAD}; ".u.i.caller@2; .u.j@4; .u.i@6; .u.j@6; .u.d@8; .u.L.x@10"];
.ut.match["case matters: .u.L and .u.l are reserved, .u.LL / .u.Lx / .u.qs.L are not"; {.tsn.isReserved each (".u.L";".u.l";".u.LL";".u.Lx";".u.qs.L";".u.i.";".u.j.x.y")}; 1100011b];
.ut.match["an empty file scans to an empty table"; {count .tsn.scan ()}; 0];
.ut.match["the pre-fix tp-ext.q shape (helpers under .u.i) is flagged on every .u.qs helper the file defines today, and on nothing else"; {f:"components/query-scaling/src/tp-ext.q"; qs:exec distinct name from .tsn.scanFile[f] where name like ".u.qs.*"; (asc ssr[;".u.qs.";".u.i."] each qs)~asc exec distinct name from .tsn.clashes ssr[;".u.qs.";".u.i."] each read0 hsym `$absPath f}; 1b];
.ut.true["... and there are such helpers to flag (the election, the seams, the fenced EOD state)"; {all (".u.qs.elect";".u.qs.settle";".u.qs.rdbCall";".u.qs.caller";".u.qs.eod";".u.qs.epoch") in exec name from .tsn.scanFile "components/query-scaling/src/tp-ext.q"}];
.ut.true["the scanner sees tp-ext.q's public names and its .u.qs helpers"; {all (".u.RDB_HDBS";".u.rdbHdbs";".u.qs.allHdbPeers";".u.qs.regRDBCore";".u.regRDB";".u.qs.promote";".u.failoverRDB";".u.end";".u.eodAck";".u.rdbReady") in exec name from .tsn.scanFile "components/query-scaling/src/tp-ext.q"}];

.ut.feature "the reserved list is the TP's own (core/src/tick.q, core/src/u.q)";
.ut.true["tick.q's header documents exactly these seven globals"; {(asc .tsn.headerNames "core/src/tick.q")~asc .tsn.reserved}];
.ut.true["tick.q assigns .u.i .u.j .u.L .u.l .u.d (.u.ld, .u.tick, .u.endofday, upd)"; {all (".u.i";".u.j";".u.L";".u.l";".u.d") in exec name from .tsn.scanFile "core/src/tick.q"}];
.ut.true["u.q assigns .u.w .u.t (.u.init)"; {all (".u.w";".u.t") in exec name from .tsn.scanFile "core/src/u.q"}];
.ut.true["so every reserved name is one the TP really (re)assigns"; {all .tsn.reserved in exec name from raze .tsn.scanFile each ("core/src/tick.q";"core/src/u.q")}];
.ut.true["tick.q boots (.u.tick) after .ra.extend[]: the extensions load first, the boot's assignments win"; {ls:read0 hsym `$absPath "core/src/tick.q"; (first where ls like ".ra.extend??*") < first where ls like ".u.tick?*"}];

.ut.feature "the files the TP loads";
TPFILES:.tsn.coreUtils[],.tsn.hookExts[];
.ut.true["main.q loads the core utils (timer, hooks, logging, tls, metrics, catalog) into every process"; {all ("core/utils/main.q";"core/utils/timer.q";"core/utils/hooks.q";"core/utils/logging.q";"core/utils/tls.q";"core/utils/metrics.q";"core/utils/catalog.q") in .tsn.coreUtils[]}];
.ut.true["hooks.sh attaches query-scaling's and intraday-writedown's tp-ext.q to the TP"; {all ("components/query-scaling/src/tp-ext.q";"components/intraday-writedown/src/tp-ext.q") in .tsn.hookExts[]}];
.ut.true["the early (ALL) catalog extensions of dual-mode and intraday-writedown load into the TP too"; {all ("components/dual-mode/src/catalog-ext.q";"components/intraday-writedown/src/catalog-ext.q") in .tsn.hookExts[]}];
.ut.true["no HDB/GW/QP-only extension is taken for a TP one"; {not any TPFILES like "*gw-ext.q"}];
.ut.true["every file named exists"; {all {not ()~key hsym `$absPath x} each TPFILES}];

.ut.feature "no file the TP loads defines a reserved state name or anything under it";
{.ut.match["no .u.i .u.j .u.L .u.l .u.d .u.t .u.w (or child) definition in ",x; {[f;d] .tsn.fmt .tsn.clashesIn f}[x]; ""]} each TPFILES;

// ── 2. behaviour: tp-ext.q under the real boot ──────────────────────────
// Loaded as failover-test.q loads it: main.q and u.q, the core .u.regRDB / .u.rdbReady keyed on
// CUR instead of .z.w, tp-ext.q, and the seams stubbed. Leadership follows readiness (the
// election), so an RDB "joins" by registering and announcing readiness.
system"l ",home,"/core/utils/main.q";
system"l ",home,"/core/src/u.q";
.u.t:`symbol$();
CUR:0i;
.u.regRDB:{[pn;spec] s:.u.regSpec spec; `.u.RDB_CONNECTIONS upsert (CUR; `$$[10h=abs type pn; pn; string pn]; 1b; s`leader; s`role; s`priority; 0b)};
.u.rdbReady:{[pn] if[CUR in key .u.RDB_CONNECTIONS; .u.RDB_CONNECTIONS[CUR;`ready]:1b]};
system"l ",home,"/components/query-scaling/src/tp-ext.q";
.u.qs.caller:{[] CUR};
CALLS:(); LOGS:();
.u.qs.rdbCall:{[h;msg] CALLS,:enlist (h;msg); `ok};
.u.qs.subCall:{[hs;msg] `ok};
.log.warn:{[m] LOGS,:enlist $[10h=type m; m; " " sv {$[10h=type x; x; .Q.s1 x]} each m]};
.log.error:.log.warn; .log.info:.log.warn; .log.debug:{[m]};
logged:{[s] any 0<count each LOGS ss\: s};
reset:{[] delete from `.u.RDB_CONNECTIONS; delete from `.u.RDB_HDBS; .u.qs.eod:`date`saver`started`expired!(0Nd; 0Ni; 0Np; 0b); CALLS::(); LOGS::()};
connect:{[h;pn;leader] CUR::h; .u.regRDB[pn;leader]; .u.rdbReady[pn]; .u.RDB_CONNECTIONS[h;`leader]};
alive:{[] select procName, leader from .u.RDB_CONNECTIONS where alive};
close:{[h] .z.pc h};

// The one table this TP publishes (the boot checks every root table starts time,sym)
trade:([] time:`timespan$(); sym:`symbol$(); price:`float$());

// @desc Load the named top-level definitions of a `\d ns` section of a q file under that
// namespace (.ut.loadDefs loads them at the root, which would not do for tick.q's `\d .u`)
loadNsDefs:{[file;ns;names]
    ls:read0 hsym `$absPath file;
    ind:{$[0=count trim x; 0W; sum mins " "=x]} each ls;
    tr:ltrim each ls;
    starts:{[tr;n] first where tr like (string n),":*"}[tr] each names:(),names;
    if[any null starts; '"definition(s) not found in ",file,": "," " sv string names where null starts];
    body:{[ls;ind;s] n:s+1+sum mins (ind (s+1)_til count ls)>ind s; ls[s]:(ind s)_ls s; ls s+til n-s}[ls;ind] each starts;
    tmp:.ut.tmpdir[],"/",(ssr[file;"/";"__"]),"-defs.q";
    (hsym `$tmp) 0: (enlist "\\d ",ns),(raze body),enlist "\\d .";
    system"l ",tmp;
    names
 };

.ut.feature "the extension before the boot (what failover-test.q covers)";
.ut.match["the real .u.ld / .u.tick / .u.endofday load under .u"; {loadNsDefs["core/src/tick.q"; ".u"; `ld`tick`endofday`bootDate]; type each (.u.ld; .u.tick; .u.endofday)}; 100 100 100h];
.ut.true["registration works on the un-booted TP"; {reset[]; connect[1i;`RDB;1b]}];
.ut.false["a reserved name is not yet assigned (.u.i is free for an extension to misuse)"; {`i in key `.u}];
// The F1 shape: a helper placed under .u.i while .u.i is free — exactly what the pre-fix
// tp-ext.q did at load, before .u.tick ran
.u.i.probe:{[] `alive};
.ut.match["a probe helper under .u.i is callable before the boot"; {(type .u.i; .u.i.probe[])}; (99h; `alive)];

.ut.feature "the boot (real .u.tick on a scratch tplog) replaces the reserved names";
.ut.match["the boot runs without a port: .u.i .u.j are longs, .u.d today, .u.l a handle, .u.w .u.t rebuilt by init"; {reset[]; .u.tick["sym"; .ut.tmpdir[]]; (type .u.i; type .u.j; .u.d=.z.D; type .u.l; .u.t; key .u.w)}; (-7h; -7h; 1b; -6h; enlist `trade; enlist `trade)];
.ut.match["the tplog was created empty and replayed to zero messages"; {(not ()~key .u.L; .u.i; .u.j)}; (1b; 0; 0)];
.ut.err["the probe helper is gone: calling it signals its own name (F1's 'caller)"; {.u.i.probe[]}; "probe"];
.ut.err["and nothing can be defined under .u.i afterwards"; {.u.i.late:1}; "*"];
.ut.true["tp-ext.q's helpers survive: every .u.qs.* is still a function"; {all 100h<=type each get each `.u.qs.regRDBCore`.u.qs.rdbCall`.u.qs.caller`.u.qs.promote`.u.qs.allHdbPeers}];
.ut.true["so do its public names"; {all `RDB_HDBS`rdbHdbs`regRDB`failoverRDB in key `.u}];
.ut.true["the registration wrapper still works: the first -role leader is leader"; {connect[10i;`RDB;1b]}];
.ut.false["... a second -role leader stays a follower (equal priority never preempts)"; {connect[11i;`RDB_0;1b]}];
.ut.true["... and its request was logged"; {logged["asked to be leader"] and logged["RDB_0"]}];
.ut.match["... the HDB announcements still land"; {.u.rdbHdbs[`RDB; enlist "localhost"; enlist "5012"]; .u.rdbHdbs[`RDB_0; enlist "localhost"; enlist "5041"]; .u.qs.allHdbPeers[]}; (("localhost";"5012");("localhost";"5041"))];
.ut.match["... and closing the leader promotes the follower, MAIN_FLAG first then both peers"; {CALLS::(); close 10i; (exec procName from alive[] where leader; (first CALLS) 0; count CALLS)}; (enlist `RDB_0; 11i; 3)];
.ut.match["the real .u.endofday goes through the fenced .u.end: the RDBs get .u.endAs, the day is pending, the saver is the leader"; {CALLS::(); .u.w[`trade],:enlist (11i;`); d0:.u.d; .u.endofday[]; .u.w[`trade]:(); r:(first CALLS; .u.qs.eod`date; .u.qs.eod`saver); .u.qs.eod[`date]:0Nd; r}; ((11i; (`.u.endAs; .z.D; 1b)); .z.D; 11i)];
.ut.match["the core close hook still cleans the subscription map .u.init rebuilt"; {.u.w[`trade],:enlist (11i;`); close 11i; (count .u.w`trade; exec procName from alive[] where leader)}; (0; `symbol$())];

.ut.feature "after .u.endofday (reassigns .u.d .u.l .u.i .u.j) the extension still works";
.ut.match["endofday rolls the date and the tplog"; {d0:.u.d; L0:.u.L; .u.endofday[]; (.u.d-d0; not .u.L~L0; not ()~key .u.L; type .u.i; type .u.j; type .u.l)}; (1i; 1b; 1b; -7h; -7h; -6h)];
.ut.true["a -role leader registers as leader when none is alive"; {reset[]; connect[20i;`RDB;1b]}];
.ut.false["... a follower stays a follower"; {connect[21i;`RDB_0;0b]}];
.ut.match["... exactly one alive leader"; {exec procName from alive[] where leader}; enlist `RDB];
.ut.err["the probe under .u.i is still dead"; {.u.i.probe[]}; "probe"];
