package beep;

/**
 * Source span (0-based UTF-8 byte offsets, 1-based line and column).
 */
typedef Span = {
	file:String,
	start:Int,
	end:Int,
	line:Int,
	col:Int
}

typedef LexError = {
	message:String,
	span:Span
}

typedef ParseError = LexError;

typedef Ident = {
	name:String,
	span:Span
}

enum Visibility {
	VPrivate;
	VPackage;
	VPublic;
}

enum EffectKind {
	EPure;
	EReads;
	EWrites;
}

enum NumSuffix {
	SNone;
	SDecimal;
	SMs;
	SSec;
	STick;
	STicks;
	SI64;
	SU64;
	SF32;
	SF64;
}

typedef Attr = {
	name:String,
	isColonMeta:Bool,
	args:Array<Expr>,
	span:Span
}

typedef GenericParam = {
	name:String,
	bounds:Array<TypeExpr>,
	defaultType:Null<TypeExpr>,
	span:Span
}

typedef WhereBound = {
	target:TypeExpr,
	bounds:Array<TypeExpr>,
	span:Span
}

typedef Param = {
	name:String,
	ty:Null<TypeExpr>,
	isInout:Bool,
	isMut:Bool,
	isSelf:Bool,
	defaultExpr:Null<Expr>,
	span:Span
}

typedef FieldDecl = {
	vis:Visibility,
	attrs:Array<Attr>,
	name:String,
	ty:TypeExpr,
	defaultExpr:Null<Expr>,
	declOrder:Int,
	span:Span
}

typedef EnumVariant = {
	attrs:Array<Attr>,
	name:String,
	?tagValue:Null<String>,
	payload:EnumVariantPayload,
	?discriminant:Null<Expr>,
	declOrder:Int,
	span:Span
}

enum EnumVariantPayload {
	PVUnit;
	PVTuple(types:Array<TypeExpr>);
	PVNamed(fields:Array<FieldDecl>);
}

typedef ModuleDecl = {
	name:Null<Array<String>>,
	imports:Array<ImportDecl>,
	decls:Array<TopDecl>,
	span:Span
}

typedef ImportSymbol = {
	name:String,
	alias:Null<String>,
	span:Span
}

typedef ImportDecl = {
	vis:Visibility,
	path:Array<String>,
	symbols:Null<Array<ImportSymbol>>,
	alias:Null<String>,
	span:Span
}

enum TopDecl {
	DFn(d:FnDecl);
	DRecord(d:RecordDecl);
	DEnum(d:EnumDecl);
	DInterface(d:InterfaceDecl);
	DImpl(d:ImplDecl);
	DTypeAlias(d:TypeAliasDecl);
	DConst(d:ConstDecl);
	DIsland(d:IslandDecl);
	DGraph(d:GraphDecl);
	DExtern(d:ExternDecl);
	DHostClass(d:HostClassDecl);
	DHost(d:HostDecl);
	DFrom(d:FromDecl);
	DBudget(d:BudgetDecl);
	DDomain(d:DomainDecl);
	DSlot(d:SlotDecl);
	DAdapter(d:AdapterDecl);
	DPlugin(d:PluginDecl);
	DLoad(d:LoadDecl);
	DProject(d:ProjectDecl);
	DLet(d:LetDecl);
}

typedef FnDecl = {
	vis:Visibility,
	attrs:Array<Attr>,
	effect:Null<EffectKind>,
	isFlow:Bool,
	isExtern:Bool,
	name:String,
	typeParams:Array<GenericParam>,
	params:Array<Param>,
	?progressType:Null<TypeExpr>,
	retType:Null<TypeExpr>,
	fromParam:Null<String>,
	?emits:Array<String>,
	whereBounds:Array<WhereBound>,
	body:Null<FnBody>,
	span:Span
}

enum FnBody {
	FBlock(stmts:Array<Stmt>);
	FExpr(expr:Expr);
}

typedef RecordDecl = {
	vis:Visibility,
	attrs:Array<Attr>,
	name:String,
	typeParams:Array<GenericParam>,
	?derives:Array<String>,
	?whereBounds:Array<WhereBound>,
	fields:Array<FieldDecl>,
	methods:Array<FnDecl>,
	span:Span
}

typedef EnumFromRule = {
	source:TypeExpr,
	variant:String,
	span:Span
}

typedef EnumDecl = {
	vis:Visibility,
	attrs:Array<Attr>,
	isOpen:Bool,
	name:String,
	typeParams:Array<GenericParam>,
	?tagField:Null<String>,
	?fromRules:Array<EnumFromRule>,
	variants:Array<EnumVariant>,
	methods:Array<FnDecl>,
	span:Span
}

typedef InterfaceDecl = {
	vis:Visibility,
	attrs:Array<Attr>,
	isExtern:Bool,
	name:String,
	typeParams:Array<GenericParam>,
	superBounds:Array<TypeExpr>,
	assocTypes:Array<AssocTypeDecl>,
	methods:Array<FnDecl>,
	span:Span
}

typedef AssocTypeDecl = GenericParam;

typedef ImplDecl = {
	attrs:Array<Attr>,
	typeParams:Array<GenericParam>,
	iface:Null<TypeExpr>,
	target:TypeExpr,
	whereBounds:Array<WhereBound>,
	assocBindings:Array<AssocTypeBinding>,
	methods:Array<FnDecl>,
	span:Span
}

typedef AssocTypeBinding = {
	name:String,
	ty:TypeExpr,
	span:Span
}

typedef TypeAliasDecl = {
	vis:Visibility,
	attrs:Array<Attr>,
	name:String,
	typeParams:Array<GenericParam>,
	?kindAnnotation:Null<TypeExpr>,
	target:TypeExpr,
	?whereBounds:Array<WhereBound>,
	span:Span
}

typedef ConstDecl = {
	vis:Visibility,
	attrs:Array<Attr>,
	name:String,
	ty:Null<TypeExpr>,
	value:Expr,
	span:Span
}

typedef LetDecl = {
	vis:Visibility,
	name:String,
	ty:Null<TypeExpr>,
	value:Expr,
	span:Span
}

typedef IslandDecl = {
	vis:Visibility,
	attrs:Array<Attr>,
	name:String,
	typeParams:Array<GenericParam>,
	?keyParam:Null<Param>,
	?modifiers:Array<String>,
	?replies:Array<String>,
	members:Array<IslandMember>,
	span:Span
}

enum IslandMember {
	IMState(fields:Array<FieldDecl>, span:Span);
	IMUses(name:String, ty:TypeExpr, span:Span);
	IMInPort(name:String, ty:TypeExpr, span:Span);
	IMOutPort(name:String, ty:TypeExpr, span:Span);
	IMHandler(attrs:Array<Attr>, port:String, param:Null<Param>, body:Array<Stmt>, span:Span);
	IMMethod(fn:FnDecl);
	IMConst(c:ConstDecl);
	IMGraph(decl:GraphDecl);
	IMIsland(decl:IslandDecl);
}

typedef GraphGroup = {
	kind:String,
	name:String,
	items:Array<String>,
	span:Span
}

typedef GraphDecl = {
	vis:Visibility,
	attrs:Array<Attr>,
	name:String,
	?modifiers:Array<String>,
	?groups:Array<GraphGroup>,
	edges:Array<GraphEdge>,
	discards:Array<Expr>,
	span:Span
}

typedef GraphEdge = {
	source:Expr,
	bidi:Bool,
	target:Expr,
	policy:Null<WirePolicy>,
	hasDelay:Bool,
	span:Span
}

typedef WirePolicy = {
	kind:String,
	arg:Null<Expr>,
	span:Span
}

typedef ExternDecl = {
	vis:Visibility,
	attrs:Array<Attr>,
	inner:TopDecl,
	span:Span
}

typedef HostClassDecl = RecordDecl;

typedef HostDecl = {
	vis:Visibility,
	name:String,
	args:Array<NamedOrPosArg>,
	body:Array<Stmt>,
	span:Span
}

typedef FromDecl = {
	source:TypeExpr,
	target:Expr,
	span:Span
}

typedef BudgetDecl = {
	vis:Visibility,
	name:String,
	entries:Array<FieldInit>,
	span:Span
}

typedef DomainDecl = {
	name:String,
	members:Array<String>,
	span:Span
}

typedef SlotDecl = AssocTypeBinding;

typedef AdapterRoute = {
	directive:String,
	sourcePort:String,
	targetPort:String,
	span:Span
}

typedef AdapterDecl = {
	name:String,
	contractArgs:Array<Expr>,
	routes:Array<AdapterRoute>,
	members:Array<IslandMember>,
	span:Span
}

typedef PluginDecl = {
	name:String,
	ty:TypeExpr,
	members:Array<IslandMember>,
	span:Span
}

typedef LoadDecl = {
	pluginName:String,
	slotName:String,
	span:Span
}

typedef ProjectDecl = {
	entries:Array<FieldInit>,
	span:Span
}

typedef TypeMatchArm = {
	pattern:TypeExpr,
	body:TypeExpr,
	span:Span
}

enum TypeExpr {
	TyNamed(path:Array<String>, args:Array<TypeExpr>, span:Span);
	TyFn(params:Array<TypeExpr>, ret:TypeExpr, isFlow:Bool, span:Span);
	TyTuple(items:Array<TypeExpr>, span:Span);
	TyDyn(iface:TypeExpr, span:Span);
	TyRecord(fields:Array<FieldDecl>, span:Span);
	TyUnion(left:TypeExpr, right:TypeExpr, span:Span);
	TyPlus(left:TypeExpr, right:TypeExpr, span:Span);
	TyMinus(left:TypeExpr, keys:Array<String>, span:Span);
	TyLiteral(raw:String, span:Span);
	TyInout(inner:TypeExpr, span:Span);
	TyCall(name:String, args:Array<TypeExpr>, span:Span);
	TyArrayLit(items:Array<TypeExpr>, span:Span);
	TyMatch(scrutinee:TypeExpr, arms:Array<TypeMatchArm>, span:Span);
	TyIf(cond:Expr, thenTy:TypeExpr, elseTy:Null<TypeExpr>, span:Span);
	TySelf(span:Span);
	TyUnit(span:Span);
}

enum Pattern {
	PWildcard(span:Span);
	PIdent(name:String, span:Span);
	PLit(expr:Expr, span:Span);
	PTuple(items:Array<Pattern>, span:Span);
	PVariant(path:Array<String>, args:Array<Pattern>, named:Array<PatternField>, span:Span);
	PRecord(path:Null<Array<String>>, fields:Array<PatternField>, hasRest:Bool, span:Span);
	POr(left:Pattern, right:Pattern, span:Span);
}

typedef PatternField = {
	name:String,
	pat:Null<Pattern>,
	span:Span
}

typedef MatchArm = {
	pattern:Pattern,
	guard:Null<Expr>,
	body:Expr,
	span:Span
}

typedef RaceArm = {
	pattern:Pattern,
	awaitExpr:Null<Expr>,
	guard:Null<Expr>,
	body:Expr,
	span:Span
}

enum Stmt {
	SLet(pat:Pattern, ty:Null<TypeExpr>, init:Expr, elseBlock:Null<Array<Stmt>>, span:Span);
	SVar(name:String, ty:Null<TypeExpr>, init:Expr, span:Span);
	SAssign(target:Expr, op:AssignOp, value:Expr, span:Span);
	SExpr(expr:Expr, span:Span);
	SReturn(value:Null<Expr>, span:Span);
	SBreak(value:Null<Expr>, span:Span);
	SContinue(span:Span);
	SDefer(stmt:Stmt, span:Span);
	SFor(pat:Pattern, iter:Expr, body:Array<Stmt>, span:Span);
	SWhile(cond:Expr, body:Array<Stmt>, span:Span);
	SLoop(body:Array<Stmt>, span:Span);
	SCheckpoint(label:Expr, span:Span);
	SEmit(port:Expr, value:Expr, span:Span);
}

enum AssignOp {
	AEq;
	APlusEq;
	AMinusEq;
	AStarEq;
	ASlashEq;
	APercentEq;
}

typedef NamedOrPosArg = {
	name:Null<String>,
	isInout:Bool,
	value:Expr,
	span:Span
}

typedef FieldInit = {
	name:String,
	value:Expr,
	span:Span
}

enum StringPart {
	SPLit(text:String);
	SPExpr(expr:Expr);
}

enum BinOp {
	OpPipe;
	OpRange;
	OpRangeEq;
	OpOr;
	OpAnd;
	OpBitOr;
	OpBitXor;
	OpBitAnd;
	OpEq;
	OpNotEq;
	OpLt;
	OpLtEq;
	OpGt;
	OpGtEq;
	OpIs;
	OpSpaceship;
	OpShl;
	OpShr;
	OpUShr;
	OpAdd;
	OpSub;
	OpMul;
	OpDiv;
	OpMod;
	OpNullCoalesce;
}

enum UnOp {
	UNeg;
	UNot;
	UBitNot;
}

typedef MapEntry = {
	key:Expr,
	value:Expr
};

enum Expr {
	EInt(raw:String, suffix:NumSuffix, span:Span);
	EFloat(raw:String, suffix:NumSuffix, span:Span);
	EBool(value:Bool, span:Span);
	EString(value:String, isRaw:Bool, span:Span);
	EBytes(value:String, span:Span);
	EInterpString(parts:Array<StringPart>, span:Span);
	EChar(value:String, span:Span);
	EUnit(span:Span);
	EIdent(name:String, span:Span);
	ESpecial(name:String, span:Span);
	EField(obj:Expr, field:String, span:Span);
	EIndex(obj:Expr, index:Expr, span:Span);
	ECall(callee:Expr, typeArgs:Array<TypeExpr>, args:Array<NamedOrPosArg>, span:Span);
	EUnary(op:UnOp, operand:Expr, span:Span);
	EBinary(op:BinOp, left:Expr, right:Expr, span:Span);
	ETry(operand:Expr, span:Span);
	EAwait(operand:Expr, span:Span);
	EBlock(stmts:Array<Stmt>, tail:Null<Expr>, span:Span);
	EIf(cond:Expr, thenBranch:Array<Stmt>, elseBranch:Null<Expr>, span:Span);
	EMatch(scrutinee:Expr, arms:Array<MatchArm>, span:Span);
	ERace(arms:Array<RaceArm>, span:Span);
	EClosure(params:Array<Param>, retType:Null<TypeExpr>, isFlow:Bool, body:FnBody, span:Span);
	ERecordInit(path:Null<Array<String>>, fields:Array<FieldInit>, span:Span);
	EArray(items:Array<Expr>, span:Span);
	ETuple(items:Array<Expr>, span:Span);
	EMap(entries:Array<MapEntry>, span:Span);
	EReturn(value:Null<Expr>, span:Span);
	EBreak(value:Null<Expr>, span:Span);
	EContinue(span:Span);
	EAs(expr:Expr, ty:TypeExpr, span:Span);
	EFlowBlock(name:String, mode:Null<String>, body:Array<Stmt>, span:Span);
	ESpawn(target:Expr, span:Span);
	ECancelFlow(name:String, span:Span);
	EJoin(handle:Expr, span:Span);
}

/**
 * Deterministic JSON printer and summary helper for Beep ASTs.
 */
class AstPrinter {
	public static function escapeJson(s:String):String {
		var hex = "0123456789abcdef";
		var buf = '"';
		var i = 0;
		while (i < s.length) {
			var c = s.charCodeAt(i);
			if (c == 34) {
				buf = buf + '\\"';
			} else if (c == 92) {
				buf = buf + "\\\\";
			} else if (c == 8) {
				buf = buf + "\\b";
			} else if (c == 12) {
				buf = buf + "\\f";
			} else if (c == 10) {
				buf = buf + "\\n";
			} else if (c == 13) {
				buf = buf + "\\r";
			} else if (c == 9) {
				buf = buf + "\\t";
			} else if (c != null && c >= 0 && c < 32) {
				var hi = (c >> 4) & 15;
				var lo = c & 15;
				buf = buf + "\\u00" + hex.charAt(hi) + hex.charAt(lo);
			} else if (c != null) {
				buf = buf + String.fromCharCode(c);
			}
			i++;
		}
		buf = buf + '"';
		return buf;
	}

	public static function declKind(d:TopDecl):String {
		return switch (d) {
			case DFn(_): "fn";
			case DRecord(_): "record";
			case DEnum(_): "enum";
			case DInterface(_): "interface";
			case DImpl(_): "impl";
			case DTypeAlias(_): "type";
			case DConst(_): "const";
			case DIsland(_): "island";
			case DGraph(_): "graph";
			case DExtern(_): "extern";
			case DHostClass(_): "host_class";
			case DHost(_): "host";
			case DFrom(_): "from";
			case DBudget(_): "budget";
			case DDomain(_): "domain";
			case DSlot(_): "slot";
			case DAdapter(_): "adapter";
			case DPlugin(_): "plugin";
			case DLoad(_): "load";
			case DProject(_): "project";
			case DLet(_): "let";
		};
	}

	public static function declName(d:TopDecl):String {
		return switch (d) {
			case DFn(x): x.name;
			case DRecord(x): x.name;
			case DEnum(x): x.name;
			case DInterface(x): x.name;
			case DImpl(_): "<impl>";
			case DTypeAlias(x): x.name;
			case DConst(x): x.name;
			case DIsland(x): x.name;
			case DGraph(x): x.name;
			case DExtern(x): declName(x.inner);
			case DHostClass(x): x.name;
			case DHost(x): x.name;
			case DFrom(_): "<from>";
			case DBudget(x): x.name;
			case DDomain(x): x.name;
			case DSlot(x): x.name;
			case DAdapter(x): x.name;
			case DPlugin(x): x.name;
			case DLoad(x): x.pluginName + "->" + x.slotName;
			case DProject(_): "<project>";
			case DLet(x): x.name;
		};
	}

	public static function toJson(mod:ModuleDecl):String {
		var buf = '{"module":';
		if (mod.name == null) {
			buf = buf + "null";
		} else {
			buf = buf + escapeJson(mod.name.join("."));
		}
		buf = buf + ',"imports":[';
		var i = 0;
		while (i < mod.imports.length) {
			if (i > 0) buf = buf + ",";
			buf = buf + escapeJson(mod.imports[i].path.join("."));
			i++;
		}
		buf = buf + '],"decls":[';
		var j = 0;
		while (j < mod.decls.length) {
			if (j > 0) buf = buf + ",";
			var d = mod.decls[j];
			buf = buf + '{"kind":' + escapeJson(declKind(d)) + ',"name":' + escapeJson(declName(d)) + "}";
			j++;
		}
		buf = buf + "]}";
		return buf;
	}


	public static function printTypeExpr(t:TypeExpr):String {
		return switch (t) {
			case TyNamed(path, args, _):
				var aBuf = "";
				var i = 0;
				while (i < args.length) {
					if (i > 0) aBuf = aBuf + ",";
					aBuf = aBuf + printTypeExpr(args[i]);
					i++;
				}
				'{"kind":"named","path":' + escapeJson(path.join(".")) + ',"args":[' + aBuf + "]}";
			case TyFn(params, ret, isFlow, _):
				var pBuf = "";
				var i = 0;
				while (i < params.length) {
					if (i > 0) pBuf = pBuf + ",";
					pBuf = pBuf + printTypeExpr(params[i]);
					i++;
				}
				'{"kind":"fn","isFlow":' + (isFlow ? "true" : "false") + ',"params":[' + pBuf + '],"ret":' + printTypeExpr(ret) + "}";
			case TyTuple(items, _):
				var tBuf = "";
				var i = 0;
				while (i < items.length) {
					if (i > 0) tBuf = tBuf + ",";
					tBuf = tBuf + printTypeExpr(items[i]);
					i++;
				}
				'{"kind":"tuple","items":[' + tBuf + "]}";
			case TyDyn(iface, _):
				'{"kind":"dyn","iface":' + printTypeExpr(iface) + "}";
			case TyRecord(fields, _):
				var fBuf = "";
				var i = 0;
				while (i < fields.length) {
					if (i > 0) fBuf = fBuf + ",";
					fBuf = fBuf + '{"name":' + escapeJson(fields[i].name) + ',"ty":' + printTypeExpr(fields[i].ty) + "}";
					i++;
				}
				'{"kind":"record","fields":[' + fBuf + "]}";
			case TyUnion(left, right, _):
				'{"kind":"union","left":' + printTypeExpr(left) + ',"right":' + printTypeExpr(right) + "}";
			case TyPlus(left, right, _):
				'{"kind":"plus","left":' + printTypeExpr(left) + ',"right":' + printTypeExpr(right) + "}";
			case TyMinus(left, keys, _):
				var kBuf = "";
				var i = 0;
				while (i < keys.length) {
					if (i > 0) kBuf = kBuf + ",";
					kBuf = kBuf + escapeJson(keys[i]);
					i++;
				}
				'{"kind":"minus","left":' + printTypeExpr(left) + ',"keys":[' + kBuf + "]}";
			case TyLiteral(raw, _):
				'{"kind":"literal","raw":' + escapeJson(raw) + "}";
			case TyInout(inner, _):
				'{"kind":"inout","inner":' + printTypeExpr(inner) + "}";
			case TyCall(name, args, _):
				var aBuf = "";
				var i = 0;
				while (i < args.length) {
					if (i > 0) aBuf = aBuf + ",";
					aBuf = aBuf + printTypeExpr(args[i]);
					i++;
				}
				'{"kind":"call","name":' + escapeJson(name) + ',"args":[' + aBuf + "]}";
			case TyArrayLit(items, _):
				var aBuf = "";
				var i = 0;
				while (i < items.length) {
					if (i > 0) aBuf = aBuf + ",";
					aBuf = aBuf + printTypeExpr(items[i]);
					i++;
				}
				'{"kind":"array","items":[' + aBuf + "]}";
			case TyMatch(scrutinee, arms, _):
				var mBuf = "";
				var i = 0;
				while (i < arms.length) {
					if (i > 0) mBuf = mBuf + ",";
					mBuf = mBuf + '{"pattern":' + printTypeExpr(arms[i].pattern) + ',"body":' + printTypeExpr(arms[i].body) + "}";
					i++;
				}
				'{"kind":"match","scrutinee":' + printTypeExpr(scrutinee) + ',"arms":[' + mBuf + "]}";
			case TyIf(cond, thenTy, elseTy, _):
				var elseJson = elseTy == null ? "null" : printTypeExpr(elseTy);
				'{"kind":"if","cond":' + printExpr(cond) + ',"then":' + printTypeExpr(thenTy) + ',"else":' + elseJson + "}";
			case TySelf(_):
				'{"kind":"self"}';
			case TyUnit(_):
				'{"kind":"unit"}';
		};
	}

	public static function printIslandMember(m:IslandMember):String {
		return switch (m) {
			case IMState(fields, _):
				'{"kind":"state","count":' + fields.length + "}";
			case IMUses(name, ty, _):
				'{"kind":"uses","name":' + escapeJson(name) + ',"ty":' + printTypeExpr(ty) + "}";
			case IMInPort(name, ty, _):
				'{"kind":"in","name":' + escapeJson(name) + ',"ty":' + printTypeExpr(ty) + "}";
			case IMOutPort(name, ty, _):
				'{"kind":"out","name":' + escapeJson(name) + ',"ty":' + printTypeExpr(ty) + "}";
			case IMHandler(_, port, _, body, _):
				'{"kind":"handler","port":' + escapeJson(port) + ',"stmts":' + body.length + "}";
			case IMMethod(fn):
				'{"kind":"method","name":' + escapeJson(fn.name) + "}";
			case IMConst(c):
				'{"kind":"const","name":' + escapeJson(c.name) + ',"value":' + printExpr(c.value) + "}";
			case IMGraph(decl):
				'{"kind":"graph","name":' + escapeJson(decl.name) + ',"edges":' + decl.edges.length + ',"discards":' + decl.discards.length + "}";
			case IMIsland(decl):
				var mBuf = "";
				var i = 0;
				while (i < decl.members.length) {
					if (i > 0) mBuf = mBuf + ",";
					mBuf = mBuf + printIslandMember(decl.members[i]);
					i++;
				}
				'{"kind":"island","name":' + escapeJson(decl.name) + ',"members":[' + mBuf + "]}";
		};
	}

	public static function printExpr(e:Expr):String {
		return switch (e) {
			case EInt(raw, _, _):
				'{"kind":"int","raw":' + escapeJson(raw) + "}";
			case EFloat(raw, _, _):
				'{"kind":"float","raw":' + escapeJson(raw) + "}";
			case EBool(value, _):
				'{"kind":"bool","value":' + (value ? "true" : "false") + "}";
			case EString(value, isRaw, _):
				'{"kind":"string","isRaw":' + (isRaw ? "true" : "false") + ',"value":' + escapeJson(value) + "}";
			case EBytes(value, _):
				'{"kind":"bytes","value":' + escapeJson(value) + "}";
			case EInterpString(parts, _):
				'{"kind":"interp_string","parts":' + parts.length + "}";
			case EChar(value, _):
				'{"kind":"char","value":' + escapeJson(value) + "}";
			case EUnit(_):
				'{"kind":"unit"}';
			case EIdent(name, _):
				'{"kind":"ident","name":' + escapeJson(name) + "}";
			case ESpecial(name, _):
				'{"kind":"special","name":' + escapeJson(name) + "}";
			case EField(obj, field, _):
				'{"kind":"field","obj":' + printExpr(obj) + ',"field":' + escapeJson(field) + "}";
			case EIndex(obj, index, _):
				'{"kind":"index","obj":' + printExpr(obj) + ',"index":' + printExpr(index) + "}";
			case ECall(callee, typeArgs, args, _):
				'{"kind":"call","callee":' + printExpr(callee) + ',"typeArgs":' + typeArgs.length + ',"args":' + args.length + "}";
			case EUnary(_, operand, _):
				'{"kind":"unary","operand":' + printExpr(operand) + "}";
			case EBinary(_, left, right, _):
				'{"kind":"binary","left":' + printExpr(left) + ',"right":' + printExpr(right) + "}";
			case ETry(operand, _):
				'{"kind":"try","operand":' + printExpr(operand) + "}";
			case EAwait(operand, _):
				'{"kind":"await","operand":' + printExpr(operand) + "}";
			case EBlock(stmts, tail, _):
				var tailJson = tail == null ? "null" : printExpr(tail);
				'{"kind":"block","stmts":' + stmts.length + ',"tail":' + tailJson + "}";
			case EIf(cond, thenBranch, elseBranch, _):
				var elseJson = elseBranch == null ? "null" : printExpr(elseBranch);
				'{"kind":"if","cond":' + printExpr(cond) + ',"thenStmts":' + thenBranch.length + ',"else":' + elseJson + "}";
			case EMatch(scrutinee, arms, _):
				'{"kind":"match","scrutinee":' + printExpr(scrutinee) + ',"arms":' + arms.length + "}";
			case ERace(arms, _):
				var rBuf = "";
				var i = 0;
				while (i < arms.length) {
					if (i > 0) rBuf = rBuf + ",";
					var aJson = arms[i].awaitExpr == null ? "null" : printExpr(arms[i].awaitExpr);
					var gJson = arms[i].guard == null ? "null" : printExpr(arms[i].guard);
					rBuf = rBuf + '{"awaitExpr":' + aJson + ',"guard":' + gJson + ',"body":' + printExpr(arms[i].body) + "}";
					i++;
				}
				'{"kind":"race","arms":[' + rBuf + "]}";
			case EClosure(params, _, isFlow, _, _):
				'{"kind":"closure","params":' + params.length + ',"isFlow":' + (isFlow ? "true" : "false") + "}";
			case ERecordInit(path, fields, _):
				var pJson = path == null ? "null" : escapeJson(path.join("."));
				'{"kind":"record_init","path":' + pJson + ',"fields":' + fields.length + "}";
			case EArray(items, _):
				'{"kind":"array","count":' + items.length + "}";
			case ETuple(items, _):
				'{"kind":"tuple","count":' + items.length + "}";
			case EMap(entries, _):
				'{"kind":"map","count":' + entries.length + "}";
			case EReturn(value, _):
				'{"kind":"return","value":' + (value == null ? "null" : printExpr(value)) + "}";
			case EBreak(value, _):
				'{"kind":"break","value":' + (value == null ? "null" : printExpr(value)) + "}";
			case EContinue(_):
				'{"kind":"continue"}';
			case EAs(expr, ty, _):
				'{"kind":"as","expr":' + printExpr(expr) + ',"ty":' + printTypeExpr(ty) + "}";
			case EFlowBlock(name, mode, body, _):
				'{"kind":"flow","name":' + escapeJson(name) + ',"mode":' + (mode == null ? "null" : escapeJson(mode)) + ',"stmts":' + body.length + "}";
			case ESpawn(target, _):
				'{"kind":"spawn","target":' + printExpr(target) + "}";
			case ECancelFlow(name, _):
				'{"kind":"cancel","name":' + escapeJson(name) + "}";
			case EJoin(handle, _):
				'{"kind":"join","handle":' + printExpr(handle) + "}";
		};
	}

	public static function summarize(mod:ModuleDecl):String {
		var modName = mod.name == null ? "<anon>" : mod.name.join(".");
		return "module " + modName + " (imports=" + mod.imports.length + ", decls=" + mod.decls.length + ")";
	}
}
