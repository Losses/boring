package brbr.targets.kotlin.ast;

import brbr.printer.PrecedenceTable;
import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.kotlin.ast.KotlinExt;
import brbr.targets.kotlin.ast.KotlinPrinterStmt;
import brbr.targets.kotlin.ast.KotlinPrinterType;

class KotlinPrinterExpr {
	public static function printExprRoot(e:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):String {
		var rootPrec = PrecedenceTable.lookup(TTKotlin, POClosureOrBlock);
		return printExpr(e, rootPrec, POClosureOrBlock, PSRoot, null);
	}

	public static function printExpr(
		e:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		parentPrec:PrecEntry,
		parentOp:Null<PrecOp>,
		side:PrintSide,
		parentUnOp:Null<TUnOp>
	):String {
		var info = classifyExpr(e.kind);
		var raw = printExprRaw(e);
		var wrap = PrecedenceTable.needsParens(
			TTKotlin,
			parentPrec,
			parentOp,
			info.entry,
			info.op,
			side,
			info.isClosureOrBlock,
			info.isStructLit,
			info.isObjectLit,
			parentUnOp,
			info.unOp
		);
		if (wrap) {
			return "(" + raw + ")";
		}
		return raw;
	}

	public static function printBinOp(op:TBinOp):String {
		return switch (op) {
			case TBAdd: "+";
			case TBSub: "-";
			case TBMul: "*";
			case TBDiv: "/";
			case TBMod: "%";
			case TBEq: "==";
			case TBNotEq: "!=";
			case TBLt: "<";
			case TBLtEq: "<=";
			case TBGt: ">";
			case TBGtEq: ">=";
			case TBBoolAnd: "&&";
			case TBBoolOr: "||";
			case TBBitAnd: "and";
			case TBBitOr: "or";
			case TBBitXor: "xor";
			case TBShl: "shl";
			case TBShr: "shr";
			case TBUShr: "ushr";
		};
	}

	public static function printLit(lit:TLit):String {
		return switch (lit) {
			case TLInt(value, bits, isSigned):
				if (bits == 64 && isSigned) {
					value + "L";
				} else if (bits == 64 && !isSigned) {
					value + "uL";
				} else if (!isSigned) {
					value + "u";
				} else {
					value;
				}
			case TLFloat(canonicalText, bits):
				if (canonicalText == "NaN") {
					bits == 32 ? "Float.NaN" : "Double.NaN";
				} else if (canonicalText == "Infinity") {
					bits == 32 ? "Float.POSITIVE_INFINITY" : "Double.POSITIVE_INFINITY";
				} else if (canonicalText == "-Infinity") {
					bits == 32 ? "Float.NEGATIVE_INFINITY" : "Double.NEGATIVE_INFINITY";
				} else if (bits == 32) {
					canonicalText + "f";
				} else {
					canonicalText;
				}
			case TLBool(value):
				value ? "true" : "false";
			case TLString(value):
				"\"" + escapeString(value) + "\"";
			case TLChar(codePoint):
				"'" + escapeChar(codePoint) + "'";
			case TLNull:
				"null";
		};
	}

	public static function escapeString(s:String):String {
		var buf = new StringBuf();
		var i = 0;
		var len = s.length;
		while (i < len) {
			var code = s.charCodeAt(i);
			if (code == 92) {
				buf.add("\\\\");
			} else if (code == 34) {
				buf.add("\\\"");
			} else if (code == 36) {
				buf.add("\\$");
			} else if (code == 10) {
				buf.add("\\n");
			} else if (code == 13) {
				buf.add("\\r");
			} else if (code == 9) {
				buf.add("\\t");
			} else if (code < 32) {
				buf.add("\\u");
				buf.add(hex4(code));
			} else {
				buf.addChar(code);
			}
			i++;
		}
		return buf.toString();
	}

	static function escapeChar(code:Int):String {
		if (code == 92) {
			return "\\\\";
		} else if (code == 39) {
			return "\\'";
		} else if (code == 10) {
			return "\\n";
		} else if (code == 13) {
			return "\\r";
		} else if (code == 9) {
			return "\\t";
		} else if (code < 32) {
			return "\\u" + hex4(code);
		}
		return String.fromCharCode(code);
	}

	static function hex4(code:Int):String {
		var digits = "0123456789abcdef";
		var d3 = digits.charAt((code >> 12) & 0xF);
		var d2 = digits.charAt((code >> 8) & 0xF);
		var d1 = digits.charAt((code >> 4) & 0xF);
		var d0 = digits.charAt(code & 0xF);
		return d3 + d2 + d1 + d0;
	}

	static function classifyExpr(kind:TExprKind<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):{
		op:PrecOp,
		entry:PrecEntry,
		isClosureOrBlock:Bool,
		isStructLit:Bool,
		isObjectLit:Bool,
		unOp:Null<TUnOp>
	} {
		var op:PrecOp = POAtomic;
		var isClosureOrBlock = false;
		var unOp:Null<TUnOp> = null;
		switch (kind) {
			case ELit(_) | EIdent(_) | EQualifiedIdent(_) | EArrayLit(_) | ETupleLit(_) | ERecordLit(_):
				op = POAtomic;
			case EField(_, _) | EIndex(_, _) | ECall(_, _):
				op = POPostfix;
			case EUnary(uop, _):
				switch (uop) {
					case TUBitNot:
						op = POPostfix;
					case TUNeg | TUNot | TUPlus:
						op = POUnary;
						unOp = uop;
				}
			case EBinary(bop, _, _):
				op = PrecedenceTable.binOpToPrecOp(bop);
			case ECond(_, _, _):
				op = POTernary;
			case ECast(_, _, _):
				op = POCast;
			case ELambda(_, _, _) | EBlockExpr(_, _):
				op = POClosureOrBlock;
				isClosureOrBlock = true;
			case EExt(ext):
				switch (ext) {
					case KESafeCall(_, _) | KENotNull(_) | KELabeledCall(_, _, _) | KEClassRef(_) | KEArrayGet(_, _):
						op = POPostfix;
					case KEElvis(_, _):
						op = PONullCoalesce;
					case KEIsCheck(_, _, _):
						op = POTypeCheck;
					case KEWhenExpr(_, _, _):
						op = POClosureOrBlock;
						isClosureOrBlock = true;
				}
		}
		return {
			op: op,
			entry: PrecedenceTable.lookup(TTKotlin, op),
			isClosureOrBlock: isClosureOrBlock,
			isStructLit: false,
			isObjectLit: false,
			unOp: unOp
		};
	}

	static function printExprRaw(e:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):String {
		var postfixPrec = PrecedenceTable.lookup(TTKotlin, POPostfix);
		var unaryPrec = PrecedenceTable.lookup(TTKotlin, POUnary);
		var castPrec = PrecedenceTable.lookup(TTKotlin, POCast);
		var checkPrec = PrecedenceTable.lookup(TTKotlin, POTypeCheck);
		var elvisPrec = PrecedenceTable.lookup(TTKotlin, PONullCoalesce);
		var ternaryPrec = PrecedenceTable.lookup(TTKotlin, POTernary);

		return switch (e.kind) {
			case ELit(lit):
				printLit(lit);
			case EIdent(name):
				name;
			case EQualifiedIdent(qualifier, name):
				qualifier + "." + name;
			case EField(recv, name):
				printExpr(recv, postfixPrec, POPostfix, PSReceiver, null) + "." + name;
			case EIndex(recv, index):
				printExpr(recv, postfixPrec, POPostfix, PSReceiver, null) + "[" + printExprRoot(index) + "]";
			case ECall(target, args):
				var argStrs = printArgList(args);
				switch (target) {
					case TCTFreeFunc(name, moduleName):
						var callee = (moduleName != null && moduleName.length > 0) ? moduleName + "." + name : name;
						callee + "(" + argStrs + ")";
					case TCTMethod(recv, name):
						var recvStr = printExpr(recv, postfixPrec, POPostfix, PSReceiver, null);
						if (args.length == 1) {
							switch (args[0].kind) {
								case ELambda(lParams, _, lBody) if (lParams.length == 0):
									recvStr + "." + name + " " + printLambda(lParams, lBody);
								case _:
									recvStr + "." + name + "(" + argStrs + ")";
							}
						} else {
							recvStr + "." + name + "(" + argStrs + ")";
						}
					case TCTStaticMethod(typeName, name):
						typeName + "." + name + "(" + argStrs + ")";
					case TCTClosure(callee):
						printExpr(callee, postfixPrec, POPostfix, PSCallee, null) + "(" + argStrs + ")";
					case TCTNew(typeName, typeArgs):
						var tArgsStr = printTypeArgs(typeArgs);
						typeName + tArgsStr + "(" + argStrs + ")";
				}
			case EUnary(op, operand):
				switch (op) {
					case TUBitNot:
						printExpr(operand, postfixPrec, POPostfix, PSReceiver, null) + ".inv()";
					case TUNeg:
						"-" + printExpr(operand, unaryPrec, POUnary, PSOperand, TUNeg);
					case TUNot:
						"!" + printExpr(operand, unaryPrec, POUnary, PSOperand, TUNot);
					case TUPlus:
						"+" + printExpr(operand, unaryPrec, POUnary, PSOperand, TUPlus);
				}
			case EBinary(op, left, right):
				var bop = PrecedenceTable.binOpToPrecOp(op);
				var bp = PrecedenceTable.lookup(TTKotlin, bop);
				var lStr = printExpr(left, bp, bop, PSLeft, null);
				var rStr = printExpr(right, bp, bop, PSRight, null);
				lStr + " " + printBinOp(op) + " " + rStr;
			case EArrayLit(elems):
				var isReadOnly = switch (e.ty) {
					case TTyArray(_, ro): ro;
					case _: false;
				};
				var fnName = isReadOnly ? "listOf" : "mutableListOf";
				fnName + "(" + printArgList(elems) + ")";
			case ETupleLit(elems):
				switch (elems.length) {
					case 0: "Unit";
					case 1: printExprRoot(elems[0]);
					case 2: "Pair(" + printExprRoot(elems[0]) + ", " + printExprRoot(elems[1]) + ")";
					case 3: "Triple(" + printExprRoot(elems[0]) + ", " + printExprRoot(elems[1]) + ", " + printExprRoot(elems[2]) + ")";
					case _: "listOf(" + printArgList(elems) + ")";
				}
			case ERecordLit(typeName, fields):
				var parts:Array<String> = [];
				for (f in fields) {
					parts.push(f.name + " = " + printExprRoot(f.value));
				}
				var prefix = typeName != null ? typeName : "";
				prefix + "(" + parts.join(", ") + ")";
			case ECond(cond, thenExpr, elseExpr):
				var cStr = printExpr(cond, ternaryPrec, POTernary, PSCond, null);
				var tStr = printExprRoot(thenExpr);
				var eStr = printExprRoot(elseExpr);
				"if (" + cStr + ") " + tStr + " else " + eStr;
			case ECast(expr, targetType, castKind):
				var kw = switch (castKind) {
					case TCSafeCast: " as? ";
					case TCNumeric | TCUpcast | TCDowncast | TCForceCast | TCTypeAssert: " as ";
				};
				printExpr(expr, castPrec, POCast, PSLeft, null) + kw + KotlinPrinterType.printType(targetType);
			case ELambda(params, _, body):
				printLambda(params, body);
			case EBlockExpr(stmts, tail):
				printBlockExpr(stmts, tail);
			case EExt(ext):
				printExtExpr(ext, postfixPrec, elvisPrec, checkPrec);
		};
	}

	static function printArgList(args:Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>):String {
		var parts:Array<String> = [];
		for (a in args) {
			parts.push(printExprRoot(a));
		}
		return parts.join(", ");
	}

	static function printTypeArgs(typeArgs:Array<TType<KotlinTyExt>>):String {
		if (typeArgs.length == 0) {
			return "";
		}
		var parts:Array<String> = [];
		for (t in typeArgs) {
			parts.push(KotlinPrinterType.printType(t));
		}
		return "<" + parts.join(", ") + ">";
	}

	static function printLambda(params:Array<TParam<KotlinTyExt>>, body:TLambdaBody<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):String {
		var header = "";
		if (params.length > 0) {
			var pParts:Array<String> = [];
			for (p in params) {
				pParts.push(p.name + ": " + KotlinPrinterType.printType(p.ty));
			}
			header = pParts.join(", ") + " -> ";
		}
		return switch (body) {
			case TLBExpr(expr):
				"{ " + header + printExprRoot(expr) + " }";
			case TLBBlock(stmts):
				var needsLabel = stmtsHaveDirectReturn(stmts);
				var label = needsLabel ? "boring_fn" : null;
				var prevLabel = KotlinPrinterStmt.activeReturnLabel;
				var w = new SourceWriter("    ");
				w.writeln((needsLabel ? (label + "@{ ") : "{ ") + header);
				KotlinPrinterStmt.activeReturnLabel = label;
				w.withIndent(function() {
					KotlinPrinterStmt.printStmts(w, stmts);
				});
				KotlinPrinterStmt.activeReturnLabel = prevLabel;
				w.write("}");
				w.finish();
		};
	}

	static function stmtsHaveDirectReturn(stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>):Bool {
		for (s in stmts) {
			if (stmtHasDirectReturn(s)) {
				return true;
			}
		}
		return false;
	}

	static function stmtHasDirectReturn(s:TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):Bool {
		return switch (s) {
			case SReturn(_, _): true;
			case SIf(_, thenBody, elseBody, _):
				stmtsHaveDirectReturn(thenBody) || (elseBody != null && stmtsHaveDirectReturn(elseBody));
			case SWhile(_, body, _) | SDoWhile(body, _, _) | SBlock(body, _):
				stmtsHaveDirectReturn(body);
			case SSwitch(_, cases, defaultBody, _):
				var found = defaultBody != null && stmtsHaveDirectReturn(defaultBody);
				if (!found) {
					for (c in cases) {
						if (stmtsHaveDirectReturn(c.body)) {
							found = true;
							break;
						}
					}
				}
				found;
			case STryCatch(tryBody, _, _, catchBody, finallyBody, _):
				stmtsHaveDirectReturn(tryBody) || stmtsHaveDirectReturn(catchBody) || (finallyBody != null && stmtsHaveDirectReturn(finallyBody));
			case _: false;
		};
	}

	static function printBlockExpr(stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>, tail:Null<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>):String {
		var w = new SourceWriter("    ");
		w.writeln("run {");
		w.withIndent(function() {
			KotlinPrinterStmt.printStmts(w, stmts);
			if (tail != null) {
				w.writeln(printExprRoot(tail));
			}
		});
		w.write("}");
		return w.finish();
	}

	static function printWhenCond(cond:KotlinWhenCond):String {
		return switch (cond) {
			case KWCExpr(expr):
				printExprRoot(expr);
			case KWCIs(ty, negated):
				(negated ? "!is " : "is ") + KotlinPrinterType.printType(ty);
			case KWCIn(rangeOrColl, negated):
				(negated ? "!in " : "in ") + printExprRoot(rangeOrColl);
		};
	}

	static function printExtExpr(
		ext:KotlinExprExt,
		postfixPrec:PrecEntry,
		elvisPrec:PrecEntry,
		checkPrec:PrecEntry
	):String {
		return switch (ext) {
			case KESafeCall(recv, member):
				printExpr(recv, postfixPrec, POPostfix, PSReceiver, null) + "?." + member;
			case KEElvis(left, right):
				printExpr(left, elvisPrec, PONullCoalesce, PSLeft, null) + " ?: " + printExpr(right, elvisPrec, PONullCoalesce, PSRight, null);
			case KENotNull(inner):
				printExpr(inner, postfixPrec, POPostfix, PSReceiver, null) + "!!";
			case KEIsCheck(inner, target, negated):
				var op = negated ? " !is " : " is ";
				printExpr(inner, checkPrec, POTypeCheck, PSLeft, null) + op + KotlinPrinterType.printType(target);
			case KEWhenExpr(subject, branches, elseExpr):
				var w = new SourceWriter("    ");
				if (subject != null) {
					w.writeln("when (" + printExprRoot(subject) + ") {");
				} else {
					w.writeln("when {");
				}
				w.withIndent(function() {
					for (b in branches) {
						w.writeln(printWhenCond(b.cond) + " -> " + printExprRoot(b.value));
					}
					if (elseExpr != null) {
						w.writeln("else -> " + printExprRoot(elseExpr));
					}
				});
				w.write("}");
				w.finish();
			case KELabeledCall(recv, name, args):
				var argParts:Array<String> = [];
				for (a in args) {
					if (a.label != null && a.label.length > 0) {
						argParts.push(a.label + " = " + printExprRoot(a.value));
					} else {
						argParts.push(printExprRoot(a.value));
					}
				}
				var prefix = recv != null ? printExpr(recv, postfixPrec, POPostfix, PSReceiver, null) + "." : "";
				prefix + name + "(" + argParts.join(", ") + ")";
			case KEClassRef(typeName):
				typeName + "::class";
			case KEArrayGet(recv, index):
				printExpr(recv, postfixPrec, POPostfix, PSReceiver, null) + "[" + printExprRoot(index) + "]";
		};
	}
}
