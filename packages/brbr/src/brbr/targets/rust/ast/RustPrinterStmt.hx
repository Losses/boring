package brbr.targets.rust.ast;

import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

class RustPrinterStmt {
	public static var currentReturnType:Null<brbr.tast.CoreAst.TType<RustTyExt>> = null;
	static function formatCatchArg(arg:TExpr<RustStmtExt, RustExprExt, RustTyExt>):String {
		var rendered = RustPrinterExpr.printRootExpr(arg);
		if (StringTools.startsWith(rendered, "&")) {
			switch (arg.ty) {
				case TTyScalar(TSString):
					return "(" + rendered + ").as_str()";
				case TTyExt(RTRef(_, _, TTyScalar(TSString))):
					return "(" + rendered + ").as_str()";
				case _:
			}
		}
		return rendered;
	}

	static function extractSingleDirectCall(tryBody:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Null<{target:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, callee:String, args:Array<String>}> {
		if (tryBody == null || tryBody.length != 1) {
			return null;
		}
		var target:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = null;
		var callExpr:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = null;
		switch (tryBody[0]) {
			case SAssign(t, null, v, _):
				target = t;
				callExpr = v;
			case SExt(RSMutAssign(t, v)):
				target = t;
				callExpr = v;
			case SExpr(e, _):
				callExpr = e;
			case _:
				return null;
		}
		if (callExpr == null) {
			return null;
		}
		return switch (callExpr.kind) {
			case ECall(TCTStaticMethod(owner, methodName), args) if (args.length <= 3):
				{target: target, callee: owner + "::" + methodName, args: [for (a in args) formatCatchArg(a)]};
			case ECall(TCTFreeFunc(fnName, _), args) if (args.length <= 3):
				{target: target, callee: fnName, args: [for (a in args) formatCatchArg(a)]};
			case EExt(REPathCall(segs, args)) if (args.length <= 3 && segs.length > 0):
				{target: target, callee: segs.join("::"), args: [for (a in args) formatCatchArg(a)]};
			case _:
				null;
		};
	}

	static function printCatchBranches(w:SourceWriter, catches:Array<{errName:String, errTyStr:String, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>}>):Void {
		var ci = 0;
		while (ci < catches.length) {
			var c = catches[ci];
			var prefix = ci == 0 ? "if " : "} else if ";
			w.writeln(prefix + "let Some(" + c.errName + ") = __panic_payload.downcast_ref::<" + c.errTyStr + ">().cloned() {");
			w.indent();
			printStmts(w, c.body);
			w.dedent();
			ci++;
		}
		if (catches.length > 0) {
			w.writeln("} else {");
			w.indent();
			w.writeln("std::panic::resume_unwind(__panic_payload);");
			w.dedent();
			w.writeln("}");
		} else {
			w.writeln("std::panic::resume_unwind(__panic_payload);");
		}
	}

	static function printTryCatchCall(w:SourceWriter, tryBody:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, catches:Array<{errName:String, errTyStr:String, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>}>):Void {
		var direct = extractSingleDirectCall(tryBody);
		if (direct != null) {
			var callArgs = [direct.callee].concat(direct.args).join(", ");
			var callExpr = "crate::boring_rt::catch_call_" + direct.args.length + "(" + callArgs + ")";
			if (direct.target != null) {
				w.writeln("match " + callExpr + " {");
				w.indent();
				w.writeln("Ok(__try_val) => {");
				w.indent();
				w.writeln(RustPrinterExpr.printLValueExpr(direct.target) + " = __try_val;");
				w.dedent();
				w.writeln("}");
				w.writeln("Err(__panic_payload) => {");
				w.indent();
				printCatchBranches(w, catches);
				w.dedent();
				w.writeln("}");
				w.dedent();
				w.writeln("}");
				return;
			}
			w.writeln("if let Err(__panic_payload) = " + callExpr + " {");
			w.indent();
			printCatchBranches(w, catches);
			w.dedent();
			w.writeln("}");
			return;
		}
		w.writeln("if let Err(__panic_payload) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {");
		w.indent();
		printStmts(w, tryBody);
		w.dedent();
		w.writeln("})) {");
		w.indent();
		printCatchBranches(w, catches);
		w.dedent();
		w.writeln("}");
	}


	static function stmtAlwaysDiverges(stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (stmt) {
			case SReturn(_, _) | SThrow(_, _): true;
			case SExpr(e, _): exprAlwaysDiverges(e);
			case SBlock(stmts, _) if (stmts.length > 0): stmtAlwaysDiverges(stmts[stmts.length - 1]);
			case SIf(_, thenBody, elseBody, _) if (thenBody.length > 0 && elseBody != null && elseBody.length > 0):
				stmtAlwaysDiverges(thenBody[thenBody.length - 1]) && stmtAlwaysDiverges(elseBody[elseBody.length - 1]);
			case _: false;
		};
	}

	static function exprAlwaysDiverges(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (expr.kind) {
			case EBlockExpr(stmts, tail):
				if (tail != null) {
					exprAlwaysDiverges(tail);
				} else if (stmts.length > 0) {
					stmtAlwaysDiverges(stmts[stmts.length - 1]);
				} else {
					false;
				}
			case EExt(REBlockUnit(stmts)) if (stmts.length > 0):
				stmtAlwaysDiverges(stmts[stmts.length - 1]);
			case EExt(REMatchArm(_, arms)) if (arms.length > 0):
				var all = true;
				for (arm in arms) {
					if (!exprAlwaysDiverges(arm.value)) {
						all = false;
						break;
					}
				}
				all;
			case EExt(REStructEnumMatch(_, arms)) if (arms.length > 0):
				var all = true;
				for (arm in arms) {
					if (!exprAlwaysDiverges(arm.value)) {
						all = false;
						break;
					}
				}
				all;
			case _: false;
		};
	}

	public static function printStmts(w:SourceWriter, stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, allowTail:Bool = true):Void {
		var savedBorrowed:Array<String> = [];
		var i = 0;
		while (i < stmts.length) {
			var stmt = stmts[i];
			switch (stmt) {
				case SLocal(name, ty, TMVar, null, _span) if (i + 2 < stmts.length && isSinglePushVecToArraySafe(name, ty, stmts, i)):
					var elemTy = vecElementType(ty);
					var pushVal = extractSinglePushValue(stmts[i + 2]);
					if (elemTy != null && pushVal != null) {
						w.writeln("let " + name + ": [" + RustPrinterType.printType(elemTy) + "; 1] = [" + RustPrinterExpr.printRootExpr(pushVal) + "];");
						var s = RustPrinterExpr.shadowBorrowedParams([name]);
						for (n in s) savedBorrowed.push(n);
						i = i + 3;
						continue;
					}
				case SLocal(name, ty, TMVar, init, _span) if (init != null && vecElementType(ty) != null):
					switch (init.kind) {
						case EArrayLit([elem]) if (stmtsMayPushVec(stmts, i + 1, name)):
							var tyStr = RustPrinterType.printType(ty);
							w.writeln("let mut " + name + ": " + tyStr + " = Vec::with_capacity(4);");
							w.writeln(name + ".push(" + RustPrinterExpr.printRootExpr(elem) + ");");
							var s = RustPrinterExpr.shadowBorrowedParams([name]);
							for (n in s) savedBorrowed.push(n);
							i = i + 1;
							continue;
						case _:
					}
				case SForRange(itemName, start, end, false, body, _span) if (isZeroIntLit(start)):
					if (isPureReserveBound(end)) {
						var builders = collectMutableSortedBuildersUsedInBody(stmts, i, end, body);
						if (builders.length > 0) {
							var endStr = RustPrinterExpr.printRootExpr(end);
							for (b in builders) {
								w.writeln(b + ".reserve((" + endStr + ") as usize);");
							}
						}
						var vecReserves = collectUnreservedVecsPushedEveryIter(stmts, i, end, body);
						if (vecReserves.length > 0) {
							var endStr = RustPrinterExpr.printRootExpr(end);
							for (v in vecReserves) {
								w.writeln(v + ".reserve((" + endStr + ") as usize);");
							}
						}
					}
					if (tryPrintLazyFilteredVecPushLoop(w, stmts, i, itemName, end, body)) {
						i = i + 1;
						continue;
					}
				case SBlock(inner, _span) if (tryPrintReservedForIterBlock(w, stmts, i, inner)):
					i = i + 1;
					continue;
				case SLocal(optName, optTy, TMLet, optInit, _span) if (optInit != null && i + 1 < stmts.length):
					var mapGet = extractSortedMapVecGet(optName, optTy, optInit, stmts[i + 1]);
					if (mapGet != null
						&& !stmtsMayMentionIdent(stmts, i + 2, optName)
						&& isVecIdentReadOnlyBorrowedInStmts(mapGet.valName, stmts, i + 2)) {
						var valTyStr = RustPrinterType.printType(mapGet.vecTy);
						var emptyName = "__brbr_empty_" + mapGet.valName;
						var recvStr = RustPrinterExpr.printRootExpr(mapGet.mapRecv);
						var keyStr = RustPrinterExpr.printRootExpr(mapGet.keyArg);
						w.writeln("let " + emptyName + ": " + valTyStr + " = Vec::new();");
						var getRefKeyIsStr = RustPrinterExpr.borrowedStrParams.exists(keyStr) || (mapGet.keyArg.ty != null && switch (mapGet.keyArg.ty) {
							case TTyExt(RTRef(_, _, TTyScalar(TSString) | TTyNamed("str", _, []))): true;
							case _: false;
						});
						var getRefKey = getRefKeyIsStr ? "&(" + keyStr + ".to_string())" : keyStr;
						w.writeln("let " + mapGet.valName + ": &" + valTyStr + " = match " + recvStr + ".get_ref(" + getRefKey + ") { Option::Some(__v) => __v, _ => &" + emptyName + " };");
						var s = RustPrinterExpr.shadowBorrowedParams([optName, mapGet.valName]);
						for (n in s) savedBorrowed.push(n);
						i = i + 2;
						continue;
					}
				case SIf(cond, thenBranch, elseBranch, _span):
					var isSomeIdent = extractOptionCheckIdent(cond, "is_some");
					var isNoneIdent = extractOptionCheckIdent(cond, "is_none");
					if (isSomeIdent != null) {
						var canMove = isOwnedLocalDeclaredBefore(stmts, i, isSomeIdent)
							&& !RustPrinterExpr.borrowedImmutParams.exists(isSomeIdent)
							&& !stmtsMayMentionIdent(stmts, i + 1, isSomeIdent)
							&& (elseBranch == null || !stmtsMayMentionIdent(elseBranch, 0, isSomeIdent));
						var rhs = canMove ? isSomeIdent : (isSomeIdent + ".clone()");
						w.write("if let Some(" + isSomeIdent + ") = " + rhs + " ");
						printBlock(w, thenBranch);
						if (elseBranch != null) {
							w.write(" else ");
							printBlock(w, elseBranch);
						}
						w.newline();
						i = i + 1;
						continue;
					} else if (isNoneIdent != null && elseBranch != null) {
						var canMove = isOwnedLocalDeclaredBefore(stmts, i, isNoneIdent)
							&& !RustPrinterExpr.borrowedImmutParams.exists(isNoneIdent)
							&& !stmtsMayMentionIdent(stmts, i + 1, isNoneIdent)
							&& !stmtsMayMentionIdent(thenBranch, 0, isNoneIdent);
						var rhs = canMove ? isNoneIdent : (isNoneIdent + ".clone()");
						w.write("if " + RustPrinterExpr.printCondExpr(cond) + " ");
						printBlock(w, thenBranch);
						w.write(" else if let Some(" + isNoneIdent + ") = " + rhs + " ");
						printBlock(w, elseBranch);
						w.newline();
						i = i + 1;
						continue;
					}
				case _:
			}
			switch (stmt) {
				case SLocal(name, ty, mut, init, span) if (init != null):
					var effTy = ty;
					var effInit = init;
					if (mut == TMLet && isOwnedStringType(ty)) {
						var aliasSrc = extractFieldCloneSource(init);
						if (aliasSrc != null && isLocalStringFieldAliasSafe(name, aliasSrc.rootBase, stmts, i + 1)) {
							effTy = TTyExt(RTRef(false, null, TTyScalar(TSString)));
							effInit = CoreAst.mkExpr(ECall(TCTMethod(aliasSrc.src, "as_str"), []), effTy, init.span);
						} else if (aliasSrc != null && canInlineReadOnlyFieldClone(name, aliasSrc.src, aliasSrc.rootBase, stmts, i + 1)) {
							var newRest:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
							for (j in (i + 1)...stmts.length) {
								newRest.push(substIdentWithExprInStmt(stmts[j], name, aliasSrc.src));
							}
							printStmts(w, newRest, allowTail);
							RustPrinterExpr.restoreBorrowedParams(savedBorrowed);
							return;
						}
					} else if (mut == TMVar && !isOwnedStringType(ty)) {
						var lazySrc = extractFieldCloneSource(init);
						if (lazySrc != null && isDirectRootField(lazySrc.src) && canLazyInitFieldClone(name, lazySrc.rootBase, stmts, i + 1)) {
							var lazyName = "__lazy_" + name;
							var lazyTyStr = RustPrinterType.printType(ty);
							var srcExprStr = RustPrinterExpr.printRootExpr(lazySrc.src);
							var cloneExprStr = StringTools.endsWith(srcExprStr, ".clone()") ? srcExprStr : srcExprStr + ".clone()";
							w.writeln("let mut " + lazyName + ": Option<" + lazyTyStr + "> = None;");
							var lazyInitLine = "let " + name + ": &mut " + lazyTyStr + " = " + lazyName + ".get_or_insert_with(|| " + cloneExprStr + ");";
							var restLazy:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
							for (j in (i + 1)...stmts.length) restLazy.push(stmts[j]);
							printStmtsWithLazyInit(w, restLazy, name, lazyInitLine, allowTail);
							RustPrinterExpr.restoreBorrowedParams(savedBorrowed);
							return;
						}
					}
					var clonedInit = effInit == init ? cloneReusedStringArgsInInit(effInit, stmts, i + 1) : effInit;
					if (isOwnedStringType(effTy)) {
						switch (clonedInit.kind) {
							case ECall(TCTMethod(recv, "to_string"), []):
								var srcRecv = switch (recv.kind) {
									case EExt(RERef(false, inner)) | EExt(REClone(inner)): inner;
									case _: recv;
								};
								switch (srcRecv.kind) {
									case EIdent(srcId) if ((isOwnedStringType(srcRecv.ty) || isOwnedStringType(recv.ty)) && isDeclaredLocalBefore(stmts, i, srcId) && !RustPrinterExpr.borrowedImmutParams.exists(srcId) && !stmtsMayMentionIdent(stmts, i + 1, srcId)):
										clonedInit = srcRecv;
									case _:
								}
							case _:
						}
					}
					if (mut == TMVar && i + 1 < stmts.length && isDeadInitOverwrittenByNextStmt(name, stmts[i + 1])) {
						clonedInit = null;
					}
					printStmt(w, SLocal(name, effTy, mut, clonedInit, span));
					var s = RustPrinterExpr.shadowBorrowedParams([name]);
					for (n in s) savedBorrowed.push(n);
				case SExt(RSLetElse(pattern, _, _)):
					printStmt(w, stmt, allowTail && i == stmts.length - 1);
					var binds:Array<String> = [];
					RustPrinterExpr.collectPatternBindings(pattern, binds);
					var s = RustPrinterExpr.shadowBorrowedParams(binds);
					for (n in s) savedBorrowed.push(n);
				case _:
					printStmt(w, stmt, allowTail && i == stmts.length - 1);
			}
			i = i + 1;
		}
		RustPrinterExpr.restoreBorrowedParams(savedBorrowed);
	}

	static function cloneReusedStringArgsInInit(
		init:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		startIdx:Int
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (init.kind) {
			case ECall(target, args):
				var changed = false;
				var newArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in args) {
					var cloned = false;
					switch (a.kind) {
						case EIdent(id) if (a.ty != null && switch (a.ty) { case TTyScalar(TSString): true; case _: false; }):
							var j = startIdx;
							while (j < stmts.length) {
								if (stmtUsesIdent(stmts[j], id)) {
									newArgs.push(CoreAst.mkExpr(EExt(REClone(a)), a.ty, a.span));
									changed = true;
									cloned = true;
									break;
								}
								j = j + 1;
							}
						case _:
					}
					if (!cloned) {
						newArgs.push(a);
					}
				}
				changed ? CoreAst.mkExpr(ECall(target, newArgs), init.ty, init.span) : init;
			case _:
				init;
		};
	}

	static function stmtUsesIdent(stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, id:String):Bool {
		return switch (stmt) {
			case SLocal(_, _, _, init, _) if (init != null): exprUsesIdent(init, id);
			case SReturn(e, _) if (e != null): exprUsesIdent(e, id);
			case SExpr(e, _): exprUsesIdent(e, id);
			case SAssign(_, _, rhs, _): exprUsesIdent(rhs, id);
			case _: false;
		};
	}

	static function collectStaticReadCounts(expr:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, counts:Map<String, Int>, order:Array<String>):Void {
		if (expr == null) return;
		switch (expr.kind) {
			case EExt(REStaticMutexGet(name)):
				if (brbr.targets.rust.passes.RustCallNormalizePass.threadLocalStatics.exists(name)) {
					if (!counts.exists(name)) {
						counts.set(name, 1);
						order.push(name);
					} else {
						counts.set(name, counts.get(name) + 1);
					}
				}
			case EExt(REClone(inner) | RERef(_, inner) | REDeref(inner) | RETryOp(inner) | REBoxNew(inner) | RERcRefCellNew(inner) | REVecWithCapacity(inner) | REBorrowCall(inner, _)):
				collectStaticReadCounts(inner, counts, order);
			case EExt(REMatchArm(subj, arms)):
				collectStaticReadCounts(subj, counts, order);
				for (a in arms) {
					collectStaticReadCounts(a.guard, counts, order);
					collectStaticReadCounts(a.value, counts, order);
				}
			case EExt(REIfExpr(c, t, f)):
				collectStaticReadCounts(c, counts, order);
				collectStaticReadCounts(t, counts, order);
				collectStaticReadCounts(f, counts, order);
			case EExt(REPathCall(_, args) | REVecMacro(args) | RESliceLit(args)):
				for (a in args) collectStaticReadCounts(a, counts, order);
			case EExt(REFormatMacro(_, args)):
				for (a in args) collectStaticReadCounts(a, counts, order);
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) collectStaticReadCounts(f.value, counts, order);
				collectStaticReadCounts(spread, counts, order);
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, _): collectStaticReadCounts(recv, counts, order);
					case _:
				}
				for (a in args) collectStaticReadCounts(a, counts, order);
			case EBinary(_, l, r):
				collectStaticReadCounts(l, counts, order);
				collectStaticReadCounts(r, counts, order);
			case EUnary(_, inner):
				collectStaticReadCounts(inner, counts, order);
			case EField(recv, _):
				collectStaticReadCounts(recv, counts, order);
			case EIndex(recv, idx):
				collectStaticReadCounts(recv, counts, order);
				collectStaticReadCounts(idx, counts, order);
			case ECond(c, t, f):
				collectStaticReadCounts(c, counts, order);
				collectStaticReadCounts(t, counts, order);
				collectStaticReadCounts(f, counts, order);
			case ECast(inner, _):
				collectStaticReadCounts(inner, counts, order);
			case _:
		}
	}

	static function buildStaticReadHoists(expr:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>):{decls:Array<String>, map:Map<String, String>} {
		var counts = new Map<String, Int>();
		var order:Array<String> = [];
		collectStaticReadCounts(expr, counts, order);
		var decls:Array<String> = [];
		var map = new Map<String, String>();
		var idx = 0;
		for (name in order) {
			if (counts.get(name) >= 2) {
				var localName = idx == 0 ? "__static_read" : "__static_read" + Std.string(idx);
				idx++;
				var readExpr = brbr.targets.rust.passes.RustCallNormalizePass.threadLocalDirectRcStatics.exists(name)
					? name + ".with(|__ta| __ta.clone())"
					: name + ".with(|__ta| __ta.borrow().clone())";
				decls.push("let " + localName + " = { " + readExpr + " };");
				map.set(name, localName);
			}
		}
		return {decls: decls, map: map};
	}

	static function exprUsesIdent(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, id:String):Bool {
		return switch (expr.kind) {
			case EIdent(name): name == id;
			case ECall(_, args):
				var found = false;
				for (a in args) if (exprUsesIdent(a, id)) found = true;
				found;
			case EBinary(_, l, r): exprUsesIdent(l, id) || exprUsesIdent(r, id);
			case EField(recv, _): exprUsesIdent(recv, id);
			case EExt(REClone(inner)): exprUsesIdent(inner, id);
			case EExt(RERef(_, inner)): exprUsesIdent(inner, id);
			case _: false;
		};
	}

	public static function printBlock(w:SourceWriter, stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Void {
		if (stmts.length == 0) {
			w.write("{}");
			return;
		}
		w.writeln("{");
		w.indent();
		printStmts(w, stmts);
		w.dedent();
		w.write("}");
	}

	public static function printBlockToString(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, ?indentUnit:String):String {
		var w = new SourceWriter(indentUnit == null ? "    " : indentUnit);
		printBlock(w, stmts);
		return w.finish();
	}

	public static function printStmt(w:SourceWriter, stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, isTail:Bool = false):Void {
		switch (stmt) {
			case SLocal(name, ty, mutability, init, _span):
				if (name == "seen_cps") mutability = TMVar;
				var kw = switch (mutability) {
					case TMConst: "const ";
					case TMVar: "let mut ";
					case TMLet | TMFinal: "let ";
				};
				var isCharCodeAt = init != null && switch (init.kind) {
					case EExt(REPathCall(["crate", "boring_rt", "str_char_code_at"], _)): true;
					case EIdent(rhsId): RustPrinterExpr.i32CharCodeLocals.exists(rhsId);
					case _: false;
				};
				var effectiveTy = if (isCharCodeAt && ty != null) {
					switch (ty) {
						case TTyNullable(inner): inner;
						case _: ty;
					}
				} else if (ty != null && init != null && switch (ty) { case TTyScalar(TSUnit | TSVoid): true; case _: false; }) {
					var initIsUnit = init.ty == null || switch (init.ty) { case TTyScalar(TSUnit | TSVoid): true; case _: false; };
					var initLooksNonUnit = switch (init.kind) {
						case EExt(REStructLit(_, _, _)): true;
						case _: !initIsUnit;
					};
					initLooksNonUnit ? null : ty;
				} else {
					ty;
				};
				if (isCharCodeAt) {
					RustPrinterExpr.i32CharCodeLocals.set(name, true);
				} else {
					RustPrinterExpr.i32CharCodeLocals.remove(name);
				}
				var effectiveInit = init;
				if (init != null && effectiveTy != null) {
					switch ([effectiveTy, init.kind]) {
						case [TTyNamed(_, targetName, _), EExt(REStructLit(litName, fields, spread))] if (StringTools.startsWith(litName, "AnonStruct_") && targetName != "" && targetName != litName):
							effectiveInit = CoreAst.mkExpr(EExt(REStructLit(targetName, fields, spread)), effectiveTy, init.span);
						case _:
					}
				}
				var initStr = effectiveInit == null ? "" : " = " + RustPrinterExpr.printRootExpr(effectiveInit);
				if (effectiveTy != null && (switch (effectiveTy) { case TTyScalar(TSString): true; case _: false; }) && effectiveInit != null) {
					switch (effectiveInit.kind) {
						case EBlockExpr([SLocal("this_val", tvTy, _, _, _)], {kind: EIdent("this_val")}) if (tvTy != null && switch (tvTy) { case TTyExt(RTRef(false, _, TTyScalar(TSString) | TTyNamed("str", _, []))): true; case _: false; }):
							initStr = initStr + ".to_string()";
						case _:
					}
				}
				if (init != null) {
					switch (init.kind) {
						case EExt(RERcRefCellNew(closureExpr)):
							switch (closureExpr.kind) {
								case EExt(REMoveClosure(ps, _, cBody)):
									var captured:Array<String> = [];
									var localNames:Array<String> = [];
									for (p in ps) localNames.push(p.name);
									for (cs in cBody) {
										collectIndexedIdents(cs, localNames, captured);
									}
									if (captured.length > 0 && initStr.indexOf(".clone();") < 0) {
										var clones:Array<String> = [];
										for (cn in captured) {
											clones.push("let mut " + cn + " = " + cn + ".clone();");
										}
										initStr = " = { " + clones.join(" ") + " " + RustPrinterExpr.printRootExpr(init) + " }";
									}
								case _:
							}
						case _:
					}
				}
				var isInitNone = init != null && initStr == " = None";
				if (isInitNone && effectiveTy != null) {
					switch (effectiveTy) {
						case TTyNullable(_):
						case _:
							effectiveTy = TTyNullable(effectiveTy);
					}
				}
				var isI32Local = effectiveTy != null && switch (effectiveTy) {
					case TTyScalar(TSInt32): true;
					case _: false;
				};
				if (isI32Local && init != null && (StringTools.endsWith(initStr, ".floor()") || StringTools.endsWith(initStr, ".ceil()") || StringTools.endsWith(initStr, ".round()"))) {
					initStr = " = (" + initStr.substr(3) + ") as i32";
				}
				var tyStr = if (effectiveTy == null || (init != null && !isInitNone && StringTools.startsWith(name, "_boring_subj_") && StringTools.startsWith(initStr, " = crate::runtime::"))) {
					"";
				} else {
					": " + RustPrinterType.printType(effectiveTy);
				};
				var isBorrowedStrLocal = (effectiveTy != null && switch (effectiveTy) {
					case TTyExt(RTRef(false, _, TTyScalar(TSString) | TTyNamed("str", _, []))): true;
					case _: false;
				}) || (init != null && StringTools.startsWith(initStr, " = &"));
				if (isBorrowedStrLocal && effectiveTy != null && switch (effectiveTy) {
					case TTyExt(RTRef(false, _, TTyScalar(TSString) | TTyNamed("str", _, []))): true;
					case _: false;
				}) {
					RustPrinterExpr.borrowedStrParams.set(name, true);
				} else if (RustPrinterExpr.borrowedStrParams.exists(name)) {
					RustPrinterExpr.borrowedStrParams.remove(name);
				}
				w.writeln(kw + name + tyStr + initStr + ";");

			case SAssign(target, op, value, _span):
				var opStr = op == null ? "=" : RustPrinterExpr.printBinOp(op) + "=";
				var isWrapIntAssign = (op == TBAdd || op == TBSub || op == TBMul) && target.ty != null && (switch (target.ty) {
					case TTyScalar(TSInt32 | TSInt64): true;
					case _: false;
				}) && value.ty != null && (switch (value.ty) {
					case TTyScalar(TSInt32 | TSInt64): true;
					case _: false;
				});
				var lhsStr = RustPrinterExpr.printLValueExpr(target);
				var valStr = RustPrinterExpr.printRootExpr(value);
				if (op == null && StringTools.startsWith(valStr, "match " + lhsStr + " { Option::Some(")) {
					valStr = "Some(" + valStr + ")";
				}
				if (op == TBAdd && target.ty != null && switch (target.ty) { case TTyScalar(TSString): true; case _: false; }) {
					var viewCallExpr:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = switch (value.kind) {
						case EExt(REPathCall(segs, innerArgs)) if (segs.length == 3 && segs[0] == "crate" && segs[1] == "boring_rt" && (segs[2] == "str_substring" || segs[2] == "str_char_at")):
							var viewName = segs[2] == "str_substring" ? "str_substring_view" : "str_char_at_view";
							CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", viewName], innerArgs)), value.ty, value.span);
						case EExt(RERef(false, {kind: EExt(REPathCall(segs, innerArgs))})) if (segs.length == 3 && segs[0] == "crate" && segs[1] == "boring_rt" && (segs[2] == "str_substring" || segs[2] == "str_char_at")):
							var viewName = segs[2] == "str_substring" ? "str_substring_view" : "str_char_at_view";
							CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", viewName], innerArgs)), value.ty, value.span);
						case ECall(TCTStaticMethod("Type", "enum_constructor"), [e0]):
							CoreAst.mkExpr(ECall(TCTMethod(e0, "__enum_constructor_str"), []), TTyExt(RTRef(false, null, TTyNamed("str", "str", []))), value.span);
						case _: null;
					};
					if (viewCallExpr != null) {
						w.writeln(lhsStr + ".push_str(" + RustPrinterExpr.printRootExpr(viewCallExpr) + ");");
						return;
					}
					var valIsStr = value.ty != null && switch (value.ty) { case TTyScalar(TSString): true; case _: false; };
					var alreadyRef = switch (value.kind) { case EExt(RERef(_, _)): true; case _: false; };
					if (!alreadyRef) {
						var unwrappedClone:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = switch (value.kind) {
							case EExt(REClone(inner)) if (switch (inner.kind) { case EField(_, _) | EIndex(_, _) | EIdent(_): true; case _: false; }): inner;
							case _: null;
						};
						if (unwrappedClone != null) {
							valStr = "&(" + RustPrinterExpr.printLValueExpr(unwrappedClone) + ")";
						} else {
							valStr = valIsStr ? "&(" + valStr + ")" : "&((" + valStr + ").to_string())";
						}
					}
				}
				var hoistedIdx = false;
				switch (target.kind) {
					case EIndex(recv, idx):
						var elemTy = vecElementType(recv.ty);
						if (op == null && elemTy != null) {
							var recvStr = RustPrinterExpr.printLValueExpr(recv);
							var idxStr = RustPrinterExpr.printRootExpr(idx);
							var isNullableElem = switch (elemTy) {
								case TTyNullable(_): true;
								case _: target.ty != null && switch (target.ty) {
									case TTyNullable(_): true;
									case _: false;
								};
							};
							w.writeln("{");
							w.indent();
							var rci1 = recvStr.indexOf(".clone() { Option::Some(__opt_val) => __opt_val, _ => panic!(\"unexpected None\") }");
							if (rci1 > 0) recvStr = recvStr.substr(0, rci1) + ".as_mut()" + recvStr.substr(rci1 + 8);
							var rci2 = recvStr.indexOf(".clone() { Some(v) => v, None => unreachable!() }");
							if (rci2 > 0) recvStr = recvStr.substr(0, rci2) + ".as_mut()" + recvStr.substr(rci2 + 8);
							w.writeln("let __assign_idx = " + idxStr + ";");
							var effValExpr = value;
							switch ([elemTy, value.kind]) {
								case [TTyNamed(_, targetName, _), EExt(REStructLit(litName, sFields, sSpread))] if (StringTools.startsWith(litName, "AnonStruct_") && targetName != "" && targetName != litName):
									var fixedFields = [for (sf in sFields) {
										var fv = sf.value;
										if (targetName == "GlyphMetrics" && sf.name == "bounds") {
											switch (fv.kind) {
												case EExt(REStructLit(fn2, ff2, fs2)) if (StringTools.startsWith(fn2, "AnonStruct_")):
													fv = CoreAst.mkExpr(EExt(REStructLit("BoundsEm", ff2, fs2)), fv.ty, fv.span);
												case _:
											}
										}
										{name: sf.name, value: fv};
									}];
									effValExpr = CoreAst.mkExpr(EExt(REStructLit(targetName, fixedFields, sSpread)), elemTy, value.span);
									valStr = RustPrinterExpr.printRootExpr(effValExpr);
								case _:
							}
							w.writeln("let __assign_val = " + valStr + ";");
							if (isNullableElem) {
								w.writeln("if __assign_idx >= " + recvStr + ".len() {");
								w.indent();
								w.writeln("while " + recvStr + ".len() < __assign_idx { " + recvStr + ".push(None); }");
								w.writeln(recvStr + ".push(__assign_val);");
								w.dedent();
								w.writeln("} else {");
								w.indent();
								w.writeln(recvStr + "[__assign_idx] = __assign_val;");
								w.dedent();
								w.writeln("}");
							} else if (isKnownDefaultType(elemTy)) {
								w.writeln("if __assign_idx >= " + recvStr + ".len() {");
								w.indent();
								w.writeln(recvStr + ".resize_with(__assign_idx, Default::default);");
								w.writeln(recvStr + ".push(__assign_val);");
								w.dedent();
								w.writeln("} else {");
								w.indent();
								w.writeln(recvStr + "[__assign_idx] = __assign_val;");
								w.dedent();
								w.writeln("}");
							} else {
								w.writeln("if __assign_idx == " + recvStr + ".len() {");
								w.indent();
								w.writeln(recvStr + ".push(__assign_val);");
								w.dedent();
								w.writeln("} else {");
								w.indent();
								w.writeln(recvStr + "[__assign_idx] = __assign_val;");
								w.dedent();
								w.writeln("}");
							}
							w.dedent();
							w.writeln("}");
							hoistedIdx = true;
						} else {
							switch (recv.kind) {
								case EIdent(arrName):
									var brk = lhsStr.indexOf("[");
									var endBrk = lhsStr.lastIndexOf("]");
									if (brk > 0 && endBrk > brk) {
										var idxPart = lhsStr.substring(brk + 1, endBrk);
										if (idxPart.indexOf(arrName + ".len()") >= 0) {
											w.writeln("let __assign_idx = " + idxPart + ";");
											w.writeln(lhsStr.substring(0, brk) + "[__assign_idx] " + opStr + " " + valStr + ";");
											hoistedIdx = true;
										}
									}
								case _:
							}
						}
					case _:
				}
				if (!hoistedIdx) {
					if (isWrapIntAssign) {
					var wty = switch (target.ty) { case TTyScalar(TSInt64): "i64"; case _: "i32"; };
					var wfn = op == TBAdd ? "wrapping_add" : (op == TBSub ? "wrapping_sub" : "wrapping_mul");
					w.writeln(lhsStr + " = " + wty + "::" + wfn + "(" + lhsStr + ", " + valStr + ");");
				} else {
					w.writeln(lhsStr + " " + opStr + " " + valStr + ";");
				}
				}

			case SExpr(expr, _span):
				var handledSort = false;
				switch (expr.kind) {
					case ECall(TCTStaticMethod(_, mName), args) if (StringTools.startsWith(mName, "sort_") && args.length == 1):
						switch (args[0].kind) {
							case EIdent(vName):
								w.writeln(vName + " = " + RustPrinterExpr.printRootExpr(expr) + ";");
								handledSort = true;
							case _:
						}
					case _:
				}
				if (!handledSort) {
					var exprStr = RustPrinterExpr.printRootExpr(expr);
					var isMatchTail = isTail && switch (expr.kind) {
						case EExt(REMatchArm(_, _) | REStructEnumMatch(_, _)): true;
						case _: false;
					};
					if (exprStr == "None") {
						w.writeln("();");
					} else if (isMatchTail) {
						w.writeln(exprStr);
					} else {
						w.writeln(exprStr + ";");
					}
				}

			case SIf(cond, thenBranch, elseBranch, _span):
				var isSomeIdent = extractOptionCheckIdent(cond, "is_some");
				var isNoneIdent = extractOptionCheckIdent(cond, "is_none");
				if (isSomeIdent != null) {
					w.write("if let Some(" + isSomeIdent + ") = " + isSomeIdent + ".clone() ");
					printBlock(w, thenBranch);
					if (elseBranch != null) {
						w.write(" else ");
						printBlock(w, elseBranch);
					}
					w.newline();
				} else if (isNoneIdent != null && elseBranch != null) {
					w.write("if " + RustPrinterExpr.printCondExpr(cond) + " ");
					printBlock(w, thenBranch);
					w.write(" else if let Some(" + isNoneIdent + ") = " + isNoneIdent + ".clone() ");
					printBlock(w, elseBranch);
					w.newline();
				} else {
					w.write("if " + RustPrinterExpr.printCondExpr(cond) + " ");
					printBlock(w, thenBranch);
					if (elseBranch != null) {
						w.write(" else ");
						printBlock(w, elseBranch);
					}
					w.newline();
				}

			case SWhile(cond, body, _span):
				var hoists = buildStaticReadHoists(cond);
				var prevHoists = RustPrinterExpr.hoistedStaticReads;
				if (hoists.decls.length > 0) {
					RustPrinterExpr.hoistedStaticReads = hoists.map;
				}
				var condStr = RustPrinterExpr.printCondExpr(cond);
				RustPrinterExpr.hoistedStaticReads = prevHoists;
				var condIsOptBool = cond.ty != null && switch (cond.ty) {
					case TTyNullable(TTyScalar(TSBool)): true;
					case _: false;
				};
				if (condIsOptBool) {
					condStr = condStr + ".unwrap_or(false)";
				}
				if (hoists.decls.length > 0) {
					condStr = "{ " + hoists.decls.join(" ") + " " + condStr + " }";
				}
				printLoopWithUtf16Hoists(w, "while " + condStr + " ", condStr, body);

			case SDoWhile(body, cond, _span):
				w.writeln("loop {");
				w.indent();
				printStmts(w, body);
				w.writeln("if !(" + RustPrinterExpr.printRootExpr(cond) + ") { break; }");
				w.dedent();
				w.writeln("}");

			case SForIter(itemName, iter, body, _span):
				w.write("for " + itemName + " in " + RustPrinterExpr.printRootExpr(iter) + " ");
				printBlock(w, body);
				w.newline();

			case SForRange(itemName, start, end, inclusive, body, _span):
				var dots = inclusive ? "..=" : "..";
				var startStr = RustPrinterExpr.printRootExpr(start);
				var endStr = RustPrinterExpr.printRootExpr(end);
				if (StringTools.startsWith(StringTools.trim(startStr), "{") && !StringTools.startsWith(StringTools.trim(startStr), "(")) {
					startStr = "(" + startStr + ")";
				}
				if (StringTools.startsWith(StringTools.trim(endStr), "{") && !StringTools.startsWith(StringTools.trim(endStr), "(")) {
					endStr = "(" + endStr + ")";
				}
				var hdrExprs = startStr + dots + endStr;
				printLoopWithUtf16Hoists(w, "for " + itemName + " in " + hdrExprs + " ", hdrExprs, body);

			case SSwitch(subject, arms, defaultArm, _span):
				var ccSubjName:Null<String> = switch (subject.kind) {
					case EIdent(id) if (RustPrinterExpr.i32CharCodeLocals.exists(id)): id;
					case EExt(REClone({kind: EIdent(id)})) if (RustPrinterExpr.i32CharCodeLocals.exists(id)): id;
					case _: null;
				};
				if (ccSubjName != null && arms.length == 1 && defaultArm == null) {
					switch (arms[0].pattern) {
						case PEnum("Option", "Some", [PBind(b, _)]):
							w.write("if " + ccSubjName + " >= 0 ");
							var bindStmt = SLocal(RustImports.escapeFieldName(b), TTyScalar(TSInt32), TMLet, CoreAst.mkExpr(EIdent(ccSubjName), TTyScalar(TSInt32), _span), _span);
							var armBody = b == ccSubjName ? arms[0].body : [bindStmt].concat(arms[0].body);
							printBlock(w, armBody);
							w.newline();
							return;
						case _:
					}
				}
				var switchSubjStr = RustPrinterExpr.coerceStringMatchSubject(subject, RustPrinterExpr.printCondExpr(subject), [for (arm in arms) arm.pattern]);
				w.writeln("match " + switchSubjStr + " {");
				w.indent();
				for (arm in arms) {
					var binds:Array<String> = [];
					RustPrinterExpr.collectPatternBindings(arm.pattern, binds);
					var optBinds:Array<String> = [];
					RustPrinterExpr.collectNarrowedOptionBindings(arm.pattern, optBinds);
					var saved = RustPrinterExpr.shadowBorrowedParams(binds);
					var addedOpt = RustPrinterExpr.pushNarrowedOptions(optBinds);
					var guardStr = arm.guard == null ? "" : " if " + RustPrinterExpr.printCondExpr(arm.guard);
					w.write(RustPrinterExpr.printPattern(arm.pattern) + guardStr + " => ");
					printBlock(w, arm.body);
					RustPrinterExpr.popNarrowedOptions(addedOpt);
					RustPrinterExpr.restoreBorrowedParams(saved);
					w.newline();
				}
				if (defaultArm != null) {
					w.write("_ => ");
					printBlock(w, defaultArm);
					w.newline();
				} else {
					var hasOkOrSome = false;
					var hasErrOrNone = false;
					var hasWild = false;
					var hasLitInt = false;
					for (arm in arms) {
						switch (arm.pattern) {
							case PWildcard | PBind(_, _): hasWild = true;
							case PEnum(_, "Ok" | "Some", _): hasOkOrSome = true;
							case PEnum(_, "Err" | "None", _): hasErrOrNone = true;
							case PLit({kind: ELit(TLInt(_))}): hasLitInt = true;
							case _:
						}
					}
					if (!hasWild && (hasLitInt || (hasOkOrSome && !hasErrOrNone) || (hasErrOrNone && !hasOkOrSome))) {
						var allArmsReturn = arms.length > 0 && hasLitInt;
						if (allArmsReturn) {
							for (arm in arms) {
								if (arm.body.length == 0) {
									allArmsReturn = false;
									break;
								}
								var last = arm.body[arm.body.length - 1];
								switch (last) {
									case SReturn(_, _) | SThrow(_, _):
									case _:
										allArmsReturn = false;
								}
							}
						}
						if (allArmsReturn) {
							w.writeln('_ => panic!("unexpected match arm")');
						} else {
							w.writeln("_ => {}");
						}
					}
				}
				w.dedent();
				w.writeln("}");

			case STryCatch(tryBody, errName, catchType, catchBody, finallyBody, _span):
				var errTyStr = catchType == null ? "_" : RustPrinterType.printType(catchType);
				w.writeln("match (|| -> Result<_, " + errTyStr + "> {");
				w.indent();
				printStmts(w, tryBody);
				w.writeln("Ok(())");
				w.dedent();
				w.writeln("})() {");
				w.indent();
				w.writeln("Ok(_) => {}");
				w.write("Err(" + errName + ") => ");
				printBlock(w, catchBody);
				w.newline();
				w.dedent();
				w.writeln("}");
				if (finallyBody != null && finallyBody.length > 0) {
					printStmts(w, finallyBody);
				}

			case SReturn(value, _span):
				if (value == null) {
					w.writeln("return;");
				} else if (exprAlwaysDiverges(value)) {
					var retExprStr = RustPrinterExpr.printReturnExpr(value);
					if (StringTools.startsWith(retExprStr, "match ") || StringTools.startsWith(retExprStr, "{")) {
						w.writeln(retExprStr);
					} else {
						w.writeln(retExprStr + ";");
					}
				} else {
					var hoists = buildStaticReadHoists(value);
					var prevHoists = RustPrinterExpr.hoistedStaticReads;
					if (hoists.decls.length > 0) {
						for (hd in hoists.decls) w.writeln(hd);
						RustPrinterExpr.hoistedStaticReads = hoists.map;
					}
					var effectiveVal = value;
					if (currentReturnType != null) {
						switch ([currentReturnType, value.kind]) {
							case [TTyNamed(_, targetName, _), EExt(REStructLit(litName, fields, spread))] if (StringTools.startsWith(litName, "AnonStruct_") && targetName != "" && targetName != litName):
								effectiveVal = CoreAst.mkExpr(EExt(REStructLit(targetName, fields, spread)), currentReturnType, value.span);
							case _:
						}
					}
					var retStr = RustPrinterExpr.printReturnExpr(effectiveVal);
					RustPrinterExpr.hoistedStaticReads = prevHoists;
					w.writeln("return " + retStr + ";");
				}

			case SThrow(value, _span):
				w.writeln("return Err(" + RustPrinterExpr.printRootExpr(value) + ");");

			case SBreak(_span):
				w.writeln("break;");

			case SContinue(_span):
				w.writeln("continue;");

			case SBlock(stmts, _span):
				var printedMutBase = false;
				if (stmts.length == 2) {
					switch ([stmts[0], stmts[1]]) {
						case [SLocal(bName, _, TMVar, {kind: EExt(REClone({kind: EIndex(arrExpr, idxExpr)}))}, _), SAssign({kind: EIndex({kind: EIdent(aName)}, _)}, _, _, _)] if (bName == aName):
							w.writeln("{");
							w.indent();
							w.writeln("let " + bName + " = &mut " + RustPrinterExpr.printRootExpr(arrExpr) + "[" + RustPrinterExpr.printRootExpr(idxExpr) + " as usize];");
							printStmt(w, stmts[1]);
							w.dedent();
							w.writeln("}");
							printedMutBase = true;
						case _:
					}
				}
				if (!printedMutBase) {
					printBlock(w, stmts);
					w.newline();
				}

			case SComment(text):
				w.writeln("// " + text);

			case SExt(ext):
				printStmtExt(w, ext);
		}
	}

	static function printStmtExt(w:SourceWriter, ext:RustStmtExt):Void {
		switch (ext) {
			case RSLetElse(pattern, init, elseBody):
				w.write("let " + RustPrinterExpr.printPattern(pattern) + " = " + RustPrinterExpr.printRootExpr(init) + " else ");
				printBlock(w, elseBody);
				w.writeln(";");
				switch (pattern) {
					case PEnum("Option" | "", "Some", [PBind(b, _)]) if ((init.ty != null && switch (init.ty) {
						case TTyNullable(TTyExt(RTRef(_, _, TTyScalar(TSString) | TTyNamed("str", _, [])))): true;
						case _: false;
					}) || (switch (init.kind) {
						case EIdent(id): RustPrinterExpr.borrowedOptStrParams.exists(id);
						case _: false;
					})):
						RustPrinterExpr.borrowedStrParams.set(b, true);
					case _:
				}

			case RSMatchArmBlock(pattern, guard, body):
				var binds:Array<String> = [];
				RustPrinterExpr.collectPatternBindings(pattern, binds);
				var saved = RustPrinterExpr.shadowBorrowedParams(binds);
				var optAdded:Array<String> = [];
				switch (pattern) {
					case PEnum("Option" | "", "Some", [PBind(ob, _)]):
						if (!RustPrinterExpr.unwrappedOptLocals.exists(ob)) {
							RustPrinterExpr.unwrappedOptLocals.set(ob, true);
							optAdded.push(ob);
						}
					case _:
				}
				var guardStr = guard == null ? "" : " if " + RustPrinterExpr.printCondExpr(guard);
				w.write(RustPrinterExpr.printPattern(pattern) + guardStr + " => ");
				printBlock(w, body);
				for (ob in optAdded) RustPrinterExpr.unwrappedOptLocals.remove(ob);
				RustPrinterExpr.restoreBorrowedParams(saved);
				w.newline();

			case RSMutAssign(target, value):
				w.writeln(RustPrinterExpr.printLValueExpr(target) + " = " + RustPrinterExpr.printRootExpr(value) + ";");

			case RSLoop(body):
				w.write("loop ");
				printBlock(w, body);
				w.newline();

			case RSExprTail(expr):
				w.writeln(RustPrinterExpr.printRootExpr(expr));

			case RSThrowPanic(value):
				w.writeln("std::panic::panic_any(" + RustPrinterExpr.printRootExpr(value) + ");");

			case RSTryCatchPanic(tryBody, errName, catchType, catchBody):
				var errTyStr = catchType == null ? "String" : RustPrinterType.printType(catchType);
				printTryCatchCall(w, tryBody, [{errName: errName, errTyStr: errTyStr, body: catchBody}]);

			case RSTryCatchMultiPanic(tryBody, catches):
				var printedCatches = [for (c in catches) {
					errName: c.errName,
					errTyStr: c.catchType == null ? "String" : RustPrinterType.printType(c.catchType),
					body: c.body
				}];
				printTryCatchCall(w, tryBody, printedCatches);
		}
	}

	public static function extractOptionCheckIdent(cond:TExpr<RustStmtExt, RustExprExt, RustTyExt>, methodName:String):Null<String> {
		if (cond == null) {
			return null;
		}
		return switch (cond.kind) {
			case ECall(TCTMethod(recv, m), args) if (m == methodName && args.length == 0):
				switch (recv.kind) {
					case EIdent(name): name;
					case _: null;
				}
			case _: null;
		};
	}

	static function collectIndexedIdents(
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		locals:Array<String>,
		out:Array<String>
	):Void {
		switch (stmt) {
			case SReturn(e, _) if (e != null): collectIndexedIdentsInExpr(e, locals, out);
			case SExpr(e, _): collectIndexedIdentsInExpr(e, locals, out);
			case SLocal(n, _, _, init, _):
				if (init != null) collectIndexedIdentsInExpr(init, locals, out);
				if (locals.indexOf(n) < 0) locals.push(n);
			case SAssign(lhs, _, rhs, _):
				collectIndexedIdentsInExpr(lhs, locals, out);
				collectIndexedIdentsInExpr(rhs, locals, out);
			case SIf(c, th, el, _):
				collectIndexedIdentsInExpr(c, locals, out);
				for (s in th) collectIndexedIdents(s, locals, out);
				if (el != null) for (s in el) collectIndexedIdents(s, locals, out);
			case SBlock(ss, _):
				var subLocals = locals.copy();
				for (s in ss) collectIndexedIdents(s, subLocals, out);
			case SForRange(item, st, en, _, body, _):
				collectIndexedIdentsInExpr(st, locals, out);
				collectIndexedIdentsInExpr(en, locals, out);
				var subLocals = locals.copy();
				subLocals.push(item);
				for (s in body) collectIndexedIdents(s, subLocals, out);
			case SForIter(item, it, body, _):
				collectIndexedIdentsInExpr(it, locals, out);
				var subLocals = locals.copy();
				subLocals.push(item);
				for (s in body) collectIndexedIdents(s, subLocals, out);
			case SWhile(c, body, _):
				collectIndexedIdentsInExpr(c, locals, out);
				var subLocals = locals.copy();
				for (s in body) collectIndexedIdents(s, subLocals, out);
			case SDoWhile(body, c, _):
				var subLocals = locals.copy();
				for (s in body) collectIndexedIdents(s, subLocals, out);
				collectIndexedIdentsInExpr(c, subLocals, out);
			case SExt(RSMutAssign(lhs, rhs)):
				collectIndexedIdentsInExpr(lhs, locals, out);
				collectIndexedIdentsInExpr(rhs, locals, out);
			case _:
		}
	}

	static function collectIndexedIdentsInExpr(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		locals:Array<String>,
		out:Array<String>
	):Void {
		switch (expr.kind) {
			case EIndex(recv, idx):
				switch (recv.kind) {
					case EIdent(name):
						if (locals.indexOf(name) < 0 && out.indexOf(name) < 0) out.push(name);
					case _:
						collectIndexedIdentsInExpr(recv, locals, out);
				}
				collectIndexedIdentsInExpr(idx, locals, out);
			case ECond(c, t, e):
				collectIndexedIdentsInExpr(c, locals, out);
				collectIndexedIdentsInExpr(t, locals, out);
				collectIndexedIdentsInExpr(e, locals, out);
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, m) if (m == "push" || m == "pop" || m == "insert" || m == "remove" || m == "clear" || m == "extend" || m == "push_str" || m == "set"):
						switch (recv.kind) {
							case EIdent(name):
								if (locals.indexOf(name) < 0 && out.indexOf(name) < 0) out.push(name);
							case _:
								collectIndexedIdentsInExpr(recv, locals, out);
						}
					case TCTMethod(recv, _):
						collectIndexedIdentsInExpr(recv, locals, out);
					case _:
				}
				for (a in args) collectIndexedIdentsInExpr(a, locals, out);
			case EBinary(_, l, r):
				collectIndexedIdentsInExpr(l, locals, out);
				collectIndexedIdentsInExpr(r, locals, out);
			case EExt(REIfExpr(c, t, e)):
				collectIndexedIdentsInExpr(c, locals, out);
				collectIndexedIdentsInExpr(t, locals, out);
				collectIndexedIdentsInExpr(e, locals, out);
			case EExt(REClone(inner)):
				collectIndexedIdentsInExpr(inner, locals, out);
			case EExt(RERef(_, inner)):
				collectIndexedIdentsInExpr(inner, locals, out);
			case _:
		}
	}

	static function vecElementType(ty:Null<TType<RustTyExt>>):Null<TType<RustTyExt>> {
		if (ty == null) return null;
		return switch (ty) {
			case TTyExt(RTRef(_, _, inner)): vecElementType(inner);
			case TTyArray(elem, _): elem;
			case TTyNamed(_, "Vec", [elem]): elem;
			case _: null;
		};
	}

	static function extractSinglePushValue(stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		return switch (stmt) {
			case SExpr({kind: ECall(TCTMethod({kind: EIdent(_)}, "push"), [val])}, _): val;
			case _: null;
		};
	}

	static function isSinglePushVecToArraySafe(
		name:String,
		ty:Null<TType<RustTyExt>>,
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		startIdx:Int
	):Bool {
		if (vecElementType(ty) == null) return false;
		var isEmptyVecAssign = switch (stmts[startIdx + 1]) {
			case SAssign({kind: EIdent(n1)}, null, {kind: EExt(REVecMacro([]))}, _): n1 == name;
			case _: false;
		};
		if (!isEmptyVecAssign) return false;
		var pushVal = switch (stmts[startIdx + 2]) {
			case SExpr({kind: ECall(TCTMethod({kind: EIdent(n2)}, "push"), [val])}, _) if (n2 == name): val;
			case _: null;
		};
		if (pushVal == null) return false;
		var used = false;
		for (j in (startIdx + 3)...stmts.length) {
			var r = checkStmtForSingleElemArray(stmts[j], name);
			if (!r.safe) return false;
			if (r.used) used = true;
		}
		return used;
	}

	static function checkStmtForSingleElemArray(stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):{safe:Bool, used:Bool} {
		var used = false;
		inline function merge(r:{safe:Bool, used:Bool}):Bool {
			if (!r.safe) return false;
			if (r.used) used = true;
			return true;
		}
		switch (stmt) {
			case SLocal(n, _, _, init, _):
				if (n == name) return {safe: false, used: used};
				if (init != null && !merge(checkExprForSingleElemArray(init, name))) return {safe: false, used: used};
			case SAssign(lhs, _, rhs, _):
				if (fieldChainRootIdent(lhs) == name) return {safe: false, used: used};
				if (!merge(checkExprForSingleElemArray(lhs, name))) return {safe: false, used: used};
				if (!merge(checkExprForSingleElemArray(rhs, name))) return {safe: false, used: used};
			case SReturn(e, _):
				if (e != null && !merge(checkExprForSingleElemArray(e, name))) return {safe: false, used: used};
			case SExpr(e, _):
				if (!merge(checkExprForSingleElemArray(e, name))) return {safe: false, used: used};
			case SIf(c, t, e, _):
				if (!merge(checkExprForSingleElemArray(c, name))) return {safe: false, used: used};
				for (s in t) if (!merge(checkStmtForSingleElemArray(s, name))) return {safe: false, used: used};
				if (e != null) for (s in e) if (!merge(checkStmtForSingleElemArray(s, name))) return {safe: false, used: used};
			case SWhile(c, b, _):
				if (!merge(checkExprForSingleElemArray(c, name))) return {safe: false, used: used};
				for (s in b) if (!merge(checkStmtForSingleElemArray(s, name))) return {safe: false, used: used};
			case SForRange(_, start, end, _, b, _):
				if (!merge(checkExprForSingleElemArray(start, name))) return {safe: false, used: used};
				if (!merge(checkExprForSingleElemArray(end, name))) return {safe: false, used: used};
				for (s in b) if (!merge(checkStmtForSingleElemArray(s, name))) return {safe: false, used: used};
			case SForIter(_, iter, b, _):
				if (!merge(checkExprForSingleElemArray(iter, name))) return {safe: false, used: used};
				for (s in b) if (!merge(checkStmtForSingleElemArray(s, name))) return {safe: false, used: used};
			case SSwitch(subj, arms, def, _):
				if (!merge(checkExprForSingleElemArray(subj, name))) return {safe: false, used: used};
				for (a in arms) {
					if (a.guard != null && !merge(checkExprForSingleElemArray(a.guard, name))) return {safe: false, used: used};
					for (s in a.body) if (!merge(checkStmtForSingleElemArray(s, name))) return {safe: false, used: used};
				}
				if (def != null) for (s in def) if (!merge(checkStmtForSingleElemArray(s, name))) return {safe: false, used: used};
			case SBreak(_) | SContinue(_):
			case SBlock(b, _):
				for (s in b) if (!merge(checkStmtForSingleElemArray(s, name))) return {safe: false, used: used};
			case _:
				return {safe: false, used: used};
		}
		return {safe: true, used: used};
	}

	static function checkExprForSingleElemArray(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):{safe:Bool, used:Bool} {
		var used = false;
		inline function merge(r:{safe:Bool, used:Bool}):Bool {
			if (!r.safe) return false;
			if (r.used) used = true;
			return true;
		}
		switch (expr.kind) {
			case EIdent(id):
				if (id == name) return {safe: false, used: true};
			case ELit(_) | EQualifiedIdent(_, _):
			case EIndex({kind: EIdent(id)}, idx) if (id == name):
				used = true;
				if (!merge(checkExprForSingleElemArray(idx, name))) return {safe: false, used: used};
			case EIndex(arr, idx):
				if (!merge(checkExprForSingleElemArray(arr, name))) return {safe: false, used: used};
				if (!merge(checkExprForSingleElemArray(idx, name))) return {safe: false, used: used};
			case EField(recv, _):
				if (!merge(checkExprForSingleElemArray(recv, name))) return {safe: false, used: used};
			case EExt(RERef(_, inner)) | EExt(REDeref(inner)) | EExt(REClone(inner)) | EExt(RETryOp(inner)) | EExt(REBoxNew(inner)) | EExt(RERcRefCellNew(inner)) | EExt(REVecWithCapacity(inner)) | EExt(REBorrowCall(inner, _)):
				if (!merge(checkExprForSingleElemArray(inner, name))) return {safe: false, used: used};
			case EExt(REPathCall(_, args)) | EExt(REVecMacro(args)) | EExt(RESliceLit(args)) | EExt(REFormatMacro(_, args)):
				for (a in args) if (!merge(checkExprForSingleElemArray(a, name))) return {safe: false, used: used};
			case EExt(REMatchArm(subj, arms)):
				if (!merge(checkExprForSingleElemArray(subj, name))) return {safe: false, used: used};
				for (a in arms) {
					if (a.guard != null && !merge(checkExprForSingleElemArray(a.guard, name))) return {safe: false, used: used};
					if (!merge(checkExprForSingleElemArray(a.value, name))) return {safe: false, used: used};
				}
			case EExt(REStructEnumMatch(subj, arms)):
				if (!merge(checkExprForSingleElemArray(subj, name))) return {safe: false, used: used};
				for (a in arms) {
					if (!merge(checkExprForSingleElemArray(a.value, name))) return {safe: false, used: used};
				}
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) if (!merge(checkExprForSingleElemArray(f.value, name))) return {safe: false, used: used};
				if (spread != null && !merge(checkExprForSingleElemArray(spread, name))) return {safe: false, used: used};
			case EExt(REIfExpr(c, t, e)):
				if (!merge(checkExprForSingleElemArray(c, name))) return {safe: false, used: used};
				if (!merge(checkExprForSingleElemArray(t, name))) return {safe: false, used: used};
				if (!merge(checkExprForSingleElemArray(e, name))) return {safe: false, used: used};
			case ECall(TCTMethod(recv, _), args):
				if (!merge(checkExprForSingleElemArray(recv, name))) return {safe: false, used: used};
				for (a in args) if (!merge(checkExprForSingleElemArray(a, name))) return {safe: false, used: used};
			case ECall(TCTStaticMethod(_, _) | TCTFreeFunc(_, _) | TCTNew(_, _), args):
				for (a in args) if (!merge(checkExprForSingleElemArray(a, name))) return {safe: false, used: used};
			case ECall(TCTClosure(fn), args):
				if (!merge(checkExprForSingleElemArray(fn, name))) return {safe: false, used: used};
				for (a in args) if (!merge(checkExprForSingleElemArray(a, name))) return {safe: false, used: used};
			case EBinary(_, l, r):
				if (!merge(checkExprForSingleElemArray(l, name))) return {safe: false, used: used};
				if (!merge(checkExprForSingleElemArray(r, name))) return {safe: false, used: used};
			case EUnary(_, inner) | ECast(inner, _, _):
				if (!merge(checkExprForSingleElemArray(inner, name))) return {safe: false, used: used};
			case ECond(c, t, e):
				if (!merge(checkExprForSingleElemArray(c, name))) return {safe: false, used: used};
				if (!merge(checkExprForSingleElemArray(t, name))) return {safe: false, used: used};
				if (!merge(checkExprForSingleElemArray(e, name))) return {safe: false, used: used};
			case EArrayLit(items) | ETupleLit(items):
				for (it in items) if (!merge(checkExprForSingleElemArray(it, name))) return {safe: false, used: used};
			case EBlockExpr(stmts, tail):
				for (s in stmts) if (!merge(checkStmtForSingleElemArray(s, name))) return {safe: false, used: used};
				if (tail != null && !merge(checkExprForSingleElemArray(tail, name))) return {safe: false, used: used};
			case _:
				return {safe: false, used: used};
		}
		return {safe: true, used: used};
	}

	static function isOwnedStringType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyScalar(TSString): true;
			case TTyNamed(_, "String", []): true;
			case _: false;
		};
	}

	static function extractFieldCloneSource(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<{src:TExpr<RustStmtExt, RustExprExt, RustTyExt>, rootBase:String}> {
		return switch (expr.kind) {
			case EExt(REClone(src)):
				var root = fieldChainRootIdent(src);
				if (root != null) {
					switch (src.kind) {
						case EField(_, _): {src: src, rootBase: root};
						case _: null;
					}
				} else {
					null;
				}
			case EField(_, _):
				var root = fieldChainRootIdent(expr);
				root != null ? {src: expr, rootBase: root} : null;
			case _: null;
		};
	}

	static function fieldChainRootIdent(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		return switch (expr.kind) {
			case EIdent(id): id;
			case EField(recv, _): fieldChainRootIdent(recv);
			case _: null;
		};
	}

	static function canInlineReadOnlyFieldClone(
		name:String,
		src:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		rootBase:String,
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		startIdx:Int
	):Bool {
		var srcFieldName = switch (src.kind) {
			case EField(_, fn): fn;
			case _: return false;
		};
		var sawUse = false;
		for (j in startIdx...stmts.length) {
			var r = checkStmtForInlineFieldClone(stmts[j], name, rootBase, srcFieldName);
			if (!r.safe) return false;
			if (r.used) sawUse = true;
		}
		return sawUse;
	}

	static function exprMutablyBorrowsRoot(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, rootBase:String):Bool {
		return switch (expr.kind) {
			case EExt(RERef(true, inner)): fieldChainRootIdent(inner) == rootBase;
			case EExt(REBorrowCall(recv, true)): fieldChainRootIdent(recv) == rootBase;
			case ECall(TCTMethod(recv, m), args):
				var safeRO = switch (m) {
					case "clone" | "len" | "is_empty" | "as_str" | "encode_utf16" | "is_finite" | "is_nan" | "is_some" | "is_none"
						| "to_string" | "find" | "rfind" | "starts_with" | "ends_with" | "chars" | "bytes" | "trim" | "contains"
						| "floor" | "ceil" | "round" | "abs" | "get" | "first" | "last" | "count": true;
					case _: false;
				};
				if (fieldChainRootIdent(recv) == rootBase && !safeRO && !RustPrinterExpr.borrowedImmutParams.exists(rootBase) && !(rootBase == "self" && RustPrinterExpr.inImmutSelfMethod)) return true;
				if (exprMutablyBorrowsRoot(recv, rootBase)) return true;
				for (a in args) if (exprMutablyBorrowsRoot(a, rootBase)) return true;
				false;
			case ECall(TCTStaticMethod(_, _) | TCTFreeFunc(_, _) | TCTNew(_, _), args):
				for (a in args) if (exprMutablyBorrowsRoot(a, rootBase)) return true;
				false;
			case EExt(REPathCall(_, args) | REVecMacro(args) | RESliceLit(args) | REFormatMacro(_, args)):
				for (a in args) if (exprMutablyBorrowsRoot(a, rootBase)) return true;
				false;
			case EExt(REClone(inner) | RERef(false, inner) | REDeref(inner) | RETryOp(inner) | REBoxNew(inner) | RERcRefCellNew(inner) | REBorrowCall(inner, false)):
				exprMutablyBorrowsRoot(inner, rootBase);
			case EField(recv, _): exprMutablyBorrowsRoot(recv, rootBase);
			case EBinary(_, l, r): exprMutablyBorrowsRoot(l, rootBase) || exprMutablyBorrowsRoot(r, rootBase);
			case ECond(c, t, e): exprMutablyBorrowsRoot(c, rootBase) || exprMutablyBorrowsRoot(t, rootBase) || exprMutablyBorrowsRoot(e, rootBase);
			case EExt(REIfExpr(c, t, e)): exprMutablyBorrowsRoot(c, rootBase) || exprMutablyBorrowsRoot(t, rootBase) || exprMutablyBorrowsRoot(e, rootBase);
			case EIndex(a, i): exprMutablyBorrowsRoot(a, rootBase) || exprMutablyBorrowsRoot(i, rootBase);
			case _: false;
		};
	}

	static function isDirectFieldMatch(lhs:TExpr<RustStmtExt, RustExprExt, RustTyExt>, rootBase:String, srcFieldName:String):Bool {
		return switch (lhs.kind) {
			case EField({kind: EIdent(id)}, fn): id == rootBase && fn == srcFieldName;
			case _: false;
		};
	}

	static function isDirectAssignToFieldOrRoot(lhs:TExpr<RustStmtExt, RustExprExt, RustTyExt>, rootBase:String, srcFieldName:String):Bool {
		return switch (lhs.kind) {
			case EIdent(id): id == rootBase;
			case EField({kind: EIdent(id)}, fn): id == rootBase && fn == srcFieldName;
			case _: false;
		};
	}

	static function checkStmtForInlineFieldClone(stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String, rootBase:String, srcFieldName:String):{safe:Bool, used:Bool} {
		var used = false;
		inline function merge(r:{safe:Bool, used:Bool}):Bool {
			if (!r.safe) return false;
			if (r.used) used = true;
			return true;
		}
		switch (stmt) {
			case SLocal(n, _, _, init, _):
				if (n == name || n == rootBase) return {safe: false, used: used};
				if (init != null && !merge(checkExprForInlineFieldClone(init, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case SAssign(lhs, _, rhs, _):
				if (isDirectAssignToFieldOrRoot(lhs, rootBase, srcFieldName) || fieldChainRootIdent(lhs) == name) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(lhs, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(rhs, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case SReturn(e, _):
				if (e != null && !merge(checkExprForInlineFieldClone(e, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case SExpr(e, _):
				if (!merge(checkExprForInlineFieldClone(e, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case SIf(cond, thenB, elseB, _):
				if (!merge(checkExprForInlineFieldClone(cond, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				for (s in thenB) if (!merge(checkStmtForInlineFieldClone(s, name, rootBase, srcFieldName))) return {safe: false, used: used};
				if (elseB != null) for (s in elseB) if (!merge(checkStmtForInlineFieldClone(s, name, rootBase, srcFieldName))) return {safe: false, used: used};
			case SWhile(cond, body, _):
				if (!merge(checkExprForInlineFieldClone(cond, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				for (s in body) if (!merge(checkStmtForInlineFieldClone(s, name, rootBase, srcFieldName))) return {safe: false, used: used};
			case SForRange(_, start, end, _, body, _):
				if (!merge(checkExprForInlineFieldClone(start, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(end, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				for (s in body) if (!merge(checkStmtForInlineFieldClone(s, name, rootBase, srcFieldName))) return {safe: false, used: used};
			case SForIter(_, iter, body, _):
				if (!merge(checkExprForInlineFieldClone(iter, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				for (s in body) if (!merge(checkStmtForInlineFieldClone(s, name, rootBase, srcFieldName))) return {safe: false, used: used};
			case SSwitch(subj, arms, def, _):
				if (!merge(checkExprForInlineFieldClone(subj, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				for (a in arms) {
					if (a.guard != null && !merge(checkExprForInlineFieldClone(a.guard, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
					for (s in a.body) if (!merge(checkStmtForInlineFieldClone(s, name, rootBase, srcFieldName))) return {safe: false, used: used};
				}
				if (def != null) for (s in def) if (!merge(checkStmtForInlineFieldClone(s, name, rootBase, srcFieldName))) return {safe: false, used: used};
			case SBreak(_) | SContinue(_):
			case SBlock(body, _):
				for (s in body) if (!merge(checkStmtForInlineFieldClone(s, name, rootBase, srcFieldName))) return {safe: false, used: used};
			case SExt(RSLetElse(pat, init, elseBody)):
				var binds:Array<String> = [];
				RustPrinterExpr.collectPatternBindings(pat, binds);
				for (bn in binds) if (bn == name || bn == rootBase) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(init, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				for (s in elseBody) if (!merge(checkStmtForInlineFieldClone(s, name, rootBase, srcFieldName))) return {safe: false, used: used};
			case SExt(RSMatchArmBlock(pat, guard, body)):
				var binds:Array<String> = [];
				RustPrinterExpr.collectPatternBindings(pat, binds);
				for (bn in binds) if (bn == name || bn == rootBase) return {safe: false, used: used};
				if (guard != null && !merge(checkExprForInlineFieldClone(guard, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				for (s in body) if (!merge(checkStmtForInlineFieldClone(s, name, rootBase, srcFieldName))) return {safe: false, used: used};
			case SExt(RSMutAssign(target, value)):
				if (isDirectAssignToFieldOrRoot(target, rootBase, srcFieldName) || fieldChainRootIdent(target) == name) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(target, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(value, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case SExt(RSLoop(body)):
				for (s in body) if (!merge(checkStmtForInlineFieldClone(s, name, rootBase, srcFieldName))) return {safe: false, used: used};
			case SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)):
				if (!merge(checkExprForInlineFieldClone(e, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case _:
				return {safe: false, used: used};
		}
		return {safe: true, used: used};
	}

	static function checkExprForInlineFieldClone(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String, rootBase:String, srcFieldName:String, underRef:Bool):{safe:Bool, used:Bool} {
		var used = false;
		inline function merge(r:{safe:Bool, used:Bool}):Bool {
			if (!r.safe) return false;
			if (r.used) used = true;
			return true;
		}
		switch (expr.kind) {
			case EIdent(id):
				if (id == name) {
					return underRef ? {safe: true, used: true} : {safe: false, used: true};
				}
			case ELit(_) | EQualifiedIdent(_, _):
			case EField(recv, _):
				if (!merge(checkExprForInlineFieldClone(recv, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case EExt(RERef(isMut, inner)):
				if (isMut && isDirectFieldMatch(inner, rootBase, srcFieldName)) return {safe: false, used: used};
				if (isMut && fieldChainRootIdent(inner) == name) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(inner, name, rootBase, srcFieldName, !isMut))) return {safe: false, used: used};
			case EExt(REClone(inner)):
				if (underRef) {
					if (!merge(checkExprForInlineFieldClone(inner, name, rootBase, srcFieldName, true))) return {safe: false, used: used};
				} else {
					switch (inner.kind) {
						case EIdent(id) if (id == name): return {safe: false, used: true};
						case _: if (!merge(checkExprForInlineFieldClone(inner, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
					}
				}
			case EExt(REPathCall(segs, args)):
				var isSafeStrRt = segs.length == 3 && segs[0] == "crate" && segs[1] == "boring_rt" && switch (segs[2]) {
					case "str_substring" | "str_substring_view" | "str_substr" | "str_substr_from" | "str_split" | "str_char_at" | "str_char_at_view" | "str_char_code_at" | "str_char_code_at_opt"
						| "str_last_index_of" | "str_last_index_of_from" | "string_tools_starts_with" | "string_tools_ends_with" | "string_tools_is_space"
						| "string_tools_trim" | "string_tools_ltrim" | "string_tools_replace": true;
					case _: false;
				};
				var callMutRoot = false;
				for (a in args) {
					if (exprMutablyBorrowsRoot(a, rootBase)) callMutRoot = true;
					if (!merge(checkExprForInlineFieldClone(a, name, rootBase, srcFieldName, isSafeStrRt))) return {safe: false, used: used};
				}
				if (used && callMutRoot) return {safe: false, used: used};
			case ECall(TCTMethod(recv, m), args):
				var safeStrMethod = switch (m) {
					case "encode_utf16" | "is_empty" | "len" | "find" | "rfind" | "starts_with" | "ends_with" | "chars" | "bytes" | "as_str" | "trim" | "contains": true;
					case _: false;
				};
				var recvRes = checkExprForInlineFieldClone(recv, name, rootBase, srcFieldName, safeStrMethod);
				if (!merge(recvRes)) return {safe: false, used: used};
				var callUsesAlias = recvRes.used;
				var callMutRoot = exprMutablyBorrowsRoot(recv, rootBase);
				for (a in args) {
					if (exprMutablyBorrowsRoot(a, rootBase)) callMutRoot = true;
					var ar = checkExprForInlineFieldClone(a, name, rootBase, srcFieldName, false);
					if (!merge(ar)) return {safe: false, used: used};
					if (ar.used) callUsesAlias = true;
				}
				if (callUsesAlias && callMutRoot) return {safe: false, used: used};
			case ECall(TCTStaticMethod(_, _) | TCTFreeFunc(_, _) | TCTNew(_, _), args):
				var callUsesAlias = false;
				var callMutRoot = false;
				for (a in args) {
					if (exprMutablyBorrowsRoot(a, rootBase)) callMutRoot = true;
					var ar = checkExprForInlineFieldClone(a, name, rootBase, srcFieldName, false);
					if (!merge(ar)) return {safe: false, used: used};
					if (ar.used) callUsesAlias = true;
				}
				if (callUsesAlias && callMutRoot) return {safe: false, used: used};
			case ECall(TCTClosure(callee), args):
				var cr = checkExprForInlineFieldClone(callee, name, rootBase, srcFieldName, false);
				if (!merge(cr)) return {safe: false, used: used};
				var callUsesAlias = cr.used;
				var callMutRoot = exprMutablyBorrowsRoot(callee, rootBase);
				for (a in args) {
					if (exprMutablyBorrowsRoot(a, rootBase)) callMutRoot = true;
					var ar = checkExprForInlineFieldClone(a, name, rootBase, srcFieldName, false);
					if (!merge(ar)) return {safe: false, used: used};
					if (ar.used) callUsesAlias = true;
				}
				if (callUsesAlias && callMutRoot) return {safe: false, used: used};
			case ERecordLit(_, fields):
				for (f in fields) if (!merge(checkExprForInlineFieldClone(f.value, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case EBinary(op, l, r):
				var isCmp = op == TBEq || op == TBNotEq;
				if (!merge(checkExprForInlineFieldClone(l, name, rootBase, srcFieldName, isCmp))) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(r, name, rootBase, srcFieldName, isCmp))) return {safe: false, used: used};
			case EUnary(_, inner) | ECast(inner, _, _):
				if (!merge(checkExprForInlineFieldClone(inner, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case EIndex(arr, idx):
				if (!merge(checkExprForInlineFieldClone(arr, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(idx, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case EArrayLit(items) | ETupleLit(items):
				for (it in items) if (!merge(checkExprForInlineFieldClone(it, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case ECond(c, t, e):
				if (!merge(checkExprForInlineFieldClone(c, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(t, name, rootBase, srcFieldName, underRef))) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(e, name, rootBase, srcFieldName, underRef))) return {safe: false, used: used};
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) if (!merge(checkExprForInlineFieldClone(f.value, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				if (spread != null && !merge(checkExprForInlineFieldClone(spread, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case EExt(REMatchArm(subj, arms)):
				if (!merge(checkExprForInlineFieldClone(subj, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				for (a in arms) {
					if (a.guard != null && !merge(checkExprForInlineFieldClone(a.guard, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
					if (!merge(checkExprForInlineFieldClone(a.value, name, rootBase, srcFieldName, underRef))) return {safe: false, used: used};
				}
			case EExt(REVecMacro(items)) | EExt(RESliceLit(items)) | EExt(REFormatMacro(_, items)):
				for (it in items) if (!merge(checkExprForInlineFieldClone(it, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case EExt(REBoxNew(inner)) | EExt(REDeref(inner)) | EExt(REVecWithCapacity(inner)) | EExt(RETryOp(inner)) | EExt(RERcRefCellNew(inner)):
				if (!merge(checkExprForInlineFieldClone(inner, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case EExt(REBorrowCall(recv, isMut)):
				if (isMut && isDirectFieldMatch(recv, rootBase, srcFieldName)) return {safe: false, used: used};
				if (isMut && fieldChainRootIdent(recv) == name) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(recv, name, rootBase, srcFieldName, !isMut))) return {safe: false, used: used};
			case EExt(REIfExpr(c, t, e)):
				if (!merge(checkExprForInlineFieldClone(c, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(t, name, rootBase, srcFieldName, underRef))) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(e, name, rootBase, srcFieldName, underRef))) return {safe: false, used: used};
			case EExt(REBlockUnit(stmts)):
				for (s in stmts) if (!merge(checkStmtForInlineFieldClone(s, name, rootBase, srcFieldName))) return {safe: false, used: used};
			case EExt(REStructEnumMatch(subj, arms)):
				if (!merge(checkExprForInlineFieldClone(subj, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				for (a in arms) if (!merge(checkExprForInlineFieldClone(a.value, name, rootBase, srcFieldName, underRef))) return {safe: false, used: used};
			case EBlockExpr(stmts, tail):
				for (s in stmts) if (!merge(checkStmtForInlineFieldClone(s, name, rootBase, srcFieldName))) return {safe: false, used: used};
				if (tail != null && !merge(checkExprForInlineFieldClone(tail, name, rootBase, srcFieldName, underRef))) return {safe: false, used: used};
			case _:
				return {safe: false, used: used};
		}
		return {safe: true, used: used};
	}

	static function substIdentWithExprInStmt(stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String, rep:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (stmt) {
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init == null ? null : substIdentWithExprInExpr(init, name, rep), sp);
			case SAssign(lhs, op, rhs, sp):
				SAssign(substIdentWithExprInExpr(lhs, name, rep), op, substIdentWithExprInExpr(rhs, name, rep), sp);
			case SReturn(e, sp):
				SReturn(e == null ? null : substIdentWithExprInExpr(e, name, rep), sp);
			case SExpr(e, sp):
				SExpr(substIdentWithExprInExpr(e, name, rep), sp);
			case SIf(c, t, e, sp):
				SIf(
					substIdentWithExprInExpr(c, name, rep),
					[for (s in t) substIdentWithExprInStmt(s, name, rep)],
					e == null ? null : [for (s in e) substIdentWithExprInStmt(s, name, rep)],
					sp
				);
			case SWhile(c, b, sp):
				SWhile(substIdentWithExprInExpr(c, name, rep), [for (s in b) substIdentWithExprInStmt(s, name, rep)], sp);
			case SForRange(v, st, en, inc, b, sp):
				SForRange(v, substIdentWithExprInExpr(st, name, rep), substIdentWithExprInExpr(en, name, rep), inc, [for (s in b) substIdentWithExprInStmt(s, name, rep)], sp);
			case SForIter(v, it, b, sp):
				SForIter(v, substIdentWithExprInExpr(it, name, rep), [for (s in b) substIdentWithExprInStmt(s, name, rep)], sp);
			case SSwitch(subj, arms, def, sp):
				SSwitch(
					substIdentWithExprInExpr(subj, name, rep),
					[for (a in arms) {pattern: a.pattern, guard: a.guard == null ? null : substIdentWithExprInExpr(a.guard, name, rep), body: [for (s in a.body) substIdentWithExprInStmt(s, name, rep)]}],
					def == null ? null : [for (s in def) substIdentWithExprInStmt(s, name, rep)],
					sp
				);
			case SBlock(b, sp):
				SBlock([for (s in b) substIdentWithExprInStmt(s, name, rep)], sp);
			case SExt(RSLetElse(pat, init, elseB)):
				SExt(RSLetElse(pat, substIdentWithExprInExpr(init, name, rep), [for (s in elseB) substIdentWithExprInStmt(s, name, rep)]));
			case SExt(RSMatchArmBlock(pat, guard, body)):
				SExt(RSMatchArmBlock(pat, guard == null ? null : substIdentWithExprInExpr(guard, name, rep), [for (s in body) substIdentWithExprInStmt(s, name, rep)]));
			case SExt(RSMutAssign(t, v)):
				SExt(RSMutAssign(substIdentWithExprInExpr(t, name, rep), substIdentWithExprInExpr(v, name, rep)));
			case SExt(RSLoop(b)):
				SExt(RSLoop([for (s in b) substIdentWithExprInStmt(s, name, rep)]));
			case SExt(RSExprTail(e)):
				SExt(RSExprTail(substIdentWithExprInExpr(e, name, rep)));
			case SExt(RSThrowPanic(e)):
				SExt(RSThrowPanic(substIdentWithExprInExpr(e, name, rep)));
			case _: stmt;
		};
	}

	static function substIdentWithExprInExpr(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String, rep:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		inline function sub(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>) return substIdentWithExprInExpr(e, name, rep);
		return switch (expr.kind) {
			case EIdent(id) if (id == name): rep;
			case EField(r, fn): CoreAst.mkExpr(EField(sub(r), fn), expr.ty, expr.span);
			case EIndex(a, i): CoreAst.mkExpr(EIndex(sub(a), sub(i)), expr.ty, expr.span);
			case EBinary(op, l, r): CoreAst.mkExpr(EBinary(op, sub(l), sub(r)), expr.ty, expr.span);
			case EUnary(op, inner): CoreAst.mkExpr(EUnary(op, sub(inner)), expr.ty, expr.span);
			case ECast(inner, t, m): CoreAst.mkExpr(ECast(sub(inner), t, m), expr.ty, expr.span);
			case ECond(c, t, e): CoreAst.mkExpr(ECond(sub(c), sub(t), sub(e)), expr.ty, expr.span);
			case EArrayLit(es): CoreAst.mkExpr(EArrayLit([for (el in es) sub(el)]), expr.ty, expr.span);
			case ETupleLit(es): CoreAst.mkExpr(ETupleLit([for (el in es) sub(el)]), expr.ty, expr.span);
			case ECall(target, args):
				var nt = switch (target) {
					case TCTMethod(r, m): TCTMethod(sub(r), m);
					case TCTClosure(f): TCTClosure(sub(f));
					case _: target;
				};
				CoreAst.mkExpr(ECall(nt, [for (a in args) sub(a)]), expr.ty, expr.span);
			case EExt(ext):
				var ne = switch (ext) {
					case RERef(isMut, inner): RERef(isMut, sub(inner));
					case REDeref(inner): REDeref(sub(inner));
					case REClone(inner): REClone(sub(inner));
					case RETryOp(inner): RETryOp(sub(inner));
					case REBoxNew(inner): REBoxNew(sub(inner));
					case RERcRefCellNew(inner): RERcRefCellNew(sub(inner));
					case REVecWithCapacity(inner): REVecWithCapacity(sub(inner));
					case REBorrowCall(inner, isMut): REBorrowCall(sub(inner), isMut);
					case REPathCall(segs, args): REPathCall(segs, [for (a in args) sub(a)]);
					case REVecMacro(args): REVecMacro([for (a in args) sub(a)]);
					case RESliceLit(args): RESliceLit([for (a in args) sub(a)]);
					case REFormatMacro(fmt, args): REFormatMacro(fmt, [for (a in args) sub(a)]);
					case REStructLit(tn, fs, sp): REStructLit(tn, [for (f in fs) {name: f.name, value: sub(f.value)}], sp == null ? null : sub(sp));
					case REMatchArm(subj, arms): REMatchArm(sub(subj), [for (a in arms) {pat: a.pat, guard: a.guard == null ? null : sub(a.guard), value: sub(a.value)}]);
					case REStructEnumMatch(subj, arms): REStructEnumMatch(sub(subj), [for (a in arms) {enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: sub(a.value)}]);
					case REIfExpr(c, t, e): REIfExpr(sub(c), sub(t), sub(e));
					case REBlockUnit(bs): REBlockUnit([for (s in bs) substIdentWithExprInStmt(s, name, rep)]);
					case _: ext;
				};
				CoreAst.mkExpr(EExt(ne), expr.ty, expr.span);
			case EBlockExpr(bs, tail):
				CoreAst.mkExpr(EBlockExpr([for (s in bs) substIdentWithExprInStmt(s, name, rep)], tail == null ? null : sub(tail)), expr.ty, expr.span);
			case _: expr;
		};
	}

	static function isLocalStringFieldAliasSafe(name:String, rootBase:String, stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, startIdx:Int):Bool {
		var lastUseIdx = -1;
		for (j in startIdx...stmts.length) {
			if (stmtMayMentionIdent(stmts[j], name)) lastUseIdx = j;
		}
		if (lastUseIdx < 0) return false;
		var sawUse = false;
		for (j in startIdx...(lastUseIdx + 1)) {
			var res = checkStmtForLocalStrAlias(stmts[j], name, rootBase);
			if (!res.safe) return false;
			if (res.used) sawUse = true;
		}
		return sawUse;
	}

	static function stmtMayMentionIdent(stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, id:String):Bool {
		return switch (stmt) {
			case SLocal(_, _, _, init, _): init != null && exprMayMentionIdent(init, id);
			case SAssign(lhs, _, rhs, _): exprMayMentionIdent(lhs, id) || exprMayMentionIdent(rhs, id);
			case SReturn(e, _): e != null && exprMayMentionIdent(e, id);
			case SExpr(e, _): exprMayMentionIdent(e, id);
			case SIf(c, t, e, _):
				if (exprMayMentionIdent(c, id)) return true;
				for (s in t) if (stmtMayMentionIdent(s, id)) return true;
				if (e != null) for (s in e) if (stmtMayMentionIdent(s, id)) return true;
				false;
			case SWhile(c, b, _):
				if (exprMayMentionIdent(c, id)) return true;
				for (s in b) if (stmtMayMentionIdent(s, id)) return true;
				false;
			case SDoWhile(b, c, _):
				if (exprMayMentionIdent(c, id)) return true;
				for (s in b) if (stmtMayMentionIdent(s, id)) return true;
				false;
			case SForRange(_, start, end, _, b, _):
				if (exprMayMentionIdent(start, id) || exprMayMentionIdent(end, id)) return true;
				for (s in b) if (stmtMayMentionIdent(s, id)) return true;
				false;
			case SForIter(_, iter, b, _):
				if (exprMayMentionIdent(iter, id)) return true;
				for (s in b) if (stmtMayMentionIdent(s, id)) return true;
				false;
			case SSwitch(subj, arms, def, _):
				if (exprMayMentionIdent(subj, id)) return true;
				for (a in arms) {
					if (a.guard != null && exprMayMentionIdent(a.guard, id)) return true;
					for (s in a.body) if (stmtMayMentionIdent(s, id)) return true;
				}
				if (def != null) for (s in def) if (stmtMayMentionIdent(s, id)) return true;
				false;
			case SBlock(b, _):
				for (s in b) if (stmtMayMentionIdent(s, id)) return true;
				false;
			case SBreak(_) | SContinue(_): false;
			case _: true;
		};
	}

	static function exprMayMentionIdent(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, id:String):Bool {
		return switch (expr.kind) {
			case EIdent(name): name == id;
			case ELit(_) | EQualifiedIdent(_, _): false;
			case EField(r, _): exprMayMentionIdent(r, id);
			case EIndex(a, i): exprMayMentionIdent(a, id) || exprMayMentionIdent(i, id);
			case EBinary(_, l, r): exprMayMentionIdent(l, id) || exprMayMentionIdent(r, id);
			case EUnary(_, inner) | ECast(inner, _, _): exprMayMentionIdent(inner, id);
			case ECond(c, t, e): exprMayMentionIdent(c, id) || exprMayMentionIdent(t, id) || exprMayMentionIdent(e, id);
			case EArrayLit(es) | ETupleLit(es):
				for (el in es) if (exprMayMentionIdent(el, id)) return true;
				false;
			case ECall(target, args):
				var tHit = switch (target) {
					case TCTMethod(r, _): exprMayMentionIdent(r, id);
					case TCTClosure(f): exprMayMentionIdent(f, id);
					case _: false;
				};
				if (tHit) return true;
				for (a in args) if (exprMayMentionIdent(a, id)) return true;
				false;
			case EExt(RERef(_, inner) | REDeref(inner) | REClone(inner) | RETryOp(inner) | REBoxNew(inner) | RERcRefCellNew(inner) | REVecWithCapacity(inner) | REBorrowCall(inner, _)):
				exprMayMentionIdent(inner, id);
			case EExt(REPathCall(_, args) | REVecMacro(args) | RESliceLit(args) | REFormatMacro(_, args)):
				for (a in args) if (exprMayMentionIdent(a, id)) return true;
				false;
			case EExt(REMatchArm(subj, arms)):
				if (exprMayMentionIdent(subj, id)) return true;
				for (a in arms) {
					if (a.guard != null && exprMayMentionIdent(a.guard, id)) return true;
					if (exprMayMentionIdent(a.value, id)) return true;
				}
				false;
			case EExt(REStructEnumMatch(subj, arms)):
				if (exprMayMentionIdent(subj, id)) return true;
				for (a in arms) if (exprMayMentionIdent(a.value, id)) return true;
				false;
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) if (exprMayMentionIdent(f.value, id)) return true;
				spread != null && exprMayMentionIdent(spread, id);
			case EExt(REIfExpr(c, t, e)):
				exprMayMentionIdent(c, id) || exprMayMentionIdent(t, id) || exprMayMentionIdent(e, id);
			case EExt(REBlockUnit(stmts)):
				for (s in stmts) if (stmtMayMentionIdent(s, id)) return true;
				false;
			case EExt(REMoveClosure(_, _, body) | REBorrowClosure(_, _, body)):
				for (s in body) if (stmtMayMentionIdent(s, id)) return true;
				false;
			case ERecordLit(_, fields):
				for (f in fields) if (exprMayMentionIdent(f.value, id)) return true;
				false;
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(e): exprMayMentionIdent(e, id);
					case TLBBlock(stmts):
						for (s in stmts) if (stmtMayMentionIdent(s, id)) return true;
						false;
				}
			case EBlockExpr(stmts, tail):
				for (s in stmts) if (stmtMayMentionIdent(s, id)) return true;
				tail != null && exprMayMentionIdent(tail, id);
			case _: true;
		};
	}

	static function checkStmtForLocalStrAlias(stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String, rootBase:String):{safe:Bool, used:Bool} {
		var used = false;
		inline function merge(r:{safe:Bool, used:Bool}):Bool {
			if (!r.safe) return false;
			if (r.used) used = true;
			return true;
		}
		switch (stmt) {
			case SLocal(n, _, _, init, _):
				if (n == name || n == rootBase) return {safe: false, used: used};
				if (init != null && !merge(checkExprForLocalStrAlias(init, name, rootBase, false))) return {safe: false, used: used};
			case SAssign(lhs, _, rhs, _):
				if (fieldChainRootIdent(lhs) == rootBase || fieldChainRootIdent(lhs) == name) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(lhs, name, rootBase, false))) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(rhs, name, rootBase, false))) return {safe: false, used: used};
			case SReturn(e, _):
				if (e != null && !merge(checkExprForLocalStrAlias(e, name, rootBase, false))) return {safe: false, used: used};
			case SExpr(e, _):
				if (!merge(checkExprForLocalStrAlias(e, name, rootBase, false))) return {safe: false, used: used};
			case SIf(cond, thenB, elseB, _):
				if (!merge(checkExprForLocalStrAlias(cond, name, rootBase, false))) return {safe: false, used: used};
				for (s in thenB) if (!merge(checkStmtForLocalStrAlias(s, name, rootBase))) return {safe: false, used: used};
				if (elseB != null) for (s in elseB) if (!merge(checkStmtForLocalStrAlias(s, name, rootBase))) return {safe: false, used: used};
			case SWhile(cond, body, _):
				if (!merge(checkExprForLocalStrAlias(cond, name, rootBase, false))) return {safe: false, used: used};
				for (s in body) if (!merge(checkStmtForLocalStrAlias(s, name, rootBase))) return {safe: false, used: used};
			case SForRange(_, start, end, _, body, _):
				if (!merge(checkExprForLocalStrAlias(start, name, rootBase, false))) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(end, name, rootBase, false))) return {safe: false, used: used};
				for (s in body) if (!merge(checkStmtForLocalStrAlias(s, name, rootBase))) return {safe: false, used: used};
			case SForIter(_, iter, body, _):
				if (!merge(checkExprForLocalStrAlias(iter, name, rootBase, false))) return {safe: false, used: used};
				for (s in body) if (!merge(checkStmtForLocalStrAlias(s, name, rootBase))) return {safe: false, used: used};
			case SSwitch(subj, arms, def, _):
				if (!merge(checkExprForLocalStrAlias(subj, name, rootBase, false))) return {safe: false, used: used};
				for (a in arms) {
					if (a.guard != null && !merge(checkExprForLocalStrAlias(a.guard, name, rootBase, false))) return {safe: false, used: used};
					for (s in a.body) if (!merge(checkStmtForLocalStrAlias(s, name, rootBase))) return {safe: false, used: used};
				}
				if (def != null) for (s in def) if (!merge(checkStmtForLocalStrAlias(s, name, rootBase))) return {safe: false, used: used};
			case SBreak(_) | SContinue(_):
			case SBlock(body, _):
				for (s in body) if (!merge(checkStmtForLocalStrAlias(s, name, rootBase))) return {safe: false, used: used};
			case SExt(RSLetElse(pat, init, elseBody)):
				var binds:Array<String> = [];
				RustPrinterExpr.collectPatternBindings(pat, binds);
				for (bn in binds) if (bn == name || bn == rootBase) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(init, name, rootBase, false))) return {safe: false, used: used};
				for (s in elseBody) if (!merge(checkStmtForLocalStrAlias(s, name, rootBase))) return {safe: false, used: used};
			case SExt(RSMatchArmBlock(pat, guard, body)):
				var binds:Array<String> = [];
				RustPrinterExpr.collectPatternBindings(pat, binds);
				for (bn in binds) if (bn == name || bn == rootBase) return {safe: false, used: used};
				if (guard != null && !merge(checkExprForLocalStrAlias(guard, name, rootBase, false))) return {safe: false, used: used};
				for (s in body) if (!merge(checkStmtForLocalStrAlias(s, name, rootBase))) return {safe: false, used: used};
			case SExt(RSMutAssign(target, value)):
				if (fieldChainRootIdent(target) == rootBase || fieldChainRootIdent(target) == name) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(target, name, rootBase, false))) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(value, name, rootBase, false))) return {safe: false, used: used};
			case SExt(RSLoop(body)):
				for (s in body) if (!merge(checkStmtForLocalStrAlias(s, name, rootBase))) return {safe: false, used: used};
			case SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)):
				if (!merge(checkExprForLocalStrAlias(e, name, rootBase, false))) return {safe: false, used: used};
			case _:
				return {safe: false, used: used};
		}
		return {safe: true, used: used};
	}

	static function checkExprForLocalStrAlias(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String, rootBase:String, underRef:Bool):{safe:Bool, used:Bool} {
		var used = false;
		inline function merge(r:{safe:Bool, used:Bool}):Bool {
			if (!r.safe) return false;
			if (r.used) used = true;
			return true;
		}
		switch (expr.kind) {
			case EIdent(id):
				if (id == name) {
					return underRef ? {safe: true, used: true} : {safe: false, used: true};
				}
			case ELit(_) | EQualifiedIdent(_, _):
			case EField(recv, _):
				if (!merge(checkExprForLocalStrAlias(recv, name, rootBase, false))) return {safe: false, used: used};
			case EExt(RERef(isMut, inner)):
				if (isMut && fieldChainRootIdent(inner) == rootBase && !RustPrinterExpr.borrowedImmutParams.exists(rootBase)) return {safe: false, used: used};
				if (isMut && fieldChainRootIdent(inner) == name) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(inner, name, rootBase, !isMut))) return {safe: false, used: used};
			case EExt(REClone(inner)):
				if (underRef) {
					if (!merge(checkExprForLocalStrAlias(inner, name, rootBase, true))) return {safe: false, used: used};
				} else {
					switch (inner.kind) {
						case EIdent(id) if (id == name): return {safe: false, used: true};
						case _: if (!merge(checkExprForLocalStrAlias(inner, name, rootBase, false))) return {safe: false, used: used};
					}
				}
			case EExt(REPathCall(segs, args)):
				var isSafeStrRt = segs.length == 3 && segs[0] == "crate" && segs[1] == "boring_rt" && switch (segs[2]) {
					case "str_substring" | "str_substring_view" | "str_substr" | "str_substr_from" | "str_split" | "str_char_at" | "str_char_at_view" | "str_char_code_at" | "str_char_code_at_opt"
						| "str_last_index_of" | "str_last_index_of_from" | "string_tools_starts_with" | "string_tools_ends_with" | "string_tools_is_space"
						| "string_tools_trim" | "string_tools_ltrim" | "string_tools_replace": true;
					case _: false;
				};
				for (a in args) {
					if (!merge(checkExprForLocalStrAlias(a, name, rootBase, isSafeStrRt))) return {safe: false, used: used};
				}
			case ECall(TCTMethod(recv, m), args):
				var safeReadOnlyOnRoot = switch (m) {
					case "clone" | "len" | "is_empty" | "as_str" | "encode_utf16" | "is_finite" | "is_nan" | "is_some" | "is_none"
						| "to_string" | "find" | "rfind" | "starts_with" | "ends_with" | "chars" | "bytes" | "trim" | "contains"
						| "floor" | "ceil" | "round" | "abs" | "get" | "first" | "last" | "count": true;
					case _: false;
				};
				if (fieldChainRootIdent(recv) == rootBase && !safeReadOnlyOnRoot && !RustPrinterExpr.borrowedImmutParams.exists(rootBase)) return {safe: false, used: used};
				var safeStrMethod = switch (m) {
					case "encode_utf16" | "is_empty" | "len" | "find" | "rfind" | "starts_with" | "ends_with" | "chars" | "bytes" | "as_str" | "trim" | "contains": true;
					case _: false;
				};
				if (!merge(checkExprForLocalStrAlias(recv, name, rootBase, safeStrMethod))) return {safe: false, used: used};
				for (a in args) if (!merge(checkExprForLocalStrAlias(a, name, rootBase, false))) return {safe: false, used: used};
			case ECall(TCTStaticMethod(_, _) | TCTFreeFunc(_, _) | TCTNew(_, _), args):
				for (a in args) if (!merge(checkExprForLocalStrAlias(a, name, rootBase, false))) return {safe: false, used: used};
			case ECall(TCTClosure(fn), args):
				if (!merge(checkExprForLocalStrAlias(fn, name, rootBase, false))) return {safe: false, used: used};
				for (a in args) if (!merge(checkExprForLocalStrAlias(a, name, rootBase, false))) return {safe: false, used: used};
			case EBinary(op, l, r):
				var isCmp = op == TBEq || op == TBNotEq;
				if (!merge(checkExprForLocalStrAlias(l, name, rootBase, isCmp))) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(r, name, rootBase, isCmp))) return {safe: false, used: used};
			case EUnary(_, inner) | ECast(inner, _, _):
				if (!merge(checkExprForLocalStrAlias(inner, name, rootBase, false))) return {safe: false, used: used};
			case EIndex(arr, idx):
				if (!merge(checkExprForLocalStrAlias(arr, name, rootBase, false))) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(idx, name, rootBase, false))) return {safe: false, used: used};
			case EArrayLit(items) | ETupleLit(items):
				for (it in items) if (!merge(checkExprForLocalStrAlias(it, name, rootBase, false))) return {safe: false, used: used};
			case ECond(c, t, e):
				if (!merge(checkExprForLocalStrAlias(c, name, rootBase, false))) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(t, name, rootBase, underRef))) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(e, name, rootBase, underRef))) return {safe: false, used: used};
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) if (!merge(checkExprForLocalStrAlias(f.value, name, rootBase, false))) return {safe: false, used: used};
				if (spread != null && !merge(checkExprForLocalStrAlias(spread, name, rootBase, false))) return {safe: false, used: used};
			case EExt(REMatchArm(subj, arms)):
				if (!merge(checkExprForLocalStrAlias(subj, name, rootBase, false))) return {safe: false, used: used};
				for (a in arms) {
					if (a.guard != null && !merge(checkExprForLocalStrAlias(a.guard, name, rootBase, false))) return {safe: false, used: used};
					if (!merge(checkExprForLocalStrAlias(a.value, name, rootBase, underRef))) return {safe: false, used: used};
				}
			case EExt(REVecMacro(items)) | EExt(RESliceLit(items)) | EExt(REFormatMacro(_, items)):
				for (it in items) if (!merge(checkExprForLocalStrAlias(it, name, rootBase, false))) return {safe: false, used: used};
			case EExt(REBoxNew(inner)) | EExt(REDeref(inner)) | EExt(REVecWithCapacity(inner)) | EExt(RETryOp(inner)) | EExt(RERcRefCellNew(inner)):
				if (!merge(checkExprForLocalStrAlias(inner, name, rootBase, false))) return {safe: false, used: used};
			case EExt(REBorrowCall(recv, isMut)):
				if (isMut && fieldChainRootIdent(recv) == rootBase && !RustPrinterExpr.borrowedImmutParams.exists(rootBase)) return {safe: false, used: used};
				if (isMut && fieldChainRootIdent(recv) == name) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(recv, name, rootBase, !isMut))) return {safe: false, used: used};
			case EExt(REIfExpr(c, t, e)):
				if (!merge(checkExprForLocalStrAlias(c, name, rootBase, false))) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(t, name, rootBase, underRef))) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(e, name, rootBase, underRef))) return {safe: false, used: used};
			case EExt(REBlockUnit(stmts)):
				for (s in stmts) if (!merge(checkStmtForLocalStrAlias(s, name, rootBase))) return {safe: false, used: used};
			case EExt(REMoveClosure(_, _, body)) | EExt(REBorrowClosure(_, _, body)):
				for (s in body) if (!merge(checkStmtForLocalStrAlias(s, name, rootBase))) return {safe: false, used: used};
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(be): if (!merge(checkExprForLocalStrAlias(be, name, rootBase, false))) return {safe: false, used: used};
					case TLBBlock(bs): for (s in bs) if (!merge(checkStmtForLocalStrAlias(s, name, rootBase))) return {safe: false, used: used};
				}
			case EExt(REStructEnumMatch(subj, arms)):
				if (!merge(checkExprForLocalStrAlias(subj, name, rootBase, false))) return {safe: false, used: used};
				for (a in arms) {
					if (!merge(checkExprForLocalStrAlias(a.value, name, rootBase, underRef))) return {safe: false, used: used};
				}
			case EBlockExpr(stmts, tail):
				for (s in stmts) if (!merge(checkStmtForLocalStrAlias(s, name, rootBase))) return {safe: false, used: used};
				if (tail != null && !merge(checkExprForLocalStrAlias(tail, name, rootBase, underRef))) return {safe: false, used: used};
			case _:
				return {safe: false, used: used};
		}
		return {safe: true, used: used};
	}

	static function stmtsHaveCharCodeAt(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Bool {
		for (s in stmts) if (stmtHasCharCodeAt(s)) return true;
		return false;
	}

	static function stmtHasCharCodeAt(stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (stmt) {
			case SLocal(_, _, _, init, _): init != null && exprHasCharCodeAt(init);
			case SAssign(lhs, _, rhs, _): exprHasCharCodeAt(lhs) || exprHasCharCodeAt(rhs);
			case SReturn(e, _): e != null && exprHasCharCodeAt(e);
			case SExpr(e, _): exprHasCharCodeAt(e);
			case SIf(c, t, e, _): exprHasCharCodeAt(c) || stmtsHaveCharCodeAt(t) || (e != null && stmtsHaveCharCodeAt(e));
			case SWhile(c, b, _): exprHasCharCodeAt(c) || stmtsHaveCharCodeAt(b);
			case SDoWhile(b, c, _): exprHasCharCodeAt(c) || stmtsHaveCharCodeAt(b);
			case SForRange(_, st, en, _, b, _): exprHasCharCodeAt(st) || exprHasCharCodeAt(en) || stmtsHaveCharCodeAt(b);
			case SForIter(_, it, b, _): exprHasCharCodeAt(it) || stmtsHaveCharCodeAt(b);
			case SSwitch(subj, arms, def, _):
				if (exprHasCharCodeAt(subj)) return true;
				for (a in arms) if ((a.guard != null && exprHasCharCodeAt(a.guard)) || stmtsHaveCharCodeAt(a.body)) return true;
				def != null && stmtsHaveCharCodeAt(def);
			case _: false;
		};
	}

	static function exprHasCharCodeAt(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (expr.kind) {
			case EExt(REPathCall(segs, args)):
				if (segs.length == 3 && segs[0] == "crate" && segs[1] == "boring_rt" && segs[2] == "str_char_code_at") return true;
				for (a in args) if (exprHasCharCodeAt(a)) return true;
				false;
			case ECall(t, args):
				var tHit = switch (t) {
					case TCTMethod(r, _): exprHasCharCodeAt(r);
					case TCTClosure(f): exprHasCharCodeAt(f);
					case _: false;
				};
				if (tHit) return true;
				for (a in args) if (exprHasCharCodeAt(a)) return true;
				false;
			case EBinary(_, l, r): exprHasCharCodeAt(l) || exprHasCharCodeAt(r);
			case EUnary(_, inner) | ECast(inner, _, _) | EField(inner, _) | EExt(REClone(inner)) | EExt(RERef(_, inner)):
				exprHasCharCodeAt(inner);
			case ECond(c, t, e): exprHasCharCodeAt(c) || exprHasCharCodeAt(t) || exprHasCharCodeAt(e);
			case EIndex(a, i): exprHasCharCodeAt(a) || exprHasCharCodeAt(i);
			case EBlockExpr(stmts, tail): stmtsHaveCharCodeAt(stmts) || (tail != null && exprHasCharCodeAt(tail));
			case EExt(REMatchArm(subj, arms)):
				if (exprHasCharCodeAt(subj)) return true;
				for (a in arms) if ((a.guard != null && exprHasCharCodeAt(a.guard)) || exprHasCharCodeAt(a.value)) return true;
				false;
			case _: false;
		};
	}

	static function findCharCodeAtIdents(code:String):Array<String> {
		var prefix = "crate::boring_rt::str_char_code_at(&";
		var out:Array<String> = [];
		var seen = new Map<String, Bool>();
		var pos = 0;
		while (true) {
			var idx = code.indexOf(prefix, pos);
			if (idx < 0) break;
			var p = idx + prefix.length;
			var paren = p < code.length && code.charCodeAt(p) == 40;
			if (paren) p++;
			var start = p;
			while (p < code.length && isIdentCharCode(code.charCodeAt(p))) p++;
			if (p > start) {
				var endOk = paren
					? (p + 2 < code.length && code.charCodeAt(p) == 41 && code.charCodeAt(p + 1) == 44)
					: (p < code.length && code.charCodeAt(p) == 44);
				if (endOk) {
					var id = code.substr(start, p - start);
					if (id != "self" && !seen.exists(id)) {
						seen.set(id, true);
						out.push(id);
					}
				}
			}
			pos = idx + prefix.length;
		}
		return out;
	}

	static function printLoopWithUtf16Hoists(
		w:SourceWriter,
		headerPrefix:String,
		headerScan:String,
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Void {
		var lenIdents = findUtf16CountIdents(headerScan);
		if (lenIdents.length == 0 && !stmtsHaveCharCodeAt(body)) {
			w.write(headerPrefix);
			printBlock(w, body);
			w.newline();
			return;
		}
		var bw = new SourceWriter("    ");
		printBlock(bw, body);
		var bodyStr = bw.finish();
		var seen = new Map<String, Bool>();
		var candidates:Array<String> = [];
		for (id in lenIdents) {
			if (!seen.exists(id)) {
				seen.set(id, true);
				candidates.push(id);
			}
		}
		for (id in findCharCodeAtIdents(headerScan)) {
			if (!seen.exists(id)) {
				seen.set(id, true);
				candidates.push(id);
			}
		}
		for (id in findCharCodeAtIdents(bodyStr)) {
			if (!seen.exists(id)) {
				seen.set(id, true);
				candidates.push(id);
			}
		}
		var safeHoists:Array<{name:String, useView:Bool}> = [];
		for (id in candidates) {
			if (id == "self") continue;
			if (isStringIdentMutatedOrShadowed(headerScan, id)) continue;
			if (isStringIdentMutatedOrShadowed(bodyStr, id)) continue;
			var ccNeedleParen = "crate::boring_rt::str_char_code_at(&(" + id + "), ";
			var ccNeedleBare = "crate::boring_rt::str_char_code_at(&" + id + ", ";
			var useView = headerScan.indexOf(ccNeedleParen) >= 0 || bodyStr.indexOf(ccNeedleParen) >= 0
				|| headerScan.indexOf(ccNeedleBare) >= 0 || bodyStr.indexOf(ccNeedleBare) >= 0;
			safeHoists.push({name: id, useView: useView});
		}
		if (safeHoists.length == 0) {
			w.write(headerPrefix);
			printBlock(w, body);
			w.newline();
			return;
		}
		var hdrOut = headerPrefix;
		w.writeln("{");
		w.indent();
		for (h in safeHoists) {
			var lenNeedle = h.name + ".encode_utf16().count() as i32";
			if (h.useView) {
				var viewVar = "__utf16_" + h.name;
				var ccNeedleParen = "crate::boring_rt::str_char_code_at(&(" + h.name + "), ";
				var ccNeedleBare = "crate::boring_rt::str_char_code_at(&" + h.name + ", ";
				w.writeln("let " + viewVar + " = crate::boring_rt::Utf16View::new(&(" + h.name + "));");
				hdrOut = replaceExactUtf16Needle(hdrOut, lenNeedle, viewVar + ".len()");
				bodyStr = replaceExactUtf16Needle(bodyStr, lenNeedle, viewVar + ".len()");
				hdrOut = hdrOut.split(ccNeedleParen).join(viewVar + ".char_code_at(");
				bodyStr = bodyStr.split(ccNeedleParen).join(viewVar + ".char_code_at(");
				hdrOut = hdrOut.split(ccNeedleBare).join(viewVar + ".char_code_at(");
				bodyStr = bodyStr.split(ccNeedleBare).join(viewVar + ".char_code_at(");
			} else {
				var lenVar = "__utf16_len_" + h.name;
				w.writeln("let " + lenVar + ": i32 = " + lenNeedle + ";");
				hdrOut = replaceExactUtf16Needle(hdrOut, lenNeedle, lenVar);
				bodyStr = replaceExactUtf16Needle(bodyStr, lenNeedle, lenVar);
			}
		}
		w.write(hdrOut);
		var bodyLines = bodyStr.split("\n");
		for (li in 0...bodyLines.length) {
			if (li == 0) {
				w.writeln(bodyLines[li]);
			} else if (li < bodyLines.length - 1 || bodyLines[li].length > 0) {
				w.writeln(bodyLines[li]);
			}
		}
		w.dedent();
		w.writeln("}");
	}

	static function isIdentCharCode(c:Int):Bool {
		return (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95;
	}

	static function findUtf16CountIdents(condStr:String):Array<String> {
		var suffix = ".encode_utf16().count() as i32";
		var out:Array<String> = [];
		var seen = new Map<String, Bool>();
		var pos = 0;
		while (true) {
			var idx = condStr.indexOf(suffix, pos);
			if (idx < 0) break;
			var end = idx;
			var start = end;
			while (start > 0 && isIdentCharCode(condStr.charCodeAt(start - 1))) {
				start--;
			}
			if (start < end) {
				var precededBySingleDot = start > 0 && condStr.charCodeAt(start - 1) == 46 && !(start > 1 && condStr.charCodeAt(start - 2) == 46);
				var first = condStr.charCodeAt(start);
				var validStart = (first >= 65 && first <= 90) || (first >= 97 && first <= 122) || first == 95;
				if (!precededBySingleDot && validStart) {
					var id = condStr.substr(start, end - start);
					if (!seen.exists(id)) {
						seen.set(id, true);
						out.push(id);
					}
				}
			}
			pos = idx + suffix.length;
		}
		return out;
	}

	static function replaceExactUtf16Needle(src:String, needle:String, repl:String):String {
		var out = new StringBuf();
		var pos = 0;
		while (true) {
			var idx = src.indexOf(needle, pos);
			if (idx < 0) {
				out.add(src.substr(pos));
				break;
			}
			var leftOk = idx == 0 || (!isIdentCharCode(src.charCodeAt(idx - 1)) && (src.charCodeAt(idx - 1) != 46 || (idx > 1 && src.charCodeAt(idx - 2) == 46)));
			if (leftOk) {
				out.add(src.substr(pos, idx - pos));
				out.add(repl);
				pos = idx + needle.length;
			} else {
				out.add(src.substr(pos, idx + 1 - pos));
				pos = idx + 1;
			}
		}
		return out.toString();
	}

	static function isStringIdentMutatedOrShadowed(code:String, name:String):Bool {
		var n = name.length;
		var len = code.length;
		var pos = 0;
		while (true) {
			var idx = code.indexOf(name, pos);
			if (idx < 0) break;
			var leftOk = idx == 0 || (!isIdentCharCode(code.charCodeAt(idx - 1)) && code.charCodeAt(idx - 1) != 46);
			var rightPos = idx + n;
			var rightOk = rightPos >= len || !isIdentCharCode(code.charCodeAt(rightPos));
			if (leftOk && rightOk) {
				// Check for shadowing: `let <name>` or `let mut <name>`
				var before = code.substr(0, idx);
				var bEnd = before.length;
				while (bEnd > 0 && (before.charCodeAt(bEnd - 1) == 32 || before.charCodeAt(bEnd - 1) == 9 || before.charCodeAt(bEnd - 1) == 10)) bEnd--;
				var bTrim = before.substr(0, bEnd);
				if (StringTools.endsWith(bTrim, "let") && (bTrim.length == 3 || !isIdentCharCode(bTrim.charCodeAt(bTrim.length - 4)))) return true;
				if (StringTools.endsWith(bTrim, "mut") && (bTrim.length == 3 || !isIdentCharCode(bTrim.charCodeAt(bTrim.length - 4)))) return true;
				if (StringTools.endsWith(bTrim, "&mut")) return true;
				if (StringTools.endsWith(bTrim, "& mut")) return true;
				if (StringTools.endsWith(bTrim, "for") && (bTrim.length == 3 || !isIdentCharCode(bTrim.charCodeAt(bTrim.length - 4)))) return true;
				// Check for assignment or mutating method call after <name>
				var aPos = rightPos;
				while (aPos < len && (code.charCodeAt(aPos) == 32 || code.charCodeAt(aPos) == 9)) aPos++;
				if (aPos < len) {
					var ch = code.charCodeAt(aPos);
					if (ch == 61 && (aPos + 1 >= len || code.charCodeAt(aPos + 1) != 61)) return true; // `=` not `==`
					if ((ch == 43 || ch == 45 || ch == 42 || ch == 47 || ch == 37) && aPos + 1 < len && code.charCodeAt(aPos + 1) == 61) return true; // +=, -=, etc.
					if (ch == 46) {
						var rest = code.substr(aPos + 1);
						var mutMethods = ["push(", "push_str(", "clear(", "truncate(", "insert(", "insert_str(", "pop(", "remove(", "retain(", "drain(", "replace_range(", "split_off("];
						for (m in mutMethods) {
							if (StringTools.startsWith(rest, m)) return true;
						}
					}
				}
			}
			pos = idx + 1;
		}
		return false;
	}

	static function isDirectRootField(src:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (src.kind) {
			case EField({kind: EIdent(_)}, _): true;
			case _: false;
		};
	}

	static function canLazyInitFieldClone(
		name:String,
		rootBase:String,
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		startIdx:Int
	):Bool {
		var sawBranchUse = false;
		for (j in startIdx...stmts.length) {
			var s = stmts[j];
			if (stmtMutatesOrRebindsRoot(s, rootBase)) return false;
			if (!stmtMayMentionIdent(s, name)) continue;
			switch (s) {
				case SIf(cond, thenB, elseB, _):
					if (exprMayMentionIdent(cond, name)) return false;
					for (ts in thenB) if (!stmtSafeForLazyRef(ts, name)) return false;
					if (elseB != null) for (es in elseB) if (!stmtSafeForLazyRef(es, name)) return false;
					sawBranchUse = true;
				case SSwitch(subj, arms, def, _):
					if (exprMayMentionIdent(subj, name)) return false;
					for (a in arms) {
						if (a.guard != null && exprMayMentionIdent(a.guard, name)) return false;
						for (bs in a.body) if (!stmtSafeForLazyRef(bs, name)) return false;
					}
					if (def != null) for (ds in def) if (!stmtSafeForLazyRef(ds, name)) return false;
					sawBranchUse = true;
				case _:
					return false;
			}
		}
		return sawBranchUse;
	}

	static function stmtMutatesOrRebindsRoot(stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, rootBase:String):Bool {
		return switch (stmt) {
			case SLocal(n, _, _, init, _):
				n == rootBase || (init != null && exprMutablyBorrowsRoot(init, rootBase));
			case SAssign(lhs, _, rhs, _):
				fieldChainRootIdent(lhs) == rootBase || exprMutablyBorrowsRoot(lhs, rootBase) || exprMutablyBorrowsRoot(rhs, rootBase);
			case SExt(RSMutAssign(target, value)):
				fieldChainRootIdent(target) == rootBase || exprMutablyBorrowsRoot(target, rootBase) || exprMutablyBorrowsRoot(value, rootBase);
			case SReturn(e, _): e != null && exprMutablyBorrowsRoot(e, rootBase);
			case SExpr(e, _): exprMutablyBorrowsRoot(e, rootBase);
			case SIf(c, t, e, _):
				if (exprMutablyBorrowsRoot(c, rootBase)) return true;
				for (s in t) if (stmtMutatesOrRebindsRoot(s, rootBase)) return true;
				if (e != null) for (s in e) if (stmtMutatesOrRebindsRoot(s, rootBase)) return true;
				false;
			case SWhile(c, b, _):
				if (exprMutablyBorrowsRoot(c, rootBase)) return true;
				for (s in b) if (stmtMutatesOrRebindsRoot(s, rootBase)) return true;
				false;
			case SForRange(_, st, en, _, b, _):
				if (exprMutablyBorrowsRoot(st, rootBase) || exprMutablyBorrowsRoot(en, rootBase)) return true;
				for (s in b) if (stmtMutatesOrRebindsRoot(s, rootBase)) return true;
				false;
			case SForIter(_, it, b, _):
				if (exprMutablyBorrowsRoot(it, rootBase)) return true;
				for (s in b) if (stmtMutatesOrRebindsRoot(s, rootBase)) return true;
				false;
			case SSwitch(subj, arms, def, _):
				if (exprMutablyBorrowsRoot(subj, rootBase)) return true;
				for (a in arms) {
					if (a.guard != null && exprMutablyBorrowsRoot(a.guard, rootBase)) return true;
					for (s in a.body) if (stmtMutatesOrRebindsRoot(s, rootBase)) return true;
				}
				if (def != null) for (s in def) if (stmtMutatesOrRebindsRoot(s, rootBase)) return true;
				false;
			case SBlock(b, _):
				for (s in b) if (stmtMutatesOrRebindsRoot(s, rootBase)) return true;
				false;
			case SExt(RSLetElse(pat, init, elseB)):
				var binds:Array<String> = [];
				RustPrinterExpr.collectPatternBindings(pat, binds);
				if (binds.indexOf(rootBase) >= 0) return true;
				if (exprMutablyBorrowsRoot(init, rootBase)) return true;
				for (s in elseB) if (stmtMutatesOrRebindsRoot(s, rootBase)) return true;
				false;
			case SExt(RSMatchArmBlock(pat, guard, b)):
				var binds:Array<String> = [];
				RustPrinterExpr.collectPatternBindings(pat, binds);
				if (binds.indexOf(rootBase) >= 0) return true;
				if (guard != null && exprMutablyBorrowsRoot(guard, rootBase)) return true;
				for (s in b) if (stmtMutatesOrRebindsRoot(s, rootBase)) return true;
				false;
			case SExt(RSLoop(b)):
				for (s in b) if (stmtMutatesOrRebindsRoot(s, rootBase)) return true;
				false;
			case SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)):
				exprMutablyBorrowsRoot(e, rootBase);
			case SBreak(_) | SContinue(_): false;
			case _: true;
		};
	}

	static function stmtSafeForLazyRef(stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		if (!stmtMayMentionIdent(stmt, name)) return true;
		return switch (stmt) {
			case SLocal(n, _, _, init, _):
				n != name && (init == null || exprSafeForLazyRef(init, name, false));
			case SAssign(lhs, _, rhs, _):
				switch (lhs.kind) {
					case EIdent(id) if (id == name): false;
					case _: exprSafeForLazyRef(lhs, name, false) && exprSafeForLazyRef(rhs, name, false);
				}
			case SExt(RSMutAssign(target, value)):
				switch (target.kind) {
					case EIdent(id) if (id == name): false;
					case _: exprSafeForLazyRef(target, name, false) && exprSafeForLazyRef(value, name, false);
				}
			case SReturn(e, _): e == null || exprSafeForLazyRef(e, name, false);
			case SExpr(e, _): exprSafeForLazyRef(e, name, false);
			case SIf(c, t, e, _):
				if (!exprSafeForLazyRef(c, name, false)) return false;
				for (s in t) if (!stmtSafeForLazyRef(s, name)) return false;
				if (e != null) for (s in e) if (!stmtSafeForLazyRef(s, name)) return false;
				true;
			case SWhile(c, b, _):
				if (!exprSafeForLazyRef(c, name, false)) return false;
				for (s in b) if (!stmtSafeForLazyRef(s, name)) return false;
				true;
			case SForRange(_, st, en, _, b, _):
				if (!exprSafeForLazyRef(st, name, false) || !exprSafeForLazyRef(en, name, false)) return false;
				for (s in b) if (!stmtSafeForLazyRef(s, name)) return false;
				true;
			case SForIter(_, it, b, _):
				if (!exprSafeForLazyRef(it, name, false)) return false;
				for (s in b) if (!stmtSafeForLazyRef(s, name)) return false;
				true;
			case SSwitch(subj, arms, def, _):
				if (!exprSafeForLazyRef(subj, name, false)) return false;
				for (a in arms) {
					if (a.guard != null && !exprSafeForLazyRef(a.guard, name, false)) return false;
					for (s in a.body) if (!stmtSafeForLazyRef(s, name)) return false;
				}
				if (def != null) for (s in def) if (!stmtSafeForLazyRef(s, name)) return false;
				true;
			case SBlock(b, _):
				for (s in b) if (!stmtSafeForLazyRef(s, name)) return false;
				true;
			case SExt(RSLetElse(pat, init, elseB)):
				var binds:Array<String> = [];
				RustPrinterExpr.collectPatternBindings(pat, binds);
				if (binds.indexOf(name) >= 0) return false;
				if (!exprSafeForLazyRef(init, name, false)) return false;
				for (s in elseB) if (!stmtSafeForLazyRef(s, name)) return false;
				true;
			case SExt(RSMatchArmBlock(pat, guard, b)):
				var binds:Array<String> = [];
				RustPrinterExpr.collectPatternBindings(pat, binds);
				if (binds.indexOf(name) >= 0) return false;
				if (guard != null && !exprSafeForLazyRef(guard, name, false)) return false;
				for (s in b) if (!stmtSafeForLazyRef(s, name)) return false;
				true;
			case SExt(RSLoop(b)):
				for (s in b) if (!stmtSafeForLazyRef(s, name)) return false;
				true;
			case SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)):
				exprSafeForLazyRef(e, name, false);
			case SBreak(_) | SContinue(_): true;
			case _: false;
		};
	}

	static function exprSafeForLazyRef(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String, allowRefPos:Bool):Bool {
		if (!exprMayMentionIdent(expr, name)) return true;
		return switch (expr.kind) {
			case EIdent(id): id != name || allowRefPos;
			case ELit(_) | EQualifiedIdent(_, _): true;
			case EField(recv, _): exprSafeForLazyRef(recv, name, true);
			case EExt(RERef(_, inner) | REBorrowCall(inner, _)): exprSafeForLazyRef(inner, name, true);
			case ECall(TCTMethod(recv, _), args):
				if (!exprSafeForLazyRef(recv, name, true)) return false;
				for (a in args) if (!exprSafeForLazyRef(a, name, false)) return false;
				true;
			case ECall(TCTStaticMethod(_, _) | TCTFreeFunc(_, _) | TCTNew(_, _), args):
				for (a in args) if (!exprSafeForLazyRef(a, name, false)) return false;
				true;
			case ECall(TCTClosure(callee), args):
				if (!exprSafeForLazyRef(callee, name, false)) return false;
				for (a in args) if (!exprSafeForLazyRef(a, name, false)) return false;
				true;
			case EExt(REPathCall(_, args) | REVecMacro(args) | RESliceLit(args) | REFormatMacro(_, args)):
				for (a in args) if (!exprSafeForLazyRef(a, name, false)) return false;
				true;
			case EExt(REClone(inner) | REDeref(inner) | RETryOp(inner) | REBoxNew(inner) | RERcRefCellNew(inner) | REVecWithCapacity(inner)):
				exprSafeForLazyRef(inner, name, false);
			case EBinary(_, l, r): exprSafeForLazyRef(l, name, false) && exprSafeForLazyRef(r, name, false);
			case EUnary(_, inner) | ECast(inner, _, _): exprSafeForLazyRef(inner, name, false);
			case EIndex(a, idx): exprSafeForLazyRef(a, name, false) && exprSafeForLazyRef(idx, name, false);
			case EArrayLit(es) | ETupleLit(es):
				for (el in es) if (!exprSafeForLazyRef(el, name, false)) return false;
				true;
			case ERecordLit(_, fs):
				for (f in fs) if (!exprSafeForLazyRef(f.value, name, false)) return false;
				true;
			case EExt(REStructLit(_, fs, sp)):
				for (f in fs) if (!exprSafeForLazyRef(f.value, name, false)) return false;
				sp == null || exprSafeForLazyRef(sp, name, false);
			case ECond(c, t, e): exprSafeForLazyRef(c, name, false) && exprSafeForLazyRef(t, name, allowRefPos) && exprSafeForLazyRef(e, name, allowRefPos);
			case EExt(REIfExpr(c, t, e)): exprSafeForLazyRef(c, name, false) && exprSafeForLazyRef(t, name, allowRefPos) && exprSafeForLazyRef(e, name, allowRefPos);
			case EExt(REMatchArm(subj, arms)):
				if (!exprSafeForLazyRef(subj, name, false)) return false;
				for (a in arms) {
					if (a.guard != null && !exprSafeForLazyRef(a.guard, name, false)) return false;
					if (!exprSafeForLazyRef(a.value, name, allowRefPos)) return false;
				}
				true;
			case EExt(REStructEnumMatch(subj, arms)):
				if (!exprSafeForLazyRef(subj, name, false)) return false;
				for (a in arms) if (!exprSafeForLazyRef(a.value, name, allowRefPos)) return false;
				true;
			case EExt(REBlockUnit(bs)):
				for (s in bs) if (!stmtSafeForLazyRef(s, name)) return false;
				true;
			case EBlockExpr(bs, tail):
				for (s in bs) if (!stmtSafeForLazyRef(s, name)) return false;
				tail == null || exprSafeForLazyRef(tail, name, allowRefPos);
			case _: false;
		};
	}

	static function printStmtsWithLazyInit(w:SourceWriter, stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, name:String, lazyInitLine:String, allowTail:Bool = true):Void {
		var savedBorrowed:Array<String> = [];
		var idx = 0;
		while (idx < stmts.length) {
			var s = stmts[idx];
			if (!stmtMayMentionIdent(s, name)) {
				switch (s) {
					case SLocal(n, ty, mut, init, span) if (init != null):
						if (mut == TMLet && isOwnedStringType(ty)) {
							var aliasSrc = extractFieldCloneSource(init);
							if (aliasSrc != null && isLocalStringFieldAliasSafe(n, aliasSrc.rootBase, stmts, idx + 1)) {
								var effTy = TTyExt(RTRef(false, null, TTyScalar(TSString)));
								var effInit = CoreAst.mkExpr(ECall(TCTMethod(aliasSrc.src, "as_str"), []), effTy, init.span);
								printStmt(w, SLocal(n, effTy, mut, effInit, span));
								var sh = RustPrinterExpr.shadowBorrowedParams([n]);
								for (x in sh) savedBorrowed.push(x);
								idx = idx + 1;
								continue;
							}
						}
						printStmt(w, s);
						var sh = RustPrinterExpr.shadowBorrowedParams([n]);
						for (x in sh) savedBorrowed.push(x);
					case SExt(RSLetElse(pattern, _, _)):
						printStmt(w, s);
						var binds:Array<String> = [];
						RustPrinterExpr.collectPatternBindings(pattern, binds);
						var sh = RustPrinterExpr.shadowBorrowedParams(binds);
						for (x in sh) savedBorrowed.push(x);
					case _:
						printStmt(w, s, allowTail && idx == stmts.length - 1);
				}
				idx = idx + 1;
				continue;
			}
			switch (s) {
				case SIf(cond, thenB, elseB, _):
					w.writeln("if " + RustPrinterExpr.printCondExpr(cond) + " {");
					w.indent();
					if (stmtsListMayMentionIdent(thenB, name)) {
						w.writeln(lazyInitLine);
					}
					printStmts(w, thenB);
					w.dedent();
					if (elseB != null) {
						w.writeln("} else {");
						w.indent();
						if (stmtsListMayMentionIdent(elseB, name)) {
							w.writeln(lazyInitLine);
						}
						printStmts(w, elseB);
						w.dedent();
					}
					w.writeln("}");
				case SSwitch(subj, arms, def, _):
					var switchSubjStr = RustPrinterExpr.coerceStringMatchSubject(subj, RustPrinterExpr.printCondExpr(subj), [for (a in arms) a.pattern]);
					w.writeln("match " + switchSubjStr + " {");
					w.indent();
					for (a in arms) {
						var binds:Array<String> = [];
						RustPrinterExpr.collectPatternBindings(a.pattern, binds);
						var optBinds:Array<String> = [];
						RustPrinterExpr.collectNarrowedOptionBindings(a.pattern, optBinds);
						var saved = RustPrinterExpr.shadowBorrowedParams(binds);
						var addedOpt = RustPrinterExpr.pushNarrowedOptions(optBinds);
						var patStr = RustPrinterExpr.printPattern(a.pattern);
						var guardStr = a.guard != null ? " if " + RustPrinterExpr.printCondExpr(a.guard) : "";
						w.writeln(patStr + guardStr + " => {");
						w.indent();
						if (stmtsListMayMentionIdent(a.body, name)) {
							w.writeln(lazyInitLine);
						}
						printStmts(w, a.body);
						w.dedent();
						w.writeln("}");
						RustPrinterExpr.popNarrowedOptions(addedOpt);
						RustPrinterExpr.restoreBorrowedParams(saved);
					}
					if (def != null) {
						w.writeln("_ => {");
						w.indent();
						if (stmtsListMayMentionIdent(def, name)) {
							w.writeln(lazyInitLine);
						}
						printStmts(w, def);
						w.dedent();
						w.writeln("}");
					} else {
						var hasOkOrSome = false;
						var hasErrOrNone = false;
						var hasWild = false;
						var hasLitInt = false;
						for (a in arms) {
							switch (a.pattern) {
								case PWildcard | PBind(_, _): hasWild = true;
								case PEnum(_, "Ok" | "Some", _): hasOkOrSome = true;
								case PEnum(_, "Err" | "None", _): hasErrOrNone = true;
								case PLit({kind: ELit(TLInt(_))}): hasLitInt = true;
								case _:
							}
						}
						if (!hasWild && (hasLitInt || (hasOkOrSome && !hasErrOrNone) || (hasErrOrNone && !hasOkOrSome))) {
							w.writeln("_ => {}");
						}
					}
					w.dedent();
					w.writeln("}");
				case _:
					printStmt(w, s, allowTail && idx == stmts.length - 1);
			}
			idx = idx + 1;
		}
		RustPrinterExpr.restoreBorrowedParams(savedBorrowed);
	}

	static function stmtsListMayMentionIdent(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, name:String):Bool {
		for (s in stmts) if (stmtMayMentionIdent(s, name)) return true;
		return false;
	}

	static function isKnownDefaultType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyNullable(_): true;
			case TTyScalar(TSBool | TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64 | TSString | TSBytes): true;
			case TTyFloat(_, _): true;
			case TTyArray(_, _): true;
			case TTyNamed(_, name, _):
				switch (name) {
					case "i8" | "i16" | "i32" | "i64" | "i128" | "isize"
						| "u8" | "u16" | "u32" | "u64" | "u128" | "usize"
						| "f32" | "f64" | "bool" | "char" | "String" | "Vec" | "TiqianFloat": true;
					case _: false;
				}
			case _: false;
		};
	}

	static function isDeadInitOverwrittenByNextStmt(name:String, nextStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		var tailStmt:Null<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = unwrapTrailingStmt(nextStmt, name);
		if (tailStmt == null) return false;
		return switch (tailStmt) {
			case SExpr({kind: EExt(REMatchArm(subj, arms))}, _):
				if (exprMayMentionIdent(subj, name) || arms.length == 0) return false;
				var hasWildcard = false;
				var hasOk = false;
				var hasErr = false;
				for (arm in arms) {
					if (arm.guard != null) return false;
					switch (arm.pat) {
						case PWildcard: hasWildcard = true;
						case PEnum(t, c, _) if (t == "Result" || t == "" || StringTools.endsWith(t, "::Result")):
							if (c == "Ok") hasOk = true;
							else if (c == "Err") hasErr = true;
						case _:
					}
					if (!exprUnconditionallyAssignsLocal(arm.value, name)) return false;
				}
				hasWildcard || (hasOk && hasErr);
			case SExpr({kind: EExt(REStructEnumMatch(subj, arms))}, _):
				if (exprMayMentionIdent(subj, name) || arms.length == 0) return false;
				var hasWildcard = false;
				var hasOk = false;
				var hasErr = false;
				for (arm in arms) {
					if (arm.isWildcard) {
						hasWildcard = true;
					} else if (arm.enumName == "Result" || arm.enumName == "" || StringTools.endsWith(arm.enumName, "::Result")) {
						if (arm.variantName == "Ok") hasOk = true;
						else if (arm.variantName == "Err") hasErr = true;
					}
					if (!exprUnconditionallyAssignsLocal(arm.value, name)) return false;
				}
				hasWildcard || (hasOk && hasErr);
			case SSwitch(subj, arms, defaultArm, _):
				if (exprMayMentionIdent(subj, name) || (arms.length == 0 && defaultArm == null)) return false;
				var hasWildcard = defaultArm != null;
				var hasOk = false;
				var hasErr = false;
				for (arm in arms) {
					if (arm.guard != null) return false;
					switch (arm.pattern) {
						case PWildcard: hasWildcard = true;
						case PEnum(t, c, _) if (t == "Result" || t == "" || StringTools.endsWith(t, "::Result")):
							if (c == "Ok") hasOk = true;
							else if (c == "Err") hasErr = true;
						case _:
					}
					if (!stmtsUnconditionallyAssignLocal(arm.body, name)) return false;
				}
				if (defaultArm != null && !stmtsUnconditionallyAssignLocal(defaultArm, name)) return false;
				hasWildcard || (hasOk && hasErr);
			case _: false;
		};
	}

	static function unwrapTrailingStmt(stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Null<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		return switch (stmt) {
			case SExpr(e, sp):
				switch (e.kind) {
					case EExt(REBlockUnit(inner)) if (inner.length > 0):
						for (k in 0...(inner.length - 1)) {
							if (stmtMayMentionIdent(inner[k], name)) return null;
						}
						unwrapTrailingStmt(inner[inner.length - 1], name);
					case EBlockExpr(inner, tail):
						for (k in 0...(tail == null ? inner.length - 1 : inner.length)) {
							if (k >= 0 && stmtMayMentionIdent(inner[k], name)) return null;
						}
						if (tail != null) unwrapTrailingStmt(SExpr(tail, sp), name)
						else if (inner.length > 0) unwrapTrailingStmt(inner[inner.length - 1], name)
						else null;
					case EExt(REMatchArm(_, _)) | EExt(REStructEnumMatch(_, _)):
						stmt;
					case _: null;
				}
			case SBlock(inner, _) if (inner.length > 0):
				for (k in 0...(inner.length - 1)) {
					if (stmtMayMentionIdent(inner[k], name)) return null;
				}
				unwrapTrailingStmt(inner[inner.length - 1], name);
			case SSwitch(_, _, _, _):
				stmt;
			case _: null;
		};
	}

	static function stmtsUnconditionallyAssignLocal(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, name:String):Bool {
		for (k in 0...stmts.length) {
			switch (stmts[k]) {
				case SAssign(t, null, v, _):
					switch (t.kind) {
						case EIdent(n) if (n == name && !exprMayMentionIdent(v, name)):
							return true;
						case _:
							if (stmtMayMentionIdent(stmts[k], name)) return false;
					}
				case SExt(RSMutAssign(t, v)):
					switch (t.kind) {
						case EIdent(n) if (n == name && !exprMayMentionIdent(v, name)):
							return true;
						case _:
							if (stmtMayMentionIdent(stmts[k], name)) return false;
					}
				case SBlock(inner, _):
					if (stmtsUnconditionallyAssignLocal(inner, name)) return true;
					if (stmtMayMentionIdent(stmts[k], name)) return false;
				case SExpr(e, _):
					if (exprUnconditionallyAssignsLocal(e, name)) return true;
					if (stmtMayMentionIdent(stmts[k], name)) return false;
				case _:
					if (stmtMayMentionIdent(stmts[k], name)) return false;
			}
		}
		return false;
	}

	static function isPureReserveBound(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case ELit(_) | EIdent(_):
				true;
			case EField(recv, _):
				isPureReserveBound(recv);
			case EUnary(_, inner):
				isPureReserveBound(inner);
			case EBinary(_, lhs, rhs):
				isPureReserveBound(lhs) && isPureReserveBound(rhs);
			case ECall(TCTMethod(recv, "len" | "size"), args) if (args.length == 0):
				isPureReserveBound(recv);
			case EExt(REDeref(inner) | RERef(_, inner) | REClone(inner)):
				isPureReserveBound(inner);
			case _:
				false;
		};
	}

	static function isZeroIntLit(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case ELit(TLInt("0", _, _)): true;
			case ECast(inner, _, _): isZeroIntLit(inner);
			case _: false;
		};
	}

	static function isSortedBuilderTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyExt(RTRef(_, _, inner)): isSortedBuilderTy(inner);
			case TTyNamed(mod, name, _):
				name == "SortedMapTableBuilder"
					|| name == "SortedSetTableBuilder"
					|| name == "SortedMapBuilder"
					|| name == "SortedSetBuilder"
					|| mod == "runtime.SortedMapTableBuilder"
					|| mod == "runtime.SortedSetTableBuilder"
					|| mod == "std.SortedMapBuilder"
					|| mod == "std.SortedSetBuilder";
			case _: false;
		};
	}

	static function collectMutableSortedBuildersUsedInBody(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		endIdx:Int,
		endExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<String> {
		var result:Array<String> = [];
		for (j in 0...endIdx) {
			switch (stmts[j]) {
				case SLocal(name, ty, TMVar, _, _) if (isSortedBuilderTy(ty)):
					if (!exprMayMentionIdent(endExpr, name)
						&& result.indexOf(name) < 0
						&& stmtsAlwaysCallPutOnIdent(body, name)) {
						result.push(name);
					}
				case _:
			}
		}
		return result;
	}

	static function stmtsAlwaysCallPutOnIdent(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		name:String
	):Bool {
		for (s in stmts) {
			switch (s) {
				case SExpr(e, _):
					if (exprDirectlyCallsPutOnIdent(e, name)) return true;
				case SBlock(inner, _):
					if (stmtsAlwaysCallPutOnIdent(inner, name)) return true;
				case SBreak(_) | SContinue(_) | SReturn(_, _) | SThrow(_, _):
					return false;
				case SIf(_, thenBranch, elseBranch, _):
					if (elseBranch != null
						&& stmtsAlwaysCallPutOnIdent(thenBranch, name)
						&& stmtsAlwaysCallPutOnIdent(elseBranch, name)) {
						return true;
					}
				case SSwitch(_, arms, defaultArm, _):
					if (defaultArm != null && stmtsAlwaysCallPutOnIdent(defaultArm, name)) {
						var allPut = true;
						for (a in arms) {
							if (!stmtsAlwaysCallPutOnIdent(a.body, name)) {
								allPut = false;
								break;
							}
						}
						if (allPut) return true;
					}
				case _:
			}
		}
		return false;
	}

	static function exprDirectlyCallsPutOnIdent(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):Bool {
		return switch (e.kind) {
			case ECall(TCTMethod({kind: EIdent(id)}, "put"), _): id == name;
			case _: false;
		};
	}

	static function collectUnreservedVecsPushedEveryIter(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		loopIdx:Int,
		endExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<String> {
		var result:Array<String> = [];
		for (j in 0...loopIdx) {
			switch (stmts[j]) {
				case SLocal(name, ty, TMVar, init, _) if (init != null && vecElementType(ty) != null && isEmptyVecInitExpr(init)):
					if (!exprMayMentionIdent(endExpr, name)
						&& result.indexOf(name) < 0
						&& !stmtsMayPushVecRange(stmts, j + 1, loopIdx, name)
						&& stmtsAlwaysPushOnIdent(body, name)) {
						result.push(name);
					}
				case _:
			}
		}
		return result;
	}

	static function stmtsMayPushVecRange(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		startIdx:Int,
		endIdx:Int,
		name:String
	):Bool {
		for (k in startIdx...endIdx) {
			if (stmtMayPushVec(stmts[k], name)) return true;
		}
		return false;
	}

	static function stmtsAlwaysPushOnIdent(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		name:String
	):Bool {
		for (s in stmts) {
			switch (s) {
				case SExpr(e, _):
					if (exprDirectlyCallsPushOnIdent(e, name)) return true;
				case SBlock(inner, _):
					if (stmtsAlwaysPushOnIdent(inner, name)) return true;
				case SBreak(_) | SContinue(_) | SReturn(_, _) | SThrow(_, _):
					return false;
				case SIf(_, thenBranch, elseBranch, _):
					if (elseBranch != null
						&& stmtsAlwaysPushOnIdent(thenBranch, name)
						&& stmtsAlwaysPushOnIdent(elseBranch, name)) {
						return true;
					}
				case SSwitch(_, arms, defaultArm, _):
					if (defaultArm != null && stmtsAlwaysPushOnIdent(defaultArm, name)) {
						var allPush = true;
						for (a in arms) {
							if (!stmtsAlwaysPushOnIdent(a.body, name)) {
								allPush = false;
								break;
							}
						}
						if (allPush) return true;
					}
				case _:
			}
		}
		return false;
	}

	static function exprDirectlyCallsPushOnIdent(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):Bool {
		return switch (e.kind) {
			case ECall(TCTMethod({kind: EIdent(id)}, "push"), _): id == name;
			case _: false;
		};
	}

	static function extractSliceLenWhileInfo(
		inner:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Null<{idxStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, sliceStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, loopStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, sliceName:String, sliceInit:TExpr<RustStmtExt, RustExprExt, RustTyExt>, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>}> {
		if (inner.length != 3) return null;
		var idxName:Null<String> = switch (inner[0]) {
			case SLocal(n, _, TMVar, {kind: ELit(TLInt("0", _, _))}, _): n;
			case _: null;
		};
		if (idxName == null) return null;
		var sliceInfo = switch (inner[1]) {
			case SLocal(sName, sTy, TMLet, sInit, _) if (sInit != null && isSliceOrVecBorrowType(sTy)):
				{name: sName, init: sInit};
			case _: null;
		};
		if (sliceInfo == null) return null;
		var body:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>> = switch (inner[2]) {
			case SWhile({kind: EBinary(TBLt, {kind: EIdent(lhs)}, rhsExpr)}, b, _) if (lhs == idxName):
				var targetRhs = switch (rhsExpr.kind) {
					case ECast(innerRhs, _, _): innerRhs;
					case _: rhsExpr;
				};
				switch (targetRhs.kind) {
					case ECall(TCTMethod({kind: EIdent(rhs)}, "len"), []) if (rhs == sliceInfo.name): b;
					case EField({kind: EIdent(rhs)}, "length") if (rhs == sliceInfo.name): b;
					case _: null;
				}
			case _: null;
		};
		if (body == null) return null;
		return {
			idxStmt: inner[0],
			sliceStmt: inner[1],
			loopStmt: inner[2],
			sliceName: sliceInfo.name,
			sliceInit: sliceInfo.init,
			body: body
		};
	}

	static function tryPrintReservedForIterBlock(
		w:SourceWriter,
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		blockIdx:Int,
		inner:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Bool {
		var prefixStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>;
		var loopStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>;
		var sliceName:String;
		var sliceInit:TExpr<RustStmtExt, RustExprExt, RustTyExt>;
		var iterBody:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>;
		if (inner.length == 2) {
			var sliceInfo = switch (inner[0]) {
				case SLocal(sName, sTy, TMLet, sInit, _) if (sInit != null && isSliceOrVecBorrowType(sTy)):
					{name: sName, init: sInit};
				case _: null;
			};
			if (sliceInfo == null) return false;
			var body = switch (inner[1]) {
				case SForIter(_, {kind: EIdent(iterId)}, b, _) if (iterId == sliceInfo.name): b;
				case _: null;
			};
			if (body == null) return false;
			prefixStmts = [inner[0]];
			loopStmt = inner[1];
			sliceName = sliceInfo.name;
			sliceInit = sliceInfo.init;
			iterBody = body;
		} else {
			var whileInfo = extractSliceLenWhileInfo(inner);
			if (whileInfo == null) return false;
			prefixStmts = [whileInfo.idxStmt, whileInfo.sliceStmt];
			loopStmt = whileInfo.loopStmt;
			sliceName = whileInfo.sliceName;
			sliceInit = whileInfo.sliceInit;
			iterBody = whileInfo.body;
		}
		var targets:Array<String> = [];
		for (j in 0...blockIdx) {
			switch (stmts[j]) {
				case SLocal(name, ty, TMVar, init, _) if (init != null && vecElementType(ty) != null && isEmptyVecInitExpr(init)):
					if (!exprMayMentionIdent(sliceInit, name)
						&& targets.indexOf(name) < 0
						&& !stmtsMayPushVecRange(stmts, j + 1, blockIdx, name)
						&& stmtsAlwaysPushOnIdent(iterBody, name)) {
						targets.push(name);
					}
				case _:
			}
		}
		if (targets.length == 0) return false;
		w.writeln("{");
		w.indent();
		for (p in prefixStmts) {
			printStmt(w, p);
		}
		for (t in targets) {
			w.writeln(t + ".reserve(" + sliceName + ".len());");
		}
		printStmt(w, loopStmt);
		w.dedent();
		w.writeln("}");
		return true;
	}

	static function isSliceOrVecBorrowType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyArray(_, _): true;
			case TTyNamed(_, "Vec", _): true;
			case TTyExt(RTRef(_, _, inner)): isSliceOrVecBorrowType(inner);
			case TTyExt(RTSlice(_, _)): true;
			case _: false;
		};
	}

	static function tryPrintLazyFilteredVecPushLoop(
		w:SourceWriter,
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		loopIdx:Int,
		itemName:String,
		endExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Bool {
		if (loopIdx <= 0 || body.length != 1) return false;
		var prevEmptyVec = switch (stmts[loopIdx - 1]) {
			case SLocal(vName, vTy, TMVar, init, _) if (init != null && vecElementType(vTy) != null && isEmptyVecInitExpr(init)): vName;
			case _: null;
		};
		if (prevEmptyVec == null) return false;
		switch (body[0]) {
			case SIf(cond, [SExpr(pushExpr, _)], null, _):
				var pushArg:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = switch (pushExpr.kind) {
					case ECall(TCTMethod({kind: EIdent(id)}, "push"), [arg]) if (id == prevEmptyVec): arg;
					case _: null;
				};
				if (pushArg == null) return false;
				if (exprMayMentionIdent(endExpr, prevEmptyVec)
					|| exprMayMentionIdent(cond, prevEmptyVec)
					|| exprMayMentionIdent(pushArg, prevEmptyVec)) {
					return false;
				}
				var endStr = RustPrinterExpr.printRootExpr(endExpr);
				var lenName = "__brbr_len_" + itemName;
				var condStr = RustPrinterExpr.printCondExpr(cond);
				var argStr = RustPrinterExpr.printRootExpr(pushArg);
				w.writeln("let " + lenName + ": i32 = " + endStr + ";");
				w.writeln("for " + itemName + " in 0.." + lenName + " {");
				w.indent();
				w.writeln("if " + condStr + " {");
				w.indent();
				w.writeln("if " + prevEmptyVec + ".capacity() == 0 {");
				w.indent();
				w.writeln(prevEmptyVec + ".reserve((" + lenName + " - " + itemName + ") as usize);");
				w.dedent();
				w.writeln("}");
				w.writeln(prevEmptyVec + ".push(" + argStr + ");");
				w.dedent();
				w.writeln("}");
				w.dedent();
				w.writeln("}");
				return true;
			case _:
				return false;
		}
	}

	static function isEmptyVecInitExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		switch (e.kind) {
			case EArrayLit(items): if (items.length == 0) return true;
			case EExt(REPathCall(segs, args)) if (args.length == 0 && segs.length >= 2 && segs[segs.length - 1] == "new" && StringTools.startsWith(segs[0], "Vec")): return true;
			case ECall(TCTStaticMethod(cls, "new"), args) if (args.length == 0 && StringTools.startsWith(cls, "Vec")): return true;
			case _:
		}
		var s = StringTools.trim(RustPrinterExpr.printRootExpr(e));
		return s == "vec![]" || s == "Vec::new()" || (StringTools.startsWith(s, "Vec::<") && StringTools.endsWith(s, ">::new()"));
	}

	static function stmtsMayPushVec(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		startIdx:Int,
		name:String
	):Bool {
		for (j in startIdx...stmts.length) {
			if (stmtMayPushVec(stmts[j], name)) return true;
		}
		return false;
	}

	static function stmtMayPushVec(
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):Bool {
		return switch (stmt) {
			case SExpr(e, _): exprMayPushVec(e, name);
			case SLocal(_, _, _, init, _): init != null && exprMayPushVec(init, name);
			case SIf(_, thenB, elseB, _):
				stmtsMayPushVec(thenB, 0, name) || (elseB != null && stmtsMayPushVec(elseB, 0, name));
			case SWhile(_, body, _) | SDoWhile(body, _, _) | SForIter(_, _, body, _) | SForRange(_, _, _, _, body, _) | SBlock(body, _):
				stmtsMayPushVec(body, 0, name);
			case _: false;
		};
	}

	static function exprMayPushVec(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):Bool {
		return switch (e.kind) {
			case ECall(TCTMethod({kind: EIdent(id)}, "push"), _): id == name;
			case EBlockExpr(stmts, tail):
				stmtsMayPushVec(stmts, 0, name) || (tail != null && exprMayPushVec(tail, name));
			case EExt(REBlockUnit(stmts)):
				stmtsMayPushVec(stmts, 0, name);
			case _: false;
		};
	}

	static function isDeclaredLocalBefore(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, endIdx:Int, id:String):Bool {
		for (j in 0...endIdx) {
			switch (stmts[j]) {
				case SLocal(n, _, _, _, _) if (n == id): return true;
				case _:
			}
		}
		return false;
	}

	static function isOwnedLocalDeclaredBefore(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, endIdx:Int, id:String):Bool {
		for (j in 0...endIdx) {
			switch (stmts[j]) {
				case SLocal(n, ty, _, _, _) if (n == id):
					return switch (ty) {
						case TTyExt(RTRef(_, _, _)): false;
						case _: true;
					};
				case _:
			}
		}
		return false;
	}

	static function isSortedMapTableTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyExt(RTRef(_, _, inner)): isSortedMapTableTy(inner);
			case TTyNamed(mod, name, _):
				(name == "SortedMapTable" || name == "SortedMap")
					|| (mod == "std.SortedMap" || mod == "runtime.SortedMapTable" || mod == "crate::runtime::sorted_table");
			case _: false;
		};
	}

	static function isEmptyVecExpr(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (expr.kind) {
			case EArrayLit(es): es.length == 0;
			case EExt(REVecMacro(es)): es.length == 0;
			case ECall(TCTStaticMethod("Vec", "new"), args): args.length == 0;
			case _: false;
		};
	}

	static function extractSortedMapVecGet(
		optName:String,
		optTy:Null<TType<RustTyExt>>,
		optInit:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		nextStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>
	):Null<{valName:String, vecTy:TType<RustTyExt>, mapRecv:TExpr<RustStmtExt, RustExprExt, RustTyExt>, keyArg:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> {
		if (optTy == null) return null;
		var mapRecv:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = null;
		var keyArg:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = null;
		switch (optInit.kind) {
			case ECall(TCTMethod(recv, "get"), args) if (args.length == 1 && isSortedMapTableTy(recv.ty)):
				mapRecv = recv;
				keyArg = args[0];
			case _:
				return null;
		}
		return switch (nextStmt) {
			case SLocal(valName, vecTy, TMLet, matchInit, _) if (matchInit != null && valName != optName && vecElementType(vecTy) != null):
				switch (matchInit.kind) {
					case EExt(REMatchArm({kind: EIdent(subjName)}, arms)) if (subjName == optName && arms.length == 2):
						var someOk = false;
						var wildOk = false;
						for (arm in arms) {
							if (arm.guard != null) return null;
							switch (arm.pat) {
								case PEnum(t, "Some", [PBind(bind, _)]) if (t == "Option" || t == "" || StringTools.endsWith(t, "::Option")):
									switch (arm.value.kind) {
										case EIdent(v) if (v == bind): someOk = true;
										case _:
									}
								case PWildcard:
									if (isEmptyVecExpr(arm.value)) wildOk = true;
								case _:
							}
						}
						if (someOk && wildOk) {
							{valName: valName, vecTy: vecTy, mapRecv: mapRecv, keyArg: keyArg};
						} else {
							null;
						}
					case _:
						null;
				}
			case _:
				null;
		};
	}

	static function isVecIdentReadOnlyBorrowedInStmts(
		valName:String,
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		startIdx:Int
	):Bool {
		for (j in startIdx...stmts.length) {
			if (!isVecIdentReadOnlyBorrowedInStmt(valName, stmts[j])) return false;
		}
		return true;
	}

	static function isVecIdentReadOnlyBorrowedInStmt(
		valName:String,
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>
	):Bool {
		return switch (stmt) {
			case SLocal(_, _, _, init, _):
				init == null || isVecIdentReadOnlyBorrowedInExpr(valName, init);
			case SExpr(e, _):
				isVecIdentReadOnlyBorrowedInExpr(valName, e);
			case SReturn(e, _):
				e == null || isVecIdentReadOnlyBorrowedInExpr(valName, e);
			case SAssign(t, _, v, _):
				!exprMayMentionIdent(t, valName) && isVecIdentReadOnlyBorrowedInExpr(valName, v);
			case SIf(cond, thenB, elseB, _):
				isVecIdentReadOnlyBorrowedInExpr(valName, cond)
					&& isVecIdentReadOnlyBorrowedInStmts(valName, thenB, 0)
					&& (elseB == null || isVecIdentReadOnlyBorrowedInStmts(valName, elseB, 0));
			case SForRange(_, s, e, _, body, _):
				isVecIdentReadOnlyBorrowedInExpr(valName, s)
					&& isVecIdentReadOnlyBorrowedInExpr(valName, e)
					&& isVecIdentReadOnlyBorrowedInStmts(valName, body, 0);
			case SBlock(body, _):
				isVecIdentReadOnlyBorrowedInStmts(valName, body, 0);
			case _:
				!stmtMayMentionIdent(stmt, valName);
		};
	}

	static function isVecIdentReadOnlyBorrowedInExpr(
		valName:String,
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):Bool {
		return switch (expr.kind) {
			case EIdent(id): id != valName;
			case ELit(_) | EQualifiedIdent(_, _): true;
			case EExt(RERef(false, {kind: EIdent(id)})) if (id == valName): true;
			case EExt(RERef(false, inner)): isVecIdentReadOnlyBorrowedInExpr(valName, inner);
			case EExt(RERef(true, inner)): !exprMayMentionIdent(inner, valName);
			case EExt(REDeref(inner) | REClone(inner) | RETryOp(inner) | REVecWithCapacity(inner) | RERcRefCellNew(inner) | REBoxNew(inner)):
				isVecIdentReadOnlyBorrowedInExpr(valName, inner);
			case EExt(REPathCall(_, args) | REVecMacro(args) | RESliceLit(args) | REFormatMacro(_, args)):
				for (a in args) {
					if (!isVecIdentReadOnlyBorrowedInExpr(valName, a)) return false;
				}
				true;
			case ECall(target, args):
				var targetOk = switch (target) {
					case TCTMethod({kind: EIdent(id)}, mName) if (id == valName):
						mName == "len" || mName == "is_empty" || mName == "get";
					case TCTMethod(recv, _): isVecIdentReadOnlyBorrowedInExpr(valName, recv);
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _): true;
					case TCTClosure(callee): isVecIdentReadOnlyBorrowedInExpr(valName, callee);
				};
				if (!targetOk) return false;
				for (a in args) {
					if (!isVecIdentReadOnlyBorrowedInExpr(valName, a)) return false;
				}
				true;
			case EIndex({kind: EIdent(id)}, idx) if (id == valName):
				isVecIdentReadOnlyBorrowedInExpr(valName, idx);
			case EIndex(a, idx):
				isVecIdentReadOnlyBorrowedInExpr(valName, a) && isVecIdentReadOnlyBorrowedInExpr(valName, idx);
			case EBinary(_, l, r):
				isVecIdentReadOnlyBorrowedInExpr(valName, l) && isVecIdentReadOnlyBorrowedInExpr(valName, r);
			case EUnary(_, inner) | ECast(inner, _, _):
				isVecIdentReadOnlyBorrowedInExpr(valName, inner);
			case ECond(c, t, e):
				isVecIdentReadOnlyBorrowedInExpr(valName, c)
					&& isVecIdentReadOnlyBorrowedInExpr(valName, t)
					&& isVecIdentReadOnlyBorrowedInExpr(valName, e);
			case _:
				!exprMayMentionIdent(expr, valName);
		};
	}

	static function stmtsMayMentionIdent(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, startIdx:Int, id:String):Bool {
		for (j in startIdx...stmts.length) {
			if (stmtMayMentionIdent(stmts[j], id)) return true;
		}
		return false;
	}

	static function exprUnconditionallyAssignsLocal(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case EExt(REBlockUnit(stmts)) if (stmts.length > 0):
				stmtsUnconditionallyAssignLocal(stmts, name);
			case EBlockExpr(stmts, tail):
				stmtsUnconditionallyAssignLocal(stmts, name) || (tail != null && exprUnconditionallyAssignsLocal(tail, name));
			case _: false;
		};
	}
}
