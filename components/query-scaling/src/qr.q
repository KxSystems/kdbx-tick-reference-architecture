// components/query-scaling/src/qr.q - Query Router
//
// Manages worker (QP) registration, FIFO queuing and load-balanced dispatch. The gateway sends
// every request here asynchronously; the router picks an idle eligible worker (round-robin),
// or queues the request (bounded by MAX_QUEUE_DEPTH), or rejects it when no worker can serve
// the target at all. Workers report completion so the next queued request can go out.
//
// Capabilities are generic: a worker registers the list of capability names its paired HDB
// reports true (.hdb.capabilityFlags[]), and components declare which targets need which
// capabilities in .qr.targetRequires (e.g. `searchVec -> `vectorCapable). Targets with no
// requirement go to any worker.
//
// q components/query-scaling/src/qr.q -p $QR_PORT -procName QR
// Env: MAX_QUEUE_DEPTH (default 100)

.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";

.log.info["Initializing QR"];

// @desc Worker registry — keyed by IPC handle. caps: capability names the worker's HDB reports true.
WORKERS:([handle:`int$()] port:`int$(); procName:`$(); rdbPort:`int$(); hdbPort:`int$(); caps:(); alive:`boolean$(); inflight:`int$());

// @desc FIFO request queue — holds requests when every eligible worker is busy
QUEUE:([] reqID:`guid$(); gwHandle:`int$(); query:(); target:`$(); ts:`timestamp$());

// @desc Max concurrent requests per worker. 1 = strict FIFO (no TCP-buffer queuing on the worker)
MAX_PER_WORKER:1;

// @desc Max queue depth before rejecting new requests (backpressure)
MAX_QUEUE_DEPTH:100^"J"$getenv`MAX_QUEUE_DEPTH;
.log.info[("Max queue depth set to [%s]";string MAX_QUEUE_DEPTH)];

.qr.rrIdx:0;

// @desc target -> capability names a worker must have to serve it (components append)
.qr.targetRequires:(`symbol$())!();

// @desc May a worker with capabilities `caps` serve `target`?
.qr.canServe:{[target;caps]
    req:$[target in key .qr.targetRequires; (),.qr.targetRequires target; `symbol$()];
    all req in (),caps
 };

// @desc Registration — called async by a QP on connect and whenever its capabilities change.
// The in-flight count survives a RE-registration only when the existing row is alive: a
// relaunched worker that reuses a dead worker's handle number starts at 0, so no phantom
// in-flight request halves its capacity.
.qr.register:{[cfg]
    caps:$[`caps in key cfg; (),cfg`caps; `symbol$()];
    inf:0i;
    if[.z.w in exec handle from WORKERS; if[WORKERS[.z.w;`alive]; inf:WORKERS[.z.w;`inflight]]];
    `WORKERS upsert (.z.w; `int$cfg`port; cfg`procName; `int$cfg`rdbPort; `int$cfg`hdbPort; caps; 1b; inf);
    .log.info[("QP registered: %s on port %d (caps: %s)"; string cfg`procName; `long$cfg`port; $[count caps; " " sv string caps; "none"])];
 };

// @desc Select an idle eligible worker via round-robin. (::) = none eligible, 0N = all busy.
.qr.selectWorker:{[target]
    cand:select handle, caps from WORKERS where alive;
    if[0=count cand; :(::)];
    aliveH:exec handle from cand where .qr.canServe[target] each caps;
    if[0=count aliveH; :(::)];
    n:count aliveH;
    idx:.qr.rrIdx mod n;
    i:0;
    while[i < n;
        h:aliveH (idx + i) mod n;
        if[MAX_PER_WORKER > WORKERS[h;`inflight];
            .qr.rrIdx:((idx + i) mod n) + 1;
            :h
        ];
        i+:1;
    ];
    0N
 };

// @desc Dispatch to the next available worker, or queue if all busy. Called async by the GW
// (.z.w is the GW handle); the result goes back to that GW through .kxgw.callback.
.qr.dispatch:{[reqID;query;target]
    w:.qr.selectWorker[target];
    if[w~(::);
        msg:$[target in key .qr.targetRequires;
            "No QP workers available for target ",string[target]," (requires ",(" " sv string (),.qr.targetRequires target),")";
            "No available QP workers"];
        .log.warn[(msg,": reqID ",string reqID)];
        neg[.z.w] (`.kxgw.callback; reqID; `error`msg!(msg;""));
        :()
    ];
    if[null w;
        if[MAX_QUEUE_DEPTH <= count QUEUE;
            .log.warn[("Queue full (%d), rejecting reqID [%s]";count QUEUE;string reqID)];
            neg[.z.w] (`.kxgw.callback; reqID; `error`msg!("Server busy, queue full";""));
            :()
        ];
        `QUEUE insert (reqID; .z.w; query; target; .z.P);
        .log.info[("Queued reqID [%s], queue depth: %d";string reqID;count QUEUE)];
        :()
    ];
    WORKERS[w;`inflight]:WORKERS[w;`inflight]+1;
    .log.info[("Dispatching reqID [%s] to worker [%s]";string reqID;string WORKERS[w;`procName])];
    neg[w] (`.qp.execute; reqID; query; target);
 };

// @desc Completion — called async by a QP after a request. Decrements in-flight and dispatches
// the oldest queued request this worker is eligible for.
.qr.complete:{[reqID]
    if[not .z.w in exec handle from WORKERS;
        .log.warn[("Complete from unknown handle [%s]";string .z.w)];
        :()
    ];
    WORKERS[.z.w;`inflight]:0i|WORKERS[.z.w;`inflight]-1;
    if[count QUEUE;
        elig:where .qr.canServe[;WORKERS[.z.w;`caps]] each QUEUE`target;
        if[count elig;
            pos:first elig;
            nxt:QUEUE[pos];
            delete from `QUEUE where i=pos;
            WORKERS[.z.w;`inflight]:WORKERS[.z.w;`inflight]+1;
            .log.info[("Dequeuing reqID [%s] to worker [%s], remaining queue: %d";string nxt`reqID;string WORKERS[.z.w;`procName];count QUEUE)];
            neg[.z.w] (`.qp.execute; nxt`reqID; nxt`query; nxt`target);
        ];
    ];
 };

// @desc Safety net — when the queue is empty, no worker can legitimately have work in flight
// for long; reset stale counts (either sign) so a worker is never stuck busy or unbounded.
.timer.funcs[`qrInflightReset]:{[]
    stuck:select from WORKERS where alive, inflight <> 0;
    if[(count stuck) and 0=count QUEUE;
        .log.warn[("Resetting %d worker(s) with stale inflight counts";count stuck)];
        update inflight:0i from `WORKERS where alive, inflight <> 0;
    ];
 };

// @desc Remove timed-out or cancelled requests from the queue (called async by the GW)
.qr.dequeue:{[reqIDs]
    n:count QUEUE;
    QUEUE::delete from QUEUE where reqID in reqIDs;
    removed:n - count QUEUE;
    if[removed > 0; .log.info[("Dequeued %d timed-out/cancelled request(s), remaining queue: %d";removed;count QUEUE)]];
 };

// @desc Worker summary for readiness probes: alive workers and their capabilities
.qr.workers:{[] select procName, caps, inflight from WORKERS where alive};

// @desc Liveness — a closing worker is dead and has nothing in flight
.hooks.pc[`qrWorkers]:{[h]
    if[h in exec handle from WORKERS;
        .log.warn[("Lost connection to QP: %s";string WORKERS[h;`procName])];
        WORKERS[h;`alive]:0b;
        WORKERS[h;`inflight]:0i;
    ];
 };

// @desc Async message handler — evaluate incoming messages with error trapping
.z.ps:{[x] @[value; x; {[e;m] .log.error[("Async error: [%s] on message: %s";e;.Q.s1 m)]}[;x]]};

.timer.funcs[`gc]:{[] .Q.gc[]};

// ── Extension point ──────────────────────────────────────────────────────
.ra.extend[];

if[not system"t"; system"t 60000"];

.log.info[("QR successfully initialized on port [%s]";`long$first system"p")];

// ── Metrics ──────────────────────────────────────────────────────────────
.metrics.collectors[`qr]:{[]
    aliveW:select from WORKERS where alive;
    perWorkerLbl:{enlist[`worker]!enlist string x} each exec procName from WORKERS;
    oldestQ:$[0=count QUEUE; 0Nf; `float$(.z.P - min exec ts from QUEUE) % 1000000000];
    raze (
        .metrics.g[`qr_workers;         "Registered QP workers.";count WORKERS];
        .metrics.g[`qr_workers_alive;   "QP workers currently alive.";count aliveW];
        .metrics.g[`qr_queue_depth;     "Requests currently queued (all workers busy).";count QUEUE];
        .metrics.g[`qr_queue_max_depth; "Configured MAX_QUEUE_DEPTH.";MAX_QUEUE_DEPTH];
        .metrics.g[`qr_queue_oldest_age_seconds; "Age of the oldest queued request, seconds; null when the queue is empty.";oldestQ];
        $[0=count WORKERS; 0#.metrics.i.schema;
            raze .metrics.gl[`qr_worker_inflight;"Per-worker inflight request count."]'[perWorkerLbl; exec inflight from WORKERS]];
        $[0=count WORKERS; 0#.metrics.i.schema;
            raze .metrics.gl[`qr_worker_alive;"Per-worker alive flag."]'[perWorkerLbl; exec alive from WORKERS]]
    )
 };
