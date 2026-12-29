package typer;

import std.HashMap;
import typer.Types.FnArg;
import typer.Types.Ty;

enum BuiltinTypeKind {
	BTKClass;
	BTKInterface;
	BTKEnum;
	BTKAbstract;
	BTKTypedef;
}

typedef BuiltinField = {
	name:String,
	isStatic:Bool,
	isFinal:Bool,
	isMethod:Bool,
	ty:Ty
}

typedef BuiltinTypeInfo = {
	fullName:String,
	kind:BuiltinTypeKind,
	typeParamNames:Array<String>,
	superClass:Null<String>,
	fields:HashMap<String, BuiltinField>,
	statics:HashMap<String, BuiltinField>,
	ctor:Null<BuiltinField>
}

/**
 * Builtin Haxe 4.3.7 standard library environment for boring-typer.
 * Provides accurate method and field signatures for core runtime and stdlib
 * types used across boring and tiqian.
 */
class BuiltinEnv {
	public final types:HashMap<String, BuiltinTypeInfo>;

	public function new() {
		this.types = new HashMap<String, BuiltinTypeInfo>();
		registerPrimitives();
		registerString();
		registerArray();
		registerMath();
		registerStd();
		registerStringTools();
		registerType();
		registerException();
		registerInt64();
		registerMaps();
		registerBytes();
		registerIntIterator();
		registerStringBuf();
		registerCompatStd();
	}

	public static function create():BuiltinEnv {
		return new BuiltinEnv();
	}

	public function hasType(fullPath:String):Bool {
		return this.types.exists(fullPath);
	}

	public function lookupType(fullPath:String):Null<BuiltinTypeInfo> {
		return this.types.get(fullPath);
	}

	public function lookupField(fullPath:String, name:String, isStatic:Bool):Null<BuiltinField> {
		var info = this.types.get(fullPath);
		if (info == null) {
			return null;
		}
		if (isStatic) {
			return info.statics.get(name);
		}
		if (name == "new") {
			return info.ctor;
		}
		return info.fields.get(name);
	}

	function newType(fullName:String, kind:BuiltinTypeKind, typeParamNames:Array<String>, superClass:Null<String>):BuiltinTypeInfo {
		var info:BuiltinTypeInfo = {
			fullName: fullName,
			kind: kind,
			typeParamNames: typeParamNames,
			superClass: superClass,
			fields: new HashMap<String, BuiltinField>(),
			statics: new HashMap<String, BuiltinField>(),
			ctor: null
		};
		this.types.set(fullName, info);
		return info;
	}

	static function addField(info:BuiltinTypeInfo, name:String, ty:Ty, isFinal:Bool):Void {
		var f:BuiltinField = {
			name: name,
			isStatic: false,
			isFinal: isFinal,
			isMethod: false,
			ty: ty
		};
		info.fields.set(name, f);
	}

	static function addMethod(info:BuiltinTypeInfo, name:String, ty:Ty):Void {
		var f:BuiltinField = {
			name: name,
			isStatic: false,
			isFinal: true,
			isMethod: true,
			ty: ty
		};
		info.fields.set(name, f);
	}

	static function addStaticField(info:BuiltinTypeInfo, name:String, ty:Ty, isFinal:Bool):Void {
		var f:BuiltinField = {
			name: name,
			isStatic: true,
			isFinal: isFinal,
			isMethod: false,
			ty: ty
		};
		info.statics.set(name, f);
	}

	static function addStaticMethod(info:BuiltinTypeInfo, name:String, ty:Ty):Void {
		var f:BuiltinField = {
			name: name,
			isStatic: true,
			isFinal: true,
			isMethod: true,
			ty: ty
		};
		info.statics.set(name, f);
	}

	static function setCtor(info:BuiltinTypeInfo, ty:Ty):Void {
		info.ctor = {
			name: "new",
			isStatic: false,
			isFinal: true,
			isMethod: true,
			ty: ty
		};
	}

	static function mkArg(name:String, ty:Ty, isOptional:Bool):FnArg {
		return {name: name, ty: ty, isOptional: isOptional};
	}

	static function mkFn(args:Array<FnArg>, ret:Ty):Ty {
		return Ty.TyFn(args, ret);
	}

	static function mkParam(name:String, ownerId:Int):Ty {
		return Ty.TyParam({name: name, ownerId: ownerId, constraints: []});
	}

	static function mkCls(name:String, params:Array<Ty>):Ty {
		return Ty.TyClass(name, params);
	}

	static function mkAbs(name:String, params:Array<Ty>, underlying:Ty):Ty {
		return Ty.TyAbstract(name, params, underlying);
	}

	static function mkNull(inner:Ty):Ty {
		return Ty.TyNull(inner);
	}

	static function mkDyn():Ty {
		return Ty.TyDynamic(null);
	}

	function registerPrimitives():Void {
		newType("Void", BTKAbstract, [], null);
		newType("Bool", BTKAbstract, [], null);
		newType("Int", BTKAbstract, [], null);
		newType("Float", BTKAbstract, [], null);
		newType("UInt", BTKAbstract, [], null);
		newType("Single", BTKAbstract, [], null);
		newType("Null", BTKAbstract, ["T"], null);
		newType("Any", BTKAbstract, [], null);
		newType("Dynamic", BTKAbstract, [], null);
		newType("Class", BTKAbstract, ["T"], null);
		newType("Enum", BTKAbstract, ["T"], null);
		newType("EnumValue", BTKAbstract, [], null);
	}

	function registerString():Void {
		var s = newType("String", BTKClass, [], null);
		var tyArrStr = mkCls("Array", [Ty.TyString]);
		setCtor(s, mkFn([mkArg("string", Ty.TyString, false)], Ty.TyVoid));
		addField(s, "length", Ty.TyInt, true);
		addMethod(s, "charAt", mkFn([mkArg("index", Ty.TyInt, false)], Ty.TyString));
		addMethod(s, "charCodeAt", mkFn([mkArg("index", Ty.TyInt, false)], mkNull(Ty.TyInt)));
		addMethod(s, "indexOf", mkFn([mkArg("str", Ty.TyString, false), mkArg("startIndex", Ty.TyInt, true)], Ty.TyInt));
		addMethod(s, "lastIndexOf", mkFn([mkArg("str", Ty.TyString, false), mkArg("startIndex", Ty.TyInt, true)], Ty.TyInt));
		addMethod(s, "split", mkFn([mkArg("delimiter", Ty.TyString, false)], tyArrStr));
		addMethod(s, "substr", mkFn([mkArg("pos", Ty.TyInt, false), mkArg("len", Ty.TyInt, true)], Ty.TyString));
		addMethod(s, "substring", mkFn([mkArg("startIndex", Ty.TyInt, false), mkArg("endIndex", Ty.TyInt, true)], Ty.TyString));
		addMethod(s, "toLowerCase", mkFn([], Ty.TyString));
		addMethod(s, "toUpperCase", mkFn([], Ty.TyString));
		addMethod(s, "toString", mkFn([], Ty.TyString));
		addStaticMethod(s, "fromCharCode", mkFn([mkArg("code", Ty.TyInt, false)], Ty.TyString));
	}

	function registerArray():Void {
		var a = newType("Array", BTKClass, ["T"], null);
		var tyT = mkParam("T", 1);
		var tyS = mkParam("S", 2);
		var tyArrT = mkCls("Array", [tyT]);
		var tyArrS = mkCls("Array", [tyS]);
		setCtor(a, mkFn([], Ty.TyVoid));
		addField(a, "length", Ty.TyInt, true);
		addMethod(a, "push", mkFn([mkArg("x", tyT, false)], Ty.TyInt));
		addMethod(a, "pop", mkFn([], mkNull(tyT)));
		addMethod(a, "shift", mkFn([], mkNull(tyT)));
		addMethod(a, "unshift", mkFn([mkArg("x", tyT, false)], Ty.TyVoid));
		addMethod(a, "concat", mkFn([mkArg("a", tyArrT, false)], tyArrT));
		addMethod(a, "join", mkFn([mkArg("sep", Ty.TyString, false)], Ty.TyString));
		addMethod(a, "slice", mkFn([mkArg("pos", Ty.TyInt, false), mkArg("end", Ty.TyInt, true)], tyArrT));
		addMethod(a, "splice", mkFn([mkArg("pos", Ty.TyInt, false), mkArg("len", Ty.TyInt, false)], tyArrT));
		addMethod(a, "reverse", mkFn([], Ty.TyVoid));
		addMethod(a, "copy", mkFn([], tyArrT));
		addMethod(a, "indexOf", mkFn([mkArg("x", tyT, false), mkArg("fromIndex", Ty.TyInt, true)], Ty.TyInt));
		addMethod(a, "lastIndexOf", mkFn([mkArg("x", tyT, false), mkArg("fromIndex", Ty.TyInt, true)], Ty.TyInt));
		addMethod(a, "contains", mkFn([mkArg("x", tyT, false)], Ty.TyBool));
		addMethod(a, "insert", mkFn([mkArg("pos", Ty.TyInt, false), mkArg("x", tyT, false)], Ty.TyVoid));
		addMethod(a, "remove", mkFn([mkArg("x", tyT, false)], Ty.TyBool));
		addMethod(a, "resize", mkFn([mkArg("len", Ty.TyInt, false)], Ty.TyVoid));
		addMethod(a, "sort", mkFn([mkArg("f", mkFn([mkArg("a", tyT, false), mkArg("b", tyT, false)], Ty.TyInt), false)], Ty.TyVoid));
		addMethod(a, "map", mkFn([mkArg("f", mkFn([mkArg("v", tyT, false)], tyS), false)], tyArrS));
		addMethod(a, "filter", mkFn([mkArg("f", mkFn([mkArg("v", tyT, false)], Ty.TyBool), false)], tyArrT));
		addMethod(a, "toString", mkFn([], Ty.TyString));
		addMethod(a, "iterator", mkFn([], mkCls("IntIterator", [])));
	}

	function registerMath():Void {
		var m = newType("Math", BTKClass, [], null);
		addStaticField(m, "PI", Ty.TyFloat, true);
		addStaticField(m, "NaN", Ty.TyFloat, true);
		addStaticField(m, "NEGATIVE_INFINITY", Ty.TyFloat, true);
		addStaticField(m, "POSITIVE_INFINITY", Ty.TyFloat, true);
		var fToF = mkFn([mkArg("v", Ty.TyFloat, false)], Ty.TyFloat);
		var fToI = mkFn([mkArg("v", Ty.TyFloat, false)], Ty.TyInt);
		var ffToF = mkFn([mkArg("a", Ty.TyFloat, false), mkArg("b", Ty.TyFloat, false)], Ty.TyFloat);
		var fToB = mkFn([mkArg("v", Ty.TyFloat, false)], Ty.TyBool);
		addStaticMethod(m, "abs", fToF);
		addStaticMethod(m, "min", ffToF);
		addStaticMethod(m, "max", ffToF);
		addStaticMethod(m, "sin", fToF);
		addStaticMethod(m, "cos", fToF);
		addStaticMethod(m, "tan", fToF);
		addStaticMethod(m, "asin", fToF);
		addStaticMethod(m, "acos", fToF);
		addStaticMethod(m, "atan", fToF);
		addStaticMethod(m, "atan2", ffToF);
		addStaticMethod(m, "ceil", fToI);
		addStaticMethod(m, "floor", fToI);
		addStaticMethod(m, "round", fToI);
		addStaticMethod(m, "fceil", fToF);
		addStaticMethod(m, "ffloor", fToF);
		addStaticMethod(m, "fround", fToF);
		addStaticMethod(m, "sqrt", fToF);
		addStaticMethod(m, "pow", ffToF);
		addStaticMethod(m, "exp", fToF);
		addStaticMethod(m, "log", fToF);
		addStaticMethod(m, "isNaN", fToB);
		addStaticMethod(m, "isFinite", fToB);
		addStaticMethod(m, "random", mkFn([], Ty.TyFloat));
	}

	function registerStd():Void {
		var s = newType("Std", BTKClass, [], null);
		var tyT = mkParam("T", 10);
		var tyS = mkParam("S", 11);
		addStaticMethod(s, "string", mkFn([mkArg("s", mkDyn(), false)], Ty.TyString));
		addStaticMethod(s, "int", mkFn([mkArg("x", Ty.TyFloat, false)], Ty.TyInt));
		addStaticMethod(s, "parseInt", mkFn([mkArg("x", Ty.TyString, false)], mkNull(Ty.TyInt)));
		addStaticMethod(s, "parseFloat", mkFn([mkArg("x", Ty.TyString, false)], Ty.TyFloat));
		addStaticMethod(s, "isOfType", mkFn([mkArg("v", mkDyn(), false), mkArg("t", mkDyn(), false)], Ty.TyBool));
		addStaticMethod(s, "downcast", mkFn([mkArg("value", tyT, false), mkArg("c", mkAbs("Class", [tyS], mkDyn()), false)], mkNull(tyS)));
		addStaticMethod(s, "random", mkFn([mkArg("x", Ty.TyInt, false)], Ty.TyInt));
	}

	function registerStringTools():Void {
		var st = newType("StringTools", BTKClass, [], null);
		var sToS = mkFn([mkArg("s", Ty.TyString, false)], Ty.TyString);
		var ssToB = mkFn([mkArg("s", Ty.TyString, false), mkArg("sub", Ty.TyString, false)], Ty.TyBool);
		addStaticMethod(st, "trim", sToS);
		addStaticMethod(st, "ltrim", sToS);
		addStaticMethod(st, "rtrim", sToS);
		addStaticMethod(st, "startsWith", ssToB);
		addStaticMethod(st, "endsWith", ssToB);
		addStaticMethod(st, "replace", mkFn([mkArg("s", Ty.TyString, false), mkArg("sub", Ty.TyString, false), mkArg("by", Ty.TyString, false)], Ty.TyString));
		addStaticMethod(st, "hex", mkFn([mkArg("n", Ty.TyInt, false), mkArg("digits", Ty.TyInt, true)], Ty.TyString));
		addStaticMethod(st, "contains", ssToB);
		addStaticMethod(st, "lpad", mkFn([mkArg("s", Ty.TyString, false), mkArg("c", Ty.TyString, false), mkArg("l", Ty.TyInt, false)], Ty.TyString));
		addStaticMethod(st, "rpad", mkFn([mkArg("s", Ty.TyString, false), mkArg("c", Ty.TyString, false), mkArg("l", Ty.TyInt, false)], Ty.TyString));
		addStaticMethod(st, "fastCodeAt", mkFn([mkArg("s", Ty.TyString, false), mkArg("index", Ty.TyInt, false)], Ty.TyInt));
		addStaticMethod(st, "isEof", mkFn([mkArg("c", Ty.TyInt, false)], Ty.TyBool));
		addStaticMethod(st, "urlEncode", sToS);
		addStaticMethod(st, "urlDecode", sToS);
		addStaticMethod(st, "htmlEscape", mkFn([mkArg("s", Ty.TyString, false), mkArg("quotes", Ty.TyBool, true)], Ty.TyString));
		addStaticMethod(st, "htmlUnescape", sToS);
	}

	function registerType():Void {
		var t = newType("Type", BTKClass, [], null);
		var tyT = mkParam("T", 20);
		var tyArrT = mkCls("Array", [tyT]);
		var tyEnumT = mkAbs("Enum", [tyT], mkDyn());
		var tyClassT = mkAbs("Class", [tyT], mkDyn());
		var tyEnumVal = mkAbs("EnumValue", [], mkDyn());
		addStaticMethod(t, "allEnums", mkFn([mkArg("e", tyEnumT, false)], tyArrT));
		addStaticMethod(t, "enumConstructor", mkFn([mkArg("e", tyEnumVal, false)], Ty.TyString));
		addStaticMethod(t, "createEnum", mkFn([mkArg("e", tyEnumT, false), mkArg("constr", Ty.TyString, false), mkArg("params", mkCls("Array", [mkDyn()]), true)], tyT));
		addStaticMethod(t, "enumIndex", mkFn([mkArg("e", tyEnumVal, false)], Ty.TyInt));
		addStaticMethod(t, "enumParameters", mkFn([mkArg("e", tyEnumVal, false)], mkCls("Array", [mkDyn()])));
		addStaticMethod(t, "enumEq", mkFn([mkArg("a", tyT, false), mkArg("b", tyT, false)], Ty.TyBool));
		addStaticMethod(t, "getClass", mkFn([mkArg("o", tyT, false)], tyClassT));
		addStaticMethod(t, "getClassName", mkFn([mkArg("c", tyClassT, false)], Ty.TyString));
		addStaticMethod(t, "getEnum", mkFn([mkArg("o", tyEnumVal, false)], tyEnumT));
		addStaticMethod(t, "getEnumName", mkFn([mkArg("e", tyEnumT, false)], Ty.TyString));
	}

	function registerException():Void {
		var ex = newType("haxe.Exception", BTKClass, [], null);
		var tyEx = mkCls("haxe.Exception", []);
		setCtor(ex, mkFn([
			mkArg("message", Ty.TyString, false),
			mkArg("previous", mkNull(tyEx), true),
			mkArg("native", mkDyn(), true)
		], Ty.TyVoid));
		addField(ex, "message", Ty.TyString, true);
		addField(ex, "previous", mkNull(tyEx), true);
		addMethod(ex, "get_message", mkFn([], Ty.TyString));
		addMethod(ex, "toString", mkFn([], Ty.TyString));
		addMethod(ex, "details", mkFn([], Ty.TyString));
	}

	function registerInt64():Void {
		var i64 = newType("haxe.Int64", BTKAbstract, [], null);
		var tyI64 = mkAbs("haxe.Int64", [], Ty.TyInt);
		var binOp = mkFn([mkArg("a", tyI64, false), mkArg("b", tyI64, false)], tyI64);
		var cmpOp = mkFn([mkArg("a", tyI64, false), mkArg("b", tyI64, false)], Ty.TyInt);
		var eqOp = mkFn([mkArg("a", tyI64, false), mkArg("b", tyI64, false)], Ty.TyBool);
		var shiftOp = mkFn([mkArg("a", tyI64, false), mkArg("b", Ty.TyInt, false)], tyI64);
		addField(i64, "high", Ty.TyInt, true);
		addField(i64, "low", Ty.TyInt, true);
		addStaticMethod(i64, "make", mkFn([mkArg("high", Ty.TyInt, false), mkArg("low", Ty.TyInt, false)], tyI64));
		addStaticMethod(i64, "ofInt", mkFn([mkArg("x", Ty.TyInt, false)], tyI64));
		addStaticMethod(i64, "toInt", mkFn([mkArg("x", tyI64, false)], Ty.TyInt));
		addStaticMethod(i64, "parseString", mkFn([mkArg("sParam", Ty.TyString, false)], tyI64));
		addStaticMethod(i64, "fromFloat", mkFn([mkArg("f", Ty.TyFloat, false)], tyI64));
		addStaticMethod(i64, "add", binOp);
		addStaticMethod(i64, "sub", binOp);
		addStaticMethod(i64, "mul", binOp);
		addStaticMethod(i64, "mulInt", shiftOp);
		addStaticMethod(i64, "div", binOp);
		addStaticMethod(i64, "mod", binOp);
		addStaticMethod(i64, "and", binOp);
		addStaticMethod(i64, "or", binOp);
		addStaticMethod(i64, "xor", binOp);
		addStaticMethod(i64, "shl", shiftOp);
		addStaticMethod(i64, "shr", shiftOp);
		addStaticMethod(i64, "ushr", shiftOp);
		addStaticMethod(i64, "compare", cmpOp);
		addStaticMethod(i64, "ucompare", cmpOp);
		addStaticMethod(i64, "eq", eqOp);
		addStaticMethod(i64, "neq", eqOp);
		addStaticMethod(i64, "lt", eqOp);
		addStaticMethod(i64, "gt", eqOp);
		addStaticMethod(i64, "lte", eqOp);
		addStaticMethod(i64, "gte", eqOp);
		addStaticMethod(i64, "isZero", mkFn([mkArg("a", tyI64, false)], Ty.TyBool));
		addStaticMethod(i64, "isNeg", mkFn([mkArg("a", tyI64, false)], Ty.TyBool));
		addStaticMethod(i64, "neg", mkFn([mkArg("a", tyI64, false)], tyI64));
		addStaticMethod(i64, "complement", mkFn([mkArg("a", tyI64, false)], tyI64));
		addStaticMethod(i64, "getHigh", mkFn([mkArg("x", tyI64, false)], Ty.TyInt));
		addStaticMethod(i64, "getLow", mkFn([mkArg("x", tyI64, false)], Ty.TyInt));
		addStaticMethod(i64, "get_high", mkFn([mkArg("x", tyI64, false)], Ty.TyInt));
		addStaticMethod(i64, "get_low", mkFn([mkArg("x", tyI64, false)], Ty.TyInt));
	}

	function registerMapLike(fullName:String, typeParams:Array<String>, keyTy:Ty, valTy:Ty):Void {
		var m = newType(fullName, BTKClass, typeParams, null);
		var selfTy = mkCls(fullName, typeParams.length == 1 ? [valTy] : [keyTy, valTy]);
		setCtor(m, mkFn([], Ty.TyVoid));
		addMethod(m, "get", mkFn([mkArg("key", keyTy, false)], mkNull(valTy)));
		addMethod(m, "set", mkFn([mkArg("key", keyTy, false), mkArg("value", valTy, false)], Ty.TyVoid));
		addMethod(m, "exists", mkFn([mkArg("key", keyTy, false)], Ty.TyBool));
		addMethod(m, "remove", mkFn([mkArg("key", keyTy, false)], Ty.TyBool));
		addMethod(m, "keys", mkFn([], mkCls("Iterator", [keyTy])));
		addMethod(m, "iterator", mkFn([], mkCls("Iterator", [valTy])));
		addMethod(m, "clear", mkFn([], Ty.TyVoid));
		addMethod(m, "copy", mkFn([], selfTy));
	}

	function registerMaps():Void {
		var tyK = mkParam("K", 30);
		var tyV = mkParam("V", 31);
		registerMapLike("haxe.ds.StringMap", ["V"], Ty.TyString, tyV);
		registerMapLike("haxe.ds.IntMap", ["V"], Ty.TyInt, tyV);
		registerMapLike("haxe.ds.ObjectMap", ["K", "V"], tyK, tyV);
		registerMapLike("haxe.ds.Map", ["K", "V"], tyK, tyV);
		registerMapLike("Map", ["K", "V"], tyK, tyV);
	}

	function registerBytes():Void {
		var b = newType("haxe.io.Bytes", BTKClass, [], null);
		var tyBytes = mkCls("haxe.io.Bytes", []);
		addField(b, "length", Ty.TyInt, true);
		addStaticMethod(b, "alloc", mkFn([mkArg("length", Ty.TyInt, false)], tyBytes));
		addStaticMethod(b, "ofString", mkFn([mkArg("s", Ty.TyString, false)], tyBytes));
		addStaticMethod(b, "ofHex", mkFn([mkArg("s", Ty.TyString, false)], tyBytes));
		addStaticMethod(b, "concat", mkFn([mkArg("a", tyBytes, false), mkArg("b", tyBytes, false)], tyBytes));
		addMethod(b, "getString", mkFn([mkArg("pos", Ty.TyInt, false), mkArg("len", Ty.TyInt, false)], Ty.TyString));
		addMethod(b, "get", mkFn([mkArg("pos", Ty.TyInt, false)], Ty.TyInt));
		addMethod(b, "set", mkFn([mkArg("pos", Ty.TyInt, false), mkArg("v", Ty.TyInt, false)], Ty.TyVoid));
		addMethod(b, "getInt32", mkFn([mkArg("pos", Ty.TyInt, false)], Ty.TyInt));
		addMethod(b, "setInt32", mkFn([mkArg("pos", Ty.TyInt, false), mkArg("v", Ty.TyInt, false)], Ty.TyVoid));
		addMethod(b, "getFloat", mkFn([mkArg("pos", Ty.TyInt, false)], Ty.TyFloat));
		addMethod(b, "setFloat", mkFn([mkArg("pos", Ty.TyInt, false), mkArg("v", Ty.TyFloat, false)], Ty.TyVoid));
		addMethod(b, "getDouble", mkFn([mkArg("pos", Ty.TyInt, false)], Ty.TyFloat));
		addMethod(b, "setDouble", mkFn([mkArg("pos", Ty.TyInt, false), mkArg("v", Ty.TyFloat, false)], Ty.TyVoid));
		addMethod(b, "sub", mkFn([mkArg("pos", Ty.TyInt, false), mkArg("len", Ty.TyInt, false)], tyBytes));
		addMethod(b, "blit", mkFn([mkArg("pos", Ty.TyInt, false), mkArg("src", tyBytes, false), mkArg("srcpos", Ty.TyInt, false), mkArg("len", Ty.TyInt, false)], Ty.TyVoid));
		addMethod(b, "fill", mkFn([mkArg("pos", Ty.TyInt, false), mkArg("len", Ty.TyInt, false), mkArg("value", Ty.TyInt, false)], Ty.TyVoid));
		addMethod(b, "compare", mkFn([mkArg("other", tyBytes, false)], Ty.TyInt));
		addMethod(b, "toString", mkFn([], Ty.TyString));
		addMethod(b, "toHex", mkFn([], Ty.TyString));

		var bb = newType("haxe.io.BytesBuffer", BTKClass, [], null);
		setCtor(bb, mkFn([], Ty.TyVoid));
		addField(bb, "length", Ty.TyInt, true);
		addMethod(bb, "addByte", mkFn([mkArg("byte", Ty.TyInt, false)], Ty.TyVoid));
		addMethod(bb, "add", mkFn([mkArg("src", tyBytes, false)], Ty.TyVoid));
		addMethod(bb, "addString", mkFn([mkArg("v", Ty.TyString, false)], Ty.TyVoid));
		addMethod(bb, "addInt32", mkFn([mkArg("v", Ty.TyInt, false)], Ty.TyVoid));
		addMethod(bb, "addFloat", mkFn([mkArg("v", Ty.TyFloat, false)], Ty.TyVoid));
		addMethod(bb, "addDouble", mkFn([mkArg("v", Ty.TyFloat, false)], Ty.TyVoid));
		addMethod(bb, "getBytes", mkFn([], tyBytes));

		var fph = newType("haxe.io.FPHelper", BTKClass, [], null);
		var tyI64 = mkAbs("haxe.Int64", [], Ty.TyInt);
		addStaticMethod(fph, "doubleToI64", mkFn([mkArg("v", Ty.TyFloat, false)], tyI64));
		addStaticMethod(fph, "floatToI32", mkFn([mkArg("v", Ty.TyFloat, false)], Ty.TyInt));
		addStaticMethod(fph, "i64ToDouble", mkFn([mkArg("low", Ty.TyInt, false), mkArg("high", Ty.TyInt, false)], Ty.TyFloat));
		addStaticMethod(fph, "i32ToFloat", mkFn([mkArg("i", Ty.TyInt, false)], Ty.TyFloat));
	}

	function registerIntIterator():Void {
		var ii = newType("IntIterator", BTKClass, [], null);
		setCtor(ii, mkFn([mkArg("min", Ty.TyInt, false), mkArg("max", Ty.TyInt, false)], Ty.TyVoid));
		addMethod(ii, "hasNext", mkFn([], Ty.TyBool));
		addMethod(ii, "next", mkFn([], Ty.TyInt));
	}

	function registerStringBuf():Void {
		var sb = newType("StringBuf", BTKClass, [], null);
		var tyT = mkParam("T", 40);
		setCtor(sb, mkFn([], Ty.TyVoid));
		addField(sb, "length", Ty.TyInt, true);
		addMethod(sb, "add", mkFn([mkArg("x", tyT, false)], Ty.TyVoid));
		addMethod(sb, "addChar", mkFn([mkArg("c", Ty.TyInt, false)], Ty.TyVoid));
		addMethod(sb, "addSub", mkFn([mkArg("s", Ty.TyString, false), mkArg("pos", Ty.TyInt, false), mkArg("len", Ty.TyInt, true)], Ty.TyVoid));
		addMethod(sb, "toString", mkFn([], Ty.TyString));
	}

	function registerCompatStd():Void {
		var tyBytes = mkCls("haxe.io.Bytes", []);
		var tyArrStr = mkCls("Array", [Ty.TyString]);

		var lam = newType("Lambda", BTKClass, [], null);
		addStaticMethod(lam, "count", mkFn([mkArg("it", mkDyn(), false), mkArg("pred", mkDyn(), true)], Ty.TyInt));
		addStaticMethod(lam, "has", mkFn([mkArg("it", mkDyn(), false), mkArg("elt", mkDyn(), false)], Ty.TyBool));
		addStaticMethod(lam, "iter", mkFn([mkArg("it", mkDyn(), false), mkArg("f", mkDyn(), false)], Ty.TyVoid));

		var refl = newType("Reflect", BTKClass, [], null);
		addStaticMethod(refl, "hasField", mkFn([mkArg("o", mkDyn(), false), mkArg("field", Ty.TyString, false)], Ty.TyBool));
		addStaticMethod(refl, "field", mkFn([mkArg("o", mkDyn(), false), mkArg("field", Ty.TyString, false)], mkDyn()));
		addStaticMethod(refl, "setField", mkFn([mkArg("o", mkDyn(), false), mkArg("field", Ty.TyString, false), mkArg("value", mkDyn(), false)], Ty.TyVoid));
		addStaticMethod(refl, "fields", mkFn([mkArg("o", mkDyn(), false)], tyArrStr));

		var sys = newType("Sys", BTKClass, [], null);
		addStaticMethod(sys, "println", mkFn([mkArg("v", mkDyn(), false)], Ty.TyVoid));
		addStaticMethod(sys, "print", mkFn([mkArg("v", mkDyn(), false)], Ty.TyVoid));
		addStaticMethod(sys, "args", mkFn([], tyArrStr));
		addStaticMethod(sys, "exit", mkFn([mkArg("code", Ty.TyInt, false)], Ty.TyVoid));
		addStaticMethod(sys, "getEnv", mkFn([mkArg("s", Ty.TyString, false)], mkNull(Ty.TyString)));
		addStaticMethod(sys, "time", mkFn([], Ty.TyFloat));

		var json = newType("haxe.Json", BTKClass, [], null);
		addStaticMethod(json, "stringify", mkFn([mkArg("value", mkDyn(), false), mkArg("replacer", mkDyn(), true), mkArg("space", Ty.TyString, true)], Ty.TyString));
		addStaticMethod(json, "parse", mkFn([mkArg("text", Ty.TyString, false)], mkDyn()));

		var sha = newType("haxe.crypto.Sha256", BTKClass, [], null);
		setCtor(sha, mkFn([], Ty.TyVoid));
		addMethod(sha, "update", mkFn([mkArg("data", tyBytes, false)], Ty.TyVoid));
		addMethod(sha, "digest", mkFn([], tyBytes));
		addStaticMethod(sha, "make", mkFn([mkArg("data", tyBytes, false)], tyBytes));

		var md5 = newType("haxe.crypto.Md5", BTKClass, [], null);
		addStaticMethod(md5, "encode", mkFn([mkArg("s", Ty.TyString, false)], Ty.TyString));
		addStaticMethod(md5, "make", mkFn([mkArg("b", tyBytes, false)], tyBytes));

		var crc = newType("haxe.crypto.Crc32", BTKClass, [], null);
		addStaticMethod(crc, "make", mkFn([mkArg("data", tyBytes, false)], Ty.TyInt));

		var utf8 = newType("haxe.Utf8", BTKClass, [], null);
		addStaticMethod(utf8, "length", mkFn([mkArg("s", Ty.TyString, false)], Ty.TyInt));
		addStaticMethod(utf8, "charCodeAt", mkFn([mkArg("s", Ty.TyString, false), mkArg("index", Ty.TyInt, false)], Ty.TyInt));
		addStaticMethod(utf8, "sub", mkFn([mkArg("s", Ty.TyString, false), mkArg("pos", Ty.TyInt, false), mkArg("len", Ty.TyInt, false)], Ty.TyString));

		// Boring std.* collections & buffers (for projects compiled with restricted --packages)
		var sk = mkParam("K", 501);
		var ss = newType("std.SortedSet", BTKClass, ["K"], null);
		addMethod(ss, "has", mkFn([mkArg("key", sk, false)], Ty.TyBool));
		addMethod(ss, "size", mkFn([], Ty.TyInt));
		addMethod(ss, "at", mkFn([mkArg("index", Ty.TyInt, false)], sk));
		addStaticMethod(ss, "builder", mkFn([], mkCls("std.SortedSetBuilder", [mkParam("K", 502)])));

		var sbk = mkParam("K", 503);
		var ssb = newType("std.SortedSetBuilder", BTKClass, ["K"], null);
		addMethod(ssb, "put", mkFn([mkArg("key", sbk, false)], Ty.TyVoid));
		addMethod(ssb, "build", mkFn([], mkCls("std.SortedSet", [sbk])));

		var mk = mkParam("K", 504);
		var mv = mkParam("V", 505);
		var sm = newType("std.SortedMap", BTKClass, ["K", "V"], null);
		addMethod(sm, "get", mkFn([mkArg("key", mk, false)], mkNull(mv)));
		addMethod(sm, "has", mkFn([mkArg("key", mk, false)], Ty.TyBool));
		addMethod(sm, "size", mkFn([], Ty.TyInt));
		addMethod(sm, "keyAt", mkFn([mkArg("index", Ty.TyInt, false)], mk));
		addMethod(sm, "valueAt", mkFn([mkArg("index", Ty.TyInt, false)], mv));
		addStaticMethod(sm, "builder", mkFn([], mkCls("std.SortedMapBuilder", [mkParam("K", 506), mkParam("V", 507)])));

		var bmk = mkParam("K", 508);
		var bmv = mkParam("V", 509);
		var smb = newType("std.SortedMapBuilder", BTKClass, ["K", "V"], null);
		addMethod(smb, "get", mkFn([mkArg("key", bmk, false)], mkNull(bmv)));
		addMethod(smb, "has", mkFn([mkArg("key", bmk, false)], Ty.TyBool));
		addMethod(smb, "size", mkFn([], Ty.TyInt));
		addMethod(smb, "put", mkFn([mkArg("key", bmk, false), mkArg("value", bmv, false)], Ty.TyVoid));
		addMethod(smb, "build", mkFn([], mkCls("std.SortedMap", [bmk, bmv])));

		var rot = mkParam("T", 510);
		var roa = newType("std.ReadOnlyArray", BTKClass, ["T"], null);
		addField(roa, "length", Ty.TyInt, true);
		addMethod(roa, "slice", mkFn([mkArg("pos", Ty.TyInt, false), mkArg("end", Ty.TyInt, true)], mkCls("Array", [rot])));
		addMethod(roa, "copy", mkFn([], mkCls("Array", [rot])));
		addMethod(roa, "iterator", mkFn([], mkCls("Iterator", [rot])));

		var stdSb = newType("std.StringBuf", BTKClass, [], null);
		setCtor(stdSb, mkFn([], Ty.TyVoid));
		addField(stdSb, "length", Ty.TyInt, true);
		addMethod(stdSb, "add", mkFn([mkArg("part", Ty.TyString, false)], Ty.TyVoid));
		addMethod(stdSb, "addChar", mkFn([mkArg("codeUnit", Ty.TyInt, false)], Ty.TyVoid));
		addMethod(stdSb, "toString", mkFn([], Ty.TyString));

		var hmk = mkParam("K", 511);
		var hmv = mkParam("V", 512);
		var hm = newType("std.HashMap", BTKClass, ["K", "V"], null);
		setCtor(hm, mkFn([], Ty.TyVoid));
		addMethod(hm, "get", mkFn([mkArg("key", hmk, false)], mkNull(hmv)));
		addMethod(hm, "exists", mkFn([mkArg("key", hmk, false)], Ty.TyBool));
		addMethod(hm, "set", mkFn([mkArg("key", hmk, false), mkArg("value", hmv, false)], Ty.TyVoid));
		addMethod(hm, "remove", mkFn([mkArg("key", hmk, false)], Ty.TyBool));
		addMethod(hm, "clear", mkFn([], Ty.TyVoid));

		var fn = newType("std.Functional", BTKClass, [], null);
		var fT1 = mkParam("T", 520);
		addStaticMethod(fn, "forEach", mkFn([mkArg("arr", mkCls("Array", [fT1]), false), mkArg("fn", mkFn([mkArg("item", fT1, false)], Ty.TyVoid), false)], Ty.TyVoid));
		var fT2 = mkParam("T", 521);
		var fK2 = mkParam("K", 522);
		var fV2 = mkParam("V", 523);
		var kv2 = Ty.TyAnon([
			{name: "key", ty: fK2, isOptional: false, isFinal: true},
			{name: "value", ty: fV2, isOptional: false, isFinal: true}
		]);
		addStaticMethod(fn, "associate", mkFn([mkArg("arr", mkCls("Array", [fT2]), false), mkArg("fn", mkFn([mkArg("item", fT2, false)], kv2), false)], mkCls("std.SortedMap", [fK2, fV2])));
		var fT3 = mkParam("T", 524);
		var fK3 = mkParam("K", 525);
		addStaticMethod(fn, "sortedBy", mkFn([mkArg("arr", mkCls("Array", [fT3]), false), mkArg("keyFn", mkFn([mkArg("item", fT3, false)], fK3), false)], mkCls("Array", [fT3])));
		var fT4 = mkParam("T", 526);
		addStaticMethod(fn, "any", mkFn([mkArg("arr", mkCls("Array", [fT4]), false), mkArg("fn", mkFn([mkArg("item", fT4, false)], Ty.TyBool), false)], Ty.TyBool));
		var fT5 = mkParam("T", 527);
		addStaticMethod(fn, "all", mkFn([mkArg("arr", mkCls("Array", [fT5]), false), mkArg("fn", mkFn([mkArg("item", fT5, false)], Ty.TyBool), false)], Ty.TyBool));
		var fT6 = mkParam("T", 528);
		addStaticMethod(fn, "firstOrNull", mkFn([mkArg("arr", mkCls("Array", [fT6]), false), mkArg("fn", mkFn([mkArg("item", fT6, false)], Ty.TyBool), false)], mkNull(fT6)));
		var fT7 = mkParam("T", 529);
		addStaticMethod(fn, "sumOfInt", mkFn([mkArg("arr", mkCls("Array", [fT7]), false), mkArg("fn", mkFn([mkArg("item", fT7, false)], Ty.TyInt), false)], Ty.TyInt));
		var fT8 = mkParam("T", 530);
		addStaticMethod(fn, "sumOfFloat", mkFn([mkArg("arr", mkCls("Array", [fT8]), false), mkArg("fn", mkFn([mkArg("item", fT8, false)], Ty.TyFloat), false)], Ty.TyFloat));
		var fT9 = mkParam("T", 531);
		var fR9 = mkParam("R", 532);
		addStaticMethod(fn, "mapNotNull", mkFn([mkArg("arr", mkCls("Array", [fT9]), false), mkArg("fn", mkFn([mkArg("item", fT9, false)], mkNull(fR9)), false)], mkCls("Array", [fR9])));
		var fT10 = mkParam("T", 533);
		var fR10 = mkParam("R", 534);
		addStaticMethod(fn, "flatMap", mkFn([mkArg("arr", mkCls("Array", [fT10]), false), mkArg("fn", mkFn([mkArg("item", fT10, false)], fR10), false)], mkDyn()));
		var fT11 = mkParam("T", 535);
		var fK11 = mkParam("K", 536);
		var fV11 = mkParam("V", 537);
		var kv11 = Ty.TyAnon([
			{name: "key", ty: fK11, isOptional: false, isFinal: true},
			{name: "value", ty: fV11, isOptional: false, isFinal: true}
		]);
		addStaticMethod(fn, "groupBy", mkFn([mkArg("arr", mkCls("Array", [fT11]), false), mkArg("fn", mkFn([mkArg("item", fT11, false)], kv11), false)], mkCls("std.SortedMap", [fK11, mkCls("Array", [fV11])])));

		// Boring std.UString & std.Fs signatures (for projects compiled with restricted --packages)
		var tyUStringFault = Ty.TyEnum("std.UStringFault", []);
		var tyFsError = Ty.TyEnum("std.FsError", []);
		var tyArrInt = mkCls("Array", [Ty.TyInt]);
		var tyArrStr = mkCls("Array", [Ty.TyString]);
		newType("std.UStringFault", BTKEnum, [], null);
		var fsError = newType("std.FsError", BTKEnum, [], null);
		var fsErr3 = mkFn([mkArg("operation", Ty.TyString, false), mkArg("path", Ty.TyString, false), mkArg("nativeDetail", Ty.TyString, false)], tyFsError);
		var fsErr2 = mkFn([mkArg("operation", Ty.TyString, false), mkArg("path", Ty.TyString, false)], tyFsError);
		addStaticMethod(fsError, "NotFound", fsErr3);
		addStaticMethod(fsError, "PermissionDenied", fsErr3);
		addStaticMethod(fsError, "NotDirectory", fsErr3);
		addStaticMethod(fsError, "AlreadyExists", fsErr3);
		addStaticMethod(fsError, "InvalidInput", fsErr3);
		addStaticMethod(fsError, "IsDirectory", fsErr3);
		addStaticMethod(fsError, "Unavailable", fsErr2);
		addStaticMethod(fsError, "Other", fsErr3);

		var ustring = newType("std.UString", BTKClass, [], null);
		addStaticMethod(ustring, "count", mkFn([mkArg("s", Ty.TyString, false)], Ty.TyInt));
		addStaticMethod(ustring, "at", mkFn([mkArg("s", Ty.TyString, false), mkArg("index", Ty.TyInt, false)], mkNull(Ty.TyInt)));
		addStaticMethod(ustring, "slice", mkFn([mkArg("s", Ty.TyString, false), mkArg("from", Ty.TyInt, false), mkArg("to", Ty.TyInt, false)], Ty.TyString));
		addStaticMethod(ustring, "toCodePoints", mkFn([mkArg("s", Ty.TyString, false)], tyArrInt));
		addStaticMethod(ustring, "fromCodePoint", mkFn([mkArg("code", Ty.TyInt, false)], Ty.TyEnum("std.Result", [Ty.TyString, tyUStringFault])));
		addStaticMethod(ustring, "fromCodePoints", mkFn([mkArg("codes", tyArrInt, false)], Ty.TyEnum("std.Result", [Ty.TyString, tyUStringFault])));

		var fs = newType("std.Fs", BTKClass, [], null);
		addStaticMethod(fs, "exists", mkFn([mkArg("path", Ty.TyString, false)], Ty.TyBool));
		addStaticMethod(fs, "readText", mkFn([mkArg("path", Ty.TyString, false)], Ty.TyEnum("std.Result", [Ty.TyString, tyFsError])));
		addStaticMethod(fs, "writeText", mkFn([mkArg("path", Ty.TyString, false), mkArg("data", Ty.TyString, false)], Ty.TyEnum("std.Result", [Ty.TyBool, tyFsError])));
		addStaticMethod(fs, "appendText", mkFn([mkArg("path", Ty.TyString, false), mkArg("data", Ty.TyString, false)], Ty.TyEnum("std.Result", [Ty.TyBool, tyFsError])));
		addStaticMethod(fs, "makeDirs", mkFn([mkArg("path", Ty.TyString, false)], Ty.TyEnum("std.Result", [Ty.TyBool, tyFsError])));
		addStaticMethod(fs, "readDir", mkFn([mkArg("path", Ty.TyString, false)], Ty.TyEnum("std.Result", [tyArrStr, tyFsError])));
		addStaticMethod(fs, "isDirectory", mkFn([mkArg("path", Ty.TyString, false)], Ty.TyBool));
		addStaticMethod(fs, "deleteFile", mkFn([mkArg("path", Ty.TyString, false)], Ty.TyEnum("std.Result", [Ty.TyBool, tyFsError])));
		addStaticMethod(fs, "deleteTree", mkFn([mkArg("path", Ty.TyString, false)], Ty.TyEnum("std.Result", [Ty.TyBool, tyFsError])));
		addStaticMethod(fs, "rename", mkFn([mkArg("from", Ty.TyString, false), mkArg("to", Ty.TyString, false)], Ty.TyEnum("std.Result", [Ty.TyBool, tyFsError])));

		var testCls = newType("std.Test", BTKClass, [], null);
		var tEq = mkParam("T", 540);
		var tOk = mkParam("T", 541);
		var tErr = mkParam("E", 542);
		addStaticMethod(testCls, "run", mkFn([mkArg("id", Ty.TyString, false), mkArg("name", Ty.TyString, false), mkArg("body", mkFn([], Ty.TyVoid), false)], Ty.TyVoid));
		addStaticMethod(testCls, "ok", mkFn([mkArg("condition", Ty.TyBool, false), mkArg("message", mkNull(Ty.TyString), true)], Ty.TyVoid));
		addStaticMethod(testCls, "equals", mkFn([mkArg("expected", tEq, false), mkArg("actual", tEq, false), mkArg("message", mkNull(Ty.TyString), true)], Ty.TyVoid));
		addStaticMethod(testCls, "equalsFloat", mkFn([mkArg("expected", Ty.TyFloat, false), mkArg("actual", Ty.TyFloat, false), mkArg("tolerance", Ty.TyFloat, false), mkArg("message", mkNull(Ty.TyString), true)], Ty.TyVoid));
		addStaticMethod(testCls, "expectErr", mkFn([mkArg("res", Ty.TyEnum("std.Result", [tOk, tErr]), false), mkArg("message", mkNull(Ty.TyString), true)], mkNull(tErr)));
		addStaticMethod(testCls, "fail", mkFn([mkArg("message", Ty.TyString, false)], Ty.TyVoid));

		// Boring runtime.SortedTable family (for projects compiled with restricted --packages)
		var rmk = mkParam("K", 550);
		var rmv = mkParam("V", 551);
		var rsm = newType("runtime.SortedMapTable", BTKClass, ["K", "V"], null);
		addMethod(rsm, "get", mkFn([mkArg("key", rmk, false)], mkNull(rmv)));
		addMethod(rsm, "has", mkFn([mkArg("key", rmk, false)], Ty.TyBool));
		addMethod(rsm, "size", mkFn([], Ty.TyInt));
		addMethod(rsm, "keyAt", mkFn([mkArg("index", Ty.TyInt, false)], rmk));
		addMethod(rsm, "valueAt", mkFn([mkArg("index", Ty.TyInt, false)], rmv));
		addMethod(rsm, "contentEquals", mkFn([mkArg("other", mkCls("runtime.SortedMapTable", [rmk, rmv]), false)], Ty.TyBool));
		addMethod(rsm, "toString", mkFn([], Ty.TyString));

		var rbmk = mkParam("K", 552);
		var rbmv = mkParam("V", 553);
		var rsmb = newType("runtime.SortedMapTableBuilder", BTKClass, ["K", "V"], null);
		addMethod(rsmb, "put", mkFn([mkArg("key", rbmk, false), mkArg("value", rbmv, false)], Ty.TyVoid));
		addMethod(rsmb, "get", mkFn([mkArg("key", rbmk, false)], mkNull(rbmv)));
		addMethod(rsmb, "build", mkFn([], mkCls("runtime.SortedMapTable", [rbmk, rbmv])));

		var rsk = mkParam("K", 554);
		var rss = newType("runtime.SortedSetTable", BTKClass, ["K"], null);
		addMethod(rss, "has", mkFn([mkArg("key", rsk, false)], Ty.TyBool));
		addMethod(rss, "size", mkFn([], Ty.TyInt));
		addMethod(rss, "at", mkFn([mkArg("index", Ty.TyInt, false)], rsk));
		addMethod(rss, "contentEquals", mkFn([mkArg("other", mkCls("runtime.SortedSetTable", [rsk]), false)], Ty.TyBool));
		addMethod(rss, "toString", mkFn([], Ty.TyString));

		var rsbk = mkParam("K", 555);
		var rssb = newType("runtime.SortedSetTableBuilder", BTKClass, ["K"], null);
		addMethod(rssb, "put", mkFn([mkArg("key", rsbk, false)], Ty.TyVoid));
		addMethod(rssb, "build", mkFn([], mkCls("runtime.SortedSetTable", [rsbk])));

		var rst = newType("runtime.SortedTable", BTKClass, [], null);
		var stMapK = mkParam("K", 556);
		var stMapV = mkParam("V", 557);
		var stSetK = mkParam("K", 558);
		addStaticMethod(rst, "compareInts", mkFn([mkArg("a", Ty.TyInt, false), mkArg("b", Ty.TyInt, false)], Ty.TyInt));
		addStaticMethod(rst, "compareStrings", mkFn([mkArg("a", Ty.TyString, false), mkArg("b", Ty.TyString, false)], Ty.TyInt));
		addStaticMethod(rst, "mapBuilder", mkFn([mkArg("compare", mkFn([mkArg("left", stMapK, false), mkArg("right", stMapK, false)], Ty.TyInt), false)], mkCls("runtime.SortedMapTableBuilder", [stMapK, stMapV])));
		addStaticMethod(rst, "setBuilder", mkFn([mkArg("compare", mkFn([mkArg("left", stSetK, false), mkArg("right", stSetK, false)], Ty.TyInt), false)], mkCls("runtime.SortedSetTableBuilder", [stSetK])));
	}
}
