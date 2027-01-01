package brbr.passes;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrSpan;
import bir.IrModule.IrProgram;
import bir.IrQueries;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;

/**
 * Discovered `@:test` method entry collected directly from `bir.IrProgram`.
 */
typedef CollectedTest = {
	id:String,
	name:String,
	moduleName:String,
	className:String,
	fieldName:String,
	excluded:Bool,
	declOrder:Int,
	span:IrSpan
}

/**
 * Pure Boring `@:test` collector over `bir.IrProgram`.
 *
 * Migrated from `packages/compiler/TestCollector.hx` with zero `haxe.macro.*`,
 * zero `Dynamic`, zero `Reflect.`, and zero `haxe.ds.Map`.
 */
class TestCollectorPass {
	public static var lastCollected:Array<CollectedTest> = [];

	public static function run(view:IrView, ctx:CompileContext):Void {
		lastCollected = collect(view, ctx);
	}

	public static function collect(view:IrView, ctx:CompileContext):Array<CollectedTest> {
		var out:Array<CollectedTest> = [];
		var targetName = ctx.target.targetName;
		var mi = 0;
		while (mi < view.program.modules.length) {
			var mod = view.program.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(cls):
						collectFromClass(cls, mod.name, targetName, view, ctx, out);
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		sortTests(out);
		return out;
	}

	static function collectFromClass(
		cls:IrClassDecl,
		moduleName:String,
		targetName:String,
		view:IrView,
		ctx:CompileContext,
		out:Array<CollectedTest>
	):Void {
		var i = 0;
		while (i < cls.statics.length) {
			var field = cls.statics[i];
			var testMeta = IrView.findMeta(field.meta, ":test");
			if (testMeta == null) {
				i = i + 1;
				continue;
			}
			var id = moduleName + "." + field.name;
			if (!field.isPublic) {
				ctx.error("Test function " + id + " must be public", field.span);
			}
			switch (field.kind) {
				case IFKVar(_, _):
					ctx.error("Test function " + id + " must be a function", field.span);
				case IFKMethod(func):
					var retValid = isValidTestReturn(func.retTy, view);
					if (func.args.length != 0 || !retValid) {
						ctx.error(
							"Test function " + id + " must take no arguments and return Void or std.Result<T, E>",
							field.span
						);
					}
			}
			var desc:Null<String> = null;
			var pi = 0;
			while (pi < testMeta.params.length) {
				var mp = testMeta.params[pi];
				if (mp.length > 0 && !StringTools.startsWith(mp, "except=")) {
					desc = mp;
					break;
				}
				pi = pi + 1;
			}
			var runnerName = desc != null ? id + ": " + desc : id;
			out.push({
				id: id,
				name: runnerName,
				moduleName: moduleName,
				className: cls.name,
				fieldName: field.name,
				excluded: isExcludedForTarget(field, targetName),
				declOrder: field.declOrder,
				span: field.span
			});
			i = i + 1;
		}
	}

	public static function isResultReturnType(retTy:bir.IrTypes.IrType, view:IrView):Bool {
		return switch (IrQueries.follow(retTy, view.symtab)) {
			case TEnum(fullName, params):
				(fullName == "std.Result" || fullName == "std.Result.Result") && params.length == 2;
			case TAbstract(fullName, params, _):
				(fullName == "std.Result" || fullName == "std.Result.Result") && params.length == 2;
			case _:
				false;
		};
	}

	static function isValidTestReturn(retTy:bir.IrTypes.IrType, view:IrView):Bool {
		return switch (IrQueries.follow(retTy, view.symtab)) {
			case TVoid:
				true;
			case _:
				isResultReturnType(retTy, view);
		};
	}

	static function isExcludedForTarget(field:IrField, targetName:String):Bool {
		var meta = IrView.findMeta(field.meta, ":except");
		if (meta != null) {
			var i = 0;
			while (i < meta.params.length) {
				if (meta.params[i] == targetName) {
					return true;
				}
				i = i + 1;
			}
		}
		var testMeta = IrView.findMeta(field.meta, ":test");
		if (testMeta != null) {
			var j = 0;
			while (j < testMeta.params.length) {
				var mp = testMeta.params[j];
				if (StringTools.startsWith(mp, "except=")) {
					var rhs = StringTools.trim(mp.substr(7));
					if (StringTools.startsWith(rhs, "[") && StringTools.endsWith(rhs, "]")) {
						rhs = rhs.substr(1, rhs.length - 2);
						var parts = rhs.split(",");
						var k = 0;
						while (k < parts.length) {
							var item = StringTools.trim(parts[k]);
							if (item == targetName) {
								return true;
							}
							k = k + 1;
						}
					} else if (rhs == targetName) {
						return true;
					}
				}
				j = j + 1;
			}
		}
		return false;
	}

	static function sortTests(items:Array<CollectedTest>):Void {
		var a = 1;
		while (a < items.length) {
			var cur = items[a];
			var b = a - 1;
			while (b >= 0 && compareTests(items[b], cur) > 0) {
				items[b + 1] = items[b];
				b = b - 1;
			}
			items[b + 1] = cur;
			a = a + 1;
		}
	}

	static function compareTests(a:CollectedTest, b:CollectedTest):Int {
		if (a.moduleName < b.moduleName) {
			return -1;
		}
		if (a.moduleName > b.moduleName) {
			return 1;
		}
		if (a.declOrder != b.declOrder) {
			return a.declOrder - b.declOrder;
		}
		if (a.span.start != b.span.start) {
			return a.span.start - b.span.start;
		}
		if (a.id < b.id) {
			return -1;
		}
		if (a.id > b.id) {
			return 1;
		}
		return 0;
	}

	public static function escapeName(s:String):String {
		var buf = new StringBuf();
		var i = 0;
		while (i < s.length) {
			var c = s.charAt(i);
			if (c == "\"") {
				buf.add("\\\"");
			} else if (c == "\\") {
				buf.add("\\\\");
			} else if (c == "\n") {
				buf.add("\\n");
			} else if (c == "\r") {
				buf.add("\\r");
			} else if (c == "\t") {
				buf.add("\\t");
			} else {
				buf.add(c);
			}
			i = i + 1;
		}
		return buf.toString();
	}
}
