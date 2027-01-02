package brbr.targets.dart.ast;

import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.dart.ast.DartExt;

class DartPrinterStmt {
	static var loopLabelCounter:Int = 0;
	static var activeLoopLabel:String = "";
	static var insideSwitch:Bool = false;

	static var narrowedNonNullVars:Array<String> = [];

	public static function printStmts(
		w:SourceWriter,
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>
	):Void {
		for (stmt in stmts) {
			printStmt(w, stmt);
		}
	}

	public static function printBlock(
		w:SourceWriter,
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>
	):Void {
		w.writeln("{");
		w.indent();
		printStmts(w, stmts);
		w.dedent();
		w.writeln("}");
	}

	public static function printStmt(
		w:SourceWriter,
		stmt:TStmt<DartStmtExt, DartExprExt, DartTyExt>
	):Void {
		switch (stmt) {
			case SLocal(name, ty, mutability, init, _):
				var isLambdaInit = init != null && switch (init.kind) {
					case ELambda(_, _, _): true;
					case _: false;
				};
				var declPrefix = switch (mutability) {
					case TMConst:
						ty != null ? "const " + DartPrinterType.printType(ty) + " " : "const ";
					case TMLet | TMFinal:
						var mod = isLambdaInit ? "late final " : "final ";
						if (ty != null) {
							var pty = DartPrinterType.printType(ty);
							var isNonNullAssertInit = init != null && switch (init.kind) {
								case EExt(DENullAssert(_)): true;
								case _: false;
							};
							if (isNonNullAssertInit && StringTools.startsWith(name, "__boring_subj_") && StringTools.endsWith(pty, "?")) {
								pty = pty.substr(0, pty.length - 1);
							}
							mod + pty + " ";
						} else {
							mod;
						}
					case TMVar:
						var mod = isLambdaInit ? "late " : "";
						ty != null ? mod + DartPrinterType.printType(ty) + " " : (isLambdaInit ? "late var " : "var ");
				};
				if (init != null) {
					var effectiveInit = init;
					if (ty != null) {
						switch ([ty, init.kind]) {
							case [TTyNamed(_, "Option", args), EBlockExpr(stmts, tail)] if (args.length > 0):
								effectiveInit = CoreAst.mkExpr(EBlockExpr(DartPrinterExpr.refinePerceusOptionStmts(stmts, ty), tail), ty, init.span);
							case _:
						}
					}
					var initText = DartPrinterExpr.printExpr(effectiveInit);
					if (isLambdaInit && ty != null && mutability != TMConst) {
						w.writeln(declPrefix + name + ";");
						w.writeln(name + " = " + initText + ";");
						return;
					}
					if (ty != null) {
						var tyStr = DartPrinterType.printType(ty);
						var isBlockIife = switch (effectiveInit.kind) {
							case EBlockExpr(_, _): true;
							case _: false;
						};
						if (tyStr != "void" && tyStr != "dynamic" && tyStr != "Object?" && tyStr != "Object" && isBlockIife && StringTools.endsWith(initText, "})()")) {
							initText = "((" + tyStr + " Function() _f) => _f())" + initText.substr(0, initText.length - 2);
						}
					}
					var isIntLit = switch (init.kind) {
						case ELit(TLInt(_, _)): true;
						case EUnary(TUNeg | TUPlus, operand):
							switch (operand.kind) {
								case ELit(TLInt(_, _)): true;
								case _: false;
							}
						case _: false;
					};
					var isIntOpsFrom = switch (init.kind) {
						case ECall(TCTStaticMethod("IntOps", "from"), _): true;
						case ECall(TCTMethod(recv, "from"), _) if (switch (recv.kind) {
							case EIdent("IntOps"): true;
							case _: false;
						}): true;
						case _: false;
					};
					if (ty != null && DartPrinterType.printType(ty) == "fixnum.Int64" && (isIntLit || isIntOpsFrom)) {
						initText = "fixnum.Int64(" + initText + ")";
					}
					if (ty != null && !StringTools.endsWith(DartPrinterType.printType(ty), "?")) {
						switch (init.kind) {
							case EIdent(inm) if (narrowedNonNullVars.indexOf(inm) >= 0 && effectiveInit == init):
								initText = initText + "!";
							case _:
						}
					}
					w.writeln(declPrefix + name + " = " + initText + ";");
				} else {
					w.writeln(declPrefix + name + ";");
				}
			case SAssign(target, op, value, _):
				if (op == null) {
					switch (target.kind) {
						case EIndex(recv, idx) if (switch (recv.ty) {
							case TTyArray(_, false): true;
							case _: false;
						}):
							w.writeln("runtime.listSetGrowNonNull(" + DartPrinterExpr.printExpr(recv) + ", " + DartPrinterExpr.printExpr(idx) + ", " + DartPrinterExpr.printExpr(value) + ");");
							return;
						case _:
					}
				}
				var opStr = op != null ? DartPrinterExpr.printBinOp(op) + "=" : "=";
				var valText = DartPrinterExpr.printExpr(value);
				if (op == null) {
					var tgtIsDouble = switch (target.ty) {
						case TTyFloat(64, _): true;
						case TTyNullable(TTyFloat(64, _)): true;
						case _: false;
					};
					var valIsInt32 = switch (value.ty) {
						case TTyScalar(TSInt32): true;
						case _: false;
					};
					if (tgtIsDouble && valIsInt32) {
						valText = "(" + valText + ").toDouble()";
					}
				}
				var targetText = DartPrinterExpr.printExpr(target);
				switch (target.kind) {
					case EField(recv, fld):
						switch (recv.kind) {
							case EIdent(rnm) if (narrowedNonNullVars.indexOf(rnm) >= 0):
								targetText = rnm + "!." + fld;
							case _:
						}
					case _:
				}
				w.writeln(targetText + " " + opStr + " " + valText + ";");
			case SExpr(expr, _):
				w.writeln(DartPrinterExpr.printExpr(expr) + ";");
			case SIf(cond, thenBranch, elseBranch, _):
				w.writeln("if (" + DartPrinterExpr.printExpr(cond) + ") {");
				w.indent();
				var narrowVar:Null<String> = switch (cond.kind) {
					case EBinary(TBNotEq, lhs, rhs):
						switch ([lhs.kind, rhs.kind]) {
							case [EIdent(nm), ELit(TLNull)]: nm;
							case [ELit(TLNull), EIdent(nm)]: nm;
							case _: null;
						}
					case _: null;
				};
				var didPushNarrow = false;
				if (narrowVar != null && narrowedNonNullVars.indexOf(narrowVar) < 0 && !stmtsReassignOrShadow(thenBranch, narrowVar)) {
					narrowedNonNullVars.push(narrowVar);
					didPushNarrow = true;
				}
				printStmts(w, thenBranch);
				if (didPushNarrow) {
					narrowedNonNullVars.pop();
				}
				w.dedent();
				if (elseBranch != null && elseBranch.length > 0) {
					w.writeln("} else {");
					w.indent();
					printStmts(w, elseBranch);
					w.dedent();
				}
				w.writeln("}");
			case SWhile(cond, body, _):
				var prevLabel = activeLoopLabel;
				var prevInSwitch = insideSwitch;
				var lbl = beginLoopLabel(w, body);
				w.writeln("while (" + DartPrinterExpr.printExpr(cond) + ") {");
				w.indent();
				printStmts(w, body);
				w.dedent();
				w.writeln("}");
				activeLoopLabel = prevLabel;
				insideSwitch = prevInSwitch;
			case SDoWhile(body, cond, _):
				var prevLabel = activeLoopLabel;
				var prevInSwitch = insideSwitch;
				var lbl = beginLoopLabel(w, body);
				w.writeln("do {");
				w.indent();
				printStmts(w, body);
				w.dedent();
				w.writeln("} while (" + DartPrinterExpr.printExpr(cond) + ");");
				activeLoopLabel = prevLabel;
				insideSwitch = prevInSwitch;
			case SForIter(itemName, iter, body, _):
				var prevLabel = activeLoopLabel;
				var prevInSwitch = insideSwitch;
				var lbl = beginLoopLabel(w, body);
				w.writeln("for (final " + itemName + " in " + DartPrinterExpr.printExpr(iter) + ") {");
				w.indent();
				printStmts(w, body);
				w.dedent();
				w.writeln("}");
				activeLoopLabel = prevLabel;
				insideSwitch = prevInSwitch;
			case SForRange(itemName, start, end, inclusive, body, _):
				var prevLabel = activeLoopLabel;
				var prevInSwitch = insideSwitch;
				var loopName = itemName == "_" ? "__for_idx" : itemName;
				var cmp = inclusive ? " <= " : " < ";
				var endExpr = DartPrinterExpr.printExpr(end);
				var endRef = endExpr;
				var needsEndTmp = switch (end.kind) {
					case ELit(_) | EIdent(_) | EQualifiedIdent(_, _): false;
					case _: true;
				};
				if (needsEndTmp) {
					w.writeln("{");
					w.indent();
					var endTmp = "__for_end_" + loopName;
					w.writeln("final " + endTmp + " = " + endExpr + ";");
					endRef = endTmp;
				}
				var lbl = beginLoopLabel(w, body);
				var header = "for (var "
					+ loopName
					+ " = "
					+ DartPrinterExpr.printExpr(start)
					+ "; "
					+ loopName
					+ cmp
					+ endRef
					+ "; "
					+ loopName
					+ "++) {";
				w.writeln(header);
				w.indent();
				printStmts(w, body);
				w.dedent();
				w.writeln("}");
				if (needsEndTmp) {
					w.dedent();
					w.writeln("}");
				}
				activeLoopLabel = prevLabel;
				insideSwitch = prevInSwitch;
			case SSwitch(subject, arms, defaultArm, _):
				if (hasNonConstSwitchArm(subject, arms)) {
					printSwitchAsIfChain(w, subject, arms, defaultArm);
				} else {
					var prevInSwitch = insideSwitch;
					insideSwitch = true;
					w.writeln("switch (" + DartPrinterExpr.printExpr(subject) + ") {");
					w.indent();
					for (arm in arms) {
						var guardStr = arm.guard != null ? " when " + DartPrinterExpr.printExpr(arm.guard) : "";
						w.writeln("case " + DartPrinterExpr.printCorePattern(arm.pattern) + guardStr + ":");
						w.indent();
						if (arm.body.length == 0) {
							w.writeln("break;");
						} else {
							printStmts(w, arm.body);
						}
						w.dedent();
					}
					if (defaultArm != null) {
						w.writeln("default:");
						w.indent();
						printStmts(w, defaultArm);
						w.dedent();
					}
					w.dedent();
					w.writeln("}");
					insideSwitch = prevInSwitch;
				}
			case STryCatch(tryBody, errName, catchType, catchBody, finallyBody, _):
				w.writeln("try {");
				w.indent();
				printStmts(w, tryBody);
				w.dedent();
				if (catchType != null) {
					var typeStr = DartPrinterType.printType(catchType);
					if (catchBodyUsesIdent(catchBody, errName)) {
						w.writeln("} on " + typeStr + " catch (" + errName + ") {");
					} else {
						w.writeln("} on " + typeStr + " {");
					}
				} else {
					w.writeln("} catch (" + errName + ") {");
				}
				w.indent();
				printStmts(w, catchBody);
				w.dedent();
				if (finallyBody != null && finallyBody.length > 0) {
					w.writeln("} finally {");
					w.indent();
					printStmts(w, finallyBody);
					w.dedent();
				}
				w.writeln("}");
			case SReturn(value, _):
				if (value != null) {
					w.writeln("return " + DartPrinterExpr.printExpr(value) + ";");
				} else {
					w.writeln("return;");
				}
			case SThrow(value, _):
				w.writeln("throw " + DartPrinterExpr.printExpr(value) + ";");
			case SBreak(_):
				if (insideSwitch && activeLoopLabel != "") {
					w.writeln("break " + activeLoopLabel + ";");
				} else {
					w.writeln("break;");
				}
			case SContinue(_):
				w.writeln("continue;");
			case SBlock(stmts, _):
				printBlock(w, stmts);
			case SComment(text):
				w.writeln("// " + text);
			case SExt(ext):
				printExtStmt(w, ext);
		}
	}

	static function beginLoopLabel(
		w:SourceWriter,
		body:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>
	):String {
		if (stmtsHaveBreakInSwitch(body, false)) {
			loopLabelCounter++;
			var lbl = "__boring_loop_" + loopLabelCounter;
			w.writeln(lbl + ":");
			activeLoopLabel = lbl;
			insideSwitch = false;
			return lbl;
		}
		activeLoopLabel = "";
		insideSwitch = false;
		return "";
	}

	static function stmtsHaveBreakInSwitch(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		inSwitch:Bool
	):Bool {
		for (s in stmts) {
			switch (s) {
				case SBreak(_):
					if (inSwitch) {
						return true;
					}
				case SIf(_, thenBranch, elseBranch, _):
					if (stmtsHaveBreakInSwitch(thenBranch, inSwitch)) {
						return true;
					}
					if (elseBranch != null && stmtsHaveBreakInSwitch(elseBranch, inSwitch)) {
						return true;
					}
				case SBlock(inner, _):
					if (stmtsHaveBreakInSwitch(inner, inSwitch)) {
						return true;
					}
				case STryCatch(tryBody, _, _, catchBody, finallyBody, _):
					if (stmtsHaveBreakInSwitch(tryBody, inSwitch)
						|| stmtsHaveBreakInSwitch(catchBody, inSwitch)
						|| (finallyBody != null && stmtsHaveBreakInSwitch(finallyBody, inSwitch))) {
						return true;
					}
				case SSwitch(_, arms, defaultArm, _):
					for (arm in arms) {
						if (stmtsHaveBreakInSwitch(arm.body, true)) {
							return true;
						}
					}
					if (defaultArm != null && stmtsHaveBreakInSwitch(defaultArm, true)) {
						return true;
					}
				case SExt(DSSwitchPattern(_, arms, defaultBody)):
					for (arm in arms) {
						if (stmtsHaveBreakInSwitch(arm.body, true)) {
							return true;
						}
					}
					if (defaultBody != null && stmtsHaveBreakInSwitch(defaultBody, true)) {
						return true;
					}
				case SWhile(_, _, _) | SDoWhile(_, _, _) | SForIter(_, _, _, _) | SForRange(_, _, _, _, _, _):
					// Inner loops capture their own breaks.
				case _:
			}
		}
		return false;
	}

	static function printExtStmt(w:SourceWriter, ext:DartStmtExt):Void {
		switch (ext) {
			case DSLateVar(name, ty, init):
				var decl = "late " + DartPrinterType.printType(ty) + " " + name;
				if (init != null) {
					w.writeln(decl + " = " + DartPrinterExpr.printExpr(init) + ";");
				} else {
					w.writeln(decl + ";");
				}
			case DSSwitchPattern(subject, arms, defaultBody):
				var prevInSwitch = insideSwitch;
				insideSwitch = true;
				w.writeln("switch (" + DartPrinterExpr.printExpr(subject) + ") {");
				w.indent();
				for (arm in arms) {
					var guardStr = arm.guard != null ? " when " + DartPrinterExpr.printExpr(arm.guard) : "";
					w.writeln("case " + DartPrinterExpr.printPattern(arm.pattern) + guardStr + ":");
					w.indent();
					if (arm.body.length == 0) {
						w.writeln("break;");
					} else {
						printStmts(w, arm.body);
					}
					w.dedent();
				}
				if (defaultBody != null) {
					w.writeln("default:");
					w.indent();
					printStmts(w, defaultBody);
					w.dedent();
				}
				w.dedent();
				w.writeln("}");
				insideSwitch = prevInSwitch;
		}
	}

	static function catchBodyUsesIdent(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		ident:String
	):Bool {
		var tmp = new SourceWriter();
		printStmts(tmp, stmts);
		var text = tmp.finish();
		var idLen = ident.length;
		if (idLen == 0) {
			return false;
		}
		var pos = 0;
		while (pos <= text.length - idLen) {
			var idx = text.indexOf(ident, pos);
			if (idx < 0) {
				return false;
			}
			var beforeOk = idx == 0 || !isIdentChar(text.charCodeAt(idx - 1));
			var afterIdx = idx + idLen;
			var afterOk = afterIdx >= text.length || !isIdentChar(text.charCodeAt(afterIdx));
			if (beforeOk && afterOk) {
				return true;
			}
			pos = idx + 1;
		}
		return false;
	}

	static function isIdentChar(code:Int):Bool {
		return (code >= 48 && code <= 57)
			|| (code >= 65 && code <= 90)
			|| (code >= 97 && code <= 122)
			|| code == 95
			|| code == 36;
	}

	static function isConstPatternExpr(expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>):Bool {
		return switch (expr.kind) {
			case ELit(_): true;
			case EUnary(TUNeg, inner): isConstPatternExpr(inner);
			case _: false;
		};
	}

	static function isScalarSwitchSubject(ty:TType<DartTyExt>):Bool {
		return switch (ty) {
			case TTyScalar(_) | TTyFloat(_, _): true;
			case _: false;
		};
	}

	static function patternHasNonConstExpr(
		pat:TPattern<DartStmtExt, DartExprExt, DartTyExt>,
		scalarSubj:Bool
	):Bool {
		return switch (pat) {
			case PLit(expr): !isConstPatternExpr(expr);
			case PEnum(enumName, _, args): scalarSubj && enumName != "" && args.length == 0;
			case POr(subs):
				for (s in subs) {
					if (patternHasNonConstExpr(s, scalarSubj)) {
						return true;
					}
				}
				false;
			case _: false;
		};
	}

	static function hasNonConstSwitchArm(
		subject:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		arms:Array<TSwitchArm<DartStmtExt, DartExprExt, DartTyExt>>
	):Bool {
		var scalarSubj = isScalarSwitchSubject(subject.ty);
		var hasNonConst = false;
		for (arm in arms) {
			switch (arm.pattern) {
				case PEnum(_, _, args) if (!scalarSubj || args.length > 0):
					return false;
				case PBind(_, _):
					return false;
				case _:
			}
			if (patternHasNonConstExpr(arm.pattern, scalarSubj)) {
				hasNonConst = true;
			}
		}
		return hasNonConst;
	}

	static function buildSwitchPatternCond(
		subj:String,
		pat:TPattern<DartStmtExt, DartExprExt, DartTyExt>
	):String {
		return switch (pat) {
			case PWildcard: "true";
			case PLit(expr): subj + " == " + DartPrinterExpr.printExpr(expr);
			case PEnum(enumName, variantName, []) if (enumName != ""):
				subj + " == " + enumName + "." + variantName;
			case POr(subs):
				var parts = new Array<String>();
				for (s in subs) {
					parts.push(buildSwitchPatternCond(subj, s));
				}
				parts.join(" || ");
			case _: "false";
		};
	}

	static function stripTrailingBreak(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		if (stmts.length == 0) {
			return stmts;
		}
		return switch (stmts[stmts.length - 1]) {
			case SBreak(_): stmts.slice(0, stmts.length - 1);
			case _: stmts;
		};
	}

	static function printSwitchAsIfChain(
		w:SourceWriter,
		subject:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		arms:Array<TSwitchArm<DartStmtExt, DartExprExt, DartTyExt>>,
		defaultArm:Null<Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>>
	):Void {
		var subjStr = DartPrinterExpr.printExpr(subject);
		var needsTemp = switch (subject.kind) {
			case EIdent(_) | ELit(_): false;
			case _: true;
		};
		if (needsTemp) {
			w.writeln("{");
			w.indent();
			w.writeln("final __boring_sw = " + subjStr + ";");
			subjStr = "__boring_sw";
		}
		var first = true;
		for (arm in arms) {
			var cond = buildSwitchPatternCond(subjStr, arm.pattern);
			if (arm.guard != null) {
				cond = "(" + cond + ") && (" + DartPrinterExpr.printExpr(arm.guard) + ")";
			}
			var prefix = first ? "if (" : "} else if (";
			first = false;
			w.writeln(prefix + cond + ") {");
			w.indent();
			printStmts(w, stripTrailingBreak(arm.body));
			w.dedent();
		}
		if (defaultArm != null) {
			var cleanDefault = stripTrailingBreak(defaultArm);
			if (first) {
				printStmts(w, cleanDefault);
			} else {
				w.writeln("} else {");
				w.indent();
				printStmts(w, cleanDefault);
				w.dedent();
				w.writeln("}");
			}
		} else if (!first) {
			w.writeln("}");
		}
		if (needsTemp) {
			w.dedent();
			w.writeln("}");
		}
	}

	static function exprReassignsOrShadows(e:TExpr<DartStmtExt, DartExprExt, DartTyExt>, name:String):Bool {
		if (e == null) return false;
		return switch (e.kind) {
			case ELit(_) | EIdent(_) | EQualifiedIdent(_): false;
			case EArrayLit(elems) | ETupleLit(elems):
				var hit = false;
				for (el in elems) if (exprReassignsOrShadows(el, name)) { hit = true; break; }
				hit;
			case ERecordLit(_, fields):
				var hit = false;
				for (f in fields) if (exprReassignsOrShadows(f.value, name)) { hit = true; break; }
				hit;
			case EField(recv, _): exprReassignsOrShadows(recv, name);
			case EIndex(recv, idx): exprReassignsOrShadows(recv, name) || exprReassignsOrShadows(idx, name);
			case EUnary(_, operand): exprReassignsOrShadows(operand, name);
			case EBinary(_, lhs, rhs): exprReassignsOrShadows(lhs, name) || exprReassignsOrShadows(rhs, name);
			case ECond(c, t, f): exprReassignsOrShadows(c, name) || exprReassignsOrShadows(t, name) || exprReassignsOrShadows(f, name);
			case ECast(inner, _, _): exprReassignsOrShadows(inner, name);
			case ECall(target, args):
				var hit = switch (target) {
					case TCTMethod(recv, _): exprReassignsOrShadows(recv, name);
					case TCTClosure(callee): exprReassignsOrShadows(callee, name);
					case _: false;
				};
				if (!hit) {
					for (a in args) if (exprReassignsOrShadows(a, name)) { hit = true; break; }
				}
				hit;
			case ELambda(params, _, body):
				var hit = false;
				for (p in params) if (p.name == name) { hit = true; break; }
				var bodyHit = switch (body) {
					case TLBExpr(b): exprReassignsOrShadows(b, name);
					case TLBBlock(ss): stmtsReassignOrShadow(ss, name);
				};
				hit || bodyHit;
			case EBlockExpr(stmts, tail):
				stmtsReassignOrShadow(stmts, name) || (tail != null && exprReassignsOrShadows(tail, name));
			case EExt(ext):
				switch (ext) {
					case DENullAssert(inner) | DEIsCheck(inner, _, _) | DEConditionalAccess(inner, _) | DEConstLit(inner):
						exprReassignsOrShadows(inner, name);
					case DEIfNull(l, r) | DEIntDiv(l, r):
						exprReassignsOrShadows(l, name) || exprReassignsOrShadows(r, name);
					case DECascade(recv, ops):
						var hit = exprReassignsOrShadows(recv, name);
						if (!hit) for (o in ops) if (exprReassignsOrShadows(o, name)) { hit = true; break; }
						hit;
					case DESwitchExpr(subj, arms):
						var hit = exprReassignsOrShadows(subj, name);
						if (!hit) for (a in arms) if (exprReassignsOrShadows(a.value, name)) { hit = true; break; }
						hit;
					case DEPrefixedRef(_, _): false;
				};
		};
	}

	static function stmtsReassignOrShadow(stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>, name:String):Bool {
		if (stmts == null) return false;
		for (s in stmts) {
			if (stmtReassignsOrShadow(s, name)) return true;
		}
		return false;
	}

	static function stmtReassignsOrShadow(s:TStmt<DartStmtExt, DartExprExt, DartTyExt>, name:String):Bool {
		return switch (s) {
			case SLocal(nm, _, _, init, _):
				nm == name || (init != null && exprReassignsOrShadows(init, name));
			case SAssign(target, _, value, _):
				var assignsTarget = switch (target.kind) {
					case EIdent(nm): nm == name;
					case _: false;
				};
				assignsTarget || exprReassignsOrShadows(target, name) || exprReassignsOrShadows(value, name);
			case SExpr(e, _): exprReassignsOrShadows(e, name);
			case SIf(c, t, f, _):
				exprReassignsOrShadows(c, name) || stmtsReassignOrShadow(t, name) || (f != null && stmtsReassignOrShadow(f, name));
			case SWhile(c, b, _):
				exprReassignsOrShadows(c, name) || stmtsReassignOrShadow(b, name);
			case SDoWhile(b, c, _):
				stmtsReassignOrShadow(b, name) || exprReassignsOrShadows(c, name);
			case SForIter(it, iter, b, _):
				it == name || exprReassignsOrShadows(iter, name) || stmtsReassignOrShadow(b, name);
			case SForRange(it, st, en, _, b, _):
				it == name || exprReassignsOrShadows(st, name) || exprReassignsOrShadows(en, name) || stmtsReassignOrShadow(b, name);
			case SSwitch(subj, arms, def, _):
				var hit = exprReassignsOrShadows(subj, name);
				if (!hit) for (a in arms) if (stmtsReassignOrShadow(a.body, name)) { hit = true; break; }
				hit || (def != null && stmtsReassignOrShadow(def, name));
			case STryCatch(tb, err, _, cb, fb, _):
				err == name || stmtsReassignOrShadow(tb, name) || stmtsReassignOrShadow(cb, name) || (fb != null && stmtsReassignOrShadow(fb, name));
			case SReturn(v, _): v != null && exprReassignsOrShadows(v, name);
			case SThrow(v, _): exprReassignsOrShadows(v, name);
			case SBreak(_) | SContinue(_) | SComment(_): false;
			case SBlock(ss, _): stmtsReassignOrShadow(ss, name);
			case SExt(ext):
				switch (ext) {
					case DSLateVar(nm, _, init):
						nm == name || (init != null && exprReassignsOrShadows(init, name));
					case DSSwitchPattern(subj, arms, def):
						var hit = exprReassignsOrShadows(subj, name);
						if (!hit) for (a in arms) if (stmtsReassignOrShadow(a.body, name)) { hit = true; break; }
						hit || (def != null && stmtsReassignOrShadow(def, name));
				};
		};
	}
}
