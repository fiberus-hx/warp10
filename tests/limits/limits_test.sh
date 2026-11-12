#!/bin/bash
# limits_test.sh - request limits of the warp10 server: body size, Content-Length parsing, read timeouts.
# Build first: make release. Usage: ./limits_test.sh

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PORT=8097
LOG="$(mktemp)"

if [ ! -f "$SCRIPT_DIR/bin/Main" ]; then
    echo "ERROR: $SCRIPT_DIR/bin/Main not found. Run 'make release' first."
    exit 1
fi
if fuser "$PORT/tcp" >/dev/null 2>&1; then
    echo "ERROR: port $PORT is in use."
    exit 1
fi

cd "$SCRIPT_DIR/bin"
./Main >"$LOG" 2>&1 &
SERVER_PID=$!
trap 'kill -9 $SERVER_PID 2>/dev/null; rm -f "$LOG"' EXIT

for _ in $(seq 1 50); do
    grep -q "limits server ready" "$LOG" && break
    sleep 0.1
done
if ! grep -q "limits server ready" "$LOG"; then
    echo "ERROR: server did not start:"
    cat "$LOG"
    exit 1
fi

python3 -u "$SCRIPT_DIR/client.py" "$PORT" "$SERVER_PID"
RC=$?

if ! kill -0 $SERVER_PID 2>/dev/null; then
    echo "FAIL server died during the test:"
    tail -20 "$LOG"
    RC=1
fi

# A second server on the same port must not start: with SO_REUSEPORT the bind alone succeeds, and
# the kernel would split the connections between the two processes.
LOG2="$(mktemp)"
timeout 5 ./Main >"$LOG2" 2>&1
RC2=$?
if [ $RC2 -ne 0 ] && [ $RC2 -ne 124 ] && grep -q "port is in use" "$LOG2" && ! grep -q "limits server ready" "$LOG2"; then
    echo "PASS a second server on the same port does not start (exit code $RC2)"
else
    echo "FAIL a second server on the same port does not start -- exit code $RC2:"
    tail -5 "$LOG2"
    RC=1
fi
rm -f "$LOG2"
if [ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/")" = "200" ]; then
    echo "PASS the first server still answers"
else
    echo "FAIL the first server still answers"
    RC=1
fi
exit $RC
