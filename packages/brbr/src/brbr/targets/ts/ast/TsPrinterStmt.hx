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
					var initText = init != null ? " = " + TsPrinterExpr.printExpr(init, writer) : "";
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
						var readLhs = bareTarget != target
							? target
							: CoreAst.mkExpr(EExt(TENonNullAssert(target)), target.ty, sp);
						var expandedRhs = CoreAst.mkExpr(EBinary(op, readLhs, value), value.ty, sp);
						writer.writeln(
							TsPrinterExpr.printExpr(bareTarget, writer)
							+ " = "
							+ TsPrinterExpr.printExpr(expandedRhs, writer) + ";"
						);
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
				writer.writeln(TsPrinterExpr.printExprStmtStart(expr, writer) + ";");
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
				writer.writeln("for (const " + itemName + " of " + TsPrinterExpr.printExpr(iter, writer) + ") {");
				writer.indent();
				printStmts(body, writer);
				writer.dedent();
				writer.writeln("}");
			case SForRange(itemName, start, end, inclusive, body, _):
				var cmp = inclusive ? "<=" : "<";
				writer.writeln(
					"for (let " + itemName + " = " + TsPrinterExpr.printExpr(start, writer)
					+ "; " + itemName + " " + cmp + " " + TsPrinterExpr.printExpr(end, writer)
					+ "; " + itemName + "++) {"
				);
				writer.indent();
				printStmts(body, writer);
				writer.dedent();
				writer.writeln("}");
			case SSwitch(subject, arms, defaultArm, _):
				writer.writeln("switch (" + TsPrinterExpr.printExpr(subject, writer) + ") {");
				writer.indent();
				var i = 0;
				while (i < arms.length) {
					var arm = arms[i];
					writer.writeln("case " + printPatternLabel(arm.pattern, writer) + ": {");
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
			case STryCatch(tryBody, errName, _, catchBody, finallyBody, _):
				writer.writeln("try {");
				writer.indent();
				printStmts(tryBody, writer);
				writer.dedent();
				writer.writeln("} catch (" + errName + ") {");
				writer.indent();
				printStmts(catchBody, writer);
				writer.dedent();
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
				writer.writeln("for (const " + itemName + " of " + TsPrinterExpr.printExpr(iter, writer) + ") {");
				writer.indent();
				printStmts(body, writer);
				writer.dedent();
				writer.writeln("}");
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
					case EIndex(_, _): inner;
					case _: expr;
				}
			case EExt(TENullishCoalesce(inner, {kind: ELit(TLNull)})):
				switch (inner.kind) {
					case EIndex(_, _): inner;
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
		seen:Map<String, Bool>
	):Void {
		var collides = false;
		if (seen.keys().hasNext()) {
			var i = 0;
			while (i < stmts.length) {
				switch (stmts[i]) {
					case SLocal(name, _, _, _, _):
						if (seen.exists(name)) {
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
			var innerSeen:Map<String, Bool> = new Map();
			for (k in seen.keys()) innerSeen.set(k, true);
			recordDirectLocals(stmts, innerSeen);
			printStmts(stmts, writer);
			if (tail != null) {
				switch (tail.kind) {
					case EBlockExpr(innerStmts, innerTail):
						printReturnBlockBody(innerStmts, innerTail, writer, innerSeen);
					case _:
						writer.writeln("return " + TsPrinterExpr.printExpr(tail, writer) + ";");
				}
			}
			writer.dedent();
			writer.writeln("}");
			return;
		}
		recordDirectLocals(stmts, seen);
		printStmts(stmts, writer);
		if (tail != null) {
			switch (tail.kind) {
				case EBlockExpr(innerStmts, innerTail):
					printReturnBlockBody(innerStmts, innerTail, writer, seen);
				case _:
					writer.writeln("return " + TsPrinterExpr.printExpr(tail, writer) + ";");
			}
		}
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
			case PBind(name, _):
				name;
			case PWildcard:
				"undefined";
			case PRecord(fields):
				var parts:Array<String> = [];
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					parts.push(f.name + ": " + printPatternLabel(f.pattern, writer));
					i = i + 1;
				}
				"{ " + parts.join(", ") + " }";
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
}
