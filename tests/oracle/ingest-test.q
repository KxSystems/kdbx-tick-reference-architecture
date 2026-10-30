
// ORACLE COPY of dual-mode-reference-architecture/dual-mode/tests/ingest-test.q — unchanged checks.
// Usage: q tests/oracle/ingest-test.q -ingestPort $INGEST_PORT -procName ingest-test   (EMBED_DIMS from the env)
args:.Q.opt .z.x;

tlsMode:$[0<count getenv`TLS_MODE; "J"$getenv`TLS_MODE; 0];
tlsHost:$[0<count getenv`TLS_HOST; getenv`TLS_HOST; "localhost"];
prefix:$[tlsMode>0; ":tcps://",tlsHost,":"; "::"];

ih:@[hopen; `$prefix,first args`ingestPort; {-2 "Failed to connect to INGEST: ",x; exit 1}];

dims:$[0<count getenv`EMBED_DIMS; "J"$getenv`EMBED_DIMS; 2048];

pass:0; fail:0; total:0;
// `cond` is a NILADIC LAMBDA, evaluated here under protected evaluation.
// Passing an already-evaluated expression (the previous shape) meant a signalling
// assertion aborted the whole script — and an uncaught error in a q script leaves
// the exit code at 0, so `exit $[fail>0;1;0]` never ran and the shell saw success.
// Seen for real: with `content` partitions lacking sourceType the provenance join
// returns no text, and `any (rs`docs) like "acme credit*"` signalled 'type at
// test 7 of 13, silently truncating the run.
chk:{[name;cond]
    total+:1;
    ok:@[{$[100h=type x; x[]; x]}; cond; {[e] -2 "         (assertion errored: ",e,")"; 0b}];
    $[ok; [-1 "  [PASS] ",name; pass+:1]; [-2 "  [FAIL] ",name; fail+:1]];
 };

// one-hot real (8h float32) vector — cast from a bool mask so it's a real
// VECTOR (type 8h), which .api.searchVec requires.
oneHot:{[dims;i] "e"$i=til dims};

base:90000 + `long$.z.t mod 1000;      // unique-ish ids per run
id1:base; id2:base+1;
coll:"ingest_test";
q1:oneHot[dims;0];

m1:`source`content_metadata!(
    "{\"source_id\":\"tdoc\",\"source_name\":\"test.pdf\",\"source_type\":\"text\"}";
    "{\"page_number\":1,\"type\":\"text\"}");
m2:`source`content_metadata!(
    "{\"source_id\":\"tdoc\",\"source_name\":\"test.pdf\",\"source_type\":\"table\"}";
    "{\"page_number\":2,\"type\":\"table\"}");

-1 "\n=== .rag.* contract ===\n";

chk["ping returns pong"; {`pong ~ ih(`.rag.ping;`)}]

chk["createCollection returns index type"; {`hnsw ~ ih(`.rag.createCollection; coll; dims; (); "hnsw"; "CS")}]

chk["createCollection rejects wrong dim"; {(99h=type r) and `error in key r:@[{ih(`.rag.createCollection; coll; dims+1; (); "hnsw"; "CS")}; ::; {`error`msg!("e";x)}]}]

n:ih(`.rag.insert; coll; (id1;id2); (q1; oneHot[dims;1]);
    ("acme credit exposure note"; "risk limits table"); (m1;m2));
chk["insert returns row count 2"; {2 ~ n}]

// ── searchable via .rag.search (INGEST → GW .api.searchVec → content join) ──────
-1 "\n=== .rag.search (exercises GW search + content provenance join) ===\n";

rs:ih(`.rag.search; coll; q1; 20; ());
chk[".rag.search returns the 4-key hit dict"; {(99h=type rs) and `ids`distances`docs`metas ~ key rs}]
chk[".rag.search finds the id1 chunk"; {(99h=type rs) and (string id1) in rs`ids}]
chk[".rag.search doc text preserved"; {(99h=type rs) and any (rs`docs) like "acme credit*"}]
// metas source JSON reconstructs source_id (content.sourceID), source_name
// (content.sourceURI) and source_type (content.chunkType) — covers the mapping.
chk[".rag.search meta source_id = sourceID (tdoc)"; {(99h=type rs) and any (rs`metas)[;`source] like "*\"source_id\":\"tdoc\"*"}]
chk[".rag.search meta source_name = sourceURI (test.pdf)"; {(99h=type rs) and any (rs`metas)[;`source] like "*test.pdf*"}]
chk[".rag.search meta source_type = chunkType (text/table)"; {(99h=type rs) and any (rs`metas)[;`source] like "*\"source_type\":\"t*"}]

// ── content doc rows visible via the blueprint listing (INGEST → GW) ───────────
-1 "\n=== .rag.getDocumentsWithMeta (content sourceType=`doc rows) ===\n";

dw:ih(`.rag.getDocumentsWithMeta; coll);
chk["getDocumentsWithMeta returns rows"; {(98h=type dw) and 0<count dw}]
chk["listed source = sourceURI (test.pdf)"; {(98h=type dw) and any (dw`source) like "test.pdf"}]
chk["listed metadata carries page_number"; {(98h=type dw) and any (dw`metadata) like "*page_number*"}]

// Contract failures must signal before writing data.
err:{[call] @[ {ih x}; call; {x}]};
chk["reject second collection"; {(err (`.rag.createCollection;"other";dims;();"hnsw";"CS")) like "*one collection*"}];
chk["reject unsupported metadata filter"; {(err (`.rag.search;coll;q1;1;enlist `x)) like "*filters are not supported*"}];
chk["reject unknown collection"; {(err (`.rag.search;"unknown";q1;1;())) like "Unknown collection"}];
chk["reject unsupported delete"; {(err (`.rag.deleteDocumentsByMeta;coll;())) like "Document deletion*"}];
chk["reject unequal payload lengths"; {(err (`.rag.insert;coll;(1;2);enlist q1;("a";"b");(m1;m2))) like "*lengths differ*"}];
uid:"123e4567-e89b-12d3-a456-426614174000";
ih (`.rag.insert;coll;enlist uid;enlist q1;enlist "opaque identifier example";enlist m1);
rs:ih (`.rag.search;coll;q1;30;());
chk["opaque UUID survives search"; {uid in rs`ids}];

// ============================================================
-1 "\n=== Summary ===";
-1 "  Total:  ",string total;
-1 "  Passed: ",string pass;
-1 "  Failed: ",string fail;

hclose ih;
exit $[fail>0; 1; 0];
