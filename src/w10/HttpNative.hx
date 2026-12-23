package w10;

import haxe.io.Bytes;
import fiberus.io.FD;

@:include("w10_http.h")
@:sourceFile("../../lib/w10_http.c")
extern class HttpNative {
	@:native("w10_headers_well_formed")
	static function headersWellFormed(b:haxe.io.BytesData, end:Int):Int;

	@:native("w10_find_crlf_crlf")
	static function findCrlfCrlf(b:haxe.io.BytesData, start:Int, end:Int):Int;

	@:native("w10_parse_head")
	static function parseHead(b:haxe.io.BytesData, pos:Int, end:Int, maxBodySize:Int, outBuf:haxe.io.BytesData):Int;

	@:native("w10_find_header_span")
	static function findHeaderSpan(b:haxe.io.BytesData, hdrOff:Int, hdrEnd:Int, name:String, outSpan:haxe.io.BytesData):Int;

	@:native("w10_hash_bytes")
	static function hashBytes(b:haxe.io.BytesData, off:Int, len:Int):Int;

	@:native("w10_hash_str")
	static function hashStr(s:String):Int;

	@:native("w10_bytes_eq_str")
	static function bytesEqStr(b:haxe.io.BytesData, off:Int, len:Int, s:String):Int;

	@:native("w10_str_byte_len")
	static function strByteLen(s:String):Int;

	@:native("w10_write_response_head")
	static function writeResponseHead(dst:haxe.io.BytesData, off:Int, statusCode:Int, reason:Null<String>, contentType:Null<String>, bodyLen:Int,
		keepAlive:Int, customFlags:Int):Int;

	@:native("w10_write_header_line")
	static function writeHeaderLine(dst:haxe.io.BytesData, off:Int, key:String, val:String):Int;

	@:native("w10_write_str")
	static function writeStr(dst:haxe.io.BytesData, off:Int, s:String):Int;

	@:native("w10_write_crlf")
	static function writeCrlf(dst:haxe.io.BytesData, off:Int):Int;

	@:native("w10_update_date_cache")
	static function updateDateCache():Void;

	@:native("w10_copy_date_value")
	static function copyDateValue(dst:haxe.io.BytesData, off:Int):Int;

	@:native("w10_reaper_claim")
	static function reaperClaim():Int;

	@:native("w10_reaper_tick")
	static function reaperTick():Void;

	@:native("w10_coarse_now_ms")
	static function coarseNowMs():Float;

	@:native("w10_conn_arm")
	static function connArm(fd:Int, timeoutMs:Int):Int;

	@:native("w10_conn_disarm")
	static function connDisarm(fd:Int):Int;
}

class ConnOutBuffer {
	public var fd:Int;
	public var buf:Bytes;
	public var len:Int = 0;

	public function new(fd:Int, size:Int) {
		this.fd = fd;
		this.buf = Bytes.alloc(size);
	}

	public function flush():Bool {
		if (len == 0)
			return true;
		var pos = 0;
		var total = len;
		len = 0;
		while (pos < total) {
			var n = FD.send(fd, buf, pos, total - pos, 0);
			if (n <= 0)
				return false;
			pos += n;
		}
		return true;
	}

	public inline function ensure(need:Int):Bool {
		if (len + need <= buf.length)
			return true;
		return flush();
	}
}
