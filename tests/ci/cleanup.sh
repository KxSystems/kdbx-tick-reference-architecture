#!/bin/bash
# tests/ci/cleanup.sh — after_script of every KDB-X job. Stops what the job left running and
# removes the job's temp directory. Never fails the job.
#
# Scope: only the stacks this job started. Every harness creates its disposable stack in a
# directory under the job's private TMPDIR (tests/ci/setup.sh records it in
# $CI_RESULTS/.tmpdir) and removes that directory when it finishes, so a directory still there
# with an `env` file is a stack whose harness was cut short (job timeout, cancel). Each is
# stopped with core/scripts/shutdown.sh -e <its env>, which kills only processes whose
# -procName and port match that stack's topology record, and runs the attached components'
# stop hooks (the MCP server, by its pid file). Nothing is matched by pattern.
cd "${CI_PROJECT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}" || exit 0
record="${CI_RESULTS:-$PWD/ci-results}/.tmpdir"
[ -f "$record" ] || exit 0
tmp=$(cat "$record")
rm -f "$record"
case "$(basename "$tmp")" in tickx-ci-*) ;; *) echo "ci-cleanup: $tmp is not a job temp directory; left alone"; exit 0 ;; esac
[ -d "$tmp" ] || exit 0

for envfile in "$tmp"/*/env; do
  [ -f "$envfile" ] || continue
  echo "ci-cleanup: stopping the stack left in $(dirname "$envfile")"
  ./core/scripts/shutdown.sh -e "$envfile" || true
done
rm -rf "$tmp"
exit 0
