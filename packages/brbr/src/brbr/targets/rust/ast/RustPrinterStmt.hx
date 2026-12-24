package brbr.targets.rust.ast;

import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

class RustPrinterStmt {
	public static function printStmts(w:SourceWriter, stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Void {
		for (stmt in stmts) {
			printStmt(w, stmt);
		}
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
				var tyStr = effectiveTy == null ? "" : ": " + RustPrinterType.printType(effectiveTy);
				var initStr = init == null ? "" : " = " + RustPrinterExpr.printRootExpr(init);
				w.writeln(kw + name + tyStr + initStr + ";");

			case SAssign(target, op, value, _span):
				var opStr = op == null ? "=" : RustPrinterExpr.printBinOp(op) + "=";
				var valStr = RustPrinterExpr.printRootExpr(value);
				if (op == TBAdd && target.ty != null && switch (target.ty) { case TTyScalar(TSString): true; case _: false; }) {
					var alreadyRef = switch (value.kind) { case EExt(RERef(_, _)): true; case _: false; };
					if (!alreadyRef) {
						valStr = "&(" + valStr + ")";
					}
				}
				w.writeln(RustPrinterExpr.printLValueExpr(target) + " " + opStr + " " + valStr + ";");

			case SExpr(expr, _span):
				w.writeln(RustPrinterExpr.printRootExpr(expr) + ";");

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
				w.write("for " + itemName + " in " + RustPrinterExpr.printRootExpr(start) + dots + RustPrinterExpr.printRootExpr(end) + " ");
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

	static function extractOptionCheckIdent(cond:TExpr<RustStmtExt, RustExprExt, RustTyExt>, methodName:String):Null<String> {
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
}
