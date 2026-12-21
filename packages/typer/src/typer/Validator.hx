package typer;

import std.HashMap;
import typer.Ast.BinOp;
import typer.Ast.CatchClause;
import typer.Ast.Expr;
import typer.Ast.ExprInterpPart;
import typer.Ast.FieldDecl;
import typer.Ast.FieldKind;
import typer.Ast.FileAst;
import typer.Ast.FuncParam;
import typer.Ast.MapEntry;
import typer.Ast.ObjectField;
import typer.Ast.SwitchCase;
import typer.Ast.TypeDecl;
import typer.Source.DiagCode;
import typer.Source.Diagnostic;
import typer.Source.Diagnostics;
import typer.Source.Span;
import typer.TypedAst.TypedClassDecl;
import typer.TypedAst.TypedExpr;
import typer.TypedAst.TypedField;
import typer.TypedAst.TypedFieldKind;
import typer.TypedAst.TypedModule;
import typer.TypedAst.TypedProgram;
import typer.Types.Ty;
import typer.Types.TyUtil;

/**
 * Boring V01-V20 semantic rule validator.
 *
 * Pass 1 (`checkUntypedAst`) inspects parsed `FileAst` nodes before `Typer`
 * expands or inlines source constructs (V02, V03, V05, V13, V17, V18).
 * Pass 2 (`validateTyped`) inspects `TypedProgram` nodes for type-dependent
 * rules (V02, V05, V08, V13, V14, V15).
 */
class Validator {
	public static function validate(program:TypedProgram, asts:Array<FileAst>, diags:Array<Diagnostic>):Int {
		var before = diags.length;
		validateTyped(program, diags);
		checkUntypedAst(asts, diags);
		return diags.length - before;
	}

	/**
	 * Pass 1: untyped AST validation running right after Parser and before Typer.
	 */
	public static function checkUntypedAst(asts:Array<FileAst>, diags:Array<Diagnostic>):Int {
		var before = diags.length;
		var ai = 0;
		while (ai < asts.length) {
			validateAstFile(asts[ai], diags);
			ai = ai + 1;
		}
		return diags.length - before;
	}

	/**
	 * Pass 2: typed AST validation running after Typer.
	 */
	public static function validateTyped(program:TypedProgram, diags:Array<Diagnostic>):Int {
		var before = diags.length;
		var mi = 0;
		while (mi < program.modules.length) {
			validateModule(program.modules[mi], diags);
			mi = mi + 1;
		}
		return diags.length - before;
	}

	// ---- Pass 1: Untyped AST (Intercept.hx Pass 1 rules) ----

	static function validateAstFile(ast:FileAst, diags:Array<Diagnostic>):Void {
		validateAstRules(ast, diags);
		var di = 0;
		while (di < ast.decls.length) {
			switch (ast.decls[di]) {
				case TDClass(cls):
					if (!cls.isExtern) {
						validateAstFields(cls.fields, diags);
					}
				case TDInterface(_), TDEnum(_), TDAbstract(_), TDTypedef(_):
			}
			di = di + 1;
		}
	}

	static function validateAstFields(fields:Array<FieldDecl>, diags:Array<Diagnostic>):Void {
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			if (!f.isExtern) {
				switch (f.kind) {
					case FKVar(_, _, _, init):
						if (init != null) {
							var scopes:Array<HashMap<String, String>> = [new HashMap<String, String>()];
							walkAstExpr(init, scopes, diags);
						}
					case FKFinal(_, init):
						if (init != null) {
							var scopes:Array<HashMap<String, String>> = [new HashMap<String, String>()];
							walkAstExpr(init, scopes, diags);
						}
					case FKFunc(_, params, _, body):
						if (body != null) {
							var paramScope = new HashMap<String, String>();
							var pi = 0;
							while (pi < params.length) {
								paramScope.set(params[pi].name, "");
								pi = pi + 1;
							}
							var scopes:Array<HashMap<String, String>> = [paramScope];
							walkAstExpr(body, scopes, diags);
						}
				}
			}
			i = i + 1;
		}
	}

	static function walkAstExpr(e:Expr, scopes:Array<HashMap<String, String>>, diags:Array<Diagnostic>):Void {
		switch (e.kind) {
			case EInt(_, _), EFloat(_), EString(_), ERegex(_, _), EBool(_),
				ENull, EIdent(_), EThis, ESuper, EBreak, EContinue:
			case EInterpString(parts):
				var pi = 0;
				while (pi < parts.length) {
					switch (parts[pi]) {
						case EIPText(_):
						case EIPExpr(inner):
							walkAstExpr(inner, scopes, diags);
					}
					pi = pi + 1;
				}
			case EField(target, _, _):
				walkAstExpr(target, scopes, diags);
			case EIndex(target, index):
				walkAstExpr(target, scopes, diags);
				walkAstExpr(index, scopes, diags);
			case EArray(elements):
				walkAstExprArr(elements, scopes, diags);
			case EMap(entries):
				var mi = 0;
				while (mi < entries.length) {
					var entry:MapEntry = entries[mi];
					walkAstExpr(entry.key, scopes, diags);
					walkAstExpr(entry.value, scopes, diags);
					mi = mi + 1;
				}
			case EObject(fields):
				var oi = 0;
				while (oi < fields.length) {
					var of:ObjectField = fields[oi];
					walkAstExpr(of.value, scopes, diags);
					oi = oi + 1;
				}
			case ENew(_, args):
				walkAstExprArr(args, scopes, diags);
			case ECall(callee, args):
				checkAstSourceCall(callee, args, diags);
				checkAstAssignArgExpression(callee, args, diags);
				checkAstStringIndexCall(callee, args, scopes, diags);
				walkAstExpr(callee, scopes, diags);
				walkAstExprArr(args, scopes, diags);
			case EBinOp(_, lhs, rhs):
				walkAstExpr(lhs, scopes, diags);
				walkAstExpr(rhs, scopes, diags);
			case EUnOp(_, _, operand):
				walkAstExpr(operand, scopes, diags);
			case EParent(inner):
				walkAstExpr(inner, scopes, diags);
			case EBlock(stmts):
				scopes.push(new HashMap<String, String>());
				walkAstExprArr(stmts, scopes, diags);
				scopes.pop();
			case EIf(cond, thenBranch, elseBranch):
				walkAstExpr(cond, scopes, diags);
				walkAstExpr(thenBranch, scopes, diags);
				if (elseBranch != null) {
					walkAstExpr(elseBranch, scopes, diags);
				}
			case ETernary(cond, thenBranch, elseBranch):
				walkAstExpr(cond, scopes, diags);
				walkAstExpr(thenBranch, scopes, diags);
				walkAstExpr(elseBranch, scopes, diags);
			case ESwitch(subject, cases, defaultBody):
				walkAstExpr(subject, scopes, diags);
				var ci = 0;
				while (ci < cases.length) {
					var sc:SwitchCase = cases[ci];
					scopes.push(new HashMap<String, String>());
					if (sc.guard != null) {
						walkAstExpr(sc.guard, scopes, diags);
					}
					walkAstExpr(sc.body, scopes, diags);
					scopes.pop();
					ci = ci + 1;
				}
				if (defaultBody != null) {
					scopes.push(new HashMap<String, String>());
					walkAstExpr(defaultBody, scopes, diags);
					scopes.pop();
				}
			case EFor(varName, iter, body):
				walkAstExpr(iter, scopes, diags);
				var fScope = new HashMap<String, String>();
				fScope.set(varName, "");
				scopes.push(fScope);
				walkAstExpr(body, scopes, diags);
				scopes.pop();
			case EWhile(cond, body, _):
				walkAstExpr(cond, scopes, diags);
				walkAstExpr(body, scopes, diags);
			case EReturn(value):
				if (value != null) {
					walkAstExpr(value, scopes, diags);
				}
			case ETry(body, catches):
				walkAstExpr(body, scopes, diags);
				var ki = 0;
				while (ki < catches.length) {
					var cc:CatchClause = catches[ki];
					var cScope = new HashMap<String, String>();
					cScope.set(cc.name, "");
					scopes.push(cScope);
					walkAstExpr(cc.body, scopes, diags);
					scopes.pop();
					ki = ki + 1;
				}
			case EThrow(value):
				walkAstExpr(value, scopes, diags);
			case ELocalVar(name, isFinal, _, init):
				var curScope = scopes[scopes.length - 1];
				var lit = isFinal ? nonAsciiLiteralOf(init) : null;
				curScope.set(name, lit == null ? "" : lit);
				if (init != null) {
					walkAstExpr(init, scopes, diags);
				}
			case EFunction(_, _, params, _, body):
				var fnScope = new HashMap<String, String>();
				var fpi = 0;
				while (fpi < params.length) {
					var fp:FuncParam = params[fpi];
					fnScope.set(fp.name, "");
					fpi = fpi + 1;
				}
				scopes.push(fnScope);
				walkAstExpr(body, scopes, diags);
				scopes.pop();
			case ECast(inner, ty):
				if (ty == null) {
					diags.push(Diagnostics.warning(
						DiagCode.DCBoringRule("V05"),
						"DynamicValue: cast without a target type; the translatable subset declares types",
						e.span
					));
				}
				walkAstExpr(inner, scopes, diags);
			case ETypeCheck(inner, _):
				walkAstExpr(inner, scopes, diags);
			case EUntyped(inner):
				diags.push(Diagnostics.warning(
					DiagCode.DCBoringRule("V05"),
					"DynamicValue: untyped block; the translatable subset declares types",
					e.span
				));
				walkAstExpr(inner, scopes, diags);
			case EMeta(_, inner):
				walkAstExpr(inner, scopes, diags);
		}
	}

	static function walkAstExprArr(arr:Array<Expr>, scopes:Array<HashMap<String, String>>, diags:Array<Diagnostic>):Void {
		var i = 0;
		while (i < arr.length) {
			walkAstExpr(arr[i], scopes, diags);
			i = i + 1;
		}
	}

	static function astParenStripped(e:Expr):Expr {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case EParent(inner):
					cur = inner;
				case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
					EBool(_), ENull, EIdent(_), EThis, ESuper, EField(_, _, _),
					EIndex(_, _), EArray(_), EMap(_), EObject(_), ENew(_, _),
					ECall(_, _), EBinOp(_, _, _), EUnOp(_, _, _), EBlock(_),
					EIf(_, _, _), ETernary(_, _, _), ESwitch(_, _, _), EFor(_, _, _),
					EWhile(_, _, _), EBreak, EContinue, EReturn(_), ETry(_, _),
					EThrow(_), ELocalVar(_, _, _, _), EFunction(_, _, _, _, _),
					ECast(_, _), ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
					return cur;
			}
		}
		return cur;
	}

	static function isAstCopyCallee(callee:Expr):Bool {
		var res = false;
		switch (callee.kind) {
			case EField(_, name, _):
				res = name == "copy";
			case EIdent(name):
				res = name == "copy";
			case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
				EBool(_), ENull, EThis, ESuper, EIndex(_, _), EArray(_), EMap(_),
				EObject(_), ENew(_, _), ECall(_, _), EBinOp(_, _, _), EUnOp(_, _, _),
				EParent(_), EBlock(_), EIf(_, _, _), ETernary(_, _, _), ESwitch(_, _, _),
				EFor(_, _, _), EWhile(_, _, _), EBreak, EContinue, EReturn(_),
				ETry(_, _), EThrow(_), ELocalVar(_, _, _, _), EFunction(_, _, _, _, _),
				ECast(_, _), ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
				res = false;
		}
		return res;
	}

	static function isAstAssignArg(arg:Expr):Bool {
		var inner = astParenStripped(arg);
		var res = false;
		switch (inner.kind) {
			case EBinOp(op, _, _):
				switch (op) {
					case BOAssign:
						res = true;
					case BOAdd, BOSub, BOMul, BODiv, BOMod, BOAnd, BOOr, BOEq, BONe,
						BOLt, BOLe, BOGt, BOGe, BOBitAnd, BOBitOr, BOBitXor, BOShl,
						BOShr, BOUShr, BONullCoalesce, BOInterval, BOIn, BOAssignOp(_):
						res = false;
				}
			case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
				EBool(_), ENull, EIdent(_), EThis, ESuper, EField(_, _, _),
				EIndex(_, _), EArray(_), EMap(_), EObject(_), ENew(_, _),
				ECall(_, _), EUnOp(_, _, _), EParent(_), EBlock(_), EIf(_, _, _),
				ETernary(_, _, _), ESwitch(_, _, _), EFor(_, _, _), EWhile(_, _, _),
				EBreak, EContinue, EReturn(_), ETry(_, _), EThrow(_),
				ELocalVar(_, _, _, _), EFunction(_, _, _, _, _), ECast(_, _),
				ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
				res = false;
		}
		return res;
	}

	static function checkAstAssignArgExpression(callee:Expr, args:Array<Expr>, diags:Array<Diagnostic>):Void {
		if (isAstCopyCallee(callee)) {
			return;
		}
		var i = 0;
		while (i < args.length) {
			if (isAstAssignArg(args[i])) {
				diags.push(Diagnostics.warning(
					DiagCode.DCBoringRule("V17"),
					"AssignArgExpression: assignment expressions in call arguments belong to the record copy construct only",
					args[i].span
				));
			}
			i = i + 1;
		}
	}

	static function isAstFunctionLiteral(e:Expr):Bool {
		var inner = astParenStripped(e);
		var res = false;
		switch (inner.kind) {
			case EFunction(_, _, _, _, _):
				res = true;
			case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
				EBool(_), ENull, EIdent(_), EThis, ESuper, EField(_, _, _),
				EIndex(_, _), EArray(_), EMap(_), EObject(_), ENew(_, _),
				ECall(_, _), EBinOp(_, _, _), EUnOp(_, _, _), EParent(_),
				EBlock(_), EIf(_, _, _), ETernary(_, _, _), ESwitch(_, _, _),
				EFor(_, _, _), EWhile(_, _, _), EBreak, EContinue, EReturn(_),
				ETry(_, _), EThrow(_), ELocalVar(_, _, _, _), ECast(_, _),
				ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
				res = false;
		}
		return res;
	}

	static function isAstIdent(e:Expr):Bool {
		var inner = astParenStripped(e);
		var res = false;
		switch (inner.kind) {
			case EIdent(_):
				res = true;
			case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
				EBool(_), ENull, EThis, ESuper, EField(_, _, _), EIndex(_, _),
				EArray(_), EMap(_), EObject(_), ENew(_, _), ECall(_, _),
				EBinOp(_, _, _), EUnOp(_, _, _), EParent(_), EBlock(_), EIf(_, _, _),
				ETernary(_, _, _), ESwitch(_, _, _), EFor(_, _, _), EWhile(_, _, _),
				EBreak, EContinue, EReturn(_), ETry(_, _), EThrow(_),
				ELocalVar(_, _, _, _), EFunction(_, _, _, _, _), ECast(_, _),
				ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
				res = false;
		}
		return res;
	}

	static function checkAstSourceCall(callee:Expr, args:Array<Expr>, diags:Array<Diagnostic>):Void {
		switch (callee.kind) {
			case EField(receiver, name, _):
				if (name == "allEnums" || name == "enumConstructor" || name == "createEnum") {
					switch (receiver.kind) {
						case EIdent(root):
							if (root == "Type") {
								if (name == "createEnum" && (args.length != 2 || !isAstIdent(args[0]))) {
									diags.push(Diagnostics.warning(
										DiagCode.DCBoringRule("V03"),
										"Reflection: Type.createEnum accepts the two-argument form only",
										callee.span
									));
								}
								if (name == "allEnums" && (args.length != 1 || !isAstIdent(args[0]))) {
									diags.push(Diagnostics.warning(
										DiagCode.DCBoringRule("V03"),
										"Reflection: Type.allEnums accepts an enum type reference only",
										callee.span
									));
								}
								return;
							}
						case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
							EBool(_), ENull, EThis, ESuper, EField(_, _, _), EIndex(_, _),
							EArray(_), EMap(_), EObject(_), ENew(_, _), ECall(_, _),
							EBinOp(_, _, _), EUnOp(_, _, _), EParent(_), EBlock(_), EIf(_, _, _),
							ETernary(_, _, _), ESwitch(_, _, _), EFor(_, _, _), EWhile(_, _, _),
							EBreak, EContinue, EReturn(_), ETry(_, _), EThrow(_),
							ELocalVar(_, _, _, _), EFunction(_, _, _, _, _), ECast(_, _),
							ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
					}
				}
				if (name == "sort") {
					if (args.length > 0) {
						diags.push(Diagnostics.warning(
							DiagCode.DCBoringRule("V02"),
							"FunctionalIteration: comparator sort rewrites to a plain loop before translation",
							callee.span
						));
					}
					return;
				}
				if (isClosedListMethod(name)) {
					if (args.length == 1 && isAstFunctionLiteral(args[0])) {
						return;
					}
					diags.push(Diagnostics.warning(
						DiagCode.DCBoringRule("V02"),
						"FunctionalIteration: collection pipeline methods accept inline function literals only",
						callee.span
					));
					return;
				}
				switch (receiver.kind) {
					case EIdent(root):
						if (root == "Reflect" || root == "Type") {
							diags.push(Diagnostics.warning(
								DiagCode.DCBoringRule("V03"),
								"Reflection: " + root + "." + name + " has no translation with identical behavior",
								callee.span
							));
						}
					case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
						EBool(_), ENull, EThis, ESuper, EField(_, _, _), EIndex(_, _),
						EArray(_), EMap(_), EObject(_), ENew(_, _), ECall(_, _),
						EBinOp(_, _, _), EUnOp(_, _, _), EParent(_), EBlock(_), EIf(_, _, _),
						ETernary(_, _, _), ESwitch(_, _, _), EFor(_, _, _), EWhile(_, _, _),
						EBreak, EContinue, EReturn(_), ETry(_, _), EThrow(_),
						ELocalVar(_, _, _, _), EFunction(_, _, _, _, _), ECast(_, _),
						ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
				}
			case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
				EBool(_), ENull, EIdent(_), EThis, ESuper, EIndex(_, _),
				EArray(_), EMap(_), EObject(_), ENew(_, _), ECall(_, _),
				EBinOp(_, _, _), EUnOp(_, _, _), EParent(_), EBlock(_), EIf(_, _, _),
				ETernary(_, _, _), ESwitch(_, _, _), EFor(_, _, _), EWhile(_, _, _),
				EBreak, EContinue, EReturn(_), ETry(_, _), EThrow(_),
				ELocalVar(_, _, _, _), EFunction(_, _, _, _, _), ECast(_, _),
				ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
		}
	}

	static function checkAstStringIndexCall(callee:Expr, args:Array<Expr>, scopes:Array<HashMap<String, String>>, diags:Array<Diagnostic>):Void {
		switch (callee.kind) {
			case EField(subject, field, _):
				switch (subject.kind) {
					case EIdent(subjName):
						if (subjName == "StringTools") {
							if (field == "fastCodeAt") {
								diags.push(Diagnostics.warning(
									DiagCode.DCBoringRule("V18"),
									"NonAsciiStringIndex: StringTools.fastCodeAt reads storage units with no content meaning; use std.UString.at",
									subject.span
								));
							}
							if (field == "fromCharCode") {
								diags.push(Diagnostics.warning(
									DiagCode.DCBoringRule("V18"),
									"NonAsciiStringIndex: StringTools.fromCharCode writes one utf-16 code unit; use std.UString.fromCodePoint",
									subject.span
								));
							}
						}
					case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
						EBool(_), ENull, EThis, ESuper, EField(_, _, _), EIndex(_, _),
						EArray(_), EMap(_), EObject(_), ENew(_, _), ECall(_, _),
						EBinOp(_, _, _), EUnOp(_, _, _), EParent(_), EBlock(_), EIf(_, _, _),
						ETernary(_, _, _), ESwitch(_, _, _), EFor(_, _, _), EWhile(_, _, _),
						EBreak, EContinue, EReturn(_), ETry(_, _), EThrow(_),
						ELocalVar(_, _, _, _), EFunction(_, _, _, _, _), ECast(_, _),
						ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
				}
				if (isStringIndexCallee(field)) {
					var target = astParenStripped(subject);
					switch (target.kind) {
						case EString(literal):
							if (!isAsciiOnly(literal)) {
								diags.push(Diagnostics.warning(
									DiagCode.DCBoringRule("V18"),
									"NonAsciiStringIndex: string index access requires ascii content; non-ascii content uses std.UString: " + field,
									target.span
								));
							}
						case EIdent(name):
							var lit = scopedNonAsciiLiteral(name, scopes);
							if (lit != null) {
								diags.push(Diagnostics.warning(
									DiagCode.DCBoringRule("V18"),
									"NonAsciiStringIndex: string index access requires ascii content; non-ascii content uses std.UString: " + field,
									target.span
								));
							}
						case EInt(_, _), EFloat(_), EInterpString(_), ERegex(_, _),
							EBool(_), ENull, EThis, ESuper, EField(_, _, _), EIndex(_, _),
							EArray(_), EMap(_), EObject(_), ENew(_, _), ECall(_, _),
							EBinOp(_, _, _), EUnOp(_, _, _), EParent(_), EBlock(_), EIf(_, _, _),
							ETernary(_, _, _), ESwitch(_, _, _), EFor(_, _, _), EWhile(_, _, _),
							EBreak, EContinue, EReturn(_), ETry(_, _), EThrow(_),
							ELocalVar(_, _, _, _), EFunction(_, _, _, _, _), ECast(_, _),
							ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
					}
				}
				if (field == "fromCharCode" && args.length > 0) {
					switch (subject.kind) {
						case EIdent(subjName):
							if (subjName == "String") {
								switch (args[0].kind) {
									case EInt(raw, _):
										var code = Std.parseInt(raw);
										if (code == null || code < 0 || code > 0xFF) {
											diags.push(Diagnostics.warning(
												DiagCode.DCBoringRule("V18"),
												"NonAsciiStringIndex: String.fromCharCode accepts wire bytes 0..255; code points use std.UString.fromCodePoint",
												args[0].span
											));
										}
									case EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
										EBool(_), ENull, EIdent(_), EThis, ESuper, EField(_, _, _),
										EIndex(_, _), EArray(_), EMap(_), EObject(_), ENew(_, _),
										ECall(_, _), EBinOp(_, _, _), EUnOp(_, _, _), EParent(_),
										EBlock(_), EIf(_, _, _), ETernary(_, _, _), ESwitch(_, _, _),
										EFor(_, _, _), EWhile(_, _, _), EBreak, EContinue, EReturn(_),
										ETry(_, _), EThrow(_), ELocalVar(_, _, _, _),
										EFunction(_, _, _, _, _), ECast(_, _), ETypeCheck(_, _),
										EUntyped(_), EMeta(_, _):
								}
							}
						case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
							EBool(_), ENull, EThis, ESuper, EField(_, _, _), EIndex(_, _),
							EArray(_), EMap(_), EObject(_), ENew(_, _), ECall(_, _),
							EBinOp(_, _, _), EUnOp(_, _, _), EParent(_), EBlock(_), EIf(_, _, _),
							ETernary(_, _, _), ESwitch(_, _, _), EFor(_, _, _), EWhile(_, _, _),
							EBreak, EContinue, EReturn(_), ETry(_, _), EThrow(_),
							ELocalVar(_, _, _, _), EFunction(_, _, _, _, _), ECast(_, _),
							ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
					}
				}
			case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _),
				EBool(_), ENull, EIdent(_), EThis, ESuper, EIndex(_, _),
				EArray(_), EMap(_), EObject(_), ENew(_, _), ECall(_, _),
				EBinOp(_, _, _), EUnOp(_, _, _), EParent(_), EBlock(_), EIf(_, _, _),
				ETernary(_, _, _), ESwitch(_, _, _), EFor(_, _, _), EWhile(_, _, _),
				EBreak, EContinue, EReturn(_), ETry(_, _), EThrow(_),
				ELocalVar(_, _, _, _), EFunction(_, _, _, _, _), ECast(_, _),
				ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
		}
	}

	static function isClosedListMethod(name:String):Bool {
		if (name == "map") return true;
		if (name == "filter") return true;
		if (name == "forEach") return true;
		if (name == "associate") return true;
		if (name == "sortedBy") return true;
		if (name == "any") return true;
		if (name == "all") return true;
		if (name == "firstOrNull") return true;
		if (name == "sumOfInt") return true;
		if (name == "sumOfFloat") return true;
		if (name == "mapNotNull") return true;
		if (name == "flatMap") return true;
		if (name == "groupBy") return true;
		return false;
	}

	static function isStringIndexCallee(name:String):Bool {
		if (name == "charCodeAt") return true;
		if (name == "charAt") return true;
		if (name == "codePointAt") return true;
		if (name == "substring") return true;
		if (name == "substr") return true;
		if (name == "indexOf") return true;
		if (name == "lastIndexOf") return true;
		return false;
	}

	static function nonAsciiLiteralOf(init:Null<Expr>):Null<String> {
		if (init == null) {
			return null;
		}
		var res:Null<String> = null;
		switch (init.kind) {
			case EString(literal):
				res = isAsciiOnly(literal) ? null : literal;
			case EInt(_, _), EFloat(_), EInterpString(_), ERegex(_, _), EBool(_),
				ENull, EIdent(_), EThis, ESuper, EField(_, _, _), EIndex(_, _),
				EArray(_), EMap(_), EObject(_), ENew(_, _), ECall(_, _),
				EBinOp(_, _, _), EUnOp(_, _, _), EParent(_), EBlock(_), EIf(_, _, _),
				ETernary(_, _, _), ESwitch(_, _, _), EFor(_, _, _), EWhile(_, _, _),
				EBreak, EContinue, EReturn(_), ETry(_, _), EThrow(_),
				ELocalVar(_, _, _, _), EFunction(_, _, _, _, _), ECast(_, _),
				ETypeCheck(_, _), EUntyped(_), EMeta(_, _):
				res = null;
		}
		return res;
	}

	static function scopedNonAsciiLiteral(name:String, scopes:Array<HashMap<String, String>>):Null<String> {
		var depth = scopes.length - 1;
		while (depth >= 0) {
			var scope = scopes[depth];
			if (scope.exists(name)) {
				var literal = scope.get(name);
				return literal != null && literal.length > 0 ? literal : null;
			}
			depth = depth - 1;
		}
		return null;
	}

	static function isAsciiOnly(value:String):Bool {
		var i = 0;
		while (i < value.length) {
			var ch = value.charCodeAt(i);
			if (ch != null && ch > 0x7F) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	// ---- Pass 2: Typed AST ----

	static function validateModule(mod:TypedModule, diags:Array<Diagnostic>):Void {
		var ti = 0;
		while (ti < mod.types.length) {
			switch (mod.types[ti]) {
				case TTDClass(c):
					validateClass(c, diags);
				case TTDInterface(c):
					validateClass(c, diags);
				case TTDEnum(_), TTDAbstract(_), TTDTypedef(_):
					
			}
			ti = ti + 1;
		}
	}

	static function validateClass(c:TypedClassDecl, diags:Array<Diagnostic>):Void {
		if (c.isExtern) {
			return;
		}
		if (c.ctor != null) {
			validateField(c.ctor, diags);
		}
		var i = 0;
		while (i < c.fields.length) {
			validateField(c.fields[i], diags);
			i = i + 1;
		}
		var s = 0;
		while (s < c.statics.length) {
			validateField(c.statics[s], diags);
			s = s + 1;
		}
	}

	static function validateMethodField(f:TypedField, func:typer.TypedAst.TypedFunc, diags:Array<Diagnostic>):Void {
		var ai = 0;
		while (ai < func.args.length) {
			checkNoDynamicType(func.args[ai].ty, func.args[ai].span, "parameter " + func.args[ai].name, diags);
			ai = ai + 1;
		}
		checkNoDynamicType(func.retTy, f.span, "return type of " + f.name, diags);
		validateExprOpt(func.body, 0, diags);
	}

	static function validateField(f:TypedField, diags:Array<Diagnostic>):Void {
		if (f.isExtern) {
			return;
		}
		// V05 DynamicValue: no Dynamic in field signature
		checkNoDynamicType(f.ty, f.span, "field " + f.name, diags);
		switch (f.kind) {
			case TFKVar(_, _):
				validateExprOpt(f.init, 0, diags);
			case TFKMethod(func):
				validateMethodField(f, func, diags);
		}
	}

	static function isDynamicTy(ty:Ty):Bool {
		var res = false;
		switch (TyUtil.followMono(ty)) {
			case TyDynamic(_):
				res = true;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyFn(_, _), TyParam(_), TyMono(_), TyTypeRef(_), TyError:
				res = false;
		}
		return res;
	}

	static function validateExprArr(arr:Array<TypedExpr>, loopDepth:Int, diags:Array<Diagnostic>):Void {
		var i = 0;
		while (i < arr.length) {
			validateExpr(arr[i], loopDepth, diags);
			i = i + 1;
		}
	}

	static function validateExprCases(cases:Array<typer.TypedAst.TypedSwitchCase>, loopDepth:Int, diags:Array<Diagnostic>):Void {
		var ci = 0;
		while (ci < cases.length) {
			var c = cases[ci];
			var vi = 0;
			while (vi < c.values.length) {
				validateExpr(c.values[vi], loopDepth, diags);
				vi = vi + 1;
			}
			validateExpr(c.body, loopDepth, diags);
			ci = ci + 1;
		}
	}

	static function validateExprCatches(catches:Array<typer.TypedAst.TypedCatch>, loopDepth:Int, diags:Array<Diagnostic>):Void {
		var ci = 0;
		while (ci < catches.length) {
			// V14 DynamicCatch: catch variable typed Dynamic
			if (isDynamicTy(catches[ci].local.ty)) {
				diags.push(Diagnostics.warning(
					DiagCode.DCBoringRule("V14"),
					"DynamicCatch: catch variable is typed Dynamic; catch clauses name the exception type",
					catches[ci].local.span
				));
			}
			validateExpr(catches[ci].body, loopDepth, diags);
			ci = ci + 1;
		}
	}

	static function validateExprFields(fields:Array<typer.TypedAst.TypedObjectField>, loopDepth:Int, diags:Array<Diagnostic>):Void {
		var i = 0;
		while (i < fields.length) {
			validateExpr(fields[i].expr, loopDepth, diags);
			i = i + 1;
		}
	}

	static function validateExprOpt(e:Null<TypedExpr>, loopDepth:Int, diags:Array<Diagnostic>):Void {
		if (e != null) {
			validateExpr(e, loopDepth, diags);
		}
	}

	static function unwrapEnumIndexTy(subj:TypedExpr):Ty {
		var res = subj.ty;
		switch (subj.kind) {
			case TEnumIndex(inner):
				res = inner.ty;
			case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _), TUnOp(_, _, _),
				TField(_, _, _), TTypeExpr(_), TCall(_, _), TNew(_, _, _),
				TFunction(_), TVar(_, _), TBlock(_), TIf(_, _, _), TWhile(_, _, _),
				TSwitch(_, _, _), TTry(_, _), TReturn(_), TThrow(_), TBreak,
				TContinue, TCast(_, _), TArrayDecl(_), TObjectDecl(_), TMeta(_, _),
				TEnumParameter(_, _, _, _):
				
		}
		return res;
	}

	static function isTypedFunctionLiteral(e:TypedExpr):Bool {
		var cur = e;
		var done = false;
		while (!done) {
			switch (cur.kind) {
				case TMeta(_, inner):
					cur = inner;
				case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _), TUnOp(_, _, _),
					TField(_, _, _), TTypeExpr(_), TCall(_, _), TNew(_, _, _),
					TFunction(_), TVar(_, _), TBlock(_), TIf(_, _, _), TWhile(_, _, _),
					TSwitch(_, _, _), TTry(_, _), TReturn(_), TThrow(_), TBreak,
					TContinue, TCast(_, _), TArrayDecl(_), TObjectDecl(_),
					TEnumIndex(_), TEnumParameter(_, _, _, _):
					done = true;
			}
		}
		var res = false;
		switch (cur.kind) {
			case TFunction(_):
				res = true;
			case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _), TUnOp(_, _, _),
				TField(_, _, _), TTypeExpr(_), TCall(_, _), TNew(_, _, _),
				TVar(_, _), TBlock(_), TIf(_, _, _), TWhile(_, _, _),
				TSwitch(_, _, _), TTry(_, _), TReturn(_), TThrow(_), TBreak,
				TContinue, TCast(_, _), TArrayDecl(_), TObjectDecl(_),
				TMeta(_, _), TEnumIndex(_), TEnumParameter(_, _, _, _):
				res = false;
		}
		return res;
	}

	static function checkFieldV02(target:TypedExpr, fieldName:String, span:Span, diags:Array<Diagnostic>):Void {
		if ((isBannedCollectionMethod(fieldName) || isClosedListMethod(fieldName)) && isArrayLike(target.ty)) {
			diags.push(Diagnostics.warning(
				DiagCode.DCBoringRule("V02"),
				"FunctionalIteration: banned collection method '." + fieldName + "()' on Array",
				span
			));
		}
	}

	static function checkNewV13(clsName:String, span:Span, diags:Array<Diagnostic>):Void {
		if (clsName == "haxe.ds.Map" || clsName == "haxe.ds.StringMap" || clsName == "haxe.ds.IntMap" || clsName == "haxe.ds.ObjectMap" || clsName == "haxe.ds.HashMap") {
			diags.push(Diagnostics.warning(
				DiagCode.DCBoringRule("V13"),
				"HashMapCollection: use std.HashMap or std.SortedMap instead of " + clsName,
				span
			));
		}
	}

	static function checkClosureV08(loopDepth:Int, span:Span, diags:Array<Diagnostic>):Void {
		if (loopDepth > 0) {
			diags.push(Diagnostics.warning(
				DiagCode.DCBoringRule("V08"),
				"LoopBodyClosure: function value inside a loop body",
				span
			));
		}
	}

	static function checkSwitchV15(subj:TypedExpr, defB:Null<TypedExpr>, diags:Array<Diagnostic>):Void {
		var rawSubjTy = unwrapEnumIndexTy(subj);
		if (defB != null && isEnumType(rawSubjTy)) {
			diags.push(Diagnostics.warning(
				DiagCode.DCBoringRule("V15"),
				"EnumDefaultArm: switch over an enum carries a default arm; enum switches list every variant",
				defB.span
			));
		}
	}

	static function checkCastV05(targetTy:Ty, span:Span, diags:Array<Diagnostic>):Void {
		if (isDynamicTy(targetTy)) {
			diags.push(Diagnostics.warning(
				DiagCode.DCBoringRule("V05"),
				"DynamicValue: cast without a target type; the translatable subset declares types",
				span
			));
		}
	}

	static function validateExpr(e:TypedExpr, loopDepth:Int, diags:Array<Diagnostic>):Void {
		switch (e.kind) {
			case TConst(_), TLocal(_), TTypeExpr(_), TBreak, TContinue:
				
			case TArray(t, idx):
				validateExpr(t, loopDepth, diags);
				validateExpr(idx, loopDepth, diags);
			case TBinOp(_, lhs, rhs):
				validateExpr(lhs, loopDepth, diags);
				validateExpr(rhs, loopDepth, diags);
			case TUnOp(_, _, opd):
				validateExpr(opd, loopDepth, diags);
			case TField(target, fieldName, _):
				checkFieldV02(target, fieldName, e.span, diags);
				validateExpr(target, loopDepth, diags);
			case TCall(callee, args):
				switch (callee.kind) {
					case TField(target, fieldName, _):
						if (isClosedListMethod(fieldName) && isArrayLike(target.ty) && args.length == 1 && isTypedFunctionLiteral(args[0])) {
							validateExpr(target, loopDepth, diags);
							validateExprArr(args, loopDepth, diags);
						} else {
							validateExpr(callee, loopDepth, diags);
							validateExprArr(args, loopDepth, diags);
						}
					case TConst(_), TLocal(_), TArray(_, _), TBinOp(_, _, _), TUnOp(_, _, _),
						TCall(_, _), TNew(_, _, _), TFunction(_), TVar(_, _), TBlock(_),
						TIf(_, _, _), TWhile(_, _, _), TSwitch(_, _, _), TTry(_, _),
						TReturn(_), TBreak, TContinue, TThrow(_), TCast(_, _),
						TArrayDecl(_), TObjectDecl(_), TTypeExpr(_), TMeta(_, _),
						TEnumIndex(_), TEnumParameter(_, _, _, _):
						validateExpr(callee, loopDepth, diags);
						validateExprArr(args, loopDepth, diags);
				}
			case TNew(clsName, _, args):
				checkNewV13(clsName, e.span, diags);
				validateExprArr(args, loopDepth, diags);
			case TFunction(func):
				checkClosureV08(loopDepth, e.span, diags);
				validateExprOpt(func.body, 0, diags);
			case TVar(v, init):
				checkNoDynamicType(v.ty, v.span, "local " + v.name, diags);
				validateExprOpt(init, loopDepth, diags);
			case TBlock(stmts):
				validateExprArr(stmts, loopDepth, diags);
			case TIf(cond, thenB, elseB):
				validateExpr(cond, loopDepth, diags);
				validateExpr(thenB, loopDepth, diags);
				validateExprOpt(elseB, loopDepth, diags);
			case TWhile(cond, body, _):
				validateExpr(cond, loopDepth, diags);
				validateExpr(body, loopDepth + 1, diags);
			case TSwitch(subj, cases, defB):
				checkSwitchV15(subj, defB, diags);
				validateExpr(subj, loopDepth, diags);
				validateExprCases(cases, loopDepth, diags);
				validateExprOpt(defB, loopDepth, diags);
			case TTry(body, catches):
				validateExpr(body, loopDepth, diags);
				validateExprCatches(catches, loopDepth, diags);
			case TReturn(v):
				validateExprOpt(v, loopDepth, diags);
			case TThrow(v):
				validateExpr(v, loopDepth, diags);
			case TCast(inner, targetTy):
				checkCastV05(targetTy, e.span, diags);
				validateExpr(inner, loopDepth, diags);
			case TArrayDecl(elems):
				validateExprArr(elems, loopDepth, diags);
			case TObjectDecl(fields):
				validateExprFields(fields, loopDepth, diags);
			case TMeta(_, inner):
				validateExpr(inner, loopDepth, diags);
			case TEnumIndex(inner):
				validateExpr(inner, loopDepth, diags);
			case TEnumParameter(inner, _, _, _):
				validateExpr(inner, loopDepth, diags);
		}
	}

	static function validateAstRules(ast:FileAst, diags:Array<Diagnostic>):Void {
		var i = 0;
		while (i < ast.imports.length) {
			var imp = ast.imports[i];
			var joined = imp.path.join(".");
			if (joined == "haxe.ds.Map" || joined == "haxe.ds.StringMap" || joined == "haxe.ds.IntMap" || joined == "haxe.ds.ObjectMap" || joined == "haxe.ds.HashMap") {
				diags.push(Diagnostics.warning(
					DiagCode.DCBoringRule("V13"),
					"HashMapCollection: haxe.ds.Map and its implementations have no translation",
					imp.span
				));
			}
			i = i + 1;
		}
	}

	static function checkNoBannedClassName(clsName:String, span:Span, context:String, diags:Array<Diagnostic>):Void {
		if (clsName == "haxe.ds.Map" || clsName == "haxe.ds.StringMap" || clsName == "haxe.ds.IntMap" || clsName == "haxe.ds.ObjectMap" || clsName == "haxe.ds.HashMap") {
			diags.push(Diagnostics.warning(
				DiagCode.DCBoringRule("V13"),
				"HashMapCollection: " + clsName + " has no translation in " + context,
				span
			));
		}
	}

	static function checkNoBannedAbstractName(absName:String, span:Span, context:String, diags:Array<Diagnostic>):Void {
		if (absName == "haxe.ds.Map") {
			diags.push(Diagnostics.warning(
				DiagCode.DCBoringRule("V13"),
				"HashMapCollection: haxe.ds.Map has no translation in " + context,
				span
			));
		}
	}

	static function checkNoDynamicType(ty:Ty, span:Span, context:String, diags:Array<Diagnostic>):Void {
		switch (TyUtil.followMono(ty)) {
			case TyDynamic(_):
				diags.push(Diagnostics.warning(
					DiagCode.DCBoringRule("V05"),
					"DynamicValue: Dynamic type is disallowed in " + context,
					span
				));
			case TyClass(clsName, _):
				checkNoBannedClassName(clsName, span, context, diags);
			case TyAbstract(absName, _, _):
				checkNoBannedAbstractName(absName, span, context, diags);
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyInterface(_, _), TyEnum(_, _), TyTypedef(_, _, _),
				TyAnon(_), TyFn(_, _), TyParam(_), TyMono(_), TyTypeRef(_), TyError:
				
		}
	}

	static function isBannedCollectionMethod(name:String):Bool {
		if (name == "find") return true;
		if (name == "map") return true;
		if (name == "filter") return true;
		if (name == "reduce") return true;
		if (name == "forEach") return true;
		if (name == "some") return true;
		if (name == "every") return true;
		if (name == "flatMap") return true;
		if (name == "includes") return true;
		if (name == "findIndex") return true;
		return false;
	}

	static function isArrayLike(ty:Ty):Bool {
		var res = false;
		switch (TyUtil.follow(ty)) {
			case TyClass(n, _):
				res = n == "Array" || n == "haxe.ds.ReadOnlyArray";
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyInterface(_, _), TyEnum(_, _), TyAbstract(_, _, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
				TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = false;
		}
		return res;
	}

	static function isEnumType(ty:Ty):Bool {
		var res = false;
		switch (TyUtil.follow(ty)) {
			case TyEnum(_, _):
				res = true;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyAbstract(_, _, _),
				TyTypedef(_, _, _), TyAnon(_), TyFn(_, _), TyParam(_),
				TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				res = false;
		}
		return res;
	}
}
