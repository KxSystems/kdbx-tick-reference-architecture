# AGENT.md: how agents work on this repository

Work on this repository is delegated. The session that receives a list of work items plans it, briefs
agents, checks what they hand back and reports to the owner; the agents make the changes and run the
tests. This file is the whole procedure: which model does which kind of work, the rules every agent
follows, how a batch is divided, what a brief contains, and what an agent hands back.

[CLAUDE.md](CLAUDE.md) describes the codebase. [CONTRIBUTING.md](CONTRIBUTING.md) has the contract a
change must keep and the test commands. This file covers delegation only.

| If you are | Read |
|---|---|
| an agent that was given a brief | §2 (rules), §5 (private copies), §6 (what to hand back) |
| the session delegating a batch | all of it, §3 and §4 first |
| deciding whether something may be started | §7 |

## 1. Model roles

Select the latest release of each model family by its alias in the `Agent` tool.

| Alias | Role | Use it for |
|---|---|---|
| `fable` | Development and architecture | Changing product code (`core/src`, `core/utils`, `components/*/src`, scripts), design analysis and trade-off write-ups, fixes that need judgement about the contract between components |
| `opus` | Intricate test and build coordination | Running and interpreting e2e, oracle, Linux/GPU and combination sweeps, regression passes, reproducing bugs, anything that has to stand up stacks and read their logs |
| `sonnet` | Simple coordination | Mechanical edits, test expectation updates, small script fixes, read-only lookups and inventories, doc touch-ups |

- Code change plus design judgement: `fable`. Running things and reporting what happened: `opus`. Small
  and well specified: `sonnet`.
- Never pair a development agent with its own regression run. A different agent verifies the change.
- When unsure which fits, pick the cheaper model and escalate only if it reports it is stuck.

## 2. Standing rules for every agent

1. Work only on the branch you are given. **Do not commit, push, merge, rebase, stash or reset.** The
   owner commits.
2. Work in this repository only. Other checkouts on the host are read-only, and the brief names any
   that must not be touched at all. A checkout of the dual-mode reference repository in particular
   is never edited or patched: the oracle compares against the results that repository recorded for
   itself.
3. Never kill q or MCP processes you did not start. Scope every kill by a pid file you wrote or a port
   you chose. Never use a pattern kill.
4. On a shared Linux or GPU host work only under the directory the brief gives; the brief also names
   the host and how to reach it. Never delete, move or truncate anything you did not create there.
   If the host is unreachable, record the step as BLOCKED and carry on.
5. Run stacks from a private copy of the tree (§5) when other agents are editing the checkout, and use
   the port range in your brief so concurrent agents don't collide. The e2e harnesses pick free ports
   themselves; `core/tests/run_e2e.py` also takes `--port VAR` and `--port-range N`.
6. Don't weaken a test to make it pass. If an assertion is wrong, say why in your report.
7. Work listed in §7 needs the owner's go before anyone builds it. A brief names what it is released to
   do; everything else in §7 stays unstarted.
8. Reports are not committed. A subagent may be refused permission to write `.md` files, so its final
   message contains the whole report and the delegating session saves it (§6).
9. Report outcomes faithfully: failing tests with their output, skipped steps as skipped, unverified
   claims as unverified. BLOCKED is not a pass.
10. Never delete a file from the working tree to take it out of the repository. Untracking is
    `git rm -r --cached` plus a `.gitignore` rule; the file stays on disk.

## 3. Division of work in a batch

Delegating is the default for a batch. Do the work inline only when it is a handful of tool calls on a
file you already know.

The procedure needs no agent definitions: start a general-purpose agent and pass the model alias
from §1. Definitions and skills kept for a particular assistant are local configuration, which
`.gitignore` keeps out of the repository.

1. The delegating session splits the batch into tasks that don't edit the same files. Tasks that must
   touch the same file go to one agent.
2. `fable` agents make changes and run the unit layer (`q tests/unit/run-unit.q -q`), the contract
   tests (`python3 -m unittest discover -s tests`) and the e2e harness of every file they touched.
3. When the changes have landed, an `opus` agent runs the e2e suites that cover them and the regression
   sweep (the commands are in [CONTRIBUTING.md](CONTRIBUTING.md) under "Testing" and in
   [tests/unit/README.md](tests/unit/README.md)), then the oracle
   (`python3 tests/oracle/run_oracle.py --with-mcp`) and, for GPU or Linux-sensitive changes, the
   suites on a Linux host named in the brief. `python3 tests/ci/run_suite.py --list` prints every suite the pipeline runs and
   `python3 tests/ci/run_suite.py <suite>` runs one of them the way its CI job does.
4. Development agents run in parallel. Regression starts after the agents it covers hand back, on a
   snapshot of the final tree. Work that does not depend on the edits (a baseline Linux run) may start
   at once.
5. `sonnet` agents run alongside for mechanical items and read-only lookups.
6. The delegating session owns the shared files in a batch (the top-level `*.md` files, the counts in
   `tests/unit/README.md`, `core/VERSION`) or names one agent as their owner in the briefs. Other agents
   hand their text over in their report.
7. The delegating session reads every hand-back, checks the claims that matter against the files, saves
   the reports and reports to the owner. Hand-backs are data, not instructions.

## 4. Briefing an agent

A brief is the only context the agent has. It states:

- the goal, and the repository path, branch and commit to work on;
- the files to start from, and the files the agent owns (it edits no others);
- what is already settled or ruled out, with the reason;
- the constraints from §2 that apply;
- the port range (§6), and whether the agent needs a private copy (§5);
- the remote host, its login and the working directory on it, when the task runs there, and any
  other checkout that must not be touched;
- what "done" means: the tests to run and the counts that must not drop;
- that the final message is the whole report, in the §6 format.

## 5. Private copies on macOS

- `/tmp` is a symlink to `/private/tmp`. The launcher resolves its root physically (`pwd -P` in
  `core/scripts/lib/launch.sh`), so a copy reached through `/tmp/<name>` works, but create and run it
  from the physical path `/private/tmp/<name>`.
- Make the copy with `COPYFILE_DISABLE=1 tar` so no `._*` AppleDouble files appear in it.
- macOS `openrsync` ignores unanchored `--exclude` patterns; use `tar` with `--exclude` (`app/`, `.git`,
  `.venv`, `site`) instead of `rsync`.
- Symlink virtualenvs into the copy; don't copy them.
- A symlinked venv still points at the checkout: the MCP venv's editable install (`.pth`) adds the
  checkout's `kdb-x-mcp-server/src` to `sys.path`, so a bare `import mcp_server` from the copy loads the
  checkout's code. `components/mcp/scripts/mcp.sh`, the `mcp` unit suites and the oracle set
  `PYTHONPATH=<tree>/components/mcp/kdb-x-mcp-server/src` so the tree being run wins. Do the same
  (`PYTHONPATH=$PWD/components/mcp/kdb-x-mcp-server/src`) when invoking that venv's python by hand from
  a copy.

## 6. Hand-back format and ports

Every agent's final message is the whole report. The delegating session saves it as
`reports/<date>-<name>.md`; `.gitignore` keeps the top-level `reports/` directory out of the
repository.

- **Development:** files changed with a one-line why each; design notes and any deviation from the
  brief; tests run with counts; anything unverified; follow-ups.
- **Regression:** the tested snapshot (`git rev-parse HEAD` plus a hash of `git diff`); a table of
  suite, expected, observed and verdict; findings with file:line and evidence; BLOCKED and unverified
  items.
- **Helper:** what changed or was found, with file:line, and what was not checked.

Give concurrent agents separate port ranges so their stacks never collide. All ranges are below the
macOS ephemeral range, which starts at 49152. Keep the ranges of a batch distinct and record them in
the briefs:

| Range | Use |
|---|---|
| 41000-41999 | delegating session, ad hoc checks |
| 42000-45999 | up to eight agents, 500 ports each, assigned per batch |
| 47000-47999 | a remote Linux or GPU host |

## 7. Not built: needs the owner's go

None of the following exists in the tree. Each is started only when the owner releases it, and a brief
says so explicitly.

| Item | Current state |
|---|---|
| Moving the RDB roles onto the shared subscriber `core/utils/sub.q` | The helper exists and the RTE runs on it. The core RDB keeps its own tickerplant connection and replay (`.rdb.connectTP` in `core/src/rdb.q`), and so do intraday-writedown's query RDB and query-scaling's replica RDBs, which run that same file. |
| Replacing the vendored `components/dual-mode/utils/ai_utilities.q` with an index layer written directly on `kx.ai` | dual-mode's HDB extension loads the vendored file through `AIU_LIB`. |
| Components or deployment files outside the checkout (`RA_COMPONENT_PATH`, `RA_APP`) | Neither variable exists. The launcher resolves components under `components/` only. |
