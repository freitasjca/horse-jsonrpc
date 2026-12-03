#!/usr/bin/env bash
# ===========================================================================
#  run-http-gate.sh - build HorseJsonRpcSample (FPC), start it, run the
#  spec-examples.sh HTTP conformance gate, then kill the server.
#
#  Usage (from the repo root or tests/):
#    bash tests/run-http-gate.sh
#
#  Environment (all optional):
#    FPC        compiler       default /usr/bin/fpc (then /usr/local/fpc-trunk/bin/fpc)
#    HORSE_DIR  Horse checkout default <sibling repos>/horse
#    PORT       listen port    default 9300
#
#  Exit 0 when every HTTP check passes, 1 on any failure, 2 on VOID (tool
#  missing, build failed, server did not start).
#
#  Gate: build-fpc.sh (step 1) already proves the package compiles from
#  source; this gate proves every spec example works over a real socket.
# ===========================================================================
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "$HERE/.." && pwd)
PORT=${PORT:-9300}
SRV_PID=
OUT=$(mktemp -d /tmp/jsonrpc-http-gate.XXXXXX)

cleanup() {
  if [ -n "$SRV_PID" ]; then
    kill "$SRV_PID" 2>/dev/null
    wait "$SRV_PID" 2>/dev/null
    echo "(server PID $SRV_PID stopped)"
  fi
}
trap cleanup EXIT

fail()  { echo "VOID  - $1"; exit 2; }
fatal() { echo "FAIL  - $1"; exit 1; }

# --- locate FPC ---------------------------------------------------------------
if [ -z "${FPC:-}" ]; then
  for c in /usr/bin/fpc /usr/local/fpc-trunk/bin/fpc; do
    [ -x "$c" ] && FPC=$c && break
  done
fi
[ -x "${FPC:-}" ] || fail "no FPC compiler found (set FPC=/path/to/fpc)"

# --- check port is free -------------------------------------------------------
if command -v nc >/dev/null 2>&1; then
  nc -z 127.0.0.1 "$PORT" 2>/dev/null && fatal "port $PORT already in use — stop the existing server first"
fi

# --- step 1: build ------------------------------------------------------------
echo "=== step 1: build HorseJsonRpcSample ==="
OUT="$OUT" FPC="$FPC" bash "$HERE/build-fpc.sh" "$REPO_ROOT/samples/HorseJsonRpcSample.dpr"
RC=$?
if [ "$RC" -ne 0 ]; then
  echo "BUILD FAILED (exit $RC) — read the first error above"
  exit "$RC"
fi

EXE="$OUT/HorseJsonRpcSample"
[ -x "$EXE" ] || fail "binary not found at $EXE after a successful build"

# --- step 2: start server -----------------------------------------------------
echo
echo "=== step 2: start server on port $PORT ==="
"$EXE" >"$OUT/server.log" 2>&1 &
SRV_PID=$!
echo "server PID $SRV_PID  (log: $OUT/server.log)"

echo "waiting for /ping..."
READY=0
for i in $(seq 1 20); do
  sleep 1
  PING=$(curl -s --max-time 1 "http://127.0.0.1:$PORT/ping" 2>/dev/null)
  if [ "$PING" = "pong" ]; then
    echo "server ready after ${i}s"
    READY=1
    break
  fi
  # check the server process is still alive
  kill -0 "$SRV_PID" 2>/dev/null || { echo "server exited unexpectedly — log: $OUT/server.log"; cat "$OUT/server.log"; fail "server died before answering /ping"; }
done
[ "$READY" -eq 1 ] || fail "server did not answer /ping in 20s (log: $OUT/server.log)"

# --- step 3: run HTTP conformance ---------------------------------------------
echo
echo "=== step 3: HTTP conformance ==="
bash "$HERE/spec-examples.sh" "http://127.0.0.1:$PORT"
RC=$?
echo
if [ "$RC" -eq 0 ]; then
  echo "=== ALL PASSED ==="
else
  echo "=== FAILED (exit $RC) ==="
  echo "server log: $OUT/server.log"
fi
exit "$RC"
