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
SETTLED:`long$(); .wdb.i.settle:{[ms] SETTLED,:ms;};            / the settle wait after a takeover: recorded, not slept
// The tickerplant, as components/intraday-writedown/src/tp-ext.q is specified to answer
TPD:2026.01.05; TPI:0; TPL:`; TPEPOCH:0; TPERR:""; TPUP:1b; REG:(); CLAIM:(); TPHELD:0b; ATCLAIM:(); ATREG:();
// the epochs this tickerplant handed out and the instance each went to (.u.wdb.issued): what it can vouch for
TPISSUED:(`long$())!`symbol$();
.wdb.i.tpOpen:{[] if[not TPUP; '"conn refused"]; 7i};
.wdb.i.tpClose:{[h] TPHELD::0b;};
// .u.wdb.claim: the role, an epoch above every earlier one, no subscription. ATCLAIM records
// what the disk looked like when the claim arrived (the unclosed days, the dates in the HDB).
tpClaim:{[who]
    CLAIM,:enlist who;
    ATCLAIM,:enlist `unclosed`hdb!(.wdb.unclosed TPD; {x where not null x} "D"$string key hdb);
    if[count TPERR; 'TPERR];
    TPEPOCH::1+TPEPOCH|who`lastEpoch; TPHELD::1b; TPISSUED[TPEPOCH]::who`instance;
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
    TPISSUED[TPEPOCH]::spec`instance;
    `epoch`date`i`L`schemas`noPersist!(TPEPOCH; TPD; TPI; TPL; {(x; @[0#value x;`sym;`g#])} each spec`tables; null TPL)
 };
// .u.wdb.standing: what the TP says of itself before the claim (the last epoch it handed out, its date, its message index, whether it writes a log,
// and the epochs it issued with the instance each went to)
.wdb.i.tpSync:{[m] $[10h=type m; 1b; `.u.wdb.standing~first m; `epoch`date`idx`logging`held`issued!(TPEPOCH; TPD; TPI; not null TPL; TPHELD; TPISSUED); `.u.wdb.date~first m; TPD; `.u.wdb.claim~first m; tpClaim m 1; `.u.wdb.reg~first m; tpReg m 1; '"unexpected sync call"]};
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
    .wdb.leaseGen:0N; .wdb.leaseWaiting:0b; .wdb.i.leaseSeq:0; .wdb.i.leaseAt:0Np; .wdb.i.leaseState:`; .wdb.i.leaseForce:0b; .wdb.i.obs:`token`since`said!((); 0Np; 0Np); SETTLED::`long$();
    .wdb.leaseError:""; .wdb.i.leaseErrSaid:0Np; .wdb.i.obsAlive:0b; .wdb.i.rivalSaid:0Np; .wdb.i.rivalObs:`key`since!((); 0Np); .wdb.refusedUnknown:0b;
    .wdb.instance:`$"WDB-test-",string 1+"J"$last "-" vs string .wdb.instance;
    .wdb.i.clearLive[]; SENT::(); IDB::(); HDB::(); REG::(); FAULT::"";
    .wdb.epoch:.wdb.i.saverEpoch[];
 };
.wdb.instance:`$"WDB-test-1";
// Wipe the disk between features
fresh:{[]
    system"rm -rf ",idbDir,"/stage ",idbDir,"/wip ",idbDir,"/.saver ",idbDir,"/quarantine ",hdbDir,"/2* ",hdbDir,"/closed$ ",hdbDir,"/stage$ ",hdbDir,"/lease$ ",logDir,"/*";
    system"mkdir -p '",hdbDir,"/closed$'"; (` sv hdb,(`$"closed$"),`.migrated) 0: enlist "at=test";
    TPD::2026.01.05; TPI::0; TPL::`; TPEPOCH::0; TPISSUED::(`long$())!`symbol$(); TPERR::""; TPUP::1b; LOGS::(); HDBFAIL::0b;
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
// (N6: the retry used to claim and register again each time, a new epoch every two seconds; the WDB now sees before the claim that it would be refused)
.ut.match["nothing is flushed while refused: the timer only retries the connect, and the retry claims nothing"; {NOW::NOW+0D00:00:05; .wdb.i.tick[]; (.wdb.registered; .wdb.ahead[]; count REG; count CLAIM; TPEPOCH)}; (0b; 1b; 0; 0; 0)];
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
// (N6: each of these reconnects used to claim and be refused again — (6; 6) here. With no day due for recovery the WDB now sees before the claim that the registration would be refused.)
.ut.match["five reconnects, 2 s apart: none runs the recovery again, and none claims (the one claim and the one refused registration are the first connect's)"; {
    do[5; NOW::NOW+0D00:00:02; .wdb.i.tick[]];
    (count CLAIM; count REG; TRIES; TPEPOCH)}; (1; 1; enlist 2026.01.04; 1)];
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
keepAlive:.wdb.i.pidState; keepCmd:.wdb.i.cmdOf;      / (F3: the seam is .wdb.i.pidState, `alive`gone`unknown; it was .wdb.i.pidAlive, a boolean)
.wdb.i.pidState:{[pid] `alive}; CMD:"q /stack/components/intraday-writedown/src/wdb.q -p 5099 -tpPort 5010 -procName WDB";
.wdb.i.cmdOf:{[pid] CMD};
.ut.true["another instance, this host, alive, a wdb.q listening on the recorded port: a rival"; {.wdb.i.rival SV base}];
.ut.false["a wdb.q on ANOTHER port has that pid (the pid was reused by another stack's WDB): not a rival"; {CMD::"q /other/stack/components/intraday-writedown/src/wdb.q -p 6017 -tpPort 6010 -procName WDB"; .wdb.i.rival SV base}];
.ut.false["a port that only starts with the recorded one does not match"; {CMD::"q /stack/src/wdb.q -p 50990 -tpPort 5010"; .wdb.i.rival SV base}];
.ut.false["the pid belongs to something that is not a wdb.q"; {CMD::"q /stack/core/src/rdb.q -p 5099"; .wdb.i.rival SV base}];
.ut.false["the pid is gone"; {CMD::"q /stack/src/wdb.q -p 5099 -tpPort 5010"; .wdb.i.pidState:{[pid] `gone}; r:.wdb.i.rival SV base; .wdb.i.pidState:{[pid] `alive}; r}];
.ut.false["the record carries THIS process's port: the WDB it names cannot be alive (this one holds its port)"; {.wdb.i.rival SV @[base; `port; :; 5017]}];
.ut.false["another host (or another pid namespace of this host name): never judged by a pid"; {.wdb.i.rival SV @[base; `hostTag; :; "elsewhere+ns1"]}];
.ut.false["this process's own record"; {.wdb.i.rival SV @[base; `instance; :; .wdb.instance]}];
.ut.false["no record"; {system"rm -f ",idbDir,"/.saver"; .wdb.i.rival .wdb.i.readSaver[]}];
.ut.match["a record of an earlier build (no port, no host tag) is judged by host, pid and wdb.q"; {(.wdb.i.rival SV `port`hostTag _ base; .wdb.i.rival SV @[`port`hostTag _ base; `host; :; `elsewhere])}; 10b];
.ut.match["a rival alive on this host: the connect leaves the role to it WITHOUT asking the TP, and recovers nothing"; {
    fresh[]; mkLog[2026.01.04; tm each til 2]; TPL::mkLog[2026.01.05; ()]; TPI::0; SV base;
    r:.wdb.connect[];
    (r; count CLAIM; .part.closed[hdb;2026.01.04]; .wdb.h; logged[`warn; "The saver on record, WDB-other-1 (pid 4242), is alive on this host*"])}; (`refused; 0; 0b; 0Ni; 1b)];
.wdb.i.pidState:keepAlive; .wdb.i.cmdOf:keepCmd;
// The same with a REAL process: a q started from a file named wdb.q with -p <port>, as the
// launcher starts a WDB. The earlier guard (ps -p <pid> ... | grep wdb.q || true, through q's
// system) captured nothing of that command list, so it never saw a live saver at all; and had it
// worked, any wdb.q holding a reused pid would have blocked the start (S3-8).
qbin:$[(count .z.X) and count first .z.X; first .z.X; "q"];
system"mkdir -p ",tmp,"/stack/src"; (hsym `$tmp,"/stack/src/wdb.q") 0: enlist "/ stands for a WDB process: idles until it is stopped";
system"p 0W"; RPORT:`long$system"p"; system"p 0";                       / a free port, released for the child
OTHER:"J"$first system "env ",qbin," ",tmp,"/stack/src/wdb.q -p ",string[RPORT]," -q < /dev/null > /dev/null 2>&1 & echo $!";
system"sleep 0.5";
.ut.true["(the child is up and its command line is a wdb.q on its port)"; {(`alive~.wdb.i.pidState OTHER) and (.wdb.i.cmdOf OTHER) like "*stack/src/wdb.q -p ",string[RPORT],"*"}];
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
    `wdb_registered`wdb_epoch`wdb_lease_generation`wdb_lease_waiting`wdb_lease_error`wdb_refused_unknown`wdb_state`wdb_watermark_index`wdb_int_partitions`wdb_rows_in_memory`wdb_last_flush_age_seconds`wdb_enum_ms`wdb_unclosed_days`wdb_incomplete_days`wdb_ahead`wdb_eod_failed`wdb_hdb_reload_failures_total`wdb_flush_interval_minutes];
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

// ── N2: the saver lease ───────────────────────────────────────────────────
// The tickerplant holds "who is the saver" in memory only. One that restarts while WDB A is in
// the middle of a recovery or a merge accepts the claim of a WDB B on another host (the .saver
// check is same-host by design), and B recovered and merged the same days. And a holder that
// hung, was evicted and came back was checked only at the START of a commit or a merge. The
// lease under <HDB_DIR>/lease$ (core/utils/part.q) is the durable half: taken with link(2),
// rewritten by the heartbeat, checked before every step that changes a live path.
.ut.feature "N2: the saver lease — taken with the claim, rewritten by the heartbeat";
leaseDir:hdbDir,"/lease$";
leaseFiles:{[] e:@[key; hsym `$leaseDir; ()]; $[11h=type e; asc e; `symbol$()]};
lease:{[] .part.lease.read[hdb; `wdb]};
// the lease of ANOTHER WDB, written as that process would (key=value text, generation `gen`)
OTHER:`instance`procName`host`hostTag`pid`port`epoch`state`ttlMs`seq`at!("WDB-other-1"; "WDB"; "otherhost"; "otherhost+ns7"; "4242"; "5017"; "9"; "idle"; "30000"; "0"; "x");
otherLease:{[gen;d] system"mkdir -p '",leaseDir,"'"; (hsym `$leaseDir,"/wdb.",-10#"0000000000",string gen) 0: {string[x],"=",y}'[key d; value d];};
fresh[];
TPL:mkLog[2026.01.05; tm each til 2]; TPI:2;
.ut.match["the first connect finds no lease, claims, and takes generation = the epoch of its claim"; {r:.wdb.connect[]; L:lease[]; (r; .wdb.leaseGen; .wdb.epoch; leaseFiles[]; L`gen; (L`instance)~string .wdb.instance; L`state; L`ttlMs; L[`hostTag]~.part.hostTag[]; SETTLED)};
    (`ok; 1; 1; enlist `$"wdb.0000000001"; 1; 1b; "idle"; "30000"; 1b; `long$())];
.ut.match[".wdb.status[] and the metrics carry it"; {s:.wdb.status[]; m:.metrics.collectors[`wdb][]; (s`lease`leaseWaiting; exec mval from m where mname in `wdb_lease_generation`wdb_lease_waiting)}; ((1; 0b); (1; 0b))];
.ut.match["the timer rewrites the lease at a third of WDB_SAVER_TIMEOUT_MS: the seq moves, which is how a watcher on another host tells a live holder without comparing clocks"; {
    a:"J"$lease[]`seq; NOW::NOW+0D00:00:05; .wdb.i.tick[]; b:"J"$lease[]`seq; NOW::NOW+0D00:00:06; .wdb.i.tick[]; c:"J"$lease[]`seq; (b=a; c>b)}; 11b];
.ut.match["a busy state is written at once, with the busy limit (the tickerplant's rule), and idle again as soon as it ends"; {
    .wdb.i.setState `merging; a:lease[]`state`ttlMs; .wdb.i.setState `idle; (a; lease[]`state`ttlMs)}; (("merging"; "1800000"); ("idle"; "30000"))];
.ut.match["a lease file removed by hand is taken again at the same generation, not treated as a replacement"; {
    system"rm -rf '",leaseDir,"'"; LOGS::(); live tm 2; .wdb.cut[2026.01.05; 3];
    (leaseFiles[]; .wdb.wmark 2026.01.05; logged[`warn; "The saver lease of generation 1 is gone*taking it again"])}; (enlist `$"wdb.0000000001"; 3; 1b)];
.ut.match["a reconnect of the holder (the tickerplant restarted and forgot everything) takes a NEW generation above its own and removes the old one"; {
    TPL::mkLog[2026.01.05; tm each til 3]; TPI::3; .wdb.i.drop[]; TPEPOCH::0; TPISSUED::(`long$())!`symbol$(); NOW::NOW+0D00:00:03; .wdb.i.tick[];
    ((last CLAIM)`lastEpoch; .wdb.epoch; .wdb.leaseGen; leaseFiles[]; .wdb.registered; SETTLED)}; (1; 2; 2; enlist `$"wdb.0000000002"; 1b; `long$())];

.ut.feature "N2: a holder that was replaced stops before EVERY step that changes a live path, not only at the start of a merge";
// "Another WDB took over": a higher generation appears while this process is busy (it hung and
// was evicted, or the tickerplant restarted and a WDB elsewhere watched the lease out). The
// take-over is injected at the n-th lease check of the operation.
G:0; TAKEAT:0N; GK:.wdb.i.guard;
.wdb.i.guard:{[] G+::1; if[G=TAKEAT; otherLease[50; @[OTHER; `epoch; :; "50"]]]; GK[]};
takeAt:{[n] G::0; TAKEAT::n;};
// a sealed day of two tables, staged by this process as the saver
sealed2:{[d]
    fresh[]; TPD::d+1; TPL::mkLog[d+1; ()]; TPI::0; r:.wdb.connect[];
    mk[d; `symbol$()];
    (` sv stageDir[d],(`$"0000000000_0_4_end"),`trade,`) set .Q.en[hdb] flip `time`sym`price!flip (tm each til 3)[;2];
    (` sv stageDir[d],(`$"0000000000_0_4_end"),`quote,`) set .Q.en[hdb] flip `time`sym`bid!raze each flip (qm each til 2)[;2];
    r
 };
// What ends a replaced holder is .ra.fatal: the process exits at the check. Here .ra.fatal signals, so the merge "fails" and the next check signals again.
md:{[d] @[{.wdb.mergeDay[x; 1b; ""]}; d; {[e] $[.ut.like[e; "This WDB (WDB-test-*, lease generation 1) was replaced as the saver by WDB-other-1 (lease generation 50): stopping before it writes"]; `stopped; `$e]}]};
.ut.match["(the merge of such a day into a new date asks six times: 1 as it says `merging in the lease, 2 at the start, 3 before the rename that exposes the date, 4 before the closure record, 5 before the staging is removed, 6 as it says `idle)"; {
    sealed2 2026.01.05; takeAt 0N; r:md 2026.01.05; (r; G; count hdbT[2026.01.05;`trade]; count hdbT[2026.01.05;`quote]; key stageDir 2026.01.05)}; (`closed; 6; 3; 2; ())];
.ut.match["replaced during the build (after the check at the start): the date is NOT renamed into the HDB — no partition, no closure record, the staging intact"; {
    sealed2 2026.01.05; takeAt 3; LOGS::(); r:md 2026.01.05;
    (r; G; key ` sv hdb,`2026.01.05; .part.closed[hdb;2026.01.05]; partNames 2026.01.05)};
    (`stopped; 4; (); 0b; enlist `$"0000000000_0_4_end")];
.ut.match["... the check at the start, the only one the merge had, catches a take-over that came before it"; {
    sealed2 2026.01.05; takeAt 2; r:md 2026.01.05; (r; key ` sv hdb,`2026.01.05; .part.closed[hdb;2026.01.05])}; (`stopped; (); 0b)];
.ut.match["replaced after the tables are in the HDB and before the closure record: the record is NOT written (the day stays unclosed for the new saver), the staging intact"; {
    sealed2 2026.01.05; takeAt 4; r:md 2026.01.05;
    (r; count hdbT[2026.01.05;`trade]; .part.closed[hdb;2026.01.05]; partNames 2026.01.05)}; (`stopped; 3; 0b; enlist `$"0000000000_0_4_end")];
.ut.match["replaced after the closure record and before the staging is removed: the staging is NOT deleted under the new saver"; {
    sealed2 2026.01.05; takeAt 5; r:md 2026.01.05;
    (r; .part.complete[hdb;2026.01.05]; partNames 2026.01.05)}; (`stopped; 1b; enlist `$"0000000000_0_4_end")];
.ut.match["a date that exists already is committed table by table: the check comes before EACH table, so a holder replaced after the first one (quote) does not place the second (trade)"; {
    sealed2 2026.01.05;
    system"mkdir -p ",hdbDir,"/2026.01.05";                                 / the date is there (another writer's table lives in it)
    takeAt 4; r:md 2026.01.05;                                             / 3 before quote, 4 before trade
    t:key ` sv hdb,`2026.01.05;
    (r; t inter `trade`quote; .part.closed[hdb;2026.01.05]; partNames 2026.01.05)}; (`stopped; enlist `quote; 0b; enlist `$"0000000000_0_4_end")];
.ut.match["replaced while an int-partition was being built: the rename that would publish it is not made and the rows stay in memory (the build stays under wip/ for the sweep, as after a crash: a replaced holder removes nothing)"; {
    fresh[]; TPL::mkLog[2026.01.05; tm each til 2]; TPI::2; .wdb.connect[]; live tm 2;
    takeAt 2; r:@[{.wdb.commitPart[2026.01.05; 0; 3; 0b; .wdb.i.live[]]; `committed}; (::); {x}];
    (r like "This WDB (WDB-test-*, lease generation 1) was replaced as the saver by WDB-other-1 (lease generation 50): stopping before it writes"; partNames 2026.01.05; count trade; count key ` sv idb,`wip)}; (1b; `symbol$(); 3; 1)];
.ut.match["the staging of a day found closed (.wdb.i.dropClosedStaging) is not removed by a holder that was replaced"; {
    sealed2 2026.01.05; takeAt 0N; md 2026.01.05;
    mk[2026.01.05; enlist `$"0000000000_0_4_end"];                          / the staging is back (a crash between the record and the cleanup)
    takeAt 1; r:@[{.wdb.i.dropClosedStaging[]; `dropped}; (::); {`stopped}];
    (r; partNames 2026.01.05)}; (`stopped; enlist `$"0000000000_0_4_end")];
.ut.match["the heartbeat is a check too: a replaced holder stops at its next beat, between two tables of a merge"; {
    fresh[]; .wdb.connect[]; otherLease[50; @[OTHER; `epoch; :; "50"]]; takeAt 0N; NOW::NOW+0D00:00:02;
    r:@[{.wdb.i.beat[]; "beat"}; (::); {x}]; .ut.like[r; "This WDB*was replaced as the saver by WDB-other-1*"]}; 1b];
.ut.match["core/utils/part.q asks the same check (.part.guard) and a writer with no guard set is not asked anything"; {
    (.part.guard~{[] .wdb.i.guard[]}; any (read0 hsym `$.ut.home,"/core/utils/part.q") like "if?not `guard in key `.part; .part.guard:{??}?;")}; 11b];
.wdb.i.guard:GK;

.ut.feature "N2: another WDB's lease is taken over only when its holder is known to be gone";
// A past day nobody closed is on disk throughout: "touches nothing" means it stays unclosed.
other:{[d] fresh[]; mkLog[2026.01.04; tm each til 3]; TPL::mkLog[2026.01.05; tm each til 2]; TPI::2; otherLease[9; OTHER,d]; LOGS::();};
untouched:{[] (.part.closed[hdb;2026.01.04]; key ` sv hdb,`2026.01.04; count CLAIM; count REG; .wdb.held; .wdb.i.claimed; (.wdb.i.readSaver[])~(`symbol$())!())};
.wdb.i.pidState:{[pid] `alive}; CMD:"q /stack/components/intraday-writedown/src/wdb.q -p 5099 -tpPort 5010"; .wdb.i.cmdOf:{[pid] CMD};
.ut.match["a holder on ANOTHER host, and a tickerplant that restarted (its epoch 0 is below the lease's 9): this WDB claims nothing and touches nothing"; {
    other ()!(); r:.wdb.connect[]; (r; .wdb.leaseWaiting; untouched[]; TPEPOCH; leaseFiles[])}; (`refused; 1b; (0b; (); 0; 0; 0b; 0b; 1b); 0; enlist `$"wdb.0000000009")];
.ut.true["... and says why, and how long it will watch, and what the operator can do"; {logged[`warn; "The saver lease (generation 9) is held by WDB-other-1 on otherhost (state idle) and the tickerplant cannot vouch for it (its epoch is 0: it restarted): claiming nothing*30000 ms*.wdb.breakLease*"]}];
.ut.match["it goes on watching at every reconnect without claiming (no epoch is used up, .saver is not written) and without repeating the warning"; {
    LOGS::(); do[5; NOW::NOW+0D00:00:02; .wdb.i.tick[]]; (untouched[]; TPEPOCH; sum (msg each LOGS[;1]) like "The saver lease*"; (.wdb.status[])`leaseWaiting)}; ((0b; (); 0; 0; 0b; 0b; 1b); 0; 0i; 1b)];
.ut.match["a holder that is alive rewrites its lease: every change restarts the watch, however long it has run"; {
    NOW::NOW+0D00:00:15; otherLease[9; @[OTHER; `seq; :; "1"]]; .wdb.i.tick[];        / 25 s in: the seq moved
    NOW::NOW+0D00:00:25; .wdb.i.tick[];                                              / 50 s since the first look, 25 s since the change
    (untouched[]; .wdb.leaseWaiting)}; ((0b; (); 0; 0; 0b; 0b; 1b); 1b)];
.ut.match["unchanged for the holder's own limit (30 s, idle): the lease is taken over — claim, generation above it, the settle wait, and only then the recovery"; {
    NOW::NOW+0D00:00:06; .wdb.i.tick[];
    (.wdb.registered; .wdb.leaseWaiting; (last CLAIM)`lastEpoch; .wdb.epoch; .wdb.leaseGen; leaseFiles[]; SETTLED; .part.complete[hdb;2026.01.04]; (last ATCLAIM)`unclosed;
     logged[`warn; "Saver lease taken over from WDB-other-1 (generation 9, stale): generation 10. Waiting 2000 ms*"])};
    (1b; 0b; 9; 10; 10; enlist `$"wdb.0000000010"; enlist 2000; 1b; enlist 2026.01.04; 1b)];
.ut.match["a holder that says it is merging is watched for the busy limit it wrote (30 minutes): not taken at 30 s, not at 29 minutes, taken at 30"; {
    other `state`ttlMs!("merging"; "1800000"); a:.wdb.connect[];
    NOW::NOW+0D00:00:31; .wdb.i.tick[]; b:.wdb.leaseWaiting;
    NOW::NOW+0D00:28:28; .wdb.i.tick[]; c:(.wdb.leaseWaiting; count CLAIM);
    NOW::NOW+0D00:01:02; .wdb.i.tick[];
    (a; b; c; .wdb.registered; .wdb.leaseGen; .part.complete[hdb;2026.01.04])}; (`refused; 1b; (1b; 0); 1b; 10; 1b)];
// a tickerplant that did not restart since it handed generation 9 to WDB-other-1
handed9:{[] TPEPOCH::9; TPISSUED::(enlist 9)!enlist `$"WDB-other-1";};
.ut.match["the tickerplant can vouch for a lease it handed out itself (that generation, to that WDB: it did not restart): its own rule decides, at once — here it has lost that holder and accepts"; {
    other ()!(); handed9[]; r:.wdb.connect[]; (r; .wdb.leaseGen; SETTLED; .part.complete[hdb;2026.01.04]; logged[`warn; "Saver lease taken over from WDB-other-1 (generation 9, vouched)*"])}; (`ok; 10; enlist 2000; 1b; 1b)];
.ut.match["... and while it still hears that holder it refuses the claim: nothing is touched and the lease stays the holder's"; {
    other ()!(); handed9[]; TPERR::"saver: WDB (WDB-other-1) is registered and was heard 120 ms ago"; r:.wdb.connect[]; TPERR::"";
    (r; .part.closed[hdb;2026.01.04]; leaseFiles[]; .wdb.leaseGen; count CLAIM)}; (`refused; 0b; enlist `$"wdb.0000000009"; 0N; 1)];
.ut.match["a holder that ran on THIS host and is gone (its pid is dead) is no obstacle, restarted tickerplant or not: no watch, no settle wait"; {
    other enlist[`hostTag]!enlist .part.hostTag[]; .wdb.i.pidState:{[pid] `gone}; r:.wdb.connect[]; .wdb.i.pidState:{[pid] `alive};
    (r; .wdb.leaseGen; SETTLED; .part.complete[hdb;2026.01.04])}; (`ok; 10; `long$(); 1b)];
.ut.match["... nor one whose pid now belongs to something that is not a wdb.q, nor one that listened on the port this process holds"; {
    other enlist[`hostTag]!enlist .part.hostTag[]; CMD::"q /stack/core/src/rdb.q -p 5017"; a:.wdb.i.leaseDead lease[]; CMD::"q /stack/components/intraday-writedown/src/wdb.q -p 5099 -tpPort 5010";
    b:.wdb.i.leaseDead lease[]; other `hostTag`port!(.part.hostTag[]; "5099"); c:.wdb.i.leaseDead lease[];
    (a; b; c)}; 110b];
.ut.match["a holder alive on this host under another port is watched like any other (a pid on another host or in another container is never probed)"; {
    other `hostTag`port!(.part.hostTag[]; "5099"); r:.wdb.connect[]; other ()!(); .wdb.i.pidState:{[pid] `gone}; d:.wdb.i.leaseDead lease[]; .wdb.i.pidState:{[pid] `alive}; (r; d)}; (`refused; 0b)];
.ut.match["a holder that released its lease when it stopped (exit or SIGTERM) is no obstacle on any host"; {
    other `state`ttlMs!("released"; "0"); r:.wdb.connect[]; (r; .wdb.leaseGen; SETTLED; .part.complete[hdb;2026.01.04])}; (`ok; 10; `long$(); 1b)];
.ut.match["... which is what a stopping WDB writes (.wdb.i.leaseRelease, installed over .z.exit), and only into a lease it still holds"; {
    .wdb.i.leaseRelease[]; a:lease[]`state`ttlMs`gen;
    otherLease[50; OTHER]; .wdb.i.leaseRelease[]; (a; lease[]`state`gen)}; (("released"; enlist "0"; 10); ("idle"; 50))];
.ut.match["the operator's override, for a holder known to be dead on another host: .wdb.breakLease[] takes the lease at the next connect (with the settle wait)"; {
    other `state`ttlMs!("merging"; "1800000"); a:.wdb.connect[]; b:.wdb.breakLease[]; NOW::NOW+0D00:00:03; .wdb.i.tick[];
    (a; b; .wdb.registered; .wdb.leaseGen; SETTLED; .wdb.i.leaseForce; logged[`warn; "Saver lease taken over from WDB-other-1 (generation 9, forced)*"])}; (`refused; "WDB-other-1"; 1b; 10; enlist 2000; 0b; 1b)];
.ut.match["two WDBs cannot both take one generation: when the generation of the accepted claim exists already (another WDB linked it) this one leaves the role and touches nothing"; {
    other ()!(); handed9[]; keep:.wdb.i.leaseTake; .wdb.i.leaseTake:{[k;g] otherLease[g; @[OTHER; `instance; :; "WDB-third-1"]]; k g}[keep];
    r:.wdb.connect[]; .wdb.i.leaseTake:keep;
    (r; .wdb.leaseGen; .wdb.held; .part.closed[hdb;2026.01.04]; (lease[])`instance; logged[`warn; "The saver lease of generation 10 could not be taken*"])}; (`refused; 0N; 0b; 0b; "WDB-third-1"; 1b)];
.ut.match["a lease taken by a third WDB during the settle wait is honoured too"; {
    other ()!(); handed9[]; keep:.wdb.i.settle; .wdb.i.settle:{[ms] otherLease[60; @[OTHER; `instance; :; "WDB-third-1"]];};
    r:.wdb.connect[]; .wdb.i.settle:keep; (r; .wdb.leaseGen; .part.closed[hdb;2026.01.04])}; (`refused; 0N; 0b)];
// L1. A claim the tickerplant accepted raises its epoch above every lease on disk (the epoch is one above the claimer's lastEpoch). When the
// lease is then NOT taken, the epoch stays there: "epoch at or above the generation" took that for "handed it out" and the live holder's lease
// went at the next attempt, after the settle wait alone, whatever its busy limit.
.ut.match["L1: after 'the generation was linked by a third WDB' the tickerplant's epoch (10) is AT that WDB's generation, but it handed 10 to THIS process: it does not vouch, the third WDB's lease is watched"; {
    other ()!(); handed9[]; keep:.wdb.i.leaseTake; .wdb.i.leaseTake:{[k;g] otherLease[g; @[OTHER; `instance; :; "WDB-third-1"]]; k g}[keep];
    a:.wdb.connect[]; .wdb.i.leaseTake:keep; n:count CLAIM; LOGS::();
    NOW::NOW+0D00:00:03; .wdb.i.tick[];
    (a; TPEPOCH; TPISSUED[10]~.wdb.instance; .wdb.leaseWaiting; count[CLAIM]-n; .wdb.leaseGen; .wdb.held; (lease[])`instance`gen; leaseFiles[]; .part.closed[hdb;2026.01.04]; SETTLED;
     logged[`warn; "The saver lease (generation 10) is held by WDB-third-1 on otherhost (state idle) and the tickerplant cannot vouch for it (its epoch is 10: it did not hand that generation to that WDB): claiming nothing*"])};
    (`refused; 10; 1b; 1b; 0; 0N; 0b; ("WDB-third-1"; 10); `$("wdb.0000000009"; "wdb.0000000010"); 0b; `long$(); 1b)];
.ut.match["L1: a holder that rewrote its lease between the look before the claim and the look after it (alive, merging): the claim is given back, and its raised epoch (10 > 9) vouches for nothing at any later attempt"; {
    other `state`ttlMs!("merging"; "1800000"); a:.wdb.connect[];                    / a restarted tickerplant: watch
    NOW::NOW+0D00:30:01;                                                            / unchanged for the busy limit: stale at the next look
    keep:tpClaim; tpClaim::{[k;w] r:k w; otherLease[9; @[OTHER; `state`ttlMs`seq; :; ("merging"; "1800000"; "7")]]; r}[keep];    / ... and the holder rewrites it while the claim is in flight
    .wdb.i.tick[]; tpClaim::keep;
    b:(count CLAIM; TPEPOCH; .wdb.held; .wdb.leaseGen; .wdb.leaseWaiting; leaseFiles[]);
    do[5; NOW::NOW+0D00:00:03; .wdb.i.tick[]];                                      / the old rule: epoch 10 >= generation 9, "vouched", taken after 2 s
    NOW::NOW+0D00:29:00; .wdb.i.tick[];                                             / still inside the holder's 30 minutes since its rewrite
    (a; b; count CLAIM; .wdb.leaseGen; .wdb.leaseWaiting; leaseFiles[]; .part.closed[hdb;2026.01.04]; SETTLED; any (msg each LOGS[;1]) like "Saver lease taken over*")};
    (`refused; (1; 10; 0b; 0N; 1b; enlist `$"wdb.0000000009"); 1; 0N; 1b; enlist `$"wdb.0000000009"; 0b; `long$(); 0b)];
.ut.match["... the holder's own limit still ends the watch: unchanged for 30 minutes since that rewrite, the lease is taken as stale (not vouched)"; {
    NOW::NOW+0D00:01:02; .wdb.i.tick[];
    (.wdb.registered; .wdb.leaseGen; SETTLED; logged[`warn; "Saver lease taken over from WDB-other-1 (generation 9, stale): generation 11.*"])}; (1b; 11; enlist 2000; 1b)];
.ut.match["L1: .wdb.i.vouches — the generation AND the instance must be on the tickerplant's record; an epoch at or above the generation is not enough, and a tickerplant that keeps no record (an older tp-ext.q) vouches for nothing"; {
    L:`gen`instance!(9; "WDB-other-1"); S:{`epoch`date`idx`logging`held`issued!(x; 2026.01.05; 0; 1b; 0b; y)};
    (.wdb.i.vouches[S[9; (enlist 9)!enlist `$"WDB-other-1"]; L];
     .wdb.i.vouches[S[50; (enlist 9)!enlist `$"WDB-third-1"]; L];                   / that generation went to another WDB
     .wdb.i.vouches[S[50; 10 11!`$("WDB-other-1"; "WDB-other-1")]; L];              / it handed that WDB other generations, not this one
     .wdb.i.vouches[S[50; (`long$())!`symbol$()]; L];                               / it restarted (or the record dropped that epoch)
     .wdb.i.vouches[`epoch`date`idx`logging`held!(50; 2026.01.05; 0; 1b; 0b); L])}; 10000b];

// L2. The lease was rewritten from the timer only while the role was held at the tickerplant, and the timer returned before that when there
// was no tickerplant: a live idle holder's lease stood still for the length of a tickerplant outage.
.ut.feature "L2: a holder that has lost the tickerplant keeps its lease alive; one that was replaced meanwhile stands down";
seqOf:{[] "J"$(lease[])`seq};
.ut.match["a registered idle holder loses the tickerplant for two minutes: its lease is rewritten every 10 s all the while (a watcher's 30 s never run out), and it is still its own, idle"; {
    fresh[]; .wdb.connect[]; g:.wdb.leaseGen; s0:seqOf[]; TPUP::0b; .wdb.i.onDisconnect[];
    gaps:{[x] NOW::NOW+0D00:00:10; t0:(lease[])`seq; .wdb.i.tick[]; not t0~(lease[])`seq} each til 12;
    L:lease[]; (.wdb.held; null .wdb.h; all gaps; seqOf[]>=s0+12; L`gen; (L`instance)~string .wdb.instance; L`state; L`ttlMs; g)};
    (0b; 1b; 1b; 1b; 1; 1b; "idle"; "30000"; 1)];
.ut.match["... no more often than a third of the limit: ticks a second apart rewrite nothing"; {
    s0:seqOf[]; do[5; NOW::NOW+0D00:00:01; .wdb.i.tick[]]; seqOf[]-s0}; 0];
.ut.match["when the tickerplant is back the holder claims again and takes a new generation above its own: no watch, no settle wait"; {
    TPUP::1b; NOW::NOW+0D00:00:03; .wdb.i.tick[]; (.wdb.registered; .wdb.leaseGen; SETTLED; leaseFiles[])}; (1b; 2; `long$(); enlist `$"wdb.0000000002")];
.ut.match["a holder without the tickerplant that finds a HIGHER generation (the tickerplant, having lost it, let another WDB in) gives the lease up and stays: it does not exit, and writes nothing without a lease"; {
    TPUP::0b; .wdb.i.onDisconnect[]; otherLease[50; @[OTHER; `epoch; :; "50"]]; LOGS::(); NOW::NOW+0D00:00:11;
    r:@[{.wdb.i.tick[]; `stays}; (::); {x}];
    w:@[{.wdb.commitPart[2026.01.05; 0; 1; 0b; enlist[`trade]!enlist ([] time:1#0D09:00; sym:1#`A; price:1#1f)]; `wrote}; (::); {x}];
    (r; .wdb.leaseGen; logged[`warn; "While this WDB (WDB-test-*, lease generation 2) had no tickerplant the saver lease was taken by WDB-other-1 (generation 50): giving it up*"];
     .ut.like[w; "saver: this WDB*holds no saver lease: nothing is written"]; partNames 2026.01.05; (lease[])`gen)};
    (`stays; 0N; 1b; 1b; `symbol$(); 50)];
.ut.match["... while one that HOLDS the role and finds a higher generation still stops there (the fence of a holder that hung and resumed is unchanged)"; {
    fresh[]; .wdb.connect[]; otherLease[50; @[OTHER; `epoch; :; "50"]]; NOW::NOW+0D00:00:11;
    r:@[{.wdb.i.tick[]; "ticked"}; (::); {x}]; .ut.like[r; "This WDB*was replaced as the saver by WDB-other-1*"]}; 1b];
.ut.match["a lease removed by hand under a holder without the tickerplant is left alone (the next claim takes a new generation), and nothing fails"; {
    fresh[]; .wdb.connect[]; TPUP::0b; .wdb.i.onDisconnect[]; system"rm -rf '",leaseDir,"'"; NOW::NOW+0D00:00:11;
    r:@[{.wdb.i.tick[]; `ok}; (::); {x}]; TPUP::1b; NOW::NOW+0D00:00:03; .wdb.i.tick[]; (r; .wdb.registered; .wdb.leaseGen; leaseFiles[])}; (`ok; 1b; 2; enlist `$"wdb.0000000002")];

// ── v2 review F1, F2, F3 and the L2 decision ──────────────────────────────
// F3. "Its process is dead" was `kill -0 failed` or `ps shows no wdb.q`. kill -0 also fails (EPERM) for a live process of another user, and
// ps says nothing where it is absent or may not look (a minimal image, hidepid): a live holder on this host was `dead`, and a `dead` holder
// is taken over at once, with no watch and no settle wait.
.ut.feature "F3: a holder on this host is dead only on positive evidence; a pid that cannot be examined is not dead";
REALPID:keepAlive; REALCMD:keepCmd;                        / the real .wdb.i.pidState and .wdb.i.cmdOf (saved in S3-8)
GONEPID:"J"$first system"sh -c 'echo $$'";
.ut.match["the real probe: this process is `alive, a pid that is gone is `gone, a null or non-positive pid is `unknown"; {(REALPID .z.i; REALPID GONEPID; REALPID 0N; REALPID 0; REALPID -1)}; `alive`gone`unknown`unknown`unknown];
// pid 1 is root's on every host: for any other user kill -0 fails with EPERM, the very case of the finding (as root it succeeds: `alive either way)
.ut.match["a process this user may not signal (pid 1: kill -0 fails with 'Operation not permitted') EXISTS: it is `alive, not gone"; {REALPID 1}; `alive];
.ut.match["... the two failures of kill -0 are told apart by what the kernel said: ESRCH is `gone, EPERM is `alive (as any user but root), neither is `unknown"; {
    a:first system"(LC_ALL=C kill -0 ",string[GONEPID]," 2>&1; echo rc=$?)"; b:system"(LC_ALL=C kill -0 1 2>&1; echo rc=$?)";
    (lower[a] like "*no such process*"; ("rc=0"~last b) or lower[first b] like "*not permitted*")}; 11b];
NOBIN:tmp,"/nobin"; system"mkdir -p ",NOBIN; PATH0:getenv`PATH;
.ut.match["where ps is absent (a PATH without it, as in a minimal image) the command line of a LIVE pid is \"\" — not known — and what runs there is `unknown, not `other"; {
    .wdb.i.pidState:REALPID; .wdb.i.cmdOf:REALCMD;
    a:(first .wdb.i.procOf .z.i) in `wdb`other;                 / with ps: this test process is positively something
    setenv[`PATH; NOBIN]; r:@[{(.wdb.i.cmdOf .z.i; first .wdb.i.procOf .z.i; first .wdb.i.procOf GONEPID)}; (::); {x}]; setenv[`PATH; PATH0];
    (a; r)}; (1b; (""; `unknown; `gone))];
PST:`alive; .wdb.i.pidState:{[pid] PST}; CMD:"q /stack/components/intraday-writedown/src/wdb.q -p 5099 -tpPort 5010"; .wdb.i.cmdOf:{[pid] CMD};
HERE:{[] other enlist[`hostTag]!enlist .part.hostTag[]};      / a lease of another WDB that ran on THIS host (pid 4242, port 5017... see `other`)
.ut.match[".wdb.i.leaseHolder: `dead needs ESRCH or a command line that is positively not a wdb.q; kill -0 refused or ps silent is `unknown; another host is `remote"; {
    other `hostTag`port!(.part.hostTag[]; "5099"); L:lease[];
    r:{[L;x] PST::x 0; CMD::x 1; .wdb.i.leaseHolder L}[L] each (
        (`gone; "");                                              / ESRCH
        (`alive; "q /stack/core/src/rdb.q -p 5099");              / the pid was reused by something else
        (`unknown; "q /stack/core/src/rdb.q -p 5099");            / kill -0 gave nothing usable, ps is positive
        (`alive; "q /stack/src/wdb.q -p 5099");                   / a wdb.q
        (`unknown; "q /stack/src/wdb.q -p 5099");
        (`alive; "");                                             / EPERM (it exists) and ps says nothing
        (`unknown; ""));                                          / nothing can be told
    PST::`alive; CMD::"q /stack/components/intraday-writedown/src/wdb.q -p 5099 -tpPort 5010";
    (r; .wdb.i.leaseHolder @[L; `hostTag; :; "elsewhere+ns1"]; .wdb.i.leaseDead each (L; @[L; `pid; :; string .z.i]))}; (`dead`dead`dead`alive`alive`unknown`unknown; `remote; 01b)];
.ut.match["a holder on THIS host whose pid exists but cannot be examined (kill -0: EPERM, ps: nothing), tickerplant restarted: NOT dead — nothing is claimed, nothing is touched, it is watched (it used to be taken over at once)"; {
    other `hostTag`port!(.part.hostTag[]; "5099"); CMD::""; r:.wdb.connect[];
    (r; .wdb.leaseWaiting; untouched[]; TPEPOCH; leaseFiles[]; SETTLED)}; (`refused; 1b; (0b; (); 0; 0; 0b; 0b; 1b); 0; enlist `$"wdb.0000000009"; `long$())];
.ut.match["... and the log says so, with what the operator can do"; {
    (logged[`warn; "The saver lease (generation 9) is held by WDB-other-1 on otherhost (state idle) and the tickerplant cannot vouch for it*"];
     logged[`warn; "The holder of that lease ran on this host as pid 4242 and its process cannot be examined from here*it is NOT taken for dead*.wdb.breakLease?? on this process (port 5017)*"])}; 11b];
.ut.match["... the same when nothing at all can be told of the pid (kill -0 unusable, no ps)"; {
    other `hostTag`port!(.part.hostTag[]; "5099"); PST::`unknown; CMD::""; r:.wdb.connect[]; PST::`alive; (r; .wdb.leaseWaiting; count CLAIM)}; (`refused; 1b; 0)];
.ut.match["an unexaminable holder is still subject to the watch: its lease unchanged for its own limit (30 s) is taken over as stale, WITH the settle wait — never as `dead`"; {
    other `hostTag`port!(.part.hostTag[]; "5099"); CMD::""; a:.wdb.connect[];
    NOW::NOW+0D00:00:29; .wdb.i.tick[]; b:(.wdb.leaseWaiting; count CLAIM);
    NOW::NOW+0D00:00:02; .wdb.i.tick[];
    (a; b; .wdb.registered; .wdb.leaseGen; SETTLED; logged[`warn; "Saver lease taken over from WDB-other-1 (generation 9, stale): generation 10. Waiting 2000 ms*"]; .part.complete[hdb;2026.01.04])};
    (`refused; (1b; 0); 1b; 10; enlist 2000; 1b; 1b)];
.ut.match["positive evidence still frees the lease at once: ESRCH, or ps showing that pid as something that is not a wdb.q (no watch, no settle wait)"; {
    other `hostTag`port!(.part.hostTag[]; "5099"); PST::`gone; CMD::""; a:.wdb.connect[]; sa:SETTLED;
    other `hostTag`port!(.part.hostTag[]; "5099"); PST::`alive; CMD::"q /stack/core/src/rdb.q -p 5099"; b:.wdb.connect[];
    CMD::"q /stack/components/intraday-writedown/src/wdb.q -p 5099 -tpPort 5010"; (a; sa; b; SETTLED)}; (`ok; `long$(); `ok; `long$())];
// the same pattern in the .saver check (.wdb.i.rival)
SVU:{[] .wdb.i.writeKv[.wdb.saverFile; `epoch`instance`procName`host`hostTag`pid`port`state`at!(9; `$"WDB-other-1"; "WDB"; .z.h; .part.hostTag[]; 4242; 5099; `registered; NOW)]; .wdb.i.readSaver[]};
.ut.match[".wdb.i.rivalState: the saver on record on this host is `yes when a wdb.q runs there on its port, `no when its pid is gone or runs something else, `unknown when it cannot be examined"; {
    fresh[]; s:SVU[];
    r:{[s;x] PST::x 0; CMD::x 1; (.wdb.i.rivalState s; .wdb.i.rival s)}[s] each ((`alive; "q /stack/src/wdb.q -p 5099 -tpPort 1"); (`gone; ""); (`alive; "q /stack/core/src/rdb.q -p 5099"); (`alive; ""); (`unknown; ""));
    PST::`alive; CMD::"q /stack/components/intraday-writedown/src/wdb.q -p 5099 -tpPort 5010"; r}; ((`yes; 1b); (`no; 0b); (`no; 0b); (`unknown; 0b); (`unknown; 0b))];
.ut.match["a saver on record here that cannot be examined, and NO lease to judge it by (a record of a build that kept none): nothing is claimed, the log says why and names .wdb.breakLease[]"; {
    fresh[]; mkLog[2026.01.04; tm each til 3]; TPL::mkLog[2026.01.05; ()]; TPI::0; SVU[]; CMD::""; LOGS::();
    r:.wdb.connect[]; do[5; NOW::NOW+0D00:00:02; .wdb.i.tick[]];
    (r; count CLAIM; TPEPOCH; .part.closed[hdb;2026.01.04]; leaseFiles[]; sum .ut.like[;"The saver on record, WDB-other-1 (pid 4242), ran on this host and its process cannot be examined*NOT taken for dead*.wdb.breakLease?? on this process (port 5017)*"] each msg each LOGS[;1])};
    (`refused; 0; 0; 0b; `symbol$(); 1i)];
.ut.match["... the operator, who knows it is dead, says so: .wdb.breakLease[] lets the next connect claim, and the day is recovered"; {
    b:.wdb.breakLease[]; NOW::NOW+0D00:00:03; .wdb.i.tick[]; CMD::"q /stack/components/intraday-writedown/src/wdb.q -p 5099 -tpPort 5010";
    (b; .wdb.registered; .wdb.leaseGen; .wdb.i.leaseForce; .part.complete[hdb;2026.01.04])}; (""; 1b; 10; 0b; 1b)];       / generation 10: above the epoch 9 on record in .saver

// L2 (decision of 2026-12-04, the safe side): a holder that is ALIVE and not heard by this tickerplant — the tickerplant restarted and the holder
// cannot reach it, or reaches another — keeps its lease for as long as it runs. No timeout takes it; the operator's .wdb.breakLease[] does,
// and the standby's log must say so with the call.
.ut.feature "L2: a live holder cut off from a restarted tickerplant is never taken over by a timeout; the log names .wdb.breakLease[]";
ALIVEMSG:"The saver lease (generation 9) is held by WDB-other-1 on otherhost and that WDB is ALIVE: it rewrote its lease while this WDB watched (seq *). The tickerplant cannot vouch for it (its epoch is 0: it restarted)*no timeout takes a live holder's lease*call .wdb.breakLease?? on THIS process (port 5017): q) h:hopen 5017; h*";
THECALL:"call .wdb.breakLease[] on THIS process (port 5017): q) h:hopen 5017; h\".wdb.breakLease[]\"";      / the message ends with the call, to be pasted as it is
.ut.match["the holder (another host) rewrites its lease every 10 s for an hour, the tickerplant has restarted: this WDB claims nothing and touches nothing, all hour — 120 times the 30 s that used to hand the lease over"; {
    other ()!(); a:.wdb.connect[];
    w:{[i] NOW::NOW+0D00:00:10; otherLease[9; @[OTHER; `seq; :; string 1+i]]; .wdb.i.tick[]; .wdb.leaseWaiting} each til 360;
    (a; all w; untouched[]; TPEPOCH; leaseFiles[]; SETTLED; any (msg each LOGS[;1]) like "Saver lease taken over*")};
    (`refused; 1b; (0b; (); 0; 0; 0b; 0b; 1b); 0; enlist `$"wdb.0000000009"; `long$(); 0b)];
.ut.true["the first rewrite it sees is said at once: that WDB is alive, why the tickerplant cannot vouch, and the exact call that overrides it"; {
    m:(msg each LOGS[;1]) where LOGS[;0]=`warn; i:first where m like "The saver lease*"; j:first where m like "*that WDB is ALIVE*";
    (.ut.like[m j; ALIVEMSG]) and (THECALL~neg[count THECALL]#m j) and (j=i+1) and .ut.like[m i; "*claiming nothing*"]}];
.ut.match["... and again once a minute for as long as it waits (60 times in the hour, not 360)"; {sum .ut.like[;ALIVEMSG] each msg each LOGS[;1]}; 60i];
.ut.match["the override: .wdb.breakLease[] (which says the holder was seen alive) and the next connect takes the lease — forced, with the settle wait — and recovers"; {
    LOGS::(); b:.wdb.breakLease[]; NOW::NOW+0D00:00:03; .wdb.i.tick[];
    (b; logged[`warn; "Operator: the saver lease of WDB-other-1 (generation 9) is taken at the next connect without waiting. That WDB was seen rewriting its lease: it is alive*"];
     .wdb.registered; .wdb.leaseGen; SETTLED; logged[`warn; "Saver lease taken over from WDB-other-1 (generation 9, forced): generation 10.*"]; .part.complete[hdb;2026.01.04])};
    ("WDB-other-1"; 1b; 1b; 10; enlist 2000; 1b; 1b)];
.ut.match["a holder that then STOPS rewriting is no longer a live holder: unchanged for its limit, its lease is taken as stale (the timeout is for the dead and the hung)"; {
    other ()!(); .wdb.connect[]; NOW::NOW+0D00:00:10; otherLease[9; @[OTHER; `seq; :; "1"]]; .wdb.i.tick[];
    NOW::NOW+0D00:00:29; .wdb.i.tick[]; a:.wdb.leaseWaiting; NOW::NOW+0D00:00:02; .wdb.i.tick[];
    (a; .wdb.registered; .wdb.leaseGen; logged[`warn; "Saver lease taken over from WDB-other-1 (generation 9, stale)*"])}; (1b; 1b; 10; 1b)];

// F1. .part.lease.take ran `ln` with every failure trapped to 0b: a filesystem without hard links, a read-only mount and a permission error
// all read as "another WDB has that generation". The WDB claimed (an epoch), was "refused" the lease, dropped the connection and tried again
// every TP_RECONNECT_MS, for ever, saying another WDB had it.
.ut.feature "F1: a lease that cannot be created is not 'another WDB has it': the saver role is refused, loudly, and nothing is claimed";
LINK0:.part.lease.i.link;
NOLINK:{[] .part.lease.i.link:{[src;dst] "ln: ",dst,": Operation not supported"};};       / a filesystem without hard links (SMB, Azure Files, some FUSE mounts)
tmps:{[] e:leaseFiles[]; e where (string e) like "*.tmp.*"};
.ut.match["(the real link: \"\" when made, the OS's words when not — EEXIST, a missing directory)"; {
    fresh[]; d:tmp,"/lnk"; system"rm -rf ",d,"; mkdir -p ",d,"; : > ",d,"/a";
    a:LINK0[d,"/a"; d,"/b"]; b:LINK0[d,"/a"; d,"/b"]; c:LINK0[d,"/a"; d,"/nodir/b"];
    (a; .ut.like[lower b; "*exists*"]; 0<count c; key hsym `$d)}; (""; 1b; 1b; `a`b)];
.ut.match[".part.lease.take with a link the filesystem refuses: neither 1b nor 0b ('another writer has it') but the reason, as a text with the OS's words — and nothing is left behind"; {
    fresh[]; NOLINK[]; r:.part.lease.take[hdb; `wdb; 5; OTHER]; .part.lease.i.link:LINK0;
    (type r; .ut.like[r; "generation 5 of lease wdb cannot be hard-linked in */hdb/lease$ (ln: */hdb/lease$/wdb.0000000005: Operation not supported): a lease needs a writable directory on a filesystem with hard links*SMB / Azure Files*"]; count leaseFiles[]; .part.lease.gens[hdb;`wdb])};
    (10h; 1b; 0; `long$())];
.ut.match["... 0b stays what it was, and only that: the generation exists (another writer linked it first), or a higher one does — also when the link fails for it"; {
    fresh[]; a:.part.lease.take[hdb; `wdb; 5; OTHER]; b:.part.lease.take[hdb; `wdb; 5; OTHER];
    .part.lease.i.link:{[src;dst] system"cp '",src,"' '",dst,"'"; "ln: File exists"}; c:.part.lease.take[hdb; `wdb; 6; OTHER];      / a rival got generation 6 between this take's look and its link
    .part.lease.i.link:LINK0; (a; b; c; .part.lease.gens[hdb;`wdb]; tmps[])}; (1b; 0b; 0b; 5 6; `symbol$())];
RO:{[] system"mkdir -p '",leaseDir,"'; chmod 555 '",leaseDir,"'";}; RW:{[] system"chmod 755 '",leaseDir,"'";};
$[`root~.z.u; .ut.skip["a lease directory this user cannot write: the reason from the take and from the probe"; "runs as root: the mode is not enforced"];
    .ut.match["a lease directory this user cannot write (a real chmod 555, no seam: what a read-only mount or a permission error gives): the take and the probe answer with the reason, not with 0b"; {
        fresh[]; RO[]; a:.part.lease.take[hdb; `wdb; 5; OTHER]; b:.part.lease.probe[hdb; `wdb]; RW[];
        (type a; .ut.like[a; "no file can be written in */hdb/lease$ (*): a lease needs a writable directory*"]; .ut.like[b; "no file can be written in */hdb/lease$ (*"]; count leaseFiles[])}; (10h; 1b; 1b; 0)]];
.ut.match[".part.lease.probe: on a root that can carry a lease it answers \"\", leaves nothing and creates no generation; where a link cannot be made it answers why"; {
    fresh[]; a:.part.lease.probe[hdb; `wdb]; f:count leaseFiles[]; NOLINK[]; b:.part.lease.probe[hdb; `wdb]; .part.lease.i.link:LINK0;
    (a; f; .ut.like[b; "no hard link can be made in */hdb/lease$ (ln: *Operation not supported): a lease needs*"]; count leaseFiles[]; .part.lease.gens[hdb;`wdb])}; (""; 0; 1b; 0; `long$())];
nolease:{[] fresh[]; mkLog[2026.01.04; tm each til 3]; TPL::mkLog[2026.01.05; tm each til 2]; TPI::2; LOGS::(); NOLINK[];};
LEASEERR:"The saver lease cannot be created under */hdb: no hard link can be made in */hdb/lease$ (ln: *Operation not supported)*This is NOT another WDB holding it. This WDB does not take the saver role and nothing is flushed, merged or recovered here while this lasts; the rows stay in the TP log*Trying again every 2000 ms*leaseError";
.ut.match["a WDB whose HDB root has no hard links: the connect is `nolease — NO claim (no epoch used up), no lease, no .saver, nothing recovered — and it does not say another WDB has it"; {
    nolease[]; r:.wdb.connect[];
    (r; count CLAIM; TPEPOCH; .wdb.held; .wdb.h; .wdb.leaseGen; .wdb.leaseWaiting; leaseFiles[]; (.wdb.i.readSaver[])~(`symbol$())!(); .part.closed[hdb;2026.01.04];
     logged[`error; LEASEERR]; any (msg each LOGS[;1]) like "*another WDB has it*")};
    (`nolease; 0; 0; 0b; 0Ni; 0N; 0b; `symbol$(); 1b; 0b; 1b; 0b)];
.ut.match["... .wdb.status[] and the metric carry it"; {s:.wdb.status[]; m:.metrics.collectors[`wdb][]; ((s`leaseError) like "no hard link can be made*"; s`lease`registered; first exec mval from m where mname=`wdb_lease_error)}; (1b; (0N; 0b); 1b)];
.ut.match["twenty reconnects (40 s) later: still nothing claimed — it used to be an epoch per attempt — and the error was said once in that minute, then again after it"; {
    LOGS::(); do[20; NOW::NOW+0D00:00:02; .wdb.i.tick[]]; a:(count CLAIM; TPEPOCH; sum (msg each LOGS[;1]) like "The saver lease cannot be created*");
    do[15; NOW::NOW+0D00:00:02; .wdb.i.tick[]]; (a; count CLAIM; sum (msg each LOGS[;1]) like "The saver lease cannot be created*")}; ((0; 0; 0i); 0; 1i)];
.ut.match["nothing is written meanwhile: a commit is refused (this process holds neither the role nor a lease)"; {
    r:@[{.wdb.commitPart[2026.01.05; 0; 1; 0b; enlist[`trade]!enlist ([] time:1#0D09:00; sym:1#`A; price:1#1f)]; `wrote}; (::); {x}]; (.ut.like[r; "saver: this WDB*nothing is written"]; partNames 2026.01.05)}; (1b; `symbol$())];
.ut.match["once the root can carry a lease the next reconnect claims, takes generation 1 and recovers; the error is cleared"; {
    .part.lease.i.link:LINK0; NOW::NOW+0D00:00:02; .wdb.i.tick[];
    (.wdb.registered; .wdb.leaseGen; leaseFiles[]; .part.complete[hdb;2026.01.04]; .wdb.leaseError; (.wdb.status[])`leaseError; first exec mval from .metrics.collectors[`wdb][] where mname=`wdb_lease_error)};
    (1b; 1; enlist `$"wdb.0000000001"; 1b; ""; ""; 0b)];
.ut.match["under -noPersist the error says what it costs: the rows published meanwhile are lost"; {
    nolease[]; TPL::`; .wdb.noPersist:1b; r:.wdb.connect[]; .wdb.noPersist:0b; .part.lease.i.link:LINK0;
    (r; count CLAIM; logged[`error; "The saver lease cannot be created*under -noPersist the rows published meanwhile are LOST*"])}; (`nolease; 0; 1b)];
.ut.match["the link fails only AFTER the claim was accepted (the probe passed): the role is given back at once (the connection is dropped), no lease, no .saver, `nolease — not 'refused: another WDB has it'"; {
    nolease[]; .part.lease.i.link:{[src;dst] $[dst like "*.probe.*"; LINK0[src;dst]; "ln: ",dst,": Read-only file system"]};
    r:.wdb.connect[]; .part.lease.i.link:LINK0;
    (r; count CLAIM; .wdb.held; .wdb.h; .wdb.leaseGen; leaseFiles[]; (.wdb.i.readSaver[])~(`symbol$())!(); .part.closed[hdb;2026.01.04]; .ut.like[.wdb.leaseError; "generation 1 of lease wdb cannot be hard-linked in */hdb/lease$ (ln: *Read-only file system)*"];
     any .ut.like[;"The saver lease of generation*could not be taken*"] each msg each LOGS[;1])};
    (`nolease; 1; 0b; 0Ni; 0N; `symbol$(); 1b; 0b; 1b; 0b)];
.ut.match["a HOLDER whose lease file was removed by hand and cannot be made again: the check before a write signals (the step is not taken); it is not 'replaced', and it does not go on without a lease"; {
    fresh[]; .wdb.connect[]; system"rm -rf '",leaseDir,"'"; NOLINK[];
    r:@[{.wdb.commitPart[2026.01.05; 0; 1; 0b; enlist[`trade]!enlist ([] time:1#0D09:00; sym:1#`A; price:1#1f)]; `wrote}; (::); {x}]; .part.lease.i.link:LINK0;
    w:@[{.wdb.commitPart[2026.01.05; 0; 1; 0b; enlist[`trade]!enlist ([] time:1#0D09:00; sym:1#`A; price:1#1f)]; `wrote}; (::); {x}];
    (.ut.like[r; "saver: the saver lease of generation 1 is gone and cannot be written again, nothing is written: generation 1 of lease wdb cannot be hard-linked*"];
     logged[`error; "The saver lease of generation 1 is gone and cannot be written again: generation 1 of lease wdb cannot be hard-linked in */hdb/lease$ (ln: *Operation not supported)*Nothing is written until it can"];
     any (msg each LOGS[;1]) like "*was replaced as the saver*"; w; partNames 2026.01.05; leaseFiles[])};
    (1b; 1b; 0b; `wrote; enlist `$"0000000000_0_1"; enlist `$"wdb.0000000001")];

// F2. .wdb.resetDay moved <IDB_DIR>/stage/<d> to quarantine/ with a bare mv: no lease check, no role needed. Called on a standby (or a
// replaced) WDB on shared storage it moved the LIVE saver's staging away under it.
.ut.feature "F2: .wdb.resetDay does not move another saver's staging; .wdb.resetDayUnfenced is the named override";
P9:`$"0000000000_0_9";
quar:{[] e:@[key; hsym `$idbDir,"/quarantine"; ()]; $[11h=type e; e; `symbol$()]};
standby:{[d] other d; mk[2026.01.05; enlist P9]; IDB::();};          / another WDB's lease (generation 9) on disk, a day's staging, this process holds nothing
.ut.match["a standby (it never claimed; another WDB on another host holds the lease): .wdb.resetDay is refused, the staging stays, the IDB is told nothing"; {
    standby ()!(); r:@[.wdb.resetDay; 2026.01.05; {x}];
    (r; logged[`error; "*refused, nothing moved. This WDB (WDB-test-*) is not the saver: WDB-other-1 holds the saver lease (generation 9, state idle) and may be alive. The staging of that day is that WDB's. Call .wdb.resetDay?2026.01.05? on that WDB*.wdb.breakLease?? on this process first*.wdb.resetDayUnfenced?2026.01.05?*"];
     partNames 2026.01.05; quar[]; count IDB; .wdb.h)};
    ("resetDay: refused, nothing moved (this WDB is not the saver; the override is .wdb.resetDayUnfenced): WDB-other-1 holds the saver lease (generation 9, state idle) and may be alive"; 1b; enlist P9; `symbol$(); 0; 0Ni)];
.ut.match["... the same for one that waited on that lease at a connect, and for a holder that is merging"; {
    standby `state`ttlMs!("merging"; "1800000"); a:.wdb.connect[]; r:@[.wdb.resetDay; 2026.01.05; {x}];
    (a; .ut.like[r; "resetDay: refused, nothing moved*: WDB-other-1 holds the saver lease (generation 9, state merging) and may be alive"]; partNames 2026.01.05; quar[])}; (`refused; 1b; enlist P9; `symbol$())];
.ut.match["... and for a saver on record in .saver that is alive on this host (no lease on disk: a build that kept none), or that cannot be examined"; {
    fresh[]; mk[2026.01.05; enlist P9]; SVU[]; a:@[.wdb.resetDay; 2026.01.05; {x}]; CMD::""; b:@[.wdb.resetDay; 2026.01.05; {x}];
    CMD::"q /stack/components/intraday-writedown/src/wdb.q -p 5099 -tpPort 5010";
    (.ut.like[a; "resetDay: refused, nothing moved*: the saver on record, WDB-other-1 (pid 4242), is alive on this host"];
     .ut.like[b; "resetDay: refused, nothing moved*: the saver on record, WDB-other-1 (pid 4242), cannot be examined from here and may be alive"]; partNames 2026.01.05; quar[])}; (1b; 1b; enlist P9; `symbol$())];
.ut.match["a holder that was REPLACED (a higher generation is on disk) stops at the check, as at every other: the staging — the new saver's — stays"; {
    fresh[]; TPL::mkLog[2026.01.05; tm each til 3]; TPI::3; .wdb.connect[]; .wdb.cut[2026.01.05; 3]; n:partNames 2026.01.05; otherLease[50; @[OTHER; `epoch; :; "50"]];
    r:@[.wdb.resetDay; 2026.01.05; {x}];
    (count n; .ut.like[r; "This WDB (WDB-test-*, lease generation 1) was replaced as the saver by WDB-other-1 (lease generation 50): stopping before it writes"]; n~partNames 2026.01.05; quar[])}; (1; 1b; 1b; `symbol$())];
.ut.match["the saver itself is not hindered: its own .wdb.resetDay moves the staging (the lease is checked first and is its own)"; {
    fresh[]; TPL::mkLog[2026.01.05; tm each til 3]; TPI::3; .wdb.connect[]; .wdb.cut[2026.01.05; 3]; G0:.wdb.leaseGen;
    p:.wdb.resetDay 2026.01.05; (G0; partNames 2026.01.05; count quar[]; (string p) like "*/idb/quarantine/2026.01.05.*")}; (1; `symbol$(); 1; 1b)];
.ut.match["... nor is the WDB that .wdb.resetDay exists for: refused 'wdb-ahead BEFORE it claimed anything, it holds no lease — and nobody else does (no lease, a released one, or one whose holder ran here and is gone)"; {
    f:{[d] fresh[]; TPL::mkLog[2026.01.05; tm each til 3]; TPI::3; mk[2026.01.05; enlist P9]; if[count d; otherLease[9; OTHER,d]];
        a:.wdb.connect[]; p:@[.wdb.resetDay; 2026.01.05; {x}]; (a; .wdb.leaseGen; -11h=type p; partNames 2026.01.05; count quar[])};
    PST::`gone; r:f each (()!(); `state`ttlMs!("released"; "0"); enlist[`hostTag]!enlist .part.hostTag[]); PST::`alive; r}; 3#enlist (`ahead; 0N; 1b; `symbol$(); 1)];
// (this assertion used to read "... (.wdb.breakLease[]) may reset on this process" and expected the staging moved straight after the call, with
// the other WDB's lease still on disk: that is round-2 review S2-1, the F2 hazard through the override. The reset now needs the takeover first.)
.ut.match["the operator who has declared the holder dead (.wdb.breakLease[]) may reset on this process ONCE IT HAS TAKEN THE LEASE: not before (the staging stays), and after the next connect it may"; {
    standby ()!(); a:@[.wdb.resetDay; 2026.01.05; {`refused}]; .wdb.breakLease[]; b:@[.wdb.resetDay; 2026.01.05; {x}]; nb:(partNames 2026.01.05; count quar[]);
    NOW::NOW+0D00:00:03; .wdb.i.tick[]; g:.wdb.leaseGen; p:.wdb.resetDay 2026.01.05;
    (a; .ut.like[b; "resetDay: refused, nothing moved (lease not taken over yet*"]; nb; g; SETTLED; partNames 2026.01.05; count quar[]; (string p) like "*/idb/quarantine/2026.01.05.*")};
    (`refused; 1b; (enlist P9; 0); 10; enlist 2000; `symbol$(); 1; 1b)];
.ut.match["the override is a separate, named call: .wdb.resetDayUnfenced moves the staging whoever the saver is, and says so in the log"; {
    standby ()!(); a:@[.wdb.resetDay; 2026.01.05; {`refused}]; LOGS::(); p:.wdb.resetDayUnfenced 2026.01.05;
    (a; partNames 2026.01.05; count quar[]; (string p) like "*/idb/quarantine/2026.01.05.*"; (first IDB)~(`.idb.reload; ::);
     logged[`warn; "Operator: .wdb.resetDayUnfenced?2026.01.05? moves the staging of that day WITHOUT checking who the saver is (this WDB: WDB-test-*"])};
    (`refused; `symbol$(); 1; 1b; 1b; 1b)];

// ── v3 review R1, R2 ──────────────────────────────────────────────────────
// R1. .wdb.breakLease[] set a flag that had no expiry and was not bound to the lease it was called against; it was cleared only by a successful
// claim, and .wdb.i.leaseDecide tested it before `vouched` and before the watch. An override given for a dead holder on a standby that could not
// claim just then (no tickerplant, 'wdb-ahead, no lease) was turned, when the standby did connect, on whichever WDB had become the saver meanwhile.
.ut.feature "R1: .wdb.breakLease[] overrides the lease it was called against, and no other";
THIRD:`instance`epoch!("WDB-third-1"; "10");
LAPSED:"Operator override lapsed*was called against the lease of WDB-other-1 (generation 9), saver on record none, and what is on disk now is the lease of WDB-third-1 (generation 10), saver on record none*it is dropped and nothing is taken by it*call .wdb.breakLease?? again on this process*(port 5017)";
.ut.match["the operator breaks a dead holder's lease on a standby that has no tickerplant; another WDB takes the saver role meanwhile (generation 10, alive on another host); when the standby connects it does NOT take that WDB's lease: nothing is claimed, nothing is touched, the override has lapsed and the log says so"; {
    other ()!(); TPUP::0b; a:.wdb.connect[]; b:.wdb.breakLease[]; f:.wdb.i.leaseForce;
    otherLease[10; OTHER,THIRD];
    TPUP::1b; LOGS::(); NOW::NOW+0D00:00:03; .wdb.i.tick[];
    (a; b; f; .wdb.leaseWaiting; .wdb.i.leaseForce; count CLAIM; TPEPOCH; .wdb.leaseGen; .wdb.held; SETTLED; (lease[])`instance`gen; .part.closed[hdb;2026.01.04]; (.wdb.i.readSaver[])~(`symbol$())!();
     logged[`warn; LAPSED]; any (msg each LOGS[;1]) like "Saver lease taken over*")};
    (`unreachable; "WDB-other-1"; 1b; 1b; 0b; 0; 0; 0N; 0b; `long$(); ("WDB-third-1"; 10); 0b; 1b; 1b; 0b)];
.ut.match["... that WDB's lease is then judged by the ordinary rules: it rewrites it and is never taken, for ten minutes of reconnects; the lapse was said once"; {
    w:{[i] NOW::NOW+0D00:00:10; otherLease[10; OTHER,THIRD,enlist[`seq]!enlist string 1+i]; .wdb.i.tick[]; .wdb.leaseWaiting} each til 60;
    (all w; count CLAIM; .wdb.leaseGen; (lease[])`instance`gen; SETTLED; sum .ut.like[;LAPSED] each msg each LOGS[;1])}; (1b; 0; 0N; ("WDB-third-1"; 10); `long$(); 1i)];
.ut.match["... and the operator who means THAT WDB says so again: .wdb.breakLease[] now names it, and the next connect takes its lease (forced, with the settle wait)"; {
    b:.wdb.breakLease[]; k:.wdb.i.forceFor; NOW::NOW+0D00:00:03; .wdb.i.tick[];
    (b; k; .wdb.registered; .wdb.leaseGen; SETTLED; .wdb.i.leaseForce; logged[`warn; "Saver lease taken over from WDB-third-1 (generation 10, forced): generation 11.*"])};
    ("WDB-third-1"; `gen`instance`saver!(10; "WDB-third-1"; ""); 1b; 11; enlist 2000; 0b; 1b)];
.ut.match["the override is not lost to an outage alone: the SAME lease (that generation of that WDB, rewritten meanwhile or not) is still the one the operator named, however long the standby could not claim"; {
    other ()!(); TPUP::0b; .wdb.connect[]; b:.wdb.breakLease[];
    do[30; NOW::NOW+0D00:01:00; .wdb.i.tick[]]; otherLease[9; @[OTHER; `seq; :; "77"]]; f:.wdb.i.leaseForce;
    TPUP::1b; NOW::NOW+0D00:00:03; .wdb.i.tick[];
    (b; f; .wdb.registered; .wdb.leaseGen; SETTLED; .wdb.i.leaseForce; logged[`warn; "Saver lease taken over from WDB-other-1 (generation 9, forced): generation 10.*"]; any (msg each LOGS[;1]) like "Operator override lapsed*")};
    ("WDB-other-1"; 1b; 1b; 10; enlist 2000; 0b; 1b; 0b)];
.ut.match["the same holder back under a NEW generation is not the lease the operator named either: the override lapses"; {
    other ()!(); TPUP::0b; .wdb.connect[]; .wdb.breakLease[]; otherLease[12; @[OTHER; `epoch; :; "12"]];
    TPUP::1b; NOW::NOW+0D00:00:03; .wdb.i.tick[];
    (.wdb.leaseWaiting; .wdb.i.leaseForce; count CLAIM; .wdb.leaseGen; logged[`warn; "Operator override lapsed*the lease of WDB-other-1 (generation 9)*now is the lease of WDB-other-1 (generation 12)*"])}; (1b; 0b; 0; 0N; 1b)];
.ut.match["an override given when there was NO lease and no saver on record does not reach a lease that appears afterwards"; {
    fresh[]; mkLog[2026.01.04; tm each til 3]; TPL::mkLog[2026.01.05; ()]; TPI::0; TPUP::0b; .wdb.connect[]; b:.wdb.breakLease[]; otherLease[9; OTHER];
    TPUP::1b; NOW::NOW+0D00:00:03; .wdb.i.tick[];
    (b; .wdb.leaseWaiting; .wdb.i.leaseForce; count CLAIM; .part.closed[hdb;2026.01.04]; logged[`warn; "Operator override lapsed*called against no lease, saver on record none, and what is on disk now is the lease of WDB-other-1 (generation 9)*"])};
    (""; 1b; 0b; 0; 0b; 1b)];
.ut.match[".wdb.resetDay after .wdb.breakLease[]: refused once another WDB holds the lease (its staging is not moved), and the override is gone"; {
    standby ()!(); .wdb.breakLease[]; otherLease[10; OTHER,THIRD]; LOGS::();
    r:@[.wdb.resetDay; 2026.01.05; {x}];
    (.ut.like[r; "resetDay: refused, nothing moved*: WDB-third-1 holds the saver lease (generation 10, state idle) and may be alive"]; partNames 2026.01.05; quar[]; .wdb.i.leaseForce; logged[`warn; "Operator override lapsed*"])};
    (1b; enlist P9; `symbol$(); 0b; 1b)];
.ut.match["the operator's log line says what the override is bound to"; {
    other ()!(); LOGS::(); .wdb.breakLease[];
    logged[`warn; "Operator: the saver lease of WDB-other-1 (generation 9) is taken at the next connect without waiting. The override is for that lease only: if another WDB takes the role first it lapses"]}; 1b];

// R2. .wdb.i.rivalState's `unknown (the saver on record ran on this host and its pid cannot be examined) was honoured only when there was no
// lease file at all. With ANY lease on disk — one released, stale or dead, written by a DIFFERENT instance — the connect claimed and
// .wdb.resetDay ran, while the saver on record might still be merging: "an unexaminable saver is never treated as dead" did not hold.
.ut.feature "R2: a saver on record that cannot be examined is judged by a lease only when the lease names that same instance";
T7:`instance`epoch!("WDB-third-1"; "7");
r2:{[d] fresh[]; mkLog[2026.01.04; tm each til 3]; TPL::mkLog[2026.01.05; ()]; TPI::0; SVU[]; CMD::""; otherLease[7; OTHER,d]; LOGS::();};
R2MSG:"The saver on record, WDB-other-1 (pid 4242), ran on this host and its process cannot be examined from here*and the saver lease on disk (generation 7, state *) is WDB-third-1's, not its own, and says nothing about it: it is NOT taken for dead and nothing is claimed*.wdb.breakLease?? on this process (port 5017)*";
.ut.match[".saver names WDB-other-1 (this host, pid unexaminable); the lease on disk is ANOTHER instance's — released, or its holder positively dead, or idle and unchanged for 40 s: nothing is claimed in any of the three (each used to claim and recover), and the log says why"; {
    f:{[d] r2 d; a:.wdb.connect[]; do[20; NOW::NOW+0D00:00:02; .wdb.i.tick[]];
        (a; count CLAIM; TPEPOCH; .wdb.leaseGen; .wdb.held; .part.closed[hdb;2026.01.04]; leaseFiles[]; (.wdb.i.readSaver[])`instance; SETTLED; sum .ut.like[;R2MSG] each msg each LOGS[;1])};
    r:f each (T7,`state`ttlMs!("released"; "0"); T7,enlist[`hostTag]!enlist .part.hostTag[]; T7);          / (the second: this host, the port this process holds — positively dead)
    CMD::"q /stack/components/intraday-writedown/src/wdb.q -p 5099 -tpPort 5010"; r};
    3#enlist (`refused; 0; 0; 0N; 0b; 0b; enlist `$"wdb.0000000007"; "WDB-other-1"; `long$(); 1i)];
.ut.match["... the operator, who can look, says the saver on record is dead: .wdb.breakLease[] (bound to that record and that lease) lets the next connect claim and recover"; {
    r2 T7,`state`ttlMs!("released"; "0"); a:.wdb.connect[]; b:.wdb.breakLease[]; k:.wdb.i.forceFor; NOW::NOW+0D00:00:03; .wdb.i.tick[];
    CMD::"q /stack/components/intraday-writedown/src/wdb.q -p 5099 -tpPort 5010";
    (a; b; k; .wdb.registered; .wdb.leaseGen; .wdb.i.leaseForce; .part.complete[hdb;2026.01.04])}; (`refused; "WDB-third-1"; `gen`instance`saver!(7; "WDB-third-1"; "WDB-other-1"); 1b; 10; 0b; 1b)];
.ut.match["... and that override does not outlive the record it was about: another WDB writes .saver meanwhile, the override lapses"; {
    r2 T7,`state`ttlMs!("released"; "0"); TPUP::0b; .wdb.connect[]; .wdb.breakLease[];
    .wdb.i.writeKv[.wdb.saverFile; `epoch`instance`procName`host`hostTag`pid`port`state`at!(9; `$"WDB-fourth-1"; "WDB"; .z.h; .part.hostTag[]; 4343; 5098; `registered; NOW)];
    TPUP::1b; NOW::NOW+0D00:00:03; .wdb.i.tick[]; CMD::"q /stack/components/intraday-writedown/src/wdb.q -p 5099 -tpPort 5010";
    (count CLAIM; .wdb.i.leaseForce; .wdb.leaseGen; logged[`warn; "Operator override lapsed*saver on record WDB-other-1, and what is on disk now is the lease of WDB-third-1 (generation 7), saver on record WDB-fourth-1*"])}; (0; 0b; 0N; 1b)];
.ut.match["a lease that names the SAME instance as .saver speaks for it: released by it, the claim goes ahead at once; held by it, it is watched and taken over as stale after its limit (as before)"; {
    r2 `state`ttlMs!("released"; "0"); a:.wdb.connect[]; ga:.wdb.leaseGen;
    r2 `hostTag`port!(.part.hostTag[]; "5099"); b:.wdb.connect[]; w:.wdb.leaseWaiting; NOW::NOW+0D00:00:31; .wdb.i.tick[];
    CMD::"q /stack/components/intraday-writedown/src/wdb.q -p 5099 -tpPort 5010";
    (a; ga; b; w; .wdb.registered; .wdb.leaseGen; SETTLED)}; (`ok; 10; `refused; 1b; 1b; 10; enlist 2000)];
.ut.match[".wdb.resetDay: refused while the saver on record cannot be examined and the lease is another instance's (it used to run); let through when the released lease is that saver's own"; {
    f:{[d] r2 d; mk[2026.01.05; enlist P9]; r:@[.wdb.resetDay; 2026.01.05; {x}]; (r; partNames 2026.01.05; count quar[])};
    a:f T7,`state`ttlMs!("released"; "0");
    l:logged[`error; "*refused, nothing moved*the saver on record, WDB-other-1 (pid 4242), cannot be examined from here and may be alive (the saver lease on disk, generation 7, is WDB-third-1's and says nothing about it)*"];
    b:f `state`ttlMs!("released"; "0");
    CMD::"q /stack/components/intraday-writedown/src/wdb.q -p 5099 -tpPort 5010";
    (.ut.like[a 0; "resetDay: refused, nothing moved*: the saver on record, WDB-other-1 (pid 4242), cannot be examined from here and may be alive*"]; 1_a; l; -11h=type b 0; 1_b)};
    (1b; (enlist P9; 0); 1b; 1b; (`symbol$(); 1))];

// ── round-2 review (2026-12-04) S2-1, S2-2 ────────────────────────────────
// S2-1. .wdb.i.resetCheck let the reset through as soon as .wdb.breakLease[] had been called, before the lease and the saver record were
// looked at. The override is documented for a holder that is ALIVE and cut off from the tickerplant; between the call and the takeover
// (the next connect: it waits for a tickerplant, and a WDB refused 'wdb-ahead did not claim at all) that holder has the lease and flushes.
// .wdb.resetDay on the standby then moved the live saver's staging to quarantine: F2 again, through the override.
.ut.feature "S2-1: .wdb.breakLease[] does not let .wdb.resetDay move a holder's staging before the lease has been taken over";
S21:"resetDay: refused, nothing moved (lease not taken over yet: call again after the takeover; the override is .wdb.resetDayUnfenced): WDB-other-1 holds the saver lease (generation 9, state idle) and .wdb.breakLease[] has not taken it over yet";
.ut.match["a LIVE holder (it rewrites its lease) cut off from the tickerplant, which this standby cannot reach either; the operator calls .wdb.breakLease[] and then .wdb.resetDay: refused, the staging stays where the holder writes it, the IDB is told nothing, the override is still in force"; {
    standby ()!(); TPUP::0b; a:.wdb.connect[]; otherLease[9; @[OTHER; `seq; :; "1"]]; .wdb.breakLease[]; LOGS::();
    r:@[.wdb.resetDay; 2026.01.05; {x}];
    (a; r; partNames 2026.01.05; quar[]; count IDB; .wdb.i.leaseForce; (lease[])`instance`gen;
     logged[`error; "*refused, nothing moved. This WDB (WDB-test-*) is not the saver yet: WDB-other-1 holds the saver lease (generation 9, state idle) and .wdb.breakLease?? has not taken it over yet. The override takes the lease at this WDB's next connect to the tickerplant*that WDB may still be flushing into that staging. Call .wdb.resetDay?2026.01.05? again when .wdb.status???lease shows a generation here; or .wdb.resetDayUnfenced?2026.01.05?*"])};
    (`unreachable; S21; enlist P9; `symbol$(); 0; 1b; ("WDB-other-1"; 9); 1b)];
.ut.match["... for as long as the takeover has not happened (an hour without a tickerplant, the holder rewriting all the while): refused every time, nothing moved"; {
    r:{[i] NOW::NOW+0D00:01:00; otherLease[9; @[OTHER; `seq; :; string 2+i]]; .wdb.i.tick[]; @[.wdb.resetDay; 2026.01.05; {x}]} each til 60;
    (all r~\:S21; partNames 2026.01.05; quar[]; .wdb.leaseGen; .wdb.i.leaseForce)}; (1b; enlist P9; `symbol$(); 0N; 1b)];
.ut.match["... the tickerplant is back: the next connect takes the lease over (forced, with the settle wait), the old holder is fenced by the higher generation, and NOW .wdb.resetDay moves the staging"; {
    TPUP::1b; NOW::NOW+0D00:00:03; .wdb.i.tick[]; g:.wdb.leaseGen; f:.wdb.i.leaseForce; p:.wdb.resetDay 2026.01.05;
    (g; f; SETTLED; .part.lease.held[hdb; `wdb; 9]; partNames 2026.01.05; count quar[]; (string p) like "*/idb/quarantine/2026.01.05.*")};
    (10; 0b; enlist 2000; `lost; `symbol$(); 1; 1b)];
// the case .wdb.resetDay exists for: a WDB refused 'wdb-ahead does not claim (N6), so with another WDB's lease on disk the override was the only
// way to the reset, and it led straight past the lease. Now the override makes that WDB take the lease over, once, although it is ahead.
aheadStandby:{[] fresh[]; TPL::mkLog[2026.01.05; tm each til 3]; TPI::3; mk[2026.01.05; enlist P9]; otherLease[9; OTHER]; LOGS::(); IDB::();};
.ut.match["a WDB refused 'wdb-ahead, no past day due, another WDB's lease on disk: it claims nothing while it waits on that lease, and after .wdb.breakLease[] the reset is still refused until the takeover"; {
    aheadStandby[]; a:.wdb.connect[]; do[5; NOW::NOW+0D00:00:02; .wdb.i.tick[]]; c:count CLAIM; .wdb.breakLease[]; r:@[.wdb.resetDay; 2026.01.05; {x}];
    (a; c; r; partNames 2026.01.05; quar[])}; (`refused; 0; S21; enlist P9; `symbol$())];
.ut.match["... the next connect takes the lease over although the registration is refused 'wdb-ahead (one claim, the settle wait, the override used up), and ten reconnects later it has not claimed again"; {
    NOW::NOW+0D00:00:03; .wdb.i.tick[]; a:(count CLAIM; TPEPOCH; .wdb.leaseGen; SETTLED; .wdb.i.leaseForce; .wdb.registered; .wdb.ahead[]; partNames 2026.01.05);
    do[10; NOW::NOW+0D00:00:02; .wdb.i.tick[]];
    (a; count CLAIM; TPEPOCH; leaseFiles[])}; ((1; 10; 10; enlist 2000; 0b; 0b; 1b; enlist P9); 1; 10; enlist `$"wdb.0000000010")];
.ut.match["... and .wdb.resetDay, now behind this WDB's own lease, moves the staging; the next connect registers and replays the day from 0"; {
    p:.wdb.resetDay 2026.01.05; q0:(partNames 2026.01.05; count quar[]); NOW::NOW+0D00:00:03; .wdb.i.tick[];
    ((string p) like "*/idb/quarantine/2026.01.05.*"; q0; .wdb.registered; .wdb.W; count trade; .wdb.ahead[])}; (1b; (`symbol$(); 1); 1b; 0; 3; 0b)];
.ut.match["a saver on record that is positively ALIVE on this host (a wdb.q under its pid, on its port) is not overridden for the reset either: the connect refuses it whatever the operator said, and so does .wdb.resetDay"; {
    fresh[]; mk[2026.01.05; enlist P9]; SVU[]; a:.wdb.connect[]; .wdb.breakLease[]; r:@[.wdb.resetDay; 2026.01.05; {x}]; NOW::NOW+0D00:00:03; .wdb.i.tick[];
    (a; .ut.like[r; "resetDay: refused, nothing moved (this WDB is not the saver; the override is .wdb.resetDayUnfenced): the saver on record, WDB-other-1 (pid 4242), is alive on this host"]; partNames 2026.01.05; quar[]; count CLAIM)};
    (`refused; 1b; enlist P9; `symbol$(); 0)];
.ut.match["what the override still does for the reset before any takeover: a saver on record that cannot be examined, declared dead by the operator, with NO lease on disk (nobody to take over from, nothing a live saver of this build would leave so) no longer refuses it"; {
    fresh[]; mk[2026.01.05; enlist P9]; SVU[]; CMD::""; a:@[.wdb.resetDay; 2026.01.05; {`refused}]; .wdb.breakLease[]; p:@[.wdb.resetDay; 2026.01.05; {x}];
    CMD::"q /stack/components/intraday-writedown/src/wdb.q -p 5099 -tpPort 5010";
    (a; -11h=type p; partNames 2026.01.05; count quar[])}; (`refused; 1b; `symbol$(); 1)];
.ut.match["... but not when the lease on disk names that saver and is not released (it may be that saver, alive): refused until the takeover"; {
    fresh[]; mk[2026.01.05; enlist P9]; SVU[]; CMD::""; otherLease[9; OTHER,`hostTag`port!(.part.hostTag[]; "5099")]; .wdb.breakLease[]; r:@[.wdb.resetDay; 2026.01.05; {x}];
    CMD::"q /stack/components/intraday-writedown/src/wdb.q -p 5099 -tpPort 5010";
    (r; partNames 2026.01.05; quar[])}; (S21; enlist P9; `symbol$())];

// S2-2. A saver on record on this host whose pid exists and cannot be examined (no ps: a minimal image; the pid reused by something else),
// with no lease or the lease of another instance (it died between the lease and .saver, or its build kept no lease): the connect returned
// `refused at every attempt, for ever. No timeout, no metric, one warning a minute; only .wdb.breakLease[] ended it.
.ut.feature "S2-2: a saver on record that cannot be examined and shows no lease of its own does not keep the saver role empty for ever";
UNKERR:"The saver on record, WDB-other-1 (pid 4242), ran on this host and its process cannot be examined from here*it is NOT taken for dead and nothing is claimed*.wdb.breakLease?? on this process (port 5017). Retrying. There has been NO SAVER here for * s; without the operator this WDB takes the role in * s*busy limit (1800000 ms). ps on this host makes this immediate";
s22:{[] fresh[]; mkLog[2026.01.04; tm each til 3]; TPL::mkLog[2026.01.05; ()]; TPI::0; SVU[]; CMD::""; LOGS::();};
unkMetric:{[] first exec mval from .metrics.collectors[`wdb][] where mname=`wdb_refused_unknown};
.ut.match["the busy limit is the default the test counts in (1800 s)"; {.wdb.busyTimeoutMs}; 1800000];
.ut.match["no lease on disk: refused, and it shows — .wdb.refusedUnknown, .wdb.status[], the metric wdb_refused_unknown; said as a warning with when it ends"; {
    s22[]; a:.wdb.connect[];
    (a; .wdb.refusedUnknown; (.wdb.status[])`refusedUnknown; unkMetric[]; count CLAIM; logged[`warn; UNKERR]; logged[`warn; "*NO SAVER here for 0 s; without the operator this WDB takes the role in 1800 s*"])};
    (`refused; 1b; 1b; 1b; 0; 1b; 1b)];
.ut.match["for 29 minutes of reconnects nothing is claimed and nothing is touched; the log escalates: an ERROR once a minute that there is no saver, for how long, and when this ends"; {
    do[29; NOW::NOW+0D00:01:00; .wdb.i.tick[]];
    m:msg each LOGS[;1]; e:m where LOGS[;0]=`error;
    (count CLAIM; TPEPOCH; .wdb.leaseGen; .part.closed[hdb;2026.01.04]; leaseFiles[]; .wdb.refusedUnknown; sum .ut.like[;UNKERR] each e; sum .ut.like[;UNKERR] each m where LOGS[;0]=`warn;
     .ut.like[last e; "*NO SAVER here for 1740 s; without the operator this WDB takes the role in 60 s*"])};
    (0; 0; 0N; 0b; `symbol$(); 1b; 29i; 1i; 1b)];
.ut.match["at the busy limit (30 min) the record is no live saver's — one of this build would have shown its lease: the next connect claims, takes the lease (above the epoch on record), WAITS the settle time, recovers and registers; the flag and the metric clear"; {
    NOW::NOW+0D00:01:00; .wdb.i.tick[];
    (count CLAIM; .wdb.registered; .wdb.leaseGen; SETTLED; .part.complete[hdb;2026.01.04]; .wdb.refusedUnknown; (.wdb.status[])`refusedUnknown; unkMetric[];
     logged[`warn; "The saver on record, WDB-other-1 (pid 4242), could not be examined and has shown no saver lease of its own for 1800 s (the busy limit, WDB_SAVER_BUSY_TIMEOUT_MS, is 1800000 ms)*the lease rules decide"];
     logged[`warn; "Saver role taken while the saver on record, WDB-other-1 (pid 4242), could not be examined*lease generation 10. Waiting 2000 ms before anything is touched*"])};
    (1; 1b; 10; enlist 2000; 1b; 0b; 0b; 0b; 1b; 1b)];
.ut.match["the lease of ANOTHER instance on disk (idle, another host, unchanged): the same 30 min for the record, and then that lease is judged by its own rules — watched for its limit (30 s), taken over as stale"; {
    r2 T7; a:.wdb.connect[]; do[29; NOW::NOW+0D00:01:00; .wdb.i.tick[]]; b:(count CLAIM; .wdb.refusedUnknown);
    NOW::NOW+0D00:01:00; .wdb.i.tick[]; c:(count CLAIM; .wdb.refusedUnknown; .wdb.leaseWaiting);            / the record's watch is over; the lease's begins
    NOW::NOW+0D00:00:31; .wdb.i.tick[];
    (a; b; c; .wdb.registered; .wdb.leaseGen; SETTLED; logged[`warn; "Saver lease taken over from WDB-third-1 (generation 7, stale): generation 10.*"])};
    (`refused; (0; 1b); (0; 0b; 1b); 1b; 10; enlist 2000; 1b)];
.ut.match["a saver on record that IS alive shows its lease, and the watch starts again: after 20 min a lease naming it appears (it is then judged by that lease: rewritten, never taken); when that lease goes, the 30 min start again from the connect that finds it gone (29 min later nothing is claimed; at 30 the role is taken)"; {
    s22[]; .wdb.connect[]; do[20; NOW::NOW+0D00:01:00; .wdb.i.tick[]];
    L:OTHER,`hostTag`port!(.part.hostTag[]; "5099");
    w:{[L;i] NOW::NOW+0D00:01:00; otherLease[9; @[L; `seq; :; string i]]; .wdb.i.tick[]; (.wdb.leaseWaiting; .wdb.refusedUnknown)}[L] each til 15;
    system"rm -rf '",leaseDir,"'";
    NOW::NOW+0D00:01:00; .wdb.i.tick[];                         / the first connect that finds the record without its lease again: the watch starts here
    do[29; NOW::NOW+0D00:01:00; .wdb.i.tick[]]; a:(count CLAIM; .wdb.refusedUnknown; .wdb.leaseGen);
    NOW::NOW+0D00:01:00; .wdb.i.tick[];
    (distinct w; a; count CLAIM; .wdb.registered)}; (enlist 10b; (0; 1b; 0N); 1; 1b)];
.ut.match["... and so does a change of the record itself (another WDB wrote .saver): the 30 min are for the record that is there"; {
    s22[]; .wdb.connect[]; do[25; NOW::NOW+0D00:01:00; .wdb.i.tick[]];
    .wdb.i.writeKv[.wdb.saverFile; `epoch`instance`procName`host`hostTag`pid`port`state`at!(11; `$"WDB-fourth-1"; "WDB"; .z.h; .part.hostTag[]; 4343; 5098; `registered; NOW)];
    NOW::NOW+0D00:01:00; .wdb.i.tick[];                         / the first connect that sees the new record: its watch starts here
    do[29; NOW::NOW+0D00:01:00; .wdb.i.tick[]]; a:(count CLAIM; .wdb.refusedUnknown);
    NOW::NOW+0D00:01:00; .wdb.i.tick[];
    (a; count CLAIM; .wdb.registered; .wdb.leaseGen)}; ((0; 1b); 1; 1b; 12)];
.ut.match["the operator need not wait: .wdb.breakLease[] ends it at the next connect, as before"; {
    s22[]; a:.wdb.connect[]; .wdb.breakLease[]; NOW::NOW+0D00:00:03; .wdb.i.tick[];
    (a; .wdb.registered; .wdb.refusedUnknown; unkMetric[])}; (`refused; 1b; 0b; 0b)];
.ut.match[".wdb.resetDay stays refused all through the watch (the record may be a live saver's); it is this WDB's once it holds the lease"; {
    s22[]; mk[2026.01.04; enlist P9]; .wdb.connect[]; do[10; NOW::NOW+0D00:01:00; .wdb.i.tick[]]; r:@[.wdb.resetDay; 2026.01.04; {x}];
    CMD::"q /stack/components/intraday-writedown/src/wdb.q -p 5099 -tpPort 5010";
    (.ut.like[r; "resetDay: refused, nothing moved*: the saver on record, WDB-other-1 (pid 4242), cannot be examined from here and may be alive"]; partNames 2026.01.04; quar[])}; (1b; enlist P9; `symbol$())];

.ut.feature "N2: the lease primitives (core/utils/part.q)";
.ut.match["the link is exclusive on disk: of two takes of one generation exactly one succeeds, and a generation at or below one that exists is refused"; {
    fresh[]; a:.part.lease.take[hdb; `wdb; 5; OTHER]; b:.part.lease.take[hdb; `wdb; 5; OTHER]; c:.part.lease.take[hdb; `wdb; 4; OTHER]; d:.part.lease.take[hdb; `wdb; 6; OTHER];
    (a; b; c; d; .part.lease.gens[hdb;`wdb]; .part.lease.held[hdb;`wdb] each 5 6 7)}; (1b; 0b; 0b; 1b; 5 6; `lost`held`gone)];
.ut.match["a temp file of a rewrite or a take, and anything else in lease$, is never a generation; the lease of another name is another lease"; {
    fresh[]; otherLease[3; OTHER]; (hsym `$leaseDir,"/wdb.0000000009.tmp.x") 0: enlist "instance=tmp"; (hsym `$leaseDir,"/batch.0000000012") 0: enlist "instance=b"; (hsym `$leaseDir,"/wdb.x") 0: enlist "a=b";
    (.part.lease.gens[hdb;`wdb]; (lease[])`gen; .part.lease.gens[hdb;`batch])}; (enlist 3; 3; enlist 12)];
.ut.match["an HDB root that carries lease$ still loads: q skips an entry whose name ends in $"; {
    sealed2 2026.01.05; .wdb.mergeDay[2026.01.05; 1b; ""];
    r:first system "true; cd '",hdbDir,"' && echo 'system\"l .\"; -1 string count select from trade where date=2026.01.05; exit 0' | ",$[(count .z.X) and count first .z.X; first .z.X; "q"]," -q 2>&1";
    (0<count leaseFiles[]; r)}; (1b; enlist "3")];

.ut.feature "N6: a registration that would be refused 'wdb-ahead is not claimed for every two seconds";
fresh[];
TPL:mkLog[2026.01.05; tm each til 3]; TPI:3;
mk[2026.01.05; enlist `$"0000000000_0_9"];                     / the current day's staging is beyond the TP's index, nothing else to recover
.ut.match["the WDB sees it before the claim: no claim, no epoch, no lease, no .saver — and the same refusal for the operator"; {
    r:.wdb.connect[]; (r; count CLAIM; count REG; TPEPOCH; leaseFiles[]; (.wdb.i.readSaver[])~(`symbol$())!(); .wdb.ahead[]; logged[`error; "Registration refused: wdb-ahead: staged index 9 of 2026.01.05 is beyond the tickerplant's 3 (date 2026.01.05)*.wdb.resetDay*"])};
    (`ahead; 0; 0; 0; `symbol$(); 1b; 1b; 1b)];
.ut.match["ten reconnects later: still nothing claimed, and the error was said once, not ten times"; {
    LOGS::(); do[10; NOW::NOW+0D00:00:02; .wdb.i.tick[]]; (count CLAIM; TPEPOCH; sum (msg each LOGS[;1]) like "Registration refused*")}; (0; 0; 0i)];
.ut.match["the rule is the tickerplant's: an unclosed staged date after its date is ahead too; without a log (-noPersist) nothing is; a closed date does not count"; {
    ST:{`epoch`date`idx`logging`held!(x 0; x 1; x 2; x 3; 0b)};
    a:.wdb.i.aheadOf ST (0; 2026.01.04; 100; 1b); b:.wdb.i.aheadOf ST (0; 2026.01.05; 100; 0b); c:.wdb.i.aheadOf ST (0; 2026.01.05; 9; 1b);
    (hsym `$hdbDir,"/closed$/2026.01.05") 0: enlist "complete=0"; d:.wdb.i.aheadOf ST (0; 2026.01.05; 3; 1b);
    (a like "wdb-ahead: staged index 9 of 2026.01.05 is beyond the tickerplant's 100 (date 2026.01.04)"; b; c; d)}; (1b; ""; ""; "")];
.ut.match["the index only grows: once the tickerplant is past the staging the next reconnect claims and registers"; {
    fresh[]; TPL::mkLog[2026.01.05; tm each til 3]; TPI::3; mk[2026.01.05; enlist `$"0000000000_0_3"]; a:.wdb.i.aheadOf `epoch`date`idx`logging`held!(0; 2026.01.05; 2; 1b; 0b);
    r:.wdb.connect[]; (0<count a; r; count CLAIM; .wdb.W)}; (1b; `ok; 1; 3)];

.ut.feature "bootstrap guards (.wdb.main)";
.ut.err["a role that owns no table is fatal"; {keep:.catalog.owned; .catalog.owned:{[r] `symbol$()}; .main.loadDir:{[w;d] `symbol$()}; .catalog.checkSchemas:{[t] 1b}; r:@[.wdb.main; (::); {x}]; .catalog.owned:keep; 'r}; "wdb.q owns no table*"];
.ut.err["a segmented HDB root is refused"; {(` sv hdb,`par.txt) 0: enlist "/x"; r:@[.wdb.main; (::); {x}]; hdel ` sv hdb,`par.txt; 'r}; "wdb.q does not support a segmented HDB root*"];
.ut.err["a missing required argument is fatal"; {keep:CLI_ARGS; CLI_ARGS::`idbPort _ CLI_ARGS; r:@[.wdb.main; (::); {x}]; CLI_ARGS::keep; 'r}; "wdb.q requires -idbPort"];
// F1: found at start, before anything is claimed, rather than as a WDB that is up and never the saver
.ut.match["an HDB root that cannot carry the saver lease (no hard links) is fatal at start: the WDB does not come up as a process that can never save"; {
    fresh[]; NOLINK[]; Z0:@[value; `.z.exit; (::)]; r:@[{.wdb.main[]; "started"}; (::); {x}]; .part.lease.i.link:LINK0;
    (.ut.like[r; "wdb.q does not start: no saver lease can be created, and without one this WDB would save nothing: no hard link can be made in *"]; count CLAIM; `wdb in key .timer.funcs; Z0~@[value; `.z.exit; (::)])};
    (1b; 0; 0b; 1b)];
