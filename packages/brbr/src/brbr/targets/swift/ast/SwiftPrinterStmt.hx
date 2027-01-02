package brbr.targets.swift.ast;

import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.swift.SwiftNameEscape;
import brbr.targets.swift.ast.SwiftExt;
import brbr.targets.swift.ast.SwiftPrinterType;

class SwiftPrinterStmt {
	static var loopLabelStack:Array<Null<String>> = [];
	static var inSwitchDepth:Int = 0;
	static var nextLoopLabelId:Int = 0;
	static var tmpSeq:Int = 0;

	static function freshTmp(prefix:String):String {
		var id = tmpSeq;
		tmpSeq = tmpSeq + 1;
		return prefix + "_" + Std.string(id);
	}

	public static function withFreshLoopScope(fn:Void->Void):Void {
		var prevStack = loopLabelStack;
		var prevSwitchDepth = inSwitchDepth;
		loopLabelStack = [];
		inSwitchDepth = 0;
		fn();
		loopLabelStack = prevStack;
		inSwitchDepth = prevSwitchDepth;
	}

	static function printLoopBody(
		w:SourceWriter,
		body:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		label:Null<String>
	):Void {
		var prevSwitchDepth = inSwitchDepth;
		inSwitchDepth = 0;
		loopLabelStack.push(label);
		w.withIndent(function() {
			printStmts(w, body);
		});
		loopLabelStack.pop();
		inSwitchDepth = prevSwitchDepth;
	}

	static function stmtsHaveBreakInSwitch(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		insideSwitch:Bool
	):Bool {
		var i = 0;
		while (i < stmts.length) {
			if (stmtHasBreakInSwitch(stmts[i], insideSwitch)) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function stmtHasBreakInSwitch(
		stmt:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		insideSwitch:Bool
	):Bool {
		return switch (stmt) {
			case SBreak(_):
				insideSwitch;
			case SIf(_, thenBranch, elseBranch, _):
				stmtsHaveBreakInSwitch(thenBranch, insideSwitch)
				|| (elseBranch != null && stmtsHaveBreakInSwitch(elseBranch, insideSwitch));
			case SSwitch(_, arms, defaultArm, _):
				var ai = 0;
				var found = false;
				while (ai < arms.length) {
					if (stmtsHaveBreakInSwitch(arms[ai].body, true)) {
						found = true;
						break;
					}
					ai = ai + 1;
				}
				found || (defaultArm != null && stmtsHaveBreakInSwitch(defaultArm, true));
			case SBlock(inner, _):
				stmtsHaveBreakInSwitch(inner, insideSwitch);
			case STryCatch(tryBody, _, _, catchBody, _, _):
				stmtsHaveBreakInSwitch(tryBody, insideSwitch)
				|| stmtsHaveBreakInSwitch(catchBody, insideSwitch);
			case SExt(ext):
				switch (ext) {
					case SSGuardLet(_, elseBody):
						stmtsHaveBreakInSwitch(elseBody, insideSwitch);
					case SSIfLet(_, thenBody, elseBody):
						stmtsHaveBreakInSwitch(thenBody, insideSwitch)
						|| (elseBody != null && stmtsHaveBreakInSwitch(elseBody, insideSwitch));
					case SSDoCatchTyped(doBody, clauses):
						var ci = 0;
						var found = stmtsHaveBreakInSwitch(doBody, insideSwitch);
						while (!found && ci < clauses.length) {
							var cBody = switch (clauses[ci]) {
								case SCCWildcard(b) | SCCBind(_, b) | SCCType(_, _, b) | SCCEnum(_, _, _, b): b;
							};
							if (stmtsHaveBreakInSwitch(cBody, insideSwitch)) {
								found = true;
							}
							ci = ci + 1;
						}
						found;
					case SSDefer(_):
						false;
				};
			case _:
				false;
		};
	}

	static function allocateLoopLabel(
		w:SourceWriter,
		body:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>
	):Null<String> {
		if (!stmtsHaveBreakInSwitch(body, false)) {
			return null;
		}
		nextLoopLabelId = nextLoopLabelId + 1;
		var label = "__boring_loop_" + Std.string(nextLoopLabelId);
		w.write(label);
		w.write(": ");
		return label;
	}

	public static function printStmts(
		w:SourceWriter,
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		returnTail:Bool = false
	):Void {
		var i = 0;
		while (i < stmts.length) {
			var isLast = i == stmts.length - 1;
			var s = stmts[i];
			printStmt(w, s, returnTail && isLast);
			if (stmtAlwaysTerminates(s)) {
				break;
			}
			i = i + 1;
		}
	}

	public static function blockAlwaysTerminates(stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>):Bool {
		var i = 0;
		while (i < stmts.length) {
			if (stmtAlwaysTerminates(stmts[i])) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function stmtAlwaysTerminates(stmt:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (stmt) {
			case SReturn(_, _) | SThrow(_, _):
				true;
			case SSwitch(subject, cases, defaultArm, _):
				var ci = 0;
				while (ci < cases.length) {
					if (!blockAlwaysTerminates(cases[ci].body)) {
						return false;
					}
					ci = ci + 1;
				}
				if (defaultArm != null) {
					blockAlwaysTerminates(defaultArm);
				} else {
					switch (subject.kind) {
						case ECall(TCTFreeFunc("boringEnumIndex", _), _): true;
						case _: false;
					}
				}
			case _:
				false;
		};
	}

	public static function printStmt(
		w:SourceWriter,
		stmt:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		returnTail:Bool = false
	):Void {
		switch (stmt) {
			case SLocal(name, ty, mutability, init, _):
				if (mutability != TMVar && init != null) {
					switch (init.kind) {
						case ELambda(params, retType, TLBBlock(stmts)) if (bodyMentionsIdent(stmts, name) || closureHasFnParam(params)):
							printLocalFunc(w, name, params, retType, stmts);
							return;
						case ELambda(params, retType, TLBExpr(expr)):
							var tmpExpr:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = [
								SExpr(expr, expr.span)
							];
							if (bodyMentionsIdent(tmpExpr, name) || closureHasFnParam(params)) {
								var isVoid = switch (retType) {
									case TTyScalar(TSVoid): true;
									case _: false;
								};
								var bodyStmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = isVoid
									? [SExpr(expr, expr.span)]
									: [SReturn(expr, expr.span)];
								printLocalFunc(w, name, params, retType, bodyStmts);
								return;
							}
						case EExt(SESwiftClosure(params, retType, _, stmts)) if (bodyMentionsIdent(stmts, name) || closureHasFnParam(params)):
							printLocalFunc(w, name, params, retType, stmts);
							return;
						case _:
					}
				}
				var kw = switch (mutability) {
					case TMLet | TMConst | TMFinal: "let";
					case TMVar: "var";
				};
				w.write(kw);
				w.write(" ");
				w.write(SwiftNameEscape.escape(name));
				if (ty != null) {
					var declTy = ty;
					if (init != null) {
						var mathTy = mathFloatCallType(init);
						if (mathTy != null) {
							switch (ty) {
								case TTyScalar(TSInt32):
									declTy = mathTy;
								case _:
							}
						}
					}
					w.write(": ");
					w.write(SwiftPrinterType.printType(declTy));
				}
				if (init != null) {
					var initExpr = init;
					var isNonNull = ty != null && switch (ty) {
						case TTyNullable(_): false;
						case _: true;
					};
					if (isNonNull) {
						switch (initExpr.kind) {
							case ECond(c, t, f):
								var nt = switch (t.kind) {
									case ECall(TCTMethod(_, "popLast"), _):
										CoreAst.mkExpr(EExt(SEForceUnwrap(t)), ty, t.span);
									case _: t;
								};
								var nf = switch (f.kind) {
									case ECall(TCTMethod(_, "popLast"), _):
										CoreAst.mkExpr(EExt(SEForceUnwrap(f)), ty, f.span);
									case _: f;
								};
								if (nt != t || nf != f) {
									initExpr = CoreAst.mkExpr(ECond(c, nt, nf), ty, initExpr.span);
								}
							case ECall(TCTMethod(_, "popLast"), _):
								initExpr = CoreAst.mkExpr(EExt(SEForceUnwrap(initExpr)), ty, initExpr.span);
							case _:
						}
					}
					w.write(" = ");
					var rhsStr = SwiftPrinterExpr.printRootExpr(initExpr);
					var tyStr = ty != null ? SwiftPrinterType.printType(ty) : "";
					if (tyStr.indexOf("Option<") == 0 && switch (initExpr.kind) {
						case ECall(TCTMethod(_, "get"), _): true;
						case _: false;
					}) {
						rhsStr = "({ () -> " + tyStr + " in if let __opt = " + rhsStr + " { return .Some(__opt) }; return .None }())";
					}
					if (tyStr == "UInt32") {
						switch (initExpr.kind) {
							case ELit(TLInt(v, _, _)):
								var u = SwiftPrinterExpr.u32LitFromSignedStr(v);
								if (u != null) {
									rhsStr = u;
								}
							case _:
						}
					}
					w.write(rhsStr);
				}
				w.newline();
			case SAssign(target, op, value, _):
				var handledArraySet = false;
				if (op == null) {
					switch (target.kind) {
						case EIndex(recv, idx):
							switch (recv.ty) {
								case TTyArray(_, _):
									w.write("boringArraySet(&");
									w.write(SwiftPrinterExpr.printRootExpr(recv));
									w.write(", ");
									w.write(SwiftPrinterExpr.printRootExpr(idx));
									w.write(", ");
									w.write(SwiftPrinterExpr.printRootExpr(value));
									w.writeln(")");
									handledArraySet = true;
								case _:
							}
						case _:
					}
				}
				if (!handledArraySet && op == TBUShr) {
					var valueText = SwiftPrinterExpr.printRootExpr(value);
					switch (target.kind) {
						case EIndex(recv, idx):
							var idxTmp = freshTmp("__idx");
							var rhsTmp = freshTmp("__rhs");
							var cachedTarget:String;
							if (isPureLValueChain(recv)) {
								cachedTarget = SwiftPrinterExpr.printRootExpr(recv) + "[" + idxTmp + "]";
								w.writeln("let " + idxTmp + " = " + SwiftPrinterExpr.printRootExpr(idx));
								w.writeln("let " + rhsTmp + " = " + valueText);
								w.writeln(cachedTarget + " = boringUShr(" + cachedTarget + ", " + rhsTmp + ")");
							} else {
								switch (recv.kind) {
									case EField(base, fieldName):
										var baseTmp = freshTmp("__base");
										var recvTmp = freshTmp("__recv");
										w.writeln("let " + baseTmp + " = " + SwiftPrinterExpr.printRootExpr(base));
										w.writeln("let " + idxTmp + " = " + SwiftPrinterExpr.printRootExpr(idx));
										w.writeln("let " + rhsTmp + " = " + valueText);
										w.writeln("var " + recvTmp + " = " + baseTmp + "." + fieldName);
										w.writeln("({ (__t: inout " + SwiftPrinterType.printType(target.ty) + ") in __t = boringUShr(__t, " + rhsTmp + ") })(&" + recvTmp + "[" + idxTmp + "])");
										w.writeln(baseTmp + "." + fieldName + " = " + recvTmp);
									case _:
										var recvTmp = freshTmp("__recv");
										w.writeln("var " + recvTmp + " = " + SwiftPrinterExpr.printRootExpr(recv));
										w.writeln("let " + idxTmp + " = " + SwiftPrinterExpr.printRootExpr(idx));
										w.writeln("let " + rhsTmp + " = " + valueText);
										w.writeln("({ (__t: inout " + SwiftPrinterType.printType(target.ty) + ") in __t = boringUShr(__t, " + rhsTmp + ") })(&" + recvTmp + "[" + idxTmp + "])");
								}
							}
						case EField(recv, fieldName) if (switch (recv.kind) { case EIdent(_): false; case _: true; }):
							if (isPureLValueChain(recv)) {
								var rhsTmp = freshTmp("__rhs");
								var targetText = SwiftPrinterExpr.printRootExpr(target);
								w.writeln("let " + rhsTmp + " = " + valueText);
								w.writeln(targetText + " = boringUShr(" + targetText + ", " + rhsTmp + ")");
							} else {
								var rhsTmp = freshTmp("__rhs");
								w.writeln("let " + rhsTmp + " = " + valueText);
								w.writeln("({ (__t: inout " + SwiftPrinterType.printType(target.ty) + ") in __t = boringUShr(__t, " + rhsTmp + ") })(&" + SwiftPrinterExpr.printRootExpr(target) + ")");
							}
						case _:
							var targetText = SwiftPrinterExpr.printRootExpr(target);
							w.write(targetText);
							w.write(" = boringUShr(");
							w.write(targetText);
							w.write(", ");
							w.write(valueText);
							w.writeln(")");
					}
					handledArraySet = true;
				}
				if (!handledArraySet && op != null) {
					var nullInner = switch (target.ty) {
						case TTyNullable(inner): inner;
						case _: null;
					};
					if (nullInner != null) {
						var opStrNull = printAssignOp(op);
						if (opStrNull.length > 1 && opStrNull.charAt(opStrNull.length - 1) == "=") {
							var binOp = opStrNull.substr(0, opStrNull.length - 1);
							var isWrapNullInt = switch (nullInner) {
								case TTyScalar(TSInt64), TTyScalar(TSUInt64), TTyScalar(TSUInt32), TTyScalar(TSInt32): true;
								case _: false;
							};
							if (isWrapNullInt && (binOp == "+" || binOp == "-" || binOp == "*")) {
								binOp = "&" + binOp;
							}
							var isRhsNullable = switch (value.ty) {
								case TTyNullable(_): true;
								case _: false;
							};
							var rhsNullText = SwiftPrinterExpr.printRootExpr(value);
							if (isRhsNullable) {
								rhsNullText = "(" + rhsNullText + ") ?? 0";
							}
							switch (target.kind) {
								case EIndex(recv, idx):
									var idxTmp = freshTmp("__idx");
									var rhsTmp = freshTmp("__rhs");
									var cachedTarget:String;
									if (isPureLValueChain(recv)) {
										cachedTarget = SwiftPrinterExpr.printRootExpr(recv) + "[" + idxTmp + "]";
										w.writeln("let " + idxTmp + " = " + SwiftPrinterExpr.printRootExpr(idx));
										w.writeln("let " + rhsTmp + " = " + rhsNullText);
										w.writeln(cachedTarget + " = (" + cachedTarget + " ?? 0) " + binOp + " (" + rhsTmp + ")");
									} else {
										switch (recv.kind) {
											case EField(base, fieldName):
												var baseTmp = freshTmp("__base");
												var recvTmp = freshTmp("__recv");
												w.writeln("let " + baseTmp + " = " + SwiftPrinterExpr.printRootExpr(base));
												w.writeln("let " + idxTmp + " = " + SwiftPrinterExpr.printRootExpr(idx));
												w.writeln("let " + rhsTmp + " = " + rhsNullText);
												w.writeln("var " + recvTmp + " = " + baseTmp + "." + fieldName);
												w.writeln("({ (__t: inout " + SwiftPrinterType.printType(target.ty) + ") in __t = (__t ?? 0) " + binOp + " (" + rhsTmp + ") })(&" + recvTmp + "[" + idxTmp + "])");
												w.writeln(baseTmp + "." + fieldName + " = " + recvTmp);
											case _:
												var recvTmp = freshTmp("__recv");
												w.writeln("var " + recvTmp + " = " + SwiftPrinterExpr.printRootExpr(recv));
												w.writeln("let " + idxTmp + " = " + SwiftPrinterExpr.printRootExpr(idx));
												w.writeln("let " + rhsTmp + " = " + rhsNullText);
												w.writeln("({ (__t: inout " + SwiftPrinterType.printType(target.ty) + ") in __t = (__t ?? 0) " + binOp + " (" + rhsTmp + ") })(&" + recvTmp + "[" + idxTmp + "])");
										}
									}
								case EField(recv, fieldName) if (switch (recv.kind) { case EIdent(_): false; case _: true; }):
									if (isPureLValueChain(recv)) {
										var rhsTmp = freshTmp("__rhs");
										var tgtNullText = SwiftPrinterExpr.printRootExpr(target);
										w.writeln("let " + rhsTmp + " = " + rhsNullText);
										w.writeln(tgtNullText + " = (" + tgtNullText + " ?? 0) " + binOp + " (" + rhsTmp + ")");
									} else {
										var rhsTmp = freshTmp("__rhs");
										w.writeln("let " + rhsTmp + " = " + rhsNullText);
										w.writeln("({ (__t: inout " + SwiftPrinterType.printType(target.ty) + ") in __t = (__t ?? 0) " + binOp + " (" + rhsTmp + ") })(&" + SwiftPrinterExpr.printRootExpr(target) + ")");
									}
								case _:
									var tgtNullText = SwiftPrinterExpr.printRootExpr(target);
									w.writeln(tgtNullText + " = (" + tgtNullText + " ?? 0) " + binOp + " (" + rhsNullText + ")");
							}
							handledArraySet = true;
						}
					}
				}
				if (!handledArraySet) {
					w.write(SwiftPrinterExpr.printRootExpr(target));
					w.write(" ");
					var opStr = printAssignOp(op);
					if (op != null && (opStr == "+=" || opStr == "-=" || opStr == "*=")) {
						var isWrapInt = switch (target.ty) {
							case TTyScalar(TSInt64): true;
							case TTyScalar(TSUInt64): true;
							case TTyScalar(TSUInt32): true;
							case TTyScalar(TSInt32): true;
							case _: false;
						};
						if (isWrapInt) {
							opStr = "&" + opStr;
						}
					}
					w.write(opStr);
					w.write(" ");
					var rhsText = SwiftPrinterExpr.printRootExpr(value);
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
							rhsText = "Double(" + rhsText + ")";
						}
					}
					w.write(rhsText);
					w.newline();
				}
			case SExpr(expr, _):
				switch (expr.kind) {
					case ELit(TLNull):
						if (returnTail) {
							w.writeln("return nil");
						} else {
							w.writeln("_ = nil as Any?");
						}
					case EBlockExpr(stmts, tail):
						var isStmtPostfixPrev = !returnTail
							&& stmts.length == 2
							&& tail != null
							&& switch [stmts[0], stmts[1], tail.kind] {
								case [SLocal(prevName, _, TMLet, _, _), SAssign(_, _, _, _), EIdent(tailName)] if (prevName == tailName && StringTools.startsWith(prevName, "__prev")):
									true;
								case _:
									false;
							};
						if (isStmtPostfixPrev) {
							printStmts(w, [stmts[1]], false);
						} else {
							if (returnTail) {
								w.writeln("return {");
							} else {
								w.writeln("do {");
							}
							w.withIndent(function() {
								printStmts(w, stmts, returnTail && tail == null);
								if (tail != null) {
									if (returnTail) {
										w.write("return ");
										w.writeln(SwiftPrinterExpr.printRootExpr(tail));
									} else {
										var isBareIdent = switch (tail.kind) {
											case EIdent(_): true;
											case _: false;
										};
										if (!isBareIdent) {
											w.write("_ = ");
											w.writeln(SwiftPrinterExpr.printRootExpr(tail));
										}
									}
								}
							});
							w.writeln(returnTail ? "}()" : "}");
						}
					case _:
						var isFatal = switch (expr.kind) {
							case ECall(TCTFreeFunc("fatalError", _), _): true;
							case EExt(SELabeledCall(TCTFreeFunc("fatalError", _), _)): true;
							case _: false;
						};
						var isInitChain = switch (expr.kind) {
							case ECall(TCTMethod(recv, "init"), _):
								switch (recv.kind) {
									case EIdent("super" | "self"): true;
									case _: false;
								}
							case ECall(TCTMethod(_, "append"), _): true;
							case ECall(TCTFreeFunc("super.init" | "self.init", _), _): true;
							case _: false;
						};
						var isDiscardableScalar = expr.ty != null && switch (expr.ty) {
							case TTyScalar(TSVoid): false;
							case _:
								switch (expr.kind) {
									case ECall(TCTMethod(_, "popLast" | "parse" | "parseArgs" | "writeText"), _): true;
									case ECall(TCTStaticMethod(_, "writeText"), _): true;
									case EExt(SETryExpr(_, inner)):
										switch (inner.kind) {
											case ECall(_, _): true;
											case _: false;
										}
									case _:
										switch (expr.ty) {
											case TTyScalar(TSBool | TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64 | TSString | TSChar | TSBytes): true;
											case _: false;
										}
								}
						};
						if (returnTail && !isFatal) {
							w.write("return ");
						} else if (!returnTail && !isFatal && !isInitChain && isDiscardableScalar) {
							w.write("_ = ");
						}
						w.writeln(SwiftPrinterExpr.printRootExpr(expr));
				}
			case SIf(cond, thenBranch, elseBranch, _):
				w.write("if ");
				var condText = SwiftPrinterExpr.printRootExpr(cond);
				var isNullableBool = SwiftPrinterType.printType(cond.ty) == "Bool?";
				switch (cond.kind) {
					case EBlockExpr(_, _):
						w.write("(");
						w.write(condText);
						w.write(")");
					case _:
						w.write(condText);
				}
				if (isNullableBool) {
					w.write(" == true");
				}
				w.writeln(" {");
				w.withIndent(function() {
					printStmts(w, thenBranch, returnTail);
				});
				if (elseBranch != null) {
					w.writeln("} else {");
					w.withIndent(function() {
						printStmts(w, elseBranch, returnTail);
					});
				}
				w.writeln("}");
			case SWhile(cond, body, _):
				var label = allocateLoopLabel(w, body);
				w.write("while ");
				var condText = SwiftPrinterExpr.printRootExpr(cond);
				var isNullableBool = SwiftPrinterType.printType(cond.ty) == "Bool?";
				switch (cond.kind) {
					case EBlockExpr(_, _):
						w.write("(");
						w.write(condText);
						w.write(")");
					case _:
						w.write(condText);
				}
				if (isNullableBool) {
					w.write(" == true");
				}
				w.writeln(" {");
				printLoopBody(w, body, label);
				w.writeln("}");
			case SDoWhile(body, cond, _):
				var label = allocateLoopLabel(w, body);
				w.writeln("repeat {");
				printLoopBody(w, body, label);
				w.write("} while ");
				var condText = SwiftPrinterExpr.printRootExpr(cond);
				var isNullableBool = SwiftPrinterType.printType(cond.ty) == "Bool?";
				switch (cond.kind) {
					case EBlockExpr(_, _):
						w.write("(");
						w.write(condText);
						w.write(")");
					case _:
						w.write(condText);
				}
				if (isNullableBool) {
					w.write(" == true");
				}
				w.newline();
			case SForIter(itemName, iter, body, _):
				var label = allocateLoopLabel(w, body);
				w.write("for ");
				w.write(itemName == "_" ? "_" : SwiftNameEscape.escape(itemName));
				w.write(" in ");
				w.write(SwiftPrinterExpr.printRootExpr(iter));
				w.writeln(" {");
				printLoopBody(w, body, label);
				w.writeln("}");
			case SForRange(itemName, start, end, inclusive, body, _):
				var label = allocateLoopLabel(w, body);
				var startTy = start.ty != null ? SwiftPrinterType.printType(start.ty) : null;
				var endTy = end.ty != null ? SwiftPrinterType.printType(end.ty) : null;
				var loopTy = if (startTy == "Int64" || endTy == "Int64") {
					"Int64";
				} else if (startTy == "UInt64" || endTy == "UInt64") {
					"UInt64";
				} else if (startTy == "UInt32" || endTy == "UInt32") {
					"UInt32";
				} else if (startTy == "Int16" && (endTy == null || endTy == "Int16")) {
					"Int16";
				} else if (startTy == "Int8" && (endTy == null || endTy == "Int8")) {
					"Int8";
				} else {
					"Int32";
				};
				var startStr = SwiftPrinterExpr.printRootExpr(start);
				var endStr = SwiftPrinterExpr.printRootExpr(end);
				var isStartLit = switch (start.kind) { case ELit(TLInt(_, _, _)): true; case _: false; };
				var isEndLit = switch (end.kind) { case ELit(TLInt(_, _, _)): true; case _: false; };
				if (startTy != null && startTy != loopTy && !isStartLit) {
					startStr = loopTy + "(" + startStr + ")";
				}
				if (endTy != null && endTy != loopTy && !isEndLit) {
					endStr = loopTy + "(" + endStr + ")";
				}
				var loopTyStr = ": " + loopTy + " in ";
				var bodyUsed = itemName == "_" || body.length == 0 || bodyMentionsIdent(body, itemName);
				var escItem = itemName == "_" ? "_" : SwiftNameEscape.escape(itemName);
				w.write("for ");
				w.write(bodyUsed ? escItem : "_");
				if (inclusive) {
					w.write(loopTyStr + "stride(from: ");
					w.write(startStr);
					w.write(", through: ");
					w.write(endStr);
					w.writeln(", by: 1) {");
				} else if (loopTy == "Int32" || loopTy == "Int64") {
					w.write(loopTyStr + "boringRange(");
					w.write(startStr);
					w.write(", ");
					w.write(endStr);
					w.writeln(") {");
				} else {
					w.write(loopTyStr + "stride(from: ");
					w.write(startStr);
					w.write(", to: ");
					w.write(endStr);
					w.writeln(", by: 1) {");
				}
				printLoopBody(w, body, label);
				w.writeln("}");
			case SSwitch(subject, arms, defaultArm, _):
				w.write("switch ");
				w.write(SwiftPrinterExpr.printRootExpr(subject));
				w.writeln(" {");
				inSwitchDepth = inSwitchDepth + 1;
				var i = 0;
				while (i < arms.length) {
					var arm = arms[i];
					w.write("case ");
					w.write(printPattern(arm.pattern));
					if (arm.guard != null) {
						w.write(" where ");
						w.write(SwiftPrinterExpr.printRootExpr(arm.guard));
					}
					w.writeln(":");
					w.withIndent(function() {
						if (arm.body.length == 0) {
							w.writeln("break");
						} else {
							printStmts(w, arm.body, returnTail);
						}
					});
					i = i + 1;
				}
				if (defaultArm != null) {
					w.writeln("default:");
					w.withIndent(function() {
						if (defaultArm.length == 0) {
							w.writeln("break");
						} else {
							printStmts(w, defaultArm, returnTail);
						}
					});
				} else {
					var isEnumSwitch = switch (subject.kind) {
						case ECall(TCTFreeFunc("boringEnumIndex", _), _): true;
						case _: false;
					};
					w.writeln("default:");
					w.withIndent(function() {
						if (isEnumSwitch) {
							w.writeln("fatalError(\"Unreachable enum index\")");
						} else {
							w.writeln("break");
						}
					});
				}
				inSwitchDepth = inSwitchDepth - 1;
				w.writeln("}");
			case STryCatch(tryBody, errName, catchType, catchBody, finallyBody, _):
				var printTryCatchBody = function() {
					w.writeln("do {");
					w.withIndent(function() {
						printStmts(w, tryBody);
					});
					if (catchType != null) {
						if (errName == "_") {
							w.write("} catch is ");
						} else {
							w.write("} catch let ");
							w.write(SwiftNameEscape.escape(errName));
							w.write(" as ");
						}
						w.write(SwiftPrinterType.printType(catchType));
						w.writeln(" {");
					} else {
						w.write("} catch let ");
						w.write(errName == "_" ? "_" : SwiftNameEscape.escape(errName));
						w.writeln(" {");
					}
					w.withIndent(function() {
						printStmts(w, catchBody);
					});
					if (catchType != null) {
						w.writeln("} catch {");
						w.withIndent(function() {
							w.writeln("throw error");
						});
					}
					w.writeln("}");
				};
				if (finallyBody != null) {
					w.writeln("do {");
					w.withIndent(function() {
						w.writeln("defer {");
						w.withIndent(function() {
							printStmts(w, finallyBody);
						});
						w.writeln("}");
						printTryCatchBody();
					});
					w.writeln("}");
				} else {
					printTryCatchBody();
				}
			case SReturn(value, _):
				if (value == null) {
					w.writeln("return");
				} else {
					var isFatal = switch (value.kind) {
						case ECall(TCTFreeFunc("fatalError", _), _): true;
						case EExt(SELabeledCall(TCTFreeFunc("fatalError", _), _)): true;
						case _: false;
					};
					if (isFatal) {
						w.writeln(SwiftPrinterExpr.printRootExpr(value));
					} else {
						w.write("return ");
						w.writeln(SwiftPrinterExpr.printRootExpr(value));
					}
				}
			case SThrow(value, _):
				w.write("throw ");
				w.writeln(SwiftPrinterExpr.printRootExpr(value));
			case SBreak(_):
				if (inSwitchDepth > 0 && loopLabelStack.length > 0) {
					var topLabel = loopLabelStack[loopLabelStack.length - 1];
					if (topLabel != null) {
						w.writeln("break " + topLabel);
					} else {
						w.writeln("break");
					}
				} else {
					w.writeln("break");
				}
			case SContinue(_):
				w.writeln("continue");
			case SBlock(stmts, _):
				w.writeln("do {");
				w.withIndent(function() {
					printStmts(w, stmts, returnTail);
				});
				w.writeln("}");
			case SComment(text):
				w.write("// ");
				w.writeln(text);
			case SExt(ext):
				printStmtExt(w, ext);
		}
	}

	public static function printAssignOp(op:Null<TBinOp>):String {
		if (op == null) {
			return "=";
		}
		return SwiftPrinterExpr.printBinOp(op) + "=";
	}

	public static function printPattern(pat:TPattern<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):String {
		return switch (pat) {
			case PWildcard:
				"_";
			case PBind(name, isMutable):
				(isMutable ? "var " : "let ") + name;
			case PLit(expr):
				SwiftPrinterExpr.printRootExpr(expr);
			case PEnum(enumName, variantName, args):
				var head = enumName.length > 0 ? enumName + "." + variantName : "." + variantName;
				if (args.length == 0) {
					head;
				} else {
					var buf = new StringBuf();
					buf.add(head);
					buf.add("(");
					var i = 0;
					while (i < args.length) {
						if (i > 0) {
							buf.add(", ");
						}
						buf.add(printPattern(args[i]));
						i = i + 1;
					}
					buf.add(")");
					buf.toString();
				}
			case PRecord(fields):
				var buf = new StringBuf();
				buf.add("(");
				var i = 0;
				while (i < fields.length) {
					if (i > 0) {
						buf.add(", ");
					}
					buf.add(fields[i].name);
					buf.add(": ");
					buf.add(printPattern(fields[i].pattern));
					i = i + 1;
				}
				buf.add(")");
				buf.toString();
			case POr(patterns):
				var buf = new StringBuf();
				var i = 0;
				while (i < patterns.length) {
					if (i > 0) {
						buf.add(", ");
					}
					buf.add(printPattern(patterns[i]));
					i = i + 1;
				}
				buf.toString();
		};
	}

	static function printStmtExt(w:SourceWriter, ext:SwiftStmtExt):Void {
		switch (ext) {
			case SSGuardLet(bindings, elseBody):
				w.write("guard ");
				w.write(formatLetBindings(bindings));
				w.writeln(" else {");
				w.withIndent(function() {
					printStmts(w, elseBody);
				});
				w.writeln("}");
			case SSIfLet(bindings, thenBody, elseBody):
				w.write("if ");
				w.write(formatLetBindings(bindings));
				w.writeln(" {");
				w.withIndent(function() {
					printStmts(w, thenBody);
				});
				if (elseBody != null) {
					w.writeln("} else {");
					w.withIndent(function() {
						printStmts(w, elseBody);
					});
				}
				w.writeln("}");
			case SSDoCatchTyped(doBody, clauses):
				w.writeln("do {");
				w.withIndent(function() {
					printStmts(w, doBody);
				});
				var i = 0;
				while (i < clauses.length) {
					printCatchClause(w, clauses[i]);
					i = i + 1;
				}
				w.writeln("}");
			case SSDefer(body):
				w.writeln("defer {");
				w.withIndent(function() {
					printStmts(w, body);
				});
				w.writeln("}");
		}
	}

	static function printCatchClause(w:SourceWriter, clause:SwiftCatchClause):Void {
		switch (clause) {
			case SCCWildcard(body):
				w.writeln("} catch {");
				w.withIndent(function() {
					printStmts(w, body);
				});
			case SCCBind(errName, body):
				w.write("} catch let ");
				w.write(errName == "_" ? "_" : SwiftNameEscape.escape(errName));
				w.writeln(" {");
				w.withIndent(function() {
					printStmts(w, body);
				});
			case SCCType(errName, errType, body):
				if (errName == "_") {
					w.write("} catch is ");
				} else {
					w.write("} catch let ");
					w.write(SwiftNameEscape.escape(errName));
					w.write(" as ");
				}
				w.write(SwiftPrinterType.printType(errType));
				w.writeln(" {");
				w.withIndent(function() {
					printStmts(w, body);
				});
			case SCCEnum(enumName, caseName, bindings, body):
				w.write("} catch ");
				if (enumName.length > 0) {
					w.write(enumName);
				}
				w.write(".");
				w.write(caseName);
				if (bindings.length > 0) {
					w.write("(");
					var i = 0;
					while (i < bindings.length) {
						if (i > 0) {
							w.write(", ");
						}
						w.write("let ");
						w.write(bindings[i]);
						i = i + 1;
					}
					w.write(")");
				}
				w.writeln(" {");
				w.withIndent(function() {
					printStmts(w, body);
				});
		}
	}

	static function formatLetBindings(
		bindings:Array<{name:String, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>
	):String {
		var buf = new StringBuf();
		var i = 0;
		while (i < bindings.length) {
			if (i > 0) {
				buf.add(", ");
			}
			var b = bindings[i];
			buf.add("let ");
			buf.add(b.name);
			buf.add(" = ");
			buf.add(SwiftPrinterExpr.printRootExpr(b.value));
			i = i + 1;
		}
		return buf.toString();
	}

	static function bodyMentionsIdent(body:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, name:String):Bool {
		if (name.length == 0) return false;
		return stmtsMentionIdent(body, name);
	}

	static function patternBindsIdent(p:TPattern<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, name:String):Bool {
		return switch (p) {
			case PWildcard | PLit(_): false;
			case PBind(n, _): n == name;
			case PEnum(_, _, args):
				for (a in args) if (patternBindsIdent(a, name)) return true;
				false;
			case PRecord(fields):
				for (f in fields) if (patternBindsIdent(f.pattern, name)) return true;
				false;
			case POr(pats):
				for (sub in pats) if (patternBindsIdent(sub, name)) return true;
				false;
		};
	}

	static function stmtsMentionIdent(stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, name:String):Bool {
		var shadowed = false;
		for (s in stmts) {
			if (shadowed) break;
			switch (s) {
				case SLocal(localName, _, _, init, _):
					if (init != null && exprMentionsIdent(init, name)) return true;
					if (localName == name) shadowed = true;
				case SAssign(target, _, value, _):
					if (exprMentionsIdent(target, name) || exprMentionsIdent(value, name)) return true;
				case SExpr(e, _):
					if (exprMentionsIdent(e, name)) return true;
				case SIf(cond, thenB, elseB, _):
					if (exprMentionsIdent(cond, name)) return true;
					if (stmtsMentionIdent(thenB, name)) return true;
					if (elseB != null && stmtsMentionIdent(elseB, name)) return true;
				case SWhile(cond, b, _):
					if (exprMentionsIdent(cond, name) || stmtsMentionIdent(b, name)) return true;
				case SDoWhile(b, cond, _):
					if (stmtsMentionIdent(b, name) || exprMentionsIdent(cond, name)) return true;
				case SForIter(it, iter, b, _):
					if (exprMentionsIdent(iter, name)) return true;
					if (it != name && stmtsMentionIdent(b, name)) return true;
				case SForRange(it, start, end, _, b, _):
					if (exprMentionsIdent(start, name) || exprMentionsIdent(end, name)) return true;
					if (it != name && stmtsMentionIdent(b, name)) return true;
				case SSwitch(subj, arms, defB, _):
					if (exprMentionsIdent(subj, name)) return true;
					for (arm in arms) {
						if (!patternBindsIdent(arm.pattern, name)) {
							if (arm.guard != null && exprMentionsIdent(arm.guard, name)) return true;
							if (stmtsMentionIdent(arm.body, name)) return true;
						}
					}
					if (defB != null && stmtsMentionIdent(defB, name)) return true;
				case STryCatch(tb, catchName, _, cb, fb, _):
					if (stmtsMentionIdent(tb, name)) return true;
					if (catchName != name && stmtsMentionIdent(cb, name)) return true;
					if (fb != null && stmtsMentionIdent(fb, name)) return true;
				case SReturn(v, _):
					if (v != null && exprMentionsIdent(v, name)) return true;
				case SThrow(v, _):
					if (exprMentionsIdent(v, name)) return true;
				case SBlock(inner, _):
					if (stmtsMentionIdent(inner, name)) return true;
				case SBreak(_) | SContinue(_) | SComment(_):
				case SExt(ext):
					switch (ext) {
						case SSGuardLet(bindings, elseBody):
							for (b in bindings) {
								if (exprMentionsIdent(b.value, name)) return true;
								if (b.name == name) shadowed = true;
							}
							if (stmtsMentionIdent(elseBody, name)) return true;
						case SSIfLet(bindings, thenBody, elseBody):
							var innerShadow = false;
							for (b in bindings) {
								if (exprMentionsIdent(b.value, name)) return true;
								if (b.name == name) innerShadow = true;
							}
							if (!innerShadow && stmtsMentionIdent(thenBody, name)) return true;
							if (elseBody != null && stmtsMentionIdent(elseBody, name)) return true;
						case SSDoCatchTyped(doBody, clauses):
							if (stmtsMentionIdent(doBody, name)) return true;
							for (c in clauses) {
								switch (c) {
									case SCCWildcard(cBody):
										if (stmtsMentionIdent(cBody, name)) return true;
									case SCCBind(errName, cBody):
										if (errName != name && stmtsMentionIdent(cBody, name)) return true;
									case SCCType(errName, _, cBody):
										if (errName != name && stmtsMentionIdent(cBody, name)) return true;
									case SCCEnum(_, _, bindings, cBody):
										var shadows = false;
										for (bn in bindings) if (bn == name) shadows = true;
										if (!shadows && stmtsMentionIdent(cBody, name)) return true;
								}
							}
						case SSDefer(body):
							if (stmtsMentionIdent(body, name)) return true;
					}
			}
		}
		return false;
	}

	static function identMentionsName(ident:String, name:String):Bool {
		if (ident == name) return true;
		if (ident.length <= name.length) return false;
		var isWord = function(ch:Int):Bool {
			return (ch >= 48 && ch <= 57) || (ch >= 65 && ch <= 90) || (ch >= 97 && ch <= 122) || ch == 95;
		};
		var hasNonWord = false;
		var k = 0;
		while (k < ident.length) {
			if (!isWord(ident.charCodeAt(k))) {
				hasNonWord = true;
				break;
			}
			k = k + 1;
		}
		if (!hasNonWord) return false;
		var idx = ident.indexOf(name);
		while (idx >= 0) {
			var leftOk = idx == 0 || !isWord(ident.charCodeAt(idx - 1));
			var end = idx + name.length;
			var rightOk = end >= ident.length || !isWord(ident.charCodeAt(end));
			if (leftOk && rightOk) return true;
			idx = ident.indexOf(name, idx + 1);
		}
		return false;
	}

	static function exprMentionsIdent(expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, name:String):Bool {
		if (expr == null) return false;
		return switch (expr.kind) {
			case EIdent(n): identMentionsName(n, name);
			case ELit(_) | EQualifiedIdent(_, _): false;
			case EField(r, _): exprMentionsIdent(r, name);
			case EIndex(r, i): exprMentionsIdent(r, name) || exprMentionsIdent(i, name);
			case EBinary(_, l, r): exprMentionsIdent(l, name) || exprMentionsIdent(r, name);
			case EUnary(_, inner): exprMentionsIdent(inner, name);
			case ECall(target, args):
				var inTarget = switch (target) {
					case TCTMethod(r, _): exprMentionsIdent(r, name);
					case TCTClosure(c): exprMentionsIdent(c, name);
					case _: false;
				};
				if (inTarget) return true;
				for (a in args) if (exprMentionsIdent(a, name)) return true;
				false;
			case ECond(c, t, e): exprMentionsIdent(c, name) || exprMentionsIdent(t, name) || exprMentionsIdent(e, name);
			case ECast(inner, _, _): exprMentionsIdent(inner, name);
			case EArrayLit(els) | ETupleLit(els):
				for (el in els) if (exprMentionsIdent(el, name)) return true;
				false;
			case ERecordLit(_, fs):
				for (f in fs) if (exprMentionsIdent(f.value, name)) return true;
				false;
			case ELambda(ps, _, body):
				for (p in ps) if (p.name == name) return false;
				switch (body) {
					case TLBExpr(e): exprMentionsIdent(e, name);
					case TLBBlock(ss): stmtsMentionIdent(ss, name);
				}
			case EBlockExpr(ss, tail):
				if (stmtsMentionIdent(ss, name)) return true;
				if (tail == null) return false;
				var tailShadowed = false;
				for (s in ss) {
					switch (s) {
						case SLocal(n, _, _, _, _) if (n == name): tailShadowed = true;
						case SExt(SSGuardLet(bindings, _)):
							for (b in bindings) if (b.name == name) tailShadowed = true;
						case _:
					}
				}
				!tailShadowed && exprMentionsIdent(tail, name);
			case EExt(ext):
				switch (ext) {
					case SELabeledCall(target, args):
						var inTarget = switch (target) {
							case TCTMethod(r, _): exprMentionsIdent(r, name);
							case TCTClosure(c): exprMentionsIdent(c, name);
							case _: false;
						};
						if (inTarget) return true;
						for (a in args) if (exprMentionsIdent(a.value, name)) return true;
						false;
					case SETryExpr(_, inner) | SEInOut(inner) | SEForceUnwrap(inner) | SEOptionalChain(inner, _) | SEIsCheck(inner, _):
						exprMentionsIdent(inner, name);
					case SENilCoalesce(left, right):
						exprMentionsIdent(left, name) || exprMentionsIdent(right, name);
					case SESwiftClosure(ps, _, _, body):
						for (p in ps) if (p.name == name) return false;
						stmtsMentionIdent(body, name);
					case SEStringInterp(_, exprs):
						for (e in exprs) if (exprMentionsIdent(e, name)) return true;
						false;
				}
		};
	}

	static function closureHasFnParam(params:Array<TParam<SwiftTyExt>>):Bool {
		for (p in params) {
			switch (p.ty) {
				case TTyFn(_, _): return true;
				case _:
			}
		}
		return false;
	}

	static function printLocalFunc(
		w:SourceWriter,
		name:String,
		params:Array<TParam<SwiftTyExt>>,
		retType:Null<TType<SwiftTyExt>>,
		body:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>
	):Void {
		w.write("func ");
		w.write(SwiftNameEscape.escape(name));
		w.write("(");
		var i = 0;
		while (i < params.length) {
			if (i > 0) {
				w.write(", ");
			}
			var p = params[i];
			if (p.name == "_") {
				w.write("_: ");
			} else {
				w.write("_ ");
				w.write(SwiftNameEscape.escape(p.name));
				w.write(": ");
			}
			if (p.isInout) {
				w.write("inout ");
			}
			switch (p.ty) {
				case TTyFn(_, _): w.write("@escaping ");
				case _:
			}
			w.write(SwiftPrinterType.printFnParamType(p.ty));
			i = i + 1;
		}
		w.write(")");
		if (retType != null) {
			var retStr = SwiftPrinterType.printType(retType);
			if (retStr != "Void") {
				w.write(" -> ");
				w.write(retStr);
			}
		}
		if (body.length == 0) {
			w.write(" {}");
			w.newline();
			return;
		}
		w.write(" {");
		w.newline();
		w.withIndent(function() {
			printStmts(w, body);
		});
		w.write("}");
		w.newline();
	}

	static function mathFloatCallType(expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Null<TType<SwiftTyExt>> {
		return switch (expr.kind) {
			case ECall(TCTFreeFunc("floor" | "ceil", _), args):
				var isF32 = args.length == 1 && isFloat32Expr(args[0]);
				isF32 ? TTyFloat(32, FRNone) : TTyFloat(64, FRNone);
			case ECond(_, t, f):
				var tt = mathFloatCallType(t);
				var ft = mathFloatCallType(f);
				if (tt != null && ft != null) {
					switch [tt, ft] {
						case [TTyFloat(32, _), TTyFloat(32, _)]: TTyFloat(32, FRNone);
						case _: TTyFloat(64, FRNone);
					}
				} else null;
			case _: null;
		};
	}

	static function isFloat32Expr(expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (expr.ty) {
			case TTyFloat(32, _): true;
			case TTyFloat(64, _): false;
			case _:
				switch (expr.kind) {
					case EBinary(_, l, r): isFloat32Expr(l) || isFloat32Expr(r);
					case EUnary(_, operand): isFloat32Expr(operand);
					case _: false;
				};
		};
	}

	static function isPureLValueChain(e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (e.kind) {
			case EIdent(_): true;
			case EField(recv, _): isPureLValueChain(recv);
			case EIndex(recv, idx): isPureLValueChain(recv) && isPureIndexExpr(idx);
			case _: false;
		};
	}

	static function isPureIndexExpr(e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (e.kind) {
			case ELit(_), EIdent(_): true;
			case EField(recv, _): isPureIndexExpr(recv);
			case EUnary(_, inner): isPureIndexExpr(inner);
			case EBinary(_, l, r): isPureIndexExpr(l) && isPureIndexExpr(r);
			case _: false;
		};
	}

	static function isIdentChar(code:Int):Bool {
		return (code >= 48 && code <= 57)
			|| (code >= 65 && code <= 90)
			|| (code >= 97 && code <= 122)
			|| code == 95
			|| code == 36;
	}
}
