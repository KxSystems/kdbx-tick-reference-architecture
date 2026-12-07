// tests/unit/wdb-tp-test.q — components/intraday-writedown/src/tp-ext.q, the tickerplant side of
// the standalone saver (WDB): the saver registry (.u.wdb.claim: the role taken before any
// recovery, without a subscription; .u.wdb.reg: one saver at a time, eviction of a
// silent one, epochs, the 'wdb-ahead refusal, the closed-date relay, the deferred shed), the cut relay (.u.wdb.mark
// to the query RDBs and then to the saver, .u.wdb.flushed to the shed), the heartbeat, the
// end-of-day acknowledgement and its relay, .u.subInfo (the RDB handshake's sixth element), the
// replaced .u.end, the close hook, the overdue report, the metrics, and the -noPersist message
// counter in both shapes of tick.q.
//
// No stack: core/utils/main.q and core/src/u.q are loaded (the registry and the close-hook
// chain), the TP's own names (.u.t .u.w .u.d .u.i .u.l .u.L) are set by hand, .u.sub is a
// recorder that subscribes the "calling" handle, and the extension's seams are stubbed: SENT
// records what .u.wdb.send would send (a handle in DEAD signals, like a closed one), CUR is the
// calling handle (.u.wdb.caller), NOW the clock (.u.wdb.now), CLOSED the handles .u.wdb.close
// was asked to close. This suite lives in tests/unit/ (not under the component) because the
// component's tests directory belongs to the WDB process's own suites.
// Run through: q tests/unit/run-unit.q -suite wdb-tp -q
home:.ut.home;
system"l ",home,"/core/utils/main.q";
system"l ",home,"/core/src/u.q";
setenv[`WDB_SAVER_TIMEOUT_MS; ""]; setenv[`WDB_SAVER_BUSY_TIMEOUT_MS; ""]; setenv[`RDB_EOD_ACK_TIMEOUT_MS; ""];
.u.t:`trade`quote`ref; .u.w:.u.t!(count .u.t)#(); .u.d:2026.01.05; .u.i:0; .u.j:0; .u.l:7i; .u.L:`:tplogs/tpLog2026.01.05;
NO_PERSIST:0b;
system"l ",home,"/components/intraday-writedown/src/tp-ext.q";
CUR:0i; .u.wdb.caller:{[] CUR};
SENT:(); DEAD:`int$(); .u.wdb.send:{[h;msg] if[h in DEAD; '"closed"]; SENT,:enlist (h;msg);};
NOW:2026.01.05D10:00:00; .u.wdb.now:{[] NOW};
CLOSED:`int$(); .u.wdb.close:{[h] CLOSED,:h;};
.u.sub:{[t;s] .u.del[t;CUR]; .u.w[t],:enlist (CUR;s); (t;`schema)};
LOGS:(); ERRS:();
fmt:{[m] if[10h=type m; :m]; {[s;v] i:first s ss "%"; $[null i; s; (i#s),(.ut.i.str v),(i+2)_s]}/[first m; 1_m]};
.log.warn:{[m] LOGS,:enlist fmt m}; .log.info:.log.warn; .log.debug:{[m]};
.log.error:{[m] LOGS,:enlist fmt m; ERRS,:enlist fmt m};
logged:{[s] any 0<count each LOGS ss\: s};
erred:{[s] any 0<count each ERRS ss\: s};
nerred:{[s] `long$sum 0b,0<count each ERRS ss\: s};
reset:{[]
    .u.wdb.h:0Ni; .u.wdb.epoch:0; .u.wdb.issued:(`long$())!`symbol$(); .u.wdb.saver:()!(); .u.wdb.heard:0Np; .u.wdb.state:`none; .u.wdb.live:0b; .u.wdb.flushedAt:0Np;
    .u.wdb.flushedTo:(0Nd;0N); .u.wdb.pending:`long$(); .u.wdb.unacked:(`date$())!`timestamp$(); .u.wdb.closed:`date$();
    .u.wdb.readers:`int$(); .u.wdb.n:0; .u.wdb.m:0; .u.wdb.overdue:`date$();
    .u.w:.u.t!(count .u.t)#(); .u.d:2026.01.05; .u.i:0; .u.l:7i;
    delete from `.u.RDB_CONNECTIONS;
    SENT::(); DEAD::`int$(); CLOSED::`int$(); LOGS::(); ERRS::(); NOW::2026.01.05D10:00:00; CUR::0i;
 };
// a saver registration spec
sp:{[pn;inst;le;staged;closed] `procName`instance`host`pid`lastEpoch`tables`staged`closed!(pn; inst; `hostA; 4242; le; `trade`quote`nosuch; staged; closed)};
none:(`date$())!`long$();
reg:{[h;spec] CUR::h; .u.wdb.reg spec};
// who a claim comes from
who:{[pn;inst;le] `procName`instance`host`pid`lastEpoch!(pn; inst; `hostA; 4242; le)};
claim:{[h;w] CUR::h; .u.wdb.claim w};
as:{[h;f;args] CUR::h; f . args};                  / call an entry point as handle h
rdb:{[h;pn;alive] `.u.RDB_CONNECTIONS upsert (h; pn; alive; 0b; `query; 0Nj; 1b);};
reader:{[h] CUR::h; .u.subInfo["RDB"; `role`priority`leader!(`query; 0Nj; 0b)]};
to:{[h] (SENT where SENT[;0]=h)[;1]};               / the messages sent to handle h
tick:{[ms] NOW+::1000000j*ms;};

.ut.feature "the extension is installed";
.ut.match["the end-of-day save belongs to the saver, not to an RDB"; {.u.eodOwner}; `saver];
.ut.true["the state and the entry points live under .u.wdb, the close hook, the timer entry and the metrics are registered"; {(all `h`epoch`saver`heard`state`live`flushedAt`flushedTo`pending`unacked`closed`readers`n`claim`reg`mark`flushed`beat`eodAck`evict`resolve`date`idx`send`caller`now`close in key `.u.wdb) and (`uWdb in key .hooks.pc) and (`uWdb in key .timer.funcs) and `tpWdb in key .metrics.collectors}];
.ut.true["the time-watermark relay of the chained RDB is gone, not aliased"; {not any `regShed`broadcastWatermark`shedSubs in key `.u}];
.ut.match["the timeouts default to 30000 ms (idle), 1800000 ms (merging or recovering) and 300000 ms (the ack)"; {(.u.wdb.timeoutMs; .u.wdb.busyTimeoutMs; .u.wdb.ackTimeoutMs)}; (30000; 1800000; 300000)];
.ut.match["... and are read from WDB_SAVER_TIMEOUT_MS / WDB_SAVER_BUSY_TIMEOUT_MS / RDB_EOD_ACK_TIMEOUT_MS (floor 0)"; {setenv[`WDB_SAVER_TIMEOUT_MS; "1500"]; setenv[`WDB_SAVER_BUSY_TIMEOUT_MS; "-4"]; r:(.u.wdb.i.envJ[`WDB_SAVER_TIMEOUT_MS; 30000]; .u.wdb.i.envJ[`WDB_SAVER_BUSY_TIMEOUT_MS; 1800000]; .u.wdb.i.envJ[`RDB_EOD_ACK_TIMEOUT_MS; 300000]); setenv[`WDB_SAVER_TIMEOUT_MS; ""]; setenv[`WDB_SAVER_BUSY_TIMEOUT_MS; ""]; r}; (1500; 0; 300000)];
.ut.match[".u.wdb.date is the TP's date"; {.u.wdb.date[]}; 2026.01.05];

.ut.feature "registration: one synchronous call subscribes the saver and returns where the stream stands";
.ut.match["the result carries the epoch, the date, the message index, the log file, the schemas of its tables the TP has, and noPersist"; {reset[]; .u.i:41; reg[10i; sp[`WDB;`inst1;0N;none;`date$()]]}; `epoch`date`i`L`schemas`noPersist!(1; 2026.01.05; 41; `:tplogs/tpLog2026.01.05; ((`trade;`schema);(`quote;`schema)); 0b)];
.ut.match["the saver is recorded: handle, identity, heard now, idle"; {(.u.wdb.h; .u.wdb.saver; .u.wdb.heard; .u.wdb.state; .u.wdb.epoch)}; (10i; `procName`instance`host`pid!(`WDB;`inst1;`hostA;4242); 2026.01.05D10:00:00; `idle; 1)];
.ut.match["it is subscribed to its tables that exist on the TP, and to no other"; {(.u.w[`trade;;0]; .u.w[`quote;;0]; count .u.w`ref)}; (enlist 10i; enlist 10i; 0)];
.ut.match["with nothing staged the flush point is (date; 0), nothing is pending, no shed is relayed"; {(.u.wdb.flushedTo; .u.wdb.pending; count SENT)}; ((2026.01.05; 0); `long$(); 0)];
.ut.match["the same saver registering again on the same handle is accepted, with a higher epoch"; {r:reg[10i; sp[`WDB;`inst1;1;none;`date$()]]; (r`epoch; .u.wdb.h; count .u.w`trade)}; (2; 10i; 1)];

.ut.feature "registration is exclusive: one saver at a time";
.ut.err["a second saver is refused while the first was heard within the limit, with the first one's name, instance and silence"; {reset[]; reg[10i; sp[`WDB;`inst1;0N;none;`date$()]]; tick 1000; reg[11i; sp[`WDB;`inst2;0N;none;`date$()]]}; "saver: WDB (inst1) is registered and was heard 1000 ms ago"];
.ut.match["... the first stays registered, nothing was closed, the epoch did not move"; {(.u.wdb.h; CLOSED; .u.wdb.epoch; .u.w[`trade;;0])}; (10i; `int$(); 1; enlist 10i)];
.ut.err["exactly at the limit it is still refused"; {tick 29000; reg[11i; sp[`WDB;`inst2;0N;none;`date$()]]}; "saver: *heard 30000 ms ago"];
.ut.match["an idle saver silent past WDB_SAVER_TIMEOUT_MS is evicted for the newcomer: its handle is closed, its subscriptions dropped, the epoch moves on"; {tick 1; r:reg[11i; sp[`WDB;`inst2;0N;none;`date$()]]; (r`epoch; .u.wdb.h; .u.wdb.saver`instance; CLOSED; .u.w[`trade;;0]; .u.w[`quote;;0])}; (2; 11i; `inst2; enlist 10i; enlist 11i; enlist 11i)];
.ut.true["... with an error naming both"; {erred["Saver WDB (inst1) on handle 10"] and erred["has been silent for 30001 ms (state idle, limit 30000 ms)"] and erred "evicting it for WDB (inst2)"}];
.ut.err["a saver that reports merging is NOT evicted after the idle limit: the busy limit applies"; {reset[]; reg[10i; sp[`WDB;`inst1;0N;none;`date$()]]; as[10i; .u.wdb.beat; (1; `merging; 2026.01.04)]; tick 60000; reg[11i; sp[`WDB;`inst2;0N;none;`date$()]]}; "saver: WDB (inst1) is registered and was heard 60000 ms ago"];
.ut.err["nor one that reports recovering"; {as[10i; .u.wdb.beat; (1; `recovering; 2026.01.04)]; tick 60000; reg[11i; sp[`WDB;`inst2;0N;none;`date$()]]}; "saver: *"];
.ut.match["past WDB_SAVER_BUSY_TIMEOUT_MS it is evicted"; {tick 1800001; r:reg[11i; sp[`WDB;`inst2;0N;none;`date$()]]; (r`epoch; .u.wdb.h; CLOSED)}; (2; 11i; enlist 10i)];
.ut.match["after the saver's handle closed, another registers at once"; {reset[]; reg[10i; sp[`WDB;`inst1;0N;none;`date$()]]; .z.pc 10i; r:reg[11i; sp[`WDB;`inst2;0N;none;`date$()]]; (r`epoch; .u.wdb.h; count CLOSED)}; (2; 11i; 0)];

.ut.feature "L1: the tickerplant vouches only for the epochs it handed out, each to the instance it went to";
// L1: the epoch is one above the claimer's lastEpoch (at or above every lease on disk), so "the epoch here is at or above a lease's generation"
// does not say this process handed that lease out. What it did hand out, and to whom, is on record.
.ut.match["L1: a restarted tickerplant has issued nothing; a claim from a WDB whose lastEpoch is 9 takes epoch 10 — above a lease of generation 9 this process never handed out, and the record says so: 10 went to the claimer, 9 to nobody"; {
    reset[]; a:(.u.wdb.standing[])`issued; r:claim[10i; who[`WDB;`inst2;9]]; s:.u.wdb.standing[];
    (a; r`epoch; s`epoch; s`issued; 9 in key s`issued)}; ((`long$())!`symbol$(); 10; 10; (enlist 10)!enlist `inst2; 0b)];
.ut.match["... the claimer leaves without taking the lease (its handle closes): the epoch stays at 10 and the record still names only what was issued; the next claim is recorded too"; {
    .z.pc 10i; a:(.u.wdb.epoch; .u.wdb.issued); r:claim[11i; who[`WDB;`inst3;10]]; (a; r`epoch; .u.wdb.issued)};
    ((10; (enlist 10)!enlist `inst2); 11; 10 11!`inst2`inst3)];
.ut.match["... a registration on the claim keeps the claim's epoch and its entry; a registration with no claim before it is an issue of its own"; {
    r:reg[11i; sp[`WDB;`inst3;11;none;`date$()]]; a:(r`epoch; .u.wdb.issued);
    reset[]; r:reg[10i; sp[`WDB;`inst1;4;none;`date$()]]; (a; r`epoch; .u.wdb.issued)};
    ((11; 10 11!`inst2`inst3); 5; (enlist 5)!enlist `inst1)];
.ut.match["... the record is bounded (the last .u.wdb.issuedMax epochs): an epoch that dropped off is simply not vouched for"; {
    reset[]; keep:.u.wdb.issuedMax; .u.wdb.issuedMax:3; {claim[10i; who[`WDB;`$"i",string x;0N]]} each til 5; r:.u.wdb.issued; .u.wdb.issuedMax:keep;
    (r; keep)}; (3 4 5!`i2`i3`i4; 64)];

.ut.feature "S2-1: the claim — the saver role is taken BEFORE anything is recovered, without a subscription";
.ut.match["a claim gives the role, an epoch and the TP's date; the holder is recorded as recovering and is NOT subscribed"; {reset[]; r:claim[10i; who[`WDB;`inst1;0N]]; (r; .u.wdb.h; .u.wdb.saver; .u.wdb.state; .u.wdb.live; .u.wdb.heard; count .u.w`trade; count SENT)}; (`epoch`date!(1; 2026.01.05); 10i; `procName`instance`host`pid!(`WDB;`inst1;`hostA;4242); `recovering; 0b; 2026.01.05D10:00:00; 0; 0)];
// N2: what a saver reads BEFORE it claims. A tickerplant that restarted answers epoch 0 and held 0b: it cannot vouch for a saver lease on disk.
.ut.match["N2: .u.wdb.standing[] says where this tickerplant stands — the last epoch it handed out, the date, the index, whether it logs, whether a saver holds the role, the epochs it issued (L1) — and changes nothing"; {
    a:.u.wdb.standing[]; reset[]; b:.u.wdb.standing[]; r:claim[10i; who[`WDB;`inst1;0N]]; c:.u.wdb.standing[];
    (a; b`epoch`held; c`epoch`held; (key c)~`epoch`date`idx`logging`held`issued; c[`date`idx`logging]~(.u.d; .u.wdb.idx[]; .u.wdb.logging[]); .u.wdb.h; .u.wdb.epoch)};
    (`epoch`date`idx`logging`held`issued!(1; 2026.01.05; .u.wdb.idx[]; .u.wdb.logging[]; 1b; (enlist 1)!enlist `inst1); (0; 0b); (1; 1b); 1b; 1b; 10i; 1)];
.ut.err["a second WDB — on any host: the TP knows nothing of hosts — is refused at its claim while the holder is heard, and so before it recovers or merges anything"; {tick 1000; claim[11i; `procName`instance`host`pid`lastEpoch!(`WDB;`inst2;`hostB;77;0N)]}; "saver: WDB (inst1) is registered and was heard 1000 ms ago"];
.ut.match["... the holder keeps the role and the epoch did not move"; {(.u.wdb.h; .u.wdb.epoch; CLOSED)}; (10i; 1; `int$())];
.ut.err["a registration from another handle is refused the same way while the holder only holds a claim"; {reg[11i; sp[`WDB;`inst2;0N;none;`date$()]]}; "saver: WDB (inst1) is registered and was heard 1000 ms ago"];
.ut.err["a holder that is still recovering is under the BUSY limit: silent for longer than the idle limit, it is not evicted (it beats between days, chunks and tables)"; {tick 60000; claim[11i; who[`WDB;`inst2;0N]]}; "saver: WDB (inst1) is registered and was heard 61000 ms ago"];
.ut.match["its beats are accepted at the claim's epoch (a claim is enough to be heard)"; {as[10i; .u.wdb.beat; (1; `recovering; 0Nd)]; (.u.wdb.heard; .u.wdb.state)}; (2026.01.05D10:01:01; `recovering)];
.ut.match["a mark or a flush report from a holder that has not registered is ignored: it is on no day yet"; {reader 20i; SENT::(); as[10i; .u.wdb.mark; enlist 1]; as[10i; .u.wdb.flushed; (1; 2026.01.05; 7)]; (count SENT; .u.wdb.pending; .u.wdb.flushedTo)}; (0; `long$(); (0Nd; 0N))];
.ut.match["an end of day while the holder is still recovering: the RDBs hold, the holder is sent NOTHING (it finds the closed day on disk before it registers), the day awaits the ack"; {rdb[30i;`RDB;1b]; SENT::(); .u.end 2026.01.05; (to 30i; count to 10i; key .u.wdb.unacked; logged "it is still recovering and has not registered")}; (enlist (`.u.endAs; 2026.01.05; 0b); 0; enlist 2026.01.05; 1b)];
.ut.match["the holder then registers on the same connection: accepted, it KEEPS the epoch of its claim, is subscribed and idle"; {SENT::(); r:reg[10i; sp[`WDB;`inst1;1;none;`date$()]]; (r`epoch; .u.wdb.epoch; .u.wdb.live; .u.wdb.state; .u.w[`trade;;0])}; (1; 1; 1b; `idle; enlist 10i)];
.ut.match["... and from then on its marks count"; {.u.i:9; as[10i; .u.wdb.mark; enlist 1]; (.u.wdb.pending; last to 10i)}; (enlist 9; (`.wdb.cut; 2026.01.05; 9))];
.ut.match["a registration with no claim before it still works (the same rule, in one call) and takes a fresh epoch"; {reset[]; r:reg[10i; sp[`WDB;`inst1;0N;none;`date$()]]; (r`epoch; .u.wdb.live)}; (1; 1b)];
.ut.match["a claim is above the TP's last epoch and the saver's own (.saver)"; {reset[]; .u.wdb.epoch:20; a:(claim[10i; who[`WDB;`inst1;9]])`epoch; reset[]; (a; (claim[10i; who[`WDB;`inst1;9]])`epoch)}; (21; 10)];
.ut.match["the holder's connection closing releases the role at once: the next WDB claims it"; {reset[]; claim[10i; who[`WDB;`inst1;0N]]; .z.pc 10i; a:(.u.wdb.h; .u.wdb.state; .u.wdb.live); r:claim[11i; who[`WDB;`inst2;0N]]; (a; r`epoch; .u.wdb.h)}; ((0Ni; `none; 0b); 2; 11i)];
.ut.match["a holder silent past the busy limit is evicted for the next claim"; {reset[]; claim[10i; who[`WDB;`inst1;0N]]; tick 1800001; r:claim[11i; who[`WDB;`inst2;0N]]; (r`epoch; .u.wdb.h; CLOSED; erred "evicting it for WDB (inst2)")}; (2; 11i; enlist 10i; 1b)];
.ut.match["a registered saver that claims again on its connection (it lost nothing) keeps its subscriptions and gets a higher epoch"; {reset[]; reg[10i; sp[`WDB;`inst1;0N;none;`date$()]]; r:claim[10i; who[`WDB;`inst1;1]]; (r`epoch; .u.w[`trade;;0]; .u.wdb.live)}; (2; enlist 10i; 0b)];

.ut.feature "S2-8: the shed at registration can be left to the saver (deferShed)";
.ut.match["with deferShed the flush point is still (date; W) — an RDB that connects later reads it — but NO shed is relayed by the registration"; {reset[]; .u.i:100; reader 20i; SENT::(); reg[10i; sp[`WDB;`inst1;0N;enlist[2026.01.05]!enlist 60;`date$()],enlist[`deferShed]!enlist 1b]; (.u.wdb.flushedTo; count SENT; (reader 21i)`flushed)}; ((2026.01.05; 60); 0; 60)];
.ut.match["... the saver reports the flush itself once the IDB has loaded those partitions, and THAT is relayed to every reader"; {SENT::(); as[10i; .u.wdb.flushed; (1; 2026.01.05; 60)]; (to 20i; to 21i)}; (enlist (`.rdb.shedTo; 2026.01.05; 60); enlist (`.rdb.shedTo; 2026.01.05; 60))];
.ut.match["deferShed 0b, or absent, relays at once as before"; {reset[]; .u.i:100; reader 20i; SENT::(); reg[10i; sp[`WDB;`inst1;0N;enlist[2026.01.05]!enlist 60;`date$()],enlist[`deferShed]!enlist 0b]; to 20i}; enlist (`.rdb.shedTo; 2026.01.05; 60)];

.ut.feature "the epoch is above every earlier one";
.ut.match["above the saver's own last epoch (read from its .saver file) when the TP restarted and forgot"; {reset[]; (reg[10i; sp[`WDB;`inst1;9;none;`date$()]])`epoch}; 10];
.ut.match["above the TP's when that is higher"; {reset[]; .u.wdb.epoch:20; (reg[10i; sp[`WDB;`inst1;9;none;`date$()]])`epoch}; 21];
.ut.match["a first registration with no last epoch is 1"; {reset[]; (reg[10i; sp[`WDB;`inst1;0N;none;`date$()]])`epoch}; 1];

.ut.feature "'wdb-ahead: a saver whose staging is beyond the tickerplant's log is refused";
.ut.err["the staged index of the TP's date is above the log's message count"; {reset[]; .u.i:100; reg[10i; sp[`WDB;`inst1;0N;enlist[2026.01.05]!enlist 101;`date$()]]}; "wdb-ahead: staged index 101 of 2026.01.05 is beyond the tickerplant's 100 (date 2026.01.05)"];
.ut.match["... nothing was registered, subscribed or relayed"; {(.u.wdb.h; .u.wdb.epoch; count .u.w`trade; count SENT)}; (0Ni; 0; 0; 0)];
.ut.err["a staged date after the TP's date"; {reset[]; .u.i:100; reg[10i; sp[`WDB;`inst1;0N;2026.01.05 2026.01.06!50 3;`date$()]]}; "wdb-ahead: staged index 3 of 2026.01.06 is beyond the tickerplant's 100 (date 2026.01.05)"];
.ut.match["a staged index equal to the log's count is fine (everything was flushed)"; {reset[]; .u.i:100; r:reg[10i; sp[`WDB;`inst1;0N;enlist[2026.01.05]!enlist 100;`date$()]]; (r`i; .u.wdb.flushedTo)}; (100; (2026.01.05; 100))];
.ut.match["an earlier staged date (an unclosed day) does not matter here"; {reset[]; .u.i:5; r:reg[10i; sp[`WDB;`inst1;0N;enlist[2026.01.04]!enlist 900;`date$()]]; (r`epoch; .u.wdb.flushedTo)}; (1; (2026.01.05; 0))];

.ut.feature "registration covers a flush that was committed but not reported, and relays the closed dates";
.ut.match["staged to W>0: the flush point is (date; W) and every reader is told to shed to W"; {reset[]; .u.i:100; reader 20i; reader 21i; SENT::(); reg[10i; sp[`WDB;`inst1;0N;enlist[2026.01.05]!enlist 60;`date$()]]; (.u.wdb.flushedTo; to 20i; to 21i; .u.wdb.pending)}; ((2026.01.05; 60); enlist (`.rdb.shedTo; 2026.01.05; 60); enlist (`.rdb.shedTo; 2026.01.05; 60); `long$())];
.ut.match["cuts issued to an earlier saver are forgotten"; {reset[]; reg[10i; sp[`WDB;`inst1;0N;none;`date$()]]; .u.i:5; as[10i; .u.wdb.mark; enlist 1]; a:.u.wdb.pending; .z.pc 10i; reg[11i; sp[`WDB;`inst2;0N;none;`date$()]]; (a; .u.wdb.pending)}; (enlist 5; `long$())];
.ut.match["every closed date the saver reports is confirmed to every alive RDB (a saver that died between the closure record and the ack), and dropped from the unacked days"; {reset[]; rdb[30i;`RDB;1b]; rdb[31i;`RDB_0;1b]; rdb[32i;`RDB_1;0b]; .u.wdb.unacked:2026.01.03 2026.01.04!2#NOW; reg[10i; sp[`WDB;`inst1;0N;none;2026.01.04 2026.01.03]]; (to 30i; to 31i; to 32i; .u.wdb.closed; count .u.wdb.unacked)}; (((`.u.eodConfirmed;2026.01.03);(`.u.eodConfirmed;2026.01.04)); ((`.u.eodConfirmed;2026.01.03);(`.u.eodConfirmed;2026.01.04)); (); `s#2026.01.03 2026.01.04; 0)];

.ut.feature "-noPersist: the index is the count kept here, raised to the saver's watermark";
.ut.match["without a log the index is .u.wdb.n, the result says noPersist and carries no log file"; {reset[]; .u.l:0; .u.wdb.n:12; r:reg[10i; sp[`WDB;`inst1;0N;none;`date$()]]; (r`i; r`L; r`noPersist)}; (12; `; 1b)];
.ut.match["a staged W above the counter (the TP restarted) raises the counter: never 'wdb-ahead without a log"; {reset[]; .u.l:0; .u.wdb.n:3; r:reg[10i; sp[`WDB;`inst1;0N;enlist[2026.01.05]!enlist 40;`date$()]]; (r`i; .u.wdb.n; .u.wdb.flushedTo)}; (40; 40; (2026.01.05; 40))];
.ut.match["a counter already above W stays"; {reset[]; .u.l:0; .u.wdb.n:90; (reg[10i; sp[`WDB;`inst1;0N;enlist[2026.01.05]!enlist 40;`date$()]])`i}; 90];

.ut.feature "the -noPersist message counter, in both shapes of tick.q";
UPD:(); TICKS:0;
.ut.match["variant B (publish inside upd): one more after each core upd, which still runs"; {reset[]; .u.upd:{[t;x] UPD,:t;}; .u.wdb.i.count`B; .u.upd[`trade;1]; .u.upd[`quote;2]; .u.upd[`trade;3]; (.u.wdb.n; UPD)}; (3; `trade`quote`trade)];
.ut.match["variant A (publish from the timer): upd calls are counted as received, and the published count catches up after each timer publish"; {reset[]; UPD::(); .u.upd:{[t;x] UPD,:t;}; .timer.funcs[`tick]:{[x] TICKS+::1;}; .u.wdb.i.count`A; .u.upd[`trade;1]; .u.upd[`quote;2]; a:.u.wdb.n; .timer.funcs[`tick][]; .u.upd[`trade;3]; b:.u.wdb.n; .timer.funcs[`tick][]; (a; b; .u.wdb.n; TICKS; UPD)}; (0; 2; 3; 2; `trade`quote`trade)];
.ut.match["the shape is told from the timer entry: it publishes in variant A only"; {.timer.funcs[`tick]:{[x] pub'[t;value each t]}; a:.u.wdb.i.variant[]; .timer.funcs[`tick]:{[x] ts .z.D}; (a; .u.wdb.i.variant[])}; `A`B];
.ut.match["... which is what tick.q's two timer entries look like (first variant A, then variant B)"; {l:read0 hsym `$home,"/core/src/tick.q"; l:l where l like "*.timer.funcs?`tick?:*"; (count l; 0<count each l ss\: "pub")}; (2; 10b)];
.ut.match["end of day restarts the count without a log, and leaves .u.i alone with one"; {reset[]; .u.l:0; .u.wdb.n:7; .u.wdb.m:7; .u.end 2026.01.05; a:(.u.wdb.n; .u.wdb.m); reset[]; .u.i:7; .u.wdb.n:3; .u.end 2026.01.05; (a; .u.i; .u.wdb.n)}; (0 0; 7; 3)];

.ut.feature "a cut: the index goes to every reader first, then to the saver";
cutSetup:{[] reset[]; reg[10i; sp[`WDB;`inst1;0N;none;`date$()]]; reader 20i; reader 21i; .u.i:50; SENT::()};
.ut.match["one index, in-stream: (.rdb.cut; date; i) to each reader, then (.wdb.cut; date; i) to the saver"; {cutSetup[]; as[10i; .u.wdb.mark; enlist 1]; SENT}; ((20i; (`.rdb.cut; 2026.01.05; 50)); (21i; (`.rdb.cut; 2026.01.05; 50)); (10i; (`.wdb.cut; 2026.01.05; 50)))];
.ut.match["the cut is pending until confirmed"; {.u.wdb.pending}; enlist 50];
.ut.match["a second cut later is pending too; the same index twice is kept once"; {.u.i:80; as[10i; .u.wdb.mark; enlist 1]; as[10i; .u.wdb.mark; enlist 1]; .u.wdb.pending}; `s#50 80];
.ut.match["a reader whose handle died does not keep the cut from the others or from the saver"; {cutSetup[]; DEAD::enlist 20i; as[10i; .u.wdb.mark; enlist 1]; (SENT[;0]; erred "could not send .rdb.cut to handle 20")}; (21 10i; 1b)];
.ut.match["a mark from a handle that is not the saver's is ignored"; {cutSetup[]; as[11i; .u.wdb.mark; enlist 1]; (count SENT; .u.wdb.pending)}; (0; `long$())];
.ut.match["a mark at a stale epoch is ignored"; {cutSetup[]; as[10i; .u.wdb.mark; enlist 0]; (count SENT; .u.wdb.pending)}; (0; `long$())];
.ut.match["a mark with no saver registered is ignored"; {reset[]; as[0i; .u.wdb.mark; enlist 0]; count SENT}; 0];

.ut.feature "flushed: the shed is relayed and the confirmed cuts are pruned";
flSetup:{[] cutSetup[]; as[10i; .u.wdb.mark; enlist 1]; .u.i:80; as[10i; .u.wdb.mark; enlist 1]; .u.i:95; as[10i; .u.wdb.mark; enlist 1]; SENT::(); tick 500};
.ut.match["(.rdb.shedTo; date; i) to every reader, none to the saver"; {flSetup[]; as[10i; .u.wdb.flushed; (1; 2026.01.05; 80)]; SENT}; ((20i; (`.rdb.shedTo; 2026.01.05; 80)); (21i; (`.rdb.shedTo; 2026.01.05; 80)))];
.ut.match["the flush point and its time are recorded; cuts at or below it are no longer pending, later ones are"; {(.u.wdb.flushedTo; .u.wdb.flushedAt; .u.wdb.pending; .u.wdb.heard)}; ((2026.01.05; 80); 2026.01.05D10:00:00.5; enlist 95; 2026.01.05D10:00:00.5)];
.ut.match["a flush for another date (the closed day, reported after end of day) is not relayed"; {flSetup[]; as[10i; .u.wdb.flushed; (1; 2026.01.04; 80)]; (count SENT; .u.wdb.flushedTo; .u.wdb.pending)}; (0; (2026.01.05; 0); `s#50 80 95)];
.ut.match["a flush from a foreign handle or at a stale epoch is ignored"; {flSetup[]; as[11i; .u.wdb.flushed; (1; 2026.01.05; 80)]; as[10i; .u.wdb.flushed; (0; 2026.01.05; 80)]; (count SENT; .u.wdb.pending)}; (0; `s#50 80 95)];

.ut.feature "the heartbeat";
.ut.match["sets when the saver was heard and its state"; {reset[]; reg[10i; sp[`WDB;`inst1;0N;none;`date$()]]; tick 7000; as[10i; .u.wdb.beat; (1; `recovering; 2026.01.04)]; (.u.wdb.heard; .u.wdb.state)}; (2026.01.05D10:00:07; `recovering)];
.ut.match["a beat from a foreign handle or a stale epoch changes nothing"; {tick 1000; as[11i; .u.wdb.beat; (1; `idle; 2026.01.05)]; as[10i; .u.wdb.beat; (0; `idle; 2026.01.05)]; (.u.wdb.heard; .u.wdb.state)}; (2026.01.05D10:00:07; `recovering)];

.ut.feature ".u.subInfo: the RDB handshake's sixth element";
.ut.match["the caller becomes a reader and gets the six keys: date, idx, flushed, pending, closed, saver"; {reset[]; .u.i:33; r:reader 20i; (.u.wdb.readers; r)}; (enlist 20i; `date`idx`flushed`pending`closed`saver!(2026.01.05; 33; 0N; `long$(); `date$(); 0b))];
.ut.match["with a saver registered: the flush point of the TP's date, the pending cuts, the closed dates, saver 1b"; {reset[]; .u.i:100; reg[10i; sp[`WDB;`inst1;0N;enlist[2026.01.05]!enlist 60;enlist 2026.01.04]]; .u.i:120; as[10i; .u.wdb.mark; enlist 1]; reader 20i}; `date`idx`flushed`pending`closed`saver!(2026.01.05; 120; 60; enlist 120; enlist 2026.01.04; 1b)];
.ut.match["a flush point of another date reads as null (the RDB then takes it from the staging names)"; {.u.wdb.flushedTo:(2026.01.04; 900); (reader 21i)`flushed}; 0N];
.ut.match["registering twice keeps one entry; a closing reader leaves"; {reader 20i; a:.u.wdb.readers; .z.pc 20i; (a; .u.wdb.readers)}; (20 21i; enlist 21i)];

.ut.feature "end of day in saver mode: the RDBs hold, the saver closes the day, everyone else gets the plain .u.end";
eodSetup:{[] reset[]; reg[10i; sp[`WDB;`inst1;0N;none;`date$()]]; rdb[30i;`RDB;1b]; rdb[31i;`RDB_0;1b]; rdb[32i;`RDB_1;0b];
    CUR::30i; .u.sub[`trade;`]; CUR::31i; .u.sub[`trade;`]; CUR::99i; .u.sub[`ref;`]; reader 30i; reader 31i;
    .u.i:1124; as[10i; .u.wdb.mark; enlist 1]; SENT::(); LOGS::(); ERRS::()};
.ut.match["every alive RDB gets (.u.endAs; d; 0b): the hold, never a save, never a plain .u.end"; {eodSetup[]; .u.end 2026.01.05; (to 30i; to 31i; to 32i)}; (enlist (`.u.endAs; 2026.01.05; 0b); enlist (`.u.endAs; 2026.01.05; 0b); ())];
.ut.match["the saver gets (.wdb.end; d; n) with the day's message count"; {to 10i}; enlist (`.wdb.end; 2026.01.05; 1124)];
.ut.match["every other subscriber (the RTE) gets the plain (.u.end; d)"; {to 99i}; enlist (`.u.end; 2026.01.05)];
.ut.match["nobody is sent anything else: one message each"; {count SENT}; 4];
.ut.match["the day awaits the ack, the cuts are forgotten, the flush point moves to (d+1; 0)"; {(key .u.wdb.unacked; .u.wdb.unacked 2026.01.05; .u.wdb.pending; .u.wdb.flushedTo)}; (enlist 2026.01.05; 2026.01.05D10:00:00; `long$(); (2026.01.06; 0))];
.ut.match["one failing handle (an RDB dying this instant) does not stop the others, the saver or the subscribers"; {eodSetup[]; DEAD::enlist 30i; .u.end 2026.01.05; (count to 30i; to 31i; to 10i; to 99i; erred "could not send .u.endAs to handle 30")}; (0; enlist (`.u.endAs; 2026.01.05; 0b); enlist (`.wdb.end; 2026.01.05; 1124); enlist (`.u.end; 2026.01.05); 1b)];
.ut.match["a failing saver handle does not stop the subscribers either"; {eodSetup[]; DEAD::enlist 10i; .u.end 2026.01.05; (count to 10i; count to 99i; count to 31i)}; (0; 1; 1)];
.ut.match["with no saver registered: the RDBs still hold, nothing goes to a saver, and it is an error"; {eodSetup[]; .z.pc 10i; SENT::(); .u.end 2026.01.05; (to 30i; count to 10i; to 99i; key .u.wdb.unacked; erred "End of day 2026.01.05 with NO saver registered")}; (enlist (`.u.endAs; 2026.01.05; 0b); 0; enlist (`.u.end; 2026.01.05); enlist 2026.01.05; 1b)];
.ut.match["with nobody subscribed and no RDB it still completes"; {reset[]; .u.end 2026.01.05; (count SENT; key .u.wdb.unacked)}; (0; enlist 2026.01.05)];

.ut.feature "the end-of-day acknowledgement and its relay";
.ut.match["ok: (.u.eodConfirmed; d) to every alive RDB, the date leaves the unacked days and joins the closed ones"; {eodSetup[]; .u.end 2026.01.05; SENT::(); as[10i; .u.wdb.eodAck; (1; 2026.01.05; 1b; "")]; (to 30i; to 31i; to 32i; count .u.wdb.unacked; .u.wdb.closed)}; (enlist (`.u.eodConfirmed; 2026.01.05); enlist (`.u.eodConfirmed; 2026.01.05); (); 0; `s#enlist 2026.01.05)];
.ut.match["... an RDB that connects later learns the date is closed through .u.subInfo"; {(reader 33i)`closed}; `s#enlist 2026.01.05];
.ut.match["not ok (a partial day, a failed merge): an error with the saver's info, nothing relayed, the date stays unacked"; {eodSetup[]; .u.end 2026.01.05; SENT::(); as[10i; .u.wdb.eodAck; (1; 2026.01.05; 0b; "complete=0 reason=missing-log")]; (count SENT; key .u.wdb.unacked; .u.wdb.closed; erred "the saver reports the day is NOT closed complete: complete=0 reason=missing-log")}; (0; enlist 2026.01.05; `date$(); 1b)];
.ut.match["an ack from a foreign handle or a stale epoch is ignored"; {eodSetup[]; .u.end 2026.01.05; SENT::(); as[11i; .u.wdb.eodAck; (1; 2026.01.05; 1b; "")]; as[10i; .u.wdb.eodAck; (0; 2026.01.05; 1b; "")]; (count SENT; key .u.wdb.unacked)}; (0; enlist 2026.01.05)];
.ut.match["the operator's .u.wdb.resolve releases the holds of a day the saver cannot confirm"; {.u.wdb.resolve 2026.01.05; (to 30i; count .u.wdb.unacked; logged "resolved by the operator")}; (enlist (`.u.eodConfirmed; 2026.01.05); 0; 1b)];
.ut.match["two days unacked (the saver was down across two ends of day): each is released when the saver reports it closed"; {eodSetup[]; .z.pc 10i; .u.end 2026.01.05; .u.d:2026.01.06; .u.end 2026.01.06; .u.d:2026.01.07; a:asc key .u.wdb.unacked; SENT::(); reg[11i; sp[`WDB;`inst2;1;none;2026.01.05 2026.01.06]]; (a; to 30i; count .u.wdb.unacked)}; (`s#2026.01.05 2026.01.06; ((`.u.eodConfirmed; 2026.01.05); (`.u.eodConfirmed; 2026.01.06)); 0)];

.ut.feature "the close hook, eviction, and the overdue report";
.ut.match["the saver's handle closing clears the registration and keeps the epoch, the flush point and the unacked days"; {eodSetup[]; .u.end 2026.01.05; .z.pc 10i; (.u.wdb.h; .u.wdb.state; .u.wdb.epoch; .u.wdb.flushedTo; key .u.wdb.unacked; logged "Saver WDB (inst1) disconnected")}; (0Ni; `none; 1; (2026.01.06; 0); enlist 2026.01.05; 1b)];
.ut.match["another handle closing does not"; {reset[]; reg[10i; sp[`WDB;`inst1;0N;none;`date$()]]; .z.pc 55i; .u.wdb.h}; 10i];
.ut.match[".u.wdb.evict closes the saver's handle, drops its subscriptions and frees the registration"; {reset[]; reg[10i; sp[`WDB;`inst1;0N;none;`date$()]]; r:.u.wdb.evict[]; (r; .u.wdb.h; CLOSED; count .u.w`trade; .u.wdb.evict[])}; (`evicted; 0Ni; enlist 10i; 0; `none)];
.ut.match["an unacked day is reported once it is older than RDB_EOD_ACK_TIMEOUT_MS, once per date, never re-issued"; {eodSetup[]; .u.end 2026.01.05; SENT::(); .timer.funcs[`uWdb][]; a:nerred "is unacknowledged after"; tick 300001; .timer.funcs[`uWdb][]; .timer.funcs[`uWdb][]; (a; nerred "End of day 2026.01.05 is unacknowledged after 300000 ms"; count SENT; key .u.wdb.unacked)}; (0; 1; 0; enlist 2026.01.05)];
.ut.match["... and is reported again only for another date; an ack clears it"; {.u.d:2026.01.06; .u.end 2026.01.06; tick 300001; .timer.funcs[`uWdb][]; a:nerred "is unacknowledged after"; as[10i; .u.wdb.eodAck; (1; 2026.01.05; 1b; "")]; (a; .u.wdb.overdue)}; (2; enlist 2026.01.06)];

.ut.feature "the metrics outlive the saver";
mv:{[] m:.metrics.collectors[`tpWdb][]; (m`mname)!m`mval};
.ut.match["no saver: absent, not silent, no readers"; {reset[]; m:mv[]; (key m; m`tp_wdb_saver_present; m`tp_wdb_saver_silent; m`tp_wdb_flush_age_seconds; m`tp_wdb_readers)}; (`tp_wdb_saver_present`tp_wdb_epoch`tp_wdb_saver_silent`tp_wdb_flush_age_seconds`tp_wdb_eod_unacked_days`tp_wdb_readers; 0b; 0b; 0f; 0)];
.ut.match["an idle saver: present, the epoch, the age of its last flush, the readers, the unacked days"; {eodSetup[]; tick 45000; .u.wdb.unacked[2026.01.04]:NOW; m:mv[]; (m`tp_wdb_saver_present; m`tp_wdb_epoch; m`tp_wdb_flush_age_seconds; m`tp_wdb_readers; m`tp_wdb_eod_unacked_days; m`tp_wdb_saver_silent)}; (1b; 1; 45f; 2; 1; 1b)];
.ut.match["a merging saver does not alarm on flush age, and is silent only past the busy limit"; {as[10i; .u.wdb.beat; (1; `merging; 2026.01.04)]; tick 60000; m:mv[]; (m`tp_wdb_flush_age_seconds; m`tp_wdb_saver_silent)}; (0f; 0b)];
.ut.match["with the saver gone the flush age keeps growing: the alert for a query RDB filling up"; {.z.pc 10i; tick 1000; m:mv[]; (m`tp_wdb_saver_present; m`tp_wdb_flush_age_seconds)}; (0b; 106f)];
