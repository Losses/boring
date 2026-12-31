package beep;

import haxe.crypto.Sha256;
import haxe.io.Bytes;
import std.HashMap;
import std.Result;
import beep.Ast.BinOp;
import beep.Ast.Expr;
import beep.Ast.FieldDecl;
import beep.Ast.NamedOrPosArg;
import beep.Ast.UnOp;
import beep.Ast.GenericParam;
import beep.Ast.ModuleDecl;
import beep.Ast.RecordDecl;
import beep.Ast.TopDecl;
import beep.Ast.TypeAliasDecl;
import beep.Ast.TypeExpr;
import beep.Ast.TypeMatchArm;
import beep.Ast.Visibility;

typedef TypeVmConfig = {
	maxRecursionDepth:Int,
	maxFuel:Int,
	maxCacheEntries:Int,
	maxKeyLength:Int
}

typedef TypeFieldInfo = {
	name:String,
	ty:TypeVal,
	isPrivate:Bool,
	declOrder:Int,
	originModule:String
}

enum TypeVal {
	TVPrim(name:String);
	TVNamed(name:String);
	TVLitStr(s:String);
	TVLitInt(n:Int);
	TVLitBool(b:Bool);
	TVNever;
	TVRecord(fields:Array<TypeFieldInfo>);
	TVUnion(members:Array<TypeVal>);
	TVKeyList(keys:Array<String>);
	TVFieldTable(fields:Array<TypeFieldInfo>);
	TVTuple(items:Array<TypeVal>);
	TVFn(params:Array<TypeVal>, ret:TypeVal, isFlow:Bool);
	TVDyn(iface:TypeVal);
}

enum TypeVmErrorCode {
	TYPE_VM_DEPTH_EXCEEDED;
	TYPE_VM_FUEL_EXCEEDED;
	TYPE_VM_CACHE_EXCEEDED;
	TYPE_VM_KEY_TOO_LONG;
	TYPE_VM_FIELD_TABLE_ESCAPE;
	TYPE_VM_FORBIDDEN_CAP;
	PRIVATE_FIELD_VIOLATION;
	PREBAKE_DIRECT_CYCLE;
	PREBAKE_REJECTED;
	COMPILE_ERROR;
	TYPE_VM_INVALID_OP;
	TYPE_VM_UNKNOWN_SYMBOL;
	TYPE_VM_ARITY_MISMATCH;
	TYPE_VM_DUPLICATE_KEY;
}

typedef TypeVmError = {
	code:TypeVmErrorCode,
	message:String
}

typedef MapFieldFnResult = {
	isFn:Bool,
	fromTy:TypeVal,
	toTy:TypeVal,
	err:Null<TypeVmError>
}

enum PreBakeTier {
	PBNative;
	PBSynthesized(synName:String);
	PBRejected(code:TypeVmErrorCode, message:String);
}

typedef TypeVmEvalModuleResult = {
	aliases:HashMap<String, TypeVal>,
	records:HashMap<String, TypeVal>,
	aliasOrder:Array<String>,
	recordOrder:Array<String>
}

typedef TypeVmContext = {
	cfg:TypeVmConfig,
	aliases:HashMap<String, TypeAliasDecl>,
	records:HashMap<String, RecordDecl>,
	aliasModule:HashMap<String, String>,
	recordModule:HashMap<String, String>,
	enumCases:HashMap<String, Array<String>>,
	currentModule:String,
	visibilityContext:String,
	memo:HashMap<String, TypeVal>,
	memoCount:Int,
	memoHits:Int,
	preBakeMemo:HashMap<String, PreBakeTier>,
	preBakeMemoCount:Int,
	preBakeHits:Int,
	fuelLeft:Int,
	depth:Int,
	visitingAliases:HashMap<String, Bool>
}

/**
 * Pure Boring bootstrapped type VM for Beep.
 * Zero std.StringBuf, zero Int/String switch, zero default: on enum switches,
 * zero V08 loop closures, zero throw/try/catch/unwrap/expect, zero sys.* / Sys.*.
 */
class TypeVm {
	static function noop():Void {}

	static function lp(s:String):String {
		return s.length + ":" + s;
	}

	static function errOf<T>(r:Result<T, TypeVmError>):Null<TypeVmError> {
		return switch (r) {
			case Ok(_): null;
			case Err(e): e;
		};
	}

	static function okOf<T>(r:Result<T, TypeVmError>, fallback:T):T {
		return switch (r) {
			case Ok(v): v;
			case Err(_): fallback;
		};
	}

	static function asRecordFields(v:TypeVal):Null<Array<TypeFieldInfo>> {
		return switch (v) {
			case TVRecord(fs): fs;
			case TVPrim(_) | TVNamed(_) | TVLitStr(_) | TVLitInt(_) | TVLitBool(_) | TVNever | TVUnion(_) | TVKeyList(_) | TVFieldTable(_) | TVTuple(_) | TVFn(_, _, _) | TVDyn(_): null;
		};
	}

	static function asUnionMembers(v:TypeVal):Null<Array<TypeVal>> {
		return switch (v) {
			case TVUnion(ms): ms;
			case TVPrim(_) | TVNamed(_) | TVLitStr(_) | TVLitInt(_) | TVLitBool(_) | TVNever | TVRecord(_) | TVKeyList(_) | TVFieldTable(_) | TVTuple(_) | TVFn(_, _, _) | TVDyn(_): null;
		};
	}

	static function asLitStr(v:TypeVal):Null<String> {
		return switch (v) {
			case TVLitStr(s): s;
			case TVPrim(_) | TVNamed(_) | TVLitInt(_) | TVLitBool(_) | TVNever | TVRecord(_) | TVUnion(_) | TVKeyList(_) | TVFieldTable(_) | TVTuple(_) | TVFn(_, _, _) | TVDyn(_): null;
		};
	}

	static function asLitInt(v:TypeVal):Null<Int> {
		return switch (v) {
			case TVLitInt(n): n;
			case TVPrim(_) | TVNamed(_) | TVLitStr(_) | TVLitBool(_) | TVNever | TVRecord(_) | TVUnion(_) | TVKeyList(_) | TVFieldTable(_) | TVTuple(_) | TVFn(_, _, _) | TVDyn(_): null;
		};
	}

	static function asLitBool(v:TypeVal):Null<Bool> {
		return switch (v) {
			case TVLitBool(b): b;
			case TVPrim(_) | TVNamed(_) | TVLitStr(_) | TVLitInt(_) | TVNever | TVRecord(_) | TVUnion(_) | TVKeyList(_) | TVFieldTable(_) | TVTuple(_) | TVFn(_, _, _) | TVDyn(_): null;
		};
	}

	static function asKeyList(v:TypeVal):Null<Array<String>> {
		return switch (v) {
			case TVKeyList(ks): ks;
			case TVPrim(_) | TVNamed(_) | TVLitStr(_) | TVLitInt(_) | TVLitBool(_) | TVNever | TVRecord(_) | TVUnion(_) | TVFieldTable(_) | TVTuple(_) | TVFn(_, _, _) | TVDyn(_): null;
		};
	}

	static function isNever(v:TypeVal):Bool {
		return switch (v) {
			case TVNever: true;
			case TVPrim(_) | TVNamed(_) | TVLitStr(_) | TVLitInt(_) | TVLitBool(_) | TVRecord(_) | TVUnion(_) | TVKeyList(_) | TVFieldTable(_) | TVTuple(_) | TVFn(_, _, _) | TVDyn(_): false;
		};
	}

	public static function defaultConfig():TypeVmConfig {
		return {
			maxRecursionDepth: 64,
			maxFuel: 100000,
			maxCacheEntries: 4096,
			maxKeyLength: 1024
		};
	}

	public static var COMPILER_SEMANTICS_VERSION:String = "beep-typevm-v1";

	static function hexDigit(n:Int):String {
		if (n == 0) return "0";
		if (n == 1) return "1";
		if (n == 2) return "2";
		if (n == 3) return "3";
		if (n == 4) return "4";
		if (n == 5) return "5";
		if (n == 6) return "6";
		if (n == 7) return "7";
		if (n == 8) return "8";
		if (n == 9) return "9";
		if (n == 10) return "a";
		if (n == 11) return "b";
		if (n == 12) return "c";
		if (n == 13) return "d";
		if (n == 14) return "e";
		return "f";
	}

	public static function bytesToHex(b:Bytes, count:Int):String {
		var limit = count < b.length ? count : b.length;
		var out = "";
		var i = 0;
		while (i < limit) {
			var v = b.get(i);
			out = out + hexDigit((v >> 4) & 15) + hexDigit(v & 15);
			i = i + 1;
		}
		return out;
	}

	public static function sha256Hex16(s:String):String {
		var digest = Sha256.make(Bytes.ofString(s));
		return bytesToHex(digest, 8);
	}

	static function compareCanonicalNames(a:String, b:String):Int {
		var lenA = a.length;
		var lenB = b.length;
		var limit = lenA < lenB ? lenA : lenB;
		var i = 0;
		while (i < limit) {
			var ca = a.charCodeAt(i);
			var cb = b.charCodeAt(i);
			var va = ca != null ? ca : 0;
			var vb = cb != null ? cb : 0;
			if (va < vb) return -1;
			if (va > vb) return 1;
			i = i + 1;
		}
		if (lenA < lenB) return -1;
		if (lenA > lenB) return 1;
		return 0;
	}

	/**
	 * Single shared canonical serialization for structural records used by both
	 * TypeVm.preBakeRecord and TyperRecords.canonicalRecordName.
	 * Fields are sorted lexicographically by name; private visibility appends |vis=<visTag>.
	 */
	public static function canonicalRecordKey(
		entries:Array<{name:String, typeKey:String}>,
		isPrivate:Bool = false,
		visTag:String = ""
	):String {
		var sorted = entries.copy();
		var i = 1;
		while (i < sorted.length) {
			var cur = sorted[i];
			var j = i - 1;
			while (j >= 0 && compareCanonicalNames(sorted[j].name, cur.name) > 0) {
				sorted[j + 1] = sorted[j];
				j = j - 1;
			}
			sorted[j + 1] = cur;
			i = i + 1;
		}
		var parts:Array<String> = [];
		var k = 0;
		while (k < sorted.length) {
			parts.push(lp(sorted[k].name) + ":" + lp(sorted[k].typeKey));
			k = k + 1;
		}
		var key = "R" + sorted.length + "{" + parts.join(",") + "}";
		return isPrivate ? (key + "|vis=" + lp(visTag)) : key;
	}

	/**
	 * Canonical structural record name using SHA-256 (16 lowercase hex chars).
	 */
	public static function canonicalSynRecordName(
		entries:Array<{name:String, typeKey:String}>,
		isPrivate:Bool = false,
		visTag:String = ""
	):String {
		return "SynRecord_" + sha256Hex16(canonicalRecordKey(entries, isPrivate, visTag));
	}

	public static function sha256Hex32(s:String):String {
		var digest = Sha256.make(Bytes.ofString(s));
		return bytesToHex(digest, 16);
	}

	public static function configDigest(cfg:Null<TypeVmConfig>):String {
		var eff = cfg == null ? defaultConfig() : cfg;
		var raw = "TypeVmConfig|"
			+ eff.maxRecursionDepth
			+ "|"
			+ eff.maxFuel
			+ "|"
			+ eff.maxCacheEntries
			+ "|"
			+ eff.maxKeyLength;
		return sha256Hex32(raw);
	}

	public static function compilerSemanticsHash():String {
		return sha256Hex32(COMPILER_SEMANTICS_VERSION);
	}

	public static function signatureHashHex(
		semanticsHash:String,
		cfg:Null<TypeVmConfig>,
		typeFnsDigest:String
	):String {
		var payload = semanticsHash + "|" + configDigest(cfg) + "|" + typeFnsDigest;
		return sha256Hex32(payload);
	}

	public static function errorCodeName(c:TypeVmErrorCode):String {
		return switch (c) {
			case TYPE_VM_DEPTH_EXCEEDED: "TYPE_VM_DEPTH_EXCEEDED";
			case TYPE_VM_FUEL_EXCEEDED: "TYPE_VM_FUEL_EXCEEDED";
			case TYPE_VM_CACHE_EXCEEDED: "TYPE_VM_CACHE_EXCEEDED";
			case TYPE_VM_KEY_TOO_LONG: "TYPE_VM_KEY_TOO_LONG";
			case TYPE_VM_FIELD_TABLE_ESCAPE: "TYPE_VM_FIELD_TABLE_ESCAPE";
			case TYPE_VM_FORBIDDEN_CAP: "TYPE_VM_FORBIDDEN_CAP";
			case PRIVATE_FIELD_VIOLATION: "PRIVATE_FIELD_VIOLATION";
			case PREBAKE_DIRECT_CYCLE: "PREBAKE_DIRECT_CYCLE";
			case PREBAKE_REJECTED: "PREBAKE_REJECTED";
			case COMPILE_ERROR: "COMPILE_ERROR";
			case TYPE_VM_INVALID_OP: "TYPE_VM_INVALID_OP";
			case TYPE_VM_UNKNOWN_SYMBOL: "TYPE_VM_UNKNOWN_SYMBOL";
			case TYPE_VM_ARITY_MISMATCH: "TYPE_VM_ARITY_MISMATCH";
			case TYPE_VM_DUPLICATE_KEY: "TYPE_VM_DUPLICATE_KEY";
		};
	}

	static function mkErr(code:TypeVmErrorCode, message:String):Result<TypeVal, TypeVmError> {
		return Err({code: code, message: message});
	}

	public static function newContext(mod:ModuleDecl, cfg:Null<TypeVmConfig>):TypeVmContext {
		var eff = cfg == null ? defaultConfig() : cfg;
		var modName = (mod.name == null || mod.name.length == 0) ? "<anon>" : mod.name.join(".");
		var ctx:TypeVmContext = {
			cfg: eff,
			aliases: new HashMap<String, TypeAliasDecl>(),
			records: new HashMap<String, RecordDecl>(),
			aliasModule: new HashMap<String, String>(),
			recordModule: new HashMap<String, String>(),
			enumCases: new HashMap<String, Array<String>>(),
			currentModule: modName,
			visibilityContext: modName,
			memo: new HashMap<String, TypeVal>(),
			memoCount: 0,
			memoHits: 0,
			preBakeMemo: new HashMap<String, PreBakeTier>(),
			preBakeMemoCount: 0,
			preBakeHits: 0,
			fuelLeft: eff.maxFuel,
			depth: 0,
			visitingAliases: new HashMap<String, Bool>()
		};
		registerModule(ctx, mod, modName);
		return ctx;
	}

	public static function setActiveModule(ctx:TypeVmContext, modName:String):Void {
		ctx.currentModule = modName;
		ctx.visibilityContext = modName;
	}

	public static function registerModule(ctx:TypeVmContext, mod:ModuleDecl, modName:String):Void {
		var changed = false;
		var i = 0;
		while (i < mod.decls.length) {
			var d = mod.decls[i];
			switch (d) {
				case DTypeAlias(a):
					ctx.aliases.set(a.name, a);
					ctx.aliasModule.set(a.name, modName);
					changed = true;
					noop();
				case DRecord(r):
					ctx.records.set(r.name, r);
					ctx.recordModule.set(r.name, modName);
					changed = true;
					noop();
				case DEnum(e):
					var caseNames:Array<String> = [];
					var vi = 0;
					while (vi < e.variants.length) {
						var vn = e.variants[vi].name;
						var lower = vn.length > 0 ? (vn.substr(0, 1).toLowerCase() + vn.substr(1)) : vn;
						caseNames.push(lower);
						vi = vi + 1;
					}
					ctx.enumCases.set(e.name, caseNames);
					changed = true;
					noop();
				case DFn(_) | DInterface(_) | DImpl(_) | DConst(_) | DIsland(_) | DGraph(_) | DExtern(_) | DHostClass(_) | DHost(_) | DFrom(_) | DBudget(_) | DDomain(_) | DSlot(_) | DAdapter(_) | DPlugin(_) | DLoad(_) | DProject(_) | DLet(_):
				noop();
			}
			i = i + 1;
		}
		if (changed) {
			ctx.memo = new HashMap<String, TypeVal>();
			ctx.memoCount = 0;
			ctx.preBakeMemo = new HashMap<String, PreBakeTier>();
			ctx.preBakeMemoCount = 0;
		}
	}

	public static function isPrimitiveName(name:String):Bool {
		return name == "String"
			|| name == "Int"
			|| name == "Int8"
			|| name == "Int16"
			|| name == "Int32"
			|| name == "Int64"
			|| name == "UInt"
			|| name == "UInt8"
			|| name == "UInt16"
			|| name == "UInt32"
			|| name == "UInt64"
			|| name == "Float"
			|| name == "Float32"
			|| name == "Float64"
			|| name == "Bool"
			|| name == "Char"
			|| name == "Unit"
			|| name == "Bytes"
			|| name == "Decimal";
	}

	static function fieldsToKey(fields:Array<TypeFieldInfo>):String {
		var parts:Array<String> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			parts.push(lp(f.name) + ":" + lp(valToKey(f.ty)));
			i = i + 1;
		}
		return parts.join(",");
	}

	static function unionToKey(members:Array<TypeVal>):String {
		var parts:Array<String> = [];
		var i = 0;
		while (i < members.length) {
			parts.push(lp(valToKey(members[i])));
			i = i + 1;
		}
		return parts.join(",");
	}

	static function keysToKey(keys:Array<String>):String {
		var parts:Array<String> = [];
		var i = 0;
		while (i < keys.length) {
			parts.push(lp(keys[i]));
			i = i + 1;
		}
		return parts.join(",");
	}

	static function valPrivacyKey(v:TypeVal):String {
		return switch (v) {
			case TVRecord(fields) | TVFieldTable(fields):
				var parts:Array<String> = [];
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					parts.push((f.isPrivate ? "P" : "p") + ":" + lp(f.name) + ":" + lp(f.originModule) + ":" + lp(valPrivacyKey(f.ty)));
					i = i + 1;
				}
				"R" + fields.length + "{" + parts.join(",") + "}";
			case TVUnion(members):
				var parts:Array<String> = [];
				var i = 0;
				while (i < members.length) {
					parts.push(lp(valPrivacyKey(members[i])));
					i = i + 1;
				}
				"U" + members.length + "(" + parts.join(",") + ")";
			case TVTuple(items):
				var parts:Array<String> = [];
				var i = 0;
				while (i < items.length) {
					parts.push(lp(valPrivacyKey(items[i])));
					i = i + 1;
				}
				"T" + items.length + "(" + parts.join(",") + ")";
			case TVFn(params, ret, _):
				var parts:Array<String> = [];
				var i = 0;
				while (i < params.length) {
					parts.push(lp(valPrivacyKey(params[i])));
					i = i + 1;
				}
				"F" + params.length + "(" + parts.join(",") + ")->" + lp(valPrivacyKey(ret));
			case TVDyn(iface):
				"D(" + lp(valPrivacyKey(iface)) + ")";
			case TVPrim(_) | TVNamed(_) | TVLitStr(_) | TVLitInt(_) | TVLitBool(_) | TVNever | TVKeyList(_):
				"";
		};
	}

	static function fieldsToString(fields:Array<TypeFieldInfo>):String {
		var parts:Array<String> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			parts.push(f.name + ": " + valToString(f.ty));
			i = i + 1;
		}
		return parts.join(", ");
	}

	static function unionToString(members:Array<TypeVal>):String {
		var parts:Array<String> = [];
		var i = 0;
		while (i < members.length) {
			parts.push(valToString(members[i]));
			i = i + 1;
		}
		return parts.join(" | ");
	}

	static function valsToStringList(items:Array<TypeVal>):Array<String> {
		var parts:Array<String> = [];
		var i = 0;
		while (i < items.length) {
			parts.push(valToString(items[i]));
			i = i + 1;
		}
		return parts;
	}

	public static function valToKey(v:TypeVal):String {
		return switch (v) {
			case TVPrim(name): "P:" + lp(name);
			case TVNamed(name): "N:" + lp(name);
			case TVLitStr(s): "S:" + lp(s);
			case TVLitInt(n): "I:" + n;
			case TVLitBool(b): b ? "B:1" : "B:0";
			case TVNever: "NEVER";
			case TVRecord(fields): "R" + fields.length + "{" + fieldsToKey(fields) + "}";
			case TVUnion(members): "U" + members.length + "(" + unionToKey(members) + ")";
			case TVKeyList(keys): "K" + keys.length + "[" + keysToKey(keys) + "]";
			case TVFieldTable(fields): "FT" + fields.length + "{" + fieldsToKey(fields) + "}";
			case TVTuple(items): "T" + items.length + "(" + unionToKey(items) + ")";
			case TVFn(params, ret, isFlow): "FN" + (isFlow ? "F" : "P") + params.length + "(" + unionToKey(params) + ")->" + valToKey(ret);
			case TVDyn(iface): "DYN(" + valToKey(iface) + ")";
		};
	}

	public static function valToString(v:TypeVal):String {
		return switch (v) {
			case TVPrim(name): name;
			case TVNamed(name): name;
			case TVLitStr(s): '"' + s + '"';
			case TVLitInt(n): "" + n;
			case TVLitBool(b): b ? "true" : "false";
			case TVNever: "Never";
			case TVRecord(fields): "{ " + fieldsToString(fields) + " }";
			case TVUnion(members): unionToString(members);
			case TVKeyList(keys): "[" + keys.join(", ") + "]";
			case TVFieldTable(fields): "fields{ " + fieldsToString(fields) + " }";
			case TVTuple(items): "(" + valsToStringList(items).join(", ") + ")";
			case TVFn(params, ret, isFlow): (isFlow ? "flow " : "") + "(" + valsToStringList(params).join(", ") + ") -> " + valToString(ret);
			case TVDyn(iface): "dyn " + valToString(iface);
		};
	}

	public static function valsEqual(a:TypeVal, b:TypeVal):Bool {
		return valToKey(a) == valToKey(b);
	}

	static function unquote(raw:String):String {
		if (raw.length >= 2) {
			var first = raw.charCodeAt(0);
			var last = raw.charCodeAt(raw.length - 1);
			if ((first == 34 && last == 34) || (first == 39 && last == 39)) {
				var inner = raw.substr(1, raw.length - 2);
				var out = "";
				var i = 0;
				while (i < inner.length) {
					var c = inner.charCodeAt(i);
					if (c == 92 && i + 1 < inner.length) {
						var nxt = inner.charCodeAt(i + 1);
						if (nxt == 110) {
							out = out + "\n";
						} else if (nxt == 114) {
							out = out + "\r";
						} else if (nxt == 116) {
							out = out + "\t";
						} else if (nxt == 34) {
							out = out + "\"";
						} else if (nxt == 39) {
							out = out + "'";
						} else if (nxt == 92) {
							out = out + "\\";
						} else if (nxt == 48) {
							out = out + String.fromCharCode(0);
						} else {
							out = out + inner.charAt(i + 1);
						}
						i = i + 2;
					} else {
						out = out + inner.charAt(i);
						i = i + 1;
					}
				}
				return out;
			}
		}
		return raw;
	}

	static function consumeFuel(ctx:TypeVmContext, cost:Int):Bool {
		ctx.fuelLeft = ctx.fuelLeft - cost;
		return ctx.fuelLeft >= 0;
	}

	static function isPrivateField(f:TypeFieldInfo):Bool {
		return f.isPrivate;
	}

	static function hasPrivateFields(fields:Array<TypeFieldInfo>):Bool {
		var i = 0;
		while (i < fields.length) {
			if (fields[i].isPrivate) return true;
			i = i + 1;
		}
		return false;
	}

	static function pushUniqueVal(out:Array<TypeVal>, seen:HashMap<String, Bool>, v:TypeVal):Void {
		var k = valToKey(v);
		if (k != "NEVER" && !seen.exists(k)) {
			seen.set(k, true);
			out.push(v);
		}
	}

	static function pushUniqueUnion(out:Array<TypeVal>, seen:HashMap<String, Bool>, inner:Array<TypeVal>):Void {
		var j = 0;
		while (j < inner.length) {
			pushUniqueVal(out, seen, inner[j]);
			j = j + 1;
		}
	}

	static function flattenUnion(items:Array<TypeVal>):TypeVal {
		var out:Array<TypeVal> = [];
		var seen = new HashMap<String, Bool>();
		var i = 0;
		while (i < items.length) {
			var it = items[i];
			switch (it) {
				case TVNever:
					noop();
				case TVUnion(inner):
					pushUniqueUnion(out, seen, inner);
				case TVPrim(_) | TVNamed(_) | TVLitStr(_) | TVLitInt(_) | TVLitBool(_) | TVRecord(_) | TVKeyList(_) | TVFieldTable(_) | TVTuple(_) | TVFn(_, _, _) | TVDyn(_):
					pushUniqueVal(out, seen, it);
			}
			i = i + 1;
		}
		if (out.length == 0) return TVNever;
		if (out.length == 1) return out[0];
		return TVUnion(out);
	}

	static function isUpperAscii(c:Int):Bool {
		return c >= 65 && c <= 90;
	}

	static function isLowerAscii(c:Int):Bool {
		return c >= 97 && c <= 122;
	}

	static function toLowerChar(c:Int):String {
		if (isUpperAscii(c)) return String.fromCharCode(c + 32);
		return String.fromCharCode(c);
	}

	static function toUpperChar(c:Int):String {
		if (isLowerAscii(c)) return String.fromCharCode(c - 32);
		return String.fromCharCode(c);
	}

	static function splitWords(name:String):Array<String> {
		var words:Array<String> = [];
		var cur = "";
		var i = 0;
		while (i < name.length) {
			var c = name.charCodeAt(i);
			if (c == null) {
				i = i + 1;
				continue;
			}
			if (c == 95 || c == 45) {
				if (cur.length > 0) {
					words.push(cur);
					cur = "";
				}
			} else if (isUpperAscii(c) && cur.length > 0) {
				var prevC = name.charCodeAt(i - 1);
				if (prevC != null && isLowerAscii(prevC)) {
					words.push(cur);
					cur = toLowerChar(c);
				} else {
					cur = cur + toLowerChar(c);
				}
			} else {
				cur = cur + toLowerChar(c);
			}
			i = i + 1;
		}
		if (cur.length > 0) words.push(cur);
		return words;
	}

	static function capitalizeWord(w:String):String {
		if (w.length == 0) return "";
		var first = w.charCodeAt(0);
		if (first == null) return w;
		return toUpperChar(first) + w.substr(1);
	}

	public static function convertCase(name:String, style:String):String {
		var words = splitWords(name);
		if (words.length == 0) return name;
		if (style == "SnakeCase") {
			return words.join("_");
		}
		if (style == "PascalCase") {
			var p:Array<String> = [];
			var i = 0;
			while (i < words.length) {
				p.push(capitalizeWord(words[i]));
				i = i + 1;
			}
			return p.join("");
		}
		// CamelCase default
		var out = words[0];
		var i = 1;
		while (i < words.length) {
			out = out + capitalizeWord(words[i]);
			i = i + 1;
		}
		return out;
	}

	static function splitBySep(s:String, sep:String):Array<String> {
		if (sep.length == 0) return [s];
		var out:Array<String> = [];
		var start = 0;
		var i = 0;
		while (i <= s.length - sep.length) {
			if (s.substr(i, sep.length) == sep) {
				out.push(s.substr(start, i - start));
				i = i + sep.length;
				start = i;
			} else {
				i = i + 1;
			}
		}
		out.push(s.substr(start));
		return out;
	}

	static function hasExternalPrivateFields(ctx:TypeVmContext, fields:Array<TypeFieldInfo>):Bool {
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			if (f.isPrivate && (f.originModule == "" || f.originModule != ctx.visibilityContext)) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function isExternalPrivateField(ctx:TypeVmContext, f:TypeFieldInfo):Bool {
		return f.isPrivate && (f.originModule == "" || f.originModule != ctx.visibilityContext);
	}

	static function checkKeyLength(ctx:TypeVmContext, key:String):Null<TypeVmError> {
		if (key.length > ctx.cfg.maxKeyLength) {
			return {
				code: TYPE_VM_KEY_TOO_LONG,
				message: "type VM cache key length " + key.length + " exceeds maxKeyLength " + ctx.cfg.maxKeyLength
			};
		}
		return null;
	}

	static function memoPut(ctx:TypeVmContext, key:String, val:TypeVal):Null<TypeVmError> {
		var keyErr = checkKeyLength(ctx, key);
		if (keyErr != null) return keyErr;
		if (!ctx.memo.exists(key)) {
			if (ctx.memoCount >= ctx.cfg.maxCacheEntries) {
				return {
					code: TYPE_VM_CACHE_EXCEEDED,
					message: "type VM memo cache exceeded maxCacheEntries " + ctx.cfg.maxCacheEntries
				};
			}
			ctx.memoCount = ctx.memoCount + 1;
		}
		ctx.memo.set(key, val);
		return null;
	}

	public static function validateNonEscaping(val:TypeVal):Result<Bool, TypeVmError> {
		var err:Null<TypeVmError> = null;
		switch (val) {
			case TVFieldTable(_):
				err = {
					code: TYPE_VM_FIELD_TABLE_ESCAPE,
					message: "compile-time fields(R) heterogeneous table cannot escape to runtime value"
				};
				noop();
			case TVKeyList(_):
				err = {
					code: TYPE_VM_FIELD_TABLE_ESCAPE,
					message: "compile-time key list cannot escape to runtime value"
				};
				noop();
			case TVRecord(fields):
				var i = 0;
				while (i < fields.length && err == null) {
					err = errOf(validateNonEscaping(fields[i].ty));
					i = i + 1;
				}
				noop();
			case TVUnion(members):
				var j = 0;
				while (j < members.length && err == null) {
					err = errOf(validateNonEscaping(members[j]));
					j = j + 1;
				}
				noop();
			case TVTuple(items):
				var ti = 0;
				while (ti < items.length && err == null) {
					err = errOf(validateNonEscaping(items[ti]));
					ti = ti + 1;
				}
				noop();
			case TVFn(params, ret, _):
				var pi = 0;
				while (pi < params.length && err == null) {
					err = errOf(validateNonEscaping(params[pi]));
					pi = pi + 1;
				}
				if (err == null) {
					err = errOf(validateNonEscaping(ret));
				}
				noop();
			case TVDyn(iface):
				err = errOf(validateNonEscaping(iface));
				noop();
			case TVPrim(_) | TVNamed(_) | TVLitStr(_) | TVLitInt(_) | TVLitBool(_) | TVNever:
				noop();
		}
		if (err != null) return Err(err);
		return Ok(true);
	}

	static function isForbiddenHostCall(name:String):Bool {
		return name == "pureHost"
			|| name == "hostCall"
			|| name == "hostIo"
			|| name == "CAP_PURE_HOST"
			|| name == "ioRead"
			|| name == "ioWrite"
			|| name == "fsRead"
			|| name == "fsWrite"
			|| name == "netFetch"
			|| name == "spawn"
			|| name == "await"
			|| name == "race"
			|| name == "island";
	}

	static function lookupEnv(env:HashMap<String, TypeVal>, name:String):Null<TypeVal> {
		if (env.exists(name)) return env.get(name);
		return null;
	}

	static function lookupNamedOrigin(ctx:TypeVmContext, nm:String):Null<String> {
		if (ctx.recordModule.exists(nm)) return ctx.recordModule.get(nm);
		if (ctx.aliasModule.exists(nm)) return ctx.aliasModule.get(nm);
		return null;
	}

	static function recordOriginModule(ctx:TypeVmContext, ty:TypeExpr):Null<String> {
		return switch (ty) {
			case TyNamed(path, _, _): lookupNamedOrigin(ctx, path.join("."));
			case TyRecord(_, _): ctx.currentModule;
			case TyUnion(_, _, _) | TyPlus(_, _, _) | TyMinus(_, _, _) | TyCall(_, _, _) | TyMatch(_, _, _) | TyIf(_, _, _, _) | TyFn(_, _, _, _) | TyTuple(_, _) | TyDyn(_, _) | TyLiteral(_, _) | TyInout(_, _) | TyArrayLit(_, _) | TySelf(_) | TyUnit(_):
				null;
		};
	}

	static function evalMapFieldFnPair(ctx:TypeVmContext, ps:Array<TypeExpr>, ret:TypeExpr, env:HashMap<String, TypeVal>):MapFieldFnResult {
		if (ps.length != 1) {
			var r:MapFieldFnResult = {isFn: true, fromTy: TVNever, toTy: TVNever, err: {code: TYPE_VM_INVALID_OP, message: "mapFieldTypes expects From -> To"}};
			return r;
		}
		var fr = evalExpr(ctx, ps[0], env);
		var _e_fromTy = errOf(fr);
		if (_e_fromTy != null) {
			var r:MapFieldFnResult = {isFn: true, fromTy: TVNever, toTy: TVNever, err: _e_fromTy};
			return r;
		}
		var fromTy = okOf(fr, TVNever);
		var tr = evalExpr(ctx, ret, env);
		var _e_toTy = errOf(tr);
		if (_e_toTy != null) {
			var r:MapFieldFnResult = {isFn: true, fromTy: fromTy, toTy: TVNever, err: _e_toTy};
			return r;
		}
		var toTy = okOf(tr, TVNever);
		var r:MapFieldFnResult = {isFn: true, fromTy: fromTy, toTy: toTy, err: null};
		return r;
	}

	static function evalMapFieldFn(ctx:TypeVmContext, ty:TypeExpr, env:HashMap<String, TypeVal>):MapFieldFnResult {
		var res:MapFieldFnResult = {isFn: false, fromTy: TVNever, toTy: TVNever, err: null};
		switch (ty) {
			case TyFn(ps, ret, _, _):
				res = evalMapFieldFnPair(ctx, ps, ret, env);
				noop();
			case TyNamed(_, _, _) | TyTuple(_, _) | TyDyn(_, _) | TyRecord(_, _) | TyUnion(_, _, _) | TyPlus(_, _, _) | TyMinus(_, _, _) | TyLiteral(_, _) | TyInout(_, _) | TyCall(_, _, _) | TyArrayLit(_, _) | TyMatch(_, _, _) | TyIf(_, _, _, _) | TySelf(_) | TyUnit(_):
				noop();
		}
		return res;
	}

	static function isExternalRecordAccess(ctx:TypeVmContext, originMod:Null<String>):Bool {
		return originMod != null && originMod != ctx.currentModule;
	}

	static function evalModuleRecord(ctx:TypeVmContext, r:RecordDecl, res:TypeVmEvalModuleResult):Null<TypeVmError> {
		var rRes = evalRecordDecl(ctx, r);
		var err:Null<TypeVmError> = null;
		switch (rRes) {
			case Ok(rv):
				res.records.set(r.name, rv);
				res.recordOrder.push(r.name);
			case Err(e):
				err = e;
		}
		return err;
	}

	static function evalModuleAlias(ctx:TypeVmContext, a:TypeAliasDecl, res:TypeVmEvalModuleResult):Null<TypeVmError> {
		if (a.typeParams.length != 0) return null;
		var aRes = evalAlias(ctx, a.name, []);
		var err:Null<TypeVmError> = null;
		switch (aRes) {
			case Ok(av):
				res.aliases.set(a.name, av);
				res.aliasOrder.push(a.name);
			case Err(e):
				err = e;
		}
		return err;
	}

	public static function evalModule(mod:ModuleDecl, cfg:Null<TypeVmConfig>):Result<TypeVmEvalModuleResult, TypeVmError> {
		var ctx = newContext(mod, cfg);
		var res:TypeVmEvalModuleResult = {
			aliases: new HashMap<String, TypeVal>(),
			records: new HashMap<String, TypeVal>(),
			aliasOrder: [],
			recordOrder: []
		};
		var err:Null<TypeVmError> = null;
		var i = 0;
		while (i < mod.decls.length && err == null) {
			var d = mod.decls[i];
			switch (d) {
				case DRecord(r):
					err = evalModuleRecord(ctx, r, res);
				case DTypeAlias(a):
					err = evalModuleAlias(ctx, a, res);
				case DFn(_) | DEnum(_) | DInterface(_) | DImpl(_) | DConst(_) | DIsland(_) | DGraph(_) | DExtern(_) | DHostClass(_) | DHost(_) | DFrom(_) | DBudget(_) | DDomain(_) | DSlot(_) | DAdapter(_) | DPlugin(_) | DLoad(_) | DProject(_) | DLet(_):
					noop();
			}
			i = i + 1;
		}
		if (err != null) return Err(err);
		return Ok(res);
	}

	public static function evalRecordDecl(ctx:TypeVmContext, r:RecordDecl):Result<TypeVal, TypeVmError> {
		if (!consumeFuel(ctx, 1)) return mkErr(TYPE_VM_FUEL_EXCEEDED, "fuel exceeded evaluating record " + r.name);
		if (ctx.depth >= ctx.cfg.maxRecursionDepth) {
			return mkErr(TYPE_VM_DEPTH_EXCEEDED, "max recursion depth exceeded evaluating record " + r.name);
		}
		var recMod = ctx.recordModule.exists(r.name) ? ctx.recordModule.get(r.name) : ctx.currentModule;
		var origin = recMod == null ? ctx.currentModule : recMod;
		var env = new HashMap<String, TypeVal>();
		var fields:Array<TypeFieldInfo> = [];
		ctx.depth = ctx.depth + 1;
		var i = 0;
		while (i < r.fields.length) {
			var f:FieldDecl = r.fields[i];
			var ftyRes = evalExpr(ctx, f.ty, env);
			var fty:TypeVal = TVNever;
			var err:Null<TypeVmError> = null;
			switch (ftyRes) {
				case Ok(tv):
					fty = tv;
				case Err(e):
					err = e;
			}
			if (err != null) {
				ctx.depth = ctx.depth - 1;
				return Err(err);
			}
			var isPriv = false;
			switch (f.vis) {
				case VPrivate:
					isPriv = true;
				case VPackage | VPublic:
					noop();
			}
			fields.push({
				name: f.name,
				ty: fty,
				isPrivate: isPriv,
				declOrder: f.declOrder,
				originModule: origin
			});
			i = i + 1;
		}
		ctx.depth = ctx.depth - 1;
		return Ok(TVRecord(fields));
	}

	public static function buildMemoKey(ctx:TypeVmContext, name:String, args:Array<TypeVal>):String {
		var argKeys:Array<String> = [];
		var ai = 0;
		while (ai < args.length) {
			argKeys.push(valToKey(args[ai]));
			ai = ai + 1;
		}
		var defMod = ctx.aliasModule.exists(name) ? ctx.aliasModule.get(name) : ctx.currentModule;
		var defStr = defMod == null ? ctx.currentModule : defMod;
		return name + "(" + argKeys.join(",") + ")@caller=" + ctx.visibilityContext + "|def=" + defStr;
	}

	public static function evalAlias(ctx:TypeVmContext, name:String, args:Array<TypeVal>):Result<TypeVal, TypeVmError> {
		if (!consumeFuel(ctx, 1)) return mkErr(TYPE_VM_FUEL_EXCEEDED, "fuel exceeded evaluating alias " + name);
		if (ctx.depth >= ctx.cfg.maxRecursionDepth) {
			return mkErr(TYPE_VM_DEPTH_EXCEEDED, "max recursion depth exceeded evaluating alias " + name);
		}
		if (!ctx.aliases.exists(name)) {
			return mkErr(TYPE_VM_UNKNOWN_SYMBOL, "unknown type alias: " + name);
		}
		var memoKey = buildMemoKey(ctx, name, args);
		var keyErr = checkKeyLength(ctx, memoKey);
		if (keyErr != null) return Err(keyErr);
		if (ctx.memo.exists(memoKey)) {
			var cached = ctx.memo.get(memoKey);
			if (cached != null) {
				ctx.memoHits = ctx.memoHits + 1;
				return Ok(cached);
			}
		}
		var aliasMod = ctx.aliasModule.exists(name) ? ctx.aliasModule.get(name) : null;
		var visitKey = lp(aliasMod != null ? aliasMod : ctx.currentModule) + "." + lp(name);
		if (ctx.visitingAliases.exists(visitKey)) {
			return mkErr(PREBAKE_DIRECT_CYCLE, "cyclic type alias detected: " + name);
		}
		var decl = ctx.aliases.get(name);
		if (decl == null) return mkErr(TYPE_VM_UNKNOWN_SYMBOL, "unknown type alias: " + name);
		var tp:Array<GenericParam> = decl.typeParams;
		if (args.length != tp.length) {
			return mkErr(TYPE_VM_ARITY_MISMATCH, "alias " + name + " expects " + tp.length + " args, got " + args.length);
		}
		var localEnv = new HashMap<String, TypeVal>();
		var pi = 0;
		while (pi < tp.length) {
			localEnv.set(tp[pi].name, args[pi]);
			pi = pi + 1;
		}
		ctx.visitingAliases.set(visitKey, true);
		ctx.depth = ctx.depth + 1;
		var prevMod = ctx.currentModule;
		var prevVis = ctx.visibilityContext;
		// Switch name-resolution module to the alias's defining module while
		// keeping caller visibilityContext unchanged so cross-module callers
		// cannot elevate privileges via an alias.
		if (aliasMod != null) {
			ctx.currentModule = aliasMod;
		}
		var outRes = evalExpr(ctx, decl.target, localEnv);
		ctx.depth = ctx.depth - 1;
		ctx.currentModule = prevMod;
		ctx.visibilityContext = prevVis;
		ctx.visitingAliases.remove(visitKey);
		var outErr = errOf(outRes);
		if (outErr != null) return Err(outErr);
		var outVal = okOf(outRes, TVNever);
		var putErr = memoPut(ctx, memoKey, outVal);
		if (putErr != null) return Err(putErr);
		return Ok(outVal);
	}

	static function evalRecordLit(ctx:TypeVmContext, fields:Array<FieldDecl>, env:HashMap<String, TypeVal>):Result<TypeVal, TypeVmError> {
		var out:Array<TypeFieldInfo> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			var fRes = evalExpr(ctx, f.ty, env);
			var fe = errOf(fRes);
			if (fe != null) return Err(fe);
			var fty = okOf(fRes, TVNever);
			var isPriv = false;
			switch (f.vis) {
				case VPrivate:
					isPriv = true;
				case VPackage | VPublic:
					noop();
			}
			out.push({name: f.name, ty: fty, isPrivate: isPriv, declOrder: f.declOrder, originModule: ctx.currentModule});
			i = i + 1;
		}
		return Ok(TVRecord(out));
	}

	static function evalUnionExpr(ctx:TypeVmContext, left:TypeExpr, right:TypeExpr, env:HashMap<String, TypeVal>):Result<TypeVal, TypeVmError> {
		var lRes = evalExpr(ctx, left, env);
		var le = errOf(lRes);
		if (le != null) return Err(le);
		var rRes = evalExpr(ctx, right, env);
		var re = errOf(rRes);
		if (re != null) return Err(re);
		return Ok(flattenUnion([okOf(lRes, TVNever), okOf(rRes, TVNever)]));
	}

	static function evalPlusExpr(ctx:TypeVmContext, left:TypeExpr, right:TypeExpr, env:HashMap<String, TypeVal>):Result<TypeVal, TypeVmError> {
		var lOrig = recordOriginModule(ctx, left);
		var rOrig = recordOriginModule(ctx, right);
		var lRes = evalExpr(ctx, left, env);
		var le = errOf(lRes);
		if (le != null) return Err(le);
		var rRes = evalExpr(ctx, right, env);
		var re = errOf(rRes);
		if (re != null) return Err(re);
		return evalRecordPlus(ctx, okOf(lRes, TVNever), okOf(rRes, TVNever), isExternalRecordAccess(ctx, lOrig), isExternalRecordAccess(ctx, rOrig));
	}

	static function evalMinusExpr(ctx:TypeVmContext, left:TypeExpr, keys:Array<String>, env:HashMap<String, TypeVal>):Result<TypeVal, TypeVmError> {
		var lOrig = recordOriginModule(ctx, left);
		var lRes = evalExpr(ctx, left, env);
		var le = errOf(lRes);
		if (le != null) return Err(le);
		return evalRecordMinus(ctx, okOf(lRes, TVNever), keys, isExternalRecordAccess(ctx, lOrig));
	}

	static function evalArrayLitExpr(ctx:TypeVmContext, items:Array<TypeExpr>, env:HashMap<String, TypeVal>):Result<TypeVal, TypeVmError> {
		var out:Array<TypeVal> = [];
		var i = 0;
		while (i < items.length) {
			var ir = evalExpr(ctx, items[i], env);
			var ie = errOf(ir);
			if (ie != null) return Err(ie);
			out.push(okOf(ir, TVNever));
			i = i + 1;
		}
		return Ok(flattenUnion(out));
	}

	static function evalMatchExpr(ctx:TypeVmContext, scrutinee:TypeExpr, arms:Array<TypeMatchArm>, env:HashMap<String, TypeVal>):Result<TypeVal, TypeVmError> {
		var scRes = evalExpr(ctx, scrutinee, env);
		var se = errOf(scRes);
		if (se != null) return Err(se);
		return evalMatch(ctx, okOf(scRes, TVNever), arms, env);
	}

	static function evalTupleExpr(ctx:TypeVmContext, items:Array<TypeExpr>, env:HashMap<String, TypeVal>):Result<TypeVal, TypeVmError> {
		var vals:Array<TypeVal> = [];
		var i = 0;
		while (i < items.length) {
			var ir = evalExpr(ctx, items[i], env);
			var ie = errOf(ir);
			if (ie != null) return Err(ie);
			vals.push(okOf(ir, TVNever));
			i = i + 1;
		}
		return Ok(TVTuple(vals));
	}

	static function evalDynExpr(ctx:TypeVmContext, iface:TypeExpr, env:HashMap<String, TypeVal>):Result<TypeVal, TypeVmError> {
		var ir = evalExpr(ctx, iface, env);
		var ie = errOf(ir);
		if (ie != null) return Err(ie);
		return Ok(TVDyn(okOf(ir, TVNever)));
	}

	static function isStrictIntLiteral(raw:String):Bool {
		if (raw.length == 0) return false;
		var i = 0;
		var first = raw.charCodeAt(0);
		if (first == 43 || first == 45) {
			if (raw.length == 1) return false;
			i = 1;
		}
		while (i < raw.length) {
			var c = raw.charCodeAt(i);
			if (c == null || c < 48 || c > 57) return false;
			i = i + 1;
		}
		return true;
	}

	static function evalLiteralExpr(raw:String):Result<TypeVal, TypeVmError> {
		if (raw == "true") return Ok(TVLitBool(true));
		if (raw == "false") return Ok(TVLitBool(false));
		if (raw.length >= 2) {
			var first = raw.charCodeAt(0);
			var last = raw.charCodeAt(raw.length - 1);
			if ((first == 34 && last == 34) || (first == 39 && last == 39)) {
				return Ok(TVLitStr(unquote(raw)));
			}
		}
		if (isStrictIntLiteral(raw)) {
			var parsedInt = Std.parseInt(raw);
			if (parsedInt != null) return Ok(TVLitInt(parsedInt));
		}
		return mkErr(TYPE_VM_INVALID_OP, "invalid literal in TypeVm: " + raw);
	}

	static function evalSelfExpr(env:HashMap<String, TypeVal>):Result<TypeVal, TypeVmError> {
		var sv = lookupEnv(env, "Self");
		if (sv != null) return Ok(sv);
		return Ok(TVNamed("Self"));
	}

	static function evalConstField(objVal:TypeVal, field:String, env:HashMap<String, TypeVal>):Result<TypeVal, TypeVmError> {
		var fs = asRecordFields(objVal);
		if (fs == null) fs = asFieldTable(objVal);
		if (fs != null) {
			var i = 0;
			while (i < fs.length) {
				if (fs[i].name == field) return Ok(fs[i].ty);
				i = i + 1;
			}
			return mkErr(TYPE_VM_UNKNOWN_SYMBOL, "unknown field in type-level condition: " + field);
		}
		var s = asLitStr(objVal);
		if (s != null && field == "length") return Ok(TVLitInt(s.length));
		var ks = asKeyList(objVal);
		if (ks != null && field == "length") return Ok(TVLitInt(ks.length));
		var nm = asNamed(objVal);
		if (nm != null) {
			var dotted = nm + "." + field;
			var bound = lookupEnv(env, dotted);
			if (bound != null) return Ok(bound);
			return Ok(TVNamed(dotted));
		}
		return mkErr(TYPE_VM_INVALID_OP, "cannot access field " + field + " on " + valToString(objVal));
	}

	static function evalConstBinary(
		ctx:TypeVmContext,
		op:BinOp,
		left:Expr,
		right:Expr,
		env:HashMap<String, TypeVal>
	):Result<TypeVal, TypeVmError> {
		switch (op) {
			case OpAnd:
				var lRes = evalConstExpr(ctx, left, env);
				var le = errOf(lRes);
				if (le != null) return Err(le);
				var lb = asLitBool(okOf(lRes, TVNever));
				if (lb == null) return mkErr(TYPE_VM_INVALID_OP, "type-level && expects Bool operand");
				if (!lb) return Ok(TVLitBool(false));
				var rRes = evalConstExpr(ctx, right, env);
				var re = errOf(rRes);
				if (re != null) return Err(re);
				var rb = asLitBool(okOf(rRes, TVNever));
				if (rb == null) return mkErr(TYPE_VM_INVALID_OP, "type-level && expects Bool operand");
				return Ok(TVLitBool(rb));
			case OpOr:
				var lRes = evalConstExpr(ctx, left, env);
				var le = errOf(lRes);
				if (le != null) return Err(le);
				var lb = asLitBool(okOf(lRes, TVNever));
				if (lb == null) return mkErr(TYPE_VM_INVALID_OP, "type-level || expects Bool operand");
				if (lb) return Ok(TVLitBool(true));
				var rRes = evalConstExpr(ctx, right, env);
				var re = errOf(rRes);
				if (re != null) return Err(re);
				var rb = asLitBool(okOf(rRes, TVNever));
				if (rb == null) return mkErr(TYPE_VM_INVALID_OP, "type-level || expects Bool operand");
				return Ok(TVLitBool(rb));
			case OpEq | OpNotEq | OpLt | OpLtEq | OpGt | OpGtEq | OpAdd | OpSub | OpMul | OpDiv | OpMod:
				var lRes = evalConstExpr(ctx, left, env);
				var le = errOf(lRes);
				if (le != null) return Err(le);
				var rRes = evalConstExpr(ctx, right, env);
				var re = errOf(rRes);
				if (re != null) return Err(re);
				var lv = okOf(lRes, TVNever);
				var rv = okOf(rRes, TVNever);
				return evalConstBinaryEager(op, lv, rv);
			case OpPipe | OpRange | OpRangeEq | OpBitOr | OpBitXor | OpBitAnd | OpIs | OpSpaceship | OpShl | OpShr | OpUShr | OpNullCoalesce:
				return mkErr(TYPE_VM_INVALID_OP, "unsupported binary operator in type-level condition");
		}
	}

	static function evalConstBinaryEager(op:BinOp, lv:TypeVal, rv:TypeVal):Result<TypeVal, TypeVmError> {
		switch (op) {
			case OpEq:
				return Ok(TVLitBool(valsEqual(lv, rv)));
			case OpNotEq:
				return Ok(TVLitBool(!valsEqual(lv, rv)));
			case OpLt | OpLtEq | OpGt | OpGtEq:
				var li = asLitInt(lv);
				var ri = asLitInt(rv);
				if (li != null && ri != null) {
					var c = li < ri ? -1 : (li > ri ? 1 : 0);
					return Ok(TVLitBool(evalCmpOp(op, c)));
				}
				var ls = asLitStr(lv);
				var rs = asLitStr(rv);
				if (ls != null && rs != null) {
					var c = compareCanonicalNames(ls, rs);
					return Ok(TVLitBool(evalCmpOp(op, c)));
				}
				return mkErr(TYPE_VM_INVALID_OP, "comparison in type-level condition requires matching Int or String literals");
			case OpAdd:
				var li = asLitInt(lv);
				var ri = asLitInt(rv);
				if (li != null && ri != null) return Ok(TVLitInt(li + ri));
				var ls = asLitStr(lv);
				var rs = asLitStr(rv);
				if (ls != null && rs != null) {
					var parts:Array<String> = [ls, rs];
					return Ok(TVLitStr(parts.join("")));
				}
				return mkErr(TYPE_VM_INVALID_OP, "type-level + requires matching Int or String literals");
			case OpSub:
				var li = asLitInt(lv);
				var ri = asLitInt(rv);
				if (li != null && ri != null) return Ok(TVLitInt(li - ri));
				return mkErr(TYPE_VM_INVALID_OP, "type-level - requires Int literals");
			case OpMul:
				var li = asLitInt(lv);
				var ri = asLitInt(rv);
				if (li != null && ri != null) return Ok(TVLitInt(li * ri));
				return mkErr(TYPE_VM_INVALID_OP, "type-level * requires Int literals");
			case OpDiv:
				var li = asLitInt(lv);
				var ri = asLitInt(rv);
				if (li == null || ri == null) return mkErr(TYPE_VM_INVALID_OP, "type-level / requires Int literals");
				if (ri == 0) return mkErr(TYPE_VM_INVALID_OP, "division by zero in type-level condition");
				return Ok(TVLitInt(Std.int(li / ri)));
			case OpMod:
				var li = asLitInt(lv);
				var ri = asLitInt(rv);
				if (li == null || ri == null) return mkErr(TYPE_VM_INVALID_OP, "type-level % requires Int literals");
				if (ri == 0) return mkErr(TYPE_VM_INVALID_OP, "modulo by zero in type-level condition");
				return Ok(TVLitInt(li % ri));
			case OpAnd | OpOr | OpPipe | OpRange | OpRangeEq | OpBitOr | OpBitXor | OpBitAnd | OpIs | OpSpaceship | OpShl | OpShr | OpUShr | OpNullCoalesce:
				return mkErr(TYPE_VM_INVALID_OP, "unsupported binary operator in type-level condition");
		}
	}

	static function evalCmpOp(op:BinOp, c:Int):Bool {
		return switch (op) {
			case OpLt: c < 0;
			case OpLtEq: c <= 0;
			case OpGt: c > 0;
			case OpGtEq: c >= 0;
			case OpEq: c == 0;
			case OpNotEq: c != 0;
			case OpAnd | OpOr | OpPipe | OpRange | OpRangeEq | OpBitOr | OpBitXor | OpBitAnd | OpIs | OpSpaceship | OpShl | OpShr | OpUShr | OpAdd | OpSub | OpMul | OpDiv | OpMod | OpNullCoalesce: false;
		};
	}

	static function evalConstCall(
		ctx:TypeVmContext,
		callee:Expr,
		args:Array<NamedOrPosArg>,
		env:HashMap<String, TypeVal>
	):Result<TypeVal, TypeVmError> {
		var fnName:Null<String> = switch (callee) {
			case EIdent(nm, _): nm;
			case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EBytes(_, _) | EInterpString(_, _) | EChar(_, _) | EUnit(_) | ESpecial(_, _) | EField(_, _, _) | EIndex(_, _, _) | ECall(_, _, _, _) | EUnary(_, _, _) | EBinary(_, _, _, _) | ETry(_, _) | EAwait(_, _) | EBlock(_, _, _) | EIf(_, _, _, _) | EMatch(_, _, _) | ERace(_, _) | EClosure(_, _, _, _, _) | ERecordInit(_, _, _) | EArray(_, _) | ETuple(_, _) | EMap(_, _) | EReturn(_, _) | EBreak(_, _) | EContinue(_) | EAs(_, _, _) | EFlowBlock(_, _, _, _) | ESpawn(_, _) | ECancelFlow(_, _) | EJoin(_, _): null;
		};
		if (fnName == null) return mkErr(TYPE_VM_INVALID_OP, "unsupported call target in type-level condition");
		if (fnName == "hasField") {
			if (args.length != 2) return mkErr(TYPE_VM_ARITY_MISMATCH, "hasField expects 2 arguments");
			var rRes = evalConstExpr(ctx, args[0].value, env);
			var re = errOf(rRes);
			if (re != null) return Err(re);
			var nRes = evalConstExpr(ctx, args[1].value, env);
			var ne = errOf(nRes);
			if (ne != null) return Err(ne);
			var rv = okOf(rRes, TVNever);
			var targetName = asLitStr(okOf(nRes, TVNever));
			if (targetName == null) return mkErr(TYPE_VM_INVALID_OP, "hasField arg 2 must be string literal");
			var fs = asRecordFields(rv);
			if (fs == null) fs = asFieldTable(rv);
			if (fs == null) return Ok(TVLitBool(false));
			var i = 0;
			while (i < fs.length) {
				if (fs[i].name == targetName) return Ok(TVLitBool(true));
				i = i + 1;
			}
			return Ok(TVLitBool(false));
		}
		if (fnName == "len") {
			if (args.length != 1) return mkErr(TYPE_VM_ARITY_MISMATCH, "len expects 1 argument");
			var aRes = evalConstExpr(ctx, args[0].value, env);
			var ae = errOf(aRes);
			if (ae != null) return Err(ae);
			var av = okOf(aRes, TVNever);
			var s = asLitStr(av);
			if (s != null) return Ok(TVLitInt(s.length));
			var ks = asKeyList(av);
			if (ks != null) return Ok(TVLitInt(ks.length));
			var fs = asRecordFields(av);
			if (fs == null) fs = asFieldTable(av);
			if (fs != null) return Ok(TVLitInt(fs.length));
			var ums = asUnionMembers(av);
			if (ums != null) return Ok(TVLitInt(ums.length));
			return mkErr(TYPE_VM_INVALID_OP, "len does not support " + valToString(av));
		}
		if (fnName == "contains") {
			if (args.length != 2) return mkErr(TYPE_VM_ARITY_MISMATCH, "contains expects 2 arguments");
			var cRes = evalConstExpr(ctx, args[0].value, env);
			var ce = errOf(cRes);
			if (ce != null) return Err(ce);
			var iRes = evalConstExpr(ctx, args[1].value, env);
			var ie = errOf(iRes);
			if (ie != null) return Err(ie);
			var cv = okOf(cRes, TVNever);
			var iv = okOf(iRes, TVNever);
			var cs = asLitStr(cv);
			var is = asLitStr(iv);
			if (cs != null && is != null) return Ok(TVLitBool(cs.indexOf(is) >= 0));
			var ks = asKeyList(cv);
			if (ks != null && is != null) {
				var ki = 0;
				while (ki < ks.length) {
					if (ks[ki] == is) return Ok(TVLitBool(true));
					ki = ki + 1;
				}
				return Ok(TVLitBool(false));
			}
			var fs = asRecordFields(cv);
			if (fs == null) fs = asFieldTable(cv);
			if (fs != null && is != null) {
				var fi = 0;
				while (fi < fs.length) {
					if (fs[fi].name == is) return Ok(TVLitBool(true));
					fi = fi + 1;
				}
				return Ok(TVLitBool(false));
			}
			var ums = asUnionMembers(cv);
			if (ums != null) {
				var ui = 0;
				while (ui < ums.length) {
					if (valsEqual(ums[ui], iv)) return Ok(TVLitBool(true));
					ui = ui + 1;
				}
				return Ok(TVLitBool(false));
			}
			return Ok(TVLitBool(false));
		}
		return mkErr(TYPE_VM_UNKNOWN_SYMBOL, "unknown function in type-level condition: " + fnName);
	}

	static function evalConstExpr(ctx:TypeVmContext, e:Expr, env:HashMap<String, TypeVal>):Result<TypeVal, TypeVmError> {
		if (!consumeFuel(ctx, 1)) return mkErr(TYPE_VM_FUEL_EXCEEDED, "type VM fuel exhausted in condition");
		return switch (e) {
			case EBool(v, _): Ok(TVLitBool(v));
			case EInt(raw, _, _):
				var parsed = Std.parseInt(raw);
				if (parsed == null) return mkErr(TYPE_VM_INVALID_OP, "invalid int literal in type-level condition: " + raw);
				Ok(TVLitInt(parsed));
			case EString(v, _, _): Ok(TVLitStr(v));
			case EUnit(_): Ok(TVPrim("Unit"));
			case EIdent(name, _):
				var bound = lookupEnv(env, name);
				if (bound != null) return Ok(bound);
				if (name == "true") return Ok(TVLitBool(true));
				if (name == "false") return Ok(TVLitBool(false));
				if (ctx.aliases.exists(name)) return evalAlias(ctx, name, []);
				if (ctx.records.exists(name)) {
					var rDecl = ctx.records.get(name);
					if (rDecl != null) return evalRecordDecl(ctx, rDecl);
				}
				Ok(TVNamed(name));
			case EField(obj, field, _):
				var oRes = evalConstExpr(ctx, obj, env);
				var oe = errOf(oRes);
				if (oe != null) return Err(oe);
				evalConstField(okOf(oRes, TVNever), field, env);
			case EUnary(op, operand, _):
				var vRes = evalConstExpr(ctx, operand, env);
				var ve = errOf(vRes);
				if (ve != null) return Err(ve);
				var v = okOf(vRes, TVNever);
				switch (op) {
					case UNot:
						var b = asLitBool(v);
						if (b == null) return mkErr(TYPE_VM_INVALID_OP, "type-level ! expects Bool operand");
						Ok(TVLitBool(!b));
					case UNeg:
						var n = asLitInt(v);
						if (n == null) return mkErr(TYPE_VM_INVALID_OP, "type-level unary - expects Int operand");
						Ok(TVLitInt(-n));
					case UBitNot:
						var n = asLitInt(v);
						if (n == null) return mkErr(TYPE_VM_INVALID_OP, "type-level ~ expects Int operand");
						Ok(TVLitInt(~n));
				}
			case EBinary(op, left, right, _):
				evalConstBinary(ctx, op, left, right, env);
			case ECall(callee, _, args, _):
				evalConstCall(ctx, callee, args, env);
			case EFloat(_, _, _) | EBytes(_, _) | EInterpString(_, _) | EChar(_, _) | ESpecial(_, _) | EIndex(_, _, _) | ETry(_, _) | EAwait(_, _) | EBlock(_, _, _) | EIf(_, _, _, _) | EMatch(_, _, _) | ERace(_, _) | EClosure(_, _, _, _, _) | ERecordInit(_, _, _) | EArray(_, _) | ETuple(_, _) | EMap(_, _) | EReturn(_, _) | EBreak(_, _) | EContinue(_) | EAs(_, _, _) | EFlowBlock(_, _, _, _) | ESpawn(_, _) | ECancelFlow(_, _) | EJoin(_, _):
				mkErr(TYPE_VM_INVALID_OP, "unsupported expression in type-level condition");
		};
	}

	static function evalIfExpr(
		ctx:TypeVmContext,
		cond:Expr,
		thenTy:TypeExpr,
		elseTy:Null<TypeExpr>,
		env:HashMap<String, TypeVal>
	):Result<TypeVal, TypeVmError> {
		var cRes = evalConstExpr(ctx, cond, env);
		var ce = errOf(cRes);
		if (ce != null) return Err(ce);
		var cv = okOf(cRes, TVNever);
		var b = asLitBool(cv);
		if (b == null) {
			return mkErr(TYPE_VM_INVALID_OP, "type-level if condition must evaluate to Bool, got " + valToString(cv));
		}
		if (b) return evalExpr(ctx, thenTy, env);
		if (elseTy != null) return evalExpr(ctx, elseTy, env);
		return Ok(TVPrim("Unit"));
	}

	public static function evalExpr(ctx:TypeVmContext, ty:TypeExpr, env:HashMap<String, TypeVal>):Result<TypeVal, TypeVmError> {
		if (!consumeFuel(ctx, 1)) return mkErr(TYPE_VM_FUEL_EXCEEDED, "type VM fuel exhausted");
		if (ctx.depth >= ctx.cfg.maxRecursionDepth) {
			return mkErr(TYPE_VM_DEPTH_EXCEEDED, "type VM recursion depth exceeded");
		}
		ctx.depth = ctx.depth + 1;
		var out = evalExprInner(ctx, ty, env);
		ctx.depth = ctx.depth - 1;
		return out;
	}

	static function evalExprInner(ctx:TypeVmContext, ty:TypeExpr, env:HashMap<String, TypeVal>):Result<TypeVal, TypeVmError> {
		return switch (ty) {
			case TyUnit(_): Ok(TVPrim("Unit"));
			case TySelf(_): evalSelfExpr(env);
			case TyLiteral(raw, _): evalLiteralExpr(raw);
			case TyNamed(path, args, _): evalNamed(ctx, path, args, env);
			case TyRecord(fields, _): evalRecordLit(ctx, fields, env);
			case TyUnion(left, right, _): evalUnionExpr(ctx, left, right, env);
			case TyPlus(left, right, _): evalPlusExpr(ctx, left, right, env);
			case TyMinus(left, keys, _): evalMinusExpr(ctx, left, keys, env);
			case TyCall(name, args, _): evalCall(ctx, name, args, env);
			case TyArrayLit(items, _): evalArrayLitExpr(ctx, items, env);
			case TyMatch(scrutinee, arms, _): evalMatchExpr(ctx, scrutinee, arms, env);
			case TyIf(cond, thenTy, elseTy, _): evalIfExpr(ctx, cond, thenTy, elseTy, env);
			case TyFn(params, ret, isFlow, _):
				var pVals:Array<TypeVal> = [];
				var pi = 0;
				while (pi < params.length) {
					var pr = evalExpr(ctx, params[pi], env);
					var pe = errOf(pr);
					if (pe != null) return Err(pe);
					pVals.push(okOf(pr, TVNever));
					pi = pi + 1;
				}
				var rr = evalExpr(ctx, ret, env);
				var re = errOf(rr);
				if (re != null) return Err(re);
				var rv = okOf(rr, TVNever);
				Ok(TVFn(pVals, rv, isFlow));
			case TyTuple(items, _): evalTupleExpr(ctx, items, env);
			case TyDyn(iface, _): evalDynExpr(ctx, iface, env);
			case TyInout(inner, _): evalExpr(ctx, inner, env);
		};
	}

	static function evalNamed(ctx:TypeVmContext, path:Array<String>, args:Array<TypeExpr>, env:HashMap<String, TypeVal>):Result<TypeVal, TypeVmError> {
		var name = path.join(".");
		if (name == "Never") return Ok(TVNever);
		if (name == "_" && args.length == 0) return Ok(TVNamed("_"));
		if (args.length == 0) {
			if (path.length == 2 && path[1] == "cases") {
				var enumName = path[0];
				if (!ctx.enumCases.exists(enumName)) {
					var boundEnum = lookupEnv(env, enumName);
					if (boundEnum != null) {
						switch (boundEnum) {
							case TVNamed(bn): enumName = bn;
							case _:
						}
					}
				}
				if (ctx.enumCases.exists(enumName)) {
					var cs = ctx.enumCases.get(enumName);
					if (cs != null) return Ok(TVKeyList(cs));
				}
				return mkErr(TYPE_VM_UNKNOWN_SYMBOL, "unknown enum for .cases: " + enumName);
			}
			var bound = lookupEnv(env, name);
			if (bound != null) return Ok(bound);
			if (isPrimitiveName(name)) return Ok(TVPrim(name));
			if (name == "CamelCase" || name == "SnakeCase" || name == "PascalCase") {
				return Ok(TVNamed(name));
			}
			if (ctx.aliases.exists(name)) return evalAlias(ctx, name, []);
			if (ctx.records.exists(name)) {
				var rDecl = ctx.records.get(name);
				if (rDecl != null) return evalRecordDecl(ctx, rDecl);
			}
			return Ok(TVNamed(name));
		}
		var evalArgs:Array<TypeVal> = [];
		var i = 0;
		while (i < args.length) {
			var ar = evalExpr(ctx, args[i], env);
			var _e_v = errOf(ar);
			if (_e_v != null) return Err(_e_v);
			evalArgs.push(okOf(ar, TVNever));
			i = i + 1;
		}
		if (ctx.aliases.exists(name)) return evalAlias(ctx, name, evalArgs);
		var argStrs:Array<String> = [];
		var j = 0;
		while (j < evalArgs.length) {
			argStrs.push(valToString(evalArgs[j]));
			j = j + 1;
		}
		return Ok(TVNamed(name + "<" + argStrs.join(", ") + ">"));
	}

	static function evalRecordPlus(
		ctx:TypeVmContext,
		left:TypeVal,
		right:TypeVal,
		leftExternal:Bool,
		rightExternal:Bool
	):Result<TypeVal, TypeVmError> {
		var lFields = asRecordFields(left);
		if (lFields == null) {
			return mkErr(TYPE_VM_INVALID_OP, "record merge (+) requires record on left, got " + valToString(left));
		}
		var rFields = asRecordFields(right);
		if (rFields == null) {
			return mkErr(TYPE_VM_INVALID_OP, "record merge (+) requires record on right, got " + valToString(right));
		}
		if ((leftExternal && hasPrivateFields(lFields)) || hasExternalPrivateFields(ctx, lFields)) {
			return mkErr(PRIVATE_FIELD_VIOLATION, "cannot merge external record containing private fields");
		}
		if ((rightExternal && hasPrivateFields(rFields)) || hasExternalPrivateFields(ctx, rFields)) {
			return mkErr(PRIVATE_FIELD_VIOLATION, "cannot merge external record containing private fields");
		}
		var out:Array<TypeFieldInfo> = [];
		var seen = new HashMap<String, TypeVal>();
		var order = 0;
		var i = 0;
		while (i < lFields.length) {
			var f = lFields[i];
			out.push({name: f.name, ty: f.ty, isPrivate: f.isPrivate, declOrder: order, originModule: f.originModule});
			seen.set(f.name, f.ty);
			order = order + 1;
			i = i + 1;
		}
		var j = 0;
		while (j < rFields.length) {
			var rf = rFields[j];
			if (seen.exists(rf.name)) {
				var existing = seen.get(rf.name);
				if (existing != null && !valsEqual(existing, rf.ty)) {
					return mkErr(TYPE_VM_DUPLICATE_KEY, "duplicate incompatible key in record merge: " + rf.name);
				}
			} else {
				out.push({name: rf.name, ty: rf.ty, isPrivate: rf.isPrivate, declOrder: order, originModule: rf.originModule});
				seen.set(rf.name, rf.ty);
				order = order + 1;
			}
			j = j + 1;
		}
		return Ok(TVRecord(out));
	}

	static function evalRecordMinus(ctx:TypeVmContext, left:TypeVal, keys:Array<String>, isExternal:Bool):Result<TypeVal, TypeVmError> {
		var lFields = asRecordFields(left);
		if (lFields == null) {
			return mkErr(TYPE_VM_INVALID_OP, "record projection (-) requires record, got " + valToString(left));
		}
		var dropSet = new HashMap<String, Bool>();
		var ki = 0;
		while (ki < keys.length) {
			dropSet.set(unquote(keys[ki]), true);
			ki = ki + 1;
		}
		var out:Array<TypeFieldInfo> = [];
		var order = 0;
		var i = 0;
		while (i < lFields.length) {
			var f = lFields[i];
			if (!dropSet.exists(f.name)) {
				if ((isExternal && isPrivateField(f)) || isExternalPrivateField(ctx, f)) {
					return mkErr(PRIVATE_FIELD_VIOLATION, "cannot retain private field from external module after projection: " + f.name);
				}
				out.push({name: f.name, ty: f.ty, isPrivate: f.isPrivate, declOrder: order, originModule: f.originModule});
				order = order + 1;
			}
			i = i + 1;
		}
		return Ok(TVRecord(out));
	}

	static function isWildcardExpr(e:TypeExpr):Bool {
		return switch (e) {
			case TyNamed(path, _, _): path.length == 1 && path[0] == "_";
			case TyFn(_, _, _, _) | TyTuple(_, _) | TyDyn(_, _) | TyRecord(_, _) | TyUnion(_, _, _) | TyPlus(_, _, _) | TyMinus(_, _, _) | TyLiteral(_, _) | TyInout(_, _) | TyCall(_, _, _) | TyArrayLit(_, _) | TyMatch(_, _, _) | TyIf(_, _, _, _) | TySelf(_) | TyUnit(_): false;
		};
	}

	static function evalMatch(ctx:TypeVmContext, scrutinee:TypeVal, arms:Array<TypeMatchArm>, env:HashMap<String, TypeVal>):Result<TypeVal, TypeVmError> {
		if (!consumeFuel(ctx, 1)) return mkErr(TYPE_VM_FUEL_EXCEEDED, "fuel exceeded in type match");
		if (ctx.depth >= ctx.cfg.maxRecursionDepth) {
			return mkErr(TYPE_VM_DEPTH_EXCEEDED, "type VM recursion depth exceeded in type match");
		}
		ctx.depth = ctx.depth + 1;
		var out = evalMatchInner(ctx, scrutinee, arms, env);
		ctx.depth = ctx.depth - 1;
		return out;
	}

	static function evalMatchInner(ctx:TypeVmContext, scrutinee:TypeVal, arms:Array<TypeMatchArm>, env:HashMap<String, TypeVal>):Result<TypeVal, TypeVmError> {
		// Distribute over unions
		var uMembers = asUnionMembers(scrutinee);
		if (uMembers != null) {
			var results:Array<TypeVal> = [];
			var mi = 0;
			while (mi < uMembers.length) {
				var mr = evalMatch(ctx, uMembers[mi], arms, env);
				var _e_v = errOf(mr);
				if (_e_v != null) return Err(_e_v);
				results.push(okOf(mr, TVNever));
				mi = mi + 1;
			}
			return Ok(flattenUnion(results));
		}
		if (isNever(scrutinee)) {
			return Ok(TVNever);
		}

		var i = 0;
		while (i < arms.length) {
			var arm = arms[i];
			var isWild = isWildcardExpr(arm.pattern);
			if (isWild) {
				return evalExpr(ctx, arm.body, env);
			}
			var patRes = evalExpr(ctx, arm.pattern, env);
			var patVal:TypeVal = TVNever;
			var _e_patVal = errOf(patRes);
			if (_e_patVal != null) return Err(_e_patVal);
			patVal = okOf(patRes, patVal);
			if (valsEqual(scrutinee, patVal)) {
				return evalExpr(ctx, arm.body, env);
			}
			i = i + 1;
		}
		return Ok(TVNever);
	}

	static function asNamed(v:TypeVal):Null<String> {
		return switch (v) {
			case TVNamed(nm): nm;
			case TVPrim(_) | TVLitStr(_) | TVLitInt(_) | TVLitBool(_) | TVNever | TVRecord(_) | TVUnion(_) | TVKeyList(_) | TVFieldTable(_) | TVTuple(_) | TVFn(_, _, _) | TVDyn(_): null;
		};
	}

	static function asFieldTable(v:TypeVal):Null<Array<TypeFieldInfo>> {
		return switch (v) {
			case TVFieldTable(fs): fs;
			case TVPrim(_) | TVNamed(_) | TVLitStr(_) | TVLitInt(_) | TVLitBool(_) | TVNever | TVRecord(_) | TVUnion(_) | TVKeyList(_) | TVTuple(_) | TVFn(_, _, _) | TVDyn(_): null;
		};
	}

	static function asArrayLitItems(e:TypeExpr):Null<Array<TypeExpr>> {
		return switch (e) {
			case TyArrayLit(xs, _): xs;
			case TyNamed(_, _, _) | TyFn(_, _, _, _) | TyTuple(_, _) | TyDyn(_, _) | TyRecord(_, _) | TyUnion(_, _, _) | TyPlus(_, _, _) | TyMinus(_, _, _) | TyLiteral(_, _) | TyInout(_, _) | TyCall(_, _, _) | TyMatch(_, _, _) | TyIf(_, _, _, _) | TySelf(_) | TyUnit(_): null;
		};
	}

	static function evalCall(ctx:TypeVmContext, name:String, args:Array<TypeExpr>, env:HashMap<String, TypeVal>):Result<TypeVal, TypeVmError> {
		if (!consumeFuel(ctx, 1)) return mkErr(TYPE_VM_FUEL_EXCEEDED, "fuel exceeded in type call " + name);
		if (isForbiddenHostCall(name)) {
			return mkErr(TYPE_VM_FORBIDDEN_CAP, "forbidden host/IO/concurrency capability in TypeVm: " + name);
		}

		// Special case: compileError("...")
		if (name == "compileError") {
			if (args.length < 1) return mkErr(COMPILE_ERROR, "compileError");
			var msgRes = evalExpr(ctx, args[0], env);
			var me = errOf(msgRes);
			if (me != null) return Err(me);
			return mkErr(COMPILE_ERROR, valToString(okOf(msgRes, TVNever)));
		}

		// Special case: unionOf([a, b, ...])
		if (name == "unionOf") {
			if (args.length != 1) return mkErr(TYPE_VM_ARITY_MISMATCH, "unionOf expects 1 argument");
			var items = asArrayLitItems(args[0]);
			if (items == null) return mkErr(TYPE_VM_INVALID_OP, "unionOf expects an array literal");
			var vals:Array<TypeVal> = [];
			var i = 0;
			while (i < items.length) {
				var ir = evalExpr(ctx, items[i], env);
				var _e_v = errOf(ir);
				if (_e_v != null) return Err(_e_v);
				vals.push(okOf(ir, TVNever));
				i = i + 1;
			}
			return Ok(flattenUnion(vals));
		}

		// Special case: mapFieldTypes(R, From -> To) or mapFieldTypes(R, TypeFn)
		if (name == "mapFieldTypes") {
			if (args.length != 2) return mkErr(TYPE_VM_ARITY_MISMATCH, "mapFieldTypes expects 2 arguments");
			var rRes = evalExpr(ctx, args[0], env);
			var _e_rVal = errOf(rRes);
			if (_e_rVal != null) return Err(_e_rVal);
			var rVal = okOf(rRes, TVNever);
			var fs = asRecordFields(rVal);
			if (fs == null) return mkErr(TYPE_VM_INVALID_OP, "mapFieldTypes expects a record");
			if (hasExternalPrivateFields(ctx, fs)) {
				return mkErr(PRIVATE_FIELD_VIOLATION, "cannot mapFieldTypes on external record with private fields");
			}
			var fnRes = evalMapFieldFn(ctx, args[1], env);
			if (fnRes.err != null) return Err(fnRes.err);
			if (fnRes.isFn) {
				var out:Array<TypeFieldInfo> = [];
				var i = 0;
				while (i < fs.length) {
					var f = fs[i];
					var newTy = valsEqual(f.ty, fnRes.fromTy) ? fnRes.toTy : f.ty;
					out.push({name: f.name, ty: newTy, isPrivate: f.isPrivate, declOrder: f.declOrder, originModule: f.originModule});
					i = i + 1;
				}
				return Ok(TVRecord(out));
			}
			var fnAliasName:Null<String> = switch (args[1]) {
				case TyNamed(path, fArgs, _) if (fArgs.length == 0):
					var qn = path.join(".");
					ctx.aliases.exists(qn) ? qn : null;
				case _: null;
			};
			if (fnAliasName != null) {
				var out:Array<TypeFieldInfo> = [];
				var i = 0;
				while (i < fs.length) {
					var f = fs[i];
					var mappedRes = evalAlias(ctx, fnAliasName, [f.ty]);
					var me = errOf(mappedRes);
					if (me != null) return Err(me);
					out.push({name: f.name, ty: okOf(mappedRes, f.ty), isPrivate: f.isPrivate, declOrder: f.declOrder, originModule: f.originModule});
					i = i + 1;
				}
				return Ok(TVRecord(out));
			}
			return mkErr(TYPE_VM_INVALID_OP, "mapFieldTypes second argument must be From -> To or type alias function");
		}

		// Standard evaluated-args primitives and combinators
		if (name == "literal") {
			if (args.length != 1) return mkErr(TYPE_VM_ARITY_MISMATCH, "literal expects 1 argument");
			return evalExpr(ctx, args[0], env);
		}
		if (name == "literalValue") {
			if (args.length != 1) return mkErr(TYPE_VM_ARITY_MISMATCH, "literalValue expects 1 argument");
			return evalExpr(ctx, args[0], env);
		}
		if (name == "keys") {
			if (args.length != 1) return mkErr(TYPE_VM_ARITY_MISMATCH, "keys expects 1 argument");
			var rRes = evalExpr(ctx, args[0], env);
			var re = errOf(rRes);
			if (re != null) return Err(re);
			var fields = asRecordFields(okOf(rRes, TVNever));
			if (fields == null) return mkErr(TYPE_VM_INVALID_OP, "keys expects a record");
			if (hasExternalPrivateFields(ctx, fields)) {
				return mkErr(PRIVATE_FIELD_VIOLATION, "cannot inspect keys() on external record with private fields");
			}
			var out:Array<TypeVal> = [];
			var i = 0;
			while (i < fields.length) {
				out.push(TVLitStr(fields[i].name));
				i = i + 1;
			}
			return Ok(flattenUnion(out));
		}
		if (name == "members") {
			if (args.length != 1) return mkErr(TYPE_VM_ARITY_MISMATCH, "members expects 1 argument");
			var uRes = evalExpr(ctx, args[0], env);
			var ue = errOf(uRes);
			if (ue != null) return Err(ue);
			var uv = okOf(uRes, TVNever);
			var ms = asUnionMembers(uv);
			if (ms != null) return Ok(TVUnion(ms));
			if (isNever(uv)) return Ok(TVNever);
			return Ok(TVUnion([uv]));
		}
		if (name == "fields") {
			if (args.length != 1) return mkErr(TYPE_VM_ARITY_MISMATCH, "fields expects 1 argument");
			var origin = recordOriginModule(ctx, args[0]);
			var rRes = evalExpr(ctx, args[0], env);
			var re = errOf(rRes);
			if (re != null) return Err(re);
			var fs = asRecordFields(okOf(rRes, TVNever));
			if (fs == null) return mkErr(TYPE_VM_INVALID_OP, "fields expects a record");
			if ((isExternalRecordAccess(ctx, origin) && hasPrivateFields(fs)) || hasExternalPrivateFields(ctx, fs)) {
				return mkErr(PRIVATE_FIELD_VIOLATION, "cannot reflect fields() on external record with private fields");
			}
			return Ok(TVFieldTable(fs));
		}
		if (name == "recordOf") {
			if (args.length < 1) return mkErr(TYPE_VM_ARITY_MISMATCH, "recordOf expects at least 1 argument");
			var a0 = evalExpr(ctx, args[0], env);
			var ae = errOf(a0);
			if (ae != null) return Err(ae);
			var av = okOf(a0, TVNever);
			var ft = asFieldTable(av);
			if (ft != null) {
				if (hasExternalPrivateFields(ctx, ft)) {
					return mkErr(PRIVATE_FIELD_VIOLATION, "cannot recordOf() external record with private fields");
				}
				return Ok(TVRecord(ft));
			}
			var rf = asRecordFields(av);
			if (rf != null) {
				if (hasExternalPrivateFields(ctx, rf)) {
					return mkErr(PRIVATE_FIELD_VIOLATION, "cannot recordOf() external record with private fields");
				}
				return Ok(TVRecord(rf));
			}
			var ks = asKeyList(av);
			if (ks != null) {
				var vt:TypeVal = TVPrim("String");
				if (args.length >= 2) {
					var vr = evalExpr(ctx, args[1], env);
					var _e_vt = errOf(vr);
					if (_e_vt != null) return Err(_e_vt);
					vt = okOf(vr, vt);
				}
				var out:Array<TypeFieldInfo> = [];
				var i = 0;
				while (i < ks.length) {
					out.push({name: ks[i], ty: vt, isPrivate: false, declOrder: i, originModule: ctx.currentModule});
					i = i + 1;
				}
				return Ok(TVRecord(out));
			}
			return mkErr(TYPE_VM_INVALID_OP, "recordOf expects field table or key list");
		}
		if (name == "filterFields") {
			if (args.length != 2) return mkErr(TYPE_VM_ARITY_MISMATCH, "filterFields expects 2 arguments");
			var rRes = evalExpr(ctx, args[0], env);
			var vRes = evalExpr(ctx, args[1], env);
			var _e_rVal = errOf(rRes);
			if (_e_rVal != null) return Err(_e_rVal);
			var rVal = okOf(rRes, TVNever);
			var _e_fVal = errOf(vRes);
			if (_e_fVal != null) return Err(_e_fVal);
			var fVal = okOf(vRes, TVNever);
			var fs = asRecordFields(rVal);
			if (fs == null) return mkErr(TYPE_VM_INVALID_OP, "filterFields expects a record");
			if (hasExternalPrivateFields(ctx, fs)) {
				return mkErr(PRIVATE_FIELD_VIOLATION, "cannot filterFields on external record with private fields");
			}
			var out:Array<TypeFieldInfo> = [];
			var order = 0;
			var i = 0;
			while (i < fs.length) {
				if (valsEqual(fs[i].ty, fVal)) {
					out.push({name: fs[i].name, ty: fs[i].ty, isPrivate: fs[i].isPrivate, declOrder: order, originModule: fs[i].originModule});
					order = order + 1;
				}
				i = i + 1;
			}
			return Ok(TVRecord(out));
		}
		if (name == "renameKeys") {
			if (args.length != 2) return mkErr(TYPE_VM_ARITY_MISMATCH, "renameKeys expects 2 arguments");
			var rRes = evalExpr(ctx, args[0], env);
			var sRes = evalExpr(ctx, args[1], env);
			var _e_rVal = errOf(rRes);
			if (_e_rVal != null) return Err(_e_rVal);
			var rVal = okOf(rRes, TVNever);
			var se = errOf(sRes);
			if (se != null) return Err(se);
			var sv = okOf(sRes, TVNever);
			var style:Null<String> = null;
			var nm = asNamed(sv);
			var ls = asLitStr(sv);
			if (nm != null) {
				style = nm;
			} else if (ls != null) {
				style = ls;
			}
			if (style == null || (style != "CamelCase" && style != "SnakeCase" && style != "PascalCase")) {
				return mkErr(TYPE_VM_INVALID_OP, "renameKeys expects style CamelCase, SnakeCase, or PascalCase, got " + valToString(sv));
			}
			var fs = asRecordFields(rVal);
			if (fs == null) return mkErr(TYPE_VM_INVALID_OP, "renameKeys expects a record");
			if (hasExternalPrivateFields(ctx, fs)) {
				return mkErr(PRIVATE_FIELD_VIOLATION, "cannot renameKeys on external record with private fields");
			}
			var seenNames = new HashMap<String, Bool>();
			var out:Array<TypeFieldInfo> = [];
			var i = 0;
			while (i < fs.length) {
				var newName = convertCase(fs[i].name, style);
				if (seenNames.exists(newName)) {
					return mkErr(TYPE_VM_DUPLICATE_KEY, "renameKeys produced duplicate field name: " + newName);
				}
				seenNames.set(newName, true);
				out.push({name: newName, ty: fs[i].ty, isPrivate: fs[i].isPrivate, declOrder: fs[i].declOrder, originModule: fs[i].originModule});
				i = i + 1;
			}
			return Ok(TVRecord(out));
		}
		if (name == "exclude") {
			if (args.length != 2) return mkErr(TYPE_VM_ARITY_MISMATCH, "exclude expects 2 arguments");
			return evalUnionFilter(ctx, args[0], args[1], env, true);
		}
		if (name == "extract") {
			if (args.length != 2) return mkErr(TYPE_VM_ARITY_MISMATCH, "extract expects 2 arguments");
			return evalUnionFilter(ctx, args[0], args[1], env, false);
		}
		if (name == "extractPrefixed") {
			if (args.length != 3) return mkErr(TYPE_VM_ARITY_MISMATCH, "extractPrefixed expects 3 arguments");
			var strRes = evalExpr(ctx, args[0], env);
			var sepRes = evalExpr(ctx, args[1], env);
			var pfxRes = evalExpr(ctx, args[2], env);
			var e1 = errOf(strRes);
			if (e1 != null) return Err(e1);
			var e2 = errOf(sepRes);
			if (e2 != null) return Err(e2);
			var e3 = errOf(pfxRes);
			if (e3 != null) return Err(e3);
			var strVal = asLitStr(okOf(strRes, TVNever));
			if (strVal == null) return mkErr(TYPE_VM_INVALID_OP, "extractPrefixed arg 1 must be string literal");
			var sepVal = asLitStr(okOf(sepRes, TVNever));
			if (sepVal == null) return mkErr(TYPE_VM_INVALID_OP, "extractPrefixed arg 2 must be string literal");
			var pfxVal = asLitStr(okOf(pfxRes, TVNever));
			if (pfxVal == null) return mkErr(TYPE_VM_INVALID_OP, "extractPrefixed arg 3 must be string literal");
			var segs = splitBySep(strVal, sepVal);
			var keys:Array<String> = [];
			var i = 0;
			while (i < segs.length) {
				var seg = segs[i];
				if (pfxVal.length > 0 && seg.length > pfxVal.length && seg.substr(0, pfxVal.length) == pfxVal) {
					keys.push(seg.substr(pfxVal.length));
				}
				i = i + 1;
			}
			return Ok(TVKeyList(keys));
		}
		if (name == "recordFromKeys") {
			if (args.length != 2) return mkErr(TYPE_VM_ARITY_MISMATCH, "recordFromKeys expects 2 arguments");
			var kRes = evalExpr(ctx, args[0], env);
			var vRes = evalExpr(ctx, args[1], env);
			var ke = errOf(kRes);
			if (ke != null) return Err(ke);
			var kv = okOf(kRes, TVNever);
			var keys:Array<String> = [];
			var kl = asKeyList(kv);
			var ums = asUnionMembers(kv);
			var kstr = asLitStr(kv);
			if (kl != null) {
				keys = kl;
			} else if (ums != null) {
				var mi = 0;
				while (mi < ums.length) {
					var s = asLitStr(ums[mi]);
					if (s == null) {
						return mkErr(TYPE_VM_INVALID_OP, "recordFromKeys union member must be a string literal, got " + valToString(ums[mi]));
					}
					keys.push(s);
					mi = mi + 1;
				}
			} else if (kstr != null) {
				keys.push(kstr);
			} else {
				return mkErr(TYPE_VM_INVALID_OP, "recordFromKeys arg 1 must be key list");
			}
			var valTy:TypeVal = TVPrim("String");
			var _e_valTy = errOf(vRes);
			if (_e_valTy != null) return Err(_e_valTy);
			valTy = okOf(vRes, valTy);
			var mkFields:Array<TypeFieldInfo> = [];
			var i = 0;
			while (i < keys.length) {
				mkFields.push({name: keys[i], ty: valTy, isPrivate: false, declOrder: i, originModule: ctx.currentModule});
				i = i + 1;
			}
			return Ok(TVRecord(mkFields));
		}

		if (name == "map") {
			return evalMapCall(ctx, args, env);
		}

		return mkErr(TYPE_VM_UNKNOWN_SYMBOL, "unknown type-level primitive: " + name);
	}

	static function restoreEnvBinding(env:HashMap<String, TypeVal>, key:String, had:Bool, prev:Null<TypeVal>):Void {
		if (had && prev != null) {
			env.set(key, prev);
		} else {
			env.remove(key);
		}
	}

	static function unwrapFieldDescBody(bodyTy:TypeExpr):TypeExpr {
		return switch (bodyTy) {
			case TyPlus(left, right, _):
				switch (left) {
					case TyNamed(path, args, _) if (args.length == 0 && path.join(".") == "FieldDesc"): right;
					case _: bodyTy;
				}
			case _: bodyTy;
		};
	}

	static function extractFieldDesc(v:TypeVal):Null<{name:String, ty:TypeVal}> {
		var fs = asRecordFields(v);
		if (fs == null) return null;
		var nameVal:Null<String> = null;
		var tyVal:Null<TypeVal> = null;
		var i = 0;
		while (i < fs.length) {
			if (fs[i].name == "name") nameVal = asLitStr(fs[i].ty);
			if (fs[i].name == "ty") tyVal = fs[i].ty;
			i = i + 1;
		}
		if (nameVal != null && tyVal != null) return {name: nameVal, ty: tyVal};
		return null;
	}

	static function evalMapCall(ctx:TypeVmContext, args:Array<TypeExpr>, env:HashMap<String, TypeVal>):Result<TypeVal, TypeVmError> {
		if (args.length != 2) return mkErr(TYPE_VM_ARITY_MISMATCH, "map expects 2 arguments");
		var rRes = evalExpr(ctx, args[0], env);
		var re = errOf(rRes);
		if (re != null) return Err(re);
		var recvVal = okOf(rRes, TVNever);
		var paramName:Null<String> = null;
		var bodyTy:Null<TypeExpr> = null;
		switch (args[1]) {
			case TyFn(params, ret, _, _):
				if (params.length != 1) return mkErr(TYPE_VM_ARITY_MISMATCH, "map callback expects 1 parameter");
				switch (params[0]) {
					case TyNamed(pPath, pArgs, _) if (pArgs.length == 0):
						paramName = pPath.join(".");
						bodyTy = ret;
					case _:
						return mkErr(TYPE_VM_INVALID_OP, "map callback parameter must be a simple identifier");
				}
			case _:
				return mkErr(TYPE_VM_INVALID_OP, "map second argument must be a function expression");
		}
		if (paramName == null || bodyTy == null) {
			return mkErr(TYPE_VM_INVALID_OP, "map callback is invalid");
		}
		var evalBody = unwrapFieldDescBody(bodyTy);
		var fs = asFieldTable(recvVal);
		if (fs == null) fs = asRecordFields(recvVal);
		if (fs != null) {
			if (hasExternalPrivateFields(ctx, fs)) {
				return mkErr(PRIVATE_FIELD_VIOLATION, "cannot map() on external record with private fields");
			}
			var kSelf = paramName;
			var kName = paramName + ".name";
			var kTy = paramName + ".ty";
			var kPriv = paramName + ".isPrivate";
			var hadSelf = env.exists(kSelf);
			var prevSelf = env.get(kSelf);
			var hadName = env.exists(kName);
			var prevName = env.get(kName);
			var hadTy = env.exists(kTy);
			var prevTy = env.get(kTy);
			var hadPriv = env.exists(kPriv);
			var prevPriv = env.get(kPriv);
			var outFields:Array<TypeFieldInfo> = [];
			var outVals:Array<TypeVal> = [];
			var allFieldDescs = true;
			var fi = 0;
			while (fi < fs.length) {
				var f = fs[fi];
				var fDesc = TVRecord([
					{name: "name", ty: TVLitStr(f.name), isPrivate: false, declOrder: 0, originModule: f.originModule},
					{name: "ty", ty: f.ty, isPrivate: false, declOrder: 1, originModule: f.originModule}
				]);
				env.set(kSelf, fDesc);
				env.set(kName, TVLitStr(f.name));
				env.set(kTy, f.ty);
				env.set(kPriv, TVLitBool(f.isPrivate));
				var mvRes = evalExpr(ctx, evalBody, env);
				var me = errOf(mvRes);
				if (me != null) {
					restoreEnvBinding(env, kSelf, hadSelf, prevSelf);
					restoreEnvBinding(env, kName, hadName, prevName);
					restoreEnvBinding(env, kTy, hadTy, prevTy);
					restoreEnvBinding(env, kPriv, hadPriv, prevPriv);
					return Err(me);
				}
				var mv = okOf(mvRes, TVNever);
				outVals.push(mv);
				var fd = extractFieldDesc(mv);
				if (fd != null) {
					outFields.push({name: fd.name, ty: fd.ty, isPrivate: f.isPrivate, declOrder: fi, originModule: f.originModule});
				} else {
					allFieldDescs = false;
				}
				fi = fi + 1;
			}
			restoreEnvBinding(env, kSelf, hadSelf, prevSelf);
			restoreEnvBinding(env, kName, hadName, prevName);
			restoreEnvBinding(env, kTy, hadTy, prevTy);
			restoreEnvBinding(env, kPriv, hadPriv, prevPriv);
			if (allFieldDescs) return Ok(TVFieldTable(outFields));
			return Ok(flattenUnion(outVals));
		}
		var ks = asKeyList(recvVal);
		if (ks != null) {
			var hadK = env.exists(paramName);
			var prevK = env.get(paramName);
			var outFields:Array<TypeFieldInfo> = [];
			var outKeys:Array<String> = [];
			var outVals:Array<TypeVal> = [];
			var allFieldDescs = true;
			var allStrings = true;
			var ki = 0;
			while (ki < ks.length) {
				env.set(paramName, TVLitStr(ks[ki]));
				var mvRes = evalExpr(ctx, evalBody, env);
				var me = errOf(mvRes);
				if (me != null) {
					restoreEnvBinding(env, paramName, hadK, prevK);
					return Err(me);
				}
				var mv = okOf(mvRes, TVNever);
				outVals.push(mv);
				var fd = extractFieldDesc(mv);
				if (fd != null) {
					outFields.push({name: fd.name, ty: fd.ty, isPrivate: false, declOrder: ki, originModule: ctx.currentModule});
				} else {
					allFieldDescs = false;
				}
				var ms = asLitStr(mv);
				if (ms != null) {
					outKeys.push(ms);
				} else {
					allStrings = false;
				}
				ki = ki + 1;
			}
			restoreEnvBinding(env, paramName, hadK, prevK);
			if (allFieldDescs && outFields.length > 0) return Ok(TVFieldTable(outFields));
			if (allStrings) return Ok(TVKeyList(outKeys));
			return Ok(flattenUnion(outVals));
		}
		var ums = asUnionMembers(recvVal);
		if (ums != null) {
			var hadU = env.exists(paramName);
			var prevU = env.get(paramName);
			var outFields:Array<TypeFieldInfo> = [];
			var outVals:Array<TypeVal> = [];
			var allFieldDescs = true;
			var ui = 0;
			while (ui < ums.length) {
				env.set(paramName, ums[ui]);
				var mvRes = evalExpr(ctx, evalBody, env);
				var me = errOf(mvRes);
				if (me != null) {
					restoreEnvBinding(env, paramName, hadU, prevU);
					return Err(me);
				}
				var mv = okOf(mvRes, TVNever);
				outVals.push(mv);
				var fd = extractFieldDesc(mv);
				if (fd != null) {
					outFields.push({name: fd.name, ty: fd.ty, isPrivate: false, declOrder: ui, originModule: ctx.currentModule});
				} else {
					allFieldDescs = false;
				}
				ui = ui + 1;
			}
			restoreEnvBinding(env, paramName, hadU, prevU);
			if (allFieldDescs && outFields.length > 0) return Ok(TVFieldTable(outFields));
			return Ok(flattenUnion(outVals));
		}
		return mkErr(TYPE_VM_INVALID_OP, "map expects a field table, record, key list, or union, got " + valToString(recvVal));
	}

	static function unionMembersList(v:TypeVal):Array<TypeVal> {
		return switch (v) {
			case TVUnion(ms): ms;
			case TVNever: [];
			case TVPrim(_) | TVNamed(_) | TVLitStr(_) | TVLitInt(_) | TVLitBool(_) | TVRecord(_) | TVKeyList(_) | TVFieldTable(_) | TVTuple(_) | TVFn(_, _, _) | TVDyn(_): [v];
		};
	}

	static function evalUnionFilter(
		ctx:TypeVmContext,
		uExpr:TypeExpr,
		vExpr:TypeExpr,
		env:HashMap<String, TypeVal>,
		isExclude:Bool
	):Result<TypeVal, TypeVmError> {
		var uRes = evalExpr(ctx, uExpr, env);
		var vRes = evalExpr(ctx, vExpr, env);
		var uVal:TypeVal = TVNever;
		var vVal:TypeVal = TVNever;
		var _e_uVal = errOf(uRes);
		if (_e_uVal != null) return Err(_e_uVal);
		uVal = okOf(uRes, uVal);
		var _e_vVal = errOf(vRes);
		if (_e_vVal != null) return Err(_e_vVal);
		vVal = okOf(vRes, vVal);
		var targetSet = new HashMap<String, Bool>();
		var tms = unionMembersList(vVal);
		var ti = 0;
		while (ti < tms.length) {
			targetSet.set(valToKey(tms[ti]), true);
			ti = ti + 1;
		}
		var ums = unionMembersList(uVal);
		var out:Array<TypeVal> = [];
		var ui = 0;
		while (ui < ums.length) {
			var k = valToKey(ums[ui]);
			var matched = targetSet.exists(k);
			if (isExclude ? !matched : matched) {
				out.push(ums[ui]);
			}
			ui = ui + 1;
		}
		return Ok(flattenUnion(out));
	}

	static function preBakeMemoPut(ctx:TypeVmContext, key:String, tier:PreBakeTier):Null<TypeVmError> {
		var keyErr = checkKeyLength(ctx, key);
		if (keyErr != null) return keyErr;
		if (!ctx.preBakeMemo.exists(key)) {
			if (ctx.preBakeMemoCount >= ctx.cfg.maxCacheEntries) {
				return {
					code: TYPE_VM_CACHE_EXCEEDED,
					message: "type VM preBake cache exceeded maxCacheEntries " + ctx.cfg.maxCacheEntries
				};
			}
			ctx.preBakeMemoCount = ctx.preBakeMemoCount + 1;
		}
		ctx.preBakeMemo.set(key, tier);
		return null;
	}

	static function preBakeRecord(val:TypeVal, fields:Array<TypeFieldInfo>, modName:String, ctx:Null<TypeVmContext>):PreBakeTier {
		if (ctx != null && ((modName != ctx.visibilityContext && hasPrivateFields(fields)) || hasExternalPrivateFields(ctx, fields))) {
			return PBRejected(PRIVATE_FIELD_VIOLATION, "cannot pre-bake external record with private fields");
		}
		// Recursively pre-bake nested field types so DAG diamonds memoize linearly.
		var i = 0;
		while (i < fields.length) {
			var fTier = preBake(fields[i].ty, modName, ctx);
			switch (fTier) {
				case PBRejected(code, msg):
					return PBRejected(code, msg);
				case PBNative | PBSynthesized(_):
					noop();
			}
			i = i + 1;
		}
		var visTag = ctx == null ? modName : ctx.visibilityContext;
		var entries:Array<{name:String, typeKey:String}> = [];
		var ei = 0;
		while (ei < fields.length) {
			entries.push({name: fields[ei].name, typeKey: valToKey(fields[ei].ty)});
			ei = ei + 1;
		}
		return PBSynthesized(canonicalSynRecordName(entries, hasPrivateFields(fields), visTag));
	}

	static function preBakeUnion(val:TypeVal, members:Array<TypeVal>, modName:String, ctx:Null<TypeVmContext>):PreBakeTier {
		var allLit = true;
		var i = 0;
		while (i < members.length) {
			switch (members[i]) {
				case TVLitStr(_) | TVLitInt(_) | TVLitBool(_):
					noop();
				case TVFieldTable(_) | TVKeyList(_):
					return PBRejected(TYPE_VM_FIELD_TABLE_ESCAPE, "compile-time fields(R) or key list cannot escape into union");
				case TVPrim(_) | TVNamed(_) | TVNever | TVRecord(_) | TVUnion(_) | TVTuple(_) | TVFn(_, _, _) | TVDyn(_):
					allLit = false;
					var mTier = preBake(members[i], modName, ctx);
					switch (mTier) {
						case PBRejected(code, msg):
							return PBRejected(code, msg);
						case PBNative | PBSynthesized(_):
							noop();
					}
					noop();
			}
			i = i + 1;
		}
		if (allLit) {
			var canonU = valToKey(val);
			return PBSynthesized("SynEnum_" + sha256Hex16(canonU));
		}
		return PBRejected(PREBAKE_REJECTED, "non-literal union cannot be pre-baked as SynEnum");
	}

	/**
	 * 3-Tier Pre-Bake Gate with DAG memoization:
	 * - Tier 1 (PBNative): primitives, nominal records/types.
	 * - Tier 2 (PBSynthesized): canonical structural records -> SynRecord_<16-hex>, literal unions -> SynEnum_<16-hex>.
	 * - Tier 3 (PBRejected): private leaks, direct cycles, open rows, escaping meta tables.
	 */
	public static function prebakeType(val:TypeVal, modName:String, ctx:Null<TypeVmContext>):PreBakeTier {
		return preBake(val, modName, ctx);
	}

	public static function preBake(val:TypeVal, modName:String, ctx:Null<TypeVmContext>):PreBakeTier {
		var memoKey = "";
		if (ctx != null) {
			if (!consumeFuel(ctx, 1)) {
				return PBRejected(TYPE_VM_FUEL_EXCEEDED, "type VM fuel exhausted in preBake");
			}
			if (ctx.depth >= ctx.cfg.maxRecursionDepth) {
				return PBRejected(TYPE_VM_DEPTH_EXCEEDED, "type VM recursion depth exceeded in preBake");
			}
			memoKey = lp(modName) + "|" + lp(ctx.visibilityContext) + "|" + lp(valToKey(val)) + "|" + lp(valPrivacyKey(val));
			var keyErr = checkKeyLength(ctx, memoKey);
			if (keyErr != null) {
				return PBRejected(keyErr.code, keyErr.message);
			}
			if (ctx.preBakeMemo.exists(memoKey)) {
				var cached = ctx.preBakeMemo.get(memoKey);
				if (cached != null) {
					ctx.preBakeHits = ctx.preBakeHits + 1;
					return cached;
				}
			}
			ctx.depth = ctx.depth + 1;
		}
		var out:PreBakeTier = PBNative;
		switch (val) {
			case TVPrim(_) | TVNamed(_) | TVLitStr(_) | TVLitInt(_) | TVLitBool(_) | TVNever:
				out = PBNative;
				noop();
			case TVRecord(fields):
				out = preBakeRecord(val, fields, modName, ctx);
				noop();
			case TVUnion(members):
				out = preBakeUnion(val, members, modName, ctx);
				noop();
			case TVTuple(items):
				var ti = 0;
				while (ti < items.length) {
					var tTier = preBake(items[ti], modName, ctx);
					switch (tTier) {
						case PBRejected(code, msg):
							out = PBRejected(code, msg);
							ti = items.length;
						case PBNative | PBSynthesized(_):
							ti = ti + 1;
					}
				}
				noop();
			case TVFn(params, ret, _):
				var rejected = false;
				var pi = 0;
				while (pi < params.length && !rejected) {
					var pTier = preBake(params[pi], modName, ctx);
					switch (pTier) {
						case PBRejected(code, msg):
							out = PBRejected(code, msg);
							rejected = true;
						case PBNative | PBSynthesized(_):
							pi = pi + 1;
					}
				}
				if (!rejected) {
					var rTier = preBake(ret, modName, ctx);
					switch (rTier) {
						case PBRejected(code, msg):
							out = PBRejected(code, msg);
						case PBNative | PBSynthesized(_):
							noop();
					}
				}
				noop();
			case TVDyn(iface):
				var dTier = preBake(iface, modName, ctx);
				switch (dTier) {
					case PBRejected(code, msg):
						out = PBRejected(code, msg);
					case PBNative | PBSynthesized(_):
						noop();
				}
				noop();
			case TVKeyList(_) | TVFieldTable(_):
				out = PBRejected(TYPE_VM_FIELD_TABLE_ESCAPE, "compile-time fields(R) or key list cannot be pre-baked or escape to runtime");
				noop();
		}
		if (ctx != null) {
			ctx.depth = ctx.depth - 1;
			var putErr = preBakeMemoPut(ctx, memoKey, out);
			if (putErr != null) {
				return PBRejected(putErr.code, putErr.message);
			}
		}
		return out;
	}

	static function cycleFqName(mod:String, name:String):String {
		if (mod != null && mod.length > 0) {
			return mod + "." + name;
		}
		return name;
	}

	static function isIndirectContainer(nm:String):Bool {
		return nm == "Array" || nm == "Option" || nm == "Map" || nm == "Set"
			|| nm == "MutArray" || nm == "MutMap" || nm == "Result";
	}

	static function isNameRemoved(name:String, removed:Array<String>):Bool {
		var i = 0;
		while (i < removed.length) {
			if (removed[i] == name) return true;
			i = i + 1;
		}
		return false;
	}

	static function resolveCycleTarget(
		curMod:String,
		nm:String,
		byName:HashMap<String, {mod:String, decl:RecordDecl}>
	):String {
		if (byName.exists(nm)) return nm;
		var fq = cycleFqName(curMod, nm);
		if (byName.exists(fq)) return fq;
		return nm;
	}

	/**
	 * Detects direct record -> record value cycles, including parameterized/generic records
	 * (Tier-3 PREBAKE_DIRECT_CYCLE). Module-qualified keys prevent cross-module name collisions.
	 * TyperRecords.checkRecordCycles handles whole-program compile-time checking; this entry
	 * point serves TypeVm evaluation and single-/multi-module tests.
	 */
	public static function checkRecordCycles(
		records:Array<{mod:String, decl:RecordDecl}>,
		?ctx:TypeVmContext
	):Result<Bool, TypeVmError> {
		var byName = new HashMap<String, {mod:String, decl:RecordDecl}>();
		var keys:Array<String> = [];
		var i = 0;
		while (i < records.length) {
			var entry = records[i];
			var fq = cycleFqName(entry.mod, entry.decl.name);
			byName.set(fq, entry);
			keys.push(fq);
			i = i + 1;
		}
		var state = new HashMap<String, Int>(); // 0=unvisited, 1=visiting, 2=done
		var j = 0;
		while (j < keys.length) {
			var cycRes = dfsRecordCycle(keys[j], byName, ctx, state);
			var ce = errOf(cycRes);
			if (ce != null) return Err(ce);
			j = j + 1;
		}
		return Ok(true);
	}

	static function collectDirectRecordFields(
		curMod:String,
		fields:Array<FieldDecl>,
		byName:HashMap<String, {mod:String, decl:RecordDecl}>,
		ctx:Null<TypeVmContext>,
		out:Array<String>
	):Result<Bool, TypeVmError> {
		var i = 0;
		while (i < fields.length) {
			var r = collectDirectRecordRefs(curMod, fields[i].ty, byName, ctx, out);
			var re = errOf(r);
			if (re != null) return Err(re);
			i = i + 1;
		}
		return Ok(true);
	}

	static function collectDirectRecordExprs(
		curMod:String,
		items:Array<TypeExpr>,
		byName:HashMap<String, {mod:String, decl:RecordDecl}>,
		ctx:Null<TypeVmContext>,
		out:Array<String>
	):Result<Bool, TypeVmError> {
		var i = 0;
		while (i < items.length) {
			var r = collectDirectRecordRefs(curMod, items[i], byName, ctx, out);
			var re = errOf(r);
			if (re != null) return Err(re);
			i = i + 1;
		}
		return Ok(true);
	}

	static function collectDirectRecordRefsFromVal(
		curMod:String,
		val:TypeVal,
		byName:HashMap<String, {mod:String, decl:RecordDecl}>,
		out:Array<String>
	):Void {
		switch (val) {
			case TVRecord(fs):
				var i = 0;
				while (i < fs.length) {
					collectDirectRecordRefsFromVal(curMod, fs[i].ty, byName, out);
					i = i + 1;
				}
				noop();
			case TVNamed(nm):
				var resolved = resolveCycleTarget(curMod, nm, byName);
				out.push(resolved);
				noop();
			case TVUnion(members):
				var i = 0;
				while (i < members.length) {
					collectDirectRecordRefsFromVal(curMod, members[i], byName, out);
					i = i + 1;
				}
				noop();
			case TVTuple(items):
				var i = 0;
				while (i < items.length) {
					collectDirectRecordRefsFromVal(curMod, items[i], byName, out);
					i = i + 1;
				}
				noop();
			case TVFn(params, ret, _):
				var i = 0;
				while (i < params.length) {
					collectDirectRecordRefsFromVal(curMod, params[i], byName, out);
					i = i + 1;
				}
				collectDirectRecordRefsFromVal(curMod, ret, byName, out);
				noop();
			case TVDyn(iface):
				collectDirectRecordRefsFromVal(curMod, iface, byName, out);
				noop();
			case TVPrim(_) | TVLitStr(_) | TVLitInt(_) | TVLitBool(_) | TVNever | TVKeyList(_) | TVFieldTable(_):
				noop();
		}
	}

	static function collectDirectRecordRefs(
		curMod:String,
		ty:TypeExpr,
		byName:HashMap<String, {mod:String, decl:RecordDecl}>,
		ctx:Null<TypeVmContext>,
		out:Array<String>
	):Result<Bool, TypeVmError> {
		switch (ty) {
			case TyNamed(path, args, _):
				var nm = path.join(".");
				var resolved = resolveCycleTarget(curMod, nm, byName);
				out.push(resolved);
				// Only indirect containers (Array, Option, Map, Set, MutArray, MutMap, Result)
				// break direct value-type cycles. Do not short-circuit on !byName.exists(nm)
				// so generic aliases wrapping a cycle are still scanned.
				if (!isIndirectContainer(nm)) {
					return collectDirectRecordExprs(curMod, args, byName, ctx, out);
				}
				return Ok(true);
			case TyRecord(fields, _):
				return collectDirectRecordFields(curMod, fields, byName, ctx, out);
			case TyUnion(l, r, _):
				var lr = collectDirectRecordRefs(curMod, l, byName, ctx, out);
				var le = errOf(lr);
				if (le != null) return Err(le);
				return collectDirectRecordRefs(curMod, r, byName, ctx, out);
			case TyPlus(l, r, _):
				var lr = collectDirectRecordRefs(curMod, l, byName, ctx, out);
				var le = errOf(lr);
				if (le != null) return Err(le);
				return collectDirectRecordRefs(curMod, r, byName, ctx, out);
			case TyMinus(l, removed, _):
				switch (l) {
					case TyRecord(fields, _):
						var fi = 0;
						while (fi < fields.length) {
							if (!isNameRemoved(fields[fi].name, removed)) {
								var fr = collectDirectRecordRefs(curMod, fields[fi].ty, byName, ctx, out);
								var fe = errOf(fr);
								if (fe != null) return Err(fe);
							}
							fi = fi + 1;
						}
						return Ok(true);
					case TyNamed(path, _, _):
						var targetKey = resolveCycleTarget(curMod, path.join("."), byName);
						if (byName.exists(targetKey)) {
							var entry = byName.get(targetKey);
							if (entry != null) {
								var fi = 0;
								while (fi < entry.decl.fields.length) {
									var f = entry.decl.fields[fi];
									if (!isNameRemoved(f.name, removed)) {
										var fr = collectDirectRecordRefs(entry.mod, f.ty, byName, ctx, out);
										var fe = errOf(fr);
										if (fe != null) return Err(fe);
									}
									fi = fi + 1;
								}
							}
							return Ok(true);
						} else {
							return collectDirectRecordRefs(curMod, l, byName, ctx, out);
						}
					case TyUnion(_, _, _) | TyPlus(_, _, _) | TyMinus(_, _, _) | TyTuple(_, _) | TyArrayLit(_, _) | TyInout(_, _) | TyFn(_, _, _, _) | TyDyn(_, _) | TyLiteral(_, _) | TyCall(_, _, _) | TyMatch(_, _, _) | TyIf(_, _, _, _) | TySelf(_) | TyUnit(_):
						return collectDirectRecordRefs(curMod, l, byName, ctx, out);
				}
			case TyTuple(items, _):
				return collectDirectRecordExprs(curMod, items, byName, ctx, out);
			case TyArrayLit(items, _):
				return collectDirectRecordExprs(curMod, items, byName, ctx, out);
			case TyInout(inner, _):
				return collectDirectRecordRefs(curMod, inner, byName, ctx, out);
			case TyCall(_, args, _):
				if (ctx != null) {
					var evalRes = evalExpr(ctx, ty, new HashMap<String, TypeVal>());
					switch (evalRes) {
						case Ok(v):
							collectDirectRecordRefsFromVal(curMod, v, byName, out);
							return Ok(true);
						case Err(e):
							if (e.code == TYPE_VM_DEPTH_EXCEEDED) {
								return collectDirectRecordExprs(curMod, args, byName, ctx, out);
							}
							return Err(e);
					}
				}
				return collectDirectRecordExprs(curMod, args, byName, ctx, out);
			case TyMatch(scrutinee, arms, _):
				var sr = collectDirectRecordRefs(curMod, scrutinee, byName, ctx, out);
				var se = errOf(sr);
				if (se != null) return Err(se);
				var ai = 0;
				while (ai < arms.length) {
					var ar = collectDirectRecordRefs(curMod, arms[ai].body, byName, ctx, out);
					var ae = errOf(ar);
					if (ae != null) return Err(ae);
					ai = ai + 1;
				}
				return Ok(true);
			case TyIf(_, thenTy, elseTy, _):
				var tr = collectDirectRecordRefs(curMod, thenTy, byName, ctx, out);
				var te = errOf(tr);
				if (te != null) return Err(te);
				if (elseTy != null) {
					return collectDirectRecordRefs(curMod, elseTy, byName, ctx, out);
				}
				return Ok(true);
			case TyFn(_, _, _, _) | TyDyn(_, _) | TyLiteral(_, _) | TySelf(_) | TyUnit(_):
				return Ok(true);
		}
	}

	static function dfsRecordCycle(
		fqName:String,
		byName:HashMap<String, {mod:String, decl:RecordDecl}>,
		ctx:Null<TypeVmContext>,
		state:HashMap<String, Int>
	):Result<Bool, TypeVmError> {
		var st = state.exists(fqName) ? state.get(fqName) : 0;
		if (st == 1) {
			return Err({code: PREBAKE_DIRECT_CYCLE, message: "direct record cycle detected involving " + fqName});
		}
		if (st == 2) return Ok(true);
		if (!byName.exists(fqName)) return Ok(true);
		state.set(fqName, 1);
		var entry = byName.get(fqName);
		if (entry != null) {
			var i = 0;
			while (i < entry.decl.fields.length) {
				var refs:Array<String> = [];
				var cr = collectDirectRecordRefs(entry.mod, entry.decl.fields[i].ty, byName, ctx, refs);
				var ce = errOf(cr);
				if (ce != null) return Err(ce);
				var ri = 0;
				while (ri < refs.length) {
					var target = refs[ri];
					if (byName.exists(target)) {
						var dr = dfsRecordCycle(target, byName, ctx, state);
						var de = errOf(dr);
						if (de != null) return Err(de);
					}
					ri = ri + 1;
				}
				i = i + 1;
			}
		}
		state.set(fqName, 2);
		return Ok(true);
	}
}
