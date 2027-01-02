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
	static var declaredArrayElems:Map<String, String> = new Map();
	static var smartCastNonNull:Map<String, Bool> = new Map();
	static var finalLocalNames:Map<String, Bool> = new Map();
	@:allow(brbr.targets.kotlin.KotlinBackendTests)
	static var mutableLocalNames:Map<String, Bool> = new Map();

	static function assertNonNullCondBranch(e:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>, targetTy:String):String {
		var s = KotlinPrinterExpr.printExprRoot(e);
		var eTy = KotlinPrinterType.printType(e.ty);
		if (s != "null" && eTy == targetTy + "?") {
			var isAtom = switch (e.kind) {
				case EIdent(_) | EField(_, _) | EQualifiedIdent(_, _) | EIndex(_, _) | ECall(_, _): true;
				case EExt(KEArrayGet(_, _)): true;
				case _: false;
			};
			return isAtom ? s + "!!" : "(" + s + ")!!";
		}
		return s;
	}

	static function isStmtListAlwaysExit(stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>):Bool {
		if (stmts.length == 0) return false;
		return switch (stmts[stmts.length - 1]) {
			case SReturn(_, _) | SThrow(_, _) | SBreak(_) | SContinue(_): true;
			case SBlock(inner, _): isStmtListAlwaysExit(inner);
			case _: false;
		};
	}

	static function extractNullCheckIdent(cond:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>, isEq:Bool):Null<String> {
		var wantOp:TBinOp = isEq ? TBEq : TBNotEq;
		return switch (cond.kind) {
			case EBinary(op, left, right) if (op == wantOp):
				switch [left.kind, right.kind] {
					case [EIdent(n), ELit(TLNull)] | [ELit(TLNull), EIdent(n)]: n;
					case _: null;
				}
			case _: null;
		};
	}

	static function renameIdentInStmts(stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>, fromName:String, toName:String):Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		var out:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
		var shadowed = false;
		for (x in stmts) {
			if (shadowed) {
				out.push(x);
				continue;
			}
			var renamed = renameIdentInStmt(x, fromName, toName);
			out.push(renamed);
			switch (x) {
				case SLocal(n, _, _, _, _) if (n == fromName):
					shadowed = true;
				case SExt(KSDeclStorage(n, _, _, _, _, _)) if (n == fromName):
					shadowed = true;
				case _:
			}
		}
		return out;
	}

	static function renameIdentInExpr(e:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>, fromName:String, toName:String):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var k = switch (e.kind) {
			case ELit(_) | EQualifiedIdent(_, _): e.kind;
			case EIdent(n): n == fromName ? EIdent(toName) : e.kind;
			case EBinary(op, l, r):
				EBinary(op, renameIdentInExpr(l, fromName, toName), renameIdentInExpr(r, fromName, toName));
			case EUnary(op, o):
				EUnary(op, renameIdentInExpr(o, fromName, toName));
			case EField(recv, n):
				EField(renameIdentInExpr(recv, fromName, toName), n);
			case EIndex(recv, idx):
				EIndex(renameIdentInExpr(recv, fromName, toName), renameIdentInExpr(idx, fromName, toName));
			case ECond(c, t, el):
				ECond(renameIdentInExpr(c, fromName, toName), renameIdentInExpr(t, fromName, toName), renameIdentInExpr(el, fromName, toName));
			case ECast(inner, ty, kind):
				ECast(renameIdentInExpr(inner, fromName, toName), ty, kind);
			case ECall(target, args):
				var newTarget = switch (target) {
					case TCTMethod(recv, m): TCTMethod(renameIdentInExpr(recv, fromName, toName), m);
					case TCTClosure(callee): TCTClosure(renameIdentInExpr(callee, fromName, toName));
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _): target;
				};
				var newArgs:Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
				for (a in args) newArgs.push(renameIdentInExpr(a, fromName, toName));
				ECall(newTarget, newArgs);
			case EArrayLit(elems):
				var ne:Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
				for (el in elems) ne.push(renameIdentInExpr(el, fromName, toName));
				EArrayLit(ne);
			case ETupleLit(elems):
				var ne:Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
				for (el in elems) ne.push(renameIdentInExpr(el, fromName, toName));
				ETupleLit(ne);
			case ERecordLit(typeName, fields):
				var nf:Array<{name:String, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}> = [];
				for (f in fields) nf.push({name: f.name, value: renameIdentInExpr(f.value, fromName, toName)});
				ERecordLit(typeName, nf);
			case ELambda(params, retType, body):
				var shadowsParam = false;
				for (p in params) {
					if (p.name == fromName) {
						shadowsParam = true;
						break;
					}
				}
				if (shadowsParam) {
					e.kind;
				} else {
					var newBody = switch (body) {
						case TLBExpr(bExpr): TLBExpr(renameIdentInExpr(bExpr, fromName, toName));
						case TLBBlock(bStmts): TLBBlock(renameIdentInStmts(bStmts, fromName, toName));
					};
					ELambda(params, retType, newBody);
				}
			case EBlockExpr(stmts, tail):
				var shadowed = false;
				var ns:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
				for (x in stmts) {
					if (shadowed) {
						ns.push(x);
						continue;
					}
					ns.push(renameIdentInStmt(x, fromName, toName));
					switch (x) {
						case SLocal(n, _, _, _, _) if (n == fromName):
							shadowed = true;
						case SExt(KSDeclStorage(n, _, _, _, _, _)) if (n == fromName):
							shadowed = true;
						case _:
					}
				}
				var newTail = tail != null ? (shadowed ? tail : renameIdentInExpr(tail, fromName, toName)) : null;
				EBlockExpr(ns, newTail);
			case EExt(ext):
				switch (ext) {
					case KESafeCall(recv, member):
						EExt(KESafeCall(renameIdentInExpr(recv, fromName, toName), member));
					case KEElvis(left, right):
						EExt(KEElvis(renameIdentInExpr(left, fromName, toName), renameIdentInExpr(right, fromName, toName)));
					case KENotNull(inner):
						EExt(KENotNull(renameIdentInExpr(inner, fromName, toName)));
					case KEIsCheck(inner, target, negated):
						EExt(KEIsCheck(renameIdentInExpr(inner, fromName, toName), target, negated));
					case KEWhenExpr(subject, branches, elseExpr):
						var newSub = subject != null ? renameIdentInExpr(subject, fromName, toName) : null;
						var newBranches:Array<{cond:KotlinWhenCond, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}> = [];
						for (b in branches) {
							var newCond = switch (b.cond) {
								case KWCExpr(ce): KWCExpr(renameIdentInExpr(ce, fromName, toName));
								case KWCIn(rc, neg): KWCIn(renameIdentInExpr(rc, fromName, toName), neg);
								case KWCIs(_, _): b.cond;
							};
							newBranches.push({cond: newCond, value: renameIdentInExpr(b.value, fromName, toName)});
						}
						var newElse = elseExpr != null ? renameIdentInExpr(elseExpr, fromName, toName) : null;
						EExt(KEWhenExpr(newSub, newBranches, newElse));
					case KELabeledCall(recv, name, args):
						var newRecv = recv != null ? renameIdentInExpr(recv, fromName, toName) : null;
						var newArgs:Array<{label:Null<String>, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}> = [];
						for (a in args) newArgs.push({label: a.label, value: renameIdentInExpr(a.value, fromName, toName)});
						EExt(KELabeledCall(newRecv, name, newArgs));
					case KEArrayGet(recv, index):
						EExt(KEArrayGet(renameIdentInExpr(recv, fromName, toName), renameIdentInExpr(index, fromName, toName)));
					case KEClassRef(_):
						e.kind;
				};
		};
		return k == e.kind ? e : CoreAst.mkExpr(k, e.ty, e.span);
	}

	static function patternBindsName(pat:TPattern<KotlinStmtExt, KotlinExprExt, KotlinTyExt>, name:String):Bool {
		return switch (pat) {
			case PBind(n, _): n == name;
			case PWildcard | PLit(_): false;
			case PEnum(_, _, args):
				var found = false;
				for (arg in args) {
					if (patternBindsName(arg, name)) {
						found = true;
						break;
					}
				}
				found;
			case PRecord(fields):
				var found = false;
				for (f in fields) {
					if (patternBindsName(f.pattern, name)) {
						found = true;
						break;
					}
				}
				found;
			case POr(pats):
				var found = false;
				for (p in pats) {
					if (patternBindsName(p, name)) {
						found = true;
						break;
					}
				}
				found;
		};
	}

	static function renameIdentInStmt(st:TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>, fromName:String, toName:String):TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (st) {
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init != null ? renameIdentInExpr(init, fromName, toName) : null, sp);
			case SReturn(v, sp):
				SReturn(v != null ? renameIdentInExpr(v, fromName, toName) : null, sp);
			case SThrow(v, sp):
				SThrow(renameIdentInExpr(v, fromName, toName), sp);
			case SAssign(t, op, v, sp):
				SAssign(renameIdentInExpr(t, fromName, toName), op, renameIdentInExpr(v, fromName, toName), sp);
			case SExpr(e, sp):
				SExpr(renameIdentInExpr(e, fromName, toName), sp);
			case SIf(c, tb, eb, sp):
				SIf(
					renameIdentInExpr(c, fromName, toName),
					renameIdentInStmts(tb, fromName, toName),
					eb != null ? renameIdentInStmts(eb, fromName, toName) : null,
					sp
				);
			case SWhile(c, body, sp):
				SWhile(renameIdentInExpr(c, fromName, toName), renameIdentInStmts(body, fromName, toName), sp);
			case SDoWhile(body, c, sp):
				SDoWhile(renameIdentInStmts(body, fromName, toName), renameIdentInExpr(c, fromName, toName), sp);
			case SForIter(itemName, iter, body, sp):
				var newIter = renameIdentInExpr(iter, fromName, toName);
				var newBody = itemName == fromName ? body : renameIdentInStmts(body, fromName, toName);
				SForIter(itemName, newIter, newBody, sp);
			case SForRange(itemName, start, end, inclusive, body, sp):
				var newStart = renameIdentInExpr(start, fromName, toName);
				var newEnd = renameIdentInExpr(end, fromName, toName);
				var newBody = itemName == fromName ? body : renameIdentInStmts(body, fromName, toName);
				SForRange(itemName, newStart, newEnd, inclusive, newBody, sp);
			case SSwitch(subject, arms, defaultArm, sp):
				var newSub = renameIdentInExpr(subject, fromName, toName);
				var newArms:Array<TSwitchArm<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
				for (arm in arms) {
					if (patternBindsName(arm.pattern, fromName)) {
						newArms.push(arm);
					} else {
						var newGuard = arm.guard != null ? renameIdentInExpr(arm.guard, fromName, toName) : null;
						newArms.push({pattern: arm.pattern, guard: newGuard, body: renameIdentInStmts(arm.body, fromName, toName)});
					}
				}
				SSwitch(newSub, newArms, defaultArm != null ? renameIdentInStmts(defaultArm, fromName, toName) : null, sp);
			case STryCatch(tryBody, errName, catchType, catchBody, finallyBody, sp):
				STryCatch(
					renameIdentInStmts(tryBody, fromName, toName),
					errName,
					catchType,
					errName == fromName ? catchBody : renameIdentInStmts(catchBody, fromName, toName),
					finallyBody != null ? renameIdentInStmts(finallyBody, fromName, toName) : null,
					sp
				);
			case SBlock(inner, sp):
				SBlock(renameIdentInStmts(inner, fromName, toName), sp);
			case SBreak(_) | SContinue(_) | SComment(_):
				st;
			case SExt(ext):
				switch (ext) {
					case KSSmartCastGuard(localName, targetType, body):
						SExt(KSSmartCastGuard(localName == fromName ? toName : localName, targetType, renameIdentInStmts(body, fromName, toName)));
					case KSDeclStorage(name, ty, init, nullInitialized, extractsAtDecl, nullInitExtract):
						SExt(KSDeclStorage(name, ty, init != null ? renameIdentInExpr(init, fromName, toName) : null, nullInitialized, extractsAtDecl, nullInitExtract));
				};
		};
	}

	public static function printStmts(w:SourceWriter, stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>):Void {
		var declaredMutable = new Map<String, Bool>();
		var activeShadowRenames = new Map<String, String>();
		var shadowCounts = new Map<String, Int>();
		var savedElems = new Map<String, Null<String>>();
		var touchedElems:Array<String> = [];
		var savedSmartCast = new Map<String, Bool>();
		var touchedSmartCast:Array<String> = [];
		var savedFinal = new Map<String, Bool>();
		var touchedFinal:Array<String> = [];
		var savedMutable = new Map<String, Bool>();
		var touchedMutable:Array<String> = [];
		for (s in stmts) {
			var effectiveStmt = s;
			for (k in activeShadowRenames.keys()) {
				var rv = activeShadowRenames.get(k);
				if (rv != null) {
					effectiveStmt = renameIdentInStmt(effectiveStmt, k, rv);
				}
			}
			s = effectiveStmt;
			switch (s) {
				case SLocal(name, ty, mutability, init, sp):
					if (declaredMutable.exists(name)) {
						var sc = shadowCounts.exists(name) ? shadowCounts.get(name) + 1 : 1;
						shadowCounts.set(name, sc);
						var newName = name + "_" + Std.string(sc);
						activeShadowRenames.set(name, newName);
						name = newName;
						s = SLocal(name, ty, mutability, init, sp);
					}
					declaredMutable.set(name, mutability == TMVar);
					if (!savedFinal.exists(name)) {
						savedFinal.set(name, finalLocalNames.exists(name) ? finalLocalNames.get(name) : false);
						touchedFinal.push(name);
					}
					if (!savedMutable.exists(name)) {
						savedMutable.set(name, mutableLocalNames.exists(name) ? mutableLocalNames.get(name) : false);
						touchedMutable.push(name);
					}
					if (mutability != TMVar) {
						finalLocalNames.set(name, true);
						mutableLocalNames.remove(name);
					} else {
						finalLocalNames.remove(name);
						mutableLocalNames.set(name, true);
					}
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
			switch (s) {
				case SIf(cond, thenBranch, elseBranch, _) if (elseBranch == null && isStmtListAlwaysExit(thenBranch)):
					var guarded = extractNullCheckIdent(cond, true);
					if (guarded != null && !mutableLocalNames.exists(guarded)) {
						if (!savedSmartCast.exists(guarded)) {
							savedSmartCast.set(guarded, smartCastNonNull.exists(guarded) ? smartCastNonNull.get(guarded) : false);
							touchedSmartCast.push(guarded);
						}
						smartCastNonNull.set(guarded, true);
					}
				case _:
			}
		}
		for (name in touchedElems) {
			var prev = savedElems.get(name);
			if (prev == null) {
				declaredArrayElems.remove(name);
			} else {
				declaredArrayElems.set(name, prev);
			}
		}
		for (name in touchedSmartCast) {
			if (savedSmartCast.get(name) == true) {
				smartCastNonNull.set(name, true);
			} else {
				smartCastNonNull.remove(name);
			}
		}
		for (name in touchedFinal) {
			if (savedFinal.get(name) == true) {
				finalLocalNames.set(name, true);
			} else {
				finalLocalNames.remove(name);
			}
		}
		for (name in touchedMutable) {
			if (savedMutable.get(name) == true) {
				mutableLocalNames.set(name, true);
			} else {
				mutableLocalNames.remove(name);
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
						} else {
							switch (init.kind) {
								case EIdent(srcName) if (smartCastNonNull.exists(srcName)):
									tyStr = tyStr.substr(0, tyStr.length - 1);
								case _:
							}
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
					if (ty != null) {
						var targetTyStr = tyPart.substr(2);
						var baseTargetTy = endsWithQuestion(targetTyStr) ? targetTyStr.substr(0, targetTyStr.length - 1) : targetTyStr;
						if (baseTargetTy.length > 0 && !StringTools.startsWith(baseTargetTy, "AnonStruct_") && !isPrimitiveTypeName(baseTargetTy) && baseTargetTy != "String" && baseTargetTy != "Any" && baseTargetTy.indexOf("<") < 0 && baseTargetTy.indexOf("(") < 0) {
							init = rewriteAnonStructToTarget(init, baseTargetTy);
						}
					}
					var initStr = KotlinPrinterExpr.printExprRoot(init);
					if (ty != null) {
						var fullTy = tyPart.substr(2);
						if (fullTy == "Double" || fullTy == "Double?") {
							var initTyStr = KotlinPrinterType.printType(init.ty);
							switch (init.kind) {
								case ELit(TLInt(raw, _, _)): initStr = raw + ".0";
								case _:
									if (initTyStr == "Int" || initTyStr == "Long") {
										initStr = "(" + initStr + ").toDouble()";
									}
							}
						} else if (fullTy == "Float" || fullTy == "Float?") {
							var initTyStr = KotlinPrinterType.printType(init.ty);
							switch (init.kind) {
								case ELit(TLInt(raw, _, _)): initStr = raw + ".0f";
								case _:
									if (initTyStr == "Int" || initTyStr == "Long") {
										initStr = "(" + initStr + ").toFloat()";
									}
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
				if (init != null && ty != null) {
					var cleanTarget = tyPart.substr(2);
					switch (init.kind) {
						case ELambda(_, _, _) if (tyPart.indexOf("->") >= 0 && tyPart.indexOf("?") >= 0):
							tyPart = "";
						case ECond(cc, ct, ce) if (!endsWithQuestion(cleanTarget) && cleanTarget != "Any" && cleanTarget != "Unit"):
							var ctTy = KotlinPrinterType.printType(ct.ty);
							var ceTy = KotlinPrinterType.printType(ce.ty);
							if (ctTy == cleanTarget + "?" || ceTy == cleanTarget + "?") {
								initPart = " = if (" + KotlinPrinterExpr.printExprRoot(cc) + ") " + assertNonNullCondBranch(ct, cleanTarget) + " else " + assertNonNullCondBranch(ce, cleanTarget);
							}
						case _:
					}
				}
				if (initPart.indexOf(" as BoringResult.Ok<*>).value as ") >= 0 || initPart.indexOf(" as BoringResult.Err<*>).error as ") >= 0) {
					if (tyPart.indexOf("<") >= 0) {
						w.writeln("@Suppress(\"UNCHECKED_CAST\")");
					}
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
					var lhsTyStr = KotlinPrinterType.printType(target.ty);
					var opStr = (op == TBUShr && (lhsTyStr == "UInt" || lhsTyStr == "ULong"))
						? "shr"
						: KotlinPrinterExpr.printBinOp(op);
					KotlinEmitOrigin.flushPendingToLine(w.currentLine());
					if (isCompoundAssignOp(op)) {
						if (endsWithQuestion(lhsTyStr)) {
							var zeroLit = switch (lhsTyStr) {
								case "Long?": "0L";
								case "UInt?": "0u";
								case "ULong?": "0uL";
								case "UShort?": "0u.toUShort()";
								case "UByte?": "0u.toUByte()";
								case "Short?": "0.toShort()";
								case "Byte?": "0.toByte()";
								case "Double?": "0.0";
								case "Float?": "0.0f";
								case _: "0";
							};
							w.writeln(lhs + " = (" + lhs + " ?: " + zeroLit + ") " + opStr + " (" + rhs + ")");
						} else {
							w.writeln(lhs + " " + opStr + "= " + rhs);
						}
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
				var thenNn = extractNullCheckIdent(cond, false);
				var elseNn = extractNullCheckIdent(cond, true);
				KotlinEmitOrigin.flushPendingToLine(w.currentLine());
				w.writeln("if (" + ifCondStr + ") {");
				w.withIndent(function() {
					var addedThen = thenNn != null && !mutableLocalNames.exists(thenNn) && !smartCastNonNull.exists(thenNn);
					if (addedThen) smartCastNonNull.set(thenNn, true);
					printStmts(w, thenBranch);
					if (addedThen) smartCastNonNull.remove(thenNn);
				});
				if (elseBranch != null) {
					w.writeln("} else {");
					w.withIndent(function() {
						var addedElse = elseNn != null && !mutableLocalNames.exists(elseNn) && !smartCastNonNull.exists(elseNn);
						if (addedElse) smartCastNonNull.set(elseNn, true);
						printStmts(w, elseBranch);
						if (addedElse) smartCastNonNull.remove(elseNn);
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
				var condStr = KotlinPrinterExpr.printExprRoot(cond);
				if (KotlinPrinterType.printType(cond.ty) == "Boolean?") {
					condStr = "(" + condStr + ") == true";
					KotlinEmitOrigin.recordPending("== true", "Condition", "MaybeAbsent", false);
				}
				w.writeln("do {");
				w.withIndent(function() {
					printStmts(w, body);
				});
				KotlinEmitOrigin.flushPendingToLine(w.currentLine());
				w.writeln("} while (" + condStr + ")");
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
				if (value != null) {
					if (activeReturnLabel == null && activeReturnType != null) {
						var retTyTrim = activeReturnType;
						var baseRetTy = endsWithQuestion(retTyTrim) ? retTyTrim.substr(0, retTyTrim.length - 1) : retTyTrim;
						if (StringTools.startsWith(baseRetTy, "BoringResult<") && StringTools.endsWith(baseRetTy, ">")) {
							var inner = baseRetTy.substr("BoringResult<".length, baseRetTy.length - "BoringResult<".length - 1);
							var depth = 0;
							var commaIdx = -1;
							var ci = 0;
							while (ci < inner.length) {
								var ch = inner.charAt(ci);
								if (ch == "<") depth = depth + 1
								else if (ch == ">") depth = depth - 1
								else if (ch == "," && depth == 0) { commaIdx = ci; break; }
								ci = ci + 1;
							}
							if (commaIdx > 0) {
								var okTy = StringTools.trim(inner.substr(0, commaIdx));
								var errTy = StringTools.trim(inner.substr(commaIdx + 1));
								switch (value.kind) {
									case ECall(target, args) if (args.length == 1):
										var ctorKind:Null<String> = switch (target) {
											case TCTStaticMethod(tn, m) if ((tn == "BoringResult" || tn == "Result") && (m == "Ok" || m == "Err")): m;
											case TCTFreeFunc(fn, _) if (fn == "BoringResult.Ok" || fn == "Ok"): "Ok";
											case TCTFreeFunc(fn, _) if (fn == "BoringResult.Err" || fn == "Err"): "Err";
											case _: null;
										};
										var argTargetTy = ctorKind == "Ok" ? okTy : (ctorKind == "Err" ? errTy : null);
										if (argTargetTy != null && argTargetTy.length > 0 && !StringTools.startsWith(argTargetTy, "AnonStruct_") && !isPrimitiveTypeName(argTargetTy) && argTargetTy != "String" && argTargetTy != "Any" && argTargetTy.indexOf("<") < 0 && argTargetTy.indexOf("(") < 0) {
											var rewrittenArg = rewriteAnonStructToTarget(args[0], argTargetTy);
											if (rewrittenArg != args[0]) {
												value = CoreAst.mkExpr(ECall(target, [rewrittenArg]), value.ty, value.span);
											}
										}
									case _:
								}
							}
						} else if (baseRetTy.length > 0 && !StringTools.startsWith(baseRetTy, "AnonStruct_") && !isPrimitiveTypeName(baseRetTy) && baseRetTy != "String" && baseRetTy != "Any" && baseRetTy.indexOf("<") < 0 && baseRetTy.indexOf("(") < 0) {
							value = rewriteAnonStructToTarget(value, baseRetTy);
						}
					}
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
								var skipBang = switch (value.kind) {
									case EIdent(vn) if (smartCastNonNull.exists(vn)): true;
									case _: false;
								};
								if (!skipBang) {
									switch (value.kind) {
										case EIdent(_) | EField(_, _) | EQualifiedIdent(_, _):
											valStr = valStr + "!!";
											KotlinEmitOrigin.recordPending("!!", "Return", "MaybeAbsent", false);
										case _:
									}
								}
							}
						}
						if (!endsWithQuestion(activeReturnType) && activeReturnType != "Any" && activeReturnType != "Unit") {
							switch (value.kind) {
								case ECond(cc, ct, ce):
									var ctTy = KotlinPrinterType.printType(ct.ty);
									var ceTy = KotlinPrinterType.printType(ce.ty);
									if (ctTy == activeReturnType + "?" || ceTy == activeReturnType + "?") {
										valStr = "if (" + KotlinPrinterExpr.printExprRoot(cc) + ") " + assertNonNullCondBranch(ct, activeReturnType) + " else " + assertNonNullCondBranch(ce, activeReturnType);
									}
								case _:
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
