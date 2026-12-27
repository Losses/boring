package brbr.targets.kotlin.ast;

import brbr.tast.CoreAst;

enum KotlinTyExt {
	KTNonNull(inner:TType<KotlinTyExt>);
	KTStarProjection;
	KTVariance(isOut:Bool, inner:TType<KotlinTyExt>);
}

enum KotlinDeclExt {
	KDDataClass(decl:TStructDecl<KotlinStmtExt, KotlinExprExt, KotlinTyExt>);
	KDValueClass(name:String, typeParams:Array<TTypeParam<KotlinTyExt>>, fieldName:String, underlying:TType<KotlinTyExt>, companionMethods:Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>);
	KDSealedInterface(name:String, typeParams:Array<TTypeParam<KotlinTyExt>>, members:Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>>);
	KDSealedClass(name:String, typeParams:Array<TTypeParam<KotlinTyExt>>, members:Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>>);
	KDCompanionObject(fields:Array<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>, methods:Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>);
	KDObjectDecl(name:String, fields:Array<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>, methods:Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>);
	KDAnnotation(name:String, args:Array<String>, inner:TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>);
	KDPackageHeader(packName:String);
	KDInternalAccessGrant(targetSymbol:String, inner:TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>);
}

enum KotlinStmtExt {
	KSSmartCastGuard(localName:String, targetType:TType<KotlinTyExt>, body:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>);
	KSDeclStorage(name:String, ty:Null<TType<KotlinTyExt>>, init:Null<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>, nullInitialized:Bool, extractsAtDecl:Bool, nullInitExtract:Bool);
}

enum KotlinWhenCond {
	KWCExpr(expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>);
	KWCIs(ty:TType<KotlinTyExt>, negated:Bool);
	KWCIn(rangeOrColl:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>, negated:Bool);
}

enum KotlinExprExt {
	KESafeCall(recv:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>, member:String);
	KEElvis(left:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>, right:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>);
	KENotNull(inner:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>);
	KEIsCheck(inner:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>, target:TType<KotlinTyExt>, negated:Bool);
	KEWhenExpr(subject:Null<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>, branches:Array<{cond:KotlinWhenCond, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}>, elseExpr:Null<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>);
	KELabeledCall(recv:Null<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>, name:String, args:Array<{label:Null<String>, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}>);
	KEClassRef(typeName:String);
	KEArrayGet(recv:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>, index:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>);
}
