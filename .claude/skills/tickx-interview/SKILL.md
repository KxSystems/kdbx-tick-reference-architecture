---
name: tickx-interview
description: Requirements interview that precedes any Tick-X construction. Use when the user wants to build, extend or attach something to the kdbx-tick reference architecture before the design is pinned down — "I want to implement dual mode for unstructured data", "add vector search", "add semantic/RAG search over documents", "attach a component", "wire up doc-ingest/gpu/query-scaling/mcp", "set up dual-mode for my corpus" — or asks what settings a deployment needs. Interrogates one round at a time until every decision is settled, then emits a build brief (-c list, env fragment, catalog lines, harness commands, open items). Does not build anything.
---

# Tick-X requirements interview

Interview the user until the deployment is fully specified, then hand back a **build brief**.
Nothing is constructed, edited or started during the interview; the brief is what construction
starts from (`core/scripts/startup.sh -e <env> -c <list>`, the component READMEs, OPERATIONS.md).

## How to run the interview

Map the request as a **design tree**: every decision branches into the decisions that hang off
it. Work the tree in **rounds**. The **frontier** is every decision whose prerequisites are
settled — the questions you can ask now without guessing at answers you have not heard. Ask the
whole frontier in one round, numbered, each with your recommended answer, then wait.

Format a round like so:

```
❓ **Q1** - **<question title>**: <question body, with the choices and what each one drives>

➡️ <your recommended answer — the default the brief uses if the user is unsure>

---

❓ **Q2** - ...
```

Word each question so "yes" accepts the recommendation. Every question states the concrete
setting the answer drives (an env var in the deployment's `.env`, a `config/catalog.q` line, a
component in the `-c` list, a harness command), so the user sees the cost of each choice.

Each answer reshapes the tree: settled decisions push the frontier outward and unblock the
questions that depended on them. Recompute the frontier and ask the next round. A question whose
answer depends on one still open in this round belongs to a later round.

Finding **facts** is your job, never the user's: whether `q` has `kx.ai`, whether the host has
an NVIDIA device and `kx.cuvs`, whether `components/dual-mode/.venv` exists with the model
cached, what `config/catalog.q` and the deployment `.env` already say, which components are
attached (`core/scripts/monitor.sh status -e <env>`). Look them up (Bash, Read, or a sub-agent
for anything broad) and only put the **decisions** to the user. Do not block a round on a
lookup: ask the rest of the frontier while it runs.

The interview is done when the frontier is empty — every branch visited, nothing silently
assumed. Then emit the brief and stop. Do not act on it until the user confirms it.

## Scopes

Each supported scope has a question tree under `reference/`. Read the one that matches before
the first round; it lists the questions in frontier order, the default for each, and the
setting every answer drives.

| Request | Reference | Covers |
| --- | --- | --- |
| dual mode / unstructured data / vector, semantic, BM25, hybrid or RAG search / attach dual-mode, doc-ingest, gpu, mcp or query-scaling for search | `reference/dual-mode-search.md` | corpora and tables, indexes, embedding agreement, sizing and index RAM, writer/reader split, online vs offline ingest, GPU, MCP, acceptance |

For a request outside the table (an intraday write-down policy, a new feed handler, a REST
pool), run the same procedure over the component's README (`components/<name>/README.md`,
"Configuration" and "Mechanics"), `component.env` and `component.q`: every exported variable is
a potential question, every `requires` is a `-c` consequence. Say in the brief that the scope
had no reference tree.

## Questions every scope gets

Whenever the request adds or changes a **process that subscribes to the tickerplant** (an
alerts engine, a running aggregate, a bespoke enricher, anything on `core/utils/sub.q`), one
question is always on the frontier, in the first round whose prerequisites it has (what the
process keeps in memory, and whether the deployment keeps a TP log: `REALTIME_PERSIST`):

```
❓ **Qn** - **Replay mode**: what should the process hold after a restart or a TP restart?
   - `log` (default when the TP keeps a log): the day's TP log is replayed at every connect,
     the state is rebuilt exactly, nothing is missed or doubled; the process needs a `reset`
     that clears any derived state beside the subscribed tables.
   - `none`: live only; right for a process that republishes what it receives (the RTE), since
     a replay would publish the day's rows a second time. Rows published while it was down are
     lost for good.
   - `custom`: the process rebuilds from its own store (a snapshot pull from the RDB, a
     persisted file) through `replayFn[.u.i;.u.L]`; needed on a `-noPersist` deployment that
     must survive a restart, where `log` is skipped ("no tplog").
   Drives: the `replay` key of `.sub.add` in the process, `REALTIME_PERSIST` in the env, and the
   harness check ("per-sym counts equal the RDB's after a restart", as in
   core/tests/fixtures/sub-fixture-test.q).

➡️ `log` with a `reset` on a logging deployment; `none` for a republisher; `custom` only when
   the deployment is `-noPersist` and the state must survive.
```

## The build brief

End with one message in this shape, every section filled (write "none" rather than omit):

```
## Build brief — <one-line scope>

**Components**  `-c <comma list in dependency order>`   (resolved deps: <list>)

**Env fragment** (append to the deployment .env; defaults omitted unless the user chose them)
export KEY=value        # Qn: <decision in a few words>
...

**Catalog additions** (config/catalog.q, before the component extensions run)
<lines, or "none — the shipped roles (content/vectors) are used as-is">

**Schema / data contract**
<schema files appended to SCHEMA_DIR, producer->consumer agreement (model, dims, metric, prefixes)>

**Proves it** (run in this order)
<harness commands from the reference, plus the user's own acceptance check>

**Decisions taken**  Q1 ... / Q2 ... (one line each, with the default marked when it was accepted)

**Open items**  <facts not yet verified, choices deferred, anything the architecture does not
support today and would need an extension for>
```

Keep the brief self-contained: someone who did not sit in the interview must be able to start
the stack from it. Offer to save it under `reports/<date>-<scope>-brief.md` only if asked.
