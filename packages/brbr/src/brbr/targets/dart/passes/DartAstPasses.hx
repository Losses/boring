package brbr.targets.dart.passes;

import brbr.tast.CoreAst;
import brbr.targets.dart.ast.DartExt;

private typedef LocalBinding = {
	name:String,
	assigned:Bool
}

/**
 * Dart-specific Target AST optimization passes:
 * 1. Lexically scoped `final` inference for never-reassigned initialized `SLocal` bindings.
 * 2. Redundant `DENullAssert` deduplication (`x!!` -> `x!`) and redundant `DEConstLit` unwrap.
 * 3. Top-level `DConst` scalar literal promotion (`TMLet`/`TMFinal` -> `TMConst`).
 */
class DartAstPasses {
	public static function run(
		prog:TProgram<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>
	):TProgram<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt> {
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
			outStatics.push(transformField(s, false));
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
			outBody = transformBlock(fn.body, scope);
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
		scope:Array<LocalBinding>
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var savedLen = scope.length;
		var transformed = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
		var localBindings = new Array<Null<LocalBinding>>();
		for (stmt in stmts) {
			var binding:Null<LocalBinding> = null;
			var nextStmt = switch (stmt) {
				case SLocal(name, ty, mutability, init, span):
					var outInit = init != null ? transformExpr(init, scope) : null;
					binding = {name: name, assigned: false};
					scope.push(binding);
					SLocal(name, ty, mutability, outInit, span);
				case SAssign(target, op, value, span):
					var outTarget = transformExpr(target, scope);
					var outValue = transformExpr(value, scope);
					markAssignedTarget(outTarget, scope);
					SAssign(outTarget, op, outValue, span);
				case SExpr(expr, span):
					SExpr(transformExpr(expr, scope), span);
				case SIf(cond, thenBranch, elseBranch, span):
					var outCond = transformExpr(cond, scope);
					var outThen = transformBlock(thenBranch, scope);
					var outElse = elseBranch != null ? transformBlock(elseBranch, scope) : null;
					SIf(outCond, outThen, outElse, span);
				case SWhile(cond, body, span):
					var outCond = transformExpr(cond, scope);
					var outBody = transformBlock(body, scope);
					SWhile(outCond, outBody, span);
				case SDoWhile(body, cond, span):
					var outBody = transformBlock(body, scope);
					var outCond = transformExpr(cond, scope);
					SDoWhile(outBody, outCond, span);
				case SForIter(itemName, iter, body, span):
					var outIter = transformExpr(iter, scope);
					var loopSaved = scope.length;
					scope.push({name: itemName, assigned: false});
					var outBody = transformBlock(body, scope);
					popScopeTo(scope, loopSaved);
					SForIter(itemName, outIter, outBody, span);
				case SForRange(itemName, start, end, inclusive, body, span):
					var outStart = transformExpr(start, scope);
					var outEnd = transformExpr(end, scope);
					var loopSaved = scope.length;
					scope.push({name: itemName, assigned: false});
					var outBody = transformBlock(body, scope);
					popScopeTo(scope, loopSaved);
					SForRange(itemName, outStart, outEnd, inclusive, outBody, span);
				case SSwitch(subject, arms, defaultArm, span):
					var outSubject = transformExpr(subject, scope);
					var outArms = new Array<TSwitchArm<DartStmtExt, DartExprExt, DartTyExt>>();
					for (arm in arms) {
						var armSaved = scope.length;
						var outPat = transformCorePattern(arm.pattern, scope);
						var outGuard = arm.guard != null ? transformExpr(arm.guard, scope) : null;
						var outArmBody = transformBlock(arm.body, scope);
						popScopeTo(scope, armSaved);
						outArms.push({
							pattern: outPat,
							guard: outGuard,
							body: outArmBody
						});
					}
					var outDefault = defaultArm != null ? transformBlock(defaultArm, scope) : null;
					SSwitch(outSubject, outArms, outDefault, span);
				case STryCatch(tryBody, errName, catchType, catchBody, finallyBody, span):
					var outTry = transformBlock(tryBody, scope);
					var catchSaved = scope.length;
					scope.push({name: errName, assigned: false});
					var outCatch = transformBlock(catchBody, scope);
					popScopeTo(scope, catchSaved);
					var outFinally = finallyBody != null ? transformBlock(finallyBody, scope) : null;
					STryCatch(outTry, errName, catchType, outCatch, outFinally, span);
				case SReturn(value, span):
					var outVal = value != null ? transformExpr(value, scope) : null;
					SReturn(outVal, span);
				case SThrow(value, span):
					SThrow(transformExpr(value, scope), span);
				case SBreak(span):
					SBreak(span);
				case SContinue(span):
					SContinue(span);
				case SBlock(innerStmts, span):
					SBlock(transformBlock(innerStmts, scope), span);
				case SComment(text):
					SComment(text);
				case SExt(ext):
					SExt(transformStmtExt(ext, scope));
			};
			transformed.push(nextStmt);
			localBindings.push(binding);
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

	static function transformStmtExt(ext:DartStmtExt, scope:Array<LocalBinding>):DartStmtExt {
		return switch (ext) {
			case DSLateVar(name, ty, init):
				var outInit = init != null ? transformExpr(init, scope) : null;
				scope.push({name: name, assigned: false});
				DSLateVar(name, ty, outInit);
			case DSSwitchPattern(subject, arms, defaultBody):
				var outSubject = transformExpr(subject, scope);
				var outArms = new Array<{pattern:TDartPattern, guard:Null<TExpr<DartStmtExt, DartExprExt, DartTyExt>>, body:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>}>();
				for (arm in arms) {
					var armSaved = scope.length;
					bindDartPattern(arm.pattern, scope);
					var outGuard = arm.guard != null ? transformExpr(arm.guard, scope) : null;
					var outBody = transformBlock(arm.body, scope);
					popScopeTo(scope, armSaved);
					outArms.push({
						pattern: arm.pattern,
						guard: outGuard,
						body: outBody
					});
				}
				var outDefault = defaultBody != null ? transformBlock(defaultBody, scope) : null;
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
		scope:Array<LocalBinding>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var nextKind = switch (expr.kind) {
			case ELit(lit):
				ELit(lit);
			case EIdent(name):
				EIdent(name);
			case EQualifiedIdent(qualifier, name):
				EQualifiedIdent(qualifier, name);
			case EField(recv, name):
				EField(transformExpr(recv, scope), name);
			case EIndex(recv, index):
				EIndex(transformExpr(recv, scope), transformExpr(index, scope));
			case ECall(target, args):
				var outTarget = switch (target) {
					case TCTFreeFunc(name, moduleName):
						TCTFreeFunc(name, moduleName);
					case TCTMethod(recv, name):
						TCTMethod(transformExpr(recv, scope), name);
					case TCTStaticMethod(typeName, name):
						TCTStaticMethod(typeName, name);
					case TCTClosure(callee):
						TCTClosure(transformExpr(callee, scope));
					case TCTNew(typeName, typeArgs):
						TCTNew(typeName, typeArgs);
				};
				var outArgs = new Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>();
				for (arg in args) {
					outArgs.push(transformExpr(arg, scope));
				}
				ECall(outTarget, outArgs);
			case EUnary(op, operand):
				EUnary(op, transformExpr(operand, scope));
			case EBinary(op, left, right):
				EBinary(op, transformExpr(left, scope), transformExpr(right, scope));
			case EArrayLit(elems):
				var outElems = new Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>();
				for (elem in elems) {
					outElems.push(transformExpr(elem, scope));
				}
				EArrayLit(outElems);
			case ETupleLit(elems):
				var outElems = new Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>();
				for (elem in elems) {
					outElems.push(transformExpr(elem, scope));
				}
				ETupleLit(outElems);
			case ERecordLit(typeName, fields):
				var outFields = new Array<{name:String, value:TExpr<DartStmtExt, DartExprExt, DartTyExt>}>();
				for (field in fields) {
					outFields.push({
						name: field.name,
						value: transformExpr(field.value, scope)
					});
				}
				ERecordLit(typeName, outFields);
			case ECond(cond, thenExpr, elseExpr):
				ECond(transformExpr(cond, scope), transformExpr(thenExpr, scope), transformExpr(elseExpr, scope));
			case ECast(inner, targetType, castKind):
				ECast(transformExpr(inner, scope), targetType, castKind);
			case ELambda(params, retType, body):
				var saved = scope.length;
				for (param in params) {
					scope.push({name: param.name, assigned: false});
				}
				var outBody = switch (body) {
					case TLBExpr(bodyExpr):
						TLBExpr(transformExpr(bodyExpr, scope));
					case TLBBlock(stmts):
						TLBBlock(transformBlock(stmts, scope));
				};
				popScopeTo(scope, saved);
				ELambda(params, retType, outBody);
			case EBlockExpr(stmts, tail):
				var saved = scope.length;
				var outStmts = transformBlock(stmts, scope);
				var outTail = tail != null ? transformExpr(tail, scope) : null;
				popScopeTo(scope, saved);
				EBlockExpr(outStmts, outTail);
			case EExt(ext):
				EExt(transformExprExt(ext, scope));
		};
		return {
			kind: nextKind,
			ty: expr.ty,
			span: expr.span
		};
	}

	static function transformExprExt(ext:DartExprExt, scope:Array<LocalBinding>):DartExprExt {
		return switch (ext) {
			case DENullAssert(inner):
				var outInner = transformExpr(inner, scope);
				switch (outInner.kind) {
					case EExt(DENullAssert(unwrapped)):
						DENullAssert(unwrapped);
					case _:
						DENullAssert(outInner);
				}
			case DEIsCheck(inner, target, negated):
				DEIsCheck(transformExpr(inner, scope), target, negated);
			case DEIfNull(left, right):
				DEIfNull(transformExpr(left, scope), transformExpr(right, scope));
			case DEConditionalAccess(recv, member):
				DEConditionalAccess(transformExpr(recv, scope), member);
			case DECascade(recv, ops):
				var outRecv = transformExpr(recv, scope);
				var outOps = new Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>();
				for (op in ops) {
					outOps.push(transformExpr(op, scope));
				}
				DECascade(outRecv, outOps);
			case DEPrefixedRef(prefix, name):
				DEPrefixedRef(prefix, name);
			case DEConstLit(inner):
				var outInner = transformExpr(inner, scope);
				switch (outInner.kind) {
					case EExt(DEConstLit(unwrapped)):
						DEConstLit(unwrapped);
					case _:
						DEConstLit(outInner);
				}
			case DESwitchExpr(subject, arms):
				var outSubject = transformExpr(subject, scope);
				var outArms = new Array<{pattern:TDartPattern, value:TExpr<DartStmtExt, DartExprExt, DartTyExt>}>();
				for (arm in arms) {
					var armSaved = scope.length;
					bindDartPattern(arm.pattern, scope);
					var outVal = transformExpr(arm.value, scope);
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
}
