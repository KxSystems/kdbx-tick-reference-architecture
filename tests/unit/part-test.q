// tests/unit/part-test.q — core/utils/part.q, the partition primitives every writer shares.
// Stubs: .part.stub (build an empty table aside, rename it in only where nothing exists),
// .part.scan, .part.fillFrom / .part.fill (every partition carries every table) and .part.sweep.
// Against scratch HDB roots: a date-partitioned one, an int-partitioned one and a segmented one
// (par.txt). The rule under test throughout: an existing table directory is never modified —
// compared byte for byte — and losing a race is not an error. Then (spec v2 of the WDB and
// per-table ownership work) the sym file (.part.ensureSym), the owner's build-aside commit
// (.part.begin / .part.end / .part.write / .part.abort / .part.touch), the ownership rule
// (.part.check, .part.isOpen, the .owner and .stub markers, the batch delegate), the closure
// record (.part.close and its readers), the sweep rule for dead and old builds and the
// migration of a pre-1.5 root (.part.migrate), with the catalog stubbed (.catalog.owner). The
// last section asserts the q rule all of it rests on: `\l` of a root skips entries whose name
// ends in "$" (stage$, closed$) whatever they hold. The two windows of a race are
// made deterministic by hooking .part.i.uniq, which runs between the "is the target there?"
// check and the rename: a writer's first column file landing there (rename refused), and a
// writer's bare mkdir landing there (stub lands, the writer's rows must still be intact). The
// same race with two real processes is tests/unit/part-race-test.q.
// Run through: q tests/unit/run-unit.q -suite part-test -q
system"l ",.ut.home,"/core/utils/part.q";
tmp:.ut.tmpdir[];
hdb:tmp,"/hdb"; root:hsym `$hdb;
system"mkdir -p ",hdb;
LOGS:();
.log.info:{[x] LOGS,:enlist (`info;x)}; .log.warn:{[x] LOGS,:enlist (`warn;x)};
.log.error:{[x] LOGS,:enlist (`error;x)}; .log.debug:{[x] LOGS,:enlist (`debug;x)};
logged:{[lvl;pat] any {[lvl;pat;l] (lvl=l 0) and .ut.like[l 1;pat]}[lvl;pat] each LOGS};
P:{[r;d;t] ` sv r,(`$string d),t};                              / a table directory
w:{[d;t;rows] (` sv P[root;d;t],`) set .Q.en[root] rows};
snap:{[p] fs:asc (),key p; fs!{[p;f] read1 ` sv p,f}[p] each fs};   / every file of a table dir, as bytes
wip:{[r] count @[key; ` sv r,.part.wip; {()}]};                 / builds left under <root>/stage$
trade:([] time:0D09:00 0D09:01; sym:`B`A; price:1 2f);
quote:([] time:enlist 0D09:00; sym:enlist `A; bid:enlist 1f);
doc:([] time:enlist 0D11:00; sym:enlist `doc; text:enlist "hello"; vectorID:enlist enlist "v1");
w[2022.01.03;`trade;trade]; w[2022.01.03;`quote;quote];
w[2022.01.01;`trade;1#trade];
w[2022.01.02;`doc;doc];
schema:{[d;t] 0!select from 0#get ` sv P[root;d;t],`};

.ut.feature ".part.stub creates the table only where nothing exists";
.ut.match["a missing table in an existing partition is created"; {.part.stub[root;2022.01.01;`quote;schema[2022.01.03;`quote]]}; `created];
.ut.match["it is a complete empty splay: .d and every column"; {(asc key P[root;2022.01.01;`quote]; count get ` sv P[root;2022.01.01;`quote],`; get ` sv P[root;2022.01.01;`quote],`.d)}; (`s#`.d`.stub`bid`sym`time; 0; `time`sym`bid)];
.ut.match["its sym column stays enumerated"; {type (get ` sv P[root;2022.01.01;`quote],`)`sym}; 20h];
.ut.match["the partition may be named by a symbol; rows of the schema argument are dropped"; {r:.part.stub[root;`2022.01.02;`quote;get ` sv P[root;2022.01.03;`quote],`]; (r; count get ` sv P[root;2022.01.02;`quote],`)}; (`created; 0)];
.ut.match["a partition that does not exist yet is created with it"; {r:.part.stub[root;2022.01.04;`quote;schema[2022.01.03;`quote]]; (r; key ` sv root,`2022.01.04)}; (`created; `s#enlist `quote)];
.ut.match["a nested-column table"; {r:.part.stub[root;2022.01.01;`doc;schema[2022.01.02;`doc]]; (r; cols get ` sv P[root;2022.01.01;`doc],`)}; (`created; `time`sym`text`vectorID)];
.ut.match["a string root is accepted"; {.part.stub[hdb;2022.01.04;`trade;schema[2022.01.03;`trade]]}; `created];
.ut.match["no build is left behind"; {wip root}; 0];

.ut.feature ".part.stub never modifies an existing table directory";
S1:snap P[root;2022.01.03;`trade];
.ut.match["a table with rows: `exists, and every file is byte-identical"; {r:.part.stub[root;2022.01.03;`trade;schema[2022.01.03;`trade]]; (r; S1~snap P[root;2022.01.03;`trade])}; (`exists; 1b)];
.ut.match["with a different schema too (.d is never rewritten)"; {r:.part.stub[root;2022.01.03;`trade;schema[2022.01.03;`quote]]; (r; S1~snap P[root;2022.01.03;`trade])}; (`exists; 1b)];
.ut.match["an existing stub"; {s:snap P[root;2022.01.01;`quote]; r:.part.stub[root;2022.01.01;`quote;schema[2022.01.03;`trade]]; (r; s~snap P[root;2022.01.01;`quote])}; (`exists; 1b)];
system"mkdir -p ",hdb,"/2022.01.01/justmade";
.ut.match["an empty directory (a writer between mkdir and its first file) is left to its writer"; {r:.part.stub[root;2022.01.01;`justmade;schema[2022.01.03;`trade]]; (r; key P[root;2022.01.01;`justmade])}; (`exists; `symbol$())];
(` sv P[root;2022.01.01;`halfway],`time) set 1#0D09:00;
.ut.match["a half-written table (one column, no .d yet)"; {s:snap P[root;2022.01.01;`halfway]; r:.part.stub[root;2022.01.01;`halfway;schema[2022.01.03;`trade]]; (r; s~snap P[root;2022.01.01;`halfway]; key P[root;2022.01.01;`halfway])}; (`exists; 1b; `s#enlist `time)];
system"rm -rf ",hdb,"/2022.01.01/justmade ",hdb,"/2022.01.01/halfway";

.ut.feature ".part.stub refuses what it cannot do safely";
.ut.err["a schema that is not a table"; {.part.stub[root;2022.01.01;`x;`a`b!1 2]}; "part.stub: schema must be an unkeyed table"];
.ut.err["a schema with a symbol column that is not enumerated cannot be built"; {.part.stub[root;2022.01.01;`x;([] time:1#0D; sym:1#`a)]}; "part.stub: cannot build x*"];
.ut.match["and leaves neither a table nor a build"; {(()~key P[root;2022.01.01;`x]; wip root)}; (1b; 0)];
.ut.err["a path holding whitespace"; {.part.stub[tmp,"/has space/hdb";2022.01.01;`x;schema[2022.01.03;`trade]]}; "part: path holds whitespace*"];
.ut.true["which creates nothing"; {()~key hsym `$tmp,"/has space"}];

.ut.feature "the race, window 1: the writer's first file lands between the check and the rename";
U:.part.i.uniq;
.part.i.uniq:{[] (` sv P[root;2022.02.01;`racer],`price) set 1 2 3f; U[]};
LOGS:();
.ut.match["the rename is refused: `exists, not an error"; {.part.stub[root;2022.02.01;`racer;schema[2022.01.03;`trade]]}; `exists];
.ut.match["the writer's directory holds exactly what the writer put there"; {(key P[root;2022.02.01;`racer]; get ` sv P[root;2022.02.01;`racer],`price)}; (`s#enlist `price; 1 2 3f)];
.ut.match["the loser removed its own build"; {wip root}; 0];
.ut.true["and said so at debug level only"; {logged[`debug;"part.stub: *written by another writer first, left alone"] and not any `warn`error in first each LOGS}];
.part.i.uniq:U;
system"rm -rf ",hdb,"/2022.02.01";

.ut.feature "the race, window 2: the writer's bare mkdir lands there, the stub replaces it, the writer carries on";
mkWin:{[t] .part.i.uniq:{[t;u] system"mkdir -p ",hdb,"/2022.02.02/",string t; U[]}[t]; r:.part.stub[root;2022.02.02;t;schema[2022.01.03;`trade]]; .part.i.uniq:U; r};
rows:([] time:0D10:00 0D10:01 0D10:02; sym:`Z`Y`Z; price:7 8 9f);
rdT:{[t] m:get ` sv P[root;2022.02.02;t],`; s:get ` sv root,`sym; ([] time:m`time; sym:s "j"$m`sym; price:m`price)};
.ut.match["the stub lands on the empty directory"; {mkWin `viaUpsert}; `created];
.ut.match["a writer by upsert (.hdbw.append) then .d: its rows are intact, once"; {(` sv P[root;2022.02.02;`viaUpsert],`) upsert .Q.en[root] rows; (` sv P[root;2022.02.02;`viaUpsert],`.d) set cols rows; rdT `viaUpsert}; rows];
.ut.match["a writer by set: its rows are intact"; {mkWin `viaSet; (` sv P[root;2022.02.02;`viaSet],`) set .Q.en[root] rows; rdT `viaSet}; rows];
.ut.match["a writer by .Q.dpft (the RDB end-of-day save): its rows are intact, sym-sorted"; {mkWin `viaDpft; viaDpft::rows; .Q.dpft[root;2022.02.02;`sym;`viaDpft]; rdT `viaDpft}; `sym xasc rows];
.ut.match["no build is left behind"; {wip root}; 0];
system"rm -rf ",hdb,"/2022.02.02";

.ut.feature "both orders without a race";
.ut.match["stub first, then the owner appends: only the owner's rows"; {.part.stub[root;2022.02.03;`ord;schema[2022.01.03;`trade]]; (` sv P[root;2022.02.03;`ord],`) upsert .Q.en[root] rows; count get ` sv P[root;2022.02.03;`ord],`}; 3];
.ut.match["owner first, then the stub: `exists, bytes unchanged"; {s:snap P[root;2022.02.03;`ord]; r:.part.stub[root;2022.02.03;`ord;schema[2022.01.03;`trade]]; (r; s~snap P[root;2022.02.03;`ord])}; (`exists; 1b)];
system"rm -rf ",hdb,"/2022.02.03";

.ut.feature ".part.scan";
system"mkdir -p ",hdb,"/ingestState ",hdb,"/2022.01.03/.hidden";
(hsym `$hdb,"/2022.01.09") 0: enlist "a file named like a partition";
sc:.part.scan root;
.ut.match["one row per partition directory, in name order"; {sc`part}; `2022.01.01`2022.01.02`2022.01.03`2022.01.04];
.ut.match["with the table directories each holds; hidden entries are not tables"; {asc each sc`tabs}; (`s#`doc`quote`trade; `s#`doc`quote; `s#`quote`trade; `s#`quote`trade)];
.ut.match["every row names the directory that holds the partition"; {distinct sc`dir}; enlist root];
.ut.match["a missing root scans empty"; {count .part.scan tmp,"/nope"}; 0];
.ut.match["a file as root scans empty"; {count .part.scan ` sv root,`sym}; 0];
.ut.match["an empty scan keeps the columns"; {cols .part.scan tmp,"/nope"}; `dir`part`tabs];
system"rm -rf ",hdb,"/2022.01.09 ",hdb,"/2022.01.03/.hidden";

.ut.feature ".part.fill gives every partition every table, touching nothing that exists";
BEFORE:{[r] p:` sv r`dir`part; ts:r`tabs; (p,/:ts)!{[p;t] snap ` sv p,t}[p] each ts} each sc;
SYMB:read1 ` sv root,`sym;
delete sym from `.;                                             / the fill needs no sym domain in the process
LOGS:();
r:.part.fill[root;`nosuch`doc];
.ut.match["a table list restricts the fill (trade is still missing from 2022.01.02)"; {(r; ()~key P[root;2022.01.02;`trade])}; (([] part:`2022.01.03`2022.01.04; tab:`doc`doc); 1b)];
.ut.match["(::) fills every table any partition holds"; {.part.fill[root;::]}; ([] part:enlist `2022.01.02; tab:enlist `trade)];
.ut.match["a second run has nothing to do"; {count .part.fill[root;::]}; 0];
.ut.true[".Q.chk agrees there is nothing left to fill"; {all 0=count each .Q.chk root}];
.ut.true["every table directory that existed before is byte-identical"; {all {[b] all {[b;p] b[p]~snap ` sv p}[b] each key b} each BEFORE}];
.ut.true["the sym file is byte-identical"; {SYMB~read1 ` sv root,`sym}];
.ut.match["stubs are empty and carry the latest partition's columns"; {(count get ` sv P[root;2022.01.02;`trade],`; cols get ` sv P[root;2022.01.04;`doc],`)}; (0; `time`sym`text`vectorID)];
.ut.match["no build is left behind"; {wip root}; 0];
.ut.match["an empty scan fills nothing"; {count .part.fill[tmp,"/nope";::]}; 0];
.ut.match["a table no partition holds is not invented"; {count .part.fill[root;`nosuch]}; 0];
.ut.false["none of it logged a warning or an error"; {any `warn`error in first each LOGS}];

.ut.feature ".part.fill reads the schema from the latest copy that reads";
// 2022.01.05 is being written: `late has one column and no .d yet. 2022.01.03 holds a finished copy.
w[2022.01.03;`late;([] time:enlist 0D; sym:enlist `A; old:enlist 1)];
(` sv P[root;2022.01.05;`late],`time) set 1#0D09:00;
(` sv P[root;2022.01.05;`trade],`) set .Q.en[root] trade;
delete sym from `.;
H:snap P[root;2022.01.05;`late];
LOGS:();
.ut.match["a half-written latest copy is passed over for the next one"; {r:.part.fill[root;enlist `late]; (r`part; cols get ` sv P[root;2022.01.01;`late],`)}; (`2022.01.01`2022.01.02`2022.01.04; `time`sym`old)];
.ut.true["the half-written copy is untouched"; {H~snap P[root;2022.01.05;`late]}];
system"rm -rf ",hdb,"/2022.01.0[1-4]/late";
.ut.match["with no copy that reads, the table is skipped this time, not an error"; {count .part.fill[root;enlist `late]}; 0];
.ut.true["and that is logged as a warning naming the table"; {logged[`warn;"part.fill: no readable copy of table(s) late*"]}];
.ut.match["the other tables are still filled in the same call"; {`part`tab xasc .part.fill[root;::]}; ([] part:`2022.01.05`2022.01.05; tab:`doc`quote)];
system"rm -rf ",hdb,"/2022.01.05";

.ut.feature ".part.fill carries on past a partition it cannot write";
w[2022.01.06;`extra;([] time:enlist 0D; sym:enlist `A; n:enlist 1)];
delete sym from `.;
system"chmod a-w ",hdb,"/2022.01.02";
LOGS:();
r2:.part.fill[root;enlist `extra];
system"chmod u+w ",hdb,"/2022.01.02";
.ut.match["the others are filled"; {r2`part}; `2022.01.01`2022.01.03`2022.01.04];
.ut.true["the failure is logged as an error naming the partition and table"; {logged[`error;"part.fill: 2022.01.02/extra not filled: *"]}];
.ut.match["and its build was removed"; {wip root}; 0];
.ut.match["the next fill completes it"; {.part.fill[root;enlist `extra]}; ([] part:enlist `2022.01.02; tab:enlist `extra)];

.ut.feature ".part.sweep removes abandoned builds only";
(` sv root,.part.wip,`old1,`) set schema[2022.01.03;`trade];
(` sv root,.part.wip,`fresh1,`) set schema[2022.01.03;`trade];
system"touch -t 202001010000 ",hdb,"/stage$/old1";
.ut.match["a build older than the limit is removed, a fresh one is kept"; {n:.part.sweep[root;60]; (n; key ` sv root,.part.wip)}; (1; `s#enlist `fresh1)];
.ut.match["nothing old: nothing removed"; {.part.sweep[root;60]}; 0];
.ut.match["a root with no build directory"; {.part.sweep[tmp,"/nope";60]}; 0];
system"touch -t 202001010000 ",hdb,"/stage$/fresh1";
.ut.match[".part.fill sweeps as it goes"; {.part.fill[root;::]; wip root}; 0];

.ut.feature "int partitions: the latest copy is the highest number, not the last name";
iroot:hsym `$tmp,"/ihdb";
wi:{[p;t;rows] (` sv iroot,(`$string p),t,`) set .Q.en[iroot] rows};
wi[9;`a;([] sym:enlist `x; v9:enlist 1)];
wi[10;`a;([] sym:enlist `x; v10:enlist 1)];
wi[5;`b;([] sym:enlist `x; w:enlist 1)];
delete sym from `.;
.ut.match["partition 5 gets table a with partition 10's columns"; {r:.part.fill[iroot;enlist `a]; (r; cols get ` sv iroot,`5,`a,`)}; (([] part:enlist `5; tab:enlist `a); `sym`v10)];
.ut.match["and 9 and 10 get b"; {.part.fill[iroot;::]}; ([] part:`10`9; tab:`b`b)];

.ut.feature "a root relative to the working directory (the RDB saves into `:.)";
system"rm -rf ",tmp,"/ihdb/9/b"; system"cd ",tmp,"/ihdb";
.ut.match["fill and stub work on `:."; {r:.part.fill[`:.;::]; c:.part.stub[`:.;`11;`b;0!select from 0#get `:./5/b/]; (r; c; asc key `:./11; count key ` sv `:.,.part.wip)}; (([] part:enlist `9; tab:enlist `b); `created; `s#enlist `b; 0)];
system"cd ",.ut.home;
system"rm -rf ",tmp,"/ihdb/11";

.ut.feature "a segmented root (par.txt): each stub is built and placed inside its own segment";
sroot:hsym `$tmp,"/shdb"; seg1:hsym `$tmp,"/seg1"; seg2:hsym `$tmp,"/seg2";
system"mkdir -p ",tmp,"/shdb";
(` sv sroot,`par.txt) 0: (tmp,"/seg1"; tmp,"/seg2");
ws:{[seg;d;t;rows] (` sv seg,(`$string d),t,`) set .Q.en[sroot] rows};
ws[seg1;2022.03.01;`trade;trade]; ws[seg2;2022.03.02;`quote;quote];
delete sym from `.;
.ut.match["the scan covers every segment"; {s:.part.scan sroot; (s`dir; s`part)}; ((seg1;seg2); `2022.03.01`2022.03.02)];
.ut.match["each segment's partition gets the table it lacks"; {`part`tab xasc .part.fill[sroot;::]}; ([] part:`2022.03.01`2022.03.02; tab:`quote`trade)];
.ut.match["in its own segment"; {(count get ` sv seg1,`2022.03.01,`quote,`; count get ` sv seg2,`2022.03.02,`trade,`)}; (0; 0)];
.ut.match["builds were made under the segment, not the root, and none is left"; {(()~key ` sv sroot,.part.wip; wip seg1; wip seg2)}; (1b; 0; 0)];

.ut.feature "stubs carry a .stub marker";
.ut.true["a stub made by .part.stub has it, with by= and at="; {.part.isStub[root;2022.01.01;`quote] and all `by`at in key .part.i.readKv ` sv P[root;2022.01.01;`quote],`.stub}];
.ut.true["a stub made by the fill has it"; {.part.isStub[root;2022.01.02;`trade]}];
.ut.false["a table its writer wrote does not"; {.part.isStub[root;2022.01.03;`trade]}];
.ut.match["a stub has no .owner: .part.owner is an empty dictionary"; {.part.owner[root;2022.01.01;`quote]}; ()!()];
.ut.false["a missing table is not a stub"; {.part.isStub[root;2022.01.01;`nosuch]}];

.ut.feature ".part.ensureSym: the sym file is created once, as the 8-byte empty symbol list";
eroot:hsym `$tmp,"/esym";
.ut.match["a root with no sym gets one"; {.part.ensureSym eroot}; `created];
.ut.match["its bytes are ff 01 0b 00 00 00 00 00"; {read1 ` sv eroot,`sym}; 0xff010b0000000000];
.ut.match["which q reads as an empty symbol list"; {get ` sv eroot,`sym}; `symbol$()];
.ut.match["a second call (hsym or string root) finds it; the temp file is gone"; {(.part.ensureSym eroot; .part.ensureSym tmp,"/esym"; key eroot)}; (`exists; `exists; `s#enlist `sym)];
.ut.match["a sym that holds symbols is never touched"; {.Q.en[eroot] ([] s:`a`b`c); b:read1 ` sv eroot,`sym; r:.part.ensureSym eroot; (r; b~read1 ` sv eroot,`sym; get ` sv eroot,`sym)}; (`exists; 1b; `a`b`c)];
system"mkdir -p ",tmp,"/zsym; : > ",tmp,"/zsym/sym";
.ut.err["a zero-byte sym is a signal, not a repair"; {.part.ensureSym tmp,"/zsym"}; "part.ensureSym: *zero bytes*"];
.ut.match["and it is left as it was"; {hcount hsym `$tmp,"/zsym/sym"}; 0];
.ut.err["a root path holding whitespace is refused"; {.part.ensureSym tmp,"/has space"}; "part: path holds whitespace*"];

// ── ownership, build-aside commits, closure records: a root of its own, a stubbed catalog ──
ohdb:tmp,"/ohdb"; oroot:hsym `$ohdb;
.catalog.partitioned:`energy`weather`docs;
.catalog.persisted:{[] `energy`weather};
OWNERS:`energy`weather`docs!`rdb`rdb`batch;
.catalog.owner:{[t] $[t in key OWNERS; OWNERS t; `]};
TODAY:2026.03.10; .part.i.today:{[] TODAY};
setenv[`TPLOG_DIR; ""]; setenv[`IDB_DIR; ""]; setenv[`TPLOG_NAME; "tpLog"];
.part.ensureSym oroot;
en:([] time:0D09:00 0D09:01 0D09:02; sym:`B`A`B; kwh:1 2 3f);
we:([] time:enlist 0D09:00; sym:enlist `A; temp:enlist 20f);
dc:([] time:enlist 0D10:00; sym:enlist `d; n:enlist 1);
put:{[st;t;rows] (` sv st,t,`) set .Q.en[oroot] rows; st};
rd:{[d;t] m:get ` sv P[oroot;d;t],`; s:get ` sv oroot,`sym; flip cols[m]!{[s;m;c] v:m c; $[20h=type v; s "j"$v; v]}[s;m] each cols m};
stg:{[] count @[key; ` sv oroot,.part.wip; {()}]};
own:{[d;t] .part.owner[oroot;d;t]};

.ut.feature ".part.begin makes a build under stage$/<op>/<date>";
.part.setRole`rdb;
.ut.match[".part.setRole sets .part.role"; {.part.role}; `rdb];
B1:.part.begin[oroot;2026.03.01];
.ut.true["the build directory exists, under <root>/stage$, named for the date"; {(11h=type key B1) and (1_string B1) like ohdb,"/stage$/*/2026.03.01"}];
.ut.true["<op> is <procName>-<host tag>-<pid>-<seq>-<nanos>: this process's host tag and pid are in it"; {(string .part.i.opDir B1) like "*/q-",.part.hostTag[],"-",string[.z.i],"-*"}];
.ut.match[".part.abort removes it"; {.part.abort B1; stg[]}; 0];
.ut.err["a segmented root is refused with 'par.txt"; {system"mkdir -p ",tmp,"/segd"; (hsym `$tmp,"/segd/par.txt") 0: enlist tmp,"/seg1"; .part.begin[tmp,"/segd";2026.03.01]}; "par.txt*"];

.ut.feature ".part.end onto a date that does not exist: one rename exposes the whole date";
.ut.match["the first date of an empty root: the staged table is committed, nothing skipped"; {.part.end[oroot;2026.03.01;put[.part.begin[oroot;2026.03.01];`energy;en];()!()]}; `committed`skipped!(enlist `energy; `symbol$())];
.ut.match["the rows are live, the build is gone"; {(rd[2026.03.01;`energy]; stg[])}; (en; 0)];
.ut.match["the table carries .owner: role, writer, proc, delegate=0, complete=1, at"; {o:own[2026.03.01;`energy]; (o`role; o`writer; o`proc; o`delegate; o`complete; `at in key o)}; ("rdb"; "rdb"; enlist "q"; enlist "0"; enlist "1"; 1b)];
.ut.match["a second date with another table: committed"; {.part.end[oroot;2026.03.02;put[.part.begin[oroot;2026.03.02];`weather;we];()!()]}; `committed`skipped!(enlist `weather; `symbol$())];
.ut.match["the date arrived whole: the table it lacks came with it as a stub (marked .stub)"; {(asc key ` sv oroot,`2026.03.02; .part.isStub[oroot;2026.03.02;`energy]; count get ` sv P[oroot;2026.03.02;`energy],`; .part.isStub[oroot;2026.03.02;`weather])}; (`s#`energy`weather; 1b; 0; 0b)];
.ut.match["and the fill gave the earlier date the table it lacked"; {(.part.isStub[oroot;2026.03.01;`weather]; cols get ` sv P[oroot;2026.03.01;`weather],`)}; (1b; `time`sym`temp)];
.ut.match["a table the catalog does not list as partitioned is not stubbed"; {()~key P[oroot;2026.03.02;`docs]}; 1b];
.ut.match["a build with no table onto a missing date, in a root where no partition holds anything, creates nothing"; {r:.part.end[tmp,"/efresh";2026.03.01;.part.begin[tmp,"/efresh";2026.03.01];()!()]; (r; ()~key hsym `$tmp,"/efresh/2026.03.01")}; (`committed`skipped!(`symbol$(); `symbol$()); 1b)];
.ut.match["a build with no table onto a missing date of a root that holds tables: the date appears with every table as a stub"; {r:.part.end[oroot;2026.03.03;.part.begin[oroot;2026.03.03];()!()]; (r`committed; asc key ` sv oroot,`2026.03.03; .part.isStub[oroot;2026.03.03] each `energy`weather)}; (`symbol$(); `s#`energy`weather; 11b)];

.ut.feature ".part.end onto a date that exists: table by table";
system"rm -rf ",ohdb,"/2026.03.01/weather";
.ut.match["a missing table is renamed in"; {r:.part.end[oroot;2026.03.01;put[.part.begin[oroot;2026.03.01];`weather;we];()!()]; (r`committed; rd[2026.03.01;`weather]; .part.isStub[oroot;2026.03.01;`weather])}; (enlist `weather; we; 0b)];
.ut.match["a stub is replaced by the owner's table"; {r:.part.end[oroot;2026.03.02;put[.part.begin[oroot;2026.03.02];`energy;en];()!()]; (r`committed; rd[2026.03.02;`energy]; .part.isStub[oroot;2026.03.02;`energy]; (own[2026.03.02;`energy])`role)}; (enlist `energy; en; 0b; "rdb")];
.ut.match["the owner replaces its own directory"; {r:.part.end[oroot;2026.03.02;put[.part.begin[oroot;2026.03.02];`energy;2#en];()!()]; (r`committed; count rd[2026.03.02;`energy])}; (enlist `energy; 2)];
.ut.match["two tables in one build: both committed; the other tables of the date are untouched"; {s:snap P[oroot;2026.03.01;`weather]; st:.part.begin[oroot;2026.03.02]; put[st;`energy;en]; put[st;`weather;we,we]; r:.part.end[oroot;2026.03.02;st;()!()]; (asc r`committed; count rd[2026.03.02;`weather]; s~snap P[oroot;2026.03.01;`weather])}; (`s#`energy`weather; 2; 1b)];
.ut.match["opts`complete 0b marks a partial day in .owner"; {.part.end[oroot;2026.03.03;put[.part.begin[oroot;2026.03.03];`energy;en];enlist[`complete]!enlist 0b]; (own[2026.03.03;`energy])`complete}; enlist "0"];
.ut.match["no build is left behind by any of it"; {stg[]}; 0];

.ut.feature ".part.end refuses before anything moves";
S2:snap P[oroot;2026.03.02;`energy];
.ut.err["a staged table without .d (not a complete splay)"; {st:.part.begin[oroot;2026.03.02]; put[st;`weather;we]; (` sv st,`energy,`time) set 1#0D09:00; .part.end[oroot;2026.03.02;st;()!()]}; "part.end: staged table(s) without .d*energy"];
.ut.match["... the live tables are untouched (the complete one of the same build too) and the build is removed"; {(S2~snap P[oroot;2026.03.02;`energy]; count rd[2026.03.02;`weather]; stg[])}; (1b; 2; 0)];
.ut.err["a table this role does not own (docs belongs to batch)"; {.part.end[oroot;2026.03.02;put[.part.begin[oroot;2026.03.02];`docs;dc];()!()]}; "ownership: rdb may not write docs for 2026.03.02: owned by batch"];
.ut.match["... nothing was created and the build is removed"; {(()~key P[oroot;2026.03.02;`docs]; stg[])}; (1b; 0)];
.ut.err["a directory whose .owner names another role is never replaced (the on-disk refusal)"; {(` sv P[oroot;2026.03.02;`energy],`.owner) 0: ("role=wdb";"writer=wdb";"delegate=0";"complete=1"); .part.end[oroot;2026.03.02;put[.part.begin[oroot;2026.03.02];`energy;1#en];()!()]}; "ownership: *written for role wdb, not the table's owner rdb*"];
.ut.match["... it keeps its rows and the foreign marker"; {(count rd[2026.03.02;`energy]; (own[2026.03.02;`energy])`role; stg[])}; (3; "wdb"; 0)];
(` sv P[oroot;2026.03.02;`energy],`.owner) 0: ("role=rdb";"writer=rdb";"delegate=0";"complete=1");

.ut.feature ".part.check: the owner, the batch delegate on a closed date, everyone else refused";
.ut.match["the owning role"; {.part.setRole`rdb; .part.check[oroot;2026.03.02;`energy]}; `owner];
.ut.match["the owner on the current day and a future day too"; {(.part.check[oroot;TODAY;`energy]; .part.check[oroot;TODAY+1;`energy])}; `owner`owner];
.ut.match["batch on its own table, any date, the current day included"; {.part.setRole`batch; (.part.check[oroot;2026.03.02;`docs]; .part.check[oroot;TODAY;`docs])}; `owner`owner];
.ut.match["batch on a table it does not own, a historical date (no log, no staging, no record): delegate"; {.part.check[oroot;2020.01.01;`energy]}; `delegate];
.ut.err["rule 1: the current day is always open"; {.part.check[oroot;TODAY;`energy]}; "ownership: batch may not write energy for 2026.03.10: owned by rdb (the date is open)"];
.ut.err["rule 1: so is a later day"; {.part.check[oroot;TODAY+3;`energy]}; "ownership: *(the date is open)"];
system"mkdir -p ",tmp,"/tplogs ",tmp,"/idb/stage/2026.03.06";
(hsym `$tmp,"/tplogs/tpLog2026.03.05") set ();
setenv[`TPLOG_DIR; tmp,"/tplogs"];
.ut.err["rule 2: a past date whose tickerplant log exists and that has no closure record (the closing day)"; {.part.check[oroot;2026.03.05;`energy]}; "ownership: batch may not write energy for 2026.03.05: owned by rdb (the date is open)"];
.ut.match["... the same date with TPLOG_DIR unset is not open (a bare q batch.q has rule 1 and the record only)"; {setenv[`TPLOG_DIR; ""]; r:.part.isOpen[oroot;2026.03.05]; setenv[`TPLOG_DIR; tmp,"/tplogs"]; r}; 0b];
setenv[`IDB_DIR; tmp,"/idb"];
.ut.err["rule 3: a past date with intraday staging and no closure record"; {.part.check[oroot;2026.03.06;`energy]}; "ownership: *2026.03.06*(the date is open)"];
.ut.match[".part.isOpen by each rule, and a date none applies to"; {.part.isOpen[oroot] each (TODAY; 2026.03.05; 2026.03.06; 2026.03.04)}; 1110b];
.ut.match["a partition that is not a date is never open"; {.part.isOpen[oroot;`12]}; 0b];
.ut.err["a role that owns nothing"; {.part.setRole`ingest; .part.check[oroot;2026.03.02;`energy]}; "ownership: ingest may not write energy for 2026.03.02: owned by rdb"];
.ut.err["a process that never set its role"; {.part.setRole`; .part.check[oroot;2026.03.02;`energy]}; "ownership: a process with no writer role*"];
.ut.err["a table the catalog gives no owner"; {.part.setRole`rdb; .part.check[oroot;2026.03.02;`nosuch]}; "ownership: rdb may not write nosuch for 2026.03.02: the table has no owner in the catalog"];
.ut.match["without .catalog.owner the two built-in rules apply: rdb owns the persisted tables, batch the rest"; {o:.catalog.owner; .catalog.owner:0N; r:@[{![`.catalog;();0b;enlist `owner]; (.part.i.owner each `energy`docs`nosuch; .part.i.owned`rdb; .part.i.owned`batch; .part.i.owned`wdb)}; ::; {x}]; .catalog.owner:o; r}; (`rdb`batch`; `energy`weather; enlist `docs; `symbol$())];

.ut.feature "closure records";
.ut.match["a date with no record: not closed, not complete, an empty dictionary"; {(.part.closed[oroot;2026.03.05]; .part.complete[oroot;2026.03.05]; .part.closure[oroot;2026.03.05])}; (0b; 0b; ()!())];
.part.setRole`rdb;
C1:.part.close[oroot;2026.03.05;`complete`reason`epoch`msgs`rows`skipped!(0b; "missing-log"; 7; 12; `energy`weather!3 1; enlist `weather)];
.ut.match["a partial day is written with every key, as key=value text"; {read0[.part.i.closureFile[oroot;2026.03.05]] where not read0[.part.i.closureFile[oroot;2026.03.05]] like "at=*"}; ("date=2026.03.05";"complete=0";"reason=missing-log";"by=rdb";"proc=q";"epoch=7";"msgs=12";"rows=energy:3,weather:1";"skipped=weather")];
.ut.match["it reads back as a dictionary of strings, in the record's key order"; {c:.part.closure[oroot;2026.03.05]; (key c; c`reason; c`rows; c`epoch)}; (`date`complete`reason`by`proc`epoch`msgs`rows`skipped`at; "missing-log"; "energy:3,weather:1"; enlist "7")];
.ut.match["closed, not complete"; {(.part.closed[oroot;2026.03.05]; .part.complete[oroot;2026.03.05])}; 10b];
.ut.match["a closed date is no longer open, complete or not: the batch delegate may repair it"; {.part.setRole`batch; r:(.part.isOpen[oroot;2026.03.05]; .part.check[oroot;2026.03.05;`energy]); .part.setRole`rdb; r}; (0b; `delegate)];
.ut.match["a complete=0 record is replaced by a later one; the defaults are complete=1, by the role, epoch and msgs -1, empty rows"; {.part.close[oroot;2026.03.05;()!()]; c:.part.closure[oroot;2026.03.05]; (c`complete; c`reason; c`by; c`epoch; c`msgs; c`rows; .part.complete[oroot;2026.03.05])}; (enlist "1"; ""; "rdb"; "-1"; "-1"; ""; 1b)];
.ut.err["a complete=1 record is never replaced"; {.part.close[oroot;2026.03.05;enlist[`complete]!enlist 0b]}; "part.close: 2026.03.05 already has a complete closure record*"];
.ut.match["... and is unchanged"; {(.part.closure[oroot;2026.03.05])`complete}; enlist "1"];
.ut.match["an empty day still gets a record (no rows, no tables)"; {.part.close[oroot;2026.03.07;`rows`msgs!((`symbol$())!`long$(); 0)]; c:.part.closure[oroot;2026.03.07]; (c`complete; c`rows; c`msgs)}; (enlist "1"; ""; enlist "0")];
.ut.match[".part.closedDates lists the dates with a record, ascending; temp files and markers are not dates"; {.part.close[oroot;2026.03.04;enlist[`complete]!enlist 0b]; (` sv oroot,.part.closedDir,`.migrated.x) 0: enlist "at=now"; .part.closedDates oroot}; `s#2026.03.04 2026.03.05 2026.03.07];
.ut.match["a root with no closed$ directory has no closed dates"; {.part.closedDates tmp,"/esym"}; `date$()];
.ut.match["the record is readable from bash the way rotate-logs.sh reads it"; {"J"$first system"grep -c '^complete=1$' '",ohdb,"/closed$/2026.03.05'"}; 1];
.ut.match["no temp file is left in closed$"; {count k where (string k:key ` sv oroot,.part.closedDir) like "*.tmp.*"}; 0];

.ut.feature "the batch delegate's directory: the owner skips it unless forced";
.part.setRole`batch;
.ut.match["batch rewrites a table it does not own on a closed date: committed, marked delegate=1 for the owner's role"; {r:.part.end[oroot;2026.03.05;put[.part.begin[oroot;2026.03.05];`energy;2#en];()!()]; o:own[2026.03.05;`energy]; (r`committed; o`role; o`writer; o`delegate)}; (enlist `energy; "rdb"; "batch"; enlist "1")];
.ut.err["batch on the current day is refused by .part.end too, before anything moves"; {.part.end[oroot;TODAY;put[.part.begin[oroot;TODAY];`energy;en];()!()]}; "ownership: *(the date is open)"];
.ut.match["... no date directory, no build"; {(()~key ` sv oroot,`$string TODAY; stg[])}; (1b; 0)];
.part.setRole`rdb;
.ut.match["the owner committing that date later skips the delegate's table and reports it; its other tables are committed"; {st:.part.begin[oroot;2026.03.05]; put[st;`energy;en]; put[st;`weather;we]; r:.part.end[oroot;2026.03.05;st;()!()]; (r; count rd[2026.03.05;`energy]; (own[2026.03.05;`energy])`writer)}; (`committed`skipped!(enlist `weather; enlist `energy); 2; "batch")];
.ut.match["with opts`force the owner replaces it"; {r:.part.end[oroot;2026.03.05;put[.part.begin[oroot;2026.03.05];`energy;en];enlist[`force]!enlist 1b]; o:own[2026.03.05;`energy]; (r; count rd[2026.03.05;`energy]; o`writer; o`delegate)}; (`committed`skipped!(enlist `energy; `symbol$()); 3; "rdb"; enlist "0")];
.ut.match["a delegate replaces a delegate's directory (a second correction)"; {.part.setRole`batch; .part.end[oroot;2026.03.05;put[.part.begin[oroot;2026.03.05];`energy;1#en];()!()]; r:.part.end[oroot;2026.03.05;put[.part.begin[oroot;2026.03.05];`energy;2#en];()!()]; .part.setRole`rdb; (r`committed; count rd[2026.03.05;`energy])}; (enlist `energy; 2)];

.ut.feature ".part.write: begin, one splay, end";
.ut.match["returns the rows committed; the table is sym-sorted with `p#, enumerated, and carries .owner"; {n:.part.write[oroot;2026.03.08;`energy;en;()!()]; m:get ` sv P[oroot;2026.03.08;`energy],`; (n; rd[2026.03.08;`energy]; attr m`sym; type m`sym; (own[2026.03.08;`energy])`role)}; (3; `sym xasc en; `p; 20h; "rdb")];
.ut.match["a keyed table is written unkeyed"; {.part.write[oroot;2026.03.08;`weather;1!we;()!()]; rd[2026.03.08;`weather]}; we];
.ut.err["refused before anything is built when the role may not write the table"; {.part.write[oroot;2026.03.08;`docs;dc;()!()]}; "ownership: rdb may not write docs*"];
.ut.match["0 when the commit skipped a delegate's directory"; {.part.write[oroot;2026.03.05;`energy;en;()!()]}; 0];
.ut.match["no build is left behind"; {stg[]}; 0];

.ut.feature ".part.end: a replacement that fails after the live table was moved aside puts it back; the only copy is never removed";
// r2 review S2-2. A replacement is two renames: the live table into the build, the new one in.
// The second is made to fail here by wrapping .part.i.rename (the one seam every rename goes through).
.part.setRole`rdb; KD:2026.02.20; LOGS:();
.part.end[oroot;KD;put[.part.begin[oroot;KD];`energy;en];()!()];
K0:snap P[oroot;KD;`energy];
RN:.part.i.rename;
isNew:{[a] (s like "*/stage$/*") and (s:string a) like "*/2026.02.20/energy"};                   / the staged (new) table of a build of KD
replace1:{[] .part.end[oroot;KD;put[.part.begin[oroot;KD];`energy;1#en];()!()]};
.ut.err["the new table cannot be renamed in (every attempt): a signal that says the old table was put back"; {.part.i.rename:{[a;b] $[isNew a; "injected: rename refused"; RN[a;b]]}; r:@[replace1; ::; {x}]; .part.i.rename:RN; 'r}; "part.end: 2026.02.20/energy not replaced, the table that was there was put back: part.end: cannot place *2026.02.20/energy: injected: rename refused"];
.ut.match["... the live table is byte-identical to what it was (rows, .d, .owner) and the build is removed"; {(K0~snap P[oroot;KD;`energy]; rd[KD;`energy]; stg[])}; (1b; en; 0)];
.ut.err["a stub that a fill lands at the live path on every attempt does not stop the restore: the stub is moved out and the old table put back"; {.part.i.rename:{[a;b] if[isNew a; .part.i.rename:RN; .part.stub[oroot;KD;`energy;0#.Q.en[oroot] en]; .part.i.rename:WRAP; :"injected: rename refused"]; RN[a;b]}; WRAP::.part.i.rename; r:@[replace1; ::; {x}]; .part.i.rename:RN; 'r}; "part.end: 2026.02.20/energy not replaced, the table that was there was put back: *"];
.ut.match["... byte-identical again, not a stub, nothing left under stage$"; {(K0~snap P[oroot;KD;`energy]; .part.isStub[oroot;KD;`energy]; stg[])}; (1b; 0b; 0)];
.ut.err["neither the new table nor the old one can be renamed into the live path: the signal says the only copy is kept"; {.part.i.rename:{[a;b] $[(string b) like "*/2026.02.20/energy"; "injected: rename refused"; RN[a;b]]}; r:@[replace1; ::; {x}]; .part.i.rename:RN; 'r}; "part.end: 2026.02.20/energy NOT replaced and NOT restored: its only copy is kept under stage$/*"];
KOP:{[] ` sv oroot,.part.wip,first key ` sv oroot,.part.wip};
KDEAD:`$"WDB-",.part.hostTag[],"-",string["J"$first system"sh -c 'echo $$'"],"-1-123";    / a build name of this host whose process is gone
.ut.match["... the live path is empty, and the build was NOT removed: it holds the old table byte for byte, under old.energy.0"; {(()~key P[oroot;KD;`energy]; stg[]; K0~snap ` sv KOP[],`old.energy.0)}; (1b; 1; 1b)];
.ut.match["... the build carries .keep (table, date, live path, the copy, the reason) and the error is logged with both paths"; {k:.part.i.readKv ` sv KOP[],`.keep; (k`table; k`date; k[`live]~.part.i.str P[oroot;KD;`energy]; k[`old]~.part.i.str ` sv KOP[],`old.energy.0; k[`reason] like "*injected: rename refused"; logged[`error;"part.end: 2026.02.20/energy could not be replaced*only copy is *old.energy.0*"])}; ("energy"; "2026.02.20"; 1b; 1b; 1b; 1b)];
.ut.match["a kept build is never removed: not by .part.abort, not by the sweep when its process is dead, not by age, not by another process (the marker alone)"; {
    .part.abort ` sv KOP[],`$string KD; a:stg[];
    dead:KDEAD;
    system"mv '",(.part.i.str KOP[]),"' '",ohdb,"/stage$/",string[dead],"'";
    .part.i.keptOps:`symbol$();                                             / as a process that never saw the failure
    system"touch -t 202001010000 '",ohdb,"/stage$/",string[dead],"'";
    (a; .part.i.dead dead; .part.sweep[oroot;0]; key ` sv oroot,.part.wip; K0~snap ` sv oroot,.part.wip,dead,`old.energy.0)}; (1; 1b; 0; enlist KDEAD; 1b)];
.ut.match["the operator's remedy: move the copy back, then remove the build; the table is whole"; {RN[` sv KOP[],`old.energy.0; P[oroot;KD;`energy]]; system"rm -rf '",(.part.i.str KOP[]),"'"; (K0~snap P[oroot;KD;`energy]; rd[KD;`energy]; stg[])}; (1b; en; 0)];
.ut.match["an ownership refusal met after the live table was moved aside (another role's directory appeared there) keeps the old copy too"; {
    .part.i.rename:{[a;b] if[isNew a; system"mkdir -p '",(.part.i.str b),"'"; (` sv b,`.owner) 0: enlist "role=wdb"; :"injected: rename refused"]; RN[a;b]};
    r:@[replace1; ::; {x}]; .part.i.rename:RN;
    k:` sv KOP[],`old.energy.0;
    (r like "part.end: 2026.02.20/energy NOT replaced and NOT restored*"; (own[KD;`energy])`role; K0~snap k)}; (1b; "wdb"; 1b)];
system"rm -rf '",ohdb,"/2026.02.20/energy' '",ohdb,"/stage$'"; .part.i.keptOps:`symbol$();
.ut.match["a failure before anything moved (the first rename aside fails) leaves the live table alone and removes the build as before"; {.part.end[oroot;KD;put[.part.begin[oroot;KD];`energy;en];()!()]; .part.i.rename:{[a;b] $[(string a) like "*/2026.02.20/energy"; "injected: rename refused"; RN[a;b]]}; r:@[replace1; ::; {x}]; .part.i.rename:RN; (r like "part.end: cannot place *injected: rename refused"; stg[])}; (1b; 0)];
.ut.match["... (the table is the one just written, untouched)"; {rd[KD;`energy]}; en];
LOGS:();

.ut.feature "a signal keeps its reason under a deep root (q cuts a signal at about 250 characters)";
// r3 review N1. With a full path ahead of the reason, a deep HDB root pushed the reason past
// q's cut: the operator (and every caller that matches on the text) lost why. The root here is
// more than 250 characters deep wherever the checkout sits, so the suite does not depend on it.
DEEP:tmp,"/deep/",("/" sv 3#enlist 80#"a-very-long-directory-name-"),"/hdb"; droot:hsym `$DEEP;
system"mkdir -p ",DEEP;
.part.ensureSym droot;
dput:{[st;t;rows] (` sv st,t,`) set .Q.en[droot] rows; st};
dreplace:{[] .part.end[droot;KD;dput[.part.begin[droot;KD];`energy;1#en];()!()]};
sig:{[f] @[f; ::; {x}]};
has:{[lvl;subs] any {[lvl;subs;l] (lvl=l 0) and all {[m;x] 0<count m ss x}[l 1] each subs}[lvl;subs] each LOGS};   / an entry of that level holding every substring
.ut.true["(the root is deeper than a signal is long)"; {250<count DEEP}];
.part.end[droot;KD;dput[.part.begin[droot;KD];`energy;en];()!()];
D0:snap P[droot;KD;`energy];
.ut.match["q really cuts: a 400-character signal arrives shorter, at about 250"; {count[sig {'400#"x"}] within 200 300}; 1b];
.ut.match["a rename that the OS refuses gives the OS's reason, without the path it was asked to move"; {.part.i.rename[` sv droot,`nosuch; ` sv droot,`other]}; "No such file or directory"];
.ut.match["the new table cannot be renamed in: the whole signal arrives, the reason at its end, and names the table by <date>/<table>"; {
    .part.i.rename:{[a;b] $[isNew a; "injected: rename refused"; RN[a;b]]}; r:sig dreplace; .part.i.rename:RN; r};
    "part.end: 2026.02.20/energy not replaced, the table that was there was put back: part.end: cannot place 2026.02.20/energy: injected: rename refused"];
.ut.match["... the old table is back, byte for byte, and the build is gone"; {(D0~snap P[droot;KD;`energy]; count @[key; ` sv droot,.part.wip; {()}])}; (1b; 0)];
.ut.true["... and the full paths are in the error log, which is not cut"; {has[`error; ("part.end: cannot place 2026.02.20/energy: injected: rename refused"; "from ",DEEP,"/stage$/"; "/2026.02.20/energy to ",DEEP,"/2026.02.20/energy")]}];
.ut.match["the first rename aside fails (nothing had moved): the reason arrives too"; {
    .part.i.rename:{[a;b] $[(string a) like "*/2026.02.20/energy"; "injected: rename refused"; RN[a;b]]}; r:sig dreplace; .part.i.rename:RN; r};
    "part.end: cannot place 2026.02.20/energy: injected: rename refused"];
.ut.match["neither the new table nor the old one can be placed: the kept-copy signal arrives whole"; {
    .part.i.rename:{[a;b] $[(string b) like "*/2026.02.20/energy"; "injected: rename refused"; RN[a;b]]}; r:sig dreplace; .part.i.rename:RN;
    (r like "part.end: 2026.02.20/energy NOT replaced and NOT restored: its only copy is kept under stage$/*/ (see .keep there and the error log)"; 250>count r)}; 11b];
DK:{[] ` sv droot,.part.wip,first key ` sv droot,.part.wip};
RN[` sv DK[],`old.energy.0; P[droot;KD;`energy]]; system"rm -rf '",DEEP,"/stage$'"; .part.i.keptOps:`symbol$();
.ut.match["(the operator's remedy put the table back)"; {D0~snap P[droot;KD;`energy]}; 1b];
.ut.match[".part.stub that cannot place its build: <partition>/<table> and the reason"; {
    .part.i.rename:{[a;b] "injected: rename refused"}; r:sig {.part.stub[droot;KD;`weather;0#.Q.en[droot] we]}; .part.i.rename:RN; r};
    "part.stub: cannot place 2026.02.20/weather: injected: rename refused"];
.ut.match["a marker or record that cannot be written (its name is taken by a directory): the file by its last two names, and the OS's reason"; {
    system"mkdir -p '",DEEP,"/closed$/2026.02.21/x'";
    r:sig {.part.close[droot;2026.02.21;()!()]};
    system"rm -rf '",DEEP,"/closed$/2026.02.21'";
    (r like "part: cannot write closed$/2026.02.21: ?*"; 0<count r ss "a-very-long"; 250>count r)}; 101b];
.ut.match["a zero-byte sym: the reason comes before the path"; {
    system"mkdir -p ",DEEP,"/z; : > ",DEEP,"/z/sym";
    r:sig {.part.ensureSym DEEP,"/z"};
    r like "part.ensureSym: the sym file exists with zero bytes: every .Q.en and every load of the root fails on it; restore it, or remove it if the root holds no data*"}; 1b];
.ut.true["... and the error log has the full path of that sym file"; {has[`error; ("part.ensureSym: the sym file exists with zero bytes"; DEEP,"/z/sym")]}];
system"rm -rf '",tmp,"/deep'";
LOGS:();

.ut.feature ".part.sweep: a build is removed when its process is dead (this host) or when it is old";
LIVE:.part.begin[oroot;2026.04.01];
DEADPID:"J"$first system"sh -c 'echo $$'";
mk:{[n] system"mkdir -p '",ohdb,"/stage$/",n,"/2026.04.01'"; `$n};
DEAD:mk "WDB-",.part.hostTag[],"-",string[DEADPID],"-1-123";
OTHER:mk "WDB-otherhost-",string[DEADPID],"-1-123";
ODD:mk "notabuildname";
.ut.false["(the pid used for the dead build is not alive)"; {.part.i.alive DEADPID}];
.ut.match["a build of this host whose process is gone is removed at once; a live one, another host's and an unparseable name are kept"; {n:.part.sweep[oroot;60]; (n; asc key ` sv oroot,.part.wip)}; (1; asc OTHER,ODD,last ` vs .part.i.opDir LIVE)];
// The mtime of a build five hours old: the instant five hours before `p` (UTC), to the minute, as a `touch -t` stamp read in UTC
// (TZ=UTC0). The stamp used to be the DATE of that instant followed by 0000 and read in local time: on a host whose zone is UTC, between
// 00:00 and 05:00 UTC, that is midnight of the day before — more than 24 hours ago — and the build was swept (seen on Linux at 00:39 UTC).
FIVEH:{[p] {x where x in .Q.n} 16#string p-0D05};
.ut.match["(the stamp of 'five hours ago' carries the time of day, whatever the hour the suite runs at: 00:39 UTC gives 19:39 of the day before, not its midnight)"; {(FIVEH 2026.12.04D00:39:12.5; FIVEH 2026.12.04D04:59:59; FIVEH 2026.03.01D05:00:00; FIVEH 2027.01.01D00:00:00)}; ("202612031939"; "202612032359"; "202603010000"; "202612311900")];
.ut.true["(a build stamped that way is five hours old to the minute on this host, in whatever zone it runs: between 4 h 58 and 5 h 02)"; {
    f:ohdb,"/stage$/.fiveh"; system"TZ=UTC0 touch -t ",FIVEH[.z.p]," '",f,"'";
    old:0<count system"find '",f,"' -mmin +298"; young:0=count system"find '",f,"' -mmin +302"; hdel hsym `$f; old and young}];
.ut.match["a .part.begin build is kept until PART_STAGE_MAX_AGE_HOURS (24 by default), whatever the stub limit"; {system"TZ=UTC0 touch -t ",FIVEH[.z.p]," '",ohdb,"/stage$/",string[OTHER],"'"; (.part.maxAgeHours[]; .part.sweep[oroot;0]; OTHER in key ` sv oroot,.part.wip)}; (24; 0; 1b)];
.ut.match["... and removed past it, by age alone; a live build of this process is kept even when old"; {system"touch -t 202001010000 '",ohdb,"/stage$/",string[OTHER],"' '",ohdb,"/stage$/",string[ODD],"'"; n:.part.sweep[oroot;60]; (n; key ` sv oroot,.part.wip)}; (2; enlist last ` vs .part.i.opDir LIVE)];
// S2-1: containers on network_mode: host share the host NAME but not pids. A build is judged by its pid only when its name carries this process's pid namespace
.ut.match["the host tag is the host name, plus +ns<digits of /proc/self/ns/pid> where there is one"; {t:.part.hostTag[]; h:string .z.h; n:.part.i.nsid[]; (t~h,$[count n; "+ns",n; ""]; all n in .Q.n; (10h=type .part.i.ns) and n~.part.i.nsid[])}; 111b];
// The read behind it, against a symbolic link made here (so it is exercised where there is no /proc), and against the real one. It returned () on every host: `system` gives the output of the last command of a shell list, and the command was "readlink ... || true"
NSLINK:ohdb,".nslink";
system"rm -f '",NSLINK,"'; ln -s 'pid:[4026531836]' '",NSLINK,"'";
.ut.match[".part.i.nsRead gives the digits of a namespace link's target (pid:[4026531836]), and \"\" for a path that is not there"; {(.part.i.nsRead NSLINK; .part.i.nsRead NSLINK,".absent")}; ("4026531836"; "")];
.ut.match["the pid namespace is read through it from .part.i.nsPath, once"; {p0:.part.i.nsPath; n0:.part.i.ns; .part.i.nsPath:NSLINK; .part.i.ns:(::); a:.part.i.nsid[]; .part.i.nsPath:NSLINK,".absent"; b:.part.i.nsid[]; .part.i.nsPath:p0; .part.i.ns:n0; (a; b; .part.hostTag[]~string[.z.h],$[count n0; "+ns",n0; ""])}; ("4026531836"; "4026531836"; 1b)];
system"rm -f '",NSLINK,"'";
.ut.match["on this host it is what `ls -l /proc/self/ns/pid` shows: digits on Linux, nothing where there is no /proc"; {l:@[system; "ls -l /proc/self/ns/pid 2>/dev/null"; {()}]; w:$[count l; (last " " vs first l) inter .Q.n; ""]; n:.part.i.nsid[]; (n~w; (0<count n)=.z.o like "l*")}; 11b];
NS0:.part.i.ns; .part.i.ns:"4026531836";
SAMENS:mk "WDB-",string[.z.h],"+ns4026531836-",string[DEADPID],"-1-123";
OTHERNS:mk "WDB-",string[.z.h],"+ns4026532999-",string[DEADPID],"-1-123";
NONS:mk "WDB-",string[.z.h],"-",string[DEADPID],"-1-123";
.ut.match["in a pid namespace: the host tag carries it, and so does every build name"; {(.part.hostTag[]; (string .part.i.uniq[]) like "q-",string[.z.h],"+ns4026531836-",string[.z.i],"-*")}; (string[.z.h],"+ns4026531836"; 1b)];
.ut.match["a build of the SAME host name in ANOTHER pid namespace (another container), or named without one, is never dead by its pid: the pid is not probed from here"; {(.part.i.dead SAMENS; .part.i.dead OTHERNS; .part.i.dead NONS)}; 100b];
.ut.match["... the sweep removes the dead build of this namespace only and leaves the other containers' builds, however dead their pid looks here"; {n:.part.sweep[oroot;60]; k:key ` sv oroot,.part.wip; (n; SAMENS in k; OTHERNS in k; NONS in k)}; (1; 0b; 1b; 1b)];
.ut.match["... which still go by age (PART_STAGE_MAX_AGE_HOURS)"; {system"touch -t 202001010000 '",ohdb,"/stage$/",string[OTHERNS],"' '",ohdb,"/stage$/",string[NONS],"'"; n:.part.sweep[oroot;60]; k:key ` sv oroot,.part.wip; (n; OTHERNS in k; NONS in k)}; (2; 0b; 0b)];
.part.i.ns:NS0;
.ut.match["PART_STAGE_MAX_AGE_HOURS is read from the environment"; {setenv[`PART_STAGE_MAX_AGE_HOURS; enlist "2"]; r:.part.maxAgeHours[]; setenv[`PART_STAGE_MAX_AGE_HOURS; ""]; r}; 2];
.ut.match[".part.touch refreshes the build's mtime"; {system"touch -t 202001010000 '",(.part.i.str .part.i.opDir LIVE),"'"; a:count .part.i.older[` sv oroot,.part.wip; 60]; .part.touch LIVE; (a; count .part.i.older[` sv oroot,.part.wip; 60])}; (1; 0)];
.part.abort LIVE;

.ut.feature ".part.migrate: the dates a pre-1.5 stack left on disk are closed once";
mhdb:tmp,"/mhdb"; mroot:hsym `$mhdb; midb:tmp,"/midb";
wm:{[d;t;rows] (` sv mroot,(`$string d),t,`) set .Q.en[mroot] rows};
wm[2026.02.01;`energy;en]; wm[2026.02.02;`energy;en]; wm[2026.02.03;`energy;en]; wm[2026.02.04;`energy;en]; wm[2026.02.05;`energy;en];
system"mkdir -p ",midb,"/today/3/energy ",midb,"/stale-2026.02.02/1/energy";
(hsym `$midb,"/.today-date") set 2026.02.04;
(hsym `$midb,"/.watermark") set 0D10:00;
(hsym `$midb,"/.final-flushed") set 2026.02.03;
(hsym `$midb,"/keepme") 0: enlist "not legacy staging";
.part.setRole`wdb; LOGS:();
M:.part.migrate[mroot;midb;2026.02.05];
.ut.match["dates before the TP's date with an HDB directory are closed; the stale-<d> date and the .today-date date are left for recovery; the TP's own date is not closed"; {(M`closed; asc M`left)}; (2026.02.01 2026.02.03; `s#2026.02.02 2026.02.04)];
.ut.match["the records say complete=1 reason=migration by the role, epoch and msgs -1"; {c:.part.closure[mroot;2026.02.01]; (c`complete; c`reason; c`by; c`epoch; c`msgs)}; (enlist "1"; "migration"; "wdb"; "-1"; "-1")];
.ut.match["the unclosed dates have no record"; {.part.closed[mroot] each 2026.02.02 2026.02.04 2026.02.05}; 000b];
.ut.match["the old staging is moved into <idbDir>/legacy-<stamp>/, everything else stays"; {k:key hsym `$midb; l:first k where (string k) like "legacy-????????T??????"; (asc k except l; asc key hsym `$midb,"/",string l)}; (`s#enlist `keepme; asc `$("today";".watermark";".final-flushed";"stale-2026.02.02";".today-date"))];
.ut.true["with a warning"; {logged[`warn;"part.migrate: pre-1.5 intraday staging*moved to*"]}];
.ut.match["the marker is written; a second run is a no-op"; {(not ()~key ` sv mroot,.part.closedDir,`.migrated; .part.migrate[mroot;midb;2026.02.09]; .part.closed[mroot;2026.02.05])}; (1b; `done; 0b)];
.ut.match["without an idbDir (the core RDB): every earlier date is closed"; {wm2:{[r;d] (` sv r,(`$string d),`energy,`) set .Q.en[r] en}[hsym `$tmp,"/mhdb2"]; wm2 each 2026.02.01 2026.02.02; r:.part.migrate[tmp,"/mhdb2";`;2026.02.02]; (r`closed; r`left; r`moved)}; (enlist 2026.02.01; `date$(); `symbol$())];
.ut.match["a date that already has a record keeps it"; {r3:hsym `$tmp,"/mhdb3"; (` sv r3,`2026.02.01,`energy,`) set .Q.en[r3] en; .part.close[r3;2026.02.01;`complete`reason!(0b;"gap")]; r:.part.migrate[r3;"";2026.02.05]; (r`closed; (.part.closure[r3;2026.02.01])`reason)}; (`date$(); "gap")];
.ut.err["an unknown TP date is refused (the calendar is never used instead)"; {.part.migrate[tmp,"/mhdb4";`;0Nd]}; "part.migrate: the tickerplant's date is not known"];
.ut.match["an empty root just gets its marker"; {r:.part.migrate[tmp,"/mhdb5";`;2026.02.05]; (r`closed; not ()~key hsym `$tmp,"/mhdb5/closed$/.migrated")}; (`date$(); 1b)];
setenv[`TPLOG_DIR; ""]; setenv[`IDB_DIR; ""];

.ut.feature "the roots mount with a build directory present, and query across stub dates";
// the q rule everything above rests on: `\l` of a root skips an entry whose name ends in "$"
// with whatever it holds. A build in flight while an HDB reloads (a complete splay, a truncated
// column file, junk text) and closure records (text) must not fail the load or show up as tables.
(` sv root,.part.wip,`leftover,`) set schema[2022.01.03;`trade];
(` sv root,.part.wip,`op1,`2022.01.09,`trade,`) set .Q.en[root] trade;
(` sv root,.part.wip,`op1,`2022.01.09,`trade,`price) 1: 4#read1 ` sv P[root;2022.01.03;`trade],`price;   / truncated column
(` sv root,.part.wip,`op1,`junk) 0: enlist "not q ( at all";
.part.setRole`rdb; .part.close[root;2022.01.03;()!()];                    / <root>/closed$/2022.01.03, key=value text
(` sv root,.part.closedDir,`.migrated) 0: enlist "at=now";
system"l ",hdb;
.ut.match["the root loads: stage$ (a splay, a truncated column, junk text) and closed$ (text) are skipped, not parsed"; {(asc .Q.pt; `leftover in tables[]; any (string key `.) like "*$"; all .Q.pv within 2022.01.01 2022.01.06)}; (`s#`doc`extra`quote`trade; 0b; 0b; 1b)];
.ut.match["rows are where their writers put them"; {(count trade; count quote; count doc; count extra)}; (3; 1; 1; 1)];
.ut.match["a query over a stub date returns no rows rather than an error"; {(count select from doc where date=2022.01.04; count select from trade where date=2022.01.02)}; (0; 0)];
system"l ",tmp,"/shdb";
.ut.match["the segmented root mounts and both tables query on both dates"; {(count select from trade where date within 2022.03.01 2022.03.02; count select from quote where date within 2022.03.01 2022.03.02)}; (2; 1)];
