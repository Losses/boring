package typer;

import typer.Ast.FileAst;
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
import typer.TypedAst.TypedTypeDecl;
import typer.Types.Ty;
import typer.Types.TyUtil;

/**
 * Boring V01-V20 semantic rule validator operating over TypedProgram + FileAst.
 */
class Validator {
	public static function validate(program:TypedProgram, asts:Array<FileAst>, diags:Array<Diagnostic>):Int {
		var before = diags.length;
		var mi = 0;
		while (mi < program.modules.length) {
			validateModule(program.modules[mi], diags);
			mi = mi + 1;
		}
		var ai = 0;
		while (ai < asts.length) {
			validateAstRules(asts[ai], diags);
			ai = ai + 1;
		}
		return diags.length - before;
	}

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

	static function checkFieldV02(target:TypedExpr, fieldName:String, span:Span, diags:Array<Diagnostic>):Void {
		if (isBannedCollectionMethod(fieldName) && isArrayLike(target.ty)) {
			diags.push(Diagnostics.warning(
				DiagCode.DCBoringRule("V02"),
				"FunctionalIteration: banned collection method '." + fieldName + "()' on Array",
				span
			));
		}
	}

	static function checkNewV13(clsName:String, span:Span, diags:Array<Diagnostic>):Void {
		if (clsName == "haxe.ds.Map" || clsName == "haxe.ds.StringMap" || clsName == "haxe.ds.IntMap" || clsName == "haxe.ds.ObjectMap") {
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
				validateExpr(callee, loopDepth, diags);
				validateExprArr(args, loopDepth, diags);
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
			if (joined == "haxe.ds.Map" || joined == "haxe.ds.StringMap" || joined == "haxe.ds.IntMap" || joined == "haxe.ds.ObjectMap") {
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
		if (clsName == "haxe.ds.Map" || clsName == "haxe.ds.StringMap" || clsName == "haxe.ds.IntMap" || clsName == "haxe.ds.ObjectMap") {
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
