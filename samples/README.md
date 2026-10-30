# Samples

Everything under `samples/` is example material: it makes the core and the components run
out of the box and shows the shape of what a deployment supplies. None of it is a runtime
contract.

| Path | Used by | Contents |
| --- | --- | --- |
| `schemas/sample-schemas.q` | every process (`SCHEMA_DIR`) | `energyRaw` (staging), `energy`, `weather`, `weatherHeatIndex`. Every table starts with `time`, `sym`; partitioned tables carry no `date` column of their own |
| `env/core.env` | lifecycle scripts | every core setting with its default (`${X:-default}` form) |
| `data/fh-analytics/publish-synthetic.q` | FH (`FH_ANALYTIC_DIR`) | synthetic `energyRaw` and `weather` publishers, one row each per tick |
| `data/fh-analytics-csv/publish-csv.q` | FH (alternative `FH_ANALYTIC_DIR`) | CSV-backed publishers over `data/structured/*.csv` |
| `data/structured/` | CSV publishers | energy-consumption and weather CSVs (Kaggle) |
| `data/unstructured/` | dual-mode component | the DUKES energy statistics PDF used as the document corpus |
| `enrichments/enrich-sample.q` | RTE (`RTE_ENRICH_FILE`) | the registered heat-index enrichment (`weather` -> `weatherHeatIndex`) and the raw/final transform `.rte.enrich.energy` |
| `analytics/*.q` | GW or REST adapters (`ANALYTIC_DIR`) | REST endpoints `/energy/{rdb,idb,hdb,meta}`, `/weather/{...}` and, when the dual-mode component is attached, `/content/{hdb,meta}` in the `.endpoints` format |
| `endpoints-examples.q` | readers | q-IPC examples of `.kxgw.query`, including the `all` fan-out |
| `sample_env` | legacy `tick/` and `tick-x/` scripts | the pre-component shared env file, kept until those directories are removed |

The deployment catalog for these samples is [`config/catalog.q`](../config/catalog.q).
Replace the schemas, publishers, enrichments and analytics with your own; regenerate the
catalog with `q core/utils/catalog-gen.q -schemaDir <dir>` and review the placement.

Sources: [energy consumption](https://www.kaggle.com/datasets/vitthalmadane/energy-consumption-time-series-dataset),
[weather](https://www.kaggle.com/datasets/prasad22/weather-data),
[DUKES chapter 1](https://www.gov.uk/government/statistics/energy-chapter-1-digest-of-united-kingdom-energy-statistics-dukes).
