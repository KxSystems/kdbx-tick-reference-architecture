// tests/unit/fixtures/main-cases.q — the assertions of tests/unit/main-test.q, loaded by it
// after core/utils/main.q is in (not a suite: no -test.q suffix). Expects `tmp` (scratch dir).
.ra.fatal:{[m] 'm};                       / the real one exits the process

.ut.feature "paths";
.ut.match[".ra.home is RA_HOME"; {.ra.home}; .ut.home];
.ut.match[".ra.core defaults to $RA_HOME/core"; {.ra.core}; .ut.home,"/core"];
.ut.match[".ra.path resolves a repository-relative path"; {.ra.path "components/x/y.q"}; .ut.home,"/components/x/y.q"];
.ut.match[".ra.path passes an absolute path through"; {.ra.path "/abs/y.q"}; "/abs/y.q"];
.ut.match[".ra.path passes a :path through"; {.ra.path ":/abs/y.q"}; ":/abs/y.q"];
.ut.match[".ra.corePath"; {.ra.corePath "utils/x.q"}; .ut.home,"/core/utils/x.q"];
.ut.match[".ra.procName comes from -procName"; {.ra.procName}; "UT_MAIN"];
.ut.match["CLI_ARGS is .Q.opt of the command line"; {CLI_ARGS`procName}; enlist "UT_MAIN"];

.ut.feature "core version";
.ut.match[".ra.coreVersion is core/VERSION"; {.ra.coreVersion}; trim first read0 hsym `$.ut.home,"/core/VERSION"];
.ut.true["it is a semver"; {3=count "." vs .ra.coreVersion}];
.ut.true["all three parts are numeric"; {all all each ("." vs .ra.coreVersion) in\: "0123456789"}];

.ut.feature "bootstrap results";
.ut.true["timer.q loaded: .z.ts dispatches .timer.funcs"; {(`funcs in key `.timer) and 100h=type .z.ts}];
.ut.true["hooks.q loaded: .z.pc runs .hooks.pc"; {(`pc in key `.hooks) and 100h=type .z.pc}];
.ut.true["logging.q loaded: .log.info exists"; {`info in key `.log}];
.ut.false["LOG_FILE=0 -> no log file"; {.log.toFile}];
.ut.true["console-only initFile reports success"; {.log.initFile["UT";.z.z]}];
.ut.match["no file handle is held"; {.log.fileHandle}; ()!()];
.ut.true["the daily log roller is on the shared timer"; {`loggingRoller in key .timer.funcs}];
.ut.match[".log.dir honours PROCESS_LOG_DIR"; {.log.dir[]}; getenv`PROCESS_LOG_DIR];
.ut.match["-logLevel debug was applied"; {.log.getlvl[]}; `debug];
.ut.match["valid levels"; {.main.validLevels}; `trace`debug`info`warn`error`fatal];
.ut.true["tls.q loaded"; {`dial in key `.tls}];
.ut.false["metrics.q loaded, disabled by default"; {.metrics.enabled}];
.ut.match["the catalog is loaded from CATALOG_FILE and validated"; {(.catalog.file; key .catalog.placement)}; (.ut.home,"/tests/unit/fixtures/catalog.q"; `trade`quote`tradeRaw)];
.ut.true[".z.exit is set"; {`exit in key `.z}];
.ut.false[".ra.extend has not run yet (the process calls it)"; {.ra.extended}];

.ut.feature ".ra.i.splitList / .ra.i.extFiles";
.ut.match["splits on spaces, dropping empties"; {.ra.i.splitList "a  b c "}; (enlist "a";enlist "b";enlist "c")];
.ut.match["empty -> ()"; {.ra.i.splitList ""}; ()];
.ut.match["neither CLI nor env -> ()"; {.ra.i.extFiles[`ext; `RA_EXT_UT_MAIN]}; ()];
.ut.match["env only"; {setenv[`RA_EXT_UT_MAIN; "f1.q f2.q"]; r:.ra.i.extFiles[`ext; `RA_EXT_UT_MAIN]; setenv[`RA_EXT_UT_MAIN; ""]; r}; ("f1.q";"f2.q")];
.ut.match["CLI before env, distinct"; {setenv[`RA_EXT_UT_MAIN; "f1.q f2.q"]; CLI_ARGS[`ext]:enlist "f2.q f3.q"; r:.ra.i.extFiles[`ext; `RA_EXT_UT_MAIN]; setenv[`RA_EXT_UT_MAIN; ""]; CLI_ARGS::CLI_ARGS _ `ext; r}; ("f2.q";"f3.q";"f1.q")];
.ut.match["a repeated -ext is flattened"; {CLI_ARGS[`ext]:("a.q";"b.q c.q"); r:.ra.i.extFiles[`ext; `RA_EXT_UT_MAIN]; CLI_ARGS::CLI_ARGS _ `ext; r}; ("a.q";"b.q";"c.q")];

.ut.feature ".ra.loadExtensions / .ra.extend";
(hsym `$tmp,"/ext1.q") 0: enlist "EXT1_LOADED:1b;";
(hsym `$tmp,"/ext2.q") 0: enlist "EXT2_LOADED:1b;";
.ut.match["loads each file (absolute paths) and returns them"; {.ra.loadExtensions (tmp,"/ext1.q"; tmp,"/ext2.q")}; (tmp,"/ext1.q"; tmp,"/ext2.q")];
.ut.true["the files ran"; {EXT1_LOADED and EXT2_LOADED}];
.ut.match["a repository-relative path is resolved"; {.ra.loadExtensions enlist "tests/unit/fixtures/catalog.q"}; enlist "tests/unit/fixtures/catalog.q"];
.ut.err["a missing extension file is fatal, naming the path"; {.ra.loadExtensions enlist tmp,"/missing.q"}; "Extension file not found: *missing.q"];
.ut.match["no files -> ()"; {.ra.loadExtensions ()}; ()];
.ut.match[".ra.extend loads RA_EXT_<PROCNAME>"; {EXT1_LOADED::0b; setenv[`RA_EXT_UT_MAIN; tmp,"/ext1.q"]; r:.ra.extend[]; setenv[`RA_EXT_UT_MAIN; ""]; (r; EXT1_LOADED; .ra.extended)}; (enlist tmp,"/ext1.q"; 1b; 1b)];

.ut.feature ".main.loadDir";
system"mkdir -p ",tmp,"/schemas ",tmp,"/schemas2 ",tmp,"/empty";
(hsym `$tmp,"/schemas/a.q") 0: enlist "utA:([] time:`timespan$(); sym:`symbol$());";
(hsym `$tmp,"/schemas/b.q") 0: enlist "utB:([] time:`timespan$(); sym:`symbol$());";
(hsym `$tmp,"/schemas/notes.txt") 0: enlist "not a q file";
(hsym `$tmp,"/schemas2/c.q") 0: enlist "utC:([] time:`timespan$(); sym:`symbol$());";
.ut.match["loads every .q file and returns their names"; {.main.loadDir["Schema"; tmp,"/schemas"]}; `a.q`b.q];
.ut.true["the tables are defined"; {all `utA`utB in tables`.}];
.ut.match["a colon-separated list loads every directory"; {.main.loadDir["Schema"; (tmp,"/schemas"),":",tmp,"/schemas2"]}; `a.q`b.q`c.q];
.ut.match["empty entries in the list are ignored"; {.main.loadDir["Schema"; ":",(tmp,"/schemas2"),"::"]}; enlist `c.q];
.ut.err["an unset directory is fatal"; {.main.loadDir["Schema"; ""]}; "Schema directory is not set*"];
.ut.err["a missing directory is fatal, naming it"; {.main.loadDir["Schema"; tmp,"/nope"]}; "Schema directory not found: *nope"];
.ut.err["a directory with no .q files is fatal"; {.main.loadDir["Analytics"; tmp,"/empty"]}; "No .q files found in Analytics directory: *"];
.ut.err["one bad directory in a list is fatal"; {.main.loadDir["Schema"; (tmp,"/schemas"),":",tmp,"/nope"]}; "Schema directory not found: *nope"];
