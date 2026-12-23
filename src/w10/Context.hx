package w10;

import haxe.io.Bytes;
import w10.types.HttpStatus;
import w10.types.HttpMethod;

class Context {
	public var req:Request;
	public var res:Response;

	private var log:Null<w10.utils.Logger>;

	public var store(get, set):Map<String, Dynamic>;

	var _store:Null<Map<String, Dynamic>>;

	public var params(get, never):Map<String, String>;
	public var query(get, never):Map<String, String>;
	public var method(get, never):HttpMethod;
	public var path(get, never):String;

	public function new(req:Request, res:Response, ?logger:w10.utils.Logger) {
		this.req = req;
		this.res = res;
		this._store = null;
		if (logger != null) {
			this.log = logger.child({method: HttpMethodTools.toString(req.method), url: req.url});
		} else {
			this.log = null;
		}
	}

	function get_store():Map<String, Dynamic> {
		if (_store == null)
			_store = new Map<String, Dynamic>();
		return _store;
	}

	function set_store(v:Map<String, Dynamic>):Map<String, Dynamic> {
		_store = v;
		return v;
	}

	function get_params():Map<String, String>
		return req.params;

	function get_query():Map<String, String>
		return req.query;

	function get_method():HttpMethod
		return req.method;

	function get_path():String
		return req.path;

	public function text(body:String):Void {
		res.type("text/plain; charset=UTF-8");
		res.sendString(body);
	}

	public function json(data:Dynamic):Void {
		res.type("application/json; charset=UTF-8");
		res.sendString(haxe.Json.stringify(data));
	}

	public function html(body:String):Void {
		res.type("text/html; charset=UTF-8");
		res.sendString(body);
	}

	public function bytes(data:Bytes, contentType:String):Void {
		res.type(contentType);
		res.send(data);
	}

	public function status(code:Int):Context {
		res.status(code);
		return this;
	}

	public function header(key:String, value:String):Context {
		res.header(key, value);
		return this;
	}

	public function redirect(url:String, ?code:Int):Void {
		res.status(code != null ? code : HttpStatus.FOUND);
		res.header("Location", url);
		res.sendEmpty();
	}

	public function sendEmpty(?code:Int):Void {
		if (code != null)
			res.status(code);
		res.sendEmpty();
	}

	public function getHeader(name:String):Null<String> {
		return req.getHeader(name);
	}

	public inline function trace(msg:String, ?data:Dynamic):Void {
		if (log != null)
			log.trace(msg, data);
	}

	public inline function debug(msg:String, ?data:Dynamic):Void {
		if (log != null)
			log.debug(msg, data);
	}

	public inline function info(msg:String, ?data:Dynamic):Void {
		if (log != null)
			log.info(msg, data);
	}

	public inline function warn(msg:String, ?data:Dynamic):Void {
		if (log != null)
			log.warn(msg, data);
	}

	public inline function error(msg:String, ?data:Dynamic):Void {
		if (log != null)
			log.error(msg, data);
	}

	public inline function fatal(msg:String, ?data:Dynamic):Void {
		if (log != null)
			log.fatal(msg, data);
	}
}
