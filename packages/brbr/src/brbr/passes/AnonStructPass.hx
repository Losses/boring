package brbr.passes;

import bir.IrAst.IrCatch;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrFunc;
import bir.IrAst.IrObjectField;
import bir.IrAst.IrSpan;
import bir.IrAst.IrSwitchCase;
import bir.IrAst.IrTypeDecl;
import bir.IrAst.IrTypedefDecl;
import bir.IrAst.IrVar;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrTypeParamInfo;
import bir.IrTypes.IrFnArg;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeParamInfo;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;

/**
 * Summary statistics from running `AnonStructPass`.
 */
typedef AnonStructStats = {
	synthesizedTypedefs:Int,
	replacedAnonRefs:Int
}

typedef AnonStructCacheEntry = {
	shapeKey:String,
	typeId:Int,
	fullName:String,
	decl:IrTypedefDecl,
	isTest:Bool
}

typedef ModuleOrderEntry = {
	moduleIndex:Int,
	nextDeclOrder:Int
}

/**
 * Deterministic pass that lowers anonymous structure types (`TAnon`) which are
 * not already the body of a top-level `IrTypedefDecl` (or an embedded
 * `TTypedef.target`) into named synthetic `IrTypedefDecl` entries.
 *
 * Identical structural shapes (after recursive bottom-up lowering and sorting
 * fields by name) are deduplicated to a single synthetic typedef.
 *
 * Intended for nominal target backends (`rust`, `kotlin`, `dart`, `swift`).
 * TypeScript supports structural object types natively and skips this pass.
 */
class AnonStructPass {
	public static var lastSynthesizedCount:Int = 0;
	public static var lastReplacedCount:Int = 0;

	public static function run(view:IrView, ctx:CompileContext):Void {
		if (!ctx.needsAnonStruct()) {
			lastSynthesizedCount = 0;
			lastReplacedCount = 0;
			return;
		}
		var pass = new AnonStructPass(view.program);
		pass.execute();
		view.program = pass.program;
		lastSynthesizedCount = pass.synthesizedCount;
		lastReplacedCount = pass.replacedCount;
	}

	public static function runProgram(program:IrProgram):AnonStructStats {
		var pass = new AnonStructPass(program);
		pass.execute();
		lastSynthesizedCount = pass.synthesizedCount;
		lastReplacedCount = pass.replacedCount;
		return {
			synthesizedTypedefs: pass.synthesizedCount,
			replacedAnonRefs: pass.replacedCount
		};
	}

	public static function runAndReturn(program:IrProgram):IrProgram {
		var pass = new AnonStructPass(program);
		pass.execute();
		lastSynthesizedCount = pass.synthesizedCount;
		lastReplacedCount = pass.replacedCount;
		return pass.program;
	}

	var program:IrProgram;
	final existingNames:Array<String>;
	final cache:Array<AnonStructCacheEntry>;
	final moduleOrders:Array<ModuleOrderEntry>;
	final testModules:Array<String>;
	var nextTypeId:Int;
	var nextNameIndex:Int;
	var synthesizedCount:Int;
	var replacedCount:Int;
	var currentModuleIndex:Int;
	var currentSpan:IrSpan;

	function new(program:IrProgram) {
		this.program = program;
		this.existingNames = [];
		this.cache = [];
		this.moduleOrders = [];
		this.testModules = computeTestModules(program);
		this.nextTypeId = 1;
		this.nextNameIndex = 1;
		this.synthesizedCount = 0;
		this.replacedCount = 0;
		this.currentModuleIndex = 0;
		this.currentSpan = defaultSpan();
		scanProgramMetadata();
		seedNamedTypedefs();
	}

	static function computeTestModules(program:IrProgram):Array<String> {
		var testRoots:Array<String> = [];
		var mi = 0;
		while (mi < program.modules.length) {
			var mod = program.modules[mi];
			var isRoot = StringTools.endsWith(mod.name, "TestSupport");
			if (!isRoot) {
				var di = 0;
				while (di < mod.decls.length && !isRoot) {
					switch (mod.decls[di]) {
						case IDClass(cls):
							var si = 0;
							while (si < cls.statics.length) {
								if (IrView.hasMeta(cls.statics[si].meta, ":test")) {
									isRoot = true;
									break;
								}
								si = si + 1;
							}
						case _:
					}
					di = di + 1;
				}
			}
			if (isRoot && testRoots.indexOf(mod.name) < 0) {
				testRoots.push(mod.name);
			}
			mi = mi + 1;
		}
		if (testRoots.length == 0) {
			return [];
		}
		return UnitClosure.computeTestUnitModules(program.modules, testRoots, []);
	}

	function isTestModule(moduleName:String):Bool {
		return testModules.indexOf(moduleName) >= 0;
	}

	function seedNamedTypedefs():Void {
		var mi = 0;
		while (mi < program.modules.length) {
			var mod = program.modules[mi];
			var modIsTest = isTestModule(mod.name);
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDTypedef(d):
						if (d.typeParams.length == 0) {
							switch (d.target) {
								case TAnon(_, fields):
									var sorted = sortAnonFields(fields);
									var key = buildShapeKey(sorted);
									if (!hasCacheKey(key, modIsTest)) {
										cache.push({
											shapeKey: key,
											typeId: d.typeId,
											fullName: d.fullName,
											decl: d,
											isTest: modIsTest
										});
									}
								case _:
							}
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
	}

	function hasCacheKey(key:String, isTest:Bool):Bool {
		var i = 0;
		while (i < cache.length) {
			if (cache[i].shapeKey == key && cache[i].isTest == isTest) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	function scanProgramMetadata():Void {
		var maxTypeId = 0;
		var mi = 0;
		while (mi < program.modules.length) {
			var mod = program.modules[mi];
			var maxOrder = -1;
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(d) | IDInterface(d):
						if (d.typeId > maxTypeId) maxTypeId = d.typeId;
						if (d.declOrder > maxOrder) maxOrder = d.declOrder;
						existingNames.push(d.fullName);
					case IDEnum(d):
						if (d.typeId > maxTypeId) maxTypeId = d.typeId;
						if (d.declOrder > maxOrder) maxOrder = d.declOrder;
						existingNames.push(d.fullName);
					case IDAbstract(d):
						if (d.typeId > maxTypeId) maxTypeId = d.typeId;
						if (d.declOrder > maxOrder) maxOrder = d.declOrder;
						existingNames.push(d.fullName);
					case IDTypedef(d):
						if (d.typeId > maxTypeId) maxTypeId = d.typeId;
						if (d.declOrder > maxOrder) maxOrder = d.declOrder;
						existingNames.push(d.fullName);
				}
				di = di + 1;
			}
			moduleOrders.push({moduleIndex: mi, nextDeclOrder: maxOrder + 1});
			mi = mi + 1;
		}
		nextTypeId = maxTypeId + 1;
	}

	function execute():Void {
		executePass(false);
		executePass(true);
	}

	function executePass(wantTest:Bool):Void {
		var mi = 0;
		while (mi < program.modules.length) {
			var mod = program.modules[mi];
			if (isTestModule(mod.name) != wantTest) {
				mi = mi + 1;
				continue;
			}
			currentModuleIndex = mi;
			currentSpan = mod.span;
			var origLen = mod.decls.length;
			var di = 0;
			while (di < origLen) {
				var updatedDecl = switch (program.modules[mi].decls[di]) {
					case IDClass(d):
						IDClass(rewriteClass(d));
					case IDInterface(d):
						IDInterface(rewriteClass(d));
					case IDEnum(d):
						IDEnum(rewriteEnum(d));
					case IDAbstract(d):
						d.typeParams = rewriteTypeParams(d.typeParams);
						d.underlying = rewriteType(d.underlying, false);
						d.fromTypes = rewriteTypeArray(d.fromTypes);
						d.toTypes = rewriteTypeArray(d.toTypes);
						d.fields = rewriteFields(d.fields);
						d.statics = rewriteFields(d.statics);
						IDAbstract(d);
					case IDTypedef(d):
						d.typeParams = rewriteTypeParams(d.typeParams);
						d.target = rewriteType(d.target, true);
						IDTypedef(d);
				};
				program.modules[mi].decls[di] = updatedDecl;
				di = di + 1;
			}
			mi = mi + 1;
		}
	}

	function rewriteClass(d:IrClassDecl):IrClassDecl {
		currentSpan = d.span;
		d.typeParams = rewriteTypeParams(d.typeParams);
		if (d.superClass != null) {
			d.superClass = rewriteType(d.superClass, false);
		}
		d.interfaces = rewriteTypeArray(d.interfaces);
		if (d.ctor != null) {
			d.ctor = rewriteField(d.ctor);
		}
		d.fields = rewriteFields(d.fields);
		d.statics = rewriteFields(d.statics);
		return d;
	}

	function rewriteEnum(d:IrEnumDecl):IrEnumDecl {
		currentSpan = d.span;
		d.typeParams = rewriteTypeParams(d.typeParams);
		var ci = 0;
		while (ci < d.ctors.length) {
			var c = d.ctors[ci];
			c.ty = rewriteType(c.ty, false);
			var ai = 0;
			while (ai < c.args.length) {
				c.args[ai] = rewriteVar(c.args[ai]);
				ai = ai + 1;
			}
			d.ctors[ci] = c;
			ci = ci + 1;
		}
		return d;
	}

	function rewriteTypeParams(typeParams:Array<IrTypeParamInfo>):Array<IrTypeParamInfo> {
		var i = 0;
		while (i < typeParams.length) {
			var tp = typeParams[i];
			tp.constraints = rewriteTypeArray(tp.constraints);
			typeParams[i] = tp;
			i = i + 1;
		}
		return typeParams;
	}

	function rewriteTypeArray(items:Array<IrType>):Array<IrType> {
		var i = 0;
		while (i < items.length) {
			items[i] = rewriteType(items[i], false);
			i = i + 1;
		}
		return items;
	}

	function rewriteFields(fields:Array<IrField>):Array<IrField> {
		var i = 0;
		while (i < fields.length) {
			fields[i] = rewriteField(fields[i]);
			i = i + 1;
		}
		return fields;
	}

	function rewriteField(field:IrField):IrField {
		currentSpan = field.span;
		field.ty = rewriteType(field.ty, false);
		if (field.init != null) {
			field.init = rewriteExpr(field.init);
		}
		switch (field.kind) {
			case IFKVar(_, _):
			case IFKMethod(func):
				field.kind = IFKMethod(rewriteFunc(func));
		}
		return field;
	}

	function rewriteFunc(func:IrFunc):IrFunc {
		var ai = 0;
		while (ai < func.args.length) {
			func.args[ai] = rewriteVar(func.args[ai]);
			ai = ai + 1;
		}
		func.retTy = rewriteType(func.retTy, false);
		if (func.body != null) {
			func.body = rewriteExpr(func.body);
		}
		return func;
	}

	function rewriteVar(v:IrVar):IrVar {
		v.ty = rewriteType(v.ty, false);
		return v;
	}

	function rewriteExpr(e:IrExpr):IrExpr {
		var nextTy = rewriteType(e.ty, false);
		var nextKind:IrExprKind = switch (e.kind) {
			case EConst(_) | ETypeExpr(_) | EBreak | EContinue:
				e.kind;
			case ELocal(v):
				ELocal(rewriteVar(v));
			case EArray(target, index):
				EArray(rewriteExpr(target), rewriteExpr(index));
			case EBinOp(op, lhs, rhs):
				EBinOp(op, rewriteExpr(lhs), rewriteExpr(rhs));
			case EUnOp(op, isPostfix, operand):
				EUnOp(op, isPostfix, rewriteExpr(operand));
			case EField(target, fieldName, isStatic):
				EField(rewriteExpr(target), fieldName, isStatic);
			case ECall(callee, args):
				ECall(rewriteExpr(callee), rewriteExprArray(args));
			case ENew(classFullName, typeParams, args):
				var nextParams = mapTypeArray(typeParams);
				ENew(classFullName, nextParams, rewriteExprArray(args));
			case EFunction(func):
				EFunction(rewriteFunc(func));
			case EVar(v, init):
				EVar(rewriteVar(v), init != null ? rewriteExpr(init) : null);
			case EBlock(stmts):
				EBlock(rewriteExprArray(stmts));
			case EIf(cond, thenBranch, elseBranch):
				EIf(rewriteExpr(cond), rewriteExpr(thenBranch), elseBranch != null ? rewriteExpr(elseBranch) : null);
			case ERangeFor(iterVar, startExpr, endExpr, body):
				ERangeFor(rewriteVar(iterVar), rewriteExpr(startExpr), rewriteExpr(endExpr), rewriteExpr(body));
			case EWhile(cond, body, isDoWhile):
				EWhile(rewriteExpr(cond), rewriteExpr(body), isDoWhile);
			case ESwitch(subject, cases, defaultBody, isExhaustive):
				var nextCases:Array<IrSwitchCase> = [];
				var i = 0;
				while (i < cases.length) {
					var c = cases[i];
					nextCases.push({
						values: rewriteExprArray(c.values),
						body: rewriteExpr(c.body),
						span: c.span
					});
					i = i + 1;
				}
				ESwitch(rewriteExpr(subject), nextCases, defaultBody != null ? rewriteExpr(defaultBody) : null, isExhaustive);
			case ETry(body, catches):
				var nextCatches:Array<IrCatch> = [];
				var i = 0;
				while (i < catches.length) {
					var c = catches[i];
					nextCatches.push({
						local: rewriteVar(c.local),
						body: rewriteExpr(c.body),
						span: c.span
					});
					i = i + 1;
				}
				ETry(rewriteExpr(body), nextCatches);
			case EReturn(value):
				EReturn(value != null ? rewriteExpr(value) : null);
			case EThrow(value):
				EThrow(rewriteExpr(value));
			case ECast(inner, targetTy, castKind):
				ECast(rewriteExpr(inner), rewriteType(targetTy, false), castKind);
			case EArrayDecl(elements):
				EArrayDecl(rewriteExprArray(elements));
			case EObjectDecl(typeId, fields):
				var nextFields:Array<IrObjectField> = [];
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					nextFields.push({
						name: f.name,
						expr: rewriteExpr(f.expr),
						span: f.span
					});
					i = i + 1;
				}
				var nextTypeId = switch (nextTy) {
					case TTypedef(tid, _, _, _): tid;
					case _: typeId;
				};
				EObjectDecl(nextTypeId, nextFields);
			case EMeta(meta, inner):
				EMeta(meta, rewriteExpr(inner));
			case EEnumIndex(inner):
				EEnumIndex(rewriteExpr(inner));
			case EEnumParameter(inner, enumFullName, ctorName, paramIndex):
				EEnumParameter(rewriteExpr(inner), enumFullName, ctorName, paramIndex);
		};
		return {
			kind: nextKind,
			ty: nextTy,
			span: e.span,
			floatRole: e.floatRole,
			useMode: e.useMode
		};
	}

	function rewriteExprArray(items:Array<IrExpr>):Array<IrExpr> {
		var out:Array<IrExpr> = [];
		var i = 0;
		while (i < items.length) {
			out.push(rewriteExpr(items[i]));
			i = i + 1;
		}
		return out;
	}

	function mapTypeArray(items:Array<IrType>):Array<IrType> {
		var out:Array<IrType> = [];
		var i = 0;
		while (i < items.length) {
			out.push(rewriteType(items[i], false));
			i = i + 1;
		}
		return out;
	}

	function rewriteType(ty:IrType, isTypedefBody:Bool):IrType {
		return switch (ty) {
			case TVoid | TBool | TInt(_) | TFloat(_) | TString | TError:
				ty;
			case TNull(inner):
				TNull(rewriteType(inner, false));
			case TClass(fullName, params):
				TClass(fullName, mapTypeArray(params));
			case TInterface(fullName, params):
				TInterface(fullName, mapTypeArray(params));
			case TEnum(fullName, params):
				TEnum(fullName, mapTypeArray(params));
			case TAbstract(fullName, params, underlying):
				TAbstract(fullName, mapTypeArray(params), rewriteType(underlying, false));
			case TTypedef(typeId, fullName, params, target):
				TTypedef(typeId, fullName, mapTypeArray(params), rewriteType(target, true));
			case TFn(args, ret):
				var nextArgs:Array<IrFnArg> = [];
				var i = 0;
				while (i < args.length) {
					var a = args[i];
					nextArgs.push({
						name: a.name,
						ty: rewriteType(a.ty, false),
						isOptional: a.isOptional
					});
					i = i + 1;
				}
				TFn(nextArgs, rewriteType(ret, false));
			case TParam(info):
				var nextConstraints = mapTypeArray(info.constraints);
				TParam({
					name: info.name,
					ownerId: info.ownerId,
					constraints: nextConstraints
				});
			case TTypeRef(target):
				TTypeRef(rewriteType(target, false));
			case TAnon(typeId, fields):
				var loweredFields:Array<IrAnonField> = [];
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					loweredFields.push({
						name: f.name,
						ty: rewriteType(f.ty, false),
						isOptional: f.isOptional,
						isFinal: f.isFinal
					});
					i = i + 1;
				}
				if (isTypedefBody) {
					TAnon(typeId, loweredFields);
				} else {
					var entry = getOrCreateSyntheticTypedef(loweredFields);
					replacedCount = replacedCount + 1;
					var tArgs:Array<IrType> = [];
					for (tp in entry.decl.typeParams) {
						tArgs.push(TParam(tp));
					}
					TTypedef(entry.typeId, entry.fullName, tArgs, entry.decl.target);
				}
		};
	}

	static function collectFreeTypeParams(ty:IrType, out:Array<IrTypeParamInfo>):Void {
		switch (ty) {
			case TVoid | TBool | TInt(_) | TFloat(_) | TString | TError:
			case TNull(inner):
				collectFreeTypeParams(inner, out);
			case TClass(_, params) | TInterface(_, params) | TEnum(_, params) | TAbstract(_, params, _) | TTypedef(_, _, params, _):
				for (p in params) collectFreeTypeParams(p, out);
			case TFn(args, ret):
				for (a in args) collectFreeTypeParams(a.ty, out);
				collectFreeTypeParams(ret, out);
			case TParam(info):
				var exists = false;
				for (e in out) {
					if (e.name == info.name) { exists = true; break; }
				}
				if (!exists) {
					out.push(info);
					for (c in info.constraints) collectFreeTypeParams(c, out);
				}
			case TTypeRef(target):
				collectFreeTypeParams(target, out);
			case TAnon(_, flds):
				for (f in flds) collectFreeTypeParams(f.ty, out);
		}
	}

	function getOrCreateSyntheticTypedef(fields:Array<IrAnonField>):AnonStructCacheEntry {
		var sorted = sortAnonFields(fields);
		var freeParams:Array<IrTypeParamInfo> = [];
		for (f in sorted) collectFreeTypeParams(f.ty, freeParams);
		var key = buildShapeKey(sorted, freeParams);
		var curIsTest = isTestModule(program.modules[currentModuleIndex].name);
		var i = 0;
		while (i < cache.length) {
			if (cache[i].shapeKey == key && !cache[i].isTest) {
				return cache[i];
			}
			i = i + 1;
		}
		if (curIsTest) {
			i = 0;
			while (i < cache.length) {
				if (cache[i].shapeKey == key && cache[i].isTest) {
					return cache[i];
				}
				i = i + 1;
			}
		}

		var targetModIdx = pickTargetModuleIndex(curIsTest);
		var mod = program.modules[targetModIdx];
		var targetIsTest = isTestModule(mod.name);
		var pack = modulePack(mod);
		var shortName = allocateUniqueName(pack);
		var fullName = pack.length > 0 ? pack.join(".") + "." + shortName : shortName;
		var tid = nextTypeId;
		nextTypeId = nextTypeId + 1;
		var declOrder = takeNextDeclOrder(targetModIdx);

		var decl:IrTypedefDecl = {
			typeId: tid,
			fullName: fullName,
			pack: pack,
			name: shortName,
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			typeParams: freeParams,
			target: TAnon(tid, sorted),
			declOrder: declOrder,
			span: currentSpan
		};
		program.modules[targetModIdx].decls.push(IDTypedef(decl));
		existingNames.push(fullName);
		synthesizedCount = synthesizedCount + 1;

		var entry:AnonStructCacheEntry = {
			shapeKey: key,
			typeId: tid,
			fullName: fullName,
			decl: decl,
			isTest: targetIsTest
		};
		cache.push(entry);
		return entry;
	}

	function pickTargetModuleIndex(allowTest:Bool):Int {
		var curName = program.modules[currentModuleIndex].name;
		if (curName != "__extern__" && (allowTest || !isTestModule(curName))) {
			return currentModuleIndex;
		}
		var i = 0;
		while (i < program.modules.length) {
			var name = program.modules[i].name;
			if (name != "__extern__" && (allowTest || !isTestModule(name))) {
				return i;
			}
			i = i + 1;
		}
		return currentModuleIndex;
	}

	function modulePack(mod:IrModule):Array<String> {
		var parts = mod.name.split(".");
		if (parts.length > 1) {
			parts.pop();
			return parts;
		}
		if (mod.decls.length > 0) {
			switch (mod.decls[0]) {
				case IDClass(d) | IDInterface(d):
					return d.pack.copy();
				case IDEnum(d):
					return d.pack.copy();
				case IDAbstract(d):
					return d.pack.copy();
				case IDTypedef(d):
					return d.pack.copy();
			}
		}
		return [];
	}

	function allocateUniqueName(pack:Array<String>):String {
		while (true) {
			var shortName = "AnonStruct_" + Std.string(nextNameIndex);
			nextNameIndex = nextNameIndex + 1;
			var fullName = pack.length > 0 ? pack.join(".") + "." + shortName : shortName;
			if (!containsStr(existingNames, fullName)) {
				return shortName;
			}
		}
	}

	function takeNextDeclOrder(moduleIndex:Int):Int {
		var i = 0;
		while (i < moduleOrders.length) {
			if (moduleOrders[i].moduleIndex == moduleIndex) {
				var order = moduleOrders[i].nextDeclOrder;
				moduleOrders[i].nextDeclOrder = order + 1;
				return order;
			}
			i = i + 1;
		}
		moduleOrders.push({moduleIndex: moduleIndex, nextDeclOrder: 1});
		return 0;
	}

	static function buildShapeKey(sortedFields:Array<IrAnonField>, ?freeParams:Array<IrTypeParamInfo>):String {
		var parts:Array<String> = [];
		var i = 0;
		while (i < sortedFields.length) {
			var f = sortedFields[i];
			var fin = f.isFinal ? "final " : "";
			var opt = f.isOptional ? "?" : "";
			parts.push(fin + opt + f.name + ":" + IrTypeUtil.formatCanonical(f.ty));
			i = i + 1;
		}
		var base = "{" + parts.join("|") + "}";
		if (freeParams != null && freeParams.length > 0) {
			var tpParts:Array<String> = [];
			for (tp in freeParams) {
				if (tp.constraints.length > 0) {
					var cParts:Array<String> = [];
					for (c in tp.constraints) {
						cParts.push(IrTypeUtil.formatCanonical(c));
					}
					tpParts.push(tp.name + ":[" + cParts.join("&") + "]");
				}
			}
			if (tpParts.length > 0) {
				return base + "<" + tpParts.join(",") + ">";
			}
		}
		return base;
	}

	static function sortAnonFields(fields:Array<IrAnonField>):Array<IrAnonField> {
		var out = fields.copy();
		var a = 1;
		while (a < out.length) {
			var cur = out[a];
			var b = a - 1;
			while (b >= 0 && out[b].name > cur.name) {
				out[b + 1] = out[b];
				b = b - 1;
			}
			out[b + 1] = cur;
			a = a + 1;
		}
		return out;
	}

	static function containsStr(items:Array<String>, value:String):Bool {
		var i = 0;
		while (i < items.length) {
			if (items[i] == value) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function defaultSpan():IrSpan {
		return {fileIdx: 0, start: 0, end: 0, line: 1, col: 1};
	}
}
