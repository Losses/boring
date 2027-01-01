package beep;

import beep.Ast.AssignOp;
import beep.Ast.BinOp;
import beep.Ast.ConstDecl;
import beep.Ast.EnumDecl;
import beep.Ast.EnumVariant;
import beep.Ast.EnumVariantPayload;
import beep.Ast.Expr;
import beep.Ast.ExternDecl;
import beep.Ast.FieldDecl;
import beep.Ast.FieldInit;
import beep.Ast.FnBody;
import beep.Ast.FnDecl;
import beep.Ast.HostClassDecl;
import beep.Ast.ImplDecl;
import beep.Ast.InterfaceDecl;
import beep.Ast.LetDecl;
import beep.Ast.MatchArm;
import beep.Ast.ModuleDecl;
import beep.Ast.NamedOrPosArg;
import beep.Ast.NumSuffix;
import beep.Ast.Param;
import beep.Ast.Pattern;
import beep.Ast.PatternField;
import beep.Ast.RecordDecl;
import beep.Ast.Span;
import beep.Ast.Stmt;
import beep.Ast.StringPart;
import beep.Ast.TopDecl;
import beep.Ast.TypeAliasDecl;
import beep.Ast.TypeExpr;
import beep.Ast.UnOp;
import beep.Ast.Visibility;
import bir.IrAst.IrBinOp;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrClassKind;
import bir.IrAst.IrConst;
import bir.IrAst.IrEnumCtor;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrFunc;
import bir.IrAst.IrMetaEntry;
import bir.IrAst.IrObjectField;
import bir.IrAst.IrSpan;
import bir.IrAst.IrSwitchCase;
import bir.IrAst.IrTypeDecl;
import bir.IrAst.IrTypedefDecl;
import bir.IrAst.IrUnOp;
import bir.IrAst.IrVar;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.CapFlags;
import bir.IrTypes.CastKind;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrFnArg;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeParamInfo;
import bir.IrTypes.ReprRole;
import bir.IrTypes.UseMode;

typedef BeepBirDiagnostic = {
	code:String,
	message:String,
	line:Int,
	col:Int
}

typedef BeepBirEmitResult = {
	program:Null<IrProgram>,
	errors:Array<String>,
	diagnostics:Array<BeepBirDiagnostic>
}

private typedef SymbolEntry = {
	name:String,
	fullName:String,
	kind:String
}

private typedef RecordFieldInfo = {
	ownerFullName:String,
	fieldNames:Array<String>,
	fieldTypes:Array<IrType>
}

private typedef EnumInfo = {
	fullName:String,
	ctorNames:Array<String>,
	ctorArgNames:Array<Array<String>>,
	ctorArgTypes:Array<Array<IrType>>
}

private typedef LocalBinding = {
	name:String,
	irVar:IrVar
}

/**
 * Lowers non-async Beep AST (`beep.Ast.ModuleDecl`) into verified `bir.IrProgram`.
 *
 * Out-of-scope async/flow/island/graph constructs produce explicit structured
 * diagnostics and return `program: null` without emitting silent placeholders.
 */
class BeepBirEmitter {
	var moduleName:String;
	var pack:Array<String>;
	var topClassName:String;
	var topClassFullName:String;
	var fileIdx:Int;
	var nextTypeId:Int;
	var nextDeclOrder:Int;
	var nextVarId:Int;
	var errors:Array<String>;
	var diagnostics:Array<BeepBirDiagnostic>;
	var symbols:Array<SymbolEntry>;
	var classDecls:Array<IrClassDecl>;
	var interfaceDecls:Array<IrClassDecl>;
	var enumDecls:Array<IrEnumDecl>;
	var typedefDecls:Array<IrTypedefDecl>;
	var recordInfos:Array<RecordFieldInfo>;
	var enumInfos:Array<EnumInfo>;
	var topStatics:Array<IrField>;
	var topStaticOrder:Int;
	var scopes:Array<Array<LocalBinding>>;
	var scopeDefers:Array<Array<Stmt>>;
	var loopScopeDepths:Array<Int>;
	var currentTypeParams:Array<IrTypeParamInfo>;
	var currentSelfFullName:Null<String>;
	var currentFnRetTy:Null<IrType>;
	var needsArrayDecl:Bool;
	var needsHashMapDecl:Bool;
	var hasMainFn:Bool;
	var syntheticDecls:Array<IrTypeDecl>;

	function new(moduleName:String, fileIdx:Int) {
		this.moduleName = moduleName;
		var parts = moduleName.split(".");
		if (parts.length > 1) {
			var p:Array<String> = [];
			var i = 0;
			while (i < parts.length - 1) {
				p.push(parts[i]);
				i = i + 1;
			}
			this.pack = p;
			this.topClassName = parts[parts.length - 1];
		} else {
			this.pack = [];
			this.topClassName = moduleName.length > 0 ? moduleName : "BeepModule";
		}
		this.topClassFullName = moduleName;
		this.fileIdx = fileIdx;
		this.nextTypeId = 1;
		this.nextDeclOrder = 0;
		this.nextVarId = 1;
		this.errors = [];
		this.diagnostics = [];
		this.symbols = [];
		this.classDecls = [];
		this.interfaceDecls = [];
		this.enumDecls = [];
		this.typedefDecls = [];
		this.recordInfos = [];
		this.enumInfos = [];
		this.topStatics = [];
		this.topStaticOrder = 0;
		this.scopes = [];
		this.scopeDefers = [];
		this.loopScopeDepths = [];
		this.currentTypeParams = [];
		this.currentSelfFullName = null;
		this.currentFnRetTy = null;
		this.needsArrayDecl = false;
		this.needsHashMapDecl = false;
		this.hasMainFn = false;
		this.syntheticDecls = [];
	}

	public static function emitModule(mod:ModuleDecl, filePath:String):BeepBirEmitResult {
		var modName = deriveModuleName(mod, filePath);
		return emitModuleNamed(mod, modName, filePath);
	}

	public static function emitModuleNamed(mod:ModuleDecl, moduleName:String, filePath:String):BeepBirEmitResult {
		var emitter = new BeepBirEmitter(moduleName, 0);
		return emitter.run(mod, filePath);
	}

	static function deriveModuleName(mod:ModuleDecl, filePath:String):String {
		if (mod.name != null && mod.name.length > 0) {
			return mod.name.join(".");
		}
		if (filePath.length > 0) {
			var slash = filePath.lastIndexOf("/");
			var base = slash >= 0 ? filePath.substr(slash + 1) : filePath;
			var dot = base.lastIndexOf(".");
			if (dot > 0) {
				base = base.substr(0, dot);
			}
			if (base.length > 0) {
				var first = base.charAt(0).toUpperCase();
				return first + base.substr(1);
			}
		}
		return "BeepModule";
	}

	function allocTypeId():Int {
		var id = nextTypeId;
		nextTypeId = nextTypeId + 1;
		return id;
	}

	function allocDeclOrder():Int {
		var order = nextDeclOrder;
		nextDeclOrder = nextDeclOrder + 1;
		return order;
	}

	function allocVarId():Int {
		var id = nextVarId;
		nextVarId = nextVarId + 1;
		return id;
	}

	function convSpan(sp:Span):IrSpan {
		return {
			fileIdx: fileIdx,
			start: sp.start,
			end: sp.end,
			line: sp.line,
			col: sp.col
		};
	}

	function zeroSpan():IrSpan {
		return {fileIdx: fileIdx, start: 0, end: 0, line: 1, col: 1};
	}

	function addError(code:String, message:String, sp:Span):Void {
		diagnostics.push({
			code: code,
			message: message,
			line: sp.line,
			col: sp.col
		});
		errors.push("[" + code + "] line " + Std.string(sp.line) + ":" + Std.string(sp.col) + " " + message);
	}

	function qualify(name:String):String {
		if (pack.length == 0) {
			return name;
		}
		return pack.join(".") + "." + name;
	}

	function findSymbol(name:String):Null<SymbolEntry> {
		var i = 0;
		while (i < symbols.length) {
			if (symbols[i].name == name || symbols[i].fullName == name) {
				return symbols[i];
			}
			i = i + 1;
		}
		return null;
	}

	function findClassDecl(fullName:String):Null<IrClassDecl> {
		var i = 0;
		while (i < classDecls.length) {
			if (classDecls[i].fullName == fullName) {
				return classDecls[i];
			}
			i = i + 1;
		}
		return null;
	}

	function findRecordInfo(fullName:String):Null<RecordFieldInfo> {
		var i = 0;
		while (i < recordInfos.length) {
			if (recordInfos[i].ownerFullName == fullName) {
				return recordInfos[i];
			}
			i = i + 1;
		}
		return null;
	}

	function findEnumInfo(nameOrFull:String):Null<EnumInfo> {
		var i = 0;
		while (i < enumInfos.length) {
			var info = enumInfos[i];
			if (info.fullName == nameOrFull) {
				return info;
			}
			var dot = info.fullName.lastIndexOf(".");
			var shortName = dot >= 0 ? info.fullName.substr(dot + 1) : info.fullName;
			if (shortName == nameOrFull) {
				return info;
			}
			i = i + 1;
		}
		return null;
	}

	function isResultEnum(enName:String):Bool {
		var info = findEnumInfo(enName);
		if (info == null) return false;
		return info.ctorNames.length == 2
			&& info.ctorNames[0] == "Ok"
			&& info.ctorNames[1] == "Err"
			&& info.ctorArgTypes != null
			&& info.ctorArgTypes.length == 2
			&& info.ctorArgTypes[0].length == 1
			&& info.ctorArgTypes[1].length == 1;
	}

	function isDivergingExpr(e:IrExpr):Bool {
		return switch (e.kind) {
			case EReturn(_) | EBreak | EContinue | EThrow(_): true;
			case EBlock(exprs) if (exprs.length > 0):
				isDivergingExpr(exprs[exprs.length - 1]);
			case EIf(_, t, f) if (f != null):
				isDivergingExpr(t) && isDivergingExpr(f);
			case ESwitch(_, cases, def, _):
				var allDiv = true;
				var i = 0;
				while (i < cases.length) {
					if (!isDivergingExpr(cases[i].body)) {
						allDiv = false;
						break;
					}
					i = i + 1;
				}
				allDiv && (def == null || isDivergingExpr(def));
			case _: false;
		};
	}

	function isTerminatorExpr(e:IrExpr):Bool {
		return isDivergingExpr(e);
	}

	function findTopStatic(name:String):Null<IrField> {
		var i = 0;
		while (i < topStatics.length) {
			if (topStatics[i].name == name) {
				return topStatics[i];
			}
			i = i + 1;
		}
		return null;
	}

	function pushScope():Void {
		scopes.push([]);
		scopeDefers.push([]);
	}

	function popScope():Void {
		if (scopes.length > 0) {
			scopes.pop();
		}
		if (scopeDefers.length > 0) {
			scopeDefers.pop();
		}
	}

	function hasActiveDefers():Bool {
		var i = 0;
		while (i < scopeDefers.length) {
			if (scopeDefers[i].length > 0) return true;
			i = i + 1;
		}
		return false;
	}

	function currentScopeHasDefers():Bool {
		if (scopeDefers.length == 0) return false;
		return scopeDefers[scopeDefers.length - 1].length > 0;
	}

	function emitCurrentScopeDefers(out:Array<IrExpr>):Void {
		if (scopeDefers.length == 0) return;
		var cur = scopeDefers[scopeDefers.length - 1];
		var saved = cur.copy();
		cur.resize(0);
		var i = saved.length - 1;
		while (i >= 0) {
			out.push(emitStmt(saved[i]));
			i = i - 1;
		}
	}

	function emitLoopJumpWithDefers(jumpKind:IrExprKind, irSp:IrSpan):IrExpr {
		var jumpExpr = mkReadExpr(jumpKind, TVoid, irSp);
		if (loopScopeDepths.length == 0) {
			return jumpExpr;
		}
		var targetDepth = loopScopeDepths[loopScopeDepths.length - 1];
		var out:Array<IrExpr> = [];
		var si = scopeDefers.length - 1;
		while (si >= targetDepth) {
			var defers = scopeDefers[si];
			var di = defers.length - 1;
			while (di >= 0) {
				out.push(emitStmt(defers[di]));
				di = di - 1;
			}
			si = si - 1;
		}
		if (out.length == 0) {
			return jumpExpr;
		}
		out.push(jumpExpr);
		return mkReadExpr(EBlock(out), TVoid, irSp);
	}

	function emitReturnExprWithDefers(evalExpr:Null<IrExpr>, irSp:IrSpan):IrExpr {
		if (!hasActiveDefers()) {
			return mkReadExpr(EReturn(evalExpr), TVoid, irSp);
		}
		var out:Array<IrExpr> = [];
		var retValExpr:Null<IrExpr> = null;
		if (evalExpr != null) {
			if (!irTypesSame(evalExpr.ty, TVoid)) {
				var tmp = mkVar("_ret" + Std.string(allocVarId()), evalExpr.ty, false, false, irSp);
				out.push(mkReadExpr(EVar(tmp, evalExpr), TVoid, irSp));
				retValExpr = mkReadExpr(ELocal(tmp), evalExpr.ty, irSp);
			} else {
				out.push(evalExpr);
			}
		}
		var si = scopeDefers.length - 1;
		while (si >= 0) {
			var defers = scopeDefers[si];
			var di = defers.length - 1;
			while (di >= 0) {
				out.push(emitStmt(defers[di]));
				di = di - 1;
			}
			si = si - 1;
		}
		out.push(mkReadExpr(EReturn(retValExpr), TVoid, irSp));
		return mkReadExpr(EBlock(out), TVoid, irSp);
	}

	function emitReturnWithDefers(value:Null<Expr>, irSp:IrSpan):IrExpr {
		var evalExpr:Null<IrExpr> = value != null ? emitExpr(value) : null;
		return emitReturnExprWithDefers(evalExpr, irSp);
	}

	function bindLocal(name:String, irVar:IrVar):Void {
		if (scopes.length == 0) {
			pushScope();
		}
		scopes[scopes.length - 1].push({name: name, irVar: irVar});
	}

	function lookupLocal(name:String):Null<IrVar> {
		var si = scopes.length - 1;
		while (si >= 0) {
			var scope = scopes[si];
			var li = scope.length - 1;
			while (li >= 0) {
				if (scope[li].name == name) {
					return scope[li].irVar;
				}
				li = li - 1;
			}
			si = si - 1;
		}
		return null;
	}

	function mkExpr(kind:IrExprKind, ty:IrType, sp:IrSpan, floatRole:FloatRole, useMode:UseMode):IrExpr {
		return {
			kind: kind,
			ty: ty,
			span: sp,
			floatRole: floatRole,
			useMode: useMode
		};
	}

	function mkReadExpr(kind:IrExprKind, ty:IrType, sp:IrSpan):IrExpr {
		var fr:FloatRole = switch (ty) {
			case TFloat(r): r;
			case _: FRNone;
		};
		return mkExpr(kind, ty, sp, fr, UMRead);
	}

	function mkVar(name:String, ty:IrType, isMutable:Bool, isInout:Bool, sp:IrSpan):IrVar {
		var fr:FloatRole = switch (ty) {
			case TFloat(r): r;
			case _: FRNone;
		};
		return {
			id: allocVarId(),
			name: name,
			ty: ty,
			isMutable: isMutable,
			isInout: isInout,
			isCaptured: false,
			floatRole: fr,
			useMode: isMutable ? UMReadWrite : UMRead,
			span: sp
		};
	}

	function hasAttr(attrs:Array<beep.Ast.Attr>, attrName:String):Bool {
		var i = 0;
		while (i < attrs.length) {
			if (attrs[i].name == attrName) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	function convMeta(attrs:Array<beep.Ast.Attr>):Array<IrMetaEntry> {
		var out:Array<IrMetaEntry> = [];
		var i = 0;
		while (i < attrs.length) {
			var a = attrs[i];
			var name = a.isColonMeta ? ":" + a.name : a.name;
			out.push({name: name, params: []});
			i = i + 1;
		}
		return out;
	}

	function isPublicVis(vis:Visibility):Bool {
		return switch (vis) {
			case VPublic: true;
			case VPackage: true;
			case VPrivate: false;
		};
	}

	function run(mod:ModuleDecl, filePath:String):BeepBirEmitResult {
		// Pass 1: Pre-register all supported top-level type symbols so forward
		// references resolve cleanly.
		var i = 0;
		while (i < mod.decls.length) {
			registerTopDecl(mod.decls[i], false);
			i = i + 1;
		}

		// Pass 2: Build declaration skeletons (types, fields, signatures).
		var j = 0;
		while (j < mod.decls.length) {
			emitTopDecl(mod.decls[j], false);
			j = j + 1;
		}

		if (errors.length > 0) {
			return {
				program: null,
				errors: errors,
				diagnostics: diagnostics
			};
		}

		var allDecls:Array<IrTypeDecl> = [];

		// Include extern Array<T> declaration whenever any array type/literal was used.
		if (needsArrayDecl && findSymbol("Array") == null) {
			var arrId = allocTypeId();
			var arrDecl:IrClassDecl = {
				typeId: arrId,
				fullName: "Array",
				pack: [],
				name: "Array",
				meta: [{name: ":native", params: ["Array"]}],
				metaFlags: DeclMetaFlags.EXTERN,
				reprRole: RRPlainClass,
				capFlags: CapFlags.CAP_EXTERN,
				classKind: CKNormal,
				typeParams: [{name: "T", ownerId: arrId, constraints: []}],
				superClass: null,
				interfaces: [],
				ctor: null,
				fields: [],
				statics: [],
				declOrder: allocDeclOrder(),
				span: zeroSpan()
			};
			allDecls.push(IDClass(arrDecl));
		}
		if (needsHashMapDecl && findSymbol("std.HashMap") == null) {
			var mapId = allocTypeId();
			var mapDecl:IrClassDecl = {
				typeId: mapId,
				fullName: "std.HashMap",
				pack: ["std"],
				name: "HashMap",
				meta: [{name: ":native", params: ["std.HashMap"]}],
				metaFlags: DeclMetaFlags.EXTERN,
				reprRole: RRPlainClass,
				capFlags: CapFlags.CAP_EXTERN,
				classKind: CKNormal,
				typeParams: [
					{name: "K", ownerId: mapId, constraints: []},
					{name: "V", ownerId: mapId, constraints: []}
				],
				superClass: null,
				interfaces: [],
				ctor: null,
				fields: [],
				statics: [],
				declOrder: allocDeclOrder(),
				span: zeroSpan()
			};
			allDecls.push(IDClass(mapDecl));
		}

		var ci = 0;
		while (ci < classDecls.length) {
			allDecls.push(IDClass(classDecls[ci]));
			ci = ci + 1;
		}
		var ii = 0;
		while (ii < interfaceDecls.length) {
			allDecls.push(IDInterface(interfaceDecls[ii]));
			ii = ii + 1;
		}
		var ei = 0;
		while (ei < enumDecls.length) {
			allDecls.push(IDEnum(enumDecls[ei]));
			ei = ei + 1;
		}
		var ti = 0;
		while (ti < typedefDecls.length) {
			allDecls.push(IDTypedef(typedefDecls[ti]));
			ti = ti + 1;
		}
		var si = 0;
		while (si < syntheticDecls.length) {
			allDecls.push(syntheticDecls[si]);
			si = si + 1;
		}

		// Attach the module's CKTopLevel class when top-level fns/consts/lets exist.
		var mainType:Null<String> = null;
		if (topStatics.length > 0) {
			var topFull = ensureUniqueTopClassName();
			var topDecl:IrClassDecl = {
				typeId: allocTypeId(),
				fullName: topFull,
				pack: pack,
				name: lastSegment(topFull),
				meta: [],
				metaFlags: DeclMetaFlags.NONE,
				reprRole: RRTopLevel,
				capFlags: CapFlags.NONE,
				classKind: CKTopLevel,
				typeParams: [],
				superClass: null,
				interfaces: [],
				ctor: null,
				fields: [],
				statics: topStatics,
				declOrder: allocDeclOrder(),
				span: convSpan(mod.span)
			};
			allDecls.push(IDClass(topDecl));
			if (hasMainFn) {
				mainType = topFull;
			}
		}

		var imports:Array<String> = [];
		var impIdx = 0;
		while (impIdx < mod.imports.length) {
			imports.push(mod.imports[impIdx].path.join("."));
			impIdx = impIdx + 1;
		}

		var irMod:IrModule = {
			name: moduleName,
			fileIdx: fileIdx,
			filePath: filePath.length > 0 ? filePath : moduleName + ".beep",
			imports: imports,
			decls: allDecls,
			dataTables: [],
			span: convSpan(mod.span)
		};

		var prog:IrProgram = {
			formatVersion: 1,
			modules: [irMod],
			mainModule: hasMainFn ? moduleName : null,
			mainType: mainType
		};

		return {
			program: prog,
			errors: [],
			diagnostics: []
		};
	}

	function ensureUniqueTopClassName():String {
		var candidate = topClassFullName;
		if (findSymbol(candidate) == null) {
			return candidate;
		}
		return topClassFullName + "Module";
	}

	function lastSegment(fullName:String):String {
		var dot = fullName.lastIndexOf(".");
		return dot >= 0 ? fullName.substr(dot + 1) : fullName;
	}

	function registerTopDecl(decl:TopDecl, isExtern:Bool):Void {
		switch (decl) {
			case DRecord(d):
				symbols.push({name: d.name, fullName: qualify(d.name), kind: "class"});
			case DHostClass(d):
				symbols.push({name: d.name, fullName: qualify(d.name), kind: "class"});
			case DEnum(d):
				symbols.push({name: d.name, fullName: qualify(d.name), kind: "enum"});
			case DInterface(d):
				symbols.push({name: d.name, fullName: qualify(d.name), kind: "interface"});
			case DTypeAlias(d):
				symbols.push({name: d.name, fullName: qualify(d.name), kind: "typedef"});
			case DExtern(ex):
				registerTopDecl(ex.inner, true);
			case DFn(_), DImpl(_), DConst(_), DLet(_):
			case DIsland(_), DGraph(_), DHost(_), DFrom(_), DBudget(_), DDomain(_), DSlot(_), DAdapter(_), DPlugin(_), DLoad(_), DProject(_):
		}
	}

	function emitTopDecl(decl:TopDecl, isExtern:Bool):Void {
		switch (decl) {
			case DFn(fn):
				emitTopFn(fn, isExtern);
			case DRecord(rec):
				emitRecord(rec, false, isExtern);
			case DHostClass(hc):
				emitRecord(hc, true, isExtern);
			case DEnum(en):
				emitEnum(en, isExtern);
			case DInterface(iface):
				emitInterface(iface, isExtern);
			case DImpl(imp):
				emitImpl(imp, isExtern);
			case DTypeAlias(ta):
				emitTypeAlias(ta, isExtern);
			case DConst(c):
				emitTopConst(c, isExtern);
			case DLet(l):
				emitTopLet(l, isExtern);
			case DExtern(ex):
				emitTopDecl(ex.inner, true);
			case DIsland(d):
				addError("UNSUPPORTED_ASYNC_ISLAND", "island declaration '" + d.name + "' is not supported in non-async BIR lowering", d.span);
			case DGraph(d):
				addError("UNSUPPORTED_ASYNC_GRAPH", "graph declaration '" + d.name + "' is not supported in non-async BIR lowering", d.span);
			case DHost(d):
				addError("UNSUPPORTED_HOST_DECL", "host declaration '" + d.name + "' is not supported in non-async BIR lowering", d.span);
			case DFrom(d):
				addError("UNSUPPORTED_FROM_DECL", "from declaration is not supported in non-async BIR lowering", d.span);
			case DBudget(d):
				addError("UNSUPPORTED_BUDGET_DECL", "budget declaration '" + d.name + "' is not supported in non-async BIR lowering", d.span);
			case DDomain(d):
				addError("UNSUPPORTED_DOMAIN_DECL", "domain declaration '" + d.name + "' is not supported in non-async BIR lowering", d.span);
			case DSlot(d):
				addError("UNSUPPORTED_SLOT_DECL", "slot declaration '" + d.name + "' is not supported in non-async BIR lowering", d.span);
			case DAdapter(d):
				addError("UNSUPPORTED_ADAPTER_DECL", "adapter declaration '" + d.name + "' is not supported in non-async BIR lowering", d.span);
			case DPlugin(d):
				addError("UNSUPPORTED_PLUGIN_DECL", "plugin declaration '" + d.name + "' is not supported in non-async BIR lowering", d.span);
			case DLoad(d):
				addError("UNSUPPORTED_LOAD_DECL", "load declaration '" + d.pluginName + "' is not supported in non-async BIR lowering", d.span);
			case DProject(d):
				addError("UNSUPPORTED_PROJECT_DECL", "project declaration is not supported in non-async BIR lowering", d.span);
		}
	}

	function emitTopFn(fn:FnDecl, isExtern:Bool):Void {
		if (fn.isFlow) {
			addError("UNSUPPORTED_ASYNC_FLOW", "flow function '" + fn.name + "' is not supported in non-async BIR lowering", fn.span);
			return;
		}
		var order = topStaticOrder;
		topStaticOrder = topStaticOrder + 1;
		var field = buildMethodField(fn, true, isExtern || fn.isExtern, order, null);
		if (fn.name == "main") {
			hasMainFn = true;
		}
		topStatics.push(field);
	}

	function emitTopConst(c:ConstDecl, isExtern:Bool):Void {
		var ty = c.ty != null ? resolveType(c.ty) : inferExprType(c.value);
		var init = emitExpr(c.value);
		var order = topStaticOrder;
		topStaticOrder = topStaticOrder + 1;
		topStatics.push({
			name: c.name,
			meta: convMeta(c.attrs),
			isPublic: isPublicVis(c.vis),
			isStatic: true,
			isFinal: true,
			isInline: false,
			isOverride: false,
			isExtern: isExtern,
			ty: ty,
			kind: IFKVar(true, true),
			init: init,
			declOrder: order,
			span: convSpan(c.span)
		});
	}

	function emitTopLet(l:LetDecl, isExtern:Bool):Void {
		var ty = l.ty != null ? resolveType(l.ty) : inferExprType(l.value);
		var init = emitExpr(l.value);
		var order = topStaticOrder;
		topStaticOrder = topStaticOrder + 1;
		topStatics.push({
			name: l.name,
			meta: [],
			isPublic: isPublicVis(l.vis),
			isStatic: true,
			isFinal: true,
			isInline: false,
			isOverride: false,
			isExtern: isExtern,
			ty: ty,
			kind: IFKVar(true, false),
			init: init,
			declOrder: order,
			span: convSpan(l.span)
		});
	}

	function buildTypeParams(params:Array<beep.Ast.GenericParam>, ownerId:Int):Array<IrTypeParamInfo> {
		var out:Array<IrTypeParamInfo> = [];
		var i = 0;
		while (i < params.length) {
			var gp = params[i];
			var constraints:Array<IrType> = [];
			var bi = 0;
			while (bi < gp.bounds.length) {
				constraints.push(resolveType(gp.bounds[bi]));
				bi = bi + 1;
			}
			out.push({name: gp.name, ownerId: ownerId, constraints: constraints});
			i = i + 1;
		}
		return out;
	}

	function emitRecord(rec:RecordDecl, isHostClass:Bool, isExtern:Bool):Void {
		var typeId = allocTypeId();
		var fullName = qualify(rec.name);
		var prevTypeParams = currentTypeParams;
		var prevSelf = currentSelfFullName;
		var tparams = buildTypeParams(rec.typeParams, typeId);
		currentTypeParams = tparams;
		currentSelfFullName = fullName;

		var isValueType = !isHostClass && (hasAttr(rec.attrs, "value") || hasAttr(rec.attrs, "valueType"));
		var reprRole:ReprRole = isHostClass ? RRSharedHandle : (isValueType ? RRValueType : RRDataClass);
		var metaFlags = DeclMetaFlags.NONE;
		if (isHostClass) {
			metaFlags = metaFlags | DeclMetaFlags.SHARED_HANDLE;
		} else if (isValueType) {
			metaFlags = metaFlags | DeclMetaFlags.VALUE_TYPE;
		} else {
			metaFlags = metaFlags | DeclMetaFlags.DATA_CLASS;
		}
		if (isExtern) {
			metaFlags = metaFlags | DeclMetaFlags.EXTERN;
		}
		if (!isPublicVis(rec.vis)) {
			metaFlags = metaFlags | DeclMetaFlags.PRIVATE;
		}
		var capFlags = isExtern ? CapFlags.CAP_EXTERN : CapFlags.NONE;

		var fields:Array<IrField> = [];
		var ctorArgs:Array<IrVar> = [];
		var ctorBodyStmts:Array<IrExpr> = [];
		var fieldNames:Array<String> = [];
		var fieldTypes:Array<IrType> = [];
		var selfTy = TClass(fullName, []);

		var fi = 0;
		while (fi < rec.fields.length) {
			var f = rec.fields[fi];
			var fTy = resolveType(f.ty);
			var fSpan = convSpan(f.span);
			var initExpr:Null<IrExpr> = f.defaultExpr != null ? emitExpr(f.defaultExpr) : null;
			fields.push({
				name: f.name,
				meta: convMeta(f.attrs),
				isPublic: isPublicVis(f.vis),
				isStatic: false,
				isFinal: !isHostClass,
				isInline: false,
				isOverride: false,
				isExtern: isExtern,
				ty: fTy,
				kind: IFKVar(!isHostClass, false),
				init: initExpr,
				declOrder: fi,
				span: fSpan
			});
			fieldNames.push(f.name);
			fieldTypes.push(fTy);

			var argVar = mkVar(f.name, fTy, false, false, fSpan);
			ctorArgs.push(argVar);
			var thisExpr = mkReadExpr(EConst(ICThis), selfTy, fSpan);
			var lhs = mkReadExpr(EField(thisExpr, f.name, false), fTy, fSpan);
			var rhs = mkReadExpr(ELocal(argVar), fTy, fSpan);
			ctorBodyStmts.push(mkReadExpr(EBinOp(BOAssign, lhs, rhs), fTy, fSpan));
			fi = fi + 1;
		}

		recordInfos.push({
			ownerFullName: fullName,
			fieldNames: fieldNames,
			fieldTypes: fieldTypes
		});

		var methodOrder = rec.fields.length;
		var mi = 0;
		while (mi < rec.methods.length) {
			var m = rec.methods[mi];
			if (m.isFlow) {
				addError("UNSUPPORTED_ASYNC_FLOW", "flow method '" + rec.name + "." + m.name + "' is not supported in non-async BIR lowering", m.span);
			} else {
				var isStatic = !hasSelfParam(m);
				fields.push(buildMethodField(m, isStatic, isExtern || m.isExtern, methodOrder, fullName));
				methodOrder = methodOrder + 1;
			}
			mi = mi + 1;
		}

		var ctorField:Null<IrField> = null;
		if (!isExtern) {
			ctorField = {
				name: "new",
				meta: [],
				isPublic: true,
				isStatic: false,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn(varsToFnArgs(ctorArgs), TVoid),
				kind: IFKMethod({
					args: ctorArgs,
					retTy: TVoid,
					body: mkReadExpr(EBlock(ctorBodyStmts), TVoid, convSpan(rec.span)),
					span: convSpan(rec.span)
				}),
				init: null,
				declOrder: methodOrder,
				span: convSpan(rec.span)
			};
		}

		classDecls.push({
			typeId: typeId,
			fullName: fullName,
			pack: pack,
			name: rec.name,
			meta: convMeta(rec.attrs),
			metaFlags: metaFlags,
			reprRole: reprRole,
			capFlags: capFlags,
			classKind: CKNormal,
			typeParams: tparams,
			superClass: null,
			interfaces: [],
			ctor: ctorField,
			fields: fields,
			statics: [],
			declOrder: allocDeclOrder(),
			span: convSpan(rec.span)
		});

		currentTypeParams = prevTypeParams;
		currentSelfFullName = prevSelf;
	}

	function emitEnum(en:EnumDecl, isExtern:Bool):Void {
		var typeId = allocTypeId();
		var fullName = qualify(en.name);
		var prevTypeParams = currentTypeParams;
		var prevSelf = currentSelfFullName;
		var tparams = buildTypeParams(en.typeParams, typeId);
		currentTypeParams = tparams;
		currentSelfFullName = fullName;

		var enumTy = TEnum(fullName, []);
		var ctors:Array<IrEnumCtor> = [];
		var ctorNames:Array<String> = [];
		var ctorArgNames:Array<Array<String>> = [];
		var ctorArgTypes:Array<Array<IrType>> = [];

		var i = 0;
		while (i < en.variants.length) {
			var v = en.variants[i];
			var args:Array<IrVar> = [];
			var argNames:Array<String> = [];
			var argTypes:Array<IrType> = [];
			switch (v.payload) {
				case PVUnit:
				case PVTuple(types):
					var ti = 0;
					while (ti < types.length) {
						var aTy = resolveType(types[ti]);
						var aName = "v" + Std.string(ti);
						args.push(mkVar(aName, aTy, false, false, convSpan(v.span)));
						argNames.push(aName);
						argTypes.push(aTy);
						ti = ti + 1;
					}
				case PVNamed(fields):
					var fi = 0;
					while (fi < fields.length) {
						var f = fields[fi];
						var aTy = resolveType(f.ty);
						args.push(mkVar(f.name, aTy, false, false, convSpan(f.span)));
						argNames.push(f.name);
						argTypes.push(aTy);
						fi = fi + 1;
					}
			}
			var ctorTy:IrType = args.length == 0 ? enumTy : TFn(varsToFnArgs(args), enumTy);
			ctors.push({
				name: v.name,
				index: i,
				args: args,
				ty: ctorTy,
				declOrder: i,
				span: convSpan(v.span)
			});
			ctorNames.push(v.name);
			ctorArgNames.push(argNames);
			ctorArgTypes.push(argTypes);
			i = i + 1;
		}

		enumInfos.push({
			fullName: fullName,
			ctorNames: ctorNames,
			ctorArgNames: ctorArgNames,
			ctorArgTypes: ctorArgTypes
		});

		var metaFlags = isExtern ? DeclMetaFlags.EXTERN : DeclMetaFlags.NONE;
		if (!isPublicVis(en.vis)) {
			metaFlags = metaFlags | DeclMetaFlags.PRIVATE;
		}

		enumDecls.push({
			typeId: typeId,
			fullName: fullName,
			pack: pack,
			name: en.name,
			meta: convMeta(en.attrs),
			metaFlags: metaFlags,
			reprRole: RREnum,
			capFlags: isExtern ? CapFlags.CAP_EXTERN : CapFlags.NONE,
			typeParams: tparams,
			ctors: ctors,
			declOrder: allocDeclOrder(),
			span: convSpan(en.span)
		});

		if (en.methods.length > 0) {
			var extStatics:Array<IrField> = [];
			var mi = 0;
			while (mi < en.methods.length) {
				var m = en.methods[mi];
				if (m.isFlow) {
					addError("UNSUPPORTED_ASYNC_FLOW", "flow method '" + en.name + "." + m.name + "' is not supported in non-async BIR lowering", m.span);
				} else {
					extStatics.push(buildMethodField(m, true, isExtern || m.isExtern, mi, fullName));
				}
				mi = mi + 1;
			}
			var extFull = fullName + "_Methods";
			syntheticDecls.push(IDClass({
				typeId: allocTypeId(),
				fullName: extFull,
				pack: pack,
				name: en.name + "_Methods",
				meta: [],
				metaFlags: isExtern ? DeclMetaFlags.EXTERN : DeclMetaFlags.NONE,
				reprRole: RRExtension,
				capFlags: isExtern ? CapFlags.CAP_EXTERN : CapFlags.NONE,
				classKind: CKExtension,
				typeParams: [],
				superClass: null,
				interfaces: [],
				ctor: null,
				fields: [],
				statics: extStatics,
				declOrder: allocDeclOrder(),
				span: convSpan(en.span)
			}));
		}

		currentTypeParams = prevTypeParams;
		currentSelfFullName = prevSelf;
	}

	function emitInterface(iface:InterfaceDecl, isExtern:Bool):Void {
		var typeId = allocTypeId();
		var fullName = qualify(iface.name);
		var prevTypeParams = currentTypeParams;
		var prevSelf = currentSelfFullName;
		var tparams = buildTypeParams(iface.typeParams, typeId);
		currentTypeParams = tparams;
		currentSelfFullName = fullName;

		var superIfaces:Array<IrType> = [];
		var si = 0;
		while (si < iface.superBounds.length) {
			superIfaces.push(resolveType(iface.superBounds[si]));
			si = si + 1;
		}

		var fields:Array<IrField> = [];
		var mi = 0;
		while (mi < iface.methods.length) {
			var m = iface.methods[mi];
			if (m.isFlow) {
				addError("UNSUPPORTED_ASYNC_FLOW", "flow interface method '" + iface.name + "." + m.name + "' is not supported in non-async BIR lowering", m.span);
			} else {
				fields.push(buildMethodField(m, false, isExtern || iface.isExtern || m.isExtern, mi, fullName));
			}
			mi = mi + 1;
		}

		var metaFlags = DeclMetaFlags.INTERFACE;
		if (isExtern || iface.isExtern) {
			metaFlags = metaFlags | DeclMetaFlags.EXTERN;
		}
		if (!isPublicVis(iface.vis)) {
			metaFlags = metaFlags | DeclMetaFlags.PRIVATE;
		}

		interfaceDecls.push({
			typeId: typeId,
			fullName: fullName,
			pack: pack,
			name: iface.name,
			meta: convMeta(iface.attrs),
			metaFlags: metaFlags,
			reprRole: RRInterface,
			capFlags: (isExtern || iface.isExtern) ? CapFlags.CAP_EXTERN : CapFlags.NONE,
			classKind: CKNormal,
			typeParams: tparams,
			superClass: null,
			interfaces: superIfaces,
			ctor: null,
			fields: fields,
			statics: [],
			declOrder: allocDeclOrder(),
			span: convSpan(iface.span)
		});

		currentTypeParams = prevTypeParams;
		currentSelfFullName = prevSelf;
	}

	function emitImpl(imp:ImplDecl, isExtern:Bool):Void {
		var targetTy = resolveType(imp.target);
		var targetName = switch (targetTy) {
			case TClass(fn, _): fn;
			case TInterface(fn, _): fn;
			case TEnum(fn, _): fn;
			case TAbstract(fn, _, _): fn;
			case TTypedef(_, fn, _, _): fn;
			case _: "";
		};
		var prevSelf = currentSelfFullName;
		if (targetName.length > 0) {
			currentSelfFullName = targetName;
		}

		var targetClass = targetName.length > 0 ? findClassDecl(targetName) : null;
		if (targetClass != null) {
			if (imp.iface != null) {
				targetClass.interfaces.push(resolveType(imp.iface));
			}
			var orderBase = targetClass.fields.length + targetClass.statics.length + 1;
			var mi = 0;
			while (mi < imp.methods.length) {
				var m = imp.methods[mi];
				if (m.isFlow) {
					addError("UNSUPPORTED_ASYNC_FLOW", "flow impl method '" + m.name + "' is not supported in non-async BIR lowering", m.span);
				} else {
					var isStatic = !hasSelfParam(m);
					var mf = buildMethodField(m, isStatic, isExtern || m.isExtern, orderBase + mi, targetName);
					if (isStatic) {
						targetClass.statics.push(mf);
					} else {
						targetClass.fields.push(mf);
					}
				}
				mi = mi + 1;
			}
		} else {
			var extStatics:Array<IrField> = [];
			var mi = 0;
			while (mi < imp.methods.length) {
				var m = imp.methods[mi];
				if (m.isFlow) {
					addError("UNSUPPORTED_ASYNC_FLOW", "flow impl method '" + m.name + "' is not supported in non-async BIR lowering", m.span);
				} else {
					extStatics.push(buildMethodField(m, true, isExtern || m.isExtern, mi, targetName.length > 0 ? targetName : null));
				}
				mi = mi + 1;
			}
			var rawTarget = targetName.length > 0 ? lastSegment(targetName) : "Target";
			var extName = rawTarget + "_Impl_" + Std.string(nextTypeId);
			syntheticDecls.push(IDClass({
				typeId: allocTypeId(),
				fullName: qualify(extName),
				pack: pack,
				name: extName,
				meta: convMeta(imp.attrs),
				metaFlags: isExtern ? DeclMetaFlags.EXTERN : DeclMetaFlags.NONE,
				reprRole: RRExtension,
				capFlags: isExtern ? CapFlags.CAP_EXTERN : CapFlags.NONE,
				classKind: CKExtension,
				typeParams: [],
				superClass: null,
				interfaces: imp.iface != null ? [resolveType(imp.iface)] : [],
				ctor: null,
				fields: [],
				statics: extStatics,
				declOrder: allocDeclOrder(),
				span: convSpan(imp.span)
			}));
		}

		currentSelfFullName = prevSelf;
	}

	function emitTypeAlias(ta:TypeAliasDecl, isExtern:Bool):Void {
		var typeId = allocTypeId();
		var prevTypeParams = currentTypeParams;
		var tparams = buildTypeParams(ta.typeParams, typeId);
		currentTypeParams = tparams;
		var target = resolveType(ta.target);
		var metaFlags = isExtern ? DeclMetaFlags.EXTERN : DeclMetaFlags.NONE;
		if (!isPublicVis(ta.vis)) {
			metaFlags = metaFlags | DeclMetaFlags.PRIVATE;
		}
		typedefDecls.push({
			typeId: typeId,
			fullName: qualify(ta.name),
			pack: pack,
			name: ta.name,
			meta: convMeta(ta.attrs),
			metaFlags: metaFlags,
			typeParams: tparams,
			target: target,
			declOrder: allocDeclOrder(),
			span: convSpan(ta.span)
		});
		currentTypeParams = prevTypeParams;
	}

	function hasSelfParam(fn:FnDecl):Bool {
		var i = 0;
		while (i < fn.params.length) {
			if (fn.params[i].isSelf || fn.params[i].name == "self") {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	function varsToFnArgs(vars:Array<IrVar>):Array<IrFnArg> {
		var out:Array<IrFnArg> = [];
		var i = 0;
		while (i < vars.length) {
			out.push({name: vars[i].name, ty: vars[i].ty, isOptional: false});
			i = i + 1;
		}
		return out;
	}

	function buildMethodField(fn:FnDecl, isStatic:Bool, isExtern:Bool, declOrder:Int, ownerFullName:Null<String>):IrField {
		var prevTypeParams = currentTypeParams;
		if (fn.typeParams.length > 0) {
			var merged:Array<IrTypeParamInfo> = [];
			var pi = 0;
			while (pi < prevTypeParams.length) {
				merged.push(prevTypeParams[pi]);
				pi = pi + 1;
			}
			var fnTps = buildTypeParams(fn.typeParams, nextTypeId);
			var fi = 0;
			while (fi < fnTps.length) {
				merged.push(fnTps[fi]);
				fi = fi + 1;
			}
			currentTypeParams = merged;
		}

		pushScope();
		var args:Array<IrVar> = [];
		var i = 0;
		while (i < fn.params.length) {
			var p = fn.params[i];
			if (!isStatic && (p.isSelf || p.name == "self")) {
				// Bind `self` to ICThis in instance methods (no emitted parameter).
				var selfTy:IrType = ownerFullName != null ? TClass(ownerFullName, []) : TVoid;
				var selfVar = mkVar("self", selfTy, p.isMut, p.isInout, convSpan(p.span));
				bindLocal("self", selfVar);
			} else {
				var pTy = p.ty != null ? resolveType(p.ty) : TInt(32);
				var pVar = mkVar(p.name, pTy, p.isMut, p.isInout, convSpan(p.span));
				args.push(pVar);
				bindLocal(p.name, pVar);
			}
			i = i + 1;
		}

		var retTy = fn.retType != null ? resolveType(fn.retType) : TVoid;
		var bodyExpr:Null<IrExpr> = null;
		if (fn.body != null) {
			bodyExpr = emitFnBody(fn.body, retTy, convSpan(fn.span));
		}
		popScope();
		currentTypeParams = prevTypeParams;

		return {
			name: fn.name,
			meta: convMeta(fn.attrs),
			isPublic: isPublicVis(fn.vis),
			isStatic: isStatic,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: isExtern,
			ty: TFn(varsToFnArgs(args), retTy),
			kind: IFKMethod({
				args: args,
				retTy: retTy,
				body: bodyExpr,
				span: convSpan(fn.span)
			}),
			init: null,
			declOrder: declOrder,
			span: convSpan(fn.span)
		};
	}

	function emitFnBody(body:FnBody, retTy:IrType, sp:IrSpan):IrExpr {
		var prevRetTy = currentFnRetTy;
		currentFnRetTy = retTy;
		var result = switch (body) {
			case FExpr(e):
				var expr = emitExpr(e);
				if (retTy != TVoid && !isReturnExpr(expr)) {
					mkReadExpr(EReturn(expr), TVoid, sp);
				} else {
					expr;
				}
			case FBlock(stmts):
				var irStmts:Array<IrExpr> = [];
				var i = 0;
				while (i < stmts.length) {
					var isLast = (i == stmts.length - 1);
					if (isLast && retTy != TVoid) {
						switch (stmts[i]) {
							case SExpr(e, esp):
								var tail = emitExpr(e);
								if (isReturnExpr(tail)) {
									irStmts.push(tail);
								} else {
									irStmts.push(mkReadExpr(EReturn(tail), TVoid, convSpan(esp)));
								}
							case _:
								irStmts.push(emitStmt(stmts[i]));
						}
					} else {
						irStmts.push(emitStmt(stmts[i]));
					}
					i = i + 1;
				}
				mkReadExpr(EBlock(irStmts), retTy, sp);
		};
		currentFnRetTy = prevRetTy;
		return result;
	}

	function isReturnExpr(e:IrExpr):Bool {
		return switch (e.kind) {
			case EReturn(_): true;
			case _: false;
		};
	}

	function resolveType(ty:TypeExpr):IrType {
		return switch (ty) {
			case TyNamed(path, args, _):
				var joined = path.join(".");
				// Check type parameter in current scope first.
				var tpi = 0;
				while (tpi < currentTypeParams.length) {
					if (currentTypeParams[tpi].name == joined) {
						return TParam(currentTypeParams[tpi]);
					}
					tpi = tpi + 1;
				}
				var rArgs:Array<IrType> = [];
				var ai = 0;
				while (ai < args.length) {
					rArgs.push(resolveType(args[ai]));
					ai = ai + 1;
				}
				switch (joined) {
					case "Unit", "Void":
						TVoid;
					case "Bool":
						TBool;
					case "Int", "I32":
						TInt(32);
					case "I64", "U64":
						TInt(64);
					case "U32":
						TInt(32);
					case "Float", "F64":
						TFloat(FRValue);
					case "F32":
						TFloat(FRValue);
					case "String", "Char", "Decimal":
						TString;
					case "Array":
						needsArrayDecl = true;
						TClass("Array", rArgs.length > 0 ? rArgs : [TInt(32)]);
					case "Option":
						TNull(rArgs.length > 0 ? rArgs[0] : TInt(32));
					case _:
						var sym = findSymbol(joined);
						if (sym != null) {
							switch (sym.kind) {
								case "enum": TEnum(sym.fullName, rArgs);
								case "interface": TInterface(sym.fullName, rArgs);
								case "typedef": TTypedef(allocTypeId(), sym.fullName, rArgs, TError);
								case _: TClass(sym.fullName, rArgs);
							}
						} else {
							TAnon(allocTypeId(), []);
						}
				}
			case TyFn(params, ret, isFlow, sp):
				if (isFlow) {
					addError("UNSUPPORTED_ASYNC_FLOW", "flow function type is not supported in non-async BIR lowering", sp);
				}
				var fnArgs:Array<IrFnArg> = [];
				var pi = 0;
				while (pi < params.length) {
					fnArgs.push({name: "a" + Std.string(pi), ty: resolveType(params[pi]), isOptional: false});
					pi = pi + 1;
				}
				TFn(fnArgs, resolveType(ret));
			case TyTuple(items, _):
				var fields:Array<IrAnonField> = [];
				var ti = 0;
				while (ti < items.length) {
					fields.push({name: "_" + Std.string(ti), ty: resolveType(items[ti]), isOptional: false, isFinal: true});
					ti = ti + 1;
				}
				TAnon(allocTypeId(), fields);
			case TyDyn(iface, _):
				resolveType(iface);
			case TyRecord(fields, _):
				var aFields:Array<IrAnonField> = [];
				var fi = 0;
				while (fi < fields.length) {
					aFields.push({name: fields[fi].name, ty: resolveType(fields[fi].ty), isOptional: false, isFinal: true});
					fi = fi + 1;
				}
				TAnon(allocTypeId(), aFields);
			case TyUnion(left, right, _):
				// Map `T | Unit` / `T | None` to `TNull<T>`.
				switch (right) {
					case TyUnit(_): TNull(resolveType(left));
					case TyNamed(p, _, _) if (p.length == 1 && (p[0] == "Unit" || p[0] == "None" || p[0] == "Null")):
						TNull(resolveType(left));
					case _:
						resolveType(left);
				}
			case TyPlus(left, _, _):
				resolveType(left);
			case TyMinus(left, _, _):
				resolveType(left);
			case TyLiteral(raw, _):
				if (raw == "true" || raw == "false") {
					TBool;
				} else if (raw.length >= 2 && (raw.charAt(0) == "\"" || raw.charAt(0) == "'")) {
					TString;
				} else if (isNumericLiteralRaw(raw)) {
					raw.indexOf(".") >= 0 || raw.indexOf("e") >= 0 || raw.indexOf("E") >= 0 ? TFloat(FRValue) : TInt(32);
				} else {
					TString;
				}
			case TyInout(inner, _):
				resolveType(inner);
			case TyCall(name, _, _):
				var callSym = findSymbol(name);
				if (callSym != null) {
					switch (callSym.kind) {
						case "enum": TEnum(callSym.fullName, []);
						case "interface": TInterface(callSym.fullName, []);
						case "typedef": TTypedef(allocTypeId(), callSym.fullName, [], TError);
						case _: TClass(callSym.fullName, []);
					}
				} else {
					TAnon(allocTypeId(), []);
				}
			case TyArrayLit(items, _):
				needsArrayDecl = true;
				if (items.length == 0) {
					TClass("Array", [TAnon(allocTypeId(), [])]);
				} else {
					var firstElem = resolveType(items[0]);
					var allSame = true;
					var ii = 1;
					while (ii < items.length) {
						if (!irTypesSame(firstElem, resolveType(items[ii]))) {
							allSame = false;
							break;
						}
						ii = ii + 1;
					}
					TClass("Array", [allSame ? firstElem : TAnon(allocTypeId(), [])]);
				}
			case TyMatch(_, arms, _):
				if (arms.length == 0) {
					TVoid;
				} else {
					var firstArm = resolveType(arms[0].body);
					var armsSame = true;
					var mi = 1;
					while (mi < arms.length) {
						if (!irTypesSame(firstArm, resolveType(arms[mi].body))) {
							armsSame = false;
							break;
						}
						mi = mi + 1;
					}
					armsSame ? firstArm : TAnon(allocTypeId(), []);
				}
			case TyIf(cond, thenTy, elseTy, _):
				switch (cond) {
					case EBool(true, _):
						resolveType(thenTy);
					case EBool(false, _):
						elseTy != null ? resolveType(elseTy) : TVoid;
					case _:
						var thenIr = resolveType(thenTy);
						if (elseTy == null) {
							thenIr;
						} else {
							var elseIr = resolveType(elseTy);
							irTypesSame(thenIr, elseIr) ? thenIr : TAnon(allocTypeId(), []);
						}
				}
			case TySelf(_):
				currentSelfFullName != null ? TClass(currentSelfFullName, []) : TVoid;
			case TyUnit(_):
				TVoid;
		};
	}

	static function isNumericLiteralRaw(raw:String):Bool {
		if (raw.length == 0) return false;
		var i = 0;
		if (raw.charAt(0) == "-") {
			if (raw.length == 1) return false;
			i = 1;
		}
		var sawDigit = false;
		while (i < raw.length) {
			var c = raw.charCodeAt(i);
			if (c >= 48 && c <= 57) {
				sawDigit = true;
			} else if (c == 46 || c == 101 || c == 69 || c == 43 || c == 45 || c == 95) {
				// '.', 'e', 'E', '+', '-', '_'
			} else {
				return false;
			}
			i = i + 1;
		}
		return sawDigit;
	}

	function irTypeArgsSame(aa:Array<IrType>, ab:Array<IrType>):Bool {
		if (aa.length != ab.length) return false;
		var i = 0;
		while (i < aa.length) {
			if (!irTypesSame(aa[i], ab[i])) return false;
			i = i + 1;
		}
		return true;
	}

	function irTypesSame(a:IrType, b:IrType):Bool {
		return switch (a) {
			case TVoid:
				switch (b) {
					case TVoid: true;
					case _: false;
				}
			case TBool:
				switch (b) {
					case TBool: true;
					case _: false;
				}
			case TString:
				switch (b) {
					case TString: true;
					case _: false;
				}
			case TInt(wa):
				switch (b) {
					case TInt(wb): wa == wb;
					case _: false;
				}
			case TFloat(ra):
				switch (b) {
					case TFloat(rb): ra == rb;
					case _: false;
				}
			case TNull(ia):
				switch (b) {
					case TNull(ib): irTypesSame(ia, ib);
					case _: false;
				}
			case TClass(na, aa):
				switch (b) {
					case TClass(nb, ab): na == nb && irTypeArgsSame(aa, ab);
					case _: false;
				}
			case TEnum(na, aa):
				switch (b) {
					case TEnum(nb, ab): na == nb && irTypeArgsSame(aa, ab);
					case _: false;
				}
			case TInterface(na, aa):
				switch (b) {
					case TInterface(nb, ab): na == nb && irTypeArgsSame(aa, ab);
					case _: false;
				}
			case TAbstract(na, aa, ua):
				switch (b) {
					case TAbstract(nb, ab, ub): na == nb && irTypeArgsSame(aa, ab) && irTypesSame(ua, ub);
					case _: false;
				}
			case TTypedef(ida, na, aa, _):
				switch (b) {
					case TTypedef(idb, nb, ab, _): ida == idb && na == nb && irTypeArgsSame(aa, ab);
					case _: false;
				}
			case TFn(argsA, retA):
				switch (b) {
					case TFn(argsB, retB):
						if (argsA.length != argsB.length || !irTypesSame(retA, retB)) {
							false;
						} else {
							var same = true;
							var i = 0;
							while (i < argsA.length) {
								if (!irTypesSame(argsA[i].ty, argsB[i].ty)) {
									same = false;
									break;
								}
								i = i + 1;
							}
							same;
						}
					case _: false;
				}
			case TParam(pa):
				switch (b) {
					case TParam(pb): pa.name == pb.name && pa.ownerId == pb.ownerId;
					case _: false;
				}
			case TTypeRef(ta):
				switch (b) {
					case TTypeRef(tb): irTypesSame(ta, tb);
					case _: false;
				}
			case TAnon(ida, fa):
				switch (b) {
					case TAnon(idb, fb):
						if (ida != idb || fa.length != fb.length) {
							false;
						} else {
							var same = true;
							var i = 0;
							while (i < fa.length) {
								var af = fa[i];
								var bf = fb[i];
								if (af.name != bf.name
									|| af.isOptional != bf.isOptional
									|| af.isFinal != bf.isFinal
									|| !irTypesSame(af.ty, bf.ty)) {
									same = false;
									break;
								}
								i = i + 1;
							}
							same;
						}
					case _: false;
				}
			case TError:
				switch (b) {
					case TError: true;
					case _: false;
				}
			case _: false;
		};
	}

	function emitStmt(stmt:Stmt):IrExpr {
		return switch (stmt) {
			case SLet(pat, ty, init, _, sp):
				var irSp = convSpan(sp);
				var initExpr = emitExpr(init);
				var vTy = ty != null ? resolveType(ty) : initExpr.ty;
				switch (pat) {
					case PIdent(name, _):
						var v = mkVar(name, vTy, false, false, irSp);
						bindLocal(name, v);
						mkReadExpr(EVar(v, initExpr), TVoid, irSp);
					case PWildcard(_):
						var v = mkVar("_unused" + Std.string(nextVarId), vTy, false, false, irSp);
						mkReadExpr(EVar(v, initExpr), TVoid, irSp);
					case _:
						var tmp = mkVar("_pat" + Std.string(nextVarId), vTy, false, false, irSp);
						var stmts:Array<IrExpr> = [mkReadExpr(EVar(tmp, initExpr), TVoid, irSp)];
						emitPatternBindings(pat, mkReadExpr(ELocal(tmp), vTy, irSp), stmts, irSp);
						mkReadExpr(EBlock(stmts), TVoid, irSp);
				}
			case SVar(name, ty, init, sp):
				var irSp = convSpan(sp);
				var initExpr = emitExpr(init);
				var vTy = ty != null ? resolveType(ty) : initExpr.ty;
				var v = mkVar(name, vTy, true, false, irSp);
				bindLocal(name, v);
				mkReadExpr(EVar(v, initExpr), TVoid, irSp);
			case SAssign(target, op, value, sp):
				var irSp = convSpan(sp);
				var lhs = emitExpr(target);
				var rhs = emitExpr(value);
				var irOp:IrBinOp = switch (op) {
					case AEq: BOAssign;
					case APlusEq: BOAssignOp(BOAdd);
					case AMinusEq: BOAssignOp(BOSub);
					case AStarEq: BOAssignOp(BOMul);
					case ASlashEq: BOAssignOp(BODiv);
					case APercentEq: BOAssignOp(BOMod);
				};
				mkReadExpr(EBinOp(irOp, lhs, rhs), lhs.ty, irSp);
			case SExpr(expr, _):
				emitExpr(expr);
			case SReturn(value, sp):
				emitReturnWithDefers(value, convSpan(sp));
			case SBreak(value, sp):
				if (value != null) {
					addError("UNSUPPORTED_LABELED_BREAK", "break with a value or label is not supported in BIR lowering", sp);
					mkReadExpr(EConst(ICNull), TVoid, convSpan(sp));
				} else {
					emitLoopJumpWithDefers(EBreak, convSpan(sp));
				}
			case SContinue(sp):
				emitLoopJumpWithDefers(EContinue, convSpan(sp));
			case SDefer(deferStmt, sp):
				if (scopeDefers.length == 0) {
					pushScope();
				}
				scopeDefers[scopeDefers.length - 1].push(deferStmt);
				mkReadExpr(EBlock([]), TVoid, convSpan(sp));
			case SWhile(cond, body, sp):
				var irSp = convSpan(sp);
				var condExpr = emitExpr(cond);
				pushScope();
				loopScopeDepths.push(scopeDefers.length - 1);
				var bodyExpr = emitStmtListBlock(body, irSp);
				loopScopeDepths.pop();
				popScope();
				mkReadExpr(EWhile(condExpr, bodyExpr, false), TVoid, irSp);
			case SLoop(body, sp):
				var irSp = convSpan(sp);
				var trueExpr = mkReadExpr(EConst(ICBool(true)), TBool, irSp);
				pushScope();
				loopScopeDepths.push(scopeDefers.length - 1);
				var bodyExpr = emitStmtListBlock(body, irSp);
				loopScopeDepths.pop();
				popScope();
				mkReadExpr(EWhile(trueExpr, bodyExpr, false), TVoid, irSp);
			case SFor(pat, iter, body, sp):
				emitForStmt(pat, iter, body, convSpan(sp));
			case SCheckpoint(_, sp):
				addError("UNSUPPORTED_ASYNC_CHECKPOINT", "checkpoint statement is not supported in non-async BIR lowering", sp);
				mkReadExpr(EConst(ICNull), TVoid, convSpan(sp));
			case SEmit(_, _, sp):
				addError("UNSUPPORTED_ASYNC_EMIT", "emit statement is not supported in non-async BIR lowering", sp);
				mkReadExpr(EConst(ICNull), TVoid, convSpan(sp));
		};
	}

	function emitForStmt(pat:Pattern, iter:Expr, body:Array<Stmt>, irSp:IrSpan):IrExpr {
		var iterName = switch (pat) {
			case PIdent(n, _): n;
			case _: "_i" + Std.string(nextVarId);
		};
		switch (iter) {
			case EBinary(OpRange, start, end, _):
				var sExpr = emitExpr(start);
				var eExpr = emitExpr(end);
				var iv = mkVar(iterName, TInt(32), false, false, irSp);
				pushScope();
				loopScopeDepths.push(scopeDefers.length - 1);
				bindLocal(iterName, iv);
				var bExpr = emitStmtListBlock(body, irSp);
				loopScopeDepths.pop();
				popScope();
				return mkReadExpr(ERangeFor(iv, sExpr, eExpr, bExpr), TVoid, irSp);
			case EBinary(OpRangeEq, start, end, _):
				var sExpr = emitExpr(start);
				var eRaw = emitExpr(end);
				var eExpr = mkReadExpr(EBinOp(BOAdd, eRaw, mkReadExpr(EConst(ICInt(1)), TInt(32), irSp)), TInt(32), irSp);
				var iv = mkVar(iterName, TInt(32), false, false, irSp);
				pushScope();
				loopScopeDepths.push(scopeDefers.length - 1);
				bindLocal(iterName, iv);
				var bExpr = emitStmtListBlock(body, irSp);
				loopScopeDepths.pop();
				popScope();
				return mkReadExpr(ERangeFor(iv, sExpr, eExpr, bExpr), TVoid, irSp);
			case _:
				var arrExpr = emitExpr(iter);
				var arrVar = mkVar("_arr" + Std.string(nextVarId), arrExpr.ty, false, false, irSp);
				var idxVar = mkVar("_idx" + Std.string(nextVarId), TInt(32), true, false, irSp);
				var lenExpr = mkReadExpr(EField(mkReadExpr(ELocal(arrVar), arrVar.ty, irSp), "length", false), TInt(32), irSp);
				var condExpr = mkReadExpr(EBinOp(BOLt, mkReadExpr(ELocal(idxVar), TInt(32), irSp), lenExpr), TBool, irSp);
				pushScope();
				loopScopeDepths.push(scopeDefers.length - 1);
				var elemTy:IrType = switch (arrExpr.ty) {
					case TClass(_, params) if (params.length > 0): params[0];
					case _: TInt(32);
				};
				var elemExpr = mkReadExpr(EArray(mkReadExpr(ELocal(arrVar), arrVar.ty, irSp), mkReadExpr(ELocal(idxVar), TInt(32), irSp)), elemTy, irSp);
				var iv = mkVar(iterName, elemTy, false, false, irSp);
				bindLocal(iterName, iv);
				var bStmts:Array<IrExpr> = [mkReadExpr(EVar(iv, elemExpr), TVoid, irSp)];
				var bi = 0;
				while (bi < body.length) {
					bStmts.push(emitStmt(body[bi]));
					bi = bi + 1;
				}
				bStmts.push(mkReadExpr(EUnOp(UOIncrement, true, mkReadExpr(ELocal(idxVar), TInt(32), irSp)), TInt(32), irSp));
				emitCurrentScopeDefers(bStmts);
				loopScopeDepths.pop();
				popScope();
				var loopExpr = mkReadExpr(EWhile(condExpr, mkReadExpr(EBlock(bStmts), TVoid, irSp), false), TVoid, irSp);
				return mkReadExpr(EBlock([
					mkReadExpr(EVar(arrVar, arrExpr), TVoid, irSp),
					mkReadExpr(EVar(idxVar, mkReadExpr(EConst(ICInt(0)), TInt(32), irSp)), TVoid, irSp),
					loopExpr
				]), TVoid, irSp);
		}
	}

	function emitStmtListBlock(stmts:Array<Stmt>, irSp:IrSpan):IrExpr {
		var out:Array<IrExpr> = [];
		var i = 0;
		while (i < stmts.length) {
			out.push(emitStmt(stmts[i]));
			i = i + 1;
		}
		if (out.length == 0 || !isTerminatorExpr(out[out.length - 1])) {
			emitCurrentScopeDefers(out);
		}
		return mkReadExpr(EBlock(out), TVoid, irSp);
	}

	function emitPatternBindings(pat:Pattern, target:IrExpr, out:Array<IrExpr>, irSp:IrSpan):Void {
		switch (pat) {
			case PIdent(name, psp):
				var v = mkVar(name, target.ty, false, false, convSpan(psp));
				bindLocal(name, v);
				out.push(mkReadExpr(EVar(v, target), TVoid, convSpan(psp)));
			case PTuple(items, _):
				var i = 0;
				while (i < items.length) {
					var fName = "_" + Std.string(i);
					var fExpr = mkReadExpr(EField(target, fName, false), TInt(32), irSp);
					emitPatternBindings(items[i], fExpr, out, irSp);
					i = i + 1;
				}
			case PRecord(_, fields, _, _):
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					var fExpr = mkReadExpr(EField(target, f.name, false), TInt(32), convSpan(f.span));
					if (f.pat != null) {
						emitPatternBindings(f.pat, fExpr, out, convSpan(f.span));
					} else {
						var v = mkVar(f.name, fExpr.ty, false, false, convSpan(f.span));
						bindLocal(f.name, v);
						out.push(mkReadExpr(EVar(v, fExpr), TVoid, convSpan(f.span)));
					}
					i = i + 1;
				}
			case PWildcard(_), PLit(_, _), PVariant(_, _, _, _), POr(_, _, _):
		}
	}

	function parseIntRaw(raw:String):Int {
		var clean = "";
		var i = 0;
		while (i < raw.length) {
			var ch = raw.charAt(i);
			if (ch != "_") {
				clean = clean + ch;
			}
			i = i + 1;
		}
		var parsed = Std.parseInt(clean);
		return parsed != null ? parsed : 0;
	}

	function inferExprType(e:Expr):IrType {
		return switch (e) {
			case EInt(_, suffix, _):
				switch (suffix) {
					case SI64, SU64: TInt(64);
					case SF32, SF64: TFloat(FRValue);
					case SDecimal: TString;
					case _: TInt(32);
				}
			case EFloat(_, _, _): TFloat(FRValue);
			case EBool(_, _): TBool;
			case EString(_, _, _), EInterpString(_, _), EChar(_, _): TString;
			case EUnit(_): TVoid;
			case EArray(items, _):
				needsArrayDecl = true;
				var elemTy:IrType = items.length > 0 ? inferExprType(items[0]) : TInt(32);
				TClass("Array", [elemTy]);
			case EIdent(name, _):
				var lv = lookupLocal(name);
				if (lv != null) {
					lv.ty;
				} else {
					var st = findTopStatic(name);
					if (st != null) st.ty else TInt(32);
				}
			case _: TInt(32);
		};
	}

	function classifyCast(fromTy:IrType, toTy:IrType):CastKind {
		var fromNum = isNumericType(fromTy);
		var toNum = isNumericType(toTy);
		if (fromNum && toNum) {
			return CKNumericConvert;
		}
		switch (fromTy) {
			case TClass(fn1, _):
				switch (toTy) {
					case TClass(fn2, _):
						if (fn1 == "Array" && fn2 == "Array") {
							return CKArrayBoundary;
						}
						if (fn1 == fn2) {
							return CKTransparent;
						}
					case _:
				}
			case _:
		}
		return CKDowncast;
	}

	function isNumericType(ty:IrType):Bool {
		return switch (ty) {
			case TInt(_), TFloat(_): true;
			case _: false;
		};
	}

	function emitExpr(e:Expr):IrExpr {
		return switch (e) {
			case EInt(raw, suffix, sp):
				var irSp = convSpan(sp);
				var ty:IrType = switch (suffix) {
					case SI64, SU64: TInt(64);
					case SF32, SF64: TFloat(FRValue);
					case SDecimal: TString;
					case _: TInt(32);
				};
				switch (ty) {
					case TFloat(_): mkReadExpr(EConst(ICFloat(raw)), ty, irSp);
					case TString: mkReadExpr(EConst(ICString(raw)), ty, irSp);
					case _: mkReadExpr(EConst(ICInt(parseIntRaw(raw))), ty, irSp);
				}
			case EFloat(raw, _, sp):
				mkExpr(EConst(ICFloat(raw)), TFloat(FRValue), convSpan(sp), FRValue, UMRead);
			case EBool(value, sp):
				mkReadExpr(EConst(ICBool(value)), TBool, convSpan(sp));
			case EString(value, _, sp):
				mkReadExpr(EConst(ICString(value)), TString, convSpan(sp));
			case EBytes(value, sp):
				var irSp = convSpan(sp);
				needsArrayDecl = true;
				var bytes:Array<IrExpr> = [];
				var bi = 0;
				while (bi < value.length) {
					var code = value.charCodeAt(bi);
					bytes.push(mkReadExpr(EConst(ICInt(code != null ? (code & 0xFF) : 0)), TInt(32), irSp));
					bi = bi + 1;
				}
				mkReadExpr(EArrayDecl(bytes), TClass("Array", [TInt(32)]), irSp);
			case EChar(value, sp):
				mkReadExpr(EConst(ICString(value)), TString, convSpan(sp));
			case EUnit(sp):
				mkReadExpr(EConst(ICNull), TVoid, convSpan(sp));
			case EInterpString(parts, sp):
				var irSp = convSpan(sp);
				if (parts.length == 0) {
					return mkReadExpr(EConst(ICString("")), TString, irSp);
				}
				var acc:Null<IrExpr> = null;
				var i = 0;
				while (i < parts.length) {
					var piece:IrExpr = switch (parts[i]) {
						case SPLit(text):
							mkReadExpr(EConst(ICString(text)), TString, irSp);
						case SPExpr(sub):
							emitExpr(sub);
					};
					acc = acc == null ? piece : mkReadExpr(EBinOp(BOAdd, acc, piece), TString, irSp);
					i = i + 1;
				}
				acc != null ? acc : mkReadExpr(EConst(ICString("")), TString, irSp);
			case EIdent(name, sp):
				var irSp = convSpan(sp);
				if (name == "self" && currentSelfFullName != null) {
					return mkReadExpr(EConst(ICThis), TClass(currentSelfFullName, []), irSp);
				}
				var lv = lookupLocal(name);
				if (lv != null) {
					return mkReadExpr(ELocal(lv), lv.ty, irSp);
				}
				var st = findTopStatic(name);
				if (st != null) {
					return mkReadExpr(EField(mkReadExpr(ETypeExpr(topClassFullName), TTypeRef(TClass(topClassFullName, [])), irSp), name, true), st.ty, irSp);
				}
				var sym = findSymbol(name);
				if (sym != null) {
					var tRef:IrType = switch (sym.kind) {
						case "enum": TEnum(sym.fullName, []);
						case "interface": TInterface(sym.fullName, []);
						case _: TClass(sym.fullName, []);
					};
					return mkReadExpr(ETypeExpr(sym.fullName), TTypeRef(tRef), irSp);
				}
				addError("UNKNOWN_IDENT", "unknown identifier '" + name + "'", sp);
				mkReadExpr(EConst(ICNull), TVoid, irSp);
			case ESpecial(name, sp):
				var irSp = convSpan(sp);
				if (name == "self" && currentSelfFullName != null) {
					mkReadExpr(EConst(ICThis), TClass(currentSelfFullName, []), irSp);
				} else {
					mkReadExpr(EConst(ICNull), TVoid, irSp);
				}
			case EField(obj, field, sp):
				var irSp = convSpan(sp);
				var target = emitExpr(obj);
				var isStatic = switch (target.kind) {
					case ETypeExpr(_): true;
					case _: false;
				};
				var fTy = inferFieldType(target.ty, field);
				mkReadExpr(EField(target, field, isStatic), fTy, irSp);
			case EIndex(obj, index, sp):
				var irSp = convSpan(sp);
				var target = emitExpr(obj);
				var idx = emitExpr(index);
				var elemTy:IrType = switch (target.ty) {
					case TClass(_, params) if (params.length > 0): params[0];
					case _:
						addError("UNKNOWN_INDEX_TYPE", "cannot infer element type for index expression", sp);
						TVoid;
				};
				mkReadExpr(EArray(target, idx), elemTy, irSp);
			case ECall(callee, _, args, sp):
				var irSp = convSpan(sp);
				var irArgs:Array<IrExpr> = [];
				var ai = 0;
				while (ai < args.length) {
					irArgs.push(emitExpr(args[ai].value));
					ai = ai + 1;
				}
				var calleeExpr = emitExpr(callee);
				var retTy:IrType = switch (calleeExpr.ty) {
					case TFn(_, r): r;
					case _:
						addError("UNKNOWN_CALL_RETURN_TYPE", "cannot infer return type for call expression", sp);
						TVoid;
				};
				mkReadExpr(ECall(calleeExpr, irArgs), retTy, irSp);
			case EUnary(op, operand, sp):
				var irSp = convSpan(sp);
				var inner = emitExpr(operand);
				var irOp:IrUnOp = switch (op) {
					case UNeg: UONeg;
					case UNot: UONot;
					case UBitNot: UONegBits;
				};
				var resTy:IrType = switch (op) {
					case UNot: TBool;
					case _: inner.ty;
				};
				mkReadExpr(EUnOp(irOp, false, inner), resTy, irSp);
			case EBinary(op, left, right, sp):
				emitBinary(op, left, right, convSpan(sp));
			case ETry(operand, sp):
				var irSp = convSpan(sp);
				var innerExpr = emitExpr(operand);
				var enName = "";
				var okTy:IrType = TVoid;
				var errTy:IrType = TVoid;
				switch (innerExpr.ty) {
					case TEnum(en, args) if (args.length == 2 && isResultEnum(en)):
						enName = en;
						okTy = args[0];
						errTy = args[1];
					case _:
						addError("INVALID_TRY_OPERAND", "try operator '?' requires a 2-argument Result enum (Ok at 0, Err at 1)", sp);
						return mkReadExpr(EConst(ICNull), TVoid, irSp);
				}
				var retEn = "";
				var retOkTy:IrType = TVoid;
				var retErrPayloadTy:IrType = TVoid;
				var retValid = false;
				if (currentFnRetTy != null) {
					switch (currentFnRetTy) {
						case TEnum(rEn, rArgs) if (rArgs.length == 2 && isResultEnum(rEn)):
							retEn = rEn;
							retOkTy = rArgs[0];
							retErrPayloadTy = rArgs[1];
							retValid = true;
						case _:
					}
				}
				if (!retValid) {
					addError("INVALID_TRY_RETURN", "try operator '?' requires enclosing function to return a compatible Result enum", sp);
					return mkReadExpr(EConst(ICNull), TVoid, irSp);
				}
				if (!irTypesSame(errTy, retErrPayloadTy)) {
					addError("TYPE_MISMATCH", "try operator '?' error type is incompatible with enclosing function Result error type", sp);
					return mkReadExpr(EConst(ICNull), TVoid, irSp);
				}
				var retErrTy = TEnum(retEn, [retOkTy, retErrPayloadTy]);
				var tmp = mkVar("_try" + Std.string(allocVarId()), innerExpr.ty, false, false, irSp);
				var tmpRef = mkReadExpr(ELocal(tmp), innerExpr.ty, irSp);
				var okVal = mkReadExpr(EEnumParameter(tmpRef, enName, "Ok", 0), okTy, irSp);
				var errVal = mkReadExpr(EEnumParameter(tmpRef, enName, "Err", 0), errTy, irSp);
				var errCtorRef = mkReadExpr(
					EField(mkReadExpr(ETypeExpr(retEn), TTypeRef(retErrTy), irSp), "Err", true),
					TFn([{name: "_0", ty: retErrPayloadTy, isOptional: false}], retErrTy),
					irSp
				);
				var errExpr = mkReadExpr(ECall(errCtorRef, [errVal]), retErrTy, irSp);
				var retErr = emitReturnExprWithDefers(errExpr, irSp);
				var sw = mkReadExpr(
					ESwitch(
						mkReadExpr(EEnumIndex(tmpRef), TInt(32), irSp),
						[
							{ values: [mkReadExpr(EConst(ICInt(0)), TInt(32), irSp)], body: okVal, span: irSp },
							{ values: [mkReadExpr(EConst(ICInt(1)), TInt(32), irSp)], body: retErr, span: irSp }
						],
						null,
						true
					),
					okTy,
					irSp
				);
				mkReadExpr(EBlock([mkReadExpr(EVar(tmp, innerExpr), TVoid, irSp), sw]), okTy, irSp);
			case EAwait(_, sp):
				addError("UNSUPPORTED_ASYNC_AWAIT", "await expression is not supported in non-async BIR lowering", sp);
				mkReadExpr(EConst(ICNull), TVoid, convSpan(sp));
			case EBlock(stmts, tail, sp):
				var irSp = convSpan(sp);
				pushScope();
				var out:Array<IrExpr> = [];
				var i = 0;
				while (i < stmts.length) {
					out.push(emitStmt(stmts[i]));
					i = i + 1;
				}
				var resTy:IrType = TVoid;
				if (tail != null) {
					var tExpr = emitExpr(tail);
					resTy = tExpr.ty;
					if (currentScopeHasDefers() && !irTypesSame(resTy, TVoid)) {
						var tailTmp = mkVar("_blk" + Std.string(allocVarId()), resTy, false, false, irSp);
						out.push(mkReadExpr(EVar(tailTmp, tExpr), TVoid, irSp));
						emitCurrentScopeDefers(out);
						out.push(mkReadExpr(ELocal(tailTmp), resTy, irSp));
					} else {
						out.push(tExpr);
						if (out.length == 0 || !isTerminatorExpr(out[out.length - 1])) {
							emitCurrentScopeDefers(out);
						}
					}
				} else {
					if (out.length == 0 || !isTerminatorExpr(out[out.length - 1])) {
						emitCurrentScopeDefers(out);
					}
				}
				popScope();
				mkReadExpr(EBlock(out), resTy, irSp);
			case EIf(cond, thenBranch, elseBranch, sp):
				var irSp = convSpan(sp);
				var condExpr = emitExpr(cond);
				pushScope();
				var thenExpr = emitStmtListAsValue(thenBranch, irSp);
				popScope();
				var elseExpr:Null<IrExpr> = elseBranch != null ? emitExpr(elseBranch) : null;
				var resTy:IrType = if (elseExpr == null) {
					TVoid;
				} else if (irTypesSame(thenExpr.ty, elseExpr.ty)) {
					thenExpr.ty;
				} else if (isDivergingExpr(thenExpr) && !isDivergingExpr(elseExpr)) {
					elseExpr.ty;
				} else if (isDivergingExpr(elseExpr) && !isDivergingExpr(thenExpr)) {
					thenExpr.ty;
				} else {
					addError("TYPE_MISMATCH", "if branch types do not match", sp);
					TVoid;
				};
				mkReadExpr(EIf(condExpr, thenExpr, elseExpr), resTy, irSp);
			case EMatch(scrutinee, arms, sp):
				emitMatch(scrutinee, arms, convSpan(sp), sp);
			case ERace(_, sp):
				addError("UNSUPPORTED_ASYNC_RACE", "race expression is not supported in non-async BIR lowering", sp);
				mkReadExpr(EConst(ICNull), TVoid, convSpan(sp));
			case EClosure(params, retType, isFlow, body, sp):
				var irSp = convSpan(sp);
				if (isFlow) {
					addError("UNSUPPORTED_ASYNC_FLOW", "flow closure is not supported in non-async BIR lowering", sp);
					return mkReadExpr(EConst(ICNull), TVoid, irSp);
				}
				pushScope();
				var cArgs:Array<IrVar> = [];
				var pi = 0;
				while (pi < params.length) {
					var p = params[pi];
					var pTy = p.ty != null ? resolveType(p.ty) : TInt(32);
					var pVar = mkVar(p.name, pTy, p.isMut, p.isInout, convSpan(p.span));
					cArgs.push(pVar);
					bindLocal(p.name, pVar);
					pi = pi + 1;
				}
				var rTy = retType != null ? resolveType(retType) : TInt(32);
				var bExpr = emitFnBody(body, rTy, irSp);
				popScope();
				var fnTy = TFn(varsToFnArgs(cArgs), rTy);
				mkReadExpr(EFunction({args: cArgs, retTy: rTy, body: bExpr, span: irSp}), fnTy, irSp);
			case ERecordInit(path, fields, sp):
				emitRecordInit(path, fields, convSpan(sp));
			case EArray(items, sp):
				var irSp = convSpan(sp);
				needsArrayDecl = true;
				var els:Array<IrExpr> = [];
				var elemTy:IrType = TInt(32);
				var i = 0;
				while (i < items.length) {
					var el = emitExpr(items[i]);
					if (i == 0) {
						elemTy = el.ty;
					}
					els.push(el);
					i = i + 1;
				}
				mkReadExpr(EArrayDecl(els), TClass("Array", [elemTy]), irSp);
			case ETuple(items, sp):
				var irSp = convSpan(sp);
				var tid = allocTypeId();
				var objFields:Array<IrObjectField> = [];
				var anonFields:Array<IrAnonField> = [];
				var i = 0;
				while (i < items.length) {
					var el = emitExpr(items[i]);
					var fName = "_" + Std.string(i);
					objFields.push({name: fName, expr: el, span: irSp});
					anonFields.push({name: fName, ty: el.ty, isOptional: false, isFinal: true});
					i = i + 1;
				}
				mkReadExpr(EObjectDecl(tid, objFields), TAnon(tid, anonFields), irSp);
			case EMap(entries, sp):
				var irSp = convSpan(sp);
				if (entries.length == 0) {
					addError("UNTYPED_EMPTY_MAP", "empty map literal requires an explicit expected type", sp);
					return mkReadExpr(EConst(ICNull), TVoid, irSp);
				}
				needsHashMapDecl = true;
				var kTy:IrType = TVoid;
				var vTy:IrType = TVoid;
				var keyExprs:Array<IrExpr> = [];
				var valExprs:Array<IrExpr> = [];
				var i = 0;
				while (i < entries.length) {
					var ke = emitExpr(entries[i].key);
					var ve = emitExpr(entries[i].value);
					if (i == 0) {
						kTy = ke.ty;
						vTy = ve.ty;
					} else {
						if (!irTypesSame(ke.ty, kTy)) {
							addError("TYPE_MISMATCH", "map entry key type does not match first entry", sp);
						}
						if (!irTypesSame(ve.ty, vTy)) {
							addError("TYPE_MISMATCH", "map entry value type does not match first entry", sp);
						}
					}
					keyExprs.push(ke);
					valExprs.push(ve);
					i = i + 1;
				}
				var mapTy = TClass("std.HashMap", [kTy, vTy]);
				var mapVar = mkVar("_map" + Std.string(allocVarId()), mapTy, false, false, irSp);
				var mapRef = mkReadExpr(ELocal(mapVar), mapTy, irSp);
				var stmts:Array<IrExpr> = [
					mkReadExpr(EVar(mapVar, mkReadExpr(ENew("std.HashMap", [kTy, vTy], []), mapTy, irSp)), TVoid, irSp)
				];
				var setTy = TFn([{name: "key", ty: kTy, isOptional: false}, {name: "value", ty: vTy, isOptional: false}], TVoid);
				var j = 0;
				while (j < keyExprs.length) {
					stmts.push(mkReadExpr(
						ECall(
							mkReadExpr(EField(mapRef, "set", false), setTy, irSp),
							[keyExprs[j], valExprs[j]]
						),
						TVoid,
						irSp
					));
					j = j + 1;
				}
				stmts.push(mapRef);
				mkReadExpr(EBlock(stmts), mapTy, irSp);
			case EReturn(value, sp):
				emitReturnWithDefers(value, convSpan(sp));
			case EBreak(value, sp):
				if (value != null) {
					addError("UNSUPPORTED_LABELED_BREAK", "break with a value or label is not supported in BIR lowering", sp);
					mkReadExpr(EConst(ICNull), TVoid, convSpan(sp));
				} else {
					emitLoopJumpWithDefers(EBreak, convSpan(sp));
				}
			case EContinue(sp):
				emitLoopJumpWithDefers(EContinue, convSpan(sp));
			case EAs(inner, ty, sp):
				var irSp = convSpan(sp);
				var innerExpr = emitExpr(inner);
				var targetTy = resolveType(ty);
				var kind = classifyCast(innerExpr.ty, targetTy);
				mkReadExpr(ECast(innerExpr, targetTy, kind), targetTy, irSp);
			case EFlowBlock(name, _, _, sp):
				addError("UNSUPPORTED_ASYNC_FLOW_BLOCK", "flow block '" + name + "' is not supported in non-async BIR lowering", sp);
				mkReadExpr(EConst(ICNull), TVoid, convSpan(sp));
			case ESpawn(_, sp):
				addError("UNSUPPORTED_ASYNC_SPAWN", "spawn expression is not supported in non-async BIR lowering", sp);
				mkReadExpr(EConst(ICNull), TVoid, convSpan(sp));
			case ECancelFlow(name, sp):
				addError("UNSUPPORTED_ASYNC_CANCEL", "cancel expression '" + name + "' is not supported in non-async BIR lowering", sp);
				mkReadExpr(EConst(ICNull), TVoid, convSpan(sp));
			case EJoin(_, sp):
				addError("UNSUPPORTED_ASYNC_JOIN", "join expression is not supported in non-async BIR lowering", sp);
				mkReadExpr(EConst(ICNull), TVoid, convSpan(sp));
		};
	}

	function emitStmtListAsValue(stmts:Array<Stmt>, irSp:IrSpan):IrExpr {
		if (stmts.length == 0) {
			return mkReadExpr(EBlock([]), TVoid, irSp);
		}
		var out:Array<IrExpr> = [];
		var resTy:IrType = TVoid;
		var i = 0;
		while (i < stmts.length) {
			var se = emitStmt(stmts[i]);
			if (i == stmts.length - 1) {
				resTy = se.ty;
				if (currentScopeHasDefers() && !irTypesSame(resTy, TVoid)) {
					var valTmp = mkVar("_val" + Std.string(allocVarId()), resTy, false, false, irSp);
					out.push(mkReadExpr(EVar(valTmp, se), TVoid, irSp));
					emitCurrentScopeDefers(out);
					out.push(mkReadExpr(ELocal(valTmp), resTy, irSp));
				} else {
					out.push(se);
					if (out.length == 0 || !isTerminatorExpr(out[out.length - 1])) {
						emitCurrentScopeDefers(out);
					}
				}
			} else {
				out.push(se);
			}
			i = i + 1;
		}
		return mkReadExpr(EBlock(out), resTy, irSp);
	}

	function emitBinary(op:BinOp, left:Expr, right:Expr, irSp:IrSpan):IrExpr {
		if (op == OpPipe) {
			var lhs = emitExpr(left);
			return switch (right) {
				case ECall(callee, _, args, _):
					var cExpr = emitExpr(callee);
					var callArgs:Array<IrExpr> = [lhs];
					var ai = 0;
					while (ai < args.length) {
						callArgs.push(emitExpr(args[ai].value));
						ai = ai + 1;
					}
					mkReadExpr(ECall(cExpr, callArgs), TInt(32), irSp);
				case _:
					var cExpr = emitExpr(right);
					mkReadExpr(ECall(cExpr, [lhs]), TInt(32), irSp);
			};
		}
		var lhs = emitExpr(left);
		var rhs = emitExpr(right);
		var irOp:IrBinOp = switch (op) {
			case OpAdd: BOAdd;
			case OpSub: BOSub;
			case OpMul: BOMul;
			case OpDiv: BODiv;
			case OpMod: BOMod;
			case OpEq: BOEq;
			case OpNotEq: BONotEq;
			case OpLt: BOLt;
			case OpLtEq: BOLtEq;
			case OpGt: BOGt;
			case OpGtEq: BOGtEq;
			case OpAnd: BOBoolAnd;
			case OpOr: BOBoolOr;
			case OpBitAnd: BOAnd;
			case OpBitOr: BOOr;
			case OpBitXor: BOXor;
			case OpShl: BOShl;
			case OpShr: BOShr;
			case OpUShr: BOUShr;
			case OpRange, OpRangeEq: BOInterval;
			case OpPipe: BOArrow;
			case OpIs, OpSpaceship, OpNullCoalesce: BOEq;
		};
		var resTy:IrType = switch (op) {
			case OpEq, OpNotEq, OpLt, OpLtEq, OpGt, OpGtEq, OpAnd, OpOr, OpIs: TBool;
			case OpAdd:
				if (lhs.ty == TString || rhs.ty == TString) TString else lhs.ty;
			case OpDiv:
				TFloat(FRValue);
			case _:
				lhs.ty;
		};
		return mkReadExpr(EBinOp(irOp, lhs, rhs), resTy, irSp);
	}

	function emitRecordInit(path:Null<Array<String>>, fields:Array<FieldInit>, irSp:IrSpan):IrExpr {
		if (path != null && path.length > 0) {
			var joined = path.join(".");
			var sym = findSymbol(joined);
			if (sym != null && sym.kind == "class") {
				var rInfo = findRecordInfo(sym.fullName);
				if (rInfo != null) {
					var orderedArgs:Array<IrExpr> = [];
					var ri = 0;
					while (ri < rInfo.fieldNames.length) {
						var fname = rInfo.fieldNames[ri];
						var matched:Null<IrExpr> = null;
						var fi = 0;
						while (fi < fields.length) {
							if (fields[fi].name == fname) {
								matched = emitExpr(fields[fi].value);
								break;
							}
							fi = fi + 1;
						}
						if (matched != null) {
							orderedArgs.push(matched);
						} else {
							orderedArgs.push(mkReadExpr(EConst(ICNull), rInfo.fieldTypes[ri], irSp));
						}
						ri = ri + 1;
					}
					return mkReadExpr(ENew(sym.fullName, [], orderedArgs), TClass(sym.fullName, []), irSp);
				}
			}
		}

		var tid = allocTypeId();
		var objFields:Array<IrObjectField> = [];
		var anonFields:Array<IrAnonField> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			var fExpr = emitExpr(f.value);
			objFields.push({name: f.name, expr: fExpr, span: convSpan(f.span)});
			anonFields.push({name: f.name, ty: fExpr.ty, isOptional: false, isFinal: true});
			i = i + 1;
		}
		return mkReadExpr(EObjectDecl(tid, objFields), TAnon(tid, anonFields), irSp);
	}

	function inferFieldType(ownerTy:IrType, fieldName:String):IrType {
		switch (ownerTy) {
			case TClass(fullName, _):
				if (fullName == "Array" && fieldName == "length") {
					return TInt(32);
				}
				var rInfo = findRecordInfo(fullName);
				if (rInfo != null) {
					var i = 0;
					while (i < rInfo.fieldNames.length) {
						if (rInfo.fieldNames[i] == fieldName) {
							return rInfo.fieldTypes[i];
						}
						i = i + 1;
					}
				}
				var cls = findClassDecl(fullName);
				if (cls != null) {
					var j = 0;
					while (j < cls.fields.length) {
						if (cls.fields[j].name == fieldName) {
							return cls.fields[j].ty;
						}
						j = j + 1;
					}
					var k = 0;
					while (k < cls.statics.length) {
						if (cls.statics[k].name == fieldName) {
							return cls.statics[k].ty;
						}
						k = k + 1;
					}
				}
			case TTypeRef(inner):
				switch (inner) {
					case TEnum(enumFull, _):
						var eInfo = findEnumInfo(enumFull);
						if (eInfo != null) {
							var ci = 0;
							while (ci < eInfo.ctorNames.length) {
								if (eInfo.ctorNames[ci] == fieldName) {
									var aTypes = eInfo.ctorArgTypes[ci];
									if (aTypes.length == 0) {
										return inner;
									}
									var fnArgs:Array<IrFnArg> = [];
									var ai = 0;
									while (ai < aTypes.length) {
										fnArgs.push({name: eInfo.ctorArgNames[ci][ai], ty: aTypes[ai], isOptional: false});
										ai = ai + 1;
									}
									return TFn(fnArgs, inner);
								}
								ci = ci + 1;
							}
						}
					case TClass(clsFull, _):
						var cls = findClassDecl(clsFull);
						if (cls != null) {
							var si = 0;
							while (si < cls.statics.length) {
								if (cls.statics[si].name == fieldName) {
									return cls.statics[si].ty;
								}
								si = si + 1;
							}
						}
					case _:
				}
			case _:
		}
		if (fieldName == "length") {
			return TInt(32);
		}
		return TInt(32);
	}

	function emitMatch(scrutinee:Expr, arms:Array<MatchArm>, irSp:IrSpan, rawSp:Span):IrExpr {
		var subj = emitExpr(scrutinee);
		var isEnumMatch = false;
		var enumInfo:Null<EnumInfo> = switch (subj.ty) {
			case TEnum(fn, _): findEnumInfo(fn);
			case _: null;
		};
		if (enumInfo != null) {
			isEnumMatch = true;
		} else {
			var ai = 0;
			while (ai < arms.length) {
				switch (arms[ai].pattern) {
					case PVariant(path, _, _, _):
						if (path.length >= 2) {
							var eCandidate = findEnumInfo(path[0]);
							if (eCandidate != null) {
								enumInfo = eCandidate;
								isEnumMatch = true;
							}
						}
					case _:
				}
				ai = ai + 1;
			}
		}

		var subjectForSwitch:IrExpr = isEnumMatch ? mkReadExpr(EEnumIndex(subj), TInt(32), irSp) : subj;
		var cases:Array<IrSwitchCase> = [];
		var defaultBody:Null<IrExpr> = null;
		var resTy:IrType = TVoid;
		var hasWildcard = false;

		var i = 0;
		while (i < arms.length) {
			var arm = arms[i];
			pushScope();
			switch (arm.pattern) {
				case PWildcard(_):
					hasWildcard = true;
					var dBody = emitExpr(arm.body);
					resTy = dBody.ty;
					defaultBody = dBody;
				case PIdent(name, psp):
					hasWildcard = true;
					var bv = mkVar(name, subj.ty, false, false, convSpan(psp));
					bindLocal(name, bv);
					var bBody = emitExpr(arm.body);
					resTy = bBody.ty;
					defaultBody = mkReadExpr(EBlock([
						mkReadExpr(EVar(bv, subj), TVoid, convSpan(psp)),
						bBody
					]), bBody.ty, convSpan(arm.span));
				case PLit(litExpr, _):
					var valExpr = emitExpr(litExpr);
					var cBody = emitExpr(arm.body);
					resTy = cBody.ty;
					cases.push({
						values: [valExpr],
						body: cBody,
						span: convSpan(arm.span)
					});
				case PVariant(path, args, named, psp):
					var ctorName = path.length > 0 ? path[path.length - 1] : "";
					if (enumInfo == null && path.length >= 2) {
						enumInfo = findEnumInfo(path[0]);
					}
					if (enumInfo == null) {
						addError("UNRESOLVED_ENUM_MATCH", "cannot resolve enum for variant pattern '" + path.join(".") + "'", rawSp);
						popScope();
						return mkReadExpr(EConst(ICNull), TVoid, irSp);
					}
					var ctorIdx = -1;
					var ci = 0;
					while (ci < enumInfo.ctorNames.length) {
						if (enumInfo.ctorNames[ci] == ctorName) {
							ctorIdx = ci;
							break;
						}
						ci = ci + 1;
					}
					if (ctorIdx < 0) {
						addError("UNKNOWN_ENUM_VARIANT", "unknown variant '" + ctorName + "' on enum '" + enumInfo.fullName + "'", rawSp);
						popScope();
						return mkReadExpr(EConst(ICNull), TVoid, irSp);
					}
					var preamble:Array<IrExpr> = [];
					var argTypes = enumInfo.ctorArgTypes[ctorIdx];
					var argNames = enumInfo.ctorArgNames[ctorIdx];
					var pi = 0;
					while (pi < args.length) {
						var pTy = pi < argTypes.length ? argTypes[pi] : TInt(32);
						var pExpr = mkReadExpr(EEnumParameter(subj, enumInfo.fullName, ctorName, pi), pTy, convSpan(psp));
						emitPatternBindings(args[pi], pExpr, preamble, convSpan(psp));
						pi = pi + 1;
					}
					var ni = 0;
					while (ni < named.length) {
						var nf = named[ni];
						var foundIdx = -1;
						var fi = 0;
						while (fi < argNames.length) {
							if (argNames[fi] == nf.name) {
								foundIdx = fi;
								break;
							}
							fi = fi + 1;
						}
						if (foundIdx >= 0) {
							var nfTy = argTypes[foundIdx];
							var nfExpr = mkReadExpr(EEnumParameter(subj, enumInfo.fullName, ctorName, foundIdx), nfTy, convSpan(nf.span));
							if (nf.pat != null) {
								emitPatternBindings(nf.pat, nfExpr, preamble, convSpan(nf.span));
							} else {
								var nv = mkVar(nf.name, nfTy, false, false, convSpan(nf.span));
								bindLocal(nf.name, nv);
								preamble.push(mkReadExpr(EVar(nv, nfExpr), TVoid, convSpan(nf.span)));
							}
						}
						ni = ni + 1;
					}
					var armBody = emitExpr(arm.body);
					resTy = armBody.ty;
					var fullBody:IrExpr = if (preamble.length > 0) {
						preamble.push(armBody);
						mkReadExpr(EBlock(preamble), armBody.ty, convSpan(arm.span));
					} else {
						armBody;
					};
					cases.push({
						values: [mkReadExpr(EConst(ICInt(ctorIdx)), TInt(32), convSpan(psp))],
						body: fullBody,
						span: convSpan(arm.span)
					});
				case PRecord(path, fields, _, psp):
					if (path == null || path.length == 0) {
						addError("UNSUPPORTED_MATCH_PATTERN", "unsupported anonymous record match pattern in non-async BIR lowering", rawSp);
						popScope();
						return mkReadExpr(EConst(ICNull), TVoid, irSp);
					}
					var ctorName = path[path.length - 1];
					if (enumInfo == null && path.length >= 2) {
						enumInfo = findEnumInfo(path[0]);
					}
					if (enumInfo == null) {
						addError("UNRESOLVED_ENUM_MATCH", "cannot resolve enum for record variant pattern '" + path.join(".") + "'", rawSp);
						popScope();
						return mkReadExpr(EConst(ICNull), TVoid, irSp);
					}
					var ctorIdx = -1;
					var ci = 0;
					while (ci < enumInfo.ctorNames.length) {
						if (enumInfo.ctorNames[ci] == ctorName) {
							ctorIdx = ci;
							break;
						}
						ci = ci + 1;
					}
					if (ctorIdx < 0) {
						addError("UNKNOWN_ENUM_VARIANT", "unknown variant '" + ctorName + "' on enum '" + enumInfo.fullName + "'", rawSp);
						popScope();
						return mkReadExpr(EConst(ICNull), TVoid, irSp);
					}
					var preamble:Array<IrExpr> = [];
					var argTypes = enumInfo.ctorArgTypes[ctorIdx];
					var argNames = enumInfo.ctorArgNames[ctorIdx];
					var ni = 0;
					while (ni < fields.length) {
						var nf = fields[ni];
						var foundIdx = -1;
						var fi = 0;
						while (fi < argNames.length) {
							if (argNames[fi] == nf.name) {
								foundIdx = fi;
								break;
							}
							fi = fi + 1;
						}
						if (foundIdx >= 0) {
							var nfTy = argTypes[foundIdx];
							var nfExpr = mkReadExpr(EEnumParameter(subj, enumInfo.fullName, ctorName, foundIdx), nfTy, convSpan(nf.span));
							if (nf.pat != null) {
								emitPatternBindings(nf.pat, nfExpr, preamble, convSpan(nf.span));
							} else {
								var nv = mkVar(nf.name, nfTy, false, false, convSpan(nf.span));
								bindLocal(nf.name, nv);
								preamble.push(mkReadExpr(EVar(nv, nfExpr), TVoid, convSpan(nf.span)));
							}
						}
						ni = ni + 1;
					}
					var armBody = emitExpr(arm.body);
					resTy = armBody.ty;
					var fullBody:IrExpr = if (preamble.length > 0) {
						preamble.push(armBody);
						mkReadExpr(EBlock(preamble), armBody.ty, convSpan(arm.span));
					} else {
						armBody;
					};
					cases.push({
						values: [mkReadExpr(EConst(ICInt(ctorIdx)), TInt(32), convSpan(psp))],
						body: fullBody,
						span: convSpan(arm.span)
					});
				case PTuple(_, _), POr(_, _, _):
					addError("UNSUPPORTED_MATCH_PATTERN", "unsupported match pattern in non-async BIR lowering", rawSp);
			}
			popScope();
			i = i + 1;
		}

		return mkReadExpr(ESwitch(subjectForSwitch, cases, defaultBody, hasWildcard || (enumInfo != null && cases.length == enumInfo.ctorNames.length)), resTy, irSp);
	}
}
