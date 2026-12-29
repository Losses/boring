package brbr.targets.swift.ast;

import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.swift.SwiftNameEscape;
import brbr.targets.swift.ast.SwiftExt;
import brbr.targets.swift.ast.SwiftPrinterType;

class SwiftPrinterStmt {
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

	static function blockAlwaysTerminates(stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>):Bool {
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
					};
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
				var kw = switch (mutability) {
					case TMLet | TMConst | TMFinal: "let";
					case TMVar: "var";
				};
				w.write(kw);
				w.write(" ");
				w.write(SwiftNameEscape.escape(name));
				if (ty != null) {
					w.write(": ");
					w.write(SwiftPrinterType.printType(ty));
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
					var targetText = SwiftPrinterExpr.printRootExpr(target);
					var valueText = SwiftPrinterExpr.printRootExpr(value);
					w.write(targetText);
					w.write(" = boringUShr(");
					w.write(targetText);
					w.write(", ");
					w.write(valueText);
					w.writeln(")");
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
							var tgtNullText = SwiftPrinterExpr.printRootExpr(target);
							var rhsNullText = SwiftPrinterExpr.printRootExpr(value);
							w.writeln(tgtNullText + " = (" + tgtNullText + " ?? 0) " + binOp + " (" + rhsNullText + ")");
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
								case [SLocal(prevName, _, TMLet, _, _), SAssign(_, _, _, _), EIdent(tailName)] if (prevName == tailName && prevName == "__prev"):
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
				w.withIndent(function() {
					printStmts(w, body);
				});
				w.writeln("}");
			case SDoWhile(body, cond, _):
				w.writeln("repeat {");
				w.withIndent(function() {
					printStmts(w, body);
				});
				w.write("} while ");
				w.writeln(SwiftPrinterExpr.printRootExpr(cond));
			case SForIter(itemName, iter, body, _):
				w.write("for ");
				w.write(itemName);
				w.write(" in ");
				w.write(SwiftPrinterExpr.printRootExpr(iter));
				w.writeln(" {");
				w.withIndent(function() {
					printStmts(w, body);
				});
				w.writeln("}");
			case SForRange(itemName, start, end, inclusive, body, _):
				var isI64 = (start.ty != null && SwiftPrinterType.printType(start.ty) == "Int64")
					|| (end.ty != null && SwiftPrinterType.printType(end.ty) == "Int64");
				var loopTyStr = isI64 ? ": Int64 in " : ": Int32 in ";
				var bodyUsed = itemName == "_" || body.length == 0 || bodyMentionsIdent(body, itemName);
				w.write("for ");
				w.write(bodyUsed ? itemName : "_");
				if (inclusive) {
					w.write(loopTyStr + "stride(from: ");
					w.write(SwiftPrinterExpr.printRootExpr(start));
					w.write(", through: ");
					w.write(SwiftPrinterExpr.printRootExpr(end));
					w.writeln(", by: 1) {");
				} else {
					w.write(loopTyStr + "boringRange(");
					w.write(SwiftPrinterExpr.printRootExpr(start));
					w.write(", ");
					w.write(SwiftPrinterExpr.printRootExpr(end));
					w.writeln(") {");
				}
				w.withIndent(function() {
					printStmts(w, body);
				});
				w.writeln("}");
			case SSwitch(subject, arms, defaultArm, _):
				w.write("switch ");
				w.write(SwiftPrinterExpr.printRootExpr(subject));
				w.writeln(" {");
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
				w.writeln("}");
			case STryCatch(tryBody, errName, catchType, catchBody, finallyBody, _):
				if (finallyBody != null) {
					w.writeln("defer {");
					w.withIndent(function() {
						printStmts(w, finallyBody);
					});
					w.writeln("}");
				}
				w.writeln("do {");
				w.withIndent(function() {
					printStmts(w, tryBody);
				});
				if (catchType != null) {
					if (errName == "_") {
						w.write("} catch is ");
					} else {
						w.write("} catch let ");
						w.write(errName);
						w.write(" as ");
					}
					w.write(SwiftPrinterType.printType(catchType));
					w.writeln(" {");
				} else {
					w.write("} catch let ");
					w.write(errName);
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
				w.writeln("break");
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
				w.write(errName);
				w.writeln(" {");
				w.withIndent(function() {
					printStmts(w, body);
				});
			case SCCType(errName, errType, body):
				if (errName == "_") {
					w.write("} catch is ");
				} else {
					w.write("} catch let ");
					w.write(errName);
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
		var tmp = new SourceWriter();
		printStmts(tmp, body, false);
		var text = tmp.finish();
		var idLen = name.length;
		if (idLen == 0) return false;
		var pos = 0;
		while (pos <= text.length - idLen) {
			var idx = text.indexOf(name, pos);
			if (idx < 0) return false;
			var beforeOk = idx == 0 || !isIdentChar(text.charCodeAt(idx - 1));
			var afterIdx = idx + idLen;
			var afterOk = afterIdx >= text.length || !isIdentChar(text.charCodeAt(afterIdx));
			if (beforeOk && afterOk) return true;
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
}
