// q-IPC client examples — demonstrates .kxgw.query usage patterns
// These are example queries a q client would send to the GW

// Query RDB for data within a time range
// Usage from q client:
//   h:hopen `:localhost:5013
//   h (`.kxgw.query; `rdb; ({[tab;t1;t2] select from tab where time within (t1;t2)}; `energy; 0D15:34:00; 0D15:35:00))

// Query HDB for historical data
// Usage from q client:
//   h (`.kxgw.query; `hdb; ({[tab;d;t1;t2] select from tab where date=d, time within (t1;t2)}; `weather; 2026.02.18; 0D15:34:00; 0D15:35:00))

// Sym-filtered query
// Usage from q client:
//   h (`.kxgw.query; `rdb; ({[tab;t1;t2;s] select from tab where time within (t1;t2), sym=s}; `energy; 0D15:34:00; 0D15:35:00; `BLOWER78_1))

// Simple full-table select (string query form)
// Usage from q client:
//   h (`.kxgw.query; `rdb; "select from energy")

// Query every registered tier (fan-out). With the core alone that is `rdb`hdb; with the
// intraday-writedown component attached it is `rdb`idb`hdb — the caller never needs to know.
// Returns tier!result in registration order. A tier with no live connection contributes its
// own `error`msg entry in its slot; the other tiers still answer.
// Usage from q client:
//   h (`.kxgw.query; `all; "select from energy")
//   h ".kxgw.tiers[]"                                   // discover the tiers first
//
// Per-tier queries: pass a tier!query dictionary (keys must be registered tiers; tiers not
// named are omitted from the result).
//   h (`.kxgw.query; `all; `rdb`hdb!("select from energy"; "select from energy where date=2026.04.16"))
//
// Access results:
//   res:h (`.kxgw.query; `all; "select from energy")
//   res`rdb   // real-time data
//   res`hdb   // historical data
//   raze value res  // combine if schemas match (drop any `error entries first)
