package w10;

import haxe.io.Bytes;
import w10.types.HttpMethod;
import w10.utils.Http;

@:allow(w10.Server)
class Request {
	public var method:HttpMethod;
	public var path:String;
	public var url:String;
	public var httpVersion:String;
	public var headers(get, set):Map<String, String>;
	public var params(get, set):Map<String, String>;
	public var query(get, set):Map<String, String>;
	public var body:Null<Bytes>;
	public var ip:String;
	public var port:Int;

	var _headers:Null<Map<String, String>>;
	var _params:Null<Map<String, String>>;
	var _query:Null<Map<String, String>>;
	var _rawBuf:Null<Bytes>;
	var _hdrOff:Int;
	var _hdrEnd:Int;
	var _rawQuery:Null<String>;
	var _contentLength:Int;
	var _wantsClose:Bool;
	var _spanBuf:Null<Bytes>;

	public function new() {
		method = Get;
		path = "/";
		url = "/";
		httpVersion = "HTTP/1.1";
		_headers = null;
		_params = null;
		_query = null;
		_rawBuf = null;
		_hdrOff = 0;
		_hdrEnd = 0;
		_rawQuery = null;
		_contentLength = -1;
		_wantsClose = false;
		_spanBuf = null;
		body = null;
		ip = "";
		port = 0;
	}

	function get_headers():Map<String, String> {
		if (_headers == null) {
			_headers = new Map<String, String>();
			if (_rawBuf != null && _hdrOff < _hdrEnd) {
				Http.parseHeaders(_rawBuf.getString(_hdrOff, _hdrEnd - _hdrOff), 0, _headers);
			}
		}
		return _headers;
	}

	function set_headers(v:Map<String, String>):Map<String, String> {
		_headers = v;
		return v;
	}

	function get_params():Map<String, String> {
		if (_params == null)
			_params = new Map<String, String>();
		return _params;
	}

	function set_params(v:Map<String, String>):Map<String, String> {
		_params = v;
		return v;
	}

	function get_query():Map<String, String> {
		if (_query == null) {
			_query = new Map<String, String>();
			if (_rawQuery != null && _rawQuery.length > 0) {
				Http.parseKeyValuePairs(_rawQuery, _query);
			}
		}
		return _query;
	}

	function set_query(v:Map<String, String>):Map<String, String> {
		_query = v;
		return v;
	}

	public function getHeader(name:String):Null<String> {
		if (_headers != null)
			return _headers.get(name.toLowerCase());
		if (_rawBuf == null || _hdrOff >= _hdrEnd)
			return null;
		var span = _spanBuf != null ? _spanBuf : Bytes.alloc(8);
		if (HttpNative.findHeaderSpan(_rawBuf.getData(), _hdrOff, _hdrEnd, name, span.getData()) == 0)
			return null;
		return _rawBuf.getString(span.getInt32(0), span.getInt32(4));
	}

	public function contentType():Null<String> {
		return getHeader("content-type");
	}

	public function contentLength():Int {
		if (_headers != null) {
			var cl = _headers.get("content-length");
			if (cl == null)
				return -1;
			var parsed = Std.parseInt(cl);
			return parsed != null ? parsed : -1;
		}
		return _contentLength;
	}

	public function wantsClose():Bool {
		if (_headers != null) {
			var conn = _headers.get("connection");
			return conn != null && conn.toLowerCase() == "close";
		}
		return _wantsClose;
	}

	public function isKeepAlive():Bool {
		return !wantsClose();
	}
}
