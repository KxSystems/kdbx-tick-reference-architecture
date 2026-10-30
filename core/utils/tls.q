// core/utils/tls.q - peer addressing: plaintext or TLS, loopback or DNS
//
// Every hopen in the core goes through .tls.dial so the whole stack is host- and TLS-aware
// without per-process code. Mirrors the -E flag the lifecycle scripts append.
//   TLS_MODE  0 = plaintext only (default), 1 = mixed, 2 = TLS only
//   TLS_HOST  PINS every tcps:// target to this one hostname, which must match a SAN in the
//             server certificate. Set it for bare metal and Compose, where every peer really
//             is the same host. LEAVE IT UNSET ON KUBERNETES: each peer has its own DNS name
//             and .tls.dial then keeps the caller's real peer hostname.
.tls.mode:$[0<count getenv`TLS_MODE; "J"$getenv`TLS_MODE; 0];
.tls.hostPinned:0<count getenv`TLS_HOST;
.tls.host:$[.tls.hostPinned; getenv`TLS_HOST; "localhost"];

// Build a hopen target for a peer at host:port. Ports may be bare ("5010") or colon-prefixed
// (":5010"); an empty host means localhost (the `::port` loopback fast path). A non-localhost
// plaintext host gives `:host:port` so cross-pod dials resolve through DNS.
//
// @param host    {string|symbol}  Peer host ("" / "localhost" for loopback)
// @param port    {string}         Port
// @return        {symbol}         hopen target
.tls.dial:{[host;port]
    h:$[10h=abs type host; host; string host];
    if[0=count h; h:"localhost"];
    p:$[":"=first port; 1_port; port];
    `$$[.tls.mode>0;   ":tcps://",$[.tls.hostPinned; .tls.host; h],":",p;
        h~"localhost"; "::",p;
        ":",h,":",p]
 };

// CLI -*Host lookup with localhost fallback: .cli.host`tpHost reads -tpHost or "localhost".
.cli.host:{[name] $[name in key CLI_ARGS; first CLI_ARGS[name]; "localhost"]};

// Parallel-list version for callers that take a list of peer ports (the leader RDB's
// -hdbPort list). Returns the supplied host list, else n copies of "localhost".
.cli.hostList:{[name;n] $[name in key CLI_ARGS; CLI_ARGS[name]; n#enlist "localhost"]};
