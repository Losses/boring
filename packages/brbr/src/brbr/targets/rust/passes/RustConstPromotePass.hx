package brbr.targets.rust.passes;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

/**
 * Promotes immutable, compile-time-constant `LazyLock` statics to Rust `const`
 * declarations (`RDConstDecl`) to eliminate runtime initialization overhead.
 *
 * Only `RSMImmutableLazy` statics with a const-eligible scalar/primitive (or
 * `&'static str`) type and a pure constant initializer expression are promoted.
 * `RSMThreadAffine`, `RSMThreadSafeShared`, heap-allocated types such as
 * `String`/`Vec`, and non-constant initializers are preserved untouched.
 */
class RustConstPromotePass {
	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var files:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		while (i < prog.files.length) {
			files.push(runFile(prog.files[i], state));
			i = i + 1;
		}
		return {
			target: prog.target,
			files: files,
			entryPoint: prog.entryPoint,
			testEntries: prog.testEntries,
			packageDeps: prog.packageDeps,
			accessGrants: prog.accessGrants,
			externBindings: prog.externBindings
		};
	}

	public static function runFile(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var decls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		while (i < file.decls.length) {
			decls.push(promoteDecl(file.decls[i], state));
			i = i + 1;
		}
		return {
			moduleName: file.moduleName,
			outputPath: file.outputPath,
			isTest: file.isTest,
			headerComments: file.headerComments,
			imports: file.imports,
			requiredHelpers: file.requiredHelpers,
			decls: decls
		};
	}

	public static function isConstType(ty:TType<RustTyExt>):Bool {
		return switch (ty) {
			case TTyScalar(scalar):
				switch (scalar) {
					case TSBool
						| TSInt8
						| TSInt16
						| TSInt32
						| TSInt64
						| TSUInt8
						| TSUInt16
						| TSUInt32
						| TSUInt64
						| TSChar:
						true;
					case TSVoid | TSUnit | TSString | TSBytes | TSNever:
						false;
				};
			case TTyFloat(_, _):
				true;
			case TTyExt(ext):
				switch (ext) {
					case RTRef(isMut, lifetime, inner):
						!isMut && lifetime == "static" && isStaticStrInner(inner);
					case _:
						false;
				};
			case TTyNamed(_, _, _)
				| TTyParam(_)
				| TTyNullable(_)
				| TTyArray(_, _)
				| TTyTuple(_)
				| TTyFn(_, _)
				| TTyResult(_, _):
				false;
		};
	}

	public static function isConstExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case ELit(lit):
				switch (lit) {
					case TLInt(_, _, _) | TLFloat(_, _) | TLBool(_) | TLString(_) | TLChar(_):
						true;
					case TLNull:
						false;
				};
			case EUnary(op, operand):
				switch (op) {
					case TUNeg | TUNot | TUBitNot:
						isConstExpr(operand);
					case TUPlus:
						false;
				};
			case EBinary(op, left, right):
				switch (op) {
					case TBAdd | TBSub | TBMul
						| TBEq | TBNotEq | TBLt | TBLtEq | TBGt | TBGtEq
						| TBBoolAnd | TBBoolOr
						| TBBitAnd | TBBitOr | TBBitXor:
						isConstExpr(left) && isConstExpr(right);
					case TBDiv | TBMod | TBShl | TBShr | TBUShr:
						false;
				};
			case ECast(expr, targetType, castKind):
				switch (castKind) {
					case TCNumeric:
						isConstNumericCastTarget(targetType) && isConstExpr(expr);
					case TCUpcast | TCDowncast | TCSafeCast | TCForceCast | TCTypeAssert:
						false;
				};
			case ECond(cond, thenExpr, elseExpr):
				isConstExpr(cond) && isConstExpr(thenExpr) && isConstExpr(elseExpr);
			case EIdent(_)
				| EQualifiedIdent(_, _)
				| EField(_, _)
				| EIndex(_, _)
				| ECall(_, _)
				| EArrayLit(_)
				| ETupleLit(_)
				| ERecordLit(_, _)
				| ELambda(_, _, _)
				| EBlockExpr(_, _)
				| EExt(_):
				false;
		};
	}

	static function isConstNumericCastTarget(ty:TType<RustTyExt>):Bool {
		return switch (ty) {
			case TTyScalar(scalar):
				switch (scalar) {
					case TSBool
						| TSInt8
						| TSInt16
						| TSInt32
						| TSInt64
						| TSUInt8
						| TSUInt16
						| TSUInt32
						| TSUInt64
						| TSChar:
						true;
					case TSVoid | TSUnit | TSString | TSBytes | TSNever:
						false;
				};
			case TTyFloat(_, _):
				true;
			case _:
				false;
		};
	}

	static function isStaticStrInner(inner:TType<RustTyExt>):Bool {
		return switch (inner) {
			case TTyNamed(fullName, localName, typeArgs):
				typeArgs.length == 0 && (fullName == "str" || localName == "str");
			case _:
				false;
		};
	}

	static function promoteDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DExt(RDStaticLazyLock(name, ty, init, mode, _)):
				if (mode == RSMImmutableLazy && isConstType(ty) && isConstExpr(init)) {
					if (state != null) state.lazyLockStatics.remove(name);
					DExt(RDConstDecl(name, ty, init, TVPublic));
				} else {
					decl;
				}
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, promoteDecl(inner, state)));
			case _:
				decl;
		};
	}
}
