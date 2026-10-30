// components/batch-ingest/utils/reload-hdb-helper.q — call one HDB's reload/refresh over IPC
//
// Usage: q components/batch-ingest/utils/reload-hdb-helper.q -port P [-host h] [-fn refresh|reload|probeWriter]
//   refresh      .hdb.refresh[]  (default; remap partitions, index components append)
//   reload       .hdb.reload[]   (full rebuild for index components)
//   probeWriter  prints WRITER if the HDB advertises the `vectorWriter capability, else READER
// Prints OK on success. Standalone: does not load core/utils/main.q.
//
// A long refresh can exceed the HDB's per-query timeout (-T), armed per message, so the timeout
// is disarmed with a PRIOR message through the HDB's own .hdb.tmo API (which restores it if this
// process dies) and restored afterwards, even on failure.
args:.Q.opt .z.x;
port:first args`port;
host:$[`host in key args; first args`host; "localhost"];
if[":"=first port; port:1_port];
fn:$[`fn in key args; first args`fn; "refresh"];
if[not fn in ("reload";"refresh";"probeWriter"); -2 "FAIL: -fn must be refresh|reload|probeWriter"; exit 1];

tlsMode:$[0<count getenv`TLS_MODE; "J"$getenv`TLS_MODE; 0];
tlsHost:$[0<count getenv`TLS_HOST; getenv`TLS_HOST; host];
target:`$$[tlsMode>0; ":tcps://",tlsHost,":",port; host~"localhost"; "::",port; ":",host,":",port];
h:@[hopen; target; {-2 "FAIL: ",x; exit 1}];

if[fn~"probeWriter";
    w:@[h; "$[`capability in key `.hdb; .hdb.capability[`vectorWriter]; 0b]"; {0b}];
    hclose h;
    -1 $[1b~w; "WRITER"; "READER"];
    exit 0];

hasTmo:@[h; "$[(`tmo in key `.hdb) and `disarm in key `.hdb.tmo; 1b; 0b]"; {0b}];
restoreT:$[hasTmo; {[h;t] @[h; (`.hdb.tmo.restore;`); ::]}; {[h;t] @[h; ("{system\"T \",string x}"; t); ::]}];
savedT:$[hasTmo;
    @[h; (`.hdb.tmo.disarm;`); {-2 "FAIL: ",x; exit 1}];
    [s:@[h; "system\"T\""; {-2 "FAIL: ",x; exit 1}]; @[h; "system\"T 0\""; {-2 "FAIL: ",x; exit 1}]; s]];
@[h; (`$".hdb.",fn;`); {[h;t;e] restoreT[h;t]; -2 "FAIL: ",e; exit 1}[h;savedT]];
restoreT[h; savedT];
hclose h;
-1 "OK";
exit 0;
