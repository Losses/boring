package beep;

import std.HashMap;
import beep.Ast;
import beep.Typer;

/**
 * Floating-point semantic role mirroring bir.IrTypes.FloatRole (v1 mixed).
 */
enum FloatRole {
	FRNone;
	FRValue;
	FRAccumulator;
	FRBits;
	FRWire;
	FRNumericHelper;
	FRIntToFloat;
}

/**
 * Transcendental math precision tier under Beep's numeric policy.
 */
enum MathTier {
	MTCoreMath;
	MTFastFdlibm;
	MTNativeLibm;
}

typedef FloatRoleEntry = {
	span:Span,
	role:FloatRole,
	storageType:String,
	computeType:String,
	note:String
}

typedef MathCallEntry = {
	span:Span,
	modulePath:String,
	fnName:String,
	tier:MathTier,
	maxUlpLabel:String
}

typedef CanonicalFloatKeyEntry = {
	span:Span,
	keyType:String,
	normalizeNegZero:Bool,
	canonicalQuietNan:Bool,
	policyId:String
}

typedef HostInt64AbiEntry = {
	span:Span,
	fnName:String,
	role:String,
	beepType:String,
	dartAbi:String
}

typedef NumericPolicySummary = {
	mode:String,
	allowFmaContraction:Bool,
	defaultMathTier:MathTier,
	dartInt64Abi:String,
	floatKeyPolicyId:String
}

/**
 * Pure Beep numeric policy checker (WU-14):
 *  - v1 mixed precision: Value = Float32 (f32), Accumulator = Float (f64)
 *  - explicit .toF32() single-narrowing writeback; .toF64() widening; .toBits()
 *  - exact FloatRole tags mirroring bir.IrTypes.FloatRole
 *  - zero FMA contraction (rejects fma / mulAdd / fusedMultiplyAdd)
 *  - std.math.* -> CORE-MATH (<= 0.5 ULP), Math.fast.* -> fdlibm (<= 2 ULP),
 *    Math.native.* -> platform libm (<= 1 ULP)
 *  - conflicting numeric literal suffix rejection
 *  - lossy implicit UInt32 -> Int sign-truncation rejection
 *  - canonical Float hash/eq marker (-0.0 -> 0, canonical quiet-NaN per P-23)
 *  - Dart @host Int64/UInt64 ABI pinned to fixnum.Int64
 *
 * Strictly isolated from beep.Vm / beep.BbcWriter / beep.VmExec / beep.TypeVm.
 */
class TyperNumerics {
	public static inline var FLOAT_KEY_POLICY_ID:String = "P-23";
	public static inline var DART_INT64_ABI:String = "fixnum.Int64";

	public static function defaultPolicy():NumericPolicySummary {
		return {
			mode: "v1 mixed",
			allowFmaContraction: false,
			defaultMathTier: MTCoreMath,
			dartInt64Abi: DART_INT64_ABI,
			floatKeyPolicyId: FLOAT_KEY_POLICY_ID
		};
	}

	public static function floatRoleName(role:FloatRole):String {
		return switch (role) {
			case FRNone: "FRNone";
			case FRValue: "FRValue";
			case FRAccumulator: "FRAccumulator";
			case FRBits: "FRBits";
			case FRWire: "FRWire";
			case FRNumericHelper: "FRNumericHelper";
			case FRIntToFloat: "FRIntToFloat";
		};
	}

	public static function mathTierName(tier:MathTier):String {
		return switch (tier) {
			case MTCoreMath: "CORE-MATH";
			case MTFastFdlibm: "fdlibm";
			case MTNativeLibm: "libm";
		};
	}

	public static function mathTierUlpLabel(tier:MathTier):String {
		return switch (tier) {
			case MTCoreMath: "<= 0.5 ULP";
			case MTFastFdlibm: "<= 2 ULP";
			case MTNativeLibm: "<= 1 ULP";
		};
	}

	public static function isFloatType(ty:BeepType, subst:HashMap<Int, BeepType>):Bool {
		return switch (Typer.resolve(ty, subst)) {
			case BTFloat, BTFloat32: true;
			default: false;
		};
	}

	public static function isInt64OrUInt64(ty:BeepType, subst:HashMap<Int, BeepType>):Bool {
		return switch (Typer.resolve(ty, subst)) {
			case BTInt64, BTUInt64: true;
			default: false;
		};
	}

	public static function isForbiddenFmaName(name:String):Bool {
		return name == "fma" || name == "mulAdd" || name == "fusedMultiplyAdd";
	}

	public static function rejectForbiddenFma(
		name:String,
		span:Span,
		errors:Array<BeepTypeError>
	):Void {
		errors.push({
			kind: TEForbiddenFma,
			message: "FMA contraction ('" + name + "') is forbidden across BeepVM and all 5 native targets",
			span: span
		});
	}

	public static function isTranscendentalMathFn(name:String):Bool {
		return switch (name) {
			case "sin", "cos", "tan",
				"asin", "acos", "atan", "atan2",
				"sinh", "cosh", "tanh",
				"asinh", "acosh", "atanh",
				"exp", "exp2", "expm1",
				"log", "log2", "log10", "log1p",
				"pow", "cbrt", "hypot":
				true;
			default:
				false;
		};
	}

	public static function mathFnArity(name:String):Int {
		return switch (name) {
			case "atan2", "pow", "hypot": 2;
			default: 1;
		};
	}

	public static function classifyMathCall(
		callee:Expr
	):Null<{ modulePath:String, fnName:String, tier:MathTier, isForbiddenFma:Bool }> {
		return switch (callee) {
			case EIdent(name, _) if (isForbiddenFmaName(name)):
				{ modulePath: "", fnName: name, tier: MTCoreMath, isForbiddenFma: true };
			case EField(EIdent(modName, _), fnName, _) if (modName == "Math" || modName == "math"):
				if (isForbiddenFmaName(fnName)) {
					{ modulePath: modName, fnName: fnName, tier: MTCoreMath, isForbiddenFma: true };
				} else if (isTranscendentalMathFn(fnName)) {
					{ modulePath: modName == "math" ? "std.math" : "Math", fnName: fnName, tier: MTCoreMath, isForbiddenFma: false };
				} else {
					null;
				}
			case EField(EField(EIdent(root, _), sub, _), fnName, _):
				if (root == "Math" && sub == "fast") {
					if (isForbiddenFmaName(fnName)) {
						{ modulePath: "Math.fast", fnName: fnName, tier: MTFastFdlibm, isForbiddenFma: true };
					} else if (isTranscendentalMathFn(fnName)) {
						{ modulePath: "Math.fast", fnName: fnName, tier: MTFastFdlibm, isForbiddenFma: false };
					} else {
						null;
					}
				} else if (root == "Math" && sub == "native") {
					if (isForbiddenFmaName(fnName)) {
						{ modulePath: "Math.native", fnName: fnName, tier: MTNativeLibm, isForbiddenFma: true };
					} else if (isTranscendentalMathFn(fnName)) {
						{ modulePath: "Math.native", fnName: fnName, tier: MTNativeLibm, isForbiddenFma: false };
					} else {
						null;
					}
				} else if (root == "std" && sub == "math") {
					if (isForbiddenFmaName(fnName)) {
						{ modulePath: "std.math", fnName: fnName, tier: MTCoreMath, isForbiddenFma: true };
					} else if (isTranscendentalMathFn(fnName)) {
						{ modulePath: "std.math", fnName: fnName, tier: MTCoreMath, isForbiddenFma: false };
					} else {
						null;
					}
				} else {
					null;
				}
			default:
				null;
		};
	}

	/**
	 * Validate an explicit numeric literal suffix against an expected concrete type.
	 * Returns true if a conflicting-suffix error was emitted.
	 */
	public static function checkNumericSuffix(
		expr:Expr,
		expectedTy:BeepType,
		subst:HashMap<Int, BeepType>,
		errors:Array<BeepTypeError>
	):Bool {
		var exp = Typer.resolve(expectedTy, subst);
		var isVar = switch (exp) {
			case BTVar(_): true;
			default: false;
		};
		if (isVar) return false;
		return switch (expr) {
			case EInt(raw, suffix, span):
				switch (suffix) {
					case SNone, SMs, SSec, STick, STicks:
						false;
					case SI64:
						if (exp != BTInt64) {
							errors.push({
								kind: TEConflictingNumericSuffix,
								message: "numeric literal '" + raw + "i64' conflicts with expected type " + Typer.typeToString(exp, subst),
								span: span
							});
							true;
						} else {
							false;
						}
					case SU64:
						if (exp != BTUInt64) {
							errors.push({
								kind: TEConflictingNumericSuffix,
								message: "numeric literal '" + raw + "u64' conflicts with expected type " + Typer.typeToString(exp, subst),
								span: span
							});
							true;
						} else {
							false;
						}
					case SF32:
						if (exp != BTFloat32) {
							errors.push({
								kind: TEConflictingNumericSuffix,
								message: "numeric literal '" + raw + "f32' conflicts with expected type " + Typer.typeToString(exp, subst),
								span: span
							});
							true;
						} else {
							false;
						}
					case SF64:
						if (exp != BTFloat) {
							errors.push({
								kind: TEConflictingNumericSuffix,
								message: "numeric literal '" + raw + "f64' conflicts with expected type " + Typer.typeToString(exp, subst),
								span: span
							});
							true;
						} else {
							false;
						}
					case SDecimal:
						if (exp != BTDecimal) {
							errors.push({
								kind: TEConflictingNumericSuffix,
								message: "numeric literal '" + raw + "d' conflicts with expected type " + Typer.typeToString(exp, subst),
								span: span
							});
							true;
						} else {
							false;
						}
				}
			case EFloat(raw, suffix, span):
				switch (suffix) {
					case SNone:
						false;
					case SF32:
						if (exp != BTFloat32) {
							errors.push({
								kind: TEConflictingNumericSuffix,
								message: "numeric literal '" + raw + "f32' conflicts with expected type " + Typer.typeToString(exp, subst),
								span: span
							});
							true;
						} else {
							false;
						}
					case SF64:
						if (exp != BTFloat) {
							errors.push({
								kind: TEConflictingNumericSuffix,
								message: "numeric literal '" + raw + "f64' conflicts with expected type " + Typer.typeToString(exp, subst),
								span: span
							});
							true;
						} else {
							false;
						}
					case SDecimal:
						if (exp != BTDecimal) {
							errors.push({
								kind: TEConflictingNumericSuffix,
								message: "numeric literal '" + raw + "d' conflicts with expected type " + Typer.typeToString(exp, subst),
								span: span
							});
							true;
						} else {
							false;
						}
					case SI64, SU64, SMs, SSec, STick, STicks:
						errors.push({
							kind: TEConflictingNumericSuffix,
							message: "float literal '" + raw + "' has invalid integer/unit suffix for expected type " + Typer.typeToString(exp, subst),
							span: span
						});
						true;
				}
			default:
				false;
		};
	}

	/**
	 * Enforce v1 mixed implicit Float -> Float32 narrowing ban and
	 * lossy implicit UInt32 -> Int sign-truncation ban.
	 * Returns true if a specific numeric diagnostic was emitted.
	 */
	public static function checkImplicitNumericConversion(
		actual:BeepType,
		expected:BeepType,
		subst:HashMap<Int, BeepType>,
		span:Span,
		errors:Array<BeepTypeError>
	):Bool {
		var a = Typer.resolve(actual, subst);
		var b = Typer.resolve(expected, subst);
		if (a == BTFloat && b == BTFloat32) {
			errors.push({
				kind: TEImplicitFloatNarrowing,
				message: "implicit Float (f64) -> Float32 (f32) narrowing is forbidden under v1 mixed policy; call .toF32() explicitly once at writeback",
				span: span
			});
			return true;
		}
		if (a == BTUInt32 && b == BTInt) {
			errors.push({
				kind: TELossyIntNarrowing,
				message: "implicit UInt32 -> Int (Int32) conversion is forbidden due to sign truncation",
				span: span
			});
			return true;
		}
		return false;
	}

	public static function isNumericConversionMethod(name:String):Bool {
		return name == "toF32" || name == "toF64" || name == "toBits";
	}

	public static function checkConversionMethod(
		name:String,
		recvTy:BeepType,
		argCount:Int,
		subst:HashMap<Int, BeepType>,
		span:Span,
		errors:Array<BeepTypeError>,
		floatRoles:Array<FloatRoleEntry>
	):Null<BeepType> {
		if (!isNumericConversionMethod(name)) return null;
		var recv = Typer.resolve(recvTy, subst);
		switch (recv) {
			case BTVar(_):
				return null;
			default:
		}
		if (argCount != 0) {
			errors.push({
				kind: TEArgArityMismatch,
				message: "method '" + name + "' expects 0 arguments, got " + argCount,
				span: span
			});
		}
		return switch (name) {
			case "toF32":
				if (recv == BTFloat) {
					floatRoles.push({
						span: span,
						role: FRValue,
						storageType: "f32",
						computeType: "f32",
						note: "explicit Narrow Accumulator(f64) -> Value(f32)"
					});
					BTFloat32;
				} else if (recv == BTFloat32) {
					floatRoles.push({
						span: span,
						role: FRValue,
						storageType: "f32",
						computeType: "f32",
						note: "Value(f32)"
					});
					BTFloat32;
				} else if (isIntLikeForFloatConvert(recv)) {
					floatRoles.push({
						span: span,
						role: FRIntToFloat,
						storageType: "f32",
						computeType: "f32",
						note: "Int -> Value(f32)"
					});
					BTFloat32;
				} else {
					errors.push({
						kind: TEInvalidOperator,
						message: "method 'toF32' requires Float, Float32, or integer receiver, got " + Typer.typeToString(recv, subst),
						span: span
					});
					BTFloat32;
				}
			case "toF64":
				if (recv == BTFloat32) {
					floatRoles.push({
						span: span,
						role: FRAccumulator,
						storageType: "f64",
						computeType: "f64",
						note: "explicit Widen Value(f32) -> Accumulator(f64)"
					});
					BTFloat;
				} else if (recv == BTFloat) {
					floatRoles.push({
						span: span,
						role: FRAccumulator,
						storageType: "f64",
						computeType: "f64",
						note: "Accumulator(f64)"
					});
					BTFloat;
				} else if (isIntLikeForFloatConvert(recv)) {
					floatRoles.push({
						span: span,
						role: FRIntToFloat,
						storageType: "f64",
						computeType: "f64",
						note: "Int -> Accumulator(f64)"
					});
					BTFloat;
				} else {
					errors.push({
						kind: TEInvalidOperator,
						message: "method 'toF64' requires Float32, Float, or integer receiver, got " + Typer.typeToString(recv, subst),
						span: span
					});
					BTFloat;
				}
			case "toBits":
				if (recv == BTFloat32) {
					floatRoles.push({
						span: span,
						role: FRBits,
						storageType: "u32",
						computeType: "u32",
						note: "bitcast f32 -> u32"
					});
					BTUInt32;
				} else if (recv == BTFloat) {
					floatRoles.push({
						span: span,
						role: FRBits,
						storageType: "u64",
						computeType: "u64",
						note: "bitcast f64 -> u64"
					});
					BTUInt64;
				} else {
					errors.push({
						kind: TEInvalidOperator,
						message: "method 'toBits' requires Float32 or Float receiver, got " + Typer.typeToString(recv, subst),
						span: span
					});
					BTUInt64;
				}
			default:
				null;
		};
	}

	static function isIntLikeForFloatConvert(ty:BeepType):Bool {
		return switch (ty) {
			case BTInt, BTInt8, BTInt16, BTInt64, BTUInt8, BTUInt16, BTUInt32, BTUInt64:
				true;
			default:
				false;
		};
	}

	public static function recordFloatStorageRole(
		ty:BeepType,
		subst:HashMap<Int, BeepType>,
		span:Span,
		note:String,
		floatRoles:Array<FloatRoleEntry>
	):Void {
		var r = Typer.resolve(ty, subst);
		if (r == BTFloat32) {
			floatRoles.push({
				span: span,
				role: FRValue,
				storageType: "f32",
				computeType: "f32",
				note: note
			});
		} else if (r == BTFloat) {
			floatRoles.push({
				span: span,
				role: FRAccumulator,
				storageType: "f64",
				computeType: "f64",
				note: note
			});
		}
	}

	public static function recordCanonicalFloatKeyIfNeeded(
		keyTy:BeepType,
		subst:HashMap<Int, BeepType>,
		span:Span,
		out:Array<CanonicalFloatKeyEntry>
	):Void {
		var r = Typer.resolve(keyTy, subst);
		if (r == BTFloat || r == BTFloat32) {
			out.push({
				span: span,
				keyType: r == BTFloat32 ? "Float32" : "Float",
				normalizeNegZero: true,
				canonicalQuietNan: true,
				policyId: FLOAT_KEY_POLICY_ID
			});
		}
	}

	public static function containsInt64OrUInt64(
		ty:BeepType,
		subst:HashMap<Int, BeepType>,
		modules:Null<HashMap<String, TypedModule>>,
		visited:HashMap<String, Bool>,
		depth:Int
	):Bool {
		if (depth > 16) return true;
		var resolved = Typer.resolve(ty, subst);
		return switch (resolved) {
			case BTInt64, BTUInt64:
				true;
			case BTNamed(modName, name, args):
				var i = 0;
				while (i < args.length) {
					if (containsInt64OrUInt64(args[i], subst, modules, visited, depth + 1)) return true;
					i = i + 1;
				}
				if (modules != null && modules.exists(modName)) {
					var tm = modules.get(modName);
					if (tm != null && tm.typeSchemes.exists(name)) {
						var key = modName + "." + name;
						if (!visited.exists(key)) {
							visited.set(key, true);
							var found = false;
							var ts = tm.typeSchemes.get(name);
							if (ts != null) {
								if (ts.isAlias && ts.aliasTarget != null) {
									if (containsInt64OrUInt64(ts.aliasTarget, subst, modules, visited, depth + 1)) found = true;
								}
								var fi = 0;
								while (!found && fi < ts.fields.length) {
									if (containsInt64OrUInt64(ts.fields[fi].ty, subst, modules, visited, depth + 1)) found = true;
									fi = fi + 1;
								}
								var vi = 0;
								while (!found && vi < ts.variants.length) {
									var v = ts.variants[vi];
									switch (v.payload) {
										case BVPUnit:
										case BVPTuple(types):
											var ti = 0;
											while (!found && ti < types.length) {
												if (containsInt64OrUInt64(types[ti], subst, modules, visited, depth + 1)) found = true;
												ti = ti + 1;
											}
										case BVPNamed(fields):
											var nfi = 0;
											while (!found && nfi < fields.length) {
												if (containsInt64OrUInt64(fields[nfi].ty, subst, modules, visited, depth + 1)) found = true;
												nfi = nfi + 1;
											}
									}
									vi = vi + 1;
								}
							}
							visited.remove(key);
							return found;
						}
					}
				}
				false;
			case BTTuple(items):
				var i = 0;
				while (i < items.length) {
					if (containsInt64OrUInt64(items[i], subst, modules, visited, depth + 1)) return true;
					i = i + 1;
				}
				false;
			case BTRecord(fields):
				var i = 0;
				while (i < fields.length) {
					if (containsInt64OrUInt64(fields[i].ty, subst, modules, visited, depth + 1)) return true;
					i = i + 1;
				}
				false;
			case BTFn(params, ret, _):
				var i = 0;
				while (i < params.length) {
					if (containsInt64OrUInt64(params[i], subst, modules, visited, depth + 1)) return true;
					i = i + 1;
				}
				containsInt64OrUInt64(ret, subst, modules, visited, depth + 1);
			case BTDyn(_, _, args):
				var i = 0;
				while (i < args.length) {
					if (containsInt64OrUInt64(args[i], subst, modules, visited, depth + 1)) return true;
					i = i + 1;
				}
				false;
			case BTInout(inner):
				containsInt64OrUInt64(inner, subst, modules, visited, depth + 1);
			case BTUnion(members):
				var i = 0;
				while (i < members.length) {
					if (containsInt64OrUInt64(members[i], subst, modules, visited, depth + 1)) return true;
					i = i + 1;
				}
				false;
			default:
				false;
		};
	}

	public static function recordHostInt64Abis(
		scheme:FnScheme,
		subst:HashMap<Int, BeepType>,
		out:Array<HostInt64AbiEntry>,
		modules:Null<HashMap<String, TypedModule>>
	):Void {
		if (!scheme.isHostBoundary) return;
		var i = 0;
		while (i < scheme.params.length) {
			var p = scheme.params[i];
			if (containsInt64OrUInt64(p.ty, subst, modules, new HashMap<String, Bool>(), 0)) {
				out.push({
					span: p.span,
					fnName: scheme.name,
					role: "param:" + p.name,
					beepType: Typer.typeToString(p.ty, subst),
					dartAbi: DART_INT64_ABI
				});
			}
			i = i + 1;
		}
		if (containsInt64OrUInt64(scheme.retType, subst, modules, new HashMap<String, Bool>(), 0)) {
			out.push({
				span: scheme.span,
				fnName: scheme.name,
				role: "return",
				beepType: Typer.typeToString(scheme.retType, subst),
				dartAbi: DART_INT64_ABI
			});
		}
	}
}
