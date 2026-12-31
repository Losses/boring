package beep;

import std.HashMap;
import std.Result;
import beep.Ast.ConstDecl;
import beep.Ast.EnumVariant;
import beep.Ast.Expr;
import beep.Ast.FieldDecl;
import beep.Ast.FieldInit;
import beep.Ast.FnBody;
import beep.Ast.ImportDecl;
import beep.Ast.ImportSymbol;
import beep.Ast.MapEntry;
import beep.Ast.MatchArm;
import beep.Ast.RaceArm;
import beep.Ast.ModuleDecl;
import beep.Ast.NamedOrPosArg;
import beep.Ast.Param;
import beep.Ast.Pattern;
import beep.Ast.RecordDecl;
import beep.Ast.Span;
import beep.Ast.Stmt;
import beep.Ast.StringPart;
import beep.Ast.TopDecl;
import beep.Ast.TypeExpr;
import beep.Ast.Visibility;

/**
 * Deterministic error kinds for Beep frontend symbol table construction and DAG gates.
 */
enum SymbolErrorKind {
	SEDuplicateModule;
	SEDuplicateSymbol;
	SEMissingModule;
	SEMissingSymbol;
	SEPrivateAccess;
	SECrossPackageCycle;
	SEConstCycle;
	SEUninitializedConst;
	SEInvalidModuleName;
}

typedef SymbolError = {
	kind:SymbolErrorKind,
	message:String,
	span:Span,
	cyclePath:Array<String>
}

enum SymbolKind {
	SKFn;
	SKRecord;
	SKEnum;
	SKInterface;
	SKTypeAlias;
	SKConst;
	SKLet;
	SKIsland;
	SKGraph;
	SKHostClass;
	SKHost;
	SKBudget;
	SKDomain;
	SKSlot;
	SKAdapter;
	SKPlugin;
}

typedef SymbolEntry = {
	name:String,
	qualifiedName:String,
	moduleName:String,
	packageName:String,
	kind:SymbolKind,
	vis:Visibility,
	decl:TopDecl,
	span:Span,
	isExtern:Bool
}

typedef FieldSymbol = {
	name:String,
	vis:Visibility,
	declOrder:Int,
	span:Span
}

typedef RecordSymbol = {
	ownerModule:String,
	ownerPackage:String,
	name:String,
	fields:HashMap<String, FieldSymbol>,
	fieldNames:Array<String>
}

typedef ModuleInput = {
	file:String,
	packageName:String,
	moduleName:String,
	ast:ModuleDecl
}

typedef ResolvedImport = {
	fromModule:String,
	fromPackage:String,
	targetModule:String,
	targetPackage:String,
	symbolName:String,
	localName:String,
	span:Span
}

typedef ModuleTable = {
	file:String,
	moduleName:String,
	packageName:String,
	ast:ModuleDecl,
	symbols:HashMap<String, SymbolEntry>,
	symbolOrder:Array<String>,
	records:HashMap<String, RecordSymbol>,
	imports:Array<ResolvedImport>,
	importedSymbols:HashMap<String, SymbolEntry>,
	importAliases:HashMap<String, String>
}

typedef ConstNode = {
	key:String,
	moduleName:String,
	packageName:String,
	name:String,
	decl:ConstDecl,
	deps:Array<String>
}

typedef SymbolTable = {
	modules:HashMap<String, ModuleTable>,
	moduleOrder:Array<String>,
	files:HashMap<String, String>,
	packages:HashMap<String, Array<String>>,
	packageOrder:Array<String>,
	consts:HashMap<String, ConstNode>,
	constOrder:Array<String>
}

/**
 * Frontend symbol table builder, intra-package mutual import resolver,
 * cross-package import DAG checker, and const compile-time initialization DAG checker.
 *
 * Pure typing-layer module: never imports Vm or BbcWriter.
 */
class TyperSymbols {
	public static function errorKindName(kind:SymbolErrorKind):String {
		return switch (kind) {
			case SEDuplicateModule: "SEDuplicateModule";
			case SEDuplicateSymbol: "SEDuplicateSymbol";
			case SEMissingModule: "SEMissingModule";
			case SEMissingSymbol: "SEMissingSymbol";
			case SEPrivateAccess: "SEPrivateAccess";
			case SECrossPackageCycle: "SECrossPackageCycle";
			case SEConstCycle: "SEConstCycle";
			case SEUninitializedConst: "SEUninitializedConst";
			case SEInvalidModuleName: "SEInvalidModuleName";
		};
	}

	public static function formatError(err:SymbolError):String {
		var base = errorKindName(err.kind) + ": " + err.message;
		if (err.cyclePath.length > 0) {
			base = base + " [" + err.cyclePath.join(" -> ") + "]";
		}
		return base;
	}

	static function makeErr(
		kind:SymbolErrorKind,
		message:String,
		span:Span,
		cyclePath:Array<String>
	):SymbolError {
		return {
			kind: kind,
			message: message,
			span: span,
			cyclePath: cyclePath
		};
	}

	static function emptySpan(file:String):Span {
		return {
			file: file,
			start: 0,
			end: 0,
			line: 1,
			col: 1
		};
	}

	static function sortStrings(arr:Array<String>):Void {
		var i = 1;
		while (i < arr.length) {
			var key = arr[i];
			var j = i - 1;
			while (j >= 0 && arr[j] > key) {
				arr[j + 1] = arr[j];
				j = j - 1;
			}
			arr[j + 1] = key;
			i = i + 1;
		}
	}

	static function addUnique(arr:Array<String>, item:String):Void {
		var i = 0;
		while (i < arr.length) {
			if (arr[i] == item) return;
			i = i + 1;
		}
		arr.push(item);
	}

	static function constKey(moduleName:String, name:String):String {
		return moduleName + "::" + name;
	}

	static function visAllowed(
		vis:Visibility,
		fromModule:String,
		fromPackage:String,
		targetModule:String,
		targetPackage:String
	):Bool {
		return switch (vis) {
			case VPrivate: fromModule == targetModule;
			case VPackage: fromPackage == targetPackage;
			case VPublic: true;
		};
	}

	static function isNullIdent(name:String):Bool {
		return name == "null";
	}

	static function registerDecl(
		mod:ModuleTable,
		d:TopDecl,
		isExtern:Bool,
		consts:HashMap<String, ConstNode>,
		errors:Array<SymbolError>,
		outerVis:Null<Visibility> = null
	):Void {
		switch (d) {
			case DExtern(ex):
				registerDecl(mod, ex.inner, true, consts, errors, ex.vis);
			case DFn(x):
				addSymbol(mod, x.name, SKFn, x.vis, d, x.span, isExtern, errors);
			case DRecord(x):
				if (addSymbol(mod, x.name, SKRecord, x.vis, d, x.span, isExtern, errors)) {
					registerRecordFields(mod, x, errors);
				}
			case DHostClass(x):
				if (addSymbol(mod, x.name, SKHostClass, x.vis, d, x.span, isExtern, errors)) {
					registerRecordFields(mod, x, errors);
				}
			case DEnum(x):
				addSymbol(mod, x.name, SKEnum, x.vis, d, x.span, isExtern, errors);
			case DInterface(x):
				addSymbol(mod, x.name, SKInterface, x.vis, d, x.span, isExtern, errors);
			case DTypeAlias(x):
				addSymbol(mod, x.name, SKTypeAlias, x.vis, d, x.span, isExtern, errors);
			case DConst(x):
				addSymbol(mod, x.name, SKConst, x.vis, d, x.span, isExtern, errors);
				var key = constKey(mod.moduleName, x.name);
				if (!consts.exists(key)) {
					consts.set(key, {
						key: key,
						moduleName: mod.moduleName,
						packageName: mod.packageName,
						name: x.name,
						decl: x,
						deps: []
					});
				}
			case DLet(x):
				addSymbol(mod, x.name, SKLet, x.vis, d, x.span, isExtern, errors);
			case DIsland(x):
				addSymbol(mod, x.name, SKIsland, x.vis, d, x.span, isExtern, errors);
			case DGraph(x):
				addSymbol(mod, x.name, SKGraph, x.vis, d, x.span, isExtern, errors);
			case DHost(x):
				addSymbol(mod, x.name, SKHost, x.vis, d, x.span, isExtern, errors);
			case DBudget(x):
				addSymbol(mod, x.name, SKBudget, x.vis, d, x.span, isExtern, errors);
			case DDomain(x):
				addSymbol(mod, x.name, SKDomain, outerVis != null ? outerVis : VPrivate, d, x.span, isExtern, errors);
			case DSlot(x):
				addSymbol(mod, x.name, SKSlot, outerVis != null ? outerVis : VPrivate, d, x.span, isExtern, errors);
			case DAdapter(x):
				addSymbol(mod, x.name, SKAdapter, outerVis != null ? outerVis : VPrivate, d, x.span, isExtern, errors);
			case DPlugin(x):
				addSymbol(mod, x.name, SKPlugin, outerVis != null ? outerVis : VPrivate, d, x.span, isExtern, errors);
			case DImpl(_):
				return;
			case DFrom(_):
				return;
			case DLoad(_):
				return;
			case DProject(_):
				return;
		}
	}

	static function addSymbol(
		mod:ModuleTable,
		name:String,
		kind:SymbolKind,
		vis:Visibility,
		decl:TopDecl,
		span:Span,
		isExtern:Bool,
		errors:Array<SymbolError>
	):Bool {
		if (mod.symbols.exists(name)) {
			errors.push(makeErr(
				SEDuplicateSymbol,
				"duplicate symbol '" + name + "' in module '" + mod.moduleName + "'",
				span,
				[]
			));
			return false;
		}
		var entry:SymbolEntry = {
			name: name,
			qualifiedName: mod.moduleName + "." + name,
			moduleName: mod.moduleName,
			packageName: mod.packageName,
			kind: kind,
			vis: vis,
			decl: decl,
			span: span,
			isExtern: isExtern
		};
		mod.symbols.set(name, entry);
		mod.symbolOrder.push(name);
		return true;
	}

	static function registerRecordFields(
		mod:ModuleTable,
		rec:RecordDecl,
		errors:Array<SymbolError>
	):Void {
		var fieldsMap = new HashMap<String, FieldSymbol>();
		var fieldNames:Array<String> = [];
		var i = 0;
		while (i < rec.fields.length) {
			var f:FieldDecl = rec.fields[i];
			if (fieldsMap.exists(f.name)) {
				errors.push(makeErr(
					SEDuplicateSymbol,
					"duplicate field '" + f.name + "' on record '" + rec.name + "' in module '" + mod.moduleName + "'",
					f.span,
					[]
				));
			} else {
				fieldsMap.set(f.name, {
					name: f.name,
					vis: f.vis,
					declOrder: f.declOrder,
					span: f.span
				});
				fieldNames.push(f.name);
			}
			i = i + 1;
		}
		mod.records.set(rec.name, {
			ownerModule: mod.moduleName,
			ownerPackage: mod.packageName,
			name: rec.name,
			fields: fieldsMap,
			fieldNames: fieldNames
		});
	}

	static function mkBuiltinRecord(name:String, fields:Array<FieldDecl>, sp:Span):TopDecl {
		return DExtern({
			vis: VPublic,
			attrs: [],
			inner: DRecord({
				vis: VPublic,
				attrs: [],
				name: name,
				typeParams: [],
				fields: fields,
				methods: [],
				span: sp
			}),
			span: sp
		});
	}

	static function mkBuiltinEnum(name:String, variants:Array<EnumVariant>, sp:Span):TopDecl {
		return DExtern({
			vis: VPublic,
			attrs: [],
			inner: DEnum({
				vis: VPublic,
				attrs: [],
				isOpen: false,
				name: name,
				typeParams: [],
				variants: variants,
				methods: [],
				span: sp
			}),
			span: sp
		});
	}

	static function mkBuiltinFn(name:String, params:Array<Param>, retTy:TypeExpr, sp:Span):TopDecl {
		return mkBuiltinFnGeneric(name, [], params, retTy, sp);
	}

	static function mkBuiltinFnGeneric(name:String, typeParams:Array<beep.Ast.GenericParam>, params:Array<Param>, retTy:TypeExpr, sp:Span):TopDecl {
		return DExtern({
			vis: VPublic,
			attrs: [],
			inner: DFn({
				vis: VPublic,
				attrs: [],
				effect: null,
				isFlow: false,
				isExtern: true,
				name: name,
				typeParams: typeParams,
				params: params,
				retType: retTy,
				fromParam: null,
				whereBounds: [],
				body: null,
				span: sp
			}),
			span: sp
		});
	}

	static function maybeSynthesizeBuiltinModule(
		modName:String,
		table:SymbolTable,
		packageNames:Array<String>,
		packageDeps:HashMap<String, Array<String>>,
		errors:Array<SymbolError>
	):Bool {
		if (table.modules.exists(modName)) return true;
		var sp = emptySpan("<builtin:" + modName + ">");
		var decls:Array<TopDecl> = [];
		if (modName == "std.decimal") {
			decls.push(mkBuiltinRecord("Decimal", [], sp));
			decls.push(mkBuiltinRecord("Dec", [], sp));
			decls.push(mkBuiltinEnum("RoundingMode", [
				{ attrs: [], name: "HalfUp", payload: PVUnit, declOrder: 0, span: sp },
				{ attrs: [], name: "HalfEven", payload: PVUnit, declOrder: 1, span: sp },
				{ attrs: [], name: "Down", payload: PVUnit, declOrder: 2, span: sp },
				{ attrs: [], name: "Up", payload: PVUnit, declOrder: 3, span: sp },
				{ attrs: [], name: "Floor", payload: PVUnit, declOrder: 4, span: sp },
				{ attrs: [], name: "Ceiling", payload: PVUnit, declOrder: 5, span: sp }
			], sp));
		} else if (modName == "std.arith") {
			decls.push(mkBuiltinEnum("ArithErr", [
				{ attrs: [], name: "Overflow", payload: PVUnit, declOrder: 0, span: sp },
				{ attrs: [], name: "DivByZero", payload: PVUnit, declOrder: 1, span: sp }
			], sp));
		} else if (modName == "std.typed") {
			decls.push(mkBuiltinRecord("Float32Array", [], sp));
			decls.push(mkBuiltinRecord("Int32Array", [], sp));
			decls.push(mkBuiltinRecord("UInt8Array", [], sp));
			decls.push(mkBuiltinRecord("Float64Array", [], sp));
		} else if (modName == "std.text") {
			decls.push(mkBuiltinFn("split", [
				{ isSelf: false, isMut: false, isInout: false, name: "s", ty: TyNamed(["String"], [], sp), defaultExpr: null, span: sp },
				{ isSelf: false, isMut: false, isInout: false, name: "sep", ty: TyNamed(["String"], [], sp), defaultExpr: null, span: sp }
			], TyNamed(["Array"], [TyNamed(["String"], [], sp)], sp), sp));
			decls.push(mkBuiltinFn("isEmpty", [
				{ isSelf: false, isMut: false, isInout: false, name: "s", ty: TyNamed(["String"], [], sp), defaultExpr: null, span: sp }
			], TyNamed(["Bool"], [], sp), sp));
			decls.push(mkBuiltinFn("stripPrefix", [
				{ isSelf: false, isMut: false, isInout: false, name: "s", ty: TyNamed(["String"], [], sp), defaultExpr: null, span: sp },
				{ isSelf: false, isMut: false, isInout: false, name: "prefix", ty: TyNamed(["String"], [], sp), defaultExpr: null, span: sp }
			], TyNamed(["Option"], [TyNamed(["String"], [], sp)], sp), sp));
		} else if (modName == "std.sys") {
			decls.push(mkBuiltinRecord("Fs", [], sp));
			decls.push(mkBuiltinEnum("FsError", [
				{ attrs: [], name: "NotFound", payload: PVTuple([TyNamed(["String"], [], sp)]), declOrder: 0, span: sp },
				{ attrs: [], name: "Io", payload: PVTuple([TyNamed(["String"], [], sp)]), declOrder: 1, span: sp }
			], sp));
			decls.push(mkBuiltinRecord("Clock", [], sp));
			decls.push(mkBuiltinRecord("Path", [], sp));
			decls.push(mkBuiltinRecord("Instant", [
				{ vis: VPublic, attrs: [], name: "ns", ty: TyNamed(["Int64"], [], sp), defaultExpr: null, declOrder: 0, span: sp }
			], sp));
			decls.push(mkBuiltinRecord("Duration", [
				{ vis: VPublic, attrs: [], name: "ns", ty: TyNamed(["Int64"], [], sp), defaultExpr: null, declOrder: 0, span: sp }
			], sp));
		} else if (modName == "std.crypto") {
			maybeSynthesizeBuiltinModule("std.bytes", table, packageNames, packageDeps, errors);
			decls.push(mkBuiltinFn("sha256First16", [
				{ isSelf: false, isMut: false, isInout: false, name: "a", ty: TyNamed(["BytesView"], [], sp), defaultExpr: null, span: sp }
			], TyNamed(["Bytes"], [], sp), sp));
			decls.push(mkBuiltinFn("sha256First16Pair", [
				{ isSelf: false, isMut: false, isInout: false, name: "a", ty: TyNamed(["BytesView"], [], sp), defaultExpr: null, span: sp },
				{ isSelf: false, isMut: false, isInout: false, name: "b", ty: TyNamed(["BytesView"], [], sp), defaultExpr: null, span: sp }
			], TyNamed(["Bytes"], [], sp), sp));
			decls.push(mkBuiltinFn("sha256First16Triple", [
				{ isSelf: false, isMut: false, isInout: false, name: "a", ty: TyNamed(["BytesView"], [], sp), defaultExpr: null, span: sp },
				{ isSelf: false, isMut: false, isInout: false, name: "b", ty: TyNamed(["BytesView"], [], sp), defaultExpr: null, span: sp },
				{ isSelf: false, isMut: false, isInout: false, name: "c", ty: TyNamed(["BytesView"], [], sp), defaultExpr: null, span: sp }
			], TyNamed(["Bytes"], [], sp), sp));
		} else if (modName == "beep.vm") {
			decls.push(mkBuiltinRecord("BeepVm", [], sp));
			decls.push(mkBuiltinRecord("CompiledModule", [], sp));
			decls.push(mkBuiltinRecord("VmFuel", [], sp));
			decls.push(mkBuiltinEnum("VmError", [
				{ attrs: [], name: "Trap", payload: PVTuple([TyNamed(["String"], [], sp)]), declOrder: 0, span: sp },
				{ attrs: [], name: "OutOfFuel", payload: PVUnit, declOrder: 1, span: sp }
			], sp));
		} else if (modName == "std.json") {
			decls.push(mkBuiltinEnum("JsonError", [
				{ attrs: [], name: "Invalid", payload: PVTuple([TyNamed(["String"], [], sp)]), declOrder: 0, span: sp },
				{ attrs: [], name: "InvalidJson", payload: PVTuple([TyNamed(["String"], [], sp)]), declOrder: 1, span: sp },
				{ attrs: [], name: "TypeMismatch", payload: PVTuple([TyNamed(["String"], [], sp)]), declOrder: 2, span: sp },
				{ attrs: [], name: "DepthExceeded", payload: PVUnit, declOrder: 3, span: sp }
			], sp));
			decls.push(mkBuiltinFn("parseJsonStrict", [
				{ name: "raw", ty: TyNamed(["String"], [], sp), isInout: false, isMut: false, isSelf: false, defaultExpr: null, span: sp },
				{ name: "maxDepth", ty: TyNamed(["Int"], [], sp), isInout: false, isMut: false, isSelf: false, defaultExpr: null, span: sp }
			], TyNamed(["Result"], [TyNamed(["String"], [], sp), TyNamed(["JsonError"], [], sp)], sp), sp));
			decls.push(mkBuiltinFnGeneric("decodeAs", [
				{ name: "T", bounds: [TyNamed(["Codec"], [], sp)], defaultType: null, span: sp }
			], [
				{ name: "doc", ty: TyNamed(["String"], [], sp), isInout: false, isMut: false, isSelf: false, defaultExpr: null, span: sp }
			], TyNamed(["Result"], [TyNamed(["T"], [], sp), TyNamed(["JsonError"], [], sp)], sp), sp));
		} else if (modName == "std.bytes") {
			decls.push(mkBuiltinRecord("Bytes", [], sp));
			decls.push(mkBuiltinRecord("BytesView", [], sp));
			decls.push(mkBuiltinRecord("Buffer", [], sp));
			decls.push(mkBuiltinRecord("ByteReader", [], sp));
			decls.push(mkBuiltinRecord("ByteWriter", [], sp));
			decls.push(mkBuiltinEnum("ReadError", [
				{ attrs: [], name: "Truncated", payload: PVTuple([TyNamed(["Int"], [], sp), TyNamed(["Int"], [], sp)]), declOrder: 0, span: sp },
				{ attrs: [], name: "BadUtf8", payload: PVTuple([TyNamed(["Int"], [], sp)]), declOrder: 1, span: sp }
			], sp));
		} else if (modName == "std.unicode") {
			decls.push(mkBuiltinRecord("CodePoint", [
				{ vis: VPublic, attrs: [], name: "value", ty: TyNamed(["UInt32"], [], sp), defaultExpr: null, declOrder: 0, span: sp }
			], sp));
			decls.push(mkBuiltinRecord("Utf16Offset", [], sp));
		} else {
			return false;
		}
		var imports:Array<ImportDecl> = [];
		if (modName == "std.crypto") {
			imports.push({
				vis: VPrivate,
				path: ["std", "bytes"],
				symbols: [
					{ name: "Bytes", alias: null, span: sp },
					{ name: "BytesView", alias: null, span: sp }
				],
				alias: null,
				span: sp
			});
		}
		var ast:ModuleDecl = {
			name: modName.split("."),
			imports: imports,
			decls: decls,
			span: sp
		};
		var modTable:ModuleTable = {
			file: sp.file,
			moduleName: modName,
			packageName: "std",
			ast: ast,
			symbols: new HashMap<String, SymbolEntry>(),
			symbolOrder: [],
			records: new HashMap<String, RecordSymbol>(),
			imports: [],
			importedSymbols: new HashMap<String, SymbolEntry>(),
			importAliases: new HashMap<String, String>()
		};
		table.files.set(sp.file, modName);
		table.modules.set(modName, modTable);
		table.moduleOrder.push(modName);
		if (!table.packages.exists("std")) {
			table.packages.set("std", []);
			packageNames.push("std");
			packageDeps.set("std", []);
		}
		var pkgMods = table.packages.get("std");
		if (pkgMods != null) pkgMods.push(modName);
		var j = 0;
		while (j < decls.length) {
			registerDecl(modTable, decls[j], true, table.consts, errors);
			j = j + 1;
		}
		return true;
	}

	static function resolveImports(
		mod:ModuleTable,
		table:SymbolTable,
		packageDeps:HashMap<String, Array<String>>,
		errors:Array<SymbolError>
	):Void {
		var i = 0;
		while (i < mod.ast.imports.length) {
			var imp:ImportDecl = mod.ast.imports[i];
			var targetName = imp.path.join(".");
			if (!table.modules.exists(targetName)) {
				errors.push(makeErr(
					SEMissingModule,
					"module '" + targetName + "' imported by '" + mod.moduleName + "' not found",
					imp.span,
					[]
				));
				i = i + 1;
				continue;
			}
			var targetMod = table.modules.get(targetName);
			if (targetMod == null) {
				i = i + 1;
				continue;
			}

			if (mod.packageName != targetMod.packageName) {
				var deps = packageDeps.get(mod.packageName);
				if (deps == null) {
					deps = [];
					packageDeps.set(mod.packageName, deps);
				}
				addUnique(deps, targetMod.packageName);
			}

			if (imp.symbols == null) {
				var localAlias = imp.alias != null ? imp.alias : imp.path[imp.path.length - 1];
				if (localAlias != null && localAlias.length > 0) {
					if (mod.importAliases.exists(localAlias)
						|| mod.symbols.exists(localAlias)
						|| mod.importedSymbols.exists(localAlias)) {
						errors.push(makeErr(
							SEDuplicateSymbol,
							"import alias '" + localAlias + "' conflicts with existing binding in module '" + mod.moduleName + "'",
							imp.span,
							[]
						));
						i = i + 1;
						continue;
					}
					mod.importAliases.set(localAlias, targetMod.moduleName);
				}
				mod.imports.push({
					fromModule: mod.moduleName,
					fromPackage: mod.packageName,
					targetModule: targetMod.moduleName,
					targetPackage: targetMod.packageName,
					symbolName: "",
					localName: localAlias != null ? localAlias : targetMod.moduleName,
					span: imp.span
				});
			} else {
				var syms:Array<ImportSymbol> = imp.symbols;
				var j = 0;
				while (j < syms.length) {
					var sym = syms[j];
					if (!targetMod.symbols.exists(sym.name)) {
						errors.push(makeErr(
							SEMissingSymbol,
							"symbol '" + sym.name + "' not found in module '" + targetMod.moduleName + "'",
							sym.span,
							[]
						));
						j = j + 1;
						continue;
					}
					var entry = targetMod.symbols.get(sym.name);
					if (entry == null) {
						j = j + 1;
						continue;
					}
					if (!visAllowed(entry.vis, mod.moduleName, mod.packageName, targetMod.moduleName, targetMod.packageName)) {
						errors.push(makeErr(
							SEPrivateAccess,
							"cannot import non-visible symbol '" + sym.name + "' from module '" + targetMod.moduleName + "' into '" + mod.moduleName + "'",
							sym.span,
							[]
						));
						j = j + 1;
						continue;
					}
					var localName = sym.alias != null ? sym.alias : sym.name;
					if (mod.importedSymbols.exists(localName)
						|| mod.symbols.exists(localName)
						|| mod.importAliases.exists(localName)) {
						errors.push(makeErr(
							SEDuplicateSymbol,
							"imported symbol '" + localName + "' conflicts with existing binding in module '" + mod.moduleName + "'",
							sym.span,
							[]
						));
						j = j + 1;
						continue;
					}
					mod.importedSymbols.set(localName, entry);
					mod.imports.push({
						fromModule: mod.moduleName,
						fromPackage: mod.packageName,
						targetModule: targetMod.moduleName,
						targetPackage: targetMod.packageName,
						symbolName: sym.name,
						localName: localName,
						span: sym.span
					});
					j = j + 1;
				}
			}
			i = i + 1;
		}
	}

	static function extractCyclePath(stack:Array<String>, target:String):Array<String> {
		var path:Array<String> = [];
		var found = false;
		var i = 0;
		while (i < stack.length) {
			if (!found && stack[i] == target) {
				found = true;
			}
			if (found) {
				path.push(stack[i]);
			}
			i = i + 1;
		}
		path.push(target);
		return path;
	}

	static function dfsTopo(
		node:String,
		graph:HashMap<String, Array<String>>,
		state:HashMap<String, Int>,
		stack:Array<String>,
		order:Array<String>,
		cycleErrKind:SymbolErrorKind,
		cycleLabel:String,
		span:Span,
		errors:Array<SymbolError>
	):Void {
		state.set(node, 1);
		stack.push(node);
		var deps = graph.get(node);
		if (deps != null) {
			var sortedDeps = deps.copy();
			sortStrings(sortedDeps);
			var i = 0;
			while (i < sortedDeps.length) {
				var dep = sortedDeps[i];
				var st = state.exists(dep) ? state.get(dep) : 0;
				if (st == 1) {
					var cyclePath = extractCyclePath(stack, dep);
					errors.push(makeErr(
						cycleErrKind,
						cycleLabel + " cycle detected: " + cyclePath.join(" -> "),
						span,
						cyclePath
					));
				} else if (st == 0 || st == null) {
					if (graph.exists(dep)) {
						dfsTopo(dep, graph, state, stack, order, cycleErrKind, cycleLabel, span, errors);
					}
				}
				i = i + 1;
			}
		}
		stack.pop();
		state.set(node, 2);
		order.push(node);
	}

	static function topoSortGraph(
		nodes:Array<String>,
		graph:HashMap<String, Array<String>>,
		cycleErrKind:SymbolErrorKind,
		cycleLabel:String,
		span:Span,
		errors:Array<SymbolError>
	):Array<String> {
		var sorted = nodes.copy();
		sortStrings(sorted);
		var state = new HashMap<String, Int>();
		var stack:Array<String> = [];
		var order:Array<String> = [];
		var i = 0;
		while (i < sorted.length) {
			var n = sorted[i];
			var st = state.exists(n) ? state.get(n) : 0;
			if (st == 0 || st == null) {
				dfsTopo(n, graph, state, stack, order, cycleErrKind, cycleLabel, span, errors);
			}
			i = i + 1;
		}
		return order;
	}

	static function isShadowed(shadowed:Array<String>, name:String):Bool {
		var i = 0;
		while (i < shadowed.length) {
			if (shadowed[i] == name) return true;
			i = i + 1;
		}
		return false;
	}

	static function cloneShadowed(shadowed:Array<String>):Array<String> {
		return shadowed.copy();
	}

	static function addShadowName(shadowed:Array<String>, name:String):Void {
		if (name.length > 0 && name != "_") {
			addUnique(shadowed, name);
		}
	}

	static function collectPatternBindings(pat:Pattern, out:Array<String>):Void {
		switch (pat) {
			case PWildcard(_), PLit(_, _):
				return;
			case PIdent(name, _):
				if (name != "true" && name != "false" && name != "null" && name != "_") {
					addShadowName(out, name);
				}
			case PTuple(items, _):
				var i = 0;
				while (i < items.length) {
					collectPatternBindings(items[i], out);
					i = i + 1;
				}
			case PVariant(_, args, named, _):
				var i = 0;
				while (i < args.length) {
					collectPatternBindings(args[i], out);
					i = i + 1;
				}
				var j = 0;
				while (j < named.length) {
					var nf = named[j];
					if (nf.pat != null) {
						collectPatternBindings(nf.pat, out);
					} else {
						addShadowName(out, nf.name);
					}
					j = j + 1;
				}
			case PRecord(_, fields, _, _):
				var i = 0;
				while (i < fields.length) {
					var rf = fields[i];
					if (rf.pat != null) {
						collectPatternBindings(rf.pat, out);
					} else {
						addShadowName(out, rf.name);
					}
					i = i + 1;
				}
			case POr(left, right, _):
				collectPatternBindings(left, out);
				collectPatternBindings(right, out);
		}
	}

	static function collectFnEntryDeps(
		targetModName:String,
		fnName:String,
		table:SymbolTable,
		deps:Array<String>,
		errors:Array<SymbolError>,
		visitedFns:HashMap<String, Bool>
	):Void {
		var fnKey = targetModName + "::fn::" + fnName;
		if (visitedFns.exists(fnKey)) {
			return;
		}
		visitedFns.set(fnKey, true);
		var targetMod = table.modules.get(targetModName);
		if (targetMod == null) {
			return;
		}
		var entry = targetMod.symbols.get(fnName);
		if (entry == null) {
			return;
		}
		var fnDecl:Null<beep.Ast.FnDecl> = switch (entry.decl) {
			case DFn(x): x;
			case DExtern(ex):
				switch (ex.inner) {
					case DFn(x): x;
					default: null;
				}
			default: null;
		};
		if (fnDecl == null || fnDecl.body == null) {
			return;
		}
		var fnScope:Array<String> = [];
		var i = 0;
		while (i < fnDecl.params.length) {
			addShadowName(fnScope, fnDecl.params[i].name);
			i = i + 1;
		}
		collectFnBodyDeps(fnDecl.body, targetMod, table, deps, fnScope, errors, visitedFns);
	}

	static function collectConstRef(
		name:String,
		span:Span,
		mod:ModuleTable,
		table:SymbolTable,
		deps:Array<String>,
		shadowed:Array<String>,
		errors:Array<SymbolError>,
		visitedFns:HashMap<String, Bool>
	):Void {
		if (isShadowed(shadowed, name)) {
			return;
		}
		if (isNullIdent(name)) {
			errors.push(makeErr(
				SEUninitializedConst,
				"null or uninitialized reference in const initializer inside module '" + mod.moduleName + "'",
				span,
				[]
			));
			return;
		}
		var localKey = constKey(mod.moduleName, name);
		if (table.consts.exists(localKey)) {
			addUnique(deps, localKey);
			return;
		}
		if (mod.symbols.exists(name)) {
			var localEntry = mod.symbols.get(name);
			if (localEntry != null) {
				switch (localEntry.kind) {
					case SKFn:
						var fnMod = localEntry.moduleName;
						var fnNm = localEntry.name;
						collectFnEntryDeps(fnMod, fnNm, table, deps, errors, visitedFns);
						return;
					case SKConst, SKRecord, SKEnum, SKInterface, SKTypeAlias, SKLet, SKIsland, SKGraph, SKHostClass, SKHost, SKBudget, SKDomain, SKSlot, SKAdapter, SKPlugin:
				}
			}
		}
		if (mod.importedSymbols.exists(name)) {
			var entry = mod.importedSymbols.get(name);
			if (entry != null) {
				switch (entry.kind) {
					case SKConst:
						var targetKey = constKey(entry.moduleName, entry.name);
						addUnique(deps, targetKey);
					case SKFn:
						var fnMod = entry.moduleName;
						var fnNm = entry.name;
						collectFnEntryDeps(fnMod, fnNm, table, deps, errors, visitedFns);
					case SKRecord, SKEnum, SKInterface, SKTypeAlias, SKLet, SKIsland, SKGraph, SKHostClass, SKHost, SKBudget, SKDomain, SKSlot, SKAdapter, SKPlugin:
						return;
				}
			}
		}
	}

	static function collectFieldConstRef(
		obj:Expr,
		field:String,
		span:Span,
		mod:ModuleTable,
		table:SymbolTable,
		deps:Array<String>,
		shadowed:Array<String>,
		errors:Array<SymbolError>,
		visitedFns:HashMap<String, Bool>
	):Void {
		switch (obj) {
			case EIdent(alias, _):
				if (isShadowed(shadowed, alias)) {
					return;
				}
				var pendingFnMod:Null<String> = null;
				var pendingFnNm:Null<String> = null;
				if (mod.importAliases.exists(alias)) {
					var targetModName = mod.importAliases.get(alias);
					if (targetModName != null && table.modules.exists(targetModName)) {
						var targetMod = table.modules.get(targetModName);
						if (targetMod != null) {
							if (!targetMod.symbols.exists(field)) {
								errors.push(makeErr(
									SEMissingSymbol,
									"const reference '" + alias + "." + field + "' not found in module '" + targetModName + "'",
									span,
									[]
								));
								return;
							}
							var entry = targetMod.symbols.get(field);
							if (entry == null) return;
							if (!visAllowed(entry.vis, mod.moduleName, mod.packageName, targetMod.moduleName, targetMod.packageName)) {
								errors.push(makeErr(
									SEPrivateAccess,
									"cannot access non-visible symbol '" + field + "' in module '" + targetModName + "' from '" + mod.moduleName + "'",
									span,
									[]
								));
								return;
							}
							switch (entry.kind) {
								case SKConst:
									addUnique(deps, constKey(targetModName, field));
									return;
								case SKFn:
									pendingFnMod = entry.moduleName;
									pendingFnNm = entry.name;
								case SKRecord, SKEnum, SKInterface, SKTypeAlias, SKLet, SKIsland, SKGraph, SKHostClass, SKHost, SKBudget, SKDomain, SKSlot, SKAdapter, SKPlugin:
									return;
							}
						}
					}
				}
				if (pendingFnMod != null && pendingFnNm != null) {
					collectFnEntryDeps(pendingFnMod, pendingFnNm, table, deps, errors, visitedFns);
					return;
				}
				collectExprDeps(obj, mod, table, deps, shadowed, errors, visitedFns);
			case EInt(_, _, _), EFloat(_, _, _), EBool(_, _), EString(_, _, _), EBytes(_, _), EInterpString(_, _),
				EChar(_, _), EUnit(_), ESpecial(_, _), EField(_, _, _), EIndex(_, _, _),
				ECall(_, _, _, _), EUnary(_, _, _), EBinary(_, _, _, _), ETry(_, _), EAwait(_, _),
				EBlock(_, _, _), EIf(_, _, _, _), EMatch(_, _, _), ERace(_, _), EClosure(_, _, _, _, _),
				ERecordInit(_, _, _), EArray(_, _), ETuple(_, _), EMap(_, _), EReturn(_, _),
				EBreak(_, _), EContinue(_), EAs(_, _, _), EFlowBlock(_, _, _, _), ESpawn(_, _),
				ECancelFlow(_, _), EJoin(_, _):
				collectExprDeps(obj, mod, table, deps, shadowed, errors, visitedFns);
		}
	}

	static function collectFnBodyDeps(
		body:FnBody,
		mod:ModuleTable,
		table:SymbolTable,
		deps:Array<String>,
		shadowed:Array<String>,
		errors:Array<SymbolError>,
		visitedFns:HashMap<String, Bool>
	):Void {
		switch (body) {
			case FBlock(stmts):
				collectStmtsDeps(stmts, mod, table, deps, cloneShadowed(shadowed), errors, visitedFns);
			case FExpr(ex):
				collectExprDeps(ex, mod, table, deps, shadowed, errors, visitedFns);
		}
	}

	static function collectStmtsDeps(
		stmts:Array<Stmt>,
		mod:ModuleTable,
		table:SymbolTable,
		deps:Array<String>,
		shadowed:Array<String>,
		errors:Array<SymbolError>,
		visitedFns:HashMap<String, Bool>
	):Void {
		var scope = cloneShadowed(shadowed);
		var i = 0;
		while (i < stmts.length) {
			collectStmtDeps(stmts[i], mod, table, deps, scope, errors, visitedFns);
			i = i + 1;
		}
	}

	static function collectStmtDeps(
		s:Stmt,
		mod:ModuleTable,
		table:SymbolTable,
		deps:Array<String>,
		shadowed:Array<String>,
		errors:Array<SymbolError>,
		visitedFns:HashMap<String, Bool>
	):Void {
		switch (s) {
			case SLet(pat, _, init, elseBlock, _):
				collectExprDeps(init, mod, table, deps, shadowed, errors, visitedFns);
				if (elseBlock != null) collectStmtsDeps(elseBlock, mod, table, deps, cloneShadowed(shadowed), errors, visitedFns);
				collectPatternBindings(pat, shadowed);
			case SVar(name, _, init, _):
				collectExprDeps(init, mod, table, deps, shadowed, errors, visitedFns);
				addShadowName(shadowed, name);
			case SAssign(target, _, value, _):
				collectExprDeps(target, mod, table, deps, shadowed, errors, visitedFns);
				collectExprDeps(value, mod, table, deps, shadowed, errors, visitedFns);
			case SExpr(ex, _):
				collectExprDeps(ex, mod, table, deps, shadowed, errors, visitedFns);
			case SReturn(value, _):
				if (value != null) collectExprDeps(value, mod, table, deps, shadowed, errors, visitedFns);
			case SBreak(value, _):
				if (value != null) collectExprDeps(value, mod, table, deps, shadowed, errors, visitedFns);
			case SContinue(_):
				return;
			case SDefer(inner, _):
				collectStmtDeps(inner, mod, table, deps, cloneShadowed(shadowed), errors, visitedFns);
			case SFor(pat, iter, body, _):
				collectExprDeps(iter, mod, table, deps, shadowed, errors, visitedFns);
				var loopScope = cloneShadowed(shadowed);
				collectPatternBindings(pat, loopScope);
				collectStmtsDeps(body, mod, table, deps, loopScope, errors, visitedFns);
			case SWhile(cond, body, _):
				collectExprDeps(cond, mod, table, deps, shadowed, errors, visitedFns);
				collectStmtsDeps(body, mod, table, deps, cloneShadowed(shadowed), errors, visitedFns);
			case SLoop(body, _):
				collectStmtsDeps(body, mod, table, deps, cloneShadowed(shadowed), errors, visitedFns);
			case SCheckpoint(label, _):
				collectExprDeps(label, mod, table, deps, shadowed, errors, visitedFns);
			case SEmit(port, value, _):
				collectExprDeps(port, mod, table, deps, shadowed, errors, visitedFns);
				collectExprDeps(value, mod, table, deps, shadowed, errors, visitedFns);
		}
	}

	static function collectExprDeps(
		e:Expr,
		mod:ModuleTable,
		table:SymbolTable,
		deps:Array<String>,
		shadowed:Array<String>,
		errors:Array<SymbolError>,
		visitedFns:HashMap<String, Bool>
	):Void {
		switch (e) {
			case EInt(_, _, _), EFloat(_, _, _), EBool(_, _), EString(_, _, _), EBytes(_, _), EChar(_, _), EUnit(_), EContinue(_):
				return;
			case EInterpString(parts, _):
				var i = 0;
				while (i < parts.length) {
					switch (parts[i]) {
						case SPLit(_):
						case SPExpr(ex):
							collectExprDeps(ex, mod, table, deps, shadowed, errors, visitedFns);
					}
					i = i + 1;
				}
			case EIdent(name, span):
				collectConstRef(name, span, mod, table, deps, shadowed, errors, visitedFns);
			case ESpecial(name, span):
				if (isNullIdent(name)) {
					errors.push(makeErr(
						SEUninitializedConst,
						"null or uninitialized reference in const initializer inside module '" + mod.moduleName + "'",
						span,
						[]
					));
				}
			case EField(obj, field, span):
				collectFieldConstRef(obj, field, span, mod, table, deps, shadowed, errors, visitedFns);
			case EIndex(obj, idx, _):
				collectExprDeps(obj, mod, table, deps, shadowed, errors, visitedFns);
				collectExprDeps(idx, mod, table, deps, shadowed, errors, visitedFns);
			case ECall(callee, _, args, _):
				collectExprDeps(callee, mod, table, deps, shadowed, errors, visitedFns);
				var i = 0;
				while (i < args.length) {
					var a:NamedOrPosArg = args[i];
					collectExprDeps(a.value, mod, table, deps, shadowed, errors, visitedFns);
					i = i + 1;
				}
			case EUnary(_, operand, _):
				collectExprDeps(operand, mod, table, deps, shadowed, errors, visitedFns);
			case EBinary(_, left, right, _):
				collectExprDeps(left, mod, table, deps, shadowed, errors, visitedFns);
				collectExprDeps(right, mod, table, deps, shadowed, errors, visitedFns);
			case ETry(operand, _):
				collectExprDeps(operand, mod, table, deps, shadowed, errors, visitedFns);
			case EAwait(operand, _):
				collectExprDeps(operand, mod, table, deps, shadowed, errors, visitedFns);
			case EBlock(stmts, tail, _):
				var blockScope = cloneShadowed(shadowed);
				var i = 0;
				while (i < stmts.length) {
					collectStmtDeps(stmts[i], mod, table, deps, blockScope, errors, visitedFns);
					i = i + 1;
				}
				if (tail != null) collectExprDeps(tail, mod, table, deps, blockScope, errors, visitedFns);
			case EIf(cond, thenBranch, elseBranch, _):
				collectExprDeps(cond, mod, table, deps, shadowed, errors, visitedFns);
				collectStmtsDeps(thenBranch, mod, table, deps, cloneShadowed(shadowed), errors, visitedFns);
				if (elseBranch != null) collectExprDeps(elseBranch, mod, table, deps, cloneShadowed(shadowed), errors, visitedFns);
			case EMatch(scrutinee, arms, _):
				collectExprDeps(scrutinee, mod, table, deps, shadowed, errors, visitedFns);
				var i = 0;
				while (i < arms.length) {
					var arm:MatchArm = arms[i];
					var armScope = cloneShadowed(shadowed);
					collectPatternBindings(arm.pattern, armScope);
					if (arm.guard != null) collectExprDeps(arm.guard, mod, table, deps, armScope, errors, visitedFns);
					collectExprDeps(arm.body, mod, table, deps, armScope, errors, visitedFns);
					i = i + 1;
				}
			case ERace(arms, _):
				var i = 0;
				while (i < arms.length) {
					var arm:RaceArm = arms[i];
					if (arm.awaitExpr != null) collectExprDeps(arm.awaitExpr, mod, table, deps, shadowed, errors, visitedFns);
					var armScope = cloneShadowed(shadowed);
					collectPatternBindings(arm.pattern, armScope);
					if (arm.guard != null) collectExprDeps(arm.guard, mod, table, deps, armScope, errors, visitedFns);
					collectExprDeps(arm.body, mod, table, deps, armScope, errors, visitedFns);
					i = i + 1;
				}
			case EClosure(params, _, _, body, _):
				var fnScope = cloneShadowed(shadowed);
				var i = 0;
				while (i < params.length) {
					addShadowName(fnScope, params[i].name);
					i = i + 1;
				}
				collectFnBodyDeps(body, mod, table, deps, fnScope, errors, visitedFns);
			case ERecordInit(_, fields, _):
				var i = 0;
				while (i < fields.length) {
					var fi:FieldInit = fields[i];
					collectExprDeps(fi.value, mod, table, deps, shadowed, errors, visitedFns);
					i = i + 1;
				}
			case EArray(items, _):
				var i = 0;
				while (i < items.length) {
					collectExprDeps(items[i], mod, table, deps, shadowed, errors, visitedFns);
					i = i + 1;
				}
			case ETuple(items, _):
				var i = 0;
				while (i < items.length) {
					collectExprDeps(items[i], mod, table, deps, shadowed, errors, visitedFns);
					i = i + 1;
				}
			case EMap(entries, _):
				var i = 0;
				while (i < entries.length) {
					var entry:MapEntry = entries[i];
					collectExprDeps(entry.key, mod, table, deps, shadowed, errors, visitedFns);
					collectExprDeps(entry.value, mod, table, deps, shadowed, errors, visitedFns);
					i = i + 1;
				}
			case EReturn(value, _):
				if (value != null) collectExprDeps(value, mod, table, deps, shadowed, errors, visitedFns);
			case EBreak(value, _):
				if (value != null) collectExprDeps(value, mod, table, deps, shadowed, errors, visitedFns);
			case EAs(inner, _, _):
				collectExprDeps(inner, mod, table, deps, shadowed, errors, visitedFns);
			case EFlowBlock(_, _, body, _):
				collectStmtsDeps(body, mod, table, deps, cloneShadowed(shadowed), errors, visitedFns);
			case ESpawn(target, _):
				collectExprDeps(target, mod, table, deps, shadowed, errors, visitedFns);
			case ECancelFlow(_, _):
				return;
			case EJoin(handle, _):
				collectExprDeps(handle, mod, table, deps, shadowed, errors, visitedFns);
		}
	}

	/**
	 * Build deterministic module/package symbol tables with:
	 *  - 1 file = 1 module enforcement
	 *  - Two-pass declaration registration supporting intra-package mutual imports
	 *  - Strict cross-package import DAG checking
	 *  - Strict const compile-time initialization DAG checking
	 */
	public static function build(inputs:Array<ModuleInput>):Result<SymbolTable, Array<SymbolError>> {
		var errors:Array<SymbolError> = [];
		var table:SymbolTable = {
			modules: new HashMap<String, ModuleTable>(),
			moduleOrder: [],
			files: new HashMap<String, String>(),
			packages: new HashMap<String, Array<String>>(),
			packageOrder: [],
			consts: new HashMap<String, ConstNode>(),
			constOrder: []
		};
		var packageNames:Array<String> = [];
		var packageDeps = new HashMap<String, Array<String>>();

		// Pass 1: Enforce 1 file = 1 module and register all declarations before import/body resolution.
		var i = 0;
		while (i < inputs.length) {
			var inp = inputs[i];
			var span = inp.ast.span;
			if (inp.file.length == 0) {
				errors.push(makeErr(SEInvalidModuleName, "module input has empty file path", span, []));
				i = i + 1;
				continue;
			}
			var modName = inp.moduleName;
			if (inp.ast.name != null) {
				var astName = inp.ast.name.join(".");
				if (modName.length == 0) {
					modName = astName;
				} else if (astName != modName) {
					errors.push(makeErr(
						SEInvalidModuleName,
						"module header '" + astName + "' does not match file module '" + modName + "' in '" + inp.file + "'",
						span,
						[]
					));
					i = i + 1;
					continue;
				}
			}
			if (modName.length == 0) {
				errors.push(makeErr(SEInvalidModuleName, "missing module name for file '" + inp.file + "'", span, []));
				i = i + 1;
				continue;
			}
			if (table.files.exists(inp.file)) {
				errors.push(makeErr(
					SEDuplicateModule,
					"file '" + inp.file + "' defines more than one module (1 file = 1 module)",
					span,
					[]
				));
				i = i + 1;
				continue;
			}
			if (table.modules.exists(modName)) {
				errors.push(makeErr(
					SEDuplicateModule,
					"duplicate module '" + modName + "' (already defined in another file)",
					span,
					[]
				));
				i = i + 1;
				continue;
			}
			var pkg = inp.packageName;
			if (pkg.length == 0) {
				var parts = modName.split(".");
				if (parts.length > 1) {
					parts.pop();
					pkg = parts.join(".");
				} else {
					pkg = modName;
				}
			}
			var modTable:ModuleTable = {
				file: inp.file,
				moduleName: modName,
				packageName: pkg,
				ast: inp.ast,
				symbols: new HashMap<String, SymbolEntry>(),
				symbolOrder: [],
				records: new HashMap<String, RecordSymbol>(),
				imports: [],
				importedSymbols: new HashMap<String, SymbolEntry>(),
				importAliases: new HashMap<String, String>()
			};
			table.files.set(inp.file, modName);
			table.modules.set(modName, modTable);
			table.moduleOrder.push(modName);

			if (!table.packages.exists(pkg)) {
				table.packages.set(pkg, []);
				packageNames.push(pkg);
				packageDeps.set(pkg, []);
			}
			var pkgMods = table.packages.get(pkg);
			if (pkgMods != null) {
				pkgMods.push(modName);
			}

			var j = 0;
			while (j < inp.ast.decls.length) {
				registerDecl(modTable, inp.ast.decls[j], false, table.consts, errors);
				j = j + 1;
			}
			i = i + 1;
		}

		// Synthesize built-in stdlib modules on demand when imported.
		var bm = 0;
		var baseOrder = table.moduleOrder.copy();
		while (bm < baseOrder.length) {
			var bmMod = table.modules.get(baseOrder[bm]);
			if (bmMod != null) {
				var bi = 0;
				while (bi < bmMod.ast.imports.length) {
					var targetName = bmMod.ast.imports[bi].path.join(".");
					if (!table.modules.exists(targetName)) {
						maybeSynthesizeBuiltinModule(targetName, table, packageNames, packageDeps, errors);
					}
					bi = bi + 1;
				}
			}
			bm = bm + 1;
		}

		sortStrings(table.moduleOrder);
		sortStrings(packageNames);
		var p = 0;
		while (p < packageNames.length) {
			var pkgMods = table.packages.get(packageNames[p]);
			if (pkgMods != null) sortStrings(pkgMods);
			p = p + 1;
		}

		// Pass 2: Resolve imports (mutual intra-package imports allowed; visibility enforced).
		var m = 0;
		while (m < table.moduleOrder.length) {
			var modName = table.moduleOrder[m];
			var modTable = table.modules.get(modName);
			if (modTable != null) {
				resolveImports(modTable, table, packageDeps, errors);
			}
			m = m + 1;
		}

		// Cross-package import DAG gate.
		var pkgSpan = emptySpan("<package-graph>");
		table.packageOrder = topoSortGraph(
			packageNames,
			packageDeps,
			SECrossPackageCycle,
			"cross-package import",
			pkgSpan,
			errors
		);

		// Const compile-time initialization graph DAG gate.
		var constKeys:Array<String> = [];
		var constGraph = new HashMap<String, Array<String>>();
		var cm = 0;
		while (cm < table.moduleOrder.length) {
			var modName = table.moduleOrder[cm];
			var modTable = table.modules.get(modName);
			if (modTable != null) {
				var s = 0;
				while (s < modTable.symbolOrder.length) {
					var symName = modTable.symbolOrder[s];
					var key = constKey(modName, symName);
					if (table.consts.exists(key)) {
						var cNode = table.consts.get(key);
						if (cNode != null) {
							var deps:Array<String> = [];
							collectExprDeps(cNode.decl.value, modTable, table, deps, [], errors, new HashMap<String, Bool>());
							sortStrings(deps);
							cNode.deps = deps;
							constKeys.push(key);
							constGraph.set(key, deps);
						}
					}
					s = s + 1;
				}
			}
			cm = cm + 1;
		}
		sortStrings(constKeys);
		var constSpan = emptySpan("<const-graph>");
		table.constOrder = topoSortGraph(
			constKeys,
			constGraph,
			SEConstCycle,
			"const initialization",
			constSpan,
			errors
		);

		if (errors.length > 0) {
			return Err(errors);
		}
		return Ok(table);
	}

	/**
	 * Verify that fromModule may access symbolName declared in targetModule.
	 */
	public static function checkSymbolAccess(
		table:SymbolTable,
		fromModule:String,
		targetModule:String,
		symbolName:String,
		span:Span
	):Result<SymbolEntry, SymbolError> {
		if (!table.modules.exists(fromModule)) {
			return Err(makeErr(SEMissingModule, "caller module '" + fromModule + "' not found", span, []));
		}
		if (!table.modules.exists(targetModule)) {
			return Err(makeErr(SEMissingModule, "target module '" + targetModule + "' not found", span, []));
		}
		var fromMod = table.modules.get(fromModule);
		var targetMod = table.modules.get(targetModule);
		if (fromMod == null || targetMod == null) {
			return Err(makeErr(SEMissingModule, "module lookup returned null", span, []));
		}
		if (!targetMod.symbols.exists(symbolName)) {
			return Err(makeErr(SEMissingSymbol, "symbol '" + symbolName + "' not found in module '" + targetModule + "'", span, []));
		}
		var entry = targetMod.symbols.get(symbolName);
		if (entry == null) {
			return Err(makeErr(SEMissingSymbol, "symbol entry '" + symbolName + "' is null", span, []));
		}
		if (!visAllowed(entry.vis, fromMod.moduleName, fromMod.packageName, targetMod.moduleName, targetMod.packageName)) {
			return Err(makeErr(
				SEPrivateAccess,
				"cannot access non-visible symbol '" + targetModule + "." + symbolName + "' from module '" + fromModule + "'",
				span,
				[]
			));
		}
		return Ok(entry);
	}

	/**
	 * Verify that fromModule may access fieldName on recordName declared in targetModule.
	 */
	public static function checkFieldAccess(
		table:SymbolTable,
		fromModule:String,
		targetModule:String,
		recordName:String,
		fieldName:String,
		span:Span
	):Result<FieldSymbol, SymbolError> {
		if (!table.modules.exists(fromModule)) {
			return Err(makeErr(SEMissingModule, "caller module '" + fromModule + "' not found", span, []));
		}
		if (!table.modules.exists(targetModule)) {
			return Err(makeErr(SEMissingModule, "target module '" + targetModule + "' not found", span, []));
		}
		var fromMod = table.modules.get(fromModule);
		var targetMod = table.modules.get(targetModule);
		if (fromMod == null || targetMod == null) {
			return Err(makeErr(SEMissingModule, "module lookup returned null", span, []));
		}
		if (!targetMod.records.exists(recordName)) {
			return Err(makeErr(SEMissingSymbol, "record '" + recordName + "' not found in module '" + targetModule + "'", span, []));
		}
		var rec = targetMod.records.get(recordName);
		if (rec == null) {
			return Err(makeErr(SEMissingSymbol, "record entry '" + recordName + "' is null", span, []));
		}
		if (!rec.fields.exists(fieldName)) {
			return Err(makeErr(SEMissingSymbol, "field '" + fieldName + "' not found on record '" + recordName + "'", span, []));
		}
		var f = rec.fields.get(fieldName);
		if (f == null) {
			return Err(makeErr(SEMissingSymbol, "field entry '" + fieldName + "' is null", span, []));
		}
		if (!visAllowed(f.vis, fromMod.moduleName, fromMod.packageName, targetMod.moduleName, targetMod.packageName)) {
			return Err(makeErr(
				SEPrivateAccess,
				"cannot access non-visible field '" + recordName + "." + fieldName + "' in module '" + targetModule + "' from '" + fromModule + "'",
				span,
				[]
			));
		}
		return Ok(f);
	}
}
