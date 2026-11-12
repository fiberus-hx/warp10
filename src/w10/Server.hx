package w10;

import haxe.io.Bytes;
import fiberus.io.FD;
import fiberus.io.OpenFlags;
import fiberus.io.Timer;
import fiberus.Fiber;
import w10.types.Types;
import w10.types.HttpMethod;
import w10.types.HttpStatus;
import w10.types.Hook;
import w10.utils.Http;

/**
 * Core HTTP server engine for Warp10.
 *
 * Architecture (same proven model as the Fiberus HTTP benchmark):
 * - Multiple parallel accept loops with SO_REUSEPORT
 * - Kernel distributes connections across accept threads
 * - One fiber per connection via Fiber.spawn() on the accepting carrier
 * - All I/O (accept, recv, send) suspends fibers via io_uring
 * - HTTP/1.1 keep-alive by default
 *
 * The Server does not own routes -- it delegates to a Router for
 * path matching and handler dispatch.
 */
class Server {
	// GC Rework 5 Phase 5b: env-gated per-request local collection.
	// Matches BEAM fullsweep_after:0 + Bandit :erlang.garbage_collect().
	// Cached once at class-load so getenv isn't called per request.
	static final perRequestGc:Bool = Sys.getEnv("FIBERUS_PER_REQUEST_GC") == "1";

	var router:Router;
	var config:ServerConfig;
	var logger:Null<w10.utils.Logger>;

	// Resolved config values with defaults applied
	var acceptThreads:Int;
	var maxHeaderSize:Int;
	var maxBodySize:Int;
	var recvBufSize:Int;
	var keepAliveTimeout:Int;
	var readTimeout:Int;
	var maxRequestsPerConn:Int;
	var backlog:Int;

	public function new(router:Router, ?config:ServerConfig, ?logger:w10.utils.Logger) {
		this.router = router;
		this.config = config != null ? config : {};
		this.logger = logger;

		// Apply defaults
		acceptThreads = this.config.acceptThreads != null ? this.config.acceptThreads : 4;
		maxHeaderSize = this.config.maxHeaderSize != null ? this.config.maxHeaderSize : 8192;
		maxBodySize = this.config.maxBodySize != null ? this.config.maxBodySize : 256 * 1024 * 1024;
		recvBufSize = this.config.recvBufferSize != null ? this.config.recvBufferSize : 4096;
		keepAliveTimeout = this.config.keepAliveTimeout != null ? this.config.keepAliveTimeout : 15000;
		readTimeout = this.config.readTimeout != null ? this.config.readTimeout : 15000;
		maxRequestsPerConn = this.config.maxRequestsPerConnection != null ? this.config.maxRequestsPerConnection : 1000;
		backlog = this.config.backlog != null ? this.config.backlog : 4096;
	}

	/**
	 * Start the server on the given host and port.
	 *
	 * Creates worker threads and spawns accept loops across them.
	 * Calls the callback once every listening socket is bound.
	 * Throws when the port is in use or a socket cannot be bound.
	 * This method blocks the calling fiber (runs the main accept loop).
	 */
	public function start(host:String, port:Int, ?onReady:Void->Void):Void {
		// Step 5 (Option B): the prior deep-promote-deep userspace bandaid was
		// removed.  Cross-thread Server/Router visibility is now maintained by
		// Step 4 codegen WBs + Step 4a runtime cross_remset (cy_wb_inline.h).
		// When worker fibers receive handler closures, the closure-arg stores
		// (closure.h capN family) feed cross_remset; cy flip drains it; Router
		// + nested route maps stay BLACK-marked across cycles.

		// Create worker threads (main thread = thread 0, workers = 1..N-1)
		if (acceptThreads > 1) {
			Fiber.createWorkers(acceptThreads - 1);
		}

		var threadCount = Fiber.getThreadCount();
		var actualAcceptThreads = acceptThreads;
		if (actualAcceptThreads > threadCount)
			actualAcceptThreads = threadCount;

		// Bind one listening socket per accept thread BEFORE anything is reported ready: a port in
		// use, or a socket that cannot be bound, throws here and the server does not start.
		checkPortFree(host, port);
		var listeners:Array<Int> = [];
		try {
			for (i in 0...actualAcceptThreads)
				listeners.push(openListener(host, port));
		} catch (e:Dynamic) {
			for (fd in listeners)
				FD.close(fd);
			if (logger != null) logger.fatal(Std.string(e));
			throw e;
		}

		// Spawn accept loops on worker threads (1..N-1)
		var threadId = 1;
		while (threadId < actualAcceptThreads) {
			var fd = listeners[threadId];
			Fiber.spawnOn(threadId, (_) -> acceptLoop(fd));
			threadId++;
		}

		// Every socket is bound: fire the ready callback, then enter the main accept loop
		if (onReady != null) {
			onReady();
		}

		// Main thread runs its own accept loop (thread 0)
		acceptLoop(listeners[0]);
	}

	/**
	 * Throw when another socket already holds the port. The listeners use SO_REUSEPORT (one socket
	 * per accept thread), and with it a second PROCESS can bind the same port with no error: the
	 * kernel then splits the connections between the two servers. A bind without that option fails
	 * when any socket holds the port, so this probe sees it.
	 *
	 * The probe waits up to PORT_WAIT_MS for the port: a server that just ended still holds it for
	 * some milliseconds. The kernel tears an io_uring instance down after the process is gone, and
	 * the pending accept keeps each listening socket open until then (measured: gone within 50 ms).
	 * Without the wait, a restart right after a stop fails now and then.
	 */
	function checkPortFree(host:String, port:Int):Void {
		var res = 0;
		var waited = 0;
		while (true) {
			var fd = FD.socket(OpenFlags.AF_INET, OpenFlags.SOCK_STREAM, 0);
			if (fd < 0)
				throw 'Cannot listen on $host:$port: failed to create a socket (error $fd)';
			FD.setsockopt(fd, OpenFlags.SOL_SOCKET, OpenFlags.SO_REUSEADDR, 1); // a port in TIME_WAIT after a restart is free
			res = FD.bind(fd, host, port);
			FD.close(fd);
			if (res >= 0 || waited >= PORT_WAIT_MS)
				break;
			Timer.sleep(50);
			waited += 50;
		}
		if (res < 0)
			throw 'Cannot listen on $host:$port: the port is in use (error $res)';
	}

	/** How long start() waits for a port that a server that just ended still holds. */
	static inline var PORT_WAIT_MS = 2000;

	/**
	 * A listening socket with SO_REUSEPORT, so that the kernel load-balances incoming
	 * connections across the accept threads. Throws on failure.
	 */
	function openListener(host:String, port:Int):Int {
		var listenFd = FD.socket(OpenFlags.AF_INET, OpenFlags.SOCK_STREAM, 0);
		if (listenFd < 0)
			throw 'Cannot listen on $host:$port: failed to create a socket (error $listenFd)';

		// Allow address reuse and port sharing across threads
		FD.setsockopt(listenFd, OpenFlags.SOL_SOCKET, OpenFlags.SO_REUSEADDR, 1);
		FD.setsockopt(listenFd, OpenFlags.SOL_SOCKET, OpenFlags.SO_REUSEPORT, 1);

		var bindRes = FD.bind(listenFd, host, port);
		if (bindRes < 0) {
			FD.close(listenFd);
			throw 'Cannot listen on $host:$port: bind failed (error $bindRes)';
		}

		var listenRes = FD.listen(listenFd, backlog);
		if (listenRes < 0) {
			FD.close(listenFd);
			throw 'Cannot listen on $host:$port: listen failed (error $listenRes)';
		}
		return listenFd;
	}

	/** Accept loop for a single thread, on its own listening socket. */
	function acceptLoop(listenFd:Int):Void {
		// Accept loop -- each iteration suspends the fiber until a
		// connection arrives (via io_uring), then spawns a new fiber
		// to handle it.
		while (true) {
			var acceptResult = FD.accept(listenFd);
			if (acceptResult.fd < 0) {
				Timer.sleep(10);
				continue;
			}

			var clientFd = acceptResult.fd;
			var clientIp = acceptResult.host;
			var clientPort = acceptResult.port;
			acceptResult = null;  // drop GCFrame slot before spawn — prevents per-accept retention leak (see project_acceptresult_leak memory; 45 GB in 30 min soak)

			// Spawn on this carrier: SO_REUSEPORT already spreads connections across the accept loops.
			Fiber.spawn((_) -> handleConnection(clientFd, clientIp, clientPort));
		}
	}

	/**
	 * Handle a single client connection.
	 *
	 * Supports HTTP/1.1 keep-alive: loops reading requests until the
	 * client closes the connection, requests Connection: close, or
	 * the max requests per connection limit is reached.
	 *
	 * Request lifecycle (hooks are per-route, from the encapsulation scope):
	 *   1. Parse request
	 *   2. Create Context
	 *   3. Route lookup
	 *   4. If match:
	 *      a. Populate params
	 *      b. Run entry.onRequestHooks  (short-circuit if res.sent)
	 *      c. Run entry.preHandlerHooks (short-circuit if res.sent)
	 *      d. Call entry.handler
	 *      e. Ensure response sent
	 *      f. Run entry.onResponseHooks (always)
	 *   5. If no match: 404 (no hooks -- no scope to pull them from)
	 *   6. Internal request logging
	 */
	function handleConnection(clientFd:Int, clientIp:String, clientPort:Int):Void {
		// Disable Nagle's algorithm for low-latency responses
		FD.setsockopt(clientFd, OpenFlags.IPPROTO_TCP, OpenFlags.TCP_NODELAY, 1);

		var requestCount = 0;
		var conn = new ConnBuffer(maxHeaderSize);

		while (requestCount < maxRequestsPerConn) {
			// Wait for data with timeout (fiber-suspending via io_uring POLL_ADD),
			// unless a pipelined request is already buffered
			if (conn.len == 0) {
				var timeout = (requestCount == 0) ? 5000 : keepAliveTimeout;
				var pollResult = FD.poll(clientFd, OpenFlags.POLLIN, timeout);

				if (pollResult <= 0) {
					// Timeout or error
					FD.close(clientFd);
					return;
				}

				// Check for hangup/error events
				if ((pollResult & OpenFlags.POLLERR) != 0 || (pollResult & OpenFlags.POLLHUP) != 0) {
					FD.close(clientFd);
					return;
				}
			}

			// --- 1. Parse the HTTP request ---
			var req = parseRequest(clientFd, clientIp, clientPort, conn);
			if (req == null) {
				if (logger != null) {
					logger.debug("request parse failed", {ip: clientIp, statusCode: conn.failStatus});
				}
				sendError(clientFd, conn.failStatus, false);
				FD.close(clientFd);
				return;
			}

			// The last request this connection may serve says so (Connection: close), so clients
			// reconnect instead of failing their next request on a socket we are about to close.
			var keepAlive = req.isKeepAlive() && requestCount + 1 < maxRequestsPerConn;

			// --- 2. Create Context ---
			var res = new Response(clientFd);
			res.keepAlive = keepAlive;
			var ctx = new Context(req, res, logger);

			var startTime = logger != null ? w10.utils.Logger.nowMs() : 0.0;
			var handlerError:Dynamic = null;

			// --- 3. Route lookup ---
			var match = router.find(req.method, req.path);

			try {
				if (match != null) {
					var entry = match.entry;

					// --- 4a. Populate route params ---
					for (key in match.params.keys()) {
						req.params.set(key, match.params.get(key));
					}

					// Rebind the request logger with route params
					if (@:privateAccess ctx.log != null) {
						@:privateAccess ctx.log = @:privateAccess ctx.log.childWithMap({}, req.params);
					}

					// --- 4b. Run OnRequest hooks (from route's scope) ---
					runHooks(entry.onRequestHooks, ctx);

					// --- 4c. Run PreHandler hooks ---
					if (!res.sent) {
						runHooks(entry.preHandlerHooks, ctx);
					}

					// --- 4d. Call route handler ---
					if (!res.sent) {
						try {
							entry.handler(ctx);
						} catch (e:Dynamic) {
							handlerError = e;
							if (!res.sent) {
								sendError(clientFd, HttpStatus.INTERNAL_SERVER_ERROR, keepAlive);
							}
						}
					}

					// --- 4e. Ensure response sent ---
					if (!res.sent) {
						res.sendEmpty();
					}

					// --- 4f. Run OnResponse hooks (always) ---
					runHooks(entry.onResponseHooks, ctx);
				} else {
					// --- 5. No route matched -- 404 ---
					sendError(clientFd, HttpStatus.NOT_FOUND, keepAlive);
				}
			} catch (_e) {
				// --- 6. Error -- 500 ---
				sendError(clientFd, HttpStatus.INTERNAL_SERVER_ERROR, keepAlive);
			}

			// --- 6. Internal request logging ---
			if (@:privateAccess ctx.log != null) {
				var dur = Math.round((w10.utils.Logger.nowMs() - startTime) * 1000) / 1000;
				if (handlerError != null) {
					@:privateAccess ctx.log.error("request error", {statusCode: res.statusCode, responseTime: dur, err: Std.string(handlerError)});
				} else {
					@:privateAccess ctx.log.info("request completed", {statusCode: res.statusCode, responseTime: dur});
				}
			}

			// Re-read keepAlive from response -- the handler may have
			// changed it (e.g. SSE sets keepAlive=false to prevent the
			// server from trying to parse another request on the same fd).
			keepAlive = res.keepAlive;

			requestCount++;

			if (!keepAlive) {
				FD.close(clientFd);
				return;
			}

			// Phase 5b: force local collection at keepalive boundary so
			// per-request objects die before the next poll, preventing
			// cross-request accumulation in long-lived keepalive fibers.
			if (perRequestGc) {
				fiberus.GC.collect();
			}
		}

		// Exceeded max requests per connection
		FD.close(clientFd);
	}

	/**
	 * Run a chain of hook functions.
	 * Stops early if any hook sends a response (ctx.res.sent becomes true).
	 */
	function runHooks(hooks:Array<HookFn>, ctx:Context):Void {
		var i = 0;
		while (i < hooks.length) {
			hooks[i](ctx);
			if (ctx.res.sent) return;
			i++;
		}
	}

	/**
	 * Parse an HTTP request from the socket.
	 *
	 * Reads headers (up to maxHeaderSize), parses the request line and
	 * headers, then reads the body if Content-Length is present.
	 * Bytes past the request stay in `conn` for the next (pipelined) request.
	 * Returns null on parse error, timeout or connection close; `conn.failStatus` is the status to answer.
	 */
	function parseRequest(clientFd:Int, clientIp:String, clientPort:Int, conn:ConnBuffer):Null<Request> {
		conn.failStatus = HttpStatus.BAD_REQUEST;
		// Read headers until \r\n\r\n terminator; a pipelined request may already be buffered
		var headerBuf = conn.buf;
		var totalRead = conn.len;
		var headerEnd = Http.findCrlfCrlf(headerBuf, 0, totalRead); // index where \r\n\r\n starts

		// The whole header must arrive within readTimeout. With an empty buffer the caller has just
		// waited for the socket to be readable, so the first read needs no wait of its own — and a
		// header that arrives in one read (the common case) never reads the clock.
		var readable = totalRead == 0;
		var deadline = 0.0;

		while (headerEnd < 0 && totalRead < maxHeaderSize) {
			var space = maxHeaderSize - totalRead;
			if (space <= 0)
				break;

			if (!readable) {
				var now = w10.utils.Logger.nowMs();
				if (deadline == 0.0)
					deadline = now + readTimeout;
				if (!waitReadable(clientFd, Std.int(deadline - now))) {
					conn.failStatus = HttpStatus.REQUEST_TIMEOUT;
					return null;
				}
			}
			readable = false;

			var n = FD.recv(clientFd, headerBuf, totalRead, space, 0);
			if (n <= 0)
				return null; // EOF or error

			totalRead += n;

			// Scan for \r\n\r\n in the newly received region
			var checkStart = totalRead - n - 3;
			if (checkStart < 0)
				checkStart = 0;

			headerEnd = Http.findCrlfCrlf(headerBuf, checkStart, totalRead);

			if (headerEnd >= 0)
				break;
		}
		conn.len = totalRead;

		if (headerEnd < 0)
			return null; // Headers too large or malformed

		// Parse the header string
		var headerStr = headerBuf.getString(0, headerEnd);
		var lines = headerStr.split("\r\n");

		if (lines.length == 0)
			return null;

		// Parse request line: "GET /path HTTP/1.1"
		var requestLine = lines[0];
		var sp1 = requestLine.indexOf(" ");
		if (sp1 == -1)
			return null;
		var sp2 = requestLine.indexOf(" ", sp1 + 1);
		if (sp2 == -1)
			return null;

		var methodStr = requestLine.substring(0, sp1);
		var fullUrl = requestLine.substring(sp1 + 1, sp2);
		var httpVersion = requestLine.substring(sp2 + 1);

		var method = HttpMethodTools.fromString(methodStr);
		if (method == null)
			return null;
		// This server speaks HTTP/1.x only, and it must read each request in one way only.
		if ((httpVersion != "HTTP/1.1" && httpVersion != "HTTP/1.0") || !headersWellFormed(lines))
			return null;

		// Split URL into path and query string
		var path = fullUrl;
		var queryStr = "";
		var qIdx = fullUrl.indexOf("?");
		if (qIdx != -1) {
			path = fullUrl.substring(0, qIdx);
			queryStr = fullUrl.substring(qIdx + 1);
		}

		// Build request object
		var req = new Request();
		req.method = method;
		req.path = path;
		req.url = fullUrl;
		req.httpVersion = httpVersion;
		req.ip = clientIp;
		req.port = clientPort;

		// Parse headers (skip line 0 which is the request line)
		Http.parseHeaders(headerStr, 1, req.headers);

		// Parse query string (URL-decoded)
		if (queryStr.length > 0) {
			Http.parseKeyValuePairs(queryStr, req.query);
		}

		// Read body if Content-Length is present. The value must be digits only: a value that parses
		// to "no body" (negative, or past the Int range) would leave the body bytes in the buffer,
		// where they are read as the next request.
		var contentLength = 0;
		var clHeader = req.headers.get("content-length");
		// Only the "chunked" coding is implemented: with any other the end of the body is not known.
		// With a Content-Length too, a proxy in front can use the other of the two (RFC 9112 6.3).
		var te = req.headers.get("transfer-encoding");
		if (te != null && (clHeader != null || StringTools.trim(te).toLowerCase() != "chunked"))
			return null;
		if (clHeader != null) {
			var declared = plainNumber(clHeader);
			if (declared < 0)
				return null;
			// Checked before the body is allocated: the header alone must not reserve memory.
			if (declared > maxBodySize) {
				conn.failStatus = HttpStatus.PAYLOAD_TOO_LARGE;
				return null;
			}
			contentLength = Std.int(declared);
		}
		var bodyStart = headerEnd + 4; // skip \r\n\r\n
		if (contentLength > 0) {
			var bodyBuf = Bytes.alloc(contentLength);

			// Copy any body bytes that were already read with the headers
			var bodyRead = totalRead - bodyStart;
			if (bodyRead > contentLength)
				bodyRead = contentLength;
			if (bodyRead > 0)
				bodyBuf.blit(0, headerBuf, bodyStart, bodyRead);
			conn.consume(bodyStart + bodyRead);

			// Read the remaining body bytes; each read must make progress within readTimeout
			while (bodyRead < contentLength) {
				if (!waitReadable(clientFd, readTimeout)) {
					conn.failStatus = HttpStatus.REQUEST_TIMEOUT;
					return null;
				}
				var n = FD.recv(clientFd, bodyBuf, bodyRead, contentLength - bodyRead, 0);
				if (n <= 0)
					return null;
				bodyRead += n;
			}

			req.body = bodyBuf;
		} else {
			// Transfer-Encoding: chunked (a git push over 1 MiB, streaming clients): decode into one body
			if (te != null) {
				var body = readChunkedBody(clientFd, conn, bodyStart);
				if (body == null)
					return null;
				req.body = body;
				req.headers.set("content-length", Std.string(body.length)); // handlers read one length, whatever the framing was
				req.headers.remove("transfer-encoding");
			} else {
				conn.consume(bodyStart);
			}
		}

		return req;
	}

	/**
	 * Check the header lines of a request (RFC 9112 section 5). False for each form that a proxy in
	 * front and this server could read in two ways: a line without a colon, a name that is not a
	 * token (this includes a space before the colon, and a folded line), a control character in a
	 * value (a bare CR or LF), and a second Content-Length or Transfer-Encoding.
	 */
	static function headersWellFormed(lines:Array<String>):Bool {
		var framing = 0; // bit 1: Content-Length seen, bit 2: Transfer-Encoding seen
		for (n in 1...lines.length) {
			var line = lines[n];
			var colon = line.indexOf(":");
			if (colon <= 0)
				return false;
			for (i in 0...colon) {
				var c = line.charCodeAt(i);
				// token characters: letters, digits and  ! # $ % & ' * + - . ^ _ ` | ~
				var token = (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57) || c == 33 || (c >= 35 && c <= 39) || c == 42
					|| c == 43 || c == 45 || c == 46 || c == 94 || c == 95 || c == 96 || c == 124 || c == 126;
				if (!token)
					return false;
			}
			for (i in colon + 1...line.length) {
				var c = line.charCodeAt(i);
				if ((c < 32 && c != 9) || c == 127)
					return false;
			}
			var name = line.substring(0, colon).toLowerCase();
			var bit = name == "content-length" ? 1 : name == "transfer-encoding" ? 2 : 0;
			if (framing & bit != 0)
				return false;
			framing |= bit;
		}
		return true;
	}

	/** The size of a chunk from its size line: 1 to 8 hex digits (a chunk extension after ";" is ignored), or -1. */
	static function chunkSize(line:String):Int {
		var semi = line.indexOf(";");
		var hex = StringTools.trim(semi >= 0 ? line.substr(0, semi) : line);
		if (hex.length == 0 || hex.length > 8)
			return -1;
		var v = 0;
		for (i in 0...hex.length) {
			var c = hex.charCodeAt(i);
			var d = (c >= 48 && c <= 57) ? c - 48 : (c >= 97 && c <= 102) ? c - 87 : (c >= 65 && c <= 70) ? c - 55 : -1;
			if (d < 0 || v > 0x07FFFFFF) // not a hex digit, or one more digit goes past the Int range
				return -1;
			v = v * 16 + d;
		}
		return v;
	}

	/** The value of a header that must be digits only (surrounding spaces allowed), or -1. */
	static function plainNumber(value:String):Float {
		var v = StringTools.trim(value);
		if (v.length == 0)
			return -1;
		for (i in 0...v.length) {
			var c = v.charCodeAt(i);
			if (c < "0".code || c > "9".code)
				return -1;
		}
		return Std.parseFloat(v);
	}

	/** Wait until `fd` has bytes to read. False on timeout or socket error. */
	static function waitReadable(fd:Int, timeoutMs:Int):Bool {
		if (timeoutMs <= 0)
			return false;
		var r = FD.poll(fd, OpenFlags.POLLIN, timeoutMs);
		return r > 0 && (r & OpenFlags.POLLIN) != 0;
	}

	/** The most trailer lines after a chunked body (each is skipped, and each is limited in length). */
	static inline var MAX_TRAILER_LINES = 64;

	/**
	 * Decode a `Transfer-Encoding: chunked` request body (RFC 9112 §7.1): a hex size line per chunk, the
	 * chunk, CRLF, until a zero-size chunk; trailer lines up to an empty line are skipped. `conn` holds the
	 * bytes already received with the headers from `bodyStart`; bytes read past the body go back into it.
	 * Returns null on EOF, a malformed stream, or a body over maxBodySize (the caller closes the connection).
	 */
	function readChunkedBody(clientFd:Int, conn:ConnBuffer, bodyStart:Int):Null<Bytes> {
		var r = new ChunkedReader(clientFd, conn.len > bodyStart ? conn.buf.sub(bodyStart, conn.len - bodyStart) : Bytes.alloc(0), recvBufSize, readTimeout);
		conn.len = 0;
		var out = new haxe.io.BytesBuffer();
		while (true) {
			var line:Null<String> = r.readLine();
			if (line == null)
				return null;
			var size = chunkSize(line);
			if (size < 0)
				return null;
			if (size == 0)
				break;
			// Not `out.length + size > maxBodySize`: that sum can go past the Int range and be negative.
			if (size > maxBodySize - out.length) {
				conn.failStatus = HttpStatus.PAYLOAD_TOO_LARGE;
				return null;
			}
			if (!r.readChunk(size, out))
				return null;
		}
		var trailers = 0;
		while (true) {
			var trailer:Null<String> = r.readLine();
			if (trailer == null || ++trailers > MAX_TRAILER_LINES)
				return null;
			if (trailer == "")
				break;
		}
		// Bytes past the body are the next pipelined request
		var rest = r.rest();
		if (rest.length > conn.buf.length)
			return null;
		conn.buf.blit(0, rest, 0, rest.length);
		conn.len = rest.length;
		return out.getBytes();
	}

	/**
	 * Send a simple error response (for 400, 404, 500 etc.)
	 */
	function sendError(clientFd:Int, statusCode:Int, keepAlive:Bool):Void {
		var reason = HttpStatus.reason(statusCode);
		var body = '{"statusCode":$statusCode,"error":"$reason"}';

		var res = new Response(clientFd);
		res.keepAlive = keepAlive;
		res.status(statusCode).header("Content-Type", "application/json; charset=UTF-8");
		res.send(Bytes.ofString(body));
	}
}

/**
 * The byte source of a chunked request body: the unconsumed tail received with the headers, refilled
 * from the socket. Size lines and CRLFs come from the tail; a chunk's payload streams straight into the body.
 * A class, not closures: captured mutable locals are not for the fiberus target.
 */
private class ChunkedReader {
	var fd:Int;
	var data:Bytes;
	var pos:Int = 0;
	var recvSize:Int;
	var readTimeout:Int;

	public function new(fd:Int, tail:Bytes, recvSize:Int, readTimeout:Int) {
		this.fd = fd;
		this.data = tail;
		this.recvSize = recvSize;
		this.readTimeout = readTimeout;
	}

	function more():Bool {
		if (!@:privateAccess Server.waitReadable(fd, readTimeout))
			return false;
		var chunk:Bytes = Bytes.alloc(recvSize);
		var n:Int = FD.recv(fd, chunk, 0, chunk.length, 0);
		if (n <= 0)
			return false;
		var b = new haxe.io.BytesBuffer();
		b.addBytes(data, pos, data.length - pos);
		b.addBytes(chunk, 0, n);
		data = b.getBytes();
		pos = 0;
		return true;
	}

	/** The received bytes not consumed yet. */
	public function rest():Bytes
		return data.sub(pos, data.length - pos);

	/** The longest size line or trailer line. Without a limit, a line that never ends fills the memory. */
	static inline var MAX_LINE = 4096;

	/** One CRLF-terminated line, without the CRLF; null on EOF or when the line is longer than MAX_LINE. */
	public function readLine():Null<String> {
		while (true) {
			var i:Int = pos;
			while (i + 1 < data.length && i - pos <= MAX_LINE && !(data.get(i) == 13 && data.get(i + 1) == 10))
				i++;
			if (i - pos > MAX_LINE)
				return null;
			if (i + 1 < data.length) {
				var s:String = data.getString(pos, i - pos);
				pos = i + 2;
				return s;
			}
			if (!more())
				return null;
		}
	}

	/** `size` payload bytes into `out`, then the chunk's CRLF; false on EOF or a missing CRLF. */
	public function readChunk(size:Int, out:haxe.io.BytesBuffer):Bool {
		var remaining:Int = size;
		var have:Int = data.length - pos;
		var take:Int = have < remaining ? have : remaining;
		if (take > 0) {
			out.addBytes(data, pos, take);
			pos += take;
			remaining -= take;
		}
		while (remaining > 0) {
			if (!@:privateAccess Server.waitReadable(fd, readTimeout))
				return false;
			var buf:Bytes = Bytes.alloc(remaining < 65536 ? remaining : 65536);
			var n:Int = FD.recv(fd, buf, 0, buf.length, 0);
			if (n <= 0)
				return false;
			out.addBytes(buf, 0, n);
			remaining -= n;
		}
		while (data.length - pos < 2)
			if (!more())
				return false;
		if (!(data.get(pos) == 13 && data.get(pos + 1) == 10))
			return false;
		pos += 2;
		return true;
	}
}

/**
 * Bytes received on a connection and not consumed yet: `buf[0..len)`. Pipelined
 * requests arrive together, so what one request leaves here is the next one's start.
 */
private class ConnBuffer {
	public var buf:Bytes;
	public var len:Int = 0;

	/** The status to answer when parseRequest returns null. */
	public var failStatus:Int = HttpStatus.BAD_REQUEST;

	public function new(size:Int) {
		buf = Bytes.alloc(size);
	}

	/** Drop the first `n` bytes and keep the rest. */
	public function consume(n:Int):Void {
		buf.blit(0, buf, n, len - n);
		len -= n;
	}
}
