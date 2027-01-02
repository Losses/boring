package brbr.targets.swift.ast;

import brbr.printer.PrecedenceTable;
import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.swift.ast.SwiftExt;

class SwiftPrinterExpr {
	public static function printRootExpr(e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):String {
		var rootPrec = PrecedenceTable.lookup(TTSwift, POClosureOrBlock);
		return printExpr(e, rootPrec, null, PSRoot, null);
	}

	public static function printExpr(
		e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		?parentPrec:PrecEntry,
		?parentOp:Null<PrecOp>,
		?side:PrintSide,
		?parentUnOp:Null<TUnOp>
	):String {
		var effectiveParent = parentPrec == null ? PrecedenceTable.lookup(TTSwift, POClosureOrBlock) : parentPrec;
		var effectiveSide = side == null ? PSRoot : side;
		var childOp = exprPrecOp(e);
		var childPrec = PrecedenceTable.lookup(TTSwift, childOp);
		var childUnOp = exprUnOp(e);
		var isClosureOrBlock = exprIsClosureOrBlock(e);
		var isStructLit = exprIsStructLit(e);
		var raw = printExprRaw(e, childPrec, childOp);
		var isTryOnNonRoot = switch (e.kind) {
			case EExt(SETryExpr(_, _)): effectiveSide == PSRight || effectiveSide == PSLeft;
			case _: false;
		};
		var wrap = isTryOnNonRoot || PrecedenceTable.needsParens(
			TTSwift,
			effectiveParent,
			parentOp,
			childPrec,
			childOp,
			effectiveSide,
			isClosureOrBlock,
			isStructLit,
			false,
			parentUnOp,
			childUnOp
		);
		return wrap ? "(" + raw + ")" : raw;
	}

	public static function printCallTarget(target:TCallTarget<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):String {
		return switch (target) {
			case TCTFreeFunc(name, moduleName):
				if (moduleName != null && moduleName.length > 0) {
					moduleName + "." + name;
				} else {
					name;
				}
			case TCTMethod(recv, name):
				var postfixPrec = PrecedenceTable.lookup(TTSwift, POPostfix);
				printExpr(recv, postfixPrec, POPostfix, PSReceiver, null) + "." + name;
			case TCTStaticMethod(typeName, name):
				typeName + "." + name;
			case TCTClosure(callee):
				var postfixPrec = PrecedenceTable.lookup(TTSwift, POPostfix);
				printExpr(callee, postfixPrec, POPostfix, PSCallee, null);
			case TCTNew(typeName, typeArgs):
				if (typeArgs.length == 0) {
					typeName;
				} else {
					var buf = new StringBuf();
					buf.add(typeName);
					buf.add("<");
					var i = 0;
					while (i < typeArgs.length) {
						if (i > 0) {
							buf.add(", ");
						}
						buf.add(SwiftPrinterType.printType(typeArgs[i]));
						i = i + 1;
					}
					buf.add(">");
					buf.toString();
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
			case TBUShr: throw "SwiftPrinterExpr.printBinOp: TBUShr must be lowered to boringUShr before printing";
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

	public static function u32LitFromSignedStr(s:String):Null<String> {
		var parsed = Std.parseInt(s);
		if (parsed == null || parsed >= 0) {
			return null;
		}
		var u:Float = 4294967296.0 + parsed;
		return Std.string(Math.floor(u));
	}

	public static function printLit(lit:TLit):String {
		return switch (lit) {
			case TLInt(value, _, _):
				value;
			case TLFloat(canonicalText, _):
				canonicalText;
			case TLBool(value):
				value ? "true" : "false";
			case TLString(value):
				"\"" + escapeString(value) + "\"";
			case TLChar(codePoint):
				"UnicodeScalar(" + Std.string(codePoint) + ")!";
			case TLNull:
				"nil";
		};
	}

	public static function escapeString(value:String):String {
		var buf = new StringBuf();
		var i = 0;
		while (i < value.length) {
			var c = value.charCodeAt(i);
			if (c == 92) {
				buf.add("\\\\");
			} else if (c == 34) {
				buf.add("\\\"");
			} else if (c == 10) {
				buf.add("\\n");
			} else if (c == 13) {
				buf.add("\\r");
			} else if (c == 9) {
				buf.add("\\t");
			} else if (c != null && (c < 32 || c == 127)) {
				var hex = StringTools.hex(c, 2).toLowerCase();
				buf.add("\\u{" + hex + "}");
			} else {
				buf.add(value.charAt(i));
			}
			i = i + 1;
		}
		return buf.toString();
	}

	static function printExprRaw(
		e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		selfPrec:PrecEntry,
		selfOp:PrecOp
	):String {
		return switch (e.kind) {
			case ELit(lit):
				printLit(lit);
			case EIdent(name):
				name;
			case EQualifiedIdent(qualifier, name):
				qualifier + "." + name;
			case EField(recv, name):
				printExpr(recv, selfPrec, selfOp, PSReceiver, null) + "." + name;
			case EIndex(recv, index):
				var idxRes = printExpr(recv, selfPrec, selfOp, PSReceiver, null) + "[" + printRootExpr(index) + "]";
				var isSwiftI8 = e.ty != null && (switch (e.ty) {
					case TTyScalar(TSInt8): true;
					case _: false;
				});
				var isBytesRecv = recv.ty != null && (switch (recv.ty) {
					case TTyScalar(TSBytes) | TTyNullable(TTyScalar(TSBytes)): true;
					case _: false;
				});
				(isSwiftI8 && isBytesRecv) ? "Int8(bitPattern: " + idxRes + ")" : idxRes;
			case ECall(TCTStaticMethod("StringTools", "hex"), args) if (args.length == 1 || args.length == 2):
				var argStr = printRootExpr(args[0]);
				var argTy = args[0].ty != null ? SwiftPrinterType.printType(args[0].ty) : "Int32";
				var unsignedVal = switch (argTy) {
					case "Int64": "UInt64(bitPattern: " + argStr + ")";
					case "UInt32", "UInt64": argStr;
					case "UInt16", "UInt8": "UInt32(" + argStr + ")";
					case "Int16", "Int8": "UInt32(bitPattern: Int32(" + argStr + "))";
					case "Int": "UInt(bitPattern: " + argStr + ")";
					case "UInt": argStr;
					case _: "UInt32(bitPattern: " + argStr + ")";
				};
				var base = "String(" + unsignedVal + ", radix: 16, uppercase: true)";
				if (args.length == 1) {
					base;
				} else {
					var isZero = switch (args[1].kind) {
						case ELit(TLInt("0", _, _)): true;
						case _: false;
					};
					if (isZero) {
						base;
					} else {
						"({ var s = " + base + "; let __len = Int(" + printRootExpr(args[1]) + "); while s.count < __len { s = \"0\" + s }; return s })()";
					}
				}
			case ECall(target, args):
				var calleeStr = printCallTarget(target);
				var isNullableFn = switch (target) {
					case TCTClosure(callee):
						switch (callee.kind) {
							case EExt(SEOptionalChain(_, _)): false;
							case EField(recv, _):
								var isValueContainerMethod = switch (recv.ty) {
									case TTyArray(_, _) | TTyScalar(TSString) | TTyNullable(TTyArray(_, _)) | TTyNullable(TTyScalar(TSString)): true;
									case _: false;
								};
								if (isValueContainerMethod) {
									false;
								} else {
									switch (callee.ty) {
										case TTyNullable(TTyFn(_, _)): true;
										case _: false;
									};
								}
							case _:
								switch (callee.ty) {
									case TTyNullable(TTyFn(_, _)): true;
									case _: false;
								};
						};
					case _: false;
				};
				(isNullableFn && !StringTools.endsWith(calleeStr, "!") ? calleeStr + "!" : calleeStr) + "(" + joinArgs(args) + ")";
			case EUnary(op, operand):
				var opStr = printUnOp(op);
				var innerStr = printExpr(operand, selfPrec, selfOp, PSOperand, op);
				if (opStr == "-" && StringTools.startsWith(innerStr, "-")) {
					"-(" + innerStr + ")";
				} else {
					opStr + innerStr;
				}
			case EBinary(TBUShr, left, right):
				"boringUShr(" + printRootExpr(left) + ", " + printRootExpr(right) + ")";
			case EBinary(op, left, right):
				var leftText = printExpr(left, selfPrec, selfOp, PSLeft, null);
				var rightText = printExpr(right, selfPrec, selfOp, PSRight, null);
				if (op == TBEq || op == TBNotEq || op == TBLt || op == TBLtEq || op == TBGt || op == TBGtEq) {
					var lIsInt32 = switch (left.ty) { case TTyScalar(TSInt32): true; case _: false; };
					var rIsInt32 = switch (right.ty) { case TTyScalar(TSInt32): true; case _: false; };
					var lFloatTy = switch (left.ty) { case TTyFloat(32, _): "Float"; case TTyFloat(64, _): "Double"; case _: null; };
					var rFloatTy = switch (right.ty) { case TTyFloat(32, _): "Float"; case TTyFloat(64, _): "Double"; case _: null; };
					if (lIsInt32 && rFloatTy != null) {
						leftText = rFloatTy + "(" + leftText + ")";
					} else if (lFloatTy != null && rIsInt32) {
						rightText = lFloatTy + "(" + rightText + ")";
					}
				}
				if (op == TBBitXor || op == TBBitOr || op == TBBitAnd) {
					var lIsU32 = switch (left.ty) {
						case TTyScalar(TSUInt32) | TTyNamed(_, "UInt32", _): true;
						case _: false;
					};
					var rIsU32 = switch (right.ty) {
						case TTyScalar(TSUInt32) | TTyNamed(_, "UInt32", _): true;
						case _: false;
					};
					if (lIsU32 && !rIsU32) {
						var u32Rhs:Null<String> = switch (right.kind) {
							case ELit(TLInt(v, _, _)): u32LitFromSignedStr(v);
							case _: null;
						};
						if (u32Rhs != null) {
							rightText = u32Rhs;
						} else if (StringTools.startsWith(rightText, "IntOps.from(")) {
							rightText = "UInt32(bitPattern: " + rightText + ")";
						}
					} else if (rIsU32 && !lIsU32) {
						var u32Lhs:Null<String> = switch (left.kind) {
							case ELit(TLInt(v, _, _)): u32LitFromSignedStr(v);
							case _: null;
						};
						if (u32Lhs != null) {
							leftText = u32Lhs;
						} else if (StringTools.startsWith(leftText, "IntOps.from(")) {
							leftText = "UInt32(bitPattern: " + leftText + ")";
						}
					}
				}
				var printedBin = leftText
					+ " "
					+ printBinOp(op)
					+ " "
					+ rightText;
				if ((op == TBBoolAnd || op == TBBoolOr) && exprHasDirectThrow(right)) {
					"(try (" + printedBin + "))";
				} else {
					printedBin;
				}
			case EArrayLit(elems):
				"[" + joinArgs(elems) + "]";
			case ETupleLit(elems):
				"(" + joinArgs(elems) + ")";
			case ERecordLit(typeName, fields):
				printRecordLit(typeName, fields);
			case ECond(cond, thenExpr, elseExpr):
				printExpr(cond, selfPrec, selfOp, PSLeft, null)
					+ " ? "
					+ printExpr(thenExpr, selfPrec, selfOp, PSArg, null)
					+ " : "
					+ printExpr(elseExpr, selfPrec, selfOp, PSRight, null);
			case ECast(expr, targetType, castKind):
				var kw = switch (castKind) {
					case TCNumeric | TCUpcast | TCTypeAssert: "as";
					case TCSafeCast: "as?";
					case TCDowncast | TCForceCast: "as!";
				};
				printExpr(expr, selfPrec, selfOp, PSLeft, null)
					+ " "
					+ kw
					+ " "
					+ SwiftPrinterType.printType(targetType);
			case ELambda(params, retType, body):
				printLambda(params, retType, body);
			case EBlockExpr(stmts, tail):
				printBlockExpr(stmts, tail, e.ty);
			case EExt(ext):
				printExprExt(ext, selfPrec, selfOp);
		};
	}

	static function printExprExt(
		ext:SwiftExprExt,
		selfPrec:PrecEntry,
		selfOp:PrecOp
	):String {
		return switch (ext) {
			case SELabeledCall(callee, args):
				var hasTrailing = args.length > 0 && args[args.length - 1].label == null && switch (args[args.length - 1].value.kind) {
					case EExt(SESwiftClosure(_, _, _, _)): true;
					case _: false;
				};
				var limit = hasTrailing ? args.length - 1 : args.length;
				var buf = new StringBuf();
				buf.add(printCallTarget(callee));
				buf.add("(");
				var i = 0;
				while (i < limit) {
					if (i > 0) {
						buf.add(", ");
					}
					var a = args[i];
					if (a.label != null) {
						buf.add(a.label);
						buf.add(": ");
					}
					buf.add(printRootExpr(a.value));
					i = i + 1;
				}
				buf.add(")");
				if (hasTrailing) {
					buf.add(" ");
					buf.add(printRootExpr(args[args.length - 1].value));
				}
				buf.toString();
			case SETryExpr(kind, inner):
				var kw = switch (kind) {
					case STKTrying: "try ";
					case STKOptional: "try? ";
					case STKForce: "try! ";
				};
				kw + printExpr(inner, selfPrec, selfOp, PSOperand, null);
			case SEInOut(inner):
				"&" + printExpr(inner, selfPrec, selfOp, PSOperand, null);
			case SEForceUnwrap(inner):
				var printed = printExpr(inner, selfPrec, selfOp, PSReceiver, null);
				if (containsOptionalChain(inner)) "(" + printed + ")!" else printed + "!";
			case SEOptionalChain(recv, member):
				printExpr(recv, selfPrec, selfOp, PSReceiver, null) + "?." + member;
			case SENilCoalesce(left, right):
				var printedNil = printExpr(left, selfPrec, selfOp, PSLeft, null)
					+ " ?? "
					+ printExpr(right, selfPrec, selfOp, PSRight, null);
				if (exprHasDirectThrow(right)) {
					"(try (" + printedNil + "))";
				} else {
					printedNil;
				}
			case SEIsCheck(inner, target):
				printExpr(inner, selfPrec, selfOp, PSLeft, null)
					+ " is "
					+ SwiftPrinterType.printType(target);
			case SESwiftClosure(params, retType, _, body):
				printSwiftClosure(params, retType, body);
			case SEStringInterp(parts, exprs):
				var buf = new StringBuf();
				buf.add("\"");
				var i = 0;
				while (i < parts.length) {
					buf.add(escapeString(parts[i]));
					if (i < exprs.length) {
						buf.add("\\(");
						buf.add(printRootExpr(exprs[i]));
						buf.add(")");
					}
					i = i + 1;
				}
				buf.add("\"");
				buf.toString();
		};
	}

	static function printRecordLit(
		typeName:Null<String>,
		fields:Array<{name:String, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>
	):String {
		var buf = new StringBuf();
		if (typeName != null && typeName.length > 0) {
			buf.add(typeName);
			buf.add("(");
			var i = 0;
			while (i < fields.length) {
				if (i > 0) {
					buf.add(", ");
				}
				buf.add(fields[i].name);
				buf.add(": ");
				buf.add(printRootExpr(fields[i].value));
				i = i + 1;
			}
			buf.add(")");
		} else {
			buf.add("[");
			if (fields.length == 0) {
				buf.add(":");
			} else {
				var i = 0;
				while (i < fields.length) {
					if (i > 0) {
						buf.add(", ");
					}
					buf.add("\"");
					buf.add(escapeString(fields[i].name));
					buf.add("\": ");
					buf.add(printRootExpr(fields[i].value));
					i = i + 1;
				}
			}
			buf.add("]");
		}
		return buf.toString();
	}

	static function printLambda(
		params:Array<TParam<SwiftTyExt>>,
		retType:TType<SwiftTyExt>,
		body:TLambdaBody<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):String {
		var w = new SourceWriter("  ");
		w.write("{ ");
		if (params.length > 0) {
			w.write("(");
			w.write(formatClosureParams(params));
			w.write(") -> ");
			w.write(SwiftPrinterType.printType(retType));
			w.write(" in ");
		}
		switch (body) {
			case TLBExpr(expr):
				w.write(printRootExpr(expr));
				w.write(" }");
			case TLBBlock(stmts):
				if (stmts.length == 0) {
					w.write("}");
				} else {
					w.newline();
					w.withIndent(function() {
						SwiftPrinterStmt.withFreshLoopScope(function() {
							SwiftPrinterStmt.printStmts(w, stmts);
						});
					});
					w.write("}");
				}
		}
		return w.finish();
	}

	static function printSwiftClosure(
		params:Array<TParam<SwiftTyExt>>,
		retType:Null<TType<SwiftTyExt>>,
		body:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>
	):String {
		var w = new SourceWriter("  ");
		w.write("{");
		if (params.length > 0 || retType != null) {
			w.write(" (");
			w.write(formatClosureParams(params));
			w.write(")");
			if (retType != null) {
				w.write(" -> ");
				w.write(SwiftPrinterType.printType(retType));
			}
			w.write(" in");
		}
		if (body.length == 0) {
			w.write(" }");
		} else {
			w.newline();
			w.withIndent(function() {
				SwiftPrinterStmt.withFreshLoopScope(function() {
					SwiftPrinterStmt.printStmts(w, body);
				});
			});
			w.write("}");
		}
		return w.finish();
	}

	static function isConcreteBlockRetType(ty:Null<TType<SwiftTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyScalar(TSVoid): false;
			case TTyNamed(_, name, _) if (name == "Any" || name == "Void" || name == "Dynamic"): false;
			case _:
				var printed = SwiftPrinterType.printType(ty);
				printed != "Any" && printed != "Void" && printed.length > 0;
		};
	}

	static function exprHasDirectThrow(e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (e.kind) {
			case EBlockExpr(stmts, tail): blockHasDirectThrow(stmts) || (tail != null && exprHasDirectThrow(tail));
			case EUnary(_, operand): exprHasDirectThrow(operand);
			case EBinary(_, left, right): exprHasDirectThrow(left) || exprHasDirectThrow(right);
			case ECond(c, t, f): exprHasDirectThrow(c) || exprHasDirectThrow(t) || exprHasDirectThrow(f);
			case ECast(inner, _, _): exprHasDirectThrow(inner);
			case EField(recv, _): exprHasDirectThrow(recv);
			case EIndex(recv, idx): exprHasDirectThrow(recv) || exprHasDirectThrow(idx);
			case ECall(target, args):
				var tThrows = switch (target) {
					case TCTMethod(recv, _): exprHasDirectThrow(recv);
					case TCTClosure(callee): exprHasDirectThrow(callee);
					case _: false;
				};
				if (tThrows) return true;
				for (a in args) if (exprHasDirectThrow(a)) return true;
				false;
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) if (exprHasDirectThrow(el)) return true;
				false;
			case ERecordLit(_, fields):
				for (f in fields) if (exprHasDirectThrow(f.value)) return true;
				false;
			case EExt(SELabeledCall(callee, args)):
				var tThrows = switch (callee) {
					case TCTMethod(recv, _): exprHasDirectThrow(recv);
					case TCTClosure(c): exprHasDirectThrow(c);
					case _: false;
				};
				if (tThrows) return true;
				for (a in args) if (exprHasDirectThrow(a.value)) return true;
				false;
			case EExt(SETryExpr(_, _)):
				true;
			case EExt(SEForceUnwrap(inner) | SEOptionalChain(inner, _) | SEIsCheck(inner, _) | SEInOut(inner)):
				exprHasDirectThrow(inner);
			case EExt(SENilCoalesce(l, r)): exprHasDirectThrow(l) || exprHasDirectThrow(r);
			case EExt(SEStringInterp(_, exprs)):
				for (ex in exprs) if (exprHasDirectThrow(ex)) return true;
				false;
			case _: false;
		};
	}

	static function blockHasDirectThrow(stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>):Bool {
		var i = 0;
		while (i < stmts.length) {
			switch (stmts[i]) {
				case SThrow(_, _): return true;
				case SExpr(e, _):
					if (exprHasDirectThrow(e)) return true;
				case SLocal(_, _, _, init, _):
					if (init != null && exprHasDirectThrow(init)) return true;
				case SAssign(target, _, value, _):
					if (exprHasDirectThrow(target) || exprHasDirectThrow(value)) return true;
				case SReturn(value, _):
					if (value != null && exprHasDirectThrow(value)) return true;
				case SIf(cond, tBody, eBody, _):
					if (exprHasDirectThrow(cond)) return true;
					if (blockHasDirectThrow(tBody)) return true;
					if (eBody != null && blockHasDirectThrow(eBody)) return true;
				case SWhile(cond, body, _):
					if (exprHasDirectThrow(cond)) return true;
					if (blockHasDirectThrow(body)) return true;
				case SDoWhile(body, cond, _):
					if (blockHasDirectThrow(body)) return true;
					if (exprHasDirectThrow(cond)) return true;
				case SForIter(_, iter, body, _):
					if (exprHasDirectThrow(iter)) return true;
					if (blockHasDirectThrow(body)) return true;
				case SForRange(_, start, end, _, body, _):
					if (exprHasDirectThrow(start) || exprHasDirectThrow(end)) return true;
					if (blockHasDirectThrow(body)) return true;
				case SBlock(body, _):
					if (blockHasDirectThrow(body)) return true;
				case SSwitch(subject, arms, defArm, _):
					if (exprHasDirectThrow(subject)) return true;
					for (a in arms) {
						if (a.guard != null && exprHasDirectThrow(a.guard)) return true;
						if (blockHasDirectThrow(a.body)) return true;
					}
					if (defArm != null && blockHasDirectThrow(defArm)) return true;
				case SExt(SSGuardLet(bindings, elseBody)):
					for (b in bindings) if (exprHasDirectThrow(b.value)) return true;
					if (blockHasDirectThrow(elseBody)) return true;
				case SExt(SSIfLet(bindings, thenBody, elseBody)):
					for (b in bindings) if (exprHasDirectThrow(b.value)) return true;
					if (blockHasDirectThrow(thenBody)) return true;
					if (elseBody != null && blockHasDirectThrow(elseBody)) return true;
				case STryCatch(tryBody, _, catchType, catchBody, finallyBody, _):
					if (catchType != null && blockHasDirectThrow(tryBody)) return true;
					if (blockHasDirectThrow(catchBody)) return true;
					if (finallyBody != null && blockHasDirectThrow(finallyBody)) return true;
				case SExt(SSDoCatchTyped(doBody, clauses)):
					var hasCatchAll = false;
					for (cl in clauses) {
						switch (cl) {
							case SCCWildcard(body) | SCCBind(_, body):
								hasCatchAll = true;
								if (blockHasDirectThrow(body)) return true;
							case SCCType(_, _, body) | SCCEnum(_, _, _, body):
								if (blockHasDirectThrow(body)) return true;
						}
					}
					if (!hasCatchAll && blockHasDirectThrow(doBody)) return true;
				case SExt(SSDefer(body)):
					if (blockHasDirectThrow(body)) return true;
				case _:
			}
			i = i + 1;
		}
		return false;
	}

	static function printBlockExpr(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		tail:Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		retTy:Null<TType<SwiftTyExt>> = null
	):String {
		var isSingleExprBlock = tail == null && stmts.length == 1 && switch (stmts[0]) {
			case SExpr(_, _): true;
			case _: false;
		};
		var throwsBlock = blockHasDirectThrow(stmts) || (tail != null && exprHasDirectThrow(tail));
		var w = new SourceWriter("  ");
		if (throwsBlock) {
			w.write("(try ");
		}
		if (!isSingleExprBlock && isConcreteBlockRetType(retTy)) {
			var throwsKw = throwsBlock ? "throws " : "";
			w.writeln("{ () " + throwsKw + "-> " + SwiftPrinterType.printType(retTy) + " in");
		} else {
			w.writeln("{");
		}
		w.withIndent(function() {
			if (tail != null) {
				SwiftPrinterStmt.printStmts(w, stmts);
				var tailIsFatal = switch (tail.kind) {
					case ECall(TCTFreeFunc("fatalError", _), _): true;
					case EExt(SELabeledCall(TCTFreeFunc("fatalError", _), _)): true;
					case _: false;
				};
				if (stmts.length > 0 && !tailIsFatal) {
					w.write("return ");
				}
				w.writeln(printRootExpr(tail));
			} else if (stmts.length > 1) {
				var last = stmts[stmts.length - 1];
				switch (last) {
					case SExpr(e, _) if (!isVoidExpr(e)):
						var head = stmts.slice(0, stmts.length - 1);
						SwiftPrinterStmt.printStmts(w, head);
						var isFatal = switch (e.kind) {
							case ECall(TCTFreeFunc("fatalError", _), _): true;
							case EExt(SELabeledCall(TCTFreeFunc("fatalError", _), _)): true;
							case _: false;
						};
						if (!isFatal) {
							w.write("return ");
						}
						w.writeln(printRootExpr(e));
					case SExpr({kind: EBlockExpr(innerStmts, innerTail)}, _) if (isConcreteBlockRetType(retTy)):
						var head = stmts.slice(0, stmts.length - 1);
						SwiftPrinterStmt.printStmts(w, head);
						w.write("return ");
						w.writeln(printBlockExpr(innerStmts, innerTail, retTy));
					case SBlock(innerStmts, _) if (isConcreteBlockRetType(retTy)):
						var head = stmts.slice(0, stmts.length - 1);
						SwiftPrinterStmt.printStmts(w, head);
						w.write("return ");
						w.writeln(printBlockExpr(innerStmts, null, retTy));
					case SSwitch(_, _, _, _) | SIf(_, _, _, _) if (isConcreteBlockRetType(retTy)):
						var head = stmts.slice(0, stmts.length - 1);
						SwiftPrinterStmt.printStmts(w, head);
						SwiftPrinterStmt.printStmt(w, last, true);
						if (!SwiftPrinterStmt.blockAlwaysTerminates([last]) && switch (retTy) {
							case TTyNullable(_): true;
							case _: false;
						}) {
							w.writeln("return nil");
						}
					case _:
						SwiftPrinterStmt.printStmts(w, stmts);
				}
			} else if (isConcreteBlockRetType(retTy)) {
				SwiftPrinterStmt.printStmts(w, stmts, true);
			} else {
				SwiftPrinterStmt.printStmts(w, stmts);
			}
		});
		w.write(throwsBlock ? "}())" : "}()");
		return w.finish();
	}

	static function isVoidExpr(e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (e.ty) {
			case TTyScalar(TSVoid): true;
			case _: false;
		};
	}

	static function formatClosureParams(params:Array<TParam<SwiftTyExt>>):String {
		var buf = new StringBuf();
		var i = 0;
		while (i < params.length) {
			if (i > 0) {
				buf.add(", ");
			}
			var p = params[i];
			buf.add(p.name);
			buf.add(": ");
			if (p.isInout) {
				buf.add("inout ");
			}
			buf.add(SwiftPrinterType.printFnParamType(p.ty));
			i = i + 1;
		}
		return buf.toString();
	}

	static function joinArgs(args:Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>):String {
		var buf = new StringBuf();
		var i = 0;
		while (i < args.length) {
			if (i > 0) {
				buf.add(", ");
			}
			buf.add(printRootExpr(args[i]));
			i = i + 1;
		}
		return buf.toString();
	}

	static function exprPrecOp(e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):PrecOp {
		return switch (e.kind) {
			case ELit(_) | EIdent(_) | EArrayLit(_) | ETupleLit(_) | ERecordLit(_, _):
				POAtomic;
			case EQualifiedIdent(_, _) | EField(_, _) | EIndex(_, _) | ECall(_, _):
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
					case SELabeledCall(_, _) | SEForceUnwrap(_) | SEOptionalChain(_, _):
						POPostfix;
					case SETryExpr(_, _) | SEInOut(_):
						POUnary;
					case SENilCoalesce(_, _):
						PONullCoalesce;
					case SEIsCheck(_, _):
						POTypeCheck;
					case SESwiftClosure(_, _, _, _):
						POClosureOrBlock;
					case SEStringInterp(_, _):
						POAtomic;
				};
		};
	}

	static function exprUnOp(e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Null<TUnOp> {
		return switch (e.kind) {
			case EUnary(op, _): op;
			case _: null;
		};
	}

	static function exprIsClosureOrBlock(e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (e.kind) {
			case ELambda(_, _, _) | EBlockExpr(_, _): true;
			case EExt(SESwiftClosure(_, _, _, _)): true;
			case _: false;
		};
	}

	static function exprIsStructLit(e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (e.kind) {
			case ERecordLit(typeName, _): typeName != null;
			case _: false;
		};
	}

	static function containsOptionalChain(e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (e.kind) {
			case EExt(SEOptionalChain(_, _)): true;
			case EField(recv, _): containsOptionalChain(recv);
			case _: false;
		};
	}
}
