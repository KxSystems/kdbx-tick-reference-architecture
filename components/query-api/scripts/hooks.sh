#!/bin/bash
# components/query-api/scripts/hooks.sh — lifecycle hooks (sourced by core/scripts/lib/launch.sh)
#
# No processes of its own: attaches src/gw-ext.q to the GW, which loads the schemas, api.q and
# api-cmp.q and runs .api.init[].

comp_query_api_env() {
  ra_add_ext GW "components/query-api/src/gw-ext.q"
}
