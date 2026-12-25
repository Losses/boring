package brbr.targets.rust.ast;

import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

class RustPrinterStmt {
	public static function printStmts(w:SourceWriter, stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Void {
		var i = 0;
		while (i < stmts.length) {
			var stmt = stmts[i];
			switch (stmt) {
				case SLocal(name, ty, mut, init, span) if (init != null):
					var clonedInit = cloneReusedStringArgsInInit(init, stmts, i + 1);
					printStmt(w, SLocal(name, ty, mut, clonedInit, span));
				case _:
					printStmt(w, stmt);
			}
			i = i + 1;
		}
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

	public static function printStmt(w:SourceWriter, stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>):Void {
		switch (stmt) {
			case SLocal(name, ty, mutability, init, _span):
				var kw = switch (mutability) {
					case TMConst: "const ";
					case TMVar: "let mut ";
					case TMLet | TMFinal: "let ";
				};
				var isCharCodeAt = init != null && switch (init.kind) {
					case EExt(REPathCall(["crate", "boring_rt", "str_char_code_at"], _)): true;
					case _: false;
				};
				var effectiveTy = if (isCharCodeAt && ty != null) {
					switch (ty) {
						case TTyNullable(inner): inner;
						case _: ty;
					}
				} else {
					ty;
				};
				var initStr = init == null ? "" : " = " + RustPrinterExpr.printRootExpr(init);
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
									if (captured.length > 0) {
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
				var tyStr = effectiveTy == null ? "" : ": " + RustPrinterType.printType(effectiveTy);
				w.writeln(kw + name + tyStr + initStr + ";");

			case SAssign(target, op, value, _span):
				var opStr = op == null ? "=" : RustPrinterExpr.printBinOp(op) + "=";
				var lhsStr = RustPrinterExpr.printLValueExpr(target);
				var valStr = RustPrinterExpr.printRootExpr(value);
				if (op == null && StringTools.startsWith(valStr, "match " + lhsStr + " { Option::Some(")) {
					valStr = "Some(" + valStr + ")";
				}
				if (op == TBAdd && target.ty != null && switch (target.ty) { case TTyScalar(TSString): true; case _: false; }) {
					var valIsStr = value.ty != null && switch (value.ty) { case TTyScalar(TSString): true; case _: false; };
					var alreadyRef = switch (value.kind) { case EExt(RERef(_, _)): true; case _: false; };
					if (!alreadyRef) {
						valStr = valIsStr ? "&(" + valStr + ")" : "&((" + valStr + ").to_string())";
					}
				}
				var hoistedIdx = false;
				switch (target.kind) {
					case EIndex(recv, _):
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
					case _:
				}
				if (!hoistedIdx) {
					w.writeln(lhsStr + " " + opStr + " " + valStr + ";");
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
					w.writeln(RustPrinterExpr.printRootExpr(expr) + ";");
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
				w.write("while " + RustPrinterExpr.printCondExpr(cond) + " ");
				printBlock(w, body);
				w.newline();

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
				switch (start.kind) {
					case EBlockExpr(_, _): startStr = "(" + startStr + ")";
					case _:
				}
				switch (end.kind) {
					case EBlockExpr(_, _): endStr = "(" + endStr + ")";
					case _:
				}
				w.write("for " + itemName + " in " + startStr + dots + endStr + " ");
				printBlock(w, body);
				w.newline();

			case SSwitch(subject, arms, defaultArm, _span):
				w.writeln("match " + RustPrinterExpr.printCondExpr(subject) + " {");
				w.indent();
				for (arm in arms) {
					var guardStr = arm.guard == null ? "" : " if " + RustPrinterExpr.printCondExpr(arm.guard);
					w.write(RustPrinterExpr.printPattern(arm.pattern) + guardStr + " => ");
					printBlock(w, arm.body);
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
				} else {
					w.writeln("return " + RustPrinterExpr.printRootExpr(value) + ";");
				}

			case SThrow(value, _span):
				w.writeln("return Err(" + RustPrinterExpr.printRootExpr(value) + ");");

			case SBreak(_span):
				w.writeln("break;");

			case SContinue(_span):
				w.writeln("continue;");

			case SBlock(stmts, _span):
				printBlock(w, stmts);
				w.newline();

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

			case RSMatchArmBlock(pattern, guard, body):
				var guardStr = guard == null ? "" : " if " + RustPrinterExpr.printCondExpr(guard);
				w.write(RustPrinterExpr.printPattern(pattern) + guardStr + " => ");
				printBlock(w, body);
				w.newline();

			case RSMutAssign(target, value):
				w.writeln(RustPrinterExpr.printRootExpr(target) + " = " + RustPrinterExpr.printRootExpr(value) + ";");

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
				w.writeln("if let Err(__panic_payload) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {");
				w.indent();
				printStmts(w, tryBody);
				w.dedent();
				w.writeln("})) {");
				w.indent();
				w.writeln("if let Some(" + errName + ") = __panic_payload.downcast_ref::<" + errTyStr + ">().cloned() {");
				w.indent();
				printStmts(w, catchBody);
				w.dedent();
				w.writeln("} else {");
				w.indent();
				w.writeln("std::panic::resume_unwind(__panic_payload);");
				w.dedent();
				w.writeln("}");
				w.dedent();
				w.writeln("}");

			case RSTryCatchMultiPanic(tryBody, catches):
				w.writeln("if let Err(__panic_payload) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {");
				w.indent();
				printStmts(w, tryBody);
				w.dedent();
				w.writeln("})) {");
				w.indent();
				var ci = 0;
				while (ci < catches.length) {
					var c = catches[ci];
					var prefix = ci == 0 ? "if " : "} else if ";
					var errTyStr = c.catchType == null ? "String" : RustPrinterType.printType(c.catchType);
					w.writeln(prefix + "let Some(" + c.errName + ") = __panic_payload.downcast_ref::<" + errTyStr + ">().cloned() {");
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
				w.dedent();
				w.writeln("}");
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
}
