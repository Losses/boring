package beep;

import std.HashMap;
import beep.Ast;
import beep.Typer;
import beep.TyperRecords;

enum ArithSemantics {
	ASPanic;
	ASChecked;
	ASWrapping;
	ASSaturating;
}

enum ArithMethodKind {
	AMChecked;
	AMWrapping;
	AMSaturating;
	AMTrap;
}

enum ArithOp {
	AOAdd;
	AOSub;
	AOMul;
	AODiv;
	AORem;
	AONeg;
	AOAbs;
}

typedef ArithMethodSpec = {
	kind:ArithMethodKind,
	op:ArithOp,
	unary:Bool,
	returnsResult:Bool,
	methodName:String
}

/**
 * Pure Beep error model, propagation operator (?), forbidden-method checks,
 * entrypoint Display check, and panicking / checked / wrapping / saturating
 * arithmetic method rules.
 *
 * Strictly isolated from runtime execution, bytecode serialization, and TypeVm.
 */
class TyperEffects {
	public static function isFixedWidthInt(ty:BeepType, subst:HashMap<Int, BeepType>):Bool {
		return switch (Typer.resolve(ty, subst)) {
			case BTInt, BTInt8, BTInt16, BTInt64, BTUInt8, BTUInt16, BTUInt32, BTUInt64:
				true;
			default:
				false;
		};
	}

	public static function isUnsignedInt(ty:BeepType, subst:HashMap<Int, BeepType>):Bool {
		return switch (Typer.resolve(ty, subst)) {
			case BTUInt8, BTUInt16, BTUInt32, BTUInt64:
				true;
			default:
				false;
		};
	}

	public static function isCheckedArithReceiver(ty:BeepType, subst:HashMap<Int, BeepType>):Bool {
		return switch (Typer.resolve(ty, subst)) {
			case BTInt, BTInt8, BTInt16, BTInt64, BTUInt8, BTUInt16, BTUInt32, BTUInt64, BTDecimal:
				true;
			default:
				false;
		};
	}

	/**
	 * Default +, -, *, /, % on fixed-width integers (Int8..64, UInt8..64, Int == Int32)
	 * and Decimal trap via panic (never entering $fault).
	 */
	public static function classifyBinaryArithSemantics(
		op:BinOp,
		operandTy:BeepType,
		subst:HashMap<Int, BeepType>
	):Null<ArithSemantics> {
		if (!isCheckedArithReceiver(operandTy, subst)) return null;
		return switch (op) {
			case OpAdd, OpSub, OpMul, OpDiv, OpMod:
				ASPanic;
			default:
				null;
		};
	}

	/**
	 * Default unary - on fixed-width integers (including -Int32.min) and Decimal
	 * traps via panic (never entering $fault).
	 */
	public static function classifyUnaryArithSemantics(
		op:UnOp,
		operandTy:BeepType,
		subst:HashMap<Int, BeepType>
	):Null<ArithSemantics> {
		if (!isCheckedArithReceiver(operandTy, subst)) return null;
		return switch (op) {
			case UNeg:
				ASPanic;
			default:
				null;
		};
	}

	public static function isForbiddenUnwrapMethod(name:String):Bool {
		return name == "unwrap" || name == "expect";
	}

	public static function rejectForbiddenUnwrap(
		name:String,
		span:Span,
		errors:Array<BeepTypeError>
	):Void {
		errors.push({
			kind: TEForbiddenUnwrap,
			message: "method '" + name + "' is permanently forbidden in Beep; use '?', 'match', or 'let-else' instead",
			span: span
		});
	}

	public static function isForbiddenCheckedBlockCall(
		callee:Expr,
		args:Array<NamedOrPosArg>
	):Bool {
		return switch (callee) {
			case EIdent(name, _) if (name == "checked" && args.length == 1):
				switch (args[0].value) {
					case EBlock(_, _, _): true;
					default: false;
				}
			default:
				false;
		};
	}

	public static function rejectForbiddenCheckedBlock(
		span:Span,
		errors:Array<BeepTypeError>
	):Void {
		errors.push({
			kind: TEForbiddenCheckedBlock,
			message: "checked block syntax is permanently removed; use .checkedAdd, .checkedSub, .checkedMul, .checkedDiv, .checkedRem, .checkedNeg, or .checkedAbs returning Result<T, ArithErr>",
			span: span
		});
	}

	public static function isEntrypointFn(fn:FnDecl):Bool {
		return fn.name == "main" || TyperRecords.hasAttr(fn.attrs, "test");
	}

	public static function isResultType(ty:BeepType, subst:HashMap<Int, BeepType>):Bool {
		return switch (Typer.resolve(ty, subst)) {
			case BTNamed(_, name, args) if (name == "Result" && args.length == 2): true;
			default: false;
		};
	}

	public static function isOptionType(ty:BeepType, subst:HashMap<Int, BeepType>):Bool {
		return switch (Typer.resolve(ty, subst)) {
			case BTNamed(_, name, args) if (name == "Option" && args.length == 1): true;
			default: false;
		};
	}

	public static function lookupArithMethod(name:String):Null<ArithMethodSpec> {
		return switch (name) {
			case "checkedAdd": { kind: AMChecked, op: AOAdd, unary: false, returnsResult: true, methodName: name };
			case "checkedSub": { kind: AMChecked, op: AOSub, unary: false, returnsResult: true, methodName: name };
			case "checkedMul": { kind: AMChecked, op: AOMul, unary: false, returnsResult: true, methodName: name };
			case "checkedDiv": { kind: AMChecked, op: AODiv, unary: false, returnsResult: true, methodName: name };
			case "checkedRem": { kind: AMChecked, op: AORem, unary: false, returnsResult: true, methodName: name };
			case "checkedNeg": { kind: AMChecked, op: AONeg, unary: true, returnsResult: true, methodName: name };
			case "checkedAbs": { kind: AMChecked, op: AOAbs, unary: true, returnsResult: true, methodName: name };
			case "wrappingAdd": { kind: AMWrapping, op: AOAdd, unary: false, returnsResult: false, methodName: name };
			case "wrappingSub": { kind: AMWrapping, op: AOSub, unary: false, returnsResult: false, methodName: name };
			case "wrappingMul": { kind: AMWrapping, op: AOMul, unary: false, returnsResult: false, methodName: name };
			case "wrappingDiv": { kind: AMWrapping, op: AODiv, unary: false, returnsResult: false, methodName: name };
			case "wrappingRem": { kind: AMWrapping, op: AORem, unary: false, returnsResult: false, methodName: name };
			case "wrappingNeg": { kind: AMWrapping, op: AONeg, unary: true, returnsResult: false, methodName: name };
			case "saturatingAdd": { kind: AMSaturating, op: AOAdd, unary: false, returnsResult: false, methodName: name };
			case "saturatingSub": { kind: AMSaturating, op: AOSub, unary: false, returnsResult: false, methodName: name };
			case "saturatingMul": { kind: AMSaturating, op: AOMul, unary: false, returnsResult: false, methodName: name };
			case "abs": { kind: AMTrap, op: AOAbs, unary: true, returnsResult: false, methodName: name };
			default: null;
		};
	}

	/**
	 * Type-check postfix '?' propagation on Result<T, E> or Option<T>.
	 * Returns the unwrapped Ok/Some payload type, or null if invalid / deferred type var.
	 */
	public static function checkPropagation(
		operandTy:BeepType,
		currentRetTy:BeepType,
		subst:HashMap<Int, BeepType>,
		span:Span,
		errors:Array<BeepTypeError>,
		unifyErrFn:BeepType->BeepType->Span->Bool
	):Null<BeepType> {
		var opRes = Typer.resolve(operandTy, subst);
		var retRes = Typer.resolve(currentRetTy, subst);
		return switch (opRes) {
			case BTNamed(_, name, args) if (name == "Result" && args.length == 2):
				var okTy = args[0];
				var errTy = args[1];
				switch (retRes) {
					case BTNamed(_, rName, rArgs) if (rName == "Result" && rArgs.length == 2):
						unifyErrFn(errTy, rArgs[1], span);
					default:
						errors.push({
							kind: TEInvalidPropagationContext,
							message: "operator '?' on Result requires enclosing function to return Result, got " + Typer.typeToString(retRes, subst),
							span: span
						});
				}
				okTy;
			case BTNamed(_, name, args) if (name == "Option" && args.length == 1):
				var innerTy = args[0];
				switch (retRes) {
					case BTNamed(_, rName, rArgs) if (rName == "Option" && rArgs.length == 1):
					default:
						errors.push({
							kind: TEInvalidPropagationContext,
							message: "operator '?' on Option requires enclosing function to return Option, got " + Typer.typeToString(retRes, subst),
							span: span
						});
				}
				innerTy;
			case BTVar(_):
				null;
			default:
				errors.push({
					kind: TEInvalidPropagationOperand,
					message: "operator '?' requires Result<T, E> or Option<T>, got " + Typer.typeToString(opRes, subst),
					span: span
				});
				null;
		};
	}

	/**
	 * Verify that main and @test fn returning Result<_, E> have an error type E
	 * implementing Display.
	 */
	public static function checkEntrypointReturn(
		fn:FnDecl,
		retTy:BeepType,
		subst:HashMap<Int, BeepType>,
		hasDisplayFn:BeepType->Bool,
		errors:Array<BeepTypeError>
	):Void {
		if (!isEntrypointFn(fn)) return;
		var retRes = Typer.resolve(retTy, subst);
		switch (retRes) {
			case BTNamed(_, name, args) if (name == "Result" && args.length == 2):
				var errTy = Typer.resolve(args[1], subst);
				if (!hasDisplayFn(errTy)) {
					errors.push({
						kind: TEMissingDisplayForEntrypoint,
						message: "entrypoint '" + fn.name + "' returns Result with error type " + Typer.typeToString(errTy, subst) + " that does not implement Display",
						span: fn.span
					});
				}
			default:
		}
	}

	/**
	 * Compute the return type of an arithmetic method (.checked*, .wrapping*, .saturating*, .abs)
	 * and validate receiver & arity.
	 */
	public static function checkArithMethod(
		spec:ArithMethodSpec,
		receiverTy:BeepType,
		argCount:Int,
		subst:HashMap<Int, BeepType>,
		span:Span,
		errors:Array<BeepTypeError>
	):BeepType {
		var recv = Typer.resolve(receiverTy, subst);
		var isVar = switch (recv) {
			case BTVar(_): true;
			default: false;
		};
		if (!isVar && !isCheckedArithReceiver(recv, subst)) {
			errors.push({
				kind: TEInvalidArithMethod,
				message: "method '" + spec.methodName + "' requires a fixed-width integer (Int8..64, UInt8..64, Int) or Decimal receiver, got " + Typer.typeToString(recv, subst),
				span: span
			});
		} else if (!isVar && recv == BTDecimal && spec.kind != AMChecked) {
			errors.push({
				kind: TEInvalidArithMethod,
				message: "method '" + spec.methodName + "' is not supported on Decimal; Decimal only allows .checked* arithmetic methods",
				span: span
			});
		} else if (!isVar && isUnsignedInt(recv, subst) && (spec.op == AONeg || spec.op == AOAbs)) {
			errors.push({
				kind: TEInvalidArithMethod,
				message: "method '" + spec.methodName + "' is not supported on unsigned integer type " + Typer.typeToString(recv, subst),
				span: span
			});
		}
		var expectedArity = spec.unary ? 0 : 1;
		if (argCount != expectedArity) {
			errors.push({
				kind: TEArgArityMismatch,
				message: "method '" + spec.methodName + "' expects " + expectedArity + " argument(s), got " + argCount,
				span: span
			});
		}
		if (spec.returnsResult) {
			return BTNamed("", "Result", [recv, BTNamed("", "ArithErr", [])]);
		}
		return recv;
	}

	/**
	 * Determine whether panic(msg) is called directly (unrecoverable trap, never enters $fault).
	 */
	public static function isPanicCall(callee:Expr):Bool {
		return switch (callee) {
			case EIdent(name, _): name == "panic";
			default: false;
		};
	}

	/**
	 * Panic is a built-in diverging expression returning Never and never enters $fault.
	 */
	public static function checkPanicCall(
		args:Array<NamedOrPosArg>,
		span:Span,
		errors:Array<BeepTypeError>
	):BeepType {
		if (args.length != 1) {
			errors.push({
				kind: TEArgArityMismatch,
				message: "panic expects 1 message argument, got " + args.length,
				span: span
			});
		}
		return BTNever;
	}

	/**
	 * True when a binary operator on fixed-width integers or Decimal lowers
	 * with panicking overflow/div-by-zero semantics (never entering $fault).
	 */
	public static function isPanicArithBinOp(op:BinOp):Bool {
		return switch (op) {
			case OpAdd, OpSub, OpMul, OpDiv, OpMod: true;
			default: false;
		};
	}

	/**
	 * True when a declaration carries an @on async port handler attribute.
	 */
	public static function isAsyncOnHandler(attrs:Array<Attr>):Bool {
		return TyperRecords.hasAttr(attrs, "on");
	}
}
