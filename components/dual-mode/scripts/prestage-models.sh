#!/bin/bash
# Download the embedding model into the local Hugging Face cache so offline runs
# (HF_HUB_OFFLINE=1, TRANSFORMERS_OFFLINE=1) work on hosts without internet access.
#
# Usage: ./components/dual-mode/scripts/prestage-models.sh [-e envfile] [model]
#   Default model: $EMBED_MODEL from the composed environment. Run once on a host with access, then
#   bake ~/.cache/huggingface into the image or sync it across (set XDG_CACHE_HOME to relocate it).
# Exit codes: 0 model present, 1 download failed, 2 no Python with huggingface_hub.
# shellcheck disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../../core/scripts/lib/launch.sh"
ra_init
ENV_FILE=""; model=""
while [ $# -gt 0 ]; do
  case "$1" in -e) ENV_FILE="$2"; shift 2 ;; *) model="$1"; shift ;; esac
done
ra_env_compose "$ENV_FILE"
ra_resolve_components "dual-mode"; ra_env_compose "$ENV_FILE"
model="${model:-$EMBED_MODEL}"
DM="$RA_HOME/components/dual-mode"
PY="${DM_PYTHON:-$DM/.venv/bin/python}"; [ -x "$PY" ] || PY=python3
"$PY" -c "import huggingface_hub" 2>/dev/null || { echo "No Python with huggingface_hub (pip install -r components/dual-mode/requirements.txt)" >&2; exit 2; }
echo "Pre-staging $model with $PY"
# Force the single-stream LFS transport: the Xet backend's parallel long-lived streams are cut by
# some inspection middleboxes. Override with HF_HUB_DISABLE_XET=0 where Xet egress is allowed.
HF_HUB_OFFLINE=0 TRANSFORMERS_OFFLINE=0 HF_HUB_DISABLE_XET="${HF_HUB_DISABLE_XET:-1}" "$PY" - "$model" <<'EOF' || exit 1
import sys
from huggingface_hub import snapshot_download
p = snapshot_download(sys.argv[1])
print(f"cached at {p}")
EOF
