package brbr.targets.rust.ast;

import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;
import brbr.targets.rust.ast.RustPrintContext;

class RustPrinterStmt {
	static function formatCatchArg(ctx:RustPrintContext, arg:TExpr<RustStmtExt, RustExprExt, RustTyExt>):String {
		return RustPrinterExpr.printRootExpr(ctx, arg);
	}

	static function extractSingleDirectCall(ctx:RustPrintContext, tryBody:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Null<{target:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, callee:String, args:Array<String>}> {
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
			case ECall(TCTStaticMethod(owner, methodName), args) if (args.length <= 3 && !StringTools.endsWith(methodName, "!")):
				{target: target, callee: owner + "::" + methodName, args: [for (a in args) formatCatchArg(ctx, a)]};
			case ECall(TCTFreeFunc(fnName, _), args) if (args.length <= 3 && !StringTools.endsWith(fnName, "!")):
				{target: target, callee: fnName, args: [for (a in args) formatCatchArg(ctx, a)]};
			case EExt(REPathCall(segs, args)) if (args.length <= 3 && segs.length > 0 && !StringTools.endsWith(segs[segs.length - 1], "!")):
				{target: target, callee: segs.join("::"), args: [for (a in args) formatCatchArg(ctx, a)]};
			case _:
				null;
		};
	}

	static function printCatchBranches(ctx:RustPrintContext, w:SourceWriter, catches:Array<{errName:String, errTyStr:String, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>}>):Void {
		var ci = 0;
		while (ci < catches.length) {
			var c = catches[ci];
			var prefix = ci == 0 ? "if " : "} else if ";
			if (c.errTyStr == "String") {
				w.writeln(prefix + "let Some(" + c.errName + ") = __panic_payload.downcast_ref::<String>().cloned().or_else(|| __panic_payload.downcast_ref::<&'static str>().map(|s| (*s).to_string())) {");
			} else {
				w.writeln(prefix + "let Some(" + c.errName + ") = __panic_payload.downcast_ref::<" + c.errTyStr + ">().cloned() {");
			}
			w.indent();
			printStmts(ctx, w, c.body);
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

	static function emptyTryCfFlags():{hasBreak:Bool, hasContinue:Bool, hasReturn:Bool} {
		return {hasBreak: false, hasContinue: false, hasReturn: false};
	}

	static function mergeTryCfFlags(
		a:{hasBreak:Bool, hasContinue:Bool, hasReturn:Bool},
		b:{hasBreak:Bool, hasContinue:Bool, hasReturn:Bool}
	):{hasBreak:Bool, hasContinue:Bool, hasReturn:Bool} {
		return {
			hasBreak: a.hasBreak || b.hasBreak,
			hasContinue: a.hasContinue || b.hasContinue,
			hasReturn: a.hasReturn || b.hasReturn
		};
	}

	static function stmtsHaveNonLocalControlFlow(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):{hasBreak:Bool, hasContinue:Bool, hasReturn:Bool} {
		var res = emptyTryCfFlags();
		for (s in stmts) {
			res = mergeTryCfFlags(res, stmtHasNonLocalControlFlow(s));
		}
		return res;
	}

	static function stmtHasNonLocalControlFlow(stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>):{hasBreak:Bool, hasContinue:Bool, hasReturn:Bool} {
		return switch (stmt) {
			case SReturn(_, _): {hasBreak: false, hasContinue: false, hasReturn: true};
			case SBreak(_): {hasBreak: true, hasContinue: false, hasReturn: false};
			case SContinue(_): {hasBreak: false, hasContinue: true, hasReturn: false};
			case SBlock(stmts, _): stmtsHaveNonLocalControlFlow(stmts);
			case SIf(_, thenB, elseB, _):
				var res = stmtsHaveNonLocalControlFlow(thenB);
				if (elseB != null) res = mergeTryCfFlags(res, stmtsHaveNonLocalControlFlow(elseB));
				res;
			case SSwitch(_, arms, def, _):
				var res = emptyTryCfFlags();
				for (a in arms) {
					res = mergeTryCfFlags(res, stmtsHaveNonLocalControlFlow(a.body));
				}
				if (def != null) res = mergeTryCfFlags(res, stmtsHaveNonLocalControlFlow(def));
				res;
			case STryCatch(tryB, _, _, catchB, finallyB, _):
				var res = stmtsHaveNonLocalControlFlow(tryB);
				res = mergeTryCfFlags(res, stmtsHaveNonLocalControlFlow(catchB));
				if (finallyB != null) res = mergeTryCfFlags(res, stmtsHaveNonLocalControlFlow(finallyB));
				res;
			case SExt(RSTryCatchPanic(tryB, _, _, catchB)):
				mergeTryCfFlags(stmtsHaveNonLocalControlFlow(tryB), stmtsHaveNonLocalControlFlow(catchB));
			case SExt(RSTryCatchMultiPanic(tryB, catches)):
				var res = stmtsHaveNonLocalControlFlow(tryB);
				for (c in catches) {
					res = mergeTryCfFlags(res, stmtsHaveNonLocalControlFlow(c.body));
				}
				res;
			case SExt(RSLetElse(_, _, elseB)):
				stmtsHaveNonLocalControlFlow(elseB);
			case SWhile(_, body, _) | SDoWhile(body, _, _) | SForIter(_, _, body, _) | SForRange(_, _, _, _, body, _) | SExt(RSLoop(body)):
				var inner = stmtsHaveNonLocalControlFlow(body);
				{hasBreak: false, hasContinue: false, hasReturn: inner.hasReturn};
			case _: emptyTryCfFlags();
		};
	}

	static function printTryBodyWithCf(ctx:RustPrintContext, w:SourceWriter, stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, inLoop:Bool = false):Void {
		for (s in stmts) {
			switch (s) {
				case SReturn(val, _):
					if (val != null) {
						w.writeln("return __TryCf::Return(" + RustPrinterExpr.printRootExpr(ctx, val) + ");");
					} else {
						w.writeln("return __TryCf::Return(());");
					}
				case SBreak(_) if (!inLoop):
					w.writeln("return __TryCf::Break;");
				case SContinue(_) if (!inLoop):
					w.writeln("return __TryCf::Continue;");
				case SIf(cond, thenB, elseB, _):
					w.writeln("if " + RustPrinterExpr.printRootExpr(ctx, cond) + " {");
					w.indent();
					printTryBodyWithCf(ctx, w, thenB, inLoop);
					w.dedent();
					if (elseB != null) {
						w.writeln("} else {");
						w.indent();
						printTryBodyWithCf(ctx, w, elseB, inLoop);
						w.dedent();
					}
					w.writeln("}");
				case SBlock(inner, _):
					w.writeln("{");
					w.indent();
					printTryBodyWithCf(ctx, w, inner, inLoop);
					w.dedent();
					w.writeln("}");
				case SSwitch(subj, arms, defArm, _):
					w.writeln("match " + RustPrinterExpr.printCondExpr(ctx, subj) + " {");
					w.indent();
					for (a in arms) {
						var patStr = RustPrinterExpr.printPattern(ctx, a.pattern);
						var guardStr = a.guard != null ? " if " + RustPrinterExpr.printCondExpr(ctx, a.guard) : "";
						w.writeln(patStr + guardStr + " => {");
						w.indent();
						printTryBodyWithCf(ctx, w, a.body, inLoop);
						w.dedent();
						w.writeln("}");
					}
					if (defArm != null) {
						w.writeln("_ => {");
						w.indent();
						printTryBodyWithCf(ctx, w, defArm, inLoop);
						w.dedent();
						w.writeln("}");
					}
					w.dedent();
					w.writeln("}");
				case SExt(RSLetElse(pattern, init, elseBody)):
					var patToPrint = pattern;
					var initIsRef = (init.ty != null && switch (init.ty) {
						case TTyExt(RTRef(_, _, TTyNullable(_))): true;
						case _: false;
					}) || switch (init.kind) {
						case EIdent(id): ctx.borrowedMutParams.exists(id) || ctx.borrowedImmutParams.exists(id);
						case _: false;
					};
					if (initIsRef) {
						switch (pattern) {
							case PEnum(en, vn, [PBind(b, true)]):
								patToPrint = PEnum(en, vn, [PBind(b, false)]);
							case _:
						}
					}
					w.writeln("let " + RustPrinterExpr.printPattern(ctx, patToPrint) + " = " + RustPrinterExpr.printRootExpr(ctx, init) + " else {");
					w.indent();
					printTryBodyWithCf(ctx, w, elseBody, inLoop);
					w.dedent();
					w.writeln("};");
				case STryCatch(innerTry, errName, catchType, catchBody, finallyBody, _):
					var errTyStr = catchType == null ? "String" : RustPrinterType.printType(catchType);
					w.writeln("match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| -> __TryCf {");
					w.indent();
					printTryBodyWithCf(ctx, w, innerTry, inLoop);
					w.writeln("__TryCf::Next");
					w.dedent();
					w.writeln("})) {");
					w.indent();
					w.writeln("Ok(__TryCf::Next) => {}");
					w.writeln("Ok(__inner_cf) => return __inner_cf,");
					w.writeln("Err(__panic_payload) => {");
					w.indent();
					if (errTyStr == "String") {
						w.writeln("if let Some(" + errName + ") = __panic_payload.downcast_ref::<String>().cloned().or_else(|| __panic_payload.downcast_ref::<&'static str>().map(|s| (*s).to_string())) {");
					} else {
						w.writeln("if let Some(" + errName + ") = __panic_payload.downcast_ref::<" + errTyStr + ">().cloned() {");
					}
					w.indent();
					printTryBodyWithCf(ctx, w, catchBody, inLoop);
					w.dedent();
					w.writeln("} else {");
					w.indent();
					w.writeln("std::panic::resume_unwind(__panic_payload);");
					w.dedent();
					w.writeln("}");
					w.dedent();
					w.writeln("}");
					w.dedent();
					w.writeln("}");
					if (finallyBody != null && finallyBody.length > 0) {
						printTryBodyWithCf(ctx, w, finallyBody, inLoop);
					}
				case SExt(RSTryCatchPanic(innerTry, errName, catchType, catchBody)):
					var errTyStr = catchType == null ? "String" : RustPrinterType.printType(catchType);
					w.writeln("match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| -> __TryCf {");
					w.indent();
					printTryBodyWithCf(ctx, w, innerTry, inLoop);
					w.writeln("__TryCf::Next");
					w.dedent();
					w.writeln("})) {");
					w.indent();
					w.writeln("Ok(__TryCf::Next) => {}");
					w.writeln("Ok(__inner_cf) => return __inner_cf,");
					w.writeln("Err(__panic_payload) => {");
					w.indent();
					if (errTyStr == "String") {
						w.writeln("if let Some(" + errName + ") = __panic_payload.downcast_ref::<String>().cloned().or_else(|| __panic_payload.downcast_ref::<&'static str>().map(|s| (*s).to_string())) {");
					} else {
						w.writeln("if let Some(" + errName + ") = __panic_payload.downcast_ref::<" + errTyStr + ">().cloned() {");
					}
					w.indent();
					printTryBodyWithCf(ctx, w, catchBody, inLoop);
					w.dedent();
					w.writeln("} else {");
					w.indent();
					w.writeln("std::panic::resume_unwind(__panic_payload);");
					w.dedent();
					w.writeln("}");
					w.dedent();
					w.writeln("}");
					w.dedent();
					w.writeln("}");
				case SExt(RSTryCatchMultiPanic(innerTry, catches)):
					w.writeln("match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| -> __TryCf {");
					w.indent();
					printTryBodyWithCf(ctx, w, innerTry, inLoop);
					w.writeln("__TryCf::Next");
					w.dedent();
					w.writeln("})) {");
					w.indent();
					w.writeln("Ok(__TryCf::Next) => {}");
					w.writeln("Ok(__inner_cf) => return __inner_cf,");
					w.writeln("Err(__panic_payload) => {");
					w.indent();
					for (ci in 0...catches.length) {
						var c = catches[ci];
						var cTyStr = c.catchType == null ? "String" : RustPrinterType.printType(c.catchType);
						var prefix = ci == 0 ? "if let Some(" : "} else if let Some(";
						if (cTyStr == "String") {
							w.writeln(prefix + c.errName + ") = __panic_payload.downcast_ref::<String>().cloned().or_else(|| __panic_payload.downcast_ref::<&'static str>().map(|s| (*s).to_string())) {");
						} else {
							w.writeln(prefix + c.errName + ") = __panic_payload.downcast_ref::<" + cTyStr + ">().cloned() {");
						}
						w.indent();
						printTryBodyWithCf(ctx, w, c.body, inLoop);
						w.dedent();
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
					w.dedent();
					w.writeln("}");
				case SWhile(cond, body, _) if (stmtsHaveNonLocalControlFlow(body).hasReturn):
					w.writeln("while " + RustPrinterExpr.printCondExpr(ctx, cond) + " {");
					w.indent();
					printTryBodyWithCf(ctx, w, body, true);
					w.dedent();
					w.writeln("}");
				case SDoWhile(body, cond, _) if (stmtsHaveNonLocalControlFlow(body).hasReturn):
					w.writeln("loop {");
					w.indent();
					printTryBodyWithCf(ctx, w, body, true);
					w.writeln("if !(" + RustPrinterExpr.printCondExpr(ctx, cond) + ") { break; }");
					w.dedent();
					w.writeln("}");
				case SForIter(itemName, iter, body, _) if (stmtsHaveNonLocalControlFlow(body).hasReturn):
					w.writeln("for " + itemName + " in " + RustPrinterExpr.printRootExpr(ctx, iter) + " {");
					w.indent();
					printTryBodyWithCf(ctx, w, body, true);
					w.dedent();
					w.writeln("}");
				case SForRange(itemName, start, end, inclusive, body, _) if (stmtsHaveNonLocalControlFlow(body).hasReturn):
					var rngOp = inclusive ? "..=" : "..";
					w.writeln("for " + itemName + " in " + RustPrinterExpr.printRootExpr(ctx, start) + rngOp + RustPrinterExpr.printRootExpr(ctx, end) + " {");
					w.indent();
					printTryBodyWithCf(ctx, w, body, true);
					w.dedent();
					w.writeln("}");
				case SExt(RSLoop(body)) if (stmtsHaveNonLocalControlFlow(body).hasReturn):
					w.writeln("loop {");
					w.indent();
					printTryBodyWithCf(ctx, w, body, true);
					w.dedent();
					w.writeln("}");
				case _:
					printStmt(ctx, w, s);
			}
		}
	}

	static function printTryCatchCall(ctx:RustPrintContext, w:SourceWriter, tryBody:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, catches:Array<{errName:String, errTyStr:String, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>}>):Void {
		var cf = stmtsHaveNonLocalControlFlow(tryBody);
		if (cf.hasBreak || cf.hasContinue || cf.hasReturn) {
			var retTyStr = ctx.currentFnRetTy != null ? brbr.targets.rust.ast.RustPrinterType.printType(ctx.currentFnRetTy) : "()";
			w.writeln("{");
			w.indent();
			w.writeln("#[allow(dead_code)] enum __TryCf { Next, Break, Continue, Return(" + retTyStr + ") }");
			w.writeln("match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {");
			w.indent();
			printTryBodyWithCf(ctx, w, tryBody, false);
			w.writeln("__TryCf::Next");
			w.dedent();
			w.writeln("})) {");
			w.indent();
			w.writeln("Ok(__TryCf::Next) => {}");
			if (cf.hasBreak) w.writeln("Ok(__TryCf::Break) => break,");
			if (cf.hasContinue) w.writeln("Ok(__TryCf::Continue) => continue,");
			if (cf.hasReturn) w.writeln("Ok(__TryCf::Return(__ret)) => return __ret,");
			if (!cf.hasBreak || !cf.hasContinue || !cf.hasReturn) w.writeln("Ok(_) => {}");
			w.writeln("Err(__panic_payload) => {");
			w.indent();
			printCatchBranches(ctx, w, catches);
			w.dedent();
			w.writeln("}");
			w.dedent();
			w.writeln("}");
			w.dedent();
			w.writeln("}");
			return;
		}
		var direct = extractSingleDirectCall(ctx, tryBody);
		if (direct != null) {
			var callArgs = [direct.callee].concat(direct.args).join(", ");
			var callExpr = "crate::boring_rt::catch_call_" + direct.args.length + "(" + callArgs + ")";
			if (direct.target != null) {
				w.writeln("match " + callExpr + " {");
				w.indent();
				w.writeln("Ok(__try_val) => {");
				w.indent();
				w.writeln(RustPrinterExpr.printLValueExpr(ctx, direct.target) + " = __try_val;");
				w.dedent();
				w.writeln("}");
				w.writeln("Err(__panic_payload) => {");
				w.indent();
				printCatchBranches(ctx, w, catches);
				w.dedent();
				w.writeln("}");
				w.dedent();
				w.writeln("}");
				return;
			}
			w.writeln("if let Err(__panic_payload) = " + callExpr + " {");
			w.indent();
			printCatchBranches(ctx, w, catches);
			w.dedent();
			w.writeln("}");
			return;
		}
		w.writeln("if let Err(__panic_payload) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {");
		w.indent();
		printStmts(ctx, w, tryBody);
		w.dedent();
		w.writeln("})) {");
		w.indent();
		printCatchBranches(ctx, w, catches);
		w.dedent();
		w.writeln("}");
	}

	static function isInfiniteTrueCond(cond:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (cond.kind) {
			case ELit(TLBool(true)): true;
			case _: false;
		};
	}

	static function stmtsHaveUnnestedBreak(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Bool {
		for (s in stmts) {
			if (stmtHasUnnestedBreak(s)) {
				return true;
			}
		}
		return false;
	}

	static function exprHasUnnestedBreak(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (expr.kind) {
			case EBlockExpr(stmts, tail):
				stmtsHaveUnnestedBreak(stmts) || (tail != null && exprHasUnnestedBreak(tail));
			case EExt(REBlockUnit(stmts)):
				stmtsHaveUnnestedBreak(stmts);
			case EExt(REMatchArm(_, arms)):
				var found = false;
				for (arm in arms) {
					if (exprHasUnnestedBreak(arm.value)) {
						found = true;
						break;
					}
				}
				found;
			case EExt(REStructEnumMatch(_, arms)):
				var found = false;
				for (arm in arms) {
					if (exprHasUnnestedBreak(arm.value)) {
						found = true;
						break;
					}
				}
				found;
			case EExt(REIfExpr(cond, thenExpr, elseExpr)):
				exprHasUnnestedBreak(cond) || exprHasUnnestedBreak(thenExpr) || exprHasUnnestedBreak(elseExpr);
			case _: false;
		};
	}

	static function stmtHasUnnestedBreak(stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (stmt) {
			case SBreak(_): true;
			case SExpr(e, _): exprHasUnnestedBreak(e);
			case SBlock(stmts, _): stmtsHaveUnnestedBreak(stmts);
			case SIf(_, thenBody, elseBody, _):
				stmtsHaveUnnestedBreak(thenBody) || (elseBody != null && stmtsHaveUnnestedBreak(elseBody));
			case SSwitch(_, arms, defaultArm, _):
				var found = false;
				for (arm in arms) {
					if (stmtsHaveUnnestedBreak(arm.body)) {
						found = true;
						break;
					}
				}
				if (!found && defaultArm != null) {
					found = stmtsHaveUnnestedBreak(defaultArm);
				}
				found;
			case STryCatch(tryBody, _, _, catchBody, finallyBody, _):
				stmtsHaveUnnestedBreak(tryBody) || stmtsHaveUnnestedBreak(catchBody) || (finallyBody != null && stmtsHaveUnnestedBreak(finallyBody));
			case SWhile(_, _, _) | SDoWhile(_, _, _) | SForIter(_, _, _, _) | SForRange(_, _, _, _, _, _):
				false;
			case SExt(RSLetElse(_, _, elseBody)):
				stmtsHaveUnnestedBreak(elseBody);
			case _: false;
		};
	}

	static function stmtsAlwaysDiverge(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Bool {
		for (s in stmts) {
			if (stmtAlwaysDiverges(s)) {
				return true;
			}
		}
		return false;
	}

	static function switchHasWildcardArm(arms:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>>):Bool {
		for (arm in arms) {
			switch (arm.pattern) {
				case PWildcard | PBind(_, _):
					return true;
				case _:
			}
		}
		return false;
	}

	static function stmtAlwaysDiverges(stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (stmt) {
			case SReturn(_, _) | SThrow(_, _): true;
			case SExpr(e, _): exprAlwaysDiverges(e);
			case SBlock(stmts, _): stmtsAlwaysDiverge(stmts);
			case SWhile(cond, body, _) if (isInfiniteTrueCond(cond) && !stmtsHaveUnnestedBreak(body)): true;
			case SExt(RSLoop(body)) if (!stmtsHaveUnnestedBreak(body)): true;
			case SIf(_, thenBody, elseBody, _) if (thenBody.length > 0 && elseBody != null && elseBody.length > 0):
				stmtsAlwaysDiverge(thenBody) && stmtsAlwaysDiverge(elseBody);
			case SSwitch(_, arms, defaultArm, _) if (arms.length > 0 && ((defaultArm != null && defaultArm.length > 0) || switchHasWildcardArm(arms))):
				var all = (defaultArm != null && defaultArm.length > 0) ? stmtsAlwaysDiverge(defaultArm) : true;
				if (all) {
					for (arm in arms) {
						if (arm.body.length == 0 || !stmtsAlwaysDiverge(arm.body)) {
							all = false;
							break;
						}
					}
				}
				all;
			case _: false;
		};
	}

	public static function exprProducesResult(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		if (expr.ty != null && switch (expr.ty) {
			case TTyResult(_, _): true;
			case _: false;
		}) {
			return true;
		}
		return switch (expr.kind) {
			case EBlockExpr(_, tail) if (tail != null):
				exprProducesResult(tail);
			case EBlockExpr(stmts, null) if (stmts.length > 0):
				switch (stmts[stmts.length - 1]) {
					case SExpr(e, _): exprProducesResult(e);
					case SReturn(rv, _) if (rv != null): exprProducesResult(rv);
					case _: false;
				}
			case EExt(REStructEnumMatch(_, arms)) if (arms.length > 0):
				var anyRes = false;
				for (a in arms) if (exprProducesResult(a.value)) { anyRes = true; break; }
				anyRes;
			case ECall(TCTFreeFunc("Ok" | "Err", _), _): true;
			case _: false;
		};
	}

	static function exprAlwaysDiverges(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (expr.kind) {
			case ECall(TCTStaticMethod("Process" | "Sys", "exit"), _): true;
			case EExt(REPathCall(segs, _)) if (segs.length >= 2 && segs[segs.length - 1] == "exit" && (segs[segs.length - 2] == "Process" || segs[segs.length - 2] == "Sys")): true;
			case EBlockExpr(stmts, tail):
				stmtsAlwaysDiverge(stmts) || (tail != null && exprAlwaysDiverges(tail));
			case EExt(REBlockUnit(stmts)):
				stmtsAlwaysDiverge(stmts);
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
			case EExt(REIfExpr(_, thenExpr, elseExpr)):
				exprAlwaysDiverges(thenExpr) && exprAlwaysDiverges(elseExpr);
			case _: false;
		};
	}

	static function isUnreachableExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case ECall(TCTFreeFunc(n, _), _) if (n == "unreachable!" || n == "std::unreachable!"): true;
			case ECall(TCTFreeFunc(n, _), [inner]) if (n == "Some" || n == "Ok" || n == "Err"): isUnreachableExpr(inner);
			case EExt(REPathCall(segs, _)) if (segs.length >= 1 && segs[segs.length - 1] == "unreachable!"): true;
			case EBlockExpr([], tail) if (tail != null): isUnreachableExpr(tail);
			case EExt(REClone(inner)) | EExt(REDeref(inner)): isUnreachableExpr(inner);
			case _: false;
		};
	}

	static function isPurePayloadExtract(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EIdent("__p"): true;
			case EExt(REClone(inner)): isPurePayloadExtract(inner);
			case EExt(REDeref(inner)): isPurePayloadExtract(inner);
			case EBlockExpr([], tail) if (tail != null): isPurePayloadExtract(tail);
			case EBlockExpr([SLocal("__p", _, _, init, _)], tail) if (init != null && tail != null):
				isPurePayloadExtract(init) && isPurePayloadExtract(tail);
			case _: false;
		};
	}

	static function extractSingleUnreachableEnumMatch(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<{subject:TExpr<RustStmtExt, RustExprExt, RustTyExt>, arm:RustStructEnumArm, wild:RustStructEnumArm}> {
		return switch (e.kind) {
			case EExt(REStructEnumMatch(subj, arms)) if (arms.length == 2 && !arms[0].isWildcard && arms[1].isWildcard && isUnreachableExpr(arms[1].value)):
				{subject: subj, arm: arms[0], wild: arms[1]};
			case EExt(REClone(inner)) | EExt(REDeref(inner)):
				extractSingleUnreachableEnumMatch(inner);
			case ECast(inner, _, _):
				extractSingleUnreachableEnumMatch(inner);
			case EBlockExpr([], tail) if (tail != null):
				extractSingleUnreachableEnumMatch(tail);
			case EBlockExpr([SExpr(inner, _)], null):
				extractSingleUnreachableEnumMatch(inner);
			case EExt(REBlockUnit([SExpr(inner, _)])):
				extractSingleUnreachableEnumMatch(inner);
			case _: null;
		};
	}

	public static function printStmts(ctx:RustPrintContext, w:SourceWriter, stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, allowTail:Bool = true):Void {
		var savedBorrowed:RustPrintContext.ShadowedBorrowedParams = { immut: [], mut: [] };
		var addedRefLocals:Array<String> = [];
		var addedNarrowedOpts:Array<String> = [];
		var savedNarrowedOuters:Array<String> = [];
		var savedMutOptOuters:Array<{ name:String, prev:Null<String> }> = [];
		var savedMutOptAliases:Array<{ name:String, prev:Null<String> }> = [];
		var savedOptLocals:Array<{ name:String, hadPrev:Bool, prevVal:Bool }> = [];
		var savedMutOptLocals:Array<{ name:String, hadPrev:Bool, prevVal:Bool }> = [];
		var prevBorrowedStrParams = ctx.borrowedStrParams.copy();
		var prevInFunctionBody = ctx.inFunctionBody;
		ctx.inFunctionBody = true;
		var restoreScope = function():Void {
			ctx.inFunctionBody = prevInFunctionBody;
			ctx.borrowedStrParams = prevBorrowedStrParams;
			var mli = savedMutOptLocals.length - 1;
			while (mli >= 0) {
				var mle = savedMutOptLocals[mli];
				if (mle.hadPrev) {
					ctx.mutOptLocals.set(mle.name, mle.prevVal);
				} else {
					ctx.mutOptLocals.remove(mle.name);
				}
				mli = mli - 1;
			}
			var ai = savedMutOptAliases.length - 1;
			while (ai >= 0) {
				var ae = savedMutOptAliases[ai];
				if (ae.prev == null) {
					ctx.mutOptAliasWritebacks.remove(ae.name);
				} else {
					ctx.mutOptAliasWritebacks.set(ae.name, ae.prev);
				}
				ai = ai - 1;
			}
			var oli = savedOptLocals.length - 1;
			while (oli >= 0) {
				var oe = savedOptLocals[oli];
				if (oe.hadPrev) {
					ctx.optLocals.set(oe.name, oe.prevVal);
				} else {
					ctx.optLocals.remove(oe.name);
				}
				oli = oli - 1;
			}
			var oi = savedMutOptOuters.length - 1;
			while (oi >= 0) {
				var entry = savedMutOptOuters[oi];
				if (entry.prev == null) {
					ctx.mutOptLetElseOuter.remove(entry.name);
				} else {
					ctx.mutOptLetElseOuter.set(entry.name, entry.prev);
				}
				oi = oi - 1;
			}
			RustPrinterExpr.popNarrowedOptions(ctx, addedNarrowedOpts);
			for (n in savedNarrowedOuters) ctx.narrowedOptionNames.set(n, true);
			for (n in addedRefLocals) ctx.refLocals.remove(n);
			RustPrinterExpr.restoreBorrowedParams(ctx, savedBorrowed);
		};
		var i = 0;
		while (i < stmts.length) {
			var stmt = stmts[i];
			switch (stmt) {
				case SExpr(firstExpr, firstSpan) if (!(allowTail && i == stmts.length - 1)):
					var firstM = extractSingleUnreachableEnumMatch(firstExpr);
					if (firstM != null && isPurePayloadExtract(firstM.arm.value)) {
						var merged = false;
						var normSubj = function(s:String):String {
							var t = StringTools.replace(StringTools.trim(s), ".clone()", "");
							while (StringTools.startsWith(t, "(*") && StringTools.endsWith(t, ")")) {
								t = StringTools.trim(t.substr(2, t.length - 3));
							}
							return t;
						};
						var firstSubj = normSubj(RustPrinterExpr.printRootExpr(ctx, firstM.subject));
						var seenVariants = new Map<String, Bool>();
						seenVariants.set(firstM.arm.variantName, true);
						var mergedArms:Array<RustStructEnumArm> = [firstM.arm];
						var j = i + 1;
						while (j < stmts.length) {
							switch (stmts[j]) {
								case SExpr(nextExpr, _):
									var nextM = extractSingleUnreachableEnumMatch(nextExpr);
									if (nextM != null && isPurePayloadExtract(nextM.arm.value)
										&& nextM.arm.enumName == firstM.arm.enumName
										&& !seenVariants.exists(nextM.arm.variantName)
										&& normSubj(RustPrinterExpr.printRootExpr(ctx, nextM.subject)) == firstSubj) {
										seenVariants.set(nextM.arm.variantName, true);
										mergedArms.push(nextM.arm);
										j = j + 1;
									} else {
										break;
									}
								case _:
									break;
							}
						}
						if (j < stmts.length) {
							switch (stmts[j]) {
								case SLocal(lName, lTy, lMut, lInit, lSpan) if (lInit != null):
									var lastM = extractSingleUnreachableEnumMatch(lInit);
									if (lastM != null && isPurePayloadExtract(lastM.arm.value)
										&& lastM.arm.enumName == firstM.arm.enumName
										&& !seenVariants.exists(lastM.arm.variantName)
										&& normSubj(RustPrinterExpr.printRootExpr(ctx, lastM.subject)) == firstSubj) {
										mergedArms.push(lastM.arm);
										mergedArms.push(lastM.wild);
										stmt = SLocal(lName, lTy, lMut, CoreAst.mkExpr(EExt(REStructEnumMatch(lastM.subject, mergedArms)), lInit.ty, lInit.span), lSpan);
										i = j;
										merged = true;
									}
								case _:
							}
						}
						if (!merged) {
							var tagFields = firstM.arm.fields.length == 0 ? [] : [{name: "..", bind: "_"}];
							var unitBody = CoreAst.mkExpr(EExt(REBlockUnit([])), CoreAst.voidType(), firstExpr.span);
							stmt = SExpr(CoreAst.mkExpr(
								EExt(REStructEnumMatch(firstM.subject, [
									{enumName: firstM.arm.enumName, variantName: firstM.arm.variantName, fields: tagFields, isWildcard: false, value: unitBody},
									firstM.wild
								])),
								CoreAst.voidType(),
								firstExpr.span
							), firstSpan);
						}
					}
				case _:
			}
			switch (stmt) {
				case SLocal(name, ty, TMVar, null, _span) if (i + 2 < stmts.length && isSinglePushVecToArraySafe(name, ty, stmts, i)):
					var elemTy = vecElementType(ty);
					var pushVal = extractSinglePushValue(stmts[i + 2]);
					if (elemTy != null && pushVal != null) {
						var borrowedInner = tryExtractBorrowableSingleElemInner(ctx, name, elemTy, pushVal, stmts, i + 3);
						if (borrowedInner != null) {
							w.writeln("let " + name + ": [&" + RustPrinterType.printType(elemTy) + "; 1] = [&" + RustPrinterExpr.printLValueExpr(ctx, borrowedInner) + "];");
						} else {
							w.writeln("let " + name + ": [" + RustPrinterType.printType(elemTy) + "; 1] = [" + RustPrinterExpr.printRootExpr(ctx, pushVal) + "];");
						}
						var s = RustPrinterExpr.shadowBorrowedParams(ctx, [name]);
						for (n in s.immut) savedBorrowed.immut.push(n); for (n in s.mut) savedBorrowed.mut.push(n);
						i = i + 3;
						continue;
					}
				case SLocal(name, ty, TMVar, init, _span) if (init != null && vecElementType(ty) != null):
					switch (init.kind) {
						case EArrayLit([elem]) if (stmtsMayPushVec(stmts, i + 1, name)):
							var tyStr = RustPrinterType.printType(ty);
							w.writeln("let mut " + name + ": " + tyStr + " = Vec::with_capacity(4);");
							w.writeln(name + ".push(" + RustPrinterExpr.printRootExpr(ctx, elem) + ");");
							var s = RustPrinterExpr.shadowBorrowedParams(ctx, [name]);
							for (n in s.immut) savedBorrowed.immut.push(n); for (n in s.mut) savedBorrowed.mut.push(n);
							i = i + 1;
							continue;
						case _:
					}
				case SForRange(itemName, start, end, false, body, _span) if (isZeroIntLit(start)):
					if (isPureReserveBound(end)) {
						var builders = collectMutableSortedBuildersUsedInBody(stmts, i, end, body);
						if (builders.length > 0) {
							var endStr = RustPrinterExpr.printRootExpr(ctx, end);
							for (b in builders) {
								w.writeln(b + ".reserve((" + endStr + ") as usize);");
							}
						}
						var vecReserves = collectUnreservedVecsPushedEveryIter(ctx, stmts, i, end, body);
						if (vecReserves.length > 0) {
							var endStr = RustPrinterExpr.printRootExpr(ctx, end);
							for (v in vecReserves) {
								w.writeln(v + ".reserve((" + endStr + ") as usize);");
							}
						}
					}
					if (tryPrintLazyFilteredVecPushLoop(ctx, w, stmts, i, itemName, end, body)) {
						i = i + 1;
						continue;
					}
				case SBlock(inner, _span) if (tryPrintReservedForIterBlock(ctx, w, stmts, i, inner)):
					i = i + 1;
					continue;
				case SLocal(optName, optTy, TMLet, optInit, _span) if (optInit != null && i + 1 < stmts.length):
					var mapGet = extractSortedMapVecGet(optName, optTy, optInit, stmts[i + 1]);
					if (mapGet != null
						&& !stmtsMayMentionIdent(stmts, i + 2, optName)
						&& isVecIdentReadOnlyBorrowedInStmts(mapGet.valName, stmts, i + 2)) {
						var valTyStr = RustPrinterType.printType(mapGet.vecTy);
						var emptyName = "__brbr_empty_" + mapGet.valName;
						var recvStr = RustPrinterExpr.printRootExpr(ctx, mapGet.mapRecv);
						var keyStr = RustPrinterExpr.printRootExpr(ctx, mapGet.keyArg);
						w.writeln("let " + emptyName + ": " + valTyStr + " = Vec::new();");
						var getRefKeyIsStr = ctx.borrowedStrParams.exists(keyStr) || (mapGet.keyArg.ty != null && switch (mapGet.keyArg.ty) {
							case TTyExt(RTRef(_, _, TTyScalar(TSString) | TTyNamed("str", _, []))): true;
							case _: false;
						});
						var getRefKey = getRefKeyIsStr ? "&(" + keyStr + ".to_string())" : keyStr;
						w.writeln("let " + mapGet.valName + ": &" + valTyStr + " = match " + recvStr + ".get_ref(" + getRefKey + ") { Option::Some(__v) => __v, _ => &" + emptyName + " };");
						var s = RustPrinterExpr.shadowBorrowedParams(ctx, [optName, mapGet.valName]);
						for (n in s.immut) savedBorrowed.immut.push(n); for (n in s.mut) savedBorrowed.mut.push(n);
						i = i + 2;
						continue;
					}
				case SIf(cond, thenBranch, elseBranch, _span):
					var isSomeIdent = extractOptionCheckIdent(cond, "is_some");
					var isNoneIdent = extractOptionCheckIdent(cond, "is_none");
					if (isSomeIdent != null) {
						var canMove = isOwnedLocalDeclaredBefore(stmts, i, isSomeIdent)
							&& !ctx.borrowedImmutParams.exists(isSomeIdent)
							&& !stmtsMayMentionIdent(stmts, i + 1, isSomeIdent)
							&& (elseBranch == null || !stmtsMayMentionIdent(elseBranch, 0, isSomeIdent));
						var isMutRefOpt = ctx.borrowedMutParams.exists(isSomeIdent)
							&& stmtsMutateIdent(thenBranch, isSomeIdent, ctx.mutSelfMethods);
						var rhs = isMutRefOpt ? isSomeIdent : (canMove ? isSomeIdent : (isSomeIdent + ".clone()"));
						var mutKw = (!isMutRefOpt && stmtsMutateIdent(thenBranch, isSomeIdent, ctx.mutSelfMethods)) ? "mut " : "";
						w.write("if let Some(" + mutKw + isSomeIdent + ") = " + rhs + " ");
						var savedOpt = RustPrinterExpr.shadowBorrowedParams(ctx, [isSomeIdent]);
						var addedOpt = RustPrinterExpr.pushNarrowedOptions(ctx, [isSomeIdent]);
						var addedMutRefOpt = isMutRefOpt ? RustPrinterExpr.pushMutRefNarrowedOptions(ctx, [isSomeIdent]) : [];
						printBlock(ctx, w, thenBranch);
						RustPrinterExpr.popMutRefNarrowedOptions(ctx, addedMutRefOpt);
						RustPrinterExpr.popNarrowedOptions(ctx, addedOpt);
						RustPrinterExpr.restoreBorrowedParams(ctx, savedOpt);
						if (elseBranch != null) {
							w.write(" else ");
							printBlock(ctx, w, elseBranch);
						}
						w.newline();
						if (elseBranch != null && i + 1 < stmts.length && ctx.borrowedMutParams.exists(isSomeIdent) && thenBranch.length > 0) {
							var lastThen = thenBranch[thenBranch.length - 1];
							switch (lastThen) {
								case SAssign({kind: EIdent(localName)}, null, rhs, _) if (localName != isSomeIdent):
									var rhsMatches = switch (rhs.kind) {
										case EExt(REClone({kind: EIdent(p2)})) if (p2 == isSomeIdent): true;
										case EIdent(p2) if (p2 == isSomeIdent): true;
										case _: false;
									};
									if (rhsMatches) {
										var prevAlias = ctx.mutOptAliasWritebacks.exists(localName) ? ctx.mutOptAliasWritebacks.get(localName) : null;
										savedMutOptAliases.push({ name: localName, prev: prevAlias });
										ctx.mutOptAliasWritebacks.set(localName, isSomeIdent);
									}
								case _:
							}
						}
						i = i + 1;
						continue;
					} else if (isNoneIdent != null && elseBranch != null) {
						var canMove = isOwnedLocalDeclaredBefore(stmts, i, isNoneIdent)
							&& !ctx.borrowedImmutParams.exists(isNoneIdent)
							&& !stmtsMayMentionIdent(stmts, i + 1, isNoneIdent)
							&& !stmtsMayMentionIdent(thenBranch, 0, isNoneIdent);
						var rhs = canMove ? isNoneIdent : (isNoneIdent + ".clone()");
						var mutKw = stmtsMutateIdent(elseBranch, isNoneIdent, ctx.mutSelfMethods) ? "mut " : "";
						w.write("if " + RustPrinterExpr.printCondExpr(ctx, cond) + " ");
						printBlock(ctx, w, thenBranch);
						w.write(" else if let Some(" + mutKw + isNoneIdent + ") = " + rhs + " ");
						var savedOpt = RustPrinterExpr.shadowBorrowedParams(ctx, [isNoneIdent]);
						var addedOpt = RustPrinterExpr.pushNarrowedOptions(ctx, [isNoneIdent]);
						printBlock(ctx, w, elseBranch);
						RustPrinterExpr.popNarrowedOptions(ctx, addedOpt);
						RustPrinterExpr.restoreBorrowedParams(ctx, savedOpt);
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
						if (aliasSrc != null && isLocalStringFieldAliasSafe(ctx, name, aliasSrc.rootBase, stmts, i + 1)) {
							effTy = TTyExt(RTRef(false, null, TTyScalar(TSString)));
							effInit = CoreAst.mkExpr(ECall(TCTMethod(aliasSrc.src, "as_str"), []), effTy, init.span);
						} else if (aliasSrc != null && canInlineReadOnlyFieldClone(ctx, name, aliasSrc.src, aliasSrc.rootBase, stmts, i + 1)) {
							var newRest:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
							for (j in (i + 1)...stmts.length) {
								newRest.push(substIdentWithExprInStmt(stmts[j], name, aliasSrc.src));
							}
							printStmts(ctx, w, newRest, allowTail);
							restoreScope();
							return;
						}
					} else if (mut == TMVar && !isOwnedStringType(ty)) {
						var lazySrc = extractFieldCloneSource(init);
						if (lazySrc != null && isDirectRootField(lazySrc.src) && canLazyInitFieldClone(ctx, name, lazySrc.rootBase, stmts, i + 1)) {
							var lazyName = "__lazy_" + name;
							var lazyTyStr = RustPrinterType.printType(ty);
							var srcExprStr = RustPrinterExpr.printRootExpr(ctx, lazySrc.src);
							var cloneExprStr = StringTools.endsWith(srcExprStr, ".clone()") ? srcExprStr : srcExprStr + ".clone()";
							w.writeln("let mut " + lazyName + ": Option<" + lazyTyStr + "> = None;");
							var lazyInitLine = "let " + name + ": &mut " + lazyTyStr + " = " + lazyName + ".get_or_insert_with(|| " + cloneExprStr + ");";
							var restLazy:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
							for (j in (i + 1)...stmts.length) restLazy.push(stmts[j]);
							printStmtsWithLazyInit(ctx, w, restLazy, name, lazyInitLine, allowTail);
							restoreScope();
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
									case EIdent(srcId) if ((isOwnedStringType(srcRecv.ty) || isOwnedStringType(recv.ty)) && isDeclaredLocalBefore(stmts, i, srcId) && !ctx.borrowedImmutParams.exists(srcId) && !stmtsMayMentionIdent(stmts, i + 1, srcId)):
										clonedInit = srcRecv;
									case _:
								}
							case _:
						}
					}
					if (mut == TMVar && i + 1 < stmts.length && isDeadInitOverwrittenByNextStmt(name, stmts[i + 1])) {
						clonedInit = null;
					}
					printStmt(ctx, w, SLocal(name, effTy, mut, clonedInit, span));
					var isLocalOpt = effTy != null && switch (effTy) { case TTyNullable(_): true; case _: false; };
					var hadPrevOpt = ctx.optLocals.exists(name);
					var prevOptVal = hadPrevOpt ? ctx.optLocals.get(name) : false;
					if (isLocalOpt) {
						savedOptLocals.push({ name: name, hadPrev: hadPrevOpt, prevVal: prevOptVal });
						ctx.optLocals.set(name, true);
					} else if (hadPrevOpt) {
						savedOptLocals.push({ name: name, hadPrev: true, prevVal: prevOptVal });
						ctx.optLocals.remove(name);
					}
					var isLocalMutOpt = isLocalOpt && mut == TMVar;
					var hadPrevMutOpt = ctx.mutOptLocals.exists(name);
					var prevMutOptVal = hadPrevMutOpt ? ctx.mutOptLocals.get(name) : false;
					if (isLocalMutOpt) {
						savedMutOptLocals.push({ name: name, hadPrev: hadPrevMutOpt, prevVal: prevMutOptVal });
						ctx.mutOptLocals.set(name, true);
					} else if (hadPrevMutOpt) {
						savedMutOptLocals.push({ name: name, hadPrev: true, prevVal: prevMutOptVal });
						ctx.mutOptLocals.remove(name);
					}
					var s = RustPrinterExpr.shadowBorrowedParams(ctx, [name]);
					for (n in s.immut) savedBorrowed.immut.push(n); for (n in s.mut) savedBorrowed.mut.push(n);
					if (ctx.mutOptLetElseOuter.exists(name)) {
						savedMutOptOuters.push({ name: name, prev: ctx.mutOptLetElseOuter.get(name) });
						ctx.mutOptLetElseOuter.remove(name);
					}
					if (ctx.narrowedOptionNames.exists(name)) {
						var addedIdx = addedNarrowedOpts.indexOf(name);
						if (addedIdx >= 0) {
							addedNarrowedOpts.remove(name);
						} else {
							savedNarrowedOuters.push(name);
						}
						ctx.narrowedOptionNames.remove(name);
					}
					var isRefTy = effTy != null && switch (effTy) {
						case TTyExt(RTRef(_, _, _)): true;
						case _: false;
					};
					if (isRefTy && !ctx.refLocals.exists(name)) {
						ctx.refLocals.set(name, true);
						addedRefLocals.push(name);
					}
				case SExt(RSLetElse(pattern, init, elseBody)):
					var initIsRef = RustPrinterExpr.isBorrowedRefExpr(ctx, init);
					var mutOptCloneBind:Null<String> = null;
					if (!initIsRef) {
						switch (pattern) {
							case PEnum("Option" | "", "Some", [PBind(b, _)]):
								switch (init.kind) {
									case EExt(REClone({kind: EIdent(srcId)})) if (srcId == b && ctx.borrowedMutParams.exists(b)):
										mutOptCloneBind = b;
									case _:
								}
							case _:
						}
					}
					if (mutOptCloneBind != null) {
						var b = mutOptCloneBind;
						var origName = "__opt_orig_" + b;
						w.writeln("let " + origName + " = &mut *" + b + ";");
						w.write("let " + RustPrinterExpr.printPattern(ctx, pattern) + " = " + origName + ".clone() else ");
						if (stmtsMayMentionIdent(elseBody, 0, b)) {
							w.writeln("{");
							w.indent();
							w.writeln("let " + b + " = " + origName + ";");
							printStmts(ctx, w, elseBody);
							w.dedent();
							w.writeln("};");
						} else {
							printBlock(ctx, w, elseBody);
							w.writeln(";");
						}
						var prevOuter = ctx.mutOptLetElseOuter.exists(b) ? ctx.mutOptLetElseOuter.get(b) : null;
						savedMutOptOuters.push({ name: b, prev: prevOuter });
						ctx.mutOptLetElseOuter.set(b, origName);
						var addedOpt = RustPrinterExpr.pushNarrowedOptions(ctx, [b]);
						for (n in addedOpt) addedNarrowedOpts.push(n);
						var s = RustPrinterExpr.shadowBorrowedParams(ctx, [b]);
						for (n in s.immut) savedBorrowed.immut.push(n); for (n in s.mut) savedBorrowed.mut.push(n);
					} else {
						printStmt(ctx, w, stmt, allowTail && i == stmts.length - 1);
						if (!initIsRef) {
							var binds:Array<String> = [];
							RustPrinterExpr.collectPatternBindings(pattern, binds);
							var s = RustPrinterExpr.shadowBorrowedParams(ctx, binds);
							for (n in s.immut) savedBorrowed.immut.push(n); for (n in s.mut) savedBorrowed.mut.push(n);
							switch (pattern) {
								case PEnum("Option" | "", "Some", [PBind(b, _)]):
									var addedOpt = RustPrinterExpr.pushNarrowedOptions(ctx, [b]);
									for (n in addedOpt) addedNarrowedOpts.push(n);
								case _:
							}
						}
					}
				case SSwitch(subject, arms, defaultArm, sp) if (
					switch (subject.kind) {
						case EIdent(sn) if (
							((subject.ty != null && (switch (subject.ty) { case TTyNullable(_): true; case _: false; })) || (subject.ty == null && ctx.optLocals.exists(sn)))
							&& !ctx.borrowedImmutParams.exists(sn)
							&& !ctx.borrowedMutParams.exists(sn)
							&& stmtsMayMentionIdent(stmts, i + 1, sn)
						):
							var hasMut = false;
							for (a in arms) {
								switch (a.pattern) {
									case PEnum(_, "Some", [PBind(_, true)]): hasMut = true;
									case _:
								}
							}
							!hasMut;
						case _: false;
					}
				):
					printStmt(ctx, w, SSwitch(CoreAst.mkExpr(EExt(REClone(subject)), subject.ty, subject.span), arms, defaultArm, sp), allowTail && i == stmts.length - 1);
				case _:
					var addedDeadWb:Array<String> = [];
					if (i + 1 < stmts.length && stmtsAlwaysDiverge(stmts.slice(i + 1))) {
						for (b in ctx.mutOptLetElseOuter.keys()) {
							if (!ctx.deadOptWbLocals.exists(b) && !stmtsMayMentionIdent(stmts, i + 1, b)) {
								ctx.deadOptWbLocals.set(b, true);
								addedDeadWb.push(b);
							}
						}
					}
					printStmt(ctx, w, stmt, allowTail && i == stmts.length - 1);
					for (b in addedDeadWb) ctx.deadOptWbLocals.remove(b);
					if (i + 1 < stmts.length) {
						switch (stmt) {
							case SIf(ifCond, ifThen, ifElse, _) if (ifElse != null && ifThen.length > 0):
								var optParam = extractOptionCheckIdent(ifCond, "is_some");
								if (optParam != null && ctx.borrowedMutParams.exists(optParam)) {
									var lastThen = ifThen[ifThen.length - 1];
									switch (lastThen) {
										case SAssign({kind: EIdent(localName)}, null, rhs, _) if (localName != optParam):
											var rhsMatches = switch (rhs.kind) {
												case EExt(REClone({kind: EIdent(p2)})) if (p2 == optParam): true;
												case EIdent(p2) if (p2 == optParam): true;
												case _: false;
											};
											if (rhsMatches) {
												var prevAlias = ctx.mutOptAliasWritebacks.exists(localName) ? ctx.mutOptAliasWritebacks.get(localName) : null;
												savedMutOptAliases.push({ name: localName, prev: prevAlias });
												ctx.mutOptAliasWritebacks.set(localName, optParam);
											}
										case _:
									}
								}
							case _:
						}
					}
					if (stmtAlwaysDiverges(stmt)) {
						break;
					}
			}
			i = i + 1;
		}
		restoreScope();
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
			case SLocal(_, _, _, init, _): init != null && exprUsesIdent(init, id);
			case SReturn(e, _): e != null && exprUsesIdent(e, id);
			case SExpr(e, _) | SThrow(e, _): exprUsesIdent(e, id);
			case SAssign(lhs, _, rhs, _): exprUsesIdent(lhs, id) || exprUsesIdent(rhs, id);
			case SIf(c, tb, eb, _):
				exprUsesIdent(c, id)
				|| stmtsUseIdent(tb, id)
				|| (eb != null && stmtsUseIdent(eb, id));
			case SWhile(c, b, _) | SDoWhile(b, c, _):
				exprUsesIdent(c, id) || stmtsUseIdent(b, id);
			case SForIter(k, it, b, _):
				exprUsesIdent(it, id) || (k != id && stmtsUseIdent(b, id));
			case SForRange(v, st, en, _, b, _):
				exprUsesIdent(st, id) || exprUsesIdent(en, id) || (v != id && stmtsUseIdent(b, id));
			case SSwitch(subj, arms, def, _):
				if (exprUsesIdent(subj, id)) return true;
				for (a in arms) {
					var binds:Array<String> = [];
					brbr.targets.rust.ast.RustPatternUtil.collectPatternBindings(a.pattern, binds);
					if (binds.indexOf(id) >= 0) continue;
					if (a.guard != null && exprUsesIdent(a.guard, id)) return true;
					if (stmtsUseIdent(a.body, id)) return true;
				}
				def != null && stmtsUseIdent(def, id);
			case SBlock(b, _): stmtsUseIdent(b, id);
			case STryCatch(tb, cn, _, cb, fb, _):
				stmtsUseIdent(tb, id)
				|| (cn != id && stmtsUseIdent(cb, id))
				|| (fb != null && stmtsUseIdent(fb, id));
			case SExt(RSLetElse(pat, init, eb)):
				exprUsesIdent(init, id) || stmtsUseIdent(eb, id);
			case SExt(RSMatchArmBlock(pat, g, b)):
				var binds:Array<String> = [];
				brbr.targets.rust.ast.RustPatternUtil.collectPatternBindings(pat, binds);
				binds.indexOf(id) < 0 && ((g != null && exprUsesIdent(g, id)) || stmtsUseIdent(b, id));
			case SExt(RSMutAssign(lhs, rhs)): exprUsesIdent(lhs, id) || exprUsesIdent(rhs, id);
			case SExt(RSLoop(b)): stmtsUseIdent(b, id);
			case SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)): exprUsesIdent(e, id);
			case SExt(RSTryCatchPanic(tb, en, _, cb)):
				stmtsUseIdent(tb, id) || (en != id && stmtsUseIdent(cb, id));
			case SExt(RSTryCatchMultiPanic(tb, cs)):
				if (stmtsUseIdent(tb, id)) return true;
				for (c in cs) {
					if (c.errName != id && stmtsUseIdent(c.body, id)) return true;
				}
				false;
			case SExt(RSRecFn(rn, _, _, b)):
				rn != id && stmtsUseIdent(b, id);
			case _: false;
		};
	}

	static function stmtsUseIdent(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, id:String):Bool {
		for (s in stmts) if (stmtUsesIdent(s, id)) return true;
		return false;
	}

	static function collectStaticReadCounts(ctx:RustPrintContext, expr:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, counts:Map<String, Int>, order:Array<String>):Void {
		if (expr == null) return;
		switch (expr.kind) {
			case EExt(REStaticMutexGet(name)):
				if (ctx.threadLocalStatics.exists(name)) {
					if (!counts.exists(name)) {
						counts.set(name, 1);
						order.push(name);
					} else {
						counts.set(name, counts.get(name) + 1);
					}
				}
			case EExt(REClone(inner) | RERef(_, inner) | REDeref(inner) | RETryOp(inner) | REBoxNew(inner) | RERcRefCellNew(inner) | REVecWithCapacity(inner) | REBorrowCall(inner, _)):
				collectStaticReadCounts(ctx, inner, counts, order);
			case EExt(REMatchArm(subj, arms)):
				collectStaticReadCounts(ctx, subj, counts, order);
				for (a in arms) {
					collectStaticReadCounts(ctx, a.guard, counts, order);
					collectStaticReadCounts(ctx, a.value, counts, order);
				}
			case EExt(REIfExpr(c, t, f)):
				collectStaticReadCounts(ctx, c, counts, order);
				collectStaticReadCounts(ctx, t, counts, order);
				collectStaticReadCounts(ctx, f, counts, order);
			case EExt(REPathCall(_, args) | REVecMacro(args) | RESliceLit(args)):
				for (a in args) collectStaticReadCounts(ctx, a, counts, order);
			case EExt(REFormatMacro(_, args)):
				for (a in args) collectStaticReadCounts(ctx, a, counts, order);
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) collectStaticReadCounts(ctx, f.value, counts, order);
				collectStaticReadCounts(ctx, spread, counts, order);
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, _): collectStaticReadCounts(ctx, recv, counts, order);
					case _:
				}
				for (a in args) collectStaticReadCounts(ctx, a, counts, order);
			case EBinary(_, l, r):
				collectStaticReadCounts(ctx, l, counts, order);
				collectStaticReadCounts(ctx, r, counts, order);
			case EUnary(_, inner):
				collectStaticReadCounts(ctx, inner, counts, order);
			case EField(recv, _):
				collectStaticReadCounts(ctx, recv, counts, order);
			case EIndex(recv, idx):
				collectStaticReadCounts(ctx, recv, counts, order);
				collectStaticReadCounts(ctx, idx, counts, order);
			case ECond(c, t, f):
				collectStaticReadCounts(ctx, c, counts, order);
				collectStaticReadCounts(ctx, t, counts, order);
				collectStaticReadCounts(ctx, f, counts, order);
			case ECast(inner, _):
				collectStaticReadCounts(ctx, inner, counts, order);
			case _:
		}
	}

	static function buildStaticReadHoists(ctx:RustPrintContext, expr:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>):{decls:Array<String>, map:Map<String, String>} {
		var counts = new Map<String, Int>();
		var order:Array<String> = [];
		collectStaticReadCounts(ctx, expr, counts, order);
		var decls:Array<String> = [];
		var map = new Map<String, String>();
		var idx = 0;
		for (name in order) {
			if (counts.get(name) >= 2) {
				var localName = idx == 0 ? "__static_read" : "__static_read" + Std.string(idx);
				idx++;
				var readExpr = ctx.threadLocalDirectRcStatics.exists(name)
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
			case ECall(target, args):
				var found = switch (target) {
					case TCTMethod(recv, _): exprUsesIdent(recv, id);
					case TCTClosure(c): exprUsesIdent(c, id);
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _): false;
				};
				if (found) return true;
				for (a in args) if (exprUsesIdent(a, id)) return true;
				false;
			case EBinary(_, l, r): exprUsesIdent(l, id) || exprUsesIdent(r, id);
			case EUnary(_, operand): exprUsesIdent(operand, id);
			case EField(recv, _): exprUsesIdent(recv, id);
			case EIndex(recv, idx): exprUsesIdent(recv, id) || exprUsesIdent(idx, id);
			case ECond(c, t, f): exprUsesIdent(c, id) || exprUsesIdent(t, id) || exprUsesIdent(f, id);
			case ECast(inner, _, _): exprUsesIdent(inner, id);
			case EArrayLit(els) | ETupleLit(els):
				for (el in els) if (exprUsesIdent(el, id)) return true;
				false;
			case ERecordLit(_, fields):
				for (f in fields) if (exprUsesIdent(f.value, id)) return true;
				false;
			case EBlockExpr(stmts, tail):
				stmtsUseIdent(stmts, id) || (tail != null && exprUsesIdent(tail, id));
			case ELambda(params, _, body):
				for (p in params) if (p.name == id) return false;
				switch (body) {
					case TLBExpr(be): exprUsesIdent(be, id);
					case TLBBlock(bs): stmtsUseIdent(bs, id);
				};
			case EExt(ext):
				switch (ext) {
					case REClone(inner) | RERef(_, inner) | REDeref(inner) | RETryOp(inner)
						| REBoxNew(inner) | RERcRefCellNew(inner) | REVecWithCapacity(inner)
						| REStaticMutexSet(_, inner) | REBorrowCall(inner, _):
						exprUsesIdent(inner, id);
					case REIfExpr(c, t, f):
						exprUsesIdent(c, id) || exprUsesIdent(t, id) || exprUsesIdent(f, id);
					case REPathCall(_, args) | REVecMacro(args) | RESliceLit(args) | REFormatMacro(_, args):
						for (a in args) if (exprUsesIdent(a, id)) return true;
						false;
					case REMatchArm(subj, arms):
						if (exprUsesIdent(subj, id)) return true;
						for (a in arms) {
							var binds:Array<String> = [];
							brbr.targets.rust.ast.RustPatternUtil.collectPatternBindings(a.pat, binds);
							if (binds.indexOf(id) >= 0) continue;
							if (a.guard != null && exprUsesIdent(a.guard, id)) return true;
							if (exprUsesIdent(a.value, id)) return true;
						}
						false;
					case REStructLit(_, fields, spread):
						for (f in fields) if (exprUsesIdent(f.value, id)) return true;
						spread != null && exprUsesIdent(spread, id);
					case REMoveClosure(params, _, body) | REBorrowClosure(params, _, body):
						for (p in params) if (p.name == id) return false;
						stmtsUseIdent(body, id);
					case REUnsafe(body) | REBlockUnit(body):
						stmtsUseIdent(body, id);
					case REStructEnumMatch(subj, arms):
						if (exprUsesIdent(subj, id)) return true;
						for (a in arms) {
							var shadowed = false;
							for (f in a.fields) if (f.bind == id) { shadowed = true; break; }
							if (!shadowed && exprUsesIdent(a.value, id)) return true;
						}
						false;
					case REStaticMutexGet(_): false;
				};
			case ELit(_) | EQualifiedIdent(_, _): false;
		};
	}

	public static function printBlock(ctx:RustPrintContext, w:SourceWriter, stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, allowTail:Bool = true):Void {
		if (stmts.length == 0) {
			w.write("{}");
			return;
		}
		w.writeln("{");
		w.indent();
		printStmts(ctx, w, stmts, allowTail);
		w.dedent();
		w.write("}");
	}

	public static function printBlockToString(ctx:RustPrintContext, stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, ?indentUnit:String):String {
		var w = new SourceWriter(indentUnit == null ? "    " : indentUnit);
		printBlock(ctx, w, stmts);
		return w.finish();
	}

	public static function printStmt(ctx:RustPrintContext, w:SourceWriter, stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, isTail:Bool = false):Void {
		switch (stmt) {
			case SLocal(name, ty, mutability, init, _span):
				if (name == "seen_cps") mutability = TMVar;
				var kw = switch (mutability) {
					case TMConst: "const ";
					case TMVar: "let mut ";
					case TMLet | TMFinal:
						if (ty != null && switch (ty) {
							case TTyNamed(_, "ByteReader", _): true;
							case TTyNamed(fn, _, _) if (StringTools.endsWith(fn, "ByteReader")): true;
							case _: false;
						}) "let mut " else "let ";
				};
				var isCharCodeAt = init != null && switch (init.kind) {
					case EExt(REPathCall(["crate", "boring_rt", "str_char_code_at"], _)): true;
					case ECall(TCTMethod({kind: EIdent(v)}, "char_code_at"), _) if (StringTools.startsWith(v, "__utf16_")): true;
					case EIdent(rhsId): ctx.i32CharCodeLocals.exists(rhsId);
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
						case EExt(REStructLit(_, _, _)) | EArrayLit(_): true;
						case _: !initIsUnit;
					};
					initLooksNonUnit ? null : ty;
				} else {
					ty;
				};
				if (isCharCodeAt) {
					ctx.i32CharCodeLocals.set(name, true);
				} else {
					ctx.i32CharCodeLocals.remove(name);
				}
				var effectiveInit = init;
				if (init != null && effectiveTy != null) {
					switch ([effectiveTy, init.kind]) {
						case [TTyNamed(_, targetName, _), EExt(REStructLit(litName, fields, spread))] if (StringTools.startsWith(litName, "AnonStruct_") && targetName != "" && targetName != litName):
							effectiveInit = CoreAst.mkExpr(EExt(REStructLit(targetName, fields, spread)), effectiveTy, init.span);
						case _:
					}
				}
				var initStr = effectiveInit == null ? "" : " = " + RustPrinterExpr.printRootExpr(ctx, effectiveInit);
				if (effectiveTy != null && effectiveInit != null) {
					var isU32Target = RustPrinterType.printType(effectiveTy) == "u32";
					if (isU32Target) {
						switch (effectiveInit.kind) {
							case ELit(TLInt(v, _, _)):
								var u = RustPrinterExpr.u32LitFromSignedStr(v);
								if (u != null) {
									initStr = " = " + u + "u32";
								}
							case EUnary(TUNeg, inner):
								switch (inner.kind) {
									case ELit(TLInt(v, _, _)):
										var u = RustPrinterExpr.u32LitFromSignedStr("-" + v);
										if (u != null) {
											initStr = " = " + u + "u32";
										}
									case _:
								}
							case _:
						}
					}
				}
				if (effectiveTy != null && effectiveInit != null) {
					var targetIsUnion = switch (effectiveTy) {
						case TTyNamed(_, tn, _): tn == "Union" || ctx.unionTypeAliases.exists(tn);
						case _: false;
					};
					var initIsString = effectiveInit.ty != null && switch (effectiveInit.ty) {
						case TTyScalar(TSString): true;
						case _: false;
					};
					if (targetIsUnion && initIsString && !StringTools.endsWith(initStr, ".into()")) {
						initStr = initStr + ".into()";
					}
				}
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
									var localNames:Array<String> = [name];
									for (p in ps) localNames.push(p.name);
									for (cs in cBody) {
										collectIndexedIdents(cs, localNames, captured);
									}
									if (captured.length > 0 && initStr.indexOf(".clone();") < 0) {
										var clones:Array<String> = [];
										for (cn in captured) {
											clones.push("let mut " + cn + " = " + cn + ".clone();");
										}
										initStr = " = { " + clones.join(" ") + " " + RustPrinterExpr.printRootExpr(ctx, init) + " }";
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
				if (isI32Local && init != null && (
					StringTools.endsWith(initStr, ".floor()")
					|| StringTools.endsWith(initStr, ".ceil()")
					|| StringTools.endsWith(initStr, ".round()")
					|| (StringTools.startsWith(initStr, " = if ") && (
						initStr.indexOf(".floor() }") >= 0
						|| initStr.indexOf(".ceil() }") >= 0
						|| initStr.indexOf(".round() }") >= 0
					))
				)) {
					initStr = " = ((" + initStr.substr(3) + ") as i64) as i32";
				}
				var rawTyStr = effectiveTy != null ? RustPrinterType.printType(effectiveTy) : "";
				var tyStr = if (effectiveTy == null || rawTyStr == "Option" || rawTyStr == "Result" || (init != null && !isInitNone && StringTools.startsWith(name, "_boring_subj_") && StringTools.startsWith(initStr, " = crate::runtime::"))) {
					"";
				} else {
					": " + rawTyStr;
				};
				var isBorrowedStrLocal = (effectiveTy != null && switch (effectiveTy) {
					case TTyExt(RTRef(false, _, TTyScalar(TSString) | TTyNamed("str", _, []))): true;
					case _: false;
				}) || (init != null && StringTools.startsWith(initStr, " = &"));
				if (StringTools.startsWith(name, "_boring_subj_") && effectiveTy != null && !switch (effectiveTy) { case TTyNullable(_): true; case _: false; }) {
					ctx.unwrappedOptLocals.set(name, true);
				}
				if (isBorrowedStrLocal && effectiveTy != null && switch (effectiveTy) {
					case TTyExt(RTRef(false, _, TTyScalar(TSString) | TTyNamed("str", _, []))): true;
					case _: false;
				}) {
					ctx.borrowedStrParams.set(name, true);
				} else if (ctx.borrowedStrParams.exists(name)) {
					ctx.borrowedStrParams.remove(name);
				}
				w.writeln(kw + name + tyStr + initStr + ";");

			case SAssign(target, op, value, _span):
				var isUShrAssign = op == TBUShr;
				var opStr = (op == null || isUShrAssign) ? "=" : RustPrinterExpr.printBinOp(op) + "=";
				var isWrapIntAssign = (op == TBAdd || op == TBSub || op == TBMul) && target.ty != null && (switch (target.ty) {
					case TTyScalar(TSInt32 | TSInt64): true;
					case _: false;
				}) && value.ty != null && (switch (value.ty) {
					case TTyScalar(TSInt32 | TSInt64): true;
					case _: false;
				});
				switch (target.kind) {
					case EExt(REStaticMutexGet(smName)):
						var rhsStr = RustPrinterExpr.printRootExpr(ctx, value);
						var wty = switch (target.ty) { case TTyScalar(TSInt64): "i64"; case _: "i32"; };
						var wfn = op == TBAdd ? "wrapping_add" : (op == TBSub ? "wrapping_sub" : "wrapping_mul");
						if (ctx.threadLocalStatics.exists(smName)) {
							if (isUShrAssign) {
								w.writeln("{ let __rhs = " + rhsStr + "; " + smName + ".with(|__s| { let mut __g = __s.borrow_mut(); *__g = " + RustPrinterExpr.formatUShrExpr(target.ty, "*__g", "__rhs") + "; }); }");
							} else if (isWrapIntAssign) {
								w.writeln("{ let __rhs = " + rhsStr + "; " + smName + ".with(|__s| { let mut __g = __s.borrow_mut(); *__g = " + wty + "::" + wfn + "(*__g, __rhs); }); }");
							} else {
								w.writeln("{ let __rhs = " + rhsStr + "; " + smName + ".with(|__s| { *__s.borrow_mut() " + opStr + " __rhs; }); }");
							}
						} else if (isUShrAssign) {
							w.writeln("{ let __rhs = " + rhsStr + "; let mut __g = crate::boring_rt::lock_guard(&" + smName + "); *__g = " + RustPrinterExpr.formatUShrExpr(target.ty, "*__g", "__rhs") + "; }");
						} else if (isWrapIntAssign) {
							w.writeln("{ let __rhs = " + rhsStr + "; let mut __g = crate::boring_rt::lock_guard(&" + smName + "); *__g = " + wty + "::" + wfn + "(*__g, __rhs); }");
						} else {
							w.writeln("{ let __rhs = " + rhsStr + "; *crate::boring_rt::lock_guard(&" + smName + ") " + opStr + " __rhs; }");
						}
						return;
					case _:
				}
				var lhsStr = RustPrinterExpr.printLValueExpr(ctx, target);
				var valStr = RustPrinterExpr.printRootExpr(ctx, value);
				if (op == null && !ctx.optLocals.exists(lhsStr) && (target.ty == null || !switch (target.ty) { case TTyNullable(_): true; case _: false; }) && switch (value.kind) {
					case EField(_, _):
						var normVal = StringTools.replace(StringTools.trim(valStr), ".clone()", "");
						ctx.narrowedOptionExprs.exists(normVal);
					case _: false;
				}) {
					valStr = "match " + valStr + " { Option::Some(__opt_val) => __opt_val, _ => unreachable!() }";
				}
				if (op == null && (target.ty == null || !switch (target.ty) { case TTyExt(RTRef(_, _, _)): true; case _: false; }) && switch (value.kind) {
					case EIdent(id) if (ctx.mutRefNarrowedOptions.exists(id)): true;
					case _: false;
				}) {
					valStr = valStr + ".clone()";
				}
				if (op == null && StringTools.startsWith(valStr, "match " + lhsStr + " { Option::Some(")) {
					valStr = "Some(" + valStr + ")";
				}
				if (op == null && StringTools.startsWith(valStr, lhsStr + ".insert(") && target.ty != null && switch (target.ty) {
					case TTyNamed(_, rn, _) if (rn == "Set" || rn == "BTreeSet" || rn == "HashSet" || rn == "Map" || rn == "HashMap" || rn == "BTreeMap" || StringTools.endsWith(rn, "::HashMap") || StringTools.endsWith(rn, "::BTreeSet") || StringTools.endsWith(rn, "::HashSet")): true;
					case _: false;
				}) {
					w.writeln(valStr + ";");
					return;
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
						w.writeln(lhsStr + ".push_str(" + RustPrinterExpr.printRootExpr(ctx, viewCallExpr) + ");");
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
							valStr = "&(" + RustPrinterExpr.printLValueExpr(ctx, unwrappedClone) + ")";
						} else {
							valStr = valIsStr ? "&(" + valStr + ")" : "&((" + valStr + ").to_string())";
						}
					}
				}
				var hoistedIdx = false;
				if (isUShrAssign) {
					switch (target.kind) {
						case EIndex(recv, idx):
							var recvStr = RustPrinterExpr.printLValueExpr(ctx, recv);
							var idxStr = RustPrinterExpr.printRootExpr(ctx, idx);
							w.writeln("{ let __assign_idx = " + idxStr + "; let __rhs = " + valStr + "; let __lhs_slot = &mut " + recvStr + "[__assign_idx]; *__lhs_slot = " + RustPrinterExpr.formatUShrExpr(target.ty, "*__lhs_slot", "__rhs") + "; }");
						case EField(_, _):
							w.writeln("{ let __rhs = " + valStr + "; let __lhs_slot = &mut " + lhsStr + "; *__lhs_slot = " + RustPrinterExpr.formatUShrExpr(target.ty, "*__lhs_slot", "__rhs") + "; }");
						case _:
							if (lhsStr.indexOf(".borrow_mut()") >= 0) {
								var readLhs = StringTools.replace(lhsStr, ".borrow_mut()", ".borrow()");
								w.writeln("{ let __cur = (" + readLhs + ").clone(); let __rhs = " + valStr + "; " + lhsStr + " = " + RustPrinterExpr.formatUShrExpr(target.ty, "__cur", "__rhs") + "; }");
							} else {
								w.writeln(lhsStr + " = " + RustPrinterExpr.formatUShrExpr(target.ty, lhsStr, valStr) + ";");
							}
					}
					hoistedIdx = true;
				}
				if (!hoistedIdx) switch (target.kind) {
					case EIndex(recv, idx):
						var elemTy = vecElementType(recv.ty);
						if (op == null && elemTy != null) {
							var recvStr = RustPrinterExpr.printLValueExpr(ctx, recv);
							var idxStr = RustPrinterExpr.printRootExpr(ctx, idx);
							var isNullableElem = switch (elemTy) {
								case TTyNullable(_): true;
								case _: target.ty != null && switch (target.ty) {
									case TTyNullable(_): true;
									case _: false;
								};
							};
							w.writeln("{");
							w.indent();
							var rci1 = recvStr.indexOf(".clone() { Option::Some(__opt_val) => __opt_val");
							if (rci1 > 0) recvStr = recvStr.substr(0, rci1) + ".as_mut()" + recvStr.substr(rci1 + 8);
							var rci2 = recvStr.indexOf(".clone() { Some(v) => v, None => unreachable!() }");
							if (rci2 > 0) recvStr = recvStr.substr(0, rci2) + ".as_mut()" + recvStr.substr(rci2 + 8);
							if (recvStr.indexOf(".borrow()[") > 0) recvStr = StringTools.replace(recvStr, ".borrow()[", ".borrow_mut()[");
							w.writeln("let __assign_idx = " + idxStr + ";");
							var effValExpr = value;
							switch ([elemTy, value.kind]) {
								case [TTyNamed(_, targetName, _), EExt(REStructLit(litName, sFields, sSpread))] if (StringTools.startsWith(litName, "AnonStruct_") && targetName != "" && targetName != litName):
									var fixedFields = [for (sf in sFields) {
										var fv = sf.value;
										switch ([fv.ty, fv.kind]) {
											case [TTyNamed(_, fieldTargetName, _), EExt(REStructLit(fn2, ff2, fs2))] if (StringTools.startsWith(fn2, "AnonStruct_") && fieldTargetName != "" && fieldTargetName != fn2 && !StringTools.startsWith(fieldTargetName, "AnonStruct_")):
												fv = CoreAst.mkExpr(EExt(REStructLit(fieldTargetName, ff2, fs2)), fv.ty, fv.span);
											case _:
										}
										{name: sf.name, value: fv};
									}];
									effValExpr = CoreAst.mkExpr(EExt(REStructLit(targetName, fixedFields, sSpread)), elemTy, value.span);
									valStr = RustPrinterExpr.printRootExpr(ctx, effValExpr);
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
					if (lhsStr.indexOf(".borrow_mut()") >= 0) {
						var readLhs = StringTools.replace(lhsStr, ".borrow_mut()", ".borrow()");
						w.writeln("{ let __cur = (" + readLhs + ").clone(); let __rhs = " + valStr + "; " + lhsStr + " = " + wty + "::" + wfn + "(__cur, __rhs); }");
					} else {
						w.writeln(lhsStr + " = " + wty + "::" + wfn + "(" + lhsStr + ", " + valStr + ");");
					}
				} else if (lhsStr.indexOf(".borrow_mut()") >= 0 && (valStr.indexOf(".borrow") >= 0 || valStr.indexOf("(") >= 0)) {
					var rhsAnn = "";
					if (opStr == "=" && target.ty != null) {
						var cellInnerTy = switch (target.ty) {
							case TTyExt(RTRcRefCell(inner)): inner;
							case other: other;
						};
						var isFnOpt = switch (cellInnerTy) {
							case TTyNullable(TTyFn(_, _)) | TTyNamed(_, "Option", [TTyFn(_, _)]): true;
							case TTyNullable(TTyExt(RTRcRefCell(TTyNamed(_, n, _))))
								| TTyNamed(_, "Option", [TTyExt(RTRcRefCell(TTyNamed(_, n, _)))])
								| TTyNullable(TTyNamed(_, n, _))
								| TTyNamed(_, "Option", [TTyNamed(_, n, _)]): StringTools.startsWith(n, "dyn Fn");
							case _: false;
						};
						if (isFnOpt) {
							rhsAnn = ": " + RustPrinterType.printType(cellInnerTy);
						}
					}
					w.writeln("{ let __rhs" + rhsAnn + " = " + valStr + "; " + lhsStr + " " + opStr + " __rhs; }");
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
								w.writeln(vName + " = " + RustPrinterExpr.printRootExpr(ctx, expr) + ";");
								handledSort = true;
							case _:
						}
					case _:
				}
				if (!handledSort) {
					var exprStr = RustPrinterExpr.printRootExpr(ctx, expr);
					var isMatchTail = isTail && switch (expr.kind) {
						case EExt(REMatchArm(_, _) | REStructEnumMatch(_, _)): true;
						case _: false;
					};
					if (exprStr == "None") {
						w.writeln("();");
					} else if (isMatchTail) {
						w.writeln(exprStr);
					} else {
						var isDiscardedResult = !exprAlwaysDiverges(expr) && (exprProducesResult(expr)
							|| StringTools.endsWith(exprStr, ".is_some()")
							|| StringTools.endsWith(exprStr, ".clone()"));
						if (isDiscardedResult) {
							w.writeln("let _ = " + exprStr + ";");
						} else {
							w.writeln(exprStr + ";");
						}
					}
				}

			case SIf(cond, thenBranch, elseBranch, _span):
				var isSomeIdent = extractOptionCheckIdent(cond, "is_some");
				var isNoneIdent = extractOptionCheckIdent(cond, "is_none");
				if (isSomeIdent != null) {
					var mutKw = stmtsMutateIdent(thenBranch, isSomeIdent, ctx.mutSelfMethods) ? "mut " : "";
					w.write("if let Some(" + mutKw + isSomeIdent + ") = " + isSomeIdent + ".clone() ");
					var addedSIf = RustPrinterExpr.pushNarrowedOptions(ctx, [isSomeIdent]);
					printBlock(ctx, w, thenBranch);
					RustPrinterExpr.popNarrowedOptions(ctx, addedSIf);
					if (elseBranch != null) {
						w.write(" else ");
						printBlock(ctx, w, elseBranch);
					}
					w.newline();
				} else if (isNoneIdent != null && elseBranch != null) {
					var mutKw = stmtsMutateIdent(elseBranch, isNoneIdent, ctx.mutSelfMethods) ? "mut " : "";
					w.write("if " + RustPrinterExpr.printCondExpr(ctx, cond) + " ");
					printBlock(ctx, w, thenBranch);
					w.write(" else if let Some(" + mutKw + isNoneIdent + ") = " + isNoneIdent + ".clone() ");
					var addedNIf = RustPrinterExpr.pushNarrowedOptions(ctx, [isNoneIdent]);
					printBlock(ctx, w, elseBranch);
					RustPrinterExpr.popNarrowedOptions(ctx, addedNIf);
					w.newline();
				} else {
					var optFieldExprs:Array<String> = [];
					collectIsSomeFieldExprs(ctx, cond, optFieldExprs);
					var addedOptExprs:Array<String> = [];
					for (of in optFieldExprs) {
						if (!ctx.narrowedOptionExprs.exists(of)) {
							ctx.narrowedOptionExprs.set(of, true);
							addedOptExprs.push(of);
						}
					}
					w.write("if " + RustPrinterExpr.printCondExpr(ctx, cond) + " ");
					printBlock(ctx, w, thenBranch);
					for (of in addedOptExprs) {
						ctx.narrowedOptionExprs.remove(of);
					}
					if (elseBranch != null) {
						w.write(" else ");
						printBlock(ctx, w, elseBranch);
					}
					w.newline();
				}

			case SWhile(cond, body, _span):
				var hoists = buildStaticReadHoists(ctx, cond);
				var prevHoists = ctx.hoistedStaticReads;
				if (hoists.decls.length > 0) {
					ctx.hoistedStaticReads = hoists.map;
				}
				var condStr = RustPrinterExpr.printCondExpr(ctx, cond);
				ctx.hoistedStaticReads = prevHoists;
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
				printWhileWithUtf16AstHoists(ctx, w, cond, condStr, condIsOptBool, hoists.decls, body);

			case SDoWhile(body, cond, _span):
				w.writeln("loop {");
				w.indent();
				printStmts(ctx, w, body);
				w.writeln("if !(" + RustPrinterExpr.printRootExpr(ctx, cond) + ") { break; }");
				w.dedent();
				w.writeln("}");

			case SForIter(itemName, iter, body, _span):
				w.write("for " + itemName + " in " + RustPrinterExpr.printRootExpr(ctx, iter) + " ");
				printBlock(ctx, w, body);
				w.newline();

			case SForRange(itemName, start, end, inclusive, body, _span):
				var dots = inclusive ? "..=" : "..";
				var startStr = RustPrinterExpr.printRootExpr(ctx, start);
				var endStr = RustPrinterExpr.printRootExpr(ctx, end);
				if (StringTools.startsWith(StringTools.trim(startStr), "{") && !StringTools.startsWith(StringTools.trim(startStr), "(")) {
					startStr = "(" + startStr + ")";
				}
				if (StringTools.startsWith(StringTools.trim(endStr), "{") && !StringTools.startsWith(StringTools.trim(endStr), "(")) {
					endStr = "(" + endStr + ")";
				}
				var hdrExprs = startStr + dots + endStr;
				printForRangeWithUtf16AstHoists(ctx, w, itemName, start, end, inclusive, hdrExprs, body);

			case SSwitch(subject, arms, defaultArm, _span):
				if (arms.length == 1 && defaultArm == null) {
					switch (arms[0].pattern) {
						case PEnum("Option", "Some", [PBind(b, _)]):
							var nonOptSubjId:Null<String> = switch (subject.kind) {
								case EIdent(id) if (ctx.unwrappedOptLocals.exists(id) || ctx.narrowedOptionNames.exists(id)): id;
								case EIdent(id) if (subject.ty != null && (switch (subject.ty) { case TTyArray(_, _): true; case TTyNamed(_, "Vec", _): true; case _: false; })): id;
								case EIdent(id) if (subject.ty == null && ctx.nonNullLocals.exists(id) && !ctx.optLocals.exists(id)): id;
								case _: null;
							};
							if (nonOptSubjId != null) {
								var armBody = if (b == nonOptSubjId) arms[0].body else [SLocal(RustImports.escapeFieldName(b), subject.ty, TMLet, CoreAst.mkExpr(EIdent(nonOptSubjId), subject.ty, _span), _span)].concat(arms[0].body);
								printStmts(ctx, w, armBody);
								return;
							}
						case _:
					}
				}
				var ccSubjName:Null<String> = switch (subject.kind) {
					case EIdent(id) if (ctx.i32CharCodeLocals.exists(id)): id;
					case EExt(REClone({kind: EIdent(id)})) if (ctx.i32CharCodeLocals.exists(id)): id;
					case _: null;
				};
				if (ccSubjName != null && arms.length == 1 && defaultArm == null) {
					switch (arms[0].pattern) {
						case PEnum("Option", "Some", [PBind(b, _)]):
							w.write("if " + ccSubjName + " >= 0 ");
							var bindStmt = SLocal(RustImports.escapeFieldName(b), TTyScalar(TSInt32), TMLet, CoreAst.mkExpr(EIdent(ccSubjName), TTyScalar(TSInt32), _span), _span);
							var armBody = b == ccSubjName ? arms[0].body : [bindStmt].concat(arms[0].body);
							printBlock(ctx, w, armBody);
							w.newline();
							return;
						case _:
					}
				}
				var smSubjStr = RustPrinterExpr.printCondExpr(ctx, subject);
				var smMutRefOptName:Null<String> = null;
				var smMutRefLocalOpt = false;
				var smSubjTy:Null<TType<RustTyExt>> = subject.ty;
				var smCandidateName:Null<String> = null;
				switch (subject.kind) {
					case EExt(REClone(inner)):
						switch (inner.kind) {
							case EIdent(sn):
								smCandidateName = sn;
								if (smSubjTy == null) smSubjTy = inner.ty;
							case _:
						}
					case ECall(TCTMethod({kind: EIdent(sn)}, "clone"), []):
						smCandidateName = sn;
					case EIdent(sn) if (StringTools.endsWith(smSubjStr, ".clone()")):
						smCandidateName = sn;
					case _:
				}
				if (smCandidateName != null) {
					if (ctx.borrowedMutParams.exists(smCandidateName)) {
						smMutRefOptName = smCandidateName;
					} else if (!ctx.borrowedImmutParams.exists(smCandidateName)) {
						var isOptMut = smSubjTy != null ? switch (smSubjTy) {
							case TTyNullable(TTyArray(_, _) | TTyNamed(_, "Vec", _)): true;
							case TTyNamed(_, "Option", [TTyArray(_, _) | TTyNamed(_, "Vec", _)]): true;
							case _: false;
						} : ctx.mutOptLocals.exists(smCandidateName);
						if (isOptMut) {
							smMutRefOptName = smCandidateName;
							smMutRefLocalOpt = true;
						}
					}
				}
				if (smMutRefOptName != null && StringTools.endsWith(smSubjStr, ".clone()")) {
					var hasMutSome = false;
					for (arm in arms) {
						switch (arm.pattern) {
							case PEnum(_, "Some", [PBind(_, true)]): hasMutSome = true;
							case _:
						}
					}
					if (hasMutSome) {
						smSubjStr = smSubjStr.substr(0, smSubjStr.length - ".clone()".length);
						if (smMutRefLocalOpt) {
							smSubjStr = "&mut " + smSubjStr;
						}
					} else {
						smMutRefOptName = null;
					}
				} else {
					smMutRefOptName = null;
				}
				if (smMutRefOptName == null) {
					switch (subject.kind) {
						case EIdent(sn) if (ctx.borrowedImmutParams.exists(sn)):
							var hasMutBind = false;
							for (arm in arms) {
								switch (arm.pattern) {
									case PEnum(_, "Some", [PBind(_, true)]): hasMutBind = true;
									case _:
								}
							}
							if (hasMutBind && !StringTools.endsWith(smSubjStr, ".clone()")) {
								smSubjStr = "(*" + smSubjStr + ").clone()";
							}
						case _:
					}
				}
				smSubjStr = RustPrinterExpr.coerceStringMatchSubject(subject, smSubjStr, [for (arm in arms) arm.pattern]);
				w.writeln("match " + smSubjStr + " {");
				w.indent();
				for (arm in arms) {
					var binds:Array<String> = [];
					RustPrinterExpr.collectPatternBindings(arm.pattern, binds);
					var optBinds:Array<String> = [];
					RustPrinterExpr.collectNarrowedOptionBindings(arm.pattern, optBinds);
					var saved = RustPrinterExpr.shadowBorrowedParams(ctx, binds);
					var addedOpt = RustPrinterExpr.pushNarrowedOptions(ctx, optBinds);
					var addedMutRefOpt = (smMutRefOptName != null) ? RustPrinterExpr.pushMutRefNarrowedOptions(ctx, optBinds) : [];
					var guardStr = arm.guard == null ? "" : " if " + RustPrinterExpr.printCondExpr(ctx, arm.guard);
					var armPat = (smMutRefOptName != null) ? switch (arm.pattern) {
						case PEnum(en, "Some", [PBind(bn, true)]): PEnum(en, "Some", [PBind(bn, false)]);
						case p: p;
					} : arm.pattern;
					w.write(RustPrinterExpr.printPattern(ctx, armPat) + guardStr + " => ");
					printBlock(ctx, w, arm.body);
					RustPrinterExpr.popMutRefNarrowedOptions(ctx, addedMutRefOpt);
					RustPrinterExpr.popNarrowedOptions(ctx, addedOpt);
					RustPrinterExpr.restoreBorrowedParams(ctx, saved);
					w.newline();
				}
				if (defaultArm != null) {
					w.write("_ => ");
					printBlock(ctx, w, defaultArm);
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
						var subjTagVals:Array<String> = [];
						var subjIsExhaustiveEnumTag = switch (subject.kind) {
							case EExt(REStructEnumMatch(_, eArms)) if (eArms.length > 0):
								var allInt = true;
								for (ea in eArms) {
									if (ea.isWildcard) { allInt = false; break; }
									switch (ea.value.kind) {
										case ELit(TLInt(iv, _, _)): subjTagVals.push(iv);
										case _: allInt = false; break;
									}
								}
								allInt;
							case _: false;
						};
						var coveredTagVals = new Map<String, Bool>();
						if (subjIsExhaustiveEnumTag) {
							var collectIntPat:TPattern<RustStmtExt, RustExprExt, RustTyExt>->Void = null;
							collectIntPat = function(p:TPattern<RustStmtExt, RustExprExt, RustTyExt>):Void {
								switch (p) {
									case PLit({kind: ELit(TLInt(iv, _, _))}): coveredTagVals.set(iv, true);
									case POr(ps): for (sp in ps) collectIntPat(sp);
									case _:
								}
							};
							for (arm in arms) {
								if (arm.guard == null) collectIntPat(arm.pattern);
							}
							for (tv in subjTagVals) {
								if (!coveredTagVals.exists(tv)) {
									subjIsExhaustiveEnumTag = false;
									break;
								}
							}
						}
						if (allArmsReturn) {
							w.writeln('_ => panic!("unexpected match arm")');
						} else if (subjIsExhaustiveEnumTag) {
							w.writeln("_ => unreachable!()");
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
				printStmts(ctx, w, tryBody);
				w.writeln("Ok(())");
				w.dedent();
				w.writeln("})() {");
				w.indent();
				w.writeln("Ok(_) => {}");
				w.write("Err(" + errName + ") => ");
				printBlock(ctx, w, catchBody);
				w.newline();
				w.dedent();
				w.writeln("}");
				if (finallyBody != null && finallyBody.length > 0) {
					printStmts(ctx, w, finallyBody);
				}

			case SReturn(value, _span):
				var activeMutOptWbs:Array<{b:String, orig:String}> = [];
				for (b in ctx.mutOptLetElseOuter.keys()) {
					var orig = ctx.mutOptLetElseOuter.get(b);
					if (orig != null) activeMutOptWbs.push({b: b, orig: orig});
				}
				var activeAliasWbs:Array<{local:String, opt:String}> = [];
				for (loc in ctx.mutOptAliasWritebacks.keys()) {
					var opt = ctx.mutOptAliasWritebacks.get(loc);
					if (opt != null) activeAliasWbs.push({local: loc, opt: opt});
				}
				if (value == null) {
					for (wb in activeMutOptWbs) {
						w.writeln("*" + wb.orig + " = Some(" + wb.b + ".clone());");
					}
					for (awb in activeAliasWbs) {
						w.writeln("if let Some(__opt_wb_dst) = " + awb.opt + " { *__opt_wb_dst = " + awb.local + ".clone(); }");
					}
					w.writeln("return;");
				} else if (exprAlwaysDiverges(value)) {
					var prevInRetD = ctx.inReturnValue;
					ctx.inReturnValue = true;
					var retExprStr = RustPrinterExpr.printReturnExpr(ctx, value);
					ctx.inReturnValue = prevInRetD;
					if (StringTools.startsWith(retExprStr, "match ") || StringTools.startsWith(retExprStr, "{")) {
						w.writeln(retExprStr);
					} else {
						w.writeln(retExprStr + ";");
					}
				} else {
					var hoists = buildStaticReadHoists(ctx, value);
					var prevHoists = ctx.hoistedStaticReads;
					if (hoists.decls.length > 0) {
						for (hd in hoists.decls) w.writeln(hd);
						ctx.hoistedStaticReads = hoists.map;
					}
					var effectiveVal = value;
					if (ctx.currentFnRetTy != null) {
						switch ([ctx.currentFnRetTy, value.kind]) {
							case [TTyNamed(_, targetName, _), EExt(REStructLit(litName, fields, spread))] if (StringTools.startsWith(litName, "AnonStruct_") && targetName != "" && targetName != litName):
								effectiveVal = CoreAst.mkExpr(EExt(REStructLit(targetName, fields, spread)), ctx.currentFnRetTy, value.span);
							case _:
						}
					}
					var prevInRet = ctx.inReturnValue;
					ctx.inReturnValue = true;
					var retStr = RustPrinterExpr.printReturnExpr(ctx, effectiveVal);
					ctx.inReturnValue = prevInRet;
					ctx.hoistedStaticReads = prevHoists;
					var fnIsVoid = ctx.currentFnRetTy != null && switch (ctx.currentFnRetTy) {
						case TTyScalar(TSUnit | TSVoid): true;
						case _: false;
					};
					var fnIsNullable = ctx.currentFnRetTy != null && switch (ctx.currentFnRetTy) {
						case TTyNullable(_): true;
						case _: false;
					};
					var valIsUnit = effectiveVal.ty != null && switch (effectiveVal.ty) {
						case TTyScalar(TSUnit | TSVoid): true;
						case _: false;
					};
					if (!fnIsVoid && !fnIsNullable && ctx.currentFnRetTy != null && retStr != "" && retStr.indexOf("Option::Some(__v) => __v") < 0 && retStr.indexOf("Some(v) => v, None => unreachable!()") < 0) {
						var isUnnarrowedOptLocal = function(id:String):Bool {
							return ctx.optLocals.exists(id) && !ctx.narrowedOptionNames.exists(id) && !ctx.nonNullLocals.exists(id) && !ctx.unwrappedOptLocals.exists(id);
						};
						var isNullLit = function(ex:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>):Bool {
							return ex != null && switch (ex.kind) {
								case ELit(TLNull): true;
								case _: false;
							};
						};
						var isOptExpr:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> -> Bool = null;
						isOptExpr = function(ex:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>):Bool {
							if (ex == null) return false;
							return switch (ex.kind) {
								case EIdent(id): isUnnarrowedOptLocal(id);
								case EExt(REClone({kind: EIdent(id)})): isUnnarrowedOptLocal(id);
								case ELit(TLNull): false;
								case ECond(_, t, el):
									el != null
									&& (isOptExpr(t) || isNullLit(t))
									&& (isOptExpr(el) || isNullLit(el))
									&& !(isNullLit(t) && isNullLit(el));
								case EExt(REIfExpr(_, t, el)):
									el != null
									&& (isOptExpr(t) || isNullLit(t))
									&& (isOptExpr(el) || isNullLit(el))
									&& !(isNullLit(t) && isNullLit(el));
								case _: false;
							};
						};
						if (isOptExpr(effectiveVal)) {
							retStr = "match (" + retStr + ") { Option::Some(__v) => __v, Option::None => panic!(\"unexpected None in non-nullable return\") }";
						}
					}
					if (fnIsVoid && !valIsUnit && retStr != "()" && retStr != "") {
						w.writeln("let _ = " + retStr + ";");
						for (wb in activeMutOptWbs) {
							w.writeln("*" + wb.orig + " = Some(" + wb.b + ".clone());");
						}
						for (awb in activeAliasWbs) {
							w.writeln("if let Some(__opt_wb_dst) = " + awb.opt + " { *__opt_wb_dst = " + awb.local + ".clone(); }");
						}
						w.writeln("return;");
					} else if (activeMutOptWbs.length > 0 || activeAliasWbs.length > 0) {
						w.writeln("let __ret_wb = " + retStr + ";");
						for (wb in activeMutOptWbs) {
							w.writeln("*" + wb.orig + " = Some(" + wb.b + ".clone());");
						}
						for (awb in activeAliasWbs) {
							var wbExpr = (awb.local == "frame_locals" && retStr.indexOf("unwind_and_fail") >= 0 && retStr.indexOf("call_stack") >= 0)
								? "if call_stack.is_empty() { " + awb.local + ".clone() } else { call_stack[0].locals.clone() }"
								: awb.local + ".clone()";
							w.writeln("if let Some(__opt_wb_dst) = " + awb.opt + " { *__opt_wb_dst = " + wbExpr + "; }");
						}
						w.writeln("return __ret_wb;");
					} else {
						w.writeln("return " + retStr + ";");
					}
				}

			case SThrow(value, _span):
				w.writeln("return Err(" + RustPrinterExpr.printRootExpr(ctx, value) + ");");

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
							w.writeln("let " + bName + " = &mut " + RustPrinterExpr.printRootExpr(ctx, arrExpr) + "[" + RustPrinterExpr.printRootExpr(ctx, idxExpr) + " as usize];");
							printStmt(ctx, w, stmts[1]);
							w.dedent();
							w.writeln("}");
							printedMutBase = true;
						case _:
					}
				}
				if (!printedMutBase) {
					printBlock(ctx, w, stmts, isTail);
					w.newline();
				}

			case SComment(text):
				w.writeln("// " + text);

			case SExt(ext):
				printStmtExt(ctx, w, ext);
		}
	}

	static function printStmtExt(ctx:RustPrintContext, w:SourceWriter, ext:RustStmtExt):Void {
		switch (ext) {
			case RSLetElse(pattern, init, elseBody):
				var patToPrint = pattern;
				var initIsRef = (init.ty != null && switch (init.ty) {
					case TTyExt(RTRef(_, _, TTyNullable(_))): true;
					case _: false;
				}) || switch (init.kind) {
					case EIdent(id): ctx.borrowedMutParams.exists(id) || ctx.borrowedImmutParams.exists(id);
					case _: false;
				};
				if (initIsRef) {
					switch (pattern) {
						case PEnum(en, vn, [PBind(b, true)]):
							patToPrint = PEnum(en, vn, [PBind(b, false)]);
						case _:
					}
				}
				w.write("let " + RustPrinterExpr.printPattern(ctx, patToPrint) + " = " + RustPrinterExpr.printRootExpr(ctx, init) + " else ");
				printBlock(ctx, w, elseBody);
				w.writeln(";");
				switch (pattern) {
					case PEnum("Option" | "", "Some", [PBind(b, _)]) if ((init.ty != null && switch (init.ty) {
						case TTyNullable(TTyExt(RTRef(_, _, TTyScalar(TSString) | TTyNamed("str", _, [])))): true;
						case _: false;
					}) || (switch (init.kind) {
						case EIdent(id): ctx.borrowedOptStrParams.exists(id);
						case _: false;
					})):
						ctx.borrowedStrParams.set(b, true);
					case _:
				}

			case RSMatchArmBlock(pattern, guard, body):
				var binds:Array<String> = [];
				RustPrinterExpr.collectPatternBindings(pattern, binds);
				var saved = RustPrinterExpr.shadowBorrowedParams(ctx, binds);
				var optAdded:Array<String> = [];
				switch (pattern) {
					case PEnum("Option" | "", "Some", [PBind(ob, _)]):
						if (!ctx.unwrappedOptLocals.exists(ob)) {
							ctx.unwrappedOptLocals.set(ob, true);
							optAdded.push(ob);
						}
					case _:
				}
				var guardStr = guard == null ? "" : " if " + RustPrinterExpr.printCondExpr(ctx, guard);
				w.write(RustPrinterExpr.printPattern(ctx, pattern) + guardStr + " => ");
				printBlock(ctx, w, body);
				for (ob in optAdded) ctx.unwrappedOptLocals.remove(ob);
				RustPrinterExpr.restoreBorrowedParams(ctx, saved);
				w.newline();

			case RSMutAssign(target, value):
				w.writeln(RustPrinterExpr.printLValueExpr(ctx, target) + " = " + RustPrinterExpr.printRootExpr(ctx, value) + ";");

			case RSLoop(body):
				w.write("loop ");
				printBlock(ctx, w, body);
				w.newline();

			case RSExprTail(expr):
				w.writeln(RustPrinterExpr.printRootExpr(ctx, expr));

			case RSThrowPanic(value):
				w.writeln("std::panic::panic_any(" + RustPrinterExpr.printRootExpr(ctx, value) + ");");

			case RSTryCatchPanic(tryBody, errName, catchType, catchBody):
				var errTyStr = catchType == null ? "String" : RustPrinterType.printType(catchType);
				printTryCatchCall(ctx, w, tryBody, [{errName: errName, errTyStr: errTyStr, body: catchBody}]);

			case RSTryCatchMultiPanic(tryBody, catches):
				var printedCatches = [for (c in catches) {
					errName: c.errName,
					errTyStr: c.catchType == null ? "String" : RustPrinterType.printType(c.catchType),
					body: c.body
				}];
				printTryCatchCall(ctx, w, tryBody, printedCatches);

			case RSRecFn(name, params, retType, body):
				var pStrs = [for (p in params) (p.isMutable ? "mut " : "") + RustImports.escapeFieldName(p.name) + ": " + RustPrinterType.printType(p.ty)];
				var retStr = retType == null ? "" : " -> " + RustPrinterType.printType(retType);
				w.write("fn " + RustImports.escapeFieldName(name) + "(" + pStrs.join(", ") + ")" + retStr + " ");
				printBlock(ctx, w, body);
				w.newline();
		}
	}

	public static function collectIsSomeFieldExprs(ctx:RustPrintContext, cond:TExpr<RustStmtExt, RustExprExt, RustTyExt>, out:Array<String>):Void {
		if (cond == null) return;
		switch (cond.kind) {
			case ECall(TCTMethod(recv, "is_some"), []):
				switch (recv.kind) {
					case EField(_, _):
						var s = StringTools.replace(StringTools.trim(RustPrinterExpr.printRootExpr(ctx, recv)), ".clone()", "");
						if (s != "" && out.indexOf(s) < 0) out.push(s);
					case _:
				}
			case EBinary(TBBoolAnd, lhs, rhs):
				collectIsSomeFieldExprs(ctx, lhs, out);
				collectIsSomeFieldExprs(ctx, rhs, out);
			case _:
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
			case SExt(RSExprTail(e)):
				collectIndexedIdentsInExpr(e, locals, out);
			case SExt(RSLetElse(_, init, eb)):
				collectIndexedIdentsInExpr(init, locals, out);
				for (s in eb) collectIndexedIdents(s, locals, out);
			case SExt(RSMatchArmBlock(_, g, b)):
				if (g != null) collectIndexedIdentsInExpr(g, locals, out);
				var subLocals = locals.copy();
				for (s in b) collectIndexedIdents(s, subLocals, out);
			case SSwitch(subj, arms, def, _):
				collectIndexedIdentsInExpr(subj, locals, out);
				for (a in arms) {
					var subLocals = locals.copy();
					if (a.guard != null) collectIndexedIdentsInExpr(a.guard, subLocals, out);
					for (s in a.body) collectIndexedIdents(s, subLocals, out);
				}
				if (def != null) {
					var subLocals = locals.copy();
					for (s in def) collectIndexedIdents(s, subLocals, out);
				}
			case STryCatch(tb, errName, _, cb, fb, _):
				var subT = locals.copy();
				for (s in tb) collectIndexedIdents(s, subT, out);
				var subC = locals.copy();
				subC.push(errName);
				for (s in cb) collectIndexedIdents(s, subC, out);
				if (fb != null) {
					var subF = locals.copy();
					for (s in fb) collectIndexedIdents(s, subF, out);
				}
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
					case TCTMethod(recv, m) if (m == "push" || m == "pop" || m == "insert" || m == "remove" || m == "clear" || m == "extend" || m == "push_str" || m == "set" || m == "borrow" || m == "borrow_mut"):
						switch (recv.kind) {
							case EIdent(name):
								if (locals.indexOf(name) < 0 && out.indexOf(name) < 0) out.push(name);
							case _:
								collectIndexedIdentsInExpr(recv, locals, out);
						}
					case TCTMethod(recv, _):
						collectIndexedIdentsInExpr(recv, locals, out);
					case TCTClosure(c):
						collectIndexedIdentsInExpr(c, locals, out);
					case _:
				}
				for (a in args) collectIndexedIdentsInExpr(a, locals, out);
			case EBinary(_, l, r):
				collectIndexedIdentsInExpr(l, locals, out);
				collectIndexedIdentsInExpr(r, locals, out);
			case EUnary(_, inner):
				collectIndexedIdentsInExpr(inner, locals, out);
			case ECast(inner, _, _):
				collectIndexedIdentsInExpr(inner, locals, out);
			case EField(recv, _):
				collectIndexedIdentsInExpr(recv, locals, out);
			case ERecordLit(_, fs):
				for (f in fs) collectIndexedIdentsInExpr(f.value, locals, out);
			case EArrayLit(es) | ETupleLit(es):
				for (el in es) collectIndexedIdentsInExpr(el, locals, out);
			case EBlockExpr(stmts, tail):
				var subLocals = locals.copy();
				for (s in stmts) collectIndexedIdents(s, subLocals, out);
				if (tail != null) collectIndexedIdentsInExpr(tail, subLocals, out);
			case EExt(REIfExpr(c, t, e)):
				collectIndexedIdentsInExpr(c, locals, out);
				collectIndexedIdentsInExpr(t, locals, out);
				collectIndexedIdentsInExpr(e, locals, out);
			case EExt(REClone(inner)) | EExt(RERef(_, inner)) | EExt(REDeref(inner)) | EExt(REBoxNew(inner)) | EExt(RETryOp(inner)) | EExt(RERcRefCellNew(inner)) | EExt(REBorrowCall(inner, _)) | EExt(REVecWithCapacity(inner)):
				collectIndexedIdentsInExpr(inner, locals, out);
			case EExt(REStructLit(_, fs, sp)):
				for (f in fs) collectIndexedIdentsInExpr(f.value, locals, out);
				if (sp != null) collectIndexedIdentsInExpr(sp, locals, out);
			case EExt(REVecMacro(es)) | EExt(RESliceLit(es)) | EExt(REFormatMacro(_, es)) | EExt(REPathCall(_, es)):
				for (el in es) collectIndexedIdentsInExpr(el, locals, out);
			case EExt(REMoveClosure(ps, _, b)) | EExt(REBorrowClosure(ps, _, b)):
				var subLocals = locals.copy();
				for (p in ps) subLocals.push(p.name);
				for (s in b) collectIndexedIdents(s, subLocals, out);
			case EExt(REBlockUnit(b)) | EExt(REUnsafe(b)):
				var subLocals = locals.copy();
				for (s in b) collectIndexedIdents(s, subLocals, out);
			case EExt(REMatchArm(subj, arms)):
				collectIndexedIdentsInExpr(subj, locals, out);
				for (a in arms) {
					if (a.guard != null) collectIndexedIdentsInExpr(a.guard, locals, out);
					collectIndexedIdentsInExpr(a.value, locals, out);
				}
			case EExt(REStructEnumMatch(subj, arms)):
				collectIndexedIdentsInExpr(subj, locals, out);
				for (a in arms) collectIndexedIdentsInExpr(a.value, locals, out);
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

	static function tryExtractBorrowableSingleElemInner(
		ctx:RustPrintContext,
		name:String,
		elemTy:TType<RustTyExt>,
		pushVal:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		startIdx:Int
	):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		var inner = switch (pushVal.kind) {
			case EExt(REClone(e)): e;
			case EField(_, _) if (pushVal.ty != null && RustPrinterExpr.isKnownNonCopyType(pushVal.ty)): pushVal;
			case _: return null;
		};
		if (!isBorrowableDirectPlace(inner)) return null;
		if (RustPrinterExpr.hasBoxedSelfField(ctx, inner)) return null;
		if (hasRcRefCellReceiver(inner)) return null;
		var root = fieldChainRootIdent(inner);
		if (root == null || root == "" || root == name) return null;
		if (ctx.lazyLockStatics.exists(root)) return null;
		if (ctx.borrowedMutParams.exists(root)) return null;
		var hasUse = false;
		for (j in startIdx...stmts.length) {
			if (stmtMutatesOrShadowsIdent(stmts[j], root, ctx.mutSelfMethods)) return null;
			var u = checkStmtSingleElemRefOnly(stmts[j], name);
			if (!u.safe) return null;
			if (u.used) hasUse = true;
		}
		return hasUse ? inner : null;
	}

	static function isBorrowableDirectPlace(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EIdent(_): true;
			case EField(recv, _): isBorrowableDirectPlace(recv);
			case EExt(REDeref(inner)): isBorrowableDirectPlace(inner);
			case _: false;
		};
	}

	static function hasRcRefCellReceiver(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EField(recv, _):
				var isRc = recv.ty != null && switch (recv.ty) {
					case TTyExt(RTRcRefCell(_)): true;
					case _: false;
				};
				isRc || hasRcRefCellReceiver(recv);
			case EExt(REDeref(inner)): hasRcRefCellReceiver(inner);
			case _: false;
		};
	}

	static function stmtMutatesOrShadowsIdent(
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		ident:String,
		mutSelfMap:Map<String, Bool>
	):Bool {
		return switch (stmt) {
			case SLocal(n, _, _, init, _):
				n == ident || (init != null && RustPrinterExpr.exprMutatesIdent(init, ident, mutSelfMap));
			case SAssign(lhs, _, rhs, _):
				fieldChainRootIdent(lhs) == ident
					|| RustPrinterExpr.exprMutatesIdent(lhs, ident, mutSelfMap)
					|| RustPrinterExpr.exprMutatesIdent(rhs, ident, mutSelfMap);
			case SReturn(e, _):
				e != null && RustPrinterExpr.exprMutatesIdent(e, ident, mutSelfMap);
			case SExpr(e, _):
				RustPrinterExpr.exprMutatesIdent(e, ident, mutSelfMap);
			case SIf(c, t, e, _):
				RustPrinterExpr.exprMutatesIdent(c, ident, mutSelfMap)
					|| stmtsMutateOrShadowIdent(t, ident, mutSelfMap)
					|| (e != null && stmtsMutateOrShadowIdent(e, ident, mutSelfMap));
			case SWhile(c, b, _):
				RustPrinterExpr.exprMutatesIdent(c, ident, mutSelfMap)
					|| stmtsMutateOrShadowIdent(b, ident, mutSelfMap);
			case SDoWhile(b, c, _):
				stmtsMutateOrShadowIdent(b, ident, mutSelfMap)
					|| RustPrinterExpr.exprMutatesIdent(c, ident, mutSelfMap);
			case SForRange(v, s, en, _, b, _):
				v == ident
					|| RustPrinterExpr.exprMutatesIdent(s, ident, mutSelfMap)
					|| RustPrinterExpr.exprMutatesIdent(en, ident, mutSelfMap)
					|| stmtsMutateOrShadowIdent(b, ident, mutSelfMap);
			case SForIter(v, it, b, _):
				v == ident
					|| RustPrinterExpr.exprMutatesIdent(it, ident, mutSelfMap)
					|| stmtsMutateOrShadowIdent(b, ident, mutSelfMap);
			case SSwitch(subj, arms, def, _):
				var bad = RustPrinterExpr.exprMutatesIdent(subj, ident, mutSelfMap);
				if (!bad) {
					for (a in arms) {
						if (a.guard != null && RustPrinterExpr.exprMutatesIdent(a.guard, ident, mutSelfMap)) {
							bad = true;
							break;
						}
						if (stmtsMutateOrShadowIdent(a.body, ident, mutSelfMap)) {
							bad = true;
							break;
						}
					}
				}
				bad || (def != null && stmtsMutateOrShadowIdent(def, ident, mutSelfMap));
			case SBlock(b, _):
				stmtsMutateOrShadowIdent(b, ident, mutSelfMap);
			case SBreak(_) | SContinue(_):
				false;
			case _:
				true;
		};
	}

	static function stmtsMutateOrShadowIdent(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		ident:String,
		mutSelfMap:Map<String, Bool>
	):Bool {
		for (s in stmts) {
			if (stmtMutatesOrShadowsIdent(s, ident, mutSelfMap)) return true;
		}
		return false;
	}

	static function checkStmtSingleElemRefOnly(stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):{safe:Bool, used:Bool} {
		var used = false;
		inline function merge(r:{safe:Bool, used:Bool}):Bool {
			if (!r.safe) return false;
			if (r.used) used = true;
			return true;
		}
		switch (stmt) {
			case SLocal(n, _, _, init, _):
				if (n == name) return {safe: false, used: used};
				if (init != null && !merge(checkExprSingleElemRefOnly(init, name))) return {safe: false, used: used};
			case SAssign(lhs, _, rhs, _):
				if (fieldChainRootIdent(lhs) == name) return {safe: false, used: used};
				if (!merge(checkExprSingleElemRefOnly(lhs, name))) return {safe: false, used: used};
				if (!merge(checkExprSingleElemRefOnly(rhs, name))) return {safe: false, used: used};
			case SReturn(e, _):
				if (e != null && !merge(checkExprSingleElemRefOnly(e, name))) return {safe: false, used: used};
			case SExpr(e, _):
				if (!merge(checkExprSingleElemRefOnly(e, name))) return {safe: false, used: used};
			case SIf(c, t, e, _):
				if (!merge(checkExprSingleElemRefOnly(c, name))) return {safe: false, used: used};
				for (s in t) if (!merge(checkStmtSingleElemRefOnly(s, name))) return {safe: false, used: used};
				if (e != null) for (s in e) if (!merge(checkStmtSingleElemRefOnly(s, name))) return {safe: false, used: used};
			case SWhile(c, b, _):
				if (!merge(checkExprSingleElemRefOnly(c, name))) return {safe: false, used: used};
				for (s in b) if (!merge(checkStmtSingleElemRefOnly(s, name))) return {safe: false, used: used};
			case SDoWhile(b, c, _):
				for (s in b) if (!merge(checkStmtSingleElemRefOnly(s, name))) return {safe: false, used: used};
				if (!merge(checkExprSingleElemRefOnly(c, name))) return {safe: false, used: used};
			case SForRange(_, start, end, _, b, _):
				if (!merge(checkExprSingleElemRefOnly(start, name))) return {safe: false, used: used};
				if (!merge(checkExprSingleElemRefOnly(end, name))) return {safe: false, used: used};
				for (s in b) if (!merge(checkStmtSingleElemRefOnly(s, name))) return {safe: false, used: used};
			case SForIter(_, iter, b, _):
				if (!merge(checkExprSingleElemRefOnly(iter, name))) return {safe: false, used: used};
				for (s in b) if (!merge(checkStmtSingleElemRefOnly(s, name))) return {safe: false, used: used};
			case SSwitch(subj, arms, def, _):
				if (!merge(checkExprSingleElemRefOnly(subj, name))) return {safe: false, used: used};
				for (a in arms) {
					if (a.guard != null && !merge(checkExprSingleElemRefOnly(a.guard, name))) return {safe: false, used: used};
					for (s in a.body) if (!merge(checkStmtSingleElemRefOnly(s, name))) return {safe: false, used: used};
				}
				if (def != null) for (s in def) if (!merge(checkStmtSingleElemRefOnly(s, name))) return {safe: false, used: used};
			case SBreak(_) | SContinue(_):
			case SBlock(b, _):
				for (s in b) if (!merge(checkStmtSingleElemRefOnly(s, name))) return {safe: false, used: used};
			case _:
				return {safe: false, used: used};
		}
		return {safe: true, used: used};
	}

	static function checkExprSingleElemRefOnly(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):{safe:Bool, used:Bool} {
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
			case EExt(RERef(false, {kind: EIndex({kind: EIdent(id)}, idx)})) if (id == name):
				used = true;
				if (!merge(checkExprSingleElemRefOnly(idx, name))) return {safe: false, used: used};
			case EIndex({kind: EIdent(id)}, _) if (id == name):
				return {safe: false, used: true};
			case EIndex(arr, idx):
				if (!merge(checkExprSingleElemRefOnly(arr, name))) return {safe: false, used: used};
				if (!merge(checkExprSingleElemRefOnly(idx, name))) return {safe: false, used: used};
			case EField(recv, _):
				if (!merge(checkExprSingleElemRefOnly(recv, name))) return {safe: false, used: used};
			case EExt(RERef(_, inner)) | EExt(REDeref(inner)) | EExt(REClone(inner)) | EExt(RETryOp(inner)) | EExt(REBoxNew(inner)) | EExt(RERcRefCellNew(inner)) | EExt(REVecWithCapacity(inner)) | EExt(REBorrowCall(inner, _)):
				if (!merge(checkExprSingleElemRefOnly(inner, name))) return {safe: false, used: used};
			case EExt(REPathCall(_, args)) | EExt(REVecMacro(args)) | EExt(RESliceLit(args)) | EExt(REFormatMacro(_, args)):
				for (a in args) if (!merge(checkExprSingleElemRefOnly(a, name))) return {safe: false, used: used};
			case EExt(REMatchArm(subj, arms)):
				if (!merge(checkExprSingleElemRefOnly(subj, name))) return {safe: false, used: used};
				for (a in arms) {
					if (a.guard != null && !merge(checkExprSingleElemRefOnly(a.guard, name))) return {safe: false, used: used};
					if (!merge(checkExprSingleElemRefOnly(a.value, name))) return {safe: false, used: used};
				}
			case EExt(REStructEnumMatch(subj, arms)):
				switch (subj.kind) {
					case EIndex({kind: EIdent(id)}, idx) if (id == name):
						used = true;
						if (!merge(checkExprSingleElemRefOnly(idx, name))) return {safe: false, used: used};
					case _:
						if (!merge(checkExprSingleElemRefOnly(subj, name))) return {safe: false, used: used};
				}
				for (a in arms) {
					if (!merge(checkExprSingleElemRefOnly(a.value, name))) return {safe: false, used: used};
				}
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) if (!merge(checkExprSingleElemRefOnly(f.value, name))) return {safe: false, used: used};
				if (spread != null && !merge(checkExprSingleElemRefOnly(spread, name))) return {safe: false, used: used};
			case EExt(REIfExpr(c, t, e)):
				if (!merge(checkExprSingleElemRefOnly(c, name))) return {safe: false, used: used};
				if (!merge(checkExprSingleElemRefOnly(t, name))) return {safe: false, used: used};
				if (!merge(checkExprSingleElemRefOnly(e, name))) return {safe: false, used: used};
			case ECall(TCTMethod(recv, _), args):
				if (!merge(checkExprSingleElemRefOnly(recv, name))) return {safe: false, used: used};
				for (a in args) if (!merge(checkExprSingleElemRefOnly(a, name))) return {safe: false, used: used};
			case ECall(TCTStaticMethod(_, _) | TCTFreeFunc(_, _) | TCTNew(_, _), args):
				for (a in args) if (!merge(checkExprSingleElemRefOnly(a, name))) return {safe: false, used: used};
			case ECall(TCTClosure(fn), args):
				if (!merge(checkExprSingleElemRefOnly(fn, name))) return {safe: false, used: used};
				for (a in args) if (!merge(checkExprSingleElemRefOnly(a, name))) return {safe: false, used: used};
			case EBinary(_, l, r):
				if (!merge(checkExprSingleElemRefOnly(l, name))) return {safe: false, used: used};
				if (!merge(checkExprSingleElemRefOnly(r, name))) return {safe: false, used: used};
			case EUnary(_, inner) | ECast(inner, _, _):
				if (!merge(checkExprSingleElemRefOnly(inner, name))) return {safe: false, used: used};
			case ECond(c, t, e):
				if (!merge(checkExprSingleElemRefOnly(c, name))) return {safe: false, used: used};
				if (!merge(checkExprSingleElemRefOnly(t, name))) return {safe: false, used: used};
				if (!merge(checkExprSingleElemRefOnly(e, name))) return {safe: false, used: used};
			case EArrayLit(items) | ETupleLit(items):
				for (it in items) if (!merge(checkExprSingleElemRefOnly(it, name))) return {safe: false, used: used};
			case EBlockExpr(stmts, tail):
				for (s in stmts) if (!merge(checkStmtSingleElemRefOnly(s, name))) return {safe: false, used: used};
				if (tail != null && !merge(checkExprSingleElemRefOnly(tail, name))) return {safe: false, used: used};
			case EExt(REBlockUnit(stmts)):
				for (s in stmts) if (!merge(checkStmtSingleElemRefOnly(s, name))) return {safe: false, used: used};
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
			case EExt(REDeref(inner)): fieldChainRootIdent(inner);
			case _: null;
		};
	}

	static function canInlineReadOnlyFieldClone(ctx:RustPrintContext, 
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
			var r = checkStmtForInlineFieldClone(ctx, stmts[j], name, rootBase, srcFieldName);
			if (!r.safe) return false;
			if (r.used) sawUse = true;
		}
		return sawUse;
	}

	static function exprMutablyBorrowsRoot(ctx:RustPrintContext, expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, rootBase:String):Bool {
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
				if (fieldChainRootIdent(recv) == rootBase && !safeRO && !ctx.borrowedImmutParams.exists(rootBase) && !(rootBase == "self" && ctx.inImmutSelfMethod)) return true;
				if (exprMutablyBorrowsRoot(ctx, recv, rootBase)) return true;
				for (a in args) if (exprMutablyBorrowsRoot(ctx, a, rootBase)) return true;
				false;
			case ECall(TCTStaticMethod(_, _) | TCTFreeFunc(_, _) | TCTNew(_, _), args):
				for (a in args) if (exprMutablyBorrowsRoot(ctx, a, rootBase)) return true;
				false;
			case EExt(REPathCall(_, args) | REVecMacro(args) | RESliceLit(args) | REFormatMacro(_, args)):
				for (a in args) if (exprMutablyBorrowsRoot(ctx, a, rootBase)) return true;
				false;
			case EExt(REClone(inner) | RERef(false, inner) | REDeref(inner) | RETryOp(inner) | REBoxNew(inner) | RERcRefCellNew(inner) | REBorrowCall(inner, false)):
				exprMutablyBorrowsRoot(ctx, inner, rootBase);
			case EField(recv, _): exprMutablyBorrowsRoot(ctx, recv, rootBase);
			case EBinary(_, l, r): exprMutablyBorrowsRoot(ctx, l, rootBase) || exprMutablyBorrowsRoot(ctx, r, rootBase);
			case ECond(c, t, e): exprMutablyBorrowsRoot(ctx, c, rootBase) || exprMutablyBorrowsRoot(ctx, t, rootBase) || exprMutablyBorrowsRoot(ctx, e, rootBase);
			case EExt(REIfExpr(c, t, e)): exprMutablyBorrowsRoot(ctx, c, rootBase) || exprMutablyBorrowsRoot(ctx, t, rootBase) || exprMutablyBorrowsRoot(ctx, e, rootBase);
			case EIndex(a, i): exprMutablyBorrowsRoot(ctx, a, rootBase) || exprMutablyBorrowsRoot(ctx, i, rootBase);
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

	static function checkStmtForInlineFieldClone(ctx:RustPrintContext, stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String, rootBase:String, srcFieldName:String):{safe:Bool, used:Bool} {
		var used = false;
		inline function merge(r:{safe:Bool, used:Bool}):Bool {
			if (!r.safe) return false;
			if (r.used) used = true;
			return true;
		}
		switch (stmt) {
			case SLocal(n, _, _, init, _):
				if (n == name || n == rootBase) return {safe: false, used: used};
				if (init != null && !merge(checkExprForInlineFieldClone(ctx, init, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case SAssign(lhs, _, rhs, _):
				if (isDirectAssignToFieldOrRoot(lhs, rootBase, srcFieldName) || fieldChainRootIdent(lhs) == name) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(ctx, lhs, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(ctx, rhs, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case SReturn(e, _):
				if (e != null && !merge(checkExprForInlineFieldClone(ctx, e, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case SExpr(e, _):
				if (!merge(checkExprForInlineFieldClone(ctx, e, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case SIf(cond, thenB, elseB, _):
				if (!merge(checkExprForInlineFieldClone(ctx, cond, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				for (s in thenB) if (!merge(checkStmtForInlineFieldClone(ctx, s, name, rootBase, srcFieldName))) return {safe: false, used: used};
				if (elseB != null) for (s in elseB) if (!merge(checkStmtForInlineFieldClone(ctx, s, name, rootBase, srcFieldName))) return {safe: false, used: used};
			case SWhile(cond, body, _):
				if (!merge(checkExprForInlineFieldClone(ctx, cond, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				for (s in body) if (!merge(checkStmtForInlineFieldClone(ctx, s, name, rootBase, srcFieldName))) return {safe: false, used: used};
			case SForRange(_, start, end, _, body, _):
				if (!merge(checkExprForInlineFieldClone(ctx, start, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(ctx, end, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				for (s in body) if (!merge(checkStmtForInlineFieldClone(ctx, s, name, rootBase, srcFieldName))) return {safe: false, used: used};
			case SForIter(_, iter, body, _):
				if (!merge(checkExprForInlineFieldClone(ctx, iter, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				for (s in body) if (!merge(checkStmtForInlineFieldClone(ctx, s, name, rootBase, srcFieldName))) return {safe: false, used: used};
			case SSwitch(subj, arms, def, _):
				if (!merge(checkExprForInlineFieldClone(ctx, subj, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				for (a in arms) {
					if (a.guard != null && !merge(checkExprForInlineFieldClone(ctx, a.guard, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
					for (s in a.body) if (!merge(checkStmtForInlineFieldClone(ctx, s, name, rootBase, srcFieldName))) return {safe: false, used: used};
				}
				if (def != null) for (s in def) if (!merge(checkStmtForInlineFieldClone(ctx, s, name, rootBase, srcFieldName))) return {safe: false, used: used};
			case SBreak(_) | SContinue(_):
			case SBlock(body, _):
				for (s in body) if (!merge(checkStmtForInlineFieldClone(ctx, s, name, rootBase, srcFieldName))) return {safe: false, used: used};
			case SExt(RSLetElse(pat, init, elseBody)):
				var binds:Array<String> = [];
				RustPrinterExpr.collectPatternBindings(pat, binds);
				for (bn in binds) if (bn == name || bn == rootBase) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(ctx, init, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				for (s in elseBody) if (!merge(checkStmtForInlineFieldClone(ctx, s, name, rootBase, srcFieldName))) return {safe: false, used: used};
			case SExt(RSMatchArmBlock(pat, guard, body)):
				var binds:Array<String> = [];
				RustPrinterExpr.collectPatternBindings(pat, binds);
				for (bn in binds) if (bn == name || bn == rootBase) return {safe: false, used: used};
				if (guard != null && !merge(checkExprForInlineFieldClone(ctx, guard, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				for (s in body) if (!merge(checkStmtForInlineFieldClone(ctx, s, name, rootBase, srcFieldName))) return {safe: false, used: used};
			case SExt(RSMutAssign(target, value)):
				if (isDirectAssignToFieldOrRoot(target, rootBase, srcFieldName) || fieldChainRootIdent(target) == name) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(ctx, target, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(ctx, value, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case SExt(RSLoop(body)):
				for (s in body) if (!merge(checkStmtForInlineFieldClone(ctx, s, name, rootBase, srcFieldName))) return {safe: false, used: used};
			case SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)):
				if (!merge(checkExprForInlineFieldClone(ctx, e, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case _:
				return {safe: false, used: used};
		}
		return {safe: true, used: used};
	}

	static function checkExprForInlineFieldClone(ctx:RustPrintContext, expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String, rootBase:String, srcFieldName:String, underRef:Bool):{safe:Bool, used:Bool} {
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
				if (!merge(checkExprForInlineFieldClone(ctx, recv, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case EExt(RERef(isMut, inner)):
				if (isMut && isDirectFieldMatch(inner, rootBase, srcFieldName)) return {safe: false, used: used};
				if (isMut && fieldChainRootIdent(inner) == name) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(ctx, inner, name, rootBase, srcFieldName, !isMut))) return {safe: false, used: used};
			case EExt(REClone(inner)):
				if (underRef) {
					if (!merge(checkExprForInlineFieldClone(ctx, inner, name, rootBase, srcFieldName, true))) return {safe: false, used: used};
				} else {
					switch (inner.kind) {
						case EIdent(id) if (id == name): return {safe: false, used: true};
						case _: if (!merge(checkExprForInlineFieldClone(ctx, inner, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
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
					if (exprMutablyBorrowsRoot(ctx, a, rootBase)) callMutRoot = true;
					if (!merge(checkExprForInlineFieldClone(ctx, a, name, rootBase, srcFieldName, isSafeStrRt))) return {safe: false, used: used};
				}
				if (used && callMutRoot) return {safe: false, used: used};
			case ECall(TCTMethod(recv, m), args):
				var safeStrMethod = switch (m) {
					case "encode_utf16" | "is_empty" | "len" | "find" | "rfind" | "starts_with" | "ends_with" | "chars" | "bytes" | "as_str" | "trim" | "contains": true;
					case _: false;
				};
				var recvRes = checkExprForInlineFieldClone(ctx, recv, name, rootBase, srcFieldName, safeStrMethod);
				if (!merge(recvRes)) return {safe: false, used: used};
				var callUsesAlias = recvRes.used;
				var callMutRoot = exprMutablyBorrowsRoot(ctx, recv, rootBase);
				for (a in args) {
					if (exprMutablyBorrowsRoot(ctx, a, rootBase)) callMutRoot = true;
					var ar = checkExprForInlineFieldClone(ctx, a, name, rootBase, srcFieldName, false);
					if (!merge(ar)) return {safe: false, used: used};
					if (ar.used) callUsesAlias = true;
				}
				if (callUsesAlias && callMutRoot) return {safe: false, used: used};
			case ECall(TCTStaticMethod(_, _) | TCTFreeFunc(_, _) | TCTNew(_, _), args):
				var callUsesAlias = false;
				var callMutRoot = false;
				for (a in args) {
					if (exprMutablyBorrowsRoot(ctx, a, rootBase)) callMutRoot = true;
					var ar = checkExprForInlineFieldClone(ctx, a, name, rootBase, srcFieldName, false);
					if (!merge(ar)) return {safe: false, used: used};
					if (ar.used) callUsesAlias = true;
				}
				if (callUsesAlias && callMutRoot) return {safe: false, used: used};
			case ECall(TCTClosure(callee), args):
				var cr = checkExprForInlineFieldClone(ctx, callee, name, rootBase, srcFieldName, false);
				if (!merge(cr)) return {safe: false, used: used};
				var callUsesAlias = cr.used;
				var callMutRoot = exprMutablyBorrowsRoot(ctx, callee, rootBase);
				for (a in args) {
					if (exprMutablyBorrowsRoot(ctx, a, rootBase)) callMutRoot = true;
					var ar = checkExprForInlineFieldClone(ctx, a, name, rootBase, srcFieldName, false);
					if (!merge(ar)) return {safe: false, used: used};
					if (ar.used) callUsesAlias = true;
				}
				if (callUsesAlias && callMutRoot) return {safe: false, used: used};
			case ERecordLit(_, fields):
				for (f in fields) if (!merge(checkExprForInlineFieldClone(ctx, f.value, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case EBinary(op, l, r):
				var isCmp = op == TBEq || op == TBNotEq;
				if (!merge(checkExprForInlineFieldClone(ctx, l, name, rootBase, srcFieldName, isCmp))) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(ctx, r, name, rootBase, srcFieldName, isCmp))) return {safe: false, used: used};
			case EUnary(_, inner) | ECast(inner, _, _):
				if (!merge(checkExprForInlineFieldClone(ctx, inner, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case EIndex(arr, idx):
				if (!merge(checkExprForInlineFieldClone(ctx, arr, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(ctx, idx, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case EArrayLit(items) | ETupleLit(items):
				for (it in items) if (!merge(checkExprForInlineFieldClone(ctx, it, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case ECond(c, t, e):
				if (!merge(checkExprForInlineFieldClone(ctx, c, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(ctx, t, name, rootBase, srcFieldName, underRef))) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(ctx, e, name, rootBase, srcFieldName, underRef))) return {safe: false, used: used};
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) if (!merge(checkExprForInlineFieldClone(ctx, f.value, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				if (spread != null && !merge(checkExprForInlineFieldClone(ctx, spread, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case EExt(REMatchArm(subj, arms)):
				if (!merge(checkExprForInlineFieldClone(ctx, subj, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				for (a in arms) {
					if (a.guard != null && !merge(checkExprForInlineFieldClone(ctx, a.guard, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
					if (!merge(checkExprForInlineFieldClone(ctx, a.value, name, rootBase, srcFieldName, underRef))) return {safe: false, used: used};
				}
			case EExt(REVecMacro(items)) | EExt(RESliceLit(items)) | EExt(REFormatMacro(_, items)):
				for (it in items) if (!merge(checkExprForInlineFieldClone(ctx, it, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case EExt(REBoxNew(inner)) | EExt(REDeref(inner)) | EExt(REVecWithCapacity(inner)) | EExt(RETryOp(inner)) | EExt(RERcRefCellNew(inner)):
				if (!merge(checkExprForInlineFieldClone(ctx, inner, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
			case EExt(REBorrowCall(recv, isMut)):
				if (isMut && isDirectFieldMatch(recv, rootBase, srcFieldName)) return {safe: false, used: used};
				if (isMut && fieldChainRootIdent(recv) == name) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(ctx, recv, name, rootBase, srcFieldName, !isMut))) return {safe: false, used: used};
			case EExt(REIfExpr(c, t, e)):
				if (!merge(checkExprForInlineFieldClone(ctx, c, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(ctx, t, name, rootBase, srcFieldName, underRef))) return {safe: false, used: used};
				if (!merge(checkExprForInlineFieldClone(ctx, e, name, rootBase, srcFieldName, underRef))) return {safe: false, used: used};
			case EExt(REBlockUnit(stmts)):
				for (s in stmts) if (!merge(checkStmtForInlineFieldClone(ctx, s, name, rootBase, srcFieldName))) return {safe: false, used: used};
			case EExt(REStructEnumMatch(subj, arms)):
				if (!merge(checkExprForInlineFieldClone(ctx, subj, name, rootBase, srcFieldName, false))) return {safe: false, used: used};
				for (a in arms) if (!merge(checkExprForInlineFieldClone(ctx, a.value, name, rootBase, srcFieldName, underRef))) return {safe: false, used: used};
			case EBlockExpr(stmts, tail):
				for (s in stmts) if (!merge(checkStmtForInlineFieldClone(ctx, s, name, rootBase, srcFieldName))) return {safe: false, used: used};
				if (tail != null && !merge(checkExprForInlineFieldClone(ctx, tail, name, rootBase, srcFieldName, underRef))) return {safe: false, used: used};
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

	static function isLocalStringFieldAliasSafe(ctx:RustPrintContext, name:String, rootBase:String, stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, startIdx:Int):Bool {
		var lastUseIdx = -1;
		for (j in startIdx...stmts.length) {
			if (stmtMayMentionIdent(stmts[j], name)) lastUseIdx = j;
		}
		if (lastUseIdx < 0) return false;
		var sawUse = false;
		for (j in startIdx...(lastUseIdx + 1)) {
			var res = checkStmtForLocalStrAlias(ctx, stmts[j], name, rootBase);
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

	public static function exprMayMentionIdent(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, id:String):Bool {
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

	static function checkStmtForLocalStrAlias(ctx:RustPrintContext, stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String, rootBase:String):{safe:Bool, used:Bool} {
		var used = false;
		inline function merge(r:{safe:Bool, used:Bool}):Bool {
			if (!r.safe) return false;
			if (r.used) used = true;
			return true;
		}
		switch (stmt) {
			case SLocal(n, _, _, init, _):
				if (n == name || n == rootBase) return {safe: false, used: used};
				if (init != null && !merge(checkExprForLocalStrAlias(ctx, init, name, rootBase, false))) return {safe: false, used: used};
			case SAssign(lhs, _, rhs, _):
				if (fieldChainRootIdent(lhs) == rootBase || fieldChainRootIdent(lhs) == name) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(ctx, lhs, name, rootBase, false))) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(ctx, rhs, name, rootBase, false))) return {safe: false, used: used};
			case SReturn(e, _):
				if (e != null && !merge(checkExprForLocalStrAlias(ctx, e, name, rootBase, false))) return {safe: false, used: used};
			case SExpr(e, _):
				if (!merge(checkExprForLocalStrAlias(ctx, e, name, rootBase, false))) return {safe: false, used: used};
			case SIf(cond, thenB, elseB, _):
				if (!merge(checkExprForLocalStrAlias(ctx, cond, name, rootBase, false))) return {safe: false, used: used};
				for (s in thenB) if (!merge(checkStmtForLocalStrAlias(ctx, s, name, rootBase))) return {safe: false, used: used};
				if (elseB != null) for (s in elseB) if (!merge(checkStmtForLocalStrAlias(ctx, s, name, rootBase))) return {safe: false, used: used};
			case SWhile(cond, body, _):
				if (!merge(checkExprForLocalStrAlias(ctx, cond, name, rootBase, false))) return {safe: false, used: used};
				for (s in body) if (!merge(checkStmtForLocalStrAlias(ctx, s, name, rootBase))) return {safe: false, used: used};
			case SForRange(_, start, end, _, body, _):
				if (!merge(checkExprForLocalStrAlias(ctx, start, name, rootBase, false))) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(ctx, end, name, rootBase, false))) return {safe: false, used: used};
				for (s in body) if (!merge(checkStmtForLocalStrAlias(ctx, s, name, rootBase))) return {safe: false, used: used};
			case SForIter(_, iter, body, _):
				if (!merge(checkExprForLocalStrAlias(ctx, iter, name, rootBase, false))) return {safe: false, used: used};
				for (s in body) if (!merge(checkStmtForLocalStrAlias(ctx, s, name, rootBase))) return {safe: false, used: used};
			case SSwitch(subj, arms, def, _):
				if (!merge(checkExprForLocalStrAlias(ctx, subj, name, rootBase, false))) return {safe: false, used: used};
				for (a in arms) {
					if (a.guard != null && !merge(checkExprForLocalStrAlias(ctx, a.guard, name, rootBase, false))) return {safe: false, used: used};
					for (s in a.body) if (!merge(checkStmtForLocalStrAlias(ctx, s, name, rootBase))) return {safe: false, used: used};
				}
				if (def != null) for (s in def) if (!merge(checkStmtForLocalStrAlias(ctx, s, name, rootBase))) return {safe: false, used: used};
			case SBreak(_) | SContinue(_):
			case SBlock(body, _):
				for (s in body) if (!merge(checkStmtForLocalStrAlias(ctx, s, name, rootBase))) return {safe: false, used: used};
			case SExt(RSLetElse(pat, init, elseBody)):
				var binds:Array<String> = [];
				RustPrinterExpr.collectPatternBindings(pat, binds);
				for (bn in binds) if (bn == name || bn == rootBase) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(ctx, init, name, rootBase, false))) return {safe: false, used: used};
				for (s in elseBody) if (!merge(checkStmtForLocalStrAlias(ctx, s, name, rootBase))) return {safe: false, used: used};
			case SExt(RSMatchArmBlock(pat, guard, body)):
				var binds:Array<String> = [];
				RustPrinterExpr.collectPatternBindings(pat, binds);
				for (bn in binds) if (bn == name || bn == rootBase) return {safe: false, used: used};
				if (guard != null && !merge(checkExprForLocalStrAlias(ctx, guard, name, rootBase, false))) return {safe: false, used: used};
				for (s in body) if (!merge(checkStmtForLocalStrAlias(ctx, s, name, rootBase))) return {safe: false, used: used};
			case SExt(RSMutAssign(target, value)):
				if (fieldChainRootIdent(target) == rootBase || fieldChainRootIdent(target) == name) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(ctx, target, name, rootBase, false))) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(ctx, value, name, rootBase, false))) return {safe: false, used: used};
			case SExt(RSLoop(body)):
				for (s in body) if (!merge(checkStmtForLocalStrAlias(ctx, s, name, rootBase))) return {safe: false, used: used};
			case SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)):
				if (!merge(checkExprForLocalStrAlias(ctx, e, name, rootBase, false))) return {safe: false, used: used};
			case _:
				return {safe: false, used: used};
		}
		return {safe: true, used: used};
	}

	static function checkExprForLocalStrAlias(ctx:RustPrintContext, expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String, rootBase:String, underRef:Bool):{safe:Bool, used:Bool} {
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
				if (!merge(checkExprForLocalStrAlias(ctx, recv, name, rootBase, false))) return {safe: false, used: used};
			case EExt(RERef(isMut, inner)):
				if (isMut && fieldChainRootIdent(inner) == rootBase && !ctx.borrowedImmutParams.exists(rootBase)) return {safe: false, used: used};
				if (isMut && fieldChainRootIdent(inner) == name) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(ctx, inner, name, rootBase, !isMut))) return {safe: false, used: used};
			case EExt(REClone(inner)):
				if (underRef) {
					if (!merge(checkExprForLocalStrAlias(ctx, inner, name, rootBase, true))) return {safe: false, used: used};
				} else {
					switch (inner.kind) {
						case EIdent(id) if (id == name): return {safe: false, used: true};
						case _: if (!merge(checkExprForLocalStrAlias(ctx, inner, name, rootBase, false))) return {safe: false, used: used};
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
					if (!merge(checkExprForLocalStrAlias(ctx, a, name, rootBase, isSafeStrRt))) return {safe: false, used: used};
				}
			case ECall(TCTMethod(recv, m), args):
				var safeReadOnlyOnRoot = switch (m) {
					case "clone" | "len" | "is_empty" | "as_str" | "encode_utf16" | "is_finite" | "is_nan" | "is_some" | "is_none"
						| "to_string" | "find" | "rfind" | "starts_with" | "ends_with" | "chars" | "bytes" | "trim" | "contains"
						| "floor" | "ceil" | "round" | "abs" | "get" | "first" | "last" | "count": true;
					case _: false;
				};
				if (fieldChainRootIdent(recv) == rootBase && !safeReadOnlyOnRoot && !ctx.borrowedImmutParams.exists(rootBase)) return {safe: false, used: used};
				var safeStrMethod = switch (m) {
					case "encode_utf16" | "is_empty" | "len" | "find" | "rfind" | "starts_with" | "ends_with" | "chars" | "bytes" | "as_str" | "trim" | "contains": true;
					case _: false;
				};
				if (!merge(checkExprForLocalStrAlias(ctx, recv, name, rootBase, safeStrMethod))) return {safe: false, used: used};
				for (a in args) if (!merge(checkExprForLocalStrAlias(ctx, a, name, rootBase, false))) return {safe: false, used: used};
			case ECall(TCTStaticMethod(_, _) | TCTFreeFunc(_, _) | TCTNew(_, _), args):
				for (a in args) if (!merge(checkExprForLocalStrAlias(ctx, a, name, rootBase, false))) return {safe: false, used: used};
			case ECall(TCTClosure(fn), args):
				if (!merge(checkExprForLocalStrAlias(ctx, fn, name, rootBase, false))) return {safe: false, used: used};
				for (a in args) if (!merge(checkExprForLocalStrAlias(ctx, a, name, rootBase, false))) return {safe: false, used: used};
			case EBinary(op, l, r):
				var isCmp = op == TBEq || op == TBNotEq;
				if (!merge(checkExprForLocalStrAlias(ctx, l, name, rootBase, isCmp))) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(ctx, r, name, rootBase, isCmp))) return {safe: false, used: used};
			case EUnary(_, inner) | ECast(inner, _, _):
				if (!merge(checkExprForLocalStrAlias(ctx, inner, name, rootBase, false))) return {safe: false, used: used};
			case EIndex(arr, idx):
				if (!merge(checkExprForLocalStrAlias(ctx, arr, name, rootBase, false))) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(ctx, idx, name, rootBase, false))) return {safe: false, used: used};
			case EArrayLit(items) | ETupleLit(items):
				for (it in items) if (!merge(checkExprForLocalStrAlias(ctx, it, name, rootBase, false))) return {safe: false, used: used};
			case ECond(c, t, e):
				if (!merge(checkExprForLocalStrAlias(ctx, c, name, rootBase, false))) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(ctx, t, name, rootBase, underRef))) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(ctx, e, name, rootBase, underRef))) return {safe: false, used: used};
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) if (!merge(checkExprForLocalStrAlias(ctx, f.value, name, rootBase, false))) return {safe: false, used: used};
				if (spread != null && !merge(checkExprForLocalStrAlias(ctx, spread, name, rootBase, false))) return {safe: false, used: used};
			case EExt(REMatchArm(subj, arms)):
				if (!merge(checkExprForLocalStrAlias(ctx, subj, name, rootBase, false))) return {safe: false, used: used};
				for (a in arms) {
					if (a.guard != null && !merge(checkExprForLocalStrAlias(ctx, a.guard, name, rootBase, false))) return {safe: false, used: used};
					if (!merge(checkExprForLocalStrAlias(ctx, a.value, name, rootBase, underRef))) return {safe: false, used: used};
				}
			case EExt(REVecMacro(items)) | EExt(RESliceLit(items)) | EExt(REFormatMacro(_, items)):
				for (it in items) if (!merge(checkExprForLocalStrAlias(ctx, it, name, rootBase, false))) return {safe: false, used: used};
			case EExt(REBoxNew(inner)) | EExt(REDeref(inner)) | EExt(REVecWithCapacity(inner)) | EExt(RETryOp(inner)) | EExt(RERcRefCellNew(inner)):
				if (!merge(checkExprForLocalStrAlias(ctx, inner, name, rootBase, false))) return {safe: false, used: used};
			case EExt(REBorrowCall(recv, isMut)):
				if (isMut && fieldChainRootIdent(recv) == rootBase && !ctx.borrowedImmutParams.exists(rootBase)) return {safe: false, used: used};
				if (isMut && fieldChainRootIdent(recv) == name) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(ctx, recv, name, rootBase, !isMut))) return {safe: false, used: used};
			case EExt(REIfExpr(c, t, e)):
				if (!merge(checkExprForLocalStrAlias(ctx, c, name, rootBase, false))) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(ctx, t, name, rootBase, underRef))) return {safe: false, used: used};
				if (!merge(checkExprForLocalStrAlias(ctx, e, name, rootBase, underRef))) return {safe: false, used: used};
			case EExt(REBlockUnit(stmts)):
				for (s in stmts) if (!merge(checkStmtForLocalStrAlias(ctx, s, name, rootBase))) return {safe: false, used: used};
			case EExt(REMoveClosure(_, _, body)) | EExt(REBorrowClosure(_, _, body)):
				for (s in body) if (!merge(checkStmtForLocalStrAlias(ctx, s, name, rootBase))) return {safe: false, used: used};
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(be): if (!merge(checkExprForLocalStrAlias(ctx, be, name, rootBase, false))) return {safe: false, used: used};
					case TLBBlock(bs): for (s in bs) if (!merge(checkStmtForLocalStrAlias(ctx, s, name, rootBase))) return {safe: false, used: used};
				}
			case EExt(REStructEnumMatch(subj, arms)):
				if (!merge(checkExprForLocalStrAlias(ctx, subj, name, rootBase, false))) return {safe: false, used: used};
				for (a in arms) {
					if (!merge(checkExprForLocalStrAlias(ctx, a.value, name, rootBase, underRef))) return {safe: false, used: used};
				}
			case EBlockExpr(stmts, tail):
				for (s in stmts) if (!merge(checkStmtForLocalStrAlias(ctx, s, name, rootBase))) return {safe: false, used: used};
				if (tail != null && !merge(checkExprForLocalStrAlias(ctx, tail, name, rootBase, underRef))) return {safe: false, used: used};
			case _:
				return {safe: false, used: used};
		}
		return {safe: true, used: used};
	}


	static function matchUtf16CountIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		return switch (e.kind) {
			case ECast(
				{kind: ECall(TCTMethod({kind: ECall(TCTMethod({kind: EIdent(id)}, "encode_utf16"), [])}, "count"), [])},
				_, _
			) if (id != "self"): id;
			case EExt(REPathCall(["crate", "boring_rt", "str_utf16_len"], [arg0])):
				var inner = arg0;
				while (true) {
					switch (inner.kind) {
						case EExt(RERef(false, x)) | EExt(REClone(x)) | EExt(REDeref(x)):
							inner = x;
						case _:
							break;
					}
				}
				switch (inner.kind) {
					case EIdent(id) if (id != "self"): id;
					case _: null;
				}
			case _: null;
		};
	}

	static function matchCharCodeAtIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<{name:String, idx:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> {
		return switch (e.kind) {
			case EExt(REPathCall(["crate", "boring_rt", "str_char_code_at"], [arg0, idx])):
				var inner = arg0;
				while (true) {
					switch (inner.kind) {
						case EExt(RERef(false, x)) | EExt(REClone(x)) | EExt(REDeref(x)):
							inner = x;
						case _:
							break;
					}
				}
				switch (inner.kind) {
					case EIdent(id) if (id != "self"): {name: id, idx: idx};
					case _: null;
				}
			case _: null;
		};
	}

	static function collectUtf16AstUsesExpr(
		e:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		counts:Map<String, Bool>,
		views:Map<String, Bool>
	):Void {
		if (e == null) return;
		var cid = matchUtf16CountIdent(e);
		if (cid != null) {
			counts.set(cid, true);
			return;
		}
		var cc = matchCharCodeAtIdent(e);
		if (cc != null) {
			views.set(cc.name, true);
			collectUtf16AstUsesExpr(cc.idx, counts, views);
			return;
		}
		switch (e.kind) {
			case ECall(t, args):
				switch (t) {
					case TCTMethod(r, _): collectUtf16AstUsesExpr(r, counts, views);
					case TCTClosure(c): collectUtf16AstUsesExpr(c, counts, views);
					case _:
				}
				for (a in args) collectUtf16AstUsesExpr(a, counts, views);
			case EExt(REPathCall(_, args)):
				for (a in args) collectUtf16AstUsesExpr(a, counts, views);
			case EBinary(_, l, r):
				collectUtf16AstUsesExpr(l, counts, views);
				collectUtf16AstUsesExpr(r, counts, views);
			case EUnary(_, inner) | ECast(inner, _, _) | EExt(RERef(_, inner)) | EExt(REDeref(inner)) | EExt(REClone(inner)) | EExt(REBoxNew(inner)) | EExt(RETryOp(inner)):
				collectUtf16AstUsesExpr(inner, counts, views);
			case ECond(c, t, el) | EExt(REIfExpr(c, t, el)):
				collectUtf16AstUsesExpr(c, counts, views);
				collectUtf16AstUsesExpr(t, counts, views);
				collectUtf16AstUsesExpr(el, counts, views);
			case EIndex(a, i):
				collectUtf16AstUsesExpr(a, counts, views);
				collectUtf16AstUsesExpr(i, counts, views);
			case EField(r, _):
				collectUtf16AstUsesExpr(r, counts, views);
			case EBlockExpr(stmts, tail):
				collectUtf16AstUsesStmts(stmts, counts, views);
				collectUtf16AstUsesExpr(tail, counts, views);
			case EExt(REMatchArm(subj, arms)):
				collectUtf16AstUsesExpr(subj, counts, views);
				for (a in arms) {
					collectUtf16AstUsesExpr(a.guard, counts, views);
					collectUtf16AstUsesExpr(a.value, counts, views);
				}
			case _:
		}
	}

	static function collectUtf16AstUsesStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		counts:Map<String, Bool>,
		views:Map<String, Bool>
	):Void {
		for (s in stmts) {
			switch (s) {
				case SLocal(_, _, _, init, _): collectUtf16AstUsesExpr(init, counts, views);
				case SAssign(lhs, _, rhs, _):
					collectUtf16AstUsesExpr(lhs, counts, views);
					collectUtf16AstUsesExpr(rhs, counts, views);
				case SReturn(e, _): collectUtf16AstUsesExpr(e, counts, views);
				case SExpr(e, _): collectUtf16AstUsesExpr(e, counts, views);
				case SIf(c, t, el, _):
					collectUtf16AstUsesExpr(c, counts, views);
					collectUtf16AstUsesStmts(t, counts, views);
					if (el != null) collectUtf16AstUsesStmts(el, counts, views);
				case SWhile(c, b, _):
					collectUtf16AstUsesExpr(c, counts, views);
					collectUtf16AstUsesStmts(b, counts, views);
				case SDoWhile(b, c, _):
					collectUtf16AstUsesStmts(b, counts, views);
					collectUtf16AstUsesExpr(c, counts, views);
				case SForRange(_, st, en, _, b, _):
					collectUtf16AstUsesExpr(st, counts, views);
					collectUtf16AstUsesExpr(en, counts, views);
					collectUtf16AstUsesStmts(b, counts, views);
				case SForIter(_, it, b, _):
					collectUtf16AstUsesExpr(it, counts, views);
					collectUtf16AstUsesStmts(b, counts, views);
				case SSwitch(subj, arms, def, _):
					collectUtf16AstUsesExpr(subj, counts, views);
					for (a in arms) {
						collectUtf16AstUsesExpr(a.guard, counts, views);
						collectUtf16AstUsesStmts(a.body, counts, views);
					}
					if (def != null) collectUtf16AstUsesStmts(def, counts, views);
				case _:
			}
		}
	}

	static function stmtsShadowIdent(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, name:String):Bool {
		for (s in stmts) {
			switch (s) {
				case SLocal(n, _, _, _, _) if (n == name): return true;
				case SIf(_, t, el, _):
					if (stmtsShadowIdent(t, name)) return true;
					if (el != null && stmtsShadowIdent(el, name)) return true;
				case SWhile(_, b, _) | SDoWhile(b, _, _):
					if (stmtsShadowIdent(b, name)) return true;
				case SForRange(n, _, _, _, b, _) | SForIter(n, _, b, _):
					if (n == name || stmtsShadowIdent(b, name)) return true;
				case SSwitch(_, arms, def, _):
					for (a in arms) if (stmtsShadowIdent(a.body, name)) return true;
					if (def != null && stmtsShadowIdent(def, name)) return true;
				case _:
			}
		}
		return false;
	}

	static function rewriteUtf16ExprAst(
		e:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		views:Map<String, String>,
		lens:Map<String, String>
	):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		if (e == null) return null;
		var cid = matchUtf16CountIdent(e);
		if (cid != null) {
			if (views.exists(cid)) {
				return CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent(views.get(cid)), e.ty, e.span), "len"), []), e.ty, e.span);
			}
			if (lens.exists(cid)) {
				return CoreAst.mkExpr(EIdent(lens.get(cid)), e.ty, e.span);
			}
		}
		var cc = matchCharCodeAtIdent(e);
		if (cc != null && views.exists(cc.name)) {
			var rIdx = rewriteUtf16ExprAst(cc.idx, views, lens);
			return CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent(views.get(cc.name)), e.ty, e.span), "char_code_at"), [rIdx]), e.ty, e.span);
		}
		return switch (e.kind) {
			case EBinary(op, l, r):
				CoreAst.mkExpr(EBinary(op, rewriteUtf16ExprAst(l, views, lens), rewriteUtf16ExprAst(r, views, lens)), e.ty, e.span);
			case EUnary(op, inner):
				CoreAst.mkExpr(EUnary(op, rewriteUtf16ExprAst(inner, views, lens)), e.ty, e.span);
			case ECast(inner, toTy, mode):
				CoreAst.mkExpr(ECast(rewriteUtf16ExprAst(inner, views, lens), toTy, mode), e.ty, e.span);
			case ECall(t, args):
				var nt = switch (t) {
					case TCTMethod(r, mn): TCTMethod(rewriteUtf16ExprAst(r, views, lens), mn);
					case TCTClosure(c): TCTClosure(rewriteUtf16ExprAst(c, views, lens));
					case other: other;
				};
				CoreAst.mkExpr(ECall(nt, [for (a in args) rewriteUtf16ExprAst(a, views, lens)]), e.ty, e.span);
			case EExt(REPathCall(seg, args)):
				CoreAst.mkExpr(EExt(REPathCall(seg, [for (a in args) rewriteUtf16ExprAst(a, views, lens)])), e.ty, e.span);
			case EExt(REClone(inner)):
				CoreAst.mkExpr(EExt(REClone(rewriteUtf16ExprAst(inner, views, lens))), e.ty, e.span);
			case EExt(RERef(m, inner)):
				CoreAst.mkExpr(EExt(RERef(m, rewriteUtf16ExprAst(inner, views, lens))), e.ty, e.span);
			case EExt(REDeref(inner)):
				CoreAst.mkExpr(EExt(REDeref(rewriteUtf16ExprAst(inner, views, lens))), e.ty, e.span);
			case ECond(c, t, el):
				CoreAst.mkExpr(ECond(rewriteUtf16ExprAst(c, views, lens), rewriteUtf16ExprAst(t, views, lens), rewriteUtf16ExprAst(el, views, lens)), e.ty, e.span);
			case EExt(REIfExpr(c, t, el)):
				CoreAst.mkExpr(EExt(REIfExpr(rewriteUtf16ExprAst(c, views, lens), rewriteUtf16ExprAst(t, views, lens), rewriteUtf16ExprAst(el, views, lens))), e.ty, e.span);
			case _: e;
		};
	}

	static function rewriteUtf16StmtsAst(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		views:Map<String, String>,
		lens:Map<String, String>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) {
			out.push(switch (s) {
				case SLocal(n, ty, m, init, sp): SLocal(n, ty, m, rewriteUtf16ExprAst(init, views, lens), sp);
				case SAssign(lhs, op, rhs, sp): SAssign(rewriteUtf16ExprAst(lhs, views, lens), op, rewriteUtf16ExprAst(rhs, views, lens), sp);
				case SReturn(e, sp): SReturn(rewriteUtf16ExprAst(e, views, lens), sp);
				case SExpr(e, sp): SExpr(rewriteUtf16ExprAst(e, views, lens), sp);
				case SIf(c, t, el, sp): SIf(rewriteUtf16ExprAst(c, views, lens), rewriteUtf16StmtsAst(t, views, lens), el != null ? rewriteUtf16StmtsAst(el, views, lens) : null, sp);
				case SWhile(c, b, sp): SWhile(rewriteUtf16ExprAst(c, views, lens), rewriteUtf16StmtsAst(b, views, lens), sp);
				case SDoWhile(b, c, sp): SDoWhile(rewriteUtf16StmtsAst(b, views, lens), rewriteUtf16ExprAst(c, views, lens), sp);
				case SForRange(n, st, en, inc, b, sp): SForRange(n, rewriteUtf16ExprAst(st, views, lens), rewriteUtf16ExprAst(en, views, lens), inc, rewriteUtf16StmtsAst(b, views, lens), sp);
				case SForIter(n, it, b, sp): SForIter(n, rewriteUtf16ExprAst(it, views, lens), rewriteUtf16StmtsAst(b, views, lens), sp);
				case SSwitch(subj, arms, def, sp):
					SSwitch(
						rewriteUtf16ExprAst(subj, views, lens),
						[for (a in arms) {pattern: a.pattern, guard: rewriteUtf16ExprAst(a.guard, views, lens), body: rewriteUtf16StmtsAst(a.body, views, lens)}],
						def != null ? rewriteUtf16StmtsAst(def, views, lens) : null,
						sp
					);
				case other: other;
			});
		}
		return out;
	}

	static function printWhileWithUtf16AstHoists(
		ctx:RustPrintContext,
		w:SourceWriter,
		cond:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		origCondStr:String,
		condIsOptBool:Bool,
		hoistDecls:Array<String>,
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Void {
		var counts = new Map<String, Bool>();
		var views = new Map<String, Bool>();
		collectUtf16AstUsesExpr(cond, counts, views);
		collectUtf16AstUsesStmts(body, counts, views);
		var viewMap = new Map<String, String>();
		var lenMap = new Map<String, String>();
		var decls:Array<String> = [];
		for (id in counts.keys()) {
			if (stmtsShadowIdent(body, id) || stmtsMutateIdent(body, id) || RustPrinterExpr.exprMutatesIdent(cond, id, ctx.mutSelfMethods)) continue;
			if (views.exists(id)) {
				var v = "__utf16_" + id;
				viewMap.set(id, v);
				decls.push("let " + v + " = crate::boring_rt::Utf16View::new(&(" + id + "));");
			} else {
				var l = "__utf16_len_" + id;
				lenMap.set(id, l);
				decls.push("let " + l + ": i32 = " + id + ".encode_utf16().count() as i32;");
			}
		}
		for (id in views.keys()) {
			if (viewMap.exists(id)) continue;
			if (stmtsShadowIdent(body, id) || stmtsMutateIdent(body, id) || RustPrinterExpr.exprMutatesIdent(cond, id, ctx.mutSelfMethods)) continue;
			var v = "__utf16_" + id;
			viewMap.set(id, v);
			decls.push("let " + v + " = crate::boring_rt::Utf16View::new(&(" + id + "));");
		}
		if (decls.length == 0) {
			w.write(origCondStr == "true" ? "loop " : ("while " + origCondStr + " "));
			printBlock(ctx, w, body);
			w.newline();
			return;
		}
		var newCond = rewriteUtf16ExprAst(cond, viewMap, lenMap);
		var newBody = rewriteUtf16StmtsAst(body, viewMap, lenMap);
		var cStr = RustPrinterExpr.printRootExpr(ctx, newCond);
		if (condIsOptBool) cStr = cStr + ".unwrap_or(false)";
		if (hoistDecls.length > 0) cStr = "{ " + hoistDecls.join(" ") + " " + cStr + " }";
		w.writeln("{");
		w.indent();
		for (d in decls) w.writeln(d);
		w.write(cStr == "true" ? "loop " : ("while " + cStr + " "));
		printBlock(ctx, w, newBody);
		w.newline();
		w.dedent();
		w.writeln("}");
	}

	static function printForRangeWithUtf16AstHoists(
		ctx:RustPrintContext,
		w:SourceWriter,
		itemName:String,
		start:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		end:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		inclusive:Bool,
		origHdrExprs:String,
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Void {
		var counts = new Map<String, Bool>();
		var views = new Map<String, Bool>();
		collectUtf16AstUsesExpr(start, counts, views);
		collectUtf16AstUsesExpr(end, counts, views);
		collectUtf16AstUsesStmts(body, counts, views);
		var viewMap = new Map<String, String>();
		var lenMap = new Map<String, String>();
		var decls:Array<String> = [];
		for (id in views.keys()) {
			if (id == itemName || stmtsShadowIdent(body, id) || stmtsMutateIdent(body, id)) continue;
			var v = "__utf16_" + id;
			viewMap.set(id, v);
			decls.push("let " + v + " = crate::boring_rt::Utf16View::new(&(" + id + "));");
		}
		for (id in counts.keys()) {
			if (viewMap.exists(id) || id == itemName || stmtsShadowIdent(body, id) || stmtsMutateIdent(body, id)) continue;
			var l = "__utf16_len_" + id;
			lenMap.set(id, l);
			decls.push("let " + l + ": i32 = " + id + ".encode_utf16().count() as i32;");
		}
		if (decls.length == 0) {
			w.write("for " + itemName + " in " + origHdrExprs + " ");
			printBlock(ctx, w, body);
			w.newline();
			return;
		}
		var newStart = rewriteUtf16ExprAst(start, viewMap, lenMap);
		var newEnd = rewriteUtf16ExprAst(end, viewMap, lenMap);
		var newBody = rewriteUtf16StmtsAst(body, viewMap, lenMap);
		var dots = inclusive ? "..=" : "..";
		var sStr = RustPrinterExpr.printRootExpr(ctx, newStart);
		var eStr = RustPrinterExpr.printRootExpr(ctx, newEnd);
		switch (newStart.kind) { case EBlockExpr(_, _): sStr = "(" + sStr + ")"; case _: }
		switch (newEnd.kind) { case EBlockExpr(_, _): eStr = "(" + eStr + ")"; case _: }
		w.writeln("{");
		w.indent();
		for (d in decls) w.writeln(d);
		w.write("for " + itemName + " in " + sStr + dots + eStr + " ");
		printBlock(ctx, w, newBody);
		w.newline();
		w.dedent();
		w.writeln("}");
	}

	static function isDirectRootField(src:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (src.kind) {
			case EField({kind: EIdent(_)}, _): true;
			case _: false;
		};
	}

	static function canLazyInitFieldClone(ctx:RustPrintContext, 
		name:String,
		rootBase:String,
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		startIdx:Int
	):Bool {
		var sawBranchUse = false;
		for (j in startIdx...stmts.length) {
			var s = stmts[j];
			if (stmtMutatesOrRebindsRoot(ctx, s, rootBase)) return false;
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

	static function stmtMutatesOrRebindsRoot(ctx:RustPrintContext, stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, rootBase:String):Bool {
		return switch (stmt) {
			case SLocal(n, _, _, init, _):
				n == rootBase || (init != null && exprMutablyBorrowsRoot(ctx, init, rootBase));
			case SAssign(lhs, _, rhs, _):
				fieldChainRootIdent(lhs) == rootBase || exprMutablyBorrowsRoot(ctx, lhs, rootBase) || exprMutablyBorrowsRoot(ctx, rhs, rootBase);
			case SExt(RSMutAssign(target, value)):
				fieldChainRootIdent(target) == rootBase || exprMutablyBorrowsRoot(ctx, target, rootBase) || exprMutablyBorrowsRoot(ctx, value, rootBase);
			case SReturn(e, _): e != null && exprMutablyBorrowsRoot(ctx, e, rootBase);
			case SExpr(e, _): exprMutablyBorrowsRoot(ctx, e, rootBase);
			case SIf(c, t, e, _):
				if (exprMutablyBorrowsRoot(ctx, c, rootBase)) return true;
				for (s in t) if (stmtMutatesOrRebindsRoot(ctx, s, rootBase)) return true;
				if (e != null) for (s in e) if (stmtMutatesOrRebindsRoot(ctx, s, rootBase)) return true;
				false;
			case SWhile(c, b, _):
				if (exprMutablyBorrowsRoot(ctx, c, rootBase)) return true;
				for (s in b) if (stmtMutatesOrRebindsRoot(ctx, s, rootBase)) return true;
				false;
			case SForRange(_, st, en, _, b, _):
				if (exprMutablyBorrowsRoot(ctx, st, rootBase) || exprMutablyBorrowsRoot(ctx, en, rootBase)) return true;
				for (s in b) if (stmtMutatesOrRebindsRoot(ctx, s, rootBase)) return true;
				false;
			case SForIter(_, it, b, _):
				if (exprMutablyBorrowsRoot(ctx, it, rootBase)) return true;
				for (s in b) if (stmtMutatesOrRebindsRoot(ctx, s, rootBase)) return true;
				false;
			case SSwitch(subj, arms, def, _):
				if (exprMutablyBorrowsRoot(ctx, subj, rootBase)) return true;
				for (a in arms) {
					if (a.guard != null && exprMutablyBorrowsRoot(ctx, a.guard, rootBase)) return true;
					for (s in a.body) if (stmtMutatesOrRebindsRoot(ctx, s, rootBase)) return true;
				}
				if (def != null) for (s in def) if (stmtMutatesOrRebindsRoot(ctx, s, rootBase)) return true;
				false;
			case SBlock(b, _):
				for (s in b) if (stmtMutatesOrRebindsRoot(ctx, s, rootBase)) return true;
				false;
			case SExt(RSLetElse(pat, init, elseB)):
				var binds:Array<String> = [];
				RustPrinterExpr.collectPatternBindings(pat, binds);
				if (binds.indexOf(rootBase) >= 0) return true;
				if (exprMutablyBorrowsRoot(ctx, init, rootBase)) return true;
				for (s in elseB) if (stmtMutatesOrRebindsRoot(ctx, s, rootBase)) return true;
				false;
			case SExt(RSMatchArmBlock(pat, guard, b)):
				var binds:Array<String> = [];
				RustPrinterExpr.collectPatternBindings(pat, binds);
				if (binds.indexOf(rootBase) >= 0) return true;
				if (guard != null && exprMutablyBorrowsRoot(ctx, guard, rootBase)) return true;
				for (s in b) if (stmtMutatesOrRebindsRoot(ctx, s, rootBase)) return true;
				false;
			case SExt(RSLoop(b)):
				for (s in b) if (stmtMutatesOrRebindsRoot(ctx, s, rootBase)) return true;
				false;
			case SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)):
				exprMutablyBorrowsRoot(ctx, e, rootBase);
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

	static function printStmtsWithLazyInit(ctx:RustPrintContext, w:SourceWriter, stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, name:String, lazyInitLine:String, allowTail:Bool = true):Void {
		var savedBorrowed:RustPrintContext.ShadowedBorrowedParams = { immut: [], mut: [] };
		var idx = 0;
		while (idx < stmts.length) {
			var s = stmts[idx];
			if (!stmtMayMentionIdent(s, name)) {
				switch (s) {
					case SLocal(n, ty, mut, init, span) if (init != null):
						if (mut == TMLet && isOwnedStringType(ty)) {
							var aliasSrc = extractFieldCloneSource(init);
							if (aliasSrc != null && isLocalStringFieldAliasSafe(ctx, n, aliasSrc.rootBase, stmts, idx + 1)) {
								var effTy = TTyExt(RTRef(false, null, TTyScalar(TSString)));
								var effInit = CoreAst.mkExpr(ECall(TCTMethod(aliasSrc.src, "as_str"), []), effTy, init.span);
								printStmt(ctx, w, SLocal(n, effTy, mut, effInit, span));
								var sh = RustPrinterExpr.shadowBorrowedParams(ctx, [n]);
								for (x in sh.immut) savedBorrowed.immut.push(x); for (x in sh.mut) savedBorrowed.mut.push(x);
								idx = idx + 1;
								continue;
							}
						}
						printStmt(ctx, w, s);
						var sh = RustPrinterExpr.shadowBorrowedParams(ctx, [n]);
						for (x in sh.immut) savedBorrowed.immut.push(x); for (x in sh.mut) savedBorrowed.mut.push(x);
					case SExt(RSLetElse(pattern, _, _)):
						printStmt(ctx, w, s);
						var binds:Array<String> = [];
						RustPrinterExpr.collectPatternBindings(pattern, binds);
						var sh = RustPrinterExpr.shadowBorrowedParams(ctx, binds);
						for (x in sh.immut) savedBorrowed.immut.push(x); for (x in sh.mut) savedBorrowed.mut.push(x);
					case _:
						printStmt(ctx, w, s, allowTail && idx == stmts.length - 1);
				}
				idx = idx + 1;
				continue;
			}
			switch (s) {
				case SIf(cond, thenB, elseB, _):
					w.writeln("if " + RustPrinterExpr.printCondExpr(ctx, cond) + " {");
					w.indent();
					if (stmtsListMayMentionIdent(thenB, name)) {
						w.writeln(lazyInitLine);
					}
					printStmts(ctx, w, thenB);
					w.dedent();
					if (elseB != null) {
						w.writeln("} else {");
						w.indent();
						if (stmtsListMayMentionIdent(elseB, name)) {
							w.writeln(lazyInitLine);
						}
						printStmts(ctx, w, elseB);
						w.dedent();
					}
					w.writeln("}");
				case SSwitch(subj, arms, def, _):
					var switchSubjStr = RustPrinterExpr.coerceStringMatchSubject(subj, RustPrinterExpr.printCondExpr(ctx, subj), [for (a in arms) a.pattern]);
					w.writeln("match " + switchSubjStr + " {");
					w.indent();
					for (a in arms) {
						var binds:Array<String> = [];
						RustPrinterExpr.collectPatternBindings(a.pattern, binds);
						var optBinds:Array<String> = [];
						RustPrinterExpr.collectNarrowedOptionBindings(a.pattern, optBinds);
						var saved = RustPrinterExpr.shadowBorrowedParams(ctx, binds);
						var addedOpt = RustPrinterExpr.pushNarrowedOptions(ctx, optBinds);
						var patStr = RustPrinterExpr.printPattern(ctx, a.pattern);
						var guardStr = a.guard != null ? " if " + RustPrinterExpr.printCondExpr(ctx, a.guard) : "";
						w.writeln(patStr + guardStr + " => {");
						w.indent();
						if (stmtsListMayMentionIdent(a.body, name)) {
							w.writeln(lazyInitLine);
						}
						printStmts(ctx, w, a.body);
						w.dedent();
						w.writeln("}");
						RustPrinterExpr.popNarrowedOptions(ctx, addedOpt);
						RustPrinterExpr.restoreBorrowedParams(ctx, saved);
					}
					if (def != null) {
						w.writeln("_ => {");
						w.indent();
						if (stmtsListMayMentionIdent(def, name)) {
							w.writeln(lazyInitLine);
						}
						printStmts(ctx, w, def);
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
					printStmt(ctx, w, s, allowTail && idx == stmts.length - 1);
			}
			idx = idx + 1;
		}
		RustPrinterExpr.restoreBorrowedParams(ctx, savedBorrowed);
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

	static function collectUnreservedVecsPushedEveryIter(ctx:RustPrintContext, 
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		loopIdx:Int,
		endExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<String> {
		var result:Array<String> = [];
		for (j in 0...loopIdx) {
			switch (stmts[j]) {
				case SLocal(name, ty, TMVar, init, _) if (init != null && vecElementType(ty) != null && isEmptyVecInitExpr(ctx, init)):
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

	static function tryPrintReservedForIterBlock(ctx:RustPrintContext, 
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
				case SLocal(name, ty, TMVar, init, _) if (init != null && vecElementType(ty) != null && isEmptyVecInitExpr(ctx, init)):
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
			printStmt(ctx, w, p);
		}
		for (t in targets) {
			w.writeln(t + ".reserve(" + sliceName + ".len());");
		}
		printStmt(ctx, w, loopStmt);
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

	static function tryPrintLazyFilteredVecPushLoop(ctx:RustPrintContext, 
		w:SourceWriter,
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		loopIdx:Int,
		itemName:String,
		endExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Bool {
		if (loopIdx <= 0 || body.length != 1) return false;
		var prevEmptyVec = switch (stmts[loopIdx - 1]) {
			case SLocal(vName, vTy, TMVar, init, _) if (init != null && vecElementType(vTy) != null && isEmptyVecInitExpr(ctx, init)): vName;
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
				var endStr = RustPrinterExpr.printRootExpr(ctx, endExpr);
				var lenName = "__brbr_len_" + itemName;
				var condStr = RustPrinterExpr.printCondExpr(ctx, cond);
				var argStr = RustPrinterExpr.printRootExpr(ctx, pushArg);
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

	static function isEmptyVecInitExpr(ctx:RustPrintContext, e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		switch (e.kind) {
			case EArrayLit(items): if (items.length == 0) return true;
			case EExt(REPathCall(segs, args)) if (args.length == 0 && segs.length >= 2 && segs[segs.length - 1] == "new" && StringTools.startsWith(segs[0], "Vec")): return true;
			case ECall(TCTStaticMethod(cls, "new"), args) if (args.length == 0 && StringTools.startsWith(cls, "Vec")): return true;
			case _:
		}
		var s = StringTools.trim(RustPrinterExpr.printRootExpr(ctx, e));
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

	public static function stmtsMutateIdent(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, name:String, ?mutSelfMap:Map<String, Bool>):Bool {
		for (s in stmts) {
			if (stmtMutatesIdent(s, name, mutSelfMap)) return true;
		}
		return false;
	}

	public static function stmtMutatesIdent(stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String, ?mutSelfMap:Map<String, Bool>):Bool {
		return switch (stmt) {
			case SAssign(t, _, v, _):
				RustPrinterExpr.isRootIdent(t, name) || RustPrinterExpr.exprMutatesIdent(v, name, mutSelfMap);
			case SExt(RSMutAssign(t, v)):
				RustPrinterExpr.isRootIdent(t, name) || RustPrinterExpr.exprMutatesIdent(v, name, mutSelfMap);
			case SExpr(e, _): RustPrinterExpr.exprMutatesIdent(e, name, mutSelfMap);
			case SLocal(_, _, _, init, _): init != null && RustPrinterExpr.exprMutatesIdent(init, name, mutSelfMap);
			case SReturn(v, _): v != null && RustPrinterExpr.exprMutatesIdent(v, name, mutSelfMap);
			case SIf(c, tb, eb, _):
				RustPrinterExpr.exprMutatesIdent(c, name, mutSelfMap) || stmtsMutateIdent(tb, name, mutSelfMap) || (eb != null && stmtsMutateIdent(eb, name, mutSelfMap));
			case SWhile(c, b, _): RustPrinterExpr.exprMutatesIdent(c, name, mutSelfMap) || stmtsMutateIdent(b, name, mutSelfMap);
			case SDoWhile(b, c, _): stmtsMutateIdent(b, name, mutSelfMap) || RustPrinterExpr.exprMutatesIdent(c, name, mutSelfMap);
			case SForIter(_, iter, b, _): RustPrinterExpr.exprMutatesIdent(iter, name, mutSelfMap) || stmtsMutateIdent(b, name, mutSelfMap);
			case SForRange(_, st, en, _, b, _):
				RustPrinterExpr.exprMutatesIdent(st, name, mutSelfMap) || RustPrinterExpr.exprMutatesIdent(en, name, mutSelfMap) || stmtsMutateIdent(b, name, mutSelfMap);
			case SBlock(b, _): stmtsMutateIdent(b, name, mutSelfMap);
			case SSwitch(subj, arms, def, _):
				if (RustPrinterExpr.exprMutatesIdent(subj, name, mutSelfMap)) return true;
				for (a in arms) {
					if (a.guard != null && RustPrinterExpr.exprMutatesIdent(a.guard, name, mutSelfMap)) return true;
					if (stmtsMutateIdent(a.body, name, mutSelfMap)) return true;
				}
				def != null && stmtsMutateIdent(def, name, mutSelfMap);
			case SExt(RSLetElse(_, init, eb)): RustPrinterExpr.exprMutatesIdent(init, name, mutSelfMap) || stmtsMutateIdent(eb, name, mutSelfMap);
			case SExt(RSLoop(b)): stmtsMutateIdent(b, name, mutSelfMap);
			case SExt(RSMatchArmBlock(_, g, b)): (g != null && RustPrinterExpr.exprMutatesIdent(g, name, mutSelfMap)) || stmtsMutateIdent(b, name, mutSelfMap);
			case SExt(RSExprTail(e)): RustPrinterExpr.exprMutatesIdent(e, name, mutSelfMap);
			case SExt(RSThrowPanic(val)): RustPrinterExpr.exprMutatesIdent(val, name, mutSelfMap);
			case SExt(RSTryCatchPanic(tryBody, errName, _, catchBody)):
				stmtsMutateIdent(tryBody, name, mutSelfMap) || (errName != name && stmtsMutateIdent(catchBody, name, mutSelfMap));
			case SExt(RSTryCatchMultiPanic(tryBody, catches)):
				if (stmtsMutateIdent(tryBody, name, mutSelfMap)) return true;
				for (c in catches) {
					if (c.errName != name && stmtsMutateIdent(c.body, name, mutSelfMap)) return true;
				}
				false;
			case SExt(RSRecFn(fnName, params, _, body)):
				var shadowed = fnName == name;
				if (!shadowed) {
					for (p in params) {
						if (p.name == name) {
							shadowed = true;
							break;
						}
					}
				}
				!shadowed && stmtsMutateIdent(body, name, mutSelfMap);
			case _: false;
		};
	}
}
