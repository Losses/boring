package brbr.targets.ts.ast;

import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.ts.ast.TsExt.TsExprExt;
import brbr.targets.ts.ast.TsExt.TsStmtExt;
import brbr.targets.ts.ast.TsExt.TsTyExt;

/**
 * Prints TypeScript statements from the two-layer Target AST using SourceWriter.
 */
class TsPrinterStmt {
	static function isArrayLikeIter(ty:Null<TType<TsTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyArray(_, _): true;
			case TTyNamed(fullName, localName, _):
				fullName == "Array" || fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray"
					|| localName == "Array" || localName == "ReadonlyArray";
			case TTyNullable(inner): isArrayLikeIter(inner);
			case _: false;
		};
	}

	static function emitForIter(itemName:String, iter:TExpr<TsStmtExt, TsExprExt, TsTyExt>, body:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>, writer:SourceWriter):Void {
		var iterExpr = TsPrinterExpr.printExpr(iter, writer);
		writer.writeln("{");
		writer.indent();
		if (isArrayLikeIter(iter.ty)) {
			var srcName = "_for_src_" + itemName;
			var idxName = "_for_i_" + itemName;
			var lenName = "_for_n_" + itemName;
			writer.writeln("const " + srcName + " = " + iterExpr + ";");
			writer.writeln("for (let " + idxName + " = 0, " + lenName + " = " + srcName + ".length; " + idxName + " < " + lenName + "; " + idxName + " += 1) {");
			writer.indent();
			writer.writeln("const " + itemName + " = " + srcName + "[" + idxName + "]!;");
		} else {
			var iterName = "_for_iter_" + itemName;
			var stepName = "_for_step_" + itemName;
			writer.writeln("const " + iterName + " = (" + iterExpr + ")[Symbol.iterator]();");
			writer.writeln("for (;;) {");
			writer.indent();
			writer.writeln("const " + stepName + " = " + iterName + ".next();");
			writer.writeln("if (" + stepName + ".done) break;");
			writer.writeln("const " + itemName + " = " + stepName + ".value;");
		}
		printStmts(body, writer);
		writer.dedent();
		writer.writeln("}");
		writer.dedent();
		writer.writeln("}");
	}
	public static function printStmts(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		writer:SourceWriter
	):Void {
		var i = 0;
		while (i < stmts.length) {
			printStmt(stmts[i], writer);
			i = i + 1;
		}
	}

	public static function printStmt(
		stmt:TStmt<TsStmtExt, TsExprExt, TsTyExt>,
		writer:SourceWriter
	):Void {
		switch (stmt) {
			case SLocal(name, ty, mutability, init, _):
				var flattened = false;
				if (init != null && ty != null) {
					switch (init.kind) {
						case EBlockExpr(stmts, tail) if (tail != null && !stmtsDeclareLocal(stmts, name)):
							writer.writeln("let " + name + ": " + TsPrinterType.printType(ty) + ";");
							writer.writeln("{");
							writer.indent();
							printStmts(stmts, writer);
							writer.writeln(name + " = " + TsPrinterExpr.printExpr(tail, writer) + ";");
							writer.dedent();
							writer.writeln("}");
							flattened = true;
						case _:
					}
				}
				if (!flattened) {
					var kw = mutabilityKeyword(mutability);
					var needsBang = init == null && mutability == TMVar && ty != null && switch (ty) {
						case TTyNullable(_) | TTyScalar(TSVoid) | TTyExt(TTVoid) | TTyExt(TTUnknown): false;
						case _: true;
					};
					var bangText = needsBang ? "!" : "";
					var tyText = ty != null ? ": " + TsPrinterType.printType(ty) : "";
					var initText = if (init != null) {
						var isBigIntTy = ty != null && switch (ty) { case TTyScalar(TSInt64 | TSUInt64): true; case _: false; };
						var coercedInit = if (isBigIntTy) switch (init.kind) {
							case ELit(TLInt(v, bits, signed)) if (bits != 64):
								CoreAst.mkExpr(ELit(TLInt(v, 64, signed)), init.ty, init.span);
							case EUnary(TUNeg, inner):
								switch (inner.kind) {
									case ELit(TLInt(v, bits, signed)) if (bits != 64):
										CoreAst.mkExpr(EUnary(TUNeg, CoreAst.mkExpr(ELit(TLInt(v, 64, signed)), inner.ty, inner.span)), init.ty, init.span);
									case _: init;
								}
							case ECall(TCTStaticMethod("IntOps", "from"), _):
								CoreAst.mkExpr(ECall(TCTFreeFunc("BigInt", null), [init]), ty, init.span);
							case _: init;
						} else init;
						" = " + TsPrinterExpr.printExpr(coercedInit, writer);
					} else "";
					writer.writeln(kw + " " + name + bangText + tyText + initText + ";");
				}
			case SAssign(target, op, value, sp):
				var bareTarget = unwrapIndexRead(target);
				var flattenedAssign = false;
				if (op == null) {
					switch ([bareTarget.kind, value.kind]) {
						case [EIdent(lhsName), EBlockExpr(stmts, tail)] if (tail != null && !stmtsDeclareLocal(stmts, lhsName)):
							writer.writeln("{");
							writer.indent();
							printStmts(stmts, writer);
							writer.writeln(lhsName + " = " + TsPrinterExpr.printExpr(tail, writer) + ";");
							writer.dedent();
							writer.writeln("}");
							flattenedAssign = true;
						case _:
					}
				}
				if (!flattenedAssign) {
					if (op != null && (bareTarget != target || isBareIndex(target))) {
						var idxPair:Null<{recv:TExpr<TsStmtExt, TsExprExt, TsTyExt>, idx:TExpr<TsStmtExt, TsExprExt, TsTyExt>}> = switch (bareTarget.kind) {
							case EIndex(r, ix): {recv: r, idx: ix};
							case _: null;
						};
						var fieldPair:Null<{recv:TExpr<TsStmtExt, TsExprExt, TsTyExt>, field:String}> = switch (bareTarget.kind) {
							case EField(r, f): {recv: r, field: f};
							case _: null;
						};
						var rhsHasEffects = exprMayHaveSideEffects(value);
						var needsRecvTmp = idxPair != null && switch (idxPair.recv.kind) {
							case EIdent(_): rhsHasEffects;
							case ELit(_): false;
							case _: true;
						};
						var needsIdxTmp = idxPair != null && switch (idxPair.idx.kind) {
							case EIdent(_): rhsHasEffects;
							case ELit(_): false;
							case _: true;
						};
						var needsFieldRecvTmp = fieldPair != null && switch (fieldPair.recv.kind) {
							case EIdent(_): rhsHasEffects;
							case ELit(_): false;
							case _: true;
						};
						if (idxPair != null && (needsRecvTmp || needsIdxTmp)) {
							writer.writeln("{");
							writer.indent();
							var effRecv = idxPair.recv;
							var effIdx = idxPair.idx;
							if (needsRecvTmp) {
								writer.writeln("const _cidx_r = " + TsPrinterExpr.printExpr(idxPair.recv, writer) + ";");
								effRecv = CoreAst.mkExpr(EIdent("_cidx_r"), idxPair.recv.ty, sp);
							}
							if (needsIdxTmp) {
								writer.writeln("const _cidx_k = " + TsPrinterExpr.printExpr(idxPair.idx, writer) + ";");
								effIdx = CoreAst.mkExpr(EIdent("_cidx_k"), idxPair.idx.ty, sp);
							}
							var cachedBare = CoreAst.mkExpr(EIndex(effRecv, effIdx), bareTarget.ty, sp);
							var readLhs = CoreAst.mkExpr(EExt(TENonNullAssert(cachedBare)), target.ty, sp);
							var expandedRhs = CoreAst.mkExpr(EBinary(op, readLhs, value), value.ty, sp);
							writer.writeln(
								TsPrinterExpr.printExpr(cachedBare, writer)
								+ " = "
								+ TsPrinterExpr.printExpr(expandedRhs, writer) + ";"
							);
							writer.dedent();
							writer.writeln("}");
						} else if (fieldPair != null && needsFieldRecvTmp) {
							writer.writeln("{");
							writer.indent();
							writer.writeln("const _cfield_r = " + TsPrinterExpr.printExpr(fieldPair.recv, writer) + ";");
							var effRecv = CoreAst.mkExpr(EIdent("_cfield_r"), fieldPair.recv.ty, sp);
							var cachedBare = CoreAst.mkExpr(EField(effRecv, fieldPair.field), bareTarget.ty, sp);
							var readLhs = CoreAst.mkExpr(EExt(TENonNullAssert(cachedBare)), target.ty, sp);
							var expandedRhs = CoreAst.mkExpr(EBinary(op, readLhs, value), value.ty, sp);
							writer.writeln(
								TsPrinterExpr.printExpr(cachedBare, writer)
								+ " = "
								+ TsPrinterExpr.printExpr(expandedRhs, writer) + ";"
							);
							writer.dedent();
							writer.writeln("}");
						} else {
							var readLhs = bareTarget != target
								? target
								: CoreAst.mkExpr(EExt(TENonNullAssert(target)), target.ty, sp);
							var expandedRhs = CoreAst.mkExpr(EBinary(op, readLhs, value), value.ty, sp);
							writer.writeln(
								TsPrinterExpr.printExpr(bareTarget, writer)
								+ " = "
								+ TsPrinterExpr.printExpr(expandedRhs, writer) + ";"
							);
						}
					} else {
						var opStr = op != null ? TsPrinterExpr.binOpText(op) + "=" : "=";
						writer.writeln(
							TsPrinterExpr.printExpr(bareTarget, writer)
							+ " " + opStr + " "
							+ TsPrinterExpr.printExpr(value, writer) + ";"
						);
					}
				}
			case SExpr(expr, _):
				switch (expr.kind) {
					case EBlockExpr(stmts, tail):
						if (stmts.length == 1 && tail == null) {
							printStmt(stmts[0], writer);
						} else {
							writer.writeln("{");
							writer.indent();
							printStmts(stmts, writer);
							if (tail != null) {
								writer.writeln(TsPrinterExpr.printExprStmtStart(tail, writer) + ";");
							}
							writer.dedent();
							writer.writeln("}");
						}
					case ECall(callee, args) if (args.length == 1):
						switch (args[0].kind) {
							case EBlockExpr(stmts, tail) if (tail != null):
								writer.writeln("{");
								writer.indent();
								printStmts(stmts, writer);
								writer.writeln(TsPrinterExpr.printCall(callee, [tail], writer) + ";");
								writer.dedent();
								writer.writeln("}");
							case _:
								writer.writeln(TsPrinterExpr.printExprStmtStart(expr, writer) + ";");
						}
					case _:
						writer.writeln(TsPrinterExpr.printExprStmtStart(expr, writer) + ";");
				}
			case SIf(cond, thenBranch, elseBranch, _):
				writer.writeln("if (" + TsPrinterExpr.printExpr(cond, writer) + ") {");
				writer.indent();
				printStmts(thenBranch, writer);
				writer.dedent();
				if (elseBranch != null && elseBranch.length > 0) {
					writer.writeln("} else {");
					writer.indent();
					printStmts(elseBranch, writer);
					writer.dedent();
				}
				writer.writeln("}");
			case SWhile(cond, body, _):
				writer.writeln("while (" + TsPrinterExpr.printExpr(cond, writer) + ") {");
				writer.indent();
				printStmts(body, writer);
				writer.dedent();
				writer.writeln("}");
			case SDoWhile(body, cond, _):
				writer.writeln("do {");
				writer.indent();
				printStmts(body, writer);
				writer.dedent();
				writer.writeln("} while (" + TsPrinterExpr.printExpr(cond, writer) + ");");
			case SForIter(itemName, iter, body, _):
				emitForIter(itemName, iter, body, writer);
			case SForRange(itemName, start, end, inclusive, body, _):
				var cmp = inclusive ? "<=" : "<";
				var startText = TsPrinterExpr.printExpr(start, writer);
				var endText = TsPrinterExpr.printExpr(end, writer);
				var isSimpleBound = switch (end.kind) {
					case ELit(_): true;
					case EIdent(endName): !stmtsWriteIdent(body, endName);
					case _: false;
				};
				if (!isSimpleBound) {
					var boundName = "_" + itemName + "_bound";
					writer.writeln(
						"for (let " + itemName + " = " + startText + ", " + boundName + " = " + endText
						+ "; " + itemName + " " + cmp + " " + boundName
						+ "; " + itemName + "++) {"
					);
				} else {
					writer.writeln(
						"for (let " + itemName + " = " + startText
						+ "; " + itemName + " " + cmp + " " + endText
						+ "; " + itemName + "++) {"
					);
				}
				writer.indent();
				printStmts(body, writer);
				writer.dedent();
				writer.writeln("}");
			case SSwitch(subject, arms, defaultArm, _):
				var useIfChain = false;
				var gi = 0;
				while (gi < arms.length) {
					if (arms[gi].guard != null || patternNeedsIfChain(arms[gi].pattern)) {
						useIfChain = true;
						break;
					}
					gi = gi + 1;
				}
				if (useIfChain) {
					printSwitchAsIfChain(subject, arms, defaultArm, writer);
				} else {
					writer.writeln("switch (" + TsPrinterExpr.printExpr(subject, writer) + ") {");
					writer.indent();
					var i = 0;
					while (i < arms.length) {
						var arm = arms[i];
						var flatPatterns:Array<TPattern<TsStmtExt, TsExprExt, TsTyExt>> = [];
						flattenOrPattern(arm.pattern, flatPatterns);
						var hasWildcard = false;
						var pi = 0;
						while (pi < flatPatterns.length) {
							switch (flatPatterns[pi]) {
								case PWildcard: hasWildcard = true;
								case _:
							}
							pi = pi + 1;
						}
						if (hasWildcard || flatPatterns.length == 0) {
							writer.writeln("default: {");
						} else {
							var pj = 0;
							while (pj < flatPatterns.length - 1) {
								writer.writeln("case " + printPatternLabel(flatPatterns[pj], writer) + ":");
								pj = pj + 1;
							}
							writer.writeln("case " + printPatternLabel(flatPatterns[flatPatterns.length - 1], writer) + ": {");
						}
						writer.indent();
						printStmts(arm.body, writer);
						if (!endsWithTerminator(arm.body)) {
							writer.writeln("break;");
						}
						writer.dedent();
						writer.writeln("}");
						i = i + 1;
					}
					if (defaultArm != null) {
						writer.writeln("default: {");
						writer.indent();
						printStmts(defaultArm, writer);
						if (!endsWithTerminator(defaultArm)) {
							writer.writeln("break;");
						}
						writer.dedent();
						writer.writeln("}");
					}
					writer.dedent();
					writer.writeln("}");
				}
			case STryCatch(tryBody, errName, _, catchBody, finallyBody, _):
				writer.writeln("try {");
				writer.indent();
				printStmts(tryBody, writer);
				writer.dedent();
				var skipRedundantCatch = finallyBody != null && finallyBody.length > 0 && isTrivialRethrow(errName, catchBody);
				if (!skipRedundantCatch) {
					writer.writeln("} catch (" + errName + ": any) {");
					writer.indent();
					printStmts(catchBody, writer);
					writer.dedent();
				}
				if (finallyBody != null && finallyBody.length > 0) {
					writer.writeln("} finally {");
					writer.indent();
					printStmts(finallyBody, writer);
					writer.dedent();
				}
				writer.writeln("}");
			case SReturn(value, _):
				if (value != null) {
					switch (value.kind) {
						case EBlockExpr(stmts, tail):
							writer.writeln("{");
							writer.indent();
							printReturnBlockBody(stmts, tail, writer, new Map());
							writer.dedent();
							writer.writeln("}");
						case _:
							writer.writeln("return " + TsPrinterExpr.printExpr(value, writer) + ";");
					}
				} else {
					writer.writeln("return;");
				}
			case SThrow(value, _):
				writer.writeln("throw " + TsPrinterExpr.printExpr(value, writer) + ";");
			case SBreak(_):
				writer.writeln("break;");
			case SContinue(_):
				writer.writeln("continue;");
			case SBlock(stmts, _):
				writer.writeln("{");
				writer.indent();
				printStmts(stmts, writer);
				writer.dedent();
				writer.writeln("}");
			case SComment(text):
				writer.writeln("// " + text);
			case SExt(ext):
				printExt(ext, writer);
		}
	}

	static function printExt(ext:TsStmtExt, writer:SourceWriter):Void {
		switch (ext) {
			case TSConstDestruct(names, init):
				writer.writeln("const [" + names.join(", ") + "] = " + TsPrinterExpr.printExpr(init, writer) + ";");
			case TSTaggedUnionSwitch(subject, tagField, cases, defaultBody):
				writer.writeln("switch (" + TsPrinterExpr.printExpr(subject, writer) + "." + tagField + ") {");
				writer.indent();
				var i = 0;
				while (i < cases.length) {
					var c = cases[i];
					writer.writeln("case " + TsPrinterExpr.quoteString(c.tag) + ": {");
					writer.indent();
					printStmts(c.body, writer);
					if (!endsWithTerminator(c.body)) {
						writer.writeln("break;");
					}
					writer.dedent();
					writer.writeln("}");
					i = i + 1;
				}
				if (defaultBody != null) {
					writer.writeln("default: {");
					writer.indent();
					printStmts(defaultBody, writer);
					if (!endsWithTerminator(defaultBody)) {
						writer.writeln("break;");
					}
					writer.dedent();
					writer.writeln("}");
				}
				writer.dedent();
				writer.writeln("}");
			case TSForOf(itemName, iter, body):
				emitForIter(itemName, iter, body, writer);
			case TSStringBufReturnThread(varNames, callExpr):
				var callText = TsPrinterExpr.printExpr(callExpr, writer);
				if (varNames.length == 0) {
					writer.writeln(callText + ";");
				} else if (varNames.length == 1) {
					writer.writeln(varNames[0] + " = " + callText + ";");
				} else {
					writer.writeln("[" + varNames.join(", ") + "] = " + callText + ";");
				}
			case TSLabeledLoop(label, loop):
				writer.writeln(label + ":");
				printStmt(loop, writer);
			case TSLabeledBreak(label):
				writer.writeln("break " + label + ";");
		}
	}

	static function isBareIndex(expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>):Bool {
		return switch (expr.kind) {
			case EIndex(_, _): true;
			case _: false;
		};
	}

	static function unwrapIndexRead(expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		return switch (expr.kind) {
			case EExt(TENonNullAssert(inner)):
				switch (inner.kind) {
					case EIndex(_, _) | EField(_, _): inner;
					case _: expr;
				}
			case EExt(TENullishCoalesce(inner, {kind: ELit(TLNull)})):
				switch (inner.kind) {
					case EIndex(_, _) | EField(_, _): inner;
					case _: expr;
				}
			case _: expr;
		};
	}

	static function stmtsDeclareLocal(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		targetName:String
	):Bool {
		var i = 0;
		while (i < stmts.length) {
			var found = switch (stmts[i]) {
				case SLocal(n, _, _, _, _): n == targetName;
				case SBlock(inner, _): stmtsDeclareLocal(inner, targetName);
				case SIf(_, t, e, _): stmtsDeclareLocal(t, targetName) || (e != null && stmtsDeclareLocal(e, targetName));
				case _: false;
			};
			if (found) return true;
			i = i + 1;
		}
		return false;
	}

	public static function printReturnBlockBody(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		tail:Null<TExpr<TsStmtExt, TsExprExt, TsTyExt>>,
		writer:SourceWriter,
		seen:Map<String, Bool>,
		?priorStmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>
	):Void {
		var collides = false;
		if (seen.keys().hasNext() || (priorStmts != null && priorStmts.length > 0)) {
			var i = 0;
			while (i < stmts.length) {
				switch (stmts[i]) {
					case SLocal(name, _, _, _, _):
						if (seen.exists(name) || (priorStmts != null && stmtsUseIdent(priorStmts, name))) {
							collides = true;
							break;
						}
					case _:
				}
				i = i + 1;
			}
		}
		if (collides) {
			writer.writeln("{");
			writer.indent();
			printReturnBlockBody(stmts, tail, writer, new Map());
			writer.dedent();
			writer.writeln("}");
			return;
		}
		var tdzIdx = findTdzLocalIndex(stmts);
		if (tdzIdx >= 0) {
			var prefix = stmts.slice(0, tdzIdx);
			var tdzStmt = stmts[tdzIdx];
			var rest = stmts.slice(tdzIdx + 1);
			recordDirectLocals(prefix, seen);
			printStmts(prefix, writer);
			writer.writeln("{");
			writer.indent();
			var innerSeen:Map<String, Bool> = new Map();
			for (k in seen.keys()) innerSeen.set(k, true);
			recordDirectLocals([tdzStmt], innerSeen);
			printStmt(tdzStmt, writer);
			printReturnBlockBody(rest, tail, writer, innerSeen, [tdzStmt]);
			writer.dedent();
			writer.writeln("}");
			return;
		}
		recordDirectLocals(stmts, seen);
		printStmts(stmts, writer);
		if (tail != null) {
			switch (tail.kind) {
				case EBlockExpr(innerStmts, innerTail):
					var nextPrior = priorStmts != null ? priorStmts.concat(stmts) : stmts.copy();
					printReturnBlockBody(innerStmts, innerTail, writer, seen, nextPrior);
				case _:
					writer.writeln("return " + TsPrinterExpr.printExpr(tail, writer) + ";");
			}
		}
	}

	static function findTdzLocalIndex(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>
	):Int {
		var i = 0;
		while (i < stmts.length) {
			switch (stmts[i]) {
				case SLocal(name, _, _, init, _):
					if (init != null && exprUsesIdent(init, name)) {
						return i;
					}
					var j = 0;
					while (j < i) {
						if (stmtUsesIdent(stmts[j], name)) {
							return i;
						}
						j = j + 1;
					}
				case _:
			}
			i = i + 1;
		}
		return -1;
	}

	static function stmtsUseIdent(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		target:String
	):Bool {
		var i = 0;
		while (i < stmts.length) {
			if (stmtUsesIdent(stmts[i], target)) return true;
			i = i + 1;
		}
		return false;
	}

	static function stmtUsesIdent(
		stmt:TStmt<TsStmtExt, TsExprExt, TsTyExt>,
		target:String
	):Bool {
		return switch (stmt) {
			case SLocal(_, _, _, init, _):
				init != null && exprUsesIdent(init, target);
			case SAssign(lhs, _, rhs, _):
				exprUsesIdent(lhs, target) || exprUsesIdent(rhs, target);
			case SExpr(expr, _):
				exprUsesIdent(expr, target);
			case SIf(cond, t, e, _):
				exprUsesIdent(cond, target) || stmtsUseIdent(t, target) || (e != null && stmtsUseIdent(e, target));
			case SWhile(cond, body, _):
				exprUsesIdent(cond, target) || stmtsUseIdent(body, target);
			case SDoWhile(body, cond, _):
				stmtsUseIdent(body, target) || exprUsesIdent(cond, target);
			case SForIter(itemName, iter, body, _):
				exprUsesIdent(iter, target) || (itemName != target && stmtsUseIdent(body, target));
			case SForRange(itemName, start, end, _, body, _):
				exprUsesIdent(start, target) || exprUsesIdent(end, target) || (itemName != target && stmtsUseIdent(body, target));
			case SSwitch(subject, arms, defaultArm, _):
				exprUsesIdent(subject, target)
				|| (function() {
					var i = 0;
					while (i < arms.length) {
						var arm = arms[i];
						if ((arm.guard != null && exprUsesIdent(arm.guard, target)) || stmtsUseIdent(arm.body, target)) return true;
						i = i + 1;
					}
					return defaultArm != null && stmtsUseIdent(defaultArm, target);
				})();
			case STryCatch(tryBody, catchVar, _, catchBody, finallyBody, _):
				stmtsUseIdent(tryBody, target)
				|| (catchVar != target && stmtsUseIdent(catchBody, target))
				|| (finallyBody != null && stmtsUseIdent(finallyBody, target));
			case SReturn(value, _):
				value != null && exprUsesIdent(value, target);
			case SThrow(value, _):
				exprUsesIdent(value, target);
			case SBlock(body, _):
				stmtsUseIdent(body, target);
			case SBreak(_) | SContinue(_) | SComment(_):
				false;
			case SExt(ext):
				switch (ext) {
					case TSConstDestruct(_, init):
						exprUsesIdent(init, target);
					case TSTaggedUnionSwitch(subject, _, cases, defaultBody):
						exprUsesIdent(subject, target)
						|| (function() {
							var i = 0;
							while (i < cases.length) {
								if (stmtsUseIdent(cases[i].body, target)) return true;
								i = i + 1;
							}
							return defaultBody != null && stmtsUseIdent(defaultBody, target);
						})();
					case TSForOf(itemName, iter, body):
						exprUsesIdent(iter, target) || (itemName != target && stmtsUseIdent(body, target));
					case TSStringBufReturnThread(_, callExpr):
						exprUsesIdent(callExpr, target);
					case TSLabeledLoop(_, loop):
						stmtUsesIdent(loop, target);
					case TSLabeledBreak(_):
						false;
				}
		};
	}

	static function exprsUseIdent(
		exprs:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>>,
		target:String
	):Bool {
		var i = 0;
		while (i < exprs.length) {
			if (exprUsesIdent(exprs[i], target)) return true;
			i = i + 1;
		}
		return false;
	}

	static function exprUsesIdent(
		expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		target:String
	):Bool {
		return switch (expr.kind) {
			case ELit(_):
				false;
			case EIdent(name):
				name == target;
			case EQualifiedIdent(q, _):
				q == target;
			case EField(recv, _):
				exprUsesIdent(recv, target);
			case EIndex(recv, idx):
				exprUsesIdent(recv, target) || exprUsesIdent(idx, target);
			case ECall(t, args):
				(switch (t) {
					case TCTMethod(recv, _): exprUsesIdent(recv, target);
					case TCTFreeFunc(name, _): name == target;
					case TCTStaticMethod(typeName, _): typeName == target;
					case TCTClosure(callee): exprUsesIdent(callee, target);
					case TCTNew(_, _): false;
				}) || exprsUseIdent(args, target);
			case EUnary(_, operand):
				exprUsesIdent(operand, target);
			case EBinary(_, left, right):
				exprUsesIdent(left, target) || exprUsesIdent(right, target);
			case EArrayLit(elems) | ETupleLit(elems):
				exprsUseIdent(elems, target);
			case ERecordLit(_, fields):
				var i = 0;
				var found = false;
				while (i < fields.length) {
					if (exprUsesIdent(fields[i].value, target)) { found = true; break; }
					i = i + 1;
				}
				found;
			case ECond(cond, t, e):
				exprUsesIdent(cond, target) || exprUsesIdent(t, target) || exprUsesIdent(e, target);
			case ECast(inner, _, _):
				exprUsesIdent(inner, target);
			case ELambda(params, _, body):
				var shadowed = false;
				var i = 0;
				while (i < params.length) {
					if (params[i].name == target) { shadowed = true; break; }
					i = i + 1;
				}
				if (shadowed) false else switch (body) {
					case TLBExpr(e): exprUsesIdent(e, target);
					case TLBBlock(ss): stmtsUseIdent(ss, target);
				};
			case EBlockExpr(innerStmts, innerTail):
				stmtsUseIdent(innerStmts, target) || (innerTail != null && exprUsesIdent(innerTail, target));
			case EExt(ext):
				switch (ext) {
					case TENonNullAssert(inner) | TETypeof(inner) | TEMathFround(inner) | TERelNullEq(inner, _) | TEOptionalChain(inner, _) | TEIncDec(inner, _, _):
						exprUsesIdent(inner, target);
					case TEInlineObjectLit(fields):
						var i = 0;
						var found = false;
						while (i < fields.length) {
							if (exprUsesIdent(fields[i].value, target)) { found = true; break; }
							i = i + 1;
						}
						found;
					case TERuntimeHelperCall(_, args) | TETemplateLit(_, args):
						exprsUseIdent(args, target);
					case TENullishCoalesce(l, r) | TEStrictEq(l, r, _) | TEInstanceOf(l, r):
						exprUsesIdent(l, target) || exprUsesIdent(r, target);
				}
		};
	}

	static function recordDirectLocals(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		seen:Map<String, Bool>
	):Void {
		var i = 0;
		while (i < stmts.length) {
			switch (stmts[i]) {
				case SLocal(name, _, _, _, _):
					seen.set(name, true);
				case _:
			}
			i = i + 1;
		}
	}

	static function endsWithTerminator(stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>):Bool {
		if (stmts.length == 0) {
			return false;
		}
		return switch (stmts[stmts.length - 1]) {
			case SReturn(_, _) | SThrow(_, _) | SBreak(_) | SContinue(_) | SExt(TSLabeledBreak(_)): true;
			case _: false;
		};
	}

	static function mutabilityKeyword(mutability:TMutability):String {
		return switch (mutability) {
			case TMLet | TMConst | TMFinal: "const";
			case TMVar: "let";
		};
	}

	static function printPatternLabel(
		pat:TPattern<TsStmtExt, TsExprExt, TsTyExt>,
		writer:SourceWriter
	):String {
		return switch (pat) {
			case PLit(expr):
				TsPrinterExpr.printExpr(expr, writer);
			case PEnum(_, variantName, _):
				TsPrinterExpr.quoteString(variantName);
			case PBind(_, _) | PWildcard | PRecord(_):
				throw "Pattern kind cannot be printed as a switch case label";
			case POr(patterns):
				var parts:Array<String> = [];
				var i = 0;
				while (i < patterns.length) {
					parts.push(printPatternLabel(patterns[i], writer));
					i = i + 1;
				}
				parts.join(" | ");
		};
	}

	static function collectPatternBindings(
		subj:String,
		pat:TPattern<TsStmtExt, TsExprExt, TsTyExt>,
		out:Array<String>
	):Void {
		switch (pat) {
			case PBind(name, _):
				if (name != null && name != "" && name != "_") {
					out.push("const " + name + " = " + subj + ";");
				}
			case PRecord(fields):
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					collectPatternBindings(subj + "." + f.name, f.pattern, out);
					i = i + 1;
				}
			case POr(_):
				// Or-patterns must not bind inconsistently across alternatives in JS/TS.
			case _:
		}
	}

	static function flattenOrPattern(
		pat:TPattern<TsStmtExt, TsExprExt, TsTyExt>,
		out:Array<TPattern<TsStmtExt, TsExprExt, TsTyExt>>
	):Void {
		switch (pat) {
			case POr(patterns):
				var i = 0;
				while (i < patterns.length) {
					flattenOrPattern(patterns[i], out);
					i = i + 1;
				}
			case _:
				out.push(pat);
		}
	}

	static function stripTrailingBreak(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		if (stmts.length == 0) {
			return stmts;
		}
		return switch (stmts[stmts.length - 1]) {
			case SBreak(_): stmts.slice(0, stmts.length - 1);
			case _: stmts;
		};
	}

	static function buildSwitchPatternCond(
		subj:String,
		pat:TPattern<TsStmtExt, TsExprExt, TsTyExt>,
		writer:SourceWriter
	):String {
		return switch (pat) {
			case PWildcard | PBind(_, _): "true";
			case PLit(expr): subj + " === " + TsPrinterExpr.printExpr(expr, writer);
			case PEnum(_, variantName, _): subj + " === " + TsPrinterExpr.quoteString(variantName);
			case PRecord(fields):
				var parts:Array<String> = [];
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					parts.push(buildSwitchPatternCond(subj + "." + f.name, f.pattern, writer));
					i = i + 1;
				}
				parts.length > 0 ? parts.join(" && ") : "true";
			case POr(patterns):
				var parts:Array<String> = [];
				var i = 0;
				while (i < patterns.length) {
					parts.push(buildSwitchPatternCond(subj, patterns[i], writer));
					i = i + 1;
				}
				parts.length > 0 ? parts.join(" || ") : "false";
		};
	}

	static function patternNeedsIfChain(pat:TPattern<TsStmtExt, TsExprExt, TsTyExt>):Bool {
		return switch (pat) {
			case PBind(_, _) | PRecord(_): true;
			case POr(patterns):
				var i = 0;
				while (i < patterns.length) {
					if (patternNeedsIfChain(patterns[i])) return true;
					i = i + 1;
				}
				false;
			case _: false;
		};
	}

	static function printSwitchAsIfChain(
		subject:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		arms:Array<TSwitchArm<TsStmtExt, TsExprExt, TsTyExt>>,
		defaultArm:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>>,
		writer:SourceWriter
	):Void {
		var subjStr = TsPrinterExpr.printExpr(subject, writer);
		var needsTemp = switch (subject.kind) {
			case EIdent(_) | ELit(_): false;
			case _: true;
		};
		if (needsTemp) {
			writer.writeln("{");
			writer.indent();
			writer.writeln("const __boring_sw = " + subjStr + ";");
			subjStr = "__boring_sw";
		}
		var first = true;
		var i = 0;
		while (i < arms.length) {
			var arm = arms[i];
			var cond = buildSwitchPatternCond(subjStr, arm.pattern, writer);
			var bindings:Array<String> = [];
			collectPatternBindings(subjStr, arm.pattern, bindings);
			if (arm.guard != null) {
				var guardExpr = TsPrinterExpr.printExpr(arm.guard, writer);
				if (bindings.length > 0) {
					cond = "(" + cond + ") && (() => { " + bindings.join(" ") + " return (" + guardExpr + "); })()";
				} else {
					cond = "(" + cond + ") && (" + guardExpr + ")";
				}
			}
			var prefix = first ? "if (" : "} else if (";
			first = false;
			writer.writeln(prefix + cond + ") {");
			writer.indent();
			var bi = 0;
			while (bi < bindings.length) {
				writer.writeln(bindings[bi]);
				bi = bi + 1;
			}
			printStmts(stripTrailingBreak(arm.body), writer);
			writer.dedent();
			i = i + 1;
		}
		if (defaultArm != null) {
			var cleanDefault = stripTrailingBreak(defaultArm);
			if (first) {
				printStmts(cleanDefault, writer);
			} else {
				writer.writeln("} else {");
				writer.indent();
				printStmts(cleanDefault, writer);
				writer.dedent();
				writer.writeln("}");
			}
		} else if (!first) {
			writer.writeln("}");
		}
		if (needsTemp) {
			writer.dedent();
			writer.writeln("}");
		}
	}

	static function exprMayHaveSideEffects(e:TExpr<TsStmtExt, TsExprExt, TsTyExt>):Bool {
		return switch (e.kind) {
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _) | ELambda(_, _, _): false;
			case ECall(_, _) | EBlockExpr(_, _): true;
			case EField(recv, _): exprMayHaveSideEffects(recv);
			case EIndex(recv, idx): exprMayHaveSideEffects(recv) || exprMayHaveSideEffects(idx);
			case EUnary(_, operand): exprMayHaveSideEffects(operand);
			case EBinary(_, left, right): exprMayHaveSideEffects(left) || exprMayHaveSideEffects(right);
			case EArrayLit(elems) | ETupleLit(elems):
				var i = 0;
				var dirty = false;
				while (i < elems.length) {
					if (exprMayHaveSideEffects(elems[i])) {
						dirty = true;
						break;
					}
					i = i + 1;
				}
				dirty;
			case ERecordLit(_, fields):
				var i = 0;
				var dirty = false;
				while (i < fields.length) {
					if (exprMayHaveSideEffects(fields[i].value)) {
						dirty = true;
						break;
					}
					i = i + 1;
				}
				dirty;
			case ECond(cond, thenExpr, elseExpr):
				exprMayHaveSideEffects(cond) || exprMayHaveSideEffects(thenExpr) || exprMayHaveSideEffects(elseExpr);
			case ECast(inner, _, _): exprMayHaveSideEffects(inner);
			case EExt(ext):
				switch (ext) {
					case TEIncDec(_, _, _) | TERuntimeHelperCall(_, _): true;
					case TENonNullAssert(inner) | TETypeof(inner) | TERelNullEq(inner, _) | TEMathFround(inner): exprMayHaveSideEffects(inner);
					case TEOptionalChain(recv, _): exprMayHaveSideEffects(recv);
					case TENullishCoalesce(left, right) | TEStrictEq(left, right, _) | TEInstanceOf(left, right):
						exprMayHaveSideEffects(left) || exprMayHaveSideEffects(right);
					case TEInlineObjectLit(fields):
						var i = 0;
						var dirty = false;
						while (i < fields.length) {
							if (exprMayHaveSideEffects(fields[i].value)) {
								dirty = true;
								break;
							}
							i = i + 1;
						}
						dirty;
					case TETemplateLit(_, exprs):
						var i = 0;
						var dirty = false;
						while (i < exprs.length) {
							if (exprMayHaveSideEffects(exprs[i])) {
								dirty = true;
								break;
							}
							i = i + 1;
						}
						dirty;
				}
		};
	}

	static function exprsWriteIdent(exprs:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>>, name:String):Bool {
		var i = 0;
		while (i < exprs.length) {
			if (exprWritesIdent(exprs[i], name)) return true;
			i = i + 1;
		}
		return false;
	}

	static function exprWritesIdent(e:TExpr<TsStmtExt, TsExprExt, TsTyExt>, name:String):Bool {
		return switch (e.kind) {
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _) | ELambda(_, _, _): false;
			case EField(recv, _): exprWritesIdent(recv, name);
			case EIndex(recv, idx): exprWritesIdent(recv, name) || exprWritesIdent(idx, name);
			case ECall(target, args):
				var tHit = switch (target) {
					case TCTMethod(recv, _) | TCTClosure(recv): exprWritesIdent(recv, name);
					case _: false;
				};
				tHit || exprsWriteIdent(args, name);
			case EUnary(_, operand): exprWritesIdent(operand, name);
			case EBinary(_, left, right): exprWritesIdent(left, name) || exprWritesIdent(right, name);
			case EArrayLit(elems) | ETupleLit(elems): exprsWriteIdent(elems, name);
			case ERecordLit(_, fields):
				var i = 0;
				var hit = false;
				while (i < fields.length) {
					if (exprWritesIdent(fields[i].value, name)) {
						hit = true;
						break;
					}
					i = i + 1;
				}
				hit;
			case ECond(cond, thenExpr, elseExpr):
				exprWritesIdent(cond, name) || exprWritesIdent(thenExpr, name) || exprWritesIdent(elseExpr, name);
			case ECast(inner, _, _): exprWritesIdent(inner, name);
			case EBlockExpr(stmts, tail):
				stmtsWriteIdent(stmts, name) || (tail != null && exprWritesIdent(tail, name));
			case EExt(ext):
				switch (ext) {
					case TEIncDec(operand, _, _):
						switch (operand.kind) {
							case EIdent(id) if (id == name): true;
							case _: exprWritesIdent(operand, name);
						}
					case TENonNullAssert(inner) | TETypeof(inner) | TERelNullEq(inner, _) | TEMathFround(inner):
						exprWritesIdent(inner, name);
					case TEOptionalChain(recv, _): exprWritesIdent(recv, name);
					case TENullishCoalesce(left, right) | TEStrictEq(left, right, _) | TEInstanceOf(left, right):
						exprWritesIdent(left, name) || exprWritesIdent(right, name);
					case TERuntimeHelperCall(_, args) | TETemplateLit(_, args): exprsWriteIdent(args, name);
					case TEInlineObjectLit(fields):
						var i = 0;
						var hit = false;
						while (i < fields.length) {
							if (exprWritesIdent(fields[i].value, name)) {
								hit = true;
								break;
							}
							i = i + 1;
						}
						hit;
				}
		};
	}

	static function stmtsWriteIdent(stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>, name:String):Bool {
		var i = 0;
		while (i < stmts.length) {
			if (stmtWritesIdent(stmts[i], name)) return true;
			i = i + 1;
		}
		return false;
	}

	static function stmtWritesIdent(stmt:TStmt<TsStmtExt, TsExprExt, TsTyExt>, name:String):Bool {
		return switch (stmt) {
			case SLocal(_, _, _, init, _): init != null && exprWritesIdent(init, name);
			case SAssign(target, _, value, _):
				var tHit = switch (unwrapIndexRead(target).kind) {
					case EIdent(id) if (id == name): true;
					case _: exprWritesIdent(target, name);
				};
				tHit || exprWritesIdent(value, name);
			case SExpr(expr, _): exprWritesIdent(expr, name);
			case SIf(cond, thenBranch, elseBranch, _):
				exprWritesIdent(cond, name)
				|| stmtsWriteIdent(thenBranch, name)
				|| (elseBranch != null && stmtsWriteIdent(elseBranch, name));
			case SWhile(cond, body, _) | SDoWhile(body, cond, _):
				exprWritesIdent(cond, name) || stmtsWriteIdent(body, name);
			case SForIter(_, iter, body, _):
				exprWritesIdent(iter, name) || stmtsWriteIdent(body, name);
			case SForRange(_, start, end, _, body, _):
				exprWritesIdent(start, name) || exprWritesIdent(end, name) || stmtsWriteIdent(body, name);
			case SSwitch(subject, arms, defaultArm, _):
				var hit = exprWritesIdent(subject, name);
				if (!hit) {
					var i = 0;
					while (i < arms.length) {
						if ((arms[i].guard != null && exprWritesIdent(arms[i].guard, name)) || stmtsWriteIdent(arms[i].body, name)) {
							hit = true;
							break;
						}
						i = i + 1;
					}
				}
				hit || (defaultArm != null && stmtsWriteIdent(defaultArm, name));
			case STryCatch(tryBody, _, _, catchBody, finallyBody, _):
				stmtsWriteIdent(tryBody, name)
				|| stmtsWriteIdent(catchBody, name)
				|| (finallyBody != null && stmtsWriteIdent(finallyBody, name));
			case SReturn(value, _): value != null && exprWritesIdent(value, name);
			case SThrow(value, _): exprWritesIdent(value, name);
			case SBlock(inner, _): stmtsWriteIdent(inner, name);
			case SBreak(_) | SContinue(_) | SComment(_): false;
			case SExt(ext):
				switch (ext) {
					case TSConstDestruct(_, init): exprWritesIdent(init, name);
					case TSTaggedUnionSwitch(subject, _, cases, defaultBody):
						var hit = exprWritesIdent(subject, name);
						if (!hit) {
							var i = 0;
							while (i < cases.length) {
								if (stmtsWriteIdent(cases[i].body, name)) {
									hit = true;
									break;
								}
								i = i + 1;
							}
						}
						hit || (defaultBody != null && stmtsWriteIdent(defaultBody, name));
					case TSForOf(_, iter, body): exprWritesIdent(iter, name) || stmtsWriteIdent(body, name);
					case TSStringBufReturnThread(_, callExpr): exprWritesIdent(callExpr, name);
					case TSLabeledLoop(_, loop): stmtWritesIdent(loop, name);
					case TSLabeledBreak(_): false;
				}
		};
	}

	static function isTrivialRethrow(errName:String, catchBody:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>):Bool {
		if (catchBody.length != 1) return false;
		return switch (catchBody[0]) {
			case SThrow(val, _):
				switch (val.kind) {
					case EIdent(name): name == errName;
					case _: false;
				}
			case _: false;
		};
	}
}
