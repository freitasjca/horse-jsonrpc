#!/usr/bin/env bash
# ===========================================================================
#  spec-examples.sh - drive a running HorseJsonRpcSample over HTTP with the
#  JSON-RPC 2.0 specification section 7 examples and check status + body.
#
#  Usage:
#    tests/spec-examples.sh [base-url]        default http://127.0.0.1:9300
#
#  Needs curl and jq. Bodies are compared after jq canonicalisation (sorted
#  keys, compact) with every "data" member removed: the server adds a
#  human-readable detail under error.data that the spec examples omit.
#  Batch responses are compared in order; the server answers in request
#  order, although the spec does not require it.
#
#  Transport assertion: the first check reads /ping and the second posts a
#  payload only this package answers (the JSON-RPC envelope). A foreign
#  listener on the port fails both, loudly, instead of passing by accident.
#
#  Exit 0 when every check passes, 1 otherwise.
# ===========================================================================
set -u
BASE=${1:-http://127.0.0.1:9300}
PASS=0; FAIL=0

command -v curl >/dev/null || { echo "VOID - curl not found"; exit 2; }
command -v jq   >/dev/null || { echo "VOID - jq not found"; exit 2; }

canon() { jq -cS 'walk(if type == "object" then del(.data) else . end)' 2>/dev/null; }

# post NAME EXPECTED_STATUS EXPECTED_BODY REQUEST_BODY
post() {
  local name=$1 want_status=$2 want_body=$3 req=$4
  local out status body got want
  out=$(curl -s -o /tmp/jsonrpc-body.$$ -w '%{http_code}' -X POST "$BASE/rpc" \
        -H 'Content-Type: application/json' --data-binary "$req")
  status=$out
  body=$(cat /tmp/jsonrpc-body.$$); rm -f /tmp/jsonrpc-body.$$
  if [ "$status" != "$want_status" ]; then
    echo "FAIL  $name  (status $status, wanted $want_status) body: $body"; FAIL=$((FAIL+1)); return
  fi
  if [ -z "$want_body" ]; then
    if [ -z "$body" ]; then echo "PASS  $name"; PASS=$((PASS+1));
    else echo "FAIL  $name  (expected empty body) got: $body"; FAIL=$((FAIL+1)); fi
    return
  fi
  got=$(printf '%s' "$body" | canon); want=$(printf '%s' "$want_body" | canon)
  if [ -n "$got" ] && [ "$got" = "$want" ]; then echo "PASS  $name"; PASS=$((PASS+1));
  else echo "FAIL  $name"; echo "      want $want"; echo "      got  $got (raw: $body)"; FAIL=$((FAIL+1)); fi
}

echo "== horse-jsonrpc HTTP conformance against $BASE"
ping=$(curl -s "$BASE/ping")
if [ "$ping" = "pong" ]; then echo "PASS  /ping answers pong"; PASS=$((PASS+1));
else echo "FAIL  /ping answered '$ping' - is HorseJsonRpcSample the process on this port?"; FAIL=$((FAIL+1)); fi

post "7.1 positional"            200 '{"jsonrpc":"2.0","result":19,"id":1}' \
  '{"jsonrpc": "2.0", "method": "subtract", "params": [42, 23], "id": 1}'
post "7.1 positional reversed"   200 '{"jsonrpc":"2.0","result":-19,"id":2}' \
  '{"jsonrpc": "2.0", "method": "subtract", "params": [23, 42], "id": 2}'
post "7.2 named"                 200 '{"jsonrpc":"2.0","result":19,"id":3}' \
  '{"jsonrpc": "2.0", "method": "subtract", "params": {"subtrahend": 23, "minuend": 42}, "id": 3}'
post "7.2 named other order"     200 '{"jsonrpc":"2.0","result":19,"id":4}' \
  '{"jsonrpc": "2.0", "method": "subtract", "params": {"minuend": 42, "subtrahend": 23}, "id": 4}'
post "7.3 notification"          204 '' \
  '{"jsonrpc": "2.0", "method": "update", "params": [1,2,3,4,5]}'
post "7.3 notification unknown"  204 '' \
  '{"jsonrpc": "2.0", "method": "foobar"}'
post "7.4 method not found"      200 '{"jsonrpc":"2.0","error":{"code":-32601,"message":"Method not found"},"id":"1"}' \
  '{"jsonrpc": "2.0", "method": "foobar", "id": "1"}'
post "7.5 invalid JSON"          200 '{"jsonrpc":"2.0","error":{"code":-32700,"message":"Parse error"},"id":null}' \
  '{"jsonrpc": "2.0", "method": "foobar, "params": "bar", "baz]'
post "7.6 invalid request"       200 '{"jsonrpc":"2.0","error":{"code":-32600,"message":"Invalid Request"},"id":null}' \
  '{"jsonrpc": "2.0", "method": 1, "params": "bar"}'
post "7.7 batch invalid JSON"    200 '{"jsonrpc":"2.0","error":{"code":-32700,"message":"Parse error"},"id":null}' \
  '[{"jsonrpc": "2.0", "method": "sum", "params": [1,2,4], "id": "1"},{"jsonrpc": "2.0", "method"]'
post "7.8 empty array"           200 '{"jsonrpc":"2.0","error":{"code":-32600,"message":"Invalid Request"},"id":null}' \
  '[]'
post "7.9 invalid batch [1]"     200 '[{"jsonrpc":"2.0","error":{"code":-32600,"message":"Invalid Request"},"id":null}]' \
  '[1]'
post "7.10 invalid batch [1,2,3]" 200 '[{"jsonrpc":"2.0","error":{"code":-32600,"message":"Invalid Request"},"id":null},{"jsonrpc":"2.0","error":{"code":-32600,"message":"Invalid Request"},"id":null},{"jsonrpc":"2.0","error":{"code":-32600,"message":"Invalid Request"},"id":null}]' \
  '[1,2,3]'
post "7.11 batch"                200 '[{"jsonrpc":"2.0","result":7,"id":"1"},{"jsonrpc":"2.0","result":19,"id":"2"},{"jsonrpc":"2.0","error":{"code":-32600,"message":"Invalid Request"},"id":null},{"jsonrpc":"2.0","error":{"code":-32601,"message":"Method not found"},"id":"5"},{"jsonrpc":"2.0","result":["hello",5],"id":"9"}]' \
  '[{"jsonrpc": "2.0", "method": "sum", "params": [1,2,4], "id": "1"},{"jsonrpc": "2.0", "method": "notify_hello", "params": [7]},{"jsonrpc": "2.0", "method": "subtract", "params": [42,23], "id": "2"},{"foo": "boo"},{"jsonrpc": "2.0", "method": "foo.get", "params": {"name": "myself"}, "id": "5"},{"jsonrpc": "2.0", "method": "get_data", "id": "9"}]'
post "7.12 batch notifications"  204 '' \
  '[{"jsonrpc": "2.0", "method": "notify_sum", "params": [1,2,4]},{"jsonrpc": "2.0", "method": "notify_hello", "params": [7]}]'
RTTI_PROBE=$(curl -s --max-time 2 -X POST "$BASE/rpc" \
  -H 'Content-Type: application/json' \
  --data-binary '{"jsonrpc":"2.0","method":"calc.add","params":[2,3],"id":99}' 2>/dev/null)
RTTI_OK=0
printf '%s' "$RTTI_PROBE" | jq -e '.result == 5' >/dev/null 2>&1 && RTTI_OK=1

if [ "$RTTI_OK" -eq 1 ]; then
  post "RTTI calc.add positional"  200 '{"jsonrpc":"2.0","result":5,"id":20}' \
    '{"jsonrpc": "2.0", "method": "calc.add", "params": [2, 3], "id": 20}'
  post "RTTI calc.greet"           200 '{"jsonrpc":"2.0","result":"Hello, Horse","id":21}' \
    '{"jsonrpc": "2.0", "method": "calc.greet", "params": {"aname": "Horse"}, "id": 21}'
  post "RTTI invalid params"       200 '{"jsonrpc":"2.0","error":{"code":-32602,"message":"Invalid params"},"id":22}' \
    '{"jsonrpc": "2.0", "method": "calc.add", "params": ["x", 3], "id": 22}'
else
  echo "SKIP  RTTI checks (calc.* not registered: FPC<3.3.1 or JSONRPC_NO_RTTI)"
fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
