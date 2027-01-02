package brbr.policy;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrCatch;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrConst;
import bir.IrAst.IrEnumCtor;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrFunc;
import bir.IrAst.IrTypedefDecl;
import bir.IrAst.IrUnOp;
import bir.IrAst.IrVar;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;

/**
 * Key domain classification for sorted keyed tables.
 */
enum KeyDomain {
	IntKey;
	StringKey;
	StructKey(def:IrTypedefDecl, fields:Array<IrAnonField>);
	DataClassKey(cls:IrClassDecl, fields:Array<IrField>);
	EnumKey(en:IrEnumDecl);
}

/** Shared classification of haxe.Int64 implementation calls. */
enum Int64Op {
	Make(high:IrExpr, low:IrExpr);
	OfInt(value:IrExpr);
	GetHigh(value:IrExpr);
	GetLow(value:IrExpr);
	Complement(value:IrExpr);
	Add(l:IrExpr, r:IrExpr);
	Sub(l:IrExpr, r:IrExpr);
	Mul(l:IrExpr, r:IrExpr);
	MulInt(l:IrExpr, r:IrExpr);
	And(l:IrExpr, r:IrExpr);
	Or(l:IrExpr, r:IrExpr);
	Xor(l:IrExpr, r:IrExpr);
	Shl(l:IrExpr, r:IrExpr);
	Shr(l:IrExpr, r:IrExpr);
	Ushr(l:IrExpr, r:IrExpr);
	Eq(l:IrExpr, r:IrExpr);
	Neq(l:IrExpr, r:IrExpr);
	Lt(l:IrExpr, r:IrExpr);
	Gt(l:IrExpr, r:IrExpr);
	Lte(l:IrExpr, r:IrExpr);
	Gte(l:IrExpr, r:IrExpr);
}

/** Shared classification of a Std.string operand type. */
enum StdStringCategory {
	IsString;
	IsArray(element:IrType);
	IsSortedSet(element:IrType);
	IsSortedMap(key:IrType, value:IrType);
	IsHashMap(key:IrType, value:IrType);
	IsRecordLike;
	IsInstanceToString;
	IsNull;
	IsFloat;
	IsInt;
	IsBool;
	IsTypeParameter;
	IsReadOnlyArray(underlying:IrType);
	IsParameterlessEnum(en:IrEnumDecl);
	IsPayloadEnum(en:IrEnumDecl);
	IsUnsupported;
}

/** One step of a variant switch arm walkthrough. */
enum VariantArmStep {
	PayloadCapture(v:IrVar, subject:IrExpr, enumFullName:String, ctorName:String, index:Int);
	ForwardOrDecl(v:IrVar, init:IrExpr, source:IrVar);
	PlainDecl(v:IrVar, init:IrExpr);
	OtherStatement(s:IrExpr, returnValue:Null<IrExpr>, isLast:Bool);
	MissingInit(s:IrExpr);
}

/** Registry entry mapping a typedef name to its declaration for struct matching. */
typedef StructTypedefEntry = {
	fullName:String,
	decl:IrTypedefDecl
}

/** Matched indexed store in a loop body. */
typedef IndexedStoreMatch = {
	arr:IrVar,
	idx:IrVar,
	value:IrExpr
}

/** Matched array push call in a loop body. */
typedef PushMatch = {
	arr:IrVar,
	arg:IrExpr
}

/** Matched counted interval loop. */
typedef IntervalMatch = {
	index:IrVar,
	start:IrExpr,
	bound:IrExpr,
	body:Array<IrExpr>,
	counter:IrVar
}

/**
 * Pure stateless policy queries over `bir.IrTypes`, `bir.IrAst`, and `bir.IrSymtab`.
 *
 * Replaces `packages/compiler/PolicyQueries.hx` with zero `haxe.macro.*`,
 * zero `reflaxe.*`, zero `Reflect.`, zero `Dynamic`, and zero `haxe.ds.Map`.
 * `structUnifiesWith` delegates directly to `bir.IrQueries.structUnifiesWith`.
 */
class PolicyQueries {
	/** Hop count up the super chain to haxe.Exception; 0 when the chain does not reach it. */
	public static function exceptionDepth(cls:IrClassDecl, symtab:IrSymtab):Int {
		var depth = 0;
		var current = cls;
		while (current.superClass != null) {
			switch (current.superClass) {
				case TClass(parentName, _):
					if (parentName == "haxe.Exception") {
						return depth + 1;
					}
					var next = symtab.findClass(parentName);
					if (next == null) {
						return 0;
					}
					depth = depth + 1;
					current = next;
				case _:
					return 0;
			}
		}
		return 0;
	}

	/** Tail-name scheme shared by StringBuf trailing-unit checks. */
	public static function freshTailName(counter:Int):String {
		return counter == 1 ? "tail" : "tail" + Std.string(counter);
	}

	/** Enum constructors sorted by construct index in a fresh array. */
	public static function sortedEnumCtors(en:IrEnumDecl):Array<IrEnumCtor> {
		var sorted = en.ctors.copy();
		var a = 1;
		while (a < sorted.length) {
			var cur = sorted[a];
			var b = a - 1;
			while (b >= 0 && sorted[b].index > cur.index) {
				sorted[b + 1] = sorted[b];
				b = b - 1;
			}
			sorted[b + 1] = cur;
			a = a + 1;
		}
		return sorted;
	}

	/** True when every constructor of the enum carries no payload. */
	public static function isParameterlessEnum(en:IrEnumDecl):Bool {
		var i = 0;
		while (i < en.ctors.length) {
			if (en.ctors[i].args.length > 0) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	/** Anonymous structure fields sorted deterministically by name. */
	public static function sortedAnonFields(fields:Array<IrAnonField>):Array<IrAnonField> {
		var out = fields.copy();
		var a = 1;
		while (a < out.length) {
			var cur = out[a];
			var b = a - 1;
			while (b >= 0 && out[b].name > cur.name) {
				out[b + 1] = out[b];
				b = b - 1;
			}
			out[b + 1] = cur;
			a = a + 1;
		}
		return out;
	}

	/** True when a synthetic class name represents an abstract implementation. */
	public static function isSyntheticImpl(name:String):Bool {
		return StringTools.endsWith(name, "_Impl_");
	}

	/** Joins package segments and type name. */
	public static function pathOf(pack:Array<String>, name:String):String {
		return pack.length == 0 ? name : pack.join(".") + "." + name;
	}

	/** True when a type is a map or map-backing representation. */
	public static function isMapType(t:IrType, symtab:IrSymtab):Bool {
		return switch (IrQueries.follow(t, symtab)) {
			case TClass(fullName, params):
				(fullName == "std.HashMap" && params.length == 2)
				|| (fullName == "haxe.IMap" && params.length == 2)
				|| isMapImplementationName(fullName);
			case TAbstract(fullName, params, _):
				if ((fullName == "haxe.ds.Map" || fullName == "Map") && params.length == 2) {
					true;
				} else if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1) {
					isMapType(params[0], symtab);
				} else {
					false;
				}
			case TNull(inner):
				isMapType(inner, symtab);
			case _:
				false;
		};
	}

	public static function isMapImplementationName(fullName:String):Bool {
		return fullName == "haxe.ds.StringMap"
			|| fullName == "haxe.ds.IntMap"
			|| fullName == "haxe.ds.ObjectMap"
			|| fullName == "haxe.ds.HashMap";
	}

	public static function isFunctionType(t:Null<IrType>, symtab:IrSymtab):Bool {
		if (t == null) {
			return false;
		}
		return switch (IrQueries.follow(t, symtab)) {
			case TFn(_, _): true;
			case _: false;
		};
	}

	public static function isNullableType(t:Null<IrType>, symtab:IrSymtab):Bool {
		if (t == null) {
			return false;
		}
		return IrQueries.isNullable(t, symtab);
	}

	public static function isStringBuf(e:Null<IrExpr>, symtab:IrSymtab):Bool {
		if (e == null) {
			return false;
		}
		return switch (IrQueries.follow(e.ty, symtab)) {
			case TClass(fullName, _): fullName == "std.StringBuf" || fullName == "StringBuf";
			case _: false;
		};
	}

	public static function isStringSubject(e:IrExpr, symtab:IrSymtab):Bool {
		return switch (IrQueries.follow(stripCast(e).ty, symtab)) {
			case TString: true;
			case TClass(fullName, _): fullName == "String";
			case _: false;
		};
	}

	/** Classifies a Std.string operand type once for all backends. */
	public static function stdStringCategory(t:IrType, symtab:IrSymtab):StdStringCategory {
		return switch (IrQueries.follow(t, symtab)) {
			case TString: IsString;
			case TInt(_): IsInt;
			case TFloat(_): IsFloat;
			case TBool: IsBool;
			case TNull(_): IsNull;
			case TParam(_): IsTypeParameter;
			case TClass(fullName, params):
				if (fullName == "String") {
					IsString;
				} else if ((fullName == "Array" || fullName == "std.ReadOnlyArray") && params.length == 1) {
					IsArray(params[0]);
				} else if (fullName == "std.SortedSet" && params.length == 1) {
					IsSortedSet(params[0]);
				} else if (fullName == "std.SortedMap" && params.length == 2) {
					IsSortedMap(params[0], params[1]);
				} else if (fullName == "std.HashMap" && params.length == 2) {
					IsHashMap(params[0], params[1]);
				} else {
					var cls = symtab.findClass(fullName);
					if (cls != null && IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)) {
						IsRecordLike;
					} else if (cls != null && hasInstanceToString(cls, symtab)) {
						IsInstanceToString;
					} else {
						IsUnsupported;
					}
				}
			case TAbstract(fullName, params, underlying):
				if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1) {
					IsNull;
				} else if (fullName == "std.ReadOnlyArray") {
					IsReadOnlyArray(underlying);
				} else {
					IsUnsupported;
				}
			case TEnum(fullName, _):
				var en = symtab.findEnum(fullName);
				if (en == null) {
					IsUnsupported;
				} else if (isParameterlessEnum(en)) {
					IsParameterlessEnum(en);
				} else {
					IsPayloadEnum(en);
				}
			case _:
				IsUnsupported;
		};
	}

	/** Checks whether a class (or any superclass) declares `toString`. */
	public static function hasInstanceToString(cls:IrClassDecl, symtab:IrSymtab):Bool {
		var i = 0;
		while (i < cls.fields.length) {
			if (cls.fields[i].name == "toString") {
				return true;
			}
			i = i + 1;
		}
		if (cls.superClass == null) {
			return false;
		}
		return switch (cls.superClass) {
			case TClass(parentName, _):
				var parent = symtab.findClass(parentName);
				parent != null ? hasInstanceToString(parent, symtab) : false;
			case _:
				false;
		};
	}

	/** Classifies a sorted-table key type. */
	public static function classifyKey(t:Null<IrType>, symtab:IrSymtab, ctx:CompileContext):KeyDomain {
		if (t == null) {
			ctx.error("sorted keyed tables support Int, String, structure, and dataClass keys; parameterless enums are supported");
			return IntKey;
		}
		return switch (IrQueries.follow(t, symtab)) {
			case TInt(_):
				IntKey;
			case TString:
				StringKey;
			case TClass(fullName, _):
				if (fullName == "String") {
					StringKey;
				} else {
					var cls = symtab.findClass(fullName);
					if (cls != null && IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)) {
						var dataFields:Array<IrField> = [];
						var i = 0;
						while (i < cls.fields.length) {
							switch (cls.fields[i].kind) {
								case IFKVar(_, _): dataFields.push(cls.fields[i]);
								case IFKMethod(_):
							}
							i = i + 1;
						}
						DataClassKey(cls, dataFields);
					} else {
						ctx.error("sorted keyed tables do not support class key: " + fullName);
						IntKey;
					}
				}
			case TEnum(fullName, _):
				var en = symtab.findEnum(fullName);
				if (en != null && isParameterlessEnum(en)) {
					EnumKey(en);
				} else {
					ctx.error("sorted keyed tables support parameterless enums only: " + fullName);
					IntKey;
				}
			case TTypedef(_, fullName, _, target):
				var td = symtab.findTypedef(fullName);
				switch (IrQueries.follow(target, symtab)) {
					case TAnon(_, fields) if (td != null):
						StructKey(td, fields);
					case _:
						ctx.error("sorted keyed tables require anonymous struct typedef: " + fullName);
						IntKey;
				}
			case _:
				ctx.error("sorted keyed tables support Int, String, structure, and dataClass keys");
				IntKey;
		};
	}

	/**
	 * Deterministic structural signature for an anonymous field list.
	 */
	public static function structureSignature(fields:Array<IrAnonField>):String {
		var sorted = sortedAnonFields(fields);
		var parts:Array<String> = [];
		var i = 0;
		while (i < sorted.length) {
			var f = sorted[i];
			parts.push(f.name + ":" + IrTypeUtil.formatCanonical(f.ty));
			i = i + 1;
		}
		return parts.join(";");
	}

	/**
	 * Delegates directly to `bir.IrQueries.structUnifiesWith`.
	 */
	public static function structUnifiesWith(
		litFields:Array<IrAnonField>,
		targetFields:Array<IrAnonField>,
		symtab:IrSymtab
	):Bool {
		return IrQueries.structUnifiesWith(litFields, targetFields, symtab);
	}

	/**
	 * Matches an anonymous literal field list against registered struct typedefs
	 * using `bir.IrQueries.structUnifiesWith`. Returns null when zero or >1 match.
	 */
	public static function matchStructTypedefByUnification(
		litFields:Array<IrAnonField>,
		registry:Array<StructTypedefEntry>,
		symtab:IrSymtab
	):Null<StructTypedefEntry> {
		var best:Null<StructTypedefEntry> = null;
		var i = 0;
		while (i < registry.length) {
			var entry = registry[i];
			var targetFields = typedefAnonFields(entry.decl, symtab);
			if (targetFields != null && structUnifiesWith(litFields, targetFields, symtab)) {
				if (best != null) {
					return null;
				}
				best = entry;
			}
			i = i + 1;
		}
		return best;
	}

	static function typedefAnonFields(decl:IrTypedefDecl, symtab:IrSymtab):Null<Array<IrAnonField>> {
		return switch (IrQueries.follow(decl.target, symtab)) {
			case TAnon(_, fields): fields;
			case _: null;
		};
	}

	/** Strips outer EMeta and ECast wrappers. */
	public static function stripWrap(e:IrExpr):IrExpr {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case EMeta(_, inner):
					cur = inner;
				case ECast(inner, _, _):
					cur = inner;
				case _:
					return cur;
			}
		}
	}

	/** Strips outer ECast wrappers. */
	public static function stripCast(e:IrExpr):IrExpr {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case ECast(inner, _, _):
					cur = inner;
				case _:
					return cur;
			}
		}
	}

	/** Matches an indexed store `arr[idx] = value`. */
	public static function indexedStoreOf(s:IrExpr):Null<IndexedStoreMatch> {
		return switch (stripWrap(s).kind) {
			case EBinOp(BOAssign, target, value):
				switch (stripWrap(target).kind) {
					case EArray(arr, idx):
						switch ([stripWrap(arr).kind, stripWrap(idx).kind]) {
							case [ELocal(a), ELocal(ix)]:
								{arr: a, idx: ix, value: value};
							case _:
								null;
						}
					case _:
						null;
				}
			case _:
				null;
		};
	}

	/** Matches `arr.push(arg)`. */
	public static function pushOf(s:IrExpr):Null<PushMatch> {
		return switch (stripWrap(s).kind) {
			case ECall(fn, args) if (args.length == 1):
				switch (stripWrap(fn).kind) {
					case EField(subj, fieldName, false) if (fieldName == "push"):
						switch (stripWrap(subj).kind) {
							case ELocal(a):
								{arr: a, arg: args[0]};
							case _:
								null;
						}
					case _:
						null;
				}
			case _:
				null;
		};
	}

	/** Returns true if any expression inside `e` references local `v`. */
	public static function mentionsLocal(e:IrExpr, v:IrVar):Bool {
		return switch (e.kind) {
			case ELocal(l): l.id == v.id;
			case EConst(_), ETypeExpr(_), EBreak, EContinue: false;
			case EArray(t, idx): mentionsLocal(t, v) || mentionsLocal(idx, v);
			case EBinOp(_, l, r): mentionsLocal(l, v) || mentionsLocal(r, v);
			case EUnOp(_, _, op): mentionsLocal(op, v);
			case EField(t, _, _): mentionsLocal(t, v);
			case ECall(callee, args): mentionsLocal(callee, v) || anyMentionsLocal(args, v);
			case ENew(_, _, args): anyMentionsLocal(args, v);
			case EFunction(fn):
				var hit = false;
				var i = 0;
				while (i < fn.args.length && !hit) {
					if (fn.args[i].defaultExpr != null) {
						hit = mentionsLocal(fn.args[i].defaultExpr, v);
					}
					i = i + 1;
				}
				hit || (fn.body != null && mentionsLocal(fn.body, v));
			case EVar(_, init): init != null && mentionsLocal(init, v);
			case EBlock(stmts): anyMentionsLocal(stmts, v);
			case EIf(c, t, el): mentionsLocal(c, v) || mentionsLocal(t, v) || (el != null && mentionsLocal(el, v));
			case ERangeFor(_, s, en, b): mentionsLocal(s, v) || mentionsLocal(en, v) || mentionsLocal(b, v);
			case EWhile(c, b, _): mentionsLocal(c, v) || mentionsLocal(b, v);
			case ESwitch(subj, cases, def, _):
				if (mentionsLocal(subj, v)) {
					true;
				} else {
					var hit = false;
					var i = 0;
					while (i < cases.length && !hit) {
						hit = anyMentionsLocal(cases[i].values, v) || mentionsLocal(cases[i].body, v);
						i = i + 1;
					}
					hit || (def != null && mentionsLocal(def, v));
				}
			case ETry(body, catches):
				if (mentionsLocal(body, v)) {
					true;
				} else {
					var hit = false;
					var i = 0;
					while (i < catches.length && !hit) {
						hit = mentionsLocal(catches[i].body, v);
						i = i + 1;
					}
					hit;
				}
			case EReturn(val): val != null && mentionsLocal(val, v);
			case EThrow(val): mentionsLocal(val, v);
			case ECast(inner, _, _): mentionsLocal(inner, v);
			case EArrayDecl(elems): anyMentionsLocal(elems, v);
			case EObjectDecl(_, fields):
				var hit = false;
				var i = 0;
				while (i < fields.length && !hit) {
					hit = mentionsLocal(fields[i].expr, v);
					i = i + 1;
				}
				hit;
			case EMeta(_, inner): mentionsLocal(inner, v);
			case EEnumIndex(inner): mentionsLocal(inner, v);
			case EEnumParameter(inner, _, _, _): mentionsLocal(inner, v);
		};
	}

	static function anyMentionsLocal(items:Array<IrExpr>, v:IrVar):Bool {
		var i = 0;
		while (i < items.length) {
			if (mentionsLocal(items[i], v)) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	/** Returns the statements of a block, or a single-element array wrapping `e`. */
	public static function statementsOf(e:IrExpr):Array<IrExpr> {
		return switch (e.kind) {
			case EBlock(stmts): stmts;
			case _: [e];
		};
	}

	/** Classifies a haxe.Int64 implementation static call once. */
	public static function int64OpOf(fn:IrExpr, args:Array<IrExpr>):Null<Int64Op> {
		return switch (stripWrap(fn).kind) {
			case EField(target, fieldName, true):
				switch (stripWrap(target).kind) {
					case ETypeExpr(fullName) if (fullName == "haxe.Int64.Int64_Impl_" || fullName == "haxe.Int64"):
						switch (fieldName) {
							case "make" if (args.length == 2): Make(args[0], args[1]);
							case "ofInt" if (args.length == 1): OfInt(args[0]);
							case "getHigh" | "get_high" if (args.length == 1): GetHigh(args[0]);
							case "getLow" | "get_low" if (args.length == 1): GetLow(args[0]);
							case "complement" if (args.length == 1): Complement(args[0]);
							case "add" if (args.length == 2): Add(args[0], args[1]);
							case "sub" if (args.length == 2): Sub(args[0], args[1]);
							case "mul" if (args.length == 2): Mul(args[0], args[1]);
							case "mulInt" if (args.length == 2): MulInt(args[0], args[1]);
							case "and" if (args.length == 2): And(args[0], args[1]);
							case "or" if (args.length == 2): Or(args[0], args[1]);
							case "xor" if (args.length == 2): Xor(args[0], args[1]);
							case "shl" if (args.length == 2): Shl(args[0], args[1]);
							case "shr" if (args.length == 2): Shr(args[0], args[1]);
							case "ushr" if (args.length == 2): Ushr(args[0], args[1]);
							case "eq" if (args.length == 2): Eq(args[0], args[1]);
							case "neq" if (args.length == 2): Neq(args[0], args[1]);
							case "lt" if (args.length == 2): Lt(args[0], args[1]);
							case "gt" if (args.length == 2): Gt(args[0], args[1]);
							case "lte" if (args.length == 2): Lte(args[0], args[1]);
							case "gte" if (args.length == 2): Gte(args[0], args[1]);
							case _: null;
						}
					case _:
						null;
				}
			case _:
				null;
		};
	}

	/** Classifies the statements of a variant switch arm into shared steps. */
	public static function variantArmPlan(e:IrExpr):Array<VariantArmStep> {
		var steps:Array<VariantArmStep> = [];
		walkVariantArm(statementsOf(e), steps);
		return steps;
	}

	static function walkVariantArm(stmts:Array<IrExpr>, steps:Array<VariantArmStep>):Void {
		var i = 0;
		while (i < stmts.length) {
			var s = stmts[i];
			switch (s.kind) {
				case EVar(v, null):
					steps.push(MissingInit(s));
				case EVar(v, init):
					switch (stripWrap(init).kind) {
						case EEnumParameter(subject, enumFullName, ctorName, index):
							steps.push(PayloadCapture(v, subject, enumFullName, ctorName, index));
						case ELocal(source):
							steps.push(ForwardOrDecl(v, init, source));
						case _:
							steps.push(PlainDecl(v, init));
					}
				case EBlock(bs):
					walkVariantArm(bs, steps);
				case EMeta(_, inner):
					walkVariantArm([inner], steps);
				case EReturn(r):
					steps.push(OtherStatement(s, r, i == stmts.length - 1));
				case _:
					steps.push(OtherStatement(s, null, i == stmts.length - 1));
			}
			i = i + 1;
		}
	}

	/** Flattens left-nested additions into a flat operand array. */
	public static function flattenAdd(e:IrExpr, into:Array<IrExpr>):Void {
		switch (e.kind) {
			case EBinOp(BOAdd, a, b):
				flattenAdd(a, into);
				into.push(b);
			case _:
				into.push(e);
		}
	}

	/** True when an expression represents a StringBuf.toString() call. */
	public static function isStringBufToStringCall(e:Null<IrExpr>, symtab:IrSymtab):Bool {
		if (e == null) {
			return false;
		}
		return switch (stripWrap(e).kind) {
			case ECall(fn, _):
				switch (fn.kind) {
					case EField(subj, fieldName, false):
						fieldName == "toString" && isStringBuf(subj, symtab);
					case _:
						false;
				}
			case _:
				false;
		};
	}

	/** Tests whether an expression is a single-catch try region. */
	public static function isTryRegion(e:Null<IrExpr>):Bool {
		if (e == null) {
			return false;
		}
		return switch (stripWrap(e).kind) {
			case ETry(_, catches): catches.length == 1;
			case _: false;
		};
	}

	/** Extracts the body and catch clause from a single-catch try region. */
	public static function tryRegionParts(e:IrExpr):Null<{body:IrExpr, c:IrCatch}> {
		return switch (stripWrap(e).kind) {
			case ETry(body, catches) if (catches.length == 1):
				{body: body, c: catches[0]};
			case _:
				null;
		};
	}

	/** Returns the argument names carried by an enum constructor. */
	public static function payloadNames(ctor:IrEnumCtor):Array<String> {
		var out:Array<String> = [];
		var i = 0;
		while (i < ctor.args.length) {
			out.push(ctor.args[i].name);
			i = i + 1;
		}
		return out;
	}

	/** Looks up a static field on a class declaration by name. */
	public static function findStaticField(cls:IrClassDecl, name:String):Null<IrField> {
		var i = 0;
		while (i < cls.statics.length) {
			if (cls.statics[i].name == name) {
				return cls.statics[i];
			}
			i = i + 1;
		}
		return null;
	}

	/** True when an enum declaration has zero payload fields on every constructor. */
	public static function isValueEnum(en:IrEnumDecl):Bool {
		return isParameterlessEnum(en);
	}

	/** True when a class declaration has zero fields and only inline/empty methods. */
	public static function isInlineOnly(cls:IrClassDecl):Bool {
		if (cls.fields.length == 0 && cls.statics.length == 0) {
			return true;
		}
		var i = 0;
		while (i < cls.fields.length) {
			var f = cls.fields[i];
			switch (f.kind) {
				case IFKVar(_, _):
					return false;
				case IFKMethod(_):
					if (!f.isInline) {
						return false;
					}
			}
			i = i + 1;
		}
		return true;
	}

	/** Checks whether a span's resolved file path falls under any source root. */
	public static function inSourceScope(filePath:String, sourceRoots:Array<String>):Bool {
		var i = 0;
		while (i < sourceRoots.length) {
			var root = sourceRoots[i];
			var prefix = StringTools.endsWith(root, "/") ? root : root + "/";
			if (StringTools.startsWith(filePath, prefix)
				|| StringTools.startsWith(filePath, "./" + prefix)
				|| filePath.indexOf("/" + prefix) >= 0) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}
}
