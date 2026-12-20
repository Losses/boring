package beep;

import haxe.crypto.Sha256;
import haxe.io.Bytes;
import std.HashMap;
import std.Result;
import beep.Ast.FieldDecl;
import beep.Ast.GenericParam;
import beep.Ast.ModuleDecl;
import beep.Ast.RecordDecl;
import beep.Ast.TopDecl;
import beep.Ast.TypeAliasDecl;
import beep.Ast.TypeExpr;
import beep.Ast.TypeMatchArm;
import beep.Ast.Visibility;
import beep.BirWriter;
import beep.Vm;

typedef TypeVmConfig = {
	maxRecursionDepth:Int,
	maxFuel:Int
}

typedef TypeFieldInfo = {
	name:String,
	ty:TypeVal,
	isPrivate:Bool,
	declOrder:Int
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
}

enum TypeVmErrorCode {
	TYPE_VM_DEPTH_EXCEEDED;
	TYPE_VM_FUEL_EXCEEDED;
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
	currentModule:String,
	memo:HashMap<String, TypeVal>,
	fuelLeft:Int,
	depth:Int
}

/**
 * Pure Boring bootstrapped type-level VM for Beep 1.0.
 * Zero std.StringBuf, zero Int/String switch, zero default: on enum switches,
 * zero V08 loop closures, zero throw/try/catch/unwrap/expect, zero sys.* / Sys.*.
 */
class TypeVm {
	static function noop():Void {}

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
			case TVPrim(_) | TVNamed(_) | TVLitStr(_) | TVLitInt(_) | TVLitBool(_) | TVNever | TVUnion(_) | TVKeyList(_) | TVFieldTable(_): null;
		};
	}

	static function asUnionMembers(v:TypeVal):Null<Array<TypeVal>> {
		return switch (v) {
			case TVUnion(ms): ms;
			case TVPrim(_) | TVNamed(_) | TVLitStr(_) | TVLitInt(_) | TVLitBool(_) | TVNever | TVRecord(_) | TVKeyList(_) | TVFieldTable(_): null;
		};
	}

	static function asLitStr(v:TypeVal):Null<String> {
		return switch (v) {
			case TVLitStr(s): s;
			case TVPrim(_) | TVNamed(_) | TVLitInt(_) | TVLitBool(_) | TVNever | TVRecord(_) | TVUnion(_) | TVKeyList(_) | TVFieldTable(_): null;
		};
	}

	static function asLitInt(v:TypeVal):Null<Int> {
		return switch (v) {
			case TVLitInt(n): n;
			case TVPrim(_) | TVNamed(_) | TVLitStr(_) | TVLitBool(_) | TVNever | TVRecord(_) | TVUnion(_) | TVKeyList(_) | TVFieldTable(_): null;
		};
	}

	static function asKeyList(v:TypeVal):Null<Array<String>> {
		return switch (v) {
			case TVKeyList(ks): ks;
			case TVPrim(_) | TVNamed(_) | TVLitStr(_) | TVLitInt(_) | TVLitBool(_) | TVNever | TVRecord(_) | TVUnion(_) | TVFieldTable(_): null;
		};
	}

	static function isNever(v:TypeVal):Bool {
		return switch (v) {
			case TVNever: true;
			case TVPrim(_) | TVNamed(_) | TVLitStr(_) | TVLitInt(_) | TVLitBool(_) | TVRecord(_) | TVUnion(_) | TVKeyList(_) | TVFieldTable(_): false;
		};
	}

	public static function defaultConfig():TypeVmConfig {
		return {
			maxRecursionDepth: 64,
			maxFuel: 100000
		};
	}

	public static function errorCodeName(c:TypeVmErrorCode):String {
		return switch (c) {
			case TYPE_VM_DEPTH_EXCEEDED: "TYPE_VM_DEPTH_EXCEEDED";
			case TYPE_VM_FUEL_EXCEEDED: "TYPE_VM_FUEL_EXCEEDED";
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
		var modName = mod.name == null ? "<anon>" : mod.name.join(".");
		var ctx:TypeVmContext = {
			cfg: eff,
			aliases: new HashMap<String, TypeAliasDecl>(),
			records: new HashMap<String, RecordDecl>(),
			aliasModule: new HashMap<String, String>(),
			recordModule: new HashMap<String, String>(),
			currentModule: modName,
			memo: new HashMap<String, TypeVal>(),
			fuelLeft: eff.maxFuel,
			depth: 0
		};
		registerModule(ctx, mod, modName);
		return ctx;
	}

	public static function registerModule(ctx:TypeVmContext, mod:ModuleDecl, modName:String):Void {
		var i = 0;
		while (i < mod.decls.length) {
			var d = mod.decls[i];
			switch (d) {
				case DTypeAlias(a):
					ctx.aliases.set(a.name, a);
					ctx.aliasModule.set(a.name, modName);
					noop();
				case DRecord(r):
					ctx.records.set(r.name, r);
					ctx.recordModule.set(r.name, modName);
					noop();
				case DFn(_) | DEnum(_) | DInterface(_) | DImpl(_) | DConst(_) | DIsland(_) | DGraph(_) | DExtern(_) | DHostClass(_) | DHost(_) | DFrom(_) | DBudget(_) | DDomain(_) | DSlot(_) | DAdapter(_) | DPlugin(_) | DLoad(_) | DProject(_) | DLet(_):
				noop();
			}
			i = i + 1;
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
			parts.push(f.name + ":" + valToKey(f.ty));
			i = i + 1;
		}
		return parts.join(",");
	}

	static function unionToKey(members:Array<TypeVal>):String {
		var parts:Array<String> = [];
		var i = 0;
		while (i < members.length) {
			parts.push(valToKey(members[i]));
			i = i + 1;
		}
		return parts.join("|");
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

	public static function valToKey(v:TypeVal):String {
		return switch (v) {
			case TVPrim(name): "P:" + name;
			case TVNamed(name): "N:" + name;
			case TVLitStr(s): 'S:"' + s + '"';
			case TVLitInt(n): "I:" + n;
			case TVLitBool(b): b ? "B:true" : "B:false";
			case TVNever: "NEVER";
			case TVRecord(fields): "R{" + fieldsToKey(fields) + "}";
			case TVUnion(members): "U(" + unionToKey(members) + ")";
			case TVKeyList(keys): "K[" + keys.join(",") + "]";
			case TVFieldTable(fields): "FT{" + fieldsToKey(fields) + "}";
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
				return raw.substr(1, raw.length - 2);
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
				case TVPrim(_) | TVNamed(_) | TVLitStr(_) | TVLitInt(_) | TVLitBool(_) | TVRecord(_) | TVKeyList(_) | TVFieldTable(_):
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
			case TyUnion(_, _, _) | TyPlus(_, _, _) | TyMinus(_, _, _) | TyCall(_, _, _) | TyMatch(_, _, _) | TyFn(_, _, _, _) | TyTuple(_, _) | TyDyn(_, _) | TyLiteral(_, _) | TyInout(_, _) | TyArrayLit(_, _) | TySelf(_) | TyUnit(_):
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
			case TyNamed(_, _, _) | TyTuple(_, _) | TyDyn(_, _) | TyRecord(_, _) | TyUnion(_, _, _) | TyPlus(_, _, _) | TyMinus(_, _, _) | TyLiteral(_, _) | TyInout(_, _) | TyCall(_, _, _) | TyArrayLit(_, _) | TyMatch(_, _, _) | TySelf(_) | TyUnit(_):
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
		var env = new HashMap<String, TypeVal>();
		var fields:Array<TypeFieldInfo> = [];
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
			if (err != null) return Err(err);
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
				declOrder: f.declOrder
			});
			i = i + 1;
		}
		return Ok(TVRecord(fields));
	}

	public static function evalAlias(ctx:TypeVmContext, name:String, args:Array<TypeVal>):Result<TypeVal, TypeVmError> {
		if (!consumeFuel(ctx, 1)) return mkErr(TYPE_VM_FUEL_EXCEEDED, "fuel exceeded evaluating alias " + name);
		if (ctx.depth >= ctx.cfg.maxRecursionDepth) {
			return mkErr(TYPE_VM_DEPTH_EXCEEDED, "max recursion depth exceeded evaluating alias " + name);
		}
		if (!ctx.aliases.exists(name)) {
			return mkErr(TYPE_VM_UNKNOWN_SYMBOL, "unknown type alias: " + name);
		}
		var argKeys:Array<String> = [];
		var ai = 0;
		while (ai < args.length) {
			argKeys.push(valToKey(args[ai]));
			ai = ai + 1;
		}
		var memoKey = name + "(" + argKeys.join(",") + ")@" + ctx.currentModule;
		if (ctx.memo.exists(memoKey)) {
			var cached = ctx.memo.get(memoKey);
			if (cached != null) return Ok(cached);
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
		ctx.depth = ctx.depth + 1;
		var prevMod = ctx.currentModule;
		var aliasMod = ctx.aliasModule.exists(name) ? ctx.aliasModule.get(name) : null;
		// Evaluate alias body in its defining module only if non-external
		var outRes = evalExpr(ctx, decl.target, localEnv);
		ctx.depth = ctx.depth - 1;
		ctx.currentModule = prevMod;
		var outErr = errOf(outRes);
		if (outErr != null) return Err(outErr);
		var outVal = okOf(outRes, TVNever);
		ctx.memo.set(memoKey, outVal);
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
			out.push({name: f.name, ty: fty, isPrivate: isPriv, declOrder: f.declOrder});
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
		return evalRecordMinus(okOf(lRes, TVNever), keys, isExternalRecordAccess(ctx, lOrig));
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
		var parts:Array<String> = [];
		var i = 0;
		while (i < items.length) {
			var ir = evalExpr(ctx, items[i], env);
			var ie = errOf(ir);
			if (ie != null) return Err(ie);
			parts.push(valToString(okOf(ir, TVNever)));
			i = i + 1;
		}
		return Ok(TVNamed("(" + parts.join(", ") + ")"));
	}

	static function evalDynExpr(ctx:TypeVmContext, iface:TypeExpr, env:HashMap<String, TypeVal>):Result<TypeVal, TypeVmError> {
		var ir = evalExpr(ctx, iface, env);
		var ie = errOf(ir);
		if (ie != null) return Err(ie);
		return Ok(TVNamed("dyn " + valToString(okOf(ir, TVNever))));
	}

	static function evalLiteralExpr(raw:String):Result<TypeVal, TypeVmError> {
		if (raw == "true") return Ok(TVLitBool(true));
		if (raw == "false") return Ok(TVLitBool(false));
		if (raw.length > 0 && (raw.charCodeAt(0) == 34 || raw.charCodeAt(0) == 39)) {
			return Ok(TVLitStr(unquote(raw)));
		}
		var parsedInt = Std.parseInt(raw);
		if (parsedInt != null) return Ok(TVLitInt(parsedInt));
		return Ok(TVLitStr(raw));
	}

	static function evalSelfExpr(env:HashMap<String, TypeVal>):Result<TypeVal, TypeVmError> {
		var sv = lookupEnv(env, "Self");
		if (sv != null) return Ok(sv);
		return Ok(TVNamed("Self"));
	}

	public static function evalExpr(ctx:TypeVmContext, ty:TypeExpr, env:HashMap<String, TypeVal>):Result<TypeVal, TypeVmError> {
		if (!consumeFuel(ctx, 1)) return mkErr(TYPE_VM_FUEL_EXCEEDED, "type VM fuel exhausted");
		if (ctx.depth >= ctx.cfg.maxRecursionDepth) {
			return mkErr(TYPE_VM_DEPTH_EXCEEDED, "type VM recursion depth exceeded");
		}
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
			case TyFn(_, _, _, _): Ok(TVNamed("Fn"));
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
		if (leftExternal && hasPrivateFields(lFields)) {
			return mkErr(PRIVATE_FIELD_VIOLATION, "cannot merge external record containing private fields");
		}
		if (rightExternal && hasPrivateFields(rFields)) {
			return mkErr(PRIVATE_FIELD_VIOLATION, "cannot merge external record containing private fields");
		}
		var out:Array<TypeFieldInfo> = [];
		var seen = new HashMap<String, TypeVal>();
		var order = 0;
		var i = 0;
		while (i < lFields.length) {
			var f = lFields[i];
			out.push({name: f.name, ty: f.ty, isPrivate: f.isPrivate, declOrder: order});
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
				out.push({name: rf.name, ty: rf.ty, isPrivate: rf.isPrivate, declOrder: order});
				seen.set(rf.name, rf.ty);
				order = order + 1;
			}
			j = j + 1;
		}
		return Ok(TVRecord(out));
	}

	static function evalRecordMinus(left:TypeVal, keys:Array<String>, isExternal:Bool):Result<TypeVal, TypeVmError> {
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
			if (dropSet.exists(f.name)) {
				if (isExternal && isPrivateField(f)) {
					return mkErr(PRIVATE_FIELD_VIOLATION, "cannot project private field from external module: " + f.name);
				}
			} else {
				out.push({name: f.name, ty: f.ty, isPrivate: f.isPrivate, declOrder: order});
				order = order + 1;
			}
			i = i + 1;
		}
		return Ok(TVRecord(out));
	}

	static function isWildcardExpr(e:TypeExpr):Bool {
		return switch (e) {
			case TyNamed(path, _, _): path.length == 1 && path[0] == "_";
			case TyFn(_, _, _, _) | TyTuple(_, _) | TyDyn(_, _) | TyRecord(_, _) | TyUnion(_, _, _) | TyPlus(_, _, _) | TyMinus(_, _, _) | TyLiteral(_, _) | TyInout(_, _) | TyCall(_, _, _) | TyArrayLit(_, _) | TyMatch(_, _, _) | TySelf(_) | TyUnit(_): false;
		};
	}

	static function evalMatch(ctx:TypeVmContext, scrutinee:TypeVal, arms:Array<TypeMatchArm>, env:HashMap<String, TypeVal>):Result<TypeVal, TypeVmError> {
		if (!consumeFuel(ctx, 1)) return mkErr(TYPE_VM_FUEL_EXCEEDED, "fuel exceeded in type match");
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
			case TVPrim(_) | TVLitStr(_) | TVLitInt(_) | TVLitBool(_) | TVNever | TVRecord(_) | TVUnion(_) | TVKeyList(_) | TVFieldTable(_): null;
		};
	}

	static function asFieldTable(v:TypeVal):Null<Array<TypeFieldInfo>> {
		return switch (v) {
			case TVFieldTable(fs): fs;
			case TVPrim(_) | TVNamed(_) | TVLitStr(_) | TVLitInt(_) | TVLitBool(_) | TVNever | TVRecord(_) | TVUnion(_) | TVKeyList(_): null;
		};
	}

	static function asArrayLitItems(e:TypeExpr):Null<Array<TypeExpr>> {
		return switch (e) {
			case TyArrayLit(xs, _): xs;
			case TyNamed(_, _, _) | TyFn(_, _, _, _) | TyTuple(_, _) | TyDyn(_, _) | TyRecord(_, _) | TyUnion(_, _, _) | TyPlus(_, _, _) | TyMinus(_, _, _) | TyLiteral(_, _) | TyInout(_, _) | TyCall(_, _, _) | TyMatch(_, _, _) | TySelf(_) | TyUnit(_): null;
		};
	}

	static function evalCall(ctx:TypeVmContext, name:String, args:Array<TypeExpr>, env:HashMap<String, TypeVal>):Result<TypeVal, TypeVmError> {
		if (!consumeFuel(ctx, 1)) return mkErr(TYPE_VM_FUEL_EXCEEDED, "fuel exceeded in type call " + name);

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
			if (items == null) return evalExpr(ctx, args[0], env);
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

		// Special case: mapFieldTypes(R, From -> To)
		if (name == "mapFieldTypes") {
			if (args.length != 2) return mkErr(TYPE_VM_ARITY_MISMATCH, "mapFieldTypes expects 2 arguments");
			var rRes = evalExpr(ctx, args[0], env);
			var _e_rVal = errOf(rRes);
			if (_e_rVal != null) return Err(_e_rVal);
			var rVal = okOf(rRes, TVNever);
			var fnRes = evalMapFieldFn(ctx, args[1], env);
			if (fnRes.err != null) return Err(fnRes.err);
			if (!fnRes.isFn) return mkErr(TYPE_VM_INVALID_OP, "mapFieldTypes second argument must be From -> To");
			var fs = asRecordFields(rVal);
			if (fs == null) return mkErr(TYPE_VM_INVALID_OP, "mapFieldTypes expects a record");
			var out:Array<TypeFieldInfo> = [];
			var i = 0;
			while (i < fs.length) {
				var f = fs[i];
				var newTy = valsEqual(f.ty, fnRes.fromTy) ? fnRes.toTy : f.ty;
				out.push({name: f.name, ty: newTy, isPrivate: f.isPrivate, declOrder: f.declOrder});
				i = i + 1;
			}
			return Ok(TVRecord(out));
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
			if (isExternalRecordAccess(ctx, origin) && hasPrivateFields(fs)) {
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
			if (ft != null) return Ok(TVRecord(ft));
			var rf = asRecordFields(av);
			if (rf != null) return Ok(TVRecord(rf));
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
					out.push({name: ks[i], ty: vt, isPrivate: false, declOrder: i});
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
			var out:Array<TypeFieldInfo> = [];
			var order = 0;
			var i = 0;
			while (i < fs.length) {
				if (valsEqual(fs[i].ty, fVal)) {
					out.push({name: fs[i].name, ty: fs[i].ty, isPrivate: fs[i].isPrivate, declOrder: order});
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
			var style = "CamelCase";
			var nm = asNamed(sv);
			var ls = asLitStr(sv);
			if (nm != null) {
				style = nm;
			} else if (ls != null) {
				style = ls;
			}
			var fs = asRecordFields(rVal);
			if (fs == null) return mkErr(TYPE_VM_INVALID_OP, "renameKeys expects a record");
			var out:Array<TypeFieldInfo> = [];
			var i = 0;
			while (i < fs.length) {
				var newName = convertCase(fs[i].name, style);
				out.push({name: newName, ty: fs[i].ty, isPrivate: fs[i].isPrivate, declOrder: fs[i].declOrder});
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
					if (s != null) keys.push(s);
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
				mkFields.push({name: keys[i], ty: valTy, isPrivate: false, declOrder: i});
				i = i + 1;
			}
			return Ok(TVRecord(mkFields));
		}

		return mkErr(TYPE_VM_UNKNOWN_SYMBOL, "unknown type-level primitive: " + name);
	}

	static function unionMembersList(v:TypeVal):Array<TypeVal> {
		return switch (v) {
			case TVUnion(ms): ms;
			case TVNever: [];
			case TVPrim(_) | TVNamed(_) | TVLitStr(_) | TVLitInt(_) | TVLitBool(_) | TVRecord(_) | TVKeyList(_) | TVFieldTable(_): [v];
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

	/**
	 * VM Bootstrap Bridge: compiles a pure Beep module via BirWriter and executes `fnName`
	 * on Stage-0 Vm.runFunction in a fuel-metered sandbox, lifting VmValue -> TypeVal.
	 */
	public static function evalComptimeFnToLiteral(
		mod:ModuleDecl,
		fnName:String,
		args:Array<VmValue>,
		cfg:Null<TypeVmConfig>
	):Result<TypeVal, TypeVmError> {
		var eff = cfg == null ? defaultConfig() : cfg;
		var emitted = BirWriter.emitDefault(mod, false);
		var vmCfg:VmConfig = {
			maxFuel: eff.maxFuel,
			maxCallDepth: eff.maxRecursionDepth,
			maxMemoryBytes: 67108864,
			untrustedPlugin: false
		};
		var runRes = Vm.runFunction(emitted.bytes, fnName, args, vmCfg);
		return switch (runRes) {
			case Ok(v):
				liftVmValue(v);
			case Err(e):
				var code = TYPE_VM_INVALID_OP;
				switch (e.code) {
					case VM_FUEL_EXHAUSTED:
						code = TYPE_VM_FUEL_EXCEEDED;
						noop();
					case VM_STACK_OVERFLOW:
						code = TYPE_VM_DEPTH_EXCEEDED;
						noop();
					case VM_MEMORY_LIMIT | VM_DIV_BY_ZERO | VM_STALE_ARENA_HANDLE | VM_PANIC | VM_INVALID_OPCODE | VM_TYPE_ERROR | VM_INDEX_OOB | VM_FIELD_NOT_FOUND | VM_LOAD_ERROR | VM_UNTRUSTED_CAP:
					noop();
				}
				mkErr(code, "VM comptime error in " + fnName + ": " + e.message);
		};
	}

	static function liftVmRecord(keys:Array<String>, vals:Array<VmValue>):Result<TypeVal, TypeVmError> {
		var fields:Array<TypeFieldInfo> = [];
		var i = 0;
		while (i < keys.length && i < vals.length) {
			var lr = liftVmValue(vals[i]);
			var e = errOf(lr);
			if (e != null) return Err(e);
			var fty = okOf(lr, TVNever);
			fields.push({name: keys[i], ty: fty, isPrivate: false, declOrder: i});
			i = i + 1;
		}
		return Ok(TVRecord(fields));
	}

	static function liftVmValue(v:VmValue):Result<TypeVal, TypeVmError> {
		var out:Result<TypeVal, TypeVmError> = Err({code: TYPE_VM_INVALID_OP, message: "unhandled value"});
		switch (v) {
			case VI32(n):
				out = Ok(TVLitInt(n));
				noop();
			case VBool(b):
				out = Ok(TVLitBool(b));
				noop();
			case VString(s):
				out = Ok(TVLitStr(s));
				noop();
			case VRecord(keys, vals):
				out = liftVmRecord(keys, vals);
				noop();
			case VUnit | VF64(_) | VArray(_) | VFn(_) | VResultOk(_) | VResultErr(_) | VArenaHandle(_, _):
				out = mkErr(TYPE_VM_INVALID_OP, "cannot lift VmValue to TypeVal: " + Vm.valueToString(v));
				noop();
		}
		return out;
	}

	static function sha256Hex16(s:String):String {
		var digest = Sha256.make(Bytes.ofString(s));
		return BirWriter.bytesToHex(digest, 8);
	}

	static function preBakeRecord(val:TypeVal, fields:Array<TypeFieldInfo>, modName:String, ctx:Null<TypeVmContext>):PreBakeTier {
		if (ctx != null && modName != ctx.currentModule && hasPrivateFields(fields)) {
			return PBRejected(PRIVATE_FIELD_VIOLATION, "cannot pre-bake external record with private fields");
		}
		var canon = valToKey(val);
		return PBSynthesized("SynRecord_" + sha256Hex16(canon));
	}

	static function preBakeUnion(val:TypeVal, members:Array<TypeVal>):PreBakeTier {
		var allLit = true;
		var i = 0;
		while (i < members.length) {
			switch (members[i]) {
				case TVLitStr(_) | TVLitInt(_) | TVLitBool(_):
					noop();
				case TVPrim(_) | TVNamed(_) | TVNever | TVRecord(_) | TVUnion(_) | TVKeyList(_) | TVFieldTable(_):
					allLit = false;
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
	 * 3-Tier Pre-Bake Gate:
	 * - Tier 1 (PBNative): primitives, nominal records/types.
	 * - Tier 2 (PBSynthesized): canonical structural records -> SynRecord_<16-hex>, literal unions -> SynEnum_<16-hex>.
	 * - Tier 3 (PBRejected): private leaks, direct cycles, open rows.
	 */
	public static function preBake(val:TypeVal, modName:String, ctx:Null<TypeVmContext>):PreBakeTier {
		var out:PreBakeTier = PBNative;
		switch (val) {
			case TVPrim(_) | TVNamed(_) | TVLitStr(_) | TVLitInt(_) | TVLitBool(_) | TVNever:
				out = PBNative;
				noop();
			case TVRecord(fields):
				out = preBakeRecord(val, fields, modName, ctx);
				noop();
			case TVUnion(members):
				out = preBakeUnion(val, members);
				noop();
			case TVKeyList(_) | TVFieldTable(_):
				out = PBRejected(PREBAKE_REJECTED, "meta type value cannot be pre-baked");
				noop();
		}
		return out;
	}

	/**
	 * Detects direct record -> record value cycles (Tier-3 PREBAKE_DIRECT_CYCLE).
	 */
	public static function checkRecordCycles(records:Array<RecordDecl>):Result<Bool, TypeVmError> {
		var byName = new HashMap<String, RecordDecl>();
		var i = 0;
		while (i < records.length) {
			byName.set(records[i].name, records[i]);
			i = i + 1;
		}
		var state = new HashMap<String, Int>(); // 0=unvisited, 1=visiting, 2=done
		var j = 0;
		while (j < records.length) {
			var r = records[j];
			var cycRes = dfsRecordCycle(r.name, byName, state);
			var ce = errOf(cycRes);
			if (ce != null) return Err(ce);
			j = j + 1;
		}
		return Ok(true);
	}

	static function addDirectRefIfNullary(path:Array<String>, args:Array<TypeExpr>, out:Array<String>):Void {
		if (args.length == 0) {
			out.push(path.join("."));
		}
	}

	static function collectDirectRecordFields(fields:Array<FieldDecl>, out:Array<String>):Void {
		var i = 0;
		while (i < fields.length) {
			collectDirectRecordRefs(fields[i].ty, out);
			i = i + 1;
		}
	}

	static function collectDirectRecordRefs(ty:TypeExpr, out:Array<String>):Void {
		switch (ty) {
			case TyNamed(path, args, _):
				addDirectRefIfNullary(path, args, out);
				noop();
			case TyRecord(fields, _):
				collectDirectRecordFields(fields, out);
				noop();
			case TyUnion(l, r, _):
				collectDirectRecordRefs(l, out);
				collectDirectRecordRefs(r, out);
				noop();
			case TyPlus(l, r, _):
				collectDirectRecordRefs(l, out);
				collectDirectRecordRefs(r, out);
				noop();
			case TyMinus(l, _, _):
				collectDirectRecordRefs(l, out);
				noop();
			case TyFn(_, _, _, _) | TyTuple(_, _) | TyDyn(_, _) | TyLiteral(_, _) | TyInout(_, _) | TyCall(_, _, _) | TyArrayLit(_, _) | TyMatch(_, _, _) | TySelf(_) | TyUnit(_):
			noop();
		}
	}

	static function dfsRecordCycle(
		name:String,
		byName:HashMap<String, RecordDecl>,
		state:HashMap<String, Int>
	):Result<Bool, TypeVmError> {
		var st = state.exists(name) ? state.get(name) : 0;
		if (st == 1) {
			return Err({code: PREBAKE_DIRECT_CYCLE, message: "direct record cycle detected involving " + name});
		}
		if (st == 2) return Ok(true);
		if (!byName.exists(name)) return Ok(true);
		state.set(name, 1);
		var decl = byName.get(name);
		if (decl != null) {
			var i = 0;
			while (i < decl.fields.length) {
				var refs:Array<String> = [];
				collectDirectRecordRefs(decl.fields[i].ty, refs);
				var ri = 0;
				while (ri < refs.length) {
					var target = refs[ri];
					if (byName.exists(target)) {
						var dr = dfsRecordCycle(target, byName, state);
						var de = errOf(dr);
						if (de != null) return Err(de);
					}
					ri = ri + 1;
				}
				i = i + 1;
			}
		}
		state.set(name, 2);
		return Ok(true);
	}
}
