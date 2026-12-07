// core/utils/part.q - partition primitives shared by every process that writes HDB partitions
//
// One home for everything a writer does to an HDB root, so the core RDB and every component
// writer (the WDB, batch-ingest's utils/hdbwrite.q and through it the document ingest listener
// and the dual-mode embedding loader) use the same sequences instead of `.Q.dpft`, `.Q.chk` or an
// in-place `set`:
//   * stubs ("an empty table where missing"), built aside and renamed in only where nothing is;
//   * owner writes: build the tables of a date aside (.part.begin), commit them by rename
//     (.part.end), with the per-table ownership rule checked before anything moves (.part.check)
//     and again against the markers on disk;
//   * the closure record of a date (.part.close): the commit point of "this day is saved";
//   * the sym file, created once and atomically (.part.ensureSym);
//   * the one-off migration of a pre-1.5 root (.part.migrate).
// It lives in core/utils because core/src/rdb.q needs it and the core cannot depend on a
// component. core/utils/main.q loads it right after the catalog, so every process has it;
// core/src/rdb.q and components/batch-ingest/utils/hdbwrite.q also load it when `.part.stub` is
// not defined yet (standalone loads). It needs nothing from main.q: it logs through `.log.*` when
// that is loaded, and reads the catalog (.catalog.owner / .catalog.partitioned) when it is there.
//
// On-disk layout it owns (spec v2 section 4.3):
//   <root>/sym                        .part.ensureSym (and the launcher's ra_ensure_sym)
//   <root>/<date>/<table>/.owner      written by an owner or delegate commit (key=value text)
//   <root>/<date>/<table>/.stub       written by a stub (key=value text)
//   <root>/stage$/<op>/...            every build-aside: stubs and owner builds
//   <root>/stage$/<op>/.keep          a build nothing removes: it holds the only copy of a table
//                                     whose replacement failed (.part.end, "Kept builds" below)
//   <root>/closed$/<yyyy.mm.dd>       the closure record of a date (key=value text)
//   <root>/closed$/.migrated          the migration marker
//   <root>/lease$/<name>.<gen>        a writer lease (.part.lease.*): key=value text, one file
//                                     per generation, created with link(2); the highest is current
// <op> is <procName>-<host tag>-<pid>-<seq>-<nanos>, unique within a host and across restarts;
// the host tag is the host name plus, on Linux, the pid namespace (.part.hostTag).
//
// Why the names end in "$". `\l <root>` walks every entry of the root, dot-directories included,
// and parses what it finds: a text file or a half-written column under <root>/.closed or
// <root>/.stage makes an HDB reload fail. An entry whose name ends in "$" is skipped with
// everything under it (.Q.l, .Q.L1; asserted by tests/unit/part-test.q so a q build where the
// rule differs fails loudly). Text files are also safe inside a splayed table directory (beside
// `.d`), which is where the two markers live; nowhere else.
//
// Why build aside. The HDB takes its table list from the latest partition and expects every
// partition to carry every partitioned table, so a writer of one table has to leave empty tables
// for the others. Doing that as check-then-write in place (`.Q.chk`, the former
// `.rdb.fillPartitions`) races another writer's FIRST write of the same <date>/<table>: the
// stub's column files and `.d` land on top of the writer's half-written directory. Measured on
// this tree (tests/unit/part-race-test.q reproduces it): 10 of 3000 date-writes lost every
// row of the owner; `.Q.chk` also raised after the caller's rows were already on disk and twice
// duplicated a partition's rows. So nobody creates a table directory at a live path except by
// renaming a complete directory:
//   1. build the complete splay aside, under <root>/stage$/<op>: same filesystem as the
//      partitions and invisible to every reader,
//   2. rename(2) it into place (q's `\r`, a bare rename(2)). For a stub the target must not
//      exist: the kernel refuses when the target is a directory holding anything at all, so an
//      existing table directory is never modified and its `.d` never rewritten, and the loser of
//      a race removes its own build and reports `exists. For an owner commit over an existing
//      directory the old one is renamed aside first, then the new one in (two renames: the
//      table is missing for microseconds; the committer reloads the HDBs afterwards).
// In-place appends stay legal only for the OWNER onto an existing directory that is not a stub.
//
// What rename(2) does NOT refuse for a stub: a target that is an EMPTY directory (a legacy writer
// between its mkdir and its first column file) is replaced by the stub. The writer then writes
// its columns by path into the stub directory and finishes with its own `.d`; its rows are
// intact (tests/unit/part-race-test.q), but the directory keeps the `.stub` marker. Writers that
// commit through .part.end never open that window.
//
// Ownership (spec v2 section 5). Each partitioned table has one owning writer role
// (.catalog.owner). A process states its role once with .part.setRole. .part.check answers
// `owner or `delegate or signals 'ownership: the batch role may write a table it does not own for
// a CLOSED date only (.part.isOpen), as a delegate; the commit records that in `.owner`, and the
// owner never overwrites a delegate's directory unless forced.
//
//   .part.setRole[role] / .part.role       the writer role of this process (` until set)
//   .part.ensureSym[root]                  -> `created | `exists
//   .part.stub[root;part;table;schema]     -> `created | `exists
//   .part.scan[root]                       -> ([] dir; part; tabs), one row per partition
//   .part.fillFrom[scan;tabs]              -> ([] part; tab) of the stubs created
//   .part.fill[root;tabs]                  -> .part.fillFrom[.part.scan root; tabs]
//   .part.sweep[root;age]                  -> number of abandoned builds removed
//   .part.begin[root;date]                 -> the build directory <root>/stage$/<op>/<date>
//   .part.touch[staged]                    keep a long build from being swept
//   .part.abort[staged]                    remove a build that will not be committed
//   .part.end[root;date;staged;opts]       -> `committed`skipped!(tables;tables)
//   .part.write[root;date;table;data;opts] -> rows committed
//   .part.check[root;date;table]           -> `owner | `delegate, or 'ownership
//   .part.owner[root;date;table]           -> the .owner marker as a dictionary of strings
//   .part.isStub[root;date;table]          -> 1b when the directory carries .stub
//   .part.isOpen[root;date]                -> 1b while the date may still be written by its owner
//   .part.close[root;date;info]            write the closure record
//   .part.closure[root;date]               -> the record as a dictionary of strings
//   .part.closed / .part.complete[root;date], .part.closedDates[root]
//   .part.migrate[root;idbDir;curDate]     close the dates a pre-1.5 stack left on disk, once
//   .part.guard[]                          hook: called before every step that changes a live path
//   .part.lease.read / take / refresh / held / prune   the writer lease ("The writer lease" below)
//
// Paths. `root` is an hsym or a string, absolute or relative to the working directory (the RDB
// passes `:.). Paths holding whitespace or a single quote are refused with an error: `\r` splits
// its arguments on blanks. A segmented root (par.txt) is handled by the stub functions (each
// segment is scanned, and a stub is built inside its own segment so the rename never crosses
// filesystems); .part.begin refuses it ('par.txt).

// @desc Abandoned stub builds (a process killed between build and rename) older than this many
// minutes are removed by .part.fill. A live stub build exists for microseconds.
.part.staleMin:60;

// @desc Age (hours) at which an abandoned .part.begin build is removed (PART_STAGE_MAX_AGE_HOURS,
// default 24). A long build keeps itself young with .part.touch.
.part.maxAgeHours:{[] v:"J"$getenv`PART_STAGE_MAX_AGE_HOURS; $[null v; 24; 0|v]};

// @desc Name of the build directory under the root (or under each par.txt segment), and of the
// directory holding the closure records. The trailing "$" is what makes q's loaders skip them;
// see the header.
.part.wip:`$"stage$";
.part.closedDir:`$"closed$";

// @desc The writer role of this process (` until .part.setRole): `rdb, `wdb, `ingest, `batch.
.part.role:`;
.part.setRole:{[role] .part.role::role; role};

.part.i.seq:0;

// @desc Log through core/utils/logging.q when it is loaded (or stubbed by a test); otherwise
// warnings and errors go to stderr and the rest is dropped. Messages are plain strings.
.part.i.log:{[lvl;m]
    f:@[value; `$".log.",string lvl; {(::)}];
    if[(type f) within 100 112h; :f m];
    if[lvl in `warn`error; -2 "part: ",m];
 };

// ── Signals ─────────────────────────────────────────────────────────────
// q cuts a signal at about 250 characters, and a root can be deep: a signal that puts a full
// path before its reason loses the reason. So a signal names what failed by its last two path
// components (<date>/<table>, closed$/<date>, <root dir>/sym) and then gives the reason; the
// full paths go to the error log (.part.i.fail), which is not cut.
// @desc The last two components of a path, for a signal.
.part.i.short:{[p] "/" sv -2#"/" vs .part.i.str p};
// @desc The reason in what a failed `\r` signals ("<full source path>. OS reports: <reason>"),
// without the path; anything else as it is.
.part.i.osWhy:{[e]
    if[not 10h=type e; :"rename failed"];
    $[count i:e ss "OS reports: "; (12+last i)_e; e]
 };
// @desc Log `msg` with the full paths in `detail` as an error, then signal `msg`.
.part.i.fail:{[msg;detail] .part.i.log[`error; msg," [",detail,"]"]; 'msg};

.part.i.hsym:{[p] $[-11h=type p; $[":"=first string p; p; hsym p]; hsym `$p]};
.part.i.str:{[p] 1_string p};
.part.i.noSpace:{[p] if[any (.part.i.str p) in " \t'"; '"part: path holds whitespace or a quote, not supported: ",.part.i.str p]; p};
// A partition name as a symbol (a date, a number or the directory name), and as a date (0Nd
// when it is not one).
.part.i.pname:{[d] $[-11h=type d; d; `$string d]};
.part.i.pdate:{[d] $[-14h=type d; d; "D"$$[10h=abs type d; d; string d]]};
.part.i.procName:{[] (),@[value; `.ra.procName; "q"]};

// @desc The digits of the target of the symbolic link `path` ("pid:[4026531836]" gives
// "4026531836"); "" when it cannot be read (no such path: macOS has no /proc).
// ONE command, and its failure trapped: `system` returns the output of the LAST command of a
// shell list only, so "readlink <path> 2>/dev/null || true" returned () on every host and
// printed the link to the process's stdout (system "echo one || true" is () too).
.part.i.nsRead:{[path]
    r:@[system; "readlink '",path,"' 2>/dev/null"; {()}];
    $[count r; (first r) inter .Q.n; ""]
 };
// @desc Where the pid namespace of this process is read from.
.part.i.nsPath:"/proc/self/ns/pid";
// @desc The pid namespace of this process (the digits of /proc/self/ns/pid), "" where there
// is none to read (macOS). Read once, on first use.
.part.i.nsid:{[]
    if[10h=type .part.i.ns; :.part.i.ns];
    .part.i.ns:.part.i.nsRead .part.i.nsPath;
    .part.i.ns                                   / explicitly: an assignment to a dotted name returns nothing
 };
.part.i.ns:(::);

// @desc The <host> part of a build name: the host name, and on Linux the pid namespace
// ("<host>+ns<id>"). A pid means something only inside its pid namespace, and containers that
// share the host's network (network_mode: host, as in components/deploy/docker) share the host
// NAME without sharing pids: with the name alone, one container's sweep would probe another
// container's live build with a pid that is not in its own namespace, find it "dead" and delete
// it. "+" cannot occur in a host name.
.part.hostTag:{[] string[.z.h],$[count n:.part.i.nsid[]; "+ns",n; ""]};

// @desc The name of one build (<op>): process name, host tag, pid, a per-process counter, the
// clock. Unique within a host and across restarts; the sweep reads the host tag and pid back.
.part.i.uniq:{[] .part.i.seq+:1; `$"-" sv (.part.i.procName[]; .part.hostTag[]; string .z.i; string .part.i.seq; string "j"$.z.p)};

// @desc Remove a flat build directory (column files, .d, a marker). Best effort, never signals.
.part.i.rm:{[d]
    @[{[d] {[d;f] @[hdel; ` sv d,f; {}]}[d] each (),key d; hdel d}; d; {}];
 };
// @desc Remove a build tree. Only ever called on a path under a build directory (stage$). A
// kept build (.part.i.kept: it holds the only copy of a table) is never removed.
.part.i.rmrf:{[d]
    s:.part.i.str d;
    if[(0=count s) or (any s in " \t'") or not s like "*$/*"; :()];
    if[.part.i.kept d; :()];
    @[system; "rm -rf '",s,"'"; {}];
 };
// @desc rename(2). 1b, or the reason as a string WITHOUT the paths (.part.i.osWhy): the caller
// knows them, and its signal has no room for them.
.part.i.rename:{[a;b] @[{system x; 1b}; "r ",.part.i.str[a]," ",.part.i.str b; .part.i.osWhy]};
.part.i.mkdir:{[d] system "mkdir -p '",.part.i.str[d],"'";};
// @desc Is `p` a directory? (`key` of a file is the file's own name, of a missing path ().)
.part.i.isDir:{[p] 11h=type @[key; p; {()}]};

// ── Kept builds ─────────────────────────────────────────────────────────
// A commit that replaces a table moves the live directory into its build (old.<table>.<n>) and
// renames the new one in. When that second rename fails for good, the directory moved aside is
// the only copy of the table: .part.i.commit puts it back, and when even that fails the build is
// KEPT: marked with a `.keep` file (key=value text: table, date, live, old, reason, at) and
// remembered in this process, and from then on nothing removes it: not .part.end's clean-up, not
// .part.abort, not the sweep of any process, at any age. The operator moves <old> back to <live>
// by hand and then deletes the build.
.part.i.keptOps:`symbol$();
.part.i.kept:{[opd] (opd in .part.i.keptOps) or not ()~@[key; ` sv opd,`.keep; {()}]};
.part.i.keep:{[opd;info]
    .part.i.keptOps:distinct .part.i.keptOps,opd;       / first: the marker itself may fail to write (a full disk)
    @[{[f;l] f 0: l}[` sv opd,`.keep]; .part.i.lines info; {}];
 };

// ── key=value text files: markers and closure records ───────────────────
.part.i.val:{[v]
    $[10h=type v; v; -10h=type v; enlist v; -1h=type v; string `long$v;
      99h=type v; "," sv {string[x],":",string y}'[key v; value v];
      0>type v; string v; 0=count v; ""; 11h=type v; "," sv string v; "," sv string v]
 };
.part.i.lines:{[d] {string[x],"=",.part.i.val y}'[key d; value d]};
// @desc Read a key=value file as symbol!string; ()!() when it is absent or unreadable.
.part.i.readKv:{[f]
    if[()~@[key; f; {()}]; :()!()];
    ls:@[read0; f; {()}];
    ls:ls where ls like "*=*";
    if[0=count ls; :()!()];
    i:ls?\:"=";
    (`$i#'ls)!(i+1)_'ls
 };
.part.i.is1:{[m;k] $[k in key m; (enlist "1")~m k; 0b]};
// @desc Write `lines` to `f` through a private temp name in the same directory, then rename.
.part.i.put:{[f;lines]
    tmp:`$string[f],".tmp.",string .part.i.uniq[];
    tmp 0: lines;
    r:.part.i.rename[tmp; f];
    if[not r~1b; @[hdel; tmp; {}]; .part.i.fail["part: cannot write ",.part.i.short[f],": ",r; .part.i.str f]];
 };

// ── The catalog, when it is loaded ──────────────────────────────────────
// @desc The owning role of table `t` (` when it has none). .catalog.owner is the authority; a
// process that loaded the catalog without it (a core older than 1.5's catalog.q) falls back to
// the two built-in rules: rdb owns the persisted tables, batch the other partitioned ones.
.part.i.owner:{[t]
    if[`owner in key `.catalog; :.catalog.owner t];
    if[not `partitioned in key `.catalog; :`];
    $[not t in .catalog.partitioned; `; t in .catalog.persisted[]; `rdb; `batch]
 };
// @desc The tables `role` owns (the same fallback).
.part.i.owned:{[role]
    if[`owned in key `.catalog; :.catalog.owned role];
    if[not `partitioned in key `.catalog; :`symbol$()];
    $[role=`rdb; .catalog.persisted[]; role=`batch; .catalog.partitioned except .catalog.persisted[]; `symbol$()]
 };
// @desc The tables a fill may create: the catalog's partitioned tables, (::) (every table any
// partition holds) when no catalog is loaded.
.part.i.partitioned:{[] $[`partitioned in key `.catalog; .catalog.partitioned; (::)]};

// ── The sym file ────────────────────────────────────────────────────────
// @desc Make sure <root>/sym exists as a valid q symbol file, for a start that bypasses the
// launcher (ra_ensure_sym does the same on every launch path). q creates a missing sym file
// through a temp name every process shares (`sym$`, then rename), so two first writers of a
// fresh HDB can wipe each other's symbols. The recipe (proven by tests/unit/sym-init-test.q and
// tests/test_sym_init.py): write the 8-byte empty symbol list to a private
// temp file, hard-link it into place with ln (link(2) fails when sym exists, so exactly one
// caller creates it and nobody replaces it), remove the temp. Never `set`, never `mv -n`, never
// a zero-byte file. An existing non-empty sym is never opened or touched; a zero-byte one is a
// signal (every .Q.en and every `\l` of the root would fail on it).
//
// @param root    {symbol|string}  HDB root
// @return        {symbol}         `created | `exists
.part.ensureSym:{[root]
    root:.part.i.noSpace .part.i.hsym root;
    s:` sv root,`sym;
    / the reason first, the path last (a deep root: see "Signals")
    zero:{[s] .part.i.fail["part.ensureSym: the sym file exists with zero bytes: every .Q.en and every load of the root fails on it; restore it, or remove it if the root holds no data (",.part.i.short[s],")"; .part.i.str s]};
    if[not ()~key s; if[0=hcount s; zero s]; :`exists];
    tmp:` sv root,`$"sym.init.",string[.part.i.uniq[]],"$";
    tmp 1: 0xff010b0000000000;
    r:@[{system x; 1b}; "ln '",.part.i.str[tmp],"' '",.part.i.str[s],"' 2>/dev/null"; {0b}];
    @[hdel; tmp; {}];
    if[()~key s; '"part.ensureSym: cannot create ",.part.i.str s];
    if[0=hcount s; zero s];
    $[r; `created; `exists]
 };

// ── Scanning ────────────────────────────────────────────────────────────
// @desc The directories that hold partitions: the root, or every par.txt segment (a relative
// segment is taken from the root).
.part.i.segs:{[root]
    ents:(),@[key; root; {`symbol$()}];
    if[not `par.txt in ents; :enlist root];
    ls:read0 ` sv root,`par.txt;
    ls:ls where 0<count each ls:trim each ls;
    {[root;l] $["/"=first l; hsym `$l; ` sv root,`$l]}[root] each ls
 };

.part.i.scanDir:{[dir]
    ents:(),@[key; dir; {`symbol$()}];
    if[-11h=type ents; :()];                                    / a file, not a directory
    parts:ents where (string ents) like "[0-9]*";
    tabs:{[dir;p] @[key; ` sv dir,p; {()}]}[dir] each parts;
    keep:where 11h=type each tabs;                              / directories only
    tabs:{x where not (string x) like ".*"} each tabs keep;     / hidden entries are not tables
    flip `dir`part`tabs!(count[keep]#dir; parts keep; tabs)
 };

// @desc Every partition under `root` with the table directories it holds: one `key` per
// partition. Partitions are the entries named like "[0-9]*" that are directories (dates,
// months, years, ints: `.Q.chk`'s rule). Hidden entries are ignored at both levels.
//
// @param root    {symbol|string}  HDB root
// @return        {table}          ([] dir; part; tabs): the directory holding the partition,
//                                 the partition's name, its table names
.part.scan:{[root]
    none:([] dir:`symbol$(); part:`symbol$(); tabs:());
    r:.part.i.scanDir each .part.i.segs .part.i.hsym root;
    r:r where 0<count each r;
    $[count r; raze r; none]
 };

// @desc Row order of partition names, latest first: by value when every name parses as a
// date, a long (int and year partitions) or a month, else by name.
.part.i.latest:{[parts]
    s:string parts;
    if[not any null v:"D"$s; :idesc v];
    if[not any null v:"J"$s; :idesc v];
    if[not any null v:"M"$s; :idesc v];
    idesc parts
 };

// @desc The empty schema of table `t`: the copy in the latest partition that reads. A copy
// another writer is half-way through writing (no `.d` yet, a column missing) does not read;
// the next partition is tried. (::) when no copy reads.
.part.i.schema:{[sc;t]
    c:select from sc where t in/: tabs;
    i:0; r:(::);
    while[(i<count c) and r~(::);
        r:@[{[p] s:0!select from 0#get p; $[98h=type s; s; (::)]}; ` sv c[i;`dir],c[i;`part],t,`; {(::)}];
        i+:1];
    r
 };

// ── Stubs ───────────────────────────────────────────────────────────────
// @desc The `.stub` marker of an empty table made by .part.stub or by a commit's fill.
.part.i.stubMark:{[dir] (` sv dir,`.stub) 0: ("by=",.part.i.procName[]; "at=",string .z.p);};

// @desc Create the empty table <root>/<part>/<table> if nothing is there: build it aside (with
// its `.stub` marker) and rename it into place. An existing target is never modified, whatever
// it holds.
//
// @param root    {symbol|string}  directory holding the partition (the HDB root, or a segment)
// @param part    {symbol|date|*}  partition name (a date, or the directory name as a symbol)
// @param table   {symbol}         table name
// @param schema  {table}          unkeyed table carrying the columns; rows are dropped. Symbol
//                                 columns must already be enumerated (as read from a splay, or
//                                 through .Q.en)
// @return        {symbol}         `created, or `exists when the target was already there or
//                                 another writer got there first
.part.stub:{[root;part;table;schema]
    root:.part.i.hsym root;
    part:.part.i.pname part;
    if[not 98h=type schema; '"part.stub: schema must be an unkeyed table"];
    tgt:.part.i.noSpace ` sv root,part,table;
    if[not ()~key tgt; :`exists];
    wip:` sv root,.part.wip,.part.i.uniq[];
    r:.[{[w;s] (` sv w,`) set 0#s; .part.i.stubMark w; 1b}; (wip;schema); {x}];
    if[not r~1b; .part.i.rm wip; '"part.stub: cannot build ",string[table],": ",r];
    pd:` sv root,part;
    if[()~key pd; r:@[{system x; 1b}; "mkdir -p '",.part.i.str[pd],"'"; {x}]];
    if[r~1b; r:.part.i.rename[wip; tgt]];
    if[r~1b; :`created];
    .part.i.rm wip;
    // rename(2) refused: ENOTEMPTY / EEXIST when a writer's directory holds files by now
    if[0<count @[key; tgt; {()}];
        .part.i.log[`debug; "part.stub: ",.part.i.str[tgt]," was written by another writer first, left alone"];
        :`exists];
    .part.i.fail["part.stub: cannot place ",.part.i.short[tgt],": ",r; .part.i.str tgt]
 };

// @desc Is process `pid` of this host alive? Unknown counts as alive (nothing is swept on a
// guess). /proc where there is one, else kill -0 with ps as the answer for a process of another
// user (kill -0 fails with EPERM on a live one).
.part.i.alive:{[pid]
    if[pid=.z.i; :1b];
    c:"if [ -d /proc/1 ]; then [ -d /proc/",string[pid]," ]; else kill -0 ",string[pid]," 2>/dev/null || ps -p ",string[pid]," >/dev/null 2>&1; fi; echo $?";
    r:@[system; c; {enlist enlist "0"}];
    not (enlist "1")~first r
 };
// @desc Does the build name `e` (<procName>-<host tag>-<pid>-<seq>-<nanos>) belong to a process
// of THIS host and THIS pid namespace that is no longer alive? A name of any other shape,
// another host's, or one from another pid namespace (another container on the same host name,
// or a name written without the namespace) is never "dead": its pid cannot be probed from
// here, so only its age can remove it.
.part.i.dead:{[e]
    f:"-" vs string e; n:count f;
    if[n<5; :0b];
    pid:"J"$f n-3;
    if[any null pid,"J"$f n-2 1; :0b];
    pre:"-" sv (n-3)#f; h:"-",.part.hostTag[];
    if[not h~(neg count[h]&count pre)#pre; :0b];
    not .part.i.alive pid
 };
// @desc The entries of build directory `d` whose mtime is more than `age` minutes old.
.part.i.older:{[d;age]
    r:@[system; "find '",.part.i.str[d],"' -mindepth 1 -maxdepth 1 -type d -mmin +",string[age]," 2>/dev/null"; {()}];
    `${last "/" vs x} each r
 };

// @desc Remove abandoned builds under <root>/stage$ (every segment of a segmented root). A
// build is abandoned when its process ran on this host in this pid namespace and is no longer
// alive (a build of another container is never judged by its pid), or when its
// mtime is older than `age` minutes for a stub build (a flat splay: it carries `.d`), or older
// than PART_STAGE_MAX_AGE_HOURS for a .part.begin build. Nothing is removed by name pattern
// alone, and a kept build (`.keep`: the only copy of a table whose replacement failed) is never
// removed. Best effort. Every writer calls it at start and through .part.fill; the saver at each
// end of day.
//
// @param root    {symbol|string}  HDB root
// @param age     {long}           minutes, for stub builds
// @return        {long}           directories removed
.part.sweep:{[root;age]
    sum {[age;seg]
        d:` sv seg,.part.wip;
        ents:@[key; d; {()}];
        if[(0=count ents) or not 11h=type ents; :0];
        if[any (.part.i.str d) in " \t'"; :0];
        oldS:.part.i.older[d; age]; oldB:.part.i.older[d; 60*.part.maxAgeHours[]];
        gone:ents where {[d;oldS;oldB;e]
            p:` sv d,e;
            if[not .part.i.isDir p; :0b];
            if[.part.i.kept p; :0b];                    / holds the only copy of a table: never swept
            $[.part.i.dead e; 1b; `.d in key p; e in oldS; e in oldB]}[d;oldS;oldB] each ents;
        {[d;e] .part.i.rmrf ` sv d,e}[d] each gone;
        count gone
    }[age] each .part.i.segs .part.i.hsym root
 };

// @desc Give every partition in `sc` every table of `tabs` that some partition holds, as an
// empty stub where the table is missing. The schema is the latest partition's copy. A stub that
// loses a race, or a table with no readable copy right now, is skipped (the next fill covers
// it); nothing here signals for one table and stops the rest.
//
// @param sc      {table}          .part.scan result
// @param tabs    {symbol[]|::}    tables to fill, in the order to report them; (::) for every
//                                 table any partition holds (what .Q.chk did)
// @return        {table}          ([] part; tab) of the stubs created, partitions in scan
//                                 order, tables in `tabs` order
.part.fillFrom:{[sc;tabs]
    none:([] part:`symbol$(); tab:`symbol$());
    if[0=count sc; :none];
    seen:distinct raze sc`tabs;
    want:$[tabs~(::); seen; ((),tabs) inter seen];
    miss:{[want;have] want except have}[want] each sc`tabs;
    if[0=count need:distinct raze miss; :none];
    src:need!.part.i.schema[sc .part.i.latest sc`part] each need;
    if[count bad:need where (::)~/:src need;
        .part.i.log[`warn; "part.fill: no readable copy of table(s) ",("," sv string bad)," (being written?), not filled this time"]];
    todo:raze {[d;p;m] flip `dir`part`tab!(count[m]#d; count[m]#p; m)}'[sc`dir; sc`part; miss except\: bad];
    if[0=count todo; :none];
    res:{[src;r] .[.part.stub; (r`dir; r`part; r`tab; src r`tab);
        {[r;e] .part.i.log[`error; "part.fill: ",string[r`part],"/",string[r`tab]," not filled: ",e]; `failed}[r]]}[src] each todo;
    select part, tab from todo where res=`created
 };

// @desc .part.fillFrom over a fresh scan of `root`, after removing abandoned builds.
//
// @param root    {symbol|string}  HDB root
// @param tabs    {symbol[]|::}    see .part.fillFrom
.part.fill:{[root;tabs]
    @[.part.sweep[;.part.staleMin]; root; {}];
    .part.fillFrom[.part.scan root; tabs]
 };

// ── Markers ─────────────────────────────────────────────────────────────
// @desc The `.owner` marker of <root>/<date>/<table> as a dictionary of strings (role, writer,
// proc, delegate, complete, at); ()!() when the directory has none (a stub, or legacy data,
// which belongs to the table's catalog owner).
.part.owner:{[root;date;table] .part.i.readKv ` sv (.part.i.hsym root),(.part.i.pname date),table,`.owner};

// @desc 1b when <root>/<date>/<table> carries a `.stub` marker.
.part.isStub:{[root;date;table] not ()~@[key; ` sv (.part.i.hsym root),(.part.i.pname date),table,`.stub; {()}]};

// ── Closure records ─────────────────────────────────────────────────────
.part.i.closureFile:{[root;date] ` sv (.part.i.hsym root),.part.closedDir,.part.i.pname date};

// @desc The closure record of `date` as a dictionary of strings (date, complete, reason, by,
// proc, epoch, msgs, rows, skipped, at); ()!() when the date has none.
.part.closure:{[root;date] .part.i.readKv .part.i.closureFile[root;date]};

// @desc A date is closed when its record exists, complete when the record says complete=1.
.part.closed:{[root;date] not ()~@[key; .part.i.closureFile[root;date]; {()}]};
.part.complete:{[root;date] .part.i.is1[.part.closure[root;date]; `complete]};

// @desc The dates that have a closure record, ascending.
.part.closedDates:{[root]
    ents:@[key; ` sv (.part.i.hsym root),.part.closedDir; {()}];
    if[not 11h=type ents; :`date$()];
    asc d where not null d:"D"$string ents where (string ents) like "????.??.??"
 };

// @desc Write the closure record of `date`: the commit point of "this day is saved", written
// last, after every table of the date is committed and the stubs are filled. `info` supplies
// any of the record's keys (complete, reason, by, proc, epoch, msgs, rows, skipped, at; `rows`
// may be a table!count dictionary, `skipped` a symbol list); the rest default (complete 1, by
// this process's role, epoch and msgs -1). A complete=0 record may be replaced; a complete=1
// record never is: that is a signal.
//
// @param root    {symbol|string}  HDB root
// @param date    {date}
// @param info    {dict}           record keys to set
// @return        {dict}           the record written, as strings
.part.close:{[root;date;info]
    root:.part.i.noSpace .part.i.hsym root;
    if[.part.complete[root;date];
        '"part.close: ",string[.part.i.pname date]," already has a complete closure record; it is never replaced"];
    info:$[99h=type info; info; ()!()];
    .part.guard[];
    ks:`date`complete`reason`by`proc`epoch`msgs`rows`skipped`at;
    rec:ks!(string .part.i.pname date; enlist "1"; ""; string .part.role; .part.i.procName[]; "-1"; "-1"; ""; ""; string .z.p);
    rec:rec,(key info)!.part.i.val each value info;
    rec[`date]:string .part.i.pname date;
    .part.i.put[.part.i.closureFile[root;date]; .part.i.lines rec];
    rec
 };

// ── The fence hook and the writer lease ─────────────────────────────────
// @desc Called with no argument before every step of this file that changes a LIVE path: each
// placement of a table by .part.end (before the rename pair of a replacement, and before the
// rename that exposes a whole date) and the closure record (.part.close). A no-op unless a
// writer sets it. A writer that can lose its right to write while it is busy (the WDB: another
// saver may have taken over a root on shared storage) sets it to a check that does NOT return
// when the right is gone — it exits the process, which leaves the root as a crash at that point
// would, and every such point is one the recovery handles. A guard that signals instead is
// honoured too: the step is not taken and .part.end fails as for any refused placement.
if[not `guard in key `.part; .part.guard:{[]}];

// The writer lease: a durable "one writer of this kind on this root", for writers on different
// hosts that share the root's filesystem. A lease is a FILE PER GENERATION,
// <root>/lease$/<name>.<gen> (gen zero padded to ten digits), holding key=value text; the
// current lease of <name> is the file with the highest generation.
//   take      a new generation is created with link(2) from a private temp file, as the sym file
//             is: link fails when the name exists, so of all writers that try generation g
//             exactly one succeeds, on local disks and on NFS alike. Nothing is ever replaced.
//             "The name exists" is the ONLY failure that means another writer has it. A link
//             that fails for any other reason — a filesystem without hard links (SMB / Azure
//             Files, some FUSE mounts), a read-only mount, no permission — is answered with
//             the reason, as a text: such a root cannot carry a lease at all, and a caller must
//             not read that as "a rival holds it" (.part.lease.probe tells before anything is claimed).
//   refresh   only the holder rewrites its own generation (temp file, then rename over it): a
//             reader sees the old text or the new, never a partial file. The text carries a
//             `seq` the holder increments, so an observer can tell a live holder (the text
//             changes) from a dead or hung one without comparing clocks across hosts.
//   held      "the highest generation is mine": one directory listing. A holder checks it
//             before every step that changes a live path (.part.guard).
// Clocks are never compared between hosts and no pid is probed here. How long an unchanged
// lease must be watched before it may be taken over, and whether its holder is known to be
// dead, is the caller's policy (wdb.q). What the lease cannot close: the instant between a
// holder's check and its rename. A new holder therefore waits a settle time after it takes a
// lease from a holder that may be alive, before it touches anything (wdb.q, .wdb.leaseSettleMs).
.part.leaseDir:`$"lease$";
.part.lease.i.dir:{[root] ` sv (.part.i.noSpace .part.i.hsym root),.part.leaseDir};
.part.lease.i.file:{[root;name;gen] ` sv .part.lease.i.dir[root],`$string[name],".",-10#"0000000000",string gen};
// @desc The generations of lease `name` on disk, ascending (names <name>.<digits> only: a temp
// file of a refresh or a take is never one).
.part.lease.gens:{[root;name]
    e:@[key; .part.lease.i.dir root; {()}];
    if[(0=count e) or not 11h=type e; :`long$()];
    s:string e; pre:string[name],".";
    s:s where (s like pre,"*") and count[pre]<count each s;
    if[0=count s; :`long$()];
    d:count[pre]_'s;
    d:d where {(0<count x) and all x in .Q.n} each d;
    asc `long$(),"J"$d
 };
// @desc The current lease of `name`: its text as symbol!string plus `gen (a long); ()!() when
// there is none. A generation that vanishes between the listing and the read (pruned by a newer
// holder) reads as the next lower one that is there.
.part.lease.read:{[root;name]
    g:reverse .part.lease.gens[root;name];
    i:0;
    while[i<count g;
        m:.part.i.readKv .part.lease.i.file[root;name;g i];
        if[count m; :m,enlist[`gen]!enlist g i];
        i+:1];
    ()!()
 };
// @desc Hard-link `src` to `dst` (strings). "" when the link was made, otherwise what the OS
// said (never empty). A seam for the unit suite: a filesystem without hard links cannot be made
// on demand. (The command list is grouped: q captures the output of the last command of a list.)
.part.lease.i.link:{[src;dst]
    r:@[system; "(ln '",src,"' '",dst,"' 2>&1; echo \"rc=$?\")"; {[e] ("the ln command could not be run: ",e; "rc=1")}];
    if[(last r)~"rc=0"; :""];
    m:" " sv -1_r;
    $[count m; m; "ln failed (",last[r],")"]
 };
// @desc Why the lease directory `d` cannot carry a lease, as one text for a log. A returned
// text, not a signal: q cuts a signal at about 250 characters ("Signals") and this one carries
// a path and the OS's words.
.part.lease.i.why:{[d;what;e]
    what," in ",.part.i.str[d]," (",e,"): a lease needs a writable directory on a filesystem with hard links (link(2)), which SMB / Azure Files and some FUSE mounts do not have"
 };
// @desc Create the lease directory and a private temp file holding `lines` in it. Returns the
// temp file (a symbol), or why it could not be written (a string, .part.lease.i.why).
.part.lease.i.temp:{[d;stem;lines]
    if[not 1b~@[{.part.i.mkdir x; 1b}; d; 0b]; :.part.lease.i.why[d; "the lease directory cannot be created"; "mkdir failed"]];
    tmp:`$string[stem],".tmp.",string .part.i.uniq[];
    r:.[{[t;l] t 0: l; 1b}; (tmp; lines); .part.i.osWhy];
    if[not r~1b; @[hdel; tmp; {}]; :.part.lease.i.why[d; "no file can be written"; r]];
    tmp
 };
// @desc Can a lease be taken under `root` at all? Writes a temp file in the lease directory,
// hard-links it to a second private name and removes both: what a take does, on names no lease
// uses (<name>.probe.tmp.* is never a generation). Returns "" when it can, otherwise why not (a
// text for the log: the directory cannot be written, or no hard link can be made there, with
// the OS's words). A writer asks before it claims anything the lease is meant to protect.
.part.lease.probe:{[root;name]
    d:.part.lease.i.dir root;
    tmp:.part.lease.i.temp[d; ` sv d,`$string[name],".probe"; enlist "probe=1"];
    if[10h=type tmp; :tmp];
    dst:`$string[tmp],".ln";
    e:.part.lease.i.link[.part.i.str tmp; .part.i.str dst];
    @[hdel; dst; {}]; @[hdel; tmp; {}];
    $[count e; .part.lease.i.why[d; "no hard link can be made"; e]; ""]
 };
// @desc Take generation `gen` of lease `name` with `info` (a dictionary; written as key=value
// text). Three answers, and a caller must tell them apart (test `r~1b`, never `if[not r; ...]`):
//   1b        this call created it
//   0b        that generation exists already (another writer has it), or it is not above every
//             generation on disk
//   a string  it could not be created and NO writer has it: the temp file could not be
//             written, or the link failed and that generation is not there (nor a higher one) —
//             no hard links on this filesystem, a read-only mount, no permission. The text says
//             why (.part.lease.i.why). Never to be read as "another writer has it".
.part.lease.take:{[root;name;gen;info]
    d:.part.lease.i.dir root;
    f:.part.lease.i.file[root;name;gen];
    if[count g:.part.lease.gens[root;name]; if[gen<=max g; :0b]];
    tmp:.part.lease.i.temp[d; f; .part.i.lines info];
    if[10h=type tmp; :tmp];
    e:.part.lease.i.link[.part.i.str tmp; .part.i.str f];
    @[hdel; tmp; {}];
    if[0=count e; :1b];
    // the link failed. EEXIST — the one failure that names a rival — leaves that generation (or,
    // pruned since by its holder's successor, a higher one) on disk; the wording of the error is
    // the platform's and the locale's, the directory is not.
    if[count g:.part.lease.gens[root;name]; if[gen<=max g; :0b]];
    .part.lease.i.why[d; "generation ",string[gen]," of lease ",string[name]," cannot be hard-linked"; e]
 };
// @desc Rewrite generation `gen` of lease `name` (the holder's own) with `info`. Signals when
// the file cannot be written.
.part.lease.refresh:{[root;name;gen;info] .part.i.put[.part.lease.i.file[root;name;gen]; .part.i.lines info];};
// @desc `held when `gen is the highest generation of `name` on disk, `lost when a higher one
// exists, `gone when `gen is not there and nothing higher is (the file or the directory was
// removed by hand).
.part.lease.held:{[root;name;gen]
    g:.part.lease.gens[root;name];
    $[0=count g; `gone; gen<max g; `lost; gen in g; `held; `gone]
 };
// @desc Remove the generations of `name` below `gen` (the holder of `gen`, once it has it).
.part.lease.prune:{[root;name;gen]
    {[root;name;g] @[hdel; .part.lease.i.file[root;name;g]; {}]}[root;name] each g where gen>g:.part.lease.gens[root;name];
 };

// ── Ownership ───────────────────────────────────────────────────────────
// @desc The local calendar date (the TP's clock is local); a seam for the unit suite.
.part.i.today:{[] .z.D};

// @desc May `date` still be written by its owner (so a delegate must keep out)? 1b when any of:
//   1. the date is today or later;
//   2. TPLOG_DIR is set, the date's TP log exists there and the date has no closure record
//      (the closing day, until the saver has written its record, however long that takes; and a
//      TP that is a day ahead of the calendar after a forced end of day);
//   3. IDB_DIR is set, the date has intraday staging there and no closure record.
// A historical date the stack never saw has no log and no staging and is not open; a date
// closed complete=0 is closed (a delegate may repair it). A partition that is not a date is
// never open.
.part.isOpen:{[root;date]
    d:.part.i.pdate date;
    if[null d; :0b];
    if[d>=.part.i.today[]; :1b];
    if[.part.closed[root;d]; :0b];
    ex:{[p] not ()~@[key; hsym `$p; {()}]};
    if[count t:getenv`TPLOG_DIR; if[ex t,"/",getenv[`TPLOG_NAME],string d; :1b]];
    if[count i:getenv`IDB_DIR; if[ex i,"/stage/",string d; :1b]];
    0b
 };

// @desc May this process write `table` for `date`? `owner when its role (.part.role) owns the
// table; `delegate when it is the batch role, the table has another owner and the date is not
// open (.part.isOpen); otherwise a signal starting "ownership:". Checked before a writer reads
// its input and again by .part.end before anything is renamed.
.part.check:{[root;date;table]
    role:.part.role; owner:.part.i.owner table;
    who:$[null role; "a process with no writer role (.part.setRole)"; string role];
    msg:"ownership: ",who," may not write ",string[table]," for ",string[.part.i.pname date],": ",
        $[null owner; "the table has no owner in the catalog"; "owned by ",string owner];
    if[(null role) or null owner; 'msg];
    if[role=owner; :`owner];
    if[role=`batch; if[not .part.isOpen[root;date]; :`delegate]; 'msg," (the date is open)"];
    'msg
 };

// ── Owner builds: begin, touch, end, write ──────────────────────────────
// @desc Start a build of `date`: makes and returns <root>/stage$/<op>/<date>. The caller writes
// complete splayed tables under it (` sv staged,table,`) and commits with .part.end. Signals
// 'par.txt on a segmented root (a build must sit on the partition's filesystem).
.part.begin:{[root;date]
    root:.part.i.noSpace .part.i.hsym root;
    if[`par.txt in (),@[key; root; {`symbol$()}]; '"par.txt: a segmented root is not supported by .part.begin: ",.part.i.str root];
    staged:` sv root,.part.wip,.part.i.uniq[],.part.i.pname date;
    .part.i.mkdir staged;
    staged
 };

.part.i.opDir:{[staged] hsym `$"/" sv -1_"/" vs string staged};

// @desc Refresh the mtime of the build that `staged` belongs to, so the sweep keeps it. A long
// build calls it between tables or chunks.
.part.touch:{[staged] @[system; "touch '",.part.i.str[.part.i.opDir staged],"'"; {}];};

// @desc Give up a build made with .part.begin: remove it (unless it is kept: `.keep`). For a
// writer whose own write into the build failed (.part.end removes the build itself, on success
// and on failure).
.part.abort:{[staged] .part.i.rmrf .part.i.opDir staged;};

// @desc Table directories under a build: directories, hidden entries excluded.
.part.i.tabs:{[staged]
    e:@[key; staged; {()}];
    if[not 11h=type e; :`symbol$()];
    e:e where not (string e) like ".*";
    e where {[s;t] .part.i.isDir ` sv s,t}[staged] each e
 };

// @desc Add to the build an empty stub (with `.stub`) of every table some partition of the root
// holds, the catalog lists and the build lacks, so one rename exposes a whole date. Returns
// the stubs made; a table with no readable copy is left to the fill.
.part.i.stageStubs:{[root;staged;have]
    sc:.part.scan root;
    if[0=count sc; :`symbol$()];
    seen:distinct raze sc`tabs;
    want:$[(::)~p:.part.i.partitioned[]; seen; seen inter p];
    need:want except have;
    ord:sc .part.i.latest sc`part;
    need where {[staged;ord;t]
        s:.part.i.schema[ord;t];
        if[s~(::); :0b];
        .[{[p;s] (` sv p,`) set 0#s; .part.i.stubMark p; 1b}; (` sv staged,t; s); {0b}]}[staged;ord] each need
 };

// @desc Is `p` an empty table made by a stub (it carries `.stub`)?
.part.i.stubDir:{[p] not ()~@[key; ` sv p,`.stub; {()}]};

// @desc Replace or place one table: (`committed | `skipped | `failed; the directories this call
// moved out of the live path into the build, in order; the reason of a failure). It never
// signals: the caller needs the list of what was moved aside even when the placement fails. A
// stub that another process's fill lands between the two renames of a replacement is moved
// aside in turn (a few attempts): losing that race to an empty table must not fail the owner's
// commit.
.part.i.place:{[src;tgt;opd;dn;force;how;t]
    i:0; r:""; aside:`symbol$();
    while[i<5;
        / the fence, before anything moves in this attempt (never between the two renames of a replacement)
        g:@[{.part.guard[]; 1b}; (::); {[e] e}];
        if[not g~1b; :(`failed; aside; "part.end: ",string[dn],"/",string[t]," not placed, the writer's guard refused: ",g)];
        if[()~key tgt; if[1b~r:.part.i.rename[src; tgt]; :(`committed; aside; "")]];
        if[not ()~key tgt;
            m:.part.i.readKv ` sv tgt,`.owner;
            if[`role in key m; if[not (`$m`role)=.part.i.owner t;
                :(`failed; aside; "ownership: ",string[dn],"/",string[t]," was written for role ",(m`role),", not the table's owner ",string[.part.i.owner t],"; not replaced")]];
            if[.part.i.is1[m;`delegate] and (how=`owner) and not force; :(`skipped; aside; "")];
            a:` sv opd,`$"old.",string[t],".",string i;
            r:.part.i.rename[tgt; a];
            if[r~1b; aside,:a; if[1b~r:.part.i.rename[src; tgt]; :(`committed; aside; "")]]];
        i+:1];
    / the partition and table, not the full path (see "Signals"); the paths are logged here
    why:"part.end: cannot place ",string[dn],"/",string[t],": ",$[10h=type r; r; "rename failed"];
    .part.i.log[`error; why," [from ",.part.i.str[src]," to ",.part.i.str[tgt],"]"];
    (`failed; aside; why)
 };

// @desc Put back what a failed replacement moved out of the live path `tgt`. The copy to
// restore is the latest directory moved aside that is not a stub (an earlier one was already
// replaced by another writer; a stub is an empty table any fill makes again). A stub that a
// fill placed at `tgt` meanwhile is moved into the build first; a real table found there is
// another writer's and is left alone. Returns `restored, `nothing (only stubs were moved: there
// is nothing to lose), or `kept: the copy could not be put back, so the build is marked `.keep`
// and nothing will remove it.
.part.i.restore:{[tgt;opd;dn;t;aside;why]
    real:aside where not .part.i.stubDir each aside;
    old:last $[count real; real; aside];
    i:0;
    while[i<5;
        if[()~key tgt; if[1b~.part.i.rename[old; tgt]; :`restored]];
        if[not ()~key tgt;
            $[.part.i.stubDir tgt; .part.i.rename[tgt; ` sv opd,`$"stub.",string[t],".",string i]; i:4]];
        i+:1];
    if[0=count real; :`nothing];
    .part.i.keep[opd; `table`date`live`old`reason`at!(string t; string dn; .part.i.str tgt; .part.i.str old; why; string .z.p)];
    .part.i.log[`error; "part.end: ",string[dn],"/",string[t]," could not be replaced (",why,") and the table that was there could not be put back. ",
        "It is NOT at its live path ",.part.i.str[tgt],"; the only copy is ",.part.i.str[old],
        ". The build is kept (.keep): move that directory back by hand, reload the HDBs, then remove ",.part.i.str opd];
    `kept
 };

// @desc Replace or place one table. Returns `committed or `skipped; signals when the markers on
// disk refuse it or a rename fails. Before it signals, a table it had already moved out of the
// live path is put back (.part.i.restore); when that fails too, the build is kept, never
// removed, and the signal says so.
.part.i.commit:{[root;dn;staged;opd;force;how;t]
    tgt:` sv root,dn,t;
    p:.part.i.place[` sv staged,t; tgt; opd; dn; force; how; t];
    if[not `failed~p 0; :p 0];
    why:p 2;
    if[0=count p 1; 'why];                              / nothing had moved
    s:.part.i.restore[tgt; opd; dn; t; p 1; why];
    / short on purpose: q cuts a signal at about 250 characters, the full paths are in the log line
    if[s~`kept; '"part.end: ",string[dn],"/",string[t]," NOT replaced and NOT restored: its only copy is kept under ",string[.part.wip],"/",(last "/" vs .part.i.str opd),"/ (see .keep there and the error log)"];
    if[s~`restored; '"part.end: ",string[dn],"/",string[t]," not replaced, the table that was there was put back: ",why];
    'why                                                / only stubs had moved: nothing to put back
 };

.part.i.end:{[root;date;staged;opd;opts]
    dn:.part.i.pname date;
    opts:$[99h=type opts; opts; ()!()];
    complete:$[`complete in key opts; not (opts`complete) in (0b;0;0i;enlist "0";"0"); 1b];
    force:$[`force in key opts; 1b~opts`force; 0b];
    tabs:.part.i.tabs staged;
    // 1. every staged table is a complete splay this process may write; the markers on disk agree
    if[count bad:tabs where not {[s;t] `.d in key ` sv s,t}[staged] each tabs;
        '"part.end: staged table(s) without .d (not a complete splay): ","," sv string bad];
    how:tabs!.part.check[root;date] each tabs;
    {[root;dn;t]
        m:.part.i.readKv ` sv root,dn,t,`.owner;
        if[`role in key m; if[not (`$m`role)=.part.i.owner t;
            / the partition and table, not the full path: q cuts a signal at about 250 characters and a deep root would lose the reason
            '"ownership: ",string[dn],"/",string[t]," was written for role ",(m`role),", not the table's owner ",string[.part.i.owner t],"; not replaced"]];
        }[root;dn] each tabs;
    {[staged;complete;t;h]
        (` sv staged,t,`.owner) 0: .part.i.lines `role`writer`proc`delegate`complete`at!(
            string .part.i.owner t; string .part.role; .part.i.procName[]; string `long$h=`delegate; string `long$complete; string .z.p);
        }[staged;complete]'[tabs; how tabs];
    // 2. a new date: stubs for the tables it lacks, then one rename exposes the whole date
    res:tabs!count[tabs]#`pending;
    stubs:`symbol$();
    dd:` sv root,dn;
    if[()~key dd;
        stubs:.part.i.stageStubs[root; staged; tabs];
        if[0=count tabs,stubs; :`committed`skipped!(`symbol$(); `symbol$())];
        .part.guard[];
        if[1b~.part.i.rename[staged; dd]; res[tabs]:`committed; stubs:`symbol$()]];
    // 3. the date exists (or appeared meanwhile): table by table
    if[count todo:tabs where res[tabs]=`pending;
        res[todo]:.part.i.commit[root;dn;staged;opd;force]'[how todo; todo]];
    {[root;dn;staged;t] if[()~key ` sv root,dn,t; .part.i.rename[` sv staged,t; ` sv root,dn,t]]}[root;dn;staged] each stubs;
    // 4. every partition carries every table
    @[{[root] .part.fill[root; .part.i.partitioned[]]}; root;
        {[e] .part.i.log[`error; "part.end: tables committed, but the partition fill failed (queries on tables missing from a partition may error until the next fill): ",e]}];
    `committed`skipped!(tabs where res[tabs]=`committed; tabs where res[tabs]=`skipped)
 };

// @desc Commit a build made with .part.begin: every table directory under `staged` goes live.
//   1. each must be a complete splay (`.d`) that this process may write (.part.check), and the
//      marker of the directory it would replace must not name another role; then `.owner` is
//      written into each (role, writer, proc, delegate, complete, at). Nothing has moved yet: a
//      refusal here leaves the root untouched.
//   2. when <root>/<date> does not exist, stubs of the catalog's other tables are added to the
//      build and ONE rename exposes the whole date.
//   3. otherwise table by table: a missing target is a rename; an existing one is renamed aside
//      and the new one renamed in, except a delegate's directory when the committer is the owner
//      and opts`force is not set: that table is skipped and reported.
//   4. .part.fill over the catalog's partitioned tables.
//   5. the build is removed, on success and on failure. One exception: a replacement whose
//      second rename failed and whose moved-aside table could not be put back either leaves the
//      build in place, marked `.keep` (it holds the only copy; see "Kept builds").
// The committer reloads the HDBs afterwards.
//
// @param root    {symbol|string}  HDB root (not segmented)
// @param date    {date}
// @param staged  {symbol}         what .part.begin returned
// @param opts    {dict}           `complete (default 1b; 0b marks a partial day), `force (1b: the
//                                 owner replaces a delegate's directory); ()!() for the defaults
// @return        {dict}           `committed`skipped!(tables;tables)
.part.end:{[root;date;staged;opts]
    root:.part.i.noSpace .part.i.hsym root;
    opd:.part.i.opDir staged;
    r:.[.part.i.end; (root;date;staged;opd;opts); {[opd;e] .part.i.rmrf opd; 'e}[opd]];
    .part.i.rmrf opd;
    r
 };

// @desc Write one table of a date through a build: begin, the splay (enumerated against the
// root's sym file, sorted by sym with `p# when the table has a sym column), end. Returns the
// rows committed (0 when the commit skipped a delegate's directory).
//
// @param data    {table}          the rows (keyed or not)
// @param opts    {dict}           as .part.end
.part.write:{[root;date;table;data;opts]
    root:.part.i.noSpace .part.i.hsym root;
    .part.check[root;date;table];
    staged:.part.begin[root;date];
    r:.[{[root;staged;table;data]
            d:.Q.en[root] 0!data;
            if[`sym in cols d; d:@[`sym xasc d; `sym; `p#]];
            (` sv staged,table,`) set d; 1b};
        (root;staged;table;data); {x}];
    if[not r~1b; .part.i.rmrf .part.i.opDir staged; '"part.write: cannot build ",string[table],": ",r];
    res:.part.end[root;date;staged;opts];
    $[table in res`committed; count data; 0]
 };

// ── Migration of a pre-1.5 root ─────────────────────────────────────────
// @desc Close the dates an older stack left on disk, once (marker <root>/closed$/.migrated),
// before any recovery, by the process that owns the persisted tables.
//   1. L, the dates the old code left unsaved: the date in <idbDir>/.today-date when it is
//      before `curDate`, and every <d> with an <idbDir>/stale-<d> directory. Empty without an
//      idbDir.
//   2. every date directory under the root before `curDate` and not in L gets a closure record
//      complete=1 reason=migration epoch=-1 msgs=-1. No row is read.
//   3. the old staging (today/, .watermark, .today-date, .final-flushed, stale-*) is moved into
//      <idbDir>/legacy-<yyyymmddThhmmss>/ with a warning. It is not merged: the day's TP log is
//      the source.
//   4. the marker is written.
// Dates in L, and dates with a retained log and no HDB directory, stay unclosed for the normal
// recovery. `curDate` is the TP's date, never the calendar. Idempotent; concurrent runs write
// identical records.
//
// @param root    {symbol|string}  HDB root
// @param idbDir  {symbol|string}  intraday staging root; ` or "" for none
// @param curDate {date}           the tickerplant's current date
// @return        {symbol|dict}    `done when already migrated, else `closed`left`moved!(dates; dates; names)
.part.migrate:{[root;idbDir;curDate]
    root:.part.i.noSpace .part.i.hsym root;
    mk:` sv root,.part.closedDir,`.migrated;
    if[not ()~key mk; :`done];
    if[(not -14h=type curDate) or null curDate; '"part.migrate: the tickerplant's date is not known"];
    idb:$[10h=abs type idbDir; $[count idbDir; hsym `$idbDir; `]; null idbDir; `; .part.i.hsym idbDir];
    L:`date$(); ents:`symbol$();
    if[not null idb;
        e:@[key; idb; {()}];
        if[11h=type e; ents:e];
        s:@[get; ` sv idb,`$".today-date"; 0Nd];
        if[-14h=type s; if[(not null s) and s<curDate; L,:s]];
        L,:"D"$6_'string ents where (string ents) like "stale-*";
        L:distinct L where not null L];
    ds:"D"$string exec part from .part.scan root;
    ds:asc distinct ds where not null ds;
    todo:ds where (ds<curDate) and (not ds in L) and not .part.closed[root] each ds;
    {[root;d] .part.close[root; d; `reason`epoch`msgs!("migration"; -1; -1)]}[root] each todo;
    old:ents where (ents in `$("today";".watermark";".final-flushed";".today-date")) or (string ents) like "stale-*";
    if[count old;
        .part.i.noSpace idb;
        p:.z.p;
        leg:` sv idb,`$"legacy-",(string[`date$p] except "."),"T",(string `second$p) except ":";
        .part.i.mkdir leg;
        {[idb;leg;e] system "mv '",.part.i.str[` sv idb,e],"' '",.part.i.str[leg],"/'"}[idb;leg] each old;
        .part.i.log[`warn; "part.migrate: pre-1.5 intraday staging (",("," sv string old),") moved to ",.part.i.str[leg],
            "; it is not merged: unclosed days are rebuilt from their tickerplant logs"]];
    .part.i.put[mk; ("at=",string .z.p; "by=",string .part.role; "proc=",.part.i.procName[]; "closed=",string count todo)];
    .part.i.log[`info; "part.migrate: ",string[count todo]," date(s) closed as migrated, ",string[count L]," left for recovery (",("," sv string L),")"];
    `closed`left`moved!(todo; L; old)
 };
