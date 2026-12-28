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
	static var structFieldTypes:Array<{name:String, fields:Array<String>, types:Array<TType<DartTyExt>>}> = [];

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
							structFieldTypes.push({name: c.name, fields: fnames, types: ftypes});
						}
					case _:
				}
			}
		}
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
			ty: field.ty,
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
		var outBody:Null<Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>> = null;
		if (fn.body != null) {
			var scope = new Array<LocalBinding>();
			for (param in fn.params) {
				scope.push({name: param.name, assigned: false});
			}
			outBody = transformBlock(propagateCoalescedNullableParams(fn.params, fn.body), scope);
		}
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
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
					if (outInit != null && nameInScope(name, scope) && exprUsesIdent(outInit, name)) {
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
					if (outInit != null) {
						addAssertedNonNullNames(outInit, promoted);
					}
					removeName(promoted, effName);
					binding = {name: effName, assigned: false, nullable: ty != null && isNullableDartTy(ty)};
					scope.push(binding);
					SLocal(effName, ty, mutability, outInit, span);
				case SAssign(target, op, value, span):
					var outTarget = transformExpr(target, scope, promoted);
					var outValue = transformExpr(value, scope, promoted);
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
					var outExpr = transformExpr(expr, scope, promoted);
					addAssertedNonNullNames(outExpr, promoted);
					SExpr(outExpr, span);
				case SIf(cond, thenBranch, elseBranch, span):
					var outCond = transformExpr(cond, scope, promoted);
					var thenPromoted = promoted.copy();
					addAssertedNonNullNames(outCond, thenPromoted);
					addNonNullGuards(outCond, thenPromoted);
					var outThen = transformBlock(thenBranch, scope, thenPromoted, true);
					var elsePromoted = promoted.copy();
					addAssertedNonNullNames(outCond, elsePromoted);
					addNullGuards(outCond, elsePromoted);
					var outElse = elseBranch != null ? transformBlock(elseBranch, scope, elsePromoted) : null;
					if (outElse == null && blockAlwaysExits(outThen)) {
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
					var outCond = transformExpr(cond, scope, promoted);
					var bodyPromoted = promoted.copy();
					addNonNullGuards(outCond, bodyPromoted);
					addAssertedNonNullNames(outCond, bodyPromoted);
					var outBody = transformBlock(body, scope, bodyPromoted);
					SWhile(outCond, outBody, span);
				case SDoWhile(body, cond, span):
					var outBody = transformBlock(body, scope, new Array<String>());
					var outCond = transformExpr(cond, scope, new Array<String>());
					SDoWhile(outBody, outCond, span);
				case SForIter(itemName, iter, body, span):
					var outIter = transformExpr(iter, scope, promoted);
					var loopSaved = scope.length;
					scope.push({name: itemName, assigned: false});
					var outBody = transformBlock(body, scope, promoted);
					popScopeTo(scope, loopSaved);
					SForIter(itemName, outIter, outBody, span);
				case SForRange(itemName, start, end, inclusive, body, span):
					var outStart = transformExpr(start, scope, promoted);
					var outEnd = transformExpr(end, scope, promoted);
					var loopSaved = scope.length;
					scope.push({name: itemName, assigned: false});
					var outBody = transformBlock(body, scope, promoted);
					popScopeTo(scope, loopSaved);
					SForRange(itemName, outStart, outEnd, inclusive, outBody, span);
				case SSwitch(subject, arms, defaultArm, span):
					var outSubject = transformExpr(subject, scope, promoted);
					var outArms = new Array<TSwitchArm<DartStmtExt, DartExprExt, DartTyExt>>();
					for (arm in arms) {
						var armSaved = scope.length;
						var outPat = transformCorePattern(arm.pattern, scope);
						var outGuard = arm.guard != null ? transformExpr(arm.guard, scope, promoted) : null;
						var outArmBody = transformBlock(arm.body, scope, promoted);
						popScopeTo(scope, armSaved);
						outArms.push({
							pattern: outPat,
							guard: outGuard,
							body: outArmBody
						});
					}
					var outDefault = defaultArm != null ? transformBlock(defaultArm, scope, promoted) : null;
					SSwitch(outSubject, outArms, outDefault, span);
				case STryCatch(tryBody, errName, catchType, catchBody, finallyBody, span):
					var outTry = transformBlock(tryBody, scope, promoted);
					var catchSaved = scope.length;
					scope.push({name: errName, assigned: false});
					var outCatch = transformBlock(catchBody, scope, new Array<String>());
					popScopeTo(scope, catchSaved);
					var outFinally = finallyBody != null ? transformBlock(finallyBody, scope, new Array<String>()) : null;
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
				var outArms = new Array<{pattern:TDartPattern, guard:Null<TExpr<DartStmtExt, DartExprExt, DartTyExt>>, body:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>}>();
				for (arm in arms) {
					var armSaved = scope.length;
					bindDartPattern(arm.pattern, scope);
					var outGuard = arm.guard != null ? transformExpr(arm.guard, scope, nonNullVars) : null;
					var outBody = transformBlock(arm.body, scope, nonNullVars);
					popScopeTo(scope, armSaved);
					outArms.push({
						pattern: arm.pattern,
						guard: outGuard,
						body: outBody
					});
				}
				var outDefault = defaultBody != null ? transformBlock(defaultBody, scope, nonNullVars) : null;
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
		?nonNullVars:Null<Array<String>>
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
				EField(transformExpr(recv, scope, promoted), name);
			case EIndex(recv, index):
				EIndex(transformExpr(recv, scope, promoted), transformExpr(index, scope, promoted));
			case EBlockExpr(stmts, tail) if (stmts.length == 1 && tail != null):
				switch ([stmts[0], tail.kind]) {
					case [SLocal(lName, _, _, init, _), EIdent(rName)] if (lName == "this_" && rName == "this_" && init != null):
						var outInit = transformExpr(init, scope, promoted);
						switch (outInit.kind) {
							case EField(_, "value"): outInit.kind;
							case _: EField(outInit, "value");
						}
					case _:
						var saved = scope.length;
						var outStmts = transformBlock(stmts, scope, promoted);
						var outTail = transformExpr(tail, scope, promoted);
						scope.resize(saved);
						EBlockExpr(outStmts, outTail);
				}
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
					case TCTStaticMethod("runtime", "BoringOk") if (outArgs.length == 1):
						switch [expr.ty, outArgs[0].kind] {
							case [TTyNamed(_, local, targs), ERecordLit(rn, rfields)]
								if ((local == "BoringResult" || local == "Result") && targs.length == 2 && rn != null && StringTools.startsWith(rn, "AnonStruct_")):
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
				var outLeft = transformExpr(left, scope, promoted);
				var rightPromoted = promoted.copy();
				addAssertedNonNullNames(outLeft, rightPromoted);
				EBinary(op, outLeft, transformExpr(right, scope, rightPromoted));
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
				var outFields = new Array<{name:String, value:TExpr<DartStmtExt, DartExprExt, DartTyExt>}>();
				for (field in fields) {
					var val = transformExpr(field.value, scope, promoted);
					if (typeName != null) {
						var declaredTy = lookupStructFieldType(typeName, field.name);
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
				ERecordLit(typeName, outFields);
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
					ECond(outCond, transformExpr(thenExpr, scope, thenPromoted), transformExpr(elseExpr, scope, elsePromoted));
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
				var saved = scope.length;
				var outStmts = transformBlock(stmts, scope, promoted);
				var outTail = tail != null ? transformExpr(tail, scope, promoted) : null;
				popScopeTo(scope, saved);
				EBlockExpr(outStmts, outTail);
			case EExt(ext):
				switch (ext) {
					case DENullAssert(inner):
						var outInner = transformExpr(inner, scope, promoted);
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
						var outRecv = transformExpr(recv, scope, promoted);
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
		return {
			kind: nextKind,
			ty: expr.ty,
			span: expr.span
		};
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
			case ECall(target, args):
				var hit = switch (target) {
					case TCTMethod(recv, _): exprUsesIdent(recv, name);
					case TCTClosure(callee): exprUsesIdent(callee, name);
					case _: false;
				};
				if (!hit) { for (a in args) if (exprUsesIdent(a, name)) { hit = true; break; } }
				hit;
			case EExt(DENullAssert(inner)): exprUsesIdent(inner, name);
			case _: false;
		};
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
			case ECall(target, args):
				var nt = switch (target) {
					case TCTMethod(recv, m): TCTMethod(renameIdentInExpr(recv, oldName, newName), m);
					case TCTClosure(callee): TCTClosure(renameIdentInExpr(callee, oldName, newName));
					case _: target;
				};
				ECall(nt, [for (a in args) renameIdentInExpr(a, oldName, newName)]);
			case EExt(DENullAssert(inner)): EExt(DENullAssert(renameIdentInExpr(inner, oldName, newName)));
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
			case SAssign(t, op, v, sp):
				{stmt: SAssign(renameIdentInExpr(t, oldName, newName), op, renameIdentInExpr(v, oldName, newName), sp), shadowed: false};
			case SExpr(e, sp):
				{stmt: SExpr(renameIdentInExpr(e, oldName, newName), sp), shadowed: false};
			case SIf(c, tb, eb, sp):
				{stmt: SIf(renameIdentInExpr(c, oldName, newName), renameIdentInStmts(tb, oldName, newName), eb != null ? renameIdentInStmts(eb, oldName, newName) : null, sp), shadowed: false};
			case SBlock(b, sp):
				{stmt: SBlock(renameIdentInStmts(b, oldName, newName), sp), shadowed: false};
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

	static function addNonNullGuards(
		cond:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		out:Array<String>
	):Void {
		switch (cond.kind) {
			case EBinary(TBBoolAnd, l, r):
				addNonNullGuards(l, out);
				addNonNullGuards(r, out);
			case EBinary(TBNotEq, l, r):
				switch [l.kind, r.kind] {
					case [EIdent(name), ELit(TLNull)] | [ELit(TLNull), EIdent(name)]:
						addName(out, name);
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
					case DEIfNull(l, r): exprRefIdent(l, targetName) || exprRefIdent(r, targetName);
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
}
