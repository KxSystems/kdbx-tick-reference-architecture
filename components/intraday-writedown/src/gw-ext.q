// components/intraday-writedown/src/gw-ext.q — gateway extension: register the `idb tier.
// The `all fan-out and the reconnect timer already iterate every registered tier, so this is
// the whole change. Requires -idbPort [-idbHost].
.kxgw.addTier[`idb; "IDB_"; $[`idbHost in key CLI_ARGS; CLI_ARGS[`idbHost]; ()]; CLI_ARGS[`idbPort]];
