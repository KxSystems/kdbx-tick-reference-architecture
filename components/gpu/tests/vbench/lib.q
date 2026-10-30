// ════════════════════════════════════════════════════════════════════════
// vbench/lib.q — shared primitives for the vector-index benchmark harness.
// ════════════════════════════════════════════════════════════════════════
// ONE definition of ground truth, recall, latency and throughput, shared by
// every backend (FLAT / HNSW / CAGRA) so their numbers are comparable by
// construction. Standalone: does NOT load components/dual-mode/utils/main.q, so it runs without
// .env and without the platform up.
//
// Design decisions that make backends comparable:
//   * fixtures are L2-NORMALIZED at build time  => cosine == IP == dot, so
//     HNSW(`CS) and CAGRA(`IP) rank identically against one ground truth.
//   * ids are ROW INDICES into the fixture base matrix — the native currency
//     of both .ai.hnsw and .cuvs.cagra. No vectorID mapping anywhere.
//   * recall is TIE-AWARE (ann-benchmarks convention): a candidate counts if
//     its true distance ties the k-th best, otherwise duplicate/equidistant
//     vectors silently cap recall below 1.0.
//   * .fbin/.ibin on-disk format (int32 npts, int32 dim, then payload) — the
//     DiskANN/VectorDBBench/cuvs-bench interchange format, so the identical
//     fixture can be replayed against an external engine later.
//
// KEY API CONSTRAINTS (probed, not assumed):
//   .ai.flat.search[embs;queries;n;metric] — float32 ONLY ('type on float64);
//       takes a MATRIX of queries, returns one (dists;ids) pair per query.
//   .ai.hnsw.search[embs;obj;qv;n;metric;efs] — SINGLE query only; batch is
//       each/peach. efs is silently ineffective below n, so we clamp n|efs.
//   .ai.hnsw.put[prevEmbs;prevObj;vecs;metric;M;levelMult;efC] — levelMult
//       is 1%log M, matching .aiu (ai_utilities.q:358).
// ════════════════════════════════════════════════════════════════════════

// `key `` ` `` lists namespaces; `key `.` does NOT (it only lists root-level
// globals), so the obvious `` `ai in key `. `` guard would never fire.
if[not `ai in key `; .ai:use`kx.ai];

// ── CLI args ────────────────────────────────────────────────────────────
.vb.args:.Q.opt .z.x;
.vb.i.has:{x in key .vb.args};
.vb.getC :{[k;d] $[.vb.i.has k; first .vb.args k;             d]};   / string
.vb.getS :{[k;d] $[.vb.i.has k; `$first .vb.args k;           d]};   / symbol
.vb.getI :{[k;d] $[.vb.i.has k; "J"$first .vb.args k;         d]};   / long
.vb.getF :{[k;d] $[.vb.i.has k; "F"$first .vb.args k;         d]};   / float
.vb.getIL:{[k;d] $[.vb.i.has k; "J"$"," vs first .vb.args k;  d]};   / long list
.vb.getSL:{[k;d] $[.vb.i.has k; `$"," vs first .vb.args k;    d]};   / sym list

// Wide console so tables print in FULL. The defaults (25 rows x 80 cols) cut a
// 54-config sweep off at ~22 rows and clip the right-hand columns to "..", and
// that truncation would otherwise be baked into the report file too.
system"c 2000 300";

.vb.ms  :{`float$(.z.p-x)%1000000};                  / ns-stamp delta -> ms
.vb.f   :{[d;x] .Q.f[d; "f"$x]};                     / .Q.f 'type's on float32
.vb.i.sh:{@[{first system x}; x; ""]};
.vb.HOST:.vb.i.sh"hostname";
.vb.GIT :.vb.i.sh"git rev-parse --short HEAD 2>/dev/null";
.vb.THREADS:"J"$string system"s";

// ── report file: a persisted mirror of the console ──────────────────────
// results.psv keeps the DATA (one row per config); this keeps the NARRATIVE —
// selftest verdict, fixture profile, per-config lines, report tables — exactly
// as they appeared on screen. Nothing is written unless a report is opened, so
// ad-hoc invocations stay side-effect free.
//
// Tables go through .vb.show, which renders via .Q.s — the same formatter the
// console uses — so the file is character-identical to what was printed. Bare
// `show` cannot be intercepted, hence the wrapper.
.vb.REPORTH:0N;                                      / open handle; 0N = off
.vb.REPORTP:"";

// Local wall-clock stamp for filenames: operators correlate against their own
// clock, so .z.P (local), not .z.p (UTC). Yields "YYYYMMDD-HHMMSS".
.vb.i.stamp:{[] s:string .z.P;
    (4#s),(2#5_s),(2#8_s),"-",(2#11_s),(2#14_s),2#17_s };

.vb.i.tee:{[s] if[not null .vb.REPORTH; .vb.REPORTH s,"\n"]; };

// -report <path> shares ONE file across sweep.sh's sequential q stages (hopen
// appends). Without it, `stem` gets its own timestamped file under <dir>/reports.
.vb.openReport:{[dir;stem]
    p:$[.vb.i.has`report; first .vb.args`report;
        dir,"/reports/",stem,"-",.vb.i.stamp[],".txt"];
    system"mkdir -p ","/" sv -1_"/" vs p;
    .vb.REPORTP:p;
    .vb.REPORTH:hopen hsym`$p;
    .vb.i.tee "";
    .vb.i.tee 78#"=";
    .vb.i.tee stem," — ",string[.z.P]," local  (",string[.z.p]," UTC)";
    .vb.i.tee "host ",.vb.HOST,"   git ",.vb.GIT;
    .vb.i.tee "cmd  q ",(string .z.f)," ",(" " sv .z.x);
    .vb.i.tee 78#"=";
    p };

.vb.closeReport:{[]
    if[null .vb.REPORTH; :()];
    hclose .vb.REPORTH; .vb.REPORTH:0N;
    -1 ""; -1 "  report: ",.vb.REPORTP; };

// ── logging ─────────────────────────────────────────────────────────────
// Pad with `raze n#enlist`, not `n#`: "─" is a 3-BYTE utf-8 glyph and q's take
// cycles BYTES, so `n#"─"` emits a truncated sequence whenever n%3 — which makes
// the whole log invalid utf-8 and grep treat it as binary.
.vb.log:{[x] -1 "  ",x; .vb.i.tee "  ",x;};
.vb.out:{[x] -1 x; .vb.i.tee x;};                    / unindented line
.vb.hdr:{[x] h:"── ",x," ",raze (0|60-count x)#enlist "─";
    -1 ""; -1 h; .vb.i.tee ""; .vb.i.tee h;};
// `show` replacement. 1 (not -1) because .Q.s already ends in a newline.
.vb.show:{[x] s:.Q.s x; 1 s; if[not null .vb.REPORTH; .vb.REPORTH s]; };
.vb.die:{[x] -2 "FATAL: ",x; .vb.i.tee "FATAL: ",x; .vb.closeReport[]; exit 1};

// Resident MB, after returning free pages — .Q.w[]`used alone drifts with the
// allocator, which would corrupt the per-build index-RAM delta.
.vb.memMB:{.Q.gc[]; `float$(.Q.w[][`used])%1048576};

// ── .fbin / .ibin I/O ───────────────────────────────────────────────────
// -8! prefixes a typed vector with 14 bytes (4 endian+msglen, 4 msglen, type,
// attr, 4 count) then the raw NATIVE-ENDIAN payload — so dropping 14 yields
// exactly the C-array bytes .fbin wants, at C speed. Verified for 6h and 8h.
.vb.i.HDR:14;
.vb.i.raw:{.vb.i.HDR _ -8!x};
.vb.i.CHUNK:20000;                                   / rows per read/write chunk

.vb.i.writeBin:{[path;m;cast]
    if[0=count m; '"vbench: refusing to write an empty matrix to ",path];
    p:hsym`$path;
    @[hdel; p; ::];                                  / truncate (hopen appends)
    h:hopen p;
    h .vb.i.raw "i"$(count m; count first m);
    {[h;c;rows] h .vb.i.raw c raze rows}[h;cast] each .vb.i.CHUNK cut m;
    hclose h;
    path };
.vb.writeFbin:{[path;m] .vb.i.writeBin[path; m; {"e"$x}]};
.vb.writeIbin:{[path;m] .vb.i.writeBin[path; m; {"i"$x}]};

.vb.shape:{[path] first (enlist "i"; enlist 4) 1: read1 (hsym`$path; 0; 8)};

// Chunked so peak memory is one chunk of bytes + the result, not 2x the file.
.vb.i.readBin:{[path;typ;width]
    p:hsym`$path;
    hd:.vb.shape path; npts:hd 0; dim:hd 1;
    res:(); off:8; left:npts;
    while[0<left;
        take:.vb.i.CHUNK & left;
        b:read1 (p; off; take*dim*width);
        res,:dim cut first (enlist typ; enlist width) 1: b;
        off+:take*dim*width;
        left-:take];
    res };
.vb.readFbin:{[path] .vb.i.readBin[path;"e";4]};
.vb.readIbin:{[path] .vb.i.readBin[path;"i";4]};

// ── recall ──────────────────────────────────────────────────────────────
.vb.EPS:1e-6;                                        / float32 tie tolerance

// Tie-aware recall@k for ONE query. gtI/gtD: ground-truth ids + distances,
// best-first, length >= k. cand: the index's returned ids. dsc: 1b when a
// LARGER distance means closer (CS/IP), 0b for L2.
// The admissible set is every GT id whose distance ties the k-th best, not
// just the first k — otherwise ties (duplicate content chunks) cap recall < 1.0.
// NB: `dsc`, not `desc` — `desc` is a q keyword and signals 'nyi as a param.
.vb.recallOne:{[gtI;gtD;cand;k;dsc]
    thr:gtD[k-1];
    ok:gtI where $[dsc; gtD >= thr - .vb.EPS; gtD <= thr + .vb.EPS];
    (count (k sublist cand) inter ok) % k };

// Mean recall@k across a query panel. Iterates over row INDICES with a unary
// projection: an adverb over a >2-arg projection signals 'nyi.
.vb.recall:{[gtI;gtD;cands;k;dsc]
    if[k > count first gtI; '"vbench: recall@",string[k]," needs gtk >= ",string k];
    avg {[gI;gD;c;k;d;i] .vb.recallOne[gI i; gD i; c i; k; d]}[gtI;gtD;cands;k;dsc]
        each til count gtI };

// ── latency / throughput ────────────────────────────────────────────────
.vb.i.pct:{[s;p] s (count[s]-1) & `long$p * count s};   / nearest-rank

// Serial single-query latency: the number that compares against a vector
// DB's client-side p50/p95/p99. Cycles through `queries` (take wraps) so no
// single traversal path dominates; warmup iterations are discarded.
.vb.latency:{[f;queries;iters;warmup]
    if[warmup>0; f each warmup#queries];
    ds:{[f;q] st:.z.p; f q; `long$.z.p-st}[f] each iters#queries;
    s:asc `float$ds%1000000;
    `n`mean`p50`p95`p99`min`max!(
        count s; avg s; .vb.i.pct[s;.5]; .vb.i.pct[s;.95]; .vb.i.pct[s;.99];
        first s; last s) };

// Single-threaded QPS. Reported separately from 1/mean-latency because the
// per-call q overhead differs from a tight loop.
.vb.qps:{[f;queries;reps]
    st:.z.p; do[reps; f each queries]; el:.vb.ms st;
    (reps * count queries) % el % 1000 };

// Multi-threaded QPS via peach. Meaningless without -s N (falls back to each).
.vb.qpsPeach:{[f;queries;reps]
    st:.z.p; do[reps; f peach queries]; el:.vb.ms st;
    (reps * count queries) % el % 1000 };

// ── results ledger (append-only PSV) ────────────────────────────────────
.vb.LEDCOLS:`ts`host`git`label`backend`fixture`rows`dims`metric`topk,
    `hnswM`hnswEfC`efSearch,
    `cagraAlgo`cagraGraph`cagraIntGraph`cagraNlists`cagraPqdim`cagraItopk,
    `cagraNprobes`cagraRefine,
    `buildSec`buildRamMB`gpuMemMB`idxDiskMB,
    `recall1`recall10`recall100,
    `latMeanMs`latP50Ms`latP95Ms`latP99Ms,
    `qpsSerial`qpsPeach`threads`nq`iters,
    `cagraSearchAlgo`cagraSearchWidth;   / appended at the end — results.psv is append-only

.vb.i.fmt:{
    $[101h = type x;              "";                       / (::) — unset cell
      10h  = abs type x;          x;                        / string
      -11h = type x;              string x;                 / symbol
      0h   = type x;              "," sv .vb.i.fmt each x;
      11h  = type x;              "," sv string x;
      null x;                     "";
                                  string x] };

.vb.emit:{[path;d]
    p:hsym`$path;
    fresh:()~key p;
    h:hopen p;
    if[fresh; h ("|" sv string .vb.LEDCOLS),"\n"];
    h ("|" sv .vb.i.fmt each d .vb.LEDCOLS),"\n";
    hclose h;
    .vb.log["ledger += ",path]; };

// Row template — every backend fills the same shape, blanks where N/A, so the
// ledger stays one table across CPU and GPU runs. Values are a GENERAL list of
// (::) so any type can be assigned into a cell (a typed null vector would
// 'type on the first string).
.vb.row:{[] .vb.LEDCOLS!(count .vb.LEDCOLS)#enlist (::)};

// ── fixture loading ─────────────────────────────────────────────────────
// Returns `base`queries`gtIds`gtDists`meta. Ids are row indices into `base`.
.vb.loadFixture:{[dir]
    d:$["/"=last dir; -1_dir; dir];
    need:("base.fbin";"query.fbin";"gt.ibin";"gt.fbin";"meta.json");
    miss:need where {()~key hsym`$x} each d,/:"/",/:need;
    if[0<count miss; '"vbench: fixture ",d," missing: ","," sv miss];
    m:.j.k "\n" sv read0 hsym`$d,"/meta.json";
    .vb.log["fixture ",d,": ",string[`long$m`rows]," x ",string[`long$m`dims],
        " base, ",string[`long$m`queries]," queries, gtk=",string `long$m`gtk];
    .vb.log["query source: ",$[`query_source in key m; m`query_source; "(unrecorded)"]];
    if[0 < m`synthetic_rows;
        -1 "";
        -1 "  *** WARNING: ",string[`long$m`synthetic_rows]," of ",string[`long$m`rows],
           " base vectors are SYNTHETIC (fake-* denseModel). ***";
        -1 "  *** QPS/latency remain meaningful; RECALL DOES NOT — random     ***";
        -1 "  *** high-dimensional vectors have no cluster structure for a    ***";
        -1 "  *** graph index to exploit. Rebuild the fixture with -model     ***";
        -1 "  *** <real-model> before quoting recall to anyone.               ***";
        -1 ""];
    f:`base`queries`gtIds`gtDists`meta!(
        .vb.readFbin d,"/base.fbin";
        .vb.readFbin d,"/query.fbin";
        .vb.readIbin d,"/gt.ibin";
        .vb.readFbin d,"/gt.fbin";
        m);
    // Near-duplicate profile on EVERY run, not just selftest — a query whose
    // true top-1 is a near-twin is trivially easy, and real content corpora are
    // full of boilerplate that produces exactly that. Not an error; it just has
    // to be read alongside the recall figure. Computed from the stored truth, so
    // it works on fixtures built before these fields existed.
    t1:f[`gtDists][;0];
    .vb.log["top-1 cosine: max ",.vb.f[6;max t1]," mean ",.vb.f[6;avg t1],
        "   near-twins (>=0.999): ",string[sum t1>=0.999]," of ",string count t1];
    f };
