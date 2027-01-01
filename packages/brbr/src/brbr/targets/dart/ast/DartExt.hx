package brbr.targets.dart.ast;

import brbr.tast.CoreAst;

enum DartTyExt {
	DTFutureOr(inner:TType<DartTyExt>);
	DTRecord(positional:Array<TType<DartTyExt>>, named:Array<{name:String, ty:TType<DartTyExt>}>);
	DTFunction(params:Array<TType<DartTyExt>>, named:Array<{name:String, ty:TType<DartTyExt>, required:Bool}>, ret:TType<DartTyExt>);
}

enum TDartPattern {
	DPWildcard;
	DPBind(name:String, isFinal:Bool);
	DPLit(lit:TLit);
	DPObject(prefix:Null<String>, typeName:String, fields:Array<{name:String, pattern:TDartPattern}>);
	DPOr(patterns:Array<TDartPattern>);
}

enum DartDeclExt {
	DDSealedClass(name:String, typeParams:Array<TTypeParam<DartTyExt>>, variants:Array<TStructDecl<DartStmtExt, DartExprExt, DartTyExt>>);
	DDExtensionDecl(name:Null<String>, onType:TType<DartTyExt>, methods:Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>);
	DDMixinDecl(name:String, methods:Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>);
	DDExtensionType(name:String, typeParams:Array<TTypeParam<DartTyExt>>, fieldName:String, underlying:TType<DartTyExt>, methods:Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>);
}

enum DartStmtExt {
	DSLateVar(name:String, ty:TType<DartTyExt>, init:Null<TExpr<DartStmtExt, DartExprExt, DartTyExt>>);
	DSSwitchPattern(subject:TExpr<DartStmtExt, DartExprExt, DartTyExt>, arms:Array<{pattern:TDartPattern, guard:Null<TExpr<DartStmtExt, DartExprExt, DartTyExt>>, body:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>}>, defaultBody:Null<Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>>);
}

enum DartExprExt {
	DENullAssert(inner:TExpr<DartStmtExt, DartExprExt, DartTyExt>);
	DEIsCheck(inner:TExpr<DartStmtExt, DartExprExt, DartTyExt>, target:TType<DartTyExt>, negated:Bool);
	DEIfNull(left:TExpr<DartStmtExt, DartExprExt, DartTyExt>, right:TExpr<DartStmtExt, DartExprExt, DartTyExt>);
	DEConditionalAccess(recv:TExpr<DartStmtExt, DartExprExt, DartTyExt>, member:String);
	DECascade(recv:TExpr<DartStmtExt, DartExprExt, DartTyExt>, ops:Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>);
	DEPrefixedRef(prefix:String, name:String);
	DEConstLit(inner:TExpr<DartStmtExt, DartExprExt, DartTyExt>);
	DESwitchExpr(subject:TExpr<DartStmtExt, DartExprExt, DartTyExt>, arms:Array<{pattern:TDartPattern, value:TExpr<DartStmtExt, DartExprExt, DartTyExt>}>);
	DEIntDiv(left:TExpr<DartStmtExt, DartExprExt, DartTyExt>, right:TExpr<DartStmtExt, DartExprExt, DartTyExt>);
}
