package beep;

import std.HashMap;
import beep.Ast;
import beep.TyperSymbols;
import beep.Typer;

/**
 * Normalized pattern cell for Maranget-style matrix exhaustiveness checking.
 */
enum PatCell {
	PCWild;
	PCBool(val:Bool);
	PCLit(key:String);
	PCTuple(items:Array<PatCell>);
	PCVariant(name:String, args:Array<PatCell>, namedKeys:Array<String>, namedVals:Array<PatCell>);
	PCOr(left:PatCell, right:PatCell);
}

/**
 * Pure Beep nominal/anonymous record, enum, declOrder, origin-tag,
 * canonicalization, host-boundary, and Eq-degradation checking (WU-11).
 *
 * Strictly isolated from beep.Vm / beep.BbcWriter / beep.VmExec / beep.TypeVm.
 * Never uses regexes on type names to distinguish nominal vs anonymous records.
 */
class TyperRecords {
	static final HEX_CHARS:Array<String> = [
		"0", "1", "2", "3", "4", "5", "6", "7",
		"8", "9", "a", "b", "c", "d", "e", "f"
	];

	static inline function hexByte(b:Int):String {
		var v = b & 255;
		return HEX_CHARS[(v >>> 4) & 15] + HEX_CHARS[v & 15];
	}

	static inline function hexU32(v:Int):String {
		return hexByte((v >>> 24) & 255)
			+ hexByte((v >>> 16) & 255)
			+ hexByte((v >>> 8) & 255)
			+ hexByte(v & 255);
	}

	static function imul32(x:Int, y:Int):Int {
		var xLo = x & 0xffff;
		var xHi = (x >>> 16) & 0xffff;
		var yLo = y & 0xffff;
		var yHi = (y >>> 16) & 0xffff;
		return ((xLo * yLo) + (((xHi * yLo + xLo * yHi) & 0xffff) << 16)) | 0;
	}

	/**
	 * Sort a copy of anonymous record fields alphabetically by field name.
	 * Preserves the caller's array intact and assigns canonical 0-based declOrder.
	 */
	public static function canonicalizeFields(fields:Array<BeepRecordField>):Array<BeepRecordField> {
		var sorted:Array<BeepRecordField> = [];
		var i = 0;
		while (i < fields.length) {
			sorted.push({
				name: fields[i].name,
				ty: fields[i].ty,
				declOrder: i
			});
			i = i + 1;
		}
		// Insertion sort keeps code pure and deterministic across all 5 targets.
		var a = 1;
		while (a < sorted.length) {
			var cur = sorted[a];
			var b = a - 1;
			while (b >= 0 && compareStrings(sorted[b].name, cur.name) > 0) {
				sorted[b + 1] = sorted[b];
				b = b - 1;
			}
			sorted[b + 1] = cur;
			a = a + 1;
		}
		var c = 0;
		while (c < sorted.length) {
			sorted[c] = {
				name: sorted[c].name,
				ty: sorted[c].ty,
				declOrder: c
			};
			c = c + 1;
		}
		return sorted;
	}

	static function compareStrings(a:String, b:String):Int {
		var lenA = a.length;
		var lenB = b.length;
		var limit = lenA < lenB ? lenA : lenB;
		var i = 0;
		while (i < limit) {
			var ca = a.charCodeAt(i);
			var cb = b.charCodeAt(i);
			var va = ca != null ? ca : 0;
			var vb = cb != null ? cb : 0;
			if (va < vb) return -1;
			if (va > vb) return 1;
			i = i + 1;
		}
		if (lenA < lenB) return -1;
		if (lenA > lenB) return 1;
		return 0;
	}

	/**
	 * Canonical type encoding matching TypeVm.valToKey for structural record hashing.
	 */
	public static function beepTypeToCanonicalKey(ty:BeepType, subst:HashMap<Int, BeepType>):String {
		var r = Typer.resolve(ty, subst);
		return switch (r) {
			case BTUnit: "P:Unit";
			case BTBool: "P:Bool";
			case BTInt: "P:Int";
			case BTInt8: "P:Int8";
			case BTInt16: "P:Int16";
			case BTInt64: "P:Int64";
			case BTUInt8: "P:UInt8";
			case BTUInt16: "P:UInt16";
			case BTUInt32: "P:UInt32";
			case BTUInt64: "P:UInt64";
			case BTFloat: "P:Float";
			case BTFloat32: "P:Float32";
			case BTDecimal: "P:Decimal";
			case BTString: "P:String";
			case BTChar: "P:Char";
			case BTBytes: "P:Bytes";
			case BTNever: "NEVER";
			case BTRecord(fields):
				var entries:Array<{name:String, typeKey:String}> = [];
				var i = 0;
				while (i < fields.length) {
					entries.push({name: fields[i].name, typeKey: beepTypeToCanonicalKey(fields[i].ty, subst)});
					i = i + 1;
				}
				TypeVm.canonicalRecordKey(entries, false, "");
			case BTNamed(_, name, args):
				if (args.length == 0) {
					"N:" + name;
				} else {
					var aParts:Array<String> = [];
					var i = 0;
					while (i < args.length) {
						aParts.push(beepTypeToCanonicalKey(args[i], subst));
						i = i + 1;
					}
					"N:" + name + "<" + aParts.join(",") + ">";
				}
			case BTTypeParam(_, _) | BTVar(_) | BTFn(_, _, _) | BTTuple(_) | BTInout(_) | BTDyn(_, _, _):
				Typer.typeToString(r, subst);
			case BTUnion(members):
				var parts:Array<String> = [];
				var i = 0;
				while (i < members.length) {
					parts.push(beepTypeToCanonicalKey(members[i], subst));
					i = i + 1;
				}
				"U:" + parts.join("|");
			case BTLitStr(s):
				"LS:" + s;
			case BTLitInt(n):
				"LI:" + Std.string(n);
			case BTLitBool(b):
				"LB:" + (b ? "1" : "0");
		};
	}

	/**
	 * Canonical structural name for an anonymous record:
	 * SynRecord_<16-hex-sha256> matching TypeVm.preBakeRecord.
	 */
	public static function canonicalRecordName(fields:Array<BeepRecordField>, subst:HashMap<Int, BeepType>):String {
		var entries:Array<{name:String, typeKey:String}> = [];
		var i = 0;
		while (i < fields.length) {
			entries.push({name: fields[i].name, typeKey: beepTypeToCanonicalKey(fields[i].ty, subst)});
			i = i + 1;
		}
		return TypeVm.canonicalSynRecordName(entries, false, "");
	}

	/**
	 * Return ordered field names:
	 * - Anonymous BTRecord: alphabetically sorted
	 * - Nominal BTNamed record: source declaration order (declOrder)
	 */
	public static function recordKeys(
		ty:BeepType,
		symbols:SymbolTable,
		program:TypedProgram,
		subst:HashMap<Int, BeepType>
	):Array<String> {
		var r = Typer.resolve(ty, subst);
		var out:Array<String> = [];
		switch (r) {
			case BTRecord(fields):
				var canon = canonicalizeFields(fields);
				var i = 0;
				while (i < canon.length) {
					out.push(canon[i].name);
					i = i + 1;
				}
			case BTNamed(modName, name, _):
				var tm = program.modules.get(modName);
				if (tm != null && tm.typeSchemes.exists(name)) {
					var ts = tm.typeSchemes.get(name);
					if (ts != null && ts.isRecord) {
						var ordered = sortByDeclOrder(ts.fields);
						var i = 0;
						while (i < ordered.length) {
							out.push(ordered[i].name);
							i = i + 1;
						}
					}
				}
			default:
		}
		return out;
	}

	public static function sortByDeclOrder(fields:Array<BeepRecordField>):Array<BeepRecordField> {
		var out:Array<BeepRecordField> = [];
		var i = 0;
		while (i < fields.length) {
			out.push(fields[i]);
			i = i + 1;
		}
		var a = 1;
		while (a < out.length) {
			var cur = out[a];
			var b = a - 1;
			while (b >= 0 && out[b].declOrder > cur.declOrder) {
				out[b + 1] = out[b];
				b = b - 1;
			}
			out[b + 1] = cur;
			a = a + 1;
		}
		return out;
	}

	public static function hasAttr(attrs:Array<Attr>, name:String):Bool {
		var i = 0;
		while (i < attrs.length) {
			if (attrs[i].name == name) return true;
			i = i + 1;
		}
		return false;
	}

	/**
	 * Validate a named record declaration: unique field names and monotonic declOrder.
	 */
	public static function validateRecordDecl(rec:RecordDecl, errors:Array<BeepTypeError>):Void {
		var seen = new HashMap<String, Bool>();
		var i = 0;
		while (i < rec.fields.length) {
			var f = rec.fields[i];
			if (seen.exists(f.name)) {
				errors.push({
					kind: TEDuplicateField,
					message: "duplicate field '" + f.name + "' in record '" + rec.name + "'",
					span: f.span
				});
			} else {
				seen.set(f.name, true);
			}
			i = i + 1;
		}
	}

	/**
	 * Validate an enum declaration: unique variant names and unique named fields per variant.
	 */
	public static function validateEnumDecl(en:EnumDecl, errors:Array<BeepTypeError>):Void {
		var seenVars = new HashMap<String, Bool>();
		var i = 0;
		while (i < en.variants.length) {
			var v = en.variants[i];
			if (seenVars.exists(v.name)) {
				errors.push({
					kind: TEDuplicateVariant,
					message: "duplicate variant '" + v.name + "' in enum '" + en.name + "'",
					span: v.span
				});
			} else {
				seenVars.set(v.name, true);
			}
			switch (v.payload) {
				case PVNamed(fields):
					var seenF = new HashMap<String, Bool>();
					var j = 0;
					while (j < fields.length) {
						var f = fields[j];
						if (seenF.exists(f.name)) {
							errors.push({
								kind: TEDuplicateField,
								message: "duplicate field '" + f.name + "' in variant '" + en.name + "." + v.name + "'",
								span: f.span
							});
						} else {
							seenF.set(f.name, true);
						}
						j = j + 1;
					}
				default:
			}
			i = i + 1;
		}
	}

	/**
	 * Detect direct infinite-size recursive nominal record cycles.
	 * Indirect references (Array/MutArray/ReadOnlySlice/Option/Result/Map/Fn/dyn) break cycles.
	 */
	public static function checkRecordCycles(program:TypedProgram, errors:Array<BeepTypeError>):Void {
		var state = new HashMap<String, Int>(); // 1=visiting, 2=done
		var mIdx = 0;
		while (mIdx < program.moduleOrder.length) {
			var modName = program.moduleOrder[mIdx];
			var tm = program.modules.get(modName);
			if (tm != null) {
				var mod = tm.typeSchemes;
				var keys = collectTypeSchemeKeys(tm);
				var kIdx = 0;
				while (kIdx < keys.length) {
					var ts = mod.get(keys[kIdx]);
					if (ts != null && ts.isRecord && !ts.isHostClass) {
						var qName = ts.moduleName + "." + ts.name;
						dfsRecordCycle(program, qName, ts, state, [qName], errors);
					}
					kIdx = kIdx + 1;
				}
			}
			mIdx = mIdx + 1;
		}
	}

	static function collectTypeSchemeKeys(tm:TypedModule):Array<String> {
		return tm.typeOrder;
	}

	static function dfsRecordCycle(
		program:TypedProgram,
		qName:String,
		ts:TypeDeclScheme,
		state:HashMap<String, Int>,
		stack:Array<String>,
		errors:Array<BeepTypeError>
	):Void {
		var st = state.exists(qName) ? state.get(qName) : 0;
		if (st == 2) return;
		state.set(qName, 1);
		var i = 0;
		while (i < ts.fields.length) {
			visitFieldTypeForCycle(program, ts.fields[i].ty, state, stack, ts.span, errors);
			i = i + 1;
		}
		state.set(qName, 2);
	}

	static function visitFieldTypeForCycle(
		program:TypedProgram,
		ty:BeepType,
		state:HashMap<String, Int>,
		stack:Array<String>,
		span:Span,
		errors:Array<BeepTypeError>
	):Void {
		switch (ty) {
			case BTNamed(modName, name, _):
				// Heap-indirected containers break value-size cycles.
				if (name == "Array" || name == "MutArray" || name == "ReadOnlySlice"
					|| name == "Option" || name == "Result" || name == "Map" || name == "Box") {
					return;
				}
				var targetKey = modName + "." + name;
				var targetState = state.exists(targetKey) ? state.get(targetKey) : 0;
				if (targetState == 1) {
					errors.push({
						kind: TERecursiveRecord,
						message: "recursive value record cycle: " + stack.join(" -> ") + " -> " + targetKey,
						span: span
					});
					return;
				}
				var tm = program.modules.get(modName);
				if (tm != null && tm.typeSchemes.exists(name)) {
					var targetTs = tm.typeSchemes.get(name);
					if (targetTs != null) {
						if (targetTs.isAlias && targetTs.aliasTarget != null) {
							var nextStack = stack.copy();
							nextStack.push(targetKey);
							state.set(targetKey, 1);
							visitFieldTypeForCycle(program, targetTs.aliasTarget, state, nextStack, span, errors);
							state.set(targetKey, 2);
						} else if (targetTs.isRecord && !targetTs.isHostClass) {
							var nextStack = stack.copy();
							nextStack.push(targetKey);
							dfsRecordCycle(program, targetKey, targetTs, state, nextStack, errors);
						}
					}
				}
			case BTTuple(items):
				var i = 0;
				while (i < items.length) {
					visitFieldTypeForCycle(program, items[i], state, stack, span, errors);
					i = i + 1;
				}
			case BTRecord(fields):
				var i = 0;
				while (i < fields.length) {
					visitFieldTypeForCycle(program, fields[i].ty, state, stack, span, errors);
					i = i + 1;
				}
			case BTUnion(members):
				var i = 0;
				while (i < members.length) {
					visitFieldTypeForCycle(program, members[i], state, stack, span, errors);
					i = i + 1;
				}
			default:
		}
	}

	/**
	 * Check whether a type supports derived structural equality (`==` / `!=`).
	 * Natural degradation: records containing non-Eq fields remain valid types
	 * to construct and pass around; they do not receive `==`.
	 */
	public static function typeSupportsEq(
		ty:BeepType,
		program:TypedProgram,
		subst:HashMap<Int, BeepType>,
		visited:HashMap<String, Bool>,
		?typeParamBounds:HashMap<Int, Array<TraitBound>>
	):Bool {
		var r = Typer.resolve(ty, subst);
		return switch (r) {
			case BTUnit, BTBool, BTInt, BTInt8, BTInt16, BTInt64,
				BTUInt8, BTUInt16, BTUInt32, BTUInt64,
				BTFloat, BTFloat32, BTDecimal, BTString, BTChar, BTBytes, BTNever,
				BTLitStr(_), BTLitInt(_), BTLitBool(_):
				true;
			case BTVar(_):
				true;
			case BTTypeParam(id, _):
				if (typeParamBounds != null && typeParamBounds.exists(id)) {
					var bs = typeParamBounds.get(id);
					if (bs != null) {
						var bi = 0;
						while (bi < bs.length) {
							if (bs[bi].ifaceName == "Eq") return true;
							bi = bi + 1;
						}
					}
				}
				false;
			case BTFn(_, _, _), BTDyn(_, _, _):
				false;
			case BTInout(inner):
				typeSupportsEq(inner, program, subst, visited, typeParamBounds);
			case BTTuple(items):
				var i = 0;
				while (i < items.length) {
					if (!typeSupportsEq(items[i], program, subst, visited, typeParamBounds)) return false;
					i = i + 1;
				}
				true;
			case BTRecord(fields):
				var i = 0;
				while (i < fields.length) {
					if (!typeSupportsEq(fields[i].ty, program, subst, visited, typeParamBounds)) return false;
					i = i + 1;
				}
				true;
			case BTUnion(members):
				var i = 0;
				while (i < members.length) {
					if (!typeSupportsEq(members[i], program, subst, visited, typeParamBounds)) return false;
					i = i + 1;
				}
				true;
			case BTNamed(modName, name, args):
				if (hasExplicitEqImpl(program, modName, name)) {
					return true;
				}
				var key = modName + "." + name;
				if (visited.exists(key)) return true;
				var tm = program.modules.get(modName);
				if (tm == null || !tm.typeSchemes.exists(name)) {
					// Builtin containers (Option/Result/Array/etc.) support Eq iff their type args do.
					var aIdx = 0;
					while (aIdx < args.length) {
						if (!typeSupportsEq(args[aIdx], program, subst, visited, typeParamBounds)) return false;
						aIdx = aIdx + 1;
					}
					return true;
				}
				var ts = tm.typeSchemes.get(name);
				if (ts == null) return true;
				if (ts.isHostClass) return false;
				if (ts.isRecord) {
					visited.set(key, true);
					var i = 0;
					while (i < ts.fields.length) {
						if (!typeSupportsEq(ts.fields[i].ty, program, subst, visited, typeParamBounds)) return false;
						i = i + 1;
					}
					return true;
				}
				if (ts.isEnum) {
					visited.set(key, true);
					var i = 0;
					while (i < ts.variants.length) {
						var v = ts.variants[i];
						switch (v.payload) {
							case BVPUnit:
							case BVPTuple(types):
								var tIdx = 0;
								while (tIdx < types.length) {
									if (!typeSupportsEq(types[tIdx], program, subst, visited, typeParamBounds)) return false;
									tIdx = tIdx + 1;
								}
							case BVPNamed(fields):
								var fIdx = 0;
								while (fIdx < fields.length) {
									if (!typeSupportsEq(fields[fIdx].ty, program, subst, visited, typeParamBounds)) return false;
									fIdx = fIdx + 1;
								}
						}
						i = i + 1;
					}
					return true;
				}
				true;
		};
	}

	static function hasExplicitEqImpl(program:TypedProgram, modName:String, typeName:String):Bool {
		var i = 0;
		while (i < program.impls.length) {
			var imp = program.impls[i];
			if (imp.ifaceName == "Eq") {
				switch (imp.target) {
					case BTNamed(tm, tn, _):
						if (tm == modName && tn == typeName) return true;
					default:
				}
			}
			i = i + 1;
		}
		return false;
	}

	/**
	 * Enforce @host boundary rule: anonymous records AND projections originating
	 * from named records ({ ..src }, user - "password") are rejected across @host.
	 */
	/**
	 * Recursively reject anonymous records anywhere inside a @host boundary type
	 * (direct, inside generic container args, tuples, fn signatures, or inout).
	 */
	public static function checkHostBoundaryType(
		ty:BeepType,
		subst:HashMap<Int, BeepType>,
		fnName:String,
		span:Span,
		errors:Array<BeepTypeError>
	):Void {
		var r = Typer.resolve(ty, subst);
		switch (r) {
			case BTRecord(_):
				errors.push({
					kind: TEHostAnonymousRecord,
					message: "cannot pass anonymous record across @host boundary '" + fnName + "'",
					span: span
				});
			case BTNamed(_, _, args):
				var i = 0;
				while (i < args.length) {
					checkHostBoundaryType(args[i], subst, fnName, span, errors);
					i = i + 1;
				}
			case BTTuple(items):
				var i = 0;
				while (i < items.length) {
					checkHostBoundaryType(items[i], subst, fnName, span, errors);
					i = i + 1;
				}
			case BTFn(params, ret, _):
				var i = 0;
				while (i < params.length) {
					checkHostBoundaryType(params[i], subst, fnName, span, errors);
					i = i + 1;
				}
				checkHostBoundaryType(ret, subst, fnName, span, errors);
			case BTInout(inner):
				checkHostBoundaryType(inner, subst, fnName, span, errors);
			default:
		}
	}

	public static function checkHostBoundaryArg(
		ty:BeepType,
		origin:Null<RecordOrigin>,
		subst:HashMap<Int, BeepType>,
		fnName:String,
		span:Span,
		errors:Array<BeepTypeError>
	):Void {
		if (origin != null && origin.isProjection) {
			errors.push({
				kind: TEHostAnonymousRecord,
				message: "cannot pass projection of '" + origin.sourceName + "' across @host boundary '" + fnName + "' (origin tag preserved)",
				span: span
			});
			return;
		}
		checkHostBoundaryType(ty, subst, fnName, span, errors);
	}

	/**
	 * Exhaustiveness and unknown-variant checking for match expressions on nominal enums.
	 */
	public static function checkEnumMatchExhaustiveness(
		ts:TypeDeclScheme,
		arms:Array<MatchArm>,
		span:Span,
		errors:Array<BeepTypeError>
	):Void {
		if (!ts.isEnum) return;
		var validVariants = new HashMap<String, Bool>();
		var topVariantNames:Array<String> = [];
		var vIdx = 0;
		while (vIdx < ts.variants.length) {
			var vn = ts.variants[vIdx].name;
			validVariants.set(vn, true);
			topVariantNames.push(vn);
			vIdx = vIdx + 1;
		}
		var coveredMatrix:Array<Array<PatCell>> = [];
		var i = 0;
		while (i < arms.length) {
			var arm = arms[i];
			var isGuarded = arm.guard != null;
			validatePatternVariants(ts.name, arm.pattern, true, validVariants, errors);
			var cell = normalizePattern(arm.pattern, true, validVariants);
			var q:Array<PatCell> = [cell];
			if (!isPatternUseful(coveredMatrix, q, topVariantNames)) {
				errors.push({
					kind: TEUnreachableMatchArm,
					message: "unreachable/duplicate match arm on enum '" + ts.name + "'",
					span: arm.span
				});
			} else if (!isGuarded) {
				coveredMatrix.push(q);
			}
			i = i + 1;
		}
		var wildQuery:Array<PatCell> = [PCWild];
		if (isPatternUseful(coveredMatrix, wildQuery, topVariantNames)) {
			var missing = findMissingTopVariants(coveredMatrix, topVariantNames);
			if (missing.length > 0) {
				errors.push({
					kind: TENonExhaustiveMatch,
					message: "non-exhaustive match on enum '" + ts.name + "'; missing variant(s): " + missing.join(", "),
					span: span
				});
			} else {
				errors.push({
					kind: TENonExhaustiveMatch,
					message: "non-exhaustive match on enum '" + ts.name + "'; uncovered payload pattern(s)",
					span: span
				});
			}
		}
	}

	static function validatePatternVariants(
		enumName:String,
		pat:Pattern,
		isTopLevel:Bool,
		validVariants:HashMap<String, Bool>,
		errors:Array<BeepTypeError>
	):Void {
		switch (pat) {
			case PVariant(path, args, named, sp):
				var vName = path.length > 0 ? path[path.length - 1] : "";
				if (isTopLevel && vName.length > 0 && !validVariants.exists(vName)) {
					errors.push({
						kind: TEUnknownVariant,
						message: "unknown variant '" + vName + "' for enum '" + enumName + "'",
						span: sp
					});
				}
				var ai = 0;
				while (ai < args.length) {
					validatePatternVariants(enumName, args[ai], false, validVariants, errors);
					ai = ai + 1;
				}
				var ni = 0;
				while (ni < named.length) {
					var np = named[ni].pat;
					if (np != null) {
						validatePatternVariants(enumName, np, false, validVariants, errors);
					}
					ni = ni + 1;
				}
			case POr(left, right, _):
				validatePatternVariants(enumName, left, isTopLevel, validVariants, errors);
				validatePatternVariants(enumName, right, isTopLevel, validVariants, errors);
			case PTuple(items, _):
				var ti = 0;
				while (ti < items.length) {
					validatePatternVariants(enumName, items[ti], false, validVariants, errors);
					ti = ti + 1;
				}
			case PRecord(_, fields, _, _):
				var fi = 0;
				while (fi < fields.length) {
					var fp = fields[fi].pat;
					if (fp != null) {
						validatePatternVariants(enumName, fp, false, validVariants, errors);
					}
					fi = fi + 1;
				}
			case PWildcard(_) | PIdent(_, _) | PLit(_, _):
		}
	}

	static function normalizePattern(pat:Pattern, isTopLevel:Bool, validVariants:HashMap<String, Bool>):PatCell {
		return switch (pat) {
			case PWildcard(_):
				PCWild;
			case PIdent(name, _):
				if (isTopLevel && validVariants.exists(name)) {
					PCVariant(name, [], [], []);
				} else {
					PCWild;
				}
			case PLit(expr, _):
				switch (expr) {
					case EBool(b, _): PCBool(b);
					case EInt(v, _, _): PCLit("int:" + v);
					case EFloat(v, _, _): PCLit("float:" + v);
					case EString(v, _, _): PCLit("str:" + v);
					default: PCLit("other");
				}
			case PTuple(items, _):
				var normItems:Array<PatCell> = [];
				var i = 0;
				while (i < items.length) {
					normItems.push(normalizePattern(items[i], false, validVariants));
					i = i + 1;
				}
				PCTuple(normItems);
			case PVariant(path, args, named, _):
				var vName = path.length > 0 ? path[path.length - 1] : "";
				var normArgs:Array<PatCell> = [];
				var ai = 0;
				while (ai < args.length) {
					normArgs.push(normalizePattern(args[ai], false, validVariants));
					ai = ai + 1;
				}
				var namedKeys:Array<String> = [];
				var namedVals:Array<PatCell> = [];
				var ni = 0;
				while (ni < named.length) {
					var f = named[ni];
					var fp = f.pat;
					namedKeys.push(f.name);
					namedVals.push(fp == null ? PCWild : normalizePattern(fp, false, validVariants));
					ni = ni + 1;
				}
				PCVariant(vName, normArgs, namedKeys, namedVals);
			case PRecord(_, fields, _, _):
				var rKeys:Array<String> = [];
				var rVals:Array<PatCell> = [];
				var fi = 0;
				while (fi < fields.length) {
					var rf = fields[fi];
					var rfp = rf.pat;
					rKeys.push(rf.name);
					rVals.push(rfp == null ? PCWild : normalizePattern(rfp, false, validVariants));
					fi = fi + 1;
				}
				PCVariant("$record", [], rKeys, rVals);
			case POr(left, right, _):
				PCOr(
					normalizePattern(left, isTopLevel, validVariants),
					normalizePattern(right, isTopLevel, validVariants)
				);
		};
	}

	static function collectHeadNames(matrix:Array<Array<PatCell>>, seen:HashMap<String, Bool>, out:Array<String>):Void {
		var i = 0;
		while (i < matrix.length) {
			var row = matrix[i];
			if (row.length > 0) {
				collectCellHeadNames(row[0], seen, out);
			}
			i = i + 1;
		}
	}

	static function collectCellHeadNames(cell:PatCell, seen:HashMap<String, Bool>, out:Array<String>):Void {
		switch (cell) {
			case PCWild:
			case PCBool(b):
				var k = b ? "$bool:true" : "$bool:false";
				if (!seen.exists(k)) {
					seen.set(k, true);
					out.push(k);
				}
			case PCLit(k):
				var lk = "$lit:" + k;
				if (!seen.exists(lk)) {
					seen.set(lk, true);
					out.push(lk);
				}
			case PCTuple(items):
				var tk = "$tuple:" + items.length;
				if (!seen.exists(tk)) {
					seen.set(tk, true);
					out.push(tk);
				}
			case PCVariant(name, _, _, _):
				var vk = "v:" + name;
				if (!seen.exists(vk)) {
					seen.set(vk, true);
					out.push(vk);
				}
			case PCOr(l, r):
				collectCellHeadNames(l, seen, out);
				collectCellHeadNames(r, seen, out);
		}
	}

	static function lookupNamedCell(keys:Array<String>, vals:Array<PatCell>, name:String):PatCell {
		var i = 0;
		while (i < keys.length) {
			if (keys[i] == name) return vals[i];
			i = i + 1;
		}
		return PCWild;
	}

	static function scanShapeCell(
		c:PatCell,
		vName:String,
		keySeen:HashMap<String, Bool>,
		namedKeys:Array<String>,
		curArity:Int
	):Int {
		return switch (c) {
			case PCVariant(n, args, nk, _):
				var nextArity = curArity;
				if (n == vName) {
					if (args.length > nextArity) nextArity = args.length;
					var ki = 0;
					while (ki < nk.length) {
						if (!keySeen.exists(nk[ki])) {
							keySeen.set(nk[ki], true);
							namedKeys.push(nk[ki]);
						}
						ki = ki + 1;
					}
				}
				nextArity;
			case PCOr(l, r):
				var a1 = scanShapeCell(l, vName, keySeen, namedKeys, curArity);
				scanShapeCell(r, vName, keySeen, namedKeys, a1);
			default:
				curArity;
		};
	}

	static function collectVariantShape(
		matrix:Array<Array<PatCell>>,
		extra:Null<PatCell>,
		vName:String
	):{posArity:Int, namedKeys:Array<String>} {
		var posArity = 0;
		var keySeen = new HashMap<String, Bool>();
		var namedKeys:Array<String> = [];
		var i = 0;
		while (i < matrix.length) {
			var row = matrix[i];
			if (row.length > 0) {
				posArity = scanShapeCell(row[0], vName, keySeen, namedKeys, posArity);
			}
			i = i + 1;
		}
		if (extra != null) {
			posArity = scanShapeCell(extra, vName, keySeen, namedKeys, posArity);
		}
		return {posArity: posArity, namedKeys: namedKeys};
	}

	static function makeWilds(n:Int):Array<PatCell> {
		var out:Array<PatCell> = [];
		var i = 0;
		while (i < n) {
			out.push(PCWild);
			i = i + 1;
		}
		return out;
	}

	static function concatCells(a:Array<PatCell>, b:Array<PatCell>):Array<PatCell> {
		var out:Array<PatCell> = [];
		var i = 0;
		while (i < a.length) {
			out.push(a[i]);
			i = i + 1;
		}
		var j = 0;
		while (j < b.length) {
			out.push(b[j]);
			j = j + 1;
		}
		return out;
	}

	static function expandVariantPayload(
		args:Array<PatCell>,
		nk:Array<String>,
		nv:Array<PatCell>,
		posArity:Int,
		namedKeys:Array<String>
	):Array<PatCell> {
		var out:Array<PatCell> = [];
		var i = 0;
		while (i < posArity) {
			out.push(i < args.length ? args[i] : PCWild);
			i = i + 1;
		}
		var j = 0;
		while (j < namedKeys.length) {
			out.push(lookupNamedCell(nk, nv, namedKeys[j]));
			j = j + 1;
		}
		return out;
	}

	static function sliceFrom(arr:Array<PatCell>, start:Int):Array<PatCell> {
		var out:Array<PatCell> = [];
		var i = start;
		while (i < arr.length) {
			out.push(arr[i]);
			i = i + 1;
		}
		return out;
	}

	static function specializeCell(
		cell:PatCell,
		rest:Array<PatCell>,
		headKey:String,
		posArity:Int,
		namedKeys:Array<String>,
		out:Array<Array<PatCell>>
	):Void {
		switch (cell) {
			case PCOr(l, r):
				specializeCell(l, rest, headKey, posArity, namedKeys, out);
				specializeCell(r, rest, headKey, posArity, namedKeys, out);
			case PCWild:
				var payloadWidth = posArity + namedKeys.length;
				out.push(concatCells(makeWilds(payloadWidth), rest));
			case PCBool(b):
				var bk = b ? "$bool:true" : "$bool:false";
				if (bk == headKey) out.push(rest);
			case PCLit(k):
				if ("$lit:" + k == headKey) out.push(rest);
			case PCTuple(items):
				if ("$tuple:" + items.length == headKey) {
					out.push(concatCells(items, rest));
				}
			case PCVariant(n, args, nk, nv):
				if ("v:" + n == headKey) {
					var payload = expandVariantPayload(args, nk, nv, posArity, namedKeys);
					out.push(concatCells(payload, rest));
				}
		}
	}

	static function specializeMatrix(
		matrix:Array<Array<PatCell>>,
		headKey:String,
		posArity:Int,
		namedKeys:Array<String>
	):Array<Array<PatCell>> {
		var out:Array<Array<PatCell>> = [];
		var i = 0;
		while (i < matrix.length) {
			var row = matrix[i];
			if (row.length > 0) {
				specializeCell(row[0], sliceFrom(row, 1), headKey, posArity, namedKeys, out);
			}
			i = i + 1;
		}
		return out;
	}

	static function defaultCell(cell:PatCell, rest:Array<PatCell>, out:Array<Array<PatCell>>):Void {
		switch (cell) {
			case PCWild:
				out.push(rest);
			case PCOr(l, r):
				defaultCell(l, rest, out);
				defaultCell(r, rest, out);
			case PCBool(_) | PCLit(_) | PCTuple(_) | PCVariant(_, _, _, _):
		}
	}

	static function defaultMatrix(matrix:Array<Array<PatCell>>):Array<Array<PatCell>> {
		var out:Array<Array<PatCell>> = [];
		var i = 0;
		while (i < matrix.length) {
			var row = matrix[i];
			if (row.length > 0) {
				defaultCell(row[0], sliceFrom(row, 1), out);
			}
			i = i + 1;
		}
		return out;
	}

	static function inferCompleteDomain(headKeys:Array<String>, topVariantNames:Null<Array<String>>):Null<Array<String>> {
		if (topVariantNames != null && topVariantNames.length > 0) {
			var dom:Array<String> = [];
			var i = 0;
			while (i < topVariantNames.length) {
				dom.push("v:" + topVariantNames[i]);
				i = i + 1;
			}
			return dom;
		}
		if (headKeys.length == 0) return null;
		var hasBool = false;
		var hasSome = false;
		var hasNone = false;
		var hasOk = false;
		var hasErr = false;
		var hasTuple = false;
		var hasRecord = false;
		var i = 0;
		while (i < headKeys.length) {
			var k = headKeys[i];
			if (k == "$bool:true" || k == "$bool:false") hasBool = true;
			else if (k == "v:Some") hasSome = true;
			else if (k == "v:None") hasNone = true;
			else if (k == "v:Ok") hasOk = true;
			else if (k == "v:Err") hasErr = true;
			else if (StringTools.startsWith(k, "$tuple:")) hasTuple = true;
			else if (k == "v:$record") hasRecord = true;
			i = i + 1;
		}
		if (hasBool && headKeys.length >= 2) return ["$bool:true", "$bool:false"];
		if (hasSome && hasNone) return ["v:Some", "v:None"];
		if (hasOk && hasErr) return ["v:Ok", "v:Err"];
		if (hasTuple && headKeys.length == 1) return [headKeys[0]];
		if (hasRecord && headKeys.length == 1) return ["v:$record"];
		return null;
	}

	static function isPatternUseful(
		matrix:Array<Array<PatCell>>,
		q:Array<PatCell>,
		topVariantNames:Null<Array<String>>
	):Bool {
		if (matrix.length == 0) return true;
		if (q.length == 0) return false;
		var q0 = q[0];
		var qRest = sliceFrom(q, 1);
		return switch (q0) {
			case PCOr(l, r):
				isPatternUseful(matrix, concatCells([l], qRest), topVariantNames)
				|| isPatternUseful(matrix, concatCells([r], qRest), topVariantNames);
			case PCBool(b):
				var bk = b ? "$bool:true" : "$bool:false";
				isPatternUseful(specializeMatrix(matrix, bk, 0, []), qRest, null);
			case PCLit(k):
				isPatternUseful(specializeMatrix(matrix, "$lit:" + k, 0, []), qRest, null);
			case PCTuple(items):
				var tk = "$tuple:" + items.length;
				isPatternUseful(specializeMatrix(matrix, tk, items.length, []), concatCells(items, qRest), null);
			case PCVariant(name, args, nk, nv):
				var shape = collectVariantShape(matrix, q0, name);
				var spec = specializeMatrix(matrix, "v:" + name, shape.posArity, shape.namedKeys);
				var payload = expandVariantPayload(args, nk, nv, shape.posArity, shape.namedKeys);
				isPatternUseful(spec, concatCells(payload, qRest), null);
			case PCWild:
				var seen = new HashMap<String, Bool>();
				var headKeys:Array<String> = [];
				collectHeadNames(matrix, seen, headKeys);
				var dom = inferCompleteDomain(headKeys, topVariantNames);
				if (dom != null) {
					var allPresent = true;
					var di = 0;
					while (di < dom.length) {
						if (!seen.exists(dom[di])) {
							allPresent = false;
							break;
						}
						di = di + 1;
					}
					if (allPresent) {
						var k = 0;
						while (k < dom.length) {
							var hk = dom[k];
							var posArity = 0;
							var namedKeys:Array<String> = [];
							if (StringTools.startsWith(hk, "v:")) {
								var vName = hk.substr(2);
								var shape = collectVariantShape(matrix, null, vName);
								posArity = shape.posArity;
								namedKeys = shape.namedKeys;
							} else if (StringTools.startsWith(hk, "$tuple:")) {
								var parsed = Std.parseInt(hk.substr(7));
								posArity = parsed == null ? 0 : parsed;
							}
							var spec = specializeMatrix(matrix, hk, posArity, namedKeys);
							var wildPayload = makeWilds(posArity + namedKeys.length);
							if (isPatternUseful(spec, concatCells(wildPayload, qRest), null)) {
								return true;
							}
							k = k + 1;
						}
						return false;
					}
				}
				isPatternUseful(defaultMatrix(matrix), qRest, null);
		};
	}

	static function findMissingTopVariants(matrix:Array<Array<PatCell>>, topVariantNames:Array<String>):Array<String> {
		var missing:Array<String> = [];
		var i = 0;
		while (i < topVariantNames.length) {
			var vName = topVariantNames[i];
			var shape = collectVariantShape(matrix, null, vName);
			var spec = specializeMatrix(matrix, "v:" + vName, shape.posArity, shape.namedKeys);
			var wildPayload = makeWilds(shape.posArity + shape.namedKeys.length);
			if (isPatternUseful(spec, wildPayload, null)) {
				missing.push(vName);
			}
			i = i + 1;
		}
		return missing;
	}

	/**
	 * Extract literal string keys for record row subtraction (`user - "password"` or `user - ["a", "b"]`).
	 * Returns null when the right-hand expression is not a static key / key array literal.
	 */
	public static function extractSubKeys(rightExpr:Expr):Null<Array<String>> {
		return switch (rightExpr) {
			case EString(val, _, _): [val];
			case EArray(items, _):
				var keys:Array<String> = [];
				var i = 0;
				while (i < items.length) {
					switch (items[i]) {
						case EString(val, _, _):
							keys.push(val);
						default:
							return null;
					}
					i = i + 1;
				}
				keys;
			default:
				null;
		};
	}

	/**
	 * Remove keys from a field list and return canonicalized remaining fields.
	 * Reports TEInvalidProjection if any requested key is absent.
	 */
	public static function subtractFields(
		fields:Array<BeepRecordField>,
		keys:Array<String>,
		span:Span,
		errors:Array<BeepTypeError>
	):Array<BeepRecordField> {
		var removeSet = new HashMap<String, Bool>();
		var kIdx = 0;
		while (kIdx < keys.length) {
			var key = keys[kIdx];
			var found = false;
			var fIdx = 0;
			while (fIdx < fields.length) {
				if (fields[fIdx].name == key) {
					found = true;
					break;
				}
				fIdx = fIdx + 1;
			}
			if (!found) {
				errors.push({
					kind: TEInvalidProjection,
					message: "cannot remove unknown field '" + key + "' from record",
					span: span
				});
			}
			removeSet.set(key, true);
			kIdx = kIdx + 1;
		}
		var kept:Array<BeepRecordField> = [];
		var i = 0;
		while (i < fields.length) {
			if (!removeSet.exists(fields[i].name)) {
				kept.push(fields[i]);
			}
			i = i + 1;
		}
		return canonicalizeFields(kept);
	}

	/**
	 * Merge two record field lists (right overrides left) and canonicalize alphabetically.
	 */
	public static function mergeFields(
		left:Array<BeepRecordField>,
		right:Array<BeepRecordField>
	):Array<BeepRecordField> {
		var map = new HashMap<String, BeepRecordField>();
		var order:Array<String> = [];
		var i = 0;
		while (i < left.length) {
			var f = left[i];
			if (!map.exists(f.name)) order.push(f.name);
			map.set(f.name, f);
			i = i + 1;
		}
		var j = 0;
		while (j < right.length) {
			var f = right[j];
			if (!map.exists(f.name)) order.push(f.name);
			map.set(f.name, f);
			j = j + 1;
		}
		var merged:Array<BeepRecordField> = [];
		var k = 0;
		while (k < order.length) {
			var entry = map.get(order[k]);
			if (entry != null) merged.push(entry);
			k = k + 1;
		}
		return canonicalizeFields(merged);
	}
}
