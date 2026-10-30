// ── .api.qsql parse-tree validation — security regression test ───────────
//
// Standalone: loads components/query-api/src/api.q with logging, gateway and catalog stubs and
// exercises .api.qsqlCheck directly. No stack, no GW, no HDB — so it can run in CI and in a
// pre-commit hook. Nothing here dispatches: .kxgw.query is stubbed, and qsqlCheck returns
// before dispatch anyway.
//
//   q components/query-api/tests/qsql-security-test.q -q      (exit 0 = all pass, 1 = failure)
//
// Three groups, all of which must hold together — a change that fixes one by
// breaking another is not a fix:
//
//   REJECT — arbitrary-execution payloads. Includes the bypasses that defeated
//            the original name-blocklist AND the symbol-dispatch bypasses that
//            defeated the first version of the allowlist (named function dispatch).
//   ALLOW  — functions declared in an allowlisted namespace, which is how a
//            project adds a query-callable analytic (see
//            .api.qsqlAllowedNamespaces). This group exists so the security
//            rules can't be tightened into unusability.
//   ALLOW  — ordinary analyst queries. The regression that motivated most of
//            these: `select s, string p from t` was rejected, because the
//            column dict's value list put a bare column symbol in apparent
//            head position.

.log.info:{};.log.warn:{};.log.error:{};.log.debug:{};.log.fatal:{};
.kxgw.query:{[target;query] `DISPATCHED};
.kxgw.targets:`all`rdb`hdb; .kxgw.tiers:{`rdb`hdb};
.catalog.partitioned:`t`trade; .catalog.placement:`t`trade!(`rdb`hdb;`rdb`hdb); .catalog.allowed:{[t;target] 1b};

home:$[count h:getenv`RA_HOME; h; first system"pwd"];
system"l ",home,"/components/query-api/src/api.q";

// Tables the walk will accept as a select source, and two functions in an
// allowlisted namespace (.func is in the shipped .api.qsqlAllowedNamespaces).
.api.tables:`t`trade;
.api.schema:`t`trade!2#enlist `s`p`c`d`minute!"sjCdu";
.api.i.refreshCols[];
.func.addition:{x+y};
.func.scale:{x*100};
.api.qsqlRefreshAllowed[];

t:([]s:`A`B;p:1 2;c:("ax";"by");d:2#.z.d;minute:2#00:00);
trade:t;

FAILED:0;
// Assertions run under protected evaluation so one failure doesn't abort the
// run (the lesson from api-test.q — see FIXES_APPLIED.md's test-suite section).
chk:{[want;src]
    r:@[{.api.qsqlCheck parse x; (`ALLOW;"")}; src; {(`REJECT;x)}];
    ok:want~r 0;
    if[not ok; FAILED+:1];
    -1 $[ok;"  ok   ";" FAIL  "],(50$src)," ",(7$string r 0),$[ok;"";" <- expected ",string want];
 };

-1"── must REJECT: dispatch by name (CODE_REVIEW §1.1, second class) ──────";
// Every one of these passed the first allowlist. A symbol is not resolved by
// `parse` when it is dotted, so it arrives at the DB as a name and is applied
// there — verified live: `.q.value each enlist "6*7" returns 42, and
// `.q.value is reachable on every process in the stack.
chk[`REJECT;] each (
    "select `.q.value each c from t";              / full eval on the DB
    "select `.q.value over c from t";
    "select `.q.value prior c from t";
    "select `.q.value/[c] from t";
    "select each[`.q.value;c] from t";             / projection form
    "select `.hdb.reload each p from t";           / any named fn on the HDB
    "select (`upper each s) from t";
    "select .foo.undefined'[p;p] from t";          / adverb over an unresolved name
    "select p (`neg') from t");

-1"";
-1"── must REJECT: the original blocklist bypasses ────────────────────────";
chk[`REJECT;] each (
    "select b:{system\"id\"}[] from t";
    "select {system\"id\"}'[p] from t";            / same, behind an adverb
    "exec {`PWNED set 42}[] from t";
    "select from t where p=count value \"getenv`HOME\"";
    "select from t where p=count hcount`:/etc/passwd";
    "select from t where p=count read0`:/etc/passwd";
    "select from t where p=hopen `::5000");

-1"";
-1"── must ALLOW: functions declared in an allowlisted namespace ──────────";
// The answer to "having to add every new custom function to an allowed list is
// a bit clunky": declaring the function IS the registration. No api.q edit.
chk[`ALLOW;] each (
    "select .func.addition[p;p] from t";
    "select .func.scale each p from t";
    "select .func.addition'[p;p] from t");
// ... but only for the listed namespaces: an inline lambda from the wire is not
// a declaration.
chk[`REJECT; "select {x*y}[p;p] from t"];
chk[`REJECT; "select {x+y+1}[p;p] from t"];
// Caveat, and it is fine: the allowlist matches by IDENTITY, so an inline
// lambda that is literally identical to a declared function is permitted —
// `{x+y}` IS .func.addition. Same value, same semantics, nothing gained by an
// attacker. Asserted so the behaviour is deliberate rather than discovered.
chk[`ALLOW;  "select {x+y}[p;p] from t"];

-1"";
-1"── must ALLOW: ordinary analyst queries ───────────────────────────────";
chk[`ALLOW;] each (
    "select from t";
    "select s, p, d from t";
    "select s, string p from t";                   / bare column + computed column
    "select p, deltas p from t";
    "select p, sums p, avg p by s from t";
    "select sum p, cnt:count i by s from t";
    "select avg p, max p by s from t";
    "select count i by s from t";
    "select distinct s from t where p>0";
    "exec distinct s from t";
    "select 5 xbar t.minute from t";
    "select from t where 0<count each c";
    "select from t where d=.z.d";
    "select from t where d=.z.d-1, d>=.z.d-7";
    "select from t where d=first d";
    "select from t where s=`content";
    "select from t where s in `A`B, p within 1 100, c like \"*x*\"";
    "select from t where s in `A`B, not null p";
    "select from t where not null p";
    "select from trade where date=.z.d");

-1"";
-1"── must ALLOW: a single bare column in exec (parses to a one-symbol list) ─";
// `exec col from t` puts the lone column into a one-element list whose head is a symbol — the
// shape the dynamic-dispatch check guards against. A schema column there is data, not a call.
chk[`ALLOW;] each (
    "exec s from t";
    "exec p from t where s=`A";
    "exec d from trade where date=.z.d");
// ... but only for schema columns: an arbitrary dotted name in that position is still dispatch.
chk[`REJECT;] each (
    "exec .q.system from t";
    "select .q.value[\"1+1\"] from t");

-1"";
-1 $[FAILED=0; "ALL PASS"; "*** ",string[FAILED]," FAILURE(S) ***"];
exit $[FAILED=0; 0; 1]
