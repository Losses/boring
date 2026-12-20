package beep;

/**
 * Source span (0-based byte/char offsets, 1-based line and column).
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
	payload:EnumVariantPayload,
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
	retType:Null<TypeExpr>,
	fromParam:Null<String>,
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
	fields:Array<FieldDecl>,
	methods:Array<FnDecl>,
	span:Span
}

typedef EnumDecl = {
	vis:Visibility,
	attrs:Array<Attr>,
	isOpen:Bool,
	name:String,
	typeParams:Array<GenericParam>,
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
	target:TypeExpr,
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
}

typedef GraphDecl = {
	vis:Visibility,
	attrs:Array<Attr>,
	name:String,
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

typedef AdapterDecl = {
	name:String,
	contractArgs:Array<Expr>,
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
	ERace(arms:Array<MatchArm>, span:Span);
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
		var buf = '"';
		var i = 0;
		while (i < s.length) {
			var c = s.charCodeAt(i);
			if (c == 34) {
				buf = buf + '\\"';
			} else if (c == 92) {
				buf = buf + "\\\\";
			} else if (c == 10) {
				buf = buf + "\\n";
			} else if (c == 13) {
				buf = buf + "\\r";
			} else if (c == 9) {
				buf = buf + "\\t";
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

	public static function summarize(mod:ModuleDecl):String {
		var modName = mod.name == null ? "<anon>" : mod.name.join(".");
		return "module " + modName + " (imports=" + mod.imports.length + ", decls=" + mod.decls.length + ")";
	}
}
