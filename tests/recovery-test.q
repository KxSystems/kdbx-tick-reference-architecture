// Post-EOD restart: disk reload. -level tick|tick-x
//
// tick-x adds the IDB tier: once a fresh intraday flush has landed, a restarted IDB must reload
// exactly the int-partitions it held. The feed has to be running for that flush to happen
// (tests/run-e2e.sh sets FLUSH_INTV_MIN=1 with a 1s feed for tick-x).
opts:.Q.opt .z.x; level:first opts`level; tx:level~"tick-x";
envArg:$[`envFile in key opts; " -e ",first opts`envFile; ""];
g:hopen 5013;
before:g(`.kxgw.query;`hdb;"count energy");
out:system "./",level,"/scripts/restart.sh HDB",envArg;
system "sleep 1"; g ".kxgw.reconnect[]";
if[not before~g(`.kxgw.query;`hdb;"count energy"); -2 "FAIL HDB restart lost persisted rows";exit 1];
-1 "PASS HDB restart reloads persisted rows";
if[tx;
    i:0; while[(i<150) and 0=g(`.kxgw.query;`idb;"count energy"); system "sleep 1"; i+:1];
    before:g(`.kxgw.query;`idb;"count energy");
    if[0=before; -2 "FAIL no intraday flush within 150s — cannot test IDB reload";exit 1];
    // Freeze the feed so no new flush lands between the two counts
    f:hopen 5014; f "system\"t 0\"";
    before:g(`.kxgw.query;`idb;"count energy");
    out:system "./",level,"/scripts/restart.sh IDB",envArg;
    system "sleep 1"; g ".kxgw.reconnect[]";
    after:g(`.kxgw.query;`idb;"count energy");
    f "system\"t 1000\""; hclose f;
    if[not before~after; -2 "FAIL IDB restart reloaded ",string[after]," of ",string[before]," flushed rows";exit 1];
    -1 "PASS IDB restart reloads all flushed int-partitions (",string[after]," rows)";
    ];
hclose g;
exit 0;
