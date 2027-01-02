package brbr.targets.rust.ast;

import brbr.printer.PrecedenceTable;
import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.rust.RustImports;
import brbr.targets.rust.ast.RustExt;
import brbr.targets.rust.ast.RustPrintContext;

class RustPrinterExpr {

	static function isIdentWordChar(code:Int):Bool {
		return (code >= 48 && code <= 57) || (code >= 65 && code <= 90) || (code >= 97 && code <= 122) || code == 95;
	}

	/** Checks whether `ident` appears in `haystack` bounded on both sides by non-identifier characters. */
	static function containsIdentWord(haystack:String, ident:String):Bool {
		if (haystack == null || ident == null || ident.length == 0) return false;
		var start = 0;
		while (true) {
			var idx = haystack.indexOf(ident, start);
			if (idx < 0) return false;
			var beforeOk = idx == 0 || !isIdentWordChar(StringTools.fastCodeAt(haystack, idx - 1));
			var endIdx = idx + ident.length;
			var afterOk = endIdx >= haystack.length || !isIdentWordChar(StringTools.fastCodeAt(haystack, endIdx));
			if (beforeOk && afterOk) return true;
			start = idx + 1;
		}
		return false;
	}

	static function isOwnedLocalStructField(ctx:RustPrintContext, e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EField(recv, name):
				switch (recv.kind) {
					case EIdent(id) if (id != "self" && name != "length" && !ctx.borrowedImmutParams.exists(id) && !ctx.borrowedMutParams.exists(id) && !ctx.refLocals.exists(id) && !ctx.lazyLockStatics.exists(id)):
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
			case ECall(TCTFreeFunc("Some", _), [a0]) if (((expr.ty != null && (switch (expr.ty) { case TTyNullable(TTyFloat(_, _)): true; case _: false; })) || (ctx.currentFnRetTy != null && (switch (ctx.currentFnRetTy) { case TTyNullable(TTyFloat(_, _)): true; case _: false; }))) && a0.ty != null && (switch (a0.ty) { case TTyScalar(TSInt32 | TSInt64): true; case _: false; })):
				var optFloatBits = switch (expr.ty) {
					case TTyNullable(TTyFloat(b, _)): b;
					case _: switch (ctx.currentFnRetTy) {
						case TTyNullable(TTyFloat(b, _)): b;
						case _: 64;
					};
				};
				return "Some((" + printRootExpr(ctx, a0) + ") as f" + optFloatBits + ")";
			case ECall(TCTFreeFunc(fnName, _), args) if (args.length == 1 && (fnName == "Some" || fnName == "Ok" || fnName == "Err") && isOwnedLocalStructField(ctx, args[0])):
				return fnName + "(" + printLValueExpr(ctx, args[0]) + ")";
			case _:
		}
		switch (expr.kind) {
			case EBlockExpr([SLocal("this_val", tvTy, _, _, _)], {kind: EIdent("this_val")}) if (tvTy != null && switch (tvTy) { case TTyExt(RTRef(false, _, TTyScalar(TSString) | TTyNamed("str", _, []))): true; case _: false; }):
				return printRootExpr(ctx, expr) + ".to_string()";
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
			case EExt(REClone(inner)):
				for (id in collectSimpleIdents(inner)) {
					if (out.indexOf(id) < 0) out.push(id);
				}
			case EExt(REVecMacro(elems)) | EArrayLit(elems):
				for (el in elems) {
					for (id in collectSimpleIdents(el)) {
						if (out.indexOf(id) < 0) out.push(id);
					}
				}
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

	private static function isolateGuardArgs(argStrs:Array<String>):Void {
		if (argStrs.length < 2) return;
		var guardCount = 0;
		for (s in argStrs) {
			if (s.indexOf(".borrow_mut()") >= 0 || s.indexOf(".borrow()") >= 0 || s.indexOf("lock_guard(") >= 0) {
				guardCount++;
			}
		}
		if (guardCount < 2) return;
		for (i in 0...argStrs.length) {
			var s = argStrs[i];
			var trimmed = StringTools.ltrim(s);
			if (StringTools.startsWith(trimmed, "&")) continue;
			if (s.indexOf(".borrow_mut()") >= 0 || s.indexOf(".borrow()") >= 0 || s.indexOf("lock_guard(") >= 0) {
				argStrs[i] = "{ let __ga = " + s + "; __ga }";
			}
		}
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


	static function isSameNamedStructCast(inner:TExpr<RustStmtExt, RustExprExt, RustTyExt>, target:Null<TType<RustTyExt>>):Bool {
		if (inner.ty == null || target == null) return false;
		var unwrapRef = function(t:TType<RustTyExt>):TType<RustTyExt> {
			return switch (t) {
				case TTyExt(RTRef(_, _, x)): x;
				case _: t;
			};
		};
		return switch ([unwrapRef(inner.ty), unwrapRef(target)]) {
			case [TTyNamed(m1, n1, _), TTyNamed(m2, n2, _)] if (n1 == n2 && n1 != "" && m1 == m2): true;
			case _: false;
		};
	}

	static function tryBorrowStructEnumProjExpr(
		ctx:RustPrintContext,
		effRecv:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		projSuffix:String,
		allowBoxed:Bool = false
	):Null<String> {
		var effRecvMatch = unwrapSameTypeCast(effRecv);
		var inner = switch (effRecvMatch.kind) {
			case EExt(REClone(ci)): unwrapSameTypeCast(ci);
			case _: effRecvMatch;
		};
		switch (inner.kind) {
			case EExt(REStructEnumMatch(sSubj, sArms)) if (sArms.length == 2 && !sArms[0].isWildcard && sArms[1].isWildcard && sArms[0].enumName != "" && sArms[0].enumName != "Option" && sArms[0].enumName != "Result" && sArms[0].fields.length == 1 && sArms[0].fields[0].name != ".." && sArms[0].fields[0].bind == "__p"):
				var boxKey = sArms[0].enumName + "::" + sArms[0].variantName;
				var bm = ctx.enumBoxedFields.exists(boxKey) ? ctx.enumBoxedFields.get(boxKey) : null;
				var fRaw = sArms[0].fields[0].name;
				var fEsc = RustImports.escapeFieldName(fRaw);
				var isBoxed = bm != null && (bm.exists(fRaw) || bm.exists(fEsc));
				if (isBoxed && !allowBoxed) return null;
				var isUnreach = switch (sArms[1].value.kind) {
					case ECall(TCTFreeFunc(fn, _), _) if (fn == "unreachable!" || fn == "std::unreachable!"): true;
					case EExt(REPathCall(segs, _)) if (segs.length >= 1 && segs[segs.length - 1] == "unreachable!"): true;
					case _: false;
				};
				var isPureP = function(v:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
					var cur = v;
					var ok = false;
					for (_ in 0...6) {
						switch (cur.kind) {
							case EIdent("__p"): ok = true; break;
							case EExt(REClone(ci)) | EExt(REDeref(ci)): cur = ci;
							case EBlockExpr([], tail) if (tail != null): cur = tail;
							case EBlockExpr([SLocal("__p", _, _, init, _)], tail) if (init != null && tail != null):
								cur = init;
							case _: break;
						}
					}
					return ok;
				};
				if (!isUnreach || !isPureP(sArms[0].value)) return null;
				var rawSubj = switch (sSubj.kind) {
					case EExt(REClone(ci)) if (isDirectPlaceExpr(ci) && !hasBoxedSelfField(ctx, ci)): ci;
					case _: sSubj;
				};
				if (!isDirectPlaceExpr(rawSubj) || hasBoxedSelfField(ctx, rawSubj)) return null;
				var unwrappedTy = rawSubj.ty;
				while (unwrappedTy != null) {
					switch (unwrappedTy) {
						case TTyExt(RTRef(_, _, t)): unwrappedTy = t;
						case _: break;
					}
				}
				var subjIsOpt = unwrappedTy != null && switch (unwrappedTy) { case TTyNullable(_): true; case _: false; };
				if (subjIsOpt) return null;
				var rawIsRef = rawSubj.ty != null && switch (rawSubj.ty) { case TTyExt(RTRef(_, _, _)): true; case _: false; };
				var alreadyRef = rawIsRef || switch (rawSubj.kind) {
					case EIdent(sid): ctx.refLocals.exists(sid) || ctx.borrowedImmutParams.exists(sid);
					case _: false;
				};
				var subjStr = alreadyRef ? printLValueExpr(ctx, rawSubj) : ("&" + printLValueExpr(ctx, rawSubj));
				var armPat = sArms[0].enumName + "::" + sArms[0].variantName + " { " + fEsc + ": __p, .. }";
				var pExpr = isBoxed ? "(&**__p)" : "__p";
				return "(match " + subjStr + " { " + armPat + " => " + pExpr + projSuffix + ", _ => unreachable!() })";
			case _: return null;
		}
	}

	static function isDirectPlaceExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EIdent(_): true;
			case EField(recv, _): isDirectPlaceExpr(recv);
			case EIndex(recv, _): isDirectPlaceExpr(recv);
			case EExt(REDeref(inner)): isDirectPlaceExpr(inner);
			case ECast(inner, _, _) if (isSameNamedStructCast(inner, e.ty)): isDirectPlaceExpr(inner);
			case _: false;
		};
	}

	public static function hasBoxedSelfField(ctx:RustPrintContext, e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EField(recv, name): isBoxedSelfField(ctx, structNameOfType(recv.ty), name) || hasBoxedSelfField(ctx, recv);
			case EIndex(recv, _): hasBoxedSelfField(ctx, recv);
			case EExt(REDeref(inner)): hasBoxedSelfField(ctx, inner);
			case _: false;
		};
	}

	static function unwrapSameTypeCast(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var cur = e;
		while (cur != null) {
			switch (cur.kind) {
				case ECast(inner, _, _) if (isSameNamedStructCast(inner, cur.ty)):
					cur = inner;
				case _:
					break;
			}
		}
		return cur;
	}

	static function extractBorrowableOptionUnwrapSubj(
		ctx:RustPrintContext,
		subj:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):Null<{expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, useAsRef:Bool}> {
		var s = unwrapSameTypeCast(subj);
		return switch (s.kind) {
			case EExt(REClone(ci)) if (isDirectPlaceExpr(ci) && !hasBoxedSelfField(ctx, ci)):
				{expr: ci, useAsRef: false};
			case EExt(REClone(bi = {kind: EExt(REBorrowCall(inner, false))})) if (isDirectPlaceExpr(inner) && !hasBoxedSelfField(ctx, inner)):
				{expr: bi, useAsRef: true};
			case EExt(REBorrowCall(inner, false)) if (isDirectPlaceExpr(inner) && !hasBoxedSelfField(ctx, inner)):
				{expr: s, useAsRef: true};
			case _: null;
		};
	}

	static function isOptionUnwrapFieldPlace(ctx:RustPrintContext, e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		var u = unwrapSameTypeCast(e);
		return switch (u.kind) {
			case EField(recv, _):
				var r = unwrapSameTypeCast(recv);
				switch (r.kind) {
					case EExt(REMatchArm(subj, arms)):
						extractBorrowableOptionUnwrapSubj(ctx, subj) != null && isOptionUnwrapMatch(arms) && !hasBoxedSelfField(ctx, u);
					case _: false;
				}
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

	static function exprConflictsWithRoot(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, root:String):Bool {
		return switch (e.kind) {
			case EIdent(id): id == root;
			case EField(recv, _): exprConflictsWithRoot(recv, root);
			case EIndex(recv, idx): exprConflictsWithRoot(recv, root) || exprConflictsWithRoot(idx, root);
			case ECall(target, args):
				var tHit = switch (target) {
					case TCTMethod(recv, _): exprConflictsWithRoot(recv, root);
					case TCTClosure(callee): exprConflictsWithRoot(callee, root);
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _): false;
				};
				if (tHit) return true;
				for (a in args) {
					if (exprConflictsWithRoot(a, root)) return true;
				}
				false;
			case EUnary(_, op): exprConflictsWithRoot(op, root);
			case EBinary(_, l, r): exprConflictsWithRoot(l, root) || exprConflictsWithRoot(r, root);
			case ECond(c, t, el) | EExt(REIfExpr(c, t, el)):
				exprConflictsWithRoot(c, root) || exprConflictsWithRoot(t, root) || exprConflictsWithRoot(el, root);
			case ECast(inner, _, _): exprConflictsWithRoot(inner, root);
			case EArrayLit(es) | ETupleLit(es) | EExt(REVecMacro(es)) | EExt(RESliceLit(es))
				| EExt(REFormatMacro(_, es)) | EExt(REPathCall(_, es)):
				for (el in es) {
					if (exprConflictsWithRoot(el, root)) return true;
				}
				false;
			case ERecordLit(_, fs):
				for (f in fs) {
					if (exprConflictsWithRoot(f.value, root)) return true;
				}
				false;
			case EExt(REStructLit(_, fs, sp)):
				if (sp != null && exprConflictsWithRoot(sp, root)) return true;
				for (f in fs) {
					if (exprConflictsWithRoot(f.value, root)) return true;
				}
				false;
			case EExt(RERef(_, inner)) | EExt(REDeref(inner)) | EExt(REClone(inner))
				| EExt(REBoxNew(inner)) | EExt(RETryOp(inner)) | EExt(RERcRefCellNew(inner))
				| EExt(REBorrowCall(inner, _)) | EExt(REVecWithCapacity(inner))
				| EExt(REStaticMutexSet(_, inner)):
				exprConflictsWithRoot(inner, root);
			case EExt(REMatchArm(subj, arms)):
				if (exprConflictsWithRoot(subj, root)) return true;
				for (a in arms) {
					if (a.guard != null && exprConflictsWithRoot(a.guard, root)) return true;
					if (exprConflictsWithRoot(a.value, root)) return true;
				}
				false;
			case EExt(REStructEnumMatch(subj, arms)):
				if (exprConflictsWithRoot(subj, root)) return true;
				for (a in arms) {
					if (exprConflictsWithRoot(a.value, root)) return true;
				}
				false;
			case EBlockExpr(stmts, tail):
				for (s in stmts) {
					if (stmtConflictsWithRoot(s, root)) return true;
				}
				tail != null && exprConflictsWithRoot(tail, root);
			case EExt(REBlockUnit(stmts)) | EExt(REUnsafe(stmts)):
				for (s in stmts) {
					if (stmtConflictsWithRoot(s, root)) return true;
				}
				false;
			case ELambda(ps, _, body):
				for (p in ps) if (p.name == root) return false;
				switch (body) {
					case TLBExpr(b): exprConflictsWithRoot(b, root);
					case TLBBlock(ss):
						for (s in ss) if (stmtConflictsWithRoot(s, root)) return true;
						false;
				};
			case EExt(REMoveClosure(ps, _, ss)) | EExt(REBorrowClosure(ps, _, ss)):
				for (p in ps) if (p.name == root) return false;
				for (s in ss) if (stmtConflictsWithRoot(s, root)) return true;
				false;
			case ELit(_) | EQualifiedIdent(_, _) | EExt(REStaticMutexGet(_)):
				false;
		};
	}

	static function stmtConflictsWithRoot(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, root:String):Bool {
		return switch (s) {
			case SLocal(_, _, _, init, _): init != null && exprConflictsWithRoot(init, root);
			case SAssign(t, _, v, _): exprConflictsWithRoot(t, root) || exprConflictsWithRoot(v, root);
			case SExpr(e, _): exprConflictsWithRoot(e, root);
			case SReturn(v, _): v != null && exprConflictsWithRoot(v, root);
			case SThrow(v, _): exprConflictsWithRoot(v, root);
			case SIf(c, tb, eb, _):
				if (exprConflictsWithRoot(c, root)) return true;
				for (st in tb) if (stmtConflictsWithRoot(st, root)) return true;
				if (eb != null) for (st in eb) if (stmtConflictsWithRoot(st, root)) return true;
				false;
			case SWhile(c, b, _):
				if (exprConflictsWithRoot(c, root)) return true;
				for (st in b) if (stmtConflictsWithRoot(st, root)) return true;
				false;
			case SDoWhile(b, c, _):
				if (exprConflictsWithRoot(c, root)) return true;
				for (st in b) if (stmtConflictsWithRoot(st, root)) return true;
				false;
			case SForIter(_, it, b, _):
				if (exprConflictsWithRoot(it, root)) return true;
				for (st in b) if (stmtConflictsWithRoot(st, root)) return true;
				false;
			case SForRange(_, st0, en0, _, b, _):
				if (exprConflictsWithRoot(st0, root) || exprConflictsWithRoot(en0, root)) return true;
				for (st in b) if (stmtConflictsWithRoot(st, root)) return true;
				false;
			case SBlock(b, _):
				for (st in b) if (stmtConflictsWithRoot(st, root)) return true;
				false;
			case SSwitch(subj, arms, def, _):
				if (exprConflictsWithRoot(subj, root)) return true;
				for (a in arms) {
					if (a.guard != null && exprConflictsWithRoot(a.guard, root)) return true;
					for (st in a.body) if (stmtConflictsWithRoot(st, root)) return true;
				}
				if (def != null) for (st in def) if (stmtConflictsWithRoot(st, root)) return true;
				false;
			case STryCatch(tb, _, _, cb, fb, _):
				for (st in tb) if (stmtConflictsWithRoot(st, root)) return true;
				for (st in cb) if (stmtConflictsWithRoot(st, root)) return true;
				if (fb != null) for (st in fb) if (stmtConflictsWithRoot(st, root)) return true;
				false;
			case SBreak(_) | SContinue(_) | SComment(_): false;
			case SExt(ext):
				switch (ext) {
					case RSExprTail(e) | RSThrowPanic(e): exprConflictsWithRoot(e, root);
					case RSMutAssign(t, v): exprConflictsWithRoot(t, root) || exprConflictsWithRoot(v, root);
					case RSLoop(b):
						for (st in b) if (stmtConflictsWithRoot(st, root)) return true;
						false;
					case RSLetElse(_, init, eb):
						if (exprConflictsWithRoot(init, root)) return true;
						for (st in eb) if (stmtConflictsWithRoot(st, root)) return true;
						false;
					case RSMatchArmBlock(_, g, b):
						if (g != null && exprConflictsWithRoot(g, root)) return true;
						for (st in b) if (stmtConflictsWithRoot(st, root)) return true;
						false;
					case RSTryCatchPanic(tb, _, _, cb):
						for (st in tb) if (stmtConflictsWithRoot(st, root)) return true;
						for (st in cb) if (stmtConflictsWithRoot(st, root)) return true;
						false;
					case RSTryCatchMultiPanic(tb, catches):
						for (st in tb) if (stmtConflictsWithRoot(st, root)) return true;
						for (c in catches) for (st in c.body) if (stmtConflictsWithRoot(st, root)) return true;
						false;
					case RSRecFn(_, _, _, b):
						for (st in b) if (stmtConflictsWithRoot(st, root)) return true;
						false;
				};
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

	static function isMutSelfMethodForOptionUnwrap(ctx:RustPrintContext, recvTy:Null<TType<RustTyExt>>, name:String):Bool {
		if (brbr.targets.rust.passes.RustMutInferPass.isMutatingMethod(name)) return true;
		var sn = structNameOfType(recvTy);
		if (sn != "") {
			return ctx.mutSelfMethods.exists(sn + "." + name);
		}
		return brbr.targets.rust.passes.RustMutInferPass.isAnyMutSelfMethodName(name, ctx.mutSelfMethods);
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
					var s = printLValueExpr(ctx, target);
					{ exprStr: s, lhsStr: s, outerLhs: null };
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

	static function floatBitsOfType(ty:TType<RustTyExt>):Int {
		if (ty == null) return 0;
		return switch (ty) {
			case TTyFloat(b, _): b;
			case TTyNamed(_, "f32", _): 32;
			case TTyNamed(_, "f64", _): 64;
			case _: 0;
		};
	}

	static function isF64Type(ty:TType<RustTyExt>):Bool {
		return floatBitsOfType(ty) == 64;
	}

	static function isIntLit(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (expr.kind) {
			case ELit(TLInt(_, _, _)): true;
			case _: false;
		};
	}

	public static function isKnownCopyType(ty:TType<RustTyExt>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TTyScalar(TSVoid | TSBool | TSInt8 | TSInt16 | TSInt32 | TSInt64
				| TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64 | TSChar | TSNever | TSUnit): true;
			case TTyFloat(_, _): true;
			case TTyNamed(_, name, args) if (args.length == 0):
				switch (name) {
					case "i8" | "i16" | "i32" | "i64" | "i128" | "isize"
						| "u8" | "u16" | "u32" | "u64" | "u128" | "usize"
						| "f32" | "f64" | "bool" | "char" | "()" | "TiqianFloat": true;
					case _: false;
				}
			case TTyTuple(elems):
				for (e in elems) {
					if (!isKnownCopyType(e)) return false;
				}
				true;
			case _: false;
		};
	}

	public static function isKnownNonCopyType(ty:TType<RustTyExt>):Bool {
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

	public static function isKnownNonCopyTypeCtx(ctx:RustPrintContext, ty:TType<RustTyExt>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TTyNamed(mod, name, args):
				if (args.length == 0 && ctx != null && ctx.isCopyType(mod, name)) false else isKnownNonCopyType(ty);
			case TTyNullable(inner): isKnownNonCopyTypeCtx(ctx, inner);
			case _: isKnownNonCopyType(ty);
		};
	}

	static function printIfExpr(ctx:RustPrintContext, 
		cond:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		thenExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		elseExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):String {
		var thenStr = printRootExpr(ctx, thenExpr);
		var elseStr = printRootExpr(ctx, elseExpr);
		var thenIsUnit = thenExpr.ty == null || switch (thenExpr.ty) { case TTyScalar(TSUnit | TSVoid): true; case _: false; };
		if (elseStr == "()" && !thenIsUnit && thenStr != "()") {
			elseStr = "unreachable!()";
		}
		var thenIsPlainStr = thenExpr.ty != null && switch (thenExpr.ty) { case TTyScalar(TSString): true; case _: false; };
		var elseIsOptStr = elseExpr.ty != null && switch (elseExpr.ty) { case TTyNullable(TTyScalar(TSString)): true; case _: false; };
		if (thenIsPlainStr && elseIsOptStr && elseStr != "None" && !StringTools.startsWith(elseStr, "Some(") && !StringTools.endsWith(elseStr, "Option::Some(__v) => __v, _ => unreachable!() }")) {
			elseStr = "match (" + elseStr + ") { Option::Some(__v) => __v, _ => unreachable!() }";
		}
		var thenIsPlainF64 = thenExpr.ty != null && switch (thenExpr.ty) { case TTyFloat(_, _): true; case _: false; };
		var elseIsOptF64 = elseExpr.ty != null && switch (elseExpr.ty) { case TTyNullable(TTyFloat(_, _)): true; case _: false; };
		if (thenIsPlainF64 && elseIsOptF64 && elseStr != "None" && !StringTools.startsWith(elseStr, "Some(") && !StringTools.endsWith(elseStr, "Option::Some(__v) => __v, _ => unreachable!() }")) {
			elseStr = "match (" + elseStr + ") { Option::Some(__v) => __v, _ => unreachable!() }";
		}
		switch (cond.kind) {
			case ECall(TCTMethod(recv, "is_some"), []):
				switch (recv.kind) {
					case EField(_, _) | EIdent(_):
						var recvStr = printExpr(ctx, recv, PSReceiver, POPostfix, null);
						if (StringTools.endsWith(recvStr, ".clone()")) {
							recvStr = recvStr.substr(0, recvStr.length - ".clone()".length);
						}
						var elseLooksOpt = elseStr == "None" || StringTools.startsWith(elseStr, "Some(") || (elseExpr.ty != null && switch (elseExpr.ty) { case TTyNullable(_): true; case _: false; });
						if (thenStr.indexOf(recvStr + ".clone()") >= 0 && thenStr.indexOf(".push(" + recvStr + ".clone())") < 0 && !(thenStr == recvStr + ".clone()" && elseLooksOpt)) {
							var replaced = StringTools.replace(thenStr, "match " + recvStr + ".clone() { Some(v) => v, None => unreachable!() }", "__v");
							replaced = StringTools.replace(replaced, recvStr + ".clone()", "__v");
							return "match " + recvStr + ".clone() { Some(__v) => " + replaced + ", None => " + elseStr + " }";
						}
					case _:
				}
			case _:
		}
		var condStr = printCondExpr(ctx, cond);
		var thenIsOpt = thenExpr.ty != null && switch (thenExpr.ty) { case TTyNullable(_): true; case _: false; };
		var elseIsOpt = elseExpr.ty != null && switch (elseExpr.ty) { case TTyNullable(_): true; case _: false; };
		if (thenStr == "None" && elseStr != "None" && !elseIsOpt && !StringTools.startsWith(elseStr, "Some(") && !StringTools.startsWith(elseStr, "if ") && condStr.indexOf(elseStr + ".is_none()") < 0 && condStr.indexOf(elseStr + ".is_some()") < 0) {
			elseStr = "Some(" + elseStr + ")";
		} else if (elseStr == "None" && thenStr != "None" && !thenIsOpt && !StringTools.startsWith(thenStr, "Some(") && !StringTools.startsWith(thenStr, "if ") && condStr.indexOf(thenStr + ".is_some()") < 0 && condStr.indexOf(thenStr + ".is_none()") < 0) {
			thenStr = "Some(" + thenStr + ")";
		} else if (thenIsOpt && !elseIsOpt && elseStr != "None" && !StringTools.startsWith(elseStr, "Some(") && !StringTools.startsWith(elseStr, "if ") && elseStr != "unreachable!()" && !StringTools.endsWith(thenStr, "Option::Some(__v) => __v, _ => unreachable!() }")) {
			if ((condStr.indexOf(thenStr + ".is_some()") >= 0 && !StringTools.endsWith(thenStr, ".clone()"))
				|| (condStr.indexOf(".contains_key(") >= 0 && StringTools.endsWith(thenStr, ".cloned()") && thenStr.indexOf(".get(") >= 0)) {
				thenStr = "match " + thenStr + " { Option::Some(__v) => __v, _ => unreachable!() }";
			} else {
				elseStr = "Some(" + elseStr + ")";
			}
		} else if (elseIsOpt && !thenIsOpt && thenStr != "None" && !StringTools.startsWith(thenStr, "Some(") && !StringTools.startsWith(thenStr, "if ") && thenStr != "unreachable!()" && !StringTools.endsWith(elseStr, "Option::Some(__v) => __v, _ => unreachable!() }")) {
			thenStr = "Some(" + thenStr + ")";
		}
		if (cond.ty != null && (switch (cond.ty) {
			case TTyNullable(TTyScalar(TSBool)): true;
			case TTyExt(RTRef(_, _, TTyNullable(TTyScalar(TSBool)))): true;
			case _: false;
		})) {
			condStr = "matches!(" + condStr + ", Some(true))";
		}
		var isMapInsertCall = function(ex:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
			var cur = ex;
			while (cur != null) {
				switch (cur.kind) {
					case EBlockExpr(bs, bt) if (bt != null && bs.length == 0): cur = bt;
					case EBlockExpr([SExpr(se, _)], null): cur = se;
					case _: break;
				}
			}
			return switch (cur.kind) {
				case ECall(TCTMethod(recv, "insert"), _):
					var rTy = recv.ty;
					while (rTy != null) {
						switch (rTy) {
							case TTyExt(RTRef(_, _, inner)): rTy = inner;
							case _: break;
						}
					}
					rTy != null && switch (rTy) {
						case TTyNamed(_, rn, _) if (rn == "Set" || rn == "BTreeSet" || rn == "HashSet" || rn == "Map" || rn == "HashMap" || rn == "BTreeMap" || rn == "BoringOrderedMap" || StringTools.endsWith(rn, "::HashMap") || StringTools.endsWith(rn, "::BTreeSet") || StringTools.endsWith(rn, "::HashSet") || StringTools.endsWith(rn, "::BoringOrderedMap")): true;
						case _: false;
					};
				case _: false;
			};
		};
		var thenTrim = StringTools.trim(thenStr);
		var elseTrim = StringTools.trim(elseStr);
		if ((thenIsUnit || StringTools.endsWith(thenTrim, ";")) && (isMapInsertCall(elseExpr) || (StringTools.endsWith(elseTrim, ")") && elseTrim.indexOf(".insert(") >= 0)) && !StringTools.endsWith(elseTrim, ";")) {
			elseStr = elseTrim + ";";
			elseTrim = elseStr;
		}
		var elseIsUnit = elseExpr.ty == null || switch (elseExpr.ty) { case TTyScalar(TSUnit | TSVoid): true; case _: false; };
		if ((elseIsUnit || StringTools.endsWith(elseTrim, ";")) && (isMapInsertCall(thenExpr) || (StringTools.endsWith(thenTrim, ")") && thenTrim.indexOf(".insert(") >= 0)) && !StringTools.endsWith(thenTrim, ";")) {
			thenStr = thenTrim + ";";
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
				var isF32Expr = switch (expr.ty) {
					case TTyFloat(32, _) | TTyNullable(TTyFloat(32, _)): true;
					case _: false;
				};
				var fMod = isF32Expr ? "f32" : "f64";
				if (qualifier == "Math" && name == "NaN") {
					fMod + "::NAN";
				} else if (qualifier == "Math" && name == "POSITIVE_INFINITY") {
					fMod + "::INFINITY";
				} else if (qualifier == "Math" && name == "NEGATIVE_INFINITY") {
					fMod + "::NEG_INFINITY";
				} else if (qualifier == "Math" && name == "PI") {
					"std::" + fMod + "::consts::PI";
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
				ctx.inLValue = prevLV || isDirectPlaceExpr(effRecv) || (isArrLen && isOptionUnwrapFieldPlace(ctx, effRecv));
				if (!prevLV && !isArrLen && !isBufLen) {
					switch (effRecv.kind) {
						case EExt(REStaticMutexGet(smName)):
							var escName = RustImports.escapeFieldName(name);
							var isBoxed = isBoxedSelfField(ctx, structNameOfType(effRecv.ty), name);
							var proj = "." + escName + (isBoxed ? ".as_deref().cloned()" : (isKnownNonCopyTypeCtx(ctx, expr.ty) ? ".clone()" : ""));
							ctx.inLValue = prevLV;
							if (ctx.hoistedStaticReads.exists(smName)) {
								var hName = ctx.hoistedStaticReads.get(smName);
								return ctx.threadLocalDirectRcStatics.exists(smName)
									? hName + ".borrow()" + proj
									: hName + proj;
							}
							return ctx.threadLocalDirectRcStatics.exists(smName)
								? smName + ".with(|__s| __s.borrow()" + proj + ")"
								: (ctx.threadLocalStatics.exists(smName)
									? smName + ".with(|__s| __s.borrow()" + proj + ")"
									: "crate::boring_rt::lock_guard(&" + smName + ")" + proj);
						case _:
					}
				}
				if (isArrLen) {
					var lenMatch = tryBorrowStructEnumProjExpr(ctx, effRecv, ".len() as i32", true);
					if (lenMatch != null) {
						ctx.inLValue = prevLV;
						return lenMatch;
					}
				}
				if (!prevLV && !isArrLen && !isBufLen && !isBoxedSelfField(ctx, structNameOfType(effRecv.ty), name)) {
					var escName = RustImports.escapeFieldName(name);
					var needsCloneF = isKnownNonCopyTypeCtx(ctx, expr.ty);
					var fieldMatch = tryBorrowStructEnumProjExpr(ctx, effRecv, "." + escName + (needsCloneF ? ".clone()" : ""), true);
					if (fieldMatch != null) {
						ctx.inLValue = prevLV;
						return fieldMatch;
					}
				}
				var fieldBase = if (isBufLen) {
					"(" + printExpr(ctx, effRecv, PSReceiver, POPostfix, null) + ".data.len() as i32)";
				} else if (isArrLen) {
					switch (effRecv.kind) {
						case EExt(REStaticMutexGet(smName)):
							ctx.threadLocalStatics.exists(smName)
								? smName + ".with(|__s| __s.borrow().len()) as i32"
								: "crate::boring_rt::lock_guard(&" + smName + ").len() as i32";
						case _:
							var effLenMatch = unwrapSameTypeCast(effRecv);
							var lenBorrowed = switch (effLenMatch.kind) {
								case EExt(REMatchArm(subj, arms)):
									var optInfo = extractBorrowableOptionUnwrapSubj(ctx, subj);
									if (optInfo != null && isOptionUnwrapMatch(arms)) {
										var savedLV = ctx.inLValue;
										ctx.inLValue = true;
										var subjStr = optInfo.useAsRef
											? printExpr(ctx, optInfo.expr, PSReceiver, POPostfix, null) + ".as_ref()"
											: "&" + printExpr(ctx, optInfo.expr, PSOperand, POUnary, null);
										ctx.inLValue = savedLV;
										var armParts:Array<String> = [];
										for (arm in arms) {
											armParts.push(printPattern(ctx, arm.pat) + " => " + printRootExpr(ctx, unwrapSameTypeCast(arm.value)));
										}
										"(match " + subjStr + " { " + armParts.join(", ") + " }).len() as i32";
									} else null;
								case _: null;
							};
							lenBorrowed != null
								? lenBorrowed
								: "(" + printExpr(ctx, effRecv, PSReceiver, POPostfix, null) + ".len() as i32)";
					}
				} else {
					var effRecvMatch = unwrapSameTypeCast(effRecv);
					switch (effRecvMatch.kind) {
						case EExt(REMatchArm(subj, arms)):
							var optInfo = extractBorrowableOptionUnwrapSubj(ctx, subj);
							if (optInfo != null && isOptionUnwrapMatch(arms)) {
								var savedLV = ctx.inLValue;
								ctx.inLValue = true;
								var subjStr = optInfo.useAsRef
									? printExpr(ctx, optInfo.expr, PSReceiver, POPostfix, null) + ".as_ref()"
									: "&" + printExpr(ctx, optInfo.expr, PSOperand, POUnary, null);
								ctx.inLValue = savedLV;
								var armParts:Array<String> = [];
								for (arm in arms) {
									armParts.push(printPattern(ctx, arm.pat) + " => " + printRootExpr(ctx, unwrapSameTypeCast(arm.value)));
								}
								"(match " + subjStr + " { " + armParts.join(", ") + " })." + RustImports.escapeFieldName(name);
							} else {
								var effIsRcRefCell = effRecv.ty != null && switch (effRecv.ty) { case TTyExt(RTRcRefCell(_)): true; case _: false; };
								printExpr(ctx, effRecv, PSReceiver, POPostfix, null) + (effIsRcRefCell ? ".borrow()." : ".") + RustImports.escapeFieldName(name);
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
					var isLazyStaticRecv = switch (effRecv.kind) {
						case EIdent(sn) if (ctx.lazyLockStatics.exists(sn)): true;
						case _: false;
					};
					var effFieldTy:Null<TType<RustTyExt>> = expr.ty;
					var recvSName = structNameOfType(effRecv.ty);
					if (recvSName != null) {
						var resolvedSName = recvSName == "Self" ? ctx.currentStructName : recvSName;
						var sep = resolvedSName.lastIndexOf("::");
						var shortSName = sep >= 0 ? resolvedSName.substr(sep + 2) : resolvedSName;
						var dotSep = shortSName.lastIndexOf(".");
						if (dotSep >= 0) shortSName = shortSName.substr(dotSep + 1);
						if (ctx.structFieldTypes.exists(shortSName)) {
							var fm = ctx.structFieldTypes.get(shortSName);
							if (fm != null && fm.exists(name)) {
								effFieldTy = fm.get(name);
							}
						}
					}
					var isInlineRefCell = effFieldTy != null && switch (effFieldTy) {
						case TTyNamed(_, "std::cell::RefCell", [_]): true;
						case _: false;
					};
					var needsCloneField = !isInlineRefCell && (isKnownNonCopyTypeCtx(ctx, effFieldTy) || (isLazyStaticRecv && effFieldTy == null) || (isLazyStaticRecv && switch (effFieldTy) {
						case TTyScalar(TSInt32 | TSInt64 | TSBool) | TTyFloat(_, _): false;
						case _: true;
					}));
					(!ctx.inLValue && needsCloneField) ? fieldBase + ".clone()" : fieldBase;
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
				var cloneSuffix = (!prevLV && (isKnownNonCopyTypeCtx(ctx, expr.ty) || isGenericElem)) ? ".clone()" : "";
				if (!prevLV) {
					switch (effRecv.kind) {
						case EExt(REStaticMutexGet(smName)):
							ctx.inLValue = false;
							var smIdxStr = printRootExpr(ctx, index);
							ctx.inLValue = prevLV;
							return ctx.threadLocalStatics.exists(smName)
								? smName + ".with(|__s| __s.borrow()[" + smIdxStr + "]" + cloneSuffix + ")"
								: "crate::boring_rt::lock_guard(&" + smName + ")[" + smIdxStr + "]" + cloneSuffix;
						case _:
					}
				}
				var effRecvMatch = unwrapSameTypeCast(effRecv);
				var borrowedIdxRecv = if (!prevLV) switch (effRecvMatch.kind) {
					case EExt(REMatchArm(subj, arms)):
						var optInfo = extractBorrowableOptionUnwrapSubj(ctx, subj);
						var subjRoot = optInfo != null ? rootIdentOfPlace(optInfo.expr) : null;
						var idxConflictsSubj = subjRoot != null && exprConflictsWithRoot(index, subjRoot);
						if (optInfo != null && !idxConflictsSubj && isOptionUnwrapMatch(arms)) {
							var savedLV = ctx.inLValue;
							ctx.inLValue = true;
							var subjStr = optInfo.useAsRef
								? printExpr(ctx, optInfo.expr, PSReceiver, POPostfix, null) + ".as_ref()"
								: "&" + printExpr(ctx, optInfo.expr, PSOperand, POUnary, null);
							ctx.inLValue = savedLV;
							var armParts:Array<String> = [];
							for (arm in arms) {
								armParts.push(printPattern(ctx, arm.pat) + " => " + printRootExpr(ctx, unwrapSameTypeCast(arm.value)));
							}
							"(match " + subjStr + " { " + armParts.join(", ") + " })";
						} else null;
					case _: null;
				} else null;
				var recvStr = if (borrowedIdxRecv != null) {
					borrowedIdxRecv;
				} else {
					ctx.inLValue = prevLV || isDirectPlaceExpr(effRecv);
					printExpr(ctx, effRecv, PSReceiver, POPostfix, null);
				};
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
				isolateGuardArgs(argStrs);
				var joined = argStrs.join(", ");
				var __callOut = switch (target) {
					case TCTFreeFunc(name, moduleName):
						if (name == "Some" && (moduleName == null || moduleName == "") && args.length == 1) {
							if (isUnreachableCall(args[0]) || argStrs[0] == "unreachable!()" || StringTools.startsWith(argStrs[0], "panic!(")) {
								return argStrs[0];
							}
							var doubleOptBlock = switch (args[0].kind) {
								case EBlockExpr(bStmts, null) if (bStmts.length > 1):
									switch (bStmts[bStmts.length - 1]) {
										case SReturn(rv, _) if (rv != null && rv.ty != null && (switch (rv.ty) { case TTyNullable(_): true; case _: false; })): true;
										case _: false;
									}
								case ECond(_, te, ee) | EExt(REIfExpr(_, te, ee)):
									(te.ty != null && (switch (te.ty) { case TTyNullable(_): true; case _: false; }))
									|| (ee != null && ee.ty != null && (switch (ee.ty) { case TTyNullable(_): true; case _: false; }));
								case _: false;
							};
							if (doubleOptBlock) {
								return argStrs[0];
							}
						}
						if (moduleName != null && moduleName != "") {
							moduleName + "::" + name + "(" + joined + ")";
						} else {
							name + "(" + joined + ")";
						}
					case TCTMethod(recv, name):
						var unwrapMut = isMutSelfMethodForOptionUnwrap(ctx, recv.ty, name) ? extractOptionUnwrapPlace(ctx, recv) : null;
						var unwrapRootId = unwrapMut != null ? rootIdentOfPlace(unwrapMut.place) : null;
						var isKnownMutUnwrapPlace = unwrapMut != null && unwrapRootId != null && switch (unwrapMut.place.kind) {
							case EIdent(id): ctx.borrowedMutParams.exists(id) || ctx.mutRefNarrowedOptions.exists(id);
							case EField(_, _): unwrapRootId == "self" && !ctx.inImmutSelfMethod;
							case _: false;
						};
						var canUnwrapAsMut = isKnownMutUnwrapPlace
							&& !ctx.borrowedImmutParams.exists(unwrapRootId)
							&& !(unwrapRootId == "self" && ctx.inImmutSelfMethod);
						var isMutatingPlaceMethod = (name == "push" || name == "pop" || name == "insert" || name == "remove"
							|| name == "clear" || name == "splice" || name == "put" || name == "set" || name == "add"
							|| name == "delete" || name == "push_str" || name == "extend" || name == "extend_from_slice"
							|| name == "resize_with" || name == "sort" || name == "sort_by" || name == "reverse"
							|| name == "truncate" || name == "retain" || name == "append" || name == "swap" || name == "shift" || name == "unshift");
						var isReadOnlyPlaceMethod = (name == "is_some" || name == "is_none" || name == "len" || name == "is_empty"
							|| name == "size" || name == "as_str" || name == "as_ref" || name == "as_deref" || name == "as_bytes" || name == "encode_utf16"
							|| name == "has" || name == "get" || name == "at" || name == "key_at"
							|| name == "value_at" || name == "contains" || name == "contains_key"
							|| name == "starts_with" || name == "ends_with" || name == "to_string");
						var effRecv = switch (recv.kind) {
							case EExt(REClone(clonedInner)) if (
								((isMutatingPlaceMethod || isReadOnlyPlaceMethod)
								&& isDirectPlaceExpr(clonedInner) && !hasBoxedSelfField(ctx, clonedInner))
								|| (isReadOnlyPlaceMethod && isOptionUnwrapFieldPlace(ctx, clonedInner))
							): clonedInner;
							case _: recv;
						};
						var prevLV = ctx.inLValue;
						ctx.inLValue = prevLV
							|| (isMutatingPlaceMethod && (switch (effRecv.kind) { case EIndex(_, _): true; case _: false; }))
							|| (isDirectPlaceExpr(effRecv) && !hasBoxedSelfField(ctx, effRecv))
							|| (isReadOnlyPlaceMethod && isOptionUnwrapFieldPlace(ctx, effRecv))
							|| ((name == "as_ref" || name == "as_deref") && switch (effRecv.kind) { case EField(_, _): !hasBoxedSelfField(ctx, effRecv); case _: false; });
						if (isMutatingPlaceMethod) {
							switch (effRecv.kind) {
								case EIndex({kind: EExt(REBorrowCall(bInner, false)), ty: bTy, span: bSp}, idxExpr):
									effRecv = CoreAst.mkExpr(EIndex(CoreAst.mkExpr(EExt(REBorrowCall(bInner, true)), bTy, bSp), idxExpr), effRecv.ty, effRecv.span);
								case _:
							}
						}
						var recvStr = if (canUnwrapAsMut) {
							var placeStr = printLValueExpr(ctx, unwrapMut.place);
							var ep = unwrapMut.enumPrefix;
							var bn = unwrapMut.bindName;
							"(match " + placeStr + ".as_mut() { " + ep + "Some(" + bn + ") => " + bn + ", " + ep + "None => unreachable!() })";
						} else switch (effRecv.kind) {
							case EExt(REStaticMutexGet(smName)) if (!ctx.threadLocalStatics.exists(smName)):
								"crate::boring_rt::lock_guard(&" + smName + ")";
							case EExt(REPathCall(segs, innerArgs)) if (
								segs.length == 3 && segs[0] == "crate" && segs[1] == "boring_rt"
								&& (segs[2] == "str_substring" || segs[2] == "str_char_at")
								&& (name == "find" || name == "rfind" || name == "contains" || name == "starts_with" || name == "ends_with"
									|| name == "trim" || name == "trim_start" || name == "trim_end" || name == "to_lowercase" || name == "to_uppercase"
									|| name == "is_empty" || name == "len" || name == "bytes" || name == "chars" || name == "encode_utf16"
									|| name == "as_str" || name == "as_bytes" || name == "eq_ignore_ascii_case" || name == "is_ascii"
									|| name == "split" || name == "split_once" || name == "strip_prefix" || name == "strip_suffix" || name == "lines")
							):
								var viewName = segs[2] == "str_substring" ? "str_substring_view" : "str_char_at_view";
								printExprExt(ctx, REPathCall(["crate", "boring_rt", viewName], innerArgs), effRecv.ty);
							case _:
								var effCallMatch = isReadOnlyPlaceMethod ? unwrapSameTypeCast(effRecv) : null;
								var borrowedCallRecv = if (effCallMatch != null) switch (effCallMatch.kind) {
									case EExt(REMatchArm(subj, arms)):
										var optInfo = extractBorrowableOptionUnwrapSubj(ctx, subj);
										var subjRoot = optInfo != null ? rootIdentOfPlace(optInfo.expr) : null;
										var argConflictsSubj = false;
										if (subjRoot != null) {
											for (arg in args) {
												if (exprConflictsWithRoot(arg, subjRoot)) {
													argConflictsSubj = true;
													break;
												}
											}
										}
										if (optInfo != null && !argConflictsSubj && isOptionUnwrapMatch(arms)) {
											var savedLV = ctx.inLValue;
											ctx.inLValue = true;
											var subjStr = optInfo.useAsRef
												? printExpr(ctx, optInfo.expr, PSReceiver, POPostfix, null) + ".as_ref()"
												: "&" + printExpr(ctx, optInfo.expr, PSOperand, POUnary, null);
											ctx.inLValue = savedLV;
											var armParts:Array<String> = [];
											for (arm in arms) {
												armParts.push(printPattern(ctx, arm.pat) + " => " + printRootExpr(ctx, unwrapSameTypeCast(arm.value)));
											}
											"(match " + subjStr + " { " + armParts.join(", ") + " })";
										} else null;
									case _: null;
								} else null;
								borrowedCallRecv != null ? borrowedCallRecv : printExpr(ctx, effRecv, PSReceiver, POPostfix, null);
						};
						ctx.inLValue = prevLV;
						if (wrapCheckedOpt) {
							recvStr = recvStr + ".ok_or(ArithErr::Overflow)";
						}
						recv = effRecv;
						if (name == "is_some" && args.length == 0 && ctx.i32CharCodeLocals.exists(recvStr)) {
							return "(" + recvStr + " >= 0)";
						}
						if (name == "is_some" && args.length == 0 && (ctx.unwrappedOptLocals.exists(recvStr) || ctx.narrowedOptionNames.exists(recvStr))) {
							return "true";
						}
						if (name == "is_none" && args.length == 0 && (ctx.unwrappedOptLocals.exists(recvStr) || ctx.narrowedOptionNames.exists(recvStr))) {
							return "false";
						}
						if ((name == "len" || name == "is_empty" || name == "size" || name == "is_some" || name == "is_none") && args.length == 0) {
							var enumMethodProj = tryBorrowStructEnumProjExpr(ctx, effRecv, "." + name + "()", true);
							if (enumMethodProj != null) {
								return enumMethodProj;
							}
						}
						if (name == "build" && args.length == 0) {
							switch (effRecv.kind) {
								case ECall(TCTStaticMethod("SortedMap" | "SortedMapTable" | "runtime.SortedMapTable", "builder"), []):
									return "crate::runtime::sorted_table::SortedMapTable::default()";
								case ECall(TCTStaticMethod("SortedSet" | "SortedSetTable" | "runtime.SortedSetTable", "builder"), []):
									return "crate::runtime::sorted_table::SortedSetTable::default()";
								case EExt(REPathCall(segs, [])) if (segs.length >= 2 && segs[segs.length - 1] == "builder"):
									var ownerSeg = segs[segs.length - 2];
									if (ownerSeg == "SortedMapTable") {
										return "crate::runtime::sorted_table::SortedMapTable::default()";
									} else if (ownerSeg == "SortedSetTable") {
										return "crate::runtime::sorted_table::SortedSetTable::default()";
									}
								case _:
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
							var argFBits = floatBitsOfType(args[0].ty);
							var argFMod = argFBits == 32 ? "f32" : "f64";
							"(" + recvStr + " as " + argFMod + ")." + name + "(" + argStrs[0] + ")";
						} else if (name == "to_string" && args.length == 0 && (switch (recv.kind) { case ELit(TLString("")): true; case _: false; })) {
							"String::new()";
						} else if (name == "to_string" && args.length == 0 && recv.ty != null && (switch (recv.ty) { case TTyFloat(64, _): true; case _: false; })) {
							"crate::boring_rt::fmt_float(" + recvStr + ")";
						} else if (name == "to_string" && args.length == 0 && recv.ty != null && (switch (recv.ty) { case TTyFloat(32, _): true; case _: false; })) {
							"crate::boring_rt::fmt_float_f32(" + recvStr + ")";
						} else if (name == "to_string" && args.length == 0 && recv.ty != null && (switch (recv.ty) {
							case TTyNullable(_) | TTyArray(_, _): true;
							case TTyNamed(_, rn, _) if (rn == "HashMap" || rn == "HashSet" || rn == "Map" || StringTools.endsWith(rn, "::HashMap") || StringTools.endsWith(rn, "::HashSet")): true;
							case TTyNamed(_, rn, ta) if ((rn == "SortedMapTable" || StringTools.endsWith(rn, "::SortedMapTable")) && ta.length == 2 && switch (ta[1]) { case TTyArray(_, _): true; case _: false; }): true;
							case TTyExt(RTRef(_, _, TTyNullable(_) | TTyArray(_, _))): true;
							case TTyExt(RTRef(_, _, TTyNamed(_, rn, _))) if (rn == "HashMap" || rn == "HashSet" || rn == "Map" || StringTools.endsWith(rn, "::HashMap") || StringTools.endsWith(rn, "::HashSet")): true;
							case TTyExt(RTRef(_, _, TTyNamed(_, rn, ta))) if ((rn == "SortedMapTable" || StringTools.endsWith(rn, "::SortedMapTable")) && ta.length == 2 && switch (ta[1]) { case TTyArray(_, _): true; case _: false; }): true;
							case _: false;
						})) {
							printBoringFmt(recv.ty, recvStr);
						} else if (name == "push" && args.length == 1 && recv.ty != null && (switch (recv.ty) {
							case TTyScalar(TSString) | TTyExt(RTRef(_, _, TTyScalar(TSString))): true;
							case _: false;
						}) && (argStrs[0].indexOf("str_char_code_at(") >= 0 || (switch (args[0].kind) {
							case ELit(TLInt(_)): true;
							case _: args[0].ty != null && (switch (args[0].ty) {
								case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
								case _: false;
							});
						}))) {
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
									switch (inner.kind) {
										case EIdent(staticName) if (ctx.lazyLockStatics.exists(staticName)):
											"&*(" + printLValueExpr(ctx, inner) + ")";
										case _:
											"&(" + printLValueExpr(ctx, inner) + ")";
									}
								case EField(_, _) | EIndex(_, _) | EIdent(_) if (isDirectPlaceExpr(a0) && !hasBoxedSelfField(ctx, a0) && StringTools.endsWith(argStrs[0], ".clone()")):
									var stripped = argStrs[0].substr(0, argStrs[0].length - ".clone()".length);
									switch (a0.kind) {
										case EIdent(staticName) if (ctx.lazyLockStatics.exists(staticName)):
											"&*(" + stripped + ")";
										case _:
											"&(" + stripped + ")";
									}
								case EIdent(staticName) if (ctx.lazyLockStatics.exists(staticName)):
									"&*(" + argStrs[0] + ")";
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
							recvStr + "." + name + "(" + printStrRefArg(ctx, args[0], argStrs[0]) + ")";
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
							var mapArgStr = switch (args[0].kind) {
								case EExt(RERcRefCellNew(inner = {kind: EExt(REMoveClosure(_, _, _) | REBorrowClosure(_, _, _)) | ELambda(_, _, _)})):
									printExpr(ctx, inner, PSOperand, POAssign, null);
								case _:
									argStrs[0];
							};
							recvStr + (isRefVec ? ".iter().cloned().map(" : ".into_iter().map(") + mapArgStr + ").collect()";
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
							case TTyNamed(_, rn, _) if (rn == "HashMap" || rn == "BoringOrderedMap" || StringTools.endsWith(rn, "::BoringOrderedMap")): true;
							case TTyExt(RTRef(_, _, TTyNamed(_, rn, _))) if (rn == "HashMap" || rn == "BoringOrderedMap" || StringTools.endsWith(rn, "::BoringOrderedMap")): true;
							case _: false;
						}) {
							recvStr + ".insert(" + argStrs[0] + ", " + argStrs[1] + ")";
						} else if ((name == "get" || name == "has" || name == "put" || name == "set" || name == "delete" || name == "remove" || name == "contains_key") && args.length >= 1 && recv.ty != null && switch (recv.ty) {
							case TTyNamed(_, rn, _) if (rn == "SortedMapTable" || rn == "SortedSetTable" || rn == "SortedMapTableBuilder" || rn == "SortedSetTableBuilder" || rn == "SortedMap" || rn == "SortedSet" || rn == "HashMap" || rn == "BoringOrderedMap" || StringTools.endsWith(rn, "::HashMap") || StringTools.endsWith(rn, "::BoringOrderedMap")): true;
							case TTyExt(RTRef(_, _, TTyNamed(_, rn, _))) if (rn == "SortedMapTable" || rn == "SortedSetTable" || rn == "SortedMapTableBuilder" || rn == "SortedSetTableBuilder" || rn == "SortedMap" || rn == "SortedSet" || rn == "HashMap" || rn == "BoringOrderedMap" || StringTools.endsWith(rn, "::HashMap") || StringTools.endsWith(rn, "::BoringOrderedMap")): true;
							case _: false;
						}) {
							var a0 = args[0];
							var isSortedTable = switch (recv.ty) {
								case TTyNamed(_, rn, _) if (rn != "HashMap" && rn != "BoringOrderedMap" && !StringTools.endsWith(rn, "::HashMap") && !StringTools.endsWith(rn, "::BoringOrderedMap")): true;
								case TTyExt(RTRef(_, _, TTyNamed(_, rn, _))) if (rn != "HashMap" && rn != "BoringOrderedMap" && !StringTools.endsWith(rn, "::HashMap") && !StringTools.endsWith(rn, "::BoringOrderedMap")): true;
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
									var unclonedKey = switch (a0.kind) {
										case EExt(REClone(inner)) if ((name == "get" || name == "has" || name == "contains_key") && isDirectPlaceExpr(inner) && !hasBoxedSelfField(ctx, inner)): inner;
										case ECall(TCTMethod(inner, "clone"), []) if ((name == "get" || name == "has" || name == "contains_key") && isDirectPlaceExpr(inner) && !hasBoxedSelfField(ctx, inner)): inner;
										case _: null;
									};
									newArgs[0] = unclonedKey != null ? ("&" + printRootExpr(ctx, unclonedKey)) : ("&(" + argStrs[0] + ")");
								}
							} else if (!isRef) {
								var innerA0Lit = switch (a0.kind) {
									case ECall(TCTMethod(r, "to_string"), []) if (switch (r.kind) { case ELit(TLString(_)): true; case _: false; }): r;
									case ELit(TLString(_)): a0;
									case _: null;
								};
								if (innerA0Lit != null && (name == "get" || name == "has" || name == "contains_key" || name == "remove" || name == "delete")) {
									newArgs[0] = printRootExpr(ctx, innerA0Lit);
								} else if (!(switch (a0.kind) {
									case EIdent(id) if (ctx.borrowedStrParams.exists(id)): true;
									case ELit(TLString(_)): true;
									case _: a0.ty != null && switch (a0.ty) {
										case TTyExt(RTRef(_, _, _)): true;
										case _: false;
									};
								})) {
									newArgs[0] = "&(" + argStrs[0] + ")";
								}
							}
							if (isSortedTable && name == "put" && newArgs.length == 2) {
								var a1 = args[1];
								var innerA1 = switch (a1.kind) {
									case EExt(RERef(false, inner)): inner;
									case _: a1;
								};
								var a1IsStrLit = switch (innerA1.kind) {
									case ELit(TLString(_)): true;
									case ECall(TCTMethod(r, "to_string"), []) if (switch (r.kind) { case ELit(TLString(_)): true; case _: false; }): true;
									case _: false;
								};
								var a1IsBorrowedStr = switch (innerA1.kind) {
									case EIdent(id) if (ctx.borrowedStrParams.exists(id)): true;
									case _: innerA1.ty != null && switch (innerA1.ty) {
										case TTyExt(RTRef(false, _, TTyScalar(TSString))): true;
										case _: false;
									};
								};
								var a1IsRef = switch (a1.kind) {
									case EExt(RERef(_, _)): true;
									case _: a1.ty != null && switch (a1.ty) {
										case TTyExt(RTRef(_, _, _)): true;
										case _: false;
									};
								};
								if (a1IsStrLit || a1IsBorrowedStr) {
									newArgs[1] = "&(" + argStrs[1] + ".to_string())";
								} else if (!a1IsRef && !StringTools.startsWith(StringTools.trim(newArgs[1]), "&")) {
									newArgs[1] = "&(" + newArgs[1] + ")";
								}
							}
							emitMethodCallWithHoist(ctx, recv, recvStr, name, newArgs);
						} else if (name == "push" && args.length == 1 && recv.ty != null && switch (recv.ty) { case TTyScalar(TSString): true; case _: false; }) {
							var a0 = args[0];
							var isIntArg = argStrs[0].indexOf("str_char_code_at(") >= 0 || switch (a0.kind) {
								case ELit(TLInt(_)): true;
								case _: a0.ty != null && switch (a0.ty) {
									case TTyScalar(TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
									case _: false;
								};
							};
							var argStr = isIntArg ? "char::from_u32((" + argStrs[0] + ") as u32).unwrap_or('\\u{FFFD}')" : argStrs[0];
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
						} else if (name == "get_ref" && args.length == 1 && (ctx.borrowedStrParams.exists(argStrs[0]) || (args[0].ty != null && switch (args[0].ty) { case TTyExt(RTRef(_, _, TTyScalar(TSString) | TTyNamed("str", _, []))): true; case _: false; }))) {
							recvStr + ".get_ref(&(" + argStrs[0] + ".to_string()))";
						} else if (name == "get_length" && args.length == 0 && recv.ty != null && switch (recv.ty) { case TTyScalar(TSString): true; case TTyExt(RTRef(_, _, TTyScalar(TSString))): true; case _: false; }) {
							"crate::boring_rt::str_utf16_len(&(" + recvStr + "))";
						} else if (name == "get_message" && args.length == 0 && recv.ty != null && switch (recv.ty) { case TTyScalar(TSString): true; case TTyExt(RTRef(_, _, TTyScalar(TSString))): true; case TTyNullable(TTyScalar(TSString)): true; case TTyNullable(TTyExt(RTRef(_, _, TTyScalar(TSString)))): true; case _: false; }) {
							recvStr + ".to_string()";
						} else if (name == "get_message" && args.length == 0 && recv.ty != null && switch (recv.ty) { case TTyNamed(_, rn, _) if (rn == "JsonException"): true; case TTyExt(RTRef(_, _, TTyNamed(_, rn, _))) if (rn == "JsonException"): true; case _: false; }) {
							"JsonException::describe(&(" + recvStr + ".fault))";
						} else if (name == "get_message" && args.length == 0 && recv.ty != null && switch (recv.ty) { case TTyNamed(_, rn, _) if (rn == "CoreException"): true; case TTyExt(RTRef(_, _, TTyNamed(_, rn, _))) if (rn == "CoreException"): true; case _: false; }) {
							"CoreException::describe_error(&(" + recvStr + ".error))";
						} else if (name == "get_message" && args.length == 0 && recv.ty != null && switch (recv.ty) { case TTyNamed(_, rn, _) if (rn == "FsException"): true; case TTyExt(RTRef(_, _, TTyNamed(_, rn, _))) if (rn == "FsException"): true; case _: false; }) {
							"FsException::describe(&(" + recvStr + ".error))";
						} else if (name == "get_message" && args.length == 0 && recv.ty != null && switch (recv.ty) { case TTyNamed(_, rn, _) if (rn == "NoSuchElementFaultException"): true; case TTyExt(RTRef(_, _, TTyNamed(_, rn, _))) if (rn == "NoSuchElementFaultException"): true; case _: false; }) {
							"NoSuchElementFaultException::describe(&(" + recvStr + ".fault))";
						} else if (name == "is_none" && args.length == 0 && ((recv.ty != null && switch (recv.ty) { case TTyScalar(TSInt32): true; case _: false; }) || switch (recv.kind) { case EIdent(id) if (ctx.i32CharCodeLocals.exists(id)): true; case _: false; })) {
							"(" + recvStr + " < 0)";
						} else if (name == "shift" && args.length == 0 && recv.ty != null && switch (recv.ty) { case TTyArray(_, false): true; case TTyExt(RTRef(_, _, TTyArray(_, false))): true; case _: false; }) {
							"if " + recvStr + ".is_empty() { None } else { Some(" + recvStr + ".remove(0)) }";
						} else if (name == "remove" && args.length == 1 && recv.ty != null && switch (recv.ty) { case TTyArray(_, false): true; case TTyExt(RTRef(_, _, TTyArray(_, false))): true; case _: false; }) {
							"{ let __rm_val = " + argStrs[0] + "; match " + recvStr + ".iter().position(|__x| *__x == __rm_val) { Option::Some(__i) => { " + recvStr + ".remove(__i); true }, Option::None => false } }";
						} else if (name == "blit" && args.length == 4) {
							"crate::boring_rt::bytes_blit(&mut (" + recvStr + "), " + argStrs[0] + ", &(" + argStrs[1] + "), " + argStrs[2] + ", " + argStrs[3] + ")";
						} else if (name == "fill" && args.length == 3) {
							"crate::boring_rt::bytes_fill(&mut (" + recvStr + "), " + argStrs[0] + ", " + argStrs[1] + ", " + argStrs[2] + ")";
						} else if (name == "set_float" && args.length == 2) {
							"crate::boring_rt::bytes_set_float(&mut (" + recvStr + "), " + argStrs[0] + ", " + argStrs[1] + ")";
						} else if (name == "get_float" && args.length == 1) {
							"crate::boring_rt::bytes_get_float(&(" + recvStr + "), " + argStrs[0] + ")";
						} else if (name == "set_double" && args.length == 2) {
							"crate::boring_rt::bytes_set_double(&mut (" + recvStr + "), " + argStrs[0] + ", " + argStrs[1] + ")";
						} else if (name == "get_double" && args.length == 1) {
							"crate::boring_rt::bytes_get_double(&(" + recvStr + "), " + argStrs[0] + ")";
						} else if (name == "exists" && args.length == 1 && recv.ty != null && switch (recv.ty) { case TTyNamed(mod, rn, _) if (rn == "HashMap" || rn == "BoringOrderedMap" || mod == "std.HashMap" || StringTools.endsWith(rn, "HashMap") || StringTools.endsWith(rn, "::BoringOrderedMap")): true; case TTyExt(RTRef(_, _, TTyNamed(mod, rn, _))) if (rn == "HashMap" || rn == "BoringOrderedMap" || mod == "std.HashMap" || StringTools.endsWith(rn, "HashMap") || StringTools.endsWith(rn, "::BoringOrderedMap")): true; case _: false; }) {
							var existsArg = switch (args[0].kind) {
								case ELit(TLString(_)): printRootExpr(ctx, args[0]);
								case ECall(TCTMethod(r, "to_string"), []) if (switch (r.kind) { case ELit(TLString(_)): true; case _: false; }): printRootExpr(ctx, r);
								case EExt(RERef(false, inner)): printExpr(ctx, args[0], PSRoot, POAtomic, null);
								case _: "&(" + argStrs[0] + ")";
							};
							recvStr + ".contains_key(" + existsArg + ")";
						} else {
							var isBorrowMutRecv = switch (recv.kind) {
								case EExt(REBorrowCall(_, true)): true;
								case _: false;
							};
							var recvBase = recv;
							while (recvBase != null) {
								var nextBase = switch (recvBase.kind) {
									case EField(inner, _): inner;
									case EExt(RERef(_, inner)): inner;
									case EExt(REDeref(inner)): inner;
									case EExt(REBorrowCall(inner, _)): inner;
									case _: null;
								};
								if (nextBase == null) break;
								recvBase = nextBase;
							}
							var recvRoot = recvBase != null ? (switch (recvBase.kind) {
								case EIdent(id): id;
								case _: null;
							}) : null;
							var recvIsRefImmut = recvBase != null && recvBase.ty != null && (switch (recvBase.ty) {
								case TTyExt(RTRef(false, _, _)): true;
								case _: false;
							});
							var recvIsKnownImmutable = !isBorrowMutRecv && (recvIsRefImmut || ((recvRoot == "self" || recvRoot == "this") && ctx.inImmutSelfMethod) || (recvRoot != null && ctx.borrowedImmutParams.exists(recvRoot) && !ctx.borrowedMutParams.exists(recvRoot)));
							if ((recvRoot != null || isBorrowMutRecv) && !recvIsKnownImmutable && !ctx.inLValue) {
								var hoistStmts:Array<String> = [];
								var newArgs:Array<String> = [];
								for (ai in 0...args.length) {
									var aStr = argStrs[ai];
									var isSelfCallArg = (recvRoot != null && (
										(aStr.indexOf(recvRoot + ".") >= 0 && aStr.indexOf("(") >= 0)
										|| (StringTools.startsWith(aStr, "&") && !StringTools.startsWith(aStr, "&mut ") && aStr.indexOf(recvRoot + ".") >= 0)
										|| aStr.indexOf("(" + recvRoot + ",") >= 0
										|| aStr.indexOf("(" + recvRoot + ")") >= 0
										|| aStr.indexOf(", " + recvRoot + ")") >= 0
										|| aStr.indexOf("&mut " + recvRoot) >= 0
									)) || (isBorrowMutRecv && (
										aStr.indexOf(".borrow()") >= 0
										|| aStr.indexOf(".borrow_mut()") >= 0
										|| (recvRoot != null && aStr.indexOf(recvRoot + ".") >= 0)
									));
									if (isSelfCallArg) {
										var tmpName = "__arg_hoist_" + ai;
										if (ctx.borrowedMutParams.exists("self") && aStr.indexOf("(&mut self)") >= 0) {
							aStr = StringTools.replace(aStr, "(&mut self)", "(self)");
						}
						if (StringTools.startsWith(aStr, "&mut ")) {
											hoistStmts.push("let mut " + tmpName + " = " + aStr.substr(5) + ";");
											newArgs.push("&mut " + tmpName);
										} else if (StringTools.startsWith(aStr, "&")) {
											var rInner = aStr.substr(1);
											hoistStmts.push("let " + tmpName + " = " + (rInner.indexOf("(") >= 0 ? rInner : "(" + rInner + ").clone()") + ";");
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
						var tlStaticFnKey = RustImports.toScreamingSnakeCase(typeName) + "_" + RustImports.toScreamingSnakeCase(name);
						if (ctx.threadLocalStatics.exists(tlStaticFnKey)) {
							return "{ let __f = " + tlStaticFnKey + ".with(|__s| __s.clone()); let mut __fg = __f.borrow_mut(); __fg(" + joined + ") }";
						}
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
							args.length == 1 ? ("crate::boring_rt::string_tools_hex(" + argStrs[0] + ", 0)") : ("crate::boring_rt::string_tools_hex(" + joined + ")");
						} else if (typeName == "StringTools" && name == "starts_with" && args.length == 2) {
							"crate::boring_rt::string_tools_starts_with(" + printStrRefArg(ctx, args[0], argStrs[0]) + ", " + printStrRefArg(ctx, args[1], argStrs[1]) + ")";
						} else if (typeName == "StringTools" && name == "ends_with" && args.length == 2) {
							"crate::boring_rt::string_tools_ends_with(" + printStrRefArg(ctx, args[0], argStrs[0]) + ", " + printStrRefArg(ctx, args[1], argStrs[1]) + ")";
						} else if (typeName == "StringTools" && name == "lpad" && args.length == 3) {
							"crate::boring_rt::string_tools_lpad(" + printStrRefArg(ctx, args[0], argStrs[0]) + ", " + printStrRefArg(ctx, args[1], argStrs[1]) + ", " + argStrs[2] + ")";
						} else if (typeName == "StringTools" && name == "ltrim" && args.length == 1) {
							"crate::boring_rt::string_tools_ltrim(" + printStrRefArg(ctx, args[0], argStrs[0]) + ")";
						} else if (typeName == "StringTools" && name == "rtrim" && args.length == 1) {
							"crate::boring_rt::string_tools_rtrim(" + printStrRefArg(ctx, args[0], argStrs[0]) + ")";
						} else if (typeName == "Bytes" && name == "concat" && args.length == 2) {
							"crate::boring_rt::bytes_concat(&(" + argStrs[0] + "), &(" + argStrs[1] + "))";
						} else if (typeName == "StringTools" && name == "trim" && args.length == 1) {
							"crate::boring_rt::string_tools_trim(" + printStrRefArg(ctx, args[0], argStrs[0]) + ")";
						} else if (typeName == "StringTools" && name == "replace" && args.length == 3) {
							"crate::boring_rt::string_tools_replace(" + printStrRefArg(ctx, args[0], argStrs[0]) + ", " + printStrRefArg(ctx, args[1], argStrs[1]) + ", " + printStrRefArg(ctx, args[2], argStrs[2]) + ")";
						} else if (typeName == "StringTools" && name == "is_space" && args.length == 2) {
							"crate::boring_rt::string_tools_is_space(" + printStrRefArg(ctx, args[0], argStrs[0]) + ", " + argStrs[1] + ")";
						} else if (typeName == "Sha256" && name == "make" && args.length == 1 && ctx.currentStructName != "Sha256") {
							var a0 = args[0];
							var isRef = switch (a0.kind) {
								case EExt(RERef(_, _)): true;
								case _: false;
							};
							var argStr = isRef ? argStrs[0] : "&(" + argStrs[0] + ")";
							"crate::runtime::sha256::Sha256::make(" + argStr + ")";
						} else if (typeName == "FPHelper" && (name == "i64_to_double" || name == "i64_to_f32") && args.length == 2) {
							{
								var fpA0 = StringTools.startsWith(argStrs[0], "-") ? argStrs[0] + "i32" : argStrs[0];
								var fpA1 = StringTools.startsWith(argStrs[1], "-") ? argStrs[1] + "i32" : argStrs[1];
								"crate::runtime::fp_helper::FPHelper::" + name + "((" + fpA0 + ") as u32, (" + fpA1 + ") as u32)";
							}
						} else if (typeName == "UStringCodec" && name == "from_code_points" && args.length == 1 && switch (args[0].kind) { case EIdent(_): true; case _: false; }) {
							"UStringCodec::from_code_points(" + argStrs[0] + ".clone())";
						} else if (typeName == "withoutDirectory" && name == "new" && args.length == 1) {
							"match std::path::Path::new(&(" + argStrs[0] + ")).file_name() { Some(__s) => __s.to_string_lossy().to_string(), None => (" + argStrs[0] + ").clone() }";
						} else if (typeName == "NodeFsProbe" && name == "mkdir_sync" && args.length == 2) {
							"std::fs::create_dir_all((" + argStrs[0] + ").as_str())";
						} else if (typeName == "NodeFsProbe" && name == "write_file_sync" && args.length == 3) {
							"std::fs::write((" + argStrs[0] + ").as_str(), (" + argStrs[1] + ").as_str())";
						} else if (typeName == "Test" && name == "ok" && (args.length == 1 || args.length == 2)) {
							if (args.length == 1 || argStrs[1] == "None") {
								"crate::boring_rt::Test::ok(" + argStrs[0] + ", String::new())";
							} else if (StringTools.startsWith(argStrs[1], "Some(") && StringTools.endsWith(argStrs[1], ")")) {
								"crate::boring_rt::Test::ok(" + argStrs[0] + ", " + argStrs[1].substr(5, argStrs[1].length - 6) + ")";
							} else {
								"crate::boring_rt::Test::ok(" + argStrs[0] + ", " + argStrs[1] + ")";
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
							var isVecLit0 = StringTools.startsWith(s0, "vec![") && StringTools.endsWith(s0, "]");
							var isVecLit1 = StringTools.startsWith(s1, "vec![") && StringTools.endsWith(s1, "]");
							if (isArc1 && isVecLit0 && !isVecLit1) {
								s0 = "std::sync::Arc::from([" + s0.substr(5, s0.length - 6) + "])";
							} else if (isArc0 && isVecLit1 && !isVecLit0) {
								s1 = "std::sync::Arc::from([" + s1.substr(5, s1.length - 6) + "])";
							}
							var fBits0 = floatBitsOfType(a0.ty);
							var fBits1 = floatBitsOfType(a1.ty);
							var isFloat0 = fBits0 > 0 || StringTools.endsWith(s0, "f64") || StringTools.endsWith(s0, "f32");
							var isFloat1 = fBits1 > 0 || StringTools.endsWith(s1, "f64") || StringTools.endsWith(s1, "f32");
							var isInt0 = (a0.ty != null && switch (a0.ty) { case TTyScalar(TSInt32 | TSInt64): true; case _: false; }) || StringTools.endsWith(s0, "as i32");
							var isInt1 = (a1.ty != null && switch (a1.ty) { case TTyScalar(TSInt32 | TSInt64): true; case _: false; }) || StringTools.endsWith(s1, "as i32");
							if (isFloat0 && isInt1) {
								var castMod = (fBits0 == 32 || StringTools.endsWith(s0, "f32")) ? "f32" : "f64";
								s1 = "(" + s1 + ") as " + castMod;
							} else if (isFloat1 && isInt0) {
								var castMod = (fBits1 == 32 || StringTools.endsWith(s1, "f32")) ? "f32" : "f64";
								s0 = "(" + s0 + ") as " + castMod;
							}
							if (StringTools.startsWith(s0, "Some(") && StringTools.endsWith(s0, ")")) {
								var s1IsShadowedOrNonOpt = (switch (a1.kind) {
									case EIdent(id) if (ctx.unwrappedOptLocals.exists(id) || ctx.narrowedOptionNames.exists(id)): true;
									case EExt(REClone({kind: EIdent(id)})) if (ctx.unwrappedOptLocals.exists(id) || ctx.narrowedOptionNames.exists(id)): true;
									case EExt(REIfExpr(_, te, ee)) if (te.ty != null && (switch (te.ty) { case TTyNullable(_): false; case _: true; }) && ee != null && ee.ty != null && (switch (ee.ty) { case TTyNullable(_): false; case _: true; })): true;
									case EExt(REIfExpr(_, te, _)) if (StringTools.endsWith(s0, ".0f64)") && te.ty != null && (switch (te.ty) { case TTyFloat(_, _): true; case _: false; })): true;
									case _: false;
								});
								if (s1IsShadowedOrNonOpt) {
									s0 = s0.substr(5, s0.length - 6);
								}
							}
							if (args.length == 3) {
								var msgStr = argStrs[2];
								if (msgStr == "None") {
									"crate::boring_rt::Test::equals(" + s0 + ", " + s1 + ")";
								} else if (StringTools.startsWith(msgStr, "Some(") && StringTools.endsWith(msgStr, ")")) {
									"crate::boring_rt::Test::equals_msg(" + s0 + ", " + s1 + ", " + msgStr.substr(5, msgStr.length - 6) + ")";
								} else {
									"crate::boring_rt::Test::equals_msg(" + s0 + ", " + s1 + ", " + msgStr + ")";
								}
							} else {
								"crate::boring_rt::Test::equals(" + s0 + ", " + s1 + ")";
							}
						} else if (typeName == "Test" && (name == "equals_float_msg" || name == "equals_float") && args.length == 4) {
							var ef0 = StringTools.endsWith(argStrs[0], "f64") ? argStrs[0] : "(" + argStrs[0] + ") as f64";
							var ef1 = StringTools.endsWith(argStrs[1], "f64") ? argStrs[1] : "(" + argStrs[1] + ") as f64";
							var ef2 = StringTools.endsWith(argStrs[2], "f64") ? argStrs[2] : "(" + argStrs[2] + ") as f64";
							var msgStr = argStrs[3];
							if (msgStr == "None") {
								"crate::boring_rt::Test::equals_float(" + ef0 + ", " + ef1 + ", " + ef2 + ")";
							} else if (StringTools.startsWith(msgStr, "Some(") && StringTools.endsWith(msgStr, ")")) {
								"crate::boring_rt::Test::equals_float_msg(" + ef0 + ", " + ef1 + ", " + ef2 + ", " + msgStr.substr(5, msgStr.length - 6) + ")";
							} else {
								"crate::boring_rt::Test::equals_float_msg(" + ef0 + ", " + ef1 + ", " + ef2 + ", " + msgStr + ")";
							}
						} else if ((name == "expect_err" || name == "expect_err_msg") && (args.length == 1 || args.length == 2)) {
							var a0Expr = switch (args[0].kind) {
								case EBlockExpr([SExpr(inner, _)], null): inner;
								case _: args[0];
							};
							var a0Str = printRootExpr(ctx, a0Expr);
							if (args.length == 2) {
								var msgStr = argStrs[1];
								if (msgStr == "None") {
									"crate::boring_rt::Test::expect_err(" + a0Str + ")";
								} else if (StringTools.startsWith(msgStr, "Some(") && StringTools.endsWith(msgStr, ")")) {
									"crate::boring_rt::Test::expect_err_msg(" + a0Str + ", " + msgStr.substr(5, msgStr.length - 6) + ")";
								} else {
									"crate::boring_rt::Test::expect_err_msg(" + a0Str + ", " + msgStr + ")";
								}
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
								var a0IsRc = args[0].ty != null && switch (args[0].ty) {
									case TTyExt(RTRcRefCell(_)): true;
									case TTyNamed(full, _, _) if (full.indexOf("Rc") >= 0 || full.indexOf("dyn ") >= 0): true;
									case _: false;
								};
								var a0IsConcreteStruct = args[0].ty != null && switch (args[0].ty) {
									case TTyNamed(_, sn, _) if (sn == "NoneDrawKind" || sn == "StripeDrawKind" || sn == "DotDrawKind"): true;
									case _: false;
								};
								if (a0IsConcreteStruct || !a0IsRc) {
									if (argStrs[1] == "DrawKind") {
										"{ let __chk: &dyn " + argStrs[1] + " = &(" + argStrs[0] + "); let _ = __chk; true }";
									} else {
										"std::any::Any::type_id(&(" + argStrs[0] + ")) == std::any::TypeId::of::<" + argStrs[1] + ">()";
									}
								} else if (argStrs[1] == "DrawKind") {
									"{ let __rc = " + argStrs[0] + "; let __b = __rc.borrow(); let __chk: &dyn " + argStrs[1] + " = &*__b; let _ = __chk; true }";
								} else {
									"(" + argStrs[0] + ").borrow().__as_any().is::<" + argStrs[1] + ">()";
								}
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
							var isOptEnumArg = switch (args[0].kind) {
								case ECall(TCTStaticMethod("Type", "create_enum"), _): true;
								case EExt(REClone({kind: ECall(TCTStaticMethod("Type", "create_enum"), _)})): true;
								case _: args[0].ty != null && switch (args[0].ty) {
									case TTyNullable(_): true;
									case _: false;
								};
							};
							if (isOptEnumArg) {
								"match " + ecArg + " { Some(__e) => __e.__enum_constructor(), None => panic!(\"Type.enumConstructor called on None\") }";
							} else {
								"(" + ecArg + ").__enum_constructor()";
							}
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
								case "Env": "crate::runtime::env::Env";
								case "Lambda": "crate::boring_rt::Lambda";
								case "HashMap": "std::collections::HashMap";
							case "Map": "crate::boring_rt::BoringOrderedMap";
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
							if (typeName == "SortedTable" && (mappedName == "sorted_table_map_builder" || mappedName == "sorted_table_set_builder") && argStrs.length == 1 && argStrs[0].indexOf("sorted_table_compare_strings") >= 0) {
								joined = "std::rc::Rc::new(std::cell::RefCell::new(|__a: &String, __b: &String| crate::runtime::sorted_table::SortedTable::sorted_table_compare_rust_str(__a, __b)))";
							} else if (typeName == "SortedTable" && (mappedName == "sorted_table_map_builder" || mappedName == "sorted_table_set_builder") && argStrs.length == 1 && argStrs[0].indexOf("sorted_table_compare_ints") >= 0 && argStrs[0].indexOf("Rc::new") < 0) {
								joined = "std::rc::Rc::new(std::cell::RefCell::new(" + argStrs[0] + "))";
							} else if ((typeName == "Fs" && (name == "make_dirs" || name == "write_text" || name == "read_text" || name == "exists" || name == "remove_file" || name == "is_directory" || name == "read_dir" || name == "append_text" || name == "delete_file" || name == "delete_tree" || name == "rename")) || (typeName == "Console" && (name == "log" || name == "error")) || (typeName == "Env" && (name == "get" || name == "set" || name == "remove"))) {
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
								argStrs = fsArgs;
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
										"match crate::runtime::u_string::at(" + usArg + ", (" + argStrs[1] + ") as u32) { Some(__c) => Some(__c as i32), None => None }";
									case "slice" if (argStrs.length == 3):
										"crate::runtime::u_string::slice(" + usArg + ", " + argStrs[1] + ", " + argStrs[2] + ").to_utf8_lossy()";
									case "to_code_points" | "toCodePoints" if (argStrs.length == 1):
										"crate::runtime::u_string::UString::u_string_to_code_points(" + usArg + ")";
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
							} else if (typeName == "TestPlatform") {
								switch (name) {
									case "current_test_id" | "currentTestId": "crate::runtime::test::current_test_id()";
									case "raise" if (argStrs.length == 1): "panic!(\"{}\", " + argStrs[0] + ")";
									case "int_to_string" | "intToString" if (argStrs.length == 1): "(" + argStrs[0] + ").to_string()";
									case "float_to_string" | "floatToString" if (argStrs.length == 1): "format!(\"{}\", " + argStrs[0] + ")";
									case _: qual + "::" + mappedName + "(" + joined + ")";
								}
							} else if (typeName == "UStringPlatform") {
								switch (name) {
									case "end" if (argStrs.length == 1): "(" + argStrs[0] + ").encode_utf16().count() as i32";
									case "code_at" | "codeAt" if (argStrs.length == 2): "match crate::runtime::u_string::at(crate::runtime::u_string::UString::from((" + argStrs[0] + ").as_str()).as_ustr(), (" + argStrs[1] + ") as u32) { Some(__c) => __c as i32, None => -1 }";
									case "advance" if (argStrs.length == 2): "{ let __u = crate::runtime::u_string::UString::from((" + argStrs[0] + ").as_str()); let __i = (" + argStrs[1] + ").max(0) as usize; let __s = __u.as_slice(); if __i < __s.len() && (0xD800..=0xDBFF).contains(&__s[__i]) && __i + 1 < __s.len() && (0xDC00..=0xDFFF).contains(&__s[__i + 1]) { (__i + 2) as i32 } else { (__i + 1).min(__s.len()) as i32 } }";
									case "substring_between" | "substringBetween" if (argStrs.length == 3): "crate::runtime::u_string::slice(crate::runtime::u_string::UString::from((" + argStrs[0] + ").as_str()).as_ustr(), " + argStrs[1] + ", " + argStrs[2] + ").to_utf8_lossy()";
									case "from_code_point" | "fromCodePoint" if (argStrs.length == 1): "crate::runtime::u_string::UString::u_string_from_code_point(" + argStrs[0] + ").to_utf8_lossy()";
									case _: qual + "::" + mappedName + "(" + joined + ")";
								}
							} else if (typeName == "Env" && name == "get") {
								"match " + qual + "::" + mappedName + "(" + joined + ") { Some(__s) => Some(__s.to_utf8_lossy()), None => None }";
							} else if (typeName == "Fs" && name == "read_text") {
								"match " + qual + "::" + mappedName + "(" + joined + ") { Ok(__s) => Ok(__s.to_utf8_lossy()), Err(__e) => Err(match __e.kind { crate::runtime::fs::FsErrorKind::NotFound => crate::std::fs_error::FsError::NotFound { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy(), native_detail: __e.native_detail.to_utf8_lossy() }, crate::runtime::fs::FsErrorKind::PermissionDenied => crate::std::fs_error::FsError::PermissionDenied { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy(), native_detail: __e.native_detail.to_utf8_lossy() }, crate::runtime::fs::FsErrorKind::NotDirectory => crate::std::fs_error::FsError::NotDirectory { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy(), native_detail: __e.native_detail.to_utf8_lossy() }, crate::runtime::fs::FsErrorKind::AlreadyExists => crate::std::fs_error::FsError::AlreadyExists { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy(), native_detail: __e.native_detail.to_utf8_lossy() }, crate::runtime::fs::FsErrorKind::InvalidInput => crate::std::fs_error::FsError::InvalidInput { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy(), native_detail: __e.native_detail.to_utf8_lossy() }, crate::runtime::fs::FsErrorKind::IsDirectory => crate::std::fs_error::FsError::IsDirectory { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy(), native_detail: __e.native_detail.to_utf8_lossy() }, crate::runtime::fs::FsErrorKind::Unavailable => crate::std::fs_error::FsError::Unavailable { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy() }, crate::runtime::fs::FsErrorKind::Other => crate::std::fs_error::FsError::Other { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy(), native_detail: __e.native_detail.to_utf8_lossy() } }) }";
							} else if (typeName == "Fs" && name == "read_dir") {
								"match " + qual + "::" + mappedName + "(" + joined + ") { Ok(__v) => { let mut __out = Vec::with_capacity(__v.len()); for __s in __v { __out.push(__s.to_utf8_lossy()); } Ok(__out) }, Err(__e) => Err(match __e.kind { crate::runtime::fs::FsErrorKind::NotFound => crate::std::fs_error::FsError::NotFound { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy(), native_detail: __e.native_detail.to_utf8_lossy() }, crate::runtime::fs::FsErrorKind::PermissionDenied => crate::std::fs_error::FsError::PermissionDenied { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy(), native_detail: __e.native_detail.to_utf8_lossy() }, crate::runtime::fs::FsErrorKind::NotDirectory => crate::std::fs_error::FsError::NotDirectory { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy(), native_detail: __e.native_detail.to_utf8_lossy() }, crate::runtime::fs::FsErrorKind::AlreadyExists => crate::std::fs_error::FsError::AlreadyExists { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy(), native_detail: __e.native_detail.to_utf8_lossy() }, crate::runtime::fs::FsErrorKind::InvalidInput => crate::std::fs_error::FsError::InvalidInput { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy(), native_detail: __e.native_detail.to_utf8_lossy() }, crate::runtime::fs::FsErrorKind::IsDirectory => crate::std::fs_error::FsError::IsDirectory { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy(), native_detail: __e.native_detail.to_utf8_lossy() }, crate::runtime::fs::FsErrorKind::Unavailable => crate::std::fs_error::FsError::Unavailable { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy() }, crate::runtime::fs::FsErrorKind::Other => crate::std::fs_error::FsError::Other { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy(), native_detail: __e.native_detail.to_utf8_lossy() } }) }";
							} else if (typeName == "Fs" && (name == "write_text" || name == "append_text" || name == "make_dirs" || name == "delete_file" || name == "delete_tree" || name == "rename" || name == "remove_file")) {
								qual + "::" + mappedName + "(" + joined + ").map_err(|__e| match __e.kind { crate::runtime::fs::FsErrorKind::NotFound => crate::std::fs_error::FsError::NotFound { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy(), native_detail: __e.native_detail.to_utf8_lossy() }, crate::runtime::fs::FsErrorKind::PermissionDenied => crate::std::fs_error::FsError::PermissionDenied { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy(), native_detail: __e.native_detail.to_utf8_lossy() }, crate::runtime::fs::FsErrorKind::NotDirectory => crate::std::fs_error::FsError::NotDirectory { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy(), native_detail: __e.native_detail.to_utf8_lossy() }, crate::runtime::fs::FsErrorKind::AlreadyExists => crate::std::fs_error::FsError::AlreadyExists { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy(), native_detail: __e.native_detail.to_utf8_lossy() }, crate::runtime::fs::FsErrorKind::InvalidInput => crate::std::fs_error::FsError::InvalidInput { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy(), native_detail: __e.native_detail.to_utf8_lossy() }, crate::runtime::fs::FsErrorKind::IsDirectory => crate::std::fs_error::FsError::IsDirectory { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy(), native_detail: __e.native_detail.to_utf8_lossy() }, crate::runtime::fs::FsErrorKind::Unavailable => crate::std::fs_error::FsError::Unavailable { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy() }, crate::runtime::fs::FsErrorKind::Other => crate::std::fs_error::FsError::Other { operation: __e.operation.to_utf8_lossy(), path: __e.path.to_utf8_lossy(), native_detail: __e.native_detail.to_utf8_lossy() } })";
							} else if (typeName == "Process" && name == "args" && args.length == 0) {
								"{ let __args = " + qual + "::args(); let mut __out = Vec::with_capacity(__args.len()); for __s in __args { __out.push(__s.to_utf8_lossy()); } __out }";
							} else {
								argStrs.length >= 2 ? hoistConflictingStaticCallArgs(ctx, qual + "::" + mappedName, argStrs) : qual + "::" + mappedName + "(" + joined + ")";
							}
						}
					case TCTClosure(callee):
						var closureParamTys:Null<Array<TType<RustTyExt>>> = null;
						var closureParamTypeNames:Null<Array<String>> = null;
						var ct = callee.ty;
						if (ct == null) {
							var ce = callee;
							while (ce != null && ct == null) {
								if (ce.ty != null) {
									ct = ce.ty;
								} else {
									ce = switch (ce.kind) {
										case EExt(REBorrowCall(recv, _)): recv;
										case EExt(REClone(inner)): inner;
										case EExt(REDeref(inner)): inner;
										case _: null;
									};
								}
							}
						}
						if (ct != null) {
							while (ct != null) {
								switch (ct) {
									case TTyExt(RTRef(_, _, inner)): ct = inner;
									case TTyExt(RTRcRefCell(inner)): ct = inner;
									case TTyNullable(inner): ct = inner;
									case TTyFn(ps, _):
										closureParamTys = [for (p in ps) p.ty];
										ct = null;
									case TTyNamed(_, tn, _) if (StringTools.startsWith(tn, "dyn FnMut(") || StringTools.startsWith(tn, "dyn Fn(")):
										var openIdx = tn.indexOf("(");
										var closeIdx = tn.indexOf(")");
										if (openIdx >= 0 && closeIdx > openIdx + 1) {
											closureParamTypeNames = [for (part in tn.substr(openIdx + 1, closeIdx - openIdx - 1).split(",")) StringTools.trim(part)];
										}
										ct = null;
									case _: ct = null;
								}
							}
						}
						var closureArgStrs = [
							for (i in 0...args.length) {
								var s = argStrs[i];
								s = switch (args[i].kind) {
									case ECall(TCTFreeFunc("Some", _), [innerSome]):
										switch (innerSome.kind) {
											case EIdent(id) if (ctx.optionEnumRecordLocals.exists(id)):
												id;
											case EExt(REClone({kind: EIdent(id)})) if (ctx.optionEnumRecordLocals.exists(id)):
												id;
											case ECall(TCTStaticMethod("EnumRecord", "from_name"), _):
												printRootExpr(ctx, innerSome);
											case EExt(REClone({kind: ECall(TCTStaticMethod("EnumRecord", "from_name"), _)})):
												printRootExpr(ctx, innerSome);
											case _:
												if (StringTools.startsWith(s, "Some(EnumRecord::from_name(") && StringTools.endsWith(s, ")")) {
													s.substr(5, s.length - 6);
												} else {
													s;
												}
										}
									case EExt(REClone({kind: EIdent(id)})) if (StringTools.startsWith(id, "__arg") && !ctx.borrowedImmutParams.exists(id) && !ctx.borrowedStrParams.exists(id)):
										id;
									case _: s;
								};
								var pIsUnion = false;
								if (closureParamTys != null && i < closureParamTys.length && closureParamTys[i] != null) {
									pIsUnion = switch (closureParamTys[i]) {
										case TTyNamed(_, tn, _): tn == "Union" || ctx.unionTypeAliases.exists(tn);
										case _: false;
									};
								} else if (closureParamTypeNames != null && i < closureParamTypeNames.length) {
									var pn = closureParamTypeNames[i];
									pIsUnion = pn == "Union" || ctx.unionTypeAliases.exists(pn);
								}
								var aIsString = (args[i].ty != null && switch (args[i].ty) {
									case TTyScalar(TSString): true;
									case _: false;
								}) || StringTools.startsWith(s, "EnumRecord::get_row(");
								if (pIsUnion && aIsString && !StringTools.endsWith(s, ".into()")) {
									s = s + ".into()";
								}
								s;
							}
						];
						var calleeIdent:Null<String> = switch (callee.kind) {
							case EIdent(id): id;
							case EExt(REClone({kind: EIdent(id)})): id;
							case EExt(REDeref({kind: EIdent(id)})): id;
							case _: null;
						};
						var closureHoists:Array<String> = [];
						if (calleeIdent != null && closureArgStrs.length > 0) {
							for (hi in 0...closureArgStrs.length) {
								if (containsIdentWord(closureArgStrs[hi], calleeIdent)) {
									var hTmp = "__arg_hoist_" + hi;
									closureHoists.push("let " + hTmp + " = " + closureArgStrs[hi] + ";");
									closureArgStrs[hi] = hTmp;
								}
							}
						}
						var closureJoined = closureArgStrs.join(", ");
						var cStr = printExpr(ctx, callee, PSCallee, POPostfix, null);
						var isOptRcFn = callee.ty != null && switch (callee.ty) {
							case TTyNullable(TTyExt(RTRcRefCell(_))): true;
							case TTyExt(RTRef(_, _, TTyNullable(TTyExt(RTRcRefCell(_))))): true;
							case _: false;
						};
						var isRcFn = callee.ty != null && switch (callee.ty) {
							case TTyExt(RTRcRefCell(_)): true;
							case TTyExt(RTRef(_, _, TTyExt(RTRcRefCell(_)))): true;
							case _: false;
						};
						var isAlreadyGuard = switch (callee.kind) {
							case EIdent(id) if (StringTools.startsWith(id, "__fn_guard")): true;
							case _: false;
						};
						var closureCallExpr = if (isOptRcFn && !isAlreadyGuard) {
							var isUnitCall = expr.ty == null || switch (expr.ty) {
								case TTyScalar(TSUnit): true;
								case _: false;
							};
							var callSemi = isUnitCall ? ";" : "";
							"if let Some(__cb) = (" + cStr + ").as_ref() { (__cb.borrow_mut())(" + closureJoined + ")" + callSemi + " }";
						} else if (isRcFn && !isAlreadyGuard) {
							"(" + cStr + ").borrow_mut()(" + closureJoined + ")";
						} else {
							switch (callee.kind) {
								case EField(_, _) | EExt(REBorrowCall(_, _)): "(" + cStr + ")(" + closureJoined + ")";
								case _: cStr + "(" + closureJoined + ")";
							}
						};
						if (closureHoists.length > 0) {
							"{ " + closureHoists.join(" ") + " " + closureCallExpr + " }";
						} else {
							closureCallExpr;
						}
					case TCTNew(typeName, typeArgs):
						var qualNew = switch (typeName) {
							case "HashMap": "std::collections::HashMap";
							case "Map": "crate::boring_rt::BoringOrderedMap";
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
							if (ctx.inReturnValue || ctx.deadOptWbLocals.exists(wb.lhsStr)) {
								post.push("if let Some(__wb_v) = " + wb.tmp + " { *" + wb.outerLhs + " = Some(__wb_v); }");
							} else {
								post.push("if let Some(__wb_v) = " + wb.tmp + " { *" + wb.outerLhs + " = Some(__wb_v.clone()); " + wb.lhsStr + " = __wb_v; }");
							}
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
				var isInt32OpTy = function(t:Null<TType<RustTyExt>>):Bool {
					if (t == null) return false;
					return switch (t) {
						case TTyScalar(TSInt32 | TSUInt32): true;
						case _: false;
					};
				};
				if (isInt32OpTy(al.ty) && isInt32OpTy(ar.ty)) {
					var wMethod = aop == TBAdd ? "wrapping_add" : (aop == TBSub ? "wrapping_sub" : "wrapping_mul");
					var wl = printRootExpr(ctx, al);
					var wr = printRootExpr(ctx, ar);
					"(" + wl + " as i32)." + wMethod + "(" + wr + " as i32)";
				} else {
					var lhs = printExpr(ctx, CoreAst.mkExpr(EBinary(aop, al, ar), expr.ty, expr.span), PSLeft, PrecedenceTable.binOpToPrecOp(TBBitOr), null);
					lhs + " | 0";
				}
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
				var leftEndsWithAs = StringTools.endsWith(leftStr, " as i32")
					|| StringTools.endsWith(leftStr, " as u32")
					|| StringTools.endsWith(leftStr, " as i64")
					|| StringTools.endsWith(leftStr, " as u64")
					|| StringTools.endsWith(leftStr, " as usize")
					|| StringTools.endsWith(leftStr, " as isize")
					|| StringTools.endsWith(leftStr, " as f64")
					|| StringTools.endsWith(leftStr, " as f32");
				if ((op == TBLt || op == TBLtEq || op == TBGt || op == TBGtEq || op == TBShl || op == TBShr)
					&& (isCastExpr(effLeft) || leftEndsWithAs)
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
				if (isEqOp) {
					switch (effLeft.kind) {
						case EIdent(staticName) if (ctx.lazyLockStatics.exists(staticName) && !StringTools.startsWith(leftStr, "*")):
							leftStr = "*" + leftStr;
						case _:
					}
					switch (effRight.kind) {
						case EIdent(staticName) if (ctx.lazyLockStatics.exists(staticName) && !StringTools.startsWith(rightStr, "*")):
							rightStr = "*" + rightStr;
						case _:
					}
				}
				if (isCmpOrArith && (op == TBLt || op == TBLtEq || op == TBGt || op == TBGtEq || op == TBEq || op == TBNotEq)) {
					if (ctx.i32CharCodeLocals.exists(leftStr) && StringTools.startsWith(rightStr, "Some(") && StringTools.endsWith(rightStr, ")")) {
						rightStr = rightStr.substr(5, rightStr.length - 6);
					} else if (ctx.i32CharCodeLocals.exists(rightStr) && StringTools.startsWith(leftStr, "Some(") && StringTools.endsWith(leftStr, ")")) {
						leftStr = leftStr.substr(5, leftStr.length - 6);
					}
				}
				if (isCmpOrArith) {
					var leftFBits = floatBitsOfType(left.ty);
					var rightFBits = floatBitsOfType(right.ty);
					var leftIsI32 = left.ty != null && switch (left.ty) {
						case TTyScalar(TSInt32): true;
						case _: false;
					};
					var rightIsI32 = right.ty != null && switch (right.ty) {
						case TTyScalar(TSInt32): true;
						case _: false;
					};
					if (leftFBits > 0 && isIntLit(right)) {
						rightStr = rightStr + ".0f" + leftFBits;
					} else if (rightFBits > 0 && isIntLit(left)) {
						leftStr = leftStr + ".0f" + rightFBits;
					} else if (isIntLit(left) && (StringTools.endsWith(rightStr, ".floor()") || StringTools.endsWith(rightStr, ".ceil()") || StringTools.endsWith(rightStr, ".round()"))) {
						rightStr = "(" + rightStr + ") as i32";
					} else if (isIntLit(right) && (StringTools.endsWith(leftStr, ".floor()") || StringTools.endsWith(leftStr, ".ceil()") || StringTools.endsWith(leftStr, ".round()"))) {
						leftStr = "(" + leftStr + ") as i32";
					} else if (leftFBits > 0 && rightIsI32) {
						rightStr = "(" + rightStr + " as f" + leftFBits + ")";
					} else if (rightFBits > 0 && leftIsI32) {
						leftStr = "(" + leftStr + " as f" + rightFBits + ")";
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
						if (StringTools.startsWith(t, "crate::boring_rt::str_utf16_len(&(") && StringTools.endsWith(t, "))")) {
							return t.substr("crate::boring_rt::str_utf16_len(&(".length, t.length - "crate::boring_rt::str_utf16_len(&(".length - 2);
						}
						if (StringTools.startsWith(t, "crate::boring_rt::str_utf16_len(&") && StringTools.endsWith(t, ")")) {
							return t.substr("crate::boring_rt::str_utf16_len(&".length, t.length - "crate::boring_rt::str_utf16_len(&".length - 1);
						}
						if (StringTools.startsWith(t, "crate::boring_rt::str_utf16_len(") && StringTools.endsWith(t, ")")) {
							return t.substr("crate::boring_rt::str_utf16_len(".length, t.length - "crate::boring_rt::str_utf16_len(".length - 1);
						}
						return null;
					};
					var formatIsEmptyRecv = function(raw:String):String {
						var r = StringTools.trim(raw);
						if (StringTools.startsWith(r, "*")) {
							var derefTarget = r.substr(1);
							return ctx.lazyLockStatics.exists(derefTarget) ? derefTarget : "(" + r + ")";
						}
						return r;
					};
					var rTrim = StringTools.trim(rightStr);
					var lTrim = StringTools.trim(leftStr);
					if (rTrim == "0" || rTrim == "0i32" || rTrim == "0usize") {
						var recv = extractUtf16CountRecv(leftStr);
						if (recv != null) {
							var mRecv = formatIsEmptyRecv(recv);
							if (op == TBEq || op == TBLtEq) return mRecv + ".is_empty()";
							if (op == TBNotEq || op == TBGt) return "!" + mRecv + ".is_empty()";
						}
					} else if (lTrim == "0" || lTrim == "0i32" || lTrim == "0usize") {
						var recv = extractUtf16CountRecv(rightStr);
						if (recv != null) {
							var mRecv = formatIsEmptyRecv(recv);
							if (op == TBEq || op == TBGtEq) return mRecv + ".is_empty()";
							if (op == TBNotEq || op == TBLt) return "!" + mRecv + ".is_empty()";
						}
					}
				}
				if (op == TBEq || op == TBNotEq) {
					var leftIsStr = isStrCmpExpr(left);
					var rightIsStr = isStrCmpExpr(right);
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
						var unwrapOptRc = function(t:Null<TType<RustTyExt>>):Bool {
							if (t == null) return false;
							var inner = switch (t) {
								case TTyExt(RTRef(_, _, x)): x;
								case x: x;
							};
							return switch (inner) {
								case TTyNullable(TTyExt(RTRcRefCell(_))): true;
								case _: false;
							};
						};
						if (unwrapOptRc(left.ty) && unwrapOptRc(right.ty)) {
							if (op == TBEq) {
								return "match (" + leftStr + ".as_ref(), " + rightStr + ".as_ref()) { (Option::None, Option::None) => true, (Option::Some(a), Option::Some(b)) => std::rc::Rc::ptr_eq(a, b), _ => false }";
							} else {
								return "match (" + leftStr + ".as_ref(), " + rightStr + ".as_ref()) { (Option::None, Option::None) => false, (Option::Some(a), Option::Some(b)) => !std::rc::Rc::ptr_eq(a, b), _ => true }";
							}
						}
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
					formatUShrExpr(left.ty, leftStr, rightStr);
				} else if ((op == TBAdd || op == TBSub || op == TBMul) && left.ty != null && right.ty != null && (switch (left.ty) {
					case TTyScalar(TSInt32 | TSInt64): true;
					case _: false;
				}) && (switch (right.ty) {
					case TTyScalar(TSInt32 | TSInt64): true;
					case _: false;
				})) {
					var wty = switch (left.ty) { case TTyScalar(TSInt64): "i64"; case _: "i32"; };
					var wfn = op == TBAdd ? "wrapping_add" : (op == TBSub ? "wrapping_sub" : "wrapping_mul");
					var wLeft = printRootExpr(ctx, left);
					var wRight = printRootExpr(ctx, right);
					if (wLeft.indexOf(".borrow_mut()") >= 0 && wRight.indexOf(".borrow_mut()") >= 0) {
						"{ let __a = " + wLeft + "; let __b = " + wRight + "; " + wty + "::" + wfn + "(__a, __b) }";
					} else {
						wty + "::" + wfn + "(" + wLeft + ", " + wRight + ")";
					}
				} else {
					var lIsU32 = (op == TBBitXor || op == TBBitOr || op == TBBitAnd) && left.ty != null && RustPrinterType.printType(left.ty) == "u32";
					if (lIsU32) {
						var u32Rhs:Null<String> = switch (right.kind) {
							case ELit(TLInt(v, _, _)):
								var u = u32LitFromSignedStr(v);
								u != null ? (u + "u32") : null;
							case EUnary(TUNeg, inner):
								switch (inner.kind) {
									case ELit(TLInt(v, _, _)):
										var u = u32LitFromSignedStr("-" + v);
										u != null ? (u + "u32") : null;
									case _: null;
								}
							case _: null;
						};
						if (u32Rhs != null) {
							rightStr = u32Rhs;
						} else if (StringTools.startsWith(rightStr, "IntOps::from(")) {
							rightStr = "((" + rightStr + ") as u32)";
						}
					}
					leftStr + " " + printBinOp(op) + " " + rightStr;
				}
			case EArrayLit(elems):
				var parts:Array<String> = [];
				for (e in elems) {
					parts.push(printRootExpr(ctx, e));
				}
				var arrHoists = hoistConflictingRefCellArgs(parts);
				if (arrHoists.hoists.length > 0) {
					"{ " + arrHoists.hoists.join(" ") + " vec![" + arrHoists.args.join(", ") + "] }";
				} else {
					"vec![" + parts.join(", ") + "]";
				}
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
				var isVoidInner = inner.ty != null && switch (inner.ty) {
					case TTyScalar(TSVoid | TSUnit): true;
					case _: false;
				};
				if (isVoidInner) {
					switch (targetType) {
						case TTyNamed(_, tName, []) if (tName != "String" && tName != "bool" && tName != "usize"):
							var vStr = printRootExpr(ctx, inner);
							return tName + "::__create_enum(" + vStr + ".clone()).unwrap_or_default()";
						case _:
					}
				}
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
				var innerBaseTyStr = innerTyStr;
				if (StringTools.startsWith(innerBaseTyStr, "&mut ")) {
					innerBaseTyStr = innerBaseTyStr.substr(5);
				} else if (StringTools.startsWith(innerBaseTyStr, "&")) {
					innerBaseTyStr = innerBaseTyStr.substr(1);
				}
				if (isUsizeTarget && isOptIntInner) {
					"match " + printRootExpr(ctx, inner) + " { Option::Some(__v) => __v, _ => 0 } as usize";
				} else if (isTraitObjDowncast) {
					"match (" + printRootExpr(ctx, inner) + ").borrow().__as_any().downcast_ref::<" + targetTyStr + ">() { Option::Some(__v) => __v.clone(), Option::None => Default::default() }";
				} else if (!isPrimitiveTarget && innerBaseTyStr != "" && innerBaseTyStr == targetTyStr) {
					printRootExpr(ctx, inner);
				} else if (!isPrimitiveTarget && (innerTyStr == "String" || innerTyStr == "Cell" || innerTyStr == "Union")) {
					var convSuffix = (innerTyStr == "String") ? ".clone()" : ".to_string()";
					"match EnumRecord::from_name::<" + targetTyStr + ">(" + printRootExpr(ctx, inner) + convSuffix + ") { Option::Some(__v) => __v, Option::None => Default::default() }";
				} else {
					var castInner = printExpr(ctx, inner, PSLeft, POCast, null);
					if (targetTyStr == "u32" || targetTyStr == "u64" || targetTyStr == "usize") {
						var trimmedCast = castInner;
						while (StringTools.startsWith(trimmedCast, "(") && StringTools.endsWith(trimmedCast, ")")) {
							trimmedCast = StringTools.trim(trimmedCast.substr(1, trimmedCast.length - 2));
						}
						if (StringTools.startsWith(trimmedCast, "-")) {
							var suffix = (targetTyStr == "u64") ? "i64" : "i32";
							var allDigits = trimmedCast.length > 1;
							for (ci in 1...trimmedCast.length) {
								var ch = trimmedCast.charCodeAt(ci);
								if (ch < 48 || ch > 57) { allDigits = false; break; }
							}
							if (allDigits) { castInner = "(" + trimmedCast + suffix + ")"; }
						}
					}
					castInner + " as " + targetTyStr;
				}
			case ELambda(params, retType, body):
				var pParts:Array<String> = [];
				for (p in params) {
					var prefix = p.isMutable ? "mut " : "";
					pParts.push(prefix + p.name + ": " + RustPrinterType.printType(p.ty));
				}
				var sig = "|" + pParts.join(", ") + "|";
				var prevRetTy = ctx.currentFnRetTy;
				ctx.currentFnRetTy = retType;
				var bodyStr = switch (body) {
					case TLBExpr(bExpr):
						sig + " " + printRootExpr(ctx, bExpr);
					case TLBBlock(stmts):
						sig + " -> " + RustPrinterType.printType(retType) + " " + printInlineBlock(ctx, stmts);
				};
				ctx.currentFnRetTy = prevRetTy;
				bodyStr;
			case EBlockExpr(stmts, tail):
				printBlockExpr(ctx, stmts, tail, expr.ty);
			case EExt(ext):
				printExprExt(ctx, ext, expr.ty);
		};
	}

	static function printExprExt(ctx:RustPrintContext, ext:RustExprExt, ?exprTy:TType<RustTyExt>):String {
		return switch (ext) {
			case RERef(isMut, inner):
				if (isMut) {
					var unwrappedSelfCap = brbr.targets.rust.passes.RustBorrowRewritePass.unwrapSelfCapMoveClosure(inner);
					if (unwrappedSelfCap != inner) {
						return "&mut " + printExpr(ctx, unwrappedSelfCap, PSOperand, POUnary, null);
					}
					switch (inner.kind) {
						case EIdent(id) if (ctx.borrowedMutParams.exists(id)):
							return id;
						case _:
					}
				}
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
						case EIdent(id): ctx.borrowedImmutParams.exists(id) || ctx.borrowedStrParams.exists(id);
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
				if (!isMut) {
					switch (inner.kind) {
						case EField(_, _):
							var normInner = StringTools.replace(StringTools.trim(printRootExpr(ctx, inner)), ".clone()", "");
							if (ctx.narrowedOptionExprs.exists(normInner)) {
								return "(match &" + normInner + " { Option::Some(__opt_val) => __opt_val, _ => unreachable!() })";
							}
						case _:
					}
				}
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
					switch (unwrapSameTypeCast(inner).kind) {
						case EExt(REMatchArm(subj, arms)):
							var optInfo = extractBorrowableOptionUnwrapSubj(ctx, subj);
							if (optInfo != null && isOptionUnwrapMatch(arms)) {
								var prevLV = ctx.inLValue;
								ctx.inLValue = true;
								var subjStr = optInfo.useAsRef
									? printExpr(ctx, optInfo.expr, PSReceiver, POPostfix, null) + ".as_ref()"
									: "&" + printExpr(ctx, optInfo.expr, PSOperand, POUnary, null);
								ctx.inLValue = prevLV;
								var armParts:Array<String> = [];
								for (arm in arms) {
									armParts.push(printPattern(ctx, arm.pat) + " => " + printRootExpr(ctx, arm.value));
								}
								return "match " + subjStr + " { " + armParts.join(", ") + " }";
							}
						case _:
					}
				} else {
					var mutInner = inner;
					while (true) {
						switch (mutInner.kind) {
							case ECast(sub, _, _) | EExt(REClone(sub)): mutInner = sub;
							case _: break;
						}
					}
					switch (mutInner.kind) {
						case EExt(REMatchArm(subj, arms)):
							var optInner:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = switch (subj.kind) {
								case EExt(REClone(ci)) if (isDirectPlaceExpr(ci) && !hasBoxedSelfField(ctx, ci)): ci;
								case ECall(TCTMethod(ci, "clone"), []) if (isDirectPlaceExpr(ci) && !hasBoxedSelfField(ctx, ci)): ci;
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
					case EExt(REClone(clonedInner = {kind: EIndex({kind: EExt(REBorrowCall(_, false))}, _)})) if (isMut): clonedInner;
					case _: inner;
				};
				if (isMut) {
					var unwrappedMut = refTarget;
					while (unwrappedMut != null) {
						switch (unwrappedMut.kind) {
							case EExt(REClone(sub)) | ECast(sub, _, _): unwrappedMut = sub;
							case ECall(TCTMethod(sub, "clone"), []): unwrappedMut = sub;
							case _: break;
						}
					}
					if (unwrappedMut != null) {
						switch (unwrappedMut.kind) {
							case EIndex({kind: EExt(REBorrowCall(_, _)) | ECall(TCTMethod(_, "borrow" | "borrow_mut"), []) | EExt(REDeref({kind: EExt(REBorrowCall(_, _)) | ECall(TCTMethod(_, "borrow" | "borrow_mut"), [])}))}, _):
								refTarget = unwrappedMut;
							case _:
						}
					}
				}
				var isMutBorrowIdx = false;
				if (isMut) {
					switch (refTarget.kind) {
						case EIndex({kind: EExt(REBorrowCall(bInner, false)), ty: bTy, span: bSp}, idxExpr):
							refTarget = CoreAst.mkExpr(EIndex(CoreAst.mkExpr(EExt(REBorrowCall(bInner, true)), bTy, bSp), idxExpr), refTarget.ty, refTarget.span);
							isMutBorrowIdx = true;
						case EIndex({kind: EExt(REBorrowCall(_, true))}, _):
							isMutBorrowIdx = true;
						case EIndex({kind: ECall(TCTMethod(bInner, "borrow"), []), ty: bTy, span: bSp}, idxExpr):
							refTarget = CoreAst.mkExpr(EIndex(CoreAst.mkExpr(ECall(TCTMethod(bInner, "borrow_mut"), []), bTy, bSp), idxExpr), refTarget.ty, refTarget.span);
							isMutBorrowIdx = true;
						case EIndex({kind: ECall(TCTMethod(_, "borrow_mut"), [])}, _):
							isMutBorrowIdx = true;
						case EIndex({kind: EExt(REDeref({kind: EExt(REBorrowCall(bInner, false)), ty: bt, span: bsp})), ty: bTy, span: bSp}, idxExpr):
							refTarget = CoreAst.mkExpr(EIndex(CoreAst.mkExpr(EExt(REDeref(CoreAst.mkExpr(EExt(REBorrowCall(bInner, true)), bt, bsp))), bTy, bSp), idxExpr), refTarget.ty, refTarget.span);
							isMutBorrowIdx = true;
						case EIndex({kind: EExt(REDeref({kind: EExt(REBorrowCall(_, true))}))}, _):
							isMutBorrowIdx = true;
						case EIndex({kind: EExt(REDeref({kind: ECall(TCTMethod(bInner, "borrow"), []), ty: bt, span: bsp})), ty: bTy, span: bSp}, idxExpr):
							refTarget = CoreAst.mkExpr(EIndex(CoreAst.mkExpr(EExt(REDeref(CoreAst.mkExpr(ECall(TCTMethod(bInner, "borrow_mut"), []), bt, bsp))), bTy, bSp), idxExpr), refTarget.ty, refTarget.span);
							isMutBorrowIdx = true;
						case EIndex({kind: EExt(REDeref({kind: ECall(TCTMethod(_, "borrow_mut"), [])}))}, _):
							isMutBorrowIdx = true;
						case _:
					}
				}
				if (!isMut) {
					switch (refTarget.kind) {
						case EIdent(staticName) if (ctx.lazyLockStatics.exists(staticName)):
							return "&*" + staticName;
						case _:
					}
				}
				var prevLV = ctx.inLValue;
				if (!isMut) {
					switch (refTarget.kind) {
						case EIndex(idxRecv, idxExpr):
							var irBase = idxRecv;
							while (irBase != null) {
								var nextIr = switch (irBase.kind) {
									case EField(inner, _): inner;
									case EExt(RERef(_, inner)): inner;
									case EExt(REDeref(inner)): inner;
									case _: null;
								};
								if (nextIr == null) break;
								irBase = nextIr;
							}
							var irRoot = irBase != null ? (switch (irBase.kind) { case EIdent(id): id; case _: null; }) : null;
							ctx.inLValue = false;
							var idxPrinted = printRootExpr(ctx, idxExpr);
							if (irRoot != null && idxPrinted.indexOf(irRoot + ".") >= 0 && idxPrinted.indexOf("(") >= 0) {
								ctx.inLValue = true;
								var recvPrinted = printExpr(ctx, idxRecv, PSReceiver, POPostfix, null);
								ctx.inLValue = prevLV;
								return "{ let __idx_hoist = " + idxPrinted + "; &" + recvPrinted + "[__idx_hoist] }";
							}
							ctx.inLValue = prevLV;
						case _:
					}
				}
				if (isMutBorrowIdx || (isDirectPlaceExpr(refTarget) && !hasBoxedSelfField(ctx, refTarget))) {
					ctx.inLValue = true;
				}
				var mutOptUnwrap = isMut ? extractOptionUnwrapPlace(ctx, unwrapSameTypeCast(refTarget)) : null;
				var refStr = if (mutOptUnwrap != null) {
					var placeStr = printLValueExpr(ctx, mutOptUnwrap.place);
					var ep = mutOptUnwrap.enumPrefix;
					var bn = mutOptUnwrap.bindName;
					"(match " + placeStr + ".as_mut() { " + ep + "Some(" + bn + ") => " + bn + ", " + ep + "None => unreachable!() })";
				} else {
					opStr + printExpr(ctx, refTarget, PSOperand, POUnary, null);
				};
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
					var pTyStr = switch (p.ty) {
						case TTyScalar(TSVoid | TSUnit): "String";
						case _: RustPrinterType.printType(p.ty);
					};
					pParts.push(prefix + p.name + ": " + pTyStr);
				}
				var sig = "move |" + pParts.join(", ") + "|";
				if (retType != null) {
					sig += " -> " + RustPrinterType.printType(retType);
				}
				var prevMoveRetTy = ctx.currentFnRetTy;
				ctx.currentFnRetTy = retType;
				var moveBodyStr = printInlineBlock(ctx, body);
				ctx.currentFnRetTy = prevMoveRetTy;
				sig + " " + moveBodyStr;
			case REBorrowClosure(params, retType, body):
				var pParts:Array<String> = [];
				for (p in params) {
					var prefix = p.isMutable ? "mut " : "";
					var pTyStr = switch (p.ty) {
						case TTyScalar(TSVoid | TSUnit): "String";
						case _: RustPrinterType.printType(p.ty);
					};
					pParts.push(prefix + p.name + ": " + pTyStr);
				}
				var sig = "|" + pParts.join(", ") + "|";
				if (retType != null) {
					sig += " -> " + RustPrinterType.printType(retType);
				}
				var prevBorrowRetTy = ctx.currentFnRetTy;
				ctx.currentFnRetTy = retType;
				var borrowBodyStr = printInlineBlock(ctx, body);
				ctx.currentFnRetTy = prevBorrowRetTy;
				sig + " " + borrowBodyStr;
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
				if (elems.length == 1) {
					switch (elems[0].kind) {
						case EBlockExpr(rawStmts, rawTail):
							var bStmts = rawTail == null ? rawStmts : rawStmts.concat([switch (rawTail.kind) {
								case EBlockExpr(ts, null): SBlock(ts, rawTail.span);
								case _: SExpr(rawTail, rawTail.span);
							}]);
							if (bStmts.length >= 2) {
							var lastSt = bStmts[bStmts.length - 1];
							var curSt:TStmt<RustStmtExt, RustExprExt, RustTyExt> = lastSt;
							while (switch (curSt) { case SBlock([_], _): true; case _: false; }) {
								switch (curSt) {
									case SBlock([inner], _): curSt = inner;
									case _:
								}
							}
							var whileSt:Null<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = switch (curSt) {
								case SWhile(_, _, _): curSt;
								case _: null;
							};
							if (whileSt != null) {
								switch (whileSt) {
									case SWhile(wCond, wBody, wSpan) if (wBody.length >= 1):
										var wLast = wBody[wBody.length - 1];
										while (switch (wLast) { case SBlock([_], _): true; case _: false; }) {
											switch (wLast) {
												case SBlock([inner], _): wLast = inner;
												case _:
											}
										}
										switch (wLast) {
											case SIf(ifCond, [SExpr(pushVal, pSpan)], null, ifSpan) | SIf(ifCond, [SBlock([SExpr(pushVal, pSpan)], _)], null, ifSpan):
												var pushCall = CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("__vec_comp"), null, pSpan), "push"), [pushVal]), CoreAst.unitType(), pSpan);
												var newWBody = wBody.slice(0, wBody.length - 1).concat([SIf(ifCond, [SExpr(pushCall, pSpan)], null, ifSpan)]);
												var newStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [
													SLocal("__vec_comp", null, TMVar, CoreAst.mkExpr(EExt(REVecMacro([])), null, wSpan), wSpan)
												].concat(bStmts.slice(0, bStmts.length - 1)).concat([SWhile(wCond, newWBody, wSpan)]);
												return printBlockExpr(ctx, newStmts, CoreAst.mkExpr(EIdent("__vec_comp"), null, wSpan));
											case SExpr(pushVal, pSpan) if (pushVal.ty != null && switch (pushVal.ty) { case TTyScalar(TSUnit): false; case _: true; }):
												var pushCall = CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("__vec_comp"), null, pSpan), "push"), [pushVal]), CoreAst.unitType(), pSpan);
												var newWBody = wBody.slice(0, wBody.length - 1).concat([SExpr(pushCall, pSpan)]);
												var newStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [
													SLocal("__vec_comp", null, TMVar, CoreAst.mkExpr(EExt(REVecMacro([])), null, wSpan), wSpan)
												].concat(bStmts.slice(0, bStmts.length - 1)).concat([SWhile(wCond, newWBody, wSpan)]);
												return printBlockExpr(ctx, newStmts, CoreAst.mkExpr(EIdent("__vec_comp"), null, wSpan));
											case _:
										}
									case _:
								}
							}
							}
						case _:
					}
				}
				var parts:Array<String> = [];
				var rawParts:Array<String> = [for (e in elems) printRootExpr(ctx, e)];
				for (ei in 0...elems.length) {
					var el = elems[ei];
					if (ei + 1 < elems.length) {
						var laterJoined = rawParts.slice(ei + 1).join(" ");
						var clonedEl:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = switch (el.kind) {
							case EExt(REStructLit(sn, sFields, sSpread)):
								var changed = false;
								var newFields:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
								for (sf in sFields) {
									var fv = sf.value;
									switch (fv.kind) {
										case EIdent(id) if (!isKnownCopyScalar(fv.ty)):
											if (containsIdentWord(laterJoined, id)) {
												fv = CoreAst.mkExpr(EExt(REClone(fv)), fv.ty, fv.span);
												changed = true;
											}
										case _:
									}
									newFields.push({name: sf.name, value: fv});
								}
								changed ? CoreAst.mkExpr(EExt(REStructLit(sn, newFields, sSpread)), el.ty, el.span) : null;
							case _: null;
						};
						parts.push(clonedEl != null ? printRootExpr(ctx, clonedEl) : rawParts[ei]);
					} else {
						parts.push(rawParts[ei]);
					}
				}
				if (parts.length >= 2) {
					var needsSeqHoist = false;
					for (pName in ctx.borrowedMutParams.keys()) {
						var hits = 0;
						for (ps in parts) {
							if (ps.indexOf("(") >= 0 && containsIdentWord(ps, pName)) {
								hits = hits + 1;
							}
						}
						if (hits >= 2) {
							needsSeqHoist = true;
							break;
						}
					}
					if (needsSeqHoist) {
						var hStmts:Array<String> = [];
						var hNames:Array<String> = [];
						for (pi in 0...parts.length) {
							var vn = "__vec_el_" + pi;
							hStmts.push("let " + vn + " = " + parts[pi] + ";");
							hNames.push(vn);
						}
						return "{ " + hStmts.join(" ") + " vec![" + hNames.join(", ") + "] }";
					}
				}
				var vecHoists = hoistConflictingRefCellArgs(parts);
				if (vecHoists.hoists.length > 0) {
					"{ " + vecHoists.hoists.join(" ") + " vec![" + vecHoists.args.join(", ") + "] }";
				} else {
					"vec![" + parts.join(", ") + "]";
				}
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
				var capStr = capIsLit ? printRootExpr(ctx, cap) : "usize::try_from(" + printRootExpr(ctx, cap) + ").unwrap_or(0)";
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
						case TTyNamed(_, rn, _) if (rn == "HashMap" || rn == "HashSet" || rn == "Map" || rn == "BoringOrderedMap" || StringTools.endsWith(rn, "::HashMap") || StringTools.endsWith(rn, "::HashSet") || StringTools.endsWith(rn, "::BoringOrderedMap")): true;
						case TTyExt(RTRef(_, _, TTyNullable(_) | TTyArray(_, _))): true;
						case TTyExt(RTRef(_, _, TTyNamed(_, rn, _))) if (rn == "HashMap" || rn == "HashSet" || rn == "Map" || rn == "BoringOrderedMap" || StringTools.endsWith(rn, "::HashMap") || StringTools.endsWith(rn, "::HashSet") || StringTools.endsWith(rn, "::BoringOrderedMap")): true;
						case _: false;
					};
					if (needsDebug) {
						parts.push(printBoringFmt(a.ty, printRootExpr(ctx, a)));
					} else {
						var fmtArgStr = switch (a.kind) {
							case ECall(TCTMethod(r, "to_string"), []) if (switch (r.kind) { case ELit(TLString(_)): true; case _: false; }):
								printRootExpr(ctx, r);
							case ECall(TCTMethod(r, "to_string"), []) if (r.ty != null && switch (r.ty) {
								case TTyScalar(TSString | TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64 | TSBool | TSChar): true;
								case TTyFloat(_, _): true;
								case TTyNamed(_, rn, []) if (ctx.displayTypes.exists(rn) || rn == "str" || rn == "String" || rn == "i8" || rn == "i16" || rn == "i32" || rn == "i64" || rn == "i128" || rn == "isize" || rn == "u8" || rn == "u16" || rn == "u32" || rn == "u64" || rn == "u128" || rn == "usize" || rn == "f32" || rn == "f64" || rn == "bool" || rn == "char"): true;
								case TTyExt(RTRef(_, _, TTyScalar(TSString | TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64 | TSBool | TSChar))): true;
								case TTyExt(RTRef(_, _, TTyFloat(_, _))): true;
								case TTyExt(RTRef(_, _, TTyNamed(_, rn, []))) if (ctx.displayTypes.exists(rn) || rn == "str" || rn == "String" || rn == "i8" || rn == "i16" || rn == "i32" || rn == "i64" || rn == "i128" || rn == "isize" || rn == "u8" || rn == "u16" || rn == "u32" || rn == "u64" || rn == "u128" || rn == "usize" || rn == "f32" || rn == "f64" || rn == "bool" || rn == "char"): true;
								case _: false;
							}):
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
				if (targetArgs.length >= 6) {
					var capEst = 0;
					for (a in targetArgs) {
						var unwrappedArg = switch (a.kind) {
							case ECall(TCTMethod(r, "to_string"), []): r;
							case EExt(REClone(inner)) | EExt(RERef(_, inner)): inner;
							case _: a;
						};
						switch (unwrappedArg.kind) {
							case ELit(TLString(sv)): capEst += sv.length;
							case _:
								var isSmallScalar = unwrappedArg.ty != null && switch (unwrappedArg.ty) {
									case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64 | TSBool | TSChar): true;
									case TTyNamed(_, rn, []) if (rn == "i8" || rn == "i16" || rn == "i32" || rn == "i64" || rn == "isize" || rn == "u8" || rn == "u16" || rn == "u32" || rn == "u64" || rn == "usize" || rn == "bool" || rn == "char"): true;
									case _: false;
								};
								var isFloat = unwrappedArg.ty != null && switch (unwrappedArg.ty) {
									case TTyFloat(_, _): true;
									case TTyNamed(_, rn, []) if (rn == "f32" || rn == "f64"): true;
									case _: false;
								};
								capEst += isSmallScalar ? 6 : (isFloat ? 8 : 12);
						}
					}
					if (capEst < 8) capEst = 8;
					if (capEst > 256) capEst = 256;
					"{ use std::fmt::Write as _; let mut __s = String::with_capacity(" + Std.string(capEst) + "); let _ = write!(&mut __s, " + parts.join(", ") + "); __s }";
				} else {
					"format!(" + parts.join(", ") + ")";
				}
			case REMatchArm(subject, arms):
				var isBorrowTagOnly = isTagOnlyMatchArms(arms);
				var borrowOptSubj:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = switch (subject.kind) {
					case EExt(REClone(ci)) if (isDirectPlaceExpr(ci) && !hasBoxedSelfField(ctx, ci) && (isBorrowTagOnly || (!isCopyScalarOrOptTy(subject.ty) && canBorrowOptionMatchArms(arms)))): ci;
					case EIdent(id) if ((ctx.borrowedImmutParams.exists(id) || (subject.ty != null && switch (subject.ty) { case TTyNullable(_): true; case _: false; })) && !isCopyScalarOrOptTy(subject.ty) && canBorrowOptionMatchArms(arms)): subject;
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
					var optAdded:Array<String> = [];
					switch (arm.pat) {
						case PEnum("Option" | "", "Some", [PBind(ob, _)]):
							if (!ctx.unwrappedOptLocals.exists(ob)) {
								ctx.unwrappedOptLocals.set(ob, true);
								optAdded.push(ob);
							}
						case _:
					}
					var guardStr = arm.guard == null ? "" : " if " + printCondExpr(ctx, arm.guard);
					var valStr = printRootExpr(ctx, arm.value);
					for (ob in optAdded) ctx.unwrappedOptLocals.remove(ob);
					restoreBorrowedParams(ctx, saved);
					parts.push(patStr + guardStr + " => " + valStr);
				}
				var subjOptUnwrapped = switch (subject.kind) {
					case EIdent(id) if (ctx.unwrappedOptLocals.exists(id) || ctx.narrowedOptionNames.exists(id)): true;
					case EExt(REClone({kind: EIdent(id)})) if (ctx.unwrappedOptLocals.exists(id) || ctx.narrowedOptionNames.exists(id)): true;
					case _: false;
				};
				if (arms.length == 2 && (switch (arms[0].pat) { case PEnum("Option", "Some", [PBind("__opt_val", _)]): true; case _: false; })) {
					var innerIf = switch (subject.kind) {
						case EExt(REClone(ci)): ci;
						case _: subject;
					};
					switch (innerIf.kind) {
						case EExt(REIfExpr(_, te, ee)) if (te.ty != null && (switch (te.ty) { case TTyScalar(TSString): true; case _: false; }) && ee != null && ee.ty != null && (switch (ee.ty) { case TTyNullable(TTyScalar(TSString)): true; case _: false; })):
							return printRootExpr(ctx, innerIf);
						case _:
					}
				}
				if (subjOptUnwrapped && arms.length == 2) {
					var isOptTag = switch ([arms[0].pat, arms[1].pat]) {
						case [PEnum("Option", "None", []), PEnum("Option", "Some", _)]: true;
						case _: false;
					};
					if (isOptTag) {
						return printRootExpr(ctx, arms[0].value);
					}
				}
				if (!hasWildArm && hasIntLitArm) {
					parts.push("_ => unreachable!()");
				}
				subjStr = coerceStringMatchSubject(subject, subjStr, [for (arm in arms) arm.pat]);
				"match " + subjStr + " { " + parts.join(", ") + " }";
			case REIfExpr(cond, thenExpr, elseExpr):
				printIfExpr(ctx, cond, thenExpr, elseExpr);
			case REStructLit(typeName, fields, spread):
				if (typeName == "Option::Some" && fields.length == 1 && spread == null) {
					return "Option::Some(" + printRootExpr(ctx, fields[0].value) + ")";
				}
				var fieldStrs:Array<String> = [for (f in fields) printRootExpr(ctx, f.value)];
				for (bfi in 0...fieldStrs.length) {
					var bfs = fieldStrs[bfi];
					if (bfs.indexOf("self.") >= 0 && bfs.indexOf(".borrow_mut()") >= 0 && !StringTools.startsWith(StringTools.trim(bfs), "{")) {
						var laterUsesSelf = false;
						for (lfj in (bfi + 1)...fieldStrs.length) {
							if (fieldStrs[lfj].indexOf("self.") >= 0) {
								laterUsesSelf = true;
								break;
							}
						}
						if (laterUsesSelf) {
							fieldStrs[bfi] = "{ let __borrow_tmp = " + bfs + "; __borrow_tmp }";
						}
					}
				}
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
									var laterNoBorrow = StringTools.replace(StringTools.replace(laterStr, "&(" + id + ")", ""), "&mut (" + id + ")", "");
									var hasBareMove = !shadowedArmMove && (laterNoBorrow == id
										|| laterNoBorrow.indexOf("=> " + id + " ") >= 0
										|| laterNoBorrow.indexOf("=> " + id + "}") >= 0
										|| laterNoBorrow.indexOf("=> " + id + ",") >= 0
										|| laterNoBorrow.indexOf("(" + id + ")") >= 0
										|| laterNoBorrow.indexOf("(" + id + ",") >= 0
										|| laterNoBorrow.indexOf(", " + id + ")") >= 0
										|| laterNoBorrow.indexOf(", " + id + ",") >= 0
										|| laterNoBorrow.indexOf("= " + id + ";") >= 0
										|| laterNoBorrow.indexOf(": " + id + " ") >= 0
										|| laterNoBorrow.indexOf(": " + id + ",") >= 0
										|| laterNoBorrow.indexOf(": " + id + "}") >= 0);
									var hasEarlierConflict = false;
									var fk = 0;
									while (fk < fj && !hasEarlierConflict) {
										if (fk != fi) {
											var earlierStr = fieldStrs[fk];
											for (eid in collectSimpleIdents(fields[fk].value)) {
												var laterNoEBorrow = StringTools.replace(StringTools.replace(laterStr, "&(" + eid + ")", ""), "&mut (" + eid + ")", "");
												if (earlierStr.indexOf(eid + ".clone()") >= 0 && (laterNoEBorrow.indexOf("Box::new(" + eid + ")") >= 0 || laterNoEBorrow.indexOf("(" + eid + ")") >= 0)) {
													hasEarlierConflict = true;
													break;
												}
											}
										}
										fk = fk + 1;
									}
									if (laterKindSafe && onlyBorrowed && !hasBareMove && !hasEarlierConflict) {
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
								if (wasClonedIdent && !ctx.inFunctionBody) {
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
					}) || StringTools.startsWith(vStr, "Box::new(") || StringTools.startsWith(vStr, "std::boxed::Box::new(") || StringTools.endsWith(vStr, ".map(Box::new)") || StringTools.endsWith(vStr, "Some(Box::new(__v)), None => None }");
					if (isBoxedSelfField(ctx, typeName, f.name)) {
						if (!alreadyBoxed) {
							var bKey = (typeName == "Self" ? ctx.currentStructName : typeName) + "." + f.name;
							var isOpt = !ctx.boxedFieldNullable.exists(bKey) || ctx.boxedFieldNullable.get(bKey);
							vStr = isOpt ? ("match " + vStr + " { Some(__v) => Some(Box::new(__v)), None => None }") : ("Box::new(" + vStr + ")");
						}
					} else if (ctx.enumBoxedFields.exists(typeName) && alreadyBoxed) {
						var eNullMap = ctx.enumBoxedFieldNullable.exists(typeName) ? ctx.enumBoxedFieldNullable.get(typeName) : null;
						var escF = RustImports.escapeFieldName(f.name);
						var isOpt = eNullMap != null && ((eNullMap.exists(f.name) && eNullMap.get(f.name)) || (eNullMap.exists(escF) && eNullMap.get(escF)));
						if (isOpt) {
							switch (f.value.kind) {
								case EExt(REBoxNew(inner)):
									var innerId = switch (inner.kind) {
										case EIdent(id): id;
										case EExt(REClone({kind: EIdent(id)})): id;
										case _: null;
									};
									var innerIsOpt = (inner.ty != null && switch (inner.ty) { case TTyNullable(_): true; case _: false; })
										|| (innerId != null && ctx.optLocals.exists(innerId) && !ctx.narrowedOptionNames.exists(innerId));
									var innerStr = printRootExpr(ctx, inner);
									if (!innerIsOpt && innerStr != "None" && innerStr != "None.clone()" && !StringTools.startsWith(innerStr, "Some(")) {
										vStr = "std::boxed::Box::new(Some(" + innerStr + "))";
									}
								case _:
							}
						}
					} else if (ctx.enumBoxedFields.exists(typeName) && !alreadyBoxed) {
						var ebm = ctx.enumBoxedFields.get(typeName);
						var escF = RustImports.escapeFieldName(f.name);
						if (ebm.exists(f.name) || ebm.exists(escF)) {
							var eNullMap = ctx.enumBoxedFieldNullable.exists(typeName) ? ctx.enumBoxedFieldNullable.get(typeName) : null;
							var isOpt = eNullMap != null && ((eNullMap.exists(f.name) && eNullMap.get(f.name)) || (eNullMap.exists(escF) && eNullMap.get(escF)));
							vStr = isOpt ? ("match " + vStr + " { Some(__v) => Some(Box::new(__v)), None => None }") : ("Box::new(" + vStr + ")");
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
								var trimmedV = StringTools.trim(vStr);
								if ((valIdent == null || (!ctx.narrowedOptionNames.exists(valIdent) && !ctx.unwrappedOptLocals.exists(valIdent)))
									&& !ctx.narrowedOptionNames.exists(trimmedV) && !ctx.unwrappedOptLocals.exists(trimmedV)) {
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
				var effStructName = typeName == "Self" ? ctx.currentStructName : typeName;
				if (spread == null && ctx.structFieldTypes.exists(effStructName)) {
					var sfMap = ctx.structFieldTypes.get(effStructName);
					var presentFields = new Map<String, Bool>();
					for (f in fields) {
						presentFields.set(f.name, true);
						presentFields.set(RustImports.escapeFieldName(f.name), true);
					}
					for (declField in sfMap.keys()) {
						var escDecl = RustImports.escapeFieldName(declField);
						if (!presentFields.exists(declField) && !presentFields.exists(escDecl)) {
							var declFTy = sfMap.get(declField);
							var defaultExpr:Null<String> = switch (declFTy) {
								case TTyNullable(_): "None";
								case TTyExt(RTRcRefCell(TTyNullable(_))): "std::rc::Rc::new(std::cell::RefCell::new(None))";
								case TTyScalar(TSBool): "false";
								case TTyScalar(TSInt32 | TSInt64 | TSInt8 | TSInt16 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): "0";
								case TTyScalar(TSString): "String::new()";
								case TTyFloat(_, _): "0.0";
								case TTyArray(_, false) | TTyScalar(TSBytes): "vec![]";
								case TTyArray(_, true): "std::sync::Arc::from([])";
								case TTyNamed(_, n, []) if (ctx.defaultTypes.exists(n)): "Default::default()";
								case _: null;
							};
							if (defaultExpr != null) {
								parts.push(escDecl + ": " + defaultExpr);
								presentFields.set(declField, true);
								presentFields.set(escDecl, true);
							}
						}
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
							| "str_utf16_len" | "str_char_at" | "str_char_at_view" | "str_char_code_at" | "str_char_code_at_opt" | "str_substring" | "str_substring_view" | "str_substr" | "str_substr_from" | "str_split"
							| "str_last_index_of" | "str_last_index_of_from": true;
						case _: false;
					};
				var isStrRtSecond = segments.length == 3
					&& segments[0] == "crate"
					&& segments[1] == "boring_rt"
					&& (segments[2] == "str_last_index_of" || segments[2] == "str_last_index_of_from");
				var isRcStrFrom = args.length == 1 && (function():Bool {
					var joined = segments.join("::");
					return joined == "std::rc::Rc::<str>::from"
						|| joined == "std::sync::Arc::<str>::from"
						|| joined == "Rc::<str>::from"
						|| joined == "Arc::<str>::from";
				})();
				if (isRcStrFrom) {
					var a0 = args[0];
					switch (a0.kind) {
						case ECall(TCTMethod(lit = {kind: ELit(TLString(_))}, "to_string"), []):
							return segments.join("::") + "(" + printExpr(ctx, lit, PSOperand, POAssign, null) + ")";
						case EExt(REClone(inner)) if (isDirectPlaceExpr(inner) && !hasBoxedSelfField(ctx, inner) && inner.ty != null && switch (inner.ty) {
							case TTyScalar(TSString): true;
							case TTyNamed(_, nm, []): nm == "String" || nm == "std::string::String";
							case _: false;
						}):
							return segments.join("::") + "(" + printExpr(ctx, inner, PSOperand, POPostfix, null) + ".as_str())";
						case ECall(TCTMethod(inner, "clone"), []) if (isDirectPlaceExpr(inner) && !hasBoxedSelfField(ctx, inner) && inner.ty != null && switch (inner.ty) {
							case TTyScalar(TSString): true;
							case TTyNamed(_, nm, []): nm == "String" || nm == "std::string::String";
							case _: false;
						}):
							return segments.join("::") + "(" + printExpr(ctx, inner, PSOperand, POPostfix, null) + ".as_str())";
						case _:
					}
				}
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
								case EIdent(staticName) if (ctx.lazyLockStatics.exists(staticName)):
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
				if (segments.length == 4 && segments[0] == "std" && segments[1] == "sync" && segments[2] == "Arc" && segments[3] == "from" && parts.length == 1 && StringTools.startsWith(parts[0], "vec![")) {
					if (StringTools.endsWith(parts[0], "]")) {
						parts[0] = "[" + parts[0].substr(5, parts[0].length - 6) + "]";
					} else if (StringTools.endsWith(parts[0], "].as_slice()")) {
						parts[0] = "[" + parts[0].substr(5, parts[0].length - 17) + "]";
					}
				}
				if (segments.length == 3 && segments[0] == "crate" && segments[1] == "boring_rt" && (segments[2] == "str_substring" || segments[2] == "str_substring_view") && parts.length == 2) {
					parts.push("i32::MAX");
				}
				if (segments.length == 3 && segments[0] == "crate" && segments[1] == "boring_rt" && segments[2] == "array_slice" && args.length == 3) {
					var sliceArg0IsOpt = args[0].ty != null && switch (args[0].ty) {
						case TTyNullable(_): true;
						case TTyExt(RTRef(_, _, TTyNullable(_))): true;
						case _: false;
					};
					if (sliceArg0IsOpt && StringTools.startsWith(parts[0], "&")) {
						var base = parts[0].substr(1);
						return "match (" + base + ").as_ref() { Option::Some(__v) => crate::boring_rt::array_slice(__v, " + parts[1] + ", " + parts[2] + "), Option::None => Vec::new() }";
					}
				}
				if (segments.length == 3 && segments[0] == "crate" && segments[1] == "boring_rt" && segments[2] == "array_splice" && args.length == 3) {
					var spliceInnerTy = switch (args[0].kind) {
						case EExt(RERef(_, inner)): inner.ty;
						case _: args[0].ty;
					};
					var spliceArg0IsOpt = (args[0].ty != null && switch (args[0].ty) {
						case TTyNullable(_): true;
						case TTyExt(RTRef(_, _, TTyNullable(_))): true;
						case _: false;
					}) || (spliceInnerTy != null && switch (spliceInnerTy) {
						case TTyNullable(_): true;
						case TTyExt(RTRef(_, _, TTyNullable(_))): true;
						case _: false;
					});
					if (spliceArg0IsOpt && StringTools.startsWith(parts[0], "&mut ")) {
						var base = parts[0].substr(5);
						return "match (" + base + ").as_mut() { Option::Some(__v) => crate::boring_rt::array_splice(__v, " + parts[1] + ", " + parts[2] + "), Option::None => Vec::new() }";
					}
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
				isolateGuardArgs(parts);
				segments.join("::") + "(" + parts.join(", ") + ")";
			case REUnsafe(body):
				"unsafe " + printInlineBlock(ctx, body);
			case REBoxNew(inner):
				var effInner = switch (inner.kind) {
					case ECall(TCTFreeFunc("Some", _), [arg]):
						var argId = switch (arg.kind) {
							case EIdent(id): id;
							case EExt(REClone({kind: EIdent(id)})): id;
							case _: null;
						};
						var argIsNarrowed = argId != null && ctx.narrowedOptionNames.exists(argId);
						if (!argIsNarrowed && ((arg.ty != null && switch (arg.ty) { case TTyNullable(_): true; case _: false; })
							|| (argId != null && ctx.optLocals.exists(argId)))) arg else inner;
					case _: inner;
				};
				"std::boxed::Box::new(" + printRootExpr(ctx, effInner) + ")";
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
					case EIdent(id) if (ctx.borrowedImmutParams.exists(id) || (subject.ty != null && switch (subject.ty) { case TTyNullable(_): true; case _: false; })): subject;
					case _: null;
				};
				if (borrowOptStructSubj != null && arms.length >= 1 && !isCopyScalarOrOptTy(subject.ty)) {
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
							case EIdent(id) if (ctx.borrowedImmutParams.exists(id) && !(subject.ty != null && switch (subject.ty) { case TTyNullable(_): true; case _: false; })): id;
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
				if (isUnitMatch && ctx.inReturnValue && ctx.currentFnRetTy != null && !(switch (ctx.currentFnRetTy) { case TTyScalar(TSVoid | TSUnit): true; case _: false; })) {
					isUnitMatch = false;
				}
				var subjIsRefTy = subject.ty != null && switch (subject.ty) {
					case TTyExt(RTRef(_, _, _)): true;
					case _: false;
				};
				var prelimIsOwnedSubj = switch (subject.kind) {
					case ECall(_, _) | EBlockExpr(_, _) | ELit(_): true;
					case EExt(REPathCall(_, _) | REStructLit(_, _, _) | REVecMacro(_) | REFormatMacro(_, _) | REStructEnumMatch(_, _) | REMatchArm(_, _) | REStaticMutexGet(_)): true;
					case EIdent(id) if ((StringTools.startsWith(id, "_boring_subj_") || StringTools.startsWith(id, "_boring_res_")) && !ctx.borrowedImmutParams.exists(id) && !ctx.refLocals.exists(id) && !subjIsRefTy): true;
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
				var borrowStructEnumPlace:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = null;
				var borrowStructEnumNested:Null<String> = null;
				var subjIsImmutRefTy = subject.ty != null && switch (subject.ty) {
					case TTyExt(RTRef(false, _, _)): true;
					case _: false;
				};
				if ((!subjIsRefTy || subjIsImmutRefTy) && !prelimIsGenericResult) {
					var candPlace:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = switch (subject.kind) {
						case EExt(REClone(ci)) if (isDirectPlaceExpr(ci) && !hasBoxedSelfField(ctx, ci)): ci;
						case _ if (!prelimIsOwnedSubj && isDirectPlaceExpr(subject) && !hasBoxedSelfField(ctx, subject)): subject;
						case _: null;
					};
					if (candPlace == null && !prelimIsOwnedSubj) {
						var nestedProj = tryBorrowStructEnumProjExpr(ctx, subject, "", true);
						if (nestedProj != null && arms.length > 0) {
							var allNestedOk = true;
							for (arm in arms) {
								if (arm.isWildcard || arm.fields.length == 0) continue;
								if (arm.enumName == "Option" || arm.enumName == "Result" || arm.enumName == "") {
									allNestedOk = false;
									break;
								}
							}
							if (allNestedOk) {
								borrowStructEnumNested = nestedProj;
							}
						}
					}
					if (candPlace != null) {
						var candIdent = switch (candPlace.kind) { case EIdent(id): id; case _: ""; };
						var unwrappedSubjTy = subject.ty;
						while (unwrappedSubjTy != null) {
							switch (unwrappedSubjTy) {
								case TTyExt(RTRef(_, _, inner)): unwrappedSubjTy = inner;
								case _: break;
							}
						}
						var candIsOpt = candIdent == "" || (!ctx.narrowedOptionNames.exists(candIdent) && !ctx.unwrappedOptLocals.exists(candIdent))
							? (unwrappedSubjTy != null && switch (unwrappedSubjTy) { case TTyNullable(_): true; case _: false; })
							: false;
						var candIsCharOrStr = candIdent != "" && (ctx.i32CharCodeLocals.exists(candIdent) || ctx.borrowedStrParams.exists(candIdent));
						if (!candIsOpt && !candIsCharOrStr && arms.length > 0) {
							var allArmsOk = true;
							var hasNonWildStructBind = false;
							for (arm in arms) {
								if (arm.isWildcard || arm.fields.length == 0) continue;
								if (arm.enumName == "Option" || arm.enumName == "Result" || arm.enumName == "") {
									allArmsOk = false;
									break;
								}
								for (f in arm.fields) {
									if (f.name != ".." && f.bind != "_") {
										hasNonWildStructBind = true;
									}
								}
							}
							if (allArmsOk && hasNonWildStructBind) {
								borrowStructEnumPlace = candPlace;
							}
						}
					}
				}
				var nonWildExhaustive = false;
				if (arms.length > 1) {
					var nwEnum = "";
					var nwSeen = new Map<String, Bool>();
					var nwCount = 0;
					var nwCanCheck = true;
					var nwHasWild = false;
					for (arm in arms) {
						if (arm.isWildcard) {
							nwHasWild = true;
							continue;
						}
						if (arm.enumName == "" || arm.variantName == "") {
							nwCanCheck = false;
							break;
						}
						if (nwEnum == "") nwEnum = arm.enumName;
						else if (nwEnum != arm.enumName) {
							nwCanCheck = false;
							break;
						}
						if (!nwSeen.exists(arm.variantName)) {
							nwSeen.set(arm.variantName, true);
							nwCount = nwCount + 1;
						}
					}
					if (nwCanCheck && nwHasWild && nwEnum != "") {
						var nwTotal = ctx.enumVariantCounts.get(nwEnum);
						if (nwTotal != null && nwCount >= nwTotal) {
							nonWildExhaustive = true;
						}
					}
				}
				for (arm in arms) {
					if (arm.isWildcard && nonWildExhaustive) {
						var isDefaultArm = switch (arm.value.kind) {
							case EExt(REPathCall(["Default", "default"], [])): true;
							case _: false;
						};
						if (isDefaultArm) continue;
					}
					var unboxStmts:Array<String> = [];
					var addedArmBorrowed:Array<String> = [];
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
									var needMut = !subjIsRef && exprMutatesIdent(arm.value, f.bind, ctx.mutSelfMethods);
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
								var isBoxedField = bm != null && (bm.exists(f.name) || bm.exists(escName));
								if ((borrowStructEnumPlace != null || borrowStructEnumNested != null) && f.bind != "_") {
									var needMutBind = exprMutatesIdent(arm.value, f.bind, ctx.mutSelfMethods);
									var mutPrefix = needMutBind ? "mut " : "";
									var ftmBorrow = ctx.enumFieldTypes.exists(boxKey) ? ctx.enumFieldTypes.get(boxKey) : null;
									var fTyBorrow = ftmBorrow != null ? (ftmBorrow.exists(f.name) ? ftmBorrow.get(f.name) : (ftmBorrow.exists(escName) ? ftmBorrow.get(escName) : null)) : null;
									var canBorrowBind = !needMutBind
										&& (isBoxedField || (fTyBorrow != null && isKnownNonCopyType(fTyBorrow)))
										&& exprOnlyUsesIdentByImmutRef(arm.value, f.bind);
									if (canBorrowBind) {
										if (isBoxedField) {
											unboxStmts.push("let " + escBind + " = &**" + escBind + ";");
										}
										for (bn in [f.bind, escBind]) {
											if (!ctx.borrowedImmutParams.exists(bn)) {
												addedArmBorrowed.push(bn);
												ctx.borrowedImmutParams.set(bn, true);
											}
										}
									} else if (isBoxedField) {
										unboxStmts.push("let " + mutPrefix + escBind + " = (**" + escBind + ").clone();");
									} else if (fTyBorrow != null && isKnownCopyType(fTyBorrow)) {
										unboxStmts.push("let " + mutPrefix + escBind + " = *" + escBind + ";");
									} else {
										unboxStmts.push("let " + mutPrefix + escBind + " = " + escBind + ".clone();");
									}
								} else if (isBoxedField && f.bind != "_") {
									if (subjIsTrueRef && !prelimIsGenericResult) {
										var canBorrowBoxed = !exprMutatesIdent(arm.value, f.bind, ctx.mutSelfMethods)
											&& exprOnlyUsesIdentByImmutRef(arm.value, f.bind);
										if (canBorrowBoxed) {
											unboxStmts.push("let " + escBind + " = &**" + escBind + ";");
											for (bn in [f.bind, escBind]) {
												if (!ctx.borrowedImmutParams.exists(bn)) {
													addedArmBorrowed.push(bn);
													ctx.borrowedImmutParams.set(bn, true);
												}
											}
										} else {
											unboxStmts.push("let " + escBind + " = (**" + escBind + ").clone();");
										}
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
					var addedArmNarrowed:Array<String> = [];
					if (!arm.isWildcard && arm.enumName == "Option" && arm.variantName == "Some") {
						var someBinds:Array<String> = [];
						for (f in arm.fields) {
							if (f.name != ".." && f.bind != "_") {
								someBinds.push(f.bind);
								someBinds.push(RustImports.escapeFieldName(f.bind));
							}
						}
						addedArmNarrowed = pushNarrowedOptions(ctx, someBinds);
					}
					var savedArmNonNull:Array<{name:String, existed:Bool, prev:Bool}> = [];
					if (!arm.isWildcard && arm.enumName != "" && arm.variantName != "") {
						var fKey = arm.enumName + "::" + arm.variantName;
						var ftm = ctx.enumFieldTypes.exists(fKey) ? ctx.enumFieldTypes.get(fKey) : null;
						if (ftm != null) {
							for (f in arm.fields) {
								if (f.name == ".." || f.bind == "_") continue;
								var escName = RustImports.escapeFieldName(f.name);
								var fTy = ftm.exists(f.name) ? ftm.get(f.name) : (ftm.exists(escName) ? ftm.get(escName) : null);
								if (fTy != null && (switch (fTy) { case TTyArray(_, _): true; case TTyNamed(_, "Vec", _): true; case _: false; })) {
									for (bn in [f.bind, RustImports.escapeFieldName(f.bind)]) {
										var existed = ctx.nonNullLocals.exists(bn);
										savedArmNonNull.push({name: bn, existed: existed, prev: existed ? ctx.nonNullLocals.get(bn) : false});
										ctx.nonNullLocals.set(bn, true);
									}
								}
							}
						}
					}
					var prevUnitMatchArm = ctx.inUnitMatchArm;
					ctx.inUnitMatchArm = isUnitMatch;
					var armValStr = if (isUnitMatch) {
						switch (arm.value.kind) {
							case EBlockExpr(bStmts, bTail):
								printBlockExpr(ctx, bStmts, bTail, CoreAst.unitType());
							case _:
								printRootExpr(ctx, arm.value);
						}
					} else {
						switch (arm.value.kind) {
							case EBlockExpr(bStmts, bTail) if (arm.value.ty != null && switch (arm.value.ty) { case TTyScalar(TSVoid | TSUnit): true; case _: false; }):
								printBlockExpr(ctx, bStmts, bTail, null);
							case _:
								printRootExpr(ctx, arm.value);
						}
					};
					ctx.inUnitMatchArm = prevUnitMatchArm;
					if (!isUnitMatch && (exprTy == null || !(switch (exprTy) { case TTyExt(RTRef(_, _, _)): true; case _: false; }))) {
						switch (arm.value.kind) {
							case EIdent(id) if ((ctx.borrowedImmutParams.exists(id) || ctx.refLocals.exists(id)) && !StringTools.endsWith(armValStr, ".clone()")):
								armValStr = armValStr + ".clone()";
							case _:
						}
					}
					for (ne in savedArmNonNull) {
						if (ne.existed) ctx.nonNullLocals.set(ne.name, ne.prev);
						else ctx.nonNullLocals.remove(ne.name);
					}
					if (addedArmNarrowed.length > 0) {
						popNarrowedOptions(ctx, addedArmNarrowed);
					}
					for (bn in addedArmBorrowed) {
						ctx.borrowedImmutParams.remove(bn);
					}
					if (isUnitMatch) {
						var armIsResult = arm.value.ty != null && switch (arm.value.ty) { case TTyResult(_, _): true; case _: false; };
						var stripped = StringTools.trim(armValStr);
						if (StringTools.startsWith(stripped, "{") && StringTools.endsWith(stripped, "}")) {
							var inner = StringTools.trim(stripped.substr(1, stripped.length - 2));
							if (inner == "None" || inner == "Option::None") {
								armValStr = "{}";
							} else if (inner.length > 0 && !StringTools.endsWith(inner, ";")) {
								armValStr = armIsResult ? ("{ let _ = " + inner + "; }") : ("{ " + inner + "; }");
							}
						} else if (stripped == "None" || stripped == "Option::None") {
							armValStr = "{}";
						} else if (stripped.length > 0 && !StringTools.endsWith(stripped, ";") && !StringTools.endsWith(stripped, "}")) {
							armValStr = armIsResult ? ("{ let _ = " + stripped + "; }") : ("{ " + stripped + "; }");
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
					if (!isUnitMatch && exprTy != null && (switch (exprTy) { case TTyNullable(_): true; case _: false; })) {
						var armTyIsOpt = arm.value.ty != null && (switch (arm.value.ty) { case TTyNullable(_): true; case _: false; });
						var armTrimmed = StringTools.trim(armValStr);
						if (!armTyIsOpt && armTrimmed != "None" && armTrimmed != "Option::None"
							&& armTrimmed != "None.clone()"
							&& !StringTools.startsWith(armTrimmed, "Some(")
							&& !StringTools.startsWith(armTrimmed, "Option::Some(")
							&& armTrimmed.indexOf("return ") < 0
							&& armTrimmed.indexOf("unreachable!(") < 0
							&& armTrimmed.indexOf("panic!(") < 0
							&& !StringTools.endsWith(armTrimmed, "}")) {
							armValStr = "Some(" + armValStr + ")";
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
				var isExhaustiveEnumMatch = false;
				if (!hasWildcard && arms.length > 0) {
					var mEnumName = "";
					var seenVars = new Map<String, Bool>();
					var seenCount = 0;
					var canCheck = true;
					for (arm in arms) {
						if (arm.enumName == "" || arm.variantName == "") {
							canCheck = false;
							break;
						}
						if (mEnumName == "") {
							mEnumName = arm.enumName;
						} else if (mEnumName != arm.enumName) {
							canCheck = false;
							break;
						}
						if (!seenVars.exists(arm.variantName)) {
							seenVars.set(arm.variantName, true);
							seenCount = seenCount + 1;
						}
					}
					if (canCheck && mEnumName != "") {
						var totalVars = ctx.enumVariantCounts.get(mEnumName);
						if (totalVars != null && seenCount >= totalVars) {
							isExhaustiveEnumMatch = true;
						}
					}
				}
				if (!hasWildcard && !isExhaustiveEnumMatch && ((hasOkOrSome && !hasErrOrNone) || (hasErrOrNone && !hasOkOrSome))) {
					parts.push(allArmsReturn ? "_ => unreachable!()" : "_ => {}");
				} else if (isUnitMatch && !hasWildcard && !isExhaustiveEnumMatch && !hasOkOrSome && !hasErrOrNone) {
					parts.push(allArmsReturn ? "_ => unreachable!()" : "_ => {}");
				}
				var subjStr = printCondExpr(ctx, subject);
				var isOwnedMatchSubj = switch (subject.kind) {
					case ECall(_, _) | EBlockExpr(_, _) | ELit(_): true;
					case EExt(REPathCall(_, _) | REStructLit(_, _, _) | REVecMacro(_) | REFormatMacro(_, _) | REStructEnumMatch(_, _) | REMatchArm(_, _) | REStaticMutexGet(_)): true;
					case EIdent(id) if ((StringTools.startsWith(id, "_boring_subj_") || StringTools.startsWith(id, "_boring_res_")) && !ctx.borrowedImmutParams.exists(id) && !ctx.refLocals.exists(id) && !subjIsRefTy):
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
				if (borrowStructEnumPlace != null) {
					var alreadyRef = switch (borrowStructEnumPlace.kind) {
						case EIdent(sid): ctx.refLocals.exists(sid) || ctx.borrowedImmutParams.exists(sid) || subjIsRefTy;
						case _: false;
					};
					subjStr = alreadyRef ? printLValueExpr(ctx, borrowStructEnumPlace) : ("&" + printLValueExpr(ctx, borrowStructEnumPlace));
				} else if (borrowStructEnumNested != null) {
					subjStr = borrowStructEnumNested;
				} else if (hasBindings && !isOwnedMatchSubj && !isGenericOwnedResult && !StringTools.endsWith(subjStr, ".clone()")) {
					var subjIsRefLocal = subjIsRefTy || switch (subject.kind) {
						case EIdent(sid): ctx.refLocals.exists(sid);
						case _: false;
					};
					subjStr = subjIsRefLocal ? ("(*" + subjStr + ").clone()") : (subjStr + ".clone()");
				}
				var enumSubjIsOpt = !ctx.narrowedOptionNames.exists(subjStr) && !ctx.unwrappedOptLocals.exists(subjStr) && (switch (subject.kind) {
					case EIdent(id) if (ctx.narrowedOptionNames.exists(id) || ctx.unwrappedOptLocals.exists(id)): false;
					case EExt(REClone({kind: EIdent(id)})) if (ctx.narrowedOptionNames.exists(id) || ctx.unwrappedOptLocals.exists(id)): false;
					case _: subject.ty != null && switch (subject.ty) { case TTyNullable(_): true; case _: false; };
				});
				if (!hasBindings && !enumSubjIsOpt && !subjIsRefTy && !isGenericOwnedResult) {
					var tagBorrowPlace:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = switch (subject.kind) {
						case EExt(REClone(ci)) if (isDirectPlaceExpr(ci) && !hasBoxedSelfField(ctx, ci)): ci;
						case _ if (isDirectPlaceExpr(subject) && !hasBoxedSelfField(ctx, subject)): subject;
						case _: null;
					};
					if (tagBorrowPlace != null) {
						var alreadyRef = switch (tagBorrowPlace.kind) {
							case EIdent(sid): ctx.refLocals.exists(sid) || ctx.borrowedImmutParams.exists(sid);
							case _: false;
						};
						subjStr = alreadyRef ? printLValueExpr(ctx, tagBorrowPlace) : ("&" + printLValueExpr(ctx, tagBorrowPlace));
					}
				}
				if (enumSubjIsOpt) {
					var noneBody:String = null;
					for (p in parts) {
						if (StringTools.startsWith(p, "_ => ")) {
							noneBody = p.substr(5);
							break;
						}
					}
					if (noneBody != null) {
						"match " + subjStr + " { Option::Some(__opt_v) => match __opt_v { " + parts.join(", ") + " }, Option::None => " + noneBody + " }";
					} else if (isUnitMatch) {
						"match " + subjStr + " { Option::Some(__opt_v) => match __opt_v { " + parts.join(", ") + " }, Option::None => {} }";
					} else {
						subjStr = "match " + subjStr + " { Option::Some(__opt_v) => __opt_v, _ => unreachable!() }";
						"match " + subjStr + " { " + parts.join(", ") + " }";
					}
				} else {
					"match " + subjStr + " { " + parts.join(", ") + " }";
				}
			case REStaticMutexGet(name):
				if (ctx.hoistedStaticReads.exists(name)) {
					ctx.hoistedStaticReads.get(name) + ".clone()";
				} else {
					ctx.threadLocalDirectRcStatics.exists(name)
						? name + ".with(|__ta| __ta.clone())"
						: (ctx.threadLocalStatics.exists(name)
							? name + ".with(|__ta| __ta.borrow().clone())"
							: "{ let __lg = crate::boring_rt::lock_guard(&" + name + ").clone(); __lg }");
				}
			case REStaticMutexSet(name, value):
				ctx.threadLocalStatics.exists(name)
					? "{ let __rhs_value = " + printRootExpr(ctx, value) + "; " + name + ".with(|c| *c.borrow_mut() = __rhs_value); }"
					: "{ let __v = " + printRootExpr(ctx, value) + "; *(crate::boring_rt::lock_guard(&" + name + ")) = __v; }";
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
			case POr(patterns):
				var anyStr = false;
				for (p in patterns) {
					if (patternIsStringLit(p)) {
						anyStr = true;
						break;
					}
				}
				anyStr;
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

	public static function patternHasStringLit(pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (pat) {
			case PLit({kind: ELit(TLString(_))}):
				true;
			case POr(patterns):
				for (p in patterns) {
					if (patternHasStringLit(p)) {
						return true;
					}
				}
				false;
			case _:
				false;
		};
	}

	public static function coerceStringMatchSubject(
		subject:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		subjStr:String,
		patterns:Array<TPattern<RustStmtExt, RustExprExt, RustTyExt>>
	):String {
		var hasStrPat = false;
		for (pat in patterns) {
			if (patternHasStringLit(pat)) {
				hasStrPat = true;
				break;
			}
		}
		if (!hasStrPat || subject.ty == null) {
			return subjStr;
		}
		if (StringTools.endsWith(subjStr, ".as_str()")) {
			return subjStr;
		}
		switch (subject.kind) {
			case ELit(TLString(_)):
				return subjStr;
			case _:
		}
		return switch (subject.ty) {
			case TTyScalar(TSString) | TTyExt(RTRef(_, _, TTyScalar(TSString))):
				"(" + subjStr + ").as_str()";
			case _:
				subjStr;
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

	public static function u32LitFromSignedStr(s:String):Null<String> {
		var parsed = Std.parseInt(s);
		if (parsed == null || parsed >= 0) {
			return null;
		}
		var u:Float = 4294967296.0 + parsed;
		return Std.string(Math.floor(u));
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

	static function emitMethodCallWithHoist(
		ctx:RustPrintContext,
		recv:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		recvStr:String,
		name:String,
		argStrs:Array<String>
	):String {
		if (!ctx.inLValue) {
			var recvBase = recv;
			while (recvBase != null) {
				var nextBase = switch (recvBase.kind) {
					case EField(inner, _): inner;
					case EExt(RERef(_, inner)): inner;
					case EExt(REDeref(inner)): inner;
					case _: null;
				};
				if (nextBase == null) break;
				recvBase = nextBase;
			}
			var recvRoot = recvBase != null ? (switch (recvBase.kind) {
				case EIdent(id): id;
				case _: null;
			}) : null;
			var recvIsRefImmut = recvBase != null && recvBase.ty != null && (switch (recvBase.ty) {
				case TTyExt(RTRef(false, _, _)): true;
				case _: false;
			});
			var recvIsKnownImmutable = recvIsRefImmut || ((recvRoot == "self" || recvRoot == "this") && ctx.inImmutSelfMethod) || (recvRoot != null && ctx.borrowedImmutParams.exists(recvRoot) && !ctx.borrowedMutParams.exists(recvRoot));
			if (recvRoot != null && !recvIsKnownImmutable) {
				var hoistStmts:Array<String> = [];
				var outArgs:Array<String> = [];
				for (ai in 0...argStrs.length) {
					var aStr = argStrs[ai];
					var conflictsRecv = (aStr.indexOf(recvRoot + ".") >= 0 && aStr.indexOf("(") >= 0)
						|| (StringTools.startsWith(aStr, "&") && !StringTools.startsWith(aStr, "&mut ") && aStr.indexOf(recvRoot + ".") >= 0)
						|| aStr.indexOf("&mut " + recvRoot) >= 0
						|| aStr.indexOf("(" + recvRoot + ")") >= 0
						|| aStr.indexOf("(" + recvRoot + ",") >= 0
						|| aStr.indexOf(", " + recvRoot + ")") >= 0;
					if (conflictsRecv) {
						var tmpName = "__arg_hoist_" + ai;
						if (StringTools.startsWith(aStr, "&mut ")) {
							hoistStmts.push("let mut " + tmpName + " = " + aStr.substr(5) + ";");
							outArgs.push("&mut " + tmpName);
						} else if (StringTools.startsWith(aStr, "&(") && StringTools.endsWith(aStr, ")")) {
							var pInner = aStr.substr(2, aStr.length - 3);
							hoistStmts.push("let " + tmpName + " = " + (pInner.indexOf("(") >= 0 ? pInner : "(" + pInner + ").clone()") + ";");
							outArgs.push("&" + tmpName);
						} else if (StringTools.startsWith(aStr, "&")) {
							var rInner = aStr.substr(1);
							hoistStmts.push("let " + tmpName + " = " + (rInner.indexOf("(") >= 0 ? rInner : "(" + rInner + ").clone()") + ";");
							outArgs.push("&" + tmpName);
						} else {
							hoistStmts.push("let " + tmpName + " = " + aStr + ";");
							outArgs.push(tmpName);
						}
					} else {
						outArgs.push(aStr);
					}
				}
				if (hoistStmts.length > 0) {
					return "{ " + hoistStmts.join(" ") + " " + recvStr + "." + name + "(" + outArgs.join(", ") + ") }";
				}
			}
		}
		return recvStr + "." + name + "(" + argStrs.join(", ") + ")";
	}

	static function rustPathsMayAlias(a:String, b:String):Bool {
		if (a == b) return true;
		var la = a.length;
		var lb = b.length;
		if (la == 0 || lb == 0) return true;
		if (StringTools.startsWith(a, b)) {
			var ch = a.charAt(lb);
			return ch == "." || ch == "[";
		}
		if (StringTools.startsWith(b, a)) {
			var ch = b.charAt(la);
			return ch == "." || ch == "[";
		}
		return false;
	}

	static function isReadOnlyCloneOrCopyArg(b:String):Bool {
		if (b.indexOf("&mut ") >= 0 || b.indexOf(".borrow_mut(") >= 0) {
			return false;
		}
		var s = StringTools.trim(b);
		var unwrappedSome = false;
		if (StringTools.startsWith(s, "&")) {
			s = StringTools.trim(s.substr(1));
		}
		while (StringTools.startsWith(s, "Some(") && StringTools.endsWith(s, ")")) {
			unwrappedSome = true;
			s = StringTools.trim(s.substr(5, s.length - 6));
		}
		if (StringTools.startsWith(s, "&")) {
			s = StringTools.trim(s.substr(1));
			var reRefPath = new EReg("^[A-Za-z_][A-Za-z0-9_.]*$", "");
			if (reRefPath.match(s)) {
				return true;
			}
		}
		if (StringTools.startsWith(s, "(") && StringTools.endsWith(s, ")")) {
			s = StringTools.trim(s.substr(1, s.length - 2));
		}
		var reReadOnly = new EReg("^[A-Za-z_][A-Za-z0-9_.]*(\\.clone\\(\\)|\\.to_string\\(\\)|\\.len\\(\\)|\\.is_empty\\(\\)|\\.as_str\\(\\))$", "");
		if (reReadOnly.match(s)) {
			return true;
		}
		if (unwrappedSome) {
			var reFieldPath = new EReg("^[A-Za-z_][A-Za-z0-9_.]*$", "");
			return reFieldPath.match(s);
		}
		return false;
	}

	static function hoistConflictingStaticCallArgs(ctx:RustPrintContext, callee:String, argStrs:Array<String>):String {
		if (argStrs.length < 2) {
			return callee + "(" + argStrs.join(", ") + ")";
		}
		var hoists:Array<String> = [];
		var outArgs = argStrs.copy();
		for (i in 0...argStrs.length) {
			var a = argStrs[i];
			var mutRoot:Null<String> = if (StringTools.startsWith(a, "&mut ")) {
				var innerM = a.substr(5);
				var dotM = innerM.indexOf(".");
				var rM = dotM >= 0 ? innerM.substr(0, dotM) : innerM;
				(rM.length > 0 && rM.indexOf("(") < 0 && rM.indexOf(" ") < 0) ? rM : null;
			} else if (ctx.borrowedMutParams.exists(a)) {
				a;
			} else {
				null;
			};
			if (mutRoot != null) {
				for (j in (i + 1)...argStrs.length) {
					var b = outArgs[j];
					if (b == "__arg_hoist_" + j) continue;
					if (b.indexOf("(") >= 0 && containsIdentWord(b, mutRoot)) {
						var tmpJ = "__arg_hoist_" + j;
						hoists.push("let " + tmpJ + " = " + b + ";");
						outArgs[j] = tmpJ;
					}
				}
			}
			if (!StringTools.startsWith(a, "&") || StringTools.startsWith(a, "&mut ")) {
				continue;
			}
			var inner = a.substr(1);
			if (inner.indexOf(" == ") >= 0 || inner.indexOf(" != ") >= 0
				|| inner.indexOf(" && ") >= 0 || inner.indexOf(" || ") >= 0
				|| inner.indexOf(" < ") >= 0 || inner.indexOf(" > ") >= 0
				|| inner.indexOf(" <= ") >= 0 || inner.indexOf(" >= ") >= 0) {
				continue;
			}
			var dotIdx = inner.indexOf(".");
			var root = dotIdx >= 0 ? inner.substr(0, dotIdx) : inner;
			if (root.length == 0 || root.indexOf("(") >= 0 || root.indexOf(" ") >= 0) {
				continue;
			}
			var hasConflict = false;
			for (j in 0...argStrs.length) {
				if (j == i) continue;
				var b = argStrs[j];
				if (StringTools.startsWith(b, "&mut ")) {
					var bPath = b.substr(5);
					if (rustPathsMayAlias(inner, bPath)) {
						hasConflict = true;
						break;
					}
				} else if (b == root && ctx.borrowedMutParams.exists(root)) {
					hasConflict = true;
					break;
				} else if (inner.indexOf("(") < 0 && b.indexOf(root + ".") >= 0 && b.indexOf("(") >= 0 && !isReadOnlyCloneOrCopyArg(b) && (root != "self" || !ctx.inImmutSelfMethod || ctx.borrowedMutParams.exists(root))) {
					hasConflict = true;
					break;
				}
			}
			if (hasConflict) {
				var tmp = "__arg_hoist_" + i;
				if (inner.indexOf("(") >= 0) {
					hoists.push("let " + tmp + " = " + inner + ";");
				} else {
					hoists.push("let " + tmp + " = (" + inner + ").clone();");
				}
				outArgs[i] = "&" + tmp;
			}
		}
		var finalHoists = hoists;
		var finalArgs = outArgs;
		if (finalHoists.length == 0) {
			var rcHoists = hoistConflictingRefCellArgs(outArgs);
			if (rcHoists.hoists.length > 0) {
				finalHoists = rcHoists.hoists;
				finalArgs = rcHoists.args;
			}
		}
		// Copy-in / write-back for `&mut *rc.borrow_mut()` when a sibling argument
		// passes an Option<&...> callback/host table that may re-entrantly borrow `rc`.
		var wbInits:Array<String> = [];
		var wbFinis:Array<String> = [];
		if (finalArgs.length >= 2) {
			var reDirectMutCap = new EReg("^&mut\\s+\\*([A-Za-z_][A-Za-z0-9_]*)\\.borrow_mut\\(\\)$", "");
			var reOptBorrowClone = new EReg("^&mut\\s+Some\\(([A-Za-z_][A-Za-z0-9_]*)\\.borrow\\(\\)\\.clone\\(\\)\\)$", "");
			var hasPotentialCallbackArg = false;
			for (a in finalArgs) {
				if (StringTools.startsWith(a, "Some(&") || a.indexOf("hosts") >= 0) {
					hasPotentialCallbackArg = true;
					break;
				}
			}
			var wbArgs = finalArgs.copy();
			for (i in 0...finalArgs.length) {
				if (hasPotentialCallbackArg && reDirectMutCap.match(finalArgs[i])) {
					var rcName = reDirectMutCap.matched(1);
					var tmp = "__rc_wb_" + i;
					wbInits.push("let mut " + tmp + " = (" + rcName + ".borrow()).clone();");
					wbArgs[i] = "&mut " + tmp;
					wbFinis.push("*" + rcName + ".borrow_mut() = " + tmp + ";");
				} else if (reOptBorrowClone.match(finalArgs[i])) {
					var rcName = reOptBorrowClone.matched(1);
					var tmp = "__rc_opt_" + i;
					wbInits.push("let mut " + tmp + " = Some((" + rcName + ".borrow()).clone());");
					wbArgs[i] = "&mut " + tmp;
					wbFinis.push("if let Some(__rc_ov_" + i + ") = " + tmp + " { *" + rcName + ".borrow_mut() = __rc_ov_" + i + "; }");
				}
			}
			if (wbInits.length > 0) {
				finalArgs = wbArgs;
			}
		}
		if (wbInits.length > 0) {
			return "{ " + finalHoists.concat(wbInits).join(" ") + " let __rc_wb_r = " + callee + "(" + finalArgs.join(", ") + "); " + wbFinis.join(" ") + " __rc_wb_r }";
		}
		if (finalHoists.length > 0) {
			return "{ " + finalHoists.join(" ") + " " + callee + "(" + finalArgs.join(", ") + ") }";
		}
		return callee + "(" + argStrs.join(", ") + ")";
	}

	static function collectRefCellBorrows(s:String):{muts:Array<String>, all:Array<String>} {
		var muts:Array<String> = [];
		var all:Array<String> = [];
		var reMut = new EReg("([A-Za-z_][A-Za-z0-9_]*)\\.borrow_mut\\(\\)", "g");
		var pos = 0;
		while (reMut.matchSub(s, pos)) {
			var name = reMut.matched(1);
			if (muts.indexOf(name) < 0) muts.push(name);
			if (all.indexOf(name) < 0) all.push(name);
			var mp = reMut.matchedPos();
			pos = mp.pos + mp.len;
		}
		var reIm = new EReg("([A-Za-z_][A-Za-z0-9_]*)\\.borrow\\(\\)", "g");
		pos = 0;
		while (reIm.matchSub(s, pos)) {
			var name = reIm.matched(1);
			if (all.indexOf(name) < 0) all.push(name);
			var mp = reIm.matchedPos();
			pos = mp.pos + mp.len;
		}
		return {muts: muts, all: all};
	}

	static function isDirectRefCellPassArg(a:String):Bool {
		var reDirectMut = new EReg("^&mut\\s+\\*?[A-Za-z_][A-Za-z0-9_]*\\.borrow_mut\\(\\)$", "");
		var reDirectIm = new EReg("^&\\*?[A-Za-z_][A-Za-z0-9_]*\\.borrow\\(\\)$", "");
		return reDirectMut.match(a) || reDirectIm.match(a);
	}

	static function hoistConflictingRefCellArgs(argStrs:Array<String>):{hoists:Array<String>, args:Array<String>} {
		var hoists:Array<String> = [];
		var outArgs = argStrs.copy();
		if (argStrs.length < 2) {
			return {hoists: hoists, args: outArgs};
		}
		var info = [for (a in argStrs) collectRefCellBorrows(a)];
		for (i in 0...argStrs.length) {
			if (info[i].all.length == 0) continue;
			var hasConflict = false;
			for (rcName in info[i].all) {
				var iIsMut = info[i].muts.indexOf(rcName) >= 0;
				for (j in 0...argStrs.length) {
					if (j == i) continue;
					var jHas = info[j].all.indexOf(rcName) >= 0;
					var jIsMut = info[j].muts.indexOf(rcName) >= 0;
					if ((jHas && (iIsMut || jIsMut)) || (iIsMut && argStrs[j].indexOf("__fn_guard") >= 0)) {
						hasConflict = true;
						break;
					}
				}
				if (hasConflict) break;
			}
			if (!hasConflict) continue;
			var a = outArgs[i];
			if (isDirectRefCellPassArg(a)) continue;
			var tmp = "__rc_arg_" + i;
			if (StringTools.startsWith(a, "&") && !StringTools.startsWith(a, "&mut ")) {
				hoists.push("let " + tmp + " = " + a.substr(1) + ";");
				outArgs[i] = "&" + tmp;
			} else if (!StringTools.startsWith(a, "&mut ")) {
				hoists.push("let " + tmp + " = " + a + ";");
				outArgs[i] = tmp;
			}
		}
		return {hoists: hoists, args: outArgs};
	}

	static function printBoringFmt(ty:Null<TType<RustTyExt>>, exprStr:String):String {
		if (ty == null) return "format!(\"{:?}\", " + exprStr + ")";
		var inner = switch (ty) {
			case TTyExt(RTRef(_, _, t)): t;
			case t: t;
		};
		return switch (inner) {
			case TTyArray(TTyArray(_, _), _): "crate::boring_rt::fmt_slice2(&(" + exprStr + "))";
			case TTyArray(TTyNullable(_), _): "crate::boring_rt::fmt_opt_elem_slice(&(" + exprStr + "))";
			case TTyArray(_, _): "crate::boring_rt::fmt_slice(&(" + exprStr + "))";
			case TTyNullable(TTyArray(_, _)): "crate::boring_rt::fmt_opt_slice(&(" + exprStr + "))";
			case TTyNullable(_): "crate::boring_rt::fmt_opt(&(" + exprStr + "))";
			case TTyNamed(_, rn, _) if (rn == "BoringOrderedMap" || StringTools.endsWith(rn, "::BoringOrderedMap")):
				"crate::boring_rt::fmt_ordered_map(&(" + exprStr + "))";
			case TTyNamed(_, rn, _) if (rn == "HashMap" || rn == "Map" || StringTools.endsWith(rn, "::HashMap")):
				"crate::boring_rt::fmt_map(&(" + exprStr + "))";
			case TTyNamed(_, rn, ta) if ((rn == "SortedMapTable" || StringTools.endsWith(rn, "::SortedMapTable")) && ta.length == 2 && switch (ta[1]) { case TTyArray(_, _): true; case _: false; }):
				"crate::runtime::sorted_table::fmt_sorted_map_slice(&(" + exprStr + "))";
			case _: "format!(\"{:?}\", " + exprStr + ")";
		};
	}

	public static function formatUShrExpr(lhsTy:Null<TType<RustTyExt>>, lhsStr:String, rhsStr:String):String {
		var unwrapped = lhsTy;
		while (unwrapped != null) {
			switch (unwrapped) {
				case TTyExt(RTRef(_, _, inner)): unwrapped = inner;
				case _: break;
			}
		}
		var tyStr = unwrapped != null ? RustPrinterType.printType(unwrapped) : "";
		return if (tyStr == "u32") {
			"((" + lhsStr + ") >> ((" + rhsStr + ") & 31))";
		} else if (tyStr == "i32") {
			"((((" + lhsStr + ") as u32) >> ((" + rhsStr + ") & 31)) as i32)";
		} else if (tyStr == "u64") {
			"(((" + lhsStr + ") as u64) >> ((" + rhsStr + ") & 63))";
		} else if (tyStr == "i64") {
			"((((" + lhsStr + ") as u64) >> ((" + rhsStr + ") & 63)) as i64)";
		} else {
			"((((" + lhsStr + ") as u64) >> ((" + rhsStr + ") & 63)) as i64)";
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
			case TBUShr: throw "TBUShr requires typed logical shift lowering";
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
		if (bits == 32) {
			var parsed = Std.parseFloat(text);
			if (!Math.isNaN(parsed) && Math.abs(parsed) > 3.4028234663852886e38) {
				return parsed < 0 ? "f32::NEG_INFINITY" : "f32::INFINITY";
			}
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
		var lastTail:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = switch (stmts[stmts.length - 1]) {
			case SExpr(lastE, _):
				switch (lastE.kind) {
					case EExt(REMatchArm(_, _) | REStructEnumMatch(_, _)): lastE;
					case _: null;
				}
			case _: null;
		};
		var w = new SourceWriter("    ");
		w.writeln("{");
		w.indent();
		if (lastTail != null) {
			RustPrinterStmt.printStmts(ctx, w, stmts.slice(0, stmts.length - 1), false);
			w.writeln(printRootExpr(ctx, lastTail));
		} else {
			RustPrinterStmt.printStmts(ctx, w, stmts);
		}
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
		tail:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		?blockTy:TType<RustTyExt>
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
					RustPrinterStmt.printStmts(ctx, w, prefix, false);
					var branchLooksUnit = function(br:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Bool {
					if (br.length == 0) return true;
					return switch (br[br.length - 1]) {
						case SAssign(_, _, _, _) | SLocal(_, _, _, _, _) | SWhile(_, _, _) | SDoWhile(_, _, _) | SForRange(_, _, _, _, _, _) | SBreak(_) | SContinue(_) | SReturn(_, _): true;
						case SExpr(e, _): e.ty != null && switch (e.ty) { case TTyScalar(TSVoid | TSUnit): true; case _: false; };
						case _: false;
					};
				};
				var isUnitIfBlock = (blockTy != null && switch (blockTy) { case TTyScalar(TSVoid | TSUnit): true; case _: false; })
					|| branchLooksUnit(thenBranch) || branchLooksUnit(elseBranch);
					var printBranch = function(br:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):String {
						return isUnitIfBlock ? printBlockExpr(ctx, br, null, blockTy) : printBlockExprPromoteLastExpr(ctx, br);
					};
					if (isSomeIdent != null) {
						var addedSome = pushNarrowedOptions(ctx, [isSomeIdent]);
						var thenStr = printBranch(thenBranch);
						popNarrowedOptions(ctx, addedSome);
						w.writeln("if let Some(" + isSomeIdent + ") = " + isSomeIdent + ".clone() " + thenStr + " else " + printBranch(elseBranch));
					} else if (isNoneIdent != null) {
						var thenStr = printBranch(thenBranch);
						var addedNone = pushNarrowedOptions(ctx, [isNoneIdent]);
						var elseStr = printBranch(elseBranch);
						popNarrowedOptions(ctx, addedNone);
						w.writeln("if " + printCondExpr(ctx, cond) + " " + thenStr + " else if let Some(" + isNoneIdent + ") = " + isNoneIdent + ".clone() " + elseStr);
					} else {
						w.writeln("if " + printCondExpr(ctx, cond) + " " + printBranch(thenBranch) + " else " + printBranch(elseBranch));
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
						case EExt(REMatchArm(_, _) | REStructEnumMatch(_, _)): lastE;
						case ECall(TCTMethod(_, "build"), _): lastE;
						case _: null;
					}
				case SBlock(innerStmts, innerSpan):
					CoreAst.mkExpr(EBlockExpr(innerStmts, null), null, innerSpan);
				case SReturn(retVal, _) if (ctx.inReturnValue && !ctx.inUnitMatchArm && retVal != null && stmts.length > 1 && switch (retVal.kind) {
					case ECall(TCTFreeFunc("Err" | "Ok", _), _): false;
					case ECall(TCTStaticMethod("Result", "Err" | "Ok") | TCTStaticMethod("", "Err" | "Ok"), _): false;
					case EExt(REPathCall(["Err"] | ["Result", "Err"] | ["Ok"] | ["Result", "Ok"], _)): false;
					case _:
						var blockIsResult = blockTy != null && switch (blockTy) { case TTyResult(_, _): true; case _: false; };
						var retIsResult = retVal.ty != null && switch (retVal.ty) { case TTyResult(_, _): true; case _: false; };
						!(blockTy != null && !blockIsResult && retIsResult);
				}):
					retVal;
				case _: null;
			};
			if (promotedTail != null) {
				var prefix = stmts.slice(0, stmts.length - 1);
				var w = new SourceWriter("    ");
				w.writeln("{");
				w.indent();
				var prevInRetP = ctx.inReturnValue;
				ctx.inReturnValue = false;
				RustPrinterStmt.printStmts(ctx, w, prefix, false);
				ctx.inReturnValue = prevInRetP;
				var ptBlockIsUnit = blockTy != null && switch (blockTy) { case TTyScalar(TSVoid | TSUnit): true; case _: false; };
				var ptIsResult = RustPrinterStmt.exprProducesResult(promotedTail);
				var addedRefLocalsP:Array<String> = [];
				for (st in prefix) {
					switch (st) {
						case SLocal(lName, lTy, _, _, _) if (lTy != null && switch (lTy) { case TTyExt(RTRef(_, _, _)): true; case _: false; }):
							if (!ctx.refLocals.exists(lName)) {
								ctx.refLocals.set(lName, true);
								addedRefLocalsP.push(lName);
							}
						case _:
					}
				}
				var ptStr = printRootExpr(ctx, promotedTail);
				for (lName in addedRefLocalsP) ctx.refLocals.remove(lName);
				if (ptBlockIsUnit && ptIsResult) {
					w.writeln("let _ = " + ptStr + ";");
				} else {
					w.writeln(ptStr);
				}
				w.dedent();
				w.write("}");
				return w.finish();
			}
		}
		var addedOptLocals:Array<String> = [];
		var savedBlockOptLocals:Array<{ name:String, hadPrev:Bool, prevVal:Bool }> = [];
		for (st in stmts) {
			switch (st) {
				case SLocal(lName, lTy, _, init, _):
					var isLocalOpt = lTy != null && switch (lTy) { case TTyNullable(_): true; case _: false; };
					var hadPrevOpt = ctx.optLocals.exists(lName);
					var prevOptVal = hadPrevOpt ? ctx.optLocals.get(lName) : false;
					if (isLocalOpt) {
						savedBlockOptLocals.push({ name: lName, hadPrev: hadPrevOpt, prevVal: prevOptVal });
						ctx.optLocals.set(lName, true);
					} else if (hadPrevOpt) {
						savedBlockOptLocals.push({ name: lName, hadPrev: true, prevVal: prevOptVal });
						ctx.optLocals.remove(lName);
					}
					if (init != null && switch (init.kind) {
						case ECall(TCTStaticMethod("EnumRecord", "from_name"), _): true;
						case EExt(REPathCall(segs, _)) if (segs.length >= 2 && segs[segs.length - 2] == "EnumRecord" && segs[segs.length - 1] == "from_name"): true;
						case _: false;
					}) {
						if (!ctx.optionEnumRecordLocals.exists(lName)) {
							ctx.optionEnumRecordLocals.set(lName, true);
							addedOptLocals.push(lName);
						}
					}
				case _:
			}
		}
		var w = new SourceWriter("    ");
		w.writeln("{");
		w.indent();
		var prevInRetB = ctx.inReturnValue;
		ctx.inReturnValue = false;
		var effStmts = if (tail != null && stmts.length > 0) {
			var clonedStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = null;
			for (si in 0...stmts.length) {
				switch (stmts[si]) {
					case SSwitch(subj, sArms, sDef, sSp):
						switch (subj.kind) {
							case EIdent(sn) if (
								((subj.ty != null && (switch (subj.ty) { case TTyNullable(_): true; case _: false; })) || (subj.ty == null && ctx.optLocals.exists(sn)))
								&& !ctx.borrowedImmutParams.exists(sn)
								&& !ctx.borrowedMutParams.exists(sn)
								&& RustPrinterStmt.exprMayMentionIdent(tail, sn)
							):
								var hasMut = false;
								for (a in sArms) switch (a.pattern) { case PEnum(_, "Some", [PBind(_, true)]): hasMut = true; case _: }
								if (!hasMut) {
									if (clonedStmts == null) clonedStmts = stmts.copy();
									clonedStmts[si] = SSwitch(CoreAst.mkExpr(EExt(REClone(subj)), subj.ty, subj.span), sArms, sDef, sSp);
								}
							case _:
						}
					case SLocal(lName, lTy, lMut, lInit, lSp) if (lInit != null):
						switch (lInit.kind) {
							case EExt(REStructEnumMatch(subj, mArms)):
								switch (subj.kind) {
									case EIdent(sn) if (
										((subj.ty != null && (switch (subj.ty) { case TTyNullable(_): true; case _: false; })) || (subj.ty == null && ctx.optLocals.exists(sn)))
										&& !ctx.borrowedImmutParams.exists(sn)
										&& !ctx.borrowedMutParams.exists(sn)
										&& RustPrinterStmt.exprMayMentionIdent(tail, sn)
									):
										if (clonedStmts == null) clonedStmts = stmts.copy();
										clonedStmts[si] = SLocal(lName, lTy, lMut, CoreAst.mkExpr(EExt(REStructEnumMatch(CoreAst.mkExpr(EExt(REClone(subj)), subj.ty, subj.span), mArms)), lInit.ty, lInit.span), lSp);
									case _:
								}
							case _:
						}
					case _:
				}
			}
			clonedStmts != null ? clonedStmts : stmts;
		} else stmts;
		RustPrinterStmt.printStmts(ctx, w, effStmts, tail == null);
		var savedBlockBorrowedStrLocals:Array<{ name:String, hadPrev:Bool, prevVal:Bool }> = [];
		if (tail != null) {
			for (st in effStmts) {
				switch (st) {
					case SLocal(lName, lTy, _, _, _):
						var isLocalBorrowedStr = lTy != null && switch (lTy) {
							case TTyExt(RTRef(false, _, TTyScalar(TSString) | TTyNamed("str", _, []))): true;
							case _: false;
						};
						var hadPrevBs = ctx.borrowedStrParams.exists(lName);
						var prevBsVal = hadPrevBs ? ctx.borrowedStrParams.get(lName) : false;
						if (isLocalBorrowedStr) {
							savedBlockBorrowedStrLocals.push({ name: lName, hadPrev: hadPrevBs, prevVal: prevBsVal });
							ctx.borrowedStrParams.set(lName, true);
						} else if (hadPrevBs) {
							savedBlockBorrowedStrLocals.push({ name: lName, hadPrev: true, prevVal: prevBsVal });
							ctx.borrowedStrParams.remove(lName);
						}
					case _:
				}
			}
		}
		ctx.inReturnValue = prevInRetB;
		if (tail != null) {
			var effTail = tail;
			while (effTail != null) {
				switch (effTail.kind) {
					case EBlockExpr(innerStmts, innerTail) if (innerStmts.length == 0 && innerTail != null):
						effTail = innerTail;
					case _:
						break;
				}
			}
			var blockIsUnit = blockTy != null && switch (blockTy) {
				case TTyScalar(TSVoid | TSUnit): true;
				case _: false;
			};
			var tailIsResult = RustPrinterStmt.exprProducesResult(effTail);
			var addedRefLocalsB:Array<String> = [];
			var shadowedMutB:Array<String> = [];
			for (st in stmts) {
				switch (st) {
					case SLocal(lName, lTy, _, _, _):
						var isRefTy = lTy != null && switch (lTy) { case TTyExt(RTRef(_, _, _)): true; case _: false; };
						if (isRefTy) {
							if (!ctx.refLocals.exists(lName)) {
								ctx.refLocals.set(lName, true);
								addedRefLocalsB.push(lName);
							}
						} else if (ctx.borrowedMutParams.exists(lName)) {
							ctx.borrowedMutParams.remove(lName);
							shadowedMutB.push(lName);
						}
					case _:
				}
			}
			var effTailStr = printRootExpr(ctx, effTail);
			for (lName in addedRefLocalsB) ctx.refLocals.remove(lName);
			for (lName in shadowedMutB) ctx.borrowedMutParams.set(lName, true);
			if (blockIsUnit && tailIsResult) {
				w.writeln("let _ = " + effTailStr + ";");
			} else if (!blockIsUnit && stmts.length > 0 && (effTailStr.indexOf(".borrow()") >= 0 || effTailStr.indexOf(".borrow_mut()") >= 0)) {
				w.writeln("let __block_tail = " + effTailStr + ";");
				w.writeln("__block_tail");
			} else {
				w.writeln(effTailStr);
			}
		}
		for (lName in addedOptLocals) {
			ctx.optionEnumRecordLocals.remove(lName);
		}
		var bbsi = savedBlockBorrowedStrLocals.length - 1;
		while (bbsi >= 0) {
			var bbe = savedBlockBorrowedStrLocals[bbsi];
			if (bbe.hadPrev) {
				ctx.borrowedStrParams.set(bbe.name, bbe.prevVal);
			} else {
				ctx.borrowedStrParams.remove(bbe.name);
			}
			bbsi = bbsi - 1;
		}
		var boi = savedBlockOptLocals.length - 1;
		while (boi >= 0) {
			var be = savedBlockOptLocals[boi];
			if (be.hadPrev) {
				ctx.optLocals.set(be.name, be.prevVal);
			} else {
				ctx.optLocals.remove(be.name);
			}
			boi = boi - 1;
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
				case PEnum("Option" | "", "Some", [PBind(b, isMut)]) if (isMut != true):
					switch (unwrapSameTypeCast(arm.value).kind) {
						case EIdent(v) if (v == b): sawSome = true;
						case _: return false;
					}
				case PEnum("Option" | "", "None", []) | PWildcard:
					switch (arm.value.kind) {
						case EExt(REPathCall(segs, _)) if (segs.length == 1 && (segs[0] == "unreachable!" || segs[0] == "panic!")):
							sawNone = true;
						case ECall(TCTFreeFunc(name, _), _) if (name == "unreachable!" || name == "panic!"):
							sawNone = true;
						case _: return false;
					}
				case _: return false;
			}
		}
		return sawSome && sawNone;
	}

	static function patternIsTagOnly(pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (pat) {
			case PWildcard: true;
			case PEnum(_, _, args):
				var ok = true;
				for (a in args) {
					if (!patternIsTagOnly(a)) { ok = false; break; }
				}
				ok;
			case PRecord(fields):
				var ok = true;
				for (f in fields) {
					if (!patternIsTagOnly(f.pattern)) { ok = false; break; }
				}
				ok;
			case POr(patterns):
				var ok = true;
				for (p in patterns) {
					if (!patternIsTagOnly(p)) { ok = false; break; }
				}
				ok;
			case _: false;
		};
	}

	static function isTagOnlyMatchArms(
		arms:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}>
	):Bool {
		if (arms.length == 0) return false;
		var sawEnum = false;
		for (arm in arms) {
			if (arm.guard != null) return false;
			if (!patternIsTagOnly(arm.pat)) return false;
			switch (arm.pat) {
				case PEnum(_, _, _): sawEnum = true;
				case _:
			}
		}
		return sawEnum;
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
			case TTyNullable(TTyExt(RTRef(false, _, _))): true;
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
			case EExt(REBorrowCall(inner, false)) | EExt(REDeref(inner)) | EExt(REClone(inner)):
				isReadOnlyBorrowReceiver(inner, name);
			case ECall(TCTMethod(recv, mName), args) if (mName == "borrow" || mName == "get" || mName == "as_ref" || mName == "as_deref" || mName == "as_str" || mName == "clone" || mName == "cloned"):
				if (!isReadOnlyBorrowReceiver(recv, name)) {
					false;
				} else {
					var ok = true;
					for (a in args) {
						if (!exprOnlyUsesIdentByImmutRef(a, name)) {
							ok = false;
							break;
						}
					}
					ok;
				}
			case _: exprOnlyUsesIdentByImmutRef(expr, name);
		};
	}

	static function isImmutRefInner(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):Bool {
		return switch (expr.kind) {
			case EIdent(_): true;
			case EField(r, _): isImmutRefInner(r, name);
			case EIndex(a, idx): isImmutRefInner(a, name) && exprOnlyUsesIdentByImmutRef(idx, name);
			case ECast(inner, _, _): isImmutRefInner(inner, name);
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
			case ELit(_) | EQualifiedIdent(_, _) | EExt(REStaticMutexGet(_)): true;
			case EField(inner, _):
				if (!isRootIdent(inner, name)) exprOnlyUsesIdentByImmutRef(inner, name)
				else (isCopyScalarOrOptTy(expr.ty) || isKnownNonCopyType(expr.ty)) && isReadOnlyBorrowReceiver(inner, name);
			case EExt(RERef(false, inner)): isImmutRefInner(inner, name);
			case EExt(REBorrowCall(inner, false)): isImmutRefInner(inner, name);
			case EExt(RERef(true, _)): false;
			case EExt(REClone(inner)): isReadOnlyBorrowReceiver(inner, name);
			case EExt(REDeref(inner) | RETryOp(inner) | REVecWithCapacity(inner) | RERcRefCellNew(inner) | REBoxNew(inner) | REBorrowCall(inner, _)):
				exprOnlyUsesIdentByImmutRef(inner, name);
			case EExt(REPathCall(_, args) | REVecMacro(args) | RESliceLit(args) | REFormatMacro(_, args)):
				for (a in args) {
					if (!exprOnlyUsesIdentByImmutRef(a, name)) return false;
				}
				true;
			case ECall(target, args):
				var targetOk = switch (target) {
					case TCTMethod(recv, mName) if (
						mName == "is_none" || mName == "is_some" || mName == "len" || mName == "is_empty"
						|| mName == "get_width" || mName == "has" || mName == "get" || mName == "clone"
						|| mName == "cloned" || mName == "borrow" || mName == "as_ref" || mName == "as_deref"
						|| mName == "as_str" || mName == "as_bytes" || mName == "starts_with" || mName == "ends_with"
						|| mName == "contains" || mName == "contains_key" || mName == "find" || mName == "rfind"
						|| mName == "trim" || mName == "trim_start" || mName == "trim_end" || mName == "chars"
						|| mName == "bytes" || mName == "encode_utf16" || mName == "to_lowercase" || mName == "to_uppercase"
						|| mName == "to_string" || mName == "iter" || mName == "size" || mName == "at"
						|| mName == "key_at" || mName == "value_at" || mName == "eq_ignore_ascii_case" || mName == "is_ascii"
					):
						isReadOnlyBorrowReceiver(recv, name);
					case TCTMethod(recv, _): exprOnlyUsesIdentByImmutRef(recv, name);
					case TCTFreeFunc(_, _): true;
					case TCTStaticMethod(_, _): true;
					case TCTNew(_, _): true;
					case TCTClosure(callee): exprOnlyUsesIdentByImmutRef(callee, name);
				};
				if (!targetOk) return false;
				var isReadOnlyStringToolsCall = switch (target) {
					case TCTStaticMethod("StringTools", mName):
						mName == "starts_with" || mName == "ends_with" || mName == "lpad"
						|| mName == "ltrim" || mName == "rtrim" || mName == "trim"
						|| mName == "replace" || mName == "is_space";
					case _: false;
				};
				for (a in args) {
					var argOk = isReadOnlyStringToolsCall ? isReadOnlyBorrowReceiver(a, name) : exprOnlyUsesIdentByImmutRef(a, name);
					if (!argOk) return false;
				}
				true;
			case EBinary(op, l, r):
				if ((op == TBEq || op == TBNotEq) && isStrCmpExpr(l) && isStrCmpExpr(r)) {
					isReadOnlyBorrowReceiver(l, name) && isReadOnlyBorrowReceiver(r, name);
				} else {
					exprOnlyUsesIdentByImmutRef(l, name) && exprOnlyUsesIdentByImmutRef(r, name);
				}
			case EUnary(_, inner): exprOnlyUsesIdentByImmutRef(inner, name);
			case ECast(inner, _, _): exprOnlyUsesIdentByImmutRef(inner, name);
			case ECond(c, t, e) | EExt(REIfExpr(c, t, e)): exprOnlyUsesIdentByImmutRef(c, name) && exprOnlyUsesIdentByImmutRef(t, name) && exprOnlyUsesIdentByImmutRef(e, name);
			case EExt(REStructEnumMatch(subj, arms)):
				if (!exprOnlyUsesIdentByImmutRef(subj, name)) return false;
				for (a in arms) {
					var shadowed = false;
					for (f in a.fields) {
						if (f.bind == name) {
							shadowed = true;
							break;
						}
					}
					if (!shadowed && !exprOnlyUsesIdentByImmutRef(a.value, name)) return false;
				}
				true;
			case EExt(REMatchArm(subj, arms)):
				if (!exprOnlyUsesIdentByImmutRef(subj, name)) return false;
				for (a in arms) {
					var binds:Array<String> = [];
					collectPatternBindings(a.pat, binds);
					var shadowed = false;
					for (bn in binds) {
						if (bn == name) {
							shadowed = true;
							break;
						}
					}
					if (!shadowed) {
						if (a.guard != null && !exprOnlyUsesIdentByImmutRef(a.guard, name)) return false;
						if (!exprOnlyUsesIdentByImmutRef(a.value, name)) return false;
					}
				}
				true;
			case EArrayLit(es) | ETupleLit(es):
				for (el in es) {
					if (!exprOnlyUsesIdentByImmutRef(el, name)) return false;
				}
				true;
			case EIndex(a, idx): exprOnlyUsesIdentByImmutRef(a, name) && exprOnlyUsesIdentByImmutRef(idx, name);
			case EBlockExpr(stmts, tail):
				var shadowed = false;
				for (st in stmts) {
					switch (st) {
						case SLocal(localName, _, _, init, _):
							if (init != null && !exprOnlyUsesIdentByImmutRef(init, name)) return false;
							if (localName == name) {
								shadowed = true;
								break;
							}
						case _:
							if (!stmtOnlyUsesIdentByImmutRef(st, name)) return false;
					}
				}
				if (shadowed) true else (tail == null || exprOnlyUsesIdentByImmutRef(tail, name));
			case EExt(REBlockUnit(stmts)):
				stmtsOnlyUseIdentByImmutRef(stmts, name);
			case _: false;
		};
	}

	static function stmtsOnlyUseIdentByImmutRef(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		name:String
	):Bool {
		for (st in stmts) {
			switch (st) {
				case SLocal(localName, _, _, init, _):
					if (init != null && !exprOnlyUsesIdentByImmutRef(init, name)) return false;
					if (localName == name) return true;
				case _:
					if (!stmtOnlyUsesIdentByImmutRef(st, name)) return false;
			}
		}
		return true;
	}

	static function stmtOnlyUsesIdentByImmutRef(
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):Bool {
		return switch (stmt) {
			case SLocal(_, _, _, init, _):
				init == null || exprOnlyUsesIdentByImmutRef(init, name);
			case SAssign(target, _, value, _):
				!isRootIdent(target, name)
					&& exprOnlyUsesIdentByImmutRef(target, name)
					&& exprOnlyUsesIdentByImmutRef(value, name);
			case SExpr(e, _):
				exprOnlyUsesIdentByImmutRef(e, name);
			case SIf(c, thenB, elseB, _):
				exprOnlyUsesIdentByImmutRef(c, name)
					&& stmtsOnlyUseIdentByImmutRef(thenB, name)
					&& (elseB == null || stmtsOnlyUseIdentByImmutRef(elseB, name));
			case SWhile(c, body, _):
				exprOnlyUsesIdentByImmutRef(c, name) && stmtsOnlyUseIdentByImmutRef(body, name);
			case SDoWhile(body, c, _):
				stmtsOnlyUseIdentByImmutRef(body, name) && exprOnlyUsesIdentByImmutRef(c, name);
			case SBlock(inner, _):
				stmtsOnlyUseIdentByImmutRef(inner, name);
			case SReturn(v, _):
				v == null || exprOnlyUsesIdentByImmutRef(v, name);
			case SComment(_) | SBreak(_) | SContinue(_):
				true;
			case SExt(RSExprTail(e)):
				exprOnlyUsesIdentByImmutRef(e, name);
			case _:
				false;
		};
	}

	static function isStrCmpExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		if (e.ty != null) {
			switch (e.ty) {
				case TTyScalar(TSString): return true;
				case TTyNamed(_, "String", []): return true;
				case TTyExt(RTRef(_, _, TTyScalar(TSString) | TTyNamed("str", _, []) | TTyNamed(_, "String", []))): return true;
				case _:
			}
		}
		return switch (e.kind) {
			case ELit(TLString(_)): true;
			case EExt(REPathCall(segs, _)) if (segs.length == 3 && segs[0] == "crate" && segs[1] == "boring_rt" && (segs[2] == "str_substring" || segs[2] == "str_char_at" || segs[2] == "str_substring_view" || segs[2] == "str_char_at_view")): true;
			case _: false;
		};
	}

	static function printStrRefArg(
		ctx:RustPrintContext,
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		printed:String
	):String {
		switch (expr.kind) {
			case ELit(TLString(v)):
				return escapeRustString(v);
			case ECall(TCTMethod(r, "to_string"), []) if (switch (r.kind) { case ELit(TLString(_)): true; case _: false; }):
				return printRootExpr(ctx, r);
			case EExt(REPathCall(segs, innerArgs)) if (segs.length == 3 && segs[0] == "crate" && segs[1] == "boring_rt" && (segs[2] == "str_substring" || segs[2] == "str_char_at")):
				var viewName = segs[2] == "str_substring" ? "str_substring_view" : "str_char_at_view";
				return printExprExt(ctx, REPathCall(["crate", "boring_rt", viewName], innerArgs), expr.ty);
			case ECall(TCTStaticMethod("Type", "enum_constructor"), [e0]):
				return "(" + printRootExpr(ctx, e0) + ").__enum_constructor_str()";
			case EExt(REClone(inner)) if (isDirectPlaceExpr(inner) && !hasBoxedSelfField(ctx, inner) && (switch (inner.kind) { case EField(_, _) | EIndex(_, _) | EIdent(_): true; case _: false; })):
				return switch (inner.kind) {
					case EIdent(staticName) if (ctx.lazyLockStatics.exists(staticName)):
						"&*(" + printLValueExpr(ctx, inner) + ")";
					case _:
						"&(" + printLValueExpr(ctx, inner) + ")";
				};
			case EField(_, _) | EIndex(_, _) | EIdent(_) if (isDirectPlaceExpr(expr) && !hasBoxedSelfField(ctx, expr) && StringTools.endsWith(printed, ".clone()")):
				var stripped = printed.substr(0, printed.length - ".clone()".length);
				return switch (expr.kind) {
					case EIdent(staticName) if (ctx.lazyLockStatics.exists(staticName)):
						"&*(" + stripped + ")";
					case _:
						"&(" + stripped + ")";
				};
			case EIdent(staticName) if (ctx.lazyLockStatics.exists(staticName)):
				return "&*(" + printed + ")";
			case _:
		}
		return "&(" + printed + ")";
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
				case EExt(REDeref(inner)) | EExt(RERef(_, inner)) | EExt(REClone(inner)): cur = inner;
				case ECast(inner, _, _) if (isSameNamedStructCast(inner, cur.ty)): cur = inner;
				case _: return false;
			}
		}
	}

	public static function exprMutatesIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String, ?mutSelfMap:Map<String, Bool>):Bool {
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
			case EExt(REBlockUnit(stmts)): RustPrinterStmt.stmtsMutateIdent(stmts, name, mutSelfMap);
			case EBlockExpr(stmts, tail):
				RustPrinterStmt.stmtsMutateIdent(stmts, name, mutSelfMap) || (tail != null && exprMutatesIdent(tail, name, mutSelfMap));
			case ECall(target, args):
				var tMut = switch (target) {
					case TCTMethod(r, mn):
						(isRootIdent(r, name) && brbr.targets.rust.passes.RustMutInferPass.isAnyMutSelfMethodName(mn, mutSelfMap))
							|| exprMutatesIdent(r, name, mutSelfMap);
					case TCTClosure(c): exprMutatesIdent(c, name, mutSelfMap);
					case _: false;
				};
				if (tMut) return true;
				for (a in args) if (exprMutatesIdent(a, name, mutSelfMap)) return true;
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
			case ELambda(ps, _, body):
				var sh = false;
				for (p in ps) if (p.name == name) { sh = true; break; }
				sh ? false : switch (body) {
					case TLBExpr(b): exprMutatesIdent(b, name);
					case TLBBlock(ss): RustPrinterStmt.stmtsMutateIdent(ss, name);
				};
			case EExt(REMoveClosure(ps, _, ss)) | EExt(REBorrowClosure(ps, _, ss)):
				var sh = false;
				for (p in ps) if (p.name == name) { sh = true; break; }
				!sh && RustPrinterStmt.stmtsMutateIdent(ss, name);
			case EExt(REStaticMutexSet(_, v)): exprMutatesIdent(v, name);
			case EExt(REUnsafe(ss)): RustPrinterStmt.stmtsMutateIdent(ss, name);
			case _: false;
		};
	}
}
