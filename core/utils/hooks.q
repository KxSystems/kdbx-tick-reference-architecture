// core/utils/hooks.q - named hook chains so components extend core behaviour without
// replacing it.
//
// .z.pc is the one connection-level callback every process needs several handlers on (the
// TP cleans subscribers, the GW marks connections dead, the HDB restores a disarmed timeout,
// a component adds its own). Each registers under a name in .hooks.pc and every entry runs
// on each close, under protected evaluation, in registration order.
//
//   .hooks.pc[`myHandler]:{[h] ...};
//
// A component never assigns .z.pc directly.
.hooks.pc:()!();

.hooks.i.onError:{[chain;k;e]
    m:"hook ",string[chain],"[",string[k],"] failed: ",e;
    @[.log.error; m; {[m2;e2] -2 m2; }[m]];
 };

// Run every function in `chain` (a name!function dictionary) with `arg`.
.hooks.run:{[chainName;chain;arg]
    {[chainName;arg;k;f] @[f; arg; .hooks.i.onError[chainName;k;]]}[chainName;arg]'[key chain; value chain];
 };

.z.pc:{[h] .hooks.run[`pc; .hooks.pc; h]};
