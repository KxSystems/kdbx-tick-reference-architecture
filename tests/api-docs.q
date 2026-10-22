// Executable README queries. Run while the disposable stack is ingesting. -level tick|tick-x
// The HDB examples are omitted: before the first EOD the HDB has no partitions to answer from.
opts:.Q.opt .z.x;
gwh:hopen 5013;
if[98h<>type gwh (`.kxgw.query; `rdb; "select from energy"); exit 1];
$["tick-x"~first opts`level;
    [if[98h<>type gwh (`.kxgw.query; `idb; "select from energy"); exit 1];
     r:gwh (`.kxgw.query; `all; "select from energy");
     if[not (99h=type r) and `rdb`idb`hdb~key r; exit 1]];
    [r:gwh (`.kxgw.query; `both; "select from energy");
     if[not (99h=type r) and `rdb`hdb~key r; exit 1]]];
hclose gwh;
-1 "PASS README IPC examples";
exit 0;
