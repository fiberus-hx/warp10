#!/usr/bin/env python3
"""Raw-socket checks of warp10's request limits. Usage: client.py PORT SERVER_PID

The server under test (tests/limits/Main.hx) has maxBodySize = 1 MiB and readTimeout = 2 s.
Exit code 0 when every check passes.
"""
import socket
import sys
import time

PORT = int(sys.argv[1])
PID = int(sys.argv[2])
failed = 0


def check(name, ok, detail=""):
    global failed
    print(("PASS " if ok else "FAIL ") + name + (" -- " + detail if detail and not ok else ""))
    if not ok:
        failed += 1


def rss_kb():
    with open("/proc/%d/status" % PID) as f:
        for line in f:
            if line.startswith("VmRSS:"):
                return int(line.split()[1])
    return 0


def connect():
    s = socket.create_connection(("127.0.0.1", PORT), timeout=10)
    return s


def read_all(s, timeout):
    """Everything the server sends until it closes or `timeout` passes. Returns (bytes, closed)."""
    s.settimeout(timeout)
    data = b""
    try:
        while True:
            chunk = s.recv(65536)
            if not chunk:
                return data, True
            data += chunk
    except socket.timeout:
        return data, False
    except ConnectionResetError:
        return data, True


def status(data):
    try:
        return int(data.split(b" ", 2)[1])
    except Exception:
        return 0


def request(raw, timeout=5):
    s = connect()
    s.sendall(raw)
    data, closed = read_all(s, timeout)
    s.close()
    return status(data), data, closed


# --- a request inside the limits works ---------------------------------------
body = b"x" * 1000
st, data, _ = request(b"POST /echo HTTP/1.1\r\nHost: t\r\nConnection: close\r\nContent-Length: 1000\r\n\r\n" + body)
check("body inside the limit is echoed", st == 200 and data.endswith(body), "status %d" % st)

big = b"y" * (1024 * 1024)
st, data, _ = request(b"POST /echo HTTP/1.1\r\nHost: t\r\nConnection: close\r\nContent-Length: %d\r\n\r\n" % len(big) + big, timeout=10)
check("body of exactly the limit is echoed", st == 200 and data.endswith(big), "status %d" % st)

# --- request forms that the limits must not break -----------------------------
st, data, _ = request(b"GET / HTTP/1.1\r\nHost: t\r\n\r\nGET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
check("two pipelined requests get two answers", data.count(b"HTTP/1.1 200") == 2, "%d answers" % data.count(b"HTTP/1.1 "))

s = connect()
s.sendall(b"GET / HTTP/1.1\r\nHo")
time.sleep(0.4)
s.sendall(b"st: t\r\nConnection: close\r\n\r\n")
data, _ = read_all(s, 5)
s.close()
check("a header split over two packets is accepted", status(data) == 200, "status %d" % status(data))

s = connect()
s.sendall(b"GET / HTTP/1.1\r\nHost: t\r\n\r\n")
s.settimeout(5)
first = s.recv(65536)
time.sleep(0.4)
s.sendall(b"GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
second, _ = read_all(s, 5)
s.close()
check("a second request on a kept-alive connection is answered", status(first) == 200 and status(second) == 200,
      "statuses %d, %d" % (status(first), status(second)))

st, data, _ = request(b"POST /echo HTTP/1.1\r\nHost: t\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n"
                      b"5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n")
check("a chunked body is decoded", st == 200 and data.endswith(b"hello world"), "status %d" % st)

s = connect()
s.sendall(b"POST /echo HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhel")
data, closed = read_all(s, 6)
s.close()
check("a chunked body that stops is cut off", closed, "closed %s" % closed)

# --- Content-Length over the limit: 413, and no memory is reserved ------------
before = rss_kb()
socks = []
for _ in range(20):
    s = connect()
    s.sendall(b"POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 2000000000\r\n\r\n")
    socks.append(s)
results = [read_all(s, 5) for s in socks]
for s in socks:
    s.close()
grown = rss_kb() - before
check("Content-Length over the limit gets 413", all(status(d) == 413 for d, _ in results),
      "statuses %s" % sorted(set(status(d) for d, _ in results)))
check("413 closes the connection", all(c for _, c in results))
check("20 requests with a 2 GB Content-Length reserve no memory", grown < 50 * 1024, "RSS grew %d kB" % grown)

st, _, _ = request(b"POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 1048577\r\n\r\n")
check("one byte over the limit gets 413", st == 413, "status %d" % st)

# --- Content-Length that is not a plain number: 400 ---------------------------
# A value that parses to "no body" would leave the body in the buffer as the next request.
smuggled = b"GET /smuggled HTTP/1.1\r\nHost: t\r\n\r\n"
for value in [b"3000000000", b"99999999999999999999", b"-5", b"abc", b"10 10", b"+5", b"0x10", b""]:
    st, data, closed = request(b"POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: " + value + b"\r\n\r\n" + smuggled)
    ok = st in (400, 413) and closed and data.count(b"HTTP/1.1 ") == 1
    check("Content-Length %r is refused, body is not read as a request" % value.decode(), ok,
          "status %d, %d responses, closed %s" % (st, data.count(b"HTTP/1.1 "), closed))

# --- a header that arrives too slowly: closed after readTimeout ---------------
s = connect()
start = time.time()
closed = False
try:
    for ch in b"GET / HTTP/1.1\r\nHost: t\r\nX-Slow: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa":
        s.sendall(bytes([ch]))
        time.sleep(0.25)
        if time.time() - start > 6:
            break
    data, closed = read_all(s, 3)
except (BrokenPipeError, ConnectionResetError):
    closed = True
took = time.time() - start
s.close()
check("a header sent one byte each 250 ms is cut off", closed and took < 8, "closed %s after %.1f s" % (closed, took))

# --- a body that stops: closed after readTimeout ------------------------------
s = connect()
start = time.time()
s.sendall(b"POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 100\r\n\r\nabc")
data, closed = read_all(s, 6)
took = time.time() - start
s.close()
check("a body that stops gets 408 and a close", closed and status(data) == 408 and 1.5 < took < 5,
      "status %d, closed %s after %.1f s" % (status(data), closed, took))

# --- a body that keeps moving is not cut off -----------------------------------
s = connect()
s.sendall(b"POST /echo HTTP/1.1\r\nHost: t\r\nConnection: close\r\nContent-Length: 6\r\n\r\n")
for ch in b"abcdef":
    time.sleep(1.0)  # 6 s in total, longer than readTimeout; each gap is shorter
    s.sendall(bytes([ch]))
data, _ = read_all(s, 5)
s.close()
check("a slow body that makes progress is accepted", status(data) == 200 and data.endswith(b"abcdef"), "status %d" % status(data))

# --- chunked bodies: the size limit and the size line ---------------------------
CHUNKED = b"POST /echo HTTP/1.1\r\nHost: t\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n"


def timed(raw, timeout=6):
    """Send `raw`; returns (status, seconds until the server closed, closed)."""
    s = connect()
    start = time.time()
    try:
        s.sendall(raw)
    except (BrokenPipeError, ConnectionResetError):
        pass                      # the server refused the request while it was sent: permitted
    data, closed = read_all(s, timeout)
    s.close()
    return status(data), time.time() - start, closed


half = b"80000\r\n" + b"z" * 0x80000 + b"\r\n"            # 512 KiB per chunk
st, took, closed = timed(CHUNKED + half + half + b"1\r\nz\r\n0\r\n\r\n")
check("chunks that add up to one byte over the limit get 413", st == 413 and closed, "status %d" % st)

# A second chunk with a stated size near 2^31: "body so far + size" wrapped to a negative number,
# which is not over the limit, so the server read on (up to 2 GiB).
st, took, closed = timed(CHUNKED + b"1\r\nz\r\n7fffffff\r\n" + b"z" * (3 * 1024 * 1024))
check("a chunk size near 2^31 after the first chunk gets 413 at once", st == 413 and closed and took < 1.5,
      "status %d after %.1f s" % (st, took))

st, took, closed = timed(CHUNKED + b"1" * 100000)
check("a size line that does not end is refused at once", st == 400 and closed and took < 1.5,
      "status %d after %.1f s" % (st, took))

st, took, closed = timed(CHUNKED + b"0\r\n" + b"X-Trailer: y\r\n" * 1000 + b"\r\n")
check("1000 trailer lines are refused", st == 400 and closed, "status %d" % st)

for size in [b"5garbage", b"0x5", b"", b"+5", b"-5", b"5 5", b"000000005", b"ffffffff", b"5\x00"]:
    st, data, closed = request(CHUNKED + size + b"\r\nhello\r\n0\r\n\r\n")
    check("chunk size %r is refused" % size.decode("latin1"), st == 400 and closed, "status %d" % st)
for size in [b"5", b"05", b"5;name=value", b"00000005", b" 5 "]:
    st, data, closed = request(CHUNKED + size + b"\r\nhello\r\n0\r\n\r\n")
    check("chunk size %r is accepted" % size.decode(), st == 200 and data.endswith(b"hello"), "status %d" % st)

# --- request framing: one reading only -----------------------------------------
# Where a proxy in front and this server can read a request in two ways, the bytes after the first
# request can become a request of their own (request smuggling). Each such form gets 400 and a close.
for name, head in [
    ("Content-Length and Transfer-Encoding together", b"Content-Length: 5\r\nTransfer-Encoding: chunked\r\n"),
    ("Content-Length: 0 and Transfer-Encoding together", b"Content-Length: 0\r\nTransfer-Encoding: chunked\r\n"),
    ("two Content-Length headers", b"Content-Length: 5\r\nContent-Length: 5\r\n"),
    ("two different Content-Length headers", b"Content-Length: 0\r\nContent-Length: 5\r\n"),
    ("two Transfer-Encoding headers", b"Transfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n"),
    ("a space before the colon of Content-Length", b"Content-Length : 5\r\n"),
    ("a header line without a colon", b"Content-Length 5\r\n"),
    ("a header name with a tab", b"X\tY: 1\r\n"),
    ("a folded header line", b"X-A: 1\r\n Content-Length: 5\r\n"),
    ("a bare line feed in a header", b"X-A: 1\nContent-Length: 5\r\n"),
    ("a bare carriage return in a header", b"X-A: 1\rContent-Length: 5\r\n"),
    ("a NUL in a header value", b"X-A: 1\x00\r\n"),
    ("Transfer-Encoding: gzip, chunked", b"Transfer-Encoding: gzip, chunked\r\n"),
    ("Transfer-Encoding: xchunked", b"Transfer-Encoding: xchunked\r\n"),
    ("Transfer-Encoding: identity", b"Transfer-Encoding: identity\r\n"),
]:
    st, data, closed = request(b"POST /echo HTTP/1.1\r\nHost: t\r\n" + head + b"\r\n" + b"5\r\nhello\r\n0\r\n\r\n" + smuggled)
    ok = st == 400 and closed and data.count(b"HTTP/1.1 ") == 1
    check("%s: refused, the rest is not read as a request" % name, ok,
          "status %d, %d responses, closed %s" % (st, data.count(b"HTTP/1.1 "), closed))

for line in [b"GET / HTTP/2.0", b"GET / HTTP/1.1 x", b"GET / FOO", b"GET / http/1.1", b"GET /  HTTP/1.1"]:
    st, data, closed = request(line + b"\r\nHost: t\r\n\r\n")
    check("request line %r is refused" % line.decode(), st == 400 and closed, "status %d" % st)
for line in [b"GET / HTTP/1.1", b"GET / HTTP/1.0"]:
    st, data, closed = request(line + b"\r\nHost: t\r\nConnection: close\r\nX-Empty:\r\nX-Tab:\tv\r\nAccept: a/b;q=0.5, */*\r\n\r\n")
    check("request line %r with usual headers is accepted" % line.decode(), st == 200, "status %d" % st)

# --- an idle keep-alive connection still works after all this ------------------
st, data, _ = request(b"GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
check("server still answers", st == 200 and data.endswith(b"ok"), "status %d" % st)

print("%d check(s) failed" % failed if failed else "all checks passed")
sys.exit(1 if failed else 0)
