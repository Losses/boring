package beep;

import std.HashMap;
import bir.analysis.PlaceBorrow;
import bir.analysis.PlaceBorrow.PlacePath;
import bir.analysis.PlaceBorrow.PlaceRoot;
import bir.analysis.PlaceBorrow.PlaceSegment;
import beep.Ast;
import beep.TyperSymbols;
import beep.Typer;

/**
 * Root of a structured Beep place path adapted to `bir.analysis.PlaceBorrow.PlaceRoot`.
 */
enum InoutPlaceRoot {
	IPRLocal(name:String);
	IPRThis;
	IPRState;
}

/**
 * Projection segment of a structured Beep place path adapted to `bir.analysis.PlaceBorrow.PlaceSegment`.
 */
enum InoutPlaceSegment {
	IPSField(name:String);
	IPSIndex;
}

/**
 * Structured place path (e.g. `a.b[i].c`, `this.x`, `state.stats`).
 */
typedef InoutPlacePath = {
	root:InoutPlaceRoot,
	segments:Array<InoutPlaceSegment>
}

/**
 * Overlap classification between two place paths.
 */
enum InoutOverlapKind {
	IONone;
	IOPathOverlap;
	IOArrayIndexConflict;
}

/**
 * Tracked binding entry in a lexical scope for `inout` exclusivity checking.
 */
typedef InoutBinding = {
	name:String,
	isMut:Bool,
	isInout:Bool,
	isDerivedFromInout:Bool,
	isHostImmutable:Bool,
	isHostType:Bool,
	isKnownValue:Bool,
	aliasOf:Null<InoutPlacePath>,
	extraAliases:Array<InoutPlacePath>,
	span:Span
}

/**
 * Lexical scope frame holding bindings and aliases declared in that block.
 */
typedef InoutScope = {
	bindings:HashMap<String, InoutBinding>,
	names:Array<String>,
	isClosureBoundary:Bool,
	isConditionalBranch:Bool
}

/**
 * Mutable checking context for a single function declaration.
 */
typedef InoutCtx = {
	scopes:Array<InoutScope>,
	inClosureDepth:Int,
	closureOuterInoutNames:Array<String>,
	hostBindingNames:HashMap<String, Bool>,
	valueBindingNames:HashMap<String, Bool>,
	errors:Array<BeepTypeError>
}

/**
 * Pure Beep `inout` 5-rule exclusivity checker (WU-15).
 * Delegates place-path overlap semantics directly to `bir.analysis.PlaceBorrow` via a thin adapter:
 *  1. `TEInoutOverlap`: overlapping paths in the same call (`f(inout x, inout x)`,
 *     `f(inout a.b, inout a)`, `f(inout x, x)`), including transitive local aliases.
 *  2. `TEInoutEscapeCapture`: capturing an `inout` parameter (or its alias) into a closure.
 *  3. `TEInoutAcrossSuspension`: declaring `inout` on `flow fn`, or holding `inout`
 *     alive across `await`, `checkpoint`, or referencing it inside `defer`.
 *  4. `TEInoutArrayIndexConflict`: dual index borrows into the same array
 *     (`f(inout arr[i], inout arr[j])`, `f(inout arr[i], arr[j])`), including aliases.
 *  5. `TEInoutImmutableBinding`: passing immutable `let` / `record` / `@host` non-mut /
 *     island `state.*` / non-place expressions as `inout`.
 *
 * Strictly isolated from `beep.Vm` / `beep.BbcWriter` / `beep.VmExec` / `beep.TypeVm`.
 */
class TyperInout {
	static inline var MAX_ALIAS_DEPTH:Int = 16;

	static function makeErr(kind:BeepTypeErrorKind, message:String, span:Span):BeepTypeError {
		return {
			kind: kind,
			message: message,
			span: span
		};
	}

	static function newScope(isClosureBoundary:Bool, isConditionalBranch:Bool):InoutScope {
		return {
			bindings: new HashMap<String, InoutBinding>(),
			names: [],
			isClosureBoundary: isClosureBoundary,
			isConditionalBranch: isConditionalBranch
		};
	}

	static function pushScope(ctx:InoutCtx, isClosureBoundary:Bool, isConditionalBranch:Bool = false):Void {
		ctx.scopes.push(newScope(isClosureBoundary, isConditionalBranch));
	}

	static function popScope(ctx:InoutCtx):Void {
		if (ctx.scopes.length > 0) {
			ctx.scopes.pop();
		}
	}

	static function putBinding(ctx:InoutCtx, b:InoutBinding):Void {
		if (ctx.scopes.length == 0) {
			pushScope(ctx, false, false);
		}
		var top = ctx.scopes[ctx.scopes.length - 1];
		if (!top.bindings.exists(b.name)) {
			top.names.push(b.name);
		}
		top.bindings.set(b.name, b);
	}

	static function lookupBindingFrame(ctx:InoutCtx, name:String):Int {
		var i = ctx.scopes.length - 1;
		while (i >= 0) {
			if (ctx.scopes[i].bindings.exists(name)) {
				return i;
			}
			i = i - 1;
		}
		return -1;
	}

	static function isInsideConditionalSince(ctx:InoutCtx, owningFrame:Int):Bool {
		var i = owningFrame + 1;
		while (i < ctx.scopes.length) {
			if (ctx.scopes[i].isConditionalBranch) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function pathsEqual(a:InoutPlacePath, b:InoutPlacePath):Bool {
		if (!rootsEqual(a.root, b.root) || a.segments.length != b.segments.length) {
			return false;
		}
		var i = 0;
		while (i < a.segments.length) {
			switch (a.segments[i]) {
				case IPSField(fa):
					switch (b.segments[i]) {
						case IPSField(fb):
							if (fa != fb) return false;
						case IPSIndex:
							return false;
					}
				case IPSIndex:
					switch (b.segments[i]) {
						case IPSIndex:
						case IPSField(_):
							return false;
					}
			}
			i = i + 1;
		}
		return true;
	}

	static function appendUniquePath(list:Array<InoutPlacePath>, p:InoutPlacePath):Void {
		var i = 0;
		while (i < list.length) {
			if (pathsEqual(list[i], p)) {
				return;
			}
			i = i + 1;
		}
		list.push(p);
	}

	static function extractRootIdent(expr:Expr):Null<String> {
		var cur = expr;
		while (true) {
			switch (cur) {
				case EIdent(name, _):
					return name;
				case EField(obj, _, _):
					cur = obj;
				case EIndex(obj, _, _):
					cur = obj;
				default:
					return null;
			}
		}
	}

	static function mergeBindingAliasesInPlace(
		ctx:InoutCtx,
		name:String,
		newDerivedFromInout:Bool,
		newAliases:Array<InoutPlacePath>
	):Void {
		if (!newDerivedFromInout && newAliases.length == 0) {
			return;
		}
		var frameIdx = lookupBindingFrame(ctx, name);
		if (frameIdx < 0) {
			return;
		}
		var scope = ctx.scopes[frameIdx];
		var existing = scope.bindings.get(name);
		if (existing == null) {
			return;
		}
		var mergedAliases:Array<InoutPlacePath> = [];
		if (existing.aliasOf != null) {
			appendUniquePath(mergedAliases, existing.aliasOf);
		}
		var ex = 0;
		while (ex < existing.extraAliases.length) {
			appendUniquePath(mergedAliases, existing.extraAliases[ex]);
			ex = ex + 1;
		}
		var nw = 0;
		while (nw < newAliases.length) {
			appendUniquePath(mergedAliases, newAliases[nw]);
			nw = nw + 1;
		}
		var mergedPrimary:Null<InoutPlacePath> = mergedAliases.length > 0 ? mergedAliases[0] : null;
		var mergedExtras:Array<InoutPlacePath> = [];
		var m = 1;
		while (m < mergedAliases.length) {
			mergedExtras.push(mergedAliases[m]);
			m = m + 1;
		}
		ctx.scopes[frameIdx].bindings.set(name, {
			name: existing.name,
			isMut: existing.isMut,
			isInout: existing.isInout,
			isDerivedFromInout: existing.isDerivedFromInout || newDerivedFromInout,
			isHostImmutable: existing.isHostImmutable,
			isHostType: existing.isHostType,
			isKnownValue: existing.isKnownValue,
			aliasOf: mergedPrimary,
			extraAliases: mergedExtras,
			span: existing.span
		});
	}

	static function updateBindingInPlace(
		ctx:InoutCtx,
		name:String,
		newDerivedFromInout:Bool,
		newIsKnownValue:Bool,
		newAliases:Array<InoutPlacePath>
	):Void {
		var frameIdx = lookupBindingFrame(ctx, name);
		if (frameIdx < 0) {
			return;
		}
		var scope = ctx.scopes[frameIdx];
		var existing = scope.bindings.get(name);
		if (existing == null) {
			return;
		}
		var primaryAlias:Null<InoutPlacePath> = newAliases.length > 0 ? newAliases[0] : null;
		var extras:Array<InoutPlacePath> = [];
		var i = 1;
		while (i < newAliases.length) {
			appendUniquePath(extras, newAliases[i]);
			i = i + 1;
		}

		if (isInsideConditionalSince(ctx, frameIdx)) {
			// Conservative branch merge: preserve prior aliases and add branch aliases.
			var mergedAliases:Array<InoutPlacePath> = [];
			if (existing.aliasOf != null) {
				appendUniquePath(mergedAliases, existing.aliasOf);
			}
			var ex = 0;
			while (ex < existing.extraAliases.length) {
				appendUniquePath(mergedAliases, existing.extraAliases[ex]);
				ex = ex + 1;
			}
			var nw = 0;
			while (nw < newAliases.length) {
				appendUniquePath(mergedAliases, newAliases[nw]);
				nw = nw + 1;
			}
			var mergedPrimary:Null<InoutPlacePath> = mergedAliases.length > 0 ? mergedAliases[0] : null;
			var mergedExtras:Array<InoutPlacePath> = [];
			var m = 1;
			while (m < mergedAliases.length) {
				mergedExtras.push(mergedAliases[m]);
				m = m + 1;
			}
			scope.bindings.set(name, {
				name: existing.name,
				isMut: existing.isMut,
				isInout: existing.isInout,
				isDerivedFromInout: existing.isDerivedFromInout || newDerivedFromInout,
				isHostImmutable: existing.isHostImmutable,
				isHostType: existing.isHostType,
				isKnownValue: existing.isKnownValue && newIsKnownValue,
				aliasOf: mergedPrimary,
				extraAliases: mergedExtras,
				span: existing.span
			});
		} else {
			scope.bindings.set(name, {
				name: existing.name,
				isMut: existing.isMut,
				isInout: existing.isInout,
				isDerivedFromInout: newDerivedFromInout,
				isHostImmutable: existing.isHostImmutable,
				isHostType: existing.isHostType,
				isKnownValue: newIsKnownValue,
				aliasOf: primaryAlias,
				extraAliases: extras,
				span: existing.span
			});
		}
	}

	static function lookupBinding(ctx:InoutCtx, name:String):Null<InoutBinding> {
		var i = ctx.scopes.length - 1;
		while (i >= 0) {
			var found = ctx.scopes[i].bindings.get(name);
			if (found != null) {
				return found;
			}
			i = i - 1;
		}
		return null;
	}

	static function isShadowedInsideClosure(ctx:InoutCtx, name:String):Bool {
		var i = ctx.scopes.length - 1;
		while (i >= 0) {
			var scope = ctx.scopes[i];
			if (scope.bindings.exists(name)) {
				return true;
			}
			if (scope.isClosureBoundary) {
				return false;
			}
			i = i - 1;
		}
		return false;
	}

	static function hasActiveInout(ctx:InoutCtx):Bool {
		var i = ctx.scopes.length - 1;
		while (i >= 0) {
			var scope = ctx.scopes[i];
			var j = 0;
			while (j < scope.names.length) {
				var b = scope.bindings.get(scope.names[j]);
				if (b != null && (b.isInout || b.isDerivedFromInout)) {
					return true;
				}
				j = j + 1;
			}
			i = i - 1;
		}
		return false;
	}

	static function collectInoutNames(ctx:InoutCtx):Array<String> {
		var out:Array<String> = [];
		var seen = new HashMap<String, Bool>();
		var i = ctx.scopes.length - 1;
		while (i >= 0) {
			var scope = ctx.scopes[i];
			var j = 0;
			while (j < scope.names.length) {
				var nm = scope.names[j];
				if (!seen.exists(nm)) {
					seen.set(nm, true);
					var b = scope.bindings.get(nm);
					if (b != null && (b.isInout || b.isDerivedFromInout)) {
						out.push(nm);
					}
				}
				j = j + 1;
			}
			i = i - 1;
		}
		return out;
	}

	static function cloneSegments(segs:Array<InoutPlaceSegment>):Array<InoutPlaceSegment> {
		var out:Array<InoutPlaceSegment> = [];
		var i = 0;
		while (i < segs.length) {
			out.push(segs[i]);
			i = i + 1;
		}
		return out;
	}

	static function appendSegments(base:Array<InoutPlaceSegment>, extra:Array<InoutPlaceSegment>):Array<InoutPlaceSegment> {
		var out = cloneSegments(base);
		var i = 0;
		while (i < extra.length) {
			out.push(extra[i]);
			i = i + 1;
		}
		return out;
	}

	static function reverseSegments(segs:Array<InoutPlaceSegment>):Array<InoutPlaceSegment> {
		var out:Array<InoutPlaceSegment> = [];
		var i = segs.length - 1;
		while (i >= 0) {
			out.push(segs[i]);
			i = i - 1;
		}
		return out;
	}

	/**
	 * Extracts a structured `InoutPlacePath` from a Beep AST expression.
	 * Returns `null` if the expression does not denote an addressable place.
	 */
	public static function extractPlacePath(expr:Expr):Null<InoutPlacePath> {
		var segs:Array<InoutPlaceSegment> = [];
		var cur = expr;
		while (true) {
			switch (cur) {
				case EIdent(name, _):
					var root:InoutPlaceRoot = IPRLocal(name);
					if (name == "this" || name == "self") {
						root = IPRThis;
					} else if (name == "state") {
						root = IPRState;
					}
					return {
						root: root,
						segments: reverseSegments(segs)
					};
				case ESpecial(name, _):
					if (name == "self" || name == "this") {
						return {
							root: IPRThis,
							segments: reverseSegments(segs)
						};
					}
					return null;
				case EField(obj, field, _):
					if (field == "length") {
						return null;
					}
					segs.push(IPSField(field));
					cur = obj;
				case EIndex(obj, _, _):
					segs.push(IPSIndex);
					cur = obj;
				case _:
					return null;
			}
		}
	}

	/**
	 * Resolves transitive local aliases (`let p = a; let q = p.x;`) to a canonical place path.
	 */
	public static function resolveCanonicalPath(ctx:InoutCtx, path:InoutPlacePath):InoutPlacePath {
		var all = resolveCanonicalPaths(ctx, path);
		return all.length > 0 ? all[0] : path;
	}

	/**
	 * Resolves all possible canonical place paths for `path`, including conservative branch-merged
	 * aliases (`extraAliases`) created inside `if`/`match`/loop blocks.
	 */
	public static function resolveCanonicalPaths(ctx:InoutCtx, path:InoutPlacePath):Array<InoutPlacePath> {
		var out:Array<InoutPlacePath> = [];
		var work:Array<{p:InoutPlacePath, depth:Int}> = [{p: path, depth: 0}];
		while (work.length > 0) {
			var item = work.pop();
			if (item == null) {
				break;
			}
			var cur = item.p;
			var depth = item.depth;
			if (depth >= MAX_ALIAS_DEPTH) {
				appendUniquePath(out, cur);
				continue;
			}
			switch (cur.root) {
				case IPRLocal(name):
					var b = lookupBinding(ctx, name);
					var hasAlias = b != null && (b.aliasOf != null || b.extraAliases.length > 0);
					if (b != null && hasAlias) {
						if (b.aliasOf != null) {
							work.push({
								p: {
									root: b.aliasOf.root,
									segments: appendSegments(b.aliasOf.segments, cur.segments)
								},
								depth: depth + 1
							});
						}
						var ex = 0;
						while (ex < b.extraAliases.length) {
							work.push({
								p: {
									root: b.extraAliases[ex].root,
									segments: appendSegments(b.extraAliases[ex].segments, cur.segments)
								},
								depth: depth + 1
							});
							ex = ex + 1;
						}
					} else {
						appendUniquePath(out, cur);
					}
				case IPRThis | IPRState:
					appendUniquePath(out, cur);
			}
		}
		if (out.length == 0) {
			out.push(path);
		}
		return out;
	}

	static function rootsEqual(a:InoutPlaceRoot, b:InoutPlaceRoot):Bool {
		return switch (a) {
			case IPRLocal(na):
				switch (b) {
					case IPRLocal(nb): na == nb;
					case _: false;
				}
			case IPRThis:
				switch (b) {
					case IPRThis: true;
					case _: false;
				}
			case IPRState:
				switch (b) {
					case IPRState: true;
					case _: false;
				}
		};
	}

	static function toBirPlacePathPair(a:InoutPlacePath, b:InoutPlacePath):{a:PlacePath, b:PlacePath} {
		var names:Array<String> = [];
		function internRoot(r:InoutPlaceRoot):PlaceRoot {
			return switch (r) {
				case IPRThis:
					PRThis;
				case IPRState:
					PRLocal(-1, "$state");
				case IPRLocal(name):
					var idx = names.indexOf(name);
					if (idx < 0) {
						idx = names.length;
						names.push(name);
					}
					PRLocal(idx + 1, name);
			};
		}
		function mapSegs(segs:Array<InoutPlaceSegment>):Array<PlaceSegment> {
			var out:Array<PlaceSegment> = [];
			var i = 0;
			while (i < segs.length) {
				switch (segs[i]) {
					case IPSField(name):
						out.push(PSField(name));
					case IPSIndex:
						out.push(PSIndex(null));
				}
				i = i + 1;
			}
			return out;
		}
		return {
			a: {root: internRoot(a.root), segments: mapSegs(a.segments)},
			b: {root: internRoot(b.root), segments: mapSegs(b.segments)}
		};
	}

	/**
	 * Compares two canonical place paths by delegating directly to
	 * `bir.analysis.PlaceBorrow.placePathsOverlap`, distinguishing plain path overlap
	 * (`IOPathOverlap`) from simultaneous array index borrows (`IOArrayIndexConflict`).
	 */
	public static function placePathsOverlapKind(a:InoutPlacePath, b:InoutPlacePath):InoutOverlapKind {
		var pair = toBirPlacePathPair(a, b);
		if (!PlaceBorrow.placePathsOverlap(pair.a, pair.b)) {
			return IONone;
		}
		var minLen = pair.a.segments.length < pair.b.segments.length ? pair.a.segments.length : pair.b.segments.length;
		var i = 0;
		while (i < minLen) {
			switch (pair.a.segments[i]) {
				case PSField(_):
					switch (pair.b.segments[i]) {
						case PSIndex(_):
							return IOArrayIndexConflict;
						case PSField(_):
					}
				case PSIndex(_):
					return IOArrayIndexConflict;
			}
			i = i + 1;
		}
		return IOPathOverlap;
	}

	static function formatPath(p:InoutPlacePath):String {
		var out = switch (p.root) {
			case IPRLocal(name): name;
			case IPRThis: "self";
			case IPRState: "state";
		};
		var i = 0;
		while (i < p.segments.length) {
			switch (p.segments[i]) {
				case IPSField(name):
					out = out + "." + name;
				case IPSIndex:
					out = out + "[*]";
			}
			i = i + 1;
		}
		return out;
	}

	static function isDerivedFromInout(ctx:InoutCtx, expr:Expr):Bool {
		var p = extractPlacePath(expr);
		if (p == null) {
			return false;
		}
		switch (p.root) {
			case IPRLocal(name):
				var b = lookupBinding(ctx, name);
				if (b != null && (b.isInout || b.isDerivedFromInout)) {
					return true;
				}
			case _:
		}
		var canons = resolveCanonicalPaths(ctx, p);
		var i = 0;
		while (i < canons.length) {
			switch (canons[i].root) {
				case IPRLocal(cname):
					var cb = lookupBinding(ctx, cname);
					if (cb != null && (cb.isInout || cb.isDerivedFromInout)) {
						return true;
					}
				case _:
			}
			i = i + 1;
		}
		return false;
	}

	static function hasHostAttr(attrs:Array<Attr>):Bool {
		var i = 0;
		while (i < attrs.length) {
			if (attrs[i].name == "host") {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function isTypeHost(ctx:InoutCtx, ty:Null<TypeExpr>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TyNamed(path, _, _):
				if (path.length == 0) {
					false;
				} else {
					ctx.hostBindingNames.exists(path.join("."));
				}
			case TyInout(inner, _):
				isTypeHost(ctx, inner);
			case _:
				false;
		};
	}

	static function isBuiltinValueTypeName(name:String):Bool {
		return name == "Unit"
			|| name == "Bool"
			|| name == "Int"
			|| name == "Int8"
			|| name == "Int16"
			|| name == "Int32"
			|| name == "Int64"
			|| name == "UInt8"
			|| name == "UInt16"
			|| name == "UInt32"
			|| name == "UInt64"
			|| name == "Float"
			|| name == "Float32"
			|| name == "Float64"
			|| name == "Decimal"
			|| name == "String"
			|| name == "Char"
			|| name == "Bytes"
			|| name == "Array"
			|| name == "MutArray"
			|| name == "Map"
			|| name == "MutMap"
			|| name == "Set"
			|| name == "Option"
			|| name == "Result";
	}

	static function isKnownValueType(ctx:InoutCtx, ty:Null<TypeExpr>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TyUnit(_) | TyTuple(_, _) | TyRecord(_, _):
				true;
			case TyNamed(path, _, _):
				if (path.length == 0 || isTypeHost(ctx, ty)) {
					false;
				} else {
					var full = path.join(".");
					if (ctx.valueBindingNames.exists(full)) {
						true;
					} else {
						isBuiltinValueTypeName(path[path.length - 1]);
					}
				}
			case _:
				false;
		};
	}

	static function extractTypeRefPath(ctx:InoutCtx, expr:Expr):Null<String> {
		var parts:Array<String> = [];
		var cur = expr;
		while (true) {
			switch (cur) {
				case EIdent(name, _):
					if (lookupBinding(ctx, name) != null) {
						return null;
					}
					parts.push(name);
					break;
				case EField(obj, field, _):
					parts.push(field);
					cur = obj;
				case _:
					return null;
			}
		}
		var rev:Array<String> = [];
		var i = parts.length - 1;
		while (i >= 0) {
			rev.push(parts[i]);
			i = i - 1;
		}
		return rev.join(".");
	}

	static function isPlaceKnownValue(ctx:InoutCtx, expr:Expr):Bool {
		var p = extractPlacePath(expr);
		if (p == null) {
			return false;
		}
		return switch (p.root) {
			case IPRState:
				// Copying island state.* into a local var is a CoW value copy-out.
				true;
			case IPRLocal(name):
				var b = lookupBinding(ctx, name);
				b != null && b.isKnownValue && !b.isHostType && !b.isInout && !b.isDerivedFromInout;
			case IPRThis:
				false;
		};
	}

	static function isKnownValueExpr(ctx:InoutCtx, expr:Expr, declaredTy:Null<TypeExpr>):Bool {
		if (isTypeHost(ctx, declaredTy)) {
			return false;
		}
		if (isKnownValueType(ctx, declaredTy)) {
			return true;
		}
		return switch (expr) {
			case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EInterpString(_, _)
				| EChar(_, _) | EUnit(_) | ERecordInit(_, _, _) | EArray(_, _) | ETuple(_, _) | EMap(_, _):
				true;
			case EField(obj, _, _):
				var enumPath = extractTypeRefPath(ctx, obj);
				if (enumPath != null && !ctx.hostBindingNames.exists(enumPath) && ctx.valueBindingNames.exists(enumPath)) {
					true;
				} else {
					isPlaceKnownValue(ctx, expr);
				}
			case ECall(callee, _, _, _):
				switch (callee) {
					case EField(obj, _, _):
						var enumPath = extractTypeRefPath(ctx, obj);
						enumPath != null && !ctx.hostBindingNames.exists(enumPath) && ctx.valueBindingNames.exists(enumPath);
					case _:
						false;
				}
			case _:
				isPlaceKnownValue(ctx, expr);
		};
	}

	static function isExprHostType(ctx:InoutCtx, expr:Expr, declaredTy:Null<TypeExpr>):Bool {
		if (isTypeHost(ctx, declaredTy)) {
			return true;
		}
		var p = extractPlacePath(expr);
		if (p != null) {
			switch (p.root) {
				case IPRLocal(name):
					var b = lookupBinding(ctx, name);
					if (b != null && b.isHostType) {
						return true;
					}
				case _:
			}
		}
		return false;
	}

	/**
	 * Computes the alias target paths for a `let`/`var`/assignment initializer:
	 *  - Island `state.*` copy-out (`var s = state.stats`) yields `[]` (independent local CoW copy).
	 *  - `inout`-derived or `@host` reference bindings always propagate their canonical alias paths.
	 *  - Known value types (`record` literals, `Array`/`Map`/`Set`, primitives) are CoW copies (`[]`).
	 *  - Untyped/unknown bindings fall back conservatively to alias tracking.
	 */
	static function computeAliasPaths(
		ctx:InoutCtx,
		init:Expr,
		declaredTy:Null<TypeExpr>,
		derivedFromInout:Bool,
		hostType:Bool,
		knownValue:Bool
	):Array<InoutPlacePath> {
		var rawPath = extractPlacePath(init);
		if (rawPath == null) {
			return [];
		}
		switch (rawPath.root) {
			case IPRState:
				return [];
			case _:
		}
		if (derivedFromInout || hostType) {
			return resolveCanonicalPaths(ctx, rawPath);
		}
		if (knownValue) {
			return [];
		}
		return resolveCanonicalPaths(ctx, rawPath);
	}

	static function emitOverlapError(
		ctx:InoutCtx,
		pa:InoutPlacePath,
		pb:InoutPlacePath,
		span:Span
	):Void {
		var kind = placePathsOverlapKind(pa, pb);
		switch (kind) {
			case IONone:
			case IOArrayIndexConflict:
				ctx.errors.push(makeErr(
					TEInoutArrayIndexConflict,
					"cannot borrow overlapping array index paths '" + formatPath(pa) + "' and '" + formatPath(pb) + "' simultaneously with inout; use .swap(i, j)",
					span
				));
			case IOPathOverlap:
				ctx.errors.push(makeErr(
					TEInoutOverlap,
					"overlapping inout paths '" + formatPath(pa) + "' and '" + formatPath(pb) + "' in the same call violate exclusivity",
					span
				));
		}
	}

	static function checkPathSetsOverlap(
		ctx:InoutCtx,
		pathsA:Array<InoutPlacePath>,
		pathsB:Array<InoutPlacePath>,
		span:Span
	):Void {
		var i = 0;
		while (i < pathsA.length) {
			var j = 0;
			while (j < pathsB.length) {
				emitOverlapError(ctx, pathsA[i], pathsB[j], span);
				j = j + 1;
			}
			i = i + 1;
		}
	}

	static function collectNestedInoutArgs(
		ctx:InoutCtx,
		expr:Expr,
		out:Array<{paths:Array<InoutPlacePath>, span:Span}>
	):Void {
		switch (expr) {
			case ECall(nestedCallee, _, nestedArgs, _):
				collectNestedInoutArgs(ctx, nestedCallee, out);
				var i = 0;
				while (i < nestedArgs.length) {
					var nArg = nestedArgs[i];
					if (nArg.isInout) {
						var rp = extractPlacePath(nArg.value);
						if (rp != null) {
							out.push({
								paths: resolveCanonicalPaths(ctx, rp),
								span: nArg.span
							});
						}
					}
					collectNestedInoutArgs(ctx, nArg.value, out);
					i = i + 1;
				}
			case EField(obj, _, _):
				collectNestedInoutArgs(ctx, obj, out);
			case EIndex(obj, idx, _):
				collectNestedInoutArgs(ctx, obj, out);
				collectNestedInoutArgs(ctx, idx, out);
			case EUnary(_, op, _):
				collectNestedInoutArgs(ctx, op, out);
			case EBinary(_, left, right, _):
				collectNestedInoutArgs(ctx, left, out);
				collectNestedInoutArgs(ctx, right, out);
			case ETry(op, _):
				collectNestedInoutArgs(ctx, op, out);
			case EAwait(op, _):
				collectNestedInoutArgs(ctx, op, out);
			case EAs(inner, _, _):
				collectNestedInoutArgs(ctx, inner, out);
			case EInterpString(parts, _):
				var i = 0;
				while (i < parts.length) {
					switch (parts[i]) {
						case SPExpr(sub):
							collectNestedInoutArgs(ctx, sub, out);
						case SPLit(_):
					}
					i = i + 1;
				}
			case ERecordInit(_, fields, _):
				var i = 0;
				while (i < fields.length) {
					collectNestedInoutArgs(ctx, fields[i].value, out);
					i = i + 1;
				}
			case EArray(items, _):
				var i = 0;
				while (i < items.length) {
					collectNestedInoutArgs(ctx, items[i], out);
					i = i + 1;
				}
			case ETuple(items, _):
				var i = 0;
				while (i < items.length) {
					collectNestedInoutArgs(ctx, items[i], out);
					i = i + 1;
				}
			case EMap(entries, _):
				var i = 0;
				while (i < entries.length) {
					collectNestedInoutArgs(ctx, entries[i].key, out);
					collectNestedInoutArgs(ctx, entries[i].value, out);
					i = i + 1;
				}
			case EClosure(_, _, _, _, _):
				// Closures are not evaluated immediately as part of the outer call.
			case _:
		}
	}

	static function checkCallArgs(ctx:InoutCtx, callee:Expr, args:Array<NamedOrPosArg>):Void {
		var slotTopPaths:Array<Array<InoutPlacePath>> = [];
		var slotIsInout:Array<Bool> = [];
		var slotSpans:Array<Span> = [];
		var slotNestedInouts:Array<Array<{paths:Array<InoutPlacePath>, span:Span}>> = [];

		// P1-2: include method call receiver (`obj` in `obj.method(...)`) as implicit slot 0.
		switch (callee) {
			case EField(obj, _, fieldSpan):
				var rawRecv = extractPlacePath(obj);
				var nestedRecv:Array<{paths:Array<InoutPlacePath>, span:Span}> = [];
				collectNestedInoutArgs(ctx, obj, nestedRecv);
				if (rawRecv != null || nestedRecv.length > 0) {
					slotTopPaths.push(rawRecv != null ? resolveCanonicalPaths(ctx, rawRecv) : []);
					slotIsInout.push(false);
					slotSpans.push(fieldSpan);
					slotNestedInouts.push(nestedRecv);
				}
			case _:
		}

		var i = 0;
		while (i < args.length) {
			var arg = args[i];
			var rawPath = extractPlacePath(arg.value);
			var canonPaths:Array<InoutPlacePath> = rawPath != null ? resolveCanonicalPaths(ctx, rawPath) : [];
			var nested:Array<{paths:Array<InoutPlacePath>, span:Span}> = [];
			collectNestedInoutArgs(ctx, arg.value, nested);

			slotTopPaths.push(canonPaths);
			slotIsInout.push(arg.isInout);
			slotSpans.push(arg.span);
			slotNestedInouts.push(nested);

			if (arg.isInout) {
				// Rule 5: immutable binding / record / @host non-mut / state.* / non-place check.
				if (rawPath == null) {
					ctx.errors.push(makeErr(
						TEInoutImmutableBinding,
						"cannot pass non-place expression as inout argument",
						arg.span
					));
				} else {
					switch (rawPath.root) {
						case IPRState:
							ctx.errors.push(makeErr(
								TEInoutImmutableBinding,
								"cannot bind inout directly to island state field '" + formatPath(rawPath) + "'; copy into a local var first",
								arg.span
							));
						case IPRThis:
							var selfB = lookupBinding(ctx, "self");
							if (selfB == null || (!selfB.isMut && !selfB.isInout)) {
								ctx.errors.push(makeErr(
									TEInoutImmutableBinding,
									"cannot pass immutable 'self' binding '" + formatPath(rawPath) + "' as inout argument",
									arg.span
								));
							}
						case IPRLocal(name):
							var direct = lookupBinding(ctx, name);
							if (direct == null) {
								ctx.errors.push(makeErr(
									TEInoutImmutableBinding,
									"cannot pass unknown or immutable binding '" + name + "' as inout argument",
									arg.span
								));
							} else if (direct.isHostImmutable) {
								ctx.errors.push(makeErr(
									TEInoutImmutableBinding,
									"cannot pass non-mut @host binding '" + name + "' as inout argument",
									arg.span
								));
							} else if (!direct.isMut && !direct.isInout) {
								ctx.errors.push(makeErr(
									TEInoutImmutableBinding,
									"cannot pass immutable binding '" + name + "' as inout argument",
									arg.span
								));
							}
					}
				}
			}
			i = i + 1;
		}

		// Rules 1 & 4: pairwise overlap and array index conflict detection across slots,
		// including method receiver (slot 0) and nested `inout` call arguments (P2-2).
		var total = slotTopPaths.length;
		var a = 0;
		while (a < total) {
			var b = a + 1;
			while (b < total) {
				var paList = slotTopPaths[a];
				var pbList = slotTopPaths[b];
				var naList = slotNestedInouts[a];
				var nbList = slotNestedInouts[b];

				// Top-level vs top-level
				if (paList.length > 0 && pbList.length > 0 && (slotIsInout[a] || slotIsInout[b])) {
					checkPathSetsOverlap(ctx, paList, pbList, slotSpans[b]);
				}
				// Top-level A vs nested inout in B
				if (paList.length > 0 && nbList.length > 0) {
					var nb = 0;
					while (nb < nbList.length) {
						checkPathSetsOverlap(ctx, paList, nbList[nb].paths, nbList[nb].span);
						nb = nb + 1;
					}
				}
				// Nested inout in A vs top-level B
				if (naList.length > 0 && pbList.length > 0) {
					var na = 0;
					while (na < naList.length) {
						checkPathSetsOverlap(ctx, naList[na].paths, pbList, slotSpans[b]);
						na = na + 1;
					}
				}
				// Nested inout in A vs nested inout in B
				if (naList.length > 0 && nbList.length > 0) {
					var na2 = 0;
					while (na2 < naList.length) {
						var nb2 = 0;
						while (nb2 < nbList.length) {
							checkPathSetsOverlap(ctx, naList[na2].paths, nbList[nb2].paths, nbList[nb2].span);
							nb2 = nb2 + 1;
						}
						na2 = na2 + 1;
					}
				}
				b = b + 1;
			}
			a = a + 1;
		}
	}

	static function checkIdentCapture(ctx:InoutCtx, name:String, span:Span):Void {
		if (ctx.inClosureDepth <= 0) {
			return;
		}
		if (isShadowedInsideClosure(ctx, name)) {
			return;
		}
		var i = 0;
		while (i < ctx.closureOuterInoutNames.length) {
			if (ctx.closureOuterInoutNames[i] == name) {
				ctx.errors.push(makeErr(
					TEInoutEscapeCapture,
					"cannot capture inout binding '" + name + "' inside closure",
					span
				));
				return;
			}
			i = i + 1;
		}
	}

	static function cloneShadowMap(src:Null<Array<String>>, extraNames:Array<String>):Array<String> {
		var out = src != null ? src.copy() : [];
		var i = 0;
		while (i < extraNames.length) {
			if (out.indexOf(extraNames[i]) < 0) {
				out.push(extraNames[i]);
			}
			i = i + 1;
		}
		return out;
	}

	static function collectPatternNames(pat:Pattern, out:Array<String>):Void {
		switch (pat) {
			case PWildcard(_) | PLit(_, _):
			case PIdent(name, _):
				out.push(name);
			case PTuple(items, _):
				var i = 0;
				while (i < items.length) {
					collectPatternNames(items[i], out);
					i = i + 1;
				}
			case PVariant(_, args, named, _):
				var i = 0;
				while (i < args.length) {
					collectPatternNames(args[i], out);
					i = i + 1;
				}
				var j = 0;
				while (j < named.length) {
					var nf = named[j];
					if (nf.pat != null) {
						collectPatternNames(nf.pat, out);
					} else {
						out.push(nf.name);
					}
					j = j + 1;
				}
			case PRecord(_, fields, _, _):
				var i = 0;
				while (i < fields.length) {
					var rf = fields[i];
					if (rf.pat != null) {
						collectPatternNames(rf.pat, out);
					} else {
						out.push(rf.name);
					}
					i = i + 1;
				}
			case POr(left, right, _):
				collectPatternNames(left, out);
				collectPatternNames(right, out);
		}
	}

	static function exprMentionsInout(ctx:InoutCtx, expr:Expr, shadowed:Null<Array<String>> = null):Null<{name:String, span:Span}> {
		switch (expr) {
			case EIdent(name, span):
				if (shadowed != null && shadowed.indexOf(name) >= 0) {
					return null;
				}
				var b = lookupBinding(ctx, name);
				if (b != null && (b.isInout || b.isDerivedFromInout)) {
					return {name: name, span: span};
				}
				return null;
			case EInterpString(parts, _):
				var i = 0;
				while (i < parts.length) {
					switch (parts[i]) {
						case SPExpr(sub):
							var rs = exprMentionsInout(ctx, sub, shadowed);
							if (rs != null) return rs;
						case SPLit(_):
					}
					i = i + 1;
				}
				return null;
			case EField(obj, _, _):
				return exprMentionsInout(ctx, obj, shadowed);
			case EIndex(obj, idx, _):
				var r1 = exprMentionsInout(ctx, obj, shadowed);
				if (r1 != null) return r1;
				return exprMentionsInout(ctx, idx, shadowed);
			case ECall(callee, _, args, _):
				var rc = exprMentionsInout(ctx, callee, shadowed);
				if (rc != null) return rc;
				var i = 0;
				while (i < args.length) {
					var ra = exprMentionsInout(ctx, args[i].value, shadowed);
					if (ra != null) return ra;
					i = i + 1;
				}
				return null;
			case EUnary(_, operand, _):
				return exprMentionsInout(ctx, operand, shadowed);
			case EBinary(_, left, right, _):
				var rl = exprMentionsInout(ctx, left, shadowed);
				if (rl != null) return rl;
				return exprMentionsInout(ctx, right, shadowed);
			case ETry(operand, _):
				return exprMentionsInout(ctx, operand, shadowed);
			case EAwait(operand, _):
				return exprMentionsInout(ctx, operand, shadowed);
			case EAs(inner, _, _):
				return exprMentionsInout(ctx, inner, shadowed);
			case EBlock(stmts, tail, _):
				var i = 0;
				while (i < stmts.length) {
					var rs = stmtMentionsInout(ctx, stmts[i], shadowed);
					if (rs != null) return rs;
					i = i + 1;
				}
				return tail != null ? exprMentionsInout(ctx, tail, shadowed) : null;
			case EIf(cond, thenBranch, elseBranch, _):
				var rcond = exprMentionsInout(ctx, cond, shadowed);
				if (rcond != null) return rcond;
				var i = 0;
				while (i < thenBranch.length) {
					var rt = stmtMentionsInout(ctx, thenBranch[i], shadowed);
					if (rt != null) return rt;
					i = i + 1;
				}
				return elseBranch != null ? exprMentionsInout(ctx, elseBranch, shadowed) : null;
			case EMatch(scrutinee, arms, _):
				var rscr = exprMentionsInout(ctx, scrutinee, shadowed);
				if (rscr != null) return rscr;
				var i = 0;
				while (i < arms.length) {
					var pNames:Array<String> = [];
					collectPatternNames(arms[i].pattern, pNames);
					var armShadow = pNames.length > 0 ? cloneShadowMap(shadowed, pNames) : shadowed;
					if (arms[i].guard != null) {
						var rg = exprMentionsInout(ctx, arms[i].guard, armShadow);
						if (rg != null) return rg;
					}
					var rb = exprMentionsInout(ctx, arms[i].body, armShadow);
					if (rb != null) return rb;
					i = i + 1;
				}
				return null;
			case ERace(arms, _):
				var i = 0;
				while (i < arms.length) {
					if (arms[i].awaitExpr != null) {
						var ra = exprMentionsInout(ctx, arms[i].awaitExpr, shadowed);
						if (ra != null) return ra;
					}
					var pNames:Array<String> = [];
					collectPatternNames(arms[i].pattern, pNames);
					var armShadow = pNames.length > 0 ? cloneShadowMap(shadowed, pNames) : shadowed;
					if (arms[i].guard != null) {
						var rg = exprMentionsInout(ctx, arms[i].guard, armShadow);
						if (rg != null) return rg;
					}
					var rb = exprMentionsInout(ctx, arms[i].body, armShadow);
					if (rb != null) return rb;
					i = i + 1;
				}
				return null;
			case EClosure(params, _, _, body, _):
				var pNames:Array<String> = [];
				var pIdx = 0;
				while (pIdx < params.length) {
					pNames.push(params[pIdx].name);
					pIdx = pIdx + 1;
				}
				var clShadow = pNames.length > 0 ? cloneShadowMap(shadowed, pNames) : shadowed;
				return switch (body) {
					case FExpr(ex):
						exprMentionsInout(ctx, ex, clShadow);
					case FBlock(stmts):
						var i = 0;
						while (i < stmts.length) {
							var rs = stmtMentionsInout(ctx, stmts[i], clShadow);
							if (rs != null) return rs;
							i = i + 1;
						}
						null;
				};
			case ERecordInit(_, fields, _):
				var i = 0;
				while (i < fields.length) {
					var rf = exprMentionsInout(ctx, fields[i].value, shadowed);
					if (rf != null) return rf;
					i = i + 1;
				}
				return null;
			case EArray(items, _):
				var i = 0;
				while (i < items.length) {
					var ri = exprMentionsInout(ctx, items[i], shadowed);
					if (ri != null) return ri;
					i = i + 1;
				}
				return null;
			case ETuple(items, _):
				var i = 0;
				while (i < items.length) {
					var ri = exprMentionsInout(ctx, items[i], shadowed);
					if (ri != null) return ri;
					i = i + 1;
				}
				return null;
			case EMap(entries, _):
				var i = 0;
				while (i < entries.length) {
					var rk = exprMentionsInout(ctx, entries[i].key, shadowed);
					if (rk != null) return rk;
					var rv = exprMentionsInout(ctx, entries[i].value, shadowed);
					if (rv != null) return rv;
					i = i + 1;
				}
				return null;
			case EFlowBlock(_, _, body, _):
				var i = 0;
				while (i < body.length) {
					var rb = stmtMentionsInout(ctx, body[i], shadowed);
					if (rb != null) return rb;
					i = i + 1;
				}
				return null;
			case ESpawn(target, _):
				return exprMentionsInout(ctx, target, shadowed);
			case EJoin(handle, _):
				return exprMentionsInout(ctx, handle, shadowed);
			case EReturn(val, _):
				return val != null ? exprMentionsInout(ctx, val, shadowed) : null;
			case EBreak(val, _):
				return val != null ? exprMentionsInout(ctx, val, shadowed) : null;
			case _:
				return null;
		}
	}

	static function stmtMentionsInout(ctx:InoutCtx, stmt:Stmt, shadowed:Null<Array<String>> = null):Null<{name:String, span:Span}> {
		return switch (stmt) {
			case SLet(_, _, init, elseBlock, _):
				var ri = exprMentionsInout(ctx, init, shadowed);
				if (ri != null) return ri;
				if (elseBlock != null) {
					var i = 0;
					while (i < elseBlock.length) {
						var re = stmtMentionsInout(ctx, elseBlock[i], shadowed);
						if (re != null) return re;
						i = i + 1;
					}
				}
				null;
			case SVar(_, _, init, _):
				exprMentionsInout(ctx, init, shadowed);
			case SAssign(target, _, value, _):
				var rt = exprMentionsInout(ctx, target, shadowed);
				if (rt != null) return rt;
				exprMentionsInout(ctx, value, shadowed);
			case SExpr(expr, _):
				exprMentionsInout(ctx, expr, shadowed);
			case SReturn(value, _):
				value != null ? exprMentionsInout(ctx, value, shadowed) : null;
			case SBreak(value, _):
				value != null ? exprMentionsInout(ctx, value, shadowed) : null;
			case SDefer(inner, _):
				stmtMentionsInout(ctx, inner, shadowed);
			case SFor(_, iter, body, _):
				var ri = exprMentionsInout(ctx, iter, shadowed);
				if (ri != null) return ri;
				var i = 0;
				while (i < body.length) {
					var rb = stmtMentionsInout(ctx, body[i], shadowed);
					if (rb != null) return rb;
					i = i + 1;
				}
				null;
			case SWhile(cond, body, _):
				var rc = exprMentionsInout(ctx, cond, shadowed);
				if (rc != null) return rc;
				var i = 0;
				while (i < body.length) {
					var rb = stmtMentionsInout(ctx, body[i], shadowed);
					if (rb != null) return rb;
					i = i + 1;
				}
				null;
			case SLoop(body, _):
				var i = 0;
				while (i < body.length) {
					var rb = stmtMentionsInout(ctx, body[i], shadowed);
					if (rb != null) return rb;
					i = i + 1;
				}
				null;
			case SCheckpoint(label, _):
				exprMentionsInout(ctx, label, shadowed);
			case SEmit(port, value, _):
				var rp = exprMentionsInout(ctx, port, shadowed);
				if (rp != null) return rp;
				exprMentionsInout(ctx, value, shadowed);
			case SContinue(_):
				null;
		};
	}

	static function bindPatternNames(
		ctx:InoutCtx,
		pat:Pattern,
		isMut:Bool,
		isDerived:Bool = false,
		isHostTy:Bool = false,
		isKnownVal:Bool = false,
		primaryAlias:Null<InoutPlacePath> = null,
		extraAliases:Null<Array<InoutPlacePath>> = null
	):Void {
		var extrasCopy:Array<InoutPlacePath> = extraAliases != null ? extraAliases.copy() : [];
		switch (pat) {
			case PWildcard(_) | PLit(_, _):
			case PIdent(name, span):
				putBinding(ctx, {
					name: name,
					isMut: isMut,
					isInout: false,
					isDerivedFromInout: isDerived,
					isHostImmutable: false,
					isHostType: isHostTy,
					isKnownValue: isKnownVal,
					aliasOf: primaryAlias,
					extraAliases: extrasCopy,
					span: span
				});
			case PTuple(items, _):
				var i = 0;
				while (i < items.length) {
					bindPatternNames(ctx, items[i], isMut, isDerived, isHostTy, isKnownVal, primaryAlias, extraAliases);
					i = i + 1;
				}
			case PVariant(_, args, named, _):
				var i = 0;
				while (i < args.length) {
					bindPatternNames(ctx, args[i], isMut, isDerived, isHostTy, isKnownVal, primaryAlias, extraAliases);
					i = i + 1;
				}
				var j = 0;
				while (j < named.length) {
					var nf = named[j];
					if (nf.pat != null) {
						bindPatternNames(ctx, nf.pat, isMut, isDerived, isHostTy, isKnownVal, primaryAlias, extraAliases);
					} else {
						putBinding(ctx, {
							name: nf.name,
							isMut: isMut,
							isInout: false,
							isDerivedFromInout: isDerived,
							isHostImmutable: false,
							isHostType: isHostTy,
							isKnownValue: isKnownVal,
							aliasOf: primaryAlias,
							extraAliases: extrasCopy.copy(),
							span: nf.span
						});
					}
					j = j + 1;
				}
			case PRecord(_, fields, _, _):
				var i = 0;
				while (i < fields.length) {
					var rf = fields[i];
					if (rf.pat != null) {
						bindPatternNames(ctx, rf.pat, isMut, isDerived, isHostTy, isKnownVal, primaryAlias, extraAliases);
					} else {
						putBinding(ctx, {
							name: rf.name,
							isMut: isMut,
							isInout: false,
							isDerivedFromInout: isDerived,
							isHostImmutable: false,
							isHostType: isHostTy,
							isKnownValue: isKnownVal,
							aliasOf: primaryAlias,
							extraAliases: extrasCopy.copy(),
							span: rf.span
						});
					}
					i = i + 1;
				}
			case POr(left, right, _):
				bindPatternNames(ctx, left, isMut, isDerived, isHostTy, isKnownVal, primaryAlias, extraAliases);
				bindPatternNames(ctx, right, isMut, isDerived, isHostTy, isKnownVal, primaryAlias, extraAliases);
		}
	}

	static function checkExpr(ctx:InoutCtx, expr:Expr):Void {
		switch (expr) {
			case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EBytes(_, _) | EChar(_, _) | EUnit(_) | EContinue(_) | ESpecial(_, _):
			case EIdent(name, span):
				checkIdentCapture(ctx, name, span);
			case EInterpString(parts, _):
				var i = 0;
				while (i < parts.length) {
					switch (parts[i]) {
						case SPExpr(sub):
							checkExpr(ctx, sub);
						case SPLit(_):
					}
					i = i + 1;
				}
			case EField(obj, _, _):
				checkExpr(ctx, obj);
			case EIndex(obj, index, _):
				checkExpr(ctx, obj);
				checkExpr(ctx, index);
			case ECall(callee, _, args, _):
				checkExpr(ctx, callee);
				var i = 0;
				while (i < args.length) {
					checkExpr(ctx, args[i].value);
					i = i + 1;
				}
				checkCallArgs(ctx, callee, args);
			case EUnary(_, operand, _):
				checkExpr(ctx, operand);
			case EBinary(_, left, right, _):
				checkExpr(ctx, left);
				checkExpr(ctx, right);
			case ETry(operand, _):
				checkExpr(ctx, operand);
			case EAwait(operand, span):
				if (hasActiveInout(ctx)) {
					ctx.errors.push(makeErr(
						TEInoutAcrossSuspension,
						"cannot hold inout borrow alive across await",
						span
					));
				}
				checkExpr(ctx, operand);
			case EBlock(stmts, tail, _):
				pushScope(ctx, false, false);
				checkStmtList(ctx, stmts);
				if (tail != null) {
					checkExpr(ctx, tail);
				}
				popScope(ctx);
			case EIf(cond, thenBranch, elseBranch, _):
				checkExpr(ctx, cond);
				pushScope(ctx, false, true);
				checkStmtList(ctx, thenBranch);
				popScope(ctx);
				if (elseBranch != null) {
					pushScope(ctx, false, true);
					checkExpr(ctx, elseBranch);
					popScope(ctx);
				}
			case EMatch(scrutinee, arms, _):
				checkExpr(ctx, scrutinee);
				var i = 0;
				while (i < arms.length) {
					pushScope(ctx, false, true);
					bindPatternNames(ctx, arms[i].pattern, false);
					if (arms[i].guard != null) {
						checkExpr(ctx, arms[i].guard);
					}
					checkExpr(ctx, arms[i].body);
					popScope(ctx);
					i = i + 1;
				}
			case ERace(arms, _):
				var i = 0;
				while (i < arms.length) {
					if (arms[i].awaitExpr != null) checkExpr(ctx, arms[i].awaitExpr);
					pushScope(ctx, false, true);
					bindPatternNames(ctx, arms[i].pattern, false);
					if (arms[i].guard != null) {
						checkExpr(ctx, arms[i].guard);
					}
					checkExpr(ctx, arms[i].body);
					popScope(ctx);
					i = i + 1;
				}
			case EClosure(params, _, isFlow, body, _):
				var outerInouts = collectInoutNames(ctx);
				var prevOuter = ctx.closureOuterInoutNames;
				ctx.closureOuterInoutNames = outerInouts;
				ctx.inClosureDepth = ctx.inClosureDepth + 1;
				pushScope(ctx, true, true);

				var pIdx = 0;
				while (pIdx < params.length) {
					var p = params[pIdx];
					if (isFlow && p.isInout) {
						ctx.errors.push(makeErr(
							TEInoutAcrossSuspension,
							"flow closure cannot declare inout parameter '" + p.name + "'",
							p.span
						));
					}
					var pIsHost = isTypeHost(ctx, p.ty);
					putBinding(ctx, {
						name: p.name,
						isMut: p.isMut,
						isInout: p.isInout,
						isDerivedFromInout: false,
						isHostImmutable: !p.isMut && !p.isInout && pIsHost,
						isHostType: pIsHost,
						isKnownValue: isKnownValueType(ctx, p.ty),
						aliasOf: null,
						extraAliases: [],
						span: p.span
					});
					pIdx = pIdx + 1;
				}

				switch (body) {
					case FExpr(ex):
						checkExpr(ctx, ex);
					case FBlock(stmts):
						checkStmtList(ctx, stmts);
				}

				popScope(ctx);
				ctx.inClosureDepth = ctx.inClosureDepth - 1;
				ctx.closureOuterInoutNames = prevOuter;
			case ERecordInit(_, fields, _):
				var i = 0;
				while (i < fields.length) {
					checkExpr(ctx, fields[i].value);
					i = i + 1;
				}
			case EArray(items, _):
				var i = 0;
				while (i < items.length) {
					checkExpr(ctx, items[i]);
					i = i + 1;
				}
			case ETuple(items, _):
				var i = 0;
				while (i < items.length) {
					checkExpr(ctx, items[i]);
					i = i + 1;
				}
			case EMap(entries, _):
				var i = 0;
				while (i < entries.length) {
					checkExpr(ctx, entries[i].key);
					checkExpr(ctx, entries[i].value);
					i = i + 1;
				}
			case EReturn(value, _):
				if (value != null) {
					checkExpr(ctx, value);
				}
			case EBreak(value, _):
				if (value != null) {
					checkExpr(ctx, value);
				}
			case EAs(inner, _, _):
				checkExpr(ctx, inner);
			case EFlowBlock(_, _, body, _):
				pushScope(ctx, false);
				checkStmtList(ctx, body);
				popScope(ctx);
			case ESpawn(target, _):
				checkExpr(ctx, target);
			case ECancelFlow(_, _):
			case EJoin(handle, _):
				checkExpr(ctx, handle);
		}
	}

	static function checkStmt(ctx:InoutCtx, stmt:Stmt):Void {
		switch (stmt) {
			case SLet(pat, ty, init, elseBlock, _):
				checkExpr(ctx, init);
				if (elseBlock != null) {
					pushScope(ctx, false, true);
					checkStmtList(ctx, elseBlock);
					popScope(ctx);
				}
				switch (pat) {
					case PIdent(name, pSpan):
						var derived = isDerivedFromInout(ctx, init);
						var hostTy = isExprHostType(ctx, init, ty);
						var knownVal = isKnownValueExpr(ctx, init, ty);
						var aliases = computeAliasPaths(ctx, init, ty, derived, hostTy, knownVal);
						var primary:Null<InoutPlacePath> = aliases.length > 0 ? aliases[0] : null;
						var extras:Array<InoutPlacePath> = [];
						var k = 1;
						while (k < aliases.length) {
							extras.push(aliases[k]);
							k = k + 1;
						}
						putBinding(ctx, {
							name: name,
							isMut: false,
							isInout: false,
							isDerivedFromInout: derived,
							isHostImmutable: isTypeHost(ctx, ty),
							isHostType: hostTy,
							isKnownValue: knownVal,
							aliasOf: primary,
							extraAliases: extras,
							span: pSpan
						});
					case _:
						var derived = isDerivedFromInout(ctx, init);
						var hostTy = isExprHostType(ctx, init, ty);
						var knownVal = isKnownValueExpr(ctx, init, ty);
						var aliases = computeAliasPaths(ctx, init, ty, derived, hostTy, knownVal);
						var primary:Null<InoutPlacePath> = aliases.length > 0 ? aliases[0] : null;
						var extras:Array<InoutPlacePath> = [];
						var k = 1;
						while (k < aliases.length) {
							extras.push(aliases[k]);
							k = k + 1;
						}
						switch (pat) {
							case PTuple(pats, _):
								switch (init) {
									case ETuple(items, _):
										var ti = 0;
										while (ti < pats.length) {
											if (ti < items.length) {
												var subDerived = isDerivedFromInout(ctx, items[ti]);
												var subHostTy = isExprHostType(ctx, items[ti], null);
												var subKnownVal = isKnownValueExpr(ctx, items[ti], null);
												var subAliases = computeAliasPaths(ctx, items[ti], null, subDerived, subHostTy, subKnownVal);
												var subPrimary:Null<InoutPlacePath> = subAliases.length > 0 ? subAliases[0] : null;
												var subExtras:Array<InoutPlacePath> = [];
												var sk = 1;
												while (sk < subAliases.length) {
													subExtras.push(subAliases[sk]);
													sk = sk + 1;
												}
												bindPatternNames(ctx, pats[ti], false, subDerived, subHostTy, subKnownVal, subPrimary, subExtras);
											} else {
												bindPatternNames(ctx, pats[ti], false, false, false, false, null, []);
											}
											ti = ti + 1;
										}
									default:
										bindPatternNames(ctx, pat, false, derived, hostTy, knownVal, primary, extras);
								}
							default:
								bindPatternNames(ctx, pat, false, derived, hostTy, knownVal, primary, extras);
						}
				}
			case SVar(name, ty, init, span):
				checkExpr(ctx, init);
				var derived = isDerivedFromInout(ctx, init);
				var hostTy = isExprHostType(ctx, init, ty);
				var knownVal = isKnownValueExpr(ctx, init, ty);
				var aliases = computeAliasPaths(ctx, init, ty, derived, hostTy, knownVal);
				var primary:Null<InoutPlacePath> = aliases.length > 0 ? aliases[0] : null;
				var extras:Array<InoutPlacePath> = [];
				var k = 1;
				while (k < aliases.length) {
					extras.push(aliases[k]);
					k = k + 1;
				}
				putBinding(ctx, {
					name: name,
					isMut: true,
					isInout: false,
					isDerivedFromInout: derived,
					isHostImmutable: false,
					isHostType: hostTy,
					isKnownValue: knownVal,
					aliasOf: primary,
					extraAliases: extras,
					span: span
				});
			case SAssign(target, op, value, _):
				checkExpr(ctx, target);
				checkExpr(ctx, value);
				switch (op) {
					case AEq:
						switch (target) {
							case EIdent(name, _):
								var existing = lookupBinding(ctx, name);
								if (existing != null) {
									var derived = isDerivedFromInout(ctx, value);
									var hostTy = existing.isHostType || isExprHostType(ctx, value, null);
									var knownVal = !hostTy && isKnownValueExpr(ctx, value, null);
									var aliases = computeAliasPaths(ctx, value, null, derived, hostTy, knownVal);
									updateBindingInPlace(ctx, name, derived, knownVal, aliases);
								}
							case EField(obj, _, _) | EIndex(obj, _, _):
								var rootName = extractRootIdent(obj);
								if (rootName != null) {
									var existing = lookupBinding(ctx, rootName);
									if (existing != null) {
										var derived = isDerivedFromInout(ctx, value);
										var hostTy = isExprHostType(ctx, value, null);
										var knownVal = !hostTy && isKnownValueExpr(ctx, value, null);
										var aliases = computeAliasPaths(ctx, value, null, derived, hostTy, knownVal);
										mergeBindingAliasesInPlace(ctx, rootName, derived, aliases);
									}
								}
							case _:
						}
					case _:
				}
			case SExpr(expr, _):
				checkExpr(ctx, expr);
			case SReturn(value, _):
				if (value != null) {
					checkExpr(ctx, value);
				}
			case SBreak(value, _):
				if (value != null) {
					checkExpr(ctx, value);
				}
			case SContinue(_):
			case SDefer(inner, span):
				var hit = stmtMentionsInout(ctx, inner);
				if (hit != null) {
					ctx.errors.push(makeErr(
						TEInoutAcrossSuspension,
						"cannot reference inout binding '" + hit.name + "' inside defer",
						span
					));
				}
				checkStmt(ctx, inner);
			case SFor(pat, iter, body, _):
				checkExpr(ctx, iter);
				pushScope(ctx, false, true);
				var iterDerived = isDerivedFromInout(ctx, iter);
				var iterHostTy = isExprHostType(ctx, iter, null);
				var iterKnownVal = isKnownValueExpr(ctx, iter, null);
				var iterAliases = computeAliasPaths(ctx, iter, null, iterDerived, iterHostTy, iterKnownVal);
				var iterPrimary:Null<InoutPlacePath> = iterAliases.length > 0 ? iterAliases[0] : null;
				var iterExtras:Array<InoutPlacePath> = [];
				var ik = 1;
				while (ik < iterAliases.length) {
					iterExtras.push(iterAliases[ik]);
					ik = ik + 1;
				}
				bindPatternNames(ctx, pat, false, iterDerived, iterHostTy, iterKnownVal, iterPrimary, iterExtras);
				checkStmtList(ctx, body);
				popScope(ctx);
			case SWhile(cond, body, _):
				checkExpr(ctx, cond);
				pushScope(ctx, false, true);
				checkStmtList(ctx, body);
				popScope(ctx);
			case SLoop(body, _):
				pushScope(ctx, false, true);
				checkStmtList(ctx, body);
				popScope(ctx);
			case SCheckpoint(label, span):
				if (hasActiveInout(ctx)) {
					ctx.errors.push(makeErr(
						TEInoutAcrossSuspension,
						"cannot hold inout borrow alive across checkpoint",
						span
					));
				}
				checkExpr(ctx, label);
			case SEmit(port, value, span):
				if (hasActiveInout(ctx)) {
					ctx.errors.push(makeErr(
						TEInoutAcrossSuspension,
						"cannot emit across async port while inout borrow is active",
						span
					));
				} else {
					var hit = exprMentionsInout(ctx, value);
					if (hit != null) {
						ctx.errors.push(makeErr(
							TEInoutAcrossSuspension,
							"cannot emit inout binding '" + hit.name + "' across async port",
							span
						));
					}
				}
				checkExpr(ctx, port);
				checkExpr(ctx, value);
		}
	}

	static function checkStmtList(ctx:InoutCtx, stmts:Array<Stmt>):Void {
		var i = 0;
		while (i < stmts.length) {
			checkStmt(ctx, stmts[i]);
			i = i + 1;
		}
	}

	/**
	 * Checks all 5 `inout` exclusivity rules for a single function declaration.
	 * Pass `hostTypeNames` containing known `@host` class/record type names in scope
	 * and `valueTypeNames` containing known non-`@host` `record`/`enum` (and value alias)
	 * type names in scope (either may be `null` when invoked standalone).
	 */
	public static function checkFnDecl(
		fn:FnDecl,
		hostTypeNames:Null<HashMap<String, Bool>>,
		errors:Array<BeepTypeError>,
		valueTypeNames:Null<HashMap<String, Bool>> = null
	):Void {
		var hosts = hostTypeNames != null ? hostTypeNames : new HashMap<String, Bool>();
		var values = valueTypeNames != null ? valueTypeNames : new HashMap<String, Bool>();
		var ctx:InoutCtx = {
			scopes: [],
			inClosureDepth: 0,
			closureOuterInoutNames: [],
			hostBindingNames: hosts,
			valueBindingNames: values,
			errors: errors
		};

		pushScope(ctx, false);

		var pIdx = 0;
		while (pIdx < fn.params.length) {
			var p = fn.params[pIdx];
			if (fn.isFlow && p.isInout) {
				ctx.errors.push(makeErr(
					TEInoutAcrossSuspension,
					"flow fn '" + fn.name + "' cannot declare inout parameter '" + p.name + "'",
					p.span
				));
			}
			var pIsHost = isTypeHost(ctx, p.ty);
			var hostImm = !p.isMut && !p.isInout && pIsHost;
			putBinding(ctx, {
				name: p.name,
				isMut: p.isMut,
				isInout: p.isInout,
				isDerivedFromInout: false,
				isHostImmutable: hostImm,
				isHostType: pIsHost,
				isKnownValue: isKnownValueType(ctx, p.ty),
				aliasOf: null,
				extraAliases: [],
				span: p.span
			});
			pIdx = pIdx + 1;
		}

		if (fn.body != null) {
			switch (fn.body) {
				case FExpr(ex):
					checkExpr(ctx, ex);
				case FBlock(stmts):
					checkStmtList(ctx, stmts);
			}
		}

		popScope(ctx);
	}

	static function isHostTopDecl(decl:TopDecl):Bool {
		return switch (decl) {
			case DHostClass(_): true;
			case DRecord(rd): hasHostAttr(rd.attrs);
			case DExtern(ext):
				switch (ext.inner) {
					case DHostClass(_): true;
					case DRecord(rd): hasHostAttr(rd.attrs);
					default: false;
				}
			default: false;
		};
	}

	/**
	 * Collects `@host` class and `@host` record names visible in `mod` across all modules
	 * in `symbols`:
	 *  - Local declarations in `mod` are registered under both bare name and `<mod>.<name>`.
	 *  - Explicit imports into `mod` are registered under `imp.localName`.
	 *  - All modules' `@host` declarations are registered under `<moduleName>.<name>`.
	 * This avoids bare-name collisions when module A defines `record Foo` and module B defines `@host class Foo`.
	 */
	public static function collectModuleHostTypeNames(symbols:SymbolTable, mod:ModuleTable):HashMap<String, Bool> {
		var out = new HashMap<String, Bool>();

		// 1. Register all modules' @host types under qualified `<moduleName>.<name>`.
		var mIdx = 0;
		while (mIdx < symbols.moduleOrder.length) {
			var mName = symbols.moduleOrder[mIdx];
			var mTable = symbols.modules.get(mName);
			if (mTable != null) {
				var sIdx = 0;
				while (sIdx < mTable.symbolOrder.length) {
					var symName = mTable.symbolOrder[sIdx];
					var sym = mTable.symbols.get(symName);
					if (sym != null && isHostTopDecl(sym.decl)) {
						out.set(mName + "." + symName, true);
					}
					sIdx = sIdx + 1;
				}
			}
			mIdx = mIdx + 1;
		}

		// 2. Register current module's own @host declarations under bare name.
		var lsIdx = 0;
		while (lsIdx < mod.symbolOrder.length) {
			var symName = mod.symbolOrder[lsIdx];
			var sym = mod.symbols.get(symName);
			if (sym != null && isHostTopDecl(sym.decl)) {
				out.set(symName, true);
			}
			lsIdx = lsIdx + 1;
		}

		// 3. Register explicitly imported @host symbols under their local binding name in `mod`.
		var iIdx = 0;
		while (iIdx < mod.imports.length) {
			var imp = mod.imports[iIdx];
			var targetMod = symbols.modules.get(imp.targetModule);
			if (targetMod != null) {
				var sym = targetMod.symbols.get(imp.symbolName);
				if (sym != null && isHostTopDecl(sym.decl)) {
					out.set(imp.localName, true);
				}
			}
			iIdx = iIdx + 1;
		}

		return out;
	}

	static function isValueTopDecl(decl:TopDecl):Bool {
		return switch (decl) {
			case DRecord(rd): !hasHostAttr(rd.attrs);
			case DEnum(_): true;
			case DExtern(ext):
				switch (ext.inner) {
					case DRecord(rd): !hasHostAttr(rd.attrs);
					case DEnum(_): true;
					default: false;
				}
			default: false;
		};
	}

	static function isTypeAliasTargetKnownValue(
		target:TypeExpr,
		modName:String,
		values:HashMap<String, Bool>
	):Bool {
		return switch (target) {
			case TyUnit(_) | TyTuple(_, _) | TyRecord(_, _):
				true;
			case TyNamed(path, _, _):
				if (path.length == 0) {
					false;
				} else {
					var full = path.join(".");
					if (values.exists(full)) {
						true;
					} else if (path.length == 1 && values.exists(modName + "." + path[0])) {
						true;
					} else {
						isBuiltinValueTypeName(path[path.length - 1]);
					}
				}
			case _:
				false;
		};
	}

	/**
	 * Collects non-`@host` `record`, `enum`, and value `type` alias names visible in `mod`
	 * across all modules in `symbols`:
	 *  - All modules' value declarations are registered under `<moduleName>.<name>`.
	 *  - Local declarations in `mod` are registered under bare name.
	 *  - Explicit imports into `mod` are registered under `imp.localName`.
	 */
	public static function collectModuleValueTypeNames(symbols:SymbolTable, mod:ModuleTable):HashMap<String, Bool> {
		var out = new HashMap<String, Bool>();

		// 1. Register all modules' non-@host record/enum declarations under `<moduleName>.<name>`.
		var mIdx = 0;
		while (mIdx < symbols.moduleOrder.length) {
			var mName = symbols.moduleOrder[mIdx];
			var mTable = symbols.modules.get(mName);
			if (mTable != null) {
				var sIdx = 0;
				while (sIdx < mTable.symbolOrder.length) {
					var symName = mTable.symbolOrder[sIdx];
					var sym = mTable.symbols.get(symName);
					if (sym != null && isValueTopDecl(sym.decl)) {
						out.set(mName + "." + symName, true);
					}
					sIdx = sIdx + 1;
				}
			}
			mIdx = mIdx + 1;
		}

		// 2. Propagate DTypeAlias declarations pointing to builtin or known value types.
		var changed = true;
		var pass = 0;
		while (changed && pass < 8) {
			changed = false;
			pass = pass + 1;
			var amIdx = 0;
			while (amIdx < symbols.moduleOrder.length) {
				var mName = symbols.moduleOrder[amIdx];
				var mTable = symbols.modules.get(mName);
				if (mTable != null) {
					var asIdx = 0;
					while (asIdx < mTable.symbolOrder.length) {
						var symName = mTable.symbolOrder[asIdx];
						var qualName = mName + "." + symName;
						if (!out.exists(qualName)) {
							var sym = mTable.symbols.get(symName);
							if (sym != null) {
								switch (sym.decl) {
									case DTypeAlias(ta):
										if (isTypeAliasTargetKnownValue(ta.target, mName, out)) {
											out.set(qualName, true);
											changed = true;
										}
									default:
								}
							}
						}
						asIdx = asIdx + 1;
					}
				}
				amIdx = amIdx + 1;
			}
		}

		// 3. Register current module's own value declarations under bare name.
		var lsIdx = 0;
		while (lsIdx < mod.symbolOrder.length) {
			var symName = mod.symbolOrder[lsIdx];
			if (out.exists(mod.moduleName + "." + symName)) {
				out.set(symName, true);
			}
			lsIdx = lsIdx + 1;
		}

		// 4. Register explicitly imported value symbols under their local binding name in `mod`.
		var iIdx = 0;
		while (iIdx < mod.imports.length) {
			var imp = mod.imports[iIdx];
			var qualImp = imp.targetModule + "." + imp.symbolName;
			if (out.exists(qualImp)) {
				out.set(imp.localName, true);
			}
			iIdx = iIdx + 1;
		}

		return out;
	}

	/**
	 * Collects `@host` class and `@host` record names declared in a module.
	 */
	public static function collectHostTypeNames(mod:ModuleDecl):HashMap<String, Bool> {
		var out = new HashMap<String, Bool>();
		var i = 0;
		while (i < mod.decls.length) {
			switch (mod.decls[i]) {
				case DHostClass(hc):
					out.set(hc.name, true);
				case DRecord(rd):
					if (hasHostAttr(rd.attrs)) {
						out.set(rd.name, true);
					}
				case DExtern(ext):
					switch (ext.inner) {
						case DHostClass(hc):
							out.set(hc.name, true);
						case DRecord(rd):
							if (hasHostAttr(rd.attrs)) {
								out.set(rd.name, true);
							}
						default:
					}
				default:
			}
			i = i + 1;
		}
		return out;
	}
}
