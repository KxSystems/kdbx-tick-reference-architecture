// core/src/u.q - Pub/Sub Tickerplant Functionality
//
// Helper functions used by core/src/tick.q. See https://github.com/KxSystems/kdb-tick.
//
// Extension points for components (they never edit this file):
//   .u.hooks.sub        name -> {[(table;syms;handle)] ...} run after every subscription
//   .u.broadcast        send (fn,args) to a list of handles — the generic relay
//   .u.RDB_CONNECTIONS  leader/follower registry maintained by .u.regRDB (RDB connect) and
//                       marked dead on close; the failover ACTION is a component's hook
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

// @desc RDB registry — one row per connected RDB with its declared leader flag.
// Populated remotely by the RDB's connect handshake (.u.regRDB); `alive` cleared on close.
RDB_CONNECTIONS:([handle:`int$()];procName:`$();alive:`boolean$();leader:`boolean$());

// @desc Register the calling RDB (.z.w) as leader or follower
//
// @param pn      {string|symbol}  Process name
// @param leader  {boolean}        1b for the writedown leader
regRDB:{[pn;leader] `.u.RDB_CONNECTIONS upsert (.z.w; `$$[10h=abs type pn; pn; string pn]; 1b; leader)};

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
