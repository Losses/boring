package typer;

import std.HashMap;
import std.StringBuf;

typedef UnicodePropertyTablesResult = {
	offsets:Array<{name:String, value:Int}>,
	data:Array<Int>,
	error:Null<String>
}

typedef HyphenationTablesResult = {
	patternUnits:Array<Int>,
	exceptionUnits:Array<Int>,
	error:Null<String>
}

/**
 * Pure-Boring compile-time table generators matching Tiqian's closed-list
 * `@:build` macros (`UnicodePropertyTables.build`, `HyphenationTables.texPatternFields`).
 * Zero `haxe.macro`, zero `EReg`, zero `haxe.ds.Map`. It self-hosts cleanly via `brbr`.
 */
class BuildTableLowering {
	static final UNICODE_LIMIT:Int = 0x110000;
	static final PAGE_SIZE:Int = 256;
	static final GROUP_SIZE:Int = 16;
	static final SCRIPT_SHIFT:Int = 21;
	static final DEFAULT_LB_XX:Int = 0x2E;

	public static function buildUnicodePropertyTables(readFile:String->Null<String>):UnicodePropertyTablesResult {
		var changes = new HashMap<Int, Int>();
		var changeKeys:Array<Int> = [];
		var scripts:Array<Int> = [0];

		var err = readUnicodeRanges(changes, changeKeys, readFile, "engine-haxe/data/line-break-class-ranges.txt", 0, 11, DEFAULT_LB_XX, null);
		if (err != null) return unicodeError(err);
		err = readUnicodeRanges(changes, changeKeys, readFile, "engine-haxe/data/grapheme-break-ranges.txt", 11, 6, 0, null);
		if (err != null) return unicodeError(err);
		err = readUnicodeRanges(changes, changeKeys, readFile, "engine-haxe/data/font-script-class-ranges.txt", 17, 3, 0, null);
		if (err != null) return unicodeError(err);
		err = readUnicodeRanges(changes, changeKeys, readFile, "engine-haxe/data/latin-uppercase-ranges.txt", 20, 1, 0, null);
		if (err != null) return unicodeError(err);
		err = readUnicodeRanges(changes, changeKeys, readFile, "engine-haxe/data/script-ranges.txt", SCRIPT_SHIFT, 8, 0, scripts);
		if (err != null) return unicodeError(err);

		var pageCount = Std.int(UNICODE_LIMIT / PAGE_SIZE);
		var p = 0;
		while (p <= pageCount) {
			var start = p * PAGE_SIZE;
			if (!changes.exists(start)) {
				changes.set(start, 0);
				changeKeys.push(start);
			}
			p = p + 1;
		}

		var cuts:Array<Int> = [];
		var ki = 0;
		while (ki < changeKeys.length) {
			var cp = changeKeys[ki];
			var deltaVal = changes.get(cp);
			var delta:Int = deltaVal != null ? deltaVal : 0;
			if (delta != 0 || cp % PAGE_SIZE == 0) {
				cuts.push(cp);
			}
			ki = ki + 1;
		}
		cuts.sort(compareInts);

		var records:Array<Int> = [DEFAULT_LB_XX];
		var recordIds = new HashMap<Int, Int>();
		recordIds.set(DEFAULT_LB_XX, 0);

		var ascii:Array<Int> = [];
		var ends:Array<Int> = [];
		var ids:Array<Int> = [];
		var offsets:Array<Int> = [0];
		var pageIds = new HashMap<String, Int>();
		var pages:Array<Int> = [];
		var groupOffsets = new HashMap<String, Int>();
		var groups:Array<Int> = [];

		var page:Array<Int> = [];
		var group:Array<Int> = [];
		var packed:Int = DEFAULT_LB_XX;

		var ci = 0;
		while (ci < cuts.length - 1) {
			var curDeltaVal = changes.get(cuts[ci]);
			var curDelta:Int = curDeltaVal != null ? curDeltaVal : 0;
			packed = packed ^ curDelta;

			var idVal = recordIds.get(packed);
			var id:Int = -1;
			if (idVal != null) {
				id = idVal;
			} else {
				id = records.length;
				records.push(packed);
				recordIds.set(packed, id);
			}

			var end = cuts[ci + 1] - 1;
			while (ascii.length <= end && ascii.length < 128) {
				ascii.push(id);
			}
			page.push(end % PAGE_SIZE);
			page.push(id);

			if ((end + 1) % PAGE_SIZE == 0) {
				var pageKey = joinInts(page);
				if (!pageIds.exists(pageKey)) {
					pageIds.set(pageKey, offsets.length - 1);
					var ji = 0;
					while (ji < page.length) {
						ends.push(page[ji]);
						ids.push(page[ji + 1]);
						ji = ji + 2;
					}
					offsets.push(ends.length);
				}
				var pidVal = pageIds.get(pageKey);
				group.push(pidVal != null ? pidVal : 0);
				page = [];

				if (group.length == GROUP_SIZE) {
					var groupKey = joinInts(group);
					if (!groupOffsets.exists(groupKey)) {
						groupOffsets.set(groupKey, pages.length);
						var gi = 0;
						while (gi < group.length) {
							pages.push(group[gi]);
							gi = gi + 1;
						}
					}
					var goffVal = groupOffsets.get(groupKey);
					groups.push(goffVal != null ? goffVal : 0);
					group = [];
				}
			}
			ci = ci + 1;
		}

		var propMask = (1 << SCRIPT_SHIFT) - 1;
		var properties:Array<Int> = [];
		var scriptIds:Array<Int> = [];
		var ri = 0;
		while (ri < records.length) {
			properties.push(records[ri] & propMask);
			scriptIds.push(records[ri] >> SCRIPT_SHIFT);
			ri = ri + 1;
		}

		var data:Array<Int> = [];
		var colOffsets:Array<{name:String, value:Int}> = [];
		appendColumn(colOffsets, data, "GROUPS", groups);
		appendColumn(colOffsets, data, "PAGES", pages);
		appendColumn(colOffsets, data, "OFFSETS", offsets);
		appendColumn(colOffsets, data, "ASCII", ascii);
		appendColumn(colOffsets, data, "ENDS", ends);
		appendColumn(colOffsets, data, "IDS", ids);
		appendColumn(colOffsets, data, "PROPERTIES", properties);
		appendColumn(colOffsets, data, "SCRIPT_IDS", scriptIds);
		appendColumn(colOffsets, data, "SCRIPTS", scripts);

		return {
			offsets: colOffsets,
			data: data,
			error: null
		};
	}

	static function appendColumn(colOffsets:Array<{name:String, value:Int}>, data:Array<Int>, name:String, values:Array<Int>):Void {
		colOffsets.push({name: name, value: data.length});
		var i = 0;
		while (i < values.length) {
			data.push(values[i]);
			i = i + 1;
		}
	}

	static function unicodeError(msg:String):UnicodePropertyTablesResult {
		return {
			offsets: [],
			data: [],
			error: msg
		};
	}

	static function readUnicodeRanges(
		changes:HashMap<Int, Int>,
		changeKeys:Array<Int>,
		readFile:String->Null<String>,
		path:String,
		shift:Int,
		bits:Int,
		fallback:Int,
		scripts:Null<Array<Int>>
	):Null<String> {
		var content = readFile(path);
		if (content == null) {
			return null;
		}
		var rawLines = content.split("\n");
		var previous = -1;
		var maxVal = 1 << bits;
		var i = 0;
		while (i < rawLines.length) {
			var lineNumber = i + 1;
			var line = rawLines[i];
			var hashIdx = line.indexOf("#");
			if (hashIdx >= 0) {
				line = line.substring(0, hashIdx);
			}
			line = StringTools.trim(line);
			if (line.length == 0) {
				i = i + 1;
				continue;
			}
			var parts = splitWhitespace(line);
			if (parts.length != 3
				|| parts[0].length < 1 || parts[0].length > 6
				|| parts[1].length < 1 || parts[1].length > 6
				|| parts[2].length < 1 || parts[2].length > 8) {
				return path + ":" + Std.string(lineNumber) + ": expected three hexadecimal fields";
			}
			var startVal = parseHex(parts[0]);
			var endVal = parseHex(parts[1]);
			var valObj = parseHex(parts[2]);
			if (startVal == null || endVal == null || valObj == null) {
				return path + ":" + Std.string(lineNumber) + ": expected three hexadecimal fields";
			}
			var start:Int = startVal;
			var end:Int = endVal;
			var value:Int = valObj;
			if (start <= previous || start > end || end >= UNICODE_LIMIT) {
				return path + ":" + Std.string(lineNumber) + ": invalid or overlapping range";
			}
			previous = end;
			if (scripts != null) {
				var idx = indexOfInt(scripts, value);
				if (idx < 0) {
					idx = scripts.length;
					scripts.push(value);
				}
				value = idx;
			}
			if (value < 0 || value >= maxVal) {
				return path + ":" + Std.string(lineNumber) + ": value exceeds " + Std.string(bits) + " bits";
			}
			var delta = (value ^ fallback) << shift;
			toggleChange(changes, changeKeys, start, delta);
			toggleChange(changes, changeKeys, end + 1, delta);
			i = i + 1;
		}
		if (previous < 0) {
			return path + ": no ranges";
		}
		return null;
	}

	static function toggleChange(changes:HashMap<Int, Int>, changeKeys:Array<Int>, cp:Int, delta:Int):Void {
		if (changes.exists(cp)) {
			var prev = changes.get(cp);
			changes.set(cp, (prev != null ? prev : 0) ^ delta);
		} else {
			changes.set(cp, delta);
			changeKeys.push(cp);
		}
	}

	public static function buildHyphenationTables(tex:String, path:String):HyphenationTablesResult {
		var i = 0;
		while (i < tex.length) {
			var code = tex.charCodeAt(i);
			if (code != null && code > 0x7F) {
				return {
					patternUnits: [],
					exceptionUnits: [],
					error: path + ": non-ASCII character at offset " + Std.string(i)
				};
			}
			i = i + 1;
		}

		var noComments = new StringBuf();
		var lines = tex.split("\n");
		var li = 0;
		while (li < lines.length) {
			var line = lines[li];
			var pct = line.indexOf("%");
			if (pct >= 0) {
				noComments.add(line.substring(0, pct));
			} else {
				noComments.add(line);
			}
			noComments.add("\n");
			li = li + 1;
		}
		var text = noComments.toString();

		var patternByKey = new HashMap<String, String>();
		var patternKeys:Array<String> = [];
		var pTokens = splitWhitespace(extractTexBlock(text, "\\patterns"));
		var pi = 0;
		while (pi < pTokens.length) {
			var token = pTokens[pi];
			var keyBuf = new StringBuf();
			var prevDigit = false;
			var ti = 0;
			while (ti < token.length) {
				var codeVal = token.charCodeAt(ti);
				var code:Int = codeVal != null ? codeVal : 0;
				var isDigit = code >= 48 && code <= 57;
				if (isDigit && prevDigit) {
					return {
						patternUnits: [],
						exceptionUnits: [],
						error: path + ": pattern \"" + token + "\" has adjacent level digits"
					};
				}
				if (!isDigit) {
					keyBuf.addChar(code);
				}
				prevDigit = isDigit;
				ti = ti + 1;
			}
			var key = keyBuf.toString();
			if (!patternByKey.exists(key)) {
				patternKeys.push(key);
			}
			patternByKey.set(key, token);
			pi = pi + 1;
		}

		var exceptionByKey = new HashMap<String, String>();
		var exceptionKeys:Array<String> = [];
		var eTokens = splitWhitespace(extractTexBlock(text, "\\hyphenation"));
		var ei = 0;
		while (ei < eTokens.length) {
			var lowered = asciiToLower(eTokens[ei]);
			var key = StringTools.replace(lowered, "-", "");
			if (!exceptionByKey.exists(key)) {
				exceptionKeys.push(key);
			}
			exceptionByKey.set(key, lowered);
			ei = ei + 1;
		}

		return {
			patternUnits: packTexUnits(patternKeys, patternByKey),
			exceptionUnits: packTexUnits(exceptionKeys, exceptionByKey),
			error: null
		};
	}

	static function extractTexBlock(text:String, name:String):String {
		var start = text.indexOf(name);
		if (start < 0) return "";
		var open = text.indexOf("{", start);
		if (open < 0) return "";
		var close = text.indexOf("}", open + 1);
		if (close < 0) return "";
		return text.substring(open + 1, close);
	}

	static function packTexUnits(keys:Array<String>, tokenByKey:HashMap<String, String>):Array<Int> {
		keys.sort(compareUnits);
		var units:Array<Int> = [];
		var ki = 0;
		while (ki < keys.length) {
			if (units.length > 0) {
				units.push(10);
			}
			var token = tokenByKey.get(keys[ki]);
			if (token != null) {
				var ti = 0;
				while (ti < token.length) {
					var code = token.charCodeAt(ti);
					if (code != null) {
						units.push(code);
					}
					ti = ti + 1;
				}
			}
			ki = ki + 1;
		}
		return units;
	}

	static function splitWhitespace(text:String):Array<String> {
		var out:Array<String> = [];
		var start = -1;
		var i = 0;
		while (i < text.length) {
			var codeVal = text.charCodeAt(i);
			var c:Int = codeVal != null ? codeVal : 0;
			var isWs = c == 32 || c == 9 || c == 10 || c == 13;
			if (isWs) {
				if (start >= 0) {
					out.push(text.substring(start, i));
					start = -1;
				}
			} else if (start < 0) {
				start = i;
			}
			i = i + 1;
		}
		if (start >= 0) {
			out.push(text.substring(start, text.length));
		}
		return out;
	}

	static function parseHex(token:String):Null<Int> {
		if (token.length == 0) return null;
		var val:Int = 0;
		var i = 0;
		while (i < token.length) {
			var codeVal = token.charCodeAt(i);
			var digit = -1;
			if (codeVal != null) {
				if (codeVal >= 48 && codeVal <= 57) digit = codeVal - 48;
				else if (codeVal >= 97 && codeVal <= 102) digit = codeVal - 97 + 10;
				else if (codeVal >= 65 && codeVal <= 70) digit = codeVal - 65 + 10;
			}
			if (digit < 0) return null;
			val = (val * 16) + digit;
			i = i + 1;
		}
		return val;
	}

	static function indexOfInt(arr:Array<Int>, target:Int):Int {
		var i = 0;
		while (i < arr.length) {
			if (arr[i] == target) return i;
			i = i + 1;
		}
		return -1;
	}

	static function joinInts(arr:Array<Int>):String {
		var buf = new StringBuf();
		var i = 0;
		while (i < arr.length) {
			if (i > 0) buf.add(",");
			buf.add(Std.string(arr[i]));
			i = i + 1;
		}
		return buf.toString();
	}

	static function asciiToLower(s:String):String {
		var buf = new StringBuf();
		var i = 0;
		while (i < s.length) {
			var codeVal = s.charCodeAt(i);
			var c:Int = codeVal != null ? codeVal : 0;
			if (c >= 65 && c <= 90) {
				buf.addChar(c + 32);
			} else {
				buf.addChar(c);
			}
			i = i + 1;
		}
		return buf.toString();
	}

	static function compareInts(a:Int, b:Int):Int {
		return a - b;
	}

	static function compareUnits(a:String, b:String):Int {
		var n = a.length < b.length ? a.length : b.length;
		var i = 0;
		while (i < n) {
			var ca = a.charCodeAt(i);
			var cb = b.charCodeAt(i);
			var d = (ca != null ? ca : 0) - (cb != null ? cb : 0);
			if (d != 0) return d;
			i = i + 1;
		}
		return a.length - b.length;
	}
}
