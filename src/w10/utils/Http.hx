package w10.utils;

import haxe.io.Bytes;
import w10.HttpNative;

class Http {
	public static function httpDate():String {
		var tmp = Bytes.alloc(29);
		var n = HttpNative.copyDateValue(tmp.getData(), 0);
		return tmp.getString(0, n);
	}

	public static function parseHeaders(headerStr:String, startLine:Int = 0, ?into:Map<String, String>):Map<String, String> {
		return parseHeaderLines(headerStr.split("\r\n"), startLine, into);
	}

	public static function parseHeaderLines(lines:Array<String>, startLine:Int = 0, ?into:Map<String, String>):Map<String, String> {
		var result = into != null ? into : new Map<String, String>();
		var i = startLine;
		while (i < lines.length) {
			var line = lines[i];
			var colonIdx = line.indexOf(":");
			if (colonIdx > 0) {
				var key = line.substring(0, colonIdx).toLowerCase();
				var value = StringTools.ltrim(line.substring(colonIdx + 1));
				result.set(key, value);
			}
			i++;
		}
		return result;
	}

	public static function parseKeyValuePairs(str:String, ?into:Map<String, String>):Map<String, String> {
		var result = into != null ? into : new Map<String, String>();
		var pairs = str.split("&");
		for (pair in pairs) {
			var eqIdx = pair.indexOf("=");
			if (eqIdx > 0) {
				var key = StringTools.urlDecode(pair.substring(0, eqIdx));
				var value = StringTools.urlDecode(pair.substring(eqIdx + 1));
				result.set(key, value);
			} else if (pair.length > 0) {
				result.set(StringTools.urlDecode(pair), "");
			}
		}
		return result;
	}

	public static function findCrlfCrlf(buf:Bytes, startPos:Int, ?endPos:Int):Int {
		var len = endPos != null ? endPos : buf.length;
		return HttpNative.findCrlfCrlf(buf.getData(), startPos, len);
	}

	public static function findBytes(haystack:Bytes, needle:Bytes, startPos:Int):Int {
		var hLen = haystack.length;
		var nLen = needle.length;
		if (nLen == 0)
			return startPos;
		if (startPos + nLen > hLen)
			return -1;

		var firstByte = needle.get(0);
		var pos = startPos;
		while (pos <= hLen - nLen) {
			if (haystack.get(pos) == firstByte) {
				var match = true;
				var j = 1;
				while (j < nLen) {
					if (haystack.get(pos + j) != needle.get(j)) {
						match = false;
						break;
					}
					j++;
				}
				if (match)
					return pos;
			}
			pos++;
		}
		return -1;
	}

	public static function parseMediaType(contentType:String):String {
		var semiIdx = contentType.indexOf(";");
		var mt = semiIdx >= 0 ? contentType.substring(0, semiIdx) : contentType;
		return StringTools.trim(mt).toLowerCase();
	}
}
