// components/intraday-writedown/tests/unit/wdb-test.q — the WDB (src/wdb.q) without a stack.
//
// wdb.q is loaded as a library (.wdb.i.lib: definitions only). Real: the catalog (the unit
// fixture plus this component's catalog-ext.q, so role `wdb owns trade and quote),
// core/utils/part.q (build-aside, markers, closure records, migration), the disk under the
// suite's scratch dir, TP log files written with the TP's own framing and replayed with -11!.
// Faked: the tickerplant (tpSync answers .u.wdb.claim and .u.wdb.reg as tp-ext.q is specified
// to, tpSend records what would be sent), the IDB (idbSend records the async messages; a load
// is confirmed at once unless IDBACK is 0b, a hung IDB, or IDBDOWN is 1b, one that refuses the
// connection) and the HDB calls, the clock, and the fault points (a signal instead of an exit;
// a "restart" resets the process state and reconnects). One real child process: an unrelated
// q whose command line is another stack's wdb.q (S3-8), started and stopped by pid here.
// The two-process checks against the real tp-ext.q and a hung IDB are wdb-live-test.q.
// The live two-sided checks against tp-ext.q and rdb-query.q are the e2e harness's.
// Run through: q tests/unit/run-unit.q -suite wdb-test -q
tmp:.ut.tmpdir[];
idbDir:tmp,"/idb"; hdbDir:tmp,"/hdb"; logDir:tmp,"/tplogs";
system"mkdir -p ",idbDir," ",hdbDir," ",logDir;
idb:hsym `$idbDir; hdb:hsym `$hdbDir;
.ra.home:.ut.home; .ra.procName:"WDB";
.ra.fatal:{[m] 'm};
LOGS:(); lg:{[l;x] LOGS,:enlist (l;x)};
.log.info:lg[`info]; .log.warn:lg[`warn]; .log.error:lg[`error]; .log.debug:{[x]}; .log.fatal:lg[`fatal];
fmt:{[m] {[s;v] i:first s ss "%"; $[null i; s; (i#s),($[10h=type v; v; -11h=type v; string v; .Q.s1 v]),(i+2)_s]}/[first m; 1_m]};
msg:{[x] $[10h=type x; x; 0h=type x; fmt x; ""]};
logged:{[l;pat] any .ut.like[;pat] each msg each LOGS[;1] where LOGS[;0]=l};
.timer.funcs:()!(); .hooks.pc:()!();
.metrics.collectors:()!();
.metrics.g:{[nm;hlp;v] enlist `mname`mval!(nm;v)}; .metrics.c:.metrics.g;
.tls.dial:{[h;p] `$":",h,":",p};
setenv[`CATALOG_FILE; .ut.home,"/tests/unit/fixtures/catalog.q"];
setenv[`TPLOG_NAME; "tp"];
setenv[`WDB_REPLAY_CHUNK_ROWS; "1000000"];
system"l ",.ut.home,"/core/utils/catalog.q";
system"l ",.ut.home,"/components/intraday-writedown/src/catalog-ext.q";
.catalog.placement[`news]:enlist `hdb; .catalog.partitioned,:`news;       / another writer's table (batch owns it)
.catalog.validate[];
system"l ",.ut.home,"/core/utils/part.q";
trade:([] time:`timespan$(); sym:`symbol$(); price:`float$());
quote:([] time:`timespan$(); sym:`symbol$(); bid:`float$());
tradeRaw:([] time:`timespan$(); sym:`symbol$());
news:([] time:`timespan$(); sym:`symbol$(); headline:());
@[;`sym;`g#] each `trade`quote;
CLI_ARGS:`tpPort`hdbDir`idbDir`idbPort`tplogDir`flushIntvMin`hdbPort`hdbHost!(enlist "1"; enlist hdbDir; enlist idbDir; enlist "2"; enlist logDir; enlist "5"; ("5012";"5041"); ("localhost";"hostb"));
.wdb.i.lib:1b;
system"l ",.ut.home,"/components/intraday-writedown/src/wdb.q";
.wdb.tables:`trade`quote;
.part.setRole `wdb;
.part.ensureSym hdb;

// ── fakes ─────────────────────────────────────────────────────────────────
NOW:2026.01.05D09:00:00.000000000;
.wdb.i.now:{[] NOW};
SENT:(); .wdb.i.tpSend:{[m] if[null .wdb.h; :()]; .wdb.i.lastSent:.wdb.i.now[]; SENT,:enlist m;};
sent:{[fn] SENT where fn=first each SENT};
// The IDB: what it was sent, a load recorded as (`.idb.load; date; hi) whichever way it was asked
IDB:(); IDBACK:1b; IDBDOWN:0b; IDBR:`ok; LASTID:0N;
.wdb.i.idbSend:{[m]
    if[IDBDOWN; '"conn refused"];
    la:`.idb.loadAck~first m;
    IDB,:enlist $[la; (`.idb.load; m 1; m 2); m];
    if[la; LASTID::m 3; if[IDBACK; .wdb.idbAck[m 3; IDBR]]];
 };
IDBDROPS:0; .wdb.i.idbDrop:{[] IDBDROPS+::1; .wdb.idbH:0Ni;};
HDB:(); HDBFAIL:0b; .wdb.i.hdbSync:{[t;m] if[HDBFAIL; '"conn refused"]; HDB,:enlist (t;m); 0};
FAULT:""; .wdb.i.fault:{[p] if[(count FAULT) and p~FAULT; '"fault:",p];};
.wdb.i.myPort:{[] 5017};
// The tickerplant, as components/intraday-writedown/src/tp-ext.q is specified to answer
TPD:2026.01.05; TPI:0; TPL:`; TPEPOCH:0; TPERR:""; TPUP:1b; REG:(); CLAIM:(); TPHELD:0b; ATCLAIM:(); ATREG:();
.wdb.i.tpOpen:{[] if[not TPUP; '"conn refused"]; 7i};
.wdb.i.tpClose:{[h] TPHELD::0b;};
// .u.wdb.claim: the role, an epoch above every earlier one, no subscription. ATCLAIM records
// what the disk looked like when the claim arrived (the unclosed days, the dates in the HDB).
tpClaim:{[who]
    CLAIM,:enlist who;
    ATCLAIM,:enlist `unclosed`hdb!(.wdb.unclosed TPD; {x where not null x} "D"$string key hdb);
    if[count TPERR; 'TPERR];
    TPEPOCH::1+TPEPOCH|who`lastEpoch; TPHELD::1b;
    `epoch`date!(TPEPOCH; TPD)
 };
tpReg:{[spec]
    REG,:enlist spec;
    ATREG,:enlist `saverState`sentBefore!((.wdb.i.readSaver[])`state; SENT);
    if[count TPERR; 'TPERR];
    w:0^spec[`staged] TPD;
    if[(not null TPL) and (w>TPI) or any key[spec`staged]>TPD;
        '"wdb-ahead: staged index ",string[w]," of ",string[TPD]," is beyond the tickerplant's ",string[TPI]," (date ",string[TPD],")"];
    TPEPOCH::$[TPHELD; TPEPOCH|spec`lastEpoch; 1+TPEPOCH|spec`lastEpoch]; TPHELD::0b;      / the holder of a claim keeps its epoch
    `epoch`date`i`L`schemas`noPersist!(TPEPOCH; TPD; TPI; TPL; {(x; @[0#value x;`sym;`g#])} each spec`tables; null TPL)
 };
.wdb.i.tpSync:{[m] $[10h=type m; 1b; `.u.wdb.date~first m; TPD; `.u.wdb.claim~first m; tpClaim m 1; `.u.wdb.reg~first m; tpReg m 1; '"unexpected sync call"]};
// TP log files, framed as the TP writes them: one (`upd; table; column values) per message
logOf:{[d] hsym `$logDir,"/tp",string d};
mkLog:{[d;ms] f:logOf d; f set (); h:hopen f; {[h;m] h enlist m}[h] each ms; hclose h; f};
tm:{[i] (`upd; `trade; (0D09:00+i*0D00:00:01; `C`A`B i mod 3; `float$i))};      / one trade row, price = its index
qm:{[i] (`upd; `quote; (enlist 0D09:00+i*0D00:00:01; enlist `B`A i mod 2; enlist `float$i))};
rm:{[i] (`upd; `tradeRaw; (0D09:00+i*0D00:00:01; `X))};                          / a table the WDB does not own
live:{[m] upd[m 1; m 2]};
// A process restart: everything in memory is gone, the disk stays
restart:{[]
    .wdb.h:0Ni; .wdb.registered:0b; .wdb.held:0b; .wdb.epoch:0; .wdb.i.claimed:0b; .wdb.state:`starting; .wdb.date:0Nd; .wdb.W:0; .wdb.m:0;
    .wdb.i.idbWait:0#.wdb.i.idbWait; .wdb.idbH:0Ni; .wdb.i.idbStale:0b; .wdb.i.idbTried:0Np; TPHELD::0b; IDBACK::1b; IDBDOWN::0b; IDBR::`ok; CLAIM::(); ATCLAIM::(); ATREG::();
    .wdb.markSent:0Np; .wdb.lastMark:0Np; .wdb.i.aheadReg:0b; .wdb.i.aheadDays:`date$(); .wdb.eodFailed:0Nd; .wdb.i.lastSent:0Np; .wdb.i.lastTry:0Np; .wdb.i.tried:0#.wdb.i.tried;
    .wdb.instance:`$"WDB-test-",string 1+"J"$last "-" vs string .wdb.instance;
    .wdb.i.clearLive[]; SENT::(); IDB::(); HDB::(); REG::(); FAULT::"";
    .wdb.epoch:.wdb.i.saverEpoch[];
 };
.wdb.instance:`$"WDB-test-1";
// Wipe the disk between features
fresh:{[]
    system"rm -rf ",idbDir,"/stage ",idbDir,"/wip ",idbDir,"/.saver ",idbDir,"/quarantine ",hdbDir,"/2* ",hdbDir,"/closed$ ",hdbDir,"/stage$ ",logDir,"/*";
    system"mkdir -p '",hdbDir,"/closed$'"; (` sv hdb,(`$"closed$"),`.migrated) 0: enlist "at=test";
    TPD::2026.01.05; TPI::0; TPL::`; TPEPOCH::0; TPERR::""; TPUP::1b; LOGS::(); HDBFAIL::0b;
    .wdb.noPersist:0b; .wdb.i.migrated:1b; .wdb.chunkRows:1000000; .wdb.hdbReloadFailures:0;
    restart[];
 };
stageDir:{[d] ` sv idb,`stage,`$string d};
partNames:{[d] exec name from .wdb.parts d};
hdbT:{[d;t] get ` sv hdb,(`$string d),t,`};
rec:{[d] .part.closure[hdb;d]};

// ── names ─────────────────────────────────────────────────────────────────
.ut.feature "int-partition names (F4: numeric order)";
.ut.match["a name is <seq10>_<lo>_<hi>"; {.wdb.partName[3;10;25;0b]}; `$"0000000003_10_25"];
.ut.match["the final partition carries _end"; {.wdb.partName[12;25;40;1b]}; `$"0000000012_25_40_end"];
.ut.match["parse gives seq, lo, hi, end"; {.wdb.parseName `$"0000000012_25_40_end"}; `seq`lo`hi`end`ok!(12;25;40;1b;1b)];
.ut.match["parse of a plain partition"; {(.wdb.parseName `$"0000000003_10_25")`seq`lo`hi`end}; (3;10;25;0b)];
.ut.match["names that are not three longs do not parse"; {(.wdb.parseName each `$("today";"1_2";"1_2_x";"1_2_3_fin";"a_2_3";"1_2_3_end_x";"_1_2"))[;`ok]}; 0000000b];
fresh[];
mk:{[d;ns] {[d;n] system"mkdir -p ",(1_string stageDir d),"/",string n}[d] each ns;};
.ut.match["12 partitions come back in seq order (10 and 11 after 9, not after 1)"; {mk[2026.01.05; .wdb.partName[;0;0;0b] each reverse til 12]; exec seq from .wdb.parts 2026.01.05}; til 12];
.ut.match["120 partitions written with UNPADDED seq still order by the parsed number, not by name"; {
    system"rm -rf ",1_string stageDir 2026.01.05;
    mk[2026.01.05; {`$string[x],"_",string[x],"_",string x+1} each til 120];
    r:exec seq from .wdb.parts 2026.01.05;
    (r~til 120; (asc key stageDir 2026.01.05)~key[stageDir 2026.01.05] iasc "J"$first each "_" vs/: string key stageDir 2026.01.05)}; 10b];
.ut.match["entries that do not parse are ignored (and logged once)"; {
    system"rm -rf ",1_string stageDir 2026.01.05;
    mk[2026.01.05; `$("0000000000_0_5";"junk";"0000000001_5_9")];
    LOGS::(); a:partNames 2026.01.05; b:partNames 2026.01.05;
    (a; sum (msg each LOGS[;1]) like "Ignoring 1 entry*")}; (`$("0000000000_0_5";"0000000001_5_9"); 1i)];

.ut.feature "watermark, sealed, contiguous: from the names alone";
.ut.match["a date with no staging: W 0, not sealed, contiguous"; {(.wdb.wmark 2026.02.01; .wdb.sealed 2026.02.01; .wdb.contiguous 2026.02.01)}; (0;0b;1b)];
.ut.match["W is the largest hi"; {.wdb.wmark 2026.01.05}; 9];
.ut.false["no _end partition: not sealed"; {.wdb.sealed 2026.01.05}];
.ut.true["0..5, 5..9 is contiguous"; {.wdb.contiguous 2026.01.05}];
.ut.true["an _end partition seals the date"; {mk[2026.01.05; enlist `$"0000000002_9_9_end"]; .wdb.sealed 2026.01.05}];
.ut.false["a hole (5..9 then 12..) is not contiguous"; {mk[2026.01.06; `$("0000000000_0_5";"0000000001_5_9";"0000000002_12_20")]; .wdb.contiguous 2026.01.06}];
.ut.false["a first partition that does not start at 0 is not contiguous"; {mk[2026.01.07; enlist `$"0000000000_4_9"]; .wdb.contiguous 2026.01.07}];
.ut.false["two partitions over the same range (a second WDB) are not contiguous"; {mk[2026.01.08; `$("0000000000_0_5";"0000000001_0_5")]; .wdb.contiguous 2026.01.08}];

// ── connect, register, flush ──────────────────────────────────────────────
.ut.feature "registration";
fresh[];
TPL:mkLog[2026.01.05; tm each til 4]; TPI:4;
.ut.match["the first connect registers and goes live"; {.wdb.connect[]}; `ok];
.ut.match["the spec names the process, its tables, nothing staged, nothing closed"; {s:last REG; (s`procName; s`tables; count s`staged; count s`closed; (last CLAIM)`lastEpoch; type s`staged; type s`closed)}; (`WDB; `trade`quote; 0; 0; 0; 99h; 14h)];
.ut.match["the role was claimed first, by the same identity, and the registration keeps the claim's epoch"; {c:last CLAIM; s:last REG; (count CLAIM; count REG; (c`procName`instance`host`pid)~s`procName`instance`host`pid; s`lastEpoch; .wdb.held)}; (1; 1; 1b; 1; 1b)];
.ut.match["the epoch is the TP's, the date and the watermark are set, the state is idle"; {(.wdb.epoch; .wdb.date; .wdb.W; .wdb.state; .wdb.registered)}; (1; 2026.01.05; 0; `idle; 1b)];
.ut.match["the day's log was replayed into memory from message 0"; {exec price from trade}; 0 1 2 3f];
.ut.match["the fence .saver names this instance and the epoch"; {s:.wdb.i.readSaver[]; (s[`instance]~string .wdb.instance; s`epoch; s`procName)}; (1b; enlist "1"; "WDB")];
.ut.match["... and its port, its host tag and state=registered (it said state=claimed until the TP accepted the registration)"; {s:.wdb.i.readSaver[]; (s`port; s[`hostTag]~.part.hostTag[]; s`state; (last ATREG)`saverState)}; ("5017"; 1b; "registered"; "claimed")];
.ut.match["the IDB is told the date"; {last IDB}; (`.idb.setDate; 2026.01.05)];
.ut.match["a mark goes out at once (the query RDBs shed the backlog at the first cut)"; {last SENT}; (`.u.wdb.mark; 1)];

.ut.feature "a cut writes everything in memory, whatever the row times";
// rows arrive out of time order: a time-cutoff flush loses the late-stamped early row
live (`upd; `trade; (0D08:00; `Z; 99f));
live qm 0;
.ut.match["the cut at 6 commits one int-partition 0..6 holding every row in memory"; {.wdb.cut[2026.01.05; 6]; partNames 2026.01.05}; enlist `$"0000000000_0_6"];
.ut.match["all five trade rows are in it, the out-of-order one included, in arrival order"; {exec price from get ` sv stageDir[2026.01.05],(`$"0000000000_0_6"),`trade,`}; 0 1 2 3 99f];
.ut.match["and the quote row"; {count get ` sv stageDir[2026.01.05],(`$"0000000000_0_6"),`quote,`}; 1];
.ut.match["the partition is enumerated against the HDB sym file and carries no attribute"; {t:get ` sv stageDir[2026.01.05],(`$"0000000000_0_6"),`trade,`; (type t`sym; attr t`sym; all `C`A`B`Z in get ` sv hdb,`sym)}; (20h; `; 1b)];
.ut.match["memory is empty and the watermark moved to the cut"; {(count trade; count quote; .wdb.W; .wdb.wmark 2026.01.05)}; (0;0;6;6)];
.ut.match["the IDB is loaded BEFORE the flush is reported to the TP"; {(last IDB; last SENT)}; ((`.idb.load; 2026.01.05; 6); (`.u.wdb.flushed; 1; 2026.01.05; 6))];
.ut.match["nothing is left under wip/"; {count key ` sv idb,`wip}; 0];
.ut.match["a cut with no rows writes nothing and still reports the index"; {SENT::(); IDB::(); .wdb.cut[2026.01.05; 8]; (partNames 2026.01.05; .wdb.W; last SENT; count IDB)}; (enlist `$"0000000000_0_6"; 6; (`.u.wdb.flushed; 1; 2026.01.05; 8); 0)];
.ut.match["the next cut with rows starts where the last partition ended (the names stay contiguous)"; {live tm 8; .wdb.cut[2026.01.05; 9]; (partNames 2026.01.05; .wdb.contiguous 2026.01.05)}; (`$("0000000000_0_6";"0000000001_6_9"); 1b)];
.ut.match["a cut for another date is ignored"; {SENT::(); live tm 9; .wdb.cut[2026.01.04; 10]; (count trade; count SENT)}; (1; 0)];
.ut.match["a cut below the watermark is ignored"; {.wdb.cut[2026.01.05; 3]; (count trade; count SENT)}; (1; 0)];
.ut.match["a flush that cannot write keeps the rows and the watermark, and reports nothing"; {
    system"chmod 555 ",idbDir,"/stage/2026.01.05"; SENT::();
    .wdb.cut[2026.01.05; 10];
    system"chmod 755 ",idbDir,"/stage/2026.01.05";
    (count trade; .wdb.W; count SENT; logged[`error; "Flush failed*"]; count key ` sv idb,`wip)}; (1; 9; 0; 1b; 0)];
// r3 review N1: q cuts a signal at about 250 characters, so the build's full path must not sit ahead of the reason
.ut.match["a commit whose rename the OS refuses signals the partition, the date and the OS's reason, without the path of the build"; {
    system"chmod 555 ",idbDir,"/stage/2026.01.05";
    r:@[{.wdb.commitPart[2026.01.05; 9; 10; 0b; x]}; .wdb.i.live[]; {x}];
    system"chmod 755 ",idbDir,"/stage/2026.01.05";
    (r; logged[`error; "Commit of 0000000002_9_10 for 2026.01.05: rename of *",idbDir,"/stage/2026.01.05/0000000002_9_10 failed: *"]; count key ` sv idb,`wip)};
    ("commit of 0000000002_9_10 for 2026.01.05 failed at the rename: Permission denied"; 1b; 0)];
.ut.match["a replay that fails names the log by its file name and gives the reason"; {@[{.wdb.i.replay[2026.01.05; logOf 2026.02.01; 1; 0]}; ::; {x}]}; "replay of the TP log tp2026.02.01 failed: No such file or directory"];
.ut.match["the next cut covers the wider range"; {live tm 10; .wdb.cut[2026.01.05; 11]; (last partNames 2026.01.05; count trade)}; (`$"0000000002_9_11"; 0)];

.ut.feature "kill points around the rename: no loss, no duplicate";
fresh[];
TPL:mkLog[2026.01.05; tm each til 6]; TPI:6;
.wdb.connect[];
FAULT:"beforeRename";
.ut.err["killed before the rename"; {.wdb.commitPart[2026.01.05; 0; 6; 0b; .wdb.i.live[]]}; "*fault:beforeRename"];
.ut.match["nothing was published: W is still 0"; {.wdb.wmark 2026.01.05}; 0];
restart[];
.ut.match["on restart the six rows come back from the log, once"; {.wdb.connect[]; (exec price from trade; .wdb.W; (last REG)`staged)}; (0 1 2 3 4 5f; 0; (`date$())!`long$())];
FAULT:"afterRename";
.ut.err["killed after the rename, before the flush was reported"; {.wdb.commitPart[2026.01.05; 0; 6; 0b; .wdb.i.live[]]}; "*fault:afterRename"];
restart[];
.ut.match["on restart W already covers them: the spec reports it (the TP relays the shed), nothing is replayed twice"; {.wdb.connect[]; ((last REG)`staged; count trade; .wdb.W; partNames 2026.01.05)}; ((enlist 2026.01.05)!enlist 6; 0; 6; enlist `$"0000000000_0_6")];
.ut.match["the registration relays no shed itself (deferShed): the committed partition goes to the IDB, and the flush is reported once the IDB has it"; {((last REG)`deferShed; IDB; sent `.u.wdb.flushed; count (last ATREG)`sentBefore)}; (1b; ((`.idb.setDate; 2026.01.05); (`.idb.load; 2026.01.05; 6)); enlist (`.u.wdb.flushed; 3; 2026.01.05; 6); 0)];
.ut.match["the epoch rose above the dead saver's"; {(.wdb.epoch; (last CLAIM)`lastEpoch)}; (3; 2)];

.ut.feature "replay by message index, in chunks";
fresh[];
// 10 messages: a foreign table's messages count too; the watermark is 4
TPL:mkLog[2026.01.05; (tm 0; rm 1; tm 2; qm 3; tm 4; rm 5; tm 6; tm 7; qm 8; tm 9)]; TPI:10;
mk[2026.01.05; enlist `$"0000000000_0_4"];
.ut.match["messages below W are not kept; every logged message counts, whatever its table"; {.wdb.connect[]; (exec price from trade; exec bid from quote; .wdb.W)}; (4 6 7 9f; enlist 8f; 4)];
restart[]; .wdb.chunkRows:2;
.ut.match["with a 2-row chunk the replay commits partitions as it goes and keeps only the remainder"; {.wdb.connect[]; (1_partNames 2026.01.05; exec price from trade; count quote; .wdb.W)};
    (`$("0000000001_4_7";"0000000002_7_9"); enlist 9f; 0; 9)];
.ut.true["the chunks are contiguous with what was staged"; {.wdb.contiguous 2026.01.05}];
.ut.match["S2-8: the chunk partitions end where no cut was issued, so the WDB hands them to the IDB and reports the flush up to the last one (the query RDBs then drop those rows by the partitions' counts)"; {(last IDB; sent `.u.wdb.flushed)}; ((`.idb.load; 2026.01.05; 9); enlist (`.u.wdb.flushed; .wdb.epoch; 2026.01.05; 9))];
.ut.match["chunk rows are the right ones"; {(exec price from get ` sv stageDir[2026.01.05],(`$"0000000001_4_7"),`trade,`; exec bid from get ` sv stageDir[2026.01.05],(`$"0000000002_7_9"),`quote,`)}; (4 6f; enlist 8f)];
.wdb.chunkRows:1000000;

// ── end of day ────────────────────────────────────────────────────────────
.ut.feature "the seal and the merge";
fresh[];
TPL:mkLog[2026.01.05; (tm each til 5),qm each 5 6]; TPI:7;
.wdb.connect[];
.wdb.cut[2026.01.05; 3];
(` sv hdb,`2026.01.02,`news,`) set .Q.en[hdb] ([] time:enlist 0D08:00; sym:enlist `X; headline:enlist "hello");     / another writer's table on another date
SENT:(); IDB:(); HDB:();
.wdb.end[2026.01.05; 7];
.ut.match["the IDB is moved to the next day first"; {first IDB}; (`.idb.setDate; 2026.01.06)];
.ut.match["the day is merged into the HDB partition: every row once"; {(count hdbT[2026.01.05;`trade]; count hdbT[2026.01.05;`quote])}; (5; 2)];
.ut.match["sorted by sym with `p#, arrival order kept inside a sym (int-partitions razed in seq order)"; {t:hdbT[2026.01.05;`trade]; (attr t`sym; exec price from t where sym=`C; exec price from t where sym=`A)}; (`p; 0 3f; 1 4f)];
.ut.match["each table carries .owner: role wdb, not a delegate, complete"; {o:.part.owner[hdb;2026.01.05;`trade]; (o`role; o`writer; o`delegate; o`complete)}; ("wdb"; "wdb"; enlist "0"; enlist "1")];
.ut.match["the new date came in with a stub of the other writer's table (one rename exposes the whole date)"; {(.part.isStub[hdb;2026.01.05;`news]; count hdbT[2026.01.05;`news])}; (1b; 0)];
.ut.match["and the other date got stubs of trade and quote"; {(.part.isStub[hdb;2026.01.02;`trade]; .part.isStub[hdb;2026.01.02;`quote])}; 11b];
.ut.match["the closure record: complete=1, by wdb, the epoch, the day's message count, rows per table"; {r:rec 2026.01.05; r`date`complete`reason`by`proc`epoch`msgs`rows`skipped}; ("2026.01.05"; enlist "1"; ""; "wdb"; "WDB"; enlist "1"; enlist "7"; "trade:5,quote:2"; "")];
.ut.match["every HDB of the list was told to reload"; {HDB}; ((`$":localhost:5012"; "system \"l .\""); (`$":hostb:5041"; "system \"l .\""))];
.ut.match["the staging of the closed day is deleted"; {key stageDir 2026.01.05}; ()];
.ut.match["the TP gets ok=1b, after the beats that say merging; the last beat says idle again (F1)"; {a:first sent `.u.wdb.eodAck; f:first each SENT; (a 1; a 2; a 3; (sent `.u.wdb.beat)[;2]; (first where f=`.u.wdb.eodAck)>last where SENT[;2]~\:`merging)}; (1; 2026.01.05; 1b; `merging`merging`merging`idle; 1b)];
.ut.match["the WDB is on the next day at watermark 0, idle, with a mark out for it"; {(.wdb.date; .wdb.W; .wdb.state; last SENT)}; (2026.01.06; 0; `idle; (`.u.wdb.mark; 1))];
.ut.match["the mounted root queries every table on every date"; {system"l ",hdbDir; r:(count select from trade where date=2026.01.05; count select from quote where date=2026.01.02; count news); system"cd ",.ut.home; r}; (5; 0; 1)];
trade:([] time:`timespan$(); sym:`symbol$(); price:`float$()); quote:([] time:`timespan$(); sym:`symbol$(); bid:`float$()); news:([] time:`timespan$(); sym:`symbol$(); headline:());
@[;`sym;`g#] each `trade`quote;

.ut.feature "the seal with and without rows";
fresh[];
TPL:mkLog[2026.01.05; tm each til 3]; TPI:3;
.wdb.connect[]; .wdb.cut[2026.01.05; 3];
FAULT:"midMerge:trade";
.wdb.end[2026.01.05; 3];
.ut.match["with nothing in memory the seal is an empty _end partition whose hi is the day's count"; {partNames 2026.01.05}; `$("0000000000_0_3";"0000000001_3_3_end")];
.ut.match["a merge that dies leaves the day unclosed, acks ok=0b and flags the failure"; {a:last sent `.u.wdb.eodAck; (.part.closed[hdb;2026.01.05]; a 3; .wdb.eodFailed; logged[`error; "END OF DAY MERGE FAILED for 2026.01.05*"])}; (0b; 0b; 2026.01.05; 1b)];
.ut.match["the live path was never touched and the build is gone"; {(key ` sv hdb,`2026.01.05; count key ` sv hdb,`$"stage$")}; ((); 0)];
FAULT:"";
.ut.match["the retry (every 300 s on the timer) finds the day sealed and merges it without a replay"; {
    TPD::2026.01.06; NOW::NOW+0D00:06; .wdb.i.tick[];
    (.part.complete[hdb;2026.01.05]; count hdbT[2026.01.05;`trade]; .wdb.eodFailed; (rec 2026.01.05)`msgs)}; (1b; 3; 0Nd; enlist "3")];
fresh[];
TPL:mkLog[2026.01.05; tm each til 3]; TPI:3;
.wdb.connect[];
.wdb.end[2026.01.05; 3];
.ut.match["with rows in memory the seal holds them (nothing was flushed before)"; {(count hdbT[2026.01.05;`trade]; (rec 2026.01.05)`rows)}; (3; "trade:3,quote:0")];
.ut.match["an empty day still gets a closure record, complete, and no partition is invented"; {
    .wdb.end[2026.01.06; 0];
    (.part.complete[hdb;2026.01.06]; (rec 2026.01.06)`msgs`rows; key ` sv hdb,`2026.01.06; .wdb.date)}; (1b; (enlist "0"; "trade:0,quote:0"); (); 2026.01.07)];
.ut.match["an end of day for a date this WDB is not on is ignored"; {n:count SENT; .wdb.end[2026.01.03; 5]; (count[SENT]-n; .wdb.date)}; (0; 2026.01.07)];

// ── recovery ──────────────────────────────────────────────────────────────
.ut.feature "recovery on start: days this process did not close (F2, F3)";
fresh[];
// the WDB flushed 0..4 of the 5th, then died; the TP closed the 5th and the 6th without it
mkLog[2026.01.05; tm each til 7];
mk[2026.01.05; `symbol$()];
(` sv stageDir[2026.01.05],(`$"0000000000_0_4"),`trade,`) set .Q.en[hdb] flip `time`sym`price!flip (tm each til 4)[;2];
mkLog[2026.01.06; (qm 0; tm 1; tm 2)];
TPD:2026.01.07; TPL:mkLog[2026.01.07; enlist tm 0]; TPI:1;
.ut.match["before any connect the unclosed days are found from disk: staging or a log, no record"; {.wdb.unclosed 2026.01.07}; 2026.01.05 2026.01.06];
.ut.match["connect recovers them, then registers on today"; {.wdb.connect[]}; `ok];
.ut.match["the half-flushed day: staged rows plus the tail from the log, every row once"; {asc exec price from hdbT[2026.01.05;`trade]}; `float$til 7];
.ut.match["its staging was sealed by the recovery (W 4 .. the log's 7) and then deleted"; {(key stageDir 2026.01.05; (rec 2026.01.05)`complete`msgs)}; ((); (enlist "1"; enlist "7"))];
.ut.match["the day with nothing flushed is rebuilt whole from its log"; {(count hdbT[2026.01.06;`trade]; count hdbT[2026.01.06;`quote]; (rec 2026.01.06)`complete`msgs)}; (2; 1; (enlist "1"; enlist "3"))];
.ut.match["oldest first"; {("P"$(rec 2026.01.05)`at)<"P"$(rec 2026.01.06)`at}; 1b];
.ut.match["the recovery ran before the registration, and the spec reports both days closed (the TP relays the confirmations: F8)"; {s:last REG; (s`closed; key s`staged)}; (2026.01.05 2026.01.06; `date$())];
.ut.match["the live tables hold only today's replay"; {(exec price from trade; .wdb.date)}; (enlist 0f; 2026.01.07)];
.ut.match["nothing is left unclosed"; {.wdb.unclosed 2026.01.07}; `date$()];
.ut.match["a second start finds nothing to do and reports the same closed dates (a TP restart while a day was pending)"; {restart[]; n:count LOGS; .wdb.connect[]; ((last REG)`closed; any (msg each (n _ LOGS)[;1]) like "Recovering*")}; (2026.01.05 2026.01.06; 0b)];

.ut.feature "recovery of a sealed day, and of a day closed just before the crash";
fresh[];
TPL:mkLog[2026.01.05; tm each til 4]; TPI:4;
.wdb.connect[];
FAULT:"midMerge:trade"; .wdb.end[2026.01.05; 4]; FAULT:"";
system"rm ",1_string logOf 2026.01.05;                    / proves a sealed day needs no log
restart[]; TPD:2026.01.06; TPL:mkLog[2026.01.06; ()]; TPI:0;
.ut.match["killed mid-merge: the day is sealed, the restart merges it again without the log"; {.wdb.connect[]; (count hdbT[2026.01.05;`trade]; (rec 2026.01.05)`complete; key stageDir 2026.01.05)}; (4; enlist "1"; ())];
fresh[];
TPL:mkLog[2026.01.05; tm each til 4]; TPI:4;
.wdb.connect[];
FAULT:"afterClose"; .wdb.end[2026.01.05; 4]; FAULT:"";
.ut.match["killed after the closure record: the record is there and so is the staging"; {(.part.complete[hdb;2026.01.05]; 0<count key stageDir 2026.01.05)}; 11b];
restart[]; TPD:2026.01.06; TPL:mkLog[2026.01.06; ()]; TPI:0;
.ut.match["the restart deletes the leftover staging, reloads the HDBs, merges nothing again and reports the day closed"; {
    at:(rec 2026.01.05)`at; .wdb.connect[];
    (key stageDir 2026.01.05; count HDB; at~(rec 2026.01.05)`at; (last REG)`closed)}; ((); 2; 1b; enlist 2026.01.05)];
fresh[];
TPL:mkLog[2026.01.05; tm each til 4]; TPI:4;
.wdb.connect[];
FAULT:"beforeSeal"; .wdb.end[2026.01.05; 4]; FAULT:"";
.ut.match["killed before the seal: not sealed, the seal failure is acked ok=0b"; {(.wdb.sealed 2026.01.05; (last sent `.u.wdb.eodAck) 3)}; (0b; 0b)];
restart[]; TPD:2026.01.06; TPL:mkLog[2026.01.06; ()]; TPI:0;
.ut.match["the restart replays W .. n-1 from the log, seals and merges"; {.wdb.connect[]; (count hdbT[2026.01.05;`trade]; (rec 2026.01.05)`complete`msgs)}; (4; (enlist "1"; enlist "4"))];

.ut.feature "an empty log";
fresh[];
mkLog[2026.01.05; ()];
TPD:2026.01.06; TPL:mkLog[2026.01.06; ()]; TPI:0;
.ut.match["a day whose log is empty closes complete with no rows and no partition"; {.wdb.connect[]; r:rec 2026.01.05; (r`complete; r`msgs; r`rows; key ` sv hdb,`2026.01.05)}; (enlist "1"; enlist "0"; "trade:0,quote:0"; ())];

.ut.feature "a closed day whose TP log is missing (D5)";
fresh[];
mk[2026.01.05; `symbol$()];
(` sv stageDir[2026.01.05],(`$"0000000000_0_4"),`trade,`) set .Q.en[hdb] flip `time`sym`price!flip (tm each til 4)[;2];
TPD:2026.01.06; TPL:mkLog[2026.01.06; ()]; TPI:0;
.wdb.connect[];
.ut.match["the staged rows are written as the partial day"; {count hdbT[2026.01.05;`trade]}; 4];
.ut.match["the closure record says complete=0 reason=missing-log, message count unknown"; {(rec 2026.01.05)`complete`reason`msgs}; (enlist "0"; "missing-log"; "-1")];
.ut.match["and so does the table's .owner marker"; {(.part.owner[hdb;2026.01.05;`trade])`complete}; enlist "0"];
.ut.true["it is logged as an error, not as a success"; {logged[`error; "EOD for 2026.01.05 closed INCOMPLETE (complete=0 reason=missing-log)*"] and not logged[`info; "EOD complete for 2026.01.05*"]}];
.ut.match["the staging is kept, so the day can be closed again once the log is back"; {partNames 2026.01.05}; enlist `$"0000000000_0_4"];
.ut.match["the day is closed (not retried), not complete, and not reported to the TP as closed: the holds stay"; {(.wdb.unclosed 2026.01.06; .part.complete[hdb;2026.01.05]; (last REG)`closed; .wdb.i.incompleteDays[])}; (`date$(); 0b; `date$(); 1i)];
.ut.match["after registration the same outcome is acked ok=0b"; {SENT::(); .wdb.mergeDay[2026.01.05; 0b; "missing-log"]; a:last sent `.u.wdb.eodAck; (a 2; a 3; a[4] like "complete=0 reason=missing-log*")}; (2026.01.05; 0b; 1b)];
.ut.err[".wdb.closeDay refuses the current day"; {.wdb.closeDay 2026.01.06}; "closeDay: 2026.01.06 is not a past day*"];
.ut.match["the log comes back: .wdb.closeDay replays from the watermark and replaces the record with complete=1"; {
    mkLog[2026.01.05; tm each til 6]; SENT::();
    r:.wdb.closeDay 2026.01.05;
    (r; (rec 2026.01.05)`complete`reason`msgs; asc exec price from hdbT[2026.01.05;`trade]; (.part.owner[hdb;2026.01.05;`trade])`complete; key stageDir 2026.01.05; (last sent `.u.wdb.eodAck) 3)};
    (`closed; (enlist "1"; ""; enlist "6"); `float$til 6; enlist "1"; (); 1b)];
.ut.err["a complete day is never closed again"; {.wdb.closeDay 2026.01.05}; "closeDay: 2026.01.05 is already closed complete"];

.ut.feature "a corrupt TP log";
fresh[];
f:mkLog[2026.01.05; tm each til 5];
n4:last -11!(-2; logOf 2026.01.05);
{h:hopen x; h 0x0102030405; hclose h} logOf 2026.01.05;      / garbage after the fifth message
TPD:2026.01.06; TPL:mkLog[2026.01.06; ()]; TPI:0;
.wdb.connect[];
.ut.match["the valid prefix is replayed and the day closes complete=0 reason=corrupt-log"; {(count hdbT[2026.01.05;`trade]; (rec 2026.01.05)`complete`reason)}; (5; (enlist "0"; "corrupt-log"))];
.ut.match["the prefix is staged WITHOUT a seal (a later closeDay must not take it for the whole day), and kept"; {(.wdb.sealed 2026.01.05; .wdb.wmark 2026.01.05)}; (0b; 5)];

.ut.feature "staging beyond the TP log (F7)";
fresh[];
mkLog[2026.01.05; tm each til 3];
mk[2026.01.05; enlist `$"0000000000_0_9"];
TPD:2026.01.06; TPL:mkLog[2026.01.06; ()]; TPI:0;
.wdb.connect[];
.ut.match["a past day whose watermark is beyond its log is refused: unclosed, flagged, nothing written"; {(.wdb.unclosed 2026.01.06; .wdb.ahead[]; key ` sv hdb,`2026.01.05; logged[`error; "*staging holds messages up to 9 but the TP log*has 3*.wdb.resetDay?2026.01.05?*"])}; (enlist 2026.01.05; 1b; (); 1b)];
.ut.match[".wdb.resetDay moves the staging to quarantine/ and clears the flag"; {p:.wdb.resetDay 2026.01.05; (key stageDir 2026.01.05; (string p) like "*/idb/quarantine/2026.01.05.*"; 0<count key p; .wdb.ahead[])}; ((); 1b; 1b; 0b)];
.ut.match["the next retry rebuilds the day from message 0 of its log"; {.wdb.i.recoverAll 2026.01.06; (count hdbT[2026.01.05;`trade]; (rec 2026.01.05)`complete`msgs)}; (3; (enlist "1"; enlist "3"))];
fresh[];
TPL:mkLog[2026.01.05; tm each til 3]; TPI:3;
mk[2026.01.05; enlist `$"0000000000_0_9"];
.ut.match["the current day ahead of the TP's index: the registration is refused with 'wdb-ahead"; {r:.wdb.connect[]; (r; .wdb.registered; .wdb.h; .wdb.ahead[]; count sent `.u.wdb.mark)}; (`ahead; 0b; 0Ni; 1b; 0)];
.ut.true["the error names .wdb.resetDay"; {logged[`error; "Registration refused: wdb-ahead*.wdb.resetDay*"]}];
.ut.match["nothing is flushed while refused: the timer only retries the connect"; {NOW::NOW+0D00:00:05; .wdb.i.tick[]; (.wdb.registered; count REG)}; (0b; 2)];
.ut.match["after .wdb.resetDay the next connect replays the day from 0"; {.wdb.resetDay 2026.01.05; NOW::NOW+0D00:00:05; .wdb.i.tick[]; (.wdb.registered; .wdb.W; count trade; .wdb.ahead[])}; (1b; 0; 3; 0b)];
.ut.match["resetting the current day while live drops the TP connection so the next connect replays it"; {.wdb.cut[2026.01.05; 3]; .wdb.resetDay 2026.01.05; (.wdb.h; .wdb.registered; key stageDir 2026.01.05)}; (0Ni; 0b; ())];

.ut.feature "r3 review N2: a day that stays unclosed is not recovered again on every reconnect";
// The claim succeeds, the recovery of a past day fails (its merge: a full disk), and the
// registration is then refused ('wdb-ahead on the current day), so the timer reconnects every
// TP_RECONNECT_MS. Each connect used to run the whole recovery of the past day again.
fresh[];
mkLog[2026.01.04; tm each til 3];                              / a past day nobody closed
TPL:mkLog[2026.01.05; tm each til 3]; TPI:3;
mk[2026.01.05; enlist `$"0000000000_0_9"];                     / the current day's staging is beyond the TP's index
RD:.wdb.recoverDay; TRIES:`date$(); .wdb.recoverDay:{[d] TRIES,:d; RD d};
FAULT:"midMerge:trade";
.ut.match["the first connect recovers the past day (it fails) and the registration is refused"; {r:.wdb.connect[]; (r; TRIES; .wdb.unclosed 2026.01.05; .wdb.h)}; (`ahead; enlist 2026.01.04; enlist 2026.01.04; 0Ni)];
.ut.true["the log says when the day is tried next and how to try at once"; {logged[`warn; "2026.01.04 stays unclosed (failed): the next attempt is in 300 s, or at once after .wdb.resetDay*"]}];
.ut.match["five reconnects, 2 s apart: each claims and is refused again, none runs the recovery again"; {
    do[5; NOW::NOW+0D00:00:02; .wdb.i.tick[]];
    (count CLAIM; count REG; TRIES)}; (6; 6; enlist 2026.01.04)];
.ut.match["one second short of .wdb.retrySec since the attempt: still not"; {NOW::NOW+(0D00:00:01*.wdb.retrySec-11); .wdb.i.tick[]; count TRIES}; 1];
.ut.match["at .wdb.retrySec the next reconnect tries the day again, once"; {NOW::NOW+0D00:00:01; .wdb.i.tick[]; NOW::NOW+0D00:00:02; .wdb.i.tick[]; count TRIES}; 2];
.ut.match[".wdb.resetDay of that day lifts the gate: the next reconnect recovers it at once (from its log, the staging is gone)"; {.wdb.resetDay 2026.01.04; NOW::NOW+0D00:00:02; .wdb.i.tick[]; count TRIES}; 3];
.ut.match["the operator's .wdb.closeDay is never gated, and a day it closes is forgotten"; {
    FAULT::""; r:.wdb.closeDay 2026.01.04;
    (r; count TRIES; count .wdb.i.tried; .part.complete[hdb;2026.01.04]; count hdbT[2026.01.04;`trade])}; (`closed; 4; 0; 1b; 3)];
.ut.match["a day ahead of its log (`ahead) is gated the same way, and a restart forgets the gate"; {
    fresh[]; TRIES::`date$();
    mkLog[2026.01.04; tm each til 3]; mk[2026.01.04; enlist `$"0000000000_0_9"];
    TPL::mkLog[2026.01.05; ()]; TPI::0;
    a:.wdb.connect[]; .wdb.i.drop[]; b:.wdb.connect[]; n:count TRIES;
    restart[]; .wdb.connect[];
    (a; b; n; count TRIES; .wdb.ahead[])}; (`ok; `ok; 1; 2; 1b)];
.ut.match["registered, the timer retries a failed day every .wdb.retrySec: not sooner, and not every other time"; {
    fresh[]; TRIES::`date$(); FAULT::"midMerge:trade";
    mkLog[2026.01.04; tm each til 3];
    TPL::mkLog[2026.01.05; ()]; TPI::0;
    a:.wdb.connect[]; n0:count TRIES;
    NOW::NOW+0D00:00:01*.wdb.retrySec-1; .wdb.i.tick[]; n1:count TRIES;
    NOW::NOW+0D00:00:01; .wdb.i.tick[]; n2:count TRIES;
    NOW::NOW+0D00:00:01*.wdb.retrySec; .wdb.i.tick[]; n3:count TRIES;
    FAULT::"";
    NOW::NOW+0D00:00:01*.wdb.retrySec; .wdb.i.tick[];
    (a; n0; n1; n2; n3; count TRIES; .wdb.unclosed 2026.01.05; count .wdb.i.tried)}; (`ok; 1; 1; 2; 3; 4; `date$(); 0)];
.wdb.recoverDay:RD; FAULT:"";

.ut.feature "merge: whole-date rename against per-table commit, idempotence, a delegate's table";
fresh[];
TPL:mkLog[2026.01.05; (tm each til 4),qm each 4 5]; TPI:6;
.wdb.connect[]; .wdb.cut[2026.01.05; 6];
// a batch loader wrote quote for this date first (as a delegate would on a closed date)
(` sv hdb,`2026.01.05,`quote,`) set .Q.en[hdb] ([] time:enlist 0D10:00; sym:enlist `Q; bid:enlist 42f);
(` sv hdb,`2026.01.05,`quote,`.owner) 0: ("role=wdb";"writer=batch";"proc=BATCH";"delegate=1";"complete=1";"at=x");
FAULT:"afterClose"; .wdb.end[2026.01.05; 6]; FAULT:"";
.ut.match["the date exists: trade is committed on its own, the delegate's quote is left alone"; {(count hdbT[2026.01.05;`trade]; exec bid from hdbT[2026.01.05;`quote]; (.part.owner[hdb;2026.01.05;`quote])`writer)}; (4; enlist 42f; "batch")];
.ut.match["the closure record lists the skipped table"; {(rec 2026.01.05)`skipped`complete}; ("quote"; enlist "1")];
fresh[];
TPL:mkLog[2026.01.05; (tm each til 4),qm each 4 5]; TPI:6;
.wdb.connect[]; .wdb.cut[2026.01.05; 6];
.wdb.commitPart[2026.01.05; 6; 6; 1b; .wdb.i.live[]];
.ut.match["a new date arrives whole: both tables and the date directory in one commit"; {r:.wdb.mergeDay[2026.01.05; 0b; "missing-log"]; (r; asc key[` sv hdb,`2026.01.05] except `; count hdbT[2026.01.05;`quote])}; (`incomplete; `quote`trade; 2)];
.ut.match["merging again (the staging was kept) replaces the WDB's own directories: same rows, no duplicate"; {
    r:.wdb.mergeDay[2026.01.05; 1b; ""];
    (r; count hdbT[2026.01.05;`trade]; count hdbT[2026.01.05;`quote]; (rec 2026.01.05)`complete; key stageDir 2026.01.05)}; (`closed; 4; 2; enlist "1"; ())];
.ut.match["a complete record is never replaced: a further merge fails loudly and changes nothing"; {
    mk[2026.01.05; enlist `$"0000000000_0_0_end"]; at:(rec 2026.01.05)`at;
    r:.wdb.mergeDay[2026.01.05; 1b; ""];
    system"rm -rf ",1_string stageDir 2026.01.05;
    (r; at~(rec 2026.01.05)`at)}; (`failed; 1b)];

.ut.feature "non-contiguous staging is not merged (a second WDB wrote here)";
fresh[];
mkLog[2026.01.05; tm each til 4];
mk[2026.01.05; `symbol$()];
{(` sv stageDir[2026.01.05],x,`trade,`) set .Q.en[hdb] flip `time`sym`price!flip (tm each til 2)[;2]} each `$("0000000000_0_2";"0000000001_0_2";"0000000002_2_4_end");
TPD:2026.01.06; TPL:mkLog[2026.01.06; ()]; TPI:0;
.wdb.connect[];
.ut.match["the day stays unclosed, nothing is written, the failure is flagged"; {(.wdb.unclosed 2026.01.06; key ` sv hdb,`2026.01.05; .wdb.eodFailed; logged[`error; "*are not contiguous*.wdb.resetDay?2026.01.05?*"])}; (enlist 2026.01.05; (); 2026.01.05; 1b)];
.ut.match["the WDB still registers and serves today"; {(.wdb.registered; .wdb.date)}; (1b; 2026.01.06)];
.ut.match["after registration the refusal is acked ok=0b"; {SENT::(); .wdb.mergeDay[2026.01.05; 1b; ""]; (last sent `.u.wdb.eodAck) 3}; 0b];

// ── the fence and a second WDB ────────────────────────────────────────────
.ut.feature "the .saver fence and a second WDB";
fresh[];
TPL:mkLog[2026.01.05; tm each til 2]; TPI:2;
.wdb.connect[];
.ut.match["a registration refused with 'saver leaves the process unregistered, to retry on the timer"; {
    FIRST::string .wdb.instance; restart[]; TPERR::"saver: WDB (WDB-test-1) is registered and was heard 120 ms ago";
    r:.wdb.connect[]; TPERR::"";
    (r; .wdb.registered; .wdb.h; .wdb.i.claimed; FIRST~(.wdb.i.readSaver[])`instance)}; (`refused; 0b; 0Ni; 0b; 1b)];
.ut.match["the timer retries every TP_RECONNECT_MS and registers once the TP lets it, above the old epoch"; {
    n:count REG; .wdb.i.tick[]; a:count[REG]-n;                 / too soon: no second try
    NOW::NOW+0D00:00:03; .wdb.i.tick[];
    (a; .wdb.registered; .wdb.epoch; (string .wdb.instance)~(.wdb.i.readSaver[])`instance)}; (0; 1b; 2; 1b)];
.ut.err["a WDB that was replaced (the fence names another instance) stops at its next commit"; {
    .wdb.i.writeKv[.wdb.saverFile; `epoch`instance`procName`host`pid`at!(9; `$"WDB-other-1"; "WDB"; .z.h; 1; NOW)];
    live tm 2; .wdb.commitPart[2026.01.05; 0; 3; 0b; .wdb.i.live[]]}; "This WDB (WDB-test-*) was replaced as the saver by WDB-other-1*"];
.ut.match["and it wrote nothing"; {.wdb.wmark 2026.01.05}; 0];
.ut.match["a fence that vanished is written again rather than treated as a replacement"; {system"rm ",idbDir,"/.saver"; .wdb.cut[2026.01.05; 3]; ((string .wdb.instance)~(.wdb.i.readSaver[])`instance; .wdb.wmark 2026.01.05)}; (1b; 3)];
// S2-1. The old guard was the fence alone: "the saver on record is an alive wdb.q on THIS host".
// A second WDB on another host or in another container saw nothing and recovered (and merged)
// every unclosed day before the TP refused its registration, every two seconds.
.ut.match["S2-1: a second WDB whose saver on record runs on ANOTHER host recovers and merges nothing: the tickerplant refuses its claim first"; {
    restart[]; mkLog[2026.01.04; tm each til 2];
    mk[2026.01.03; `symbol$()];
    (` sv stageDir[2026.01.03],(`$"0000000000_0_2_end"),`trade,`) set .Q.en[hdb] flip `time`sym`price!flip (tm each til 2)[;2];     / a sealed day: merged without a commit
    .wdb.i.writeKv[.wdb.saverFile; `epoch`instance`procName`host`hostTag`pid`port`state`at!(9; `$"WDB-other-1"; "WDB"; `otherhost; "otherhost"; 1; 5017; `registered; NOW)];
    TPL::mkLog[2026.01.05; tm each til 3]; TPI::3; LOGS::();
    TPERR::"saver: WDB (WDB-other-1) is registered and was heard 120 ms ago";
    r:.wdb.connect[]; TPERR::"";
    (r; count CLAIM; count REG; .part.closed[hdb] each 2026.01.03 2026.01.04; key ` sv hdb,`2026.01.03; partNames 2026.01.03; key stageDir 2026.01.04;
     any (msg each LOGS[;1]) like "Recovering*"; logged[`warn; "Claim refused, another WDB is the saver*"]; (.wdb.i.readSaver[])`instance; .wdb.held)};
    (`refused; 1; 0; 00b; (); enlist `$"0000000000_0_2_end"; (); 0b; 1b; "WDB-other-1"; 0b)];
.ut.match["... the unclosed days were still unclosed, and the HDB untouched, when the claim reached the TP"; {(last ATCLAIM)`unclosed`hdb}; (2026.01.03 2026.01.04; `date$())];
.ut.match["... and it retries every TP_RECONNECT_MS without touching the disk while it is refused"; {
    TPERR::"saver: WDB (WDB-other-1) is registered and was heard 120 ms ago"; NOW::NOW+0D00:00:03; .wdb.i.tick[]; NOW::NOW+0D00:00:03; .wdb.i.tick[]; TPERR::"";
    (count CLAIM; .part.closed[hdb] each 2026.01.03 2026.01.04; count key ` sv idb,`wip)}; (3; 00b; 0)];
.ut.err["S2-1: a process that does not hold the role commits nothing"; {.wdb.commitPart[2026.01.05; 0; 3; 0b; enlist[`trade]!enlist flip `time`sym`price!flip (tm each til 3)[;2]]}; "saver: this WDB (WDB-test-*) does not hold the saver role*"];
.ut.match["... and merges nothing, a sealed day included (the operator's .wdb.closeDay on the wrong process)"; {r:.wdb.closeDay 2026.01.03; (r; .part.closed[hdb;2026.01.03]; key ` sv hdb,`2026.01.03; logged[`error; "END OF DAY MERGE FAILED for 2026.01.03*does not hold the saver role*"])}; (`failed; 0b; (); 1b)];
.ut.match["a stale fence of a dead process is no obstacle: nobody has to clear it. Once the TP accepts the claim the days are recovered, oldest first, after it"; {
    NOW::NOW+0D00:00:03; .wdb.i.tick[];
    (.wdb.registered; .part.complete[hdb] each 2026.01.03 2026.01.04; .wdb.epoch; (last ATCLAIM)`unclosed; (last REG)`closed)}; (1b; 11b; 10; 2026.01.03 2026.01.04; 2026.01.03 2026.01.04)];
.ut.match["while it recovered (it held the role and was not registered yet) it beat `recovering (and `merging inside each merge) at the claim's epoch, so the TP applies the busy silence limit"; {b:(last ATREG)`sentBefore; b:b where `.u.wdb.beat~/:first each b; (first b[;2]; asc distinct b[;2]; distinct b[;1])}; (`recovering; `merging`recovering; enlist 10)];

.ut.feature "S3-8: the saver on record is judged by its instance, host and port, not by a ps|grep for wdb.q";
SV:{[d] .wdb.i.writeKv[.wdb.saverFile; d]; .wdb.i.readSaver[]};
base:`epoch`instance`procName`host`hostTag`pid`port`state`at!(9; `$"WDB-other-1"; "WDB"; .z.h; .part.hostTag[]; 4242; 5099; `registered; NOW);
keepAlive:.wdb.i.pidAlive; keepCmd:.wdb.i.cmdOf;
.wdb.i.pidAlive:{[pid] 1b}; CMD:"q /stack/components/intraday-writedown/src/wdb.q -p 5099 -tpPort 5010 -procName WDB";
.wdb.i.cmdOf:{[pid] CMD};
.ut.true["another instance, this host, alive, a wdb.q listening on the recorded port: a rival"; {.wdb.i.rival SV base}];
.ut.false["a wdb.q on ANOTHER port has that pid (the pid was reused by another stack's WDB): not a rival"; {CMD::"q /other/stack/components/intraday-writedown/src/wdb.q -p 6017 -tpPort 6010 -procName WDB"; .wdb.i.rival SV base}];
.ut.false["a port that only starts with the recorded one does not match"; {CMD::"q /stack/src/wdb.q -p 50990 -tpPort 5010"; .wdb.i.rival SV base}];
.ut.false["the pid belongs to something that is not a wdb.q"; {CMD::"q /stack/core/src/rdb.q -p 5099"; .wdb.i.rival SV base}];
.ut.false["the pid is gone"; {CMD::"q /stack/src/wdb.q -p 5099 -tpPort 5010"; .wdb.i.pidAlive:{[pid] 0b}; r:.wdb.i.rival SV base; .wdb.i.pidAlive:{[pid] 1b}; r}];
.ut.false["the record carries THIS process's port: the WDB it names cannot be alive (this one holds its port)"; {.wdb.i.rival SV @[base; `port; :; 5017]}];
.ut.false["another host (or another pid namespace of this host name): never judged by a pid"; {.wdb.i.rival SV @[base; `hostTag; :; "elsewhere+ns1"]}];
.ut.false["this process's own record"; {.wdb.i.rival SV @[base; `instance; :; .wdb.instance]}];
.ut.false["no record"; {system"rm -f ",idbDir,"/.saver"; .wdb.i.rival .wdb.i.readSaver[]}];
.ut.match["a record of an earlier build (no port, no host tag) is judged by host, pid and wdb.q"; {(.wdb.i.rival SV `port`hostTag _ base; .wdb.i.rival SV @[`port`hostTag _ base; `host; :; `elsewhere])}; 10b];
.ut.match["a rival alive on this host: the connect leaves the role to it WITHOUT asking the TP, and recovers nothing"; {
    fresh[]; mkLog[2026.01.04; tm each til 2]; TPL::mkLog[2026.01.05; ()]; TPI::0; SV base;
    r:.wdb.connect[];
    (r; count CLAIM; .part.closed[hdb;2026.01.04]; .wdb.h; logged[`warn; "The saver on record, WDB-other-1 (pid 4242), is alive on this host*"])}; (`refused; 0; 0b; 0Ni; 1b)];
.wdb.i.pidAlive:keepAlive; .wdb.i.cmdOf:keepCmd;
// The same with a REAL process: a q started from a file named wdb.q with -p <port>, as the
// launcher starts a WDB. The earlier guard (ps -p <pid> ... | grep wdb.q || true, through q's
// system) captured nothing of that command list, so it never saw a live saver at all; and had it
// worked, any wdb.q holding a reused pid would have blocked the start (S3-8).
qbin:$[(count .z.X) and count first .z.X; first .z.X; "q"];
system"mkdir -p ",tmp,"/stack/src"; (hsym `$tmp,"/stack/src/wdb.q") 0: enlist "/ stands for a WDB process: idles until it is stopped";
system"p 0W"; RPORT:`long$system"p"; system"p 0";                       / a free port, released for the child
OTHER:"J"$first system "env ",qbin," ",tmp,"/stack/src/wdb.q -p ",string[RPORT]," -q < /dev/null > /dev/null 2>&1 & echo $!";
system"sleep 0.5";
.ut.true["(the child is up and its command line is a wdb.q on its port)"; {(.wdb.i.pidAlive OTHER) and (.wdb.i.cmdOf OTHER) like "*stack/src/wdb.q -p ",string[RPORT],"*"}];
.ut.match["a REAL WDB alive on this host under the pid and port on record: recognised, the connect leaves the role to it and recovers nothing"; {
    fresh[]; mkLog[2026.01.04; tm each til 2]; TPL::mkLog[2026.01.05; ()]; TPI::0;
    a:.wdb.i.rival SV @[base; `pid`port; :; (OTHER; RPORT)];
    r:.wdb.connect[];
    (a; r; count CLAIM; .part.closed[hdb;2026.01.04])}; (1b; `refused; 0; 0b)];
.ut.match["S3-8: the pid on record now belongs to a wdb.q on ANOTHER port (a reused pid, another stack): it does not block the start; the claim goes to the TP and the unclosed day is recovered and committed"; {
    fresh[]; mkLog[2026.01.04; tm each til 2]; TPL::mkLog[2026.01.05; ()]; TPI::0;
    a:.wdb.i.rival SV @[base; `pid`port; :; (OTHER; RPORT+1)];
    r:.wdb.connect[];
    (a; r; .part.complete[hdb;2026.01.04]; count @[hdbT[2026.01.04]; `trade; ()]; logged[`error; "*another WDB*is alive on this host*"])}; (0b; `ok; 1b; 2; 0b)];
@[system; "kill ",string OTHER; {}];
.ut.match["once that process is gone the record is no obstacle either"; {system"sleep 0.3"; .wdb.i.rival SV @[base; `pid`port; :; (OTHER; RPORT)]}; 0b];

// ── -noPersist ────────────────────────────────────────────────────────────
.ut.feature "-noPersist (D3): the flush and the merge run, there is no rebuild";
fresh[]; .wdb.noPersist:1b; TPL:`; TPI:0;
.ut.match["registers with no log: nothing replayed, the next partition starts at the TP's counter"; {.wdb.connect[]; (.wdb.registered; count trade; .wdb.W)}; (1b; 0; 0)];
.ut.match["a cut writes an int-partition"; {live tm 0; live tm 1; .wdb.cut[2026.01.05; 2]; (partNames 2026.01.05; .wdb.m)}; (enlist `$"0000000000_0_2"; 0)];
.ut.match["a TP disconnect commits what is in memory, labelled [W, W+m)"; {live tm 2; live tm 3; live tm 4; .hooks.pc[`wdbTp]:{[h] if[h~.wdb.h; .wdb.i.onDisconnect[]]}; .hooks.pc[`wdbTp] 7i; (last partNames 2026.01.05; .wdb.h; last IDB)}; (`$"0000000001_2_5"; 0Ni; (`.idb.load; 2026.01.05; 5))];
.ut.match["on reconnect the TP's counter is ahead of the staging: the gap is recorded in the names, not refused"; {TPI::9; .wdb.connect[]; live tm 9; .wdb.cut[2026.01.05; 10]; (last partNames 2026.01.05; .wdb.contiguous 2026.01.05)}; (`$"0000000002_9_10"; 0b)];
.ut.match["S2-8: the partition written at the disconnect ends where no cut was issued: after the cut at 2, the reconnect reported it as flushed (up to 5, what is staged, not the TP's 9), then came the cut at 10"; {(sent `.u.wdb.flushed)[;3]}; 2 5 10];
.ut.match["the day with a gap closes complete=0 reason=gap, its rows written, ok=0b"; {SENT::(); .wdb.end[2026.01.05; 10]; (count hdbT[2026.01.05;`trade]; (rec 2026.01.05)`complete`reason; (last sent `.u.wdb.eodAck) 3)}; (6; (enlist "0"; "gap"); 0b)];
.ut.match["a day with no gap closes complete=1"; {live tm 0; .wdb.cut[2026.01.06; 1]; .wdb.end[2026.01.06; 1]; (count hdbT[2026.01.06;`trade]; (rec 2026.01.06)`complete`reason)}; (1; (enlist "1"; ""))];
.ut.match["a day the WDB was down at the end of is merged from what is staged: complete=0 reason=no-log"; {
    live tm 0; .wdb.cut[2026.01.07; 1]; restart[]; TPD::2026.01.08; TPI::0;
    .wdb.connect[]; (count hdbT[2026.01.07;`trade]; (rec 2026.01.07)`complete`reason)}; (1; (enlist "0"; "no-log"))];
.ut.match["a publisher that reached the TP before the FIRST registration of the day (nothing staged, the TP's counter at 2): warned, the first partition starts at 2 and the day is not contiguous"; {
    fresh[]; .wdb.noPersist:1b; TPL::`; TPI::2; .wdb.connect[]; live tm 2; .wdb.cut[2026.01.05; 3];
    (.wdb.W; partNames 2026.01.05; .wdb.contiguous 2026.01.05; logged[`warn; "*messages 0 to 1 of 2026.01.05 were published while no WDB was registered and are not saved*"])}; (3; enlist `$"0000000000_2_3"; 0b; 1b)];
.ut.match["registered before anything was published (the launcher's order under REALTIME_PERSIST=0): no warning, and the day closes complete=1"; {
    fresh[]; .wdb.noPersist:1b; TPL::`; TPI::0; .wdb.connect[]; w:logged[`warn; "*were published while no WDB was registered*"];
    live tm 0; live tm 1; .wdb.cut[2026.01.05; 2]; .wdb.end[2026.01.05; 2]; (w; (rec 2026.01.05)`complete`reason)}; (0b; (enlist "1"; ""))];
.ut.match["a TP log lying around is not replayed under -noPersist"; {.wdb.i.logDates[]}; `date$()];
.wdb.noPersist:0b;

// ── the HDB reload list ───────────────────────────────────────────────────
.ut.feature "the HDB reload list (F6)";
fresh[];
.ut.match["it starts from -hdbHost / -hdbPort, every port of the list"; {.wdb.hdbs}; ([] host:("localhost";"hostb"); port:("5012";"5041"))];
.ut.match[".wdb.addHdb adds a peer (strings or symbols)"; {a:.wdb.addHdb["localhost"; "5044"]; b:.wdb.addHdb[`hostc; `5047]; (a; b; count .wdb.hdbs)}; (`ok; `ok; 4)];
.ut.match["adding it again is `exists"; {a:.wdb.addHdb[`localhost; "5044"]; (a; count .wdb.hdbs)}; (`exists; 4)];
.ut.match["an empty host is localhost"; {a:.wdb.addHdb[""; "5012"]; (a; count .wdb.hdbs)}; (`exists; 4)];
.ut.match["a reload reaches every HDB with the message the RDB sends today"; {HDB::(); .wdb.reloadHdbs[]; (HDB[;0]; distinct HDB[;1])}; (`$(":localhost:5012";":hostb:5041";":localhost:5044";":hostc:5047"); enlist "system \"l .\"")];
.ut.match["a failed reload is a warning and a count, not a failure of the day"; {HDBFAIL::1b; .wdb.reloadHdbs[]; HDBFAIL::0b; (.wdb.hdbReloadFailures; logged[`warn; "HDB reload failed for ?localhost:5012?: conn refused"])}; (4; 1b)];
.wdb.hdbs:2#.wdb.hdbs;

// ── migration, sweep, timer, status ───────────────────────────────────────
.ut.feature "migration of a pre-1.5 root, once";
fresh[];
system"rm ",hdbDir,"/closed$/.migrated"; .wdb.i.migrated:0b;
(` sv hdb,`2026.01.02,`trade,`) set .Q.en[hdb] 0#trade;
system"mkdir -p ",idbDir,"/today/0";
TPL:mkLog[2026.01.05; ()]; TPI:0;
MIG:0; migCore:.part.migrate; .part.migrate:{[r;i;d] MIG::MIG+1; MIGARGS::(r;i;d); migCore[r;i;d]};
.wdb.connect[];
.ut.match["the first connect migrates with the TP's date: old dates closed, legacy staging moved aside"; {(MIG; MIGARGS; (rec 2026.01.02)`reason; ()~key ` sv idb,`today; 0<count k where (k:string key idb) like "legacy-*")}; (1; (hdb; idb; 2026.01.05); "migration"; 1b; 1b)];
.ut.match["a reconnect does not migrate again"; {.wdb.i.drop[]; .wdb.connect[]; MIG}; 1];
.part.migrate:migCore;

.ut.feature "sweep of abandoned builds under wip/";
fresh[];
wipd:{[n] system"mkdir -p ",idbDir,"/wip/",n,"/x"; n};
.ut.match["a build of a dead process of this host goes; a live one, another host's and a malformed name stay"; {
    dead:wipd "WDB-",.part.hostTag[],"-999999-1-1";
    mine:wipd "WDB-",.part.hostTag[],"-",string[.z.i],"-1-1";
    other:wipd "WDB-otherhost-999999-1-1";
    odd:wipd "junk";
    n:.wdb.i.sweepWip[];
    (n; asc key ` sv idb,`wip)}; (1; asc `$("junk"; "WDB-otherhost-999999-1-1"; "WDB-",.part.hostTag[],"-",string[.z.i],"-1-1"))];
.ut.true["this process's own builds are named with the host tag (host name + pid namespace)"; {(string .wdb.i.op[]) like "WDB-",.part.hostTag[],"-",string[.z.i],"-*"}];
.ut.match["a WDB build of the same host NAME in another pid namespace (another container on network_mode: host) is not judged by its pid: kept"; {
    ns0:.part.i.ns; .part.i.ns:"4026531836";
    same:wipd "WDB-",string[.z.h],"+ns4026531836-999999-1-1";
    otherns:wipd "WDB-",string[.z.h],"+ns4026532999-999999-1-1";
    nons:wipd "WDB-",string[.z.h],"-999998-1-1";
    n:.wdb.i.sweepWip[]; k:key ` sv idb,`wip; .part.i.ns:ns0;
    r:(n; (`$same) in k; (`$otherns) in k; (`$nons) in k);
    system"rm -rf ",idbDir,"/wip/",otherns," ",idbDir,"/wip/",nons;
    r}; (1; 0b; 1b; 1b)];
.ut.match["anything older than PART_STAGE_MAX_AGE_HOURS goes whatever its name"; {
    system"touch -t 202001010000 ",idbDir,"/wip/junk ",idbDir,"/wip/WDB-otherhost-999999-1-1";
    n:.wdb.i.sweepWip[]; (n; count key ` sv idb,`wip)}; (2; 1)];
.ut.match["committed staging is never swept"; {mk[2026.01.05; enlist `$"0000000000_0_1"]; system"touch -t 202001010000 ",1_string stageDir 2026.01.05; .wdb.i.sweep[]; partNames 2026.01.05}; enlist `$"0000000000_0_1"];

.ut.feature "the timer: marks, beats, reconnect";
fresh[];
TPL:mkLog[2026.01.05; ()]; TPI:0;
.wdb.connect[]; SENT:();
.ut.match["one mark is outstanding at a time: no second mark while the first has no cut"; {NOW::NOW+0D00:06; .wdb.i.tick[]; count sent `.u.wdb.mark}; 0];
.ut.match["after two intervals without a cut it is logged and sent again"; {NOW::NOW+0D00:05; .wdb.i.tick[]; (count sent `.u.wdb.mark; logged[`warn; "No cut from the TP for the mark sent at*"])}; (1; 1b)];
.ut.match["the cut clears it; the next mark waits a full interval from the last one"; {.wdb.cut[2026.01.05; 0]; SENT::(); NOW::NOW+0D00:04; .wdb.i.tick[]; a:count sent `.u.wdb.mark; NOW::NOW+0D00:01; .wdb.i.tick[]; (a; count sent `.u.wdb.mark)}; (0; 1)];
.ut.match["a beat goes out when nothing was sent for a third of WDB_SAVER_TIMEOUT_MS, with the state and the date"; {.wdb.cut[2026.01.05; 0]; SENT::(); NOW::NOW+0D00:00:05; .wdb.i.tick[]; a:count SENT; NOW::NOW+0D00:00:06; .wdb.i.tick[]; (a; last SENT)}; (0; (`.u.wdb.beat; 1; `idle; 2026.01.05))];
.ut.match["with the TP unreachable the connect reports it and the timer keeps trying"; {.wdb.i.drop[]; TPUP::0b; r:.wdb.connect[]; NOW::NOW+0D00:00:03; .wdb.i.tick[]; a:.wdb.registered; TPUP::1b; NOW::NOW+0D00:00:03; .wdb.i.tick[]; (r; a; .wdb.registered)}; (`unreachable; 0b; 1b)];
.ut.match["a tickerplant without the component's extension is an error and a retry, not a crash"; {.wdb.i.drop[]; keep:.wdb.i.tpSync; .wdb.i.tpSync:{[m] $[10h=type m; 0b; '"no"]}; r:.wdb.connect[]; .wdb.i.tpSync:keep; (r; .wdb.h; logged[`error; "The tickerplant has no .u.wdb.claim*"])}; (`noext; 0Ni; 1b)];
.ut.match["with a log, a TP disconnect flushes nothing: the reconnect empties memory and replays from W"; {
    .wdb.connect[]; TPL::mkLog[2026.01.05; tm each til 3]; TPI::3; live each tm each til 3;
    .wdb.i.onDisconnect[]; a:(partNames 2026.01.05; count trade);
    .wdb.connect[]; (a; exec price from trade; .wdb.W)}; ((`symbol$(); 3); 0 1 2f; 0)];
.ut.match["midnight passes while the WDB is disconnected: the old day is recovered from its log on reconnect, memory holds only the new day"; {
    .wdb.i.onDisconnect[]; TPD::2026.01.06; TPL::mkLog[2026.01.06; enlist tm 7]; TPI::1;
    .wdb.connect[]; (count hdbT[2026.01.05;`trade]; .part.complete[hdb;2026.01.05]; exec price from trade; .wdb.date)}; (3; 1b; enlist 7f; 2026.01.06)];

.ut.feature "status and metrics";
.ut.match[".wdb.status[] reports the state an operator asks for"; {s:.wdb.status[]; (s`registered`state`date`watermark`noPersist`ahead; s`unclosed; count s`hdbs)}; ((1b; `idle; 2026.01.06; 0; 0b; 0b); `date$(); 2)];
.ut.match["the collector emits the documented metrics"; {exec mname from .metrics.collectors[`wdb][]};
    `wdb_registered`wdb_epoch`wdb_state`wdb_watermark_index`wdb_int_partitions`wdb_rows_in_memory`wdb_last_flush_age_seconds`wdb_enum_ms`wdb_unclosed_days`wdb_incomplete_days`wdb_ahead`wdb_eod_failed`wdb_hdb_reload_failures_total`wdb_flush_interval_minutes];
.ut.match["wdb_state is 0 idle, 1 recovering, 2 merging"; {{.wdb.state:x; r:first exec mval from .metrics.collectors[`wdb][] where mname=`wdb_state; .wdb.state:`idle; r} each `idle`recovering`merging}; 0 1 2];

// ── the IDB is never waited for ───────────────────────────────────────────
.ut.feature "S2-7: a hung IDB cannot stall the flush, the heartbeat or the merge";
fresh[];
TPL:mkLog[2026.01.05; tm each til 4]; TPI:4;
.wdb.connect[]; SENT:(); IDB:(); LOGS:();
.ut.true["no synchronous call to the IDB is left: the one-shot sync seam is gone, the sender is async on a connection opened with a timeout"; {
    l:read0 hsym `$.ut.home,"/components/intraday-writedown/src/wdb.q";
    (not `idbSync in key `.wdb.i) and (any l like ".wdb.i.idbOpen:{?? hopen (.wdb.idbTarget; .wdb.idbTimeoutMs)};*") and (-7h=type .wdb.idbTimeoutMs) and (-7h=type .wdb.connectMs) and any l like "*r:@?{neg?.wdb.idbH? x; neg?.wdb.idbH???; 1b}; m; *"}];
.ut.match["the wait is bounded by a sixth of WDB_SAVER_TIMEOUT_MS (5 s at the default): well inside the silence limit"; {(.wdb.idbTimeoutMs; .wdb.timeoutMs)}; (5000; 30000)];
IDBACK:0b;                                           / the IDB takes the message and answers nothing
.ut.match["a cut with a hung IDB: the partition is committed, memory emptied, the load asked for — and the call returns; the flush is NOT reported yet (the query RDBs must not shed rows the idb tier does not serve)"; {
    .wdb.cut[2026.01.05; 4];
    (partNames 2026.01.05; count trade; .wdb.W; last IDB; count sent `.u.wdb.flushed; count .wdb.i.idbWait)}; (enlist `$"0000000000_0_4"; 0; 4; (`.idb.load; 2026.01.05; 4); 0; 1)];
.ut.match["a later cut that commits nothing queues behind it (its index reported first would shed the earlier rows too soon)"; {live rm 4; .wdb.cut[2026.01.05; 5]; (count sent `.u.wdb.flushed; .wdb.i.idbWait`idx)}; (0; 4 5)];
.ut.match["inside the bound the timer reports nothing, and the heartbeat still goes out"; {
    NOW::NOW+0D00:00:04; .wdb.i.tick[]; a:count sent `.u.wdb.flushed;
    SENT::(); .wdb.i.lastSent:NOW-0D00:00:11; .wdb.i.tick[];
    (a; count sent `.u.wdb.flushed; last SENT)}; (0; 0; (`.u.wdb.beat; 1; `idle; 2026.01.05))];
.ut.match["past the bound the flushes are reported without the IDB, oldest first, with a warning, and the connection is dropped for a fresh one"; {
    d0:IDBDROPS; SENT::(); NOW::NOW+0D00:00:02; .wdb.i.tick[];
    (sent `.u.wdb.flushed; count .wdb.i.idbWait; IDBDROPS-d0; logged[`warn; "The IDB has not confirmed a load within 5000 ms*reporting 2 flush(es) to the TP without it*"])};
    (((`.u.wdb.flushed; 1; 2026.01.05; 4); (`.u.wdb.flushed; 1; 2026.01.05; 5)); 0; 1; 1b)];
.ut.match["a confirmation that arrives after that is ignored: nothing is reported twice"; {SENT::(); .wdb.idbAck[LASTID; `ok]; .wdb.idbAck[LASTID-1; `ok]; count SENT}; 0];
.ut.match["an IDB that answers: the flush is reported when its confirmation arrives, not before"; {
    live tm 5; SENT::(); .wdb.cut[2026.01.05; 6]; a:count sent `.u.wdb.flushed;
    .wdb.idbAck[LASTID; `ok];
    (a; sent `.u.wdb.flushed; count .wdb.i.idbWait)}; (0; enlist (`.u.wdb.flushed; 1; 2026.01.05; 6); 0)];
.ut.match["an IDB that could not load (its sym read failed) is a warning: the flush is reported all the same"; {
    live tm 6; SENT::(); LOGS::(); .wdb.cut[2026.01.05; 7]; .wdb.idbAck[LASTID; `symStale];
    ((sent `.u.wdb.flushed)[;3]; logged[`warn; "The IDB answered `symStale to a load*"])}; (enlist 7; 1b)];
.ut.match["an IDB that is DOWN (the connect fails inside the timeout) is a warning and the flush is reported at once: it loads what is committed when it starts"; {
    IDBDOWN::1b; live tm 7; SENT::(); LOGS::(); .wdb.cut[2026.01.05; 8]; IDBDOWN::0b;
    ((sent `.u.wdb.flushed)[;3]; count .wdb.i.idbWait; logged[`warn; "IDB load signal failed (it loads on start): conn refused"])}; (enlist 8; 0; 1b)];
.ut.match["end of day with a hung IDB: the day is sealed, merged and acknowledged; the IDB was told the new day without being waited for; the flushes of the closed day are dropped, not reported late"; {
    live tm 8; .wdb.cut[2026.01.05; 9]; w:count .wdb.i.idbWait; SENT::(); IDB::();
    .wdb.end[2026.01.05; 9];
    NOW::NOW+0D00:00:06; .wdb.i.tick[];
    a:first sent `.u.wdb.eodAck;
    (w; .part.complete[hdb;2026.01.05]; count hdbT[2026.01.05;`trade]; a 2 3; first IDB; count .wdb.i.idbWait; count sent `.u.wdb.flushed; .wdb.date; .wdb.state)};
    (1; 1b; 8; (2026.01.05; 1b); (`.idb.setDate; 2026.01.06); 0; 0; 2026.01.06; `idle)];
.ut.match["the seal is part of the merge for the TP: the first beat of the end of day says merging and goes out BEFORE the IDB is told anything or the seal is written"; {
    fresh[]; TPL::mkLog[2026.01.05; tm each til 2]; TPI::2; .wdb.connect[]; SENT::(); IDB::();
    ORDER::(); keepSend:.wdb.i.idbSend; keepCommit:.wdb.commitPart;
    .wdb.i.idbSend:{[m] ORDER,:`idb; IDB,:enlist m;};
    .wdb.commitPart:{[d;lo;hi;f;x] ORDER,:`seal; KEEPC[d;lo;hi;f;x]}; KEEPC::keepCommit;
    keepTp:.wdb.i.tpSend; .wdb.i.tpSend:{[m] if[`.u.wdb.beat~first m; ORDER,:`$"beat_",string m 2]; KEEPT m}; KEEPT::keepTp;
    .wdb.end[2026.01.05; 2];
    .wdb.i.idbSend:keepSend; .wdb.commitPart:keepCommit; .wdb.i.tpSend:keepTp;
    (3#ORDER; distinct (sent `.u.wdb.beat)[;2]; .wdb.state)}; (`beat_merging`idb`seal; `merging`idle; `idle)];
.ut.match["an IDB that missed something (a load it never confirmed, a message that could not be sent) is told the day and what is committed again, once per WDB_SAVER_TIMEOUT_MS, until a send goes through"; {
    fresh[]; TPL::mkLog[2026.01.05; tm each til 2]; TPI::2; .wdb.connect[]; a:.wdb.i.idbStale;
    IDBACK::0b; .wdb.cut[2026.01.05; 2]; NOW::NOW+0D00:00:06; .wdb.i.tick[]; b:.wdb.i.idbStale;      / the load expired
    IDBDOWN::1b; IDB::(); NOW::NOW+0D00:00:10; .wdb.i.tick[]; c:(count IDB; .wdb.i.idbStale);        / too soon: not tried
    NOW::NOW+0D00:00:25; .wdb.i.tick[]; d:(count IDB; .wdb.i.idbStale);                              / tried, still unreachable
    IDBDOWN::0b; NOW::NOW+0D00:00:10; .wdb.i.tick[]; e:count IDB;                                    / too soon again
    NOW::NOW+0D00:00:25; .wdb.i.tick[];
    (a; b; c; d; e; IDB; .wdb.i.idbStale)}; (0b; 1b; (0; 1b); (0; 1b); 0; ((`.idb.setDate; 2026.01.05); (`.idb.load; 2026.01.05; 2)); 0b)];
.ut.match["a TP disconnect forgets the waiting flushes (the next registration reports the watermark)"; {
    fresh[]; TPL::mkLog[2026.01.05; tm each til 2]; TPI::2; .wdb.connect[]; IDBACK::0b; .wdb.cut[2026.01.05; 2]; a:count .wdb.i.idbWait;
    .wdb.i.onDisconnect[]; (a; count .wdb.i.idbWait; .wdb.held)}; (1; 0; 0b)];
IDBACK:1b;

// F1 (live takeover test, 2026-12-02): the TP knows the saver's state from the beats alone and
// applies the busy silence limit (30 min) while the last one said merging or recovering. The
// state went back to idle without a beat, so a saver that hung within a third of
// WDB_SAVER_TIMEOUT_MS after a merge, a recovery or a replay was evicted after 30 minutes
// instead of 30 seconds.
.ut.feature "F1: the tickerplant is told at once when a busy state ends";
beats:{[] (sent `.u.wdb.beat)[;2]};
before:{[a;b] f:first each SENT; (last where f=a)<first where f=b};
.ut.match["registration with a replay: recovering is said before the replay and idle straight after it, ahead of the first mark"; {
    fresh[]; TPL::mkLog[2026.01.05; tm each til 3]; TPI::3; .wdb.connect[];
    b:beats[]; (first b; last b; distinct -1_b; before[`.u.wdb.beat; `.u.wdb.mark]; .wdb.state)}; (`recovering; `idle; enlist `recovering; 1b; `idle)];
.ut.match["the end of day: the last beat says idle, and it is out before the new day's mark; no timer tick was needed"; {
    SENT::(); .wdb.end[2026.01.05; 3];
    b:beats[]; (first b; last b; distinct -1_b; before[`.u.wdb.beat; `.u.wdb.mark]; .wdb.state)}; (`merging; `idle; enlist `merging; 1b; `idle)];
.ut.match["a seal that fails: the day stays unclosed and the TP is told idle all the same"; {
    fresh[]; TPL::mkLog[2026.01.05; tm each til 2]; TPI::2; .wdb.connect[]; SENT::();
    keep:.wdb.commitPart; .wdb.commitPart:{[d;lo;hi;f;x] '"injected: disk full"};
    .wdb.end[2026.01.05; 2]; .wdb.commitPart:keep;
    (beats[]; (last sent `.u.wdb.eodAck) 3; .wdb.state)}; (`merging`idle; 0b; `idle)];
.ut.match["an operator's .wdb.closeDay on the registered saver (the live case): merging while it merges, idle as soon as the merge returns, before the acknowledgement"; {
    fresh[]; mk[2026.01.05; `symbol$()];
    (` sv stageDir[2026.01.05],(`$"0000000000_0_4"),`trade,`) set .Q.en[hdb] flip `time`sym`price!flip (tm each til 4)[;2];
    TPD::2026.01.06; TPL::mkLog[2026.01.06; ()]; TPI::0; .wdb.connect[];           / closed complete=0: its log is missing
    mkLog[2026.01.05; tm each til 6]; SENT::();
    r:.wdb.closeDay 2026.01.05;
    b:beats[]; i:b?`merging; (r; i<count b; last b; distinct i _ -1_b; before[`.u.wdb.beat; `.u.wdb.eodAck]; .wdb.state)}; (`closed; 1b; `idle; enlist `merging; 1b; `idle)];
.ut.match["a merge that fails says idle too (the day is retried by the timer)"; {
    SENT::(); keep:.wdb.i.merge; .wdb.i.merge:{[d;c;r] '"injected: merge failed"};
    r:.wdb.mergeDay[2026.01.05; 1b; ""]; .wdb.i.merge:keep; .wdb.eodFailed:0Nd;
    (r; beats[]; .wdb.state)}; (`failed; `merging`idle; `idle)];
.ut.match["the timer's retry of an unclosed past day (recovering, then merging inside it) ends with idle"; {
    fresh[]; TPD::2026.01.06; TPL::mkLog[2026.01.06; ()]; TPI::0; .wdb.connect[];
    mkLog[2026.01.05; tm each til 3]; mk[2026.01.05; `symbol$()]; SENT::();
    r:.wdb.i.recoverAll 2026.01.06;
    b:beats[]; (r; first b; last b; asc distinct -1_b; .part.complete[hdb;2026.01.05])}; (enlist `closed; `recovering; `idle; `merging`recovering; 1b)];
.ut.match["a process that only holds the role (claimed, recovering the days it found unclosed, not registered yet) says nothing but recovering and merging: the TP keeps the busy limit until it registers"; {
    fresh[]; mkLog[2026.01.05; tm each til 3]; mk[2026.01.05; `symbol$()];
    TPD::2026.01.06; TPL::mkLog[2026.01.06; ()]; TPI::0; .wdb.connect[];
    b:(last ATREG)`sentBefore; b:(b where `.u.wdb.beat~/:first each b)[;2];
    (0<count b; asc distinct b; .part.complete[hdb;2026.01.05]; last beats[])}; (1b; `merging`recovering; 1b; `idle)];
.ut.match["no beat for a state that does not change, and none at all without the role"; {
    SENT::(); .wdb.i.setState `idle; a:count SENT; .wdb.held:0b; .wdb.i.setState `merging; .wdb.i.setState `idle; .wdb.held:1b;
    (a; count SENT; .wdb.state)}; (0; 0; `idle)];

.ut.feature "bootstrap guards (.wdb.main)";
.ut.err["a role that owns no table is fatal"; {keep:.catalog.owned; .catalog.owned:{[r] `symbol$()}; .main.loadDir:{[w;d] `symbol$()}; .catalog.checkSchemas:{[t] 1b}; r:@[.wdb.main; (::); {x}]; .catalog.owned:keep; 'r}; "wdb.q owns no table*"];
.ut.err["a segmented HDB root is refused"; {(` sv hdb,`par.txt) 0: enlist "/x"; r:@[.wdb.main; (::); {x}]; hdel ` sv hdb,`par.txt; 'r}; "wdb.q does not support a segmented HDB root*"];
.ut.err["a missing required argument is fatal"; {keep:CLI_ARGS; CLI_ARGS::`idbPort _ CLI_ARGS; r:@[.wdb.main; (::); {x}]; CLI_ARGS::keep; 'r}; "wdb.q requires -idbPort"];
