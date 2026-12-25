package brbr.targets.ts.ast;

import brbr.tast.CoreAst;

enum TsTyExt {
	TTUnion(members:Array<TType<TsTyExt>>);
	TTIntersection(members:Array<TType<TsTyExt>>);
	TTLiteralStr(value:String);
	TTReadonly(inner:TType<TsTyExt>);
	TTRecordType(fields:Array<{name:String, ty:TType<TsTyExt>, isOptional:Bool, isReadOnly:Bool}>);
	TTUnknown;
	TTVoid;
}

enum TsDeclExt {
	TDExportModifier(isDefault:Bool, inner:TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>);
	TDTypeAliasExport(name:String, typeParams:Array<TTypeParam<TsTyExt>>, target:TType<TsTyExt>);
	TDRuntimeHelperDecl(helperKey:String, sourceBody:String);
	TDTaggedUnionDecl(name:String, typeParams:Array<TTypeParam<TsTyExt>>, variants:Array<{tag:String, fields:Array<{name:String, ty:TType<TsTyExt>}>}>);
	TDGenericEnumCompanion(name:String, typeParams:Array<TTypeParam<TsTyExt>>, variants:Array<{tag:String, fields:Array<{name:String, ty:TType<TsTyExt>}>}>);
	TDExternBinding(moduleName:String, exportName:Null<String>, nativeName:Null<String>);
}

enum TsStmtExt {
	TSConstDestruct(names:Array<String>, init:TExpr<TsStmtExt, TsExprExt, TsTyExt>);
	TSTaggedUnionSwitch(subject:TExpr<TsStmtExt, TsExprExt, TsTyExt>, tagField:String, cases:Array<{tag:String, body:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>}>, defaultBody:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>>);
	TSForOf(itemName:String, iter:TExpr<TsStmtExt, TsExprExt, TsTyExt>, body:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>);
	TSStringBufReturnThread(varNames:Array<String>, callExpr:TExpr<TsStmtExt, TsExprExt, TsTyExt>);
	TSLabeledLoop(label:String, loop:TStmt<TsStmtExt, TsExprExt, TsTyExt>);
	TSLabeledBreak(label:String);
}

enum TsExprExt {
	TENonNullAssert(inner:TExpr<TsStmtExt, TsExprExt, TsTyExt>);
	TETypeof(inner:TExpr<TsStmtExt, TsExprExt, TsTyExt>);
	TEInlineObjectLit(fields:Array<{name:String, value:TExpr<TsStmtExt, TsExprExt, TsTyExt>, isShorthand:Bool}>);
	TERuntimeHelperCall(helperKey:String, args:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>>);
	TEOptionalChain(recv:TExpr<TsStmtExt, TsExprExt, TsTyExt>, member:String);
	TENullishCoalesce(left:TExpr<TsStmtExt, TsExprExt, TsTyExt>, right:TExpr<TsStmtExt, TsExprExt, TsTyExt>);
	TEStrictEq(left:TExpr<TsStmtExt, TsExprExt, TsTyExt>, right:TExpr<TsStmtExt, TsExprExt, TsTyExt>, negated:Bool);
	TERelNullEq(inner:TExpr<TsStmtExt, TsExprExt, TsTyExt>, negated:Bool);
	TETemplateLit(parts:Array<String>, exprs:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>>);
	TEMathFround(inner:TExpr<TsStmtExt, TsExprExt, TsTyExt>);
	TEInstanceOf(left:TExpr<TsStmtExt, TsExprExt, TsTyExt>, right:TExpr<TsStmtExt, TsExprExt, TsTyExt>);
	TEIncDec(operand:TExpr<TsStmtExt, TsExprExt, TsTyExt>, isInc:Bool, isPostfix:Bool);
}
