package brbr.passes;

import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrTypeDecl;
import bir.IrModule.IrProgram;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.IrType;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.policy.PolicyQueries;

enum EnumQueryKind {
	QCollection;
	QName;
	QLookup;
}

typedef EnumQueryUse = {
	enumFullName:String,
	enumDecl:IrEnumDecl,
	collection:Bool,
	name:Bool,
	lookup:Bool
}

typedef EnumAliasEntry = {
	localId:Int,
	enumDecl:IrEnumDecl,
	usedGeneral:Bool
}

/**
 * Compile-time expansion and on-demand artifact registry for parameterless
 * enum queries (`Type.allEnums`, `Type.enumConstructor`, `Type.createEnum`).
 *
 * Migrated from `packages/compiler/EnumQueryExpander.hx` over `bir.IrExpr`
 * with zero `haxe.macro.*`, zero `Type.`, and zero `haxe.ds.Map`.
 */
class EnumQueryPass {
	public static inline final MARKER:String = ":enumValueQuery";

	public final uses:Array<EnumQueryUse>;
	public final aliases:Array<EnumAliasEntry>;
	public var expandedCount:Int;

	public function new() {
		this.uses = [];
		this.aliases = [];
		this.expandedCount = 0;
	}

	public static var lastPass:Null<EnumQueryPass> = null;

	public static function run(view:IrView, ctx:CompileContext):Void {
		var pass = new EnumQueryPass();
		view.program = pass.expandProgramReturning(view.program, view.symtab, ctx);
		lastPass = pass;
	}

	public function expandProgram(program:IrProgram, symtab:IrSymtab, ctx:CompileContext):Int {
		expandProgramReturning(program, symtab, ctx);
		return expandedCount;
	}

	public function expandProgramReturning(program:IrProgram, symtab:IrSymtab, ctx:CompileContext):IrProgram {
		var mi = 0;
		while (mi < program.modules.length) {
			var di = 0;
			while (di < program.modules[mi].decls.length) {
				var updated = switch (program.modules[mi].decls[di]) {
					case IDClass(d):
						if (d.ctor != null) {
							d.ctor = expandField(d.ctor, symtab, ctx);
						}
						d.fields = expandFields(d.fields, symtab, ctx);
						d.statics = expandFields(d.statics, symtab, ctx);
						IDClass(d);
					case IDInterface(d):
						if (d.ctor != null) {
							d.ctor = expandField(d.ctor, symtab, ctx);
						}
						d.fields = expandFields(d.fields, symtab, ctx);
						d.statics = expandFields(d.statics, symtab, ctx);
						IDInterface(d);
					case IDAbstract(d):
						d.fields = expandFields(d.fields, symtab, ctx);
						d.statics = expandFields(d.statics, symtab, ctx);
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

	function expandFields(fields:Array<IrField>, symtab:IrSymtab, ctx:CompileContext):Array<IrField> {
		var i = 0;
		while (i < fields.length) {
			fields[i] = expandField(fields[i], symtab, ctx);
			i = i + 1;
		}
		return fields;
	}

	function expandField(field:IrField, symtab:IrSymtab, ctx:CompileContext):IrField {
		if (field.init != null) {
			field.init = expandRootExpr(field.init, symtab, ctx);
		}
		switch (field.kind) {
			case IFKVar(_, _):
			case IFKMethod(func):
				if (func.body != null) {
					func.body = expandRootExpr(func.body, symtab, ctx);
					field.kind = IFKMethod(func);
				}
		}
		return field;
	}

	public function expandRootExpr(root:IrExpr, symtab:IrSymtab, ctx:CompileContext):IrExpr {
		aliases.resize(0);
		collectAliases(root, symtab);
		markGeneralAliasUses(root, "other", symtab);
		return walk(root, "other", symtab, ctx, false);
	}

	public function usage(enumFullName:String):Null<EnumQueryUse> {
		var i = 0;
		while (i < uses.length) {
			if (uses[i].enumFullName == enumFullName) {
				return uses[i];
			}
			i = i + 1;
		}
		return null;
	}

	public function requireNameRead(en:IrEnumDecl):Void {
		register(en, QName);
	}

	public function aliasById(id:Int):Null<IrEnumDecl> {
		var entry = aliasEntryById(id);
		return entry != null ? entry.enumDecl : null;
	}

	function aliasEntryById(id:Int):Null<EnumAliasEntry> {
		var i = 0;
		while (i < aliases.length) {
			if (aliases[i].localId == id) {
				return aliases[i];
			}
			i = i + 1;
		}
		return null;
	}

	public static function markerKind(e:IrExpr):Null<EnumQueryKind> {
		return switch (e.kind) {
			case EMeta(meta, _) if (meta.name == MARKER && meta.params.length == 1):
				switch (meta.params[0]) {
					case "collection": QCollection;
					case "name": QName;
					case "lookup": QLookup;
					case _: null;
				}
			case _: null;
		};
	}

	public static function markerInner(e:IrExpr):IrExpr {
		return switch (e.kind) {
			case EMeta(_, inner): inner;
			case _: e;
		};
	}

	public static function constructorCount(en:IrEnumDecl):Int {
		return en.ctors.length;
	}

	public static function upperSnake(name:String):String {
		var out = new StringBuf();
		var i = 0;
		while (i < name.length) {
			var c = name.charAt(i);
			if (i > 0 && c >= "A" && c <= "Z") {
				out.add("_");
			}
			out.add(c.toUpperCase());
			i = i + 1;
		}
		return out.toString();
	}

	public static function lowerFirst(name:String):String {
		if (name.length == 0) {
			return name;
		}
		return name.charAt(0).toLowerCase() + name.substr(1);
	}

	function collectAliases(e:IrExpr, symtab:IrSymtab):Void {
		switch (e.kind) {
			case EVar(v, init) if (init != null):
				var en = allEnumsType(init, symtab);
				if (en != null && aliasById(v.id) == null) {
					aliases.push({localId: v.id, enumDecl: en, usedGeneral: false});
				}
			case _:
		}
		ExprNorm.iterChildren(e, function(child:IrExpr) {
			collectAliases(child, symtab);
		});
	}

	function markGeneralAliasUses(e:IrExpr, position:String, symtab:IrSymtab):Void {
		switch (e.kind) {
			case ELocal(v):
				if (position == "other") {
					var entry = aliasEntryById(v.id);
					if (entry != null) {
						entry.usedGeneral = true;
					}
				}
			case EVar(_, init):
				if (init != null) {
					var pos = allEnumsType(init, symtab) != null ? "alias" : "other";
					markGeneralAliasUses(init, pos, symtab);
				}
			case EField(subj, fieldName, isStatic):
				var nextPos = (!isStatic && fieldName == "length" && (allEnumsType(subj, symtab) != null || aliasEnum(subj) != null)) ? "length" : "other";
				markGeneralAliasUses(subj, nextPos, symtab);
			case EArray(subj, index):
				var nextPos = (allEnumsType(subj, symtab) != null || aliasEnum(subj) != null) ? "index" : "other";
				markGeneralAliasUses(subj, nextPos, symtab);
				markGeneralAliasUses(index, "other", symtab);
			case _:
				ExprNorm.iterChildren(e, function(child:IrExpr) {
					markGeneralAliasUses(child, "other", symtab);
				});
		}
	}

	function walk(e:IrExpr, position:String, symtab:IrSymtab, ctx:CompileContext, aliasGeneral:Bool):IrExpr {
		if (markerKind(e) != null) {
			return e;
		}
		var all = allEnumsType(e, symtab, ctx);
		if (all != null) {
			if (!ensureValueEnum(all, e.span, ctx)) {
				return e;
			}
			register(all, QCollection);
			expandedCount = expandedCount + 1;
			if (position == "length" || position == "index" || (position == "alias" && !aliasGeneral)) {
				return mark(e, "collection");
			}
			return buildAllEnumsArray(all, e);
		}
		return switch (e.kind) {
			case EVar(v, init):
				if (init == null) {
					e;
				} else {
					var isAlias = allEnumsType(init, symtab) != null;
					var pos = isAlias ? "alias" : "other";
					var entry = isAlias ? aliasEntryById(v.id) : null;
					var isGeneral = entry != null && entry.usedGeneral;
					ExprNorm.cloneExpr(e, EVar(v, walk(init, pos, symtab, ctx, isGeneral)));
				}
			case EField(subj, fieldName, isStatic):
				var nextSubj = if (!isStatic && fieldName == "length" && (allEnumsType(subj, symtab) != null || aliasEnum(subj) != null)) {
					walk(subj, "length", symtab, ctx, false);
				} else {
					walk(subj, "other", symtab, ctx, false);
				};
				ExprNorm.cloneExpr(e, EField(nextSubj, fieldName, isStatic));
			case EArray(subj, index):
				var nextSubj = if (allEnumsType(subj, symtab) != null || aliasEnum(subj) != null) {
					walk(subj, "index", symtab, ctx, false);
				} else {
					walk(subj, "other", symtab, ctx, false);
				};
				ExprNorm.cloneExpr(e, EArray(nextSubj, walk(index, "other", symtab, ctx, false)));
			case ECall(callee, args):
				var member = typeMember(callee);
				switch (member) {
					case "enumConstructor":
						if (args.length != 1) {
							ctx.fatalError("Type.enumConstructor accepts parameterless enum values only", e.span);
							return e;
						}
						var en = enumFromType(args[0].ty, symtab);
						if (en == null) {
							ctx.fatalError("Type.enumConstructor accepts parameterless enum values only", args[0].span);
							return e;
						}
						if (!ensureValueEnum(en, args[0].span, ctx)) {
							return e;
						}
						var nextArg = walk(args[0], "other", symtab, ctx, false);
						register(en, QName);
						expandedCount = expandedCount + 1;
						mark(ExprNorm.cloneExpr(e, ECall(callee, [nextArg])), "name");
					case "createEnum":
						var validArity = args.length == 2 || (args.length == 3 && ExprNorm.isNullExpr(args[2]));
						if (!validArity) {
							ctx.fatalError("Type.createEnum accepts the two-argument form only", e.span);
							return e;
						}
						var en = enumTypeRef(args[0], symtab);
						if (en == null) {
							ctx.fatalError("Type.createEnum accepts the two-argument form only", args[0].span);
							return e;
						}
						if (!ensureValueEnum(en, args[0].span, ctx)) {
							return e;
						}
						var nextArgs = args.copy();
						nextArgs[1] = walk(args[1], "other", symtab, ctx, false);
						register(en, QLookup);
						expandedCount = expandedCount + 1;
						mark(ExprNorm.cloneExpr(e, ECall(callee, nextArgs)), "lookup");
					case "allEnums":
						ctx.fatalError("Type.allEnums accepts an enum type reference only", e.span);
						e;
					case _:
						ExprNorm.mapChildren(e, function(child:IrExpr) {
							return walk(child, "other", symtab, ctx, false);
						});
				}
			case _:
				ExprNorm.mapChildren(e, function(child:IrExpr) {
					return walk(child, "other", symtab, ctx, false);
				});
		};
	}

	static function buildAllEnumsArray(en:IrEnumDecl, src:IrExpr):IrExpr {
		var enumTy = TEnum(en.fullName, []);
		var sorted = PolicyQueries.sortedEnumCtors(en);
		var items:Array<IrExpr> = [];
		var i = 0;
		while (i < sorted.length) {
			var ctor = sorted[i];
			if (ctor.args.length == 0) {
				var target = mkExpr(ETypeExpr(en.fullName), TTypeRef(enumTy), src.span);
				items.push(mkExpr(EField(target, ctor.name, true), enumTy, src.span));
			}
			i = i + 1;
		}
		return ExprNorm.cloneExpr(src, EArrayDecl(items));
	}

	static function mkExpr(kind:bir.IrAst.IrExprKind, ty:IrType, span:bir.IrAst.IrSpan):IrExpr {
		return {
			kind: kind,
			ty: ty,
			span: span,
			floatRole: bir.IrTypes.FloatRole.FRNone,
			useMode: bir.IrTypes.UseMode.UMNone
		};
	}

	function aliasEnum(e:IrExpr):Null<IrEnumDecl> {
		return switch (e.kind) {
			case ELocal(v): aliasById(v.id);
			case EMeta(_, inner): aliasEnum(inner);
			case _: null;
		};
	}

	function mark(e:IrExpr, kind:String):IrExpr {
		return ExprNorm.cloneExpr(e, EMeta({name: MARKER, params: [kind]}, e));
	}

	function register(en:IrEnumDecl, kind:EnumQueryKind):Void {
		var use = usage(en.fullName);
		if (use == null) {
			use = {
				enumFullName: en.fullName,
				enumDecl: en,
				collection: false,
				name: false,
				lookup: false
			};
			uses.push(use);
		}
		switch (kind) {
			case QCollection: use.collection = true;
			case QName: use.name = true;
			case QLookup: use.lookup = true;
		}
	}

	static function typeMember(e:IrExpr):Null<String> {
		return switch (ExprNorm.stripWrap(e).kind) {
			case EField(target, fieldName, true):
				switch (ExprNorm.stripWrap(target).kind) {
					case ETypeExpr(fullName) if (fullName == "Type" || fullName == "std.Type"):
						fieldName;
					case _: null;
				}
			case _: null;
		};
	}

	static function allEnumsType(e:IrExpr, symtab:IrSymtab, ?ctx:CompileContext):Null<IrEnumDecl> {
		return switch (ExprNorm.stripWrap(e).kind) {
			case ECall(callee, args) if (typeMember(callee) == "allEnums"):
				if (args.length != 1) {
					if (ctx != null) {
						ctx.fatalError("Type.allEnums accepts an enum type reference only", e.span);
					}
					return null;
				}
				var en = enumTypeRef(args[0], symtab);
				if (en == null) {
					if (ctx != null) {
						ctx.fatalError("Type.allEnums accepts an enum type reference only", args[0].span);
					}
					return null;
				}
				en;
			case _: null;
		};
	}

	static function enumTypeRef(e:IrExpr, symtab:IrSymtab):Null<IrEnumDecl> {
		return switch (ExprNorm.stripWrap(e).kind) {
			case ETypeExpr(fullName): symtab.findEnum(fullName);
			case _: null;
		};
	}

	static function enumFromType(ty:IrType, symtab:IrSymtab):Null<IrEnumDecl> {
		return switch (IrQueries.follow(ty, symtab)) {
			case TEnum(fullName, _): symtab.findEnum(fullName);
			case _: null;
		};
	}

	static function ensureValueEnum(en:IrEnumDecl, span:bir.IrAst.IrSpan, ctx:CompileContext):Bool {
		if (!PolicyQueries.isParameterlessEnum(en)) {
			ctx.fatalError("enum queries accept enums without constructor parameters only", span);
			return false;
		}
		return true;
	}
}
