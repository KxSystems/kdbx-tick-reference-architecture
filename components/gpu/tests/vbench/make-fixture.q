// ════════════════════════════════════════════════════════════════════════
// vbench/make-fixture.q — HDB vectors -> immutable benchmark fixture.
// ════════════════════════════════════════════════════════════════════════
// Builds the ONE artifact every backend measures against, so HNSW and CAGRA
// (and later an external engine) share identical base vectors, identical
// held-out queries and identical exact ground truth:
//
//   <out>/base.fbin   N x D float32, L2-normalized, deduped
//   <out>/query.fbin  Q x D float32, HELD OUT (removed from base)
//   <out>/gt.ibin     Q x gtk int32   exact top-gtk ROW INDICES into base
//   <out>/gt.fbin     Q x gtk float32 exact cosine distances (tie tolerance)
//   <out>/meta.json   provenance + the synthetic-vector warning flag
//
// Expensive (a full exact scan per query), so it is built ONCE per corpus
// slice and reused across every param sweep.
//
// WHY HELD-OUT QUERIES: sampling queries from the corpus leaves the query
// itself as its own #1 neighbour. Every index finds it, so recall@1 pins to
// ~1.0 and stops discriminating — fatal when recall@1 is a stated target.
// These queries are REMOVED from base, so nothing is its own answer.
//
// WHY NORMALIZE HERE: on unit vectors cosine == inner product == dot, so the
// CPU path (metric `CS) and the GPU path (metric `IP) rank identically and
// one ground truth is valid for both. Do it once, here, not per backend.
//
// RUN (NB: -rows, not -n — q itself rejects -n alongside a script file):
//   q components/gpu/tests/vbench/make-fixture.q -hdb app/hdb -out components/gpu/tests/vbench/fixtures/s20k \
//       -rows 0 -nq 500 -gtk 100
//   q components/gpu/tests/vbench/make-fixture.q -hdb $HDB_DIR -out .../s500k \
//       -rows 500000 -nq 1000 -gtk 100 -model nvidia/llama-nemotron-embed-1b-v2
//   / real query panel instead of held-out documents (see "split" below)
//   q components/gpu/tests/vbench/make-fixture.q -hdb $HDB_DIR -out .../s500k-realq \
//       -rows 500000 -queryCsv /tmp/query-vectors.csv -gtk 100
// ════════════════════════════════════════════════════════════════════════

SCRIPTDIR:{d:"/" vs x; $[1=count d; "."; "/" sv -1_d]} string .z.f;
system"l ",SCRIPTDIR,"/lib.q";

HDBDIR:.vb.getC[`hdb;   getenv`HDB_DIR];
OUT   :.vb.getC[`out;   ""];
NBASE :.vb.getI[`rows;  0];                / 0 = every usable row (-n is a q option)
NQ    :.vb.getI[`nq;    500];
GTK   :.vb.getI[`gtk;   100];
MODELS:.vb.getSL[`model; `$()];            / empty = keep every denseModel
DIMS  :.vb.getI[`dims;  0];                / 0 = infer from the data
DEDUP :.vb.getI[`dedup; 1];
GTCH  :.vb.getI[`gtChunk; 64];             / queries per exact-search batch
QDIR  :.vb.getC[`queryDir; ""];            / real query panel (see below)
QCSV  :.vb.getC[`queryCsv; ""];            / CSV panel from components/dual-mode/scripts/embed_query.py
QVECCOL:.vb.getC[`queryVectorCol; "embedding"];

if[0=count OUT;   .vb.die"-out <fixture-dir> is required"];
if[0=count HDBDIR;.vb.die"-hdb <path> (or HDB_DIR) is required"];
if[(0<count QDIR) and 0<count QCSV; .vb.die"use one of -queryDir or -queryCsv, not both"];

// `\l <hdb-dir>` CHANGES the working directory, so relative paths would resolve
// inside the HDB. Absolutize before loading. (Same trap as the hdb-gpu-ext.q fix.)
OUT :$["/"=first OUT; OUT; (.vb.i.sh"pwd"),"/",OUT];
if[0<count QDIR; QDIR:$["/"=first QDIR; QDIR; (.vb.i.sh"pwd"),"/",QDIR]];
if[0<count QCSV; QCSV:$["/"=first QCSV; QCSV; (.vb.i.sh"pwd"),"/",QCSV]];

.vb.openReport[SCRIPTDIR;"fixture"];

.vb.hdr"config";
.vb.show `hdb`out`rows`nq`gtk`model`dedup`querySource!(
    HDBDIR;OUT;NBASE;NQ;GTK;MODELS;DEDUP;
    $[0<count QCSV;QCSV;0<count QDIR;QDIR;"(held-out documents)"]);

// ── read vectors, newest partition first ─────────────────────────────
.vb.hdr"read corpus";
system"l ",HDBDIR;
if[not `vectors in tables`.; .vb.die"vectors not found in ",HDBDIR];
parts:reverse .Q.pv;
if[0=count parts; .vb.die"HDB has no partitions (.Q.pv empty)"];

want:$[NBASE>0; NBASE+$[0<count QDIR or 0<count QCSV;0;NQ]; 0W];
vecs:(); vids:(); mdls:`$();
i:0;
while[(i<count parts) and want > count vecs;
    t:select vectorID, denseModel, denseVector from vectors where date=parts i;
    if[0<count MODELS; t:select from t where denseModel in MODELS];
    if[count t;
        vecs,:"e"$t`denseVector;           / cast per-partition: .ai is float32-only
        vids,:t`vectorID;
        mdls,:t`denseModel];
    i+:1];
.vb.log["read ",string[i]," of ",string[count parts]," partition(s) -> ",
    string[count vecs]," rows"];
if[0=count vecs; .vb.die"no rows matched (check -model / -hdb)"];

// ── clean: dim filter, degenerates, exact duplicates ────────────────────
.vb.hdr"clean";
if[0=DIMS; DIMS:count first vecs];
keep:DIMS = count each vecs;
if[0 < nBadDim:sum not keep; .vb.log["dropped ",string[nBadDim]," wrong-dim rows"]];
vecs:vecs where keep; vids:vids where keep; mdls:mdls where keep;

// Zero-norm / non-finite vectors NaN under normalization and are the classic
// CAGRA build failure ("invalid or duplicated neighbor nodes"). Drop once here
// so base order is identical for every backend.
finite:{all (not null x) and (x > -0w) and x < 0w};
good:(1e-12 < sum each vecs*vecs) and finite each vecs;
if[0 < nDegen:sum not good; .vb.log["dropped ",string[nDegen]," degenerate (zero/NaN) rows"]];
vecs:vecs where good; vids:vids where good; mdls:mdls where good;

// Exact duplicates create distance-0 ties. Tie-aware recall handles them, but
// they also inflate N for no information — drop and record.
nDupe:0;
if[DEDUP;
    g:group vecs;
    ki:asc value first each g;             / `value`: group/each keeps it keyed by vector
    nDupe:(count vecs)-count ki;
    if[0<nDupe; .vb.log["dropped ",string[nDupe]," exact-duplicate vectors"]];
    vecs:vecs ki; vids:vids ki; mdls:mdls ki];

nTot:count vecs;
needRows:$[0<count QDIR or 0<count QCSV;GTK;NQ+GTK];
if[nTot < needRows; .vb.die"only ",string[nTot]," usable rows; need >= ",string needRows];
.vb.log["usable rows: ",string nTot];

// ── normalize (cosine == IP == dot from here on) ────────────────────────
vecs:.ai.flat.normalize vecs;
.vb.log["normalized; norm check (first 3): ",.Q.s1 3#sqrt sum each vecs*vecs];

// ── query set: real panel, or held-out documents ───────────────────────
// TWO valid modes, and they answer different questions:
//
//  (a) held-out DOCUMENT vectors (default). The ann-benchmarks/VectorDBBench
//      convention. Queries share the corpus distribution, so they sit inside
//      the data manifold where the proximity graph is densest — measured
//      recall is therefore the OPTIMISTIC end. Self-consistent and needs no
//      model, which is what makes it the right first measurement and the right
//      basis for an apples-to-apples external comparison.
//
//  (b) a real QUERY panel (-queryCsv, preferred; -queryDir is legacy). The Nemotron embedder is ASYMMETRIC —
//      documents are embedded with "passage: ", questions with "query: " — so
//      real query vectors land in a slightly different region of the space,
//      typically further from every document, where neighbour distances are
//      flatter and a graph index has to work harder. This is the number that
//      predicts production retrieval. Stage it with:
//        uv run python components/dual-mode/scripts/embed_query.py --input-csv components/gpu/tests/queries.csv \
//            --text-column query --output-csv /tmp/query-vectors.csv
//      then pass -queryCsv /tmp/query-vectors.csv. Base is NOT reduced in this mode.
//
// Order matters in mode (a): queries must leave base before ground truth is
// computed, and base must be at its final size, or the stored GT indices are
// wrong.
.vb.hdr"split";
$[0<count QCSV;
    [if[()~key hsym`$QCSV; .vb.die"query CSV not found: ",QCSV];
     hdr:"," vs first read0 hsym`$QCSV;
     if[not `$QVECCOL in `$hdr; .vb.die"query vector column ",QVECCOL," not found in ",QCSV];
     qt:(count hdr#"*";enlist ",") 0: hsym`$QCSV;
     qraw:qt `$QVECCOL;
     if[0=count qraw; .vb.die"query CSV has no rows: ",QCSV];
     bad:where 0=count each qraw;
     if[0<count bad; .vb.die"blank query vector(s) at row(s) ",.Q.s1[1+bad]];
     queries:{`real$"F"$" " vs x} each qraw;
     bad:where DIMS <> count each queries;
     if[0<count bad; .vb.die"query vector(s) at CSV row(s) ",.Q.s1[1+bad]," are not ",string[DIMS],"-dim"];
     queries:.ai.flat.normalize queries;
     QSRC:"embedded-csv:",QCSV,"#",QVECCOL;
     bIdx:til nTot;
     .vb.log["query panel: ",string[count queries]," real query vectors from ",QCSV," column ",QVECCOL]];
  0<count QDIR;
    [qf:asc key hsym`$QDIR;
     qf:qf where qf like "q*.txt";
     if[0=count qf; .vb.die"no q*.txt query vectors in ",QDIR];
     queries:{`real$"F"$" " vs first read0 x} each (hsym`$QDIR,"/"),/:qf;
     bad:where DIMS <> count each queries;
     if[0<count bad; .vb.die"query vector(s) ",.Q.s1[qf bad]," are not ",string[DIMS],"-dim"];
     queries:.ai.flat.normalize queries;    / same normalization as base
     QSRC:"embedded-panel:",QDIR;
     bIdx:til nTot;
     .vb.log["query panel: ",string[count queries]," real query vectors from ",QDIR]];
    [step:1 | nTot div NQ;
     qIdx:NQ sublist step * til NQ;
     if[NQ > count qIdx; .vb.die"could not select ",string[NQ]," evenly-spaced queries"];
     queries:vecs qIdx;
     QSRC:"held-out-documents";
     bIdx:(til nTot) except qIdx]];
if[NBASE>0; bIdx:NBASE sublist bIdx];
base:vecs bIdx; bvids:vids bIdx; bmdls:mdls bIdx;
nBase:count base;
.vb.log["base ",string[nBase]," x ",string[DIMS],"   queries ",string count queries];
if[GTK > nBase; .vb.die"gtk ",string[GTK]," exceeds base rows ",string nBase];

// ── exact ground truth (FLAT is exact — this IS the truth) ─────────────
.vb.hdr"ground truth (exact FLAT scan)";
.vb.log["scanning ",string[nBase]," vectors for each of ",string[count queries]," queries..."];
st:.z.p;
gtI:(); gtD:();
chunks:GTCH cut til count queries;
{[chunks;base;queries;n]
    c:chunks n;
    r:.ai.flat.search[base; queries c; GTK; `CS];
    gtD,::r[;0];
    gtI,::"i"$r[;1];
    if[0 = (n+1) mod 10;
        .vb.log["  ",string[last c+1],"/",string[count queries],"  elapsed ",
            string[`long$.vb.ms[st]%1000],"s"]];
 }[chunks;base;queries] each til count chunks;
gtSec:.vb.ms[st] % 1000;
.vb.log["ground truth done in ",string[`long$gtSec],"s"];
.vb.log["sanity — query 0 top-3 distances: ",.Q.s1 3#first gtD];

// Near-duplicate profile. Recorded in meta.json so it travels WITH the recall
// numbers: a query whose true top-1 is a near-twin is trivially easy, and real
// content corpora are full of boilerplate that produces exactly that. Not an
// error — but recall has to be read in light of it.
top1:gtD[;0];
nearDup:sum top1 >= 0.999;
maxTop1:max top1;
.vb.log["top-1 cosine: max ",.vb.f[6;maxTop1]," mean ",.vb.f[6;avg top1],
    "   near-twins (>=0.999): ",string[nearDup]," of ",string count top1];

// ── write ───────────────────────────────────────────────────────────────
.vb.hdr"write";
system"mkdir -p ",OUT;
.vb.log .vb.writeFbin[OUT,"/base.fbin";  base];
.vb.log .vb.writeFbin[OUT,"/query.fbin"; queries];
.vb.log .vb.writeIbin[OUT,"/gt.ibin";    gtI];
.vb.log .vb.writeFbin[OUT,"/gt.fbin";    gtD];

nSyn:sum bmdls like "fake*";
fmeta:(`name`created`host`git`source_hdb`rows`dims`queries`gtk`metric`normalized,
     `partitions_read`models`synthetic_rows`dropped_wrong_dim`dropped_degenerate,
     `dropped_duplicate`gt_build_sec`gt_method`query_source,
     `max_top1_cosine`mean_top1_cosine`near_twin_queries)!(
    last "/" vs OUT; string .z.p; .vb.HOST; .vb.GIT; HDBDIR;
    nBase; DIMS; count queries; GTK; "CS"; 1b;
    i; string each distinct bmdls; nSyn; nBadDim; nDegen; nDupe;
    gtSec; ".ai.flat.search exact"; QSRC;
    "f"$maxTop1; "f"$avg top1; nearDup);
(hsym `$OUT,"/meta.json") 0: enlist .j.j fmeta;
.vb.log[OUT,"/meta.json"];

// Row->vectorID provenance. Not needed for recall (row indices are the shared
// currency) but required to trace a hit back to a conversation.
// vectorID is a string column in vectors, but tolerate a symbol column too.
(hsym `$OUT,"/base_vectorids.txt") 0: $[11h=type bvids; string bvids; bvids];
.vb.log[OUT,"/base_vectorids.txt"];

.vb.hdr"summary";
.vb.show `rows`dims`queries`gtk`syntheticRows`droppedDupe`droppedDegen`gtSec!(
    nBase; DIMS; count queries; GTK; nSyn; nDupe; nDegen; `long$gtSec);
if[0<nSyn;
    .vb.out"";
    .vb.out"  *** ",string[nSyn]," of ",string[nBase]," base vectors are SYNTHETIC.";
    .vb.out"  *** This fixture is valid for QPS/latency, NOT for quotable recall.";
    .vb.out"  *** Rebuild with -model <real embedding model> for recall numbers."];

.vb.closeReport[];
exit 0
