package brbr.tast;

import bir.IrAst.IrExpr;
import bir.IrAst.IrSpan;
import bir.IrTypes.FloatRole;

enum TTarget {
	TTRust;
	TTTypeScript;
	TTDart;
	TTKotlin;
	TTSwift;
}

enum TVisibility {
	TVPublic;
	TVPrivate;
	TVInternal;
	TVPackage;
}

enum TImportKind {
	TIKModule;
	TIKNamed(names:Array<TImportItem>);
	TIKWildcard(alias:String);
	TIKTypeOnly(names:Array<TImportItem>);
	TIKPrefixed(alias:String);
	TIKRuntimeHelper(helperKey:String);
	TIKHostEdge(edgeKey:String);
	TIKPart(relPath:String);
	TIKPartOf(relPath:String);
}

typedef TImportItem = {
	name:String,
	alias:Null<String>
}

typedef TImport = {
	kind:TImportKind,
	canonicalPath:String,
	sortKey:String,
	isTestOnly:Bool
}

typedef TFile<TDeclExt, TStmtExt, TExprExt, TTyExt> = {
	moduleName:String,
	outputPath:String,
	isTest:Bool,
	headerComments:Array<String>,
	imports:Array<TImport>,
	requiredHelpers:Array<String>,
	decls:Array<TDecl<TDeclExt, TStmtExt, TExprExt, TTyExt>>
}

typedef TPackageDep = {
	name:String,
	spec:String,
	isDevOnly:Bool
}

typedef TAccessGrant = {
	moduleName:String,
	targetSymbol:String,
	kind:String
}

typedef TExternBinding = {
	fullName:String,
	targetSymbol:String,
	sourceModule:String
}

typedef TProgram<TDeclExt, TStmtExt, TExprExt, TTyExt> = {
	target:TTarget,
	files:Array<TFile<TDeclExt, TStmtExt, TExprExt, TTyExt>>,
	entryPoint:Null<String>,
	testEntries:Array<String>,
	packageDeps:Array<TPackageDep>,
	accessGrants:Array<TAccessGrant>,
	externBindings:Array<TExternBinding>
}

enum TScalarType {
	TSVoid;
	TSBool;
	TSInt8;
	TSInt16;
	TSInt32;
	TSInt64;
	TSUInt8;
	TSUInt16;
	TSUInt32;
	TSUInt64;
	TSString;
	TSChar;
	TSBytes;
	TSNever;
	TSUnit;
}

typedef TTypeParam<TTyExt> = {
	name:String,
	bounds:Array<TType<TTyExt>>
}

typedef TFnParamType<TTyExt> = {
	name:Null<String>,
	ty:TType<TTyExt>,
	isOptional:Bool
}

typedef TSpannedType<TTyExt> = {
	ty:TType<TTyExt>,
	span:IrSpan
}

enum TType<TTyExt> {
	TTyScalar(scalar:TScalarType);
	TTyFloat(bits:Int, role:FloatRole);
	TTyNamed(fullName:String, localName:String, typeArgs:Array<TType<TTyExt>>);
	TTyParam(name:String);
	TTyNullable(inner:TType<TTyExt>);
	TTyArray(elem:TType<TTyExt>, isReadOnly:Bool);
	TTyTuple(elems:Array<TType<TTyExt>>);
	TTyFn(params:Array<TFnParamType<TTyExt>>, ret:TType<TTyExt>);
	TTyResult(ok:TType<TTyExt>, err:TType<TTyExt>);
	TTyExt(ext:TTyExt);
}

enum TMutability {
	TMLet;
	TMVar;
	TMConst;
	TMFinal;
}

typedef TParam<TTyExt> = {
	name:String,
	label:Null<String>,
	ty:TType<TTyExt>,
	isMutable:Bool,
	isOptional:Bool,
	isInout:Bool,
	span:IrSpan,
	?defaultExpr:Null<IrExpr>
}

typedef TField<TStmtExt, TExprExt, TTyExt> = {
	name:String,
	ty:TType<TTyExt>,
	visibility:TVisibility,
	mutability:TMutability,
	isStatic:Bool,
	init:Null<TExpr<TStmtExt, TExprExt, TTyExt>>,
	span:IrSpan
}

typedef TFunc<TStmtExt, TExprExt, TTyExt> = {
	name:String,
	visibility:TVisibility,
	typeParams:Array<TTypeParam<TTyExt>>,
	params:Array<TParam<TTyExt>>,
	retType:TType<TTyExt>,
	body:Null<Array<TStmt<TStmtExt, TExprExt, TTyExt>>>,
	isStatic:Bool,
	isAsync:Bool,
	isOverride:Bool,
	span:IrSpan
}

typedef TEnumVariant<TTyExt> = {
	name:String,
	index:Int,
	fields:Array<{name:String, ty:TType<TTyExt>}>,
	span:IrSpan
}

typedef TStructDecl<TStmtExt, TExprExt, TTyExt> = {
	fullName:String,
	name:String,
	visibility:TVisibility,
	isValueType:Bool,
	isDataClass:Bool,
	isFinal:Bool,
	typeParams:Array<TTypeParam<TTyExt>>,
	superType:Null<TType<TTyExt>>,
	interfaces:Array<TType<TTyExt>>,
	ctor:Null<TFunc<TStmtExt, TExprExt, TTyExt>>,
	fields:Array<TField<TStmtExt, TExprExt, TTyExt>>,
	methods:Array<TFunc<TStmtExt, TExprExt, TTyExt>>,
	statics:Array<TField<TStmtExt, TExprExt, TTyExt>>,
	staticMethods:Array<TFunc<TStmtExt, TExprExt, TTyExt>>,
	span:IrSpan
}

typedef TInterfaceDecl<TStmtExt, TExprExt, TTyExt> = {
	fullName:String,
	name:String,
	visibility:TVisibility,
	typeParams:Array<TTypeParam<TTyExt>>,
	superInterfaces:Array<TType<TTyExt>>,
	fields:Array<{name:String, ty:TType<TTyExt>, isReadOnly:Bool}>,
	methods:Array<TFunc<TStmtExt, TExprExt, TTyExt>>,
	span:IrSpan
}

typedef TEnumDecl<TTyExt> = {
	fullName:String,
	name:String,
	visibility:TVisibility,
	typeParams:Array<TTypeParam<TTyExt>>,
	variants:Array<TEnumVariant<TTyExt>>,
	isSealed:Bool,
	isIndirect:Bool,
	span:IrSpan
}

typedef TTestCase<TStmtExt, TExprExt, TTyExt> = {
	suiteName:String,
	name:String,
	returnsResult:Bool,
	body:Array<TStmt<TStmtExt, TExprExt, TTyExt>>,
	span:IrSpan
}

enum TDecl<TDeclExt, TStmtExt, TExprExt, TTyExt> {
	DClass(decl:TStructDecl<TStmtExt, TExprExt, TTyExt>);
	DInterface(decl:TInterfaceDecl<TStmtExt, TExprExt, TTyExt>);
	DEnum(decl:TEnumDecl<TTyExt>);
	DFunc(fn:TFunc<TStmtExt, TExprExt, TTyExt>);
	DConst(field:TField<TStmtExt, TExprExt, TTyExt>);
	DTypeAlias(name:String, visibility:TVisibility, typeParams:Array<TTypeParam<TTyExt>>, target:TType<TTyExt>, span:IrSpan);
	DTestSuite(name:String, helpers:Array<TFunc<TStmtExt, TExprExt, TTyExt>>, staticHelpers:Array<TFunc<TStmtExt, TExprExt, TTyExt>>, cases:Array<TTestCase<TStmtExt, TExprExt, TTyExt>>, span:IrSpan);
	DExt(ext:TDeclExt);
}

typedef TSwitchArm<TStmtExt, TExprExt, TTyExt> = {
	pattern:TPattern<TStmtExt, TExprExt, TTyExt>,
	guard:Null<TExpr<TStmtExt, TExprExt, TTyExt>>,
	body:Array<TStmt<TStmtExt, TExprExt, TTyExt>>
}

enum TPattern<TStmtExt, TExprExt, TTyExt> {
	PWildcard;
	PBind(name:String, isMutable:Bool);
	PLit(expr:TExpr<TStmtExt, TExprExt, TTyExt>);
	PEnum(enumName:String, variantName:String, args:Array<TPattern<TStmtExt, TExprExt, TTyExt>>);
	PRecord(fields:Array<{name:String, pattern:TPattern<TStmtExt, TExprExt, TTyExt>}>);
	POr(patterns:Array<TPattern<TStmtExt, TExprExt, TTyExt>>);
}

enum TStmt<TStmtExt, TExprExt, TTyExt> {
	SLocal(name:String, ty:Null<TType<TTyExt>>, mutability:TMutability, init:Null<TExpr<TStmtExt, TExprExt, TTyExt>>, span:IrSpan);
	SAssign(target:TExpr<TStmtExt, TExprExt, TTyExt>, op:Null<TBinOp>, value:TExpr<TStmtExt, TExprExt, TTyExt>, span:IrSpan);
	SExpr(expr:TExpr<TStmtExt, TExprExt, TTyExt>, span:IrSpan);
	SIf(cond:TExpr<TStmtExt, TExprExt, TTyExt>, thenBranch:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, elseBranch:Null<Array<TStmt<TStmtExt, TExprExt, TTyExt>>>, span:IrSpan);
	SWhile(cond:TExpr<TStmtExt, TExprExt, TTyExt>, body:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, span:IrSpan);
	SDoWhile(body:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, cond:TExpr<TStmtExt, TExprExt, TTyExt>, span:IrSpan);
	SForIter(itemName:String, iter:TExpr<TStmtExt, TExprExt, TTyExt>, body:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, span:IrSpan);
	SForRange(itemName:String, start:TExpr<TStmtExt, TExprExt, TTyExt>, end:TExpr<TStmtExt, TExprExt, TTyExt>, inclusive:Bool, body:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, span:IrSpan);
	SSwitch(subject:TExpr<TStmtExt, TExprExt, TTyExt>, arms:Array<TSwitchArm<TStmtExt, TExprExt, TTyExt>>, defaultArm:Null<Array<TStmt<TStmtExt, TExprExt, TTyExt>>>, span:IrSpan);
	STryCatch(tryBody:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, errName:String, catchType:Null<TType<TTyExt>>, catchBody:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, finallyBody:Null<Array<TStmt<TStmtExt, TExprExt, TTyExt>>>, span:IrSpan);
	SReturn(value:Null<TExpr<TStmtExt, TExprExt, TTyExt>>, span:IrSpan);
	SThrow(value:TExpr<TStmtExt, TExprExt, TTyExt>, span:IrSpan);
	SBreak(span:IrSpan);
	SContinue(span:IrSpan);
	SBlock(stmts:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, span:IrSpan);
	SComment(text:String);
	SExt(ext:TStmtExt);
}

enum TBinOp {
	TBAdd;
	TBSub;
	TBMul;
	TBDiv;
	TBMod;
	TBEq;
	TBNotEq;
	TBLt;
	TBLtEq;
	TBGt;
	TBGtEq;
	TBBoolAnd;
	TBBoolOr;
	TBBitAnd;
	TBBitOr;
	TBBitXor;
	TBShl;
	TBShr;
	TBUShr;
}

enum TUnOp {
	TUNeg;
	TUNot;
	TUBitNot;
	TUPlus;
}

enum TCastKind {
	TCNumeric;
	TCUpcast;
	TCDowncast;
	TCSafeCast;
	TCForceCast;
	TCTypeAssert;
}

enum TLit {
	TLInt(value:String, bits:Int, isSigned:Bool);
	TLFloat(canonicalText:String, bits:Int);
	TLBool(value:Bool);
	TLString(value:String);
	TLChar(codePoint:Int);
	TLNull;
}

enum TLambdaBody<TStmtExt, TExprExt, TTyExt> {
	TLBExpr(expr:TExpr<TStmtExt, TExprExt, TTyExt>);
	TLBBlock(stmts:Array<TStmt<TStmtExt, TExprExt, TTyExt>>);
}

enum TCallTarget<TStmtExt, TExprExt, TTyExt> {
	TCTFreeFunc(name:String, moduleName:Null<String>);
	TCTMethod(recv:TExpr<TStmtExt, TExprExt, TTyExt>, name:String);
	TCTStaticMethod(typeName:String, name:String);
	TCTClosure(callee:TExpr<TStmtExt, TExprExt, TTyExt>);
	TCTNew(typeName:String, typeArgs:Array<TType<TTyExt>>);
}

typedef TExpr<TStmtExt, TExprExt, TTyExt> = {
	kind:TExprKind<TStmtExt, TExprExt, TTyExt>,
	ty:TType<TTyExt>,
	span:IrSpan
}

enum TExprKind<TStmtExt, TExprExt, TTyExt> {
	ELit(lit:TLit);
	EIdent(name:String);
	EQualifiedIdent(qualifier:String, name:String);
	EField(recv:TExpr<TStmtExt, TExprExt, TTyExt>, name:String);
	EIndex(recv:TExpr<TStmtExt, TExprExt, TTyExt>, index:TExpr<TStmtExt, TExprExt, TTyExt>);
	ECall(target:TCallTarget<TStmtExt, TExprExt, TTyExt>, args:Array<TExpr<TStmtExt, TExprExt, TTyExt>>);
	EUnary(op:TUnOp, operand:TExpr<TStmtExt, TExprExt, TTyExt>);
	EBinary(op:TBinOp, left:TExpr<TStmtExt, TExprExt, TTyExt>, right:TExpr<TStmtExt, TExprExt, TTyExt>);
	EArrayLit(elems:Array<TExpr<TStmtExt, TExprExt, TTyExt>>);
	ETupleLit(elems:Array<TExpr<TStmtExt, TExprExt, TTyExt>>);
	ERecordLit(typeName:Null<String>, fields:Array<{name:String, value:TExpr<TStmtExt, TExprExt, TTyExt>}>);
	ECond(cond:TExpr<TStmtExt, TExprExt, TTyExt>, thenExpr:TExpr<TStmtExt, TExprExt, TTyExt>, elseExpr:TExpr<TStmtExt, TExprExt, TTyExt>);
	ECast(expr:TExpr<TStmtExt, TExprExt, TTyExt>, targetType:TType<TTyExt>, castKind:TCastKind);
	ELambda(params:Array<TParam<TTyExt>>, retType:TType<TTyExt>, body:TLambdaBody<TStmtExt, TExprExt, TTyExt>);
	EBlockExpr(stmts:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, tail:Null<TExpr<TStmtExt, TExprExt, TTyExt>>);
	EExt(ext:TExprExt);
}

/**
 * Ergonomic constructors for Core Layer Target AST nodes.
 */
class CoreAst {
	public static function emptySpan():IrSpan {
		return {
			fileIdx: -1,
			start: 0,
			end: 0,
			line: 0,
			col: 0
		};
	}

	public static function mkExpr<TStmtExt, TExprExt, TTyExt>(
		kind:TExprKind<TStmtExt, TExprExt, TTyExt>,
		ty:TType<TTyExt>,
		span:IrSpan
	):TExpr<TStmtExt, TExprExt, TTyExt> {
		return {
			kind: kind,
			ty: ty,
			span: span
		};
	}

	public static function mkSpannedType<TTyExt>(
		ty:TType<TTyExt>,
		span:IrSpan
	):TSpannedType<TTyExt> {
		return {
			ty: ty,
			span: span
		};
	}

	public static function scalarType<TTyExt>(scalar:TScalarType):TType<TTyExt> {
		return TTyScalar(scalar);
	}

	public static function floatType<TTyExt>(bits:Int, role:FloatRole):TType<TTyExt> {
		return TTyFloat(bits, role);
	}

	public static function voidType<TTyExt>():TType<TTyExt> {
		return TTyScalar(TSVoid);
	}

	public static function boolType<TTyExt>():TType<TTyExt> {
		return TTyScalar(TSBool);
	}

	public static function stringType<TTyExt>():TType<TTyExt> {
		return TTyScalar(TSString);
	}

	public static function charType<TTyExt>():TType<TTyExt> {
		return TTyScalar(TSChar);
	}

	public static function bytesType<TTyExt>():TType<TTyExt> {
		return TTyScalar(TSBytes);
	}

	public static function neverType<TTyExt>():TType<TTyExt> {
		return TTyScalar(TSNever);
	}

	public static function unitType<TTyExt>():TType<TTyExt> {
		return TTyScalar(TSUnit);
	}

	public static function int8Type<TTyExt>():TType<TTyExt> {
		return TTyScalar(TSInt8);
	}

	public static function int16Type<TTyExt>():TType<TTyExt> {
		return TTyScalar(TSInt16);
	}

	public static function int32Type<TTyExt>():TType<TTyExt> {
		return TTyScalar(TSInt32);
	}

	public static function int64Type<TTyExt>():TType<TTyExt> {
		return TTyScalar(TSInt64);
	}

	public static function uint8Type<TTyExt>():TType<TTyExt> {
		return TTyScalar(TSUInt8);
	}

	public static function uint16Type<TTyExt>():TType<TTyExt> {
		return TTyScalar(TSUInt16);
	}

	public static function uint32Type<TTyExt>():TType<TTyExt> {
		return TTyScalar(TSUInt32);
	}

	public static function uint64Type<TTyExt>():TType<TTyExt> {
		return TTyScalar(TSUInt64);
	}

	public static function nullableType<TTyExt>(inner:TType<TTyExt>):TType<TTyExt> {
		return TTyNullable(inner);
	}

	public static function arrayType<TTyExt>(elem:TType<TTyExt>, isReadOnly:Bool):TType<TTyExt> {
		return TTyArray(elem, isReadOnly);
	}

	public static function resultType<TTyExt>(ok:TType<TTyExt>, err:TType<TTyExt>):TType<TTyExt> {
		return TTyResult(ok, err);
	}

	public static function namedType<TTyExt>(fullName:String, localName:String, typeArgs:Array<TType<TTyExt>>):TType<TTyExt> {
		return TTyNamed(fullName, localName, typeArgs);
	}

	public static function paramType<TTyExt>(name:String):TType<TTyExt> {
		return TTyParam(name);
	}
}
