// components/query-scaling/utils/wait-ready.q — poll the QR until a worker is routable
//
// "All processes up" only means the processes exist: a QP registers with the QR on its own
// schedule, and a component may make a worker eligible only after its HDB finishes loading
// something. This polls the exact condition the router dispatches on.
//
// Usage: q components/query-scaling/utils/wait-ready.q -port <QR_PORT> [-host h] [-timeout secs]
//          [-pred "<q expression evaluated on the QR returning a boolean>"]
// Default predicate: "0<count select from WORKERS where alive". A component supplies its own,
// e.g. "0<count select from WORKERS where alive, {`vectorCapable in x} each caps".
// Exits 0 once ready, 1 on timeout. Standalone: does not load core/utils/main.q.
args:.Q.opt .z.x;
port:first args`port;
host:$[`host in key args; first args`host; "localhost"];
if[":"=first port; port:1_port];
timeoutSecs:$[`timeout in key args; "J"$first args`timeout; 60];
if[null timeoutSecs; timeoutSecs:60];
pred:$[`pred in key args; first args`pred; "0<count select from WORKERS where alive"];

tlsMode:$[0<count getenv`TLS_MODE; "J"$getenv`TLS_MODE; 0];
tlsPinned:0<count getenv`TLS_HOST;
tlsHost:$[tlsPinned; getenv`TLS_HOST; host];
target:`$$[tlsMode>0; ":tcps://",tlsHost,":",port; host~"localhost"; "::",port; ":",host,":",port];

probe:{[tgt;pred]
    h:@[hopen; tgt; 0Ni];
    if[null h; :0b];
    r:@[h; pred; 0b];
    @[hclose; h; ::];
    1b~r
 };

deadline:.z.p + `timespan$1e9 * timeoutSecs;
ready:0b;
while[(not ready) and .z.p < deadline;
    ready:probe[target;pred];
    if[not ready; system "sleep 1"]];
$[ready; [-1 "READY"; exit 0];
         [-2 "NOT READY after ",string[timeoutSecs],"s: predicate [",pred,"] never held on the QR"; exit 1]];
