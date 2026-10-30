/
    ai_utilities.q - KDB.AI-style API wrapper around KDB-X AI libs
    Namespace: .aiu
    Prerequisites: .ai:use`kx.ai
\

// Load AI libraries module
.aiu.i.aiLoaded:@[{.ai:use`kx.ai;1b};::;{-1 "WARNING: ai libs not loaded – ",x;0b}];

// Guard: fail early if AI libs not loaded
.aiu.i.requireAI:{if[not .aiu.i.aiLoaded;'"AI libraries not loaded — cannot perform this operation"]};

// Dict-get-with-default: eliminates $[`key in key d;d`key;val] boilerplate
.aiu.i.dget:{$[y in key x;x y;z]}

// Root data directory
.aiu.i.validatePath:{s:1_string x; bad:s where s in ";|&$`(){}[]!#~'\"\\"; if[0<count bad;'"AIUROOT contains unsafe characters: ",bad]};
if[not `AIUROOT in key `.aiu; .aiu.AIUROOT:`:./aiudb];
.aiu.i.validatePath .aiu.AIUROOT;

// ---- PROCESS LOCK (advisory, POSIX-only) ----
// Prevents two q processes from concurrently writing to the same AIUROOT.
// Uses a lock file at AIUROOT/.lock containing PID, hostname, timestamp.
// TOCTOU gap between check and write is acceptable — this is advisory locking.

.aiu.i.lockPath:{hsym `$1_string[.aiu.AIUROOT],"/.lock"};

.aiu.i.pidAlive:{[pid]
    0<count @[{system "kill -0 ",string[x]," 2>/dev/null && echo alive"};pid;{()}]};

.aiu.i.acquireLock:{[]
    @[{system "mkdir -p ",1_string x};.aiu.AIUROOT;::];
    lp:.aiu.i.lockPath[];
    existing:@[get;lp;{()}];
    if[99h=type existing;
        pid:existing`pid;
        alive:.aiu.i.pidAlive pid;
        if[alive and not pid=.z.i;
            '"AIUROOT locked by PID ",string[pid]," on ",string existing`hostname];
        if[not pid=.z.i;
            -1"  [WARN] Stale lock from dead PID ",string pid]];
    lockData:`pid`hostname`timestamp!(.z.i;.z.h;.z.p);
    // AIS-262 W11: remember that THIS process owns the file, so releaseLock
    // (which .z.exit runs unconditionally) never deletes another holder's lock
    .aiu.i.lockHeld:1b~@[{set[x;y];1b}[lp];lockData;{[e] -1"  [WARN] Lock acquire failed: ",e}]};

.aiu.i.lockHeld:0b;
.aiu.i.releaseLock:{[]
    if[not .aiu.i.lockHeld; :()];
    lp:.aiu.i.lockPath[];
    @[hdel;lp;::];
    .aiu.i.lockHeld:0b};

// Chain .z.exit to release lock on process exit. AIS-262 C3: the host's prior
// hook is captured explicitly (:: when undefined) and CALLED — the old
// @[{x y};(orig;x);::] applied a dyad to one argument and returned a projection.
.aiu.i.origZexit:@[value;`.z.exit;{(::)}];
.z.exit:{@[{.aiu.i.walCloseAll[]};::;::]; .aiu.i.releaseLock[]; @[.aiu.i.origZexit;x;::]};

// AIS-262 W5: the lock is taken at STARTUP (end of file), after every
// definition, so a refused load still leaves a complete .aiu namespace.

// Registry: database -> table -> metadata dict
//
// THREADING MODEL:
//   - All mutations (insert, update, delete, createTable, etc.) are single-threaded.
//   - peach is used only for read parallelism (batch search, and the AIS-126
//     sharded single-query flat scan). Every wrapper peach site holds the
//     .aiu.i.inPeach guard so nested scans stay serial ('nosecondary safety).
//   - Gateway serializes requests via the q event loop (.z.pg processes one message
//     at a time). peach blocks the main thread until all secondary threads complete,
//     so there is no interleaving between a peach read and a subsequent mutation.
//   - This means NO locking is needed between reads and writes — the q event loop
//     guarantees sequential processing of IPC messages.
//   - NOT safe for concurrent writes from multiple processes to the same AIUROOT.
//
.aiu.registry:(`symbol$())!();
.aiu.registry[`default]:(`symbol$())!();

// Version. AIS-450: .aiu.COMMIT is the SOURCE commit the shipped file was
// cut from — "dev" in a checkout, the short hash once release.sh has
// stamped it (a commit cannot contain its own hash, so the stamp names the
// tree the release bar ran on, and the tag commit is that tree's child
// carrying only the bump, the changelog section, the TESTING.md record and
// the stamp). release.sh rewrites BOTH lines by a line-anchored match —
// keep them adjacent and in this exact form (test_ai_utilities.q 291).
.aiu.VERSION:"1.2.9";
.aiu.COMMIT:"4b7177d";

// Response envelopes
.aiu.ok:{`success`result`error!(1b;x;"")};
.aiu.err:{`success`result`error!(0b;();x)};

// Structured logging
.aiu.i.logLevel:`INFO;
.aiu.i.logLevels:`NONE`ERROR`WARN`INFO`DEBUG;
.aiu.log:{[level;component;msg]
    if[(.aiu.i.logLevels?level) > .aiu.i.logLevels?.aiu.i.logLevel; :()];
    ts:string .z.P;
    -1 (10#ts),"T",(11_ts)," [",string[level],"] [",string[component],"] ",msg};

// AIS-262 W6: parameter-type guard for every dict-taking public entry point.
// "" when params is a dictionary with symbol keys, every required key is
// present and the naming keys (database, table, index) are symbol atoms;
// otherwise the error message for the envelope. Before it, a string table
// name reached `in key` (a boolean list) and if signalled 'length raw.
.aiu.i.paramErr:{[params;req]
    req:(),req;
    if[not 99h=type params; :"params must be a dictionary"];
    if[(0<count key params) and not 11h=abs type key params; :"params keys must be symbols"];
    missing:req where not req in key params;
    if[0<count missing; :"missing required parameter(s): ",", " sv string missing];
    nk:`database`table`index inter key params;
    // the count guard is load-bearing: when a params dict's values are
    // CONFORMING dicts q promotes the value list to a TABLE, so `params nk`
    // with an empty nk is a zero-row table, `null` of it is a table, and
    // `where` on a table signals 'type — measured on
    // `.aiu.recover enlist[`load]!enlist `a`b!1 2` (AIS-526).
    if[0<count nk;
        bad:nk where not -11h=type each params nk;
        if[0<count bad; :"parameter(s) must be a symbol: ",", " sv string bad];
        // AIS-526 (AIS-522 sign-off #1, F3): the EMPTY symbol is not a name.
        // It used to mean two different things: .aiu.recover read `` ` `` as
        // "absent" (its dget default is the empty symbol, and `not null db` then
        // skipped the scope test, so the call quietly walked the whole root)
        // while .aiu.getIndexInfo read it as a name and answered
        // "database  does not exist" — a message with a hole in it. It is what an
        // empty Python string arrives as, so a params dict built programmatically
        // (a default, a gateway call, an unset config) hits it by accident.
        // Refused here, at the one helper every params-taking entry point calls
        // first, so no entry point can disagree; ABSENT is untouched — a missing
        // key still means the whole root to recover and `default to the rest.
        bad:nk where null params nk;
        if[0<count bad; :"parameter(s) must not be the empty symbol: ",", " sv string bad]];
    ""};

// ---- AIS-436: the naming rules, and where they came from ----
//
// PROVENANCE. This is not our rule and it is not arbitrary. KDB.AI
// documents it, and .aiu.validName matches it character for character:
//
//   https://code.kx.com/kdbai/latest/reference/naming-convention-reserved-words.html
//
//   "Max length: 128 characters. Allowed characters: only alphanumeric
//    characters and underscores. Starting character: must start with an
//    alpha character (any letter from A-Z or a-z). Reserved words: do not
//    use reserved words for KDB.AI-managed entities."
//
//   and, as INVALID examples on that same page: `select` (a reserved word),
//   `123data` (starts with a number), `customer-data` (contains a hyphen),
//   `_transaction` (starts with an underscore).
//
// The URL is recorded here, at .aiu.i.validColName, and in the "Naming
// rules" section of ai_utilities_api.md, because the rule was challenged as
// over-restrictive and re-derived from first principles more than once —
// purely because nothing in the code said where it came from.
//
// TWO TIERS, and the split is load-bearing (AIS-436):
//
//   CONVENTION — the character rule above, and the reserved words below. A
//   name that breaks it is unwise, not dangerous. It is REFUSED when a
//   caller supplies it, and it is a WARN — not a refusal — when it is
//   already in a LOADED IMAGE, because that name exists on disk and already
//   serves. Refusing to re-persist it destroyed nothing and made the whole
//   table permanently read-only.
//
//   CORRUPTION — .aiu.i.pathSafeName (traversal, separator, empty,
//   over-length), .aiu.i.colArtefactClash (AIS-423) and the case-fold rules
//   (AIS-424 / AIS-427 / AIS-431 / AIS-435). Always refused, whatever the
//   provenance, because the FILE the name maps to is not the file the
//   caller thinks it is. Nothing in this tier is ever advisory.
//
// The RESERVED WORDS, derived and never hand-typed. `.Q.res` is the
// k-implemented reserved-word list and `key `.q` is the q namespace (its
// keywords and primitives); their union, minus the empty symbol `key `.q`
// carries, is exactly the 180-word table KDB.AI publishes, plus `use` — the
// KDB-X 5.0 module keyword, which postdates that page. Verified word for
// word against the published table (0 missing, 1 extra) rather than
// asserted. Deriving it also means the list tracks the interpreter the
// library is actually running on, which a transcribed list cannot.
//
// The consequence is q's, not KDB.AI's, and it is real: a column named
// `last cannot even be written as a table literal ('assign), and once
// splayed, `select last from t` signals — the column is unreachable through
// qSQL while every persist and load reports success.
.aiu.i.reservedWords:asc distinct (.Q.res,key `.q) except `;

// Case-SENSITIVE, exactly as q reserves them: `last` is a keyword and `LAST`
// is not, so refusing `LAST` would refuse a name that works. (Two names that
// differ only by case are a separate — and always refused — question; see
// the fold rules below.) A non-symbol is not a reserved word: the shape rule
// is what refuses it.
.aiu.i.reservedName:{$[-11h=type x;x in .aiu.i.reservedWords;0b]};

// Name validation. AIS-140 F13: non-symbol input is invalid, not a 'type signal
// Governs DATABASE, TABLE and INDEX names (AIS-342). First character: a letter.
// AIS-436: and not a reserved word — the predicate carries the WHOLE
// convention, so no call site can enforce half of it.
.aiu.validName:{if[not -11h=type x;:0b]; if[.aiu.i.reservedName x;:0b]; s:string x; if[0=count s;:0b]; if[128<count s;:0b]; if[not s[0] in .Q.a,.Q.A;:0b]; all s in .Q.a,.Q.A,.Q.n,"_"};

// AIS-417: COLUMN names get their own predicate. A column name reaches a
// file path exactly as a table or index name does — kdb+ splays ONE FILE
// PER COLUMN — so it obeys the same rules, with ONE difference: the first
// character may also be an UNDERSCORE. Every subsequent character, and the
// type, empty and 128-character rules, are identical to .aiu.validName.
//
// Why the difference. The library's own default result-distance column is
// `__distance (.aiu.search / .aiu.batchSearch, options[`distanceColumn]).
// It is documented public API (ai_utilities_api.md) and the Python client
// default, and a search RESULT IS A TABLE — so the ordinary flow "search,
// then store the results" feeds `__distance straight into a schemaless
// insertData, which takes its columns from the payload. Running
// .aiu.validName on column names made that flow answer success:1b with
// persisted:0b and fail every later persistTable: silently non-durable.
//
// Why not the alternatives. Renaming `__distance was rejected — documented
// API and the client default. Special-casing the literal `__distance was
// rejected — a caller may legitimately pass options[`distanceColumn] with
// a leading underscore, and a predicate carrying a hardcoded exception
// rots. The security property AIS-417 established is preserved exactly: a
// LEADING UNDERSCORE cannot form a path-component boundary or a traversal,
// and `/`, `\`, `.`, `..`, empty, wrong types and over-length are all still
// refused — an underscore buys the caller nothing but a first character.
// Database, table and index names keep .aiu.validName unchanged.
//
// AIS-436, decided 10 Sep 2026 (Aldred): NOT a divergence. KDB.AI itself
// adds a system-generated column named `__nn_distance to every search
// result (quickstart; python-client and q API references: options
// `distanceColumn` "rename distance column to this"), while its naming page
// (https://code.kx.com/kdbai/latest/reference/naming-convention-reserved-words.html),
// which lists `_transaction` as invalid, governs names a CALLER supplies for
// stored entities. A leading underscore is therefore the vendor's own marker
// for a system column, and `__distance follows that precedent. The column
// rule admits it for one reason only: "search, then store the results" is an
// ordinary flow and a stored result carries the system column. No rename.
//
// AIS-436: the reserved words apply to a column name exactly as they do to
// a database or table name — the KDB.AI page names all three classes — and
// the consequence lands hardest here, because a splayed column named `last`
// is unreachable through qSQL ('rank) while every write reports success.
.aiu.i.validColName:{if[not -11h=type x;:0b]; if[.aiu.i.reservedName x;:0b]; s:string x; if[0=count s;:0b]; if[128<count s;:0b]; if[not s[0] in .Q.a,.Q.A,"_";:0b]; all s in .Q.a,.Q.A,.Q.n,"_"};

// AIS-342: printable form of a would-be name for an error/log message. A
// symbol prints plainly; anything else (a string, a number, a list) goes
// through .Q.s1 so the message never signals, and a long name is capped so
// a hostile caller cannot steer an unbounded string into the log.
.aiu.i.nameTxt:{s:$[-11h=type x;string x;@[.Q.s1;x;{"<unprintable>"}]]; $[128<count s;(125#s),"...";s]};

// ---- AIS-436: the CORRUPTION half of a name rule, asked on its own ----
//
// "Is this symbol ONE safe path component?" — deliberately not "is it a good
// name". A name that fails THIS can never be written, whatever its
// provenance. A name that passes it but fails .aiu.validName /
// .aiu.i.validColName broke the CONVENTION only, and on a name the loaded
// image already carries that is a WARN, not a refusal.
//
// The character blocklist is .aiu.i.validPartVal's, delegated rather than
// copied: it is the same question (does this symbol become one safe
// directory entry?) and the AIS-431 review already settled the answer, so a
// second copy could only drift from it. It already refuses the empty symbol,
// "." / ".." / "...", "*../*" and every shell metacharacter and separator.
// What is added here is the TYPE check and the 128-character limit, which a
// partition VALUE deliberately does not have.
//
// (.aiu.i.validPartVal is defined further down, with the partition-value
// rules. q resolves the global at call time and the library is loaded whole
// before any call, so the forward reference is safe — it is placed here
// because this is where the two tiers are explained.)
.aiu.i.pathSafeName:{if[not -11h=type x;:0b]; if[128<count string x;:0b]; .aiu.i.validPartVal x};

// ---- AIS-436: the write-site verdict for one name ----
//
// The read-only trap this closes: a store written before these guards
// carries a non-conforming name; it LOADED and SERVED with a WARN and was
// REFUSED at the next persist, so the table could never be written again.
// The name already exists on disk and already works — refusing to
// re-persist it destroys nothing and blocks the caller entirely.
//
//   `ok`   the CONVENTION predicate for this name's class (.aiu.validName
//          for a database/table/index, .aiu.i.validColName for a column)
//   `keep` the names the LOADED IMAGE already carries (registry key
//          `legacyNames, recorded by .aiu.loadTable — the only place that
//          knows a name came off disk rather than from a caller)
//
//   conforming                        -> ""      write it, silently
//   not a safe path component         -> message REFUSED, always: corruption
//   convention only, in the image     -> ""      write it, with a WARN
//   convention only, newly supplied   -> message REFUSED: a new name obeys
//                                               the convention
//
// Returns "" to write, or the refusal message. Callers that must fail the
// persist envelope signal it; callers that write per-name skip that name.
.aiu.i.imageNameErr:{[what;ok;keep;nm]
    if[ok nm;:""];
    if[not .aiu.i.pathSafeName nm;
        :what," name refused at persist: ",.aiu.i.nameTxt[nm],
            " — not a single safe path component"];
    if[not nm in keep;
        :what," name refused at persist: ",.aiu.i.nameTxt[nm],
            " — a new name must follow the naming convention"];
    .aiu.log[`WARN;`persist;what," name does not follow the KDB.AI naming convention: ",
        .aiu.i.nameTxt[nm]," — already in the loaded image, written as-is"];
    ""};

// ---- AIS-423 / AIS-424: a valid NAME is not yet a unique FILE ----
//
// .aiu.validName and .aiu.i.validColName answer "is this name SHAPED like a
// safe path component". They are character rules and they stay character
// rules. Two ways a name that passes them still destroys a store, both
// because the FILE it maps to is not the file the caller thinks it is:
//
//   AIS-423 (loud) — the splay writes ONE FILE PER COLUMN into the same
//   directory the metadata and the index objects are written to, and it
//   writes the columns FIRST. A column named `aiumeta (or `aiuidx_<index
//   name>, `aiuseg_..., `aiugraph_...) is overwritten by the artefact; the
//   persist still answers success:1b persisted:1b and the store can then
//   never be loaded again (AIS-343's O(1) integrity check refuses it by
//   name — the only reason this was not silent).
//
//   AIS-424 (silent) — `id and `ID are distinct q symbols, so the schema's
//   duplicate check passes, but they are ONE FILE on a case-insensitive
//   filesystem (APFS/HFS+ default). The second column's file overwrites the
//   first's, the persist answers success:1b, the store RELOADS CLEANLY, and
//   every row of `id silently carries `ID's values. No WARN, no integrity
//   error, no envelope.
//
// Both guards are set-level, not per-name, so they live beside the
// predicates rather than inside them, and both run REGARDLESS of the host
// filesystem: a store created on a case-sensitive filesystem and copied to
// a case-insensitive one carries the same corruption, so the rule belongs
// in the library, never behind an `os probe.

// The artefact basenames the persist writers actually produce inside a
// table (or partition) directory. Derived from the writers, not guessed:
//   `aiumeta                      .aiu.i.persistMeta, .aiu.i.atomicPersistSplayed
//   aiuidx_<index name>           .aiu.i.persistIndexToDir
//   aiuseg_<index name>_<n|g>     .aiu.i.persistIndexToDir (mmapLevel >= 1)
//   aiugraph_<index name>_<n|g>   .aiu.i.persistIndexToDir (mmapLevel = 2)
// `sym is NOT here and must not be: .Q.en writes it into the DATABASE (or
// partition) directory, one level above the column files, so a column
// literally named `sym round-trips correctly — the ordinary kdb+ shape.
// `.d is not here either: a leading dot already fails .aiu.i.validColName.
//
// EXACT NAMES vs PREFIXES — the design decision, recorded.
// `aiumeta has no variable part, so it is matched exactly. The other three
// are matched as PREFIXES, not as the exact names an index list happens to
// produce right now, for two reasons:
//   1. Ordering. The collision can be created AFTER the column exists, by
//      introducing the index: a table carrying a column `aiuidx_X is fine
//      until something defines an index named X. A rule that reserves only
//      the names currently in use has to be re-evaluated on every index
//      change and cannot see a future one; a prefix rule closes the whole
//      ordering.
//   2. The chokepoint has no index list. .aiu.i.enSafe is handed a DIRECTORY
//      and a TABLE — it is the route a SCHEMALESS table's payload columns
//      take and the route a legacy image takes — and it must apply the same
//      rule as the schema check. A pure name-shape predicate is the only
//      rule expressible identically at all three sites; AIS-417's lesson was
//      exactly that a schema-only check never covers the schemaless path.
// The cost is that `aiuidx_other becomes an illegal COLUMN name even with no
// index named `other. That is the price of a rule with no ordering hole, and
// the reserved space is three underscore-terminated prefixes the library owns
// — `aiumetadata, `aiuidxother, `aiu and `sym all stay legal.
.aiu.i.artefactExact:enlist "aiumeta";
.aiu.i.artefactPrefixes:("aiuidx_";"aiuseg_";"aiugraph_");

// Does ONE column name collide with a library artefact file? Matched under
// case folding for the same reason AIS-424 exists: on a case-insensitive
// filesystem `AIUMETA and `aiumeta are the same file (reproduced).
.aiu.i.colArtefactClash:{[x]
    if[not -11h=type x;:0b];
    s:lower string x;
    if[s in .aiu.i.artefactExact;:1b];
    any {[s;p] p~(count p)#s}[s] each .aiu.i.artefactPrefixes};

// ---- AIS-427: ONE fold-collision rule, four name classes ----
//
// AIS-424 fixed COLUMN names. It was never a column bug: the uniqueness
// check is done on SYMBOLS and the name then becomes a FILE or a
// DIRECTORY, so every name class the library turns into a path component
// carries the identical defect. Measured on APFS before this change:
//
//   DATABASE and TABLE names (silent data loss). The "already exists"
//   check is a registry key lookup, so `dbx and `DBX both answered
//   success:1b over ONE directory, and `tq and `TQ both answered
//   success:1b, both persisted:1b, into ONE table directory. The db dir
//   then held one directory (TQ), .aiu.i.recover found only `TQ, and
//   .aiu.loadTable `tq failed with "Table name is not found" — tq's rows
//   were gone. Every step reported success.
//
//   INDEX names (silently wrong results). AIS-342's duplicate check is
//   `count distinct nms`, so two hnsw indexes `Gg and `gG on DIFFERENT
//   columns with DIFFERENT dims persisted to a single aiuidx_Gg, and
//   after a restart indexObjects[`Gg][`hnsw] ~ ...[`gG][`hnsw] was 1b:
//   one index silently served the other's graph, ack success:1b, no WARN.
//
// So the rule lives in ONE place, in one message shape, rather than being
// re-derived per class — three near-identical guards written three ways is
// how the fourth surface gets missed. .aiu.i.colSetErr now delegates its
// fold half here; nothing about the column verdict changed.
//
// The rule runs REGARDLESS of the host filesystem, exactly as AIS-424's
// does: a store built on a case-sensitive filesystem and copied to a
// case-insensitive one carries the same corruption, so this is a library
// rule, never an `os probe.
//
// WHY `lower` IS A SOUND PROXY HERE. q's `lower` and APFS disagree on
// non-ASCII (measured: APFS folds e-acute and the German sharp s, NOT the
// Turkish dotless i; q's `lower` folds none of them). That disagreement is
// unreachable for all four classes because the CHARACTER predicate runs
// FIRST at every site and admits only [A-Za-z0-9_]: .aiu.validName for a
// database, table and index name, .aiu.i.validColName for a column. Inside
// that alphabet q and every filesystem agree. Ordering is the load-bearing
// part of that argument, so it is pinned by test, not assumed. Partition
// VALUES are deliberately NOT in this family — .aiu.i.validPartVal is a
// blocklist, not an ASCII allowlist, so `café and `CAFÉ reach the writer,
// the filesystem folds them and `lower` does not. Their fix needs its own
// decision about the value alphabet and is its own ticket.
.aiu.i.foldGroups:{[nms]
    nms:nms,();
    if[2>count nms;:()];
    g:group lower each string each nms;
    dup:where 1<count each g;
    // `nms g dup`, never `nms each ...`: a LIST on the left of `each` is
    // each-both and signals 'length the moment two groups differ in size.
    // Indexing a vector with a nested index list is the intent, and it is
    // the shape .aiu.i.colSetErr already used.
    $[0=count dup;();nms g dup]};

// The names in the FIRST colliding group — what a message names.
.aiu.i.foldDup:{[nms] g:.aiu.i.foldGroups nms; $[0=count g;();first g]};

// The set-level verdict, in the AIS-424 message shape: "" when no two
// names in the set fold together, otherwise a message naming BOTH.
.aiu.i.foldSetErr:{[what;nms]
    d:.aiu.i.foldDup nms;
    $[0=count d;"";
      what," names collide under case folding: ",", " sv .aiu.i.nameTxt each d]};

// One name being ADDED to (or WRITTEN under) a registry scope, against the
// names already live in it. An EXACT repeat is a duplicate, not a fold
// collision — every caller has already refused it with its own "already
// exists" message — so the name itself is excluded from the comparison set.
//
// AIS-427 QA F1 (MAJOR). This was `.aiu.i.foldNewErr` and it delegated
// straight to .aiu.i.foldSetErr, which answers the SET question: "do any
// two names in this scope collide?". That is NOT the question a caller
// adding one name is asking, and the name promised otherwise — which is
// exactly how it slipped through review. The consequence, measured on a
// real store built on a case-SENSITIVE volume where `dbx and `DBX are two
// legitimate, uncorrupted databases: ONE pre-existing colliding pair
// anywhere in scope refused EVERY unrelated name in that scope, and since
// .aiu.i.persistTableCore asked the database question against the WHOLE
// registry, one legacy database pair made the ENTIRE STORE read-only. The
// only escape was deleting one side of a pair — destroying real data. A
// guard against a FUTURE collision had made a store that already has one
// unusable.
//
// So: report only a group that CONTAINS `nm`. A collision elsewhere in the
// scope is a pre-existing condition of the store — it is NAMED by the
// set-level rule at load (see .aiu.i.recover) and refused at the write of
// the colliding thing ITSELF — but it is never this caller's refusal.
// Renamed foldNewErr -> foldAddErr so the name states set-vs-add.
.aiu.i.foldAddErr:{[what;existing;nm]
    gs:.aiu.i.foldGroups ((),existing except nm),nm;
    if[0=count gs;:""];
    mine:gs where {[nm;g] any nm~/: g}[nm] each gs;
    $[0=count mine;"";
      what," names collide under case folding: ",", " sv .aiu.i.nameTxt each first mine]};

// The set-level verdict for a whole column list: "" when the set is safe,
// otherwise a message naming the offending column(s). Used by all three
// sites so the schema route, the schemaless/persist chokepoint and the
// legacy-image load path can never disagree about what is refusable.
.aiu.i.colSetErr:{[nms]
    if[0=count nms;:""];
    bad:nms where .aiu.i.colArtefactClash each nms;
    if[0<count bad;
        :"column name collides with a library artefact file: ",.aiu.i.nameTxt first bad];
    // AIS-427: the fold half is the shared rule (see .aiu.i.foldSetErr) —
    // the column verdict and its message are unchanged.
    .aiu.i.foldSetErr["column";nms]};

// The CROSS-NAMESPACE verdict: does this new name land on a directory that
// a DIFFERENT namespace already owns? AIS-435. A partitioned table `pt with
// partition value `east lives at <db>/east/pt/, so a NON-partitioned table
// named `east in the same database writes into <db>/east/ and destroys the
// partition directory. Create and insert both succeeded; the damage only
// surfaced later, and elsewhere, as `pt failing its own integrity check.
//
// Two conditions, and the fold half is the SHARED rule, never a new one —
// the same composition .aiu.i.colSetErr already uses on .aiu.i.foldSetErr:
//
//   1. EQUALITY. Inside one namespace an exact repeat is a duplicate, and
//      every caller already refuses it with its own "already exists"
//      message — which is exactly why .aiu.i.foldAddErr EXCLUDES the added
//      name from its comparison set. ACROSS namespaces nothing does that
//      check: a table `east and a partition value `east are two different
//      objects sharing one directory, and no case rule can see them because
//      the names are equal. So equality is asked HERE, explicitly, and
//      reported as equality rather than dressed up as a fold collision.
//
//   2. FOLDING. `East onto partition `east. Delegated to .aiu.i.foldAddErr,
//      the ADD question, because exactly one name is arriving and every
//      other name in scope is pre-existing. Asking the SET question here
//      would make one legacy pair refuse every unrelated create in the
//      database — the regression fixed at e57bc8d, in a new place.
.aiu.i.crossNsErr:{[what;otherWhat;existing;nm]
    if[0=count existing;:""];
    if[nm in existing;
        :what," ",.aiu.i.nameTxt[nm]," collides with an existing ",otherWhat,
            " of the same name in this database"];
    .aiu.i.foldAddErr[what," / ",otherWhat;existing;nm]};

// Every partition value live in a database, as the SYMBOL of the directory
// it becomes. Partition values are user data, not identifiers: `partData`
// is keyed by the raw value, which is a symbol on a reloaded image but can
// be a LONG on a freshly-inserted one (the schema may declare `s while the
// payload inserts longs, and the library accepts that). `$string each` is
// the normalisation that matters, because the directory name is what
// collides.
// AIS-435 F2: ...and every partition value that exists ON DISK. `partData`
// is populated by .aiu.loadTable, and a RECOVERED table — the state every
// fresh process starts in — carries an EMPTY one until something loads it.
// Nothing forces that, so both AIS-435 sites saw no partition values at all
// after a restart and let a table name land on a live partition directory,
// which the splay's atomic swap then mv'd to .old and rm -rf'd: rows gone,
// success:1b and persisted:1b at every step. The directories are right
// there in the database directory, so this asks the filesystem.
//
// A partition directory is an entry of <db>/ that is a DIRECTORY, is not a
// table (a table's own directory is registered, and any directory holding a
// .d or an aiumeta is a splay, not a partition), and is not swap staging.
// The listing that answers "is it a directory?" answers "is it a table?"
// too, so it is one readdir per entry, not two.
//
// AIS-387. The registry gate that used to open this function — "return
// nothing unless some REGISTERED table is partitioned" — is GONE, and the
// empty-registry gate in .aiu.i.dbPartVals with it. Both asked the registry
// a question only the filesystem can answer.
//
// A partitioned table's ONLY table-level record is <db>/<tbl>/aiumeta,
// written by createTable before any partition exists; the rows live at
// <db>/<pv>/<tbl>/. Lose that one file to external damage and .aiu.i.recover
// does not register the table — so the registry says "no partitioned table
// here", the gate returned nothing, and .aiu.createTable `<pv> sailed
// through the AIS-435 guard onto the live partition directory, which the
// splay's atomic swap then mv'd to .old and rm -rf'd. Rows destroyed,
// success:1b and persisted:1b at every step (probe, 10 Sep 2026).
// A directory that holds partition data is a live partition value whether
// or not anything in this process has managed to register its table.
//
// Cost, stated, because it went UP: a create or persist in ANY database now
// pays one readdir of <db>/ plus one readdir per entry that is not a
// registered table — where before, a database whose registered tables were
// all non-partitioned paid nothing at all. No file is opened or read.
// Measured (10 Sep 2026, APFS, warm cache) on a database holding 50
// partition directories: .aiu.i.dbPartVals 0.50 ms/call, against 0.046
// ms/call for the pre-change registry-only shape — 0.46 ms added, on a
// .aiu.createTable that measures 9.0 ms/call in the same process (~5%).
// Both callers already pay more than that on the same call — createTable
// reads a .d out of every entry of <db>/ to clear stale partitions, and a
// persist writes a whole splay.
.aiu.i.partDirLike:{[dbP;d]
    sub:@[key;` sv dbP,d;{`$()}];
    if[not 11h=type sub;:0b];              / a file, or gone: not a partition dir
    not any (`.d;`aiumeta) in sub};        / a splay of a table is not one either

.aiu.i.diskPartVals:{[db;ts]
    dbP:.aiu.dbPath db;
    items:@[key;dbP;`$()];
    if[not 11h=type items;:`$()];
    items:items except ts;
    if[0=count items;:`$()];
    items:items where not {[s] (s like "*.tmp") or s like "*.old"} each string items;
    if[0=count items;:`$()];
    items where .aiu.i.partDirLike[dbP] each items};

.aiu.i.dbPartVals:{[db]
    ts:@[{key .aiu.registry x};db;{`$()}];
    mem:$[0=count ts;`$();distinct raze {[db;t]
        pd:.aiu.i.dget[.aiu.registry[db][t];`partData;()!()];
        $[0=count pd;`$();`$string each key pd]}[db] each ts];
    distinct mem,.aiu.i.diskPartVals[db;ts]};

// Partition value validation: reject shell metacharacters and path traversal.
// AIS-139 F7: all-dot values (".", "..", "...") are directory traversal /
// reserved names — the slash blocklist alone let a bare `.. climb one level
//
// AIS-431. This is a PATH-SAFETY blocklist and it stays one. Option A would
// have replaced it with an ASCII allowlist so that `lower` and the
// filesystem could never disagree; that was reversed before it shipped,
// because the job of this predicate is to stop traversal, not to decide
// what a partition value may be CALLED. A partition value is user data — a
// region code, a ticker, a date — and the compat sweep found date-shaped
// (`2024.01.01), interior-dot (`a..b) and LONG-ATOM (0, 1, 2) values live in
// the corpus, with real stores certain to carry more. Narrowing the alphabet
// would have refused values that work today and left an existing store able
// to load but never to re-persist.
//
// THE RESIDUAL THIS LEAVES OPEN, stated rather than hidden: because the
// accepted set is not ASCII-only, the fold check below it can be handed
// characters on which q and the filesystem disagree. Measured on APFS: the
// filesystem folds `café`/`CAFÉ` and `ß`/`SS`, and does NOT fold the Turkish
// dotless `ı`; q's `lower` folds none of them. So .aiu.i.foldGroups does not
// catch every collision this filesystem would make. That is an ACCEPTED,
// DOCUMENTED residual: it needs a store that deliberately holds both casings
// of one non-ASCII value, and closing it costs every legitimate non-ASCII
// value in the library. Do not "fix" it by narrowing the input.
//
// And it is a CHARACTER rule over `string x` — never a type rule. Do not
// tidy a `-11h=type x` assertion into it: test_index_persist.q and
// test_mmap_level.q both partition on long atoms today.
//
// AIS-449: the control characters, refused by BOTH partition-value
// predicates. The blocklist above already carried the SPACE; the rest of
// the whitespace and the other control characters were simply never
// enumerated, and a partition value carrying one destroys the store —
// kdb+'s own file primitives (`set`, `key`, `hsym`) carry the byte
// through, but `system` does NOT: a TAB in the command string reaches
// /bin/sh as a SPACE (measured — the bytes handed to `system` contain 9,
// the bytes the shell acts on contain 32). The partitioned persist stages
// with `set` and commits with mv through .aiu.i.sh, so the two halves
// address two different directories, the commit can never complete, and
// the table is permanently unwritable AND unloadable afterwards. This
// widens a blocklist that was already a blocklist and refuses nothing that
// ever worked, so the AIS-431 ruling is untouched. Byte 0 is absent
// because it cannot occur: a NUL terminates a q symbol's C string.
.aiu.i.ctrlChars:"c"$(1+til 31),127;
.aiu.i.validPartVal:{s:string x; if[0=count s;:0b]; if[all s=".";:0b]; if[s like "*../*";:0b]; not any s in ";|&$`(){}[]!#~'\"\\/ ",.aiu.i.ctrlChars};

// AIS-139 F7 defense-in-depth: a partition value must be a single path
// component that keeps the partition dir strictly under the db dir —
// asserted again at the persist site so the containment property holds
// even if a future value class slips the insert-time blocklist.
// AIS-449: control characters are refused here too, because
// updateData/syncPartData reach this site without passing validPartVal
// (the F7 accepted residual) and this is the last gate before the mv.
.aiu.i.partDirSafe:{[pv] s:string pv; $[0=count s;0b;all s=".";0b;any s in "/\\",.aiu.i.ctrlChars;0b;1b]};

// Valid index types and metrics
.aiu.i.validIndexTypes:`flat`hnsw`ivf`ivfpq`bm25`qFlat;
.aiu.i.validMetrics:`L2`CS`IP;
// Valid schema column types: standard q types + uppercase list variants (E=embeddings, J=long list, etc.)
.aiu.i.validColTypes:`b`g`x`h`i`j`e`f`c`s`p`m`d`z`n`u`v`t`B`G`X`H`I`J`E`F`C`S`P`M`D`Z`N`U`V`T;

// Schema validation: each entry must have name and type, names unique, types recognized
.aiu.i.validateSchema:{[schema]
    if[0=count schema;:(`valid`error!(1b;""))];
    err:@[{
        {if[not 99h=type x;'"schema entry is not a dictionary"];
         if[not `name in key x;'"schema entry missing 'name' key"];
         if[not `type in key x;'"schema entry missing 'type' key"]} each x;
        ""};schema;{x}];
    if[0<count err;:(`valid`error!(0b;err))];
    nms:schema[;`name];
    typs:schema[;`type];
    // AIS-417: a schema column NAME reaches a file path — kdb+ splays ONE FILE
    // PER COLUMN, named after the column symbol — so it obeys the name rules
    // exactly as a database, table or index name does. Without this, a column
    // named `../../../ESCAPED wrote its column file in the PARENT of AIUROOT
    // (outside the table directory, the database directory and the store root)
    // and still reported success:1b persisted:1b, and a remote createTable
    // over a locked gateway names its own columns. The COLUMN predicate is
    // .aiu.i.validColName: .aiu.validName plus a permitted leading underscore,
    // because the library's own `__distance is a column name (see its
    // definition for why a leading underscore is not a traversal risk).
    // AIS-436: the reserved question first, so the message names the word.
    badRes:nms where .aiu.i.reservedName each nms;
    if[0<count badRes;:(`valid`error!(0b;"column name is a reserved word: ",.aiu.i.nameTxt first badRes))];
    badNms:nms where not .aiu.i.validColName each nms;
    if[0<count badNms;:(`valid`error!(0b;"column name is invalid: ",.aiu.i.nameTxt first badNms))];
    if[not count[nms]=count distinct nms;:(`valid`error!(0b;"duplicate column name in schema"))];
    // AIS-423 / AIS-424: distinct, well-shaped names are still not distinct
    // FILES — an artefact basename is written over the column, and two names
    // differing only by case are one file on a case-insensitive filesystem.
    // Site 1 of 3 (see .aiu.i.colSetErr).
    setErr:.aiu.i.colSetErr nms;
    if[0<count setErr;:(`valid`error!(0b;setErr))];
    badTypes:typs where not typs in .aiu.i.validColTypes;
    if[0<count badTypes;:(`valid`error!(0b;"invalid column type: ",", " sv string badTypes))];
    `valid`error!(1b;"")};

// Index definition validation: column exists in schema, type valid, metric valid
.aiu.i.validateIndexDefs:{[schema;idxDefs]
    if[0=count idxDefs;:(`valid`error!(1b;""))];
    schemaCols:$[0<count schema;schema[;`name];`$()];
    err:@[{[schemaCols;idxDefs]
        {[schemaCols;idx]
            if[not 99h=type idx;'"index definition is not a dictionary"];
            if[not `name in key idx;'"index definition missing 'name' key"];
            // AIS-342: an index NAME reaches a file path — .aiu.i.persistIndexToDir
            // builds aiuidx_/aiuseg_/aiugraph_<name> out of it — so it obeys
            // .aiu.validName exactly as a database or table name does. Without
            // this, `x/../../CANARY persisted OUTSIDE the table directory, and a
            // remote createTable over a locked gateway names its own indexes.
            // AIS-436: the reserved question first, so the message names the word.
            if[.aiu.i.reservedName idx`name;'"index name is a reserved word: ",.aiu.i.nameTxt idx`name];
            if[not .aiu.validName idx`name;'"index name is invalid: ",.aiu.i.nameTxt idx`name];
            if[not `column in key idx;'"index definition missing 'column' key"];
            if[not `type in key idx;'"index definition missing 'type' key"];
            if[not idx[`column] in schemaCols;'"index references non-existent column: ",string idx`column];
            if[not idx[`type] in .aiu.i.validIndexTypes;'"unsupported index type: ",string idx`type];
            prm:.aiu.i.dget[idx;`params;()!()];
            if[99h=type prm;
                if[`metric in key prm;
                    if[not prm[`metric] in .aiu.i.validMetrics;'"unsupported metric: ",string prm`metric]]];
        }[schemaCols] each idxDefs;
        // AIS-342: indexObjects is a dict KEYED by the index name, so two
        // definitions sharing a name silently lose one (and make the persisted
        // aiuidx_ file ambiguous) — refused, like a duplicate schema column
        nms:idxDefs[;`name];
        if[not count[nms]=count distinct nms;
            g:group nms;
            '"duplicate index name: ",", " sv .aiu.i.nameTxt each where 1<count each g];
        // AIS-427: `count distinct nms` is a SYMBOL check, and the index
        // name becomes the aiuidx_/aiuseg_/aiugraph_ FILE — so `Gg and `gG
        // on different columns with different dims persisted to a single
        // aiuidx_Gg and, after a restart, one index served the other's
        // graph. Site 3 of 3, same rule and message as the other two.
        fe:.aiu.i.foldSetErr["index";nms];
        if[0<count fe;'fe];
        ""}[schemaCols];idxDefs;{x}];
    if[0<count err;:(`valid`error!(0b;err))];
    `valid`error!(1b;"")};

// Vector validation: reject NaN, Inf, -Inf, null floats.
// AIS-281: no raze. The old body flattened the whole batch and then built
// three whole-batch boolean temporaries, allocating ~6x the batch on every
// insert (939,524,480 bytes for 100K x 384 reals). Per-vector max/min is
// O(1) space and q's max/min ignore nulls, so the null pass stays separate;
// max of an empty vector is -0We and min is 0We, so an empty vector is
// still valid. `sum each` is NOT a substitute: q's sum skips nulls too.
.aiu.i.validateVectors:{
    if[0=count x; :(`valid`error!(1b;""))];
    if[any (0w=max each x) or (-0w=min each x) or {any null x} each x;
        :(`valid`error!(0b;"vectors contain NaN, Inf, or null values"))];
    `valid`error!(1b;"")};

// AIS-511: an EMPTY token cell in a bm25-indexed column, asked at the entry
// of every write that reaches .ai.bm25.put — before anything is mutated.
// The vendor signals 'length on an empty token list and 'type on an empty
// dictionary, and insertData leaked the signal RAW (AIS-140 F13) after the
// rows had already landed in the registry: data and index out of step, the
// index never built, and the next search acked success with zero rows —
// exactly the invariant the AIS-375 clamp relies on. Refused here by row
// and column instead (the AIS-439 payloadShapeErr pattern); indexing a
// placeholder was rejected at design review (17 Sep): a document that is
// not there must not enter the corpus statistics. "Empty" is by count —
// `long$(), 0#0j, () and ()!() alike; an atom cell has count 1 and is not
// this check's business. Row numbers are 0-based positions in the payload
// (in updateData: in the per-row value list); at most ten are named.
// The other cell shapes the vendor signals on — an atom, a non-long list,
// a null token id — leaked the same way and are refused at the same site.
.aiu.i.rowsTxt:{(", " sv string 10 sublist x),$[10<count x;" (+",string[count[x]-10]," more)";""]};
.aiu.i.emptyTokenRowErr:{[payload;idxDefs]
    if[not 98h=type payload; :""];
    if[0=count idxDefs; :""];
    bm:idxDefs where `bm25=idxDefs[;`type];
    errs:{[p;idx]
        c:idx`column;
        if[not c in cols p; :""];
        v:p c;
        pre:"bm25 column '",string[c],"' (index ",string[idx`name],"): ";
        emp:where {(0h<=type x) and 0=count x} each v;
        if[0<count emp; :pre,"empty token cell(s) at row(s) ",.aiu.i.rowsTxt[emp],
            " — a document with no tokens cannot be indexed; drop the row(s) or supply tokens"];
        // the same leak for the other cell shapes the vendor put signals on:
        // an atom, a non-long list (int, float, string, symbol, nested), a
        // null token id. A token!count DICTIONARY cell is refused with the
        // documented conversion: the vendor builds the identical index from
        // an all-dictionary batch, but signals 'type on a batch that MIXES
        // the two shapes — so a dictionary row landing in a list-shaped
        // column is a rebuild failure waiting for the next updateData,
        // deleteData or restart (design review, 17 Sep: no dict admission).
        dct:where 99h=type each v;
        if[0<count dct; :pre,"token cell(s) at row(s) ",.aiu.i.rowsTxt[dct]," are a token!count dictionary, not a long list",
            " — convert with {key[x] where value x} each before insertData"];
        bad:where not 7h=type each v;
        if[0<count bad; :pre,"token cell(s) at row(s) ",.aiu.i.rowsTxt[bad]," are not a long list (got type ",
            string[type v first bad],"h) — each document is one long list of token ids"];
        nul:where {(7h=type x) and any null x} each v;
        if[0<count nul; :pre,"null token id(s) at row(s) ",.aiu.i.rowsTxt[nul]," — token ids must be non-null longs"];
        ""}[payload] each bm;
    errs:errs where 0<count each errs;
    $[0<count errs;first errs;""]};

// Index parameter validation: ranges for M, efConstruction, nclusters, nsplits, nbits, dims.
// AIS-471: TYPE first. ai_utilities_api.md types every numeric param `long`,
// but only the range was compared, so a whole-number float (a Python 64.0)
// passed createTable and signalled a raw 'type one call later — at
// insertData for a build param (M, efConstruction, nclusters, nsplits,
// nbits), at search for a query param (efSearch, nprobe) — while a string
// or a one-element list was refused here with the bare trap message
// "type", and a ONE-char string ("8", a char atom, compares as its code)
// was accepted outright. Each present param is now checked to be an
// integer ATOM (short/int/long) before its range compare, in the AIS-452
// message shape prefixed by the index name; the range messages for an
// integer value are unchanged. Refused at createTable by decision (the
// same rule as AIS-452's limit:3f): a legacy image persisted by an earlier
// version with a float param is NOT re-validated at load (residual pinned
// in test_ai_utilities.q section 296).
//
// AIS-525 (AIS-522 sign-off #1, F1): TYPE was not enough. `efSearch:0W` is a
// positive long ATOM, so the type rule above and the `>= 1` range rule below
// both admitted it at createTable AND at .aiu.setIndexParams, and the next
// hnsw search escaped the vendor's signal raw ('value) — an envelope-rule
// break. MEASURED on the shipped vendor before choosing the rule (17 Sep,
// one q process per value, 200 rows x 4 dims, hnsw M 8 / efConstruction 16,
// efSearch set then searched): 1e5, 2^31-1, 2^31, 2^32 and 2^40 are all
// SERVED; 0W signals 'value; and 2^45, 2^50 and 2^55 SIGSEGV the process
// inside libhnsw.so, while 2^60 and 2^62 are served again and 2^63-2 dies
// once more (re-measured on the base library 15af5e5 at 10:12 BST, log in
// the lane's scratchpad: measure_ais525.log). -0W and 0N were caught by the
// OLD range rule (0N<1 and -0W<1 are both true in q) but with the range
// message; their wording changes, 0W and the over-ceiling region are the
// values that actually escaped. Above the int32
// domain the vendor is therefore not merely loud but UNDEFINED and
// non-monotonic, and its worst verdict is a dead process (every in-memory
// row with it) — so there is no honest way to admit that region, and the
// guard asserts a finite ceiling as well as refusing the sentinels:
//
//   a numeric index parameter is a non-null, FINITE integer atom in
//   [its own lower bound; .aiu.i.IDXPARAMMAX]
//
// .aiu.i.IDXPARAMMAX is the int32 max — the domain the vendor's own
// parameter is sized for, 1024x below the lowest measured crash (2^41,
// AIS-530's own table; this line said 2048x until AIS-541 checked it), far
// above any useful value (an hnsw search returns at most efSearch rows).
// The sentinel refusal is the AIS-470 guard itself (.aiu.i.intAtomErr), so
// the wording matches the knobs': "(got 0W)", "(got -0W)", "(got null)",
// each spelling of the infinity caught by value because an arithmetic probe
// cannot see them (0Wh+1 is the long 32768). Both entry points run this same
// function, so the messages are byte-identical by construction (pinned in
// test_ai_utilities.q sections 296 and 303). mmapLevel passes no ceiling —
// its own `in 0 1 2` rule is tighter and keeps its own message.
.aiu.i.IDXPARAMMAX:2147483647j;
.aiu.i.idxParamTypeErr:{[nm;prm;p;rule;mx]
    if[not p in key prm; :()];
    txt:"index ",string[nm],": ",string[p]," must be ",rule;
    if[count e:.aiu.i.intAtomErr[txt;prm p;-0W]; 'e];
    if[mx<prm p; '"index ",string[nm],": ",string[p]," must be <= ",string[mx]," (got ",string[prm p],")"]};
.aiu.i.validateIndexParams:{[idxDefs]
    if[0=count idxDefs; :(`valid`error!(1b;""))];
    err:@[{
        {[idx]
            prm:.aiu.i.dget[idx;`params;()!()];
            if[not 99h=type prm; :()];
            typ:idx`type;
            tc:.aiu.i.idxParamTypeErr[idx`name;prm;;"a positive integer atom";.aiu.i.IDXPARAMMAX];
            tc `dims;
            if[`dims in key prm; if[prm[`dims]<1; '"dims must be >= 1"]];
            if[typ=`hnsw;
                tc each `M`efConstruction`efSearch;
                .aiu.i.idxParamTypeErr[idx`name;prm;`mmapLevel;"0, 1, or 2";0W];
                if[`M in key prm; if[prm[`M]<2; '"HNSW M must be >= 2"]];
                if[`efConstruction in key prm; if[prm[`efConstruction]<1; '"HNSW efConstruction must be >= 1"]];
                if[`efSearch in key prm; if[prm[`efSearch]<1; '"HNSW efSearch must be >= 1"]];
                if[`mmapLevel in key prm; if[not prm[`mmapLevel] in 0 1 2; '"mmapLevel must be 0, 1, or 2"]]];
            if[typ in `ivf`ivfpq;
                tc each `nclusters`nprobe;
                if[`nclusters in key prm; if[prm[`nclusters]<1; '"nclusters must be >= 1"]];
                if[`nprobe in key prm; if[prm[`nprobe]<1; '"nprobe must be >= 1"]]];
            if[typ=`ivfpq;
                tc each `nsplits`nbits;
                if[`nsplits in key prm; if[prm[`nsplits]<1; '"nsplits must be >= 1"]];
                if[`nbits in key prm; if[prm[`nbits]<1; '"nbits must be >= 1"]]];
        } each x;
        ""};idxDefs;{x}];
    if[0<count err; :(`valid`error!(0b;err))];
    `valid`error!(1b;"")};

// Path helpers
// AIS-515: .aiu.dbPath and .aiu.tblPath are PUBLIC pure path builders —
// the AIUROOT-relative location of a database (`:AIUROOT/<db>) and of a
// table's splay (`:AIUROOT/<db>/<tbl>/, trailing slash). They validate
// nothing and touch no disk; the argument is a registry-existing name and
// the caller placing a sibling file under a database path must not give
// it a table- or partition-shaped name (the startup walk lists that
// directory). Neither returns an envelope: a non-symbol argument signals.
.aiu.dbPath:{` sv .aiu.AIUROOT,x};
.aiu.tblPath:{[db;tbl] ` sv .aiu.dbPath[db],tbl,`};
.aiu.vecDims:{count first x};

// Registry mutation helpers: replace entire .aiu.registry to avoid Q table
// promotion mismatch. When a dict's values are conforming dicts, Q promotes
// the value list to a table (type 98h). Subsequent sub-key amendments then
// fail with 'mismatch. Replacing the entire global avoids this.
.aiu.i.regSetDb:{[db;dbReg]
    kys:key .aiu.registry;
    vls:{$[x=y;z;.aiu.registry x]}[;db;dbReg] each kys;
    .aiu.registry:kys!vls};

// ---- PARTITION HELPERS (internal) ----

.aiu.i.isPartitioned:{[db;tbl] not (`)~.aiu.registry[db][tbl][`partitionColumn]};

.aiu.i.partValues:{[db;tbl]
    tMeta:.aiu.registry[db][tbl];
    $[`partData in key tMeta;key tMeta`partData;()]};

// Rebuild unified data view from partData. Restores partition-grouped row
// order (key pd order) and resets partRows to the matching contiguous
// ranges — the slow O(total rows) path, used for first data, update/delete
// regrouping, loads, and as the fallback when appendUnified cannot take the
// fast path.
.aiu.i.rebuildUnified:{[db;tbl]
    tMeta:.aiu.registry[db][tbl];
    partCol:tMeta`partitionColumn;
    pd:tMeta`partData;
    if[0=count pd;
        // AIS-440: the emptied unified view is the TYPED zero-row table,
        // not ([]). q types a zero-column ([]) as 99h — a DICTIONARY — and
        // .aiu.i.persistTableCore's non-table guard (the AIS-425 honest-ack
        // site: `if[98h<>type data; ... persisted:0b]`) fires on one. A
        // FILTERED delete that matched every row of a partitioned table
        // came through here, so the persist stopped dead at that guard:
        // rowsDeleted:N with persisted:0b, no partition directory removed,
        // and the next process loaded every deleted row back. The
        // UNFILTERED delete-all never came through here — .aiu.deleteData
        // sets 0#data and clears partData itself — which is exactly why one
        // route was durable and the other was not. Both now leave the same
        // object, so both take the same path through the persist.
        // .aiu.i.emptyRows is the AIS-434 helper: the real table sliced
        // empty where there is one, the declared schema where there is not.
        .[`.aiu.registry;(db;tbl;`data);:;.aiu.i.emptyRows tMeta];
        .[`.aiu.registry;(db;tbl;`rowCount);:;0j];
        .[`.aiu.registry;(db;tbl;`partRows);:;(`symbol$())!()];
        :()];
    // Set the partition column by its real name via functional update (works
    // on mapped partition tables, unlike per-row joins): the old
    // `update x:pv` + rename silently destroyed a genuine column named x
    // (AIS-116). Symbol atoms must be enlisted in the value spec (a bare
    // symbol is a column reference); other atoms broadcast bare.
    unified:raze {[pc;pv;tbl] ![tbl;();0b;(enlist pc)!enlist $[-11h=type pv;enlist pv;pv]]}[partCol] ./: flip (key pd;value pd);
    .[`.aiu.registry;(db;tbl;`data);:;unified];
    .[`.aiu.registry;(db;tbl;`rowCount);:;count unified];
    cnts:count each value pd;
    .[`.aiu.registry;(db;tbl;`partRows);:;(key pd)!(sums 0,-1_cnts)+til each cnts]};

// Append a pure-insert payload to the unified data view in O(batch)
// (AIS-115). Between full rebuilds the unified view keeps ARRIVAL order;
// partRows[pv] maps each partition's local row order to unified positions
// (strictly ascending), which search/fuzzy/TSS/DTW use to translate ids.
// Called AFTER insertPartition has extended partData, so the pre-append
// invariant is count[data] = sum count each partRows. Any surprise — first
// data, column drift, type drift, a mapped table rejecting amend-append,
// or a broken invariant — falls back to the full rebuild: correctness
// never depends on the fast path.
.aiu.i.appendUnified:{[db;tbl;payload]
    tMeta:.aiu.registry[db][tbl];
    uni:tMeta`data;
    prws:.aiu.i.dget[tMeta;`partRows;(`symbol$())!()];
    ok:(98h=type uni) and (0<count uni) and (asc cols uni)~asc cols payload;
    ok:ok and count[uni]=sum 0,count each value prws;  / 0, guard: sum of an empty list is ()
    if[not ok; :.aiu.i.rebuildUnified[db;tbl]];
    p:@[{(cols x 0) xcols x 1};(uni;payload);{[e] `XCOLFAIL}];
    if[`XCOLFAIL~p; :.aiu.i.rebuildUnified[db;tbl]];
    base:count uni;
    pc:tMeta`partitionColumn;
    // Release our references before the amend: with them held, q's
    // copy-on-write would clone the table's column vectors (O(total rows)
    // in pointers) instead of appending in place.
    uni:0b; tMeta:0b; prws:0b;
    apOK:@[{.[`.aiu.registry;(x 0;x 1;`data);,;x 2];1b};(db;tbl;p);0b];
    if[not apOK; :.aiu.i.rebuildUnified[db;tbl]];
    .[`.aiu.registry;(db;tbl;`rowCount);:;`long$base+count p];
    {[db;tbl;base;p;pc;pv]
        ix:base+where p[pc]=pv;
        cur:.aiu.i.dget[.aiu.registry[db][tbl][`partRows];pv;`long$()];
        .[`.aiu.registry;(db;tbl;`partRows;pv);:;cur,ix];
    }[db;tbl;base;p;pc] each distinct p pc};

// Map positions in the grouped partition-concatenated column (the order
// .aiu.i.extractColumnPart produces) to unified-view positions via partRows
// (AIS-115): between rebuilds the unified view keeps arrival order, so
// concatenated-series indexes cannot index the unified view directly.
.aiu.i.concatToUnified:{[db;tbl;idxs]
    pd:.aiu.registry[db][tbl][`partData];
    prws:.aiu.registry[db][tbl][`partRows];
    starts:sums 0,-1_count each value pd;
    b:starts bin idxs;
    {[pd;prws;starts;b1;ix] prws[(key pd) b1] ix-starts b1}[pd;prws;starts]'[b;idxs]};

// Extract a column from a table, validating existence
.aiu.i.extractColumn:{[db;tbl;col]
    if[not db in key .aiu.registry; '"database does not exist"];
    if[not tbl in key .aiu.registry db; '"Table name is not found"];
    data:.aiu.registry[db][tbl][`data];
    if[not col in cols data; '"column '",string[col],"' not in table"];
    data col};

// Extract column handling partitioned tables: optionally from a single partition or concatenated
.aiu.i.extractColumnPart:{[db;tbl;col;opts]
    if[not db in key .aiu.registry; '"database does not exist"];
    if[not tbl in key .aiu.registry db; '"Table name is not found"];
    isPart:.aiu.i.isPartitioned[db;tbl];
    $[isPart and `partition in key opts;
        // Single partition specified
        [pv:opts`partition;
         pd:.aiu.registry[db][tbl][`partData];
         if[not pv in key pd; '"partition '",string[pv],"' not found"];
         pdata:pd pv;
         if[not col in cols pdata; '"column '",string[col],"' not in partition data"];
         pdata col];
      isPart;
        // No partition specified — concatenate all partitions in key order
        [.aiu.log[`DEBUG;`extractColumn;"No partition specified for partitioned table — concatenating all partitions"];
         pd:.aiu.registry[db][tbl][`partData];
         raze {[pdata;c] pdata c}[;col] each value pd];
      // Not partitioned — use main data
      .aiu.i.extractColumn[db;tbl;col]]};

// ---- DATABASE MANAGEMENT ----

.aiu.createDatabase:{[params]
    if[count e:.aiu.i.paramErr[params;`database]; :.aiu.err e];
    db:params`database;
    // AIS-436: .aiu.validName already refuses a reserved word — this asks the
    // reserved question FIRST only so the envelope can NAME the offending
    // word instead of saying "invalid" about a name that looks fine.
    if[.aiu.i.reservedName db; :.aiu.err "database name is a reserved word: ",.aiu.i.nameTxt db];
    if[not .aiu.validName db; :.aiu.err "database name is invalid"];
    if[db in key .aiu.registry; :.aiu.err "database ",string[db]," already exists"];
    // AIS-427: the "already exists" check above is a SYMBOL lookup, and a
    // database name becomes a DIRECTORY under AIUROOT — so `dbx and `DBX
    // both passed it and both wrote into one directory. Site 1 of 3.
    if[count fe:.aiu.i.foldAddErr["database";key .aiu.registry;db]; :.aiu.err fe];
    .aiu.registry:(key[.aiu.registry],enlist db)!((value .aiu.registry),enlist ((`symbol$())!()));
    mkRes:@[{system "mkdir -p ",1_string x;1b};.aiu.dbPath db;{[e] "mkdir failed: ",e}];
    if[10h=type mkRes;
        remaining:key[.aiu.registry] except enlist db;
        .aiu.registry:remaining!{.aiu.registry x} each remaining;
        :.aiu.err mkRes];
    .aiu.ok enlist[`name]!enlist db};

.aiu.getDatabase:{[params]
    if[count e:.aiu.i.paramErr[params;`database]; :.aiu.err e];
    db:params`database;
    if[not db in key .aiu.registry; :.aiu.err "database ",string[db]," does not exist"];
    .aiu.ok `database`tables!(db;key .aiu.registry db)};

.aiu.listDatabases:{[params] .aiu.ok key .aiu.registry};

.aiu.deleteDatabase:{[params]
    if[count e:.aiu.i.paramErr[params;`database]; :.aiu.err e];
    db:params`database;
    if[db=`default; :.aiu.err "Default database cannot be deleted"];
    if[not db in key .aiu.registry; :.aiu.err "database ",string[db]," does not exist"];
    {[db;tbl] .aiu.i.walClose[db;tbl]}[db] each key .aiu.registry db;
    @[{system "rm -rf ",1_string x};.aiu.dbPath db;::];
    remaining:key[.aiu.registry] except enlist db;
    .aiu.registry:remaining!{.aiu.registry x} each remaining;
    .aiu.ok (::)};

// ---- TABLE MANAGEMENT ----

.aiu.createTable:{[params]
    if[count e:.aiu.i.paramErr[params;`table]; :.aiu.err e];
    db:.aiu.i.dget[params;`database;`default];
    if[not db in key .aiu.registry; :.aiu.err "database ",string[db]," does not exist"];
    tbl:params`table;
    // AIS-436: same shape as createDatabase — ask the reserved question
    // first so the message names the word (`select`, `meta`, `last`, ...).
    if[.aiu.i.reservedName tbl; :.aiu.err "Table name is a reserved word: ",.aiu.i.nameTxt tbl];
    if[not .aiu.validName tbl; :.aiu.err "Table name is invalid"];
    if[tbl in key .aiu.registry db; :.aiu.err "Table with given name already exists"];
    // AIS-427: same defect, same shape as the database name above — the
    // "already exists" check is a SYMBOL lookup and a table name becomes a
    // DIRECTORY under the db dir, so `tq and `TQ both answered success:1b
    // and both persisted:1b into one directory, and tq's rows were lost at
    // the next recover. Site 2 of 3.
    if[count fe:.aiu.i.foldAddErr["table";key .aiu.registry db;tbl]; :.aiu.err fe];
    // AIS-435: the same name, one namespace further out. A table name and a
    // partition value in this database are both directories directly under
    // <db>/, so `east as a table destroys partition `east. ADD semantics:
    // one table name is arriving, every partition value in the database is
    // pre-existing. (The SET question here would refuse every create in a
    // database that already contains one colliding pair — e57bc8d.)
    if[count fe:.aiu.i.crossNsErr["table name";"partition value";.aiu.i.dbPartVals db;tbl];
        :.aiu.err fe];
    schema:.aiu.i.dget[params;`schema;()];
    idxDefs:.aiu.i.dget[params;`indexes;()];
    partCol:.aiu.i.dget[params;`partitionColumn;`];
    // AIS-417: the partitionColumn names a real column on EVERY partition's
    // splay, so it obeys the COLUMN predicate in its own right. The "must
    // equal a schema column" invariant below is not the guard: it only runs
    // when a schema was GIVEN, so a schemaless table let any symbol — a
    // traversal included — straight through to the write.
    if[(not `~partCol) and .aiu.i.reservedName partCol;
        :.aiu.err "partitionColumn is a reserved word: ",.aiu.i.nameTxt partCol];
    if[(not `~partCol) and not .aiu.i.validColName partCol;
        :.aiu.err "partitionColumn is invalid: ",.aiu.i.nameTxt partCol];
    // Validate schema
    if[0<count schema;
        schVal:.aiu.i.validateSchema schema;
        if[not schVal`valid; :.aiu.err schVal`error]];
    // Validate index definitions
    if[0<count idxDefs;
        idxVal:.aiu.i.validateIndexDefs[schema;idxDefs];
        if[not idxVal`valid; :.aiu.err idxVal`error]];
    // Validate index parameters (M, efConstruction, nclusters, etc.)
    if[0<count idxDefs;
        ipVal:.aiu.i.validateIndexParams idxDefs;
        if[not ipVal`valid; :.aiu.err ipVal`error]];
    // Validate partitionColumn exists in schema
    if[(not `~partCol) and 0<count schema;
        if[not partCol in schema[;`name]; :.aiu.err "partitionColumn '",string[partCol],"' not in schema"]];
    inMemory:.aiu.i.dget[params;`inMemory;0b];
    // AIS-452: boolean only — the same rule walMode has had since AIS-132
    if[count e:.aiu.i.boolErr["inMemory";inMemory]; :.aiu.err e];
    // AIS-132 walMode: option else global default; boolean only
    walMode:.aiu.i.dget[params;`walMode;.aiu.walMode];
    if[count e:.aiu.i.boolErr["walMode";walMode]; :.aiu.err e];   / AIS-475 D6: the same shape as inMemory's
    if[walMode and inMemory; :.aiu.err "walMode and inMemory are mutually exclusive"];
    if[walMode and not `~partCol; :.aiu.err "walMode does not support partitioned tables"];
    // AIS-125: a re-created table must never inherit a prior incarnation's
    // carried fold-rate estimates (possibly measured at another dimension)
    .aiu.i.foldRateClear[db;tbl];
    // AIS-135: nor a prior incarnation's wal compaction generation
    .aiu.i.walGens:.aiu.i.walGens _ ` sv (db;tbl);
    edict:(`symbol$())!();
    // partRows (AIS-115): per-partition unified-view positions, maintained by
    // rebuildUnified/appendUnified. Runtime-only (not persisted). Must appear
    // in EVERY tMeta constructor — mismatched tMeta key sets break the
    // conforming-dict registry promotion (the AIS-113 'mismatch lesson).
    // legacyNames (AIS-436): the non-conforming names this table's image
    // already carried off disk, written by .aiu.loadTable and read by the
    // persist writers. Empty for a table a CALLER just created — every name
    // in it was validated at this entry. It is in this constructor for the
    // same reason partRows is: a tMeta that is missing a key another tMeta
    // has breaks the conforming-dict registry promotion ('mismatch), which
    // is exactly how the first cut of AIS-436 failed.
    // unloadedRows (AIS-523): 0 for a table a CALLER just created — it is
    // not a stub over anything, so every write path is open. Only the disk
    // walk sets it, and the same conformity rule applies: recover's tMeta
    // carries the key, so this one must too (it is how the first cut of
    // AIS-523 failed, as an F17 'mismatch under persist hardening).
    tMeta:`schema`indexes`partitionColumn`indexObjects`partData`partIndexes`partRows`rowCount`data`inMemory`walMode`legacyNames`unloadedRows!(schema;idxDefs;partCol;edict;()!();()!();(`symbol$())!();0j;([]);inMemory;walMode;`$();0j);
    // Use regSetDb to avoid Q table promotion mismatch (see helper comment)
    dbReg:.aiu.registry db;
    dbReg[tbl]:tMeta;
    .aiu.i.regSetDb[db;dbReg];
    // In-memory tables: no disk operations
    if[inMemory; :.aiu.ok `database`table!(db;tbl)];
    // Remove stale directory from previous incarnation
    tblP:.aiu.tblPath[db;tbl];
    @[{system "rm -rf ",1_string x};tblP;::];
    // AIS-132: a stale wal (open handle or file) must not haunt this incarnation
    .aiu.i.walTruncate[db;tbl];
    // Also remove stale partition directories for this table
    dbP:.aiu.dbPath db;
    dirs:@[{key x};dbP;`$()];
    stale:dirs where .aiu.i.hasTblDir[dbP;tbl] each dirs;
    {@[{system "rm -rf ",1_string x};` sv x,y,z,`;::]}[dbP;;tbl] each stale;
    mkRes:@[{system "mkdir -p ",1_string x;1b};tblP;{[e] "mkdir failed: ",e}];
    if[10h=type mkRes; :.aiu.err mkRes];
    .aiu.i.persistMeta[db;tbl];
    .aiu.ok `database`table!(db;tbl)};

.aiu.getTable:{[params]
    if[count e:.aiu.i.paramErr[params;`table]; :.aiu.err e];
    db:.aiu.i.dget[params;`database;`default];
    tbl:params`table;
    if[not db in key .aiu.registry; :.aiu.err "database ",string[db]," does not exist"];
    if[not tbl in key .aiu.registry db; :.aiu.err "Table name is not found"];
    tMeta:.aiu.registry[db][tbl];
    .aiu.ok `database`table`schema`indexes`partitionColumn`rowCount`inMemory`walMode!(db;tbl;tMeta`schema;tMeta`indexes;tMeta`partitionColumn;tMeta`rowCount;.aiu.i.dget[tMeta;`inMemory;0b];.aiu.i.dget[tMeta;`walMode;0b])};

.aiu.listTables:{[params]
    if[count e:.aiu.i.paramErr[params;`$()]; :.aiu.err e];
    db:.aiu.i.dget[params;`database;`default];
    if[not db in key .aiu.registry; :.aiu.err "database ",string[db]," does not exist"];
    .aiu.ok `database`tables!(db;key .aiu.registry db)};

.aiu.deleteTable:{[params]
    if[count e:.aiu.i.paramErr[params;`table]; :.aiu.err e];
    db:.aiu.i.dget[params;`database;`default];
    tbl:params`table;
    if[not db in key .aiu.registry; :.aiu.err "database ",string[db]," does not exist"];
    if[not tbl in key .aiu.registry db; :.aiu.err "Table name is not found"];
    // Remove main table directory
    rmRes:@[{system "rm -rf ",1_string x;1b};.aiu.tblPath[db;tbl];{[e] "rm failed: ",e}];
    if[10h=type rmRes; :.aiu.err rmRes];
    // Also remove partition subdirectories for this table
    dbP:.aiu.dbPath db;
    dirs:@[{key x};dbP;`$()];
    dirs:dirs except tbl;
    stale:dirs where .aiu.i.hasTblDir[dbP;tbl] each dirs;
    {@[{system "rm -rf ",1_string x};` sv x,y,z,`;::]}[dbP;;tbl] each stale;
    .aiu.i.regSetDb[db;.aiu.registry[db] _ tbl];
    .aiu.i.foldRateClear[db;tbl];
    .aiu.i.walTruncate[db;tbl];
    .aiu.i.walGens:.aiu.i.walGens _ ` sv (db;tbl);
    .aiu.ok (::)};

// ---- INDEX BUILDING (internal) ----

// Build a single index from data. data arg allows per-partition builds.
.aiu.i.buildIndexFromData:{[data;idxDef]
    col:idxDef`column;
    typ:idxDef`type;
    prm:.aiu.i.dget[idxDef;`params;()!()];
    vecs:data col;
    metric:.aiu.i.dget[prm;`metric;`L2];
    dims:.aiu.i.dget[prm;`dims;.aiu.vecDims vecs];
    if[typ in `flat`qFlat; :`type`metric`dims`column!(typ;metric;dims;col)];
    if[typ=`hnsw;
        M:.aiu.i.dget[prm;`M;32]; ef:.aiu.i.dget[prm;`efConstruction;64];
        n:count vecs;
        cap:.aiu.i.hnswSegCap dims;
        // tailWM: graph covers all rows just built; gEmbs caches the covered
        // embedding prefix so tail-time searches never pay an O(wm) slice (AIS-112/113)
        // segs/segStart are ALWAYS present (empty/0 for a monolithic scope):
        // conforming idxObjs promote to a table inside indexObjects, so the
        // key set must be uniform for the fold's whole-object registry
        // writes (incl. the first seal) to stay promotion-safe
        // AIS-140 F14: carry the documented efSearch tuning knob into the
        // built object (search honours idxObj`efSearch; the build dropped
        // it, so the hardwired 2*n query-time default always won). Only
        // when set — the default stays dynamic (2*n) at query time.
        efsK:$[`efSearch in key prm;enlist[`efSearch]!enlist prm`efSearch;()!()];
        if[n<=cap;
            hnsw:.ai.hnsw.put[();();vecs;metric;M;1%log M;ef];
            :(`type`metric`dims`column`M`efConstruction`hnsw`tailWM`gEmbs`segs`segStart!(typ;metric;dims;col;M;ef;hnsw;n;vecs;();0)),efsK];
        // AIS-125 fourth pass: over-cap builds bulk-build bounded sealed
        // segments plus the remainder as the growing segment — one put per
        // segment, so build cost AND every later fold put are capped at
        // segment size (measured also faster than one monolithic put:
        // 47.1s vs 61.4s at 950k x 1536-D)
        ns:n div cap;
        segs:{[vecs;cap;metric;M;ef;st]
            sl:vecs st+til cap;
            `hnsw`start`len`gEmbs!(.ai.hnsw.put[();();sl;metric;M;1%log M;ef];st;cap;sl)
        }[vecs;cap;metric;M;ef] each cap*til ns;
        gStart:ns*cap;
        gV:$[n>gStart;vecs gStart+til n-gStart;()];
        g:$[n>gStart;.ai.hnsw.put[();();gV;metric;M;1%log M;ef];()];
        :(`type`metric`dims`column`M`efConstruction`hnsw`tailWM`gEmbs`segs`segStart!(typ;metric;dims;col;M;ef;g;n;gV;segs;gStart)),efsK];
    // AIS-140 F14: nprobe carried into the built object (search honours
    // idxObj`nprobe; the build dropped it). Always present so the
    // documented default (2) is visible on the object.
    if[typ=`ivf;
        nc:.aiu.i.dget[prm;`nclusters;8];
        np:.aiu.i.dget[prm;`nprobe;2];
        repPts:.ai.ivf.train[nc;vecs;metric];
        ivf:.ai.ivf.put[();repPts;vecs;metric];
        :`type`metric`dims`column`nclusters`nprobe`repPts`ivf!(typ;metric;dims;col;nc;np;repPts;ivf)];
    if[typ=`ivfpq;
        nc:.aiu.i.dget[prm;`nclusters;8]; ns:.aiu.i.dget[prm;`nsplits;2]; nb:.aiu.i.dget[prm;`nbits;8];
        np:.aiu.i.dget[prm;`nprobe;2];
        nsamples:$[count[vecs]>500;500;count vecs];
        repPts:.ai.ivf.train[nc;vecs;metric];
        ivf:.ai.ivf.put[();repPts;vecs;metric];
        ivfpq:.ai.ivf.topq[ivf;ns;nb;metric;nsamples];
        :`type`metric`dims`column`nclusters`nsplits`nbits`nprobe`ivfpq!(typ;metric;dims;col;nc;ns;nb;np;ivfpq)];
    if[typ=`bm25;
        // AIS-512: the wrap is shared with the load path, so the k/b a
        // restored object carries come from the same line as the build's
        w:.aiu.i.bm25Wrap[idxDef;()!()];
        :@[w;`bm25;:;.ai.bm25.put[()!();w`k;w`b;vecs]]];
    `type`error!(typ;"unsupported index type")};

// AIS-512: the bm25 index object around a vendor put dict. ONE place derives
// k/b from the idxDef params (defaults 1.25/0.75, cast to real as the vendor
// wants them), used by the build above and by the persisted-index load
// below — so a loaded object and a rebuilt one carry identical knobs. The
// vendor stats table carries ck/cb from put time too; it is not consulted.
.aiu.i.bm25Wrap:{[idxDef;idx]
    prm:.aiu.i.dget[idxDef;`params;()!()];
    if[not 99h=type prm; prm:()!()];
    k1:`real$.aiu.i.dget[prm;`k;1.25e]; b:`real$.aiu.i.dget[prm;`b;0.75e];
    `type`column`k`b`bm25!(`bm25;idxDef`column;k1;b;idx)};

// AIS-512: a persisted bm25 payload's obj slot, wrapped for the registry —
// or (::) into the caller's rebuild branch when it is not a bm25 put dict
// of the right document count. .aiu.search does not trap the vendor call,
// so a foreign object served from disk would leak a raw 'type/'length out
// of the public function; the four type/count tests here (99h, the three
// keys, three tables, document rows = data rows) keep that off the search
// path. Heap value, no walk.
.aiu.i.bm25FromPayload:{[idxDef;obj;rc]
    ok:.[{[rc;o]
        $[not 99h=type o;0b;
          not all `token`document`stats in key o;0b;
          not all 98h=type each o`token`document`stats;0b;
          rc=count o`document]};(rc;obj);{0b}];
    if[not ok;
        .aiu.log[`WARN;`load;"bm25 payload for ",string[idxDef`name]," has the wrong shape — rebuilding from its column"];
        :(::)];
    .aiu.i.bm25Wrap[idxDef;obj]};

// Legacy wrapper: build index from registry data (non-partitioned)
.aiu.buildIndex:{[db;tbl;idxDef]
    .aiu.i.buildIndexFromData[.aiu.registry[db][tbl][`data];idxDef]};

// ---- INCREMENTAL INDEX OPS via dictionary dispatch ----

// AIS-509 / AIS-519 (KXI-71546): append to a bm25 index, then repair
// `noccurs`. The vendor leaves noccurs NULL for every token first seen in the
// appended batch, which makes those tokens unsearchable — silently, with a
// success shape and an empty result. Everything else the append produces is
// already right (see the dispatch comment below).
//
// noccurs IS the document frequency, and the vendor's own postings list holds
// each document once per token, so `count each document` is that frequency
// even when a token repeats inside a single document (measured: a document
// containing a token twice keeps df 1). The repair is O(vocab), it is
// idempotent, and it stays correct if kx.ai ever fixes the defect — it would
// then recompute a column that is already right. The "j"$ cast is required:
// noccurs is 7h, and an int column compares UNEQUAL to a from-scratch build
// while printing identical values.
//
// Cost, measured 17 Sep (probe_shape509.q / probe_scale.q): a 100-row insert
// onto a 100k-document corpus was 299 ms under the v1.2.8 rebuild and is 3 ms
// here; a ten-batch 100k load was 1203 ms and is 195 ms. The rebuild was
// O(corpus) on EVERY insert, so a multi-batch load was quadratic in the
// corpus — the reason this is a v1.2.9 correctness-and-cost fix and not a
// tuning change.
.aiu.i.bm25AppendRepair:{[idx;k1;b1;v]
    o:.ai.bm25.put[idx;k1;b1;v];
    tt:o`token;
    @[o;`token;:;update noccurs:"j"$count each document from tt]};

// Incremental insert dispatch table. o: the index object; v: the new rows'
// column; e: the column BEFORE the append (both insert routes hand it over).
//
// AIS-509: bm25 APPENDS through .ai.bm25.put and repairs the ONE column the
// vendor leaves unset (.aiu.i.bm25AppendRepair below).
//
// v1.2.8 rebuilt the whole corpus on every insert instead, on the stated
// belief that an append "does not recompute the corpus statistics BM25 scores
// with (IDF, avgdl)". That belief was never checked against the index object
// and it is wrong. Measured 17 Sep: .ai.bm25.put DOES recompute the postings,
// the per-document lengths and the avgdl-derived denoms of every ALREADY
// PRESENT document on an append — over ten batches that move avgdl 14.6 ->
// 25.7 and slide the vocabulary, the appended object is byte-identical to a
// from-scratch build over the concatenated corpus. The index is dynamic.
// The only thing the vendor gets wrong is KXI-71546 / AIS-519, one column.
.aiu.i.incInsD:`hnsw`ivf`ivfpq`bm25!(
    {[o;v;e] @[o;`hnsw;:;.ai.hnsw.put[e;o`hnsw;v;o`metric;o`M;1%log o`M;o`efConstruction]]};
    {[o;v;e] @[o;`ivf;:;.ai.ivf.put[o`ivf;o`repPts;v;o`metric]]};
    {[o;v;e] @[o;`ivfpq;:;.ai.pq.ivf.put[o`ivfpq;v]]};
    {[o;v;e] @[o;`bm25;:;.aiu.i.bm25AppendRepair[o`bm25;o`k;o`b;v]]});

.aiu.i.incrementalInsert:{[idxObj;newVecs;existEmbs]
    typ:idxObj`type;
    $[typ in key .aiu.i.incInsD;.aiu.i.incInsD[typ][idxObj;newVecs;existEmbs];idxObj]};

// Incremental delete dispatch table
.aiu.i.incDelD:`hnsw`ivf`ivfpq!(
    {[o;ids] @[o;`hnsw;:;.ai.hnsw.del[o`hnsw;o`embs;o`metric;ids]]};
    {[o;ids] @[o;`ivf;:;.ai.ivf.del[o`ivf;ids]]};
    {[o;ids] @[o;`ivfpq;:;.ai.pq.ivf.del[o`ivfpq;ids]]});

// NOTE: Not wired into deleteData. HNSW .del marks nodes as deleted in the graph
// but expects the original embedding matrix to remain unchanged. Our architecture
// removes rows from the table (shifting positions), making incremental HNSW delete
// incompatible. Full rebuild via rebuildIndexes is used instead.
.aiu.i.incrementalDelete:{[idxObj;delIds]
    typ:idxObj`type;
    $[typ in key .aiu.i.incDelD;.aiu.i.incDelD[typ][idxObj;delIds];idxObj]};

// Incremental update dispatch table
.aiu.i.incUpdD:`hnsw`ivf`ivfpq!(
    {[o;ids;v] @[o;`hnsw;:;.ai.hnsw.upd[o`hnsw;o`embs;o`metric;ids;v;o`M;o`efConstruction]]};
    {[o;ids;v] @[o;`ivf;:;.ai.ivf.upd[o`ivf;ids;v]]};
    {[o;ids;v] @[o;`ivfpq;:;.ai.pq.ivf.upd[o`ivfpq;ids;v]]});

// NOTE: Not wired into updateData for same reason as incrementalDelete —
// HNSW .upd needs the original embedding matrix at stable positions.
// Full rebuild via rebuildIndexes is used instead.
.aiu.i.incrementalUpdate:{[idxObj;updIds;newVecs]
    typ:idxObj`type;
    $[typ in key .aiu.i.incUpdD;.aiu.i.incUpdD[typ][idxObj;updIds;newVecs];idxObj]};

// ---- INDEX REBUILD ----

// Full rebuild of all indexes for non-partitioned table (or global fallback)
.aiu.rebuildIndexes:{[db;tbl]
    tMeta:.aiu.registry[db][tbl];
    idxDefs:tMeta`indexes;
    if[0=count idxDefs;:()];
    data:tMeta`data;
    if[(0=count data) or 98h<>type data;
        .[`.aiu.registry;(db;tbl;`indexObjects);:;(`symbol$())!()]; :()];
    nms:idxDefs[;`name];
    objs:.aiu.i.buildIndexFromData[data] each idxDefs;
    .[`.aiu.registry;(db;tbl;`indexObjects);:;nms!objs]};

// ---- AIS-515: index-parameter setter ----
//
// The search-time knobs a running deployment tunes — hnsw efSearch (and
// mmapLevel, a persist/load-time property), ivf/ivfpq nprobe — used to be
// settable only by amending the registry's leaf object in place, which
// bypassed .aiu.i.validateIndexParams: the AIS-471 type rule never saw the
// value. The setter validates through the SAME function createTable calls,
// on a def carrying only the keys being set, so the messages are byte-
// identical (pinned in test_ai_utilities.q section 303). Build parameters
// (dims, metric, M, efConstruction, nclusters, nsplits, nbits) are refused
// by name — the index would have to be recreated. A set value lands on the
// def AND every live object (each partition of a partitioned table) by a
// whole-dict rebuild: the registry's indexObjects/partIndexes promote to a
// table when their dicts conform, and a deep-path key ADD on a promoted
// value signals 'mismatch (measured); a whole-value write at an existing
// path is safe. mmapLevel goes on the def only. Nothing is written to disk:
// the change is durable at the caller's next .aiu.persistTable (the
// envelope says persisted:0b); .aiu.i.persistMeta is never called on its
// own because it writes a rowCount the splay does not hold.
.aiu.i.settableParams:`hnsw`ivf`ivfpq`flat`qFlat`bm25!(`efSearch`mmapLevel;enlist `nprobe;enlist `nprobe;`$();`$();`$());
.aiu.i.buildParamsOf:`hnsw`ivf`ivfpq!(`dims`metric`M`efConstruction;`dims`metric`nclusters;`dims`metric`nclusters`nsplits`nbits);
// fresh top-level column buffers: the value is the same, the vectors are
// the caller's own (an attribute set on them cannot reach the registry)
.aiu.i.freshCols:{@[x;cols x;{x til count x}]};
// one index object of a (name!object) dict rebuilt with k set to v — the
// whole dict is rebuilt so a promoted dict-of-conforming-dicts (a table)
// re-promotes or de-promotes as the key sets now dictate
.aiu.i.idxObjSet:{[ios;nm;k;v] ks:key ios; ks!{[ios;nm;k;v;n] o:ios n; if[n=nm; o[k]:v]; o}[ios;nm;k;v] each ks};
.aiu.i.setParamErr:{[nm;typ;p]
    ok:.aiu.i.dget[.aiu.i.settableParams;typ;`$()];
    if[0=count ok; :"index ",string[nm],": a ",string[typ]," index has no settable parameter"];
    if[p in ok; :""];
    if[p in .aiu.i.dget[.aiu.i.buildParamsOf;typ;`$()]; :"index ",string[nm],": ",string[p]," is a build parameter — recreate the index"];
    "index ",string[nm],": ",string[p]," is not a parameter of a ",string[typ]," index"};
.aiu.setIndexParams:{[params]
    if[count e:.aiu.i.paramErr[params;`table`index`params]; :.aiu.err e];
    db:.aiu.i.dget[params;`database;`default];
    tbl:params`table; nm:params`index; prm:params`params;
    if[not db in key .aiu.registry; :.aiu.err "database ",string[db]," does not exist"];
    if[not tbl in key .aiu.registry db; :.aiu.err "Table name is not found"];
    if[not 99h=type prm; :.aiu.err "params must be a dictionary with symbol keys",.aiu.i.gotType prm];
    if[(0<count prm) and not 11h=type key prm; :.aiu.err "params must be a dictionary with symbol keys",.aiu.i.gotType prm];
    if[0=count prm; :.aiu.err "params names no parameter"];
    tMeta:.aiu.registry[db][tbl];
    defs:tMeta`indexes;
    nms:$[0=count defs;`symbol$();defs[;`name]];
    if[not nm in nms; :.aiu.err "index not found: ",string nm];
    i:nms?nm; idef:defs i; typ:idef`type;
    bad:{[nm;typ;p] .aiu.i.setParamErr[nm;typ;p]}[nm;typ] each key prm;
    if[count e:first bad where 0<count each bad; :.aiu.err e];
    // the SAME validator createTable runs, on a def that carries only the keys being set
    vdef:idef; vdef[`params]:prm;
    v:.aiu.i.validateIndexParams enlist vdef;
    if[not v`valid; :.aiu.err v`error];
    // the def: existing params upserted with the new values
    old:.aiu.i.dget[idef;`params;()!()]; if[not 99h=type old; old:()!()];
    nd:idef; nd[`params]:old,prm;
    defs:$[98h=type defs;{x} each defs;defs];
    defs:@[defs;i;:;nd];
    .[`.aiu.registry;(db;tbl;`indexes);:;defs];
    // the live objects: efSearch / nprobe reach every object now; mmapLevel is def-only
    live:key[prm] inter `efSearch`nprobe;
    {[db;tbl;nm;prm;k] v:prm k;
        ios:.aiu.registry[db][tbl]`indexObjects;
        if[nm in key ios; .[`.aiu.registry;(db;tbl;`indexObjects);:;.aiu.i.idxObjSet[ios;nm;k;v]]];
        pis:.aiu.registry[db][tbl]`partIndexes;
        if[0<count key pis;
            npis:key[pis]!{[pis;nm;k;v;pv] pio:pis pv; $[nm in key pio;.aiu.i.idxObjSet[pio;nm;k;v];pio]}[pis;nm;k;v] each key pis;
            .[`.aiu.registry;(db;tbl;`partIndexes);:;npis]];
        }[db;tbl;nm;prm] each live;
    applied:key[prm]!{$[x=`mmapLevel;`nextPersist;`live]} each key prm;
    .aiu.log[`INFO;`setIndexParams;"index ",string[nm]," on ",string[db],".",string[tbl],": ",(", " sv {string[x]," ",-3!y}'[key prm;value prm])," (durable at the next persistTable)"];
    .aiu.ok `database`table`index`params`applied`persisted!(db;tbl;nm;nd`params;applied;0b)};

// Build indexes for a single partition
.aiu.i.buildPartitionIndexes:{[db;tbl;pv]
    tMeta:.aiu.registry[db][tbl];
    idxDefs:tMeta`indexes;
    if[0=count idxDefs;:()];
    pdata:tMeta[`partData][pv];
    if[(0=count pdata) or 98h<>type pdata;:()];
    nms:idxDefs[;`name];
    objs:.aiu.i.buildIndexFromData[pdata] each idxDefs;
    .[`.aiu.registry;(db;tbl;`partIndexes;pv);:;nms!objs]};

// Rebuild all partition indexes (uses each; peach would lose side-effects)
.aiu.i.rebuildAllPartIndexes:{[db;tbl]
    pvs:.aiu.i.partValues[db;tbl];
    if[0=count pvs;:()];
    .aiu.i.buildPartitionIndexes[db;tbl] each pvs};

// ---- STREAMING TAIL (AIS-112) ----
//
// HNSW-indexed tables absorb inserts into a searchable exact-scan tail
// (the growing-segment pattern): the graph covers rows [0;tailWM), the
// tail is rows [tailWM;rowCount). insertData appends rows only — ack means
// landed AND searchable, because search unions the graph result with an
// exact flat scan of the tail (lossless; tail hits are exact distances).
// A chunked fold on .z.ts moves tail rows into the graph in the background,
// advancing tailWM only after each successful put.
//
// Row-shift safety: deleteData/updateData keep their existing full-rebuild
// semantics, and every full (re)build or persisted-index load sets
// tailWM = rows covered — so row ids never shift underneath a live
// watermark. Partitioned tables carry one watermark per partition per
// index (partition-local row ids are append-only; global offsets are
// recomputed per search as before).
//
// Persistence: persistTable folds the tail to completion first, so a
// persisted graph always covers rowCount (keeps the existing stale-index
// detection exact). Consequence: non-inMemory tables, which persist on
// every insert, effectively keep synchronous indexing; inMemory tables
// get the asynchronous tail.
//
// Knobs — pre-registered defaults, documented in ai_utilities_api.md;
// deliberately global (no per-dataset tuning):
//   .aiu.foldChunk    — calibration probe: the chunk folded on a scope's
//                       FIRST contact (no carried rate yet); afterwards
//                       every chunk — including a tick's first — is sized
//                       from the carried put-rate estimate with a progress
//                       floor of one row (AIS-125)
//   .aiu.foldTickMs   — timer interval when .aiu arms the timer itself
//   .aiu.foldBudgetMs — per-tick main-thread pause budget (AIS-117): each
//                       tick folds repeatedly, sizing chunks from the
//                       carried put-rate estimate, until the budget is
//                       spent or the tails drain. The budget — not a fixed
//                       row count — is the invariant, so graph absorption
//                       tracks the hardware at any dimension. Soft bound:
//                       overshoot is at most one mispredicted chunk.
//                       Together with foldTickMs it also sets the fold
//                       duty-cycle target (AIS-125): timer-driven folding
//                       may not exceed foldBudgetMs per foldTickMs of wall
//                       time, so a permanently backlogged fold leaves
//                       queries/IPC a guaranteed share of the main thread.
//                       0 recovers the fixed pre-AIS-117 behaviour (one
//                       foldChunk per tick, no duty cap).
//   .aiu.tailMax      — advisory tail-length threshold: inserts are still
//                       accepted above it (accept-and-degrade, matching
//                       Milvus semantics), a WARN is logged
// AIS-125 third-pass note: shorter fold slices (e.g. 20ms tick / 15ms
// budget) were prototyped to cut query wait behind fold slices, and
// REJECTED by measurement: every .ai.hnsw.put call carries an O(covered
// rows) cost that no wrapper change can remove — the locked put wrapper
// walks the full exist argument (~17ms at 950k x 1536-D) and returns a
// new graph, freeing the previous one (~O(nodes)). Under that per-call
// tax, budgets below ~58ms cannot sustain 1K vps absorption at the 950k
// x 1536-D tier, so 100/75 stays. Bounded-size index segments (which cap
// the per-call tax and the per-put graph cost) are the structural fix.
if[not `foldChunk in key `.aiu; .aiu.foldChunk:96];
if[not `foldTickMs in key `.aiu; .aiu.foldTickMs:100];
if[not `foldBudgetMs in key `.aiu; .aiu.foldBudgetMs:75];
if[not `tailMax in key `.aiu; .aiu.tailMax:0W];

// AIS-125 fourth pass: segmented HNSW. Every hnsw scope is a list of
// sealed segments plus one growing segment; the fold only ever touches
// the growing segment, so the .ai.hnsw.put per-call costs (exist-argument
// walk + old-graph free) and the per-row insert cost are capped at
// segment size instead of corpus size (measured: a 55-row put costs
// 5.6ms at 100k coverage vs ~25-30ms at 950k x 1536-D). The cap is a
// byte gate (rows x dims x 4), dims-aware like .aiu.flatShardBytes:
// 768MB = 131072-row segments at 1536-D, while corpora that already
// fold within budget at lower dims (e.g. SIFT-1M x 128-D = 512MB) stay
// monolithic and avoid the query fan-out tax. Per-segment top-n union
// at the same efSearch measured HIGHER recall@10 than the monolithic
// graph on real ground truth (+5-7pp; see SEGMENTED_HNSW_DESIGN.md).
// Hardware-dependent; calibration numbers in ai_utilities_api.md.
// Caveat: the put's exist walk is row-driven (~18-26us per 1k rows),
// so very low-dim corpora reach large per-call taxes before the byte
// gate splits them — lower the knob for huge low-dim streaming tables.
if[not `hnswSegBytes in key `.aiu; .aiu.hnswSegBytes:805306368];

// Segment cap in rows for a dims-wide f32 index (floored at one row)
.aiu.i.hnswSegCap:{[dims] 1|.aiu.hnswSegBytes div dims*4};

// AIS-129 mmapLevel: KDB.AI qHNSW semantics for restored hnsw stores.
// 0 = today's behavior (segmented gEmbs slices materialized at load,
// graphs in heap); 1 = vectors memory-mapped (per-sealed-segment side
// files written at persist, mapped once at load — NEVER sliced per
// query); 2 = graphs memory-mapped too (out-of-line graph files,
// payload type `hnswmm). Residency is the only thing that changes:
// results are bit-identical across levels. Per-index `mmapLevel param
// overrides this global default. Spec: MMAP_LEVEL_DESIGN.md.
if[not `mmapLevel in key `.aiu; .aiu.mmapLevel:0];

// AIS-132 walMode: WAL-style incremental durable ingest. A walMode table
// appends each acked insert batch to a per-table kdb+-native log file
// (<db>/<tbl>.wal — the tick.q pattern: set ()/hopen/enlist, replayed
// with -11!) BEFORE the ack returns: O(batch) durability instead of the
// whole-table re-persist of persisted mode (the AIS-112 consequence this
// replaces). persistTable stays the compaction point: fold-drain, atomic
// segment write, log truncate (the KX intraday flush+truncate pattern).
// Recovery = persisted segments + log-tail replay; entries carry the
// pre-append rowCount (baseRow) so replay is idempotent against a crash
// between the compaction swap and the truncate. Spec: WAL_DESIGN.md.
//   .aiu.walMode   — global default for createTable's walMode option
//   .aiu.walSync   — ack-time media-sync policy: `os (default: write(2)
//                    completes before ack, media write-out delegated to
//                    the OS flusher — kill -9 durable, kdb-tick/-l class),
//                    `interval (plus sync(2) on the ack path when
//                    walSyncMs has elapsed since the last sync), `batch
//                    (sync(2) before every ack). q exposes no per-file
//                    fsync; sync(2) is whole-FS (measured ~50-93ms) and
//                    on macOS initiates rather than awaits write-out —
//                    stated classes, not oversold.
//   .aiu.walSyncMs — `interval cadence in ms
if[not `walMode in key `.aiu; .aiu.walMode:0b];
if[not `walSync in key `.aiu; .aiu.walSync:`os];
if[not `walSyncMs in key `.aiu; .aiu.walSyncMs:1000];

.aiu.i.walHandles:(`$())!`int$();  / `db.tbl -> open append handle
.aiu.i.walLastSync:0Np;            / last sync(2) (interval/batch modes)
.aiu.i.walReplaying:0b;            / replay in progress: no re-append
.aiu.i.walCtx:();                  / (db;tbl) being replayed (identity check)
.aiu.i.walSkip:0b;                 / replay aborted (gap/mismatch): skip rest

// AIS-135 generation tag: `db.tbl -> compaction generation. The persisted
// image's aiumeta carries the generation it was written under; every wal
// entry carries the generation it was appended under; replay skips
// entries older than the image's generation. This makes a crash between
// the compaction swap and the wal truncate harmless by construction —
// deletes break the append-only invariant the baseRow count guard
// assumes, so stale pre-compaction entries would otherwise resurrect or
// duplicate rows. Kept OUTSIDE tMeta (like walHandles): tMeta key sets
// must conform across constructors (the AIS-113 'mismatch lesson).
.aiu.i.walGens:(`$())!`long$();
.aiu.i.walGen:{[db;tbl] 0^.aiu.i.walGens ` sv (db;tbl)};

.aiu.i.walPath:{[db;tbl] `$string[.aiu.dbPath db],"/",string[tbl],".wal"};

// Cached append handle; a fresh log opens with a walMeta identity entry.
// AIS-450: the identity entry deliberately does NOT carry .aiu.COMMIT — a
// fourth argument would turn every pre-1.2.7 log's three-element entry
// into a PROJECTION at replay (the identity guard silently skipped), and
// the log is a transient tail of a table whose aiumeta already names the
// build. The commit lives in aiumeta only.
.aiu.i.walOpen:{[db;tbl]
    k:` sv (db;tbl);
    if[k in key .aiu.i.walHandles; :.aiu.i.walHandles k];
    p:.aiu.i.walPath[db;tbl];
    fresh:()~key p;
    if[fresh; p set ()];
    h:hopen p;
    .aiu.i.walHandles[k]:h;
    if[fresh; h enlist (`.aiu.i.walMeta;db;tbl;.aiu.VERSION)];
    h};

// Close the cached handle (keep the file)
.aiu.i.walClose:{[db;tbl]
    k:` sv (db;tbl);
    if[k in key .aiu.i.walHandles;
        @[hclose;.aiu.i.walHandles k;::];
        .aiu.i.walHandles:.aiu.i.walHandles _ k]};

.aiu.i.walCloseAll:{[]
    {@[hclose;x;::]} each value .aiu.i.walHandles;
    .aiu.i.walHandles:(`$())!`int$()};

// Truncate = close + delete; the next durable insert starts a fresh log
.aiu.i.walTruncate:{[db;tbl]
    .aiu.i.walClose[db;tbl];
    @[hdel;.aiu.i.walPath[db;tbl];::]};

// Append one acked batch; 1b iff the log write completed
.aiu.i.walAppend:{[db;tbl;base;payload]
    h:.[.aiu.i.walOpen;(db;tbl);{[e] .aiu.log[`WARN;`wal;"wal open failed: ",e];0N}];
    if[null h; :0b];
    @[{x enlist y;1b}[h];(`.aiu.i.walUpd2;db;tbl;base;payload;.aiu.i.walGen[db;tbl]);
        {[e] .aiu.log[`WARN;`wal;"wal append failed: ",e];0b}]};

.aiu.i.walSyncNow:{[]
    @[system;"sync";{[e] .aiu.log[`WARN;`wal;"sync(2) failed: ",e]}];
    .aiu.i.walLastSync:.z.p};

// Ack-path media-sync per .aiu.walSync; `interval starts its clock on the
// first durable ack (no sync stall) and syncs once the cadence elapses
.aiu.i.walSyncPolicy:{[]
    s:.aiu.walSync;
    if[s~`batch; :.aiu.i.walSyncNow[]];
    if[s~`interval;
        $[null .aiu.i.walLastSync; .aiu.i.walLastSync:.z.p;
          .aiu.walSyncMs<=1e-6*.z.p-.aiu.i.walLastSync; .aiu.i.walSyncNow[];
          ::]];
    };

// Durable-ack finisher for insertData: log append (or replay no-op) ->
// sync policy -> fold arm -> envelope. A failed append falls back to the
// old whole-table durable path so the ack never silently loses coverage.
.aiu.i.walFinish:{[db;tbl;base;payload;nf]
    // AIS-428: `base` is the pre-append row count, so total-base is the
    // rows the table actually gained — `count payload` was a dictionary's
    // KEY count. `nf` is insertData's null-fill report, carried through so
    // the durable ack says the same thing the persisted one does.
    total:count .aiu.registry[db][tbl][`data];
    n:total-base;
    if[.aiu.i.walReplaying;
        .aiu.i.tailArm[db;tbl];
        :.aiu.ok `rows_inserted`total_rows`persisted`durable`nullFilled!(n;total;0b;1b;nf)];
    if[.aiu.i.walAppend[db;tbl;base;payload];
        .aiu.i.walSyncPolicy[];
        .aiu.i.tailArm[db;tbl];
        :.aiu.ok `rows_inserted`total_rows`persisted`durable`nullFilled!(n;total;0b;1b;nf)];
    .aiu.i.walClose[db;tbl];
    .aiu.log[`WARN;`wal;"wal append failed for ",string[tbl]," — falling back to full persist"];
    pRes:.aiu.persistTable[db;tbl];
    .aiu.i.tailArm[db;tbl];
    // AIS-425: the fallback's ack is the flag the WRITE produced. The old
    // test was pRes[`success], and persistTableCore answers success:1b
    // with persisted:0b whenever there was nothing to write — which would
    // have acked persisted:1b durable:1b over an image that was never
    // written. Nothing written is a FAILED durable ack, not a durable one.
    $[.aiu.i.persistedFlag pRes;
        .aiu.ok `rows_inserted`total_rows`persisted`durable`nullFilled!(n;total;1b;1b;nf);
        .aiu.err "durable ack failed: wal append and fallback persist both failed: ",
            $[0<count pRes`error;pRes`error;"the fallback persist wrote nothing"]]};

// Replay entry: identity guard for a copied/renamed log file
.aiu.i.walMeta:{[db;tbl;ver]
    if[not (db;tbl)~.aiu.i.walCtx;
        .aiu.i.walSkip:1b;
        .aiu.log[`ERROR;`wal;"wal identity mismatch: log names ",string[db],".",string[tbl]," — replay stopped"]];
    };

// Replay entry: baseRow-guarded batch apply. Covered entries (compaction
// crash window) are skipped; a contiguous entry routes through insertData
// (full validation, same O(batch) append, walReplaying suppresses the
// re-append); anything else is a gap — stop, never regress the image.
.aiu.i.walApply:{[db;tbl;base;payload]
    cur:count .aiu.registry[db][tbl][`data];
    if[(base+count payload)<=cur; :()];
    if[not base=cur;
        .aiu.i.walSkip:1b;
        .aiu.log[`ERROR;`wal;"wal replay gap: entry baseRow ",string[base]," vs ",string[cur]," rows — replay stopped"];
        :()];
    r:.aiu.insertData `database`table`payload!(db;tbl;payload);
    if[not r`success;
        .aiu.i.walSkip:1b;
        .aiu.log[`ERROR;`wal;"wal replay insert failed: ",r`error]];
    };

// Legacy (pre-generation, 1.1.0) entry: identity + baseRow guards only
.aiu.i.walUpd:{[db;tbl;base;payload]
    if[.aiu.i.walSkip; :()];
    if[not (db;tbl)~.aiu.i.walCtx;
        .aiu.i.walSkip:1b;
        .aiu.log[`ERROR;`wal;"wal entry for ",string[db],".",string[tbl]," does not match replaying table — replay stopped"];
        :()];
    .aiu.i.walApply[db;tbl;base;payload]};

// AIS-135 generation-tagged entry: an entry appended under an older
// generation than the loaded image's is already compacted into it (the
// delete-compaction crash window) — skip it. Current-generation entries
// fall through to the baseRow secondary guard (unchanged: the
// insert-compaction window stays covered exactly as before).
.aiu.i.walUpd2:{[db;tbl;base;payload;gen]
    if[.aiu.i.walSkip; :()];
    if[not (db;tbl)~.aiu.i.walCtx;
        .aiu.i.walSkip:1b;
        .aiu.log[`ERROR;`wal;"wal entry for ",string[db],".",string[tbl]," does not match replaying table — replay stopped"];
        :()];
    if[gen<.aiu.i.walGen[db;tbl]; :()];
    .aiu.i.walApply[db;tbl;base;payload]};

// Recovery: called by loadTable after the persisted image + indexes load.
// Torn tail (crash mid-write = unacked by definition) is trimmed to the
// good prefix; a non-log file is moved aside to .bad and the persisted
// image served.
.aiu.i.walReplay:{[db;tbl]
    p:.aiu.i.walPath[db;tbl];
    if[()~key p; :()];
    chk:@[{-11!(-2;x)};p;{`CORRUPT}];
    if[`CORRUPT~chk;
        .aiu.log[`ERROR;`wal;"wal for ",string[tbl]," is not a valid log — moved to .bad; serving persisted image"];
        @[{system "mv ",(1_string x 0)," ",1_string x 1};(p;`$string[p],".bad");::];
        :()];
    n:$[0>type chk; chk;
        [.aiu.log[`WARN;`wal;"wal torn tail for ",string[tbl],": trimming ",string[hcount[p]-chk 1]," bytes (unacked)"];
         gb:read1 (p;0;chk 1); p 1: gb; first chk]];
    if[0=n; :()];
    .aiu.i.walReplaying:1b;
    .aiu.i.walCtx:(db;tbl);
    .aiu.i.walSkip:0b;
    // -11! routes each record through .z.ps when one is defined — under the
    // gateway's IPC lockdown that silently drops the replay. Clear .z.ps for
    // the duration so entries execute via value, then restore it.
    ps:@[get;`.z.ps;{[e] `NONE}];
    if[not `NONE~ps; @[{system "x .z.ps"};`;::]];
    @[{-11!(x 0;x 1)};(n;p);{[e] .aiu.log[`ERROR;`wal;"wal replay aborted: ",e]}];
    if[not `NONE~ps; .z.ps:ps];
    .aiu.i.walReplaying:0b;
    .aiu.i.walCtx:();
    .aiu.i.tailArm[db;tbl];
    };

// Effective mmapLevel for an index definition: param else global,
// anything outside 0 1 2 treated as 0
.aiu.i.mmapLevelFor:{[idxDef]
    prm:.aiu.i.dget[idxDef;`params;()!()];
    lv:$[99h=type prm;.aiu.i.dget[prm;`mmapLevel;.aiu.mmapLevel];.aiu.mmapLevel];
    lv:@[{`long$x};lv;0N];
    $[lv in 0 1 2j;lv;0j]};

// Tables with a pending fold: list of (db;tbl) pairs
.aiu.i.foldPending:();
.aiu.i.timerArmed:0b;
.aiu.i.ourZts:{.aiu.i.foldTick x};  / the handler we install; stable value so clobbering is detectable
.aiu.i.prevZts:(::);       / prior .z.ts handler (:: = none)
.aiu.i.prevZtsActive:0b;   / was \t already running when prevZts was captured — chain it only then
.aiu.i.weSetInterval:0b;   / we started the timer (\t was 0) and must stop it again
.aiu.i.foldErrs:(`$())!`long$();  / scope key -> consecutive fold errors
.aiu.i.foldStalled:`$();   / scope keys deregistered after repeated errors (retried on unstall)
.aiu.i.tailWarned:();      / (db;tbl) currently logged above tailMax (warn once per crossing)
.aiu.i.foldErrMax:3;       / consecutive errors before a scope falls back / stalls

// Fold pacing state (AIS-117 adaptive fold + AIS-125 fairness at scale).
// foldRates persists ACROSS ticks (AIS-125): the foldChunk floor is only a
// first-contact calibration probe per scope; after that every pass —
// including a tick's first — is sized from the carried rows/ms estimate,
// so total tick work tracks the budget even where one blind floor chunk
// costs most of it (measured ~51ms per 96 rows at 950k x 1536-D).
// The stale-rate hazard that made AIS-117 reject persistence (drop +
// re-create at another dimension inheriting a huge chunk) is closed
// structurally: createTable/deleteTable clear the table's carried rates
// via .aiu.i.foldRateClear.
.aiu.i.tickT0:0p;                     / tick start
.aiu.i.tickLim:0j;                    / pause budget in ns
.aiu.i.foldRates:(`$())!`float$();    / scope key -> carried rows/ms estimate (EMA)
.aiu.i.tickSkip:`$();                 / scopes errored this tick (retried next tick)
.aiu.i.tickFolded:0b;                 / did the last pass fold anything
.aiu.i.tickEnd:0Np;                   / end of the last fold tick (0Np = none yet)
.aiu.i.foldDebtMs:0f;                 / main-thread free time owed before the next timer fold

// One symbol per fold scope: db.tbl.pv.nm (db/tbl names cannot contain '.',
// so the db.tbl. prefix is unambiguous)
.aiu.i.scopeKey:{[db;tbl;pv;nm] ` sv (db;tbl;pv;nm)};

// Pending-fold scopes for a table: list of (pv;idxName;behind) triples for
// hnsw indexes whose graph is behind the data. pv is ` for the
// non-partitioned indexObjects scope (` cannot collide with a real
// partition value: validPartVal rejects the empty symbol).
.aiu.i.tailScopes:{[db;tbl]
    tMeta:.aiu.registry[db][tbl];
    if[not 99h=type tMeta;:()];
    one:{[data;io;pv]
        raze {[data;io;pv;nm]
            o:io nm;
            if[not 99h=type o;:()];
            if[not `hnsw~.aiu.i.dget[o;`type;`];:()];
            behind:count[data]-.aiu.i.dget[o;`tailWM;count data];
            $[behind>0;enlist (pv;nm;behind);()]
        }[data;io;pv] each key io};
    scopes:();
    if[0<count tMeta`indexObjects; scopes,:one[tMeta`data;tMeta`indexObjects;`]];
    pi:tMeta`partIndexes;
    if[0<count pi;
        scopes,:raze {[tMeta;one;pv] one[tMeta[`partData]pv;tMeta[`partIndexes]pv;pv]}[tMeta;one] each key pi];
    scopes};

// Fold one chunk of one hnsw index (pv=` for the non-partitioned scope).
// chunk caps rows folded this call (pass 0W to drain the whole tail in one put).
// Returns `done (no tail), `more (tail remains), `err (put failed —
// watermark NOT advanced).
// Maintains the gEmbs prefix cache: the exact embedding slice the graph
// covers, extended O(chunk) per fold so searches never pay an O(wm) slice.
.aiu.i.foldOneIdx:{[db;tbl;pv;nm;chunk]
    tMeta:.aiu.registry[db][tbl];
    part:not pv~`;
    idxObj:$[part;tMeta[`partIndexes][pv][nm];tMeta[`indexObjects][nm]];
    if[not 99h=type idxObj;:`done];
    data:$[part;tMeta[`partData]pv;tMeta`data];
    total:count data;
    wm:.aiu.i.dget[idxObj;`tailWM;total];
    if[wm>=total;:`done];
    embs:data idxObj`column;
    // AIS-125 fourth pass: the fold only ever touches the growing segment
    // [segStart;wm); sealed segments are immutable. Chunks are additionally
    // capped at the seal boundary so no put's exist argument ever exceeds
    // the segment cap, and a growing segment that reaches the cap is sealed
    // (pure bookkeeping — no graph work) with a fresh empty one started.
    segStart:`long$.aiu.i.dget[idxObj;`segStart;0];
    cap:.aiu.i.hnswSegCap `long$.aiu.i.dget[idxObj;`dims;count first embs];
    grown:wm-segStart;
    if[grown>=cap;
        // at/over cap before folding (a legacy monolith's first fold, or
        // the knob lowered at runtime): seal without a put
        sExist:.aiu.i.dget[idxObj;`gEmbs;::];
        // class-check, never (::)~: on a restored table sExist is the mapped
        // splayed column and q materializes a mapped anymap to match it
        // (O(mapped bytes)); 101h catches exactly the dget-absent sentinel
        if[(101h=type sExist) or not grown=count sExist; sExist:embs segStart+til grown];
        idxObj[`segs]:.aiu.i.dget[idxObj;`segs;()],enlist `hnsw`start`len`gEmbs!(idxObj`hnsw;segStart;grown;sExist);
        idxObj[`hnsw]:();
        idxObj[`gEmbs]:();
        idxObj[`segStart]:wm;
        path:$[part;(db;tbl;`partIndexes;pv;nm);(db;tbl;`indexObjects;nm)];
        .[`.aiu.registry;path;:;idxObj];
        :`more];
    exist:.aiu.i.dget[idxObj;`gEmbs;::];
    fresh:(101h=type exist) or not grown=count exist;   / class-check: (::)~ a mapped gEmbs materializes it
    if[fresh; exist:$[grown=0;();embs segStart+til grown]];
    k:chunk&(cap-grown)&total-wm;
    newV:embs wm+til k;
    g:@[{.ai.hnsw.put[x 0;x 1;x 2;x 3;x 4;1%log x 4;x 5]};
        (exist;idxObj`hnsw;newV;idxObj`metric;idxObj`M;idxObj`efConstruction);
        {[e] .aiu.log[`WARN;`fold;"fold put failed (watermark held): ",e];`FOLDERR}];
    if[`FOLDERR~g;:`err];
    // Advance the watermark only after the successful put. Replace the whole
    // idxObj at its name path with an identical key-set (promotion-safe),
    // then extend the gEmbs cache O(chunk) by in-place amend-append
    // (AIS-125 third pass): the old exist,newV rebuild copied every covered
    // row's pointer per fold call — an O(wm) cost that dominated small
    // chunks at 15ms slices (measured 8.8ms per call at wm=300k) and
    // collapsed the carried-rate estimate. Every local reference is dropped
    // before the append so it cannot trigger copy-on-write. A fresh or
    // mismatched cache (first contact; a prior failed append) is stored as
    // the rebuilt full slice instead; searches ignore a cache whose length
    // mismatches the watermark, so any failure between the two registry
    // writes self-heals on the next fold.
    path:$[part;(db;tbl;`partIndexes;pv;nm);(db;tbl;`indexObjects;nm)];
    if[cap<=grown+k;
        // this put filled the segment exactly (k was capped at the
        // boundary): seal it — the sealed gEmbs is the one O(segment)
        // pointer copy paid per seal — and start an empty growing segment
        idxObj[`segs]:.aiu.i.dget[idxObj;`segs;()],enlist `hnsw`start`len`gEmbs!(g;segStart;grown+k;exist,newV);
        idxObj[`hnsw]:();
        idxObj[`tailWM]:wm+k;
        idxObj[`gEmbs]:();
        idxObj[`segStart]:wm+k;
        .[`.aiu.registry;path;:;idxObj];
        :$[wm+k<total;`more;`done]];
    idxObj[`hnsw]:g;
    idxObj[`tailWM]:wm+k;
    if[fresh; idxObj[`gEmbs]:exist];
    .[`.aiu.registry;path;:;idxObj];
    idxObj:0b; tMeta:0b; exist:0b; data:0b;
    @[{.[`.aiu.registry;x 0;,;x 1]};(path,`gEmbs;newV);
        {[e] .aiu.log[`WARN;`fold;"gEmbs append failed (stale cache; rebuilt on next fold): ",e]}];
    $[wm+k<total;`more;`done]};

// Drain all tails of a table synchronously (fold-before-persist) — one put
// per index, not timer-sized chunks. A failure falls back to a full rebuild
// of the affected side. Stalled scopes are retried here: persist must never
// write a graph that silently under-covers rowCount.
.aiu.i.foldDrain:{[db;tbl]
    .aiu.i.foldUnstall[db;tbl];
    while[0<count sc:.aiu.i.tailScopes[db;tbl];
        rs:{[db;tbl;s] .aiu.i.foldOneIdx[db;tbl;s 0;s 1;0W]}[db;tbl] each sc;
        if[any `err~/:rs;
            .aiu.log[`WARN;`fold;"fold drain failed for ",string[tbl]," — full rebuild"];
            $[.aiu.i.isPartitioned[db;tbl];.aiu.i.rebuildAllPartIndexes[db;tbl];.aiu.rebuildIndexes[db;tbl]];
            :()]];
    };

// Clear stall/error state for a table (new data or an explicit drain is a
// fresh chance for scopes parked after repeated fold failures).
.aiu.i.foldUnstall:{[db;tbl]
    pfx:string[db],".",string[tbl],".";
    .aiu.i.foldStalled:.aiu.i.foldStalled where not (string .aiu.i.foldStalled) like\: pfx,"*";
    ks:key .aiu.i.foldErrs;
    ks:ks where (string ks) like\: pfx,"*";
    {.aiu.i.foldErrs[x]:0} each ks};

// Clear carried fold-rate estimates for a table's scopes (AIS-125): a
// re-created table — possibly at another dimension — must never inherit a
// stale throughput estimate and blow the pause budget with one huge chunk
// (the hazard that made AIS-117 keep rates per-tick). Called from
// createTable and deleteTable.
.aiu.i.foldRateClear:{[db;tbl]
    pfx:string[db],".",string[tbl],".";
    ks:key .aiu.i.foldRates;
    keep:ks where not (string ks) like\: pfx,"*";
    .aiu.i.foldRates:keep!.aiu.i.foldRates keep};

// Timer arm/disarm: compose with any existing .z.ts, never clobber, and
// survive being clobbered ourselves (host code may assign .z.ts at any
// time; armTimer runs on every insert with a pending tail, so we detect a
// foreign handler and re-chain it). If the timer is off we start it at
// foldTickMs and stop it when done; if something else is already driving
// \t we keep its interval. A prior handler is chained on each tick only
// if its timer was actually running when we captured it — a dormant
// handler (defined but \t 0) is preserved untouched and restored on disarm.
.aiu.i.armTimer:{[]
    cur:@[value;`.z.ts;{[e] (::)}];
    if[.aiu.i.timerArmed and cur~.aiu.i.ourZts; :()];
    if[not cur~.aiu.i.ourZts;
        // first arm, or a foreign handler replaced ours: it becomes the
        // chained prev (active if a timer is currently running)
        .aiu.i.prevZts:cur;
        .aiu.i.prevZtsActive:0<system"t"];
    .z.ts:.aiu.i.ourZts;
    if[0=system"t";
        .aiu.i.weSetInterval:1b;
        system "t ",string .aiu.foldTickMs];
    .aiu.i.timerArmed:1b};

.aiu.i.disarmTimer:{[]
    if[not .aiu.i.timerArmed;:()];
    cur:@[value;`.z.ts;{[e] (::)}];
    if[cur~.aiu.i.ourZts;
        // only restore/stop what is still ours — if a foreign handler owns
        // .z.ts now, leave it (and any timer it relies on) alone
        if[.aiu.i.weSetInterval; system"t 0"];
        $[(::)~.aiu.i.prevZts;
            @[{system"x .z.ts"};`;::];
            .z.ts:.aiu.i.prevZts]];
    .aiu.i.weSetInterval:0b;
    .aiu.i.prevZts:(::);
    .aiu.i.prevZtsActive:0b;
    .aiu.i.timerArmed:0b};

// Chunk size for one fold of one scope this tick: as many rows as the
// scope's carried rows/ms estimate times its share of the remaining pause
// budget predicts, floored at ONE row (AIS-125 — the budget, not the
// foldChunk floor, is the invariant; at 950k x 1536-D one 96-row chunk
// costs ~50ms, several times the default budget — tolerated once per
// scope as the first-contact calibration probe). A scope with no estimate yet
// folds the foldChunk calibration probe; foldBudgetMs:0 (legacy fixed
// mode) always folds exactly foldChunk. remainNs is shared across the nsc
// scopes still in this pass so one hot table cannot starve the others
// within a tick.
.aiu.i.foldSize:{[k;remainNs;nsc]
    if[0=.aiu.i.tickLim; :.aiu.foldChunk];
    rate:$[k in key .aiu.i.foldRates;.aiu.i.foldRates k;0n];
    $[null rate;.aiu.foldChunk;1|`long$rate*(1e-6*remainNs)%nsc]};

// Fold one sized chunk of one scope (AIS-117). On success, reset the error
// count and fold the measured rows/ms into the scope's carried throughput
// estimate (mean of previous estimate and latest observation — the latest
// put ran on the current graph so it dominates quickly; the estimate now
// persists across ticks, AIS-125). On `err, keep the AIS-113 semantics
// exactly — .aiu.i.foldErrMax consecutive ERRORED TICKS trigger one
// protected full rebuild, then a stall — and exclude the scope from further
// passes this tick so multi-pass folding cannot accelerate the strike count.
.aiu.i.foldScope:{[isFirst;db;tbl;nsc;s]
    k:.aiu.i.scopeKey[db;tbl;s 0;s 1];
    remain:.aiu.i.tickLim-`long$.z.p-.aiu.i.tickT0;
    // AIS-140 F9: in budget mode the pass-1 exemption applied to EVERY
    // scope, so N fresh scopes gave a sustained pause of budget +
    // (N-1) puts. Budget mode (tickLim>0) now stops when the budget is
    // spent — the tick's first scope still always folds (remain starts
    // positive), preserving progress and the N=1 path byte-for-byte.
    // Legacy fixed mode (tickLim=0) keeps the pass-1 exemption: its
    // remain is never positive, pass 1 IS its whole tick.
    if[(remain<=0) and ((not isFirst) or 0<.aiu.i.tickLim);:()];
    chunk:.aiu.i.foldSize[k;0|remain;nsc];
    s0:.z.p;
    r:.aiu.i.foldOneIdx[db;tbl;s 0;s 1;chunk];
    if[not r~`err;
        .aiu.i.foldErrs[k]:0;
        .aiu.i.tickFolded:1b;
        elMs:1e-6*`long$.z.p-s0;
        obs:(chunk&s 2)%elMs|0.005;
        .aiu.i.foldRates[k]:$[k in key .aiu.i.foldRates;0.5*obs+.aiu.i.foldRates k;obs];
        :()];
    .aiu.i.tickSkip,:k;
    n:1+0^.aiu.i.foldErrs k;
    .aiu.i.foldErrs[k]:n;
    if[n>=.aiu.i.foldErrMax;
        .aiu.i.foldErrs[k]:0;
        reb:@[{$[.aiu.i.isPartitioned . x;.aiu.i.rebuildAllPartIndexes . x;.aiu.rebuildIndexes . x];1b};(db;tbl);0b];
        if[not reb;
            .aiu.log[`ERROR;`fold;"fold stalled for ",string[k]," after ",string[n]," failures and a failed rebuild — parked until new data arrives; searches remain exact via the tail"];
            .aiu.i.foldStalled,:k]]};

// One pass over one pending table: fold at most one sized chunk per live
// scope. Stalled scopes are filtered as before (a table with only stalled
// scopes leaves the pending list); scopes that errored earlier THIS tick are
// skipped but keep the table pending for the next tick.
.aiu.i.foldPass:{[isFirst;dbtbl]
    db:dbtbl 0; tbl:dbtbl 1;
    alive:$[db in key .aiu.registry;tbl in key .aiu.registry db;0b];
    sc:$[alive;.aiu.i.tailScopes[db;tbl];()];
    sc:sc where not {[db;tbl;s] .aiu.i.scopeKey[db;tbl;s 0;s 1] in .aiu.i.foldStalled}[db;tbl] each sc;
    if[0=count sc;
        .aiu.i.foldPending:.aiu.i.foldPending except enlist dbtbl;
        .aiu.i.tailWarned:.aiu.i.tailWarned except enlist dbtbl; :()];
    sc:sc where not {[db;tbl;s] .aiu.i.scopeKey[db;tbl;s 0;s 1] in .aiu.i.tickSkip}[db;tbl] each sc;
    if[0=count sc;:()];
    .aiu.i.foldScope[isFirst;db;tbl;count sc] each sc;
    if[0=count .aiu.i.tailScopes[db;tbl];
        .aiu.i.foldPending:.aiu.i.foldPending except enlist dbtbl;
        .aiu.i.tailWarned:.aiu.i.tailWarned except enlist dbtbl]};

// Is the duty-cycle cap active? Target fold duty is foldBudgetMs of every
// foldTickMs of wall time; the cap is meaningless when the budget covers
// the whole interval and disabled in legacy fixed mode (foldBudgetMs:0).
.aiu.i.dutyOn:{(0<.aiu.foldBudgetMs) and .aiu.foldBudgetMs<.aiu.foldTickMs};

// Timer tick: chain the prior (active) handler, then fold pending tails
// under the per-tick pause budget (AIS-117). Every pass folds chunks sized
// from the scope's carried throughput estimate (first contact folds one
// foldChunk calibration probe) and passes repeat while budget remains and
// tails are non-empty (AIS-117/125). Runs on the q main thread only (.ai
// graph mutation is not thread-safe); between ticks the thread is free for
// queries/IPC.
//
// Duty-cycle cap (AIS-125): a tick that folded for D ms owes queries
// D*(1-duty)/duty ms of free main-thread time, accumulated in foldDebtMs
// (duty = foldBudgetMs%foldTickMs). A TIMER-driven tick arriving before
// the gap since the last fold has paid the debt down folds nothing, so
// sustained backlog can never push fold occupancy past the duty target —
// diagnosed at 950k x 1536-D: without the cap, back-to-back 80-104ms ticks
// left 1-8ms gaps per 100ms interval (92%+ occupancy) and IPC queries
// starved to single-digit retention. Surplus free time banks up to one
// foldTickMs of credit so the timer's coarse granularity does not
// overcorrect below the target. Manual foldTick[] calls (tests, drain
// paths) bypass the cap: x is the timer's timestamp only when .z.ts fired.
.aiu.i.foldTick:{[x]
    if[.aiu.i.prevZtsActive and not (::)~.aiu.i.prevZts;
        @[.aiu.i.prevZts;x;{[e] .aiu.log[`WARN;`fold;"chained .z.ts handler failed: ",e]}]];
    if[0=count .aiu.i.foldPending; .aiu.i.disarmTimer[]; :()];
    timer:not (::)~x;
    gap:$[null .aiu.i.tickEnd;0w;1e-6*`long$.z.p-.aiu.i.tickEnd];
    if[timer and .aiu.i.dutyOn[] and .aiu.i.foldDebtMs>gap; :()];
    .aiu.i.tickT0:.z.p;
    .aiu.i.tickLim:`long$1e6*0|.aiu.foldBudgetMs;
    .aiu.i.tickSkip:`$();
    isFirst:1b;
    go:1b;
    while[go;
        .aiu.i.tickFolded:0b;
        .aiu.i.foldPass[isFirst] each .aiu.i.foldPending;
        isFirst:0b;
        go:.aiu.i.tickFolded and (0<count .aiu.i.foldPending) and .aiu.i.tickLim>`long$.z.p-.aiu.i.tickT0];
    // AIS-140 F9: rotate the pending list so tables past the budget
    // cut-off this tick are first in line next tick (guarded: a single
    // pending table sees no change)
    if[1<count .aiu.i.foldPending;
        .aiu.i.foldPending:1 rotate .aiu.i.foldPending];
    if[timer;
        .aiu.i.foldDebtMs:$[.aiu.i.dutyOn[];
            (neg[.aiu.foldTickMs]|.aiu.i.foldDebtMs-gap)
                +(1e-6*`long$.z.p-.aiu.i.tickT0)*(.aiu.foldTickMs-.aiu.foldBudgetMs)%.aiu.foldBudgetMs;
            0f]];
    .aiu.i.tickEnd:.z.p;
    if[0=count .aiu.i.foldPending; .aiu.i.disarmTimer[]]};

// Register a table for background folding if it has a pending tail
// (called at the end of insertData, after any fold-before-persist).
// tailMax is advisory accept-and-degrade: WARN once per crossing.
.aiu.i.tailArm:{[db;tbl]
    .aiu.i.foldUnstall[db;tbl];
    sc:.aiu.i.tailScopes[db;tbl];
    if[0=count sc;:()];
    behind:max sc[;2];
    warned:any .aiu.i.tailWarned~\:(db;tbl);
    if[(behind>.aiu.tailMax) and not warned;
        .aiu.log[`WARN;`tail;"tail length ",string[behind]," exceeds tailMax ",string[.aiu.tailMax]," — accepted; query cost degrades until the fold catches up"];
        .aiu.i.tailWarned,:enlist (db;tbl)];
    if[warned and behind<=.aiu.tailMax;
        .aiu.i.tailWarned:.aiu.i.tailWarned except enlist (db;tbl)];
    if[not any .aiu.i.foldPending~\:(db;tbl);
        .aiu.i.foldPending,:enlist (db;tbl)];
    .aiu.i.armTimer[]};

// Exact scan of tail rows [wm;count embs): flat search over the tail
// slice, ids mapped back to the caller's id space. filterIds are in the
// same (partition-local or global) id space as embs.
.aiu.i.tailScan:{[embs;qv;n;metric;wm;filterIds]
    total:count embs;
    tailIds:$[0<count filterIds;
        `long$asc distinct filterIds where filterIds within (wm;total-1);
        wm+til total-wm];
    if[0=count tailIds;:(();())];
    r:.aiu.i.flatScan[embs tailIds;qv;n&count tailIds;metric];
    (r 0;tailIds r 1)};

// ---- METADATA PERSISTENCE & RECOVERY ----

// AIS-297: the "cols + count" fingerprint PERSIST_HARDENING_DESIGN.md
// specifies, made real. It was the comma-joined column names alone (no row
// count, no digest) and nothing read it. md5 of
// "<comma-joined column names>,<rowCount>" — deliberately lightweight: it
// catches a structural disagreement between the metadata and the image
// (a column added, dropped or renamed, a row count that moved), not a
// bit flip. The per-file bit-level checks are AIS-343's.
.aiu.i.metaHash:{[cs;rc] md5 ($[0=count cs;"";"," sv string cs]),",",string rc};

// AIS-297: ONE builder for the aiumeta dictionary. Two writers used to
// carry their own key list — .aiu.i.persistMeta (createTable, and phase 3
// of the partitioned persist) 10 keys, the inline block in
// .aiu.i.atomicPersistSplayed 9 (no inMemory) — and AIS-343 added
// colBytes to the second one only, so a partitioned store's metadata
// silently lacked the key .aiu.i.loadSplayed's column check reads. Every
// aiumeta on disk now carries the SAME keys, whichever writer produced it.
//
//   data    the image the row count and column names describe: the splay
//           for a non-partitioned persist, the registry's unified view
//           for a partitioned one (the same view loadPartitioned rebuilds)
//   staging the directory string whose column files colBytes records, or
//           (::) when there is none to record. A PARTITIONED store records
//           an EMPTY colBytes: its column files live one directory per
//           partition, so there is no table-level column length to write
//           down. The per-partition column check is not in AIS-297.
//   extra   a dict merged over the result (or (::)) — the seam for a
//           writer that knows a key better than the registry does
//
// persistTimestamp stays although nothing reads it: it costs one .z.p and
// it is the file's only record of WHEN the image was written, which is
// what an operator wants when a store is inspected by hand after a crash.
.aiu.i.metaBuild:{[db;tbl;data;staging;extra]
    tMeta:.aiu.registry[db][tbl];
    isT:98h=type data;
    cs:$[isT;cols data;{`$string x`name} each tMeta`schema];
    rc:`long$$[isT;count data;.aiu.i.dget[tMeta;`rowCount;0j]];
    mdata:`schema`indexes`partitionColumn`version`commit`rowCount`dataHash`persistTimestamp`inMemory`walMode`walGen`colBytes!(
        tMeta`schema;
        tMeta`indexes;
        tMeta`partitionColumn;
        .aiu.VERSION;
        // AIS-450: the source commit of the build that wrote the image,
        // next to the version string it was released under — three
        // consumers held a file stamped 1.2.5 while 29 later entries rode
        // under that string. Nothing reads it back: it is the operator's
        // answer to "which build wrote this store". Every reader stays
        // tolerant of an image WITHOUT the key (every store persisted
        // before 1.2.7) — the same rule as inMemory (AIS-387)
        .aiu.COMMIT;
        rc;
        .aiu.i.metaHash[cs;rc];
        .z.p;
        .aiu.i.dget[tMeta;`inMemory;0b];
        .aiu.i.dget[tMeta;`walMode;0b];
        .aiu.i.walGen[db;tbl];
        // AIS-343: byte lengths of every column file just staged (and the
        // sampled digest of the '#' companion where there is one), so
        // loadSplayed can refuse a truncated column BEFORE the map instead
        // of dying inside `count get`
        $[10h=type staging;.aiu.i.artMap[staging;string cs];(`symbol$())!()]);
    $[99h=type extra;mdata,extra;mdata]};

// AIS-297: the dataHash READER. Compares the fingerprint against the table
// that actually loaded. A mismatch is a WARN, never a refusal — the
// refusals are the AIS-270 / AIS-343 checks, which name the file that is
// wrong; this one can only say the two disagree. A store persisted before
// AIS-297 carries the comma-joined column names (a char vector) instead of
// a digest, so only a 16-byte digest is compared and an old image loads
// silently.
.aiu.i.metaHashWarn:{[tbl;mdata;cs;rc]
    if[not 99h=type mdata; :()];
    h:.aiu.i.dget[mdata;`dataHash;::];
    if[not ((4h=type h) and 16=count h); :()];
    if[h~.aiu.i.metaHash[cs;`long$rc]; :()];
    .aiu.log[`WARN;`load;
        "metadata dataHash does not match the loaded table (cols/rowCount) for ",string tbl];
    };

// Persist table metadata to disk as an 'aiumeta' file in the table directory
// Returns 1b on success, 0b on failure
.aiu.i.persistMeta:{[db;tbl]
    // AIS-297: the registry's data view is the image this metadata
    // describes — the empty stub for a table createTable has just made,
    // the unified view for the partitioned persist's phase 3
    mdata:.aiu.i.metaBuild[db;tbl;.aiu.registry[db][tbl][`data];::;::];
    metaPath:hsym `$1_string[.aiu.tblPath[db;tbl]],"aiumeta";
    @[{set[x;y];1b}[metaPath];mdata;{[e] .aiu.log[`WARN;`persist;"metadata persist failed: ",e];0b}]};

// Load metadata from disk (handles missing version field)
.aiu.i.loadMeta:{
    mdata:@[get;x;{[e] .aiu.log[`WARN;`load;"metadata load failed: ",e];()!()}];
    if[99h=type mdata;
        if[not `version in key mdata;
            .aiu.log[`WARN;`load;"metadata at ",string[x]," has no version (pre-versioned format)"];
            mdata[`version]:"0.0.0"]];
    mdata};

// Path-string existence probe (key on a missing path returns ())
.aiu.i.pexists:{[s] not ()~@[key;hsym `$s;{()}]};

// AIS-262 W2: does db-dir entry d hold a splay of table tbl? Probes the .d
// file (as loadPartitioned does) — key on a missing path returns () and never
// signals, so the old trap-based predicate was true for every entry.
.aiu.i.hasTblDir:{[dbP;tbl;d] 0<count @[get;` sv dbP,d,tbl,`.d;{`$()}]};

// Rows in a splayed dir: length of the first column file; 0j if no .d
.aiu.i.splayRows:{[p]
    cn:@[get;` sv p,`.d;{`$()}];
    $[0=count cn;0j;`long$count @[get;` sv p,first cn;{()}]]};

// AIS-138 F5: reconcile one interrupted db-level atomic swap instead of
// destroying both surviving copies. atomicSwap is mv final->.old,
// mv .tmp->final, rm .old — a crash between the mv's leaves .old (last
// good) + .tmp (fully staged new) and NO final, an in-principle fully
// recoverable state. Staging writes aiumeta AFTER the data, so a
// readable aiumeta inside .tmp marks it complete: promote it (roll
// forward); otherwise restore .old; a lone partial .tmp is dropped.
// AIS-262 W5: recovery moves run protected — a permissions error logs and
// leaves the state for inspection (the AIS-138 promise) instead of killing
// the load with a raw signal
.aiu.i.mvSafe:{[from;to]
    @[{system "mv ",x," ",y}[from];to;{[e] .aiu.log[`ERROR;`recover;"mv failed, left for inspection: ",e]; 0b}]};

.aiu.i.recoverSwap:{[dbP;base]
    fp:1_string ` sv dbP,base;
    rmv:{@[{system "rm -rf ",x};x;{[e] -1 "  [WARN] cleanup failed: ",e}]};
    if[.aiu.i.pexists fp;
        rmv fp,".tmp"; rmv fp,".old"; :()];
    if[99h=type @[get;hsym `$fp,".tmp/aiumeta";{()}];
        if[0b~.aiu.i.mvSafe[fp,".tmp";fp]; :()];
        rmv fp,".old";
        .aiu.log[`WARN;`recover;"promoted complete staging for ",fp];
        :()];
    if[.aiu.i.pexists fp,".old";
        if[0b~.aiu.i.mvSafe[fp,".old";fp]; :()];
        .aiu.log[`WARN;`recover;"restored pre-swap image for ",fp]];
    rmv fp,".tmp"};

// AIS-138 F6: reconcile partition-nested staging (<part>/<tbl>.tmp|.old)
// left by a crash in persistTable's phase-2 swap loop. The table-level
// metadata write (phase 3) is the commit point: a surviving .tmp proves
// the swap loop never finished, so the committed state is the OLD
// images — restore .old where a partition already swapped, drop .tmp.
// With only .olds the swap loop finished: keep the new images when they
// agree with the metadata rowCount (crash after phase 3), else restore.
.aiu.i.recoverPartTable:{[dbP;tbl]
    items:@[key;dbP;`$()];
    pdirs:items where {not any x like/: ("*.tmp";"*.old")} each string items;
    pdirs:pdirs except tbl;
    bs:{[dbP;tbl;d] 1_string ` sv dbP,d,tbl}[dbP;tbl] each pdirs;
    hasT:.aiu.i.pexists each bs,\:".tmp";
    hasO:.aiu.i.pexists each bs,\:".old";
    hasF:.aiu.i.pexists each bs;
    if[not any hasT or hasO; :()];
    restore:{[b;f;o]
        if[o;
            if[f; @[{system "rm -rf ",x};b;{[e] .aiu.log[`ERROR;`recover;"rm failed, left for inspection: ",e]}]];
            .aiu.i.mvSafe[b,".old";b]];
        @[{system "rm -rf ",x};b,".tmp";::]};
    if[any hasT;
        restore'[bs;hasF;hasO];
        .aiu.log[`WARN;`recover;"rolled back interrupted partitioned persist for ",string tbl];
        :()];
    target:.aiu.i.dget[.aiu.i.loadMeta hsym `$(1_string ` sv dbP,tbl),"/aiumeta";`rowCount;-1j];
    cur:sum .aiu.i.splayRows each hsym each `$bs;
    $[target=cur;
        {@[{system "rm -rf ",x};x,".old";::]} each bs;
        [restore'[bs;hasF;hasO];
         .aiu.log[`WARN;`recover;"restored pre-persist partitions for ",string[tbl]," (metadata rowCount ",string[target]," vs disk ",string[cur],")"]]];
    };

// Recover registry from disk: scan AIUROOT, find aiumeta files, rebuild registry
// Also reconciles .tmp and .old directories left by interrupted atomic persists.
.aiu.i.recover:{[]
    root:.aiu.AIUROOT;
    dbs:@[{d:key x; d where 11h=type each @[{key x};;`$()]each ` sv/: x,/:d,\:`};root;{[e] `$()}];
    {[root;db]
        if[not db in key .aiu.registry;
            .aiu.registry:(key[.aiu.registry],enlist db)!((value .aiu.registry),enlist ((`symbol$())!()))];
        dbP:` sv root,db;
        items:@[key;dbP;`$()];
        // AIS-138 F5: reconcile interrupted atomic swaps (roll forward /
        // restore) instead of blanket-deleting .tmp AND .old — the old
        // cleanup destroyed both surviving copies of a swap-window crash
        staleItems:$[0<count items;
            items where {(x like "*.tmp") or x like "*.old"} each string items;
            `$()];
        if[0<count staleItems;
            .aiu.i.recoverSwap[dbP] each distinct `$-4_/:string staleItems;
            // Re-read after reconciliation
            items:@[key;dbP;`$()]];
        // AIS-138 F6: partition-nested staging from a phase-2 crash
        pdirs:$[0<count items;
            items where {not any x like/: ("*.tmp";"*.old")} each string items;
            `$()];
        ntbls:distinct raze {[dbP;d]
            sub:@[key;` sv dbP,d;`$()];
            sub:$[11h=type sub;sub;`$()];   / files key to an atom — dirs only
            st:$[0<count sub;
                sub where {(x like "*.tmp") or x like "*.old"} each string sub;
                `$()];
            distinct `$-4_/:string st
        }[dbP] each pdirs;
        if[0<count ntbls; .aiu.i.recoverPartTable[dbP] each ntbls];
        tbls:items where {[dbP;d] not ()~@[get;hsym `$1_string[` sv dbP,d,`],"aiumeta";{()}]}[dbP] each items;
        {[db;dbP;tbl]
            metaPath:hsym `$1_string[` sv dbP,tbl,`],"aiumeta";
            mdata:.aiu.i.loadMeta metaPath;
            if[99h=type mdata;
                // AIS-135: seed the compaction generation from the image
                .aiu.i.walGens[` sv (db;tbl)]:`long$.aiu.i.dget[mdata;`walGen;0];
                if[(`schema in key mdata) and (`indexes in key mdata);
                    if[not tbl in key .aiu.registry db;
                        edict:(`symbol$())!();
                        partCol:.aiu.i.dget[mdata;`partitionColumn;`];
                        // AIS-387: inMemory is READ back off the image. It
                        // has been WRITTEN there since AIS-297 and nothing
                        // ever looked at it — every recovered tMeta got a
                        // hardcoded 0b — so a table the caller had chosen to
                        // run in memory came back after a restart silently
                        // re-armed for a full atomic persist on every insert,
                        // the exact cost the mode exists to avoid, with no
                        // signal. IN_MEMORY_MODE_PROMPT.md asked for the
                        // opposite in as many words: "include inMemory:1b in
                        // the metadata so that on reload the table remembers
                        // it was in-memory". A persist from in-memory mode is
                        // a SNAPSHOT the caller chose to take, not a change of
                        // mode; the next insert skips the persist again until
                        // the caller asks for another one.
                        // Default 0b: an image written before AIS-297 has no
                        // such key and every table in one was persistent.
                        // walMode wins if an image somehow carries both — the
                        // two are mutually exclusive at .aiu.createTable and
                        // stay that way here.
                        wmode:.aiu.i.dget[mdata;`walMode;0b];
                        imem:(not wmode) and .aiu.i.dget[mdata;`inMemory;0b];
                        // partRows and legacyNames keys required for tMeta
                        // shape conformity (AIS-115/AIS-113, AIS-436)
                        // AIS-523: `unloadedRows — the rows THIS IMAGE
                        // says it holds, recorded at the moment the walk
                        // registers the table and zeroed by .aiu.loadTable.
                        // It is the marker that says "registry stub over a
                        // good on-disk image", and it is the wrapper's own
                        // state, not a property of the data: an emptied but
                        // LOADED table also has no rows and must keep
                        // writing through. Registry-only — .aiu.i.metaBuild
                        // writes an explicit key list, so it never reaches
                        // the on-disk aiumeta (the `legacyNames rule).
                        // A pre-rowCount image defaults to 0 and is treated
                        // as an empty image: permissive, exactly as before.
                        tMeta:`schema`indexes`partitionColumn`indexObjects`partData`partIndexes`partRows`rowCount`data`inMemory`walMode`legacyNames`unloadedRows!(mdata`schema;mdata`indexes;partCol;edict;()!();()!();(`symbol$())!();0j;([]);imem;wmode;`$();`long$.aiu.i.dget[mdata;`rowCount;0j]);
                        dbReg:.aiu.registry db;
                        dbReg[tbl]:tMeta;
                        .aiu.i.regSetDb[db;dbReg]]]];
        }[db;dbP] each tbls;
        // AIS-427: the registry this walk just rebuilt can hold two table
        // names that are ONE directory — a store carried over from a
        // case-sensitive filesystem, where both directories genuinely
        // exist. Reading is not the dangerous direction, so it is NAMED
        // here and still served; the next persist refuses it
        // (.aiu.i.persistTableCore). Silent is the one thing it must not be.
        tfe:.aiu.i.foldSetErr["table";key .aiu.registry db];
        if[0<count tfe;
            .aiu.log[`WARN;`recover;tfe," in database ",string[db],
                " — served, but persist will refuse it"]];
        // AIS-387: NAME every directory under <db>/ this walk could not
        // account for. A partitioned table's only table-level record is
        // <db>/<tbl>/aiumeta; lose that one file to external damage and the
        // table is not registered here, its partition directories become
        // orphans, and nothing said so. That silence is what let the AIS-435
        // guard be handed an empty answer and a create destroy live rows.
        // The directories are LEFT ALONE — recover's job is to reconcile
        // interrupted writes (.aiu.i.recoverSwap / .aiu.i.recoverPartTable),
        // not to delete data whose provenance it cannot establish. The
        // guarantee the message gives is the one .aiu.i.dbPartVals now
        // enforces: the name cannot be taken by a new table or partition.
        // Ordinary stores log NOTHING — every directory in one is either a
        // registered table or the partition directory of a registered
        // partitioned table.
        regT:key .aiu.registry db;
        partT:regT where {.aiu.i.isPartitioned[x;y]}[db] each regT;
        orphans:$[0=count items;
            `$();
            items where {[dbP;partT;regT;d]
                if[d in regT;:0b];
                if[any (string d) like/: ("*.tmp";"*.old");:0b];
                sub:@[key;` sv dbP,d;{`$()}];
                if[not 11h=type sub;:0b];       / a file is not a directory
                not any partT in sub            / holds a registered partitioned table's splay
            }[dbP;partT;regT] each items];
        {[db;d] .aiu.log[`WARN;`recover;
            "unregistered directory ",string[d]," in database ",string[db],
            ": not a table (no aiumeta) and not a partition of a registered table",
            " — left untouched; no table or partition value may be created under that name"]
        }[db] each orphans;
    }[root] each dbs;
    // and the same question one level up: two DATABASE names, one directory
    dfe:.aiu.i.foldSetErr["database";key .aiu.registry];
    if[0<count dfe;
        .aiu.log[`WARN;`recover;dfe," — served, but persist will refuse it"]];
    };

// ---- AIS-515: the public load entry point ----
//
// A consumer that wants "make this process see whatever is persisted under
// AIUROOT" used to call .aiu.i.recover directly. This is the envelope over
// it. The walk is always root-wide (crash reconciliation is per database
// and must not be partial); `database` scopes what is REPORTED and LOADED.
// load:1b loads ONLY the tables this call registered — never an already-
// registered one, whose reload would discard inMemory rows or a walMode
// tail. The walk needs no lock: a process refused the AIUROOT lock (a
// second reader) still recovers, with a WARN that its view is a point in
// time and its loads race the writer's persists.
.aiu.i.regPairs:{[] raze {[d] t:key .aiu.registry d; ([]database:count[t]#d;table:t)} each key .aiu.registry};
.aiu.i.emptyLoaded:([]database:`symbol$();table:`symbol$();success:`boolean$();error:());
.aiu.recover:{[params]
    if[params~(::); params:(`symbol$())!()];
    if[count e:.aiu.i.paramErr[params;`$()]; :.aiu.err e];
    db:.aiu.i.dget[params;`database;`];
    ld:.aiu.i.dget[params;`load;0b];
    if[count e:.aiu.i.boolErr["load";ld]; :.aiu.err e];
    if[not .aiu.i.lockHeld;
        .aiu.log[`WARN;`recover;"recover: this process does not hold the AIUROOT lock — the store may be written by another process; what this walk registers is a point-in-time listing and a load races that writer's persists"]];
    before:.aiu.i.regPairs[];
    r:@[{.aiu.i.recover[];`ok};(::);{"recover failed: ",x}];
    if[not `ok~r; :.aiu.err r];
    if[not null db; if[not db in key .aiu.registry; :.aiu.err "database ",string[db]," does not exist"]];
    reg:.aiu.i.regPairs[] except before;
    if[not null db; reg:select from reg where database=db];
    loaded:$[ld and 0<count reg;
        {[d;t] r:@[.aiu.loadTable;`database`table!(d;t);{`success`result`error!(0b;();"loadTable signalled: ",x)}];
            `database`table`success`error!(d;t;r`success;$[r`success;"";r`error])}'[reg`database;reg`table];
        ()];
    loaded:$[0=count loaded;.aiu.i.emptyLoaded;loaded];   / same keys every row: each' gives a table
    dbs:key .aiu.registry;
    .aiu.ok `databases`registered`loaded!(dbs til count dbs;reg;loaded)};

// ---- PERSISTENCE ----

// ---- AIS-343: O(1) artefact integrity checks before the map ----
//
// Three artefact families are memory-mapped at load and nothing used to
// look at them first: the splayed column files, the per-segment gEmbs
// side files (aiuseg_*) and the out-of-line graph files (aiugraph_*).
// A short file is not a q error there — it is a SIGSEGV inside the
// mapped read (measured: a '#' companion cut in half, or a main file
// below its 4096-byte header, kills the process; a last-page truncation
// is worse, it loads silently and serves a corrupt vector).
//
// The check is deliberately O(1) at any file size: hcount of the pair,
// three header/trailer reads, and an 8 KB sampled digest of the file
// that carries the DATA (the '#' companion when there is one). A
// full-file digest is rejected on purpose — 1.3 s/GB per load would
// undo the reason mmapLevel 2 exists.
//
// On-disk shapes this relies on (probed, AIS-343 design note):
//   nested main   : byte 0 = 0xfd, size = 4096 + 8*items, last 8 bytes
//                   hold the 7-byte LE start offset of the last item
//   '#' companion : byte 0 = 0xfd, size = 4096 + packed item bytes
//   simple list   : 16-byte header, no companion
//
// RESIDUAL (AIS-343 QA 19h, stated because it is not closed): an O(1)
// check cannot read the payload. A corruption INSIDE a data-carrying
// file that preserves the file's LENGTH and both sampled pages is not
// detected, the graph is mapped and served, and the vendor search over
// it can still take the process down. `.aiu.artefactFullDigest` (below)
// is the opt-in that closes it, at O(n) per persist and per load.
//
// AIS-343 (QA 19h) — opt-in FULL md5 of every data-carrying artefact
// file, recorded at persist under a SEPARATE `fullDigest` key (so a
// store written with the knob on still loads on a library that ignores
// it) and verified at load. ~1.3 s/GB at persist and the same again on
// each load that verifies it — for operators who want the guarantee on
// a store they can afford to read. The guarantee travels with the
// STORE: a recorded full digest is always verified, whatever the
// loading process's knob says, so the way to stop paying for it is a
// re-persist with the knob off.
if[not `artefactFullDigest in key `.aiu; .aiu.artefactFullDigest:0b];

.aiu.i.artExists:{[f] not ()~@[key;f;{()}]};
.aiu.i.artSize:{[f] @[hcount;f;{[e] -1}]};
.aiu.i.artFullOn:{$[-1h=type .aiu.artefactFullDigest;.aiu.artefactFullDigest;0b]};

// FULL md5 of a file — O(n), and only ever reached under
// .aiu.artefactFullDigest
.aiu.i.artFull:{[f] md5 "c"$read1 f};

// AIS-343 (QA 19q/r): every partition's artefacts share a basename, so
// a WARN carrying only the basename cannot tell an operator WHICH
// partition to repair. Name a file by its directory relative to the
// DATABASE root: "<partition>/<table>/<basename>" for a partitioned
// store, "<table>/<basename>" for a table-level splay, the bare
// basename if the path is not under AIUROOT.
.aiu.i.artName:{[dir;bn]
    r:1_string .aiu.AIUROOT;
    if[not $[count[r]<=count dir;r~count[r]#dir;0b]; :bn];
    segs:"/" vs (count r)_dir;
    segs:segs where 0<count each segs;
    if[0<count segs; segs:1_segs];
    $[0=count segs;bn;("/" sv segs),"/",bn]};

// Mapped artefacts of ONE index that are actually on disk (aiuseg_ /
// aiugraph_ files, companions included). The "unchecked" notice keys
// off this, never off the payload key alone — see .aiu.i.hnswIdxFromPayload.
.aiu.i.artOnDisk:{[dir;nm]
    d:$[0=count dir;dir;$["/"=last dir;-1_dir;dir]];
    fs:string @[key;hsym `$d;`$()];
    if[0=count fs; :()];
    pats:("aiuseg_",string[nm],"_*";"aiugraph_",string[nm],"_*");
    fs where any fs like\:/: pats};

// 8 KB sample of a file's DATA: one page from offset 4096 (the first
// 4096 bytes are the header block, byte-identical across the files of a
// store, so a digest of byte 0 discriminates nothing) plus one page at
// the tail. Files at or below 8 KB are digested whole.
.aiu.i.artDigest:{[f;n]
    $[n<=8192;
        md5 "c"$read1 f;
        md5 "c"$(read1 (f;4096;4096)),read1 (f;n-4096;4096)]};

// Start offset of the LAST item, out of the main file's 8-byte trailer
.aiu.i.artLastOff:{[f;n] 0x0 sv 0x00,reverse read1 (f;n-8;7)};

// Record for one file pair, as (name;`bytes`digest!(..)) pairs. Byte
// lengths for BOTH files; the digest goes on the file that carries the
// data — the '#' companion when there is one, the main file otherwise.
// (The main file of a nested pair carries a form flag at byte 4081 that
// differs between a `set`- and a `1:`-written file holding IDENTICAL
// data — AIS-335 — so digesting it would reject a legitimate store.)
// `fullDigest` (AIS-343 QA 19h) rides alongside, empty unless
// .aiu.artefactFullDigest is on, and on the same file the sample is on.
.aiu.i.artRecord:{[dir;bn]
    f:hsym `$dir,bn; fh:hsym `$dir,bn,"#";
    if[not .aiu.i.artExists f; :()];
    n:.aiu.i.artSize f;
    full:.aiu.i.artFullOn[];
    if[not .aiu.i.artExists fh;
        :enlist (`$bn;`bytes`digest`fullDigest!(n;.aiu.i.artDigest[f;n];
            $[full;.aiu.i.artFull f;`byte$()]))];
    nh:.aiu.i.artSize fh;
    ((`$bn;`bytes`digest`fullDigest!(n;`byte$();`byte$()));
     (`$bn,"#";`bytes`digest`fullDigest!(nh;.aiu.i.artDigest[fh;nh];
        $[full;.aiu.i.artFull fh;`byte$()])))};

.aiu.i.artMap:{[dir;bns]
    ps:raze .aiu.i.artRecord[dir;] each bns;
    $[0=count ps;(`symbol$())!();(!) . flip ps]};

// The check itself. "" = safe to map, otherwise the reason, naming the
// file and what was wrong. rec is the recorded `artefacts`/`colBytes`
// dict, or (::) for a store persisted before AIS-343 (legacy: the
// structural checks still apply, the recorded ones cannot).
// mustNest: the artefact MUST be a nested/mappable file (graphs and
// gEmbs side files always are; a column may legitimately be a simple
// list, an atom in a graph file may not).
// A MISSING file is not this check's business — the existing `get` path
// reports it by name and rebuilds — so it answers "".
//
// AIS-343 (QA 19i): a record entry is validated BEFORE it is used —
// see .aiu.i.artRecUse. A `bytes` that is not an integer atom is
// treated as unrecorded (one WARN), never compared: `not n=rec[k;`bytes]`
// against a char list yields a LIST, and `if` signals 'type on it, which
// escaped .aiu.loadTable as a raw signal.
.aiu.i.artRecUse:{[rec;k;dn]
    if[not k in key rec; :0b];
    e:@[{x y}[rec];k;{[e] ()}];   / protected eval: @[dict;k;f] would AMEND
    ok:$[99h<>type e;0b;
        $[not all `bytes`digest in key e;0b;
          $[not (type e`bytes) in -5 -6 -7h;0b;
            4h=type e`digest]]];
    if[not ok;
        .aiu.log[`WARN;`load;"recorded length is not an integer for ",dn,
            " — treating as unrecorded"]];
    ok};

// The recorded digests of ONE file: the 8 KB sample always, the FULL
// md5 only when the store carries one (AIS-343 QA 19h). "" = clean.
.aiu.i.artDigWhy:{[rec;k;f;n;dn]
    e:rec[k];
    if[0<count e`digest;
        if[not (e`digest)~.aiu.i.artDigest[f;n];
            :dn," does not match its recorded digest"]];
    if[`fullDigest in key e;
        fd:e`fullDigest;
        if[$[4h=type fd;0<count fd;0b];
            if[not fd~.aiu.i.artFull f;
                :dn," does not match its recorded full digest"]]];
    ""};

.aiu.i.artefactWhy:{[dir;bn;rec;mustNest]
    f:hsym `$dir,bn; fh:hsym `$dir,bn,"#";
    if[not .aiu.i.artExists f; :""];
    n:.aiu.i.artSize f;
    if[n<=0; :""];
    // AIS-343 (QA 19q/r): the name every message uses carries the
    // directory, so two partitions' graphs are told apart
    dn:.aiu.i.artName[dir;bn]; dh:"the '#' companion ",dn,"#";
    hasRec:99h=type rec;
    km:`$bn; kh:`$bn,"#";
    isN:0xfd=first read1 (f;0;1);
    if[mustNest and not isN;
        :dn," is not a nested file (header byte ",
            (-3!first read1 (f;0;1)),") — a graph file must be"];
    // B: structure of a nested main file. AIS-386 (found by ai-mem
    // against 152c462): the floor is 4096, NOT 4104. A nested file with
    // ZERO items is exactly 4096 bytes — the header block and an empty
    // item table — and the library writes one itself whenever a table
    // with a symbol column is emptied and re-persisted, so a 4104 floor
    // refused a store the library had just written. The whole-item-table
    // test stays; a zero-item GRAPH file is refused by its recorded
    // length, or by .aiu.i.graphShapeOk's geometry on a legacy store.
    items:0;
    if[isN;
        if[(n<4096) or 0<>(n-4096) mod 8;
            :dn," is ",string[n]," bytes — below its 4096-byte header, or not a whole item table"];
        items:(n-4096) div 8];
    // A: the recorded length of the main file
    if[hasRec;
        if[.aiu.i.artRecUse[rec;km;dn];
            if[not n=rec[km;`bytes];
                :dn," is ",string[n]," bytes, recorded ",string[rec[km;`bytes]]];
            w:.aiu.i.artDigWhy[rec;km;f;n;dn];
            if[0<count w; :w]]];
    if[not .aiu.i.artExists fh; :""];
    nh:.aiu.i.artSize fh;
    // C: the legacy structural relation — the last item's start offset
    // must fall inside the companion's data area
    if[isN;
        if[nh<4096;
            :dh," is ",string[nh]," bytes — below its 4096-byte header"];
        // AIS-386: with zero items there IS no last item — reading the
        // 8-byte trailer would read the header's own bytes as an offset
        if[0<items;
            if[(nh-4096)<=.aiu.i.artLastOff[f;n];
                :dh," is short: ",string[nh],
                    " bytes, but the last item starts at ",string .aiu.i.artLastOff[f;n]]]];
    // A + E: recorded length and digests of the companion
    if[hasRec;
        if[.aiu.i.artRecUse[rec;kh;dn,"#"];
            if[not nh=rec[kh;`bytes];
                :dh," is ",string[nh]," bytes, recorded ",string[rec[kh;`bytes]]];
            w:.aiu.i.artDigWhy[rec;kh;fh;nh;dh];
            if[0<count w; :w]]];
    ""};

// Post-map geometry: a file whose bytes check out can still hold a
// well-formed WRONG object (another store's graph, a plain list, an
// atom). A persisted hnsw graph is a two-element list whose halves are
// the same length and whose first entry has one row per indexed vector.
// Only safe AFTER artefactWhy has passed — count g[0;0] on a halved
// companion is itself a SIGSEGV.
.aiu.i.graphShapeOk:{[g;want]
    if[101h=type g; :1b];
    if[not (type g) in 0 77h; :0b];
    if[2<>count g; :0b];
    if[not (count g 0)=count g 1; :0b];
    want=count g[0;0]};

// Persist index object to a target directory (used by atomic persist)
// Writes aiuidx_<name> file containing the index object + rowCount for stale detection
// Flat/qFlat indexes are skipped (no structure to persist); a bm25 index
// persists its vendor put dict (token/document/stats) as the obj slot of
// the same payload (AIS-512 — the legacy .aiu.persistBM25Index route via
// .ai.bm25.write has no reader in this build)
.aiu.i.persistIndexToDir:{[idxObj;idxName;dirPath;rowCount;lv]
    // AIS-342 belt-and-braces: createTable refuses an invalid index name, but
    // a store written by an OLDER library can carry one in its metadata. Every
    // file this function writes is named after idxName, so a name that is not
    // a safe path component writes nothing at all — loudly, never silently.
    // The table itself still persists; the index is rebuilt from the data
    // column on load.
    //
    // AIS-436: only the CORRUPTION tier refuses here. An index name reaches
    // this writer from exactly two places — .aiu.createTable, which refuses a
    // non-conforming one at the entry, and a LOADED IMAGE — so a name that
    // breaks only the CONVENTION got here off disk by definition, and the
    // caller's grandfathered set would be redundant. Refusing it meant the
    // index could never be re-persisted and was rebuilt from the data column
    // on every single load, forever, for a name that already works.
    if[count e:.aiu.i.imageNameErr["index";.aiu.validName;enlist idxName;idxName];
        .aiu.log[`WARN;`persist;e];
        :0b];
    typ:idxObj`type;
    if[typ in `flat`qFlat;:1b];
    obj:$[typ=`hnsw;idxObj`hnsw; typ=`ivf;idxObj`ivf; typ=`ivfpq;idxObj`ivfpq; typ=`bm25;idxObj`bm25; :1b];
    payload:`obj`rowCount`type!(obj;rowCount;typ);
    // AIS-125 fourth pass: segmented hnsw scopes persist their sealed
    // graphs under type `hnswseg — an older library rejects the unknown
    // type on load and falls back to a full rebuild (correct, never
    // wrong). Monolithic scopes keep the pre-segmentation payload
    // byte-for-byte. Per-segment gEmbs caches are rebuilt from the data
    // column on load, not persisted (level 0).
    segs:$[typ=`hnsw;.aiu.i.dget[idxObj;`segs;()];()];
    if[(typ=`hnsw) and 0<count segs;
        payload:`obj`rowCount`type`segObjs`segStarts`segLens`segStart!(
            obj;rowCount;`hnswseg;
            {x`hnsw} each segs;{x`start} each segs;{x`len} each segs;
            `long$.aiu.i.dget[idxObj;`segStart;0])];
    // AIS-129 mmapLevel >= 1: persist each sealed segment's gEmbs (and the
    // growing slice) as its own mappable side file so restore maps instead
    // of materializing. Additive — the payload is unchanged and an older
    // library ignores the files. Guards are type/count checks, never (::)~
    // (matching a possibly mapped gEmbs materializes it); a skipped file
    // just means load falls back to the materializing slice. Monolithic
    // scopes need no side files: the mapped data column serves whole.
    if[(typ=`hnsw) and (lv>=1) and 0<count segs;
        pfx:(1_string dirPath),"aiuseg_",string[idxName],"_";
        {[pfx;s;i]
            ge:s`gEmbs;
            if[(not 101h=type ge) and s[`len]=count ge;
                @[{set[x;y]}[hsym `$pfx,string i];ge;
                    {[e] .aiu.log[`WARN;`persist;"segment side file failed: ",e]}]]
        }[pfx] .' flip (segs;til count segs);
        gs:`long$.aiu.i.dget[idxObj;`segStart;0];
        ge:.aiu.i.dget[idxObj;`gEmbs;::];
        if[(rowCount>gs) and (not 101h=type ge) and (rowCount-gs)=count ge;
            @[{set[x;y]}[hsym `$pfx,"g"];ge;
                {[e] .aiu.log[`WARN;`persist;"growing side file failed: ",e]}]]];
    // AIS-129 mmapLevel 2: graphs persisted out-of-line — the graph is
    // plain q data, so the file is a mapped anymap the vendor calls
    // accept (probed: search/filterSearch/put bit-identical). The payload
    // switches to `hnswmm (no inline graphs); an older library rejects the
    // unknown type and rebuilds — correct, never wrong.
    // AIS-335: the graph files are written with 1: so the mapped anymap
    // stays mapped at EVERY nesting depth; set hands the nested layer
    // lists back as heap 0h lists that every search re-materializes (a
    // fixed 12-20 ms per query at 100k x 1536-D, AIS-332). Both forms
    // serialize to identical bytes and the read side (.aiu.i.graphLoad)
    // is a plain get either way. 1: builds the nested form only out of
    // HEAP lists — a sublist that is already mapped is written back flat
    // (measured) — so a graph coming off a restored store is copied to
    // the heap first, otherwise a re-persist would silently undo this.
    if[(typ=`hnsw) and lv=2;
        gpfx:(1_string dirPath),"aiugraph_",string[idxName],"_";
        if[0<count segs;
            {[gpfx;s;i]
                @[{x 1: -9!-8!y}[hsym `$gpfx,string i];s`hnsw;
                    {[e] .aiu.log[`WARN;`persist;"graph file failed: ",e]}]
            }[gpfx] .' flip (segs;til count segs)];
        if[not ()~obj;
            @[{x 1: -9!-8!y}[hsym `$gpfx,"g"];obj;
                {[e] .aiu.log[`WARN;`persist;"graph file failed: ",e]}]];
        payload:`obj`rowCount`type`segStarts`segLens`segStart!(
            ();rowCount;`hnswmm;
            `long$ {x`start} each segs;`long$ {x`len} each segs;
            `long$.aiu.i.dget[idxObj;`segStart;0])];
    // AIS-343: record the byte lengths (and the 8 KB sampled digest of
    // the data-carrying file) of every artefact this call just wrote, so
    // the load side can check them before it maps anything. Read off the
    // staging files themselves — never a re-read of the payload — and
    // always present, empty at level 0, so a payload WITHOUT the key is
    // unambiguously a store persisted before AIS-343.
    arts:(`symbol$())!();
    if[typ=`hnsw;
        dp:(1_string dirPath);
        bns:();
        if[lv>=1; bns,:("aiuseg_",string[idxName],"_"),/:(string til count segs),enlist "g"];
        if[lv=2;  bns,:("aiugraph_",string[idxName],"_"),/:(string til count segs),enlist "g"];
        if[0<count bns; arts:.aiu.i.artMap[dp;bns]]];
    payload:payload,enlist[`artefacts]!enlist arts;
    idxPath:hsym `$(1_string dirPath),"aiuidx_",string idxName;
    @[{set[x;y];1b}[idxPath];payload;
        {[e] .aiu.log[`WARN;`persist;"index persist failed: ",e];0b}]};

// Persist all index objects for a table to a target directory
// Effective mmapLevel per index name from the table's index definitions
.aiu.i.mmapLevels:{[idxDefs;nms]
    {[defs;nm] ds:$[0<count defs;defs where nm=defs[;`name];defs];
        $[0<count ds;.aiu.i.mmapLevelFor first ds;.aiu.i.mmapLevelFor ()!()]}[idxDefs] each nms};

// AIS-427 belt-and-braces, the index-name twin of .aiu.i.persistIndexToDir's
// AIS-342 check: createTable refuses a fold-colliding index-name SET, but a
// store written by an older library can carry one in its metadata, and every
// file written for these names is aiuidx_/aiuseg_/aiugraph_<name> — one file
// for the pair. Neither is written: which of the two the surviving file
// belonged to is exactly what cannot be recovered afterwards. The table
// itself still persists and both indexes are rebuilt from their data columns
// on load, so nothing is dropped silently and nothing is served wrong.
.aiu.i.idxFoldKeep:{[nms]
    gs:.aiu.i.foldGroups nms;
    if[0=count gs;:nms];
    {.aiu.log[`WARN;`persist;"index names collide under case folding: ",
        (", " sv .aiu.i.nameTxt each x)," — refused at persist, neither written"]} each gs;
    nms except raze gs};

.aiu.i.persistIndexesToDir:{[db;tbl;dirPath]
    tMeta:.aiu.registry[db][tbl];
    idxObjs:tMeta`indexObjects;
    if[0=count idxObjs;:1b];
    rc:tMeta`rowCount;
    nms:.aiu.i.idxFoldKeep key idxObjs;
    if[0=count nms;:1b];
    idxObjs:nms#idxObjs;
    lvs:.aiu.i.mmapLevels[tMeta`indexes;nms];
    results:.aiu.i.persistIndexToDir[;; dirPath; rc;] .' flip (value idxObjs;nms;lvs);
    all results};

// Persist partition index objects to a target directory
.aiu.i.persistPartIndexesToDir:{[db;tbl;pv;dirPath]
    tMeta:.aiu.registry[db][tbl];
    partIdxs:tMeta[`partIndexes];
    if[not pv in key partIdxs;:1b];
    idxObjs:partIdxs pv;
    if[0=count idxObjs;:1b];
    rc:count tMeta[`partData][pv];
    // AIS-427: same refusal on the partitioned writer — one aiuidx_ file per
    // PARTITION directory, so the collision is per partition too
    nms:.aiu.i.idxFoldKeep key idxObjs;
    if[0=count nms;:1b];
    idxObjs:nms#idxObjs;
    lvs:.aiu.i.mmapLevels[tMeta`indexes;nms];
    results:.aiu.i.persistIndexToDir[;; dirPath; rc;] .' flip (value idxObjs;nms;lvs);
    all results};

// AIS-267: .Q.en enumerates through the ROOT global named after the sym
// file — it loads <dir>/sym into `sym, extends it and writes it back —
// so a host process that owns a sym domain (an RDB/HDB, a sibling
// library on the same gateway) had it replaced by the aiudb symbols on
// every persist (AIS-262 W1, verified). The on-disk format has to stay
// (the AIS-203 loader resolves against the sym FILE by index, and
// .Q.ens names the variable after the file basename), so the host's
// `sym is saved — or its absence noted — around the call and put back
// on both the success and the error path. Single-threaded: nothing can
// observe the window.
.aiu.i.enSafe:{[dir;t;keep]
    // AIS-417 belt-and-braces: every column of a splayed table becomes a FILE
    // named after the column symbol, so a column name that fails
    // .aiu.i.validColName is a path the CALLER chose. createTable now refuses one
    // in a schema, but this is the chokepoint both splay writers share
    // (atomicPersistSplayed and stagePartition), and it covers the two routes
    // a schema check cannot: a SCHEMALESS table takes its columns straight
    // from the payload, and an image written by an older library can carry
    // one. Refuse the write — loudly, by name — rather than write outside the
    // tree. The caller traps this into a WARN plus a failed persist envelope,
    // removes the staging directory and leaves the existing on-disk image
    // untouched; nothing is ever dropped silently.
    //
    // AIS-436: those two routes are NOT the same question, and this is the
    // one site that has to tell them apart. A SCHEMALESS payload column is a
    // name the caller just supplied and it keeps the hard refusal; a name in
    // `keep` came off disk in a LOADED IMAGE (registry `legacyNames,
    // recorded by .aiu.loadTable) and a mere CONVENTION violation there is a
    // WARN — the column file already exists and already serves, so refusing
    // to re-persist it made the table permanently read-only and destroyed
    // nothing. .aiu.i.imageNameErr is the shared verdict; the CORRUPTION
    // tier below it (artefact clash, case folding) is untouched and is never
    // grandfathered.
    if[98h=type t;
        cns:cols t;
        cErr:.aiu.i.imageNameErr["column";.aiu.i.validColName;keep] each cns;
        bad:cErr where 0<count each cErr;
        if[0<count bad;
            .aiu.log[`WARN;`persist;(first bad)," — nothing written"];
            '(first bad)];
        // AIS-423 / AIS-424, site 2 of 3. Same chokepoint, same reasoning as
        // the character rule above: this is the ONE place both splay writers
        // share, so it is the only place that sees a SCHEMALESS table's
        // payload columns (taken straight from the caller's payload, never
        // validated against a schema) and a table loaded from an image an
        // older library wrote. A collision here is refused loudly — the
        // caller traps it into a WARN plus a failed persist envelope, the
        // staging directory is removed and the existing on-disk image is
        // left untouched.
        setErr:.aiu.i.colSetErr cns;
        if[0<count setErr;
            .aiu.log[`WARN;`persist;setErr," — nothing written"];
            'setErr]];
    had:`sym in key `.;
    old:$[had;get `sym;::];
    r:.[.Q.en;(dir;t);{[e] (`AIU_EN_ERR;e)}];
    $[had;`sym set old;if[`sym in key `.;![`.;();0b;enlist `sym]]];
    if[(0h=type r) and `AIU_EN_ERR~first r;'last r];
    r};

// ---- AIS-296: shell chokepoint + batched housekeeping ----
// The AIS-296 audit (perf/diag_partition_phases.q) measured the
// partitioned persist at 27.8 ms per partition DIRECTORY on a re-persist,
// 93% of it six /bin/sh fork+execs per directory at 4.0-4.7 ms each;
// kdb+'s own writes for the same 2000 x 64-D slice are 0.9-1.3 ms. Four
// of the six did no work on the happy path (rm -rf of directories that
// do not exist, mkdir -p of one `set` creates itself) and the other two
// are the rename(2) pair that IS the AIS-263 atomic swap - load-bearing
// as renames, not as processes. Everything below removes processes,
// never a rename: every directory still commits with its own rename(2),
// in the same order, so the crash states stay the set recoverPartTable
// and rollbackPartition already handle.
//
// `system` is a reserved word and cannot be redefined ('assign), so
// every shell-out on the partitioned persist path goes through this one
// function - the seam a test patches to count or intercept spawns.
.aiu.i.sh:{[cmd] system cmd};

// Quote one path as a single /bin/sh word
.aiu.i.shq:{[s] "'",(raze {$[x="'";"'\\''";enlist x]} each s),"'"};

// Split commands (or arguments) into groups small enough for one spawn.
// The whole batch reaches /bin/sh as ONE argv entry, so the binding
// limit is the per-ARGUMENT cap: MAX_ARG_STRLEN is 128 KB on Linux and
// macOS caps the whole arg+env block at 1 MB (getconf ARG_MAX), so 60 KB
// keeps a >2x margin on the smaller of the two. The 200-item cap is not
// about length: it bounds how many directories one interrupted spawn can
// leave to reconcile, and a partition's rename PAIR is always ONE item,
// so a chunk boundary can never fall between a directory's two renames.
.aiu.i.shMaxItems:200;
.aiu.i.shMaxBytes:60000;
.aiu.i.shChunk:{[items]
    out:();cur:();b:0;i:0;n:count items;
    while[i<n;
        c:items i;
        if[(0<count cur) and (.aiu.i.shMaxItems<=count cur) or .aiu.i.shMaxBytes<b+4+count c;
            out,:enlist cur;cur:();b:0];
        cur,:enlist c;b+:4+count c;i+:1];
    if[0<count cur;out,:enlist cur];
    out};

// Run commands in order, one spawn per chunk, joined with && so a batch
// stops at the first failure (system signals 'os on a non-zero exit).
// Returns 0b as soon as a chunk fails; later chunks are not run.
.aiu.i.shBatch:{[cmds]
    if[0=count cmds; :1b];
    cs:.aiu.i.shChunk cmds;
    ok:1b;i:0;
    while[ok and i<count cs;
        ok:.[{.aiu.i.sh " && " sv x;1b};enlist cs i;
            {[e] .aiu.log[`WARN;`persist;"batched shell command failed: ",e];0b}];
        i+:1];
    ok};

// rm -rf every path that actually exists, in as few spawns as possible.
// A key probe costs ~1 us against a 4.4 ms process, and on the happy path
// none of these directories exist, so nothing is spawned at all.
.aiu.i.rmDirs:{[paths]
    ps:distinct paths where .aiu.i.pexists each paths;
    if[0=count ps; :1b];
    all {.[{.aiu.i.sh "rm -rf "," " sv x;1b};enlist x;
        {[e] .aiu.log[`WARN;`persist;"cleanup rm failed: ",e];0b}]} each
        .aiu.i.shChunk .aiu.i.shq each ps};

// Atomic persist: write to staging dir, then swap via rename.
// POSIX rename(2) is atomic on the same filesystem.
.aiu.i.stagingPath:{[finalPath]
    `$(-1_string finalPath),".tmp/"};

.aiu.i.oldPath:{[finalPath]
    `$(-1_string finalPath),".old/"};

.aiu.i.atomicSwap:{[finalPath;stagingPath]
    fp:(-1_1_string finalPath);
    sp:(-1_1_string stagingPath);
    op:fp,".old";
    // Clean up any stale .old from a previous attempt
    @[{system "rm -rf ",x};op;::];
    // Move final → old (if final exists)
    hasExisting:not ()~@[key;finalPath;{()}];
    if[hasExisting;
        system "mv ",fp," ",op];
    // Move staging → final (the atomic commit point)
    system "mv ",sp," ",fp;
    // Remove old backup
    if[hasExisting;
        @[{system "rm -rf ",x};op;::]];
    1b};

// Atomic persist for a single splayed directory: write data + metadata to
// staging, then swap.  If anything fails, staging is removed and the
// original directory is untouched.
.aiu.i.atomicPersistSplayed:{[db;tbl;finalPath;data;writeMeta]
    staging:.aiu.i.stagingPath finalPath;
    // Clean up any stale staging dir
    @[{system "rm -rf ",(-1_1_string x)};staging;::];
    @[{system "mkdir -p ",(-1_1_string x)};staging;::];
    // Write data to staging. AIS-436: the names this image already carried
    // off disk travel with the write, so .aiu.i.enSafe can tell a legacy
    // column name (advisory) from one the caller just supplied (refused).
    keep:.aiu.i.dget[.aiu.registry[db][tbl];`legacyNames;`$()];
    writeOk:@[{[p;k;d] p set .aiu.i.enSafe[` sv p,`..;d;k];1b}[staging;keep];data;
        {[e] .aiu.log[`WARN;`persist;"staging write failed: ",e];0b}];
    if[not writeOk;
        @[{system "rm -rf ",(-1_1_string x)};staging;::];
        :0b];
    // Write metadata into staging dir (alongside data)
    if[writeMeta;
        // AIS-297: one builder, one key set — this writer used to carry its
        // own 9-key list (no inMemory) and AIS-343 added colBytes here only
        mdata:.aiu.i.metaBuild[db;tbl;data;1_string staging;::];
        metaPath:hsym `$1_string[staging],"aiumeta";
        mOk:@[{set[x;y];1b}[metaPath];mdata;
            {[e] .aiu.log[`WARN;`persist;"meta staging failed: ",e];0b}];
        if[not mOk;
            @[{system "rm -rf ",(-1_1_string x)};staging;::];
            :0b]];
    // Persist index objects to staging dir (HNSW/IVF/IVFPQ/BM25 — not flat)
    .aiu.i.persistIndexesToDir[db;tbl;staging];
    // Atomic swap
    swapOk:.[.aiu.i.atomicSwap;(finalPath;staging);
        {[e] .aiu.log[`WARN;`persist;"atomic swap failed: ",e];0b}];
    if[not swapOk;
        @[{system "rm -rf ",(-1_1_string x)};staging;::];
        :0b];
    1b};

// Stage partition data to .tmp dir WITHOUT swapping (phase 1 of two-phase commit)
.aiu.i.stagePartition:{[db;tbl;finalPath;data]
    staging:.aiu.i.stagingPath finalPath;
    sp:(-1_1_string staging);
    // AIS-296: on the happy path the staging dir does not exist, and a
    // key probe says so for 1 us where rm -rf cost a 4.5 ms process. The
    // mkdir -p that used to follow is gone: .Q.en creates the partition
    // directory and `set` of the splay creates the staging directory
    // itself (both probed) - the only spawn left here is the one that
    // clears real debris from an earlier interrupted persist.
    .aiu.i.rmDirs enlist sp;
    // AIS-436: same grandfathered set as the non-partitioned writer
    keep:.aiu.i.dget[.aiu.registry[db][tbl];`legacyNames;`$()];
    writeOk:@[{[p;k;d] p set .aiu.i.enSafe[` sv p,`..;d;k];1b}[staging;keep];data;
        {[e] .aiu.log[`WARN;`persist;"staging write failed: ",e];0b}];
    if[not writeOk;
        .aiu.i.rmDirs enlist sp;
        :0b];
    1b};

// Swap staging to final for EVERY partition, keeping each .old for
// rollback (phase 2 of the two-phase commit). AIS-296: this is ONE shell
// spawn for the whole persist (chunked at .aiu.i.shMaxItems) instead of
// two per partition. Inside it each directory still commits with its own
// rename(2) pair - mv final .old, then mv staging final - issued in the
// same order as the per-partition loop it replaces and joined with && so
// the batch stops at the first failure. The states an interruption can
// leave are therefore exactly the ones recoverPartTable and
// rollbackPartition already reconcile.
// Returns `ok`swapped!(every rename ran; the directories that must be
// rolled back). On failure that set is recomputed from key probes - what
// the filesystem says moved - not from where the shell stopped.
.aiu.i.swapPartitions:{[pDirs]
    fps:{(-1_1_string x)} each pDirs;
    sps:{(-1_1_string .aiu.i.stagingPath x)} each pDirs;
    ops:fps,\:".old";
    had:.aiu.i.pexists each fps;
    // stale .old dirs from an earlier interrupted attempt (never present
    // on the happy path, so usually not a spawn at all)
    .aiu.i.rmDirs ops;
    cmds:{[h;fp;sp;op]
        " && " sv $[h;enlist "mv ",.aiu.i.shq[fp]," ",.aiu.i.shq op;()],
            enlist "mv ",.aiu.i.shq[sp]," ",.aiu.i.shq fp}'[had;fps;sps;ops];
    if[.aiu.i.shBatch cmds; :`ok`swapped!(1b;pDirs)];
    // a directory whose final image was moved aside (or, where there was
    // no final image, whose staging image was moved in) is mid-swap or
    // swapped: both are rolled back the same way
    moved:where ?[had;.aiu.i.pexists each ops;.aiu.i.pexists each fps];
    `ok`swapped!(0b;pDirs moved)};

// AIS-440: RETIRE the partition directories the image being written no
// longer has rows for — the same phase-2 idiom as .aiu.i.swapPartitions
// (one /bin/sh carrying every directory's rename, joined with && so the
// batch stops at the first failure), except that the new form of the
// directory is ABSENT, so only the first of the swap's two renames is
// issued: mv final -> final.old.
//
// Before AIS-440 these directories were removed by a bare `rm -rf` AFTER
// the phase-3 metadata commit. That is outside the two-phase commit: a
// crash inside the rm left some partitions removed and some not, with
// nothing to reconcile them from. Retiring instead puts the removal in
// the window .aiu.i.recoverPartTable already knows how to finish or undo,
// because a retired partition is indistinguishable from a swapped one to
// it — .old present, no .tmp:
//   crash before phase 3   the surviving metadata rowCount disagrees with
//                          what is on disk, so every .old is restored
//                          (rolled back to the pre-delete image)
//   crash after phase 3    the metadata rowCount (0 for a delete-all)
//                          agrees with the disk, so every .old is dropped
//                          (rolled forward)
// Returns `ok`retired!(every rename ran; the directories to roll back).
// On failure that set is recomputed from key probes — what the filesystem
// says moved — not from where the shell stopped.
.aiu.i.retirePartitions:{[pDirs]
    if[0=count pDirs; :`ok`retired!(1b;())];
    fps:{(-1_1_string x)} each pDirs;
    have:where .aiu.i.pexists each fps;
    if[0=count have; :`ok`retired!(1b;())];
    keep:pDirs have; fps:fps have;
    ops:fps,\:".old";
    // stale .old dirs from an earlier interrupted attempt (never present
    // on the happy path, so usually not a spawn at all)
    .aiu.i.rmDirs ops;
    cmds:{[fp;op] "mv ",.aiu.i.shq[fp]," ",.aiu.i.shq op}'[fps;ops];
    if[.aiu.i.shBatch cmds; :`ok`retired!(1b;keep)];
    `ok`retired!(0b;keep where .aiu.i.pexists each ops)};

// AIS-440: a partition DIRECTORY left holding nothing but the enumeration
// domain its splay was written with (or nothing at all) is debris, not
// data. .aiu.i.recover NAMES it as an unregistered directory (AIS-387) on
// every later load, and .aiu.i.dbPartVals keeps the name reserved, so a
// delete-all would permanently poison every partition value the table had
// ever used. Only directories the same call has just emptied are offered
// here, and the probe is what decides: a directory still holding another
// table's splay — two partitioned tables sharing a partition value is the
// ordinary case — is left exactly as it is.
.aiu.i.partDirSpent:{[p]
    k:@[key;hsym `$p;{()}];
    (11h=type k) and all k in enlist `sym};
.aiu.i.rmSpentPartDirs:{[paths]
    .aiu.i.rmDirs distinct paths where .aiu.i.partDirSpent each paths};

// Rollback a partition: remove swapped-in data, restore .old
.aiu.i.rollbackPartition:{[finalPath]
    fp:(-1_1_string finalPath);
    op:fp,".old";
    .aiu.i.rmDirs enlist fp;
    if[.aiu.i.pexists op;
        @[{.aiu.i.sh "mv ",.aiu.i.shq[x]," ",.aiu.i.shq y}[op];fp;::]]};

.aiu.persistTable:{[db;tbl]
    if[not all -11h=type each (db;tbl); :.aiu.err "database and table must be symbols"];
    .aiu.i.persistTableCore[db;tbl;0b]};

// AIS-425: the `persisted` an ack reports is the flag the WRITE produced,
// not the success of the persist CALL. insertData/updateData/deleteData
// all reported pRes[`success], and persistTableCore acks HONESTLY — it
// returns success:1b with persisted:0b whenever there was nothing to
// write (a non-table stub, an empty non-wal image, a columnless forced
// empty image). Every one of those became persisted:1b, so a caller
// acting on the flag believed an insert was durable when no file had been
// written: .aiu.insertData with a dictionary payload (the shape the
// Python client sends) acked persisted:1b over a table directory that
// held nothing but its metadata file. Both no-write cases answer 0b here:
// a FAILED persist (success:0b, result ()) and the in-memory `skip ack,
// whose result is a symbol and carries no flag.
.aiu.i.persistedFlag:{[r]
    if[not 99h=type r; :0b];
    if[not r`success; :0b];
    if[not 99h=type r`result; :0b];
    if[not `persisted in key r`result; :0b];
    1b~(r`result)`persisted};

// forceEmpty (AIS-135): the delete path persists the compacted/empty
// image even for non-walMode tables — a delete-all that skipped the
// write left the on-disk splay intact, so a restart resurrected every
// deleted row. The public persistTable keeps the skip (persisting an
// empty registry stub over a not-yet-loaded on-disk image would destroy
// it) but now acks it honestly (persisted:0b — nothing was written).
.aiu.i.persistTableCore:{[db;tbl;forceEmpty]
    // AIS-138 F8: no existence guard meant a false durability ack
    // (success + persisted:1b) for a table that was never created
    if[not db in key .aiu.registry; :.aiu.err "database ",string[db]," does not exist"];
    if[not tbl in key .aiu.registry db; :.aiu.err "Table name is not found"];
    // AIS-427, the legacy half of the rule. createDatabase/createTable now
    // refuse a colliding name, but a registry rebuilt from a store an older
    // library wrote — or one carried over from a case-SENSITIVE filesystem,
    // where both directories really do exist — can already hold the pair.
    // Reading is not the dangerous direction, so .aiu.i.recover and
    // .aiu.loadTable NAME it with a WARN and still serve; the WRITE is
    // where one directory silently becomes two registry entries' only home,
    // so it is refused here, before anything is staged. Same house pattern
    // as AIS-342's index name and AIS-417's column name.
    //
    // AIS-427 QA F1: the SCOPE of that refusal is the database and the table
    // ACTUALLY BEING WRITTEN — .aiu.i.foldAddErr answers only for the group
    // that contains `db` (resp. `tbl`). It used to be the whole registry via
    // the set rule, which made one legacy colliding database pair refuse
    // every persist in the store, including tables in databases that collide
    // with nothing. A pre-existing collision is refused at ITS OWN write and
    // named at load; it never makes an unrelated table read-only.
    if[count fe:.aiu.i.foldAddErr["database";key .aiu.registry;db];
        :.aiu.err "persist refused: ",fe];
    if[count fe:.aiu.i.foldAddErr["table";key .aiu.registry db;tbl];
        :.aiu.err "persist refused: ",fe];
    // AIS-112 fold-before-persist: a persisted graph must cover rowCount so
    // the stale-index detection (payload rowCount vs data rows) stays exact
    .aiu.i.foldDrain[db;tbl];
    tMeta:.aiu.registry[db][tbl];
    data:tMeta`data;
    // AIS-132: a walMode table persists even an EMPTY image (a full delete
    // must leave disk agreeing with memory before the log is truncated —
    // otherwise post-delete inserts would replay as already-covered)
    walMode:.aiu.i.dget[tMeta;`walMode;0b];
    // Non-table data (a fresh table's empty stub): nothing to write —
    // ack honestly (AIS-135: persisted:1b here was a false ack)
    if[98h<>type data; :.aiu.ok `persisted`table!(0b;tbl)];
    if[(0=count data) and (not walMode) and not forceEmpty;
        :.aiu.ok `persisted`table!(0b;tbl)];
    // forced empty image but no columns were ever inserted: a columnless
    // table cannot splay — nothing meaningful on disk to overwrite either
    if[(0=count data) and (not walMode) and 0=count cols data;
        :.aiu.ok `persisted`table!(0b;tbl)];
    partCol:tMeta`partitionColumn;
    if[`~partCol;
        // AIS-435, the WRITE. This is the branch that does the damage: a
        // non-partitioned table splays straight into <db>/<tbl>/, which is
        // the very directory a partition value of some other table owns.
        // createTable is the entry, but an image built before this guard can
        // already carry the pair, and a name only becomes a directory HERE.
        // ADD semantics: one table is being written, the partition values are
        // pre-existing.
        if[count fe:.aiu.i.crossNsErr["table name";"partition value";
                .aiu.i.dbPartVals db;tbl];
            :.aiu.err "persist refused: ",fe];
        path:` sv .aiu.dbPath[db],tbl,`;
        // AIS-135: bump the compaction generation BEFORE the image swap so
        // the durable image carries it; wal entries still in the log were
        // appended under the old generation and replay skips them even if
        // the truncate below never runs (the delete-compaction crash window)
        g:.aiu.i.walGen[db;tbl];
        if[walMode; .aiu.i.walGens[` sv (db;tbl)]:g+1];
        ok:.aiu.i.atomicPersistSplayed[db;tbl;path;data;1b];
        // AIS-132 compaction: the persisted image now covers every logged
        // row — truncate; the next durable insert starts a fresh log
        if[ok and walMode; .aiu.i.walTruncate[db;tbl]];
        if[walMode and not ok; .aiu.i.walGens[` sv (db;tbl)]:g];
        :$[ok;.aiu.ok `persisted`table!(1b;tbl);.aiu.err "persist failed for table ",string tbl]];
    // Partitioned: two-phase stage-then-swap with rollback
    parts:distinct data partCol;
    // AIS-139 F7: refuse to write any partition dir that would resolve
    // outside the db dir (defense-in-depth behind validPartVal)
    badPv:parts where not .aiu.i.partDirSafe each parts;
    if[0<count badPv;
        :.aiu.err "persist refused: partition value(s) escape the database directory: ",", " sv string badPv];
    // AIS-431, the WRITE chokepoint. Every value in `parts` is about to
    // become a directory in this one call, so the question here is genuinely
    // the SET one: do any TWO of the directories I am about to write land on
    // the same name? No add call can answer that — an add only ever compares
    // one arriving value against a scope that already exists.
    //
    // This is also what makes condition 2 work: an image that already
    // carries a colliding pair (a store built on a case-SENSITIVE volume and
    // copied here, where `eu and `EU were two legitimate partitions) LOADS
    // and SERVES, and is refused exactly here, at the next persist. The
    // scope is this table's own values, so it can never make a neighbouring
    // table read-only — the e57bc8d failure mode.
    pvNames:`$string each parts;
    if[count fe:.aiu.i.foldSetErr["partition value";pvNames];
        :.aiu.err "persist refused: ",fe];
    // AIS-435 in the other direction, at the same chokepoint: a partition
    // value that lands on a table name in this database. ADD per value —
    // the table names are pre-existing and one value is being written.
    pvOther:(key .aiu.registry db) except tbl;
    pvX:{[o;n] .aiu.i.crossNsErr["partition value";"table name";o;n]}[pvOther] each pvNames;
    if[0<count pvX:pvX where 0<count each pvX;
        :.aiu.err "persist refused: ",first pvX];
    // AIS-440: the partition directories this image no longer has rows
    // for, computed HERE — before anything is staged — so they can be
    // retired inside the same two-phase commit as the swap rather than
    // removed by a bare rm after it. The set is what it always was: an
    // entry of the db dir that is not one of this image's partition
    // values, is not the table dir itself, and does hold a splay of THIS
    // table. `parts` is empty for a delete-all, so that case is simply
    // "every directory the table still has" and needs no special case at
    // all — which is the whole point: the filtered and the unfiltered
    // delete-all now reach the same line.
    dbDir:.aiu.dbPath db;
    partSyms:{`$string x} each parts;
    allDirs:@[key;dbDir;`$()];
    staleDirs:allDirs where {[dbDir;tbl;partSyms;d]
        (not d in partSyms,enlist tbl) and not ()~@[key;` sv dbDir,d,tbl,`;{()}]
    }[dbDir;tbl;partSyms] each allDirs;
    stalePaths:{[dbDir;tbl;d] ` sv dbDir,d,tbl,`}[dbDir;tbl] each staleDirs;
    pDirs:{[db;tbl;partCol;data;pv]
        pDir:` sv .aiu.dbPath[db],(` $ string pv),tbl,`;
        pDir}[db;tbl;partCol;data] each parts;
    pDatas:{[partCol;data;pv]
        pdata:data where data[partCol]=pv;
        ![pdata;();0b;enlist partCol]}[partCol;data] each parts;
    // Phase 1: Stage all partitions (write to .tmp, no swap)
    stageResults:.aiu.i.stagePartition[db;tbl;;] .'flip (pDirs;pDatas);
    if[not all stageResults;
        .aiu.i.rmDirs {(-1_1_string .aiu.i.stagingPath x)} each pDirs;
        :.aiu.err "persist failed for table ",string[tbl]," (staging failed)"];
    // Phase 1b: Persist partition index objects to staging dirs
    {[db;tbl;pDir;pv]
        staging:.aiu.i.stagingPath pDir;
        .aiu.i.persistPartIndexesToDir[db;tbl;pv;staging]
    }[db;tbl] .' flip (pDirs;parts);
    // Phase 2: Swap all partitions in ONE spawn (keep .old for rollback)
    sw:.aiu.i.swapPartitions pDirs;
    .aiu.i.tmp.swapFailed:not sw`ok;
    .aiu.i.tmp.swappedDirs:sw`swapped;
    if[.aiu.i.tmp.swapFailed;
        // Rollback every partition the filesystem says moved
        {.aiu.i.rollbackPartition x} each .aiu.i.tmp.swappedDirs;
        // Clean up staging dirs for unswapped partitions
        .aiu.i.rmDirs {(-1_1_string .aiu.i.stagingPath x)} each pDirs;
        // Clean up .old dirs from rolled-back partitions
        .aiu.i.rmDirs {(-1_1_string .aiu.i.oldPath x)} each .aiu.i.tmp.swappedDirs;
        :.aiu.err "persist failed for table ",string[tbl]," (swap failed, rolled back)"];
    // Phase 2b (AIS-440): retire the partitions this image dropped, in the
    // same commit and by the same rename. A failure here rolls back the
    // swap too — the two halves are one image.
    rt:.aiu.i.retirePartitions stalePaths;
    if[not rt`ok;
        {.aiu.i.rollbackPartition x} each (rt`retired),.aiu.i.tmp.swappedDirs;
        .aiu.i.rmDirs {(-1_1_string .aiu.i.stagingPath x)} each pDirs;
        .aiu.i.rmDirs {(-1_1_string .aiu.i.oldPath x)} each (rt`retired),pDirs;
        :.aiu.err "persist failed for table ",string[tbl]," (partition retire failed, rolled back)"];
    // Phase 3: Write metadata
    tblPath:` sv .aiu.dbPath[db],tbl,`;
    // AIS-296: the table dir exists on every persist after the first
    if[not .aiu.i.pexists -1_1_string tblPath;
        @[{.aiu.i.sh "mkdir -p ",.aiu.i.shq -1_1_string x};tblPath;::]];
    mOk:.aiu.i.persistMeta[db;tbl];
    if[not mOk;
        // Rollback ALL partitions — the swapped ones and the retired ones
        {.aiu.i.rollbackPartition x} each pDirs,rt`retired;
        .aiu.i.rmDirs {(-1_1_string .aiu.i.oldPath x)} each pDirs,rt`retired;
        :.aiu.err "persist failed for table ",string[tbl]," (metadata failed, rolled back)"];
    // Success: clean up .old dirs - one spawn for every directory, the
    // swapped and the retired together (AIS-440: this is the same spawn
    // the bare stale-dir rm used to be, so the budget is unchanged)
    .aiu.i.rmDirs {(-1_1_string .aiu.i.oldPath x)} each pDirs,rt`retired;
    // AIS-440: and the partition directories this call has just emptied
    .aiu.i.rmSpentPartDirs {[dbDir;d] (-1_1_string ` sv dbDir,d,`)}[dbDir] each staleDirs;
    .aiu.ok `persisted`table!(1b;tbl)};

.aiu.persistBM25Index:{[db;tbl;idxName]
    // AIS-262 W6: existence checks and a protected write — a missing table
    // or index used to reach .ai.bm25.write as a raw signal
    if[not all -11h=type each (db;tbl;idxName); :.aiu.err "database, table and index must be symbols"];
    if[not db in key .aiu.registry; :.aiu.err "database ",string[db]," does not exist"];
    if[not tbl in key .aiu.registry db; :.aiu.err "Table name is not found"];
    tMeta:.aiu.registry[db][tbl];
    if[not idxName in key tMeta`indexObjects; :.aiu.err "index not found: ",string idxName];
    idxObj:tMeta[`indexObjects][idxName];
    if[not idxObj[`type]=`bm25; :.aiu.err "Index is not BM25 type"];
    w:@[{.ai.bm25.write[x;y;z];`ok}[.aiu.dbPath db;;idxName];idxObj`bm25;{[e] "bm25 write failed: ",e}];
    if[10h=type w; :.aiu.err w];
    .aiu.ok `persisted`path`index!(1b;.aiu.dbPath db;idxName)};

// Materialize splayed data: force nested list columns (type>76) to generic lists
// so that .ai.bm25.put and similar functions accept them
// Coerce a single column from mapped type 77 to generic type 0 using functional update
// (splayed tables reject @[tbl;col;f] with 'splay — must use ![tbl;();0b;...])
.aiu.i.unmapCol:{[tbl;c] ![tbl;();0b;enlist[c]!enlist ({x} each;c)]};
// Selective materialization: keep data memory-mapped, only coerce columns that
// specific .ai libs reject in mapped form (BM25 token columns, char-list columns)
.aiu.i.materialize:{[x;idxs]
    d:0!x;
    // AIS-340: get of a splay DIRECTORY returns a table carrying the splayed
    // flag (.Q.qp answers 0b); set refuses to write that object to any
    // directory, so an unmutated reload could never be re-persisted. Rebuild
    // the table object from references to the still-mapped columns — no
    // column is copied (192 bytes), the columns stay mapped. After a later
    // re-persist those columns remain mapped to the swapped-out inodes
    // (POSIX keeps them readable; disk is released when the mapping is).
    if[0b~.Q.qp d; d:flip cols[d]!d cols d];
    if[0=count d;:d];
    // Find columns referenced by BM25 indexes (they reject type 77)
    bm25Cols:$[0=count idxs;`$();
        {x`column} each idxs where {`bm25~x`type} each idxs];
    // Find all nested columns that are non-numeric (char-lists type 10h, long-lists type 7h)
    // These need coercion because .ai.bm25 and .ai.fuzzy reject mapped type 77
    nested:(cols d) where {77h=type x} each d cols d;
    nested:nested where {(abs type first x) in 7 10h} each d nested;
    // Coerce: BM25 columns + any non-numeric nested columns
    tgt:distinct bm25Cols,nested;
    tgt:tgt inter cols d;
    .aiu.i.unmapCol/[d;tgt]};

// AIS-203: resolve enumerated symbol columns of a loaded splay against the
// sym file the splay was written with. Persist enumerates (.Q.en) against
// the splay's PARENT dir — <db>/sym for a table-level splay, <db>/<part>/sym
// for each partition slice. A fresh process has no `sym global, so the
// mapped columns were unresolvable — comparisons threw 'type, and a wal
// replay (or any insert) appending plain symbols silently turned the column
// into a mixed list with the right row count. `int$ on an unresolved
// enumeration yields the indices, so resolution needs no domain variable
// and stays scoped to that one file, so databases with different sym files
// can share one gateway. Loud on a missing/short domain: never serve nulls.
// symDir: the directory holding the sym file. Returns the table (symbol
// columns plain, 11h) or an error string.
.aiu.i.deenum:{[symDir;t]
    t:0!t;
    ecs:(cols t) where {(type x) within 20 76h} each t cols t;
    if[0=count ecs; :t];
    dom:@[get;` sv symDir,`sym;{`symbol$()}];
    idx:{`int$x} each t ecs;
    if[any {[n;i] $[count i;n<=max i;0b]}[count dom] each idx;
        :"sym domain ",string[` sv symDir,`sym]," is missing or truncated (enumerated columns: ",(", " sv string ecs),")"];
    ![t;();0b;ecs!{[d;c] ({[d;x] d `int$x}[d];c)}[dom] each ecs]};

.aiu.i.loadPartitioned:{[db;tbl]
    tMeta:.aiu.registry[db][tbl];
    partCol:tMeta`partitionColumn;
    dbDir:.aiu.dbPath db;
    dirs:@[{key x};dbDir;`$()];
    dirs:dirs except tbl;
    // A partition dir must hold a real splay of this table (.d present) —
    // a bare `key` probe admits stray entries like the db-root sym file
    // (key on a missing path returns (), not an error), which used to make
    // dirs non-empty for every enumerated store (AIS-116)
    dirs:dirs where {[dbDir;tbl;d] 0<count @[get;` sv dbDir,d,tbl,`.d;{`$()}]}[dbDir;tbl] each dirs;
    if[0=count dirs;
        path:.aiu.tblPath[db;tbl];
        // Check if table was ever persisted (has .d file)
        dFile:@[get;` sv path,`.d;{`$()}];
        if[0=count dFile; :()];
        data:@[get;path;{[e] .aiu.log[`ERROR;`load;"load failed: ",e];`LOAD_ERROR}];
        if[data~`LOAD_ERROR;
            :.aiu.err "failed to load table ",string[tbl]," from disk"];
        if[98h=type data;
            data:.aiu.i.materialize[data;tMeta`indexes];
            // AIS-116: legacy unified-splay store — the whole table lives
            // as ONE table-level splay (partition column included) with no
            // partition dirs. Group it into partData + rebuild the
            // partition indexes (the same registry state a per-partition
            // load produces) so later inserts don't rebuild the unified
            // view from empty partData and silently drop the loaded rows.
            // No global rebuildIndexes: partitioned tables serve from
            // partIndexes. A splay missing the partition column cannot be
            // grouped — refuse loudly rather than half-load.
            if[not partCol in cols data;
                :.aiu.err "legacy unified-splay load: partition column ",string[partCol]," missing from persisted data for table ",string tbl];
            // AIS-203: resolve every enumerated column (partition column
            // included, so partData keys are plain syms) against <db>/sym
            data:.aiu.i.deenum[dbDir;data];
            if[10h=type data; :.aiu.err data];
            .aiu.i.syncPartData[db;tbl;data]];
        :()];
    idxs:tMeta`indexes;
    pLoadResults:{[db;tbl;dbDir;idxs;d]
        path:` sv dbDir,d,tbl,`;
        // Check path exists before attempting load
        dFile:@[get;` sv path,`.d;{`$()}];
        if[0=count dFile; :()];
        pdata:@[get;path;{[e] .aiu.log[`ERROR;`load;"load partition failed: ",e];`LOAD_ERROR}];
        if[pdata~`LOAD_ERROR;
            :"partition ",string[d]," load failed"];
        if[98h=type pdata;
            pv:`$string d;
            pdata:.aiu.i.deenum[` sv dbDir,d;.aiu.i.materialize[pdata;idxs]];   / AIS-203: <db>/<part>/sym
            if[10h=type pdata; :"partition ",string[d],": ",pdata];
            .[`.aiu.registry;(db;tbl;`partData;pv);:;pdata]];
        ()
    }[db;tbl;dbDir;idxs] each dirs;
    loadErrors:pLoadResults where 10h=type each pLoadResults;
    if[0<count loadErrors;
        :.aiu.err "partition load errors: ",", " sv loadErrors];
    .aiu.i.rebuildUnified[db;tbl];
    // Validate metadata rowCount against total loaded rows
    tblPath:` sv dbDir,tbl,`;
    metaPath:hsym `$1_string[tblPath],"aiumeta";
    mdata:@[get;metaPath;{()!()}];
    if[99h=type mdata;
        if[`rowCount in key mdata;
            // count the loaded partitions, not the unified view — the
            // check must reflect what was read from disk regardless of
            // the rebuilt view's state
            pd:.aiu.registry[db][tbl][`partData];
            totalRows:$[0=count pd;0j;`long$sum count each value pd];
            if[not totalRows=mdata`rowCount;
                // AIS-138 F6: do not leave a torn registry (some partitions
                // loaded) behind the error — reset to the empty stub
                .[`.aiu.registry;(db;tbl;`partData);:;()!()];
                .[`.aiu.registry;(db;tbl;`partIndexes);:;()!()];
                .[`.aiu.registry;(db;tbl;`partRows);:;(`symbol$())!()];
                .[`.aiu.registry;(db;tbl;`data);:;([])];
                .[`.aiu.registry;(db;tbl;`rowCount);:;0j];
                :.aiu.err "integrity check failed for ",string[tbl],
                    ": metadata rowCount ",string[mdata`rowCount],
                    " but loaded ",string[totalRows]," rows"]]];
    // AIS-297: the dataHash fingerprint against the rebuilt unified image —
    // the same view .aiu.i.metaBuild described at persist time
    uniLoaded:.aiu.registry[db][tbl][`data];
    if[98h=type uniLoaded;
        .aiu.i.metaHashWarn[tbl;mdata;cols uniLoaded;count uniLoaded]];
    // Try to load persisted partition index objects (fall back to rebuild)
    {[db;tbl;dbDir;d]
        pv:`$string d;
        dirPath:` sv dbDir,d,tbl,`;
        .aiu.i.loadPersistedPartIndexes[db;tbl;pv;dirPath]
    }[db;tbl;dbDir] each dirs};

// Try to load a single persisted index object from a directory path
// Returns the loaded index object, or (::) if not found / stale / failed
// `sibNms` is the whole index-name set of the table (AIS-427 QA F2).
.aiu.i.loadOnePersistedIndex:{[dirPath;idxDef;dataRowCount;sibNms]
    nm:idxDef`name;
    typ:idxDef`type;
    // Flat/qFlat have no persisted index objects (bm25 does since AIS-512)
    if[typ in `flat`qFlat;:(::)];
    // AIS-427 QA F2: .aiu.i.idxFoldKeep deliberately writes NEITHER artefact
    // for a fold-colliding index pair — which of the two a single surviving
    // aiuidx_ file belonged to is exactly what cannot be recovered. So the
    // file is absent BY DESIGN, and reporting that as the OS's "index load
    // failed: ./...: No such file or directory" (once per name per
    // partition) named the symptom and hid the cause: the library blaming
    // the filesystem for a file the library chose not to write. Recognise
    // the refused name BEFORE reaching for the file and say what happened.
    // The (::) return lands in the caller's existing rebuild branch, so the
    // recovery is unchanged — only the message is.
    if[count fe:.aiu.i.foldAddErr["index";sibNms;nm];
        .aiu.log[`WARN;`load;"index ",string[nm]," has no persisted artefact — ",fe,
            " — refused at persist, rebuilding from its column"];
        :(::)];
    idxPath:hsym `$(1_string dirPath),"aiuidx_",string nm;
    payload:@[get;idxPath;{[e] .aiu.log[`WARN;`load;"index load failed: ",e];::}];
    if[payload~(::);:(::)];
    // Validate payload is dict with obj, rowCount, type
    if[not 99h=type payload;:(::)];
    if[not all `obj`rowCount`type in\: key payload;:(::)];
    // Stale detection: reject if rowCount doesn't match current data
    if[not payload[`rowCount]=dataRowCount;
        .aiu.log[`INFO;`load;"stale index ",string[nm],": index rows ",string[payload`rowCount]," vs data rows ",string dataRowCount];
        :(::)];
    // Type must match (`hnswseg / `hnswmm payloads belong to hnsw index
    // defs — AIS-125 fourth pass / AIS-129; older libraries reject them
    // here and rebuild)
    if[not (payload[`type]=typ) or (typ=`hnsw) and payload[`type] in `hnswseg`hnswmm;:(::)];
    // hnsw callers get the whole payload (segment reconstruction needs it);
    // a dict return marks a `hnswseg/`hnswmm payload, a raw graph a legacy one
    $[(typ=`hnsw) and payload[`type] in `hnswseg`hnswmm;payload;payload`obj]};

// AIS-129 load helpers. ld: `dirPath`nm`lv`rc load context.
// Per-sealed-segment gEmbs at load: level >=1 maps the persisted side
// file (get of a nested-list file returns a mapped anymap, O(1)); the
// guard is a type/count check, NEVER (::)~ — matching a possibly mapped
// value materializes it (the AIS-125 fifth-pass lesson). Fallback is
// today's materializing slice, so correctness never depends on side files.
.aiu.i.segEmbsLoad:{[ld;embs;st;ln;i]
    if[ld[`lv]>=1;
        bn:"aiuseg_",string[ld`nm],"_",i;
        // AIS-343: check the file pair BEFORE the map — a halved '#'
        // companion here is a SIGSEGV inside the slice, not an error
        why:.aiu.i.artefactWhy[1_string ld`dirPath;bn;.aiu.i.dget[ld;`artefacts;::];0b];
        if[0<count why;
            .aiu.log[`WARN;`load;"side file ",i," failed its integrity check (",why,
                ") for ",string[ld`nm]," — materializing"];
            :embs st+til ln];
        sg:@[get;hsym `$(1_string ld`dirPath),bn;{::}];
        if[(not 101h=type sg) and ln=count sg;:sg];
        .aiu.log[`WARN;`load;"side file ",i," missing/stale for ",string[ld`nm]," — materializing"]];
    embs st+til ln};

// Out-of-line graph file (`hnswmm payloads): mapped anymap on success,
// (::) on failure — the caller rebuilds
.aiu.i.graphLoad:{[ld;sfx]
    bn:"aiugraph_",string[ld`nm],"_",sfx;
    // AIS-343: the pre-map check. Its (::) lands in the caller's existing
    // rebuild branch, so a corrupt graph file costs a rebuild, never the
    // process.
    why:.aiu.i.artefactWhy[1_string ld`dirPath;bn;.aiu.i.dget[ld;`artefacts;::];1b];
    if[0<count why;
        .aiu.log[`WARN;`load;"graph file failed its integrity check: ",why," — rebuilding"];
        :(::)];
    @[get;hsym `$(1_string ld`dirPath),bn;
        {[e] .aiu.log[`WARN;`load;"graph file load failed: ",e];::}]};

// Build the in-memory hnsw idxObj from a persisted payload (AIS-125
// fourth pass + AIS-129 mmapLevel). Cases: a `hnswseg payload (dict)
// reconstructs the sealed segments with gEmbs from side files (level
// >=1, mapped) or slices from the data column (level 0 / fallback); a
// `hnswmm payload additionally takes its graphs from out-of-line files
// — mapped at level 2, deep-copied to heap (-9!-8!) below it, and a
// missing graph file returns (::) so the caller rebuilds; a legacy
// monolithic graph over the current cap is wrapped as ONE oversized
// sealed segment with an empty growing segment; an under-cap legacy
// graph keeps the pre-segmentation monolithic shape byte-for-byte.
.aiu.i.hnswIdxFromPayload:{[ld;obj;metric;dims;col;M;ef;embs]
    rc:ld`rc;
    base:`type`metric`dims`column`M`efConstruction!(`hnsw;metric;dims;col;M;ef);
    if[99h=type obj;
        isMM:`hnswmm=obj`type;
        sts:`long$obj`segStarts; lns:`long$obj`segLens; gs:`long$obj`segStart;
        nseg:count sts;
        // AIS-343: the recorded artefact lengths/digests travel with the
        // payload. A payload without the key predates AIS-343 —
        // the structural checks still run, the recorded ones cannot, and
        // the operator is told so ONCE per index.
        arte:.aiu.i.dget[obj;`artefacts;::];
        // AIS-343 (QA 19j): the notice keys off WHAT IS ON DISK, never
        // off the payload key alone. An EMPTY record is exactly what a
        // level-0 persist writes, so a hand-emptied one is
        // indistinguishable from it — and before this it checked nothing
        // AND suppressed the notice. A store with mapped artefacts on
        // disk and no record for them now gets the same one notice an
        // ABSENT key gets; a level-0 store (no such files) stays silent.
        noRec:$[99h=type arte;0=count key arte;1b];
        if[noRec;
            if[0<count .aiu.i.artOnDisk[1_string ld`dirPath;ld`nm];
                .aiu.log[`WARN;`load;"index artefacts unchecked for ",string[ld`nm],
                    " (no artefact record in the payload — written before AIS-343, or emptied)",
                    " — re-persist to record artefact lengths"]]];
        ld:ld,enlist[`artefacts]!enlist arte;
        gobjs:$[isMM;.aiu.i.graphLoad[ld;] each string til nseg;obj`segObjs];
        gG:$[isMM;$[(rc>gs) or 0=nseg;.aiu.i.graphLoad[ld;"g"];()];obj`obj];
        // AIS-343: post-map geometry. A graph file whose BYTES check out
        // can still hold a well-formed wrong object — another store's
        // graph, a plain list, an atom, or a main file truncated to one
        // item. Before this the only guard was the payload rowCount, and
        // a wrong graph reached .aiu.search as a raw 'length / 'value.
        if[isMM;
            if[0<nseg;
                gobjs:{[nm;g;want;i]
                    if[.aiu.i.graphShapeOk[g;want]; :g];
                    .aiu.log[`WARN;`load;"graph file aiugraph_",string[nm],"_",i,
                        " has the wrong shape for ",string[want]," rows — rebuilding"];
                    (::)}[ld`nm] .' flip (gobjs;lns;string til nseg)];
            gwant:$[0=nseg;rc;rc-gs];
            if[gwant>0;
                if[not .aiu.i.graphShapeOk[gG;gwant];
                    .aiu.log[`WARN;`load;"graph file aiugraph_",string[ld`nm],
                        "_g has the wrong shape for ",string[gwant]," rows — rebuilding"];
                    gG:(::)]]];
        // AIS-343: type tests, never `~ (::)`. Matching a MAPPED anymap
        // against (::) walks the whole object — it is the line that
        // SIGSEGVed on a short '#' companion, and it walked every graph
        // on every healthy load. The same rule AIS-125 already applied
        // to gEmbs at .aiu.i.segEmbsLoad.
        if[isMM and ld[`lv]<2;
            gobjs:{$[101h=type x;x;-9!-8!x]} each gobjs;
            if[(not 101h=type gG) and 0<count gG; gG:-9!-8!gG]];
        / any, not 0<sum: sum over an empty list is () and the emptiness
        / would propagate into if[bad] as 'type (zero-segment hnswmm)
        bad:$[isMM;(101h=type gG) or any 101h=type each gobjs;0b];
        if[bad;
            .aiu.log[`WARN;`load;"graph file missing for ",string[ld`nm]," — rebuilding"];
            :(::)];
        if[isMM and 0=nseg;
            // hnswmm monolithic / legacy-oversize (mirrors the raw-payload
            // branches below with the out-of-line graph)
            if[rc>.aiu.i.hnswSegCap dims;
                :base,`hnsw`tailWM`gEmbs`segs`segStart!(
                    ();rc;();enlist `hnsw`start`len`gEmbs!(gG;0;rc;embs);rc)];
            :base,`hnsw`tailWM`gEmbs`segs`segStart!(gG;rc;embs;();0)];
        segs:{[ld;embs;g;st;ln;i] `hnsw`start`len`gEmbs!(g;st;ln;.aiu.i.segEmbsLoad[ld;embs;st;ln;i])}[ld;embs] .'
            flip (gobjs;sts;lns;string til nseg);
        :base,`hnsw`tailWM`gEmbs`segs`segStart!(
            gG;rc;$[rc>gs;.aiu.i.segEmbsLoad[ld;embs;gs;rc-gs;"g"];()];segs;gs)];
    if[rc>.aiu.i.hnswSegCap dims;
        :base,`hnsw`tailWM`gEmbs`segs`segStart!(
            ();rc;();enlist `hnsw`start`len`gEmbs!(obj;0;rc;embs);rc)];
    base,`hnsw`tailWM`gEmbs`segs`segStart!(obj;rc;embs;();0)};

// Try to load persisted index objects instead of rebuilding (non-partitioned)
.aiu.i.loadPersistedIndexes:{[db;tbl]
    tMeta:.aiu.registry[db][tbl];
    idxDefs:tMeta`indexes;
    if[0=count idxDefs;:()];
    data:tMeta`data;
    if[(0=count data) or 98h<>type data;:()];
    nms:idxDefs[;`name];
    dataRC:count data;
    dirPath:.aiu.tblPath[db;tbl];
    objs:{[dirPath;data;dataRC;sibNms;idxDef]
        prm:.aiu.i.dget[idxDef;`params;()!()];
        typ:idxDef`type;
        // Try to load persisted index
        obj:.aiu.i.loadOnePersistedIndex[dirPath;idxDef;dataRC;sibNms];
        if[not obj~(::);
            // AIS-512: a bm25 payload is wrapped (k/b from the idxDef params)
            // after its shape check; a wrong shape falls through to the rebuild
            if[typ=`bm25;
                w:.aiu.i.bm25FromPayload[idxDef;obj;dataRC];
                if[not w~(::);:w]];
            metric:$[99h=type prm;.aiu.i.dget[prm;`metric;`L2];`L2];
            dims:$[99h=type prm;.aiu.i.dget[prm;`dims;.aiu.vecDims data[idxDef`column]];.aiu.vecDims data[idxDef`column]];
            // AIS-140 F14: restored objects carry the same tuning knobs the
            // build now carries (efSearch when set; nprobe with default 2)
            efsK:$[(99h=type prm) and `efSearch in key prm;enlist[`efSearch]!enlist prm`efSearch;()!()];
            if[typ=`hnsw;
                M:$[99h=type prm;.aiu.i.dget[prm;`M;32];32];
                ef:$[99h=type prm;.aiu.i.dget[prm;`efConstruction;64];64];
                // tailWM=dataRC: persist folds the tail first, so a persisted graph covers all rows (AIS-112)
                ld:`dirPath`nm`lv`rc!(dirPath;idxDef`name;.aiu.i.mmapLevelFor idxDef;dataRC);
                hr:.aiu.i.hnswIdxFromPayload[ld;obj;metric;dims;idxDef`column;M;ef;data idxDef`column];
                if[not hr~(::);:hr,efsK]];
            if[typ=`ivf;
                nc:$[99h=type prm;.aiu.i.dget[prm;`nclusters;8];8];
                np:$[99h=type prm;.aiu.i.dget[prm;`nprobe;2];2];
                repPts:@[{.ai.ivf.centroids x};obj;{`$()}];
                :`type`metric`dims`column`nclusters`nprobe`repPts`ivf!(typ;metric;dims;idxDef`column;nc;np;repPts;obj)];
            if[typ=`ivfpq;
                nc:$[99h=type prm;.aiu.i.dget[prm;`nclusters;8];8];
                ns:$[99h=type prm;.aiu.i.dget[prm;`nsplits;2];2];
                nb:$[99h=type prm;.aiu.i.dget[prm;`nbits;8];8];
                np:$[99h=type prm;.aiu.i.dget[prm;`nprobe;2];2];
                :`type`metric`dims`column`nclusters`nsplits`nbits`nprobe`ivfpq!(typ;metric;dims;idxDef`column;nc;ns;nb;np;obj)]];
        // Fallback: rebuild from data
        .aiu.i.buildIndexFromData[data;idxDef]
    }[dirPath;data;dataRC;nms] each idxDefs;
    .[`.aiu.registry;(db;tbl;`indexObjects);:;nms!objs]};

// Try to load persisted index objects for a single partition
.aiu.i.loadPersistedPartIndexes:{[db;tbl;pv;dirPath]
    tMeta:.aiu.registry[db][tbl];
    idxDefs:tMeta`indexes;
    if[0=count idxDefs;:()];
    pdata:tMeta[`partData][pv];
    if[(0=count pdata) or 98h<>type pdata;:()];
    nms:idxDefs[;`name];
    dataRC:count pdata;
    objs:{[dirPath;pdata;dataRC;sibNms;idxDef]
        prm:.aiu.i.dget[idxDef;`params;()!()];
        typ:idxDef`type;
        obj:.aiu.i.loadOnePersistedIndex[dirPath;idxDef;dataRC;sibNms];
        if[not obj~(::);
            // AIS-512: same bm25 branch as the non-partitioned loader
            if[typ=`bm25;
                w:.aiu.i.bm25FromPayload[idxDef;obj;dataRC];
                if[not w~(::);:w]];
            metric:$[99h=type prm;.aiu.i.dget[prm;`metric;`L2];`L2];
            dims:$[99h=type prm;.aiu.i.dget[prm;`dims;.aiu.vecDims pdata[idxDef`column]];.aiu.vecDims pdata[idxDef`column]];
            efsK:$[(99h=type prm) and `efSearch in key prm;enlist[`efSearch]!enlist prm`efSearch;()!()];
            if[typ=`hnsw;
                M:$[99h=type prm;.aiu.i.dget[prm;`M;32];32];
                ef:$[99h=type prm;.aiu.i.dget[prm;`efConstruction;64];64];
                // tailWM=dataRC: persisted graphs cover all partition rows (AIS-112)
                ld:`dirPath`nm`lv`rc!(dirPath;idxDef`name;.aiu.i.mmapLevelFor idxDef;dataRC);
                hr:.aiu.i.hnswIdxFromPayload[ld;obj;metric;dims;idxDef`column;M;ef;pdata idxDef`column];
                if[not hr~(::);:hr,efsK]];
            if[typ=`ivf;
                nc:$[99h=type prm;.aiu.i.dget[prm;`nclusters;8];8];
                np:$[99h=type prm;.aiu.i.dget[prm;`nprobe;2];2];
                repPts:@[{.ai.ivf.centroids x};obj;{`$()}];
                :`type`metric`dims`column`nclusters`nprobe`repPts`ivf!(typ;metric;dims;idxDef`column;nc;np;repPts;obj)];
            if[typ=`ivfpq;
                nc:$[99h=type prm;.aiu.i.dget[prm;`nclusters;8];8];
                ns:$[99h=type prm;.aiu.i.dget[prm;`nsplits;2];2];
                nb:$[99h=type prm;.aiu.i.dget[prm;`nbits;8];8];
                np:$[99h=type prm;.aiu.i.dget[prm;`nprobe;2];2];
                :`type`metric`dims`column`nclusters`nsplits`nbits`nprobe`ivfpq!(typ;metric;dims;idxDef`column;nc;ns;nb;np;obj)]];
        .aiu.i.buildIndexFromData[pdata;idxDef]
    }[dirPath;pdata;dataRC;nms] each idxDefs;
    .[`.aiu.registry;(db;tbl;`partIndexes;pv);:;nms!objs]};

.aiu.i.loadSplayed:{[db;tbl]
    path:.aiu.tblPath[db;tbl];
    // Pre-load column consistency check (detect mismatched column lengths)
    dPath:` sv path,`.d;
    colNames:@[get;dPath;{`$()}];
    metaPath:hsym `$1_string[path],"aiumeta";
    mdata:@[get;metaPath;{()!()}];
    // No .d file means table was never persisted — nothing to load from
    // disk. AIS-138 F15: unless surviving metadata says rows WERE
    // persisted — a lost splay must fail the same integrity contract a
    // mismatched one does, never serve silent-empty with success:1b.
    if[0=count colNames;
        if[99h=type mdata;
            if[0<.aiu.i.dget[mdata;`rowCount;0];
                :.aiu.err "integrity check failed for ",string[tbl],
                    ": metadata rowCount ",string[mdata`rowCount],
                    " but splay data files are missing"]];
        :.aiu.ok .aiu.registry[db][tbl][`data]];
    if[0<count colNames;
        // AIS-343: check every column file BEFORE the map. `count get` on
        // a column truncated below its 4096-byte header is a SIGSEGV, and
        // a last-page truncation loaded silently and served a corrupt
        // vector. A column is REFUSED by name — never rebuilt — because
        // the data column is the table's only copy of the truth.
        colRec:$[99h=type mdata;.aiu.i.dget[mdata;`colBytes;::];::];
        // AIS-343 (QA 19k): aiumeta written before AIS-343 — or by a
        // library that dropped the key — records no column lengths. The
        // structural checks still apply, but the recorded ones cannot,
        // and a last-page truncation of a column is invisible without
        // them. Say so once per table instead of loading in silence.
        // The test is "column files HERE with no per-column record", not
        // "colBytes is empty": a partitioned store's column files live
        // per partition and its table-level record is legitimately empty
        // (AIS-297), so an emptiness test would warn on every one of them.
        recCols:$[99h=type colRec;key colRec;`symbol$()];
        if[not any colNames in recCols;
            .aiu.log[`WARN;`load;"column lengths unrecorded for ",string[tbl],
                " (metadata written before AIS-343) — re-persist to record them"]];
        colWhy:{[path;rec;c]
            .aiu.i.artefactWhy[1_string path;string c;rec;0b]}[path;colRec] each colNames;
        colBad:colWhy where 0<count each colWhy;
        if[0<count colBad;
            :.aiu.err "integrity check failed for ",string[tbl],": ",first colBad];
        // AIS-262 W3: count INSIDE the trap — count of the -1j sentinel atom is 1,
        // so a lost column file used to register as a one-row column
        counts:{@[{count get x};` sv x,y;{-1j}]}[path] each colNames;
        missing:colNames where counts=-1j;
        if[0<count missing;
            :.aiu.err "integrity check failed for ",string[tbl],": missing column file(s): ",", " sv string missing];
        good:counts where counts>-1j;
        if[(0<count good) and 1<count distinct good;
            :.aiu.err "integrity check failed for ",string[tbl],": mismatched column file lengths"]];
    data:@[get;path;{[e] .aiu.log[`ERROR;`load;"load failed: ",e];`LOAD_ERROR}];
    if[data~`LOAD_ERROR;
        :.aiu.err "failed to load table ",string[tbl]," from disk"];
    if[98h<>type data;
        :.aiu.err "loaded data is not a table for ",string tbl];
    data:.aiu.i.materialize[data;.aiu.registry[db][tbl][`indexes]];
    // AIS-203: symbol columns become plain (11h) before the registry write —
    // and so before loadTable's wal replay appends onto them
    data:.aiu.i.deenum[.aiu.dbPath db;data];
    if[10h=type data; :.aiu.err data];
    // Metadata consistency check (rowCount)
    if[99h=type mdata;
        if[`rowCount in key mdata;
            if[not (count data)=mdata`rowCount;
                :.aiu.err "integrity check failed for ",string[tbl],
                    ": metadata rowCount ",string[mdata`rowCount],
                    " but disk has ",string count data]]];
    // AIS-297: the dataHash fingerprint against what actually loaded
    .aiu.i.metaHashWarn[tbl;mdata;cols data;count data];
    // AIS-135: adopt the image's compaction generation before wal replay
    if[99h=type mdata;
        .aiu.i.walGens[` sv (db;tbl)]:`long$.aiu.i.dget[mdata;`walGen;0]];
    .[`.aiu.registry;(db;tbl;`data);:;data];
    .[`.aiu.registry;(db;tbl;`rowCount);:;count data];
    .aiu.i.loadPersistedIndexes[db;tbl];
    .aiu.ok data};

// ---- AIS-436 F1: the PROVENANCE of a column name ----
//
// The grandfathered set (`legacyNames) exempts a name from the convention
// rule, so what may enter it has to be a name that GENUINELY CAME OFF DISK.
// Reading it off the loaded registry data was not that: .aiu.i.loadSplayed
// short-circuits when there is no .d file — a table whose only persist was
// REFUSED is exactly that — and hands back the caller's in-memory payload,
// so createTable (schemaless) -> insertData -> loadTable seeded the set with
// caller-supplied names and the next persist wrote the column it had just
// refused. No filesystem access anywhere in that chain.
//
// This is the provenance, made real rather than inferred. Only the IMAGE ON
// DISK speaks: the .d file of the table's own splay, the schema recorded in
// aiumeta (written by a real persist, and the only record a partitioned
// table keeps at table level), and the .d of each partition splay that
// loaded. No .d and no recorded schema means no legacy names, full stop.
//
// Cost: one `get` of a small .d file plus one of aiumeta, on the load path
// that has just read the whole splay; for a partitioned table one .d per
// partition it loaded, beside the full per-partition splay reads
// .aiu.i.loadPartitioned has already done.
.aiu.i.diskColNames:{[db;tbl]
    path:.aiu.tblPath[db;tbl];
    nms:@[get;` sv path,`.d;{`$()}];
    if[not 11h=type nms; nms:`$()];
    md:@[get;hsym `$1_string[path],"aiumeta";{()!()}];
    sch:$[99h=type md;.aiu.i.dget[md;`schema;()];()];
    if[0<count sch; nms,:@[{`$string each x[;`name]};sch;{`$()}]];
    if[.aiu.i.isPartitioned[db;tbl];
        dbP:.aiu.dbPath db;
        pvs:key .aiu.i.dget[.aiu.registry[db][tbl];`partData;()!()];
        if[0<count pvs;
            nms,:raze {[dbP;tbl;pv]
                d:@[get;` sv dbP,(`$string pv),tbl,`.d;{`$()}];
                $[11h=type d;d;`$()]}[dbP;tbl] each pvs]];
    distinct nms};

.aiu.loadTable:{[params]
    if[count e:.aiu.i.paramErr[params;`table]; :.aiu.err e];
    db:.aiu.i.dget[params;`database;`default];
    tbl:params`table;
    if[not db in key .aiu.registry; :.aiu.err "database ",string[db]," does not exist"];
    if[not tbl in key .aiu.registry db; :.aiu.err "Table name is not found"];
    r:$[.aiu.i.isPartitioned[db;tbl];
        .aiu.i.loadPartitioned[db;tbl];
        .aiu.i.loadSplayed[db;tbl]];
    // Propagate load errors
    if[99h=type r;
        if[`success in key r;
            if[not r`success; :r]]];
    // AIS-523: the image is IN the registry now, so the stub marker goes to
    // zero and the write path re-opens. Only a load that got this far clears
    // it — a failed load returns above and leaves the writes refused. It has
    // to happen HERE, before the wal replay below: the replay appends the
    // log tail through .aiu.insertData, which would otherwise refuse its own
    // load's table.
    .[`.aiu.registry;(db;tbl;`unloadedRows);:;0j];
    // AIS-132: replay the wal tail on top of the persisted image (baseRow
    // guard skips entries the image already covers), then the fold re-covers
    if[(not .aiu.i.isPartitioned[db;tbl]) and .aiu.i.dget[.aiu.registry[db][tbl];`walMode;0b];
        .aiu.i.walReplay[db;tbl]];
    // AIS-342: a store written by a pre-AIS-342 library can carry an index
    // name that fails .aiu.validName. The name is READ from metadata and is
    // never built into a path by the caller, so the table loads and serves
    // normally — but it is named here, and .aiu.i.persistIndexToDir refuses
    // to write any file under it on the next persist.
    // AIS-436: the WARN now says which TIER the name is in, because the two
    // no longer have the same consequence. A non-conforming name that is
    // still one safe path component is GRANDFATHERED — the artefact already
    // exists on disk and already serves, so the next persist writes it with
    // a WARN rather than refusing it forever. One that is not a safe path
    // component keeps the old promise exactly: served, never written.
    legacy:`$();
    ns:.[{d:.aiu.registry[x][y]`indexes; $[0<count d;d[;`name];()]};(db;tbl);{[e] ()}];
    if[0<count ns;
        badN:ns where not .aiu.validName each ns;
        keepN:badN where .aiu.i.pathSafeName each badN;
        legacy,:keepN;
        {.aiu.log[`WARN;`load;"index name does not follow the KDB.AI naming convention: ",
            .aiu.i.nameTxt[x]," — served, and re-persisted as-is"]} each keepN;
        {.aiu.log[`WARN;`load;"index name is invalid: ",.aiu.i.nameTxt[x],
            " — served from metadata, but persist will refuse it"]} each badN except keepN];
    // AIS-427, the same shape one step further on: a store written before
    // this guard can carry two index names that fold onto ONE aiuidx_ file,
    // and a store carried over from a case-sensitive filesystem can put two
    // table names in one database's registry over ONE directory. Both are
    // read, not written, here — so both are NAMED and still served, and the
    // next persist refuses them (.aiu.i.idxFoldKeep / persistTableCore).
    // The names came through .aiu.validName's ASCII alphabet at the site
    // that created them, which is what makes `lower` the filesystem's
    // folding here (see .aiu.i.foldGroups).
    if[0<count ns;
        ife:.aiu.i.foldSetErr["index";ns];
        if[0<count ife;
            .aiu.log[`WARN;`load;ife," — served from metadata, but persist will refuse it"]]];
    tfe:.aiu.i.foldAddErr["table";key .aiu.registry db;tbl];
    if[0<count tfe;
        .aiu.log[`WARN;`load;tfe," — served, but persist will refuse it"]];
    // AIS-431 / AIS-435, the same house pattern one namespace further on.
    // A store written before these guards — in practice one built on a
    // case-SENSITIVE volume, where `eu and `EU really were two partitions —
    // can carry a partition value that folds onto another, or onto a table
    // name in this database. Reading is not the dangerous direction: the
    // directories already exist and are read by name, so the table LOADS and
    // SERVES. It is NAMED here and refused at the next persist by
    // .aiu.i.persistTableCore. Nothing an existing image holds is silently
    // broken by this change.
    pvs:`$string each key .aiu.i.dget[.aiu.registry[db][tbl];`partData;()!()];
    if[0<count pvs;
        pfe:.aiu.i.foldSetErr["partition value";pvs];
        if[0<count pfe;
            .aiu.log[`WARN;`load;pfe," — served, but persist will refuse it"]];
        pOther:(key .aiu.registry db) except tbl;
        {[pOther;n]
            e:.aiu.i.crossNsErr["partition value";"table name";pOther;n];
            if[0<count e;
                .aiu.log[`WARN;`load;e," — served, but persist will refuse it"]];
            }[pOther] each pvs];
    // AIS-417, same shape: a store written by a pre-AIS-417 library can carry
    // a COLUMN name that fails .aiu.i.validColName. Reading is not the dangerous
    // direction — the column file already exists and is read by name out of
    // the .d file — so the table loads and serves normally. It is named here,
    // and .aiu.i.enSafe refuses to write any column under that name on the
    // next persist. Both the recorded schema and the loaded data's columns are
    // checked: a schemaless legacy table has no schema to inspect.
    cns:.[{d:.aiu.registry[x][y]`schema;
           nms:$[0<count d;d[;`name];()];
           dt:.aiu.registry[x][y]`data;
           distinct nms,$[98h=type dt;cols dt;()]};(db;tbl);{[e] ()}];
    if[0<count cns;
        badC:cns where not .aiu.i.validColName each cns;
        // AIS-436 F1: BOTH halves are required to grandfather a name — it
        // must be one safe path component (never the corruption tier) AND it
        // must genuinely be in the image on disk (.aiu.i.diskColNames). A
        // name that is only in the caller's in-memory payload is a NEW name
        // and takes the other branch: named, served, refused at the persist.
        // The image is read only when there IS a non-conforming name, so an
        // ordinary load pays nothing for the provenance check.
        dns:$[0<count badC;.aiu.i.diskColNames[db;tbl];`$()];
        keepC:badC where {[dns;n] (.aiu.i.pathSafeName n) and n in dns}[dns] each badC;
        legacy,:keepC;
        {.aiu.log[`WARN;`load;"column name does not follow the KDB.AI naming convention: ",
            .aiu.i.nameTxt[x]," — served, and re-persisted as-is"]} each keepC;
        {.aiu.log[`WARN;`load;"column name is invalid: ",.aiu.i.nameTxt[x],
            " — served, but persist will refuse it"]} each badC except keepC];
    // AIS-423 / AIS-424, site 3 of 3: the LEGACY IMAGE. A store written by a
    // library without these guards can already carry an artefact-colliding or
    // case-folding column set. Reading is not the dangerous direction — the
    // files are read by name out of the .d file — so the table loads and
    // serves, exactly as the AIS-342/AIS-417 house pattern does: named here
    // with a WARN, and refused at the next persist by .aiu.i.enSafe. Nothing
    // an existing image can hold is silently broken by this change.
    if[0<count cns;
        lErr:.aiu.i.colSetErr cns;
        if[0<count lErr;
            .aiu.log[`WARN;`load;lErr," — served, but persist will refuse it"]]];
    // AIS-436: the provenance record. THIS is the only place in the library
    // that knows a name came off disk rather than from a caller, so the
    // grandfathered set is written here and read by the persist writers
    // (.aiu.i.enSafe). It holds only CONVENTION violations that are still
    // safe path components — nothing in the corruption tier is ever recorded
    // — and it is registry-only: .aiu.i.metaBuild writes an explicit key
    // list, so this key never reaches the on-disk aiumeta.
    .[`.aiu.registry;(db;tbl;`legacyNames);:;distinct legacy];
    .aiu.ok `database`table`rows!(db;tbl;count .aiu.registry[db][tbl][`data])};

// ---- DATA OPERATIONS ----

// Insert into a single partition (incremental or rebuild)
.aiu.i.insertPartition:{[db;tbl;partCol;payload;forceRebuild;pv]
    mask:payload[partCol]=pv;
    pPayload:![payload where mask;();0b;enlist partCol];
    tMeta:.aiu.registry[db][tbl];
    idxDefs:tMeta`indexes;
    hasExisting:(pv in key tMeta`partIndexes) and 0<count idxDefs;
    known:pv in key tMeta`partData;
    // AIS-115: capture the pre-append partition data only when a non-hnsw
    // index needs it for incremental insert — a held reference forces q's
    // copy-on-write to clone the partition on the amend-append below, and
    // hnsw absorbs inserts via the tail without reading old embeddings.
    incr:hasExisting and not forceRebuild;
    needOld:$[incr;any not `hnsw=idxDefs[;`type];0b];  / $[;;] — and does not short-circuit
    oldPD:$[needOld and known;tMeta[`partData][pv];([] )];
    tMeta:0b;  / release before the amend (see needOld comment)
    ok:$[known;
        @[{.[`.aiu.registry;(x 0;x 1;`partData;x 2);,;x 3];1b};(db;tbl;pv;pPayload);0b];
        [.[`.aiu.registry;(db;tbl;`partData;pv);:;pPayload];1b]];
    // shape/type drift the in-place append cannot absorb: rebuild the slice
    if[not ok;
        .[`.aiu.registry;(db;tbl;`partData;pv);:;.aiu.registry[db;tbl;`partData;pv],pPayload]];
    if[incr; :.aiu.i.incInsertPartIdx[db;tbl;pv;oldPD;pPayload;idxDefs]];
    .aiu.i.buildPartitionIndexes[db;tbl;pv]};

// Incremental insert for all indexes on a partition
// oldPD: partition data BEFORE new rows were appended (for HNSW existing embeddings)
.aiu.i.incInsertPartIdx:{[db;tbl;pv;oldPD;pPayload;idxDefs]
    nms:idxDefs[;`name];
    {[db;tbl;pv;oldPD;pPayload;nm]
        idxObj:.aiu.registry[db][tbl][`partIndexes][pv][nm];
        // AIS-112: hnsw absorbs inserts via the searchable tail — no
        // synchronous put; the background fold (or fold-before-persist)
        // grows the graph. tailWM already marks the pre-append row count.
        if[`hnsw~.aiu.i.dget[idxObj;`type;`]; :()];
        col:idxObj`column;
        existEmbs:$[(98h=type oldPD) and 0<count oldPD;oldPD col;()];
        updated:@[.aiu.i.incrementalInsert[idxObj;pPayload col];existEmbs;
            {[db;tbl;pv;e] .aiu.log[`WARN;`insert;"incremental insert failed, rebuilding: ",e]; .aiu.i.buildPartitionIndexes[db;tbl;pv]}[db;tbl;pv]];
        if[99h=type updated; .[`.aiu.registry;(db;tbl;`partIndexes;pv;nm);:;updated]];
    }[db;tbl;pv;oldPD;pPayload] each nms};

// Incremental insert for all indexes on a non-partitioned table
// oldData: table data BEFORE new rows were appended (for HNSW existing embeddings)
.aiu.i.incInsertGlobalIdx:{[db;tbl;oldData;payload;idxDefs]
    nms:idxDefs[;`name];
    {[db;tbl;oldData;payload;nm]
        idxObj:.aiu.registry[db][tbl][`indexObjects][nm];
        // AIS-112: hnsw absorbs inserts via the searchable tail — no
        // synchronous put; the background fold (or fold-before-persist)
        // grows the graph. tailWM already marks the pre-append row count.
        if[`hnsw~.aiu.i.dget[idxObj;`type;`]; :()];
        col:idxObj`column;
        existEmbs:$[(98h=type oldData) and 0<count oldData;oldData col;()];
        updated:@[.aiu.i.incrementalInsert[idxObj;payload col];existEmbs;
            {[db;tbl;e] .aiu.log[`WARN;`insert;"incremental insert failed, rebuilding: ",e]; .aiu.rebuildIndexes[db;tbl]}[db;tbl]];
        if[99h=type updated; .[`.aiu.registry;(db;tbl;`indexObjects;nm);:;updated]];
    }[db;tbl;oldData;payload] each nms};

// AIS-428: ONE payload shape below the entry point. A caller may hand
// insertData a table, a COLUMN dictionary (every value an equal-length
// list) or a SINGLE-ROW dictionary (values are atoms) — and, since
// AIS-439, a KEYED table: the API reference documents all four — but
// everything below this line is written against a TABLE: the append, the
// row count in the ack, and the null-fill report.
//
// Before it, a dictionary reached the write as itself and every one of
// those three was wrong: `count payload` is a dictionary's KEY count, so a
// two-key dictionary of five-row columns acked rows_inserted:2; an empty
// table's `data` was REPLACED by the dictionary; a populated table
// absorbed it as ONE row of list-valued cells; and the partitioned route
// signalled a raw 'type out of the public function.
//
// The one ambiguous shape is decided here and documented: when every value
// is a list of the SAME length the payload is a column dictionary of that
// many rows; anything else is a single row. A one-row column dictionary
// answers the same either way. Anything that is not a symbol-keyed
// dictionary is decided by `.aiu.i.payloadShapeErr` below.
//
// "list" is `type within 0 19h` — a general list or a typed vector — and
// NOT merely "not an atom": a dictionary and a table both have a `count`,
// so `` `a`b!(1 2;`x`y!3 4) `` looked like two conforming columns and
// `flip` signalled a raw 'length out of the public function (AIS-140 F13:
// a public function returns the envelope, never a signal). A value that is
// not a list cannot be a column, whatever its count says; the payload is
// then one ROW, and the trapped append below decides it.
//
// AIS-439: a KEYED table is the fourth documented shape and it is unkeyed
// HERE, for the same reason the dictionaries are normalised here. A keyed
// table is 99h but not a symbol-keyed dictionary, so it used to fall
// through untouched, and the branch that appends a table to a table
// ASSIGNED it into the registry instead: three rows in, ack 3; two more
// rows in, ack 2 — and the first three silently gone. `0!` keeps the key
// columns as ordinary columns, which is exactly what the append, the row
// count, the null-fill report and the column-set check were written
// against. It is not an exotic shape: pykx's toq of a DataFrame with a
// NAMED index (`df.set_index`) is a keyed table.
.aiu.i.payloadTable:{[p]
    if[98h=type p; :p];
    if[not 99h=type p; :p];
    if[98h=type key p; :0!p];   / AIS-439: a keyed table appends unkeyed
    k:key p;
    if[not 11h=abs type k; :p];
    if[0=count k; :p];
    lens:{$[type[x] within 0 19h;count x;-1]} each value p;
    $[(all lens>=0) and 1=count distinct lens; flip p; enlist p]};

// AIS-439 (the AIS-428 F2 half): what a payload may BE, asked once, at the
// entry, before anything is normalised or written. Answers "" for the four
// documented shapes and an error message naming the payload's q type for
// everything else.
//
// Before this, a payload that was none of them — a string, a vector, a
// general list, a lambda — reached the write and was stored VERBATIM as
// the table's data, acked success with `count payload` as rows_inserted.
// `.aiu.insertData "hello"` acked five rows and left the table holding a
// char vector. A payload is data the caller chooses, so this is a
// documented rejection and therefore the mandated envelope (AIS-140 F13),
// never a signal.
//
// The type goes in the message because the four shapes are close together
// on the wire: a caller who sees "got type 10h" knows they sent a string
// where they meant a one-column table, which "invalid payload" never told
// them. `string type p` renders an atom's negative type as-is (-11h), so
// the atom/vector distinction survives into the message too.
// AIS-439 QA F1: a keyed table is the ONE payload shape that can carry the
// same column name twice. q refuses `` ([]a:1 2;a:3 4) `` outright, but
// accepts `` ([a:1 2]a:3 4) ``, and `0!` of that is a table with two
// columns called `a`. `df.set_index("a", drop=False)` in pandas leaves the
// index name AND the column, and pykx converts it to exactly that — so it
// arrives from an ordinary Python call, not a hostile one. An EMPTY table
// took it verbatim (its data is ASSIGNED from the payload), after which
// every persist of that table failed for good: the AIS-427/AIS-436 fold
// guard refuses the colliding column names at the write chokepoint, and it
// is right to. Rows accepted in memory that can never reach disk are lost
// at the next restart, so the shape is refused here instead. Names come
// from `key`/`value` rather than `0!` so nothing is built to ask.
.aiu.i.payloadShapeErr:{[p]
    if[98h=type p; :""];                                  / a table
    if[99h=type p;
        if[98h=type key p;                                / a keyed table
            cs:(cols key p),cols value p;
            dup:where 1<count each group cs;
            :$[0=count dup;"";
                "payload keyed table repeats column name(s) between its key and its value: ",
                    ", " sv string dup]];
        k:key p;
        if[(11h=abs type k) and 0<count k; :""]];         / column / row dictionary
    "payload must be a table, keyed table, column dictionary or row dictionary (got type ",
        string[type p],"h)"};

// AIS-523 (AIS-522 QA F2): the write guard for a registry STUB.
//
// A table the startup walk registered from disk is an EMPTY entry over a
// good persisted image until .aiu.loadTable reads it in. A write on that
// entry succeeded and its write-through persisted stub-plus-new-rows as
// the WHOLE table, so the on-disk image was replaced by only the new rows,
// silently, with success:1b — a fresh process that inserted before the
// load lost the store, index artefacts included.
//
// .aiu.i.persistTableCore's empty-stub skip cannot answer this: by the
// time the write-through reaches it the stub HAS the new rows, so there is
// nothing empty left to recognise. The question has to be asked at the
// entry, before anything is mutated.
//
// The test is the marker (`unloadedRows, set by the walk, zeroed by
// .aiu.loadTable), never "the data is empty" — a delete-all leaves a
// LOADED table with no rows and that table must keep writing through
// (its empty image is the truth). A zero-row on-disk image is not this
// case either: there is nothing to lose, so it stays permissive and a
// fresh createTable table is untouched.
//
// Refusal, not an implicit load (ruling, 17 Sep 2026): loud and lossless,
// and loading an arbitrarily large store inside a write call is neither.
.aiu.i.unloadedStubErr:{[db;tbl]
    n:.aiu.i.dget[.aiu.registry[db][tbl];`unloadedRows;0j];
    if[not 0<n; :""];
    "table ",string[tbl]," is registered from disk but not loaded — call .aiu.loadTable first",
        " (a write on the unloaded stub would replace its persisted image of ",string[n]," rows)"};

.aiu.insertData:{[params]
    if[count e:.aiu.i.paramErr[params;`table`payload]; :.aiu.err e];
    db:.aiu.i.dget[params;`database;`default];
    tbl:params`table;
    if[not db in key .aiu.registry; :.aiu.err "database ",string[db]," does not exist"];
    if[not tbl in key .aiu.registry db; :.aiu.err "Table name is not found"];
    if[count e:.aiu.i.unloadedStubErr[db;tbl]; :.aiu.err e];   / AIS-523
    if[count e:.aiu.i.payloadShapeErr params`payload; :.aiu.err e];   / AIS-439
    payload:.aiu.i.payloadTable params`payload;   / AIS-428/AIS-439: one shape below here
    opts:.aiu.i.dget[params;`options;()!()];
    // AIS-452: the options dictionary's shape, then `rebuild, before either is read
    if[count e:.aiu.i.optionsErr opts; :.aiu.err e];
    if[`rebuild in key opts; if[count e:.aiu.i.boolErr["options.rebuild";opts`rebuild]; :.aiu.err e]];
    forceRebuild:.aiu.i.dget[opts;`rebuild;0b];
    tMeta:.aiu.registry[db][tbl];
    // Validate payload columns match schema (if schema defined)
    schema:tMeta`schema;
    if[0<count schema;
        schemaCols:schema[;`name];
        payloadCols:$[98h=type payload;cols payload;`$()];
        missing:schemaCols where not schemaCols in payloadCols;
        if[0<count missing; :.aiu.err "payload missing schema columns: ",", " sv string missing]];
    // AIS-425: the payload's COLUMN SET is part of its shape, and a table
    // that already holds rows cannot absorb a column it does not have —
    // the in-place amend-append and the join that backs it up BOTH signal
    // a raw 'mismatch, out of the public function (the partitioned route
    // reaches the same join through appendUnified, so it signalled too).
    // AIS-140 F13's contract: a documented rejection is the mandated
    // envelope. Checked once, at the entry, for both routes.
    //
    // Deliberately narrow — it refuses only what the append CANNOT
    // absorb. A REORDERED payload, and one MISSING a column (null-filled),
    // both still insert exactly as before; a table with no rows yet still
    // takes its columns from the payload, schemaless tables included.
    // `cols tMeta`data` is read without binding the table to a local: a
    // held reference would make the amend-append below copy the whole
    // table (the AIS-115/125 copy-on-write trap).
    //
    // AIS-428: the MIRROR question is asked in the same place, and answered
    // the other way. A payload that OMITS one of the table's columns is
    // absorbed — q null-fills it — and the decision (Aldred, 10 Sep 2026)
    // is to KEEP that: partial rows are a convenience callers rely on.
    // What was wrong was the silence. The insert acked success with
    // rows_inserted equal to the rows sent and NOTHING named the filled
    // columns, so a wrong-shaped ingest looked exactly like a right one —
    // and a gateway caller, who cannot see the log, had no way at all to
    // tell. So: a WARN naming the table and every omitted column, and the
    // same list in the success envelope under `nullFilled` (an empty
    // SYMBOL list when nothing was filled, so the key is always readable).
    //
    // `tCols` is a symbol vector — reading it does NOT hold a reference to
    // the table itself, so the copy-on-write trap above still stands.
    nullFilled:`$();
    if[(98h=type tMeta`data) and 0<count tMeta`data;
        tCols:cols tMeta`data;
        pCols:$[98h=type payload;cols payload;`$()];
        extraCols:pCols where not pCols in tCols;
        if[0<count extraCols;
            :.aiu.err "payload column(s) not in table ",string[tbl],": ",
                (", " sv string extraCols),
                " (table columns: ",(", " sv string tCols),")"];
        nullFilled:tCols where not tCols in pCols;
        if[0<count nullFilled;
            .aiu.log[`WARN;`insert;"table ",string[tbl],": payload omits column(s) ",
                (", " sv string nullFilled),
                " — the inserted rows are null-filled there"]]];
    // Require AI libs if indexes present
    idxDefs:tMeta`indexes;
    if[0<count idxDefs; .aiu.i.requireAI[]];
    // Validate embedding dims + NaN/Inf/null. AIS-140 F13: rejections
    // return the mandated envelope — the raw '... signals leaked to callers
    if[0<count idxDefs;
        verr:.[{[payload;idxDefs]
            {[payload;idx]
                prm:.aiu.i.dget[idx;`params;()!()];
                if[not 99h=type prm; :()];
                if[not `dims in key prm; :()];
                col:idx`column;
                payloadCols:$[98h=type payload;cols payload;`$()];
                if[not col in payloadCols; :()];
                vecs:payload col;
                if[0=count vecs; :()];
                if[not prm[`dims]=count first vecs;
                    '"embedding dimension mismatch for column '",string[col],"': expected ",string[prm`dims],", got ",string count first vecs];
            }[payload] each idxDefs;
            {[payload;idx]
                col:idx`column;
                payloadCols:$[98h=type payload;cols payload;`$()];
                if[not col in payloadCols; :()];
                vecs:payload col;
                if[0=count vecs; :()];
                if[not all (type each vecs) in 8 9 0h; :()];
                vv:.aiu.i.validateVectors vecs;
                if[not vv`valid; '"invalid vectors in column '",string[col],"': ",vv`error];
            }[payload] each idxDefs;
            ""};(payload;idxDefs);{x}];
        if[0<count verr; :.aiu.err verr]];
    // AIS-511: an empty token cell in a bm25 column is refused by row and
    // column here, for BOTH routes (partitioned and not, incremental and
    // rebuild) — the vendor put is the only other thing that would notice,
    // and by then the rows have landed.
    if[0<count idxDefs; if[count e:.aiu.i.emptyTokenRowErr[payload;idxDefs]; :.aiu.err e]];
    // Coerce float(9h) vectors to real(8h) in embedding columns for AI lib compatibility
    if[0<count idxDefs;
        payload:{[p;idx]
            col:idx`column;
            if[not col in cols p; :p];
            vecs:p col;
            if[0=count vecs; :p];
            if[not any 9h=type each vecs; :p];
            ![p;();0b;enlist[col]!enlist ({"e"$x} each;col)]
        }/[payload;idxDefs]];
    inMemory:.aiu.i.dget[tMeta;`inMemory;0b];
    isPartitioned:.aiu.i.isPartitioned[db;tbl];
    if[isPartitioned;
        partCol:tMeta`partitionColumn;
        partVals:distinct payload partCol;
        // Validate partition values: no shell metacharacters or path traversal
        badParts:partVals where not .aiu.i.validPartVal each partVals;
        if[0<count badParts;
            :.aiu.err "invalid partition value(s): ",", " sv string badParts];
        // AIS-431 / AIS-435, the ENTRY. A partition value becomes a
        // DIRECTORY under <db>/, so it collides with two things: another
        // partition value of this table that folds onto it, and a table name
        // in this database. `eu persisting durably and a later `EU insert
        // breaking the persist is what made the next reload return ZERO rows.
        //
        // ADD semantics, deliberately, and asked once per arriving value:
        // each value is added to a scope that already exists, so only a group
        // CONTAINING that value is this caller's refusal. The SET question
        // belongs at the persist chokepoint, where the whole set of
        // directories is written at once — asking it here would let one
        // legacy pair refuse every unrelated new region.
        //
        // The fold half runs over (already live) + (accepted so far in THIS
        // payload), so one payload carrying both `eu and `EU is refused at
        // the entry too: the answer no longer depends on whether the two
        // values arrived in one call or in two.
        pvKnown:`$string each key .aiu.i.dget[tMeta;`partData;()!()];
        // this table's own name is not a collision with its own partitions:
        // <db>/<pv>/<tbl>/ nests one inside the other rather than sharing a
        // directory. Every OTHER table in the database does share.
        pvTbls:(key .aiu.registry db) except tbl;
        // (values accepted so far; first error) folded over the arriving
        // values — no global state, and it stops at the first refusal so the
        // message names the pair that caused it
        pvSt:{[pvTbls;st;pv]
            if[0<count st 1; :st];
            n:`$string pv;
            e:.aiu.i.foldAddErr["partition value";st 0;n];
            if[0=count e; e:.aiu.i.crossNsErr["partition value";"table name";pvTbls;n]];
            $[0<count e;(st 0;e);((st 0),n;"")]
            }[pvTbls]/[(pvKnown;"");partVals];
        if[0<count pvSt 1; :.aiu.err pvSt 1];
        // AIS-428: the pre-append row count of the unified view, captured
        // before the tMeta reference is released — the ack below is the
        // MEASURED difference, not a count of the payload
        preRows:$[98h=type tMeta`data;count tMeta`data;0];
        // AIS-115: release our tMeta reference before mutating — holding it
        // makes every amend below copy-on-write the table's column vectors
        tMeta:0b;
        .aiu.i.insertPartition[db;tbl;partCol;payload;forceRebuild] each partVals;
        // AIS-115: pure insert appends O(batch) — no full unified rebuild
        .aiu.i.appendUnified[db;tbl;payload];
        pRes:$[inMemory;.aiu.ok`skip;.aiu.persistTable[db;tbl]];
        // AIS-112: arm the background fold for any remaining hnsw tail
        // (persistTable drains tails first, so non-inMemory tables arm nothing)
        .aiu.i.tailArm[db;tbl];
        totalRows:count .aiu.registry[db][tbl][`data];
        // AIS-425: the flag the WRITE produced, not pRes[`success] — see
        // .aiu.i.persistedFlag. Same at every ack below and in
        // updateData/deleteData; the inMemory `skip ack is 0b there.
        // AIS-428: rows_inserted is the MEASURED growth of the unified view.
        :.aiu.ok `rows_inserted`total_rows`persisted`nullFilled!(
            totalRows-preRows;totalRows;.aiu.i.persistedFlag pRes;nullFilled)];
    // AIS-125 second pass: O(batch) append — the old oldData,payload join
    // copied the whole table on every insert (outer-list memcpy plus a
    // refcount pass over every existing row: 14.6ms per 125-row batch at
    // 950k x 1536-D, vs ~1us for this pattern). Port of the AIS-115
    // partitioned append: capture the pre-append data ONLY when an index's
    // incremental insert actually consumes it — old embeddings feed only
    // hnsw's put (which the tail path short-circuits before the dispatch)
    // and flat/qFlat never read them — then release the tMeta reference
    // BEFORE mutating: a held reference forces q's copy-on-write to clone
    // the table on the amend-append below.
    hasExisting:0<count tMeta`indexObjects;
    incr:hasExisting and not forceRebuild;
    needOld:$[incr and 0<count idxDefs;any not idxDefs[;`type] in `hnsw`flat`qFlat;0b];
    hadRows:(98h=type tMeta`data) and 0<count tMeta`data;
    // AIS-132: capture walMode + the pre-append rowCount (the wal entry's
    // baseRow) before the tMeta reference is released. AIS-428: that same
    // pre-append count is what rows_inserted is measured against — the ack
    // reports the rows the table actually gained, for every payload shape.
    walMode:.aiu.i.dget[tMeta;`walMode;0b];
    walBase:$[hadRows;count tMeta`data;0];
    oldData:$[needOld and hadRows;tMeta`data;([])];
    tMeta:0b;  / release before the amend (see needOld comment)
    ok:$[hadRows;
        @[{.[`.aiu.registry;(x 0;x 1;`data);,;x 2];1b};(db;tbl;payload);0b];
        [.[`.aiu.registry;(db;tbl;`data);:;payload];1b]];
    // shape/type drift the in-place append cannot absorb: rebuild the slice.
    // AIS-425: the rebuild is TRAPPED. The column-set case is refused by
    // name at the entry above; this is the backstop for any drift no check
    // enumerates — the join signalled raw, out of the public function, and
    // the trapped amend above wrote nothing, so the table is exactly as it
    // was when the envelope is returned.
    if[not ok;
        jerr:.[{[db;tbl;payload]
            .[`.aiu.registry;(db;tbl;`data);:;.aiu.registry[db;tbl;`data],payload];
            ""};(db;tbl;payload);{x}];
        if[0<count jerr;
            :.aiu.err "payload cannot be appended to table ",string[tbl],": ",jerr]];
    totalRows:count .aiu.registry[db][tbl][`data];
    .[`.aiu.registry;(db;tbl;`rowCount);:;totalRows];
    if[incr;
        .aiu.i.incInsertGlobalIdx[db;tbl;oldData;payload;idxDefs];
        // AIS-132: durable ack = O(batch) log append instead of the
        // whole-table re-persist; fold armed, compaction at persistTable
        if[walMode; :.aiu.i.walFinish[db;tbl;walBase;payload;nullFilled]];
        pRes:$[inMemory;.aiu.ok`skip;.aiu.persistTable[db;tbl]];
        // AIS-112: arm the background fold for any remaining hnsw tail
        // (persistTable drains tails first, so non-inMemory tables arm nothing)
        .aiu.i.tailArm[db;tbl];
        :.aiu.ok `rows_inserted`total_rows`persisted`nullFilled!(
            totalRows-walBase;totalRows;.aiu.i.persistedFlag pRes;nullFilled)];
    .aiu.rebuildIndexes[db;tbl];
    if[walMode; :.aiu.i.walFinish[db;tbl;walBase;payload;nullFilled]];
    pRes:$[inMemory;.aiu.ok`skip;.aiu.persistTable[db;tbl]];
    .aiu.ok `rows_inserted`total_rows`persisted`nullFilled!(
        totalRows-walBase;totalRows;.aiu.i.persistedFlag pRes;nullFilled)};

// ---- FILTER HELPERS (internal) ----

// Known filter operators
.aiu.i.validFilterOps:("=";">";"<";">=";"<=";"!=";"<>";"in";"like";(=);(>);(<);(>=);(<=);(<>));

// Scalar comparison operators take an atom; "in" and "like" take a list
.aiu.i.filterScalarOp:{not (x~"in") or x~"like"};

// Validate a single filter: 3-element list, column exists, operator known
.aiu.i.validateFilter:{[data;f]
    if[not 3=count f;'"filter must be a 3-element list"];
    op:f 0; c:f 1;
    dataCols:$[98h=type data;cols data;`$()];
    if[not c in dataCols;'"filter references non-existent column: ",string c];
    if[not any op ~/: .aiu.i.validFilterOps;'"unknown filter operator: ",$[-10h=type op;op;.Q.s1 op]];
    // AIS-205: a scalar comparison takes an atom. A one-element non-string
    // list is that atom (enlist `x — the parse-tree constant, and what a
    // Python caller sending ["x"] produces; coerced in filterMask); any
    // other length is refused here so the message reaches the caller as-is
    if[.aiu.i.filterScalarOp op;
        v:f 2;
        if[(0h<=type v) and not 10h=type v;
            if[1<>count v;
                '"filter value for ",.aiu.i.filterOpStr[op]," on column ",string[c]," must be an atom (use \"in\" for a list)"]]]};

// Boolean filter mask: handles both string and function operator forms via match
.aiu.i.filterMask:{[d;f]
    op:f 0; c:f 1; v:f 2;
    // AIS-205: one-element non-string list == the atom for scalar operators
    if[.aiu.i.filterScalarOp[op] and (0h<=type v) and (not 10h=type v) and 1=count v; v:first v];
    $[(op~"=") or op~(=);d[c]=v;
      (op~">") or op~(>);d[c]>v;
      (op~"<") or op~(<);d[c]<v;
      (op~">=") or op~(>=);d[c]>=v;
      (op~"<=") or op~(<=);d[c]<=v;
      (op~"!=") or (op~"<>") or op~(<>);not d[c]=v;
      op~"in";d[c] in v;
      op~"like";d[c] like v;
      '"unknown filter operator: ",$[-10h=type op;op;.Q.s1 op]]};

// Apply filter: built from filterMask (no duplicate dispatch)
.aiu.i.applyFilter:{[d;f] d where .aiu.i.filterMask[d;f]};

// Printable form of a filter operator for error messages
.aiu.i.filterOpStr:{$[-10h=type x;enlist x;10h=type x;x;.Q.s1 x]};

// AIS-204: validate + evaluate a filter list under protected eval so a bad
// filter never escapes .aiu.query / updateData / deleteData as a raw
// signal (validateFilter signals; filterMask evaluated unprotected — over
// the gateway the client saw a q error instead of the envelope). Returns
// (1b;mask) or (0b;message). Validation messages pass through unchanged;
// an evaluation failure names the operator and column so a type clash
// (symbol column vs long, string column vs symbol) is diagnosable.
.aiu.i.filterRows:{[data;fltrs]
    vr:@[{[data;fs] .aiu.i.validateFilter[data] each fs;`ok}[data];fltrs;{[e] e}];
    if[not `ok~vr; :(0b;vr)];
    step:{[data;acc;f]
        if[not acc 0; :acc];
        fm:@[.aiu.i.filterMask[data];f;{[e] (`FILTER_ERR;e)}];
        $[(0h=type fm) and `FILTER_ERR~first fm;
            (0b;"filter evaluation failed for ",.aiu.i.filterOpStr[f 0]," on column ",string[f 1],": ",fm 1);
            (1b;acc[1] and fm)]};
    step[data]/[(1b;count[data]#1b);fltrs]};

// ---- EMPTY RESULT SHAPE (AIS-434) ----
//
// A result with no rows is still the TABLE: same columns, same column
// types. A caller who joins the result, upserts it, selects from it with a
// typed comparison, or hands it to the Python client gets a type error or
// a silently different answer the moment an empty result stops carrying
// the shape a full one has — on an ordinary path, with no bad input.
// .aiu.search has returned a typed empty since AIS-116 and .aiu.batchSearch
// since AIS-382; .aiu.query returned the untyped ([]), which is not even a
// table (q types a zero-column ([]) as 99h, a DICTIONARY, so pykx hands the
// Python caller {} where Table.query's signature promises a DataFrame).
//
// The shape comes from the real table — 0#data — wherever there is one.
// Two states hold no table to slice: a table created but never inserted
// into, and a partitioned table with no partitions left (both carry ([])
// in the registry — see .aiu.createTable and .aiu.i.rebuildUnified). There
// the shape is derived from the SCHEMA the caller declared, with the same
// per-column empties insertData's payload would have produced.

// Empty column for one schema type char: `j -> `long$(), `E (and every
// other LIST type) -> the general empty list a nested column really is.
// The cast is trapped: a legacy image's schema is not revalidated on load.
.aiu.i.emptyCol:{[t] c:first string t; $[c in .Q.A;();@[{x$()};c;()]]};

// Zero-row table with the declared schema's columns and types
.aiu.i.emptyFromSchema:{[schema;partCol]
    if[0=count schema; :([] )];
    t:@[{flip x[;`name]!.aiu.i.emptyCol each x[;`type]};schema;([] )];
    if[not 98h=type t; :([] )];
    // the unified view of a PARTITIONED table carries the partition column
    // LAST: .aiu.i.rebuildUnified adds it back with a functional update,
    // and a functional update appends. The derived shape must agree, or a
    // zero-partition table would not match the same table with rows in it.
    if[-11h=type partCol; if[partCol in cols t; t:((cols[t] except partCol),partCol) xcols t]];
    t};

// The zero-row form of a table's rows: the real table sliced empty where
// there is one, the declared schema where there is not.
.aiu.i.emptyRows:{[tMeta]
    data:tMeta`data;
    if[98h=type data; if[0<count cols data; :0#data]];
    .aiu.i.emptyFromSchema[.aiu.i.dget[tMeta;`schema;()];.aiu.i.dget[tMeta;`partitionColumn;`]]};

// ---- EMPTY DISTANCE COLUMN (AIS-443) ----
//
// A result with no rows is the same TABLE as a result with rows (AIS-434
// above), so its distance column has to be the same COLUMN — element type
// included. It was built from a `float$() literal, so an index type whose
// distances are reals described the same column two ways: a real when rows
// matched, a float when none did. A caller who upserts both into one table,
// joins them, or type-compares the column meets the difference exactly when
// the result is empty.
//
// The type is the one the VENDOR call behind each index type returns.
// Measured 10 Sep 2026 (KDB-X 5.0, kx.ai), search and batchSearch alike:
//
//   index type | no filter                | with a filter
//   flat/qFlat | .ai.flat.search      8h  | .ai.flat.search         8h
//   hnsw       | .ai.hnsw.search      8h  | filterSearch/exact scan 8h
//   ivf        | .ai.ivf.search       8h  | .aiu.i.flatScan         8h
//   ivfpq      | .ai.pq.ivf.search    9h  | .aiu.i.flatScan         8h
//   bm25       | .ai.bm25.search      9h  | .ai.bm25.search         9h
//   (bm25 `scores:1b` is a third regime: .ai.bm25.score cast "f"$, 9h —
//    the full .aiu-to-.ai.bm25 call map is the table in ai_utilities_api.md,
//    "Which .ai.bm25 call each .aiu entry point makes"; AIS-513)
//
// ivfpq is the one regime-dependent row: with a filter every non-bm25 type
// is served by the exact scan over the candidate rows (the AIS-116
// candidate-restriction semantics), whose distances are reals, where
// ivfpq's own probe returns floats.
//
// It is a static map rather than a measurement per call: the only honest
// way to measure the type is to run the vendor search, which is precisely
// what an empty result does not do, and building a throw-away index of
// every type at load would cost more than the defect it closes. The map is
// pinned by test_contract.q 2F.8, which asserts an empty result's column
// type against the type the SAME index produces with rows, per index type
// and per regime, non-partitioned and partitioned — so a vendor change
// fails the suite instead of silently re-opening this.
.aiu.i.DISTTYPE:`flat`qFlat`hnsw`ivf`ivfpq`bm25!"eeeeff";

// AIS-510: the index types whose result column is a SCORE (higher is better)
// rather than a distance. Result ordering is a property of the TYPE, read
// here, never derived from a metric the type may not have: a bm25 object is
// `type`column`k`b`bm25 with no `metric, and the partition merge used to
// default it to L2 and sort its scores ascending — the n WORST matches.
// Every distance-ordered type keeps its metric rule (CS/IP descending, L2
// ascending). Pinned by test_ai_utilities.q 298.
.aiu.i.SCOREORDERED:enlist `bm25;

// The sort direction of a (dists;ids) merge for one index: 1b when the
// result column is higher-is-better — a score-ordered type, or a
// similarity metric — 0b when it is a distance.
.aiu.i.mergeDesc:{[typ;metric] (typ in .aiu.i.SCOREORDERED) or metric in `CS`IP};

// An index's type from the schema's index DEFINITIONS, the built OBJECT
// second — a table with no rows has definitions but no objects (AIS-442).
.aiu.i.idxTypeOf:{[tMeta;nm]
    dd:tMeta`indexes;
    if[0<count dd; i:(dd[;`name])?nm; if[i<count dd; :dd[i;`type]]];
    objs:tMeta`indexObjects;
    if[nm in key objs; o:objs nm; if[`type in key o; :o`type]];
    `};

// The empty distance column for one index, in one regime. The single source
// for .aiu.search's and .aiu.batchSearch's empty results.
// An unsupported index type never returns rows at all, so its empty column
// takes the library's ordinary vector-distance type.
.aiu.i.emptyDist:{[tMeta;nm;filtered]
    t:.aiu.i.idxTypeOf[tMeta;nm];
    c:$[filtered and not t=`bm25; "e";
        t in key .aiu.i.DISTTYPE; .aiu.i.DISTTYPE t;
        "e"];
    c$()};

// AIS-465: the row permutation that sorts `data` ascending by `sc` (a
// symbol list, first column most significant) — the same order as `sc xasc`,
// produced without touching the source column vectors (xasc marks an
// already-sorted first column `s# IN PLACE). Fold from the least significant
// column: each iasc is stable, so an earlier column's ties keep the order
// the later columns gave them.
.aiu.i.sortPerm:{[data;sc] {[i;c] i iasc c i}/[til count data; reverse data sc]};

.aiu.query:{[params]
    if[count e:.aiu.i.paramErr[params;`table]; :.aiu.err e];
    db:.aiu.i.dget[params;`database;`default];
    tbl:params`table;
    if[not db in key .aiu.registry; :.aiu.err "database ",string[db]," does not exist"];
    if[not tbl in key .aiu.registry db; :.aiu.err "Table name is not found"];
    tMeta:.aiu.registry[db][tbl];
    data:tMeta`data;
    // AIS-452: sortColumns and limit are checked HERE, before the empty-table
    // short circuits below, so a table with no rows gives the same verdict as
    // one with rows. The column list is the one the query would return —
    // .aiu.i.emptyRows answers that for every table shape (AIS-434).
    if[`sortColumns in key params;
        if[count e:.aiu.i.sortColsErr[params`sortColumns;cols .aiu.i.emptyRows tMeta]; :.aiu.err e]];
    if[`limit in key params;
        if[count e:.aiu.i.intAtomErr[.aiu.i.LIMITERR;params`limit;0]; :.aiu.err e]];
    // AIS-434: zero rows keeps the table's shape. The two ifs are separate
    // because q's `or` is not short-circuit — `cols` signals on the ([])
    // the first one catches.
    if[98h<>type data; :.aiu.ok .aiu.i.emptyRows tMeta];
    if[0=count cols data; :.aiu.ok .aiu.i.emptyRows tMeta];
    // an empty table short-circuits the filter/sort/limit work below, as it
    // always has — but it returns the TABLE now, not ([])
    if[0=count data; :.aiu.ok data];
    // AIS-515: a result that is the registry's own table is returned with
    // fresh top-level column buffers (.aiu.i.freshCols, 3 ms per 1M rows);
    // filter, sort and limit already index a new table. Only `s#/asc/xasc
    // on an already-sorted column of the RESULT reached the registry
    // (AIS-465); that route is closed for callers. Inner vectors of a
    // nested column are still shared — documented; -9!-8! is the caller's.
    fresh:0b;
    if[`filter in key params;
        fr:.aiu.i.filterRows[data;params`filter];   / AIS-204: envelope, never a signal
        if[not fr 0; :.aiu.err fr 1];
        data:data where fr 1; fresh:1b];
    // AIS-465: the sort is a permutation, never xasc on the registry's table.
    // xasc sets `s# on the first sort column of its RESULT, and when that
    // column is already sorted no copy is made — the attribute landed on the
    // registry's own vector, so a read-only query changed the table's byte
    // image. A cascaded stable iasc (last sort column first) reads the
    // columns and indexes a new table; the source vectors are never touched.
    // The order is xasc's exactly: ascending, stable, columns in the order
    // given (pinned in test_ai_utilities.q section 292).
    if[`sortColumns in key params; sc:(),params`sortColumns; if[0<count sc;data:data .aiu.i.sortPerm[data;sc]; fresh:1b]];
    if[`limit in key params; if[params[`limit]<count data; data:params[`limit] sublist data; fresh:1b]];
    .aiu.ok $[fresh;data;.aiu.i.freshCols data]};

// ---- PARALLEL FLAT SCAN (AIS-126) ----
//
// The exact flat scan is O(rows x dims) and single-threaded in the native
// single-query path: at 950k x 1536-D one scan measured ~111ms while -s 8
// secondaries sat idle (the native BATCH flat path already parallelises
// internally — it is left untouched). Single-query scans — .aiu.search on
// flat indexes and the hybrid hnsw+tail tail scan — are sharded across
// secondary threads with peach; each shard returns its exact local top-n
// and the shards are distance-merged, so results are identical to the
// serial scan (recall 1.0, metric sort direction preserved in the merge).
//
// Safety: peach may only start on the main thread ('nosecondary inside a
// worker), so every wrapper peach site holds .aiu.i.inPeach and a scan
// requested inside a worker falls back to the serial path. Secondaries
// only READ embedding slices — no .ai index/graph mutation ever happens
// off the main thread. Serial fallbacks: scan volume under the
// .aiu.flatShardBytes byte gate (dims-aware, second pass), fewer than two
// secondaries, scan smaller than one shard, already inside a peach.

// Rows below which a scan is not worth splitting (pre-registered default,
// not intended for per-dataset tuning)
if[not `flatShardRows in key `.aiu; .aiu.flatShardRows:16384];

// AIS-126 second pass: dims-aware byte gate in front of the row policy. A
// scan's cost is rows x dims x 4 bytes (f32) streamed, not rows alone: a
// 1M x 25-D scan (100MB) is far cheaper than a 100k x 1536-D one (614MB),
// so a pure row gate shards scans that lose to dispatch+merge overhead.
// Sharding engages only when the scan volume reaches .aiu.flatShardBytes.
// The crossover is hardware-dependent (unified-memory Apple Silicon has
// very high single-core bandwidth so sharding pays late; typical x86
// servers saturate a single core early so sharding pays almost
// immediately). Default 2GiB is the log-midpoint of the two M5 Max
// calibration measurements: 614MB sharded measured -11% single-query
// exact QPS, 5.8GB shards profitably. Pre-registered; lower it on
// bandwidth-starved-per-core hardware.
if[not `flatShardBytes in key `.aiu; .aiu.flatShardBytes:2147483648];

// Pure gate decision: is an exact scan of total rows x dims f32 components
// big enough that sharding pays?
.aiu.i.flatShardWorth:{[total;dims] (total*dims*4)>=.aiu.flatShardBytes};

.aiu.i.inPeach:0b;   / held on the main thread around every wrapper peach

// f peach xs with the nested-peach guard held; guard restored on error
.aiu.i.peachGuard:{[f;xs]
    .aiu.i.inPeach:1b;
    r:@[{(`ok;x peach y)}[f];xs;{(`err;x)}];
    .aiu.i.inPeach:0b;
    if[`err~first r;'last r];
    last r};

// Pure sharding: [total rows; secondary count] -> list of (start;len)
// pairs covering [0;total), or () when a split cannot win
.aiu.i.flatShardsFor:{[total;s]
    ns:s & `long$ceiling total%.aiu.flatShardRows;
    if[ns<2;:()];
    w:`long$ceiling total%ns;
    st:w*til `long$ceiling total%w;
    flip (st;(total&st+w)-st)};

// Live sharding decision for a scan of total rows
.aiu.i.flatShards:{[total]
    if[.aiu.i.inPeach;:()];
    .aiu.i.flatShardsFor[total;system"s"]};

// Exact single-query flat scan, sharded across secondaries when
// profitable; identical results to the serial .ai.flat.search
.aiu.i.flatScan:{[embs;qv;n;metric]
    // AIS-378: the exact scan is where an n above the row count signals a raw
    // 'value (n = 0W most visibly), so it clamps for every caller. An empty
    // embs is left alone: the clamp would make n 0, which the vendor also
    // refuses, and an empty table's search must stay the documented success
    // with zero rows.
    if[0<count embs; n:n&count embs];
    sh:$[.aiu.i.flatShardWorth[count embs;count first embs];.aiu.i.flatShards count embs;()];
    if[0=count sh;:.ai.flat.search[embs;qv;n;metric]];
    prs:.aiu.i.peachGuard[{[embs;qv;n;metric;rng]
        r:.ai.flat.search[embs (rng 0)+til rng 1;qv;n&rng 1;metric];
        (r 0;(rng 0)+r 1)}[embs;qv;n;metric];sh];
    .aiu.i.mergePartResults[prs;n;.aiu.i.mergeDesc[`flat;metric]]};

// ---- FILTERED HNSW ELECTIVE EXACT SCAN (AIS-185) ----
//
// options.filter on an hnsw index dispatches to .ai.hnsw.filterSearch, a
// graph traversal restricted to the candidate ids. At mid selectivity it
// returns the REQUESTED COUNT and the wrong neighbours, so the AIS-137
// backstop — which only engages on a count shortfall — never sees it.
// Measured recall@10 against an exact scan of the same candidate set:
// 0.57 (GloVe-25, 200k rows, 20k candidates) and 0.74 (MNIST-784, 60k
// rows, 6k candidates) at 10% selectivity, both with the count met. At
// 0.1% selectivity and below every query short-returns, so the backstop
// already made those exact — "right behaviour, accidental trigger".
// FILTERED_HNSW_DESIGN.md carries the full selectivity sweep.
//
// Decision: when the valid candidate set is at or below BOTH gates,
// serve the exact scan of the candidate rows (.aiu.i.flatScan — the same
// path every non-hnsw index type already takes under a filter) instead
// of the per-segment graph traversal, the filtered tail scan and the
// backstop. One scan replaces all three: it reads the table's vector
// column, which holds the tail rows and every sealed segment's rows.
// Above either gate nothing changes.
//
// Two gates, because the measured cost has two regimes: 100k x 25-D
// (10MB) costs 1.00 ms/query and is bound by per-row overhead, while
// 60k x 784-D (188MB) costs 1.65 ms/query and is bound by bytes
// streamed. A rows-only gate would admit a 100k x 1536-D candidate set
// (614MB per query); a bytes-only gate would admit 2.5M x 25-D rows.
// Under the defaults the elective scan is bounded at roughly 1-2.5 ms
// per query. Setting either knob to 0 disables the elective path, and
// the filtered hnsw behaviour is then byte-identical to AIS-137's.

// AIS-185 amendment: the two gates above were costed on IN-MEMORY
// columns (~8.5 us per MB of candidate vectors). A table restored by
// .aiu.loadTable serves its vector column as a memory-mapped anymap
// (77h), and there the candidate GATHER (embs cand), not the scan,
// dominates. Measured 3 Sep 2026 on the dualmode-asof-demo store
// (500,003 rows x 384-D, hnsw, loaded with .aiu.loadTable): 50,000
// candidate rows (77 MB) gather in 8.9-11.4 ms warm, the flat scan of
// the gathered subset is 0.6 ms, and the same gather from an in-memory
// copy of that column is 0.5 ms — roughly 14x per MB. The
// 10%-selectivity query therefore cost 9.0 ms under the gate against
// 0.95 ms on the graph path, over the ADR's <=2.5 ms bound. So a mapped
// candidate set's bytes are multiplied by .aiu.filterExactMappedFactor
// before the byte gate: 1 treats a mapped column as in-memory, 0
// ignores the mapping entirely.
if[not `filterExactRows in key `.aiu; .aiu.filterExactRows:100000];
if[not `filterExactBytes in key `.aiu; .aiu.filterExactBytes:268435456];
if[not `filterExactMappedFactor in key `.aiu; .aiu.filterExactMappedFactor:16];

// Pure gate decision: is an exact scan of nCand x dims f32 components
// small enough to be worth taking over the graph traversal? BOTH gates
// must hold, which is what makes either knob at 0 a clean off switch.
// mapped (77h vector column) weights the bytes, never the rows.
.aiu.i.filterExactWorth:{[nCand;dims;mapped]
    (nCand<=.aiu.filterExactRows) and
        ((nCand*dims*4*$[mapped;.aiu.filterExactMappedFactor;1])<=.aiu.filterExactBytes)};

// ---- SEARCH PARAMETER CONTRACTS (AIS-303) ----

// options.filter is a candidate restriction expressed as ROW POSITIONS. It
// used to be passed through uncast, so what it MEANT depended on its type
// and on which branch a query happened to take: a symbol or nested list
// signalled a raw 'type out of the public function (breaking the AIS-274
// envelope rule), "abc" was read as its code points (ids 97 98 99), 2.7 3.2
// was ROUNDED to row positions, a dictionary's values were used as ids, and
// on hnsw the tolerance was gate-dependent — the elective exact scan cast
// the candidate ids while .ai.hnsw.filterSearch above the gate did not.
// Accepted: absent, an empty list, or an integer atom or simple list
// (short/int/long, abs type in 5 6 7h). Anything else is refused.
.aiu.i.filterOk:{[f] $[(abs type f) in 5 6 7h;1b;(0h=type f) and 0=count f]};
.aiu.i.FILTERERR:"options.filter must be an integer id atom or list";

// Normalise an accepted filter to a long list. Applied ONCE at the entry
// point, so every downstream branch — the uncast graph path, the elective
// exact scan, the partitioned per-partition translation and the batch
// path — sees longs and needs no cast of its own.
.aiu.i.normFilter:{[f] (),`long$f};

// ---- AIS-527: WHAT A ROW ID IS (AIS-522 sign-off #1, doc gap) ----
// Every id on the search surface — options.filter in, indexOnly's `idx`
// column out, and the "ascending row-id order" of options.scores (AIS-513)
// — is a 0-BASED POSITION in the table as .aiu.query returns it. It is
// NEVER a value of a payload column that happens to be called `id`. On a
// non-partitioned table whose id column is til n the two coincide, which is
// why nothing documented said which row id was meant. They diverge the
// moment the id column is anything else, and on a PARTITIONED table they
// diverge regardless: .aiu.query order is partition-major (partitions in
// registry key order — key partData — rows in insertion order within a
// partition), and that concatenation is exactly the unified view that
// partRows indexes (AIS-115: pRowsD[pv][local] is the unified position of a
// partition-local row, strictly ascending, so searchOnePart/scoreOnePart
// translate a global filter by `bin`). Both the filtered and the unfiltered
// branches read and return this same space — measured, not assumed
// (test_ai_utilities.q section 302 T11 pins it on a fixture whose ids are
// 500+til 8 across interleaved partitions).
// The consequence a consumer hits: a filter built from the caller's own ids
// is out of range, out-of-range ids are DROPPED (below), and the call
// returns success:1b with ZERO rows and no error. Documented with a worked
// partitioned example in ai_utilities_api.md ("What a row id IS") and
// pinned in test_docexamples.q; the translation a caller needs is
//   where (.aiu.query enlist[`table]!enlist t)[`result;`id] in myIds

// AIS-421: options.distanceColumn NAMES the distance column of the RESULT
// table, and the result is assembled as
//   (data ids),'flip enlist[distCol]!enlist dists
// A dictionary KEY that is not a symbol makes flip signal a raw 'nyi, out
// of .aiu.search and .aiu.batchSearch — the AIS-274 envelope rule broken
// in process on every one of the eight non-symbol classes. It went unseen
// because a REMOTE caller never saw it: the gateway's protected dispatch
// converts the signal into an envelope. Checked once at each entry point,
// before any dispatch, the same shape as the AIS-378 n check.
//
// A TYPE check, deliberately not a SHAPE check (.aiu.i.validColName). The
// name lands on an in-memory RESULT table and never on a path; the one
// route from a result column name to the splay writer is to feed the
// result back in as a payload, and that route is guarded already — at
// createTable and at the persist site (AIS-417) — so a shape check here
// would be a second, weaker copy of a guard that already holds, and would
// refuse names that are harmless in memory. It would also have to admit
// the library's OWN default `__distance, which .aiu.validName rejects:
// that exception is exactly what AIS-417 was raised to remove.
.aiu.i.distColOk:{[c] -11h=type c};
.aiu.i.DISTCOLERR:"options.distanceColumn must be a symbol atom";

// The five SEARCH-PATH knobs. Each must be a non-null numeric atom (type in
// -9 -5h: short/int/long/real/float, the atom form of the abs type 5 6 7 8
// 9h family). A malformed knob is an operator error, not something to fall
// back from: it is surfaced through the envelope at the first search
// (AIS-274 envelope discipline) rather than signalling a raw 'type out of
// .aiu.search — no default substitution, no WARN. Returns "" when all five
// hold, else the message naming the FIRST offender.
// Knobs OUTSIDE the search path — .aiu.foldChunk, .aiu.foldTickMs,
// .aiu.foldBudgetMs, .aiu.tailMax, .aiu.walMode, .aiu.walSync,
// .aiu.walSyncMs, .aiu.mmapLevel, .aiu.hnswSegBytes — are deliberately out
// of scope here: they are consumed by the ingest/fold/persist paths, never
// by a search, so validating them at this entry point would refuse searches
// for a misconfiguration a search cannot reach.
.aiu.i.searchKnobs:`flatShardRows`flatShardBytes`filterExactRows`filterExactBytes`filterExactMappedFactor;
.aiu.i.knobNumOk:{[v] $[(type v) within -9 -5h;not null v;0b]};
.aiu.i.knobErr:{[]
    bad:.aiu.i.searchKnobs where not {.aiu.i.knobNumOk @[get;` sv `.aiu,x;0N]} each .aiu.i.searchKnobs;
    if[0<count bad; :"knob .aiu.",string[first bad]," must be a numeric atom"];
    // AIS-382: a VALUE rule, for this one knob only, checked AFTER the type
    // rule so a non-numeric value still gets the type message. The AIS-185
    // amendment MULTIPLIES a mapped candidate set's bytes by the factor, so a
    // NEGATIVE factor makes those bytes negative and the byte gate can never
    // close — a 614 MB mapped set clears a 256 MB budget. 0 stays the
    // documented off switch (unweighted mapped bytes), so the rule is >= 0
    // rather than > 0. The other four knobs deliberately carry no value rule:
    // a negative rows/bytes budget keeps the gate SHUT, which is safe, and a
    // negative shard threshold likewise only holds the scan serial.
    if[.aiu.filterExactMappedFactor<0; :"knob .aiu.filterExactMappedFactor must be >= 0"];
    ""};

// ---- AIS-385: a query vector's WIDTH is part of the search contract ----
// A query whose count differed from the index's dims reached the vendor call
// and signalled a raw 'length (or 'value on an empty query into hnsw/ivf) out
// of the public function, on flat, qFlat, hnsw, ivf and ivfpq alike — and the
// vectorised flat/qFlat batch path did not signal at all: it happily scored
// mismatched widths and returned a confident WRONG answer. Both are refused
// here, at the entry point, before any dispatch.
//
// dims SOURCE: the table's index DEFINITION (tMeta`indexes, params`dims), not
// the built index object. For a PARTITIONED table the objects live per
// partition (tMeta`partIndexes[pv][name]) — reading one means picking a
// partition and reaching into partition data, and a table with no partitions
// yet has no object at all — while the definition is one dict lookup and is
// identical for both shapes. `dims` is OPTIONAL in a definition (the build
// defaults it from the data), so when it is absent the NON-partitioned index
// object supplies it; a partitioned table that never declared dims is skipped
// rather than guessed. bm25 carries no dims at all (its query is a token list
// of any length) and is skipped by type.
//
// "" is returned both when every query fits and when the width CANNOT be
// checked — an unknown index name (the "index not found" check below owns that
// verdict), bm25, or a dims that was never declared and has no object to read
// it from — else the message for the FIRST offender.
//
// This runs on EVERY search, so it is ONE function with no helper calls of its
// own: the dims resolution and the width scan are folded together. Split
// across three nested q calls the check measured 1.53 us against a 77.4 us
// search (1.98% — at the budget, on call overhead alone); folded flat it is
// 1.24-1.33 us against 80 us (1.53-1.61%). q is a query vector exactly as the
// caller holds it — a bare vector (.aiu.search's one-per-index form) or a list
// of them (.aiu.batchSearch, or a one-element list) — so nothing is normalised
// into a new list and no vector is ever copied: O(queries) counts, no scan of
// any vector's contents.
.aiu.i.dimsTypes:`flat`qFlat`hnsw`ivf`ivfpq;
.aiu.i.widthOne:{[tMeta;nm;q]
    dd:tMeta`indexes;
    i:(dd[;`name])?nm;
    if[i>=count dd; :""];
    if[not dd[i;`type] in .aiu.i.dimsTypes; :""];
    // an index definition is a DICT, so a missing key indexes to a null, not
    // a signal — the 99h guard is what rules the absent-params case out
    prm:dd[i;`params];
    d:$[(99h=type prm) and `dims in key prm;`long$prm`dims;0N];
    if[null d;
        objs:tMeta`indexObjects;
        if[nm in key objs; o:objs nm; if[`dims in key o; d:`long$o`dims]]];
    if[null d; :""];
    ws:$[0h=type q;count each q;enlist count q];
    if[all ws=d; :""];
    "query vector width ",string[ws first where not ws=d]," does not match index ",
        string[nm]," dims ",string d};

// .aiu.search's form: the vectors dict, first offender across all indexes.
// The single-index case (every search but a hybrid) goes straight through.
.aiu.i.widthErrV:{[tMeta;vectors]
    nms:key vectors;
    if[1=count nms; :.aiu.i.widthOne[tMeta;nms 0;vectors nms 0]];
    if[0=count nms; :""];
    msgs:.aiu.i.widthOne[tMeta]'[nms;value vectors];
    msgs:msgs where 0<count each msgs;
    $[0<count msgs;first msgs;""]};

// ---- AIS-513 C1: THE BM25 QUERY IS A NON-EMPTY LONG VECTOR ----
// The width rule above skips bm25 by type (a token list has no dims), and
// nothing else looked at the bm25 query's VALUE: the vendor accepts only a
// long vector (7h), so an empty list leaked a raw 'length and an atom, a
// string, an int/short/float vector each leaked a raw 'type out of
// .aiu.search and .aiu.batchSearch — invisible over the gateway, whose
// protected dispatch converts the signal (the AIS-274 envelope rule broken,
// the AIS-485-observed raw 'type). Measured 17 Sep 2026 (probe2): only 7h
// succeeds, so nothing that works today is refused. The caller hands the
// query UNWRAPPED: .aiu.search unwraps its one-element list form first
// (enlist 5 7j is legal there); .aiu.batchSearch checks each element of the
// batch as it is, because each element reaches the vendor as it is.
.aiu.i.BM25QERR:" must be a non-empty long vector of token ids";
.aiu.i.bm25QueryErr:{[nm;q]
    if[not 7h=type q; :"query for bm25 index ",string[nm],.aiu.i.BM25QERR,.aiu.i.gotType q];
    if[0=count q; :"query for bm25 index ",string[nm],.aiu.i.BM25QERR," (got 0 tokens)"];
    ""};
// the first offending query in a list of queries (batchSearch's form)
.aiu.i.bm25QueriesErr:{[nm;qs]
    msgs:.aiu.i.bm25QueryErr[nm] each qs;
    msgs:msgs where 0<count each msgs;
    $[0<count msgs;first msgs;""]};

// ---- AIS-452: THE DOCUMENTED OPTION KNOBS ARE TYPED AT THE ENTRY ----
// AIS-449's per-release sweep (test_input_surface.q section 30) found the
// CLASS every earlier ticket had fixed one member of: AIS-303 typed
// options.filter and the five search-path globals, AIS-378 typed n, AIS-421
// typed options.distanceColumn, AIS-132 typed walMode — and every other knob
// ai_utilities_api.md gives a type and a default was read by .aiu.i.dget and
// used as-is. A wrong value escaped the public function as a raw q signal
// (the AIS-274 envelope rule broken), and two .aiu.query limits were worse
// than loud: "3" was silently IGNORED (every row returned) and -2 silently
// returned the LAST two rows (q's `sublist` takes a negative count from the
// end). Invisible over the gateway, whose protected dispatch converts the
// signal, which is why it survived every gateway-side QA round.
//
// Each knob is checked ONCE at its entry point, before any dispatch, the
// AIS-303/AIS-421 shape (a predicate or an errfn returning "" when the
// value holds) with the AIS-444 message shape (the rule, then the q type
// it got). Only a PRESENT knob is checked — an absent knob keeps its
// documented default exactly as before — and unknown option keys are not
// refused (decided with the coordinator: a shape check, not a whitelist).
.aiu.i.gotType:{[v] " (got type ",string[type v],"h)"};

// `options itself: a dictionary keyed by symbols. An EMPTY dictionary — the
// code's own default `()!()` — has no key type to ask about and is accepted.
// A keyed table is 99h too, but its key is a TABLE, not symbols: refused
// at ANY row count. AIS-469: the first cut asked `0=count key o` for the
// empty case, and a zero-row keyed table's key is a zero-row table, so it
// passed; `y in key x` of that table then answered 0b for a symbol key
// column (every knob silently absent) and signalled a raw 'type for a long
// one. The empty case is now the empty DICTIONARY only — a general-list
// key (0h, what `()!()` has) of count 0; a symbol-list key (11h) of any
// count, which covers (`symbol$())!() too. q evaluates right to left: the
// `and` binds the count test to the 0h key, not to the whole `or`.
.aiu.i.optionsErr:{[o]
    ok:$[99h=type o;(11h=type key o) or (0h=type key o) and 0=count key o;0b];
    $[ok;"";"options must be a dictionary with symbol keys",.aiu.i.gotType o]};

// a boolean ATOM (-1h): `options`indexOnly, `options`rebuild, `inMemory
.aiu.i.boolErr:{[nm;v] $[-1h=type v;"";nm," must be a boolean atom",.aiu.i.gotType v]};

// a non-null, FINITE integer ATOM (short/int/long) no smaller than lo. The
// null check comes first because q orders a null below every value, so 0N
// would otherwise be reported as "got " with nothing after it. AIS-470: an
// infinity is refused next — 0W is a long atom, not null and above any
// bound, so it passed, and for wrrfConst the RRF merge was then silently
// wrong: the score is 1%(k+rank) and q's 0W+1 is 0N (the overflow wraps to
// the null, then past it to -0W), so every score was null or negative and
// the order noise, acked success 1b. The six infinities are listed
// explicitly (`in` matches each by type) because arithmetic probes are not
// type-generic: 0Wh+1 promotes to the long 32768 and signals nothing. The
// negatives are also below every lo the callers use; the list keeps the
// rule whole so the message names the value either way.
.aiu.i.intAtomErr:{[txt;v;lo]
    if[not (type v) in -5 -6 -7h; :txt,.aiu.i.gotType v];
    if[null v; :txt," (got null)"];
    if[v in (0Wh;0Wi;0W;-0Wh;-0Wi;-0W); :txt," (got ",string[v],")"];
    if[v<lo; :txt," (got ",string[v],")"];
    ""};
.aiu.i.LIMITERR:"limit must be a non-negative integer atom";
.aiu.i.WRRFERR:"options.wrrfConst must be a positive integer atom";

// `sortColumns: a symbol atom or a symbol list, every name a column the
// query would return. `()` is accepted as "no sort" — it always was, and it
// is what a Python caller's empty list arrives as. cs is the column list
// to check against.
.aiu.i.sortColsErr:{[sc;cs]
    if[not (11h=abs type sc) or (0h=type sc) and 0=count sc;
        :"sortColumns must be a symbol atom or list",.aiu.i.gotType sc];
    bad:(distinct (),sc) except cs;
    $[0<count bad;"sortColumns not found: ",", " sv .aiu.i.showName each bad;""]};

// A name for a message: the empty symbol's string is "", so a message that
// named it named nothing ("sortColumns not found: " -- AIS-475 D3); it is
// rendered visibly, every other name as its own string.
.aiu.i.showName:{[nm] $[`~nm;"(empty symbol)";string nm]};

// `options`weights: a numeric list with one entry per index named in the
// call — a SIMPLE numeric vector (short/int/long/real/float) or a GENERAL
// list whose every element is a numeric atom. The second form is what pykx
// sends for a mixed Python list ([1, 0.5] arrives as (1;0.5), type 0h; only a
// homogeneous list becomes a long or float vector), and AIS-452's guard took
// only the first — a regression against v1.2.6 on the documented "list of
// numbers" (AIS-467 review F1, fixed by AIS-468). `()` — the documented
// default — is unweighted RRF and is accepted; a numeric ATOM is not a list
// and is refused; a boolean is not a weight, in either form. The count rule
// (AIS-452): nothing below checked it, and the vendor's weighted RRF
// signalled a raw 'length on a mismatch. An accepted value is cast to a
// float vector by .aiu.i.normWeights at the entry, so every read below the
// guard sees one shape.
.aiu.i.WEIGHTSERR:"options.weights must be a numeric list with one entry per index";
.aiu.i.numericAtoms:{[w] (0h=type w) and all (type each w) in -5 -6 -7 -8 -9h};
.aiu.i.weightsErr:{[w;nIdx]
    if[(0h=type w) and 0=count w; :""];
    if[not ((type w) in 5 6 7 8 9h) or .aiu.i.numericAtoms w; :.aiu.i.WEIGHTSERR,.aiu.i.gotType w];
    if[not nIdx=count w;
        :.aiu.i.WEIGHTSERR," (got ",string[count w]," entries for ",string[nIdx]," indexes)"];
    ""};
// Normalise accepted weights to a float vector ONCE at the entry (the
// AIS-303 normFilter pattern): `()` stays `()` (the unweighted branch keys
// off the count), everything else — simple vector or general list of
// numeric atoms — becomes 9h, so .ai.hybrid.wrrf sees one shape.
.aiu.i.normWeights:{[w] $[0=count w;();"f"$w]};

// The three search knobs inside `options, for .aiu.search and
// .aiu.batchSearch alike — one place, so the two entry points cannot drift.
// nIdx is the number of indexes named in the call (batchSearch: one).
// Returns "" or the FIRST offender's message.
.aiu.i.searchOptsErr:{[opts;nIdx]
    if[`indexOnly in key opts; if[count e:.aiu.i.boolErr["options.indexOnly";opts`indexOnly]; :e]];
    // AIS-513: the bm25 score knob, typed like indexOnly from its first release
    if[`scores in key opts; if[count e:.aiu.i.boolErr["options.scores";opts`scores]; :e]];
    if[`weights in key opts; if[count e:.aiu.i.weightsErr[opts`weights;nIdx]; :e]];
    if[`wrrfConst in key opts; if[count e:.aiu.i.intAtomErr[.aiu.i.WRRFERR;opts`wrrfConst;1]; :e]];
    ""};

// ---- SEARCH DISPATCH (internal) ----

// ---- AIS-381: ivfpq is bounded by the lists it probes ----
// .ai.pq.ivf.search signals a raw 'length whenever k exceeds the rows in the
// SMALLEST list it probes — not the sum of the probed lists, and not only for
// an oversized n: 60 rows in 8 clusters at the default nprobe 2 already
// signals at n = 20. AIS-378's clamp to the row count cannot close that, so
// the signal escaped .aiu.search / .aiu.batchSearch raw.
//
// Which fix, and why. Both halves of the ticket's "probe first" option hold:
// (a) the per-list row counts are `count each idxObj[`ivfpq][`ids]`, O(nclusters)
// and no vector data touched; (b) the representative points are on the same
// object as `centroids` (identical to the `repPts` the build passes to
// .ai.ivf.put), so the probed lists are one nclusters x dims scan away. What
// did NOT hold is the ticket's rule: the vendor's limit is the MINIMUM probed
// list, not the sum. Measured by bisecting the maximum accepted k against the
// object's own list lengths — 15 queries x 9 shapes (dims 8/16/64, rows
// 60/200/1000, nclusters 8/16/32, nprobe 1/2/3/4/8, L2/CS/IP) and again after
// .ai.pq.ivf.put / .del / .upd: max k == min(probed sizes) in every case, and
// == sum(probed sizes) only at nprobe = 1 where the two coincide. The probe
// ORDER is by L2 for an L2 index and by cosine for BOTH CS and IP indexes
// (selecting by IP disagreed with the vendor on 7 of 15 queries; cosine
// matched 15 of 15 on every shape).
//
// Computing that bound unconditionally costs too much to justify: .ai.flat.search
// over the centroids measured 104 ms against a 126 ms vendor call (200 queries
// x 10, 100k x 64-D, nclusters 64, nprobe 4) — 83% — and even the tightest
// pure-q form is 15 ms, 12%, over the ticket's 10% budget. So the vendor call
// goes FIRST, trapped, and the bound is computed only when it signals: the
// healthy path (every n the probed lists can serve, which is every normal
// query) pays one @[] and nothing else, and the pathological path pays one
// extra centroid scan plus one extra vendor call. Measured 128.0 ms against a
// 126.5 ms unbounded baseline on the same shape — 1.2%, results identical.
//
// Descending retry (the ticket's fallback option) was not taken: halving
// returns fewer rows than the lists can serve and needs up to log2(n) vendor
// calls, where the computed bound needs exactly one and returns the maximum.
// It survives as the last resort in one step, not a loop: min over ALL lists
// is provably <= min over the probed lists, so it always succeeds when any k
// can, and it is reached only if the measured probe rule is ever wrong.
// nprobe is never raised — the recall of a successful call is untouched.
.aiu.i.ivfpqBound:{[idxObj;qv]
    o:idxObj`ivfpq;
    if[not 99h=type o; :0];
    sz:count each .aiu.i.dget[o;`ids;()];
    if[0=count sz; :0];
    cs:.aiu.i.dget[o;`centroids;()];
    np:.aiu.i.dget[idxObj;`nprobe;2];
    // every list probed (or the object is not shaped as expected): the bound
    // is the smallest list, no centroid scan needed
    if[(np<1) or (np>=count sz) or (not count[cs]=count sz); :min sz];
    ord:$[`L2=.aiu.i.dget[idxObj;`metric;`L2];
        iasc sum each t*t:cs-\:qv;
        idesc (sum each cs*\:qv)%sqrt sum each cs*cs];
    min sz np#ord};

// (success; result) on a successful vendor call, (0b; error text) otherwise.
.aiu.i.ivfpqTry:{[g;k] @[{[g;k] (1b;g k)}[g];k;{[e] (0b;e)}]};

// One ivfpq query: the vendor call bounded to what its probed lists can serve.
//
// Only ONE failure is recoverable here — the probed-list cap. A blanket trap
// would swallow every other vendor error (a 'type from a malformed query
// vector, a 'nyi, a dims mismatch) and hand the caller an empty result that
// reads as "no rows matched", which is a worse bug than the one being fixed.
// So a failure is retried at a smaller k only when all three hold: the error
// is a 'length; the query vector is the width the centroids expect (a
// wrong-width query ALSO signals 'length, and that is the caller's error, not
// the cap); and the cap is genuinely below n. Anything else is re-signalled
// unchanged, so ivfpq fails exactly the way ivf and flat fail on the same
// input. If the cap explanation is admitted and the retries still fail, the
// original error is re-signalled rather than masked — an empty result is
// returned only for the one case that honestly has no rows to give, a probed
// list of length zero.
.aiu.i.ivfpqSearch:{[idxObj;qv;n]
    o:idxObj`ivfpq;
    g:.ai.pq.ivf.search[o;qv;;.aiu.i.dget[idxObj;`nprobe;2]];
    r:.aiu.i.ivfpqTry[g;n];
    if[r 0; :r 1];
    e:r 1;
    if[not "length"~e; 'e];
    cs:.aiu.i.dget[o;`centroids;()];
    if[(0=count cs) or not count[qv]=count first cs; 'e];
    b:@[.aiu.i.ivfpqBound[idxObj;];qv;0N];   / never let the bound scan itself signal
    if[(null b) or b>=n; 'e];
    if[0<b; r:.aiu.i.ivfpqTry[g;n&b]; if[r 0; :r 1]];
    // last resort: min over ALL lists <= min over the probed lists, so it
    // succeeds whenever any k can. Reached only if the measured probe rule is
    // ever wrong.
    a:min count each .aiu.i.dget[o;`ids;enlist ()];
    if[(0<a) and not a=b; r:.aiu.i.ivfpqTry[g;n&a]; if[r 0; :r 1]];
    if[0<b; 'e];   / the cap explanation failed — re-signal, do not mask
    // DEBUG, not WARN: an empty probed list is expected on a tiny or
    // degenerate table and says nothing about the caller's query
    .aiu.log[`DEBUG;`search;"ivfpq: the probed lists cannot serve any k in [1;",string[n],"] — empty result"];
    (();())};

// Search a single index on given data, return (dists;ids)
// hnsw: graph search over rows [0;tailWM) UNION exact scan of the tail
// [tailWM;count data), distance-merged top-n (AIS-112 streaming tail).
// Reads only its arguments (no registry access) — safe under peach.
.aiu.i.searchIndex:{[data;idxObj;qv;n;filterIds]
    col:idxObj`column;
    metric:.aiu.i.dget[idxObj;`metric;`L2];
    embs:data col;
    // AIS-378: clamp n to the rows this index can be asked for BEFORE anything
    // derived from it is computed — efSearch below is 2*n, and 2*0W wraps to
    // -2. Measured on a 40-row table: n = 0W signalled a raw 'value out of
    // .ai.flat.search (flat, qFlat), .ai.hnsw.search (hnsw, at any efSearch)
    // and .ai.ivf.search (ivf); every finite oversized n was already tolerated
    // by hnsw and ivf, and bm25 clamps to its document count (AIS-375). An
    // empty index keeps its existing behaviour: the clamp would make n 0,
    // which the vendor refuses.
    if[0<count embs; n:n&count embs];
    efs:n|.aiu.i.dget[idxObj;`efSearch;2*n];   / never below n (HNSW requires efSearch>=n)
    // AIS-116: options.filter is a candidate restriction for EVERY index
    // type. hnsw keeps its native graph filterSearch (branch below); the
    // other vector types run an exact scan over the candidate rows only —
    // true distances, so the filtered ivf/ivfpq path deliberately bypasses
    // probe/ADC scoring; bm25 ranks the full corpus then intersects
    // (exact for bm25). Out-of-range ids are dropped; result count is
    // min(n; remaining candidates).
    // AIS-185: hnsw joins them under the elective-exact gate — the valid
    // candidate set is computed once here, and a set at or below both
    // .aiu.filterExactRows and .aiu.filterExactBytes takes the identical
    // exact scan (closing the mid-selectivity recall hole). Above either
    // gate hnsw falls through to the graph branch below, unchanged.
    fIds:(),filterIds;
    if[0<count fIds;
        cand:`long$asc distinct fIds where fIds within (0;count[embs]-1);
        if[0=count cand; :(();())];
        // $[] and not `or`: q evaluates BOTH arguments of `or`, so the
        // gate would be consulted on every filtered non-hnsw search too
        // — a malformed .aiu.filterExact* knob then signals out of the
        // ivf/flat/ivfpq/bm25 path, which the gate has nothing to do
        // with. The conditional keeps the knobs hnsw-only, as specified.
        if[$[idxObj[`type]=`hnsw;.aiu.i.filterExactWorth[count cand;count first embs;77h=type embs];1b];
            if[idxObj[`type]=`bm25;
                r:.ai.bm25.search[idxObj`bm25;qv;count embs;idxObj`k;idxObj`b];
                keep:where (r 1) in cand;
                keep:$[n<count keep;n#keep;keep];
                :(r[0] keep;r[1] keep)];
            r:.aiu.i.flatScan[embs cand;qv;n&count cand;metric];
            :(r 0;cand r 1)]];
    $[idxObj[`type] in `flat`qFlat;
        .aiu.i.flatScan[embs;qv;n;metric];
      idxObj[`type]=`hnsw;
        [wm:.aiu.i.dget[idxObj;`tailWM;count embs];
         hasTail:wm<count embs;
         fIds:(),filterIds;  / tolerate an atom filter id like the raw pass-through did
         / AIS-125 fourth pass: graph units = sealed segments + the growing
         / segment (skipped while empty). Each unit searches its own bounded
         / slice with the same efSearch — the per-unit embs arg must exactly
         / match that unit's graph coverage (.ai.hnsw.search signals 'length
         / otherwise), served from the unit's gEmbs cache with an O(len)
         / slice fallback when the cache length mismatches (self-heals on
         / the next fold). Unit ids are offset to the scope-global space and
         / distance-merged with the exact tail scan (AIS-112). Fan-out runs
         / under the AIS-126 peach guard; inside an outer peach (batch
         / path) it stays serial.
         segStart:`long$.aiu.i.dget[idxObj;`segStart;0];
         units:.aiu.i.dget[idxObj;`segs;()];
         if[wm>segStart;
            units,:enlist `hnsw`start`len`gEmbs!(idxObj`hnsw;segStart;wm-segStart;.aiu.i.dget[idxObj;`gEmbs;::])];
         one:{[embs;qv;n;metric;efs;fIds;u]
            st:u`start; ln:u`len;
            uf:$[0<count fIds;(fIds where fIds within (st;st+ln-1))-st;fIds];
            if[(0<count fIds) and 0=count uf;:(();())];
            ge:u`gEmbs;
            if[(101h=type ge) or not ln=count ge; ge:embs st+til ln];   / class-check: (::)~ a mapped gEmbs materializes it — O(mapped bytes) per query on restored tables
            r:$[0<count fIds;
                .ai.hnsw.filterSearch[ge;u`hnsw;qv;n;metric;efs;uf];
                .ai.hnsw.search[ge;u`hnsw;qv;n;metric;efs]];
            (r 0;st+r 1)}[embs;qv;n;metric;efs;fIds];
         prs:$[(1<count units) and not .aiu.i.inPeach;
                .aiu.i.peachGuard[one;units];
                one each units];
         if[hasTail; prs,:enlist .aiu.i.tailScan[embs;qv;n;metric;wm;fIds]];
         res:$[0=count prs;(();());
           1=count prs;first prs;
           .aiu.i.mergePartResults[prs;n;.aiu.i.mergeDesc[`hnsw;metric]]];
         / AIS-137 exact backstop: .ai.hnsw.filterSearch is a graph
         / traversal and under-returns when it doesn't reach every
         / candidate node, breaking the AIS-116 min(n;|valid candidates|)
         / count contract. A result already n rows long can never be
         / short, so the candidate set is only computed on a sub-n
         / result; on a true shortfall the exact subset scan (the same
         / path the non-hnsw types take above) replaces it — count met,
         / and exact top-k comes for free.
         if[(0<count fIds) and n>count res 1;
            cand:`long$asc distinct fIds where fIds within (0;count[embs]-1);
            if[(count res 1)<n&count cand;
               r:.aiu.i.flatScan[embs cand;qv;n&count cand;metric];
               res:(r 0;cand r 1)]];
         res];
      idxObj[`type]=`ivf;
        .ai.ivf.search[idxObj`ivf;qv;n;.aiu.i.dget[idxObj;`nprobe;2]];
      idxObj[`type]=`ivfpq;
        // AIS-381: bounded to the rows the probed lists can serve — see
        // .aiu.i.ivfpqSearch above for the measured rule and why the vendor
        // call goes first
        .aiu.i.ivfpqSearch[idxObj;qv;n];
      idxObj[`type]=`bm25;
        // AIS-375: .ai.bm25.search signals 'k when k exceeds the index's own
        // document count, so n is clamped to it (every other type clamps to
        // the row count; the filtered branch above already passes count embs)
        .ai.bm25.search[idxObj`bm25;qv;n&count idxObj[`bm25]`document;idxObj`k;idxObj`b];
      {.aiu.log[`WARN;`search;"unsupported index type"];(();())}[]]};

// ---- AIS-513: THE BM25 SCORE OF EVERY CANDIDATE (options.scores) ----
// .ai.bm25.score[obj;query;k;b] is four-arg and returns ONE REAL (8h) PER
// DOCUMENT in the object's position order (length = document count; an
// unknown token scores 0 everywhere; every five-arg form signals 'rank — so
// a candidate set is a wrapper-side index into the vector, not a vendor
// argument). Its values equal .ai.bm25.search's distances at the same ids
// exactly, and the "f"$ cast below is exact (both measured 17 Sep 2026,
// AIS-513 probe2), so the column comes back as the 9h float every bm25
// search result carries (.aiu.i.DISTTYPE, AIS-443). The search surface
// cannot substitute: search with n = row count returns every document only
// because the vendor zero-pads, in score order, at 1827 ms against <=0.05
// ms for score on 100k documents. Returns (scores;ids) — ids ascending,
// zero-score rows kept (alignment is the point), (();()) when no candidate
// is in range. Positions stay aligned with rows because the wrapper
// rebuilds the object on every insert (AIS-509) and delete. Reads only its
// arguments (no registry access) — safe under peach, like searchIndex.
// AIS-527: the ids returned (and the ids filterIds carries in) are POSITIONS
// in .aiu.query order — on a partitioned table, per-partition positions here,
// mapped back to unified positions by scoreOnePart's pRows. Never a payload
// `id` column; see the rule at .aiu.i.normFilter.
.aiu.i.bm25Scores:{[idxObj;qv;filterIds]
    if[0=count idxObj[`bm25]`document; :(();())];
    sc:.ai.bm25.score[idxObj`bm25;qv;idxObj`k;idxObj`b];
    fIds:(),filterIds;
    cand:$[0<count fIds;`long$asc distinct fIds where fIds within (0;count[sc]-1);til count sc];
    if[0=count cand; :(();())];
    ("f"$sc cand;cand)};

// Batch search a single index: vectorized for flat/ivfpq, peach for others
.aiu.i.batchSearchIndex:{[data;idxObj;queries;n;filterIds]
    // AIS-382: ZERO queries is answered here, before any dispatch, so the
    // answer cannot depend on the route a batch would have taken. Every
    // dispatch below hands the vendor a zero-row query batch: the vectorized
    // flat/qFlat and the filtered gather (embs cand) signal 'length on it,
    // ivfpq tolerates it, and the per-query peach route degenerates to an
    // empty each — so an empty query list used to raise a raw 'length out of
    // the public .aiu.batchSearch for some index types and some filters and
    // not others. Zero queries means zero results: the caller gets the empty
    // list that `fmt each` would have produced, typed empty per query being
    // vacuous. Placed after the index lookup in .aiu.batchSearch, so an
    // unknown index name is still refused by name.
    if[0=count queries; :()];
    // AIS-378: the same clamp as .aiu.i.searchIndex. The vectorized flat/qFlat
    // and ivfpq batches call the vendor directly, so an oversized n never
    // passes through searchIndex's clamp on this route.
    if[0<rc:count data idxObj`column; n:n&rc];
    // AIS-116: filtered flat/qFlat/ivfpq batches stay vectorized — one
    // native exact batch over the candidate subset, ids mapped back
    // (same candidate-restriction semantics as .aiu.i.searchIndex).
    // AIS-185: filtered hnsw joins them when the candidate set is under
    // the elective-exact gate — one gather, one native batch, results
    // identical to the per-query path (so the AIS-116 "identical in
    // single and batch search" claim now holds exactly, not
    // approximately). Above the gate hnsw stays on the per-query peach
    // route below, so the gate is evaluated after cand is known.
    fIds:(),filterIds;
    if[(0<count fIds) and idxObj[`type] in `flat`qFlat`ivfpq`hnsw;
        embs:data idxObj`column;
        cand:`long$asc distinct fIds where fIds within (0;count[embs]-1);
        if[0=count cand; :(count queries)#enlist (();())];
        // $[] and not `or` — see .aiu.i.searchIndex: `or` evaluates both
        // sides, which would let an hnsw-only knob break the vectorised
        // flat/qFlat/ivfpq batch.
        if[$[idxObj[`type]=`hnsw;.aiu.i.filterExactWorth[count cand;count first embs;77h=type embs];1b];
            rs:.ai.flat.search[embs cand;queries;n&count cand;.aiu.i.dget[idxObj;`metric;`L2]];
            :{[cand;r](r 0;cand r 1)}[cand] each rs]];
    // Flat and qFlat: native vectorized batch
    if[idxObj[`type] in `flat`qFlat;
        :.ai.flat.search[data idxObj`column;queries;n;.aiu.i.dget[idxObj;`metric;`L2]]];
    // IVFPQ: native vectorized batch. AIS-381: the vendor batch API takes a
    // SCALAR k, so it can only run when EVERY query's probed lists can serve n
    // — a batch k of min(bounds) would under-return for the other queries.
    // The trapped batch call therefore stands as-is for the healthy case, and
    // a batch where any query is short falls back to the per-query bounded
    // path, which gives each query its own k. Single and batch search stay
    // identical either way.
    // As in .aiu.i.ivfpqSearch, only a 'length is recoverable: every other
    // vendor error is re-signalled so the batch fails the way it always did.
    if[idxObj[`type]=`ivfpq;
        r:.aiu.i.ivfpqTry[.ai.pq.ivf.search[idxObj`ivfpq;queries;;.aiu.i.dget[idxObj;`nprobe;2]];n];
        if[r 0; :r 1];
        if[not "length"~r 1; '(r 1)];
        :.aiu.i.peachGuard[.aiu.i.ivfpqSearch[idxObj;;n];queries]];
    // HNSW, IVF, BM25: per-query via peach (falls back to each without
    // secondary threads); guarded so a worker's tail scan stays serial
    .aiu.i.peachGuard[.aiu.i.searchIndex[data;idxObj;;n;filterIds];queries]};

// Merge (dists;ids) pairs from multiple partitions, take top n.
// hiFirst is the direction from .aiu.i.mergeDesc: 1b descending (a score,
// or a CS/IP similarity), 0b ascending (a distance). The flat-shard and hnsw
// segment callers pass their vector metric through mergeDesc with a
// distance-ordered type; the partition caller passes the index's own type.
// (Not named desc: that is a q keyword.)
.aiu.i.mergePartResults:{[resPairs;n;hiFirst]
    allDists:raze resPairs[;0];
    allIds:raze resPairs[;1];
    ord:$[hiFirst;idesc allDists;iasc allDists];
    top:$[n<count ord;n#ord;ord];
    (allDists top;allIds top)};

// Search one partition for a single index. pRowsD is the table's partRows
// map (AIS-115): pRowsD[pv][local] is the unified-view position of the
// partition's local row — strictly ascending, so filter translation can
// use bin instead of range arithmetic.
.aiu.i.searchOnePart:{[pd;pi;idxName;qv;n;filterIds;pRowsD;pv]
    if[not idxName in key pi pv; :(();())];
    pdata:pd pv;
    pidx:pi[pv][idxName];
    pRows:pRowsD pv;
    // Translate global (unified-view) filterIds to partition-local positions.
    // AIS-527: "global" here is a POSITION in .aiu.query's partition-major
    // order, not a payload id — see the rule at .aiu.i.normFilter. The ids
    // that hit no partition-local row are dropped silently, which is why a
    // filter built from a payload id column returns success:1b, zero rows.
    localFilt:$[0<count filterIds;
        [b:pRows bin filterIds; b where filterIds=pRows b];
        filterIds];
    // If user specified filter but no IDs fall in this partition, skip it
    if[(0<count filterIds) and 0=count localFilt; :(();())];
    res:.aiu.i.searchIndex[pdata;pidx;qv;n;localFilt];
    (res 0;pRows res 1)};

// Search a single index: partitioned or non-partitioned
// ctx: `db`tbl`data`isPartitioned`n`filterIds`targetParts
.aiu.i.searchOneIndex:{[ctx;idxName;qvecs]
    qv:$[0h=type qvecs;first qvecs;qvecs];
    tMeta:.aiu.registry[ctx`db][ctx`tbl];
    hasPartIdx:(ctx`isPartitioned) and (`partIndexes in key tMeta) and 0<count tMeta`partIndexes;
    if[not hasPartIdx;
        idxObjs:tMeta`indexObjects;
        if[not idxName in key idxObjs; .aiu.log[`WARN;`search;"index ",string[idxName]," not found"]; :(();())];
        :.aiu.i.searchIndex[ctx`data;idxObjs idxName;qv;ctx`n;ctx`filterIds]];
    pd:tMeta`partData;
    pi:tMeta`partIndexes;
    pvs:$[0<count ctx`targetParts;(ctx`targetParts) inter key pd;key pd];
    pRowsD:tMeta`partRows;
    resPairs:.aiu.i.searchOnePart[pd;pi;idxName;qv;ctx`n;ctx`filterIds;pRowsD] each pvs;
    // AIS-510: direction from the index TYPE first (bm25 has no metric and
    // must merge descending), the metric second; the type is read from the
    // definitions so a partition without the index cannot hide it
    io:$[0<count pvs;pi[first pvs][idxName];()!()];
    .aiu.i.mergePartResults[resPairs;ctx`n;.aiu.i.mergeDesc[.aiu.i.idxTypeOf[tMeta;idxName];.aiu.i.dget[io;`metric;`L2]]]};

// AIS-513: the score path's partition step — the filter translation is the
// searchOnePart shape above (pRows bin), the scoring is bm25Scores. Kept
// as its own function rather than parametrising searchOnePart so this lane
// shares no line with AIS-510's partition-merge change; a post-merge
// refactor may fold the two (parametrise searchOnePart by the per-index
// function).
.aiu.i.scoreOnePart:{[pi;idxName;qv;filterIds;pRowsD;pv]
    if[not idxName in key pi pv; :(();())];
    pRows:pRowsD pv;
    // AIS-527: filterIds are unified-view POSITIONS (.aiu.query order,
    // partition-major), not payload ids — same space as searchOnePart, and
    // the ids this returns (pRows res 1) are positions in that space too
    localFilt:$[0<count filterIds;
        [b:pRows bin filterIds; b where filterIds=pRows b];
        filterIds];
    if[(0<count filterIds) and 0=count localFilt; :(();())];
    res:.aiu.i.bm25Scores[pi[pv][idxName];qv;localFilt];
    (res 0;pRows res 1)};

// AIS-513: options.scores for one bm25 index, partitioned or not. On a
// partitioned table each partition is scored by its OWN object — IDF and
// average document length are per partition, so scores from different
// partitions are NOT on one scale (the AIS-510 caveat) — and the pairs are
// CONCATENATED then sorted by id, never merged by score. Whatever ordering
// AIS-510 gives the search merge is deliberately not consulted here: the
// result is id order, not score order. n is not read.
.aiu.i.scoreOneIndex:{[ctx;idxName;qvecs]
    qv:$[0h=type qvecs;first qvecs;qvecs];
    tMeta:.aiu.registry[ctx`db][ctx`tbl];
    hasPartIdx:(ctx`isPartitioned) and (`partIndexes in key tMeta) and 0<count tMeta`partIndexes;
    if[not hasPartIdx;
        idxObjs:tMeta`indexObjects;
        if[not idxName in key idxObjs; .aiu.log[`WARN;`search;"index ",string[idxName]," not found"]; :(();())];
        :.aiu.i.bm25Scores[idxObjs idxName;qv;ctx`filterIds]];
    pd:tMeta`partData;
    pi:tMeta`partIndexes;
    pvs:$[0<count ctx`targetParts;(ctx`targetParts) inter key pd;key pd];
    pRowsD:tMeta`partRows;
    pairs:.aiu.i.scoreOnePart[pi;idxName;qv;ctx`filterIds;pRowsD] each pvs;
    ids:raze pairs[;1];
    if[0=count ids; :(();())];
    o:iasc ids;
    ((raze pairs[;0]) o;ids o)};

// Search all requested indexes, return list of (dists;ids) pairs
.aiu.i.searchAllIndexes:{[ctx;idxNames;vectors]
    .aiu.i.searchOneIndex[ctx] ./: flip (idxNames;vectors idxNames)};

.aiu.search:{[params]
    if[count e:.aiu.i.paramErr[params;`table`vectors]; :.aiu.err e];
    .aiu.i.requireAI[];
    db:.aiu.i.dget[params;`database;`default];
    tbl:params`table;
    if[not db in key .aiu.registry; :.aiu.err "database ",string[db]," does not exist"];
    if[not tbl in key .aiu.registry db; :.aiu.err "Table name is not found"];
    tMeta:.aiu.registry[db][tbl];
    data:tMeta`data;
    vectors:params`vectors;
    n:.aiu.i.dget[params;`n;10];
    // AIS-378: n is an INTEGER ATOM (short/int/long). The old check was
    // `(abs type n) in 5 6 7 8 9h`, which admitted a float (2.5, and the
    // integral 100f/100e too — the trigger is the type, so rounding was never
    // the fix) and a long VECTOR (abs type 3 4 5j is 7h as well, despite the
    // "atom" in the message); both then signalled a raw 'type deeper down,
    // out of the public function. n<1 is checked after the type, as before.
    if[not (type n) in -5 -6 -7h; :.aiu.err "n must be a numeric atom"];
    if[n<1; :.aiu.err "n must be >= 1"];
    if[not 99h=type vectors; :.aiu.err "vectors must be a dictionary: indexName!queryVector"];
    if[(0<count key vectors) and not 11h=abs type key vectors; :.aiu.err "vectors must be keyed by index name symbols"];
    // AIS-385: the query's WIDTH is checked here, once, before the filter and
    // knob checks and before any dispatch — so the verdict cannot depend on
    // which branch a query would have taken (the vectorised flat batch did not
    // signal at all, every other route signalled a raw 'length). An unknown
    // index name yields no dims and is left to the "index not found" check
    // below, which owns that verdict.
    if[count e:.aiu.i.widthErrV[tMeta;vectors]; :.aiu.err e];
    opts:.aiu.i.dget[params;`options;()!()];
    // AIS-452: the options dictionary's own shape, then the three knobs it
    // carries that nothing below typed — before any of them is read
    if[count e:.aiu.i.optionsErr opts; :.aiu.err e];
    distCol:.aiu.i.dget[opts;`distanceColumn;`$"__distance"];
    if[not .aiu.i.distColOk distCol; :.aiu.err .aiu.i.DISTCOLERR];
    if[count e:.aiu.i.searchOptsErr[opts;count key vectors]; :.aiu.err e];
    indexOnly:.aiu.i.dget[opts;`indexOnly;0b];
    filterIds:.aiu.i.dget[opts;`filter;()];
    // AIS-303: the filter's type and the search-path knobs are checked HERE,
    // once, before any dispatch — partitioned or not, graph path or elective
    // exact scan — so the verdict can never depend on which branch a query
    // takes, and the normalised longs reach every branch uncast.
    if[not .aiu.i.filterOk filterIds; :.aiu.err .aiu.i.FILTERERR];
    filterIds:.aiu.i.normFilter filterIds;
    if[count e:.aiu.i.knobErr[]; :.aiu.err e];
    targetParts:.aiu.i.dget[opts;`partitions;()];
    if[0<count targetParts; targetParts:(),targetParts];
    // AIS-468: checked by searchOptsErr above; one shape from here down
    weights:.aiu.i.normWeights .aiu.i.dget[opts;`weights;()];
    isPartitioned:.aiu.i.isPartitioned[db;tbl];
    idxNames:key vectors;

    // Validate all requested index names exist
    idxDefs:tMeta`indexes;
    definedIdxNames:$[0<count idxDefs;idxDefs[;`name];`$()];
    badIdx:idxNames where not idxNames in definedIdxNames;
    if[0<count badIdx; :.aiu.err "index not found: ",", " sv string badIdx];
    // AIS-262 W4: exactly one query vector per index (a bare vector or a
    // one-element list) — searchOneIndex used to take the first of several
    // and drop the rest silently; several queries are batchSearch's job
    nq:{$[0h=type x;count x;1]} each vectors idxNames;
    if[any nq<>1;
        bad:where nq<>1;
        :.aiu.err "search takes one query vector per index (",
            (", " sv {string[x]," received ",string y}'[idxNames bad;nq bad]),
            "); use .aiu.batchSearch for several queries"];

    // AIS-513: options.scores — the BM25 score of every candidate (see
    // .aiu.i.bm25Scores). Typed by searchOptsErr above; the two shape rules
    // are asked on the index DEFINITIONS first (.aiu.i.idxTypeOf), so a
    // never-inserted table is typed too.
    scores:.aiu.i.dget[opts;`scores;0b];
    if[scores;
        if[1<>count idxNames; :.aiu.err "options.scores takes exactly one bm25 index"];
        it:.aiu.i.idxTypeOf[tMeta;first idxNames];
        if[not it=`bm25; :.aiu.err "options.scores: index ",string[first idxNames]," is ",string[it],", not bm25"]];
    // AIS-513 C1: the bm25 query's VALUE, for every bm25 index in the call,
    // on the unwrapped query (the searchOneIndex shape), before any dispatch
    bmIdx:idxNames where `bm25=.aiu.i.idxTypeOf[tMeta] each idxNames;
    if[0<count bmIdx;
        msgs:.aiu.i.bm25QueryErr'[bmIdx;{$[0h=type x;first x;x]} each vectors bmIdx];
        msgs:msgs where 0<count each msgs;
        if[0<count msgs; :.aiu.err first msgs]];

    ctx:`db`tbl`data`isPartitioned`n`filterIds`targetParts!(db;tbl;data;isPartitioned;n;filterIds;targetParts);
    rawResults:$[scores;
        enlist .aiu.i.scoreOneIndex[ctx;first idxNames;vectors first idxNames];
        .aiu.i.searchAllIndexes[ctx;idxNames;vectors]];

    // Build typed empty result table from schema. AIS-434: a table with no
    // rows at all — created but never inserted into, or a partitioned table
    // with no partitions — holds ([]) in the registry and used to fall
    // through to an untyped ([]) here, so the SAME search returned a typed
    // empty on a table whose rows had been filtered away and an untyped one
    // on a table that never had any. .aiu.i.emptyRows answers both.
    // AIS-443: the empty distance column takes the element type this index
    // type produces (see .aiu.i.emptyDist), so it is built PER INDEX — a
    // hybrid search over an hnsw and a bm25 index has two of them.
    emptyResult:{[tMeta;distCol;indexOnly;filtered;idxName]
        ed:.aiu.i.emptyDist[tMeta;idxName;filtered];
        if[indexOnly; :([]idx:`long$();dist:ed)];
        er:.aiu.i.emptyRows tMeta;
        if[0=count cols er; :er];   / no schema either: nothing to shape
        er,'flip enlist[distCol]!enlist ed
    };

    // Build result tables from (dists;ids) pairs
    results:{[data;distCol;indexOnly;emptyResult;distsIds]
        dists:distsIds 0;
        ids:distsIds 1;
        if[0=count ids; :emptyResult];
        if[indexOnly; :([]idx:ids;dist:dists)];
        (data ids),'flip enlist[distCol]!enlist dists
    }[data;distCol;indexOnly]'[
        emptyResult[tMeta;distCol;indexOnly;0<count filterIds] each idxNames;
        rawResults];

    // Single index: return directly
    if[1=count results; :.aiu.ok first results];
    // Multiple indexes: merge via RRF or weighted RRF
    // AIS-520: a side with no candidates (a bm25 query whose tokens the
    // corpus never saw; a filter that matches nothing) arrives as a generic
    // () which .ai.hybrid.rrf/wrrf signal 'type on, where a typed `long$()
    // they take as "contributes nothing" — so every side is cast, the
    // weights stay aligned to the sides as given, and every side empty
    // fuses to no rows (the single-index verdict) — the vendor hands that
    // back as a generic () too, which would slice data to (), so the merged
    // ids are typed on the way out as well
    idLists:{$[98h=type x;exec i from x;`long$x 1]} each rawResults;
    wrrfConst:.aiu.i.dget[opts;`wrrfConst;60];
    merged:`long$$[0<count weights;
        .ai.hybrid.wrrf[idLists;weights;wrrfConst];
        .ai.hybrid.rrf[idLists;wrrfConst]];
    topIds:$[n<count merged;n#merged;merged];
    rrfResult:data topIds;
    // Add __distance column (null floats) for schema consistency with single-index results
    rrfResult:rrfResult,'flip enlist[distCol]!enlist (count topIds)#0n;
    .aiu.ok rrfResult};

// Batch search: multiple queries against a single index
// Returns list of result tables (one per query)
.aiu.batchSearch:{[params]
    if[count e:.aiu.i.paramErr[params;`table`index`vectors]; :.aiu.err e];
    .aiu.i.requireAI[];
    db:.aiu.i.dget[params;`database;`default];
    tbl:params`table;
    if[not db in key .aiu.registry; :.aiu.err "database ",string[db]," does not exist"];
    if[not tbl in key .aiu.registry db; :.aiu.err "Table name is not found"];
    tMeta:.aiu.registry[db][tbl];
    data:tMeta`data;
    idxName:params`index;
    queries:params`vectors;
    n:.aiu.i.dget[params;`n;10];
    // AIS-378: n is an INTEGER ATOM (short/int/long). The old check was
    // `(abs type n) in 5 6 7 8 9h`, which admitted a float (2.5, and the
    // integral 100f/100e too — the trigger is the type, so rounding was never
    // the fix) and a long VECTOR (abs type 3 4 5j is 7h as well, despite the
    // "atom" in the message); both then signalled a raw 'type deeper down,
    // out of the public function. n<1 is checked after the type, as before.
    if[not (type n) in -5 -6 -7h; :.aiu.err "n must be a numeric atom"];
    if[n<1; :.aiu.err "n must be >= 1"];
    if[not 0h=type queries; :.aiu.err "vectors must be a list of query vectors"];
    // AIS-385: same contract as .aiu.search, over EVERY query in the batch —
    // the message names the first offender, not the first query. Zero queries
    // has no width to check and falls through to the AIS-382 empty-result path.
    if[count e:.aiu.i.widthOne[tMeta;idxName;queries]; :.aiu.err e];
    opts:.aiu.i.dget[params;`options;()!()];
    // AIS-452: same contract as .aiu.search — the dictionary's shape first
    if[count e:.aiu.i.optionsErr opts; :.aiu.err e];
    distCol:.aiu.i.dget[opts;`distanceColumn;`$"__distance"];
    // AIS-421: same contract as .aiu.search — checked once at the entry,
    // before the vectorized and the per-query partitioned dispatch alike
    if[not .aiu.i.distColOk distCol; :.aiu.err .aiu.i.DISTCOLERR];
    // AIS-452: and the same three knobs, one index named in this call
    if[count e:.aiu.i.searchOptsErr[opts;1]; :.aiu.err e];
    // AIS-513: the score surface is .aiu.search's (one query, one candidate
    // set); refused here by name once the type rule above has passed
    if[.aiu.i.dget[opts;`scores;0b]; :.aiu.err "options.scores is a .aiu.search option; batchSearch does not take it"];
    indexOnly:.aiu.i.dget[opts;`indexOnly;0b];
    filterIds:.aiu.i.dget[opts;`filter;()];
    // AIS-303: same contract as .aiu.search — validated and normalised once,
    // before the vectorized and the per-query partitioned dispatch alike
    if[not .aiu.i.filterOk filterIds; :.aiu.err .aiu.i.FILTERERR];
    filterIds:.aiu.i.normFilter filterIds;
    if[count e:.aiu.i.knobErr[]; :.aiu.err e];
    // AIS-513 C1: every query of a bm25 batch is a non-empty long vector,
    // checked as it is (each element reaches the vendor as it is); an
    // unknown index has no type and is left to the resolution below
    if[`bm25=.aiu.i.idxTypeOf[tMeta;idxName];
        if[count e:.aiu.i.bm25QueriesErr[idxName;queries]; :.aiu.err e]];
    isPartitioned:.aiu.i.isPartitioned[db;tbl];
    // AIS-116: an empty per-query result is TYPED (schema cols + distance
    // col), the same shape .aiu.search's emptyResult returns — not ([])
    // AIS-434: and where there are no rows to slice at all, from the schema
    // — the same shape .aiu.query and .aiu.search now return
    empt:.aiu.i.emptyRows tMeta;
    // AIS-443: and the distance column takes the element type this index
    // type produces, the same one a result with rows carries
    ed:.aiu.i.emptyDist[tMeta;idxName;0<count filterIds];
    fmt:{[data;empt;ed;distCol;indexOnly;r] dists:r 0; ids:r 1;
        if[0=count ids;
            if[indexOnly; :([]idx:`long$();dist:ed)];
            :$[0<count cols empt;
                empt,'flip enlist[distCol]!enlist ed;
                empt]];
        if[indexOnly;:([]idx:ids;dist:dists)];
        (data ids),'flip enlist[distCol]!enlist dists};
    // Non-partitioned: vectorized dispatch
    if[not isPartitioned;
        idxObjs:tMeta`indexObjects;
        // AIS-442: the index is resolved the way .aiu.search resolves it —
        // the schema's index DEFINITIONS first, the built OBJECTS second.
        // A table with no rows has no index objects (never built, or dropped
        // with the last row) while its definitions stand, so looking only in
        // the objects refused "index <name> not found" for the very table and
        // name .aiu.search answers with a typed empty result: one table, one
        // index, two verdicts. A name that is neither defined nor built is
        // still refused, and still by name.
        idxDefs:tMeta`indexes;
        definedIdxNames:$[0<count idxDefs;idxDefs[;`name];`$()];
        if[not idxName in definedIdxNames,key idxObjs;
            :.aiu.err "index ",string[idxName]," not found"];
        rawResults:$[idxName in key idxObjs;
            .aiu.i.batchSearchIndex[data;idxObjs idxName;queries;n;filterIds];
            // defined but not built: there is nothing to match, so every
            // query gets the empty pair .aiu.i.searchOneIndex hands
            // .aiu.search in the same state (which warns there too), and fmt
            // turns each into the typed empty result
            [.aiu.log[`WARN;`batchSearch;"index ",string[idxName]," not found"];
             (count queries)#enlist (();())]];
        :.aiu.ok fmt[data;empt;ed;distCol;indexOnly] each rawResults];
    // Partitioned: per-query via searchOneIndex (each needs partition-merge)
    ctx:`db`tbl`data`isPartitioned`n`filterIds`targetParts!(db;tbl;data;1b;n;filterIds;$[`partitions in key opts;(),opts`partitions;()]);
    rawResults:.aiu.i.peachGuard[.aiu.i.searchOneIndex[ctx;idxName;];queries];
    .aiu.ok fmt[data;empt;ed;distCol;indexOnly] each rawResults};

// Rebuild partData from unified data after update/delete
.aiu.i.syncPartData:{[db;tbl;data]
    tMeta:.aiu.registry[db][tbl];
    partCol:tMeta`partitionColumn;
    parts:distinct data partCol;
    {[db;tbl;partCol;data;pv]
        pdata:![data where data[partCol]=pv;();0b;enlist partCol];
        .[`.aiu.registry;(db;tbl;`partData;pv);:;pdata];
    }[db;tbl;partCol;data] each parts;
    oldParts:key tMeta`partData;
    gone:oldParts except parts;
    if[0<count gone;
        {[db;tbl;pv]
            .[`.aiu.registry;(db;tbl;`partData);_;pv];
            if[pv in key .aiu.registry[db][tbl][`partIndexes];
                .[`.aiu.registry;(db;tbl;`partIndexes);_;pv]];
        }[db;tbl] each gone];
    .aiu.i.rebuildUnified[db;tbl];
    .aiu.i.rebuildAllPartIndexes[db;tbl]};

// AIS-139 F4: an update touching a column that carries a vector index must
// be a generic list of numeric vectors (one per matched row) with the
// index's dims and no NaN/Inf — mirrors insertData's guards. Checked
// BEFORE any mutation: the old broadcast rule scattered a bare vector's
// atoms across the matched rows' embedding cells, wrote the corruption to
// the registry, then died in rebuild with no rollback.
.aiu.i.validateUpdateEmbeddings:{[idxDefs;colMap;nUpd]
    ok:`valid`error!(1b;"");
    if[0=count idxDefs; :ok];
    vecDefs:idxDefs where idxDefs[;`type] in `flat`hnsw`ivf`ivfpq`qFlat;
    if[0=count vecDefs; :ok];
    errs:{[colMap;nUpd;idx]
        c:idx`column;
        if[not c in key colMap; :""];
        v:colMap c;
        cs:string c;
        if[not 0h=type v;
            :"column '",cs,"' carries a vector index: pass a list of numeric vectors, one per matched row (enlist the vector for a single row)"];
        if[not nUpd=count v;
            :"column '",cs,"': ",string[count v]," vectors for ",string[nUpd]," matched rows"];
        if[not all (type each v) in 8 9h;
            :"column '",cs,"' vectors must be float or real vectors"];
        prm:.aiu.i.dget[idx;`params;()!()];
        if[(99h=type prm) and `dims in key prm;
            if[not all prm[`dims]=count each v;
                :"embedding dimension mismatch for column '",cs,"': expected ",string prm`dims]];
        vv:.aiu.i.validateVectors v;
        if[not vv`valid; :"invalid vectors in column '",cs,"': ",vv`error];
        ""}[colMap;nUpd] each vecDefs;
    errs:errs where 0<count each errs;
    $[0<count errs;`valid`error!(0b;first errs);ok]};

// AIS-444 (the AIS-439 pattern on the OTHER write entry point): what
// `columns` may BE, asked once, at the entry of .aiu.updateData, before
// anything is read out of it. Answers "" for the one documented shape — a
// non-empty dictionary keyed by symbols, column name -> value — and an
// error message naming the PARAMETER and the q type it got for everything
// else.
//
// Before this, every line below the entry read `columns` as that
// dictionary without ever asking: `key colMap` against the table's own
// columns, `value colMap` through the AIS-266 value rules, and
// `flip (key colMap;value colMap)` into the amend. A caller who handed it
// anything else got a RAW 'type out of a public function — the one thing
// AIS-140 F13 forbids — for a string, a vector, the identity, a lambda and
// a keyed table alike; and a symbol ATOM, the one wrong shape `key` does
// not signal on, ran the whole update and came back with "update failed,
// rolled back: sym", a message that echoes the caller's value and explains
// nothing (all six measured 10 Sep 2026).
//
// The check is about the CONTAINER only. What the dictionary's VALUES may
// be is the AIS-266/AIS-139 F4 rule set — an atom broadcasts across the
// matched rows, a simple list is ONE cell value repeated, a generic list
// is one value per matched row — and those stay exactly where they are,
// below this line, along with the AIS-140 F13 "column(s) not found" check.
// A shape that is fine here can still be refused there, by a message that
// names the column rather than the parameter, and it must be: this guard
// pre-empts nothing.
//
// Refused, not normalised, for the three near-miss shapes:
//   - a KEYED TABLE, because AIS-439 measured that it is the one shape
//     that can carry a column name TWICE (`([a:1 2]a:3 4)`), which no
//     splay can hold, and because `key` of one is a table, not names;
//   - a ONE-ROW TABLE, because reading a column set out of it needs a
//     silent `first` that guesses which row the caller meant;
//   - an EMPTY dictionary, because the old behaviour ran the whole update
//     — matched every row, amended nothing, re-persisted the table — and
//     acked `rowsUpdated` = the ROW COUNT, a lie about work never done.
// The type goes in the message because these shapes sit close together on
// the wire: a caller who sees "got type 99h, a keyed table" knows what
// they sent, which "type" never told them. `string type c` renders an
// atom's negative type as-is (-11h), so the atom/vector distinction
// survives into the message too.
//
// AIS-444 QA F1: a q dictionary may REPEAT a key — `` (`v`v)!(9f;8f) `` is
// a legal, symbol-keyed, non-empty dictionary — and the update ran it
// silently: `flip (key colMap;value colMap)` amends the column twice, so
// the LAST value wins and the ack still says `rowsUpdated` = every matched
// row, as if both had been honoured. A caller who asked for two different
// values for one column was never told one was discarded. It is the same
// defect AIS-439's QA round found on the payload side (a keyed table
// repeating a column name), and it is refused here for the same reason: a
// column map that names a column twice does not say what the caller wants.
// Python cannot produce it (dict keys are unique), q and a hand-built IPC
// payload can. Found by this ticket's own QA round, 10 Sep 2026.
.aiu.i.columnsShapeErr:{[c]
    what:"";
    if[99h=type c;
        k:key c;
        what:$[98h=type k;      "a keyed table";
                0=count k;      "an empty dictionary";
                not 11h=abs type k; "a dictionary keyed by type ",string[type k],"h";
                ""];
        if[0=count what;
            dup:where 1<count each group k;                / AIS-444 QA F1
            :$[0=count dup;"";
                "columns names the same column more than once: ",
                    (", " sv string dup),
                    " — a column may be set only once per update"]]];
    "columns must be a non-empty symbol-keyed dictionary of column name -> value (got ",
        ($[0=count what;"";what,", "]),"type ",string[type c],"h)"};

.aiu.updateData:{[params]
    if[count e:.aiu.i.paramErr[params;`table`columns]; :.aiu.err e];
    db:.aiu.i.dget[params;`database;`default];
    tbl:params`table;
    if[not db in key .aiu.registry; :.aiu.err "database ",string[db]," does not exist"];
    if[not tbl in key .aiu.registry db; :.aiu.err "Table name is not found"];
    if[count e:.aiu.i.unloadedStubErr[db;tbl]; :.aiu.err e];   / AIS-523
    if[count e:.aiu.i.columnsShapeErr params`columns; :.aiu.err e];   / AIS-444
    colMap:params`columns;
    fltrs:.aiu.i.dget[params;`filter;()];
    data:.aiu.registry[db][tbl][`data];
    // AIS-140 F13: unknown update columns get an envelope, not a raw 'length
    if[98h=type data;
        badCols:(key colMap) except cols data;
        if[0<count badCols;
            :.aiu.err "column(s) not found: ",", " sv string badCols]];
    mask:count[data]#1b;
    if[0<count fltrs;
        fr:.aiu.i.filterRows[data;fltrs];   / AIS-204: envelope, never a signal
        if[not fr 0; :.aiu.err fr 1];
        mask:fr 1];
    updIdx:where mask;
    nUpd:count updIdx;
    if[0=nUpd; :.aiu.ok enlist[`rowsUpdated]!enlist 0];
    // AIS-139 F4: reject malformed indexed-embedding updates before mutating
    idxDefs:.aiu.i.dget[.aiu.registry[db][tbl];`indexes;()];
    ev:.aiu.i.validateUpdateEmbeddings[idxDefs;colMap;nUpd];
    if[not ev`valid; :.aiu.err ev`error];
    // AIS-266: a GENERIC list is the only per-row form — one value per
    // matched row — so its count must be nUpd; refused before any mutation
    // (the amend would signal 'length inside the protected eval and roll
    // back, but without naming the column or the count)
    badLen:(key colMap) where {[m;n;c] v:m c; (0h=type v) and not n=count v}[colMap;nUpd] each key colMap;
    if[0<count badLen;
        :.aiu.err "column(s) ",(", " sv string badLen),": a generic list is one value per matched row — got ",
            (", " sv string count each colMap badLen)," values for ",string[nUpd]," matched rows (wrap a single value with enlist for one row)"];
    // AIS-511: an update that EMPTIES a bm25 token cell is refused by name
    // before the stage-and-swap — the rebuild inside it rolled back
    // correctly, but as "update failed, rolled back: length", naming
    // nothing. One column at a time in the AIS-266 value forms: a generic
    // list is one cell per matched row, anything else is ONE cell.
    if[0<count idxDefs;
        bmDefs:idxDefs where `bm25=idxDefs[;`type];
        bmDefs:bmDefs where bmDefs[;`column] in key colMap;
        bmErrs:{[m;idx] c:idx`column; v:m c;
            .aiu.i.emptyTokenRowErr[flip enlist[c]!enlist $[0h=type v;v;enlist v];enlist idx]}[colMap] each bmDefs;
        bmErrs:bmErrs where 0<count each bmErrs;
        if[0<count bmErrs; :.aiu.err first bmErrs]];
    // Mirror insertData: coerce float(9h) vectors to real(8h) on vector-indexed columns
    if[0<count idxDefs;
        vecCols:distinct (idxDefs where idxDefs[;`type] in `flat`hnsw`ivf`ivfpq`qFlat)[;`column];
        colMap:{[m;c] $[(c in key m) and any 9h=type each m c;@[m;c;{{"e"$x} each x}];m]}/[colMap;vecCols inter key colMap]];
    // AIS-139 F4 stage-and-swap: snapshot the registry entry, run
    // mutate + sync + rebuild under protected eval, restore the snapshot on
    // ANY failure — a rebuild error can never leave a half-updated table
    snap:.aiu.registry[db][tbl];
    isPart:.aiu.i.isPartitioned[db;tbl];
    ok:@[{[x]
        db:x 0;tbl:x 1;data:x 2;updIdx:x 3;colMap:x 4;
        // Materialize mapped columns before in-place update (splayed tables reject @[tbl;col;f])
        if[any {77h=type x} each data cols data; data:0!select from data];
        // AIS-266 broadcast rule: an ATOM repeats across the matched rows; a
        // SIMPLE list (char vector, numeric vector, ...) is ONE cell value
        // repeated per row; a GENERIC list is one value per row (count
        // checked above). The old $[0h=type v;v;n#v] cycled a simple list
        // across the rows — "zed" on one row stored "z", on two rows
        // ("z";"e") — and acked success.
        data:{[d;ix;cv] c:cv 0;v:cv 1;n:count ix;
            @[d;c;@[;ix;:;$[0h=type v;v;0>type v;n#v;n#enlist v]]]}[;updIdx]/[data;flip (key colMap;value colMap)];
        .[`.aiu.registry;(db;tbl;`data);:;data];
        $[x 5;
            [.aiu.i.syncPartData[db;tbl;data];.aiu.i.rebuildAllPartIndexes[db;tbl]];
            .aiu.rebuildIndexes[db;tbl]];
        1b};(db;tbl;data;updIdx;colMap;isPart);{[e](0b;e)}];
    if[not 1b~ok;
        .[`.aiu.registry;(db;tbl);:;snap];
        :.aiu.err "update failed, rolled back: ",last ok];
    inMemory:.aiu.i.dget[.aiu.registry[db][tbl];`inMemory;0b];
    pRes:$[inMemory;.aiu.ok`skip;.aiu.persistTable[db;tbl]];
    .aiu.ok `rowsUpdated`persisted!(nUpd;.aiu.i.persistedFlag pRes)};

.aiu.deleteData:{[params]
    if[count e:.aiu.i.paramErr[params;`table]; :.aiu.err e];
    db:.aiu.i.dget[params;`database;`default];
    tbl:params`table;
    if[not db in key .aiu.registry; :.aiu.err "database ",string[db]," does not exist"];
    if[not tbl in key .aiu.registry db; :.aiu.err "Table name is not found"];
    if[count e:.aiu.i.unloadedStubErr[db;tbl]; :.aiu.err e];   / AIS-523
    fltrs:.aiu.i.dget[params;`filter;()];
    isPartitioned:.aiu.i.isPartitioned[db;tbl];
    data:.aiu.registry[db][tbl][`data];
    if[0=count fltrs;
        .[`.aiu.registry;(db;tbl;`data);:;0#data];
        .[`.aiu.registry;(db;tbl;`rowCount);:;0j];
        // Clear index objects too: leaving them referencing the deleted rows
        // made search signal and made the next insert extend a graph over
        // vanished data. Empty indexObjects routes the next insert through
        // the full-rebuild path.
        .[`.aiu.registry;(db;tbl;`indexObjects);:;(`symbol$())!()];
        if[isPartitioned;
            .[`.aiu.registry;(db;tbl;`partData);:;()!()];
            .[`.aiu.registry;(db;tbl;`partIndexes);:;()!()];
            .[`.aiu.registry;(db;tbl;`partRows);:;(`symbol$())!()]];
        // AIS-135: a full delete on ANY persisted table must persist the
        // empty image — skipping the write left the on-disk splay intact
        // and a restart resurrected every deleted row. walMode additionally
        // truncates the log inside persistTable (AIS-132 compaction point).
        inMemory:.aiu.i.dget[.aiu.registry[db][tbl];`inMemory;0b];
        pRes:$[inMemory;.aiu.ok`skip;.aiu.i.persistTableCore[db;tbl;1b]];
        :.aiu.ok `rowsDeleted`persisted!(count data;.aiu.i.persistedFlag pRes)];
    fr:.aiu.i.filterRows[data;fltrs];   / AIS-204: envelope, never a signal
    if[not fr 0; :.aiu.err fr 1];
    mask:fr 1;
    nDel:`long$sum mask;
    data:data where not mask;
    .[`.aiu.registry;(db;tbl;`data);:;data];
    .[`.aiu.registry;(db;tbl;`rowCount);:;count data];
    inMemory:.aiu.i.dget[.aiu.registry[db][tbl];`inMemory;0b];
    // AIS-135: force the empty-image write on a match-all filter — the
    // plain persistTable skip turned the ack into a false persisted:1b
    if[isPartitioned;
        .aiu.i.syncPartData[db;tbl;data];
        .aiu.i.rebuildAllPartIndexes[db;tbl];
        pRes:$[inMemory;.aiu.ok`skip;.aiu.i.persistTableCore[db;tbl;1b]];
        :.aiu.ok `rowsDeleted`persisted!(nDel;.aiu.i.persistedFlag pRes)];
    .aiu.rebuildIndexes[db;tbl];
    pRes:$[inMemory;.aiu.ok`skip;.aiu.i.persistTableCore[db;tbl;1b]];
    .aiu.ok `rowsDeleted`persisted!(nDel;.aiu.i.persistedFlag pRes)};

// ---- INFO ----

.aiu.getTableInfo:{[params]
    if[count e:.aiu.i.paramErr[params;`table]; :.aiu.err e];
    db:.aiu.i.dget[params;`database;`default];
    tbl:params`table;
    if[not db in key .aiu.registry; :.aiu.err "database ",string[db]," does not exist"];
    if[not tbl in key .aiu.registry db; :.aiu.err "Table name is not found"];
    tMeta:.aiu.registry[db][tbl];
    .aiu.ok `database`table`rowCount`schema`indexes`partitionColumn`indexNames`inMemory`walMode!(db;tbl;tMeta`rowCount;tMeta`schema;tMeta`indexes;tMeta`partitionColumn;(key tMeta`indexObjects) til count key tMeta`indexObjects;.aiu.i.dget[tMeta;`inMemory;0b];.aiu.i.dget[tMeta;`walMode;0b])};

// ---- AIS-515: the index accessor — a description, never the object ----
//
// No public function accepts an index object back, so the only use of a raw
// hnsw/ivf handle is calling the vendor module directly — the bypass this
// accessor exists to close. It returns per-index facts (type, column,
// metric, dims, the def's params, whether an object exists, the effective
// efSearch/nprobe the next search uses, the effective mmapLevel, the rows
// the object covers, its segment count, the partitions holding an object)
// and its byte size is independent of the row count (pinned in section 303).
.aiu.i.emptyIdxInfo:flip `name`type`column`metric`dims`params`built`efSearch`nprobe`mmapLevel`rowsCovered`segments`partitions!(`symbol$();`symbol$();`symbol$();`symbol$();`long$();();`boolean$();`long$();`long$();`long$();`long$();`long$();());
.aiu.i.idxDescribe:{[tMeta;d]
    nm:d`name; typ:d`type;
    prm:.aiu.i.dget[d;`params;()!()]; if[not 99h=type prm; prm:()!()];
    ios:tMeta`indexObjects; pis:tMeta`partIndexes;
    pvs:`symbol$(); if[0<count key pis; pvs:key[pis] where {[pis;nm;pv] nm in key pis pv}[pis;nm] each key pis];
    objs:$[nm in key ios;enlist ios nm;()],{[pis;nm;pv] pis[pv] nm}[pis;nm] each pvs;
    built:0<count objs;
    o:$[built;first objs;()!()];
    pick:{[o;prm;k;dflt] $[k in key o;o k;k in key prm;prm k;dflt]};
    dims:`long$pick[o;prm;`dims;0N];
    metric:$[typ=`bm25;`;pick[o;prm;`metric;`]];
    efs:`long$$[typ=`hnsw;pick[o;prm;`efSearch;0N];0N];
    npb:`long$$[typ in `ivf`ivfpq;pick[o;prm;`nprobe;0N];0N];
    mml:`long$$[typ=`hnsw;.aiu.i.mmapLevelFor d;0N];
    covered:`long$$[not built;0;typ=`hnsw;sum {`long$.aiu.i.dget[x;`tailWM;0]} each objs;
        0=count pvs;tMeta`rowCount;sum {count x} each tMeta[`partRows] pvs];
    segs:`long$$[typ=`hnsw;sum {1+count .aiu.i.dget[x;`segs;()]} each objs;count objs];
    `name`type`column`metric`dims`params`built`efSearch`nprobe`mmapLevel`rowsCovered`segments`partitions!(nm;typ;d`column;metric;dims;prm;built;efs;npb;mml;covered;segs;pvs til count pvs)};
.aiu.getIndexInfo:{[params]
    if[count e:.aiu.i.paramErr[params;`table]; :.aiu.err e];
    db:.aiu.i.dget[params;`database;`default];
    tbl:params`table;
    if[not db in key .aiu.registry; :.aiu.err "database ",string[db]," does not exist"];
    if[not tbl in key .aiu.registry db; :.aiu.err "Table name is not found"];
    tMeta:.aiu.registry[db][tbl];
    defs:tMeta`indexes;
    nms:$[0=count defs;`symbol$();defs[;`name]];
    if[`index in key params; if[not params[`index] in nms; :.aiu.err "index not found: ",string params`index]];
    rows:$[0=count defs;.aiu.i.emptyIdxInfo;.aiu.i.idxDescribe[tMeta] each {x} each defs];   / same keys every row: each gives a table
    want:.aiu.i.dget[params;`index;`];   / bound outside the select: `params` inside it would be the COLUMN
    .aiu.ok $[null want;rows;first select from rows where name=want]};

.aiu.getDatabaseInfo:{[params]
    if[count e:.aiu.i.paramErr[params;`$()]; :.aiu.err e];
    db:.aiu.i.dget[params;`database;`default];
    if[not db in key .aiu.registry; :.aiu.err "database ",string[db]," does not exist"];
    tbls:key .aiu.registry db;
    infos:{[db;t] (.aiu.getTableInfo `database`table!(db;t))`result}[db] each tbls;
    .aiu.ok `database`tables!(db;infos)};

.aiu.getAllDatabasesInfo:{[params]
    dbs:key .aiu.registry;
    infos:{(.aiu.getDatabaseInfo enlist[`database]!enlist x)`result} each dbs;
    .aiu.ok infos};

// ---- CONVENIENCE WRAPPERS ----

.aiu.normalize:{.ai.flat.normalize x};

.aiu.quickCreate:{[tblName;dims;metric]
    sc1:`name`type!(`id;`j);
    sc2:`name`type!(`embeddings;`E);
    idxP:`dims`M`efConstruction`metric!(dims;32;64;metric);
    .aiu.createTable `database`table`schema`indexes!(`default;tblName;(sc1;sc2);enlist `name`column`type`params!(`hnsw_idx;`embeddings;`hnsw;idxP))};

// quickCreate with in-memory option (4-arg form)
.aiu.quickCreateMem:{[tblName;dims;metric;inMemory]
    sc1:`name`type!(`id;`j);
    sc2:`name`type!(`embeddings;`E);
    idxP:`dims`M`efConstruction`metric!(dims;32;64;metric);
    prm:`database`table`schema`indexes!(`default;tblName;(sc1;sc2);enlist `name`column`type`params!(`hnsw_idx;`embeddings;`hnsw;idxP));
    if[inMemory; prm[`inMemory]:1b];
    .aiu.createTable prm};

.aiu.quickInsert:{[tblName;ids;embeddings]
    .aiu.insertData `database`table`payload!(`default;tblName;([]id:ids;embeddings:embeddings))};

.aiu.quickSearch:{[tblName;queryVec;n]
    .aiu.search `database`table`vectors`n!(`default;tblName;enlist[`hnsw_idx]!enlist enlist queryVec;n)};

// ---- TIME SERIES SEARCH (TSS) ----

.aiu.i.tssCore:{[ts;query;k;opts] res:.ai.tss.tss[ts;query;k;opts]; rm:$[99h=type opts;.aiu.i.dget[opts;`returnMatches;0b];0b]; $[rm;.aiu.ok `distances`indexes`matches!(res 0;res 1;res 2);.aiu.ok `distances`indexes!(res 0;res 1)]};

// Table-aware TSS search: params dict with `table`column`query`k`options`database
.aiu.tssSearch:{[params]
    if[count e:.aiu.i.paramErr[params;`table]; :.aiu.err e];
    .[{[params]
        db:.aiu.i.dget[params;`database;`default];
        tbl:params`table;
        col:params`column;
        query:params`query;
        k:params`k;
        opts:.aiu.i.dget[params;`options;::];
        optsD:$[99h=type opts;opts;()!()];
        ts:.aiu.i.extractColumnPart[db;tbl;col;optsD];
        coreOpts:$[99h=type opts;(enlist`partition) _ opts;::];
        r:.aiu.i.tssCore[ts;query;k;coreOpts];
        if[not r`success; :r];
        // Enrich with rows from table (use partition data if specific partition requested)
        idxs:(r`result)`indexes;
        isPart:.aiu.i.isPartitioned[db;tbl];
        hasPart:isPart and `partition in key optsD;
        srcData:$[hasPart;.aiu.registry[db][tbl][`partData][optsD`partition];.aiu.registry[db][tbl][`data]];
        // AIS-115: concatenated-series positions -> unified-view positions
        if[isPart and not hasPart; idxs:.aiu.i.concatToUnified[db;tbl;idxs]];
        r[`result;`rows]:srcData idxs;
        r
    };enlist params;.aiu.err]};

.aiu.i.tssDistCore:{[ts;query;opts] .aiu.ok .ai.tss.tssdist[ts;query;opts]};

// Table-aware TSS distance profile: params dict with `table`column`query`options`database
.aiu.tssDist:{[params]
    if[count e:.aiu.i.paramErr[params;`table]; :.aiu.err e];
    .[{[params]
        db:.aiu.i.dget[params;`database;`default];
        tbl:params`table;
        col:params`column;
        query:params`query;
        opts:.aiu.i.dget[params;`options;::];
        optsD:$[99h=type opts;opts;()!()];
        ts:.aiu.i.extractColumnPart[db;tbl;col;optsD];
        coreOpts:$[99h=type opts;(enlist`partition) _ opts;::];
        .aiu.i.tssDistCore[ts;query;coreOpts]
    };enlist params;.aiu.err]};

// ---- DYNAMIC TIME WARPING (DTW) ----

.aiu.i.dtwCore:{[ts;query;k;window;opts] res:.ai.dtw.search[ts;query;k;window;opts]; rm:$[99h=type opts;.aiu.i.dget[opts;`returnMatches;0b];0b]; $[rm;.aiu.ok `distances`indexes`matches!(res 0;res 1;res 2);.aiu.ok `distances`indexes!(res 0;res 1)]};

.aiu.i.dtwFilterCore:{[ts;query;k;window;cutoff;opts] res:.ai.dtw.filterSearch[ts;query;k;window;cutoff;opts]; rm:$[99h=type opts;.aiu.i.dget[opts;`returnMatches;0b];0b]; $[rm;.aiu.ok `distances`indexes`matches!(res 0;res 1;res 2);.aiu.ok `distances`indexes!(res 0;res 1)]};

.aiu.i.dtwRangeCore:{[ts;query;window;cutoff;opts] res:.ai.dtw.searchRange[ts;query;window;cutoff;opts]; rm:$[99h=type opts;.aiu.i.dget[opts;`returnMatches;0b];0b]; $[rm;.aiu.ok `distances`indexes`matches!(res 0;res 1;res 2);.aiu.ok `distances`indexes!(res 0;res 1)]};

// Table-aware DTW search: params dict with `table`column`query`k`options`database
// Options: window (required), overlap, returnMatches, cutoff (triggers filterSearch), mode:`range (triggers searchRange)
.aiu.dtwSearch:{[params]
    if[count e:.aiu.i.paramErr[params;`table]; :.aiu.err e];
    .[{[params]
        db:.aiu.i.dget[params;`database;`default];
        tbl:params`table;
        col:params`column;
        query:params`query;
        k:.aiu.i.dget[params;`k;0N];
        opts:.aiu.i.dget[params;`options;::];
        optsD:$[99h=type opts;opts;()!()];
        ts:.aiu.i.extractColumnPart[db;tbl;col;optsD];
        window:.aiu.i.dget[optsD;`window;0.1];
        hasCutoff:`cutoff in key optsD;
        isRange:(`mode in key optsD) and `range~.aiu.i.dget[optsD;`mode;`];
        coreOpts:$[99h=type opts;(`window`cutoff`mode`partition) _ opts;::];
        r:$[hasCutoff and isRange;
            .aiu.i.dtwRangeCore[ts;query;window;optsD`cutoff;coreOpts];
           hasCutoff;
            .aiu.i.dtwFilterCore[ts;query;k;window;optsD`cutoff;coreOpts];
           // default
            .aiu.i.dtwCore[ts;query;k;window;coreOpts]];
        if[not r`success; :r];
        // Enrich with rows from table (use partition data if specific partition requested)
        idxs:(r`result)`indexes;
        isPart:.aiu.i.isPartitioned[db;tbl];
        hasPart:isPart and `partition in key optsD;
        srcData:$[hasPart;.aiu.registry[db][tbl][`partData][optsD`partition];.aiu.registry[db][tbl][`data]];
        // AIS-115: concatenated-series positions -> unified-view positions
        if[isPart and not hasPart; idxs:.aiu.i.concatToUnified[db;tbl;idxs]];
        r[`result;`rows]:srcData idxs;
        r
    };enlist params;.aiu.err]};

// ---- FUZZY STRING MATCHING ----

.aiu.i.fuzzySearchCore:{[data;query;k;metric] res:.ai.fuzzy.search[data;query;k;metric]; .aiu.ok `distances`indexes`matches!(res 0;res 1;res 2)};

// Table-aware fuzzy search: params dict with `table`column`query`k`options`database
// For partitioned tables: cross-partition merge by distance ascending
.aiu.fuzzySearch:{[params]
    if[count e:.aiu.i.paramErr[params;`table]; :.aiu.err e];
    .[{[params]
        db:.aiu.i.dget[params;`database;`default];
        tbl:params`table;
        col:params`column;
        query:params`query;
        k:params`k;
        opts:.aiu.i.dget[params;`options;::];
        optsD:$[99h=type opts;opts;()!()];
        metric:.aiu.i.dget[optsD;`metric;`levenshtein];
        isPart:.aiu.i.isPartitioned[db;tbl];
        $[isPart and not `partition in key optsD;
            // Cross-partition merge
            [pd:.aiu.registry[db][tbl][`partData];
             prws:.aiu.registry[db][tbl][`partRows];
             pvs:key pd;
             // Collect results from each partition; partition-local hits map
             // to unified-view positions via partRows (AIS-115)
             partResults:{[pd;prws;col;query;k;metric;pv]
                 pdata:pd pv;
                 pcol:pdata col;
                 r:.aiu.i.fuzzySearchCore[pcol;query;k;metric];
                 // AIS-443: a partition whose scan failed contributes an
                 // EMPTY result to the merge below — in the SUCCESS shape.
                 // Three untyped () made the merged answer's distances,
                 // indexes and matches generic empties whenever every
                 // partition failed (and `rows`, indexed by the untyped
                 // ids, stopped being the table), so the caller's own
                 // shape check saw a different result for zero matches
                 // than for one.
                 if[not r`success; :`distances`indexes`matches!(`float$();`long$();())];
                 res:r`result;
                 `distances`indexes`matches!(res`distances;prws[pv] res`indexes;res`matches)
             }[pd;prws;col;query;k;metric] each pvs;
             allDists:raze partResults@\:`distances;
             allIdxs:raze partResults@\:`indexes;
             allMatches:raze partResults@\:`matches;
             // Global sort by distance ascending, take top-k
             ord:iasc allDists;
             nTake:k&count ord;
             topOrd:nTake#ord;
             res:`distances`indexes`matches!(allDists topOrd;allIdxs topOrd;allMatches topOrd);
             data:.aiu.registry[db][tbl][`data];
             res[`rows]:data allIdxs topOrd;
             .aiu.ok res];
          // Non-partitioned (or explicit partition)
          [colData:.aiu.i.extractColumnPart[db;tbl;col;optsD];
           r:.aiu.i.fuzzySearchCore[colData;query;k;metric];
           if[not r`success; :r];
           idxs:(r`result)`indexes;
           isPart:.aiu.i.isPartitioned[db;tbl];
           hasPart:isPart and `partition in key optsD;
           srcData:$[hasPart;.aiu.registry[db][tbl][`partData][optsD`partition];.aiu.registry[db][tbl][`data]];
           r[`result;`rows]:srcData idxs;
           r]]
    };enlist params;.aiu.err]};

.aiu.i.fuzzyDistCore:{[data;query;metric] .aiu.ok .ai.fuzzy.dist[data;query;metric]};

// Table-aware fuzzy distance: params dict with `table`column`query`options`database
.aiu.fuzzyDist:{[params]
    if[count e:.aiu.i.paramErr[params;`table]; :.aiu.err e];
    .[{[params]
        db:.aiu.i.dget[params;`database;`default];
        tbl:params`table;
        col:params`column;
        query:params`query;
        opts:.aiu.i.dget[params;`options;::];
        optsD:$[99h=type opts;opts;()!()];
        metric:.aiu.i.dget[optsD;`metric;`levenshtein];
        colData:.aiu.i.extractColumnPart[db;tbl;col;optsD];
        .aiu.i.fuzzyDistCore[colData;query;metric]
    };enlist params;.aiu.err]};

// ---- ANOMALY DETECTION ----

.aiu.i.anomalyCore:{[ts;m;sp;opts] hasBsf:$[99h=type opts;.aiu.i.dget[opts;`bsf;0b];0b]; res:.ai.tss.anomaly[ts;m;sp;opts]; $[hasBsf;.aiu.ok `profile`bsf!(res 0;res 1);.aiu.ok res]};

// Table-aware anomaly detection: params dict with `table`column`m`sp`options`database
.aiu.anomaly:{[params]
    if[count e:.aiu.i.paramErr[params;`table]; :.aiu.err e];
    .[{[params]
        db:.aiu.i.dget[params;`database;`default];
        tbl:params`table;
        col:params`column;
        m:params`m;
        sp:params`sp;
        opts:.aiu.i.dget[params;`options;::];
        optsD:$[99h=type opts;opts;()!()];
        ts:.aiu.i.extractColumnPart[db;tbl;col;optsD];
        coreOpts:$[99h=type opts;(enlist`partition) _ opts;::];
        .aiu.i.anomalyCore[ts;m;sp;coreOpts]
    };enlist params;.aiu.err]};

// Anomaly incremental stays raw (not table-aware)
.aiu.i.anomalyiCore:{[ts;m;bsf;opts] res:.ai.tss.anomalyi[ts;m;bsf;opts]; .aiu.ok `distance`bsf!(res 0;res 1)};
.aiu.anomalyi:{[ts;m;bsf;opts] .[.aiu.i.anomalyiCore;(ts;m;bsf;opts);.aiu.err]};

// ---- HEALTH CHECK ----

.aiu.health:{[params]
    aiLoaded:.aiu.i.aiLoaded;
    regOk:99h=type .aiu.registry;
    rootWritable:1b~@[{hsym[`$1_string[x],"/.__probe__"] set 1b;hdel hsym `$1_string[x],"/.__probe__";1b};.aiu.AIUROOT;0b];
    dbs:key .aiu.registry;
    nDbs:count dbs;
    nTbls:sum {count key .aiu.registry x} each dbs;
    mem:.Q.w[];
    checks:`aiLoaded`registryOk`rootWritable!(aiLoaded;regOk;rootWritable);
    healthy:all value checks;
    // AIS-450: commit next to version, so a running gateway can be asked
    // which build it serves, not just which version string
    .aiu.ok `healthy`checks`databases`tables`memory`version`commit`timestamp!(healthy;checks;nDbs;nTbls;mem;.aiu.VERSION;.aiu.COMMIT;.z.P)};

// ---- GATEWAY DISPATCH ----

.aiu.gwMap:(!). flip (
    (`createDatabase;     `.aiu.createDatabase);
    (`getDatabase;        `.aiu.getDatabase);
    (`listDatabases;      `.aiu.listDatabases);
    (`deleteDatabase;     `.aiu.deleteDatabase);
    (`createTable;        `.aiu.createTable);
    (`getTable;           `.aiu.getTable);
    (`listTables;         `.aiu.listTables);
    (`deleteTable;        `.aiu.deleteTable);
    (`loadTable;          `.aiu.loadTable);
    (`insertData;         `.aiu.insertData);
    (`query;              `.aiu.query);
    (`search;             `.aiu.search);
    (`batchSearch;        `.aiu.batchSearch);
    (`updateData;         `.aiu.updateData);
    (`deleteData;         `.aiu.deleteData);
    (`getTableInfo;       `.aiu.getTableInfo);
    (`getDatabaseInfo;    `.aiu.getDatabaseInfo);
    (`getAllDatabasesInfo; `.aiu.getAllDatabasesInfo);
    (`tssSearch;          `.aiu.i.gwTss);
    (`tssDist;            `.aiu.i.gwTssDist);
    (`dtwSearch;          `.aiu.i.gwDtw);
    (`fuzzySearch;        `.aiu.i.gwFuzzySearch);
    (`fuzzyDist;          `.aiu.i.gwFuzzyDist);
    (`anomaly;            `.aiu.i.gwAnomaly);
    (`anomalyi;           `.aiu.i.gwAnomalyi);
    (`health;             `.aiu.health);
    (`persistTable;       `.aiu.i.gwPersistTable);
    (`recover;            `.aiu.recover);
    (`setIndexParams;     `.aiu.setIndexParams);
    (`getIndexInfo;       `.aiu.getIndexInfo));

// Gateway adapters: table-aware functions take dict params directly
.aiu.i.gwTss:{.aiu.tssSearch x};
.aiu.i.gwTssDist:{.aiu.tssDist x};
.aiu.i.gwDtw:{.aiu.dtwSearch x};
.aiu.i.gwFuzzySearch:{.aiu.fuzzySearch x};
.aiu.i.gwFuzzyDist:{.aiu.fuzzyDist x};
.aiu.i.gwAnomaly:{.aiu.anomaly x};
.aiu.i.gwAnomalyi:{if[count e:.aiu.i.paramErr[x;`$()]; :.aiu.err e]; .aiu.anomalyi[x`ts;x`m;x`bsf;.aiu.i.dget[x;`opts;::]]};
.aiu.i.gwPersistTable:{if[count e:.aiu.i.paramErr[x;`table]; :.aiu.err e]; .aiu.persistTable[.aiu.i.dget[x;`database;`default];x`table]};

.aiu.gw:{[cmd;params]
    if[not cmd in key .aiu.gwMap; :.aiu.err "Unknown command: ",string cmd];
    (value .aiu.gwMap cmd) params};

// ---- GATEWAY SERVE & IPC LOCKDOWN ----

// Connection tracking: handle -> connect time
.aiu.i.clients:(`int$())!`timestamp$();

// Request counter
.aiu.i.reqCount:0j;

// Server state
.aiu.i.serving:0b;
.aiu.i.servePort:0Ni;

// Locked .z.pg: only accepts (.aiu.gw; cmd; params) calls. AIS-136: the
// head may also be the SYMBOL or STRING naming the gateway — the wire form
// pykx and library-less q clients naturally send. The head is validated by
// exact match only and then DISCARDED: dispatch always goes through the
// server's own .aiu.gw; client-supplied input is never valued.
.aiu.i.lockedPg:{
    .aiu.i.reqCount+:1;
    if[not 3=count x; :.aiu.err "only .aiu.gw calls permitted"];
    if[not any (.aiu.gw;`.aiu.gw;".aiu.gw") ~\: x 0;
        :.aiu.err "only .aiu.gw calls permitted"];
    .[.aiu.gw; 1_ x; .aiu.err]};

// Locked .z.ps: same validation, response via neg[.z.w]
.aiu.i.lockedPs:{
    r:.aiu.i.lockedPg x;
    @[{neg[.z.w] x};r;::];
    r};

// AIS-264: the served port answers HTTP and WebSocket as well as q IPC,
// and q's DEFAULT .z.ph evaluates the GET query string — so a lockdown
// of .z.pg/.z.ps alone left `curl 'http://host:PORT/?expr'` as an
// arbitrary-evaluation path (AIS-262 C1, verified). serve therefore
// owns every entry point: GET and POST answer 403 without valuing the
// request, and the WebSocket handshake is refused (q answers 501 when
// .z.ws is undefined — a closing handler would still complete the
// handshake, so the handlers are REMOVED, not replaced). Whatever a
// host process had installed before the first serve is captured and
// put back by stop, including the default .z.ph.
.aiu.i.zNames:`.z.pg`.z.ps`.z.po`.z.pc`.z.ph`.z.pp`.z.ws`.z.wo;
.aiu.i.NOHANDLER:`$"aiu.i.nohandler";   / marker: name was undefined before serve
.aiu.i.hostHandlers:(`$())!();          / .z.* values in place before the first serve
.aiu.i.forbidden:{[x] .h.hn["403 Forbidden";`txt;"forbidden: this port serves .aiu.gw over q IPC only"]};
.aiu.i.lockedPh:.aiu.i.forbidden;
.aiu.i.lockedPp:.aiu.i.forbidden;

.aiu.i.captureHandlers:{[]
    if[0=count .aiu.i.hostHandlers;
        .aiu.i.hostHandlers:.aiu.i.zNames!{@[get;x;{.aiu.i.NOHANDLER}]} each .aiu.i.zNames]};

.aiu.i.dropHandler:{[nm] @[{system "x ",string x};nm;::]};

.aiu.i.restoreHandlers:{[]
    {[nm;v] $[.aiu.i.NOHANDLER~v;.aiu.i.dropHandler nm;nm set v]}'[key .aiu.i.hostHandlers;value .aiu.i.hostHandlers];
    .aiu.i.hostHandlers:(`$())!()};

// Connection open handler
.aiu.i.onPo:{.aiu.i.clients[x]:.z.P};

// Connection close handler
.aiu.i.onPc:{.aiu.i.clients _:x};

// AIS-475 D5: `verbose was read and never used. It now sets the log level
// to `DEBUG for the life of the server: serve saves the level it finds and
// stop puts it back (the captureHandlers/restoreHandlers shape above).
// Saved ONCE -- a re-serve while already verbose must not overwrite the
// saved level with the DEBUG it finds in force -- and verbose 0b (the
// default) changes nothing, so a re-serve without the knob leaves a
// verbose server verbose until stop.
.aiu.i.NOLEVEL:`$"aiu.i.nolevel";        / marker: no level saved (not serving verbose)
.aiu.i.serveSavedLogLevel:.aiu.i.NOLEVEL;

.aiu.i.captureLogLevel:{[]
    if[.aiu.i.NOLEVEL~.aiu.i.serveSavedLogLevel; .aiu.i.serveSavedLogLevel:.aiu.i.logLevel];
    .aiu.i.logLevel:`DEBUG};

.aiu.i.restoreLogLevel:{[]
    if[not .aiu.i.NOLEVEL~.aiu.i.serveSavedLogLevel;
        .aiu.i.logLevel:.aiu.i.serveSavedLogLevel;
        .aiu.i.serveSavedLogLevel:.aiu.i.NOLEVEL]};

.aiu.serve:{[cfg]
    if[(::)~cfg; cfg:()!()];
    port:.aiu.i.dget[cfg;`port;5001i];
    threads:.aiu.i.dget[cfg;`threads;0i];
    verbose:.aiu.i.dget[cfg;`verbose;0b];
    // AIS-475 D5: a boolean atom, refused by name before anything is touched
    if[count e:.aiu.i.boolErr["verbose";verbose]; :.aiu.err e];
    // Warn if threads=0
    if[threads=0;
        .aiu.log[`WARN;`serve;"threads=0: batchSearch peach will degrade to each"]];
    // Capture the host's handlers once (stop puts them back), then own
    // every entry point on the port: IPC, HTTP GET/POST, WebSocket
    .aiu.i.captureHandlers[];
    .z.pg:.aiu.i.lockedPg;
    .z.ps:.aiu.i.lockedPs;
    .z.po:.aiu.i.onPo;
    .z.pc:.aiu.i.onPc;
    .z.ph:.aiu.i.lockedPh;
    .z.pp:.aiu.i.lockedPp;
    .aiu.i.dropHandler each `.z.ws`.z.wo;
    // Configure secondary threads if not already set
    if[threads>0;
        @[{system "s ",string x};threads;{.aiu.log[`WARN;`serve;"failed to set threads: ",x]}]];
    // Open port (idempotent: close existing first if different)
    if[.aiu.i.serving and not .aiu.i.servePort~`int$port;
        @[{system "p 0"};::;::]];
    @[{system "p ",string x};`int$port;{[e] .aiu.log[`ERROR;`serve;"failed to open port: ",e]; '"port open failed: ",e}];
    .aiu.i.serving:1b;
    .aiu.i.servePort:`int$port;
    .aiu.i.clients:(`int$())!`timestamp$();
    // AIS-475 D5: DEBUG from here (the port is open) until stop; a failed
    // port open above leaves the level as it was
    if[verbose; .aiu.i.captureLogLevel[]];
    .aiu.log[`INFO;`serve;"serving on port ",string[port]," with ",string[threads]," threads"];
    .aiu.ok `port`threads!(port;threads)};

.aiu.stop:{[]
    if[.aiu.i.serving;
        @[{system "p 0"};::;::];
        .aiu.i.serving:0b;
        .aiu.i.servePort:0Ni;
        .aiu.i.clients:(`int$())!`timestamp$();
        // AIS-264: hand every handler back to the host (drop what serve
        // installed where the host had none)
        .aiu.i.restoreHandlers[];
        .aiu.log[`INFO;`serve;"server stopped"];
        // AIS-475 D5: the log level verbose displaced, back after the
        // "stopped" line so a verbose server's last line is still seen
        .aiu.i.restoreLogLevel[]];
    .aiu.ok enlist[`stopped]!enlist 1b};

// ---- STARTUP ----
.aiu.i.acquireLock[];
.aiu.i.recover[];
-1 "";
-1 "  ai_utilities.q loaded – KDB.AI-style API over KDB-X AI libs";
-1 "  Namespace: .aiu   |   Data root: ",string .aiu.AIUROOT;
-1 "  Quick start:";
-1 "    .aiu.quickCreate[`docs; 384; `CS]";
-1 "    .aiu.quickInsert[`docs; til 100; {384?1e} each til 100]";
-1 "    .aiu.quickSearch[`docs; 384?1e; 5]";
-1 "";
