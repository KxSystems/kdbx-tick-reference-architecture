// components/batch-ingest/utils/cellparsers.q — cell parsers for nested-list CSV columns
//
// Pure functions, no state: loaded by batch.q (which applies them through .batch.cellParsers,
// table -> column -> parser) and standalone by the unit suite. A component that owns a table
// with nested columns registers one of these, or its own {[cell] ...}, per column through an
// extension file; dual-mode registers floats for the vectors role and tokens for the token
// bags.
//
//   .batch.parse.floats  "1.5 2.5 ..."            -> `real list (float32, what embedders emit)
//                        a non-numeric token becomes 0Ne, "" -> enlist 0Ne
//   .batch.parse.tokens  "id:count id:count ..."  -> `long$id -> `long$count dictionary
//                        tokens without exactly one ":" are dropped; "" -> empty long!long
.batch.parse.floats:{[s] "E"$" " vs s};
.batch.parse.tokens:{[s]
    if[0=count s; :(`long$())!`long$()];
    parts:":" vs/: " " vs s;
    parts:parts where 2=count each parts;
    if[0=count parts; :(`long$())!`long$()];
    ("J"$parts[;0])!"J"$parts[;1]
 };
