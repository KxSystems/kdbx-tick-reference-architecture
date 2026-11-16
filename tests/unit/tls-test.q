// tests/unit/tls-test.q — core/utils/tls.q: .tls.dial peer addressing (plaintext / TLS / pinned
// host, loopback fast path, port forms) and the .cli.host / .cli.hostList CLI helpers
// tls.q reads TLS_MODE / TLS_HOST and CLI_ARGS at load: stubbed here.
// Run through: q tests/unit/run-unit.q -suite tls -q
CLI_ARGS:`tpHost`hdbHost!(enlist "db1"; ("h0";"h1"));
setenv[`TLS_MODE;""]; setenv[`TLS_HOST;""];
system"l ",.ut.home,"/core/utils/tls.q";

.ut.feature "plaintext (TLS_MODE unset)";
.ut.match["mode defaults to 0"; {.tls.mode}; 0];
.ut.false["host is not pinned"; {.tls.hostPinned}];
.ut.match["an empty host takes the loopback fast path"; {.tls.dial["";"5010"]}; `::5010];
.ut.match["localhost takes the loopback fast path"; {.tls.dial["localhost";"5010"]}; `::5010];
.ut.match["a remote host dials :host:port (DNS)"; {.tls.dial["rdb-0.svc";"5010"]}; `$":rdb-0.svc:5010"];
.ut.match["a colon-prefixed port is accepted"; {.tls.dial["";":5010"]}; `::5010];
.ut.match["a colon-prefixed port with a host"; {.tls.dial["db1";":5010"]}; `:db1:5010];
.ut.match["a symbol host is accepted"; {.tls.dial[`db1;"5010"]}; `:db1:5010];
.ut.match["a one-char host is still a host"; {.tls.dial[enlist "h";"5010"]}; `:h:5010];
.ut.type["the result is a symbol (hopen target)"; {.tls.dial["";"5010"]}; -11h];

.ut.feature "TLS (TLS_MODE>0)";
.tls.mode:1;
.ut.match["mixed mode: tcps to the given host"; {.tls.dial["rdb-0.svc";"5010"]}; `$":tcps://rdb-0.svc:5010"];
.ut.match["mixed mode: an empty host dials tcps://localhost"; {.tls.dial["";"5010"]}; `$":tcps://localhost:5010"];
.ut.match["mixed mode: colon-prefixed port"; {.tls.dial["";":5010"]}; `$":tcps://localhost:5010"];
.tls.mode:2; .tls.hostPinned:1b; .tls.host:"edge.example";
.ut.match["a pinned host overrides the caller's peer"; {.tls.dial["rdb-0.svc";"5010"]}; `$":tcps://edge.example:5010"];
.ut.match["a pinned host applies to loopback too"; {.tls.dial["";":5010"]}; `$":tcps://edge.example:5010"];
.tls.mode:0; .tls.hostPinned:0b; .tls.host:"localhost";
.ut.match["pinning is ignored in plaintext mode"; {.tls.hostPinned:1b; .tls.host:"edge.example"; r:.tls.dial["rdb-0.svc";"5010"]; .tls.hostPinned:0b; .tls.host:"localhost"; r}; `$":rdb-0.svc:5010"];

.ut.feature "env parsing at load";
.ut.match["TLS_MODE=2 TLS_HOST=x -> mode 2, pinned"; {setenv[`TLS_MODE;enlist "2"]; setenv[`TLS_HOST;"pin.host"]; system"l ",.ut.home,"/core/utils/tls.q"; r:(.tls.mode;.tls.hostPinned;.tls.host); setenv[`TLS_MODE;""]; setenv[`TLS_HOST;""]; system"l ",.ut.home,"/core/utils/tls.q"; r}; (2;1b;"pin.host")];
.ut.match["TLS_MODE=1 without TLS_HOST -> mixed, not pinned, host localhost"; {setenv[`TLS_MODE;enlist "1"]; system"l ",.ut.home,"/core/utils/tls.q"; r:(.tls.mode;.tls.hostPinned;.tls.host); setenv[`TLS_MODE;""]; system"l ",.ut.home,"/core/utils/tls.q"; r}; (1;0b;"localhost")];

.ut.feature ".cli.host / .cli.hostList";
.ut.match["-tpHost present"; {.cli.host`tpHost}; "db1"];
.ut.match["absent -> localhost"; {.cli.host`rdbHost}; "localhost"];
.ut.match["hostList present -> the list as given"; {.cli.hostList[`hdbHost;2]}; ("h0";"h1")];
.ut.match["hostList absent -> n copies of localhost"; {.cli.hostList[`rdbHost;3]}; 3#enlist "localhost"];
.ut.match["hostList absent with n=0 -> empty"; {.cli.hostList[`rdbHost;0]}; ()];
