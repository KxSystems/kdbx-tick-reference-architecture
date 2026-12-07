// core/scripts/lib/wait-sub.q — wait until an RDB is subscribed to the tickerplant
//
// "Started" only means the fork succeeded: an RDB binds its port, loads its extensions and only
// then connects to the TP. Its connect handshake registers it in the TP's registry
// (.u.RDB_CONNECTIONS, .u.regRDB) and subscribes it (.u.sub) in ONE synchronous call evaluated on
// the TP, so a live registry row for a process name means every message the TP publishes from
// then on reaches that RDB. This polls the TP for that row; it is the signal the launcher waits
// for before it starts a publisher when there is no TP log to replay (ra_wait_subscribed in
// launch.sh, REALTIME_PERSIST=0).
//
// Usage: q core/scripts/lib/wait-sub.q -port <TICK_PORT> -name <procName> [-host h] [-timeout secs]
// Exits 0 (prints READY) once the TP holds a live registration for <procName>, 1 on timeout
// (the TP unreachable for the whole time counts as a timeout). Polls every 100 ms over one
// connection. Standalone: does not load core/utils/main.q; dials as core/utils/tls.q does.
args:.Q.opt .z.x;
if[not all `port`name in key args; -2 "usage: q wait-sub.q -port <TICK_PORT> -name <procName> [-host h] [-timeout secs]"; exit 2];
port:first args`port;
if[":"=first port; port:1_port];
host:$[`host in key args; first args`host; "localhost"];
name:first args`name;
timeoutSecs:$[`timeout in key args; "F"$first args`timeout; 30f];
if[null timeoutSecs; timeoutSecs:30f];

tlsMode:$[0<count getenv`TLS_MODE; "J"$getenv`TLS_MODE; 0];
tlsHost:$[0<count getenv`TLS_HOST; getenv`TLS_HOST; host];
target:`$$[tlsMode>0; ":tcps://",tlsHost,":",port; host~"localhost"; "::",port; ":",host,":",port];

// Evaluated on the TP: a live row of the RDB registry under this process name. A row left by an
// earlier instance of the name has alive=0b (cleared when its handle closed), so it never counts.
pred:({[n] $[`RDB_CONNECTIONS in key `.u; 0<count select from .u.RDB_CONNECTIONS where alive, procName=n; 0b]}; `$name);

H:0Ni;
probe:{[]
    if[null H; H::@[hopen; (target; 500); 0Ni]];
    if[null H; :0b];
    r:@[H; pred; {[e] @[hclose; H; ::]; H::0Ni; 0b}];
    1b~r
 };

deadline:.z.p + `timespan$1e9 * timeoutSecs;
ready:probe[];
while[(not ready) and .z.p < deadline;
    system "sleep 0.1";
    ready:probe[]];
$[ready; [-1 "READY"; exit 0];
         [-2 "NOT READY after ",string[timeoutSecs],"s: no live registration for ",name," on the TP at port ",port; exit 1]];
