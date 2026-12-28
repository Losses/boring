package brbr.targets.rust.ast;

import brbr.printer.PrecedenceTable;
import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.rust.RustImports;
import brbr.targets.rust.ast.RustExt;
import brbr.targets.rust.ast.RustPrintContext;

class RustPrinterExpr {

	static function isOwnedLocalStructField(ctx:RustPrintContext, e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EField(recv, name):
				switch (recv.kind) {
					case EIdent(id) if (id != "self" && name != "length" && !ctx.borrowedImmutParams.exists(id) && !ctx.borrowedMutParams.exists(id) && !ctx.refLocals.exists(id)):
						var isOwnedNamed = recv.ty != null && switch (recv.ty) {
							case TTyNamed(_, _, _): true;
							case _: false;
						};
						if (!isOwnedNamed) return false;
						!isBoxedSelfField(ctx, structNameOfType(recv.ty), name);
					case _: false;
				}
			case _: false;
		};
	}

	public static function printReturnExpr(ctx:RustPrintContext, expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):String {
		if (isOwnedLocalStructField(ctx, expr)) {
			return printLValueExpr(ctx, expr);
		}
		switch (expr.kind) {
			case ECall(TCTFreeFunc(fnName, _), args) if (args.length == 1 && (fnName == "Some" || fnName == "Ok" || fnName == "Err") && isOwnedLocalStructField(ctx, args[0])):
				return fnName + "(" + printLValueExpr(ctx, args[0]) + ")";
			case _:
		}
		return printRootExpr(ctx, expr);
	}

	public static function collectNarrowedOptionBindings(pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, out:Array<String>):Void {
		switch (pat) {
			case PEnum("Option", "Some", [PBind(name, _)]):
				if (name != "_" && out.indexOf(name) < 0) out.push(name);
			case _:
		}
	}

	public static function pushNarrowedOptions(ctx:RustPrintContext, names:Array<String>):Array<String> {
		var added:Array<String> = [];
		for (n in names) {
			if (!ctx.narrowedOptionNames.exists(n)) {
				ctx.narrowedOptionNames.set(n, true);
				added.push(n);
			}
		}
		return added;
	}

	public static function popNarrowedOptions(ctx:RustPrintContext, added:Array<String>):Void {
		for (n in added) {
			ctx.narrowedOptionNames.remove(n);
		}
	}

	public static function pushMutRefNarrowedOptions(ctx:RustPrintContext, names:Array<String>):Array<String> {
		var added:Array<String> = [];
		for (n in names) {
			if (!ctx.mutRefNarrowedOptions.exists(n)) {
				ctx.mutRefNarrowedOptions.set(n, true);
				added.push(n);
			}
		}
		return added;
	}

	public static function popMutRefNarrowedOptions(ctx:RustPrintContext, added:Array<String>):Void {
		for (n in added) {
			ctx.mutRefNarrowedOptions.remove(n);
		}
	}

	public static function collectPatternBindings(pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, out:Array<String>):Void {
		RustExt.RustPatternUtil.collectPatternBindings(pat, out);
	}

	public static function shadowBorrowedParams(ctx:RustPrintContext, names:Array<String>):RustPrintContext.ShadowedBorrowedParams {
		return ctx.shadowBorrowedParams(names);
	}

	public static function restoreBorrowedParams(ctx:RustPrintContext, saved:RustPrintContext.ShadowedBorrowedParams):Void {
		ctx.restoreBorrowedParams(saved);
	}

	static function isKnownCopyScalar(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyScalar(TSBool | TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64 | TSChar): true;
			case TTyFloat(_, _): true;
			case _: false;
		};
	}

	static function collectSimpleIdents(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Array<String> {
		var out:Array<String> = [];
		switch (e.kind) {
			case EIdent(id) if (!isKnownCopyScalar(e.ty)):
				out.push(id);
			case EExt(REStructLit(_, fields, _)):
				for (f in fields) {
					for (id in collectSimpleIdents(f.value)) {
						if (out.indexOf(id) < 0) out.push(id);
					}
				}
			case _:
		}
		return out;
	}

	static function isBoxedSelfField(ctx:RustPrintContext, structName:String, fieldName:String):Bool {
		if (ctx.boxedSelfFields.length == 0 || structName == null || structName == "") return false;
		var resolved = structName == "Self" ? ctx.currentStructName : structName;
		return ctx.boxedSelfFields.indexOf(resolved + "." + fieldName) >= 0;
	}

	static function structNameOfType(ty:Null<TType<RustTyExt>>):String {
		if (ty == null) return "";
		return switch (ty) {
			case TTyNamed(_, name, _): name;
			case TTyExt(RTRef(_, _, inner)): structNameOfType(inner);
			case _: "";
		};
	}

	public static function printRootExpr(ctx:RustPrintContext, expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):String {
		return printExpr(ctx, expr, PSRoot, null, null);
	}

	public static function printCondExpr(ctx:RustPrintContext, expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):String {
		return printExpr(ctx, expr, PSCond, null, null);
	}

	public static function printExpr(ctx:RustPrintContext, 
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		?side:PrintSide,
		?parentOp:PrecOp,
		?parentUnOp:TUnOp
	):String {
		var effSide:PrintSide = side == null ? PSRoot : side;
		var raw = printExprRaw(ctx, expr);
		if (parentOp == null) {
			return switch (effSide) {
				case PSCond:
					if (isStructLit(expr)) "(" + raw + ")" else raw;
				case PSCallee:
					if (isClosureOrBlock(expr)) "(" + raw + ")" else raw;
				case PSReceiver:
					var childOp = exprPrecOp(expr);
					var parentEntry = PrecedenceTable.lookup(TTRust, POPostfix);
					var childEntry = PrecedenceTable.lookup(TTRust, childOp);
					if (PrecedenceTable.needsParens(
						TTRust,
						parentEntry,
						POPostfix,
						childEntry,
						childOp,
						PSReceiver,
						isClosureOrBlock(expr),
						isStructLit(expr),
						false,
						null,
						childUnOpOf(expr)
					)) {
						"(" + raw + ")";
					} else {
						raw;
					}
				case PSRoot | PSArg | PSLambdaBody | PSLeft | PSRight | PSOperand:
					raw;
			};
		}
		var childOp = exprPrecOp(expr);
		var parentEntry = PrecedenceTable.lookup(TTRust, parentOp);
		var childEntry = PrecedenceTable.lookup(TTRust, childOp);
		var wrap = PrecedenceTable.needsParens(
			TTRust,
			parentEntry,
			parentOp,
			childEntry,
			childOp,
			effSide,
			isClosureOrBlock(expr),
			isStructLit(expr),
			false,
			parentUnOp,
			childUnOpOf(expr)
		);
		return wrap ? "(" + raw + ")" : raw;
	}


	static function isDirectPlaceExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EIdent(_): true;
			case EField(recv, _): isDirectPlaceExpr(recv);
			case EIndex(recv, _): isDirectPlaceExpr(recv);
			case EExt(REDeref(inner)): isDirectPlaceExpr(inner);
			case _: false;
		};
	}

	static function hasBoxedSelfField(ctx:RustPrintContext, e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EField(recv, name): isBoxedSelfField(ctx, structNameOfType(recv.ty), name) || hasBoxedSelfField(ctx, recv);
			case EIndex(recv, _): hasBoxedSelfField(ctx, recv);
			case EExt(REDeref(inner)): hasBoxedSelfField(ctx, inner);
			case _: false;
		};
	}

	static function isUnreachableCall(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case ECall(TCTFreeFunc("unreachable!", _), []): true;
			case EExt(REPathCall(["unreachable!"], [])): true;
			case _: false;
		};
	}

	static function rootIdentOfPlace(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		return switch (e.kind) {
			case EIdent(id): id;
			case EField(r, _): rootIdentOfPlace(r);
			case EIndex(r, _): rootIdentOfPlace(r);
			case EExt(REDeref(inner)): rootIdentOfPlace(inner);
			case _: null;
		};
	}

	static function isMutSelfMethodForOptionUnwrap(recvTy:Null<TType<RustTyExt>>, name:String):Bool {
		if (brbr.targets.rust.passes.RustMutInferPass.isMutatingMethod(name)) return true;
		var sn = structNameOfType(recvTy);
		if (sn != "") {
			return brbr.targets.rust.passes.RustMutInferPass.mutSelfMethods.exists(sn + "." + name);
		}
		return brbr.targets.rust.passes.RustMutInferPass.isAnyMutSelfMethodName(name);
	}

	static function extractOptionUnwrapPlace(ctx:RustPrintContext, 
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):Null<{place:TExpr<RustStmtExt, RustExprExt, RustTyExt>, bindName:String, enumPrefix:String}> {
		return switch (e.kind) {
			case EExt(REMatchArm({kind: EExt(REClone(ci))}, arms)) if (arms.length == 2 && isDirectPlaceExpr(ci) && !hasBoxedSelfField(ctx, ci)):
				var someArm:Null<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = null;
				var noneArm:Null<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = null;
				for (a in arms) {
					if (a.guard != null) return null;
					switch (a.pat) {
						case PEnum("Option" | "", "Some", [PBind(_, _)]): someArm = a;
						case PEnum("Option" | "", "None", []): noneArm = a;
						case _: return null;
					}
				}
				if (someArm == null || noneArm == null || !isUnreachableCall(noneArm.value)) return null;
				switch (someArm.pat) {
					case PEnum(ep, "Some", [PBind(bn, _)]):
						switch (someArm.value.kind) {
							case EIdent(vn) if (vn == bn):
								{place: ci, bindName: bn, enumPrefix: ep == "" ? "" : ep + "::"};
							case _: null;
						}
					case _: null;
				}
			case _: null;
		};
	}

	public static function printLValueExpr(ctx:RustPrintContext, expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):String {
		var prev = ctx.inLValue;
		ctx.inLValue = true;
		var s = printRootExpr(ctx, expr);
		ctx.inLValue = prev;
		return s;
	}

	static function resolveOptWbTarget(ctx:RustPrintContext, arg:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<{ exprStr:String, lhsStr:String, outerLhs:Null<String> }> {
		var inner:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = switch (arg.kind) {
			case EExt(RERef(true, {kind: ECall(TCTFreeFunc("Some" | "Option::Some", _), [optInner])})): optInner;
			case EExt(RERef(true, {kind: EExt(REStructLit("Option::Some", [{value: optInner}], null))})): optInner;
			case _: null;
		};
		if (inner == null) return null;
		var target = switch (inner.kind) {
			case EExt(REClone(ci)): ci;
			case _: inner;
		};
		return switch (target.kind) {
			case EIdent(id):
				if (ctx.borrowedImmutParams.exists(id)) {
					null;
				} else if (ctx.borrowedMutParams.exists(id) || ctx.mutRefNarrowedOptions.exists(id)) {
					var s = printLValueExpr(ctx, target);
					{ exprStr: s, lhsStr: "*" + s, outerLhs: null };
				} else if (ctx.narrowedOptionNames.exists(id)) {
					var s = printLValueExpr(ctx, target);
					var outerLhs = ctx.mutOptLetElseOuter.exists(id) ? ctx.mutOptLetElseOuter.get(id) : null;
					{ exprStr: s, lhsStr: s, outerLhs: outerLhs };
				} else {
					null;
				}
			case EField(recv, _) if (!hasBoxedSelfField(ctx, target) && isDirectPlaceExpr(recv)):
				var rootId:Null<String> = null;
				var cur = recv;
				while (cur != null) {
					switch (cur.kind) {
						case EIdent(id): rootId = id; cur = null;
						case EField(r, _): cur = r;
						case _: cur = null;
					}
				}
				if (rootId == null || ctx.borrowedImmutParams.exists(rootId) || (rootId == "self" && ctx.inImmutSelfMethod)) {
					null;
				} else {
					var s = printLValueExpr(ctx, target);
					{ exprStr: s, lhsStr: s, outerLhs: null };
				}
			case _: null;
		};
	}

	static function isF64Type(ty:TType<RustTyExt>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyFloat(64, _): true;
			case TTyNamed(_, "f64", _): true;
			case _: false;
		};
	}

	static function isIntLit(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (expr.kind) {
			case ELit(TLInt(_, _, _)): true;
			case _: false;
		};
	}

	static function isKnownNonCopyType(ty:TType<RustTyExt>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TTyScalar(TSString | TSBytes): true;
			case TTyNamed(_, name, _):
				switch (name) {
					case "i8" | "i16" | "i32" | "i64" | "i128" | "isize"
						| "u8" | "u16" | "u32" | "u64" | "u128" | "usize"
						| "f32" | "f64" | "bool" | "char" | "()" | "TiqianFloat": false;
					case _: true;
				}
			case TTyArray(_, _): true;
			case TTyNullable(inner): isKnownNonCopyType(inner);
			case _: false;
		};
	}

	static function printIfExpr(ctx:RustPrintContext, 
		cond:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		thenExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		elseExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):String {
		var thenStr = printRootExpr(ctx, thenExpr);
		var elseStr = printRootExpr(ctx, elseExpr);
		switch (cond.kind) {
			case ECall(TCTMethod(recv, "is_some"), []):
				switch (recv.kind) {
					case EField(_, _) | EIdent(_):
						var recvStr = printExpr(ctx, recv, PSReceiver, POPostfix, null);
						if (StringTools.endsWith(recvStr, ".clone()")) {
							recvStr = recvStr.substr(0, recvStr.length - ".clone()".length);
						}
						if (thenStr.indexOf(recvStr + ".clone()") >= 0) {
							var replaced = StringTools.replace(thenStr, recvStr + ".clone()", "__v");
							return "match " + recvStr + ".clone() { Some(__v) => " + replaced + ", None => " + elseStr + " }";
						}
					case _:
				}
			case _:
		}
		var thenIsOpt = thenExpr.ty != null && switch (thenExpr.ty) { case TTyNullable(_): true; case _: false; };
		var elseIsOpt = elseExpr.ty != null && switch (elseExpr.ty) { case TTyNullable(_): true; case _: false; };
		if (thenStr == "None" && elseStr != "None" && !elseIsOpt && !StringTools.startsWith(elseStr, "Some(") && !StringTools.startsWith(elseStr, "if ")) {
			elseStr = "Some(" + elseStr + ")";
		} else if (elseStr == "None" && thenStr != "None" && !thenIsOpt && !StringTools.startsWith(thenStr, "Some(") && !StringTools.startsWith(thenStr, "if ")) {
			thenStr = "Some(" + thenStr + ")";
		}
		var condStr = printCondExpr(ctx, cond);
		if (cond.ty != null && (switch (cond.ty) {
			case TTyNullable(TTyScalar(TSBool)): true;
			case TTyExt(RTRef(_, _, TTyNullable(TTyScalar(TSBool)))): true;
			case _: false;
		})) {
			condStr = "matches!(" + condStr + ", Some(true))";
		}
		return "if " + condStr + " { " + thenStr + " } else { " + elseStr + " }";
	}

	static function printExprRaw(ctx:RustPrintContext, expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):String {
		return switch (expr.kind) {
			case ELit(lit):
				printLit(lit);
			case EIdent(name):
				var staticAlias = ctx.lazyLockStaticMap.get(name);
				if (staticAlias != null && name != staticAlias) {
					"(*" + staticAlias + ").clone()";
				} else {
					name;
				}
			case EQualifiedIdent(qualifier, name):
				if (qualifier == "Math" && name == "NaN") {
					"f64::NAN";
				} else if (qualifier == "Math" && name == "POSITIVE_INFINITY") {
					"f64::INFINITY";
				} else if (qualifier == "Math" && name == "NEGATIVE_INFINITY") {
					"f64::NEG_INFINITY";
				} else if (qualifier == "Math" && name == "PI") {
					"std::f64::consts::PI";
				} else if (qualifier == "SortedTable") {
					var mapped = switch (name) {
						case "map_builder" | "mapBuilder": "sorted_table_map_builder";
						case "set_builder" | "setBuilder": "sorted_table_set_builder";
						case "compare_strings" | "compareStrings": "sorted_table_compare_strings";
						case "compare_ints" | "compareInts": "sorted_table_compare_ints";
						case _: name;
					};
					"crate::runtime::sorted_table::SortedTable::" + mapped;
				} else {
					var qIsStr = expr.ty != null && switch (expr.ty) {
						case TTyScalar(TSString): true;
						case _: false;
					};
					qIsStr ? qualifier + "::" + name + ".to_string()" : qualifier + "::" + name;
				}
			case EField(recv, name):
				var prevLV = ctx.inLValue;
				var effRecv = switch (recv.kind) {
					case EExt(REClone(clonedInner)) if (isDirectPlaceExpr(clonedInner) && !hasBoxedSelfField(ctx, clonedInner)): clonedInner;
					case _: recv;
				};
				var isArrLen = name == "length" && (switch (effRecv.kind) {
					case ECall(TCTStaticMethod("Int32Array" | "std.typed.Int32Array" | "Float32Array" | "std.typed.Float32Array", "of"), _): true;
					case _: effRecv.ty != null && (switch (effRecv.ty) {
						case TTyArray(_, _) | TTyNullable(TTyArray(_, _)) | TTyScalar(TSBytes) | TTyExt(RTSlice(_, _)): true;
						case TTyNamed("BytesView" | "std.bytes.BytesView" | "Bytes" | "std.Bytes" | "Vec" | "Set" | "std.Set" | "BTreeSet" | "Int32Array" | "std.typed.Int32Array" | "Float32Array" | "std.typed.Float32Array", _, _): true;
						case TTyExt(RTRef(_, _, TTyArray(_, _) | TTyNullable(TTyArray(_, _)) | TTyScalar(TSBytes) | TTyExt(RTSlice(_, _)) | TTyNamed("BytesView" | "std.bytes.BytesView" | "Bytes" | "std.Bytes" | "Vec" | "Set" | "std.Set" | "BTreeSet" | "Int32Array" | "std.typed.Int32Array" | "Float32Array" | "std.typed.Float32Array", _, _))): true;
						case _: false;
					});
				});
				var isBufLen = name == "length" && effRecv.ty != null && (switch (effRecv.ty) {
					case TTyNamed("Buffer" | "extern.Buffer", _, _): true;
					case TTyNamed("Iso", _, [TTyNamed("Buffer" | "extern.Buffer", _, _)]): true;
					case TTyExt(RTRef(_, _, TTyNamed("Buffer" | "extern.Buffer", _, _))): true;
					case _: false;
				});
				ctx.inLValue = prevLV || isDirectPlaceExpr(effRecv);
				if (!prevLV && !isArrLen && !isBufLen) {
					switch (effRecv.kind) {
						case EExt(REStaticMutexGet(smName)):
							var escName = RustImports.escapeFieldName(name);
							var isBoxed = isBoxedSelfField(ctx, structNameOfType(effRecv.ty), name);
							var proj = "." + escName + (isBoxed ? ".as_deref().cloned()" : (isKnownNonCopyType(expr.ty) ? ".clone()" : ""));
							ctx.inLValue = prevLV;
							return brbr.targets.rust.passes.RustCallNormalizePass.threadLocalStatics.exists(smName)
								? smName + ".with(|__s| __s.borrow()" + proj + ")"
								: smName + ".lock().unwrap_or_else(|e| e.into_inner())" + proj;
						case _:
					}
				}
				var fieldBase = if (isBufLen) {
					"(" + printExpr(ctx, effRecv, PSReceiver, POPostfix, null) + ".data.len() as i32)";
				} else if (isArrLen) {
					switch (effRecv.kind) {
						case EExt(REStaticMutexGet(smName)):
							brbr.targets.rust.passes.RustCallNormalizePass.threadLocalStatics.exists(smName)
								? smName + ".with(|__s| __s.borrow().len()) as i32"
								: smName + ".lock().unwrap_or_else(|e| e.into_inner()).len() as i32";
						case _:
							"(" + printExpr(ctx, effRecv, PSReceiver, POPostfix, null) + ".len() as i32)";
					}
				} else {
					switch (effRecv.kind) {
						case EExt(REMatchArm(subj, arms)):
							var optInner:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = switch (subj.kind) {
								case EExt(REClone(ci)) if (isDirectPlaceExpr(ci) && !hasBoxedSelfField(ctx, ci)): ci;
								case _: null;
							};
							if (optInner != null && isOptionUnwrapMatch(arms)) {
								ctx.inLValue = true;
								var subjStr = printExpr(ctx, optInner, PSOperand, POUnary, null);
								ctx.inLValue = false;
								var armParts:Array<String> = [];
								for (arm in arms) {
									armParts.push(printPattern(ctx, arm.pat) + " => " + printRootExpr(ctx, arm.value));
								}
								"(match &" + subjStr + " { " + armParts.join(", ") + " })." + RustImports.escapeFieldName(name);
							} else {
								printExpr(ctx, effRecv, PSReceiver, POPostfix, null) + "." + RustImports.escapeFieldName(name);
							}
						case _:
							printExpr(ctx, effRecv, PSReceiver, POPostfix, null) + "." + RustImports.escapeFieldName(name);
					}
				}
				ctx.inLValue = prevLV;
				if (!ctx.inLValue && !isArrLen && isBoxedSelfField(ctx, structNameOfType(effRecv.ty), name)) {
					var sName = structNameOfType(effRecv.ty);
					var resolved = sName == "Self" ? ctx.currentStructName : sName;
					var key = resolved + "." + name;
					var isOpt = !ctx.boxedFieldNullable.exists(key) || ctx.boxedFieldNullable.get(key);
					isOpt ? (fieldBase + ".as_deref().cloned()") : ("(*" + fieldBase + ").clone()");
				} else {
					(!ctx.inLValue && isKnownNonCopyType(expr.ty)) ? fieldBase + ".clone()" : fieldBase;
				}
			case EIndex(recv, index):
				var prevLV = ctx.inLValue;
				var effRecv = switch (recv.kind) {
					case EExt(REClone(clonedInner)) if (isDirectPlaceExpr(clonedInner) && !hasBoxedSelfField(ctx, clonedInner)): clonedInner;
					case _: recv;
				};
				var isGenericElem = expr.ty != null && switch (expr.ty) {
					case TTyParam(_): true;
					case _: false;
				};
				var cloneSuffix = (!prevLV && (isKnownNonCopyType(expr.ty) || isGenericElem)) ? ".clone()" : "";
				if (!prevLV) {
					switch (effRecv.kind) {
						case EExt(REStaticMutexGet(smName)):
							ctx.inLValue = false;
							var smIdxStr = printRootExpr(ctx, index);
							ctx.inLValue = prevLV;
							return brbr.targets.rust.passes.RustCallNormalizePass.threadLocalStatics.exists(smName)
								? smName + ".with(|__s| __s.borrow()[" + smIdxStr + "]" + cloneSuffix + ")"
								: smName + ".lock().unwrap_or_else(|e| e.into_inner())[" + smIdxStr + "]" + cloneSuffix;
						case _:
					}
				}
				ctx.inLValue = prevLV || isDirectPlaceExpr(effRecv);
				var recvStr = printExpr(ctx, effRecv, PSReceiver, POPostfix, null);
				ctx.inLValue = false;
				var idxStr = printRootExpr(ctx, index);
				var idxBase = recvStr + "[" + idxStr + "]";
				var isI8Elem = !prevLV && expr.ty != null && (switch (expr.ty) {
					case TTyScalar(TSInt8): true;
					case _: false;
				});
				ctx.inLValue = prevLV;
				isI8Elem ? "(" + idxBase + " as i8)" : (idxBase + cloneSuffix);
			case ECall(target, args):
				var isResultMapErr = switch (target) {
					case TCTMethod(_, "map_err" | "mapErr"): true;
					case _: false;
				};
				var wrapCheckedOpt = isResultMapErr && switch (target) {
					case TCTMethod(mrecv, _): switch (mrecv.kind) {
						case ECall(TCTMethod(cr, mn), _):
							var isDec = cr.ty != null && switch (cr.ty) {
								case TTyNamed("Decimal128" | "std.Decimal128" | "std.arith.Decimal128" | "Dec", _, _): true;
								case TTyExt(RTRef(_, _, TTyNamed("Decimal128" | "std.Decimal128" | "std.arith.Decimal128" | "Dec", _, _))): true;
								case _: false;
							};
							!isDec && (mn == "checked_add" || mn == "checked_sub" || mn == "checked_mul"
								|| mn == "checked_div" || mn == "checked_rem" || mn == "checked_mod"
								|| mn == "checked_neg" || mn == "checkedAdd" || mn == "checkedSub"
								|| mn == "checkedMul" || mn == "checkedDiv" || mn == "checkedRem"
								|| mn == "checkedMod" || mn == "checkedNeg");
						case _: false;
					};
					case _: false;
				};
				var optWbVars:Array<{ tmp:String, exprStr:String, lhsStr:String, outerLhs:Null<String> }> = [];
				var argStrs:Array<String> = [];
				for (arg in args) {
					var effArg = isResultMapErr ? switch (arg.kind) {
						case EExt(RERcRefCellNew(inner)): inner;
						case _: arg;
					} : arg;
					var wbTarget = resolveOptWbTarget(ctx, effArg);
					if (wbTarget != null) {
						var tmp = "__opt_wb_" + optWbVars.length;
						optWbVars.push({ tmp: tmp, exprStr: wbTarget.exprStr, lhsStr: wbTarget.lhsStr, outerLhs: wbTarget.outerLhs });
						argStrs.push("&mut " + tmp);
					} else {
						argStrs.push(printExpr(ctx, effArg, PSArg, null, null));
					}
				}
				var joined = argStrs.join(", ");
				var __callOut = switch (target) {
					case TCTFreeFunc(name, moduleName):
						if (moduleName != null && moduleName != "") {
							moduleName + "::" + name + "(" + joined + ")";
						} else {
							name + "(" + joined + ")";
						}
					case TCTMethod(recv, name):
						var unwrapMut = isMutSelfMethodForOptionUnwrap(recv.ty, name) ? extractOptionUnwrapPlace(ctx, recv) : null;
						var unwrapRootId = unwrapMut != null ? rootIdentOfPlace(unwrapMut.place) : null;
						var isKnownMutUnwrapPlace = unwrapMut != null && unwrapRootId != null && switch (unwrapMut.place.kind) {
							case EIdent(id): ctx.borrowedMutParams.exists(id) || ctx.mutRefNarrowedOptions.exists(id);
							case EField(_, _): unwrapRootId == "self" && !ctx.inImmutSelfMethod;
							case _: false;
						};
						var canUnwrapAsMut = isKnownMutUnwrapPlace
							&& !ctx.borrowedImmutParams.exists(unwrapRootId)
							&& !(unwrapRootId == "self" && ctx.inImmutSelfMethod);
						var effRecv = switch (recv.kind) {
							case EExt(REClone(clonedInner)) if (
								(name == "is_some" || name == "is_none" || name == "len" || name == "is_empty"
									|| name == "size" || name == "as_str" || name == "as_bytes" || name == "encode_utf16"
									|| name == "has" || name == "get" || name == "at" || name == "key_at"
									|| name == "value_at" || name == "contains" || name == "contains_key"
									|| name == "starts_with" || name == "ends_with" || name == "to_string")
								&& isDirectPlaceExpr(clonedInner) && !hasBoxedSelfField(ctx, clonedInner)
							): clonedInner;
							case _: recv;
						};
						var prevLV = ctx.inLValue;
						ctx.inLValue = prevLV || (isDirectPlaceExpr(effRecv) && !hasBoxedSelfField(ctx, effRecv));
						var recvStr = if (canUnwrapAsMut) {
							var placeStr = printLValueExpr(ctx, unwrapMut.place);
							var ep = unwrapMut.enumPrefix;
							var bn = unwrapMut.bindName;
							"(match " + placeStr + ".as_mut() { " + ep + "Some(" + bn + ") => " + bn + ", " + ep + "None => unreachable!() })";
						} else switch (effRecv.kind) {
							case EExt(REPathCall(segs, innerArgs)) if (
								segs.length == 3 && segs[0] == "crate" && segs[1] == "boring_rt"
								&& (segs[2] == "str_substring" || segs[2] == "str_char_at")
								&& (name == "find" || name == "rfind" || name == "contains" || name == "starts_with" || name == "ends_with"
									|| name == "trim" || name == "trim_start" || name == "trim_end" || name == "to_lowercase" || name == "to_uppercase"
									|| name == "is_empty" || name == "len" || name == "bytes" || name == "chars" || name == "encode_utf16"
									|| name == "as_str" || name == "as_bytes")
							):
								var viewName = segs[2] == "str_substring" ? "str_substring_view" : "str_char_at_view";
								printExprExt(ctx, REPathCall(["crate", "boring_rt", viewName], innerArgs), effRecv.ty);
							case _:
								printExpr(ctx, effRecv, PSReceiver, POPostfix, null);
						};
						ctx.inLValue = prevLV;
						if (wrapCheckedOpt) {
							recvStr = recvStr + ".ok_or(ArithErr::Overflow)";
						}
						recv = effRecv;
						if (name == "is_some" && args.length == 0 && ctx.i32CharCodeLocals.exists(recvStr)) {
							return "(" + recvStr + " >= 0)";
						}
						if (name == "build" && args.length == 0) {
							if (recvStr == "crate::runtime::sorted_table::SortedMapTable::builder()") {
								return "crate::runtime::sorted_table::SortedMapTable::default()";
							}
							if (recvStr == "crate::runtime::sorted_table::SortedSetTable::builder()") {
								return "crate::runtime::sorted_table::SortedSetTable::default()";
							}
						}
						if (name == "blit" && args.length == 4 && recv.ty != null && switch (recv.ty) {
							case TTyScalar(TSBytes): true;
							case TTyArray(TTyScalar(TSUInt8), _): true;
							case TTyExt(RTRef(_, _, TTyScalar(TSBytes) | TTyArray(TTyScalar(TSUInt8), _))): true;
							case _: false;
						}) {
							var posS = printRootExpr(ctx, args[0]);
							var srcS = printRootExpr(ctx, args[1]);
							var srcPosS = printRootExpr(ctx, args[2]);
							var lenS = printRootExpr(ctx, args[3]);
							return "{ let __dp = (" + posS + ") as usize; let __sp = (" + srcPosS + ") as usize; let __ln = (" + lenS + ") as usize; " + recvStr + "[__dp..__dp + __ln].copy_from_slice(&(" + srcS + ")[__sp..__sp + __ln]); }";
						}
						if (name == "sub" && args.length == 2 && recv.ty != null && switch (recv.ty) {
							case TTyScalar(TSBytes): true;
							case TTyArray(TTyScalar(TSUInt8), _): true;
							case TTyExt(RTRef(_, _, TTyScalar(TSBytes) | TTyArray(TTyScalar(TSUInt8), _))): true;
							case _: false;
						}) {
							return recvStr + "[((" + argStrs[0] + ") as usize)..(((" + argStrs[0] + ") + (" + argStrs[1] + ")) as usize)].to_vec()";
						}
						var isIntLitRecvFloatArg = (name == "min" || name == "max") && args.length == 1
							&& (switch (recv.kind) { case ELit(TLInt(_)): true; case _: false; })
							&& args[0].ty != null
							&& (switch (args[0].ty) { case TTyFloat(_, _): true; case _: false; });
						if (isIntLitRecvFloatArg) {
							"(" + recvStr + " as f64)." + name + "(" + argStrs[0] + ")";
						} else if (name == "to_string" && args.length == 0 && recv.ty != null && (switch (recv.ty) {
							case TTyNullable(_) | TTyArray(_, _): true;
							case TTyNamed(_, rn, _) if (rn == "HashMap" || rn == "HashSet" || rn == "Map" || StringTools.endsWith(rn, "::HashMap") || StringTools.endsWith(rn, "::HashSet")): true;
							case TTyExt(RTRef(_, _, TTyNullable(_) | TTyArray(_, _))): true;
							case TTyExt(RTRef(_, _, TTyNamed(_, rn, _))) if (rn == "HashMap" || rn == "HashSet" || rn == "Map" || StringTools.endsWith(rn, "::HashMap") || StringTools.endsWith(rn, "::HashSet")): true;
							case _: false;
						})) {
							"format!(\"{:?}\", " + recvStr + ")";
						} else if (name == "push" && args.length == 1 && recv.ty != null && (switch (recv.ty) {
							case TTyScalar(TSString) | TTyExt(RTRef(_, _, TTyScalar(TSString))): true;
							case _: false;
						}) && args[0].ty != null && (switch (args[0].ty) {
							case TTyScalar(TSInt32 | TSInt64 | TSUInt32 | TSUInt64): true;
							case _: false;
						})) {
							recvStr + ".push(char::from_u32((" + argStrs[0] + ") as u32).unwrap_or('\\u{FFFD}'))";
						} else if (name == "push_str" && args.length == 1) {
							var a0 = args[0];
							var argStr = switch (a0.kind) {
								case EExt(RERef(_, _)): argStrs[0];
								case ECall(TCTMethod(r, "to_string"), []) if (switch (r.kind) { case ELit(TLString(_)): true; case _: false; }):
									printRootExpr(ctx, r);
								case EExt(REPathCall(segs, innerArgs)) if (segs.length == 3 && segs[0] == "crate" && segs[1] == "boring_rt" && (segs[2] == "str_substring" || segs[2] == "str_char_at")):
									var viewName = segs[2] == "str_substring" ? "str_substring_view" : "str_char_at_view";
									printExprExt(ctx, REPathCall(["crate", "boring_rt", viewName], innerArgs), a0.ty);
								case ECall(TCTStaticMethod("Type", "enum_constructor"), [e0]):
									"(" + printRootExpr(ctx, e0) + ").__enum_constructor_str()";
								case EExt(REClone(inner)) if (isDirectPlaceExpr(inner) && !hasBoxedSelfField(ctx, inner) && (switch (inner.kind) { case EField(_, _) | EIndex(_, _) | EIdent(_): true; case _: false; })):
									"&(" + printLValueExpr(ctx, inner) + ")";
								case _: "&(" + argStrs[0] + ")";
							};
							recvStr + ".push_str(" + argStr + ")";
						} else if (name == "to_f64" && args.length == 0) {
							"((" + recvStr + ") as f64)";
						} else if (name == "to_f32" && args.length == 0) {
							"((" + recvStr + ") as f32)";
						} else if (name == "to_lower_case" && args.length == 0) {
							recvStr + ".to_lowercase()";
						} else if ((name == "starts_with" || name == "ends_with") && args.length == 1 && !StringTools.startsWith(argStrs[0], "&") && !(StringTools.startsWith(argStrs[0], "\"") && StringTools.endsWith(argStrs[0], "\""))) {
							recvStr + "." + name + "(&(" + argStrs[0] + "))";
						} else if (name == "as_str" && args.length == 0 && StringTools.startsWith(recvStr, "\"") && StringTools.endsWith(recvStr, "\".to_string()")) {
							recvStr.substr(0, recvStr.length - ".to_string()".length);
						} else if (name == "as_str" && args.length == 0 && (switch (recv.kind) {
							case EIdent(id) if (ctx.borrowedStrParams.exists(id)): true;
							case _: recv.ty != null && switch (recv.ty) {
								case TTyExt(RTRef(false, _, TTyScalar(TSString) | TTyNamed("str", _, []))): true;
								case _: false;
							};
						})) {
							recvStr;
						} else if (name == "clone" && args.length == 0 && (switch (recv.kind) {
							case EIdent(id) if (ctx.borrowedStrParams.exists(id)): true;
							case EExt(REDeref({kind: EIdent(id)})) if (ctx.borrowedStrParams.exists(id)): true;
							case _: recv.ty != null && switch (recv.ty) {
								case TTyExt(RTRef(false, _, TTyScalar(TSString) | TTyNamed("str", _, []))): true;
								case _: false;
							};
						})) {
							var derefBase = switch (recv.kind) {
								case EExt(REDeref(dInner)): printExpr(ctx, dInner, PSReceiver, POPostfix, null);
								case _: recvStr;
							};
							derefBase + ".to_string()";
						} else if (name == "floor" && args.length == 0 && recv.ty != null && switch (recv.ty) {
							case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
							case _: false;
						}) {
							recvStr;
						} else if (name == "map" && args.length == 1 && recv.ty != null && recvStr.indexOf(".split(") < 0 && switch (recv.ty) {
							case TTyArray(_, _): true;
							case TTyExt(RTRef(_, _, TTyArray(_, _))): true;
							case _: false;
						}) {
							var isRefVec = switch (recv.ty) {
								case TTyExt(RTRef(_, _, TTyArray(_, _))): true;
								case _: false;
							};
							recvStr + (isRefVec ? ".iter().cloned().map(" : ".into_iter().map(") + argStrs[0] + ").collect()";
						} else if (name == "contains" && args.length == 1 && recv.ty != null && switch (recv.ty) {
							case TTyArray(_, _): true;
							case TTyExt(RTRef(_, _, TTyArray(_, _))): true;
							case TTyNamed(_, rn, _) if (rn == "Set" || rn == "BTreeSet" || rn == "HashSet"): true;
							case TTyExt(RTRef(_, _, TTyNamed(_, rn, _))) if (rn == "Set" || rn == "BTreeSet" || rn == "HashSet"): true;
							case _: false;
						}) {
							var a0 = args[0];
							var isRef = switch (a0.kind) {
								case EExt(RERef(_, _)): true;
								case _: false;
							};
							recvStr + ".contains(" + (isRef ? argStrs[0] : "&(" + argStrs[0] + ")") + ")";
						} else if (name == "set" && args.length == 2 && recv.ty != null && switch (recv.ty) {
							case TTyArray(TTyScalar(TSUInt8), false): true;
							case TTyExt(RTRef(_, _, TTyArray(TTyScalar(TSUInt8), false))): true;
							case _: false;
						}) {
							recvStr + "[" + argStrs[0] + " as usize] = (" + argStrs[1] + ") as u8";
						} else if (name == "set" && args.length == 2 && recv.ty != null && switch (recv.ty) {
							case TTyNamed(_, rn, _) if (rn == "HashMap"): true;
							case TTyExt(RTRef(_, _, TTyNamed(_, rn, _))) if (rn == "HashMap"): true;
							case _: false;
						}) {
							recvStr + ".insert(" + argStrs[0] + ", " + argStrs[1] + ")";
						} else if ((name == "get" || name == "has" || name == "put" || name == "set" || name == "delete" || name == "remove" || name == "contains_key") && args.length >= 1 && recv.ty != null && switch (recv.ty) {
							case TTyNamed(_, rn, _) if (rn == "SortedMapTable" || rn == "SortedSetTable" || rn == "SortedMapTableBuilder" || rn == "SortedSetTableBuilder" || rn == "SortedMap" || rn == "SortedSet" || rn == "HashMap" || StringTools.endsWith(rn, "::HashMap")): true;
							case TTyExt(RTRef(_, _, TTyNamed(_, rn, _))) if (rn == "SortedMapTable" || rn == "SortedSetTable" || rn == "SortedMapTableBuilder" || rn == "SortedSetTableBuilder" || rn == "SortedMap" || rn == "SortedSet" || rn == "HashMap" || StringTools.endsWith(rn, "::HashMap")): true;
							case _: false;
						}) {
							var a0 = args[0];
							var isSortedTable = switch (recv.ty) {
								case TTyNamed(_, rn, _) if (rn != "HashMap" && !StringTools.endsWith(rn, "::HashMap")): true;
								case TTyExt(RTRef(_, _, TTyNamed(_, rn, _))) if (rn != "HashMap" && !StringTools.endsWith(rn, "::HashMap")): true;
								case _: false;
							};
							var isRef = switch (a0.kind) {
								case EExt(RERef(_, _)): true;
								case _: false;
							};
							var newArgs = argStrs.copy();
							if (isSortedTable) {
								var innerA0 = switch (a0.kind) {
									case EExt(RERef(false, inner)): inner;
									case _: a0;
								};
								var isStrLit = switch (innerA0.kind) {
									case ELit(TLString(_)): true;
									case ECall(TCTMethod(r, "to_string"), []) if (switch (r.kind) { case ELit(TLString(_)): true; case _: false; }): true;
									case _: false;
								};
								var isBorrowedStr = switch (innerA0.kind) {
									case EIdent(id) if (ctx.borrowedStrParams.exists(id)): true;
									case _: innerA0.ty != null && switch (innerA0.ty) {
										case TTyExt(RTRef(false, _, TTyScalar(TSString))): true;
										case _: false;
									};
								};
								if (isStrLit || isBorrowedStr) {
									var isSortedImmTable = switch (recv.ty) {
										case TTyNamed(_, rn, _) if (rn == "SortedMapTable" || rn == "SortedSetTable" || rn == "SortedMap" || rn == "SortedSet"): true;
										case TTyExt(RTRef(_, _, TTyNamed(_, rn, _))) if (rn == "SortedMapTable" || rn == "SortedSetTable" || rn == "SortedMap" || rn == "SortedSet"): true;
										case _: false;
									};
									if (isSortedImmTable && (name == "get" || name == "has")) {
										var strKeyArg = switch (innerA0.kind) {
											case ELit(TLString(_)): printRootExpr(ctx, innerA0);
											case ECall(TCTMethod(r, "to_string"), []) if (switch (r.kind) { case ELit(TLString(_)): true; case _: false; }): printRootExpr(ctx, r);
											case _: switch (a0.kind) {
												case EExt(RERef(false, inner)): printRootExpr(ctx, inner);
												case _: argStrs[0];
											};
										};
										return recvStr + "." + name + "_str(" + strKeyArg + ")";
									}
									newArgs[0] = "&(" + argStrs[0] + ".to_string())";
								} else if (!isRef) {
									newArgs[0] = "&(" + argStrs[0] + ")";
								}
							} else if (!isRef) {
								newArgs[0] = "&(" + argStrs[0] + ")";
							}
							recvStr + "." + name + "(" + newArgs.join(", ") + ")";
						} else if (name == "push" && args.length == 1 && recv.ty != null && switch (recv.ty) { case TTyScalar(TSString): true; case _: false; }) {
							var a0 = args[0];
							var isIntArg = argStrs[0].indexOf("str_char_code_at(") >= 0 || switch (a0.kind) {
								case ELit(TLInt(_)): true;
								case _: a0.ty != null && switch (a0.ty) {
									case TTyScalar(TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
									case _: false;
								};
							};
							var argStr = isIntArg ? "char::from_u32((" + argStrs[0] + ") as u32).unwrap_or('\\0')" : argStrs[0];
							recvStr + ".push(" + argStr + ")";
						} else if (name == "push" && args.length == 1 && recv.ty != null && switch (recv.ty) { case TTyArray(TTyNullable(_), _): true; case _: false; }) {
							var a0 = args[0];
							var a0IsOpt = a0.ty != null && switch (a0.ty) {
								case TTyNullable(_): true;
								case _: false;
							};
							var a0Str = argStrs[0];
							if (!a0IsOpt && a0Str != "None" && !StringTools.startsWith(a0Str, "Some(")) {
								a0Str = "Some(" + a0Str + ")";
							}
							recvStr + ".push(" + a0Str + ")";
						} else if (name == "push" && args.length == 1 && switch (args[0].kind) { case EIdent(_): args[0].ty != null && switch (args[0].ty) { case TTyScalar(TSString): true; case _: false; }; case _: false; }) {
							recvStr + ".push(" + argStrs[0] + ".clone())";
						} else if (name == "f64" && args.length == 1 && args[0].ty != null && switch (args[0].ty) { case TTyScalar(TSInt32) | TTyNullable(TTyScalar(TSInt32)): true; case _: false; }) {
							recvStr + ".f64((" + argStrs[0] + ") as f64)";
						} else {
							var recvRoot = switch (recv.kind) {
								case EIdent(id): id;
								case EExt(RERef(_, {kind: EIdent(id)})): id;
								case EExt(REDeref({kind: EIdent(id)})): id;
								case _: null;
							};
							if (recvRoot != null && !ctx.inLValue) {
								var hoistStmts:Array<String> = [];
								var newArgs:Array<String> = [];
								for (ai in 0...args.length) {
									var aStr = argStrs[ai];
									var isSelfCallArg = aStr.indexOf(recvRoot + ".") >= 0 && aStr.indexOf("(") >= 0;
									if (isSelfCallArg) {
										var tmpName = "__arg_hoist_" + ai;
										if (StringTools.startsWith(aStr, "&mut ")) {
											hoistStmts.push("let mut " + tmpName + " = " + aStr.substr(5) + ";");
											newArgs.push("&mut " + tmpName);
										} else if (StringTools.startsWith(aStr, "&")) {
											hoistStmts.push("let " + tmpName + " = " + aStr.substr(1) + ";");
											newArgs.push("&" + tmpName);
										} else {
											hoistStmts.push("let " + tmpName + " = " + aStr + ";");
											newArgs.push(tmpName);
										}
									} else {
										newArgs.push(aStr);
									}
								}
								if (hoistStmts.length > 0) {
									"{ " + hoistStmts.join(" ") + " " + recvStr + "." + name + "(" + newArgs.join(", ") + ") }";
								} else {
									recvStr + "." + name + "(" + joined + ")";
								}
							} else {
								recvStr + "." + name + "(" + joined + ")";
							}
						}
					case TCTStaticMethod(typeName, name):
						if ((typeName == "Int32Array" || typeName == "Float32Array" || typeName == "Vec<i32>" || typeName == "Vec<f32>") && name == "of") {
							"vec![" + joined + "]";
						} else if (typeName == "Html" && name == "select" && args.length == 4) {
							"Html::select_opt(" + joined + ")";
						} else if (typeName == "EnumRecord" && name == "get" && args.length == 2 && args[0].ty != null && switch (args[0].ty) {
							case TTyParam(_): true;
							case TTyExt(RTRef(_, _, TTyParam(_))): true;
							case _: false;
						}) {
							"EnumRecord::get_row(" + argStrs[0] + ", &(" + argStrs[1] + "))";
						} else if (typeName == "EnumRecord" && name == "from_entries" && args.length == 1) {
							var pairStrs:Array<String> = [];
							var converted = switch (args[0].kind) {
								case EExt(REVecMacro(rows)):
									var ok = true;
									for (row in rows) {
										switch (row.kind) {
											case EExt(REVecMacro(elems)) if (elems.length == 2):
												pairStrs.push("(" + printRootExpr(ctx, elems[0]) + ", " + printRootExpr(ctx, elems[1]) + ")");
											case _:
												ok = false;
										}
									}
									ok;
								case _: false;
							};
							converted ? "EnumRecord::from_entries(vec![" + pairStrs.join(", ") + "])" : "EnumRecord::from_entries(" + joined + ")";
						} else if (typeName == "String" && name == "from_char_code") {
							"crate::boring_rt::str_from_char_code(" + joined + ")";
						} else if (typeName == "StringTools" && name == "hex") {
							"crate::boring_rt::string_tools_hex(" + joined + ")";
						} else if (typeName == "StringTools" && name == "starts_with" && args.length == 2) {
							"crate::boring_rt::string_tools_starts_with(&(" + argStrs[0] + "), &(" + argStrs[1] + "))";
						} else if (typeName == "StringTools" && name == "ends_with" && args.length == 2) {
							"crate::boring_rt::string_tools_ends_with(&(" + argStrs[0] + "), &(" + argStrs[1] + "))";
						} else if (typeName == "StringTools" && name == "lpad" && args.length == 3) {
							"crate::boring_rt::string_tools_lpad(&(" + argStrs[0] + "), &(" + argStrs[1] + "), " + argStrs[2] + ")";
						} else if (typeName == "StringTools" && name == "ltrim" && args.length == 1) {
							"crate::boring_rt::string_tools_ltrim(&(" + argStrs[0] + "))";
						} else if (typeName == "StringTools" && name == "trim" && args.length == 1) {
							"crate::boring_rt::string_tools_trim(&(" + argStrs[0] + "))";
						} else if (typeName == "StringTools" && name == "replace" && args.length == 3) {
							"crate::boring_rt::string_tools_replace(&(" + argStrs[0] + "), &(" + argStrs[1] + "), &(" + argStrs[2] + "))";
						} else if (typeName == "StringTools" && name == "is_space" && args.length == 2) {
							"crate::boring_rt::string_tools_is_space(&(" + argStrs[0] + "), " + argStrs[1] + ")";
						} else if (typeName == "Sha256" && name == "make" && args.length == 1 && ctx.currentStructName != "Sha256") {
							var a0 = args[0];
							var isRef = switch (a0.kind) {
								case EExt(RERef(_, _)): true;
								case _: false;
							};
							var argStr = isRef ? argStrs[0] : "&(" + argStrs[0] + ")";
							"crate::runtime::sha256::Sha256::make(" + argStr + ")";
						} else if (typeName == "FPHelper" && (name == "i64_to_double" || name == "i64_to_f32") && args.length == 2) {
							"crate::runtime::fp_helper::FPHelper::" + name + "((" + argStrs[0] + ") as u32, (" + argStrs[1] + ") as u32)";
						} else if (typeName == "Test" && name == "ok" && (args.length == 1 || args.length == 2)) {
							if (args.length == 1 || argStrs[1] == "None") {
								"crate::boring_rt::Test::ok(" + argStrs[0] + ", String::new())";
							} else {
								"crate::boring_rt::Test::ok(" + argStrs[0] + ", " + argStrs[1] + ")";
							}
						} else if (typeName == "Test" && (name == "equals_float_msg" || name == "equals_float") && args.length == 4) {
							if (argStrs[3] == "None") {
								"crate::boring_rt::Test::equals_float(" + argStrs[0] + ", " + argStrs[1] + ", " + argStrs[2] + ")";
							} else {
								"crate::boring_rt::Test::equals_float_msg(" + argStrs[0] + ", " + argStrs[1] + ", " + argStrs[2] + ", " + argStrs[3] + ")";
							}
						} else if (typeName == "Test" && (name == "equals" || name == "equals_msg") && (args.length == 2 || args.length == 3)) {
							var a0 = args[0];
							var a1 = args[1];
							var s0 = argStrs[0];
							var s1 = argStrs[1];
							var isOpt0 = a0.ty != null && switch (a0.ty) { case TTyNullable(_): true; case _: false; };
							var isOpt1 = a1.ty != null && switch (a1.ty) { case TTyNullable(_): true; case _: false; };
							if (isOpt1 && !isOpt0 && s0 != "None" && !StringTools.startsWith(s0, "Some(")) {
								s0 = "Some(" + s0 + ")";
							} else if (isOpt0 && !isOpt1 && s1 != "None" && !StringTools.startsWith(s1, "Some(")) {
								s1 = "Some(" + s1 + ")";
							}
							var isArc0 = a0.ty != null && switch (a0.ty) { case TTyArray(_, true): true; case _: false; };
							var isArc1 = a1.ty != null && switch (a1.ty) { case TTyArray(_, true): true; case _: false; };
							if (isArc1 && !isArc0 && StringTools.startsWith(s0, "vec![") && StringTools.endsWith(s0, "]")) {
								s0 = "std::sync::Arc::from([" + s0.substr(5, s0.length - 6) + "])";
							} else if (isArc0 && !isArc1 && StringTools.startsWith(s1, "vec![") && StringTools.endsWith(s1, "]")) {
								s1 = "std::sync::Arc::from([" + s1.substr(5, s1.length - 6) + "])";
							}
							var isFloat0 = (a0.ty != null && switch (a0.ty) { case TTyFloat(_, _): true; case _: false; }) || StringTools.endsWith(s0, "f64");
							var isFloat1 = (a1.ty != null && switch (a1.ty) { case TTyFloat(_, _): true; case _: false; }) || StringTools.endsWith(s1, "f64");
							var isInt0 = (a0.ty != null && switch (a0.ty) { case TTyScalar(TSInt32 | TSInt64): true; case _: false; }) || StringTools.endsWith(s0, "as i32");
							var isInt1 = (a1.ty != null && switch (a1.ty) { case TTyScalar(TSInt32 | TSInt64): true; case _: false; }) || StringTools.endsWith(s1, "as i32");
							if (isFloat0 && isInt1) {
								s1 = "(" + s1 + ") as f64";
							} else if (isFloat1 && isInt0) {
								s0 = "(" + s0 + ") as f64";
							}
							if (args.length == 3 && argStrs[2] != "None") {
								"crate::boring_rt::Test::equals_msg(" + s0 + ", " + s1 + ", " + argStrs[2] + ")";
							} else {
								"crate::boring_rt::Test::equals(" + s0 + ", " + s1 + ")";
							}
						} else if (typeName == "Test" && (name == "expect_err" || name == "expect_err_msg") && (args.length == 1 || args.length == 2)) {
							var a0Expr = switch (args[0].kind) {
								case EBlockExpr([SExpr(inner, _)], null): inner;
								case _: args[0];
							};
							var a0Str = printRootExpr(ctx, a0Expr);
							if (args.length == 2 && argStrs[1] != "None") {
								"crate::boring_rt::Test::expect_err_msg(" + a0Str + ", " + argStrs[1] + ")";
							} else {
								"crate::boring_rt::Test::expect_err(" + a0Str + ")";
							}
						} else if (typeName == "Std" && name == "is_of_type" && args.length == 2) {
							var a0IsOpt = args[0].ty != null && switch (args[0].ty) {
								case TTyNullable(_): true;
								case _: false;
							};
							if (a0IsOpt) {
								var optArg = switch (args[0].kind) {
									case EExt(REClone(inner)): printRootExpr(ctx, inner);
									case _:
										var s = argStrs[0];
										StringTools.endsWith(s, ".clone()") ? s.substr(0, s.length - ".clone()".length) : s;
								};
								"(" + optArg + ").is_some()";
							} else {
								"(" + argStrs[0] + ").borrow().__as_any().is::<" + argStrs[1] + ">()";
							}
						} else if (typeName == "Type" && name == "enum_constructor" && args.length == 1) {
							var ecArg = switch (args[0].kind) {
								case EExt(REClone(inner)) if (isDirectPlaceExpr(inner) && !hasBoxedSelfField(ctx, inner)):
									printLValueExpr(ctx, inner);
								case _ if (isDirectPlaceExpr(args[0]) && !hasBoxedSelfField(ctx, args[0]) && StringTools.endsWith(argStrs[0], ".clone()")):
									argStrs[0].substr(0, argStrs[0].length - ".clone()".length);
								case _:
									argStrs[0];
							};
							"(" + ecArg + ").__enum_constructor()";
						} else if (typeName == "Type" && name == "all_enums" && args.length == 1) {
							argStrs[0] + "::__all_enums()";
						} else if (typeName == "Type" && name == "create_enum" && args.length == 2) {
							argStrs[0] + "::__create_enum(" + argStrs[1] + ")";
						} else if (name == "f32" && args.length == 1 && args[0].ty != null && switch (args[0].ty) { case TTyScalar(TSInt32) | TTyNullable(TTyScalar(TSInt32)): true; case _: false; }) {
							typeName + "::f32((" + argStrs[0] + ") as f64)";
						} else {
							var qual = switch (typeName) {
								case "Sha256": ctx.currentStructName == "Sha256" ? "Sha256" : "crate::runtime::sha256::Sha256";
								case "FPHelper": "crate::runtime::fp_helper::FPHelper";
								case "Int64": "crate::boring_rt::Int64";
								case "Console": "crate::runtime::console::Console";
								case "Process": "crate::runtime::process::Process";
								case "Fs": "crate::runtime::fs::Fs";
								case "HashMap" | "Map": "std::collections::HashMap";
								case "SortedMap": "crate::runtime::sorted_table::SortedMapTable";
								case "SortedSet": "crate::runtime::sorted_table::SortedSetTable";
								case "SortedTable": "crate::runtime::sorted_table::SortedTable";
								case "UString": "crate::runtime::u_string::UString";
								case "Test": "crate::boring_rt::Test";
								case _: typeName;
							};
							var mappedName = if (typeName == "SortedTable") {
								switch (name) {
									case "map_builder" | "mapBuilder": "sorted_table_map_builder";
									case "set_builder" | "setBuilder": "sorted_table_set_builder";
									case "compare_strings" | "compareStrings": "sorted_table_compare_strings";
									case "compare_ints" | "compareInts": "sorted_table_compare_ints";
									case _: name;
								}
							} else {
								name;
							};
							if (typeName == "SortedTable" && (mappedName == "sorted_table_map_builder" || mappedName == "sorted_table_set_builder") && argStrs.length == 1 && argStrs[0].indexOf("sorted_table_compare_strings") >= 0 && argStrs[0].indexOf("Rc::new") < 0) {
								joined = "std::rc::Rc::new(std::cell::RefCell::new(|__a: &String, __b: &String| crate::runtime::sorted_table::SortedTable::sorted_table_compare_rust_str(__a, __b)))";
							} else if (typeName == "SortedTable" && (mappedName == "sorted_table_map_builder" || mappedName == "sorted_table_set_builder") && argStrs.length == 1 && argStrs[0].indexOf("sorted_table_compare_ints") >= 0 && argStrs[0].indexOf("Rc::new") < 0) {
								joined = "std::rc::Rc::new(std::cell::RefCell::new(" + argStrs[0] + "))";
							} else if ((typeName == "Fs" && (name == "make_dirs" || name == "write_text" || name == "read_text" || name == "exists" || name == "remove_file" || name == "is_directory" || name == "read_dir" || name == "append_text" || name == "delete_file" || name == "delete_tree" || name == "rename")) || (typeName == "Console" && (name == "log" || name == "error"))) {
								var fsArgs:Array<String> = [];
								for (ai in 0...args.length) {
									var aTy = args[ai].ty;
									var isOwnedStrArg = aTy != null && switch (aTy) {
										case TTyScalar(TSString): true;
										case _: false;
									};
									var isRefStrArg = aTy != null && switch (aTy) {
										case TTyExt(RTRef(_, _, TTyScalar(TSString))): true;
										case _: false;
									};
									fsArgs.push(isOwnedStrArg ? "crate::runtime::u_string::UString::from((" + argStrs[ai] + ").as_str()).as_ustr()" : (isRefStrArg ? "crate::runtime::u_string::UString::from(" + argStrs[ai] + ").as_ustr()" : argStrs[ai]));
								}
								joined = fsArgs.join(", ");
							}
							if (typeName == "UStringRT") {
								var usArg0Ref = args.length > 0 && (switch (args[0].kind) {
									case EIdent(id) if (ctx.borrowedStrParams.exists(id)): true;
									case _: args[0].ty != null && switch (args[0].ty) {
										case TTyExt(RTRef(_, _, TTyScalar(TSString) | TTyNamed("str", _, []))): true;
										case _: false;
									};
								});
								var usArg = argStrs.length > 0 ? (usArg0Ref ? "crate::runtime::u_string::UString::from(" + argStrs[0] + ").as_ustr()" : "crate::runtime::u_string::UString::from((" + argStrs[0] + ").as_str()).as_ustr()") : "";
								switch (name) {
									case "count" if (argStrs.length == 1):
										"crate::runtime::u_string::count(" + usArg + ") as i32";
									case "at" if (argStrs.length == 2):
										"crate::runtime::u_string::at(" + usArg + ", (" + argStrs[1] + ") as u32).map(|__c| __c as i32)";
									case "slice" if (argStrs.length == 3):
										"crate::runtime::u_string::slice(" + usArg + ", " + argStrs[1] + ", " + argStrs[2] + ").to_utf8_lossy()";
									case "from_code_point" if (argStrs.length == 1):
										"crate::runtime::u_string::UString::u_string_from_code_point(" + argStrs[0] + ").to_utf8_lossy()";
									case "from_code_points" if (argStrs.length == 1):
										var a0 = args[0];
										var isRef = switch (a0.kind) {
											case EExt(RERef(_, _)): true;
											case _: false;
										};
										var refArg = isRef ? argStrs[0] : "&(" + argStrs[0] + ")";
										"crate::runtime::u_string::UString::u_string_from_code_points(" + refArg + ").to_utf8_lossy()";
									case _:
										qual + "::" + mappedName + "(" + joined + ")";
								}
							} else if (typeName == "Fs" && name == "read_text") {
								qual + "::" + mappedName + "(" + joined + ").map(|__s| __s.to_utf8_lossy())";
							} else if (typeName == "Fs" && name == "read_dir") {
								qual + "::" + mappedName + "(" + joined + ").map(|__v| __v.into_iter().map(|__s| __s.to_utf8_lossy()).collect::<Vec<String>>())";
							} else if (typeName == "Process" && name == "args" && args.length == 0) {
								qual + "::args().into_iter().map(|__s| __s.to_utf8_lossy()).collect::<Vec<String>>()";
							} else {
								qual + "::" + mappedName + "(" + joined + ")";
							}
						}
					case TCTClosure(callee):
						var closureArgStrs = [
							for (i in 0...args.length) {
								var s = argStrs[i];
								switch (args[i].kind) {
									case ECall(TCTFreeFunc("Some", _), [innerSome]):
										switch (innerSome.kind) {
											case EIdent(id) if (ctx.optionEnumRecordLocals.exists(id)):
												id;
											case EExt(REClone({kind: EIdent(id)})) if (ctx.optionEnumRecordLocals.exists(id)):
												id;
											case _: s;
										}
									case EExt(REClone({kind: EIdent(id)})) if (StringTools.startsWith(id, "__arg") && !ctx.borrowedImmutParams.exists(id) && !ctx.borrowedStrParams.exists(id)):
										id;
									case _: s;
								}
							}
						];
						var closureJoined = closureArgStrs.join(", ");
						var cStr = printExpr(ctx, callee, PSCallee, POPostfix, null);
						switch (callee.kind) {
							case EField(_, _) | EExt(REBorrowCall(_, _)): "(" + cStr + ")(" + closureJoined + ")";
							case _: cStr + "(" + closureJoined + ")";
						}
					case TCTNew(typeName, typeArgs):
						var qualNew = switch (typeName) {
							case "HashMap" | "Map": "std::collections::HashMap";
							case "SortedMap": "crate::runtime::sorted_table::SortedMapTable";
							case "SortedSet": "crate::runtime::sorted_table::SortedSetTable";
							case "Fs": "crate::runtime::fs::Fs";
							case _: typeName;
						};
						var fOrder = ctx.structFieldOrder.get(typeName);
						var hasBL = fOrder != null && fOrder.length > 0 && fOrder[fOrder.length - 1] == "borrow_lock";
						if (fOrder != null && typeArgs.length == 0 && argStrs.length > 0 && (argStrs.length == fOrder.length || (hasBL && argStrs.length == fOrder.length - 1))) {
							var fieldAssigns:Array<String> = [];
							for (fi in 0...argStrs.length) {
								fieldAssigns.push(fOrder[fi] + ": " + argStrs[fi]);
							}
							if (hasBL && argStrs.length == fOrder.length - 1) {
								fieldAssigns.push("borrow_lock: crate::boring_rt::BorrowLock::new()");
							}
							typeName + " { " + fieldAssigns.join(", ") + " }";
						} else if (typeArgs.length == 0) {
							qualNew + "::new(" + joined + ")";
						} else {
							var tArgs:Array<String> = [];
							for (ta in typeArgs) {
								tArgs.push(RustPrinterType.printType(ta));
							}
							qualNew + "::<" + tArgs.join(", ") + ">::new(" + joined + ")";
						}
				};
				if (optWbVars.length > 0) {
					var pre:Array<String> = [];
					var post:Array<String> = [];
					for (wb in optWbVars) {
						pre.push("let mut " + wb.tmp + " = Some(" + wb.exprStr + ".clone());");
						if (wb.outerLhs != null) {
							post.push("if let Some(__wb_v) = " + wb.tmp + " { *" + wb.outerLhs + " = Some(__wb_v.clone()); " + wb.lhsStr + " = __wb_v; }");
						} else {
							post.push("if let Some(__wb_v) = " + wb.tmp + " { " + wb.lhsStr + " = __wb_v; }");
						}
					}
					"{ " + pre.join(" ") + " let __wb_r = " + __callOut + "; " + post.join(" ") + " __wb_r }";
				} else {
					__callOut;
				}
			case EUnary(op, operand):
				printUnOp(op) + printExpr(ctx, operand, PSOperand, POUnary, op);
			case EBinary(TBBitOr, {kind: EBinary(aop, al, ar)}, {kind: ELit(TLInt("0", _))}) if (aop == TBAdd || aop == TBSub || aop == TBMul):
				var wMethod = aop == TBAdd ? "wrapping_add" : (aop == TBSub ? "wrapping_sub" : "wrapping_mul");
				var wl = printRootExpr(ctx, al);
				var wr = printRootExpr(ctx, ar);
				"(" + wl + " as i32)." + wMethod + "(" + wr + " as i32)";
			case EBinary(op, left, right):
				var binPrecOp = PrecedenceTable.binOpToPrecOp(op);
				var isEqOp = op == TBEq || op == TBNotEq;
				var effLeft = if (isEqOp) switch (left.kind) {
					case EExt(REClone(ci)) if (isDirectPlaceExpr(ci) && !hasBoxedSelfField(ctx, ci)): ci;
					case _: left;
				} else left;
				var effRight = if (isEqOp) switch (right.kind) {
					case EExt(REClone(ci)) if (isDirectPlaceExpr(ci) && !hasBoxedSelfField(ctx, ci)): ci;
					case _: right;
				} else right;
				var leftStr = if (isEqOp && isDirectPlaceExpr(effLeft) && !hasBoxedSelfField(ctx, effLeft) && (switch (effLeft.kind) { case EField(_, _) | EIndex(_, _): true; case _: false; })) {
					var prevLV = ctx.inLValue;
					ctx.inLValue = true;
					var s = printExpr(ctx, effLeft, PSLeft, binPrecOp, null);
					ctx.inLValue = prevLV;
					s;
				} else {
					printExpr(ctx, effLeft, PSLeft, binPrecOp, null);
				};
				if ((op == TBLt || op == TBLtEq || op == TBGt || op == TBGtEq || op == TBShl || op == TBShr)
					&& isCastExpr(effLeft)
					&& !(StringTools.startsWith(leftStr, "(") && StringTools.endsWith(leftStr, ")"))) {
					leftStr = "(" + leftStr + ")";
				}
				var rightStr = if (isEqOp && isDirectPlaceExpr(effRight) && !hasBoxedSelfField(ctx, effRight) && (switch (effRight.kind) { case EField(_, _) | EIndex(_, _): true; case _: false; })) {
					var prevLV = ctx.inLValue;
					ctx.inLValue = true;
					var s = printExpr(ctx, effRight, PSRight, binPrecOp, null);
					ctx.inLValue = prevLV;
					s;
				} else {
					printExpr(ctx, effRight, PSRight, binPrecOp, null);
				};
				var isCmpOrArith = (op == TBLt || op == TBLtEq || op == TBGt || op == TBGtEq
					|| op == TBEq || op == TBNotEq
					|| op == TBAdd || op == TBSub || op == TBMul || op == TBDiv || op == TBMod);
				if (isCmpOrArith && (op == TBLt || op == TBLtEq || op == TBGt || op == TBGtEq || op == TBEq || op == TBNotEq)) {
					if (ctx.i32CharCodeLocals.exists(leftStr) && StringTools.startsWith(rightStr, "Some(") && StringTools.endsWith(rightStr, ")")) {
						rightStr = rightStr.substr(5, rightStr.length - 6);
					} else if (ctx.i32CharCodeLocals.exists(rightStr) && StringTools.startsWith(leftStr, "Some(") && StringTools.endsWith(leftStr, ")")) {
						leftStr = leftStr.substr(5, leftStr.length - 6);
					}
				}
				if (isCmpOrArith) {
					var leftIsF64 = isF64Type(left.ty);
					var rightIsF64 = isF64Type(right.ty);
					var leftIsI32 = left.ty != null && switch (left.ty) {
						case TTyScalar(TSInt32): true;
						case _: false;
					};
					var rightIsI32 = right.ty != null && switch (right.ty) {
						case TTyScalar(TSInt32): true;
						case _: false;
					};
					if (leftIsF64 && isIntLit(right)) {
						rightStr = rightStr + ".0f64";
					} else if (rightIsF64 && isIntLit(left)) {
						leftStr = leftStr + ".0f64";
					} else if (isIntLit(left) && (StringTools.endsWith(rightStr, ".floor()") || StringTools.endsWith(rightStr, ".ceil()") || StringTools.endsWith(rightStr, ".round()"))) {
						rightStr = "(" + rightStr + ") as i32";
					} else if (isIntLit(right) && (StringTools.endsWith(leftStr, ".floor()") || StringTools.endsWith(leftStr, ".ceil()") || StringTools.endsWith(leftStr, ".round()"))) {
						leftStr = "(" + leftStr + ") as i32";
					} else if (leftIsF64 && rightIsI32) {
						rightStr = "(" + rightStr + " as f64)";
					} else if (rightIsF64 && leftIsI32) {
						leftStr = "(" + leftStr + " as f64)";
					}
				}
				if (op == TBEq || op == TBNotEq || op == TBGt || op == TBLt || op == TBGtEq || op == TBLtEq) {
					var extractUtf16CountRecv = function(s:String):Null<String> {
						var t = StringTools.trim(s);
						if (StringTools.startsWith(t, "(") && StringTools.endsWith(t, ")")) {
							t = StringTools.trim(t.substr(1, t.length - 2));
						}
						if (StringTools.endsWith(t, ".encode_utf16().count() as i32")) {
							return t.substr(0, t.length - ".encode_utf16().count() as i32".length);
						}
						if (StringTools.endsWith(t, ".encode_utf16().count()")) {
							return t.substr(0, t.length - ".encode_utf16().count()".length);
						}
						return null;
					};
					var rTrim = StringTools.trim(rightStr);
					var lTrim = StringTools.trim(leftStr);
					if (rTrim == "0" || rTrim == "0i32" || rTrim == "0usize") {
						var recv = extractUtf16CountRecv(leftStr);
						if (recv != null) {
							if (op == TBEq || op == TBLtEq) return recv + ".is_empty()";
							if (op == TBNotEq || op == TBGt) return "!" + recv + ".is_empty()";
						}
					} else if (lTrim == "0" || lTrim == "0i32" || lTrim == "0usize") {
						var recv = extractUtf16CountRecv(rightStr);
						if (recv != null) {
							if (op == TBEq || op == TBGtEq) return recv + ".is_empty()";
							if (op == TBNotEq || op == TBLt) return "!" + recv + ".is_empty()";
						}
					}
				}
				if (op == TBEq || op == TBNotEq) {
					var leftIsStr = left.ty != null && switch (left.ty) {
						case TTyScalar(TSString): true;
						case TTyExt(RTRef(_, _, TTyScalar(TSString) | TTyNamed("str", _, []))): true;
						case _: false;
					};
					var rightIsStr = right.ty != null && switch (right.ty) {
						case TTyScalar(TSString): true;
						case TTyExt(RTRef(_, _, TTyScalar(TSString) | TTyNamed("str", _, []))): true;
						case _: false;
					};
					if (leftIsStr && rightIsStr) {
						var leftLooksOpt = leftStr.indexOf("Some(") >= 0 || leftStr.indexOf("None") >= 0;
						var rightLooksOpt = rightStr.indexOf("Some(") >= 0 || rightStr.indexOf("None") >= 0;
						if (!leftLooksOpt && !rightLooksOpt) {
							var asStrCmpOperand = function(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, s:String):String {
								switch (expr.kind) {
									case ELit(TLString(v)):
										return RustPrinterExpr.escapeRustString(v);
									case EExt(REPathCall(segs, innerArgs)) if (segs.length == 3 && segs[0] == "crate" && segs[1] == "boring_rt" && (segs[2] == "str_substring" || segs[2] == "str_char_at")):
										var viewName = segs[2] == "str_substring" ? "str_substring_view" : "str_char_at_view";
										return printExprExt(ctx, REPathCall(["crate", "boring_rt", viewName], innerArgs), expr.ty);
									case ECall(TCTStaticMethod("Type", "enum_constructor"), [e0]):
										return "(" + printRootExpr(ctx, e0) + ").__enum_constructor_str()";
									case _:
								}
								if (StringTools.endsWith(s, ".__enum_constructor()")) {
									return s.substr(0, s.length - ".__enum_constructor()".length) + ".__enum_constructor_str()";
								}
								if (expr.ty != null) {
									switch (expr.ty) {
										case TTyExt(RTRef(_, _, TTyNamed("str", _, []) | TTyScalar(TSString))):
											return s;
										case _:
									}
								}
								switch (expr.kind) {
									case EIdent(id) if (ctx.borrowedStrParams.exists(id)):
										return s;
									case _:
								}
								if (s.indexOf("u_string::UString::slice(") >= 0) {
									return "(" + s + ").to_utf8_lossy().as_str()";
								}
								if (StringTools.startsWith(s, "\"") && StringTools.endsWith(s, "\".to_string()")) {
									return s.substr(0, s.length - ".to_string()".length);
								}
								return "(" + s + ").as_str()";
							};
							leftStr = asStrCmpOperand(left, leftStr);
							rightStr = asStrCmpOperand(right, rightStr);
						}
					} else {
						var unwrapOptNamed = function(t:Null<TType<RustTyExt>>):Null<String> {
							if (t == null) return null;
							var inner = switch (t) {
								case TTyExt(RTRef(_, _, x)): x;
								case x: x;
							};
							return switch (inner) {
								case TTyNullable(TTyNamed(_, tn, [])): tn;
								case _: null;
							};
						};
						var lOptTn = unwrapOptNamed(left.ty);
						var rOptTn = unwrapOptNamed(right.ty);
						if (lOptTn != null && rOptTn != null && lOptTn == rOptTn && !RustPrinterDecl.isPartialEqType(ctx, lOptTn)) {
							if (op == TBEq) {
								return "match (" + leftStr + ".as_ref(), " + rightStr + ".as_ref()) { (Option::None, Option::None) => true, (Option::Some(a), Option::Some(b)) => std::ptr::eq(a, b), _ => false }";
							} else {
								return "match (" + leftStr + ".as_ref(), " + rightStr + ".as_ref()) { (Option::None, Option::None) => false, (Option::Some(a), Option::Some(b)) => !std::ptr::eq(a, b), _ => true }";
							}
						}
					}
				}
				if (op == TBUShr) {
					var is32 = switch (left.ty) {
						case TTyScalar(TSInt32) | TTyScalar(TSUInt32): true;
						case _: false;
					};
					if (is32) {
						"((((" + leftStr + ") as u32) >> ((" + rightStr + ") & 31)) as i32)";
					} else {
						"((((" + leftStr + ") as u64) >> ((" + rightStr + ") & 63)) as i32)";
					}
				} else {
					leftStr + " " + printBinOp(op) + " " + rightStr;
				}
			case EArrayLit(elems):
				var parts:Array<String> = [];
				for (e in elems) {
					parts.push(printRootExpr(ctx, e));
				}
				"vec![" + parts.join(", ") + "]";
			case ETupleLit(elems):
				if (elems.length == 0) {
					"()";
				} else if (elems.length == 1) {
					"(" + printRootExpr(ctx, elems[0]) + ",)";
				} else {
					var parts:Array<String> = [];
					for (e in elems) {
						parts.push(printRootExpr(ctx, e));
					}
					"(" + parts.join(", ") + ")";
				}
			case ERecordLit(typeName, fields):
				var head = (typeName == null || typeName == "") ? "" : typeName + " ";
				if (fields.length == 0) {
					head + "{}";
				} else {
					var parts:Array<String> = [];
					for (f in fields) {
						parts.push(RustImports.escapeFieldName(f.name) + ": " + printRootExpr(ctx, f.value));
					}
					head + "{ " + parts.join(", ") + " }";
				}
			case ECond(cond, thenExpr, elseExpr):
				printIfExpr(ctx, cond, thenExpr, elseExpr);
			case ECast(inner, targetType, _castKind):
				switch (targetType) {
					case TTyArray(_, true):
						var arcInnerStr = printRootExpr(ctx, inner);
						if (StringTools.startsWith(arcInnerStr, "vec![") && StringTools.endsWith(arcInnerStr, "]")) {
							return "std::sync::Arc::from([" + arcInnerStr.substr(5, arcInnerStr.length - 6) + "])";
						}
						return "std::sync::Arc::from(" + arcInnerStr + ")";
					case _:
				}
				var isUsizeTarget = switch (targetType) {
					case TTyNamed(_, "usize", _): true;
					case _: false;
				};
				var isOptIntInner = inner.ty != null && switch (inner.ty) {
					case TTyNullable(TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64)): true;
					case _: false;
				};
				var innerTyStr = inner.ty != null ? RustPrinterType.printType(inner.ty) : "";
				var targetTyStr = RustPrinterType.printType(targetType);
				var isTraitObjDowncast = StringTools.contains(innerTyStr, "RefCell<")
					&& StringTools.contains(innerTyStr, "dyn ")
					&& !StringTools.contains(targetTyStr, "dyn ");
				var isPrimitiveTarget = switch (targetTyStr) {
					case "i8" | "i16" | "i32" | "i64" | "i128" | "isize"
						| "u8" | "u16" | "u32" | "u64" | "u128" | "usize"
						| "f32" | "f64" | "bool" | "char":
						true;
					case _:
						false;
				};
				if (isUsizeTarget && isOptIntInner) {
					"match " + printRootExpr(ctx, inner) + " { Option::Some(__v) => __v, _ => 0 } as usize";
				} else if (isTraitObjDowncast) {
					"match (" + printRootExpr(ctx, inner) + ").borrow().__as_any().downcast_ref::<" + targetTyStr + ">() { Option::Some(__v) => __v.clone(), Option::None => panic!(\"invalid downcast\") }";
				} else if (!isPrimitiveTarget && innerTyStr != "" && innerTyStr == targetTyStr) {
					printRootExpr(ctx, inner);
				} else if (!isPrimitiveTarget && (innerTyStr == "String" || innerTyStr == "Cell" || innerTyStr == "Union")) {
					"match EnumRecord::from_name::<" + targetTyStr + ">(" + printRootExpr(ctx, inner) + ".clone()) { Option::Some(__v) => __v, Option::None => panic!(\"invalid enum cast\") }";
				} else {
					printExpr(ctx, inner, PSLeft, POCast, null) + " as " + targetTyStr;
				}
			case ELambda(params, retType, body):
				var pParts:Array<String> = [];
				for (p in params) {
					var prefix = p.isMutable ? "mut " : "";
					pParts.push(prefix + p.name + ": " + RustPrinterType.printType(p.ty));
				}
				var sig = "|" + pParts.join(", ") + "|";
				switch (body) {
					case TLBExpr(bExpr):
						sig + " " + printRootExpr(ctx, bExpr);
					case TLBBlock(stmts):
						sig + " -> " + RustPrinterType.printType(retType) + " " + printInlineBlock(ctx, stmts);
				}
			case EBlockExpr(stmts, tail):
				printBlockExpr(ctx, stmts, tail);
			case EExt(ext):
				printExprExt(ctx, ext, expr.ty);
		};
	}

	static function printExprExt(ctx:RustPrintContext, ext:RustExprExt, ?exprTy:TType<RustTyExt>):String {
		return switch (ext) {
			case RERef(isMut, inner):
				if (!isMut) {
					switch (inner.kind) {
						case ELit(TLString(v)):
							return escapeRustString(v);
						case ECall(TCTMethod(r, "to_string"), []) if (switch (r.kind) { case ELit(TLString(_)): true; case _: false; }):
							return printRootExpr(ctx, r);
						case EExt(REPathCall(segs, innerArgs)) if (segs.length == 3 && segs[0] == "crate" && segs[1] == "boring_rt" && (segs[2] == "str_substring" || segs[2] == "str_char_at")):
							var viewName = segs[2] == "str_substring" ? "str_substring_view" : "str_char_at_view";
							return printExprExt(ctx, REPathCall(["crate", "boring_rt", viewName], innerArgs), inner.ty);
						case ECall(TCTStaticMethod("Type", "enum_constructor"), [e0]):
							return "(" + printRootExpr(ctx, e0) + ").__enum_constructor_str()";
						case ECall(TCTMethod(tsRecv, "to_string"), []) if (!(switch (tsRecv.kind) { case ELit(TLString(_)): true; case _: false; }) && tsRecv.ty != null && switch (tsRecv.ty) {
							case TTyScalar(TSString) | TTyNamed("String", _, []): true;
							case TTyExt(RTRef(false, _, TTyScalar(TSString) | TTyNamed("String", _, []))): true;
							case _: false;
						}):
							return printExpr(ctx, CoreAst.mkExpr(EExt(RERef(false, tsRecv)), exprTy, inner.span), PSOperand, POUnary, null);
						case _:
					}
					var innerIsImmutRef = (inner.ty != null && switch (inner.ty) {
						case TTyExt(RTRef(false, _, _)): true;
						case _: false;
					}) || switch (inner.kind) {
						case EIdent(id): ctx.borrowedImmutParams.exists(id);
						case _: false;
					};
					if (innerIsImmutRef) {
						return printExpr(ctx, inner, PSOperand, POUnary, null);
					}
				} else {
					var innerIsMutRef = (inner.ty != null && switch (inner.ty) {
						case TTyExt(RTRef(true, _, _)): true;
						case _: false;
					}) || switch (inner.kind) {
						case EIdent(id): ctx.borrowedMutParams.exists(id);
						case _: false;
					};
					if (innerIsMutRef) {
						return printExpr(ctx, inner, PSOperand, POUnary, null);
					}
				}
				var opStr = isMut ? "&mut " : "&";
				switch (inner.kind) {
					case ECall(TCTFreeFunc(fnName, _), [arg]) if (fnName == "Some" || fnName == "Option::Some"):
						var argIsNarrowed = switch (arg.kind) {
							case EIdent(id): ctx.narrowedOptionNames.exists(id);
							case _: false;
						};
						if (isBorrowedRefExpr(ctx, arg) || argIsNarrowed) {
							return opStr + fnName + "(" + printRootExpr(ctx, arg) + ".clone())";
						}
					case EExt(REStructLit("Option::Some", [{value: arg}], null)):
						var argIsNarrowed = switch (arg.kind) {
							case EIdent(id): ctx.narrowedOptionNames.exists(id);
							case _: false;
						};
						if (isBorrowedRefExpr(ctx, arg) || argIsNarrowed) {
							return opStr + "Option::Some(" + printRootExpr(ctx, arg) + ".clone())";
						}
					case _:
				}
				if (!isMut) {
					switch (inner.kind) {
						case EExt(REMatchArm(subj, arms)):
							var optInner:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = switch (subj.kind) {
								case EExt(REClone(ci)) if (isDirectPlaceExpr(ci) && !hasBoxedSelfField(ctx, ci)): ci;
								case _: null;
							};
							if (optInner != null && isOptionUnwrapMatch(arms)) {
								var prevLV = ctx.inLValue;
								ctx.inLValue = true;
								var subjStr = printExpr(ctx, optInner, PSOperand, POUnary, null);
								ctx.inLValue = prevLV;
								var armParts:Array<String> = [];
								for (arm in arms) {
									armParts.push(printPattern(ctx, arm.pat) + " => " + printRootExpr(ctx, arm.value));
								}
								return "match &" + subjStr + " { " + armParts.join(", ") + " }";
							}
						case _:
					}
				} else {
					switch (inner.kind) {
						case EExt(REMatchArm(subj, arms)):
							var optInner:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = switch (subj.kind) {
								case EExt(REClone(ci)) if (isDirectPlaceExpr(ci) && !hasBoxedSelfField(ctx, ci)): ci;
								case _ if (isDirectPlaceExpr(subj) && !hasBoxedSelfField(ctx, subj)): subj;
								case _: null;
							};
							if (optInner != null && isOptionUnwrapMatch(arms)) {
								var prevLV = ctx.inLValue;
								ctx.inLValue = true;
								var subjStr = printExpr(ctx, optInner, PSReceiver, POPostfix, null);
								ctx.inLValue = prevLV;
								var armParts:Array<String> = [];
								for (arm in arms) {
									armParts.push(printPattern(ctx, arm.pat) + " => " + printRootExpr(ctx, arm.value));
								}
								return "match " + subjStr + ".as_mut() { " + armParts.join(", ") + " }";
							}
						case _:
					}
				}
				var refTarget = switch (inner.kind) {
					case EExt(REClone(clonedInner)) if (isDirectPlaceExpr(clonedInner) && !hasBoxedSelfField(ctx, clonedInner)): clonedInner;
					case _: inner;
				};
				if (!isMut) {
					switch (refTarget.kind) {
						case EIdent(staticName) if (brbr.targets.rust.passes.RustCallNormalizePass.lazyLockStatics.exists(staticName)):
							return "&*" + staticName;
						case _:
					}
				}
				var prevLV = ctx.inLValue;
				if (isDirectPlaceExpr(refTarget) && !hasBoxedSelfField(ctx, refTarget)) {
					ctx.inLValue = true;
				}
				var refStr = opStr + printExpr(ctx, refTarget, PSOperand, POUnary, null);
				ctx.inLValue = prevLV;
				refStr;
			case REDeref(inner):
				"*" + printExpr(ctx, inner, PSOperand, POUnary, null);
			case REClone(inner):
				var cloneTarget = switch (inner.kind) {
					case EExt(REClone(clonedInner)): clonedInner;
					case _: inner;
				};
				var prevLV = ctx.inLValue;
				if (isDirectPlaceExpr(cloneTarget) && !hasBoxedSelfField(ctx, cloneTarget)) {
					ctx.inLValue = true;
				}
				var isBorrowedIdent = switch (cloneTarget.kind) {
					case EIdent(id): ctx.borrowedImmutParams.exists(id);
					case _: false;
				};
				var isBorrowedStrIdent = switch (cloneTarget.kind) {
					case EIdent(id): ctx.borrowedStrParams.exists(id);
					case EExt(REDeref({kind: EIdent(id)})): ctx.borrowedStrParams.exists(id);
					case _: false;
				};
				var isBorrowedStrTy = cloneTarget.ty != null && switch (cloneTarget.ty) {
					case TTyExt(RTRef(false, _, TTyScalar(TSString) | TTyNamed("str", _, []))): true;
					case _: false;
				};
				var innerStr = printExpr(ctx, cloneTarget, PSReceiver, POPostfix, null);
				var cloneStr = if (isBorrowedStrIdent || isBorrowedStrTy) {
					var derefBase = switch (cloneTarget.kind) {
						case EExt(REDeref(dInner)): printExpr(ctx, dInner, PSReceiver, POPostfix, null);
						case _: innerStr;
					};
					derefBase + ".to_string()";
				} else if (isBorrowedIdent) {
					"(*" + innerStr + ").clone()";
				} else if (StringTools.endsWith(innerStr, ".clone()")) {
					innerStr;
				} else {
					innerStr + ".clone()";
				};
				ctx.inLValue = prevLV;
				cloneStr;
			case REMoveClosure(params, retType, body):
				var pParts:Array<String> = [];
				for (p in params) {
					var prefix = p.isMutable ? "mut " : "";
					pParts.push(prefix + p.name + ": " + RustPrinterType.printType(p.ty));
				}
				var sig = "move |" + pParts.join(", ") + "|";
				if (retType != null) {
					sig += " -> " + RustPrinterType.printType(retType);
				}
				sig + " " + printInlineBlock(ctx, body);
			case REBorrowClosure(params, retType, body):
				var pParts:Array<String> = [];
				for (p in params) {
					var prefix = p.isMutable ? "mut " : "";
					pParts.push(prefix + p.name + ": " + RustPrinterType.printType(p.ty));
				}
				var sig = "|" + pParts.join(", ") + "|";
				if (retType != null) {
					sig += " -> " + RustPrinterType.printType(retType);
				}
				sig + " " + printInlineBlock(ctx, body);
			case RETryOp(inner):
				printExpr(ctx, inner, PSReceiver, POPostfix, null) + "?";
			case RERcRefCellNew(inner):
				var innerStr = printRootExpr(ctx, inner);
				if (innerStr == "unreachable!()" || StringTools.startsWith(innerStr, "panic!(")) {
					innerStr;
				} else {
					"std::rc::Rc::new(std::cell::RefCell::new(" + innerStr + "))";
				}
			case REBorrowCall(recv, isMut):
				var method = isMut ? ".borrow_mut()" : ".borrow()";
				printExpr(ctx, recv, PSReceiver, POPostfix, null) + method;
			case REVecMacro(elems):
				var parts:Array<String> = [];
				for (e in elems) {
					parts.push(printRootExpr(ctx, e));
				}
				"vec![" + parts.join(", ") + "]";
			case RESliceLit(elems):
				var parts:Array<String> = [];
				for (e in elems) {
					parts.push(printRootExpr(ctx, e));
				}
				"&[" + parts.join(", ") + "]";
			case REVecWithCapacity(cap):
				var capIsLit = switch (cap.kind) {
					case ELit(TLInt(_)): true;
					case _: false;
				};
				var capStr = capIsLit ? printRootExpr(ctx, cap) : "(" + printRootExpr(ctx, cap) + ") as usize";
				"Vec::with_capacity(" + capStr + ")";
			case REFormatMacro(fmt, args):
				var flatFmt = new StringBuf();
				var flatArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				var ok = flattenFormatMacro(fmt, args, flatFmt, flatArgs);
				var parts:Array<String> = [escapeRustString(ok ? flatFmt.toString() : fmt)];
				var targetArgs = ok ? flatArgs : args;
				for (a in targetArgs) {
					var needsDebug = a.ty != null && switch (a.ty) {
						case TTyNullable(_) | TTyArray(_, _): true;
						case TTyNamed(_, rn, _) if (rn == "HashMap" || rn == "HashSet" || rn == "Map" || StringTools.endsWith(rn, "::HashMap") || StringTools.endsWith(rn, "::HashSet")): true;
						case TTyExt(RTRef(_, _, TTyNullable(_) | TTyArray(_, _))): true;
						case TTyExt(RTRef(_, _, TTyNamed(_, rn, _))) if (rn == "HashMap" || rn == "HashSet" || rn == "Map" || StringTools.endsWith(rn, "::HashMap") || StringTools.endsWith(rn, "::HashSet")): true;
						case _: false;
					};
					if (needsDebug) {
						parts.push("format!(\"{:?}\", " + printRootExpr(ctx, a) + ")");
					} else {
						var fmtArgStr = switch (a.kind) {
							case ECall(TCTMethod(r, "to_string"), []) if (switch (r.kind) { case ELit(TLString(_)): true; case _: false; }):
								printRootExpr(ctx, r);
							case EExt(REClone(inner)) if (isDirectPlaceExpr(inner) && !hasBoxedSelfField(ctx, inner) && (switch (inner.kind) { case EField(_, _) | EIndex(_, _): true; case _: false; })):
								printLValueExpr(ctx, inner);
							case _ if (isDirectPlaceExpr(a) && !hasBoxedSelfField(ctx, a) && (switch (a.kind) { case EField(_, _) | EIndex(_, _): true; case _: false; })):
								printLValueExpr(ctx, a);
							case EExt(REPathCall(segs, innerArgs)) if (segs.length == 3 && segs[0] == "crate" && segs[1] == "boring_rt" && (segs[2] == "str_substring" || segs[2] == "str_char_at")):
								var viewName = segs[2] == "str_substring" ? "str_substring_view" : "str_char_at_view";
								printExprExt(ctx, REPathCall(["crate", "boring_rt", viewName], innerArgs), a.ty);
							case ECall(TCTStaticMethod("Type", "enum_constructor"), [e0]):
								"(" + printRootExpr(ctx, e0) + ").__enum_constructor_str()";
							case EExt(REIfExpr(cond, thenExpr, elseExpr)) if (elseExpr != null && isStringLitOrToString(thenExpr) && isStringLitOrToString(elseExpr)):
								"if " + printRootExpr(ctx, cond) + " { " + printStrippedStringLit(ctx, thenExpr) + " } else { " + printStrippedStringLit(ctx, elseExpr) + " }";
							case _:
								printRootExpr(ctx, a);
						};
						parts.push(fmtArgStr);
					}
				}
				"format!(" + parts.join(", ") + ")";
			case REMatchArm(subject, arms):
				var borrowOptSubj:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = switch (subject.kind) {
					case EExt(REClone(ci)) if (isDirectPlaceExpr(ci) && !hasBoxedSelfField(ctx, ci) && canBorrowOptionMatchArms(arms)): ci;
					case EIdent(id) if (ctx.borrowedImmutParams.exists(id) && canBorrowOptionMatchArms(arms)): subject;
					case _: null;
				};
				if (borrowOptSubj != null) {
					var bSubjStr = switch (borrowOptSubj.kind) {
						case EIdent(id) if (ctx.borrowedImmutParams.exists(id)): id;
						case EExt(REDeref({kind: EIdent(id)})) if (ctx.borrowedImmutParams.exists(id)): id;
						case _:
							var prevLV = ctx.inLValue;
							ctx.inLValue = true;
							var s = "&" + printExpr(ctx, borrowOptSubj, PSOperand, POUnary, null);
							ctx.inLValue = prevLV;
							s;
					};
					var bParts:Array<String> = [];
					for (arm in arms) {
						var patStr = printPattern(ctx, arm.pat);
						var binds:Array<String> = [];
						collectPatternBindings(arm.pat, binds);
						var added:Array<String> = [];
						for (bn in binds) {
							if (!ctx.borrowedImmutParams.exists(bn)) {
								ctx.borrowedImmutParams.set(bn, true);
								added.push(bn);
							}
						}
						var valStr = printRootExpr(ctx, arm.value);
						for (bn in added) {
							ctx.borrowedImmutParams.remove(bn);
						}
						bParts.push(patStr + " => " + valStr);
					}
					return "match " + bSubjStr + " { " + bParts.join(", ") + " }";
				}
				var subjStr = switch (subject.kind) {
					case EIdent(id) if (ctx.borrowedStrParams.exists(id)):
						id + ".to_string()";
					case EIdent(id) if (ctx.borrowedImmutParams.exists(id)):
						"(*" + id + ").clone()";
					case EExt(REClone({kind: EIdent(id)})) if (ctx.borrowedStrParams.exists(id)):
						id + ".to_string()";
					case EExt(REClone({kind: EIdent(id)})) if (ctx.borrowedImmutParams.exists(id)):
						"(*" + id + ").clone()";
					case EExt(REClone({kind: EIdent(id), ty: innerTy})) if (StringTools.startsWith(id, "_boring_res_") || (innerTy != null && switch (innerTy) {
						case TTyResult(okTy, errTy):
							(switch (okTy) { case TTyParam(_): true; case _: false; })
							|| (switch (errTy) { case TTyParam(_): true; case _: false; });
						case _: false;
					})):
						id;
					case _:
						printCondExpr(ctx, subject);
				};
				var parts:Array<String> = [];
				var hasStrLitArm = false;
				var hasWildArm = false;
				var hasIntLitArm = false;
				for (arm in arms) {
					if (patternIsStringLit(arm.pat)) hasStrLitArm = true;
					switch (arm.pat) {
						case PWildcard | PBind(_, _): hasWildArm = true;
						case PLit({kind: ELit(TLInt(_))}): hasIntLitArm = true;
						case _:
					}
					var patStr = printPattern(ctx, arm.pat);
					var binds:Array<String> = [];
					collectPatternBindings(arm.pat, binds);
					var saved = shadowBorrowedParams(ctx, binds);
					var guardStr = arm.guard == null ? "" : " if " + printCondExpr(ctx, arm.guard);
					var valStr = printRootExpr(ctx, arm.value);
					restoreBorrowedParams(ctx, saved);
					parts.push(patStr + guardStr + " => " + valStr);
				}
				if (!hasWildArm && hasIntLitArm) {
					parts.push("_ => unreachable!()");
				}
				var finalSubjStr = (hasStrLitArm && isStringType(subject.ty) && !StringTools.endsWith(subjStr, ".as_str()"))
					? (subjStr + ".as_str()")
					: subjStr;
				"match " + finalSubjStr + " { " + parts.join(", ") + " }";
			case REIfExpr(cond, thenExpr, elseExpr):
				printIfExpr(ctx, cond, thenExpr, elseExpr);
			case REStructLit(typeName, fields, spread):
				if (typeName == "Option::Some" && fields.length == 1 && spread == null) {
					return "Option::Some(" + printRootExpr(ctx, fields[0].value) + ")";
				}
				var fieldStrs:Array<String> = [for (f in fields) printRootExpr(ctx, f.value)];
				var parts:Array<String> = [];
				var hoistOrder:Array<Int> = [];
				var hoistedMap = new Map<Int, Bool>();
				var fi = 0;
				while (fi < fields.length) {
					var f = fields[fi];
					var vStr = fieldStrs[fi];
					var movedIdent:Null<String> = switch (f.value.kind) {
						case EIdent(id) if (!isKnownCopyScalar(f.value.ty)): id;
						case EExt(REClone({kind: EIdent(id)})) if (!isKnownCopyScalar(f.value.ty) && !ctx.borrowedImmutParams.exists(id) && !ctx.borrowedStrParams.exists(id)): id;
						case _: null;
					};
					var wasClonedIdent = switch (f.value.kind) {
						case EExt(REClone({kind: EIdent(_)})): true;
						case _: false;
					};
					if (movedIdent != null) {
						var id = movedIdent;
						var usedLater = false;
						var canHoistAll = spread == null;
						var hoistCandidates:Array<Int> = [];
						var fj = fi + 1;
						while (fj < fields.length) {
							var laterStr = fieldStrs[fj];
							var mentions = laterStr.indexOf(id + ".") >= 0 || laterStr.indexOf("&" + id) >= 0 || laterStr.indexOf("&(" + id + ")") >= 0 || laterStr.indexOf("(" + id + ")") >= 0 || laterStr.indexOf("(" + id + ",") >= 0 || laterStr == id;
							if (mentions) {
								usedLater = true;
								if (canHoistAll) {
									var laterKindSafe = !(switch (fields[fj].value.kind) {
										case EExt(REMoveClosure(_, _, _)): true;
										case _: false;
									});
									var onlyBorrowed = laterStr.indexOf("&" + id) >= 0 || laterStr.indexOf("&(" + id + ")") >= 0 || laterStr.indexOf(id + ".") >= 0;
									var shadowedArmMove = laterStr.indexOf("Option::Some(" + id + ") => " + id) >= 0;
									var hasBareMove = !shadowedArmMove && (laterStr == id || laterStr.indexOf("=> " + id + " ") >= 0 || laterStr.indexOf("=> " + id + "}") >= 0 || laterStr.indexOf("=> " + id + ",") >= 0);
									if (laterKindSafe && onlyBorrowed && !hasBareMove) {
										hoistCandidates.push(fj);
									} else {
										canHoistAll = false;
									}
								}
							}
							fj = fj + 1;
						}
						if (usedLater) {
							if (canHoistAll && hoistCandidates.length > 0) {
								for (hi in hoistCandidates) {
									if (!hoistedMap.exists(hi)) {
										hoistedMap.set(hi, true);
										hoistOrder.push(hi);
									}
								}
								if (wasClonedIdent) {
									vStr = id;
								}
							} else if (!wasClonedIdent) {
								vStr = vStr + ".clone()";
							}
						}
					} else switch (f.value.kind) {
						case EExt(REVecMacro([elem])):
							var usedLaterIds:Array<String> = [];
							var elemIdents = collectSimpleIdents(elem);
							var fj = fi + 1;
							while (fj < fields.length) {
								var laterStr = fieldStrs[fj];
								for (cand in elemIdents) {
									if (laterStr == cand || laterStr.indexOf(cand + ".") >= 0 || laterStr.indexOf("&" + cand) >= 0) {
										if (usedLaterIds.indexOf(cand) < 0) usedLaterIds.push(cand);
									}
								}
								fj = fj + 1;
							}
							if (usedLaterIds.length > 0) {
								switch (elem.kind) {
									case EIdent(id) if (!isKnownCopyScalar(elem.ty)):
										vStr = "vec![" + id + ".clone()]";
									case ERecordLit(rTyName, rFields):
										var clonedFields:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
										for (rf in rFields) {
											var rv = rf.value;
											switch (rv.kind) {
												case EIdent(id) if (usedLaterIds.indexOf(id) >= 0 && !isKnownCopyScalar(rv.ty)):
													rv = CoreAst.mkExpr(EExt(REClone(rv)), rv.ty, rv.span);
												case _:
											}
											clonedFields.push({name: rf.name, value: rv});
										}
										var clonedElem = CoreAst.mkExpr(ERecordLit(rTyName, clonedFields), elem.ty, elem.span);
										vStr = printRootExpr(ctx, CoreAst.mkExpr(EExt(REVecMacro([clonedElem])), f.value.ty, f.value.span));
									case _:
								}
							}
						case _:
					}
					if (hoistedMap.exists(fi)) {
						vStr = "__sf_" + fi;
					}
					var alreadyBoxed = (switch (f.value.kind) {
						case EExt(REBoxNew(_)): true;
						case _: false;
					}) || StringTools.startsWith(vStr, "Box::new(") || StringTools.startsWith(vStr, "std::boxed::Box::new(") || StringTools.endsWith(vStr, ".map(Box::new)");
					if (isBoxedSelfField(ctx, typeName, f.name)) {
						if (!alreadyBoxed) {
							var bKey = (typeName == "Self" ? ctx.currentStructName : typeName) + "." + f.name;
							var isOpt = !ctx.boxedFieldNullable.exists(bKey) || ctx.boxedFieldNullable.get(bKey);
							vStr = isOpt ? (vStr + ".map(Box::new)") : ("Box::new(" + vStr + ")");
						}
					} else if (ctx.enumBoxedFields.exists(typeName) && !alreadyBoxed) {
						var ebm = ctx.enumBoxedFields.get(typeName);
						var escF = RustImports.escapeFieldName(f.name);
						if (ebm.exists(f.name) || ebm.exists(escF)) {
							var eNullMap = ctx.enumBoxedFieldNullable.exists(typeName) ? ctx.enumBoxedFieldNullable.get(typeName) : null;
							var isOpt = eNullMap != null && ((eNullMap.exists(f.name) && eNullMap.get(f.name)) || (eNullMap.exists(escF) && eNullMap.get(escF)));
							vStr = isOpt ? (vStr + ".map(Box::new)") : ("Box::new(" + vStr + ")");
						}
					} else if (ctx.structFieldTypes.exists(typeName)) {
						var sfMap = ctx.structFieldTypes.get(typeName);
						var escF = RustImports.escapeFieldName(f.name);
						var declFTy = sfMap.exists(escF) ? sfMap.get(escF) : (sfMap.exists(f.name) ? sfMap.get(f.name) : null);
						if (declFTy != null && f.value.ty != null) {
							var declIsOpt = switch (declFTy) { case TTyNullable(_): true; case _: false; };
							var valIsOpt = switch (f.value.ty) { case TTyNullable(_): true; case _: false; };
							if (declIsOpt && !valIsOpt && vStr != "None" && vStr != "None.clone()" && !StringTools.startsWith(vStr, "Some(")) {
								vStr = "Some(" + vStr + ")";
							} else if (!declIsOpt && valIsOpt) {
								var valIdent = switch (f.value.kind) {
									case EIdent(id): id;
									case EExt(REClone({kind: EIdent(id)})): id;
									case _: null;
								};
								if (valIdent == null || !ctx.narrowedOptionNames.exists(valIdent)) {
									vStr = "match " + vStr + " { Option::Some(__v) => __v, Option::None => unreachable!() }";
								}
							}
						}
					}
					parts.push(RustImports.escapeFieldName(f.name) + ": " + vStr);
					fi = fi + 1;
				}
				var pFields = ctx.structPhantomFields.get(typeName == "Self" ? ctx.currentStructName : typeName);
				if (pFields != null) {
					for (pf in pFields) {
						parts.push(pf + ": std::marker::PhantomData");
					}
				}
				if (spread != null) {
					parts.push(".." + printRootExpr(ctx, spread));
				}
				var structLitStr = if (parts.length == 0) {
					typeName + " {}";
				} else {
					typeName + " { " + parts.join(", ") + " }";
				};
				if (hoistOrder.length > 0) {
					var letParts:Array<String> = [];
					for (hi in hoistOrder) {
						letParts.push("let __sf_" + hi + " = " + fieldStrs[hi] + ";");
					}
					"{ " + letParts.join(" ") + " " + structLitStr + " }";
				} else {
					structLitStr;
				}
			case REPathCall(segments, args):
				var isStrRtFirst = segments.length == 3
					&& segments[0] == "crate"
					&& segments[1] == "boring_rt"
					&& switch (segments[2]) {
						case "bytes_of_string" | "parse_int" | "parse_float"
							| "str_char_at" | "str_char_at_view" | "str_char_code_at" | "str_substring" | "str_substring_view"
							| "str_last_index_of": true;
						case _: false;
					};
				var isStrRtSecond = segments.length == 3
					&& segments[0] == "crate"
					&& segments[1] == "boring_rt"
					&& segments[2] == "str_last_index_of";
				var parts:Array<String> = [];
				for (ai in 0...args.length) {
					var a = args[ai];
					var alreadyRef = switch (a.kind) {
						case EExt(RERef(_, _)): true;
						case _: false;
					};
					if (!alreadyRef && ((ai == 0 && isStrRtFirst) || (ai == 1 && isStrRtSecond))) {
						var innerArg = switch (a.kind) {
							case EExt(REClone(inner)) if (isDirectPlaceExpr(inner) && !hasBoxedSelfField(ctx, inner)): inner;
							case _: a;
						};
						if (!hasBoxedSelfField(ctx, innerArg)) {
							switch (innerArg.kind) {
								case EIdent(staticName) if (brbr.targets.rust.passes.RustCallNormalizePass.lazyLockStatics.exists(staticName)):
									parts.push("&*" + staticName);
									continue;
								case _:
							}
						}
						var prevStrLV = ctx.inLValue;
						if (isDirectPlaceExpr(innerArg) && !hasBoxedSelfField(ctx, innerArg)) {
							ctx.inLValue = true;
						}
						parts.push("&(" + printRootExpr(ctx, innerArg) + ")");
						ctx.inLValue = prevStrLV;
					} else {
						parts.push(printRootExpr(ctx, a));
					}
				}
				if (segments.length == 4 && segments[0] == "std" && segments[1] == "sync" && segments[2] == "Arc" && segments[3] == "from" && parts.length == 1 && StringTools.startsWith(parts[0], "vec![") && StringTools.endsWith(parts[0], "]")) {
					parts[0] = "[" + parts[0].substr(5, parts[0].length - 6) + "]";
				}
				if (segments.length == 3 && segments[0] == "crate" && segments[1] == "boring_rt" && (segments[2] == "str_substring" || segments[2] == "str_substring_view") && parts.length == 2) {
					parts.push("i32::MAX");
				}
				if (segments.length == 3 && segments[0] == "crate" && segments[1] == "boring_rt" && segments[2] == "array_splice" && parts.length == 3 && StringTools.startsWith(parts[0], "&mut ")) {
					var arrBase = parts[0].substr(5);
					if (parts[1].indexOf(arrBase) >= 0 || parts[2].indexOf(arrBase) >= 0) {
						return "{ let __splice_pos = " + parts[1] + "; let __splice_len = " + parts[2] + "; crate::boring_rt::array_splice(" + parts[0] + ", __splice_pos, __splice_len) }";
					}
				}
				if (segments.length == 3 && segments[0] == "crate" && segments[1] == "boring_rt" && segments[2] == "array_concat" && args.length == 2) {
					switch (args[0].kind) {
						case EExt(REVecMacro(elems)) if (elems.length > 0):
							var isBorrowed = (args[1].ty != null && switch (args[1].ty) {
								case TTyExt(RTRef(_, _, _)): true;
								case _: false;
							}) || switch (args[1].kind) {
								case EExt(RERef(_, _)): true;
								case EIdent(id): ctx.borrowedImmutParams.exists(id);
								case _: false;
							};
							var bindLines:Array<String> = [];
							var pushLines:Array<String> = [];
							for (ei in 0...elems.length) {
								bindLines.push("let __ac_e" + ei + " = " + printRootExpr(ctx, elems[ei]) + ";");
								pushLines.push("__ac_out.push(__ac_e" + ei + ");");
							}
							var restStr = printRootExpr(ctx, args[1]);
							var extendExpr = isBorrowed ? "__ac_out.extend_from_slice(__ac_rest.as_ref());" : "__ac_out.extend(__ac_rest);";
							return "{ " + bindLines.join(" ") + " let __ac_rest = " + restStr + "; let mut __ac_out = Vec::with_capacity(" + elems.length + " + __ac_rest.len()); " + pushLines.join(" ") + " " + extendExpr + " __ac_out }";
						case _:
					}
				}
				if (segments.length == 2 && segments[0] == "Html" && segments[1] == "select" && parts.length == 4) {
					return "Html::select_opt(" + parts.join(", ") + ")";
				}
				segments.join("::") + "(" + parts.join(", ") + ")";
			case REUnsafe(body):
				"unsafe " + printInlineBlock(ctx, body);
			case REBoxNew(inner):
				"std::boxed::Box::new(" + printRootExpr(ctx, inner) + ")";
			case REStructEnumMatch(subject, arms):
				var ccSubjName:Null<String> = switch (subject.kind) {
					case EIdent(id) if (ctx.i32CharCodeLocals.exists(id)): id;
					case EExt(REClone({kind: EIdent(id)})) if (ctx.i32CharCodeLocals.exists(id)): id;
					case _: null;
				};
				if (ccSubjName != null && arms.length >= 1 && arms.length <= 2
					&& !arms[0].isWildcard && arms[0].enumName == "Option" && arms[0].variantName == "Some"
					&& arms[0].fields.length == 1
					&& (arms.length == 1 || arms[1].isWildcard)) {
					var bName = RustImports.escapeFieldName(arms[0].fields[0].bind);
					var bodyStr = printRootExpr(ctx, arms[0].value);
					return "if " + ccSubjName + " >= 0 { let " + bName + " = " + ccSubjName + "; " + bodyStr + " }";
				}
				var borrowOptStructSubj:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = switch (subject.kind) {
					case EExt(REClone(ci)) if (isDirectPlaceExpr(ci) && !hasBoxedSelfField(ctx, ci)): ci;
					case EIdent(id) if (ctx.borrowedImmutParams.exists(id)): subject;
					case _: null;
				};
				if (borrowOptStructSubj != null && arms.length >= 1) {
					var canBorrowOpt = false;
					var allOk = true;
					for (arm in arms) {
						if (arm.isWildcard || (arm.enumName == "Option" && arm.variantName == "None" && arm.fields.length == 0)) {
						} else if (arm.enumName == "Option" && arm.variantName == "Some" && arm.fields.length == 1 && arm.fields[0].name != ".." && arm.fields[0].bind != "_") {
							if (!exprOnlyUsesIdentByImmutRef(arm.value, arm.fields[0].bind)) {
								allOk = false;
								break;
							}
							canBorrowOpt = true;
						} else {
							allOk = false;
							break;
						}
					}
					if (canBorrowOpt && allOk) {
						var bSubjStr = switch (borrowOptStructSubj.kind) {
							case EIdent(id) if (ctx.borrowedImmutParams.exists(id)): id;
							case _: "&" + printLValueExpr(ctx, borrowOptStructSubj);
						};
						var bParts:Array<String> = [];
						for (arm in arms) {
							if (arm.isWildcard) {
								bParts.push("_ => " + printRootExpr(ctx, arm.value));
							} else if (arm.variantName == "None") {
								bParts.push("Option::None => " + printRootExpr(ctx, arm.value));
							} else {
								var bn = arm.fields[0].bind;
								var escBn = RustImports.escapeFieldName(bn);
								var added = !ctx.borrowedImmutParams.exists(bn);
								if (added) ctx.borrowedImmutParams.set(bn, true);
								var valStr = printRootExpr(ctx, arm.value);
								if (added) ctx.borrowedImmutParams.remove(bn);
								bParts.push("Option::Some(" + escBn + ") => " + valStr);
							}
						}
						return "match " + bSubjStr + " { " + bParts.join(", ") + " }";
					}
				}
				var parts:Array<String> = [];
				var hasBindings = false;
				var isUnitMatch = exprTy != null && switch (exprTy) {
					case TTyScalar(TSVoid | TSUnit): true;
					case _: false;
				};
				var prelimIsOwnedSubj = switch (subject.kind) {
					case ECall(_, _) | EBlockExpr(_, _) | ELit(_): true;
					case EExt(REPathCall(_, _) | REStructLit(_, _, _) | REVecMacro(_) | REFormatMacro(_, _) | REStructEnumMatch(_, _) | REMatchArm(_, _) | REStaticMutexGet(_)): true;
					case EIdent(id) if ((StringTools.startsWith(id, "_boring_subj_") || StringTools.startsWith(id, "_boring_res_")) && !ctx.borrowedImmutParams.exists(id) && !ctx.refLocals.exists(id)): true;
					case _: false;
				};
				var prelimIsGenericResult = subject.ty != null && switch (subject.ty) {
					case TTyResult(okTy, errTy):
						(switch (okTy) { case TTyParam(_): true; case _: false; })
						|| (switch (errTy) { case TTyParam(_): true; case _: false; });
					case _: false;
				};
				var subjIsTrueRef = prelimIsOwnedSubj && switch (subject.kind) {
					case EIdent(sid): ctx.refLocals.exists(sid);
					case EExt(RERef(_, _)): true;
					case _: false;
				};
				for (arm in arms) {
					var unboxStmts:Array<String> = [];
					var patStr = if (arm.isWildcard) {
						"_";
					} else if (arm.fields.length == 0) {
						arm.enumName + "::" + arm.variantName;
					} else if (arm.enumName == "Result" || arm.enumName == "Option") {
						var tParts:Array<String> = [];
						var subjIsRef = isBorrowedRefExpr(ctx, subject);
						for (f in arm.fields) {
							if (f.name == "..") {
								tParts.push("..");
							} else {
								if (f.bind != "_") {
									hasBindings = true;
								}
								if (f.bind == "_") {
									tParts.push("_");
								} else {
									var escB = RustImports.escapeFieldName(f.bind);
									var needMut = !subjIsRef && exprMutatesIdent(arm.value, f.bind);
									tParts.push(needMut ? ("mut " + escB) : escB);
								}
							}
						}
						arm.enumName + "::" + arm.variantName + "(" + tParts.join(", ") + ")";
					} else {
						var boxKey = arm.enumName + "::" + arm.variantName;
						var bm = ctx.enumBoxedFields.exists(boxKey) ? ctx.enumBoxedFields.get(boxKey) : null;
						var fParts:Array<String> = [];
						var hasRest = false;
						for (f in arm.fields) {
							if (f.name == "..") {
								hasRest = true;
								fParts.push("..");
							} else {
								if (f.bind != "_") {
									hasBindings = true;
								}
								var escName = RustImports.escapeFieldName(f.name);
								var escBind = RustImports.escapeFieldName(f.bind);
								if (f.bind == "_") {
									fParts.push(escName + ": _");
								} else if (f.bind == f.name) {
									fParts.push(escName);
								} else {
									fParts.push(escName + ": " + escBind);
								}
								if (bm != null && f.bind != "_" && (bm.exists(f.name) || bm.exists(escName))) {
									if (subjIsTrueRef && !prelimIsGenericResult) {
										unboxStmts.push("let " + escBind + " = (**" + escBind + ").clone();");
									} else {
										unboxStmts.push("let " + escBind + " = *" + escBind + ";");
									}
								}
							}
						}
						if (!hasRest) {
							fParts.push("..");
						}
						arm.enumName + "::" + arm.variantName + " { " + fParts.join(", ") + " }";
					};
					var armValStr = printRootExpr(ctx, arm.value);
					if (isUnitMatch) {
						var stripped = StringTools.trim(armValStr);
						if (StringTools.startsWith(stripped, "{") && StringTools.endsWith(stripped, "}")) {
							var inner = StringTools.trim(stripped.substr(1, stripped.length - 2));
							if (inner == "None" || inner == "Option::None") {
								armValStr = "{}";
							} else if (inner.length > 0 && !StringTools.endsWith(inner, ";")) {
								armValStr = "{ " + inner + "; }";
							}
						} else if (stripped == "None" || stripped == "Option::None") {
							armValStr = "{}";
						} else if (stripped.length > 0 && !StringTools.endsWith(stripped, ";") && !StringTools.endsWith(stripped, "}")) {
							armValStr = "{ " + stripped + "; }";
						}
					}
					if (unboxStmts.length > 0) {
						var trimmedArm = StringTools.trim(armValStr);
						if (StringTools.startsWith(trimmedArm, "{") && StringTools.endsWith(trimmedArm, "}")) {
							armValStr = "{ " + unboxStmts.join(" ") + " " + StringTools.trim(trimmedArm.substr(1, trimmedArm.length - 2)) + " }";
						} else {
							armValStr = "{ " + unboxStmts.join(" ") + " " + trimmedArm + " }";
						}
					}
					parts.push(patStr + " => " + armValStr);
				}
				var hasWildcard = false;
				var hasOkOrSome = false;
				var hasErrOrNone = false;
				for (arm in arms) {
					if (arm.isWildcard) hasWildcard = true;
					else if ((arm.enumName == "Result" && arm.variantName == "Ok") || (arm.enumName == "Option" && arm.variantName == "Some")) hasOkOrSome = true;
					else if ((arm.enumName == "Result" && arm.variantName == "Err") || (arm.enumName == "Option" && arm.variantName == "None")) hasErrOrNone = true;
				}
				var allArmsReturn = arms.length > 0;
				for (arm in arms) {
					var armReturns = switch (arm.value.kind) {
						case EExt(REBlockUnit(ss)) | EBlockExpr(ss, null) if (ss.length > 0):
							switch (ss[ss.length - 1]) {
								case SReturn(_, _): true;
								case _: false;
							}
						case _: false;
					};
					if (!armReturns) { allArmsReturn = false; break; }
				}
				if (!hasWildcard && ((hasOkOrSome && !hasErrOrNone) || (hasErrOrNone && !hasOkOrSome))) {
					parts.push(allArmsReturn ? "_ => unreachable!()" : "_ => {}");
				} else if (isUnitMatch && !hasWildcard && !hasOkOrSome && !hasErrOrNone) {
					parts.push(allArmsReturn ? "_ => unreachable!()" : "_ => {}");
				}
				var subjStr = printCondExpr(ctx, subject);
				var isOwnedMatchSubj = switch (subject.kind) {
					case ECall(_, _) | EBlockExpr(_, _) | ELit(_): true;
					case EExt(REPathCall(_, _) | REStructLit(_, _, _) | REVecMacro(_) | REFormatMacro(_, _) | REStructEnumMatch(_, _) | REMatchArm(_, _) | REStaticMutexGet(_)): true;
					case EIdent(id) if ((StringTools.startsWith(id, "_boring_subj_") || StringTools.startsWith(id, "_boring_res_")) && !ctx.borrowedImmutParams.exists(id) && !ctx.refLocals.exists(id)):
						var usedInArms = false;
						for (p in parts) {
							if (p.indexOf(id) >= 0) {
								usedInArms = true;
								break;
							}
						}
						!usedInArms;
					case _: false;
				};
				var isGenericOwnedResult = subject.ty != null && switch (subject.ty) {
					case TTyResult(okTy, errTy):
						(switch (okTy) { case TTyParam(_): true; case _: false; })
						|| (switch (errTy) { case TTyParam(_): true; case _: false; });
					case _: false;
				};
				if (hasBindings && !isOwnedMatchSubj && !isGenericOwnedResult && !StringTools.endsWith(subjStr, ".clone()")) {
					subjStr = subjStr + ".clone()";
				}
				"match " + subjStr + " { " + parts.join(", ") + " }";
			case REStaticMutexGet(name):
				brbr.targets.rust.passes.RustCallNormalizePass.threadLocalStatics.exists(name)
					? name + ".with(|__s| __s.borrow().clone())"
					: "({ let __v = " + name + ".lock().unwrap_or_else(|e| e.into_inner()).clone(); __v })";
			case REStaticMutexSet(name, value):
				brbr.targets.rust.passes.RustCallNormalizePass.threadLocalStatics.exists(name)
					? "{ let __v = " + printRootExpr(ctx, value) + "; " + name + ".with(|__s| *__s.borrow_mut() = __v); }"
					: "{ let __v = " + printRootExpr(ctx, value) + "; *(" + name + ".lock().unwrap_or_else(|e| e.into_inner())) = __v; }";
			case REBlockUnit(stmts):
				printInlineBlock(ctx, stmts);
		};
	}

	public static function patternIsStringLit(pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (pat) {
			case PLit(expr):
				switch (expr.kind) {
					case ELit(TLString(_)): true;
					case _: false;
				}
			case _: false;
		};
	}

	public static function isStringType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyScalar(TSString): true;
			case _: false;
		};
	}

	public static function printPattern(ctx:RustPrintContext, pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>):String {
		return switch (pat) {
			case PWildcard:
				"_";
			case PBind(name, isMutable):
				isMutable ? "mut " + name : name;
			case PLit(expr):
				printRootExpr(ctx, expr);
			case PEnum(enumName, variantName, args):
				var head = (enumName == "") ? variantName : enumName + "::" + variantName;
				if (args.length == 0) {
					head;
				} else {
					var parts:Array<String> = [];
					for (a in args) {
						parts.push(printPattern(ctx, a));
					}
					head + "(" + parts.join(", ") + ")";
				}
			case PRecord(fields):
				if (fields.length == 0) {
					"{}";
				} else {
					var parts:Array<String> = [];
					for (f in fields) {
						parts.push(RustImports.escapeFieldName(f.name) + ": " + printPattern(ctx, f.pattern));
					}
					"{ " + parts.join(", ") + " }";
				}
			case POr(patterns):
				var parts:Array<String> = [];
				for (p in patterns) {
					parts.push(printPattern(ctx, p));
				}
				parts.join(" | ");
		};
	}

	public static function printLit(lit:TLit):String {
		return switch (lit) {
			case TLInt(value, bits, isSigned):
				var suffix = isSigned ? "i" + bits : "u" + bits;
				if (bits == 32 && isSigned) {
					value;
				} else if (bits == 8 || bits == 16 || bits == 32 || bits == 64) {
					value + suffix;
				} else {
					value;
				}
			case TLFloat(canonicalText, bits):
				printFloatLit(canonicalText, bits);
			case TLBool(value):
				value ? "true" : "false";
			case TLString(value):
				escapeRustString(value);
			case TLChar(codePoint):
				escapeRustChar(codePoint);
			case TLNull:
				"None";
		};
	}

	public static function printBinOp(op:TBinOp):String {
		return switch (op) {
			case TBAdd: "+";
			case TBSub: "-";
			case TBMul: "*";
			case TBDiv: "/";
			case TBMod: "%";
			case TBEq: "==";
			case TBNotEq: "!=";
			case TBLt: "<";
			case TBLtEq: "<=";
			case TBGt: ">";
			case TBGtEq: ">=";
			case TBBoolAnd: "&&";
			case TBBoolOr: "||";
			case TBBitAnd: "&";
			case TBBitOr: "|";
			case TBBitXor: "^";
			case TBShl: "<<";
			case TBShr: ">>";
			case TBUShr: ">>";
		};
	}

	public static function printUnOp(op:TUnOp):String {
		return switch (op) {
			case TUNeg: "-";
			case TUNot: "!";
			case TUBitNot: "!";
			case TUPlus: "+";
		};
	}

	static function printFloatLit(text:String, bits:Int):String {
		var mod = bits == 32 ? "f32" : "f64";
		if (text == "NaN") {
			return mod + "::NAN";
		}
		if (text == "Infinity") {
			return mod + "::INFINITY";
		}
		if (text == "-Infinity") {
			return mod + "::NEG_INFINITY";
		}
		var hasDotOrExp = false;
		var i = 0;
		while (i < text.length) {
			var c = text.charCodeAt(i);
			if (c == 46 || c == 101 || c == 69) {
				hasDotOrExp = true;
				break;
			}
			i++;
		}
		return (hasDotOrExp ? text : text + ".0") + mod;
	}

	public static function escapeRustString(s:String):String {
		var buf = new StringBuf();
		buf.add("\"");
		var i = 0;
		while (i < s.length) {
			var c = s.charCodeAt(i);
			switch (c) {
				case 92: buf.add("\\\\");
				case 34: buf.add("\\\"");
				case 10: buf.add("\\n");
				case 13: buf.add("\\r");
				case 9: buf.add("\\t");
				case 0: buf.add("\\0");
				case _:
					if (c >= 32 && c < 127) {
						buf.addChar(c);
					} else if (c >= 0xD800 && c <= 0xDBFF && i + 1 < s.length) {
						var lo = s.charCodeAt(i + 1);
						if (lo >= 0xDC00 && lo <= 0xDFFF) {
							var scalar = 0x10000 + ((c - 0xD800) << 10) + (lo - 0xDC00);
							buf.add("\\u{");
							buf.add(StringTools.hex(scalar).toLowerCase());
							buf.add("}");
							i++;
						} else {
							buf.add("\\u{");
							buf.add(StringTools.hex(c).toLowerCase());
							buf.add("}");
						}
					} else {
						buf.add("\\u{");
						buf.add(StringTools.hex(c).toLowerCase());
						buf.add("}");
					}
			}
			i++;
		}
		buf.add("\"");
		return buf.toString();
	}

	public static function escapeRustChar(codePoint:Int):String {
		var body = switch (codePoint) {
			case 92: "\\\\";
			case 39: "\\'";
			case 10: "\\n";
			case 13: "\\r";
			case 9: "\\t";
			case 0: "\\0";
			case _:
				if (codePoint >= 32 && codePoint < 127) {
					String.fromCharCode(codePoint);
				} else {
					"\\u{" + StringTools.hex(codePoint).toLowerCase() + "}";
				}
		};
		return "'" + body + "'";
	}

	static function printInlineBlock(ctx:RustPrintContext, stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):String {
		if (stmts.length == 0) {
			return "{}";
		}
		var w = new SourceWriter("    ");
		w.writeln("{");
		w.indent();
		RustPrinterStmt.printStmts(ctx, w, stmts);
		w.dedent();
		w.write("}");
		return w.finish();
	}

	static function printBlockExprPromoteLastExpr(ctx:RustPrintContext, stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):String {
		if (stmts.length > 0) {
			switch (stmts[stmts.length - 1]) {
				case SExpr(lastE, _):
					var prefix = stmts.slice(0, stmts.length - 1);
					return printBlockExpr(ctx, prefix, lastE);
				case _:
			}
		}
		return printBlockExpr(ctx, stmts, null);
	}

	static function printBlockExpr(ctx:RustPrintContext, 
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		tail:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>
	):String {
		if (stmts.length == 0 && tail == null) {
			return "{}";
		}
		if (stmts.length == 0 && tail != null) {
			return "{ " + printRootExpr(ctx, tail) + " }";
		}
		if (tail == null && stmts.length > 0) {
			var lastStmt = stmts[stmts.length - 1];
			switch (lastStmt) {
				case SIf(cond, thenBranch, elseBranch, _) if (elseBranch != null):
					var isSomeIdent = RustPrinterStmt.extractOptionCheckIdent(cond, "is_some");
					var isNoneIdent = RustPrinterStmt.extractOptionCheckIdent(cond, "is_none");
					var prefix = stmts.slice(0, stmts.length - 1);
					var w = new SourceWriter("    ");
					w.writeln("{");
					w.indent();
					RustPrinterStmt.printStmts(ctx, w, prefix);
					if (isSomeIdent != null) {
						w.writeln("if let Some(" + isSomeIdent + ") = " + isSomeIdent + ".clone() " + printBlockExprPromoteLastExpr(ctx, thenBranch) + " else " + printBlockExprPromoteLastExpr(ctx, elseBranch));
					} else if (isNoneIdent != null) {
						w.writeln("if " + printCondExpr(ctx, cond) + " " + printBlockExprPromoteLastExpr(ctx, thenBranch) + " else if let Some(" + isNoneIdent + ") = " + isNoneIdent + ".clone() " + printBlockExprPromoteLastExpr(ctx, elseBranch));
					} else {
						w.writeln("if " + printCondExpr(ctx, cond) + " " + printBlockExprPromoteLastExpr(ctx, thenBranch) + " else " + printBlockExprPromoteLastExpr(ctx, elseBranch));
					}
					w.dedent();
					w.write("}");
					return w.finish();
				case _:
			}
			var promotedTail:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = switch (lastStmt) {
				case SExpr(lastE, _):
					switch (lastE.kind) {
						case EIdent(_): lastE;
						case EBlockExpr([SLocal("__prev", _, _, _, _), SAssign(_, _, _, _)], {kind: EIdent("__prev")}): null;
						case EBlockExpr(_, _): lastE;
						case ECall(TCTMethod(_, "build"), _): lastE;
						case _: null;
					}
				case SBlock(innerStmts, innerSpan):
					CoreAst.mkExpr(EBlockExpr(innerStmts, null), null, innerSpan);
				case _: null;
			};
			if (promotedTail != null) {
				var prefix = stmts.slice(0, stmts.length - 1);
				var w = new SourceWriter("    ");
				w.writeln("{");
				w.indent();
				RustPrinterStmt.printStmts(ctx, w, prefix);
				w.writeln(printRootExpr(ctx, promotedTail));
				w.dedent();
				w.write("}");
				return w.finish();
			}
		}
		var addedOptLocals:Array<String> = [];
		for (st in stmts) {
			switch (st) {
				case SLocal(lName, _, _, init, _) if (init != null && switch (init.kind) {
					case ECall(TCTStaticMethod("EnumRecord", "from_name"), _): true;
					case EExt(REPathCall(segs, _)) if (segs.length >= 2 && segs[segs.length - 2] == "EnumRecord" && segs[segs.length - 1] == "from_name"): true;
					case _: false;
				}):
					if (!ctx.optionEnumRecordLocals.exists(lName)) {
						ctx.optionEnumRecordLocals.set(lName, true);
						addedOptLocals.push(lName);
					}
				case _:
			}
		}
		var w = new SourceWriter("    ");
		w.writeln("{");
		w.indent();
		RustPrinterStmt.printStmts(ctx, w, stmts);
		if (tail != null) {
			w.writeln(printRootExpr(ctx, tail));
		}
		for (lName in addedOptLocals) {
			ctx.optionEnumRecordLocals.remove(lName);
		}
		w.dedent();
		w.write("}");
		return w.finish();
	}

	static function exprPrecOp(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):PrecOp {
		return switch (expr.kind) {
			case ELit(_) | EIdent(_) | EQualifiedIdent(_) | EArrayLit(_) | ETupleLit(_) | ERecordLit(_, _):
				POAtomic;
			case EField(_, _) | EIndex(_, _) | ECall(_, _):
				POPostfix;
			case EUnary(_, _):
				POUnary;
			case EBinary(op, _, _):
				PrecedenceTable.binOpToPrecOp(op);
			case ECond(_, _, _):
				POTernary;
			case ECast(_, _, _):
				POCast;
			case ELambda(_, _, _) | EBlockExpr(_, _):
				POClosureOrBlock;
			case EExt(ext):
				switch (ext) {
					case RERef(_, _) | REDeref(_): POUnary;
					case REClone(_) | RETryOp(_) | REBorrowCall(_, _): POPostfix;
					case REMoveClosure(_, _, _) | REBorrowClosure(_, _, _) | REMatchArm(_, _) | REIfExpr(_, _, _) | REUnsafe(_) | REStructEnumMatch(_, _) | REBlockUnit(_): POClosureOrBlock;
					case RERcRefCellNew(_) | REVecMacro(_) | RESliceLit(_) | REVecWithCapacity(_) | REFormatMacro(_, _) | REStructLit(_, _, _) | REPathCall(_, _) | REBoxNew(_) | REStaticMutexGet(_) | REStaticMutexSet(_, _): POAtomic;
				};
		};
	}

	static function isCastExpr(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (expr.kind) {
			case ECast(_, _, _): true;
			case _: false;
		};
	}

	static function flattenFormatMacro(
		fmt:String,
		args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		outFmt:StringBuf,
		outArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>
	):Bool {
		var argIdx = 0;
		var i = 0;
		while (i < fmt.length) {
			var ch = fmt.charCodeAt(i);
			if (ch == 123 && i + 1 < fmt.length && fmt.charCodeAt(i + 1) == 125) {
				if (argIdx >= args.length) {
					return false;
				}
				var arg = args[argIdx];
				switch (arg.kind) {
					case EExt(REFormatMacro(innerFmt, innerArgs)):
						if (!flattenFormatMacro(innerFmt, innerArgs, outFmt, outArgs)) {
							return false;
						}
					case _:
						outFmt.add("{}");
						outArgs.push(arg);
				}
				argIdx++;
				i += 2;
			} else if (ch == 123 && i + 1 < fmt.length && fmt.charCodeAt(i + 1) == 123) {
				outFmt.add("{{");
				i += 2;
			} else if (ch == 125 && i + 1 < fmt.length && fmt.charCodeAt(i + 1) == 125) {
				outFmt.add("}}");
				i += 2;
			} else {
				outFmt.add(fmt.charAt(i));
				i++;
			}
		}
		return argIdx == args.length;
	}

	static function isClosureOrBlock(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (expr.kind) {
			case ELambda(_, _, _) | EBlockExpr(_, _) | ECond(_, _, _):
				true;
			case EExt(ext):
				switch (ext) {
					case REMoveClosure(_, _, _) | REBorrowClosure(_, _, _) | REMatchArm(_, _) | REIfExpr(_, _, _) | REUnsafe(_) | REStructEnumMatch(_, _) | REBlockUnit(_): true;
					case _: false;
				};
			case _:
				false;
		};
	}

	static function isStructLit(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (expr.kind) {
			case ERecordLit(_, _):
				true;
			case EExt(ext):
				switch (ext) {
					case REStructLit(_, _, _): true;
					case _: false;
				};
			case _:
				false;
		};
	}

	static function childUnOpOf(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<TUnOp> {
		return switch (expr.kind) {
			case EUnary(op, _): op;
			case _: null;
		};
	}

	static function isOptionUnwrapMatch(
		arms:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}>
	):Bool {
		if (arms.length != 2) return false;
		var sawSome = false;
		var sawNone = false;
		for (arm in arms) {
			if (arm.guard != null) return false;
			switch (arm.pat) {
				case PEnum("Option" | "", "Some", [PBind(b, false)]):
					switch (arm.value.kind) {
						case EIdent(v) if (v == b): sawSome = true;
						case _: return false;
					}
				case PEnum("Option" | "", "None", []) | PWildcard:
					switch (arm.value.kind) {
						case EExt(REPathCall(segs, _)) if (segs.length == 1 && segs[0] == "unreachable!"):
							sawNone = true;
						case ECall(TCTFreeFunc(name, _), _) if (name == "unreachable!"):
							sawNone = true;
						case _: return false;
					}
				case _: return false;
			}
		}
		return sawSome && sawNone;
	}

	static function canBorrowOptionMatchArms(
		arms:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}>
	):Bool {
		if (arms.length == 0) return false;
		var sawSome = false;
		for (arm in arms) {
			if (arm.guard != null) return false;
			switch (arm.pat) {
				case PEnum("Option" | "", "Some", [PBind(b, isMut)]) if (isMut != true):
					if (!exprOnlyUsesIdentByImmutRef(arm.value, b)) return false;
					sawSome = true;
				case PEnum("Option" | "", "None", []) | PWildcard:
				case _: return false;
			}
		}
		return sawSome;
	}

	static function isCopyScalarOrOptTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyScalar(TSString): false;
			case TTyScalar(_): true;
			case TTyNullable(inner): isCopyScalarOrOptTy(inner);
			case _: false;
		};
	}

	static function isReadOnlyBorrowReceiver(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):Bool {
		return switch (expr.kind) {
			case EIdent(id) if (id == name): true;
			case EField(inner, _): isReadOnlyBorrowReceiver(inner, name);
			case _: exprOnlyUsesIdentByImmutRef(expr, name);
		};
	}

	static function isImmutRefInner(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):Bool {
		return switch (expr.kind) {
			case EIdent(id): id == name;
			case EExt(REClone(inner)) | EExt(REDeref(inner)): isImmutRefInner(inner, name);
			case ECall(TCTMethod(recv, "as_str" | "clone" | "to_string"), []): isImmutRefInner(recv, name);
			case _: exprOnlyUsesIdentByImmutRef(expr, name);
		};
	}

	static function exprOnlyUsesIdentByImmutRef(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):Bool {
		return switch (expr.kind) {
			case EIdent(id): id != name;
			case ELit(_) | EQualifiedIdent(_, _): true;
			case EField(inner, _):
				isCopyScalarOrOptTy(expr.ty) && isReadOnlyBorrowReceiver(inner, name);
			case EExt(RERef(false, inner)): isImmutRefInner(inner, name);
			case EExt(REBorrowCall(inner, false)): isImmutRefInner(inner, name);
			case EExt(RERef(_, inner)): exprOnlyUsesIdentByImmutRef(inner, name);
			case EExt(REDeref(inner) | REClone(inner) | RETryOp(inner) | REVecWithCapacity(inner) | RERcRefCellNew(inner) | REBoxNew(inner) | REBorrowCall(inner, _)):
				exprOnlyUsesIdentByImmutRef(inner, name);
			case EExt(REPathCall(_, args) | REVecMacro(args) | RESliceLit(args) | REFormatMacro(_, args)):
				for (a in args) {
					if (!exprOnlyUsesIdentByImmutRef(a, name)) return false;
				}
				true;
			case ECall(target, args):
				var targetOk = switch (target) {
					case TCTMethod(recv, mName) if (mName == "is_none" || mName == "is_some" || mName == "len" || mName == "is_empty" || mName == "get_width" || mName == "has" || mName == "get"):
						isReadOnlyBorrowReceiver(recv, name);
					case TCTMethod(recv, _): exprOnlyUsesIdentByImmutRef(recv, name);
					case TCTFreeFunc(_, _): true;
					case TCTStaticMethod(_, _): true;
					case TCTNew(_, _): true;
					case TCTClosure(callee): exprOnlyUsesIdentByImmutRef(callee, name);
				};
				if (!targetOk) return false;
				for (a in args) {
					if (!exprOnlyUsesIdentByImmutRef(a, name)) return false;
				}
				true;
			case EBinary(_, l, r): exprOnlyUsesIdentByImmutRef(l, name) && exprOnlyUsesIdentByImmutRef(r, name);
			case EUnary(_, inner): exprOnlyUsesIdentByImmutRef(inner, name);
			case ECast(inner, _, _): exprOnlyUsesIdentByImmutRef(inner, name);
			case ECond(c, t, e): exprOnlyUsesIdentByImmutRef(c, name) && exprOnlyUsesIdentByImmutRef(t, name) && exprOnlyUsesIdentByImmutRef(e, name);
			case EArrayLit(es) | ETupleLit(es):
				for (el in es) {
					if (!exprOnlyUsesIdentByImmutRef(el, name)) return false;
				}
				true;
			case EIndex(a, idx): exprOnlyUsesIdentByImmutRef(a, name) && exprOnlyUsesIdentByImmutRef(idx, name);
			case _: false;
		};
	}

	static function isStringLitOrToString(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case ELit(TLString(_)): true;
			case ECall(TCTMethod(r, "to_string"), []) if (switch (r.kind) { case ELit(TLString(_)): true; case _: false; }): true;
			case _: false;
		};
	}

	static function printStrippedStringLit(ctx:RustPrintContext, e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):String {
		return switch (e.kind) {
			case ECall(TCTMethod(r, "to_string"), []): printRootExpr(ctx, r);
			case _: printRootExpr(ctx, e);
		};
	}

	public static function isBorrowedRefExpr(ctx:RustPrintContext, e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EExt(REClone(_)): false;
			case EIdent(id): ctx.borrowedImmutParams.exists(id) || ctx.borrowedMutParams.exists(id) || ctx.refLocals.exists(id);
			case EExt(RERef(_, _)): true;
			case _: e.ty != null && switch (e.ty) { case TTyExt(RTRef(_, _, _)): true; case _: false; };
		};
	}

	public static function isRootIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case EIdent(id): return id == name;
				case EField(r, _): cur = r;
				case EIndex(r, _): cur = r;
				case EExt(REDeref(inner)) | EExt(RERef(_, inner)): cur = inner;
				case _: return false;
			}
		}
	}

	public static function exprMutatesIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case EExt(RERef(true, inner)):
				isRootIdent(inner, name)
					|| (switch (inner.kind) {
						case ECall(TCTFreeFunc("Some" | "Option::Some", _), [optInner]): isRootIdent(optInner, name);
						case EExt(REStructLit("Option::Some", [{value: optInner}], null)): isRootIdent(optInner, name);
						case _: false;
					})
					|| exprMutatesIdent(inner, name);
			case EExt(REBorrowCall(recv, true)): isRootIdent(recv, name) || exprMutatesIdent(recv, name);
			case EExt(RERef(false, inner)) | EExt(REDeref(inner)) | EExt(REClone(inner)) | EExt(REBoxNew(inner)) | EExt(RETryOp(inner)) | EExt(REBorrowCall(inner, false)):
				exprMutatesIdent(inner, name);
			case EExt(REBlockUnit(stmts)): RustPrinterStmt.stmtsMutateIdent(stmts, name);
			case EBlockExpr(stmts, tail):
				RustPrinterStmt.stmtsMutateIdent(stmts, name) || (tail != null && exprMutatesIdent(tail, name));
			case ECall(target, args):
				var tMut = switch (target) {
					case TCTMethod(r, mn):
						(isRootIdent(r, name) && brbr.targets.rust.passes.RustMutInferPass.isAnyMutSelfMethodName(mn))
							|| exprMutatesIdent(r, name);
					case TCTClosure(c): exprMutatesIdent(c, name);
					case _: false;
				};
				if (tMut) return true;
				for (a in args) if (exprMutatesIdent(a, name)) return true;
				false;
			case EField(r, _): exprMutatesIdent(r, name);
			case EIndex(r, i): exprMutatesIdent(r, name) || exprMutatesIdent(i, name);
			case EUnary(_, o): exprMutatesIdent(o, name);
			case EBinary(_, l, r): exprMutatesIdent(l, name) || exprMutatesIdent(r, name);
			case ECond(c, t, el) | EExt(REIfExpr(c, t, el)):
				exprMutatesIdent(c, name) || exprMutatesIdent(t, name) || exprMutatesIdent(el, name);
			case ECast(inner, _, _): exprMutatesIdent(inner, name);
			case EExt(REMatchArm(subj, arms)):
				if (exprMutatesIdent(subj, name)) return true;
				for (a in arms) {
					if (a.guard != null && exprMutatesIdent(a.guard, name)) return true;
					if (exprMutatesIdent(a.value, name)) return true;
				}
				false;
			case EExt(REStructEnumMatch(subj, arms)):
				if (exprMutatesIdent(subj, name)) return true;
				for (a in arms) if (exprMutatesIdent(a.value, name)) return true;
				false;
			case EArrayLit(es) | ETupleLit(es) | EExt(REVecMacro(es)) | EExt(RESliceLit(es)):
				for (el in es) if (exprMutatesIdent(el, name)) return true;
				false;
			case EExt(REFormatMacro(_, es)) | EExt(REPathCall(_, es)):
				for (el in es) if (exprMutatesIdent(el, name)) return true;
				false;
			case ERecordLit(_, fs):
				for (f in fs) if (exprMutatesIdent(f.value, name)) return true;
				false;
			case EExt(REStructLit(_, fs, sp)):
				if (sp != null && exprMutatesIdent(sp, name)) return true;
				for (f in fs) if (exprMutatesIdent(f.value, name)) return true;
				false;
			case EExt(REUnsafe(ss)): RustPrinterStmt.stmtsMutateIdent(ss, name);
			case _: false;
		};
	}
}
