package typer;

import std.Fs;
import std.HashMap;
import std.Path;
import typer.Ast.AbstractDecl;
import typer.Ast.AstMeta;
import typer.Ast.BinOp;
import typer.Ast.ClassDecl;
import typer.Ast.EnumDecl;
import typer.Ast.Expr;
import typer.Ast.ExprInterpPart;
import typer.Ast.FieldDecl;
import typer.Ast.FieldKind;
import typer.Ast.FileAst;
import typer.Ast.FuncParam;
import typer.Ast.ImportMode;
import typer.Ast.InterfaceDecl;
import typer.Ast.MetaEntry;
import typer.Ast.Pattern;
import typer.Ast.TypeDecl;
import typer.Ast.TypeParamDecl;
import typer.Ast.TypeRef;
import typer.Ast.TypedefDecl;
import typer.Ast.UnOp;
import typer.Builtins.BuiltinEnv;
import typer.Scope.ModuleImports;
import typer.Source.DiagCode;
import typer.Source.Diagnostic;
import typer.Source.Diagnostics;
import typer.Source.Span;
import typer.TypedAst.ClassKindMarker;
import typer.TypedAst.TypedAbstractDecl;
import typer.TypedAst.TypedCatch;
import typer.TypedAst.TypedClassDecl;
import typer.TypedAst.TypedConst;
import typer.TypedAst.TypedEnumCtor;
import typer.TypedAst.TypedEnumDecl;
import typer.TypedAst.TypedExpr;
import typer.TypedAst.TypedExprKind;
import typer.TypedAst.TypedField;
import typer.TypedAst.TypedFieldKind;
import typer.TypedAst.TypedFunc;
import typer.TypedAst.TypedModule;
import typer.TypedAst.TypedObjectField;
import typer.TypedAst.TypedProgram;
import typer.TypedAst.TypedSwitchCase;
import typer.TypedAst.TypedTypeDecl;
import typer.TypedAst.TypedTypedefDecl;
import typer.TypedAst.TypedVar;
import typer.Types.AnonField;
import typer.Types.CapFlags;
import typer.Types.FloatRole;
import typer.Types.FnArg;
import typer.Types.ReprRole;
import typer.Types.Ty;
import typer.Types.TyUtil;
import typer.Types.TypeParamInfo;
import typer.Unifier.TypeHierarchy;

private typedef IntervalBounds = {
	start:Expr,
	end:Expr
}

private typedef ResolvedUsingExt = {
	owner:String,
	name:String,
	ty:Ty
}

private typedef CompiledSwitchArm = {
	cond:Null<TypedExpr>,
	bindings:Array<TypedExpr>,
	body:TypedExpr,
	span:Span
}

private typedef InlineTarget = {
	key:String,
	pb:PendingFieldBody,
	recv:Null<TypedExpr>
}

private typedef PendingClass = {
	ast:FileAst,
	decl:ClassDecl,
	typed:TypedClassDecl,
	imports:ModuleImports
}

private typedef PendingInterface = {
	ast:FileAst,
	decl:InterfaceDecl,
	typed:TypedClassDecl,
	imports:ModuleImports
}

private typedef PendingEnum = {
	ast:FileAst,
	decl:EnumDecl,
	typed:TypedEnumDecl,
	imports:ModuleImports
}

private typedef PendingTypedef = {
	ast:FileAst,
	decl:TypedefDecl,
	typed:TypedTypedefDecl,
	imports:ModuleImports
}

private typedef PendingTypedefInst = {
	td:TypedTypedefDecl,
	params:Array<Ty>,
	placeholder:typer.Types.MonoVar
}

private typedef PendingAbstract = {
	ast:FileAst,
	decl:AbstractDecl,
	typed:TypedAbstractDecl,
	impl:TypedClassDecl,
	imports:ModuleImports
}

private typedef PendingFieldBody = {
	fieldDecl:FieldDecl,
	typedField:TypedField,
	ownerClass:TypedClassDecl,
	imports:ModuleImports,
	isCtor:Bool,
	isAbstractImpl:Bool,
	abstractTy:Null<Ty>,
	abstractUnderlying:Null<Ty>
}

private typedef PendingSynthToString = {
	cls:TypedClassDecl,
	func:TypedFunc,
	span:Span
}

private typedef RecordShape = {
	names:Array<String>,
	fieldTypes:Array<Ty>,
	isClass:Bool,
	name:String
}

private typedef RecordFieldEntry = {
	name:String,
	ty:Ty,
	order:Int
}

/**
 * 3-pass bidirectional Haxe/Boring typechecker:
 *   Pass 1: Symbol registration (including KAbstractImpl _Impl_ classes).
 *   Pass 2: Signature resolution (inheritance, fields, methods, enums, typedefs, abstracts, @:dataClass).
 *   Pass 3: Bidirectional body typing & local inference.
 */
class Typer implements TypeHierarchy {
	public final scope:Scope;
	public final unifier:Unifier;
	public final builtins:BuiltinEnv;
	public final diags:Array<Diagnostic>;

	final classesByName:HashMap<String, TypedClassDecl>;
	final enumsByName:HashMap<String, TypedEnumDecl>;
	final typedefsByName:HashMap<String, TypedTypedefDecl>;
	final abstractsByName:HashMap<String, TypedAbstractDecl>;
	final moduleNameByType:HashMap<String, String>;
	final importsByModule:HashMap<String, ModuleImports>;

	final pendingClasses:Array<PendingClass>;
	final pendingInterfaces:Array<PendingInterface>;
	final pendingEnums:Array<PendingEnum>;
	final pendingTypedefs:Array<PendingTypedef>;
	final pendingTypedefInsts:Array<PendingTypedefInst>;
	final pendingAbstracts:Array<PendingAbstract>;
	final pendingBodies:Array<PendingFieldBody>;
	final pendingSynthToStrings:Array<PendingSynthToString>;
	final inlineMethods:HashMap<String, PendingFieldBody>;
	final inlineAbstractCtors:HashMap<String, PendingFieldBody>;
	final abstractBinOps:HashMap<String, String>;
	final abstractUnOps:HashMap<String, String>;
	final activeInlines:HashMap<String, Bool>;
	var inlineDepth:Int;
	var inlineThisExpr:Null<TypedExpr>;
	var nextResultTempId:Int;
	var discardingValue:Bool;

	public function new(diags:Array<Diagnostic>) {
		this.scope = new Scope();
		this.unifier = new Unifier(this.scope);
		this.builtins = BuiltinEnv.create();
		this.diags = diags;
		this.classesByName = new HashMap<String, TypedClassDecl>();
		this.enumsByName = new HashMap<String, TypedEnumDecl>();
		this.typedefsByName = new HashMap<String, TypedTypedefDecl>();
		this.abstractsByName = new HashMap<String, TypedAbstractDecl>();
		this.moduleNameByType = new HashMap<String, String>();
		this.importsByModule = new HashMap<String, ModuleImports>();
		this.pendingClasses = [];
		this.pendingInterfaces = [];
		this.pendingEnums = [];
		this.pendingTypedefs = [];
		this.pendingTypedefInsts = [];
		this.pendingAbstracts = [];
		this.pendingBodies = [];
		this.pendingSynthToStrings = [];
		this.inlineMethods = new HashMap<String, PendingFieldBody>();
		this.inlineAbstractCtors = new HashMap<String, PendingFieldBody>();
		this.abstractBinOps = new HashMap<String, String>();
		this.abstractUnOps = new HashMap<String, String>();
		this.activeInlines = new HashMap<String, Bool>();
		this.inlineDepth = 0;
		this.inlineThisExpr = null;
		this.nextResultTempId = 0;
		this.discardingValue = false;
		this.unifier.hierarchy = this;
	}

	public static function typeProgram(asts:Array<FileAst>, diags:Array<Diagnostic>):TypedProgram {
		var typer = new Typer(diags);
		return typer.run(asts);
	}

	public function run(asts:Array<FileAst>):TypedProgram {
		var modules:Array<TypedModule> = [];
		seedCoreEnums();

		// Pass 1: Register all symbols and build module shells
		var i = 0;
		while (i < asts.length) {
			var mod = registerModule(asts[i]);
			modules.push(mod);
			i = i + 1;
		}

		// Register direct imports of modules: importing `pkg.Mod` brings all public types declared in `pkg.Mod` into scope.
		var modPubTypes = new HashMap<String, Array<String>>();
		var ti = 0;
		while (ti < modules.length) {
			var m = modules[ti];
			var list:Array<String> = [];
			var tdi = 0;
			while (tdi < m.types.length) {
				var pubName = publicTypeName(m.types[tdi]);
				if (pubName != null) {
					list.push(pubName);
				}
				tdi = tdi + 1;
			}
			modPubTypes.set(modulePathOf(asts[ti]), list);
			ti = ti + 1;
		}
		var mi = 0;
		while (mi < asts.length) {
			var ast = asts[mi];
			var modPath = modulePathOf(ast);
			var imps = this.importsByModule.get(modPath);
			if (imps != null) {
				var ii = 0;
				while (ii < ast.imports.length) {
					var imp = ast.imports[ii];
					if (isNormalImport(imp.mode)) {
						var joined = imp.path.join(".");
						var siblings = modPubTypes.get(joined);
						if (siblings != null) {
							var si = 0;
							while (si < siblings.length) {
								var full = siblings[si];
								var dot = full.lastIndexOf(".");
								var shortName = dot >= 0 ? full.substr(dot + 1) : full;
								if (!imps.directTypes.exists(shortName)) {
									imps.directTypes.set(shortName, full);
								}
								si = si + 1;
							}
						}
						if (joined == "std.SortedMap" && !imps.directTypes.exists("SortedMapBuilder")) {
							imps.directTypes.set("SortedMapBuilder", "std.SortedMapBuilder");
						} else if (joined == "std.SortedSet" && !imps.directTypes.exists("SortedSetBuilder")) {
							imps.directTypes.set("SortedSetBuilder", "std.SortedSetBuilder");
						} else if (joined == "runtime.SortedTable") {
							if (!imps.directTypes.exists("SortedMapTable")) {
								imps.directTypes.set("SortedMapTable", "runtime.SortedMapTable");
							}
							if (!imps.directTypes.exists("SortedMapTableBuilder")) {
								imps.directTypes.set("SortedMapTableBuilder", "runtime.SortedMapTableBuilder");
							}
							if (!imps.directTypes.exists("SortedSetTable")) {
								imps.directTypes.set("SortedSetTable", "runtime.SortedSetTable");
							}
							if (!imps.directTypes.exists("SortedSetTableBuilder")) {
								imps.directTypes.set("SortedSetTableBuilder", "runtime.SortedSetTableBuilder");
							}
						}
					}
					ii = ii + 1;
				}
			}
			mi = mi + 1;
		}

		// Pass 2: Resolve signatures across all registered types
		resolveAllTypedefs();
		resolveAllEnums();
		resolveAllAbstracts();
		resolveAllInterfaces();
		resolveAllClasses();
		populateSynthToStrings();

		// Pass 3: Type all field initializers and method bodies
		typeAllBodies();

		return {
			modules: modules,
			mainModule: null,
			mainType: null
		};
	}

	static function publicTypeName(td:TypedTypeDecl):Null<String> {
		var res:Null<String> = null;
		switch (td) {
			case TTDClass(c):
				res = c.isPrivate ? null : c.fullName;
			case TTDInterface(iface):
				res = iface.isPrivate ? null : iface.fullName;
			case TTDEnum(e):
				res = e.isPrivate ? null : e.fullName;
			case TTDTypedef(t):
				res = t.isPrivate ? null : t.fullName;
			case TTDAbstract(a):
				res = a.isPrivate ? null : a.fullName;
		}
		return res;
	}

	static function isNormalImport(mode:ImportMode):Bool {
		var res = false;
		switch (mode) {
			case IMNormal:
				res = true;
			case IMAlias(_), IMAll:
				res = false;
		}
		return res;
	}

	function registerLocalEnumDecl(d:EnumDecl, pkg:Array<String>, modBase:String, imports:ModuleImports):Void {
		var ef = declFullName(pkg, modBase, d.name, d.isPrivate);
		imports.localTypes.set(d.name, ef);
		var ci = 0;
		while (ci < d.ctors.length) {
			imports.localEnumCtors.set(d.ctors[ci].name, ef);
			ci = ci + 1;
		}
	}

	function registerLocalDecl(decl:TypeDecl, pkg:Array<String>, modBase:String, imports:ModuleImports):Void {
		switch (decl) {
			case TDClass(d):
				imports.localTypes.set(d.name, declFullName(pkg, modBase, d.name, d.isPrivate));
			case TDInterface(d):
				imports.localTypes.set(d.name, declFullName(pkg, modBase, d.name, d.isPrivate));
			case TDEnum(d):
				registerLocalEnumDecl(d, pkg, modBase, imports);
			case TDAbstract(d):
				imports.localTypes.set(d.name, declFullName(pkg, modBase, d.name, d.isPrivate));
			case TDTypedef(d):
				imports.localTypes.set(d.name, declFullName(pkg, modBase, d.name, d.isPrivate));
		}
	}

	function prependAbstractThisParam(tf:TypedField, underlying:Ty, span:Span):Void {
		switch (tf.kind) {
			case TFKMethod(func):
				prependAbstractThisToMethod(tf, func, underlying, span);
			case TFKVar(_, _):
				tf.kind = tf.kind;
		}
	}

	function prependAbstractThisToMethod(tf:TypedField, func:TypedFunc, underlying:Ty, span:Span):Void {
		var thisVar = this.scope.allocVar("this", underlying, false, FloatRole.FRNone, span);
		var newArgs:Array<TypedVar> = [thisVar];
		var ai = 0;
		while (ai < func.args.length) {
			newArgs.push(func.args[ai]);
			ai = ai + 1;
		}
		tf.kind = TypedFieldKind.TFKMethod({args: newArgs, retTy: func.retTy, body: func.body, span: func.span});
		var fnTy = TyUtil.followMono(tf.ty);
		tf.ty = prependThisToFnType(fnTy, underlying);
	}

	static function prependThisToFnType(fnTy:Ty, underlying:Ty):Ty {
		var res = fnTy;
		switch (fnTy) {
			case TyFn(fnArgs, retTy):
				res = buildPrependedFnTy(fnArgs, retTy, underlying);
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = fnTy;
		}
		return res;
	}

	static function buildPrependedFnTy(fnArgs:Array<FnArg>, retTy:Ty, underlying:Ty):Ty {
		var newFnArgs:Array<FnArg> = [{name: "this", ty: underlying, isOptional: false}];
		var fai = 0;
		while (fai < fnArgs.length) {
			newFnArgs.push(fnArgs[fai]);
			fai = fai + 1;
		}
		return Ty.TyFn(newFnArgs, retTy);
	}

	static function recordAbstractFromType(abs:TypedAbstractDecl, kind:TypedFieldKind):Void {
		var firstArg:Null<Ty> = switch (kind) {
			case TFKMethod(func): func.args.length > 0 ? func.args[0].ty : null;
			case TFKVar(_, _): null;
		};
		if (firstArg != null) {
			abs.fromTypes.push(firstArg);
		}
	}

	static function recordAbstractToType(abs:TypedAbstractDecl, kind:TypedFieldKind):Void {
		var retTy:Null<Ty> = switch (kind) {
			case TFKMethod(func): func.retTy;
			case TFKVar(_, _): null;
		};
		if (retTy != null) {
			abs.toTypes.push(retTy);
		}
	}

	static function isInstanceVarField(kind:FieldKind):Bool {
		var res = false;
		switch (kind) {
			case FKVar(_, _, _, _):
				res = true;
			case FKFinal(_, _):
				res = true;
			case FKFunc(_, _, _, _):
				res = false;
		}
		return res;
	}

	static function fieldHasInit(kind:FieldKind):Bool {
		var res = false;
		switch (kind) {
			case FKVar(_, _, _, init):
				res = init != null;
			case FKFinal(_, init):
				res = init != null;
			case FKFunc(_, _, _, _):
				res = false;
		}
		return res;
	}

	// ---- TypeHierarchy ----

	public function getSuperClass(fullName:String):Null<Ty> {
		var cls = this.classesByName.get(fullName);
		if (cls != null) {
			return cls.superClass;
		}
		var b = this.builtins.lookupType(fullName);
		if (b != null && b.superClass != null) {
			return Ty.TyClass(b.superClass, []);
		}
		return null;
	}

	public function getInterfaces(fullName:String):Array<Ty> {
		var cls = this.classesByName.get(fullName);
		if (cls != null) {
			return cls.interfaces;
		}
		return [];
	}

	public function getAbstractFrom(fullName:String):Array<Ty> {
		var abs = this.abstractsByName.get(fullName);
		if (abs != null) {
			return abs.fromTypes;
		}
		return [];
	}

	public function getAbstractTo(fullName:String):Array<Ty> {
		var abs = this.abstractsByName.get(fullName);
		if (abs != null) {
			return abs.toTypes;
		}
		return [];
	}

	// ---- Pass 1: Symbol Registration ----

	function modulePathOf(ast:FileAst):String {
		var base = baseNameFromPath(ast.filePath);
		if (ast.pkg.length > 0) {
			return ast.pkg.join(".") + "." + base;
		}
		return base;
	}

	static function baseNameFromPath(filePath:String):String {
		var normalized = StringTools.replace(filePath, "\\", "/");
		var slashIdx = normalized.lastIndexOf("/");
		var fileName = slashIdx >= 0 ? normalized.substr(slashIdx + 1) : normalized;
		if (StringTools.endsWith(fileName, ".hx")) {
			return fileName.substr(0, fileName.length - 3);
		}
		return fileName;
	}

	function qualifyName(pkg:Array<String>, name:String):String {
		return pkg.length > 0 ? pkg.join(".") + "." + name : name;
	}

	function declPack(pkg:Array<String>, modBase:String, isPrivate:Bool):Array<String> {
		var p = pkg.copy();
		if (isPrivate) {
			p.push("_" + modBase);
		}
		return p;
	}

	function declFullName(pkg:Array<String>, modBase:String, name:String, isPrivate:Bool):String {
		return qualifyName(declPack(pkg, modBase, isPrivate), name);
	}

	function registerModule(ast:FileAst):TypedModule {
		var modPath = modulePathOf(ast);
		var imports = new ModuleImports(modPath, ast.pkg);
		imports.populateFromAst(ast);
		this.importsByModule.set(modPath, imports);

		var types:Array<TypedTypeDecl> = [];
		var importNames:Array<String> = [];
		var impIdx = 0;
		while (impIdx < ast.imports.length) {
			importNames.push(ast.imports[impIdx].path.join("."));
			impIdx = impIdx + 1;
		}

		var modBase = baseNameFromPath(ast.filePath);

		// First register local type names so sibling declarations in the same file resolve cleanly.
		var di = 0;
		while (di < ast.decls.length) {
			registerLocalDecl(ast.decls[di], ast.pkg, modBase, imports);
			di = di + 1;
		}

		var i = 0;
		while (i < ast.decls.length) {
			switch (ast.decls[i]) {
				case TDClass(d):
					var tpack = declPack(ast.pkg, modBase, d.isPrivate);
					var fullName = qualifyName(tpack, d.name);
					var tparams = allocTypeParamInfos(d.typeParams);
					var repr = computeClassReprRole(d.meta);
					var ckind = if (AstMeta.isExtension(d.meta)) {
						ClassKindMarker.KExtension;
					} else if (AstMeta.isTopLevel(d.meta)) {
						ClassKindMarker.KTopLevel;
					} else {
						ClassKindMarker.KNormal;
					};
					var typed:TypedClassDecl = {
						fullName: fullName,
						pack: tpack,
						name: d.name,
						meta: d.meta,
						reprRole: repr,
						capFlags: computeCapFlags(d.isExtern, d.meta),
						classKind: ckind,
						isExtern: d.isExtern,
						isPrivate: d.isPrivate,
						isFinal: d.isFinal,
						isAbstract: false,
						isInterface: false,
						typeParams: tparams,
						superClass: null,
						interfaces: [],
						ctor: null,
						fields: [],
						statics: [],
						declOrder: d.declOrder,
						span: d.span
					};
					this.classesByName.set(fullName, typed);
					this.moduleNameByType.set(fullName, modPath);
					this.pendingClasses.push({ast: ast, decl: d, typed: typed, imports: imports});
					types.push(TypedTypeDecl.TTDClass(typed));

				case TDInterface(d):
					var tpack = declPack(ast.pkg, modBase, d.isPrivate);
					var fullName = qualifyName(tpack, d.name);
					var tparams = allocTypeParamInfos(d.typeParams);
					var typed:TypedClassDecl = {
						fullName: fullName,
						pack: tpack,
						name: d.name,
						meta: d.meta,
						reprRole: ReprRole.RRInterface,
						capFlags: computeCapFlags(d.isExtern, d.meta),
						classKind: ClassKindMarker.KNormal,
						isExtern: d.isExtern,
						isPrivate: d.isPrivate,
						isFinal: false,
						isAbstract: false,
						isInterface: true,
						typeParams: tparams,
						superClass: null,
						interfaces: [],
						ctor: null,
						fields: [],
						statics: [],
						declOrder: d.declOrder,
						span: d.span
					};
					this.classesByName.set(fullName, typed);
					this.moduleNameByType.set(fullName, modPath);
					this.pendingInterfaces.push({ast: ast, decl: d, typed: typed, imports: imports});
					types.push(TypedTypeDecl.TTDInterface(typed));

				case TDEnum(d):
					var tpack = declPack(ast.pkg, modBase, d.isPrivate);
					var fullName = qualifyName(tpack, d.name);
					var tparams = allocTypeParamInfos(d.typeParams);
					var typed:TypedEnumDecl = {
						fullName: fullName,
						pack: tpack,
						name: d.name,
						meta: d.meta,
						reprRole: ReprRole.RREnum,
						capFlags: computeCapFlags(d.isExtern, d.meta),
						isExtern: d.isExtern,
						isPrivate: d.isPrivate,
						typeParams: tparams,
						ctors: [],
						declOrder: d.declOrder,
						span: d.span
					};
					this.enumsByName.set(fullName, typed);
					this.moduleNameByType.set(fullName, modPath);
					this.pendingEnums.push({ast: ast, decl: d, typed: typed, imports: imports});
					types.push(TypedTypeDecl.TTDEnum(typed));

				case TDTypedef(d):
					var tpack = declPack(ast.pkg, modBase, d.isPrivate);
					var fullName = qualifyName(tpack, d.name);
					var tparams = allocTypeParamInfos(d.typeParams);
					var typed:TypedTypedefDecl = {
						fullName: fullName,
						pack: tpack,
						name: d.name,
						meta: d.meta,
						isExtern: d.isExtern,
						isPrivate: d.isPrivate,
						typeParams: tparams,
						target: this.scope.allocMono(),
						declOrder: d.declOrder,
						span: d.span
					};
					this.typedefsByName.set(fullName, typed);
					this.moduleNameByType.set(fullName, modPath);
					this.pendingTypedefs.push({ast: ast, decl: d, typed: typed, imports: imports});
					types.push(TypedTypeDecl.TTDTypedef(typed));

				case TDAbstract(d):
					var tpack = declPack(ast.pkg, modBase, d.isPrivate);
					var fullName = qualifyName(tpack, d.name);
					var tparams = allocTypeParamInfos(d.typeParams);
					var implPack = ast.pkg.copy();
					implPack.push("_" + modBase);
					var implName = d.name + "_Impl_";
					var implFullName = qualifyName(implPack, implName);
					var typedAbs:TypedAbstractDecl = {
						fullName: fullName,
						implFullName: implFullName,
						pack: tpack,
						name: d.name,
						meta: d.meta,
						reprRole: ReprRole.RRAbstract,
						capFlags: computeCapFlags(d.isExtern, d.meta),
						isExtern: d.isExtern,
						isPrivate: d.isPrivate,
						typeParams: tparams,
						underlying: Ty.TyDynamic(null),
						fromTypes: [],
						toTypes: [],
						fromFieldCount: 0,
						toFieldCount: 0,
						fields: [],
						statics: [],
						declOrder: d.declOrder,
						span: d.span
					};
					var implClass:TypedClassDecl = {
						fullName: implFullName,
						pack: implPack,
						name: implName,
						meta: d.meta,
						reprRole: ReprRole.RRAbstract,
						capFlags: computeCapFlags(d.isExtern, d.meta),
						classKind: ClassKindMarker.KAbstractImpl(fullName),
						isExtern: d.isExtern,
						isPrivate: true,
						isFinal: true,
						isAbstract: false,
						isInterface: false,
						typeParams: [],
						superClass: null,
						interfaces: [],
						ctor: null,
						fields: [],
						statics: [],
						declOrder: d.declOrder,
						span: d.span
					};
					this.abstractsByName.set(fullName, typedAbs);
					this.classesByName.set(implFullName, implClass);
					this.moduleNameByType.set(fullName, modPath);
					this.moduleNameByType.set(implFullName, modPath);
					this.pendingAbstracts.push({ast: ast, decl: d, typed: typedAbs, impl: implClass, imports: imports});
					types.push(TypedTypeDecl.TTDAbstract(typedAbs));
					types.push(TypedTypeDecl.TTDClass(implClass));
			}
			i = i + 1;
		}

		return {
			name: modPath,
			fileIdx: ast.fileIdx,
			filePath: ast.filePath,
			imports: importNames,
			types: types,
			span: ast.span
		};
	}

	function allocTypeParamInfos(decls:Array<TypeParamDecl>):Array<TypeParamInfo> {
		var out:Array<TypeParamInfo> = [];
		var i = 0;
		while (i < decls.length) {
			out.push({
				name: decls[i].name,
				ownerId: this.scope.allocOwnerId(),
				constraints: []
			});
			i = i + 1;
		}
		return out;
	}

	function computeClassReprRole(meta:Array<MetaEntry>):ReprRole {
		if (AstMeta.isDataClass(meta)) return ReprRole.RRDataClass;
		if (AstMeta.isValueType(meta)) return ReprRole.RRValueType;
		if (AstMeta.isSharedHandle(meta)) return ReprRole.RRSharedHandle;
		if (AstMeta.isSealed(meta)) return ReprRole.RRSealed;
		if (AstMeta.isExtension(meta)) return ReprRole.RRExtension;
		if (AstMeta.isTopLevel(meta)) return ReprRole.RRTopLevel;
		return ReprRole.RRPlainClass;
	}

	function computeCapFlags(isExtern:Bool, meta:Array<MetaEntry>):Int {
		var flags = CapFlags.NONE;
		if (isExtern) flags = flags | CapFlags.CAP_EXTERN;
		if (AstMeta.isSealed(meta)) flags = flags | CapFlags.CAP_SEALED;
		return flags;
	}

	// ---- Pass 2: Signature Resolution ----

	function resolveTypeParamConstraints(decls:Array<TypeParamDecl>, infos:Array<TypeParamInfo>):Void {
		var i = 0;
		while (i < decls.length && i < infos.length) {
			var cs = decls[i].constraints;
			var ci = 0;
			while (ci < cs.length) {
				infos[i].constraints.push(resolveTypeRef(cs[ci]));
				ci = ci + 1;
			}
			i = i + 1;
		}
	}

	function resolveAllTypedefs():Void {
		var i = 0;
		while (i < this.pendingTypedefs.length) {
			var p = this.pendingTypedefs[i];
			this.scope.currentImports = p.imports;
			this.scope.pushTypeParams(p.typed.typeParams);
			resolveTypeParamConstraints(p.decl.typeParams, p.typed.typeParams);
			var placeholder = p.typed.target;
			var resolved = resolveTypeRef(p.decl.target);
			p.typed.target = resolved;
			switch (placeholder) {
				case TyMono(mv):
					if (mv.binding == null) mv.binding = resolved;
				case _:
			}
			this.scope.popTypeParams();
			i = i + 1;
		}
		// Second pass: re-resolve intersection typedefs now that all base typedefs are populated
		// (handles forward-referenced `{ > Base, ... }` chains across modules).
		var changed = true;
		var pass = 0;
		while (changed && pass < 8) {
			changed = false;
			var j = 0;
			while (j < this.pendingTypedefs.length) {
				var p = this.pendingTypedefs[j];
				switch (p.decl.target) {
					case TRIntersection(types, _):
						this.scope.currentImports = p.imports;
						this.scope.pushTypeParams(p.typed.typeParams);
						var prevCount = 0;
						switch (p.typed.target) {
							case TyAnon(afs): prevCount = afs.length;
							case _:
						}
						var resolved = resolveIntersectionTypes(types);
						var newCount = 0;
						switch (resolved) {
							case TyAnon(afs): newCount = afs.length;
							case _:
						}
						if (newCount > prevCount) {
							p.typed.target = resolved;
							changed = true;
						}
						this.scope.popTypeParams();
					case _:
				}
				j = j + 1;
			}
			pass = pass + 1;
		}
		// Third pass: instantiate generic typedef references created before their target was resolved.
		var tdPass = 0;
		while (tdPass < 4) {
			var pi = 0;
			while (pi < this.pendingTypedefInsts.length) {
				var inst = this.pendingTypedefInsts[pi];
				var tdMap = new HashMap<Int, Ty>();
				var tpi = 0;
				while (tpi < inst.td.typeParams.length) {
					tdMap.set(inst.td.typeParams[tpi].ownerId, inst.params[tpi]);
					tpi = tpi + 1;
				}
				inst.placeholder.binding = Unifier.substitute(inst.td.target, tdMap);
				pi = pi + 1;
			}
			tdPass = tdPass + 1;
		}
	}

	function resolveAllEnums():Void {
		var i = 0;
		while (i < this.pendingEnums.length) {
			var p = this.pendingEnums[i];
			this.scope.currentImports = p.imports;
			this.scope.pushTypeParams(p.typed.typeParams);
			resolveTypeParamConstraints(p.decl.typeParams, p.typed.typeParams);
			var enumTyParams:Array<Ty> = [];
			var tpi = 0;
			while (tpi < p.typed.typeParams.length) {
				enumTyParams.push(Ty.TyParam(p.typed.typeParams[tpi]));
				tpi = tpi + 1;
			}
			var enumTy = Ty.TyEnum(p.typed.fullName, enumTyParams);
			var ci = 0;
			while (ci < p.decl.ctors.length) {
				var cdecl = p.decl.ctors[ci];
				var args:Array<TypedVar> = [];
				var fnArgs:Array<FnArg> = [];
				var ai = 0;
				while (ai < cdecl.params.length) {
					var prm = cdecl.params[ai];
					var prmTy = prm.ty != null ? resolveTypeRef(prm.ty) : this.scope.allocMono();
					var isOpt = prm.isOptional || prm.defaultExpr != null;
					var v = this.scope.allocVar(prm.name, prmTy, false, FloatRole.FRNone, prm.span);
					if (isOpt) {
						v.isOptional = true;
					}
					args.push(v);
					fnArgs.push({name: prm.name, ty: prmTy, isOptional: isOpt});
					ai = ai + 1;
				}
				var ctorTy = fnArgs.length > 0 ? Ty.TyFn(fnArgs, enumTy) : enumTy;
				p.typed.ctors.push({
					name: cdecl.name,
					index: ci,
					args: args,
					ty: ctorTy,
					declOrder: cdecl.declOrder,
					span: cdecl.span
				});
				ci = ci + 1;
			}
			this.scope.popTypeParams();
			i = i + 1;
		}
	}

	function resolveAllAbstracts():Void {
		var i = 0;
		while (i < this.pendingAbstracts.length) {
			var p = this.pendingAbstracts[i];
			this.scope.currentImports = p.imports;
			this.scope.pushTypeParams(p.typed.typeParams);
			resolveTypeParamConstraints(p.decl.typeParams, p.typed.typeParams);
			var underlying = p.decl.underlying != null ? resolveTypeRef(p.decl.underlying) : Ty.TyDynamic(null);
			p.typed.underlying = underlying;
			var absTyParams:Array<Ty> = [];
			var tpi = 0;
			while (tpi < p.typed.typeParams.length) {
				absTyParams.push(Ty.TyParam(p.typed.typeParams[tpi]));
				tpi = tpi + 1;
			}
			var absTy = Ty.TyAbstract(p.typed.fullName, absTyParams, underlying);

			var fi = 0;
			while (fi < p.decl.fromTypes.length) {
				p.typed.fromTypes.push(resolveTypeRef(p.decl.fromTypes[fi]));
				fi = fi + 1;
			}
			var ti = 0;
			while (ti < p.decl.toTypes.length) {
				p.typed.toTypes.push(resolveTypeRef(p.decl.toTypes[ti]));
				ti = ti + 1;
			}

			// Map abstract members onto _Impl_ class statics (new -> _new)
			var fldIdx = 0;
			while (fldIdx < p.decl.fields.length) {
				var f = p.decl.fields[fldIdx];
				var isCtor = f.name == "new";
				var implFieldName = isCtor ? "_new" : f.name;
				var tf = resolveFieldSignature(f, implFieldName, true, isCtor ? absTy : null, absTy, p.decl.isExtern);
				// In Haxe, non-static non-ctor abstract methods become static methods on _Impl_
				// with a synthetic first parameter `this: Underlying`.
				if (!isCtor && !f.isStatic) {
					prependAbstractThisParam(tf, underlying, f.span);
				}
				if (AstMeta.hasMeta(f.meta, "from")) {
					p.typed.fromFieldCount = p.typed.fromFieldCount + 1;
					recordAbstractFromType(p.typed, tf.kind);
				}
				if (AstMeta.hasMeta(f.meta, "to")) {
					p.typed.toFieldCount = p.typed.toFieldCount + 1;
					recordAbstractToType(p.typed, tf.kind);
				}
				p.impl.statics.push(tf);
				var absPb:PendingFieldBody = {
					fieldDecl: f,
					typedField: tf,
					ownerClass: p.impl,
					imports: p.imports,
					isCtor: isCtor,
					isAbstractImpl: true,
					abstractTy: absTy,
					abstractUnderlying: underlying
				};
				this.pendingBodies.push(absPb);
				if (f.isInline && !isCtor) {
					this.inlineMethods.set(p.impl.fullName + "::" + f.name, absPb);
					this.inlineMethods.set(p.typed.fullName + "::" + f.name, absPb);
					this.inlineMethods.set(p.typed.fullName + "#" + f.name, absPb);
				} else if (isCtor) {
					this.inlineAbstractCtors.set(p.typed.fullName, absPb);
				}
				if (!isCtor) {
					registerAbstractOpMeta(p.typed.fullName, f.meta, f.name);
				}
				fldIdx = fldIdx + 1;
			}

			this.scope.popTypeParams();
			i = i + 1;
		}
	}

	function resolveAllInterfaces():Void {
		var i = 0;
		while (i < this.pendingInterfaces.length) {
			var p = this.pendingInterfaces[i];
			this.scope.currentImports = p.imports;
			this.scope.pushTypeParams(p.typed.typeParams);
			resolveTypeParamConstraints(p.decl.typeParams, p.typed.typeParams);
			var si = 0;
			while (si < p.decl.superInterfaces.length) {
				p.typed.interfaces.push(resolveTypeRef(p.decl.superInterfaces[si]));
				si = si + 1;
			}
			var fi = 0;
			while (fi < p.decl.fields.length) {
				var f = p.decl.fields[fi];
				var tf = resolveFieldSignature(f, f.name, f.isStatic, null, null, p.decl.isExtern);
				if (f.isStatic) {
					p.typed.statics.push(tf);
				} else {
					p.typed.fields.push(tf);
				}
				fi = fi + 1;
			}
			synthesizePropertyGetters(p.decl.fields, p.typed.fields, p.typed.statics, p.decl.span);
			this.scope.popTypeParams();
			i = i + 1;
		}
	}

	function resolveAllClasses():Void {
		var i = 0;
		while (i < this.pendingClasses.length) {
			var p = this.pendingClasses[i];
			var cls = p.typed;
			this.scope.currentImports = p.imports;
			this.scope.pushTypeParams(cls.typeParams);
			resolveTypeParamConstraints(p.decl.typeParams, cls.typeParams);
			if (p.decl.superClass != null) {
				p.typed.superClass = resolveTypeRef(p.decl.superClass);
			}
			var ii = 0;
			while (ii < p.decl.interfaces.length) {
				cls.interfaces.push(resolveTypeRef(p.decl.interfaces[ii]));
				ii = ii + 1;
			}

			var hasToString = false;
			var hasInstanceField = false;
			var hasInstanceInit = false;
			var hasSelfStatic = false;

			var fi = 0;
			while (fi < p.decl.fields.length) {
				var f = p.decl.fields[fi];
				var isCtor = f.name == "new";
				var tf = resolveFieldSignature(f, f.name, f.isStatic, isCtor ? Ty.TyVoid : null, null, p.decl.isExtern);
				if (isCtor) {
					cls.ctor = tf;
				} else if (f.isStatic) {
					cls.statics.push(tf);
					if (f.isFinal && isSelfStaticInit(f, p.decl.name)) {
						hasSelfStatic = true;
					}
				} else {
					cls.fields.push(tf);
					if (isInstanceVarField(f.kind)) {
						hasInstanceField = true;
						if (fieldHasInit(f.kind)) hasInstanceInit = true;
					} else if (f.name == "toString" && isZeroArgMethod(f.kind)) {
						hasToString = true;
					}
				}
				var clsPb:PendingFieldBody = {
					fieldDecl: f,
					typedField: tf,
					ownerClass: cls,
					imports: p.imports,
					isCtor: isCtor,
					isAbstractImpl: false,
					abstractTy: null,
					abstractUnderlying: null
				};
				this.pendingBodies.push(clsPb);
				if (f.isInline && !isCtor) {
					var ik = f.isStatic ? (cls.fullName + "::" + f.name) : (cls.fullName + "#" + f.name);
					this.inlineMethods.set(ik, clsPb);
				}
				fi = fi + 1;
			}

			// Synthesize toString():String for @:dataClass or singleton records matching std.RecordMember.build()
			var isDataCls = AstMeta.isDataClass(p.decl.meta);
			var isSingleton = !hasInstanceField && hasSelfStatic;
			if (!p.decl.isExtern && !hasToString && (isDataCls || isSingleton)) {
				var synthMeta:Array<MetaEntry> = [{name: "recordMember", isColon: true, params: [], span: p.decl.span}];
				var synthFunc:TypedFunc = {
					args: [],
					retTy: Ty.TyString,
					body: {
						kind: TypedExprKind.TReturn({
							kind: TypedExprKind.TConst(TypedConst.TCString(p.decl.name)),
							ty: Ty.TyString,
							span: p.decl.span,
							floatRole: FloatRole.FRNone
						}),
						ty: Ty.TyString,
						span: p.decl.span,
						floatRole: FloatRole.FRNone
					},
					span: p.decl.span
				};
				if (isDataCls) {
					this.pendingSynthToStrings.push({cls: cls, func: synthFunc, span: p.decl.span});
				}
				cls.fields.push({
					name: "toString",
					meta: synthMeta,
					isPublic: true,
					isStatic: false,
					isFinal: false,
					isInline: false,
					isMacro: false,
					isOverride: false,
					isExtern: false,
					ty: Ty.TyFn([], Ty.TyString),
					kind: TypedFieldKind.TFKMethod(synthFunc),
					init: null,
					declOrder: p.decl.fields.length + 1,
					span: p.decl.span
				});
			}

			// Synthesize default ctor new():Void when a class has instance field initializers and no explicit ctor
			if (!p.decl.isExtern && cls.ctor == null && hasInstanceInit) {
				var emptyCtor:TypedFunc = {
					args: [],
					retTy: Ty.TyVoid,
					body: {
						kind: TypedExprKind.TBlock([]),
						ty: Ty.TyVoid,
						span: p.decl.span,
						floatRole: FloatRole.FRNone
					},
					span: p.decl.span
				};
				cls.ctor = {
					name: "new",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: false,
					isInline: false,
					isMacro: false,
					isOverride: false,
					isExtern: false,
					ty: Ty.TyFn([], Ty.TyVoid),
					kind: TypedFieldKind.TFKMethod(emptyCtor),
					init: null,
					declOrder: 0,
					span: p.decl.span
				};
			}

			// Synthesize property getters (get_*) and closed-list @:build static table fields
			synthesizePropertyGetters(p.decl.fields, p.typed.fields, p.typed.statics, p.decl.span);
			synthesizeBuildFields(p.decl.meta, p.typed.statics, p.ast.filePath, p.decl.span);

			this.scope.popTypeParams();
			i = i + 1;
		}
	}

	function hasTypedFieldNamed(list:Array<TypedField>, name:String):Bool {
		var i = 0;
		while (i < list.length) {
			if (list[i].name == name) return true;
			i = i + 1;
		}
		return false;
	}

	static function isGetterVarField(kind:FieldKind):Bool {
		var res = false;
		switch (kind) {
			case FKVar(getter, _, _, _):
				res = isFieldAccessGet(getter);
			case FKFinal(_, _), FKFunc(_, _, _, _):
				res = false;
		}
		return res;
	}

	static function isFieldAccessGet(acc:typer.Ast.FieldAccess):Bool {
		var res = false;
		switch (acc) {
			case FAGet:
				res = true;
			case FADefault, FANull, FASet, FADynamic, FANever:
				res = false;
		}
		return res;
	}

	function synthesizePropertyGetters(
		astFields:Array<FieldDecl>,
		instFields:Array<TypedField>,
		statFields:Array<TypedField>,
		ownerSpan:Span
	):Void {
		var i = 0;
		while (i < astFields.length) {
			var f = astFields[i];
			if (isGetterVarField(f.kind)) {
				var gName = "get_" + f.name;
				var targetList = f.isStatic ? statFields : instFields;
				if (!hasTypedFieldNamed(targetList, gName)) {
					var propTy = this.scope.allocMono();
					var k = 0;
					while (k < targetList.length) {
						if (targetList[k].name == f.name) {
							propTy = targetList[k].ty;
							break;
						}
						k = k + 1;
					}
					var gf:TypedFunc = {
						args: [],
						retTy: propTy,
						body: null,
						span: f.span
					};
					targetList.push({
						name: gName,
						meta: [],
						isPublic: f.isPublic,
						isStatic: f.isStatic,
						isFinal: false,
						isInline: false,
						isMacro: false,
						isOverride: false,
						isExtern: f.isExtern,
						ty: Ty.TyFn([], propTy),
						kind: TypedFieldKind.TFKMethod(gf),
						init: null,
						declOrder: targetList.length + 1,
						span: f.span
					});
				}
			}
			i = i + 1;
		}
	}

	function pushSynthStaticVar(statics:Array<TypedField>, name:String, ty:Ty, span:Span):Void {
		if (hasTypedFieldNamed(statics, name)) return;
		statics.push({
			name: name,
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isMacro: false,
			isOverride: false,
			isExtern: false,
			ty: ty,
			kind: TypedFieldKind.TFKVar(false, false),
			init: null,
			declOrder: statics.length + 1,
			span: span
		});
	}

	function pushSynthStaticIntConst(statics:Array<TypedField>, name:String, value:Int, isPublic:Bool, span:Span):Void {
		if (hasTypedFieldNamed(statics, name)) return;
		statics.push({
			name: name,
			meta: [],
			isPublic: isPublic,
			isStatic: true,
			isFinal: true,
			isInline: true,
			isMacro: false,
			isOverride: false,
			isExtern: false,
			ty: Ty.TyInt,
			kind: TypedFieldKind.TFKVar(true, false),
			init: mkExpr(TypedExprKind.TConst(TypedConst.TCInt(value)), Ty.TyInt, span),
			declOrder: statics.length + 1,
			span: span
		});
	}

	function pushSynthDataTableVar(statics:Array<TypedField>, name:String, values:Null<Array<Int>>, span:Span):Void {
		pushSynthDataTableVarWithVis(statics, name, values, true, span);
	}

	function pushSynthDataTableVarWithVis(statics:Array<TypedField>, name:String, values:Null<Array<Int>>, isPublic:Bool, span:Span):Void {
		if (hasTypedFieldNamed(statics, name)) return;
		var arrTy = Ty.TyClass("Array", [Ty.TyInt]);
		var initExpr:Null<TypedExpr> = null;
		if (values != null) {
			var elems:Array<TypedExpr> = [];
			var i = 0;
			while (i < values.length) {
				elems.push(mkExpr(TypedExprKind.TConst(TypedConst.TCInt(values[i])), Ty.TyInt, span));
				i = i + 1;
			}
			initExpr = mkExpr(TypedExprKind.TArrayDecl(elems), arrTy, span);
		}
		statics.push({
			name: name,
			meta: [{name: ":dataTable", isColon: true, params: [], span: span}],
			isPublic: isPublic,
			isStatic: true,
			isFinal: true,
			isInline: false,
			isMacro: false,
			isOverride: false,
			isExtern: false,
			ty: arrTy,
			kind: TypedFieldKind.TFKVar(true, false),
			init: initExpr,
			declOrder: statics.length + 1,
			span: span
		});
	}

	function pushSynthStaticStringArrayVar(statics:Array<TypedField>, name:String, values:Null<Array<String>>, span:Span):Void {
		if (hasTypedFieldNamed(statics, name)) return;
		var arrTy = Ty.TyClass("Array", [Ty.TyString]);
		var initExpr:Null<TypedExpr> = null;
		if (values != null) {
			var elems:Array<TypedExpr> = [];
			var i = 0;
			while (i < values.length) {
				elems.push(mkExpr(TypedExprKind.TConst(TypedConst.TCString(values[i])), Ty.TyString, span));
				i = i + 1;
			}
			initExpr = mkExpr(TypedExprKind.TArrayDecl(elems), arrTy, span);
		}
		statics.push({
			name: name,
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: true,
			isInline: false,
			isMacro: false,
			isOverride: false,
			isExtern: false,
			ty: arrTy,
			kind: TypedFieldKind.TFKVar(true, false),
			init: initExpr,
			declOrder: statics.length + 1,
			span: span
		});
	}

	function extractTypedefAnonFieldNames(fullName:String, span:Span):Null<Array<String>> {
		var i = 0;
		while (i < this.pendingTypedefs.length) {
			var pt = this.pendingTypedefs[i];
			if (pt.typed.fullName == fullName) {
				var cur = pt.decl.target;
				while (true) {
					switch (cur) {
						case TRParent(inner, _):
							cur = inner;
						case TRAnon(fields, _):
							var names:Array<String> = [];
							var fi = 0;
							while (fi < fields.length) {
								names.push(fields[fi].name);
								fi = fi + 1;
							}
							return names;
						case TRPath(_, _, _, _, _), TRFunction(_, _, _, _), TRIntersection(_, _), TROptional(_, _):
							reportDataTableError(fullName + " must resolve to an anonymous type", span);
							return null;
					}
				}
			}
			i = i + 1;
		}
		reportDataTableError("Typedef not found: " + fullName, span);
		return null;
	}

	function reportDataTableError(msg:String, span:Span):Void {
		this.diags.push(Diagnostics.error(DiagCode.DCModNotFound, msg, span));
	}

	function resolveDataTablePath(path:String, sourceFilePath:String):String {
		if (Fs.exists(path) || StringTools.startsWith(path, "/")) {
			return path;
		}
		if (sourceFilePath.length == 0) {
			return path;
		}
		var dir = Path.dirname(sourceFilePath);
		var depth = 0;
		while (depth < 8 && dir.length > 0) {
			var candidate = Path.join(dir, path);
			if (Fs.exists(candidate)) {
				return candidate;
			}
			var parent = Path.dirname(dir);
			if (parent == dir) {
				break;
			}
			dir = parent;
			depth = depth + 1;
		}
		return path;
	}

	function readDataTableFile(path:String, sourceFilePath:String, span:Span):Null<String> {
		var resolved = resolveDataTablePath(path, sourceFilePath);
		if (!Fs.exists(resolved)) {
			reportDataTableError('Data file not found: $path', span);
			return null;
		}
		var content:Null<String> = null;
		switch (Fs.readText(resolved)) {
			case Ok(text):
				content = text;
			case Err(err):
				reportDataTableError('Failed to read data file $path: $err', span);
				content = null;
		}
		return content;
	}

	function readDataTableRanges(path:String, sourceFilePath:String, span:Span):Null<Array<Int>> {
		var content = readDataTableFile(path, sourceFilePath, span);
		if (content == null) return null;

		var rawLines = content.split("\n");
		var layout:Int = 0; // 0 = unset, 2 = pair, 3 = triple
		var hasPrevEnd = false;
		var prevEnd = 0;
		var values:Array<Int> = [];
		var dataLineCount = 0;

		var i = 0;
		while (i < rawLines.length) {
			var lineNum = i + 1;
			var line = rawLines[i];
			var commentIdx = line.indexOf("#");
			if (commentIdx >= 0) {
				line = line.substr(0, commentIdx);
			}
			line = StringTools.trim(line);
			if (line.length == 0) {
				i = i + 1;
				continue;
			}
			var parts:Array<String> = [];
			var segs = line.split("\t");
			var si = 0;
			while (si < segs.length) {
				var words = segs[si].split(" ");
				var wi = 0;
				while (wi < words.length) {
					if (words[wi].length > 0) {
						parts.push(words[wi]);
					}
					wi = wi + 1;
				}
				si = si + 1;
			}
			if (parts.length == 0) {
				i = i + 1;
				continue;
			}
			if (layout == 0) {
				if (parts.length != 2 && parts.length != 3) {
					reportDataTableError('$path:$lineNum: first data line must have 2 (pair) or 3 (triple) fields, got ${parts.length}', span);
					return null;
				}
				layout = parts.length;
			} else if (parts.length != layout) {
				reportDataTableError('$path:$lineNum: line has ${parts.length} fields, expected $layout for this file layout', span);
				return null;
			}
			dataLineCount = dataLineCount + 1;

			var parsed:Array<Int> = [];
			var pi = 0;
			while (pi < parts.length) {
				var pv = parseDataTableHexInt(parts[pi], path, lineNum, span);
				if (pv == null) return null;
				parsed.push(pv);
				pi = pi + 1;
			}
			var start = parsed[0];
			var end = parsed[1];
			if (start > end) {
				reportDataTableError('$path:$lineNum: record START ($start) exceeds END ($end)', span);
				return null;
			}
			if (hasPrevEnd && start <= prevEnd) {
				reportDataTableError('$path:$lineNum: record START ($start) must be strictly greater than previous END ($prevEnd)', span);
				return null;
			}
			hasPrevEnd = true;
			prevEnd = end;

			var vi = 0;
			while (vi < parsed.length) {
				values.push(parsed[vi]);
				vi = vi + 1;
			}
			i = i + 1;
		}
		if (dataLineCount == 0) {
			reportDataTableError('$path: data file is empty', span);
			return null;
		}
		return values;
	}

	function readDataTableCodeUnits(path:String, sourceFilePath:String, span:Span):Null<Array<Int>> {
		var content = readDataTableFile(path, sourceFilePath, span);
		if (content == null) return null;
		if (content.length == 0) {
			reportDataTableError('$path: data file is empty', span);
			return null;
		}
		var values:Array<Int> = [];
		var i = 0;
		while (i < content.length) {
			var code = content.charCodeAt(i);
			if (code != null) {
				values.push(code);
			}
			i = i + 1;
		}
		return values;
	}

	function parseDataTableHexInt(token:String, file:String, lineNum:Int, span:Span):Null<Int> {
		var s = StringTools.trim(token);
		var isNegative = false;
		if (StringTools.startsWith(s, "-")) {
			isNegative = true;
			s = s.substr(1);
		}
		if (StringTools.startsWith(s, "0x") || StringTools.startsWith(s, "0X")) {
			s = s.substr(2);
		}
		if (s.length == 0) {
			reportDataTableError('$file:$lineNum: invalid integer value "$token"', span);
			return null;
		}
		var val:Float = 0;
		var i = 0;
		while (i < s.length) {
			var c = s.charCodeAt(i);
			var digit = -1;
			if (c != null) {
				if (c >= 48 && c <= 57) digit = c - 48;
				else if (c >= 97 && c <= 102) digit = c - 97 + 10;
				else if (c >= 65 && c <= 70) digit = c - 65 + 10;
			}
			if (digit < 0) {
				reportDataTableError('$file:$lineNum: invalid hexadecimal character in "$token"', span);
				return null;
			}
			val = val * 16 + digit;
			i = i + 1;
		}
		if (isNegative) {
			val = -val;
		}
		if (val < -2147483648.0 || val > 2147483647.0) {
			reportDataTableError('$file:$lineNum: value "$token" is outside signed 32-bit Int range', span);
			return null;
		}
		return Std.int(val);
	}

	function extractBuildCallName(e:Expr):String {
		var res = "";
		switch (e.kind) {
			case EField(target, field, _):
				var prefix = extractBuildCallName(target);
				res = prefix.length > 0 ? prefix + "." + field : field;
			case EIdent(name):
				res = name;
			case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _), EBool(_),
				ENull, EThis, ESuper, EIndex(_, _), EArray(_), EMap(_), EObject(_),
				ENew(_, _), ECall(_, _), EBinOp(_, _, _), EUnOp(_, _, _), EParent(_),
				EBlock(_), EIf(_, _, _), ETernary(_, _, _), ESwitch(_, _, _),
				EFor(_, _, _), EWhile(_, _, _), EBreak, EContinue, EReturn(_),
				ETry(_, _), EThrow(_), ELocalVar(_, _, _, _), EFunction(_, _, _, _, _),
				ECast(_, _), ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
				res = "";
		}
		return res;
	}

	function synthesizeBuildCall(expr:Expr, statics:Array<TypedField>, sourceFilePath:String, span:Span):Bool {
		var didRun = false;
		switch (expr.kind) {
			case ECall(callee, args):
				applyBuildCall(callee, args, statics, sourceFilePath, span);
				didRun = true;
			case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _), EBool(_),
				ENull, EIdent(_), EThis, ESuper, EField(_, _, _), EIndex(_, _), EArray(_),
				EMap(_), EObject(_), ENew(_, _), EBinOp(_, _, _), EUnOp(_, _, _),
				EParent(_), EBlock(_), EIf(_, _, _), ETernary(_, _, _), ESwitch(_, _, _),
				EFor(_, _, _), EWhile(_, _, _), EBreak, EContinue, EReturn(_), ETry(_, _),
				EThrow(_), ELocalVar(_, _, _, _), EFunction(_, _, _, _, _),
				ECast(_, _), ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
				didRun = false;
		}
		return didRun;
	}

	function extractStringLit(expr:Expr):Null<String> {
		var res:Null<String> = null;
		switch (expr.kind) {
			case EString(s):
				res = s;
			case EInt(_, _), EFloat(_), EInterpString(_), ERegex(_, _), EBool(_),
				ENull, EIdent(_), EThis, ESuper, EField(_, _, _), EIndex(_, _),
				EArray(_), EMap(_), EObject(_), ENew(_, _), ECall(_, _),
				EBinOp(_, _, _), EUnOp(_, _, _), EParent(_), EBlock(_),
				EIf(_, _, _), ETernary(_, _, _), ESwitch(_, _, _), EFor(_, _, _),
				EWhile(_, _, _), EBreak, EContinue, EReturn(_), ETry(_, _),
				EThrow(_), ELocalVar(_, _, _, _), EFunction(_, _, _, _, _),
				ECast(_, _), ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
				res = null;
		}
		return res;
	}

	function applyBuildCall(callee:Expr, args:Array<Expr>, statics:Array<TypedField>, sourceFilePath:String, span:Span):Void {
		var fnName = extractBuildCallName(callee);
		if (fnName == "DataTables.rangesField" || fnName == "DataTables.codeUnitsField") {
			if (args.length >= 2) {
				var dataPath = extractStringLit(args[0]);
				var fieldName = extractStringLit(args[1]);
				if (fieldName != null) {
					var values:Null<Array<Int>> = null;
					if (dataPath != null) {
						values = fnName == "DataTables.rangesField"
							? readDataTableRanges(dataPath, sourceFilePath, span)
							: readDataTableCodeUnits(dataPath, sourceFilePath, span);
					}
					pushSynthDataTableVar(statics, fieldName, values, span);
				}
			}
		} else if (fnName == "UnicodePropertyTables.build") {
			var readFailed = false;
			var result = BuildTableLowering.buildUnicodePropertyTables(function(dataPath:String):Null<String> {
				var content = readDataTableFile(dataPath, sourceFilePath, span);
				if (content == null) readFailed = true;
				return content;
			});
			if (readFailed) {
				pushSynthStaticIntConst(statics, "GROUPS", 0, false, span);
				pushSynthStaticIntConst(statics, "PAGES", 0, false, span);
				pushSynthStaticIntConst(statics, "OFFSETS", 0, false, span);
				pushSynthStaticIntConst(statics, "ASCII", 0, false, span);
				pushSynthStaticIntConst(statics, "ENDS", 0, false, span);
				pushSynthStaticIntConst(statics, "IDS", 0, false, span);
				pushSynthStaticIntConst(statics, "PROPERTIES", 0, false, span);
				pushSynthStaticIntConst(statics, "SCRIPT_IDS", 0, false, span);
				pushSynthStaticIntConst(statics, "SCRIPTS", 0, false, span);
				pushSynthDataTableVarWithVis(statics, "DATA", null, false, span);
			} else if (result.error != null) {
				reportDataTableError(result.error, span);
				pushSynthStaticIntConst(statics, "GROUPS", 0, false, span);
				pushSynthStaticIntConst(statics, "PAGES", 0, false, span);
				pushSynthStaticIntConst(statics, "OFFSETS", 0, false, span);
				pushSynthStaticIntConst(statics, "ASCII", 0, false, span);
				pushSynthStaticIntConst(statics, "ENDS", 0, false, span);
				pushSynthStaticIntConst(statics, "IDS", 0, false, span);
				pushSynthStaticIntConst(statics, "PROPERTIES", 0, false, span);
				pushSynthStaticIntConst(statics, "SCRIPT_IDS", 0, false, span);
				pushSynthStaticIntConst(statics, "SCRIPTS", 0, false, span);
				pushSynthDataTableVarWithVis(statics, "DATA", null, false, span);
			} else {
				var oi = 0;
				while (oi < result.offsets.length) {
					var off = result.offsets[oi];
					pushSynthStaticIntConst(statics, off.name, off.value, false, span);
					oi = oi + 1;
				}
				pushSynthDataTableVarWithVis(statics, "DATA", result.data, false, span);
			}
		} else if (fnName == "HyphenationTables.texPatternFields") {
			var texPath = args.length >= 1 ? extractStringLit(args[0]) : null;
			var patternUnits:Null<Array<Int>> = null;
			var exceptionUnits:Null<Array<Int>> = null;
			if (texPath != null) {
				var content = readDataTableFile(texPath, sourceFilePath, span);
				if (content != null) {
					var result = BuildTableLowering.buildHyphenationTables(content, texPath);
					if (result.error != null) {
						reportDataTableError(result.error, span);
					} else {
						patternUnits = result.patternUnits;
						exceptionUnits = result.exceptionUnits;
					}
				}
			} else {
				reportDataTableError("HyphenationTables.texPatternFields requires a string literal path", span);
			}
			pushSynthDataTableVar(statics, "PATTERN_UNITS", patternUnits, span);
			pushSynthDataTableVar(statics, "EXCEPTION_UNITS", exceptionUnits, span);
		} else if (fnName == "org.tiqian.protocol.ParagraphRequestFieldsMacro.build" || fnName == "ParagraphRequestFieldsMacro.build") {
			var names = extractTypedefAnonFieldNames("org.tiqian.protocol.ParagraphRequest", span);
			pushSynthStaticStringArrayVar(statics, "NAMES", names, span);
		}
	}

	function synthesizeBuildFields(meta:Array<MetaEntry>, statics:Array<TypedField>, sourceFilePath:String, span:Span):Void {
		var mi = 0;
		while (mi < meta.length) {
			var m = meta[mi];
			if (m.name == "build" && m.params.length >= 1) {
				synthesizeBuildCall(m.params[0], statics, sourceFilePath, span);
			}
			mi = mi + 1;
		}
	}

	static function isZeroArgMethod(kind:FieldKind):Bool {
		var res = false;
		switch (kind) {
			case FKFunc(_, params, _, _):
				res = params.length == 0;
			case FKVar(_, _, _, _), FKFinal(_, _):
				res = false;
		}
		return res;
	}

	static function stripExprDecorations(e:Expr):Expr {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case EParent(inner):
					cur = inner;
				case EMeta(_, inner):
					cur = inner;
				case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
					EBool(_), ENull, EIdent(_), EThis, ESuper, EField(_, _, _),
					EIndex(_, _), EArray(_), EMap(_), EObject(_), ENew(_, _),
					ECall(_, _), EBinOp(_, _, _), EUnOp(_, _, _), EBlock(_),
					EIf(_, _, _), ETernary(_, _, _), ESwitch(_, _, _), EFor(_, _, _),
					EWhile(_, _, _), EBreak, EContinue, EReturn(_), ETry(_, _),
					EThrow(_), ELocalVar(_, _, _, _), EFunction(_, _, _, _, _),
					ECast(_, _), ETypeCheck(_, _), EUntyped(_):
					return cur;
			}
		}
		return cur;
	}

	function isSelfStaticInit(f:FieldDecl, className:String):Bool {
		var tyRef:Null<TypeRef> = null;
		var init:Null<Expr> = null;
		switch (f.kind) {
			case FKVar(_, _, t, e):
				tyRef = t;
				init = e;
			case FKFinal(t, e):
				tyRef = t;
				init = e;
			case FKFunc(_, _, _, _):
				tyRef = null;
				init = null;
		}
		if (tyRef == null || init == null || !isTypeRefNamed(tyRef, className)) {
			return false;
		}
		var unwrapped = stripExprDecorations(init);
		var res = false;
		switch (unwrapped.kind) {
			case ENew(ref, args):
				res = args.length == 0 && isTypeRefNamed(ref, className);
			case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
				EBool(_), ENull, EIdent(_), EThis, ESuper, EField(_, _, _),
				EIndex(_, _), EArray(_), EMap(_), EObject(_), ECall(_, _),
				EBinOp(_, _, _), EUnOp(_, _, _), EParent(_), EBlock(_),
				EIf(_, _, _), ETernary(_, _, _), ESwitch(_, _, _), EFor(_, _, _),
				EWhile(_, _, _), EBreak, EContinue, EReturn(_), ETry(_, _),
				EThrow(_), ELocalVar(_, _, _, _), EFunction(_, _, _, _, _),
				ECast(_, _), ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
				res = false;
		}
		return res;
	}

	static function isTypeRefNamed(ref:TypeRef, className:String):Bool {
		var res = false;
		switch (ref) {
			case TRPath(_, name, _, _, _): res = name == className;
			case TRFunction(_, _, _, _), TRAnon(_, _), TRIntersection(_, _), TROptional(_, _), TRParent(_, _): res = false;
		}
		return res;
	}

	function resolveVarFieldSig(f:FieldDecl, overrideName:String, isPublic:Bool, isStatic:Bool, isExtern:Bool, tyRef:Null<TypeRef>):TypedField {
		var fTy:Ty;
		if (tyRef != null) {
			fTy = resolveTypeRef(tyRef);
		} else if (isDataTablesBuildMeta(f.meta)) {
			fTy = Ty.TyClass("Array", [Ty.TyInt]);
		} else {
			fTy = this.scope.allocMono();
		}
		return {
			name: overrideName,
			meta: f.meta,
			isPublic: isPublic,
			isStatic: isStatic,
			isFinal: f.isFinal,
			isInline: f.isInline,
			isMacro: f.isMacro,
			isOverride: f.isOverride,
			isExtern: isExtern,
			ty: fTy,
			kind: TypedFieldKind.TFKVar(f.isFinal, false),
			init: null,
			declOrder: f.declOrder,
			span: f.span
		};
	}

	function resolveFinalFieldSig(f:FieldDecl, overrideName:String, isPublic:Bool, isStatic:Bool, isExtern:Bool, tyRef:Null<TypeRef>):TypedField {
		var fTy:Ty;
		if (tyRef != null) {
			fTy = resolveTypeRef(tyRef);
		} else if (isDataTablesBuildMeta(f.meta)) {
			fTy = Ty.TyClass("Array", [Ty.TyInt]);
		} else {
			fTy = this.scope.allocMono();
		}
		return {
			name: overrideName,
			meta: f.meta,
			isPublic: isPublic,
			isStatic: isStatic,
			isFinal: true,
			isInline: f.isInline,
			isMacro: f.isMacro,
			isOverride: f.isOverride,
			isExtern: isExtern,
			ty: fTy,
			kind: TypedFieldKind.TFKVar(true, true),
			init: null,
			declOrder: f.declOrder,
			span: f.span
		};
	}

	function resolveFuncFieldSig(
		f:FieldDecl,
		overrideName:String,
		isPublic:Bool,
		isStatic:Bool,
		isExtern:Bool,
		overrideRet:Null<Ty>,
		selfAbsTy:Null<Ty>,
		mTypeParams:Array<TypeParamDecl>,
		params:Array<FuncParam>,
		retRef:Null<TypeRef>
	):TypedField {
		var mtpInfos = allocTypeParamInfos(mTypeParams);
		this.scope.pushTypeParams(mtpInfos);
		resolveTypeParamConstraints(mTypeParams, mtpInfos);
		var args:Array<TypedVar> = [];
		var fnArgs:Array<FnArg> = [];
		var defaultArgParams:Array<Expr> = [];
		var ai = 0;
		while (ai < params.length) {
			var prm = params[ai];
			var isOpt = prm.isOptional || prm.defaultExpr != null;
			var prmTy:Ty;
			if (f.isMacro) {
				prmTy = Ty.TyDynamic(null);
			} else {
				var rawPrmTy = prm.ty != null ? resolveTypeRef(prm.ty) : this.scope.allocMono();
				prmTy = wrapOptionalParamTy(rawPrmTy, prm.isOptional, prm.hasQuestionMark, prm.defaultExpr);
			}
			var v = this.scope.allocVar(prm.name, prmTy, false, FloatRole.FRNone, prm.span);
			if (isOpt) {
				v.isOptional = true;
			}
			if (!f.isMacro && prm.defaultExpr != null) {
				var isBodyless = switch (f.kind) {
					case FKFunc(_, _, _, body): body == null;
					case _: false;
				};
				if (isBodyless) {
					var defTyped = inferExpr(prm.defaultExpr, prmTy);
					v.defaultExpr = defTyped;
					var defSpec = defaultArgSpecOfExpr(defTyped);
					if (defSpec != null) {
						defaultArgParams.push({kind: ExprKind.EString(Std.string(ai) + "=" + defSpec), span: defTyped.span});
					}
				}
			}
			args.push(v);
			fnArgs.push({name: prm.name, ty: prmTy, isOptional: isOpt});
			ai = ai + 1;
		}
		var fieldMeta = f.meta;
		if (defaultArgParams.length > 0 && !hasFieldMetaName(fieldMeta, ":defaultArgs")) {
			fieldMeta = fieldMeta.copy();
			fieldMeta.push({
				name: ":defaultArgs",
				isColon: true,
				params: defaultArgParams,
				span: f.span
			});
		}
		var retTy:Ty;
		if (f.isMacro) {
			retTy = Ty.TyDynamic(null);
		} else if (overrideRet != null) {
			retTy = overrideRet;
		} else if (retRef != null) {
			retTy = resolveTypeRef(retRef);
		} else if (f.name == "new" && selfAbsTy == null) {
			retTy = Ty.TyVoid;
		} else {
			retTy = this.scope.allocMono();
		}
		this.scope.popTypeParams();
		var fnTy = Ty.TyFn(fnArgs, retTy);
		return {
			name: overrideName,
			meta: fieldMeta,
			isPublic: isPublic,
			isStatic: isStatic,
			isFinal: f.isFinal,
			isInline: f.isInline,
			isMacro: f.isMacro,
			isOverride: f.isOverride,
			isExtern: isExtern,
			ty: fnTy,
			kind: TypedFieldKind.TFKMethod({args: args, retTy: retTy, body: null, span: f.span}),
			init: null,
			declOrder: f.declOrder,
			span: f.span
		};
	}

	function resolveFieldSignature(
		f:FieldDecl,
		overrideName:String,
		forceStatic:Bool,
		overrideRet:Null<Ty>,
		selfAbsTy:Null<Ty>,
		ownerExtern:Bool
	):TypedField {
		var isStatic = forceStatic || f.isStatic;
		var isExtern = ownerExtern || f.isExtern;
		var isPublic = f.isPublic || (!f.isPrivate && !isExtern && f.name == "new");
		var res:Null<TypedField> = null;
		switch (f.kind) {
			case FKVar(_, _, tyRef, _):
				res = resolveVarFieldSig(f, overrideName, isPublic, isStatic, isExtern, tyRef);
			case FKFinal(tyRef, _):
				res = resolveFinalFieldSig(f, overrideName, isPublic, isStatic, isExtern, tyRef);
			case FKFunc(mTypeParams, params, retRef, _):
				res = resolveFuncFieldSig(f, overrideName, isPublic, isStatic, isExtern, overrideRet, selfAbsTy, mTypeParams, params, retRef);
		}
		if (res == null) {
			return resolveVarFieldSig(f, overrideName, isPublic, isStatic, isExtern, null);
		}
		return res;
	}

	function isDataTablesBuildMeta(meta:Array<MetaEntry>):Bool {
		var i = 0;
		while (i < meta.length) {
			if (meta[i].name == "build") {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	// ---- TypeRef Resolution ----

	function resolveIntersectionTypes(types:Array<TypeRef>):Ty {
		var fields:Array<AnonField> = [];
		var seen = new HashMap<String, Bool>();
		var i = 0;
		while (i < types.length) {
			var rt = TyUtil.follow(resolveTypeRef(types[i]));
			appendAnonFields(rt, seen, fields);
			i = i + 1;
		}
		return Ty.TyAnon(fields);
	}

	static function appendAnonFields(rt:Ty, seen:HashMap<String, Bool>, fields:Array<AnonField>):Bool {
		var didAppend = false;
		switch (rt) {
			case TyAnon(afs):
				appendAnonFieldList(afs, seen, fields);
				didAppend = true;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyFn(_, _),
				TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				didAppend = false;
		}
		return didAppend;
	}

	static function appendAnonFieldList(afs:Array<AnonField>, seen:HashMap<String, Bool>, fields:Array<AnonField>):Void {
		var k = 0;
		while (k < afs.length) {
			if (!seen.exists(afs[k].name)) {
				seen.set(afs[k].name, true);
				fields.push(afs[k]);
			}
			k = k + 1;
		}
	}

	function resolveAnonTypeDecls(decls:Array<typer.Ast.AnonFieldDecl>):Ty {
		var fields:Array<AnonField> = [];
		var i = 0;
		while (i < decls.length) {
			var d = decls[i];
			fields.push({
				name: d.name,
				ty: resolveTypeRef(d.ty),
				isOptional: d.isOptional,
				isFinal: d.isFinal
			});
			i = i + 1;
		}
		return Ty.TyAnon(fields);
	}

	static function isOptionalTypeRef(ref:TypeRef):Bool {
		var res = false;
		switch (ref) {
			case TROptional(_, _): res = true;
			case TRPath(_, _, _, _, _), TRFunction(_, _, _, _), TRAnon(_, _), TRIntersection(_, _), TRParent(_, _): res = false;
		}
		return res;
	}

	static function isVoidType(ty:Ty):Bool {
		var res = false;
		switch (ty) {
			case TyVoid: res = true;
			case TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyFn(_, _), TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError: res = false;
		}
		return res;
	}

	function resolveFunctionTypeRef(args:Array<TypeRef>, argNames:Array<Null<String>>, ret:TypeRef):Ty {
		var fnArgs:Array<FnArg> = [];
		var i = 0;
		while (i < args.length) {
			var aRef = args[i];
			var isOpt = isOptionalTypeRef(aRef);
			var aTy = resolveTypeRef(aRef);
			var isSingleVoid = args.length == 1 && isVoidType(aTy);
			if (!isSingleVoid) {
				var aName = (i < argNames.length && argNames[i] != null) ? argNames[i] : "";
				fnArgs.push({name: aName, ty: aTy, isOptional: isOpt});
			}
			i = i + 1;
		}
		return Ty.TyFn(fnArgs, resolveTypeRef(ret));
	}

	function resolvePathTypeRef(pack:Array<String>, name:String, sub:Null<String>, params:Array<TypeRef>):Ty {
		var resolvedParams:Array<Ty> = [];
		var pi = 0;
		while (pi < params.length) {
			resolvedParams.push(resolveTypeRef(params[pi]));
			pi = pi + 1;
		}
		var targetName = sub != null ? sub : name;
		// Check primitive names first when unqualified
		if (pack.length == 0 && sub == null) {
			if (name == "Void") return Ty.TyVoid;
			if (name == "Bool") return Ty.TyBool;
			if (name == "Int") return Ty.TyInt;
			if (name == "Float") return Ty.TyFloat;
			if (name == "String") return Ty.TyString;
			if (name == "__Error__") return Ty.TyError;
			if (name == "Dynamic") {
				return resolvedParams.length == 1 ? Ty.TyDynamic(resolvedParams[0]) : Ty.TyDynamic(null);
			}
			if (name == "Null" && resolvedParams.length == 1) {
				return Ty.TyNull(resolvedParams[0]);
			}
			if (name == "Any") return Ty.TyAbstract("Any", [], Ty.TyDynamic(null));
			var tp = this.scope.lookupTypeParam(name);
			if (tp != null) {
				return tp;
			}
		}
		var fullName = resolveTypePath(pack, name, sub);
		return constructNamedTy(fullName, resolvedParams, targetName);
	}

	public function resolveTypeRef(ref:TypeRef):Ty {
		var res = Ty.TyError;
		switch (ref) {
			case TRParent(inner, _):
				res = resolveTypeRef(inner);
			case TROptional(inner, _):
				res = Ty.TyNull(resolveTypeRef(inner));
			case TRIntersection(types, _):
				res = resolveIntersectionTypes(types);
			case TRAnon(decls, _):
				res = resolveAnonTypeDecls(decls);
			case TRFunction(args, argNames, ret, _):
				res = resolveFunctionTypeRef(args, argNames, ret);
			case TRPath(pack, name, sub, params, _):
				res = resolvePathTypeRef(pack, name, sub, params);
		}
		return res;
	}

	static function isNullExpr(expr:Expr):Bool {
		var res = false;
		switch (expr.kind) {
			case ENull: res = true;
			case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _), EBool(_),
				EIdent(_), EThis, ESuper, EField(_, _, _), EIndex(_, _), EArray(_),
				EMap(_), EObject(_), ENew(_, _), ECall(_, _), EBinOp(_, _, _),
				EUnOp(_, _, _), EParent(_), EBlock(_), EIf(_, _, _), ETernary(_, _, _),
				ESwitch(_, _, _), EFor(_, _, _), EWhile(_, _, _), EBreak, EContinue,
				EReturn(_), ETry(_, _), EThrow(_), ELocalVar(_, _, _, _),
				EFunction(_, _, _, _, _), ECast(_, _), ETypeCheck(_, _), EUntyped(_),
				EMeta(_, _): res = false;
		}
		return res;
	}

	function wrapOptionalParamTy(ty:Ty, isOptional:Bool, hasQuestionMark:Bool, defaultExpr:Null<Expr>):Ty {
		var isNullDefault = false;
		if (defaultExpr != null) {
			isNullDefault = isNullExpr(defaultExpr);
		}
		var shouldWrap = isOptional;
		if (defaultExpr != null) {
			shouldWrap = hasQuestionMark || isNullDefault;
		}
		if (!shouldWrap) {
			return ty;
		}
		var res = ty;
		switch (TyUtil.followMono(ty)) {
			case TyNull(_), TyDynamic(_): res = ty;
			case TyVoid, TyBool, TyInt, TyFloat, TyString,
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyFn(_, _), TyParam(_), TyMono(_), TyTypeRef(_), TyError:
				res = Ty.TyNull(ty);
		}
		return res;
	}

	function resolveTypePath(pack:Array<String>, name:String, sub:Null<String>):String {
		if (pack.length > 0) {
			var q = sub != null ? pack.join(".") + "." + sub : pack.join(".") + "." + name;
			if (isKnownType(q)) return q;
			if (sub != null) {
				var qPriv = pack.join(".") + "._" + name + "." + sub;
				if (isKnownType(qPriv)) return qPriv;
				var qAlt = pack.join(".") + "." + name + "." + sub;
				if (isKnownType(qAlt)) return qAlt;
			}
			var qNorm = resolveCanonicalTypePath(q);
			if (qNorm != null) return qNorm;
			return q;
		}
		var lookup = sub != null ? sub : name;
		var imps = this.scope.currentImports;
		if (imps != null) {
			var local = imps.localTypes.get(lookup);
			if (local != null) return local;
			var direct = imps.directTypes.get(lookup);
			if (direct != null) {
				if (isKnownType(direct)) return direct;
				var directNorm = resolveCanonicalTypePath(direct);
				if (directNorm != null) return directNorm;
				return direct;
			}
			if (imps.pack.length > 0) {
				var samePkg = imps.pack.join(".") + "." + lookup;
				if (isKnownType(samePkg)) return samePkg;
				var sameModPriv = imps.pack.join(".") + "._" + baseNameFromPath(imps.modulePath) + "." + lookup;
				if (isKnownType(sameModPriv)) return sameModPriv;
			}
			var wi = 0;
			while (wi < imps.wildcardPacks.length) {
				var w = imps.wildcardPacks[wi];
				var cand = w + "." + lookup;
				if (isKnownType(cand)) return cand;
				var candNorm = resolveCanonicalTypePath(cand);
				if (candNorm != null) return candNorm;
				wi = wi + 1;
			}
		}
		return lookup;
	}

	/**
	 * Resolves a Haxe module-qualified sub-type path `a.b.Mod.Sub` to its canonical
	 * Haxe type path: either `a.b.Sub` (public sub-type) or `a.b._Mod.Sub` (private sub-type).
	 */
	function resolveCanonicalTypePath(path:String):Null<String> {
		var parts = path.split(".");
		if (parts.length >= 2) {
			var typeName = parts[parts.length - 1];
			var modName = parts[parts.length - 2];
			var prefix:Array<String> = [];
			var i = 0;
			while (i < parts.length - 2) {
				prefix.push(parts[i]);
				i = i + 1;
			}
			// Try public sub-type: pkg.Sub
			var pubCand = prefix.length > 0 ? prefix.join(".") + "." + typeName : typeName;
			if (isKnownType(pubCand)) {
				return pubCand;
			}
			// Try private sub-type: pkg._Mod.Sub
			var privMod = StringTools.startsWith(modName, "_") ? modName : "_" + modName;
			var privCand = prefix.length > 0
				? prefix.join(".") + "." + privMod + "." + typeName
				: privMod + "." + typeName;
			if (isKnownType(privCand)) {
				return privCand;
			}
		}
		return null;
	}

	function isKnownType(fullName:String):Bool {
		return this.classesByName.exists(fullName)
			|| this.enumsByName.exists(fullName)
			|| this.typedefsByName.exists(fullName)
			|| this.abstractsByName.exists(fullName)
			|| this.builtins.hasType(fullName);
	}

	function constructNamedTy(fullName:String, params:Array<Ty>, shortName:String):Ty {
		var cls = this.classesByName.get(fullName);
		if (cls != null) {
			return cls.isInterface ? Ty.TyInterface(cls.fullName, params) : Ty.TyClass(cls.fullName, params);
		}
		var en = this.enumsByName.get(fullName);
		if (en != null) {
			return Ty.TyEnum(en.fullName, params);
		}
		var td = this.typedefsByName.get(fullName);
		if (td != null) {
			var target = td.target;
			if (td.typeParams.length > 0 && params.length == td.typeParams.length) {
				var isUnresolvedTarget = false;
				switch (TyUtil.followMono(td.target)) {
					case TyMono(_): isUnresolvedTarget = true;
					case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
						TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
						TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
						TyFn(_, _), TyParam(_), TyDynamic(_), TyTypeRef(_), TyError:
						isUnresolvedTarget = false;
				}
				if (isUnresolvedTarget) {
					var instTarget = this.scope.allocMono();
					switch (instTarget) {
						case TyMono(mv):
							this.pendingTypedefInsts.push({td: td, params: params, placeholder: mv});
						case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
							TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
							TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
							TyFn(_, _), TyParam(_), TyDynamic(_), TyTypeRef(_), TyError:
					}
					target = instTarget;
				} else {
					var tdMap = new HashMap<Int, Ty>();
					var tpi = 0;
					while (tpi < td.typeParams.length) {
						tdMap.set(td.typeParams[tpi].ownerId, params[tpi]);
						tpi = tpi + 1;
					}
					target = Unifier.substitute(td.target, tdMap);
				}
			}
			return Ty.TyTypedef(td.fullName, params, target);
		}
		var abs = this.abstractsByName.get(fullName);
		if (abs != null) {
			return Ty.TyAbstract(abs.fullName, params, abs.underlying);
		}
		var b = this.builtins.lookupType(fullName);
		if (b != null) {
			var bTy = Ty.TyClass(b.fullName, params);
			switch (b.kind) {
				case BTKClass: bTy = Ty.TyClass(b.fullName, params);
				case BTKInterface: bTy = Ty.TyInterface(b.fullName, params);
				case BTKEnum: bTy = Ty.TyEnum(b.fullName, params);
				case BTKAbstract: bTy = Ty.TyAbstract(b.fullName, params, Ty.TyDynamic(null));
				case BTKTypedef: bTy = Ty.TyTypedef(b.fullName, params, Ty.TyDynamic(null));
			}
			return bTy;
		}
		return Ty.TyClass(fullName, params);
	}

	// ---- Pass 3: Body Typing & Bidirectional Inference ----

	static function isPendingFieldInit(pb:PendingFieldBody):Bool {
		var res = false;
		switch (pb.fieldDecl.kind) {
			case FKVar(_, _, _, _), FKFinal(_, _): res = true;
			case FKFunc(_, _, _, _): res = false;
		}
		return res;
	}

	function typeAllBodies():Void {
		// Pass 3a: Type field initializers first so unannotated static/instance
		// fields bind their monomorphs before method bodies unify against them.
		var i = 0;
		while (i < this.pendingBodies.length) {
			if (isPendingFieldInit(this.pendingBodies[i])) {
				typeSingleBody(this.pendingBodies[i]);
			}
			i = i + 1;
		}
		// Pass 3b: Type method bodies.
		i = 0;
		while (i < this.pendingBodies.length) {
			if (!isPendingFieldInit(this.pendingBodies[i])) {
				typeSingleBody(this.pendingBodies[i]);
			}
			i = i + 1;
		}
	}

	static function isResultEnumTy(ty:Ty):Bool {
		var res = false;
		switch (TyUtil.follow(ty)) {
			case TyEnum(path, _):
				res = (path == "std.Result" || path == "Result");
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyAbstract(_, _, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
				TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = false;
		}
		return res;
	}

	static function isConcreteNonResultTy(ty:Ty):Bool {
		var res = false;
		switch (TyUtil.follow(Unifier.unwrapNull(TyUtil.follow(ty)))) {
			case TyEnum(path, _):
				res = (path != "std.Result" && path != "Result");
			case TyBool, TyInt, TyFloat, TyString,
				TyClass(_, _), TyInterface(_, _), TyAbstract(_, _, _),
				TyAnon(_), TyFn(_, _):
				res = true;
			case TyVoid, TyNull(_), TyTypedef(_, _, _),
				TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = false;
		}
		return res;
	}

	function reportTyMismatch(expected:Ty, actual:Ty, span:Span, context:String):Void {
		this.diags.push(Diagnostics.error(
			DiagCode.DCTyMismatch,
			context + ": expected " + TyUtil.formatCanonical(TyUtil.followMono(expected))
				+ ", got " + TyUtil.formatCanonical(TyUtil.followMono(actual)),
			span
		));
	}

	static function isTyError(ty:Ty):Bool {
		return switch (TyUtil.followMono(ty)) {
			case TyError: true;
			case TyNull(inner): isTyError(inner);
			case _: false;
		};
	}

	function commonTypeOrReport(a:Ty, b:Ty, span:Span, context:String):Ty {
		var res = this.unifier.commonType(a, b);
		if (isTyError(res) && !isTyError(a) && !isTyError(b)) {
			reportTyMismatch(a, b, span, context);
		}
		return res;
	}

	function unifyOrReportMismatch(expected:Ty, actual:Ty, span:Span, context:String):Bool {
		var ok = this.unifier.unify(expected, actual);
		if (!ok) {
			reportTyMismatch(expected, actual, span, context);
		}
		return ok;
	}

	function unifyOrReportResultMismatch(expected:Ty, actual:Ty, span:Span, context:String):Bool {
		var ok = this.unifier.unify(expected, actual);
		if (!ok && isResultEnumTy(actual) && isConcreteNonResultTy(expected)) {
			this.diags.push(Diagnostics.error(
				DiagCode.DCTyMismatch,
				context + ": expected " + TyUtil.formatCanonical(TyUtil.followMono(expected))
					+ ", got " + TyUtil.formatCanonical(TyUtil.followMono(actual))
					+ " (did you forget ResultTools.propagate(...)?)",
				span
			));
		}
		return ok;
	}

	function typeFieldInit(pb:PendingFieldBody, init:Null<Expr>):Void {
		if (init != null) {
			var typedInit = inferExpr(init, pb.typedField.ty);
			this.unifyOrReportResultMismatch(pb.typedField.ty, typedInit.ty, typedInit.span, "field initializer");
			pb.typedField.init = typedInit;
		}
	}

	function defaultMonoRetToVoid(retTy:Ty):Bool {
		var bound = false;
		switch (TyUtil.followMono(retTy)) {
			case TyMono(mv):
				mv.bind(Ty.TyVoid);
				bound = true;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyFn(_, _), TyParam(_), TyDynamic(_), TyTypeRef(_), TyError:
				bound = false;
		}
		return bound;
	}

	function typeFuncBodyMethod(pb:PendingFieldBody, func:TypedFunc, mTypeParams:Array<TypeParamDecl>, params:Array<FuncParam>, body:Expr):Void {
		var mtpInfos = allocTypeParamInfos(mTypeParams);
		this.scope.pushTypeParams(mtpInfos);
		this.scope.pushFunction();
		this.scope.pushReturnTy(func.retTy);
		var argOffset = 0;
		var ctorThisVar:Null<TypedVar> = null;
		if (pb.isAbstractImpl && !pb.isCtor && !pb.fieldDecl.isStatic && func.args.length > 0 && func.args[0].name == "this") {
			this.scope.defineLocal(func.args[0]);
			argOffset = 1;
		} else if (pb.isAbstractImpl && pb.abstractTy != null) {
			var thisVar = this.scope.allocVar("this", pb.abstractUnderlying != null ? pb.abstractUnderlying : pb.abstractTy, true, FloatRole.FRNone, pb.fieldDecl.span);
			this.scope.defineLocal(thisVar);
			if (pb.isCtor) {
				ctorThisVar = thisVar;
			}
		}
		var defaultArgParams:Array<Expr> = [];
		var ai = argOffset;
		while (ai < func.args.length) {
			this.scope.defineLocal(func.args[ai]);
			var pi = ai - argOffset;
			if (pi < params.length && params[pi].defaultExpr != null) {
				var defTyped = inferExpr(params[pi].defaultExpr, func.args[ai].ty);
				this.unifyOrReportResultMismatch(func.args[ai].ty, defTyped.ty, defTyped.span, "default argument");
				func.args[ai].defaultExpr = defTyped;
				var defSpec = defaultArgSpecOfExpr(defTyped);
				if (defSpec != null) {
					defaultArgParams.push({kind: ExprKind.EString(Std.string(ai) + "=" + defSpec), span: defTyped.span});
				}
			}
			ai = ai + 1;
		}
		if (defaultArgParams.length > 0 && !hasFieldMetaName(pb.typedField.meta, ":defaultArgs")) {
			pb.typedField.meta.push({
				name: ":defaultArgs",
				isColon: true,
				params: defaultArgParams,
				span: pb.fieldDecl.span
			});
		}
		var typedBody = inferExpr(body, null);
		if (pb.isAbstractImpl && pb.isCtor && pb.abstractTy != null) {
			var retThis = mkExpr(TypedExprKind.TReturn(mkExpr(TypedExprKind.TConst(TypedConst.TCThis), pb.abstractTy, pb.fieldDecl.span)), Ty.TyVoid, pb.fieldDecl.span);
			var initThis:Null<TypedExpr> = ctorThisVar != null ? mkExpr(TypedExprKind.TVar(ctorThisVar, null), Ty.TyVoid, pb.fieldDecl.span) : null;
			switch (typedBody.kind) {
				case TBlock(stmts):
					if (initThis != null) {
						stmts.unshift(initThis);
					}
					stmts.push(retThis);
				case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _),
					TUnOp(_, _, _), TField(_, _, _), TCall(_, _), TNew(_, _, _),
					TFunction(_), TVar(_, _), TIf(_, _, _), TWhile(_, _, _),
					TSwitch(_, _, _), TTry(_, _), TReturn(_), TBreak, TContinue,
					TThrow(_), TCast(_, _), TArrayDecl(_), TObjectDecl(_),
					TTypeExpr(_), TMeta(_, _), TEnumIndex(_), TEnumParameter(_, _, _, _):
					var wrapped:Array<TypedExpr> = [];
					if (initThis != null) {
						wrapped.push(initThis);
					}
					wrapped.push(typedBody);
					wrapped.push(retThis);
					typedBody = mkExpr(TypedExprKind.TBlock(wrapped), Ty.TyVoid, typedBody.span);
			}
		}
		func.body = typedBody;
		defaultMonoRetToVoid(func.retTy);
		this.scope.popReturnTy();
		this.scope.popScope();
		this.scope.popTypeParams();
	}

	function typeFuncBody(pb:PendingFieldBody, mTypeParams:Array<TypeParamDecl>, params:Array<FuncParam>, body:Null<Expr>):Bool {
		if (body == null) {
			return false;
		}
		var didRun = false;
		switch (pb.typedField.kind) {
			case TFKMethod(func):
				typeFuncBodyMethod(pb, func, mTypeParams, params, body);
				didRun = true;
			case TFKVar(_, _):
				didRun = false;
		}
		return didRun;
	}

	function typeSingleBody(pb:PendingFieldBody):Void {
		this.scope.currentImports = pb.imports;
		this.scope.pushClass(pb.ownerClass);
		this.scope.pushTypeParams(pb.ownerClass.typeParams);
		this.scope.pushStatic(pb.typedField.isStatic && !pb.isAbstractImpl);

		switch (pb.fieldDecl.kind) {
			case FKVar(_, _, _, init):
				typeFieldInit(pb, init);
			case FKFinal(_, init):
				typeFieldInit(pb, init);
			case FKFunc(mTypeParams, params, _, body):
				typeFuncBody(pb, mTypeParams, params, body);
		}

		this.scope.popStatic();
		this.scope.popTypeParams();
		this.scope.popClass();
	}

	function mkExpr(kind:TypedExprKind, ty:Ty, span:Span):TypedExpr {
		return {kind: kind, ty: ty, span: span, floatRole: FloatRole.FRNone};
	}

	function inferIntLit(value:String, expected:Null<Ty>, sp:Span):TypedExpr {
		var parsed = Std.parseInt(value);
		var expectsFloat = expected != null && isFloatType(TyUtil.follow(expected));
		if (expectsFloat) {
			var fval = Std.parseFloat(value);
			var int32Matches = parsed != null && !Math.isNaN(fval) && fval == ((parsed | 0) * 1.0);
			if (!int32Matches) {
				return {kind: TypedExprKind.TConst(TypedConst.TCFloat(value)), ty: Ty.TyFloat, span: sp, floatRole: FloatRole.FRNone};
			}
		}
		var intVal:Int = parsed != null ? parsed : 0;
		var fr = expectsFloat ? FloatRole.FRIntToFloat : FloatRole.FRNone;
		return {kind: TypedExprKind.TConst(TypedConst.TCInt(intVal)), ty: Ty.TyInt, span: sp, floatRole: fr};
	}

	static function isFloatType(ty:Ty):Bool {
		var res = false;
		switch (ty) {
			case TyFloat: res = true;
			case TyVoid, TyBool, TyInt, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyFn(_, _), TyParam(_), TyMono(_), TyDynamic(_),
				TyTypeRef(_), TyError: res = false;
		}
		return res;
	}

	function interpPartToTyped(part:ExprInterpPart, sp:Span):TypedExpr {
		var res:Null<TypedExpr> = null;
		switch (part) {
			case EIPText(text):
				res = mkExpr(TypedExprKind.TConst(TypedConst.TCString(text)), Ty.TyString, sp);
			case EIPExpr(inner):
				res = inferExpr(inner, null);
		}
		if (res == null) {
			return mkExpr(TypedExprKind.TConst(TypedConst.TCString("")), Ty.TyString, sp);
		}
		return res;
	}

	function inferInterpString(parts:Array<ExprInterpPart>, sp:Span):TypedExpr {
		var acc:Null<TypedExpr> = null;
		var i = 0;
		while (i < parts.length) {
			var partExpr = interpPartToTyped(parts[i], sp);
			if (acc == null) {
				acc = partExpr;
			} else {
				acc = mkExpr(TypedExprKind.TBinOp(BinOp.BOAdd, acc, partExpr), Ty.TyString, sp);
			}
			i = i + 1;
		}
		if (acc == null) {
			return mkExpr(TypedExprKind.TConst(TypedConst.TCString("")), Ty.TyString, sp);
		}
		return acc;
	}

	function inferThis(sp:Span):TypedExpr {
		if (this.inlineThisExpr != null) {
			return this.inlineThisExpr;
		}
		var localThis = this.scope.lookupLocal("this");
		if (localThis != null) {
			return mkExpr(TypedExprKind.TConst(TypedConst.TCThis), localThis.ty, sp);
		}
		var cls = this.scope.currentClass();
		var thisTy:Ty;
		if (cls != null) {
			var tps:Array<Ty> = [];
			var i = 0;
			while (i < cls.typeParams.length) {
				tps.push(Ty.TyParam(cls.typeParams[i]));
				i = i + 1;
			}
			thisTy = cls.isInterface ? Ty.TyInterface(cls.fullName, tps) : Ty.TyClass(cls.fullName, tps);
		} else {
			thisTy = this.scope.allocMono();
		}
		return mkExpr(TypedExprKind.TConst(TypedConst.TCThis), thisTy, sp);
	}

	static function extractExpectedArrayElem(ty:Ty):Null<Ty> {
		var res:Null<Ty> = null;
		switch (Unifier.unwrapNull(ty)) {
			case TyClass(n, ps):
				if ((n == "Array" || n == "haxe.ds.ReadOnlyArray" || n == "std.ReadOnlyArray" || n == "ReadOnlyArray") && ps.length == 1) {
					res = ps[0];
				} else {
					res = null;
				}
			case TyAbstract(n, ps, u):
				if ((n == "Array" || n == "haxe.ds.ReadOnlyArray" || n == "std.ReadOnlyArray" || n == "ReadOnlyArray") && ps.length == 1) {
					res = ps[0];
				} else {
					res = extractExpectedArrayElem(u);
				}
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyInterface(_, _), TyEnum(_, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
				TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = null;
		}
		return res;
	}

	function buildForLoopCond(iter:Expr, tIter:TypedExpr, iterElemTy:Ty):TypedExpr {
		if (!isIntervalExpr(iter) && isReadOnlyArrayTy(tIter.ty)) {
			var iterRetTy = Ty.TyClass("Iterator", [iterElemTy]);
			var iterField = mkExpr(TypedExprKind.TField(tIter, "iterator", false), Ty.TyFn([], iterRetTy), tIter.span);
			return mkExpr(TypedExprKind.TCall(iterField, []), iterRetTy, tIter.span);
		}
		return tIter;
	}

	function inferArrayCompFor(varName:String, iter:Expr, body:Expr, expectedElem:Null<Ty>, sp:Span):TypedExpr {
		var bounds = extractIntervalBounds(iter);
		if (bounds != null) {
			var tStart = inferExpr(bounds.start, Ty.TyInt);
			var tEnd = inferExpr(bounds.end, Ty.TyInt);
			this.scope.pushBlock();
			var startVar = this.scope.allocVar("_g", Ty.TyInt, false, FloatRole.FRNone, bounds.start.span);
			this.scope.defineLocal(startVar);
			var endVar = this.scope.allocVar("_g1", Ty.TyInt, false, FloatRole.FRNone, bounds.end.span);
			this.scope.defineLocal(endVar);
			var startDecl = mkExpr(TypedExprKind.TVar(startVar, tStart), Ty.TyVoid, bounds.start.span);
			var endDecl = mkExpr(TypedExprKind.TVar(endVar, tEnd), Ty.TyVoid, bounds.end.span);
			var loopCond = mkExpr(
				TypedExprKind.TBinOp(
					BinOp.BOLt,
					mkExpr(TypedExprKind.TLocal(startVar), Ty.TyInt, bounds.start.span),
					mkExpr(TypedExprKind.TLocal(endVar), Ty.TyInt, bounds.end.span)
				),
				Ty.TyBool,
				iter.span
			);
			this.scope.enterLoop();
			var loopVar = this.scope.allocVar(varName, Ty.TyInt, false, FloatRole.FRNone, sp);
			this.scope.defineLocal(loopVar);
			var incExpr = mkExpr(
				TypedExprKind.TUnOp(UnOp.UOInc, true, mkExpr(TypedExprKind.TLocal(startVar), Ty.TyInt, bounds.start.span)),
				Ty.TyInt,
				sp
			);
			var varDecl = mkExpr(TypedExprKind.TVar(loopVar, incExpr), Ty.TyVoid, sp);
			var tBody = inferArrayCompExpr(body, expectedElem);
			this.scope.exitLoop();
			this.scope.popScope();
			var loopBlock = mkExpr(TypedExprKind.TBlock([varDecl, tBody]), tBody.ty, sp);
			var whileExpr = mkExpr(TypedExprKind.TWhile(loopCond, loopBlock, false), tBody.ty, sp);
			return mkExpr(TypedExprKind.TBlock([startDecl, endDecl, whileExpr]), tBody.ty, sp);
		}
		var tIter = inferExpr(iter, null);
		var iterElemTy = resolveForElemType(iter, tIter.ty);
		if (isArrayOrReadOnlyTy(tIter.ty)) {
			this.scope.pushBlock();
			var idxVar = this.scope.allocVar("_g", Ty.TyInt, false, FloatRole.FRNone, sp);
			this.scope.defineLocal(idxVar);
			var arrVar = this.scope.allocVar("_g1", tIter.ty, false, FloatRole.FRNone, tIter.span);
			this.scope.defineLocal(arrVar);
			var idxDecl = mkExpr(TypedExprKind.TVar(idxVar, mkExpr(TypedExprKind.TConst(TypedConst.TCInt(0)), Ty.TyInt, sp)), Ty.TyVoid, sp);
			var arrDecl = mkExpr(TypedExprKind.TVar(arrVar, tIter), Ty.TyVoid, tIter.span);
			var lenExpr = mkExpr(TypedExprKind.TField(mkExpr(TypedExprKind.TLocal(arrVar), tIter.ty, tIter.span), "length", false), Ty.TyInt, tIter.span);
			var loopCond = mkExpr(
				TypedExprKind.TBinOp(
					BinOp.BOLt,
					mkExpr(TypedExprKind.TLocal(idxVar), Ty.TyInt, sp),
					lenExpr
				),
				Ty.TyBool,
				iter.span
			);
			this.scope.enterLoop();
			var loopVar = this.scope.allocVar(varName, iterElemTy, false, FloatRole.FRNone, sp);
			this.scope.defineLocal(loopVar);
			var incExpr = mkExpr(
				TypedExprKind.TUnOp(UnOp.UOInc, true, mkExpr(TypedExprKind.TLocal(idxVar), Ty.TyInt, sp)),
				Ty.TyInt,
				sp
			);
			var elemAccess = mkExpr(
				TypedExprKind.TArray(mkExpr(TypedExprKind.TLocal(arrVar), tIter.ty, tIter.span), incExpr),
				iterElemTy,
				sp
			);
			var varDecl = mkExpr(TypedExprKind.TVar(loopVar, elemAccess), Ty.TyVoid, sp);
			var tBody = inferArrayCompExpr(body, expectedElem);
			this.scope.exitLoop();
			this.scope.popScope();
			var loopBlock = mkExpr(TypedExprKind.TBlock([varDecl, tBody]), tBody.ty, sp);
			var whileExpr = mkExpr(TypedExprKind.TWhile(loopCond, loopBlock, false), tBody.ty, sp);
			return mkExpr(TypedExprKind.TBlock([idxDecl, arrDecl, whileExpr]), tBody.ty, sp);
		}
		var loopCond = buildForLoopCond(iter, tIter, iterElemTy);
		this.scope.pushBlock();
		this.scope.enterLoop();
		var loopVar = this.scope.allocVar(varName, iterElemTy, false, FloatRole.FRNone, sp);
		this.scope.defineLocal(loopVar);
		var varDecl = mkExpr(TypedExprKind.TVar(loopVar, null), iterElemTy, sp);
		var tBody = inferArrayCompExpr(body, expectedElem);
		this.scope.exitLoop();
		this.scope.popScope();
		var loopBlock = mkExpr(TypedExprKind.TBlock([varDecl, tBody]), tBody.ty, sp);
		return mkExpr(TypedExprKind.TWhile(loopCond, loopBlock, false), tBody.ty, sp);
	}

	function inferArrayCompExpr(expr:Expr, expectedElem:Null<Ty>):TypedExpr {
		var res:TypedExpr;
		switch (expr.kind) {
			case EFor(varName, iter, body):
				res = inferArrayCompFor(varName, iter, body, expectedElem, expr.span);
			case EWhile(cond, body, isDoWhile):
				var tc = inferExpr(cond, Ty.TyBool);
				this.scope.enterLoop();
				var tb = inferArrayCompExpr(body, expectedElem);
				this.scope.exitLoop();
				res = mkExpr(TypedExprKind.TWhile(tc, tb, isDoWhile), tb.ty, expr.span);
			case EIf(cond, thenBranch, elseBranch):
				var tc = inferExpr(cond, Ty.TyBool);
				var tt = inferArrayCompExpr(thenBranch, expectedElem);
				var te:Null<TypedExpr> = elseBranch != null ? inferArrayCompExpr(elseBranch, expectedElem) : null;
				var branchTy = te != null ? commonTypeOrReport(tt.ty, te.ty, expr.span, "if branches") : tt.ty;
				res = mkExpr(TypedExprKind.TIf(tc, tt, te), branchTy, expr.span);
			case EBlock(stmts):
				this.scope.pushBlock();
				var typedStmts:Array<TypedExpr> = [];
				var lastTy = expectedElem != null ? expectedElem : this.scope.allocMono();
				var si = 0;
				while (si < stmts.length) {
					var isLast = si == stmts.length - 1;
					var ts = isLast ? inferArrayCompExpr(stmts[si], expectedElem) : inferExpr(stmts[si], null);
					typedStmts.push(ts);
					if (isLast) {
						lastTy = ts.ty;
					}
					si = si + 1;
				}
				this.scope.popScope();
				res = mkExpr(TypedExprKind.TBlock(typedStmts), lastTy, expr.span);
			case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
				EBool(_), ENull, EIdent(_), EThis, ESuper, EField(_, _, _), EIndex(_, _),
				EArray(_), EMap(_), EObject(_), ENew(_, _), ECall(_, _), EBinOp(_, _, _),
				EUnOp(_, _, _), EParent(_), ETernary(_, _, _), ESwitch(_, _, _),
				EBreak, EContinue, EReturn(_), ETry(_, _), EThrow(_),
				ELocalVar(_, _, _, _), EFunction(_, _, _, _, _), ECast(_, _),
				ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
				res = inferExpr(expr, expectedElem);
		}
		return res;
	}

	function inferArray(elements:Array<Expr>, expected:Null<Ty>, sp:Span):TypedExpr {
		var expectedElem:Null<Ty> = null;
		if (expected != null) {
			expectedElem = extractExpectedArrayElem(TyUtil.follow(expected));
		}
		var elemTy = expectedElem != null ? expectedElem : this.scope.allocMono();
		var typedElems:Array<TypedExpr> = [];
		var i = 0;
		while (i < elements.length) {
			var te = inferArrayCompExpr(elements[i], expectedElem);
			if (i == 0 && expectedElem == null) {
				elemTy = te.ty;
			} else {
				elemTy = commonTypeOrReport(elemTy, te.ty, te.span, "array element");
			}
			typedElems.push(te);
			i = i + 1;
		}
		return mkExpr(TypedExprKind.TArrayDecl(typedElems), Ty.TyClass("Array", [elemTy]), sp);
	}

	function inferMap(entries:Array<typer.Ast.MapEntry>, sp:Span):TypedExpr {
		var kTy = this.scope.allocMono();
		var vTy = this.scope.allocMono();
		var stmts:Array<TypedExpr> = [];
		var i = 0;
		while (i < entries.length) {
			var tk = inferExpr(entries[i].key, null);
			var tv = inferExpr(entries[i].value, null);
			kTy = i == 0 ? tk.ty : commonTypeOrReport(kTy, tk.ty, tk.span, "map key");
			vTy = i == 0 ? tv.ty : commonTypeOrReport(vTy, tv.ty, tv.span, "map value");
			stmts.push(tk);
			stmts.push(tv);
			i = i + 1;
		}
		return mkExpr(TypedExprKind.TBlock(stmts), Ty.TyClass("haxe.ds.Map", [kTy, vTy]), sp);
	}

	static function fillExpectedAnonFields(ty:Ty, out:HashMap<String, AnonField>):Bool {
		var ok = false;
		switch (ty) {
			case TyAnon(afs):
				copyAnonFieldsToMap(afs, out);
				ok = true;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyFn(_, _),
				TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				ok = false;
		}
		return ok;
	}

	static function copyAnonFieldsToMap(afs:Array<AnonField>, out:HashMap<String, AnonField>):Void {
		var k = 0;
		while (k < afs.length) {
			out.set(afs[k].name, afs[k]);
			k = k + 1;
		}
	}

	function inferObject(fields:Array<typer.Ast.ObjectField>, expected:Null<Ty>, sp:Span):TypedExpr {
		var expectedFields = new HashMap<String, AnonField>();
		if (expected != null) {
			fillExpectedAnonFields(TyUtil.follow(Unifier.unwrapNull(expected)), expectedFields);
		}
		var typedFields:Array<TypedObjectField> = [];
		var anonFields:Array<AnonField> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			var expF = expectedFields.get(f.name);
			var expTy:Null<Ty> = expF != null ? expF.ty : null;
			var te = inferExpr(f.value, expTy);
			var fieldTy = te.ty;
			var fieldIsOpt = false;
			var fieldIsFinal = false;
			if (expF != null) {
				this.unifyOrReportResultMismatch(expF.ty, te.ty, te.span, "object field");
				var efFollow = TyUtil.followMono(expF.ty);
				var efUnwrapped = TyUtil.follow(Unifier.unwrapNull(efFollow));
				if (containsUnboundMono(fieldTy)) {
					fieldTy = efFollow;
				} else if (Unifier.isNullType(efFollow) && !Unifier.isNullType(fieldTy)) {
					var fFollow = TyUtil.followMono(fieldTy);
					var fCanon = TyUtil.formatCanonical(TyUtil.follow(fFollow));
					var eCanon = TyUtil.formatCanonical(efUnwrapped);
					if ((isFloatTy(efUnwrapped) && (isFloatTy(fFollow) || isIntTy(fFollow)))
						|| (fCanon != eCanon && this.unifier.isSubtype(fFollow, efUnwrapped))) {
						fieldTy = efFollow;
					}
				} else if (isFloatTy(efUnwrapped) && isIntTy(TyUtil.followMono(fieldTy))) {
					fieldTy = Ty.TyFloat;
				}
				fieldIsOpt = expF.isOptional;
				fieldIsFinal = expF.isFinal;
			}
			typedFields.push({name: f.name, expr: te, span: f.span});
			anonFields.push({name: f.name, ty: fieldTy, isOptional: fieldIsOpt, isFinal: fieldIsFinal});
			i = i + 1;
		}
		return mkExpr(TypedExprKind.TObjectDecl(typedFields), Ty.TyAnon(anonFields), sp);
	}

	static function newTargetClassName(targetTy:Ty):String {
		var res = TyUtil.formatCanonical(targetTy);
		switch (TyUtil.followMono(targetTy)) {
			case TyClass(n, _): res = n;
			case TyAbstract(n, _, _): res = n;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyInterface(_, _), TyEnum(_, _), TyTypedef(_, _, _),
				TyAnon(_), TyFn(_, _), TyParam(_), TyMono(_),
				TyDynamic(_), TyTypeRef(_), TyError:
				res = TyUtil.formatCanonical(targetTy);
		}
		return res;
	}

	static function newTargetTypeParams(targetTy:Ty):Array<Ty> {
		var res:Array<Ty> = [];
		switch (TyUtil.followMono(targetTy)) {
			case TyClass(_, ps): res = ps;
			case TyAbstract(_, ps, _): res = ps;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyInterface(_, _), TyEnum(_, _), TyTypedef(_, _, _),
				TyAnon(_), TyFn(_, _), TyParam(_), TyMono(_),
				TyDynamic(_), TyTypeRef(_), TyError:
				res = [];
		}
		return res;
	}

	function inferNew(typeRef:TypeRef, args:Array<Expr>, sp:Span):TypedExpr {
		var targetTy = resolveTypeRef(typeRef);
		var clsName = newTargetClassName(targetTy);
		var typeParams = newTargetTypeParams(targetTy);
		if (clsName == "Map") {
			if (typeParams.length == 0) {
				typeParams = [this.scope.allocMono(), this.scope.allocMono()];
			}
			clsName = "haxe.ds.Map";
			targetTy = Ty.TyClass("haxe.ds.Map", typeParams);
		}
		var ctorArgs = lookupCtorArgTypes(clsName, typeParams);
		var ctorOpts = lookupCtorArgOptionality(clsName);
		var typedArgs = alignOptionalArgs(args, ctorArgs, ctorOpts, sp, "constructor argument");
		var inlinedCtor = tryInlineAbstractCtor(targetTy, typedArgs, sp);
		if (inlinedCtor != null) {
			return inlinedCtor;
		}
		return mkExpr(TypedExprKind.TNew(clsName, typeParams, typedArgs), targetTy, sp);
	}

	static function isUnresolvedTypeExprMono(e:TypedExpr):Bool {
		return switch (e.kind) {
			case TTypeExpr(_):
				switch (TyUtil.followMono(e.ty)) {
					case TyMono(_): true;
					case _: false;
				}
			case _: false;
		};
	}

	function probeArg(arg:Expr, expA:Ty):Null<TypedExpr> {
		var savedDiags = this.diags.length;
		var mark = typer.Types.MonoVar.beginProbe();
		var probe = inferExpr(arg, expA);
		var ok = (this.diags.length == savedDiags) && !isUnresolvedTypeExprMono(probe) && this.unifier.unify(expA, probe.ty);
		if (ok) {
			// Guard against inferArray silently falling back via Unifier.commonType
			// when an element type does not unify with expectedElem.
			switch (probe.kind) {
				case TArrayDecl(elems):
					var expElem = extractExpectedArrayElem(TyUtil.follow(expA));
					if (expElem != null) {
						var ei = 0;
						while (ei < elems.length) {
							if (isUnresolvedTypeExprMono(elems[ei]) || !this.unifier.unify(expElem, elems[ei].ty)) {
								ok = false;
								break;
							}
							ei = ei + 1;
						}
					}
				case _:
			}
		}
		if (ok) {
			typer.Types.MonoVar.commitProbe(mark);
			return probe;
		}
		while (this.diags.length > savedDiags) {
			this.diags.pop();
		}
		typer.Types.MonoVar.rollbackProbe(mark);
		return null;
	}

	function alignOptionalArgs(
		args:Array<Expr>,
		paramTypes:Array<Ty>,
		paramOpts:Array<Bool>,
		sp:Span,
		mismatchContext:String
	):Array<TypedExpr> {
		var typedArgs:Array<TypedExpr> = [];
		var i = 0;
		var paramIdx = 0;
		while (i < args.length) {
			var expA:Null<Ty> = (paramIdx < paramTypes.length) ? paramTypes[paramIdx] : null;
			var isOpt = paramIdx < paramOpts.length && paramOpts[paramIdx];
			var canSkipOpt = isOpt && args.length < paramTypes.length && !isNullExpr(args[i]);
			if (canSkipOpt && expA != null) {
				var probe = probeArg(args[i], expA);
				if (probe != null) {
					typedArgs.push(probe);
					paramIdx = paramIdx + 1;
					i = i + 1;
					continue;
				}
				var matchedIdx = -1;
				var matchedExpr:Null<TypedExpr> = null;
				var j = paramIdx + 1;
				while (j < paramTypes.length) {
					if (j < paramOpts.length && paramOpts[j]) {
						var jProbe = probeArg(args[i], paramTypes[j]);
						if (jProbe != null) {
							matchedIdx = j;
							matchedExpr = jProbe;
							break;
						}
					}
					j = j + 1;
				}
				if (matchedIdx >= 0 && matchedExpr != null) {
					var k = paramIdx;
					while (k < matchedIdx) {
						var fillTy = Unifier.isNullType(paramTypes[k]) ? paramTypes[k] : Ty.TyNull(paramTypes[k]);
						typedArgs.push(mkExpr(TypedExprKind.TConst(TypedConst.TCNull), fillTy, sp));
						k = k + 1;
					}
					typedArgs.push(matchedExpr);
					paramIdx = matchedIdx + 1;
					i = i + 1;
					continue;
				}
			}
			var ta = inferExpr(args[i], expA);
			if (expA != null) {
				this.unifyOrReportResultMismatch(expA, ta.ty, ta.span, mismatchContext);
			}
			typedArgs.push(ta);
			paramIdx = paramIdx + 1;
			i = i + 1;
		}
		return typedArgs;
	}

	function tryInlineAbstractCtor(targetTy:Ty, typedArgs:Array<TypedExpr>, sp:Span):Null<TypedExpr> {
		if (this.inlineDepth >= 12) {
			return null;
		}
		var absName:Null<String> = null;
		var underlyingTy:Null<Ty> = null;
		switch (TyUtil.followMono(targetTy)) {
			case TyAbstract(name, _, underlying):
				absName = name;
				underlyingTy = underlying;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
				TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				return null;
		}
		if (absName == null || underlyingTy == null) {
			return null;
		}
		var ctorKey = absName + "::new";
		if (this.activeInlines.exists(ctorKey)) {
			return null;
		}
		var pb = this.inlineAbstractCtors.get(absName);
		if (pb == null || pb.fieldDecl.isExtern) {
			return null;
		}
		var params:Null<Array<FuncParam>> = null;
		var mTypeParams:Null<Array<TypeParamDecl>> = null;
		var body:Null<Expr> = null;
		switch (pb.fieldDecl.kind) {
			case FKFunc(tps, prms, _, b):
				mTypeParams = tps;
				params = prms;
				body = b;
			case FKVar(_, _, _, _), FKFinal(_, _):
				body = null;
		}
		if (body == null || params == null || mTypeParams == null) {
			return null;
		}
		var savedImports = this.scope.currentImports;
		var savedThisOverride = this.inlineThisExpr;
		this.inlineDepth = this.inlineDepth + 1;
		this.activeInlines.set(ctorKey, true);
		this.scope.currentImports = pb.imports;
		this.scope.pushClass(pb.ownerClass);
		this.scope.pushStatic(true);
		var mtpInfos = allocTypeParamInfos(mTypeParams);
		this.scope.pushTypeParams(mtpInfos);
		this.scope.pushBlock();

		var stmts:Array<TypedExpr> = [];
		var thisVar = this.scope.allocVar("this", underlyingTy, true, FloatRole.FRNone, sp);
		this.scope.defineLocal(thisVar);
		stmts.push(mkExpr(TypedExprKind.TVar(thisVar, null), Ty.TyVoid, sp));
		this.inlineThisExpr = mkExpr(TypedExprKind.TLocal(thisVar), underlyingTy, sp);

		var pi = 0;
		while (pi < params.length) {
			var prm = params[pi];
			var argExpr:Null<TypedExpr> = null;
			if (pi < typedArgs.length) {
				argExpr = typedArgs[pi];
			} else if (prm.defaultExpr != null) {
				argExpr = inferExpr(prm.defaultExpr, null);
			}
			if (argExpr != null) {
				var pVar = this.scope.allocVar(prm.name, argExpr.ty, false, FloatRole.FRNone, prm.span);
				this.scope.defineLocal(pVar);
				stmts.push(mkExpr(TypedExprKind.TVar(pVar, argExpr), Ty.TyVoid, argExpr.span));
			} else {
				var pTy = prm.ty != null ? resolveTypeRef(prm.ty) : this.scope.allocMono();
				var pVar = this.scope.allocVar(prm.name, pTy, false, FloatRole.FRNone, prm.span);
				this.scope.defineLocal(pVar);
				stmts.push(mkExpr(TypedExprKind.TVar(pVar, null), Ty.TyVoid, prm.span));
			}
			pi = pi + 1;
		}

		var typedBody = inferExpr(body, Ty.TyVoid);
		switch (typedBody.kind) {
			case TBlock(innerStmts):
				var si = 0;
				while (si < innerStmts.length) {
					stmts.push(innerStmts[si]);
					si = si + 1;
				}
			case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _),
				TUnOp(_, _, _), TField(_, _, _), TCall(_, _), TNew(_, _, _),
				TFunction(_), TVar(_, _), TIf(_, _, _), TWhile(_, _, _),
				TSwitch(_, _, _), TTry(_, _), TReturn(_), TBreak, TContinue,
				TThrow(_), TCast(_, _), TArrayDecl(_), TObjectDecl(_),
				TTypeExpr(_), TMeta(_, _), TEnumIndex(_), TEnumParameter(_, _, _, _):
				stmts.push(typedBody);
		}

		this.scope.popScope();
		this.scope.popTypeParams();
		this.scope.popStatic();
		this.scope.popClass();
		this.scope.currentImports = savedImports;
		this.inlineThisExpr = savedThisOverride;
		this.activeInlines.remove(ctorKey);
		this.inlineDepth = this.inlineDepth - 1;

		stmts.push(mkExpr(TypedExprKind.TLocal(thisVar), targetTy, sp));
		return mkExpr(TypedExprKind.TBlock(stmts), targetTy, sp);
	}

	function inferUnOp(op:UnOp, isPostfix:Bool, operand:Expr, sp:Span):TypedExpr {
		var to = inferExpr(operand, null);
		var resTy = to.ty;
		switch (op) {
			case UONot: resTy = Ty.TyBool;
			case UOBitNot: resTy = Ty.TyInt;
			case UONeg, UOInc, UODec: resTy = Unifier.unwrapNull(to.ty);
			case UOSpread: resTy = to.ty;
		}
		var expanded = tryExpandAbstractUnOp(op, isPostfix, to, resTy, sp);
		if (expanded != null) {
			return expanded;
		}
		var i64Un = tryLowerInt64UnOp(op, to, sp);
		if (i64Un != null) {
			return i64Un;
		}
		return mkExpr(TypedExprKind.TUnOp(op, isPostfix, to), resTy, sp);
	}

	static function extractNullGuardIdent(cond:Expr):Null<String> {
		var res:Null<String> = null;
		switch (cond.kind) {
			case EParent(inner):
				res = extractNullGuardIdent(inner);
			case EBinOp(op, left, right):
				switch (op) {
					case BOEq:
						switch (left.kind) {
							case EIdent(n):
								switch (right.kind) {
									case ENull: res = n;
									case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
										EBool(_), EIdent(_), EThis, ESuper, EField(_, _, _), EIndex(_, _),
										EArray(_), EMap(_), EObject(_), ENew(_, _), ECall(_, _),
										EBinOp(_, _, _), EUnOp(_, _, _), EParent(_), ETernary(_, _, _),
										EIf(_, _, _), ESwitch(_, _, _), EFor(_, _, _), EWhile(_, _, _),
										EBreak, EContinue, EReturn(_), ETry(_, _), EThrow(_),
										ELocalVar(_, _, _, _), EBlock(_), EFunction(_, _, _, _, _),
										ECast(_, _), ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
								}
							case ENull:
								switch (right.kind) {
									case EIdent(n): res = n;
									case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
										EBool(_), ENull, EThis, ESuper, EField(_, _, _), EIndex(_, _),
										EArray(_), EMap(_), EObject(_), ENew(_, _), ECall(_, _),
										EBinOp(_, _, _), EUnOp(_, _, _), EParent(_), ETernary(_, _, _),
										EIf(_, _, _), ESwitch(_, _, _), EFor(_, _, _), EWhile(_, _, _),
										EBreak, EContinue, EReturn(_), ETry(_, _), EThrow(_),
										ELocalVar(_, _, _, _), EBlock(_), EFunction(_, _, _, _, _),
										ECast(_, _), ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
								}
							case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
								EBool(_), EThis, ESuper, EField(_, _, _), EIndex(_, _),
								EArray(_), EMap(_), EObject(_), ENew(_, _), ECall(_, _),
								EBinOp(_, _, _), EUnOp(_, _, _), EParent(_), ETernary(_, _, _),
								EIf(_, _, _), ESwitch(_, _, _), EFor(_, _, _), EWhile(_, _, _),
								EBreak, EContinue, EReturn(_), ETry(_, _), EThrow(_),
								ELocalVar(_, _, _, _), EBlock(_), EFunction(_, _, _, _, _),
								ECast(_, _), ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
						}
					case BOAdd, BOSub, BOMul, BODiv, BOMod, BOAnd, BOOr, BONe,
						BOLt, BOLe, BOGt, BOGe, BOBitAnd, BOBitOr, BOBitXor, BOShl,
						BOShr, BOUShr, BONullCoalesce, BOInterval, BOIn, BOAssign, BOAssignOp(_):
				}
			case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
				EBool(_), ENull, EIdent(_), EThis, ESuper, EField(_, _, _), EIndex(_, _),
				EArray(_), EMap(_), EObject(_), ENew(_, _), ECall(_, _),
				EUnOp(_, _, _), ETernary(_, _, _), EIf(_, _, _), ESwitch(_, _, _),
				EFor(_, _, _), EWhile(_, _, _), EBreak, EContinue, EReturn(_),
				ETry(_, _), EThrow(_), ELocalVar(_, _, _, _), EBlock(_),
				EFunction(_, _, _, _, _), ECast(_, _), ETypeCheck(_, _),
				EUntyped(_), EMeta(_, _):
		}
		return res;
	}

	static function extractNonNullGuardIdent(cond:Expr):Null<String> {
		var res:Null<String> = null;
		switch (cond.kind) {
			case EParent(inner):
				res = extractNonNullGuardIdent(inner);
			case EBinOp(op, left, right):
				switch (op) {
					case BONe:
						switch (left.kind) {
							case EIdent(n):
								switch (right.kind) {
									case ENull: res = n;
									case _:
								}
							case ENull:
								switch (right.kind) {
									case EIdent(n): res = n;
									case _:
								}
							case _:
						}
					case _:
				}
			case _:
		}
		return res;
	}

	static function isDivergingExpr(expr:Expr):Bool {
		var res = false;
		switch (expr.kind) {
			case EReturn(_), EThrow(_):
				res = true;
			case EBlock(stmts):
				if (stmts.length > 0) {
					res = isDivergingExpr(stmts[stmts.length - 1]);
				}
			case EIf(_, thenB, elseB):
				if (elseB != null) {
					res = isDivergingExpr(thenB) && isDivergingExpr(elseB);
				}
			case EParent(inner):
				res = isDivergingExpr(inner);
			case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
				EBool(_), ENull, EIdent(_), EThis, ESuper, EField(_, _, _), EIndex(_, _),
				EArray(_), EMap(_), EObject(_), ENew(_, _), ECall(_, _),
				EBinOp(_, _, _), EUnOp(_, _, _), ETernary(_, _, _), ESwitch(_, _, _),
				EFor(_, _, _), EWhile(_, _, _), EBreak, EContinue, ETry(_, _),
				ELocalVar(_, _, _, _), EFunction(_, _, _, _, _), ECast(_, _),
				ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
				res = false;
		}
		return res;
	}

	static function exprContainsIdentAsReturnValue(expr:Expr, name:String):Bool {
		var res = false;
		switch (expr.kind) {
			case EIdent(n):
				res = n == name;
			case EParent(inner):
				res = exprContainsIdentAsReturnValue(inner, name);
			case ECall(_, args):
				var ai = 0;
				while (ai < args.length && !res) {
					if (exprContainsIdentAsReturnValue(args[ai], name)) res = true;
					ai = ai + 1;
				}
			case ETernary(_, t, e):
				res = exprContainsIdentAsReturnValue(t, name) || exprContainsIdentAsReturnValue(e, name);
			case EIf(_, t, e):
				res = exprContainsIdentAsReturnValue(t, name) || (e != null && exprContainsIdentAsReturnValue(e, name));
			case EBlock(stmts):
				if (stmts.length > 0) {
					res = exprContainsIdentAsReturnValue(stmts[stmts.length - 1], name);
				}
			case ECast(inner, _):
				res = exprContainsIdentAsReturnValue(inner, name);
			case ETypeCheck(inner, _):
				res = exprContainsIdentAsReturnValue(inner, name);
			case EUntyped(inner):
				res = exprContainsIdentAsReturnValue(inner, name);
			case EMeta(_, inner):
				res = exprContainsIdentAsReturnValue(inner, name);
			case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
				EBool(_), ENull, EThis, ESuper, EField(_, _, _), EIndex(_, _),
				EArray(_), EMap(_), EObject(_), ENew(_, _), EBinOp(_, _, _),
				EUnOp(_, _, _), ESwitch(_, _, _), EFor(_, _, _), EWhile(_, _, _),
				EBreak, EContinue, EReturn(_), ETry(_, _), EThrow(_),
				ELocalVar(_, _, _, _), EFunction(_, _, _, _, _):
				res = false;
		}
		return res;
	}

	static function exprReturnsIdentValue(expr:Expr, name:String):Bool {
		var res = false;
		switch (expr.kind) {
			case EReturn(inner):
				res = inner != null && exprContainsIdentAsReturnValue(inner, name);
			case EBlock(stmts):
				var si = 0;
				while (si < stmts.length && !res) {
					if (exprReturnsIdentValue(stmts[si], name)) res = true;
					si = si + 1;
				}
			case EIf(_, t, e):
				res = exprReturnsIdentValue(t, name) || (e != null && exprReturnsIdentValue(e, name));
			case EFor(_, _, b):
				res = exprReturnsIdentValue(b, name);
			case EWhile(_, b, _):
				res = exprReturnsIdentValue(b, name);
			case ESwitch(_, cases, def):
				var ci = 0;
				while (ci < cases.length && !res) {
					if (exprReturnsIdentValue(cases[ci].body, name)) res = true;
					ci = ci + 1;
				}
				if (!res && def != null) res = exprReturnsIdentValue(def, name);
			case ETry(b, catches):
				res = exprReturnsIdentValue(b, name);
				var ki = 0;
				while (ki < catches.length && !res) {
					if (exprReturnsIdentValue(catches[ki].body, name)) res = true;
					ki = ki + 1;
				}
			case EParent(inner):
				res = exprReturnsIdentValue(inner, name);
			case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
				EBool(_), ENull, EIdent(_), EThis, ESuper, EField(_, _, _), EIndex(_, _),
				EArray(_), EMap(_), EObject(_), ENew(_, _), ECall(_, _),
				EBinOp(_, _, _), EUnOp(_, _, _), ETernary(_, _, _), EBreak,
				EContinue, EThrow(_), ELocalVar(_, _, _, _), EFunction(_, _, _, _, _),
				ECast(_, _), ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
				res = false;
		}
		return res;
	}

	static function stmtsReturnIdentValue(stmts:Array<Expr>, startIdx:Int, name:String):Bool {
		var i = startIdx;
		while (i < stmts.length) {
			if (exprReturnsIdentValue(stmts[i], name)) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	function tryNarrowAfterNullGuard(stmt:Expr, stmts:Array<Expr>, nextIdx:Int):Void {
		switch (stmt.kind) {
			case EIf(cond, thenBranch, elseBranch):
				if (elseBranch == null && isDivergingExpr(thenBranch)) {
					var name = extractNullGuardIdent(cond);
					if (name != null && !stmtsReturnIdentValue(stmts, nextIdx, name)) {
						var existing = this.scope.lookupLocal(name);
						if (existing != null) {
							switch (TyUtil.followMono(existing.ty)) {
								case TyNull(inner):
									var narrowed:TypedVar = {
										id: existing.id,
										name: existing.name,
										ty: inner,
										isMutable: existing.isMutable,
										isInout: existing.isInout,
										isCaptured: existing.isCaptured,
										floatRole: existing.floatRole,
										span: existing.span
									};
									this.scope.defineLocal(narrowed);
								case TyVoid, TyBool, TyInt, TyFloat, TyString,
									TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
									TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
									TyFn(_, _), TyParam(_), TyMono(_), TyDynamic(_),
									TyTypeRef(_), TyError:
							}
						}
					}
				}
			case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
				EBool(_), ENull, EIdent(_), EThis, ESuper, EField(_, _, _), EIndex(_, _),
				EArray(_), EMap(_), EObject(_), ENew(_, _), ECall(_, _),
				EBinOp(_, _, _), EUnOp(_, _, _), EParent(_), ETernary(_, _, _),
				ESwitch(_, _, _), EFor(_, _, _), EWhile(_, _, _), EBreak, EContinue,
				EReturn(_), ETry(_, _), EThrow(_), ELocalVar(_, _, _, _), EBlock(_),
				EFunction(_, _, _, _, _), ECast(_, _), ETypeCheck(_, _),
				EUntyped(_), EMeta(_, _):
		}
	}

	function inferBlock(stmts:Array<Expr>, expected:Null<Ty>, sp:Span):TypedExpr {
		this.scope.pushBlock();
		var typedStmts:Array<TypedExpr> = [];
		var lastTy = Ty.TyVoid;
		var i = 0;
		while (i < stmts.length) {
			var isLast = i == stmts.length - 1;
			var ts:TypedExpr;
			if (isLast) {
				ts = inferExpr(stmts[i], expected);
			} else {
				var prevDiscard = this.discardingValue;
				this.discardingValue = true;
				ts = inferExpr(stmts[i], null);
				this.discardingValue = prevDiscard;
			}
			typedStmts.push(ts);
			lastTy = ts.ty;
			if (!isLast) {
				tryNarrowAfterNullGuard(stmts[i], stmts, i + 1);
			}
			i = i + 1;
		}
		this.scope.popScope();
		return mkExpr(TypedExprKind.TBlock(typedStmts), lastTy, sp);
	}

	static function coerceNullToExpected(expected:Null<Ty>, actual:Ty):Ty {
		if (expected == null) {
			return actual;
		}
		var expNonNull:Ty = expected;
		var ef = TyUtil.followMono(expNonNull);
		var af = TyUtil.followMono(actual);
		var isExpNull = false;
		switch (ef) {
			case TyNull(_): isExpNull = true;
			case TyVoid, TyBool, TyInt, TyFloat, TyString,
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyFn(_, _), TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				isExpNull = false;
		}
		if (isExpNull) {
			return actual;
		}
		var res:Ty = actual;
		switch (af) {
			case TyNull(inner):
				res = TyUtil.formatCanonical(ef) == TyUtil.formatCanonical(inner) ? expNonNull : actual;
			case TyVoid, TyBool, TyInt, TyFloat, TyString,
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyFn(_, _), TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = actual;
		}
		return res;
	}

	function normalizeBoolCond(tc:TypedExpr):TypedExpr {
		var followed = TyUtil.followMono(tc.ty);
		var inner = Unifier.unwrapNull(followed);
		switch (TyUtil.followMono(inner)) {
			case TyClass(_, _), TyInterface(_, _):
				var nullConst = mkExpr(TypedExprKind.TConst(TypedConst.TCNull), Ty.TyNull(inner), tc.span);
				return mkExpr(TypedExprKind.TBinOp(BinOp.BONe, tc, nullConst), Ty.TyBool, tc.span);
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyEnum(_, _), TyAbstract(_, _, _), TyTypedef(_, _, _),
				TyAnon(_), TyFn(_, _), TyParam(_), TyMono(_),
				TyDynamic(_), TyTypeRef(_), TyError:
				return tc;
		}
	}

	function isEnumCtorOf(e:Expr, enumFull:String):Bool {
		var en = this.enumsByName.get(enumFull);
		if (en == null) {
			return false;
		}
		return switch (e.kind) {
			case EIdent(name):
				PatternChecker.findEnumCtor(en, name) != null;
			case ECall(callee, _):
				switch (callee.kind) {
					case EIdent(name): PatternChecker.findEnumCtor(en, name) != null;
					case _: false;
				}
			case EBlock(stmts):
				stmts.length > 0 && isEnumCtorOf(stmts[stmts.length - 1], enumFull);
			case EIf(_, _, elseB):
				elseB != null && isEnumCtorOf(elseB, enumFull);
			case _: false;
		};
	}

	function switchArmExpected(expected:Null<Ty>, resTy:Null<Ty>, armExpr:Expr):Null<Ty> {
		if (expected != null) {
			return expected;
		}
		if (resTy != null) {
			switch (TyUtil.follow(unwrapNullTy(resTy))) {
				case TyEnum(enumFull, _):
					if (isEnumCtorOf(armExpr, enumFull)) {
						return resTy;
					}
				case _:
			}
		}
		return null;
	}

	function inferIf(cond:Expr, thenBranch:Expr, elseBranch:Null<Expr>, expected:Null<Ty>, sp:Span):TypedExpr {
		var tc = normalizeBoolCond(inferExpr(cond, Ty.TyBool));
		var tt = inferExpr(thenBranch, expected);
		var elseExpected:Null<Ty> = expected;
		if (elseExpected == null && elseBranch != null) {
			switch (TyUtil.follow(tt.ty)) {
				case TyEnum(enumFull, _):
					if (isEnumCtorOf(elseBranch, enumFull)) {
						elseExpected = tt.ty;
					}
				case _:
			}
		}
		var te:Null<TypedExpr> = elseBranch != null ? inferExpr(elseBranch, elseExpected) : null;
		var discard = this.discardingValue || (expected != null && isVoidTy(expected));
		var resTy = te != null
			? (discard
				? {
					var merged = this.unifier.commonType(tt.ty, te.ty);
					isTyError(merged) ? Ty.TyVoid : coerceNullToExpected(expected, merged);
				}
				: coerceNullToExpected(expected, commonTypeOrReport(tt.ty, te.ty, sp, "if branches")))
			: Ty.TyVoid;
		return mkExpr(TypedExprKind.TIf(tc, tt, te), resTy, sp);
	}

	static function containsUnboundMono(ty:Ty):Bool {
		var res = false;
		switch (TyUtil.followMono(ty)) {
			case TyMono(_):
				res = true;
			case TyNull(inner):
				res = containsUnboundMono(inner);
			case TyClass(_, ps):
				var i = 0;
				while (i < ps.length && !res) {
					if (containsUnboundMono(ps[i])) res = true;
					i = i + 1;
				}
			case TyInterface(_, ps):
				var i = 0;
				while (i < ps.length && !res) {
					if (containsUnboundMono(ps[i])) res = true;
					i = i + 1;
				}
			case TyEnum(_, ps):
				var i = 0;
				while (i < ps.length && !res) {
					if (containsUnboundMono(ps[i])) res = true;
					i = i + 1;
				}
			case TyAbstract(_, ps, _):
				var i = 0;
				while (i < ps.length && !res) {
					if (containsUnboundMono(ps[i])) res = true;
					i = i + 1;
				}
			case TyTypedef(_, ps, _):
				var i = 0;
				while (i < ps.length && !res) {
					if (containsUnboundMono(ps[i])) res = true;
					i = i + 1;
				}
			case TyFn(args, ret):
				var i = 0;
				while (i < args.length && !res) {
					if (containsUnboundMono(args[i].ty)) res = true;
					i = i + 1;
				}
				if (!res) res = containsUnboundMono(ret);
			case TyAnon(fields):
				var i = 0;
				while (i < fields.length && !res) {
					if (containsUnboundMono(fields[i].ty)) res = true;
					i = i + 1;
				}
			case TyTypeRef(inner):
				res = containsUnboundMono(inner);
			case TyDynamic(inner):
				res = inner != null ? containsUnboundMono(inner) : false;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyParam(_), TyError:
				res = false;
		}
		return res;
	}

	static function extractMapParams(ty:Ty):Null<Array<Ty>> {
		var inner = Unifier.unwrapNull(TyUtil.follow(ty));
		var res:Null<Array<Ty>> = null;
		switch (inner) {
			case TyClass(n, ps):
				if ((n == "haxe.ds.Map" || n == "Map") && ps.length == 2) {
					res = ps;
				}
			case TyAbstract(n, ps, _):
				if ((n == "haxe.ds.Map" || n == "Map") && ps.length == 2) {
					res = ps;
				}
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyInterface(_, _), TyEnum(_, _), TyTypedef(_, _, _),
				TyAnon(_), TyFn(_, _), TyParam(_), TyMono(_),
				TyDynamic(_), TyTypeRef(_), TyError:
				res = null;
		}
		return res;
	}

	function unifyMapTypeParams(a:Ty, b:Ty, span:Span):Void {
		var pa = extractMapParams(a);
		var pb = extractMapParams(b);
		if (pa != null && pb != null && pa.length == 2 && pb.length == 2) {
			this.unifyOrReportMismatch(pa[0], pb[0], span, "map key type");
			this.unifyOrReportMismatch(pa[1], pb[1], span, "map value type");
		}
	}

	function inferNarrowedBranch(identName:Null<String>, branch:Expr, expected:Null<Ty>):TypedExpr {
		if (identName != null) {
			var existing = this.scope.lookupLocal(identName);
			if (existing != null) {
				switch (TyUtil.followMono(existing.ty)) {
					case TyNull(inner):
						this.scope.pushBlock();
						var narrowed:TypedVar = {
							id: existing.id,
							name: existing.name,
							ty: inner,
							isMutable: existing.isMutable,
							isInout: existing.isInout,
							isCaptured: existing.isCaptured,
							floatRole: existing.floatRole,
							span: existing.span
						};
						this.scope.defineLocal(narrowed);
						var res = inferExpr(branch, expected);
						this.scope.popScope();
						return res;
					case _:
				}
			}
		}
		return inferExpr(branch, expected);
	}

	function inferTernary(cond:Expr, thenBranch:Expr, elseBranch:Expr, expected:Null<Ty>, sp:Span):TypedExpr {
		var tc = normalizeBoolCond(inferExpr(cond, Ty.TyBool));
		var nonNullName = extractNonNullGuardIdent(cond);
		var nullName = extractNullGuardIdent(cond);
		var tt = inferNarrowedBranch(nonNullName, thenBranch, expected);
		var te = inferNarrowedBranch(nullName, elseBranch, expected != null ? expected : tt.ty);
		if (expected == null && containsUnboundMono(tt.ty) && !containsUnboundMono(te.ty)) {
			var teInner = Unifier.unwrapNull(te.ty);
			if (this.unifyOrReportMismatch(tt.ty, teInner, te.span, "ternary branch")) {
				unifyMapTypeParams(tt.ty, teInner, te.span);
			}
		} else if (expected == null && containsUnboundMono(te.ty) && !containsUnboundMono(tt.ty)) {
			var ttInner = Unifier.unwrapNull(tt.ty);
			if (this.unifyOrReportMismatch(te.ty, ttInner, tt.span, "ternary branch")) {
				unifyMapTypeParams(te.ty, ttInner, tt.span);
			}
		}
		var resTy = coerceNullToExpected(expected, commonTypeOrReport(tt.ty, te.ty, sp, "ternary branches"));
		if (expected != null) {
			var ef = TyUtil.follow(expected);
			if (isReadOnlyArrayTy(ef)) {
				switch (TyUtil.followMono(resTy)) {
					case TyClass(rn, rps):
						if (rn == "Array" && rps.length == 1) {
							var expElem = extractExpectedArrayElem(ef);
							if (expElem != null && TyUtil.formatCanonical(expElem) == TyUtil.formatCanonical(rps[0])) {
								resTy = expected;
							}
						}
					case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
						TyInterface(_, _), TyEnum(_, _), TyAbstract(_, _, _),
						TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
						TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				}
			} else if (Unifier.isNullType(ef) && !Unifier.isNullType(resTy)) {
				var inner = Unifier.unwrapNull(ef);
				if (TyUtil.formatCanonical(TyUtil.followMono(inner)) == TyUtil.formatCanonical(TyUtil.followMono(resTy))) {
					resTy = expected;
				}
			} else if (isFloatTy(ef) && isIntTy(TyUtil.followMono(resTy))) {
				resTy = Ty.TyFloat;
			}
		}
		return mkExpr(TypedExprKind.TIf(tc, tt, te), resTy, sp);
	}

	static function flattenOrPattern(p:Pattern, out:Array<Pattern>):Void {
		switch (p) {
			case POr(left, right, _):
				flattenOrPattern(left, out);
				flattenOrPattern(right, out);
			case _:
				out.push(p);
		}
	}

	static function exprAlwaysExits(e:TypedExpr):Bool {
		return switch (e.kind) {
			case TReturn(_), TThrow(_), TBreak, TContinue:
				true;
			case TBlock(stmts):
				stmts.length > 0 && exprAlwaysExits(stmts[stmts.length - 1]);
			case _:
				false;
		};
	}

	function inferSwitch(subject:Expr, cases:Array<typer.Ast.SwitchCase>, defaultBody:Null<Expr>, expected:Null<Ty>, sp:Span):TypedExpr {
		if (switchNeedsDecisionChain(subject, cases)) {
			return inferSwitchAsIfChain(subject, cases, defaultBody, expected, sp);
		}
		var ts = inferExpr(subject, null);
		var enumCheckTy = unwrapNullTy(ts.ty);
		var subjEnum = lookupEnumByTy(enumCheckTy);
		var subjBind:Null<TypedExpr> = null;
		if (subjEnum != null) {
			var subjIsLocal = switch (ts.kind) {
				case TLocal(_): true;
				case _: false;
			};
			if (!subjIsLocal) {
				var subjId = this.nextResultTempId;
				this.nextResultTempId = subjId + 1;
				var subjTy = TyUtil.followMono(ts.ty);
				var subjVar = this.scope.allocVar("__boring_subj_" + subjId, subjTy, false, FloatRole.FRNone, ts.span);
				subjBind = mkExpr(TypedExprKind.TVar(subjVar, ts), subjTy, ts.span);
				ts = mkExpr(TypedExprKind.TLocal(subjVar), subjTy, ts.span);
			}
		}
		var enumSubst = subjEnum != null ? PatternChecker.buildEnumSubst(subjEnum, enumCheckTy) : new HashMap<String, Ty>();
		var covered = new HashMap<String, Bool>();
		var hasWildcard:Array<Bool> = [defaultBody != null];
		var typedCases:Array<TypedSwitchCase> = [];
		var typedDef:Null<TypedExpr> = null;
		var resTy:Null<Ty> = expected;
		var ci = 0;
		while (ci < cases.length) {
			var sc = cases[ci];
			this.scope.pushBlock();
			var vals:Array<TypedExpr> = [];
			var bindings:Array<TypedExpr> = [];
			var flatPatterns:Array<Pattern> = [];
			var rawPi = 0;
			while (rawPi < sc.patterns.length) {
				flattenOrPattern(sc.patterns[rawPi], flatPatterns);
				rawPi = rawPi + 1;
			}
			var isWildcardCase = false;
			var pi = 0;
			while (pi < flatPatterns.length) {
				switch (flatPatterns[pi]) {
					case PWildcard(_):
						isWildcardCase = true;
					case _:
				}
				var pv = PatternChecker.checkPattern(
					flatPatterns[pi], ts.ty, ts, subjEnum, this.enumsByName, this.scope, this.unifier,
					covered, this.diags, hasWildcard, enumSubst, bindings
				);
				vals.push(pv);
				pi = pi + 1;
			}
			if (sc.guard != null) {
				var tg = inferExpr(sc.guard, Ty.TyBool);
				bindings.push(tg);
			}
			var armExpected = switchArmExpected(expected, resTy, sc.body);
			var tb = inferExpr(sc.body, armExpected);
			var caseBody = tb;
			if (bindings.length > 0) {
				bindings.push(tb);
				caseBody = mkExpr(TypedExprKind.TBlock(bindings), tb.ty, sc.span);
			}
			if (!exprAlwaysExits(caseBody)) {
				var discard = this.discardingValue || (expected != null && isVoidTy(expected));
				if (discard) {
					var merged = resTy == null ? caseBody.ty : this.unifier.commonType(resTy, caseBody.ty);
					resTy = isTyError(merged) ? Ty.TyVoid : merged;
				} else {
					resTy = resTy == null ? caseBody.ty : commonTypeOrReport(resTy, caseBody.ty, sc.span, "switch branch");
				}
			}
			if (isWildcardCase && sc.guard == null && defaultBody == null && typedDef == null && ci == cases.length - 1) {
				typedDef = caseBody;
			} else {
				typedCases.push({values: vals, body: caseBody, span: sc.span});
			}
			this.scope.popScope();
			ci = ci + 1;
		}
		if (defaultBody != null) {
			this.scope.pushBlock();
			var defExpected = switchArmExpected(expected, resTy, defaultBody);
			typedDef = inferExpr(defaultBody, defExpected);
			if (!exprAlwaysExits(typedDef)) {
				var discard = this.discardingValue || (expected != null && isVoidTy(expected));
				if (discard) {
					var merged = resTy == null ? typedDef.ty : this.unifier.commonType(resTy, typedDef.ty);
					resTy = isTyError(merged) ? Ty.TyVoid : merged;
				} else {
					resTy = resTy == null ? typedDef.ty : commonTypeOrReport(resTy, typedDef.ty, typedDef.span, "switch default branch");
				}
			}
			this.scope.popScope();
		}
		if (subjEnum != null) {
			PatternChecker.checkExhaustiveness(subjEnum, covered, hasWildcard[0], sp, this.diags);
		}
		var switchSubj = ts;
		if (subjEnum != null) {
			switchSubj = mkExpr(TypedExprKind.TEnumIndex(ts), Ty.TyInt, ts.span);
		}
		var switchExpr = mkExpr(TypedExprKind.TSwitch(switchSubj, typedCases, typedDef), resTy != null ? resTy : Ty.TyVoid, sp);
		return subjBind != null ? mkExpr(TypedExprKind.TBlock([subjBind, switchExpr]), switchExpr.ty, sp) : switchExpr;
	}

	static function unwrapArrayLiteral(e:Expr):Null<Array<Expr>> {
		var res:Null<Array<Expr>> = null;
		switch (e.kind) {
			case EParent(inner):
				res = unwrapArrayLiteral(inner);
			case EArray(elems):
				res = elems;
			case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
				EBool(_), ENull, EIdent(_), EThis, ESuper, EField(_, _, _), EIndex(_, _),
				EMap(_), EObject(_), ENew(_, _), ECall(_, _), EBinOp(_, _, _),
				EUnOp(_, _, _), ETernary(_, _, _), EIf(_, _, _), ESwitch(_, _, _),
				EFor(_, _, _), EWhile(_, _, _), EBreak, EContinue, EReturn(_),
				ETry(_, _), EThrow(_), ELocalVar(_, _, _, _), EBlock(_),
				EFunction(_, _, _, _, _), ECast(_, _), ETypeCheck(_, _),
				EUntyped(_), EMeta(_, _):
				res = null;
		}
		return res;
	}

	static function patternHasArray(p:Pattern):Bool {
		var res = false;
		switch (p) {
			case PArray(_, _):
				res = true;
			case POr(l, r, _):
				res = patternHasArray(l) || patternHasArray(r);
			case PCapture(_, inner, _):
				res = patternHasArray(inner);
			case PCtor(_, args, _):
				var i = 0;
				while (i < args.length && !res) {
					if (patternHasArray(args[i])) {
						res = true;
					}
					i = i + 1;
				}
			case PObject(fields, _):
				var i = 0;
				while (i < fields.length && !res) {
					if (patternHasArray(fields[i].pattern)) {
						res = true;
					}
					i = i + 1;
				}
			case PWildcard(_), PVar(_, _), PLiteral(_):
				res = false;
		}
		return res;
	}

	static function isRefutableInnerPattern(p:Pattern):Bool {
		return switch (p) {
			case PWildcard(_):
				false;
			case PVar(name, _):
				name.length > 0 && name.charAt(0) >= "A" && name.charAt(0) <= "Z";
			case _:
				true;
		};
	}

	static function patternHasNestedMatch(p:Pattern):Bool {
		var res = false;
		switch (p) {
			case PArray(_, _):
				res = true;
			case POr(l, r, _):
				res = patternHasNestedMatch(l) || patternHasNestedMatch(r);
			case PCapture(_, inner, _):
				res = patternHasNestedMatch(inner);
			case PCtor(_, args, _):
				var i = 0;
				while (i < args.length && !res) {
					if (isRefutableInnerPattern(args[i])) {
						res = true;
					}
					i = i + 1;
				}
			case PObject(fields, _):
				var i = 0;
				while (i < fields.length && !res) {
					if (patternHasNestedMatch(fields[i].pattern)) {
						res = true;
					}
					i = i + 1;
				}
			case PWildcard(_), PVar(_, _), PLiteral(_):
				res = false;
		}
		return res;
	}

	static function switchNeedsDecisionChain(subject:Expr, cases:Array<typer.Ast.SwitchCase>):Bool {
		if (unwrapArrayLiteral(subject) != null) {
			return true;
		}
		var ci = 0;
		while (ci < cases.length) {
			var sc = cases[ci];
			if (sc.guard != null) {
				return true;
			}
			var pi = 0;
			while (pi < sc.patterns.length) {
				if (patternHasArray(sc.patterns[pi]) || patternHasNestedMatch(sc.patterns[pi])) {
					return true;
				}
				pi = pi + 1;
			}
			ci = ci + 1;
		}
		return false;
	}

	static function joinConds(conds:Array<TypedExpr>, op:BinOp, sp:Span):Null<TypedExpr> {
		if (conds.length == 0) {
			return null;
		}
		var acc = conds[0];
		var i = 1;
		while (i < conds.length) {
			acc = {
				kind: TypedExprKind.TBinOp(op, acc, conds[i]),
				ty: Ty.TyBool,
				span: sp,
				floatRole: FloatRole.FRNone
			};
			i = i + 1;
		}
		return acc;
	}

	function compilePatternCondAndBindings(
		pattern:Pattern,
		subjectTy:Ty,
		subjectExpr:TypedExpr,
		tupleElems:Null<Array<TypedExpr>>,
		enumDecl:Null<TypedEnumDecl>,
		enumSubst:HashMap<String, Ty>,
		coveredCtors:HashMap<String, Bool>,
		hasWildcard:Array<Bool>,
		markCovered:Bool,
		outConds:Array<TypedExpr>,
		outBindings:Array<TypedExpr>,
		outBindingExprs:HashMap<Int, TypedExpr>
	):Void {
		var resolvedSubj = TyUtil.follow(subjectTy);
		switch (pattern) {
			case PWildcard(_):
				if (markCovered) {
					hasWildcard[0] = true;
				}

			case PVar(name, sp):
				if (enumDecl != null) {
					var ctor = PatternChecker.findEnumCtor(enumDecl, name);
					if (ctor != null) {
						if (markCovered) {
							coveredCtors.set(ctor.name, true);
						}
						var idxExpr = mkExpr(TypedExprKind.TEnumIndex(subjectExpr), Ty.TyInt, sp);
						var ctorConst = mkExpr(TypedExprKind.TConst(TypedConst.TCInt(ctor.index)), Ty.TyInt, sp);
						outConds.push(mkExpr(TypedExprKind.TBinOp(BinOp.BOEq, idxExpr, ctorConst), Ty.TyBool, sp));
						return;
					}
				}
				if (markCovered) {
					hasWildcard[0] = true;
				}
				var lv = this.scope.allocVar(name, resolvedSubj, false, FloatRole.FRNone, sp);
				this.scope.defineLocal(lv);
				outBindings.push(mkExpr(TypedExprKind.TVar(lv, subjectExpr), Ty.TyVoid, sp));
				outBindingExprs.set(lv.id, subjectExpr);

			case PLiteral(litExpr):
				var tLit = mkExpr(PatternChecker.literalExprKind(litExpr), resolvedSubj, litExpr.span);
				outConds.push(mkExpr(TypedExprKind.TBinOp(BinOp.BOEq, subjectExpr, tLit), Ty.TyBool, litExpr.span));

			case POr(left, right, sp):
				var lConds:Array<TypedExpr> = [];
				compilePatternCondAndBindings(
					left, subjectTy, subjectExpr, tupleElems, enumDecl, enumSubst,
					coveredCtors, hasWildcard, markCovered, lConds, outBindings, outBindingExprs
				);
				var rConds:Array<TypedExpr> = [];
				var rBindings:Array<TypedExpr> = [];
				var rMap = new HashMap<Int, TypedExpr>();
				this.scope.pushBlock();
				compilePatternCondAndBindings(
					right, subjectTy, subjectExpr, tupleElems, enumDecl, enumSubst,
					coveredCtors, hasWildcard, markCovered, rConds, rBindings, rMap
				);
				this.scope.popScope();
				var lJoined = joinConds(lConds, BinOp.BOAnd, sp);
				var rJoined = joinConds(rConds, BinOp.BOAnd, sp);
				if (lJoined != null && rJoined != null) {
					outConds.push(mkExpr(TypedExprKind.TBinOp(BinOp.BOOr, lJoined, rJoined), Ty.TyBool, sp));
				}

			case PCapture(name, inner, sp):
				compilePatternCondAndBindings(
					inner, subjectTy, subjectExpr, tupleElems, enumDecl, enumSubst,
					coveredCtors, hasWildcard, markCovered, outConds, outBindings, outBindingExprs
				);
				var lv = this.scope.allocVar(name, resolvedSubj, false, FloatRole.FRNone, sp);
				this.scope.defineLocal(lv);
				outBindings.push(mkExpr(TypedExprKind.TVar(lv, subjectExpr), Ty.TyVoid, sp));
				outBindingExprs.set(lv.id, subjectExpr);

			case PCtor(path, args, sp):
				var ctorName = path.length > 0 ? path[path.length - 1] : "";
				if (enumDecl != null) {
					var ctor = PatternChecker.findEnumCtor(enumDecl, ctorName);
					if (ctor != null) {
						if (markCovered) {
							coveredCtors.set(ctor.name, true);
						}
						var idxExpr = mkExpr(TypedExprKind.TEnumIndex(subjectExpr), Ty.TyInt, sp);
						var ctorConst = mkExpr(TypedExprKind.TConst(TypedConst.TCInt(ctor.index)), Ty.TyInt, sp);
						outConds.push(mkExpr(TypedExprKind.TBinOp(BinOp.BOEq, idxExpr, ctorConst), Ty.TyBool, sp));
						var ai = 0;
						while (ai < args.length) {
							var argTy = if (ai < ctor.args.length) {
								Unifier.substituteByName(ctor.args[ai].ty, enumSubst);
							} else {
								this.scope.allocMono();
							};
							var paramExtract = mkExpr(
								TypedExprKind.TEnumParameter(subjectExpr, enumDecl.fullName, ctor.name, ai),
								argTy,
								sp
							);
							var nestedEnum = this.lookupEnumByTy(unwrapNullTy(argTy));
							var nestedSubst = nestedEnum != null ? PatternChecker.buildEnumSubst(nestedEnum, unwrapNullTy(argTy)) : new HashMap<String, Ty>();
							compilePatternCondAndBindings(
								args[ai], argTy, paramExtract, null, nestedEnum, nestedSubst,
								new HashMap<String, Bool>(), [false], false, outConds, outBindings, outBindingExprs
							);
							ai = ai + 1;
						}
						return;
					}
				}
				var bi = 0;
				while (bi < args.length) {
					var freshTy = this.scope.allocMono();
					compilePatternCondAndBindings(
						args[bi], freshTy, subjectExpr, null, null, new HashMap<String, Ty>(),
						new HashMap<String, Bool>(), [false], false, outConds, outBindings, outBindingExprs
					);
					bi = bi + 1;
				}

			case PObject(fields, _):
				var fi = 0;
				while (fi < fields.length) {
					var f = fields[fi];
					var fieldTy = PatternChecker.lookupAnonFieldTy(resolvedSubj, f.name, this.scope.allocMono());
					var fieldExtract = mkExpr(TypedExprKind.TField(subjectExpr, f.name, false), fieldTy, f.span);
					var nestedEnum = this.lookupEnumByTy(unwrapNullTy(fieldTy));
					var nestedSubst = nestedEnum != null ? PatternChecker.buildEnumSubst(nestedEnum, unwrapNullTy(fieldTy)) : new HashMap<String, Ty>();
					compilePatternCondAndBindings(
						f.pattern, fieldTy, fieldExtract, null, nestedEnum, nestedSubst,
						new HashMap<String, Bool>(), [false], false, outConds, outBindings, outBindingExprs
					);
					fi = fi + 1;
				}

			case PArray(elements, sp):
				if (tupleElems != null) {
					if (elements.length != tupleElems.length) {
						outConds.push(mkExpr(TypedExprKind.TConst(TypedConst.TCBool(false)), Ty.TyBool, sp));
						return;
					}
					var ei = 0;
					while (ei < elements.length) {
						var elemExpr = tupleElems[ei];
						var nestedEnum = this.lookupEnumByTy(unwrapNullTy(elemExpr.ty));
						var nestedSubst = nestedEnum != null ? PatternChecker.buildEnumSubst(nestedEnum, unwrapNullTy(elemExpr.ty)) : new HashMap<String, Ty>();
						compilePatternCondAndBindings(
							elements[ei], elemExpr.ty, elemExpr, null, nestedEnum, nestedSubst,
							new HashMap<String, Bool>(), [false], false, outConds, outBindings, outBindingExprs
						);
						ei = ei + 1;
					}
				} else {
					var lenField = mkExpr(TypedExprKind.TField(subjectExpr, "length", false), Ty.TyInt, sp);
					var lenConst = mkExpr(TypedExprKind.TConst(TypedConst.TCInt(elements.length)), Ty.TyInt, sp);
					outConds.push(mkExpr(TypedExprKind.TBinOp(BinOp.BOEq, lenField, lenConst), Ty.TyBool, sp));
					var elemTy = PatternChecker.extractArrayElemTy(resolvedSubj, this.scope.allocMono());
					var ei = 0;
					while (ei < elements.length) {
						var elemExtract = mkExpr(
							TypedExprKind.TArray(subjectExpr, mkExpr(TypedExprKind.TConst(TypedConst.TCInt(ei)), Ty.TyInt, sp)),
							elemTy,
							sp
						);
						var nestedEnum = this.lookupEnumByTy(unwrapNullTy(elemTy));
						var nestedSubst = nestedEnum != null ? PatternChecker.buildEnumSubst(nestedEnum, unwrapNullTy(elemTy)) : new HashMap<String, Ty>();
						compilePatternCondAndBindings(
							elements[ei], elemTy, elemExtract, null, nestedEnum, nestedSubst,
							new HashMap<String, Bool>(), [false], false, outConds, outBindings, outBindingExprs
						);
						ei = ei + 1;
					}
				}
		}
	}

	static function substLocalRefsList(list:Array<TypedExpr>, substMap:HashMap<Int, TypedExpr>):Array<TypedExpr> {
		var out:Array<TypedExpr> = [];
		var i = 0;
		while (i < list.length) {
			out.push(substLocalRefs(list[i], substMap));
			i = i + 1;
		}
		return out;
	}

	static function substLocalRefs(e:TypedExpr, substMap:HashMap<Int, TypedExpr>):TypedExpr {
		var nextKind = switch (e.kind) {
			case TConst(_): e.kind;
			case TLocal(v):
				var repl = substMap.get(v.id);
				if (repl != null) {
					return repl;
				}
				e.kind;
			case TArray(target, index):
				TypedExprKind.TArray(substLocalRefs(target, substMap), substLocalRefs(index, substMap));
			case TBinOp(op, lhs, rhs):
				TypedExprKind.TBinOp(op, substLocalRefs(lhs, substMap), substLocalRefs(rhs, substMap));
			case TUnOp(op, isPostfix, operand):
				TypedExprKind.TUnOp(op, isPostfix, substLocalRefs(operand, substMap));
			case TField(target, fieldName, isStatic):
				TypedExprKind.TField(substLocalRefs(target, substMap), fieldName, isStatic);
			case TTypeExpr(_): e.kind;
			case TCall(callee, args):
				TypedExprKind.TCall(substLocalRefs(callee, substMap), substLocalRefsList(args, substMap));
			case TNew(cls, tps, args):
				TypedExprKind.TNew(cls, tps, substLocalRefsList(args, substMap));
			case TFunction(_): e.kind;
			case TVar(v, init):
				TypedExprKind.TVar(v, init != null ? substLocalRefs(init, substMap) : null);
			case TBlock(stmts):
				TypedExprKind.TBlock(substLocalRefsList(stmts, substMap));
			case TIf(cond, thenB, elseB):
				TypedExprKind.TIf(
					substLocalRefs(cond, substMap),
					substLocalRefs(thenB, substMap),
					elseB != null ? substLocalRefs(elseB, substMap) : null
				);
			case TWhile(cond, body, isDo):
				TypedExprKind.TWhile(substLocalRefs(cond, substMap), substLocalRefs(body, substMap), isDo);
			case TSwitch(subj, cases, def):
				var outCases:Array<TypedSwitchCase> = [];
				var sci = 0;
				while (sci < cases.length) {
					var sc = cases[sci];
					outCases.push({
						values: substLocalRefsList(sc.values, substMap),
						body: substLocalRefs(sc.body, substMap),
						span: sc.span
					});
					sci = sci + 1;
				}
				TypedExprKind.TSwitch(
					substLocalRefs(subj, substMap),
					outCases,
					def != null ? substLocalRefs(def, substMap) : null
				);
			case TTry(_, _): e.kind;
			case TReturn(v):
				TypedExprKind.TReturn(v != null ? substLocalRefs(v, substMap) : null);
			case TBreak: e.kind;
			case TContinue: e.kind;
			case TThrow(v):
				TypedExprKind.TThrow(substLocalRefs(v, substMap));
			case TCast(inner, t):
				TypedExprKind.TCast(substLocalRefs(inner, substMap), t);
			case TArrayDecl(elems):
				TypedExprKind.TArrayDecl(substLocalRefsList(elems, substMap));
			case TObjectDecl(fields):
				var outFields:Array<TypedObjectField> = [];
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					outFields.push({name: f.name, expr: substLocalRefs(f.expr, substMap), span: f.span});
					i = i + 1;
				}
				TypedExprKind.TObjectDecl(outFields);
			case TMeta(meta, inner):
				TypedExprKind.TMeta(meta, substLocalRefs(inner, substMap));
			case TEnumIndex(inner):
				TypedExprKind.TEnumIndex(substLocalRefs(inner, substMap));
			case TEnumParameter(inner, en, ctor, idx):
				TypedExprKind.TEnumParameter(substLocalRefs(inner, substMap), en, ctor, idx);
		};
		return {kind: nextKind, ty: e.ty, span: e.span, floatRole: e.floatRole};
	}

	function inferSwitchAsIfChain(subject:Expr, cases:Array<typer.Ast.SwitchCase>, defaultBody:Null<Expr>, expected:Null<Ty>, sp:Span):TypedExpr {
		this.scope.pushBlock();
		var setupStmts:Array<TypedExpr> = [];
		var tupleLiteral = unwrapArrayLiteral(subject);
		var tupleElems:Null<Array<TypedExpr>> = null;
		var subjRef:TypedExpr;
		var subjEnum:Null<TypedEnumDecl> = null;
		var enumSubst = new HashMap<String, Ty>();

		if (tupleLiteral != null) {
			var elems:Array<TypedExpr> = [];
			var ei = 0;
			while (ei < tupleLiteral.length) {
				var te = inferExpr(tupleLiteral[ei], null);
				var boxTy = Ty.TyClass("Array", [te.ty]);
				var boxVar = this.scope.allocVar("_sw" + ei, boxTy, true, FloatRole.FRNone, tupleLiteral[ei].span);
				boxVar.name = "_sw" + ei + "_" + boxVar.id;
				this.scope.defineLocal(boxVar);
				var boxRef = mkExpr(TypedExprKind.TLocal(boxVar), boxTy, tupleLiteral[ei].span);
				var boxEmpty = mkExpr(TypedExprKind.TArrayDecl([]), boxTy, tupleLiteral[ei].span);
				setupStmts.push(mkExpr(TypedExprKind.TVar(boxVar, null), Ty.TyVoid, tupleLiteral[ei].span));
				setupStmts.push(mkExpr(TypedExprKind.TBinOp(BinOp.BOAssign, boxRef, boxEmpty), boxTy, tupleLiteral[ei].span));
				var pushField = mkExpr(TypedExprKind.TField(boxRef, "push", false), Ty.TyFn([{name: "x", ty: te.ty, isOptional: false}], Ty.TyInt), tupleLiteral[ei].span);
				setupStmts.push(mkExpr(TypedExprKind.TCall(pushField, [te]), Ty.TyInt, tupleLiteral[ei].span));
				var elemRef = mkExpr(
					TypedExprKind.TArray(boxRef, mkExpr(TypedExprKind.TConst(TypedConst.TCInt(0)), Ty.TyInt, tupleLiteral[ei].span)),
					te.ty,
					tupleLiteral[ei].span
				);
				elems.push(elemRef);
				ei = ei + 1;
			}
			tupleElems = elems;
			subjRef = elems.length > 0 ? elems[0] : mkExpr(TypedExprKind.TConst(TypedConst.TCNull), Ty.TyVoid, subject.span);
		} else {
			var ts = inferExpr(subject, null);
			var boxTy = Ty.TyClass("Array", [ts.ty]);
			var boxVar = this.scope.allocVar("_sw", boxTy, true, FloatRole.FRNone, subject.span);
			boxVar.name = "_sw_" + boxVar.id;
			this.scope.defineLocal(boxVar);
			var boxRef = mkExpr(TypedExprKind.TLocal(boxVar), boxTy, subject.span);
			var boxEmpty = mkExpr(TypedExprKind.TArrayDecl([]), boxTy, subject.span);
			setupStmts.push(mkExpr(TypedExprKind.TVar(boxVar, null), Ty.TyVoid, subject.span));
			setupStmts.push(mkExpr(TypedExprKind.TBinOp(BinOp.BOAssign, boxRef, boxEmpty), boxTy, subject.span));
			var pushField = mkExpr(TypedExprKind.TField(boxRef, "push", false), Ty.TyFn([{name: "x", ty: ts.ty, isOptional: false}], Ty.TyInt), subject.span);
			setupStmts.push(mkExpr(TypedExprKind.TCall(pushField, [ts]), Ty.TyInt, subject.span));
			subjRef = mkExpr(
				TypedExprKind.TArray(boxRef, mkExpr(TypedExprKind.TConst(TypedConst.TCInt(0)), Ty.TyInt, subject.span)),
				ts.ty,
				subject.span
			);
			var enumCheckTy = unwrapNullTy(ts.ty);
			subjEnum = lookupEnumByTy(enumCheckTy);
			if (subjEnum != null) {
				enumSubst = PatternChecker.buildEnumSubst(subjEnum, enumCheckTy);
			}
		}

		var covered = new HashMap<String, Bool>();
		var hasWildcard:Array<Bool> = [defaultBody != null];
		var compiledArms:Array<CompiledSwitchArm> = [];
		var resTy:Null<Ty> = expected;

		var ci = 0;
		while (ci < cases.length) {
			var sc = cases[ci];
			this.scope.pushBlock();
			var bindings:Array<TypedExpr> = [];
			var bindingExprs = new HashMap<Int, TypedExpr>();
			var armConds:Array<TypedExpr> = [];
			var isUnconditional = false;
			var markCov = sc.guard == null;
			var pi = 0;
			while (pi < sc.patterns.length) {
				var pConds:Array<TypedExpr> = [];
				compilePatternCondAndBindings(
					sc.patterns[pi],
					subjRef.ty,
					subjRef,
					tupleElems,
					subjEnum,
					enumSubst,
					covered,
					hasWildcard,
					markCov,
					pConds,
					bindings,
					bindingExprs
				);
				var pJoined = joinConds(pConds, BinOp.BOAnd, sc.span);
				if (pJoined == null) {
					isUnconditional = true;
				} else {
					armConds.push(pJoined);
				}
				pi = pi + 1;
			}
			var finalCond:Null<TypedExpr> = isUnconditional ? null : joinConds(armConds, BinOp.BOOr, sc.span);
			if (sc.guard != null) {
				var tg = inferExpr(sc.guard, Ty.TyBool);
				var guardCond = substLocalRefs(tg, bindingExprs);
				if (finalCond == null) {
					finalCond = guardCond;
				} else {
					finalCond = mkExpr(TypedExprKind.TBinOp(BinOp.BOAnd, finalCond, guardCond), Ty.TyBool, sc.guard.span);
				}
			}
			var armExpected = switchArmExpected(expected, resTy, sc.body);
			var tb = inferExpr(sc.body, armExpected);
			if (!exprAlwaysExits(tb)) {
				var discard = this.discardingValue || (expected != null && isVoidTy(expected));
				if (discard) {
					var merged = resTy == null ? tb.ty : this.unifier.commonType(resTy, tb.ty);
					resTy = isTyError(merged) ? Ty.TyVoid : merged;
				} else {
					resTy = resTy == null ? tb.ty : commonTypeOrReport(resTy, tb.ty, sc.span, "switch branch");
				}
			}
			compiledArms.push({cond: finalCond, bindings: bindings, body: tb, span: sc.span});
			this.scope.popScope();
			ci = ci + 1;
		}

		var typedDef:Null<TypedExpr> = null;
		if (defaultBody != null) {
			this.scope.pushBlock();
			var defExpected = switchArmExpected(expected, resTy, defaultBody);
			typedDef = inferExpr(defaultBody, defExpected);
			if (!exprAlwaysExits(typedDef)) {
				var discard = this.discardingValue || (expected != null && isVoidTy(expected));
				if (discard) {
					var merged = resTy == null ? typedDef.ty : this.unifier.commonType(resTy, typedDef.ty);
					resTy = isTyError(merged) ? Ty.TyVoid : merged;
				} else {
					resTy = resTy == null ? typedDef.ty : commonTypeOrReport(resTy, typedDef.ty, typedDef.span, "switch default branch");
				}
			}
			this.scope.popScope();
		}

		if (subjEnum != null) {
			PatternChecker.checkExhaustiveness(subjEnum, covered, hasWildcard[0], sp, this.diags);
		}

		var finalTy = resTy != null ? resTy : Ty.TyVoid;
		var acc:Null<TypedExpr> = typedDef;
		var ai = compiledArms.length - 1;
		while (ai >= 0) {
			var arm = compiledArms[ai];
			var thenBody = arm.body;
			if (arm.bindings.length > 0) {
				var stmts:Array<TypedExpr> = [];
				var bi = 0;
				while (bi < arm.bindings.length) {
					stmts.push(arm.bindings[bi]);
					bi = bi + 1;
				}
				stmts.push(arm.body);
				thenBody = mkExpr(TypedExprKind.TBlock(stmts), arm.body.ty, arm.span);
			}
			if (arm.cond == null) {
				acc = thenBody;
			} else {
				var armTy = acc != null ? finalTy : Ty.TyVoid;
				acc = mkExpr(TypedExprKind.TIf(arm.cond, thenBody, acc), armTy, arm.span);
			}
			ai = ai - 1;
		}
		this.scope.popScope();
		var bodyExpr = acc != null ? acc : mkExpr(TypedExprKind.TBlock([]), Ty.TyVoid, sp);
		if (setupStmts.length > 0) {
			setupStmts.push(bodyExpr);
			return mkExpr(TypedExprKind.TBlock(setupStmts), bodyExpr.ty, sp);
		}
		return bodyExpr;
	}

	static function isReadOnlyArrayTy(ty:Ty):Bool {
		var res = false;
		switch (TyUtil.follow(ty)) {
			case TyClass(n, ps):
				res = (n == "std.ReadOnlyArray" || n == "haxe.ds.ReadOnlyArray" || n == "ReadOnlyArray") && ps.length == 1;
			case TyAbstract(n, ps, _):
				res = (n == "std.ReadOnlyArray" || n == "haxe.ds.ReadOnlyArray" || n == "ReadOnlyArray") && ps.length == 1;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyInterface(_, _), TyEnum(_, _), TyTypedef(_, _, _),
				TyAnon(_), TyFn(_, _), TyParam(_), TyMono(_),
				TyDynamic(_), TyTypeRef(_), TyError:
				res = false;
		}
		return res;
	}

	static function isArrayOrReadOnlyTy(ty:Ty):Bool {
		var res = false;
		switch (TyUtil.follow(ty)) {
			case TyClass(n, ps):
				res = n == "Array" && ps.length == 1;
			case TyNull(inner):
				res = isArrayOrReadOnlyTy(inner);
			case TyAbstract(_, _, _), TyVoid, TyBool, TyInt, TyFloat, TyString,
				TyInterface(_, _), TyEnum(_, _), TyTypedef(_, _, _),
				TyAnon(_), TyFn(_, _), TyParam(_), TyMono(_),
				TyDynamic(_), TyTypeRef(_), TyError:
				res = false;
		}
		return res;
	}

	function extractIntervalBounds(iter:Expr):Null<IntervalBounds> {
		var res:Null<IntervalBounds> = null;
		switch (iter.kind) {
			case EBinOp(op, left, right):
				switch (op) {
					case BOInterval:
						res = {start: left, end: right};
					case BOAdd, BOSub, BOMul, BODiv, BOMod, BOAnd, BOOr, BOEq, BONe,
						BOLt, BOLe, BOGt, BOGe, BOBitAnd, BOBitOr, BOBitXor, BOShl,
						BOShr, BOUShr, BONullCoalesce, BOIn, BOAssign, BOAssignOp(_):
						res = null;
				}
			case EParent(inner):
				res = extractIntervalBounds(inner);
			case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
				EBool(_), ENull, EIdent(_), EThis, ESuper, EField(_, _, _), EIndex(_, _),
				EArray(_), EMap(_), EObject(_), ENew(_, _), ECall(_, _),
				EUnOp(_, _, _), ETernary(_, _, _), EIf(_, _, _), ESwitch(_, _, _),
				EFor(_, _, _), EWhile(_, _, _), EBreak, EContinue, EReturn(_),
				ETry(_, _), EThrow(_), ELocalVar(_, _, _, _), EBlock(_),
				EFunction(_, _, _, _, _), ECast(_, _), ETypeCheck(_, _),
				EUntyped(_), EMeta(_, _):
				res = null;
		}
		return res;
	}

	function inferFor(varName:String, iter:Expr, body:Expr, sp:Span):TypedExpr {
		var bounds = extractIntervalBounds(iter);
		if (bounds != null) {
			var tStart = inferExpr(bounds.start, Ty.TyInt);
			var tEnd = inferExpr(bounds.end, Ty.TyInt);
			this.scope.pushBlock();
			var startVar = this.scope.allocVar("_g", Ty.TyInt, false, FloatRole.FRNone, bounds.start.span);
			this.scope.defineLocal(startVar);
			var endVar = this.scope.allocVar("_g1", Ty.TyInt, false, FloatRole.FRNone, bounds.end.span);
			this.scope.defineLocal(endVar);
			var startDecl = mkExpr(TypedExprKind.TVar(startVar, tStart), Ty.TyVoid, bounds.start.span);
			var endDecl = mkExpr(TypedExprKind.TVar(endVar, tEnd), Ty.TyVoid, bounds.end.span);
			var loopCond = mkExpr(
				TypedExprKind.TBinOp(
					BinOp.BOLt,
					mkExpr(TypedExprKind.TLocal(startVar), Ty.TyInt, bounds.start.span),
					mkExpr(TypedExprKind.TLocal(endVar), Ty.TyInt, bounds.end.span)
				),
				Ty.TyBool,
				iter.span
			);
			this.scope.enterLoop();
			var loopVar = this.scope.allocVar(varName, Ty.TyInt, false, FloatRole.FRNone, sp);
			this.scope.defineLocal(loopVar);
			var incExpr = mkExpr(
				TypedExprKind.TUnOp(UnOp.UOInc, true, mkExpr(TypedExprKind.TLocal(startVar), Ty.TyInt, bounds.start.span)),
				Ty.TyInt,
				sp
			);
			var varDecl = mkExpr(TypedExprKind.TVar(loopVar, incExpr), Ty.TyVoid, sp);
			var tBody = inferExpr(body, Ty.TyVoid);
			this.scope.exitLoop();
			this.scope.popScope();
			var loopBlock = mkExpr(TypedExprKind.TBlock([varDecl, tBody]), Ty.TyVoid, sp);
			var whileExpr = mkExpr(TypedExprKind.TWhile(loopCond, loopBlock, false), Ty.TyVoid, sp);
			return mkExpr(TypedExprKind.TBlock([startDecl, endDecl, whileExpr]), Ty.TyVoid, sp);
		}
		var tIter = inferExpr(iter, null);
		var elemTy = resolveForElemType(iter, tIter.ty);
		if (isArrayOrReadOnlyTy(tIter.ty)) {
			this.scope.pushBlock();
			var idxVar = this.scope.allocVar("_g", Ty.TyInt, false, FloatRole.FRNone, sp);
			this.scope.defineLocal(idxVar);
			var arrVar = this.scope.allocVar("_g1", tIter.ty, false, FloatRole.FRNone, tIter.span);
			this.scope.defineLocal(arrVar);
			var idxDecl = mkExpr(TypedExprKind.TVar(idxVar, mkExpr(TypedExprKind.TConst(TypedConst.TCInt(0)), Ty.TyInt, sp)), Ty.TyVoid, sp);
			var arrDecl = mkExpr(TypedExprKind.TVar(arrVar, tIter), Ty.TyVoid, tIter.span);
			var lenExpr = mkExpr(TypedExprKind.TField(mkExpr(TypedExprKind.TLocal(arrVar), tIter.ty, tIter.span), "length", false), Ty.TyInt, tIter.span);
			var loopCond = mkExpr(
				TypedExprKind.TBinOp(
					BinOp.BOLt,
					mkExpr(TypedExprKind.TLocal(idxVar), Ty.TyInt, sp),
					lenExpr
				),
				Ty.TyBool,
				iter.span
			);
			this.scope.enterLoop();
			var loopVar = this.scope.allocVar(varName, elemTy, false, FloatRole.FRNone, sp);
			this.scope.defineLocal(loopVar);
			var incExpr = mkExpr(
				TypedExprKind.TUnOp(UnOp.UOInc, true, mkExpr(TypedExprKind.TLocal(idxVar), Ty.TyInt, sp)),
				Ty.TyInt,
				sp
			);
			var elemAccess = mkExpr(
				TypedExprKind.TArray(mkExpr(TypedExprKind.TLocal(arrVar), tIter.ty, tIter.span), incExpr),
				elemTy,
				sp
			);
			var varDecl = mkExpr(TypedExprKind.TVar(loopVar, elemAccess), Ty.TyVoid, sp);
			var tBody = inferExpr(body, Ty.TyVoid);
			this.scope.exitLoop();
			this.scope.popScope();
			var loopBlock = mkExpr(TypedExprKind.TBlock([varDecl, tBody]), Ty.TyVoid, sp);
			var whileExpr = mkExpr(TypedExprKind.TWhile(loopCond, loopBlock, false), Ty.TyVoid, sp);
			return mkExpr(TypedExprKind.TBlock([idxDecl, arrDecl, whileExpr]), Ty.TyVoid, sp);
		}
		var loopCond = buildForLoopCond(iter, tIter, elemTy);
		this.scope.pushBlock();
		this.scope.enterLoop();
		var loopVar = this.scope.allocVar(varName, elemTy, false, FloatRole.FRNone, sp);
		this.scope.defineLocal(loopVar);
		var varDecl = mkExpr(TypedExprKind.TVar(loopVar, null), elemTy, sp);
		var tBody = inferExpr(body, Ty.TyVoid);
		this.scope.exitLoop();
		this.scope.popScope();
		var loopBlock = mkExpr(TypedExprKind.TBlock([varDecl, tBody]), Ty.TyVoid, sp);
		return mkExpr(TypedExprKind.TWhile(loopCond, loopBlock, false), Ty.TyVoid, sp);
	}

	function inferWhile(cond:Expr, body:Expr, isDoWhile:Bool, sp:Span):TypedExpr {
		var tc = inferExpr(cond, Ty.TyBool);
		this.scope.enterLoop();
		var tb = inferExpr(body, Ty.TyVoid);
		this.scope.exitLoop();
		return mkExpr(TypedExprKind.TWhile(tc, tb, isDoWhile), Ty.TyVoid, sp);
	}

	function inferReturn(value:Null<Expr>, sp:Span):TypedExpr {
		var curRet = this.scope.currentReturnTy();
		if (value != null) {
			var tv = inferExpr(value, curRet);
			if (curRet != null) {
				this.unifyOrReportResultMismatch(curRet, tv.ty, tv.span, "return value");
				var expElem = extractExpectedArrayElem(TyUtil.follow(curRet));
				if (expElem != null) {
					switch (TyUtil.followMono(tv.ty)) {
						case TyClass(cn, cps):
							if (cn == "Array" && cps.length == 1) {
								this.unifyOrReportMismatch(expElem, cps[0], tv.span, "return array element");
							}
						case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
							TyInterface(_, _), TyEnum(_, _), TyAbstract(_, _, _),
							TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
							TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
					}
				}
			}
			return mkExpr(TypedExprKind.TReturn(tv), Ty.TyVoid, sp);
		} else {
			if (curRet != null) {
				this.unifyOrReportMismatch(curRet, Ty.TyVoid, sp, "return value");
			}
			return mkExpr(TypedExprKind.TReturn(null), Ty.TyVoid, sp);
		}
	}

	function inferTry(body:Expr, catches:Array<typer.Ast.CatchClause>, expected:Null<Ty>, sp:Span):TypedExpr {
		this.scope.enterTry();
		var tb = inferExpr(body, expected);
		this.scope.exitTry();
		var typedCatches:Array<TypedCatch> = [];
		var resTy = tb.ty;
		var ci = 0;
		while (ci < catches.length) {
			var cc = catches[ci];
			var cTy = resolveTypeRef(cc.ty);
			this.scope.pushBlock();
			var cv = this.scope.allocVar(cc.name, cTy, false, FloatRole.FRNone, cc.span);
			this.scope.defineLocal(cv);
			var cBody = inferExpr(cc.body, expected);
			var discard = this.discardingValue || (expected != null && isVoidTy(expected));
			if (discard) {
				var merged = this.unifier.commonType(resTy, cBody.ty);
				resTy = isTyError(merged) ? Ty.TyVoid : merged;
			} else {
				resTy = commonTypeOrReport(resTy, cBody.ty, cc.span, "try/catch branch");
			}
			typedCatches.push({local: cv, body: cBody, span: cc.span});
			this.scope.popScope();
			ci = ci + 1;
		}
		return mkExpr(TypedExprKind.TTry(tb, typedCatches), resTy, sp);
	}

	function inferLocalVar(name:String, isFinal:Bool, tyRef:Null<TypeRef>, init:Null<Expr>, sp:Span):TypedExpr {
		var declaredTy:Null<Ty> = tyRef != null ? resolveTypeRef(tyRef) : null;
		var initExpr:Null<TypedExpr> = null;
		var finalTy:Ty = declaredTy != null ? declaredTy : this.scope.allocMono();
		if (init != null) {
			initExpr = inferExpr(init, declaredTy);
			if (declaredTy != null) {
				this.unifyOrReportResultMismatch(declaredTy, initExpr.ty, initExpr.span, "variable initializer");
			} else {
				finalTy = initExpr.ty;
			}
		}
		var lv = this.scope.allocVar(name, finalTy, !isFinal, FloatRole.FRNone, sp);
		this.scope.defineLocal(lv);
		return mkExpr(TypedExprKind.TVar(lv, initExpr), finalTy, sp);
	}

	static function extractExpectedFnArgs(ty:Ty):Array<FnArg> {
		var res:Array<FnArg> = [];
		switch (ty) {
			case TyFn(ea, _): res = ea;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = [];
		}
		return res;
	}

	static function extractExpectedFnRet(ty:Ty):Null<Ty> {
		var res:Null<Ty> = null;
		switch (ty) {
			case TyFn(_, er): res = er;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = null;
		}
		return res;
	}

	function inferFunction(mTypeParams:Array<TypeParamDecl>, params:Array<FuncParam>, retRef:Null<TypeRef>, body:Expr, expected:Null<Ty>, sp:Span):TypedExpr {
		var expArgs:Array<FnArg> = [];
		var expRet:Null<Ty> = null;
		if (expected != null) {
			var ef = TyUtil.follow(expected);
			expArgs = extractExpectedFnArgs(ef);
			expRet = extractExpectedFnRet(ef);
		}
		var mtpInfos = allocTypeParamInfos(mTypeParams);
		this.scope.pushTypeParams(mtpInfos);
		this.scope.pushFunction();
		var args:Array<TypedVar> = [];
		var fnArgs:Array<FnArg> = [];
		var ai = 0;
		while (ai < params.length) {
			var prm = params[ai];
			var prmTy:Ty;
			if (prm.ty != null) {
				prmTy = resolveTypeRef(prm.ty);
			} else if (ai < expArgs.length) {
				prmTy = expArgs[ai].ty;
			} else {
				prmTy = this.scope.allocMono();
			}
			var isOpt = prm.isOptional || prm.defaultExpr != null;
			var av = this.scope.allocVar(prm.name, prmTy, false, FloatRole.FRNone, prm.span);
			if (isOpt) {
				av.isOptional = true;
			}
			if (prm.defaultExpr != null) {
				var defTyped = inferExpr(prm.defaultExpr, prmTy);
				this.unifyOrReportResultMismatch(prmTy, defTyped.ty, defTyped.span, "default argument");
				av.defaultExpr = defTyped;
			}
			this.scope.defineLocal(av);
			args.push(av);
			fnArgs.push({name: prm.name, ty: prmTy, isOptional: isOpt});
			ai = ai + 1;
		}
		var retTy:Ty;
		if (retRef != null) {
			retTy = resolveTypeRef(retRef);
		} else if (expRet != null) {
			retTy = expRet;
		} else {
			retTy = this.scope.allocMono();
		}
		this.scope.pushReturnTy(retTy);
		var tBody = inferExpr(body, retTy);
		if (shouldWrapFnBodyInReturn(body, tBody.ty, retTy)) {
			this.unifyOrReportResultMismatch(retTy, tBody.ty, tBody.span, "return value");
			tBody = mkExpr(TypedExprKind.TReturn(tBody), Ty.TyVoid, tBody.span);
		} else {
			tBody = maybeWrapBlockReturn(body, tBody, retTy);
		}
		defaultMonoRetToVoid(retTy);
		this.scope.popReturnTy();
		this.scope.popScope();
		this.scope.popTypeParams();
		return mkExpr(TypedExprKind.TFunction({args: args, retTy: retTy, body: tBody, span: sp}), Ty.TyFn(fnArgs, retTy), sp);
	}

	function maybeWrapBlockReturn(body:Expr, tBody:TypedExpr, retTy:Ty):TypedExpr {
		var isBlock = false;
		switch (body.kind) {
			case EBlock(_):
				isBlock = true;
			case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _), EBool(_),
				ENull, EIdent(_), EThis, ESuper, EField(_, _, _), EIndex(_, _), EArray(_),
				EMap(_), EObject(_), ENew(_, _), ECall(_, _), EBinOp(_, _, _), EUnOp(_, _, _),
				EParent(_), ETernary(_, _, _), EIf(_, _, _), ESwitch(_, _, _), EFor(_, _, _),
				EWhile(_, _, _), EBreak, EContinue, EReturn(_), ETry(_, _), EThrow(_),
				ELocalVar(_, _, _, _), EFunction(_, _, _, _, _), ECast(_, _), ETypeCheck(_, _),
				EUntyped(_), EMeta(_, _):
				isBlock = false;
		}
		if (!isBlock) {
			return tBody;
		}
		var rTy = TyUtil.followMono(retTy);
		if (isVoidTy(rTy) || isUnresolvedMono(rTy)) {
			return tBody;
		}
		switch (tBody.kind) {
			case TBlock(stmts):
				if (stmts.length == 0) {
					return tBody;
				}
				var lastIdx = stmts.length - 1;
				var last = stmts[lastIdx];
				var lTy = TyUtil.followMono(last.ty);
				if (isVoidTy(lTy) || isUnresolvedMono(lTy)) {
					return tBody;
				}
				var alreadyTerminal = false;
				switch (last.kind) {
					case TReturn(_), TThrow(_):
						alreadyTerminal = true;
					case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _),
						TUnOp(_, _, _), TField(_, _, _), TCall(_, _), TNew(_, _, _),
						TFunction(_), TVar(_, _), TBlock(_), TIf(_, _, _), TWhile(_, _, _),
						TSwitch(_, _, _), TTry(_, _), TBreak, TContinue, TCast(_, _),
						TArrayDecl(_), TObjectDecl(_), TTypeExpr(_), TMeta(_, _),
						TEnumIndex(_), TEnumParameter(_, _, _, _):
						alreadyTerminal = false;
				}
				if (!alreadyTerminal) {
					this.unifyOrReportResultMismatch(retTy, last.ty, last.span, "return value");
					stmts[lastIdx] = mkExpr(TypedExprKind.TReturn(last), Ty.TyVoid, last.span);
					return mkExpr(TypedExprKind.TBlock(stmts), Ty.TyVoid, tBody.span);
				}
			case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _),
				TUnOp(_, _, _), TField(_, _, _), TCall(_, _), TNew(_, _, _),
				TFunction(_), TVar(_, _), TIf(_, _, _), TWhile(_, _, _),
				TSwitch(_, _, _), TTry(_, _), TReturn(_), TBreak, TContinue,
				TThrow(_), TCast(_, _), TArrayDecl(_), TObjectDecl(_),
				TTypeExpr(_), TMeta(_, _), TEnumIndex(_), TEnumParameter(_, _, _, _):
		}
		return tBody;
	}

	static function shouldWrapFnBodyInReturn(body:Expr, bodyTy:Ty, retTy:Ty):Bool {
		var isExpr = true;
		switch (body.kind) {
			case EBlock(_), EReturn(_), EThrow(_), EWhile(_, _, _), EFor(_, _, _), EIf(_, _, _), ESwitch(_, _, _), ETry(_, _), ELocalVar(_, _, _, _):
				isExpr = false;
			case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _), EBool(_),
				ENull, EIdent(_), EThis, ESuper, EField(_, _, _), EIndex(_, _), EArray(_),
				EMap(_), EObject(_), ENew(_, _), ECall(_, _), EBinOp(_, _, _), EUnOp(_, _, _),
				EParent(_), ETernary(_, _, _), EBreak, EContinue, EFunction(_, _, _, _, _),
				ECast(_, _), ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
				isExpr = true;
		}
		if (!isExpr) {
			return false;
		}
		var bTy = TyUtil.followMono(bodyTy);
		var rTy = TyUtil.followMono(retTy);
		if (isVoidTy(bTy) || isVoidTy(rTy) || isUnresolvedMono(bTy)) {
			return false;
		}
		return true;
	}

	static function isVoidTy(ty:Ty):Bool {
		var res = false;
		switch (TyUtil.follow(ty)) {
			case TyVoid: res = true;
			case TyBool, TyInt, TyFloat, TyString, TyNull(_), TyClass(_, _),
				TyInterface(_, _), TyEnum(_, _), TyAbstract(_, _, _), TyTypedef(_, _, _),
				TyAnon(_), TyFn(_, _), TyParam(_), TyMono(_), TyDynamic(_),
				TyTypeRef(_), TyError: res = false;
		}
		return res;
	}

	function inferExpr(expr:Expr, expected:Null<Ty>):TypedExpr {
		var sp = expr.span;
		var prevDiscard = this.discardingValue;
		var myDiscard = prevDiscard || (expected != null && isVoidTy(expected));
		switch (expr.kind) {
			case EBlock(_), EIf(_, _, _), ESwitch(_, _, _), ETry(_, _), EParent(_), EMeta(_, _):
				this.discardingValue = myDiscard;
			case _:
				this.discardingValue = false;
		}
		var res = mkExpr(TypedExprKind.TConst(TypedConst.TCNull), Ty.TyVoid, sp);
		switch (expr.kind) {
			case EInt(value, _):
				res = inferIntLit(value, expected, sp);
			case EFloat(value):
				res = {kind: TypedExprKind.TConst(TypedConst.TCFloat(value)), ty: Ty.TyFloat, span: sp, floatRole: FloatRole.FRValue};
			case EString(value):
				res = mkExpr(TypedExprKind.TConst(TypedConst.TCString(value)), Ty.TyString, sp);
			case EInterpString(parts):
				res = inferInterpString(parts, sp);
			case ERegex(pattern, flags):
				res = mkExpr(
					TypedExprKind.TNew("EReg", [], [
						mkExpr(TypedExprKind.TConst(TypedConst.TCString(pattern)), Ty.TyString, sp),
						mkExpr(TypedExprKind.TConst(TypedConst.TCString(flags)), Ty.TyString, sp)
					]),
					Ty.TyClass("EReg", []),
					sp
				);
			case EBool(value):
				res = mkExpr(TypedExprKind.TConst(TypedConst.TCBool(value)), Ty.TyBool, sp);
			case ENull:
				var nullTy = expected != null ? expected : Ty.TyNull(this.scope.allocMono());
				res = mkExpr(TypedExprKind.TConst(TypedConst.TCNull), nullTy, sp);
			case EThis:
				res = inferThis(sp);
			case ESuper:
				var cls = this.scope.currentClass();
				var supTy = (cls != null && cls.superClass != null) ? cls.superClass : this.scope.allocMono();
				res = mkExpr(TypedExprKind.TConst(TypedConst.TCSuper), supTy, sp);
			case EIdent(name):
				res = inferIdent(name, expected, sp);
			case EParent(inner):
				res = inferExpr(inner, expected);
			case EMeta(meta, inner):
				var ti = inferExpr(inner, expected);
				res = mkExpr(TypedExprKind.TMeta(meta, ti), ti.ty, sp);
			case EField(target, name, isSafe):
				res = inferField(target, name, isSafe, sp);
			case EIndex(target, index):
				var tt = inferExpr(target, null);
				var tidx = inferExpr(index, Ty.TyInt);
				var elemTy = resolveIndexType(tt.ty);
				res = mkExpr(TypedExprKind.TArray(tt, tidx), elemTy, sp);
			case EArray(elements):
				res = inferArray(elements, expected, sp);
			case EMap(entries):
				res = inferMap(entries, sp);
			case EObject(fields):
				res = inferObject(fields, expected, sp);
			case ENew(typeRef, args):
				res = inferNew(typeRef, args, sp);
			case ECall(callee, args):
				res = inferCall(callee, args, expected, sp);
			case EBinOp(op, lhs, rhs):
				res = inferBinOp(op, lhs, rhs, sp);
			case EUnOp(op, isPostfix, operand):
				res = inferUnOp(op, isPostfix, operand, sp);
			case EBlock(stmts):
				res = inferBlock(stmts, expected, sp);
			case EIf(cond, thenBranch, elseBranch):
				res = inferIf(cond, thenBranch, elseBranch, expected, sp);
			case ETernary(cond, thenBranch, elseBranch):
				res = inferTernary(cond, thenBranch, elseBranch, expected, sp);
			case ESwitch(subject, cases, defaultBody):
				res = inferSwitch(subject, cases, defaultBody, expected, sp);
			case EFor(varName, iter, body):
				res = inferFor(varName, iter, body, sp);
			case EWhile(cond, body, isDoWhile):
				res = inferWhile(cond, body, isDoWhile, sp);
			case EBreak:
				res = mkExpr(TypedExprKind.TBreak, Ty.TyVoid, sp);
			case EContinue:
				res = mkExpr(TypedExprKind.TContinue, Ty.TyVoid, sp);
			case EReturn(value):
				res = inferReturn(value, sp);
			case ETry(body, catches):
				res = inferTry(body, catches, expected, sp);
			case EThrow(value):
				var tv = inferExpr(value, null);
				res = mkExpr(TypedExprKind.TThrow(tv), Ty.TyVoid, sp);
			case ELocalVar(name, isFinal, tyRef, init):
				res = inferLocalVar(name, isFinal, tyRef, init, sp);
			case EFunction(fnName, mTypeParams, params, retRef, body):
				res = inferFunctionExpr(fnName, mTypeParams, params, retRef, body, expected, sp);
			case ECast(inner, tyRef):
				var targetTy = tyRef != null ? resolveTypeRef(tyRef) : Ty.TyDynamic(null);
				var ti = inferExpr(inner, null);
				res = mkExpr(TypedExprKind.TCast(ti, targetTy), targetTy, sp);
			case ETypeCheck(inner, tyRef):
				var targetTy = resolveTypeRef(tyRef);
				var ti = inferExpr(inner, targetTy);
				this.unifyOrReportResultMismatch(targetTy, ti.ty, ti.span, "type check");
				if (isReadOnlyArrayTy(targetTy) && !isReadOnlyArrayTy(ti.ty)) {
					res = mkExpr(ti.kind, targetTy, ti.span);
				} else {
					res = ti;
				}
			case EUntyped(inner):
				var ti = inferExpr(inner, null);
				res = mkExpr(ti.kind, Ty.TyDynamic(null), sp);
		}
		this.discardingValue = prevDiscard;
		return res;
	}

	function inferFunctionExpr(fnName:Null<String>, mTypeParams:Array<TypeParamDecl>, params:Array<FuncParam>, retRef:Null<TypeRef>, body:Expr, expected:Null<Ty>, sp:Span):TypedExpr {
		if (fnName != null) {
			var fv = this.scope.allocVar(fnName, this.scope.allocMono(), false, FloatRole.FRNone, sp);
			this.scope.defineLocal(fv);
			var fnExpr = inferFunction(mTypeParams, params, retRef, body, expected, sp);
			this.unifyOrReportResultMismatch(fv.ty, fnExpr.ty, fnExpr.span, "function assignment");
			return mkExpr(TypedExprKind.TVar(fv, fnExpr), Ty.TyVoid, sp);
		}
		return inferFunction(mTypeParams, params, retRef, body, expected, sp);
	}

	function inferIdent(name:String, expected:Null<Ty>, sp:Span):TypedExpr {
		var local = this.scope.lookupLocal(name);
		if (local != null) {
			return mkExpr(TypedExprKind.TLocal(local), local.ty, sp);
		}
		var cls = this.scope.currentClass();
		if (cls != null) {
			if (!this.scope.inStatic()) {
				var inst = lookupClassField(cls.fullName, name, false);
				if (inst != null) {
					var thisExpr = mkExpr(TypedExprKind.TConst(TypedConst.TCThis), Ty.TyClass(cls.fullName, []), sp);
					return mkExpr(TypedExprKind.TField(thisExpr, name, false), inst.ty, sp);
				}
			}
			var stat = lookupClassField(cls.fullName, name, true);
			if (stat != null) {
				var typeExpr = mkExpr(TypedExprKind.TTypeExpr(cls.fullName), Ty.TyTypeRef(Ty.TyClass(cls.fullName, [])), sp);
				return mkExpr(TypedExprKind.TField(typeExpr, name, true), stat.ty, sp);
			}
		}
		if (expected != null) {
			var expectedCtorFirst = resolveExpectedEnumCtor(name, expected, sp);
			if (expectedCtorFirst != null) {
				return expectedCtorFirst;
			}
		}
		var imps = this.scope.currentImports;
		if (imps != null) {
			var enumFull = imps.localEnumCtors.get(name);
			if (enumFull != null) {
				var en = this.enumsByName.get(enumFull);
				if (en != null) {
					var ctor = PatternChecker.findEnumCtor(en, name);
					if (ctor != null) {
						var typeExpr = mkExpr(TypedExprKind.TTypeExpr(enumFull), Ty.TyTypeRef(Ty.TyEnum(enumFull, [])), sp);
						return mkExpr(TypedExprKind.TField(typeExpr, name, true), this.unifier.instantiate(ctor.ty, en.typeParams), sp);
					}
				}
			}
			var modFieldsRes = lookupModuleFieldsIdent(imps, name, sp);
			if (modFieldsRes != null) {
				return modFieldsRes;
			}
			var staticImpRes = lookupStaticImportIdent(imps, name, sp);
			if (staticImpRes != null) {
				return staticImpRes;
			}
		}
		var fullName = resolveTypePath([], name, null);
		if (isKnownType(fullName)) {
			var namedTy = constructNamedTy(fullName, [], name);
			return mkExpr(TypedExprKind.TTypeExpr(fullName), Ty.TyTypeRef(namedTy), sp);
		}
		if (expected != null) {
			var expectedCtor = resolveExpectedEnumCtor(name, expected, sp);
			if (expectedCtor != null) {
				return expectedCtor;
			}
		}
		return mkExpr(TypedExprKind.TTypeExpr(name), this.scope.allocMono(), sp);
	}

	function lookupModuleFieldsIdent(imps:ModuleImports, name:String, sp:Span):Null<TypedExpr> {
		var modPath = imps.modulePath;
		if (modPath == null || modPath.length == 0) {
			return null;
		}
		var dotIdx = modPath.lastIndexOf(".");
		var packPrefix = dotIdx >= 0 ? modPath.substr(0, dotIdx + 1) : "";
		var modBase = dotIdx >= 0 ? modPath.substr(dotIdx + 1) : modPath;
		var fieldsCls = packPrefix + "_" + modBase + "." + modBase + "_Fields_";
		var stat = lookupClassField(fieldsCls, name, true);
		if (stat != null) {
			var typeExpr = mkExpr(TypedExprKind.TTypeExpr(fieldsCls), Ty.TyTypeRef(Ty.TyClass(fieldsCls, [])), sp);
			return mkExpr(TypedExprKind.TField(typeExpr, name, true), stat.ty, sp);
		}
		var fieldsClsFlat = modPath + "_Fields_";
		var statFlat = lookupClassField(fieldsClsFlat, name, true);
		if (statFlat != null) {
			var typeExprFlat = mkExpr(TypedExprKind.TTypeExpr(fieldsClsFlat), Ty.TyTypeRef(Ty.TyClass(fieldsClsFlat, [])), sp);
			return mkExpr(TypedExprKind.TField(typeExprFlat, name, true), statFlat.ty, sp);
		}
		return null;
	}

	function lookupStaticImportIdent(imps:ModuleImports, name:String, sp:Span):Null<TypedExpr> {
		var imported = imps.directTypes.get(name);
		if (imported == null) {
			return null;
		}
		var dotIdx = imported.lastIndexOf(".");
		if (dotIdx <= 0) {
			return null;
		}
		var ownerPath = imported.substr(0, dotIdx);
		var fieldName = imported.substr(dotIdx + 1);
		if (fieldName.length == 0) {
			return null;
		}
		var resolvedOwner = this.classesByName.exists(ownerPath) || this.enumsByName.exists(ownerPath) ? ownerPath : resolveCanonicalTypePath(ownerPath);
		if (resolvedOwner == null) {
			resolvedOwner = ownerPath;
		}
		var en = this.enumsByName.get(resolvedOwner);
		if (en != null) {
			var ctor = PatternChecker.findEnumCtor(en, fieldName);
			if (ctor != null) {
				var enExpr = mkExpr(TypedExprKind.TTypeExpr(resolvedOwner), Ty.TyTypeRef(Ty.TyEnum(resolvedOwner, [])), sp);
				return mkExpr(TypedExprKind.TField(enExpr, fieldName, true), this.unifier.instantiate(ctor.ty, en.typeParams), sp);
			}
		}
		var abs = this.abstractsByName.get(resolvedOwner);
		if (abs != null) {
			var absFld = lookupClassField(abs.implFullName, fieldName, true);
			if (absFld != null) {
				var absExpr = mkExpr(TypedExprKind.TTypeExpr(abs.implFullName), Ty.TyTypeRef(Ty.TyClass(abs.implFullName, [])), sp);
				return mkExpr(TypedExprKind.TField(absExpr, fieldName, true), absFld.ty, sp);
			}
		}
		var stat = lookupClassField(resolvedOwner, fieldName, true);
		if (stat != null) {
			var typeExpr = mkExpr(TypedExprKind.TTypeExpr(resolvedOwner), Ty.TyTypeRef(Ty.TyClass(resolvedOwner, [])), sp);
			return mkExpr(TypedExprKind.TField(typeExpr, fieldName, true), stat.ty, sp);
		}
		var bf = this.builtins.lookupField(resolvedOwner, fieldName, true);
		if (bf != null) {
			var bExpr = mkExpr(TypedExprKind.TTypeExpr(resolvedOwner), Ty.TyTypeRef(Ty.TyClass(resolvedOwner, [])), sp);
			return mkExpr(TypedExprKind.TField(bExpr, fieldName, true), bf.ty, sp);
		}
		return null;
	}

	static function isSafeFieldExpr(e:Expr):Bool {
		var res = false;
		switch (e.kind) {
			case EField(_, _, isSafe):
				res = isSafe;
			case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _), EBool(_),
				ENull, EIdent(_), EThis, ESuper, EIndex(_, _), EArray(_), EMap(_),
				EObject(_), ENew(_, _), ECall(_, _), EBinOp(_, _, _), EUnOp(_, _, _),
				EParent(_), EBlock(_), EIf(_, _, _), ETernary(_, _, _), ESwitch(_, _, _),
				EFor(_, _, _), EWhile(_, _, _), EBreak, EContinue, EReturn(_), ETry(_, _),
				EThrow(_), ELocalVar(_, _, _, _), EFunction(_, _, _, _, _), ECast(_, _),
				ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
				res = false;
		}
		return res;
	}

	function inferField(target:Expr, name:String, isSafe:Bool, sp:Span):TypedExpr {
		var tt = inferExpr(target, null);
		return inferFieldFromTyped(tt, name, isSafe, sp);
	}

	function inferFieldFromTyped(tt:TypedExpr, name:String, isSafe:Bool, sp:Span):TypedExpr {
		var unresolvedPrefix:Null<String> = null;
		switch (tt.kind) {
			case TTypeExpr(prefix):
				unresolvedPrefix = prefix;
			case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _),
				TUnOp(_, _, _), TField(_, _, _), TCall(_, _), TNew(_, _, _),
				TFunction(_), TVar(_, _), TBlock(_), TIf(_, _, _),
				TWhile(_, _, _), TSwitch(_, _, _), TTry(_, _), TReturn(_),
				TBreak, TContinue, TThrow(_), TCast(_, _), TArrayDecl(_),
				TObjectDecl(_), TMeta(_, _), TEnumIndex(_),
				TEnumParameter(_, _, _, _):
		}
		if (unresolvedPrefix != null && isUnresolvedMono(tt.ty)) {
			var joined = unresolvedPrefix + "." + name;
			if (isKnownType(joined)) {
				var namedTy = constructNamedTy(joined, [], name);
				return mkExpr(TypedExprKind.TTypeExpr(joined), Ty.TyTypeRef(namedTy), sp);
			}
			var canon = resolveCanonicalTypePath(joined);
			if (canon != null) {
				var canonTy = constructNamedTy(canon, [], name);
				return mkExpr(TypedExprKind.TTypeExpr(canon), Ty.TyTypeRef(canonTy), sp);
			}
			return mkExpr(TypedExprKind.TTypeExpr(joined), this.scope.allocMono(), sp);
		}
		var isStatic = isTypeExprKind(tt.kind);
		if (unresolvedPrefix != null && isStatic && name.length > 0 && name.charCodeAt(0) >= 65 && name.charCodeAt(0) <= 90) {
			var subCanon = resolveCanonicalTypePath(unresolvedPrefix + "." + name);
			if (subCanon != null && !hasStaticOrEnumMember(tt.ty, name)) {
				var subTy = constructNamedTy(subCanon, [], name);
				return mkExpr(TypedExprKind.TTypeExpr(subCanon), Ty.TyTypeRef(subTy), sp);
			}
		}
		if (!isSafe && !isStatic && name == "code") {
			switch (tt.kind) {
				case TConst(constKind):
					switch (constKind) {
						case TCString(lit):
							if (lit.length == 1) {
								var codeVal = lit.charCodeAt(0);
								if (codeVal != null) {
									return mkExpr(TypedExprKind.TConst(TypedConst.TCInt(codeVal)), Ty.TyInt, sp);
								}
							}
						case TCInt(_), TCFloat(_), TCBool(_), TCNull, TCThis, TCSuper:
					}
				case TLocal(_), TArray(_, _), TBinOp(_, _, _), TUnOp(_, _, _),
					TField(_, _, _), TCall(_, _), TNew(_, _, _), TFunction(_),
					TVar(_, _), TBlock(_), TIf(_, _, _), TWhile(_, _, _),
					TSwitch(_, _, _), TTry(_, _), TReturn(_), TBreak, TContinue,
					TThrow(_), TCast(_, _), TArrayDecl(_), TObjectDecl(_),
					TTypeExpr(_), TMeta(_, _), TEnumIndex(_), TEnumParameter(_, _, _, _):
			}
		}
		var fieldTy = resolveMemberType(tt.ty, name, isStatic);
		if (isSafe && !Unifier.isNullType(fieldTy)) {
			fieldTy = Ty.TyNull(fieldTy);
		}
		if (!isSafe && !StringTools.startsWith(name, "get_") && !StringTools.startsWith(name, "set_")) {
			var gTargetTy = Unifier.unwrapNull(TyUtil.follow(tt.ty));
			switch (gTargetTy) {
				case TyClass(clsName, _):
					var getterFld = lookupClassField(clsName, "get_" + name, isStatic);
					if (getterFld != null) {
						switch (getterFld.kind) {
							case TFKMethod(_):
								var gField = mkExpr(TypedExprKind.TField(tt, "get_" + name, isStatic), Ty.TyFn([], fieldTy), sp);
								return mkExpr(TypedExprKind.TCall(gField, []), fieldTy, sp);
							case TFKVar(_, _):
						}
					} else if (hasBuiltinGetter(clsName, "get_" + name, isStatic)) {
						var bgField = mkExpr(TypedExprKind.TField(tt, "get_" + name, isStatic), Ty.TyFn([], fieldTy), sp);
						return mkExpr(TypedExprKind.TCall(bgField, []), fieldTy, sp);
					}
				case TyInterface(ifaceName, _):
					var getterFld = lookupInterfaceField(ifaceName, "get_" + name, 0);
					if (getterFld != null) {
						switch (getterFld.kind) {
							case TFKMethod(_):
								var gField = mkExpr(TypedExprKind.TField(tt, "get_" + name, false), Ty.TyFn([], fieldTy), sp);
								return mkExpr(TypedExprKind.TCall(gField, []), fieldTy, sp);
							case TFKVar(_, _):
						}
					}
				case TyAbstract(absName, _, _):
					if (!isStatic && absName == "haxe.Int64" && (name == "high" || name == "low")) {
						var i64TypeExpr = mkExpr(TypedExprKind.TTypeExpr("haxe.Int64"), Ty.TyTypeRef(gTargetTy), sp);
						var i64Getter = mkExpr(TypedExprKind.TField(i64TypeExpr, "get_" + name, true), Ty.TyFn([{name: "x", ty: gTargetTy, isOptional: false}], Ty.TyInt), sp);
						return mkExpr(TypedExprKind.TCall(i64Getter, [tt]), Ty.TyInt, sp);
					}
					if (!isStatic) {
						var abs = this.abstractsByName.get(absName);
						if (abs != null) {
							var absGetter = lookupClassField(abs.implFullName, "get_" + name, true);
							if (absGetter != null) {
								switch (absGetter.kind) {
									case TFKMethod(_):
										var instGetter = mkExpr(TypedExprKind.TField(tt, "get_" + name, false), Ty.TyFn([], fieldTy), sp);
										var inlinedGetter = tryInlineCall(instGetter, [], fieldTy, sp);
										if (inlinedGetter != null) {
											return inlinedGetter;
										}
										var absTypeExpr = mkExpr(TypedExprKind.TTypeExpr(abs.implFullName), Ty.TyTypeRef(Ty.TyClass(abs.implFullName, [])), sp);
										var gField = mkExpr(TypedExprKind.TField(absTypeExpr, "get_" + name, true), absGetter.ty, sp);
										return mkExpr(TypedExprKind.TCall(gField, [tt]), fieldTy, sp);
									case TFKVar(_, _):
								}
							}
						}
					}
				case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
					TyEnum(_, _),
					TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
					TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
			}
		}
		return mkExpr(TypedExprKind.TField(tt, name, isStatic), fieldTy, sp);
	}

	function hasStaticOrEnumMember(ty:Ty, name:String):Bool {
		var target = TyUtil.followMono(ty);
		switch (target) {
			case TyTypeRef(inner):
				target = TyUtil.followMono(inner);
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyFn(_, _), TyParam(_), TyMono(_), TyDynamic(_), TyError:
		}
		var res = false;
		switch (target) {
			case TyEnum(enName, _):
				var en = this.enumsByName.get(enName);
				if (en != null && PatternChecker.findEnumCtor(en, name) != null) {
					res = true;
				}
			case TyClass(clsName, _):
				if (lookupClassField(clsName, name, true) != null || this.builtins.lookupField(clsName, name, true) != null) {
					res = true;
				}
			case TyAbstract(absName, _, _):
				if (lookupClassField(absName + "_Impl_", name, true) != null || lookupClassField(absName, name, true) != null) {
					res = true;
				}
			case TyInterface(ifName, _):
				if (lookupClassField(ifName, name, true) != null) {
					res = true;
				}
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
				TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = false;
		}
		return res;
	}

	static function isUnresolvedMono(ty:Ty):Bool {
		var res = false;
		switch (TyUtil.followMono(ty)) {
			case TyMono(_): res = true;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyFn(_, _), TyParam(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = false;
		}
		return res;
	}

	function buildExpectedEnumCtor(enumFull:String, name:String, sp:Span):Null<TypedExpr> {
		var en = this.enumsByName.get(enumFull);
		if (en == null) {
			return null;
		}
		var ctor = PatternChecker.findEnumCtor(en, name);
		if (ctor == null) {
			return null;
		}
		var typeExpr = mkExpr(TypedExprKind.TTypeExpr(enumFull), Ty.TyTypeRef(Ty.TyEnum(enumFull, [])), sp);
		return mkExpr(TypedExprKind.TField(typeExpr, name, true), this.unifier.instantiate(ctor.ty, en.typeParams), sp);
	}

	function maybeResolveEnumCtor(name:String, expected:Null<Ty>, calleeTy:Ty, sp:Span):Null<TypedExpr> {
		if (expected == null || !isUnresolvedMono(calleeTy)) {
			return null;
		}
		return resolveExpectedEnumCtor(name, expected, sp);
	}

	function resolveExpectedEnumCtor(name:String, expected:Ty, sp:Span):Null<TypedExpr> {
		var rawTarget = TyUtil.follow(expected);
		var target = rawTarget;
		switch (rawTarget) {
			case TyNull(inner):
				target = TyUtil.follow(inner);
			case TyVoid, TyBool, TyInt, TyFloat, TyString,
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyFn(_, _), TyParam(_), TyMono(_), TyDynamic(_),
				TyTypeRef(_), TyError:
				target = rawTarget;
		}
		var res:Null<TypedExpr> = null;
		switch (target) {
			case TyEnum(enumFull, _):
				res = buildExpectedEnumCtor(enumFull, name, sp);
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyAbstract(_, _, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
				TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = null;
		}
		return res;
	}

	function lookupClassCtorTy(supName:String, params:Array<Ty>):Null<Ty> {
		var cls = this.classesByName.get(supName);
		if (cls != null && cls.ctor != null) {
			return instantiateMemberTy(supName, params, cls.ctor.ty);
		}
		var bf = this.builtins.lookupField(supName, "new", false);
		if (bf != null) {
			return instantiateBuiltinMemberTy(supName, params, bf.ty);
		}
		return null;
	}

	function lookupSuperCtorTy(supTy:Ty):Null<Ty> {
		var res:Null<Ty> = null;
		switch (supTy) {
			case TyClass(supName, params):
				res = lookupClassCtorTy(supName, params);
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyInterface(_, _), TyEnum(_, _), TyAbstract(_, _, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
				TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = null;
		}
		return res;
	}

	static function isTypeExprKind(kind:TypedExprKind):Bool {
		var res = false;
		switch (kind) {
			case TTypeExpr(_): res = true;
			case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _),
				TUnOp(_, _, _), TField(_, _, _), TCall(_, _), TNew(_, _, _),
				TFunction(_), TVar(_, _), TBlock(_), TIf(_, _, _),
				TWhile(_, _, _), TSwitch(_, _, _), TTry(_, _), TReturn(_),
				TBreak, TContinue, TThrow(_), TCast(_, _), TArrayDecl(_),
				TObjectDecl(_), TMeta(_, _), TEnumIndex(_),
				TEnumParameter(_, _, _, _): res = false;
		}
		return res;
	}

	function collectFreeTypeParamsArr(ps:Array<Ty>, map:HashMap<Int, Ty>):Int {
		var c = 0;
		var i = 0;
		while (i < ps.length) {
			c = c + collectFreeTypeParams(ps[i], map);
			i = i + 1;
		}
		return c;
	}

	function collectFreeTypeParamsAnon(fields:Array<AnonField>, map:HashMap<Int, Ty>):Int {
		var c = 0;
		var i = 0;
		while (i < fields.length) {
			c = c + collectFreeTypeParams(fields[i].ty, map);
			i = i + 1;
		}
		return c;
	}

	function collectFreeTypeParamsFn(args:Array<FnArg>, ret:Ty, map:HashMap<Int, Ty>):Int {
		var c = 0;
		var i = 0;
		while (i < args.length) {
			c = c + collectFreeTypeParams(args[i].ty, map);
			i = i + 1;
		}
		return c + collectFreeTypeParams(ret, map);
	}

	function collectFreeTypeParam(info:TypeParamInfo, map:HashMap<Int, Ty>):Int {
		if (!this.scope.hasActiveTypeParamId(info.ownerId) && !map.exists(info.ownerId)) {
			map.set(info.ownerId, this.scope.allocMono());
			return 1;
		}
		return 0;
	}

	function collectFreeTypeParams(ty:Ty, map:HashMap<Int, Ty>):Int {
		var count = 0;
		switch (TyUtil.followMono(ty)) {
			case TyParam(info):
				count = collectFreeTypeParam(info, map);
			case TyNull(inner):
				count = collectFreeTypeParams(inner, map);
			case TyClass(_, ps):
				count = collectFreeTypeParamsArr(ps, map);
			case TyInterface(_, ps):
				count = collectFreeTypeParamsArr(ps, map);
			case TyEnum(_, ps):
				count = collectFreeTypeParamsArr(ps, map);
			case TyAbstract(_, ps, u):
				count = collectFreeTypeParamsArr(ps, map) + collectFreeTypeParams(u, map);
			case TyTypedef(_, ps, _):
				count = collectFreeTypeParamsArr(ps, map);
			case TyAnon(fields):
				count = collectFreeTypeParamsAnon(fields, map);
			case TyFn(args, ret):
				count = collectFreeTypeParamsFn(args, ret, map);
			case TyDynamic(inner):
				count = inner != null ? collectFreeTypeParams(inner, map) : 0;
			case TyTypeRef(inner):
				count = collectFreeTypeParams(inner, map);
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyMono(_), TyError:
				count = 0;
		}
		return count;
	}

	function unwrapResultOkType(ty:Ty):Ty {
		var resolved = TyUtil.follow(ty);
		var res = this.scope.allocMono();
		switch (resolved) {
			case TyEnum(path, params):
				res = ((path == "std.Result" || path == "Result") && params.length >= 1) ? params[0] : this.scope.allocMono();
			case TyAbstract(path, params, underlying):
				res = ((path == "std.Result" || path == "Result") && params.length >= 1) ? params[0] : unwrapResultOkType(underlying);
			case TyTypedef(path, params, target):
				res = ((path == "std.Result" || path == "Result") && params.length >= 1) ? params[0] : unwrapResultOkType(target);
			case TyClass(path, params):
				res = ((path == "std.Result" || path == "Result") && params.length >= 1) ? params[0] : this.scope.allocMono();
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyInterface(_, _), TyAnon(_), TyFn(_, _),
				TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = this.scope.allocMono();
		}
		return res;
	}

	function instantiateCallSig(calleeTy:Ty, fArgs:Array<FnArg>, fRet:Ty, argExpected:Array<FnArg>):Ty {
		var instMap = new HashMap<Int, Ty>();
		var instCount = collectFreeTypeParams(calleeTy, instMap);
		if (instCount > 0) {
			var ai = 0;
			while (ai < fArgs.length) {
				var a = fArgs[ai];
				argExpected.push({
					name: a.name,
					ty: Unifier.substitute(a.ty, instMap),
					isOptional: a.isOptional
				});
				ai = ai + 1;
			}
			return Unifier.substitute(fRet, instMap);
		}
		var ai = 0;
		while (ai < fArgs.length) {
			argExpected.push(fArgs[ai]);
			ai = ai + 1;
		}
		return fRet;
	}

	function hasUsingImport(shortName:String, fullName:String):Bool {
		var imps = this.scope.currentImports;
		if (imps == null) return false;
		var i = 0;
		while (i < imps.usings.length) {
			var u = imps.usings[i];
			if (u == shortName || u == fullName) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	function unwrapResultErrType(ty:Ty):Null<Ty> {
		var resolved = TyUtil.follow(ty);
		var res:Null<Ty> = null;
		switch (resolved) {
			case TyEnum(path, params):
				res = ((path == "std.Result" || path == "Result") && params.length >= 2) ? params[1] : null;
			case TyAbstract(path, params, underlying):
				res = ((path == "std.Result" || path == "Result") && params.length >= 2) ? params[1] : unwrapResultErrType(underlying);
			case TyTypedef(path, params, target):
				res = ((path == "std.Result" || path == "Result") && params.length >= 2) ? params[1] : unwrapResultErrType(target);
			case TyClass(path, params):
				res = ((path == "std.Result" || path == "Result") && params.length >= 2) ? params[1] : null;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyInterface(_, _), TyAnon(_), TyFn(_, _),
				TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = null;
		}
		return res;
	}

	function buildResultTryExpr(exprAst:Expr, mapErrAst:Null<Expr>, expected:Null<Ty>, sp:Span):TypedExpr {
		var okTy = this.scope.allocMono();
		var errTy = this.scope.allocMono();
		var resultTy = Ty.TyEnum("std.Result", [okTy, errTy]);
		var tExpr = inferExpr(exprAst, resultTy);
		this.unifyOrReportMismatch(resultTy, tExpr.ty, tExpr.span, "ResultTools.propagate");
		var curRet = this.scope.currentReturnTy();
		if (mapErrAst == null && curRet != null) {
			var curErrTy = unwrapResultErrType(curRet);
			if (curErrTy != null) {
				this.unifyOrReportMismatch(curErrTy, errTy, sp, "ResultTools.propagate error type");
			}
		}
		var resolvedOk = TyUtil.followMono(okTy);
		var resolvedErr = TyUtil.followMono(errTy);

		var id = this.nextResultTempId;
		this.nextResultTempId = id + 1;
		var resLocal = tExpr;
		var resBind:Null<TypedExpr> = null;
		switch (tExpr.kind) {
			case TLocal(_):
			case _:
				var resTy = TyUtil.followMono(resultTy);
				var resVar = this.scope.allocVar("__boring_res_" + id, resTy, false, FloatRole.FRNone, tExpr.span);
				resBind = mkExpr(TypedExprKind.TVar(resVar, tExpr), resTy, tExpr.span);
				resLocal = mkExpr(TypedExprKind.TLocal(resVar), resTy, tExpr.span);
		}
		var okVar = this.scope.allocVar("__boring_ok_" + id, resolvedOk, false, FloatRole.FRNone, sp);
		var errVar = this.scope.allocVar("__boring_err_" + id, resolvedErr, false, FloatRole.FRNone, sp);

		var okExtract = mkExpr(TypedExprKind.TEnumParameter(resLocal, "std.Result", "Ok", 0), resolvedOk, sp);
		var okBind = mkExpr(TypedExprKind.TVar(okVar, okExtract), resolvedOk, sp);
		var okLocal = mkExpr(TypedExprKind.TLocal(okVar), resolvedOk, sp);
		var okCase:TypedSwitchCase = {
			values: [mkExpr(TypedExprKind.TEnumIndex(mkExpr(TypedExprKind.TConst(TypedConst.TCInt(0)), Ty.TyInt, sp)), resultTy, sp)],
			body: mkExpr(TypedExprKind.TBlock([okBind, okLocal]), resolvedOk, sp),
			span: sp
		};

		var errExtract = mkExpr(TypedExprKind.TEnumParameter(resLocal, "std.Result", "Err", 0), resolvedErr, sp);
		var errBind = mkExpr(TypedExprKind.TVar(errVar, errExtract), resolvedErr, sp);
		var errLocal = mkExpr(TypedExprKind.TLocal(errVar), resolvedErr, sp);
		var errOutTy:Ty = resolvedErr;
		var errPayload:TypedExpr = errLocal;
		if (mapErrAst != null) {
			var mappedErrTy = this.scope.allocMono();
			if (curRet != null) {
				var curErrMapTy = unwrapResultErrType(curRet);
				if (curErrMapTy != null) {
					this.unifyOrReportMismatch(curErrMapTy, mappedErrTy, sp, "ResultTools.propagateWith error type");
				}
			}
			var mapFnTy = Ty.TyFn([{name: "e", ty: resolvedErr, isOptional: false}], mappedErrTy);
			var tMapErr = inferExpr(mapErrAst, mapFnTy);
			this.unifyOrReportMismatch(mapFnTy, tMapErr.ty, tMapErr.span, "ResultTools.propagateWith mapper");
			errOutTy = TyUtil.followMono(mappedErrTy);
			errPayload = mkExpr(TypedExprKind.TCall(tMapErr, [errLocal]), errOutTy, sp);
		}
		var retOkTy = curRet != null ? unwrapResultOkType(curRet) : resolvedOk;
		var retResultTy = Ty.TyEnum("std.Result", [retOkTy, errOutTy]);
		var errCtorTy = Ty.TyFn([{name: "error", ty: errOutTy, isOptional: false}], retResultTy);
		var errCtorRef = mkExpr(TypedExprKind.TField(mkExpr(TypedExprKind.TTypeExpr("std.Result"), Ty.TyTypeRef(retResultTy), sp), "Err", true), errCtorTy, sp);
		var errCall = mkExpr(TypedExprKind.TCall(errCtorRef, [errPayload]), retResultTy, sp);
		var errRet = mkExpr(TypedExprKind.TReturn(errCall), Ty.TyVoid, sp);
		var errCase:TypedSwitchCase = {
			values: [mkExpr(TypedExprKind.TEnumIndex(mkExpr(TypedExprKind.TConst(TypedConst.TCInt(1)), Ty.TyInt, sp)), resultTy, sp)],
			body: mkExpr(TypedExprKind.TBlock([errBind, errRet]), Ty.TyVoid, sp),
			span: sp
		};

		if (expected != null && !isVoidTy(expected)) {
			this.unifyOrReportMismatch(expected, okTy, sp, "ResultTools.propagate result");
		}
		var switchSubj = mkExpr(TypedExprKind.TEnumIndex(resLocal), Ty.TyInt, tExpr.span);
		var switchExpr = mkExpr(TypedExprKind.TSwitch(switchSubj, [okCase, errCase], null), TyUtil.followMono(okTy), sp);
		return resBind != null ? mkExpr(TypedExprKind.TBlock([resBind, switchExpr]), TyUtil.followMono(okTy), sp) : switchExpr;
	}

	function parseRecordCopyOverrides(overrideAsts:Array<Expr>):HashMap<String, Expr> {
		var map = new HashMap<String, Expr>();
		var i = 0;
		while (i < overrideAsts.length) {
			var arg = overrideAsts[i];
			switch (arg.kind) {
				case EBinOp(op, left, right):
					switch (op) {
						case BOAssign:
							switch (left.kind) {
								case EIdent(name):
									map.set(name, right);
								case EInt(_, _), EFloat(_), EString(_), EInterpString(_), EBool(_),
									ENull, ERegex(_, _), EThis, ESuper, EField(_, _, _), EIndex(_, _),
									EArray(_), EMap(_), EObject(_), ENew(_, _), ECall(_, _),
									EBinOp(_, _, _), EUnOp(_, _, _), EParent(_), EBlock(_),
									EIf(_, _, _), ETernary(_, _, _), ESwitch(_, _, _), EFor(_, _, _),
									EWhile(_, _, _), EBreak, EContinue, EReturn(_), ETry(_, _),
									EThrow(_), ELocalVar(_, _, _, _), EFunction(_, _, _, _, _),
									ECast(_, _), ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
							}
						case BOAdd, BOSub, BOMul, BODiv, BOMod, BOAnd, BOOr, BOEq, BONe,
							BOLt, BOLe, BOGt, BOGe, BOBitAnd, BOBitOr, BOBitXor, BOShl,
							BOShr, BOUShr, BONullCoalesce, BOInterval, BOIn, BOAssignOp(_):
					}
				case EInt(_, _), EFloat(_), EString(_), EInterpString(_), EBool(_),
					ENull, ERegex(_, _), EIdent(_), EThis, ESuper, EField(_, _, _),
					EIndex(_, _), EArray(_), EMap(_), EObject(_), ENew(_, _), ECall(_, _),
					EUnOp(_, _, _), EParent(_), EBlock(_), EIf(_, _, _), ETernary(_, _, _),
					ESwitch(_, _, _), EFor(_, _, _), EWhile(_, _, _), EBreak, EContinue,
					EReturn(_), ETry(_, _), EThrow(_), ELocalVar(_, _, _, _),
					EFunction(_, _, _, _, _), ECast(_, _), ETypeCheck(_, _),
					EUntyped(_), EMeta(_, _):
			}
			i = i + 1;
		}
		return map;
	}

	function buildRecordCopyExpr(receiverAst:Expr, overrideAsts:Array<Expr>, expected:Null<Ty>, sp:Span):TypedExpr {
		var tReceiver = inferExpr(receiverAst, null);
		var overrides = parseRecordCopyOverrides(overrideAsts);
		var followed = TyUtil.follow(tReceiver.ty);
		var isNullable = false;
		var targetTy = followed;
		switch (followed) {
			case TyNull(inner):
				isNullable = true;
				targetTy = TyUtil.follow(inner);
			case TyVoid, TyBool, TyInt, TyFloat, TyString,
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _), TyAbstract(_, _, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_), TyMono(_),
				TyDynamic(_), TyTypeRef(_), TyError:
		}
		var recvForFields = tReceiver;
		var recvVar:Null<TypedVar> = null;
		var recvBind:Null<TypedExpr> = null;
		var needsHoist = isNullable;
		if (!needsHoist) {
			switch (tReceiver.kind) {
				case TLocal(_):
				case _:
					needsHoist = true;
			}
		}
		if (needsHoist) {
			var id = this.nextResultTempId;
			this.nextResultTempId = id + 1;
			var allocated = this.scope.allocVar("__boring_copy_" + id, followed, false, FloatRole.FRNone, tReceiver.span);
			recvVar = allocated;
			recvBind = mkExpr(TypedExprKind.TVar(allocated, tReceiver), followed, tReceiver.span);
			recvForFields = mkExpr(TypedExprKind.TLocal(allocated), targetTy, tReceiver.span);
		}
		var res:Null<TypedExpr> = null;
		switch (targetTy) {
			case TyAnon(fields):
				var objFields:Array<TypedObjectField> = [];
				var outTyFields:Array<AnonField> = [];
				var fi = 0;
				while (fi < fields.length) {
					var f = fields[fi];
					var ov = overrides.get(f.name);
					var valExpr = if (ov != null) {
						inferExpr(ov, f.ty);
					} else {
						mkExpr(TypedExprKind.TField(recvForFields, f.name, false), f.ty, receiverAst.span);
					};
					objFields.push({name: f.name, expr: valExpr, span: valExpr.span});
					outTyFields.push({name: f.name, ty: f.ty, isOptional: f.isOptional, isFinal: f.isFinal});
					fi = fi + 1;
				}
				var resTy = Ty.TyAnon(outTyFields);
				if (expected != null && !isNullable) {
					this.unifyOrReportMismatch(expected, resTy, sp, "RecordCopy.copy");
				}
				res = mkExpr(TypedExprKind.TObjectDecl(objFields), resTy, sp);
			case TyClass(fullName, typeParams):
				var cls = this.classesByName.get(fullName);
				if (cls != null && cls.reprRole == ReprRole.RRDataClass && cls.ctor != null) {
					var ctorArgs = extractFnArgs(cls.ctor.ty);
					var newArgs:Array<TypedExpr> = [];
					var ai = 0;
					while (ai < ctorArgs.length) {
						var ca = ctorArgs[ai];
						var ov = overrides.get(ca.name);
						var argExpr = if (ov != null) {
							inferExpr(ov, ca.ty);
						} else {
							mkExpr(TypedExprKind.TField(recvForFields, ca.name, false), ca.ty, receiverAst.span);
						};
						newArgs.push(argExpr);
						ai = ai + 1;
					}
					if (expected != null && !isNullable) {
						this.unifyOrReportMismatch(expected, targetTy, sp, "RecordCopy.copy");
					}
					res = mkExpr(TypedExprKind.TNew(fullName, typeParams, newArgs), targetTy, sp);
				}
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyInterface(_, _), TyEnum(_, _), TyAbstract(_, _, _),
				TyTypedef(_, _, _), TyFn(_, _), TyParam(_), TyMono(_),
				TyDynamic(_), TyTypeRef(_), TyError:
				res = null;
		}
		if (res != null) {
			if (isNullable && recvVar != null && recvBind != null) {
				var checkLocal = mkExpr(TypedExprKind.TLocal(recvVar), followed, sp);
				var nullConst = mkExpr(TypedExprKind.TConst(TypedConst.TCNull), followed, sp);
				var notNullCond = mkExpr(TypedExprKind.TBinOp(BinOp.BONe, checkLocal, nullConst), Ty.TyBool, sp);
				var copyIf = mkExpr(TypedExprKind.TIf(notNullCond, res, nullConst), followed, sp);
				if (expected != null) {
					this.unifyOrReportMismatch(expected, followed, sp, "RecordCopy.copy");
				}
				return mkExpr(TypedExprKind.TBlock([recvBind, copyIf]), followed, sp);
			}
			if (recvBind != null) {
				return mkExpr(TypedExprKind.TBlock([recvBind, res]), res.ty, sp);
			}
			return res;
		}
		return tReceiver;
	}

	function extractFnArgs(ty:Ty):Array<FnArg> {
		var res:Array<FnArg> = [];
		switch (TyUtil.follow(ty)) {
			case TyFn(args, _):
				res = args;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = [];
		}
		return res;
	}

	function buildClassRecordShape(cls:TypedClassDecl):Null<RecordShape> {
		if (cls.ctor == null) return null;
		var ctorArgs = extractFnArgs(cls.ctor.ty);
		if (ctorArgs.length == 0) return null;
		var entries:Array<RecordFieldEntry> = [];
		var ai = 0;
		while (ai < ctorArgs.length) {
			var argName = ctorArgs[ai].name;
			var fi = 0;
			while (fi < cls.fields.length) {
				var f = cls.fields[fi];
				if (f.name == argName) {
					entries.push({name: f.name, ty: f.ty, order: f.declOrder});
					break;
				}
				fi = fi + 1;
			}
			ai = ai + 1;
		}
		if (entries.length == 0) return null;
		var i = 0;
		while (i < entries.length) {
			var j = i + 1;
			while (j < entries.length) {
				if (entries[i].order > entries[j].order) {
					var tmp = entries[i];
					entries[i] = entries[j];
					entries[j] = tmp;
				}
				j = j + 1;
			}
			i = i + 1;
		}
		var names:Array<String> = [];
		var fieldTypes:Array<Ty> = [];
		var k = 0;
		while (k < entries.length) {
			names.push(entries[k].name);
			fieldTypes.push(entries[k].ty);
			k = k + 1;
		}
		return {names: names, fieldTypes: fieldTypes, isClass: true, name: cls.name};
	}

	function extractRecordShape(ty:Ty):Null<RecordShape> {
		var res:Null<RecordShape> = null;
		switch (TyUtil.follow(ty)) {
			case TyAnon(fields):
				var names:Array<String> = [];
				var fieldTypes:Array<Ty> = [];
				var i = 0;
				while (i < fields.length) {
					names.push(fields[i].name);
					fieldTypes.push(fields[i].ty);
					i = i + 1;
				}
				res = {names: names, fieldTypes: fieldTypes, isClass: false, name: ""};
			case TyClass(fullName, _):
				var cls = this.classesByName.get(fullName);
				if (cls != null && cls.reprRole == ReprRole.RRDataClass) {
					res = buildClassRecordShape(cls);
				}
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyInterface(_, _), TyEnum(_, _), TyAbstract(_, _, _),
				TyTypedef(_, _, _), TyFn(_, _), TyParam(_), TyMono(_),
				TyDynamic(_), TyTypeRef(_), TyError:
				res = null;
		}
		return res;
	}

	function buildRecordEqExpr(aAst:Expr, bAst:Expr, expected:Null<Ty>, sp:Span):TypedExpr {
		var tA = inferExpr(aAst, null);
		var tB = inferExpr(bAst, tA.ty);
		var shape = extractRecordShape(tA.ty);
		if (expected != null) {
			this.unifyOrReportMismatch(expected, Ty.TyBool, sp, "RecordEq.eq");
		}
		if (shape == null || shape.names.length == 0) {
			return mkExpr(TypedExprKind.TConst(TypedConst.TCBool(true)), Ty.TyBool, sp);
		}
		var out:Null<TypedExpr> = null;
		var i = 0;
		while (i < shape.names.length) {
			var fName = shape.names[i];
			var fTy = shape.fieldTypes[i];
			var readA = mkExpr(TypedExprKind.TField(tA, fName, false), fTy, aAst.span);
			var readB = mkExpr(TypedExprKind.TField(tB, fName, false), fTy, bAst.span);
			var cmp = mkExpr(TypedExprKind.TBinOp(BinOp.BOEq, readA, readB), Ty.TyBool, sp);
			out = out == null ? cmp : mkExpr(TypedExprKind.TBinOp(BinOp.BOAnd, out, cmp), Ty.TyBool, sp);
			i = i + 1;
		}
		return out != null ? out : mkExpr(TypedExprKind.TConst(TypedConst.TCBool(true)), Ty.TyBool, sp);
	}

	function shouldCallToStringOnField(ty:Ty):Bool {
		var inner = Unifier.unwrapNull(TyUtil.follow(ty));
		var res = false;
		switch (TyUtil.follow(inner)) {
			case TyClass(fullName, _):
				var cls = this.classesByName.get(fullName);
				if (cls != null && cls.reprRole == ReprRole.RRDataClass) {
					res = true;
				}
			case TyInterface(fullName, _):
				var iface = this.classesByName.get(fullName);
				if (iface != null) {
					var fi = 0;
					while (fi < iface.fields.length) {
						var f = iface.fields[fi];
						if (f.name == "toString") {
							switch (TyUtil.follow(f.ty)) {
								case TyFn(fArgs, fRet):
									if (fArgs.length == 0 && isStringTy(fRet)) {
										res = true;
									}
								case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
									TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
									TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
									TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
							}
						}
						fi = fi + 1;
					}
				}
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyEnum(_, _), TyAbstract(_, _, _), TyTypedef(_, _, _),
				TyAnon(_), TyFn(_, _), TyParam(_), TyMono(_),
				TyDynamic(_), TyTypeRef(_), TyError:
				res = false;
		}
		return res;
	}

	function shouldCallStdStringOnField(ty:Ty):Bool {
		var inner = Unifier.unwrapNull(TyUtil.follow(ty));
		var res = false;
		switch (TyUtil.follow(inner)) {
			case TyClass(fullName, _):
				res = fullName != "String";
			case TyBool:
				res = true;
			case TyEnum(_, _):
				res = true;
			case TyAbstract(fullName, _, _):
				res = fullName == "std.ReadOnlyArray";
			case TyAnon(_):
				res = true;
			case TyVoid, TyInt, TyFloat, TyString, TyNull(_),
				TyInterface(_, _), TyTypedef(_, _, _),
				TyFn(_, _), TyParam(_), TyMono(_),
				TyDynamic(_), TyTypeRef(_), TyError:
				res = false;
		}
		return res;
	}

	function buildRecordStrExpr(target:TypedExpr, shape:RecordShape, sp:Span):TypedExpr {
		var openStr = shape.isClass ? shape.name + "(" : "{ ";
		var closeStr = shape.isClass ? ")" : " }";
		var out:TypedExpr = mkExpr(TypedExprKind.TConst(TypedConst.TCString(openStr)), Ty.TyString, sp);
		var i = 0;
		while (i < shape.names.length) {
			if (i > 0) {
				out = mkExpr(TypedExprKind.TBinOp(BinOp.BOAdd, out, mkExpr(TypedExprKind.TConst(TypedConst.TCString(", ")), Ty.TyString, sp)), Ty.TyString, sp);
			}
			var fName = shape.names[i];
			var fTy = shape.fieldTypes[i];
			out = mkExpr(TypedExprKind.TBinOp(BinOp.BOAdd, out, mkExpr(TypedExprKind.TConst(TypedConst.TCString(fName + "=")), Ty.TyString, sp)), Ty.TyString, sp);
			var read = mkExpr(TypedExprKind.TField(target, fName, false), fTy, sp);
			var formatted:TypedExpr = read;
			var isNullable = Unifier.isNullType(fTy);
			if (shouldCallToStringOnField(fTy)) {
				var callExpr = mkExpr(TypedExprKind.TCall(mkExpr(TypedExprKind.TField(read, "toString", false), Ty.TyFn([], Ty.TyString), sp), []), Ty.TyString, sp);
				formatted = if (isNullable) {
					var isNull = mkExpr(TypedExprKind.TBinOp(BinOp.BOEq, read, mkExpr(TypedExprKind.TConst(TypedConst.TCNull), fTy, sp)), Ty.TyBool, sp);
					mkExpr(TypedExprKind.TIf(isNull, mkExpr(TypedExprKind.TConst(TypedConst.TCString("null")), Ty.TyString, sp), callExpr), Ty.TyString, sp);
				} else {
					callExpr;
				};
			} else if (shouldCallStdStringOnField(fTy)) {
				var stdRef = mkExpr(TypedExprKind.TTypeExpr("Std"), Ty.TyTypeRef(Ty.TyClass("Std", [])), sp);
				var stdStrFn = mkExpr(TypedExprKind.TField(stdRef, "string", true), Ty.TyFn([{name: "s", ty: fTy, isOptional: false}], Ty.TyString), sp);
				var stdCall = mkExpr(TypedExprKind.TCall(stdStrFn, [read]), Ty.TyString, sp);
				formatted = if (isNullable) {
					var isNull = mkExpr(TypedExprKind.TBinOp(BinOp.BOEq, read, mkExpr(TypedExprKind.TConst(TypedConst.TCNull), fTy, sp)), Ty.TyBool, sp);
					mkExpr(TypedExprKind.TIf(isNull, mkExpr(TypedExprKind.TConst(TypedConst.TCString("null")), Ty.TyString, sp), stdCall), Ty.TyString, sp);
				} else {
					stdCall;
				};
			}
			out = mkExpr(TypedExprKind.TBinOp(BinOp.BOAdd, out, formatted), Ty.TyString, sp);
			i = i + 1;
		}
		return mkExpr(TypedExprKind.TBinOp(BinOp.BOAdd, out, mkExpr(TypedExprKind.TConst(TypedConst.TCString(closeStr)), Ty.TyString, sp)), Ty.TyString, sp);
	}

	function populateSynthToStrings():Void {
		var i = 0;
		while (i < this.pendingSynthToStrings.length) {
			var entry = this.pendingSynthToStrings[i];
			var shape = buildClassRecordShape(entry.cls);
			if (shape != null) {
				var thisExpr = mkExpr(TypedExprKind.TConst(TypedConst.TCThis), Ty.TyClass(entry.cls.fullName, []), entry.span);
				var printed = buildRecordStrExpr(thisExpr, shape, entry.span);
				entry.func.body = mkExpr(TypedExprKind.TReturn(printed), Ty.TyString, entry.span);
			}
			i = i + 1;
		}
	}

	function inferCall(callee:Expr, args:Array<Expr>, expected:Null<Ty>, sp:Span):TypedExpr {
		var calleePath = extractBuildCallName(callee);
		if (args.length == 1 && (calleePath == "std.Result.ResultTools.propagate" || calleePath == "ResultTools.propagate" || calleePath == "std.Result.ResultTools.try_" || calleePath == "ResultTools.try_")) {
			return buildResultTryExpr(args[0], null, expected, sp);
		}
		if (args.length == 2 && (calleePath == "std.Result.ResultTools.propagateWith" || calleePath == "ResultTools.propagateWith" || calleePath == "std.Result.ResultTools.tryMap" || calleePath == "ResultTools.tryMap")) {
			return buildResultTryExpr(args[0], args[1], expected, sp);
		}
		if (args.length >= 1 && (calleePath == "std.RecordCopy.copy" || calleePath == "RecordCopy.copy")) {
			var overrides:Array<Expr> = [];
			var oi = 1;
			while (oi < args.length) {
				overrides.push(args[oi]);
				oi = oi + 1;
			}
			return buildRecordCopyExpr(args[0], overrides, expected, sp);
		}
		if (args.length == 2 && (calleePath == "std.RecordEq.eq" || calleePath == "RecordEq.eq")) {
			return buildRecordEqExpr(args[0], args[1], expected, sp);
		}
		if (args.length == 1 && (calleePath == "std.RecordStr.str" || calleePath == "RecordStr.str")) {
			var tTarget = inferExpr(args[0], null);
			var shape = extractRecordShape(tTarget.ty);
			if (expected != null) {
				this.unifyOrReportMismatch(expected, Ty.TyString, sp, "RecordStr.str");
			}
			if (shape != null) {
				return buildRecordStrExpr(tTarget, shape, sp);
			}
			return mkExpr(TypedExprKind.TConst(TypedConst.TCString("")), Ty.TyString, sp);
		}
		var preTypedCallee:Null<TypedExpr> = null;
		switch (callee.kind) {
			case EField(target, memberName, isSafe):
				if (!isSafe) {
					if ((memberName == "propagate" || memberName == "try_") && args.length == 0 && hasUsingImport("ResultTools", "std.Result.ResultTools")) {
						return buildResultTryExpr(target, null, expected, sp);
					}
					if ((memberName == "propagateWith" || memberName == "tryMap") && args.length == 1 && hasUsingImport("ResultTools", "std.Result.ResultTools")) {
						return buildResultTryExpr(target, args[0], expected, sp);
					}
					if (memberName == "copy" && hasUsingImport("RecordCopy", "std.RecordCopy")) {
						return buildRecordCopyExpr(target, args, expected, sp);
					}
					if (memberName == "eq" && args.length == 1 && hasUsingImport("RecordEq", "std.RecordEq")) {
						return buildRecordEqExpr(target, args[0], expected, sp);
					}
					if (memberName == "str" && args.length == 0 && hasUsingImport("RecordStr", "std.RecordStr")) {
						var tTarget = inferExpr(target, null);
						var shape = extractRecordShape(tTarget.ty);
						if (expected != null) {
							this.unifyOrReportMismatch(expected, Ty.TyString, sp, "RecordStr.str");
						}
						if (shape != null) {
							return buildRecordStrExpr(tTarget, shape, sp);
						}
					}
					var tRecv = inferExpr(target, null);
					if (!isTypeExprKind(tRecv.kind) && !hasDirectInstanceMember(tRecv.ty, memberName)) {
						var extInfo = lookupAbstractImplMethodInfo(tRecv.ty, memberName);
						if (extInfo == null) {
							var usingInfo = lookupUsingExtensionInfo(tRecv.ty, memberName);
							if (usingInfo != null && usingInfo.owner != "std.Functional") {
								extInfo = usingInfo;
							}
						}
						if (extInfo != null && this.inlineMethods.exists(extInfo.owner + "::" + extInfo.name)) {
							if (args.length == 0 && isIdentityAbstractImplMethod(extInfo.owner, extInfo.name)) {
								var idRet = isVoidTy(extInfo.ty) ? tRecv.ty : switch (TyUtil.followMono(extInfo.ty)) {
									case TyFn(_, r): TyUtil.followMono(r);
									case _: tRecv.ty;
								};
								if (expected != null && !isVoidTy(expected)) {
									this.unifyOrReportMismatch(expected, idRet, sp, "call result");
								}
								return mkExpr(tRecv.kind, idRet, sp);
							}
							extInfo = null;
						}
						if (extInfo != null) {
							var extArgExpected:Array<FnArg> = [];
							var extRetTy:Ty = this.scope.allocMono();
							var extCalleeTy = TyUtil.follow(Unifier.unwrapNull(TyUtil.follow(extInfo.ty)));
							switch (extCalleeTy) {
								case TyFn(efArgs, efRet):
									extRetTy = instantiateCallSig(extCalleeTy, efArgs, efRet, extArgExpected);
								case TyDynamic(_):
									extRetTy = Ty.TyDynamic(null);
								case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
									TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
									TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
									TyParam(_), TyMono(_), TyTypeRef(_), TyError:
							}
							var extTypedArgs:Array<TypedExpr> = [tRecv];
							var ei = 0;
							while (ei < args.length) {
								var eExpA:Null<Ty> = (ei < extArgExpected.length) ? extArgExpected[ei].ty : null;
								var eta = inferExpr(args[ei], eExpA);
								if (eExpA != null) {
									this.unifyOrReportResultMismatch(eExpA, eta.ty, eta.span, "call argument");
								}
								extTypedArgs.push(eta);
								ei = ei + 1;
							}
							var extIsVoid = isVoidTy(extRetTy);
							if (expected != null && !extIsVoid && !isVoidTy(expected)) {
								this.unifyOrReportMismatch(expected, extRetTy, sp, "call result");
							}
							var extFinalRet = extIsVoid ? Ty.TyVoid : TyUtil.followMono(extRetTy);
							var extFullArgs:Array<FnArg> = [{name: "this", ty: tRecv.ty, isOptional: false}];
							var ai2 = 0;
							while (ai2 < extArgExpected.length) {
								extFullArgs.push(extArgExpected[ai2]);
								ai2 = ai2 + 1;
							}
							var extOwnerExpr = mkExpr(TypedExprKind.TTypeExpr(extInfo.owner), Ty.TyTypeRef(Ty.TyClass(extInfo.owner, [])), callee.span);
							var extFieldExpr = mkExpr(TypedExprKind.TField(extOwnerExpr, extInfo.name, true), Ty.TyFn(extFullArgs, extFinalRet), callee.span);
							return mkExpr(TypedExprKind.TCall(extFieldExpr, extTypedArgs), extFinalRet, sp);
						}
					}
					preTypedCallee = inferFieldFromTyped(tRecv, memberName, false, callee.span);
				}
			case EInt(_, _), EFloat(_), EString(_), EInterpString(_), EBool(_),
				ENull, ERegex(_, _), EIdent(_), EThis, ESuper, EIndex(_, _),
				EArray(_), EMap(_), EObject(_), ENew(_, _), ECall(_, _),
				EBinOp(_, _, _), EUnOp(_, _, _), EParent(_), EBlock(_),
				EIf(_, _, _), ETernary(_, _, _), ESwitch(_, _, _), EFor(_, _, _),
				EWhile(_, _, _), EBreak, EContinue, EReturn(_), ETry(_, _),
				EThrow(_), ELocalVar(_, _, _, _), EFunction(_, _, _, _, _),
				ECast(_, _), ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
		}
		var calleeExpected:Null<Ty> = switch (callee.kind) {
			case EIdent(_): expected;
			case _: null;
		};
		var tCallee = preTypedCallee != null ? preTypedCallee : inferExpr(callee, calleeExpected);
		var resolvedEnumCallee:Null<TypedExpr> = null;
		switch (tCallee.kind) {
			case TTypeExpr(name):
				resolvedEnumCallee = maybeResolveEnumCtor(name, expected, tCallee.ty, sp);
			case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _),
				TUnOp(_, _, _), TField(_, _, _), TCall(_, _), TNew(_, _, _),
				TFunction(_), TVar(_, _), TBlock(_), TIf(_, _, _),
				TWhile(_, _, _), TSwitch(_, _, _), TTry(_, _), TReturn(_),
				TBreak, TContinue, TThrow(_), TCast(_, _), TArrayDecl(_),
				TObjectDecl(_), TMeta(_, _), TEnumIndex(_),
				TEnumParameter(_, _, _, _):
				resolvedEnumCallee = null;
		}
		if (resolvedEnumCallee != null) {
			tCallee = resolvedEnumCallee;
		}
		var argExpected:Array<FnArg> = [];
		var defaultRetTy:Ty = this.scope.allocMono();
		var retTy:Ty = defaultRetTy;
		var isSuperCall = false;
		switch (tCallee.kind) {
			case TConst(c):
				switch (c) {
					case TCSuper:
						isSuperCall = true;
					case TCInt(_), TCFloat(_), TCString(_), TCBool(_), TCNull, TCThis:
						isSuperCall = false;
				}
			case TLocal(_), TArray(_, _), TBinOp(_, _, _),
				TUnOp(_, _, _), TField(_, _, _), TCall(_, _), TNew(_, _, _),
				TFunction(_), TVar(_, _), TBlock(_), TIf(_, _, _),
				TWhile(_, _, _), TSwitch(_, _, _), TTry(_, _), TReturn(_),
				TBreak, TContinue, TThrow(_), TCast(_, _), TArrayDecl(_),
				TObjectDecl(_), TTypeExpr(_), TMeta(_, _), TEnumIndex(_),
				TEnumParameter(_, _, _, _):
				isSuperCall = false;
		}
		var calleeTy = TyUtil.follow(Unifier.unwrapNull(TyUtil.follow(tCallee.ty)));
		if (isSuperCall) {
			var supCtor = lookupSuperCtorTy(calleeTy);
			if (supCtor != null) {
				calleeTy = supCtor;
			}
		}
		switch (calleeTy) {
			case TyFn(fArgs, fRet):
				retTy = instantiateCallSig(calleeTy, fArgs, fRet, argExpected);
			case TyDynamic(_):
				retTy = Ty.TyDynamic(null);
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyParam(_), TyMono(_), TyTypeRef(_), TyError:
				retTy = defaultRetTy;
		}
		var checkedExpected = false;
		if (expected != null && isEnumCtorCallee(tCallee)) {
			this.unifyOrReportMismatch(expected, retTy, sp, "enum constructor");
			checkedExpected = true;
		}
		var callArgTypes:Array<Ty> = [];
		var callArgOpts:Array<Bool> = [];
		var ai = 0;
		while (ai < argExpected.length) {
			callArgTypes.push(argExpected[ai].ty);
			callArgOpts.push(argExpected[ai].isOptional);
			ai = ai + 1;
		}
		var typedArgs = alignOptionalArgs(args, callArgTypes, callArgOpts, sp, "call argument");
		var isVoidCallee = isVoidTy(retTy);
		if (expected != null && !isVoidCallee && !checkedExpected && !isVoidTy(expected)) {
			this.unifyOrReportMismatch(expected, retTy, sp, "call result");
		}
		var rawRet = isVoidTy(retTy) ? Ty.TyVoid : TyUtil.followMono(retTy);
		var finalRet = rawRet;
		if (isSafeFieldExpr(callee) && !Unifier.isNullType(finalRet) && !isVoidCallee) {
			finalRet = Ty.TyNull(finalRet);
		}
		if (isSafeFieldExpr(callee) && !isVoidCallee) {
			switch (tCallee.kind) {
				case TField(recv, fieldName, isStatic):
					var nullConst = mkExpr(TypedExprKind.TConst(TypedConst.TCNull), finalRet, sp);
					var eqNull = mkExpr(TypedExprKind.TBinOp(BinOp.BOEq, recv, nullConst), Ty.TyBool, sp);
					var innerCallee = mkExpr(TypedExprKind.TField(recv, fieldName, isStatic), tCallee.ty, tCallee.span);
					var innerCall = mkExpr(TypedExprKind.TCall(innerCallee, typedArgs), rawRet, sp);
					return mkExpr(TypedExprKind.TIf(eqNull, nullConst, innerCall), finalRet, sp);
				case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _),
					TUnOp(_, _, _), TCall(_, _), TNew(_, _, _), TFunction(_),
					TVar(_, _), TBlock(_), TIf(_, _, _), TWhile(_, _, _),
					TSwitch(_, _, _), TTry(_, _), TReturn(_), TBreak, TContinue,
					TThrow(_), TCast(_, _), TArrayDecl(_), TObjectDecl(_),
					TTypeExpr(_), TMeta(_, _), TEnumIndex(_), TEnumParameter(_, _, _, _):
			}
		}
		if (!isSafeFieldExpr(callee)) {
			var inlined = tryInlineCall(tCallee, typedArgs, finalRet, sp);
			if (inlined != null) {
				return inlined;
			}
		}
		return mkExpr(TypedExprKind.TCall(tCallee, typedArgs), finalRet, sp);
	}

	function lookupInlineMethod(tCallee:TypedExpr):Null<InlineTarget> {
		var res:Null<InlineTarget> = null;
		switch (tCallee.kind) {
			case TField(recv, memberName, isStatic):
				if (isStatic) {
					switch (recv.kind) {
						case TTypeExpr(typeName):
							var sKey = typeName + "::" + memberName;
							var spb = this.inlineMethods.get(sKey);
							if (spb != null) {
								res = {key: sKey, pb: spb, recv: null};
							}
						case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _),
							TUnOp(_, _, _), TField(_, _, _), TCall(_, _), TNew(_, _, _),
							TFunction(_), TVar(_, _), TBlock(_), TIf(_, _, _),
							TWhile(_, _, _), TSwitch(_, _, _), TTry(_, _), TReturn(_),
							TBreak, TContinue, TThrow(_), TCast(_, _), TArrayDecl(_),
							TObjectDecl(_), TMeta(_, _), TEnumIndex(_),
							TEnumParameter(_, _, _, _):
							res = null;
					}
				} else {
					var recvTy = TyUtil.followMono(recv.ty);
					switch (recvTy) {
						case TyClass(clsName, _):
							var cur:Null<String> = clsName;
							var steps = 0;
							while (cur != null && steps < 16 && res == null) {
								var iKey = cur + "#" + memberName;
								var ipb = this.inlineMethods.get(iKey);
								if (ipb != null) {
									res = {key: iKey, pb: ipb, recv: recv};
								} else {
									var clsDecl = this.classesByName.get(cur);
									if (clsDecl != null && clsDecl.superClass != null) {
										switch (TyUtil.followMono(clsDecl.superClass)) {
											case TyClass(sn, _): cur = sn;
											case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
												TyInterface(_, _), TyEnum(_, _), TyAbstract(_, _, _),
												TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
												TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
												cur = null;
										}
									} else {
										cur = null;
									}
								}
								steps = steps + 1;
							}
						case TyAbstract(absName, _, _):
							var aKey = absName + "#" + memberName;
							var apb = this.inlineMethods.get(aKey);
							if (apb == null) {
								aKey = absName + "::" + memberName;
								apb = this.inlineMethods.get(aKey);
							}
							if (apb != null) {
								res = {key: aKey, pb: apb, recv: recv};
							}
						case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
							TyInterface(_, _), TyEnum(_, _), TyTypedef(_, _, _),
							TyAnon(_), TyFn(_, _), TyParam(_), TyMono(_),
							TyDynamic(_), TyTypeRef(_), TyError:
							res = null;
					}
				}
			case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _),
				TUnOp(_, _, _), TCall(_, _), TNew(_, _, _), TFunction(_),
				TVar(_, _), TBlock(_), TIf(_, _, _), TWhile(_, _, _),
				TSwitch(_, _, _), TTry(_, _), TReturn(_), TBreak, TContinue,
				TThrow(_), TCast(_, _), TArrayDecl(_), TObjectDecl(_),
				TTypeExpr(_), TMeta(_, _), TEnumIndex(_),
				TEnumParameter(_, _, _, _):
				res = null;
		}
		return res;
	}

	function tryInlineCall(tCallee:TypedExpr, typedArgs:Array<TypedExpr>, retTy:Ty, sp:Span):Null<TypedExpr> {
		if (this.inlineDepth >= 12) {
			return null;
		}
		var target = lookupInlineMethod(tCallee);
		if (target == null) {
			return null;
		}
		if (this.activeInlines.exists(target.key)) {
			return null;
		}
		var pb = target.pb;
		if (pb.fieldDecl.isExtern) {
			return null;
		}
		var params:Null<Array<FuncParam>> = null;
		var mTypeParams:Null<Array<TypeParamDecl>> = null;
		var body:Null<Expr> = null;
		switch (pb.fieldDecl.kind) {
			case FKFunc(tps, prms, _, b):
				mTypeParams = tps;
				params = prms;
				body = b;
			case FKVar(_, _, _, _), FKFinal(_, _):
				body = null;
		}
		if (body == null || params == null || mTypeParams == null) {
			return null;
		}
		var savedImports = this.scope.currentImports;
		var savedThisOverride = this.inlineThisExpr;
		this.inlineDepth = this.inlineDepth + 1;
		this.activeInlines.set(target.key, true);
		this.scope.currentImports = pb.imports;
		this.scope.pushClass(pb.ownerClass);
		this.scope.pushStatic(pb.fieldDecl.isStatic || pb.isAbstractImpl);
		var mtpInfos = allocTypeParamInfos(mTypeParams);
		this.scope.pushTypeParams(mtpInfos);
		this.scope.pushBlock();

		var stmts:Array<TypedExpr> = [];
		if (target.recv != null) {
			var recvVarName = pb.isAbstractImpl ? "this" : "_this";
			var recvVarTy = pb.isAbstractImpl && pb.abstractUnderlying != null ? pb.abstractUnderlying : target.recv.ty;
			var thisVar = this.scope.allocVar(recvVarName, recvVarTy, true, FloatRole.FRNone, target.recv.span);
			this.scope.defineLocal(thisVar);
			stmts.push(mkExpr(TypedExprKind.TVar(thisVar, target.recv), Ty.TyVoid, target.recv.span));
			this.inlineThisExpr = mkExpr(TypedExprKind.TLocal(thisVar), recvVarTy, target.recv.span);
		} else {
			this.inlineThisExpr = null;
		}

		var pi = 0;
		while (pi < params.length) {
			var prm = params[pi];
			var argExpr:Null<TypedExpr> = null;
			if (pi < typedArgs.length) {
				argExpr = typedArgs[pi];
			} else if (prm.defaultExpr != null) {
				argExpr = inferExpr(prm.defaultExpr, null);
			}
			if (argExpr != null) {
				var pVar = this.scope.allocVar(prm.name, argExpr.ty, false, FloatRole.FRNone, prm.span);
				this.scope.defineLocal(pVar);
				stmts.push(mkExpr(TypedExprKind.TVar(pVar, argExpr), Ty.TyVoid, argExpr.span));
			} else {
				var pTy = prm.ty != null ? resolveTypeRef(prm.ty) : this.scope.allocMono();
				var pVar = this.scope.allocVar(prm.name, pTy, false, FloatRole.FRNone, prm.span);
				this.scope.defineLocal(pVar);
				stmts.push(mkExpr(TypedExprKind.TVar(pVar, null), Ty.TyVoid, prm.span));
			}
			pi = pi + 1;
		}

		var typedBody = inferExpr(body, retTy);
		var unwrapped = unwrapInlineBody(typedBody);
		var hasLeakedReturn = containsReturn(unwrapped);

		this.scope.popScope();
		this.scope.popTypeParams();
		this.scope.popStatic();
		this.scope.popClass();
		this.scope.currentImports = savedImports;
		this.inlineThisExpr = savedThisOverride;
		this.activeInlines.remove(target.key);
		this.inlineDepth = this.inlineDepth - 1;

		if (hasLeakedReturn) {
			return null;
		}
		if (stmts.length == 0) {
			return mkExpr(unwrapped.kind, retTy, sp);
		}
		stmts.push(unwrapped);
		return mkExpr(TypedExprKind.TBlock(stmts), retTy, sp);
	}

	function unwrapInlineBody(expr:TypedExpr):TypedExpr {
		var res = expr;
		switch (expr.kind) {
			case TReturn(inner):
				if (inner != null) {
					res = inner;
				}
			case TBlock(stmts):
				if (stmts.length > 0) {
					var lastIdx = stmts.length - 1;
					var last = stmts[lastIdx];
					switch (last.kind) {
						case TReturn(inner):
							if (inner != null) {
								stmts[lastIdx] = inner;
								res = mkExpr(TypedExprKind.TBlock(stmts), inner.ty, expr.span);
							}
						case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _),
							TUnOp(_, _, _), TField(_, _, _), TCall(_, _), TNew(_, _, _),
							TFunction(_), TVar(_, _), TBlock(_), TIf(_, _, _),
							TWhile(_, _, _), TSwitch(_, _, _), TTry(_, _), TBreak,
							TContinue, TThrow(_), TCast(_, _), TArrayDecl(_),
							TObjectDecl(_), TTypeExpr(_), TMeta(_, _), TEnumIndex(_),
							TEnumParameter(_, _, _, _):
					}
				}
			case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _),
				TUnOp(_, _, _), TField(_, _, _), TCall(_, _), TNew(_, _, _),
				TFunction(_), TVar(_, _), TIf(_, _, _), TWhile(_, _, _),
				TSwitch(_, _, _), TTry(_, _), TBreak, TContinue, TThrow(_),
				TCast(_, _), TArrayDecl(_), TObjectDecl(_), TTypeExpr(_),
				TMeta(_, _), TEnumIndex(_), TEnumParameter(_, _, _, _):
		}
		return res;
	}

	static function containsReturn(expr:TypedExpr):Bool {
		var res = false;
		switch (expr.kind) {
			case TReturn(_):
				res = true;
			case TFunction(_):
				// A return inside a nested lambda does not leak into the caller.
				res = false;
			case TBlock(stmts):
				var i = 0;
				while (i < stmts.length && !res) {
					if (containsReturn(stmts[i])) res = true;
					i = i + 1;
				}
			case TIf(c, t, e):
				res = containsReturn(c) || containsReturn(t) || (e != null && containsReturn(e));
			case TWhile(c, b, _):
				res = containsReturn(c) || containsReturn(b);
			case TSwitch(s, cases, def):
				if (containsReturn(s)) {
					res = true;
				} else {
					var ci = 0;
					while (ci < cases.length && !res) {
						if (containsReturn(cases[ci].body)) res = true;
						ci = ci + 1;
					}
					if (!res && def != null && containsReturn(def)) res = true;
				}
			case TTry(b, catches):
				if (containsReturn(b)) {
					res = true;
				} else {
					var ti = 0;
					while (ti < catches.length && !res) {
						if (containsReturn(catches[ti].body)) res = true;
						ti = ti + 1;
					}
				}
			case TVar(_, init):
				res = init != null && containsReturn(init);
			case TBinOp(_, l, r):
				res = containsReturn(l) || containsReturn(r);
			case TUnOp(_, _, o):
				res = containsReturn(o);
			case TField(o, _, _):
				res = containsReturn(o);
			case TCall(c, args):
				if (containsReturn(c)) {
					res = true;
				} else {
					var ai = 0;
					while (ai < args.length && !res) {
						if (containsReturn(args[ai])) res = true;
						ai = ai + 1;
					}
				}
			case TArray(a, idx):
				res = containsReturn(a) || containsReturn(idx);
			case TNew(_, _, args):
				var ni = 0;
				while (ni < args.length && !res) {
					if (containsReturn(args[ni])) res = true;
					ni = ni + 1;
				}
			case TArrayDecl(elems):
				var ei = 0;
				while (ei < elems.length && !res) {
					if (containsReturn(elems[ei])) res = true;
					ei = ei + 1;
				}
			case TObjectDecl(fields):
				var fi = 0;
				while (fi < fields.length && !res) {
					if (containsReturn(fields[fi].expr)) res = true;
					fi = fi + 1;
				}
			case TThrow(v):
				res = containsReturn(v);
			case TCast(v, _):
				res = containsReturn(v);
			case TMeta(_, v):
				res = containsReturn(v);
			case TEnumIndex(v):
				res = containsReturn(v);
			case TEnumParameter(v, _, _, _):
				res = containsReturn(v);
			case TConst(_), TLocal(_), TBreak, TContinue, TTypeExpr(_):
				res = false;
		}
		return res;
	}

	static function pickInt64Ty(lt:Ty, rt:Ty):Null<Ty> {
		if (isInt64Ty(lt)) return lt;
		if (isInt64Ty(rt)) return rt;
		return null;
	}

	static function isInt64Ty(ty:Ty):Bool {
		var res = false;
		switch (TyUtil.followMono(ty)) {
			case TyAbstract(fullName, _, _):
				res = fullName == "haxe.Int64";
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _),
				TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = false;
		}
		return res;
	}

	static function pickSameAbstractTy(lt:Ty, rt:Ty):Null<Ty> {
		var lName:Null<String> = null;
		switch (TyUtil.followMono(lt)) {
			case TyAbstract(n, _, _): lName = n;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _),
				TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				lName = null;
		}
		if (lName == null) {
			return null;
		}
		var rName:Null<String> = null;
		switch (TyUtil.followMono(rt)) {
			case TyAbstract(n, _, _): rName = n;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _),
				TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				rName = null;
		}
		if (rName == lName) {
			return lt;
		}
		return null;
	}

	static function isFloatOrNullFloatTy(ty:Ty):Bool {
		return isFloatTy(Unifier.unwrapNull(ty));
	}

	function binOpAddTy(lt:Ty, rt:Ty):Ty {
		if (isStringTy(lt) || isStringTy(rt)) {
			return Ty.TyString;
		}
		var i64 = pickInt64Ty(lt, rt);
		if (i64 != null) {
			return i64;
		}
		var sameAbs = pickSameAbstractTy(lt, rt);
		if (sameAbs != null) {
			return sameAbs;
		}
		if (isFloatOrNullFloatTy(lt) || isFloatOrNullFloatTy(rt)) {
			return Ty.TyFloat;
		}
		return Ty.TyInt;
	}

	static function binOpKey(op:BinOp):Null<String> {
		var res:Null<String> = null;
		switch (op) {
			case BOAdd: res = "+";
			case BOSub: res = "-";
			case BOMul: res = "*";
			case BODiv: res = "/";
			case BOMod: res = "%";
			case BOEq: res = "==";
			case BONe: res = "!=";
			case BOLt: res = "<";
			case BOLe: res = "<=";
			case BOGt: res = ">";
			case BOGe: res = ">=";
			case BOBitAnd: res = "&";
			case BOBitOr: res = "|";
			case BOBitXor: res = "^";
			case BOShl: res = "<<";
			case BOShr: res = ">>";
			case BOUShr: res = ">>>";
			case BOAnd: res = "&&";
			case BOOr: res = "||";
			case BONullCoalesce, BOInterval, BOIn, BOAssign, BOAssignOp(_):
				res = null;
		}
		return res;
	}

	static function unOpKey(op:UnOp, isPostfix:Bool):Null<String> {
		var res:Null<String> = null;
		switch (op) {
			case UONeg: res = "-";
			case UONot: res = "!";
			case UOBitNot: res = "~";
			case UOInc: res = isPostfix ? "++post" : "++pre";
			case UODec: res = isPostfix ? "--post" : "--pre";
			case UOSpread: res = null;
		}
		return res;
	}

	function registerAbstractOpMeta(absFullName:String, meta:Array<MetaEntry>, fieldName:String):Void {
		var mi = 0;
		while (mi < meta.length) {
			var entry = meta[mi];
			if (entry.name == "op" && entry.params.length == 1) {
				switch (entry.params[0].kind) {
					case EBinOp(op, _, _):
						var bk = binOpKey(op);
						if (bk != null) {
							this.abstractBinOps.set(absFullName + "::" + bk, fieldName);
						}
					case EUnOp(op, isPostfix, _):
						var uk = unOpKey(op, isPostfix);
						if (uk != null) {
							this.abstractUnOps.set(absFullName + "::" + uk, fieldName);
						}
					case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
						EBool(_), ENull, EIdent(_), EThis, ESuper, EField(_, _, _), EIndex(_, _),
						EArray(_), EMap(_), EObject(_), ENew(_, _), ECall(_, _),
						EParent(_), ETernary(_, _, _), EIf(_, _, _), ESwitch(_, _, _),
						EFor(_, _, _), EWhile(_, _, _), EBreak, EContinue, EReturn(_),
						ETry(_, _), EThrow(_), ELocalVar(_, _, _, _), EBlock(_),
						EFunction(_, _, _, _, _), ECast(_, _), ETypeCheck(_, _),
						EUntyped(_), EMeta(_, _):
				}
			}
			mi = mi + 1;
		}
	}

	static function extractAbstractName(ty:Ty):Null<String> {
		var res:Null<String> = null;
		switch (TyUtil.followMono(ty)) {
			case TyAbstract(n, _, _):
				res = n;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _), TyTypedef(_, _, _),
				TyAnon(_), TyFn(_, _), TyParam(_), TyMono(_), TyDynamic(_),
				TyTypeRef(_), TyError:
				res = null;
		}
		return res;
	}

	function tryExpandAbstractBinOp(op:BinOp, tl:TypedExpr, tr:TypedExpr, resTy:Ty, sp:Span):Null<TypedExpr> {
		var opKey = binOpKey(op);
		if (opKey == null) {
			return null;
		}
		var absName = extractAbstractName(tl.ty);
		if (absName == null) {
			absName = extractAbstractName(tr.ty);
		}
		if (absName == null) {
			return null;
		}
		var methodName = this.abstractBinOps.get(absName + "::" + opKey);
		if (methodName == null) {
			return null;
		}
		var pb = this.inlineMethods.get(absName + "::" + methodName);
		if (pb == null) {
			return null;
		}
		if (pb.fieldDecl.isStatic) {
			var callee = mkExpr(
				TypedExprKind.TField(mkExpr(TypedExprKind.TTypeExpr(absName), Ty.TyTypeRef(tl.ty), sp), methodName, true),
				this.scope.allocMono(),
				sp
			);
			return tryInlineCall(callee, [tl, tr], resTy, sp);
		}
		var instCallee = mkExpr(
			TypedExprKind.TField(tl, methodName, false),
			this.scope.allocMono(),
			sp
		);
		return tryInlineCall(instCallee, [tr], resTy, sp);
	}

	function tryExpandAbstractUnOp(op:UnOp, isPostfix:Bool, to:TypedExpr, resTy:Ty, sp:Span):Null<TypedExpr> {
		var opKey = unOpKey(op, isPostfix);
		if (opKey == null) {
			return null;
		}
		var absName = extractAbstractName(to.ty);
		if (absName == null) {
			return null;
		}
		var methodName = this.abstractUnOps.get(absName + "::" + opKey);
		if (methodName == null) {
			return null;
		}
		var pb = this.inlineMethods.get(absName + "::" + methodName);
		if (pb == null) {
			return null;
		}
		if (pb.fieldDecl.isStatic) {
			var callee = mkExpr(
				TypedExprKind.TField(mkExpr(TypedExprKind.TTypeExpr(absName), Ty.TyTypeRef(to.ty), sp), methodName, true),
				this.scope.allocMono(),
				sp
			);
			return tryInlineCall(callee, [to], resTy, sp);
		}
		var instCallee = mkExpr(
			TypedExprKind.TField(to, methodName, false),
			this.scope.allocMono(),
			sp
		);
		return tryInlineCall(instCallee, [], resTy, sp);
	}

	static function isNullLiteralExpr(e:Expr):Bool {
		return switch (e.kind) {
			case ENull: true;
			case EParent(inner): isNullLiteralExpr(inner);
			case _: false;
		};
	}

	function isEnumOrNullEnumTy(ty:Ty):Bool {
		var t = TyUtil.follow(ty);
		var res = false;
		switch (t) {
			case TyEnum(_, _):
				res = true;
			case TyNull(inner):
				switch (TyUtil.follow(inner)) {
					case TyEnum(_, _): res = true;
					case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
						TyClass(_, _), TyInterface(_, _), TyAbstract(_, _, _),
						TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
						TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
						res = false;
				}
			case TyVoid, TyBool, TyInt, TyFloat, TyString,
				TyClass(_, _), TyInterface(_, _), TyAbstract(_, _, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
				TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = false;
		}
		return res;
	}

	function inferBinOp(op:BinOp, lhs:Expr, rhs:Expr, sp:Span):TypedExpr {
		var tl = inferExpr(lhs, null);
		var rhsExpected:Null<Ty> = switch (op) {
			case BOEq, BONe if (isNullLiteralExpr(rhs)):
				Unifier.isNullType(tl.ty) ? tl.ty : Ty.TyNull(tl.ty);
			case BOEq, BONe if (isEnumOrNullEnumTy(tl.ty)):
				tl.ty;
			case BOAssign if (!isUnresolvedMono(tl.ty)):
				switch (rhs.kind) {
					case EObject(_): tl.ty;
					case _: null;
				}
			case _: null;
		};
		var tr = inferExpr(rhs, rhsExpected);
		switch (op) {
			case BOEq, BONe:
				if (isUnresolvedMono(tl.ty) && isEnumOrNullEnumTy(tr.ty)) {
					switch (tl.kind) {
						case TTypeExpr(name):
							var resolvedLhs = resolveExpectedEnumCtor(name, tr.ty, tl.span);
							if (resolvedLhs != null) {
								tl = resolvedLhs;
							}
						case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _), TUnOp(_, _, _),
							TField(_, _, _), TCall(_, _), TNew(_, _, _), TFunction(_),
							TVar(_, _), TBlock(_), TIf(_, _, _), TWhile(_, _, _),
							TSwitch(_, _, _), TTry(_, _), TReturn(_), TBreak, TContinue,
							TThrow(_), TCast(_, _), TArrayDecl(_), TObjectDecl(_),
							TMeta(_, _), TEnumIndex(_), TEnumParameter(_, _, _, _):
					}
				}
			case BOAdd, BOSub, BOMul, BODiv, BOMod, BOAnd, BOOr,
				BOLt, BOLe, BOGt, BOGe, BOBitAnd, BOBitOr, BOBitXor,
				BOShl, BOShr, BOUShr, BONullCoalesce, BOInterval, BOIn,
				BOAssign, BOAssignOp(_):
		}
		var resTy:Ty = tl.ty;
		switch (op) {
			case BOAdd:
				resTy = binOpAddTy(tl.ty, tr.ty);
			case BOSub, BOMul, BOMod:
				var i64 = pickInt64Ty(tl.ty, tr.ty);
				var sameAbs = i64 == null ? pickSameAbstractTy(tl.ty, tr.ty) : null;
				if (i64 != null) {
					resTy = i64;
				} else if (sameAbs != null) {
					resTy = sameAbs;
				} else {
					resTy = (isFloatOrNullFloatTy(tl.ty) || isFloatOrNullFloatTy(tr.ty)) ? Ty.TyFloat : Ty.TyInt;
				}
			case BODiv:
				var i64Div = pickInt64Ty(tl.ty, tr.ty);
				resTy = i64Div != null ? i64Div : Ty.TyFloat;
			case BOBitAnd, BOBitOr, BOBitXor, BOShl, BOShr, BOUShr:
				var i64Bit = pickInt64Ty(tl.ty, tr.ty);
				resTy = i64Bit != null ? i64Bit : Ty.TyInt;
			case BOAnd, BOOr, BOEq, BONe, BOLt, BOLe, BOGt, BOGe, BOIn:
				resTy = Ty.TyBool;
			case BONullCoalesce:
				resTy = Unifier.unwrapNull(tl.ty);
			case BOInterval:
				resTy = Ty.TyClass("IntIterator", []);
			case BOAssign:
				this.unifyOrReportMismatch(tl.ty, tr.ty, tr.span, "assignment");
				resTy = tl.ty;
			case BOAssignOp(_):
				resTy = tl.ty;
		}
		var expanded = tryExpandAbstractBinOp(op, tl, tr, resTy, sp);
		if (expanded != null) {
			return expanded;
		}
		var i64Bin = tryLowerInt64BinOp(op, tl, tr, resTy, sp);
		if (i64Bin != null) {
			return i64Bin;
		}
		switch (op) {
			case BOAssignOp(_):
				switch (tl.kind) {
					case TArray(arrExpr, innerIdx):
						switch (arrExpr.kind) {
							case TArray(_, _):
								var baseVar = this.scope.allocVar("base", arrExpr.ty, false, FloatRole.FRNone, sp);
								var baseInit = mkExpr(TypedExprKind.TVar(baseVar, arrExpr), Ty.TyVoid, sp);
								var baseLocal = mkExpr(TypedExprKind.TLocal(baseVar), arrExpr.ty, sp);
								var newLhs = mkExpr(TypedExprKind.TArray(baseLocal, innerIdx), tl.ty, tl.span);
								var assignExpr = mkExpr(TypedExprKind.TBinOp(op, newLhs, tr), resTy, sp);
								return mkExpr(TypedExprKind.TBlock([baseInit, assignExpr]), resTy, sp);
							case TConst(_), TLocal(_), TBinOp(_, _, _), TUnOp(_, _, _),
								TField(_, _, _), TCall(_, _), TNew(_, _, _), TFunction(_),
								TVar(_, _), TBlock(_), TIf(_, _, _), TWhile(_, _, _),
								TSwitch(_, _, _), TTry(_, _), TReturn(_), TBreak, TContinue,
								TThrow(_), TCast(_, _), TArrayDecl(_), TObjectDecl(_),
								TTypeExpr(_), TMeta(_, _), TEnumIndex(_), TEnumParameter(_, _, _, _):
						}
					case TConst(_), TLocal(_), TBinOp(_, _, _), TUnOp(_, _, _),
						TField(_, _, _), TCall(_, _), TNew(_, _, _), TFunction(_),
						TVar(_, _), TBlock(_), TIf(_, _, _), TWhile(_, _, _),
						TSwitch(_, _, _), TTry(_, _), TReturn(_), TBreak, TContinue,
						TThrow(_), TCast(_, _), TArrayDecl(_), TObjectDecl(_),
						TTypeExpr(_), TMeta(_, _), TEnumIndex(_), TEnumParameter(_, _, _, _):
				}
			case BOAdd, BOSub, BOMul, BODiv, BOMod, BOAnd, BOOr, BOEq, BONe,
				BOLt, BOLe, BOGt, BOGe, BOBitAnd, BOBitOr, BOBitXor, BOShl,
				BOShr, BOUShr, BONullCoalesce, BOInterval, BOIn, BOAssign:
		}
		return mkExpr(TypedExprKind.TBinOp(op, tl, tr), resTy, sp);
	}

	function tryLowerInt64BinOp(op:BinOp, tl:TypedExpr, tr:TypedExpr, resTy:Ty, sp:Span):Null<TypedExpr> {
		var i64Ty = pickInt64Ty(tl.ty, tr.ty);
		if (i64Ty == null) {
			return null;
		}
		var methodName:Null<String> = switch (op) {
			case BOAdd: "add";
			case BOSub: "sub";
			case BOMul: (isInt64Ty(tl.ty) && isInt64Ty(tr.ty)) ? "mul" : "mulInt";
			case BODiv: "div";
			case BOMod: "mod";
			case BOBitAnd: "and";
			case BOBitOr: "or";
			case BOBitXor: "xor";
			case BOShl: "shl";
			case BOShr: "shr";
			case BOUShr: "ushr";
			case BOEq: "eq";
			case BONe: "neq";
			case BOLt: "lt";
			case BOLe: "lte";
			case BOGt: "gt";
			case BOGe: "gte";
			case BOAnd, BOOr, BOIn, BONullCoalesce, BOInterval, BOAssign, BOAssignOp(_): null;
		};
		if (methodName == null) {
			return null;
		}
		var typeExpr = mkExpr(TypedExprKind.TTypeExpr("haxe.Int64"), Ty.TyTypeRef(i64Ty), sp);
		var callee = mkExpr(
			TypedExprKind.TField(typeExpr, methodName, true),
			Ty.TyFn([{name: "a", ty: tl.ty, isOptional: false}, {name: "b", ty: tr.ty, isOptional: false}], resTy),
			sp
		);
		return mkExpr(TypedExprKind.TCall(callee, [tl, tr]), resTy, sp);
	}

	function tryLowerInt64UnOp(op:UnOp, to:TypedExpr, sp:Span):Null<TypedExpr> {
		if (!isInt64Ty(to.ty)) {
			return null;
		}
		var methodName:Null<String> = switch (op) {
			case UONeg: "neg";
			case UOBitNot: "complement";
			case UONot, UOInc, UODec, UOSpread: null;
		};
		if (methodName == null) {
			return null;
		}
		var typeExpr = mkExpr(TypedExprKind.TTypeExpr("haxe.Int64"), Ty.TyTypeRef(to.ty), sp);
		var callee = mkExpr(
			TypedExprKind.TField(typeExpr, methodName, true),
			Ty.TyFn([{name: "a", ty: to.ty, isOptional: false}], to.ty),
			sp
		);
		return mkExpr(TypedExprKind.TCall(callee, [to]), to.ty, sp);
	}

	function hasBuiltinGetter(clsName:String, getterName:String, isStatic:Bool):Bool {
		var cur:Null<String> = clsName;
		var depth = 0;
		while (cur != null && depth < 32) {
			var bf = this.builtins.lookupField(cur, getterName, isStatic);
			if (bf != null && bf.isMethod) {
				return true;
			}
			var cls = this.classesByName.get(cur);
			if (cls != null) {
				if (isStatic) break;
				cur = cls.superClass != null ? Unifier.extractClassName(cls.superClass) : null;
			} else {
				var bt = this.builtins.lookupType(cur);
				if (bt == null || isStatic) break;
				cur = bt.superClass;
			}
			depth = depth + 1;
		}
		return false;
	}

	function resolveClassMember(targetTy:Ty, clsName:String, params:Array<Ty>, name:String, isStatic:Bool):Ty {
		var fld = lookupClassField(clsName, name, isStatic);
		if (fld != null) {
			return instantiateMemberTy(clsName, params, fld.ty);
		}
		var bf = this.builtins.lookupField(clsName, name, isStatic);
		if (bf != null) {
			return instantiateBuiltinMemberTy(clsName, params, bf.ty);
		}
		var ext = lookupUsingExtension(targetTy, name);
		if (ext != null) return ext;
		return this.scope.allocMono();
	}

	function resolveInterfaceMember(targetTy:Ty, ifaceName:String, params:Array<Ty>, name:String, isStatic:Bool):Ty {
		var fld = lookupClassField(ifaceName, name, isStatic);
		if (fld != null) {
			return instantiateMemberTy(ifaceName, params, fld.ty);
		}
		if (!isStatic) {
			var ext = lookupUsingExtension(targetTy, name);
			if (ext != null) return ext;
		}
		return this.scope.allocMono();
	}

	function resolveEnumMember(targetTy:Ty, enumName:String, name:String, isStatic:Bool):Ty {
		if (isStatic) {
			var en = this.enumsByName.get(enumName);
			if (en != null) {
				var ctor = PatternChecker.findEnumCtor(en, name);
				if (ctor != null) {
					return this.unifier.instantiate(ctor.ty, en.typeParams);
				}
			}
		} else {
			var ext = lookupUsingExtension(targetTy, name);
			if (ext != null) return ext;
		}
		return this.scope.allocMono();
	}

	static function stripLeadingThisArg(instTy:Ty):Ty {
		var res = instTy;
		switch (TyUtil.followMono(instTy)) {
			case TyFn(args, ret):
				res = buildRestFnIfThis(instTy, args, ret);
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = instTy;
		}
		return res;
	}

	static function buildRestFnIfThis(orig:Ty, args:Array<FnArg>, ret:Ty):Ty {
		if (args.length > 0 && args[0].name == "this") {
			var rest:Array<FnArg> = [];
			var ai = 1;
			while (ai < args.length) {
				rest.push(args[ai]);
				ai = ai + 1;
			}
			return Ty.TyFn(rest, ret);
		}
		return orig;
	}

	static function stripLeadingArg(ty:Ty):Null<Ty> {
		var res:Null<Ty> = null;
		switch (TyUtil.followMono(ty)) {
			case TyFn(args, ret):
				res = buildRestFn(args, ret);
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = null;
		}
		return res;
	}

	static function buildRestFn(args:Array<FnArg>, ret:Ty):Null<Ty> {
		if (args.length > 0) {
			var rest:Array<FnArg> = [];
			var ai = 1;
			while (ai < args.length) {
				rest.push(args[ai]);
				ai = ai + 1;
			}
			return Ty.TyFn(rest, ret);
		}
		return null;
	}

	function resolveAbstractMember(absName:String, params:Array<Ty>, underlying:Ty, name:String, isStatic:Bool):Ty {
		if (isStatic && absName == "haxe.Int64" && (name == "getHigh" || name == "getLow" || name == "get_high" || name == "get_low")) {
			var i64Bf = this.builtins.lookupField(absName, name, true);
			if (i64Bf != null) {
				return i64Bf.ty;
			}
		}
		var abs = this.abstractsByName.get(absName);
		if (abs != null) {
			var implFld = lookupClassField(abs.implFullName, name, true);
			if (implFld != null) {
				var instTy = instantiateMemberTy(absName, params, implFld.ty);
				if (!isStatic) {
					return stripLeadingThisArg(instTy);
				}
				return instTy;
			}
		}
		var bf = this.builtins.lookupField(absName, name, isStatic);
		if (bf != null) {
			return bf.ty;
		}
		return resolveMemberType(underlying, name, isStatic);
	}

	function resolveStringMember(targetTy:Ty, name:String, isStatic:Bool):Ty {
		var bf = this.builtins.lookupField("String", name, isStatic);
		if (bf != null) return bf.ty;
		var ext = lookupUsingExtension(targetTy, name);
		return ext != null ? ext : this.scope.allocMono();
	}

	function resolveAnonMember(fields:Array<AnonField>, name:String):Ty {
		var i = 0;
		while (i < fields.length) {
			if (fields[i].name == name) {
				return fields[i].ty;
			}
			i = i + 1;
		}
		return this.scope.allocMono();
	}

	function resolveMemberType(targetTy:Ty, name:String, isStatic:Bool):Ty {
		var resolved = TyUtil.follow(targetTy);
		var res:Null<Ty> = null;
		switch (resolved) {
			case TyTypeRef(inner):
				res = resolveMemberType(inner, name, true);
			case TyClass(clsName, params):
				res = resolveClassMember(targetTy, clsName, params, name, isStatic);
			case TyInterface(ifaceName, params):
				res = resolveInterfaceMember(targetTy, ifaceName, params, name, isStatic);
			case TyEnum(enumName, _):
				res = resolveEnumMember(targetTy, enumName, name, isStatic);
			case TyAbstract(absName, params, underlying):
				res = resolveAbstractMember(absName, params, underlying, name, isStatic);
			case TyString:
				res = resolveStringMember(targetTy, name, isStatic);
			case TyAnon(fields):
				res = resolveAnonMember(fields, name);
			case TyNull(inner):
				res = resolveMemberType(inner, name, isStatic);
			case TyDynamic(_):
				res = Ty.TyDynamic(null);
			case TyVoid, TyBool, TyInt, TyFloat, TyTypedef(_, _, _), TyFn(_, _), TyParam(_), TyMono(_), TyError:
				var ext = lookupUsingExtension(targetTy, name);
				res = ext != null ? ext : this.scope.allocMono();
		}
		if (res == null) {
			return this.scope.allocMono();
		}
		return res;
	}

	function bindUsingExtension(targetTy:Ty, fnTy:Ty):Null<Ty> {
		var instMap = new HashMap<Int, Ty>();
		var instCount = collectFreeTypeParams(fnTy, instMap);
		var instTy = instCount > 0 ? Unifier.substitute(fnTy, instMap) : fnTy;
		var res:Null<Ty> = null;
		switch (TyUtil.followMono(instTy)) {
			case TyFn(args, ret):
				res = bindUsingFnArgs(targetTy, args, ret);
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = null;
		}
		return res;
	}

	function bindUsingFnArgs(targetTy:Ty, args:Array<FnArg>, ret:Ty):Null<Ty> {
		if (args.length == 0) return null;
		if (!this.unifier.unify(args[0].ty, targetTy)) {
			return null;
		}
		return buildRestFn(args, ret);
	}

	function lookupUsingExtensionInfo(targetTy:Ty, name:String):Null<ResolvedUsingExt> {
		var imps = this.scope.currentImports;
		if (imps == null) return null;
		var i = 0;
		while (i < imps.usings.length) {
			var uPath = imps.usings[i];
			var ownerPath = uPath;
			var cls = this.classesByName.get(ownerPath);
			if (cls == null) {
				var canon = resolveCanonicalTypePath(uPath);
				if (canon != null) {
					ownerPath = canon;
					cls = this.classesByName.get(ownerPath);
				}
			}
			if (cls == null) {
				var abs = this.abstractsByName.get(ownerPath);
				if (abs != null) {
					ownerPath = abs.implFullName;
					cls = this.classesByName.get(ownerPath);
				}
			}
			if (cls != null) {
				var fld = lookupClassField(cls.fullName, name, true);
				if (fld != null) {
					var bound = bindUsingExtension(targetTy, fld.ty);
					if (bound != null) {
						return {owner: cls.fullName, name: name, ty: bound};
					}
				}
			}
			var bf = this.builtins.lookupField(uPath, name, true);
			if (bf != null) {
				var boundB = bindUsingExtension(targetTy, bf.ty);
				if (boundB != null) {
					return {owner: uPath, name: name, ty: boundB};
				}
			}
			i = i + 1;
		}
		return null;
	}

	function lookupUsingExtension(targetTy:Ty, name:String):Null<Ty> {
		var info = lookupUsingExtensionInfo(targetTy, name);
		return info != null ? info.ty : null;
	}

	function isIdentityAbstractImplMethod(owner:String, name:String):Bool {
		var fld = lookupClassField(owner, name, true);
		if (fld == null || !fld.isInline) return false;
		var res = false;
		switch (fld.kind) {
			case TFKMethod(func):
				if (func.args.length == 1 && func.args[0].name == "this" && func.body != null) {
					switch (func.body.kind) {
						case TReturn(v):
							if (v != null) {
								switch (v.kind) {
									case TConst(c):
										switch (c) {
											case TCThis: res = true;
											case _:
										}
									case TLocal(lv):
										if (lv.id == func.args[0].id || lv.name == "this") res = true;
									case _:
								}
							}
						case _:
					}
				}
			case TFKVar(_, _):
		}
		return res;
	}

	function lookupAbstractImplMethodInfo(targetTy:Ty, name:String):Null<ResolvedUsingExt> {
		var resolved = Unifier.unwrapNull(TyUtil.follow(targetTy));
		var res:Null<ResolvedUsingExt> = null;
		switch (resolved) {
			case TyAbstract(absName, params, _):
				var abs = this.abstractsByName.get(absName);
				if (abs != null) {
					var implFld = lookupClassField(abs.implFullName, name, true);
					if (implFld != null) {
						var instTy = instantiateMemberTy(absName, params, implFld.ty);
						var stripped = stripLeadingThisArg(instTy);
						if (stripped != instTy) {
							res = {owner: abs.implFullName, name: name, ty: stripped};
						}
					}
				}
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
				TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = null;
		}
		return res;
	}

	function hasDirectInstanceMember(targetTy:Ty, name:String):Bool {
		var resolved = Unifier.unwrapNull(TyUtil.follow(targetTy));
		var res = false;
		switch (resolved) {
			case TyClass(clsName, _):
				res = lookupClassField(clsName, name, false) != null
					|| this.builtins.lookupField(clsName, name, false) != null;
			case TyInterface(ifaceName, _):
				res = lookupClassField(ifaceName, name, false) != null
					|| lookupInterfaceField(ifaceName, name, 0) != null;
			case TyString:
				res = this.builtins.lookupField("String", name, false) != null;
			case TyAnon(fields):
				var fi = 0;
				while (fi < fields.length) {
					if (fields[fi].name == name) {
						res = true;
						break;
					}
					fi = fi + 1;
				}
			case TyDynamic(_):
				res = true;
			case TyVoid, TyBool, TyInt, TyFloat, TyNull(_), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyFn(_, _),
				TyParam(_), TyMono(_), TyTypeRef(_), TyError:
				res = false;
		}
		return res;
	}

	function lookupClassField(clsName:String, name:String, isStatic:Bool):Null<TypedField> {
		var cur:Null<String> = clsName;
		var depth = 0;
		while (cur != null && depth < 32) {
			var cls = this.classesByName.get(cur);
			if (cls == null) break;
			var list = isStatic ? cls.statics : cls.fields;
			var i = 0;
			while (i < list.length) {
				if (list[i].name == name) {
					return list[i];
				}
				i = i + 1;
			}
			if (isStatic) break;
			cur = cls.superClass != null ? Unifier.extractClassName(cls.superClass) : null;
			depth = depth + 1;
		}
		return null;
	}

	function lookupInterfaceField(ifaceName:String, name:String, depth:Int):Null<TypedField> {
		if (depth >= 32) {
			return null;
		}
		var iface = this.classesByName.get(ifaceName);
		if (iface == null) {
			return null;
		}
		var i = 0;
		while (i < iface.fields.length) {
			if (iface.fields[i].name == name) {
				return iface.fields[i];
			}
			i = i + 1;
		}
		var si = 0;
		while (si < iface.interfaces.length) {
			var supName = Unifier.extractClassName(iface.interfaces[si]);
			if (supName != null) {
				var found = lookupInterfaceField(supName, name, depth + 1);
				if (found != null) {
					return found;
				}
			}
			si = si + 1;
		}
		return null;
	}

	function instantiateMemberTy(ownerName:String, typeArgs:Array<Ty>, memberTy:Ty):Ty {
		if (typeArgs.length == 0) {
			return memberTy;
		}
		var cls = this.classesByName.get(ownerName);
		if (cls != null) {
			var map = new HashMap<String, Ty>();
			var i = 0;
			while (i < cls.typeParams.length && i < typeArgs.length) {
				map.set(cls.typeParams[i].name, typeArgs[i]);
				i = i + 1;
			}
			return Unifier.substituteByName(memberTy, map);
		}
		return memberTy;
	}

	function instantiateBuiltinMemberTy(ownerName:String, typeArgs:Array<Ty>, memberTy:Ty):Ty {
		var b = this.builtins.lookupType(ownerName);
		if (b == null || typeArgs.length == 0) {
			return memberTy;
		}
		var map = new HashMap<String, Ty>();
		var i = 0;
		while (i < b.typeParamNames.length && i < typeArgs.length) {
			map.set(b.typeParamNames[i], typeArgs[i]);
			i = i + 1;
		}
		return Unifier.substituteByName(memberTy, map);
	}

	function pushCtorArgs(clsName:String, typeArgs:Array<Ty>, args:Array<FnArg>, out:Array<Ty>):Void {
		var i = 0;
		while (i < args.length) {
			out.push(instantiateMemberTy(clsName, typeArgs, args[i].ty));
			i = i + 1;
		}
	}

	function appendCtorArgs(clsName:String, typeArgs:Array<Ty>, ctorTy:Ty, out:Array<Ty>):Bool {
		var ok = false;
		switch (TyUtil.followMono(ctorTy)) {
			case TyFn(args, _):
				pushCtorArgs(clsName, typeArgs, args, out);
				ok = true;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				ok = false;
		}
		return ok;
	}

	function lookupCtorArgTypes(clsName:String, typeArgs:Array<Ty>):Array<Ty> {
		var out:Array<Ty> = [];
		var cls = this.classesByName.get(clsName);
		if (cls != null && cls.ctor != null) {
			appendCtorArgs(clsName, typeArgs, cls.ctor.ty, out);
		}
		return out;
	}

	function lookupCtorArgOptionality(clsName:String):Array<Bool> {
		var out:Array<Bool> = [];
		var cls = this.classesByName.get(clsName);
		if (cls != null && cls.ctor != null) {
			switch (TyUtil.followMono(cls.ctor.ty)) {
				case TyFn(args, _):
					var i = 0;
					while (i < args.length) {
						out.push(args[i].isOptional);
						i = i + 1;
					}
				case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
					TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
					TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
					TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
			}
		}
		return out;
	}

	function resolveIndexType(targetTy:Ty):Ty {
		var res = this.scope.allocMono();
		switch (Unifier.unwrapNull(TyUtil.follow(targetTy))) {
			case TyClass(n, ps):
				res = ((n == "Array" || n == "haxe.ds.ReadOnlyArray" || n == "std.ReadOnlyArray" || n == "ReadOnlyArray") && ps.length == 1) ? ps[0] : this.scope.allocMono();
			case TyAbstract(n, ps, u):
				res = ((n == "Array" || n == "haxe.ds.ReadOnlyArray" || n == "std.ReadOnlyArray" || n == "ReadOnlyArray") && ps.length == 1) ? ps[0] : resolveIndexType(u);
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyInterface(_, _), TyEnum(_, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
				TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = this.scope.allocMono();
		}
		return res;
	}

	static function isIntervalExpr(expr:Expr):Bool {
		var res = false;
		switch (expr.kind) {
			case EBinOp(BOInterval, _, _): res = true;
			case _: res = false;
		}
		return res;
	}

	function resolveForElemType(iterAst:Expr, iterTy:Ty):Ty {
		if (isIntervalExpr(iterAst)) {
			return Ty.TyInt;
		}
		var res = this.scope.allocMono();
		switch (TyUtil.follow(iterTy)) {
			case TyClass(n, ps):
				if (n == "IntIterator") {
					res = Ty.TyInt;
				} else if ((n == "Array" || n == "haxe.ds.ReadOnlyArray" || n == "std.ReadOnlyArray" || n == "ReadOnlyArray") && ps.length == 1) {
					res = ps[0];
				} else {
					res = this.scope.allocMono();
				}
			case TyAbstract(n, ps, u):
				if ((n == "Array" || n == "haxe.ds.ReadOnlyArray" || n == "std.ReadOnlyArray" || n == "ReadOnlyArray") && ps.length == 1) {
					res = ps[0];
				} else {
					res = resolveForElemType(iterAst, u);
				}
			case TyNull(inner):
				res = resolveForElemType(iterAst, inner);
			case TyVoid, TyBool, TyInt, TyFloat, TyString,
				TyInterface(_, _), TyEnum(_, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
				TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = this.scope.allocMono();
		}
		return res;
	}

	function seedCoreEnums():Void {
		if (!this.enumsByName.exists("std.Result")) {
			var sp:Span = {fileIdx: 0, start: 0, end: 0, line: 1, col: 1};
			var tpT:TypeParamInfo = {name: "T", ownerId: 9001, constraints: []};
			var tpE:TypeParamInfo = {name: "E", ownerId: 9002, constraints: []};
			var tyT = Ty.TyParam(tpT);
			var tyE = Ty.TyParam(tpE);
			var resTy = Ty.TyEnum("std.Result", [tyT, tyE]);
			var okArg:TypedVar = {
				id: -1,
				name: "value",
				ty: tyT,
				isMutable: false,
				isInout: false,
				isCaptured: false,
				floatRole: FloatRole.FRNone,
				span: sp
			};
			var errArg:TypedVar = {
				id: -2,
				name: "error",
				ty: tyE,
				isMutable: false,
				isInout: false,
				isCaptured: false,
				floatRole: FloatRole.FRNone,
				span: sp
			};
			var okCtor:TypedEnumCtor = {
				name: "Ok",
				index: 0,
				args: [okArg],
				ty: Ty.TyFn([{name: "value", ty: tyT, isOptional: false}], resTy),
				declOrder: 0,
				span: sp
			};
			var errCtor:TypedEnumCtor = {
				name: "Err",
				index: 1,
				args: [errArg],
				ty: Ty.TyFn([{name: "error", ty: tyE, isOptional: false}], resTy),
				declOrder: 1,
				span: sp
			};
			var decl:TypedEnumDecl = {
				fullName: "std.Result",
				pack: ["std"],
				name: "Result",
				meta: [],
				reprRole: ReprRole.RREnum,
				capFlags: 0,
				isExtern: false,
				isPrivate: false,
				typeParams: [tpT, tpE],
				ctors: [okCtor, errCtor],
				declOrder: 0,
				span: sp
			};
			this.enumsByName.set("std.Result", decl);
		}
	}

	function isEnumCtorCallee(tCallee:TypedExpr):Bool {
		var res = false;
		switch (tCallee.kind) {
			case TField(recv, _, isStatic):
				if (isStatic) {
					switch (recv.kind) {
						case TTypeExpr(enumFull):
							res = this.enumsByName.exists(enumFull);
						case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _),
							TUnOp(_, _, _), TField(_, _, _), TCall(_, _), TNew(_, _, _),
							TFunction(_), TVar(_, _), TBlock(_), TIf(_, _, _),
							TWhile(_, _, _), TSwitch(_, _, _), TTry(_, _), TReturn(_),
							TBreak, TContinue, TThrow(_), TCast(_, _), TArrayDecl(_),
							TObjectDecl(_), TMeta(_, _), TEnumIndex(_),
							TEnumParameter(_, _, _, _):
							res = false;
					}
				}
			case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _),
				TUnOp(_, _, _), TCall(_, _), TNew(_, _, _), TFunction(_),
				TVar(_, _), TBlock(_), TIf(_, _, _), TWhile(_, _, _),
				TSwitch(_, _, _), TTry(_, _), TReturn(_), TBreak, TContinue,
				TThrow(_), TCast(_, _), TArrayDecl(_), TObjectDecl(_),
				TTypeExpr(_), TMeta(_, _), TEnumIndex(_),
				TEnumParameter(_, _, _, _):
				res = false;
		}
		return res;
	}

	function defaultArgSpecOfExpr(e:TypedExpr):Null<String> {
		return switch (e.kind) {
			case TConst(c):
				switch (c) {
					case TCInt(v): "int:" + Std.string(v);
					case TCFloat(v): "float:" + v;
					case TCString(s): "str:" + s;
					case TCBool(b): b ? "bool:true" : "bool:false";
					case TCNull: "null:";
					case TCThis, TCSuper: null;
				};
			case TUnOp(UONeg, false, inner):
				switch (inner.kind) {
					case TConst(c):
						switch (c) {
							case TCInt(v): "int:" + Std.string(-v);
							case TCFloat(v): "float:-" + v;
							case _: null;
						};
					case _: null;
				};
			case TField(target, fieldName, true):
				switch (TyUtil.follow(e.ty)) {
					case TyEnum(enumFullName, _):
						"enum:" + enumFullName + "." + fieldName;
					case _:
						switch (target.kind) {
							case TTypeExpr(clsFullName):
								var statField = lookupClassField(clsFullName, fieldName, true);
								if (statField != null && (statField.isInline || statField.isFinal) && statField.init != null) {
									defaultArgSpecOfExpr(statField.init);
								} else {
									null;
								}
							case _:
								null;
						}
				};
			case _: null;
		};
	}

	static function hasFieldMetaName(meta:Array<MetaEntry>, name:String):Bool {
		var i = 0;
		while (i < meta.length) {
			if (meta[i].name == name) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function unwrapNullTy(ty:Ty):Ty {
		var f = TyUtil.follow(ty);
		return switch (f) {
			case TyNull(inner): unwrapNullTy(inner);
			case _: f;
		};
	}

	function lookupEnumByTy(ty:Ty):Null<TypedEnumDecl> {
		var res:Null<TypedEnumDecl> = null;
		switch (TyUtil.follow(ty)) {
			case TyEnum(n, _): res = this.enumsByName.get(n);
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyAbstract(_, _, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
				TyMono(_), TyDynamic(_), TyTypeRef(_), TyError: res = null;
		}
		return res;
	}

	static function isStringTy(ty:Ty):Bool {
		var res = false;
		switch (TyUtil.follow(ty)) {
			case TyString: res = true;
			case TyVoid, TyBool, TyInt, TyFloat, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyFn(_, _), TyParam(_), TyMono(_), TyDynamic(_),
				TyTypeRef(_), TyError: res = false;
		}
		return res;
	}

	static function isFloatTy(ty:Ty):Bool {
		var res = false;
		switch (TyUtil.follow(ty)) {
			case TyFloat: res = true;
			case TyVoid, TyBool, TyInt, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyFn(_, _), TyParam(_), TyMono(_), TyDynamic(_),
				TyTypeRef(_), TyError: res = false;
		}
		return res;
	}

	static function isIntTy(ty:Ty):Bool {
		var res = false;
		switch (TyUtil.follow(ty)) {
			case TyInt: res = true;
			case TyVoid, TyBool, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyFn(_, _), TyParam(_), TyMono(_), TyDynamic(_),
				TyTypeRef(_), TyError: res = false;
		}
		return res;
	}
}
