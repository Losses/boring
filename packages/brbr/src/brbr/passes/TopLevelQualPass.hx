package brbr.passes;

import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrVar;
import bir.IrTypes.FloatRole;
import bir.IrTypes.UseMode;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst.TTarget;

/**
 * Normalizes same-module `CKTopLevel` static references (`Module.TOP_VAR`, `Module.topFn`)
 * into unqualified `ELocal(fieldName)` references using `SymbolOwnershipTable`.
 *
 * Keeps TS / Kotlin / Swift / Dart backends free of duplicate `CKTopLevel` qualifier stripping.
 */
class TopLevelQualPass {
	public static var lastStrippedCount:Int = 0;

	public static function run(view:IrView, ctx:CompileContext):Void {
		var ownership = SymbolOwnershipTable.buildFromIrView(view, TTRust);
		var nextId = 800000;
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
				switch (node.kind) {
					case ETypeExpr("Console.log" | "std.Console.log"):
						return {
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
					case EField(target, fieldName, true) if (topClassFullNames.length > 0):
						switch (ExprNorm.stripWrap(target).kind) {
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

			function rewriteField(field:IrField):IrField {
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

			function rewriteFields(fields:Array<IrField>):Array<IrField> {
				var fi = 0;
				while (fi < fields.length) {
					fields[fi] = rewriteField(fields[fi]);
					fi = fi + 1;
				}
				return fields;
			}

			di = 0;
			while (di < mod.decls.length) {
				mod.decls[di] = switch (mod.decls[di]) {
					case IDClass(d):
						if (d.ctor != null) {
							d.ctor = rewriteField(d.ctor);
						}
						d.fields = rewriteFields(d.fields);
						d.statics = rewriteFields(d.statics);
						IDClass(d);
					case IDInterface(d):
						if (d.ctor != null) {
							d.ctor = rewriteField(d.ctor);
						}
						d.fields = rewriteFields(d.fields);
						d.statics = rewriteFields(d.statics);
						IDInterface(d);
					case IDAbstract(d):
						d.fields = rewriteFields(d.fields);
						d.statics = rewriteFields(d.statics);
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
}
