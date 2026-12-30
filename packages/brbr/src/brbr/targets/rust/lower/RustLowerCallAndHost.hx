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
		ownership:SymbolOwnershipTable,
		?freeFuncNames:Map<String, Bool>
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
				var isIfaceRecv = switch (target.ty) {
					case TInterface(_, _): true;
					case _: false;
				};
				if (isIfaceRecv) {
					recvExpr = CoreAst.mkExpr(EExt(REBorrowCall(recvExpr, false)), recvExpr.ty, span);
				}
				return CoreAst.mkExpr(ECall(TCTMethod(recvExpr, RustImports.toSnakeCase(fieldName)), loweredArgs), outTy, span);
			case ELocal(v):
				if (freeFuncNames != null && freeFuncNames.exists(v.name)) {
					return CoreAst.mkExpr(ECall(TCTFreeFunc(RustImports.toSnakeCase(v.name), null), loweredArgs), outTy, span);
				}
				var calleeExpr = CoreAst.mkExpr(EIdent(RustImports.toSnakeCase(v.name)), lowerType(v.ty), callee.span);
				return lowerClosureCall(calleeExpr, loweredArgs, outTy, span);
			case ETypeExpr(fullName):
				if (fullName == "Err" || fullName == "err") {
					return CoreAst.mkExpr(ECall(TCTStaticMethod("Result", "Err"), loweredArgs), outTy, span);
				}
				if (fullName == "Ok" || fullName == "ok") {
					return CoreAst.mkExpr(ECall(TCTStaticMethod("Result", "Ok"), loweredArgs), outTy, span);
				}
				var callTarget = resolveStaticCallTarget(fullName, "new", ownership);
				return CoreAst.mkExpr(ECall(callTarget, loweredArgs), outTy, span);
			case _:
				var calleeExpr = lowerExpr(callee);
				return lowerClosureCall(calleeExpr, loweredArgs, outTy, span);
		}
	}

	static function lowerClosureCall(
		calleeExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		outTy:TType<RustTyExt>,
		span:IrSpan
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var boundArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		while (i < args.length) {
			var argName = "__arg" + Std.string(i);
			stmts.push(SLocal(argName, null, TMLet, args[i], span));
			boundArgs.push(CoreAst.mkExpr(EIdent(argName), args[i].ty, span));
			i = i + 1;
		}
		var effCallee = switch (calleeExpr.kind) {
			case EIdent(_): calleeExpr;
			case _:
				stmts.push(SLocal("__fn_rc", calleeExpr.ty, TMLet, calleeExpr, span));
				CoreAst.mkExpr(EIdent("__fn_rc"), calleeExpr.ty, span);
		};
		var borrowExpr = CoreAst.mkExpr(EExt(REBorrowCall(effCallee, true)), effCallee.ty, span);
		stmts.push(SLocal("__fn_guard", null, TMVar, borrowExpr, span));
		var guardIdent = CoreAst.mkExpr(EIdent("__fn_guard"), calleeExpr.ty, span);
		var callExpr = CoreAst.mkExpr(ECall(TCTClosure(guardIdent), boundArgs), outTy, span);
		return CoreAst.mkExpr(EBlockExpr(stmts, callExpr), outTy, span);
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
		if (resolvedName == "Array") {
			resolvedName = "Vec";
		}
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
		if (!isStatic) {
			var unwrapTargetTy = target.ty;
			while (true) {
				switch (unwrapTargetTy) {
					case TTypeRef(t): unwrapTargetTy = t;
					case TTypedef(_, _, _, t): unwrapTargetTy = t;
					case TNull(inner): unwrapTargetTy = inner;
					case _: break;
				}
			}
			switch (unwrapTargetTy) {
				case TAnon(_, anonFields):
					for (af in anonFields) {
						if (af.name == fieldName && af.isOptional) {
							switch (outTy) {
								case TTyNullable(_):
								case _: outTy = TTyNullable(outTy);
							}
							break;
						}
					}
				case _:
			}
		}
		var ownerFullName = staticOwnerOf(target);
		if (ownerFullName != null) {
			var resolvedOwner = resolveTypeName(ownerFullName, ownership);
			return CoreAst.mkExpr(EQualifiedIdent(resolvedOwner, fieldName), outTy, span);
		}
		var recvExpr = lowerExpr(target);
		if (fieldName == "length" && isStringType(target.ty)) {
			var recvRef = CoreAst.mkExpr(EExt(RERef(false, recvExpr)), CoreAst.stringType(), span);
			return CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "str_utf16_len"], [recvRef])), CoreAst.int32Type(), span);
		}
		if (fieldName == "length" && isLengthMethodReceiver(target.ty)) {
			var lenCall = CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "len"), []), outTy, span);
			return CoreAst.mkExpr(ECast(lenCall, CoreAst.int32Type(), TCNumeric), outTy, span);
		}
		return CoreAst.mkExpr(EField(recvExpr, RustImports.toSnakeCase(fieldName)), outTy, span);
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
		var usizeTy:TType<RustTyExt> = TTyNamed("usize", "usize", []);
		var usizeIdx = CoreAst.mkExpr(ECast(idxExpr, usizeTy, TCNumeric), usizeTy, index.span);
		return CoreAst.mkExpr(EIndex(recvExpr, usizeIdx), lowerType(elemTy), span);
	}

	public static function lowerArrayDecl(
		elements:Array<IrExpr>,
		arrTy:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		lowerType:IrType->TType<RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var rArrTy = lowerType(arrTy);
		if (elements.length == 1) {
			switch (elements[0].kind) {
				case ERangeFor(iterVar, startExpr, endExpr, body):
					var arrName = "__comp_arr";
					var arrIdent = CoreAst.mkExpr(EIdent(arrName), rArrTy, span);
					var initStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt> = SLocal(
						arrName,
						rArrTy,
						TMVar,
						CoreAst.mkExpr(EExt(REPathCall(["Vec", "new"], [])), rArrTy, span),
						span
					);
					var pushBody = buildCompPushStmt(arrIdent, body, lowerExpr, span);
					var loopStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt> = SForRange(
						RustImports.toSnakeCase(iterVar.name),
						lowerExpr(startExpr),
						lowerExpr(endExpr),
						false,
						[pushBody],
						elements[0].span
					);
					return CoreAst.mkExpr(EBlockExpr([initStmt, loopStmt], arrIdent), rArrTy, span);
				case _:
			}
		}
		return CoreAst.mkExpr(EExt(REVecMacro(lowerExprList(elements, lowerExpr))), rArrTy, span);
	}

	static function buildCompPushStmt(
		arrIdent:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		body:IrExpr,
		lowerExpr:IrExpr->TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		span:IrSpan
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (body.kind) {
			case EIf(cond, thenB, null):
				SIf(lowerExpr(cond), [buildCompPushStmt(arrIdent, thenB, lowerExpr, body.span)], null, body.span);
			case EBlock(stmts) if (stmts.length == 1):
				buildCompPushStmt(arrIdent, stmts[0], lowerExpr, body.span);
			case _:
				SExpr(CoreAst.mkExpr(ECall(TCTMethod(arrIdent, "push"), [lowerExpr(body)]), CoreAst.unitType(), body.span), body.span);
		};
	}

	public static function lowerObjectDecl(
		typeId:Int,
		fields:Array<IrObjectField>,
		objTy:IrType,
		span:IrSpan,
		lowerExpr:IrExpr->TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		lowerType:IrType->TType<RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var unwrapTy = objTy;
		while (true) {
			switch (unwrapTy) {
				case TTypeRef(target): unwrapTy = target;
				case TTypedef(_, _, _, target): unwrapTy = target;
				case _: break;
			}
		}
		var optFieldMap = new Map<String, IrType>();
		switch (unwrapTy) {
			case TAnon(_, anonFields):
				for (af in anonFields) {
					if (af.isOptional) {
						optFieldMap.set(RustImports.toSnakeCase(af.name), af.ty);
					}
				}
			case _:
		}
		var loweredFields:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
		var present = new Map<String, Bool>();
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			var snake = RustImports.toSnakeCase(f.name);
			present.set(snake, true);
			var lv = lowerExpr(f.expr);
			var optAfTy = optFieldMap.get(snake);
			if (optAfTy != null) {
				var alreadyOpt = switch (lv.ty) {
					case TTyNullable(_): true;
					case _: false;
				};
				var alreadyWrapped = switch (lv.kind) {
					case ELit(TLNull): true;
					case EIdent("None"): true;
					case ECall(TCTFreeFunc("Some", _), _): true;
					case EExt(REPathCall(["Some"], _)): true;
					case EExt(REPathCall(["Option", "Some"], _)): true;
					case EExt(REPathCall(["Default", "default"], _)): true;
					case _: false;
				};
				if (!alreadyOpt && !alreadyWrapped) {
					var innerTy = lv.ty != null ? lv.ty : lowerType(optAfTy);
					lv = CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [lv]), TTyNullable(innerTy), span);
				}
			}
			loweredFields.push({
				name: snake,
				value: lv
			});
			i = i + 1;
		}
		for (afSnake in optFieldMap.keys()) {
			if (!present.exists(afSnake)) {
				present.set(afSnake, true);
				var afTy = optFieldMap.get(afSnake);
				var optTy = lowerType(afTy);
				switch (optTy) {
					case TTyNullable(_):
					case _: optTy = TTyNullable(optTy);
				}
				loweredFields.push({
					name: afSnake,
					value: CoreAst.mkExpr(EExt(REPathCall(["Default", "default"], [])), optTy, span)
				});
			}
		}
		var loweredObjTy = lowerType(objTy);
		var typeName = switch (loweredObjTy) {
			case TTyNamed(_, shortName, _) if (shortName.length > 0 && shortName != "Value"): shortName;
			case _: "Anon_" + Std.string(typeId);
		};
		return CoreAst.mkExpr(EExt(REStructLit(typeName, loweredFields, null)), loweredObjTy, span);
	}

	public static function resolveStaticCallTarget(
		ownerFullName:String,
		memberName:String,
		ownership:SymbolOwnershipTable
	):TCallTarget<RustStmtExt, RustExprExt, RustTyExt> {
		var fullCallName = ownerFullName + "." + memberName;
		var safeMember = memberName == "new" ? "new" : RustImports.toSnakeCase(memberName);
		var topLevel = ownership.resolveTopLevelFunc(fullCallName);
		if (topLevel != null) {
			return TCTFreeFunc(RustImports.toSnakeCase(topLevel.fnName), null);
		}
		var owner = ownership.ownerOf(ownerFullName);
		if (owner != null) {
			return switch (owner) {
				case SOExtern(_, targetSymbol):
					TCTStaticMethod(targetSymbol, safeMember);
				case SORuntimeBuiltin(_),
					SOStdGuaranteed(_),
					SOTestResident(_),
					SOUserModule(_),
					SOTopLevelFunc(_, _):
					TCTStaticMethod(shortNameOf(ownerFullName), safeMember);
			};
		}
		return TCTStaticMethod(shortNameOf(ownerFullName), safeMember);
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
		if ((ownerFullName == "haxe.Log" || ownerFullName == "Log") && memberName == "trace" && args.length >= 1) {
			return CoreAst.mkExpr(EExt(REPathCall(["println!"], [
				CoreAst.mkExpr(ELit(TLString("{}")), CoreAst.stringType(), span),
				args[0]
			])), outTy, span);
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
				return CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", fnName], args)), outTy, span);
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
			var sArg = switch (args[0].kind) {
				case ECast(inner, TTyScalar(TSInt32), TCNumeric) if (switch (inner.kind) {
					case ECall(TCTMethod(_, "round" | "floor" | "ceil"), []): true;
					case _: false;
				}):
					CoreAst.mkExpr(ECast(inner, TTyScalar(TSInt64), TCNumeric), TTyScalar(TSInt64), args[0].span);
				case _: args[0];
			};
			return CoreAst.mkExpr(ECall(TCTMethod(sArg, "to_string"), []), outTy, span);
		}
		if (memberName == "parseInt" && args.length == 1) {
			return CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "parse_int"], args)), outTy, span);
		}
		if (memberName == "parseFloat" && args.length == 1) {
			return CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "parse_float"], args)), outTy, span);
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
			var a0 = args[0];
			var f64Ty = switch (outTy) {
				case TTyFloat(b, r): TTyFloat(b, r);
				case _: switch (a0.ty) {
					case TTyFloat(b, r): TTyFloat(b, r);
					case _: TTyFloat(64, bir.IrTypes.FloatRole.FRNone);
				};
			};
			var isIntExpr = switch (a0.kind) {
				case ELit(TLInt(_, _, _)): true;
				case _: a0.ty != null && switch (a0.ty) {
					case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
					case _: false;
				};
			};
			if (isIntExpr) {
				if (unaryMethod == "floor" || unaryMethod == "ceil" || unaryMethod == "round") {
					return switch (outTy) {
						case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): a0;
						case _: CoreAst.mkExpr(ECast(a0, outTy, TCNumeric), outTy, span);
					};
				}
				a0 = CoreAst.mkExpr(ECast(a0, f64Ty, TCNumeric), f64Ty, a0.span);
			}
			var callExpr = CoreAst.mkExpr(ECall(TCTMethod(a0, unaryMethod), []), f64Ty, span);
			if (unaryMethod == "is_nan" || unaryMethod == "is_finite") {
				return CoreAst.mkExpr(ECall(TCTMethod(a0, unaryMethod), []), outTy, span);
			}
			var outIsInt = switch (outTy) {
				case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
				case _: false;
			};
			if (outIsInt) {
				return CoreAst.mkExpr(ECast(callExpr, outTy, TCNumeric), outTy, span);
			}
			return CoreAst.mkExpr(ECall(TCTMethod(a0, unaryMethod), []), outTy, span);
		}
		var binaryMethod = switch (memberName) {
			case "min" | "max" | "atan2": memberName;
			case "pow": "powf";
			case _: null;
		};
		if (binaryMethod != null && args.length == 2) {
			var a0 = args[0];
			var a1 = args[1];
			if (binaryMethod == "min" || binaryMethod == "max") {
				var outIsFloat = outTy == null || switch (outTy) {
					case TTyFloat(_, _): true;
					case _: false;
				};
				if (outIsFloat) {
					var f64Ty = switch (outTy) {
						case TTyFloat(b, r): TTyFloat(b, r);
						case _: switch (a0.ty) {
							case TTyFloat(b, r): TTyFloat(b, r);
							case _: TTyFloat(64, bir.IrTypes.FloatRole.FRNone);
						};
					};
					var fa0 = switch (a0.ty) {
						case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): CoreAst.mkExpr(ECast(a0, f64Ty, TCNumeric), f64Ty, a0.span);
						case _: a0;
					};
					var fa1 = switch (a1.ty) {
						case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): CoreAst.mkExpr(ECast(a1, f64Ty, TCNumeric), f64Ty, a1.span);
						case _: a1;
					};
					return CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "math_" + binaryMethod], [fa0, fa1])), outTy, span);
				}
			}
			if (binaryMethod == "powf" || binaryMethod == "atan2") {
				var f64Ty = switch (outTy) {
					case TTyFloat(b, r): TTyFloat(b, r);
					case _: switch (a0.ty) {
						case TTyFloat(b, r): TTyFloat(b, r);
						case _: TTyFloat(64, bir.IrTypes.FloatRole.FRNone);
					};
				};
				var isIntExpr = function(ex:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
					return switch (ex.kind) {
						case ELit(TLInt(_, _, _)): true;
						case _: ex.ty != null && switch (ex.ty) {
							case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
							case _: false;
						};
					};
				};
				if (isIntExpr(a0)) a0 = CoreAst.mkExpr(ECast(a0, f64Ty, TCNumeric), f64Ty, a0.span);
				if (isIntExpr(a1)) a1 = CoreAst.mkExpr(ECast(a1, f64Ty, TCNumeric), f64Ty, a1.span);
			}
			return CoreAst.mkExpr(ECall(TCTMethod(a0, binaryMethod), [a1]), outTy, span);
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
				case "join" if (args.length == 1):
					var sepArg = switch (args[0].kind) {
						case ELit(TLString(_)): args[0];
						case _: CoreAst.mkExpr(EExt(RERef(false, args[0])), args[0].ty, span);
					};
					var isStringVec = switch (recvExpr.ty) {
						case TTyArray(TTyScalar(TSString), _): true;
						case TTyExt(RTRef(_, _, TTyArray(TTyScalar(TSString), _))): true;
						case _: false;
					};
					if (isStringVec) {
						CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "join"), [sepArg]), outTy, span);
					} else {
						var refRecv = switch (recvExpr.ty) {
							case TTyExt(RTRef(_, _, _)): recvExpr;
							case _: CoreAst.mkExpr(EExt(RERef(false, recvExpr)), TTyExt(RTRef(false, null, recvExpr.ty)), span);
						};
						CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "vec_join_display"], [refRecv, sepArg])), outTy, span);
					}
				case "splice" if (args.length == 2):
					var mutRecv = CoreAst.mkExpr(EExt(RERef(true, recvExpr)), TTyExt(RTRef(true, null, recvExpr.ty)), span);
					CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "array_splice"], [mutRecv, args[0], args[1]])), outTy, span);
				case "slice" if (args.length == 1):
					var maxEnd = CoreAst.mkExpr(ELit(TLInt("2147483647", 32, true)), CoreAst.int32Type(), span);
					CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "array_slice"], [recvExpr, args[0], maxEnd])), outTy, span);
				case "slice" | "indexOf" | "concat":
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
					CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", fnName], helperArgs)), outTy, span);
				case _: null;
			};
		}
		if (isStringType(recvTy)) {
			return switch (methodName) {
				case "toLowerCase":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "to_lowercase"), []), outTy, span);
				case "toUpperCase":
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "to_uppercase"), []), outTy, span);
				case "substr" if (args.length == 1 || args.length == 2):
					if (args.length == 2) {
						CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "str_substr"], [recvExpr, args[0], args[1]])), outTy, span);
					} else {
						CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "str_substr_from"], [recvExpr, args[0]])), outTy, span);
					}
				case "indexOf" if (args.length == 1 || args.length == 2):
					var needleArg = switch (args[0].kind) {
						case ELit(TLString(_)): args[0];
						case _: CoreAst.mkExpr(ECall(TCTMethod(args[0], "as_str"), []), TTyExt(RTRef(false, null, TTyNamed("str", "str", []))), span);
					};
					var refRecv = switch (recvExpr.ty) {
						case TTyExt(RTRef(_, _, _)): recvExpr;
						case _: CoreAst.mkExpr(EExt(RERef(false, recvExpr)), TTyExt(RTRef(false, null, recvExpr.ty)), span);
					};
					if (args.length == 2) {
						CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "str_index_of_from"], [refRecv, needleArg, args[1]])), outTy, span);
					} else {
						CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "str_index_of"], [refRecv, needleArg])), outTy, span);
					}
				case "split" if (args.length == 1):
					var delimArg = switch (args[0].kind) {
						case ELit(TLString(_)): args[0];
						case _: CoreAst.mkExpr(ECall(TCTMethod(args[0], "as_str"), []), TTyExt(RTRef(false, null, TTyNamed("str", "str", []))), span);
					};
					CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "str_split"], [recvExpr, delimArg])), outTy, span);
				case "charAt" | "charCodeAt" | "substring" | "lastIndexOf":
					var helperArgs = [recvExpr];
					var i = 0;
					while (i < args.length) {
						helperArgs.push(args[i]);
						i = i + 1;
					}
					var fnName = switch (methodName) {
						case "charAt": "str_char_at";
						case "charCodeAt": "str_char_code_at";
						case "lastIndexOf": args.length >= 2 ? "str_last_index_of_from" : "str_last_index_of";
						case _: "str_" + methodName;
					};
					CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", fnName], helperArgs)), outTy, span);
				case _: null;
			};
		}
		if (isMapType(recvTy)) {
			return switch (methodName) {
				case "set" if (args.length == 2):
					var keyExpr = isClassNamed(recvTy, "haxe.ds.StringMap")
						? CoreAst.mkExpr(ECall(TCTMethod(args[0], "to_string"), []), CoreAst.stringType(), span)
						: args[0];
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "insert"), [keyExpr, args[1]]), outTy, span);
				case "get" if (args.length == 1):
					var refKey = switch (args[0].kind) {
						case ELit(TLString(_)): args[0];
						case _: CoreAst.mkExpr(EExt(RERef(false, args[0])), args[0].ty, span);
					};
					var getCall = CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "get"), [refKey]), outTy, span);
					CoreAst.mkExpr(ECall(TCTMethod(getCall, "cloned"), []), outTy, span);
				case "exists" if (args.length == 1):
					var refKey = switch (args[0].kind) {
						case ELit(TLString(_)): args[0];
						case _: CoreAst.mkExpr(EExt(RERef(false, args[0])), args[0].ty, span);
					};
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "contains_key"), [refKey]), outTy, span);
				case "remove" if (args.length == 1):
					var refKey = switch (args[0].kind) {
						case ELit(TLString(_)): args[0];
						case _: CoreAst.mkExpr(EExt(RERef(false, args[0])), args[0].ty, span);
					};
					var rmCall = CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "remove"), [refKey]), outTy, span);
					CoreAst.mkExpr(ECall(TCTMethod(rmCall, "is_some"), []), CoreAst.boolType(), span);
				case _: null;
			};
		}
		if (isClassNamed(recvTy, "StringBuf") || isClassNamed(recvTy, "std.StringBuf")) {
			return switch (methodName) {
				case "add": CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "push_str"), args), outTy, span);
				case "addChar" if (args.length == 1):
					var mutBuf = CoreAst.mkExpr(EExt(RERef(true, recvExpr)), recvExpr.ty, span);
					CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "string_buf_add_char"], [mutBuf, args[0]])), outTy, span);
				case "toString": CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "to_string"), []), outTy, span);
				case _: null;
			};
		}
		if (isClassNamed(recvTy, "haxe.io.BytesBuffer") || isClassNamed(recvTy, "BytesBuffer")) {
			return switch (methodName) {
				case "addByte" if (args.length == 1):
					var u8Ty:TType<RustTyExt> = TTyNamed("u8", "u8", []);
					var byteArg = CoreAst.mkExpr(ECast(args[0], u8Ty, TCNumeric), u8Ty, span);
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "push"), [byteArg]), outTy, span);
				case "add" if (args.length == 1):
					var refArg = switch (args[0].kind) {
						case EExt(RERef(_, _)): args[0];
						case _: CoreAst.mkExpr(EExt(RERef(false, args[0])), args[0].ty, span);
					};
					CoreAst.mkExpr(ECall(TCTMethod(recvExpr, "extend_from_slice"), [refArg]), outTy, span);
				case "getBytes": CoreAst.mkExpr(EExt(REClone(recvExpr)), outTy, span);
				case _: null;
			};
		}
		if (isClassNamed(recvTy, "haxe.io.Bytes") || isClassNamed(recvTy, "Bytes")) {
			return switch (methodName) {
				case "get" if (args.length == 1):
					var usizeTy:TType<RustTyExt> = TTyNamed("usize", "usize", []);
					var idx = CoreAst.mkExpr(ECast(args[0], usizeTy, TCNumeric), usizeTy, span);
					var elem = CoreAst.mkExpr(EIndex(recvExpr, idx), TTyNamed("u8", "u8", []), span);
					CoreAst.mkExpr(ECast(elem, CoreAst.int32Type(), TCNumeric), CoreAst.int32Type(), span);
				case "set" if (args.length == 2):
					var usizeTy:TType<RustTyExt> = TTyNamed("usize", "usize", []);
					var u8Ty:TType<RustTyExt> = TTyNamed("u8", "u8", []);
					var idx = CoreAst.mkExpr(ECast(args[0], usizeTy, TCNumeric), usizeTy, span);
					var val = CoreAst.mkExpr(ECast(args[1], u8Ty, TCNumeric), u8Ty, span);
					var slot = CoreAst.mkExpr(EIndex(recvExpr, idx), u8Ty, span);
					CoreAst.mkExpr(EBlockExpr([SAssign(slot, null, val, span)], CoreAst.mkExpr(ETupleLit([]), CoreAst.unitType(), span)), outTy, span);
				case "getString" if (args.length == 2):
					var refRecv = CoreAst.mkExpr(EExt(RERef(false, recvExpr)), recvExpr.ty, span);
					CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "bytes_get_string"], [refRecv, args[0], args[1]])), outTy, span);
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
			case TClass(fullName, _): fullName == "haxe.ds.StringMap" || fullName == "haxe.ds.IntMap" || fullName == "haxe.ds.HashMap" || fullName == "std.HashMap" || fullName == "HashMap" || fullName == "std.collections.HashMap";
			case TAbstract(fullName, _, _): fullName == "haxe.ds.Map" || fullName == "Map" || fullName == "std.Map";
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
			case ELocal(v):
				switch (v.ty) {
					case TTypeRef(TClass(fullName, _)): fullName;
					case TTypeRef(TEnum(fullName, _)): fullName;
					case TTypeRef(TAbstract(fullName, _)): fullName;
					case _: null;
				}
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
