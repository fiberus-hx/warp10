package w10;

import haxe.io.Bytes;
import w10.types.Types;
import w10.types.HttpMethod;

class StaticRoute {
	public var path:String;
	public var entry:RouteEntry;
	public var hash:Int;

	public function new(path:String, entry:RouteEntry, hash:Int) {
		this.path = path;
		this.entry = entry;
		this.hash = hash;
	}
}

class Router {
	static inline final METHOD_COUNT = 7;

	var root:RouterNode;
	var staticTables:Array<StaticTable>;

	public var notFoundHandler:Null<RouteHandler> = null;

	public function new() {
		root = new RouterNode();
		staticTables = [
			new StaticTable(),
			new StaticTable(),
			new StaticTable(),
			new StaticTable(),
			new StaticTable(),
			new StaticTable(),
			new StaticTable(),
		];
	}

	public function add(method:HttpMethod, path:String, entry:RouteEntry):Void {
		var segments = splitPath(path);
		var node = root;
		var isStatic = true;

		for (segment in segments) {
			if (segment.charAt(0) == ":") {
				isStatic = false;
				if (node.paramChild == null) {
					node.paramChild = new RouterNode();
					node.paramChild.paramName = segment.substr(1);
				} else if (node.paramChild.paramName != segment.substr(1)) {
					throw 'route $path: param ":${segment.substr(1)}" conflicts with ":${node.paramChild.paramName}" at the same position';
				}
				node = node.paramChild;
			} else if (segment == "*") {
				isStatic = false;
				if (node.wildcardChild == null) {
					node.wildcardChild = new RouterNode();
				}
				node = node.wildcardChild;
				break;
			} else {
				var child = node.staticChildren.get(segment);
				if (child == null) {
					child = new RouterNode();
					node.staticChildren.set(segment, child);
				}
				node = child;
			}
		}

		node.setHandler(method, entry);
		if (isStatic) {
			var canonical = segments.length == 0 ? "/" : "/" + segments.join("/");
			staticTables[RouterNode.methodIndex(method)].put(canonical, entry);
		}
	}

	public function findStaticBytes(method:HttpMethod, buf:Bytes, off:Int, len:Int):Null<StaticRoute> {
		return staticTables[RouterNode.methodIndex(method)].getBytes(buf, off, len);
	}

	public function find(method:HttpMethod, path:String):Null<RouteMatch> {
		var staticHit = staticTables[RouterNode.methodIndex(method)].getString(path);
		if (staticHit != null) {
			return {entry: staticHit.entry, params: new Map<String, String>()};
		}

		var segments = splitPath(path);
		var params = new Map<String, String>();

		var entry = matchNode(root, segments, 0, method, params, null);
		if (entry != null) {
			return {entry: entry, params: params};
		}

		return null;
	}

	public function findInto(method:HttpMethod, path:String, req:Request):Null<RouteEntry> {
		var segments = splitPath(path);
		return matchNode(root, segments, 0, method, null, req);
	}

	function matchNode(node:RouterNode, segments:Array<String>, index:Int, method:HttpMethod,
			params:Null<Map<String, String>>, req:Null<Request>):Null<RouteEntry> {
		if (index == segments.length) {
			return node.getHandler(method);
		}

		var segment = segments[index];

		var staticChild = node.staticChildren.get(segment);
		if (staticChild != null) {
			var result = matchNode(staticChild, segments, index + 1, method, params, req);
			if (result != null)
				return result;
		}

		if (node.paramChild != null) {
			var paramName = node.paramChild.paramName;
			var target = params != null ? params : req.params;
			target.set(paramName, segment);

			var result = matchNode(node.paramChild, segments, index + 1, method, params, req);
			if (result != null)
				return result;

			target.remove(paramName);
		}

		if (node.wildcardChild != null) {
			var rest = new StringBuf();
			var i = index;
			while (i < segments.length) {
				if (i > index)
					rest.add("/");
				rest.add(segments[i]);
				i++;
			}
			var target = params != null ? params : req.params;
			target.set("*", rest.toString());
			return node.wildcardChild.getHandler(method);
		}

		return null;
	}

	static function splitPath(path:String):Array<String> {
		var parts = path.split("/");
		var result = new Array<String>();
		for (part in parts) {
			if (part.length > 0) {
				result.push(part);
			}
		}
		return result;
	}
}

private class StaticTable {
	var slots:Array<Null<StaticRoute>>;
	var mask:Int;
	var count:Int;

	public function new() {
		slots = new Array<Null<StaticRoute>>();
		for (_ in 0...16)
			slots.push(null);
		mask = 15;
		count = 0;
	}

	public function put(path:String, entry:RouteEntry):Void {
		if ((count + 1) * 2 > slots.length)
			grow();
		var h = HttpNative.hashStr(path);
		var idx = h & mask;
		while (true) {
			var cur = slots[idx];
			if (cur == null) {
				slots[idx] = new StaticRoute(path, entry, h);
				count++;
				return;
			}
			if (cur.hash == h && cur.path == path) {
				cur.entry = entry;
				return;
			}
			idx = (idx + 1) & mask;
		}
	}

	public function getBytes(buf:Bytes, off:Int, len:Int):Null<StaticRoute> {
		if (count == 0)
			return null;
		var h = HttpNative.hashBytes(buf.getData(), off, len);
		var idx = h & mask;
		while (true) {
			var cur = slots[idx];
			if (cur == null)
				return null;
			if (cur.hash == h && HttpNative.bytesEqStr(buf.getData(), off, len, cur.path) != 0)
				return cur;
			idx = (idx + 1) & mask;
		}
	}

	public function getString(path:String):Null<StaticRoute> {
		if (count == 0)
			return null;
		var h = HttpNative.hashStr(path);
		var idx = h & mask;
		while (true) {
			var cur = slots[idx];
			if (cur == null)
				return null;
			if (cur.hash == h && cur.path == path)
				return cur;
			idx = (idx + 1) & mask;
		}
	}

	function grow():Void {
		var old = slots;
		var newCap = old.length * 2;
		slots = new Array<Null<StaticRoute>>();
		for (_ in 0...newCap)
			slots.push(null);
		mask = newCap - 1;
		for (item in old) {
			if (item != null) {
				var idx = item.hash & mask;
				while (slots[idx] != null)
					idx = (idx + 1) & mask;
				slots[idx] = item;
			}
		}
	}
}

private class RouterNode {
	static inline final METHOD_COUNT = 7;

	public var staticChildren:Map<String, RouterNode>;
	public var paramChild:Null<RouterNode>;
	public var paramName:String;
	public var wildcardChild:Null<RouterNode>;

	var handlers:Array<Null<RouteEntry>>;

	public function new() {
		staticChildren = new Map<String, RouterNode>();
		paramChild = null;
		paramName = "";
		wildcardChild = null;
		handlers = [null, null, null, null, null, null, null];
	}

	public function setHandler(method:HttpMethod, entry:RouteEntry):Void {
		handlers[methodIndex(method)] = entry;
	}

	public function getHandler(method:HttpMethod):Null<RouteEntry> {
		return handlers[methodIndex(method)];
	}

	public static inline function methodIndex(m:HttpMethod):Int {
		var idx = Type.enumIndex(m);
		if (idx < 0 || idx >= METHOD_COUNT) {
			return 0;
		}
		return idx;
	}
}
