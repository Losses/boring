package beep;

import haxe.io.Bytes;
import std.HashMap;
import std.Result;
import beep.Ast;
import beep.TyperSymbols;
import beep.TyperRecords;
import beep.TyperTraits;
import beep.TyperEffects;
import beep.TyperNumerics;
import beep.TyperInout;
import beep.TyperOwnership;
import beep.TypeVm;
import beep.TypeVmBridge;
import beep.TypeVmBridge.ComptimeEvalCache;
import beep.TypeVmBridge.ComptimeLiteral;

/**
 * Deterministic error kinds for Beep bidirectional type inference,
 * generic parameters, trait bounds, and turbofish (::<>).
 */
enum BeepTypeErrorKind {
	TETypeMismatch;
	TEUnresolvedTypeVar;
	TEDuplicateTypeParam;
	TEGenericArityMismatch;
	TETurbofishArityMismatch;
	TEUnsatisfiedBound;
	TEUnknownIdentifier;
	TEUnknownType;
	TEArgArityMismatch;
	TENotCallable;
	TEInvalidAnnotation;
	TEInvalidFieldAccess;
	TEInvalidIndexAccess;
	TEInvalidOperator;
	TEDuplicateBinding;
	TEMissingReturnType;
	TEInfiniteType;
	TEInvalidTraitBound;
	TEPrivateAccess;
	TEDuplicateField;
	TEMissingField;
	TEDuplicateVariant;
	TEUnknownVariant;
	TENonExhaustiveMatch;
	TEUnreachableMatchArm;
	TEHostAnonymousRecord;
	TERecordOriginBypass;
	TERecordNotComparable;
	TEInvalidProjection;
	TERecursiveRecord;
	TEOrphanImpl;
	TEOverlappingImpl;
	TENotObjectSafe;
	TEInvalidStructuralDerive;
	TEForbiddenUnwrap;
	TEForbiddenCheckedBlock;
	TEInvalidPropagationOperand;
	TEInvalidPropagationContext;
	TEMissingDisplayForEntrypoint;
	TEInvalidArithMethod;
	TEImplicitFloatNarrowing;
	TELossyIntNarrowing;
	TEConflictingNumericSuffix;
	TEForbiddenFma;
	TEInoutOverlap;
	TEInoutEscapeCapture;
	TEInoutAcrossSuspension;
	TEInoutArrayIndexConflict;
	TEInoutImmutableBinding;
	TEL3InL2;
	TEClosureCycle;
	TEClosureInMutContainer;
	TENonSendableAcrossIsland;
}

typedef BeepTypeError = {
	kind:BeepTypeErrorKind,
	message:String,
	span:Span
}

typedef BeepRecordField = {
	name:String,
	ty:BeepType,
	declOrder:Int
}

typedef RecordOrigin = {
	sourceModule:String,
	sourceName:String,
	isProjection:Bool
}

enum BeepVariantPayload {
	BVPUnit;
	BVPTuple(types:Array<BeepType>);
	BVPNamed(fields:Array<BeepRecordField>);
}

typedef BeepEnumVariant = {
	name:String,
	payload:BeepVariantPayload,
	declOrder:Int,
	span:Span
}

/**
 * Structural representation of Beep types.
 * Equality is always structural via Typer.typesEqual (never string-based).
 */
enum BeepType {
	BTUnit;
	BTBool;
	BTInt;
	BTInt8;
	BTInt16;
	BTInt64;
	BTUInt8;
	BTUInt16;
	BTUInt32;
	BTUInt64;
	BTFloat;
	BTFloat32;
	BTDecimal;
	BTString;
	BTChar;
	BTBytes;
	BTNever;
	BTTypeParam(id:Int, name:String);
	BTVar(id:Int);
	BTNamed(moduleName:String, name:String, args:Array<BeepType>);
	BTFn(params:Array<BeepType>, ret:BeepType, isFlow:Bool);
	BTTuple(items:Array<BeepType>);
	BTInout(inner:BeepType);
	BTDyn(moduleName:String, ifaceName:String, args:Array<BeepType>);
	BTRecord(fields:Array<BeepRecordField>);
	BTUnion(members:Array<BeepType>);
	BTLitStr(s:String);
	BTLitInt(n:Int);
	BTLitBool(b:Bool);
}

typedef TraitBound = {
	moduleName:String,
	ifaceName:String,
	args:Array<BeepType>,
	span:Span
}

typedef GenericParamInfo = {
	id:Int,
	name:String,
	bounds:Array<TraitBound>,
	defaultType:Null<BeepType>,
	span:Span
}

typedef ParamScheme = {
	name:String,
	ty:BeepType,
	isInout:Bool,
	isMut:Bool,
	span:Span
}

typedef FnScheme = {
	moduleName:String,
	name:String,
	typeParams:Array<GenericParamInfo>,
	params:Array<ParamScheme>,
	retType:BeepType,
	isFlow:Bool,
	isHostBoundary:Bool,
	span:Span
}

typedef TypeDeclScheme = {
	moduleName:String,
	name:String,
	typeParams:Array<GenericParamInfo>,
	isRecord:Bool,
	isEnum:Bool,
	isInterface:Bool,
	isAlias:Bool,
	isHostClass:Bool,
	hasCustomImpl:Bool,
	?isSyntheticEnum:Bool,
	aliasTarget:Null<BeepType>,
	fields:Array<BeepRecordField>,
	fieldVis:Array<Visibility>,
	variants:Array<BeepEnumVariant>,
	ifaceMethods:Array<InterfaceMethodInfo>,
	span:Span
}

typedef ImplEntry = {
	moduleName:String,
	ifaceModule:String,
	ifaceName:String,
	ifaceArgs:Array<BeepType>,
	target:BeepType,
	typeParams:Array<GenericParamInfo>,
	isStructuralDerive:Bool,
	span:Span
}

typedef TypedVar = {
	id:Int,
	name:String,
	ty:BeepType,
	isMut:Bool,
	isInout:Bool,
	span:Span
}

typedef TypedFn = {
	moduleName:String,
	name:String,
	scheme:FnScheme,
	vars:Array<TypedVar>,
	nextVarId:Int,
	inferredRet:BeepType,
	span:Span
}

typedef TypedModule = {
	moduleName:String,
	fns:HashMap<String, TypedFn>,
	fnOrder:Array<String>,
	fnSchemes:HashMap<String, FnScheme>,
	typeSchemes:HashMap<String, TypeDeclScheme>,
	typeOrder:Array<String>,
	constTypes:HashMap<String, BeepType>
}

typedef PendingDynCheck = {
	moduleName:String,
	ifaceName:String,
	span:Span
}

typedef ArithSemanticsEntry = {
	span:Span,
	op:String,
	semantics:ArithSemantics
}

typedef TypedProgram = {
	modules:HashMap<String, TypedModule>,
	moduleOrder:Array<String>,
	impls:Array<ImplEntry>,
	vtables:HashMap<String, VTableLayout>,
	vtableOrder:Array<String>,
	originByCanonical:HashMap<String, RecordOrigin>,
	originCanonicalOrder:Array<String>,
	arithSemantics:Array<ArithSemanticsEntry>,
	numericPolicy:NumericPolicySummary,
	floatRoles:Array<FloatRoleEntry>,
	mathCalls:Array<MathCallEntry>,
	canonicalFloatKeys:Array<CanonicalFloatKeyEntry>,
	hostInt64Abis:Array<HostInt64AbiEntry>,
	ownershipReport:Null<OwnershipReport>
}

typedef PendingBound = {
	ty:BeepType,
	bound:TraitBound,
	span:Span
}

typedef PendingPropagationCheck = {
	operandTy:BeepType,
	retTy:BeepType,
	expectedResultTy:BeepType,
	span:Span
}

typedef PendingArithCheck = {
	spec:ArithMethodSpec,
	receiverTy:BeepType,
	argCount:Int,
	expectedResultTy:BeepType,
	span:Span
}

typedef ScopeFrame = {
	vars:HashMap<String, TypedVar>,
	names:Array<String>
}

typedef PendingVar = {
	id:Int,
	span:Span
}

typedef TypeCtx = {
	symbols:SymbolTable,
	program:TypedProgram,
	currentModule:ModuleTable,
	subst:HashMap<Int, BeepType>,
	nextVarId:Int,
	nextTypeParamId:Int,
	pendingVars:Array<PendingVar>,
	pendingBounds:Array<PendingBound>,
	pendingDynChecks:Array<PendingDynCheck>,
	pendingPropagationChecks:Array<PendingPropagationCheck>,
	pendingArithChecks:Array<PendingArithCheck>,
	typeParamBounds:HashMap<Int, Array<TraitBound>>,
	allFieldBounds:HashMap<Int, Array<TraitBound>>,
	inferredVarBounds:HashMap<Int, Array<TraitBound>>,
	activeTypeParams:HashMap<String, GenericParamInfo>,
	activeTypeParamNames:Array<String>,
	scopes:Array<ScopeFrame>,
	fnVars:Array<TypedVar>,
	fnNextLocalId:Int,
	currentRetType:BeepType,
	deferAliasExpansion:Bool,
	varOrigins:HashMap<Int, RecordOrigin>,
	lastExprOrigin:Null<RecordOrigin>,
	comptimeCache:ComptimeEvalCache,
	vmCtx:Null<TypeVmContext>,
	vmRegisteredModules:HashMap<String, ModuleDecl>,
	errors:Array<BeepTypeError>
}

/**
 * Pure Beep standalone bidirectional type checker (WU-10):
 *  - Bidirectional checking/synthesis for lambdas, calls, blocks, ifs, tuples, arrays
 *  - Generic type parameters with duplicate-name & arity checks
 *  - Trait bounds & impl satisfaction checking
 *  - Explicit turbofish ::<> instantiation with strict arity enforcement
 *  - Monotonic function-local IrVar.id assignment
 *  - Zero imports of beep.Vm / beep.BbcWriter / beep.VmExec
 */
class Typer {
	static inline var MAX_BOUND_DEPTH:Int = 256;

	public static function hasStructuralDeriveImpl(impls:Array<ImplEntry>, ifaceModule:String, ifaceName:String):Bool {
		var i = 0;
		while (i < impls.length) {
			var imp = impls[i];
			if (imp.isStructuralDerive
				&& imp.ifaceModule == ifaceModule
				&& imp.ifaceName == ifaceName) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	public static function findStructuralDeriveDecl(decls:Array<TopDecl>):Null<{ ifaceName:String, errTypeName:Null<String> }> {
		var di = 0;
		while (di < decls.length) {
			switch (decls[di]) {
				case DImpl(imp):
					if (TyperTraits.hasStructuralDeriveAttr(imp.attrs) && imp.iface != null) {
						var ifaceName = switch (imp.iface) {
							case TyNamed(p, _, _): p.length > 0 ? p[p.length - 1] : "";
							case _: "";
						};
						if (ifaceName.length > 0 && TyperTraits.isCanonicalStructuralTrait(ifaceName)) {
							var errTypeName:Null<String> = null;
							var ci = 0;
							while (ci < decls.length && errTypeName == null) {
								switch (decls[ci]) {
									case DInterface(ifc) if (ifc.name == ifaceName):
										var mi = 0;
										while (mi < ifc.methods.length && errTypeName == null) {
											var m = ifc.methods[mi];
											if (m.name == "encodeJson" && m.retType != null) {
												switch (m.retType) {
													case TyNamed(rp, rArgs, _) if (rp.length > 0 && rp[rp.length - 1] == "Result" && rArgs.length == 2):
														switch (rArgs[1]) {
															case TyNamed(ep, _, _) if (ep.length > 0):
																errTypeName = ep.join(".");
															case _:
														}
													case _:
												}
											}
											mi = mi + 1;
										}
									case _:
								}
								ci = ci + 1;
							}
							return { ifaceName: ifaceName, errTypeName: errTypeName };
						}
					}
				case _:
			}
			di = di + 1;
		}
		return null;
	}

	public static function errorKindName(kind:BeepTypeErrorKind):String {
		return switch (kind) {
			case TETypeMismatch: "TETypeMismatch";
			case TEUnresolvedTypeVar: "TEUnresolvedTypeVar";
			case TEDuplicateTypeParam: "TEDuplicateTypeParam";
			case TEGenericArityMismatch: "TEGenericArityMismatch";
			case TETurbofishArityMismatch: "TETurbofishArityMismatch";
			case TEUnsatisfiedBound: "TEUnsatisfiedBound";
			case TEUnknownIdentifier: "TEUnknownIdentifier";
			case TEUnknownType: "TEUnknownType";
			case TEArgArityMismatch: "TEArgArityMismatch";
			case TENotCallable: "TENotCallable";
			case TEInvalidAnnotation: "TEInvalidAnnotation";
			case TEInvalidFieldAccess: "TEInvalidFieldAccess";
			case TEInvalidIndexAccess: "TEInvalidIndexAccess";
			case TEInvalidOperator: "TEInvalidOperator";
			case TEDuplicateBinding: "TEDuplicateBinding";
			case TEMissingReturnType: "TEMissingReturnType";
			case TEInfiniteType: "TEInfiniteType";
			case TEInvalidTraitBound: "TEInvalidTraitBound";
			case TEPrivateAccess: "TEPrivateAccess";
			case TEDuplicateField: "TEDuplicateField";
			case TEMissingField: "TEMissingField";
			case TEDuplicateVariant: "TEDuplicateVariant";
			case TEUnknownVariant: "TEUnknownVariant";
			case TENonExhaustiveMatch: "TENonExhaustiveMatch";
			case TEUnreachableMatchArm: "TEUnreachableMatchArm";
			case TEHostAnonymousRecord: "TEHostAnonymousRecord";
			case TERecordOriginBypass: "TERecordOriginBypass";
			case TERecordNotComparable: "TERecordNotComparable";
			case TEInvalidProjection: "TEInvalidProjection";
			case TERecursiveRecord: "TERecursiveRecord";
			case TEOrphanImpl: "TEOrphanImpl";
			case TEOverlappingImpl: "TEOverlappingImpl";
			case TENotObjectSafe: "TENotObjectSafe";
			case TEInvalidStructuralDerive: "TEInvalidStructuralDerive";
			case TEForbiddenUnwrap: "TEForbiddenUnwrap";
			case TEForbiddenCheckedBlock: "TEForbiddenCheckedBlock";
			case TEInvalidPropagationOperand: "TEInvalidPropagationOperand";
			case TEInvalidPropagationContext: "TEInvalidPropagationContext";
			case TEMissingDisplayForEntrypoint: "TEMissingDisplayForEntrypoint";
			case TEInvalidArithMethod: "TEInvalidArithMethod";
			case TEImplicitFloatNarrowing: "TEImplicitFloatNarrowing";
			case TELossyIntNarrowing: "TELossyIntNarrowing";
			case TEConflictingNumericSuffix: "TEConflictingNumericSuffix";
			case TEForbiddenFma: "TEForbiddenFma";
			case TEInoutOverlap: "TEInoutOverlap";
			case TEInoutEscapeCapture: "TEInoutEscapeCapture";
			case TEInoutAcrossSuspension: "TEInoutAcrossSuspension";
			case TEInoutArrayIndexConflict: "TEInoutArrayIndexConflict";
			case TEInoutImmutableBinding: "TEInoutImmutableBinding";
			case TEL3InL2: "TEL3InL2";
			case TEClosureCycle: "TEClosureCycle";
			case TEClosureInMutContainer: "TEClosureInMutContainer";
			case TENonSendableAcrossIsland: "TENonSendableAcrossIsland";
		};
	}

	public static function formatError(err:BeepTypeError):String {
		return errorKindName(err.kind) + ": " + err.message;
	}

	static function makeErr(kind:BeepTypeErrorKind, message:String, span:Span):BeepTypeError {
		return {
			kind: kind,
			message: message,
			span: span
		};
	}

	static function pushErr(ctx:TypeCtx, kind:BeepTypeErrorKind, message:String, span:Span):Void {
		ctx.errors.push(makeErr(kind, message, span));
	}

	static function mapSymbolAccessError(e:SymbolError, isTypePosition:Bool):BeepTypeErrorKind {
		return switch (e.kind) {
			case SEPrivateAccess: TEPrivateAccess;
			default: isTypePosition ? TEUnknownType : TEUnknownIdentifier;
		};
	}

	static function emptySpan(file:String):Span {
		return {
			file: file,
			start: 0,
			end: 0,
			line: 1,
			col: 1
		};
	}

	static function freshTypeVar(ctx:TypeCtx, span:Span):BeepType {
		var id = ctx.nextVarId;
		ctx.nextVarId = id + 1;
		ctx.pendingVars.push({ id: id, span: span });
		return BTVar(id);
	}

	static function freshTypeParamId(ctx:TypeCtx):Int {
		var id = ctx.nextTypeParamId;
		ctx.nextTypeParamId = id + 1;
		return id;
	}

	static function allocLocalVar(
		ctx:TypeCtx,
		name:String,
		ty:BeepType,
		isMut:Bool,
		isInout:Bool,
		span:Span
	):TypedVar {
		var id = ctx.fnNextLocalId;
		ctx.fnNextLocalId = id + 1;
		var tv:TypedVar = {
			id: id,
			name: name,
			ty: ty,
			isMut: isMut,
			isInout: isInout,
			span: span
		};
		ctx.fnVars.push(tv);
		if (ctx.scopes.length > 0) {
			var top = ctx.scopes[ctx.scopes.length - 1];
			top.vars.set(name, tv);
			top.names.push(name);
		}
		return tv;
	}

	static function pushScope(ctx:TypeCtx):Void {
		ctx.scopes.push({
			vars: new HashMap<String, TypedVar>(),
			names: []
		});
	}

	static function popScope(ctx:TypeCtx):Void {
		if (ctx.scopes.length > 0) {
			ctx.scopes.pop();
		}
	}

	static function lookupLocal(ctx:TypeCtx, name:String):Null<TypedVar> {
		var i = ctx.scopes.length - 1;
		while (i >= 0) {
			var frame = ctx.scopes[i];
			if (frame.vars.exists(name)) {
				return frame.vars.get(name);
			}
			i = i - 1;
		}
		return null;
	}

	public static function typeToString(ty:BeepType, subst:HashMap<Int, BeepType>):String {
		var r = resolve(ty, subst);
		return switch (r) {
			case BTUnit: "Unit";
			case BTBool: "Bool";
			case BTInt: "Int";
			case BTInt8: "Int8";
			case BTInt16: "Int16";
			case BTInt64: "Int64";
			case BTUInt8: "UInt8";
			case BTUInt16: "UInt16";
			case BTUInt32: "UInt32";
			case BTUInt64: "UInt64";
			case BTFloat: "Float";
			case BTFloat32: "Float32";
			case BTDecimal: "Decimal";
			case BTString: "String";
			case BTChar: "Char";
			case BTBytes: "Bytes";
			case BTNever: "Never";
			case BTTypeParam(_, name): name;
			case BTVar(id): "?T" + id;
			case BTNamed(modName, name, args):
				var base = modName.length > 0 ? modName + "." + name : name;
				if (args.length == 0) {
					base;
				} else {
					var parts:Array<String> = [];
					var i = 0;
					while (i < args.length) {
						parts.push(typeToString(args[i], subst));
						i = i + 1;
					}
					base + "<" + parts.join(", ") + ">";
				}
			case BTFn(params, ret, isFlow):
				var ps:Array<String> = [];
				var i = 0;
				while (i < params.length) {
					ps.push(typeToString(params[i], subst));
					i = i + 1;
				}
				var prefix = isFlow ? "flow fn(" : "fn(";
				prefix + ps.join(", ") + ") -> " + typeToString(ret, subst);
			case BTTuple(items):
				var ts:Array<String> = [];
				var i = 0;
				while (i < items.length) {
					ts.push(typeToString(items[i], subst));
					i = i + 1;
				}
				"(" + ts.join(", ") + ")";
			case BTInout(inner):
				"inout " + typeToString(inner, subst);
			case BTDyn(modName, ifaceName, args):
				var base = modName.length > 0 ? modName + "." + ifaceName : ifaceName;
				if (args.length == 0) {
					"dyn " + base;
				} else {
					var parts:Array<String> = [];
					var i = 0;
					while (i < args.length) {
						parts.push(typeToString(args[i], subst));
						i = i + 1;
					}
					"dyn " + base + "<" + parts.join(", ") + ">";
				}
			case BTRecord(fields):
				var fs:Array<String> = [];
				var i = 0;
				while (i < fields.length) {
					fs.push(fields[i].name + ": " + typeToString(fields[i].ty, subst));
					i = i + 1;
				}
				"{ " + fs.join(", ") + " }";
			case BTUnion(members):
				var ms:Array<String> = [];
				var i = 0;
				while (i < members.length) {
					ms.push(typeToString(members[i], subst));
					i = i + 1;
				}
				ms.join(" | ");
			case BTLitStr(s):
				'"' + s + '"';
			case BTLitInt(n):
				Std.string(n);
			case BTLitBool(b):
				b ? "true" : "false";
		};
	}

	public static function resolve(ty:BeepType, subst:HashMap<Int, BeepType>):BeepType {
		var firstId:Int = -1;
		var cur:BeepType = switch (ty) {
			case BTVar(id):
				if (!subst.exists(id)) return ty;
				var n = subst.get(id);
				if (n == null) return ty;
				firstId = id;
				n;
			default:
				return ty;
		};
		var visited:Null<Array<Int>> = null;
		var steps = 1;
		while (steps < 256) {
			var varId:Int = -1;
			var next:Null<BeepType> = switch (cur) {
				case BTVar(id):
					varId = id;
					if (subst.exists(id)) subst.get(id) else null;
				default:
					null;
			};
			if (next == null) {
				break;
			}
			if (visited == null) {
				visited = [firstId];
			}
			visited.push(varId);
			cur = next;
			steps = steps + 1;
		}
		if (visited != null) {
			var i = 0;
			var limit = visited.length - 1;
			while (i < limit) {
				subst.set(visited[i], cur);
				i = i + 1;
			}
		}
		return cur;
	}

	public static function resolveDeep(ty:BeepType, subst:HashMap<Int, BeepType>):BeepType {
		var r = resolve(ty, subst);
		return switch (r) {
			case BTNamed(m, n, args):
				var out:Array<BeepType> = [];
				var i = 0;
				while (i < args.length) {
					out.push(resolveDeep(args[i], subst));
					i = i + 1;
				}
				BTNamed(m, n, out);
			case BTFn(params, ret, isFlow):
				var out:Array<BeepType> = [];
				var i = 0;
				while (i < params.length) {
					out.push(resolveDeep(params[i], subst));
					i = i + 1;
				}
				BTFn(out, resolveDeep(ret, subst), isFlow);
			case BTTuple(items):
				var out:Array<BeepType> = [];
				var i = 0;
				while (i < items.length) {
					out.push(resolveDeep(items[i], subst));
					i = i + 1;
				}
				BTTuple(out);
			case BTInout(inner):
				BTInout(resolveDeep(inner, subst));
			case BTDyn(m, n, args):
				var out:Array<BeepType> = [];
				var i = 0;
				while (i < args.length) {
					out.push(resolveDeep(args[i], subst));
					i = i + 1;
				}
				BTDyn(m, n, out);
			case BTRecord(fields):
				var out:Array<BeepRecordField> = [];
				var i = 0;
				while (i < fields.length) {
					out.push({
						name: fields[i].name,
						ty: resolveDeep(fields[i].ty, subst),
						declOrder: fields[i].declOrder
					});
					i = i + 1;
				}
				BTRecord(out);
			case BTUnion(members):
				var out:Array<BeepType> = [];
				var i = 0;
				while (i < members.length) {
					out.push(resolveDeep(members[i], subst));
					i = i + 1;
				}
				BTUnion(out);
			default:
				r;
		};
	}

	static function occursIn(varId:Int, ty:BeepType, subst:HashMap<Int, BeepType>):Bool {
		var r = resolve(ty, subst);
		return switch (r) {
			case BTVar(id):
				id == varId;
			case BTNamed(_, _, args):
				var i = 0;
				while (i < args.length) {
					if (occursIn(varId, args[i], subst)) return true;
					i = i + 1;
				}
				false;
			case BTFn(params, ret, _):
				var i = 0;
				while (i < params.length) {
					if (occursIn(varId, params[i], subst)) return true;
					i = i + 1;
				}
				occursIn(varId, ret, subst);
			case BTTuple(items):
				var i = 0;
				while (i < items.length) {
					if (occursIn(varId, items[i], subst)) return true;
					i = i + 1;
				}
				false;
			case BTInout(inner):
				occursIn(varId, inner, subst);
			case BTDyn(_, _, args):
				var i = 0;
				while (i < args.length) {
					if (occursIn(varId, args[i], subst)) return true;
					i = i + 1;
				}
				false;
			case BTRecord(fields):
				var i = 0;
				while (i < fields.length) {
					if (occursIn(varId, fields[i].ty, subst)) return true;
					i = i + 1;
				}
				false;
			case BTUnion(members):
				var i = 0;
				while (i < members.length) {
					if (occursIn(varId, members[i], subst)) return true;
					i = i + 1;
				}
				false;
			default:
				false;
		};
	}

	static function hasUnresolvedVar(ty:BeepType, subst:HashMap<Int, BeepType>):Bool {
		var r = resolve(ty, subst);
		return switch (r) {
			case BTVar(_): true;
			case BTNamed(_, _, args):
				var i = 0;
				while (i < args.length) {
					if (hasUnresolvedVar(args[i], subst)) return true;
					i = i + 1;
				}
				false;
			case BTFn(params, ret, _):
				var i = 0;
				while (i < params.length) {
					if (hasUnresolvedVar(params[i], subst)) return true;
					i = i + 1;
				}
				hasUnresolvedVar(ret, subst);
			case BTTuple(items):
				var i = 0;
				while (i < items.length) {
					if (hasUnresolvedVar(items[i], subst)) return true;
					i = i + 1;
				}
				false;
			case BTInout(inner):
				hasUnresolvedVar(inner, subst);
			case BTDyn(_, _, args):
				var i = 0;
				while (i < args.length) {
					if (hasUnresolvedVar(args[i], subst)) return true;
					i = i + 1;
				}
				false;
			case BTRecord(fields):
				var i = 0;
				while (i < fields.length) {
					if (hasUnresolvedVar(fields[i].ty, subst)) return true;
					i = i + 1;
				}
				false;
			case BTUnion(members):
				var i = 0;
				while (i < members.length) {
					if (hasUnresolvedVar(members[i], subst)) return true;
					i = i + 1;
				}
				false;
			default:
				false;
		};
	}

	static function isDecimalType(ty:BeepType):Bool {
		return switch (ty) {
			case BTDecimal: true;
			case BTNamed(modName, name, args):
				name == "Decimal" && args.length == 0 && (modName == "std.decimal" || modName == "");
			default: false;
		};
	}

	/**
	 * Structural type equality (zero string comparisons).
	 */
	public static function typesEqual(a:BeepType, b:BeepType, subst:HashMap<Int, BeepType>):Bool {
		var ra = resolve(a, subst);
		var rb = resolve(b, subst);
		return switch (ra) {
			case BTUnit:
				switch (rb) { case BTUnit: true; default: false; };
			case BTBool:
				switch (rb) { case BTBool: true; default: false; };
			case BTInt:
				switch (rb) { case BTInt: true; default: false; };
			case BTInt8:
				switch (rb) { case BTInt8: true; default: false; };
			case BTInt16:
				switch (rb) { case BTInt16: true; default: false; };
			case BTInt64:
				switch (rb) { case BTInt64: true; default: false; };
			case BTUInt8:
				switch (rb) { case BTUInt8: true; default: false; };
			case BTUInt16:
				switch (rb) { case BTUInt16: true; default: false; };
			case BTUInt32:
				switch (rb) { case BTUInt32: true; default: false; };
			case BTUInt64:
				switch (rb) { case BTUInt64: true; default: false; };
			case BTFloat:
				switch (rb) { case BTFloat: true; default: false; };
			case BTFloat32:
				switch (rb) { case BTFloat32: true; default: false; };
			case BTDecimal:
				isDecimalType(rb);
			case BTString:
				switch (rb) { case BTString: true; default: false; };
			case BTChar:
				switch (rb) { case BTChar: true; default: false; };
			case BTBytes:
				switch (rb) { case BTBytes: true; default: false; };
			case BTNever:
				switch (rb) { case BTNever: true; default: false; };
			case BTTypeParam(idA, _):
				switch (rb) { case BTTypeParam(idB, _): idA == idB; default: false; };
			case BTVar(idA):
				switch (rb) { case BTVar(idB): idA == idB; default: false; };
			case BTNamed(modA, nameA, argsA):
				if (isDecimalType(ra) && isDecimalType(rb)) {
					true;
				} else switch (rb) {
					case BTNamed(modB, nameB, argsB):
						if (modA != modB || nameA != nameB || argsA.length != argsB.length) {
							false;
						} else {
							var i = 0;
							while (i < argsA.length) {
								if (!typesEqual(argsA[i], argsB[i], subst)) return false;
								i = i + 1;
							}
							true;
						}
					default: false;
				};
			case BTFn(pA, rA, fA):
				switch (rb) {
					case BTFn(pB, rB, fB):
						if (fA != fB || pA.length != pB.length) {
							false;
						} else {
							var i = 0;
							while (i < pA.length) {
								if (!typesEqual(pA[i], pB[i], subst)) return false;
								i = i + 1;
							}
							typesEqual(rA, rB, subst);
						}
					default: false;
				};
			case BTTuple(iA):
				switch (rb) {
					case BTTuple(iB):
						if (iA.length != iB.length) {
							false;
						} else {
							var i = 0;
							while (i < iA.length) {
								if (!typesEqual(iA[i], iB[i], subst)) return false;
								i = i + 1;
							}
							true;
						}
					default: false;
				};
			case BTInout(innerA):
				switch (rb) {
					case BTInout(innerB): typesEqual(innerA, innerB, subst);
					default: false;
				};
			case BTDyn(modA, ifaceA, argsA):
				switch (rb) {
					case BTDyn(modB, ifaceB, argsB):
						if (modA != modB || ifaceA != ifaceB || argsA.length != argsB.length) {
							false;
						} else {
							var i = 0;
							while (i < argsA.length) {
								if (!typesEqual(argsA[i], argsB[i], subst)) return false;
								i = i + 1;
							}
							true;
						}
					default: false;
				};
			case BTRecord(fA):
				switch (rb) {
					case BTRecord(fB):
						if (fA.length != fB.length) {
							false;
						} else {
							var i = 0;
							while (i < fA.length) {
								var fieldA = fA[i];
								var matchedB:Null<BeepRecordField> = null;
								var j = 0;
								while (j < fB.length) {
									if (fB[j].name == fieldA.name) {
										matchedB = fB[j];
										break;
									}
									j = j + 1;
								}
								if (matchedB == null || !typesEqual(fieldA.ty, matchedB.ty, subst)) return false;
								i = i + 1;
							}
							true;
						}
					default: false;
				};
			case BTUnion(mA):
				switch (rb) {
					case BTUnion(mB):
						if (mA.length != mB.length) {
							false;
						} else {
							var i = 0;
							while (i < mA.length) {
								var found = false;
								var j = 0;
								while (j < mB.length) {
									if (typesEqual(mA[i], mB[j], subst)) {
										found = true;
										break;
									}
									j = j + 1;
								}
								if (!found) return false;
								i = i + 1;
							}
							true;
						}
					default: false;
				};
			case BTLitStr(sA):
				switch (rb) { case BTLitStr(sB): sA == sB; default: false; };
			case BTLitInt(nA):
				switch (rb) { case BTLitInt(nB): nA == nB; default: false; };
			case BTLitBool(bA):
				switch (rb) { case BTLitBool(bB): bA == bB; default: false; };
		};
	}

	static function isNumeric(ty:BeepType, subst:HashMap<Int, BeepType>):Bool {
		return switch (resolve(ty, subst)) {
			case BTInt, BTInt8, BTInt16, BTInt64, BTUInt8, BTUInt16, BTUInt32, BTUInt64, BTFloat, BTFloat32, BTDecimal:
				true;
			default:
				false;
		};
	}

	static function isInteger(ty:BeepType, subst:HashMap<Int, BeepType>):Bool {
		return switch (resolve(ty, subst)) {
			case BTInt, BTInt8, BTInt16, BTInt64, BTUInt8, BTUInt16, BTUInt32, BTUInt64:
				true;
			default:
				false;
		};
	}

	static function substituteType(ty:BeepType, mapping:HashMap<Int, BeepType>):BeepType {
		return switch (ty) {
			case BTTypeParam(id, _):
				if (mapping.exists(id)) {
					var mapped = mapping.get(id);
					mapped != null ? mapped : ty;
				} else {
					ty;
				}
			case BTNamed(m, n, args):
				var out:Array<BeepType> = [];
				var i = 0;
				while (i < args.length) {
					out.push(substituteType(args[i], mapping));
					i = i + 1;
				}
				BTNamed(m, n, out);
			case BTFn(params, ret, isFlow):
				var out:Array<BeepType> = [];
				var i = 0;
				while (i < params.length) {
					out.push(substituteType(params[i], mapping));
					i = i + 1;
				}
				BTFn(out, substituteType(ret, mapping), isFlow);
			case BTTuple(items):
				var out:Array<BeepType> = [];
				var i = 0;
				while (i < items.length) {
					out.push(substituteType(items[i], mapping));
					i = i + 1;
				}
				BTTuple(out);
			case BTInout(inner):
				BTInout(substituteType(inner, mapping));
			case BTDyn(m, n, args):
				var out:Array<BeepType> = [];
				var i = 0;
				while (i < args.length) {
					out.push(substituteType(args[i], mapping));
					i = i + 1;
				}
				BTDyn(m, n, out);
			case BTRecord(fields):
				var out:Array<BeepRecordField> = [];
				var i = 0;
				while (i < fields.length) {
					out.push({
						name: fields[i].name,
						ty: substituteType(fields[i].ty, mapping),
						declOrder: fields[i].declOrder
					});
					i = i + 1;
				}
				BTRecord(out);
			case BTUnion(members):
				var out:Array<BeepType> = [];
				var i = 0;
				while (i < members.length) {
					out.push(substituteType(members[i], mapping));
					i = i + 1;
				}
				BTUnion(out);
			default:
				ty;
		};
	}

	static function substituteBound(b:TraitBound, mapping:HashMap<Int, BeepType>):TraitBound {
		var outArgs:Array<BeepType> = [];
		var i = 0;
		while (i < b.args.length) {
			outArgs.push(substituteType(b.args[i], mapping));
			i = i + 1;
		}
		return {
			moduleName: b.moduleName,
			ifaceName: b.ifaceName,
			args: outArgs,
			span: b.span
		};
	}

	static function beepTypeToTypeVal(ctx:TypeCtx, vmCtx:TypeVmContext, ty:BeepType, span:Span):Null<TypeVal> {
		var r = resolve(ty, ctx.subst);
		return switch (r) {
			case BTUnit: TVPrim("Unit");
			case BTBool: TVPrim("Bool");
			case BTInt: TVPrim("Int");
			case BTInt8: TVPrim("Int8");
			case BTInt16: TVPrim("Int16");
			case BTInt64: TVPrim("Int64");
			case BTUInt8: TVPrim("UInt8");
			case BTUInt16: TVPrim("UInt16");
			case BTUInt32: TVPrim("UInt32");
			case BTUInt64: TVPrim("UInt64");
			case BTFloat32: TVPrim("Float32");
			case BTFloat: TVPrim("Float");
			case BTString: TVPrim("String");
			case BTChar: TVPrim("Char");
			case BTBytes: TVPrim("Bytes");
			case BTRecord(fields):
				var out:Array<TypeFieldInfo> = [];
				var fi = 0;
				while (fi < fields.length) {
					var fv = beepTypeToTypeVal(ctx, vmCtx, fields[fi].ty, span);
					if (fv == null) return null;
					out.push({
						name: fields[fi].name,
						ty: fv,
						isPrivate: false,
						declOrder: fields[fi].declOrder,
						originModule: ctx.currentModule.moduleName
					});
					fi = fi + 1;
				}
				TVRecord(out);
			case BTNamed(modName, name, args) if (args.length == 0):
				var prim = resolveBuiltinType(name);
				if (modName == "" && prim != null) {
					TVPrim(name);
				} else {
					var targetMod = modName != "" ? modName : ctx.currentModule.moduleName;
					var prevMod = ctx.currentModule.moduleName;
					TypeVm.setActiveModule(vmCtx, targetMod);
					var ev = TypeVm.evalExpr(vmCtx, TyNamed([name], [], span), new HashMap<String, TypeVal>());
					TypeVm.setActiveModule(vmCtx, prevMod);
					switch (ev) {
						case Ok(tv): tv;
						case Err(_): TVNamed(name);
					}
				}
			case BTNamed(modName, name, args) if (modName == "" && name == "Option" && args.length == 1):
				TVNamed("Option");
			case _:
				null;
		};
	}

	static function evalDeferredAlias(ctx:TypeCtx, modName:String, name:String, ts:TypeDeclScheme, args:Array<BeepType>, span:Span):Null<BeepType> {
		var modTab = ctx.symbols.modules.get(modName);
		if (modTab == null) return null;
		var sym = modTab.symbols.get(name);
		if (sym == null) return null;
		var ta:Null<TypeAliasDecl> = switch (sym.decl) {
			case DTypeAlias(d): d;
			case _: null;
		};
		if (ta == null) return null;
		var vmCtx = ctx.vmCtx;
		if (vmCtx == null) {
			vmCtx = TypeVm.newContext(ctx.currentModule.ast, null);
			ctx.vmCtx = vmCtx;
		}
		var mIdx = 0;
		while (mIdx < ctx.symbols.moduleOrder.length) {
			var mn = ctx.symbols.moduleOrder[mIdx];
			var mt = ctx.symbols.modules.get(mn);
			if (mt != null) {
				var prevAst = ctx.vmRegisteredModules.get(mn);
				if (prevAst == null || prevAst != mt.ast) {
					TypeVm.registerModule(vmCtx, mt.ast, mn);
					ctx.vmRegisteredModules.set(mn, mt.ast);
				}
			}
			mIdx = mIdx + 1;
		}
		var tvArgs:Array<TypeVal> = [];
		var allConcrete = true;
		var ai = 0;
		while (ai < args.length) {
			var tv = beepTypeToTypeVal(ctx, vmCtx, args[ai], span);
			if (tv == null) {
				allConcrete = false;
				break;
			}
			tvArgs.push(tv);
			ai = ai + 1;
		}
		if (allConcrete && tvArgs.length == args.length && tvArgs.length > 0) {
			var prevMod = ctx.currentModule.moduleName;
			TypeVm.setActiveModule(vmCtx, modName);
			var res = TypeVm.evalAlias(vmCtx, name, tvArgs);
			TypeVm.setActiveModule(vmCtx, prevMod);
			switch (res) {
				case Ok(tv):
					switch (TypeVm.validateNonEscaping(tv)) {
						case Ok(_):
							return typeValToBeepType(ctx, vmCtx, tv, span);
						case Err(_):
							return null;
					}
				case Err(_):
					return null;
			}
		}
		var isRecordOfAlias = switch (ta.target) {
			case TyCall("recordOf", _, _): true;
			case _: false;
		};
		if (!isRecordOfAlias) return null;
		var saved = saveActiveTypeParams(ctx);
		var pi = 0;
		while (pi < ts.typeParams.length) {
			putActiveTypeParam(ctx, ts.typeParams[pi].name, ts.typeParams[pi]);
			pi = pi + 1;
		}
		var prevDefer = ctx.deferAliasExpansion;
		ctx.deferAliasExpansion = true;
		var approx = resolveTypeExpr(ctx, ta.target);
		ctx.deferAliasExpansion = prevDefer;
		restoreActiveTypeParams(ctx, saved);
		return approx;
	}

	static function expandAliasHead(ctx:TypeCtx, ty:BeepType, span:Span):Null<BeepType> {
		var cur = resolve(ty, ctx.subst);
		var visited = new HashMap<String, Bool>();
		var steps = 0;
		while (true) {
			switch (cur) {
				case BTNamed(modName, name, args):
					var ts = lookupTypeScheme(ctx, modName, name);
					if (ts == null || !ts.isAlias) {
						return cur;
					}
					if (ts.aliasTarget == null) {
						if (ts.typeParams.length > 0 && args.length > 0) {
							var aliasKey0 = modName + "." + name;
							if (visited.exists(aliasKey0) || steps > MAX_BOUND_DEPTH) {
								return cur;
							}
							var ev = evalDeferredAlias(ctx, modName, name, ts, args, span);
							if (ev != null) {
								visited.set(aliasKey0, true);
								steps = steps + 1;
								cur = resolve(ev, ctx.subst);
								continue;
							}
						}
						return cur;
					}
					var aliasKey = modName + "." + name;
					if (visited.exists(aliasKey) || steps > MAX_BOUND_DEPTH) {
						pushErr(ctx, TEInfiniteType, "cyclic type alias '" + aliasKey + "'", span);
						return null;
					}
					visited.set(aliasKey, true);
					steps = steps + 1;
					var mapping = new HashMap<Int, BeepType>();
					var mIdx = 0;
					while (mIdx < ts.typeParams.length && mIdx < args.length) {
						mapping.set(ts.typeParams[mIdx].id, args[mIdx]);
						mIdx = mIdx + 1;
					}
					cur = resolve(substituteType(ts.aliasTarget, mapping), ctx.subst);
				default:
					return cur;
			}
		}
		return cur;
	}

	static function isLosslessNumericWidening(src:BeepType, dst:BeepType):Bool {
		return switch (src) {
			case BTInt8:
				switch (dst) {
					case BTInt16, BTInt, BTInt64, BTFloat32, BTFloat, BTDecimal: true;
					default: false;
				}
			case BTInt16:
				switch (dst) {
					case BTInt, BTInt64, BTFloat32, BTFloat, BTDecimal: true;
					default: false;
				}
			case BTInt:
				switch (dst) {
					case BTInt64, BTFloat, BTDecimal: true;
					default: false;
				}
			case BTInt64:
				switch (dst) {
					case BTDecimal: true;
					default: false;
				}
			case BTUInt8:
				switch (dst) {
					case BTUInt16, BTUInt32, BTUInt64, BTInt16, BTInt, BTInt64, BTFloat32, BTFloat, BTDecimal: true;
					default: false;
				}
			case BTUInt16:
				switch (dst) {
					case BTUInt32, BTUInt64, BTInt, BTInt64, BTFloat32, BTFloat, BTDecimal: true;
					default: false;
				}
			case BTUInt32:
				switch (dst) {
					case BTUInt64, BTInt64, BTFloat, BTDecimal: true;
					default: false;
				}
			case BTUInt64:
				switch (dst) {
					case BTDecimal: true;
					default: false;
				}
			case BTFloat32:
				switch (dst) {
					case BTFloat: true;
					default: false;
				}
			default: false;
		};
	}

	static function intLiteralFitsTarget(val:Int, dst:BeepType):Bool {
		return switch (dst) {
			case BTInt8: val >= -128 && val <= 127;
			case BTInt16: val >= -32768 && val <= 32767;
			case BTInt, BTInt64, BTFloat32, BTFloat, BTDecimal: true;
			case BTUInt8: val >= 0 && val <= 255;
			case BTUInt16: val >= 0 && val <= 65535;
			case BTUInt32, BTUInt64: val >= 0;
			default: false;
		};
	}

	static function checkAsCast(ctx:TypeCtx, inner:Expr, srcTy:BeepType, dstTy:BeepType, span:Span):Void {
		var src = expandAliasHead(ctx, srcTy, span);
		var dst = expandAliasHead(ctx, dstTy, span);
		if (src == null || dst == null) return;
		if (typesEqual(src, dst, ctx.subst)) return;
		switch (src) {
			case BTNever: return;
			case BTVar(_): return;
			default:
		}
		switch (dst) {
			case BTVar(_): return;
			default:
		}
		if (isLosslessNumericWidening(src, dst)) return;
		switch (src) {
			case BTLitInt(n) if (intLiteralFitsTarget(n, dst)): return;
			case BTLitStr(_) if (dst == BTString): return;
			case BTLitBool(_) if (dst == BTBool): return;
			default:
		}
		switch (inner) {
			case EInt(rawInt, SNone, _):
				var parsed = Std.parseInt(rawInt);
				if (parsed != null && intLiteralFitsTarget(parsed, dst)) return;
			default:
		}
		switch (dst) {
			case BTUnion(members):
				var mi = 0;
				while (mi < members.length) {
					if (typesEqual(src, members[mi], ctx.subst)) return;
					mi = mi + 1;
				}
			case BTDyn(ifaceMod, ifaceName, ifaceArgs):
				var bound:TraitBound = {
					moduleName: ifaceMod,
					ifaceName: ifaceName,
					args: ifaceArgs,
					span: span
				};
				if (satisfiesBound(ctx, src, bound, 0)) {
					ctx.pendingDynChecks.push({ moduleName: ifaceMod, ifaceName: ifaceName, span: span });
					return;
				}
			default:
		}
		pushErr(
			ctx,
			TETypeMismatch,
			"invalid cast: cannot cast " + typeToString(src, ctx.subst) + " as " + typeToString(dst, ctx.subst),
			span
		);
	}

	static function isSyntheticEnumType(ctx:TypeCtx, moduleName:String, name:String):Bool {
		var ts = lookupTypeScheme(ctx, moduleName, name);
		return ts != null && ts.isSyntheticEnum == true;
	}

	static function unify(ctx:TypeCtx, actual:BeepType, expected:BeepType, span:Span):Bool {
		var a = expandAliasHead(ctx, actual, span);
		if (a == null) return false;
		var b = expandAliasHead(ctx, expected, span);
		if (b == null) return false;
		if (typesEqual(a, b, ctx.subst)) return true;

		switch (a) {
			case BTNever:
				return true;
			case BTVar(idA):
				if (occursIn(idA, b, ctx.subst)) {
					pushErr(ctx, TEInfiniteType, "infinite type while unifying " + typeToString(a, ctx.subst) + " with " + typeToString(b, ctx.subst), span);
					return false;
				}
				switch (b) {
					case BTVar(idBTarget):
						var fromB = ctx.inferredVarBounds.get(idA);
						if (fromB != null && fromB.length > 0) {
							var existingTo = ctx.inferredVarBounds.get(idBTarget);
							var dst:Array<TraitBound> = existingTo != null ? existingTo : [];
							var fi = 0;
							while (fi < fromB.length) {
								dst.push(fromB[fi]);
								fi = fi + 1;
							}
							ctx.inferredVarBounds.set(idBTarget, dst);
						}
					default:
				}
				ctx.subst.set(idA, b);
				return true;
			default:
		}

		switch (b) {
			case BTVar(idB):
				if (occursIn(idB, a, ctx.subst)) {
					pushErr(ctx, TEInfiniteType, "infinite type while unifying " + typeToString(a, ctx.subst) + " with " + typeToString(b, ctx.subst), span);
					return false;
				}
				ctx.subst.set(idB, a);
				return true;
			default:
		}

		switch (a) {
			case BTTypeParam(tpId, _):
				switch (b) {
					case BTString:
						var bs = ctx.typeParamBounds.get(tpId);
						if (bs != null) {
							var bi = 0;
							while (bi < bs.length) {
								if (bs[bi].ifaceName == "keys") return true;
								bi = bi + 1;
							}
						}
					case _:
				}
			case BTString:
				switch (b) {
					case BTNamed(m, n, []) if (isSyntheticEnumType(ctx, m, n)):
						return true;
					case BTTypeParam(tpId, _):
						var bs = ctx.typeParamBounds.get(tpId);
						if (bs != null) {
							var bi = 0;
							while (bi < bs.length) {
								if (bs[bi].ifaceName == "keys") return true;
								bi = bi + 1;
							}
						}
					case _:
				}
			case BTNamed(m, n, []) if (isSyntheticEnumType(ctx, m, n)):
				switch (b) {
					case BTString: return true;
					case _:
				}
			case _:
		}

		switch (a) {
			case BTNamed("std", "EnumRecord", argsA) if (argsA.length == 2):
				switch (b) {
					case BTRecord(fieldsB):
						var ok = true;
						var fi = 0;
						while (fi < fieldsB.length) {
							if (!unify(ctx, argsA[1], fieldsB[fi].ty, span)) ok = false;
							fi = fi + 1;
						}
						return ok;
					case _:
				}
			case BTRecord(fieldsA):
				switch (b) {
					case BTNamed("std", "EnumRecord", argsB) if (argsB.length == 2):
						var ok = true;
						var fi = 0;
						while (fi < fieldsA.length) {
							if (!unify(ctx, fieldsA[fi].ty, argsB[1], span)) ok = false;
							fi = fi + 1;
						}
						return ok;
					case _:
				}
			case _:
		}

		switch (a) {
			case BTLitStr(_):
				switch (b) { case BTString: return true; case _: }
			case BTLitInt(_):
				switch (b) { case BTInt: return true; case _: }
			case BTLitBool(_):
				switch (b) { case BTBool: return true; case _: }
			case _:
		}

		switch (b) {
			case BTUnion(mB):
				var mi = 0;
				while (mi < mB.length) {
					if (typesEqual(a, mB[mi], ctx.subst)) return true;
					mi = mi + 1;
				}
			case _:
		}

		switch (a) {
			case BTUnion(mA):
				switch (b) {
					case BTUnion(mB):
						var allMatch = true;
						var i = 0;
						while (i < mA.length) {
							var matched = false;
							var j = 0;
							while (j < mB.length) {
								if (typesEqual(mA[i], mB[j], ctx.subst)) {
									matched = true;
									break;
								}
								j = j + 1;
							}
							if (!matched) {
								allMatch = false;
								break;
							}
							i = i + 1;
						}
						if (allMatch) return true;
					default:
				}
			case BTNamed(modA, nameA, argsA):
				switch (b) {
					case BTNamed(modB, nameB, argsB):
						if (modA == modB && nameA == nameB) {
							if (argsA.length != argsB.length) {
								pushErr(
									ctx,
									TETypeMismatch,
									"generic type '" + nameA + "' expects " + argsB.length + " type argument(s), got " + argsA.length,
									span
								);
								return false;
							}
							var ok = true;
							var i = 0;
							while (i < argsA.length) {
								if (!unify(ctx, argsA[i], argsB[i], span)) ok = false;
								i = i + 1;
							}
							return ok;
						}
					default:
				}
			case BTFn(pA, rA, fA):
				switch (b) {
					case BTFn(pB, rB, fB):
						if (fA == fB && pA.length == pB.length) {
							var ok = true;
							var i = 0;
							while (i < pA.length) {
								if (!unify(ctx, pA[i], pB[i], span)) ok = false;
								i = i + 1;
							}
							if (!unify(ctx, rA, rB, span)) ok = false;
							return ok;
						}
					default:
				}
			case BTTuple(iA):
				switch (b) {
					case BTTuple(iB):
						if (iA.length == iB.length) {
							var ok = true;
							var i = 0;
							while (i < iA.length) {
								if (!unify(ctx, iA[i], iB[i], span)) ok = false;
								i = i + 1;
							}
							return ok;
						}
					default:
				}
			case BTInout(innerA):
				switch (b) {
					case BTInout(innerB):
						return unify(ctx, innerA, innerB, span);
					default:
				}
			case BTDyn(modA, ifaceA, argsA):
				switch (b) {
					case BTDyn(modB, ifaceB, argsB):
						if (modA == modB && ifaceA == ifaceB && argsA.length == argsB.length) {
							var ok = true;
							var i = 0;
							while (i < argsA.length) {
								if (!unify(ctx, argsA[i], argsB[i], span)) ok = false;
								i = i + 1;
							}
							return ok;
						}
					default:
				}
			case BTRecord(fA):
				switch (b) {
					case BTRecord(fB):
						if (fA.length == fB.length) {
							var ok = true;
							var matched:Array<BeepRecordField> = [];
							var i = 0;
							while (i < fA.length) {
								var fieldA = fA[i];
								var found:Null<BeepRecordField> = null;
								var j = 0;
								while (j < fB.length) {
									if (fB[j].name == fieldA.name) {
										found = fB[j];
										break;
									}
									j = j + 1;
								}
								if (found == null) {
									ok = false;
									break;
								}
								matched.push(found);
								i = i + 1;
							}
							if (ok) {
								var k = 0;
								while (k < fA.length) {
									if (!unify(ctx, fA[k].ty, matched[k].ty, span)) ok = false;
									k = k + 1;
								}
								return ok;
							}
						}
					default:
				}
			default:
		}

		if (TyperNumerics.checkImplicitNumericConversion(a, b, ctx.subst, span, ctx.errors)) {
			return false;
		}
		pushErr(
			ctx,
			TETypeMismatch,
			"type mismatch: expected " + typeToString(b, ctx.subst) + ", found " + typeToString(a, ctx.subst),
			span
		);
		return false;
	}

	static function resolveBuiltinType(name:String):Null<BeepType> {
		return switch (name) {
			case "Unit": BTUnit;
			case "Bool": BTBool;
			case "Int", "Int32": BTInt;
			case "Int8": BTInt8;
			case "Int16": BTInt16;
			case "Int64": BTInt64;
			case "UInt8": BTUInt8;
			case "UInt16": BTUInt16;
			case "UInt32", "UInt": BTUInt32;
			case "UInt64": BTUInt64;
			case "Float", "Float64": BTFloat;
			case "Float32": BTFloat32;
			case "Decimal": BTDecimal;
			case "String": BTString;
			case "Char": BTChar;
			case "Bytes": BTBytes;
			case "Never": BTNever;
			default: null;
		};
	}

	static function builtinGenericArity(name:String):Int {
		return switch (name) {
			case "ArithErr", "Html", "Enum", "Record", "FieldDesc": 0;
			case "Array", "MutArray", "Set", "Option", "ReadOnlySlice", "Slice": 1;
			case "Map", "MutMap", "Result": 2;
			default: -1;
		};
	}

	static function builtinPreludeArity(name:String):Int {
		if (name == "AnonymousRecord" || name == "Buffer" || name == "CanonicalKey" || name == "Codec" || name == "Display" || name == "Eq" || name == "Hash" || name == "Debug" || name == "CaseStyle" || name == "CamelCase" || name == "SnakeCase" || name == "PascalCase") {
			return 0;
		}
		if (name == "Iso" || name == "Add" || name == "Sub" || name == "Mul" || name == "Div" || name == "Rem") {
			return 1;
		}
		return -1;
	}

	static function lookupTypeScheme(ctx:TypeCtx, moduleName:String, name:String):Null<TypeDeclScheme> {
		if (!ctx.program.modules.exists(moduleName)) return null;
		var tm = ctx.program.modules.get(moduleName);
		if (tm == null || !tm.typeSchemes.exists(name)) return null;
		return tm.typeSchemes.get(name);
	}

	static function lookupFnScheme(ctx:TypeCtx, moduleName:String, name:String):Null<FnScheme> {
		if (!ctx.program.modules.exists(moduleName)) return null;
		var tm = ctx.program.modules.get(moduleName);
		if (tm == null || !tm.fnSchemes.exists(name)) return null;
		return tm.fnSchemes.get(name);
	}

	static function resolveNamedPath(ctx:TypeCtx, path:Array<String>, span:Span):Null<{ moduleName:String, name:String, isBuiltin:Bool }> {
		if (path.length == 0) {
			pushErr(ctx, TEUnknownType, "empty type path", span);
			return null;
		}
		if (path.length == 1) {
			var n = path[0];
			if (resolveBuiltinType(n) != null || builtinGenericArity(n) >= 0) {
				return { moduleName: "", name: n, isBuiltin: true };
			}
			var mod = ctx.currentModule;
			if (mod.symbols.exists(n)) {
				return { moduleName: mod.moduleName, name: n, isBuiltin: false };
			}
			if (mod.importedSymbols.exists(n)) {
				var entry = mod.importedSymbols.get(n);
				if (entry != null) {
					return { moduleName: entry.moduleName, name: entry.name, isBuiltin: false };
				}
			}
			if (builtinPreludeArity(n) >= 0) {
				return { moduleName: "", name: n, isBuiltin: true };
			}
			pushErr(ctx, TEUnknownType, "unknown type '" + n + "' in module '" + mod.moduleName + "'", span);
			return null;
		}
		var alias = path[0];
		var symName = path[path.length - 1];
		var mod = ctx.currentModule;
		if (path.length == 2 && mod.importAliases.exists(alias)) {
			var targetMod = mod.importAliases.get(alias);
			if (targetMod != null) {
				switch (TyperSymbols.checkSymbolAccess(ctx.symbols, mod.moduleName, targetMod, symName, span)) {
					case Ok(entry):
						return { moduleName: entry.moduleName, name: entry.name, isBuiltin: false };
					case Err(e):
						pushErr(ctx, mapSymbolAccessError(e, true), TyperSymbols.formatError(e), span);
						return null;
				}
			}
		}
		var modParts:Array<String> = [];
		var i = 0;
		while (i < path.length - 1) {
			modParts.push(path[i]);
			i = i + 1;
		}
		var qMod = modParts.join(".");
		if (ctx.symbols.modules.exists(qMod)) {
			switch (TyperSymbols.checkSymbolAccess(ctx.symbols, mod.moduleName, qMod, symName, span)) {
				case Ok(entry):
					return { moduleName: entry.moduleName, name: entry.name, isBuiltin: false };
				case Err(e):
					pushErr(ctx, mapSymbolAccessError(e, true), TyperSymbols.formatError(e), span);
					return null;
			}
		}
		pushErr(ctx, TEUnknownType, "unknown type '" + path.join(".") + "'", span);
		return null;
	}

	static function resolveTypeExpr(ctx:TypeCtx, tyExpr:TypeExpr):BeepType {
		return switch (tyExpr) {
			case TyUnit(_):
				BTUnit;
			case TySelf(_):
				if (ctx.activeTypeParams.exists("Self")) {
					var gp = ctx.activeTypeParams.get("Self");
					gp != null ? BTTypeParam(gp.id, "Self") : BTUnit;
				} else {
					BTTypeParam(-1, "Self");
				}
			case TyNamed(path, args, span):
				if (path.length == 1 && path[0] == "__index" && args.length == 1) {
					var targetTy = resolve(resolveTypeExpr(ctx, args[0]), ctx.subst);
					var elemVar = freshTypeVar(ctx, span);
					switch (targetTy) {
						case BTTypeParam(tpId, _):
							if (ctx.allFieldBounds.exists(tpId)) {
								switch (elemVar) {
									case BTVar(vid):
										var af = ctx.allFieldBounds.get(tpId);
										if (af != null) {
											ctx.inferredVarBounds.set(vid, af.copy());
										}
									default:
								}
							}
						default:
					}
					return elemVar;
				}
				if (path.length == 1 && ctx.activeTypeParams.exists(path[0])) {
					if (args.length > 0) {
						pushErr(ctx, TEGenericArityMismatch, "type parameter '" + path[0] + "' does not accept type arguments", span);
					}
					var gp = ctx.activeTypeParams.get(path[0]);
					return gp != null ? BTTypeParam(gp.id, gp.name) : BTUnit;
				}
				var resolvedArgs:Array<BeepType> = [];
				var i = 0;
				while (i < args.length) {
					resolvedArgs.push(resolveTypeExpr(ctx, args[i]));
					i = i + 1;
				}
				var info = resolveNamedPath(ctx, path, span);
				if (info == null) {
					return freshTypeVar(ctx, span);
				}
				if (info.isBuiltin) {
					var prim = resolveBuiltinType(info.name);
					if (prim != null) {
						if (resolvedArgs.length != 0) {
							pushErr(ctx, TEGenericArityMismatch, "primitive type '" + info.name + "' expects 0 type arguments, got " + resolvedArgs.length, span);
						}
						return prim;
					}
					var expectedArity = builtinGenericArity(info.name);
					if (expectedArity >= 0 && resolvedArgs.length != expectedArity) {
						pushErr(
							ctx,
							TEGenericArityMismatch,
							"generic type '" + info.name + "' expects " + expectedArity + " type argument(s), got " + resolvedArgs.length,
							span
						);
					}
					if ((info.name == "Map" || info.name == "MutMap" || info.name == "Set") && resolvedArgs.length >= 1) {
						TyperNumerics.recordCanonicalFloatKeyIfNeeded(resolvedArgs[0], ctx.subst, span, ctx.program.canonicalFloatKeys);
					}
					return BTNamed("", info.name, resolvedArgs);
				}
				var scheme = lookupTypeScheme(ctx, info.moduleName, info.name);
				if (scheme != null) {
					if (resolvedArgs.length > scheme.typeParams.length) {
						pushErr(
							ctx,
							TEGenericArityMismatch,
							"type '" + info.name + "' expects at most " + scheme.typeParams.length + " type argument(s), got " + resolvedArgs.length,
							span
						);
					} else if (resolvedArgs.length < scheme.typeParams.length) {
						var k = resolvedArgs.length;
						while (k < scheme.typeParams.length) {
							var defTy = scheme.typeParams[k].defaultType;
							if (defTy != null) {
								resolvedArgs.push(defTy);
							} else {
								pushErr(
									ctx,
									TEGenericArityMismatch,
									"type '" + info.name + "' expects " + scheme.typeParams.length + " type argument(s), got " + args.length,
									span
								);
								break;
							}
							k = k + 1;
						}
					}
					if (!ctx.deferAliasExpansion && scheme.isAlias && scheme.aliasTarget != null) {
						var aliasKey = scheme.moduleName + "." + scheme.name;
						var mapping = new HashMap<Int, BeepType>();
						var mIdx = 0;
						while (mIdx < scheme.typeParams.length) {
							var argTy = mIdx < resolvedArgs.length ? resolvedArgs[mIdx] : freshTypeVar(ctx, span);
							mapping.set(scheme.typeParams[mIdx].id, argTy);
							mIdx = mIdx + 1;
						}
						var expanded = substituteType(scheme.aliasTarget, mapping);
						return expandTypeAlias(ctx, expanded, 1, [aliasKey], span);
					}
					if (!ctx.deferAliasExpansion && scheme.isAlias && scheme.aliasTarget == null && scheme.typeParams.length > 0 && args.length > 0) {
						var argHasTp = false;
						var ai = 0;
						while (ai < args.length) {
							if (tyExprMentionsActiveTypeParam(ctx, args[ai])) {
								argHasTp = true;
								break;
							}
							ai = ai + 1;
						}
						if (!argHasTp) {
							return evalTypeExprWithVm(ctx, tyExpr, span);
						}
					}
				}
				BTNamed(info.moduleName, info.name, resolvedArgs);
			case TyFn(params, ret, isFlow, _):
				var ps:Array<BeepType> = [];
				var i = 0;
				while (i < params.length) {
					ps.push(resolveTypeExpr(ctx, params[i]));
					i = i + 1;
				}
				BTFn(ps, resolveTypeExpr(ctx, ret), isFlow);
			case TyTuple(items, _):
				var ts:Array<BeepType> = [];
				var i = 0;
				while (i < items.length) {
					ts.push(resolveTypeExpr(ctx, items[i]));
					i = i + 1;
				}
				BTTuple(ts);
			case TyInout(inner, _):
				BTInout(resolveTypeExpr(ctx, inner));
			case TyDyn(iface, span):
				var resolvedIface = resolveTypeExpr(ctx, iface);
				switch (resolvedIface) {
					case BTNamed(m, n, args):
						ctx.pendingDynChecks.push({
							moduleName: m,
							ifaceName: n,
							span: span
						});
						BTDyn(m, n, args);
					default:
						pushErr(ctx, TEInvalidTraitBound, "dyn requires an interface type", span);
						resolvedIface;
				}
			case TyRecord(fields, _):
				var rfs:Array<BeepRecordField> = [];
				var seen = new HashMap<String, Bool>();
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					if (seen.exists(f.name)) {
						pushErr(ctx, TEDuplicateField, "duplicate field '" + f.name + "' in anonymous record type", f.span);
					} else {
						seen.set(f.name, true);
					}
					rfs.push({
						name: f.name,
						ty: resolveTypeExpr(ctx, f.ty),
						declOrder: f.declOrder
					});
					i = i + 1;
				}
				BTRecord(TyperRecords.canonicalizeFields(rfs));
			case TyCall(calleeName, cArgs, span):
				if (calleeName == "recordFromKeys" && cArgs.length == 2) {
					switch (cArgs[0]) {
						case TyNamed(kPath, kArgs, kSpan) if (kPath.length == 2 && kPath[1] == "cases" && kArgs.length == 0):
							var targetName = kPath[0];
							var valTy = resolveTypeExpr(ctx, cArgs[1]);
							if (ctx.activeTypeParams.exists(targetName)) {
								var gp = ctx.activeTypeParams.get(targetName);
								if (gp != null) {
									return BTNamed("std", "EnumRecord", [BTTypeParam(gp.id, gp.name), valTy]);
								}
							}
							var enInfo = resolveNamedPath(ctx, [targetName], kSpan);
							if (enInfo != null) {
								var enTs = lookupTypeScheme(ctx, enInfo.moduleName, enInfo.name);
								if (enTs != null && enTs.isEnum) {
									var rfs:Array<BeepRecordField> = [];
									if (enTs.variants.length > 0) {
										var vi = 0;
										while (vi < enTs.variants.length) {
											var vn = enTs.variants[vi].name;
											var lower = vn.length > 0 ? (vn.substr(0, 1).toLowerCase() + vn.substr(1)) : vn;
											rfs.push({ name: lower, ty: valTy, declOrder: vi });
											vi = vi + 1;
										}
									} else {
										var enMod = ctx.symbols.modules.get(enInfo.moduleName);
										var enSym = enMod != null ? enMod.symbols.get(enInfo.name) : null;
										if (enSym != null) {
											switch (enSym.decl) {
												case DEnum(ed):
													var vi = 0;
													while (vi < ed.variants.length) {
														var vn = ed.variants[vi].name;
														var lower = vn.length > 0 ? (vn.substr(0, 1).toLowerCase() + vn.substr(1)) : vn;
														rfs.push({ name: lower, ty: valTy, declOrder: vi });
														vi = vi + 1;
													}
												case _:
											}
										}
									}
									return BTRecord(TyperRecords.canonicalizeFields(rfs));
								}
							}
						case _:
					}
				}
				if (calleeName == "keys" && cArgs.length == 1) {
					switch (cArgs[0]) {
						case TyNamed(kPath, kArgs, _) if (kPath.length == 1 && kArgs.length == 0 && ctx.activeTypeParams.exists(kPath[0])):
							return BTString;
						case _:
					}
				}
				if (calleeName == "recordOf" && cArgs.length == 1 && ctx.activeTypeParamNames.length > 0) {
					var valTyExpr:Null<TypeExpr> = null;
					var fromActiveFields = false;
					switch (cArgs[0]) {
						case TyCall("fields", fArgs, _) if (fArgs.length == 1 && tyExprMentionsActiveTypeParam(ctx, fArgs[0])):
							fromActiveFields = true;
						case TyCall("map", mArgs, _) if (mArgs.length == 2):
							var innerIsFields = switch (mArgs[0]) {
								case TyCall("fields", fArgs, _) if (fArgs.length == 1 && tyExprMentionsActiveTypeParam(ctx, fArgs[0])): true;
								case TyCall(_, innerArgs, _) if (innerArgs.length >= 1 && tyExprMentionsActiveTypeParam(ctx, innerArgs[0])):
									switch (innerArgs[0]) {
										case TyCall("fields", _, _): true;
										case _: false;
									};
								case _: false;
							};
							if (innerIsFields) {
								fromActiveFields = true;
								switch (mArgs[1]) {
									case TyFn(_, body, _, _):
										var rFields:Null<Array<FieldDecl>> = switch (body) {
											case TyPlus(_, TyRecord(fs, _), _): fs;
											case TyRecord(fs, _): fs;
											case _: null;
										};
										if (rFields != null) {
											var fi = 0;
											while (fi < rFields.length) {
												if (rFields[fi].name == "ty") {
													valTyExpr = rFields[fi].ty;
													break;
												}
												fi = fi + 1;
											}
										}
									case _:
								}
							}
						case _:
					}
					if (fromActiveFields) {
						var valTy = valTyExpr != null ? resolveTypeExpr(ctx, valTyExpr) : BTString;
						return BTNamed("std", "EnumRecord", [freshTypeVar(ctx, span), valTy]);
					}
				}
				evalTypeExprWithVm(ctx, tyExpr, span);
			case TyUnion(_, _, span), TyPlus(_, _, span), TyMinus(_, _, span),
				TyLiteral(_, span), TyArrayLit(_, span), TyMatch(_, _, span), TyIf(_, _, _, span):
				evalTypeExprWithVm(ctx, tyExpr, span);
		};
	}

	static function typeVmPrimToBeepType(ctx:TypeCtx, name:String):BeepType {
		if (name == "Unit") return BTUnit;
		if (name == "Bool") return BTBool;
		if (name == "Int" || name == "Int32") return BTInt;
		if (name == "Int8") return BTInt8;
		if (name == "Int16") return BTInt16;
		if (name == "Int64") return BTInt64;
		if (name == "UInt8") return BTUInt8;
		if (name == "UInt16") return BTUInt16;
		if (name == "UInt32" || name == "UInt") return BTUInt32;
		if (name == "UInt64") return BTUInt64;
		if (name == "Float" || name == "Float64") return BTFloat;
		if (name == "Float32") return BTFloat32;
		if (name == "Decimal") return BTDecimal;
		if (name == "String") return BTString;
		if (name == "Char") return BTChar;
		if (name == "Bytes") return BTBytes;
		return BTNamed(ctx.currentModule.moduleName, name, []);
	}

	static function mapTypeVmErrKind(code:TypeVmErrorCode):BeepTypeErrorKind {
		return switch (code) {
			case PRIVATE_FIELD_VIOLATION: TEPrivateAccess;
			case PREBAKE_DIRECT_CYCLE: TERecursiveRecord;
			case TYPE_VM_DEPTH_EXCEEDED
				| TYPE_VM_FUEL_EXCEEDED
				| TYPE_VM_CACHE_EXCEEDED
				| TYPE_VM_KEY_TOO_LONG
				| TYPE_VM_FIELD_TABLE_ESCAPE
				| TYPE_VM_FORBIDDEN_CAP
				| PREBAKE_REJECTED
				| COMPILE_ERROR
				| TYPE_VM_INVALID_OP
				| TYPE_VM_UNKNOWN_SYMBOL
				| TYPE_VM_ARITY_MISMATCH
				| TYPE_VM_DUPLICATE_KEY:
				TEInvalidAnnotation;
		};
	}

	static function typeValToBeepType(ctx:TypeCtx, vmCtx:TypeVmContext, tv:TypeVal, span:Span):BeepType {
		return switch (tv) {
			case TVPrim(name): typeVmPrimToBeepType(ctx, name);
			case TVNamed(name):
				var ltIdx = name.indexOf("<");
				if (ltIdx > 0 && name.charAt(name.length - 1) == ">") {
					var baseName = name.substring(0, ltIdx);
					var inner = name.substring(ltIdx + 1, name.length - 1);
					var parts = inner.split("|");
					var argTy:BeepType = if (parts.length > 1) {
						var members:Array<BeepType> = [];
						var pi = 0;
						while (pi < parts.length) {
							var p = parts[pi];
							var ps = 0;
							while (ps < p.length && p.charAt(ps) == " ") ps = ps + 1;
							var pe = p.length;
							while (pe > ps && p.charAt(pe - 1) == " ") pe = pe - 1;
							var pt = p.substring(ps, pe);
							if (pt.length > 0) members.push(typeVmPrimToBeepType(ctx, pt));
							pi = pi + 1;
						}
						BTUnion(members);
					} else {
						var p = parts[0];
						var ps = 0;
						while (ps < p.length && p.charAt(ps) == " ") ps = ps + 1;
						var pe = p.length;
						while (pe > ps && p.charAt(pe - 1) == " ") pe = pe - 1;
						typeVmPrimToBeepType(ctx, p.substring(ps, pe));
					};
					var mod = (baseName == "Option" || baseName == "Array" || baseName == "MutArray" || baseName == "Set" || baseName == "Result" || baseName == "Map") ? "" : ctx.currentModule.moduleName;
					BTNamed(mod, baseName, [argTy]);
				} else {
					BTNamed(ctx.currentModule.moduleName, name, []);
				}
			case TVLitStr(s): BTLitStr(s);
			case TVLitInt(n): BTLitInt(n);
			case TVLitBool(b): BTLitBool(b);
			case TVNever: BTNever;
			case TVRecord(fields):
				var rfs:Array<BeepRecordField> = [];
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					rfs.push({
						name: f.name,
						ty: typeValToBeepType(ctx, vmCtx, f.ty, span),
						declOrder: f.declOrder
					});
					i = i + 1;
				}
				BTRecord(TyperRecords.canonicalizeFields(rfs));
			case TVUnion(members):
				var pb = TypeVm.prebakeType(tv, ctx.currentModule.moduleName, vmCtx);
				switch (pb) {
					case PBSynthesized(synName):
						var curTm = ctx.program.modules.get(ctx.currentModule.moduleName);
						if (curTm != null && !curTm.typeSchemes.exists(synName)) {
							curTm.typeSchemes.set(synName, {
								moduleName: ctx.currentModule.moduleName,
								name: synName,
								typeParams: [],
								isRecord: false,
								isEnum: true,
								isInterface: false,
								isAlias: false,
								isHostClass: false,
								hasCustomImpl: false,
								isSyntheticEnum: true,
								aliasTarget: null,
								fields: [],
								fieldVis: [],
								variants: [],
								ifaceMethods: [],
								span: span
							});
						}
						BTNamed(ctx.currentModule.moduleName, synName, []);
					case PBNative:
						if (members.length == 1) {
							typeValToBeepType(ctx, vmCtx, members[0], span);
						} else {
							var mTypes:Array<BeepType> = [];
							var mi = 0;
							while (mi < members.length) {
								mTypes.push(typeValToBeepType(ctx, vmCtx, members[mi], span));
								mi = mi + 1;
							}
							BTUnion(mTypes);
						}
					case PBRejected(code, msg):
						var allTypeMembers = true;
						var mi = 0;
						while (mi < members.length) {
							switch (members[mi]) {
								case TVPrim(_) | TVNamed(_) | TVUnion(_) | TVLitStr(_) | TVLitInt(_) | TVLitBool(_):
								case _: allTypeMembers = false;
							}
							mi = mi + 1;
						}
						if (code == PREBAKE_REJECTED && allTypeMembers) {
							var mTypes:Array<BeepType> = [];
							var mj = 0;
							while (mj < members.length) {
								mTypes.push(typeValToBeepType(ctx, vmCtx, members[mj], span));
								mj = mj + 1;
							}
							BTUnion(mTypes);
						} else {
							pushErr(ctx, mapTypeVmErrKind(code), TypeVm.errorCodeName(code) + ": " + msg, span);
							freshTypeVar(ctx, span);
						}
				}
			case TVTuple(items):
				var tItems:Array<BeepType> = [];
				var ti = 0;
				while (ti < items.length) {
					tItems.push(typeValToBeepType(ctx, vmCtx, items[ti], span));
					ti = ti + 1;
				}
				BTTuple(tItems);
			case TVFn(params, ret, isFlow):
				var pTypes:Array<BeepType> = [];
				var pi = 0;
				while (pi < params.length) {
					pTypes.push(typeValToBeepType(ctx, vmCtx, params[pi], span));
					pi = pi + 1;
				}
				BTFn(pTypes, typeValToBeepType(ctx, vmCtx, ret, span), isFlow);
			case TVDyn(iface):
				var inner = typeValToBeepType(ctx, vmCtx, iface, span);
				switch (inner) {
					case BTNamed(modName, ifaceName, args):
						BTDyn(modName, ifaceName, args);
					default:
						pushErr(ctx, TEInvalidAnnotation, "dyn type requires named interface, got " + TypeVm.valToString(iface), span);
						freshTypeVar(ctx, span);
				}
			case TVFieldTable(_) | TVKeyList(_):
				pushErr(ctx, TEInvalidAnnotation, "compile-time fields(R) table cannot escape to runtime value", span);
				freshTypeVar(ctx, span);
		};
	}

	/**
	 * Evaluates a pure comptime function (.bbc bytecode) through the isolated
	 * TypeVmBridge sandbox and converts the resulting ComptimeLiteral to TypeVal.
	 * Keeps TypeVm.hx completely free of Vm* / Bbc* / TypeVmBridge imports.
	 */
	public static function evalComptimeFnToTypeVal(
		ctx:TypeCtx,
		cacheKey:String,
		bbcBytes:Bytes,
		fnIdx:Int,
		span:Span
	):Null<TypeVal> {
		var lit:Null<ComptimeLiteral> = null;
		switch (ctx.comptimeCache.lookup(cacheKey)) {
			case Err(e):
				pushErr(ctx, mapTypeVmErrKind(e.code), TypeVm.errorCodeName(e.code) + ": " + e.message, span);
				return null;
			case Ok(cached):
				lit = cached;
		}
		if (lit == null) {
			switch (TypeVmBridge.evalBbcComptimeFnToLiteral(bbcBytes, fnIdx, TypeVm.defaultConfig())) {
				case Err(e):
					pushErr(ctx, mapTypeVmErrKind(e.code), TypeVm.errorCodeName(e.code) + ": " + e.message, span);
					return null;
				case Ok(res):
					lit = res.literal;
					switch (ctx.comptimeCache.store(cacheKey, lit)) {
						case Err(se):
							pushErr(ctx, mapTypeVmErrKind(se.code), TypeVm.errorCodeName(se.code) + ": " + se.message, span);
							return null;
						case Ok(_):
					}
			}
		}
		return switch (TypeVmBridge.literalToTypeVal(lit)) {
			case Err(e):
				pushErr(ctx, mapTypeVmErrKind(e.code), TypeVm.errorCodeName(e.code) + ": " + e.message, span);
				null;
			case Ok(tv):
				tv;
		};
	}

	static function isTypeVmExpr(tyExpr:TypeExpr):Bool {
		return switch (tyExpr) {
			case TyPlus(_, _, _) | TyMinus(_, _, _) | TyMatch(_, _, _) | TyIf(_, _, _, _) | TyCall(_, _, _): true;
			case TyNamed(_, _, _) | TyFn(_, _, _, _) | TyTuple(_, _) | TyDyn(_, _)
				| TyRecord(_, _) | TyUnion(_, _, _) | TyLiteral(_, _) | TyInout(_, _)
				| TyArrayLit(_, _) | TySelf(_) | TyUnit(_): false;
		};
	}

	static function tyExprMentionsActiveTypeParam(ctx:TypeCtx, tyExpr:TypeExpr):Bool {
		return switch (tyExpr) {
			case TyNamed(path, args, _):
				if (path.length == 1 && args.length == 0 && ctx.activeTypeParams.exists(path[0])) {
					return true;
				}
				var i = 0;
				while (i < args.length) {
					if (tyExprMentionsActiveTypeParam(ctx, args[i])) return true;
					i = i + 1;
				}
				false;
			case TyTuple(items, _):
				var i = 0;
				while (i < items.length) {
					if (tyExprMentionsActiveTypeParam(ctx, items[i])) return true;
					i = i + 1;
				}
				false;
			case TyCall(_, args, _):
				var i = 0;
				while (i < args.length) {
					if (tyExprMentionsActiveTypeParam(ctx, args[i])) return true;
					i = i + 1;
				}
				false;
			case TyPlus(l, r, _):
				tyExprMentionsActiveTypeParam(ctx, l) || tyExprMentionsActiveTypeParam(ctx, r);
			case TyMinus(l, _, _):
				tyExprMentionsActiveTypeParam(ctx, l);
			case TyUnion(l, r, _):
				tyExprMentionsActiveTypeParam(ctx, l) || tyExprMentionsActiveTypeParam(ctx, r);
			case TyInout(inner, _) | TyDyn(inner, _):
				tyExprMentionsActiveTypeParam(ctx, inner);
			case TyRecord(fields, _):
				var i = 0;
				while (i < fields.length) {
					if (tyExprMentionsActiveTypeParam(ctx, fields[i].ty)) return true;
					i = i + 1;
				}
				false;
			case TyFn(params, ret, _, _):
				var i = 0;
				while (i < params.length) {
					if (tyExprMentionsActiveTypeParam(ctx, params[i])) return true;
					i = i + 1;
				}
				tyExprMentionsActiveTypeParam(ctx, ret);
			case TyArrayLit(items, _):
				var i = 0;
				while (i < items.length) {
					if (tyExprMentionsActiveTypeParam(ctx, items[i])) return true;
					i = i + 1;
				}
				false;
			case TyIf(_, thenTy, elseTy, _):
				tyExprMentionsActiveTypeParam(ctx, thenTy) || (elseTy != null && tyExprMentionsActiveTypeParam(ctx, elseTy));
			case TyMatch(scrut, arms, _):
				if (tyExprMentionsActiveTypeParam(ctx, scrut)) return true;
				var i = 0;
				while (i < arms.length) {
					if (tyExprMentionsActiveTypeParam(ctx, arms[i].body)) return true;
					i = i + 1;
				}
				false;
			case TyLiteral(_, _) | TySelf(_) | TyUnit(_): false;
		};
	}

	static function evalTypeExprWithVm(ctx:TypeCtx, tyExpr:TypeExpr, span:Span):BeepType {
		var vmCtx = ctx.vmCtx;
		if (vmCtx == null) {
			vmCtx = TypeVm.newContext(ctx.currentModule.ast, null);
			ctx.vmCtx = vmCtx;
		}
		var mIdx = 0;
		while (mIdx < ctx.symbols.moduleOrder.length) {
			var mName = ctx.symbols.moduleOrder[mIdx];
			var mTab = ctx.symbols.modules.get(mName);
			if (mTab != null) {
				var prevAst = ctx.vmRegisteredModules.get(mName);
				if (prevAst == null || prevAst != mTab.ast) {
					TypeVm.registerModule(vmCtx, mTab.ast, mName);
					ctx.vmRegisteredModules.set(mName, mTab.ast);
				}
			}
			mIdx = mIdx + 1;
		}
		TypeVm.setActiveModule(vmCtx, ctx.currentModule.moduleName);
		var res = TypeVm.evalExpr(vmCtx, tyExpr, new HashMap<String, TypeVal>());
		return switch (res) {
			case Err(e):
				pushErr(ctx, mapTypeVmErrKind(e.code), TypeVm.errorCodeName(e.code) + ": " + e.message, span);
				freshTypeVar(ctx, span);
			case Ok(tv):
				var esc = TypeVm.validateNonEscaping(tv);
				switch (esc) {
					case Err(e):
						pushErr(ctx, mapTypeVmErrKind(e.code), TypeVm.errorCodeName(e.code) + ": " + e.message, span);
						freshTypeVar(ctx, span);
					case Ok(_):
						typeValToBeepType(ctx, vmCtx, tv, span);
				}
		};
	}

	static function resolveTraitBound(ctx:TypeCtx, tyExpr:TypeExpr):Null<TraitBound> {
		return switch (tyExpr) {
			case TyNamed(path, args, span):
				var info = resolveNamedPath(ctx, path, span);
				if (info == null) return null;
				var resolvedArgs:Array<BeepType> = [];
				var i = 0;
				while (i < args.length) {
					resolvedArgs.push(resolveTypeExpr(ctx, args[i]));
					i = i + 1;
				}
				{
					moduleName: info.moduleName,
					ifaceName: info.name,
					args: resolvedArgs,
					span: span
				};
			case TyUnion(_, _, span):
				{
					moduleName: ctx.currentModule.moduleName,
					ifaceName: "<union>",
					args: [],
					span: span
				};
			case TyCall(callee, _, span):
				if (callee == "keys" || callee == "recordOf") {
					{
						moduleName: ctx.currentModule.moduleName,
						ifaceName: callee,
						args: [],
						span: span
					};
				} else {
					pushErr(ctx, TEInvalidTraitBound, "trait bound must be a named interface, union, or type-query bound", span);
					null;
				}
			default:
				pushErr(ctx, TEInvalidTraitBound, "trait bound must be a named interface type", emptySpan(ctx.currentModule.file));
				null;
		};
	}

	static function registerGenericParams(
		ctx:TypeCtx,
		params:Array<GenericParam>,
		ownerLabel:String
	):Array<GenericParamInfo> {
		var out:Array<GenericParamInfo> = [];
		var seen = new HashMap<String, Bool>();
		// Pass 1: allocate IDs and check duplicate names so bounds may forward-reference params.
		var i = 0;
		while (i < params.length) {
			var gp = params[i];
			if (seen.exists(gp.name)) {
				pushErr(
					ctx,
					TEDuplicateTypeParam,
					"duplicate generic type parameter '" + gp.name + "' on " + ownerLabel,
					gp.span
				);
				i = i + 1;
				continue;
			}
			seen.set(gp.name, true);
			var id = freshTypeParamId(ctx);
			var info:GenericParamInfo = {
				id: id,
				name: gp.name,
				bounds: [],
				defaultType: null,
				span: gp.span
			};
			putActiveTypeParam(ctx, gp.name, info);
			out.push(info);
			i = i + 1;
		}
		// Pass 2: resolve bounds and defaults.
		var j = 0;
		while (j < params.length) {
			var gp = params[j];
			var info = ctx.activeTypeParams.get(gp.name);
			if (info != null) {
				var bIdx = 0;
				while (bIdx < gp.bounds.length) {
					var tb = resolveTraitBound(ctx, gp.bounds[bIdx]);
					if (tb != null) {
						info.bounds.push(tb);
					}
					bIdx = bIdx + 1;
				}
				ctx.typeParamBounds.set(info.id, info.bounds);
				if (gp.defaultType != null) {
					info.defaultType = resolveTypeExpr(ctx, gp.defaultType);
				}
			}
			j = j + 1;
		}
		return out;
	}

	static function putActiveTypeParam(ctx:TypeCtx, name:String, info:GenericParamInfo):Void {
		if (!ctx.activeTypeParams.exists(name)) {
			ctx.activeTypeParamNames.push(name);
		}
		ctx.activeTypeParams.set(name, info);
	}

	static function saveActiveTypeParams(ctx:TypeCtx):{ map:HashMap<String, GenericParamInfo>, names:Array<String> } {
		var saved = new HashMap<String, GenericParamInfo>();
		var savedNames:Array<String> = [];
		var i = 0;
		while (i < ctx.activeTypeParamNames.length) {
			var k = ctx.activeTypeParamNames[i];
			var v = ctx.activeTypeParams.get(k);
			if (v != null) {
				saved.set(k, v);
				savedNames.push(k);
			}
			i = i + 1;
		}
		return { map: saved, names: savedNames };
	}

	static function restoreActiveTypeParams(ctx:TypeCtx, saved:{ map:HashMap<String, GenericParamInfo>, names:Array<String> }):Void {
		ctx.activeTypeParams = saved.map;
		ctx.activeTypeParamNames = saved.names;
	}

	static function boundsEqual(a:TraitBound, b:TraitBound, subst:HashMap<Int, BeepType>):Bool {
		if (a.moduleName != b.moduleName || a.ifaceName != b.ifaceName || a.args.length != b.args.length) {
			return false;
		}
		var i = 0;
		while (i < a.args.length) {
			if (!typesEqual(a.args[i], b.args[i], subst)) return false;
			i = i + 1;
		}
		return true;
	}

	static function matchImplTarget(
		pattern:BeepType,
		concrete:BeepType,
		localBindings:HashMap<Int, BeepType>,
		subst:HashMap<Int, BeepType>
	):Bool {
		var c = resolve(concrete, subst);
		return switch (pattern) {
			case BTTypeParam(tpId, _):
				if (localBindings.exists(tpId)) {
					var prev = localBindings.get(tpId);
					prev != null && typesEqual(prev, c, subst);
				} else {
					localBindings.set(tpId, c);
					true;
				}
			case BTNamed(pm, pn, pArgs):
				switch (c) {
					case BTNamed(cm, cn, cArgs):
						if (pm != cm || pn != cn || pArgs.length != cArgs.length) {
							false;
						} else {
							var i = 0;
							while (i < pArgs.length) {
								if (!matchImplTarget(pArgs[i], cArgs[i], localBindings, subst)) return false;
								i = i + 1;
							}
							true;
						}
					default: false;
				}
			case BTTuple(pItems):
				switch (c) {
					case BTTuple(cItems):
						if (pItems.length != cItems.length) {
							false;
						} else {
							var i = 0;
							while (i < pItems.length) {
								if (!matchImplTarget(pItems[i], cItems[i], localBindings, subst)) return false;
								i = i + 1;
							}
							true;
						}
					default: false;
				}
			default:
				typesEqual(pattern, c, subst);
		};
	}

	static function isBuiltinDisplayType(ty:BeepType):Bool {
		return switch (ty) {
			case BTUnit, BTBool, BTInt, BTInt8, BTInt16, BTInt64,
				BTUInt8, BTUInt16, BTUInt32, BTUInt64,
				BTFloat, BTFloat32, BTDecimal, BTString, BTChar, BTBytes:
				true;
			case BTNamed(_, name, args) if (name == "ArithErr" && args.length == 0):
				true;
			default:
				false;
		};
	}

	static function satisfiesBound(ctx:TypeCtx, ty:BeepType, bound:TraitBound, depth:Int):Bool {
		if (depth > MAX_BOUND_DEPTH) return false;
		var resolved = resolve(ty, ctx.subst);
		if (bound.ifaceName == "Display" && bound.args.length == 0 && isBuiltinDisplayType(resolved)) {
			return true;
		}
		if (bound.ifaceName == "Enum" && bound.args.length == 0) {
			switch (resolved) {
				case BTNamed(m, n, _):
					var enTs = lookupTypeScheme(ctx, m, n);
					if (enTs != null && enTs.isEnum) return true;
				case _:
			}
		}
		if (bound.ifaceName == "Record" && bound.args.length == 0) {
			switch (resolved) {
				case BTRecord(_): return true;
				case BTNamed(m, n, _):
					var recTs = lookupTypeScheme(ctx, m, n);
					if (recTs != null && recTs.isRecord) return true;
				case _:
			}
		}
		if (bound.ifaceName == "keys") {
			switch (resolved) {
				case BTString, BTNamed(_, "String", _): return true;
				case _:
			}
		}
		switch (resolved) {
			case BTNamed(rMod, rName, rArgs) if (rMod == bound.moduleName && rName == bound.ifaceName && rArgs.length == bound.args.length):
				var rTs = lookupTypeScheme(ctx, rMod, rName);
				if (rTs != null && rTs.isInterface) {
					var argsMatch = true;
					var aIdx = 0;
					while (aIdx < rArgs.length) {
						if (!typesEqual(rArgs[aIdx], bound.args[aIdx], ctx.subst)) {
							argsMatch = false;
							break;
						}
						aIdx = aIdx + 1;
					}
					if (argsMatch) return true;
				}
			case BTDyn(rMod, rName, rArgs) if (rMod == bound.moduleName && rName == bound.ifaceName && rArgs.length == bound.args.length):
				var argsMatch = true;
				var aIdx = 0;
				while (aIdx < rArgs.length) {
					if (!typesEqual(rArgs[aIdx], bound.args[aIdx], ctx.subst)) {
						argsMatch = false;
						break;
					}
					aIdx = aIdx + 1;
				}
				if (argsMatch) return true;
			case _:
		}
		switch (resolved) {
			case BTTypeParam(tpId, _):
				if (ctx.typeParamBounds.exists(tpId)) {
					var declared = ctx.typeParamBounds.get(tpId);
					if (declared != null) {
						var i = 0;
						while (i < declared.length) {
							if (boundsEqual(declared[i], bound, ctx.subst)) return true;
							i = i + 1;
						}
					}
				}
			default:
		}

		var impls = ctx.program.impls;
		var i = 0;
		while (i < impls.length) {
			var imp = impls[i];
			if (imp.ifaceModule == bound.moduleName
				&& imp.ifaceName == bound.ifaceName
				&& imp.ifaceArgs.length == bound.args.length) {
				var localBindings = new HashMap<Int, BeepType>();
				var ok = matchImplTarget(imp.target, resolved, localBindings, ctx.subst);
				if (ok) {
					var aIdx = 0;
					while (aIdx < imp.ifaceArgs.length) {
						if (!matchImplTarget(imp.ifaceArgs[aIdx], bound.args[aIdx], localBindings, ctx.subst)) {
							ok = false;
							break;
						}
						aIdx = aIdx + 1;
					}
				}
				if (ok) {
					var tpIdx = 0;
					while (tpIdx < imp.typeParams.length) {
						var tp = imp.typeParams[tpIdx];
						var boundTy = localBindings.get(tp.id);
						if (boundTy != null) {
							var bIdx = 0;
							while (bIdx < tp.bounds.length) {
								var reqBound = substituteBound(tp.bounds[bIdx], localBindings);
								if (!satisfiesBound(ctx, boundTy, reqBound, depth + 1)) {
									ok = false;
									break;
								}
								bIdx = bIdx + 1;
							}
						} else if (tp.bounds.length > 0) {
							ok = false;
						}
						if (!ok) break;
						tpIdx = tpIdx + 1;
					}
				}
				if (ok) return true;
			}
			i = i + 1;
		}
		// @structuralDerive applies strictly to anonymous structural records and never overrides nominal impls.
		switch (resolved) {
			case BTNamed(mn, rn, _):
				var rTs = lookupTypeScheme(ctx, mn, rn);
				if (rTs != null && rTs.isAlias && rTs.aliasTarget != null && depth < MAX_BOUND_DEPTH) {
					var exp = expandTypeAlias(ctx, rTs.aliasTarget, depth + 1, [rTs.moduleName + "." + rTs.name], bound.span);
					switch (resolve(exp, ctx.subst)) {
						case BTRecord(_): return satisfiesBound(ctx, exp, bound, depth + 1);
						case _:
					}
				}
			case BTRecord(fields):
				if (TyperTraits.isCanonicalStructuralTrait(bound.ifaceName)) {
					if (hasStructuralDeriveImpl(impls, bound.moduleName, bound.ifaceName)) {
						return TyperTraits.recordSatisfiesStructuralTrait(
							fields,
							null,
							ctx.currentModule.moduleName,
							ctx.currentModule.moduleName,
							bound.ifaceName,
							ctx.subst,
							function(m, n) return lookupTypeScheme(ctx, m, n),
							depth + 1
						);
					}
				}
			default:
		}
		if (bound.ifaceName == "Codec" && bound.args.length == 0 && (bound.moduleName == "std.json" || lookupTypeScheme(ctx, bound.moduleName, "Codec") == null)) {
			return TyperTraits.typeSatisfiesStructuralTrait(
				resolved,
				"Codec",
				ctx.currentModule.moduleName,
				ctx.subst,
				function(m, n) return lookupTypeScheme(ctx, m, n),
				depth + 1,
				new HashMap<String, Bool>()
			);
		}
		return false;
	}

	static function instantiateScheme(
		ctx:TypeCtx,
		scheme:FnScheme,
		typeArgs:Array<TypeExpr>,
		span:Span
	):{ paramTypes:Array<BeepType>, retType:BeepType } {
		var mapping = new HashMap<Int, BeepType>();
		if (typeArgs.length > 0) {
			var arityOk = true;
			if (typeArgs.length > scheme.typeParams.length) {
				arityOk = false;
			} else if (typeArgs.length < scheme.typeParams.length) {
				var c = typeArgs.length;
				while (c < scheme.typeParams.length) {
					if (scheme.typeParams[c].defaultType == null) {
						arityOk = false;
						break;
					}
					c = c + 1;
				}
			}
			if (!arityOk) {
				pushErr(
					ctx,
					TETurbofishArityMismatch,
					"turbofish on '" + scheme.name + "' expects " + scheme.typeParams.length + " type argument(s), got " + typeArgs.length,
					span
				);
			}
			var i = 0;
			while (i < scheme.typeParams.length) {
				var tp = scheme.typeParams[i];
				var instTy:BeepType = if (i < typeArgs.length) {
					resolveTypeExpr(ctx, typeArgs[i]);
				} else if (tp.defaultType != null) {
					substituteType(tp.defaultType, mapping);
				} else {
					freshTypeVar(ctx, span);
				};
				mapping.set(tp.id, instTy);
				i = i + 1;
			}
		} else {
			var i = 0;
			while (i < scheme.typeParams.length) {
				var tp = scheme.typeParams[i];
				mapping.set(tp.id, freshTypeVar(ctx, span));
				i = i + 1;
			}
		}

		// Record deferred trait bound checks.
		var bIdx = 0;
		while (bIdx < scheme.typeParams.length) {
			var tp = scheme.typeParams[bIdx];
			var instTy = mapping.get(tp.id);
			if (instTy != null) {
				var k = 0;
				while (k < tp.bounds.length) {
					ctx.pendingBounds.push({
						ty: instTy,
						bound: substituteBound(tp.bounds[k], mapping),
						span: span
					});
					k = k + 1;
				}
			}
			bIdx = bIdx + 1;
		}

		var outParams:Array<BeepType> = [];
		var p = 0;
		while (p < scheme.params.length) {
			var baseTy = substituteType(scheme.params[p].ty, mapping);
			outParams.push(scheme.params[p].isInout ? BTInout(baseTy) : baseTy);
			p = p + 1;
		}
		var outRet = substituteType(scheme.retType, mapping);
		return { paramTypes: outParams, retType: outRet };
	}

	static function lookupFnSchemeByExpr(
		ctx:TypeCtx,
		callee:Expr
	):{ scheme:Null<FnScheme>, accessDenied:Bool } {
		return switch (callee) {
			case EIdent(name, _):
				if (lookupLocal(ctx, name) != null) {
					{ scheme: null, accessDenied: false };
				} else {
					var mod = ctx.currentModule;
					if (mod.symbols.exists(name)) {
						{ scheme: lookupFnScheme(ctx, mod.moduleName, name), accessDenied: false };
					} else if (mod.importedSymbols.exists(name)) {
						var entry = mod.importedSymbols.get(name);
						{ scheme: if (entry != null) lookupFnScheme(ctx, entry.moduleName, entry.name) else null, accessDenied: false };
					} else {
						{ scheme: null, accessDenied: false };
					}
				}
			case EField(obj, field, span):
				switch (obj) {
					case EIdent(alias, _):
						if (lookupLocal(ctx, alias) == null && ctx.currentModule.importAliases.exists(alias)) {
							var targetMod = ctx.currentModule.importAliases.get(alias);
							if (targetMod != null) {
								switch (TyperSymbols.checkSymbolAccess(ctx.symbols, ctx.currentModule.moduleName, targetMod, field, span)) {
									case Ok(entry):
										{ scheme: lookupFnScheme(ctx, entry.moduleName, entry.name), accessDenied: false };
									case Err(e):
										pushErr(ctx, mapSymbolAccessError(e, false), TyperSymbols.formatError(e), span);
										{ scheme: null, accessDenied: true };
								}
							} else {
								{ scheme: null, accessDenied: false };
							}
						} else {
							{ scheme: null, accessDenied: false };
						}
					default:
						{ scheme: null, accessDenied: false };
				}
			default:
				{ scheme: null, accessDenied: false };
		};
	}

	static function isUnshadowedPreludeName(ctx:TypeCtx, name:String):Bool {
		if (lookupLocal(ctx, name) != null) return false;
		var mod = ctx.currentModule;
		return !mod.symbols.exists(name) && !mod.importedSymbols.exists(name);
	}

	static function lookupEnumVariantExprType(
		ctx:TypeCtx,
		ownerName:String,
		variantName:String,
		span:Span
	):Null<BeepType> {
		if (lookupLocal(ctx, ownerName) != null) return null;
		var mod = ctx.currentModule;
		var targetMod:Null<String> = null;
		var targetName:Null<String> = null;
		if (mod.symbols.exists(ownerName)) {
			targetMod = mod.moduleName;
			targetName = ownerName;
		} else if (mod.importedSymbols.exists(ownerName)) {
			var entry = mod.importedSymbols.get(ownerName);
			if (entry != null) {
				targetMod = entry.moduleName;
				targetName = entry.name;
			}
		}
		if (targetMod == null || targetName == null) return null;
		var ts = lookupTypeScheme(ctx, targetMod, targetName);
		if (ts == null || !ts.isEnum) return null;
		var matched:Null<BeepEnumVariant> = null;
		var vi = 0;
		while (vi < ts.variants.length) {
			if (ts.variants[vi].name == variantName) {
				matched = ts.variants[vi];
				break;
			}
			vi = vi + 1;
		}
		if (matched == null) return null;
		var mapping = new HashMap<Int, BeepType>();
		var instArgs:Array<BeepType> = [];
		var ti = 0;
		while (ti < ts.typeParams.length) {
			var tv = freshTypeVar(ctx, span);
			mapping.set(ts.typeParams[ti].id, tv);
			instArgs.push(tv);
			ti = ti + 1;
		}
		var retEnumTy = BTNamed(targetMod, targetName, instArgs);
		return switch (matched.payload) {
			case BVPUnit:
				retEnumTy;
			case BVPTuple(types):
				var pTys:Array<BeepType> = [];
				var i = 0;
				while (i < types.length) {
					pTys.push(substituteType(types[i], mapping));
					i = i + 1;
				}
				BTFn(pTys, retEnumTy, false);
			case BVPNamed(fields):
				var pTys:Array<BeepType> = [];
				var fi = 0;
				while (fi < fields.length) {
					pTys.push(substituteType(fields[fi].ty, mapping));
					fi = fi + 1;
				}
				BTFn(pTys, retEnumTy, false);
		};
	}

	static function tryCheckBuiltinOrPreludeCall(
		ctx:TypeCtx,
		callee:Expr,
		typeArgs:Array<TypeExpr>,
		args:Array<NamedOrPosArg>,
		expected:Null<BeepType>,
		span:Span
	):Null<BeepType> {
		switch (callee) {
			case EIdent(name, _):
				if (!isUnshadowedPreludeName(ctx, name)) return null;
				// Generic container type turbofish receiver: e.g. MutArray::<Int> in MutArray::<Int>.new()
				var genArity = builtinGenericArity(name);
				if (typeArgs.length > 0 && args.length == 0 && genArity >= 0) {
					if (typeArgs.length != genArity) {
						pushErr(
							ctx,
							TETurbofishArityMismatch,
							"turbofish on '" + name + "' expects " + genArity + " type argument(s), got " + typeArgs.length,
							span
						);
					}
					var instArgs:Array<BeepType> = [];
					var ti = 0;
					while (ti < genArity) {
						instArgs.push(ti < typeArgs.length ? resolveTypeExpr(ctx, typeArgs[ti]) : freshTypeVar(ctx, span));
						ti = ti + 1;
					}
					return BTNamed("", name, instArgs);
				}
				// Prelude Result/Option constructors: Ok(v), Err(e), Some(v)
				if (typeArgs.length == 0) {
					if (name == "Ok") {
						if (args.length != 1) {
							pushErr(ctx, TEArgArityMismatch, "call to 'Ok' expects 1 argument(s), got " + args.length, span);
						}
						var okTy = freshTypeVar(ctx, span);
						var errTy = freshTypeVar(ctx, span);
						var resTy = BTNamed("", "Result", [okTy, errTy]);
						if (expected != null) {
							switch (resolve(expected, ctx.subst)) {
								case BTNamed(_, "Result", eArgs) if (eArgs.length == 2):
									unify(ctx, okTy, eArgs[0], span);
									unify(ctx, errTy, eArgs[1], span);
								default:
							}
						}
						var i = 0;
						while (i < args.length) {
							if (i == 0) checkExpr(ctx, args[i].value, okTy) else synthExpr(ctx, args[i].value);
							i = i + 1;
						}
						if (expected != null) unify(ctx, resTy, expected, span);
						return resTy;
					}
					if (name == "Err") {
						if (args.length != 1) {
							pushErr(ctx, TEArgArityMismatch, "call to 'Err' expects 1 argument(s), got " + args.length, span);
						}
						var okTy = freshTypeVar(ctx, span);
						var errTy = freshTypeVar(ctx, span);
						var resTy = BTNamed("", "Result", [okTy, errTy]);
						if (expected != null) {
							switch (resolve(expected, ctx.subst)) {
								case BTNamed(_, "Result", eArgs) if (eArgs.length == 2):
									unify(ctx, okTy, eArgs[0], span);
									unify(ctx, errTy, eArgs[1], span);
								default:
							}
						}
						var i = 0;
						while (i < args.length) {
							if (i == 0) checkExpr(ctx, args[i].value, errTy) else synthExpr(ctx, args[i].value);
							i = i + 1;
						}
						if (expected != null) unify(ctx, resTy, expected, span);
						return resTy;
					}
					if (name == "Some") {
						if (args.length != 1) {
							pushErr(ctx, TEArgArityMismatch, "call to 'Some' expects 1 argument(s), got " + args.length, span);
						}
						var innerTy = freshTypeVar(ctx, span);
						var optTy = BTNamed("", "Option", [innerTy]);
						if (expected != null) {
							switch (resolve(expected, ctx.subst)) {
								case BTNamed(_, "Option", eArgs) if (eArgs.length == 1):
									unify(ctx, innerTy, eArgs[0], span);
								default:
							}
						}
						var i = 0;
						while (i < args.length) {
							if (i == 0) checkExpr(ctx, args[i].value, innerTy) else synthExpr(ctx, args[i].value);
							i = i + 1;
						}
						if (expected != null) unify(ctx, optTy, expected, span);
						return optTy;
					}
				}
			case EField(obj, field, _):
				// Static associated calls on primitive/builtin type receivers
				switch (obj) {
					case EIdent(typeName, _):
						var isStdStatic = typeName == "Dec" || typeName == "Decimal" || typeName == "Int32Array" || typeName == "Float32Array";
						var isPreludeStatic = isUnshadowedPreludeName(ctx, typeName) && (resolveBuiltinType(typeName) != null || builtinGenericArity(typeName) >= 0 || builtinPreludeArity(typeName) >= 0);
						if (isStdStatic || isPreludeStatic) {
							if (field == "new" && typeName != "Iso") {
								var aIdx = 0;
								while (aIdx < args.length) {
									synthExpr(ctx, args[aIdx].value);
									aIdx = aIdx + 1;
								}
								var genArity = builtinGenericArity(typeName);
								var retTy:BeepType = if (genArity >= 0) {
									var tArgs:Array<BeepType> = [];
									var ti = 0;
									while (ti < genArity) {
										tArgs.push(ti < typeArgs.length ? resolveTypeExpr(ctx, typeArgs[ti]) : freshTypeVar(ctx, span));
										ti = ti + 1;
									}
									BTNamed("", typeName, tArgs);
								} else {
									var bt = resolveBuiltinType(typeName);
									bt != null ? bt : freshTypeVar(ctx, span);
								};
								if (expected != null) unify(ctx, retTy, expected, span);
								return retTy;
							}
							if (typeName == "Int" && field == "parse" && args.length == 1) {
								checkExpr(ctx, args[0].value, BTString);
								var r:BeepType = BTNamed("", "Option", [BTInt]);
								if (expected != null) unify(ctx, r, expected, span);
								return r;
							}
							if (typeName == "Float" && field == "parse" && args.length == 1) {
								checkExpr(ctx, args[0].value, BTString);
								var r:BeepType = BTNamed("", "Option", [BTFloat]);
								if (expected != null) unify(ctx, r, expected, span);
								return r;
							}
							if (typeName == "Float" && field == "from" && args.length == 1) {
								synthExpr(ctx, args[0].value);
								var r:BeepType = BTFloat;
								if (expected != null) unify(ctx, r, expected, span);
								return r;
							}
							if ((typeName == "Decimal" || typeName == "Dec") && field == "fromInt" && args.length == 1) {
								checkExpr(ctx, args[0].value, BTInt);
								var r:BeepType = BTDecimal;
								if (expected != null) unify(ctx, r, expected, span);
								return r;
							}
							if ((typeName == "Decimal" || typeName == "Dec") && field == "fromString" && args.length == 1) {
								checkExpr(ctx, args[0].value, BTString);
								var r:BeepType = BTNamed("", "Option", [BTDecimal]);
								if (expected != null) unify(ctx, r, expected, span);
								return r;
							}
							if (typeName == "Int64" && field == "from" && args.length == 1) {
								synthExpr(ctx, args[0].value);
								var r:BeepType = BTInt64;
								if (expected != null) unify(ctx, r, expected, span);
								return r;
							}
							if (typeName == "Int32Array" && field == "of") {
								var ai = 0;
								while (ai < args.length) {
									checkExpr(ctx, args[ai].value, BTInt);
									ai = ai + 1;
								}
								var r:BeepType = BTNamed("std.typed", "Int32Array", []);
								if (expected != null) unify(ctx, r, expected, span);
								return r;
							}
							if (typeName == "Float32Array" && field == "of") {
								var ai = 0;
								while (ai < args.length) {
									synthExpr(ctx, args[ai].value);
									ai = ai + 1;
								}
								var r:BeepType = BTNamed("std.typed", "Float32Array", []);
								if (expected != null) unify(ctx, r, expected, span);
								return r;
							}
							if (typeName == "Iso" && field == "new" && args.length == 1) {
								var innerTy = freshTypeVar(ctx, span);
								if (expected != null) {
									switch (resolve(expected, ctx.subst)) {
										case BTNamed(_, "Iso", eArgs) if (eArgs.length == 1):
											unify(ctx, innerTy, eArgs[0], span);
										case BTUnit, BTBool, BTInt, BTInt8, BTInt16, BTInt64, BTUInt8, BTUInt16, BTUInt32, BTUInt64, BTFloat, BTFloat32, BTDecimal, BTString, BTChar, BTBytes, BTNever, BTTypeParam(_, _), BTVar(_), BTNamed(_, _, _), BTFn(_, _, _), BTTuple(_), BTInout(_), BTDyn(_, _, _), BTRecord(_), BTUnion(_), BTLitStr(_), BTLitInt(_), BTLitBool(_):
									}
								}
								var resTy = synthExpr(ctx, args[0].value);
								switch (resolve(resTy, ctx.subst)) {
									case BTFn(_, retTy, _):
										unify(ctx, retTy, innerTy, span);
									case BTUnit, BTBool, BTInt, BTInt8, BTInt16, BTInt64, BTUInt8, BTUInt16, BTUInt32, BTUInt64, BTFloat, BTFloat32, BTDecimal, BTString, BTChar, BTBytes, BTNever, BTTypeParam(_, _), BTVar(_), BTNamed(_, _, _), BTTuple(_), BTInout(_), BTDyn(_, _, _), BTRecord(_), BTUnion(_), BTLitStr(_), BTLitInt(_), BTLitBool(_):
										unify(ctx, resTy, innerTy, span);
								}
								var r:BeepType = BTNamed("", "Iso", [innerTy]);
								if (expected != null) unify(ctx, r, expected, span);
								return r;
							}
							if (typeName == "Set" && field == "new" && args.length <= 1) {
								if (args.length == 1) synthExpr(ctx, args[0].value);
								var elemTy = freshTypeVar(ctx, span);
								var r:BeepType = BTNamed("", "Set", [elemTy]);
								if (expected != null) unify(ctx, r, expected, span);
								return r;
							}
							if ((typeName == "Map" || typeName == "MutMap") && field == "new" && args.length <= 1) {
								if (args.length == 1) synthExpr(ctx, args[0].value);
								var kTy = freshTypeVar(ctx, span);
								var vTy = freshTypeVar(ctx, span);
								var r:BeepType = BTNamed("", typeName, [kTy, vTy]);
								if (expected != null) unify(ctx, r, expected, span);
								return r;
							}
							if (typeName == "String" && field == "fromBytes" && args.length == 1) {
								checkExpr(ctx, args[0].value, BTBytes);
								var r:BeepType = BTNamed("", "Option", [BTString]);
								if (expected != null) unify(ctx, r, expected, span);
								return r;
							}
							if (typeName == "UInt32" && field == "tryFrom" && args.length == 1) {
								synthExpr(ctx, args[0].value);
								var r:BeepType = BTNamed("", "Option", [BTUInt32]);
								if (expected != null) unify(ctx, r, expected, span);
								return r;
							}
							if (typeName == "UInt16" && field == "tryFrom" && args.length == 1) {
								synthExpr(ctx, args[0].value);
								var r:BeepType = BTNamed("", "Option", [BTUInt16]);
								if (expected != null) unify(ctx, r, expected, span);
								return r;
							}
							if (typeName == "UInt32" && field == "from" && args.length == 1) {
								synthExpr(ctx, args[0].value);
								var r:BeepType = BTUInt32;
								if (expected != null) unify(ctx, r, expected, span);
								return r;
							}
							if (typeName == "Int" && field == "from" && args.length == 1) {
								synthExpr(ctx, args[0].value);
								var r:BeepType = BTInt;
								if (expected != null) unify(ctx, r, expected, span);
								return r;
							}
							if (typeName == "Option" && field == "Some" && args.length == 1) {
								var innerTy = freshTypeVar(ctx, span);
								var optTy = BTNamed("", "Option", [innerTy]);
								if (expected != null) {
									switch (resolve(expected, ctx.subst)) {
										case BTNamed(_, "Option", eArgs) if (eArgs.length == 1):
											unify(ctx, innerTy, eArgs[0], span);
										case _:
									}
								}
								checkExpr(ctx, args[0].value, innerTy);
								if (expected != null) unify(ctx, optTy, expected, span);
								return optTy;
							}
							if (typeName == "Result" && field == "Ok" && args.length == 1) {
								var okTy = freshTypeVar(ctx, span);
								var errTy = freshTypeVar(ctx, span);
								var resTy = BTNamed("", "Result", [okTy, errTy]);
								checkExpr(ctx, args[0].value, okTy);
								if (expected != null) unify(ctx, resTy, expected, span);
								return resTy;
							}
							if (typeName == "Result" && field == "Err" && args.length == 1) {
								var okTy = freshTypeVar(ctx, span);
								var errTy = freshTypeVar(ctx, span);
								var resTy = BTNamed("", "Result", [okTy, errTy]);
								checkExpr(ctx, args[0].value, errTy);
								if (expected != null) unify(ctx, resTy, expected, span);
								return resTy;
							}
							if (typeName == "Html" && (field == "option" || field == "select")) {
								var hi = 0;
								while (hi < args.length) {
									var ha = args[hi];
									if (ha.name == "onChange") {
										checkExpr(ctx, ha.value, BTFn([BTString], BTUnit, false));
									} else if (ha.name == "options") {
										checkExpr(ctx, ha.value, BTNamed("", "Array", [BTNamed("", "Html", [])]));
									} else {
										synthExpr(ctx, ha.value);
									}
									hi = hi + 1;
								}
								var r:BeepType = BTNamed("", "Html", []);
								if (expected != null) unify(ctx, r, expected, span);
								return r;
							}
							if (typeName == "Record" && field == "fromKeys" && args.length == 2) {
								var keysTy = resolve(synthExpr(ctx, args[0].value), ctx.subst);
								var keyElemTy:BeepType = switch (keysTy) {
									case BTNamed(_, "Array", kArgs) if (kArgs.length == 1): kArgs[0];
									case _: freshTypeVar(ctx, span);
								};
								var valTy = freshTypeVar(ctx, span);
								checkExpr(ctx, args[1].value, BTFn([keyElemTy], valTy, false));
								var r:BeepType = BTNamed("std", "EnumRecord", [keyElemTy, resolve(valTy, ctx.subst)]);
								if (expected != null) unify(ctx, r, expected, span);
								return r;
							}
						}
						// Imported std.bytes / std.unicode static constructors
						if (typeName == "Buffer" && field == "writer") {
							var ai = 0;
							while (ai < args.length) {
								synthExpr(ctx, args[ai].value);
								ai = ai + 1;
							}
							var r:BeepType = BTNamed("std.bytes", "ByteWriter", []);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
						if (typeName == "Buffer" && field == "fromUtf8" && args.length == 1) {
							checkExpr(ctx, args[0].value, BTString);
							var r:BeepType = BTBytes;
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
						if (typeName == "ByteReader" && (field == "fromView" || field == "fromBytes") && args.length == 1) {
							synthExpr(ctx, args[0].value);
							var r:BeepType = BTNamed("std.bytes", "ByteReader", []);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
						if (typeName == "CodePoint" && field == "tryFrom" && args.length == 1) {
							synthExpr(ctx, args[0].value);
							var r:BeepType = BTNamed("", "Option", [BTNamed("std.unicode", "CodePoint", [])]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
					case ECall(EIdent(typeName, _), recvTypeArgs, recvArgs, _):
						// MutArray::<Int>.new() parses as EField(ECall(EIdent("MutArray"), [Int], []), "new")
						if (recvArgs.length == 0 && recvTypeArgs.length > 0 && isUnshadowedPreludeName(ctx, typeName) && builtinGenericArity(typeName) >= 0) {
							var recvTy = tryCheckBuiltinOrPreludeCall(ctx, EIdent(typeName, span), recvTypeArgs, [], null, span);
							if (recvTy != null && field == "new") {
								var aIdx = 0;
								while (aIdx < args.length) {
									synthExpr(ctx, args[aIdx].value);
									aIdx = aIdx + 1;
								}
								if (expected != null) unify(ctx, recvTy, expected, span);
								return recvTy;
							}
						}
					default:
				}
				// User-defined enum variant constructor calls (e.g. ParseErr.BadInt(s))
				switch (obj) {
					case EIdent(ownerName, _):
						if (lookupEnumVariantExprType(ctx, ownerName, field, span) != null) {
							return null;
						}
					default:
				}
				// Builtin instance methods on Decimal, MutArray, Array, Option, Result
				var recvTy = resolve(synthExpr(ctx, obj), ctx.subst);
				if (isDecimalType(recvTy) && field == "setScale" && args.length == 2) {
					checkExpr(ctx, args[0].value, BTInt);
					switch (args[1].value) {
						case EIdent(sh, _) if (sh.length > 1 && sh.charAt(0) == "."):
						default:
							synthExpr(ctx, args[1].value);
					}
					var r:BeepType = BTDecimal;
					if (expected != null) unify(ctx, r, expected, span);
					return r;
				}
				if (isDecimalType(recvTy) && field == "toText") {
					var ai = 0;
					while (ai < args.length) {
						synthExpr(ctx, args[ai].value);
						ai = ai + 1;
					}
					var r:BeepType = BTString;
					if (expected != null) unify(ctx, r, expected, span);
					return r;
				}
				if (isDecimalType(recvTy) && field == "compare" && args.length == 1) {
					synthExpr(ctx, args[0].value);
					var r:BeepType = BTNamed(ctx.currentModule.moduleName, "Ordering", []);
					if (expected != null) unify(ctx, r, expected, span);
					return r;
				}
				switch (recvTy) {
					case BTString:
						if (field == "utf8ByteLength" && args.length == 0) {
							if (expected != null) unify(ctx, BTInt, expected, span);
							return BTInt;
						}
						if (field == "utf16ToCodePointOffset" && args.length == 1) {
							synthExpr(ctx, args[0].value);
							if (expected != null) unify(ctx, BTInt, expected, span);
							return BTInt;
						}
						if (field == "codePointAt" && args.length == 1) {
							synthExpr(ctx, args[0].value);
							var r:BeepType = BTNamed("", "Option", [BTNamed("std.unicode", "CodePoint", [])]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
						if (field == "compare" && args.length == 1) {
							checkExpr(ctx, args[0].value, BTString);
							var r:BeepType = BTNamed(ctx.currentModule.moduleName, "Ordering", []);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
						if ((field == "trim" || field == "toLowerCase" || field == "toUpperCase" || field == "toLowerAscii" || field == "toUpperAscii") && args.length == 0) {
							if (expected != null) unify(ctx, BTString, expected, span);
							return BTString;
						}
					case BTInt:
						var arithErrTy:BeepType = BTNamed("std.arith", "ArithErr", []);
						if ((field == "checkedAdd" || field == "checkedSub" || field == "checkedMul" || field == "checkedDiv" || field == "checkedRem") && args.length == 1) {
							checkExpr(ctx, args[0].value, BTInt);
							var r:BeepType = BTNamed("", "Result", [BTInt, arithErrTy]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
						if (field == "checkedNeg" && args.length == 0) {
							var r:BeepType = BTNamed("", "Result", [BTInt, arithErrTy]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
						if (field == "toF64" && args.length == 0) {
							if (expected != null) unify(ctx, BTFloat, expected, span);
							return BTFloat;
						}
						if (field == "toF32" && args.length == 0) {
							if (expected != null) unify(ctx, BTFloat32, expected, span);
							return BTFloat32;
						}
					case BTInt64:
						var arithErrTy:BeepType = BTNamed("std.arith", "ArithErr", []);
						if ((field == "checkedAdd" || field == "checkedSub" || field == "checkedMul" || field == "checkedDiv" || field == "checkedRem") && args.length == 1) {
							checkExpr(ctx, args[0].value, BTInt64);
							var r:BeepType = BTNamed("", "Result", [BTInt64, arithErrTy]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
						if (field == "checkedNeg" && args.length == 0) {
							var r:BeepType = BTNamed("", "Result", [BTInt64, arithErrTy]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
						if (field == "toI32Checked" && args.length == 0) {
							var r:BeepType = BTNamed("", "Result", [BTInt, arithErrTy]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
					case BTFloat:
						if (field == "toF32" && args.length == 0) {
							if (expected != null) unify(ctx, BTFloat32, expected, span);
							return BTFloat32;
						}
						if (field == "toF64" && args.length == 0) {
							if (expected != null) unify(ctx, BTFloat, expected, span);
							return BTFloat;
						}
					case BTFloat32:
						if (field == "toF64" && args.length == 0) {
							if (expected != null) unify(ctx, BTFloat, expected, span);
							return BTFloat;
						}
						if (field == "toF32" && args.length == 0) {
							if (expected != null) unify(ctx, BTFloat32, expected, span);
							return BTFloat32;
						}
					case BTDecimal | BTNamed("std.decimal", "Decimal", _):
						var arithErrTy:BeepType = BTNamed("std.arith", "ArithErr", []);
						if ((field == "checkedAdd" || field == "checkedSub" || field == "checkedMul" || field == "checkedDiv" || field == "checkedRem" || field == "divExact") && args.length == 1) {
							checkExpr(ctx, args[0].value, BTDecimal);
							var r:BeepType = BTNamed("", "Result", [BTDecimal, arithErrTy]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
						if (field == "checkedNeg" && args.length == 0) {
							var r:BeepType = BTNamed("", "Result", [BTDecimal, arithErrTy]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
						if (field == "div" && args.length == 3) {
							checkExpr(ctx, args[0].value, BTDecimal);
							checkExpr(ctx, args[1].value, BTInt);
							synthExpr(ctx, args[2].value);
							if (expected != null) unify(ctx, BTDecimal, expected, span);
							return BTDecimal;
						}
						if (field == "setScale" && args.length == 2) {
							checkExpr(ctx, args[0].value, BTInt);
							synthExpr(ctx, args[1].value);
							if (expected != null) unify(ctx, BTDecimal, expected, span);
							return BTDecimal;
						}
					case BTUInt32:
						if (field == "toI32Checked" && args.length == 0) {
							var r:BeepType = BTNamed("", "Result", [BTInt, BTString]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
					case BTBytes:
						if (field == "sliceView" && args.length == 2) {
							checkExpr(ctx, args[0].value, BTInt);
							checkExpr(ctx, args[1].value, BTInt);
							var r:BeepType = BTNamed("std.bytes", "BytesView", []);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
						if (field == "sliceCopy" && args.length == 2) {
							checkExpr(ctx, args[0].value, BTInt);
							checkExpr(ctx, args[1].value, BTInt);
							var r:BeepType = BTBytes;
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
						if (field == "u32leAt" && args.length == 1) {
							checkExpr(ctx, args[0].value, BTInt);
							var r:BeepType = BTNamed("", "Result", [BTUInt32, BTNamed("std.bytes", "ReadError", [])]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
					case BTNamed("std.bytes", "ByteReader", _):
						var ai = 0;
						while (ai < args.length) {
							synthExpr(ctx, args[ai].value);
							ai = ai + 1;
						}
						var readErrTy:BeepType = BTNamed("std.bytes", "ReadError", []);
						var r:Null<BeepType> = if (field == "bytes" && args.length == 1) {
							BTNamed("", "Result", [BTBytes, readErrTy]);
						} else if (field == "u16le" && args.length == 0) {
							BTNamed("", "Result", [BTUInt16, readErrTy]);
						} else if (field == "u32le" && args.length == 0) {
							BTNamed("", "Result", [BTUInt32, readErrTy]);
						} else if (field == "f32le" && args.length == 0) {
							BTNamed("", "Result", [BTFloat32, readErrTy]);
						} else if (field == "f64le" && args.length == 0) {
							BTNamed("", "Result", [BTFloat, readErrTy]);
						} else if (field == "u8" && args.length == 0) {
							BTNamed("", "Result", [BTUInt8, readErrTy]);
						} else if (field == "utf8" && args.length == 1) {
							BTNamed("", "Result", [BTString, readErrTy]);
						} else {
							null;
						};
						if (r != null) {
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
					case BTNamed("std.bytes", "ByteWriter", _):
						var ai = 0;
						while (ai < args.length) {
							synthExpr(ctx, args[ai].value);
							ai = ai + 1;
						}
						if (field == "bytes" || field == "u16le" || field == "u32le" || field == "f32le" || field == "f64le" || field == "u8" || field == "utf8") {
							if (expected != null) unify(ctx, BTUnit, expected, span);
							return BTUnit;
						}
						if (field == "writtenView" && args.length == 0) {
							var r:BeepType = BTNamed("std.bytes", "BytesView", []);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
						if (field == "finish" && args.length == 0) {
							var r:BeepType = BTNamed("std.bytes", "Buffer", []);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
					case BTNamed(_, "MutArray", mArgs) if (mArgs.length == 1):
						if (field == "push" && args.length == 1) {
							checkExpr(ctx, args[0].value, mArgs[0]);
							if (expected != null) unify(ctx, BTUnit, expected, span);
							return BTUnit;
						}
						if (field == "freeze" && args.length == 0) {
							var r:BeepType = BTNamed("", "Array", [mArgs[0]]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
					case BTNamed(_, "Array", aArgs) if (aArgs.length == 1):
						if (field == "map" && args.length == 1) {
							var outElemTy = freshTypeVar(ctx, span);
							if (expected != null) {
								switch (resolve(expected, ctx.subst)) {
									case BTNamed(_, "Array", eArgs) if (eArgs.length == 1):
										unify(ctx, outElemTy, eArgs[0], span);
									case BTUnit, BTBool, BTInt, BTInt8, BTInt16, BTInt64, BTUInt8, BTUInt16, BTUInt32, BTUInt64, BTFloat, BTFloat32, BTDecimal, BTString, BTChar, BTBytes, BTNever, BTTypeParam(_, _), BTVar(_), BTNamed(_, _, _), BTFn(_, _, _), BTTuple(_), BTInout(_), BTDyn(_, _, _), BTRecord(_), BTUnion(_), BTLitStr(_), BTLitInt(_), BTLitBool(_):
								}
							}
							checkExpr(ctx, args[0].value, BTFn([aArgs[0]], outElemTy, false));
							var r:BeepType = BTNamed("", "Array", [outElemTy]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
						if (field == "find" && args.length == 1) {
							checkExpr(ctx, args[0].value, BTFn([aArgs[0]], BTBool, false));
							var r:BeepType = BTNamed("", "Option", [aArgs[0]]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
						if (field == "filter" && args.length == 1) {
							checkExpr(ctx, args[0].value, BTFn([aArgs[0]], BTBool, false));
							var r:BeepType = BTNamed("", "Array", [aArgs[0]]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
						if (field == "contains" && args.length == 1) {
							checkExpr(ctx, args[0].value, aArgs[0]);
							if (expected != null) unify(ctx, BTBool, expected, span);
							return BTBool;
						}
						if (field == "sortBy" && args.length == 1) {
							var ordTy:BeepType = BTNamed(ctx.currentModule.moduleName, "Ordering", []);
							checkExpr(ctx, args[0].value, BTFn([aArgs[0], aArgs[0]], ordTy, false));
							var r:BeepType = BTNamed("", "Array", [aArgs[0]]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
						if (field == "mapWithIndex" && args.length == 1) {
							var outElemTy = freshTypeVar(ctx, span);
							if (expected != null) {
								switch (resolve(expected, ctx.subst)) {
									case BTNamed(_, "Array", eArgs) if (eArgs.length == 1):
										unify(ctx, outElemTy, eArgs[0], span);
									case BTUnit, BTBool, BTInt, BTInt8, BTInt16, BTInt64, BTUInt8, BTUInt16, BTUInt32, BTUInt64, BTFloat, BTFloat32, BTDecimal, BTString, BTChar, BTBytes, BTNever, BTTypeParam(_, _), BTVar(_), BTNamed(_, _, _), BTFn(_, _, _), BTTuple(_), BTInout(_), BTDyn(_, _, _), BTRecord(_), BTUnion(_), BTLitStr(_), BTLitInt(_), BTLitBool(_):
								}
							}
							checkExpr(ctx, args[0].value, BTFn([aArgs[0], BTInt], outElemTy, false));
							var r:BeepType = BTNamed("", "Array", [outElemTy]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
						if (field == "join" && args.length == 1) {
							checkExpr(ctx, args[0].value, BTString);
							if (expected != null) unify(ctx, BTString, expected, span);
							return BTString;
						}
					case BTNamed(_, "Set", sArgs) if (sArgs.length == 1):
						if (field == "contains" && args.length == 1) {
							checkExpr(ctx, args[0].value, sArgs[0]);
							if (expected != null) unify(ctx, BTBool, expected, span);
							return BTBool;
						}
						if (field == "insert" && args.length == 1) {
							checkExpr(ctx, args[0].value, sArgs[0]);
							var r:BeepType = BTNamed("", "Set", [sArgs[0]]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
					case BTNamed(_, "Map", mArgs) if (mArgs.length == 2):
						if (field == "get" && args.length == 1) {
							checkExpr(ctx, args[0].value, mArgs[0]);
							var r:BeepType = BTNamed("", "Option", [mArgs[1]]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
						if (field == "insert" && args.length == 2) {
							checkExpr(ctx, args[0].value, mArgs[0]);
							checkExpr(ctx, args[1].value, mArgs[1]);
							var r:BeepType = BTNamed("", "Map", [mArgs[0], mArgs[1]]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
					case BTNamed(_, "MutMap", mmArgs) if (mmArgs.length == 2):
						if (field == "get" && args.length == 1) {
							checkExpr(ctx, args[0].value, mmArgs[0]);
							var r:BeepType = BTNamed("", "Option", [mmArgs[1]]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
						if (field == "set" && args.length == 2) {
							checkExpr(ctx, args[0].value, mmArgs[0]);
							checkExpr(ctx, args[1].value, mmArgs[1]);
							if (expected != null) unify(ctx, BTUnit, expected, span);
							return BTUnit;
						}
						if (field == "freeze" && args.length == 0) {
							var r:BeepType = BTNamed("", "Map", [mmArgs[0], mmArgs[1]]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
						if (field == "remove" && args.length == 1) {
							checkExpr(ctx, args[0].value, mmArgs[0]);
							var r:BeepType = BTNamed("", "Option", [mmArgs[1]]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
					case BTNamed(_, "Option", oArgs) if (oArgs.length == 1):
						if (field == "okOr" && args.length == 1) {
							var errTy = freshTypeVar(ctx, span);
							if (expected != null) {
								switch (resolve(expected, ctx.subst)) {
									case BTNamed(_, "Result", eArgs) if (eArgs.length == 2):
										unify(ctx, oArgs[0], eArgs[0], span);
										unify(ctx, errTy, eArgs[1], span);
									default:
								}
							}
							checkExpr(ctx, args[0].value, errTy);
							var r:BeepType = BTNamed("", "Result", [oArgs[0], errTy]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
					case BTNamed(_, "Result", rArgs) if (rArgs.length == 2):
						if (field == "mapErr" && args.length == 1) {
							var newErrTy = freshTypeVar(ctx, span);
							checkExpr(ctx, args[0].value, BTFn([rArgs[1]], newErrTy, false));
							var r:BeepType = BTNamed("", "Result", [rArgs[0], newErrTy]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
						if (field == "map" && args.length == 1) {
							var newOkTy = freshTypeVar(ctx, span);
							checkExpr(ctx, args[0].value, BTFn([rArgs[0]], newOkTy, false));
							var r:BeepType = BTNamed("", "Result", [newOkTy, rArgs[1]]);
							if (expected != null) unify(ctx, r, expected, span);
							return r;
						}
					default:
				}
			default:
		}
		return null;
	}

	static function checkCall(
		ctx:TypeCtx,
		callee:Expr,
		typeArgs:Array<TypeExpr>,
		args:Array<NamedOrPosArg>,
		expected:Null<BeepType>,
		span:Span
	):BeepType {
		if (TyperEffects.isForbiddenCheckedBlockCall(callee, args)) {
			TyperEffects.rejectForbiddenCheckedBlock(span, ctx.errors);
			var blkIdx = 0;
			while (blkIdx < args.length) {
				synthExpr(ctx, args[blkIdx].value);
				blkIdx = blkIdx + 1;
			}
			return expected != null ? expected : freshTypeVar(ctx, span);
		}
		var mathCall = TyperNumerics.classifyMathCall(callee);
		if (mathCall != null) {
			if (mathCall.isForbiddenFma) {
				TyperNumerics.rejectForbiddenFma(mathCall.fnName, span, ctx.errors);
				var fIdx = 0;
				while (fIdx < args.length) {
					synthExpr(ctx, args[fIdx].value);
					fIdx = fIdx + 1;
				}
				return expected != null ? expected : BTFloat;
			}
			var wantArity = TyperNumerics.mathFnArity(mathCall.fnName);
			if (args.length != wantArity) {
				pushErr(
					ctx,
					TEArgArityMismatch,
					"call to '" + mathCall.modulePath + "." + mathCall.fnName + "' expects " + wantArity + " argument(s), got " + args.length,
					span
				);
			}
			var mIdx = 0;
			while (mIdx < args.length) {
				checkExpr(ctx, args[mIdx].value, BTFloat);
				mIdx = mIdx + 1;
			}
			ctx.program.mathCalls.push({
				span: span,
				modulePath: mathCall.modulePath,
				fnName: mathCall.fnName,
				tier: mathCall.tier,
				maxUlpLabel: TyperNumerics.mathTierUlpLabel(mathCall.tier)
			});
			if (expected != null) {
				unify(ctx, BTFloat, expected, span);
			}
			return BTFloat;
		}
		if (TyperEffects.isPanicCall(callee)) {
			var pIdx = 0;
			while (pIdx < args.length) {
				if (pIdx == 0) {
					checkExpr(ctx, args[pIdx].value, BTString);
				} else {
					synthExpr(ctx, args[pIdx].value);
				}
				pIdx = pIdx + 1;
			}
			return TyperEffects.checkPanicCall(args, span, ctx.errors);
		}
		switch (callee) {
			case EIdent(name, iSpan) if (TyperEffects.isForbiddenUnwrapMethod(name)):
				var uIdx = 0;
				while (uIdx < args.length) {
					synthExpr(ctx, args[uIdx].value);
					uIdx = uIdx + 1;
				}
				TyperEffects.rejectForbiddenUnwrap(name, iSpan, ctx.errors);
				return expected != null ? expected : freshTypeVar(ctx, span);
			case EField(obj, field, fSpan):
				if (TyperEffects.isForbiddenUnwrapMethod(field)) {
					synthExpr(ctx, obj);
					var uIdx = 0;
					while (uIdx < args.length) {
						synthExpr(ctx, args[uIdx].value);
						uIdx = uIdx + 1;
					}
					TyperEffects.rejectForbiddenUnwrap(field, fSpan, ctx.errors);
					return expected != null ? expected : freshTypeVar(ctx, span);
				}
				var fieldLookup = lookupFnSchemeByExpr(ctx, callee);
				if (fieldLookup.accessDenied) {
					var aIdx = 0;
					while (aIdx < args.length) {
						synthExpr(ctx, args[aIdx].value);
						aIdx = aIdx + 1;
					}
					return expected != null ? expected : freshTypeVar(ctx, span);
				}
				if (fieldLookup.scheme == null) {
					if (TyperNumerics.isNumericConversionMethod(field)) {
						var convObjTy = resolve(synthExpr(ctx, obj), ctx.subst);
						var convArgIdx = 0;
						while (convArgIdx < args.length) {
							synthExpr(ctx, args[convArgIdx].value);
							convArgIdx = convArgIdx + 1;
						}
						var convRet = TyperNumerics.checkConversionMethod(
							field,
							convObjTy,
							args.length,
							ctx.subst,
							span,
							ctx.errors,
							ctx.program.floatRoles
						);
						if (convRet != null) {
							if (expected != null) {
								unify(ctx, convRet, expected, span);
							}
							return convRet;
						}
					}
					var arithSpec = TyperEffects.lookupArithMethod(field);
					if (arithSpec != null) {
						var objTy = resolve(synthExpr(ctx, obj), ctx.subst);
						var isUnresolvedRecv = switch (objTy) {
							case BTVar(_): true;
							default: false;
						};
						var retTy:BeepType = if (isUnresolvedRecv) {
							if (arithSpec.returnsResult) {
								BTNamed("", "Result", [objTy, BTNamed("", "ArithErr", [])]);
							} else {
								objTy;
							}
						} else {
							TyperEffects.checkArithMethod(arithSpec, objTy, args.length, ctx.subst, span, ctx.errors);
						};
						var aIdx = 0;
						while (aIdx < args.length) {
							if (!arithSpec.unary && aIdx == 0) {
								checkExpr(ctx, args[aIdx].value, objTy);
							} else {
								synthExpr(ctx, args[aIdx].value);
							}
							aIdx = aIdx + 1;
						}
						if (isUnresolvedRecv) {
							var pendingArith:PendingArithCheck = {
								spec: arithSpec,
								receiverTy: objTy,
								argCount: args.length,
								expectedResultTy: retTy,
								span: span
							};
							ctx.pendingArithChecks.push(pendingArith);
						}
						if (expected != null) {
							unify(ctx, retTy, expected, span);
						}
						return retTy;
					}
				}
			default:
		}
		var lookup = lookupFnSchemeByExpr(ctx, callee);
		if (lookup.accessDenied) {
			var aIdx = 0;
			while (aIdx < args.length) {
				synthExpr(ctx, args[aIdx].value);
				aIdx = aIdx + 1;
			}
			return expected != null ? expected : freshTypeVar(ctx, span);
		}
		var scheme = lookup.scheme;
		if (scheme != null) {
			var inst = instantiateScheme(ctx, scheme, typeArgs, span);
			if (args.length != inst.paramTypes.length) {
				pushErr(
					ctx,
					TEArgArityMismatch,
					"call to '" + scheme.name + "' expects " + inst.paramTypes.length + " argument(s), got " + args.length,
					span
				);
			}
			var i = 0;
			while (i < args.length) {
				var a = args[i];
				ctx.lastExprOrigin = null;
				var actualArgTy:BeepType;
				if (i < inst.paramTypes.length) {
					var paramTy = inst.paramTypes[i];
					var expectedArgTy = switch (resolve(paramTy, ctx.subst)) {
						case BTInout(inner): inner;
						default: paramTy;
					};
					actualArgTy = checkExpr(ctx, a.value, expectedArgTy);
				} else {
					actualArgTy = synthExpr(ctx, a.value);
				}
				if (scheme.isHostBoundary) {
					TyperRecords.checkHostBoundaryArg(
						actualArgTy,
						ctx.lastExprOrigin,
						ctx.subst,
						scheme.name,
						a.span,
						ctx.errors
					);
				}
				ctx.lastExprOrigin = null;
				i = i + 1;
			}
			if (expected != null) {
				unify(ctx, inst.retType, expected, span);
			}
			return inst.retType;
		}

		var builtinCallTy = tryCheckBuiltinOrPreludeCall(ctx, callee, typeArgs, args, expected, span);
		if (builtinCallTy != null) {
			return builtinCallTy;
		}

		if (typeArgs.length > 0) {
			pushErr(
				ctx,
				TETurbofishArityMismatch,
				"turbofish type arguments are only allowed on generic function calls",
				span
			);
		}
		var calleeTy = resolve(synthExpr(ctx, callee), ctx.subst);
		return switch (calleeTy) {
			case BTFn(params, ret, _):
				if (args.length != params.length) {
					pushErr(
						ctx,
						TEArgArityMismatch,
						"function value call expects " + params.length + " argument(s), got " + args.length,
						span
					);
				}
				var i = 0;
				while (i < args.length) {
					if (i < params.length) {
						checkExpr(ctx, args[i].value, params[i]);
					} else {
						synthExpr(ctx, args[i].value);
					}
					i = i + 1;
				}
				if (expected != null) {
					unify(ctx, ret, expected, span);
				}
				ret;
			case BTVar(_):
				var argTypes:Array<BeepType> = [];
				var i = 0;
				while (i < args.length) {
					argTypes.push(synthExpr(ctx, args[i].value));
					i = i + 1;
				}
				var retVar = expected != null ? expected : freshTypeVar(ctx, span);
				unify(ctx, calleeTy, BTFn(argTypes, retVar, false), span);
				retVar;
			default:
				pushErr(ctx, TENotCallable, "expression of type " + typeToString(calleeTy, ctx.subst) + " is not callable", span);
				freshTypeVar(ctx, span);
		};
	}

	static function checkClosure(
		ctx:TypeCtx,
		params:Array<Param>,
		retAnn:Null<TypeExpr>,
		isFlow:Bool,
		body:FnBody,
		expected:Null<BeepType>,
		span:Span
	):BeepType {
		var expParams:Null<Array<BeepType>> = null;
		var expRet:Null<BeepType> = null;
		if (expected != null) {
			switch (resolve(expected, ctx.subst)) {
				case BTFn(ps, rt, _):
					expParams = ps;
					expRet = rt;
				default:
			}
		}
		if (expParams != null && params.length != expParams.length) {
			pushErr(
				ctx,
				TEArgArityMismatch,
				"closure expects " + expParams.length + " parameter(s), got " + params.length,
				span
			);
		}
		var savedRet = ctx.currentRetType;
		pushScope(ctx);
		var paramTypes:Array<BeepType> = [];
		var i = 0;
		while (i < params.length) {
			var p = params[i];
			var pTy:BeepType;
			if (p.ty != null) {
				pTy = resolveTypeExpr(ctx, p.ty);
				if (expParams != null && i < expParams.length) {
					unify(ctx, pTy, expParams[i], p.span);
				}
			} else if (expParams != null && i < expParams.length) {
				pTy = expParams[i];
			} else {
				pTy = freshTypeVar(ctx, p.span);
			}
			allocLocalVar(ctx, p.name, pTy, p.isMut, p.isInout, p.span);
			paramTypes.push(pTy);
			i = i + 1;
		}
		var retTy:BeepType;
		if (retAnn != null) {
			retTy = resolveTypeExpr(ctx, retAnn);
			if (expRet != null) {
				unify(ctx, retTy, expRet, span);
			}
		} else if (expRet != null) {
			retTy = expRet;
		} else {
			retTy = freshTypeVar(ctx, span);
		}
		ctx.currentRetType = retTy;
		switch (body) {
			case FExpr(ex):
				checkExpr(ctx, ex, retTy);
			case FBlock(stmts):
				var bodyTy = checkStmtListTail(ctx, stmts, retTy, span);
				unify(ctx, bodyTy, retTy, span);
		}
		popScope(ctx);
		ctx.currentRetType = savedRet;
		var fnTy = BTFn(paramTypes, retTy, isFlow);
		if (expected != null) {
			unify(ctx, fnTy, expected, span);
		}
		return fnTy;
	}

	static function checkStmtListTail(ctx:TypeCtx, stmts:Array<Stmt>, expected:Null<BeepType>, span:Span):BeepType {
		var i = 0;
		while (i < stmts.length) {
			var s = stmts[i];
			var isLast = (i == stmts.length - 1);
			if (isLast) {
				switch (s) {
					case SExpr(ex, _):
						return expected != null ? checkExpr(ctx, ex, expected) : synthExpr(ctx, ex);
					case SReturn(_, _), SBreak(_, _), SContinue(_):
						checkStmt(ctx, s);
						return BTNever;
					default:
						checkStmt(ctx, s);
				}
			} else {
				checkStmt(ctx, s);
			}
			i = i + 1;
		}
		return BTUnit;
	}

	static function bindPattern(ctx:TypeCtx, pat:Pattern, ty:BeepType, isMut:Bool):Void {
		switch (pat) {
			case PWildcard(_), PLit(_, _):
				return;
			case PIdent(name, span):
				if (name != "_") {
					var isZeroArgVariant = false;
					switch (resolve(ty, ctx.subst)) {
						case BTNamed(mn, enName, _):
							var enTs = lookupTypeScheme(ctx, mn, enName);
							if (enTs != null && enTs.isEnum) {
								var vi = 0;
								while (vi < enTs.variants.length) {
									if (enTs.variants[vi].name == name) {
										switch (enTs.variants[vi].payload) {
											case BVPUnit: isZeroArgVariant = true;
											default:
										}
										break;
									}
									vi = vi + 1;
								}
							}
						default:
					}
					if (!isZeroArgVariant) {
						allocLocalVar(ctx, name, ty, isMut, false, span);
					}
				}
			case PTuple(items, span):
				var itemTys:Array<BeepType> = [];
				var i = 0;
				while (i < items.length) {
					itemTys.push(freshTypeVar(ctx, span));
					i = i + 1;
				}
				unify(ctx, ty, BTTuple(itemTys), span);
				var j = 0;
				while (j < items.length) {
					bindPattern(ctx, items[j], itemTys[j], isMut);
					j = j + 1;
				}
			case PVariant(path, args, named, span):
				var vName = path.length > 0 ? path[path.length - 1] : "";
				var resolvedTy = resolve(ty, ctx.subst);
				var handled = false;
				switch (resolvedTy) {
					case BTNamed(mn, enName, typeArgs):
						var enTs = lookupTypeScheme(ctx, mn, enName);
						if (enTs != null && enTs.isEnum) {
							handled = true;
							var matchedVariant:Null<BeepEnumVariant> = null;
							var vi = 0;
							while (vi < enTs.variants.length) {
								if (enTs.variants[vi].name == vName) {
									matchedVariant = enTs.variants[vi];
									break;
								}
								vi = vi + 1;
							}
							if (matchedVariant == null) {
								// Unknown variant error is already reported by checkEnumMatchExhaustiveness for match arms.
								var i = 0;
								while (i < args.length) {
									bindPattern(ctx, args[i], freshTypeVar(ctx, args[i] != null ? spanOfPattern(args[i]) : span), isMut);
									i = i + 1;
								}
								var j = 0;
								while (j < named.length) {
									var nf = named[j];
									if (nf.pat != null) {
										bindPattern(ctx, nf.pat, freshTypeVar(ctx, nf.span), isMut);
									} else {
										allocLocalVar(ctx, nf.name, freshTypeVar(ctx, nf.span), isMut, false, nf.span);
									}
									j = j + 1;
								}
							} else {
								var mapping = new HashMap<Int, BeepType>();
								var mIdx = 0;
								while (mIdx < enTs.typeParams.length) {
									var argTy = mIdx < typeArgs.length ? typeArgs[mIdx] : freshTypeVar(ctx, span);
									mapping.set(enTs.typeParams[mIdx].id, argTy);
									mIdx = mIdx + 1;
								}
								switch (matchedVariant.payload) {
									case BVPUnit:
										if (args.length > 0 || named.length > 0) {
											pushErr(ctx, TEArgArityMismatch, "variant '" + enName + "." + vName + "' expects 0 payload arguments, got " + (args.length + named.length), span);
										}
									case BVPTuple(types):
										if (named.length > 0 || args.length != types.length) {
											pushErr(ctx, TEArgArityMismatch, "variant '" + enName + "." + vName + "' expects " + types.length + " positional payload argument(s), got " + args.length, span);
										}
										var i = 0;
										while (i < args.length) {
											var pTy = i < types.length ? substituteType(types[i], mapping) : freshTypeVar(ctx, spanOfPattern(args[i]));
											bindPattern(ctx, args[i], pTy, isMut);
											i = i + 1;
										}
									case BVPNamed(fields):
										if (fields.length == args.length && named.length == 0) {
											var ai = 0;
											while (ai < fields.length) {
												bindPattern(ctx, args[ai], substituteType(fields[ai].ty, mapping), isMut);
												ai = ai + 1;
											}
										} else if (args.length > 0) {
											pushErr(ctx, TEArgArityMismatch, "variant '" + enName + "." + vName + "' expects named fields, got " + args.length + " positional argument(s)", span);
										}
										var j = 0;
										while (j < named.length) {
											var nf = named[j];
											var fTy:Null<BeepType> = null;
											var fi = 0;
											while (fi < fields.length) {
												if (fields[fi].name == nf.name) {
													fTy = substituteType(fields[fi].ty, mapping);
													break;
												}
												fi = fi + 1;
											}
											if (fTy == null) {
												pushErr(ctx, TEInvalidFieldAccess, "unknown field '" + nf.name + "' on variant '" + enName + "." + vName + "'", nf.span);
												fTy = freshTypeVar(ctx, nf.span);
											}
											if (nf.pat != null) {
												bindPattern(ctx, nf.pat, fTy, isMut);
											} else {
												allocLocalVar(ctx, nf.name, fTy, isMut, false, nf.span);
											}
											j = j + 1;
										}
								}
							}
						} else if (enName == "Result" && typeArgs.length == 2 && (vName == "Ok" || vName == "Err")) {
							handled = true;
							var payloadTy = vName == "Ok" ? typeArgs[0] : typeArgs[1];
							if (named.length > 0 || args.length != 1) {
								pushErr(ctx, TEArgArityMismatch, "variant 'Result." + vName + "' expects 1 positional payload argument(s), got " + args.length, span);
							}
							var i = 0;
							while (i < args.length) {
								bindPattern(ctx, args[i], i == 0 ? payloadTy : freshTypeVar(ctx, spanOfPattern(args[i])), isMut);
								i = i + 1;
							}
						} else if (enName == "Option" && typeArgs.length == 1 && (vName == "Some" || vName == "None")) {
							handled = true;
							if (vName == "None") {
								if (args.length > 0 || named.length > 0) {
									pushErr(ctx, TEArgArityMismatch, "variant 'Option.None' expects 0 payload arguments, got " + (args.length + named.length), span);
								}
							} else {
								if (named.length > 0 || args.length != 1) {
									pushErr(ctx, TEArgArityMismatch, "variant 'Option.Some' expects 1 positional payload argument(s), got " + args.length, span);
								}
								var i = 0;
								while (i < args.length) {
									bindPattern(ctx, args[i], i == 0 ? typeArgs[0] : freshTypeVar(ctx, spanOfPattern(args[i])), isMut);
									i = i + 1;
								}
							}
						}
					default:
				}
				if (!handled) {
					var i = 0;
					while (i < args.length) {
						bindPattern(ctx, args[i], freshTypeVar(ctx, args[i] != null ? spanOfPattern(args[i]) : emptySpan(ctx.currentModule.file)), isMut);
						i = i + 1;
					}
					var j = 0;
					while (j < named.length) {
						var nf = named[j];
						if (nf.pat != null) {
							bindPattern(ctx, nf.pat, freshTypeVar(ctx, nf.span), isMut);
						} else {
							allocLocalVar(ctx, nf.name, freshTypeVar(ctx, nf.span), isMut, false, nf.span);
						}
						j = j + 1;
					}
				}
			case PRecord(_, fields, _, _):
				var i = 0;
				while (i < fields.length) {
					var rf = fields[i];
					if (rf.pat != null) {
						bindPattern(ctx, rf.pat, freshTypeVar(ctx, rf.span), isMut);
					} else {
						allocLocalVar(ctx, rf.name, freshTypeVar(ctx, rf.span), isMut, false, rf.span);
					}
					i = i + 1;
				}
			case POr(left, _, _):
				bindPattern(ctx, left, ty, isMut);
		}
	}

	static function spanOfPattern(pat:Pattern):Span {
		return switch (pat) {
			case PWildcard(s): s;
			case PIdent(_, s): s;
			case PLit(_, s): s;
			case PTuple(_, s): s;
			case PVariant(_, _, _, s): s;
			case PRecord(_, _, _, s): s;
			case POr(_, _, s): s;
		};
	}

	static function checkStmt(ctx:TypeCtx, stmt:Stmt):Void {
		switch (stmt) {
			case SLet(pat, tyAnn, init, elseBlock, span):
				ctx.lastExprOrigin = null;
				var varTy:BeepType;
				if (tyAnn != null) {
					varTy = resolveTypeExpr(ctx, tyAnn);
					checkExpr(ctx, init, varTy);
				} else {
					varTy = synthExpr(ctx, init);
				}
				TyperNumerics.recordFloatStorageRole(varTy, ctx.subst, span, "let", ctx.program.floatRoles);
				var initOrigin = ctx.lastExprOrigin;
				ctx.lastExprOrigin = null;
				if (elseBlock != null) {
					pushScope(ctx);
					checkStmtListTail(ctx, elseBlock, null, span);
					popScope(ctx);
				}
				var beforeCount = ctx.fnVars.length;
				bindPattern(ctx, pat, varTy, false);
				if (initOrigin != null && ctx.fnVars.length > beforeCount) {
					var bIdx = beforeCount;
					while (bIdx < ctx.fnVars.length) {
						ctx.varOrigins.set(ctx.fnVars[bIdx].id, initOrigin);
						bIdx = bIdx + 1;
					}
				}
			case SVar(name, tyAnn, init, span):
				ctx.lastExprOrigin = null;
				var varTy:BeepType;
				if (tyAnn != null) {
					varTy = resolveTypeExpr(ctx, tyAnn);
					checkExpr(ctx, init, varTy);
				} else {
					varTy = synthExpr(ctx, init);
				}
				TyperNumerics.recordFloatStorageRole(varTy, ctx.subst, span, "var", ctx.program.floatRoles);
				var initOrigin = ctx.lastExprOrigin;
				ctx.lastExprOrigin = null;
				var sv = allocLocalVar(ctx, name, varTy, true, false, span);
				if (initOrigin != null) {
					ctx.varOrigins.set(sv.id, initOrigin);
				}
			case SAssign(target, _, value, span):
				var tTy = synthExpr(ctx, target);
				ctx.lastExprOrigin = null;
				checkExpr(ctx, value, tTy);
				var valOrigin = ctx.lastExprOrigin;
				ctx.lastExprOrigin = null;
				switch (target) {
					case EIdent(name, _):
						var lv = lookupLocal(ctx, name);
						if (lv != null) {
							if (valOrigin != null) {
								ctx.varOrigins.set(lv.id, valOrigin);
							} else {
								ctx.varOrigins.remove(lv.id);
							}
						}
					default:
				}
			case SExpr(ex, _):
				synthExpr(ctx, ex);
			case SReturn(value, _):
				if (value != null) {
					checkExpr(ctx, value, ctx.currentRetType);
				} else {
					unify(ctx, BTUnit, ctx.currentRetType, emptySpan(ctx.currentModule.file));
				}
			case SBreak(value, _):
				if (value != null) synthExpr(ctx, value);
			case SContinue(_):
				return;
			case SDefer(inner, _):
				checkStmt(ctx, inner);
			case SFor(pat, iter, body, span):
				var iterTy = resolve(synthExpr(ctx, iter), ctx.subst);
				var elemTy:BeepType = switch (iterTy) {
					case BTNamed(_, "Array", args) if (args.length == 1): args[0];
					case BTNamed(_, "MutArray", args) if (args.length == 1): args[0];
					case BTNamed(_, "Range", args) if (args.length == 1): args[0];
					case BTBytes: BTUInt8;
					case BTNamed(_, "BytesView", _): BTUInt8;
					default: freshTypeVar(ctx, span);
				};
				pushScope(ctx);
				bindPattern(ctx, pat, elemTy, false);
				checkStmtListTail(ctx, body, null, span);
				popScope(ctx);
			case SWhile(cond, body, span):
				checkExpr(ctx, cond, BTBool);
				pushScope(ctx);
				checkStmtListTail(ctx, body, null, span);
				popScope(ctx);
			case SLoop(body, span):
				pushScope(ctx);
				checkStmtListTail(ctx, body, null, span);
				popScope(ctx);
			case SCheckpoint(label, _):
				synthExpr(ctx, label);
			case SEmit(port, value, _):
				synthExpr(ctx, port);
				synthExpr(ctx, value);
		}
	}

	static function checkExpr(ctx:TypeCtx, expr:Expr, expected:BeepType):BeepType {
		return switch (expr) {
			case EUnary(UNeg | UBitNot, EInt(_, SNone, _), span):
				var expRes = resolve(expected, ctx.subst);
				switch (expRes) {
					case BTInt, BTInt8, BTInt16, BTInt64, BTUInt8, BTUInt16, BTUInt32, BTUInt64, BTFloat, BTFloat32: expRes;
					case _:
						var actual = synthExpr(ctx, expr);
						unify(ctx, actual, expected, span);
						actual;
				};
			case EInt(_, suffix, _):
				if (TyperNumerics.checkNumericSuffix(expr, expected, ctx.subst, ctx.errors)) {
					synthExpr(ctx, expr);
				} else if (suffix == SNone) {
					var expRes = resolve(expected, ctx.subst);
					switch (expRes) {
						case BTInt8, BTInt16, BTInt64, BTUInt8, BTUInt16, BTUInt32, BTUInt64:
							expRes;
						case _:
							var actual = synthExpr(ctx, expr);
							unify(ctx, actual, expected, spanOfExpr(expr));
							actual;
					}
				} else {
					var actual = synthExpr(ctx, expr);
					unify(ctx, actual, expected, spanOfExpr(expr));
					actual;
				}
			case EFloat(_, _, _):
				if (TyperNumerics.checkNumericSuffix(expr, expected, ctx.subst, ctx.errors)) {
					synthExpr(ctx, expr);
				} else {
					var actual = synthExpr(ctx, expr);
					unify(ctx, actual, expected, spanOfExpr(expr));
					actual;
				}
			case EString(_, true, _):
				var expStr = resolve(expected, ctx.subst);
				var isBytesExp = switch (expStr) {
					case BTBytes: true;
					case BTNamed(mn, nm, ag) if (nm == "Bytes" && ag.length == 0 && (mn == "std.bytes" || mn == "")): true;
					case _: false;
				};
				if (isBytesExp) {
					expStr;
				} else {
					var actual = synthExpr(ctx, expr);
					unify(ctx, actual, expected, spanOfExpr(expr));
					actual;
				}
			case EClosure(params, retAnn, isFlow, body, span):
				checkClosure(ctx, params, retAnn, isFlow, body, expected, span);
			case ECall(callee, typeArgs, args, span):
				checkCall(ctx, callee, typeArgs, args, expected, span);
			case EArray(items, span):
				switch (resolve(expected, ctx.subst)) {
					case BTNamed(_, kind, args) if ((kind == "Array" || kind == "MutArray") && args.length == 1):
						var elemTy = args[0];
						var i = 0;
						while (i < items.length) {
							checkExpr(ctx, items[i], elemTy);
							i = i + 1;
						}
						expected;
					default:
						var actual = synthExpr(ctx, expr);
						unify(ctx, actual, expected, span);
						actual;
				}
			case ETuple(items, span):
				switch (resolve(expected, ctx.subst)) {
					case BTTuple(expItems) if (expItems.length == items.length):
						var i = 0;
						while (i < items.length) {
							checkExpr(ctx, items[i], expItems[i]);
							i = i + 1;
						}
						expected;
					default:
						var actual = synthExpr(ctx, expr);
						unify(ctx, actual, expected, span);
						actual;
				}
			case EBlock(stmts, tail, span):
				pushScope(ctx);
				var res:BeepType;
				if (tail != null) {
					var i = 0;
					while (i < stmts.length) {
						checkStmt(ctx, stmts[i]);
						i = i + 1;
					}
					res = checkExpr(ctx, tail, expected);
				} else {
					res = checkStmtListTail(ctx, stmts, expected, span);
				}
				popScope(ctx);
				res;
			case EIf(cond, thenBranch, elseBranch, span):
				checkExpr(ctx, cond, BTBool);
				pushScope(ctx);
				var thenTy = checkStmtListTail(ctx, thenBranch, expected, span);
				popScope(ctx);
				if (elseBranch != null) {
					var elseTy = checkExpr(ctx, elseBranch, expected);
					joinBranchTypes(ctx, thenTy, elseTy, span);
					expected;
				} else {
					unify(ctx, BTUnit, expected, span);
					BTUnit;
				}
			case EReturn(value, span):
				if (value != null) {
					checkExpr(ctx, value, ctx.currentRetType);
				} else {
					unify(ctx, BTUnit, ctx.currentRetType, span);
				}
				BTNever;
			default:
				var actual = synthExpr(ctx, expr);
				unify(ctx, actual, expected, spanOfExpr(expr));
				actual;
		};
	}

	static function spanOfExpr(e:Expr):Span {
		return switch (e) {
			case EInt(_, _, s): s;
			case EFloat(_, _, s): s;
			case EBool(_, s): s;
			case EString(_, _, s): s;
			case EBytes(_, s): s;
			case EInterpString(_, s): s;
			case EChar(_, s): s;
			case EUnit(s): s;
			case EIdent(_, s): s;
			case ESpecial(_, s): s;
			case EField(_, _, s): s;
			case EIndex(_, _, s): s;
			case ECall(_, _, _, s): s;
			case EUnary(_, _, s): s;
			case EBinary(_, _, _, s): s;
			case ETry(_, s): s;
			case EAwait(_, s): s;
			case EBlock(_, _, s): s;
			case EIf(_, _, _, s): s;
			case EMatch(_, _, s): s;
			case ERace(_, s): s;
			case EClosure(_, _, _, _, s): s;
			case ERecordInit(_, _, s): s;
			case EArray(_, s): s;
			case ETuple(_, s): s;
			case EMap(_, s): s;
			case EReturn(_, s): s;
			case EBreak(_, s): s;
			case EContinue(s): s;
			case EAs(_, _, s): s;
			case EFlowBlock(_, _, _, s): s;
			case ESpawn(_, s): s;
			case ECancelFlow(_, s): s;
			case EJoin(_, s): s;
		};
	}

	static function synthExpr(ctx:TypeCtx, expr:Expr):BeepType {
		return switch (expr) {
			case EInt(_, suffix, _):
				switch (suffix) {
					case SI64: BTInt64;
					case SU64: BTUInt64;
					case SDecimal: BTDecimal;
					case SMs, SSec, STick, STicks: BTNamed("std.time", "Duration", []);
					case SF32: BTFloat32;
					case SF64: BTFloat;
					default: BTInt;
				}
			case EFloat(_, suffix, _):
				switch (suffix) {
					case SF32: BTFloat32;
					case SDecimal: BTDecimal;
					default: BTFloat;
				}
			case EBool(_, _): BTBool;
			case EString(_, _, _), EInterpString(_, _): BTString;
			case EBytes(_, _): BTBytes;
			case EChar(_, _): BTChar;
			case EUnit(_): BTUnit;
			case EContinue(_), EBreak(_, _): BTNever;
			case EReturn(value, span):
				if (value != null) {
					checkExpr(ctx, value, ctx.currentRetType);
				} else {
					unify(ctx, BTUnit, ctx.currentRetType, span);
				}
				BTNever;
			case EIdent(name, span):
				var lv = lookupLocal(ctx, name);
				if (lv != null) {
					if (ctx.varOrigins.exists(lv.id)) {
						ctx.lastExprOrigin = ctx.varOrigins.get(lv.id);
					}
					lv.ty;
				} else {
					var mod = ctx.currentModule;
					if (mod.symbols.exists(name)) {
						var fnSch = lookupFnScheme(ctx, mod.moduleName, name);
						if (fnSch != null) {
							var inst = instantiateScheme(ctx, fnSch, [], span);
							BTFn(inst.paramTypes, inst.retType, fnSch.isFlow);
						} else {
							var tm = ctx.program.modules.get(mod.moduleName);
							if (tm != null && tm.constTypes.exists(name)) {
								var ct = tm.constTypes.get(name);
								ct != null ? ct : freshTypeVar(ctx, span);
							} else {
								freshTypeVar(ctx, span);
							}
						}
					} else if (mod.importedSymbols.exists(name)) {
						var entry = mod.importedSymbols.get(name);
						if (entry != null) {
							var fnSch = lookupFnScheme(ctx, entry.moduleName, entry.name);
							if (fnSch != null) {
								var inst = instantiateScheme(ctx, fnSch, [], span);
								BTFn(inst.paramTypes, inst.retType, fnSch.isFlow);
							} else {
								var tm = ctx.program.modules.get(entry.moduleName);
								if (tm != null && tm.constTypes.exists(entry.name)) {
									var ct = tm.constTypes.get(entry.name);
									ct != null ? ct : freshTypeVar(ctx, span);
								} else {
									freshTypeVar(ctx, span);
								}
							}
						} else {
							pushErr(ctx, TEUnknownIdentifier, "unknown identifier '" + name + "'", span);
							freshTypeVar(ctx, span);
						}
					} else if (name == "keys") {
						BTFn([freshTypeVar(ctx, span)], BTNamed("", "Array", [BTString]), false);
					} else if (name == "Ok") {
						var okT = freshTypeVar(ctx, span);
						var errT = freshTypeVar(ctx, span);
						BTFn([okT], BTNamed("", "Result", [okT, errT]), false);
					} else if (name == "Err") {
						var okT = freshTypeVar(ctx, span);
						var errT = freshTypeVar(ctx, span);
						BTFn([errT], BTNamed("", "Result", [okT, errT]), false);
					} else if (name == "Some") {
						var innerT = freshTypeVar(ctx, span);
						BTFn([innerT], BTNamed("", "Option", [innerT]), false);
					} else if (name == "None") {
						BTNamed("", "Option", [freshTypeVar(ctx, span)]);
					} else if (ctx.activeTypeParams.exists(name)) {
						var gp = ctx.activeTypeParams.get(name);
						gp != null ? BTTypeParam(gp.id, gp.name) : freshTypeVar(ctx, span);
					} else if (resolveBuiltinType(name) != null) {
						var bt = resolveBuiltinType(name);
						bt != null ? bt : freshTypeVar(ctx, span);
					} else if (builtinGenericArity(name) >= 0) {
						var gArity = builtinGenericArity(name);
						var gArgs:Array<BeepType> = [];
						var gi = 0;
						while (gi < gArity) {
							gArgs.push(freshTypeVar(ctx, span));
							gi = gi + 1;
						}
						BTNamed("", name, gArgs);
					} else {
						pushErr(ctx, TEUnknownIdentifier, "unknown identifier '" + name + "' in module '" + mod.moduleName + "'", span);
						freshTypeVar(ctx, span);
					}
				}
			case ESpecial(_, span):
				freshTypeVar(ctx, span);
			case EField(obj, field, span):
				switch (obj) {
					case EIdent(alias, _):
						if (lookupLocal(ctx, alias) == null && ctx.currentModule.importAliases.exists(alias)) {
							var targetMod = ctx.currentModule.importAliases.get(alias);
							if (targetMod != null) {
								switch (TyperSymbols.checkSymbolAccess(ctx.symbols, ctx.currentModule.moduleName, targetMod, field, span)) {
									case Ok(entry):
										var fnSch = lookupFnScheme(ctx, entry.moduleName, entry.name);
										if (fnSch != null) {
											var inst = instantiateScheme(ctx, fnSch, [], span);
											return BTFn(inst.paramTypes, inst.retType, fnSch.isFlow);
										}
										var tm = ctx.program.modules.get(entry.moduleName);
										if (tm != null && tm.constTypes.exists(entry.name)) {
											var ct = tm.constTypes.get(entry.name);
											return ct != null ? ct : freshTypeVar(ctx, span);
										}
										return freshTypeVar(ctx, span);
									case Err(e):
										pushErr(ctx, mapSymbolAccessError(e, false), TyperSymbols.formatError(e), span);
										return freshTypeVar(ctx, span);
								}
							}
						}
						var variantTy = lookupEnumVariantExprType(ctx, alias, field, span);
						if (variantTy != null) {
							return variantTy;
						}
						if (lookupLocal(ctx, alias) == null && ctx.activeTypeParams.exists(alias)) {
							var gp = ctx.activeTypeParams.get(alias);
							if (gp != null) {
								var tpTy = BTTypeParam(gp.id, gp.name);
								if (field == "cases") return BTNamed("", "Array", [tpTy]);
								if (field == "fromName") return BTFn([BTString], BTNamed("", "Option", [tpTy]), false);
							}
						}
						if (lookupLocal(ctx, alias) == null) {
							var enInfo = resolveNamedPath(ctx, [alias], span);
							if (enInfo != null) {
								var enTs = lookupTypeScheme(ctx, enInfo.moduleName, enInfo.name);
								if (enTs != null && enTs.isEnum) {
									var eTy = BTNamed(enInfo.moduleName, enInfo.name, []);
									if (field == "cases") return BTNamed("", "Array", [eTy]);
									if (field == "fromName") return BTFn([BTString], BTNamed("", "Option", [eTy]), false);
								}
							}
						}
						if (alias == "Html" && field == "option") {
							return BTFn([BTString, BTString], BTNamed("", "Html", []), false);
						}
						if (alias == "Html" && field == "select") {
							return BTFn([BTString, BTNamed("", "Array", [BTNamed("", "Html", [])]), BTFn([BTString], BTUnit, false)], BTNamed("", "Html", []), false);
						}
						if (alias == "Option" && field == "Some") {
							var innerT = freshTypeVar(ctx, span);
							return BTFn([innerT], BTNamed("", "Option", [innerT]), false);
						}
						if (alias == "Option" && field == "None") {
							return BTNamed("", "Option", [freshTypeVar(ctx, span)]);
						}
						if (alias == "Result" && field == "Ok") {
							var okT = freshTypeVar(ctx, span);
							var errT = freshTypeVar(ctx, span);
							return BTFn([okT], BTNamed("", "Result", [okT, errT]), false);
						}
						if (alias == "Result" && field == "Err") {
							var okT = freshTypeVar(ctx, span);
							var errT = freshTypeVar(ctx, span);
							return BTFn([errT], BTNamed("", "Result", [okT, errT]), false);
						}
						if (alias == "RoundingMode" && (field == "HalfUp" || field == "HalfEven" || field == "Down" || field == "Up" || field == "Floor" || field == "Ceiling")) {
							return BTNamed("std.decimal", "RoundingMode", []);
						}
					default:
				}
				var objTy = resolve(synthExpr(ctx, obj), ctx.subst);
				switch (objTy) {
					case BTString, BTBytes:
						if (field == "length") return BTInt;
					case BTNamed(_, kind, _) if (kind == "Array" || kind == "MutArray" || kind == "ReadOnlySlice" || kind == "Slice" || kind == "Map" || kind == "MutMap" || kind == "Set" || kind == "Buffer" || kind == "Float32Array" || kind == "Int32Array" || kind == "UInt8Array" || kind == "Float64Array" || kind == "Iso"):
						if (field == "length") return BTInt;
					case BTNamed(_, "CodePoint", _):
						if (field == "value") return BTUInt32;
					case BTNamed(_, "Enum", _):
						if (field == "wireName") return BTFn([], BTString, false);
						if (field == "ordinal") return BTFn([], BTInt, false);
						if (field == "name") return BTString;
					case BTTypeParam(tpId, _):
						if (field == "name") return BTString;
						var tpBounds = ctx.typeParamBounds.get(tpId);
						if (tpBounds != null) {
							var bi = 0;
							while (bi < tpBounds.length) {
								var b = tpBounds[bi];
								var bmTy = lookupInterfaceMethodType(ctx, b.moduleName, b.ifaceName, field);
								if (bmTy != null) return bmTy;
								bi = bi + 1;
							}
						}
					case BTNamed(mn, rn, _):
						var rTs = lookupTypeScheme(ctx, mn, rn);
						if (rTs != null && rTs.isEnum && field == "name") return BTString;
					default:
				}
				switch (objTy) {
					case BTRecord(fields):
						var i = 0;
						while (i < fields.length) {
							if (fields[i].name == field) return fields[i].ty;
							i = i + 1;
						}
						pushErr(ctx, TEInvalidFieldAccess, "unknown field '" + field + "' on anonymous record", span);
						freshTypeVar(ctx, span);
					case BTNamed(modName, recName, objArgs):
						if (modName == "std.json" && recName == "JsonError" && field == "message") {
							BTString;
						} else if (modName.length == 0) {
							freshTypeVar(ctx, span);
						} else {
							var ts = lookupTypeScheme(ctx, modName, recName);
							var methodTy:Null<BeepType> = null;
							if (ts != null && (ts.isInterface || ts.isHostClass || ts.isRecord)) {
								var mTab = ctx.symbols.modules.get(modName);
								if (mTab != null) {
									var dIdx = 0;
									while (dIdx < mTab.ast.decls.length && methodTy == null) {
										var d = mTab.ast.decls[dIdx];
										var methods:Null<Array<FnDecl>> = switch (d) {
											case DInterface(ifd) if (ifd.name == recName): ifd.methods;
											case DExtern(ext):
												switch (ext.inner) {
													case DInterface(ifd) if (ifd.name == recName): ifd.methods;
													case _: null;
												};
											case DHostClass(cd) if (cd.name == recName): cd.methods;
											case _: null;
										};
										if (methods != null) {
											var mIdx = 0;
											while (mIdx < methods.length) {
												if (methods[mIdx].name == field) {
													var fn = methods[mIdx];
													var savedMod = ctx.currentModule;
													var targetMod = ctx.symbols.modules.get(modName);
													if (targetMod != null) ctx.currentModule = targetMod;
													var pTys:Array<BeepType> = [];
													var pIdx = 0;
													while (pIdx < fn.params.length) {
														var p = fn.params[pIdx];
														if (p.name != "self") {
															pTys.push(resolveTypeExpr(ctx, p.ty));
														}
														pIdx = pIdx + 1;
													}
													var retTy:BeepType = fn.retType != null ? resolveTypeExpr(ctx, fn.retType) : BTUnit;
													ctx.currentModule = savedMod;
													methodTy = BTFn(pTys, retTy, fn.isFlow);
													break;
												}
												mIdx = mIdx + 1;
											}
										}
										dIdx = dIdx + 1;
									}
								}
							}
							if (methodTy != null) {
								methodTy;
							} else if (ts != null && ts.isAlias) {
								var derivedMethod:Null<BeepType> = null;
								var impls = ctx.program.impls;
								var di = 0;
								while (di < impls.length && derivedMethod == null) {
									var imp = impls[di];
									if (imp.isStructuralDerive
										&& TyperTraits.isCanonicalStructuralTrait(imp.ifaceName)
										&& satisfiesBound(ctx, objTy, { moduleName: imp.ifaceModule, ifaceName: imp.ifaceName, args: [], span: span }, 0)) {
										derivedMethod = lookupInterfaceMethodType(ctx, imp.ifaceModule, imp.ifaceName, field);
									} else if (imp.isStructuralDerive
										&& TyperTraits.isCanonicalStructuralTrait(imp.ifaceName)
										&& ctx.allFieldBounds != null) {
										var allArgsBounded = objArgs.length > 0;
										var ai = 0;
										while (ai < objArgs.length && allArgsBounded) {
											switch (resolve(objArgs[ai], ctx.subst)) {
												case BTTypeParam(tpId, _):
													var afb = ctx.allFieldBounds.get(tpId);
													var hasB = false;
													if (afb != null) {
														for (b in afb) {
															if (b.ifaceName == imp.ifaceName) {
																hasB = true;
																break;
															}
														}
													}
													if (!hasB) allArgsBounded = false;
												case _:
													allArgsBounded = false;
											}
											ai = ai + 1;
										}
										if (allArgsBounded) {
											derivedMethod = lookupInterfaceMethodType(ctx, imp.ifaceModule, imp.ifaceName, field);
										}
									}
									di = di + 1;
								}
								if (derivedMethod != null) {
									derivedMethod;
								} else {
									var foundAliasField:Null<BeepType> = null;
									var fi = 0;
									while (fi < ts.fields.length) {
										if (ts.fields[fi].name == field) {
											foundAliasField = ts.fields[fi].ty;
											break;
										}
										fi = fi + 1;
									}
									if (foundAliasField != null) {
										foundAliasField;
									} else {
										pushErr(ctx, TEInvalidFieldAccess, "unknown field '" + field + "' on type alias '" + recName + "'", span);
										freshTypeVar(ctx, span);
									}
								}
							} else {
								switch (TyperSymbols.checkFieldAccess(ctx.symbols, ctx.currentModule.moduleName, modName, recName, field, span)) {
									case Ok(_):
										if (ts != null) {
											var i = 0;
											while (i < ts.fields.length) {
												if (ts.fields[i].name == field) return ts.fields[i].ty;
												i = i + 1;
											}
										}
										freshTypeVar(ctx, span);
									case Err(e):
										pushErr(ctx, TEPrivateAccess, TyperSymbols.formatError(e), span);
										freshTypeVar(ctx, span);
								}
							}
						}
					default:
						freshTypeVar(ctx, span);
				}
			case EIndex(obj, idx, span):
				var objTy = expandAliasHead(ctx, synthExpr(ctx, obj), span);
				if (objTy == null) return freshTypeVar(ctx, span);
				switch (objTy) {
					case BTNamed("std", "EnumRecord", erArgs) if (erArgs.length == 2):
						checkExpr(ctx, idx, erArgs[0]);
						erArgs[1];
					case BTRecord(fields) if (fields.length > 0):
						var idxTy = resolve(synthExpr(ctx, idx), ctx.subst);
						var isKeyIdx = switch (idxTy) {
							case BTString: true;
							case BTTypeParam(_, _): true;
							case BTNamed(mn, rn, _):
								var ts = lookupTypeScheme(ctx, mn, rn);
								ts != null && ts.isEnum;
							case _: false;
						};
						if (isKeyIdx) {
							fields[0].ty;
						} else {
							unify(ctx, idxTy, BTInt, span);
							freshTypeVar(ctx, span);
						}
					case BTTypeParam(tpId, _):
						var idxTy = resolve(synthExpr(ctx, idx), ctx.subst);
						var isKeyIdx = switch (idxTy) {
							case BTString: true;
							case BTTypeParam(_, _): true;
							case BTNamed(mn, rn, _):
								var ts = lookupTypeScheme(ctx, mn, rn);
								ts != null && ts.isEnum;
							case _: false;
						};
						if (!isKeyIdx) {
							unify(ctx, idxTy, BTInt, span);
						}
						var elemVar = freshTypeVar(ctx, span);
						if (ctx.allFieldBounds.exists(tpId)) {
							switch (elemVar) {
								case BTVar(vid):
									var af = ctx.allFieldBounds.get(tpId);
									if (af != null) {
										ctx.inferredVarBounds.set(vid, af.copy());
									}
								default:
							}
						}
						elemVar;
					case BTNamed(_, kind, args) if ((kind == "Array" || kind == "MutArray" || kind == "ReadOnlySlice" || kind == "Slice") && args.length == 1):
						checkExpr(ctx, idx, BTInt);
						args[0];
					case BTNamed(_, "Float32Array", _):
						checkExpr(ctx, idx, BTInt);
						BTFloat32;
					case BTNamed(_, "Float64Array", _):
						checkExpr(ctx, idx, BTInt);
						BTFloat;
					case BTNamed(_, "Int32Array", _):
						checkExpr(ctx, idx, BTInt);
						BTInt;
					case BTNamed(_, "Int64Array", _):
						checkExpr(ctx, idx, BTInt);
						BTInt64;
					case BTNamed(_, "UInt8Array", _):
						checkExpr(ctx, idx, BTInt);
						BTUInt8;
					case BTBytes:
						checkExpr(ctx, idx, BTInt);
						BTUInt8;
					default:
						checkExpr(ctx, idx, BTInt);
						freshTypeVar(ctx, span);
				}
			case ECall(callee, typeArgs, args, span):
				checkCall(ctx, callee, typeArgs, args, null, span);
			case EUnary(op, operand, span):
				var opTy = synthExpr(ctx, operand);
				switch (op) {
					case UNot:
						unify(ctx, opTy, BTBool, span);
						BTBool;
					case UNeg:
						var r = resolve(opTy, ctx.subst);
						if (!isNumeric(r, ctx.subst)) {
							switch (r) {
								case BTVar(_):
								default:
									pushErr(ctx, TEInvalidOperator, "unary '-' requires numeric type, got " + typeToString(r, ctx.subst), span);
							}
						}
						var unSem = TyperEffects.classifyUnaryArithSemantics(op, r, ctx.subst);
						if (unSem != null) {
							ctx.program.arithSemantics.push({
								span: span,
								op: "UNeg",
								semantics: unSem
							});
						}
						opTy;
					case UBitNot:
						var r = resolve(opTy, ctx.subst);
						if (!isInteger(r, ctx.subst)) {
							switch (r) {
								case BTVar(_):
								default:
									pushErr(ctx, TEInvalidOperator, "unary '~' requires integer type, got " + typeToString(r, ctx.subst), span);
							}
						}
						opTy;
				}
			case EBinary(op, left, right, span):
				ctx.lastExprOrigin = null;
				var lt = synthExpr(ctx, left);
				var leftOrigin = ctx.lastExprOrigin;
				ctx.lastExprOrigin = null;
				var subKeysPre = op == OpSub ? TyperRecords.extractSubKeys(right) : null;
				var isUnsuffixedIntRight = switch (right) {
					case EInt(_, SNone, _): true;
					case EUnary(UBitNot | UNeg, EInt(_, SNone, _), _): true;
					case _: false;
				};
				var peerIntOp = switch (op) {
					case OpAdd, OpSub, OpMul, OpDiv, OpMod,
						OpBitAnd, OpBitOr, OpBitXor, OpShl, OpShr, OpUShr,
						OpEq, OpNotEq, OpLt, OpLtEq, OpGt, OpGtEq: true;
					case _: false;
				};
				var ltResPre = resolve(lt, ctx.subst);
				var adoptRightInt = peerIntOp && isUnsuffixedIntRight && switch (ltResPre) {
					case BTInt8, BTInt16, BTInt64, BTUInt8, BTUInt16, BTUInt32, BTUInt64: true;
					case _: false;
				};
				var rt = if (subKeysPre != null) {
					BTString;
				} else if (adoptRightInt) {
					checkExpr(ctx, right, ltResPre);
				} else {
					synthExpr(ctx, right);
				};
				var rightOrigin = subKeysPre != null ? null : ctx.lastExprOrigin;
				ctx.lastExprOrigin = null;
				switch (op) {
					case OpAnd, OpOr:
						unify(ctx, lt, BTBool, span);
						unify(ctx, rt, BTBool, span);
						BTBool;
					case OpEq, OpNotEq:
						unify(ctx, lt, rt, span);
						var resL = resolve(lt, ctx.subst);
						var isRecCheck = switch (resL) {
							case BTRecord(_), BTTypeParam(_, _): true;
							case BTNamed(mn, rn, _):
								var tsEq = lookupTypeScheme(ctx, mn, rn);
								tsEq != null && (tsEq.isRecord || tsEq.isHostClass);
							default: false;
						};
						if (isRecCheck && !TyperRecords.typeSupportsEq(resL, ctx.program, ctx.subst, new HashMap<String, Bool>(), ctx.typeParamBounds)) {
							var eqMsg = switch (resL) {
								case BTTypeParam(_, tpName):
									"type parameter '" + tpName + "' does not declare an Eq bound and does not support '==' or '!='";
								default:
									"record type " + typeToString(resL, ctx.subst) + " contains non-Eq field(s) and does not support '==' or '!='";
							};
							pushErr(
								ctx,
								TERecordNotComparable,
								eqMsg,
								span
							);
						}
						BTBool;
					case OpLt, OpLtEq, OpGt, OpGtEq:
						unify(ctx, lt, rt, span);
						BTBool;
					case OpAdd:
						var addOut = lookupOperatorOutputType(ctx, "Add", lt, rt);
						if (addOut != null) {
							addOut;
						} else {
						var lRec = extractRecordFieldsAndOrigin(ctx, lt, leftOrigin, span, true);
						var rRec = extractRecordFieldsAndOrigin(ctx, rt, rightOrigin, span, true);
						if (lRec != null && rRec != null) {
							var hi = 0;
							while (hi < lRec.hidden.length) {
								pushErr(ctx, TEPrivateAccess, TyperSymbols.formatError(lRec.hidden[hi].err), span);
								hi = hi + 1;
							}
							var hj = 0;
							while (hj < rRec.hidden.length) {
								pushErr(ctx, TEPrivateAccess, TyperSymbols.formatError(rRec.hidden[hj].err), span);
								hj = hj + 1;
							}
							var merged = TyperRecords.mergeFields(lRec.fields, rRec.fields);
							var combinedOrigin:Null<RecordOrigin> = mergeOrigins(lRec.origin, rRec.origin);
							if (combinedOrigin != null) {
								ctx.lastExprOrigin = combinedOrigin;
								var cName = TyperRecords.canonicalRecordName(merged, ctx.subst);
								if (!ctx.program.originByCanonical.exists(cName)) ctx.program.originCanonicalOrder.push(cName);
								ctx.program.originByCanonical.set(cName, combinedOrigin);
							}
							BTRecord(merged);
						} else {
							unify(ctx, lt, rt, span);
							recordBinaryArith(ctx, op, lt, span);
							lt;
						}
						}
					case OpSub:
						var subKeys = TyperRecords.extractSubKeys(right);
						var lRecSub = subKeys != null ? extractRecordFieldsAndOrigin(ctx, lt, leftOrigin, span, true) : null;
						if (subKeys != null && lRecSub != null) {
							var hiddenMap = new HashMap<String, TyperSymbols.SymbolError>();
							var hi = 0;
							while (hi < lRecSub.hidden.length) {
								hiddenMap.set(lRecSub.hidden[hi].name, lRecSub.hidden[hi].err);
								hi = hi + 1;
							}
							var visibleKeysToSub:Array<String> = [];
							var subKeySet = new HashMap<String, Bool>();
							var ki = 0;
							while (ki < subKeys.length) {
								var sk = subKeys[ki];
								subKeySet.set(sk, true);
								if (hiddenMap.exists(sk)) {
									var he = hiddenMap.get(sk);
									if (he != null) {
										pushErr(ctx, TEPrivateAccess, TyperSymbols.formatError(he), span);
									}
								} else {
									visibleKeysToSub.push(sk);
								}
								ki = ki + 1;
							}
							var hj = 0;
							while (hj < lRecSub.hidden.length) {
								if (!subKeySet.exists(lRecSub.hidden[hj].name)) {
									pushErr(ctx, TEPrivateAccess, TyperSymbols.formatError(lRecSub.hidden[hj].err), span);
								}
								hj = hj + 1;
							}
							var remaining = TyperRecords.subtractFields(lRecSub.fields, visibleKeysToSub, span, ctx.errors);
							var projOrigin = lRecSub.origin != null ? lRecSub.origin : null;
							if (projOrigin != null) {
								ctx.lastExprOrigin = projOrigin;
								var cName = TyperRecords.canonicalRecordName(remaining, ctx.subst);
								if (!ctx.program.originByCanonical.exists(cName)) ctx.program.originCanonicalOrder.push(cName);
								ctx.program.originByCanonical.set(cName, projOrigin);
							}
							BTRecord(remaining);
						} else {
							var subOut = lookupOperatorOutputType(ctx, "Sub", lt, rt);
							if (subOut != null) {
								subOut;
							} else {
								unify(ctx, lt, rt, span);
								recordBinaryArith(ctx, op, lt, span);
								lt;
							}
						}
					case OpMul, OpDiv, OpMod:
						unify(ctx, lt, rt, span);
						recordBinaryArith(ctx, op, lt, span);
						lt;
					case OpBitAnd, OpBitOr, OpBitXor, OpShl, OpShr, OpUShr:
						unify(ctx, lt, rt, span);
						lt;
					case OpPipe:
						rt;
					case OpRange, OpRangeEq:
						unify(ctx, lt, rt, span);
						BTNamed("", "Range", [lt]);
					case OpIs:
						BTBool;
					case OpSpaceship:
						unify(ctx, lt, rt, span);
						BTInt;
					case OpNullCoalesce:
						unify(ctx, lt, rt, span);
						lt;
				}
			case EClosure(params, retAnn, isFlow, body, span):
				checkClosure(ctx, params, retAnn, isFlow, body, null, span);
			case EArray(items, span):
				if (items.length == 0) {
					BTNamed("", "Array", [freshTypeVar(ctx, span)]);
				} else {
					var elemTy = synthExpr(ctx, items[0]);
					var i = 1;
					while (i < items.length) {
						checkExpr(ctx, items[i], elemTy);
						i = i + 1;
					}
					BTNamed("", "Array", [elemTy]);
				}
			case ETuple(items, _):
				var ts:Array<BeepType> = [];
				var i = 0;
				while (i < items.length) {
					ts.push(synthExpr(ctx, items[i]));
					i = i + 1;
				}
				BTTuple(ts);
			case EBlock(stmts, tail, span):
				pushScope(ctx);
				var res:BeepType;
				if (tail != null) {
					var i = 0;
					while (i < stmts.length) {
						checkStmt(ctx, stmts[i]);
						i = i + 1;
					}
					res = synthExpr(ctx, tail);
				} else {
					res = checkStmtListTail(ctx, stmts, null, span);
				}
				popScope(ctx);
				res;
			case EIf(cond, thenBranch, elseBranch, span):
				checkExpr(ctx, cond, BTBool);
				ctx.lastExprOrigin = null;
				pushScope(ctx);
				var thenTy = checkStmtListTail(ctx, thenBranch, null, span);
				var thenOrigin = ctx.lastExprOrigin;
				popScope(ctx);
				if (elseBranch != null) {
					ctx.lastExprOrigin = null;
					var elseTy = synthExpr(ctx, elseBranch);
					var elseOrigin = ctx.lastExprOrigin;
					ctx.lastExprOrigin = mergeOrigins(thenOrigin, elseOrigin);
					joinBranchTypes(ctx, thenTy, elseTy, span);
				} else {
					ctx.lastExprOrigin = null;
					BTUnit;
				}
			case EMatch(scrutinee, arms, span):
				switch (scrutinee) {
					case EIdent(scName, _) if (lookupLocal(ctx, scName) == null):
						var symEnt = ctx.currentModule.symbols.get(scName);
						if (symEnt != null && symEnt.kind == SKTypeAlias) {
							var aliasTy = resolve(resolveTypeExpr(ctx, TyNamed([scName], [], span)), ctx.subst);
							var aliasName = typeToString(aliasTy, ctx.subst);
							var ai = 0;
							while (ai < arms.length) {
								var arm = arms[ai];
								var matched = switch (arm.pattern) {
									case PWildcard(_): true;
									case PIdent(pn, _):
										pn == aliasName || (pn == "Float" && aliasName == "Float64") || (pn == "Int" && aliasName == "Int32");
									case PVariant(vp, _, _) if (vp.length == 1):
										vp[0] == aliasName || (vp[0] == "Float" && aliasName == "Float64") || (vp[0] == "Int" && aliasName == "Int32");
									case _: false;
								};
								if (matched) {
									return synthExpr(ctx, arm.body);
								}
								ai = ai + 1;
							}
						}
						if (ctx.activeTypeParams.exists(scName)) {
							var tpRet:BeepType = BTNever;
							var parentInfo = ctx.activeTypeParams.get(scName);
							var tpi = 0;
							while (tpi < arms.length) {
								var tArm = arms[tpi];
								pushScope(ctx);
								var addedTpName:Null<String> = null;
								var addedTpId:Int = -1;
								var refinedTy:Null<BeepType> = switch (tArm.pattern) {
									case PIdent("Int", _): BTInt;
									case PIdent("String", _): BTString;
									case PIdent("Bool", _): BTBool;
									case PIdent("Decimal", _): BTDecimal;
									case PIdent("Float", _): BTFloat;
									case PIdent("Float32", _): BTFloat32;
									case PIdent("Enum", _): BTNamed("", "Enum", []);
									case PVariant(vp, subPats, _) if (vp.length == 1):
										if (vp[0] == "Int") BTInt
										else if (vp[0] == "String") BTString
										else if (vp[0] == "Bool") BTBool
										else if (vp[0] == "Decimal") BTDecimal
										else if (vp[0] == "Float") BTFloat
										else if (vp[0] == "Float32") BTFloat32
										else if (vp[0] == "Enum") BTNamed("", "Enum", [])
										else if (vp[0] == "Option") {
											var uName:Null<String> = null;
											if (subPats.length == 1) {
												switch (subPats[0]) {
													case PIdent(pn, _): uName = pn;
													case PVariant(svp, _, _) if (svp.length == 1): uName = svp[0];
													case _:
												}
											}
											if (uName != null && !ctx.activeTypeParams.exists(uName)) {
												var uId = ctx.nextTypeParamId;
												ctx.nextTypeParamId = uId + 1;
												var uBounds:Array<TraitBound> = parentInfo != null ? parentInfo.bounds.copy() : [];
												var uInfo:GenericParamInfo = {
													id: uId,
													name: uName,
													bounds: uBounds,
													defaultType: null,
													span: span
												};
												ctx.activeTypeParams.set(uName, uInfo);
												ctx.typeParamBounds.set(uId, uBounds);
												addedTpName = uName;
												addedTpId = uId;
												BTNamed("", "Option", [BTTypeParam(uId, uName)]);
											} else {
												BTNamed("", "Option", [freshTypeVar(ctx, span)]);
											}
										}
										else null;
									case _: null;
								};
								var savedLocals:Array<{ scopeIdx:Int, key:String, orig:TypedVar }> = [];
								if (refinedTy != null) {
									var rIdx = 0;
									while (rIdx < ctx.scopes.length) {
										var scFrame = ctx.scopes[rIdx];
										var nIdx = 0;
										while (nIdx < scFrame.names.length) {
											var kName = scFrame.names[nIdx];
											var lv = scFrame.vars.get(kName);
											if (lv != null) {
												switch (resolve(lv.ty, ctx.subst)) {
													case BTTypeParam(_, tpName) if (tpName == scName):
														savedLocals.push({ scopeIdx: rIdx, key: kName, orig: lv });
														scFrame.vars.set(kName, { id: lv.id, name: lv.name, ty: refinedTy, isMut: lv.isMut, isInout: lv.isInout, span: lv.span });
													case _:
												}
											}
											nIdx = nIdx + 1;
										}
										rIdx = rIdx + 1;
									}
								}
								var armBt = synthExpr(ctx, tArm.body);
								tpRet = joinBranchTypes(ctx, tpRet, armBt, span);
								var sIdx = 0;
								while (sIdx < savedLocals.length) {
									var sl = savedLocals[sIdx];
									ctx.scopes[sl.scopeIdx].vars.set(sl.key, sl.orig);
									sIdx = sIdx + 1;
								}
								if (addedTpName != null) {
									ctx.activeTypeParams.remove(addedTpName);
								}
								popScope(ctx);
								tpi = tpi + 1;
							}
							return arms.length == 0 ? freshTypeVar(ctx, span) : tpRet;
						}
					case _:
				}
				var scTy = synthExpr(ctx, scrutinee);
				ctx.lastExprOrigin = null;
				var resolvedSc = resolve(scTy, ctx.subst);
				switch (resolvedSc) {
					case BTNamed(mn, enName, _):
						var enTs = lookupTypeScheme(ctx, mn, enName);
						if (enTs != null && enTs.isEnum) {
							TyperRecords.checkEnumMatchExhaustiveness(enTs, arms, span, ctx.errors);
						}
					default:
				}
				var armTy:BeepType = BTNever;
				var matchOrigin:Null<RecordOrigin> = null;
				var i = 0;
				while (i < arms.length) {
					var arm = arms[i];
					pushScope(ctx);
					bindPattern(ctx, arm.pattern, scTy, false);
					if (arm.guard != null) checkExpr(ctx, arm.guard, BTBool);
					var resolvedAcc = resolve(armTy, ctx.subst);
					var accIsNever = switch (resolvedAcc) {
						case BTNever: true;
						default: false;
					};
					ctx.lastExprOrigin = null;
					var isEmptyBraces = switch (arm.body) {
						case ERecordInit(p, fs, _) if (p == null && fs.length == 0): true;
						case _: false;
					};
					var bt = if (isEmptyBraces) {
						switch (resolvedAcc) {
							case BTUnit | BTNever: BTUnit;
							case _: checkExpr(ctx, arm.body, resolvedAcc);
						}
					} else {
						accIsNever ? synthExpr(ctx, arm.body) : checkExpr(ctx, arm.body, resolvedAcc);
					};
					matchOrigin = mergeOrigins(matchOrigin, ctx.lastExprOrigin);
					armTy = joinBranchTypes(ctx, armTy, bt, span);
					popScope(ctx);
					i = i + 1;
				}
				ctx.lastExprOrigin = matchOrigin;
				arms.length == 0 ? freshTypeVar(ctx, span) : armTy;
			case ERecordInit(path, fields, span):
				synthRecordInit(ctx, path, fields, span);
			case EMap(entries, span):
				if (entries.length == 0) {
					BTNamed("", "Map", [freshTypeVar(ctx, span), freshTypeVar(ctx, span)]);
				} else {
					var kt = synthExpr(ctx, entries[0].key);
					var vt = synthExpr(ctx, entries[0].value);
					var i = 1;
					while (i < entries.length) {
						checkExpr(ctx, entries[i].key, kt);
						checkExpr(ctx, entries[i].value, vt);
						i = i + 1;
					}
					TyperNumerics.recordCanonicalFloatKeyIfNeeded(kt, ctx.subst, span, ctx.program.canonicalFloatKeys);
					BTNamed("", "Map", [kt, vt]);
				}
			case EAs(inner, tyAnn, span):
				var srcTy = synthExpr(ctx, inner);
				var dstTy = resolveTypeExpr(ctx, tyAnn);
				checkAsCast(ctx, inner, srcTy, dstTy, span);
				dstTy;
			case ETry(operand, span):
				var opTy = synthExpr(ctx, operand);
				var propTy = TyperEffects.checkPropagation(
					opTy,
					ctx.currentRetType,
					ctx.subst,
					span,
					ctx.errors,
					function(a, b, s) return unify(ctx, a, b, s)
				);
				if (propTy != null) {
					propTy;
				} else {
					var resTy = freshTypeVar(ctx, span);
					switch (resolve(opTy, ctx.subst)) {
						case BTVar(_):
							ctx.pendingPropagationChecks.push({
								operandTy: opTy,
								retTy: ctx.currentRetType,
								expectedResultTy: resTy,
								span: span
							});
						default:
					}
					resTy;
				}
			case EAwait(operand, span):
				synthExpr(ctx, operand);
				freshTypeVar(ctx, span);
			case ERace(arms, span):
				var i = 0;
				while (i < arms.length) {
					if (arms[i].awaitExpr != null) synthExpr(ctx, arms[i].awaitExpr);
					synthExpr(ctx, arms[i].body);
					i = i + 1;
				}
				freshTypeVar(ctx, span);
			case EFlowBlock(_, _, body, span):
				pushScope(ctx);
				var ft = checkStmtListTail(ctx, body, null, span);
				popScope(ctx);
				ft;
			case ESpawn(target, span):
				synthExpr(ctx, target);
				freshTypeVar(ctx, span);
			case ECancelFlow(_, _):
				BTUnit;
			case EJoin(handle, span):
				synthExpr(ctx, handle);
				freshTypeVar(ctx, span);
		};
	}

	static function finalizePendingBounds(ctx:TypeCtx):Void {
		var i = 0;
		while (i < ctx.pendingBounds.length) {
			var pb = ctx.pendingBounds[i];
			var resolvedTy = resolve(pb.ty, ctx.subst);
			switch (resolvedTy) {
				case BTVar(varId):
					var satisfied = false;
					if (ctx.inferredVarBounds.exists(varId)) {
						var vBounds = ctx.inferredVarBounds.get(varId);
						if (vBounds != null) {
							var vi = 0;
							while (vi < vBounds.length) {
								if (boundsEqual(vBounds[vi], pb.bound, ctx.subst)) {
									satisfied = true;
									break;
								}
								vi = vi + 1;
							}
						}
					}
					if (!satisfied) {
						pushErr(
							ctx,
							TEUnresolvedTypeVar,
							"ambiguous unconstrained type variable for bound '" + pb.bound.ifaceName + "'",
							pb.span
						);
					}
				default:
					if (!satisfiesBound(ctx, resolvedTy, pb.bound, 0)) {
						pushErr(
							ctx,
							TEUnsatisfiedBound,
							"type " + typeToString(resolvedTy, ctx.subst) + " does not satisfy bound '" + pb.bound.ifaceName + "'",
							pb.span
						);
					}
			}
			i = i + 1;
		}
		ctx.pendingBounds = [];
	}

	static function lookupInterfaceMethodType(
		ctx:TypeCtx,
		modName:String,
		ifaceName:String,
		field:String
	):Null<BeepType> {
		var mTab = ctx.symbols.modules.get(modName);
		if (mTab == null) return null;
		var dIdx = 0;
		while (dIdx < mTab.ast.decls.length) {
			var d = mTab.ast.decls[dIdx];
			var methods:Null<Array<FnDecl>> = switch (d) {
				case DInterface(ifd) if (ifd.name == ifaceName): ifd.methods;
				case DExtern(ext):
					switch (ext.inner) {
						case DInterface(ifd) if (ifd.name == ifaceName): ifd.methods;
						case _: null;
					};
				case DHostClass(cd) if (cd.name == ifaceName): cd.methods;
				case _: null;
			};
			if (methods != null) {
				var mIdx = 0;
				while (mIdx < methods.length) {
					if (methods[mIdx].name == field) {
						var fn = methods[mIdx];
						var savedMod = ctx.currentModule;
						ctx.currentModule = mTab;
						var pTys:Array<BeepType> = [];
						var pIdx = 0;
						while (pIdx < fn.params.length) {
							var p = fn.params[pIdx];
							if (p.name != "self") {
								pTys.push(resolveTypeExpr(ctx, p.ty));
							}
							pIdx = pIdx + 1;
						}
						var retTy:BeepType = fn.retType != null ? resolveTypeExpr(ctx, fn.retType) : BTUnit;
						ctx.currentModule = savedMod;
						return BTFn(pTys, retTy, fn.isFlow);
					}
					mIdx = mIdx + 1;
				}
			}
			dIdx = dIdx + 1;
		}
		return null;
	}

	static function lookupOperatorOutputType(
		ctx:TypeCtx,
		opIfaceName:String,
		lt:BeepType,
		rt:BeepType
	):Null<BeepType> {
		var resL = resolve(lt, ctx.subst);
		var resR = resolve(rt, ctx.subst);
		var lName:Null<String> = switch (resL) {
			case BTNamed(_, n, _): n;
			case _: null;
		};
		var rName:Null<String> = switch (resR) {
			case BTNamed(_, n, _): n;
			case _: null;
		};
		if (lName == null || rName == null) return null;
		var mTab = ctx.currentModule;
		var dIdx = 0;
		while (dIdx < mTab.ast.decls.length) {
			switch (mTab.ast.decls[dIdx]) {
				case DImpl(imp) if (imp.iface != null && imp.assocBindings.length > 0):
					var ifaceMatch = false;
					var rhsMatch = false;
					switch (imp.iface) {
						case TyNamed(ip, iArgs, _) if (ip.length > 0 && ip[ip.length - 1] == opIfaceName && iArgs.length == 1):
							ifaceMatch = true;
							var rhsTy = resolve(resolveTypeExpr(ctx, iArgs[0]), ctx.subst);
							switch (rhsTy) {
								case BTNamed(_, rn, _) if (rn == rName): rhsMatch = true;
								case _:
							}
						case _:
					}
					if (ifaceMatch && rhsMatch) {
						var tgtTy = resolve(resolveTypeExpr(ctx, imp.target), ctx.subst);
						var tgtMatch = switch (tgtTy) {
							case BTNamed(_, tn, _) if (tn == lName): true;
							case _: false;
						};
						if (tgtMatch) {
							var bi = 0;
							while (bi < imp.assocBindings.length) {
								if (imp.assocBindings[bi].name == "Output") {
									return resolveTypeExpr(ctx, imp.assocBindings[bi].ty);
								}
								bi = bi + 1;
							}
						}
					}
				case _:
			}
			dIdx = dIdx + 1;
		}
		return null;
	}

	static function expandTypeAlias(
		ctx:TypeCtx,
		ty:BeepType,
		depth:Int,
		active:Array<String>,
		span:Span
	):BeepType {
		if (depth > MAX_BOUND_DEPTH) {
			pushErr(
				ctx,
				TEInfiniteType,
				"type alias expansion depth exceeded",
				span
			);
			return freshTypeVar(ctx, span);
		}
		return switch (ty) {
			case BTNamed(modName, name, args):
				var expandedArgs:Array<BeepType> = [];
				var aIdx = 0;
				while (aIdx < args.length) {
					expandedArgs.push(expandTypeAlias(ctx, args[aIdx], depth + 1, active, span));
					aIdx = aIdx + 1;
				}
				var scheme = lookupTypeScheme(ctx, modName, name);
				if (scheme != null && scheme.isAlias && scheme.aliasTarget != null) {
					var aliasKey = scheme.moduleName + "." + scheme.name;
					var cIdx = 0;
					while (cIdx < active.length) {
						if (active[cIdx] == aliasKey) {
							pushErr(
								ctx,
								TEInfiniteType,
								"cyclic type alias '" + scheme.name + "'",
								span
							);
							return freshTypeVar(ctx, span);
						}
						cIdx = cIdx + 1;
					}
					var mapping = new HashMap<Int, BeepType>();
					var mIdx = 0;
					while (mIdx < scheme.typeParams.length) {
						var argTy = mIdx < expandedArgs.length ? expandedArgs[mIdx] : freshTypeVar(ctx, span);
						mapping.set(scheme.typeParams[mIdx].id, argTy);
						mIdx = mIdx + 1;
					}
					var nextActive = active.copy();
					nextActive.push(aliasKey);
					expandTypeAlias(ctx, substituteType(scheme.aliasTarget, mapping), depth + 1, nextActive, span);
				} else {
					BTNamed(modName, name, expandedArgs);
				}
			case BTFn(params, ret, isFlow):
				var ps:Array<BeepType> = [];
				var i = 0;
				while (i < params.length) {
					ps.push(expandTypeAlias(ctx, params[i], depth, active, span));
					i = i + 1;
				}
				BTFn(ps, expandTypeAlias(ctx, ret, depth, active, span), isFlow);
			case BTTuple(items):
				var ts:Array<BeepType> = [];
				var i = 0;
				while (i < items.length) {
					ts.push(expandTypeAlias(ctx, items[i], depth, active, span));
					i = i + 1;
				}
				BTTuple(ts);
			case BTInout(inner):
				BTInout(expandTypeAlias(ctx, inner, depth, active, span));
			case BTDyn(modName, ifaceName, args):
				var ds:Array<BeepType> = [];
				var i = 0;
				while (i < args.length) {
					ds.push(expandTypeAlias(ctx, args[i], depth, active, span));
					i = i + 1;
				}
				BTDyn(modName, ifaceName, ds);
			case BTRecord(fields):
				var fs:Array<BeepRecordField> = [];
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					fs.push({
						name: f.name,
						ty: expandTypeAlias(ctx, f.ty, depth, active, span),
						declOrder: f.declOrder
					});
					i = i + 1;
				}
				BTRecord(fs);
			default:
				ty;
		};
	}

	static function joinBranchTypes(ctx:TypeCtx, acc:BeepType, next:BeepType, span:Span):BeepType {
		var ra = resolve(acc, ctx.subst);
		var rn = resolve(next, ctx.subst);
		switch (ra) {
			case BTNever:
				return rn;
			default:
		}
		switch (rn) {
			case BTNever:
				return ra;
			default:
		}
		unify(ctx, rn, ra, span);
		return resolve(ra, ctx.subst);
	}

	static function applyWhereBounds(
		ctx:TypeCtx,
		tps:Array<GenericParamInfo>,
		whereBounds:Array<WhereBound>,
		ownerLabel:String
	):Void {
		var wIdx = 0;
		while (wIdx < whereBounds.length) {
			var wb = whereBounds[wIdx];
			switch (wb.target) {
				case TyNamed(path, args, _) if (path.length == 1 && path[0] == "allFields" && args.length == 1):
					switch (args[0]) {
						case TyNamed(rPath, rArgs, _) if (rPath.length == 1 && rArgs.length == 0):
							var paramName = rPath[0];
							var matched:Null<GenericParamInfo> = null;
							var tpIdx = 0;
							while (tpIdx < tps.length) {
								if (tps[tpIdx].name == paramName) {
									matched = tps[tpIdx];
									break;
								}
								tpIdx = tpIdx + 1;
							}
							if (matched != null) {
								var existing = ctx.allFieldBounds.get(matched.id);
								var afBounds:Array<TraitBound> = existing != null ? existing : [];
								var bIdx = 0;
								while (bIdx < wb.bounds.length) {
									var tb = resolveTraitBound(ctx, wb.bounds[bIdx]);
									if (tb != null) {
										afBounds.push(tb);
									}
									bIdx = bIdx + 1;
								}
								ctx.allFieldBounds.set(matched.id, afBounds);
							}
						default:
					}
				case TyNamed(path, args, _) if (path.length == 1 && (path[0] == "allFields" || path[0] == "disjoint") && args.length >= 1 && wb.bounds.length == 0):
					// Predicate-style where bounds `allFields<R>(Bound)` and `disjoint(Row, {...})` validated structurally.
				case TyCall(name, _, _) if ((name == "allFields" || name == "disjoint") && wb.bounds.length == 0):
					// Predicate-style where bounds `disjoint(Row, {...})` parsed as TyCall.
				case TyNamed(path, args, _) if (path.length == 1 && args.length == 0):
					var paramName = path[0];
					var matched:Null<GenericParamInfo> = null;
					var tpIdx = 0;
					while (tpIdx < tps.length) {
						if (tps[tpIdx].name == paramName) {
							matched = tps[tpIdx];
							break;
						}
						tpIdx = tpIdx + 1;
					}
					if (matched == null) {
						pushErr(
							ctx,
							TEUnknownType,
							"unknown type parameter '" + paramName + "' in where clause on " + ownerLabel,
							wb.span
						);
					} else {
						var bIdx = 0;
						while (bIdx < wb.bounds.length) {
							var tb = resolveTraitBound(ctx, wb.bounds[bIdx]);
							if (tb != null) {
								matched.bounds.push(tb);
							}
							bIdx = bIdx + 1;
						}
						ctx.typeParamBounds.set(matched.id, matched.bounds);
					}
				default:
					pushErr(
						ctx,
						TEUnknownType,
						"unsupported where clause target on " + ownerLabel,
						wb.span
					);
			}
			wIdx = wIdx + 1;
		}
	}

	static function finalizePendingVars(ctx:TypeCtx, ?scheme:Null<FnScheme>):Void {
		var i = 0;
		while (i < ctx.pendingVars.length) {
			var pv = ctx.pendingVars[i];
			if (hasUnresolvedVar(BTVar(pv.id), ctx.subst)) {
				var resolvedPv = resolve(BTVar(pv.id), ctx.subst);
				var isBounded = switch (resolvedPv) {
					case BTVar(rid): ctx.inferredVarBounds.exists(rid);
					default: false;
				};
				if (!isBounded) {
					pushErr(
						ctx,
						TEUnresolvedTypeVar,
						"unresolved type inference variable ?T" + pv.id,
						pv.span
					);
				}
			}
			i = i + 1;
		}
		if (scheme != null) {
			var p = 0;
			while (p < scheme.params.length) {
				var ps = scheme.params[p];
				if (hasUnresolvedVar(ps.ty, ctx.subst)) {
					pushErr(
						ctx,
						TEUnresolvedTypeVar,
						"unresolved type for parameter '" + ps.name + "' on fn '" + scheme.name + "'",
						ps.span
					);
				}
				p = p + 1;
			}
			if (hasUnresolvedVar(scheme.retType, ctx.subst)) {
				pushErr(
					ctx,
					TEUnresolvedTypeVar,
					"unresolved return type on fn '" + scheme.name + "'",
					scheme.span
				);
			}
		}
		ctx.pendingVars = [];
	}

	static function mergeOrigins(a:Null<RecordOrigin>, b:Null<RecordOrigin>):Null<RecordOrigin> {
		if (a != null && a.isProjection) return a;
		if (b != null && b.isProjection) return b;
		if (a != null) return a;
		return b;
	}

	static function extractRecordFieldsAndOrigin(
		ctx:TypeCtx,
		ty:BeepType,
		existingOrigin:Null<RecordOrigin>,
		span:Span,
		checkVisibility:Bool
	):Null<{ fields:Array<BeepRecordField>, hidden:Array<{ name:String, err:TyperSymbols.SymbolError }>, origin:Null<RecordOrigin> }> {
		var r = resolve(ty, ctx.subst);
		return switch (r) {
			case BTRecord(fields):
				{ fields: fields, hidden: [], origin: existingOrigin };
			case BTNamed(modName, name, _):
				var ts = lookupTypeScheme(ctx, modName, name);
				if (ts != null && (ts.isRecord || ts.isHostClass)) {
					var ordered = TyperRecords.sortByDeclOrder(ts.fields);
					var visible:Array<BeepRecordField> = [];
					var hidden:Array<{ name:String, err:TyperSymbols.SymbolError }> = [];
					var i = 0;
					while (i < ordered.length) {
						var f = ordered[i];
						if (checkVisibility) {
							switch (TyperSymbols.checkFieldAccess(ctx.symbols, ctx.currentModule.moduleName, modName, name, f.name, span)) {
								case Ok(_): visible.push(f);
								case Err(e): hidden.push({ name: f.name, err: e });
							}
						} else {
							visible.push(f);
						}
						i = i + 1;
					}
					var orig:RecordOrigin = existingOrigin != null
						? existingOrigin
						: { sourceModule: modName, sourceName: name, isProjection: true };
					{ fields: visible, hidden: hidden, origin: orig };
				} else {
					null;
				}
			default:
				null;
		};
	}

	static function synthRecordInit(
		ctx:TypeCtx,
		path:Null<Array<String>>,
		fields:Array<FieldInit>,
		span:Span
	):BeepType {
		var seenExplicit = new HashMap<String, Bool>();
		var spreadFields:Array<BeepRecordField> = [];
		var spreadOrigin:Null<RecordOrigin> = null;
		var explicitFields:Array<BeepRecordField> = [];
		var hasSpread = false;

		var i = 0;
		while (i < fields.length) {
			var fi = fields[i];
			if (fi.name == "..") {
				hasSpread = true;
				ctx.lastExprOrigin = null;
				var srcTy = synthExpr(ctx, fi.value);
				var srcOrig = ctx.lastExprOrigin;
				ctx.lastExprOrigin = null;
				var extracted = extractRecordFieldsAndOrigin(ctx, srcTy, srcOrig, fi.span, true);
				if (extracted == null) {
					var isRecordBoundParam = switch (resolve(srcTy, ctx.subst)) {
						case BTTypeParam(tpId, _):
							var bnds = ctx.typeParamBounds.get(tpId);
							var hasRec = false;
							if (bnds != null) {
								var bi = 0;
								while (bi < bnds.length) {
									if (bnds[bi].ifaceName == "Record" || bnds[bi].ifaceName == "AnonymousRecord") {
										hasRec = true;
										break;
									}
									bi = bi + 1;
								}
							}
							hasRec;
						case BTUnit, BTBool, BTInt, BTInt8, BTInt16, BTInt64, BTUInt8, BTUInt16, BTUInt32, BTUInt64, BTFloat, BTFloat32, BTDecimal, BTString, BTChar, BTBytes, BTNever, BTVar(_), BTNamed(_, _, _), BTFn(_, _, _), BTTuple(_), BTInout(_), BTDyn(_, _, _), BTRecord(_), BTUnion(_), BTLitStr(_), BTLitInt(_), BTLitBool(_):
							false;
					};
					if (!isRecordBoundParam) {
						pushErr(ctx, TEInvalidProjection, "record spread '..' requires a record value, got " + typeToString(srcTy, ctx.subst), fi.span);
					}
				} else {
					var hi = 0;
					while (hi < extracted.hidden.length) {
						pushErr(ctx, TEPrivateAccess, TyperSymbols.formatError(extracted.hidden[hi].err), fi.span);
						hi = hi + 1;
					}
					var j = 0;
					while (j < extracted.fields.length) {
						spreadFields.push(extracted.fields[j]);
						j = j + 1;
					}
					if (extracted.origin != null) {
						spreadOrigin = {
							sourceModule: extracted.origin.sourceModule,
							sourceName: extracted.origin.sourceName,
							isProjection: true
						};
					}
				}
			} else {
				if (seenExplicit.exists(fi.name)) {
					pushErr(ctx, TEDuplicateField, "duplicate field '" + fi.name + "' in record literal", fi.span);
				} else {
					seenExplicit.set(fi.name, true);
				}
				var valTy = synthExpr(ctx, fi.value);
				explicitFields.push({
					name: fi.name,
					ty: valTy,
					declOrder: explicitFields.length
				});
			}
			i = i + 1;
		}

		if (path != null && path.length > 0) {
			var info = resolveNamedPath(ctx, path, span);
			if (info == null) {
				return freshTypeVar(ctx, span);
			}
			var ts = lookupTypeScheme(ctx, info.moduleName, info.name);
			var recTypeArgs:Array<BeepType> = [];
			var recSubst = new HashMap<Int, BeepType>();
			if (ts != null && (ts.isRecord || ts.isHostClass)) {
				var tpi = 0;
				while (tpi < ts.typeParams.length) {
					var fv = freshTypeVar(ctx, span);
					recSubst.set(ts.typeParams[tpi].id, fv);
					recTypeArgs.push(fv);
					tpi = tpi + 1;
				}
				var provided = new HashMap<String, BeepType>();
				var sIdx = 0;
				while (sIdx < spreadFields.length) {
					provided.set(spreadFields[sIdx].name, spreadFields[sIdx].ty);
					sIdx = sIdx + 1;
				}
				var eIdx = 0;
				while (eIdx < explicitFields.length) {
					var ef = explicitFields[eIdx];
					if (info.moduleName.length > 0 && !ts.isAlias) {
						switch (TyperSymbols.checkFieldAccess(ctx.symbols, ctx.currentModule.moduleName, info.moduleName, info.name, ef.name, span)) {
							case Ok(_):
							case Err(e):
								pushErr(ctx, TEPrivateAccess, TyperSymbols.formatError(e), span);
						}
					}
					var declaredField:Null<BeepRecordField> = null;
					var dIdx = 0;
					while (dIdx < ts.fields.length) {
						if (ts.fields[dIdx].name == ef.name) {
							declaredField = ts.fields[dIdx];
							break;
						}
						dIdx = dIdx + 1;
					}
					if (declaredField == null) {
						pushErr(ctx, TEInvalidFieldAccess, "unknown field '" + ef.name + "' on record '" + info.name + "'", span);
					} else {
						var fTy = recTypeArgs.length > 0 ? substituteType(declaredField.ty, recSubst) : declaredField.ty;
						unify(ctx, ef.ty, fTy, span);
					}
					provided.set(ef.name, ef.ty);
					eIdx = eIdx + 1;
				}
				var fIdx = 0;
				while (fIdx < ts.fields.length) {
					var df = ts.fields[fIdx];
					if (!provided.exists(df.name)) {
						pushErr(ctx, TEMissingField, "missing field '" + df.name + "' in record '" + info.name + "'", span);
					}
					fIdx = fIdx + 1;
				}
				if (hasSpread && spreadOrigin != null) {
					ctx.lastExprOrigin = spreadOrigin;
				} else {
					ctx.lastExprOrigin = null;
				}
			} else if (ts != null && ts.isAlias && ts.typeParams.length > 0) {
				var tpi = 0;
				while (tpi < ts.typeParams.length) {
					var fv = freshTypeVar(ctx, span);
					recSubst.set(ts.typeParams[tpi].id, fv);
					recTypeArgs.push(fv);
					tpi = tpi + 1;
				}
				if (hasSpread && spreadOrigin != null) {
					ctx.lastExprOrigin = spreadOrigin;
				} else {
					ctx.lastExprOrigin = null;
				}
			}
			return BTNamed(info.moduleName, info.name, recTypeArgs);
		}

		// Anonymous structural record: canonicalize alphabetically.
		var merged = hasSpread ? TyperRecords.mergeFields(spreadFields, explicitFields) : TyperRecords.canonicalizeFields(explicitFields);
		if (hasSpread && spreadOrigin != null) {
			ctx.lastExprOrigin = spreadOrigin;
			var cName = TyperRecords.canonicalRecordName(merged, ctx.subst);
			if (!ctx.program.originByCanonical.exists(cName)) ctx.program.originCanonicalOrder.push(cName);
			ctx.program.originByCanonical.set(cName, spreadOrigin);
		} else {
			ctx.lastExprOrigin = null;
		}
		return BTRecord(merged);
	}

	static function registerTypeDecls(ctx:TypeCtx, mod:ModuleTable, tm:TypedModule):Void {
		var i = 0;
		while (i < mod.ast.decls.length) {
			var d = mod.ast.decls[i];
			switch (d) {
				case DRecord(r):
					TyperRecords.validateRecordDecl(r, ctx.errors);
					var saved = saveActiveTypeParams(ctx);
					var tps = registerGenericParams(ctx, r.typeParams, "record '" + r.name + "'");
					tm.typeSchemes.set(r.name, {
						moduleName: mod.moduleName,
						name: r.name,
						typeParams: tps,
						isRecord: true,
						isEnum: false,
						isInterface: false,
						isAlias: false,
						isHostClass: TyperRecords.hasAttr(r.attrs, "host"),
						hasCustomImpl: false,
						isSyntheticEnum: false,
						aliasTarget: null,
						fields: [],
						fieldVis: [],
						variants: [],
						ifaceMethods: [],
						span: r.span
					});
					tm.typeOrder.push(r.name);
					restoreActiveTypeParams(ctx, saved);
				case DHostClass(hc):
					TyperRecords.validateRecordDecl(hc, ctx.errors);
					var saved = saveActiveTypeParams(ctx);
					var tps = registerGenericParams(ctx, hc.typeParams, "host class '" + hc.name + "'");
					tm.typeSchemes.set(hc.name, {
						moduleName: mod.moduleName,
						name: hc.name,
						typeParams: tps,
						isRecord: false,
						isEnum: false,
						isInterface: false,
						isAlias: false,
						isHostClass: true,
						hasCustomImpl: false,
						isSyntheticEnum: false,
						aliasTarget: null,
						fields: [],
						fieldVis: [],
						variants: [],
						ifaceMethods: [],
						span: hc.span
					});
					restoreActiveTypeParams(ctx, saved);
				case DEnum(e):
					TyperRecords.validateEnumDecl(e, ctx.errors);
					var saved = saveActiveTypeParams(ctx);
					var tps = registerGenericParams(ctx, e.typeParams, "enum '" + e.name + "'");
					tm.typeSchemes.set(e.name, {
						moduleName: mod.moduleName,
						name: e.name,
						typeParams: tps,
						isRecord: false,
						isEnum: true,
						isInterface: false,
						isAlias: false,
						isHostClass: false,
						hasCustomImpl: false,
						isSyntheticEnum: false,
						aliasTarget: null,
						fields: [],
						fieldVis: [],
						variants: [],
						ifaceMethods: [],
						span: e.span
					});
					restoreActiveTypeParams(ctx, saved);
				case DExtern(ext):
					switch (ext.inner) {
						case DInterface(iface):
							var saved = saveActiveTypeParams(ctx);
							var tps = registerGenericParams(ctx, iface.typeParams, "interface '" + iface.name + "'");
							tm.typeSchemes.set(iface.name, {
								moduleName: mod.moduleName,
								name: iface.name,
								typeParams: tps,
								isRecord: false,
								isEnum: false,
								isInterface: true,
								isAlias: false,
								isHostClass: false,
								hasCustomImpl: false,
								isSyntheticEnum: false,
								aliasTarget: null,
								fields: [],
								fieldVis: [],
								variants: [],
								ifaceMethods: [],
								span: iface.span
							});
							restoreActiveTypeParams(ctx, saved);
						case _:
					}
				case DInterface(iface):
					var saved = saveActiveTypeParams(ctx);
					var tps = registerGenericParams(ctx, iface.typeParams, "interface '" + iface.name + "'");
					tm.typeSchemes.set(iface.name, {
						moduleName: mod.moduleName,
						name: iface.name,
						typeParams: tps,
						isRecord: false,
						isEnum: false,
						isInterface: true,
						isAlias: false,
						isHostClass: false,
						hasCustomImpl: false,
						isSyntheticEnum: false,
						aliasTarget: null,
						fields: [],
						fieldVis: [],
						variants: [],
						ifaceMethods: [],
						span: iface.span
					});
					restoreActiveTypeParams(ctx, saved);
				case DTypeAlias(ta):
					var saved = saveActiveTypeParams(ctx);
					var tps = registerGenericParams(ctx, ta.typeParams, "type alias '" + ta.name + "'");
					tm.typeSchemes.set(ta.name, {
						moduleName: mod.moduleName,
						name: ta.name,
						typeParams: tps,
						isRecord: false,
						isEnum: false,
						isInterface: false,
						isAlias: true,
						isHostClass: false,
						hasCustomImpl: false,
						isSyntheticEnum: false,
						aliasTarget: null,
						fields: [],
						fieldVis: [],
						variants: [],
						ifaceMethods: [],
						span: ta.span
					});
					restoreActiveTypeParams(ctx, saved);
				default:
			}
			i = i + 1;
		}
	}

	static function registerModuleSignatures(ctx:TypeCtx, mod:ModuleTable, tm:TypedModule):Void {
		var i = 0;
		while (i < mod.ast.decls.length) {
			var d = mod.ast.decls[i];
			switch (d) {
				case DRecord(r):
					var ts = tm.typeSchemes.get(r.name);
					if (ts != null) {
						var saved = saveActiveTypeParams(ctx);
						var pIdx = 0;
						while (pIdx < ts.typeParams.length) {
							putActiveTypeParam(ctx, ts.typeParams[pIdx].name, ts.typeParams[pIdx]);
							pIdx = pIdx + 1;
						}
						var fIdx = 0;
						while (fIdx < r.fields.length) {
							var f = r.fields[fIdx];
							ts.fields.push({
								name: f.name,
								ty: resolveTypeExpr(ctx, f.ty),
								declOrder: f.declOrder
							});
							ts.fieldVis.push(f.vis);
							fIdx = fIdx + 1;
						}
						restoreActiveTypeParams(ctx, saved);
					}
				case DHostClass(hc):
					var ts = tm.typeSchemes.get(hc.name);
					if (ts != null) {
						var saved = saveActiveTypeParams(ctx);
						var pIdx = 0;
						while (pIdx < ts.typeParams.length) {
							putActiveTypeParam(ctx, ts.typeParams[pIdx].name, ts.typeParams[pIdx]);
							pIdx = pIdx + 1;
						}
						var fIdx = 0;
						while (fIdx < hc.fields.length) {
							var f = hc.fields[fIdx];
							ts.fields.push({
								name: f.name,
								ty: resolveTypeExpr(ctx, f.ty),
								declOrder: f.declOrder
							});
							ts.fieldVis.push(f.vis);
							fIdx = fIdx + 1;
						}
						restoreActiveTypeParams(ctx, saved);
					}
				case DEnum(e):
					var ts = tm.typeSchemes.get(e.name);
					if (ts != null) {
						var saved = saveActiveTypeParams(ctx);
						var pIdx = 0;
						while (pIdx < ts.typeParams.length) {
							putActiveTypeParam(ctx, ts.typeParams[pIdx].name, ts.typeParams[pIdx]);
							pIdx = pIdx + 1;
						}
						var vIdx = 0;
						while (vIdx < e.variants.length) {
							var v = e.variants[vIdx];
							var payload:BeepVariantPayload = switch (v.payload) {
								case PVUnit: BVPUnit;
								case PVTuple(tys):
									var rTys:Array<BeepType> = [];
									var tIdx = 0;
									while (tIdx < tys.length) {
										rTys.push(resolveTypeExpr(ctx, tys[tIdx]));
										tIdx = tIdx + 1;
									}
									BVPTuple(rTys);
								case PVNamed(fs):
									var rFs:Array<BeepRecordField> = [];
									var fIdx = 0;
									while (fIdx < fs.length) {
										rFs.push({
											name: fs[fIdx].name,
											ty: resolveTypeExpr(ctx, fs[fIdx].ty),
											declOrder: fs[fIdx].declOrder
										});
										fIdx = fIdx + 1;
									}
									BVPNamed(rFs);
							};
							ts.variants.push({
								name: v.name,
								payload: payload,
								declOrder: v.declOrder,
								span: v.span
							});
							vIdx = vIdx + 1;
						}
						restoreActiveTypeParams(ctx, saved);
					}
				case DTypeAlias(_):
					// Registered in dedicated two-phase pass before signature expansion.
				case DFn(fn):
					var saved = saveActiveTypeParams(ctx);
					var tps = registerGenericParams(ctx, fn.typeParams, "fn '" + fn.name + "'");
					applyWhereBounds(ctx, tps, fn.whereBounds, "fn '" + fn.name + "'");
					var paramSchemes:Array<ParamScheme> = [];
					var pIdx = 0;
					while (pIdx < fn.params.length) {
						var p = fn.params[pIdx];
						var pTy = p.ty != null ? resolveTypeExpr(ctx, p.ty) : freshTypeVar(ctx, p.span);
						paramSchemes.push({
							name: p.name,
							ty: pTy,
							isInout: p.isInout,
							isMut: p.isMut,
							span: p.span
						});
						pIdx = pIdx + 1;
					}
					var retTy = fn.retType != null ? resolveTypeExpr(ctx, fn.retType) : BTUnit;
					var isHostFn = fn.isExtern || TyperRecords.hasAttr(fn.attrs, "host");
					if (isHostFn) {
						var hpIdx = 0;
						while (hpIdx < paramSchemes.length) {
							TyperRecords.checkHostBoundaryType(paramSchemes[hpIdx].ty, ctx.subst, fn.name, paramSchemes[hpIdx].span, ctx.errors);
							hpIdx = hpIdx + 1;
						}
						TyperRecords.checkHostBoundaryType(retTy, ctx.subst, fn.name, fn.span, ctx.errors);
					}
					var fnSch:FnScheme = {
						moduleName: mod.moduleName,
						name: fn.name,
						typeParams: tps,
						params: paramSchemes,
						retType: retTy,
						isFlow: fn.isFlow,
						isHostBoundary: isHostFn,
						span: fn.span
					};
					tm.fnSchemes.set(fn.name, fnSch);
					restoreActiveTypeParams(ctx, saved);
				case DExtern(ext):
					switch (ext.inner) {
						case DFn(fn):
							var saved = saveActiveTypeParams(ctx);
							var tps = registerGenericParams(ctx, fn.typeParams, "extern fn '" + fn.name + "'");
							applyWhereBounds(ctx, tps, fn.whereBounds, "extern fn '" + fn.name + "'");
							var paramSchemes:Array<ParamScheme> = [];
							var pIdx = 0;
							while (pIdx < fn.params.length) {
								var p = fn.params[pIdx];
								var pTy = p.ty != null ? resolveTypeExpr(ctx, p.ty) : freshTypeVar(ctx, p.span);
								paramSchemes.push({
									name: p.name,
									ty: pTy,
									isInout: p.isInout,
									isMut: p.isMut,
									span: p.span
								});
								pIdx = pIdx + 1;
							}
							var retTy = fn.retType != null ? resolveTypeExpr(ctx, fn.retType) : BTUnit;
							var hpIdx = 0;
							while (hpIdx < paramSchemes.length) {
								TyperRecords.checkHostBoundaryType(paramSchemes[hpIdx].ty, ctx.subst, fn.name, paramSchemes[hpIdx].span, ctx.errors);
								hpIdx = hpIdx + 1;
							}
							TyperRecords.checkHostBoundaryType(retTy, ctx.subst, fn.name, fn.span, ctx.errors);
							var extSch:FnScheme = {
								moduleName: mod.moduleName,
								name: fn.name,
								typeParams: tps,
								params: paramSchemes,
								retType: retTy,
								isFlow: fn.isFlow,
								isHostBoundary: true,
								span: fn.span
							};
							tm.fnSchemes.set(fn.name, extSch);
							restoreActiveTypeParams(ctx, saved);
						case DInterface(iface):
							var ts = tm.typeSchemes.get(iface.name);
							if (ts != null) {
								ts.isInterface = true;
								var mIdx = 0;
								while (mIdx < iface.methods.length) {
									ts.ifaceMethods.push(TyperTraits.buildInterfaceMethodInfo(iface.methods[mIdx], mIdx));
									mIdx = mIdx + 1;
								}
							}
						default:
					}
				case DInterface(iface):
					var ts = tm.typeSchemes.get(iface.name);
					if (ts != null) {
						var mIdx = 0;
						while (mIdx < iface.methods.length) {
							ts.ifaceMethods.push(TyperTraits.buildInterfaceMethodInfo(iface.methods[mIdx], mIdx));
							mIdx = mIdx + 1;
						}
					}
				case DImpl(imp):
					var saved = saveActiveTypeParams(ctx);
					var tps = registerGenericParams(ctx, imp.typeParams, "impl");
					applyWhereBounds(ctx, tps, imp.whereBounds, "impl");
					if (imp.iface != null) {
						var tb = resolveTraitBound(ctx, imp.iface);
						if (tb != null) {
							var targetTy = resolveTypeExpr(ctx, imp.target);
							var isSD = TyperTraits.hasStructuralDeriveAttr(imp.attrs);
							var entry:ImplEntry = {
								moduleName: mod.moduleName,
								ifaceModule: tb.moduleName,
								ifaceName: tb.ifaceName,
								ifaceArgs: tb.args,
								target: targetTy,
								typeParams: tps,
								isStructuralDerive: isSD,
								span: imp.span
							};
							var orphanOk = TyperTraits.checkOrphanRule(
								mod.moduleName,
								tb.moduleName,
								tb.ifaceName,
								targetTy,
								isSD,
								ctx.subst,
								imp.span,
								ctx.errors
							);
							var overlapOk = TyperTraits.checkImplOverlap(
								entry,
								ctx.program.impls,
								ctx.subst,
								ctx.errors
							);
							if (orphanOk && overlapOk) {
								if (!isSD) {
									switch (targetTy) {
										case BTNamed(tmName, tnName, _):
											var tTs = lookupTypeScheme(ctx, tmName, tnName);
											if (tTs != null) tTs.hasCustomImpl = true;
										default:
									}
								}
								ctx.program.impls.push(entry);
							}
						}
					}
					restoreActiveTypeParams(ctx, saved);
				default:
			}
			i = i + 1;
		}
	}

	static function recordBinaryArith(ctx:TypeCtx, op:BinOp, operandTy:BeepType, span:Span):Void {
		var sem = TyperEffects.classifyBinaryArithSemantics(op, operandTy, ctx.subst);
		if (sem != null) {
			var opName = switch (op) {
				case OpAdd: "OpAdd";
				case OpSub: "OpSub";
				case OpMul: "OpMul";
				case OpDiv: "OpDiv";
				case OpMod: "OpMod";
				default: "";
			};
			ctx.program.arithSemantics.push({
				span: span,
				op: opName,
				semantics: sem
			});
		}
	}

	static function hasDisplayImpl(ctx:TypeCtx, ty:BeepType):Bool {
		var resolved = resolve(ty, ctx.subst);
		if (isBuiltinDisplayType(resolved)) return true;
		switch (resolved) {
			case BTTypeParam(tpId, _):
				if (ctx.typeParamBounds.exists(tpId)) {
					var declared = ctx.typeParamBounds.get(tpId);
					if (declared != null) {
						var bIdx = 0;
						while (bIdx < declared.length) {
							if (declared[bIdx].ifaceName == "Display") return true;
							bIdx = bIdx + 1;
						}
					}
				}
			default:
		}
		var impls = ctx.program.impls;
		var seenMods = new HashMap<String, Bool>();
		var i = 0;
		while (i < impls.length) {
			var imp = impls[i];
			if (imp.ifaceName == "Display" && imp.ifaceArgs.length == 0 && !seenMods.exists(imp.ifaceModule)) {
				seenMods.set(imp.ifaceModule, true);
				if (satisfiesBound(ctx, resolved, { moduleName: imp.ifaceModule, ifaceName: "Display", args: [], span: imp.span }, 0)) {
					return true;
				}
			}
			i = i + 1;
		}
		return false;
	}

	static function checkFnDecl(
		ctx:TypeCtx,
		mod:ModuleTable,
		tm:TypedModule,
		fn:FnDecl,
		hostTypes:HashMap<String, Bool>,
		valueTypes:HashMap<String, Bool>
	):Void {
		var scheme = tm.fnSchemes.get(fn.name);
		if (scheme == null) return;
		var saved = saveActiveTypeParams(ctx);
		var tpIdx = 0;
		while (tpIdx < scheme.typeParams.length) {
			putActiveTypeParam(ctx, scheme.typeParams[tpIdx].name, scheme.typeParams[tpIdx]);
			tpIdx = tpIdx + 1;
		}

		TyperEffects.checkEntrypointReturn(
			fn,
			scheme.retType,
			ctx.subst,
			function(errTy) return hasDisplayImpl(ctx, errTy),
			ctx.errors
		);

		TyperInout.checkFnDecl(fn, hostTypes, ctx.errors, valueTypes);

		ctx.fnVars = [];
		ctx.fnNextLocalId = 0;
		ctx.pendingVars = [];
		ctx.pendingBounds = [];
		ctx.pendingPropagationChecks = [];
		ctx.pendingArithChecks = [];
		ctx.subst = new HashMap<Int, BeepType>();
		ctx.scopes = [];
		ctx.varOrigins = new HashMap<Int, RecordOrigin>();
		ctx.lastExprOrigin = null;
		ctx.currentRetType = scheme.retType;
		pushScope(ctx);

		var pIdx = 0;
		while (pIdx < scheme.params.length) {
			var ps = scheme.params[pIdx];
			allocLocalVar(ctx, ps.name, ps.ty, ps.isMut, ps.isInout, ps.span);
			pIdx = pIdx + 1;
		}

		var inferredRet = scheme.retType;
		if (fn.body != null) {
			switch (fn.body) {
				case FExpr(ex):
					inferredRet = checkExpr(ctx, ex, scheme.retType);
				case FBlock(stmts):
					inferredRet = checkStmtListTail(ctx, stmts, scheme.retType, fn.span);
					unify(ctx, inferredRet, scheme.retType, fn.span);
					switch (resolve(inferredRet, ctx.subst)) {
						case BTNever: inferredRet = scheme.retType;
						case _:
					}
			}
		}

		popScope(ctx);
		flushPendingPropagationChecks(ctx);
		flushPendingArithChecks(ctx);
		finalizePendingBounds(ctx);
		finalizePendingVars(ctx, scheme);

		var resolvedVars:Array<TypedVar> = [];
		var vIdx = 0;
		while (vIdx < ctx.fnVars.length) {
			var v = ctx.fnVars[vIdx];
			resolvedVars.push({
				id: v.id,
				name: v.name,
				ty: resolveDeep(v.ty, ctx.subst),
				isMut: v.isMut,
				isInout: v.isInout,
				span: v.span
			});
			vIdx = vIdx + 1;
		}

		tm.fns.set(fn.name, {
			moduleName: mod.moduleName,
			name: fn.name,
			scheme: scheme,
			vars: resolvedVars,
			nextVarId: ctx.fnNextLocalId,
			inferredRet: resolveDeep(inferredRet, ctx.subst),
			span: fn.span
		});
		tm.fnOrder.push(fn.name);
		restoreActiveTypeParams(ctx, saved);
	}

	static function flushPendingArithChecks(ctx:TypeCtx):Void {
		var queue = ctx.pendingArithChecks;
		ctx.pendingArithChecks = [];
		var i = 0;
		while (i < queue.length) {
			var p = queue[i];
			var retTy = TyperEffects.checkArithMethod(p.spec, p.receiverTy, p.argCount, ctx.subst, p.span, ctx.errors);
			unify(ctx, retTy, p.expectedResultTy, p.span);
			i = i + 1;
		}
	}

	static function flushPendingPropagationChecks(ctx:TypeCtx):Void {
		var queue = ctx.pendingPropagationChecks;
		ctx.pendingPropagationChecks = [];
		var i = 0;
		while (i < queue.length) {
			var p = queue[i];
			var propTy = TyperEffects.checkPropagation(
				p.operandTy,
				p.retTy,
				ctx.subst,
				p.span,
				ctx.errors,
				function(a, b, s) return unify(ctx, a, b, s)
			);
			if (propTy != null) {
				unify(ctx, propTy, p.expectedResultTy, p.span);
			} else {
				switch (resolve(p.operandTy, ctx.subst)) {
					case BTVar(_):
						pushErr(
							ctx,
							TEInvalidPropagationOperand,
							"operator '?' requires Result<T, E> or Option<T>, got unresolved type " + typeToString(p.operandTy, ctx.subst),
							p.span
						);
					default:
				}
			}
			i = i + 1;
		}
	}

	static function flushPendingDynChecks(ctx:TypeCtx, checkedDyn:HashMap<String, Bool>):Void {
		var queue = ctx.pendingDynChecks;
		ctx.pendingDynChecks = [];
		var dIdx = 0;
		while (dIdx < queue.length) {
			var dc = queue[dIdx];
			var key = dc.moduleName + "." + dc.ifaceName;
			if (!checkedDyn.exists(key)) {
				checkedDyn.set(key, true);
				var ts = lookupTypeScheme(ctx, dc.moduleName, dc.ifaceName);
				if (ts == null || !ts.isInterface) {
					pushErr(ctx, TEInvalidTraitBound, "dyn requires an interface type, got '" + key + "'", dc.span);
				} else if (!ctx.program.vtables.exists(key)) {
					var layout = TyperTraits.checkDynObjectSafety(
						dc.moduleName,
						dc.ifaceName,
						ts.ifaceMethods,
						dc.span,
						ctx.errors
					);
					if (layout != null) {
						ctx.program.vtables.set(key, layout);
						ctx.program.vtableOrder.push(key);
					}
				}
			}
			dIdx = dIdx + 1;
		}
	}

	/**
	 * Type-check all modules in a validated SymbolTable.
	 */
	public static function typeCheck(symbols:SymbolTable):Result<TypedProgram, Array<BeepTypeError>> {
		var program:TypedProgram = {
			modules: new HashMap<String, TypedModule>(),
			moduleOrder: symbols.moduleOrder.copy(),
			impls: [],
			vtables: new HashMap<String, VTableLayout>(),
			vtableOrder: [],
			originByCanonical: new HashMap<String, RecordOrigin>(),
			originCanonicalOrder: [],
			arithSemantics: [],
			numericPolicy: TyperNumerics.defaultPolicy(),
			floatRoles: [],
			mathCalls: [],
			canonicalFloatKeys: [],
			hostInt64Abis: [],
			ownershipReport: null
		};
		var dummyMod = symbols.moduleOrder.length > 0 ? symbols.modules.get(symbols.moduleOrder[0]) : null;
		if (dummyMod == null) {
			return Ok(program);
		}
		var ctx:TypeCtx = {
			symbols: symbols,
			program: program,
			currentModule: dummyMod,
			subst: new HashMap<Int, BeepType>(),
			nextVarId: 0,
			nextTypeParamId: 1,
			pendingVars: [],
			pendingBounds: [],
			pendingDynChecks: [],
			pendingPropagationChecks: [],
			pendingArithChecks: [],
			typeParamBounds: new HashMap<Int, Array<TraitBound>>(),
			allFieldBounds: new HashMap<Int, Array<TraitBound>>(),
			inferredVarBounds: new HashMap<Int, Array<TraitBound>>(),
			activeTypeParams: new HashMap<String, GenericParamInfo>(),
			activeTypeParamNames: [],
			scopes: [],
			fnVars: [],
			fnNextLocalId: 0,
			currentRetType: BTUnit,
			deferAliasExpansion: false,
			varOrigins: new HashMap<Int, RecordOrigin>(),
			lastExprOrigin: null,
			comptimeCache: new ComptimeEvalCache(TypeVm.defaultConfig()),
			vmCtx: null,
			vmRegisteredModules: new HashMap<String, ModuleDecl>(),
			errors: []
		};

		// Allocate TypedModule shells and register type parameter headers first.
		var i = 0;
		while (i < symbols.moduleOrder.length) {
			var modName = symbols.moduleOrder[i];
			var mod = symbols.modules.get(modName);
			if (mod != null) {
				var tm:TypedModule = {
					moduleName: modName,
					fns: new HashMap<String, TypedFn>(),
					fnOrder: [],
					fnSchemes: new HashMap<String, FnScheme>(),
					typeSchemes: new HashMap<String, TypeDeclScheme>(),
					typeOrder: [],
					constTypes: new HashMap<String, BeepType>()
				};
				program.modules.set(modName, tm);
				ctx.currentModule = mod;
				registerTypeDecls(ctx, mod, tm);
			}
			i = i + 1;
		}

		// Register raw DTypeAlias targets across all modules without recursive expansion.
		ctx.deferAliasExpansion = true;
		var aModIdx = 0;
		while (aModIdx < symbols.moduleOrder.length) {
			var modName = symbols.moduleOrder[aModIdx];
			var mod = symbols.modules.get(modName);
			var tm = program.modules.get(modName);
			if (mod != null && tm != null) {
				ctx.currentModule = mod;
				var dIdx = 0;
				while (dIdx < mod.ast.decls.length) {
					switch (mod.ast.decls[dIdx]) {
						case DTypeAlias(ta):
							var ts = tm.typeSchemes.get(ta.name);
							if (ts != null) {
								var saved = saveActiveTypeParams(ctx);
								var pIdx = 0;
								while (pIdx < ts.typeParams.length) {
									putActiveTypeParam(ctx, ts.typeParams[pIdx].name, ts.typeParams[pIdx]);
									pIdx = pIdx + 1;
								}
								var deferTypeVm = ts.typeParams.length > 0 && switch (ta.target) {
									case TyCall("recordFromKeys", callArgs, _) if (callArgs.length == 2):
										tyExprMentionsActiveTypeParam(ctx, callArgs[0]);
									case _:
										isTypeVmExpr(ta.target) && tyExprMentionsActiveTypeParam(ctx, ta.target);
								};
								if (deferTypeVm) {
									ts.aliasTarget = null;
								} else {
									ts.aliasTarget = resolveTypeExpr(ctx, ta.target);
								}
								restoreActiveTypeParams(ctx, saved);
							}
						default:
					}
					dIdx = dIdx + 1;
				}
			}
			aModIdx = aModIdx + 1;
		}

		// Validate all registered type aliases (including unreferenced ones) for cycles.
		ctx.deferAliasExpansion = false;
		var vModIdx = 0;
		while (vModIdx < symbols.moduleOrder.length) {
			var modName = symbols.moduleOrder[vModIdx];
			var mod = symbols.modules.get(modName);
			var tm = program.modules.get(modName);
			if (mod != null && tm != null) {
				ctx.currentModule = mod;
				var dIdx = 0;
				while (dIdx < mod.ast.decls.length) {
					switch (mod.ast.decls[dIdx]) {
						case DTypeAlias(ta):
							var ts = tm.typeSchemes.get(ta.name);
							if (ts != null && ts.isAlias && ts.aliasTarget != null) {
								var didEvalTypeVm = false;
								if (ts.typeParams.length == 0) {
									switch (ta.target) {
										case TyNamed(p, args, _) if (args.length > 0):
											var tInfo = resolveNamedPath(ctx, p, ta.span);
											var tScheme = tInfo != null ? lookupTypeScheme(ctx, tInfo.moduleName, tInfo.name) : null;
											if (tScheme != null && tScheme.isAlias && tScheme.aliasTarget == null && tScheme.typeParams.length > 0) {
												ts.aliasTarget = evalTypeExprWithVm(ctx, ta.target, ta.span);
												didEvalTypeVm = true;
											}
										case _:
									}
								}
								if (!didEvalTypeVm) {
									var aliasKey = ts.moduleName + "." + ts.name;
									expandTypeAlias(ctx, ts.aliasTarget, 1, [aliasKey], ts.span);
								}
							}
						default:
					}
					dIdx = dIdx + 1;
				}
			}
			vModIdx = vModIdx + 1;
		}

		// Register function signatures, record field types, and impls.
		var j = 0;
		while (j < symbols.moduleOrder.length) {
			var modName = symbols.moduleOrder[j];
			var mod = symbols.modules.get(modName);
			var tm = program.modules.get(modName);
			if (mod != null && tm != null) {
				ctx.currentModule = mod;
				registerModuleSignatures(ctx, mod, tm);
			}
			j = j + 1;
		}

		// Record Dart @host / extern Int64/UInt64 ABI entries after all modules'
		// record/host class/enum fields and type aliases are fully populated.
		var abiModIdx = 0;
		while (abiModIdx < symbols.moduleOrder.length) {
			var modName = symbols.moduleOrder[abiModIdx];
			var mod = symbols.modules.get(modName);
			var tm = program.modules.get(modName);
			if (mod != null && tm != null) {
				var dIdx = 0;
				while (dIdx < mod.ast.decls.length) {
					var fnName:Null<String> = switch (mod.ast.decls[dIdx]) {
						case DFn(fn): fn.name;
						case DExtern(ext):
							switch (ext.inner) {
								case DFn(fn): fn.name;
								default: null;
							}
						default: null;
					};
					if (fnName != null) {
						var fnSch = tm.fnSchemes.get(fnName);
						if (fnSch != null) {
							TyperNumerics.recordHostInt64Abis(fnSch, ctx.subst, ctx.program.hostInt64Abis, ctx.program.modules);
						}
					}
					dIdx = dIdx + 1;
				}
			}
			abiModIdx = abiModIdx + 1;
		}

		// Detect direct value-record recursion cycles after all record fields are registered.
		TyperRecords.checkRecordCycles(program, ctx.errors);

		// Validate dyn object-safety checks queued during signature registration.
		var checkedDyn = new HashMap<String, Bool>();
		flushPendingDynChecks(ctx, checkedDyn);

		// Type-check const initializers.
		var cIdx = 0;
		while (cIdx < symbols.constOrder.length) {
			var ck = symbols.constOrder[cIdx];
			var cNode = symbols.consts.get(ck);
			if (cNode != null) {
				var mod = symbols.modules.get(cNode.moduleName);
				var tm = program.modules.get(cNode.moduleName);
				if (mod != null && tm != null) {
					ctx.currentModule = mod;
					ctx.fnVars = [];
					ctx.fnNextLocalId = 0;
					ctx.pendingVars = [];
					ctx.pendingBounds = [];
					ctx.subst = new HashMap<Int, BeepType>();
					ctx.scopes = [];
					var cTy:BeepType;
					if (cNode.decl.ty != null) {
						cTy = resolveTypeExpr(ctx, cNode.decl.ty);
						checkExpr(ctx, cNode.decl.value, cTy);
					} else {
						cTy = synthExpr(ctx, cNode.decl.value);
					}
					finalizePendingBounds(ctx);
					finalizePendingVars(ctx);
					tm.constTypes.set(cNode.name, resolveDeep(cTy, ctx.subst));
				}
			}
			cIdx = cIdx + 1;
		}

		// Type-check top-level let bindings so their resolved types are available in function bodies.
		var lk = 0;
		while (lk < symbols.moduleOrder.length) {
			var lModName = symbols.moduleOrder[lk];
			var lMod = symbols.modules.get(lModName);
			var lTm = program.modules.get(lModName);
			if (lMod != null && lTm != null) {
				ctx.currentModule = lMod;
				var ldIdx = 0;
				while (ldIdx < lMod.ast.decls.length) {
					switch (lMod.ast.decls[ldIdx]) {
						case DLet(ld):
							ctx.fnVars = [];
							ctx.fnNextLocalId = 0;
							ctx.pendingVars = [];
							ctx.pendingBounds = [];
							ctx.subst = new HashMap<Int, BeepType>();
							ctx.scopes = [];
							var lTy:BeepType;
							if (ld.ty != null) {
								lTy = resolveTypeExpr(ctx, ld.ty);
								checkExpr(ctx, ld.value, lTy);
							} else {
								lTy = synthExpr(ctx, ld.value);
							}
							finalizePendingBounds(ctx);
							finalizePendingVars(ctx);
							lTm.constTypes.set(ld.name, resolveDeep(lTy, ctx.subst));
						case _:
					}
					ldIdx = ldIdx + 1;
				}
			}
			lk = lk + 1;
		}

		// Type-check function bodies.
		var k = 0;
		while (k < symbols.moduleOrder.length) {
			var modName = symbols.moduleOrder[k];
			var mod = symbols.modules.get(modName);
			var tm = program.modules.get(modName);
			if (mod != null && tm != null) {
				ctx.currentModule = mod;
				var hostTypes = TyperInout.collectModuleHostTypeNames(ctx.symbols, mod);
				var valueTypes = TyperInout.collectModuleValueTypeNames(ctx.symbols, mod);
				var dIdx = 0;
				while (dIdx < mod.ast.decls.length) {
					switch (mod.ast.decls[dIdx]) {
						case DFn(fn):
							checkFnDecl(ctx, mod, tm, fn, hostTypes, valueTypes);
						default:
					}
					dIdx = dIdx + 1;
				}
			}
			k = k + 1;
		}

		// Flush any dyn object-safety checks discovered inside function bodies or const initializers.
		flushPendingDynChecks(ctx, checkedDyn);

		// Run ownership, L3-in-L2, static closure-cycle, CoW container, nonEscapingMut,
		// and @host class Send + Sync checks across all modules.
		program.ownershipReport = TyperOwnership.checkProgram(symbols, program, ctx.errors);

		if (ctx.errors.length > 0) {
			return Err(ctx.errors);
		}
		return Ok(program);
	}
}
