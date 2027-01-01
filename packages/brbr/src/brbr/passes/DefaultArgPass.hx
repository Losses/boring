package brbr.passes;

import bir.IrAst.IrConst;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrTypeDecl;
import bir.IrAst.IrSpan;
import bir.IrModule.IrProgram;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import bir.IrTypes.UseMode;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;

/**
 * Compile-time constant default argument value (zero `Dynamic`, zero `haxe.macro.*`).
 */
enum DefaultArgValue {
	DAVInt(v:Int);
	DAVFloat(s:String);
	DAVString(s:String);
	DAVBool(b:Bool);
	DAVNull;
	DAVEnum(enumFullName:String, ctorName:String, ty:IrType);
}

/**
 * One registered method/function default-argument signature.
 */
typedef DefaultArgEntry = {
	classFullName:String,
	fieldName:String,
	defaults:Array<Null<DefaultArgValue>>,
	?paramTypes:Array<IrType>
}

typedef NameCountEntry = {
	name:String,
	count:Int
}

/**
 * Default argument expansion pass over `bir.IrExpr` and `bir.IrSymtab`.
 *
 * Migrated from `packages/compiler/DefaultArgExpander.hx` with zero
 * `haxe.macro.*`, zero `Dynamic`, zero `Reflect.`, and zero `haxe.ds.Map`.
 */
class DefaultArgPass {
	public final entries:Array<DefaultArgEntry>;
	public final nameCounts:Array<NameCountEntry>;
	public var expandedCount:Int;

	public function new() {
		this.entries = [];
		this.nameCounts = [];
		this.expandedCount = 0;
	}

	public static var lastPass:Null<DefaultArgPass> = null;

	public static function run(view:IrView, ctx:CompileContext):Void {
		var pass = new DefaultArgPass();
		pass.registerFromProgram(view.program);
		view.program = pass.expandProgramReturning(view.program, view.symtab);
		lastPass = pass;
	}

	/**
	 * Registers trailing default values for `classFullName.fieldName`.
	 * Replacing an existing key updates its defaults without inflating `nameCounts`.
	 */
	public function registerMethod(classFullName:String, fieldName:String, defaults:Array<Null<DefaultArgValue>>, ?paramTypes:Array<IrType>):Void {
		var hasAny = false;
		var i = 0;
		while (i < defaults.length) {
			if (defaults[i] != null) {
				hasAny = true;
				break;
			}
			i = i + 1;
		}
		if (!hasAny) {
			return;
		}
		var pTypesCopy = paramTypes != null ? paramTypes.copy() : null;
		var idx = 0;
		while (idx < entries.length) {
			if (entries[idx].classFullName == classFullName && entries[idx].fieldName == fieldName) {
				entries[idx].defaults = defaults.copy();
				entries[idx].paramTypes = pTypesCopy;
				return;
			}
			idx = idx + 1;
		}
		entries.push({
			classFullName: classFullName,
			fieldName: fieldName,
			defaults: defaults.copy(),
			paramTypes: pTypesCopy
		});
		incrementNameCount(fieldName);
	}

	/**
	 * Scans a `bir.IrProgram` for `@:defaultArgs` metadata entries on methods
	 * (each param formatted as `argIndex=kind:value`, e.g. `1=int:42`, `2=bool:true`,
	 * `2=str:hi`, `2=float:1.5`, `2=null:`).
	 */
	public function registerFromProgram(program:IrProgram):Void {
		var mi = 0;
		while (mi < program.modules.length) {
			var decls = program.modules[mi].decls;
			var di = 0;
			while (di < decls.length) {
				switch (decls[di]) {
					case IDClass(d) | IDInterface(d):
						if (d.ctor != null) {
							registerFieldMeta(d.fullName, d.ctor);
						}
						registerFieldListMeta(d.fullName, d.fields);
						registerFieldListMeta(d.fullName, d.statics);
					case IDAbstract(d):
						registerFieldListMeta(d.fullName, d.fields);
						registerFieldListMeta(d.fullName, d.statics);
					case IDEnum(_) | IDTypedef(_):
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
	}

	function registerFieldListMeta(ownerFullName:String, fields:Array<IrField>):Void {
		var i = 0;
		while (i < fields.length) {
			registerFieldMeta(ownerFullName, fields[i]);
			i = i + 1;
		}
	}

	function registerFieldMeta(ownerFullName:String, field:IrField):Void {
		var func = switch (field.kind) {
			case IFKMethod(f): f;
			case IFKVar(_, _): null;
		};
		if (func == null) {
			return;
		}
		var meta = IrView.findMeta(field.meta, ":defaultArgs");
		if (meta == null || meta.params.length == 0) {
			return;
		}
		var defaults:Array<Null<DefaultArgValue>> = [];
		var paramTypes:Array<IrType> = [];
		var ai = 0;
		while (ai < func.args.length) {
			defaults.push(null);
			paramTypes.push(func.args[ai].ty);
			ai = ai + 1;
		}
		var pi = 0;
		while (pi < meta.params.length) {
			var spec = meta.params[pi];
			var eqIdx = spec.indexOf("=");
			if (eqIdx > 0) {
				var idxParsed = Std.parseInt(spec.substr(0, eqIdx));
				var rhs = spec.substr(eqIdx + 1);
				if (idxParsed != null && idxParsed >= 0 && idxParsed < defaults.length) {
					defaults[idxParsed] = parseDefaultSpec(rhs);
				}
			}
			pi = pi + 1;
		}
		registerMethod(ownerFullName, field.name, defaults, paramTypes);
	}

	public static function parseDefaultSpec(spec:String):Null<DefaultArgValue> {
		var colonIdx = spec.indexOf(":");
		if (colonIdx < 0) {
			return null;
		}
		var kind = spec.substr(0, colonIdx);
		var payload = spec.substr(colonIdx + 1);
		return switch (kind) {
			case "int":
				var v = Std.parseInt(payload);
				v != null ? DAVInt(v) : null;
			case "float":
				DAVFloat(payload);
			case "str":
				DAVString(payload);
			case "bool":
				DAVBool(payload == "true");
			case "null":
				DAVNull;
			case "enum":
				var dot = payload.lastIndexOf(".");
				if (dot > 0 && dot + 1 < payload.length) {
					var enumFullName = payload.substr(0, dot);
					var ctorName = payload.substr(dot + 1);
					DAVEnum(enumFullName, ctorName, IrType.TEnum(enumFullName, []));
				} else {
					null;
				}
			case _:
				null;
		};
	}

	public function findEntry(classFullName:String, fieldName:String):Null<DefaultArgEntry> {
		var i = 0;
		while (i < entries.length) {
			if (entries[i].classFullName == classFullName && entries[i].fieldName == fieldName) {
				return entries[i];
			}
			i = i + 1;
		}
		return null;
	}

	public function findDefaults(classFullName:String, fieldName:String):Null<Array<Null<DefaultArgValue>>> {
		var entry = findEntry(classFullName, fieldName);
		return entry != null ? entry.defaults : null;
	}

	public function expandProgram(program:IrProgram, symtab:IrSymtab):Int {
		expandProgramReturning(program, symtab);
		return expandedCount;
	}

	public function expandProgramReturning(program:IrProgram, symtab:IrSymtab):IrProgram {
		var mi = 0;
		while (mi < program.modules.length) {
			var di = 0;
			while (di < program.modules[mi].decls.length) {
				var updated = switch (program.modules[mi].decls[di]) {
					case IDClass(d):
						if (d.ctor != null) {
							d.ctor = expandField(d.ctor, symtab);
						}
						d.fields = expandFields(d.fields, symtab);
						d.statics = expandFields(d.statics, symtab);
						IDClass(d);
					case IDInterface(d):
						if (d.ctor != null) {
							d.ctor = expandField(d.ctor, symtab);
						}
						d.fields = expandFields(d.fields, symtab);
						d.statics = expandFields(d.statics, symtab);
						IDInterface(d);
					case IDAbstract(d):
						d.fields = expandFields(d.fields, symtab);
						d.statics = expandFields(d.statics, symtab);
						IDAbstract(d);
					case other:
						other;
				};
				program.modules[mi].decls[di] = updated;
				di = di + 1;
			}
			mi = mi + 1;
		}
		return program;
	}

	function expandFields(fields:Array<IrField>, symtab:IrSymtab):Array<IrField> {
		var i = 0;
		while (i < fields.length) {
			fields[i] = expandField(fields[i], symtab);
			i = i + 1;
		}
		return fields;
	}

	function expandField(field:IrField, symtab:IrSymtab):IrField {
		if (field.init != null) {
			field.init = expandExpr(field.init, symtab);
		}
		switch (field.kind) {
			case IFKVar(_, _):
			case IFKMethod(func):
				if (func.body != null) {
					func.body = expandExpr(func.body, symtab);
					field.kind = IFKMethod(func);
				}
		}
		return field;
	}

	static function collectAssignedLocalIds(e:IrExpr, out:Array<Int>):Void {
		if (e == null) {
			return;
		}
		switch (e.kind) {
			case EBinOp(BOAssign, lhs, rhs) | EBinOp(BOAssignOp(_), lhs, rhs):
				switch (ExprNorm.stripWrap(lhs).kind) {
					case ELocal(v):
						if (out.indexOf(v.id) < 0) {
							out.push(v.id);
						}
					case _:
				}
				collectAssignedLocalIds(lhs, out);
				collectAssignedLocalIds(rhs, out);
			case EFunction(_):
				return;
			case _:
				ExprNorm.mapChildren(e, function(child) {
					collectAssignedLocalIds(child, out);
					return child;
				});
		}
	}

	static function cloneIrExpr(e:IrExpr):IrExpr {
		var mapped = ExprNorm.mapChildren(e, cloneIrExpr);
		return {
			kind: mapped.kind,
			ty: mapped.ty,
			span: mapped.span,
			floatRole: mapped.floatRole,
			useMode: mapped.useMode
		};
	}

	public function expandExpr(e:IrExpr, symtab:IrSymtab):IrExpr {
		var localDefaults:Array<{varId:Int, defaults:Array<Null<IrExpr>>}> = [];
		function findLocalDefaults(varId:Int):Null<Array<Null<IrExpr>>> {
			var i = localDefaults.length - 1;
			while (i >= 0) {
				if (localDefaults[i].varId == varId) {
					return localDefaults[i].defaults;
				}
				i = i - 1;
			}
			return null;
		}
		function removeLocalDefaults(varId:Int):Void {
			var i = localDefaults.length - 1;
			while (i >= 0) {
				if (localDefaults[i].varId == varId) {
					localDefaults.splice(i, 1);
				}
				i = i - 1;
			}
		}
		function intersectDefaults(
			base:Array<{varId:Int, defaults:Array<Null<IrExpr>>}>,
			other:Array<{varId:Int, defaults:Array<Null<IrExpr>>}>
		):Array<{varId:Int, defaults:Array<Null<IrExpr>>}> {
			var kept:Array<{varId:Int, defaults:Array<Null<IrExpr>>}> = [];
			var bi = 0;
			while (bi < base.length) {
				var entry = base[bi];
				var matched = false;
				var oi = other.length - 1;
				while (oi >= 0) {
					if (other[oi].varId == entry.varId) {
						matched = other[oi].defaults == entry.defaults;
						break;
					}
					oi = oi - 1;
				}
				if (matched) {
					kept.push(entry);
				}
				bi = bi + 1;
			}
			return kept;
		}
		function recordFnDefaults(varId:Int, rhs:IrExpr):Void {
			switch (ExprNorm.stripWrap(rhs).kind) {
				case EFunction(fn):
					var defs:Array<Null<IrExpr>> = [];
					var anyDef = false;
					var ai = 0;
					while (ai < fn.args.length) {
						var d = fn.args[ai].defaultExpr;
						defs.push(d);
						if (d != null) anyDef = true;
						ai = ai + 1;
					}
					if (anyDef) {
						localDefaults.push({varId: varId, defaults: defs});
					}
				case _:
			}
		}
		function rewrite(node:IrExpr):IrExpr {
			switch (node.kind) {
				case EBinOp(BOAssign, lhs, rhs):
					var lhs2 = rewrite(lhs);
					var rhs2 = rewrite(rhs);
					switch (ExprNorm.stripWrap(lhs2).kind) {
						case ELocal(v):
							removeLocalDefaults(v.id);
							recordFnDefaults(v.id, rhs2);
						case _:
					}
					return ExprNorm.cloneExpr(node, EBinOp(BOAssign, lhs2, rhs2));
				case EIf(cond, thenBranch, elseBranch):
					var cond2 = rewrite(cond);
					var base = localDefaults.copy();
					localDefaults = base.copy();
					var then2 = rewrite(thenBranch);
					var afterThen = localDefaults;
					var else2:Null<IrExpr> = null;
					var merged = intersectDefaults(base, afterThen);
					if (elseBranch != null) {
						localDefaults = base.copy();
						else2 = rewrite(elseBranch);
						merged = intersectDefaults(merged, localDefaults);
					}
					localDefaults = merged;
					return ExprNorm.cloneExpr(node, EIf(cond2, then2, else2));
				case ESwitch(subj, cases, def, isExhaustive):
					var subj2 = rewrite(subj);
					var base = localDefaults.copy();
					var merged = base.copy();
					var newCases = [];
					var ci = 0;
					while (ci < cases.length) {
						var cs = cases[ci];
						var newVals = [];
						var vi = 0;
						while (vi < cs.values.length) {
							localDefaults = base.copy();
							newVals.push(rewrite(cs.values[vi]));
							vi = vi + 1;
						}
						localDefaults = base.copy();
						var body2 = rewrite(cs.body);
						merged = intersectDefaults(merged, localDefaults);
						newCases.push({
							values: newVals,
							body: body2,
							span: cs.span
						});
						ci = ci + 1;
					}
					var def2:Null<IrExpr> = null;
					if (def != null) {
						localDefaults = base.copy();
						def2 = rewrite(def);
						merged = intersectDefaults(merged, localDefaults);
					}
					localDefaults = merged;
					return ExprNorm.cloneExpr(node, ESwitch(subj2, newCases, def2, isExhaustive));
				case ETry(body, catches):
					var base = localDefaults.copy();
					localDefaults = base.copy();
					var body2 = rewrite(body);
					var merged = intersectDefaults(base, localDefaults);
					var newCatches = [];
					var ti = 0;
					while (ti < catches.length) {
						var ct = catches[ti];
						localDefaults = base.copy();
						var cbody2 = rewrite(ct.body);
						merged = intersectDefaults(merged, localDefaults);
						newCatches.push({
							local: ct.local,
							body: cbody2,
							span: ct.span
						});
						ti = ti + 1;
					}
					localDefaults = merged;
					return ExprNorm.cloneExpr(node, ETry(body2, newCatches));
				case EWhile(cond, body, isDoWhile):
					var assignedInLoop:Array<Int> = [];
					collectAssignedLocalIds(cond, assignedInLoop);
					collectAssignedLocalIds(body, assignedInLoop);
					for (id in assignedInLoop) {
						removeLocalDefaults(id);
					}
					var base = localDefaults.copy();
					var cond2 = rewrite(cond);
					localDefaults = base.copy();
					var body2 = rewrite(body);
					localDefaults = intersectDefaults(base, localDefaults);
					return ExprNorm.cloneExpr(node, EWhile(cond2, body2, isDoWhile));
				case ERangeFor(idx, start, end, body):
					var start2 = rewrite(start);
					var end2 = rewrite(end);
					var assignedInBody:Array<Int> = [];
					collectAssignedLocalIds(body, assignedInBody);
					for (id in assignedInBody) {
						removeLocalDefaults(id);
					}
					var base = localDefaults.copy();
					localDefaults = base.copy();
					var body2 = rewrite(body);
					localDefaults = intersectDefaults(base, localDefaults);
					return ExprNorm.cloneExpr(node, ERangeFor(idx, start2, end2, body2));
				case EFunction(fn):
					var saved = localDefaults.copy();
					var newArgs = fn.args.copy();
					var ai = 0;
					while (ai < fn.args.length) {
						var a = fn.args[ai];
						if (a.defaultExpr != null) {
							localDefaults = saved.copy();
							var def2 = rewrite(a.defaultExpr);
							newArgs[ai] = {
								id: a.id,
								name: a.name,
								ty: a.ty,
								isMutable: a.isMutable,
								isInout: a.isInout,
								isCaptured: a.isCaptured,
								floatRole: a.floatRole,
								useMode: a.useMode,
								span: a.span,
								isOptional: a.isOptional,
								defaultExpr: def2,
								ownership: a.ownership,
								nonEscapingMut: a.nonEscapingMut
							};
						}
						ai = ai + 1;
					}
					localDefaults = saved.copy();
					var body2:Null<IrExpr> = fn.body != null ? rewrite(fn.body) : null;
					localDefaults = saved;
					return ExprNorm.cloneExpr(node, EFunction({
						args: newArgs,
						retTy: fn.retTy,
						body: body2,
						resultEscape: fn.resultEscape,
						flowFrame: fn.flowFrame,
						deferStack: fn.deferStack,
						span: fn.span
					}));
				case EVar(v, init) if (init != null):
					var init2 = rewrite(init);
					removeLocalDefaults(v.id);
					recordFnDefaults(v.id, init2);
					return ExprNorm.cloneExpr(node, EVar(v, init2));
				case _:
			}
			var mapped = ExprNorm.mapChildren(node, rewrite);
			return switch (mapped.kind) {
				case ECall(callee, args):
					var localDefs:Null<Array<Null<IrExpr>>> = switch (ExprNorm.stripWrap(callee).kind) {
						case ELocal(v): findLocalDefaults(v.id);
						case _: null;
					};
					if (localDefs != null && args.length < localDefs.length) {
						var filled = args.copy();
						var added = false;
						var i = args.length;
						while (i < localDefs.length) {
							var d = localDefs[i];
							if (d == null) break;
							filled.push(cloneIrExpr(d));
							added = true;
							i = i + 1;
						}
						if (added) {
							expandedCount = expandedCount + 1;
							return ExprNorm.cloneExpr(mapped, ECall(callee, filled));
						}
					}
					var entry = resolveCalleeEntry(callee, symtab);
					if (entry == null || args.length >= entry.defaults.length) {
						mapped;
					} else {
						var filled = args.copy();
						var added = false;
						var i = args.length;
						while (i < entry.defaults.length) {
							var d = entry.defaults[i];
							if (d == null) {
								break;
							}
							var pTy:Null<IrType> = (entry.paramTypes != null && i < entry.paramTypes.length) ? entry.paramTypes[i] : null;
							filled.push(materializeDefault(d, mapped.span, pTy));
							added = true;
							i = i + 1;
						}
						if (added) {
							expandedCount = expandedCount + 1;
							ExprNorm.cloneExpr(mapped, ECall(callee, filled));
						} else {
							mapped;
						}
					}
				case _:
					mapped;
			};
		}
		return rewrite(e);
	}

	function resolveCalleeEntry(callee:IrExpr, symtab:IrSymtab):Null<DefaultArgEntry> {
		return switch (ExprNorm.stripWrap(callee).kind) {
			case EField(target, fieldName, true):
				switch (ExprNorm.stripWrap(target).kind) {
					case ETypeExpr(fullName):
						findEntry(fullName, fieldName);
					case _:
						null;
				}
			case EField(target, fieldName, false):
				var ownerName = switch (IrQueries.follow(target.ty, symtab)) {
					case TClass(fullName, _): fullName;
					case TInterface(fullName, _): fullName;
					case TAbstract(fullName, _, _): fullName;
					case _: "";
				};
				if (ownerName.length > 0) {
					findEntry(ownerName, fieldName);
				} else {
					null;
				}
			case _:
				null;
		};
	}

	static function materializeDefault(val:DefaultArgValue, span:IrSpan, ?paramTy:Null<IrType>):IrExpr {
		return switch (val) {
			case DAVInt(v):
				{kind: EConst(ICInt(v)), ty: TInt(32), span: span, floatRole: FRNone, useMode: UMRead};
			case DAVFloat(s):
				{kind: EConst(ICFloat(s)), ty: TFloat(FRValue), span: span, floatRole: FRValue, useMode: UMRead};
			case DAVString(s):
				{kind: EConst(ICString(s)), ty: TString, span: span, floatRole: FRNone, useMode: UMRead};
			case DAVBool(b):
				{kind: EConst(ICBool(b)), ty: TBool, span: span, floatRole: FRNone, useMode: UMRead};
			case DAVNull:
				var nullTy = if (paramTy != null) {
					switch (paramTy) {
						case TNull(_): paramTy;
						case other: TNull(other);
					}
				} else {
					TNull(TError);
				};
				{kind: EConst(ICNull), ty: nullTy, span: span, floatRole: FRNone, useMode: UMRead};
			case DAVEnum(enumFullName, ctorName, ty):
				{
					kind: EField(
						{kind: ETypeExpr(enumFullName), ty: TTypeRef(ty), span: span, floatRole: FRNone, useMode: UMRead},
						ctorName,
						true
					),
					ty: ty,
					span: span,
					floatRole: FRNone,
					useMode: UMRead
				};
		};
	}

	function incrementNameCount(name:String):Void {
		var i = 0;
		while (i < nameCounts.length) {
			if (nameCounts[i].name == name) {
				nameCounts[i].count = nameCounts[i].count + 1;
				return;
			}
			i = i + 1;
		}
		nameCounts.push({name: name, count: 1});
	}

	function countForName(name:String):Int {
		var i = 0;
		while (i < nameCounts.length) {
			if (nameCounts[i].name == name) {
				return nameCounts[i].count;
			}
			i = i + 1;
		}
		return 0;
	}
}
