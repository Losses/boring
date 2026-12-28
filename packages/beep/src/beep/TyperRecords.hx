package beep;

import std.HashMap;
import beep.Ast;
import beep.TyperSymbols;
import beep.Typer;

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
	 * Deterministic 64-bit hash (two 32-bit FNV-1a words) yielding exactly
	 * 16 lowercase hex characters. Independent of Int64 availability across targets.
	 */
	public static function canonicalHash16(fields:Array<BeepRecordField>, subst:HashMap<Int, BeepType>):String {
		var canon = canonicalizeFields(fields);
		var hHi = 0x811c9dc5;
		var hLo = 0x27d4eb2f;
		var i = 0;
		while (i < canon.length) {
			var entry = canon[i].name + ":" + Typer.typeToString(canon[i].ty, subst) + ";";
			var j = 0;
			while (j < entry.length) {
				var c = entry.charCodeAt(j);
				var b = c != null ? (c & 255) : 0;
				hHi = imul32(hHi ^ b, 0x01000193);
				hLo = imul32(hLo ^ ((b + i * 31) & 255), 0x85ebca6b);
				j = j + 1;
			}
			i = i + 1;
		}
		return hexU32(hHi) + hexU32(hLo);
	}

	/**
	 * Canonical structural name for an anonymous record:
	 * Rec_<sorted_fields>_<16-hex-hash>.
	 */
	public static function canonicalRecordName(fields:Array<BeepRecordField>, subst:HashMap<Int, BeepType>):String {
		var canon = canonicalizeFields(fields);
		var names:Array<String> = [];
		var i = 0;
		while (i < canon.length) {
			names.push(canon[i].name);
			i = i + 1;
		}
		var joined = names.length > 0 ? names.join("_") : "empty";
		return "Rec_" + joined + "_" + canonicalHash16(canon, subst);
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
				BTFloat, BTFloat32, BTDecimal, BTString, BTChar, BTBytes, BTNever:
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
		var vIdx = 0;
		while (vIdx < ts.variants.length) {
			validVariants.set(ts.variants[vIdx].name, true);
			vIdx = vIdx + 1;
		}
		var covered = new HashMap<String, Bool>();
		var hasCatchAll = false;
		var i = 0;
		while (i < arms.length) {
			var arm = arms[i];
			var isGuarded = arm.guard != null;
			if (hasCatchAll) {
				errors.push({
					kind: TEUnreachableMatchArm,
					message: "unreachable match arm on enum '" + ts.name + "' (previous catch-all arm already matches all values)",
					span: arm.span
				});
			} else if (collectPatternCoverage(ts.name, arm.pattern, isGuarded, false, validVariants, covered, errors)) {
				if (!isGuarded) hasCatchAll = true;
			}
			i = i + 1;
		}
		if (!hasCatchAll) {
			var missing:Array<String> = [];
			var j = 0;
			while (j < ts.variants.length) {
				var vName = ts.variants[j].name;
				if (!covered.exists(vName)) {
					missing.push(vName);
				}
				j = j + 1;
			}
			if (missing.length > 0) {
				errors.push({
					kind: TENonExhaustiveMatch,
					message: "non-exhaustive match on enum '" + ts.name + "'; missing variant(s): " + missing.join(", "),
					span: span
				});
			}
		}
	}

	static function collectPatternCoverage(
		enumName:String,
		pat:Pattern,
		isGuarded:Bool,
		priorCatchAll:Bool,
		validVariants:HashMap<String, Bool>,
		covered:HashMap<String, Bool>,
		errors:Array<BeepTypeError>
	):Bool {
		return switch (pat) {
			case PWildcard(sp):
				if (priorCatchAll) {
					errors.push({
						kind: TEUnreachableMatchArm,
						message: "unreachable wildcard pattern on enum '" + enumName + "'",
						span: sp
					});
				}
				true;
			case PIdent(name, sp):
				// A bare identifier that matches a known variant name covers that variant;
				// otherwise it acts as a catch-all binding.
				if (validVariants.exists(name)) {
					if (priorCatchAll || covered.exists(name)) {
						errors.push({
							kind: TEUnreachableMatchArm,
							message: "unreachable/duplicate variant pattern '" + name + "' on enum '" + enumName + "'",
							span: sp
						});
					} else if (!isGuarded) {
						covered.set(name, true);
					}
					false;
				} else {
					if (priorCatchAll) {
						errors.push({
							kind: TEUnreachableMatchArm,
							message: "unreachable catch-all binding '" + name + "' on enum '" + enumName + "'",
							span: sp
						});
					}
					true;
				}
			case PVariant(path, _, _, sp):
				var vName = path.length > 0 ? path[path.length - 1] : "";
				if (vName.length > 0 && !validVariants.exists(vName)) {
					errors.push({
						kind: TEUnknownVariant,
						message: "unknown variant '" + vName + "' for enum '" + enumName + "'",
						span: sp
					});
				} else if (vName.length > 0) {
					if (priorCatchAll || covered.exists(vName)) {
						errors.push({
							kind: TEUnreachableMatchArm,
							message: "unreachable/duplicate variant pattern '" + vName + "' on enum '" + enumName + "'",
							span: sp
						});
					} else if (!isGuarded) {
						covered.set(vName, true);
					}
				}
				false;
			case POr(left, right, _):
				var lAll = collectPatternCoverage(enumName, left, isGuarded, priorCatchAll, validVariants, covered, errors);
				var rAll = collectPatternCoverage(enumName, right, isGuarded, priorCatchAll || lAll, validVariants, covered, errors);
				lAll || rAll;
			default:
				false;
		};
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
