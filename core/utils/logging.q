// core/utils/logging.q - kx.log with a per-process log file
//
// Every process logs through .log.* (kx.log). By default the console sinks are replaced with
// one file per process under PROCESS_LOG_DIR named <procName>_<datetime>.log, rolled daily.
//
// Container log shipping. Both parse the env var rather than matching it: getenv returns a
// char VECTOR, so `"1"~getenv`X` compares an atom to a vector and is always 0b.
//   LOG_STDOUT=1  keep the stderr/stdout sinks IN ADDITION to the log file, so
//                 `kubectl logs` / a log collector sees the same lines the file gets.
//   LOG_FILE=0    open no log file at all — console only; a pod then needs no proclogs
//                 volume and no rollover. PROCESS_LOG_DIR is not required in this mode.
.logger:use`kx.log;
.log:.logger.createLog[];

.log.fileHandle:()!();

.log.i.envJ:{[k;d] v:getenv k; $[0=count v; d; "J"$v]};
.log.toStdout:1=.log.i.envJ[`LOG_STDOUT; 0];
.log.toFile:1=.log.i.envJ[`LOG_FILE; 1];

// Log directory: PROCESS_LOG_DIR, else app/proclogs under the repository root.
.log.dir:{[] $[count d:getenv`PROCESS_LOG_DIR; d; .ra.home,"/app/proclogs"]};

// Initialise the log file
//  - proc == string to prepend to log file name, e.g. "TP"
//  - dt   == datetime to append to log file name, e.g. .z.z
// Returns 1b when logging is set up (file open, or console-only mode), 0b when the file
// could not be opened and the console sinks were retained instead.
.log.initFile:{[proc;dt]
    if[not .log.toFile; :1b];
    dir:.log.dir[];
    system "mkdir -p \"",dir,"\"";
    timeStr:ssr[;;""]/[string dt;(".";":")];
    fp:hsym `$dir,"/",proc,"_",timeStr,".log";
    // Open the file BEFORE dropping the console sinks: if hopen fails (disk full, mount
    // gone at a midnight rollover) the process keeps a sink to complain through.
    h:@[hopen; fp; {[e] -2 "ERROR: failed to open log file: ",e; 0Ni}];
    if[null h;
        -2 "ERROR: retaining console log sinks (file logging unavailable)";
        :0b];
    if[not .log.toStdout;
        .log.remove[1;`trace`debug`info`warn];
        .log.remove[2;`error`fatal];
    ];
    .log.fileHandle[h]:"D"$first "T" vs timeStr;
    .log.add[h;`trace`debug`info`warn`error`fatal];
    1b
 };

// Roll the log file to a new date. Opens the NEW file before retiring the old one so a
// failure never leaves the process without a sink.
//  - proc == string to prepend to log file name
//  - d    == date for the new file, e.g. .z.d
.log.rollover:{[proc;d]
    old:first key .log.fileHandle;
    if[not .log.initFile[proc; `datetime$d];
        -2 "ERROR: log rollover failed; continuing with the previous log file";
        :0b];
    .log.remove[old;`trace`debug`info`warn`error`fatal];
    @[hclose; old; ::];
    .log.fileHandle:.log.fileHandle _ old;
    1b
 };

// Daily rollover on the shared timer
if[count key `.timer;
    .timer.funcs[`loggingRoller]:{[]
        if[0=count .log.fileHandle; :()];
        if[first[value .log.fileHandle]=.z.d-1;
            .log.rollover[first CLI_ARGS[`procName];.z.d]
        ];
    };
 ];

// Show the q command that was run to start the current process.
.log.procStarted:{[proc] .log.info proc," started using command:\t ", " " sv .z.X};
