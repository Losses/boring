package brbr.targets.dart.ast;

import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.dart.ast.DartExt;

class DartPrinterStmt {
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
				var declPrefix = switch (mutability) {
					case TMConst:
						ty != null ? "const " + DartPrinterType.printType(ty) + " " : "const ";
					case TMLet | TMFinal:
						ty != null ? "final " + DartPrinterType.printType(ty) + " " : "final ";
					case TMVar:
						ty != null ? DartPrinterType.printType(ty) + " " : "var ";
				};
				if (init != null) {
					var initText = DartPrinterExpr.printExpr(init);
					var isIntLit = switch (init.kind) {
						case ELit(TLInt(_, _)): true;
						case EUnary(TUNeg | TUPlus, operand):
							switch (operand.kind) {
								case ELit(TLInt(_, _)): true;
								case _: false;
							}
						case _: false;
					};
					if (ty != null && DartPrinterType.printType(ty) == "fixnum.Int64" && (isIntLit || StringTools.startsWith(initText, "IntOps.from("))) {
						initText = "fixnum.Int64(" + initText + ")";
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
				w.writeln(DartPrinterExpr.printExpr(target) + " " + opStr + " " + valText + ";");
			case SExpr(expr, _):
				w.writeln(DartPrinterExpr.printExpr(expr) + ";");
			case SIf(cond, thenBranch, elseBranch, _):
				w.writeln("if (" + DartPrinterExpr.printExpr(cond) + ") {");
				w.indent();
				printStmts(w, thenBranch);
				w.dedent();
				if (elseBranch != null && elseBranch.length > 0) {
					w.writeln("} else {");
					w.indent();
					printStmts(w, elseBranch);
					w.dedent();
				}
				w.writeln("}");
			case SWhile(cond, body, _):
				w.writeln("while (" + DartPrinterExpr.printExpr(cond) + ") {");
				w.indent();
				printStmts(w, body);
				w.dedent();
				w.writeln("}");
			case SDoWhile(body, cond, _):
				w.writeln("do {");
				w.indent();
				printStmts(w, body);
				w.dedent();
				w.writeln("} while (" + DartPrinterExpr.printExpr(cond) + ");");
			case SForIter(itemName, iter, body, _):
				w.writeln("for (final " + itemName + " in " + DartPrinterExpr.printExpr(iter) + ") {");
				w.indent();
				printStmts(w, body);
				w.dedent();
				w.writeln("}");
			case SForRange(itemName, start, end, inclusive, body, _):
				var loopName = itemName == "_" ? "__for_idx" : itemName;
				var cmp = inclusive ? " <= " : " < ";
				var header = "for (var "
					+ loopName
					+ " = "
					+ DartPrinterExpr.printExpr(start)
					+ "; "
					+ loopName
					+ cmp
					+ DartPrinterExpr.printExpr(end)
					+ "; "
					+ loopName
					+ "++) {";
				w.writeln(header);
				w.indent();
				printStmts(w, body);
				w.dedent();
				w.writeln("}");
			case SSwitch(subject, arms, defaultArm, _):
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
				w.writeln("break;");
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
}
