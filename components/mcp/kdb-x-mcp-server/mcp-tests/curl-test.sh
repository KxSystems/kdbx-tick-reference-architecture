#!/usr/bin/env bash
set -euo pipefail

URL="${MCP_TEST_URL:-http://${KDBX_MCP_HOST:-127.0.0.1}:${KDBX_MCP_PORT:-8000}/mcp}"
PROTO="2025-06-18"
TABLE="${TABLE:-vectors}"
INDEX="${INDEX:-hnsw0}"

command -v curl >/dev/null 2>&1 || { echo "ERROR: curl not found" >&2; exit 1; }
HAVE_JQ=0; command -v jq >/dev/null 2>&1 && HAVE_JQ=1

# --- round-trip timing ---
# Nanosecond wall-clock (GNU date). Falls back to second precision where %N is
# unsupported (e.g. BSD date) so the arithmetic never chokes on a literal "N".
_now_ns() { local n; n="$(date +%s%N)"; case "$n" in *[!0-9]*) date +%s000000000;; *) printf '%s' "$n";; esac; }
# Run a command, printing its round-trip wall-time (ms) to stderr — stderr so it
# never contaminates the JSON on stdout that show() parses. set -e is neutralised
# around the call so a non-zero tool exit is still timed and reported.
timed() {   # label  cmd...
  local label="$1"; shift
  local t0 t1 rc=0
  t0="$(_now_ns)"
  "$@" || rc=$?
  t1="$(_now_ns)"
  printf '   time  %-18s %6d ms\n' "$label" $(( (t1 - t0) / 1000000 )) >&2
  return "$rc"
}

HDR_FILE="$(mktemp)"
trap 'rm -f "$HDR_FILE"' EXIT

# Strip SSE framing; pass plain JSON through unchanged.
sse_data() {
  local body; body="$(cat)"
  if printf '%s\n' "$body" | grep -q '^data: '; then
    printf '%s\n' "$body" | sed -n 's/^data: //p'
  else
    printf '%s\n' "$body"
  fi
}

# Surface a tool's JSON payload (result.content[0].text) when present, else raw.
# Never pipe non-JSON into jq — a plain-text tool message (e.g. "No results from
# BM25 search") or a leaked/error line would otherwise surface as a cryptic
# "jq: Invalid numeric literal" instead of the actual text. Fall back to raw.
show() {
  local resp="$1"
  if [[ "$HAVE_JQ" -ne 1 ]]; then printf '%s\n' "$resp"; return; fi
  # Whole response not valid JSON (curl/SSE/handshake error) -> show verbatim.
  if ! printf '%s' "$resp" | jq -e . >/dev/null 2>&1; then
    printf '%s\n' "$resp"; return
  fi
  local text
  if text="$(printf '%s' "$resp" | jq -e -r '.result.content[0].text' 2>/dev/null)"; then
    # Payload text present: pretty-print only if it is itself JSON, else raw.
    if printf '%s' "$text" | jq -e . >/dev/null 2>&1; then
      printf '%s' "$text" | jq .
    else
      printf '%s\n' "$text"
    fi
  else
    printf '%s' "$resp" | jq .
  fi
}

# --- handshake ---
init_body='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"'"$PROTO"'","capabilities":{},"clientInfo":{"name":"curl-test","version":"0"}}}'
_h0="$(_now_ns)"
INIT_RESP="$(curl -sSL -D "$HDR_FILE" -X POST "$URL" \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -d "$init_body" | sse_data)"
_h1="$(_now_ns)"

SID="$(grep -i '^mcp-session-id:' "$HDR_FILE" | tail -1 | awk '{print $2}' | tr -d '\r')"
[[ -n "$SID" ]] || { echo "ERROR: no Mcp-Session-Id from $URL — is the MCP server up?" >&2; exit 1; }

if [[ "$HAVE_JQ" -eq 1 ]]; then
  NEG="$(printf '%s' "$INIT_RESP" | jq -r '.result.protocolVersion // empty' 2>/dev/null || true)"
  [[ -n "$NEG" ]] && PROTO="$NEG"
fi
echo ">> $URL  (session ${SID}, protocol ${PROTO})"
printf '   time  %-18s %6d ms\n' "initialize" $(( (_h1 - _h0) / 1000000 )) >&2

post() {
  curl -sSL -X POST "$URL" \
    -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' \
    -H "Mcp-Session-Id: $SID" \
    -H "MCP-Protocol-Version: $PROTO" \
    -d "$1"
}

post '{"jsonrpc":"2.0","method":"notifications/initialized"}' >/dev/null 2>&1 || true

# --- tool helpers ---
call_tool() {   # name  json-args
  post '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"'"$1"'","arguments":'"$2"'}}' | sse_data
}
do_list()    { post '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' | sse_data; }
do_indexes() { call_tool kdbx_list_indexes '{}'; }
do_search()  {
  local q="${1:-counterparty exposure to ACME}"
  echo ">> kdbx_search: \"$q\"  [table=$TABLE index=$INDEX]" >&2
  call_tool kdbx_search '{"table":"'"$TABLE"'","query":"'"$q"'","index":"'"$INDEX"'","n":5}'
}
do_tokens()  {
  local q="${1:-counterparty exposure to ACME}"
  echo ">> kdbx_search_tokens: \"$q\"  [table=$TABLE]" >&2
  call_tool kdbx_search_tokens '{"table":"'"$TABLE"'","query":"'"$q"'","n":5}'
}
# One call: embed -> dense search -> join hits back to content -> ranked message
# text. `search_table` is the dense-indexed table; the lookup is always `content`.
do_chat()    {
  local q="${1:-counterparty exposure to ACME}"
  echo ">> kdbx_search_content: \"$q\"  [search_table=$TABLE index=$INDEX]" >&2
  call_tool kdbx_search_content '{"search_table":"'"$TABLE"'","query":"'"$q"'","index":"'"$INDEX"'","n":10}'
}
# Dense (HNSW) + sparse (BM25) fused via reciprocal-rank-fusion. Returns ranked
# vectorIDs, not message text; both legs run against the indexed vectors table.
do_hybrid()  {
  local q="${1:-counterparty exposure to ACME}"
  echo ">> kdbx_hybrid_search: \"$q\"  [table=$TABLE index=$INDEX]" >&2
  call_tool kdbx_hybrid_search '{"table":"'"$TABLE"'","query":"'"$q"'","index":"'"$INDEX"'","n":10}'
}

# --- dispatch ---
cmd="${1:-smoke}"
case "$cmd" in
  list)    show "$(timed tools/list do_list)" ;;
  indexes) show "$(timed kdbx_list_indexes do_indexes)" ;;
  search)  show "$(timed kdbx_search do_search "${2:-}")" ;;
  tokens)  show "$(timed kdbx_search_tokens do_tokens "${2:-}")" ;;
  content)    show "$(timed kdbx_search_content do_chat "${2:-}")" ;;
  hybrid)  show "$(timed kdbx_hybrid_search do_hybrid "${2:-}")" ;;
  call)
    tool="${2:-}"; [[ -n "$tool" ]] || { echo "Usage: $0 call <tool> '<json-args>'" >&2; exit 1; }
    args="${3:-}"; [[ -n "$args" ]] || args='{}'
    show "$(timed "$tool" call_tool "$tool" "$args")" ;;
  smoke)
    echo "== tools/list =="        ; show "$(timed tools/list do_list)"
    echo "== kdbx_list_indexes ==" ; show "$(timed kdbx_list_indexes do_indexes)"
    echo "== kdbx_search =="        ; show "$(timed kdbx_search do_search)"
    echo "== kdbx_search_tokens ==" ; show "$(timed kdbx_search_tokens do_tokens)"
    echo "== kdbx_search_content =="   ; show "$(timed kdbx_search_content do_chat)"
    echo "== kdbx_hybrid_search ==" ; show "$(timed kdbx_hybrid_search do_hybrid)" ;;
  *) echo "Usage: $0 {smoke|list|indexes|search [q]|tokens [q]|content [q]|hybrid [q]|call <tool> '<json-args>'}" >&2; exit 1 ;;
esac
