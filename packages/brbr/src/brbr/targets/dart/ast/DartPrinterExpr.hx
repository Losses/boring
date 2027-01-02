package brbr.targets.dart.ast;

import bir.BirMeta;
import brbr.printer.PrecedenceTable;
import brbr.printer.PrecedenceTable.PrecEntry;
import brbr.printer.PrecedenceTable.PrecOp;
import brbr.printer.PrecedenceTable.PrintSide;
import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.dart.ast.DartExt;
import brbr.targets.dart.lower.DartLowerExpr;

class DartPrinterExpr {
	public static function printExpr(
		e:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		?parentPrec:PrecEntry,
		?parentOp:Null<PrecOp>,
		?side:PrintSide,
		?parentUnOp:Null<TUnOp>
	):String {
		var rendered = renderExpr(e);
		if (parentPrec == null || side == null) {
			return rendered;
		}
		var childOp = exprPrecOp(e);
		var childPrec = PrecedenceTable.lookup(TTDart, childOp);
		var childIsClosureOrBlock = isClosureOrBlock(e);
		var childUnOp = extractUnOp(e);
		var wrap = PrecedenceTable.needsParens(
			TTDart,
			parentPrec,
			parentOp,
			childPrec,
			childOp,
			side,
			childIsClosureOrBlock,
			false,
			false,
			parentUnOp,
			childUnOp
		);
		return wrap ? "(" + rendered + ")" : rendered;
	}

	public static function exprPrecOp(e:TExpr<DartStmtExt, DartExprExt, DartTyExt>):PrecOp {
		return switch (e.kind) {
			case ELit(_) | EIdent(_) | EQualifiedIdent(_) | EArrayLit(_) | ETupleLit(_) | ERecordLit(_):
				POAtomic;
			case EField(_, _) | EIndex(_, _) | ECall(_, _):
				POPostfix;
			case EUnary(_, _):
				POUnary;
			case EBinary(op, _, _):
				PrecedenceTable.binOpToPrecOp(op);
			case ECond(_, _, _):
				POTernary;
			case ECast(_, _, _):
				POCast;
			case ELambda(_, _, _) | EBlockExpr(_, _):
				POClosureOrBlock;
			case EExt(ext):
				switch (ext) {
					case DENullAssert(_) | DEConditionalAccess(_, _):
						POPostfix;
					case DEIsCheck(_, _, _):
						POTypeCheck;
					case DEIfNull(_, _):
						PONullCoalesce;
					case DECascade(_, _):
						POAssign;
					case DEPrefixedRef(_, _):
						POAtomic;
					case DEConstLit(_):
						POUnary;
					case DESwitchExpr(_, _):
						POClosureOrBlock;
					case DEIntDiv(_, _):
						PrecedenceTable.binOpToPrecOp(TBDiv);
				};
		};
	}

	public static function printLit(lit:TLit):String {
		return switch (lit) {
			case TLInt(value, _, _):
				value;
			case TLFloat(canonicalText, _):
				switch (canonicalText) {
					case "NaN" | "nan": "double.nan";
					case "Infinity" | "+Infinity" | "inf" | "+inf": "double.infinity";
					case "-Infinity" | "-inf": "double.negativeInfinity";
					case _: canonicalText;
				};
			case TLBool(value):
				value ? "true" : "false";
			case TLString(value):
				"\"" + escapeDartString(value) + "\"";
			case TLChar(codePoint):
				Std.string(codePoint);
			case TLNull:
				"null";
		};
	}

	public static function escapeDartString(s:String):String {
		var buf = new StringBuf();
		var i = 0;
		while (i < s.length) {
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
			} else if (code < 0x20) {
				var hex = "0123456789abcdef";
				buf.add("\\u00");
				buf.addChar(hex.charCodeAt((code >> 4) & 0x0f));
				buf.addChar(hex.charCodeAt(code & 0x0f));
			} else {
				buf.addChar(code);
			}
			i++;
		}
		return buf.toString();
	}

	public static function printPattern(pat:TDartPattern):String {
		return switch (pat) {
			case DPWildcard:
				"_";
			case DPBind(name, isFinal):
				(isFinal ? "final " : "var ") + DartLowerExpr.escapeDartIdent(name);
			case DPLit(lit):
				printLit(lit);
			case DPObject(prefix, typeName, fields):
				var head = prefix != null && prefix != "" ? prefix + "." + typeName : typeName;
				var parts = new Array<String>();
				for (field in fields) {
					parts.push(field.name + ": " + printPattern(field.pattern));
				}
				head + "(" + joinStrings(parts, ", ") + ")";
			case DPOr(patterns):
				var parts = new Array<String>();
				for (sub in patterns) {
					parts.push(printPattern(sub));
				}
				joinStrings(parts, " || ");
		};
	}

	public static function printCorePattern(pat:TPattern<DartStmtExt, DartExprExt, DartTyExt>):String {
		return switch (pat) {
			case PWildcard:
				"_";
			case PBind(name, isMutable):
				(isMutable ? "var " : "final ") + DartLowerExpr.escapeDartIdent(name);
			case PLit(expr):
				printExpr(expr);
			case PEnum(enumName, variantName, args):
				var head = enumName != "" ? enumName + "." + variantName : variantName;
				if (args.length == 0) {
					head;
				} else {
					var parts = new Array<String>();
					for (arg in args) {
						parts.push(printCorePattern(arg));
					}
					head + "(" + joinStrings(parts, ", ") + ")";
				}
			case PRecord(fields):
				var parts = new Array<String>();
				for (field in fields) {
					parts.push(field.name + ": " + printCorePattern(field.pattern));
				}
				"(" + joinStrings(parts, ", ") + ")";
			case POr(patterns):
				var parts = new Array<String>();
				for (sub in patterns) {
					parts.push(printCorePattern(sub));
				}
				joinStrings(parts, " || ");
		};
	}

	public static function printCallTarget(target:TCallTarget<DartStmtExt, DartExprExt, DartTyExt>):String {
		var postfixPrec = PrecedenceTable.lookup(TTDart, POPostfix);
		return switch (target) {
			case TCTFreeFunc(name, moduleName):
				moduleName != null && moduleName != "" ? moduleName + "." + name : name;
			case TCTMethod(recv, name):
				var recvStr = printExpr(recv, postfixPrec, POPostfix, PSReceiver);
				var isInt64Lit = switch (recv.kind) {
					case ELit(TLInt(_, bits, _)):
						bits == 64 || (recv.ty != null && DartPrinterType.printType(recv.ty) == "fixnum.Int64");
					case _: false;
				};
				var isCheckedOp = name == "checkedAdd" || name == "checkedSub" || name == "checkedMul"
					|| name == "checkedDiv" || name == "checkedMod" || name == "checkedRem" || name == "checkedNeg";
				if (isInt64Lit && isCheckedOp) {
					"fixnum.Int64(" + recvStr + ")." + name;
				} else if (name == "message" && recv.ty != null && switch (recv.ty) {
					case TTyNamed(_, "JsonError", _): true;
					case _: false;
				}) {
					"BeepJsonErrorExt(" + printExpr(recv) + ").message";
				} else {
					recvStr + "." + name;
				}
			case TCTStaticMethod(typeName, name):
				typeName + "." + name;
			case TCTClosure(callee):
				var calleeStr = printExpr(callee, postfixPrec, POPostfix, PSCallee);
				var isNullableFn = switch (callee.ty) {
					case TTyNullable(TTyFn(_, _)): true;
					case _: false;
				};
				isNullableFn ? calleeStr + "!" : calleeStr;
			case TCTNew(typeName, typeArgs):
				if (typeArgs.length == 0) {
					typeName;
				} else {
					var args = new Array<String>();
					for (arg in typeArgs) {
						args.push(DartPrinterType.printType(arg));
					}
					typeName + "<" + joinStrings(args, ", ") + ">";
				}
		};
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
			case TBBitAnd: "&";
			case TBBitOr: "|";
			case TBBitXor: "^";
			case TBShl: "<<";
			case TBShr: ">>";
			case TBUShr: ">>>";
		};
	}

	public static function printUnOp(op:TUnOp):String {
		return switch (op) {
			case TUNeg: "-";
			case TUNot: "!";
			case TUBitNot: "~";
			case TUPlus: "+";
		};
	}

	static function renderExpr(e:TExpr<DartStmtExt, DartExprExt, DartTyExt>):String {
		return switch (e.kind) {
			case ELit(lit):
				printLit(lit);
			case EIdent(name):
				name;
			case EQualifiedIdent(qualifier, name):
				qualifier + "." + name;
			case EField(recv, name):
				var postfixPrec = PrecedenceTable.lookup(TTDart, POPostfix);
				printExpr(recv, postfixPrec, POPostfix, PSReceiver) + "." + name;
			case EIndex(recv, index):
				var postfixPrec = PrecedenceTable.lookup(TTDart, POPostfix);
				printExpr(recv, postfixPrec, POPostfix, PSReceiver) + "[" + printExpr(index) + "]";
			case ECall(target, args):
				var renderedArgs = new Array<String>();
				for (arg in args) {
					var printed = printExpr(arg);
					switch (arg.kind) {
						case EArrayLit(elems) if (elems.length == 0 && printed == "<Object?>[]"):
							renderedArgs.push("[]");
						case _:
							renderedArgs.push(printed);
					}
				}
				var calleeStr = printCallTarget(target);
				switch (target) {
					case TCTStaticMethod("runtime", "BoringOk" | "BoringErr") if (e.ty != null):
						switch (e.ty) {
							case TTyResult(okTy, errTy):
								calleeStr += "<" + DartPrinterType.printType(okTy) + ", " + DartPrinterType.printType(errTy) + ">";
							case _:
						}
					case TCTStaticMethod("EnumRecord", "decodeAs") if (e.ty != null):
						switch (e.ty) {
							case TTyResult(okTy, _):
								calleeStr += "<" + DartPrinterType.printType(okTy) + ">";
							case _:
						}
					case TCTMethod(recv, "mapErr") if (e.ty != null):
						switch (e.ty) {
							case TTyResult(okTy, errTy):
								var recvStr = switch (recv.kind) {
									case ECall(TCTStaticMethod("EnumRecord", "decodeAs"), dArgs):
										var dArgStrs = new Array<String>();
										for (da in dArgs) {
											dArgStrs.push(printExpr(da));
										}
										"EnumRecord.decodeAs<" + DartPrinterType.printType(okTy) + ">(" + joinStrings(dArgStrs, ", ") + ")";
									case _:
										var postfixPrec = PrecedenceTable.lookup(TTDart, POPostfix);
										printExpr(recv, postfixPrec, POPostfix, PSReceiver);
								};
								calleeStr = recvStr + ".mapErr<" + DartPrinterType.printType(errTy) + ">";
							case _:
						}
					case _:
				}
				calleeStr + "(" + joinStrings(renderedArgs, ", ") + ")";
			case EUnary(op, operand):
				var unaryPrec = PrecedenceTable.lookup(TTDart, POUnary);
				var opStr = printUnOp(op);
				var operandStr = printExpr(operand, unaryPrec, POUnary, PSOperand, op);
				if ((op == TUNeg && StringTools.startsWith(operandStr, "-"))
					|| (op == TUPlus && StringTools.startsWith(operandStr, "+"))) {
					opStr + "(" + operandStr + ")";
				} else {
					opStr + operandStr;
				}
			case EBinary(op, left, right):
				var isZeroRhs = switch (right.kind) {
					case ELit(TLInt("0", _, _)): true;
					case _: false;
				};
				var isInt32Left = left.ty != null && switch (left.ty) {
					case TTyScalar(TSInt32): true;
					case _: false;
				};
				var isInt32Result = e.ty == null || switch (e.ty) {
					case TTyScalar(TSInt32): true;
					case _: false;
				};
				if (op == TBBitOr && isZeroRhs && isInt32Left && isInt32Result) {
					"(" + printExpr(left) + ").toSigned(32)";
				} else {
					var precOp = PrecedenceTable.binOpToPrecOp(op);
					var prec = PrecedenceTable.lookup(TTDart, precOp);
					printExpr(left, prec, precOp, PSLeft) + " " + printBinOp(op) + " " + printExpr(right, prec, precOp, PSRight);
				}
			case EArrayLit(elems):
				if (elems.length == 0) {
					var elemTypeStr = switch (e.ty) {
						case TTyArray(elemTy, _): DartPrinterType.printType(elemTy);
						case _: "Object?";
					};
					"<" + elemTypeStr + ">[]";
				} else {
					var parts = new Array<String>();
					for (elem in elems) {
						parts.push(printExpr(elem));
					}
					"[" + joinStrings(parts, ", ") + "]";
				}
			case ETupleLit(elems):
				if (elems.length == 0) {
					"()";
				} else if (elems.length == 1) {
					"(" + printExpr(elems[0]) + ",)";
				} else {
					var parts = new Array<String>();
					for (elem in elems) {
						parts.push(printExpr(elem));
					}
					"(" + joinStrings(parts, ", ") + ")";
				}
			case ERecordLit(typeName, fields):
				var parts = new Array<String>();
				for (field in fields) {
					parts.push(field.name + ": " + printExpr(field.value));
				}
				var head = typeName != null ? typeName : "";
				head + "(" + joinStrings(parts, ", ") + ")";
			case ECond(cond, thenExpr, elseExpr):
				var ternPrec = PrecedenceTable.lookup(TTDart, POTernary);
				printExpr(cond, ternPrec, POTernary, PSLeft)
					+ " ? "
					+ printExpr(thenExpr, ternPrec, POTernary, PSArg)
					+ " : "
					+ printExpr(elseExpr, ternPrec, POTernary, PSRight);
			case ECast(expr, targetType, _):
				var castPrec = PrecedenceTable.lookup(TTDart, POCast);
				printExpr(expr, castPrec, POCast, PSLeft) + " as " + DartPrinterType.printType(targetType);
			case ELambda(params, _retType, body):
				printLambda(params, body);
			case EBlockExpr(stmts, tail):
				var optRetTy:Null<String> = if (e.ty != null) {
					switch (e.ty) {
						case TTyNamed(_, "Option", args) if (args.length > 0): DartPrinterType.printType(e.ty);
						case _: null;
					}
				} else null;
				var effStmts = optRetTy != null ? refinePerceusOptionStmts(stmts, e.ty) : stmts;
				var w = new SourceWriter();
				if (optRetTy != null) {
					w.writeln("((" + optRetTy + " Function() _f) => _f())(() {");
				} else {
					w.writeln("(() {");
				}
				w.indent();
				DartPrinterStmt.printStmts(w, effStmts);
				if (tail != null) {
					w.writeln("return " + printExpr(tail) + ";");
				}
				w.dedent();
				w.write(optRetTy != null ? "})" : "})()");
				w.finish();
			case EExt(ext):
				renderExt(ext);
		};
	}

	static function renderExt(ext:DartExprExt):String {
		return switch (ext) {
			case DENullAssert(inner):
				var postfixPrec = PrecedenceTable.lookup(TTDart, POPostfix);
				var innerStr = printExpr(inner, postfixPrec, POPostfix, PSReceiver);
				switch (inner.kind) {
					case EExt(DEConditionalAccess(_, _)): "(" + innerStr + ")!";
					case _: innerStr + "!";
				};
			case DEIsCheck(inner, target, negated):
				var checkPrec = PrecedenceTable.lookup(TTDart, POTypeCheck);
				var op = negated ? " is! " : " is ";
				printExpr(inner, checkPrec, POTypeCheck, PSLeft) + op + DartPrinterType.printType(target);
			case DEIfNull(left, right):
				var coalescePrec = PrecedenceTable.lookup(TTDart, PONullCoalesce);
				printExpr(left, coalescePrec, PONullCoalesce, PSLeft)
					+ " ?? "
					+ printExpr(right, coalescePrec, PONullCoalesce, PSRight);
			case DEConditionalAccess(recv, member):
				var postfixPrec = PrecedenceTable.lookup(TTDart, POPostfix);
				printExpr(recv, postfixPrec, POPostfix, PSReceiver) + "?." + member;
			case DECascade(recv, ops):
				var cascadePrec = PrecedenceTable.lookup(TTDart, POAssign);
				var buf = new StringBuf();
				buf.add(printExpr(recv, cascadePrec, POAssign, PSReceiver));
				for (op in ops) {
					buf.add(" ..");
					buf.add(printExpr(op));
				}
				buf.toString();
			case DEPrefixedRef(prefix, name):
				prefix + "." + name;
			case DEConstLit(inner):
				var unaryPrec = PrecedenceTable.lookup(TTDart, POUnary);
				"const " + printExpr(inner, unaryPrec, POUnary, PSOperand);
			case DEIntDiv(left, right):
				var divOp = PrecedenceTable.binOpToPrecOp(TBDiv);
				var divPrec = PrecedenceTable.lookup(TTDart, divOp);
				printExpr(left, divPrec, divOp, PSLeft) + " ~/ " + printExpr(right, divPrec, divOp, PSRight);
			case DESwitchExpr(subject, arms):
				var w = new SourceWriter();
				w.writeln("switch (" + printExpr(subject) + ") {");
				w.indent();
				for (i in 0...arms.length) {
					var arm = arms[i];
					var comma = i + 1 < arms.length ? "," : "";
					w.writeln(printPattern(arm.pattern) + " => " + printExpr(arm.value) + comma);
				}
				w.dedent();
				w.write("}");
				w.finish();
		};
	}

	static function printLambda(
		params:Array<TParam<DartTyExt>>,
		body:TLambdaBody<DartStmtExt, DartExprExt, DartTyExt>
	):String {
		var paramParts = new Array<String>();
		var wildcardCount = 0;
		for (param in params) {
			var pname = param.name;
			if (pname == "_") {
				if (wildcardCount > 0) {
					pname = "__unused_" + Std.string(wildcardCount);
				}
				wildcardCount = wildcardCount + 1;
			}
			paramParts.push(DartPrinterType.printType(param.ty) + " " + pname);
		}
		var header = "(" + joinStrings(paramParts, ", ") + ")";
		return switch (body) {
			case TLBExpr(expr):
				var closurePrec = PrecedenceTable.lookup(TTDart, POClosureOrBlock);
				header + " => " + printExpr(expr, closurePrec, POClosureOrBlock, PSLambdaBody);
			case TLBBlock(stmts):
				var w = new SourceWriter();
				w.writeln(header + " {");
				w.indent();
				DartPrinterStmt.printStmts(w, stmts);
				w.dedent();
				w.write("}");
				w.finish();
		};
	}

	static function isClosureOrBlock(e:TExpr<DartStmtExt, DartExprExt, DartTyExt>):Bool {
		return switch (e.kind) {
			case ELambda(_, _, _) | EBlockExpr(_, _):
				true;
			case EExt(ext):
				switch (ext) {
					case DESwitchExpr(_, _): true;
					case _: false;
				};
			case _:
				false;
		};
	}

	static function extractUnOp(e:TExpr<DartStmtExt, DartExprExt, DartTyExt>):Null<TUnOp> {
		return switch (e.kind) {
			case EUnary(op, _): op;
			case _: null;
		};
	}

	public static function refinePerceusOptionStmts(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		optTy:TType<DartTyExt>
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var out:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> = [];
		for (s in stmts) {
			out.push(switch (s) {
				case SLocal(n, TTyNamed(_, "Option", []), mut, init, sp) if (BirMeta.isPerceusRetTemp(n)):
					SLocal(n, optTy, mut, init, sp);
				case SBlock(inner, sp):
					SBlock(refinePerceusOptionStmts(inner, optTy), sp);
				case SIf(c, tb, eb, sp):
					SIf(c, refinePerceusOptionStmts(tb, optTy), eb != null ? refinePerceusOptionStmts(eb, optTy) : null, sp);
				case SSwitch(subj, arms, def, sp):
					var newArms:Array<TSwitchArm<DartStmtExt, DartExprExt, DartTyExt>> = [];
					for (a in arms) {
						newArms.push({pattern: a.pattern, guard: a.guard, body: refinePerceusOptionStmts(a.body, optTy)});
					}
					SSwitch(subj, newArms, def != null ? refinePerceusOptionStmts(def, optTy) : null, sp);
				case SExt(DSSwitchPattern(subj, arms, def)):
					var newArms = [];
					for (a in arms) {
						newArms.push({pattern: a.pattern, guard: a.guard, body: refinePerceusOptionStmts(a.body, optTy)});
					}
					SExt(DSSwitchPattern(subj, newArms, def != null ? refinePerceusOptionStmts(def, optTy) : null));
				case _:
					s;
			});
		}
		return out;
	}

	static function joinStrings(parts:Array<String>, sep:String):String {
		if (parts.length == 0) {
			return "";
		}
		var buf = new StringBuf();
		for (i in 0...parts.length) {
			if (i > 0) {
				buf.add(sep);
			}
			buf.add(parts[i]);
		}
		return buf.toString();
	}
}
