#!/bin/bash
# components/batch-ingest/scripts/hooks.sh — lifecycle hooks (sourced by core/scripts/lib/launch.sh)
#
# No processes and no core extensions: the loader and the reload tool are run on demand
# (scripts/batch-load.sh, scripts/reload-hdb.sh). Attaching the component records it in the
# topology so other components can register loader cell parsers (RA_EXT_BATCH) and so the
# docs and tests know it is part of the stack.

comp_batch_ingest_env() {
  :
}
