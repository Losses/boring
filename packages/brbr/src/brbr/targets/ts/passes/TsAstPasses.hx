package brbr.targets.ts.passes;

import brbr.tast.CoreAst;
import brbr.targets.ts.ast.TsExt;

private typedef BindingEntry = {
	name:String,
	id:Int
}

private typedef ScopeFrame = {
	bindings:Array<BindingEntry>
}

private typedef ConstAnalysis = {
	nextId:Int,
	reassigned:Array<Bool>,
	scopes:Array<ScopeFrame>
}

private typedef RewriteCursor = {
	nextId:Int,
	reassigned:Array<Bool>
}

/**
 * TypeScript target AST optimization passes:
 * 1. Lexically scoped `const` inference (`TMVar` -> `TMConst` for never-reassigned initialized `SLocal`s).
 * 2. Redundant double-negation (`!!bool`), identity cast, and nested non-null assertion (`x!!` -> `x!`) simplification.
 * 3. Deterministic sorted collection of all `TERuntimeHelperCall(key, _)` keys referenced in a `TFile`.
 */
class TsAstPasses {
	public static function run(
		prog:TProgram<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>
	):TProgram<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		var outFiles:Array<TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> = [];
		for (f in prog.files) {
			outFiles.push(runFile(f));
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
		file:TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>
	):TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		var outDecls:Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> = [];
		for (d in file.decls) {
			outDecls.push(optDecl(d));
		}
		var transformed:TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> = {
			moduleName: file.moduleName,
			outputPath: file.outputPath,
			isTest: file.isTest,
			headerComments: file.headerComments,
			imports: file.imports,
			requiredHelpers: file.requiredHelpers,
			decls: outDecls
		};
		var helpers = collectHelperKeys(transformed);
		var merged:Array<String> = [];
		for (h in file.requiredHelpers) {
			addUniqueSortedTarget(merged, h);
		}
		for (h in helpers) {
			addUniqueSortedTarget(merged, h);
		}
		merged.sort(compareStrings);
		return {
			moduleName: transformed.moduleName,
			outputPath: transformed.outputPath,
			isTest: transformed.isTest,
			headerComments: transformed.headerComments,
			imports: transformed.imports,
			requiredHelpers: merged,
			decls: transformed.decls
		};
	}

	public static function inferConstStmts(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		var analysis:ConstAnalysis = {
			nextId: 0,
			reassigned: [],
			scopes: [{bindings: []}]
		};
		analyzeStmtList(stmts, analysis);
		var cursor:RewriteCursor = {
			nextId: 0,
			reassigned: analysis.reassigned
		};
		return rewriteStmtList(stmts, cursor);
	}

	public static function collectHelperKeys(
		file:TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>
	):Array<String> {
		var keys:Array<String> = [];
		for (d in file.decls) {
			collectFromDecl(d, keys);
		}
		keys.sort(compareStrings);
		return keys;
	}

	// ---- Declaration optimization ----

	static function optDecl(
		decl:TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>
	):TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		return switch (decl) {
			case DClass(s):
				var outFields:Array<TField<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (f in s.fields) outFields.push(optField(f));
				var outStatics:Array<TField<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (f in s.statics) outStatics.push(optField(f));
				var outMethods:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (m in s.methods) outMethods.push(optFunc(m));
				var outStaticMethods:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (m in s.staticMethods) outStaticMethods.push(optFunc(m));
				DClass({
					fullName: s.fullName,
					name: s.name,
					visibility: s.visibility,
					isValueType: s.isValueType,
					isDataClass: s.isDataClass,
					isFinal: s.isFinal,
					typeParams: s.typeParams,
					superType: s.superType,
					interfaces: s.interfaces,
					ctor: s.ctor == null ? null : optFunc(s.ctor),
					fields: outFields,
					methods: outMethods,
					statics: outStatics,
					staticMethods: outStaticMethods,
					span: s.span
				});
			case DInterface(i):
				var outMethods:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (m in i.methods) outMethods.push(optFunc(m));
				DInterface({
					fullName: i.fullName,
					name: i.name,
					visibility: i.visibility,
					typeParams: i.typeParams,
					superInterfaces: i.superInterfaces,
					fields: i.fields,
					methods: outMethods,
					span: i.span
				});
			case DEnum(_):
				decl;
			case DFunc(fn):
				DFunc(optFunc(fn));
			case DConst(f):
				DConst(optField(f));
			case DTypeAlias(_, _, _, _, _):
				decl;
			case DTestSuite(name, helpers, staticHelpers, cases, span):
				var outHelpers:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (h in helpers) outHelpers.push(optFunc(h));
				var outStaticHelpers:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (h in staticHelpers) outStaticHelpers.push(optFunc(h));
				var outCases:Array<TTestCase<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (c in cases) {
					var bodyWithConst = inferConstStmts(c.body);
					outCases.push({
						suiteName: c.suiteName,
						name: c.name,
						returnsResult: c.returnsResult,
						body: optStmtList(bodyWithConst),
						span: c.span
					});
				}
				DTestSuite(name, outHelpers, outStaticHelpers, outCases, span);
			case DExt(ext):
				switch (ext) {
					case TDExportModifier(isDefault, inner):
						DExt(TDExportModifier(isDefault, optDecl(inner)));
					case TDTypeAliasExport(_, _, _), TDRuntimeHelperDecl(_, _), TDTaggedUnionDecl(_, _, _), TDGenericEnumCompanion(_, _, _), TDExternBinding(_, _, _):
						decl;
				}
		};
	}

	static function optField(
		field:TField<TsStmtExt, TsExprExt, TsTyExt>
	):TField<TsStmtExt, TsExprExt, TsTyExt> {
		return {
			name: field.name,
			ty: field.ty,
			visibility: field.visibility,
			mutability: field.mutability,
			isStatic: field.isStatic,
			init: field.init == null ? null : optExpr(field.init),
			span: field.span
		};
	}

	static function optFunc(
		fn:TFunc<TsStmtExt, TsExprExt, TsTyExt>
	):TFunc<TsStmtExt, TsExprExt, TsTyExt> {
		if (fn.body == null) {
			return fn;
		}
		var paramScope:Array<String> = [];
		for (p in fn.params) {
			paramScope.push(p.name);
		}
		var renamed = renameSelfShadowedStmts(fn.body, paramScope);
		var withConst = inferConstStmts(renamed);
		var simplified = optStmtList(withConst);
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: simplified,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	// ---- Pass 1: Lexically scoped const inference ----

	static function pushScope(a:ConstAnalysis):Void {
		a.scopes.push({bindings: []});
	}

	static function popScope(a:ConstAnalysis):Void {
		if (a.scopes.length > 0) {
			a.scopes.pop();
		}
	}

	static function declareLocal(a:ConstAnalysis, name:String):Int {
		var id = a.nextId;
		a.nextId = id + 1;
		a.reassigned.push(false);
		if (a.scopes.length > 0) {
			a.scopes[a.scopes.length - 1].bindings.push({name: name, id: id});
		}
		return id;
	}

	static function declareShadowOnly(a:ConstAnalysis, name:String):Void {
		var id = a.nextId;
		a.nextId = id + 1;
		a.reassigned.push(false);
		if (a.scopes.length > 0) {
			a.scopes[a.scopes.length - 1].bindings.push({name: name, id: id});
		}
	}

	static function markAssigned(a:ConstAnalysis, name:String):Void {
		var i = a.scopes.length - 1;
		while (i >= 0) {
			var frame = a.scopes[i].bindings;
			var j = frame.length - 1;
			while (j >= 0) {
				if (frame[j].name == name) {
					a.reassigned[frame[j].id] = true;
					return;
				}
				j--;
			}
			i--;
		}
	}

	static function analyzeAssignTarget(
		target:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		a:ConstAnalysis
	):Void {
		switch (target.kind) {
			case EIdent(name):
				markAssigned(a, name);
			case ECast(inner, _, _):
				analyzeAssignTarget(inner, a);
			case EExt(TENonNullAssert(inner)):
				analyzeAssignTarget(inner, a);
			default:
				analyzeExpr(target, a);
		}
	}

	static function analyzePatternBindings(
		pat:TPattern<TsStmtExt, TsExprExt, TsTyExt>,
		a:ConstAnalysis
	):Void {
		switch (pat) {
			case PWildcard:
			case PBind(name, _):
				declareShadowOnly(a, name);
			case PLit(e):
				analyzeExpr(e, a);
			case PEnum(_, _, args):
				for (arg in args) analyzePatternBindings(arg, a);
			case PRecord(fields):
				for (f in fields) analyzePatternBindings(f.pattern, a);
			case POr(patterns):
				for (p in patterns) analyzePatternBindings(p, a);
		}
	}

	static function analyzeStmtList(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		a:ConstAnalysis
	):Void {
		for (s in stmts) {
			analyzeStmt(s, a);
		}
	}

	static function analyzeStmt(
		stmt:TStmt<TsStmtExt, TsExprExt, TsTyExt>,
		a:ConstAnalysis
	):Void {
		switch (stmt) {
			case SLocal(name, _, _, init, _):
				if (init != null) {
					analyzeExpr(init, a);
				}
				declareLocal(a, name);
			case SAssign(target, _, value, _):
				analyzeAssignTarget(target, a);
				analyzeExpr(value, a);
			case SExpr(expr, _):
				analyzeExpr(expr, a);
			case SIf(cond, thenBranch, elseBranch, _):
				analyzeExpr(cond, a);
				pushScope(a);
				analyzeStmtList(thenBranch, a);
				popScope(a);
				if (elseBranch != null) {
					pushScope(a);
					analyzeStmtList(elseBranch, a);
					popScope(a);
				}
			case SWhile(cond, body, _):
				analyzeExpr(cond, a);
				pushScope(a);
				analyzeStmtList(body, a);
				popScope(a);
			case SDoWhile(body, cond, _):
				pushScope(a);
				analyzeStmtList(body, a);
				popScope(a);
				analyzeExpr(cond, a);
			case SForIter(itemName, iter, body, _):
				analyzeExpr(iter, a);
				pushScope(a);
				declareShadowOnly(a, itemName);
				analyzeStmtList(body, a);
				popScope(a);
			case SForRange(itemName, start, end, _, body, _):
				analyzeExpr(start, a);
				analyzeExpr(end, a);
				pushScope(a);
				declareShadowOnly(a, itemName);
				analyzeStmtList(body, a);
				popScope(a);
			case SSwitch(subject, arms, defaultArm, _):
				analyzeExpr(subject, a);
				for (arm in arms) {
					pushScope(a);
					analyzePatternBindings(arm.pattern, a);
					if (arm.guard != null) {
						analyzeExpr(arm.guard, a);
					}
					analyzeStmtList(arm.body, a);
					popScope(a);
				}
				if (defaultArm != null) {
					pushScope(a);
					analyzeStmtList(defaultArm, a);
					popScope(a);
				}
			case STryCatch(tryBody, errName, _, catchBody, finallyBody, _):
				pushScope(a);
				analyzeStmtList(tryBody, a);
				popScope(a);
				pushScope(a);
				declareShadowOnly(a, errName);
				analyzeStmtList(catchBody, a);
				popScope(a);
				if (finallyBody != null) {
					pushScope(a);
					analyzeStmtList(finallyBody, a);
					popScope(a);
				}
			case SReturn(value, _):
				if (value != null) {
					analyzeExpr(value, a);
				}
			case SThrow(value, _):
				analyzeExpr(value, a);
			case SBreak(_), SContinue(_), SComment(_):
			case SBlock(stmts, _):
				pushScope(a);
				analyzeStmtList(stmts, a);
				popScope(a);
			case SExt(ext):
				switch (ext) {
					case TSConstDestruct(names, init):
						analyzeExpr(init, a);
						for (n in names) {
							declareShadowOnly(a, n);
						}
					case TSTaggedUnionSwitch(subject, _, cases, defaultBody):
						analyzeExpr(subject, a);
						for (c in cases) {
							pushScope(a);
							analyzeStmtList(c.body, a);
							popScope(a);
						}
						if (defaultBody != null) {
							pushScope(a);
							analyzeStmtList(defaultBody, a);
							popScope(a);
						}
					case TSForOf(itemName, iter, body):
						analyzeExpr(iter, a);
						pushScope(a);
						declareShadowOnly(a, itemName);
						analyzeStmtList(body, a);
						popScope(a);
					case TSStringBufReturnThread(_, callExpr):
						analyzeExpr(callExpr, a);
					case TSLabeledLoop(_, loop):
						analyzeStmt(loop, a);
					case TSLabeledBreak(_):
				}
		}
	}

	static function analyzeExpr(
		expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		a:ConstAnalysis
	):Void {
		switch (expr.kind) {
			case ELit(_), EIdent(_), EQualifiedIdent(_, _):
			case EField(recv, _):
				analyzeExpr(recv, a);
			case EIndex(recv, index):
				analyzeExpr(recv, a);
				analyzeExpr(index, a);
			case ECall(target, args):
				switch (target) {
					case TCTFreeFunc(_, _), TCTStaticMethod(_, _), TCTNew(_, _):
					case TCTMethod(recv, _):
						analyzeExpr(recv, a);
					case TCTClosure(callee):
						analyzeExpr(callee, a);
				}
				for (arg in args) analyzeExpr(arg, a);
			case EUnary(_, operand):
				analyzeExpr(operand, a);
			case EBinary(_, left, right):
				analyzeExpr(left, a);
				analyzeExpr(right, a);
			case EArrayLit(elems), ETupleLit(elems):
				for (el in elems) analyzeExpr(el, a);
			case ERecordLit(_, fields):
				for (f in fields) analyzeExpr(f.value, a);
			case ECond(cond, thenExpr, elseExpr):
				analyzeExpr(cond, a);
				analyzeExpr(thenExpr, a);
				analyzeExpr(elseExpr, a);
			case ECast(inner, _, _):
				analyzeExpr(inner, a);
			case ELambda(params, _, body):
				pushScope(a);
				for (p in params) declareShadowOnly(a, p.name);
				switch (body) {
					case TLBExpr(e):
						analyzeExpr(e, a);
					case TLBBlock(stmts):
						analyzeStmtList(stmts, a);
				}
				popScope(a);
			case EBlockExpr(stmts, tail):
				pushScope(a);
				analyzeStmtList(stmts, a);
				if (tail != null) {
					analyzeExpr(tail, a);
				}
				popScope(a);
			case EExt(ext):
				switch (ext) {
					case TENonNullAssert(inner), TETypeof(inner), TEMathFround(inner), TERelNullEq(inner, _):
						analyzeExpr(inner, a);
					case TEIncDec(inner, _, _):
						analyzeExpr(inner, a);
						analyzeAssignTarget(inner, a);
					case TEInstanceOf(left, right):
						analyzeExpr(left, a);
						analyzeExpr(right, a);
					case TEInlineObjectLit(fields):
						for (f in fields) analyzeExpr(f.value, a);
					case TERuntimeHelperCall(_, args):
						for (arg in args) analyzeExpr(arg, a);
					case TEOptionalChain(recv, _):
						analyzeExpr(recv, a);
					case TENullishCoalesce(left, right), TEStrictEq(left, right, _):
						analyzeExpr(left, a);
						analyzeExpr(right, a);
					case TETemplateLit(_, exprs):
						for (e in exprs) analyzeExpr(e, a);
				}
		}
	}

	static function rewriteStmtList(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		c:RewriteCursor
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		var out:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
		for (s in stmts) {
			out.push(rewriteStmt(s, c));
		}
		return out;
	}

	static function rewritePatternBindings(
		pat:TPattern<TsStmtExt, TsExprExt, TsTyExt>,
		c:RewriteCursor
	):TPattern<TsStmtExt, TsExprExt, TsTyExt> {
		return switch (pat) {
			case PWildcard:
				pat;
			case PBind(_, _):
				c.nextId = c.nextId + 1;
				pat;
			case PLit(e):
				PLit(rewriteExpr(e, c));
			case PEnum(enumName, variantName, args):
				var outArgs:Array<TPattern<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (arg in args) outArgs.push(rewritePatternBindings(arg, c));
				PEnum(enumName, variantName, outArgs);
			case PRecord(fields):
				var outFields:Array<{name:String, pattern:TPattern<TsStmtExt, TsExprExt, TsTyExt>}> = [];
				for (f in fields) outFields.push({name: f.name, pattern: rewritePatternBindings(f.pattern, c)});
				PRecord(outFields);
			case POr(patterns):
				var outPatterns:Array<TPattern<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (p in patterns) outPatterns.push(rewritePatternBindings(p, c));
				POr(outPatterns);
		};
	}

	static function rewriteStmt(
		stmt:TStmt<TsStmtExt, TsExprExt, TsTyExt>,
		c:RewriteCursor
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
		return switch (stmt) {
			case SLocal(name, ty, mutability, init, span):
				var newInit = init == null ? null : rewriteExpr(init, c);
				var id = c.nextId;
				c.nextId = id + 1;
				var newMut = mutability;
				if (mutability == TMVar && newInit != null && id < c.reassigned.length && !c.reassigned[id]) {
					newMut = TMConst;
				}
				SLocal(name, ty, newMut, newInit, span);
			case SAssign(target, op, value, span):
				var newTarget = rewriteAssignTarget(target, c);
				var newValue = rewriteExpr(value, c);
				SAssign(newTarget, op, newValue, span);
			case SExpr(expr, span):
				SExpr(rewriteExpr(expr, c), span);
			case SIf(cond, thenBranch, elseBranch, span):
				var nc = rewriteExpr(cond, c);
				var nt = rewriteStmtList(thenBranch, c);
				var ne = elseBranch == null ? null : rewriteStmtList(elseBranch, c);
				SIf(nc, nt, ne, span);
			case SWhile(cond, body, span):
				var nc = rewriteExpr(cond, c);
				var nb = rewriteStmtList(body, c);
				SWhile(nc, nb, span);
			case SDoWhile(body, cond, span):
				var nb = rewriteStmtList(body, c);
				var nc = rewriteExpr(cond, c);
				SDoWhile(nb, nc, span);
			case SForIter(itemName, iter, body, span):
				var ni = rewriteExpr(iter, c);
				c.nextId = c.nextId + 1;
				var nb = rewriteStmtList(body, c);
				SForIter(itemName, ni, nb, span);
			case SForRange(itemName, start, end, inclusive, body, span):
				var ns = rewriteExpr(start, c);
				var ne = rewriteExpr(end, c);
				c.nextId = c.nextId + 1;
				var nb = rewriteStmtList(body, c);
				SForRange(itemName, ns, ne, inclusive, nb, span);
			case SSwitch(subject, arms, defaultArm, span):
				var ns = rewriteExpr(subject, c);
				var outArms:Array<TSwitchArm<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (arm in arms) {
					var np = rewritePatternBindings(arm.pattern, c);
					var ng = arm.guard == null ? null : rewriteExpr(arm.guard, c);
					var nb = rewriteStmtList(arm.body, c);
					outArms.push({pattern: np, guard: ng, body: nb});
				}
				var nd = defaultArm == null ? null : rewriteStmtList(defaultArm, c);
				SSwitch(ns, outArms, nd, span);
			case STryCatch(tryBody, errName, catchType, catchBody, finallyBody, span):
				var nt = rewriteStmtList(tryBody, c);
				c.nextId = c.nextId + 1;
				var nc = rewriteStmtList(catchBody, c);
				var nf = finallyBody == null ? null : rewriteStmtList(finallyBody, c);
				STryCatch(nt, errName, catchType, nc, nf, span);
			case SReturn(value, span):
				SReturn(value == null ? null : rewriteExpr(value, c), span);
			case SThrow(value, span):
				SThrow(rewriteExpr(value, c), span);
			case SBreak(_), SContinue(_), SComment(_):
				stmt;
			case SBlock(stmts, span):
				SBlock(rewriteStmtList(stmts, c), span);
			case SExt(ext):
				switch (ext) {
					case TSConstDestruct(names, init):
						var ni = rewriteExpr(init, c);
						c.nextId = c.nextId + names.length;
						SExt(TSConstDestruct(names, ni));
					case TSTaggedUnionSwitch(subject, tagField, cases, defaultBody):
						var ns = rewriteExpr(subject, c);
						var outCases:Array<{tag:String, body:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>}> = [];
						for (cs in cases) {
							outCases.push({tag: cs.tag, body: rewriteStmtList(cs.body, c)});
						}
						var nd = defaultBody == null ? null : rewriteStmtList(defaultBody, c);
						SExt(TSTaggedUnionSwitch(ns, tagField, outCases, nd));
					case TSForOf(itemName, iter, body):
						var ni = rewriteExpr(iter, c);
						c.nextId = c.nextId + 1;
						var nb = rewriteStmtList(body, c);
						SExt(TSForOf(itemName, ni, nb));
					case TSStringBufReturnThread(varNames, callExpr):
						SExt(TSStringBufReturnThread(varNames, rewriteExpr(callExpr, c)));
					case TSLabeledLoop(label, loop):
						SExt(TSLabeledLoop(label, rewriteStmt(loop, c)));
					case TSLabeledBreak(label):
						SExt(TSLabeledBreak(label));
				}
		};
	}

	static function rewriteAssignTarget(
		target:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		c:RewriteCursor
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		return switch (target.kind) {
			case EIdent(_):
				target;
			case ECast(inner, targetType, castKind):
				{kind: ECast(rewriteAssignTarget(inner, c), targetType, castKind), ty: target.ty, span: target.span};
			case EExt(TENonNullAssert(inner)):
				{kind: EExt(TENonNullAssert(rewriteAssignTarget(inner, c))), ty: target.ty, span: target.span};
			default:
				rewriteExpr(target, c);
		};
	}

	static function rewriteExpr(
		expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		c:RewriteCursor
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		var newKind:TExprKind<TsStmtExt, TsExprExt, TsTyExt> = switch (expr.kind) {
			case ELit(_), EIdent(_), EQualifiedIdent(_, _):
				expr.kind;
			case EField(recv, name):
				EField(rewriteExpr(recv, c), name);
			case EIndex(recv, index):
				EIndex(rewriteExpr(recv, c), rewriteExpr(index, c));
			case ECall(target, args):
				var newTarget = switch (target) {
					case TCTFreeFunc(_, _), TCTStaticMethod(_, _), TCTNew(_, _):
						target;
					case TCTMethod(recv, name):
						TCTMethod(rewriteExpr(recv, c), name);
					case TCTClosure(callee):
						TCTClosure(rewriteExpr(callee, c));
				};
				var outArgs:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (arg in args) outArgs.push(rewriteExpr(arg, c));
				ECall(newTarget, outArgs);
			case EUnary(op, operand):
				EUnary(op, rewriteExpr(operand, c));
			case EBinary(op, left, right):
				EBinary(op, rewriteExpr(left, c), rewriteExpr(right, c));
			case EArrayLit(elems):
				var out:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (el in elems) out.push(rewriteExpr(el, c));
				EArrayLit(out);
			case ETupleLit(elems):
				var out:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (el in elems) out.push(rewriteExpr(el, c));
				ETupleLit(out);
			case ERecordLit(typeName, fields):
				var out:Array<{name:String, value:TExpr<TsStmtExt, TsExprExt, TsTyExt>}> = [];
				for (f in fields) out.push({name: f.name, value: rewriteExpr(f.value, c)});
				ERecordLit(typeName, out);
			case ECond(cond, thenExpr, elseExpr):
				ECond(rewriteExpr(cond, c), rewriteExpr(thenExpr, c), rewriteExpr(elseExpr, c));
			case ECast(inner, targetType, castKind):
				ECast(rewriteExpr(inner, c), targetType, castKind);
			case ELambda(params, retType, body):
				c.nextId = c.nextId + params.length;
				var newBody = switch (body) {
					case TLBExpr(e):
						TLBExpr(rewriteExpr(e, c));
					case TLBBlock(stmts):
						TLBBlock(rewriteStmtList(stmts, c));
				};
				ELambda(params, retType, newBody);
			case EBlockExpr(stmts, tail):
				var ns = rewriteStmtList(stmts, c);
				var nt = tail == null ? null : rewriteExpr(tail, c);
				EBlockExpr(ns, nt);
			case EExt(ext):
				switch (ext) {
					case TENonNullAssert(inner):
						EExt(TENonNullAssert(rewriteExpr(inner, c)));
					case TETypeof(inner):
						EExt(TETypeof(rewriteExpr(inner, c)));
					case TEMathFround(inner):
						EExt(TEMathFround(rewriteExpr(inner, c)));
					case TEIncDec(operand, isInc, isPostfix):
						EExt(TEIncDec(rewriteExpr(operand, c), isInc, isPostfix));
					case TEInstanceOf(left, right):
						EExt(TEInstanceOf(rewriteExpr(left, c), rewriteExpr(right, c)));
					case TEInlineObjectLit(fields):
						var out:Array<{name:String, value:TExpr<TsStmtExt, TsExprExt, TsTyExt>, isShorthand:Bool}> = [];
						for (f in fields) out.push({name: f.name, value: rewriteExpr(f.value, c), isShorthand: f.isShorthand});
						EExt(TEInlineObjectLit(out));
					case TERuntimeHelperCall(key, args):
						var out:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
						for (arg in args) out.push(rewriteExpr(arg, c));
						EExt(TERuntimeHelperCall(key, out));
					case TEOptionalChain(recv, member):
						EExt(TEOptionalChain(rewriteExpr(recv, c), member));
					case TENullishCoalesce(left, right):
						EExt(TENullishCoalesce(rewriteExpr(left, c), rewriteExpr(right, c)));
					case TEStrictEq(left, right, negated):
						EExt(TEStrictEq(rewriteExpr(left, c), rewriteExpr(right, c), negated));
					case TERelNullEq(inner, negated):
						EExt(TERelNullEq(rewriteExpr(inner, c), negated));
					case TETemplateLit(parts, exprs):
						var out:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
						for (e in exprs) out.push(rewriteExpr(e, c));
						EExt(TETemplateLit(parts, out));
				}
		};
		return {kind: newKind, ty: expr.ty, span: expr.span};
	}

	// ---- Pass 2: Redundant double-negation, identity cast & non-null assert simplification ----

	static var swTempCounter:Int = 0;

	static function isCallExpr(e:TExpr<TsStmtExt, TsExprExt, TsTyExt>):Bool {
		return switch (e.kind) {
			case ECall(_, _): true;
			case _: false;
		};
	}

	static function tExprCanBeNull(e:TExpr<TsStmtExt, TsExprExt, TsTyExt>):Bool {
		return switch (e.kind) {
			case ELit(TLNull): true;
			case ECond(_, t, f): tExprCanBeNull(t) || tExprCanBeNull(f);
			case _: false;
		};
	}

	static function unwrapNullable(ty:Null<TType<TsTyExt>>):Null<TType<TsTyExt>> {
		if (ty == null) return null;
		return switch (ty) {
			case TTyNullable(inner): inner;
			case _: ty;
		};
	}

	static function isArrLenExpr(e:TExpr<TsStmtExt, TsExprExt, TsTyExt>):Null<String> {
		return switch (e.kind) {
			case EField({kind: EIdent(arrName)}, "length"): arrName;
			case _: null;
		};
	}

	static function isStrictlyPositiveLit(e:TExpr<TsStmtExt, TsExprExt, TsTyExt>):Bool {
		return switch (e.kind) {
			case ELit(TLInt(v, _, _)):
				var n = Std.parseFloat(v);
				!Math.isNaN(n) && n > 0;
			case ELit(TLFloat(v, _)):
				var n = Std.parseFloat(v);
				!Math.isNaN(n) && n > 0;
			case _:
				false;
		};
	}

	static function isArrLengthEmptyGuard(cond:TExpr<TsStmtExt, TsExprExt, TsTyExt>):Null<String> {
		return switch (cond.kind) {
			case EBinary(TBEq, left, {kind: ELit(TLInt("0", _, _))}),
				EExt(TEStrictEq(left, {kind: ELit(TLInt("0", _, _))}, false)):
				isArrLenExpr(left);
			case EBinary(TBLt, left, right):
				isStrictlyPositiveLit(right) ? isArrLenExpr(left) : null;
			case _:
				null;
		};
	}

	static function narrowPopInExpr(
		e:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		arrName:String
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		var pm = matchPopNullish(e);
		if (pm != null && pm.arrName == arrName) {
			var unwrapped = unwrapNullable(e.ty);
			return {kind: EExt(TENonNullAssert(pm.popCall)), ty: unwrapped != null ? unwrapped : e.ty, span: e.span};
		}
		var newKind:TExprKind<TsStmtExt, TsExprExt, TsTyExt> = switch (e.kind) {
			case ECall(target, args):
				var nt:TCallTarget<TsStmtExt, TsExprExt, TsTyExt> = switch (target) {
					case TCTMethod(r, m): TCTMethod(narrowPopInExpr(r, arrName), m);
					case TCTClosure(c): TCTClosure(narrowPopInExpr(c, arrName));
					case _: target;
				};
				var na:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (a in args) na.push(narrowPopInExpr(a, arrName));
				ECall(nt, na);
			case EField(t, f): EField(narrowPopInExpr(t, arrName), f);
			case EIndex(t, idx): EIndex(narrowPopInExpr(t, arrName), narrowPopInExpr(idx, arrName));
			case EBinary(op, l, r): EBinary(op, narrowPopInExpr(l, arrName), narrowPopInExpr(r, arrName));
			case EUnary(op, inner): EUnary(op, narrowPopInExpr(inner, arrName));
			case ECond(c, t, el): ECond(c, narrowPopInExpr(t, arrName), narrowPopInExpr(el, arrName));
			case ECast(inner, ty, kind): ECast(narrowPopInExpr(inner, arrName), ty, kind);
			case _: e.kind;
		};
		return {kind: newKind, ty: e.ty, span: e.span};
	}

	static function narrowPopInStmts(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		arrNames:Array<String>
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		if (arrNames.length == 0) return stmts;
		var out:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
		for (s in stmts) {
			var cur = s;
			for (arrName in arrNames) {
				cur = narrowPopInStmt(cur, arrName);
			}
			out.push(cur);
		}
		return out;
	}

	static function narrowPopInStmt(
		s:TStmt<TsStmtExt, TsExprExt, TsTyExt>,
		arrName:String
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
		return switch (s) {
			case SLocal(n, ty, mut, init, sp) if (init != null):
				var narrowed = narrowPopInExpr(init, arrName);
				var isNarrowedNonNull = switch (narrowed.kind) {
					case EExt(TENonNullAssert(_)): true;
					case _: false;
				};
				var unwrapped = (isNarrowedNonNull && matchPopNullish(init) != null) ? unwrapNullable(ty) : ty;
				SLocal(n, unwrapped, mut, narrowed, sp);
			case SAssign(lhs, op, rhs, sp):
				SAssign(lhs, op, narrowPopInExpr(rhs, arrName), sp);
			case SWhile(cond, body, sp):
				var nb:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (bs in body) nb.push(narrowPopInStmt(bs, arrName));
				SWhile(cond, nb, sp);
			case SBlock(body, sp):
				var nb:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (bs in body) nb.push(narrowPopInStmt(bs, arrName));
				SBlock(nb, sp);
			case SIf(c, t, e, sp):
				var nt:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (ts in t) nt.push(narrowPopInStmt(ts, arrName));
				var ne = e == null ? null : [for (es in e) narrowPopInStmt(es, arrName)];
				SIf(c, nt, ne, sp);
			case _: s;
		};
	}

	static function isArrLengthPosCond(cond:TExpr<TsStmtExt, TsExprExt, TsTyExt>):Null<String> {
		return switch (cond.kind) {
			case EBinary(TBGt, left, {kind: ELit(TLInt("0", _, _))}):
				isArrLenExpr(left);
			case EBinary(TBNotEq, left, {kind: ELit(TLInt("0", _, _))}),
				EExt(TEStrictEq(left, {kind: ELit(TLInt("0", _, _))}, true)):
				isArrLenExpr(left);
			case _:
				null;
		};
	}

	static function matchPopNullish(e:TExpr<TsStmtExt, TsExprExt, TsTyExt>):Null<{arrName:String, popCall:TExpr<TsStmtExt, TsExprExt, TsTyExt>}> {
		return switch (e.kind) {
			case EExt(TENullishCoalesce(left, {kind: ELit(TLNull)})):
				switch (left.kind) {
					case ECall(TCTMethod({kind: EIdent(arrName)}, "pop"), []):
						{arrName: arrName, popCall: left};
					case _:
						null;
				}
			case _:
				null;
		};
	}

	static function alwaysTerminates(stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>):Bool {
		if (stmts.length == 0) return false;
		return switch (stmts[stmts.length - 1]) {
			case SReturn(_, _) | SThrow(_, _) | SBreak(_) | SContinue(_): true;
			case SExt(TSLabeledBreak(_)): true;
			case _: false;
		};
	}

	static function collectNonNullGuards(
		cond:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		out:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>>
	):Void {
		switch (cond.kind) {
			case EBinary(TBBoolAnd, left, right):
				collectNonNullGuards(left, out);
				collectNonNullGuards(right, out);
			case EBinary(TBNotEq, left, {kind: ELit(TLNull)}),
				EExt(TEStrictEq(left, {kind: ELit(TLNull)}, true)),
				EExt(TERelNullEq(left, true)):
				out.push(left);
			case _:
		}
	}

	static function narrowFieldInExpr(
		e:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		varName:String,
		fieldName:String
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		switch (e.kind) {
			case EField({kind: EIdent(n)}, f) if (n == varName && f == fieldName):
				return {kind: EExt(TENonNullAssert(e)), ty: unwrapNullable(e.ty) != null ? unwrapNullable(e.ty) : e.ty, span: e.span};
			case EField(t, f):
				return {kind: EField(narrowFieldInExpr(t, varName, fieldName), f), ty: e.ty, span: e.span};
			case ECall(target, args):
				var nt:TCallTarget<TsStmtExt, TsExprExt, TsTyExt> = switch (target) {
					case TCTMethod(r, m): TCTMethod(narrowFieldInExpr(r, varName, fieldName), m);
					case TCTClosure(c): TCTClosure(narrowFieldInExpr(c, varName, fieldName));
					case _: target;
				};
				var na:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (a in args) na.push(narrowFieldInExpr(a, varName, fieldName));
				return {kind: ECall(nt, na), ty: e.ty, span: e.span};
			case EBinary(op, l, r):
				return {kind: EBinary(op, narrowFieldInExpr(l, varName, fieldName), narrowFieldInExpr(r, varName, fieldName)), ty: e.ty, span: e.span};
			case EUnary(op, inner):
				return {kind: EUnary(op, narrowFieldInExpr(inner, varName, fieldName)), ty: e.ty, span: e.span};
			case ECond(c, t, el):
				return {kind: ECond(narrowFieldInExpr(c, varName, fieldName), narrowFieldInExpr(t, varName, fieldName), narrowFieldInExpr(el, varName, fieldName)), ty: e.ty, span: e.span};
			case EIndex(t, idx):
				return {kind: EIndex(narrowFieldInExpr(t, varName, fieldName), narrowFieldInExpr(idx, varName, fieldName)), ty: e.ty, span: e.span};
			case ECast(inner, ty, k):
				return {kind: ECast(narrowFieldInExpr(inner, varName, fieldName), ty, k), ty: e.ty, span: e.span};
			case EExt(TENullishCoalesce(l, r)):
				return {kind: EExt(TENullishCoalesce(narrowFieldInExpr(l, varName, fieldName), narrowFieldInExpr(r, varName, fieldName))), ty: e.ty, span: e.span};
			case EExt(TEStrictEq(l, r, neg)):
				return {kind: EExt(TEStrictEq(narrowFieldInExpr(l, varName, fieldName), narrowFieldInExpr(r, varName, fieldName), neg)), ty: e.ty, span: e.span};
			case EExt(TERelNullEq(inner, neg)):
				return {kind: EExt(TERelNullEq(narrowFieldInExpr(inner, varName, fieldName), neg)), ty: e.ty, span: e.span};
			case _:
				return e;
		}
	}

	static function narrowFieldInStmts(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		varName:String,
		fieldName:String
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		var out:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
		for (s in stmts) {
			out.push(switch (s) {
				case SLocal(n, ty, m, init, sp):
					SLocal(n, ty, m, init == null ? null : narrowFieldInExpr(init, varName, fieldName), sp);
				case SAssign(t, op, v, sp):
					SAssign(narrowFieldInExpr(t, varName, fieldName), op, narrowFieldInExpr(v, varName, fieldName), sp);
				case SExpr(e, sp):
					SExpr(narrowFieldInExpr(e, varName, fieldName), sp);
				case SReturn(v, sp):
					SReturn(v == null ? null : narrowFieldInExpr(v, varName, fieldName), sp);
				case SIf(c, t, e, sp):
					SIf(narrowFieldInExpr(c, varName, fieldName), narrowFieldInStmts(t, varName, fieldName), e == null ? null : narrowFieldInStmts(e, varName, fieldName), sp);
				case SSwitch(subj, arms, def, sp):
					var na:Array<TSwitchArm<TsStmtExt, TsExprExt, TsTyExt>> = [];
					for (a in arms) na.push({pattern: a.pattern, guard: a.guard, body: narrowFieldInStmts(a.body, varName, fieldName)});
					SSwitch(narrowFieldInExpr(subj, varName, fieldName), na, def == null ? null : narrowFieldInStmts(def, varName, fieldName), sp);
				case SExt(TSTaggedUnionSwitch(subj, tf, cases, def)):
					var nc:Array<{tag:String, body:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>}> = [];
					for (c in cases) nc.push({tag: c.tag, body: narrowFieldInStmts(c.body, varName, fieldName)});
					SExt(TSTaggedUnionSwitch(narrowFieldInExpr(subj, varName, fieldName), tf, nc, def == null ? null : narrowFieldInStmts(def, varName, fieldName)));
				case SBlock(inner, sp):
					SBlock(narrowFieldInStmts(inner, varName, fieldName), sp);
				case SWhile(c, body, sp):
					SWhile(narrowFieldInExpr(c, varName, fieldName), narrowFieldInStmts(body, varName, fieldName), sp);
				case _:
					s;
			});
		}
		return out;
	}

	static function guardMatchesCallInit(
		g:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		init:TExpr<TsStmtExt, TsExprExt, TsTyExt>
	):Bool {
		return exprEq(init, g);
	}

	static function applyNonNullGuards(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		guards:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>>
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		if (guards.length == 0) return stmts;
		var out:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var narrowedAliases:Array<{v:String, f:String}> = [];
		for (s in stmts) {
			var cur = s;
			for (al in narrowedAliases) {
				cur = narrowFieldInStmts([cur], al.v, al.f)[0];
			}
			switch (cur) {
				case SLocal(n, ty, m, init, sp) if (init != null):
					var matchedDirect = false;
					for (g in guards) {
						if (guardMatchesCallInit(g, init)) {
							var unwrapped = unwrapNullable(ty);
							var nnInit:TExpr<TsStmtExt, TsExprExt, TsTyExt> = {kind: EExt(TENonNullAssert(init)), ty: unwrapped != null ? unwrapped : init.ty, span: init.span};
							out.push(SLocal(n, unwrapped, m, nnInit, sp));
							matchedDirect = true;
							break;
						}
					}
					if (!matchedDirect) {
						out.push(cur);
						for (g in guards) {
							switch (g.kind) {
								case EField(gBase, gField) if (exprEq(gBase, init)):
									narrowedAliases.push({v: n, f: gField});
								case _:
							}
						}
					}
				case SAssign(lhs, op, rhs, sp):
					var matchedAssign = false;
					for (g in guards) {
						if (guardMatchesCallInit(g, rhs)) {
							var unwrapped = unwrapNullable(rhs.ty);
							var nnRhs:TExpr<TsStmtExt, TsExprExt, TsTyExt> = {kind: EExt(TENonNullAssert(rhs)), ty: unwrapped != null ? unwrapped : rhs.ty, span: rhs.span};
							out.push(SAssign(lhs, op, nnRhs, sp));
							matchedAssign = true;
							break;
						}
					}
					if (!matchedAssign) out.push(cur);
				case _:
					out.push(cur);
			}
		}
		return out;
	}

	static function exprEq(a:TExpr<TsStmtExt, TsExprExt, TsTyExt>, b:TExpr<TsStmtExt, TsExprExt, TsTyExt>):Bool {
		return switch ([a.kind, b.kind]) {
			case [EIdent(n1), EIdent(n2)]: n1 == n2;
			case [EQualifiedIdent(m1, n1), EQualifiedIdent(m2, n2)]: m1 == m2 && n1 == n2;
			case [EField(t1, f1), EField(t2, f2)]: f1 == f2 && exprEq(t1, t2);
			case [EIndex(t1, i1), EIndex(t2, i2)]: exprEq(t1, t2) && exprEq(i1, i2);
			case [ECast(inner1, _, _), ECast(inner2, _, _)]: exprEq(inner1, inner2);
			case [EArrayLit(el1), EArrayLit(el2)]:
				if (el1.length != el2.length) {
					false;
				} else {
					var ok = true;
					var i = 0;
					while (i < el1.length) {
						if (!exprEq(el1[i], el2[i])) { ok = false; break; }
						i = i + 1;
					}
					ok;
				}
			case [ELit(l1), ELit(l2)]:
				switch ([l1, l2]) {
					case [TLString(s1), TLString(s2)]: s1 == s2;
					case [TLInt(v1, _, _), TLInt(v2, _, _)]: v1 == v2;
					case [TLFloat(v1, _), TLFloat(v2, _)]: v1 == v2;
					case [TLBool(b1), TLBool(b2)]: b1 == b2;
					case [TLNull, TLNull]: true;
					case _: false;
				}
			case [ECall(c1, a1), ECall(c2, a2)]:
				if (a1.length != a2.length) {
					false;
				} else {
					var targetOk = switch ([c1, c2]) {
						case [TCTFreeFunc(n1, _), TCTFreeFunc(n2, _)]: n1 == n2;
						case [TCTStaticMethod(o1, m1), TCTStaticMethod(o2, m2)]: o1 == o2 && m1 == m2;
						case [TCTMethod(r1, m1), TCTMethod(r2, m2)]: m1 == m2 && exprEq(r1, r2);
						case [TCTNew(t1, _), TCTNew(t2, _)]: t1 == t2;
						case [TCTClosure(r1), TCTClosure(r2)]: exprEq(r1, r2);
						case _: false;
					};
					if (!targetOk) {
						false;
					} else {
						var ok = true;
						var i = 0;
						while (i < a1.length) {
							if (!exprEq(a1[i], a2[i])) { ok = false; break; }
							i = i + 1;
						}
						ok;
					}
				}
			case [EUnary(op1, e1), EUnary(op2, e2)]:
				op1 == op2 && exprEq(e1, e2);
			case [EBinary(op1, l1, r1), EBinary(op2, l2, r2)]:
				op1 == op2 && exprEq(l1, l2) && exprEq(r1, r2);
			case [EExt(TENonNullAssert(i1)), EExt(TENonNullAssert(i2))]:
				exprEq(i1, i2);
			case _: false;
		};
	}

	static function replaceMatchingExpr(
		e:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		needle:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		replacement:TExpr<TsStmtExt, TsExprExt, TsTyExt>
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		if (exprEq(e, needle)) {
			return replacement;
		}
		var newKind:TExprKind<TsStmtExt, TsExprExt, TsTyExt> = switch (e.kind) {
			case ECast(inner, ty, kind):
				ECast(replaceMatchingExpr(inner, needle, replacement), ty, kind);
			case EField(target, field):
				EField(replaceMatchingExpr(target, needle, replacement), field);
			case EExt(TENonNullAssert(inner)):
				EExt(TENonNullAssert(replaceMatchingExpr(inner, needle, replacement)));
			case _:
				e.kind;
		};
		return {kind: newKind, ty: e.ty, span: e.span};
	}

	static function replaceInArmLeadingLocals(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		needle:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		replacement:TExpr<TsStmtExt, TsExprExt, TsTyExt>
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		var out:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var i = 0;
		var inHeader = true;
		while (i < stmts.length) {
			var s = stmts[i];
			if (inHeader) {
				switch (s) {
					case SLocal(name, ty, mut, init, sp) if (init != null):
						var replaced = replaceMatchingExpr(init, needle, replacement);
						out.push(SLocal(name, ty, mut, replaced, sp));
					case _:
						inHeader = false;
						out.push(s);
				}
			} else {
				out.push(s);
			}
			i = i + 1;
		}
		return out;
	}

	static function isErrReturnObject(e:TExpr<TsStmtExt, TsExprExt, TsTyExt>):Bool {
		return switch (e.kind) {
			case EExt(TEInlineObjectLit(fields)):
				var hasOkFalse = false;
				var hasError = false;
				for (f in fields) {
					if (f.name == "ok") {
						switch (f.value.kind) {
							case ELit(TLBool(false)): hasOkFalse = true;
							case _:
						}
					} else if (f.name == "error") {
						hasError = true;
					}
				}
				hasOkFalse && hasError;
			case _:
				false;
		};
	}

	static function renameIdentExpr(
		e:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		oldName:String,
		newName:String
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		var nk:TExprKind<TsStmtExt, TsExprExt, TsTyExt> = switch (e.kind) {
			case EIdent(n) if (n == oldName):
				EIdent(newName);
			case ECall(target, args):
				var nt:TCallTarget<TsStmtExt, TsExprExt, TsTyExt> = switch (target) {
					case TCTMethod(r, m): TCTMethod(renameIdentExpr(r, oldName, newName), m);
					case TCTClosure(c): TCTClosure(renameIdentExpr(c, oldName, newName));
					case _: target;
				};
				ECall(nt, [for (a in args) renameIdentExpr(a, oldName, newName)]);
			case EField(obj, fName):
				EField(renameIdentExpr(obj, oldName, newName), fName);
			case EIndex(obj, idx):
				EIndex(renameIdentExpr(obj, oldName, newName), renameIdentExpr(idx, oldName, newName));
			case EArrayLit(elems):
				EArrayLit([for (el in elems) renameIdentExpr(el, oldName, newName)]);
			case ETupleLit(elems):
				ETupleLit([for (el in elems) renameIdentExpr(el, oldName, newName)]);
			case ERecordLit(typeName, fields):
				ERecordLit(typeName, [for (f in fields) {name: f.name, value: renameIdentExpr(f.value, oldName, newName)}]);
			case EBinary(op, lhs, rhs):
				EBinary(op, renameIdentExpr(lhs, oldName, newName), renameIdentExpr(rhs, oldName, newName));
			case EUnary(op, inner):
				EUnary(op, renameIdentExpr(inner, oldName, newName));
			case ECast(inner, ty, k):
				ECast(renameIdentExpr(inner, oldName, newName), ty, k);
			case ECond(cond, thenE, elseE):
				ECond(renameIdentExpr(cond, oldName, newName), renameIdentExpr(thenE, oldName, newName), renameIdentExpr(elseE, oldName, newName));
			case EBlockExpr(stmts, tail):
				var renamedStmts = renameIdentStmts(stmts, oldName, newName);
				var shadowed = stmtsShadowName(stmts, oldName);
				EBlockExpr(renamedStmts, tail != null ? (shadowed ? tail : renameIdentExpr(tail, oldName, newName)) : null);
			case ELambda(params, retTy, body):
				var shadowed = false;
				for (p in params) {
					if (p.name == oldName) {
						shadowed = true;
						break;
					}
				}
				if (shadowed) {
					e.kind;
				} else {
					var nb = switch (body) {
						case TLBExpr(be): TLBExpr(renameIdentExpr(be, oldName, newName));
						case TLBBlock(bs): TLBBlock(renameIdentStmts(bs, oldName, newName));
					};
					ELambda(params, retTy, nb);
				}
			case EExt(ext):
				switch (ext) {
					case TEInlineObjectLit(fields):
						var nf:Array<{name:String, value:TExpr<TsStmtExt, TsExprExt, TsTyExt>, isShorthand:Bool}> = [];
						for (f in fields) {
							var nv = renameIdentExpr(f.value, oldName, newName);
							nf.push({name: f.name, value: nv, isShorthand: f.isShorthand && f.name == newName});
						}
						EExt(TEInlineObjectLit(nf));
					case TENonNullAssert(inner):
						EExt(TENonNullAssert(renameIdentExpr(inner, oldName, newName)));
					case TETypeof(inner):
						EExt(TETypeof(renameIdentExpr(inner, oldName, newName)));
					case TEMathFround(inner):
						EExt(TEMathFround(renameIdentExpr(inner, oldName, newName)));
					case TEIncDec(inner, inc, post):
						EExt(TEIncDec(renameIdentExpr(inner, oldName, newName), inc, post));
					case TERelNullEq(inner, neg):
						EExt(TERelNullEq(renameIdentExpr(inner, oldName, newName), neg));
					case TENullishCoalesce(l, r):
						EExt(TENullishCoalesce(renameIdentExpr(l, oldName, newName), renameIdentExpr(r, oldName, newName)));
					case TEStrictEq(l, r, neg):
						EExt(TEStrictEq(renameIdentExpr(l, oldName, newName), renameIdentExpr(r, oldName, newName), neg));
					case TEInstanceOf(l, r):
						EExt(TEInstanceOf(renameIdentExpr(l, oldName, newName), renameIdentExpr(r, oldName, newName)));
					case TEOptionalChain(recv, mem):
						EExt(TEOptionalChain(renameIdentExpr(recv, oldName, newName), mem));
					case TERuntimeHelperCall(k, args):
						EExt(TERuntimeHelperCall(k, [for (a in args) renameIdentExpr(a, oldName, newName)]));
					case TETemplateLit(parts, args):
						EExt(TETemplateLit(parts, [for (a in args) renameIdentExpr(a, oldName, newName)]));
				}
			case _:
				e.kind;
		};
		return {kind: nk, ty: e.ty, span: e.span};
	}

	static function stmtsShadowName(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		name:String
	):Bool {
		for (s in stmts) {
			switch (s) {
				case SLocal(n, _, _, _, _) if (n == name):
					return true;
				case SExt(TSConstDestruct(names, _)) if (names.indexOf(name) >= 0):
					return true;
				case _:
			}
		}
		return false;
	}

	static function renameIdentStmts(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		oldName:String,
		newName:String
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		var out:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var shadowed = false;
		for (s in stmts) {
			if (shadowed) {
				out.push(s);
				continue;
			}
			out.push(renameIdentStmt(s, oldName, newName));
			switch (s) {
				case SLocal(n, _, _, _, _) if (n == oldName):
					shadowed = true;
				case SExt(TSConstDestruct(names, _)) if (names.indexOf(oldName) >= 0):
					shadowed = true;
				case _:
			}
		}
		return out;
	}

	static function renameIdentStmt(
		s:TStmt<TsStmtExt, TsExprExt, TsTyExt>,
		oldName:String,
		newName:String
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
		return switch (s) {
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init != null ? renameIdentExpr(init, oldName, newName) : null, sp);
			case SAssign(t, op, v, sp):
				SAssign(renameIdentExpr(t, oldName, newName), op, renameIdentExpr(v, oldName, newName), sp);
			case SExpr(e, sp):
				SExpr(renameIdentExpr(e, oldName, newName), sp);
			case SReturn(e, sp):
				SReturn(e != null ? renameIdentExpr(e, oldName, newName) : null, sp);
			case SThrow(e, sp):
				SThrow(renameIdentExpr(e, oldName, newName), sp);
			case SIf(c, tb, eb, sp):
				SIf(
					renameIdentExpr(c, oldName, newName),
					renameIdentStmts(tb, oldName, newName),
					eb != null ? renameIdentStmts(eb, oldName, newName) : null,
					sp
				);
			case SWhile(c, b, sp):
				SWhile(renameIdentExpr(c, oldName, newName), renameIdentStmts(b, oldName, newName), sp);
			case SDoWhile(b, c, sp):
				SDoWhile(renameIdentStmts(b, oldName, newName), renameIdentExpr(c, oldName, newName), sp);
			case SForIter(n, it, b, sp):
				SForIter(n, renameIdentExpr(it, oldName, newName), n == oldName ? b : renameIdentStmts(b, oldName, newName), sp);
			case SForRange(n, st, en, inc, b, sp):
				SForRange(
					n,
					renameIdentExpr(st, oldName, newName),
					renameIdentExpr(en, oldName, newName),
					inc,
					n == oldName ? b : renameIdentStmts(b, oldName, newName),
					sp
				);
			case SBlock(b, sp):
				SBlock(renameIdentStmts(b, oldName, newName), sp);
			case STryCatch(tb, en, et, cb, fb, sp):
				STryCatch(
					renameIdentStmts(tb, oldName, newName),
					en,
					et,
					en == oldName ? cb : renameIdentStmts(cb, oldName, newName),
					fb != null ? renameIdentStmts(fb, oldName, newName) : null,
					sp
				);
			case SSwitch(subj, arms, def, sp):
				var na:Array<TSwitchArm<TsStmtExt, TsExprExt, TsTyExt>> = [
					for (a in arms) {
						pattern: a.pattern,
						guard: a.guard != null ? renameIdentExpr(a.guard, oldName, newName) : null,
						body: renameIdentStmts(a.body, oldName, newName)
					}
				];
				SSwitch(renameIdentExpr(subj, oldName, newName), na, def != null ? renameIdentStmts(def, oldName, newName) : null, sp);
			case SExt(TSConstDestruct(names, init)):
				SExt(TSConstDestruct(names, renameIdentExpr(init, oldName, newName)));
			case SExt(TSTaggedUnionSwitch(subj, tf, cases, def)):
				var nc = [for (c in cases) {tag: c.tag, body: renameIdentStmts(c.body, oldName, newName)}];
				SExt(TSTaggedUnionSwitch(renameIdentExpr(subj, oldName, newName), tf, nc, def != null ? renameIdentStmts(def, oldName, newName) : null));
			case SExt(TSForOf(n, it, b)):
				SExt(TSForOf(n, renameIdentExpr(it, oldName, newName), n == oldName ? b : renameIdentStmts(b, oldName, newName)));
			case SExt(TSStringBufReturnThread(vns, callE)):
				SExt(TSStringBufReturnThread(vns, renameIdentExpr(callE, oldName, newName)));
			case SExt(TSLabeledLoop(lbl, lp)):
				SExt(TSLabeledLoop(lbl, renameIdentStmt(lp, oldName, newName)));
			case SExt(TSLabeledBreak(_)):
				s;
			case SBreak(_) | SContinue(_) | SComment(_):
				s;
		};
	}

	static function tryHoistResultPropBlock(
		e:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		hoisted:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>
	):Null<TExpr<TsStmtExt, TsExprExt, TsTyExt>> {
		var kind = switch (e.kind) {
			case EBlockExpr(outerStmts, tail) if (tail != null):
				switch (tail.kind) {
					case EBlockExpr(tailStmts, null):
						var combined:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
						for (os in outerStmts) combined.push(os);
						for (ts in tailStmts) combined.push(ts);
						EBlockExpr(combined, null);
					case _: e.kind;
				}
			case _: e.kind;
		};
		return switch (kind) {
			case EBlockExpr(stmts, resultExpr) if (resultExpr != null && stmts.length >= 2):
				var sLen = stmts.length;
				switch (stmts[sLen - 1]) {
					case SIf(cond, thenStmts, elseStmts, ifSpan) if (elseStmts != null && elseStmts.length >= 2):
						var swVar = switch (cond.kind) {
							case EField(recv, "ok"):
								switch (recv.kind) {
									case EIdent(cn): cn;
									case _: null;
								}
							case _: null;
						};
						if (swVar == null) return null;
						var eLen = elseStmts.length;
						var errDecl = switch (elseStmts[eLen - 2]) {
							case SLocal(ev, ety, _, errExtract, esp) if (errExtract != null):
								switch (elseStmts[eLen - 1]) {
									case SReturn(er, ersp) if (er != null && isErrReturnObject(er)):
										{v: ev, ty: ety, ex: errExtract, sp: esp, ret: er, retSp: ersp};
									case _: null;
								}
							case _: null;
						};
						if (errDecl == null) return null;
						var ppi = 0;
						while (ppi < sLen - 1) {
							hoisted.push(hoistResultPropFromStmt(stmts[ppi], hoisted));
							ppi = ppi + 1;
						}
						var notCond:TExpr<TsStmtExt, TsExprExt, TsTyExt> = {
							kind: EUnary(TUNot, cond),
							ty: CoreAst.boolType(),
							span: ifSpan
						};
						var uniqueErrName = StringTools.startsWith(errDecl.v, "__boring_err_") ? errDecl.v + swVar : errDecl.v;
						var errBody:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
						var epi = 0;
						while (epi < eLen - 2) {
							errBody.push(elseStmts[epi]);
							epi = epi + 1;
						}
						errBody.push(SLocal(uniqueErrName, errDecl.ty, TMConst, errDecl.ex, errDecl.sp));
						var newErrRet = uniqueErrName != errDecl.v
							? renameIdentExpr(errDecl.ret, errDecl.v, uniqueErrName)
							: errDecl.ret;
						errBody.push(SReturn(newErrRet, errDecl.retSp));
						hoisted.push(SIf(notCond, errBody, null, ifSpan));
						for (ts in thenStmts) {
							hoisted.push(ts);
						}
						hoistResultPropFromExpr(resultExpr, hoisted);
					case _: null;
				}
			case EBlockExpr(stmts, null) if (stmts.length >= 2):
				var sLen = stmts.length;
				switch (stmts[sLen - 2]) {
					case SLocal(swVar, swTy, _, initExpr, swSpan) if (initExpr != null):
						switch (stmts[sLen - 1]) {
							case SIf(cond, thenStmts, elseStmts, ifSpan)
								if (thenStmts.length >= 2 && elseStmts != null && elseStmts.length >= 2):
								var condMatches = switch (cond.kind) {
									case EField(recv, "ok"):
										switch (recv.kind) {
											case EIdent(cn): cn == swVar;
											case _: false;
										}
									case _: false;
								};
								if (!condMatches) return null;
								var tLen = thenStmts.length;
								var okInfo = switch (thenStmts[tLen - 2]) {
									case SLocal(okVar, okTy, _, okExtract, okSpan) if (okExtract != null):
										var retOk = switch (thenStmts[tLen - 1]) {
											case SReturn(re, _) if (re != null):
												switch (re.kind) {
													case EIdent(rn): rn == okVar;
													case _: false;
												}
											case _: false;
										};
										retOk ? {v: okVar, ty: okTy, ex: okExtract, sp: okSpan} : null;
									case _: null;
								};
								if (okInfo == null) return null;
								var eLen = elseStmts.length;
								var errDecl = switch (elseStmts[eLen - 2]) {
									case SLocal(ev, ety, _, errExtract, esp) if (errExtract != null):
										switch (elseStmts[eLen - 1]) {
											case SReturn(er, ersp) if (er != null && isErrReturnObject(er)):
												{v: ev, ty: ety, ex: errExtract, sp: esp, ret: er, retSp: ersp};
											case _: null;
										}
									case _: null;
								};
								if (errDecl == null) return null;
								var ppi = 0;
								while (ppi < sLen - 2) {
									hoisted.push(hoistResultPropFromStmt(stmts[ppi], hoisted));
									ppi = ppi + 1;
								}
								var newInit = hoistResultPropFromExpr(initExpr, hoisted);
								hoisted.push(SLocal(swVar, swTy, TMConst, newInit, swSpan));
								var notCond:TExpr<TsStmtExt, TsExprExt, TsTyExt> = {
									kind: EUnary(TUNot, cond),
									ty: CoreAst.boolType(),
									span: ifSpan
								};
								var uniqueErrName = StringTools.startsWith(errDecl.v, "__boring_err_") ? errDecl.v + swVar : errDecl.v;
								var errBody:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
								var epi = 0;
								while (epi < eLen - 2) {
									errBody.push(elseStmts[epi]);
									epi = epi + 1;
								}
								errBody.push(SLocal(uniqueErrName, errDecl.ty, TMConst, errDecl.ex, errDecl.sp));
								var newErrRet = uniqueErrName != errDecl.v
									? renameIdentExpr(errDecl.ret, errDecl.v, uniqueErrName)
									: errDecl.ret;
								errBody.push(SReturn(newErrRet, errDecl.retSp));
								hoisted.push(SIf(notCond, errBody, null, ifSpan));
								var tpi = 0;
								while (tpi < tLen - 2) {
									hoisted.push(thenStmts[tpi]);
									tpi = tpi + 1;
								}
								var uniqueOkName = StringTools.startsWith(okInfo.v, "__boring_ok_") ? okInfo.v + swVar : okInfo.v;
								hoisted.push(SLocal(uniqueOkName, okInfo.ty, TMConst, okInfo.ex, okInfo.sp));
								{
									kind: EIdent(uniqueOkName),
									ty: okInfo.ty != null ? okInfo.ty : e.ty,
									span: e.span
								};
							case _: null;
						}
					case SIf(cond, thenStmts, elseStmts, ifSpan)
						if (sLen >= 3 && elseStmts != null && elseStmts.length >= 2):
						switch (stmts[sLen - 1]) {
							case SReturn(finalExpr, _) if (finalExpr != null):
								var swVar = switch (cond.kind) {
									case EField(recv, "ok"):
										switch (recv.kind) {
											case EIdent(cn): cn;
											case _: null;
										}
									case _: null;
								};
								if (swVar == null) return null;
								var eLen = elseStmts.length;
								var errDecl = switch (elseStmts[eLen - 2]) {
									case SLocal(ev, ety, _, errExtract, esp) if (errExtract != null):
										switch (elseStmts[eLen - 1]) {
											case SReturn(er, ersp) if (er != null && isErrReturnObject(er)):
												{v: ev, ty: ety, ex: errExtract, sp: esp, ret: er, retSp: ersp};
											case _: null;
										}
									case _: null;
								};
								if (errDecl == null) return null;
								var ppi = 0;
								while (ppi < sLen - 2) {
									hoisted.push(hoistResultPropFromStmt(stmts[ppi], hoisted));
									ppi = ppi + 1;
								}
								var notCond:TExpr<TsStmtExt, TsExprExt, TsTyExt> = {
									kind: EUnary(TUNot, cond),
									ty: CoreAst.boolType(),
									span: ifSpan
								};
								var uniqueErrName = StringTools.startsWith(errDecl.v, "__boring_err_") ? errDecl.v + swVar : errDecl.v;
								var errBody:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
								var epi = 0;
								while (epi < eLen - 2) {
									errBody.push(elseStmts[epi]);
									epi = epi + 1;
								}
								errBody.push(SLocal(uniqueErrName, errDecl.ty, TMConst, errDecl.ex, errDecl.sp));
								var newErrRet = uniqueErrName != errDecl.v
									? renameIdentExpr(errDecl.ret, errDecl.v, uniqueErrName)
									: errDecl.ret;
								errBody.push(SReturn(newErrRet, errDecl.retSp));
								hoisted.push(SIf(notCond, errBody, null, ifSpan));
								for (ts in thenStmts) {
									hoisted.push(ts);
								}
								finalExpr;
							case _: null;
						}
					case _: null;
				}
			case _: null;
		};
	}

	static function hoistResultPropFromStmt(
		stmt:TStmt<TsStmtExt, TsExprExt, TsTyExt>,
		hoisted:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
		return switch (stmt) {
			case SLocal(n, ty, mut, init, sp):
				SLocal(n, ty, mut, init != null ? hoistResultPropFromExpr(init, hoisted) : null, sp);
			case SAssign(target, op, value, sp):
				SAssign(hoistResultPropFromExpr(target, hoisted), op, hoistResultPropFromExpr(value, hoisted), sp);
			case SReturn(value, sp):
				SReturn(value != null ? hoistResultPropFromExpr(value, hoisted) : null, sp);
			case SExpr(e, sp):
				SExpr(hoistResultPropFromExpr(e, hoisted), sp);
			case SIf(cond, thenB, elseB, sp):
				SIf(hoistResultPropFromExpr(cond, hoisted), thenB, elseB, sp);
			case SSwitch(subj, arms, def, sp):
				SSwitch(hoistResultPropFromExpr(subj, hoisted), arms, def, sp);
			case SThrow(e, sp):
				SThrow(hoistResultPropFromExpr(e, hoisted), sp);
			case _:
				stmt;
		};
	}

	static function hoistResultPropFromExpr(
		expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		hoisted:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		var matched = tryHoistResultPropBlock(expr, hoisted);
		if (matched != null) {
			return matched;
		}
		var newKind:TExprKind<TsStmtExt, TsExprExt, TsTyExt> = switch (expr.kind) {
			case ECall(target, args):
				var nt = switch (target) {
					case TCTMethod(recv, m): TCTMethod(hoistResultPropFromExpr(recv, hoisted), m);
					case TCTClosure(c): TCTClosure(hoistResultPropFromExpr(c, hoisted));
					case _: target;
				};
				var na:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (a in args) na.push(hoistResultPropFromExpr(a, hoisted));
				ECall(nt, na);
			case EArrayLit(elems):
				var ne:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (el in elems) ne.push(hoistResultPropFromExpr(el, hoisted));
				EArrayLit(ne);
			case ERecordLit(typeName, fields):
				var nf:Array<{name:String, value:TExpr<TsStmtExt, TsExprExt, TsTyExt>}> = [];
				for (f in fields) nf.push({name: f.name, value: hoistResultPropFromExpr(f.value, hoisted)});
				ERecordLit(typeName, nf);
			case ETupleLit(elems):
				var ne:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (el in elems) ne.push(hoistResultPropFromExpr(el, hoisted));
				ETupleLit(ne);
			case EField(recv, fname):
				EField(hoistResultPropFromExpr(recv, hoisted), fname);
			case EIndex(recv, idx):
				EIndex(hoistResultPropFromExpr(recv, hoisted), hoistResultPropFromExpr(idx, hoisted));
			case EBinary(op, l, r):
				switch (op) {
					case TBBoolAnd | TBBoolOr:
						var newL = hoistResultPropFromExpr(l, hoisted);
						var rHoisted:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
						var newR = hoistResultPropFromExpr(r, rHoisted);
						if (rHoisted.length == 0) {
							EBinary(op, newL, newR);
						} else {
							var scVar = "_sc" + swTempCounter;
							swTempCounter = swTempCounter + 1;
							hoisted.push(SLocal(scVar, CoreAst.boolType(), TMVar, newL, expr.span));
							var scIdent:TExpr<TsStmtExt, TsExprExt, TsTyExt> = {
								kind: EIdent(scVar),
								ty: CoreAst.boolType(),
								span: expr.span
							};
							var guardCond:TExpr<TsStmtExt, TsExprExt, TsTyExt> = op == TBBoolAnd
								? scIdent
								: {kind: EUnary(TUNot, scIdent), ty: CoreAst.boolType(), span: expr.span};
							var thenBody:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
							for (hs in rHoisted) thenBody.push(hs);
							thenBody.push(SAssign(scIdent, null, newR, expr.span));
							hoisted.push(SIf(guardCond, thenBody, null, expr.span));
							EIdent(scVar);
						}
					case _:
						EBinary(op, hoistResultPropFromExpr(l, hoisted), hoistResultPropFromExpr(r, hoisted));
				}
			case EUnary(op, inner):
				EUnary(op, hoistResultPropFromExpr(inner, hoisted));
			case ECast(inner, ty, ck):
				ECast(hoistResultPropFromExpr(inner, hoisted), ty, ck);
			case ECond(cond, t, el):
				var newCond = hoistResultPropFromExpr(cond, hoisted);
				var tHoisted:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
				var newT = hoistResultPropFromExpr(t, tHoisted);
				var eHoisted:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
				var newE = hoistResultPropFromExpr(el, eHoisted);
				if (tHoisted.length == 0 && eHoisted.length == 0) {
					ECond(newCond, newT, newE);
				} else {
					var scVar = "_sc" + swTempCounter;
					swTempCounter = swTempCounter + 1;
					hoisted.push(SLocal(scVar, expr.ty, TMVar, null, expr.span));
					var scIdent:TExpr<TsStmtExt, TsExprExt, TsTyExt> = {kind: EIdent(scVar), ty: expr.ty, span: expr.span};
					var tBody:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
					for (hs in tHoisted) tBody.push(hs);
					tBody.push(SAssign(scIdent, null, newT, expr.span));
					var eBody:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
					for (hs in eHoisted) eBody.push(hs);
					eBody.push(SAssign(scIdent, null, newE, expr.span));
					hoisted.push(SIf(newCond, tBody, eBody, expr.span));
					EIdent(scVar);
				}
			case EExt(ext):
				switch (ext) {
					case TENonNullAssert(inner):
						EExt(TENonNullAssert(hoistResultPropFromExpr(inner, hoisted)));
					case TETypeof(inner):
						EExt(TETypeof(hoistResultPropFromExpr(inner, hoisted)));
					case TEOptionalChain(recv, member):
						EExt(TEOptionalChain(hoistResultPropFromExpr(recv, hoisted), member));
					case TENullishCoalesce(l, r):
						EExt(TENullishCoalesce(hoistResultPropFromExpr(l, hoisted), hoistResultPropFromExpr(r, hoisted)));
					case TETemplateLit(parts, exprs):
						var ne:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
						for (ex in exprs) ne.push(hoistResultPropFromExpr(ex, hoisted));
						EExt(TETemplateLit(parts, ne));
					case TEInlineObjectLit(fields):
						var nf:Array<{name:String, value:TExpr<TsStmtExt, TsExprExt, TsTyExt>, isShorthand:Bool}> = [];
						for (f in fields) nf.push({name: f.name, value: hoistResultPropFromExpr(f.value, hoisted), isShorthand: f.isShorthand});
						EExt(TEInlineObjectLit(nf));
					case TERuntimeHelperCall(k, args):
						var na:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
						for (a in args) na.push(hoistResultPropFromExpr(a, hoisted));
						EExt(TERuntimeHelperCall(k, na));
					case TEStrictEq(l, r, neg):
						EExt(TEStrictEq(hoistResultPropFromExpr(l, hoisted), hoistResultPropFromExpr(r, hoisted), neg));
					case TERelNullEq(inner, neg):
						EExt(TERelNullEq(hoistResultPropFromExpr(inner, hoisted), neg));
					case TEMathFround(inner):
						EExt(TEMathFround(hoistResultPropFromExpr(inner, hoisted)));
					case TEIncDec(operand, isInc, isPostfix):
						EExt(TEIncDec(hoistResultPropFromExpr(operand, hoisted), isInc, isPostfix));
					case TEInstanceOf(l, r):
						EExt(TEInstanceOf(hoistResultPropFromExpr(l, hoisted), hoistResultPropFromExpr(r, hoisted)));
					case _:
						expr.kind;
				}
			case EBlockExpr(stmts, tail):
				var combined:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
				var anyHoisted = false;
				for (s in stmts) {
					var sHoisted:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
					var ns = hoistResultPropFromStmt(s, sHoisted);
					if (sHoisted.length > 0) {
						anyHoisted = true;
						for (hs in sHoisted) combined.push(hs);
					}
					combined.push(ns);
				}
				var tailHoisted:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
				var newTail = tail != null ? hoistResultPropFromExpr(tail, tailHoisted) : null;
				if (tailHoisted.length > 0) {
					anyHoisted = true;
					for (hs in tailHoisted) combined.push(hs);
				}
				if (anyHoisted && newTail != null) {
					var renames = new haxe.ds.StringMap<String>();
					var hasRenames = false;
					var ci = 0;
					while (ci < combined.length) {
						switch (combined[ci]) {
							case SLocal(n, ty, mut, init, sp):
								var newInit = (init != null && hasRenames) ? renameIdentMapInExpr(init, renames) : init;
								var fresh = n + "__rp_blk_" + Std.string(swTempCounter);
								swTempCounter = swTempCounter + 1;
								combined[ci] = SLocal(fresh, ty, mut, newInit, sp);
								renames.set(n, fresh);
								hasRenames = true;
							case SExt(TSConstDestruct(names, init)):
								var newInit = hasRenames ? renameIdentMapInExpr(init, renames) : init;
								var freshNames:Array<String> = [];
								for (n in names) {
									var fresh = n + "__rp_blk_" + Std.string(swTempCounter);
									swTempCounter = swTempCounter + 1;
									freshNames.push(fresh);
									renames.set(n, fresh);
									hasRenames = true;
								}
								combined[ci] = SExt(TSConstDestruct(freshNames, newInit));
							case _:
								if (hasRenames) {
									combined[ci] = renameIdentMapInStmt(combined[ci], renames);
								}
						}
						ci = ci + 1;
					}
					var finalTail = hasRenames ? renameIdentMapInExpr(newTail, renames) : newTail;
					for (cs in combined) hoisted.push(cs);
					return finalTail;
				}
				EBlockExpr(combined, newTail);
			case _:
				expr.kind;
		};
		return {kind: newKind, ty: expr.ty, span: expr.span};
	}

	static function findMapBuilderPutTypes(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		startIdx:Int,
		varName:String
	):Null<{kTy:TType<TsTyExt>, vTy:TType<TsTyExt>}> {
		var i = startIdx;
		while (i < stmts.length) {
			var found = findMapBuilderPutInStmt(stmts[i], varName);
			if (found != null) {
				return found;
			}
			i = i + 1;
		}
		return null;
	}

	static function isConcreteType(ty:TType<TsTyExt>):Bool {
		return switch (ty) {
			case TTyExt(TTUnknown) | TTyScalar(TSVoid) | TTyExt(TTVoid) | TTyParam(_): false;
			case TTyArray(inner, _): isConcreteType(inner);
			case TTyNullable(inner): isConcreteType(inner);
			case _: true;
		};
	}

	static function findMapBuilderPutInStmt(
		stmt:TStmt<TsStmtExt, TsExprExt, TsTyExt>,
		varName:String
	):Null<{kTy:TType<TsTyExt>, vTy:TType<TsTyExt>}> {
		return switch (stmt) {
			case SExpr(e, _):
				switch (e.kind) {
					case ECall(TCTMethod(recv, "put"), args) if (args.length == 2):
						var matches = switch (recv.kind) {
							case EIdent(n): n == varName;
							case _: false;
						};
						if (matches && isConcreteType(args[0].ty) && isConcreteType(args[1].ty)) {
							{kTy: args[0].ty, vTy: args[1].ty};
						} else {
							null;
						}
					case _: null;
				}
			case SWhile(_, body, _) | SDoWhile(body, _, _):
				findMapBuilderPutTypes(body, 0, varName);
			case SIf(_, thenB, elseB, _):
				var f = findMapBuilderPutTypes(thenB, 0, varName);
				if (f != null) f else (elseB != null ? findMapBuilderPutTypes(elseB, 0, varName) : null);
			case SBlock(body, _):
				findMapBuilderPutTypes(body, 0, varName);
			case _:
				null;
		};
	}

	static function optStmtList(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		var out:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var guardedNonEmptyArrays:Array<String> = [];
		var nullableRecordFields:Array<{v:String, f:String}> = [];
		var si = 0;
		while (si < stmts.length) {
			var s = stmts[si];
			var opted = optStmt(s);
			var hoisted:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
			opted = hoistResultPropFromStmt(opted, hoisted);
			for (hs in hoisted) {
				out.push(hs);
			}
			if (guardedNonEmptyArrays.length > 0) {
				opted = narrowPopInStmts([opted], guardedNonEmptyArrays)[0];
			}
			switch (opted) {
				case SLocal(mbName, mbTy, mbMut, mbInit, mbSp) if (mbTy == null && mbInit != null):
					switch (mbInit.kind) {
						case ECall(TCTFreeFunc("mapBuilder", null), mbArgs):
							var kv = findMapBuilderPutTypes(stmts, si + 1, mbName);
							if (kv != null) {
								var typedCallName = "mapBuilder<" + brbr.targets.ts.ast.TsPrinterType.printType(kv.kTy) + ", " + brbr.targets.ts.ast.TsPrinterType.printType(kv.vTy) + ">";
								var newInit:TExpr<TsStmtExt, TsExprExt, TsTyExt> = {
									kind: ECall(TCTFreeFunc(typedCallName, null), mbArgs),
									ty: mbInit.ty,
									span: mbInit.span
								};
								opted = SLocal(mbName, null, mbMut, newInit, mbSp);
							}
						case _:
					}
				case _:
			}
			si = si + 1;
			switch (opted) {
				case SLocal(n, ty, mut, init, sp) if (init != null):
					if (ty != null) {
						switch (ty) {
							case TTyExt(TTRecordType(fields)):
								for (fld in fields) {
									switch (fld.ty) {
										case TTyNullable(_):
											nullableRecordFields.push({v: n, f: fld.name});
										case _:
									}
								}
							case _:
						}
					}
					var popMatch = matchPopNullish(init);
					if (popMatch != null && guardedNonEmptyArrays.indexOf(popMatch.arrName) >= 0) {
						var unwrapped = unwrapNullable(ty);
						var nnInit:TExpr<TsStmtExt, TsExprExt, TsTyExt> = {kind: EExt(TENonNullAssert(popMatch.popCall)), ty: unwrapped != null ? unwrapped : init.ty, span: init.span};
						out.push(SLocal(n, unwrapped, mut, nnInit, sp));
					} else {
						switch (init.kind) {
							case ECond(cond, thenE, elseE):
								var isElseNull = tExprCanBeNull(elseE);
								var isThenNN = switch (thenE.kind) { case EExt(TENonNullAssert(_)): true; case _: false; };
								var posArr = isArrLengthPosCond(cond);
								var thenPop = matchPopNullish(thenE);
								if (posArr != null && thenPop != null && thenPop.arrName == posArr && !isElseNull) {
									var unwrapped = unwrapNullable(ty);
									var nnThen:TExpr<TsStmtExt, TsExprExt, TsTyExt> = {kind: EExt(TENonNullAssert(thenPop.popCall)), ty: unwrapped != null ? unwrapped : thenE.ty, span: thenE.span};
									var newCond:TExpr<TsStmtExt, TsExprExt, TsTyExt> = {kind: ECond(cond, nnThen, elseE), ty: unwrapped != null ? unwrapped : init.ty, span: init.span};
									out.push(SLocal(n, unwrapped, mut, newCond, sp));
								} else if (isThenNN && !isElseNull) {
									var unwrapped = unwrapNullable(ty);
									out.push(SLocal(n, unwrapped, mut, init, sp));
								} else {
									out.push(opted);
								}
							case _:
								out.push(opted);
						}
					}
				case SExt(TSTaggedUnionSwitch(subj, tagField, cases, def)) if (isCallExpr(subj)):
					var tmpName = "_sw" + Std.string(swTempCounter);
					swTempCounter = swTempCounter + 1;
					var tmpIdent:TExpr<TsStmtExt, TsExprExt, TsTyExt> = {kind: EIdent(tmpName), ty: subj.ty, span: subj.span};
					out.push(SLocal(tmpName, null, TMConst, subj, subj.span));
					var newCases:Array<{tag:String, body:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>}> = [];
					for (c in cases) {
						newCases.push({tag: c.tag, body: replaceInArmLeadingLocals(c.body, subj, tmpIdent)});
					}
					var newDef = def == null ? null : replaceInArmLeadingLocals(def, subj, tmpIdent);
					out.push(SExt(TSTaggedUnionSwitch(tmpIdent, tagField, newCases, newDef)));
				case SExt(TSTaggedUnionSwitch(subj, tagField, cases, def)):
					var narrowed = false;
					switch (subj.kind) {
						case EField(base, prop):
							switch (base.kind) {
								case EField({kind: EIdent(vName)}, fName):
									var isNullable = (base.ty != null && switch (base.ty) {
										case TTyNullable(_): true;
										case _: false;
									});
									if (!isNullable) {
										for (nf in nullableRecordFields) {
											if (nf.v == vName && nf.f == fName) {
												isNullable = true;
												break;
											}
										}
									}
									if (isNullable) {
										var nnBase:TExpr<TsStmtExt, TsExprExt, TsTyExt> = {kind: EExt(TENonNullAssert(base)), ty: unwrapNullable(base.ty), span: base.span};
										var newSubj:TExpr<TsStmtExt, TsExprExt, TsTyExt> = {kind: EField(nnBase, prop), ty: subj.ty, span: subj.span};
										var newCases:Array<{tag:String, body:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>}> = [];
										for (c in cases) {
											newCases.push({tag: c.tag, body: narrowFieldInStmts(c.body, vName, fName)});
										}
										var newDef = def == null ? null : narrowFieldInStmts(def, vName, fName);
										out.push(SExt(TSTaggedUnionSwitch(newSubj, tagField, newCases, newDef)));
										narrowed = true;
									}
								case _:
							}
						case _:
					}
					if (!narrowed) out.push(opted);
				case SSwitch(subjExpr, arms, def, sp):
					var callSubj:Null<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = switch (subjExpr.kind) {
						case EField(inner, "tag") if (isCallExpr(inner)): inner;
						case _: null;
					};
					if (callSubj != null) {
						var tmpName = "_sw" + Std.string(swTempCounter);
						swTempCounter = swTempCounter + 1;
						var tmpIdent:TExpr<TsStmtExt, TsExprExt, TsTyExt> = {kind: EIdent(tmpName), ty: callSubj.ty, span: callSubj.span};
						var newSubj:TExpr<TsStmtExt, TsExprExt, TsTyExt> = {kind: EField(tmpIdent, "tag"), ty: subjExpr.ty, span: subjExpr.span};
						out.push(SLocal(tmpName, null, TMConst, callSubj, callSubj.span));
						var newArms:Array<TSwitchArm<TsStmtExt, TsExprExt, TsTyExt>> = [];
						for (a in arms) {
							newArms.push({pattern: a.pattern, guard: a.guard, body: replaceInArmLeadingLocals(a.body, callSubj, tmpIdent)});
						}
						var newDef = def == null ? null : replaceInArmLeadingLocals(def, callSubj, tmpIdent);
						out.push(SSwitch(newSubj, newArms, newDef, sp));
					} else {
						var narrowedSw = false;
						switch (subjExpr.kind) {
							case EField({kind: EField(base, prop)}, "tag"):
								switch (base.kind) {
									case EField({kind: EIdent(vName)}, fName):
										var isNullable = (base.ty != null && switch (base.ty) {
											case TTyNullable(_): true;
											case _: false;
										});
										if (!isNullable) {
											for (nf in nullableRecordFields) {
												if (nf.v == vName && nf.f == fName) {
													isNullable = true;
													break;
												}
											}
										}
										if (isNullable) {
											var nnBase:TExpr<TsStmtExt, TsExprExt, TsTyExt> = {kind: EExt(TENonNullAssert(base)), ty: unwrapNullable(base.ty), span: base.span};
											var newInner:TExpr<TsStmtExt, TsExprExt, TsTyExt> = {kind: EField(nnBase, prop), ty: base.ty, span: subjExpr.span};
											var newSubj:TExpr<TsStmtExt, TsExprExt, TsTyExt> = {kind: EField(newInner, "tag"), ty: subjExpr.ty, span: subjExpr.span};
											var newArms:Array<TSwitchArm<TsStmtExt, TsExprExt, TsTyExt>> = [];
											for (a in arms) {
												newArms.push({pattern: a.pattern, guard: a.guard, body: narrowFieldInStmts(a.body, vName, fName)});
											}
											var newDef = def == null ? null : narrowFieldInStmts(def, vName, fName);
											out.push(SSwitch(newSubj, newArms, newDef, sp));
											narrowedSw = true;
										}
									case _:
								}
							case _:
						}
						if (!narrowedSw) out.push(opted);
					}
				case SIf(cond, t, e, sp):
					var callSubj:Null<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = switch (cond.kind) {
						case EField(inner, "ok") if (isCallExpr(inner)): inner;
						case _: null;
					};
					if (callSubj != null) {
						var tmpName = "_sw" + Std.string(swTempCounter);
						swTempCounter = swTempCounter + 1;
						var tmpIdent:TExpr<TsStmtExt, TsExprExt, TsTyExt> = {kind: EIdent(tmpName), ty: callSubj.ty, span: callSubj.span};
						var newCond:TExpr<TsStmtExt, TsExprExt, TsTyExt> = {kind: EField(tmpIdent, "ok"), ty: cond.ty, span: cond.span};
						out.push(SLocal(tmpName, null, TMConst, callSubj, callSubj.span));
						var newThen = replaceInArmLeadingLocals(t, callSubj, tmpIdent);
						var newElse = e == null ? null : replaceInArmLeadingLocals(e, callSubj, tmpIdent);
						out.push(SIf(newCond, newThen, newElse, sp));
					} else {
						var guards:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
						collectNonNullGuards(cond, guards);
						var narrowedThen = guards.length > 0 ? applyNonNullGuards(t, guards) : t;
						out.push(SIf(cond, narrowedThen, e, sp));
						if (e == null && alwaysTerminates(t)) {
							var guardedArr = isArrLengthEmptyGuard(cond);
							if (guardedArr != null && guardedNonEmptyArrays.indexOf(guardedArr) < 0) {
								guardedNonEmptyArrays.push(guardedArr);
							}
						}
					}
				case _:
					out.push(opted);
			}
			if (guardedNonEmptyArrays.length > 0) {
				invalidateGuardedArraysInStmt(opted, guardedNonEmptyArrays);
			}
		}
		return out;
	}

	static function invalidateGuardedArraysInStmt(
		stmt:TStmt<TsStmtExt, TsExprExt, TsTyExt>,
		guarded:Array<String>
	):Void {
		switch (stmt) {
			case SLocal(_, _, _, init, _) if (init != null):
				invalidateGuardedArraysInExpr(init, guarded);
			case SAssign(target, _, value, _):
				switch (target.kind) {
					case EIdent(n):
						guarded.remove(n);
					case _:
				}
				invalidateGuardedArraysInExpr(target, guarded);
				invalidateGuardedArraysInExpr(value, guarded);
			case SExpr(e, _):
				invalidateGuardedArraysInExpr(e, guarded);
			case SReturn(e, _) if (e != null):
				invalidateGuardedArraysInExpr(e, guarded);
			case SThrow(e, _):
				invalidateGuardedArraysInExpr(e, guarded);
			case SIf(c, tb, eb, _):
				invalidateGuardedArraysInExpr(c, guarded);
				for (st in tb) invalidateGuardedArraysInStmt(st, guarded);
				if (eb != null) for (st in eb) invalidateGuardedArraysInStmt(st, guarded);
			case SWhile(c, b, _):
				invalidateGuardedArraysInExpr(c, guarded);
				for (st in b) invalidateGuardedArraysInStmt(st, guarded);
			case SDoWhile(b, c, _):
				for (st in b) invalidateGuardedArraysInStmt(st, guarded);
				invalidateGuardedArraysInExpr(c, guarded);
			case SForIter(_, it, b, _):
				invalidateGuardedArraysInExpr(it, guarded);
				for (st in b) invalidateGuardedArraysInStmt(st, guarded);
			case SForRange(_, st, en, _, b, _):
				invalidateGuardedArraysInExpr(st, guarded);
				invalidateGuardedArraysInExpr(en, guarded);
				for (s2 in b) invalidateGuardedArraysInStmt(s2, guarded);
			case SBlock(b, _):
				for (st in b) invalidateGuardedArraysInStmt(st, guarded);
			case STryCatch(tb, _, _, cb, fb, _):
				for (st in tb) invalidateGuardedArraysInStmt(st, guarded);
				for (st in cb) invalidateGuardedArraysInStmt(st, guarded);
				if (fb != null) for (st in fb) invalidateGuardedArraysInStmt(st, guarded);
			case SSwitch(subj, arms, def, _):
				invalidateGuardedArraysInExpr(subj, guarded);
				for (a in arms) {
					if (a.guard != null) invalidateGuardedArraysInExpr(a.guard, guarded);
					for (st in a.body) invalidateGuardedArraysInStmt(st, guarded);
				}
				if (def != null) for (st in def) invalidateGuardedArraysInStmt(st, guarded);
			case SExt(TSConstDestruct(_, init)):
				invalidateGuardedArraysInExpr(init, guarded);
			case SExt(TSTaggedUnionSwitch(subj, _, cases, def)):
				invalidateGuardedArraysInExpr(subj, guarded);
				for (c in cases) for (st in c.body) invalidateGuardedArraysInStmt(st, guarded);
				if (def != null) for (st in def) invalidateGuardedArraysInStmt(st, guarded);
			case SExt(TSForOf(_, it, b)):
				invalidateGuardedArraysInExpr(it, guarded);
				for (st in b) invalidateGuardedArraysInStmt(st, guarded);
			case SExt(TSStringBufReturnThread(_, callE)):
				invalidateGuardedArraysInExpr(callE, guarded);
			case SExt(TSLabeledLoop(_, lp)):
				invalidateGuardedArraysInStmt(lp, guarded);
			case _:
		}
	}

	static function invalidateGuardedArraysInExpr(
		expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		guarded:Array<String>
	):Void {
		if (guarded.length == 0) return;
		switch (expr.kind) {
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, m):
						switch (recv.kind) {
							case EIdent(n) if (m == "pop" || m == "shift" || m == "splice" || m == "clear" || m == "resize"):
								guarded.remove(n);
							case _:
						}
						invalidateGuardedArraysInExpr(recv, guarded);
					case TCTClosure(c):
						invalidateGuardedArraysInExpr(c, guarded);
					case _:
				}
				for (a in args) {
					switch (a.kind) {
						case EIdent(n):
							guarded.remove(n);
						case _:
					}
					invalidateGuardedArraysInExpr(a, guarded);
				}
			case EBinary(_, l, r):
				invalidateGuardedArraysInExpr(l, guarded);
				invalidateGuardedArraysInExpr(r, guarded);
			case EUnary(_, inner):
				invalidateGuardedArraysInExpr(inner, guarded);
			case ECast(inner, _, _):
				invalidateGuardedArraysInExpr(inner, guarded);
			case EField(recv, _):
				invalidateGuardedArraysInExpr(recv, guarded);
			case EIndex(recv, idx):
				invalidateGuardedArraysInExpr(recv, guarded);
				invalidateGuardedArraysInExpr(idx, guarded);
			case ECond(c, t, e):
				invalidateGuardedArraysInExpr(c, guarded);
				invalidateGuardedArraysInExpr(t, guarded);
				invalidateGuardedArraysInExpr(e, guarded);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) invalidateGuardedArraysInExpr(el, guarded);
			case ERecordLit(_, fields):
				for (f in fields) invalidateGuardedArraysInExpr(f.value, guarded);
			case EBlockExpr(stmts, tail):
				for (st in stmts) invalidateGuardedArraysInStmt(st, guarded);
				if (tail != null) invalidateGuardedArraysInExpr(tail, guarded);
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(be): invalidateGuardedArraysInExpr(be, guarded);
					case TLBBlock(bs): for (st in bs) invalidateGuardedArraysInStmt(st, guarded);
				}
			case EExt(ext):
				switch (ext) {
					case TENonNullAssert(i) | TETypeof(i) | TEMathFround(i) | TEIncDec(i, _, _) | TERelNullEq(i, _) | TEOptionalChain(i, _):
						invalidateGuardedArraysInExpr(i, guarded);
					case TENullishCoalesce(l, r) | TEStrictEq(l, r, _) | TEInstanceOf(l, r):
						invalidateGuardedArraysInExpr(l, guarded);
						invalidateGuardedArraysInExpr(r, guarded);
					case TEInlineObjectLit(fields):
						for (f in fields) invalidateGuardedArraysInExpr(f.value, guarded);
					case TERuntimeHelperCall(_, args) | TETemplateLit(_, args):
						for (a in args) invalidateGuardedArraysInExpr(a, guarded);
				}
			case _:
		}
	}

	static function optStmt(
		stmt:TStmt<TsStmtExt, TsExprExt, TsTyExt>
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
		return switch (stmt) {
			case SLocal(name, ty, mutability, init, span):
				SLocal(name, ty, mutability, init == null ? null : optExpr(init), span);
			case SAssign(target, op, value, span):
				SAssign(optExpr(target), op, optExpr(value), span);
			case SExpr(expr, span):
				SExpr(optExpr(expr), span);
			case SIf(cond, thenBranch, elseBranch, span):
				SIf(
					optExpr(cond),
					optStmtList(thenBranch),
					elseBranch == null ? null : optStmtList(elseBranch),
					span
				);
			case SWhile(cond, body, span):
				SWhile(optExpr(cond), optStmtList(body), span);
			case SDoWhile(body, cond, span):
				SDoWhile(optStmtList(body), optExpr(cond), span);
			case SForIter(itemName, iter, body, span):
				SForIter(itemName, optExpr(iter), optStmtList(body), span);
			case SForRange(itemName, start, end, inclusive, body, span):
				SForRange(itemName, optExpr(start), optExpr(end), inclusive, optStmtList(body), span);
			case SSwitch(subject, arms, defaultArm, span):
				var outArms:Array<TSwitchArm<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (arm in arms) {
					outArms.push({
						pattern: arm.pattern,
						guard: arm.guard == null ? null : optExpr(arm.guard),
						body: optStmtList(arm.body)
					});
				}
				SSwitch(
					optExpr(subject),
					outArms,
					defaultArm == null ? null : optStmtList(defaultArm),
					span
				);
			case STryCatch(tryBody, errName, catchType, catchBody, finallyBody, span):
				STryCatch(
					optStmtList(tryBody),
					errName,
					catchType,
					optStmtList(catchBody),
					finallyBody == null ? null : optStmtList(finallyBody),
					span
				);
			case SReturn(value, span):
				SReturn(value == null ? null : optExpr(value), span);
			case SThrow(value, span):
				SThrow(optExpr(value), span);
			case SBreak(_), SContinue(_), SComment(_):
				stmt;
			case SBlock(stmts, span):
				SBlock(optStmtList(stmts), span);
			case SExt(ext):
				switch (ext) {
					case TSConstDestruct(names, init):
						SExt(TSConstDestruct(names, optExpr(init)));
					case TSTaggedUnionSwitch(subject, tagField, cases, defaultBody):
						var outCases:Array<{tag:String, body:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>}> = [];
						for (cs in cases) {
							outCases.push({tag: cs.tag, body: optStmtList(cs.body)});
						}
						SExt(TSTaggedUnionSwitch(
							optExpr(subject),
							tagField,
							outCases,
							defaultBody == null ? null : optStmtList(defaultBody)
						));
					case TSForOf(itemName, iter, body):
						SExt(TSForOf(itemName, optExpr(iter), optStmtList(body)));
					case TSStringBufReturnThread(varNames, callExpr):
						SExt(TSStringBufReturnThread(varNames, optExpr(callExpr)));
					case TSLabeledLoop(label, loop):
						SExt(TSLabeledLoop(label, optStmt(loop)));
					case TSLabeledBreak(label):
						SExt(TSLabeledBreak(label));
				}
		};
	}

	static function optExpr(
		expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		var rebuilt:TExprKind<TsStmtExt, TsExprExt, TsTyExt> = switch (expr.kind) {
			case ELit(_), EIdent(_), EQualifiedIdent(_, _):
				expr.kind;
			case EField(recv, name):
				EField(optExpr(recv), name);
			case EIndex(recv, index):
				EIndex(optExpr(recv), optExpr(index));
			case ECall(target, args):
				var newTarget = switch (target) {
					case TCTFreeFunc(_, _), TCTStaticMethod(_, _), TCTNew(_, _):
						target;
					case TCTMethod(recv, name):
						TCTMethod(optExpr(recv), name);
					case TCTClosure(callee):
						TCTClosure(optExpr(callee));
				};
				var outArgs:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (arg in args) outArgs.push(optExpr(arg));
				ECall(newTarget, outArgs);
			case EUnary(op, operand):
				EUnary(op, optExpr(operand));
			case EBinary(op, left, right):
				EBinary(op, optExpr(left), optExpr(right));
			case EArrayLit(elems):
				var out:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (el in elems) out.push(optExpr(el));
				EArrayLit(out);
			case ETupleLit(elems):
				var out:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (el in elems) out.push(optExpr(el));
				ETupleLit(out);
			case ERecordLit(typeName, fields):
				var out:Array<{name:String, value:TExpr<TsStmtExt, TsExprExt, TsTyExt>}> = [];
				for (f in fields) out.push({name: f.name, value: optExpr(f.value)});
				ERecordLit(typeName, out);
			case ECond(cond, thenExpr, elseExpr):
				var optCond = optExpr(cond);
				var optThen = optExpr(thenExpr);
				var optElse = optExpr(elseExpr);
				var posArr = isArrLengthPosCond(optCond);
				if (posArr != null) {
					optThen = narrowPopInExpr(optThen, posArr);
				}
				var guards:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
				collectNonNullGuards(optCond, guards);
				for (g in guards) {
					if (exprEq(optThen, g)) {
						var unwrapped = unwrapNullable(optThen.ty);
						optThen = {kind: EExt(TENonNullAssert(optThen)), ty: unwrapped != null ? unwrapped : optThen.ty, span: optThen.span};
						break;
					}
				}
				ECond(optCond, optThen, optElse);
			case ECast(inner, targetType, castKind):
				ECast(optExpr(inner), targetType, castKind);
			case ELambda(params, retType, body):
				var newBody = switch (body) {
					case TLBExpr(e):
						TLBExpr(optExpr(e));
					case TLBBlock(stmts):
						TLBBlock(optStmtList(stmts));
				};
				ELambda(params, retType, newBody);
			case EBlockExpr(stmts, tail):
				EBlockExpr(optStmtList(stmts), tail == null ? null : optExpr(tail));
			case EExt(ext):
				switch (ext) {
					case TENonNullAssert(inner):
						EExt(TENonNullAssert(optExpr(inner)));
					case TETypeof(inner):
						EExt(TETypeof(optExpr(inner)));
					case TEMathFround(inner):
						EExt(TEMathFround(optExpr(inner)));
					case TEIncDec(operand, isInc, isPostfix):
						EExt(TEIncDec(optExpr(operand), isInc, isPostfix));
					case TEInstanceOf(left, right):
						EExt(TEInstanceOf(optExpr(left), optExpr(right)));
					case TEInlineObjectLit(fields):
						var out:Array<{name:String, value:TExpr<TsStmtExt, TsExprExt, TsTyExt>, isShorthand:Bool}> = [];
						for (f in fields) out.push({name: f.name, value: optExpr(f.value), isShorthand: f.isShorthand});
						EExt(TEInlineObjectLit(out));
					case TERuntimeHelperCall(key, args):
						var out:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
						for (arg in args) out.push(optExpr(arg));
						EExt(TERuntimeHelperCall(key, out));
					case TEOptionalChain(recv, member):
						EExt(TEOptionalChain(optExpr(recv), member));
					case TENullishCoalesce(left, right):
						EExt(TENullishCoalesce(optExpr(left), optExpr(right)));
					case TEStrictEq(left, right, negated):
						EExt(TEStrictEq(optExpr(left), optExpr(right), negated));
					case TERelNullEq(inner, negated):
						EExt(TERelNullEq(optExpr(inner), negated));
					case TETemplateLit(parts, exprs):
						var out:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
						for (e in exprs) out.push(optExpr(e));
						EExt(TETemplateLit(parts, out));
				}
		};

		// Apply local simplifications after children are simplified.
		switch (rebuilt) {
			case EUnary(TUNot, outerNeg):
				switch (outerNeg.kind) {
					case EUnary(TUNot, inner) if (isBoolType(inner.ty)):
						return inner;
					default:
				}
			case ECast(inner, targetType, _):
				if (typesEqual(inner.ty, targetType)) {
					return inner;
				}
			case EExt(TENonNullAssert(inner)):
				switch (inner.kind) {
					case EExt(TENonNullAssert(_)):
						return {kind: inner.kind, ty: expr.ty, span: expr.span};
					default:
				}
			default:
		}

		return {kind: rebuilt, ty: expr.ty, span: expr.span};
	}

	static function isBoolType(ty:TType<TsTyExt>):Bool {
		return switch (ty) {
			case TTyScalar(TSBool): true;
			default: false;
		};
	}

	static function typesEqual(a:TType<TsTyExt>, b:TType<TsTyExt>):Bool {
		return switch [a, b] {
			case [TTyScalar(sa), TTyScalar(sb)]:
				sa == sb;
			case [TTyFloat(ba, ra), TTyFloat(bb, rb)]:
				ba == bb && ra == rb;
			case [TTyNamed(fa, la, aa), TTyNamed(fb, lb, ab)]:
				if (fa != fb || la != lb || aa.length != ab.length) {
					false;
				} else {
					var ok = true;
					var i = 0;
					while (i < aa.length) {
						if (!typesEqual(aa[i], ab[i])) {
							ok = false;
							break;
						}
						i++;
					}
					ok;
				}
			case [TTyParam(na), TTyParam(nb)]:
				na == nb;
			case [TTyNullable(ia), TTyNullable(ib)]:
				typesEqual(ia, ib);
			case [TTyArray(ea, ra), TTyArray(eb, rb)]:
				ra == rb && typesEqual(ea, eb);
			case [TTyTuple(ea), TTyTuple(eb)]:
				if (ea.length != eb.length) {
					false;
				} else {
					var ok = true;
					var i = 0;
					while (i < ea.length) {
						if (!typesEqual(ea[i], eb[i])) {
							ok = false;
							break;
						}
						i++;
					}
					ok;
				}
			case [TTyFn(pa, ra), TTyFn(pb, rb)]:
				if (pa.length != pb.length || !typesEqual(ra, rb)) {
					false;
				} else {
					var ok = true;
					var i = 0;
					while (i < pa.length) {
						if (pa[i].isOptional != pb[i].isOptional || !typesEqual(pa[i].ty, pb[i].ty)) {
							ok = false;
							break;
						}
						i++;
					}
					ok;
				}
			case [TTyResult(oa, ea), TTyResult(ob, eb)]:
				typesEqual(oa, ob) && typesEqual(ea, eb);
			case [TTyExt(xa), TTyExt(xb)]:
				tsTyExtEqual(xa, xb);
			default:
				false;
		};
	}

	static function tsTyExtEqual(a:TsTyExt, b:TsTyExt):Bool {
		return switch [a, b] {
			case [TTUnion(ma), TTUnion(mb)]:
				typeArrayEqual(ma, mb);
			case [TTIntersection(ma), TTIntersection(mb)]:
				typeArrayEqual(ma, mb);
			case [TTLiteralStr(va), TTLiteralStr(vb)]:
				va == vb;
			case [TTReadonly(ia), TTReadonly(ib)]:
				typesEqual(ia, ib);
			case [TTRecordType(fa), TTRecordType(fb)]:
				if (fa.length != fb.length) {
					false;
				} else {
					var ok = true;
					var i = 0;
					while (i < fa.length) {
						if (
							fa[i].name != fb[i].name ||
							fa[i].isOptional != fb[i].isOptional ||
							fa[i].isReadOnly != fb[i].isReadOnly ||
							!typesEqual(fa[i].ty, fb[i].ty)
						) {
							ok = false;
							break;
						}
						i++;
					}
					ok;
				}
			case [TTVoid, TTVoid]:
				true;
			default:
				false;
		};
	}

	static function typeArrayEqual(a:Array<TType<TsTyExt>>, b:Array<TType<TsTyExt>>):Bool {
		if (a.length != b.length) return false;
		var i = 0;
		while (i < a.length) {
			if (!typesEqual(a[i], b[i])) return false;
			i++;
		}
		return true;
	}

	// ---- Pass 3: Runtime helper key collection ----

	static function addUniqueSortedTarget(out:Array<String>, key:String):Void {
		for (existing in out) {
			if (existing == key) return;
		}
		out.push(key);
	}

	static function compareStrings(a:String, b:String):Int {
		if (a < b) return -1;
		if (a > b) return 1;
		return 0;
	}

	static function collectFromDecl(
		decl:TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>,
		keys:Array<String>
	):Void {
		switch (decl) {
			case DClass(s):
				for (f in s.fields) if (f.init != null) collectFromExpr(f.init, keys);
				for (f in s.statics) if (f.init != null) collectFromExpr(f.init, keys);
				if (s.ctor != null && s.ctor.body != null) collectFromStmtList(s.ctor.body, keys);
				for (m in s.methods) if (m.body != null) collectFromStmtList(m.body, keys);
				for (m in s.staticMethods) if (m.body != null) collectFromStmtList(m.body, keys);
			case DInterface(i):
				for (m in i.methods) if (m.body != null) collectFromStmtList(m.body, keys);
			case DEnum(_), DTypeAlias(_, _, _, _, _):
			case DFunc(fn):
				if (fn.body != null) collectFromStmtList(fn.body, keys);
			case DConst(f):
				if (f.init != null) collectFromExpr(f.init, keys);
			case DTestSuite(_, helpers, staticHelpers, cases, _):
				for (h in helpers) if (h.body != null) collectFromStmtList(h.body, keys);
				for (h in staticHelpers) if (h.body != null) collectFromStmtList(h.body, keys);
				for (cs in cases) collectFromStmtList(cs.body, keys);
			case DExt(ext):
				switch (ext) {
					case TDExportModifier(_, inner):
						collectFromDecl(inner, keys);
					case TDTypeAliasExport(_, _, _), TDRuntimeHelperDecl(_, _), TDTaggedUnionDecl(_, _, _), TDGenericEnumCompanion(_, _, _), TDExternBinding(_, _, _):
				}
		}
	}

	static function collectFromStmtList(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		keys:Array<String>
	):Void {
		for (s in stmts) collectFromStmt(s, keys);
	}

	static function collectFromStmt(
		stmt:TStmt<TsStmtExt, TsExprExt, TsTyExt>,
		keys:Array<String>
	):Void {
		switch (stmt) {
			case SLocal(_, _, _, init, _):
				if (init != null) collectFromExpr(init, keys);
			case SAssign(target, _, value, _):
				collectFromExpr(target, keys);
				collectFromExpr(value, keys);
			case SExpr(expr, _):
				collectFromExpr(expr, keys);
			case SIf(cond, thenBranch, elseBranch, _):
				collectFromExpr(cond, keys);
				collectFromStmtList(thenBranch, keys);
				if (elseBranch != null) collectFromStmtList(elseBranch, keys);
			case SWhile(cond, body, _):
				collectFromExpr(cond, keys);
				collectFromStmtList(body, keys);
			case SDoWhile(body, cond, _):
				collectFromStmtList(body, keys);
				collectFromExpr(cond, keys);
			case SForIter(_, iter, body, _):
				collectFromExpr(iter, keys);
				collectFromStmtList(body, keys);
			case SForRange(_, start, end, _, body, _):
				collectFromExpr(start, keys);
				collectFromExpr(end, keys);
				collectFromStmtList(body, keys);
			case SSwitch(subject, arms, defaultArm, _):
				collectFromExpr(subject, keys);
				for (arm in arms) {
					collectFromPattern(arm.pattern, keys);
					if (arm.guard != null) collectFromExpr(arm.guard, keys);
					collectFromStmtList(arm.body, keys);
				}
				if (defaultArm != null) collectFromStmtList(defaultArm, keys);
			case STryCatch(tryBody, _, _, catchBody, finallyBody, _):
				collectFromStmtList(tryBody, keys);
				collectFromStmtList(catchBody, keys);
				if (finallyBody != null) collectFromStmtList(finallyBody, keys);
			case SReturn(value, _):
				if (value != null) collectFromExpr(value, keys);
			case SThrow(value, _):
				collectFromExpr(value, keys);
			case SBreak(_), SContinue(_), SComment(_):
			case SBlock(stmts, _):
				collectFromStmtList(stmts, keys);
			case SExt(ext):
				switch (ext) {
					case TSConstDestruct(_, init):
						collectFromExpr(init, keys);
					case TSTaggedUnionSwitch(subject, _, cases, defaultBody):
						collectFromExpr(subject, keys);
						for (cs in cases) collectFromStmtList(cs.body, keys);
						if (defaultBody != null) collectFromStmtList(defaultBody, keys);
					case TSForOf(_, iter, body):
						collectFromExpr(iter, keys);
						collectFromStmtList(body, keys);
					case TSStringBufReturnThread(_, callExpr):
						collectFromExpr(callExpr, keys);
					case TSLabeledLoop(_, loop):
						collectFromStmt(loop, keys);
					case TSLabeledBreak(_):
				}
		}
	}

	static function collectFromPattern(
		pat:TPattern<TsStmtExt, TsExprExt, TsTyExt>,
		keys:Array<String>
	):Void {
		switch (pat) {
			case PWildcard, PBind(_, _):
			case PLit(e):
				collectFromExpr(e, keys);
			case PEnum(_, _, args):
				for (arg in args) collectFromPattern(arg, keys);
			case PRecord(fields):
				for (f in fields) collectFromPattern(f.pattern, keys);
			case POr(patterns):
				for (p in patterns) collectFromPattern(p, keys);
		}
	}

	static function collectFromExpr(
		expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		keys:Array<String>
	):Void {
		switch (expr.kind) {
			case ELit(_), EIdent(_), EQualifiedIdent(_, _):
			case EField(recv, _):
				collectFromExpr(recv, keys);
			case EIndex(recv, index):
				collectFromExpr(recv, keys);
				collectFromExpr(index, keys);
			case ECall(target, args):
				switch (target) {
					case TCTFreeFunc(_, _), TCTStaticMethod(_, _), TCTNew(_, _):
					case TCTMethod(recv, _):
						collectFromExpr(recv, keys);
					case TCTClosure(callee):
						collectFromExpr(callee, keys);
				}
				for (arg in args) collectFromExpr(arg, keys);
			case EUnary(_, operand):
				collectFromExpr(operand, keys);
			case EBinary(_, left, right):
				collectFromExpr(left, keys);
				collectFromExpr(right, keys);
			case EArrayLit(elems), ETupleLit(elems):
				for (el in elems) collectFromExpr(el, keys);
			case ERecordLit(_, fields):
				for (f in fields) collectFromExpr(f.value, keys);
			case ECond(cond, thenExpr, elseExpr):
				collectFromExpr(cond, keys);
				collectFromExpr(thenExpr, keys);
				collectFromExpr(elseExpr, keys);
			case ECast(inner, _, _):
				collectFromExpr(inner, keys);
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(e):
						collectFromExpr(e, keys);
					case TLBBlock(stmts):
						collectFromStmtList(stmts, keys);
				}
			case EBlockExpr(stmts, tail):
				collectFromStmtList(stmts, keys);
				if (tail != null) collectFromExpr(tail, keys);
			case EExt(ext):
				switch (ext) {
					case TENonNullAssert(inner), TETypeof(inner), TEMathFround(inner), TEIncDec(inner, _, _), TERelNullEq(inner, _):
						collectFromExpr(inner, keys);
					case TEInstanceOf(left, right):
						collectFromExpr(left, keys);
						collectFromExpr(right, keys);
					case TEInlineObjectLit(fields):
						for (f in fields) collectFromExpr(f.value, keys);
					case TERuntimeHelperCall(key, args):
						addUniqueSortedTarget(keys, key);
						for (arg in args) collectFromExpr(arg, keys);
					case TEOptionalChain(recv, _):
						collectFromExpr(recv, keys);
					case TENullishCoalesce(left, right), TEStrictEq(left, right, _):
						collectFromExpr(left, keys);
						collectFromExpr(right, keys);
					case TETemplateLit(_, exprs):
						for (e in exprs) collectFromExpr(e, keys);
				}
		}
	}

	static function nameInStringScope(name:String, scope:Array<String>):Bool {
		var i = scope.length - 1;
		while (i >= 0) {
			if (scope[i] == name) return true;
			i = i - 1;
		}
		return false;
	}

	static function exprUsesIdent(
		expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		name:String
	):Bool {
		return switch (expr.kind) {
			case EIdent(n): n == name;
			case EBinary(_, l, r): exprUsesIdent(l, name) || exprUsesIdent(r, name);
			case EUnary(_, inner): exprUsesIdent(inner, name);
			case ECast(inner, _, _): exprUsesIdent(inner, name);
			case EField(recv, _): exprUsesIdent(recv, name);
			case EIndex(recv, idx): exprUsesIdent(recv, name) || exprUsesIdent(idx, name);
			case ECond(c, t, e): exprUsesIdent(c, name) || exprUsesIdent(t, name) || exprUsesIdent(e, name);
			case EArrayLit(elems), ETupleLit(elems):
				var found = false;
				for (el in elems) if (exprUsesIdent(el, name)) { found = true; break; }
				found;
			case ERecordLit(_, fields):
				var found = false;
				for (f in fields) if (exprUsesIdent(f.value, name)) { found = true; break; }
				found;
			case ELambda(params, _, body):
				var shadowed = false;
				for (p in params) if (p.name == name) { shadowed = true; break; }
				if (shadowed) false else switch (body) {
					case TLBExpr(be): exprUsesIdent(be, name);
					case TLBBlock(bs): stmtsUseIdent(bs, name);
				};
			case EBlockExpr(stmts, tail):
				var shadowed = false;
				var found = false;
				for (st in stmts) {
					var res = stmtUsesIdent(st, name);
					if (res.hit) { found = true; break; }
					if (res.shadowed) { shadowed = true; break; }
				}
				found || (!shadowed && tail != null && exprUsesIdent(tail, name));
			case ECall(target, args):
				var found = switch (target) {
					case TCTMethod(recv, _): exprUsesIdent(recv, name);
					case TCTClosure(callee): exprUsesIdent(callee, name);
					case _: false;
				};
				if (!found) {
					for (a in args) if (exprUsesIdent(a, name)) { found = true; break; }
				}
				found;
			case EExt(ext):
				switch (ext) {
					case TENonNullAssert(inner), TETypeof(inner), TEMathFround(inner), TEIncDec(inner, _, _), TERelNullEq(inner, _):
						exprUsesIdent(inner, name);
					case TEInstanceOf(l, r), TENullishCoalesce(l, r), TEStrictEq(l, r, _):
						exprUsesIdent(l, name) || exprUsesIdent(r, name);
					case TEOptionalChain(recv, _): exprUsesIdent(recv, name);
					case TEInlineObjectLit(fields):
						var found = false;
						for (f in fields) if (exprUsesIdent(f.value, name)) { found = true; break; }
						found;
					case TERuntimeHelperCall(_, args) | TETemplateLit(_, args):
						var found = false;
						for (a in args) if (exprUsesIdent(a, name)) { found = true; break; }
						found;
				}
			case _: false;
		};
	}

	static function renameIdentInExpr(
		expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		oldName:String,
		newName:String
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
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
			case ERecordLit(typeName, fields):
				ERecordLit(typeName, [for (f in fields) {name: f.name, value: renameIdentInExpr(f.value, oldName, newName)}]);
			case ELambda(params, retTy, body):
				var shadowed = false;
				for (p in params) {
					if (p.name == oldName) {
						shadowed = true;
						break;
					}
				}
				if (shadowed) {
					ELambda(params, retTy, body);
				} else {
					var nb = switch (body) {
						case TLBExpr(be): TLBExpr(renameIdentInExpr(be, oldName, newName));
						case TLBBlock(bs): TLBBlock(renameIdentInStmts(bs, oldName, newName));
					};
					ELambda(params, retTy, nb);
				}
			case EBlockExpr(stmts, tail):
				var outStmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
				var stopped = false;
				for (st in stmts) {
					if (stopped) {
						outStmts.push(st);
						continue;
					}
					var rw = renameIdentInStmt(st, oldName, newName);
					outStmts.push(rw.stmt);
					if (rw.shadowed) stopped = true;
				}
				var newTail = tail != null ? (stopped ? tail : renameIdentInExpr(tail, oldName, newName)) : null;
				EBlockExpr(outStmts, newTail);
			case ECall(target, args):
				var nt = switch (target) {
					case TCTMethod(recv, m): TCTMethod(renameIdentInExpr(recv, oldName, newName), m);
					case TCTClosure(callee): TCTClosure(renameIdentInExpr(callee, oldName, newName));
					case _: target;
				};
				ECall(nt, [for (a in args) renameIdentInExpr(a, oldName, newName)]);
			case EExt(ext):
				var next = switch (ext) {
					case TENonNullAssert(inner): TENonNullAssert(renameIdentInExpr(inner, oldName, newName));
					case TETypeof(inner): TETypeof(renameIdentInExpr(inner, oldName, newName));
					case TEMathFround(inner): TEMathFround(renameIdentInExpr(inner, oldName, newName));
					case TEIncDec(inner, isInc, isPost): TEIncDec(renameIdentInExpr(inner, oldName, newName), isInc, isPost);
					case TERelNullEq(inner, neg): TERelNullEq(renameIdentInExpr(inner, oldName, newName), neg);
					case TEInstanceOf(l, r): TEInstanceOf(renameIdentInExpr(l, oldName, newName), renameIdentInExpr(r, oldName, newName));
					case TENullishCoalesce(l, r): TENullishCoalesce(renameIdentInExpr(l, oldName, newName), renameIdentInExpr(r, oldName, newName));
					case TEStrictEq(l, r, neg): TEStrictEq(renameIdentInExpr(l, oldName, newName), renameIdentInExpr(r, oldName, newName), neg);
					case TEOptionalChain(recv, path): TEOptionalChain(renameIdentInExpr(recv, oldName, newName), path);
					case TEInlineObjectLit(fields):
						TEInlineObjectLit([for (f in fields) {
							var nv = renameIdentInExpr(f.value, oldName, newName);
							var keepShorthand = f.isShorthand && f.name != oldName;
							{name: f.name, value: nv, isShorthand: keepShorthand};
						}]);
					case TERuntimeHelperCall(k, args):
						TERuntimeHelperCall(k, [for (a in args) renameIdentInExpr(a, oldName, newName)]);
					case TETemplateLit(parts, args):
						TETemplateLit(parts, [for (a in args) renameIdentInExpr(a, oldName, newName)]);
				};
				EExt(next);
			case _: expr.kind;
		};
		return {kind: kind, ty: expr.ty, span: expr.span};
	}

	static function renameIdentInStmt(
		stmt:TStmt<TsStmtExt, TsExprExt, TsTyExt>,
		oldName:String,
		newName:String
	):{stmt:TStmt<TsStmtExt, TsExprExt, TsTyExt>, shadowed:Bool} {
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
			case SBlock(b, sp):
				{stmt: SBlock(renameIdentInStmts(b, oldName, newName), sp), shadowed: false};
			case SWhile(c, b, sp):
				{stmt: SWhile(renameIdentInExpr(c, oldName, newName), renameIdentInStmts(b, oldName, newName), sp), shadowed: false};
			case SDoWhile(b, c, sp):
				{stmt: SDoWhile(renameIdentInStmts(b, oldName, newName), renameIdentInExpr(c, oldName, newName), sp), shadowed: false};
			case SForIter(n, it, b, sp):
				var nit = renameIdentInExpr(it, oldName, newName);
				var nb = n == oldName ? b : renameIdentInStmts(b, oldName, newName);
				{stmt: SForIter(n, nit, nb, sp), shadowed: false};
			case SForRange(n, st, en, inc, b, sp):
				var nst = renameIdentInExpr(st, oldName, newName);
				var nen = renameIdentInExpr(en, oldName, newName);
				var nb = n == oldName ? b : renameIdentInStmts(b, oldName, newName);
				{stmt: SForRange(n, nst, nen, inc, nb, sp), shadowed: false};
			case SSwitch(subj, arms, def, sp):
				var na = [for (a in arms) {pattern: a.pattern, guard: a.guard != null ? renameIdentInExpr(a.guard, oldName, newName) : null, body: renameIdentInStmts(a.body, oldName, newName)}];
				{stmt: SSwitch(renameIdentInExpr(subj, oldName, newName), na, def != null ? renameIdentInStmts(def, oldName, newName) : null, sp), shadowed: false};
			case STryCatch(tb, en, et, cb, fb, sp):
				var ntb = renameIdentInStmts(tb, oldName, newName);
				var ncb = en == oldName ? cb : renameIdentInStmts(cb, oldName, newName);
				var nfb = fb != null ? renameIdentInStmts(fb, oldName, newName) : null;
				{stmt: STryCatch(ntb, en, et, ncb, nfb, sp), shadowed: false};
			case SExt(TSConstDestruct(names, init)):
				{stmt: SExt(TSConstDestruct(names, renameIdentInExpr(init, oldName, newName))), shadowed: names.indexOf(oldName) >= 0};
			case SExt(TSTaggedUnionSwitch(subj, tf, cases, def)):
				var nc = [for (c in cases) {tag: c.tag, body: renameIdentInStmts(c.body, oldName, newName)}];
				{stmt: SExt(TSTaggedUnionSwitch(renameIdentInExpr(subj, oldName, newName), tf, nc, def != null ? renameIdentInStmts(def, oldName, newName) : null)), shadowed: false};
			case SExt(TSForOf(n, it, b)):
				var nit = renameIdentInExpr(it, oldName, newName);
				var nb = n == oldName ? b : renameIdentInStmts(b, oldName, newName);
				{stmt: SExt(TSForOf(n, nit, nb)), shadowed: false};
			case SExt(TSStringBufReturnThread(vns, callE)):
				{stmt: SExt(TSStringBufReturnThread(vns, renameIdentInExpr(callE, oldName, newName))), shadowed: false};
			case SExt(TSLabeledLoop(lbl, lp)):
				{stmt: SExt(TSLabeledLoop(lbl, renameIdentInStmt(lp, oldName, newName).stmt)), shadowed: false};
			case SExt(TSLabeledBreak(_)) | SBreak(_) | SContinue(_) | SComment(_):
				{stmt: stmt, shadowed: false};
		};
	}

	static function renameIdentInStmts(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		oldName:String,
		newName:String
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		var out:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var stopped = false;
		for (st in stmts) {
			if (stopped) {
				out.push(st);
				continue;
			}
			var rw = renameIdentInStmt(st, oldName, newName);
			out.push(rw.stmt);
			if (rw.shadowed) stopped = true;
		}
		return out;
	}

	static function renameSelfShadowedStmts(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		parentScope:Array<String>
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		var work = stmts.copy();
		var scope = parentScope.copy();
		var out:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var si = 0;
		while (si < work.length) {
			var stmt = work[si];
			var nextStmt = switch (stmt) {
				case SLocal(name, ty, mut, init, sp):
					var effName = name;
					if (init != null && nameInStringScope(name, scope) && exprUsesIdent(init, name)) {
						var suffix = 1;
						while (nameInStringScope(name + "__" + suffix, scope)) suffix = suffix + 1;
						effName = name + "__" + suffix;
						var rj = si + 1;
						while (rj < work.length) {
							var rw = renameIdentInStmt(work[rj], name, effName);
							work[rj] = rw.stmt;
							if (rw.shadowed) break;
							rj = rj + 1;
						}
					}
					scope.push(effName);
					SLocal(effName, ty, mut, init, sp);
				case SBlock(b, sp):
					SBlock(renameSelfShadowedStmts(b, scope), sp);
				case SIf(c, tb, eb, sp):
					SIf(c, renameSelfShadowedStmts(tb, scope), eb != null ? renameSelfShadowedStmts(eb, scope) : null, sp);
				case SWhile(c, b, sp):
					SWhile(c, renameSelfShadowedStmts(b, scope), sp);
				case SDoWhile(b, c, sp):
					SDoWhile(renameSelfShadowedStmts(b, scope), c, sp);
				case SForIter(n, it, b, sp):
					var inner = scope.copy();
					inner.push(n);
					SForIter(n, it, renameSelfShadowedStmts(b, inner), sp);
				case SForRange(n, st, en, inc, b, sp):
					var inner = scope.copy();
					inner.push(n);
					SForRange(n, st, en, inc, renameSelfShadowedStmts(b, inner), sp);
				case STryCatch(tb, en, et, cb, fb, sp):
					var cScope = scope.copy();
					if (en != null) cScope.push(en);
					STryCatch(renameSelfShadowedStmts(tb, scope), en, et, renameSelfShadowedStmts(cb, cScope), fb != null ? renameSelfShadowedStmts(fb, scope) : null, sp);
				case SSwitch(subj, arms, def, sp):
					var na = [for (a in arms) {pattern: a.pattern, guard: a.guard, body: renameSelfShadowedStmts(a.body, scope)}];
					SSwitch(subj, na, def != null ? renameSelfShadowedStmts(def, scope) : null, sp);
				case SExt(TSConstDestruct(names, init)):
					for (n in names) scope.push(n);
					SExt(TSConstDestruct(names, init));
				case SExt(TSTaggedUnionSwitch(subj, tf, cases, def)):
					var nc = [for (c in cases) {tag: c.tag, body: renameSelfShadowedStmts(c.body, scope)}];
					SExt(TSTaggedUnionSwitch(subj, tf, nc, def != null ? renameSelfShadowedStmts(def, scope) : null));
				case SExt(TSForOf(n, it, b)):
					var inner = scope.copy();
					inner.push(n);
					SExt(TSForOf(n, it, renameSelfShadowedStmts(b, inner)));
				case SExt(TSLabeledLoop(lbl, lp)):
					var nextLp = renameSelfShadowedStmts([lp], scope);
					SExt(TSLabeledLoop(lbl, nextLp[0]));
				case _: stmt;
			};
			out.push(nextStmt);
			si = si + 1;
		}
		return out;
	}

	static function stmtsUseIdent(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		name:String
	):Bool {
		for (st in stmts) {
			var res = stmtUsesIdent(st, name);
			if (res.hit) return true;
			if (res.shadowed) return false;
		}
		return false;
	}

	static function stmtUsesIdent(
		stmt:TStmt<TsStmtExt, TsExprExt, TsTyExt>,
		name:String
	):{hit:Bool, shadowed:Bool} {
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
			case SForIter(n, it, b, _):
				{hit: exprUsesIdent(it, name) || (n != name && stmtsUseIdent(b, name)), shadowed: false};
			case SForRange(n, st, en, _, b, _):
				{hit: exprUsesIdent(st, name) || exprUsesIdent(en, name) || (n != name && stmtsUseIdent(b, name)), shadowed: false};
			case SSwitch(subj, arms, def, _):
				var hit = exprUsesIdent(subj, name);
				if (!hit) {
					for (a in arms) {
						if ((a.guard != null && exprUsesIdent(a.guard, name)) || stmtsUseIdent(a.body, name)) {
							hit = true;
							break;
						}
					}
				}
				if (!hit && def != null) hit = stmtsUseIdent(def, name);
				{hit: hit, shadowed: false};
			case STryCatch(tb, en, _, cb, fb, _):
				{hit: stmtsUseIdent(tb, name) || (en != name && stmtsUseIdent(cb, name)) || (fb != null && stmtsUseIdent(fb, name)), shadowed: false};
			case SBlock(b, _):
				{hit: stmtsUseIdent(b, name), shadowed: false};
			case SExt(TSConstDestruct(names, init)):
				{hit: exprUsesIdent(init, name), shadowed: names.indexOf(name) >= 0};
			case SExt(TSTaggedUnionSwitch(subj, _, cases, def)):
				var hit = exprUsesIdent(subj, name);
				if (!hit) {
					for (c in cases) if (stmtsUseIdent(c.body, name)) { hit = true; break; }
				}
				if (!hit && def != null) hit = stmtsUseIdent(def, name);
				{hit: hit, shadowed: false};
			case SExt(TSForOf(n, it, b)):
				{hit: exprUsesIdent(it, name) || (n != name && stmtsUseIdent(b, name)), shadowed: false};
			case SExt(TSStringBufReturnThread(_, callE)):
				{hit: exprUsesIdent(callE, name), shadowed: false};
			case SExt(TSLabeledLoop(_, lp)):
				stmtUsesIdent(lp, name);
			case SExt(TSLabeledBreak(_)) | SBreak(_) | SContinue(_) | SComment(_):
				{hit: false, shadowed: false};
		};
	}

	static function renameIdentMapInExpr(
		expr:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		renames:haxe.ds.StringMap<String>
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		if (!renames.keys().hasNext()) return expr;
		var kind = switch (expr.kind) {
			case EIdent(n):
				renames.exists(n) ? EIdent(renames.get(n)) : expr.kind;
			case EBinary(op, l, r):
				EBinary(op, renameIdentMapInExpr(l, renames), renameIdentMapInExpr(r, renames));
			case EUnary(op, inner):
				EUnary(op, renameIdentMapInExpr(inner, renames));
			case ECast(inner, ty, ck):
				ECast(renameIdentMapInExpr(inner, renames), ty, ck);
			case EField(recv, field):
				EField(renameIdentMapInExpr(recv, renames), field);
			case EIndex(recv, idx):
				EIndex(renameIdentMapInExpr(recv, renames), renameIdentMapInExpr(idx, renames));
			case ECond(c, t, e):
				ECond(renameIdentMapInExpr(c, renames), renameIdentMapInExpr(t, renames), renameIdentMapInExpr(e, renames));
			case EArrayLit(elems):
				EArrayLit([for (el in elems) renameIdentMapInExpr(el, renames)]);
			case ETupleLit(elems):
				ETupleLit([for (el in elems) renameIdentMapInExpr(el, renames)]);
			case ERecordLit(typeName, fields):
				ERecordLit(typeName, [for (f in fields) {name: f.name, value: renameIdentMapInExpr(f.value, renames)}]);
			case ECall(target, args):
				var nt = switch (target) {
					case TCTMethod(recv, m): TCTMethod(renameIdentMapInExpr(recv, renames), m);
					case TCTClosure(callee): TCTClosure(renameIdentMapInExpr(callee, renames));
					case _: target;
				};
				ECall(nt, [for (a in args) renameIdentMapInExpr(a, renames)]);
			case ELambda(params, retTy, body):
				var inner = renames.copy();
				for (p in params) inner.remove(p.name);
				var nb = switch (body) {
					case TLBExpr(bx): TLBExpr(renameIdentMapInExpr(bx, inner));
					case TLBBlock(bs): TLBBlock(renameIdentMapInStmts(bs, inner));
				};
				ELambda(params, retTy, nb);
			case EBlockExpr(stmts, tail):
				var inner = renames.copy();
				var ns:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
				for (st in stmts) {
					ns.push(renameIdentMapInStmt(st, inner));
					switch (st) {
						case SLocal(n, _, _, _, _):
							inner.remove(n);
						case SExt(TSConstDestruct(names, _)):
							for (dn in names) inner.remove(dn);
						case _:
					}
				}
				EBlockExpr(ns, tail != null ? renameIdentMapInExpr(tail, inner) : null);
			case EExt(ext):
				var next = switch (ext) {
					case TENonNullAssert(inner): TENonNullAssert(renameIdentMapInExpr(inner, renames));
					case TETypeof(inner): TETypeof(renameIdentMapInExpr(inner, renames));
					case TEMathFround(inner): TEMathFround(renameIdentMapInExpr(inner, renames));
					case TEIncDec(inner, isInc, isPost): TEIncDec(renameIdentMapInExpr(inner, renames), isInc, isPost);
					case TERelNullEq(inner, neg): TERelNullEq(renameIdentMapInExpr(inner, renames), neg);
					case TEInstanceOf(l, r): TEInstanceOf(renameIdentMapInExpr(l, renames), renameIdentMapInExpr(r, renames));
					case TENullishCoalesce(l, r): TENullishCoalesce(renameIdentMapInExpr(l, renames), renameIdentMapInExpr(r, renames));
					case TEStrictEq(l, r, neg): TEStrictEq(renameIdentMapInExpr(l, renames), renameIdentMapInExpr(r, renames), neg);
					case TEOptionalChain(recv, path): TEOptionalChain(renameIdentMapInExpr(recv, renames), path);
					case TEInlineObjectLit(fields):
						TEInlineObjectLit([for (f in fields) {
							var newVal = renameIdentMapInExpr(f.value, renames);
							var stillShorthand = f.isShorthand && !renames.exists(f.name) && switch (newVal.kind) {
								case EIdent(n): n == f.name;
								case _: false;
							};
							{name: f.name, value: newVal, isShorthand: stillShorthand};
						}]);
					case TERuntimeHelperCall(k, args):
						TERuntimeHelperCall(k, [for (a in args) renameIdentMapInExpr(a, renames)]);
					case TETemplateLit(parts, args):
						TETemplateLit(parts, [for (a in args) renameIdentMapInExpr(a, renames)]);
				};
				EExt(next);
			case _: expr.kind;
		};
		return {kind: kind, ty: expr.ty, span: expr.span};
	}

	static function renameIdentMapInStmt(
		stmt:TStmt<TsStmtExt, TsExprExt, TsTyExt>,
		renames:haxe.ds.StringMap<String>
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
		if (!renames.keys().hasNext()) return stmt;
		return switch (stmt) {
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init != null ? renameIdentMapInExpr(init, renames) : null, sp);
			case SReturn(e, sp):
				SReturn(e != null ? renameIdentMapInExpr(e, renames) : null, sp);
			case SAssign(t, op, v, sp):
				SAssign(renameIdentMapInExpr(t, renames), op, renameIdentMapInExpr(v, renames), sp);
			case SExpr(e, sp):
				SExpr(renameIdentMapInExpr(e, renames), sp);
			case SThrow(e, sp):
				SThrow(renameIdentMapInExpr(e, renames), sp);
			case SIf(c, tb, eb, sp):
				SIf(
					renameIdentMapInExpr(c, renames),
					renameIdentMapInStmts(tb, renames),
					eb != null ? renameIdentMapInStmts(eb, renames) : null,
					sp
				);
			case SBlock(b, sp):
				SBlock(renameIdentMapInStmts(b, renames), sp);
			case SWhile(c, b, sp):
				SWhile(renameIdentMapInExpr(c, renames), renameIdentMapInStmts(b, renames), sp);
			case SDoWhile(b, c, sp):
				SDoWhile(renameIdentMapInStmts(b, renames), renameIdentMapInExpr(c, renames), sp);
			case SForIter(n, it, b, sp):
				var inner = renames.copy();
				inner.remove(n);
				SForIter(n, renameIdentMapInExpr(it, renames), renameIdentMapInStmts(b, inner), sp);
			case SForRange(n, st, en, inc, b, sp):
				var inner = renames.copy();
				inner.remove(n);
				SForRange(n, renameIdentMapInExpr(st, renames), renameIdentMapInExpr(en, renames), inc, renameIdentMapInStmts(b, inner), sp);
			case SSwitch(subj, arms, def, sp):
				var nArms = [for (a in arms) {
					pattern: a.pattern,
					guard: a.guard != null ? renameIdentMapInExpr(a.guard, renames) : null,
					body: renameIdentMapInStmts(a.body, renames)
				}];
				SSwitch(renameIdentMapInExpr(subj, renames), nArms, def != null ? renameIdentMapInStmts(def, renames) : null, sp);
			case STryCatch(tb, en, et, cb, fb, sp):
				var cScope = renames.copy();
				if (en != null) cScope.remove(en);
				STryCatch(
					renameIdentMapInStmts(tb, renames),
					en,
					et,
					renameIdentMapInStmts(cb, cScope),
					fb != null ? renameIdentMapInStmts(fb, renames) : null,
					sp
				);
			case SExt(ext):
				switch (ext) {
					case TSConstDestruct(names, init):
						SExt(TSConstDestruct(names, renameIdentMapInExpr(init, renames)));
					case TSTaggedUnionSwitch(subj, tagField, cases, def):
						var nCases = [for (c in cases) {tag: c.tag, body: renameIdentMapInStmts(c.body, renames)}];
						SExt(TSTaggedUnionSwitch(
							renameIdentMapInExpr(subj, renames),
							tagField,
							nCases,
							def != null ? renameIdentMapInStmts(def, renames) : null
						));
					case TSForOf(n, it, b):
						var inner = renames.copy();
						inner.remove(n);
						SExt(TSForOf(n, renameIdentMapInExpr(it, renames), renameIdentMapInStmts(b, inner)));
					case TSStringBufReturnThread(varNames, callExpr):
						var nVarNames = [for (vn in varNames) renames.exists(vn) ? renames.get(vn) : vn];
						SExt(TSStringBufReturnThread(nVarNames, renameIdentMapInExpr(callExpr, renames)));
					case TSLabeledLoop(label, loop):
						SExt(TSLabeledLoop(label, renameIdentMapInStmt(loop, renames)));
					case TSLabeledBreak(_):
						stmt;
				}
			case _: stmt;
		};
	}

	static function renameIdentMapInStmts(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		renames:haxe.ds.StringMap<String>
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		if (!renames.keys().hasNext()) return stmts;
		var scope = renames.copy();
		var out:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
		for (st in stmts) {
			out.push(renameIdentMapInStmt(st, scope));
			switch (st) {
				case SLocal(n, _, _, _, _):
					scope.remove(n);
				case SExt(TSConstDestruct(names, _)):
					for (dn in names) scope.remove(dn);
				case _:
			}
		}
		return out;
	}
}
