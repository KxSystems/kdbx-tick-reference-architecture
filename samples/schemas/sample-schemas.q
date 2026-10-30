// Sample schemas. Every table starts with `time` and `sym` (the tickerplant requires it).
//
// Partitioned tables carry no `date` column of their own: the HDB partition supplies it.
// energyRaw -> energy demonstrates the raw/final RTE convention: the feed publishes readings
// without a timeWindow, .rte.enrich.energy (samples/enrichments/enrich-sample.q) derives it in
// flight and republishes to energy. energyRaw is a staging table in config/catalog.q.
energyRaw:([] time:`timespan$(); sym:`symbol$(); consumption:`float$());
energy:([] time:`timespan$(); sym:`symbol$(); timeWindow:`time$(); consumption:`float$());
weather:([] time:`timespan$(); sym:`symbol$(); dateTime:`datetime$(); temp:`float$(); humidity:`float$(); precipitation:`float$(); windSpeed:`float$());
// Derived table produced by the registered heat-index enrichment (enrich-sample.q)
weatherHeatIndex:([] time:`timespan$(); sym:`symbol$(); dateTime:`datetime$(); heatIndex:`float$());
