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
		var withConst = inferConstStmts(fn.body);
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
					case TENonNullAssert(inner), TETypeof(inner), TEMathFround(inner):
						analyzeExpr(inner, a);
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
					case TETemplateLit(parts, exprs):
						var out:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = [];
						for (e in exprs) out.push(rewriteExpr(e, c));
						EExt(TETemplateLit(parts, out));
				}
		};
		return {kind: newKind, ty: expr.ty, span: expr.span};
	}

	// ---- Pass 2: Redundant double-negation, identity cast & non-null assert simplification ----

	static function optStmtList(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		var out:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
		for (s in stmts) {
			out.push(optStmt(s));
		}
		return out;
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
				ECond(optExpr(cond), optExpr(thenExpr), optExpr(elseExpr));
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
					case TENonNullAssert(inner), TETypeof(inner), TEMathFround(inner):
						collectFromExpr(inner, keys);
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
}
