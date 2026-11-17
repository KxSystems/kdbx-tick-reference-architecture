# Query API

A validated, schema-aware query surface on the gateway, safe to expose to callers that must
not run arbitrary q: REST adapters, the MCP server, applications. `.api.query` builds
functional selects from checked parameters, `.api.qsql` passes through read-only select/exec
statements after a parse-tree allowlist walk, `.api.meta` describes the tables, and
`.api.compareWindows` compares aggregates across two date windows. Placement comes from the
core's deployment catalog; every entry point ends in `.kxgw.query`, so the API works unchanged
with the core's synchronous dispatch and with query-scaling's deferred-sync dispatch.

## Value to the system

The core GW's `.kxgw.query` evaluates whatever it is given. That is right for trusted q
clients and wrong for anything that forwards user input. This component adds:

- **A structured contract.** Table, target, filters (with typed operators `in`, `within`,
  `gte`, `lte`, `gt`, `lt`, `eq`), columns, group-by and an allowlisted set of aggregation
  functions, all validated against the schema registry before a parse tree is built. String
  literals are cast by column type, so a caller can pass dates and timestamps as text.
- **Placement and partition safety.** A table is only queried on tiers the catalog places it
  on; a historical query on a partitioned table must carry a `date` predicate, which is
  floated to the front for partition pruning; `all` strips the `date` predicate from tiers
  that have no partition column.
- **Read-only q-SQL.** Analysts and LLMs can send ordinary select/exec text; anything that
  evaluates, touches files or handles, mutates, shells out or dispatches by name is rejected
  by a structural allowlist that matches functions by identity, not by name. Functions a
  deployment declares in `.func` or `.analytics` become callable without editing the API.
- **Live discovery.** `.api.tables`, `.api.schema` (with the virtual `date` on partitioned
  tables) and `.api.partitionedTables` let a client (the MCP server's `kdbx://schemas`
  resource) learn the deployment at runtime.
- **Heavy-column hygiene.** `.api.heavyCols` lets a component (dual-mode) keep large vector
  columns off the wire unless a caller asks for them.

Cost: the GW loads the schema files (a few milliseconds at start) and every API call does
validation work before dispatch. There are no new processes or settings.

## What it adds

| | Core alone | With query-api |
| --- | --- | --- |
| Gateway entry points | `.kxgw.query[target;rawQuery]` | + `.api.query`, `.api.qsql`, `.api.meta`, `.api.compareWindows` |
| Registry | — | `.api.tables`, `.api.schema`, `.api.partitionedTables`, `.api.heavyCols` |
| Processes, ports, settings | | none added |

## How it attaches

`scripts/hooks.sh` attaches `src/gw-ext.q` to the GW (`RA_EXT_GW`). At the GW's extension
point it loads the schema files (checked against the catalog), `src/api.q` and
`src/api-cmp.q`, runs `.api.init[]`, and registers `.api.query`, `.api.qsql`, `.api.meta` and
`.api.compareWindows` as gateway entry points (`.kxgw.addEntryPoint`, core 1.2.0).
`.api.validateTarget` accepts whatever `.kxgw.targets` holds, so tiers and targets added by
other components are accepted automatically; `.api.query` on `all` fans out only over the tiers
the catalog places the table on. `.api.tables` lists the queryable tables: every catalog
placement except the staging tables (`.catalog.staging[]`), so `energyRaw` is not advertised
and `.api.meta` / `.api.query` on it answer "Unknown table".

```bash
./core/scripts/startup.sh -e .env -c query-api
./core/scripts/startup.sh -e .env -c query-api,query-scaling -m 2
```

## Mechanics

```q
h:hopen 5013
h (`.api.query; `table`target!(`energy;`rdb))
h (`.api.query; `table`target`where!(`energy;`hdb;(enlist `date)!enlist (enlist `gte)!enlist 2026.01.01))
h (`.api.query; `table`target`by`aggs!(`energy;`rdb;`sym;`avgC`n!((`avg;`consumption);(`count;`i))))
h (`.api.query; `table`target`where!(`energy;`all;(enlist `date)!enlist .z.d))   / tier!result
h (`.api.qsql;  `rdb; "select avg consumption by sym from energy")
h (`.api.qsql;  `all; `rdb`hdb!("select from energy"; "select from energy where date=.z.d-1"))
h (`.api.meta;  (enlist `table)!enlist `energy)
h (`.api.compareWindows; `table`target`dateCol`current`prior`aggs!(`energy;`hdb;`date;(.z.d;.z.d);(.z.d-7;.z.d-1);(enlist `tot)!enlist (`sum;`consumption)))
```

**`.api.query`** validates `table` (registry), `target` (`.kxgw.targets`), placement
(`.catalog.allowed`), the parameter keys themselves (`table target where cols by aggs
includeHeavy`; any other key — `limit`, a typo — is rejected naming it and the allowed set,
never silently ignored), filter columns and operators, projected columns, by columns and
aggregations (`avg sum min max count dev var first last med`, column or `i`), then requires a
`date` filter for partitioned tables on `hdb`/`all` and builds `({[t;w;g;c] ?[t;w;g;c]}; tab;
where; by; cols)` for the target. On `all` it builds one leg per placed tier and sends a
`tier!query` dictionary.

**`.api.qsql`** parses the text, requires the head to be the select/exec primitive, then
walks the tree: inline lambdas and primitives must be identical to an allowlisted value, a
symbol in applied position must be a table, the `by` marker, a schema column (for `exec col
from t`) or a function declared in `.api.qsqlAllowedNamespaces`, file and handle symbols are
rejected, and higher-order functions may not apply a symbol. `.api.qsqlRefreshAllowed[]`
picks up newly loaded analytics namespaces. Placement then applies to every table the query
reads (the table slot of the outer select and of any nested select): an unknown one is
"Unknown table", one the catalog does not place on the target is rejected with `.api.query`'s
text, and `all` fans out only to the tiers every table read is placed on (a `tier!query`
dictionary is checked per tier).

**`.api.meta`** describes a table from the hdb tier when the catalog places it there (the
authoritative on-disk shape), otherwise from the first tier it is placed on; without a `table`
key (`()!()` or `(::)`) it lists the hdb tier's tables.
**`.api.compareWindows`** builds two `.api.query` legs, joins them per group on the database,
computes deltas, applies an optional direction filter, sort and limit, as one parse tree; the
table must be placed on the target (the same rejection as `.api.query`) and `all` runs on the
placed tiers only.

### Error contract

An entry point never signals to the client. A validation failure is **returned** as
`` `error`msg!(text;"") `` — the shape `.kxgw.query` returns for an unknown target — and a tier
or worker runtime failure keeps the tier's shape, `` `error`msg!("RDB query failed";"type") ``.
A direct q caller checks `` `error in key r `` (a successful reply is a table, a keyed table or,
for `all`, a `tier!result` dictionary with no `` `error `` key); the MCP server classifies the
`error` text. Message texts are plain ASCII (`"Unknown table: nosuch"`, `"Table is not
available on requested target: content"`, `"Missing required param: table"`, `"Only select/exec
queries allowed; got head: !"`, `"Invalid kdb+ literal 'x' for type 'd' - produced null"`).

The guarantee comes from one place: every entry point (`.api.query`, `.api.qsql`, `.api.meta`,
`.api.compareWindows`, and dual-mode's `.api.searchVec`, `.api.searchTokens`,
`.api.listIndexes`, `.api.searchConfig`) is a one-line trampoline through `.api.i.guard`, which
traps the signalling body (`.api.i.query` ...) and returns the dictionary. The validation
helpers (`.api.validateTable`, `.api.i.castScalar`, `.api.validateSearchParams` ...) still
signal, which is what a component overriding one of them should do too: the boundary converts
it. A GW-local target that composes with `.kxgw.queryThen` is the one place a client can still
receive a signal — from the continuation — as [CONTRIBUTING.md](../../CONTRIBUTING.md)
describes.

## Composed with

- **query-scaling**: a direct call of `.api.query`, `.api.qsql`, `.api.meta` or
  `.api.compareWindows` is suspended and run on a worker, because the four are registered
  entry points; the deferred response is owned by the gateway as before. A client lambda that
  computes on one of their results runs synchronously on the gateway instead (correct, with a
  warning in the GW log). The `--scaled` run of this component's test proves it: 60/60 on
  2026-11-05, and the GW log of that run carried no "Synchronous .kxgw.query" warning.
- **intraday-writedown**: `all` fans out over `rdb`, `idb` and `hdb` with the `date` predicate
  kept only on `hdb`.
- **dual-mode**: registers `.api.searchVec`, `.api.searchTokens`, `.api.listIndexes` and its
  heavy columns on top of this API.
- **mcp**: consumes `.api.query`, `.api.qsql`, `.api.meta` and the registry.

## Trade-offs

- The GW loads schemas it does not otherwise need; keep `SCHEMA_DIR` identical across
  processes (the catalog check enforces agreement).
- The q-SQL allowlist is deliberately strict: a new keyword or an analyst idiom that uses an
  unlisted primitive is rejected until it is added to `.api.qsqlAllowedFnNames` or declared
  in an allowlisted namespace. The standalone security suite guards both directions.
- Raw `.kxgw.query` stays available on the GW; network isolation and authentication around
  raw q IPC are still the deployment's responsibility.

## Testing

```bash
q components/query-api/tests/qsql-security-test.q -q      # standalone, no stack
python3 components/query-api/tests/run_e2e.py              # core + query-api
python3 components/query-api/tests/run_e2e.py --scaled     # core + query-api + query-scaling (-m 2)
```

The e2e covers the registry, every `.api.query` rule and rejection (each returned as the
`` `error`msg `` dictionary, never a signal), `all` legs, q-SQL acceptance and rejection,
`.api.meta` ((::) and `()!()`), placement on `.api.qsql` / `.api.meta` / `.api.compareWindows`
for a table the runner's catalog places on `rdb` only (`e2e-results/catalog-rdb-only.q`:
`weatherHeatIndex`), `.api.compareWindows` after an end of day, and a garbage-in pass over
every entry point proving none signals. The unit suites (`tests/unit/`, `.ut.errDict`) pin the
same contract without a stack.

## Diagram

![query-api](../../arch/query-api.drawio.png)

Generated from `arch/fragment.drawio` by `arch/compose.sh -c query-api`.
