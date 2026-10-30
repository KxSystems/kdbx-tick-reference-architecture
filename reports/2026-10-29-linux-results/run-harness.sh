#!/bin/bash
# usage: run-harness.sh <name> <python args...>   (run from ~/tick-ref-test on the Linux host)
set -u
name=$1; shift
export PATH=$HOME/.kx/bin:$HOME/.local/bin:$PATH
export UV_PYTHON=3.13
export TMPDIR=$HOME/tick-ref-test/tmp
export PYTHONPATH=$HOME/tick-ref-test/pylib${PYTHONPATH:+:$PYTHONPATH}
export E2E_OUT=$HOME/tick-ref-test/tmp/results-$name
cd $HOME/tick-ref-test || exit 2
mkdir -p "$TMPDIR" "$E2E_OUT"
echo "== $name start $(date -u +%FT%TZ)" > "$TMPDIR/$name.log"
df -h / | tail -1 >> "$TMPDIR/$name.log"
python3 "$@" >> "$TMPDIR/$name.log" 2>&1
rc=$?
echo "== $name exit=$rc $(date -u +%FT%TZ)" >> "$TMPDIR/$name.log"
df -h / | tail -1 >> "$TMPDIR/$name.log"
echo "== leftover work dirs:" >> "$TMPDIR/$name.log"; ls -d "$TMPDIR"/*e2e-* 2>/dev/null >> "$TMPDIR/$name.log"
echo "== leftover procs:" >> "$TMPDIR/$name.log"; pgrep -fa tick-ref-test | grep -v "run-harness\|pgrep" >> "$TMPDIR/$name.log"
echo DONE >> "$TMPDIR/$name.log"
