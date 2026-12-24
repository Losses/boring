package typer;

import typer.Ast.BinOp;
import typer.Ast.MetaEntry;
import typer.Ast.UnOp;
import typer.Source.Span;
import typer.Types.FloatRole;
import typer.Types.ReprRole;
import typer.Types.Ty;
import typer.Types.TypeParamInfo;

/**
 * Complete typed program returned by the Bidirectional Typer.
 */
typedef TypedProgram = {
	modules:Array<TypedModule>,
	mainModule:Null<String>,
	mainType:Null<String>
}

typedef TypedModule = {
	name:String,
	fileIdx:Int,
	filePath:String,
	imports:Array<String>,
	types:Array<TypedTypeDecl>,
	span:Span
}

/**
 * Metadata marker matching Haxe Typer's ClassKind for abstracts (RB01).
 */
enum ClassKindMarker {
	KNormal;
	KAbstractImpl(abstractFullName:String);
	KExtension;
	KTopLevel;
}

enum TypedTypeDecl {
	TTDClass(decl:TypedClassDecl);
	TTDInterface(decl:TypedClassDecl);
	TTDEnum(decl:TypedEnumDecl);
	TTDAbstract(decl:TypedAbstractDecl);
	TTDTypedef(decl:TypedTypedefDecl);
}

typedef TypedClassDecl = {
	fullName:String,
	pack:Array<String>,
	name:String,
	meta:Array<MetaEntry>,
	reprRole:ReprRole,
	capFlags:Int,
	classKind:ClassKindMarker,
	isExtern:Bool,
	isPrivate:Bool,
	isFinal:Bool,
	isAbstract:Bool,
	isInterface:Bool,
	typeParams:Array<TypeParamInfo>,
	superClass:Null<Ty>,
	interfaces:Array<Ty>,
	ctor:Null<TypedField>,
	fields:Array<TypedField>,
	statics:Array<TypedField>,
	declOrder:Int,
	span:Span
}

typedef TypedEnumCtor = {
	name:String,
	index:Int,
	args:Array<TypedVar>,
	ty:Ty,
	declOrder:Int,
	span:Span
}

typedef TypedEnumDecl = {
	fullName:String,
	pack:Array<String>,
	name:String,
	meta:Array<MetaEntry>,
	reprRole:ReprRole,
	capFlags:Int,
	isExtern:Bool,
	isPrivate:Bool,
	typeParams:Array<TypeParamInfo>,
	ctors:Array<TypedEnumCtor>,
	declOrder:Int,
	span:Span
}

typedef TypedAbstractDecl = {
	fullName:String,
	implFullName:String,
	pack:Array<String>,
	name:String,
	meta:Array<MetaEntry>,
	reprRole:ReprRole,
	capFlags:Int,
	isExtern:Bool,
	isPrivate:Bool,
	typeParams:Array<TypeParamInfo>,
	underlying:Ty,
	fromTypes:Array<Ty>,
	toTypes:Array<Ty>,
	fromFieldCount:Int,
	toFieldCount:Int,
	fields:Array<TypedField>,
	statics:Array<TypedField>,
	declOrder:Int,
	span:Span
}

typedef TypedTypedefDecl = {
	fullName:String,
	pack:Array<String>,
	name:String,
	meta:Array<MetaEntry>,
	isExtern:Bool,
	isPrivate:Bool,
	typeParams:Array<TypeParamInfo>,
	target:Ty,
	declOrder:Int,
	span:Span
}

enum TypedFieldKind {
	TFKVar(isFinal:Bool, isConst:Bool);
	TFKMethod(func:TypedFunc);
}

typedef TypedField = {
	name:String,
	meta:Array<MetaEntry>,
	isPublic:Bool,
	isStatic:Bool,
	isFinal:Bool,
	isInline:Bool,
	isMacro:Bool,
	isOverride:Bool,
	isExtern:Bool,
	ty:Ty,
	kind:TypedFieldKind,
	init:Null<TypedExpr>,
	declOrder:Int,
	span:Span
}

/**
 * Local variable or parameter with globally unique monotonic id (RB03).
 */
typedef TypedVar = {
	id:Int,
	name:String,
	ty:Ty,
	isMutable:Bool,
	isInout:Bool,
	isCaptured:Bool,
	floatRole:FloatRole,
	span:Span,
	?isOptional:Bool,
	?defaultExpr:Null<TypedExpr>
}

typedef TypedFunc = {
	args:Array<TypedVar>,
	retTy:Ty,
	body:Null<TypedExpr>,
	span:Span
}

typedef TypedExpr = {
	kind:TypedExprKind,
	ty:Ty,
	span:Span,
	floatRole:FloatRole
}

enum TypedConst {
	TCInt(value:Int);
	TCFloat(value:String);
	TCString(value:String);
	TCBool(value:Bool);
	TCNull;
	TCThis;
	TCSuper;
}

typedef TypedCatch = {
	local:TypedVar,
	body:TypedExpr,
	span:Span
}

typedef TypedSwitchCase = {
	values:Array<TypedExpr>,
	body:TypedExpr,
	span:Span
}

typedef TypedObjectField = {
	name:String,
	expr:TypedExpr,
	span:Span
}

enum TypedExprKind {
	TConst(c:TypedConst);
	TLocal(v:TypedVar);
	TArray(target:TypedExpr, index:TypedExpr);
	TBinOp(op:BinOp, lhs:TypedExpr, rhs:TypedExpr);
	TUnOp(op:UnOp, isPostfix:Bool, operand:TypedExpr);
	TField(target:TypedExpr, fieldName:String, isStatic:Bool);
	TTypeExpr(fullName:String);
	TCall(callee:TypedExpr, args:Array<TypedExpr>);
	TNew(classFullName:String, typeParams:Array<Ty>, args:Array<TypedExpr>);
	TFunction(func:TypedFunc);
	TVar(v:TypedVar, init:Null<TypedExpr>);
	TBlock(stmts:Array<TypedExpr>);
	TIf(cond:TypedExpr, thenBranch:TypedExpr, elseBranch:Null<TypedExpr>);
	TWhile(cond:TypedExpr, body:TypedExpr, isDoWhile:Bool);
	TSwitch(subject:TypedExpr, cases:Array<TypedSwitchCase>, defaultBody:Null<TypedExpr>);
	TTry(body:TypedExpr, catches:Array<TypedCatch>);
	TReturn(value:Null<TypedExpr>);
	TBreak;
	TContinue;
	TThrow(value:TypedExpr);
	TCast(expr:TypedExpr, targetTy:Ty);
	TArrayDecl(elements:Array<TypedExpr>);
	TObjectDecl(fields:Array<TypedObjectField>);
	TMeta(meta:MetaEntry, inner:TypedExpr);
	/**
	 * Enum tag extraction matching Haxe Typer TEnumIndex (RB02).
	 */
	TEnumIndex(expr:TypedExpr);
	/**
	 * Enum constructor argument extraction matching Haxe Typer TEnumParameter (RB02).
	 */
	TEnumParameter(expr:TypedExpr, enumFullName:String, ctorName:String, paramIndex:Int);
}
