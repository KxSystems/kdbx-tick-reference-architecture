// Live integration: run on a disposable stack (tests/run-e2e.sh does). -level tick|tick-x
//
// tick-x differences: the fan-out target is `all` (three tiers, not `both`); today's rows are split
// between the writedown RDB and the IDB's flushed int-partitions, so a restarted RDB is judged on
// RDB+IDB; and the chained (query) RDB is a third TP subscriber that has to reconnect too.
opts:.Q.opt .z.x;
level:first opts`level; tx:level~"tick-x";
envArg:$[`envFile in key opts; " -e ",first opts`envFile; ""];
g:hopen 5013; tp:hopen 5010; fh:hopen 5014; rte:hopen 5016; rdb:hopen 5011;
pass:0; fail:0;
check:{[name;f] e:@[{x[];""};f;{x}]; $[e~"";[pass+:1;-1 "PASS ",name];[fail+:1;-1 "FAIL ",name,": ",e]]};
require:{[ok;msg] if[not 1b~all (),ok;'msg]};
fanout:$[tx;`all;`both]; tiers:$[tx;3;2];
idbCount:{$[tx; g(`.kxgw.query;`idb;"count energy"); 0]};

check[string[fanout]," target accepts one functional query"; {
    r:g(`.kxgw.query;fanout;(?;`energy;();0b;()));
    require[(99h=type r) and tiers=count r;"not a tier dictionary"];
    require[all 98h=type each value r;"functional query split into fragments"];
    }];
check[string[fanout]," target still splits an explicit list of queries"; {
    r:g(`.kxgw.query;fanout;tiers#enlist "count energy");
    require[all -7h=type each value r;"query list was not split per tier"];
    }];
check["RTE enrichment publishes back through TP into RDB"; {
    rte "system\"l samples/enrichments/enrich-sample.q\"";
    fh "system\"t 100\""; system "sleep 1";
    r:g(`.kxgw.query;`rdb;"count weatherHeatIndex");
    require[r>0;"RTE produced no derived rows"];
    }];
check["RTE subscription extension forwards the union to the TP"; {
    rte ".rte.subscriptions:()!(); .rte.addSubscription[`energy;`SITE_A]; .rte.addSubscription[`energy;`SITE_B]";
    w:tp ".u.w`energy"; s:raze {x 1} each w where {not ` ~ x 1} each w;
    require[`SITE_A`SITE_B~asc distinct s;"TP holds only part of the symbol union"];
    rte ".rte.addSubscription[`energy;`]";
    require[`~rte ".rte.subscriptions`energy";"all-symbol subscription not restored"];
    }];
check["RDB restart replays exact TP log",$[tx;" (RDB + IDB unchanged)";""]; {
    fh "system\"t 0\";neg[TP_H][];TP_H \"::\""; system "sleep 0.3";
    before:(rdb "count energy")+idbBefore:idbCount[];
    hclose rdb;
    out:system "./",level,"/scripts/restart.sh RDB",envArg;
    system "sleep 2";
    rdb::hopen 5011;
    // tick-x: the restarted RDB's first timer tick fires at once and may flush rows that crossed
    // the cutoff into the IDB — so judge the total, and require the IDB never to shrink
    require[before=(rdb "count energy")+idbAfter:idbCount[];"RDB replay count differs"];
    require[idbAfter>=idbBefore;"IDB lost rows across RDB restart"];
    g ".kxgw.reconnect[]";
    }];
check["TP restart reconnects FH and resumes delivery"; {
    hclose tp;
    out:system "./",level,"/scripts/restart.sh TP",envArg;
    system "sleep 1";
    tp::hopen 5010;
    rdb ".rdb.connectTP[]";
    rte ".rte.connectTP[]";
    if[tx; crdb:hopen 5017; crdb ".rdb.connectTP[]"; hclose crdb];
    before:rdb "count energy";
    fh "system\"t 100\"";
    system "sleep 1";
    require[not fh "null TP_H";"FH kept a dead TP handle"];
    require[(rdb "count energy")>before;"feed did not resume after TP restart"];
    }];
fh "system\"t 1000\"";
-1 "RESULT pass=",string[pass]," fail=",string fail;
exit $[fail;1;0];
