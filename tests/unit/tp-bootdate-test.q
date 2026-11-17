// tests/unit/tp-bootdate-test.q — core/src/tick.q: the date and log a tickerplant boots with
// (N1). A TP restarted after a forced `.u.endofday[]` must not fall back to the calendar date:
// that reopens the log of a day the RDB has already saved, the RDB replays it, and the post-EOD
// rows fall out of its memory. `.u.bootDate` is the pure rule (the newest log for the prefix
// among the directory's file names when it is dated today or later, otherwise today); the
// real `.u.tick` is then booted on scratch tplog directories seeded for every case: first
// start, restart the same day, restart after midnight, restart after one and two forced ends
// of day, stray files, -noPersist, and a reboot after `.u.endofday[]`.
// `.u.ld` / `.u.tick` / `.u.endofday` / `.u.ts` / `.u.bootDate` are lifted out of tick.q's
// `\d .u` section with a local loader (.ut.loadDefs loads at the root, which would not do).
// Run through: q tests/unit/run-unit.q -suite tp-bootdate -q
.log.info:{[x]}; .log.warn:{[x]}; .log.error:{[x]}; .log.debug:{[x]};
.hooks.pc:()!(); .hooks.run:{[n;hs;a]};
home:.ut.home;
absPath:{[p] $[any p[0] in "/:"; p; home,"/",p]};
system"l ",home,"/core/src/u.q";

// The one table this TP publishes (the boot checks every root table starts time,sym)
trade:([] time:`timespan$(); sym:`symbol$(); price:`float$());

// @desc Load the named top-level definitions of a `\d ns` section of a q file under that
// namespace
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
loadNsDefs["core/src/tick.q"; ".u"; `ld`tick`endofday`ts`bootDate];

T:.z.D;
P:"tpLog";
name:{[d] `$P,string d};

// ── the pure rule ─────────────────────────────────────────────────────────
.ut.feature ".u.bootDate[prefix; file names; today]";
.ut.match["no log directory yet (key of a missing dir is ()) -> today"; {.u.bootDate[P; (); T]}; T];
.ut.match["an empty directory -> today"; {.u.bootDate[P; `symbol$(); T]}; T];
.ut.match["only today's log -> today (restart the same day)"; {.u.bootDate[P; enlist name T; T]}; T];
.ut.match["only yesterday's log -> today (restart after midnight: a new log is started)"; {.u.bootDate[P; enlist name T-1; T]}; T];
.ut.match["yesterday and today -> today"; {.u.bootDate[P; name each T-1 0; T]}; T];
.ut.match["today and tomorrow (a forced end of day) -> tomorrow"; {.u.bootDate[P; name each T-1 0 -1; T]}; T+1];
.ut.match["two forced ends of day -> the newest"; {.u.bootDate[P; name each T+0 1 2; T]}; T+2];
.ut.match["order of the listing does not matter"; {.u.bootDate[P; name each T+2 0 1; T]}; T+2];
.ut.match["a future log alone is honoured (what the running TP was on before the restart)"; {.u.bootDate[P; enlist name T+1; T]}; T+1];
.ut.match["stray files are ignored: a .bak, a short date, a non-date, another prefix"; {.u.bootDate[P; (`$P,string[T+1],".bak"; `$P,"2026.11.1"; `$P,"abcd.ef.gh"; `$"other",string T+3; name T); T]}; T];
.ut.match["an unparseable date (month 13) is ignored"; {.u.bootDate[P; (`$P,"2026.13.40"; name T-1); T]}; T];
.ut.match["a different prefix is another TP's log"; {.u.bootDate[P; (`$"sym",string T+2; name T-1); T]}; T];
.ut.match["the prefix must match whole: `tp` does not claim `tpLog` files"; {.u.bootDate["tp"; (name T+2; `$"tp",string T+1); T]}; T+1];
.ut.match["an empty prefix matches bare date names"; {.u.bootDate[""; (`$string T+1; name T+2); T]}; T+1];
.ut.type["the result is a date"; {.u.bootDate[P; name each T+0 1; T]}; -14h];

// ── the real boot on seeded scratch directories ───────────────────────────
// seed[dir; date; n]: a tplog with n `upd messages for `trade (n=0: an empty log)
caseDir:{[c] d:.ut.tmpdir[],"/",c; system"mkdir -p ",d; d};
seed:{[dir;d;n] L:hsym `$dir,"/",P,string d; L set (); if[n>0; h:hopen L; do[n; h enlist (`upd;`trade;(0D10:00:00.000000000;`A;1.5))]; hclose h]; L};
closeLog:{[] if[`l in key `.u; if[(-6h=type .u.l) and .u.l>0; @[hclose; .u.l; ::]]]};
boot:{[dir] closeLog[]; .u.tick[P; dir]; (.u.d; .u.L; .u.i; .u.j; type .u.l)};
logFile:{[dir;d] hsym `$dir,"/",P,string d};

.ut.feature ".u.tick: first start (no logs)";
D1:caseDir "first-start";
.ut.match["boots on today with a new empty log"; {boot D1}; (T; logFile[D1;T]; 0; 0; -6h)];
.ut.true["the log file exists"; {not ()~key logFile[D1;T]}];

.ut.feature ".u.tick: restart the same day";
D2:caseDir "same-day"; seed[D2; T; 2];
.ut.match["reopens today's log and replays its 2 messages"; {boot D2}; (T; logFile[D2;T]; 2; 2; -6h)];

.ut.feature ".u.tick: restart after midnight (newest log is yesterday)";
D3:caseDir "after-midnight"; seed[D3; T-1; 2];
.ut.match["boots on today with a new empty log"; {boot D3}; (T; logFile[D3;T]; 0; 0; -6h)];
.ut.true["yesterday's log is left alone"; {2=-11!(-2; logFile[D3;T-1])}];

.ut.feature ".u.tick: restart after a forced end of day (N1)";
D4:caseDir "forced-eod"; seed[D4; T-1; 1]; seed[D4; T; 5]; seed[D4; T+1; 3];
.ut.match["boots on the post-EOD day and reopens its log: 3 messages, not the saved day's 5"; {boot D4}; (T+1; logFile[D4;T+1]; 3; 3; -6h)];
.ut.true["the saved day's log is untouched"; {5=-11!(-2; logFile[D4;T])}];
.ut.false["the wall-clock rollover guard does not fire while the TP is ahead of the calendar"; {.u.d0:.u.d; .u.ts T; .u.d>.u.d0}];
.ut.match["a wall-clock day beyond the TP's date still rolls it"; {.u.ts T+2; (.u.d; .u.L)}; (T+2; logFile[D4;T+2])];

.ut.feature ".u.tick: two forced ends of day";
D5:caseDir "two-eods"; seed[D5; T; 1]; seed[D5; T+2; 4];
.ut.match["boots on the newest day"; {boot D5}; (T+2; logFile[D5;T+2]; 4; 4; -6h)];

.ut.feature ".u.tick: stray files in the log directory";
D6:caseDir "stray"; seed[D6; T; 2];
(hsym `$D6,"/",P,string[T+1],".bak") set (); (hsym `$D6,"/other",string T+3) set (); (hsym `$D6,"/",P,string[T+1],"x") set ();
.ut.match["only well-formed <prefix><yyyy.mm.dd> names count"; {boot D6}; (T; logFile[D6;T]; 2; 2; -6h)];

.ut.feature ".u.tick: a forced end of day followed by a reboot";
D7:caseDir "eod-then-reboot"; seed[D7; T; 2];
.ut.match["boot today, force EOD: the TP is on tomorrow with a fresh log"; {boot D7; .u.endofday[]; (.u.d; .u.L; .u.i)}; (T+1; logFile[D7;T+1]; 0)];
.ut.match["a reboot resumes tomorrow (durable state wins over the clock)"; {boot D7}; (T+1; logFile[D7;T+1]; 0; 0; -6h)];
.ut.true["today's log kept its 2 messages"; {2=-11!(-2; logFile[D7;T])}];

.ut.feature ".u.tick: -noPersist (no log directory)";
.ut.match["boots on today with no log handle, whatever logs exist elsewhere"; {closeLog[]; .u.tick[P; ""]; (.u.d; .u.l)}; (T; 0)];
closeLog[];
