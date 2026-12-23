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
import w10.HttpNative.ConnOutBuffer;

class Server {
	static final perRequestGc:Bool = Sys.getEnv("FIBERUS_PER_REQUEST_GC") == "1";
	static final METHODS:Array<HttpMethod> = [Get, Post, Put, Delete, Patch, Head, Options];
	static inline var PORT_WAIT_MS = 2000;
	static inline var MAX_TRAILER_LINES = 64;
	static inline var OUT_BUF_SIZE = 8192;

	var router:Router;
	var config:ServerConfig;
	var logger:Null<w10.utils.Logger>;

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

		acceptThreads = this.config.acceptThreads != null ? this.config.acceptThreads : 4;
		maxHeaderSize = this.config.maxHeaderSize != null ? this.config.maxHeaderSize : 8192;
		maxBodySize = this.config.maxBodySize != null ? this.config.maxBodySize : 256 * 1024 * 1024;
		recvBufSize = this.config.recvBufferSize != null ? this.config.recvBufferSize : 4096;
		keepAliveTimeout = this.config.keepAliveTimeout != null ? this.config.keepAliveTimeout : 15000;
		readTimeout = this.config.readTimeout != null ? this.config.readTimeout : 15000;
		maxRequestsPerConn = this.config.maxRequestsPerConnection != null ? this.config.maxRequestsPerConnection : 1000;
		backlog = this.config.backlog != null ? this.config.backlog : 4096;
	}

	public function start(host:String, port:Int, ?onReady:Void->Void):Void {
		if (acceptThreads > 1) {
			Fiber.createWorkers(acceptThreads - 1);
		}

		var threadCount = Fiber.getThreadCount();
		var actualAcceptThreads = acceptThreads;
		if (actualAcceptThreads > threadCount)
			actualAcceptThreads = threadCount;

		checkPortFree(host, port);
		var listeners:Array<Int> = [];
		try {
			for (i in 0...actualAcceptThreads)
				listeners.push(openListener(host, port));
		} catch (e:Dynamic) {
			for (fd in listeners)
				FD.close(fd);
			if (logger != null)
				logger.fatal(Std.string(e));
			throw e;
		}

		if (HttpNative.reaperClaim() != 0) {
			Fiber.spawn((_) -> while (true) {
				Timer.sleep(100);
				HttpNative.reaperTick();
			});
		}

		var threadId = 1;
		while (threadId < actualAcceptThreads) {
			var fd = listeners[threadId];
			Fiber.spawnOn(threadId, (_) -> acceptLoop(fd));
			threadId++;
		}

		if (onReady != null) {
			onReady();
		}

		acceptLoop(listeners[0]);
	}

	function checkPortFree(host:String, port:Int):Void {
		var res = 0;
		var waited = 0;
		while (true) {
			var fd = FD.socket(OpenFlags.AF_INET, OpenFlags.SOCK_STREAM, 0);
			if (fd < 0)
				throw 'Cannot listen on $host:$port: failed to create a socket (error $fd)';
			FD.setsockopt(fd, OpenFlags.SOL_SOCKET, OpenFlags.SO_REUSEADDR, 1);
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

	function openListener(host:String, port:Int):Int {
		var listenFd = FD.socket(OpenFlags.AF_INET, OpenFlags.SOCK_STREAM, 0);
		if (listenFd < 0)
			throw 'Cannot listen on $host:$port: failed to create a socket (error $listenFd)';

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

	function acceptLoop(listenFd:Int):Void {
		while (true) {
			var acceptResult = FD.accept(listenFd);
			if (acceptResult.fd < 0) {
				Timer.sleep(10);
				continue;
			}

			var clientFd = acceptResult.fd;
			var clientIp = acceptResult.host;
			var clientPort = acceptResult.port;
			acceptResult = null;

			Fiber.spawn((_) -> handleConnection(clientFd, clientIp, clientPort));
		}
	}

	function handleConnection(clientFd:Int, clientIp:String, clientPort:Int):Void {
		FD.setsockopt(clientFd, OpenFlags.IPPROTO_TCP, OpenFlags.TCP_NODELAY, 1);

		var requestCount = 0;
		var conn = new ConnBuffer(maxHeaderSize);
		var out = new ConnOutBuffer(clientFd, OUT_BUF_SIZE);

		while (requestCount < maxRequestsPerConn) {
			var headerEnd = conn.len - conn.pos >= 4 ? HttpNative.findCrlfCrlf(conn.buf.getData(), conn.pos, conn.len) : -1;

			if (headerEnd < 0) {
				if (out.len > 0 && !out.flush()) {
					FD.close(clientFd);
					return;
				}
				conn.compact();
				headerEnd = readRequestHead(clientFd, conn, requestCount);
				if (headerEnd < 0) {
					if (conn.failStatus > 0) {
						if (logger != null)
							logger.debug("request parse failed", {ip: clientIp, statusCode: conn.failStatus});
						sendError(clientFd, conn.failStatus, false, out);
						out.flush();
					}
					FD.close(clientFd);
					return;
				}
			}

			var parsed = HttpNative.parseHead(conn.buf.getData(), conn.pos, headerEnd, maxBodySize, conn.parseOut.getData());
			if (parsed <= 0) {
				conn.failStatus = parsed < 0 ? HttpStatus.PAYLOAD_TOO_LARGE : HttpStatus.BAD_REQUEST;
				if (logger != null)
					logger.debug("request parse failed", {ip: clientIp, statusCode: conn.failStatus});
				sendError(clientFd, conn.failStatus, false, out);
				out.flush();
				FD.close(clientFd);
				return;
			}

			var po = conn.parseOut;
			var methodIdx = po.getInt32(0);
			var method = METHODS[methodIdx];
			var httpVer = po.getInt32(4);
			var urlOff = po.getInt32(8);
			var urlLen = po.getInt32(12);
			var pathLen = po.getInt32(16);
			var queryOff = po.getInt32(20);
			var queryLen = po.getInt32(24);
			var headersOff = po.getInt32(28);
			var contentLength = po.getInt32(32);
			var flags = po.getInt32(36);
			var isChunked = (flags & 1) != 0;
			var wantsClose = (flags & 2) != 0;

			var req = new Request();
			req.method = method;
			req.httpVersion = httpVer == 11 ? "HTTP/1.1" : "HTTP/1.0";
			req.ip = clientIp;
			req.port = clientPort;
			req._rawBuf = conn.buf;
			req._hdrOff = headersOff;
			req._hdrEnd = headerEnd;
			req._contentLength = contentLength;
			req._wantsClose = wantsClose;
			req._spanBuf = conn.spanBuf;
			if (queryLen > 0)
				req._rawQuery = conn.buf.getString(queryOff, queryLen);

			var entry:Null<RouteEntry> = null;
			var staticHit = router.findStaticBytes(method, conn.buf, urlOff, pathLen);
			if (staticHit != null) {
				req.path = staticHit.path;
				req.url = queryLen == 0 ? staticHit.path : conn.buf.getString(urlOff, urlLen);
				entry = staticHit.entry;
			} else {
				var pathStr = conn.buf.getString(urlOff, pathLen);
				req.path = pathStr;
				req.url = queryLen == 0 ? pathStr : conn.buf.getString(urlOff, urlLen);
				entry = router.findInto(method, pathStr, req);
			}

			var bodyStart = headerEnd + 4;
			if (contentLength > 0 || isChunked) {
				if (!readRequestBody(clientFd, conn, out, req, bodyStart, contentLength, isChunked)) {
					FD.close(clientFd);
					return;
				}
			} else {
				conn.pos = bodyStart;
			}

			var keepAlive = req.isKeepAlive() && requestCount + 1 < maxRequestsPerConn;
			var res = new Response(clientFd, out);
			res.keepAlive = keepAlive;
			var ctx = new Context(req, res, logger);

			var startTime = logger != null ? w10.utils.Logger.nowMs() : 0.0;
			var handlerError:Dynamic = null;

			try {
				if (entry != null) {
					if (@:privateAccess ctx.log != null && req._params != null) {
						@:privateAccess ctx.log = @:privateAccess ctx.log.childWithMap({}, req._params);
					}

					if (entry.onRequestHooks.length > 0)
						runHooks(entry.onRequestHooks, ctx);

					if (!res.sent && entry.preHandlerHooks.length > 0)
						runHooks(entry.preHandlerHooks, ctx);

					if (!res.sent) {
						try {
							entry.handler(ctx);
						} catch (e:Dynamic) {
							handlerError = e;
							if (!res.sent) {
								sendError(clientFd, HttpStatus.INTERNAL_SERVER_ERROR, keepAlive, out);
							}
						}
					}

					if (!res.sent) {
						res.sendEmpty();
					}

					if (entry.onResponseHooks.length > 0)
						runHooks(entry.onResponseHooks, ctx);
				} else {
					sendError(clientFd, HttpStatus.NOT_FOUND, keepAlive, out);
				}
			} catch (_e) {
				sendError(clientFd, HttpStatus.INTERNAL_SERVER_ERROR, keepAlive, out);
			}

			if (@:privateAccess ctx.log != null) {
				var dur = Math.round((w10.utils.Logger.nowMs() - startTime) * 1000) / 1000;
				if (handlerError != null) {
					@:privateAccess ctx.log.error("request error", {statusCode: res.statusCode, responseTime: dur, err: Std.string(handlerError)});
				} else {
					@:privateAccess ctx.log.info("request completed", {statusCode: res.statusCode, responseTime: dur});
				}
			}

			keepAlive = res.keepAlive;
			requestCount++;

			if (!keepAlive) {
				out.flush();
				FD.close(clientFd);
				return;
			}

			if (perRequestGc) {
				fiberus.GC.collect();
			}
		}

		out.flush();
		FD.close(clientFd);
	}

	function readRequestBody(clientFd:Int, conn:ConnBuffer, out:ConnOutBuffer, req:Request, bodyStart:Int, contentLength:Int, isChunked:Bool):Bool {
		if (out.len > 0 && !out.flush())
			return false;
		if (contentLength > 0) {
			var bodyBuf = Bytes.alloc(contentLength);
			var bodyRead = conn.len - bodyStart;
			if (bodyRead > contentLength)
				bodyRead = contentLength;
			if (bodyRead > 0)
				bodyBuf.blit(0, conn.buf, bodyStart, bodyRead);
			conn.pos = bodyStart + bodyRead;
			while (bodyRead < contentLength) {
				var n = recvWithTimeout(clientFd, bodyBuf, bodyRead, contentLength - bodyRead, readTimeout);
				if (n == -999999 || n <= 0) {
					sendError(clientFd, n == -999999 ? HttpStatus.REQUEST_TIMEOUT : HttpStatus.BAD_REQUEST, false, out);
					out.flush();
					return false;
				}
				bodyRead += n;
			}
			req.body = bodyBuf;
			return true;
		}
		var hdrs = req.headers;
		conn.failStatus = HttpStatus.BAD_REQUEST;
		var body = readChunkedBody(clientFd, conn, bodyStart);
		if (body == null) {
			sendError(clientFd, conn.failStatus, false, out);
			out.flush();
			return false;
		}
		req.body = body;
		hdrs.set("content-length", Std.string(body.length));
		hdrs.remove("transfer-encoding");
		return true;
	}

	function readRequestHead(clientFd:Int, conn:ConnBuffer, requestCount:Int):Int {
		conn.failStatus = 0;
		var headerBuf = conn.buf;
		var totalRead = conn.len;
		var deadline = 0.0;

		while (totalRead < maxHeaderSize) {
			var space = maxHeaderSize - totalRead;
			var timeoutMs:Int;
			if (totalRead == 0) {
				timeoutMs = requestCount == 0 ? 5000 : keepAliveTimeout;
			} else {
				var now = HttpNative.coarseNowMs();
				if (deadline == 0.0)
					deadline = now + readTimeout;
				timeoutMs = Std.int(deadline - now);
				if (timeoutMs <= 0) {
					conn.failStatus = HttpStatus.REQUEST_TIMEOUT;
					return -1;
				}
			}

			var n = recvWithTimeout(clientFd, headerBuf, totalRead, space, timeoutMs);
			if (n == -999999) {
				if (totalRead > 0)
					conn.failStatus = HttpStatus.REQUEST_TIMEOUT;
				return -1;
			}
			if (n <= 0) {
				if (totalRead > 0)
					conn.failStatus = HttpStatus.BAD_REQUEST;
				return -1;
			}

			totalRead += n;
			conn.len = totalRead;

			var checkStart = totalRead - n - 3;
			if (checkStart < 0)
				checkStart = 0;

			var headerEnd = HttpNative.findCrlfCrlf(headerBuf.getData(), checkStart, totalRead);
			if (headerEnd >= 0)
				return headerEnd;

			if (deadline == 0.0)
				deadline = HttpNative.coarseNowMs() + readTimeout;
		}

		conn.failStatus = HttpStatus.BAD_REQUEST;
		return -1;
	}

	static function recvWithTimeout(fd:Int, buf:Bytes, offset:Int, length:Int, timeoutMs:Int):Int {
		if (timeoutMs <= 0)
			return -999999;
		if (HttpNative.connArm(fd, timeoutMs) != 0) {
			var n = FD.recv(fd, buf, offset, length, 0);
			var timedOut = HttpNative.connDisarm(fd);
			if (timedOut != 0)
				return -999999;
			return n;
		}
		var r = FD.poll(fd, OpenFlags.POLLIN, timeoutMs);
		if (r == 0)
			return -999999;
		if (r < 0 || (r & OpenFlags.POLLERR) != 0 || (r & OpenFlags.POLLHUP) != 0)
			return -1;
		return FD.recv(fd, buf, offset, length, 0);
	}

	function runHooks(hooks:Array<HookFn>, ctx:Context):Void {
		var i = 0;
		while (i < hooks.length) {
			hooks[i](ctx);
			if (ctx.res.sent)
				return;
			i++;
		}
	}

	static function chunkSize(line:String):Int {
		var semi = line.indexOf(";");
		var hex = StringTools.trim(semi >= 0 ? line.substr(0, semi) : line);
		if (hex.length == 0 || hex.length > 8)
			return -1;
		var v = 0;
		for (i in 0...hex.length) {
			var c = hex.charCodeAt(i);
			var d = (c >= 48 && c <= 57) ? c - 48 : (c >= 97 && c <= 102) ? c - 87 : (c >= 65 && c <= 70) ? c - 55 : -1;
			if (d < 0 || v > 0x07FFFFFF)
				return -1;
			v = v * 16 + d;
		}
		return v;
	}

	function readChunkedBody(clientFd:Int, conn:ConnBuffer, bodyStart:Int):Null<Bytes> {
		var tailLen = conn.len - bodyStart;
		var r = new ChunkedReader(clientFd, tailLen > 0 ? conn.buf.sub(bodyStart, tailLen) : Bytes.alloc(0), recvBufSize, readTimeout);
		conn.pos = 0;
		conn.len = 0;
		var out = new haxe.io.BytesBuffer();
		while (true) {
			var line:Null<String> = r.readLine();
			if (line == null) {
				if (r.timedOut)
					conn.failStatus = HttpStatus.REQUEST_TIMEOUT;
				return null;
			}
			var size = chunkSize(line);
			if (size < 0)
				return null;
			if (size == 0)
				break;
			if (size > maxBodySize - out.length) {
				conn.failStatus = HttpStatus.PAYLOAD_TOO_LARGE;
				return null;
			}
			if (!r.readChunk(size, out)) {
				if (r.timedOut)
					conn.failStatus = HttpStatus.REQUEST_TIMEOUT;
				return null;
			}
		}
		var trailers = 0;
		while (true) {
			var trailer:Null<String> = r.readLine();
			if (trailer == null || ++trailers > MAX_TRAILER_LINES) {
				if (r.timedOut)
					conn.failStatus = HttpStatus.REQUEST_TIMEOUT;
				return null;
			}
			if (trailer == "")
				break;
		}
		var rest = r.rest();
		if (rest.length > conn.buf.length)
			return null;
		if (rest.length > 0)
			conn.buf.blit(0, rest, 0, rest.length);
		conn.pos = 0;
		conn.len = rest.length;
		return out.getBytes();
	}

	function sendError(clientFd:Int, statusCode:Int, keepAlive:Bool, ?out:ConnOutBuffer):Void {
		var reason = HttpStatus.reason(statusCode);
		var body = '{"statusCode":$statusCode,"error":"$reason"}';

		var res = new Response(clientFd, out);
		res.keepAlive = keepAlive;
		res.status(statusCode).type("application/json; charset=UTF-8");
		res.sendString(body);
	}
}

private class ChunkedReader {
	var fd:Int;
	var data:Bytes;
	var pos:Int = 0;
	var recvSize:Int;
	var readTimeout:Int;

	public var timedOut:Bool = false;

	static inline var MAX_LINE = 4096;

	public function new(fd:Int, tail:Bytes, recvSize:Int, readTimeout:Int) {
		this.fd = fd;
		this.data = tail;
		this.recvSize = recvSize;
		this.readTimeout = readTimeout;
	}

	function more():Bool {
		var chunk:Bytes = Bytes.alloc(recvSize);
		var n:Int = @:privateAccess Server.recvWithTimeout(fd, chunk, 0, chunk.length, readTimeout);
		if (n == -999999) {
			timedOut = true;
			return false;
		}
		if (n <= 0)
			return false;
		var b = new haxe.io.BytesBuffer();
		b.addBytes(data, pos, data.length - pos);
		b.addBytes(chunk, 0, n);
		data = b.getBytes();
		pos = 0;
		return true;
	}

	public function rest():Bytes
		return data.sub(pos, data.length - pos);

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
			var buf:Bytes = Bytes.alloc(remaining < 65536 ? remaining : 65536);
			var n:Int = @:privateAccess Server.recvWithTimeout(fd, buf, 0, buf.length, readTimeout);
			if (n == -999999) {
				timedOut = true;
				return false;
			}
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

private class ConnBuffer {
	public var buf:Bytes;
	public var pos:Int = 0;
	public var len:Int = 0;
	public var failStatus:Int = 0;
	public var parseOut:Bytes;
	public var spanBuf:Bytes;

	public function new(size:Int) {
		buf = Bytes.alloc(size);
		parseOut = Bytes.alloc(40);
		spanBuf = Bytes.alloc(8);
	}

	public inline function compact():Void {
		if (pos > 0) {
			var rem = len - pos;
			if (rem > 0)
				buf.blit(0, buf, pos, rem);
			len = rem;
			pos = 0;
		}
	}
}
