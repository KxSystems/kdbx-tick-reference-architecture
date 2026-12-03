# Tick-X Reference Architecture

## Introduction

The Tick-X Reference Architecture contains basic and scalable reference architectures and deployment instructions using KDB-X. The aim is to allow users to quickly deploy a full tickerplant system configuration to ingest & persist data into the database processes with the ability to query from both simultaneously. We also leverage the use of KDB-X modules where relevant for a slightly enhanced experience of typical Tick architecture.

Each reference architecture contains a detailed README on how to deploy the architecture and basic usage instructions. Please visit and register to the [KX Developer Center](https://developer.kx.com) for further information on KDB-X with documentation on usage, modules, walk through examples, and tutorials.

## Repository

### [core](./core/README.md) + [components](./components/README.md)

- the hardened core tick stack (TP / FH / RDB / HDB / RTE / GW) plus self-contained pluggable
  components attached with `./core/scripts/startup.sh -c <name>[,<name>]`: intraday writedown,
  query scaling, the structured query API, batch ingest, dual mode (text + vectors), document
  ingest, GPU search, the MCP server, and deployment templates. [OPERATIONS.md](./OPERATIONS.md)
  is the operator's guide (prerequisites, attach recipe, ports, verified compositions);
  [ARCHITECTURE.md](./ARCHITECTURE.md) the design; [CONTRIBUTING.md](./CONTRIBUTING.md) how to
  add a component or change the core

The two original stacked variants remain runnable until the component set replaces them:

### [tick](./tick/README.md)

- basic Tick architecture with some additional customization beyond the barebones [KDB-X System Architecure](https://code.kx.com/kdb-x/how_to/manage_streaming_data/architecture.html) outlined in the KDB-X documentation

### [tick-x](./tick-x/README.md)

- An extension of base Tick that introduces an intraday database and writedown only RDB process. The main RDB is dedicated to receiving TP data and periodically flushing int-partitions to disk; a chained RDB subscribes to the TP in parallel and serves all `rdb` queries (so the writedown RDB never blocks); an IDB process loads the flushed int-partitions and serves them as the `idb` tier through the gateway
- This is the original stacked variant and is kept as it is. Its chained RDB is not part of the component design: the [intraday-writedown](./components/intraday-writedown/README.md) component replaces the writedown-only RDB and the chained RDB with a standalone writedown database (WDB), which is the only process that writes the persisted tables. The core RDB keeps serving the `rdb` tier (it drops the rows the WDB has flushed and holds a closed day, capped, until the WDB confirms it), and the IDB serves the current day's flushed rows as the `idb` tier. `CHAINED_RDB_PORT` does not exist in the component stack

## Repository Structure

<details>
<summary>Directory Tree</summary>

```
kdbx-tick-reference-architecture/
├── app/                   runtime data when no -e file is given (hdb/ idb/ proclogs/ tplogs/), gitignored
├── arch/                  one .drawio.png per component plus core and composed (arch/compose.sh); tick, tick-x
├── config/catalog.q       the deployment catalog for the shipped samples
├── core/                  the hardened tick stack: src/ utils/ scripts/ tests/ VERSION (see core/README.md)
├── components/            one directory per pluggable component (see components/README.md)
├── reports/               dated work reports
├── samples/
│   ├── analytics/
│   ├── data/
│   ├── enrichments/
│   ├── env/core.env
│   ├── schemas/
│   └── sample_env         legacy tick/ and tick-x/ env
├── tests/                 contract tests, unit runner (unit/), oracle (oracle/), legacy run-e2e.sh
├── tick/
│   ├── README.md
│   ├── scripts/
│   │   ├── fh-timer.sh
│   │   ├── processes.sh
│   │   ├── restart.sh
│   │   ├── shutdown.sh
│   │   └── startup.sh
│   ├── src/
│   │   ├── client.q
│   │   ├── fh.q
│   │   ├── gw.q
│   │   ├── hdb.q
│   │   ├── rdb.q
│   │   ├── rte.q
│   │   ├── tick.q
│   │   └── u.q
│   ├── tests/
│   │   ├── api-test.q
│   │   ├── e2e-test.q
│   │   └── rest-test.q
│   └── utils/
│       ├── logging.q
│       ├── main.q
│       └── timer.q
└── tick-x/
    ├── README.md
    ├── scripts/
    │   ├── fh-timer.sh
    │   ├── processes.sh
    │   ├── restart.sh
    │   ├── shutdown.sh
    │   └── startup.sh
    ├── src/
    │   ├── client.q
    │   ├── fh.q
    │   ├── gw.q
    │   ├── hdb.q
    │   ├── idb.q
    │   ├── rdb.q
    │   ├── chainedrdb.q
    │   ├── rte.q
    │   ├── tick.q
    │   └── u.q
    ├── tests/
    │   ├── api-test.q
    │   ├── e2e-test.q
    │   └── rest-test.q
    └── utils/
        ├── logging.q
        ├── main.q
        └── timer.q
```

</details>


Copyright 2026 KX Systems, Inc