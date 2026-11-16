// tests/unit/hooks-timer-test.q — core/utils/hooks.q (.hooks.run and the .z.pc chain) and
// core/utils/timer.q (.z.ts over .timer.funcs): ordering, protected evaluation, error logging
// and the stderr fallback when .log.error itself fails. .log.error is stubbed to record.
// Run through: q tests/unit/run-unit.q -suite hooks -q
ERRS:(); .log.error:{[m] ERRS,:enlist m};
system"l ",.ut.home,"/core/utils/hooks.q";
system"l ",.ut.home,"/core/utils/timer.q";

.ut.feature ".hooks.run";
.ut.match["an empty chain is a no-op"; {.hooks.run[`pc; ()!(); 5i]; `ok}; `ok];
.ut.match["handlers run in registration order, each with the argument"; {CALLS::(); .hooks.run[`pc; `a`b!({[h] CALLS,:enlist (`a;h)};{[h] CALLS,:enlist (`b;h)}); 7i]; CALLS}; ((`a;7i);(`b;7i))];
.ut.match["a throwing handler does not stop the later ones"; {CALLS::(); .hooks.run[`pc; `a`b`c!({[h] CALLS,:`a};{[h] '"boom"};{[h] CALLS,:`c}); 1i]; CALLS}; `a`c];
.ut.match["the failure is logged with chain, handler name and error"; {ERRS::(); .hooks.run[`pc; (enlist `bad)!enlist {[h] '"boom"}; 1i]; ERRS}; enlist "hook pc[bad] failed: boom"];
.ut.match["a failing .log.error falls back to stderr without escaping"; {.log.error:{[m] '"no sink"}; r:@[{.hooks.run[`pc; (enlist `bad)!enlist {[h] '"boom"}; 1i]; `ok}; ::; {`escaped}]; .log.error:{[m] ERRS,:enlist m}; r}; `ok];
.ut.match["a handler's return value is discarded"; {.hooks.run[`pc; (enlist `a)!enlist {[h] 42}; 1i]}; (::)];

.ut.feature ".z.pc chain";
.ut.match[".hooks.pc starts empty"; {.hooks.pc}; ()!()];
.ut.match[".z.pc runs .hooks.pc with the closed handle"; {CALLS::(); .hooks.pc[`t]:{[h] CALLS,:h}; .z.pc 9i; r:CALLS; .hooks.pc:()!(); r}; enlist 9i];
.ut.match["a component removing its state on close sees the handle"; {SUBS::1 2 3i; .hooks.pc[`subs]:{[h] SUBS::SUBS except h}; .z.pc 2i; r:SUBS; .hooks.pc:()!(); r}; 1 3i];

.ut.feature ".z.ts over .timer.funcs";
.ut.match[".timer.funcs starts empty"; {.timer.funcs}; ()!()];
.ut.match["every registered function runs, in order, nullary"; {CALLS::(); .timer.funcs[`a]:{[] CALLS,:`a}; .timer.funcs[`b]:{[] CALLS,:`b}; .z.ts[]; r:CALLS; .timer.funcs:()!(); r}; `a`b];
.ut.match["a throwing timer function does not stop the rest, and is logged by name"; {CALLS::(); ERRS::(); .timer.funcs[`a]:{[] '"roll failed"}; .timer.funcs[`b]:{[] CALLS,:`b}; .z.ts[]; r:(CALLS;ERRS); .timer.funcs:()!(); r}; (enlist `b; enlist "Timer function [a] failed: roll failed")];
.ut.match["timer error logging falls back to stderr when .log.error fails"; {.log.error:{[m] '"no sink"}; .timer.funcs[`a]:{[] '"x"}; r:@[{.z.ts[]; `ok}; ::; {`escaped}]; .timer.funcs:()!(); .log.error:{[m] ERRS,:enlist m}; r}; `ok];
.ut.match["an empty .timer.funcs tick is a no-op"; {.timer.funcs:()!(); .z.ts[]; `ok}; `ok];
