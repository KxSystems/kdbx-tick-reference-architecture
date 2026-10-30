// core/utils/timer.q - one .z.ts, many independently registered functions
//
// Functions are added to the .timer.funcs dictionary and run in registration order on every
// timer tick. Each is run under protected evaluation: a throw in one entry (log rollover is
// registered first in every process) must not stop the reconnect, EOD, GC and request-timeout
// handlers registered after it from ever running again.
.timer.funcs:()!();

// Report a failing timer function without letting the failure escape .z.ts. Falls back to
// stderr if .log.error is itself unavailable (a failed log rollover can leave no sinks).
.timer.i.onError:{[k;e]
    m:"Timer function [",string[k],"] failed: ",e;
    @[.log.error; m; {[m2;e2] -2 m2," (log sink unavailable: ",e2,")"; }[m]];
 };

// Execute every function in .timer.funcs — functions take no argument: {[] ...}
.z.ts:{
    {[k;f] @[f; (::); .timer.i.onError[k;]]}'[key .timer.funcs; value .timer.funcs];
 };

// set \t in the process scripts (each process owns its cadence)
