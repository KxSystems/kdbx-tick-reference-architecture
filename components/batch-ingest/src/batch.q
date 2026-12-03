// components/batch-ingest/src/batch.q — bulk loader: CSV/TXT into date-partitioned splayed tables
// Standalone one-shot process — exits after the load completes. Bypasses the tickerplant and
// writes the partition with the shared splay primitives (utils/hdbwrite.q), then the caller
// (batch-load.sh) reloads the running HDBs.
//
// Ownership (writer role `batch). The loader owns every partitioned table no other writer
// claims (the catalog default; .catalog.owners). For a table another role owns (the persisted
// tables: the end-of-day saver; content / vectors with doc-ingest attached) it may write CLOSED
// dates only, as a delegate: a historical backfill or a correction. It is refused, before the
// file is read, on the current day and on any day that is still open (the day's tickerplant log
// or intraday staging exists and the saver has not written its closure record yet); exit code 3.
// The decision is .part.check (core/utils/part.q). It needs TPLOG_DIR / TPLOG_NAME / IDB_DIR
// from the stack environment to see an open day: batch-load.sh composes them. Started bare
// (`q batch.q ...` with no stack environment) only the calendar rule (date >= today) and the
// closure record apply.
//
// The partition is never written in place: the load is built under <HDB_DIR>/stage$/<op>/ and
// renamed in at the end (.hdbw.open / .put / .commit), so a load that fails or is killed leaves
// the live partition exactly as it was. -mode append copies the existing partition into the
// build first; -mode overwrite replaces it. Empty tables for the other partitioned tables are
// filled by the commit (.part.end), not by `.Q.chk`.
//
// Usage: q components/batch-ingest/src/batch.q -file <path> -table <name> -date <YYYY.MM.DD> [opts] -procName BATCH
//   -file      Path to CSV file
//   -table     Target table name (must match a schema in SCHEMA_DIR)
//   -date      Partition date (YYYY.MM.DD)
//   -delimiter Delimiter character (default: comma)
//   -sym       Default sym value if sym column not in source data
//   -hdbDir    HDB directory path
//   -schemaDir Schema directory path
//   -mode      Write mode: append (default) or overwrite
//   -colMap    Column rename mapping: "SrcCol:tgtCol,SrcCol2:tgtCol2"
//   -stream    UNSUPPORTED — rejected at startup (see below); it silently loaded 0 rows
//   -chunkSize Chunked-read threshold/size in bytes (default: 10MB)
// Exit codes: 0 loaded; 1 a bad argument, a bad file or a failed write; 2 -stream; 3 refused by
// table ownership (nothing read, nothing written).

// Bootstrap
.ra.i.core:$[count c:getenv`RA_CORE; c; $[count h:getenv`RA_HOME; h; first system"pwd"],"/core"];
system"l ",.ra.i.core,"/utils/main.q";
system"l ",.ra.path"components/batch-ingest/utils/hdbwrite.q";

.log.info["Initialising batch loader"];

// ── CLI args ────────────────────────────────────────────────────────────

FILE:first CLI_ARGS[`file];
TABLE:`$first CLI_ARGS[`table];
DATE:"D"$first CLI_ARGS[`date];
// Default delimiter.
//
// Was: `first first CLI_ARGS[`delimiter],enlist ","` — the `,enlist ","` fallback
// NEVER applied. Indexing a MISSING key on a .Q.opt dict returns `enlist ""`, not
// (), so the join produced ("";",") and `first first` reduced to `first ""` — which
// is a SPACE, not a comma. So a run without -delimiter split the header on spaces,
// found no match, and treated the entire header as ONE column name: every schema
// column was then backfilled as null/empty and the loader wrote garbage rows while
// reporting "Saved N rows" and exiting 0.
//
// batch-load.sh always passes -delimiter (defaulting to ","), which is why the
// shipped path never hit this — but the direct `q batch.q …` invocation documented
// in this file's own header did.
.batch.i.delim:{[]
    if[not `delimiter in key CLI_ARGS; :","];
    v:first CLI_ARGS[`delimiter];
    $[0=count v; ","; first v]                 / -delimiter with no value -> comma
 };
DELIMITER:.batch.i.delim[];
SYM_VAL:$[`sym in key CLI_ARGS; `$first CLI_ARGS[`sym]; `];
SYM_COL:$[`symCol in key CLI_ARGS; `$first CLI_ARGS[`symCol]; `];
HDB_DIR:hsym `$$[`hdbDir in key CLI_ARGS; first CLI_ARGS[`hdbDir]; getenv`HDB_DIR];
SCHEMA_DIR:$[`schemaDir in key CLI_ARGS; first CLI_ARGS[`schemaDir]; getenv`SCHEMA_DIR];
MODE:$[`mode in key CLI_ARGS; `$first CLI_ARGS[`mode]; `append];
// Optional explicit epoch unit for the *TimeUTC columns (s|ms|us|ns). Unset =>
// auto-detect by magnitude, locked on first use (see .batch.epochToTs).
EPOCH_UNIT:$[`epochUnit in key CLI_ARGS; `$first CLI_ARGS[`epochUnit]; `];
STREAM:`stream in key CLI_ARGS;
// -stream has never worked. The header read further down (`first read0 FILE`)
// opens and buffers from the FIFO before .Q.fs gets to it, so .Q.fs received an
// empty stream and the loader silently wrote ZERO rows — verified against a real
// FIFO: the header came back "" and .Q.fs saw (). srcCols then degenerated to a
// single empty column name. Fail loudly rather than silently loading nothing.
// (No shell script passes -stream, so nothing in the repo regresses.)
if[STREAM;
    .log.fatal["-stream is not supported: the header read consumes the pipe before .Q.fs sees it, so it loads 0 rows. Write the feed to a regular file and use the default chunked path (-chunkSize)."];
    exit 2];

// Column rename mapping: "SrcCol:tgtCol,SrcCol2:tgtCol2" -> list of (src;tgt) symbol pairs
COL_MAP:$[`colMap in key CLI_ARGS;
    {`$":" vs x} each "," vs first CLI_ARGS[`colMap];
    ()
 ];

// Chunk threshold (10MB default, -chunkSize override)
CHUNK_THRESHOLD:$[`chunkSize in key CLI_ARGS; "J"$first CLI_ARGS[`chunkSize]; 10*1024*1024];

// ── Validation ──────────────────────────────────────────────────────────

if[null DATE;
    .log.error["Invalid date format. Use YYYY.MM.DD, got: ",first CLI_ARGS[`date]];
    exit 1
 ];

if[not MODE in `append`overwrite;
    .log.error["Invalid mode '",string[MODE],"'. Must be append or overwrite"];
    exit 1
 ];

if[()~key hsym `$FILE;
    .log.error["File not found: ",FILE];
    exit 1
 ];

// ── Schema loading ──────────────────────────────────────────────────────

.main.loadDir["Schema"; SCHEMA_DIR];
.catalog.checkSchemas[tables`.];

if[not TABLE in tables[];
    .log.error["Table '",string[TABLE],"' not found in schemas. Available: ",", " sv string tables[]];
    exit 1
 ];

SCHEMA:meta TABLE;
schemaCols:exec c from SCHEMA;
schemaTypes:exec t from SCHEMA;

if[not TABLE in .catalog.partitioned;
    .log.error["Table '",string[TABLE],"' is not a partitioned table in the catalog; the loader only writes date partitions"];
    exit 1
 ];

.log.info[("Batch load | table=[%s] date=[%s] cols=[%s] types=[%s]";string TABLE;string DATE;", " sv string schemaCols;schemaTypes)];

// ── Ownership ───────────────────────────────────────────────────────────
// Before the file is read: may the batch role write this table for this date? `owner (a table
// the loader owns: any date) or `delegate (another role's table, a closed date). Anything else
// stops here with exit 3 and nothing touched.
.part.setRole`batch;
.batch.kind:@[.hdbw.check[HDB_DIR;DATE]; TABLE;
    {[e] .log.error["Batch load refused: ",e];
         .log.error[("Table '%s' is owned by the writer role [%s]. The batch loader writes another role's table for CLOSED dates only (a historical backfill or a correction), never for the current day or a day whose end-of-day save has not finished.";
             string TABLE; string .catalog.owner TABLE)];
         exit 3}];
if[.batch.kind~`delegate;
    .log.info[("Table '%s' is owned by [%s]; %s is closed, so this load is written as a delegate (.owner: delegate=1)";
        string TABLE; string .catalog.owner TABLE; string DATE)]];
// The shared sym file exists before the first enumeration (a start that bypassed the launcher)
@[.part.ensureSym; HDB_DIR; {[e] .log.error["Cannot create the HDB sym file under ",(1_string HDB_DIR),": ",e]; exit 1}];
// Builds a dead writer left under <HDB_DIR>/stage$ are removed (every writer sweeps at start;
// a live build, and another host's recent one, are kept: .part.sweep)
@[.part.sweep[;.part.staleMin]; HDB_DIR; {[e] .log.warn["Could not sweep abandoned builds under stage$: ",e]}];

// ── Type mapping ────────────────────────────────────────────────────────

// Map kdb type chars (from meta) to 0: reader format chars.
// Lowercase keys = atomic/simple column types (one value per cell).
//   Added: g → G (guid).
// Uppercase keys = nested list columns (one list per cell), e.g. column of strings.
//   Added: C → * (read as raw char-vector per field, for explicit nested-char schemas).
// Space key = general-list column (meta type for `col:()`), e.g. `message:()` for a
//   column of strings. Also mapped to * so each field is kept as a char vector.
TYPE_MAP:("nsdjihefcbxpztmgC "!"NSDJIHEFCBXPZTMG**");

// Build type string for source columns based on schema
// Source columns not in schema get "*" (read as string, dropped later).
// Epoch columns (.batch.epochCols) are forced to "*" regardless of their
// schema type — they arrive as unix-epoch numbers, not kdb timestamp text,
// so they're read raw and converted by .batch.parseEpochCol.
.batch.buildSrcTypeStr:{[srcCols]
    schemaDict:schemaCols!schemaTypes;
    {$[x in .batch.epochCols; "*"; x in key y; TYPE_MAP y x; "*"]}[;schemaDict] each srcCols
 };

// ── Cell parsers (extension point) ───────────────────────────────────────
// Nested-list columns arrive from a CSV as one string per cell. A component that owns such a
// table registers a per-column parser here (table -> column -> {[cell] ...}) through an
// extension file (-ext), and .batch.processChunk applies it after the schema reorder. The
// dual-mode component registers space-separated float vectors and "id:count" token bags.
.batch.cellParsers:(`symbol$())!();
.batch.i.applyCellParsers:{[data]
    if[not TABLE in key .batch.cellParsers; :data];
    ps:.batch.cellParsers TABLE;
    {[d;c;f] $[(c in cols d) and (0<count d c) and 10h=type first d c; @[d; c; f each]; d]}/[data; key ps; value ps]
 };

// Convenience parsers a component may register (.batch.parse.floats / .batch.parse.tokens):
// pure functions kept in their own file so the unit suite can load them without this process
// (components/batch-ingest/tests/unit/cellparsers-test.q).
system"l ",.ra.path"components/batch-ingest/utils/cellparsers.q";


// ── Epoch (unix time) column parsing ────────────────────────────────────

.batch.epochCols:schemaCols where schemaTypes="p";

// Long vector of unix epochs -> timestamps. Unit thresholds: anything below
// 32e9 is seconds (covers dates to year ~2983), below 32e12 ms, below 32e15
// us, else ns. Nulls propagate.
//
// The unit is decided ONCE PER FILE and cached. It used to be re-derived from
// `max abs v` per call, i.e. per .Q.fsn chunk, so a chunk whose maximum happened
// to be small was scaled differently from its neighbours: verified,
// `epochToTs 0 1000j` on a millisecond feed whose chunk max is a sentinel 1000
// is read as SECONDS — off by 10^6 — leaving one column with two different epoch
// interpretations inside the same partition. -epochUnit overrides detection
// outright for feeds where the magnitude heuristic isn't trustworthy.
.batch.epochUnitMults:`s`ms`us`ns!1000000000 1000000 1000 1j;
.batch.epochMult:0Nj;
if[not null EPOCH_UNIT;
    if[not EPOCH_UNIT in key .batch.epochUnitMults;
        .log.fatal["-epochUnit must be one of s|ms|us|ns, got: ",string EPOCH_UNIT];
        exit 1];
    .batch.epochMult:.batch.epochUnitMults EPOCH_UNIT;
    .log.info[("Epoch unit pinned by -epochUnit %s (x%d ns per unit)";
        string EPOCH_UNIT; .batch.epochMult)]];

// Detect from values that carry information: nulls and 0 are sentinels in this
// feed and must not drive the decision.
.batch.i.detectMult:{[v]
    nz:v where not (null v) or v=0;
    if[0=count nz; :0Nj];
    m:max abs nz;
    $[m<32000000000j; 1000000000j; m<32000000000000j; 1000000j; m<32000000000000000j; 1000j; 1j]
 };

.batch.epochToTs:{[v]
    if[null .batch.epochMult;
        .batch.epochMult:.batch.i.detectMult v;
        if[not null .batch.epochMult;
            .log.info[("Epoch unit locked for this file: x%d ns per unit"; .batch.epochMult)]]];
    // Still unknown (this chunk was all nulls/zeros) — treat as seconds for the
    // arithmetic; every value here nulls out below anyway.
    mult:$[null .batch.epochMult; 1000000000j; .batch.epochMult];
    r:1970.01.01D00:00:00.000000000+v*mult;
    @[r; where (null v) or v=0; :; 0Np]
 };

.batch.parseEpochCol:{[data;c]
    if[not c in cols data; :data];
    col:data c;
    if[0=count col; :data];
    if[not 10h=type first col; :data];           / already typed — no-op
    // Epoch-vs-text discriminator. It used to inspect only the FIRST non-empty
    // cell and accepted '-' as a digit, so `all "2026-04-17" in "-0123456789"` was
    // 1b: an ISO-date column took the epoch path, `"J"$"2026-04-17"` gave 0N, and
    // the WHOLE column silently loaded as 0Np — every `eventTime within (a;b)`
    // predicate then matched nothing, with no error at load. Sampling one cell
    // also mis-handled mixed-format files.
    //
    // Now decided by whether the values actually parse as longs: cast the whole
    // column once and require every non-empty cell to have produced a value.
    // ISO text fails that; digits pass. One vectorised cast, so no per-cell cost.
    j:"J"$col;
    isEpoch:not any (null j) and 0<count each col;
    @[data; c; $[isEpoch; {.batch.epochToTs "J"$x}; {"P"$x}]]
 };

// ── Missing-column backfill ───────────────────────────────────────────────

// Typed null vector of length n for a schema type char (from `meta`). Scalar
// types get their proper typed null (`, 0Nj, 0Np, 0b, ...); list/string/general
// columns (" ", "C", and uppercase nested-list types) get empty-list cells,
// which is what the splayed write + downstream overwrite (enrich-load) expect.
.batch.nullFor:{[tc;n]
    $[tc="s"; n#`;
      tc="j"; n#0Nj;
      tc="i"; n#0Ni;
      tc="h"; n#0Nh;
      tc="e"; n#0Ne;
      tc="f"; n#0Nf;
      tc="b"; n#0b;
      tc="x"; n#0x00;
      tc="p"; n#0Np;
      tc="d"; n#0Nd;
      tc="z"; n#0Nz;
      tc="n"; n#0Nn;
      tc="t"; n#0Nt;
      tc="m"; n#0Nm;
      tc="g"; n#0Ng;
      n#enlist ()]                          / " ", "C", uppercase → empty-list cells
 };

// ── Column mapping helper ───────────────────────────────────────────────

// Apply column rename mapping to a table
// COL_MAP is a list of (srcName;tgtName) symbol pairs
// The -colMap source columns absent from the column list c (empty when every mapping applies)
.batch.colMapMissing:{[c] ((`$()),first each COL_MAP) except c};
.batch.applyColMap:{[data]
    if[0=count COL_MAP; :data];
    c:cols data;
    // B1: an absent source column indexed past the end of c (c?first m = count c) and the amend
    // signalled a bare 'length; name the column(s) and the data's columns instead
    if[count missing:.batch.colMapMissing c;
        '"-colMap source column(s) not in the data: ",(", " sv string missing),"; data columns: ",", " sv string c];
    {[c;m] @[c; c?first m; :; last m]}/[c; COL_MAP] xcol data
 };

// ── Save to HDB ─────────────────────────────────────────────────────────

.batch.totalRows:0;

.batch.partPath:{.hdbw.partDir[HDB_DIR;DATE;TABLE]};

// The build this load writes into (.hdbw.open, set in Main once the extensions are loaded)
.batch.build:(::);

.batch.saveToHDB:{[data]
    // Shared splay-write primitive (.Q.en + upsert) into the build, not the live partition.
    // See utils/hdbwrite.q.
    n:.hdbw.put[.batch.build; data];
    .batch.totalRows+:n;
    .log.info[("Saved %d rows (total: %d)";n;.batch.totalRows)];
 };

// ── Process chunk (transform + save) ────────────────────────────────────

.batch.processChunk:{[data]
    // Restore embedded newlines (BEL placeholders from .batch.mergeQuotedLines)
    data:.batch.restoreNewlines[data];
    // Apply column renaming
    data:.batch.applyColMap[data];
    // Derive sym from an already-mapped column (e.g. source) — takes
    // priority over -sym, since COL_MAP can't rename one source column into
    // two targets (sym AND its original schema column).
    if[not null SYM_COL;
        if[not SYM_COL in cols data;
            .log.error["-symCol '",string[SYM_COL],"' not found among mapped columns"];
            exit 1
        ];
        data:@[data; `sym; :; data SYM_COL]
    ];
    // Add time column if not in source
    if[not `time in cols data;
        data:update time:.z.N from data
    ];
    // Add sym column if not in source
    if[not `sym in cols data;
        if[null SYM_VAL;
            .log.error["Source data has no 'sym' column and no -sym arg provided"];
            exit 1
        ];
        data:update sym:SYM_VAL from data
    ];
    // Backfill any schema columns the source CSV omitted with empty list
    // cells — kdb's general-list cells round-trip through splayed write,
    // and downstream readers (or enrich-load.q) overwrite them later.
    n:count data;
    schemaTypeD:schemaCols!schemaTypes;
    data:{[d;c;n;td] @[d; c; :; .batch.nullFor[td c; n]]}[;;n;schemaTypeD]/[data; schemaCols except cols data];
    // Reorder to match schema, keep only schema columns
    data:schemaCols xcols data;
    data:schemaCols#data;
    // Component-registered cell parsers (vectors, token bags, ...)
    data:.batch.i.applyCellParsers[data];
    // Convert unix-epoch time columns to timestamps
    data:{.batch.parseEpochCol[x;y]}/[data; .batch.epochCols];
    // Save
    .batch.saveToHDB[data];
 };

// ── Quote-aware line merging ────────────────────────────────────────────

.batch.mergeQuotedLines:{[lines]
    if[0=count lines; :((); ())];
    p:(<>)\[1=(sum each lines="\"") mod 2];     / in-quote parity after each line
    g:sums 1b,not -1_p;                          / line starts a record if prev parity even
    recs:{"\007" sv x} each lines value group g;
    $[last p; (-1_recs; lines where g=last g); (recs; ())]
 };

// Carry buffer: trailing lines of an open quoted field at a chunk boundary,
// prepended to the next chunk's lines.
.batch.carryLines:();

// ── Torn-read detection ─────────────────────────────────────────────────

.batch.MAX_CARRY_LINES:10000;
.batch.MAX_CARRY_BYTES:52428800;                 / 50MB
.batch.checkCarry:{[]
    n:count .batch.carryLines;
    if[0=n; :()];
    b:sum count each .batch.carryLines;
    if[(n>.batch.MAX_CARRY_LINES) or b>.batch.MAX_CARRY_BYTES;
        .log.error[("Unbalanced quote: %d line(s) / %d bytes accumulated without closing a quoted field — aborting rather than merging the rest of the file into one record. Check the source CSV for a stray double-quote.";
            n; b)];
        exit 1
    ];
 };

.batch.checkTorn:{[lines;chunkSize]
    if[(1=count lines) and chunkSize<=count first lines;
        .log.error[("Physical line exceeds chunk size (%d bytes) - torn read, aborting. Increase -chunkSize and re-run with -mode overwrite";chunkSize)];
        exit 1
    ];
 };

// .Q.fs is .Q.fsn projected over a fixed internal chunk size (131000 bytes
// today) — derive it so the stream-path tear check tracks the binary.
.batch.fsChunkSize:last value .Q.fs;

// Flush carry left after the final chunk — an unterminated quote at EOF.
// Treated as one record so the data isn't silently dropped.
.batch.flushCarry:{[delim;typeStr;hdrLine]
    if[0=count .batch.carryLines; :()];
    .log.warn["Unterminated quote at EOF - treating trailing lines as one record"];
    data:(typeStr; enlist delim) 0: (enlist hdrLine),enlist "\007" sv .batch.carryLines;
    .batch.carryLines:();
    .batch.processChunk[data];
 };

// Swap the BEL placeholder back to \n in string-cell columns. Typed columns
// can't contain BEL; only general-list columns of char vectors are touched.
.batch.restoreNewlines:{[data]
    strCols:where {(0h=type x) and all 10h=type each x} each flip data;
    {[d;c] @[d; c; {@[x;where x="\007";:;"\n"]} each]}/[data; strCols]
 };

// ── Readers ─────────────────────────────────────────────────────────────

// Read header line and return source column names
.batch.readHeader:{[fp;delim]
    `$delim vs first read0 `$fp
 };

// Full single-pass delimited read (quote-aware: merges multi-line records)
.batch.readFull:{[fp;delim;typeStr]
    .log.info["Reading file (single pass)"];
    mc:.batch.mergeQuotedLines read0 `$fp;
    if[count last mc;
        .log.warn["Unterminated quote at EOF - treating trailing lines as one record"];
        mc[0],:enlist "\007" sv last mc
    ];
    (typeStr; enlist delim) 0: first mc
 };

// Chunked delimited read using .Q.fsn (seekable files).
// Quote-aware: lines left open by a quoted field spanning the chunk boundary
// are carried into the next chunk via .batch.carryLines.
.batch.readChunked:{[fp;delim;typeStr;hdrLine;chunkSize]
    .log.info[("Reading file (chunked, %d byte chunks)";chunkSize)];
    .batch.chunkNum:0;
    .batch.carryLines:();
    .Q.fsn[
        {[delim;typeStr;hdrLine;chunkSize;lines]
            // Abort on a torn physical line (chunk contained no newline)
            .batch.checkTorn[lines;chunkSize];
            // First chunk: first line is the header, skip it
            if[0=.batch.chunkNum; lines:1_lines];
            .batch.chunkNum+:1;
            // Prepend any open record from the previous chunk, merge multi-line records
            mc:.batch.mergeQuotedLines .batch.carryLines,lines;
            .batch.carryLines:last mc;
            .batch.checkCarry[];
            if[0=count first mc; :()];
            // Prepend header so 0: can parse columns
            data:(typeStr; enlist delim) 0: (enlist hdrLine),first mc;
            .log.info[("Chunk %d: %d rows";.batch.chunkNum;count data)];
            .batch.processChunk[data];
        }[delim;typeStr;hdrLine;chunkSize];
        `$fp;
        chunkSize
    ];
    .batch.flushCarry[delim;typeStr;hdrLine];
 };

// Chunked sequential read using .Q.fs (for FIFO pipes / non-seekable streams)
.batch.readStream:{[fp;delim;typeStr;hdrLine]
    .log.info["Reading file (streaming / sequential)"];
    .batch.chunkNum:0;
    .batch.carryLines:();
    .Q.fs[
        {[delim;typeStr;hdrLine;lines]
            .batch.checkTorn[lines;.batch.fsChunkSize];
            if[0=.batch.chunkNum; lines:1_lines];
            .batch.chunkNum+:1;
            mc:.batch.mergeQuotedLines .batch.carryLines,lines;
            .batch.carryLines:last mc;
            .batch.checkCarry[];
            if[0=count first mc; :()];
            data:(typeStr; enlist delim) 0: (enlist hdrLine),first mc;
            .batch.processChunk[data];
        }[delim;typeStr;hdrLine];
        `$fp
    ];
    .batch.flushCarry[delim;typeStr;hdrLine];
 };

// ── Extension point ──────────────────────────────────────────────────────
// Components register .batch.cellParsers here (RA_EXT_BATCH / -ext) before the load runs.
.ra.extend[];

// ── Main ────────────────────────────────────────────────────────────────

.log.info[("Batch load starting | file=[%s] table=[%s] date=[%s] mode=[%s]";
    FILE; string TABLE; string DATE; string MODE)];

// Open the build. Nothing is cleared: -mode overwrite starts from an empty build that replaces
// the live table at the commit; -mode append starts from a copy of the live table when there
// is a real one (a stub, or no table, starts empty). The live partition is not touched until
// the commit's rename, so every `exit` below leaves it as it was (the abandoned build is
// removed by the next writer's sweep).
.batch.build:@[{.hdbw.open[HDB_DIR;DATE;TABLE;x]}; MODE;
    {[e] .log.error["Cannot start the load: ",e]; exit $[e like "ownership*"; 3; 1]}];
.log.info[("Building aside in %s (%s%s)"; 1_string .batch.build`staged; string MODE;
    $[(MODE=`append) and not ()~key .batch.build`dir; ", on a copy of the existing partition"; ""])];

fileSize:hcount `$FILE;
.log.info[("File size: %d bytes (%d MB)";fileSize;`long$fileSize%1024*1024)];

.batch.HDR_BYTES:65536;
hdrLine:first read0 (hsym `$FILE; 0; .batch.HDR_BYTES);
if[0=count hdrLine;
    .log.fatal[("Could not read a header line from %s within the first %d bytes";
        FILE; .batch.HDR_BYTES)];
    exit 1];
srcCols:`$DELIMITER vs hdrLine;

// Delimiter sanity check. A single "column" whose name still contains a common
// separator means DELIMITER doesn't match the file — the failure mode is silent
// (every schema column gets backfilled null/empty and the load reports success),
// so surface it rather than writing garbage.
if[(1=count srcCols) and 1<count schemaCols;
    hdr1:string first srcCols;
    if[any hdr1 in ",;|\t";
        .log.error[("Header parsed as ONE column using delimiter '%s': %s";
            enlist DELIMITER; hdr1)];
        .log.error["The file appears to use a different delimiter — pass -delimiter explicitly. Refusing to load (every schema column would be backfilled empty)."];
        exit 1]];

// Apply column mapping to header names for type lookup
mappedCols:srcCols;
if[count COL_MAP;
    // B1: a -colMap source column the file does not have stops the load here, naming it and
    // listing the file's columns (the chunk loop would otherwise die on the same check later)
    if[count missing:.batch.colMapMissing srcCols;
        .log.error["-colMap source column(s) not in the file: ",(", " sv string missing),"; file columns: ",", " sv string srcCols];
        exit 1];
    mapDict:(first each COL_MAP)!(last each COL_MAP);
    mappedCols:{$[x in key y; y x; x]}[;mapDict] each srcCols;
 ];

srcTypeStr:.batch.buildSrcTypeStr[mappedCols];
.log.info[("Source columns: [%s] -> types: [%s]";", " sv string srcCols;srcTypeStr)];

$[STREAM;
    // Sequential read for FIFO pipes
    .batch.readStream[FILE;DELIMITER;srcTypeStr;hdrLine];
  fileSize>=CHUNK_THRESHOLD;
    // Chunked read for large files
    .batch.readChunked[FILE;DELIMITER;srcTypeStr;hdrLine;CHUNK_THRESHOLD];
  // else: single pass
    [
        data:.batch.readFull[FILE;DELIMITER;srcTypeStr];
        .batch.processChunk[data];
    ]
 ];

// Post-load, still in the build: set .d, sort by sym on disk, apply the parted attribute on
// sym. p# matches the realtime EOD path (.Q.hdpf) so the on-disk attribute is consistent
// regardless of which writer produced the partition. xasc on a splay path sorts it on disk
// (sets s# on the sort col); it is then overwritten with p# — a sorted column trivially
// satisfies the parted invariant and p# is what HDB lookups expect.
// Then the commit (.part.end): ownership checked again, the .owner marker written, the table
// renamed into place (the whole date in one rename when the date is new), and every partition
// given an empty table for whatever it lacks (what `.Q.chk` did, without writing in place).
res:@[.hdbw.commit[.batch.build]; schemaCols;
    {[e] .log.error["Batch load FAILED at the commit - the live partition is unchanged: ",e]; exit $[e like "ownership*"; 3; 1]}];
if[TABLE in res`skipped;
    .log.error[("The commit left %s/%s alone (it was written by a delegate and this load did not force it); nothing was published"; string DATE; string TABLE)];
    exit 1];
$[TABLE in res`committed;
    .log.info[("Committed %s/%s as %s: sorted by sym, p# on sym, .owner written, stubs filled"; string DATE; string TABLE; string .batch.kind)];
    .log.warn["No rows were read: nothing was published"]];

.log.info[("Batch load complete | table=[%s] date=[%s] rows=[%d]";string TABLE;string DATE;.batch.totalRows)];
exit 0;
