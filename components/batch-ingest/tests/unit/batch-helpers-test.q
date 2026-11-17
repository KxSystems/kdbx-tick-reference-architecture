// components/batch-ingest/tests/unit/batch-helpers-test.q — the pure helpers of src/batch.q,
// loaded BY DEFINITION (.ut.loadDefs) because batch.q is a one-shot process that parses its
// CLI, loads main.q and runs the load at file level: delimiter parsing, the schema -> 0: type
// string, cell-parser application, epoch unit detection and locking, epoch column parsing,
// typed-null backfill, column renaming, quote-aware line merging and newline restoration.
// Run through: q tests/unit/run-unit.q -suite batch-helpers -q
LOGS:(); .log.info:{[x] LOGS,:enlist x}; .log.warn:{[x] LOGS,:enlist x}; .log.error:{[x] LOGS,:enlist x}; .log.fatal:{[x] LOGS,:enlist x};
// globals batch.q derives from the schema and the CLI before the helpers are defined
schemaCols:`time`sym`price`eventTime`note; schemaTypes:"nsfp ";
CLI_ARGS:()!(); TABLE:`vectors; COL_MAP:();
.ut.loadDefs["components/batch-ingest/src/batch.q";
    `.batch.i.delim`TYPE_MAP`.batch.buildSrcTypeStr`.batch.cellParsers`.batch.i.applyCellParsers`.batch.epochCols`.batch.epochUnitMults`.batch.epochMult,
    `.batch.i.detectMult`.batch.epochToTs`.batch.parseEpochCol`.batch.nullFor`.batch.colMapMissing`.batch.applyColMap`.batch.mergeQuotedLines`.batch.restoreNewlines];

.ut.feature ".batch.i.delim";
.ut.match["no -delimiter -> comma (the documented direct-invocation default)"; {CLI_ARGS::()!(); .batch.i.delim[]}; ","];
.ut.match["-delimiter | -> |"; {CLI_ARGS::(enlist `delimiter)!enlist enlist "|"; .batch.i.delim[]}; "|"];
.ut.match["-delimiter with no value -> comma"; {CLI_ARGS::(enlist `delimiter)!enlist enlist ""; .batch.i.delim[]}; ","];
.ut.match["only the first character counts"; {CLI_ARGS::(enlist `delimiter)!enlist enlist ";x"; r:.batch.i.delim[]; CLI_ARGS::()!(); r}; ";"];

.ut.feature "TYPE_MAP and .batch.buildSrcTypeStr";
.ut.match["scalar type chars map to their 0: upper-case letters"; {TYPE_MAP "nsdjihefcbxpztmg"}; "NSDJIHEFCBXPZTMG"];
.ut.match["nested-char (C) and general-list (space) columns are read raw"; {TYPE_MAP "C "}; "**"];
.ut.match["epoch columns are schema timestamps"; {.batch.epochCols}; enlist `eventTime];
.ut.match["schema columns get their type, epoch columns and unknown columns are read raw"; {.batch.buildSrcTypeStr `time`sym`price`eventTime`note`extra}; "NSF***"];
.ut.match["source order is preserved"; {.batch.buildSrcTypeStr `price`time}; "FN"];
.ut.eq["no source columns -> empty type string"; {count .batch.buildSrcTypeStr `$()}; 0];

.ut.feature ".batch.i.applyCellParsers";
.batch.cellParsers[`vectors]:(enlist `denseVector)!enlist {"E"$" " vs x};
raw:([] vectorID:("a";"b"); denseVector:("1 2";"3 4"); tokens:("1:1";"2:2"));
.ut.match["registered columns are parsed cell by cell"; {(.batch.i.applyCellParsers raw)`denseVector}; (1 2e;3 4e)];
.ut.match["unregistered columns are untouched"; {(.batch.i.applyCellParsers raw)`tokens}; ("1:1";"2:2")];
.ut.match["a table without parsers is returned as is"; {TABLE::`trade; r:.batch.i.applyCellParsers raw; TABLE::`vectors; r}; raw];
.ut.match["a registered column absent from the data is skipped"; {.batch.i.applyCellParsers ([] vectorID:enlist "a")}; ([] vectorID:enlist "a")];
.ut.match["an already-parsed column (first cell not a string) is left alone"; {(.batch.i.applyCellParsers ([] denseVector:(1 2e;3 4e)))`denseVector}; (1 2e;3 4e)];
.ut.match["an empty table is returned as is"; {.batch.i.applyCellParsers 0#raw}; 0#raw];

.ut.feature ".batch.i.detectMult (epoch unit by magnitude)";
.ut.match["unit multipliers"; {.batch.epochUnitMults}; `s`ms`us`ns!1000000000 1000000 1000 1j];
.ut.match["seconds"; {.batch.i.detectMult enlist 1700000000j}; 1000000000j];
.ut.match["milliseconds"; {.batch.i.detectMult enlist 1700000000000j}; 1000000j];
.ut.match["microseconds"; {.batch.i.detectMult enlist 1700000000000000j}; 1000j];
.ut.match["nanoseconds"; {.batch.i.detectMult enlist 1700000000000000000j}; 1j];
.ut.match["the thresholds: 32e9 is the first millisecond value"; {.batch.i.detectMult each (enlist 31999999999j; enlist 32000000000j)}; 1000000000 1000000j];
.ut.match["nulls and zeros do not drive the decision"; {.batch.i.detectMult 0N 0 1700000000j}; 1000000000j];
.ut.match["only nulls and zeros -> unknown"; {.batch.i.detectMult 0N 0 0j}; 0Nj];
.ut.match["the maximum decides"; {.batch.i.detectMult 1000 1700000000000j}; 1000000j];

.ut.feature ".batch.epochToTs (unit locked per file)";
.batch.epochMult:0Nj;
.ut.match["seconds -> timestamps; the unit is locked on first use"; {r:.batch.epochToTs 1700000000 1700000001j; (r; .batch.epochMult)}; (2023.11.14D22:13:20 2023.11.14D22:13:21; 1000000000j)];
.ut.match["nulls and zeros become null timestamps"; {.batch.epochToTs 0N 0 1700000000j}; (0Np;0Np;2023.11.14D22:13:20)];
.ut.match["a later chunk with a small maximum uses the LOCKED unit (the per-chunk bug this fixed)"; {.batch.epochToTs 0 1000j}; (0Np; 1970.01.01D00:16:40)];
.ut.match["an all-null chunk before any lock leaves the unit unknown"; {.batch.epochMult::0Nj; r:.batch.epochToTs 0N 0j; (r; .batch.epochMult)}; ((0Np;0Np); 0Nj)];
.ut.match["a pinned unit (-epochUnit ms) is used as is"; {.batch.epochMult::.batch.epochUnitMults`ms; .batch.epochToTs enlist 1700000000000j}; enlist 2023.11.14D22:13:20];
.batch.epochMult:0Nj;

.ut.feature ".batch.parseEpochCol";
.ut.match["a column of digit strings is an epoch column"; {.batch.epochMult::0Nj; (.batch.parseEpochCol[([] eventTime:("1700000000";"1700000060")); `eventTime])`eventTime}; 2023.11.14D22:13:20 2023.11.14D22:14:20];
.ut.match["a column of timestamp text takes the literal path (not the epoch path)"; {.batch.epochMult::0Nj; (.batch.parseEpochCol[([] eventTime:("2026.04.17D09:00:00.000000000";"2026.04.17D10:00:00.000000000")); `eventTime])`eventTime}; 2026.04.17D09:00 2026.04.17D10:00];
.ut.match["ISO-style text is NOT mistaken for epochs (the '-' digit bug): it takes the literal path and parses"; {.batch.epochMult::0Nj; (.batch.parseEpochCol[([] eventTime:enlist "2026-04-17"); `eventTime])`eventTime}; enlist 2026.04.17D00:00:00.000000000];
.ut.match["empty cells are allowed in an epoch column"; {.batch.epochMult::0Nj; (.batch.parseEpochCol[([] eventTime:("1700000000";"")); `eventTime])`eventTime}; (2023.11.14D22:13:20;0Np)];
.ut.match["a column absent from the data is a no-op"; {.batch.parseEpochCol[([] a:1 2); `eventTime]}; ([] a:1 2)];
.ut.match["an already-typed column is a no-op"; {.batch.parseEpochCol[([] eventTime:2#2026.01.01D09:00); `eventTime]}; ([] eventTime:2#2026.01.01D09:00)];
.ut.match["an empty table is a no-op"; {.batch.parseEpochCol[([] eventTime:()); `eventTime]}; ([] eventTime:())];
.batch.epochMult:0Nj;

.ut.feature ".batch.nullFor (missing-column backfill)";
.ut.match["symbol"; {.batch.nullFor["s";2]}; ``];
.ut.match["long / int / short"; {.batch.nullFor[;2] each "jih"}; (0N 0N;0N 0Ni;0N 0Nh)];
.ut.match["real / float"; {.batch.nullFor[;1] each "ef"}; (enlist 0Ne;enlist 0Nf)];
.ut.match["boolean is 0b, byte is 0x00"; {.batch.nullFor[;2] each "bx"}; (00b;0x0000)];
.ut.match["temporal"; {.batch.nullFor[;1] each "pdzntmg"}; (enlist 0Np;enlist 0Nd;enlist 0Nz;enlist 0Nn;enlist 0Nt;enlist 0Nm;enlist 0Ng)];
.ut.match["string / nested / general columns get empty-list cells"; {.batch.nullFor[;2] each "C F"}; 3#enlist 2#enlist ()];
.ut.match["n=0 -> empty typed list"; {.batch.nullFor["f";0]}; `float$()];

.ut.feature ".batch.applyColMap";
t:([] Src:`A`B; Px:1 2f; qty:3 4);
.ut.match["no mapping -> unchanged"; {COL_MAP::(); .batch.applyColMap t}; t];
.ut.match["renames each (src;tgt) pair, other columns kept"; {COL_MAP::((`Src;`sym);(`Px;`price)); r:.batch.applyColMap t; COL_MAP::(); cols r}; `sym`price`qty];
.ut.match["values move with their columns"; {COL_MAP::((`Src;`sym);(`Px;`price)); r:.batch.applyColMap t; COL_MAP::(); r`price}; 1 2f];
// B1 (fixed): a mapping whose source column is absent indexed past the end of the column list
// (`c?first m` = count c) and the amend signalled a bare 'length. The loader now stops with an
// error that names the column(s) and lists the data's columns; batch.q applies the same check
// (.batch.colMapMissing) to the file header before the first chunk is read.
.ut.err["a mapping for a missing source column is reported, naming it and listing the data's columns (B1)"; {COL_MAP::enlist (`Nope;`x); r:@[.batch.applyColMap; t; {COL_MAP::(); 'x}]; COL_MAP::(); r}; "-colMap source column(s) not in the data: Nope; data columns: Src, Px, qty"];
.ut.err["(B1) every missing source column is named, in -colMap order; the present one is not"; {COL_MAP::((`Nope;`x);(`Src;`sym);(`Also;`y)); r:@[.batch.applyColMap; t; {COL_MAP::(); 'x}]; COL_MAP::(); r}; "-colMap source column(s) not in the data: Nope, Also; data columns: *"];
.ut.match["(B1) colMapMissing: the absent sources, empty when every mapping applies"; {COL_MAP::((`Nope;`x);(`Src;`sym)); r:(.batch.colMapMissing cols t; .batch.colMapMissing `Nope`Src`Px); COL_MAP::(); r}; (enlist `Nope; `symbol$())];
.ut.match["(B1) colMapMissing with no mapping is empty"; {COL_MAP::(); .batch.colMapMissing cols t}; `symbol$()];
.ut.true["(B1) batch.q checks the file header with colMapMissing and exits 1 naming the file's columns"; {ls:read0 hsym `$.ut.home,"/components/batch-ingest/src/batch.q"; i:first where ls like "*missing:.batch.colMapMissing srcCols*"; (not null i) and any (ls i+1+til 3) like "*exit 1*"}];

.ut.feature ".batch.mergeQuotedLines (quote-aware record merging)";
.ut.match["no quotes: one record per line, nothing carried"; {.batch.mergeQuotedLines ("a,b";"c,d")}; (("a,b";"c,d"); ())];
.ut.match["a quoted field spanning lines is joined with the BEL placeholder"; {.batch.mergeQuotedLines ("a,\"line one";"line two\",b";"c,d")}; (("a,\"line one\007line two\",b";"c,d"); ())];
.ut.match["an open quote at the end is carried, not emitted"; {.batch.mergeQuotedLines ("a,b";"c,\"open";"still open")}; ((enlist "a,b"); ("c,\"open";"still open"))];
.ut.match["balanced quotes on one line stay one record"; {.batch.mergeQuotedLines enlist "a,\"x\",b"}; ((enlist "a,\"x\",b"); ())];
.ut.match["empty input"; {.batch.mergeQuotedLines ()}; ((); ())];
.ut.match["a three-line quoted field"; {first .batch.mergeQuotedLines ("\"l1";"l2";"l3\"")}; enlist "\"l1\007l2\007l3\""];

.ut.feature ".batch.restoreNewlines";
.ut.match["BEL placeholders in string cells become newlines"; {(.batch.restoreNewlines ([] note:("a\007b";"cc"); n:1 2))`note}; ("a\nb";"cc")];
.ut.match["typed columns are untouched"; {(.batch.restoreNewlines ([] note:("a\007b";"cc"); n:1 2))`n}; 1 2];
.ut.match["a column with a one-char cell is a general list of non-strings and is left alone (CSV cells are always strings)"; {(.batch.restoreNewlines ([] note:("a\007b";"c")))`note}; ("a\007b";"c")];
.ut.match["a general column that is not all strings is untouched"; {(.batch.restoreNewlines ([] mixed:(1 2;"a\007b")))`mixed}; (1 2;"a\007b")];
.ut.match["no string columns -> unchanged"; {.batch.restoreNewlines ([] a:1 2; b:`x`y)}; ([] a:1 2; b:`x`y)];
