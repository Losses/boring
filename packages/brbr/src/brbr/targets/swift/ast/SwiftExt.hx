package brbr.targets.swift.ast;

import brbr.tast.CoreAst;

enum SwiftAccessLevel {
	SALOpen;
	SALPublic;
	SALInternal;
	SALFilePrivate;
	SALPrivate;
}

enum SwiftWhereClause {
	SWCConforms(typeName:String, protocol:TType<SwiftTyExt>);
	SWCEqual(lhs:TType<SwiftTyExt>, rhs:TType<SwiftTyExt>);
}

enum SwiftCatchClause {
	SCCWildcard(body:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
	SCCBind(errName:String, body:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
	SCCType(errName:String, errType:TType<SwiftTyExt>, body:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
	SCCEnum(enumName:String, caseName:String, bindings:Array<String>, body:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
}

enum SwiftTyExt {
	STImplicitUnwrap(inner:TType<SwiftTyExt>);
	STInOut(inner:TType<SwiftTyExt>);
	STEscaping(fnTy:TType<SwiftTyExt>);
	STExistential(protocolName:String);
	STArraySlice(elem:TType<SwiftTyExt>);
}

enum SwiftDeclExt {
	SDAccessControl(level:SwiftAccessLevel, inner:TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>);
	SDIndirectEnum(decl:TEnumDecl<SwiftTyExt>);
	SDExtensionDecl(targetType:String, protocols:Array<String>, whereClauses:Array<SwiftWhereClause>, methods:Array<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
	SDProtocolConformance(typeName:String, protocolName:String, methods:Array<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
	SDThrowingFunc(fn:TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, isRethrows:Bool, errorDomains:Array<String>);
	SDHostEdgeHelper(edgeKey:String, needsSystemPackage:Bool, needsFoundationEssentials:Bool);
}

enum SwiftStmtExt {
	SSGuardLet(bindings:Array<{name:String, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>, elseBody:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
	SSIfLet(bindings:Array<{name:String, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>, thenBody:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, elseBody:Null<Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>>);
	SSDoCatchTyped(doBody:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, clauses:Array<SwiftCatchClause>);
	SSDefer(body:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
}

enum SwiftTryKind {
	STKTrying;
	STKOptional;
	STKForce;
}

enum SwiftExprExt {
	SELabeledCall(callee:TCallTarget<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, args:Array<{label:Null<String>, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>);
	SETryExpr(kind:SwiftTryKind, inner:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>);
	SEInOut(inner:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>);
	SEForceUnwrap(inner:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>);
	SEOptionalChain(recv:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, member:String);
	SENilCoalesce(left:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, right:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>);
	SEIsCheck(inner:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, target:TType<SwiftTyExt>);
	SESwiftClosure(params:Array<TParam<SwiftTyExt>>, retType:Null<TType<SwiftTyExt>>, isEscaping:Bool, body:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
	SEStringInterp(parts:Array<String>, exprs:Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
}
