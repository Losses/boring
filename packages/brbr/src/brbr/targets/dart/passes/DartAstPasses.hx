package brbr.targets.dart.passes;

import brbr.tast.CoreAst;
import brbr.targets.dart.ast.DartExt;

private typedef LocalBinding = {
	name:String,
	assigned:Bool,
	?nullable:Bool
}

/**
 * Dart-specific Target AST optimization passes:
 * 1. Lexically scoped `final` inference for never-reassigned initialized `SLocal` bindings.
 * 2. Redundant `DENullAssert` deduplication (`x!!` -> `x!`) and redundant `DEConstLit` unwrap.
 * 3. Top-level `DConst` scalar literal promotion (`TMLet`/`TMFinal` -> `TMConst`).
 */
class DartAstPasses {
	static var structFieldTypes:Array<{name:String, moduleName:String, isDataClass:Bool, fields:Array<String>, types:Array<TType<DartTyExt>>}> = [];

	public static function collectStructFieldTypesFromFiles(
		files:Array<TFile<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>>
	):Void {
		structFieldTypes = [];
		for (file in files) {
			for (decl in file.decls) {
				switch (decl) {
					case DClass(c):
						var fnames:Array<String> = [];
						var ftypes:Array<TType<DartTyExt>> = [];
						for (f in c.fields) {
							fnames.push(f.name);
							ftypes.push(f.ty);
						}
						if (fnames.length > 0) {
							structFieldTypes.push({name: c.name, moduleName: file.moduleName, isDataClass: c.isDataClass, fields: fnames, types: ftypes});
						}
					case _:
				}
			}
		}
		buildAnonAliasesFromFiles(files);
	}

	static function collectStructFieldTypes(
		prog:TProgram<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>
	):Void {
		collectStructFieldTypesFromFiles(prog.files);
	}

	static function lookupStructFieldType(structName:String, fieldName:String):Null<TType<DartTyExt>> {
		var i = 0;
		while (i < structFieldTypes.length) {
			if (structFieldTypes[i].name == structName) {
				var entry = structFieldTypes[i];
				var j = 0;
				while (j < entry.fields.length) {
					if (entry.fields[j] == fieldName) return entry.types[j];
					j++;
				}
				return null;
			}
			i++;
		}
		return null;
	}

	static function isNullableDartTy(ty:TType<DartTyExt>):Bool {
		return switch (ty) {
			case TTyNullable(_): true;
			case _: false;
		};
	}

	static function isStructFieldNullable(expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>):Bool {
		return switch (expr.kind) {
			case EField(recv, field):
				var recvName:Null<String> = switch (recv.ty) {
					case TTyNamed(_, n, _) | TTyNullable(TTyNamed(_, n, _)): n;
					case _: null;
				};
				if (recvName != null) {
					var ft = lookupStructFieldType(recvName, field);
					ft != null && isNullableDartTy(ft);
				} else {
					false;
				}
			case _:
				false;
		};
	}

	static var anonAliases:Map<String, String> = new Map<String, String>();

	static function resolveAliasName(name:String):String {
		var cur = name;
		var steps = 0;
		while (steps < 8 && anonAliases.exists(cur)) {
			var next = anonAliases.get(cur);
			if (next == null || next == cur) break;
			cur = next;
			steps++;
		}
		return cur;
	}

	static function rewriteAliasType(ty:TType<DartTyExt>):TType<DartTyExt> {
		return switch (ty) {
			case TTyNamed(fqn, name, args):
				var resolved = resolveAliasName(name);
				var outArgs = [for (a in args) rewriteAliasType(a)];
				TTyNamed(fqn, resolved, outArgs);
			case TTyNullable(inner):
				TTyNullable(rewriteAliasType(inner));
			case TTyArray(elem, isMut):
				TTyArray(rewriteAliasType(elem), isMut);
			case TTyTuple(elems):
				TTyTuple([for (e in elems) rewriteAliasType(e)]);
			case TTyFn(params, ret):
				TTyFn([for (p in params) {name: p.name, ty: rewriteAliasType(p.ty), isOptional: p.isOptional}], rewriteAliasType(ret));
			case TTyResult(okTy, errTy):
				TTyResult(rewriteAliasType(okTy), rewriteAliasType(errTy));
			case _:
				ty;
		};
	}

	static function areAnonFieldTypesCompatible(srcTy:Null<TType<DartTyExt>>, dstTy:Null<TType<DartTyExt>>):Bool {
		if (srcTy == null || dstTy == null) return true;
		var s = brbr.targets.dart.ast.DartPrinterType.printType(srcTy);
		var d = brbr.targets.dart.ast.DartPrinterType.printType(dstTy);
		if (s == d) return true;
		var sDot = s.lastIndexOf(".");
		var dDot = d.lastIndexOf(".");
		var sShort = sDot >= 0 ? s.substr(sDot + 1) : s;
		var dShort = dDot >= 0 ? d.substr(dDot + 1) : d;
		if (sShort == dShort) return true;
		if (d == "Object?" || d == "dynamic") return true;
		if (s == "Null" && StringTools.endsWith(d, "?")) return true;
		if (StringTools.endsWith(d, "?") && (d.substr(0, d.length - 1) == s || dShort.substr(0, dShort.length - 1) == sShort)) return true;
		return false;
	}

	static function findBestRealClassForFields(fieldNames:Array<String>, requireNullableExtras:Bool = false, ?fieldTypes:Array<Null<TType<DartTyExt>>>, ?onlyModule:String):Null<String> {
		var bestName:Null<String> = null;
		var bestExtra = 999999;
		for (entry in structFieldTypes) {
			if (StringTools.startsWith(entry.name, "AnonStruct_")) continue;
			if (!entry.isDataClass) continue;
			if (onlyModule != null && entry.moduleName != onlyModule) continue;
			if (entry.fields.length < fieldNames.length) continue;
			var allMatch = true;
			for (fi in 0...fieldNames.length) {
				var fn = fieldNames[fi];
				var ei = entry.fields.indexOf(fn);
				if (ei < 0) {
					allMatch = false;
					break;
				}
				if (fieldTypes != null && fi < fieldTypes.length && ei < entry.types.length) {
					if (!areAnonFieldTypesCompatible(fieldTypes[fi], entry.types[ei])) {
						allMatch = false;
						break;
					}
				}
			}
			if (!allMatch) continue;
			if (requireNullableExtras) {
				var extrasNullable = true;
				for (i in 0...entry.fields.length) {
					if (fieldNames.indexOf(entry.fields[i]) < 0 && !isNullableDartTy(entry.types[i])) {
						extrasNullable = false;
						break;
					}
				}
				if (!extrasNullable) continue;
			}
			var extra = entry.fields.length - fieldNames.length;
			if (extra < bestExtra) {
				bestExtra = extra;
				bestName = entry.name;
				if (extra == 0) return bestName;
			}
		}
		return bestName;
	}

	static function collectMissingAnonInExpr(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		definedNames:Map<String, Bool>
	):Void {
		if (expr == null) return;
		switch (expr.kind) {
			case ERecordLit(rn, rfields):
				if (rn != null && StringTools.startsWith(rn, "AnonStruct_") && !definedNames.exists(rn) && !anonAliases.exists(rn)) {
					var fnames = [for (rf in rfields) rf.name];
					var ftypes:Array<Null<TType<DartTyExt>>> = [for (rf in rfields) rf.value != null ? rf.value.ty : null];
					var match = findBestRealClassForFields(fnames, false, ftypes);
					if (match != null) {
						anonAliases.set(rn, match);
					}
				}
				for (rf in rfields) collectMissingAnonInExpr(rf.value, definedNames);
			case EField(recv, _): collectMissingAnonInExpr(recv, definedNames);
			case EIndex(recv, idx):
				collectMissingAnonInExpr(recv, definedNames);
				collectMissingAnonInExpr(idx, definedNames);
			case EUnary(_, inner): collectMissingAnonInExpr(inner, definedNames);
			case ECast(inner, _, _): collectMissingAnonInExpr(inner, definedNames);
			case EBinary(_, l, r):
				collectMissingAnonInExpr(l, definedNames);
				collectMissingAnonInExpr(r, definedNames);
			case ECond(c, t, e):
				collectMissingAnonInExpr(c, definedNames);
				collectMissingAnonInExpr(t, definedNames);
				collectMissingAnonInExpr(e, definedNames);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) collectMissingAnonInExpr(el, definedNames);
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, _): collectMissingAnonInExpr(recv, definedNames);
					case TCTClosure(callee): collectMissingAnonInExpr(callee, definedNames);
					case _:
				}
				for (a in args) collectMissingAnonInExpr(a, definedNames);
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(e): collectMissingAnonInExpr(e, definedNames);
					case TLBBlock(ss): collectMissingAnonInStmts(ss, definedNames);
				}
			case EBlockExpr(ss, tail):
				collectMissingAnonInStmts(ss, definedNames);
				if (tail != null) collectMissingAnonInExpr(tail, definedNames);
			case EExt(DENullAssert(i)) | EExt(DEIsCheck(i, _, _)) | EExt(DEConditionalAccess(i, _)):
				collectMissingAnonInExpr(i, definedNames);
			case EExt(DEIfNull(l, r)):
				collectMissingAnonInExpr(l, definedNames);
				collectMissingAnonInExpr(r, definedNames);
			case _:
		}
	}

	static function collectMissingAnonInStmts(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		definedNames:Map<String, Bool>
	):Void {
		if (stmts == null) return;
		for (st in stmts) {
			switch (st) {
				case SLocal(_, _, _, init, _):
					if (init != null) collectMissingAnonInExpr(init, definedNames);
				case SAssign(t, _, v, _):
					collectMissingAnonInExpr(t, definedNames);
					collectMissingAnonInExpr(v, definedNames);
				case SExpr(e, _) | SThrow(e, _):
					collectMissingAnonInExpr(e, definedNames);
				case SReturn(e, _):
					if (e != null) collectMissingAnonInExpr(e, definedNames);
				case SIf(c, tb, eb, _):
					collectMissingAnonInExpr(c, definedNames);
					collectMissingAnonInStmts(tb, definedNames);
					if (eb != null) collectMissingAnonInStmts(eb, definedNames);
				case SWhile(c, b, _):
					collectMissingAnonInExpr(c, definedNames);
					collectMissingAnonInStmts(b, definedNames);
				case SDoWhile(b, c, _):
					collectMissingAnonInStmts(b, definedNames);
					collectMissingAnonInExpr(c, definedNames);
				case SForIter(_, it, b, _):
					collectMissingAnonInExpr(it, definedNames);
					collectMissingAnonInStmts(b, definedNames);
				case SForRange(_, s, e, _, b, _):
					collectMissingAnonInExpr(s, definedNames);
					collectMissingAnonInExpr(e, definedNames);
					collectMissingAnonInStmts(b, definedNames);
				case SBlock(b, _):
					collectMissingAnonInStmts(b, definedNames);
				case SSwitch(subj, arms, defArm, _):
					collectMissingAnonInExpr(subj, definedNames);
					for (a in arms) {
						if (a.guard != null) collectMissingAnonInExpr(a.guard, definedNames);
						collectMissingAnonInStmts(a.body, definedNames);
					}
					if (defArm != null) collectMissingAnonInStmts(defArm, definedNames);
				case STryCatch(tb, _, _, cb, fb, _):
					collectMissingAnonInStmts(tb, definedNames);
					collectMissingAnonInStmts(cb, definedNames);
					if (fb != null) collectMissingAnonInStmts(fb, definedNames);
				case SExt(DSLateVar(_, _, init)):
					if (init != null) collectMissingAnonInExpr(init, definedNames);
				case SExt(DSSwitchPattern(subj, arms, defArm)):
					collectMissingAnonInExpr(subj, definedNames);
					for (a in arms) {
						if (a.guard != null) collectMissingAnonInExpr(a.guard, definedNames);
						collectMissingAnonInStmts(a.body, definedNames);
					}
					if (defArm != null) collectMissingAnonInStmts(defArm, definedNames);
				case _:
			}
		}
	}

	static function buildAnonAliasesFromFiles(files:Array<TFile<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>>):Void {
		anonAliases = new Map<String, String>();
		var definedNames = new Map<String, Bool>();
		for (entry in structFieldTypes) {
			definedNames.set(entry.name, true);
		}
		for (file in files) {
			for (decl in file.decls) {
				switch (decl) {
					case DClass(c):
						for (f in c.fields) if (f.init != null) collectMissingAnonInExpr(f.init, definedNames);
						for (m in c.methods) collectMissingAnonInStmts(m.body, definedNames);
						for (m in c.staticMethods) collectMissingAnonInStmts(m.body, definedNames);
					case DFunc(fn):
						collectMissingAnonInStmts(fn.body, definedNames);
					case DConst(f):
						if (f.init != null) collectMissingAnonInExpr(f.init, definedNames);
					case _:
				}
			}
		}
		// Map defined AnonStruct_* classes to matching real classes (extra fields must be nullable).
		for (entry in structFieldTypes) {
			if (!StringTools.startsWith(entry.name, "AnonStruct_")) continue;
			if (anonAliases.exists(entry.name)) continue;
			var match = findBestRealClassForFields(entry.fields, true, entry.types, entry.moduleName);
			if (match != null) {
				anonAliases.set(entry.name, match);
			}
		}
		// Deduplicate remaining defined AnonStruct_* classes whose normalized field signatures match.
		var sigToName = new Map<String, String>();
		for (entry in structFieldTypes) {
			if (!StringTools.startsWith(entry.name, "AnonStruct_")) continue;
			if (anonAliases.exists(entry.name)) continue;
			var parts = new Array<String>();
			for (i in 0...entry.fields.length) {
				var normTy = rewriteAliasType(entry.types[i]);
				parts.push(entry.fields[i] + ":" + brbr.targets.dart.ast.DartPrinterType.printType(normTy));
			}
			parts.sort(function(a, b) return a < b ? -1 : (a > b ? 1 : 0));
			var sig = parts.join("|");
			if (sigToName.exists(sig)) {
				var canonical = sigToName.get(sig);
				if (canonical != null && canonical != entry.name) {
					anonAliases.set(entry.name, canonical);
				}
			} else {
				sigToName.set(sig, entry.name);
			}
		}
	}

	public static function run(
		prog:TProgram<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>
	):TProgram<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt> {
		collectStructFieldTypes(prog);
		var outFiles = new Array<TFile<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>>();
		for (file in prog.files) {
			outFiles.push(runFile(file));
		}
		return {
			target: prog.target,
			files: outFiles,
			entryPoint: prog.entryPoint,
			testEntries: prog.testEntries,
			packageDeps: prog.packageDeps,
			accessGrants: prog.accessGrants,
			externBindings: prog.externBindings
		};
	}

	public static function runFile(
		file:TFile<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>
	):TFile<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt> {
		var outDecls = new Array<TDecl<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>>();
		for (decl in file.decls) {
			outDecls.push(transformDecl(decl));
		}
		var hasPrivateNewRef = fileReferencesIdent(outDecls, "_new");
		if (!hasPrivateNewRef) {
			var filteredDecls = new Array<TDecl<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>>();
			for (decl in outDecls) {
				switch (decl) {
					case DClass(s) if (s.isFinal && StringTools.endsWith(s.name, "_Impl_")):
						var keptMethods = new Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>();
						for (sm in s.staticMethods) {
							if (sm.name != "_new") {
								keptMethods.push(sm);
							}
						}
						filteredDecls.push(DClass({
							fullName: s.fullName,
							name: s.name,
							visibility: s.visibility,
							isValueType: s.isValueType,
							isDataClass: s.isDataClass,
							isFinal: s.isFinal,
							typeParams: s.typeParams,
							superType: s.superType,
							interfaces: s.interfaces,
							ctor: s.ctor,
							fields: s.fields,
							methods: s.methods,
							statics: s.statics,
							staticMethods: keptMethods,
							span: s.span
						}));
					case _:
						filteredDecls.push(decl);
				}
			}
			outDecls = filteredDecls;
		}
		return {
			moduleName: file.moduleName,
			outputPath: file.outputPath,
			isTest: file.isTest,
			headerComments: file.headerComments,
			imports: file.imports,
			requiredHelpers: file.requiredHelpers,
			decls: outDecls
		};
	}

	public static function inferFinalStmts(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var scope = new Array<LocalBinding>();
		return transformBlock(stmts, scope);
	}

	static function transformDecl(
		decl:TDecl<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>
	):TDecl<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt> {
		return switch (decl) {
			case DClass(structDecl):
				DClass(transformStructDecl(structDecl));
			case DInterface(iface):
				var methods = new Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>();
				for (m in iface.methods) {
					methods.push(transformFunc(m));
				}
				DInterface({
					fullName: iface.fullName,
					name: iface.name,
					visibility: iface.visibility,
					typeParams: iface.typeParams,
					superInterfaces: iface.superInterfaces,
					fields: iface.fields,
					methods: methods,
					span: iface.span
				});
			case DEnum(en):
				DEnum(en);
			case DFunc(fn):
				DFunc(transformFunc(fn));
			case DConst(field):
				DConst(transformField(field, true));
			case DTypeAlias(name, visibility, typeParams, target, span):
				DTypeAlias(name, visibility, typeParams, target, span);
			case DTestSuite(name, helpers, staticHelpers, cases, span):
				var outHelpers = new Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>();
				for (h in helpers) {
					outHelpers.push(transformFunc(h));
				}
				var outStatics = new Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>();
				for (sh in staticHelpers) {
					outStatics.push(transformFunc(sh));
				}
				var outCases = new Array<TTestCase<DartStmtExt, DartExprExt, DartTyExt>>();
				for (tc in cases) {
					outCases.push({
						suiteName: tc.suiteName,
						name: tc.name,
						returnsResult: tc.returnsResult,
						body: inferFinalStmts(tc.body),
						span: tc.span
					});
				}
				DTestSuite(name, outHelpers, outStatics, outCases, span);
			case DExt(ext):
				DExt(transformDeclExt(ext));
		};
	}

	static function transformStructDecl(
		decl:TStructDecl<DartStmtExt, DartExprExt, DartTyExt>
	):TStructDecl<DartStmtExt, DartExprExt, DartTyExt> {
		var outCtor = decl.ctor != null ? transformFunc(decl.ctor) : null;
		var outFields = new Array<TField<DartStmtExt, DartExprExt, DartTyExt>>();
		for (f in decl.fields) {
			outFields.push(transformField(f, false));
		}
		var outMethods = new Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>();
		for (m in decl.methods) {
			outMethods.push(transformFunc(m));
		}
		var outStatics = new Array<TField<DartStmtExt, DartExprExt, DartTyExt>>();
		for (s in decl.statics) {
			var tf = transformField(s, true);
			if (tf.init != null && tf.mutability == TMVar && isPureConstScalar(tf.init) && StringTools.startsWith(tf.name, "DEFAULT_")) {
				tf = {
					name: tf.name,
					ty: tf.ty,
					visibility: tf.visibility,
					mutability: TMConst,
					isStatic: tf.isStatic,
					init: tf.init,
					span: tf.span
				};
			}
			outStatics.push(tf);
		}
		var outStaticMethods = new Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>();
		for (sm in decl.staticMethods) {
			outStaticMethods.push(transformFunc(sm));
		}
		return {
			fullName: decl.fullName,
			name: decl.name,
			visibility: decl.visibility,
			isValueType: decl.isValueType,
			isDataClass: decl.isDataClass,
			isFinal: decl.isFinal,
			typeParams: decl.typeParams,
			superType: decl.superType,
			interfaces: decl.interfaces,
			ctor: outCtor,
			fields: outFields,
			methods: outMethods,
			statics: outStatics,
			staticMethods: outStaticMethods,
			span: decl.span
		};
	}

	static function transformDeclExt(ext:DartDeclExt):DartDeclExt {
		return switch (ext) {
			case DDSealedClass(name, typeParams, variants):
				var outVariants = new Array<TStructDecl<DartStmtExt, DartExprExt, DartTyExt>>();
				for (v in variants) {
					outVariants.push(transformStructDecl(v));
				}
				DDSealedClass(name, typeParams, outVariants);
			case DDExtensionDecl(name, onType, methods):
				var outMethods = new Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>();
				for (m in methods) {
					outMethods.push(transformFunc(m));
				}
				DDExtensionDecl(name, onType, outMethods);
			case DDMixinDecl(name, methods):
				var outMethods = new Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>();
				for (m in methods) {
					outMethods.push(transformFunc(m));
				}
				DDMixinDecl(name, outMethods);
			case DDExtensionType(name, typeParams, fieldName, underlying, methods):
				var outMethods = new Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>();
				for (m in methods) {
					outMethods.push(transformFunc(m));
				}
				DDExtensionType(name, typeParams, fieldName, underlying, outMethods);
		};
	}

	static function transformField(
		field:TField<DartStmtExt, DartExprExt, DartTyExt>,
		promoteTopLevelConst:Bool
	):TField<DartStmtExt, DartExprExt, DartTyExt> {
		var scope = new Array<LocalBinding>();
		var outInit = field.init != null ? transformExpr(field.init, scope) : null;
		var outMutability = field.mutability;
		if (promoteTopLevelConst && outInit != null && isPureConstScalar(outInit)) {
			switch (outMutability) {
				case TMLet | TMFinal:
					outMutability = TMConst;
				case TMConst | TMVar:
			}
		}
		return {
			name: field.name,
			ty: rewriteAliasType(field.ty),
			visibility: field.visibility,
			mutability: outMutability,
			isStatic: field.isStatic,
			init: outInit,
			span: field.span
		};
	}

	static function transformFunc(
		fn:TFunc<DartStmtExt, DartExprExt, DartTyExt>
	):TFunc<DartStmtExt, DartExprExt, DartTyExt> {
		var outParams:Array<TParam<DartTyExt>> = [for (p in fn.params) {name: p.name, label: p.label, ty: rewriteAliasType(p.ty), isMutable: p.isMutable, isOptional: p.isOptional, isInout: p.isInout, span: p.span, defaultExpr: p.defaultExpr}];
		var outBody:Null<Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>> = null;
		if (fn.body != null) {
			var scope = new Array<LocalBinding>();
			for (param in outParams) {
				scope.push({name: param.name, assigned: false, nullable: isNullableDartTy(param.ty)});
			}
			outBody = transformBlock(propagateCoalescedNullableParams(outParams, fn.body), scope);
			if (fn.retType != null && isNonVoidExprTy(fn.retType)) {
				outBody = fixNullTailReturnsInStmts(outBody);
			}
		}
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: outParams,
			retType: fn.retType != null ? rewriteAliasType(fn.retType) : null,
			body: outBody,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	static function transformBlock(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		scope:Array<LocalBinding>,
		?nonNullVars:Null<Array<String>>,
		mutateNonNullVars:Bool = false
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var promoted = nonNullVars != null ? (mutateNonNullVars ? nonNullVars : nonNullVars.copy()) : new Array<String>();
		var savedLen = scope.length;
		var transformed = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
		var localBindings = new Array<Null<LocalBinding>>();
		var workStmts = stmts.copy();
		var si = 0;
		while (si < workStmts.length) {
			var stmt = workStmts[si];
			var binding:Null<LocalBinding> = null;
			var nextStmt = switch (stmt) {
				case SLocal(name, ty, mutability, init, span):
					var outInit = init != null ? transformExpr(init, scope, promoted) : null;
					if (outInit != null && ty != null) {
						var targetIsFloat = switch (ty) {
							case TTyFloat(_, _): true;
							case _: false;
						};
						var initIsInt = switch (outInit.ty) {
							case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
							case _: false;
						};
						if (targetIsFloat && initIsInt) {
							outInit = CoreAst.mkExpr(
								ECall(TCTMethod(outInit, "toDouble"), []),
								ty,
								outInit.span
							);
						}
					}
					var effName = name;
					if (nameInScope(name, scope)) {
						var suffix = 1;
						while (nameInScope(name + "__" + suffix, scope)) suffix++;
						effName = name + "__" + suffix;
						var rj = si + 1;
						while (rj < workStmts.length) {
							var rw = renameIdentInStmt(workStmts[rj], name, effName);
							workStmts[rj] = rw.stmt;
							if (rw.shadowed) break;
							rj++;
						}
					}
					if (outInit != null && ty != null) {
						switch [ty, outInit.kind] {
							case [TTyArray(TTyNamed(_, elemName, _), _), EArrayLit(elems)]:
								var fixedElems = new Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>();
								var changed = false;
								for (el in elems) {
									switch (el.kind) {
										case ERecordLit(rn, rfields)
											if (rn != null && rn != elemName && StringTools.startsWith(rn, "AnonStruct_") && StringTools.startsWith(elemName, "AnonStruct_")):
											fixedElems.push(CoreAst.mkExpr(ERecordLit(elemName, rfields), TTyNamed(elemName, elemName, []), el.span));
											changed = true;
										case _:
											fixedElems.push(el);
									}
								}
								if (changed) {
									outInit = CoreAst.mkExpr(EArrayLit(fixedElems), outInit.ty, outInit.span);
								}
							case [TTyFn(_, retTy), ELambda(lParams, lRet, TLBBlock(lStmts))] if (isNonVoidExprTy(retTy)):
								var fixedLambdaBody = fixNullTailReturnsInStmts(lStmts);
								outInit = CoreAst.mkExpr(ELambda(lParams, lRet, TLBBlock(fixedLambdaBody)), outInit.ty, outInit.span);
							case [TTyExt(DTFunction(_, _, retTy)), ELambda(lParams, lRet, TLBBlock(lStmts))] if (isNonVoidExprTy(retTy)):
								var fixedLambdaBody = fixNullTailReturnsInStmts(lStmts);
								outInit = CoreAst.mkExpr(ELambda(lParams, lRet, TLBBlock(fixedLambdaBody)), outInit.ty, outInit.span);
							case [_, EBlockExpr(bstmts, btail)]:
								var tyStr = brbr.targets.dart.ast.DartPrinterType.printType(ty);
								if (tyStr != "void" && tyStr != "dynamic" && tyStr != "Object?" && tyStr != "Object") {
									var nextB = replaceBareReturnsInStmts(bstmts);
									if (!isNullableDartTy(ty)) {
										nextB = fixNullTailReturnsInStmts(nextB);
									}
									if (btail == null && !isNullableDartTy(ty) && !blockAlwaysExits(nextB)) {
										nextB.push(mkStateErrorThrow("unreachable", outInit.span));
									}
									outInit = CoreAst.mkExpr(EBlockExpr(nextB, btail), outInit.ty, outInit.span);
								}
							case _:
						}
					}
					if (outInit != null) {
						addAssertedNonNullNames(outInit, promoted);
					}
					removeName(promoted, effName);
					binding = {name: effName, assigned: false, nullable: ty != null && isNullableDartTy(ty)};
					scope.push(binding);
					SLocal(effName, ty != null ? rewriteAliasType(ty) : null, mutability, outInit, span);
				case SAssign(target, op, value, span):
					var outTarget = transformExpr(target, scope, promoted, true);
					var outValue = transformExpr(value, scope, promoted);
					if (op == null) {
						switch (outValue.kind) {
							case ELambda(lParams, lRet, TLBBlock(lStmts)):
								var fnRet = switch (outTarget.ty) {
									case TTyFn(_, r): r;
									case TTyExt(DTFunction(_, _, r)): r;
									case _: lRet;
								};
								if (fnRet != null && isNonVoidExprTy(fnRet)) {
									outValue = CoreAst.mkExpr(ELambda(lParams, lRet, TLBBlock(fixNullTailReturnsInStmts(lStmts))), outValue.ty, outValue.span);
								}
							case _:
						}
					}
					if (op == null) {
						switch [outTarget.kind, outValue.kind] {
							case [EIndex(recv, _), ERecordLit(rn, rfields)]
								if (rn != null && StringTools.startsWith(rn, "AnonStruct_")):
								var valTargetName:Null<String> = switch (recv.ty) {
									case TTyNamed(_, "Map", [_, TTyNamed(_, tn, _)]): tn;
									case TTyNullable(TTyNamed(_, "Map", [_, TTyNamed(_, tn, _)])): tn;
									case _: null;
								};
								if (valTargetName != null && valTargetName != rn && !StringTools.startsWith(valTargetName, "AnonStruct_")) {
									outValue = CoreAst.mkExpr(ERecordLit(valTargetName, rfields), TTyNamed(valTargetName, valTargetName, []), outValue.span);
								}
							case _:
						}
					}
					markAssignedTarget(outTarget, scope);
					switch (outTarget.kind) {
						case EIdent(tname):
							if (op == null && isDefinitelyNonNullExpr(outValue, promoted, scope)) {
								addName(promoted, tname);
							} else {
								removeName(promoted, tname);
							}
						case _:
							addAssertedNonNullNames(outTarget, promoted);
					}
					addAssertedNonNullNames(outValue, promoted);
					SAssign(outTarget, op, outValue, span);
				case SExpr(expr, span):
					switch (expr.kind) {
						case EBlockExpr(innerStmts, null) if (innerStmts.length == 1):
							switch (innerStmts[0]) {
								case SAssign(t, op, v, asp):
									var outT = transformExpr(t, scope, promoted, true);
									var outV = transformExpr(v, scope, promoted);
									if (op == null) {
										switch [outT.kind, outV.kind] {
											case [EIndex(recv, _), ERecordLit(rn, rfields)]
												if (rn != null && StringTools.startsWith(rn, "AnonStruct_")):
												var valTargetName:Null<String> = switch (recv.ty) {
													case TTyNamed(_, "Map", [_, TTyNamed(_, tn, _)]): tn;
													case TTyNullable(TTyNamed(_, "Map", [_, TTyNamed(_, tn, _)])): tn;
													case _: null;
												};
												if (valTargetName != null && valTargetName != rn && !StringTools.startsWith(valTargetName, "AnonStruct_")) {
													outV = CoreAst.mkExpr(ERecordLit(valTargetName, rfields), TTyNamed(valTargetName, valTargetName, []), outV.span);
												}
											case _:
										}
									}
									markAssignedTarget(outT, scope);
									switch (outT.kind) {
										case EIdent(tname):
											if (op == null && isDefinitelyNonNullExpr(outV, promoted, scope)) {
												addName(promoted, tname);
											} else {
												removeName(promoted, tname);
											}
										case _:
											addAssertedNonNullNames(outT, promoted);
									}
									addAssertedNonNullNames(outV, promoted);
									SAssign(outT, op, outV, asp);
								case _:
									var outExpr = transformExpr(expr, scope, promoted);
									addAssertedNonNullNames(outExpr, promoted);
									SExpr(outExpr, span);
							}
						case _:
							var outExpr = transformExpr(expr, scope, promoted);
							addAssertedNonNullNames(outExpr, promoted);
							SExpr(outExpr, span);
					}
				case SIf(cond, thenBranch, elseBranch, span):
					var outCond = transformExpr(cond, scope, promoted);
					var condIsNullableBool = switch (outCond.ty) {
						case TTyNullable(TTyScalar(TSBool)): true;
						case _: isStructFieldNullable(outCond);
					};
					if (condIsNullableBool) {
						switch (outCond.kind) {
							case EBinary(TBEq | TBNotEq, _, _) | EExt(DENullAssert(_)):
							case _:
								outCond = CoreAst.mkExpr(
									EBinary(TBEq, outCond, CoreAst.mkExpr(ELit(TLBool(true)), TTyScalar(TSBool), outCond.span)),
									TTyScalar(TSBool),
									outCond.span
								);
						}
					}
					var thenPromoted = promoted.copy();
					addAssertedNonNullNames(outCond, thenPromoted);
					addNonNullGuards(outCond, thenPromoted);
					var outThen = transformBlock(thenBranch, scope, thenPromoted, true);
					var elsePromoted = promoted.copy();
					addAssertedNonNullNames(outCond, elsePromoted);
					addNullGuards(outCond, elsePromoted);
					var outElse = elseBranch != null ? transformBlock(elseBranch, scope, elsePromoted) : null;
					var thenExits = blockAlwaysExits(outThen);
					var elseExits = outElse != null && blockAlwaysExits(outElse);
					if (!thenExits) {
						var pi = promoted.length - 1;
						while (pi >= 0) {
							if (thenPromoted.indexOf(promoted[pi]) < 0) {
								promoted.splice(pi, 1);
							}
							pi--;
						}
					}
					if (outElse != null && !elseExits) {
						var pi = promoted.length - 1;
						while (pi >= 0) {
							if (elsePromoted.indexOf(promoted[pi]) < 0) {
								promoted.splice(pi, 1);
							}
							pi--;
						}
					}
					if (outElse == null && thenExits) {
						addNullGuards(outCond, promoted);
					} else if (outElse == null) {
						var nullGuarded = new Array<String>();
						addNullGuards(outCond, nullGuarded);
						for (gname in nullGuarded) {
							if (thenPromoted.indexOf(gname) >= 0) {
								addName(promoted, gname);
							}
						}
					}
					SIf(outCond, outThen, outElse, span);
				case SWhile(cond, body, span):
					var assigned = new Array<String>();
					collectAssignedLocalsInExpr(cond, assigned);
					collectAssignedLocalsInStmts(body, assigned);
					for (a in assigned) {
						removeName(promoted, a);
					}
					var outCond = transformExpr(cond, scope, promoted);
					var bodyPromoted = promoted.copy();
					addNonNullGuards(outCond, bodyPromoted);
					addAssertedNonNullNames(outCond, bodyPromoted);
					var outBody = transformBlock(body, scope, bodyPromoted);
					var pi = promoted.length - 1;
					while (pi >= 0) {
						if (bodyPromoted.indexOf(promoted[pi]) < 0) {
							promoted.splice(pi, 1);
						}
						pi--;
					}
					SWhile(outCond, outBody, span);
				case SDoWhile(body, cond, span):
					var outBody = transformBlock(body, scope, new Array<String>());
					var outCond = transformExpr(cond, scope, new Array<String>());
					promoted.resize(0);
					SDoWhile(outBody, outCond, span);
				case SForIter(itemName, iter, body, span):
					var outIter = transformExpr(iter, scope, promoted);
					var assigned = new Array<String>();
					collectAssignedLocalsInStmts(body, assigned);
					for (a in assigned) {
						if (a != itemName) {
							removeName(promoted, a);
						}
					}
					var loopSaved = scope.length;
					scope.push({name: itemName, assigned: false});
					var bodyPromoted = promoted.copy();
					removeName(bodyPromoted, itemName);
					var outBody = transformBlock(body, scope, bodyPromoted);
					var pi = promoted.length - 1;
					while (pi >= 0) {
						if (promoted[pi] != itemName && bodyPromoted.indexOf(promoted[pi]) < 0) {
							promoted.splice(pi, 1);
						}
						pi--;
					}
					popScopeTo(scope, loopSaved);
					SForIter(itemName, outIter, outBody, span);
				case SForRange(itemName, start, end, inclusive, body, span):
					var outStart = transformExpr(start, scope, promoted);
					var outEnd = transformExpr(end, scope, promoted);
					var assigned = new Array<String>();
					collectAssignedLocalsInStmts(body, assigned);
					for (a in assigned) {
						if (a != itemName) {
							removeName(promoted, a);
						}
					}
					var loopSaved = scope.length;
					scope.push({name: itemName, assigned: false});
					var bodyPromoted = promoted.copy();
					removeName(bodyPromoted, itemName);
					var outBody = transformBlock(body, scope, bodyPromoted);
					var pi = promoted.length - 1;
					while (pi >= 0) {
						if (promoted[pi] != itemName && bodyPromoted.indexOf(promoted[pi]) < 0) {
							promoted.splice(pi, 1);
						}
						pi--;
					}
					popScopeTo(scope, loopSaved);
					SForRange(itemName, outStart, outEnd, inclusive, outBody, span);
				case SSwitch(subject, arms, defaultArm, span):
					var outSubject = transformExpr(subject, scope, promoted);
					var basePromoted = promoted.copy();
					var outArms = new Array<TSwitchArm<DartStmtExt, DartExprExt, DartTyExt>>();
					for (arm in arms) {
						var armSaved = scope.length;
						var armPromoted = basePromoted.copy();
						var outPat = transformCorePattern(arm.pattern, scope);
						var outGuard = arm.guard != null ? transformExpr(arm.guard, scope, armPromoted) : null;
						var outArmBody = transformBlock(arm.body, scope, armPromoted);
						popScopeTo(scope, armSaved);
						var pi = promoted.length - 1;
						while (pi >= 0) {
							if (armPromoted.indexOf(promoted[pi]) < 0) {
								promoted.splice(pi, 1);
							}
							pi--;
						}
						outArms.push({
							pattern: outPat,
							guard: outGuard,
							body: outArmBody
						});
					}
					var defaultPromoted = basePromoted.copy();
					var outDefault = defaultArm != null ? transformBlock(defaultArm, scope, defaultPromoted) : null;
					if (defaultArm != null) {
						var pi = promoted.length - 1;
						while (pi >= 0) {
							if (defaultPromoted.indexOf(promoted[pi]) < 0) {
								promoted.splice(pi, 1);
							}
							pi--;
						}
					}
					SSwitch(outSubject, outArms, outDefault, span);
				case STryCatch(tryBody, errName, catchType, catchBody, finallyBody, span):
					var tryPromoted = promoted.copy();
					var outTry = transformBlock(tryBody, scope, tryPromoted);
					var catchSaved = scope.length;
					scope.push({name: errName, assigned: false});
					var outCatch = transformBlock(catchBody, scope, new Array<String>());
					popScopeTo(scope, catchSaved);
					var outFinally = finallyBody != null ? transformBlock(finallyBody, scope, new Array<String>()) : null;
					promoted.resize(0);
					STryCatch(outTry, errName, catchType, outCatch, outFinally, span);
				case SReturn(value, span):
					var outVal = value != null ? transformExpr(value, scope, promoted) : null;
					SReturn(outVal, span);
				case SThrow(value, span):
					SThrow(transformExpr(value, scope, promoted), span);
				case SBreak(span):
					SBreak(span);
				case SContinue(span):
					SContinue(span);
				case SBlock(innerStmts, span):
					SBlock(transformBlock(innerStmts, scope, promoted), span);
				case SComment(text):
					SComment(text);
				case SExt(ext):
					SExt(transformStmtExt(ext, scope, promoted));
			};
			transformed.push(nextStmt);
			localBindings.push(binding);
			si++;
		}
		popScopeTo(scope, savedLen);
		var result = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
		for (i in 0...transformed.length) {
			var stmt = transformed[i];
			var binding = localBindings[i];
			if (binding != null) {
				switch (stmt) {
					case SLocal(name, ty, mutability, init, span):
						if (!binding.assigned && mutability == TMVar && init != null) {
							stmt = SLocal(name, ty, TMFinal, init, span);
						} else if (binding.assigned && mutability == TMFinal && init != null) {
							stmt = SLocal(name, ty, TMVar, init, span);
						}
					case _:
				}
			}
			result.push(stmt);
		}
		return result;
	}

	static function transformStmtExt(ext:DartStmtExt, scope:Array<LocalBinding>, nonNullVars:Array<String>):DartStmtExt {
		return switch (ext) {
			case DSLateVar(name, ty, init):
				var outInit = init != null ? transformExpr(init, scope, nonNullVars) : null;
				scope.push({name: name, assigned: false});
				DSLateVar(name, ty, outInit);
			case DSSwitchPattern(subject, arms, defaultBody):
				var outSubject = transformExpr(subject, scope, nonNullVars);
				var basePromoted = nonNullVars.copy();
				var outArms = new Array<{pattern:TDartPattern, guard:Null<TExpr<DartStmtExt, DartExprExt, DartTyExt>>, body:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>}>();
				for (arm in arms) {
					var armSaved = scope.length;
					var armPromoted = basePromoted.copy();
					bindDartPattern(arm.pattern, scope);
					var outGuard = arm.guard != null ? transformExpr(arm.guard, scope, armPromoted) : null;
					var outBody = transformBlock(arm.body, scope, armPromoted);
					popScopeTo(scope, armSaved);
					var pi = nonNullVars.length - 1;
					while (pi >= 0) {
						if (armPromoted.indexOf(nonNullVars[pi]) < 0) {
							nonNullVars.splice(pi, 1);
						}
						pi--;
					}
					outArms.push({
						pattern: arm.pattern,
						guard: outGuard,
						body: outBody
					});
				}
				var defaultPromoted = basePromoted.copy();
				var outDefault = defaultBody != null ? transformBlock(defaultBody, scope, defaultPromoted) : null;
				if (defaultBody != null) {
					var pi = nonNullVars.length - 1;
					while (pi >= 0) {
						if (defaultPromoted.indexOf(nonNullVars[pi]) < 0) {
							nonNullVars.splice(pi, 1);
						}
						pi--;
					}
				}
				DSSwitchPattern(outSubject, outArms, outDefault);
		};
	}

	static function transformCorePattern(
		pat:TPattern<DartStmtExt, DartExprExt, DartTyExt>,
		scope:Array<LocalBinding>
	):TPattern<DartStmtExt, DartExprExt, DartTyExt> {
		return switch (pat) {
			case PWildcard:
				PWildcard;
			case PBind(name, isMutable):
				scope.push({name: name, assigned: false});
				PBind(name, isMutable);
			case PLit(expr):
				PLit(transformExpr(expr, scope));
			case PEnum(enumName, variantName, args):
				var outArgs = new Array<TPattern<DartStmtExt, DartExprExt, DartTyExt>>();
				for (arg in args) {
					outArgs.push(transformCorePattern(arg, scope));
				}
				PEnum(enumName, variantName, outArgs);
			case PRecord(fields):
				var outFields = new Array<{name:String, pattern:TPattern<DartStmtExt, DartExprExt, DartTyExt>}>();
				for (field in fields) {
					outFields.push({
						name: field.name,
						pattern: transformCorePattern(field.pattern, scope)
					});
				}
				PRecord(outFields);
			case POr(patterns):
				var outPatterns = new Array<TPattern<DartStmtExt, DartExprExt, DartTyExt>>();
				for (sub in patterns) {
					outPatterns.push(transformCorePattern(sub, scope));
				}
				POr(outPatterns);
		};
	}

	static function bindDartPattern(pat:TDartPattern, scope:Array<LocalBinding>):Void {
		switch (pat) {
			case DPWildcard | DPLit(_):
			case DPBind(name, _):
				scope.push({name: name, assigned: false});
			case DPObject(_, _, fields):
				for (field in fields) {
					bindDartPattern(field.pattern, scope);
				}
			case DPOr(patterns):
				for (sub in patterns) {
					bindDartPattern(sub, scope);
				}
		}
	}

	static function transformExpr(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		scope:Array<LocalBinding>,
		?nonNullVars:Null<Array<String>>,
		suppressNullAssert:Bool = false
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var promoted = nonNullVars != null ? nonNullVars : new Array<String>();
		var nextKind = switch (expr.kind) {
			case ELit(lit):
				ELit(lit);
			case EIdent(name):
				EIdent(name);
			case EQualifiedIdent(qualifier, name):
				EQualifiedIdent(qualifier, name);
			case EField(recv, name):
				var outRecv = transformExpr(recv, scope, promoted);
				var rk = nullableExprKey(recv);
				if (rk != null && promoted.indexOf(rk) >= 0) {
					switch (outRecv.kind) {
						case EIndex(_, _):
							outRecv = CoreAst.mkExpr(EExt(DENullAssert(outRecv)), outRecv.ty, outRecv.span);
						case _:
					}
				}
				EField(outRecv, name);
			case EIndex(recv, index):
				EIndex(transformExpr(recv, scope, promoted), transformExpr(index, scope, promoted));
			case ECall(target, args):
				var outTarget = switch (target) {
					case TCTFreeFunc(name, moduleName):
						TCTFreeFunc(name, moduleName);
					case TCTMethod(recv, name):
						TCTMethod(transformExpr(recv, scope, promoted), name);
					case TCTStaticMethod(typeName, name):
						TCTStaticMethod(typeName, name);
					case TCTClosure(callee):
						TCTClosure(transformExpr(callee, scope, promoted));
					case TCTNew(typeName, typeArgs):
						TCTNew(typeName, typeArgs);
				};
				var outArgs = new Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>();
				var argPromoted = promoted.copy();
				for (arg in args) {
					var outArg = transformExpr(arg, scope, argPromoted);
					addAssertedNonNullNames(outArg, argPromoted);
					outArgs.push(outArg);
				}
				switch (outTarget) {
					case TCTStaticMethod(_, "Ok") | TCTStaticMethod("runtime", "BoringOk") if (outArgs.length == 1):
						switch [expr.ty, outArgs[0].kind] {
							case [TTyNamed(_, local, targs), ERecordLit(rn, rfields)]
								if ((local == "BoringResult" || local == "Result" || local == "BirResult") && targs.length == 2 && rn != null && StringTools.startsWith(rn, "AnonStruct_")):
								switch (targs[0]) {
									case TTyNamed(_, okName, _) if (okName != rn):
										outArgs[0] = CoreAst.mkExpr(ERecordLit(okName, rfields), targs[0], outArgs[0].span);
									case _:
								}
							case [TTyResult(okTy, _), ERecordLit(rn, rfields)]
								if (rn != null && StringTools.startsWith(rn, "AnonStruct_")):
								switch (okTy) {
									case TTyNamed(_, okName, _) if (okName != rn):
										outArgs[0] = CoreAst.mkExpr(ERecordLit(okName, rfields), okTy, outArgs[0].span);
									case _:
								}
							case _:
						}
					case TCTMethod(recv, "add") if (outArgs.length == 1):
						switch [recv.ty, outArgs[0].kind] {
							case [TTyArray(TTyNamed(_, elemName, _), _), ERecordLit(rn, rfields)]
								if (rn != null && StringTools.startsWith(rn, "AnonStruct_") && elemName != rn):
								outArgs[0] = CoreAst.mkExpr(ERecordLit(elemName, rfields), TTyNamed(elemName, elemName, []), outArgs[0].span);
							case _:
						}
					case _:
				}
				ECall(outTarget, outArgs);
			case EUnary(op, operand):
				EUnary(op, transformExpr(operand, scope, promoted));
			case EBinary(TBBoolAnd, left, right):
				var outLeft = transformExpr(left, scope, promoted);
				var rightPromoted = promoted.copy();
				addAssertedNonNullNames(outLeft, rightPromoted);
				addNonNullGuards(outLeft, rightPromoted);
				EBinary(TBBoolAnd, outLeft, transformExpr(right, scope, rightPromoted));
			case EBinary(TBBoolOr, left, right):
				var outLeft = transformExpr(left, scope, promoted);
				var rightPromoted = promoted.copy();
				addAssertedNonNullNames(outLeft, rightPromoted);
				addNullGuards(outLeft, rightPromoted);
				EBinary(TBBoolOr, outLeft, transformExpr(right, scope, rightPromoted));
			case EBinary(op, left, right):
				var isNullCmp = (op == TBEq || op == TBNotEq) && (switch [left.kind, right.kind] {
					case [_, ELit(TLNull)] | [ELit(TLNull), _]: true;
					case _: false;
				});
				var outLeft = transformExpr(left, scope, promoted, isNullCmp);
				var rightPromoted = promoted.copy();
				addAssertedNonNullNames(outLeft, rightPromoted);
				EBinary(op, outLeft, transformExpr(right, scope, rightPromoted, isNullCmp));
			case EArrayLit(elems):
				var outElems = new Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>();
				for (elem in elems) {
					outElems.push(transformExpr(elem, scope, promoted));
				}
				EArrayLit(outElems);
			case ETupleLit(elems):
				var outElems = new Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>();
				for (elem in elems) {
					outElems.push(transformExpr(elem, scope, promoted));
				}
				ETupleLit(outElems);
			case ERecordLit(typeName, fields):
				var resolvedTypeName = typeName != null ? resolveAliasName(typeName) : null;
				var outFields = new Array<{name:String, value:TExpr<DartStmtExt, DartExprExt, DartTyExt>}>();
				for (field in fields) {
					var val = transformExpr(field.value, scope, promoted);
					if (resolvedTypeName != null) {
						var declaredTy = lookupStructFieldType(resolvedTypeName, field.name);
						if (declaredTy != null) {
							switch [declaredTy, val.kind] {
								case [TTyArray(_, _), EArrayLit(elems)] if (elems.length == 0):
									val = CoreAst.mkExpr(EArrayLit([]), rewriteAliasType(declaredTy), val.span);
								case [TTyFloat(_, _), _] | [TTyNullable(TTyFloat(_, _)), _]:
									var valIsInt = switch (val.ty) {
										case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
										case _: false;
									};
									if (valIsInt) {
										var targetFloat = switch (declaredTy) {
											case TTyNullable(inner): inner;
											case _: declaredTy;
										};
										val = CoreAst.mkExpr(
											ECall(TCTMethod(val, "toDouble"), []),
											targetFloat,
											val.span
										);
									}
								case _:
							}
						}
						var valIsNullable = isNullableDartTy(val.ty) || switch (val.kind) {
							case EIdent(nm):
								var found = false;
								var bi = scope.length - 1;
								while (bi >= 0) {
									if (scope[bi].name == nm) {
										found = scope[bi].nullable == true;
										break;
									}
									bi--;
								}
								found && promoted.indexOf(nm) < 0;
							case _: false;
						};
						if (declaredTy != null && !isNullableDartTy(declaredTy) && valIsNullable) {
							var isNullOrUnwrapped = switch (val.kind) {
								case ELit(TLNull) | EExt(DENullAssert(_)): true;
								case _: false;
							};
							if (!isNullOrUnwrapped) {
								val = CoreAst.mkExpr(EExt(DENullAssert(val)), declaredTy, val.span);
							}
						}
					}
					outFields.push({
						name: field.name,
						value: val
					});
				}
				ERecordLit(resolvedTypeName, outFields);
			case ECond(cond, thenExpr, elseExpr):
				var outCond = transformExpr(cond, scope, promoted);
				var folded:Null<TExprKind<DartStmtExt, DartExprExt, DartTyExt>> = switch (outCond.kind) {
					case EBinary(TBEq, l, r):
						switch [l.kind, r.kind] {
							case [EIdent(name), ELit(TLNull)] | [ELit(TLNull), EIdent(name)] if (promoted.indexOf(name) >= 0 || isKnownNonNullLocal(name, scope)):
								transformExpr(elseExpr, scope, promoted).kind;
							case _:
								null;
						}
					case EBinary(TBNotEq, l, r):
						switch [l.kind, r.kind] {
							case [EIdent(name), ELit(TLNull)] | [ELit(TLNull), EIdent(name)] if (promoted.indexOf(name) >= 0 || isKnownNonNullLocal(name, scope)):
								transformExpr(thenExpr, scope, promoted).kind;
							case _:
								null;
						}
					case _:
						null;
				};
				if (folded != null) {
					folded;
				} else {
					var thenPromoted = promoted.copy();
					addNonNullGuards(outCond, thenPromoted);
					var elsePromoted = promoted.copy();
					addNullGuards(outCond, elsePromoted);
					var outThen = transformExpr(thenExpr, scope, thenPromoted);
					var containsKeyMap:Null<TExpr<DartStmtExt, DartExprExt, DartTyExt>> = null;
					var containsKeyArg:Null<TExpr<DartStmtExt, DartExprExt, DartTyExt>> = null;
					switch (outCond.kind) {
						case ECall(TCTMethod(recv, "containsKey"), [keyArg]):
							containsKeyMap = recv;
							containsKeyArg = keyArg;
						case _:
					}
					if (containsKeyMap != null && containsKeyArg != null) {
						switch (outThen.kind) {
							case EIndex(idxRecv, idxKey) if (Std.string(idxRecv.kind) == Std.string(containsKeyMap.kind) && Std.string(idxKey.kind) == Std.string(containsKeyArg.kind)):
								outThen = CoreAst.mkExpr(EExt(DENullAssert(outThen)), outThen.ty, outThen.span);
							case _:
						}
					}
					ECond(outCond, outThen, transformExpr(elseExpr, scope, elsePromoted));
				}
			case ECast(inner, targetType, castKind):
				ECast(transformExpr(inner, scope, promoted), targetType, castKind);
			case ELambda(params, retType, body):
				var saved = scope.length;
				for (param in params) {
					scope.push({name: param.name, assigned: false});
				}
				var outBody = switch (body) {
					case TLBExpr(bodyExpr):
						TLBExpr(transformExpr(bodyExpr, scope, new Array<String>()));
					case TLBBlock(stmts):
						TLBBlock(transformBlock(stmts, scope, new Array<String>()));
				};
				popScopeTo(scope, saved);
				ELambda(params, retType, outBody);
			case EBlockExpr(stmts, tail):
				var unwrappedThis:Null<TExprKind<DartStmtExt, DartExprExt, DartTyExt>> = null;
				if (stmts.length == 1 && tail != null) {
					switch ([stmts[0], tail.kind]) {
						case [SLocal(lName, _, _, init, _), EIdent(rName)] if (lName == "this_" && rName == "this_" && init != null):
							var outInit = transformExpr(init, scope, promoted);
							unwrappedThis = switch (outInit.kind) {
								case EField(_, "value"): outInit.kind;
								case _: EField(outInit, "value");
							};
						case _:
					}
				}
				if (unwrappedThis != null) {
					unwrappedThis;
				} else {
					var saved = scope.length;
					var outStmts = transformBlock(stmts, scope, promoted);
					var outTail = tail != null ? transformExpr(tail, scope, promoted) : null;
					var capNames = new Array<String>();
					for (pn in promoted) {
						if (pn.indexOf(".") < 0 && pn.indexOf("[") < 0 && isNullableLocal(pn, scope)) {
							capNames.push(pn);
						}
					}
					if (capNames.length > 0) {
						outStmts = assertCapturedInStmts(outStmts, capNames);
						if (outTail != null) {
							outTail = assertCapturedInExpr(outTail, capNames, false);
						}
					}
					if (expr.ty != null && isNonVoidExprTy(expr.ty)) {
						outStmts = replaceBareReturnsInStmts(outStmts);
						if (outTail == null && !blockAlwaysExits(outStmts)) {
							outStmts.push(mkStateErrorThrow("unreachable", expr.span));
						}
					}
					popScopeTo(scope, saved);
					EBlockExpr(outStmts, outTail);
				}
			case EExt(ext):
				switch (ext) {
					case DENullAssert(inner):
						var outInner = transformExpr(inner, scope, promoted, true);
						switch (outInner.kind) {
							case EIdent(name) if (promoted.indexOf(name) >= 0 || isKnownNonNullLocal(name, scope)):
								outInner.kind;
							case ECall(TCTMethod(_, "codeUnitAt"), _):
								outInner.kind;
							case ECond(_, _, _) if (isDefinitelyNonNullExpr(outInner, promoted, scope)):
								outInner.kind;
							case EExt(DENullAssert(unwrapped)):
								EExt(DENullAssert(unwrapped));
							case _:
								EExt(DENullAssert(outInner));
						}
					case DEIfNull(left, right):
						var outLeft = transformExpr(left, scope, promoted);
						var outRight = transformExpr(right, scope, promoted);
						switch (outLeft.kind) {
							case EIdent(name) if (promoted.indexOf(name) >= 0 || isKnownNonNullLocal(name, scope)):
								outLeft.kind;
							case _:
								EExt(DEIfNull(outLeft, outRight));
						}
					case DEConditionalAccess(recv, member):
						var outRecv = transformExpr(recv, scope, promoted, true);
						switch (outRecv.kind) {
							case EIdent(name) if (promoted.indexOf(name) >= 0):
								EField(outRecv, member);
							case _:
								EExt(DEConditionalAccess(outRecv, member));
						}
					case _:
						EExt(transformExprExt(ext, scope, promoted));
				}
		};
		var outTy = expr.ty != null ? rewriteAliasType(expr.ty) : null;
		var outExpr:TExpr<DartStmtExt, DartExprExt, DartTyExt> = {
			kind: nextKind,
			ty: outTy,
			span: expr.span
		};
		if (!suppressNullAssert) {
			switch (nextKind) {
				case EField(_, _):
					var ek = nullableExprKey(outExpr);
					if (ek != null && promoted.indexOf(ek) >= 0) {
						outExpr = {
							kind: EExt(DENullAssert(outExpr)),
							ty: outTy,
							span: expr.span
						};
					}
				case _:
			}
		}
		return outExpr;
	}

	static function nameInScope(name:String, scope:Array<LocalBinding>):Bool {
		var i = scope.length - 1;
		while (i >= 0) {
			if (scope[i].name == name) return true;
			i--;
		}
		return false;
	}

	static function exprUsesIdent(expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>, name:String):Bool {
		return switch (expr.kind) {
			case EIdent(n): n == name;
			case EBinary(_, l, r): exprUsesIdent(l, name) || exprUsesIdent(r, name);
			case EUnary(_, inner): exprUsesIdent(inner, name);
			case ECast(inner, _, _): exprUsesIdent(inner, name);
			case EField(recv, _): exprUsesIdent(recv, name);
			case EIndex(recv, idx): exprUsesIdent(recv, name) || exprUsesIdent(idx, name);
			case ECond(c, t, e): exprUsesIdent(c, name) || exprUsesIdent(t, name) || exprUsesIdent(e, name);
			case EArrayLit(elems), ETupleLit(elems):
				var hit = false;
				for (el in elems) if (exprUsesIdent(el, name)) { hit = true; break; }
				hit;
			case ERecordLit(_, fields):
				var hit = false;
				for (f in fields) if (exprUsesIdent(f.value, name)) { hit = true; break; }
				hit;
			case ELambda(params, _, body):
				var shadowed = false;
				for (p in params) if (p.name == name) { shadowed = true; break; }
				if (shadowed) false else switch (body) {
					case TLBExpr(be): exprUsesIdent(be, name);
					case TLBBlock(bs): stmtsUseIdent(bs, name);
				};
			case EBlockExpr(stmts, tail):
				var shadowed = false;
				var hit = false;
				for (st in stmts) {
					var res = stmtUsesIdent(st, name);
					if (res.hit) { hit = true; break; }
					if (res.shadowed) { shadowed = true; break; }
				}
				hit || (!shadowed && tail != null && exprUsesIdent(tail, name));
			case ECall(target, args):
				var hit = switch (target) {
					case TCTMethod(recv, _): exprUsesIdent(recv, name);
					case TCTClosure(callee): exprUsesIdent(callee, name);
					case _: false;
				};
				if (!hit) { for (a in args) if (exprUsesIdent(a, name)) { hit = true; break; } }
				hit;
			case EExt(ext):
				switch (ext) {
					case DENullAssert(inner), DEIsCheck(inner, _, _), DEConditionalAccess(inner, _), DEConstLit(inner):
						exprUsesIdent(inner, name);
					case DEIfNull(l, r), DEIntDiv(l, r):
						exprUsesIdent(l, name) || exprUsesIdent(r, name);
					case DECascade(recv, ops):
						var hit = exprUsesIdent(recv, name);
						if (!hit) { for (o in ops) if (exprUsesIdent(o, name)) { hit = true; break; } }
						hit;
					case DESwitchExpr(subj, arms):
						var hit = exprUsesIdent(subj, name);
						if (!hit) {
							for (a in arms) {
								if (!dartPatternBinds(a.pattern, name) && exprUsesIdent(a.value, name)) {
									hit = true;
									break;
								}
							}
						}
						hit;
					case DEPrefixedRef(_, _):
						false;
				}
			case _: false;
		};
	}

	static function stmtsUseIdent(stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>, name:String):Bool {
		for (st in stmts) {
			var res = stmtUsesIdent(st, name);
			if (res.hit) return true;
			if (res.shadowed) return false;
		}
		return false;
	}

	static function stmtUsesIdent(stmt:TStmt<DartStmtExt, DartExprExt, DartTyExt>, name:String):{hit:Bool, shadowed:Bool} {
		return switch (stmt) {
			case SLocal(n, _, _, init, _):
				{hit: init != null && exprUsesIdent(init, name), shadowed: n == name};
			case SAssign(t, _, v, _):
				{hit: exprUsesIdent(t, name) || exprUsesIdent(v, name), shadowed: false};
			case SExpr(e, _), SThrow(e, _):
				{hit: exprUsesIdent(e, name), shadowed: false};
			case SReturn(e, _):
				{hit: e != null && exprUsesIdent(e, name), shadowed: false};
			case SIf(c, tb, eb, _):
				{hit: exprUsesIdent(c, name) || stmtsUseIdent(tb, name) || (eb != null && stmtsUseIdent(eb, name)), shadowed: false};
			case SWhile(c, b, _):
				{hit: exprUsesIdent(c, name) || stmtsUseIdent(b, name), shadowed: false};
			case SDoWhile(b, c, _):
				{hit: stmtsUseIdent(b, name) || exprUsesIdent(c, name), shadowed: false};
			case SForIter(it, iter, b, _):
				{hit: exprUsesIdent(iter, name) || (it != name && stmtsUseIdent(b, name)), shadowed: false};
			case SForRange(it, st, en, _, b, _):
				{hit: exprUsesIdent(st, name) || exprUsesIdent(en, name) || (it != name && stmtsUseIdent(b, name)), shadowed: false};
			case SSwitch(subj, arms, defB, _):
				var hit = exprUsesIdent(subj, name);
				if (!hit) {
					for (a in arms) {
						if ((a.guard != null && exprUsesIdent(a.guard, name)) || stmtsUseIdent(a.body, name)) {
							hit = true;
							break;
						}
					}
				}
				if (!hit && defB != null) hit = stmtsUseIdent(defB, name);
				{hit: hit, shadowed: false};
			case STryCatch(tb, en, _, cb, fb, _):
				{hit: stmtsUseIdent(tb, name) || (en != name && stmtsUseIdent(cb, name)) || (fb != null && stmtsUseIdent(fb, name)), shadowed: false};
			case SBlock(b, _):
				{hit: stmtsUseIdent(b, name), shadowed: false};
			case SExt(DSLateVar(n, _, init)):
				{hit: init != null && exprUsesIdent(init, name), shadowed: n == name};
			case SExt(DSSwitchPattern(subj, arms, defB)):
				var hit = exprUsesIdent(subj, name);
				if (!hit) {
					for (a in arms) {
						if (!dartPatternBinds(a.pattern, name) && ((a.guard != null && exprUsesIdent(a.guard, name)) || stmtsUseIdent(a.body, name))) {
							hit = true;
							break;
						}
					}
				}
				if (!hit && defB != null) hit = stmtsUseIdent(defB, name);
				{hit: hit, shadowed: false};
			case SBreak(_) | SContinue(_) | SComment(_):
				{hit: false, shadowed: false};
		};
	}

	static function dartPatternBinds(p:TDartPattern, name:String):Bool {
		return switch (p) {
			case DPWildcard | DPLit(_): false;
			case DPBind(n, _): n == name;
			case DPObject(_, _, fields):
				for (f in fields) if (dartPatternBinds(f.pattern, name)) return true;
				false;
			case DPOr(pats):
				for (sub in pats) if (dartPatternBinds(sub, name)) return true;
				false;
		};
	}

	static function collectDartPatternBinds(p:TDartPattern, out:Array<String>):Void {
		switch (p) {
			case DPWildcard | DPLit(_):
			case DPBind(n, _):
				out.push(n);
			case DPObject(_, _, fields):
				for (f in fields) collectDartPatternBinds(f.pattern, out);
			case DPOr(pats):
				for (sub in pats) collectDartPatternBinds(sub, out);
		}
	}

	static function renameIdentInExpr(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		oldName:String,
		newName:String
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var kind = switch (expr.kind) {
			case EIdent(n): EIdent(n == oldName ? newName : n);
			case EBinary(op, l, r): EBinary(op, renameIdentInExpr(l, oldName, newName), renameIdentInExpr(r, oldName, newName));
			case EUnary(op, inner): EUnary(op, renameIdentInExpr(inner, oldName, newName));
			case ECast(inner, ty, kind): ECast(renameIdentInExpr(inner, oldName, newName), ty, kind);
			case EField(recv, field): EField(renameIdentInExpr(recv, oldName, newName), field);
			case EIndex(recv, idx): EIndex(renameIdentInExpr(recv, oldName, newName), renameIdentInExpr(idx, oldName, newName));
			case ECond(c, t, e): ECond(renameIdentInExpr(c, oldName, newName), renameIdentInExpr(t, oldName, newName), renameIdentInExpr(e, oldName, newName));
			case EArrayLit(elems):
				EArrayLit([for (el in elems) renameIdentInExpr(el, oldName, newName)]);
			case ETupleLit(elems):
				ETupleLit([for (el in elems) renameIdentInExpr(el, oldName, newName)]);
			case ERecordLit(tn, fields):
				ERecordLit(tn, [for (f in fields) {name: f.name, value: renameIdentInExpr(f.value, oldName, newName)}]);
			case ELambda(params, retTy, body):
				var shadowed = false;
				for (p in params) if (p.name == oldName) { shadowed = true; break; }
				if (shadowed) {
					expr.kind;
				} else {
					var nb = switch (body) {
						case TLBExpr(be): TLBExpr(renameIdentInExpr(be, oldName, newName));
						case TLBBlock(bs): TLBBlock(renameIdentInStmts(bs, oldName, newName));
					};
					ELambda(params, retTy, nb);
				}
			case EBlockExpr(stmts, tail):
				var outStmts = [];
				var stopped = false;
				for (st in stmts) {
					if (stopped) {
						outStmts.push(st);
						continue;
					}
					var r = renameIdentInStmt(st, oldName, newName);
					outStmts.push(r.stmt);
					if (r.shadowed) stopped = true;
				}
				var nt = tail != null ? (stopped ? tail : renameIdentInExpr(tail, oldName, newName)) : null;
				EBlockExpr(outStmts, nt);
			case ECall(target, args):
				var nt = switch (target) {
					case TCTMethod(recv, m): TCTMethod(renameIdentInExpr(recv, oldName, newName), m);
					case TCTClosure(callee): TCTClosure(renameIdentInExpr(callee, oldName, newName));
					case _: target;
				};
				ECall(nt, [for (a in args) renameIdentInExpr(a, oldName, newName)]);
			case EExt(DENullAssert(inner)):
				EExt(DENullAssert(renameIdentInExpr(inner, oldName, newName)));
			case EExt(DEIsCheck(inner, target, neg)):
				EExt(DEIsCheck(renameIdentInExpr(inner, oldName, newName), target, neg));
			case EExt(DEConditionalAccess(recv, member)):
				EExt(DEConditionalAccess(renameIdentInExpr(recv, oldName, newName), member));
			case EExt(DEIfNull(l, r)):
				EExt(DEIfNull(renameIdentInExpr(l, oldName, newName), renameIdentInExpr(r, oldName, newName)));
			case EExt(DECascade(recv, ops)):
				EExt(DECascade(renameIdentInExpr(recv, oldName, newName), [for (o in ops) renameIdentInExpr(o, oldName, newName)]));
			case EExt(DEConstLit(inner)):
				EExt(DEConstLit(renameIdentInExpr(inner, oldName, newName)));
			case EExt(DESwitchExpr(subj, arms)):
				EExt(DESwitchExpr(
					renameIdentInExpr(subj, oldName, newName),
					[for (a in arms) {
						pattern: a.pattern,
						value: dartPatternBinds(a.pattern, oldName) ? a.value : renameIdentInExpr(a.value, oldName, newName)
					}]
				));
			case EExt(DEIntDiv(l, r)):
				EExt(DEIntDiv(renameIdentInExpr(l, oldName, newName), renameIdentInExpr(r, oldName, newName)));
			case _: expr.kind;
		};
		return {kind: kind, ty: expr.ty, span: expr.span};
	}

	static function renameIdentInStmt(
		stmt:TStmt<DartStmtExt, DartExprExt, DartTyExt>,
		oldName:String,
		newName:String
	):{stmt:TStmt<DartStmtExt, DartExprExt, DartTyExt>, shadowed:Bool} {
		return switch (stmt) {
			case SLocal(n, ty, m, init, sp):
				var ni = init != null ? renameIdentInExpr(init, oldName, newName) : null;
				{stmt: SLocal(n, ty, m, ni, sp), shadowed: n == oldName};
			case SReturn(e, sp):
				{stmt: SReturn(e != null ? renameIdentInExpr(e, oldName, newName) : null, sp), shadowed: false};
			case SThrow(e, sp):
				{stmt: SThrow(renameIdentInExpr(e, oldName, newName), sp), shadowed: false};
			case SAssign(t, op, v, sp):
				{stmt: SAssign(renameIdentInExpr(t, oldName, newName), op, renameIdentInExpr(v, oldName, newName), sp), shadowed: false};
			case SExpr(e, sp):
				{stmt: SExpr(renameIdentInExpr(e, oldName, newName), sp), shadowed: false};
			case SIf(c, tb, eb, sp):
				{stmt: SIf(renameIdentInExpr(c, oldName, newName), renameIdentInStmts(tb, oldName, newName), eb != null ? renameIdentInStmts(eb, oldName, newName) : null, sp), shadowed: false};
			case SWhile(c, b, sp):
				{stmt: SWhile(renameIdentInExpr(c, oldName, newName), renameIdentInStmts(b, oldName, newName), sp), shadowed: false};
			case SDoWhile(b, c, sp):
				{stmt: SDoWhile(renameIdentInStmts(b, oldName, newName), renameIdentInExpr(c, oldName, newName), sp), shadowed: false};
			case SForIter(n, it, b, sp):
				var nit = renameIdentInExpr(it, oldName, newName);
				var nb = n == oldName ? b : renameIdentInStmts(b, oldName, newName);
				{stmt: SForIter(n, nit, nb, sp), shadowed: false};
			case SForRange(n, st2, en, inc, b, sp):
				var ns = renameIdentInExpr(st2, oldName, newName);
				var ne = renameIdentInExpr(en, oldName, newName);
				var nb = n == oldName ? b : renameIdentInStmts(b, oldName, newName);
				{stmt: SForRange(n, ns, ne, inc, nb, sp), shadowed: false};
			case SBlock(b, sp):
				{stmt: SBlock(renameIdentInStmts(b, oldName, newName), sp), shadowed: false};
			case SSwitch(subj, arms, def, sp):
				var nArms = [for (a in arms) {
					pattern: a.pattern,
					guard: a.guard != null ? renameIdentInExpr(a.guard, oldName, newName) : null,
					body: renameIdentInStmts(a.body, oldName, newName)
				}];
				{stmt: SSwitch(renameIdentInExpr(subj, oldName, newName), nArms, def != null ? renameIdentInStmts(def, oldName, newName) : null, sp), shadowed: false};
			case STryCatch(tb, cv, ct, cb, fb, sp):
				var ntb = renameIdentInStmts(tb, oldName, newName);
				var ncb = cv == oldName ? cb : renameIdentInStmts(cb, oldName, newName);
				var nfb = fb != null ? renameIdentInStmts(fb, oldName, newName) : null;
				{stmt: STryCatch(ntb, cv, ct, ncb, nfb, sp), shadowed: false};
			case SExt(DSLateVar(n, ty, init)):
				var ni = init != null ? renameIdentInExpr(init, oldName, newName) : null;
				{stmt: SExt(DSLateVar(n, ty, ni)), shadowed: n == oldName};
			case SExt(DSSwitchPattern(subj, arms, def)):
				var nArms = [for (a in arms) {
					var binds = dartPatternBinds(a.pattern, oldName);
					{
						pattern: a.pattern,
						guard: a.guard != null ? (binds ? a.guard : renameIdentInExpr(a.guard, oldName, newName)) : null,
						body: binds ? a.body : renameIdentInStmts(a.body, oldName, newName)
					};
				}];
				{stmt: SExt(DSSwitchPattern(renameIdentInExpr(subj, oldName, newName), nArms, def != null ? renameIdentInStmts(def, oldName, newName) : null)), shadowed: false};
			case _:
				{stmt: stmt, shadowed: false};
		};
	}

	static function renameIdentInStmts(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		oldName:String,
		newName:String
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var out = [];
		var stopped = false;
		for (st in stmts) {
			if (stopped) { out.push(st); continue; }
			var r = renameIdentInStmt(st, oldName, newName);
			out.push(r.stmt);
			if (r.shadowed) stopped = true;
		}
		return out;
	}

	static function isKnownNonNullLocal(name:String, scope:Array<LocalBinding>):Bool {
		var i = scope.length - 1;
		while (i >= 0) {
			if (scope[i].name == name) {
				return scope[i].nullable == false;
			}
			i--;
		}
		return false;
	}

	static function isNonVoidExprTy(ty:TType<DartTyExt>):Bool {
		return switch (ty) {
			case TTyScalar(TSVoid | TSUnit) | TTyNullable(_): false;
			case _: true;
		};
	}

	static function mkStateErrorThrow(msg:String, span:bir.IrAst.IrSpan):TStmt<DartStmtExt, DartExprExt, DartTyExt> {
		var msgExpr = CoreAst.mkExpr(ELit(TLString(msg)), TTyScalar(TSString), span);
		var errExpr = CoreAst.mkExpr(
			ECall(TCTNew("StateError", []), [msgExpr]),
			TTyNamed("StateError", "StateError", []),
			span
		);
		return SThrow(errExpr, span);
	}

	static function fixNullTailReturnsInStmts(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var out = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
		for (st in stmts) {
			out.push(switch (st) {
				case SReturn(val, sp) if (val != null):
					switch (val.kind) {
						case EBlockExpr(bstmts, btail):
							var isTailNull = btail != null && btail.kind.match(ELit(TLNull));
							var isLastReturnNull = btail == null && bstmts.length > 0 && switch (bstmts[bstmts.length - 1]) {
								case SReturn(rv, _) if (rv != null && rv.kind.match(ELit(TLNull))): true;
								case _: false;
							};
							if (isTailNull || isLastReturnNull) {
								var newB = isLastReturnNull ? bstmts.slice(0, bstmts.length - 1) : bstmts.copy();
								if (newB.length > 0) {
									switch (newB[newB.length - 1]) {
										case SIf(ic, itb, ieb, isp) if (itb.length > 0):
											var nt = itb.copy();
											switch (nt[nt.length - 1]) {
												case SExpr(e, esp):
													nt[nt.length - 1] = SReturn(e, esp);
													newB[newB.length - 1] = SIf(ic, nt, ieb, isp);
												case _:
											}
										case _:
									}
								}
								if (!blockAlwaysExits(newB)) {
									newB.push(mkStateErrorThrow("unreachable", val.span));
								}
								SReturn(CoreAst.mkExpr(EBlockExpr(newB, null), val.ty, val.span), sp);
							} else {
								st;
							}
						case _:
							st;
					}
				case SIf(c, tb, eb, sp):
					SIf(c, fixNullTailReturnsInStmts(tb), eb != null ? fixNullTailReturnsInStmts(eb) : null, sp);
				case SWhile(c, b, sp):
					SWhile(c, fixNullTailReturnsInStmts(b), sp);
				case SDoWhile(b, c, sp):
					SDoWhile(fixNullTailReturnsInStmts(b), c, sp);
				case SForIter(n, it, b, sp):
					SForIter(n, it, fixNullTailReturnsInStmts(b), sp);
				case SForRange(n, st2, en, inc, b, sp):
					SForRange(n, st2, en, inc, fixNullTailReturnsInStmts(b), sp);
				case SBlock(b, sp):
					SBlock(fixNullTailReturnsInStmts(b), sp);
				case STryCatch(tb, cv, ct, cb, fb, sp):
					STryCatch(fixNullTailReturnsInStmts(tb), cv, ct, fixNullTailReturnsInStmts(cb), fb != null ? fixNullTailReturnsInStmts(fb) : null, sp);
				case SSwitch(subj, arms, def, sp):
					var outArms = [for (a in arms) {pattern: a.pattern, guard: a.guard, body: fixNullTailReturnsInStmts(a.body)}];
					SSwitch(subj, outArms, def != null ? fixNullTailReturnsInStmts(def) : null, sp);
				case SExt(DSSwitchPattern(subj, arms, def)):
					var outArms = [for (a in arms) {pattern: a.pattern, guard: a.guard, body: fixNullTailReturnsInStmts(a.body)}];
					SExt(DSSwitchPattern(subj, outArms, def != null ? fixNullTailReturnsInStmts(def) : null));
				case _:
					st;
			});
		}
		return out;
	}

	static function replaceBareReturnsInStmts(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var out = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
		for (st in stmts) {
			out.push(switch (st) {
				case SReturn(null, sp):
					mkStateErrorThrow("early return in typed block", sp);
				case SIf(c, tb, eb, sp):
					SIf(c, replaceBareReturnsInStmts(tb), eb != null ? replaceBareReturnsInStmts(eb) : null, sp);
				case SWhile(c, b, sp):
					SWhile(c, replaceBareReturnsInStmts(b), sp);
				case SDoWhile(b, c, sp):
					SDoWhile(replaceBareReturnsInStmts(b), c, sp);
				case SForIter(n, it, b, sp):
					SForIter(n, it, replaceBareReturnsInStmts(b), sp);
				case SForRange(n, st, en, inc, b, sp):
					SForRange(n, st, en, inc, replaceBareReturnsInStmts(b), sp);
				case SBlock(b, sp):
					SBlock(replaceBareReturnsInStmts(b), sp);
				case STryCatch(tb, cv, ct, cb, fb, sp):
					STryCatch(replaceBareReturnsInStmts(tb), cv, ct, replaceBareReturnsInStmts(cb), fb != null ? replaceBareReturnsInStmts(fb) : null, sp);
				case SSwitch(subj, arms, def, sp):
					var outArms = [for (a in arms) {pattern: a.pattern, guard: a.guard, body: replaceBareReturnsInStmts(a.body)}];
					SSwitch(subj, outArms, def != null ? replaceBareReturnsInStmts(def) : null, sp);
				case SExt(DSSwitchPattern(subj, arms, def)):
					var outArms = [for (a in arms) {pattern: a.pattern, guard: a.guard, body: replaceBareReturnsInStmts(a.body)}];
					SExt(DSSwitchPattern(subj, outArms, def != null ? replaceBareReturnsInStmts(def) : null));
				case _:
					st;
			});
		}
		return out;
	}

	static function isNullableLocal(name:String, scope:Array<LocalBinding>):Bool {
		var i = scope.length - 1;
		while (i >= 0) {
			if (scope[i].name == name) {
				return scope[i].nullable == true;
			}
			i--;
		}
		return false;
	}

	static function assertCapturedInExpr(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		capNames:Array<String>,
		suppress:Bool
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var nextKind = switch (expr.kind) {
			case EIdent(name) if (!suppress && capNames.indexOf(name) >= 0):
				return {
					kind: EExt(DENullAssert(expr)),
					ty: expr.ty,
					span: expr.span
				};
			case EField(recv, field):
				EField(assertCapturedInExpr(recv, capNames, false), field);
			case EIndex(recv, idx):
				EIndex(assertCapturedInExpr(recv, capNames, false), assertCapturedInExpr(idx, capNames, false));
			case EUnary(op, inner):
				EUnary(op, assertCapturedInExpr(inner, capNames, false));
			case ECast(inner, ty, ck):
				ECast(assertCapturedInExpr(inner, capNames, false), ty, ck);
			case EBinary(op, l, r):
				var isNullCmp = (op == TBEq || op == TBNotEq) && (switch [l.kind, r.kind] {
					case [_, ELit(TLNull)] | [ELit(TLNull), _]: true;
					case _: false;
				});
				EBinary(op, assertCapturedInExpr(l, capNames, isNullCmp), assertCapturedInExpr(r, capNames, isNullCmp));
			case ECond(c, t, e):
				ECond(assertCapturedInExpr(c, capNames, false), assertCapturedInExpr(t, capNames, false), assertCapturedInExpr(e, capNames, false));
			case EArrayLit(elems):
				EArrayLit([for (el in elems) assertCapturedInExpr(el, capNames, false)]);
			case ETupleLit(elems):
				ETupleLit([for (el in elems) assertCapturedInExpr(el, capNames, false)]);
			case ERecordLit(tn, fields):
				ERecordLit(tn, [for (f in fields) {name: f.name, value: assertCapturedInExpr(f.value, capNames, false)}]);
			case ECall(target, args):
				var nt = switch (target) {
					case TCTMethod(recv, m): TCTMethod(assertCapturedInExpr(recv, capNames, false), m);
					case TCTClosure(callee): TCTClosure(assertCapturedInExpr(callee, capNames, false));
					case _: target;
				};
				ECall(nt, [for (a in args) assertCapturedInExpr(a, capNames, false)]);
			case EBlockExpr(stmts, tail):
				EBlockExpr(assertCapturedInStmts(stmts, capNames), tail != null ? assertCapturedInExpr(tail, capNames, false) : null);
			case EExt(DENullAssert(inner)):
				EExt(DENullAssert(assertCapturedInExpr(inner, capNames, true)));
			case EExt(DEIsCheck(inner, t, neg)):
				EExt(DEIsCheck(assertCapturedInExpr(inner, capNames, true), t, neg));
			case EExt(DEConditionalAccess(recv, m)):
				EExt(DEConditionalAccess(assertCapturedInExpr(recv, capNames, true), m));
			case _:
				expr.kind;
		};
		return {kind: nextKind, ty: expr.ty, span: expr.span};
	}

	static function assertCapturedInStmts(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		capNames:Array<String>
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var active = capNames.copy();
		var out = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
		for (st in stmts) {
			if (active.length == 0) {
				out.push(st);
				continue;
			}
			out.push(switch (st) {
				case SLocal(n, ty, m, init, sp):
					var ni = init != null ? assertCapturedInExpr(init, active, false) : null;
					removeName(active, n);
					SLocal(n, ty, m, ni, sp);
				case SAssign(t, op, v, sp):
					SAssign(assertCapturedInExpr(t, active, true), op, assertCapturedInExpr(v, active, false), sp);
				case SExpr(e, sp):
					SExpr(assertCapturedInExpr(e, active, false), sp);
				case SReturn(e, sp):
					SReturn(e != null ? assertCapturedInExpr(e, active, false) : null, sp);
				case SThrow(e, sp):
					SThrow(assertCapturedInExpr(e, active, false), sp);
				case SIf(c, tb, eb, sp):
					SIf(assertCapturedInExpr(c, active, false), assertCapturedInStmts(tb, active), eb != null ? assertCapturedInStmts(eb, active) : null, sp);
				case SWhile(c, b, sp):
					SWhile(assertCapturedInExpr(c, active, false), assertCapturedInStmts(b, active), sp);
				case SDoWhile(b, c, sp):
					SDoWhile(assertCapturedInStmts(b, active), assertCapturedInExpr(c, active, false), sp);
				case SForIter(n, it, b, sp):
					var bActive = active.copy();
					removeName(bActive, n);
					SForIter(n, assertCapturedInExpr(it, active, false), assertCapturedInStmts(b, bActive), sp);
				case SForRange(n, st2, en, inc, b, sp):
					var bActive = active.copy();
					removeName(bActive, n);
					SForRange(n, assertCapturedInExpr(st2, active, false), assertCapturedInExpr(en, active, false), inc, assertCapturedInStmts(b, bActive), sp);
				case SBlock(b, sp):
					SBlock(assertCapturedInStmts(b, active), sp);
				case STryCatch(tb, cv, ct, cb, fb, sp):
					var cbActive = active.copy();
					if (cv != null) removeName(cbActive, cv);
					STryCatch(assertCapturedInStmts(tb, active), cv, ct, assertCapturedInStmts(cb, cbActive), fb != null ? assertCapturedInStmts(fb, active) : null, sp);
				case SSwitch(subj, arms, defArm, sp):
					var nArms = [for (a in arms) {
						pattern: a.pattern,
						guard: a.guard != null ? assertCapturedInExpr(a.guard, active, false) : null,
						body: assertCapturedInStmts(a.body, active)
					}];
					SSwitch(assertCapturedInExpr(subj, active, false), nArms, defArm != null ? assertCapturedInStmts(defArm, active) : null, sp);
				case SExt(DSLateVar(n, ty, init)):
					var ni = init != null ? assertCapturedInExpr(init, active, false) : null;
					removeName(active, n);
					SExt(DSLateVar(n, ty, ni));
				case SExt(DSSwitchPattern(subj, arms, defArm)):
					var nArms = [for (a in arms) {
						var binds:Array<String> = [];
						collectDartPatternBinds(a.pattern, binds);
						var aActive = active.copy();
						for (bn in binds) removeName(aActive, bn);
						{
							pattern: a.pattern,
							guard: a.guard != null ? assertCapturedInExpr(a.guard, aActive, false) : null,
							body: assertCapturedInStmts(a.body, aActive)
						};
					}];
					SExt(DSSwitchPattern(assertCapturedInExpr(subj, active, false), nArms, defArm != null ? assertCapturedInStmts(defArm, active) : null));
				case _:
					st;
			});
		}
		return out;
	}

	static function isDefinitelyNonNullExpr(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		promoted:Array<String>,
		scope:Array<LocalBinding>
	):Bool {
		return switch (expr.kind) {
			case ELit(lit):
				switch (lit) {
					case TLNull: false;
					case _: true;
				}
			case EArrayLit(_) | ERecordLit(_, _): true;
			case ECall(TCTNew(_, _), _): true;
			case ECall(_, _) | EIndex(_, _) | EField(_, _): expr.ty != null && !isNullableDartTy(expr.ty);
			case ECond(cond, thenExpr, elseExpr):
				var thenPromoted = promoted.copy();
				addNonNullGuards(cond, thenPromoted);
				var elsePromoted = promoted.copy();
				addNullGuards(cond, elsePromoted);
				isDefinitelyNonNullExpr(thenExpr, thenPromoted, scope)
					&& isDefinitelyNonNullExpr(elseExpr, elsePromoted, scope);
			case EExt(DENullAssert(_)): true;
			case EIdent(name): promoted.indexOf(name) >= 0 || isKnownNonNullLocal(name, scope);
			case _: false;
		};
	}

	static function addAssertedNonNullNames(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		out:Array<String>
	):Void {
		switch (expr.kind) {
			case EExt(DENullAssert(inner)):
				switch (inner.kind) {
					case EIdent(name): addName(out, name);
					case _:
				}
				addAssertedNonNullNames(inner, out);
			case EField(recv, _) | EUnary(_, recv) | ECast(recv, _, _):
				addAssertedNonNullNames(recv, out);
			case EIndex(recv, idx):
				addAssertedNonNullNames(recv, out);
				addAssertedNonNullNames(idx, out);
			case EBinary(TBBoolAnd | TBBoolOr, l, _):
				addAssertedNonNullNames(l, out);
			case EBinary(_, l, r):
				addAssertedNonNullNames(l, out);
				addAssertedNonNullNames(r, out);
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, _) | TCTClosure(recv):
						addAssertedNonNullNames(recv, out);
					case _:
				}
				for (arg in args) {
					addAssertedNonNullNames(arg, out);
				}
			case _:
		}
	}

	static function transformExprExt(ext:DartExprExt, scope:Array<LocalBinding>, nonNullVars:Array<String>):DartExprExt {
		return switch (ext) {
			case DENullAssert(inner):
				var outInner = transformExpr(inner, scope, nonNullVars);
				switch (outInner.kind) {
					case EExt(DENullAssert(unwrapped)):
						DENullAssert(unwrapped);
					case _:
						DENullAssert(outInner);
				}
			case DEIsCheck(inner, target, negated):
				var outInner = transformExpr(inner, scope, nonNullVars);
				switch (outInner.kind) {
					case EExt(DENullAssert(unwrapped)):
						DEIsCheck(unwrapped, target, negated);
					case _:
						DEIsCheck(outInner, target, negated);
				}
			case DEIfNull(left, right):
				DEIfNull(transformExpr(left, scope, nonNullVars), transformExpr(right, scope, nonNullVars));
			case DEConditionalAccess(recv, member):
				DEConditionalAccess(transformExpr(recv, scope, nonNullVars), member);
			case DECascade(recv, ops):
				var outRecv = transformExpr(recv, scope, nonNullVars);
				var outOps = new Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>();
				for (op in ops) {
					outOps.push(transformExpr(op, scope, nonNullVars));
				}
				DECascade(outRecv, outOps);
			case DEPrefixedRef(prefix, name):
				DEPrefixedRef(prefix, name);
			case DEConstLit(inner):
				var outInner = transformExpr(inner, scope, nonNullVars);
				switch (outInner.kind) {
					case EExt(DEConstLit(unwrapped)):
						DEConstLit(unwrapped);
					case _:
						DEConstLit(outInner);
				}
			case DEIntDiv(left, right):
				DEIntDiv(transformExpr(left, scope, nonNullVars), transformExpr(right, scope, nonNullVars));
			case DESwitchExpr(subject, arms):
				var outSubject = transformExpr(subject, scope, nonNullVars);
				var outArms = new Array<{pattern:TDartPattern, value:TExpr<DartStmtExt, DartExprExt, DartTyExt>}>();
				for (arm in arms) {
					var armSaved = scope.length;
					bindDartPattern(arm.pattern, scope);
					var outVal = transformExpr(arm.value, scope, nonNullVars);
					popScopeTo(scope, armSaved);
					outArms.push({
						pattern: arm.pattern,
						value: outVal
					});
				}
				DESwitchExpr(outSubject, outArms);
		};
	}

	static function markAssignedTarget(
		target:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		scope:Array<LocalBinding>
	):Void {
		switch (target.kind) {
			case EIdent(name):
				var i = scope.length - 1;
				while (i >= 0) {
					if (scope[i].name == name) {
						scope[i].assigned = true;
						return;
					}
					i--;
				}
			case _:
		}
	}

	static function popScopeTo(scope:Array<LocalBinding>, targetLen:Int):Void {
		while (scope.length > targetLen) {
			scope.pop();
		}
	}

	static function isPureConstScalar(expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>):Bool {
		return switch (expr.kind) {
			case ELit(lit):
				switch (lit) {
					case TLInt(_, _, _) | TLFloat(_, _) | TLBool(_) | TLString(_) | TLChar(_) | TLNull:
						true;
				}
			case EUnary(op, operand):
				switch (op) {
					case TUNeg | TUPlus | TUNot | TUBitNot:
						isPureConstScalar(operand);
				}
			case EExt(DEConstLit(inner)):
				isPureConstScalar(inner);
			case _:
				false;
		};
	}

	static function addName(list:Array<String>, name:String):Void {
		if (list.indexOf(name) < 0) {
			list.push(name);
		}
	}

	static function removeName(list:Array<String>, name:String):Void {
		var i = list.length - 1;
		while (i >= 0) {
			if (list[i] == name) {
				list.splice(i, 1);
			}
			i--;
		}
	}

	static function nullableExprKey(expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>):Null<String> {
		return switch (expr.kind) {
			case EIdent(name):
				name;
			case EField(recv, field):
				var rk = nullableExprKey(recv);
				rk != null ? rk + "." + field : null;
			case EExt(DEConditionalAccess(recv, member)):
				var rk = nullableExprKey(recv);
				rk != null ? rk + "." + member : null;
			case EExt(DENullAssert(inner)):
				nullableExprKey(inner);
			case EIndex(recv, idx):
				var rk = nullableExprKey(recv);
				var ik = switch (idx.kind) {
					case ELit(TLInt(n, _)): n;
					case _: null;
				};
				(rk != null && ik != null) ? rk + "[" + ik + "]" : null;
			case _:
				null;
		};
	}

	static function addNonNullGuards(
		cond:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		out:Array<String>
	):Void {
		switch (cond.kind) {
			case EBinary(TBBoolAnd, l, r):
				addNonNullGuards(l, out);
				addNonNullGuards(r, out);
			case EBinary(TBBoolOr, l, r):
				var lGuards = new Array<String>();
				var rGuards = new Array<String>();
				addNonNullGuards(l, lGuards);
				addNonNullGuards(r, rGuards);
				for (g in lGuards) {
					if (rGuards.indexOf(g) >= 0) addName(out, g);
				}
			case EBinary(TBNotEq, l, r):
				switch [l.kind, r.kind] {
					case [EIdent(name), ELit(TLNull)] | [ELit(TLNull), EIdent(name)]:
						addName(out, name);
					case [EExt(DEConditionalAccess(recv, "index" | "boringIndex")), ELit(TLNull)]
						| [ELit(TLNull), EExt(DEConditionalAccess(recv, "index" | "boringIndex"))]:
						var rk = nullableExprKey(recv);
						if (rk != null) addName(out, rk);
					case [_, ELit(TLNull)]:
						var lk = nullableExprKey(l);
						if (lk != null) addName(out, lk);
					case [ELit(TLNull), _]:
						var rk = nullableExprKey(r);
						if (rk != null) addName(out, rk);
					case _:
				}
			case EBinary(TBEq, l, r):
				switch [l.kind, r.kind] {
					case [EExt(DEConditionalAccess(recv, "index" | "boringIndex")), ELit(TLInt(_))]
						| [ELit(TLInt(_)), EExt(DEConditionalAccess(recv, "index" | "boringIndex"))]:
						var rk = nullableExprKey(recv);
						if (rk != null) addName(out, rk);
					case _:
				}
			case _:
		}
	}

	static function addNullGuards(
		cond:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		out:Array<String>
	):Void {
		switch (cond.kind) {
			case EBinary(TBBoolOr, l, r):
				addNullGuards(l, out);
				addNullGuards(r, out);
			case EBinary(TBEq, l, r):
				switch [l.kind, r.kind] {
					case [EIdent(name), ELit(TLNull)] | [ELit(TLNull), EIdent(name)]:
						addName(out, name);
					case [_, ELit(TLNull)]:
						var lk = nullableExprKey(l);
						if (lk != null) addName(out, lk);
					case [ELit(TLNull), _]:
						var rk = nullableExprKey(r);
						if (rk != null) addName(out, rk);
					case _:
				}
			case _:
		}
	}

	static function blockAlwaysExits(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>
	):Bool {
		if (stmts.length == 0) {
			return false;
		}
		var last = stmts[stmts.length - 1];
		return switch (last) {
			case SReturn(_, _) | SThrow(_, _) | SBreak(_) | SContinue(_): true;
			case SBlock(inner, _): blockAlwaysExits(inner);
			case _: false;
		};
	}

	static function fileReferencesIdent(
		decls:Array<TDecl<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>>,
		targetName:String
	):Bool {
		for (decl in decls) {
			switch (decl) {
				case DClass(s):
					if (s.ctor != null && s.ctor.body != null && stmtsRefIdent(s.ctor.body, targetName)) return true;
					for (f in s.fields) if (f.init != null && exprRefIdent(f.init, targetName)) return true;
					for (m in s.methods) if (m.body != null && stmtsRefIdent(m.body, targetName)) return true;
					for (sf in s.statics) if (sf.init != null && exprRefIdent(sf.init, targetName)) return true;
					for (sm in s.staticMethods) {
						if (sm.name == targetName && s.isFinal && StringTools.endsWith(s.name, "_Impl_")) continue;
						if (sm.body != null && stmtsRefIdent(sm.body, targetName)) return true;
					}
				case DInterface(iface):
					for (m in iface.methods) if (m.body != null && stmtsRefIdent(m.body, targetName)) return true;
				case DFunc(fn):
					if (fn.body != null && stmtsRefIdent(fn.body, targetName)) return true;
				case DConst(f):
					if (f.init != null && exprRefIdent(f.init, targetName)) return true;
				case DTestSuite(_, helpers, staticHelpers, cases, _):
					for (h in helpers) if (h.body != null && stmtsRefIdent(h.body, targetName)) return true;
					for (sh in staticHelpers) if (sh.body != null && stmtsRefIdent(sh.body, targetName)) return true;
					for (tc in cases) if (stmtsRefIdent(tc.body, targetName)) return true;
				case DExt(DDSealedClass(_, _, variants)):
					for (v in variants) {
						if (v.ctor != null && v.ctor.body != null && stmtsRefIdent(v.ctor.body, targetName)) return true;
						for (m in v.methods) if (m.body != null && stmtsRefIdent(m.body, targetName)) return true;
						for (sm in v.staticMethods) if (sm.body != null && stmtsRefIdent(sm.body, targetName)) return true;
					}
				case DExt(DDExtensionDecl(_, _, methods)) | DExt(DDMixinDecl(_, methods)) | DExt(DDExtensionType(_, _, _, _, methods)):
					for (m in methods) if (m.body != null && stmtsRefIdent(m.body, targetName)) return true;
				case DEnum(_) | DTypeAlias(_, _, _, _, _):
			}
		}
		return false;
	}

	static function stmtsRefIdent(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		targetName:String
	):Bool {
		for (stmt in stmts) {
			switch (stmt) {
				case SLocal(_, _, _, init, _):
					if (init != null && exprRefIdent(init, targetName)) return true;
				case SAssign(t, _, v, _):
					if (exprRefIdent(t, targetName) || exprRefIdent(v, targetName)) return true;
				case SExpr(e, _):
					if (exprRefIdent(e, targetName)) return true;
				case SIf(c, tb, eb, _):
					if (exprRefIdent(c, targetName) || stmtsRefIdent(tb, targetName) || (eb != null && stmtsRefIdent(eb, targetName))) return true;
				case SWhile(c, b, _) | SDoWhile(b, c, _):
					if (exprRefIdent(c, targetName) || stmtsRefIdent(b, targetName)) return true;
				case SForIter(_, it, b, _):
					if (exprRefIdent(it, targetName) || stmtsRefIdent(b, targetName)) return true;
				case SForRange(_, s, e, _, b, _):
					if (exprRefIdent(s, targetName) || exprRefIdent(e, targetName) || stmtsRefIdent(b, targetName)) return true;
				case SSwitch(subj, arms, def, _):
					if (exprRefIdent(subj, targetName)) return true;
					for (arm in arms) {
						if ((arm.guard != null && exprRefIdent(arm.guard, targetName)) || stmtsRefIdent(arm.body, targetName)) return true;
					}
					if (def != null && stmtsRefIdent(def, targetName)) return true;
				case STryCatch(tb, _, _, cb, fb, _):
					if (stmtsRefIdent(tb, targetName) || stmtsRefIdent(cb, targetName) || (fb != null && stmtsRefIdent(fb, targetName))) return true;
				case SReturn(v, _):
					if (v != null && exprRefIdent(v, targetName)) return true;
				case SThrow(v, _):
					if (exprRefIdent(v, targetName)) return true;
				case SBlock(inner, _):
					if (stmtsRefIdent(inner, targetName)) return true;
				case SExt(DSLateVar(_, _, init)):
					if (init != null && exprRefIdent(init, targetName)) return true;
				case SExt(DSSwitchPattern(subj, arms, def)):
					if (exprRefIdent(subj, targetName)) return true;
					for (arm in arms) {
						if ((arm.guard != null && exprRefIdent(arm.guard, targetName)) || stmtsRefIdent(arm.body, targetName)) return true;
					}
					if (def != null && stmtsRefIdent(def, targetName)) return true;
				case SBreak(_) | SContinue(_) | SComment(_):
			}
		}
		return false;
	}

	static function exprRefIdent(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		targetName:String
	):Bool {
		return switch (expr.kind) {
			case ELit(_): false;
			case EIdent(n): n == targetName;
			case EQualifiedIdent(_, n): n == targetName;
			case EField(r, n): n == targetName || exprRefIdent(r, targetName);
			case EIndex(r, i): exprRefIdent(r, targetName) || exprRefIdent(i, targetName);
			case ECall(target, args):
				var tHit = switch (target) {
					case TCTFreeFunc(n, _): n == targetName;
					case TCTMethod(r, n): n == targetName || exprRefIdent(r, targetName);
					case TCTStaticMethod(_, n): n == targetName;
					case TCTClosure(c): exprRefIdent(c, targetName);
					case TCTNew(_, _): false;
				};
				if (tHit) return true;
				for (a in args) if (exprRefIdent(a, targetName)) return true;
				false;
			case EUnary(_, op): exprRefIdent(op, targetName);
			case EBinary(_, l, r): exprRefIdent(l, targetName) || exprRefIdent(r, targetName);
			case EArrayLit(elems) | ETupleLit(elems):
				for (e in elems) if (exprRefIdent(e, targetName)) return true;
				false;
			case ERecordLit(_, fields):
				for (f in fields) if (exprRefIdent(f.value, targetName)) return true;
				false;
			case ECond(c, t, e): exprRefIdent(c, targetName) || exprRefIdent(t, targetName) || exprRefIdent(e, targetName);
			case ECast(inner, _, _): exprRefIdent(inner, targetName);
			case ELambda(_, _, TLBExpr(b)): exprRefIdent(b, targetName);
			case ELambda(_, _, TLBBlock(b)): stmtsRefIdent(b, targetName);
			case EBlockExpr(stmts, tail): stmtsRefIdent(stmts, targetName) || (tail != null && exprRefIdent(tail, targetName));
			case EExt(ext):
				switch (ext) {
					case DENullAssert(i) | DEIsCheck(i, _, _) | DEConstLit(i): exprRefIdent(i, targetName);
					case DEIfNull(l, r) | DEIntDiv(l, r): exprRefIdent(l, targetName) || exprRefIdent(r, targetName);
					case DEConditionalAccess(r, m): m == targetName || exprRefIdent(r, targetName);
					case DECascade(r, ops):
						if (exprRefIdent(r, targetName)) return true;
						for (op in ops) if (exprRefIdent(op, targetName)) return true;
						false;
					case DEPrefixedRef(_, n): n == targetName;
					case DESwitchExpr(subj, arms):
						if (exprRefIdent(subj, targetName)) return true;
						for (arm in arms) if (exprRefIdent(arm.value, targetName)) return true;
						false;
				}
		};
	}

	static function isCoalesceOfParam(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		paramName:String
	):Bool {
		return switch (expr.kind) {
			case ECond(cond, _, elseExpr):
				var condMatches = switch (cond.kind) {
					case EBinary(TBEq, l, r):
						switch [l.kind, r.kind] {
							case [EIdent(n), ELit(TLNull)] | [ELit(TLNull), EIdent(n)]: n == paramName;
							case _: false;
						}
					case _: false;
				};
				var elseMatches = switch (elseExpr.kind) {
					case EIdent(n): n == paramName;
					case EExt(DENullAssert(inner)):
						switch (inner.kind) {
							case EIdent(n): n == paramName;
							case _: false;
						}
					case _: false;
				};
				condMatches && elseMatches;
			case _: false;
		};
	}

	static function propagateCoalescedNullableParams(
		params:Array<TParam<DartTyExt>>,
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var nullableParams = new Array<String>();
		for (p in params) {
			if (isNullableDartTy(p.ty)) nullableParams.push(p.name);
		}
		if (nullableParams.length == 0) return stmts;
		var propagated = new Array<String>();
		var out = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
		var i = 0;
		while (i < stmts.length) {
			var s = stmts[i];
			out.push(s);
			if (i + 1 < stmts.length) {
				var rest = stmts.slice(i + 1);
				switch (s) {
					case SLocal(localName, _, _, init, span) if (init != null):
						for (pname in nullableParams) {
							if (propagated.indexOf(pname) < 0 && isCoalesceOfParam(init, pname) && stmtsRefIdent(rest, pname)) {
								var pExpr = CoreAst.mkExpr(EIdent(pname), init.ty, span);
								var lExpr = CoreAst.mkExpr(EIdent(localName), init.ty, span);
								out.push(SAssign(pExpr, null, lExpr, span));
								propagated.push(pname);
								break;
							}
						}
					case SAssign(target, null, value, span):
						var isThisField = switch (target.kind) {
							case EField(recv, _):
								switch (recv.kind) {
									case EIdent("this"): true;
									case _: false;
								}
							case _: false;
						};
						if (isThisField) {
							for (pname in nullableParams) {
								if (propagated.indexOf(pname) < 0 && isCoalesceOfParam(value, pname) && stmtsRefIdent(rest, pname)) {
									var pExpr = CoreAst.mkExpr(EIdent(pname), value.ty, span);
									out.push(SAssign(pExpr, null, target, span));
									propagated.push(pname);
									break;
								}
							}
						}
					case _:
				}
			}
			i++;
		}
		return out;
	}

	static function collectAssignedLocalsInStmts(stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>, out:Array<String>):Void {
		for (s in stmts) {
			switch (s) {
				case SLocal(_, _, _, init, _):
					if (init != null) collectAssignedLocalsInExpr(init, out);
				case SAssign(target, _, value, _):
					switch (target.kind) {
						case EIdent(name):
							addName(out, name);
						case _:
							var tk = nullableExprKey(target);
							if (tk != null) addName(out, tk);
							collectAssignedLocalsInExpr(target, out);
					}
					collectAssignedLocalsInExpr(value, out);
				case SExpr(expr, _):
					collectAssignedLocalsInExpr(expr, out);
				case SIf(cond, thenBranch, elseBranch, _):
					collectAssignedLocalsInExpr(cond, out);
					collectAssignedLocalsInStmts(thenBranch, out);
					if (elseBranch != null) collectAssignedLocalsInStmts(elseBranch, out);
				case SWhile(cond, body, _):
					collectAssignedLocalsInExpr(cond, out);
					collectAssignedLocalsInStmts(body, out);
				case SDoWhile(body, cond, _):
					collectAssignedLocalsInStmts(body, out);
					collectAssignedLocalsInExpr(cond, out);
				case SForIter(_, iter, body, _):
					collectAssignedLocalsInExpr(iter, out);
					collectAssignedLocalsInStmts(body, out);
				case SForRange(_, start, end, _, body, _):
					collectAssignedLocalsInExpr(start, out);
					collectAssignedLocalsInExpr(end, out);
					collectAssignedLocalsInStmts(body, out);
				case SSwitch(subject, arms, defaultArm, _):
					collectAssignedLocalsInExpr(subject, out);
					for (arm in arms) {
						if (arm.guard != null) collectAssignedLocalsInExpr(arm.guard, out);
						collectAssignedLocalsInStmts(arm.body, out);
					}
					if (defaultArm != null) collectAssignedLocalsInStmts(defaultArm, out);
				case STryCatch(tryBody, _, _, catchBody, finallyBody, _):
					collectAssignedLocalsInStmts(tryBody, out);
					collectAssignedLocalsInStmts(catchBody, out);
					if (finallyBody != null) collectAssignedLocalsInStmts(finallyBody, out);
				case SReturn(value, _):
					if (value != null) collectAssignedLocalsInExpr(value, out);
				case SThrow(value, _):
					collectAssignedLocalsInExpr(value, out);
				case SBlock(inner, _):
					collectAssignedLocalsInStmts(inner, out);
				case SExt(ext):
					switch (ext) {
						case DSLateVar(_, _, init):
							if (init != null) collectAssignedLocalsInExpr(init, out);
						case DSSwitchPattern(subject, arms, defaultBody):
							collectAssignedLocalsInExpr(subject, out);
							for (arm in arms) {
								if (arm.guard != null) collectAssignedLocalsInExpr(arm.guard, out);
								collectAssignedLocalsInStmts(arm.body, out);
							}
							if (defaultBody != null) collectAssignedLocalsInStmts(defaultBody, out);
					}
				case SBreak(_) | SContinue(_) | SComment(_):
			}
		}
	}

	static function collectAssignedLocalsInExpr(expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>, out:Array<String>):Void {
		switch (expr.kind) {
			case EField(recv, _):
				collectAssignedLocalsInExpr(recv, out);
			case EIndex(recv, index):
				collectAssignedLocalsInExpr(recv, out);
				collectAssignedLocalsInExpr(index, out);
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, _): collectAssignedLocalsInExpr(recv, out);
					case TCTClosure(callee): collectAssignedLocalsInExpr(callee, out);
					case _:
				}
				for (arg in args) collectAssignedLocalsInExpr(arg, out);
			case EUnary(_, operand):
				collectAssignedLocalsInExpr(operand, out);
			case EBinary(_, left, right):
				collectAssignedLocalsInExpr(left, out);
				collectAssignedLocalsInExpr(right, out);
			case EArrayLit(elems) | ETupleLit(elems):
				for (e in elems) collectAssignedLocalsInExpr(e, out);
			case ERecordLit(_, fields):
				for (f in fields) collectAssignedLocalsInExpr(f.value, out);
			case ECond(cond, thenExpr, elseExpr):
				collectAssignedLocalsInExpr(cond, out);
				collectAssignedLocalsInExpr(thenExpr, out);
				collectAssignedLocalsInExpr(elseExpr, out);
			case ECast(inner, _, _):
				collectAssignedLocalsInExpr(inner, out);
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(bodyExpr): collectAssignedLocalsInExpr(bodyExpr, out);
					case TLBBlock(stmts): collectAssignedLocalsInStmts(stmts, out);
				}
			case EBlockExpr(stmts, tail):
				collectAssignedLocalsInStmts(stmts, out);
				if (tail != null) collectAssignedLocalsInExpr(tail, out);
			case EExt(ext):
				switch (ext) {
					case DENullAssert(inner) | DEIsCheck(inner, _, _) | DEConstLit(inner):
						collectAssignedLocalsInExpr(inner, out);
					case DEIfNull(left, right) | DEIntDiv(left, right):
						collectAssignedLocalsInExpr(left, out);
						collectAssignedLocalsInExpr(right, out);
					case DEConditionalAccess(recv, _):
						collectAssignedLocalsInExpr(recv, out);
					case DECascade(recv, ops):
						collectAssignedLocalsInExpr(recv, out);
						for (op in ops) collectAssignedLocalsInExpr(op, out);
					case DESwitchExpr(subject, arms):
						collectAssignedLocalsInExpr(subject, out);
						for (a in arms) collectAssignedLocalsInExpr(a.value, out);
					case DEPrefixedRef(_, _):
				}
			case _:
		}
	}
}
