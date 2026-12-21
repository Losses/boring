package typer;

import typer.Source.Span;

/**
 * Untyped Haxe / Boring AST produced by the Parser after #if preprocessing.
 */
typedef FileAst = {
	fileIdx:Int,
	filePath:String,
	pkg:Array<String>,
	imports:Array<ImportDecl>,
	usings:Array<UsingDecl>,
	decls:Array<TypeDecl>,
	span:Span
}

enum ImportMode {
	IMNormal;
	IMAlias(alias:String);
	IMAll;
}

typedef ImportDecl = {
	path:Array<String>,
	mode:ImportMode,
	span:Span
}

typedef UsingDecl = {
	path:Array<String>,
	span:Span
}

/**
 * Metadata annotation such as @name, @:name, @:dataClass, @:valueType,
 * @:extension, @:topLevel, @:sharedHandle, @:sealed, or @:build(expr).
 */
typedef MetaEntry = {
	name:String,
	isColon:Bool,
	params:Array<Expr>,
	span:Span
}

enum TypeDecl {
	TDClass(decl:ClassDecl);
	TDInterface(decl:InterfaceDecl);
	TDEnum(decl:EnumDecl);
	TDAbstract(decl:AbstractDecl);
	TDTypedef(decl:TypedefDecl);
}

typedef TypeParamDecl = {
	name:String,
	constraints:Array<TypeRef>,
	defaultType:Null<TypeRef>,
	meta:Array<MetaEntry>,
	span:Span
}

typedef ClassDecl = {
	name:String,
	meta:Array<MetaEntry>,
	isExtern:Bool,
	isPrivate:Bool,
	isFinal:Bool,
	typeParams:Array<TypeParamDecl>,
	superClass:Null<TypeRef>,
	interfaces:Array<TypeRef>,
	fields:Array<FieldDecl>,
	declOrder:Int,
	span:Span
}

typedef InterfaceDecl = {
	name:String,
	meta:Array<MetaEntry>,
	isExtern:Bool,
	isPrivate:Bool,
	typeParams:Array<TypeParamDecl>,
	superInterfaces:Array<TypeRef>,
	fields:Array<FieldDecl>,
	declOrder:Int,
	span:Span
}

typedef EnumDecl = {
	name:String,
	meta:Array<MetaEntry>,
	isExtern:Bool,
	isPrivate:Bool,
	typeParams:Array<TypeParamDecl>,
	ctors:Array<EnumCtorDecl>,
	declOrder:Int,
	span:Span
}

typedef EnumCtorDecl = {
	name:String,
	meta:Array<MetaEntry>,
	params:Array<FuncParam>,
	declOrder:Int,
	span:Span
}

typedef AbstractDecl = {
	name:String,
	meta:Array<MetaEntry>,
	isExtern:Bool,
	isPrivate:Bool,
	isEnum:Bool,
	typeParams:Array<TypeParamDecl>,
	underlying:Null<TypeRef>,
	fromTypes:Array<TypeRef>,
	toTypes:Array<TypeRef>,
	fields:Array<FieldDecl>,
	declOrder:Int,
	span:Span
}

typedef TypedefDecl = {
	name:String,
	meta:Array<MetaEntry>,
	isExtern:Bool,
	isPrivate:Bool,
	typeParams:Array<TypeParamDecl>,
	target:TypeRef,
	declOrder:Int,
	span:Span
}

enum FieldAccess {
	FADefault;
	FANull;
	FAGet;
	FASet;
	FADynamic;
	FANever;
}

enum FieldKind {
	FKVar(get:FieldAccess, set:FieldAccess, ty:Null<TypeRef>, init:Null<Expr>);
	FKFinal(ty:Null<TypeRef>, init:Null<Expr>);
	FKFunc(typeParams:Array<TypeParamDecl>, params:Array<FuncParam>, retTy:Null<TypeRef>, body:Null<Expr>);
}

typedef FieldDecl = {
	name:String,
	meta:Array<MetaEntry>,
	isPublic:Bool,
	isPrivate:Bool,
	isStatic:Bool,
	isInline:Bool,
	isMacro:Bool,
	isOverride:Bool,
	isExtern:Bool,
	isFinal:Bool,
	isOverload:Bool,
	kind:FieldKind,
	declOrder:Int,
	span:Span
}

typedef FuncParam = {
	name:String,
	meta:Array<MetaEntry>,
	isOptional:Bool,
	hasQuestionMark:Bool,
	isRest:Bool,
	ty:Null<TypeRef>,
	defaultExpr:Null<Expr>,
	span:Span
}

typedef AnonFieldDecl = {
	name:String,
	isOptional:Bool,
	isFinal:Bool,
	ty:TypeRef,
	span:Span
}

enum TypeRef {
	TRPath(pack:Array<String>, name:String, sub:Null<String>, params:Array<TypeRef>, span:Span);
	TRFunction(args:Array<TypeRef>, argNames:Array<Null<String>>, ret:TypeRef, span:Span);
	TRAnon(fields:Array<AnonFieldDecl>, span:Span);
	TRIntersection(types:Array<TypeRef>, span:Span);
	TROptional(inner:TypeRef, span:Span);
	TRParent(inner:TypeRef, span:Span);
}

typedef Expr = {
	kind:ExprKind,
	span:Span
}

enum ExprKind {
	// Literals
	EInt(value:String, isHex:Bool);
	EFloat(value:String);
	EString(value:String);
	EInterpString(parts:Array<ExprInterpPart>);
	ERegex(pattern:String, flags:String);
	EBool(value:Bool);
	ENull;
	// Identifiers & member access
	EIdent(name:String);
	EThis;
	ESuper;
	EField(target:Expr, name:String, isSafeNav:Bool);
	EIndex(target:Expr, index:Expr);
	// Aggregates
	EArray(elements:Array<Expr>);
	EMap(entries:Array<MapEntry>);
	EObject(fields:Array<ObjectField>);
	ENew(typeRef:TypeRef, args:Array<Expr>);
	// Calls & operators
	ECall(callee:Expr, args:Array<Expr>);
	EBinOp(op:BinOp, lhs:Expr, rhs:Expr);
	EUnOp(op:UnOp, isPostfix:Bool, operand:Expr);
	EParent(inner:Expr);
	// Control flow
	EBlock(stmts:Array<Expr>);
	EIf(cond:Expr, thenBranch:Expr, elseBranch:Null<Expr>);
	ETernary(cond:Expr, thenBranch:Expr, elseBranch:Expr);
	ESwitch(subject:Expr, cases:Array<SwitchCase>, defaultBody:Null<Expr>);
	EFor(varName:String, iter:Expr, body:Expr);
	EWhile(cond:Expr, body:Expr, isDoWhile:Bool);
	EBreak;
	EContinue;
	EReturn(value:Null<Expr>);
	// Exceptions
	ETry(body:Expr, catches:Array<CatchClause>);
	EThrow(value:Expr);
	// Bindings & closures
	ELocalVar(name:String, isFinal:Bool, ty:Null<TypeRef>, init:Null<Expr>);
	EFunction(name:Null<String>, typeParams:Array<TypeParamDecl>, params:Array<FuncParam>, retTy:Null<TypeRef>, body:Expr);
	// Casts, checks, metadata
	ECast(expr:Expr, ty:Null<TypeRef>);
	ETypeCheck(expr:Expr, ty:TypeRef);
	EUntyped(expr:Expr);
	EMeta(meta:MetaEntry, inner:Expr);
}

enum ExprInterpPart {
	EIPText(text:String);
	EIPExpr(expr:Expr);
}

typedef MapEntry = {
	key:Expr,
	value:Expr,
	span:Span
}

typedef ObjectField = {
	name:String,
	value:Expr,
	isQuoted:Bool,
	span:Span
}

typedef CatchClause = {
	name:String,
	ty:TypeRef,
	body:Expr,
	span:Span
}

typedef SwitchCase = {
	patterns:Array<Pattern>,
	guard:Null<Expr>,
	body:Expr,
	span:Span
}

enum Pattern {
	PWildcard(span:Span);
	PVar(name:String, span:Span);
	PLiteral(expr:Expr);
	POr(left:Pattern, right:Pattern, span:Span);
	PCapture(name:String, inner:Pattern, span:Span);
	PCtor(path:Array<String>, args:Array<Pattern>, span:Span);
	PObject(fields:Array<PatternField>, span:Span);
	PArray(elements:Array<Pattern>, span:Span);
}

typedef PatternField = {
	name:String,
	pattern:Pattern,
	span:Span
}

enum BinOp {
	BOAdd;
	BOSub;
	BOMul;
	BODiv;
	BOMod;
	BOAnd;
	BOOr;
	BOEq;
	BONe;
	BOLt;
	BOLe;
	BOGt;
	BOGe;
	BOBitAnd;
	BOBitOr;
	BOBitXor;
	BOShl;
	BOShr;
	BOUShr;
	BONullCoalesce;
	BOInterval;
	BOIn;
	BOAssign;
	BOAssignOp(inner:BinOp);
}

enum UnOp {
	UONeg;
	UONot;
	UOBitNot;
	UOInc;
	UODec;
	UOSpread;
}

class AstMeta {
	public static function hasMeta(meta:Array<MetaEntry>, name:String):Bool {
		var i = 0;
		while (i < meta.length) {
			if (meta[i].name == name) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	public static function isDataClass(meta:Array<MetaEntry>):Bool {
		return hasMeta(meta, "dataClass");
	}

	public static function isValueType(meta:Array<MetaEntry>):Bool {
		return hasMeta(meta, "valueType");
	}

	public static function isExtension(meta:Array<MetaEntry>):Bool {
		return hasMeta(meta, "extension");
	}

	public static function isTopLevel(meta:Array<MetaEntry>):Bool {
		return hasMeta(meta, "topLevel");
	}

	public static function isSharedHandle(meta:Array<MetaEntry>):Bool {
		return hasMeta(meta, "sharedHandle");
	}

	public static function isSealed(meta:Array<MetaEntry>):Bool {
		return hasMeta(meta, "sealed");
	}

	public static function isBuild(meta:Array<MetaEntry>):Bool {
		return hasMeta(meta, "build");
	}
}
