package brbr.targets.rust.lower;

import bir.IrAst.IrExpr;
import bir.IrAst.IrObjectField;
import bir.IrAst.IrSpan;
import bir.IrTypes.IrType;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

/**
 * Lowers BIR call, constructor, field, array, and object-literal nodes into
 * Rust Target AST expressions using `SymbolOwnershipTable` for call-target
 * classification and decoupled callbacks for recursive lowering.
 */
class RustLowerCallAndHost {
	public static function lowerCall(
		callee:IrExpr,
		args:Array<IrExpr>,
		retTy:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		lowerType:IrType->TType<RustTyExt>,
		ownership:SymbolOwnershipTable
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var outTy = lowerType(retTy);
		var loweredArgs = lowerExprList(args, lowerExpr);

		switch (callee.kind) {
			case EField(target, fieldName, isStatic):
				if (isStatic) {
					var ownerFullName = staticOwnerOf(target);
					if (ownerFullName != null) {
						var special = lowerStaticHostCall(ownerFullName, fieldName, loweredArgs, outTy, span);
						if (special != null) {
							return special;
						}
						var callTarget = resolveStaticCallTarget(ownerFullName, fieldName, ownership);
						return CoreAst.mkExpr(ECall(callTarget, loweredArgs), outTy, span);
					}
				}
				var recvExpr = lowerExpr(target);
				var stdCall = lowerInstanceStdCall(target.ty, recvExpr, fieldName, loweredArgs, outTy, span);
				if (stdCall != null) {
					return stdCall;
				}
				return CoreAst.mkExpr(ECall(TCTMethod(recvExpr, fieldName), loweredArgs), outTy, span);
			case ELocal(v):
				return CoreAst.mkExpr(
					ECall(TCTClosure(CoreAst.mkExpr(EIdent(v.name), lowerType(v.ty), callee.span)), loweredArgs),
					outTy,
					span
				);
			case ETypeExpr(fullName):
				var callTarget = resolveStaticCallTarget(fullName, "new", ownership);
				return CoreAst.mkExpr(ECall(callTarget, loweredArgs), outTy, span);
			case _:
				var calleeExpr = lowerExpr(callee);
				return CoreAst.mkExpr(ECall(TCTClosure(calleeExpr), loweredArgs), outTy, span);
		}
	}

	public static function lowerNew(
		classFullName:String,
		typeParams:Array<IrType>,
		args:Array<IrExpr>,
		retTy:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		lowerType:IrType->TType<RustTyExt>,
		ownership:SymbolOwnershipTable
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var outTy = lowerType(retTy);
		var loweredArgs = lowerExprList(args, lowerExpr);
		if (classFullName == "StringBuf" || classFullName == "std.StringBuf") {
			return CoreAst.mkExpr(EExt(REPathCall(["String", "new"], [])), outTy, span);
		}
		if (classFullName == "haxe.io.BytesBuffer" || classFullName == "BytesBuffer") {
			return CoreAst.mkExpr(EExt(REVecMacro([])), outTy, span);
		}
		if (classFullName == "haxe.ds.StringMap" || classFullName == "haxe.ds.IntMap" || classFullName == "haxe.ds.HashMap") {
			return CoreAst.mkExpr(EExt(REPathCall(["std", "collections", "HashMap", "new"], [])), outTy, span);
		}
		var loweredParams:Array<TType<RustTyExt>> = [];
		var i = 0;
		while (i < typeParams.length) {
			loweredParams.push(lowerType(typeParams[i]));
			i = i + 1;
		}
		var resolvedName = resolveTypeName(classFullName, ownership);
		return CoreAst.mkExpr(ECall(TCTNew(resolvedName, loweredParams), loweredArgs), outTy, span);
	}

	public static function lowerField(
		target:IrExpr,
		fieldName:String,
		isStatic:Bool,
		fieldTy:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		lowerType:IrType->TType<RustTyExt>,
		ownership:SymbolOwnershipTable
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var outTy = lowerType(fieldTy);
		if (isStatic) {
			var ownerFullName = staticOwnerOf(target);
			if (ownerFullName != null) {
				var resolvedOwner = resolveTypeName(ownerFullName, ownership);
				return CoreAst.mkExpr(EQualifiedIdent(resolvedOwner, fieldName), outTy, span);
			}
		}
		var recvExpr = lowerExpr(target);
		if (fieldName == "length" && isLengthMethodReceiver(target.ty)) {
			return CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "len"), []), outTy, span);
		}
		return CoreAst.mkExpr(EField(recvExpr, fieldName), outTy, span);
	}

	public static function lowerArrayAccess(
		target:IrExpr,
		index:IrExpr,
		elemTy:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		lowerType:IrType->TType<RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var recvExpr = lowerExpr(target);
		var idxExpr = lowerExpr(index);
		var usizeIdx = CoreAst.mkExpr(ECast(idxExpr, TTyScalar(TSUInt64), TCNumeric), TTyScalar(TSUInt64), index.span);
		return CoreAst.mkExpr(EIndex(recvExpr, usizeIdx), lowerType(elemTy), span);
	}

	public static function lowerArrayDecl(
		elements:Array<IrExpr>,
		arrTy:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		lowerType:IrType->TType<RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return CoreAst.mkExpr(EExt(REVecMacro(lowerExprList(elements, lowerExpr))), lowerType(arrTy), span);
	}

	public static function lowerObjectDecl(
		typeId:Int,
		fields:Array<IrObjectField>,
		objTy:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		lowerType:IrType->TType<RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var loweredFields:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			loweredFields.push({
				name: f.name,
				value: lowerExpr(f.expr)
			});
			i = i + 1;
		}
		var typeName = "Anon_" + Std.string(typeId);
		return CoreAst.mkExpr(EExt(REStructLit(typeName, loweredFields, null)), lowerType(objTy), span);
	}

	public static function resolveStaticCallTarget(
		ownerFullName:String,
		memberName:String,
		ownership:SymbolOwnershipTable
	):TCallTarget<RustStmtExt, RustExprExt, RustTyExt> {
		var fullCallName = ownerFullName + "." + memberName;
		var topLevel = ownership.resolveTopLevelFunc(fullCallName);
		if (topLevel != null) {
			return TCTFreeFunc(topLevel.fnName, null);
		}
		var owner = ownership.ownerOf(ownerFullName);
		if (owner != null) {
			return switch (owner) {
				case SOExtern(_, targetSymbol):
					TCTStaticMethod(targetSymbol, memberName);
				case SORuntimeBuiltin(_),
					SOStdGuaranteed(_),
					SOTestResident(_),
					SOUserModule(_),
					SOTopLevelFunc(_, _):
					TCTStaticMethod(shortNameOf(ownerFullName), memberName);
			};
		}
		return TCTStaticMethod(shortNameOf(ownerFullName), memberName);
	}

	static function resolveTypeName(fullName:String, ownership:SymbolOwnershipTable):String {
		var owner = ownership.ownerOf(fullName);
		if (owner != null) {
			switch (owner) {
				case SOExtern(_, targetSymbol):
					return targetSymbol;
				case SORuntimeBuiltin(_),
					SOStdGuaranteed(_),
					SOTestResident(_),
					SOUserModule(_),
					SOTopLevelFunc(_, _):
			}
		}
		return shortNameOf(fullName);
	}

	static function lowerStaticHostCall(
		ownerFullName:String,
		memberName:String,
		args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		outTy:TType<RustTyExt>,
		span:IrSpan
	):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		if ((ownerFullName == "ResultTools" || ownerFullName == "std.ResultTools") && memberName == "propagate" && args.length == 1) {
			return CoreAst.mkExpr(EExt(RETryOp(args[0])), outTy, span);
		}
		if (ownerFullName == "Result" || ownerFullName == "std.Result") {
			if (memberName == "Ok" || memberName == "Err") {
				return CoreAst.mkExpr(ECall(TCTFreeFunc(memberName, null), args), outTy, span);
			}
		}
		if (ownerFullName == "Std" || ownerFullName == "std.Std") {
			return lowerStdCall(memberName, args, outTy, span);
		}
		if (ownerFullName == "Math" || ownerFullName == "std.Math") {
			return lowerMathCall(memberName, args, outTy, span);
		}
		if (ownerFullName == "haxe.io.Bytes" || ownerFullName == "Bytes") {
			if (memberName == "alloc" || memberName == "ofString") {
				var fnName = memberName == "alloc" ? "bytes_alloc" : "bytes_of_string";
				return CoreAst.mkExpr(EExt(REPathCall(["boring_rt", fnName], args)), outTy, span);
			}
			if (memberName == "ofData" && args.length == 1) {
				return args[0];
			}
		}
		if (ownerFullName == "HostIo" || ownerFullName == "brbr.host.HostIo") {
			return CoreAst.mkExpr(EExt(REPathCall(["boring_host_io", memberName], args)), outTy, span);
		}
		return null;
	}

	static function lowerStdCall(
		memberName:String,
		args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		outTy:TType<RustTyExt>,
		span:IrSpan
	):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		if (memberName == "int" && args.length == 1) {
			return CoreAst.mkExpr(ECast(args[0], CoreAst.int32Type(), TCNumeric), outTy, span);
		}
		if (memberName == "string" && args.length == 1) {
			return CoreAst.mkExpr(ECall(TCTMethod(args[0], "to_string"), []), outTy, span);
		}
		if (memberName == "parseInt" && args.length == 1) {
			return CoreAst.mkExpr(EExt(REPathCall(["boring_rt", "parse_int"], args)), outTy, span);
		}
		if (memberName == "parseFloat" && args.length == 1) {
			return CoreAst.mkExpr(EExt(REPathCall(["boring_rt", "parse_float"], args)), outTy, span);
		}
		return null;
	}

	static function lowerMathCall(
		memberName:String,
		args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		outTy:TType<RustTyExt>,
		span:IrSpan
	):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		var unaryMethod = switch (memberName) {
			case "sin" | "cos" | "tan" | "asin" | "acos" | "atan" | "sqrt" | "abs" | "floor" | "ceil" | "round" | "exp":
				memberName;
			case "log": "ln";
			case "isNaN": "is_nan";
			case "isFinite": "is_finite";
			case _: null;
		};
		if (unaryMethod != null && args.length == 1) {
			return CoreAst.mkExpr(ECall(TCTMethod(args[0], unaryMethod), []), outTy, span);
		}
		var binaryMethod = switch (memberName) {
			case "min" | "max" | "atan2": memberName;
			case "pow": "powf";
			case _: null;
		};
		if (binaryMethod != null && args.length == 2) {
			return CoreAst.mkExpr(ECall(TCTMethod(args[0], binaryMethod), [args[1]]), outTy, span);
		}
		return null;
	}

	static function lowerInstanceStdCall(
		recvTy:IrType,
		recvExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		methodName:String,
		args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		outTy:TType<RustTyExt>,
		span:IrSpan
	):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		if (isArrayType(recvTy)) {
			return switch (methodName) {
				case "push" | "pop":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, methodName), args), outTy, span);
				case "copy":
					CoreAst.mkExpr(EExt(REClone(recvExpr)), outTy, span);
				case "slice" | "join" | "indexOf" | "concat":
					var helperArgs = [recvExpr];
					var i = 0;
					while (i < args.length) {
						helperArgs.push(args[i]);
						i = i + 1;
					}
					var fnName = switch (methodName) {
						case "indexOf": "array_index_of";
						case _: "array_" + methodName;
					};
					CoreAst.mkExpr(EExt(REPathCall(["boring_rt", fnName], helperArgs)), outTy, span);
				case _: null;
			};
		}
		if (isStringType(recvTy)) {
			return switch (methodName) {
				case "toLowerCase":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "to_lowercase"), []), outTy, span);
				case "toUpperCase":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "to_uppercase"), []), outTy, span);
				case "charAt" | "charCodeAt" | "substr" | "substring" | "indexOf" | "lastIndexOf" | "split":
					var helperArgs = [recvExpr];
					var i = 0;
					while (i < args.length) {
						helperArgs.push(args[i]);
						i = i + 1;
					}
					var fnName = switch (methodName) {
						case "charAt": "str_char_at";
						case "charCodeAt": "str_char_code_at";
						case "indexOf": "str_index_of";
						case "lastIndexOf": "str_last_index_of";
						case _: "str_" + methodName;
					};
					CoreAst.mkExpr(EExt(REPathCall(["boring_rt", fnName], helperArgs)), outTy, span);
				case _: null;
			};
		}
		if (isMapType(recvTy)) {
			var mapped = switch (methodName) {
				case "set": "insert";
				case "exists": "contains_key";
				case "get" | "remove": methodName;
				case _: null;
			};
			if (mapped != null) {
				return CoreAst.mkExpr(ECall(TCTMethod(recvExpr, mapped), args), outTy, span);
			}
		}
		if (isClassNamed(recvTy, "StringBuf") || isClassNamed(recvTy, "std.StringBuf")) {
			return switch (methodName) {
				case "add": CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "push_str"), args), outTy, span);
				case "addChar": CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "push"), args), outTy, span);
				case "toString": CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "to_string"), []), outTy, span);
				case _: null;
			};
		}
		if (isClassNamed(recvTy, "haxe.io.BytesBuffer") || isClassNamed(recvTy, "BytesBuffer")) {
			return switch (methodName) {
				case "addByte": CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "push"), args), outTy, span);
				case "add": CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "extend_from_slice"), args), outTy, span);
				case "getBytes": CoreAst.mkExpr(EExt(REClone(recvExpr)), outTy, span);
				case _: null;
			};
		}
		return null;
	}

	static function isLengthMethodReceiver(ty:IrType):Bool {
		return isArrayType(ty)
			|| isStringType(ty)
			|| isClassNamed(ty, "haxe.io.Bytes")
			|| isClassNamed(ty, "Bytes")
			|| isClassNamed(ty, "StringBuf")
			|| isClassNamed(ty, "std.StringBuf")
			|| isClassNamed(ty, "haxe.io.BytesBuffer")
			|| isClassNamed(ty, "BytesBuffer");
	}

	static function isArrayType(ty:IrType):Bool {
		return switch (ty) {
			case TClass(fullName, _): fullName == "Array" || fullName == "std.ReadOnlyArray";
			case TAbstract(fullName, _, _): fullName == "std.ReadOnlyArray";
			case _: false;
		};
	}

	static function isStringType(ty:IrType):Bool {
		return switch (ty) {
			case TString: true;
			case TClass(fullName, _): fullName == "String";
			case _: false;
		};
	}

	static function isMapType(ty:IrType):Bool {
		return switch (ty) {
			case TClass(fullName, _): fullName == "haxe.ds.StringMap" || fullName == "haxe.ds.IntMap" || fullName == "haxe.ds.HashMap";
			case TAbstract(fullName, _, _): fullName == "haxe.ds.Map" || fullName == "Map";
			case _: false;
		};
	}

	static function isClassNamed(ty:IrType, target:String):Bool {
		return switch (ty) {
			case TClass(fullName, _): fullName == target;
			case _: false;
		};
	}

	static function staticOwnerOf(target:IrExpr):Null<String> {
		return switch (target.kind) {
			case ETypeExpr(fullName): fullName;
			case _: null;
		};
	}

	static function lowerExprList(
		exprs:Array<IrExpr>,
		lowerExpr:IrExpr->TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		while (i < exprs.length) {
			out.push(lowerExpr(exprs[i]));
			i = i + 1;
		}
		return out;
	}

	static function shortNameOf(fullName:String):String {
		var dot = fullName.lastIndexOf(".");
		if (dot >= 0 && dot + 1 < fullName.length) {
			return fullName.substr(dot + 1);
		}
		return fullName;
	}
}
