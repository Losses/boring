package brbr.targets.rust.ast;

import brbr.tast.CoreAst;

enum RustTyExt {
	RTRef(isMut:Bool, lifetime:Null<String>, inner:TType<RustTyExt>);
	RTBox(inner:TType<RustTyExt>);
	RTRcRefCell(inner:TType<RustTyExt>);
	RTArcMutex(inner:TType<RustTyExt>);
	RTSlice(isMut:Bool, elem:TType<RustTyExt>);
	RTNamedWithLifetime(name:String, lifetime:String, args:Array<TType<RustTyExt>>);
}

enum RustAttr {
	RAAllow(lints:Array<String>);
	RADerive(traits:Array<String>);
	RACfg(predicate:String);
	RARawPath(path:Array<String>, args:Array<String>);
}

enum RustStaticMode {
	RSMImmutableLazy;
	RSMThreadAffine;
	RSMThreadSafeShared;
}

enum RustDeclExt {
	RDAttr(attr:RustAttr, inner:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>);
	RDImplBlock(typeName:String, typeParams:Array<TTypeParam<RustTyExt>>, methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>, consts:Array<TField<RustStmtExt, RustExprExt, RustTyExt>>);
	RDTraitImpl(traitName:String, typeName:String, typeParams:Array<TTypeParam<RustTyExt>>, methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>);
	RDConstDecl(name:String, ty:TType<RustTyExt>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>, visibility:TVisibility);
	RDStaticLazyLock(name:String, ty:TType<RustTyExt>, init:TExpr<RustStmtExt, RustExprExt, RustTyExt>, mode:RustStaticMode, harnessTestThreads:Null<Int>);
	RDModDecl(name:String, isPublic:Bool);
	RDManualEqHash(typeName:String, typeParams:Array<TTypeParam<RustTyExt>>, fields:Array<{name:String, ty:TType<RustTyExt>}>);
	RDImmutableRcStruct(sdecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt>, derives:Array<String>, useArc:Bool);
}

enum RustStmtExt {
	RSLetElse(pattern:TPattern<RustStmtExt, RustExprExt, RustTyExt>, init:TExpr<RustStmtExt, RustExprExt, RustTyExt>, elseBody:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>);
	RSMatchArmBlock(pattern:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>);
	RSMutAssign(target:TExpr<RustStmtExt, RustExprExt, RustTyExt>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>);
	RSLoop(body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>);
	RSExprTail(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>);
	RSThrowPanic(value:TExpr<RustStmtExt, RustExprExt, RustTyExt>);
	RSTryCatchPanic(tryBody:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, errName:String, catchType:Null<TType<RustTyExt>>, catchBody:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>);
	RSTryCatchMultiPanic(tryBody:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, catches:Array<{errName:String, catchType:Null<TType<RustTyExt>>, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>}>);
	RSRecFn(name:String, params:Array<TParam<RustTyExt>>, retType:Null<TType<RustTyExt>>, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>);
}

typedef RustStructEnumArm = {
	enumName:String,
	variantName:String,
	fields:Array<{name:String, bind:String}>,
	isWildcard:Bool,
	value:TExpr<RustStmtExt, RustExprExt, RustTyExt>
}

enum RustExprExt {
	RERef(isMut:Bool, inner:TExpr<RustStmtExt, RustExprExt, RustTyExt>);
	REDeref(inner:TExpr<RustStmtExt, RustExprExt, RustTyExt>);
	REClone(inner:TExpr<RustStmtExt, RustExprExt, RustTyExt>);
	REMoveClosure(params:Array<TParam<RustTyExt>>, retType:Null<TType<RustTyExt>>, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>);
	REBorrowClosure(params:Array<TParam<RustTyExt>>, retType:Null<TType<RustTyExt>>, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>);
	RETryOp(inner:TExpr<RustStmtExt, RustExprExt, RustTyExt>);
	RERcRefCellNew(inner:TExpr<RustStmtExt, RustExprExt, RustTyExt>);
	REBorrowCall(recv:TExpr<RustStmtExt, RustExprExt, RustTyExt>, isMut:Bool);
	REVecMacro(elems:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>);
	RESliceLit(elems:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>);
	REVecWithCapacity(cap:TExpr<RustStmtExt, RustExprExt, RustTyExt>);
	REFormatMacro(fmt:String, args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>);
	REMatchArm(subject:TExpr<RustStmtExt, RustExprExt, RustTyExt>, arms:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}>);
	REIfExpr(cond:TExpr<RustStmtExt, RustExprExt, RustTyExt>, thenExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, elseExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>);
	REStructLit(typeName:String, fields:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}>, spread:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>);
	REPathCall(segments:Array<String>, args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>);
	REUnsafe(body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>);
	REBoxNew(inner:TExpr<RustStmtExt, RustExprExt, RustTyExt>);
	REStructEnumMatch(subject:TExpr<RustStmtExt, RustExprExt, RustTyExt>, arms:Array<RustStructEnumArm>);
	REStaticMutexGet(name:String);
	REStaticMutexSet(name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>);
	REBlockUnit(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>);
}

/**
 * Shared pattern-binding helpers used by both Rust AST passes and printers.
 */
class RustPatternUtil {
	public static function collectPatternBindings(pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, out:Array<String>):Void {
		switch (pat) {
			case PBind(name, _):
				if (name != "_" && out.indexOf(name) < 0) out.push(name);
			case PEnum(_, _, args):
				for (a in args) collectPatternBindings(a, out);
			case PRecord(fields):
				for (f in fields) collectPatternBindings(f.pattern, out);
			case POr(patterns):
				for (p in patterns) collectPatternBindings(p, out);
			case PWildcard | PLit(_):
		}
	}
}
