package brbr.passes;

import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrVar;
import bir.IrModule.IrProgram;
import bir.IrTypes.FloatRole;
import bir.IrTypes.UseMode;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.pipeline.SymbolOwnershipTable;

/**
 * Normalizes same-module `CKTopLevel` static references (`Module.TOP_VAR`, `Module.topFn`)
 * into unqualified `ELocal(fieldName)` references using `SymbolOwnershipTable`, and
 * normalizes `Console.log` standard library symbol references as a dedicated step.
 *
 * Keeps TS / Kotlin / Swift / Dart backends free of duplicate `CKTopLevel` qualifier stripping.
 */
class TopLevelQualPass {
	public static var lastStrippedCount:Int = 0;

	public static function run(view:IrView, ctx:CompileContext):Void {
		var target = CompileContext.resolveTarget(ctx != null && ctx.target != null ? ctx.target.targetName : "ts");
		var ownership = SymbolOwnershipTable.buildFromIrView(view, target);
		var nextId = scanMaxVarId(view.program) + 1;
		var stripped = 0;

		var mi = 0;
		while (mi < view.program.modules.length) {
			var mod = view.program.modules[mi];
			var topClassNames:Array<String> = [];
			var topClassFullNames:Array<String> = [];
			var topFieldMutable = new Map<String, Bool>();
			var canonicalTopVars = new Map<String, IrVar>();
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(cls) if (cls.classKind == CKTopLevel):
						topClassFullNames.push(cls.fullName);
						topClassNames.push(cls.name);
						for (sf in cls.statics) {
							var isMut = switch (sf.kind) {
								case IFKVar(isFinal, isConst): !isFinal && !isConst && !sf.isFinal;
								case IFKMethod(_): false;
							};
							topFieldMutable.set(cls.fullName + "." + sf.name, isMut);
						}
					case _:
				}
				di = di + 1;
			}

			function getCanonicalTopVar(ownerFull:String, fieldName:String, node:IrExpr):IrVar {
				var key = ownerFull + "." + fieldName;
				if (canonicalTopVars.exists(key)) {
					return canonicalTopVars.get(key);
				}
				var isMut = topFieldMutable.exists(key) ? topFieldMutable.get(key) : false;
				var v:IrVar = {
					id: nextId,
					name: fieldName,
					ty: node.ty,
					isMutable: isMut,
					isInout: false,
					isCaptured: false,
					floatRole: FRNone,
					useMode: isMut ? UMReadWrite : UMRead,
					span: node.span
				};
				nextId = nextId + 1;
				canonicalTopVars.set(key, v);
				return v;
			}

			function matchingTopClass(typeName:String):Null<String> {
				var ti = 0;
				while (ti < topClassFullNames.length) {
					if (typeName == topClassFullNames[ti] || typeName == topClassNames[ti]) {
						return topClassFullNames[ti];
					}
					ti = ti + 1;
				}
				return null;
			}

			function isTopLevelMember(ownerFull:String, fieldName:String):Bool {
				var full = ownerFull + "." + fieldName;
				return ownership.isTopLevelVar(full) || ownership.isTopLevelFunc(full);
			}

			var scopeDepth = new Map<String, Int>();

			function pushName(name:String):Void {
				if (name == null || name.length == 0) return;
				var prev = scopeDepth.exists(name) ? scopeDepth.get(name) : 0;
				scopeDepth.set(name, prev + 1);
			}

			function popName(name:String):Void {
				if (name == null || name.length == 0) return;
				var prev = scopeDepth.exists(name) ? scopeDepth.get(name) : 0;
				if (prev <= 1) {
					scopeDepth.remove(name);
				} else {
					scopeDepth.set(name, prev - 1);
				}
			}

			function isShadowed(name:String):Bool {
				return scopeDepth.exists(name) && scopeDepth.get(name) > 0;
			}

			function rewrite(node:IrExpr):IrExpr {
				var stdNormalized = normalizeStdlibSymbol(node);
				if (stdNormalized != null) {
					return stdNormalized;
				}
				switch (node.kind) {
					case EBinOp(op, l, r) if (op.match(BOAssign) || op.match(BOAssignOp(_))):
						var l2 = rewrite(l);
						var r2 = rewrite(r);
						switch (l2.kind) {
							case ELocal(_) if (l2.useMode == UMRead):
								l2 = {
									kind: l2.kind,
									ty: l2.ty,
									span: l2.span,
									floatRole: l2.floatRole,
									useMode: UMWrite
								};
							case _:
						}
						return {
							kind: EBinOp(op, l2, r2),
							ty: node.ty,
							span: node.span,
							floatRole: node.floatRole,
							useMode: node.useMode
						};
					case EField(targetExpr, fieldName, true) if (topClassFullNames.length > 0):
						switch (ExprNorm.stripWrap(targetExpr).kind) {
							case ETypeExpr(tn):
								var ownerFull = matchingTopClass(tn);
								if (ownerFull != null && isTopLevelMember(ownerFull, fieldName) && !isShadowed(fieldName)) {
									var v = getCanonicalTopVar(ownerFull, fieldName, node);
									stripped = stripped + 1;
									return {
										kind: ELocal(v),
										ty: node.ty,
										span: node.span,
										floatRole: node.floatRole,
										useMode: node.useMode
									};
								}
							case _:
						}
					case EVar(v, init):
						var init2 = init;
						if (init != null) {
							pushName(v.name);
							init2 = rewrite(init);
							popName(v.name);
						}
						return {
							kind: EVar(v, init2),
							ty: node.ty,
							span: node.span,
							floatRole: node.floatRole,
							useMode: node.useMode
						};
					case EBlock(stmts):
						var declared:Array<String> = [];
						var out:Array<IrExpr> = [];
						var si = 0;
						while (si < stmts.length) {
							var s = rewrite(stmts[si]);
							out.push(s);
							switch (s.kind) {
								case EVar(v, _):
									pushName(v.name);
									declared.push(v.name);
								case _:
							}
							si = si + 1;
						}
						var di2 = declared.length - 1;
						while (di2 >= 0) {
							popName(declared[di2]);
							di2 = di2 - 1;
						}
						return {
							kind: EBlock(out),
							ty: node.ty,
							span: node.span,
							floatRole: node.floatRole,
							useMode: node.useMode
						};
					case ERangeFor(iterVar, startExpr, endExpr, body):
						var s2 = rewrite(startExpr);
						var e2 = rewrite(endExpr);
						pushName(iterVar.name);
						var b2 = rewrite(body);
						popName(iterVar.name);
						return {
							kind: ERangeFor(iterVar, s2, e2, b2),
							ty: node.ty,
							span: node.span,
							floatRole: node.floatRole,
							useMode: node.useMode
						};
					case ETry(body, catches):
						var b2 = rewrite(body);
						var outCatches = [];
						for (ct in catches) {
							pushName(ct.local.name);
							var cb2 = rewrite(ct.body);
							popName(ct.local.name);
							outCatches.push({local: ct.local, body: cb2, span: ct.span});
						}
						return {
							kind: ETry(b2, outCatches),
							ty: node.ty,
							span: node.span,
							floatRole: node.floatRole,
							useMode: node.useMode
						};
					case EFunction(fn):
						var ai = 0;
						while (ai < fn.args.length) {
							if (fn.args[ai].defaultExpr != null) {
								fn.args[ai].defaultExpr = rewrite(fn.args[ai].defaultExpr);
							}
							ai = ai + 1;
						}
						for (a in fn.args) pushName(a.name);
						var b2 = fn.body != null ? rewrite(fn.body) : null;
						for (a in fn.args) popName(a.name);
						return {
							kind: EFunction({
								args: fn.args,
								retTy: fn.retTy,
								body: b2,
								span: fn.span,
								resultEscape: fn.resultEscape,
								flowFrame: fn.flowFrame,
								deferStack: fn.deferStack
							}),
							ty: node.ty,
							span: node.span,
							floatRole: node.floatRole,
							useMode: node.useMode
						};
					case _:
				}
				return ExprNorm.mapChildren(node, rewrite);
			}

			var rewriteFieldScoped = function(field:IrField):IrField {
				if (field.init != null) {
					field.init = rewrite(field.init);
				}
				switch (field.kind) {
					case IFKVar(_, _):
					case IFKMethod(func):
						var ai = 0;
						while (ai < func.args.length) {
							if (func.args[ai].defaultExpr != null) {
								func.args[ai].defaultExpr = rewrite(func.args[ai].defaultExpr);
							}
							ai = ai + 1;
						}
						if (func.body != null) {
							for (a in func.args) pushName(a.name);
							func.body = rewrite(func.body);
							for (a in func.args) popName(a.name);
						}
						field.kind = IFKMethod(func);
				}
				return field;
			};

			var rewriteFieldsScoped = function(fields:Array<IrField>):Array<IrField> {
				var fi = 0;
				while (fi < fields.length) {
					fields[fi] = rewriteFieldScoped(fields[fi]);
					fi = fi + 1;
				}
				return fields;
			};

			di = 0;
			while (di < mod.decls.length) {
				mod.decls[di] = switch (mod.decls[di]) {
					case IDClass(d):
						if (d.ctor != null) {
							d.ctor = rewriteFieldScoped(d.ctor);
						}
						d.fields = rewriteFieldsScoped(d.fields);
						d.statics = rewriteFieldsScoped(d.statics);
						IDClass(d);
					case IDInterface(d):
						if (d.ctor != null) {
							d.ctor = rewriteFieldScoped(d.ctor);
						}
						d.fields = rewriteFieldsScoped(d.fields);
						d.statics = rewriteFieldsScoped(d.statics);
						IDInterface(d);
					case IDAbstract(d):
						d.fields = rewriteFieldsScoped(d.fields);
						d.statics = rewriteFieldsScoped(d.statics);
						IDAbstract(d);
					case other:
						other;
				};
				di = di + 1;
			}
			mi = mi + 1;
		}
		lastStrippedCount = stripped;
	}

	/**
	 * Normalizes bare or qualified `Console.log` type expressions into a static
	 * `std.Console.log` field access node.
	 */
	public static function normalizeStdlibSymbol(node:IrExpr):Null<IrExpr> {
		return switch (node.kind) {
			case ETypeExpr("Console.log" | "std.Console.log"):
				{
					kind: EField({
						kind: ETypeExpr("std.Console"),
						ty: bir.IrTypes.IrType.TClass("std.Console", []),
						span: node.span,
						floatRole: FRNone,
						useMode: UMRead
					}, "log", true),
					ty: node.ty,
					span: node.span,
					floatRole: node.floatRole,
					useMode: node.useMode
				};
			case _:
				null;
		};
	}

	static function rewriteField(field:IrField, rewrite:IrExpr->IrExpr):IrField {
		if (field.init != null) {
			field.init = rewrite(field.init);
		}
		switch (field.kind) {
			case IFKVar(_, _):
			case IFKMethod(func):
				var ai = 0;
				while (ai < func.args.length) {
					if (func.args[ai].defaultExpr != null) {
						func.args[ai].defaultExpr = rewrite(func.args[ai].defaultExpr);
					}
					ai = ai + 1;
				}
				if (func.body != null) {
					func.body = rewrite(func.body);
				}
				field.kind = IFKMethod(func);
		}
		return field;
	}

	static function rewriteFields(fields:Array<IrField>, rewrite:IrExpr->IrExpr):Array<IrField> {
		var fi = 0;
		while (fi < fields.length) {
			fields[fi] = rewriteField(fields[fi], rewrite);
			fi = fi + 1;
		}
		return fields;
	}

	static function scanMaxVarId(program:IrProgram):Int {
		var maxId = 0;
		function bumpVar(v:IrVar):Void {
			if (v != null && v.id > maxId) maxId = v.id;
		}
		function visitExpr(e:IrExpr):IrExpr {
			if (e == null) return e;
			switch (e.kind) {
				case ELocal(v):
					bumpVar(v);
				case EVar(v, _):
					bumpVar(v);
				case ERangeFor(v, _, _, _):
					bumpVar(v);
				case ETry(_, catches):
					for (c in catches) bumpVar(c.local);
				case EFunction(fn):
					for (a in fn.args) bumpVar(a);
				case _:
			}
			return ExprNorm.mapChildren(e, visitExpr);
		}
		function visitField(f:IrField):Void {
			if (f.init != null) visitExpr(f.init);
			switch (f.kind) {
				case IFKMethod(func):
					for (a in func.args) bumpVar(a);
					if (func.body != null) visitExpr(func.body);
				case IFKVar(_, _):
			}
		}
		for (mod in program.modules) {
			for (decl in mod.decls) {
				switch (decl) {
					case IDClass(cls):
						if (cls.ctor != null) visitField(cls.ctor);
						for (f in cls.fields) visitField(f);
						for (f in cls.statics) visitField(f);
					case IDInterface(iface):
						if (iface.ctor != null) visitField(iface.ctor);
						for (f in iface.fields) visitField(f);
						for (f in iface.statics) visitField(f);
					case IDAbstract(abs):
						for (f in abs.fields) visitField(f);
						for (f in abs.statics) visitField(f);
					case _:
				}
			}
		}
		return maxId;
	}
}
