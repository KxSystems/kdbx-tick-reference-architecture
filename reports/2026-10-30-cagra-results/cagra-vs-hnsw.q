// cagra-vs-hnsw.q — top-k overlap of index cagra0 vs hnsw0 through the GW (.api.searchVec) for the
// SAME query vectors (a sample of corpus vectors per partition). Needs a running stack with gpu attached.
//   q cagra-vs-hnsw.q -gwPort 6213 -hdbPort 6212 -kval 10 -nq 50 [-date 2025.07.01]
args:.Q.opt .z.x; gi:{[k;d] $[k in key args; "J"$first args k; d]};
GWP:gi[`gwPort;6213]; HP:gi[`hdbPort;6212]; K:gi[`kval;10]; NQ:gi[`nq;50];
g:hopen `$"::",string GWP; h:hopen `$"::",string HP;
dates:$[`date in key args; "D"$args`date; h ".Q.pv"];
smp:raze {[h;n;d] h ({[d;n] n sublist select date, vectorID, denseVector from vectors where date=d}; d; n)}[h;NQ] each dates;
run:{[g;K;idx;v] r:g (`.api.searchVec; `vector`index`n!("e"$v; idx; K)); $[1b~r`success; (r`result)`vectorID; '"fail ",string[idx],": ",r`error]};
t:.z.p; hn:run[g;K;`hnsw0] each smp`denseVector; thn:(.z.p-t)%1e6;
t:.z.p; cg:run[g;K;`cagra0] each smp`denseVector; tcg:(.z.p-t)%1e6;
ov:{(count x inter y)%count x}'[hn;cg];
-1 "queries: ",string[count smp],"  k=",string K;
-1 "mean top-",string[K]," vectorID overlap cagra0 vs hnsw0: ",string avg ov;
-1 "top-1 agreement (same first hit): ",string avg (first each hn)~'first each cg;
-1 "cagra0 self-retrieval (query is a corpus vector): ",string avg (smp`vectorID)~'first each cg;
-1 "hnsw0  self-retrieval: ",string avg (smp`vectorID)~'first each hn;
-1 "GW round-trip ms/query (serial, 1 query per call): hnsw0 ",string[thn%count smp],"  cagra0 ",string tcg%count smp;
show select n:count i, overlap:avg o, minOverlap:min o by date from ([] date:smp`date; o:ov);
// -truth 1: exact brute-force cosine top-k over the WHOLE corpus (pulled from the HDB) as the control —
// recall@k of hnsw0 and of cagra0 against the same truth, so a low cagra0 number can be read against HNSW's
if[1=gi[`truth;0];
    C:raze {[h;d] h ({[d] select vectorID, denseVector from vectors where date=d}; d)}[h] each h ".Q.pv";
    M:{x%'sqrt sum each x*x} "e"$C`denseVector; V:C`vectorID;
    tr:{[M;V;K;q] q:"e"$q; q:q%sqrt sum q*q; V K sublist iasc neg M$\:q}[M;V;K] each smp`denseVector;
    rc:{(count x inter y)%count x};
    -1 "brute-force control over ",string[count V]," vectors: recall@",string[K]," hnsw0 ",string[avg rc'[tr;hn]],"  cagra0 ",string avg rc'[tr;cg];
    show select n:count i, hnswRecall:avg rh, cagraRecall:avg rcg by date from ([] date:smp`date; rh:rc'[tr;hn]; rcg:rc'[tr;cg])];
exit 0
