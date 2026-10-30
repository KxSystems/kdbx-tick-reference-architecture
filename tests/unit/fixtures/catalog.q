// tests/unit/fixtures/catalog.q — a small, valid deployment catalog for tests/unit/catalog-test.q
// trade and quote are streamed and partitioned; tradeRaw is a staging table (rides the TP only).
.catalog.placement:`trade`quote`tradeRaw!(`rdb`hdb;`rdb`hdb;`symbol$());
.catalog.partitioned:`trade`quote;
.catalog.streaming:`trade`quote;
