// tick-x only: block until the IDB holds flushed rows, so the E2E's exact end-of-day check
// genuinely spans both tiers rather than passing on an empty IDB. Exits 1 after 150s.
g:hopen 5013;
i:0; while[(i<150) and 0=n:g(`.kxgw.query;`idb;"count energy"); system "sleep 1"; i+:1];
hclose g;
if[n>0; -1 "PASS intraday flush landed ",string[n]," energy rows in the IDB after ",string[i],"s"; exit 0];
-2 "FAIL no intraday flush reached the IDB within 150s";
exit 1;
