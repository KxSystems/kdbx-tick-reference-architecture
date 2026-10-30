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

\d .hdbw

// Partition dir (no trailing `) and its splayed form (trailing ` → one file per
// column rather than a single serialized file).
partDir  :{[hdbDir;date;table] ` sv hdbDir,(`$string date),table};
splayPath:{[hdbDir;date;table] ` sv (.hdbw.partDir[hdbDir;date;table]),`};

// Remove an existing partition dir (for -mode overwrite). No-op if absent.
clearPartition:{[hdbDir;date;table]
    p:.hdbw.partDir[hdbDir;date;table];
    if[()~key p; :()];
    system "rm -rf ",1_string p;
 };

// Append rows to the splay: enumerate sym cols against the HDB sym file, upsert.
// Returns the row count written. Safe to call repeatedly (chunked loads).
append:{[hdbDir;date;table;rows]
    rows:.Q.en[hdbDir; rows];
    (.hdbw.splayPath[hdbDir;date;table]) upsert rows;
    count rows
 };

// Finalise a partition after all appends: write the `.d` column-order file,
// sort on disk by sym (xasc sets s# on sym), then overwrite with `p# — a sorted
// column trivially satisfies the parted invariant and `p# is what HDB lookups
// expect (matches the EOD `.Q.hdpf` path).
finalise:{[hdbDir;date;table;colOrder]
    p:.hdbw.partDir[hdbDir;date;table];
    if[()~key p; :()];
    (` sv p,`.d) set colOrder;
    `sym xasc .hdbw.splayPath[hdbDir;date;table];
    symFile:` sv p,`sym;
    symFile set `p#get symFile;
 };

// One-shot: append + finalise + `.Q.chk`. colOrder is the on-disk column order
// (pass the schema cols, or `cols rows` if rows is already schema-ordered).
// Named savePart (not `save`) — `save` is a reserved q keyword, not assignable.
savePart:{[hdbDir;date;table;rows;colOrder]
    .hdbw.append[hdbDir;date;table;rows];
    .hdbw.finalise[hdbDir;date;table;colOrder];
    .Q.chk hdbDir;
 };

\d .
