#!/usr/bin/env bash
# Render architecture diagrams from the core base and component fragments.
#
#   arch/compose.sh                       # arch/core.drawio.png
#   arch/compose.sh -c intraday-writedown # arch/intraday-writedown.drawio.png
#   arch/compose.sh -c all -m 2           # arch/composed.drawio.png
#   arch/compose.sh --all                 # core, every component, and composed
#   arch/compose.sh --mermaid -c <list>   # Mermaid flowchart on stdout
#
# See arch/compose.py for the fragment format. Needs python3 and the draw.io desktop CLI.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
if [ "${1:-}" = "--all" ]; then
  python3 arch/compose.py
  for d in components/*/arch/fragment.drawio; do
    [ -f "$d" ] || continue
    python3 arch/compose.py -c "$(basename "$(dirname "$(dirname "$d")")")" -m "${2:-2}"
  done
  python3 arch/compose.py -c all -m "${2:-2}"
  exit 0
fi
exec python3 arch/compose.py "$@"
