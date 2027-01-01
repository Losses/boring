package brbr.targets.kotlin.ast;

import brbr.printer.PrecedenceTable;
import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.kotlin.KotlinEmitOrigin;
import brbr.targets.kotlin.ast.KotlinExt;
import brbr.targets.kotlin.ast.KotlinPrinterStmt;
import brbr.targets.kotlin.ast.KotlinPrinterType;

class KotlinPrinterExpr {
	public static var activeRawIntArrayOwner:Null<String> = null;
	public static var activeRawIntArrayFields:Null<Map<String, Bool>> = null;

	static function tryRewriteRawIntArrayRef(expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):Null<String> {
		var fields = activeRawIntArrayFields;
		if (fields == null) {
			return null;
		}
		return switch (expr.kind) {
			case EIdent(name) if (fields.exists(name)):
				"__raw_" + name;
			case EQualifiedIdent(owner, name) if (activeRawIntArrayOwner != null && owner == activeRawIntArrayOwner && fields.exists(name)):
				owner + ".__raw_" + name;
			case EField(recv, name) if (activeRawIntArrayOwner != null && fields.exists(name)):
				switch (recv.kind) {
					case EIdent(owner) if (owner == activeRawIntArrayOwner):
						owner + ".__raw_" + name;
					case _: null;
				}
			case _: null;
		};
	}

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
				var isNullableRecv = switch (recv.ty) {
					case TTyNullable(_): true;
					case _: false;
				};
				var isNullableCallRecv = isNullableRecv && switch (recv.kind) {
					case ECall(_, _): true;
					case _: false;
				};
				var isNullableOuter = switch (e.ty) {
					case TTyNullable(_): true;
					case _: false;
				};
				var sep = if (isSafeCallChain(recv) || (name == "ordinal" && isNullableRecv)) {
					"?.";
				} else if (isNullableCallRecv || (name == "size" && isNullableRecv)) {
					if (isNullableOuter) {
						"?.";
					} else {
						KotlinEmitOrigin.recordPending("!!", "Receiver", "MaybeAbsent", false);
						"!!.";
					}
				} else {
					".";
				};
				if (name == "size" || name == "length") {
					var rawRef = tryRewriteRawIntArrayRef(recv);
					if (rawRef != null) {
						rawRef + "." + name;
					} else {
						printExpr(recv, postfixPrec, POPostfix, PSReceiver, null) + sep + name;
					}
				} else {
					printExpr(recv, postfixPrec, POPostfix, PSReceiver, null) + sep + name;
				}
			case EIndex(recv, index):
				var rawIdxRef = tryRewriteRawIntArrayRef(recv);
				if (rawIdxRef != null) {
					rawIdxRef + "[" + printExprRoot(index) + "]";
				} else {
					var recvStr = printExpr(recv, postfixPrec, POPostfix, PSReceiver, null);
					var recvTyStr = KotlinPrinterType.printType(recv.ty);
					if (recvTyStr.length > 0 && recvTyStr.charCodeAt(recvTyStr.length - 1) == 63) {
						KotlinEmitOrigin.recordPending("!!", "Receiver", "MaybeAbsent", false);
						recvStr = recvStr + "!!";
					}
					var idxExpr = recvStr + "[" + printExprRoot(index) + "]";
					var isMapIdxOption = (switch (e.ty) {
						case TTyNamed("Option" | "std.Option", _): true;
						case _: false;
					}) && (switch (recv.ty) {
						case TTyNamed("Map" | "MutMap" | "HashMap" | "MutableMap" | "LinkedHashMap" | "std.Map", _): true;
						case TTyNullable(TTyNamed("Map" | "MutMap" | "HashMap" | "MutableMap" | "LinkedHashMap" | "std.Map", _)): true;
						case _: false;
					});
					isMapIdxOption ? ("(" + idxExpr + "?.let { Option.Some(it) } ?: Option.None)") : idxExpr;
				}
			case ECall(target, args):
				var argStrs = printArgList(args);
				switch (target) {
					case TCTFreeFunc(name, moduleName):
						var callee = (moduleName != null && moduleName.length > 0) ? moduleName + "." + name : name;
						callee + "(" + argStrs + ")";
					case TCTMethod(recv, name):
						var sep = isSafeCallChain(recv) ? "?." : ".";
						var recvStr = printExpr(recv, postfixPrec, POPostfix, PSReceiver, null);
						switch (recv.kind) {
							case ELit(TLInt(raw, _, _)) if (StringTools.startsWith(raw, "-")):
								recvStr = "(" + recvStr + ")";
							case _:
						}
						var isSortedSize = name == "size" && args.length == 0 && (switch (recv.ty) {
							case TTyNamed(_, n, _) | TTyNullable(TTyNamed(_, n, _)):
								n == "SortedMap" || n == "SortedSet" || n == "SortedMapTable" || n == "SortedSetTable" || n == "SortedMapBuilder" || n == "SortedSetBuilder" || n == "SortedMapTableBuilder" || n == "SortedSetTableBuilder";
							case _: false;
						});
						if (isSortedSize) {
							recvStr + sep + "size";
						} else if (args.length == 1) {
							switch (args[0].kind) {
								case ELambda(lParams, _, lBody) if (lParams.length == 0):
									recvStr + sep + name + " " + printLambda(lParams, lBody);
								case _:
									var baseCall = recvStr + sep + name + "(" + argStrs + ")";
									var isMapGetOption = name == "get" && (switch (e.ty) {
										case TTyNamed("Option" | "std.Option", _): true;
										case _: false;
									}) && (switch (recv.ty) {
										case TTyNamed("Map" | "MutMap" | "HashMap" | "MutableMap" | "LinkedHashMap" | "std.Map", _): true;
										case TTyNullable(TTyNamed("Map" | "MutMap" | "HashMap" | "MutableMap" | "LinkedHashMap" | "std.Map", _)): true;
										case _: false;
									});
									isMapGetOption ? ("(" + baseCall + "?.let { Option.Some(it) } ?: Option.None)") : baseCall;
							}
						} else {
							recvStr + sep + name + "(" + argStrs + ")";
						}
					case TCTStaticMethod(typeName, name):
						if (typeName == "Int32Array" && name == "of") {
							"intArrayOf(" + argStrs + ")";
						} else if (typeName == "Float32Array" && name == "of") {
							"floatArrayOf(" + argStrs + ")";
						} else if (typeName == "Set" && name == "new" && args.length == 0) {
							"mutableSetOf()";
						} else if (typeName == "Map" && name == "new" && args.length == 0) {
							"mutableMapOf()";
						} else if (typeName == "EnumRecord" && name == "decodeAs") {
							var taStr = if (e.ty != null) {
								switch (e.ty) {
									case TTyResult(t0, _): "<" + KotlinPrinterType.printType(t0) + ">";
									case TTyNamed(_, _, [t0, _]): "<" + KotlinPrinterType.printType(t0) + ">";
									case _: "<Any?>";
								}
							} else {
								"<Any?>";
							};
							typeName + "." + name + taStr + "(" + argStrs + ")";
						} else {
							typeName + "." + name + "(" + argStrs + ")";
						}
					case TCTClosure(callee):
						var calleeStr = printExpr(callee, postfixPrec, POPostfix, PSCallee, null);
						var isNullableFn = switch (callee.ty) {
							case TTyNullable(TTyFn(_, _)): true;
							case _: false;
						};
						if (isNullableFn) calleeStr + "!!.invoke(" + argStrs + ")" else calleeStr + "(" + argStrs + ")";
					case TCTNew(typeName, typeArgs):
						var tArgsStr = printTypeArgs(typeArgs);
						typeName + tArgsStr + "(" + argStrs + ")";
				}
			case EUnary(op, operand):
				switch (op) {
					case TUBitNot:
						printExpr(operand, postfixPrec, POPostfix, PSReceiver, null) + ".inv()";
					case TUNeg:
						var innerStr = printExpr(operand, unaryPrec, POUnary, PSOperand, TUNeg);
						var isPosIntMinMag = switch (operand.kind) {
							case ELit(TLInt("2147483648", _, _)): true;
							case _: innerStr == "2147483648";
						};
						if (isPosIntMinMag) {
							"Int.MIN_VALUE";
						} else if (StringTools.endsWith(innerStr, ".toUInt()")) {
							"(-" + innerStr.substr(0, innerStr.length - 9) + ").toUInt()";
						} else if (StringTools.startsWith(innerStr, "-")) {
							"-(" + innerStr + ")";
						} else {
							"-" + innerStr;
						}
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
				var opStr = printBinOp(op);
				var lTyStr = KotlinPrinterType.printType(left.ty);
				var rTyStr = KotlinPrinterType.printType(right.ty);
				if (op == TBBoolAnd || op == TBBoolOr) {
					if (lTyStr == "Boolean?") {
						lStr = "(" + lStr + " == true)";
					}
					if (rTyStr == "Boolean?") {
						rStr = "(" + rStr + " == true)";
					}
				} else if (op == TBAdd || op == TBSub || op == TBMul || op == TBDiv || op == TBMod) {
					if (isNullableFloatTy(left.ty)) {
						var lZero = lTyStr == "Float?" ? "0.0f" : "0.0";
						lStr = "(" + lStr + " ?: " + lZero + ")";
					}
					if (isNullableFloatTy(right.ty)) {
						var rZero = rTyStr == "Float?" ? "0.0f" : "0.0";
						rStr = "(" + rStr + " ?: " + rZero + ")";
					}
				} else if (op == TBUShr && (lTyStr == "UInt" || lTyStr == "ULong")) {
					opStr = "shr";
				} else if (op == TBBitAnd || op == TBBitOr || op == TBBitXor) {
					if (lTyStr == "UInt" && (rTyStr == "Int" || rTyStr == "Short" || rTyStr == "Byte")) {
						rStr = "(" + rStr + ").toUInt()";
					} else if (rTyStr == "UInt" && (lTyStr == "Int" || lTyStr == "Short" || lTyStr == "Byte")) {
						lStr = "(" + lStr + ").toUInt()";
					}
				} else if (op == TBEq || op == TBNotEq) {
					if (lTyStr == "UInt" && (rTyStr == "Int" || rTyStr == "Short" || rTyStr == "Byte")) {
						rStr = "(" + rStr + ").toUInt()";
					} else if (rTyStr == "UInt" && (lTyStr == "Int" || lTyStr == "Short" || lTyStr == "Byte")) {
						lStr = "(" + lStr + ").toUInt()";
					} else if ((lTyStr == "UShort" || lTyStr == "UByte") && (rTyStr == "Int" || rTyStr == "Short" || rTyStr == "Byte")) {
						lStr = "(" + lStr + ").toInt()";
					} else if ((rTyStr == "UShort" || rTyStr == "UByte") && (lTyStr == "Int" || lTyStr == "Short" || lTyStr == "Byte")) {
						rStr = "(" + rStr + ").toInt()";
					}
				}
				lStr + " " + opStr + " " + rStr;
			case EArrayLit(elems):
				var isReadOnly = switch (e.ty) {
					case TTyArray(_, ro): ro;
					case _: false;
				};
				var elemFloatSuffix:Null<String> = switch (e.ty) {
					case TTyArray(et, _):
						switch (KotlinPrinterType.printType(et)) {
							case "Float": ".0f";
							case "Double": ".0";
							case _: null;
						}
					case _: null;
				};
				var fnName = isReadOnly ? "listOf" : "mutableListOf";
				if (elems.length == 1 && printExprRoot(elems[0]) == "Unit") {
					fnName + "()";
				} else if (elemFloatSuffix != null) {
					var parts:Array<String> = [];
					for (el in elems) {
						parts.push(coerceIntLitToFloatStr(el, printExprRoot(el), elemFloatSuffix));
					}
					fnName + "(" + parts.join(", ") + ")";
				} else {
					fnName + "(" + printArgList(elems) + ")";
				}
			case ETupleLit(elems):
				switch (elems.length) {
					case 0: "Unit";
					case 1: printExprRoot(elems[0]);
					case 2: "Pair(" + printExprRoot(elems[0]) + ", " + printExprRoot(elems[1]) + ")";
					case 3: "Triple(" + printExprRoot(elems[0]) + ", " + printExprRoot(elems[1]) + ", " + printExprRoot(elems[2]) + ")";
					case _: "listOf(" + printArgList(elems) + ")";
				}
			case ERecordLit(typeName, fields):
				if (typeName == "EnumRecord") {
					var entries:Array<String> = [];
					for (f in fields) {
						entries.push("listOf(\"" + f.name + "\", " + printExprRoot(f.value) + ")");
					}
					"EnumRecord.fromEntries(listOf(" + entries.join(", ") + "))";
				} else {
					var parts:Array<String> = [];
					for (f in fields) {
						parts.push(f.name + " = " + printExprRoot(f.value));
					}
					var prefix = typeName != null ? typeName : "";
					prefix + "(" + parts.join(", ") + ")";
				}
			case ECond(cond, thenExpr, elseExpr):
				var cStr = printExpr(cond, ternaryPrec, POTernary, PSCond, null);
				if (KotlinPrinterType.printType(cond.ty) == "Boolean?") {
					cStr = "(" + cStr + ") == true";
				}
				var tStr = printExprRoot(thenExpr);
				var eStr = printExprRoot(elseExpr);
				var tIsFloat = isFloatExprTy(thenExpr.ty);
				var eIsFloat = isFloatExprTy(elseExpr.ty);
				if (tIsFloat && !eIsFloat) {
					var suf = KotlinPrinterType.printType(thenExpr.ty) == "Float" ? ".0f" : ".0";
					switch (elseExpr.kind) {
						case ELit(TLInt(raw, _, _)): eStr = raw + suf;
						case _:
					}
				} else if (eIsFloat && !tIsFloat) {
					var suf = KotlinPrinterType.printType(elseExpr.ty) == "Float" ? ".0f" : ".0";
					switch (thenExpr.kind) {
						case ELit(TLInt(raw, _, _)): tStr = raw + suf;
						case _:
					}
				}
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
				printBlockExpr(stmts, tail, e.ty);
			case EExt(ext):
				printExtExpr(ext, postfixPrec, elvisPrec, checkPrec, e.ty);
		};
	}

	static function isSafeCallChain(e:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):Bool {
		return switch (e.kind) {
			case EExt(KESafeCall(_, _)): true;
			case EField(inner, _): isSafeCallChain(inner);
			case ECall(TCTMethod(inner, _), _): isSafeCallChain(inner);
			case _: false;
		};
	}

	static function isFloatExprTy(ty:TType<KotlinTyExt>):Bool {
		return switch (ty) {
			case TTyFloat(_, _): true;
			case _: false;
		};
	}

	static function isNullableFloatTy(ty:TType<KotlinTyExt>):Bool {
		return switch (ty) {
			case TTyNullable(TTyFloat(_, _)): true;
			case _: false;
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
			var usedNames:Map<String, Int> = new Map();
			for (p in params) {
				var baseName = p.name;
				var count = usedNames.exists(baseName) ? usedNames.get(baseName) : 0;
				usedNames.set(baseName, count + 1);
				var emitName = count == 0 ? baseName : (baseName + Std.string(count + 1));
				pParts.push(emitName + ": " + KotlinPrinterType.printFnParamType(p.ty));
			}
			header = pParts.join(", ") + " -> ";
		}
		return switch (body) {
			case TLBExpr(expr):
				var needsLabel = exprHasDirectReturn(expr);
				var label = needsLabel ? "boring_fn" : null;
				var prevLabel = KotlinPrinterStmt.activeReturnLabel;
				KotlinPrinterStmt.activeReturnLabel = label;
				var exprStr = printExprRoot(expr);
				KotlinPrinterStmt.activeReturnLabel = prevLabel;
				(needsLabel ? (label + "@{ ") : "{ ") + header + exprStr + " }";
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
			case SIf(cond, thenBody, elseBody, _):
				exprHasDirectReturn(cond) || stmtsHaveDirectReturn(thenBody) || (elseBody != null && stmtsHaveDirectReturn(elseBody));
			case SWhile(cond, body, _) | SDoWhile(body, cond, _):
				exprHasDirectReturn(cond) || stmtsHaveDirectReturn(body);
			case SForIter(_, iter, body, _):
				exprHasDirectReturn(iter) || stmtsHaveDirectReturn(body);
			case SForRange(_, start, end, _, body, _):
				exprHasDirectReturn(start) || exprHasDirectReturn(end) || stmtsHaveDirectReturn(body);
			case SBlock(body, _):
				stmtsHaveDirectReturn(body);
			case SSwitch(subject, cases, defaultBody, _):
				var found = exprHasDirectReturn(subject) || (defaultBody != null && stmtsHaveDirectReturn(defaultBody));
				if (!found) {
					for (c in cases) {
						if ((c.guard != null && exprHasDirectReturn(c.guard)) || stmtsHaveDirectReturn(c.body)) {
							found = true;
							break;
						}
					}
				}
				found;
			case STryCatch(tryBody, _, _, catchBody, finallyBody, _):
				stmtsHaveDirectReturn(tryBody) || stmtsHaveDirectReturn(catchBody) || (finallyBody != null && stmtsHaveDirectReturn(finallyBody));
			case SExpr(e, _):
				exprHasDirectReturn(e);
			case SLocal(_, _, _, init, _):
				init != null && exprHasDirectReturn(init);
			case SAssign(target, _, value, _):
				exprHasDirectReturn(target) || exprHasDirectReturn(value);
			case SThrow(value, _):
				exprHasDirectReturn(value);
			case SExt(ext):
				switch (ext) {
					case KSSmartCastGuard(_, _, body):
						stmtsHaveDirectReturn(body);
					case KSDeclStorage(_, _, init, _, _, _):
						init != null && exprHasDirectReturn(init);
				}
			case _: false;
		};
	}

	static function exprHasDirectReturn(e:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):Bool {
		return switch (e.kind) {
			case ELambda(_, _, _):
				false;
			case EBlockExpr(stmts, tail):
				stmtsHaveDirectReturn(stmts) || (tail != null && exprHasDirectReturn(tail));
			case ECond(cond, thenExpr, elseExpr):
				exprHasDirectReturn(cond) || exprHasDirectReturn(thenExpr) || exprHasDirectReturn(elseExpr);
			case ECall(target, args):
				var found = switch (target) {
					case TCTMethod(recv, _): exprHasDirectReturn(recv);
					case TCTClosure(callee): exprHasDirectReturn(callee);
					case _: false;
				};
				if (!found) {
					for (a in args) {
						if (exprHasDirectReturn(a)) {
							found = true;
							break;
						}
					}
				}
				found;
			case EBinary(_, left, right):
				exprHasDirectReturn(left) || exprHasDirectReturn(right);
			case EUnary(_, operand):
				exprHasDirectReturn(operand);
			case EField(recv, _):
				exprHasDirectReturn(recv);
			case EIndex(recv, index):
				exprHasDirectReturn(recv) || exprHasDirectReturn(index);
			case ECast(inner, _, _):
				exprHasDirectReturn(inner);
			case EArrayLit(elems) | ETupleLit(elems):
				var found = false;
				for (el in elems) {
					if (exprHasDirectReturn(el)) {
						found = true;
						break;
					}
				}
				found;
			case ERecordLit(_, fields):
				var found = false;
				for (f in fields) {
					if (exprHasDirectReturn(f.value)) {
						found = true;
						break;
					}
				}
				found;
			case EExt(ext):
				switch (ext) {
					case KESafeCall(recv, _):
						exprHasDirectReturn(recv);
					case KEElvis(left, right):
						exprHasDirectReturn(left) || exprHasDirectReturn(right);
					case KENotNull(inner) | KEIsCheck(inner, _, _):
						exprHasDirectReturn(inner);
					case KEArrayGet(recv, index):
						exprHasDirectReturn(recv) || exprHasDirectReturn(index);
					case KELabeledCall(recv, _, args):
						var found = recv != null && exprHasDirectReturn(recv);
						if (!found) {
							for (a in args) {
								if (exprHasDirectReturn(a.value)) {
									found = true;
									break;
								}
							}
						}
						found;
					case KEWhenExpr(subject, branches, elseExpr):
						var found = (subject != null && exprHasDirectReturn(subject)) || (elseExpr != null && exprHasDirectReturn(elseExpr));
						if (!found) {
							for (b in branches) {
								if (exprHasDirectReturn(b.value)) {
									found = true;
									break;
								}
								switch (b.cond) {
									case KWCExpr(ce) if (exprHasDirectReturn(ce)):
										found = true;
										break;
									case KWCIn(rc, _) if (exprHasDirectReturn(rc)):
										found = true;
										break;
									case _:
								}
							}
						}
						found;
					case KEClassRef(_):
						false;
				}
			case _:
				false;
		};
	}

	static function printBlockExpr(
		stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		tail:Null<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		exprTy:TType<KotlinTyExt>
	):String {
		var w = new SourceWriter("    ");
		w.writeln("run {");
		var prevLabel = KotlinPrinterStmt.activeReturnLabel;
		var prevInRun = KotlinPrinterStmt.inRunBlockExpr;
		KotlinPrinterStmt.inRunBlockExpr = true;
		if (tail == null && KotlinPrinterStmt.activeReturnType != null) {
			var exprTyStr = KotlinPrinterType.printType(exprTy);
			if (exprTyStr != "Unit" && exprTyStr != "Nothing" && exprTyStr != KotlinPrinterStmt.activeReturnType) {
				KotlinPrinterStmt.activeReturnLabel = "run";
			}
		}
		w.withIndent(function() {
			KotlinPrinterStmt.printStmts(w, stmts);
			if (tail != null) {
				w.writeln(printExprRoot(tail));
			}
		});
		KotlinPrinterStmt.activeReturnLabel = prevLabel;
		KotlinPrinterStmt.inRunBlockExpr = prevInRun;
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
		checkPrec:PrecEntry,
		?outerTy:TType<KotlinTyExt>
	):String {
		return switch (ext) {
			case KESafeCall(recv, member):
				printExpr(recv, postfixPrec, POPostfix, PSReceiver, null) + "?." + member;
			case KEElvis(left, right):
				var lStr = printExpr(left, elvisPrec, PONullCoalesce, PSLeft, null);
				var rStr = printExpr(right, elvisPrec, PONullCoalesce, PSRight, null);
				var lTyStr = KotlinPrinterType.printType(left.ty);
				if (isNullableFloatTy(left.ty) || lTyStr == "Double?" || lTyStr == "Double") {
					rStr = coerceIntLitToFloatStr(right, rStr, ".0");
				} else if (lTyStr == "Float?" || lTyStr == "Float") {
					rStr = coerceIntLitToFloatStr(right, rStr, ".0f");
				}
				lStr + " ?: " + rStr;
			case KENotNull(inner):
				var innerStr = printExpr(inner, postfixPrec, POPostfix, PSReceiver, null);
				KotlinEmitOrigin.recordPending("!!", "NotNull", "MaybeAbsent", false);
				innerStr + "!!";
			case KEIsCheck(inner, target, negated):
				var op = negated ? " !is " : " is ";
				var innerStr = printExpr(inner, checkPrec, POTypeCheck, PSLeft, null);
				var widenForIs = switch (inner.kind) {
					case EField(_, "instance") | EQualifiedIdent(_, "instance") | ECall(TCTNew(_, _), _): true;
					case _: false;
				};
				if (widenForIs) {
					innerStr = "(" + innerStr + " as Any)";
				}
				innerStr + op + KotlinPrinterType.printType(target);
			case KEWhenExpr(subject, branches, elseExpr):
				var hasFloatBranch = elseExpr != null && (isFloatExprTy(elseExpr.ty) || isNullableFloatTy(elseExpr.ty));
				var hasF32Branch = elseExpr != null && switch (elseExpr.ty) {
					case TTyFloat(32, _) | TTyNullable(TTyFloat(32, _)): true;
					case _: false;
				};
				if (!hasFloatBranch || !hasF32Branch) {
					for (b in branches) {
						if (isFloatExprTy(b.value.ty) || isNullableFloatTy(b.value.ty)) {
							hasFloatBranch = true;
							switch (b.value.ty) {
								case TTyFloat(32, _) | TTyNullable(TTyFloat(32, _)): hasF32Branch = true;
								case _:
							}
						}
					}
				}
				var floatSuffix = hasF32Branch ? ".0f" : ".0";
				var w = new SourceWriter("    ");
				var hoistedVarSubj = false;
				if (subject != null) {
					var subjStr = printExprRoot(subject);
					if (subjStr.indexOf("var ") >= 0 && subjStr.indexOf("run {") >= 0) {
						hoistedVarSubj = true;
						w.writeln("run {");
						w.indent();
						w.writeln("val __when_subj = " + subjStr);
						w.writeln("when (__when_subj) {");
					} else {
						w.writeln("when (" + subjStr + ") {");
					}
				} else {
					w.writeln("when {");
				}
				w.withIndent(function() {
					for (b in branches) {
						var vStr = printExprRoot(b.value);
						if (hasFloatBranch) {
							vStr = coerceIntLitToFloatStr(b.value, vStr, floatSuffix);
						}
						w.writeln(printWhenCond(b.cond) + " -> " + vStr);
					}
					if (elseExpr != null) {
						var eStr = printExprRoot(elseExpr);
						if (hasFloatBranch) {
							eStr = coerceIntLitToFloatStr(elseExpr, eStr, floatSuffix);
						}
						w.writeln("else -> " + eStr);
					}
				});
				if (hoistedVarSubj) {
					w.writeln("}");
					w.dedent();
					w.write("}");
				} else {
					w.write("}");
				}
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
				var rawGetRef = tryRewriteRawIntArrayRef(recv);
				if (rawGetRef != null) {
					rawGetRef + "[" + printExprRoot(index) + "]";
				} else {
					var recvStr = printExpr(recv, postfixPrec, POPostfix, PSReceiver, null);
					var recvTyStr = KotlinPrinterType.printType(recv.ty);
					if (recvTyStr.length > 0 && recvTyStr.charCodeAt(recvTyStr.length - 1) == 63) {
						KotlinEmitOrigin.recordPending("!!", "Receiver", "MaybeAbsent", false);
						recvStr = recvStr + "!!";
					}
					var idxExpr = recvStr + "[" + printExprRoot(index) + "]";
					var isMapGetOption = (outerTy != null && switch (outerTy) {
						case TTyNamed("Option" | "std.Option", _): true;
						case _: false;
					}) && (switch (recv.ty) {
						case TTyNamed("Map" | "MutMap" | "HashMap" | "MutableMap" | "LinkedHashMap" | "std.Map", _): true;
						case TTyNullable(TTyNamed("Map" | "MutMap" | "HashMap" | "MutableMap" | "LinkedHashMap" | "std.Map", _)): true;
						case _: false;
					});
					isMapGetOption ? ("(" + idxExpr + "?.let { Option.Some(it) } ?: Option.None)") : idxExpr;
				}
		};
	}

	static function coerceIntLitToFloatStr(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		fallback:String,
		suffix:String
	):String {
		return switch (expr.kind) {
			case ELit(TLInt(raw, _, _)): raw + suffix;
			case EUnary(TUNeg, inner):
				switch (inner.kind) {
					case ELit(TLInt(raw, _, _)): "-" + raw + suffix;
					case _: fallback;
				}
			case _: fallback;
		};
	}
}
