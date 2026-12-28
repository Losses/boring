package bir;

import bir.IrTypes.CastKind;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeParamInfo;
import bir.IrTypes.OwnershipKind;
import bir.IrTypes.RecordOriginTag;
import bir.IrTypes.ReprRole;
import bir.IrTypes.ResultEscapeKind;
import bir.IrTypes.UseMode;

/**
 * Source span stored on every declaration and expression node.
 */
typedef IrSpan = {
	fileIdx:Int,
	start:Int,
	end:Int,
	line:Int,
	col:Int
}

/**
 * Metadata annotation attached to declarations, fields, or expressions.
 */
typedef IrMetaEntry = {
	name:String,
	params:Array<String>
}

/**
 * Binary operators preserved in structured Typed HIR.
 */
enum IrBinOp {
	BOAdd;
	BOSub;
	BOMul;
	BODiv;
	BOMod;
	BOAssign;
	BOEq;
	BONotEq;
	BOLt;
	BOLtEq;
	BOGt;
	BOGtEq;
	BOAnd;
	BOOr;
	BOXor;
	BOBoolAnd;
	BOBoolOr;
	BOShl;
	BOShr;
	BOUShr;
	BOAssignOp(op:IrBinOp);
	BOInterval;
	BOArrow;
}

/**
 * Unary operators preserved in structured Typed HIR.
 */
enum IrUnOp {
	UOIncrement;
	UODecrement;
	UONot;
	UONeg;
	UONegBits;
	UOSpread;
}

/**
 * Class kind marker preserving abstract implementation associations.
 */
enum IrClassKind {
	CKNormal;
	CKAbstractImpl(abstractFullName:String);
	CKExtension;
	CKTopLevel;
}

/**
 * Top-level type declaration inside an IrModule.
 */
enum IrTypeDecl {
	IDClass(decl:IrClassDecl);
	IDInterface(decl:IrClassDecl);
	IDEnum(decl:IrEnumDecl);
	IDAbstract(decl:IrAbstractDecl);
	IDTypedef(decl:IrTypedefDecl);
}

typedef IrClassDecl = {
	typeId:Int,
	fullName:String,
	pack:Array<String>,
	name:String,
	meta:Array<IrMetaEntry>,
	metaFlags:Int,
	reprRole:ReprRole,
	capFlags:Int,
	classKind:IrClassKind,
	typeParams:Array<IrTypeParamInfo>,
	superClass:Null<IrType>,
	interfaces:Array<IrType>,
	ctor:Null<IrField>,
	fields:Array<IrField>,
	statics:Array<IrField>,
	declOrder:Int,
	span:IrSpan,
	?containsCowContainer:Bool,
	?originTag:RecordOriginTag
}

typedef IrEnumCtor = {
	name:String,
	index:Int,
	args:Array<IrVar>,
	ty:IrType,
	declOrder:Int,
	span:IrSpan
}

typedef IrEnumDecl = {
	typeId:Int,
	fullName:String,
	pack:Array<String>,
	name:String,
	meta:Array<IrMetaEntry>,
	metaFlags:Int,
	reprRole:ReprRole,
	capFlags:Int,
	typeParams:Array<IrTypeParamInfo>,
	ctors:Array<IrEnumCtor>,
	declOrder:Int,
	span:IrSpan,
	?containsCowContainer:Bool
}

typedef IrAbstractDecl = {
	typeId:Int,
	fullName:String,
	implFullName:String,
	pack:Array<String>,
	name:String,
	meta:Array<IrMetaEntry>,
	metaFlags:Int,
	reprRole:ReprRole,
	capFlags:Int,
	typeParams:Array<IrTypeParamInfo>,
	underlying:IrType,
	fromTypes:Array<IrType>,
	toTypes:Array<IrType>,
	fields:Array<IrField>,
	statics:Array<IrField>,
	declOrder:Int,
	span:IrSpan
}

typedef IrTypedefDecl = {
	typeId:Int,
	fullName:String,
	pack:Array<String>,
	name:String,
	meta:Array<IrMetaEntry>,
	metaFlags:Int,
	typeParams:Array<IrTypeParamInfo>,
	target:IrType,
	declOrder:Int,
	span:IrSpan
}

enum IrFieldKind {
	IFKVar(isFinal:Bool, isConst:Bool);
	IFKMethod(func:IrFunc);
}

typedef IrField = {
	name:String,
	meta:Array<IrMetaEntry>,
	isPublic:Bool,
	isStatic:Bool,
	isFinal:Bool,
	isInline:Bool,
	isOverride:Bool,
	isExtern:Bool,
	ty:IrType,
	kind:IrFieldKind,
	init:Null<IrExpr>,
	declOrder:Int,
	span:IrSpan
}

/**
 * Lexical LIFO defer entry lowering descriptor attached to lowered functions.
 */
typedef IrDeferEntryDesc = {
	id:Int,
	scopeDepth:Int,
	capturedVarIds:Array<Int>,
	span:IrSpan
}

/**
 * Defer unwind stack descriptor attached to lowered functions.
 */
typedef IrDeferStackDesc = {
	entries:Array<IrDeferEntryDesc>
}

/**
 * Suspend-point frame liveness descriptor attached to lowered flow functions.
 */
typedef IrFlowFrameDesc = {
	stateCount:Int,
	liveVarIdsByState:Array<Array<Int>>,
	suspendSpanLines:Array<Int>
}

/**
 * Local variable or parameter with unique monotonic id and semantic roles.
 */
typedef IrVar = {
	id:Int,
	name:String,
	ty:IrType,
	isMutable:Bool,
	isInout:Bool,
	isCaptured:Bool,
	floatRole:FloatRole,
	useMode:UseMode,
	span:IrSpan,
	?isOptional:Bool,
	?defaultExpr:Null<IrExpr>,
	?ownership:OwnershipKind,
	?nonEscapingMut:Bool
}

typedef IrFunc = {
	args:Array<IrVar>,
	retTy:IrType,
	body:Null<IrExpr>,
	span:IrSpan,
	?resultEscape:ResultEscapeKind,
	?flowFrame:IrFlowFrameDesc,
	?deferStack:IrDeferStackDesc
}

/**
 * Typed HIR expression node carrying explicit type, span, FloatRole, and UseMode.
 */
typedef IrExpr = {
	kind:IrExprKind,
	ty:IrType,
	span:IrSpan,
	floatRole:FloatRole,
	useMode:UseMode,
	?typeArgs:Array<IrType>
}

enum IrConst {
	ICInt(value:Int);
	ICFloat(value:String);
	ICString(value:String);
	ICBool(value:Bool);
	ICNull;
	ICThis;
	ICSuper;
}

typedef IrCatch = {
	local:IrVar,
	body:IrExpr,
	span:IrSpan
}

typedef IrSwitchCase = {
	values:Array<IrExpr>,
	body:IrExpr,
	span:IrSpan
}

typedef IrObjectField = {
	name:String,
	expr:IrExpr,
	span:IrSpan
}

/**
 * Structured Typed HIR expression kinds.
 * Redline 2: Preserves integer range for, while, do-while, if, exhaustive switch,
 * and lexical blocks without flattening to CFG/goto.
 * Redline 3: Carries CastKind on ECast, plus FloatRole/UseMode on every IrExpr/IrVar.
 */
enum IrExprKind {
	EConst(c:IrConst);
	ELocal(v:IrVar);
	EArray(target:IrExpr, index:IrExpr);
	EBinOp(op:IrBinOp, lhs:IrExpr, rhs:IrExpr);
	EUnOp(op:IrUnOp, isPostfix:Bool, operand:IrExpr);
	EField(target:IrExpr, fieldName:String, isStatic:Bool);
	ETypeExpr(fullName:String);
	ECall(callee:IrExpr, args:Array<IrExpr>);
	ENew(classFullName:String, typeParams:Array<IrType>, args:Array<IrExpr>);
	EFunction(func:IrFunc);
	EVar(v:IrVar, init:Null<IrExpr>);
	EBlock(stmts:Array<IrExpr>);
	EIf(cond:IrExpr, thenBranch:IrExpr, elseBranch:Null<IrExpr>);
	ERangeFor(iterVar:IrVar, startExpr:IrExpr, endExpr:IrExpr, body:IrExpr);
	EWhile(cond:IrExpr, body:IrExpr, isDoWhile:Bool);
	ESwitch(subject:IrExpr, cases:Array<IrSwitchCase>, defaultBody:Null<IrExpr>, isExhaustive:Bool);
	ETry(body:IrExpr, catches:Array<IrCatch>);
	EReturn(value:Null<IrExpr>);
	EBreak;
	EContinue;
	EThrow(value:IrExpr);
	ECast(expr:IrExpr, targetTy:IrType, castKind:CastKind);
	EArrayDecl(elements:Array<IrExpr>);
	EObjectDecl(typeId:Int, fields:Array<IrObjectField>);
	EMeta(meta:IrMetaEntry, inner:IrExpr);
	EEnumIndex(expr:IrExpr);
	EEnumParameter(expr:IrExpr, enumFullName:String, ctorName:String, paramIndex:Int);
}
