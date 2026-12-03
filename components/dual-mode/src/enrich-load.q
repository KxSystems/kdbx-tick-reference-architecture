// components/dual-mode/src/enrich-load.q — load an embedder output into the HDB
//
// Reads the vectors CSV written by scripts/embed_text.py (vectorID, denseVector, denseModel,
// tokens, tokenModel) and its sibling <file>.map.csv (sourceID, recordID, vectorID), writes the
// vectors role partition for the date, then backfills the content role's vectorID association
// column positionally — refusing if the content partition changed meanwhile.
//
// Ownership (writer role `batch). Without doc-ingest the content and vectors role tables are
// the batch role's own (the catalog default) and any date may be loaded. With doc-ingest
// attached they belong to the `ingest role: this loader then writes CLOSED dates only, as a
// delegate, and is refused (exit 3, nothing written) on the current day or any open day —
// .part.check, core/utils/part.q. Both tables are checked before either is written.
//   vectors            built aside and renamed in (.hdbw.write): a failed or killed load leaves
//                      the live partition as it was
//   content/vectorID   written IN PLACE, after the ownership check and the re-read guard below.
//                      The nested column is two files (vectorID and vectorID#) and cannot be
//                      replaced by one rename, so this write still needs "no concurrent writer
//                      of that content partition"; the re-read guard catches one that got in
//                      before the write, not one that lands during it.
// Empty tables for the other partitioned tables: .hdbw.fill (stubs built aside), not `.Q.chk`.
//
// q components/dual-mode/src/enrich-load.q -file <vectors.csv> -date YYYY.MM.DD [-mode append|overwrite]
//     [-hdbDir D] [-schemaDir D] -procName ENRICH_LOAD
.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";
system"l ",.ra.path"components/batch-ingest/utils/hdbwrite.q";

.log.info["Initialising enrich loader"];

FILE     :first CLI_ARGS[`file];
DATE     :"D"$first CLI_ARGS[`date];
HDB_DIR  :hsym `$$[`hdbDir    in key CLI_ARGS; first CLI_ARGS[`hdbDir];    getenv `HDB_DIR];
SCHEMA_D :       $[`schemaDir in key CLI_ARGS; first CLI_ARGS[`schemaDir]; getenv `SCHEMA_DIR];
MODE     :       $[`mode      in key CLI_ARGS; `$first CLI_ARGS[`mode];    `append];

if[null DATE; .log.error["Invalid date: ",first CLI_ARGS[`date]]; exit 1];
if[()~key hsym `$FILE; .log.error["Embed file not found: ",FILE]; exit 1];
if[not MODE in `append`overwrite; .log.error["mode must be append|overwrite"]; exit 1];

.main.loadDir["Schema"; SCHEMA_D];
.catalog.checkSchemas[tables`.];
VEC_T:.catalog.roles`vectors; CONTENT_T:.catalog.roles`content;
if[any null (VEC_T;CONTENT_T); .log.error["catalog roles content/vectors are not set (dual-mode catalog-ext.q not loaded)"]; exit 1];

// ── Ownership: both writes are checked before anything is read or written ──
.part.setRole`batch;
.enrich.refuse:{[t;e]
    .log.error["enrich-load refused: ",e];
    .log.error[("Table '%s' is owned by the writer role [%s]. The embedding loader writes another role's table for CLOSED dates only, never for the current day or a day that is still open. Nothing was written.";
        string t; string .catalog.owner t)];
    exit 3};
.enrich.kind:@[.hdbw.check[HDB_DIR;DATE]; VEC_T; .enrich.refuse[VEC_T]];
// the content column is only written when the content partition exists (see the backfill below)
if[not ()~key .hdbw.partDir[HDB_DIR;DATE;CONTENT_T];
    @[.hdbw.check[HDB_DIR;DATE]; CONTENT_T; .enrich.refuse[CONTENT_T]]];
@[.part.ensureSym; HDB_DIR; {[e] .log.error["Cannot create the HDB sym file under ",(1_string HDB_DIR),": ",e]; exit 1}];
// Builds a dead writer left under <HDB_DIR>/stage$ are removed (every writer sweeps at start;
// a live build, and another host's recent one, are kept: .part.sweep)
@[.part.sweep[;.part.staleMin]; HDB_DIR; {[e] .log.warn["Could not sweep abandoned builds under stage$: ",e]}];

MAPFILE:(-4_FILE),".map.csv";
if[()~key hsym `$MAPFILE; .log.error["Map file not found: ",MAPFILE]; exit 1];

// "id:count id:count ..." -> `long$tokenID -> `long$count; malformed pairs dropped
.enrich.parseTokens:{[s]
    if[0=count s; :(`long$())!`long$()];
    parts:":" vs/: " " vs s;
    parts:parts where 2=count each parts;
    if[0=count parts; :(`long$())!`long$()];
    ("J"$parts[;0])!"J"$parts[;1]
 };

vec:("**S*S";enlist ",") 0: hsym `$FILE;
if[0=count vec; .log.warn["empty vectors file; nothing to do"]; exit 0];
vec:update denseVector:{"E"$" " vs x} each denseVector, tokens:.enrich.parseTokens each tokens from vec;
.log.info[("read %d vector rows"; count vec)];

// ── vectors partition: one row per distinct vectorID ──────────────────────
cv:0!select first denseVector, first denseModel, first tokens, first tokenModel by vectorID from vec;
cv:update time:.z.N, sym:`embed from cv;
cv:`time`sym`vectorID`denseVector`denseModel`tokens`tokenModel xcols cv;

cvPath:.hdbw.partDir[HDB_DIR;DATE;VEC_T];
// Shared splay-write (.Q.en + upsert, then .d / `sym xasc / `p#) — the same layout as the
// realtime EOD and the batch loader so every on-disk sym column carries the same attribute —
// built aside and renamed in. -mode overwrite replaces the live partition at the commit;
// -mode append commits a copy of it plus these rows. Nothing is cleared up front.
@[{.hdbw.write[HDB_DIR;DATE;VEC_T;x;cols x;MODE]}; cv;
    {[e] .log.error["vectors write FAILED - the live vectors partition is unchanged: ",e]; exit $[e like "ownership*"; 3; 1]}];
.log.info[("wrote vectors: %d rows -> %s (%s, as %s; sym sorted, p# applied)"; count cv; string cvPath; string MODE; string .enrich.kind)];

// ── content.vectorID association backfill ─────────────────────────────────
cPath:` sv HDB_DIR,(`$string DATE),CONTENT_T;
if[()~key cPath;
    .log.warn[("content partition missing for %s; skipping vectorID backfill"; string DATE)];
    .hdbw.fill HDB_DIR;
    .log.info["enrich-load complete (no content backfill)"];
    exit 0
 ];
// A stub (the empty table another writer's fill left for this date) has no rows to associate
if[.part.isStub[HDB_DIR;DATE;CONTENT_T];
    .log.warn[("content partition for %s is an empty stub; skipping vectorID backfill"; string DATE)];
    .hdbw.fill HDB_DIR;
    .log.info["enrich-load complete (no content backfill)"];
    exit 0
 ];
// Ownership of the content table for this date, checked again at the write (the partition may
// have appeared after the check at start-up)
@[.hdbw.check[HDB_DIR;DATE]; CONTENT_T; .enrich.refuse[CONTENT_T]];

map:("***";enlist ",") 0: hsym `$MAPFILE;
.log.info[("read %d (sourceID,recordID,vectorID) map rows"; count map)];
// distinct: the same (sourceID,recordID) may carry two records, so a pair can repeat
mapping:select distinct vectorID by sourceID,recordID from map;
.log.info[("(sourceID,recordID)->vectorIDs mapping size: %d"; count mapping)];

sourceIDs:get ` sv cPath,`sourceID;
recordIDs:get ` sv cPath,`recordID;
.log.info[("content partition has %d rows"; count recordIDs)];
ck:([] sourceID:sourceIDs; recordID:recordIDs);
newVID:{$[0h=type x; x; y]}[;()] each (mapping ck)`vectorID;

// The key columns above are a SNAPSHOT and the rewrite is POSITIONAL: a concurrent writer
// (e.g. a document-ingest listener appending and re-sorting today's partition) between the
// read and this write would leave vectorID short or misaligned without any error. Re-read and
// compare before committing.
curS:get ` sv cPath,`sourceID;
curR:get ` sv cPath,`recordID;
if[not (curS~sourceIDs) and curR~recordIDs;
    .log.error[("content/%s changed while enrich was building the mapping (%d rows at read, %d now, or re-sorted) — refusing to write a positional vectorID column. Re-run with no concurrent writers.";
        string DATE; count recordIDs; count curR)];
    exit 1];

// vectorID cells are lists of strings (no sym enumeration — chunk ids stay out of the sym file)
(` sv cPath,`vectorID) set newVID;
.log.info[("rewrote %s/%s/vectorID (%d cells, %d non-empty)"; string CONTENT_T; string DATE; count newVID; sum 0<count each newVID)];

.hdbw.fill HDB_DIR;
.log.info["enrich-load complete"];
exit 0;
