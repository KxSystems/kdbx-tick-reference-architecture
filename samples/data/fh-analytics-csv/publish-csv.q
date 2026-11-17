// CSV-backed feed publishers — an alternative FH_ANALYTIC_DIR for the core FH.
//
// Parses the sample CSVs under $SAMPLE_DATA/structured into the TP schemas and publishes a
// random sample of rows per tick. Point FH_ANALYTIC_DIR at this directory instead of
// samples/data/fh-analytics to use it.

sampleDataDir:getenv `SAMPLE_DATA;

// Energy readings -> energyRaw (the RTE derives timeWindow and republishes to energy)
.fh.parse.energy:{[csvFile]
    raw:("IDTF";enlist ",") 0: `$(sampleDataDir,"/structured/",csvFile);
    raw:`idx`date`timeWindow`consumption xcol raw;
    t:update time:(count date)#.z.N, sym:`$string idx from raw;
    `time`sym`consumption#t
    };

// Weather observations -> weather
.fh.parse.weather:{[csvFile]
    raw:("SZFFFF";enlist ",") 0: `$(sampleDataDir,"/structured/",csvFile);
    raw:`location`dateTime`temp`humidity`precipitation`windSpeed xcol raw;
    t:update time:(count dateTime)#.z.N, sym:location from raw;
    `time`sym`dateTime`temp`humidity`precipitation`windSpeed#t
    };

.fh.upsert.csvSample:{[]
    eData:10?.fh.parse.energy["KwhConsumptionBlower78_1.csv"];
    wData:10?.fh.parse.weather["weather_data.csv"];
    neg[TP_H](".u.upd";`energyRaw;value flip eData);
    neg[TP_H](".u.upd";`weather;value flip wData);
    .log.info["Upsert OK | energyRaw rows:",(string count eData), " | weather rows:", (string count wData)];
    };
