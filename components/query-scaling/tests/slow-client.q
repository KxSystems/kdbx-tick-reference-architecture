// Test client: send one (optionally slow) query through the GW and write the result to a file.
// Launched in the background by e2e-test.q to create concurrent load.
//   q components/query-scaling/tests/slow-client.q -gwPort P -out /path -sleep SECS [-target rdb]
args:.Q.opt .z.x;
gw:"J"$first args`gwPort;
out:hsym `$first args`out;
secs:$[`sleep in key args; "J"$first args`sleep; 0];
target:$[`target in key args; `$first args`target; `rdb];
q:$[secs>0; "system\"sleep ",string[secs],"\";count energy"; "count energy"];
t0:.z.p;
h:@[hopen; `$"::",string gw; {0Ni}];
r:$[null h; `error`msg!("cannot connect";""); @[h; (`.kxgw.query; target; q); {`error`msg!(x;"")}]];
out set `result`elapsed!(r; .z.p - t0);
exit 0;
