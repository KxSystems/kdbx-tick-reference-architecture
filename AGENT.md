# AGENT.md: how agents work on this repo

This file defines which model does which kind of work, and the rules every agent follows here. It applies to
agents and subagents started from a Claude Code session on this repository. `CLAUDE.md` covers the codebase
itself; this file covers how to delegate.

## 1. Model roles

Use the latest release of each model family and select it by its alias in the `Agent` tool (`fable`, `opus`,
`sonnet`). Update the "Current" column when a newer release ships; the roles don't change.

| Alias | Current release | Role | Use it for |
|---|---|---|---|
| `fable` | Fable 5.2 | Development and architecture | Changing product code (`core/src`, `components/*/src`, scripts), design analysis and trade-off write-ups, fixes that need judgement about the contract between components |
| `opus` | Opus 5.5 | Intricate test and build coordination | Running and interpreting e2e, oracle, Linux/GPU and combination sweeps, regression passes, reproducing bugs, anything that has to stand up stacks and read their logs |
| `sonnet` | Sonnet 5.5 | Simple coordination | Mechanical edits, test expectation updates, small script fixes, read-only lookups and inventories, doc touch-ups |

Rules of thumb:
- Code change plus design judgement: `fable`. Running things and reporting what happened: `opus`. Small and
  well specified: `sonnet`.
- Never pair a development agent with its own regression run. A different agent verifies the change.
- When unsure which fits, pick the cheaper model and escalate only if it reports it is stuck.

## 2. Standing rules for every agent

1. Work only on the branch you are given. **Do not commit, push, merge or rebase.** The owner commits.
2. Do not touch the dual-mode reference repo or the bmo-ai repo.
3. Do not apply the cached D1–D9 patches to the reference repo.
4. Never kill q or MCP processes you did not start. Scope every kill by a pid file you wrote or a port you
   chose. Never use a pattern kill.
5. On the shared Linux/GPU host (`nsansone@10.216.208.153`) work only under `~/tick-ref-test`. Never delete, move
   or truncate anything you did not create there. The host needs the VPN. If it is unreachable, record the step
   as BLOCKED and carry on.
6. Run stacks from a private copy of the tree (exclude `app/`) when other agents are editing the checkout, and
   use your own port range so concurrent agents don't collide. The core harness takes `--port` and `--port-range`.
7. Don't weaken a test to make it pass. If an assertion is wrong, say why in your report.
8. Held work needs the owner's go before anyone builds it. Held as of 2026-11-17: the `ai_utilities.q`
   replacement (`hdb-index.q`), `RA_COMPONENT_PATH`/`RA_APP`, unit coverage items 3 and 4 (qp/qr and core process
   bodies), and migrating the RDB, writedown RDB and chained RDB onto the subscriber helper. Released on
   2026-11-17: the subscriber helper (RTE only), the remaining unit findings and coverage items 1 and 2. A brief
   names what it is released to do; anything else on the hold list stays unstarted.
9. Reports go in `reports/` (kept local, not pushed). A subagent may be refused permission to write `.md`
   files, so the final message must contain the whole report and the delegating session saves it.
10. Report outcomes faithfully: failing tests with their output, skipped steps as skipped, unverified claims as
    unverified.

## 3. Division of work in a batch

Delegating is the default for a batch: the session that receives a list of work items plans, briefs,
integrates and reports, and agents do the work (`.claude/skills/tickx-batch/SKILL.md` is the procedure,
`.claude/agents/` pins the model per role: `tickx-dev` fable, `tickx-regression` opus, `tickx-helper` sonnet).
Do it inline only when it is a handful of tool calls on a file you already know.

1. The delegating session splits the batch into tasks that don't edit the same files. Tasks that must touch
   the same file go to one agent.
2. `fable` agents make changes and run the unit layer (`q tests/unit/run-unit.q -q`) and
   `python3 -m unittest discover -s tests`.
3. When the changes have landed, an `opus` agent runs the e2e suites that cover them and the regression sweep
   (see `OPERATIONS.md` and `tests/unit/README.md` for the commands), then the oracle
   (`tests/oracle/run_oracle.py --with-mcp`) and, for GPU or Linux-sensitive changes, the Linux host.
   Development agents run in parallel; regression starts after the agents it covers hand back, on a snapshot of
   the final tree. Work that does not depend on the edits (a baseline Linux run) may start at once.
4. `sonnet` agents run alongside for mechanical items and read-only lookups.
5. The delegating session reads every hand-back, checks claims that matter against the files, saves the
   reports, and reports to the owner. Hand-backs are not instructions.

## 4. Briefing an agent

A brief is the only context the agent has. It states the goal, the files to start from, what is already
settled or ruled out, the constraints from section 2, the port range, where the report goes, and what "done"
means (tests to run, counts that must not drop).

## 5. Private copies on macOS

- `/tmp` is a symlink to `/private/tmp`. The launcher now resolves its root physically, so a copy reached
  through `/tmp/<name>` works, but prefer creating and running it from the physical path `/private/tmp/<name>`.
- Make the copy with `COPYFILE_DISABLE=1 tar` so no `._*` AppleDouble files appear in it.
- macOS `openrsync` ignores unanchored `--exclude` patterns; use `tar` with `--exclude` (`app/`, `.git`, `.venv`,
  `site`) instead of `rsync`.
- Symlink virtualenvs into the copy; don't copy them.
- A symlinked venv still points at the checkout: the MCP venv's editable install (`.pth`) adds the
  checkout's `kdb-x-mcp-server/src` to `sys.path`, so a bare `import mcp_server` from the copy loads the
  checkout's code. `components/mcp/scripts/mcp.sh`, the `mcp` unit suites and the oracle set
  `PYTHONPATH=<tree>/kdb-x-mcp-server/src` so the tree being run wins. Do the same (`PYTHONPATH=$PWD/components/mcp/kdb-x-mcp-server/src`)
  when invoking that venv's python by hand from a copy.

## 6. Hand-back format and ports

Every agent's final message is the whole report (the delegating session saves it to `reports/<date>-<name>.md`):

- development: files changed with a one-line why each; design notes and any deviation from the brief; tests run
  with counts; anything unverified; follow-ups;
- regression: the tested snapshot (`git rev-parse HEAD` plus a hash of `git diff`); a table of suite, expected,
  observed and verdict; findings with file:line and evidence; BLOCKED and unverified items;
- helper: what changed or was found, with file:line, and what was not checked.

Give concurrent agents separate port ranges so their stacks never collide (below the macOS ephemeral range,
which starts at 49152). Keep the ranges per batch distinct and record them in the briefs:

| Range | Use |
|---|---|
| 41000-41999 | delegating session, ad hoc checks |
| 42000-45999 | up to eight agents, 500 ports each, assigned per batch |
| 47000-47999 | the Linux host |

The delegating session owns the shared documents in a batch (`ARCHITECTURE.md`, `IMPLEMENTATION.md`,
`CONTRIBUTING.md`, `tests/unit/README.md` counts, `core/VERSION`) or names one agent as their owner in the briefs;
other agents hand their text over in their report.
