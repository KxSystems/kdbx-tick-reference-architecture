#!/usr/bin/env bash
# Populate docs/ with symlinks to every markdown file in the repository (plus the images they
# embed and every rendered architecture diagram), so mkdocs.yml can point docs_dir at a normal
# subdirectory while the documentation keeps living next to the code it describes. docs/ is
# gitignored and regenerated here — by the Pages CI job, or locally before `mkdocs serve` /
# `mkdocs build` — so it never goes stale relative to the actual doc set.
#
# Only the published tree is linked: directories that .gitignore keeps on local disk alone
# (LOCAL_ONLY below) are skipped, so a local build matches the Pages build of a clean clone.
#
# Works with BSD and GNU find/ln (macOS and Linux).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

link() {   # link <repo-relative path>
  local rel=$1 dest="docs/$1" target
  [ -e "$rel" ] || return 0
  mkdir -p "$(dirname "$dest")"
  target=$(python3 -c "import os,sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))" "$rel" "$(dirname "$dest")")
  ln -sfn "$target" "$dest"
}

rm -rf docs
mkdir -p docs

# Local-only directories (see .gitignore): never part of the site
LOCAL_ONLY=(-path ./reports -o -path ./.claude -o -path ./tick -o -path ./tick-x)

# Every markdown file, excluding tooling, runtime and build directories
find . \( -name .venv -o -name node_modules -o -name .git -o -name __pycache__ -o -path ./docs \
          -o -path ./site -o -path ./public -o -path ./app -o -path './components/*/.venv' \
          -o -path ./components/_template -o "${LOCAL_ONLY[@]}" \) -prune \
       -o -type f -name '*.md' -print | sed 's#^\./##' |
while read -r f; do link "$f"; done

# Rendered diagrams (never the images inside a virtualenv or node_modules)
find arch components \( -name .venv -o -name node_modules \) -prune \
       -o -type f \( -name '*.png' -o -name '*.svg' \) -print 2>/dev/null | sed 's#^\./##' |
while read -r f; do link "$f"; done

# Any other FILE a markdown page links to relatively (images, env files, q sources ...), resolved
# relative to that page, so the site can serve it and strict mode sees no broken link
find . \( -name .git -o -path ./docs -o -path ./site -o -path ./public -o -path ./app -o -path ./components/_template \
          -o "${LOCAL_ONLY[@]}" \) -prune \
       -o -type f -name '*.md' -print | sed 's#^\./##' |
while read -r md; do
  { grep -oE '\]\(([^)#?]+)(#[^)]*)?\)' "$md" 2>/dev/null || true; } | sed -E 's/^\]\(([^)#?]+).*\)$/\1/' |
  while read -r ref; do
    case "$ref" in http*|mailto*|/*|*.md) continue ;; esac
    rel=$(python3 -c "import os,sys; print(os.path.normpath(os.path.join(os.path.dirname(sys.argv[1]), sys.argv[2])))" "$md" "$ref")
    if [ -f "$rel" ]; then link "$rel"; fi
  done
done

echo "docs/ regenerated: $(find docs -type l | wc -l | tr -d ' ') symlinks"
