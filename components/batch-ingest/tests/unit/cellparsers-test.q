// components/batch-ingest/tests/unit/cellparsers-test.q — .batch.parse.floats / .batch.parse.tokens
// Pure functions from components/batch-ingest/utils/cellparsers.q; no stack, no main.q.
// Run through: q tests/unit/run-unit.q -suite cellparsers -q
home:$[count h:getenv`RA_HOME; h; first system"pwd"];
system"l ",home,"/components/batch-ingest/utils/cellparsers.q";

.ut.feature ".batch.parse.floats";
.ut.match["space-separated floats -> real vector"; {.batch.parse.floats "1.5 2.5 -3"}; 1.5 2.5 -3e];
.ut.type["result is a real (float32) vector, type 8h"; {.batch.parse.floats "0.1 0.2"}; 8h];
.ut.match["a single value is a one-element vector"; {.batch.parse.floats enlist "7"}; enlist 7e];   / a one-char CSV cell is a 1-char string, not a char atom
.ut.match["a non-numeric token becomes a real null"; {.batch.parse.floats "1 x 2"}; 1 0N 2e];
.ut.match["an empty cell is one real null"; {.batch.parse.floats ""}; enlist 0Ne];
.ut.eq["count equals the number of tokens"; {count .batch.parse.floats " " sv string til 384}; 384];
.ut.match["scientific notation parses"; {.batch.parse.floats "1e3 -2.5E-2"}; 1000 -0.025e];

.ut.feature ".batch.parse.tokens";
.ut.match["id:count pairs -> long!long dictionary"; {.batch.parse.tokens "1:2 3:4"}; 1 3!2 4];
.ut.type["result is a dictionary"; {.batch.parse.tokens "10:1"}; 99h];
.ut.match["keys and values are longs"; {(type key x; type value x:.batch.parse.tokens "10:1 20:5")}; 7 7h];
.ut.match["empty cell -> empty long!long dictionary"; {.batch.parse.tokens ""}; (`long$())!`long$()];
.ut.match["tokens without exactly one colon are dropped"; {.batch.parse.tokens "1:2 bad 3:4:5 6:7"}; 1 6!2 7];
.ut.match["only malformed tokens -> empty dictionary"; {.batch.parse.tokens "a b c"}; (`long$())!`long$()];
.ut.match["a non-numeric id or count becomes a long null"; {.batch.parse.tokens "x:2 3:y"}; 0N 3!2 0N];
.ut.match["duplicate ids keep the first value on lookup"; {(.batch.parse.tokens "1:2 1:9") 1}; 2];
.ut.match["order of pairs is preserved"; {key .batch.parse.tokens "9:1 3:1 5:1"}; 9 3 5];
