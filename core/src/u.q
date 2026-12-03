// core/src/u.q - Pub/Sub Tickerplant Functionality
//
// Helper functions used by core/src/tick.q. See https://github.com/KxSystems/kdb-tick.
//
// Extension points for components (they never edit this file):
//   .u.hooks.sub        name -> {[(table;syms;handle)] ...} run after every subscription
//   .u.broadcast        send (fn,args) to a list of handles — the generic relay
//   .u.RDB_CONNECTIONS  RDB registry maintained by .u.regRDB (RDB connect: role, end-of-day
//                       priority, leader flag), .u.rdbReady (replay done) and the close hook
//                       (alive cleared); the election / failover ACTION is a component's
//                       (query-scaling's tp-ext.q wraps .u.regRDB and .u.rdbReady, replaces
//                       .u.eodAck and .u.end). A core TP without it records the leader flag the
//                       RDB asks for and sends every subscriber a plain `.u.end`.
//   .u.eodAck           the leader RDB's end-of-day confirmation; a no-op here (nothing is
//                       held back on a core TP), the fenced EOD of tp-ext.q replaces it
//   .u.eodOwner         who owns the end-of-day save: `rdb (the leader RDB, the default) or
//                       `saver (a standalone saver process registered with the TP, set by
//                       intraday-writedown's tp-ext.q: no RDB is then elected, promoted or told
//                       to save). Read everywhere as @[value;`.u.eodOwner;`rdb], so a core
//                       without it behaves as `rdb
//   .hooks.pc           the process-wide close chain (core/utils/hooks.q)

\d .u

// @desc Initialize the per-table subscription map `.u.w` (table -> list of (handle; syms))
init:{w::t!(count t::tables`.)#()};

// @desc Remove a (handle;syms) pair for table `x` whose handle is `y`
//
// @param x       {symbol}    Table name to clean up
// @param y       {int}       Subscriber handle to remove
del:{w[x]_:w[x;;0]?y};

// @desc Post-subscription hooks: name -> {[(table;syms;handle)] ...}
hooks.sub:()!();

// @desc Owner of the end-of-day save: `rdb (an RDB, by the leader flag) or `saver (a component's
// saver process; no RDB saves). A component's TP extension reassigns it.
eodOwner:`rdb;

// @desc RDB registry — one row per connected RDB: its role, its end-of-day priority (long;
// null = never eligible to lead), whether it has finished replaying (`ready`, set by
// .u.rdbReady) and the leader flag. Populated remotely by the RDB's connect handshake
// (.u.regRDB); `alive` cleared on close. An RDB restarting under the same procName gets a new
// handle and a new row; the stale row keeps alive=0b after its close.
RDB_CONNECTIONS:([handle:`int$()];procName:`$();alive:`boolean$();leader:`boolean$();role:`$();priority:`long$();ready:`boolean$());

// @desc Register the calling RDB (.z.w). `spec` is either the legacy boolean leader flag
// (1b -> role leader, priority 0; 0b -> role follower, priority 100) or a dictionary with
// `role (symbol), `priority (long, null for ineligible) and optionally `leader (the flag the RDB
// asks for; defaults to role=`leader). A core TP records the flag as asked; the election of
// query-scaling's tp-ext.q wraps this and decides the flag itself.
//
// @param pn      {string|symbol}  Process name
// @param spec    {boolean|dict}   Leader flag, or `role`priority(`leader) dictionary
regRDB:{[pn;spec]
    s:regSpec spec;
    `.u.RDB_CONNECTIONS upsert (.z.w; `$$[10h=abs type pn; pn; string pn]; 1b; s`leader; s`role; s`priority; 0b)
    };

// @desc Normalise a registration spec to `leader`role`priority (see regRDB)
regSpec:{[spec]
    if[-1h=type spec; :`leader`role`priority!(spec; $[spec;`leader;`follower]; $[spec;0;100])];
    if[not 99h=type spec; '"regRDB: a boolean or a `role`priority dictionary"];
    role:`$$[10h=abs type spec`role; spec`role; string spec`role];
    pr:spec`priority; pr:$[null pr; 0Nj; `long$pr];
    `leader`role`priority!($[`leader in key spec; spec`leader; role=`leader]; role; pr)
    };

// @desc Called asynchronously by an RDB once its tplog replay succeeded: it holds the whole
// day and may be elected. A core TP only records it; the election is a component's.
//
// @param pn      {string|symbol}  Process name (logging; the row is keyed by .z.w)
rdbReady:{[pn] if[.z.w in key RDB_CONNECTIONS; RDB_CONNECTIONS[.z.w;`ready]:1b]};

// @desc The leader RDB's end-of-day confirmation `(.u.eodAck; procName; date; ok)`. A core TP
// sends plain `.u.end`, nothing is held back, so there is nothing to relay: a no-op the fenced
// EOD of query-scaling's tp-ext.q replaces.
eodAck:{[pn;d;ok] };

// @desc Send `(fn; args...)` asynchronously to every handle in `hs` (no-op when empty)
//
// @param fn      {symbol}    Remote function name
// @param args    {list}      Arguments (general list)
// @param hs      {int[]}     Target handles
broadcast:{[fn;args;hs] if[count hs:(),hs; (neg hs)@\:(fn),args]};

// @desc Filter rows in `x` by sym set `y`, or pass through when y is `` (no filter)
sel:{$[`~y;x;select from x where sym in y]};

// @desc Publish a batch from table `t` to every interested subscriber
//
// @param t       {symbol}    Table name being published
// @param x       {table}     Rows to publish
pub:{[t;x]
    .log.debug[("[FLOW TP] pub | table=%s rows=%d subs=%d"; string t; $[98h=type x;count x;count first x]; count w t)];
    {[t;x;w]if[count x:sel[x]w 1;(neg first w)(`upd;t;x)]}[t;x] each w t
    };

// @desc Add the calling subscriber (.z.w) to table `x`'s subscription list with sym filter `y`
// Returns (table; current snapshot) so the subscriber can backfill before live updates begin
add:{$[(count w x)>i:w[x;;0]?.z.w;.[`.u.w;(x;i;1);union;y];w[x],:enlist(.z.w;y)];(x;$[99=type v:value x;sel[v]y;@[0#v;`sym;`g#]])};

// @desc Subscribe entry point — called remotely by RDB / RTE / other downstream clients
// When `x` is ``, recursively subscribes to every table; otherwise validates `x` is known,
// drops any stale entry for the calling handle, adds a fresh one and runs .u.hooks.sub.
//
// @param x       {symbol}    Table name to subscribe to (`` = all)
// @param y       {symbol[]}  Sym filter (`` for all)
// @return        {list}      Per-table (name; snapshot) tuples
sub:{if[x~`;:sub[;y]each t];if[not x in t;'x];del[x].z.w;r:add[x;y];.hooks.run[`u.sub;hooks.sub;(x;y;.z.w)];r};

// @desc Broadcast `(.u.end; x)` to every distinct subscriber across all tables
//
// @param x       {date}      EOD date to forward to subscribers
end:{(neg union/[w[;;0]])@\:(`.u.end;x)};

\d .

// Subscriber disconnects auto-clean across every table; a closing RDB is marked dead.
.hooks.pc[`uSubscribers]:{[h] .u.del[;h] each .u.t; if[h in key .u.RDB_CONNECTIONS; .u.RDB_CONNECTIONS[h;`alive]:0b]};
