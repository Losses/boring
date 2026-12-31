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
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(cls) if (cls.classKind == CKTopLevel):
						topClassFullNames.push(cls.fullName);
						topClassNames.push(cls.name);
					case _:
				}
				di = di + 1;
			}

			var ownerFull = topClassFullNames.length > 0 ? topClassFullNames[0] : "";

			function matchesTopClass(typeName:String):Bool {
				var ti = 0;
				while (ti < topClassFullNames.length) {
					if (typeName == topClassFullNames[ti] || typeName == topClassNames[ti]) {
						return true;
					}
					ti = ti + 1;
				}
				return false;
			}

			function isTopLevelMember(fieldName:String):Bool {
				if (ownerFull.length == 0) return false;
				var full = ownerFull + "." + fieldName;
				return ownership.isTopLevelVar(full) || ownership.isTopLevelFunc(full);
			}

			function rewrite(node:IrExpr):IrExpr {
				var stdNormalized = normalizeStdlibSymbol(node);
				if (stdNormalized != null) {
					return stdNormalized;
				}
				switch (node.kind) {
					case EField(targetExpr, fieldName, true) if (topClassFullNames.length > 0):
						switch (ExprNorm.stripWrap(targetExpr).kind) {
							case ETypeExpr(tn) if (matchesTopClass(tn) && isTopLevelMember(fieldName)):
								var v:IrVar = {
									id: nextId,
									name: fieldName,
									ty: node.ty,
									isMutable: false,
									isInout: false,
									isCaptured: false,
									floatRole: FRNone,
									useMode: UMRead,
									span: node.span
								};
								nextId = nextId + 1;
								stripped = stripped + 1;
								return {
									kind: ELocal(v),
									ty: node.ty,
									span: node.span,
									floatRole: node.floatRole,
									useMode: node.useMode
								};
							case _:
						}
					case _:
				}
				return ExprNorm.mapChildren(node, rewrite);
			}

			di = 0;
			while (di < mod.decls.length) {
				mod.decls[di] = switch (mod.decls[di]) {
					case IDClass(d):
						if (d.ctor != null) {
							d.ctor = rewriteField(d.ctor, rewrite);
						}
						d.fields = rewriteFields(d.fields, rewrite);
						d.statics = rewriteFields(d.statics, rewrite);
						IDClass(d);
					case IDInterface(d):
						if (d.ctor != null) {
							d.ctor = rewriteField(d.ctor, rewrite);
						}
						d.fields = rewriteFields(d.fields, rewrite);
						d.statics = rewriteFields(d.statics, rewrite);
						IDInterface(d);
					case IDAbstract(d):
						d.fields = rewriteFields(d.fields, rewrite);
						d.statics = rewriteFields(d.statics, rewrite);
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
				if (func.body != null) {
					func.body = rewrite(func.body);
					field.kind = IFKMethod(func);
				}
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
