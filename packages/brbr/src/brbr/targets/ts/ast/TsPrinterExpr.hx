package brbr.targets.ts.ast;

import brbr.printer.PrecedenceTable;
import brbr.printer.PrecedenceTable.PrecEntry;
import brbr.printer.PrecedenceTable.PrecOp;
import brbr.printer.PrecedenceTable.PrintSide;
import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.ts.ast.TsExt.TsExprExt;
import brbr.targets.ts.ast.TsExt.TsStmtExt;
import brbr.targets.ts.ast.TsExt.TsTyExt;

/**
 * Prints TypeScript expressions from the two-layer Target AST using
 * PrecedenceTable for all parenthesization decisions.
 */
class TsPrinterExpr {
	public static function printExpr(
		expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		?writer:SourceWriter
	):String {
		return printExprInner(expr, writer);
	}

	public static function printExprStmtStart(
		expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		?writer:SourceWriter
	):String {
		var text = printExprInner(expr, writer);
		if (isObjectLitExpr(expr)) {
			return "(" + text + ")";
		}
		return text;
	}

	public static function printExprWithParent(
		expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		parent:PrecEntry,
		parentOp:Null<PrecOp>,
		side:PrintSide,
		parentUnOp:Null<TUnOp>,
		?writer:SourceWriter
	):String {
		var childOp = exprPrecOp(expr);
		var child = PrecedenceTable.lookup(TTTypeScript, childOp);
		var childUnOp = exprUnOp(expr);
		var wrap = PrecedenceTable.needsParens(
			TTTypeScript,
			parent,
			parentOp,
			child,
			childOp,
			side,
			isClosureOrBlockExpr(expr),
			false,
			isObjectLitExpr(expr),
			parentUnOp,
			childUnOp
		);
		var needsIntLitReceiverParen = side == PSReceiver && switch (expr.kind) {
			case ELit(TLInt(_, _, _)): true;
			case _: false;
		};
		var text = printExprInner(expr, writer);
		if (wrap || needsIntLitReceiverParen) {
			return "(" + text + ")";
		}
		return text;
	}

	public static function binOpText(op:TBinOp):String {
		return switch (op) {
			case TBAdd: "+";
			case TBSub: "-";
			case TBMul: "*";
			case TBDiv: "/";
			case TBMod: "%";
			case TBEq: "===";
			case TBNotEq: "!==";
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

	public static function quoteString(value:String):String {
		var out = "\"";
		var i = 0;
		while (i < value.length) {
			var ch = value.charAt(i);
			if (ch == "\\") {
				out = out + "\\\\";
			} else if (ch == "\"") {
				out = out + "\\\"";
			} else if (ch == "\n") {
				out = out + "\\n";
			} else if (ch == "\r") {
				out = out + "\\r";
			} else if (ch == "\t") {
				out = out + "\\t";
			} else {
				var code = value.charCodeAt(i);
				if (code != null && (code < 32 || code == 0x2028 || code == 0x2029)) {
					out = out + "\\u" + StringTools.hex(code, 4).toLowerCase();
				} else {
					out = out + ch;
				}
			}
			i = i + 1;
		}
		return out + "\"";
	}

	static function printExprInner(
		expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		writer:Null<SourceWriter>
	):String {
		return switch (expr.kind) {
			case ELit(lit):
				printLit(lit);
			case EIdent(name):
				name;
			case EQualifiedIdent(qualifier, name):
				qualifier + "." + name;
			case EField(recv, name):
				if (name == "length" && isSetType(recv.ty)) {
					"__beepOps.setLength(" + printExprInner(recv, writer) + ")";
				} else {
					var parent = PrecedenceTable.lookup(TTTypeScript, POPostfix);
					printExprWithParent(recv, parent, POPostfix, PSReceiver, null, writer) + "." + name;
				}
			case EIndex(recv, index):
				var parent = PrecedenceTable.lookup(TTTypeScript, POPostfix);
				var recvBang = switch (recv.ty) {
					case TTyNullable(_):
						switch (recv.kind) {
							case EExt(TENonNullAssert(_)): "";
							case _: "!";
						}
					case _: "";
				};
				printExprWithParent(recv, parent, POPostfix, PSReceiver, null, writer)
					+ recvBang + "[" + printExprInner(index, writer) + "]";
			case ECall(target, args):
				printCall(target, args, writer);
			case EUnary(op, operand):
				var parent = PrecedenceTable.lookup(TTTypeScript, POUnary);
				var opStr = unOpText(op);
				var operandText = printExprWithParent(operand, parent, POUnary, PSOperand, op, writer);
				if ((opStr == "-" && operandText.length > 0 && operandText.charAt(0) == "-")
					|| (opStr == "+" && operandText.length > 0 && operandText.charAt(0) == "+")) {
					opStr + "(" + operandText + ")";
				} else {
					opStr + operandText;
				}
			case EBinary(op, left, right):
				var pop = PrecedenceTable.binOpToPrecOp(op);
				var parent = PrecedenceTable.lookup(TTTypeScript, pop);
				var isBigIntExpr = (e:TExpr<TsStmtExt, TsExprExt, TsTyExt>) -> e.ty != null && switch (e.ty) {
					case TTyScalar(TSInt64 | TSUInt64): true;
					case _: false;
				};
				var coerceBigIntLit = (e:TExpr<TsStmtExt, TsExprExt, TsTyExt>) -> switch (e.kind) {
					case ELit(TLInt(v, bits, signed)) if (bits != 64):
						CoreAst.mkExpr(ELit(TLInt(v, 64, signed)), CoreAst.int64Type(), e.span);
					case EUnary(uop, inner):
						switch (inner.kind) {
							case ELit(TLInt(v, bits, signed)) if (bits != 64):
								CoreAst.mkExpr(EUnary(uop, CoreAst.mkExpr(ELit(TLInt(v, 64, signed)), CoreAst.int64Type(), inner.span)), CoreAst.int64Type(), e.span);
							case _: e;
						}
					case _: e;
				};
				var effLeft = left;
				var effRight = right;
				if (op != TBUShr) {
					if (isBigIntExpr(left) && !isBigIntExpr(right)) {
						effRight = coerceBigIntLit(right);
					} else if (isBigIntExpr(right) && !isBigIntExpr(left)) {
						effLeft = coerceBigIntLit(left);
					} else if (isBigIntExpr(expr)) {
						effLeft = coerceBigIntLit(left);
						effRight = coerceBigIntLit(right);
					}
				}
				var isNumBin = switch (op) {
					case TBAdd | TBSub | TBMul | TBDiv | TBMod | TBBitAnd | TBBitOr | TBBitXor | TBShl | TBShr | TBUShr: true;
					case _: false;
				};
				if (isNumBin) {
					switch (effLeft.ty) {
						case TTyNullable(TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64)):
							switch (effLeft.kind) {
								case EExt(TENonNullAssert(_)):
								case _: effLeft = { kind: EExt(TENonNullAssert(effLeft)), ty: effLeft.ty, span: effLeft.span };
							}
						case _:
					}
					switch (effRight.ty) {
						case TTyNullable(TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64)):
							switch (effRight.kind) {
								case EExt(TENonNullAssert(_)):
								case _: effRight = { kind: EExt(TENonNullAssert(effRight)), ty: effRight.ty, span: effRight.span };
							}
						case _:
					}
				}
				if ((op == TBShl || op == TBShr) && (isBigIntExpr(effLeft) || isBigIntExpr(expr))) {
					var leftText = printExprWithParent(effLeft, parent, pop, PSLeft, null, writer);
					var rightText = printExprWithParent(right, parent, pop, PSRight, null, writer);
					var rhsBig = isBigIntExpr(right) ? rightText : "BigInt(" + rightText + ")";
					"BigInt.asIntN(64, " + leftText + " " + binOpText(op) + " (" + rhsBig + " & 63n))";
				} else {
					var leftText = printExprWithParent(effLeft, parent, pop, PSLeft, null, writer);
					var rightText = printExprWithParent(effRight, parent, pop, PSRight, null, writer);
					if (op == TBAdd) {
						var folded = tryFoldStringConcat(effLeft, effRight);
						if (folded != null) {
							printLit(TLString(folded));
						} else {
							leftText + " " + binOpText(op) + " " + rightText;
						}
					} else {
						leftText + " " + binOpText(op) + " " + rightText;
					}
				}
			case EArrayLit(elems):
				"[" + joinExprs(elems, writer) + "]";
			case ETupleLit(elems):
				"[" + joinExprs(elems, writer) + "]";
			case ERecordLit(_, fields):
				printRecordFields(fields, writer);
			case ECond(cond, thenExpr, elseExpr):
				var parent = PrecedenceTable.lookup(TTTypeScript, POTernary);
				var cText = printExprWithParent(cond, parent, POTernary, PSLeft, null, writer);
				var tText = printExprWithParent(thenExpr, parent, POTernary, PSRight, null, writer);
				var eText = printExprWithParent(elseExpr, parent, POTernary, PSRight, null, writer);
				cText + " ? " + tText + " : " + eText;
			case ECast(inner, targetType, _):
				var parent = PrecedenceTable.lookup(TTTypeScript, POCast);
				var fromVoid = switch (inner.ty) {
					case TTyScalar(TSVoid | TSUnit): true;
					case TTyNamed(_, "Void" | "void", _): true;
					case _: false;
				};
				var op = fromVoid ? " as unknown as " : " as ";
				printExprWithParent(inner, parent, POCast, PSLeft, null, writer)
					+ op + TsPrinterType.printType(targetType);
			case ELambda(params, retType, body):
				printLambda(params, retType, body, writer);
			case EBlockExpr(stmts, tail):
				printBlockExpr(stmts, tail, writer);
			case EExt(ext):
				printExt(ext, writer);
		};
	}

	static function isBitwiseBinOp(expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>):Bool {
		return switch (expr.kind) {
			case EBinary(TBBitAnd | TBBitOr | TBBitXor, _, _): true;
			case _: false;
		};
	}

	static function tryStringLitValue(expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>):Null<String> {
		return switch (expr.kind) {
			case ELit(TLString(value)): value;
			case EBinary(TBAdd, left, right): tryFoldStringConcat(left, right);
			case _: null;
		};
	}

	static function tryFoldStringConcat(left:TExpr<TsStmtExt, TsExprExt, TsTyExt>, right:TExpr<TsStmtExt, TsExprExt, TsTyExt>):Null<String> {
		var ls = tryStringLitValue(left);
		if (ls == null) {
			return null;
		}
		var rs = tryStringLitValue(right);
		if (rs == null) {
			return null;
		}
		return ls + rs;
	}

	static function printLit(lit:TLit):String {
		return switch (lit) {
			case TLInt(value, bits, _):
				bits == 64 ? value + "n" : value;
			case TLFloat(canonicalText, _):
				canonicalText;
			case TLBool(value):
				value ? "true" : "false";
			case TLString(value):
				quoteString(value);
			case TLChar(codePoint):
				Std.string(codePoint);
			case TLNull:
				"null";
		};
	}

	static function unOpText(op:TUnOp):String {
		return switch (op) {
			case TUNeg: "-";
			case TUNot: "!";
			case TUBitNot: "~";
			case TUPlus: "+";
		};
	}

	static function printEmptySortedTableBuild(
		target:TCallTarget<TsStmtExt, TsExprExt, TsTyExt>,
		args:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>>,
		writer:Null<SourceWriter>
	):Null<String> {
		if (args.length != 0) {
			return null;
		}
		return switch (target) {
			case TCTMethod(recv, "build"):
				switch (recv.kind) {
					case ECall(TCTNew(typeName, typeArgs), newArgs):
						var isEmptySet = typeName == "SortedSetTableBuilder"
							&& (newArgs.length == 1 || newArgs.length == 2)
							&& isEmptyArrayLit(newArgs[0]);
						var isEmptyMap = typeName == "SortedMapTableBuilder"
							&& (newArgs.length == 2 || newArgs.length == 3)
							&& isEmptyArrayLit(newArgs[0])
							&& isEmptyArrayLit(newArgs[1]);
						if (!isEmptySet && !isEmptyMap) {
							null;
						} else {
							var tArgs = formatTypeArgs(typeArgs);
							var cmpIdx = isEmptySet ? 1 : 2;
							var cmpArg = cmpIdx < newArgs.length ? printExprInner(newArgs[cmpIdx], writer) : "";
							typeName + ".empty" + tArgs + "(" + cmpArg + ")";
						}
					case _:
						null;
				}
			case _:
				null;
		};
	}

	static function isEmptyArrayLit(expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>):Bool {
		return switch (expr.kind) {
			case EArrayLit(elems): elems.length == 0;
			case _: false;
		};
	}

	static function formatTypeArgs(typeArgs:Array<TType<TsTyExt>>):String {
		if (typeArgs.length == 0) {
			return "";
		}
		var parts:Array<String> = [];
		var i = 0;
		while (i < typeArgs.length) {
			parts.push(TsPrinterType.printType(typeArgs[i]));
			i = i + 1;
		}
		return "<" + parts.join(", ") + ">";
	}

	static function isBigIntType(ty:Null<TType<TsTyExt>>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TTyScalar(TSInt64 | TSUInt64): true;
			case TTyNamed(_, "bigint", _): true;
			case _: false;
		};
	}

	static function isDecimal128Type(ty:Null<TType<TsTyExt>>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TTyNamed(_, "Decimal128", _): true;
			case _: false;
		};
	}

	static function isSetType(ty:Null<TType<TsTyExt>>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TTyNamed(_, "Set", _): true;
			case _: false;
		};
	}

	static function isMapType(ty:Null<TType<TsTyExt>>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TTyNamed(_, "Map", _): true;
			case _: false;
		};
	}

	static function printBeepOpsCall(
		target:TCallTarget<TsStmtExt, TsExprExt, TsTyExt>,
		args:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>>,
		writer:Null<SourceWriter>
	):Null<String> {
		return switch (target) {
			case TCTStaticMethod("Set", "new") if (args.length == 0):
				"new Set()";
			case TCTStaticMethod("Map", "new") if (args.length == 0):
				"new Map()";
			case TCTMethod(recv, name):
				var r = () -> printExprInner(recv, writer);
				switch (name) {
					case "sliceView" if (args.length == 2):
						"__beepOps.sliceView(" + r() + ", " + joinExprs(args, writer) + ")";
					case "sliceCopy" if (args.length == 2):
						"__beepOps.sliceCopy(" + r() + ", " + joinExprs(args, writer) + ")";
					case "u32leAt" if (args.length == 1):
						"__beepOps.u32leAt(" + r() + ", " + joinExprs(args, writer) + ")";
					case "toLowerAscii" if (args.length == 0):
						"__beepOps.toLowerAscii(" + r() + ")";
					case "utf8ByteLength" if (args.length == 0):
						"__beepOps.utf8ByteLength(" + r() + ")";
					case "utf16ToCodePointOffset" if (args.length == 1):
						"__beepOps.utf16ToCodePointOffset(" + r() + ", " + joinExprs(args, writer) + ")";
					case "toF32" if (args.length == 0):
						"__beepOps.toF32(" + r() + ")";
					case "toF64" if (args.length == 0):
						"__beepOps.toF64(" + r() + ")";
					case "toI32Checked" if (args.length == 0):
						(isBigIntType(recv.ty) ? "__beepOps.toI32CheckedBig(" : "__beepOps.toI32Checked(") + r() + ")";
					case "checkedAdd" | "checkedSub" | "checkedMul" | "checkedDiv" | "checkedRem" | "checkedMod" if (args.length == 1):
						if (isDecimal128Type(recv.ty)) {
							null;
						} else {
							var helper = isBigIntType(recv.ty) ? name + "Big" : name;
							"__beepOps." + helper + "(" + r() + ", " + joinExprs(args, writer) + ")";
						}
					case "checkedNeg" if (args.length == 0):
						if (isDecimal128Type(recv.ty)) {
							null;
						} else {
							var helper = isBigIntType(recv.ty) ? "checkedNegBig" : "checkedNeg";
							"__beepOps." + helper + "(" + r() + ")";
						}
					case "contains" if (args.length == 1 && isSetType(recv.ty)):
						"__beepOps.setContains(" + r() + ", " + joinExprs(args, writer) + ")";
					case "insert" if (args.length == 1 && isSetType(recv.ty)):
						"__beepOps.setInsert(" + r() + ", " + joinExprs(args, writer) + ")";
					case "insert" if (args.length == 2 && isMapType(recv.ty)):
						"__beepOps.mapInsert(" + r() + ", " + joinExprs(args, writer) + ")";
					case _:
						null;
				}
			case _:
				null;
		};
	}

	public static function printCall(
		target:TCallTarget<TsStmtExt, TsExprExt, TsTyExt>,
		args:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>>,
		writer:Null<SourceWriter>
	):String {
		var foldedEmpty = printEmptySortedTableBuild(target, args, writer);
		if (foldedEmpty != null) {
			return foldedEmpty;
		}
		var beepOpsCall = printBeepOpsCall(target, args, writer);
		if (beepOpsCall != null) {
			return beepOpsCall;
		}
		var argsText = joinExprs(args, writer);
		var postParent = PrecedenceTable.lookup(TTTypeScript, POPostfix);
		return switch (target) {
			case TCTFreeFunc(name, moduleName):
				if (moduleName != null && moduleName != "") {
					moduleName + "." + name + "(" + argsText + ")";
				} else {
					name + "(" + argsText + ")";
				}
			case TCTMethod(recv, name):
				var recvText = printExprWithParent(recv, postParent, POPostfix, PSReceiver, null, writer);
				var needsLitParens = switch (recv.kind) {
					case ELit(TLInt(_, bits, _)): bits != 64;
					case _: false;
				};
				(needsLitParens ? "(" + recvText + ")" : recvText)
					+ "." + name + "(" + argsText + ")";
			case TCTStaticMethod(typeName, name):
				typeName + "." + name + "(" + argsText + ")";
			case TCTClosure(callee):
				printExprWithParent(callee, postParent, POPostfix, PSCallee, null, writer)
					+ "(" + argsText + ")";
			case TCTNew(typeName, typeArgs):
				var tArgs = formatTypeArgs(typeArgs);
				"new " + typeName + tArgs + "(" + argsText + ")";
		};
	}

	static function printRecordFields(
		fields:Array<{name:String, value:TExpr<TsStmtExt, TsExprExt, TsTyExt>}>,
		writer:Null<SourceWriter>
	):String {
		if (fields.length == 0) {
			return "{}";
		}
		var parts:Array<String> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			if (f.name == "..") {
				parts.push("..." + printExprInner(f.value, writer));
			} else {
				parts.push(f.name + ": " + printExprInner(f.value, writer));
			}
			i = i + 1;
		}
		return "{ " + parts.join(", ") + " }";
	}

	static function printLambda(
		params:Array<TParam<TsTyExt>>,
		retType:TType<TsTyExt>,
		body:TLambdaBody<TsStmtExt, TsExprExt, TsTyExt>,
		writer:Null<SourceWriter>
	):String {
		var names = TsPrinterType.uniqueParamNames([for (p in params) p.name]);
		var pParts:Array<String> = [];
		var i = 0;
		while (i < params.length) {
			var p = params[i];
			var opt = p.isOptional ? "?" : "";
			pParts.push(names[i] + opt + ": " + TsPrinterType.printType(p.ty));
			i = i + 1;
		}
		var header = "(" + pParts.join(", ") + "): " + TsPrinterType.printType(retType) + " => ";
		return switch (body) {
			case TLBExpr(bodyExpr):
				var parent = PrecedenceTable.lookup(TTTypeScript, POClosureOrBlock);
				header + printExprWithParent(bodyExpr, parent, POClosureOrBlock, PSLambdaBody, null, writer);
			case TLBBlock(stmts):
				var blockWriter = new SourceWriter();
				blockWriter.writeln("{");
				blockWriter.indent();
				TsPrinterStmt.printStmts(stmts, blockWriter);
				blockWriter.dedent();
				blockWriter.write("}");
				propagateHelpers(blockWriter, writer);
				header + blockWriter.finish();
		};
	}

	static function printBlockExpr(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		tail:Null<TExpr<TsStmtExt, TsExprExt, TsTyExt>>,
		writer:Null<SourceWriter>
	):String {
		if (stmts.length == 0 && tail != null) {
			return printExprInner(tail, writer);
		}
		if (stmts.length == 1 && tail == null) {
			switch (stmts[0]) {
				case SReturn(retVal, _) if (retVal != null):
					return printExprInner(retVal, writer);
				case _:
			}
		}
		var blockWriter = new SourceWriter();
		blockWriter.writeln("(() => {");
		blockWriter.indent();
		TsPrinterStmt.printReturnBlockBody(stmts, tail, blockWriter, new Map());
		blockWriter.dedent();
		blockWriter.write("})()");
		propagateHelpers(blockWriter, writer);
		return blockWriter.finish();
	}

	static function printExt(
		ext:TsExprExt,
		writer:Null<SourceWriter>
	):String {
		return switch (ext) {
			case TENonNullAssert(inner):
				var parent = PrecedenceTable.lookup(TTTypeScript, POPostfix);
				printExprWithParent(inner, parent, POPostfix, PSReceiver, null, writer) + "!";
			case TETypeof(inner):
				var parent = PrecedenceTable.lookup(TTTypeScript, POUnary);
				"typeof " + printExprWithParent(inner, parent, POUnary, PSOperand, null, writer);
			case TEInlineObjectLit(fields):
				if (fields.length == 0) {
					"{}";
				} else {
					var parts:Array<String> = [];
					var i = 0;
					while (i < fields.length) {
						var f = fields[i];
						if (f.isShorthand) {
							parts.push(f.name);
						} else {
							parts.push(f.name + ": " + printExprInner(f.value, writer));
						}
						i = i + 1;
					}
					"{ " + parts.join(", ") + " }";
				}
			case TERuntimeHelperCall(helperKey, args):
				if (writer != null) {
					writer.requireHelper(helperKey);
				}
				helperKey + "(" + joinExprs(args, writer) + ")";
			case TEOptionalChain(recv, member):
				var parent = PrecedenceTable.lookup(TTTypeScript, POPostfix);
				printExprWithParent(recv, parent, POPostfix, PSReceiver, null, writer) + "?." + member;
			case TENullishCoalesce(left, right):
				var parent = PrecedenceTable.lookup(TTTypeScript, PONullCoalesce);
				var leftText = printExprWithParent(left, parent, PONullCoalesce, PSLeft, null, writer);
				var rightText = printExprWithParent(right, parent, PONullCoalesce, PSRight, null, writer);
				leftText + " ?? " + rightText;
			case TEStrictEq(left, right, negated):
				var parent = PrecedenceTable.lookup(TTTypeScript, POEquality);
				var opStr = negated ? " !== " : " === ";
				var leftText = printExprWithParent(left, parent, POEquality, PSLeft, null, writer);
				var rightText = printExprWithParent(right, parent, POEquality, PSRight, null, writer);
				leftText + opStr + rightText;
			case TERelNullEq(inner, negated):
				var parent = PrecedenceTable.lookup(TTTypeScript, POEquality);
				var opStr = negated ? " != null" : " == null";
				var innerText = printExprWithParent(inner, parent, POEquality, PSLeft, null, writer);
				innerText + opStr;
			case TETemplateLit(parts, exprs):
				var out = "`";
				var i = 0;
				while (i < parts.length) {
					out = out + escapeTemplatePart(parts[i]);
					if (i < exprs.length) {
						out = out + "${" + printExprInner(exprs[i], writer) + "}";
					}
					i = i + 1;
				}
				out + "`";
			case TEMathFround(inner):
				"Math.fround(" + printExprInner(inner, writer) + ")";
			case TEInstanceOf(left, right):
				"(" + printExprInner(left, writer) + " instanceof " + printExprInner(right, writer) + ")";
			case TEIncDec(operand, isInc, isPostfix):
				var opStr = isInc ? "++" : "--";
				var opExpr = printExprInner(operand, writer);
				isPostfix ? (opExpr + opStr) : (opStr + opExpr);
		};
	}

	static function joinExprs(
		exprs:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>>,
		writer:Null<SourceWriter>
	):String {
		var parts:Array<String> = [];
		var i = 0;
		while (i < exprs.length) {
			parts.push(printExprInner(exprs[i], writer));
			i = i + 1;
		}
		return parts.join(", ");
	}

	static function escapeTemplatePart(part:String):String {
		var out = "";
		var i = 0;
		while (i < part.length) {
			var ch = part.charAt(i);
			if (ch == "\\") {
				out = out + "\\\\";
			} else if (ch == "`") {
				out = out + "\\`";
			} else if (ch == "\r") {
				out = out + "\\r";
			} else if (ch == "$" && i + 1 < part.length && part.charAt(i + 1) == "{") {
				out = out + "\\$";
			} else {
				out = out + ch;
			}
			i = i + 1;
		}
		return out;
	}

	static function exprPrecOp(expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>):PrecOp {
		return switch (expr.kind) {
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _) | EArrayLit(_) | ETupleLit(_) | ERecordLit(_, _):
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
					case TENonNullAssert(_) | TEOptionalChain(_, _) | TERuntimeHelperCall(_, _) | TEMathFround(_) | TEInstanceOf(_, _):
						POPostfix;
					case TEIncDec(_, _, isPostfix):
						isPostfix ? POPostfix : POUnary;
					case TETypeof(_):
						POUnary;
					case TEInlineObjectLit(_) | TETemplateLit(_, _):
						POAtomic;
					case TENullishCoalesce(_, _):
						PONullCoalesce;
					case TEStrictEq(_, _, _) | TERelNullEq(_, _):
						POEquality;
				};
		};
	}

	static function exprUnOp(expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>):Null<TUnOp> {
		return switch (expr.kind) {
			case EUnary(op, _): op;
			case _: null;
		};
	}

	static function isClosureOrBlockExpr(expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>):Bool {
		return switch (expr.kind) {
			case ELambda(_, _, _) | EBlockExpr(_, _): true;
			case _: false;
		};
	}

	static function isObjectLitExpr(expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>):Bool {
		return switch (expr.kind) {
			case ERecordLit(_, _): true;
			case EExt(TEInlineObjectLit(_)): true;
			case _: false;
		};
	}

	static function propagateHelpers(from:SourceWriter, to:Null<SourceWriter>):Void {
		if (to == null) {
			return;
		}
		var helpers = from.sortedHelpers();
		var i = 0;
		while (i < helpers.length) {
			to.requireHelper(helpers[i]);
			i = i + 1;
		}
		var imports = from.sortedImports();
		var j = 0;
		while (j < imports.length) {
			to.requireImport(imports[j]);
			j = j + 1;
		}
	}
}
