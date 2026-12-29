package beep;

import std.HashMap;
import std.Result;
import beep.Ast.Span;
import beep.Typer.BeepEnumVariant;
import beep.Typer.BeepVariantPayload;
import beep.Typer.BeepRecordField;
import beep.Typer.BeepType;
import beep.Typer.FnScheme;
import beep.Typer.GenericParamInfo;
import beep.Typer.ParamScheme;
import beep.Typer.TypeDeclScheme;
import beep.Typer.TypedProgram;

/**
 * Deterministic error kinds produced by the standalone Beep monomorphization pass.
 */
enum MonoErrorKind {
	MEUnresolvedGeneric;
	MEArityMismatch;
	MEInfiniteRecursion;
	MEDepthExceeded;
	MECycleDetected;
}

/**
 * Structured diagnostic emitted when monomorphization cannot complete.
 */
typedef MonoError = {
	kind:MonoErrorKind,
	message:String,
	symbol:String,
	span:Span
}

/**
 * Distinguishes function vs. type generic instantiation requests.
 */
enum MonoRequestKind {
	MRFunction;
	MRType;
}

/**
 * Seed or discovered generic instantiation request keyed by module, name, and concrete type arguments.
 */
typedef MonoRequest = {
	kind:MonoRequestKind,
	moduleName:String,
	name:String,
	typeArgs:Array<BeepType>,
	span:Span
}

/**
 * Concrete instantiated generic function entry keyed by canonical mangled signature (`fn$SynSig`).
 */
typedef MonoFnInstance = {
	mangledName:String,
	moduleName:String,
	fnName:String,
	typeArgs:Array<BeepType>,
	params:Array<ParamScheme>,
	retType:BeepType,
	isFlow:Bool,
	span:Span
}

/**
 * Concrete instantiated generic type entry keyed by canonical mangled signature (`type$SynSig`).
 */
typedef MonoTypeInstance = {
	mangledName:String,
	moduleName:String,
	typeName:String,
	typeArgs:Array<BeepType>,
	fields:Array<BeepRecordField>,
	variants:Array<BeepEnumVariant>,
	aliasTarget:Null<BeepType>,
	isRecord:Bool,
	isEnum:Bool,
	isAlias:Bool,
	span:Span
}

/**
 * Output of the monomorphization pass containing deduplicated concrete function and type instances.
 */
typedef MonoProgram = {
	fns:HashMap<String, MonoFnInstance>,
	fnOrder:Array<String>,
	types:HashMap<String, MonoTypeInstance>,
	typeOrder:Array<String>,
	dedupCount:Int
}

typedef MonoWorkItem = {
	req:MonoRequest,
	depth:Int,
	chain:Array<String>
}

/**
 * Standalone Beep monomorphization pass (RM-17a):
 * - Collects generic function and type instantiation requests from a `TypedProgram` or explicit seeds.
 * - Deduplicates instances by canonical structural type signature (`fn$SynSig` / `type$SynSig`).
 * - Performs worklist-driven transitive closure instantiation across nested records, enums, aliases,
 *   and function signatures.
 * - Guards against infinite polymorphic recursion and excessive expansion depth via explicit
 *   `std.Result` error values (zero exceptions).
 */
class TyperMono {
	public static inline var DEFAULT_MAX_DEPTH:Int = 32;
	public static inline var DEFAULT_MAX_INSTANCES:Int = 4096;

	static function makeErr(kind:MonoErrorKind, symbol:String, message:String, span:Span):MonoError {
		return {
			kind: kind,
			symbol: symbol,
			message: message,
			span: span
		};
	}

	static function sanitizePart(raw:String):String {
		var out = "";
		var i = 0;
		while (i < raw.length) {
			var ch = raw.charAt(i);
			var ok = (ch >= "a" && ch <= "z")
				|| (ch >= "A" && ch <= "Z")
				|| (ch >= "0" && ch <= "9")
				|| ch == "_";
			if (ok) {
				out = out + ch;
			} else if (ch == ".") {
				out = out + "_";
			} else if (ch == "<" || ch == "(" || ch == "{") {
				out = out + "$";
			} else if (ch == ">" || ch == ")" || ch == "}") {
				out = out + "_";
			} else if (ch == "," || ch == "|" || ch == ":") {
				out = out + "_";
			} else {
				out = out + "_";
			}
			i = i + 1;
		}
		return out;
	}

	/**
	 * Produces a deterministic canonical structural signature string for `ty`.
	 * Identical structural types always yield the same signature string.
	 */
	public static function canonicalTypeSig(ty:BeepType):String {
		return switch (ty) {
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
			case BTTypeParam(id, name): "TP" + id + "_" + sanitizePart(name);
			case BTVar(id): "V" + id;
			case BTNamed(modName, name, args):
				var base = modName != "" ? sanitizePart(modName) + "_" + sanitizePart(name) : sanitizePart(name);
				if (args.length == 0) {
					base;
				} else {
					var parts:Array<String> = [];
					var i = 0;
					while (i < args.length) {
						parts.push(canonicalTypeSig(args[i]));
						i = i + 1;
					}
					base + "$L" + parts.join("_") + "$R";
				}
			case BTFn(params, ret, isFlow):
				var parts:Array<String> = [];
				var i = 0;
				while (i < params.length) {
					parts.push(canonicalTypeSig(params[i]));
					i = i + 1;
				}
				(isFlow ? "FlowFn" : "Fn") + "$L" + parts.join("_") + "$R_" + canonicalTypeSig(ret);
			case BTTuple(items):
				var parts:Array<String> = [];
				var i = 0;
				while (i < items.length) {
					parts.push(canonicalTypeSig(items[i]));
					i = i + 1;
				}
				"Tuple$L" + parts.join("_") + "$R";
			case BTInout(inner):
				"Inout_" + canonicalTypeSig(inner);
			case BTDyn(modName, ifaceName, args):
				var base = modName != "" ? sanitizePart(modName) + "_" + sanitizePart(ifaceName) : sanitizePart(ifaceName);
				if (args.length == 0) {
					"Dyn_" + base;
				} else {
					var parts:Array<String> = [];
					var i = 0;
					while (i < args.length) {
						parts.push(canonicalTypeSig(args[i]));
						i = i + 1;
					}
					"Dyn_" + base + "$L" + parts.join("_") + "$R";
				}
			case BTRecord(fields):
				var parts:Array<String> = [];
				var i = 0;
				while (i < fields.length) {
					parts.push(sanitizePart(fields[i].name) + "_" + canonicalTypeSig(fields[i].ty));
					i = i + 1;
				}
				"Rec$L" + parts.join("_") + "$R";
			case BTUnion(members):
				var parts:Array<String> = [];
				var i = 0;
				while (i < members.length) {
					parts.push(canonicalTypeSig(members[i]));
					i = i + 1;
				}
				"Union$L" + parts.join("_") + "$R";
			case BTLitStr(s):
				"LitStr_" + sanitizePart(s);
			case BTLitInt(n):
				"LitInt_" + n;
			case BTLitBool(b):
				b ? "LitBool_true" : "LitBool_false";
		};
	}

	/**
	 * Builds the canonical mangled name for a function instantiation: `module.fn$SynSig`.
	 */
	public static function mangleFnName(moduleName:String, fnName:String, typeArgs:Array<BeepType>):String {
		var qual = moduleName != "" ? moduleName + "." + fnName : fnName;
		if (typeArgs.length == 0) {
			return qual;
		}
		var parts:Array<String> = [];
		var i = 0;
		while (i < typeArgs.length) {
			parts.push(canonicalTypeSig(typeArgs[i]));
			i = i + 1;
		}
		return qual + "$" + parts.join("_");
	}

	/**
	 * Builds the canonical mangled name for a type instantiation: `module.Type$SynSig`.
	 */
	public static function mangleTypeName(moduleName:String, typeName:String, typeArgs:Array<BeepType>):String {
		var qual = moduleName != "" ? moduleName + "." + typeName : typeName;
		if (typeArgs.length == 0) {
			return qual;
		}
		var parts:Array<String> = [];
		var i = 0;
		while (i < typeArgs.length) {
			parts.push(canonicalTypeSig(typeArgs[i]));
			i = i + 1;
		}
		return qual + "$" + parts.join("_");
	}

	static function buildSubstById(typeParams:Array<GenericParamInfo>, typeArgs:Array<BeepType>):HashMap<Int, BeepType> {
		var map = new HashMap<Int, BeepType>();
		var i = 0;
		while (i < typeParams.length && i < typeArgs.length) {
			map.set(typeParams[i].id, typeArgs[i]);
			i = i + 1;
		}
		return map;
	}

	static function buildSubstByName(typeParams:Array<GenericParamInfo>, typeArgs:Array<BeepType>):HashMap<String, BeepType> {
		var map = new HashMap<String, BeepType>();
		var i = 0;
		while (i < typeParams.length && i < typeArgs.length) {
			map.set(typeParams[i].name, typeArgs[i]);
			i = i + 1;
		}
		return map;
	}

	static function substituteTypeImpl(
		ty:BeepType,
		byId:HashMap<Int, BeepType>,
		byName:HashMap<String, BeepType>,
		depth:Int,
		maxDepth:Int,
		span:Span
	):Result<BeepType, MonoError> {
		if (depth > maxDepth) {
			return Err(makeErr(
				MEDepthExceeded,
				canonicalTypeSig(ty),
				"type substitution exceeded maximum depth " + maxDepth,
				span
			));
		}
		switch (ty) {
			case BTTypeParam(id, name):
				var hitId = byId.get(id);
				if (hitId != null) {
					return Ok(hitId);
				}
				var hitName = byName.get(name);
				if (hitName != null) {
					return Ok(hitName);
				}
				return Ok(ty);
			case BTNamed(modName, name, args):
				var nextArgs:Array<BeepType> = [];
				var i = 0;
				while (i < args.length) {
					switch (substituteTypeImpl(args[i], byId, byName, depth + 1, maxDepth, span)) {
						case Ok(st): nextArgs.push(st);
						case Err(e): return Err(e);
					}
					i = i + 1;
				}
				return Ok(BTNamed(modName, name, nextArgs));
			case BTFn(params, ret, isFlow):
				var nextParams:Array<BeepType> = [];
				var i = 0;
				while (i < params.length) {
					switch (substituteTypeImpl(params[i], byId, byName, depth + 1, maxDepth, span)) {
						case Ok(st): nextParams.push(st);
						case Err(e): return Err(e);
					}
					i = i + 1;
				}
				return switch (substituteTypeImpl(ret, byId, byName, depth + 1, maxDepth, span)) {
					case Ok(nextRet): Ok(BTFn(nextParams, nextRet, isFlow));
					case Err(e): Err(e);
				};
			case BTTuple(items):
				var nextItems:Array<BeepType> = [];
				var i = 0;
				while (i < items.length) {
					switch (substituteTypeImpl(items[i], byId, byName, depth + 1, maxDepth, span)) {
						case Ok(st): nextItems.push(st);
						case Err(e): return Err(e);
					}
					i = i + 1;
				}
				return Ok(BTTuple(nextItems));
			case BTInout(inner):
				return switch (substituteTypeImpl(inner, byId, byName, depth + 1, maxDepth, span)) {
					case Ok(ni): Ok(BTInout(ni));
					case Err(e): Err(e);
				};
			case BTDyn(modName, ifaceName, args):
				var nextArgs:Array<BeepType> = [];
				var i = 0;
				while (i < args.length) {
					switch (substituteTypeImpl(args[i], byId, byName, depth + 1, maxDepth, span)) {
						case Ok(st): nextArgs.push(st);
						case Err(e): return Err(e);
					}
					i = i + 1;
				}
				return Ok(BTDyn(modName, ifaceName, nextArgs));
			case BTRecord(fields):
				var nextFields:Array<BeepRecordField> = [];
				var i = 0;
				while (i < fields.length) {
					switch (substituteTypeImpl(fields[i].ty, byId, byName, depth + 1, maxDepth, span)) {
						case Ok(nt):
							nextFields.push({
								name: fields[i].name,
								ty: nt,
								declOrder: fields[i].declOrder
							});
						case Err(e): return Err(e);
					}
					i = i + 1;
				}
				return Ok(BTRecord(nextFields));
			case BTUnion(members):
				var nextMembers:Array<BeepType> = [];
				var i = 0;
				while (i < members.length) {
					switch (substituteTypeImpl(members[i], byId, byName, depth + 1, maxDepth, span)) {
						case Ok(nt): nextMembers.push(nt);
						case Err(e): return Err(e);
					}
					i = i + 1;
				}
				return Ok(BTUnion(nextMembers));
			default:
				return Ok(ty);
		}
	}

	/**
	 * Substitutes generic type parameters in `ty` according to `typeParams -> typeArgs`.
	 */
	public static function substituteType(
		ty:BeepType,
		typeParams:Array<GenericParamInfo>,
		typeArgs:Array<BeepType>,
		span:Span,
		maxDepth:Int = DEFAULT_MAX_DEPTH
	):Result<BeepType, MonoError> {
		var byId = buildSubstById(typeParams, typeArgs);
		var byName = buildSubstByName(typeParams, typeArgs);
		return substituteTypeImpl(ty, byId, byName, 0, maxDepth, span);
	}

	static function hasFreeTypeParam(ty:BeepType):Bool {
		return switch (ty) {
			case BTTypeParam(_, _) | BTVar(_):
				true;
			case BTNamed(_, _, args) | BTDyn(_, _, args):
				var i = 0;
				while (i < args.length) {
					if (hasFreeTypeParam(args[i])) return true;
					i = i + 1;
				}
				false;
			case BTFn(params, ret, _):
				var i = 0;
				while (i < params.length) {
					if (hasFreeTypeParam(params[i])) return true;
					i = i + 1;
				}
				hasFreeTypeParam(ret);
			case BTTuple(items) | BTUnion(items):
				var i = 0;
				while (i < items.length) {
					if (hasFreeTypeParam(items[i])) return true;
					i = i + 1;
				}
				false;
			case BTInout(inner):
				hasFreeTypeParam(inner);
			case BTRecord(fields):
				var i = 0;
				while (i < fields.length) {
					if (hasFreeTypeParam(fields[i].ty)) return true;
					i = i + 1;
				}
				false;
			default:
				false;
		};
	}

	static function typeArgsContainFreeParam(args:Array<BeepType>):Bool {
		var i = 0;
		while (i < args.length) {
			if (hasFreeTypeParam(args[i])) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function collectNestedTypeRequests(
		ty:BeepType,
		program:TypedProgram,
		span:Span,
		out:Array<MonoRequest>
	):Void {
		switch (ty) {
			case BTNamed(modName, name, args):
				if (args.length > 0 && !typeArgsContainFreeParam(args)) {
					var mod = program.modules.get(modName);
					if (mod != null) {
						var scheme = mod.typeSchemes.get(name);
						if (scheme != null && scheme.typeParams.length > 0) {
							out.push({
								kind: MRType,
								moduleName: modName,
								name: name,
								typeArgs: args,
								span: span
							});
						}
					}
				}
				var i = 0;
				while (i < args.length) {
					collectNestedTypeRequests(args[i], program, span, out);
					i = i + 1;
				}
			case BTFn(params, ret, _):
				var i = 0;
				while (i < params.length) {
					collectNestedTypeRequests(params[i], program, span, out);
					i = i + 1;
				}
				collectNestedTypeRequests(ret, program, span, out);
			case BTTuple(items) | BTUnion(items):
				var i = 0;
				while (i < items.length) {
					collectNestedTypeRequests(items[i], program, span, out);
					i = i + 1;
				}
			case BTInout(inner):
				collectNestedTypeRequests(inner, program, span, out);
			case BTDyn(_, _, args):
				var i = 0;
				while (i < args.length) {
					collectNestedTypeRequests(args[i], program, span, out);
					i = i + 1;
				}
			case BTRecord(fields):
				var i = 0;
				while (i < fields.length) {
					collectNestedTypeRequests(fields[i].ty, program, span, out);
					i = i + 1;
				}
			default:
		}
	}

	static function cloneChainWith(chain:Array<String>, item:String):Array<String> {
		var out:Array<String> = [];
		var i = 0;
		while (i < chain.length) {
			out.push(chain[i]);
			i = i + 1;
		}
		out.push(item);
		return out;
	}

	static function lookupFnScheme(program:TypedProgram, modName:String, fnName:String):Null<FnScheme> {
		var mod = program.modules.get(modName);
		if (mod == null) {
			return null;
		}
		return mod.fnSchemes.get(fnName);
	}

	static function lookupTypeScheme(program:TypedProgram, modName:String, typeName:String):Null<TypeDeclScheme> {
		var mod = program.modules.get(modName);
		if (mod == null) {
			return null;
		}
		return mod.typeSchemes.get(typeName);
	}

	static function isGrowingPolymorphicChain(chain:Array<String>, baseKey:String):Int {
		var count = 0;
		var prefix = baseKey + "$";
		var i = 0;
		while (i < chain.length) {
			if (chain[i].substr(0, prefix.length) == prefix) {
				count = count + 1;
			}
			i = i + 1;
		}
		return count;
	}

	/**
	 * Collects concrete generic type instantiation requests directly from typed function
	 * signatures, local variable types, and non-generic type declarations inside `program`.
	 */
	public static function collectFromTypedProgram(program:TypedProgram):Array<MonoRequest> {
		var reqs:Array<MonoRequest> = [];
		var mi = 0;
		while (mi < program.moduleOrder.length) {
			var modName = program.moduleOrder[mi];
			var mod = program.modules.get(modName);
			if (mod != null) {
				var fi = 0;
				while (fi < mod.fnOrder.length) {
					var fnName = mod.fnOrder[fi];
					var fn = mod.fns.get(fnName);
					if (fn != null && fn.scheme.typeParams.length == 0) {
						var pi = 0;
						while (pi < fn.scheme.params.length) {
							collectNestedTypeRequests(fn.scheme.params[pi].ty, program, fn.span, reqs);
							pi = pi + 1;
						}
						collectNestedTypeRequests(fn.inferredRet, program, fn.span, reqs);
						var vi = 0;
						while (vi < fn.vars.length) {
							collectNestedTypeRequests(fn.vars[vi].ty, program, fn.vars[vi].span, reqs);
							vi = vi + 1;
						}
					}
					fi = fi + 1;
				}
				var ti = 0;
				while (ti < mod.typeOrder.length) {
					var tName = mod.typeOrder[ti];
					var ts = mod.typeSchemes.get(tName);
					if (ts != null && ts.typeParams.length == 0) {
						var rfi = 0;
						while (rfi < ts.fields.length) {
							collectNestedTypeRequests(ts.fields[rfi].ty, program, ts.span, reqs);
							rfi = rfi + 1;
						}
						if (ts.aliasTarget != null) {
							collectNestedTypeRequests(ts.aliasTarget, program, ts.span, reqs);
						}
					}
					ti = ti + 1;
				}
			}
			mi = mi + 1;
		}
		return reqs;
	}

	/**
	 * Monomorphizes all reachable generic functions and types starting from `seeds`.
	 * Deduplicates instances by canonical signature (`fn$SynSig` / `type$SynSig`) and
	 * enforces explicit depth and polymorphic-recursion guards.
	 */
	public static function monomorphize(
		program:TypedProgram,
		seeds:Array<MonoRequest>,
		maxDepth:Int = DEFAULT_MAX_DEPTH,
		maxInstances:Int = DEFAULT_MAX_INSTANCES
	):Result<MonoProgram, Array<MonoError>> {
		var out:MonoProgram = {
			fns: new HashMap<String, MonoFnInstance>(),
			fnOrder: [],
			types: new HashMap<String, MonoTypeInstance>(),
			typeOrder: [],
			dedupCount: 0
		};
		var errors:Array<MonoError> = [];
		var worklist:Array<MonoWorkItem> = [];

		var si = 0;
		while (si < seeds.length) {
			worklist.push({
				req: seeds[si],
				depth: 0,
				chain: []
			});
			si = si + 1;
		}

		while (worklist.length > 0) {
			var item:Null<MonoWorkItem> = worklist.shift();
			if (item == null) {
				break;
			}
			var req = item.req;
			if (item.depth > maxDepth) {
				errors.push(makeErr(
					MEDepthExceeded,
					req.moduleName + "." + req.name,
					"monomorphization exceeded maximum depth " + maxDepth + " for '" + req.moduleName + "." + req.name + "'",
					req.span
				));
				continue;
			}
			if (out.fnOrder.length + out.typeOrder.length >= maxInstances) {
				errors.push(makeErr(
					MEDepthExceeded,
					req.moduleName + "." + req.name,
					"monomorphization exceeded maximum instance limit " + maxInstances,
					req.span
				));
				break;
			}

			switch (req.kind) {
				case MRFunction:
					var mangled = mangleFnName(req.moduleName, req.name, req.typeArgs);
					if (out.fns.exists(mangled)) {
						out.dedupCount = out.dedupCount + 1;
						continue;
					}
					var fnScheme = lookupFnScheme(program, req.moduleName, req.name);
					if (fnScheme == null) {
						errors.push(makeErr(
							MEUnresolvedGeneric,
							mangled,
							"unresolved generic function '" + req.moduleName + "." + req.name + "'",
							req.span
						));
						continue;
					}
					if (fnScheme.typeParams.length != req.typeArgs.length) {
						errors.push(makeErr(
							MEArityMismatch,
							mangled,
							"generic function '" + req.name + "' expects " + fnScheme.typeParams.length + " type arguments, got " + req.typeArgs.length,
							req.span
						));
						continue;
					}
					var baseKey = req.moduleName + "." + req.name;
					if (isGrowingPolymorphicChain(item.chain, baseKey) >= maxDepth) {
						errors.push(makeErr(
							MEInfiniteRecursion,
							mangled,
							"infinite polymorphic recursion detected while instantiating function '" + baseKey + "'",
							req.span
						));
						continue;
					}

					var byId = buildSubstById(fnScheme.typeParams, req.typeArgs);
					var byName = buildSubstByName(fnScheme.typeParams, req.typeArgs);
					var subParams:Array<ParamScheme> = [];
					var failed = false;
					var pi = 0;
					while (pi < fnScheme.params.length) {
						var p = fnScheme.params[pi];
						switch (substituteTypeImpl(p.ty, byId, byName, 0, maxDepth, p.span)) {
							case Ok(pt):
								subParams.push({
									name: p.name,
									ty: pt,
									isInout: p.isInout,
									isMut: p.isMut,
									span: p.span
								});
							case Err(e):
								errors.push(e);
								failed = true;
								break;
						}
						pi = pi + 1;
					}
					if (failed) {
						continue;
					}
					var subRet:BeepType = BTUnit;
					switch (substituteTypeImpl(fnScheme.retType, byId, byName, 0, maxDepth, fnScheme.span)) {
						case Ok(rt): subRet = rt;
						case Err(e):
							errors.push(e);
							continue;
					}

					out.fns.set(mangled, {
						mangledName: mangled,
						moduleName: req.moduleName,
						fnName: req.name,
						typeArgs: req.typeArgs,
						params: subParams,
						retType: subRet,
						isFlow: fnScheme.isFlow,
						span: req.span
					});
					out.fnOrder.push(mangled);

					var nextChain = cloneChainWith(item.chain, mangled);
					var nested:Array<MonoRequest> = [];
					var spIdx = 0;
					while (spIdx < subParams.length) {
						collectNestedTypeRequests(subParams[spIdx].ty, program, subParams[spIdx].span, nested);
						spIdx = spIdx + 1;
					}
					collectNestedTypeRequests(subRet, program, req.span, nested);
					var ni = 0;
					while (ni < nested.length) {
						worklist.push({
							req: nested[ni],
							depth: item.depth + 1,
							chain: nextChain
						});
						ni = ni + 1;
					}

				case MRType:
					var mangled = mangleTypeName(req.moduleName, req.name, req.typeArgs);
					if (out.types.exists(mangled)) {
						out.dedupCount = out.dedupCount + 1;
						continue;
					}
					var tScheme = lookupTypeScheme(program, req.moduleName, req.name);
					if (tScheme == null) {
						errors.push(makeErr(
							MEUnresolvedGeneric,
							mangled,
							"unresolved generic type '" + req.moduleName + "." + req.name + "'",
							req.span
						));
						continue;
					}
					if (tScheme.typeParams.length != req.typeArgs.length) {
						errors.push(makeErr(
							MEArityMismatch,
							mangled,
							"generic type '" + req.name + "' expects " + tScheme.typeParams.length + " type arguments, got " + req.typeArgs.length,
							req.span
						));
						continue;
					}
					var baseKey = req.moduleName + "." + req.name;
					if (item.chain.indexOf(mangled) >= 0) {
						// Direct/mutual cycle with the exact same canonical signature ties cleanly.
						out.dedupCount = out.dedupCount + 1;
						continue;
					}
					if (isGrowingPolymorphicChain(item.chain, baseKey) >= maxDepth) {
						errors.push(makeErr(
							MEInfiniteRecursion,
							mangled,
							"infinite polymorphic recursion detected while instantiating type '" + baseKey + "'",
							req.span
						));
						continue;
					}

					var byId = buildSubstById(tScheme.typeParams, req.typeArgs);
					var byName = buildSubstByName(tScheme.typeParams, req.typeArgs);
					var subFields:Array<BeepRecordField> = [];
					var failed = false;
					var fi = 0;
					while (fi < tScheme.fields.length) {
						var f = tScheme.fields[fi];
						switch (substituteTypeImpl(f.ty, byId, byName, 0, maxDepth, tScheme.span)) {
							case Ok(ft):
								subFields.push({
									name: f.name,
									ty: ft,
									declOrder: f.declOrder
								});
							case Err(e):
								errors.push(e);
								failed = true;
								break;
						}
						fi = fi + 1;
					}
					if (failed) {
						continue;
					}

					var subVariants:Array<BeepEnumVariant> = [];
					var vi = 0;
					while (vi < tScheme.variants.length) {
						var v = tScheme.variants[vi];
						var nextPayload:BeepVariantPayload = BVPUnit;
						switch (v.payload) {
							case BVPUnit:
								nextPayload = BVPUnit;
							case BVPTuple(items):
								var nextItems:Array<BeepType> = [];
								var ii = 0;
								while (ii < items.length) {
									switch (substituteTypeImpl(items[ii], byId, byName, 0, maxDepth, v.span)) {
										case Ok(nt): nextItems.push(nt);
										case Err(e):
											errors.push(e);
											failed = true;
											break;
									}
									ii = ii + 1;
								}
								nextPayload = BVPTuple(nextItems);
							case BVPNamed(vFields):
								var nextVFields:Array<BeepRecordField> = [];
								var vfi = 0;
								while (vfi < vFields.length) {
									switch (substituteTypeImpl(vFields[vfi].ty, byId, byName, 0, maxDepth, v.span)) {
										case Ok(nt):
											nextVFields.push({
												name: vFields[vfi].name,
												ty: nt,
												declOrder: vFields[vfi].declOrder
											});
										case Err(e):
											errors.push(e);
											failed = true;
											break;
									}
									vfi = vfi + 1;
								}
								nextPayload = BVPNamed(nextVFields);
						}
						if (failed) {
							break;
						}
						subVariants.push({
							name: v.name,
							payload: nextPayload,
							declOrder: v.declOrder,
							span: v.span
						});
						vi = vi + 1;
					}
					if (failed) {
						continue;
					}

					var subAlias:Null<BeepType> = null;
					if (tScheme.aliasTarget != null) {
						switch (substituteTypeImpl(tScheme.aliasTarget, byId, byName, 0, maxDepth, tScheme.span)) {
							case Ok(at): subAlias = at;
							case Err(e):
								errors.push(e);
								continue;
						}
					}

					out.types.set(mangled, {
						mangledName: mangled,
						moduleName: req.moduleName,
						typeName: req.name,
						typeArgs: req.typeArgs,
						fields: subFields,
						variants: subVariants,
						aliasTarget: subAlias,
						isRecord: tScheme.isRecord,
						isEnum: tScheme.isEnum,
						isAlias: tScheme.isAlias,
						span: req.span
					});
					out.typeOrder.push(mangled);

					var nextChain = cloneChainWith(item.chain, mangled);
					var nested:Array<MonoRequest> = [];
					var sfIdx = 0;
					while (sfIdx < subFields.length) {
						collectNestedTypeRequests(subFields[sfIdx].ty, program, req.span, nested);
						sfIdx = sfIdx + 1;
					}
					var svIdx = 0;
					while (svIdx < subVariants.length) {
						switch (subVariants[svIdx].payload) {
							case BVPUnit:
							case BVPTuple(items):
								var ti = 0;
								while (ti < items.length) {
									collectNestedTypeRequests(items[ti], program, subVariants[svIdx].span, nested);
									ti = ti + 1;
								}
							case BVPNamed(vFields):
								var vfi = 0;
								while (vfi < vFields.length) {
									collectNestedTypeRequests(vFields[vfi].ty, program, subVariants[svIdx].span, nested);
									vfi = vfi + 1;
								}
						}
						svIdx = svIdx + 1;
					}
					if (subAlias != null) {
						collectNestedTypeRequests(subAlias, program, req.span, nested);
					}
					var ni = 0;
					while (ni < nested.length) {
						worklist.push({
							req: nested[ni],
							depth: item.depth + 1,
							chain: nextChain
						});
						ni = ni + 1;
					}
			}
		}

		if (errors.length > 0) {
			return Err(errors);
		}
		return Ok(out);
	}
}
