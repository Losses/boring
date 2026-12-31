package beep;

import std.HashMap;
import beep.Ast;
import beep.Typer;
import beep.TyperRecords;

typedef InterfaceMethodInfo = {
	name:String,
	hasSelf:Bool,
	isMutSelf:Bool,
	hasWritesEffect:Bool,
	hasFlowEffect:Bool,
	typeParamCount:Int,
	hasSelfInReturn:Bool,
	hasSelfOutsideReceiver:Bool,
	slotIndex:Int,
	span:Span
}

typedef VTableSlot = {
	slotIndex:Int,
	name:String,
	isMutSelf:Bool,
	hasWritesEffect:Bool,
	hasFlowEffect:Bool
}

typedef VTableLayout = {
	ifaceModule:String,
	ifaceName:String,
	slots:Array<VTableSlot>
}

/**
 * Pure Beep impl coherence, orphan rule, dyn object-safety,
 * vtable layout, and @structuralDerive checking.
 *
 * Strictly isolated from beep.Vm / beep.BbcWriter / beep.VmExec / beep.TypeVm.
 */
class TyperTraits {
	static inline var MAX_DERIVE_DEPTH:Int = 32;
	static inline var MAX_UNIFY_DEPTH:Int = 32;

	public static function packageOfModule(modName:String):String {
		var lastDot = modName.lastIndexOf(".");
		if (lastDot < 0) return modName;
		return modName.substr(0, lastDot);
	}

	public static function samePackage(a:String, b:String):Bool {
		var dotA = a.lastIndexOf(".");
		var dotB = b.lastIndexOf(".");
		if (dotA < 0 && dotB < 0) return a == b;
		if (dotA < 0 || dotB < 0) return false;
		return packageOfModule(a) == packageOfModule(b);
	}

	public static function isCanonicalStructuralTrait(ifaceName:String):Bool {
		return ifaceName == "Eq"
			|| ifaceName == "Hash"
			|| ifaceName == "Display"
			|| ifaceName == "Debug"
			|| ifaceName == "Codec";
	}

	public static function hasStructuralDeriveAttr(attrs:Array<Attr>):Bool {
		return TyperRecords.hasAttr(attrs, "structuralDerive");
	}

	public static function isTargetLocal(
		implModule:String,
		target:BeepType,
		subst:HashMap<Int, BeepType>
	):Bool {
		var resolved = Typer.resolve(target, subst);
		return switch (resolved) {
			case BTNamed(targetMod, _, _):
				samePackage(implModule, targetMod);
			default:
				false;
		};
	}

	public static function checkOrphanRule(
		implModule:String,
		ifaceModule:String,
		ifaceName:String,
		target:BeepType,
		isStructuralDerive:Bool,
		subst:HashMap<Int, BeepType>,
		span:Span,
		errors:Array<BeepTypeError>
	):Bool {
		var resolved = Typer.resolve(target, subst);
		if (isStructuralDerive) {
			if (!isCanonicalStructuralTrait(ifaceName)) {
				errors.push({
					kind: TEInvalidStructuralDerive,
					message: "@structuralDerive only supports canonical structural traits (Eq, Hash, Display, Debug, Codec), got '" + ifaceName + "'",
					span: span
				});
				return false;
			}
			if (!samePackage(implModule, ifaceModule) && !(ifaceModule == "" && isCanonicalStructuralTrait(ifaceName))) {
				errors.push({
					kind: TEOrphanImpl,
					message: "@structuralDerive for '" + ifaceModule + "." + ifaceName + "' must be declared in the trait's defining package",
					span: span
				});
				return false;
			}
			switch (resolved) {
				case BTRecord(_), BTTypeParam(_, _):
					return true;
				default:
					errors.push({
						kind: TEInvalidStructuralDerive,
						message: "@structuralDerive applies only to anonymous structural records, not '" + Typer.typeToString(resolved, subst) + "'",
						span: span
					});
					return false;
			}
		}

		// Standard impl I for T rejects anonymous structural records outright.
		switch (resolved) {
			case BTRecord(_):
				errors.push({
					kind: TEOrphanImpl,
					message: "standard impl for '" + ifaceName + "' cannot target anonymous structural record; use a nominal type or @structuralDerive",
					span: span
				});
				return false;
			default:
		}

		var traitLocal = samePackage(implModule, ifaceModule);
		var targetLocal = isTargetLocal(implModule, resolved, subst);
		if (!traitLocal && !targetLocal) {
			errors.push({
				kind: TEOrphanImpl,
				message: "orphan impl: neither trait '" + ifaceModule + "." + ifaceName + "' nor target '" + Typer.typeToString(resolved, subst) + "' is declared in package '" + packageOfModule(implModule) + "'",
				span: span
			});
			return false;
		}
		return true;
	}

	static function alphaRenameType(
		ty:BeepType,
		tpIds:HashMap<Int, Int>,
		subst:HashMap<Int, BeepType>
	):BeepType {
		var r = Typer.resolve(ty, subst);
		return switch (r) {
			case BTTypeParam(id, name):
				if (tpIds.exists(id)) {
					var mapped = tpIds.get(id);
					BTVar(mapped != null ? mapped : id);
				} else {
					r;
				}
			case BTNamed(m, n, args):
				var nextArgs:Array<BeepType> = [];
				var i = 0;
				while (i < args.length) {
					nextArgs.push(alphaRenameType(args[i], tpIds, subst));
					i = i + 1;
				}
				BTNamed(m, n, nextArgs);
			case BTTuple(items):
				var nextItems:Array<BeepType> = [];
				var i = 0;
				while (i < items.length) {
					nextItems.push(alphaRenameType(items[i], tpIds, subst));
					i = i + 1;
				}
				BTTuple(nextItems);
			case BTFn(params, ret, isFlow):
				var nextParams:Array<BeepType> = [];
				var i = 0;
				while (i < params.length) {
					nextParams.push(alphaRenameType(params[i], tpIds, subst));
					i = i + 1;
				}
				BTFn(nextParams, alphaRenameType(ret, tpIds, subst), isFlow);
			case BTInout(inner):
				BTInout(alphaRenameType(inner, tpIds, subst));
			case BTDyn(m, n, args):
				var nextArgs:Array<BeepType> = [];
				var i = 0;
				while (i < args.length) {
					nextArgs.push(alphaRenameType(args[i], tpIds, subst));
					i = i + 1;
				}
				BTDyn(m, n, nextArgs);
			case BTRecord(fields):
				var nextFields:Array<BeepRecordField> = [];
				var i = 0;
				while (i < fields.length) {
					nextFields.push({
						name: fields[i].name,
						ty: alphaRenameType(fields[i].ty, tpIds, subst),
						declOrder: fields[i].declOrder
					});
					i = i + 1;
				}
				BTRecord(TyperRecords.canonicalizeFields(nextFields));
			case BTUnion(members):
				var nextMembers:Array<BeepType> = [];
				var i = 0;
				while (i < members.length) {
					nextMembers.push(alphaRenameType(members[i], tpIds, subst));
					i = i + 1;
				}
				BTUnion(nextMembers);
			default:
				r;
		};
	}

	static function alphaOccurs(id:Int, ty:BeepType, env:HashMap<Int, BeepType>, depth:Int):Bool {
		if (depth > MAX_UNIFY_DEPTH) return true;
		var r = Typer.resolve(ty, env);
		return switch (r) {
			case BTVar(other): other == id;
			case BTNamed(_, _, args):
				var i = 0;
				while (i < args.length) {
					if (alphaOccurs(id, args[i], env, depth + 1)) return true;
					i = i + 1;
				}
				false;
			case BTTuple(items):
				var i = 0;
				while (i < items.length) {
					if (alphaOccurs(id, items[i], env, depth + 1)) return true;
					i = i + 1;
				}
				false;
			case BTFn(params, ret, _):
				var i = 0;
				while (i < params.length) {
					if (alphaOccurs(id, params[i], env, depth + 1)) return true;
					i = i + 1;
				}
				alphaOccurs(id, ret, env, depth + 1);
			case BTInout(inner):
				alphaOccurs(id, inner, env, depth + 1);
			case BTDyn(_, _, args):
				var i = 0;
				while (i < args.length) {
					if (alphaOccurs(id, args[i], env, depth + 1)) return true;
					i = i + 1;
				}
				false;
			case BTRecord(fields):
				var i = 0;
				while (i < fields.length) {
					if (alphaOccurs(id, fields[i].ty, env, depth + 1)) return true;
					i = i + 1;
				}
				false;
			case BTUnion(members):
				var i = 0;
				while (i < members.length) {
					if (alphaOccurs(id, members[i], env, depth + 1)) return true;
					i = i + 1;
				}
				false;
			default:
				false;
		};
	}

	static function typesUnifyAlpha(
		a:BeepType,
		b:BeepType,
		env:HashMap<Int, BeepType>,
		depth:Int
	):Bool {
		if (depth > MAX_UNIFY_DEPTH) return false;
		var ra = Typer.resolve(a, env);
		var rb = Typer.resolve(b, env);
		switch (ra) {
			case BTVar(idA):
				switch (rb) {
					case BTVar(idB):
						if (idA == idB) return true;
						env.set(idA, rb);
						return true;
					default:
						if (alphaOccurs(idA, rb, env, depth + 1)) return false;
						env.set(idA, rb);
						return true;
				}
			default:
		}
		switch (rb) {
			case BTVar(idB):
				if (alphaOccurs(idB, ra, env, depth + 1)) return false;
				env.set(idB, ra);
				return true;
			default:
		}
		return switch (ra) {
			case BTNamed(ma, na, argsA):
				switch (rb) {
					case BTNamed(mb, nb, argsB):
						if (ma != mb || na != nb || argsA.length != argsB.length) {
							false;
						} else {
							var i = 0;
							while (i < argsA.length) {
								if (!typesUnifyAlpha(argsA[i], argsB[i], env, depth + 1)) return false;
								i = i + 1;
							}
							true;
						}
					default:
						false;
				}
			case BTTuple(itemsA):
				switch (rb) {
					case BTTuple(itemsB):
						if (itemsA.length != itemsB.length) {
							false;
						} else {
							var i = 0;
							while (i < itemsA.length) {
								if (!typesUnifyAlpha(itemsA[i], itemsB[i], env, depth + 1)) return false;
								i = i + 1;
							}
							true;
						}
					default:
						false;
				}
			case BTFn(pA, rA, fA):
				switch (rb) {
					case BTFn(pB, rB, fB):
						if (fA != fB || pA.length != pB.length) {
							false;
						} else {
							var i = 0;
							while (i < pA.length) {
								if (!typesUnifyAlpha(pA[i], pB[i], env, depth + 1)) return false;
								i = i + 1;
							}
							typesUnifyAlpha(rA, rB, env, depth + 1);
						}
					default:
						false;
				}
			case BTInout(inA):
				switch (rb) {
					case BTInout(inB): typesUnifyAlpha(inA, inB, env, depth + 1);
					default: false;
				}
			case BTDyn(ma, na, argsA):
				switch (rb) {
					case BTDyn(mb, nb, argsB):
						if (ma != mb || na != nb || argsA.length != argsB.length) {
							false;
						} else {
							var i = 0;
							while (i < argsA.length) {
								if (!typesUnifyAlpha(argsA[i], argsB[i], env, depth + 1)) return false;
								i = i + 1;
							}
							true;
						}
					default:
						false;
				}
			case BTRecord(fsA):
				switch (rb) {
					case BTRecord(fsB):
						if (fsA.length != fsB.length) {
							false;
						} else {
							var i = 0;
							while (i < fsA.length) {
								if (fsA[i].name != fsB[i].name) return false;
								if (!typesUnifyAlpha(fsA[i].ty, fsB[i].ty, env, depth + 1)) return false;
								i = i + 1;
							}
							true;
						}
					default:
						false;
				}
			case BTUnion(membersA):
				switch (rb) {
					case BTUnion(membersB):
						unifyUnionMembers(membersA, membersB, env, depth + 1);
					default:
						var i = 0;
						while (i < membersA.length) {
							var trail:Array<Int> = [];
							if (typesUnifyAlphaTracked(membersA[i], rb, env, depth + 1, trail)) {
								return true;
							}
							undoEnvTrail(env, trail);
							i = i + 1;
						}
						false;
				}
			default:
				switch (rb) {
					case BTUnion(membersB):
						var i = 0;
						while (i < membersB.length) {
							var trail:Array<Int> = [];
							if (typesUnifyAlphaTracked(ra, membersB[i], env, depth + 1, trail)) {
								return true;
							}
							undoEnvTrail(env, trail);
							i = i + 1;
						}
						false;
					default:
						Typer.typesEqual(ra, rb, env);
				}
		};
	}

	static function undoEnvTrail(env:HashMap<Int, BeepType>, trail:Array<Int>):Void {
		var i = trail.length - 1;
		while (i >= 0) {
			env.remove(trail[i]);
			i = i - 1;
		}
	}

	static function typesUnifyAlphaTracked(
		a:BeepType,
		b:BeepType,
		env:HashMap<Int, BeepType>,
		depth:Int,
		trail:Array<Int>
	):Bool {
		if (depth > MAX_UNIFY_DEPTH) return false;
		var ra = Typer.resolve(a, env);
		var rb = Typer.resolve(b, env);
		switch (ra) {
			case BTVar(idA):
				switch (rb) {
					case BTVar(idB):
						if (idA == idB) return true;
						if (!env.exists(idA)) trail.push(idA);
						env.set(idA, rb);
						return true;
					default:
						if (alphaOccurs(idA, rb, env, depth + 1)) return false;
						if (!env.exists(idA)) trail.push(idA);
						env.set(idA, rb);
						return true;
				}
			default:
		}
		switch (rb) {
			case BTVar(idB):
				if (alphaOccurs(idB, ra, env, depth + 1)) return false;
				if (!env.exists(idB)) trail.push(idB);
				env.set(idB, ra);
				return true;
			default:
		}
		return typesUnifyAlpha(ra, rb, env, depth);
	}

	static function unifyUnionMembers(
		membersA:Array<BeepType>,
		membersB:Array<BeepType>,
		env:HashMap<Int, BeepType>,
		depth:Int
	):Bool {
		if (membersA.length != membersB.length) return false;
		var usedB:Array<Bool> = [];
		var u = 0;
		while (u < membersB.length) {
			usedB.push(false);
			u = u + 1;
		}
		return matchUnionAt(membersA, membersB, usedB, 0, env, depth);
	}

	static function matchUnionAt(
		membersA:Array<BeepType>,
		membersB:Array<BeepType>,
		usedB:Array<Bool>,
		idxA:Int,
		env:HashMap<Int, BeepType>,
		depth:Int
	):Bool {
		if (idxA >= membersA.length) return true;
		var j = 0;
		while (j < membersB.length) {
			if (!usedB[j]) {
				usedB[j] = true;
				var trail:Array<Int> = [];
				if (typesUnifyAlphaTracked(membersA[idxA], membersB[j], env, depth, trail)) {
					if (matchUnionAt(membersA, membersB, usedB, idxA + 1, env, depth)) {
						return true;
					}
				}
				undoEnvTrail(env, trail);
				usedB[j] = false;
			}
			j = j + 1;
		}
		return false;
	}

	static function buildAlphaMap(typeParams:Array<GenericParamInfo>, baseId:Int):HashMap<Int, Int> {
		var m = new HashMap<Int, Int>();
		var i = 0;
		while (i < typeParams.length) {
			m.set(typeParams[i].id, baseId - i);
			i = i + 1;
		}
		return m;
	}

	public static function checkImplOverlap(
		candidate:ImplEntry,
		existing:Array<ImplEntry>,
		subst:HashMap<Int, BeepType>,
		errors:Array<BeepTypeError>
	):Bool {
		var i = 0;
		while (i < existing.length) {
			var prev = existing[i];
			if (prev.isStructuralDerive == candidate.isStructuralDerive
				&& prev.ifaceModule == candidate.ifaceModule
				&& prev.ifaceName == candidate.ifaceName
				&& prev.ifaceArgs.length == candidate.ifaceArgs.length) {
				var env = new HashMap<Int, BeepType>();
				var candMap = buildAlphaMap(candidate.typeParams, -1000);
				var prevMap = buildAlphaMap(prev.typeParams, -100000);
				var candTarget = alphaRenameType(candidate.target, candMap, subst);
				var prevTarget = alphaRenameType(prev.target, prevMap, subst);
				var overlap = typesUnifyAlpha(candTarget, prevTarget, env, 0);
				if (overlap) {
					var aIdx = 0;
					while (aIdx < candidate.ifaceArgs.length) {
						var ca = alphaRenameType(candidate.ifaceArgs[aIdx], candMap, subst);
						var pa = alphaRenameType(prev.ifaceArgs[aIdx], prevMap, subst);
						if (!typesUnifyAlpha(ca, pa, env, 0)) {
							overlap = false;
							break;
						}
						aIdx = aIdx + 1;
					}
				}
				if (overlap) {
					errors.push({
						kind: TEOverlappingImpl,
						message: "overlapping impl for '" + candidate.ifaceModule + "." + candidate.ifaceName + "' on target '" + Typer.typeToString(candidate.target, subst) + "'",
						span: candidate.span
					});
					return false;
				}
			}
			i = i + 1;
		}
		return true;
	}

	public static function checkTypeExprUsesSelf(ty:TypeExpr):Bool {
		return switch (ty) {
			case TySelf(_):
				true;
			case TyNamed(path, args, _):
				if (path.length == 1 && path[0] == "Self") {
					true;
				} else {
					var i = 0;
					while (i < args.length) {
						if (checkTypeExprUsesSelf(args[i])) return true;
						i = i + 1;
					}
					false;
				}
			case TyFn(params, ret, _, _):
				var i = 0;
				while (i < params.length) {
					if (checkTypeExprUsesSelf(params[i])) return true;
					i = i + 1;
				}
				checkTypeExprUsesSelf(ret);
			case TyTuple(items, _):
				var i = 0;
				while (i < items.length) {
					if (checkTypeExprUsesSelf(items[i])) return true;
					i = i + 1;
				}
				false;
			case TyDyn(iface, _):
				checkTypeExprUsesSelf(iface);
			case TyRecord(fields, _):
				var i = 0;
				while (i < fields.length) {
					if (checkTypeExprUsesSelf(fields[i].ty)) return true;
					i = i + 1;
				}
				false;
			case TyUnion(left, right, _), TyPlus(left, right, _):
				checkTypeExprUsesSelf(left) || checkTypeExprUsesSelf(right);
			case TyMinus(left, _, _):
				checkTypeExprUsesSelf(left);
			case TyInout(inner, _):
				checkTypeExprUsesSelf(inner);
			case TyCall(_, args, _):
				var i = 0;
				while (i < args.length) {
					if (checkTypeExprUsesSelf(args[i])) return true;
					i = i + 1;
				}
				false;
			case TyArrayLit(items, _):
				var i = 0;
				while (i < items.length) {
					if (checkTypeExprUsesSelf(items[i])) return true;
					i = i + 1;
				}
				false;
			case TyIf(_, thenTy, elseTy, _):
				checkTypeExprUsesSelf(thenTy) || (elseTy != null && checkTypeExprUsesSelf(elseTy));
			case TyMatch(scrutinee, arms, _):
				if (checkTypeExprUsesSelf(scrutinee)) {
					true;
				} else {
					var i = 0;
					while (i < arms.length) {
						if (checkTypeExprUsesSelf(arms[i].pattern) || checkTypeExprUsesSelf(arms[i].body)) return true;
						i = i + 1;
					}
					false;
				}
			case TyLiteral(_, _), TyUnit(_):
				false;
		};
	}

	public static function buildInterfaceMethodInfo(fn:FnDecl, slotIndex:Int):InterfaceMethodInfo {
		var hasSelf = fn.params.length > 0 && fn.params[0].isSelf;
		var isMutSelf = hasSelf && fn.params[0].isMut;
		var hasWritesEffect = fn.effect == EWrites;
		var hasSelfInReturn = fn.retType != null && checkTypeExprUsesSelf(fn.retType);
		var hasSelfOutsideReceiver = false;
		var startIdx = hasSelf ? 1 : 0;
		var i = startIdx;
		while (i < fn.params.length) {
			var p = fn.params[i];
			if (p.ty != null && checkTypeExprUsesSelf(p.ty)) {
				hasSelfOutsideReceiver = true;
				break;
			}
			i = i + 1;
		}
		return {
			name: fn.name,
			hasSelf: hasSelf,
			isMutSelf: isMutSelf,
			hasWritesEffect: hasWritesEffect,
			hasFlowEffect: fn.isFlow,
			typeParamCount: fn.typeParams.length,
			hasSelfInReturn: hasSelfInReturn,
			hasSelfOutsideReceiver: hasSelfOutsideReceiver,
			slotIndex: slotIndex,
			span: fn.span
		};
	}

	public static function checkDynObjectSafety(
		ifaceModule:String,
		ifaceName:String,
		methods:Array<InterfaceMethodInfo>,
		span:Span,
		errors:Array<BeepTypeError>
	):Null<VTableLayout> {
		var ok = true;
		var slots:Array<VTableSlot> = [];
		var i = 0;
		while (i < methods.length) {
			var m = methods[i];
			if (!m.hasSelf) {
				errors.push({
					kind: TENotObjectSafe,
					message: "interface '" + ifaceModule + "." + ifaceName + "' is not object-safe for dyn: method '" + m.name + "' must take a self receiver",
					span: m.span
				});
				ok = false;
			}
			if (m.typeParamCount > 0) {
				errors.push({
					kind: TENotObjectSafe,
					message: "interface '" + ifaceModule + "." + ifaceName + "' is not object-safe for dyn: method '" + m.name + "' cannot be generic",
					span: m.span
				});
				ok = false;
			}
			if (m.hasSelfInReturn) {
				errors.push({
					kind: TENotObjectSafe,
					message: "interface '" + ifaceModule + "." + ifaceName + "' is not object-safe for dyn: method '" + m.name + "' returns Self",
					span: m.span
				});
				ok = false;
			}
			if (m.hasSelfOutsideReceiver) {
				errors.push({
					kind: TENotObjectSafe,
					message: "interface '" + ifaceModule + "." + ifaceName + "' is not object-safe for dyn: method '" + m.name + "' uses Self outside receiver",
					span: m.span
				});
				ok = false;
			}
			slots.push({
				slotIndex: i,
				name: m.name,
				isMutSelf: m.isMutSelf,
				hasWritesEffect: m.hasWritesEffect,
				hasFlowEffect: m.hasFlowEffect
			});
			i = i + 1;
		}
		if (!ok) return null;
		return {
			ifaceModule: ifaceModule,
			ifaceName: ifaceName,
			slots: slots
		};
	}

	public static function typeSatisfiesStructuralTrait(
		ty:BeepType,
		traitName:String,
		callerModule:String,
		subst:HashMap<Int, BeepType>,
		lookupType:String->String->Null<TypeDeclScheme>,
		depth:Int,
		visited:HashMap<String, Bool>
	):Bool {
		if (depth > MAX_DERIVE_DEPTH) return false;
		var r = Typer.resolve(ty, subst);
		return switch (r) {
			case BTUnit, BTBool, BTInt, BTInt8, BTInt16, BTInt64,
				BTUInt8, BTUInt16, BTUInt32, BTUInt64,
				BTFloat, BTFloat32, BTDecimal, BTString, BTChar, BTBytes,
				BTLitStr(_), BTLitInt(_), BTLitBool(_):
				true;
			case BTFn(_, _, _), BTDyn(_, _, _), BTInout(_), BTVar(_), BTTypeParam(_, _), BTNever:
				false;
			case BTUnion(members):
				var i = 0;
				while (i < members.length) {
					if (!typeSatisfiesStructuralTrait(members[i], traitName, callerModule, subst, lookupType, depth + 1, visited)) {
						return false;
					}
					i = i + 1;
				}
				members.length > 0;
			case BTTuple(items):
				var i = 0;
				while (i < items.length) {
					if (!typeSatisfiesStructuralTrait(items[i], traitName, callerModule, subst, lookupType, depth + 1, visited)) {
						return false;
					}
					i = i + 1;
				}
				true;
			case BTRecord(fields):
				recordSatisfiesStructuralTraitWithVisited(fields, null, callerModule, callerModule, traitName, subst, lookupType, depth + 1, visited);
			case BTNamed(m, n, args):
				var argParts:Array<String> = [];
				var ai = 0;
				while (ai < args.length) {
					argParts.push(Typer.typeToString(args[ai], subst));
					ai = ai + 1;
				}
				var key = argParts.length > 0
					? m + "." + n + "<" + argParts.join(",") + ">"
					: m + "." + n;
				if (visited.exists(key)) return true;
				var ts = lookupType(m, n);
				if (ts == null) {
					if (n == "Option" || n == "Result" || n == "Array"
						|| n == "MutArray" || n == "ReadOnlySlice" || n == "Map"
						|| n == "Box" || n == "Set") {
						var ci = 0;
						while (ci < args.length) {
							if (!typeSatisfiesStructuralTrait(args[ci], traitName, callerModule, subst, lookupType, depth + 1, visited)) {
								return false;
							}
							ci = ci + 1;
						}
						return true;
					}
					return false;
				}
				if (ts.isHostClass) return false;
				if (ts.typeParams.length != args.length) return false;
				var pMap = TyperRecords.buildParamMap(ts.typeParams, args);
				if (ts.isRecord) {
					var instFields:Array<BeepRecordField> = [];
					var fi = 0;
					while (fi < ts.fields.length) {
						instFields.push({
							name: ts.fields[fi].name,
							ty: TyperRecords.substituteTypeParams(ts.fields[fi].ty, pMap, subst),
							declOrder: ts.fields[fi].declOrder
						});
						fi = fi + 1;
					}
					visited.set(key, true);
					var recOk = recordSatisfiesStructuralTraitWithVisited(instFields, ts.fieldVis, ts.moduleName, callerModule, traitName, subst, lookupType, depth + 1, visited);
					visited.remove(key);
					recOk;
				} else if (ts.isEnum) {
					visited.set(key, true);
					var vIdx = 0;
					while (vIdx < ts.variants.length) {
						switch (ts.variants[vIdx].payload) {
							case BVPUnit:
							case BVPTuple(tys):
								var tIdx = 0;
								while (tIdx < tys.length) {
									var tTy = TyperRecords.substituteTypeParams(tys[tIdx], pMap, subst);
									if (!typeSatisfiesStructuralTrait(tTy, traitName, callerModule, subst, lookupType, depth + 1, visited)) {
										visited.remove(key);
										return false;
									}
									tIdx = tIdx + 1;
								}
							case BVPNamed(fs):
								var instNamed:Array<BeepRecordField> = [];
								var nfIdx = 0;
								while (nfIdx < fs.length) {
									instNamed.push({
										name: fs[nfIdx].name,
										ty: TyperRecords.substituteTypeParams(fs[nfIdx].ty, pMap, subst),
										declOrder: fs[nfIdx].declOrder
									});
									nfIdx = nfIdx + 1;
								}
								if (!recordSatisfiesStructuralTraitWithVisited(instNamed, null, ts.moduleName, callerModule, traitName, subst, lookupType, depth + 1, visited)) {
									visited.remove(key);
									return false;
								}
						}
						vIdx = vIdx + 1;
					}
					visited.remove(key);
					true;
				} else if (ts.isAlias && ts.aliasTarget != null) {
					var instTarget = TyperRecords.substituteTypeParams(ts.aliasTarget, pMap, subst);
					visited.set(key, true);
					var aliasOk = typeSatisfiesStructuralTrait(instTarget, traitName, callerModule, subst, lookupType, depth + 1, visited);
					visited.remove(key);
					aliasOk;
				} else {
					false;
				}
		};
	}

	static function recordSatisfiesStructuralTraitWithVisited(
		fields:Array<BeepRecordField>,
		fieldVis:Null<Array<Visibility>>,
		recordModule:String,
		callerModule:String,
		traitName:String,
		subst:HashMap<Int, BeepType>,
		lookupType:String->String->Null<TypeDeclScheme>,
		depth:Int,
		visited:HashMap<String, Bool>
	):Bool {
		if (!isCanonicalStructuralTrait(traitName)) return false;
		if (depth > MAX_DERIVE_DEPTH) return false;
		var isSameMod = recordModule == callerModule;
		var isSamePkg = samePackage(recordModule, callerModule);
		var i = 0;
		while (i < fields.length) {
			var visible = true;
			if (fieldVis != null && i < fieldVis.length) {
				var v = fieldVis[i];
				visible = switch (v) {
					case VPublic: true;
					case VPackage: isSamePkg;
					case VPrivate: isSameMod;
				};
			}
			// Hidden private/package fields outside visibility scope cannot satisfy any canonical structural trait.
			if (!visible) {
				return false;
			}
			if (!typeSatisfiesStructuralTrait(fields[i].ty, traitName, callerModule, subst, lookupType, depth + 1, visited)) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	public static function recordSatisfiesStructuralTrait(
		fields:Array<BeepRecordField>,
		fieldVis:Null<Array<Visibility>>,
		recordModule:String,
		callerModule:String,
		traitName:String,
		subst:HashMap<Int, BeepType>,
		lookupType:String->String->Null<TypeDeclScheme>,
		depth:Int,
		?visited:HashMap<String, Bool>
	):Bool {
		var visSet = visited != null ? visited : new HashMap<String, Bool>();
		return recordSatisfiesStructuralTraitWithVisited(
			fields,
			fieldVis,
			recordModule,
			callerModule,
			traitName,
			subst,
			lookupType,
			depth,
			visSet
		);
	}
}
