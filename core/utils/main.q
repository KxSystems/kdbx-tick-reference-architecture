// core/utils/main.q - shared bootstrap for every core process (and every component process)
//
// Load order matters and is the same in every process:
//   1. CLI_ARGS, repository paths (.ra.home / .ra.core), the path helpers
//   2. timer.q      — protected .z.ts dispatcher (.timer.funcs)
//   3. hooks.q      — named .z.pc chain (.hooks.pc)
//   4. logging.q    — kx.log sinks, per-process log file, rollover
//   5. log level    — LOG_LEVEL env or -logLevel CLI
//   6. tls.q        — .tls.dial / .cli.host so every peer address is host- and TLS-aware
//   7. metrics.q    — opt-in /metrics /health /ready on the process port (METRICS_ENABLED=1)
//   8. sub.q        — the shared tickerplant subscriber (.sub.add ...); inert until used
//   9. catalog.q    — the mandatory deployment catalog (loaded, not yet validated)
//  10. part.q       — the partition primitives every writer shares (stubs, build-aside commits,
//      per-table ownership checks, closure records); inert until a writer calls it
//  11. early extensions (RA_EXT_ALL / -extAll) — component files every process needs, e.g.
//      a component that adds a query tier appends it to .catalog.tiers here
//  12. .catalog.validate[] — internal consistency of the catalog, fail-loud
//
// Each process then defines itself and, at its documented extension point, calls
// .ra.extend[] to load its per-process extensions (-ext and RA_EXT_<PROCNAME>). The
// extension point is always after the process's definitions and before its first external
// side effect (connect, boot, mount) and before its timer starts.
//
// Paths: RA_HOME is the repository root (default: the launch directory, which the lifecycle
// scripts guarantee is the project root); RA_CORE is $RA_HOME/core. Processes `cd` into the
// HDB root later, so every path derived here is absolute.

CLI_ARGS:.Q.opt .z.x;

.ra.home:$[count h:getenv`RA_HOME; h; first system"pwd"];
.ra.core:$[count c:getenv`RA_CORE; c; .ra.home,"/core"];
// Resolve a repository-relative path to an absolute one; absolute paths pass through.
.ra.path:{[rel] $[any rel[0] in "/:"; rel; .ra.home,"/",rel]};
.ra.corePath:{[rel] .ra.core,"/",rel};
.ra.load:{[p] system"l ",.ra.path p};
.ra.procName:$[`procName in key CLI_ARGS; first CLI_ARGS`procName; "q"];

.ra.load .ra.corePath"utils/timer.q";
.ra.load .ra.corePath"utils/hooks.q";

// Logging — kx.log with a per-process file sink
{[x]
    .ra.load .ra.corePath"utils/logging.q";
    .log.procStarted[x];
    .log.initFile[x;.z.z];
 }[.ra.procName];

// Log a fatal message and exit — the one way a core process is allowed to die on purpose.
.ra.fatal:{[m] .log.fatal m; exit 1};

// Core contract version (core/VERSION, semver). Components pin the minimum core they need in
// .comp.core; the launcher refuses a component whose major differs (see ARCHITECTURE.md §5.1).
.ra.coreVersion:{[f] if[()~key hsym `$f; .ra.fatal["core/VERSION not found: ",f]]; trim first read0 hsym `$f}[.ra.corePath"VERSION"];

// Log level - default is info. Override via:
//   - env var LOG_LEVEL=debug (or trace, warn, error, fatal)
//   - CLI arg -logLevel debug (takes precedence over env)
// Accepted: `trace`debug`info`warn`error`fatal (kx.log levels).
// Anything else is rejected with a warning and the level stays at info.
.main.validLevels:`trace`debug`info`warn`error`fatal;
{[]
    raw:$[`logLevel in key CLI_ARGS; first CLI_ARGS[`logLevel];
          0<count getenv`LOG_LEVEL; getenv`LOG_LEVEL;
          "info"];
    lvl:`$raw;
    if[not lvl in .main.validLevels;
        .log.warn[("Invalid log level [%s] - accepted: %s. Defaulting to info";
            raw; " " sv string .main.validLevels)];
        lvl:`info;
    ];
    if[lvl<>`info;
        .log.setlvl[lvl];
        .log.info[("Log level set to [%s]"; string lvl)];
    ];
 }[];

.ra.load .ra.corePath"utils/tls.q";
.ra.load .ra.corePath"utils/metrics.q";
.ra.load .ra.corePath"utils/sub.q";

// Load every .q file in a directory, failing loudly instead of silently.
// The inline idiom `system each "l ",/:1_/:string .Q.dd[d;] each key d` has two silent
// failure modes: an unset/empty dir makes `key` return the ROOT NAMESPACE listing (so it
// tries to load "z", "q", ... and dies with an opaque error), and a nonexistent dir makes
// `key` return () so the loop does nothing and the process starts with NO schemas (or no
// analytics) and no error. Both are fatal here.
//
// @param what    {string}    Name of the thing being loaded, for the error message
// @param dir     {string}    Directory path
// @return        {symbol[]}  Files loaded
// `dir` may be a colon-separated list of directories (a component appends its own schema
// directory to SCHEMA_DIR that way); every directory must exist and contain .q files.
.main.loadDir:{[what;dir]
    if[0=count dir; .ra.fatal[what," directory is not set — source the env file first"]];
    dirs:dirs where 0<count each dirs:":" vs dir;
    raze .main.i.loadOneDir[what] each dirs
 };
.main.i.loadOneDir:{[what;dir]
    d:hsym `$dir;
    if[()~key d; .ra.fatal[what," directory not found: ",dir]];
    files:key d;
    files:files where (string files) like "*.q";
    if[0=count files; .ra.fatal["No .q files found in ",what," directory: ",dir]];
    .log.info[("Loading %s from [%s]: %s"; what; dir; `#files)];
    system each "l ",/:1_/:string .Q.dd[d;] each files;
    files
 };

// ── Extensions ───────────────────────────────────────────────────────────
// Components attach to core processes by supplying extension files. Two stages:
//   early  — RA_EXT_ALL (env, space-separated) and -extAll (CLI): loaded right after the
//            catalog, in EVERY process, before validation. For catalog extensions.
//   process — RA_EXT_<PROCNAME> (env) and -ext (CLI): loaded when the process calls
//            .ra.extend[] at its extension point.
// Paths are repository-relative or absolute. A missing file is fatal: a component that was
// asked for but is not there must not be silently skipped.
.ra.i.splitList:{[s] s where 0<count each s:" " vs s};
.ra.i.extFiles:{[cliKey;envKey]
    cli:$[cliKey in key CLI_ARGS; raze .ra.i.splitList each CLI_ARGS cliKey; ()];
    env:$[count v:getenv envKey; .ra.i.splitList v; ()];
    distinct cli,env
 };
.ra.loadExtensions:{[files]
    {[f]
        p:.ra.path f;
        if[()~key hsym `$p; .ra.fatal["Extension file not found: ",p]];
        .log.info["Loading extension [",p,"]"];
        system"l ",p;
     } each files;
    files
 };
.ra.extended:0b;
.ra.extend:{[]
    files:.ra.i.extFiles[`ext; `$"RA_EXT_",.ra.procName];
    .ra.extended:1b;
    .ra.loadExtensions files
 };

.ra.load .ra.corePath"utils/catalog.q";
.ra.load .ra.corePath"utils/part.q";
.ra.loadExtensions .ra.i.extFiles[`extAll; `RA_EXT_ALL];
.catalog.validate[];

.z.exit:{.log.info[("%s process ended with exit code: %r";.ra.procName;x)]};
