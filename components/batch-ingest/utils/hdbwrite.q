// components/batch-ingest/utils/hdbwrite.q — shared HDB splay-write primitives
//
// The `.Q.en` + upsert + `.d` + `sym xasc` + `p#` sequence that writes a date-partitioned
// splayed table. Used by the bulk loader (batch.q) and by every other component that writes
// partitions directly (the dual-mode embedding loader and the document ingest listener), so
// all writers land byte-identical partitions matching the realtime EOD `.Q.hdpf` layout
// (sym-sorted, `p#` on the sym column).
//
// hdbDir is an hsym (e.g. `:/srv/app/hdb); date is a q date; table is a symbol. Callers pass rows already carrying the target schema columns
// (including the leading time/sym) — kdb aligns on column name at upsert.
//
// Ownership (core/utils/part.q, core/utils/catalog.q). Every partitioned table has one owning
// writer role and every write here is checked against it (.hdbw.check = .part.check): a role
// that does not own the table is refused with 'ownership, except the batch role writing a
// CLOSED date as a delegate. Two ways to write, and nothing else touches a live path:
//   build aside   .hdbw.open / .hdbw.put / .hdbw.commit (or .hdbw.write in one call): the table
//                 is built under <hdbDir>/stage$/<op>/<date>/<table> and renamed into place by
//                 .part.end, which writes the .owner marker, refuses a directory another role
//                 wrote, and fills the stubs. A load that dies part-way leaves the live
//                 partition exactly as it was. `append` mode first copies the existing table
//                 into the build. This is the only path for a first write of a date, for a
//                 write over a stub, for an overwrite, and for a delegate.
//   in place      .hdbw.append / .hdbw.finalise: the owner only, onto a table directory that
//                 exists and is not a stub (the document ingest listener's later appends to
//                 today's partition). .hdbw.savePart picks between the two.
// There is no "remove the live partition" primitive any more (the former .hdbw.clearPartition):
// an overwrite replaces the directory by rename.
//
// "Empty table where missing" (every partition carries every table, which the HDB needs) is
// `.hdbw.fill`, on the core stub primitives in core/utils/part.q: a stub is built aside and
// renamed in only where nothing exists. `.Q.chk` is not used: it wrote stubs in place, which
// lost a concurrent writer's first write of the same date, raised after this writer's rows
// were already on disk, and duplicated rows (reports/2026-11-30-sym-file-locking*.md).

// core/utils/part.q, unless the process already has it (core/src/rdb.q loads it too). Resolved
// through main.q when that is loaded, else like every src file resolves the core before main.q
// (this file is also loaded standalone): RA_CORE, else RA_HOME/core, else ./core.
if[not `stub in key `.part;
    system"l ",$[`corePath in key `.ra; .ra.corePath"utils/part.q";
        $[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"],"/utils/part.q"]];

\d .hdbw

// Partition dir (no trailing `) and its splayed form (trailing ` → one file per
// column rather than a single serialized file).
partDir  :{[hdbDir;date;table] ` sv hdbDir,(`$string date),table};
splayPath:{[hdbDir;date;table] ` sv (.hdbw.partDir[hdbDir;date;table]),`};

// ── Ownership guard ───────────────────────────────────────────────────────
// May this process write <date>/<table>? `owner or `delegate; anything else signals
// 'ownership: ... (.part.check: the role set with .part.setRole against .catalog.owner, and the
// closed-date rule for the batch delegate).
check:{[hdbDir;date;table] .part.check[hdbDir;date;table]};

// Is there a real table directory at the live path (present, and not a stub)?
live:{[hdbDir;date;table]
    $[()~key .hdbw.partDir[hdbDir;date;table]; 0b; not .part.isStub[hdbDir;date;table]]
 };

// ── Directory primitives (no guard: the caller owns the directory) ────────
// Append rows to the splayed table directory `dir`: enumerate sym cols against the HDB sym
// file under hdbDir, upsert. Returns the row count written.
appendDir:{[hdbDir;dir;rows]
    rows:.Q.en[hdbDir; rows];
    (` sv dir,`) upsert rows;
    count rows
 };

// Finalise the table directory `dir` after all appends: write the `.d` column-order file,
// sort on disk by sym (xasc sets s# on sym), then overwrite with `p# — a sorted
// column trivially satisfies the parted invariant and `p# is what HDB lookups
// expect (matches the EOD `.Q.hdpf` path). No-op when the directory is absent.
finaliseDir:{[dir;colOrder]
    if[()~key dir; :()];
    (` sv dir,`.d) set colOrder;
    `sym xasc ` sv dir,`;
    symFile:` sv dir,`sym;
    symFile set `p#get symFile;
 };

// ── In place (the owner, onto an existing table that is not a stub) ───────
// Append rows to the live splay. Refused for a role that does not own the table (a delegate
// builds aside), and when there is nothing real to append to: the first write of a date, and a
// write over a stub, go through .hdbw.savePart / .hdbw.write so that no half-written directory
// ever exists at a live path. Returns the row count. Safe to call repeatedly.
append:{[hdbDir;date;table;rows]
    if[not `owner~k:.hdbw.check[hdbDir;date;table];
        '"ownership: in-place append to ",string[table]," for ",string[date]," is the owner's only (this process is a ",string[k],"); build aside with .hdbw.write"];
    if[not .hdbw.live[hdbDir;date;table];
        / the date and table first, the root last: q cuts a signal at about 250 characters and a deep root would lose the reason
        '"hdbw.append: no table at ",string[date],"/",string[table]," to append to (missing, or a stub): the first write goes through .hdbw.savePart or .hdbw.write (root ",(1_string hdbDir),")"];
    .hdbw.appendDir[hdbDir; .hdbw.partDir[hdbDir;date;table]; rows]
 };

// Finalise the live partition after in-place appends (see finaliseDir).
finalise:{[hdbDir;date;table;colOrder]
    .hdbw.finaliseDir[.hdbw.partDir[hdbDir;date;table]; colOrder]
 };

// Give every partition under hdbDir every table that some partition holds, as an empty stub
// where it is missing (what `.Q.chk` did, without writing under a live path). Existing table
// directories are never modified; a stub that loses a race to a writer is dropped. Returns the
// ([] part; tab) stubs created.
fill:{[hdbDir] .part.fill[hdbDir; ::]};

// ── Build aside ───────────────────────────────────────────────────────────
// Start a build of <date>/<table>. Checks ownership first (signals 'ownership before anything
// is created), then makes the build directory (.part.begin). mode `append copies the existing
// live table (when there is a real one) into the build, so the commit carries its rows plus the
// new ones; `overwrite starts empty.
//
// @return {dict}  the build: `hdbDir`date`table`staged`dir`kind`mode (kind: `owner | `delegate)
open:{[hdbDir;date;table;mode]
    if[not mode in `append`overwrite; '"hdbw.open: mode must be append or overwrite"];
    kind:.hdbw.check[hdbDir;date;table];
    staged:.part.begin[hdbDir;date];
    b:`hdbDir`date`table`staged`dir`kind`mode!(hdbDir; date; table; staged; ` sv staged,table; kind; mode);
    if[(mode=`append) and .hdbw.live[hdbDir;date;table];
        r:@[{system x; 1b}; "cp -Rp '",(1_string .hdbw.partDir[hdbDir;date;table]),"' '",(1_string b`dir),"'"; {x}];
        if[not r~1b; .hdbw.abort b; '"hdbw.open: cannot copy the existing ",string[table]," partition into the build: ",r]];
    b
 };

// Append rows to a build (repeatable: chunked loads). Marks the build as alive (.part.touch)
// so a long load is not swept as abandoned. Returns the row count.
put:{[b;rows]
    n:.hdbw.appendDir[b`hdbDir; b`dir; rows];
    .part.touch b`staged;
    n
 };

// Finalise the build and publish it (.part.end: ownership re-checked, .owner written, the
// table renamed into place, the stubs filled, the build directory removed). A build that never
// received a row publishes nothing and creates no date directory. Returns .part.end's `committed`skipped dictionary. On a
// signal the build is removed and the live partition is as it was.
commit:{[b;colOrder]
    // nothing was put: drop the build (.part.end would otherwise expose a new date of stubs only)
    if[()~key b`dir; .hdbw.abort b; :`committed`skipped!(`symbol$();`symbol$())];
    r:.[{[b;co] .hdbw.finaliseDir[b`dir; co]; .part.end[b`hdbDir; b`date; b`staged; ()!()]}; (b;colOrder); {(`hdbwErr;x)}];
    if[(0h=type r) and `hdbwErr~first r; .hdbw.abort b; 'last r];
    r
 };

// Drop a build without publishing it. Best effort, never signals. Only ever removes this
// build's own <hdbDir>/stage$/<op> directory, and never a build .part.end kept (`.keep`: a
// replacement failed half-way and the build holds the only copy of the table that was live;
// core/utils/part.q, "Kept builds").
abort:{[b]
    op:1_string first ` vs b`staged;                    / .../stage$/<op>
    if[not op like "*/stage$/?*"; :()];
    if[$[`kept in key `.part.i; .part.i.kept hsym `$op; 0b]; :()];
    @[system; "rm -rf '",op,"'"; {}];
 };

// One-shot build-aside write: open + put + commit. Returns the row count COMMITTED.
// The commit can leave the table alone without an error: .part.end skips, and lists under
// `skipped, a directory a batch delegate wrote when the committer is the table's owner (a
// correction survives the owner's later writes). Those rows are not on disk, so this is a
// signal ("hdbw.write: ... NOT committed ..."), also logged as an error: a caller that only
// looks for a signal (the document ingest listener through .hdbw.savePart) then reports the
// write as failed instead of logging rows as written. A caller that wants the `committed`skipped
// dictionary itself uses .hdbw.open / .put / .commit, as batch.q does.
write:{[hdbDir;date;table;rows;colOrder;mode]
    b:.hdbw.open[hdbDir;date;table;mode];
    n:.[.hdbw.put; (b;rows); {[b;e] .hdbw.abort b; 'e}[b]];
    res:.hdbw.commit[b;colOrder];
    if[table in res`skipped;
        / no path in it: q cuts a signal at about 250 characters
        m:"hdbw.write: ",string[n]," row(s) of ",string[table]," for ",string[date]," NOT committed: ",string[date],"/",string[table],
            " was written by a batch delegate and its owner does not replace it (skipped by the commit)";
        .part.i.log[`error; m];
        'm];
    n
 };

// One-shot save of rows into <date>/<table>, the way the table's state calls for:
//   the owner, and a real table is already there  -> in-place append + finalise + fill
//   anything else (first write of the date, a stub in the way, a delegate) -> built aside and
//   renamed in (.hdbw.write, append mode)
// colOrder is the on-disk column order (pass the schema cols, or `cols rows` if rows is
// already schema-ordered). Signals 'ownership when this process may not write the table, and
// "hdbw.write: ... NOT committed" when the build-aside commit skipped the table (see .hdbw.write).
// Returns the row count written.
// Named savePart (not `save`) — `save` is a reserved q keyword, not assignable.
// The in-place fill runs after this call's rows are committed, so its failure is logged and
// never signalled: a caller that saw an error would report (and retry) a write that succeeded.
savePart:{[hdbDir;date;table;rows;colOrder]
    k:.hdbw.check[hdbDir;date;table];
    if[not (k~`owner) and .hdbw.live[hdbDir;date;table];
        :.hdbw.write[hdbDir;date;table;rows;colOrder;`append]];
    n:.hdbw.appendDir[hdbDir; .hdbw.partDir[hdbDir;date;table]; rows];
    .hdbw.finalise[hdbDir;date;table;colOrder];
    @[.hdbw.fill; hdbDir; {[e] .part.i.log[`error; "hdbw.savePart: rows written, but the partition fill failed (queries on tables missing from a partition may error until the next fill): ",e]}];
    n
 };

\d .
