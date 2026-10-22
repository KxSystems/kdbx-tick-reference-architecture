// NOAA Rothfusz regression in Fahrenheit provides an independent unit oracle.
.log.info:{[x]}; .rte.addEnrichment:{[x;y]}; .rte.addSubscription:{[x;y]};
system "l samples/enrichments/enrich-sample.q";
t:30f; rh:70f; f:32f+1.8*t;
// q evaluates right-to-left; use a sum of independent polynomial terms.
expectedF:sum (-42.379;2.04901523*f;10.14333127*rh;-0.22475541*f*rh;-0.00683783*f*f;-0.05481717*rh*rh;0.00122874*f*f*rh;0.00085282*f*rh*rh;-0.00000199*f*f*rh*rh);
expected:(expectedF-32f)%1.8;
actual:calcHeatIndex[t;rh];
show `expected`actual!(expected;actual);
if[0.001<abs expected-actual; -2 "FAIL heat index Celsius units/polynomial";exit 1];
-1 "PASS heat index matches NOAA Fahrenheit regression converted once to Celsius";
exit 0;
