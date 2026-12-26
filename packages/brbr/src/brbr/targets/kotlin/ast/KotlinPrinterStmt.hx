package brbr.targets.kotlin.ast;

import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.kotlin.KotlinEmitOrigin;
import brbr.targets.kotlin.ast.KotlinExt;
import brbr.targets.kotlin.ast.KotlinPrinterExpr;
import brbr.targets.kotlin.ast.KotlinPrinterType;

class KotlinPrinterStmt {
	public static var activeReturnLabel:Null<String> = null;
	public static var activeReturnType:Null<String> = null;
	public static var inRunBlockExpr:Bool = false;
	static var declaredArrayElems:Map<String, String> = new Map();

	public static function printStmts(w:SourceWriter, stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>):Void {
		var declaredMutable = new Map<String, Bool>();
		var savedElems = new Map<String, Null<String>>();
		var touchedElems:Array<String> = [];
		for (s in stmts) {
			switch (s) {
				case SLocal(name, ty, mutability, init, _):
					if (declaredMutable.exists(name) && declaredMutable.get(name) == true) {
						if (init != null) {
							w.writeln(name + " = " + KotlinPrinterExpr.printExprRoot(init));
						}
						continue;
					}
					declaredMutable.set(name, mutability == TMVar);
					if (ty != null) {
						var elemTy = extractListElemTypeName(KotlinPrinterType.printType(ty));
						if (elemTy != null) {
							if (!savedElems.exists(name)) {
								savedElems.set(name, declaredArrayElems.exists(name) ? declaredArrayElems.get(name) : null);
								touchedElems.push(name);
							}
							declaredArrayElems.set(name, elemTy);
						}
					}
				case _:
			}
			printStmt(w, s);
		}
		for (name in touchedElems) {
			var prev = savedElems.get(name);
			if (prev == null) {
				declaredArrayElems.remove(name);
			} else {
				declaredArrayElems.set(name, prev);
			}
		}
	}

	static function extractListElemTypeName(tyStr:String):Null<String> {
		for (prefix in ["MutableList<", "List<"]) {
			if (StringTools.startsWith(tyStr, prefix) && StringTools.endsWith(tyStr, ">")) {
				return tyStr.substr(prefix.length, tyStr.length - prefix.length - 1);
			}
		}
		return null;
	}

	static function rewriteAnonStructToTarget(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		targetName:String
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (expr.kind) {
			case ERecordLit(rn, rfields) if (rn != null && StringTools.startsWith(rn, "AnonStruct_")):
				CoreAst.mkExpr(ERecordLit(targetName, rfields), expr.ty, expr.span);
			case ECond(c, t, e):
				var nt = rewriteAnonStructToTarget(t, targetName);
				var ne = rewriteAnonStructToTarget(e, targetName);
				(nt != t || ne != e) ? CoreAst.mkExpr(ECond(c, nt, ne), expr.ty, expr.span) : expr;
			case _:
				expr;
		};
	}

	public static function printStmt(w:SourceWriter, stmt:TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):Void {
		switch (stmt) {
			case SLocal(name, ty, mutability, init, _):
				var kw = mutability == TMVar ? "var" : "val";
				var tyPart = "";
				if (ty != null) {
					var tyStr = KotlinPrinterType.printType(ty);
					if (mutability != TMVar && init != null && endsWithQuestion(tyStr)) {
						var initTyStr = KotlinPrinterType.printType(init.ty);
						if (!endsWithQuestion(initTyStr) && isPrimitiveTypeName(initTyStr) && tyStr == initTyStr + "?") {
							tyStr = initTyStr;
						}
					} else if (init != null && !endsWithQuestion(tyStr) && isCondWithNullBranch(init)) {
						tyStr = tyStr + "?";
					} else if (init != null) {
						switch (init.kind) {
							case EIndex(arrRecv, _) | EExt(KEArrayGet(arrRecv, _)):
								var elemTyStr:Null<String> = switch (arrRecv.kind) {
									case EIdent(arrName) if (declaredArrayElems.exists(arrName)):
										declaredArrayElems.get(arrName);
									case _:
										switch (arrRecv.ty) {
											case TTyArray(elemTy, _): KotlinPrinterType.printType(elemTy);
											case _: null;
										};
								};
								if (elemTyStr != null && elemTyStr != tyStr && elemTyStr != "Any" && elemTyStr != "Any?" && !endsWithQuestion(elemTyStr) && !isPrimitiveTypeName(elemTyStr)) {
									tyStr = elemTyStr;
								}
							case _:
						}
					}
					tyPart = ": " + tyStr;
				}
				var initPart = "";
				if (init != null) {
					var initStr = KotlinPrinterExpr.printExprRoot(init);
					if (ty != null) {
						var fullTy = tyPart.substr(2);
						if (fullTy == "Double" || fullTy == "Double?") {
							switch (init.kind) {
								case ELit(TLInt(raw, _, _)): initStr = raw + ".0";
								case _:
							}
						} else if (fullTy == "Float" || fullTy == "Float?") {
							switch (init.kind) {
								case ELit(TLInt(raw, _, _)): initStr = raw + ".0f";
								case _:
							}
						} else if (fullTy == "Int") {
							var initTyStr = KotlinPrinterType.printType(init.ty);
							if (initTyStr == "Double" || initTyStr == "Float" || StringTools.startsWith(initStr, "kotlin.math.floor(") || StringTools.startsWith(initStr, "kotlin.math.ceil(")) {
								initStr = "(" + initStr + ").toInt()";
							}
						}
						if (!endsWithQuestion(fullTy) && KotlinPrinterType.printType(init.ty) == fullTy + "?") {
							switch (init.kind) {
								case ECall(_, _):
									initStr = "(" + initStr + ")!!";
									KotlinEmitOrigin.recordPending("!!", "Assignment", "MaybeAbsent", false);
								case _:
							}
						}
					}
					initPart = " = " + initStr;
				}
				KotlinEmitOrigin.flushPendingToLine(w.currentLine());
				w.writeln(kw + " " + name + tyPart + initPart);
			case SAssign(target, op, value, _):
				var lhs = KotlinPrinterExpr.printExprRoot(target);
				if (op == null) {
					var targetTyStr = KotlinPrinterType.printType(target.ty);
					var baseTargetTy = endsWithQuestion(targetTyStr) ? targetTyStr.substr(0, targetTyStr.length - 1) : targetTyStr;
					if (baseTargetTy.length > 0 && !StringTools.startsWith(baseTargetTy, "AnonStruct_") && !isPrimitiveTypeName(baseTargetTy) && baseTargetTy != "String" && baseTargetTy != "Any" && baseTargetTy.indexOf("<") < 0 && baseTargetTy.indexOf("(") < 0) {
						value = rewriteAnonStructToTarget(value, baseTargetTy);
					}
					var rhs = KotlinPrinterExpr.printExprRoot(value);
					var valueTyStr = KotlinPrinterType.printType(value.ty);
					var isTargetDouble = targetTyStr == "Double" || targetTyStr == "Double?";
					var isTargetFloat = targetTyStr == "Float" || targetTyStr == "Float?";
					if (!endsWithQuestion(targetTyStr) && valueTyStr == targetTyStr + "?") {
						switch (targetTyStr) {
							case "Int": rhs = "(" + rhs + ") ?: 0";
							case "Long": rhs = "(" + rhs + ") ?: 0L";
							case "Double": rhs = "(" + rhs + ") ?: 0.0";
							case "Float": rhs = "(" + rhs + ") ?: 0.0f";
							case "Boolean": rhs = "(" + rhs + ") ?: false";
							case "String": rhs = "(" + rhs + ") ?: \"\"";
							case _:
						}
					} else if (isTargetDouble || isTargetFloat) {
						var suffix = isTargetFloat ? ".0f" : ".0";
						var convFn = isTargetFloat ? ".toFloat()" : ".toDouble()";
						switch (value.kind) {
							case ELit(TLInt(raw, _, _)):
								rhs = raw + suffix;
							case _:
								if (valueTyStr == "Int" || valueTyStr == "Long") {
									rhs = "(" + rhs + ")" + convFn;
								}
						}
					}
					KotlinEmitOrigin.flushPendingToLine(w.currentLine());
					w.writeln(lhs + " = " + rhs);
				} else {
					var rhs = KotlinPrinterExpr.printExprRoot(value);
					var opStr = KotlinPrinterExpr.printBinOp(op);
					KotlinEmitOrigin.flushPendingToLine(w.currentLine());
					if (isCompoundAssignOp(op)) {
						w.writeln(lhs + " " + opStr + "= " + rhs);
					} else if (isBitwiseInfixOp(op)) {
						w.writeln(lhs + " = " + lhs + " " + opStr + " (" + rhs + ")");
					} else {
						w.writeln(lhs + " = " + lhs + " " + opStr + " " + rhs);
					}
				}
			case SExpr(expr, _):
				var exprStr = KotlinPrinterExpr.printExprRoot(expr);
				KotlinEmitOrigin.flushPendingToLine(w.currentLine());
				w.writeln(exprStr);
			case SIf(cond, thenBranch, elseBranch, _):
				var ifCondStr = KotlinPrinterExpr.printExprRoot(cond);
				if (KotlinPrinterType.printType(cond.ty) == "Boolean?") {
					ifCondStr = "(" + ifCondStr + ") == true";
					KotlinEmitOrigin.recordPending("== true", "Condition", "MaybeAbsent", false);
				}
				KotlinEmitOrigin.flushPendingToLine(w.currentLine());
				w.writeln("if (" + ifCondStr + ") {");
				w.withIndent(function() {
					printStmts(w, thenBranch);
				});
				if (elseBranch != null) {
					w.writeln("} else {");
					w.withIndent(function() {
						printStmts(w, elseBranch);
					});
				}
				w.writeln("}");
			case SWhile(cond, body, _):
				var condStr = KotlinPrinterExpr.printExprRoot(cond);
				if (KotlinPrinterType.printType(cond.ty) == "Boolean?") {
					condStr = "(" + condStr + ") == true";
					KotlinEmitOrigin.recordPending("== true", "Condition", "MaybeAbsent", false);
				}
				KotlinEmitOrigin.flushPendingToLine(w.currentLine());
				if (body.length == 1) {
					switch (body[0]) {
						case SExpr(bodyExpr, _):
							var bodyStr = KotlinPrinterExpr.printExprRoot(bodyExpr);
							if (bodyStr.indexOf("\n") < 0) {
								w.writeln("while (" + condStr + ") " + bodyStr);
								return;
							}
						case _:
					}
				}
				w.writeln("while (" + condStr + ") {");
				w.withIndent(function() {
					printStmts(w, body);
				});
				w.writeln("}");
			case SDoWhile(body, cond, _):
				w.writeln("do {");
				w.withIndent(function() {
					printStmts(w, body);
				});
				w.writeln("} while (" + KotlinPrinterExpr.printExprRoot(cond) + ")");
			case SForIter(itemName, iter, body, _):
				w.writeln("for (" + itemName + " in " + KotlinPrinterExpr.printExprRoot(iter) + ") {");
				w.withIndent(function() {
					printStmts(w, body);
				});
				w.writeln("}");
			case SForRange(itemName, start, end, inclusive, body, _):
				var safeName = itemName == "_" ? "__unused" : itemName;
				var rangeOp = inclusive ? ".." : " until ";
				var rangeExpr = KotlinPrinterExpr.printExprRoot(start) + rangeOp + KotlinPrinterExpr.printExprRoot(end);
				w.writeln("for (" + safeName + " in " + rangeExpr + ") {");
				w.withIndent(function() {
					printStmts(w, body);
				});
				w.writeln("}");
			case SSwitch(subject, arms, defaultArm, _):
				w.writeln("when (" + KotlinPrinterExpr.printExprRoot(subject) + ") {");
				w.withIndent(function() {
					for (arm in arms) {
						var patStr = printPattern(arm.pattern);
						var armHead = arm.guard != null ? patStr + " if (" + KotlinPrinterExpr.printExprRoot(arm.guard) + ")" : patStr;
						if (arm.body.length == 0) {
							w.writeln(armHead + " -> {}");
						} else {
							w.writeln(armHead + " -> {");
							w.withIndent(function() {
								printStmts(w, arm.body);
							});
							w.writeln("}");
						}
					}
					if (defaultArm != null) {
						if (defaultArm.length == 0) {
							w.writeln("else -> {}");
						} else {
							w.writeln("else -> {");
							w.withIndent(function() {
								printStmts(w, defaultArm);
							});
							w.writeln("}");
						}
					} else if (arms.length > 0 && isOrdinalSwitchSubject(subject)) {
						w.writeln("else -> throw IllegalStateException(\"exhaustive\")");
					}
				});
				w.writeln("}");
			case STryCatch(tryBody, errName, catchType, catchBody, finallyBody, _):
				w.writeln("try {");
				w.withIndent(function() {
					printStmts(w, tryBody);
				});
				var cTypeStr = catchType != null ? KotlinPrinterType.printType(catchType) : "Throwable";
				w.writeln("} catch (" + errName + ": " + cTypeStr + ") {");
				w.withIndent(function() {
					printStmts(w, catchBody);
				});
				if (finallyBody != null) {
					w.writeln("} finally {");
					w.withIndent(function() {
						printStmts(w, finallyBody);
					});
				}
				w.writeln("}");
			case SReturn(value, _):
				var kw = activeReturnLabel != null ? ("return@" + activeReturnLabel) : "return";
				if (activeReturnLabel == null && inRunBlockExpr && value != null && activeReturnType != null) {
					var rvTy = KotlinPrinterType.printType(value.ty);
					var retBase = activeReturnType;
					var ltIdx = retBase.indexOf("<");
					var retHead = ltIdx >= 0 ? retBase.substr(0, ltIdx) : retBase;
					var rvLt = rvTy.indexOf("<");
					var rvHead = rvLt >= 0 ? rvTy.substr(0, rvLt) : rvTy;
					if (rvTy != activeReturnType && rvTy + "?" != activeReturnType && rvHead != retHead && rvHead != "BoringResult") {
						kw = "return@run";
					}
				}
				if (value != null) {
					var valStr = KotlinPrinterExpr.printExprRoot(value);
					if (activeReturnLabel == null && activeReturnType != null) {
						var isRetDouble = activeReturnType == "Double" || activeReturnType == "Double?";
						var isRetFloat = activeReturnType == "Float" || activeReturnType == "Float?";
						if (isRetDouble || isRetFloat) {
							var suffix = isRetFloat ? ".0f" : ".0";
							var convFn = isRetFloat ? ".toFloat()" : ".toDouble()";
							var valTyStr = KotlinPrinterType.printType(value.ty);
							switch (value.kind) {
								case ELit(TLInt(raw, _, _)):
									valStr = raw + suffix;
								case EUnary(TUNeg, inner):
									switch (inner.kind) {
										case ELit(TLInt(raw, _, _)):
											valStr = "-" + raw + suffix;
										case _:
											if (valTyStr == "Int" || valTyStr == "Long") {
												valStr = "(" + valStr + ")" + convFn;
											}
									}
								case ECond(_, thenExpr, elseExpr):
									var tTy = KotlinPrinterType.printType(thenExpr.ty);
									var eTy = KotlinPrinterType.printType(elseExpr.ty);
									if ((tTy == "Int" || tTy == "Long") && (eTy == "Int" || eTy == "Long")) {
										valStr = "(" + valStr + ")" + convFn;
									}
								case _:
									if (valTyStr == "Int" || valTyStr == "Long") {
										valStr = "(" + valStr + ")" + convFn;
									}
							}
						} else if (!endsWithQuestion(activeReturnType) && activeReturnType != "Any" && activeReturnType != "Unit") {
							var valTyStr = KotlinPrinterType.printType(value.ty);
							if (valTyStr == activeReturnType + "?") {
								switch (value.kind) {
									case EIdent(_) | EField(_, _) | EQualifiedIdent(_, _):
										valStr = valStr + "!!";
										KotlinEmitOrigin.recordPending("!!", "Return", "MaybeAbsent", false);
									case _:
								}
							}
						}
					}
					KotlinEmitOrigin.flushPendingToLine(w.currentLine());
					w.writeln(kw + " " + valStr);
				} else {
					w.writeln(kw);
				}
			case SThrow(value, _):
				w.writeln("throw " + KotlinPrinterExpr.printExprRoot(value));
			case SBreak(_):
				w.writeln("break");
			case SContinue(_):
				w.writeln("continue");
			case SBlock(stmts, _):
				w.writeln("run {");
				w.withIndent(function() {
					printStmts(w, stmts);
				});
				w.writeln("}");
			case SComment(text):
				w.writeln("// " + text);
			case SExt(ext):
				printExtStmt(w, ext);
		}
	}

	static function printExtStmt(w:SourceWriter, ext:KotlinStmtExt):Void {
		switch (ext) {
			case KSSmartCastGuard(localName, targetType, body):
				w.writeln("if (" + localName + " is " + KotlinPrinterType.printType(targetType) + ") {");
				w.withIndent(function() {
					printStmts(w, body);
				});
				w.writeln("}");
			case KSDeclStorage(name, ty, init, nullInitialized, extractsAtDecl, nullInitExtract):
				var tyStr = ty != null ? KotlinPrinterType.printType(ty) : null;
				if (nullInitialized) {
					var nullableTy = tyStr != null ? (endsWithQuestion(tyStr) ? tyStr : tyStr + "?") : "Any?";
					var suffix = nullInitExtract ? " // null-init-extract" : "";
					w.writeln("var " + name + ": " + nullableTy + " = null" + suffix);
				} else if (extractsAtDecl) {
					var tPart = tyStr != null ? ": " + tyStr : "";
					var iPart = init != null ? " = " + KotlinPrinterExpr.printExprRoot(init) : "";
					w.writeln("var " + name + tPart + iPart);
				} else {
					var tPart = tyStr != null ? ": " + tyStr : "";
					var iPart = init != null ? " = " + KotlinPrinterExpr.printExprRoot(init) : "";
					w.writeln("val " + name + tPart + iPart);
				}
		}
	}

	public static function printPattern(pat:TPattern<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):String {
		return switch (pat) {
			case PWildcard:
				"else";
			case PBind(name, _):
				name;
			case PLit(expr):
				KotlinPrinterExpr.printExprRoot(expr);
			case PEnum(enumName, variantName, args):
				var base = enumName.length > 0 ? "is " + enumName + "." + variantName : "is " + variantName;
				if (args.length == 0) {
					base;
				} else {
					var argParts:Array<String> = [];
					for (a in args) {
						argParts.push(printPattern(a));
					}
					base + "(" + argParts.join(", ") + ")";
				}
			case PRecord(fields):
				var fParts:Array<String> = [];
				for (f in fields) {
					fParts.push(f.name + " = " + printPattern(f.pattern));
				}
				"(" + fParts.join(", ") + ")";
			case POr(patterns):
				var pParts:Array<String> = [];
				for (p in patterns) {
					pParts.push(printPattern(p));
				}
				pParts.join(", ");
		};
	}

	static function isCompoundAssignOp(op:TBinOp):Bool {
		return switch (op) {
			case TBAdd | TBSub | TBMul | TBDiv | TBMod: true;
			case TBEq | TBNotEq | TBLt | TBLtEq | TBGt | TBGtEq | TBBoolAnd | TBBoolOr | TBBitAnd | TBBitOr | TBBitXor | TBShl | TBShr | TBUShr: false;
		};
	}

	static function isBitwiseInfixOp(op:TBinOp):Bool {
		return switch (op) {
			case TBBitAnd | TBBitOr | TBBitXor | TBShl | TBShr | TBUShr: true;
			case _: false;
		};
	}

	static function endsWithQuestion(s:String):Bool {
		return s.length > 0 && s.charCodeAt(s.length - 1) == 63;
	}

	static function isPrimitiveTypeName(s:String):Bool {
		return s == "Int" || s == "Long" || s == "Double" || s == "Float" || s == "Boolean" || s == "Char";
	}

	static function isOrdinalSwitchSubject(subj:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):Bool {
		return switch (subj.kind) {
			case EField(_, "ordinal"): true;
			case _: false;
		};
	}

	static function isCondWithNullBranch(e:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):Bool {
		return switch (e.kind) {
			case ECond(_, thenE, elseE):
				isNullLit(thenE) || isNullLit(elseE);
			case _: false;
		};
	}

	static function isNullLit(e:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):Bool {
		return switch (e.kind) {
			case ELit(TLNull): true;
			case _: false;
		};
	}
}
