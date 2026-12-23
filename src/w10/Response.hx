package w10;

import haxe.io.Bytes;
import w10.types.HttpStatus;
import w10.HttpNative.ConnOutBuffer;
import fiberus.io.FD;

class Response {
	public var statusCode:Int;
	public var sent(default, null):Bool;
	public var fd:Int;
	public var keepAlive:Bool;
	public var bodyTransform:Null<Bytes->Bytes>;

	var out:Null<ConnOutBuffer>;
	var contentType:Null<String>;
	var headerKeys:Null<Array<String>>;
	var headerValues:Null<Array<String>>;
	var headerCount:Int;
	var customFlags:Int;

	public static inline var SPLIT_WRITE_THRESHOLD:Int = 256 * 1024;

	public function new(fd:Int, ?out:ConnOutBuffer) {
		this.fd = fd;
		this.out = out;
		this.statusCode = HttpStatus.OK;
		this.sent = false;
		this.keepAlive = true;
		this.bodyTransform = null;
		this.contentType = null;
		this.headerKeys = null;
		this.headerValues = null;
		this.headerCount = 0;
		this.customFlags = 0;
	}

	public function status(code:Int):Response {
		statusCode = code;
		return this;
	}

	public function header(key:String, value:String):Response {
		setHeader(key, value);
		return this;
	}

	public function type(contentType:String):Response {
		this.contentType = contentType;
		return this;
	}

	public function addHeader(key:String, value:String):Response {
		ensureHeaderArrays();
		headerKeys.push(key);
		headerValues.push(value);
		headerCount++;
		markCustomFlag(key);
		return this;
	}

	inline function ensureHeaderArrays():Void {
		if (headerKeys == null) {
			headerKeys = new Array<String>();
			headerValues = new Array<String>();
		}
	}

	inline function markCustomFlag(key:String):Void {
		if (key == "Server")
			customFlags |= 1;
		else if (key == "Date")
			customFlags |= 2;
		else if (key == "Content-Length")
			customFlags |= 4;
		else if (key == "Connection")
			customFlags |= 8;
	}

	function setHeader(key:String, value:String):Void {
		if (key == "Content-Type") {
			contentType = value;
			return;
		}
		ensureHeaderArrays();
		var i = 0;
		while (i < headerCount) {
			if (headerKeys[i] == key) {
				headerValues[i] = value;
				return;
			}
			i++;
		}
		headerKeys.push(key);
		headerValues.push(value);
		headerCount++;
		markCustomFlag(key);
	}

	public function hasHeader(key:String):Bool {
		if (key == "Content-Type")
			return contentType != null;
		if (key == "Server")
			return true;
		if (headerKeys != null) {
			var i = 0;
			while (i < headerCount) {
				if (headerKeys[i] == key)
					return true;
				i++;
			}
		}
		return false;
	}

	public function getHeader(key:String):Null<String> {
		if (key == "Content-Type")
			return contentType;
		if (headerKeys != null) {
			var i = 0;
			while (i < headerCount) {
				if (headerKeys[i] == key)
					return headerValues[i];
				i++;
			}
		}
		if (key == "Server")
			return "Warp10";
		return null;
	}

	public function getContentType():Null<String> {
		return contentType;
	}

	public function sendString(body:String):Void {
		if (sent)
			return;
		if (bodyTransform != null) {
			send(Bytes.ofString(body));
			return;
		}
		sent = true;
		var bodyLen = HttpNative.strByteLen(body);
		if (out != null && headerCount == 0 && bodyLen <= out.buf.length - 512) {
			if (!out.ensure(bodyLen + 256))
				return;
			var reason:Null<String> = statusCode == 200 ? null : HttpStatus.reason(statusCode);
			var pos = HttpNative.writeResponseHead(out.buf.getData(), out.len, statusCode, reason, contentType, bodyLen, keepAlive ? 1 : 0, 0);
			if (pos >= 0) {
				var endPos = HttpNative.writeStr(out.buf.getData(), pos, body);
				if (endPos >= 0) {
					out.len = endPos;
					return;
				}
			}
		}
		sent = false;
		send(Bytes.ofString(body));
	}

	public function send(body:Bytes):Void {
		if (sent)
			return;
		sent = true;

		if (bodyTransform != null) {
			body = bodyTransform(body);
		}

		var bodyLen = body.length;
		if (out != null && bodyLen <= SPLIT_WRITE_THRESHOLD) {
			var est = estimateHeaderBytes() + bodyLen;
			if (est <= out.buf.length) {
				if (!out.ensure(est))
					return;
				var pos = writeHeadInto(out.buf, out.len, bodyLen, false);
				if (pos >= 0 && pos + bodyLen <= out.buf.length) {
					if (bodyLen > 0)
						out.buf.blit(pos, body, 0, bodyLen);
					out.len = pos + bodyLen;
					return;
				}
			}
		}

		if (out != null && out.len > 0) {
			if (!out.flush())
				return;
		}

		var headBuf = Bytes.alloc(estimateHeaderBytes());
		var headLen = writeHeadInto(headBuf, 0, bodyLen, false);
		if (headLen < 0) {
			var fallback = Bytes.ofString(buildStatusAndHeaders(bodyLen, false));
			headBuf = fallback;
			headLen = fallback.length;
		}

		if (bodyLen <= SPLIT_WRITE_THRESHOLD) {
			var combined = Bytes.alloc(headLen + bodyLen);
			combined.blit(0, headBuf, 0, headLen);
			if (bodyLen > 0)
				combined.blit(headLen, body, 0, bodyLen);
			writeRawDirect(combined, 0, combined.length);
		} else {
			if (!writeRawDirect(headBuf, 0, headLen))
				return;
			var pos = 0;
			while (pos < bodyLen) {
				var chunkLen = bodyLen - pos;
				if (chunkLen > SPLIT_WRITE_THRESHOLD)
					chunkLen = SPLIT_WRITE_THRESHOLD;
				if (!writeRawDirect(body, pos, chunkLen))
					return;
				pos += chunkLen;
			}
		}
	}

	public function sendEmpty():Void {
		if (sent)
			return;
		sent = true;

		if (out != null) {
			var est = estimateHeaderBytes();
			if (est <= out.buf.length) {
				if (!out.ensure(est))
					return;
				var pos = writeHeadInto(out.buf, out.len, 0, false);
				if (pos >= 0) {
					out.len = pos;
					return;
				}
			}
			if (out.len > 0 && !out.flush())
				return;
		}

		var headBuf = Bytes.alloc(estimateHeaderBytes());
		var headLen = writeHeadInto(headBuf, 0, 0, false);
		if (headLen >= 0)
			writeRawDirect(headBuf, 0, headLen);
		else {
			var b = Bytes.ofString(buildStatusAndHeaders(0, false));
			writeRawDirect(b, 0, b.length);
		}
	}

	public function sendHeaders():Void {
		if (sent)
			return;
		sent = true;

		if (out != null && out.len > 0 && !out.flush())
			return;

		var headBuf = Bytes.alloc(estimateHeaderBytes());
		var headLen = writeHeadInto(headBuf, 0, -1, true);
		if (headLen >= 0)
			writeRawDirect(headBuf, 0, headLen);
		else {
			var b = Bytes.ofString(buildStatusAndHeaders(-1, true));
			writeRawDirect(b, 0, b.length);
		}
	}

	public function writeRaw(data:Bytes):Bool {
		return writeRawSlice(data, 0, data.length);
	}

	public function writeRawSlice(data:Bytes, offset:Int, length:Int):Bool {
		if (out != null && out.len > 0) {
			if (!out.flush())
				return false;
		}
		return writeRawDirect(data, offset, length);
	}

	function writeRawDirect(data:Bytes, offset:Int, length:Int):Bool {
		var pos = offset;
		var end = offset + length;
		while (pos < end) {
			var n = FD.send(fd, data, pos, end - pos, 0);
			if (n <= 0) {
				Sys.stderr().writeString('[WRITE-RAW] partial write: pos=$pos remaining=${end - pos} n=$n fd=$fd\n');
				Sys.stderr().flush();
				return false;
			}
			pos += n;
		}
		return true;
	}

	public function startChunked(?contentType:String):Bool {
		if (sent)
			return false;
		sent = true;
		if (contentType != null)
			this.contentType = contentType;
		setHeader("Transfer-Encoding", "chunked");
		if (headerKeys != null) {
			var i = 0;
			while (i < headerCount) {
				if (headerKeys[i] == "Content-Length") {
					headerKeys.splice(i, 1);
					headerValues.splice(i, 1);
					headerCount--;
					continue;
				}
				i++;
			}
		}
		customFlags &= ~4;
		if (out != null && out.len > 0 && !out.flush())
			return false;
		var headBuf = Bytes.alloc(estimateHeaderBytes());
		var headLen = writeHeadInto(headBuf, 0, -1, true);
		if (headLen >= 0)
			return writeRawDirect(headBuf, 0, headLen);
		var b = Bytes.ofString(buildStatusAndHeaders(-1, true));
		return writeRawDirect(b, 0, b.length);
	}

	public function writeChunk(data:Bytes):Bool {
		if (data == null || data.length == 0)
			return true;
		var hex = StringTools.hex(data.length).toLowerCase();
		if (!writeRawDirect(Bytes.ofString(hex + "\r\n"), 0, hex.length + 2))
			return false;
		if (!writeRawDirect(data, 0, data.length))
			return false;
		return writeRawDirect(Bytes.ofString("\r\n"), 0, 2);
	}

	public function endChunked():Bool {
		var endBytes = Bytes.ofString("0\r\n\r\n");
		return writeRawDirect(endBytes, 0, endBytes.length);
	}

	public function streamBody(?contentType:String, producer:(emit:Bytes->Bool)->Void):Void {
		if (!startChunked(contentType))
			return;
		producer(function(chunk:Bytes) return writeChunk(chunk));
		endChunked();
	}

	function estimateHeaderBytes():Int {
		var est = 256;
		if (contentType != null)
			est += HttpNative.strByteLen(contentType) + 16;
		if (headerKeys != null) {
			var i = 0;
			while (i < headerCount) {
				est += HttpNative.strByteLen(headerKeys[i]) + HttpNative.strByteLen(headerValues[i]) + 4;
				i++;
			}
		}
		return est;
	}

	function writeHeadInto(dst:Bytes, off:Int, bodyLen:Int, omitContentLength:Bool):Int {
		var flags = customFlags;
		if (omitContentLength)
			flags |= 16;
		var hasExtra = headerCount > 0;
		if (hasExtra)
			flags |= 32;
		var reason:Null<String> = statusCode == 200 ? null : HttpStatus.reason(statusCode);
		var pos = HttpNative.writeResponseHead(dst.getData(), off, statusCode, reason, contentType, bodyLen, keepAlive ? 1 : 0, flags);
		if (pos < 0)
			return -1;
		if (hasExtra) {
			var i = 0;
			while (i < headerCount) {
				pos = HttpNative.writeHeaderLine(dst.getData(), pos, headerKeys[i], headerValues[i]);
				if (pos < 0)
					return -1;
				i++;
			}
			pos = HttpNative.writeCrlf(dst.getData(), pos);
		}
		return pos;
	}

	function buildStatusAndHeaders(bodyLen:Int, omitContentLength:Bool):String {
		var s = new StringBuf();
		s.add("HTTP/1.1 ");
		s.add(statusCode);
		s.add(" ");
		s.add(HttpStatus.reason(statusCode));
		s.add("\r\n");
		if ((customFlags & 1) == 0)
			s.add("Server: Warp10\r\n");
		if (contentType != null) {
			s.add("Content-Type: ");
			s.add(contentType);
			s.add("\r\n");
		}
		if (!omitContentLength && (customFlags & 4) == 0 && bodyLen >= 0) {
			s.add("Content-Length: ");
			s.add(bodyLen);
			s.add("\r\n");
		}
		if ((customFlags & 8) == 0) {
			s.add(keepAlive ? "Connection: keep-alive\r\n" : "Connection: close\r\n");
		}
		if ((customFlags & 2) == 0) {
			s.add("Date: ");
			s.add(w10.utils.Http.httpDate());
			s.add("\r\n");
		}
		if (headerKeys != null) {
			var i = 0;
			while (i < headerCount) {
				s.add(headerKeys[i]);
				s.add(": ");
				s.add(headerValues[i]);
				s.add("\r\n");
				i++;
			}
		}
		s.add("\r\n");
		return s.toString();
	}
}
