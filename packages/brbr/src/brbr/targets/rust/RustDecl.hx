package brbr.targets.rust;

import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrConst;
import bir.IrAst.IrEnumCtor;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrFunc;
import bir.IrAst.IrMetaEntry;
import bir.IrAst.IrTypedefDecl;
import bir.IrAst.IrVar;
import bir.IrModule.IrDataTable;
import bir.IrModule.IrModule;
import bir.IrAst.IrSpan;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.passes.DefaultArgPass;
import brbr.pipeline.CompileContext;
import brbr.policy.ComparatorPlan;
import brbr.policy.ComparatorPlan.ComparatorFieldKind;
import brbr.policy.PolicyQueries;
import brbr.targets.rust.RustOwnershipSummary.OwnershipSummaryHooks;
import brbr.targets.rust.RustSymbols.SymbolRef;
import brbr.targets.rust.StaticRealizationMode;

/**
 * Callback interface supplied by Wave 3D's RustExpr so RustDecl compiles
 * standalone in Wave 3C with zero dependencies on an unmigrated RustExpr.
 */
typedef RustExprHooks = {
	rawExpression:IrExpr->String,
	rawArrayLiteral:IrExpr->String,
	topLevelStatements:IrExpr->String,
	functionBody:(IrClassDecl, IrField, IrFunc)->Array<String>,
	valueTypeConstructorBody:(IrClassDecl, IrField, IrFunc)->Array<String>,
	valueTypeFunctionBody:(IrClassDecl, IrField, IrFunc, String)->Array<String>,
	reserveName:String->Void,
	setArgType:(String, String)->Void,
	setFallible:(Bool, Null<String>, Null<String>, Null<String>)->Void,
	setReturnTypeName:String->Void,
	setReturnType:Null<IrType>->Void,
	setBorrowedByteFields:Array<String>->Void,
	clearLocalState:Void->Void
}

typedef BoolFlagEntry = {
	key:String,
	value:Bool
}

typedef MessageCaseEntry = {
	key:String,
	format:String,
	args:Array<String>
}

typedef ErrorOwnerInfo = {
	name:String,
	module:String,
	hasOverflow:Bool
}

/**
 * Declaration lowering for Rust: structs, traits, impl blocks, enums,
 * typedefs, handles (`Rc<RefCell<...>>` / `Arc<Mutex<...>>`), `@:dataClass`
 * comparators, value types, exceptions, extensions, `SortedMapTable` /
 * `SortedSetTable`, and static realizations via `RustStaticRealization`.
 *
 * Pure Boring migration of `rustcompiler/RustDecl.hx`:
 * - Pure Boring BIR over typed Array registries.
 * - Safe idiomatic Rust only (no panicking unwraps).
 * - Instance-based state (zero mutable static globals).
 * - Decoupled from `RustExpr` via `RustExprHooks`.
 * - Provides `OwnershipSummaryHooks` for `RustOwnershipSummary`.
 */
class RustDecl {
	public final imports:RustImports;
	public final types:RustType;
	public final state:RustEmissionState;
	public final view:IrView;
	public final ctx:CompileContext;
	public final selfModule:String;
	public var ownership:Null<RustOwnershipSummary>;

	var exprHooks:Null<RustExprHooks>;

	// Instance-based registries replacing legacy static mutable Maps.
	final mutatingTraitMethods:Array<BoolFlagEntry>;
	final borrowedByteFieldNames:Array<{module:String, names:Array<String>}>;
	final cloneClassCache:Array<BoolFlagEntry>;
	final cloneClassVisiting:Array<BoolFlagEntry>;
	final handleIdentityByNameCache:Array<BoolFlagEntry>;
	var cloneHitDepthCap:Bool;
	var cloneHitCycle:Bool;

	public function new(
		selfModule:String,
		view:IrView,
		ctx:CompileContext,
		state:RustEmissionState,
		?symbols:RustSymbols,
		?exprHooks:RustExprHooks
	) {
		this.selfModule = selfModule;
		this.view = view;
		this.ctx = ctx;
		this.state = state;
		this.imports = new RustImports(selfModule, ctx, symbols);
		this.types = new RustType(this.imports, view, ctx);
		this.exprHooks = exprHooks;
		this.mutatingTraitMethods = [];
		this.borrowedByteFieldNames = [];
		this.cloneClassCache = [];
		this.cloneClassVisiting = [];
		this.handleIdentityByNameCache = [];
		this.cloneHitDepthCap = false;
		this.cloneHitCycle = false;
		this.ownership = new RustOwnershipSummary(view.symtab, ownershipSummaryHooks());
	}

	public function setExprHooks(hooks:RustExprHooks):Void {
		this.exprHooks = hooks;
	}

	public function resetCaches():Void {
		while (cloneClassCache.length > 0) {
			cloneClassCache.pop();
		}
		while (cloneClassVisiting.length > 0) {
			cloneClassVisiting.pop();
		}
		while (handleIdentityByNameCache.length > 0) {
			handleIdentityByNameCache.pop();
		}
		cloneHitDepthCap = false;
		cloneHitCycle = false;
		if (ownership != null) {
			ownership.reset();
		}
	}

	// ------------------------------------------------------------------
	// OwnershipSummaryHooks provider
	// ------------------------------------------------------------------

	public function ownershipSummaryHooks():OwnershipSummaryHooks {
		final self = this;
		return {
			isMutableRefParamType: function(ty:IrType):Bool {
				return self.isMutableRefParamType(ty);
			},
			isStructRefCandidateType: function(ty:IrType):Bool {
				return self.isStructRefCandidateType(ty);
			},
			isNullArrayParamType: function(ty:IrType):Bool {
				return self.isNullArrayParamType(ty);
			},
			usesHandleIdentity: function(cls:IrClassDecl):Bool {
				return self.usesHandleIdentity(cls);
			},
			isVirtualOrInterfaceMethod: function(cls:IrClassDecl, cf:IrField, isStatic:Bool):Bool {
				return self.isVirtualOrInterfaceMethod(cls, cf, isStatic);
			},
			isMutatingTraitMethod: function(key:String):Bool {
				return self.isMutatingTraitMethod(key);
			}
		};
	}

	public function registerMutatingTraitMethod(key:String, isMutating:Bool):Void {
		setBoolFlag(mutatingTraitMethods, key, isMutating);
	}

	public function isMutatingTraitMethod(key:String):Bool {
		if (getBoolFlag(mutatingTraitMethods, key) == true) {
			return true;
		}
		var shape = findInterfaceMethodShape(key);
		return shape != null && shape.isMutating;
	}

	public function isBorrowedByteField(module:String, fieldName:String):Bool {
		var i = 0;
		while (i < borrowedByteFieldNames.length) {
			if (borrowedByteFieldNames[i].module == module) {
				var names = borrowedByteFieldNames[i].names;
				var j = 0;
				while (j < names.length) {
					if (names[j] == fieldName) {
						return true;
					}
					j = j + 1;
				}
				return false;
			}
			i = i + 1;
		}
		return false;
	}

	function setBorrowedByteFieldsForModule(module:String, names:Array<String>):Void {
		var i = 0;
		while (i < borrowedByteFieldNames.length) {
			if (borrowedByteFieldNames[i].module == module) {
				borrowedByteFieldNames[i].names = names;
				return;
			}
			i = i + 1;
		}
		borrowedByteFieldNames.push({module: module, names: names});
	}

	// ------------------------------------------------------------------
	// Imports & expression delegation
	// ------------------------------------------------------------------

	public function renderImports():String {
		return imports.render();
	}

	public function renderImportsFiltered(body:String):String {
		return imports.renderFiltered(body);
	}

	public function topLevelStatements(e:IrExpr):String {
		if (exprHooks == null) {
			return "";
		}
		return exprHooks.topLevelStatements(e);
	}

	public function rawExpression(e:IrExpr):String {
		if (exprHooks == null) {
			return "";
		}
		return exprHooks.rawExpression(e);
	}

	function rawArrayLiteral(e:IrExpr):String {
		if (exprHooks == null) {
			return "[]";
		}
		return exprHooks.rawArrayLiteral(e);
	}

	function requireFunctionBody(cls:IrClassDecl, f:IrField, fn:IrFunc):Array<String> {
		if (exprHooks == null) {
			return [];
		}
		return exprHooks.functionBody(cls, f, fn);
	}

	function requireValueTypeConstructorBody(cls:IrClassDecl, f:IrField, fn:IrFunc):Array<String> {
		if (exprHooks == null) {
			return [];
		}
		return exprHooks.valueTypeConstructorBody(cls, f, fn);
	}

	function requireValueTypeFunctionBody(cls:IrClassDecl, f:IrField, fn:IrFunc, receiverName:String):Array<String> {
		if (exprHooks == null) {
			return [];
		}
		return exprHooks.valueTypeFunctionBody(cls, f, fn, receiverName);
	}

	// ------------------------------------------------------------------
	// Metadata & helper predicates
	// ------------------------------------------------------------------

	static function hasMetaFlag(flags:Int, bit:Int):Bool {
		return (flags & bit) != 0;
	}

	static function hasMeta(meta:Array<IrMetaEntry>, name:String):Bool {
		return IrView.hasMeta(meta, name);
	}

	static function isInterfaceClass(cls:IrClassDecl):Bool {
		return hasMetaFlag(cls.metaFlags, DeclMetaFlags.INTERFACE);
	}

	public static function isSharedInterface(cls:IrClassDecl):Bool {
		return isInterfaceClass(cls) && (hasMetaFlag(cls.metaFlags, DeclMetaFlags.SHARED_HANDLE) || hasMeta(cls.meta, ":sharedHandle"));
	}

	static function isDataClass(cls:IrClassDecl):Bool {
		return hasMetaFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS) || hasMeta(cls.meta, ":dataClass");
	}

	static function isTopLevelExtracted(f:IrField):Bool {
		return hasMeta(f.meta, ":topLevel") || hasMeta(f.meta, ":free");
	}

	static function isStaticFuncMarker(f:IrField):Bool {
		return hasMeta(f.meta, ":staticFunction") || hasMeta(f.meta, ":topLevel");
	}

	static function isDataTableField(f:IrField):Bool {
		return f.isStatic && hasMeta(f.meta, ":dataTable");
	}

	static function isGetterOnlyProperty(f:IrField):Bool {
		return hasMeta(f.meta, ":getterOnly");
	}

	static function isTestMethod(f:IrField):Bool {
		return hasMeta(f.meta, ":test");
	}

	static function isTestExcludedForRust(f:IrField):Bool {
		var entry = IrView.findMeta(f.meta, ":test");
		if (entry == null) {
			return false;
		}
		var i = 0;
		while (i < entry.params.length) {
			if (entry.params[i].indexOf("rust") >= 0 && entry.params[i].indexOf("except") >= 0) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function testDescription(f:IrField):Null<String> {
		var entry = IrView.findMeta(f.meta, ":test");
		if (entry == null || entry.params.length == 0) {
			return null;
		}
		var raw = entry.params[0];
		if (raw.length >= 2 && raw.charAt(0) == '"' && raw.charAt(raw.length - 1) == '"') {
			return raw.substr(1, raw.length - 2);
		}
		return raw;
	}

	static function fieldVis(f:IrField):String {
		if (f.isPublic || hasMeta(f.meta, ":allow")) {
			return "pub ";
		}
		return "pub(crate) ";
	}

	static function isConstVar(f:IrField):Bool {
		return switch (f.kind) {
			case IFKVar(_, isConst): isConst;
			case IFKMethod(_): false;
		};
	}

	static function funcOfField(f:IrField):Null<IrFunc> {
		return switch (f.kind) {
			case IFKMethod(fn): fn;
			case IFKVar(_, _): null;
		};
	}

	static function classModuleOf(cls:IrClassDecl):String {
		return cls.pack.length > 0 ? cls.pack.join(".") + "." + cls.name : cls.name;
	}

	function moduleOfFullName(fullName:String):String {
		return types.moduleOf(fullName);
	}

	static function shortNameOf(fullName:String):String {
		return RustType.shortNameOf(fullName);
	}

	static function getBoolFlag(table:Array<BoolFlagEntry>, key:String):Null<Bool> {
		var i = 0;
		while (i < table.length) {
			if (table[i].key == key) {
				return table[i].value;
			}
			i = i + 1;
		}
		return null;
	}

	static function setBoolFlag(table:Array<BoolFlagEntry>, key:String, value:Bool):Void {
		var i = 0;
		while (i < table.length) {
			if (table[i].key == key) {
				table[i].value = value;
				return;
			}
			i = i + 1;
		}
		table.push({key: key, value: value});
	}

	static function hasString(arr:Array<String>, item:String):Bool {
		var i = 0;
		while (i < arr.length) {
			if (arr[i] == item) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function hasInt(arr:Array<Int>, item:Int):Bool {
		var i = 0;
		while (i < arr.length) {
			if (arr[i] == item) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function stripParensAndMeta(e:IrExpr):IrExpr {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case ECast(inner, _, _):
					cur = inner;
				case EMeta(_, inner):
					cur = inner;
				default:
					return cur;
			}
		}
	}

	static function isNullInit(e:Null<IrExpr>):Bool {
		if (e == null) {
			return true;
		}
		return switch (stripParensAndMeta(e).kind) {
			case EConst(ICNull): true;
			default: false;
		};
	}

	static function isArrayDeclExpr(e:Null<IrExpr>):Bool {
		if (e == null) {
			return false;
		}
		return switch (stripParensAndMeta(e).kind) {
			case EArrayDecl(_): true;
			default: false;
		};
	}

	static function isNonEmptyArrayLiteral(e:Null<IrExpr>):Bool {
		if (e == null) {
			return false;
		}
		return switch (stripParensAndMeta(e).kind) {
			case EArrayDecl(elems): elems.length > 0;
			default: false;
		};
	}

	static function isIntLiteralArray(e:Null<IrExpr>):Bool {
		if (e == null) {
			return false;
		}
		return switch (stripParensAndMeta(e).kind) {
			case EArrayDecl(elems):
				if (elems.length == 0) {
					return false;
				}
				var i = 0;
				while (i < elems.length) {
					var ok = switch (stripParensAndMeta(elems[i]).kind) {
						case EConst(ICInt(_)): true;
						default: false;
					};
					if (!ok) {
						return false;
					}
					i = i + 1;
				}
				true;
			default:
				false;
		};
	}

	static function stringLiteralArray(e:Null<IrExpr>):Null<Array<String>> {
		if (e == null) {
			return null;
		}
		return switch (stripParensAndMeta(e).kind) {
			case EArrayDecl(elems):
				var out:Array<String> = [];
				var i = 0;
				while (i < elems.length) {
					switch (stripParensAndMeta(elems[i]).kind) {
						case EConst(ICString(s)):
							out.push(s);
						default:
							return null;
					}
					i = i + 1;
				}
				out;
			default:
				null;
		};
	}

	static function isConstructionExpr(e:Null<IrExpr>):Bool {
		if (e == null) {
			return false;
		}
		return switch (stripParensAndMeta(e).kind) {
			case ENew(_, _, _): true;
			default: false;
		};
	}

	static function isSelfConstruction(cls:IrClassDecl, e:Null<IrExpr>):Bool {
		if (e == null) {
			return false;
		}
		return switch (stripParensAndMeta(e).kind) {
			case ENew(fullName, _, _): fullName == cls.fullName;
			default: false;
		};
	}

	static function hasSelfConstructionStatic(cls:IrClassDecl):Bool {
		var i = 0;
		while (i < cls.statics.length) {
			if (isSelfConstruction(cls, cls.statics[i].init)) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	function isContainerSourceType(t:IrType):Bool {
		return switch (view.follow(t)) {
			case TClass(fullName, _):
				fullName == "Array" || fullName == "haxe.ds.Map" || fullName == "Map" || fullName == "std.SortedMap" || fullName == "std.SortedSet";
			case TAbstract(fullName, _, underlying):
				fullName == "Array" || fullName == "haxe.ds.Map" || fullName == "Map" || isContainerSourceType(underlying);
			case TNull(inner):
				isContainerSourceType(inner);
			default:
				false;
		};
	}

	static function arrayElementTypeOf(t:IrType):Null<IrType> {
		return switch (t) {
			case TClass(fullName, params) if ((fullName == "Array" || fullName == "ReadOnlyArray") && params.length == 1):
				params[0];
			case TAbstract(fullName, params, _) if ((fullName == "Array" || fullName == "haxe.ds.ReadOnlyArray" || fullName == "ReadOnlyArray") && params.length == 1):
				params[0];
			case TNull(inner):
				arrayElementTypeOf(inner);
			default:
				null;
		};
	}

	// ------------------------------------------------------------------
	// Literal & hash formatting helpers
	// ------------------------------------------------------------------

	static function nullableFloatHash(access:String):String {
		return "{ let __h = match " + access + ".as_ref() { Some(v) => Some("
			+ RustType.canonicalFloatHashBits("v", true)
			+ "), None => None }; core::hash::Hash::hash(&__h, state) }";
	}

	static function u16ConstLiteral(s:String):String {
		var out:Array<Int> = [];
		var i = 0;
		while (i < s.length) {
			var code = s.charCodeAt(i);
			if (code == null) {
				i = i + 1;
				continue;
			}
			if (code >= 0x10000) {
				var c = code - 0x10000;
				out.push(0xD800 + (c >> 10));
				out.push(0xDC00 + (c & 0x3FF));
			} else {
				out.push(code);
			}
			i = i + 1;
		}
		var parts:Array<String> = [];
		var j = 0;
		while (j < out.length) {
			parts.push(Std.string(out[j]) + "u16");
			j = j + 1;
		}
		return "UStr::from_slice(&[" + parts.join(", ") + "])";
	}

	static function escapeRustString(s:String):String {
		var out = new StringBuf();
		var i = 0;
		while (i < s.length) {
			var c = s.charAt(i);
			if (c == "\\") {
				out.add("\\\\");
			} else if (c == '"') {
				out.add('\\"');
			} else if (c == "\n") {
				out.add("\\n");
			} else if (c == "\r") {
				out.add("\\r");
			} else if (c == "\t") {
				out.add("\\t");
			} else {
				out.add(c);
			}
			i = i + 1;
		}
		return out.toString();
	}

	public static function signedI32Literal(v:Int):String {
		var intStr = Std.string(v);
		if (intStr.length == 10 && intStr.charAt(0) != "-" && intStr > "2147483647") {
			var wrapped = Std.parseFloat(intStr) - 4294967296.0;
			return Std.string(Std.int(wrapped));
		}
		if (intStr.length == 11 && intStr.charAt(0) == "-" && intStr > "-2147483648") {
			var wrapped = Std.parseFloat(intStr) + 4294967296.0;
			return Std.string(Std.int(wrapped));
		}
		return intStr;
	}

	function constValFloatInit(init:IrExpr, fieldType:IrType):String {
		var stripped = stripParensAndMeta(init);
		var isFloatField = RustType.isDirectFloatType(fieldType);
		return switch (stripped.kind) {
			case EConst(ICInt(v)):
				if (isFloatField) {
					Std.string(v) + ".0";
				} else {
					var targetRustTy = types.of(fieldType);
					if (targetRustTy == "u32" || targetRustTy == "u64" || targetRustTy == "usize" || targetRustTy == "i64" || targetRustTy == "isize") {
						Std.string(v);
					} else {
						signedI32Literal(v);
					}
				}
			case EConst(ICFloat(s)):
				normalizeFloatLiteral(s);
			case EConst(ICBool(b)):
				b ? "true" : "false";
			case EConst(ICString(s)):
				'"' + escapeRustString(s) + '"';
			case EConst(ICNull):
				"None";
			default:
				rawExpression(init);
		};
	}

	static function normalizeFloatLiteral(s:String):String {
		var out = s;
		if (StringTools.startsWith(out, ".")) {
			out = "0" + out;
		} else if (StringTools.startsWith(out, "-.")) {
			out = "-0" + out.substr(1);
		} else if (StringTools.startsWith(out, "+.")) {
			out = "+0" + out.substr(1);
		}
		if (out.indexOf(".") < 0 && out.indexOf("e") < 0 && out.indexOf("E") < 0) {
			out += ".0";
		}
		return out;
	}

	static function cmpToI32(cmpExpr:String):String {
		return "match " + cmpExpr + " { std::cmp::Ordering::Less => -1, std::cmp::Ordering::Equal => 0, std::cmp::Ordering::Greater => 1 }";
	}

	static function signedI32(expr:String):String {
		return "(" + expr + " as i32)";
	}

	public function enumOperand(t:IrType, value:String, depth:Int = 0, deref:Bool = false):String {
		if (depth > 8) {
			return value;
		}
		var followed = view.follow(t);
		return switch (followed) {
			case TNull(inner):
				var innerOp = enumOperand(inner, "v", depth + 1, false);
				"match " + (deref ? value + ".as_ref()" : "&" + value)
					+ " { Some(v) => format!(\"Some({})\", " + innerOp + "), None => \"None\".to_string() }";
			case TString:
				value + ".to_utf8_lossy()";
			case TBool | TInt(_) | TFloat(_):
				deref ? "*" + value : value;
			case TEnum(_, _):
				value + ".to_string()";
			case TClass(fullName, params) if (fullName == "Array" && params.length == 1):
				var elemOp = enumOperand(params[0], "item", depth + 1, false);
				"format!(\"[{}]\", " + value + ".iter().map(|item| format!(\"{}\", " + elemOp + ")).collect::<Vec<_>>().join(\", \"))";
			case TTypedef(_, _, _, target):
				enumOperand(target, value, depth + 1, deref);
			case TAbstract(_, _, underlying):
				enumOperand(underlying, value, depth + 1, deref);
			case TParam(_):
				value;
			default:
				"format!(\"{:?}\", " + value + ")";
		};
	}

	// ------------------------------------------------------------------
	// Class & trait declaration lowering
	// ------------------------------------------------------------------

	public function classDecl(cls:IrClassDecl):Null<String> {
		var emittedName = RustImports.emittedTypeName(cls.name);
		var module = classModuleOf(cls);
		if (isInterfaceClass(cls)) {
			return interfaceDecl(cls, emittedName, module);
		}
		if (isExceptionSubclass(cls)) {
			var payload = payloadEnumOf(cls);
			if (payload == null) {
				if (isMessageOnlyException(cls)) {
					return messageOnlyExceptionDecl(cls);
				}
				ctx.error(
					"exception subclass without a payload enum constructor has no Rust lowering: " + cls.fullName,
					cls.span
				);
				return null;
			}
			return exceptionErrorDecl(cls, payload);
		}

		// Check @:test class.
		var hasTests = false;
		var ti = 0;
		while (ti < cls.statics.length) {
			if (isTestMethod(cls.statics[ti])) {
				hasTests = true;
				break;
			}
			ti = ti + 1;
		}
		if (!hasTests) {
			ti = 0;
			while (ti < cls.fields.length) {
				if (isTestMethod(cls.fields[ti])) {
					hasTests = true;
					break;
				}
				ti = ti + 1;
			}
		}
		if (hasTests) {
			var testLines:Array<String> = [];
			var sep = false;
			var allTests:Array<IrField> = [];
			var i = 0;
			while (i < cls.statics.length) {
				if (isTestMethod(cls.statics[i])) {
					allTests.push(cls.statics[i]);
				}
				i = i + 1;
			}
			i = 0;
			while (i < cls.fields.length) {
				if (isTestMethod(cls.fields[i])) {
					allTests.push(cls.fields[i]);
				}
				i = i + 1;
			}
			allTests.sort(function(a:IrField, b:IrField):Int {
				if (a.declOrder < b.declOrder) return -1;
				if (a.declOrder > b.declOrder) return 1;
				return 0;
			});
			i = 0;
			while (i < allTests.length) {
				if (sep) {
					testLines.push("");
				}
				sep = true;
				var emitted = testFuncDecl(cls, allTests[i]);
				var j = 0;
				while (j < emitted.length) {
					testLines.push(emitted[j]);
					j = j + 1;
				}
				i = i + 1;
			}
			return testLines.join("\n");
		}

		// Partition statics & instance fields.
		var extractedFuncs:Array<IrField> = [];
		var ordinaryStaticFuncs:Array<IrField> = [];
		var extractedVars:Array<IrField> = [];
		var remainingStaticVars:Array<IrField> = [];
		var i = 0;
		while (i < cls.statics.length) {
			var sf = cls.statics[i];
			if (funcOfField(sf) != null) {
				if (isStaticFuncMarker(sf)) {
					extractedFuncs.push(sf);
				} else {
					ordinaryStaticFuncs.push(sf);
				}
			} else {
				if (isTopLevelExtracted(sf)) {
					extractedVars.push(sf);
				} else {
					remainingStaticVars.push(sf);
				}
			}
			i = i + 1;
		}

		var instanceVars:Array<IrField> = inheritedInstanceVars(cls);
		var instanceFuncs:Array<IrField> = [];
		i = 0;
		while (i < cls.fields.length) {
			var inf = cls.fields[i];
			if (funcOfField(inf) != null) {
				instanceFuncs.push(inf);
			} else {
				instanceVars.push(inf);
			}
			i = i + 1;
		}
		if (cls.ctor != null) {
			instanceFuncs.unshift(cls.ctor);
		}

		var extractedParts:Array<String> = [];
		i = 0;
		while (i < extractedFuncs.length) {
			extractedParts.push(extractedFuncDecl(cls, extractedFuncs[i]).join("\n"));
			i = i + 1;
		}
		i = 0;
		while (i < extractedVars.length) {
			var topDecl = topLevelConstDecl(cls, extractedVars[i]);
			if (topDecl.length > 0) {
				extractedParts.push(topDecl);
			}
			i = i + 1;
		}
		if (remainingStaticVars.length == 0 && ordinaryStaticFuncs.length == 0 && instanceVars.length == 0 && instanceFuncs.length == 0) {
			return extractedParts.join("\n\n");
		}

		// Data tables + module statics + static function values.
		var tableLines:Array<String> = [];
		i = 0;
		while (i < cls.statics.length) {
			var sv = cls.statics[i];
			if (isDataTableField(sv)) {
				var table = view.getModuleDataTable(selfModule, cls.fullName + "." + sv.name);
				if (table == null) {
					table = view.getModuleDataTable(selfModule, sv.name);
				}
				if (table == null) {
					table = view.getDataTable(cls.fullName + "." + sv.name);
				}
				if (table == null) {
					table = view.getDataTable(sv.name);
				}
				if (table != null) {
					tableLines.push(renderRustDataTable(cls, sv, table.intValues));
				}
			}
			i = i + 1;
		}
		var moduleStaticLines:Array<String> = [];
		i = 0;
		while (i < cls.statics.length) {
			var linesOut = moduleStaticVarDecl(cls, cls.statics[i]);
			var j = 0;
			while (j < linesOut.length) {
				moduleStaticLines.push(linesOut[j]);
				j = j + 1;
			}
			i = i + 1;
		}
		var staticFunctionLines:Array<String> = [];
		i = 0;
		while (i < cls.statics.length) {
			var fnLines = staticFunctionDecl(cls, cls.statics[i]);
			var j = 0;
			while (j < fnLines.length) {
				staticFunctionLines.push(fnLines[j]);
				j = j + 1;
			}
			i = i + 1;
		}
		var prefixLines = tableLines.concat(moduleStaticLines).concat(staticFunctionLines);

		var isStaticClass = instanceVars.length == 0 && instanceFuncs.length == 0;
		var lines:Array<String> = [];
		if (isStaticClass) {
			lines.push("#[derive(Clone, Copy)]");
			lines.push("pub struct " + emittedName + ";\n");
			lines.push("impl " + emittedName + " {");
			var sep = false;
			i = 0;
			while (i < cls.statics.length) {
				var svLines = staticVarDecl(cls, cls.statics[i]);
				if (svLines.length > 0) {
					if (sep) {
						lines.push("");
					}
					sep = true;
					var j = 0;
					while (j < svLines.length) {
						lines.push(svLines[j]);
						j = j + 1;
					}
				}
				i = i + 1;
			}
			i = 0;
			while (i < ordinaryStaticFuncs.length) {
				if (sep) {
					lines.push("");
				}
				sep = true;
				var sfLines = staticFuncDecl(cls, ordinaryStaticFuncs[i], 0, false);
				var j = 0;
				while (j < sfLines.length) {
					lines.push(sfLines[j]);
					j = j + 1;
				}
				i = i + 1;
			}
			lines.push("}");
			var prefix = prefixLines.length > 0 ? prefixLines.join("\n") + "\n\n" : "";
			var classPart = prefix + lines.join("\n");
			return extractedParts.length > 0 ? extractedParts.join("\n\n") + "\n\n" + classPart : classPart;
		}

		// Instance class.
		var borrowedBytes = borrowedByteFields(instanceFuncs);
		var hasLifetime = classHasLifetime(instanceVars, borrowedBytes);
		if (hasLifetime) {
			setBorrowedByteFieldsForModule(module, borrowedBytes);
		}
		var classParams:Array<String> = [];
		i = 0;
		while (i < cls.typeParams.length) {
			classParams.push(cls.typeParams[i].name);
			i = i + 1;
		}
		var genericList = hasLifetime ? ["'a"].concat(classParams) : classParams;
		var genericStr = genericList.length > 0 ? "<" + genericList.join(", ") + ">" : "";
		var implBoundList:Array<String> = hasLifetime ? ["'a"] : [];
		var debugBoundList:Array<String> = hasLifetime ? ["'a"] : [];
		i = 0;
		while (i < classParams.length) {
			implBoundList.push(classParams[i] + ": Clone");
			debugBoundList.push(classParams[i] + ": Clone + std::fmt::Debug");
			i = i + 1;
		}
		var implGenerics = implBoundList.length > 0 ? "<" + implBoundList.join(", ") + ">" : "";

		var isSortedTableResident = RustType.isContentEqSortedTable(cls.fullName);
		var hasSelfCtor = hasSelfConstructionStatic(cls);
		var isRegistry = module.indexOf("registry.") == 0;
		var isHashManual = !isRegistry && !isSortedTableResident && !types.isHashTypeFields(instanceVars) && types.isHashTypeFieldsWithFloat(instanceVars) && types.isPartialEqTypeFields(instanceVars);
		var dataCls = isDataClass(cls);

		if (isRegistry) {
			lines.push("#[derive(Debug, Clone, PartialEq)]");
		} else if ((hasSelfCtor || dataCls || classParams.length > 0 || isSortedTableResident)
			&& (isAllClone(instanceVars, cls) || isSortedTableResident)) {
			var deriveTraits:Array<String> = [];
			if (dataCls && isAllDebug(instanceVars, cls)) {
				deriveTraits.push("Debug");
			}
			deriveTraits.push("Clone");
			if (isAllDefault(instanceVars, cls)) {
				deriveTraits.push("Default");
			}
			if (types.isPartialEqTypeFields(instanceVars)) {
				deriveTraits.push("PartialEq");
			}
			if (types.isEqTypeFields(instanceVars)) {
				deriveTraits.push("Eq");
			}
			if (types.isHashTypeFields(instanceVars)) {
				deriveTraits.push("Hash");
			}
			if (types.isEqTypeFields(instanceVars)) {
				var allOrd = true;
				for (fv in instanceVars) {
					if (!isOrdFieldType(fv.ty)) {
						allOrd = false;
					}
				}
				if (allOrd) {
					deriveTraits.push("PartialOrd");
					deriveTraits.push("Ord");
				}
			}
			lines.push("#[derive(" + deriveTraits.join(", ") + ")]");
		} else if (!hasSelfCtor && !dataCls && classParams.length == 0 && isAllClone(instanceVars, cls)) {
			var dList:Array<String> = [];
			if (isAllDebug(instanceVars, cls)) {
				dList.push("Debug");
			}
			dList.push("Clone");
			if (isAllDefault(instanceVars, cls)) {
				dList.push("Default");
			}
			if (types.isPartialEqTypeFields(instanceVars)) {
				dList.push("PartialEq");
			}
			if (types.isEqTypeFields(instanceVars)) {
				dList.push("Eq");
				var allOrdPlain = true;
				for (fv in instanceVars) {
					if (!isOrdFieldType(fv.ty)) {
						allOrdPlain = false;
					}
				}
				if (allOrdPlain) {
					dList.push("PartialOrd");
					dList.push("Ord");
				}
			}
			if (types.isHashTypeFields(instanceVars)) {
				dList.push("Hash");
			}
			lines.push("#[derive(" + dList.join(", ") + ")]");
		} else if (!hasSelfCtor && !dataCls && classParams.length == 0 && types.isPartialEqTypeFields(instanceVars)) {
			lines.push("#[derive(PartialEq)]");
		}

		var markerParams = unusedMarkerParams(cls, instanceVars);
		lines.push("pub struct " + emittedName + genericStr + " {");
		i = 0;
		while (i < instanceVars.length) {
			var fieldLines = instanceVarDecl(cls, instanceVars[i], hasLifetime, borrowedBytes);
			var j = 0;
			while (j < fieldLines.length) {
				lines.push(fieldLines[j]);
				j = j + 1;
			}
			i = i + 1;
		}
		i = 0;
		while (i < markerParams.length) {
			var mp = markerParams[i];
			lines.push("    __phantom_" + mp.toLowerCase() + ": core::marker::PhantomData<" + mp + ">,");
			i = i + 1;
		}
		lines.push("}\n");

		if (isHashManual) {
			var eqBoundList:Array<String> = [];
			var hashBoundList:Array<String> = [];
			i = 0;
			while (i < classParams.length) {
				eqBoundList.push(classParams[i] + ": Eq");
				hashBoundList.push(classParams[i] + ": core::hash::Hash");
				i = i + 1;
			}
			var eqGenericStr = eqBoundList.length > 0 ? "<" + eqBoundList.join(", ") + ">" : "";
			var hashGenericStr = hashBoundList.length > 0 ? "<" + hashBoundList.join(", ") + ">" : "";
			lines.push("impl" + eqGenericStr + " Eq for " + emittedName + genericStr + " {}");
			lines.push("impl" + hashGenericStr + " core::hash::Hash for " + emittedName + genericStr + " {");
			lines.push("    fn hash<H: core::hash::Hasher>(&self, state: &mut H) {");
			i = 0;
			while (i < instanceVars.length) {
				var fv = instanceVars[i];
				var fname = RustImports.toSnakeCase(fv.name);
				var stmt = if (RustType.isDirectFloatType(fv.ty)) {
					"core::hash::Hash::hash(&" + RustType.canonicalFloatHashBits("self." + fname, false) + ", state)";
				} else if (RustType.isNullableFloatType(fv.ty)) {
					nullableFloatHash("self." + fname);
				} else {
					"self." + fname + ".hash(state)";
				};
				lines.push("        " + stmt + ";");
				i = i + 1;
			}
			lines.push("    }");
			lines.push("}");
		}

		if (!isSortedTableResident && dataCls && classParams.length == 0 && !types.isPartialEqTypeFields(instanceVars) && instanceVars.length > 0) {
			var canManualEq = true;
			var manualEqConds:Array<String> = [];
			i = 0;
			while (i < instanceVars.length) {
				var mfv = instanceVars[i];
				var mfsnake = RustImports.toSnakeCase(mfv.name);
				var mfFollow = IrQueries.follow(mfv.ty, view.symtab);
				if (types.isPartialEqType(mfv.ty)) {
					manualEqConds.push("self." + mfsnake + " == other." + mfsnake);
				} else {
					var isIfaceField = switch (mfFollow) {
						case TInterface(ifFull, _):
							var ifD = view.getClass(ifFull);
							var hasToString = false;
							if (ifD != null) {
								var fi = 0;
								while (fi < ifD.fields.length) {
									if (ifD.fields[fi].name == "toString") {
										hasToString = true;
										break;
									}
									fi = fi + 1;
								}
							}
							hasToString;
						case _: false;
					};
					if (isIfaceField) {
						manualEqConds.push("(Rc::ptr_eq(&self." + mfsnake + ", &other." + mfsnake + ") || (self." + mfsnake + ".borrow().__haxe_type_name() == other." + mfsnake + ".borrow().__haxe_type_name() && self." + mfsnake + ".borrow().to_string() == other." + mfsnake + ".borrow().to_string()))");
					} else {
						var isKnownValueWithIface = switch (mfFollow) {
							case TClass(cfFull, _):
								var cD = view.getClass(cfFull);
								cD != null && isDataClass(cD);
							case _: false;
						};
						if (isKnownValueWithIface) {
							manualEqConds.push("self." + mfsnake + " == other." + mfsnake);
						} else {
							canManualEq = false;
							break;
						}
					}
				}
				i = i + 1;
			}
			if (canManualEq && manualEqConds.length > 0) {
				lines.push("impl PartialEq for " + emittedName + " {");
				lines.push("    fn eq(&self, other: &Self) -> bool {");
				lines.push("        " + manualEqConds.join(" && "));
				lines.push("    }");
				lines.push("}");
			}
		}

		if (isSortedTableResident) {
			var eqBoundList:Array<String> = [];
			var eqEqBoundList:Array<String> = [];
			var hashBoundList:Array<String> = [];
			i = 0;
			while (i < genericList.length) {
				var g = genericList[i];
				eqBoundList.push(g == "'a" ? g : g + ": PartialEq");
				eqEqBoundList.push(g == "'a" ? g : g + ": Eq");
				hashBoundList.push(g == "'a" ? g : g + ": core::hash::Hash");
				i = i + 1;
			}
			var eqGenericStr = eqBoundList.length > 0 ? "<" + eqBoundList.join(", ") + ">" : "";
			var eqEqGenericStr = eqEqBoundList.length > 0 ? "<" + eqEqBoundList.join(", ") + ">" : "";
			var hashGenericStr = hashBoundList.length > 0 ? "<" + hashBoundList.join(", ") + ">" : "";
			var eqConditions:Array<String> = [];
			var hashConditions:Array<String> = [];
			i = 0;
			while (i < instanceVars.length) {
				var fv = instanceVars[i];
				var fsnake = RustImports.toSnakeCase(fv.name);
				if (types.isPartialEqType(fv.ty)) {
					eqConditions.push("self." + fsnake + " == other." + fsnake);
				}
				if (types.isHashType(fv.ty)) {
					hashConditions.push("self." + fsnake + ".hash(state)");
				}
				i = i + 1;
			}
			lines.push("impl" + eqGenericStr + " PartialEq for " + emittedName + genericStr + " {");
			lines.push("    fn eq(&self, other: &Self) -> bool {");
			lines.push("        " + (eqConditions.length > 0 ? eqConditions.join(" && ") : "true"));
			lines.push("    }");
			lines.push("}");
			lines.push("impl" + eqEqGenericStr + " Eq for " + emittedName + genericStr + " {}");
			lines.push("impl" + hashGenericStr + " core::hash::Hash for " + emittedName + genericStr + " {");
			lines.push("    fn hash<H: core::hash::Hasher>(&self, state: &mut H) {");
			i = 0;
			while (i < hashConditions.length) {
				lines.push("        " + hashConditions[i] + ";");
				i = i + 1;
			}
			lines.push("    }");
			lines.push("}");
		}

		// Inherent impl.
		lines.push("impl" + implGenerics + " " + emittedName + genericStr + " {");
		var sep = false;
		i = 0;
		while (i < cls.statics.length) {
			var svLines = staticVarDecl(cls, cls.statics[i]);
			if (svLines.length > 0) {
				if (sep) {
					lines.push("");
				}
				sep = true;
				var j = 0;
				while (j < svLines.length) {
					lines.push(svLines[j]);
					j = j + 1;
				}
			}
			i = i + 1;
		}
		var printingMembers:Array<Array<String>> = [];
		var contentComparingMembers:Array<Array<String>> = [];
		i = 0;
		while (i < ordinaryStaticFuncs.length) {
			if (sep) {
				lines.push("");
			}
			sep = true;
			var sfLines = staticFuncDecl(cls, ordinaryStaticFuncs[i], 0, false);
			var j = 0;
			while (j < sfLines.length) {
				lines.push(sfLines[j]);
				j = j + 1;
			}
			i = i + 1;
		}
		i = 0;
		while (i < instanceFuncs.length) {
			var inf = instanceFuncs[i];
			state.memberPrintsTypeParam = false;
			var isPlainHandleMethod = usesHandleIdentity(cls) && inf.name != "new";
			var snakeN = RustImports.toSnakeCase(inf.name);
			var innerName = snakeN + "_inner";
			var fk = RustEmissionState.funcKey(module, inf.name, false);
			var escaping = hasString(state.escapingHandleMethods, fk) || (isPlainHandleMethod && cls.interfaces.length > 0 && funcPassesThisAsArg(inf));
			var memberLines = if (isPlainHandleMethod) {
				if (escaping) {
					instanceFuncDecl(cls, inf, hasLifetime, false, null, null, null, false, null);
				} else if (cls.interfaces.length > 0) {
					instanceFuncDecl(cls, inf, hasLifetime, true, null, null, innerName, true, null)
						.concat(instanceFuncDecl(cls, inf, hasLifetime, false, null, null, null, false, innerName));
				} else {
					instanceFuncDecl(cls, inf, hasLifetime, false, null, null, null, false, null);
				}
			} else {
				instanceFuncDecl(cls, inf, hasLifetime, false, null, null, null, false, null);
			};
			if (state.memberPrintsTypeParam) {
				printingMembers.push(memberLines);
			} else if (isSortedTableContentEquals(cls, inf)) {
				contentComparingMembers.push(memberLines);
			} else {
				if (sep) {
					lines.push("");
				}
				sep = true;
				var j = 0;
				while (j < memberLines.length) {
					lines.push(memberLines[j]);
					j = j + 1;
				}
			}
			i = i + 1;
		}
		lines.push("}");

		if (printingMembers.length > 0) {
			var debugGenerics = debugBoundList.length > 0 ? "<" + debugBoundList.join(", ") + ">" : "";
			lines.push("\nimpl" + debugGenerics + " " + emittedName + genericStr + " {");
			var debugSep = false;
			i = 0;
			while (i < printingMembers.length) {
				if (debugSep) {
					lines.push("");
				}
				debugSep = true;
				var j = 0;
				while (j < printingMembers[i].length) {
					lines.push(printingMembers[i][j]);
					j = j + 1;
				}
				i = i + 1;
			}
			lines.push("}");
		}

		if (contentComparingMembers.length > 0) {
			var eqBoundList2:Array<String> = hasLifetime ? ["'a"] : [];
			i = 0;
			while (i < classParams.length) {
				eqBoundList2.push(classParams[i] + ": Clone + PartialEq");
				i = i + 1;
			}
			var eqGenerics = eqBoundList2.length > 0 ? "<" + eqBoundList2.join(", ") + ">" : "";
			lines.push("\nimpl" + eqGenerics + " " + emittedName + genericStr + " {");
			var eqSep = false;
			i = 0;
			while (i < contentComparingMembers.length) {
				if (eqSep) {
					lines.push("");
				}
				eqSep = true;
				var j = 0;
				while (j < contentComparingMembers[i].length) {
					lines.push(contentComparingMembers[i][j]);
					j = j + 1;
				}
				i = i + 1;
			}
			lines.push("}");
		}

		// Trait implementations for implemented interfaces.
		i = 0;
		while (i < cls.interfaces.length) {
			var ifaceCls = classOfType(cls.interfaces[i]);
			if (ifaceCls == null) {
				i = i + 1;
				continue;
			}
			var ifaceModule = moduleOfFullName(ifaceCls.fullName);
			imports.requireType(ifaceModule, ifaceCls.name);
			if (isTraitAdapterClass(cls)) {
				var adapterLines = handleAdapterTraitImpl(cls, ifaceCls, instanceFuncs, implGenerics, genericStr);
				var j = 0;
				while (j < adapterLines.length) {
					lines.push(adapterLines[j]);
					j = j + 1;
				}
				i = i + 1;
				continue;
			}
			var ifaceCloneable = hasString(state.sealedCloneInterfaces, ifaceModule + "::" + ifaceCls.name);
			var ifaceEmitted = RustImports.emittedTypeName(ifaceCls.name);
			lines.push("\nimpl" + implGenerics + " " + ifaceEmitted + " for " + emittedName + genericStr + " {");
			lines.push("    fn __haxe_type_name(&self) -> &'static str {");
			lines.push('        "' + module + "." + cls.name + '"');
			lines.push("    }");
			lines.push("    fn as_any(&self) -> &dyn std::any::Any {");
			lines.push("        self");
			lines.push("    }");
			var ifaceSep = false;
			if (ifaceCloneable) {
				lines.push("    fn clone_box(&self) -> Box<dyn " + ifaceEmitted + "> {");
				lines.push("        Box::new(self.clone())");
				lines.push("    }");
				ifaceSep = true;
			}
			var k = 0;
			while (k < instanceFuncs.length) {
				var f = instanceFuncs[k];
				if (f.name == "new") {
					k = k + 1;
					continue;
				}
				if (interfaceHasMember(ifaceCls, f.name)) {
					if (ifaceSep) {
						lines.push("");
					}
					ifaceSep = true;
					var ifaceShapeMod = classModuleOf(ifaceCls);
					var ifaceMethodRetTy:Null<IrType> = findInterfaceMethodRetType(ifaceCls, f.name);
					var implLines = if (usesHandleIdentity(cls)) {
						var snakeI = RustImports.toSnakeCase(f.name);
						var fkI = RustEmissionState.funcKey(module, f.name, false);
						var escapingI = hasString(state.escapingHandleMethods, fkI) || (cls.interfaces.length > 0 && funcPassesThisAsArg(f));
						if (escapingI) {
							instanceFuncDecl(cls, f, hasLifetime, true, ifaceShapeMod, ifaceCls.name, null, false, "__handle_self::" + snakeI, ifaceMethodRetTy);
						} else {
							instanceFuncDecl(cls, f, hasLifetime, true, ifaceShapeMod, ifaceCls.name, null, false, snakeI + "_inner", ifaceMethodRetTy);
						}
					} else {
						instanceFuncDecl(cls, f, hasLifetime, true, ifaceShapeMod, ifaceCls.name, null, false, null, ifaceMethodRetTy);
					};
					var j = 0;
					while (j < implLines.length) {
						lines.push(implLines[j]);
						j = j + 1;
					}
				}
				k = k + 1;
			}
			lines.push("}");
			if (isSharedInterface(ifaceCls) && !isTraitAdapterClass(cls)) {
				var rcLines = rcHandleTraitImpl(cls, ifaceCls, instanceFuncs);
				var j = 0;
				while (j < rcLines.length) {
					lines.push(rcLines[j]);
					j = j + 1;
				}
			}
			i = i + 1;
		}

		var classPart = prefixLines.length > 0 ? prefixLines.join("\n\n") + "\n\n" + lines.join("\n") : lines.join("\n");
		var result = extractedParts.length > 0 ? extractedParts.join("\n\n") + "\n\n" + classPart : classPart;
		var hasInstanceToString = false;
		var tsi = 0;
		while (tsi < instanceFuncs.length) {
			if (instanceFuncs[tsi].name == "toString") {
				hasInstanceToString = true;
				break;
			}
			tsi = tsi + 1;
		}
		if (hasInstanceToString && !usesHandleIdentity(cls) && !isInterfaceClass(cls)) {
			var dispImplLines:Array<String> = [];
			dispImplLines.push("impl" + implGenerics + " std::fmt::Display for " + emittedName + genericStr + " {");
			dispImplLines.push("    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {");
			dispImplLines.push('        write!(f, "{}", Self::to_string(self))');
			dispImplLines.push("    }");
			dispImplLines.push("}");
			result = result + "\n\n" + dispImplLines.join("\n");
		}
		if (dataCls) {
			var cmp = dataClassComparator(cls);
			if (cmp != null && cmp.length > 0) {
				return result + "\n\n" + cmp;
			}
		}
		return result;
	}

	function interfaceDecl(cls:IrClassDecl, emittedName:String, module:String):String {
		var lines:Array<String> = [];
		var isCloneIface = hasString(state.sealedCloneInterfaces, module + "::" + cls.name);
		lines.push("pub trait " + emittedName + " {");
		lines.push("    fn __haxe_type_name(&self) -> &'static str;");
		lines.push("    fn as_any(&self) -> &dyn std::any::Any;");
		if (isCloneIface) {
			lines.push("    fn clone_box(&self) -> Box<dyn " + emittedName + ">;");
		}
		var classParamNames:Array<String> = [];
		var pi = 0;
		while (pi < cls.typeParams.length) {
			classParamNames.push(cls.typeParams[pi].name);
			pi = pi + 1;
		}
		var i = 0;
		while (i < cls.fields.length) {
			var f = cls.fields[i];
			var fn = funcOfField(f);
			if (fn == null) {
				i = i + 1;
				continue;
			}
			var argParts:Array<String> = [];
			var ai = 0;
			while (ai < fn.args.length) {
				var a = fn.args[ai];
				argParts.push(RustImports.toSnakeCase(a.name) + ": " + types.of(a.ty, true));
				ai = ai + 1;
			}
			var paramList = argParts.join(", ");
			var shapeKey = RustEmissionState.interfaceMethodKey(classModuleOf(cls), cls.name, f.name);
			var shape = findInterfaceMethodShape(shapeKey);
			var isMutating = shape != null ? shape.isMutating : (!f.isStatic && isMethodMutating(f, fn));
			var selfPrefix = f.isStatic ? "" : (isMutating ? "&mut self" : "&self") + (fn.args.length > 0 ? ", " : "");
			var isFallible = shape != null ? shape.isFallible : funcIsFallible(cls, f, fn);
			var errOwner:Null<ErrorOwnerInfo> = if (isFallible && shape != null && shape.errorName != null) {
				{name: shape.errorName, module: shape.errorModule != null ? shape.errorModule : module, hasOverflow: false};
			} else if (isFallible) {
				resolveErrorOwner(cls, f, fn);
			} else {
				null;
			};
			if (errOwner != null) {
				imports.requireType(errOwner.module, errOwner.name);
			}
			var rawRetType = methodReturnType(fn.retTy, f.name);
			var retType = (isFallible && errOwner != null) ? "Result<" + rawRetType + ", " + errOwner.name + ">" : rawRetType;
			var ret = retType == "()" ? "" : " -> " + retType;
			var methodParams = collectMethodTypeParams(fn, classParamNames);
			var methodGenericStr = methodParams.length > 0 ? "<" + methodParams.join(", ") + ">" : "";
			lines.push("    fn " + RustImports.toSnakeCase(f.name) + methodGenericStr + "(" + selfPrefix + paramList + ")" + ret + ";");
			i = i + 1;
		}
		lines.push("}");
		if (isCloneIface) {
			lines.push("");
			lines.push("impl Clone for Box<dyn " + emittedName + "> {");
			lines.push("    fn clone(&self) -> Self {");
			lines.push("        self.clone_box()");
			lines.push("    }");
			lines.push("}");
		}
		var isSharedIface = isSharedInterface(cls);
		if (isCloneIface || isSharedIface) {
			lines.push("");
			lines.push("impl std::fmt::Debug for dyn " + emittedName + " {");
			lines.push("    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {");
			lines.push('        write!(f, "{}", self.__haxe_type_name())');
			lines.push("    }");
			lines.push("}");
		}
		return lines.join("\n");
	}

	function interfaceHasMember(ifaceCls:IrClassDecl, name:String):Bool {
		var i = 0;
		while (i < ifaceCls.fields.length) {
			if (ifaceCls.fields[i].name == name) {
				return true;
			}
			i = i + 1;
		}
		i = 0;
		while (i < ifaceCls.statics.length) {
			if (ifaceCls.statics[i].name == name) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	function findInterfaceMethodRetType(ifaceCls:IrClassDecl, name:String):Null<IrType> {
		var i = 0;
		while (i < ifaceCls.fields.length) {
			if (ifaceCls.fields[i].name == name) {
				var mfn = funcOfField(ifaceCls.fields[i]);
				return mfn != null ? mfn.retTy : null;
			}
			i = i + 1;
		}
		return null;
	}

	function findInterfaceMethodShape(key:String):Null<RustEmissionState.InterfaceMethodShape> {
		var i = 0;
		while (i < state.interfaceMethodShapes.length) {
			if (state.interfaceMethodShapes[i].key == key) {
				return state.interfaceMethodShapes[i].value;
			}
			i = i + 1;
		}
		return null;
	}

	/**
	 * Aggregates mutability and fallibility across implementing classes into
	 * `state.interfaceMethodShapes` so traits and impls emit matching `&self`/`&mut self`.
	 */
	public function registerInterfaceMethodShapes(cls:IrClassDecl):Void {
		if (cls.interfaces.length == 0) {
			return;
		}
		var fi = 0;
		while (fi < cls.fields.length) {
			var f = cls.fields[fi];
			if (f.isStatic || f.name == "new") {
				fi = fi + 1;
				continue;
			}
			var fn = funcOfField(f);
			if (fn == null) {
				fi = fi + 1;
				continue;
			}
			var mut = isMethodMutating(f, fn);
			var fallible = funcIsFallible(cls, f, fn);
			var errOwner = fallible ? resolveErrorOwner(cls, f, fn) : null;
			var visited:Array<String> = [];
			registerShapeOnInterfaces(cls.interfaces, f.name, mut, fallible, errOwner != null ? errOwner.module : null, errOwner != null ? errOwner.name : null, visited);
			fi = fi + 1;
		}
	}

	function registerShapeOnInterfaces(
		ifaces:Array<IrType>,
		methodName:String,
		isMutating:Bool,
		isFallible:Bool,
		errorModule:Null<String>,
		errorName:Null<String>,
		visited:Array<String>
	):Void {
		var ii = 0;
		while (ii < ifaces.length) {
			var ifaceCls = classOfType(ifaces[ii]);
			if (ifaceCls != null) {
				var ifaceKey = RustEmissionState.interfaceMethodKey(classModuleOf(ifaceCls), ifaceCls.name, methodName);
				if (visited.indexOf(ifaceKey) < 0) {
					visited.push(ifaceKey);
					if (interfaceHasMember(ifaceCls, methodName)) {
						state.mergeInterfaceMethodShape(ifaceKey, isMutating, isFallible, errorModule, errorName);
					}
					if (ifaceCls.interfaces.length > 0) {
						registerShapeOnInterfaces(ifaceCls.interfaces, methodName, isMutating, isFallible, errorModule, errorName, visited);
					}
				}
			}
			ii = ii + 1;
		}
	}

	function isOrdFieldType(ty:IrType, ?visiting:Array<String>):Bool {
		var seen = visiting != null ? visiting : [];
		return switch (view.follow(ty)) {
			case TInt(_) | TBool | TString:
				true;
			case TNull(inner):
				isOrdFieldType(inner, seen);
			case TEnum(fullName, _):
				var en = view.getEnum(fullName);
				if (en == null) {
					false;
				} else {
					var plain = true;
					var i = 0;
					while (i < en.ctors.length) {
						if (en.ctors[i].args.length > 0) {
							plain = false;
							break;
						}
						i = i + 1;
					}
					plain;
				}
			case TClass(fullName, params):
				if ((fullName == "Array" || fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray") && params.length == 1) {
					isOrdFieldType(params[0], seen);
				} else if (seen.indexOf(fullName) >= 0) {
					true;
				} else {
					var cls = view.getClass(fullName);
					if (cls == null || (cls.metaFlags & DeclMetaFlags.INTERFACE) != 0 || cls.superClass != null || !isDataClass(cls)) {
						false;
					} else {
						var nextSeen = seen.copy();
						nextSeen.push(fullName);
						var ok = true;
						for (fv in cls.fields) {
							if (funcOfField(fv) == null && !isOrdFieldType(fv.ty, nextSeen)) {
								ok = false;
								break;
							}
						}
						ok;
					}
				}
			case TAbstract(fullName, params, underlying):
				if ((fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray" || fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1) {
					isOrdFieldType(params[0], seen);
				} else {
					var abs = view.getAbstract(fullName);
					abs != null && RustType.isValueTypeAbstract(abs) && isOrdFieldType(underlying, seen);
				}
			case _:
				false;
		};
	}

	function classOfType(t:Null<IrType>):Null<IrClassDecl> {
		if (t == null) {
			return null;
		}
		return switch (view.follow(t)) {
			case TClass(fullName, _): view.getClass(fullName);
			case TInterface(fullName, _): view.getClass(fullName);
			default: null;
		};
	}

	// ------------------------------------------------------------------
	// @:dataClass comparator emission
	// ------------------------------------------------------------------

	function dataClassComparator(cls:IrClassDecl):Null<String> {
		var entries = ComparatorPlan.entries(cls, true, true);
		if (entries.length == 0) {
			return null;
		}
		var emittedName = RustImports.emittedTypeName(cls.name);
		var fnName = "compare_" + RustImports.toSnakeCase(cls.name);
		var lines:Array<String> = [
			"pub fn " + fnName + "(a: &" + emittedName + ", b: &" + emittedName + ") -> i32 {"
		];
		var i = 0;
		while (i < entries.length) {
			var entry = entries[i];
			var f = entry.field;
			var fs = RustImports.toSnakeCase(f.name);
			var cmpFs = StringTools.startsWith(fs, "r#") ? fs.substr(2) : fs;
			switch (entry.kind) {
				case NullableScalar(inner):
					var isCopyScalar = switch (view.follow(inner)) {
						case TInt(_) | TBool | TFloat(_): true;
						default: false;
					};
					var cmpExpr = scalarCompareExpr(inner, isCopyScalar ? "*va" : "va", isCopyScalar ? "*vb" : "vb");
					if (cmpExpr != null) {
						lines.push("    let cmp_" + cmpFs + " = match (&a." + fs + ", &b." + fs + ") {");
						lines.push("        (None, None) => 0,");
						lines.push("        (None, Some(_)) => -1,");
						lines.push("        (Some(_), None) => 1,");
						lines.push("        (Some(va), Some(vb)) => " + cmpExpr + ",");
						lines.push("    };");
						lines.push("    if cmp_" + cmpFs + " != 0 { return cmp_" + cmpFs + "; }");
					}
				case NullableArray(elem):
					var cmpExpr = scalarCompareExpr(elem, "va", "vb");
					if (cmpExpr != null) {
						lines.push("    let cmp_" + cmpFs + " = match (&a." + fs + ", &b." + fs + ") {");
						lines.push("        (None, None) => 0,");
						lines.push("        (None, Some(_)) => -1,");
						lines.push("        (Some(_), None) => 1,");
						lines.push("        (Some(aa), Some(bb)) => {");
						lines.push("            let mut __r = 0i32;");
						lines.push("            let __n = aa.len().min(bb.len());");
						lines.push("            let mut __i = 0usize;");
						lines.push("            while __i < __n && __r == 0 { let va = &aa[__i]; let vb = &bb[__i]; __r = " + cmpExpr + "; __i += 1; }");
						lines.push("            if __r != 0 { __r } else { " + cmpToI32("aa.len().cmp(&bb.len())") + " }");
						lines.push("        }");
						lines.push("    };");
						lines.push("    if cmp_" + cmpFs + " != 0 { return cmp_" + cmpFs + "; }");
					}
				case ReadOnlyArrayField(elem):
					var cmpExpr = scalarCompareExpr(elem, "va", "vb");
					if (cmpExpr != null) {
						lines.push("    let cmp_" + cmpFs + " = {");
						lines.push("        let mut __r = 0i32;");
						lines.push("        let __n = a." + fs + ".len().min(b." + fs + ".len());");
						lines.push("        let mut __i = 0usize;");
						lines.push("        while __i < __n && __r == 0 { let va = &a." + fs + "[__i]; let vb = &b." + fs + "[__i]; __r = " + cmpExpr + "; __i += 1; }");
						lines.push("        if __r != 0 { __r } else { " + cmpToI32("a." + fs + ".len().cmp(&b." + fs + ".len())") + " }");
						lines.push("    };");
						lines.push("    if cmp_" + cmpFs + " != 0 { return cmp_" + cmpFs + "; }");
					}
				case PlainField:
					var cmpExpr = scalarCompareExpr(f.ty, "a." + fs, "b." + fs);
					if (cmpExpr != null) {
						lines.push("    let cmp_" + cmpFs + " = " + cmpExpr + ";");
						lines.push("    if cmp_" + cmpFs + " != 0 { return cmp_" + cmpFs + "; }");
					}
			}
			i = i + 1;
		}
		lines.push("    0");
		lines.push("}");
		return lines.join("\n");
	}

	function compareTurbofish(params:Array<IrType>):String {
		if (params.length == 0) return "";
		var args:Array<String> = [];
		var i = 0;
		while (i < params.length) {
			args.push(types.of(params[i]));
			i = i + 1;
		}
		return "::<" + args.join(", ") + ">";
	}

	function scalarCompareExpr(t:IrType, left:String, right:String):Null<String> {
		return switch (view.follow(t)) {
			case TInt(_):
				var lExpr = StringTools.startsWith(left, "__a") ? "*" + left : left;
				var rExpr = StringTools.startsWith(right, "__b") ? "*" + right : right;
				cmpToI32(signedI32(lExpr) + ".cmp(&" + signedI32(rExpr) + ")");
			case TBool:
				"if " + left + " < " + right + " { -1 } else if " + left + " > " + right + " { 1 } else { 0 }";
			case TFloat(_):
				"if " + left + " < " + right + " { -1 } else if " + left + " > " + right + " { 1 } else { 0 }";
			case TString:
				RustEmissionState.addUniqueString(state.shimsUsed, "std.SortedMap");
				imports.requireType("runtime.SortedTable", "SortedTable");
				"SortedTable::sorted_table_compare_strings(" + left + ".as_ustr(), " + right + ".as_ustr())";
			case TEnum(fullName, params):
				var shortN = shortNameOf(fullName);
				var cmpName = "compare_" + RustImports.toSnakeCase(shortN);
				imports.requireType(moduleOfFullName(fullName), cmpName);
				cmpName + compareTurbofish(params) + "(&" + left + ", &" + right + ")";
			case TTypedef(_, fullName, params, _):
				var shortN = shortNameOf(fullName);
				var cmpName = "compare_" + RustImports.toSnakeCase(shortN);
				imports.requireType(moduleOfFullName(fullName), cmpName);
				cmpName + compareTurbofish(params) + "(&" + left + ", &" + right + ")";
			case TClass(fullName, params):
				var target = view.getClass(fullName);
				if (target != null && isDataClass(target)) {
					var cmpName = "compare_" + RustImports.toSnakeCase(target.name);
					imports.requireType(moduleOfFullName(target.fullName), cmpName);
					cmpName + compareTurbofish(params) + "(&" + left + ", &" + right + ")";
				} else {
					null;
				}
			default:
				null;
		};
	}

	function extractInlinedValueTypeLiteral(init:IrExpr, ty:IrType):Null<String> {
		var expr = init;
		while (true) {
			switch (expr.kind) {
				case EMeta(_, inner): expr = inner;
				case ECast(inner, _): expr = inner;
				case _: break;
			}
		}
		switch (expr.kind) {
			case EBlock(stmts):
				// Match inlined @:valueType constructor block: var this; var x = <lit>; this = x; this
				var litText:Null<String> = null;
				for (st in stmts) {
					switch (st.kind) {
						case EVar(_, vInit) if (vInit != null && isBareLiteral(vInit)):
							litText = constValFloatInit(vInit, vInit.ty);
						case _:
					}
				}
				return litText;
			case _:
				return null;
		}
	}

	// ------------------------------------------------------------------
	// Value type lowering (@:valueType abstracts)
	// ------------------------------------------------------------------

	public function valueTypeDecl(cls:IrClassDecl, abs:IrAbstractDecl):String {
		var name = RustImports.emittedTypeName(abs.name);
		var repr = types.of(abs.underlying, false);
		var isFloatRepr = RustType.isFloatRepresentation(abs);
		var derives = isFloatRepr ? "Debug, Clone, PartialEq" : "Debug, Clone, PartialEq, Eq, Hash";
		var lines:Array<String> = [
			"#[derive(" + derives + ")]",
			"pub struct " + name + "(pub " + repr + ");",
			"",
			"impl " + name + " {"
		];
		var ctorField = findField(abs.statics, "_new");
		if (ctorField == null) {
			ctorField = findField(abs.fields, "_new");
		}
		if (ctorField == null) {
			ctorField = cls.ctor;
		}
		var ctorFn = ctorField != null ? funcOfField(ctorField) : null;
		var hasCtorThrow = ctorField != null && ctorFn != null && funcIsFallible(cls, ctorField, ctorFn);
		var ctorError:Null<ErrorOwnerInfo> = (hasCtorThrow && ctorField != null && ctorFn != null)
			? resolveErrorOwner(cls, ctorField, ctorFn) : null;
		if (hasCtorThrow && ctorError != null) {
			imports.requireType(ctorError.module, ctorError.name);
		}
		var isStrRepr = isStringType(abs.underlying);
		var ctorArgType = isStrRepr ? "&UStr" : repr;
		if (isStrRepr) {
			imports.requireType("runtime.UString", "UStr");
		}
		lines.push("    pub fn new(value: " + ctorArgType + ")"
			+ (hasCtorThrow && ctorError != null ? " -> Result<Self, " + ctorError.name + ">" : " -> Self") + " {");
		if (hasCtorThrow && ctorError != null && ctorField != null && ctorFn != null && exprHooks != null) {
			exprHooks.setFallible(true, ctorError.name, ctorError.hasOverflow ? state.overflowVariant : null, ctorError.module);
			var bodyLines = requireValueTypeConstructorBody(cls, ctorField, ctorFn);
			var bi = 0;
			while (bi < bodyLines.length) {
				lines.push("    " + bodyLines[bi]);
				bi = bi + 1;
			}
		}
		var ctorValue = isStrRepr ? "value.to_ustring()" : "value";
		lines.push("        " + (hasCtorThrow ? "return Ok(Self(" + ctorValue + "));" : "return Self(" + ctorValue + ");"));
		lines.push("    }");
		if (isStrRepr) {
			lines.push("");
			lines.push("    pub fn as_ustr(&self) -> &UStr {");
			lines.push("        self.0.as_ustr()");
			lines.push("    }");
		}

		var allFuncs:Array<IrField> = [];
		var i = 0;
		while (i < abs.fields.length) {
			if (funcOfField(abs.fields[i]) != null) {
				allFuncs.push(abs.fields[i]);
			}
			i = i + 1;
		}
		i = 0;
		while (i < abs.statics.length) {
			if (funcOfField(abs.statics[i]) != null) {
				allFuncs.push(abs.statics[i]);
			}
			i = i + 1;
		}
		i = 0;
		while (i < cls.fields.length) {
			var cf = cls.fields[i];
			if (funcOfField(cf) != null && findField(allFuncs, cf.name) == null) {
				allFuncs.push(cf);
			}
			i = i + 1;
		}
		i = 0;
		while (i < cls.statics.length) {
			var cs = cls.statics[i];
			if (funcOfField(cs) != null && findField(allFuncs, cs.name) == null) {
				allFuncs.push(cs);
			}
			i = i + 1;
		}

		var hasToString = false;
		i = 0;
		while (i < allFuncs.length) {
			var f = allFuncs[i];
			var fn = funcOfField(f);
			if (fn == null) {
				i = i + 1;
				continue;
			}
			if (f.name == "_new" || hasMeta(f.meta, ":op")) {
				i = i + 1;
				continue;
			}
			if (f.name == "toString" && !f.isStatic) {
				hasToString = true;
				i = i + 1;
				continue;
			}
			if (f.isInline && hasMeta(f.meta, ":inlineHelper")) {
				i = i + 1;
				continue;
			}
			var receiver = !f.isStatic || (fn.args.length > 0 && fn.args[0].name == "this");
			var start = (f.isStatic && receiver) ? 1 : 0;
			var isFallible = funcIsFallible(cls, f, fn);
			var errOwner = isFallible ? resolveErrorOwner(cls, f, fn) : null;
			if (isFallible && errOwner != null) {
				imports.requireType(errOwner.module, errOwner.name);
			}
			if (exprHooks != null) {
				exprHooks.setFallible(
					isFallible,
					errOwner != null ? errOwner.name : null,
					(errOwner != null && errOwner.hasOverflow) ? state.overflowVariant : null,
					errOwner != null ? errOwner.module : null
				);
			}
			var rawRet = types.of(fn.retTy, false);
			var ret = (isFallible && errOwner != null)
				? " -> Result<" + rawRet + ", " + errOwner.name + ">"
				: (rawRet == "()" ? "" : " -> " + rawRet);
			var argParts:Array<String> = [];
			var ai = start;
			while (ai < fn.args.length) {
				var a = fn.args[ai];
				argParts.push(RustImports.toSnakeCase(a.name) + ": " + types.of(a.ty, true));
				ai = ai + 1;
			}
			var args = argParts.join(", ");
			var allArgs = receiver ? (args.length > 0 ? "&self, " + args : "&self") : args;
			var vis = fieldVis(f);
			lines.push("");
			lines.push("    " + vis + "fn " + RustImports.toSnakeCase(f.name) + "(" + allArgs + ")" + ret + " {");
			var bodyLines = requireValueTypeFunctionBody(cls, f, fn, receiver ? (isStrRepr ? "self.0.clone()" : "self.0") : "this");
			var wrapSelf = !receiver && !isFallible && rawRet == name;
			if (!receiver && wrapSelf) {
				var pi = start;
				while (pi < fn.args.length) {
					var pa = fn.args[pi];
					if (types.of(pa.ty, true) == name) {
						var pSnake = RustImports.toSnakeCase(pa.name);
						lines.push("        let " + pSnake + " = " + pSnake + ".0;");
					}
					pi = pi + 1;
				}
			}
			if (wrapSelf) {
				lines.push("        Self(");
			}
			var bi = 0;
			while (bi < bodyLines.length) {
				lines.push("    " + bodyLines[bi]);
				bi = bi + 1;
			}
			if (wrapSelf) {
				lines.push("        )");
			}
			lines.push("    }");
			i = i + 1;
		}

		if (hasToString) {
			var tsField = findField(allFuncs, "toString");
			var tsFn = tsField != null ? funcOfField(tsField) : null;
			if (tsField != null && tsFn != null) {
				lines.push("");
				imports.requireType("runtime.UString", "UString");
				lines.push("    fn to_string(&self) -> UString {");
				if (exprHooks != null) {
					exprHooks.setFallible(false, null, null, null);
				}
				var receiverName = isStrRepr ? "self.0.clone()" : "self.0";
				var bodyLines = requireValueTypeFunctionBody(cls, tsField, tsFn, receiverName);
				var bi = 0;
				while (bi < bodyLines.length) {
					lines.push("    " + bodyLines[bi]);
					bi = bi + 1;
				}
				lines.push("    }");
			}
		}

		var allStaticVars:Array<IrField> = [];
		i = 0;
		while (i < abs.statics.length) {
			if (funcOfField(abs.statics[i]) == null) {
				allStaticVars.push(abs.statics[i]);
			}
			i = i + 1;
		}
		i = 0;
		while (i < cls.statics.length) {
			var csv = cls.statics[i];
			if (funcOfField(csv) == null && findField(allStaticVars, csv.name) == null) {
				allStaticVars.push(csv);
			}
			i = i + 1;
		}
		i = 0;
		while (i < allStaticVars.length) {
			var sv = allStaticVars[i];
			var init = sv.init;
			if (init == null) {
				var hasAcc = false;
				var ai = 0;
				while (ai < abs.statics.length) {
					var cand = abs.statics[ai];
					if ((cand.name == "get_" + sv.name || cand.name == "set_" + sv.name) && funcOfField(cand) != null) {
						hasAcc = true;
						break;
					}
					ai = ai + 1;
				}
				if (!hasAcc) {
					ai = 0;
					while (ai < cls.statics.length) {
						var cand = cls.statics[ai];
						if ((cand.name == "get_" + sv.name || cand.name == "set_" + sv.name) && funcOfField(cand) != null) {
							hasAcc = true;
							break;
						}
						ai = ai + 1;
					}
				}
				if (!hasAcc) {
					ctx.error("value type static field must have an initializer: " + abs.fullName + "." + sv.name, sv.span);
				}
				i = i + 1;
				continue;
			}
			var inlinedLit = extractInlinedValueTypeLiteral(init, sv.ty);
			if (inlinedLit != null) {
				var snakeName = RustImports.toSnakeCase(sv.name);
				lines.push("");
				lines.push("    #[allow(non_upper_case_globals)]");
				lines.push("    pub const " + snakeName + ": " + name + " = " + name + "(" + inlinedLit + ");");
				i = i + 1;
				continue;
			}
			var initText = constValFloatInit(init, sv.ty);
			var val = isBareLiteral(init) ? name + "(" + initText + ")" : initText;
			var isConst = isConstVar(sv) && !isConstructionExpr(init);
			var staticName = isConst ? RustImports.toScreamingSnakeCase(sv.name) : RustImports.toSnakeCase(sv.name);
			lines.push("");
			if (isConst) {
				lines.push("    pub const " + staticName + ": " + name + " = " + val + ";");
			} else {
				lines.push("    pub fn " + staticName + "() -> " + name + " { " + val + " }");
			}
			i = i + 1;
		}
		lines.push("}");

		// Operator trait impls for @:op methods.
		i = 0;
		while (i < allFuncs.length) {
			var f = allFuncs[i];
			var fn = funcOfField(f);
			var opMeta = IrView.findMeta(f.meta, ":op");
			if (fn == null || opMeta == null || opMeta.params.length == 0) {
				i = i + 1;
				continue;
			}
			var opSpec = opMeta.params[0];
			var traitInfo = rustOperatorTrait(opSpec);
			if (traitInfo != null) {
				lines.push("");
				lines.push("impl std::ops::" + traitInfo.trait + " for " + name + " {");
				lines.push("    type Output = " + name + ";");
				var args = traitInfo.isUnary ? "self" : "self, rhs: " + name;
				lines.push("    fn " + traitInfo.method + "(" + args + ") -> " + name + " {");
				if (exprHooks != null) {
					exprHooks.setFallible(false, null, null, null);
				}
				var bodyLines = requireValueTypeFunctionBody(cls, f, fn, "self.0");
				var bi = 0;
				while (bi < bodyLines.length) {
					lines.push("    " + bodyLines[bi]);
					bi = bi + 1;
				}
				lines.push("    }");
				lines.push("}");
			}
			i = i + 1;
		}

		lines.push("");
		lines.push("impl std::fmt::Display for " + name + " {");
		lines.push("    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {");
		if (hasToString) {
			lines.push('        write!(formatter, "{}", Self::to_string(self))');
		} else {
			lines.push('        write!(formatter, "{}", self.0)');
		}
		lines.push("    }");
		lines.push("}");
		return lines.join("\n");
	}

	static function isBareLiteral(e:IrExpr):Bool {
		return switch (stripParensAndMeta(e).kind) {
			case EConst(_): true;
			default: false;
		};
	}

	static function rustOperatorTrait(opSpec:String):Null<{trait:String, method:String, isUnary:Bool}> {
		if (opSpec.indexOf("+") >= 0) return {trait: "Add", method: "add", isUnary: false};
		if (opSpec.indexOf("-A") >= 0 || opSpec == "neg") return {trait: "Neg", method: "neg", isUnary: true};
		if (opSpec.indexOf("-") >= 0) return {trait: "Sub", method: "sub", isUnary: false};
		if (opSpec.indexOf("*") >= 0) return {trait: "Mul", method: "mul", isUnary: false};
		if (opSpec.indexOf("/") >= 0) return {trait: "Div", method: "div", isUnary: false};
		if (opSpec.indexOf("%") >= 0) return {trait: "Rem", method: "rem", isUnary: false};
		return null;
	}

	static function findField(fields:Array<IrField>, name:String):Null<IrField> {
		var i = 0;
		while (i < fields.length) {
			if (fields[i].name == name) {
				return fields[i];
			}
			i = i + 1;
		}
		return null;
	}

	// ------------------------------------------------------------------
	// Exception lowering
	// ------------------------------------------------------------------

	public function isExceptionSubclass(cls:IrClassDecl):Bool {
		return types.isExceptionSubclass(cls);
	}

	public function isMessageOnlyException(cls:IrClassDecl):Bool {
		if (!isExceptionSubclass(cls) || cls.ctor == null) {
			return false;
		}
		var fn = funcOfField(cls.ctor);
		if (fn == null || fn.args.length != 1) {
			return false;
		}
		return isStringType(fn.args[0].ty);
	}

	function messageOnlyExceptionDecl(cls:IrClassDecl):String {
		var name = RustImports.emittedTypeName(cls.name);
		return [
			"#[derive(Debug, Clone, PartialEq, Eq, Hash)]",
			"pub struct " + name + " {",
			"    pub message: String,",
			"}",
			"impl " + name + " {",
			"    pub fn new(message: &str) -> Self {",
			"        Self { message: message.to_string() }",
			"    }",
			"}",
			"impl std::fmt::Display for " + name + " {",
			"    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {",
			'        write!(formatter, "{}", self.message)',
			"    }",
			"}",
			"impl std::error::Error for " + name + " {}"
		].join("\n");
	}

	public function isExceptionPayloadEnum(mod:IrModule, en:IrEnumDecl):Bool {
		var i = 0;
		while (i < mod.decls.length) {
			switch (mod.decls[i]) {
				case IDClass(cls):
					if (isExceptionSubclass(cls)) {
						var payload = payloadEnumOf(cls);
						if (payload != null && payload.fullName == en.fullName) {
							return true;
						}
					}
				case _:
			}
			i = i + 1;
		}
		return false;
	}

	function payloadEnumOf(cls:IrClassDecl):Null<IrEnumDecl> {
		if (cls.ctor == null) {
			return null;
		}
		var fn = funcOfField(cls.ctor);
		if (fn == null) {
			return null;
		}
		var i = 0;
		while (i < fn.args.length) {
			switch (view.follow(fn.args[i].ty)) {
				case TEnum(fullName, _):
					return view.getEnum(fullName);
				default:
			}
			i = i + 1;
		}
		return null;
	}

	function findMessageFunc(cls:IrClassDecl, payload:IrEnumDecl):Null<{field:IrField, fn:IrFunc}> {
		var found:Null<{field:IrField, fn:IrFunc}> = null;
		var i = 0;
		while (i < cls.statics.length) {
			var sf = cls.statics[i];
			var fn = funcOfField(sf);
			if (fn != null && fn.args.length == 1) {
				switch (view.follow(fn.args[0].ty)) {
					case TEnum(fullName, _) if (fullName == payload.fullName):
						if (found != null) {
							ctx.error("exception class carries more than one message function: " + cls.fullName, cls.span);
							return null;
						}
						found = {field: sf, fn: fn};
					default:
				}
			}
			i = i + 1;
		}
		return found;
	}

	function exceptionErrorDecl(cls:IrClassDecl, payload:IrEnumDecl):Null<String> {
		var enumName = payload.name;
		var payloadModule = moduleOfFullName(payload.fullName);
		var options = payload.ctors.copy();
		options.sort(function(a:IrEnumCtor, b:IrEnumCtor):Int {
			if (a.index < b.index) return -1;
			if (a.index > b.index) return 1;
			return 0;
		});

		var msgEntry = findMessageFunc(cls, payload);
		if (msgEntry == null || msgEntry.fn.body == null) {
			ctx.error("exception class carries no message function for its payload enum: " + cls.fullName, cls.span);
			return null;
		}
		var messages:Array<MessageCaseEntry> = [];
		collectMessageCases(msgEntry.fn.body, options, messages);

		var lines:Array<String> = ["#[derive(Debug, Clone, PartialEq)]", "pub enum " + enumName + " {"];
		var i = 0;
		while (i < options.length) {
			var o = options[i];
			if (o.args.length == 0) {
				lines.push("    " + RustImports.toUpperCamelCase(o.name) + ",");
			} else {
				var params:Array<String> = [];
				var j = 0;
				while (j < o.args.length) {
					params.push(RustImports.toSnakeCase(o.args[j].name) + ": " + types.of(o.args[j].ty));
					j = j + 1;
				}
				lines.push("    " + RustImports.toUpperCamelCase(o.name) + " { " + params.join(", ") + " },");
			}
			i = i + 1;
		}
		var growth = state.enumGrowthFor(enumName, payloadModule);
		if (growth != null) {
			i = 0;
			while (i < growth.length) {
				lines.push("    " + growth[i].variant + "(Box<" + growth[i].calleePath + ">),");
				i = i + 1;
			}
		}
		lines.push("}\n");

		// Display impl.
		lines.push("impl std::fmt::Display for " + enumName + " {");
		lines.push("    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {");
		lines.push("        match self {");
		i = 0;
		while (i < options.length) {
			var o = options[i];
			var msg = findMessageCase(messages, o.name);
			var format = msg != null ? msg.format : exceptionFallbackFormat(o.args);
			var formatArgs:Array<String> = [];
			if (msg != null) {
				formatArgs = msg.args;
			} else {
				var j = 0;
				while (j < o.args.length) {
					formatArgs.push(RustImports.toSnakeCase(o.args[j].name));
					j = j + 1;
				}
			}
			var variantName = RustImports.toUpperCamelCase(o.name);
			if (o.args.length == 0) {
				lines.push("            " + enumName + "::" + variantName + " => write!(formatter, " + format + "),");
			} else {
				var bound:Array<String> = [];
				var j = 0;
				while (j < o.args.length) {
					var fn = RustImports.toSnakeCase(o.args[j].name);
					if (hasString(formatArgs, fn)) {
						bound.push(fn);
					}
					j = j + 1;
				}
				var pattern = if (bound.length == o.args.length) {
					bound.join(", ");
				} else if (bound.length == 0) {
					"..";
				} else {
					bound.join(", ") + ", ..";
				};
				lines.push("            " + enumName + "::" + variantName + " { " + pattern + " } => {");
				var call = formatArgs.length == 0
					? "write!(formatter, " + format + ")"
					: "write!(formatter, " + format + ", " + formatArgs.join(", ") + ")";
				lines.push("                " + call);
				lines.push("            }");
			}
			i = i + 1;
		}
		if (growth != null) {
			i = 0;
			while (i < growth.length) {
				lines.push("            " + enumName + "::" + growth[i].variant + '(inner) => write!(formatter, "{:?}", inner),');
				i = i + 1;
			}
		}
		lines.push("        }");
		lines.push("    }");
		lines.push("}\n");

		lines.push("impl std::error::Error for " + enumName + " {}");

		var clsModule = classModuleOf(cls);
		if (clsModule == "std.FsException") {
			RustEmissionState.addUniqueString(state.shimsUsed, "std.Fs");
			var hostError = "crate::runtime::fs::FsError";
			var hostKind = "crate::runtime::fs::FsErrorKind";
			var kinds = ["NotFound", "PermissionDenied", "NotDirectory", "IsDirectory", "AlreadyExists", "InvalidInput", "Unavailable", "Other"];
			lines.push("");
			lines.push("impl From<" + hostError + "> for " + enumName + " {");
			lines.push("    fn from(error: " + hostError + ") -> Self {");
			lines.push("        match error.kind {");
			i = 0;
			while (i < kinds.length) {
				var kind = kinds[i];
				var opt = optionNamed(options, kind);
				if (opt != null) {
					var flds:Array<String> = [];
					var j = 0;
					while (j < opt.args.length) {
						var sn = RustImports.toSnakeCase(opt.args[j].name);
						flds.push(sn + ": error." + sn);
						j = j + 1;
					}
					lines.push("            " + hostKind + "::" + kind + " => " + enumName + "::" + RustImports.toUpperCamelCase(opt.name) + " { " + flds.join(", ") + " },");
				}
				i = i + 1;
			}
			lines.push("        }");
			lines.push("    }");
			lines.push("}");
		}

		// Rethrown exception class wrapper struct.
		if (hasString(state.exceptionClassRefs, clsModule + "::" + cls.name) && cls.ctor != null) {
			var ctorFn = funcOfField(cls.ctor);
			if (ctorFn != null && ctorFn.args.length == 1) {
				var ctorArg = ctorFn.args[0];
				var fieldName = RustImports.toSnakeCase(ctorArg.name);
				var fieldTypeText = types.of(ctorArg.ty);
				lines.push("");
				lines.push("#[derive(Debug, Clone, PartialEq)]");
				lines.push("pub struct " + cls.name + " {");
				lines.push("    pub " + fieldName + ": " + fieldTypeText + ",");
				lines.push("}");
				lines.push("impl " + cls.name + " {");
				lines.push("    pub fn new(" + fieldName + ": " + fieldTypeText + ") -> Self {");
				lines.push("        " + cls.name + " { " + fieldName + " }");
				lines.push("    }");
				lines.push("}");
				lines.push("impl std::fmt::Display for " + cls.name + " {");
				lines.push("    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {");
				lines.push('        write!(formatter, "{}", self.' + fieldName + ")");
				lines.push("    }");
				lines.push("}");
			}
		}

		return lines.join("\n");
	}

	function findMessageCase(table:Array<MessageCaseEntry>, key:String):Null<MessageCaseEntry> {
		var i = 0;
		while (i < table.length) {
			if (table[i].key == key) {
				return table[i];
			}
			i = i + 1;
		}
		return null;
	}

	function setMessageCase(table:Array<MessageCaseEntry>, key:String, format:String, args:Array<String>):Void {
		var existing = findMessageCase(table, key);
		if (existing != null) {
			existing.format = format;
			existing.args = args;
			return;
		}
		table.push({key: key, format: format, args: args});
	}

	function collectMessageCases(e:IrExpr, options:Array<IrEnumCtor>, out:Array<MessageCaseEntry>):Void {
		var stripped = unwrapReturn(stripParensAndMeta(e));
		switch (stripped.kind) {
			case EBlock(stmts):
				if (stmts.length > 0) {
					collectMessageCases(stmts[stmts.length - 1], options, out);
				}
			case ESwitch(_, cases, defaultBody, _):
				var i = 0;
				while (i < cases.length) {
					var c = cases[i];
					var fmt = renderDisplayFormat(c.body);
					var j = 0;
					while (j < c.values.length) {
						var ctorName = caseConstructorName(c.values[j], options);
						if (ctorName != null) {
							setMessageCase(out, ctorName, fmt.format, fmt.args);
						}
						j = j + 1;
					}
					i = i + 1;
				}
				if (defaultBody != null) {
					collectMessageCases(defaultBody, options, out);
				}
			default:
		}
	}

	function renderDisplayFormat(e:IrExpr):{format:String, args:Array<String>} {
		var parts:Array<String> = [];
		var args:Array<String> = [];
		flattenMessageParts(unwrapReturn(stripParensAndMeta(e)), parts, args);
		return {format: '"' + parts.join("") + '"', args: args};
	}

	function flattenMessageParts(e:IrExpr, parts:Array<String>, args:Array<String>):Void {
		var stripped = stripParensAndMeta(e);
		switch (stripped.kind) {
			case EConst(ICString(s)):
				parts.push(escapeRustString(s));
			case EBinOp(BOAdd, left, right):
				flattenMessageParts(left, parts, args);
				flattenMessageParts(right, parts, args);
			case ELocal(v):
				parts.push(rustDisplayFormatForType(v.ty));
				args.push(RustImports.toSnakeCase(v.name));
			default:
				parts.push(rustDisplayFormatForType(stripped.ty));
				args.push(rawExpression(stripped));
		}
	}

	function rustDisplayFormatForType(t:IrType):String {
		return switch (view.follow(t)) {
			case TString | TInt(_) | TFloat(_) | TBool: "{}";
			default: "{:?}";
		};
	}

	static function exceptionFallbackFormat(args:Array<IrVar>):String {
		var parts:Array<String> = [];
		var i = 0;
		while (i < args.length) {
			parts.push("{}");
			i = i + 1;
		}
		return '"' + parts.join(", ") + '"';
	}

	static function optionNamed(options:Array<IrEnumCtor>, name:String):Null<IrEnumCtor> {
		var i = 0;
		while (i < options.length) {
			if (options[i].name == name) {
				return options[i];
			}
			i = i + 1;
		}
		return null;
	}

	static function caseConstructorName(value:IrExpr, options:Array<IrEnumCtor>):Null<String> {
		return switch (stripParensAndMeta(value).kind) {
			case EField(_, name, _):
				optionNamed(options, name) != null ? name : null;
			case ECall(callee, _):
				caseConstructorName(callee, options);
			default:
				null;
		};
	}

	static function unwrapReturn(e:IrExpr):IrExpr {
		return switch (e.kind) {
			case EReturn(inner):
				inner != null ? inner : e;
			default: e;
		};
	}

	// ------------------------------------------------------------------
	// Ownership, handle ABI & extension receiver queries
	// ------------------------------------------------------------------

	public function isMutableRefParamType(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (view.follow(t)) {
			case TClass(fullName, _):
				var cls = view.getClass(fullName);
				if (cls != null && isInterfaceClass(cls)) {
					return false;
				}
				fullName != "Array" && fullName != "String" && fullName != "StringBuf" && fullName != "haxe.io.Bytes";
			case TAnon(_, _):
				true;
			default:
				false;
		};
	}

	public function isPlainClassHandleOrNull(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (view.follow(t)) {
			case TNull(inner): isPlainClassHandle(inner);
			default: isPlainClassHandle(t);
		};
	}

	public function isPlainClassHandle(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (view.follow(t)) {
			case TClass(fullName, _):
				var cls = view.getClass(fullName);
				cls != null && usesHandleIdentity(cls);
			default:
				false;
		};
	}

	public function isPlainClassHandleClass(cls:IrClassDecl):Bool {
		return isHandleAbiEligible(cls) && !implementsSharedInterface(cls);
	}

	public function isHandleAbiEligible(cls:IrClassDecl):Bool {
		var module = classModuleOf(cls);
		return !isInterfaceClass(cls)
			&& !isDataClass(cls)
			&& !isExceptionSubclass(cls)
			&& module.indexOf("haxe.") != 0
			&& module.indexOf("std.") != 0
			&& module.indexOf("registry.") != 0
			&& module.indexOf("runtime.") != 0
			&& cls.name != "Array"
			&& cls.name != "String"
			&& cls.name != "StringBuf"
			&& cls.fullName != "haxe.io.Bytes";
	}

	public function isTraitAdapterClass(cls:IrClassDecl):Bool {
		return hasString(state.escapingHandleClassKeys, classModuleOf(cls) + "::" + cls.name);
	}

	public function isTraitAdapterType(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (view.follow(t)) {
			case TClass(fullName, _):
				var cls = view.getClass(fullName);
				cls != null && isTraitAdapterClass(cls);
			default:
				false;
		};
	}

	public function usesHandleIdentityByName(fullName:String):Bool {
		var i = 0;
		while (i < handleIdentityByNameCache.length) {
			if (handleIdentityByNameCache[i].key == fullName) {
				return handleIdentityByNameCache[i].value;
			}
			i = i + 1;
		}
		var cls = view.getClass(fullName);
		var result = cls != null && usesHandleIdentity(cls);
		handleIdentityByNameCache.push({key: fullName, value: result});
		return result;
	}

	public function usesHandleIdentity(cls:IrClassDecl):Bool {
		if (isInterfaceClass(cls)) {
			return false;
		}
		if (isPlainClassHandleClass(cls)) {
			return true;
		}
		return isHandleAbiEligible(cls) && isTraitAdapterClass(cls);
	}

	public function implementsSharedInterface(cls:IrClassDecl):Bool {
		var i = 0;
		while (i < cls.interfaces.length) {
			var iface = classOfType(cls.interfaces[i]);
			if (iface != null && isSharedInterface(iface)) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	public function isSharedImplementorHandleType(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (view.follow(t)) {
			case TClass(fullName, _):
				var cls = view.getClass(fullName);
				cls != null && !isInterfaceClass(cls) && implementsSharedInterface(cls);
			default:
				false;
		};
	}

	public static function isPlainClassHandleStaticType(typeStr:String):Bool {
		return typeStr.indexOf("Rc<RefCell") >= 0 || typeStr.indexOf("Arc<Mutex") >= 0;
	}

	public static function isPlainClassHandleContainerStaticType(typeStr:String):Bool {
		return typeStr.indexOf("Vec<") == 0 || typeStr.indexOf("HashMap<") == 0;
	}

	public function isHandleBackedStaticField(field:Null<IrField>, typeStr:String):Bool {
		if (isPlainClassHandleStaticType(typeStr)) {
			return true;
		}
		if (field != null && valueHoldsHandle(field.ty)) {
			return true;
		}
		return false;
	}

	public static function isNullBackedPlainClassStatic(field:IrField, typeStr:String):Bool {
		return switch (field.kind) {
			case IFKMethod(_): false;
			case IFKVar(_, _): isNullInit(field.init) && isPlainClassHandleStaticType(typeStr);
		};
	}

	public static function isNonSendStaticType(typeStr:String):Bool {
		return typeStr.indexOf("Rc<dyn") >= 0 || typeStr.indexOf("Box<dyn") >= 0;
	}

	public function usesLazyLockStatic(cls:IrClassDecl, field:IrField):Bool {
		var init = field.init;
		if (field.isFinal && isNonEmptyArrayLiteral(init) && !isIntLiteralArray(init)) {
			return true;
		}
		if (isConstructionExpr(init)) {
			return true;
		}
		return false;
	}

	public function isThreadSafeSharedStatic(cls:IrClassDecl, v:IrField):Bool {
		var init = v.init;
		if (init == null) {
			return !v.isFinal;
		}
		var typeStr = types.of(v.ty);
		var directIntArray = v.isFinal && isNonEmptyArrayLiteral(init) && isIntLiteralArray(init);
		var handleBacked = isHandleBackedStaticField(v, typeStr);
		var nonSend = !handleBacked && isNonSendStaticType(typeStr);
		var stringTable = stringLiteralArray(init);
		var compressEnabled = ctx.definedValue("rust_static_table_compress") != "none";
		var compressedTable = compressEnabled && stringTable != null && stringTable.length > 256 && typeStr == "Vec<UString>";
		var lazyBacked = !handleBacked && !nonSend && !directIntArray && (compressedTable || usesLazyLockStatic(cls, v));
		return RustStaticRealization.modeOf(handleBacked, nonSend, lazyBacked, directIntArray) == ThreadSafeShared;
	}

	public function staticFieldReadExpr(cls:IrClassDecl, v:IrField, staticName:String, forMutReceiver:Bool = false):String {
		var init = v.init;
		if (init == null) {
			if (forMutReceiver) {
				return staticName + ".lock().unwrap_or_else(|e| e.into_inner())";
			}
			return "({ let __g = " + staticName + ".lock().unwrap_or_else(|e| e.into_inner()).clone(); __g })";
		}
		var typeStr = types.of(v.ty);
		var directIntArray = v.isFinal && isNonEmptyArrayLiteral(init) && isIntLiteralArray(init);
		var handleBacked = isHandleBackedStaticField(v, typeStr);
		var nonSend = !handleBacked && isNonSendStaticType(typeStr);
		var stringTable = stringLiteralArray(init);
		var compressEnabled = ctx.definedValue("rust_static_table_compress") != "none";
		var compressedTable = compressEnabled && stringTable != null && stringTable.length > 256 && typeStr == "Vec<UString>";
		var lazyBacked = !handleBacked && !nonSend && !directIntArray && (compressedTable || usesLazyLockStatic(cls, v));
		var mode = RustStaticRealization.modeOf(handleBacked, nonSend, lazyBacked, directIntArray);
		return switch (mode) {
			case ImmutableLazy:
				if (directIntArray) {
					staticName + ".to_vec()";
				} else {
					"(*" + staticName + ").clone()";
				}
			case ThreadAffine:
				if (handleBacked && v.isFinal) {
					staticName + ".with(|__ta| __ta.clone())";
				} else {
					staticName + ".with(|__ta| __ta.borrow().clone())";
				}
			case ThreadSafeShared:
				if (forMutReceiver) {
					staticName + ".lock().unwrap_or_else(|e| e.into_inner())";
				} else {
					"({ let __g = " + staticName + ".lock().unwrap_or_else(|e| e.into_inner()).clone(); __g })";
				}
		};
	}

	public function valueHoldsHandle(t:Null<IrType>):Bool {
		return valueHoldsHandleDepth(t, []);
	}

	function valueHoldsHandleDepth(t:Null<IrType>, seen:Array<String>):Bool {
		if (t == null) {
			return false;
		}
		return switch (view.follow(t)) {
			case TInterface(fullName, params):
				var iface = view.getClass(fullName);
				if (iface != null && isSharedInterface(iface)) {
					false;
				} else {
					true;
				}
			case TClass(fullName, params):
				var cls = view.getClass(fullName);
				if (cls != null && (usesHandleIdentity(cls) || (isInterfaceClass(cls) && !isSharedInterface(cls)))) {
					return true;
				}
				if (hasString(seen, fullName)) {
					return false;
				}
				var nextSeen = seen.concat([fullName]);
				if (anyParamHoldsHandle(params, nextSeen)) {
					return true;
				}
				cls != null && classMembersHoldHandle(cls, nextSeen);
			case TEnum(fullName, params):
				if (hasString(seen, fullName)) {
					return false;
				}
				var nextSeen = seen.concat([fullName]);
				if (anyParamHoldsHandle(params, nextSeen)) {
					return true;
				}
				var en = view.getEnum(fullName);
				en != null && enumPayloadsHoldHandle(en, nextSeen);
			case TNull(inner):
				valueHoldsHandleDepth(inner, seen);
			case TTypedef(_, fullName, params, target):
				if (hasString(seen, fullName)) {
					return false;
				}
				var nextSeen = seen.concat([fullName]);
				anyParamHoldsHandle(params, nextSeen) || valueHoldsHandleDepth(target, nextSeen);
			case TAnon(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (valueHoldsHandleDepth(fields[i].ty, seen)) {
						return true;
					}
					i = i + 1;
				}
				false;
			case TAbstract(_, params, underlying):
				anyParamHoldsHandle(params, seen) || valueHoldsHandleDepth(underlying, seen);
			default:
				false;
		};
	}

	function anyParamHoldsHandle(params:Array<IrType>, seen:Array<String>):Bool {
		var i = 0;
		while (i < params.length) {
			if (valueHoldsHandleDepth(params[i], seen)) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	function classMembersHoldHandle(cls:IrClassDecl, seen:Array<String>):Bool {
		var i = 0;
		while (i < cls.fields.length) {
			var f = cls.fields[i];
			if (funcOfField(f) == null && valueHoldsHandleDepth(f.ty, seen)) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	function enumPayloadsHoldHandle(en:IrEnumDecl, seen:Array<String>):Bool {
		var i = 0;
		while (i < en.ctors.length) {
			var args = en.ctors[i].args;
			var j = 0;
			while (j < args.length) {
				if (valueHoldsHandleDepth(args[j].ty, seen)) {
					return true;
				}
				j = j + 1;
			}
			i = i + 1;
		}
		return false;
	}

	public function isNullArrayParamType(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (view.follow(t)) {
			case TNull(inner): ownership != null && ownership.isArrayParamType(inner);
			default: false;
		};
	}

	public static function optVecRefTypeName(pType:String):String {
		if (StringTools.startsWith(pType, "Option<Vec<")) {
			return "Option<&[" + pType.substr("Option<Vec<".length, pType.length - "Option<Vec<".length - 2) + "]>";
		}
		if (StringTools.startsWith(pType, "Option<SharedSlice<")) {
			return "Option<&[" + pType.substr("Option<SharedSlice<".length, pType.length - "Option<SharedSlice<".length - 2) + "]>";
		}
		return pType;
	}

	public function isStructRefCandidateType(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (view.follow(t)) {
			case TClass(fullName, _):
				var cls = view.getClass(fullName);
				cls != null
					&& !isInterfaceClass(cls)
					&& isDataClass(cls)
					&& fullName != "Array"
					&& fullName != "String"
					&& fullName != "StringBuf"
					&& fullName != "haxe.io.Bytes";
			case TTypedef(_, _, _, target):
				switch (view.follow(target)) {
					case TAnon(_, _): true;
					default: false;
				}
			default:
				false;
		};
	}

	public function isVirtualOrInterfaceMethod(cls:IrClassDecl, cf:IrField, isStatic:Bool):Bool {
		if (isStatic) {
			return false;
		}
		if (isInterfaceClass(cls)) {
			return true;
		}
		if (cf.isOverride) {
			return true;
		}
		var i = 0;
		while (i < cls.interfaces.length) {
			var iface = classOfType(cls.interfaces[i]);
			if (iface != null && interfaceHasMember(iface, cf.name)) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	public function isCrateOwnedReceiver(ownerModule:String, t:Null<IrType>):Bool {
		var rMod = receiverModuleOf(t);
		return rMod != null && rMod == ownerModule && !isForeignReceiverModule(rMod);
	}

	function receiverModuleOf(t:Null<IrType>):Null<String> {
		if (t == null) {
			return null;
		}
		return switch (view.follow(t)) {
			case TClass(fullName, _): moduleOfFullName(fullName);
			case TEnum(fullName, _): moduleOfFullName(fullName);
			case TTypedef(_, fullName, _, _): moduleOfFullName(fullName);
			case TAbstract(fullName, _, _): moduleOfFullName(fullName);
			default: null;
		};
	}

	static function isForeignReceiverModule(module:String):Bool {
		return module == "" || module == "Array" || module == "String" || module == "StdTypes"
			|| module.indexOf("haxe.") == 0 || module.indexOf("std.") == 0;
	}

	public function receiverSupportsInherentImpl(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (view.follow(t)) {
			case TClass(fullName, _):
				var cls = view.getClass(fullName);
				cls != null && !isInterfaceClass(cls) && !isForeignReceiverModule(classModuleOf(cls));
			case TEnum(fullName, _):
				!isForeignReceiverModule(moduleOfFullName(fullName));
			default:
				false;
		};
	}

	public function receiverClaimKey(t:Null<IrType>):Null<String> {
		if (t == null) {
			return null;
		}
		return switch (view.follow(t)) {
			case TClass(fullName, _): fullName;
			case TEnum(fullName, _): fullName;
			case TTypedef(_, fullName, _, _): fullName;
			case TAbstract(fullName, _, _): fullName;
			default: null;
		};
	}

	public function usesFreeFunctionForm(ownerModule:String, field:IrField, firstArgType:Null<IrType>):Bool {
		if (isTopLevelExtracted(field)) {
			return true;
		}
		if (firstArgType == null) {
			return false;
		}
		if (!isCrateOwnedReceiver(ownerModule, firstArgType)) {
			return true;
		}
		if (!receiverSupportsInherentImpl(firstArgType)) {
			return true;
		}
		var claimKey = receiverClaimKey(firstArgType);
		if (claimKey != null && state.extensionNameIsContested(claimKey, field.name)) {
			return true;
		}
		return false;
	}

	public function freeFormFunctionName(cls:IrClassDecl, field:IrField, firstArgType:Null<IrType>):String {
		var base = RustImports.toSnakeCase(field.name);
		var claimKey = receiverClaimKey(firstArgType);
		if (claimKey != null && state.extensionNameIsContested(claimKey, field.name)) {
			return RustImports.toSnakeCase(RustImports.emittedTypeName(cls.name) + "_" + field.name);
		}
		return base;
	}

	public static function usesUnqualifiedCodecStaticName(cls:IrClassDecl):Bool {
		var module = classModuleOf(cls);
		return module.indexOf("codec.") == 0 || hasMeta(cls.meta, ":unqualifiedStatic");
	}

	// ------------------------------------------------------------------
	// Static declarations & static realization enforcement
	// ------------------------------------------------------------------

	function renderRustDataTable(cls:IrClassDecl, field:IrField, elems:Array<Int>):String {
		var name = usesUnqualifiedCodecStaticName(cls)
			? RustImports.toScreamingSnakeCase(field.name)
			: RustImports.toScreamingSnakeCase(cls.name + "_" + field.name);
		var parts:Array<String> = [];
		var i = 0;
		while (i < elems.length) {
			parts.push(Std.string(elems[i]));
			i = i + 1;
		}
		return fieldVis(field) + "static " + name + ": [i32; " + elems.length + "] = [" + parts.join(", ") + "];";
	}

	function isFunctionType(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (view.follow(t)) {
			case TFn(_, _): true;
			default: false;
		};
	}

	function isStaticFunctionField(v:IrField):Bool {
		return v.isStatic && funcOfField(v) == null && isFunctionType(v.ty);
	}

	function staticFunctionDecl(cls:IrClassDecl, v:IrField):Array<String> {
		if (!isStaticFunctionField(v) || v.init == null) {
			return [];
		}
		if (staticFnInitCaptures(v.init)) {
			ctx.error("static function fields accept capture-free initializers only: " + cls.fullName + "." + v.name, v.span);
			return [];
		}
		var vis = fieldVis(v);
		var name = RustImports.toScreamingSnakeCase(cls.name + "_" + v.name);
		var fnType = types.staticFunctionOf(v.ty);
		imports.require("std::sync::LazyLock");
		return [
			vis + "static " + name + ": LazyLock<" + fnType + "> = LazyLock::new(|| " + rawExpression(v.init) + ");"
		];
	}

	function staticFnInitCaptures(init:IrExpr):Bool {
		var node = stripParensAndMeta(init);
		return switch (node.kind) {
			case EFunction(fn):
				if (fn.body == null) {
					return false;
				}
				var boundIds:Array<Int> = [];
				for (a in fn.args) {
					boundIds.push(a.id);
				}
				exprCapturesState(fn.body, boundIds);
			case _:
				false;
		};
	}

	function exprCapturesState(e:Null<IrExpr>, boundIds:Array<Int>):Bool {
		if (e == null) {
			return false;
		}
		var node = stripParensAndMeta(e);
		switch (node.kind) {
			case ELocal(v):
				return boundIds.indexOf(v.id) < 0;
			case EField(target, fieldName, true):
				var tNode = stripParensAndMeta(target);
				var clsName = switch (tNode.kind) {
					case ETypeExpr(n): n;
					case _: null;
				};
				if (clsName != null) {
					var sCls = view.symtab.findClass(clsName);
					if (sCls != null) {
						var sf = PolicyQueries.findStaticField(sCls, fieldName);
						if (sf != null && funcOfField(sf) == null && !sf.isFinal) {
							return true;
						}
					}
				}
				return false;
			case EVar(v, init):
				var bad = init != null && exprCapturesState(init, boundIds);
				boundIds.push(v.id);
				return bad;
			case EFunction(inner):
				var innerBound = boundIds.copy();
				for (a in inner.args) {
					innerBound.push(a.id);
				}
				return inner.body != null && exprCapturesState(inner.body, innerBound);
			case EBinOp(_, l, r):
				return exprCapturesState(l, boundIds) || exprCapturesState(r, boundIds);
			case EUnOp(_, _, op):
				return exprCapturesState(op, boundIds);
			case EField(t, _, false):
				return exprCapturesState(t, boundIds);
			case EArray(t, idx):
				return exprCapturesState(t, boundIds) || exprCapturesState(idx, boundIds);
			case ECall(callee, args):
				if (exprCapturesState(callee, boundIds)) return true;
				for (a in args) {
					if (exprCapturesState(a, boundIds)) return true;
				}
				return false;
			case ENew(_, _, args):
				for (a in args) {
					if (exprCapturesState(a, boundIds)) return true;
				}
				return false;
			case EBlock(stmts):
				for (s in stmts) {
					if (exprCapturesState(s, boundIds)) return true;
				}
				return false;
			case EIf(c, t, el):
				return exprCapturesState(c, boundIds) || exprCapturesState(t, boundIds) || (el != null && exprCapturesState(el, boundIds));
			case EWhile(c, b, _):
				return exprCapturesState(c, boundIds) || exprCapturesState(b, boundIds);
			case ERangeFor(iv, s, en, b):
				var bad = exprCapturesState(s, boundIds) || exprCapturesState(en, boundIds);
				var loopBound = boundIds.copy();
				loopBound.push(iv.id);
				return bad || exprCapturesState(b, loopBound);
			case ESwitch(subj, cases, def, _):
				if (exprCapturesState(subj, boundIds)) return true;
				for (c in cases) {
					for (cv in c.values) {
						if (exprCapturesState(cv, boundIds)) return true;
					}
					if (exprCapturesState(c.body, boundIds)) return true;
				}
				return def != null && exprCapturesState(def, boundIds);
			case ETry(b, catches):
				if (exprCapturesState(b, boundIds)) return true;
				for (ct in catches) {
					var cBound = boundIds.copy();
					cBound.push(ct.local.id);
					if (exprCapturesState(ct.body, cBound)) return true;
				}
				return false;
			case EReturn(v):
				return v != null && exprCapturesState(v, boundIds);
			case EThrow(v):
				return exprCapturesState(v, boundIds);
			case ECast(x, _, _):
				return exprCapturesState(x, boundIds);
			case EArrayDecl(els):
				for (el in els) {
					if (exprCapturesState(el, boundIds)) return true;
				}
				return false;
			case EObjectDecl(_, fields):
				for (f in fields) {
					if (exprCapturesState(f.expr, boundIds)) return true;
				}
				return false;
			case EEnumIndex(x):
				return exprCapturesState(x, boundIds);
			case EEnumParameter(x, _, _, _):
				return exprCapturesState(x, boundIds);
			case EMeta(_, x):
				return exprCapturesState(x, boundIds);
			case EConst(_) | ETypeExpr(_) | EBreak | EContinue:
				return false;
		}
		return false;
	}

	function topLevelConstDecl(cls:IrClassDecl, v:IrField):String {
		if (!isConstVar(v) || v.init == null) {
			ctx.error("top-level extracted static field must be a const value with initializer: " + cls.name + "." + v.name, v.span);
			return "";
		}
		var vis = fieldVis(v);
		var name = RustImports.toScreamingSnakeCase(v.name);
		if (isStringType(v.ty)) {
			imports.requireType("runtime.UString", "UStr");
			var s = switch (stripParensAndMeta(v.init).kind) {
				case EConst(ICString(str)): str;
				default: "";
			};
			return vis + "const " + name + ": &UStr = " + u16ConstLiteral(s) + ";";
		}
		var typeStr = types.of(v.ty);
		return vis + "const " + name + ": " + typeStr + " = " + constValFloatInit(v.init, v.ty) + ";";
	}

	function isReadOnlyArrayFieldType(t:IrType):Bool {
		return switch (view.follow(t)) {
			case TClass(fullName, _): fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray";
			case TAbstract(fullName, _, _): fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray";
			case _: false;
		};
	}

	static function isScalarConstLiteralExpr(e:IrExpr):Bool {
		return switch (stripParensAndMeta(e).kind) {
			case EConst(ICInt(_) | ICFloat(_) | ICBool(_)): true;
			case EUnOp(UONeg, false, inner):
				switch (stripParensAndMeta(inner).kind) {
					case EConst(ICInt(_) | ICFloat(_)): true;
					case _: false;
				}
			case _: false;
		};
	}

	public function isRustConstSafeStaticVar(v:IrField):Bool {
		if (v.init == null) {
			return false;
		}
		if (!isConstVar(v) && !(v.isInline && isScalarConstLiteralExpr(v.init))) {
			return false;
		}
		if (isConstructionExpr(v.init)) {
			return false;
		}
		if (isArrayDeclExpr(v.init)) {
			if (!isReadOnlyArrayFieldType(v.ty)) {
				return false;
			}
			switch (stripParensAndMeta(v.init).kind) {
				case EArrayDecl(vals):
					for (el in vals) {
						switch (stripParensAndMeta(el).kind) {
							case EConst(ICString(_)):
								return false;
							case _:
						}
						if (isStringType(el.ty)) {
							return false;
						}
					}
				case _:
			}
			var roElem = arrayElementTypeOf(v.ty);
			if (roElem != null && isStringType(roElem)) {
				return false;
			}
		}
		return switch (view.follow(v.ty)) {
			case TClass(fn, _) if (fn == "Array" || fn == "Map" || fn == "EReg"): false;
			default: true;
		};
	}

	function staticVarDecl(cls:IrClassDecl, v:IrField):Array<String> {
		if (isStaticFunctionField(v) || isTopLevelExtracted(v) || isDataTableField(v)) {
			return [];
		}
		if (v.isStatic && isRustConstSafeStaticVar(v) && v.init != null) {
			var vis = fieldVis(v);
			var name = RustImports.toScreamingSnakeCase(cls.name + "_" + v.name);
			if (isStringType(v.ty)) {
				imports.requireType("runtime.UString", "UStr");
				var s = switch (stripParensAndMeta(v.init).kind) {
					case EConst(ICString(str)): str;
					default: "";
				};
				return ["    " + vis + "const " + name + ": &UStr = " + u16ConstLiteral(s) + ";"];
			}
			if (isArrayDeclExpr(v.init) && isReadOnlyArrayFieldType(v.ty)) {
				var elemTy = arrayElementTypeOf(v.ty);
				var elemTypeStr = elemTy != null ? types.of(elemTy) : "i32";
				var elems = switch (stripParensAndMeta(v.init).kind) {
					case EArrayDecl(vals):
						var parts:Array<String> = [];
						for (el in vals) {
							parts.push(rawExpression(el));
						}
						parts.join(", ");
					default: "";
				};
				return ["    " + vis + "const " + name + ": &[" + elemTypeStr + "] = &[" + elems + "];"];
			}
			var typeStr = types.of(v.ty);
			return ["    " + vis + "const " + name + ": " + typeStr + " = " + constValFloatInit(v.init, v.ty) + ";"];
		}
		return [];
	}

	function moduleStaticVarDecl(cls:IrClassDecl, v:IrField):Array<String> {
		if (isStaticFunctionField(v) || !v.isStatic || isDataTableField(v) || isRustConstSafeStaticVar(v) || isTopLevelExtracted(v)) {
			return [];
		}
		if (funcOfField(v) != null) {
			return [];
		}
		var init = v.init;
		if (init == null) {
			ctx.error(
				"static var " + cls.name + "." + v.name
					+ " has no initializer; declare it with an explicit initializer (for example = null or = [])",
				v.span
			);
			return [];
		}
		if (isNullInit(init) && isContainerSourceType(v.ty)) {
			ctx.error(
				"static var " + cls.name + "." + v.name
					+ " is a container static initialized with null; initialize it with an array literal (for example = [])",
				v.span
			);
			return [];
		}

		var vis = fieldVis(v);
		var typeStr = types.of(v.ty);
		var name = RustImports.toScreamingSnakeCase(cls.name + "_" + v.name);
		var directIntArray = v.isFinal && isNonEmptyArrayLiteral(init) && isIntLiteralArray(init);
		var handleBacked = isHandleBackedStaticField(v, typeStr);
		var nonSend = !handleBacked && isNonSendStaticType(typeStr);

		var stringTable = stringLiteralArray(init);
		var compressEnabled = ctx.definedValue("rust_static_table_compress") != "none";
		var compressedTable = compressEnabled && stringTable != null && stringTable.length > 256 && typeStr == "Vec<UString>";
		var lazyBacked = !handleBacked && !nonSend && !directIntArray && (compressedTable || usesLazyLockStatic(cls, v));

		var mode = RustStaticRealization.modeOf(handleBacked, nonSend, lazyBacked, directIntArray);
		var label = cls.name + "." + v.name;
		RustStaticRealization.checkHarness(mode, label, ctx, v.span);

		return switch (mode) {
			case ImmutableLazy:
				if (directIntArray) {
					var elemTy = arrayElementTypeOf(v.ty);
					var elemTypeStr = elemTy != null ? types.of(elemTy) : "i32";
					var count = switch (stripParensAndMeta(init).kind) {
						case EArrayDecl(vals): vals.length;
						default: 0;
					};
					var item = vis + "static " + name + ": [" + elemTypeStr + "; " + count + "] = " + rawArrayLiteral(init) + ";";
					RustStaticRealization.verifyItem(mode, item, label, ctx, v.span);
					[item];
				} else if (compressedTable && stringTable != null && isJoinableStringTable(stringTable)) {
					imports.require("std::sync::LazyLock");
					imports.requireType("runtime.UString", "UString");
					var data = stringTable.join("|");
					var item = vis + "static " + name + ": LazyLock<" + typeStr + "> = LazyLock::new(|| { const __DATA: &str = \""
						+ data + "\"; __DATA.split('|').map(|__s| UString::from(__s).to_ustring()).collect() });";
					RustStaticRealization.verifyItem(mode, item, label, ctx, v.span);
					[item];
				} else {
					imports.require("std::sync::LazyLock");
					var rawInit = rawExpression(init);
					var isFloatStatic = typeStr == "f64" || typeStr == "f32" || StringTools.endsWith(typeStr, "Float");
					if (isFloatStatic && ~/^-?[0-9]+$/.match(rawInit)) {
						rawInit = rawInit + ".0";
					}
					var wrappedInit = (StringTools.startsWith(typeStr, "SharedSlice<") && !StringTools.startsWith(rawInit, "SharedSlice::"))
						? "SharedSlice::from_vec(" + rawInit + ")"
						: rawInit;
					var item = vis + "static " + name + ": LazyLock<" + typeStr + "> = LazyLock::new(|| " + wrappedInit + ");";
					RustStaticRealization.verifyItem(mode, item, label, ctx, v.span);
					[item];
				}
			case ThreadAffine:
				imports.require("std::cell::RefCell");
				if (handleBacked) {
					var nullBacked = isNullBackedPlainClassStatic(v, typeStr);
					var slotType = (nullBacked && !StringTools.startsWith(typeStr, "Option<")) ? "Option<" + typeStr + ">" : typeStr;
					var transitiveHandle = !isPlainClassHandleStaticType(typeStr) && valueHoldsHandle(v.ty);
					var item = !v.isFinal
						? "thread_local! {\n    " + vis + "static " + name + ": RefCell<" + slotType + "> = RefCell::new(" + rawExpression(init) + ");\n}"
						: "thread_local! {\n    " + vis + "static " + name + ": " + slotType + " = " + rawExpression(init) + ";\n}";
					RustStaticRealization.verifyItem(mode, item, label, ctx, v.span, transitiveHandle);
					[item];
				} else {
					var item = "thread_local! {\n    " + vis + "static " + name + ": RefCell<" + typeStr + "> = RefCell::new(" + rawExpression(init) + ");\n}";
					RustStaticRealization.verifyItem(mode, item, label, ctx, v.span);
					[item];
				}
			case ThreadSafeShared:
				imports.require("std::sync::Mutex");
				var initText = rawExpression(init);
				var isFloatMutex = typeStr == "f64" || typeStr == "f32" || StringTools.endsWith(typeStr, "Float");
				if (isFloatMutex && ~/^-?[0-9]+$/.match(initText)) {
					initText = initText + ".0";
				}
				if (StringTools.startsWith(initText, "UString::from(")) {
					imports.require("std::sync::LazyLock");
					var item = vis + "static " + name + ": LazyLock<Mutex<" + typeStr + ">> = LazyLock::new(|| Mutex::new(" + initText + "));";
					RustStaticRealization.verifyItem(mode, item, label, ctx, v.span);
					[item];
				} else {
					var item = vis + "static " + name + ": Mutex<" + typeStr + "> = Mutex::new(" + initText + ");";
					RustStaticRealization.verifyItem(mode, item, label, ctx, v.span);
					[item];
				}
		};
	}

	static function isJoinableStringTable(values:Array<String>):Bool {
		var i = 0;
		while (i < values.length) {
			var v = values[i];
			if (v.indexOf("|") >= 0 || v.indexOf('"') >= 0 || v.indexOf("\\") >= 0) {
				return false;
			}
			var j = 0;
			while (j < v.length) {
				var code = v.charCodeAt(j);
				if (code == null || code < 0x20 || code == 0x7F) {
					return false;
				}
				j = j + 1;
			}
			i = i + 1;
		}
		return true;
	}

	// ------------------------------------------------------------------
	// Instance field & method declarations
	// ------------------------------------------------------------------

	function borrowedByteFields(instanceFuncs:Array<IrField>):Array<String> {
		var names:Array<String> = [];
		var i = 0;
		while (i < instanceFuncs.length) {
			var f = instanceFuncs[i];
			var fn = funcOfField(f);
			if (f.name == "new" && fn != null) {
				var j = 0;
				while (j < fn.args.length) {
					if (isBytesType(fn.args[j].ty)) {
						RustEmissionState.addUniqueString(names, fn.args[j].name);
					}
					j = j + 1;
				}
			}
			i = i + 1;
		}
		return names;
	}

	function classHasLifetime(instanceVars:Array<IrField>, borrowedBytes:Array<String>):Bool {
		var i = 0;
		while (i < instanceVars.length) {
			if (isBytesType(instanceVars[i].ty) && hasString(borrowedBytes, instanceVars[i].name)) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	function isBytesType(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (view.follow(t)) {
			case TClass(fullName, _): fullName == "haxe.io.Bytes";
			case TTypedef(_, fullName, _, _): fullName == "haxe.io.Bytes";
			default: false;
		};
	}

	function isStringType(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (view.follow(t)) {
			case TString: true;
			case TClass(fullName, _): fullName == "String";
			default: false;
		};
	}

	function unusedMarkerParams(cls:IrClassDecl, instanceVars:Array<IrField>):Array<String> {
		var unused:Array<String> = [];
		var i = 0;
		while (i < cls.typeParams.length) {
			var pName = cls.typeParams[i].name;
			var mentioned = false;
			var j = 0;
			while (j < instanceVars.length) {
				if (typeMentionsParamName(instanceVars[j].ty, pName)) {
					mentioned = true;
					break;
				}
				j = j + 1;
			}
			if (!mentioned) {
				unused.push(pName);
			}
			i = i + 1;
		}
		return unused;
	}

	function typeMentionsParamName(t:Null<IrType>, paramName:String):Bool {
		if (t == null) {
			return false;
		}
		return switch (t) {
			case TParam(info): info.name == paramName;
			case TNull(inner): typeMentionsParamName(inner, paramName);
			case TClass(_, params) | TInterface(_, params) | TEnum(_, params):
				var i = 0;
				while (i < params.length) {
					if (typeMentionsParamName(params[i], paramName)) return true;
					i = i + 1;
				}
				false;
			case TAbstract(_, params, underlying):
				var i = 0;
				while (i < params.length) {
					if (typeMentionsParamName(params[i], paramName)) return true;
					i = i + 1;
				}
				typeMentionsParamName(underlying, paramName);
			case TTypedef(_, _, params, target):
				var i = 0;
				while (i < params.length) {
					if (typeMentionsParamName(params[i], paramName)) return true;
					i = i + 1;
				}
				typeMentionsParamName(target, paramName);
			case TAnon(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (typeMentionsParamName(fields[i].ty, paramName)) return true;
					i = i + 1;
				}
				false;
			case TFn(args, ret):
				var i = 0;
				while (i < args.length) {
					if (typeMentionsParamName(args[i].ty, paramName)) return true;
					i = i + 1;
				}
				typeMentionsParamName(ret, paramName);
			case TTypeRef(target):
				typeMentionsParamName(target, paramName);
			default:
				false;
		};
	}

	function inheritedInstanceVars(cls:IrClassDecl):Array<IrField> {
		var result:Array<IrField> = [];
		var seenNames:Array<String> = [];
		var ownIdx = 0;
		while (ownIdx < cls.fields.length) {
			var f = cls.fields[ownIdx];
			if (funcOfField(f) == null && !f.isStatic) {
				seenNames.push(f.name);
			}
			ownIdx = ownIdx + 1;
		}
		var chain:Array<IrClassDecl> = [];
		var curSuper = cls.superClass;
		var depth = 0;
		while (curSuper != null && depth < 16) {
			var supCls:Null<IrClassDecl> = switch (view.follow(curSuper)) {
				case TClass(fullName, _): view.getClass(fullName);
				case _: null;
			};
			if (supCls == null) {
				break;
			}
			chain.push(supCls);
			curSuper = supCls.superClass;
			depth = depth + 1;
		}
		var ci = chain.length - 1;
		while (ci >= 0) {
			var sup = chain[ci];
			var fi = 0;
			while (fi < sup.fields.length) {
				var sf = sup.fields[fi];
				if (funcOfField(sf) == null && !sf.isStatic && !hasString(seenNames, sf.name)) {
					seenNames.push(sf.name);
					result.push(sf);
				}
				fi = fi + 1;
			}
			ci = ci - 1;
		}
		return result;
	}

	function instanceVarDecl(cls:IrClassDecl, field:IrField, hasLifetime:Bool, borrowedBytes:Array<String>):Array<String> {
		if (isGetterOnlyProperty(field)) {
			return [];
		}
		var snake = RustImports.toSnakeCase(field.name);
		var typeStr = if (isBytesType(field.ty)) {
			(hasLifetime && hasString(borrowedBytes, field.name)) ? "&'a [u8]" : "Vec<u8>";
		} else {
			types.recursiveClassField(field.ty, cls);
		};
		return ["    pub " + snake + ": " + typeStr + ","];
	}

	function staticFuncDecl(cls:IrClassDecl, f:IrField, firstArg:Int = 0, receiverMethod:Bool = false):Array<String> {
		var fn = funcOfField(f);
		if (fn == null) {
			return [];
		}
		if (exprHooks != null) {
			exprHooks.clearLocalState();
			var ai = 0;
			while (ai < fn.args.length) {
				var a = fn.args[ai];
				exprHooks.reserveName(a.name);
				exprHooks.setArgType(a.name, types.of(a.ty, true));
				ai = ai + 1;
			}
		}
		var module = classModuleOf(cls);
		var freeForm = fn.args.length > 0
			? usesFreeFunctionForm(module, f, fn.args[0].ty)
			: isTopLevelExtracted(f);
		var snakeName = RustImports.toSnakeCase(f.name);
		var isFallible = funcIsFallible(cls, f, fn);
		var errOwner = isFallible ? resolveErrorOwner(cls, f, fn) : null;
		if (isFallible && errOwner != null) {
			imports.requireType(errOwner.module, errOwner.name);
		}
		var argsList:Array<String> = [];
		var i = firstArg;
		while (i < fn.args.length) {
			var a = fn.args[i];
			var pType = types.of(a.ty, true);
			var own = ownership;
			var mutated = own != null && own.argIsMutated(fn.body, a.name);
			if (mutated) {
				if (StringTools.startsWith(pType, "&Vec<")) {
					pType = "&mut " + pType.substr(1);
				} else if (isMutableRefParamType(a.ty) && !StringTools.startsWith(pType, "Rc<RefCell<") && !StringTools.startsWith(pType, "Arc<Mutex<")) {
					pType = "&mut " + pType;
				}
			} else if (isNullArrayParamType(a.ty)
				&& (StringTools.startsWith(pType, "Option<Vec<") || StringTools.startsWith(pType, "Option<SharedSlice<"))
				&& pType.indexOf("DefineEntry") < 0
				&& own != null
				&& own.isReadOnlyNullArrayParam(cls, f, fn.body, a.name, true, false)) {
				pType = optVecRefTypeName(pType);
			} else if (RustOwnershipSummary.isReadOnlyArrayParamType(a.ty)
				&& StringTools.startsWith(pType, "&[")
				&& StringTools.endsWith(pType, "]")
				&& own != null
				&& own.isEscapingReadOnlyArrayParam(cls, f, fn.body, a.name, true, false)) {
				imports.requireType("std.ReadOnlyArray", "SharedSlice");
				pType = "SharedSlice<" + pType.substr(2, pType.length - 3) + ">";
			} else if (own != null
				&& own.isArrayParamType(a.ty)
				&& StringTools.startsWith(pType, "&Vec<")
				&& StringTools.endsWith(pType, ">")
				&& own.isReadOnlySliceArrayParam(cls, f, fn.body, a.name, true, false)) {
				pType = "&[" + pType.substr(5, pType.length - 6) + "]";
			} else if (isStructRefCandidateType(a.ty)
				&& !StringTools.startsWith(pType, "&")
				&& !StringTools.startsWith(pType, "Rc<")
				&& !StringTools.startsWith(pType, "Arc<")
				&& !StringTools.startsWith(pType, "Box<")
				&& !StringTools.startsWith(pType, "Option<")
				&& !StringTools.startsWith(pType, "Vec<")
				&& !StringTools.startsWith(pType, "dyn ")
				&& !StringTools.startsWith(pType, "UString")
				&& own != null
				&& own.isReadOnlyStructParam(cls, f, fn.body, a.name, true, false)) {
				pType = "&" + pType;
			}
			var paramPrefix = (mutated && StringTools.startsWith(pType, "Option<Vec<")) ? "mut " : "";
			argsList.push(paramPrefix + RustImports.toSnakeCase(a.name) + ": " + pType);
			i = i + 1;
		}
		var classParams:Array<String> = [];
		i = 0;
		while (i < cls.typeParams.length) {
			classParams.push(cls.typeParams[i].name);
			i = i + 1;
		}
		var methodParams = collectMethodTypeParams(fn, classParams);
		var methodBounds:Array<String> = [];
		for (mp in methodParams) {
			methodBounds.push(inferMethodTypeParamBounds(fn, mp));
		}
		var genericStr = methodBounds.length > 0 ? "<" + methodBounds.join(", ") + ">" : "";
		var rawRet = methodReturnType(fn.retTy, f.name);
		if (isFallible && errOwner != null) {
			imports.requireType(errOwner.module, errOwner.name);
		}
		var retType = (isFallible && errOwner != null) ? "Result<" + rawRet + ", " + errOwner.name + ">" : rawRet;
		var ret = retType == "()" ? "" : " -> " + retType;
		if (exprHooks != null) {
			exprHooks.setFallible(
				isFallible,
				errOwner != null ? errOwner.name : null,
				(errOwner != null && errOwner.hasOverflow) ? state.overflowVariant : null,
				errOwner != null ? errOwner.module : null
			);
			exprHooks.setReturnTypeName(retType);
			exprHooks.setReturnType(fn.retTy);
		}
		var body = requireFunctionBody(cls, f, fn);
		var vis = fieldVis(f);
		var out:Array<String> = [
			"    " + vis + "fn " + snakeName + genericStr + "(" + argsList.join(", ") + ")" + ret + " {"
		];
		i = 0;
		while (i < body.length) {
			out.push("    " + body[i]);
			i = i + 1;
		}
		out.push("    }");
		return out;
	}

	function extractedFuncDecl(cls:IrClassDecl, f:IrField):Array<String> {
		return unindentRustFunction(staticFuncDecl(cls, f, 0, false));
	}

	static function unindentRustFunction(lines:Array<String>):Array<String> {
		var out:Array<String> = [];
		var i = 0;
		while (i < lines.length) {
			var l = lines[i];
			out.push(StringTools.startsWith(l, "    ") ? l.substr(4) : l);
			i = i + 1;
		}
		return out;
	}

	function isSortedTableContentEquals(cls:IrClassDecl, f:IrField):Bool {
		return RustType.isContentEqSortedTable(cls.fullName) && f.name == "equals";
	}

	function instanceFuncDecl(
		cls:IrClassDecl,
		f:IrField,
		hasLifetime:Bool,
		isTraitImpl:Bool = false,
		interfaceModule:Null<String> = null,
		interfaceName:Null<String> = null,
		nameOverride:Null<String> = null,
		isInnerHelper:Bool = false,
		delegateToInner:Null<String> = null,
		ifaceMethodRetTy:Null<IrType> = null
	):Array<String> {
		var fn = funcOfField(f);
		if (fn == null) {
			return [];
		}
		var module = classModuleOf(cls);
		var emittedName = RustImports.emittedTypeName(cls.name);
		var isCtor = f.name == "new";
		var snakeName = nameOverride != null ? nameOverride : RustImports.toSnakeCase(f.name);
		var shapeKey = interfaceModule != null && interfaceName != null
			? RustEmissionState.interfaceMethodKey(interfaceModule, interfaceName, f.name)
			: null;
		var shape = shapeKey != null ? findInterfaceMethodShape(shapeKey) : null;
		var isMutating = shape != null ? shape.isMutating : (!isCtor && isMethodMutating(f, fn));
		var isFallible = shape != null ? shape.isFallible : funcIsFallible(cls, f, fn);
		var errOwner:Null<ErrorOwnerInfo> = if (isFallible && shape != null && shape.errorName != null) {
			{name: shape.errorName, module: shape.errorModule != null ? shape.errorModule : module, hasOverflow: false};
		} else if (isFallible) {
			resolveErrorOwner(cls, f, fn);
		} else {
			null;
		};
		if (isFallible && errOwner != null) {
			imports.requireType(errOwner.module, errOwner.name);
		}

		var useHandle = usesHandleIdentity(cls) && !isInnerHelper && !isTraitImpl && !isCtor;
		if (usesHandleIdentity(cls) && !isInnerHelper && !isTraitImpl) {
			imports.require("std::rc::Rc");
			imports.require("std::cell::RefCell");
		}
		var selfParam = if (isCtor) {
			"";
		} else if (useHandle) {
			var clsTpArgs = if (cls.typeParams.length > 0) {
				var tpNames:Array<String> = [];
				for (tp in cls.typeParams) {
					tpNames.push(tp.name);
				}
				"<" + tpNames.join(", ") + ">";
			} else {
				"";
			};
			"this: &Rc<RefCell<" + emittedName + clsTpArgs + ">>";
		} else if (isMutating) {
			"&mut self";
		} else {
			"&self";
		};

		var argParts:Array<String> = [];
		var argNames:Array<String> = [];
		var i = 0;
		while (i < fn.args.length) {
			var a = fn.args[i];
			var aSnake = RustImports.toSnakeCase(a.name);
			if (delegateToInner != null && aSnake == "_") {
				aSnake = "_arg" + i;
			}
			var pType = if (hasLifetime && isBytesType(a.ty)) {
				"&'a [u8]";
			} else {
				types.of(a.ty, true);
			};
			var aParamName = aSnake;
			if (ownership != null && ownership.argIsMutated(fn.body, a.name)) {
				if (StringTools.startsWith(pType, "&Vec<")) {
					pType = "&mut " + pType.substr(1);
				} else if (!StringTools.startsWith(pType, "&")) {
					aParamName = "mut " + aSnake;
				}
			}
			argParts.push(aParamName + ": " + pType);
			argNames.push(aSnake);
			i = i + 1;
		}
		var allArgs = if (selfParam.length == 0) {
			argParts.join(", ");
		} else if (argParts.length > 0) {
			selfParam + ", " + argParts.join(", ");
		} else {
			selfParam;
		};

		var classParams:Array<String> = [];
		i = 0;
		while (i < cls.typeParams.length) {
			classParams.push(cls.typeParams[i].name);
			i = i + 1;
		}
		var methodParams = collectMethodTypeParams(fn, classParams);
		var methodBounds:Array<String> = [];
		for (mp in methodParams) {
			methodBounds.push(inferMethodTypeParamBounds(fn, mp));
		}
		var genericStr = methodBounds.length > 0 ? "<" + methodBounds.join(", ") + ">" : "";

		var rawRet = if (isCtor) {
			usesHandleIdentity(cls) ? "Rc<RefCell<Self>>" : "Self";
		} else {
			methodReturnType(fn.retTy, f.name);
		};
		var unwrapResultForTrait = false;
		if (isTraitImpl && !isFallible && ifaceMethodRetTy != null) {
			var implRetFollow = IrQueries.follow(fn.retTy, view.symtab);
			var ifaceRetFollow = IrQueries.follow(ifaceMethodRetTy, view.symtab);
			var implOkRet:Null<IrType> = switch (implRetFollow) {
				case TEnum(enumName, ps) if (ps.length == 2 && (enumName == "Result" || StringTools.endsWith(enumName, ".Result"))):
					ps[0];
				case TAbstract(absName, ps, _) if (ps.length == 2 && (absName == "Result" || StringTools.endsWith(absName, ".Result"))):
					ps[0];
				case _: null;
			};
			var ifaceIsResult = switch (ifaceRetFollow) {
				case TEnum(enumName, ps) if (ps.length == 2 && (enumName == "Result" || StringTools.endsWith(enumName, ".Result"))):
					true;
				case TAbstract(absName, ps, _) if (ps.length == 2 && (absName == "Result" || StringTools.endsWith(absName, ".Result"))):
					true;
				case _: false;
			};
			if (implOkRet != null && !ifaceIsResult) {
				rawRet = methodReturnType(implOkRet, f.name);
				unwrapResultForTrait = true;
			}
		}
		if (isFallible && errOwner != null) {
			imports.requireType(errOwner.module, errOwner.name);
		}
		var retType = (isFallible && errOwner != null) ? "Result<" + rawRet + ", " + errOwner.name + ">" : rawRet;
		var ret = retType == "()" ? "" : " -> " + retType;
		var vis = (isTraitImpl || isInnerHelper) ? "" : fieldVis(f);
		var out:Array<String> = [
			"    " + vis + "fn " + snakeName + genericStr + "(" + allArgs + ")" + ret + " {"
		];

		if (delegateToInner != null) {
			if (StringTools.startsWith(delegateToInner, "__handle_self::")) {
				var handleMethodName = delegateToInner.substr("__handle_self::".length);
				var callArgs = ["&Rc::new(RefCell::new(self.clone()))"].concat(argNames);
				var handleCall = "Self::" + handleMethodName + "(" + callArgs.join(", ") + ")";
				if (unwrapResultForTrait) {
					out.push("        match " + handleCall + " { Ok(__v) => __v, Err(__e) => panic!(\"{:?}\", __e) }");
				} else {
					out.push("        " + handleCall);
				}
				out.push("    }");
				return out;
			}
			var borrow = useHandle ? (isMutating ? "this.borrow_mut()" : "this.borrow()") : (isMutating ? "self" : "self");
			var call = borrow + "." + delegateToInner + "(" + argNames.join(", ") + ")";
			if (unwrapResultForTrait) {
				out.push("        match " + call + " { Ok(__v) => __v, Err(__e) => panic!(\"{:?}\", __e) }");
			} else {
				out.push("        " + call);
			}
			out.push("    }");
			return out;
		}

		if (exprHooks != null) {
			exprHooks.clearLocalState();
			i = 0;
			while (i < fn.args.length) {
				exprHooks.reserveName(fn.args[i].name);
				exprHooks.setArgType(fn.args[i].name, types.of(fn.args[i].ty, true));
				i = i + 1;
			}
			exprHooks.setFallible(
				isFallible,
				errOwner != null ? errOwner.name : null,
				(errOwner != null && errOwner.hasOverflow) ? state.overflowVariant : null,
				errOwner != null ? errOwner.module : null
			);
			exprHooks.setReturnTypeName(retType);
			exprHooks.setReturnType(fn.retTy);
		}
		var body = requireFunctionBody(cls, f, fn);
		if ((isInnerHelper && usesHandleIdentity(cls)) || (!isCtor && !isTraitImpl && !usesHandleIdentity(cls))) {
			var biInner = 0;
			while (biInner < body.length) {
				var ln = body[biInner];
				if (ln.indexOf("this.borrow") >= 0 || ln.indexOf("&this") >= 0 || ln.indexOf("(this") >= 0 || ln.indexOf("Rc::clone(this)") >= 0) {
					ln = StringTools.replace(ln, "let this = Rc::clone(this);", "let this = self.clone();");
					ln = StringTools.replace(ln, "this.borrow_mut().", "self.");
					ln = StringTools.replace(ln, "this.borrow().", "self.");
					ln = StringTools.replace(ln, "&this.", "&self.");
					ln = StringTools.replace(ln, "(&this,", "(self,");
					ln = StringTools.replace(ln, "(&this)", "(self)");
					ln = StringTools.replace(ln, "(this,", "(self,");
					ln = StringTools.replace(ln, "(this)", "(self)");
					body[biInner] = ln;
				}
				biInner = biInner + 1;
			}
		}
		if (isCtor && usesHandleIdentity(cls) && !isInnerHelper && !isTraitImpl) {
			var allCtorFields = inheritedInstanceVars(cls).concat(cls.fields);
			var knownFields:Array<String> = [];
			var fi = 0;
			while (fi < allCtorFields.length) {
				var cf = allCtorFields[fi];
				if (funcOfField(cf) == null && !cf.isStatic) {
					knownFields.push(RustImports.toSnakeCase(cf.name));
				}
				fi = fi + 1;
			}
			var hoistedNames:Array<String> = [];
			var hoistedExprs:Array<String> = [];
			var remainingBody:Array<String> = [];
			var prefixOpen = true;
			var bi = 0;
			while (bi < body.length) {
				var stmt = StringTools.trim(body[bi]);
				var hoisted = false;
				if (prefixOpen && StringTools.startsWith(stmt, "__this.borrow_mut().") && StringTools.endsWith(stmt, ";")) {
					var rest = stmt.substr("__this.borrow_mut().".length, stmt.length - "__this.borrow_mut().".length - 1);
					var eqIdx = rest.indexOf(" = ");
					if (eqIdx > 0) {
						var fName = rest.substr(0, eqIdx);
						var rhs = rest.substr(eqIdx + 3);
						if (knownFields.indexOf(fName) >= 0 && hoistedNames.indexOf(fName) < 0 && rhs.indexOf("__this") < 0) {
							hoistedNames.push(fName);
							hoistedExprs.push(rhs);
							hoisted = true;
						}
					}
				}
				if (!hoisted) {
					prefixOpen = false;
					remainingBody.push(body[bi]);
				}
				bi = bi + 1;
			}
			// Second pass: hoist leading field assignments that only read already-hoisted fields via __this.borrow().<dep>
			var preInitNames:Array<String> = [];
			var preInitLines:Array<String> = [];
			var blockedFields:Array<String> = [];
			var rIdx = 0;
			var stillOpen = true;
			while (stillOpen && rIdx < remainingBody.length) {
				var rStmt = StringTools.trim(remainingBody[rIdx]);
				var hoistedDep = false;
				var skippedAssign = false;
				if (StringTools.startsWith(rStmt, "__this.borrow_mut().") && StringTools.endsWith(rStmt, ";")) {
					var rest = rStmt.substr("__this.borrow_mut().".length, rStmt.length - "__this.borrow_mut().".length - 1);
					var eqIdx = rest.indexOf(" = ");
					if (eqIdx > 0) {
						var fName = rest.substr(0, eqIdx);
						var rhs = rest.substr(eqIdx + 3);
						if (knownFields.indexOf(fName) >= 0 && hoistedNames.indexOf(fName) < 0) {
							var rewritten = rhs;
							var usedDeps:Array<String> = [];
							var blockedHit = false;
							var di = 0;
							while (di < hoistedNames.length) {
								var dep = hoistedNames[di];
								var needleClone = "__this.borrow()." + dep + ".clone()";
								var needleRaw = "__this.borrow()." + dep;
								if (rewritten.indexOf(needleClone) >= 0 || rewritten.indexOf(needleRaw) >= 0) {
									if (blockedFields.indexOf(dep) >= 0) {
										blockedHit = true;
									}
									if (usedDeps.indexOf(dep) < 0) usedDeps.push(dep);
									rewritten = StringTools.replace(rewritten, needleClone, "__init_" + dep + ".clone()");
									rewritten = StringTools.replace(rewritten, needleRaw, "__init_" + dep + ".clone()");
								}
								di = di + 1;
							}
							if (!blockedHit && usedDeps.length > 0 && rewritten.indexOf("__this") < 0) {
								for (dep in usedDeps) {
									var dPos = hoistedNames.indexOf(dep);
									if (dPos >= 0 && preInitNames.indexOf(dep) < 0) {
										preInitNames.push(dep);
										preInitLines.push("        let __init_" + dep + " = " + hoistedExprs[dPos] + ";");
										hoistedExprs[dPos] = "__init_" + dep;
									}
								}
								hoistedNames.push(fName);
								hoistedExprs.push(rewritten);
								remainingBody.splice(rIdx, 1);
								hoistedDep = true;
							} else {
								if (blockedFields.indexOf(fName) < 0) blockedFields.push(fName);
								skippedAssign = true;
							}
						}
					}
				}
				if (hoistedDep) {
					continue;
				}
				if (skippedAssign) {
					rIdx = rIdx + 1;
				} else {
					stillOpen = false;
				}
			}
			var fieldInits:Array<String> = [];
			fi = 0;
			while (fi < allCtorFields.length) {
				var cf = allCtorFields[fi];
				if (funcOfField(cf) == null && !cf.isStatic) {
					var cfName = RustImports.toSnakeCase(cf.name);
					if (hoistedNames.indexOf(cfName) < 0) {
						var defInit = defaultFieldInitExpr(cf.ty);
						var isBareIfaceDefault = defInit == "Default::default()" && switch (view.follow(cf.ty)) {
							case TInterface(_, _): true;
							case TNull(inner): switch (view.follow(inner)) { case TInterface(_, _): true; case _: false; };
							case _: false;
						};
						if (defInit == "Rc::new(RefCell::new(Default::default()))" || isBareIfaceDefault) {
							var ph = tryPlaceholderFromRemainingBody(cfName, remainingBody, hoistedNames, hoistedExprs);
							if (ph != null) {
								defInit = ph;
							} else if (fn != null) {
								for (arg in fn.args) {
									var argIsNull = switch (view.follow(arg.ty)) {
										case TNull(_): true;
										case TAbstract(fn, _, _) if (fn == "Null" || fn == "StdTypes.Null"): true;
										case _: false;
									};
									if (RustImports.toSnakeCase(arg.name) == cfName && !argIsNull) {
										defInit = cfName + ".clone()";
										break;
									}
								}
							}
						}
						fieldInits.push(cfName + ": " + defInit);
					}
				}
				fi = fi + 1;
			}
			var hi = 0;
			while (hi < hoistedNames.length) {
				var hExpr = hoistedExprs[hi];
				var isBareIdent = hExpr.length > 0 && hExpr != "true" && hExpr != "false" && isLowerBareIdent(hExpr);
				if (isBareIdent) {
					var reusedLater = false;
					var hj = hi + 1;
					while (hj < hoistedExprs.length) {
						if (containsWord(hoistedExprs[hj], hExpr)) {
							reusedLater = true;
							break;
						}
						hj = hj + 1;
					}
					if (!reusedLater) {
						var fj = 0;
						while (fj < fieldInits.length) {
							if (containsWord(fieldInits[fj], hExpr)) {
								reusedLater = true;
								break;
							}
							fj = fj + 1;
						}
					}
					if (reusedLater) {
						hExpr = hExpr + ".clone()";
					}
				}
				fieldInits.push(hoistedNames[hi] + ": " + hExpr);
				hi = hi + 1;
			}
			var initExpr = fieldInits.length > 0 ? "Self { " + fieldInits.join(", ") + " }" : "Self {}";
			for (pl in preInitLines) {
				out.push(pl);
			}
			out.push("        let __this = Rc::new(RefCell::new(" + initExpr + "));");
			i = 0;
			while (i < remainingBody.length) {
				out.push("    " + StringTools.replace(remainingBody[i], "Some(__this)", "Some(__this.clone())"));
				i = i + 1;
			}
			out.push("        __this");
		} else if (isCtor && !usesHandleIdentity(cls) && !isInnerHelper && !isTraitImpl) {
			var allValCtorFields = inheritedInstanceVars(cls).concat(cls.fields);
			var knownFields:Array<String> = [];
			var fi = 0;
			while (fi < allValCtorFields.length) {
				var cf = allValCtorFields[fi];
				if (funcOfField(cf) == null && !cf.isStatic) {
					knownFields.push(RustImports.toSnakeCase(cf.name));
				}
				fi = fi + 1;
			}
			var hoistedNames:Array<String> = [];
			var hoistedExprs:Array<String> = [];
			var remainingBody:Array<String> = [];
			var prefixOpen = true;
			var bi = 0;
			while (bi < body.length) {
				var stmt = StringTools.trim(body[bi]);
				var hoisted = false;
				if (prefixOpen && StringTools.startsWith(stmt, "self.") && StringTools.endsWith(stmt, ";")) {
					var rest = stmt.substr("self.".length, stmt.length - "self.".length - 1);
					var eqIdx = rest.indexOf(" = ");
					if (eqIdx > 0) {
						var fName = rest.substr(0, eqIdx);
						var rhs = rest.substr(eqIdx + 3);
						if (knownFields.indexOf(fName) >= 0 && hoistedNames.indexOf(fName) < 0 && !containsWord(rhs, "self")) {
							hoistedNames.push(fName);
							hoistedExprs.push(rhs);
							hoisted = true;
						}
					}
				}
				if (!hoisted) {
					prefixOpen = false;
					remainingBody.push(body[bi]);
				}
				bi = bi + 1;
			}
			var fieldInits:Array<String> = [];
			fi = 0;
			while (fi < allValCtorFields.length) {
				var cf = allValCtorFields[fi];
				if (funcOfField(cf) == null && !cf.isStatic) {
					var cfName = RustImports.toSnakeCase(cf.name);
					if (hoistedNames.indexOf(cfName) < 0) {
						fieldInits.push(cfName + ": " + defaultFieldInitExpr(cf.ty));
					}
				}
				fi = fi + 1;
			}
			var hi = 0;
			while (hi < hoistedNames.length) {
				fieldInits.push(hoistedNames[hi] + ": " + hoistedExprs[hi]);
				hi = hi + 1;
			}
			var initExpr = fieldInits.length > 0 ? "Self { " + fieldInits.join(", ") + " }" : "Self {}";
			if (remainingBody.length == 0) {
				out.push("        " + initExpr);
			} else {
				out.push("        let mut __this = " + initExpr + ";");
				i = 0;
				while (i < remainingBody.length) {
					var rbLine = replaceWordDot(remainingBody[i], "self", "__this");
					rbLine = StringTools.replace(rbLine, "Some(__this)", "Some(__this.clone())");
					out.push("    " + rbLine);
					i = i + 1;
				}
				out.push("        __this");
			}
		} else {
			var wrapRetAbs:Null<String> = null;
			if (fn != null) {
				var retCand = fn.retTy;
				while (true) {
					switch (retCand) {
						case TTypedef(_, _, _, inner): retCand = inner;
						case _: break;
					}
				}
				var retFollow = view.follow(fn.retTy);
				var rawRetCand = switch (retCand) {
					case TAbstract(_, _, _): retCand;
					case _: retFollow;
				};
				switch (rawRetCand) {
					case TAbstract(absFullName, _, _):
						var absDecl = view.getAbstract(absFullName);
						if (absDecl != null && RustType.isValueTypeAbstract(absDecl)) {
							var absMod = types.moduleOf(absFullName);
							if (absMod.length > 0 && absMod != imports.selfModule) {
								imports.requireType(absMod, absDecl.name);
							}
							wrapRetAbs = RustImports.declarationName(absMod, absDecl.name);
						}
					case _:
				}
				if (wrapRetAbs == null) {
					var retRust = types.of(fn.retTy);
					if (retRust.length > 0 && isUpperCamelIdent(retRust) && retRust != "UString" && retRust != "String") {
						wrapRetAbs = retRust;
					}
				}
			}
			var hasLetMutThis = false;
			var joinedBody = "";
			i = 0;
			while (i < body.length) {
				if (body[i].indexOf("let mut this:") >= 0) {
					hasLetMutThis = true;
				}
				joinedBody = i == 0 ? body[i] : joinedBody + "\n" + body[i];
				i = i + 1;
			}
			var trimmedJoined = StringTools.trim(joinedBody);
			if (wrapRetAbs != null && hasLetMutThis && StringTools.startsWith(trimmedJoined, "{") && StringTools.endsWith(trimmedJoined, "}") && !StringTools.startsWith(trimmedJoined, wrapRetAbs + "(")) {
				out.push("    " + wrapRetAbs + "(" + trimmedJoined + ")");
			} else {
				i = 0;
				while (i < body.length) {
					out.push("    " + body[i]);
					i = i + 1;
				}
			}
		}
		out.push("    }");
		return out;
	}

	static function isUpperCamelIdent(s:String):Bool {
		if (s.length == 0) return false;
		var c0 = s.charCodeAt(0);
		if (c0 < 65 || c0 > 90) return false;
		var i = 1;
		while (i < s.length) {
			var c = s.charCodeAt(i);
			var ok = (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c == 95;
			if (!ok) return false;
			i = i + 1;
		}
		return true;
	}

	function tryPlaceholderFromRemainingBody(
		cfName:String,
		remainingBody:Array<String>,
		hoistedNames:Array<String>,
		hoistedExprs:Array<String>
	):Null<String> {
		var prefix = "__this.borrow_mut()." + cfName + " = ";
		var rhsWrapPrefix = "{ let __rhs = ";
		var rhsWrapSuffix = "; __this.borrow_mut()." + cfName + " = __rhs; };";
		var ri = 0;
		while (ri < remainingBody.length) {
			var linesToCheck = remainingBody[ri].indexOf("\n") >= 0 ? remainingBody[ri].split("\n") : [remainingBody[ri]];
			for (rawLine in linesToCheck) {
				var stmt = StringTools.trim(rawLine);
				var rhs:Null<String> = null;
				if (StringTools.startsWith(stmt, prefix) && StringTools.endsWith(stmt, ";")) {
					rhs = stmt.substr(prefix.length, stmt.length - prefix.length - 1);
				} else if (StringTools.startsWith(stmt, rhsWrapPrefix) && StringTools.endsWith(stmt, rhsWrapSuffix)) {
					rhs = stmt.substr(rhsWrapPrefix.length, stmt.length - rhsWrapPrefix.length - rhsWrapSuffix.length);
				}
				if (rhs != null) {
					var di = 0;
					while (di < hoistedNames.length) {
						var dep = hoistedNames[di];
						var depExpr = hoistedExprs[di];
						if (depExpr.indexOf("__this") < 0) {
							rhs = StringTools.replace(rhs, "{ let __v = __this.borrow()." + dep + ".clone(); __v }", depExpr);
							rhs = StringTools.replace(rhs, "__this.borrow()." + dep + ".clone()", depExpr);
							rhs = StringTools.replace(rhs, "__this.borrow()." + dep, depExpr);
						}
						di = di + 1;
					}
					var rj = 0;
					while (rj < ri) {
						var prevStmt = StringTools.trim(remainingBody[rj]);
						var prevPrefix = "__this.borrow_mut().";
						if (StringTools.startsWith(prevStmt, prevPrefix) && StringTools.endsWith(prevStmt, ";")) {
							var eqIdx = prevStmt.indexOf(" = ");
							if (eqIdx > prevPrefix.length) {
								var pDep = prevStmt.substr(prevPrefix.length, eqIdx - prevPrefix.length);
								var pExpr = prevStmt.substr(eqIdx + 3, prevStmt.length - eqIdx - 4);
								if (pDep.indexOf(".") < 0 && pDep.indexOf("[") < 0 && pExpr.indexOf("__this") < 0) {
									rhs = StringTools.replace(rhs, "{ let __v = __this.borrow()." + pDep + ".clone(); __v }", pExpr);
									rhs = StringTools.replace(rhs, "__this.borrow()." + pDep + ".clone()", pExpr);
									rhs = StringTools.replace(rhs, "__this.borrow()." + pDep, pExpr);
								}
							}
						}
						rj = rj + 1;
					}
					var someIdx = rhs.indexOf("Some({");
					while (someIdx >= 0) {
						var depth = 0;
						var endIdx = -1;
						var ci = someIdx + 4;
						while (ci < rhs.length) {
							var ch = rhs.charAt(ci);
							if (ch == "(") depth = depth + 1;
							else if (ch == ")") {
								depth = depth - 1;
								if (depth == 0) {
									endIdx = ci;
									break;
								}
							}
							ci = ci + 1;
						}
						if (endIdx < 0) break;
						var seg = rhs.substr(someIdx, endIdx - someIdx + 1);
						if (seg.indexOf("__this") >= 0) {
							rhs = rhs.substr(0, someIdx) + "None" + rhs.substr(endIdx + 1);
							someIdx = rhs.indexOf("Some({", someIdx + 4);
						} else {
							someIdx = rhs.indexOf("Some({", endIdx + 1);
						}
					}
					if (rhs.indexOf("__this") < 0 && rhs.indexOf("::new(") >= 0) {
						var refsLocal = false;
						var identChars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_";
						var lk = 0;
						while (lk < ri) {
							var lStmt = StringTools.trim(remainingBody[lk]);
							if (StringTools.startsWith(lStmt, "let ")) {
								var rest = StringTools.trim(lStmt.substr(4));
								if (StringTools.startsWith(rest, "mut ")) {
									rest = StringTools.trim(rest.substr(4));
								}
								var lName = "";
								var ni = 0;
								while (ni < rest.length) {
									var ch = rest.charAt(ni);
									if (identChars.indexOf(ch) < 0) break;
									lName = lName + ch;
									ni = ni + 1;
								}
								if (lName.length > 0 && lName != "__this") {
									var pos = rhs.indexOf(lName);
									while (pos >= 0) {
										var beforeOk = pos == 0 || identChars.indexOf(rhs.charAt(pos - 1)) < 0;
										var afterPos = pos + lName.length;
										var afterOk = afterPos >= rhs.length || identChars.indexOf(rhs.charAt(afterPos)) < 0;
										if (beforeOk && afterOk) {
											refsLocal = true;
											break;
										}
										pos = rhs.indexOf(lName, pos + 1);
									}
									if (refsLocal) break;
								}
							}
							lk = lk + 1;
						}
						if (!refsLocal) {
							return rhs;
						}
					}
					if (remainingBody[ri].indexOf("\n") < 0) {
						return null;
					}
				}
			}
			ri = ri + 1;
		}
		return null;
	}

	function defaultFieldInitExpr(ty:IrType):String {
		return switch (view.follow(ty)) {
			case TNull(_): "None";
			case TBool: "false";
			case TInt(_): "0";
			case TFloat(_): "0.0";
			case TString:
				imports.requireType("runtime.UString", "UString");
				'UString::from("")';
			case TAbstract(fullName, _, _) if (fullName == "Null" || fullName == "StdTypes.Null"): "None";
			case TAbstract(fullName, _, _) if (fullName == "Int" || fullName == "StdTypes.Int"): "0";
			case TAbstract(fullName, _, _) if (fullName == "haxe.Int64" || fullName == "Int64"): "0i64";
			case TAbstract(fullName, _, _) if (fullName == "Float" || fullName == "StdTypes.Float"): "0.0";
			case TAbstract(fullName, _, _) if (fullName == "Bool" || fullName == "StdTypes.Bool"): "false";
			case TAbstract(fullName, _, _) if (fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray"):
				imports.requireType("std.ReadOnlyArray", "SharedSlice");
				"SharedSlice::from_vec(Vec::new())";
			case TClass(fullName, _) if (fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray"):
				imports.requireType("std.ReadOnlyArray", "SharedSlice");
				"SharedSlice::from_vec(Vec::new())";
			case TClass(fullName, _) if (fullName == "Array"): "Vec::new()";
			case TClass(fullName, _) if (fullName == "String"):
				imports.requireType("runtime.UString", "UString");
				'UString::from("")';
			case TClass(fullName, _):
				var cls = view.getClass(fullName);
				if (cls != null && usesHandleIdentity(cls)) {
					imports.require("std::rc::Rc");
					imports.require("std::cell::RefCell");
					"Rc::new(RefCell::new(Default::default()))";
				} else {
					"Default::default()";
				}
			case TEnum(fullName, _):
				var en = view.getEnum(fullName);
				var unitName:Null<String> = null;
				if (en != null) {
					var ei = 0;
					while (ei < en.ctors.length) {
						if (en.ctors[ei].args.length == 0) {
							unitName = en.ctors[ei].name;
							break;
						}
						ei = ei + 1;
					}
				}
				if (en != null && unitName != null) {
					var enMod = en.pack.length > 0 ? en.pack.join(".") + "." + en.name : en.name;
					var enEmit = RustImports.emittedTypeName(en.name);
					imports.requireType(enMod, enEmit);
					enEmit + "::" + unitName;
				} else {
					"Default::default()";
				}
			case _:
				"Default::default()";
		};
	}

	function handleAdapterTraitImpl(
		cls:IrClassDecl,
		ifaceCls:IrClassDecl,
		ordinaryFuncs:Array<IrField>,
		implGenerics:String,
		genericStr:String
	):Array<String> {
		var lines:Array<String> = [];
		var module = classModuleOf(cls);
		var ifaceModule = classModuleOf(ifaceCls);
		var emittedName = RustImports.emittedTypeName(cls.name);
		var ifaceEmitted = RustImports.emittedTypeName(ifaceCls.name);
		var adapterName = emittedName + "__HandleAdapter";
		imports.require("std::rc::Rc");
		imports.require("std::cell::RefCell");
		var adapterKey = module + "::" + cls.name;
		if (!hasString(state.emittedAdapterStructs, adapterKey)) {
			state.emittedAdapterStructs.push(adapterKey);
			lines.push("");
			lines.push("#[derive(Clone)]");
			lines.push("#[allow(non_camel_case_types)]");
			lines.push("pub struct " + adapterName + implGenerics + "(pub Rc<RefCell<" + emittedName + genericStr + ">>);");
		}
		lines.push("");
		lines.push("impl" + implGenerics + " " + ifaceEmitted + " for " + adapterName + genericStr + " {");
		lines.push("    fn __haxe_type_name(&self) -> &'static str {");
		lines.push('        "' + module + "." + cls.name + '"');
		lines.push("    }");
		lines.push("    fn as_any(&self) -> &dyn std::any::Any {");
		lines.push("        self");
		lines.push("    }");
		if (hasString(state.sealedCloneInterfaces, ifaceModule + "::" + ifaceCls.name)) {
			lines.push("    fn clone_box(&self) -> Box<dyn " + ifaceEmitted + "> {");
			lines.push("        Box::new(self.clone())");
			lines.push("    }");
		}
		var classParamNames:Array<String> = [];
		var pi = 0;
		while (pi < cls.typeParams.length) {
			classParamNames.push(cls.typeParams[pi].name);
			pi = pi + 1;
		}
		var i = 0;
		while (i < ordinaryFuncs.length) {
			var f = ordinaryFuncs[i];
			var fn = funcOfField(f);
			if (f.name == "new" || fn == null || !interfaceHasMember(ifaceCls, f.name)) {
				i = i + 1;
				continue;
			}
			lines.push("");
			var snakeName = RustImports.toSnakeCase(f.name);
			var shape = findInterfaceMethodShape(RustEmissionState.interfaceMethodKey(ifaceModule, ifaceCls.name, f.name));
			var isMutating = shape != null ? shape.isMutating : isMethodMutating(f, fn);
			var selfParam = isMutating ? "&mut self" : "&self";
			var otherParts:Array<String> = [];
			var argNames:Array<String> = [];
			var ai = 0;
			while (ai < fn.args.length) {
				var a = fn.args[ai];
				var aSnake = RustImports.toSnakeCase(a.name);
				otherParts.push(aSnake + ": " + types.of(a.ty, true));
				argNames.push(aSnake);
				ai = ai + 1;
			}
			var allArgs = otherParts.length > 0 ? selfParam + ", " + otherParts.join(", ") : selfParam;
			var isFallible = shape != null ? shape.isFallible : funcIsFallible(cls, f, fn);
			var errOwner:Null<ErrorOwnerInfo> = if (isFallible && shape != null && shape.errorName != null) {
				{name: shape.errorName, module: shape.errorModule != null ? shape.errorModule : module, hasOverflow: false};
			} else if (isFallible) {
				resolveErrorOwner(cls, f, fn);
			} else {
				null;
			};
			if (isFallible && errOwner != null) {
				imports.requireType(errOwner.module, errOwner.name);
			}
			var rawRetType = methodReturnType(fn.retTy, f.name);
			var retType = (isFallible && errOwner != null) ? "Result<" + rawRetType + ", " + errOwner.name + ">" : rawRetType;
			var ret = retType == "()" ? "" : " -> " + retType;
			var methodParams = collectMethodTypeParams(fn, classParamNames);
			var methodGenericStr = methodParams.length > 0 ? "<" + methodParams.join(", ") + ">" : "";
			lines.push("    fn " + snakeName + methodGenericStr + "(" + allArgs + ")" + ret + " {");
			var delegatedCall = emittedName + "::" + snakeName + "(&self.0" + (argNames.length > 0 ? ", " + argNames.join(", ") : "") + ")";
			var concreteFallible = funcIsFallible(cls, f, fn);
			var body = (isFallible && errOwner != null)
				? (concreteFallible ? delegatedCall + ".map_err(" + errOwner.name + "::from)" : "Ok(" + delegatedCall + ")")
				: delegatedCall;
			lines.push("        " + body);
			lines.push("    }");
			i = i + 1;
		}
		lines.push("}");
		return lines;
	}

	function rcHandleTraitImpl(cls:IrClassDecl, ifaceCls:IrClassDecl, ordinaryFuncs:Array<IrField>):Array<String> {
		var lines:Array<String> = [];
		var module = classModuleOf(cls);
		var ifaceModule = classModuleOf(ifaceCls);
		var emittedName = RustImports.emittedTypeName(cls.name);
		var ifaceEmitted = RustImports.emittedTypeName(ifaceCls.name);
		lines.push("\nimpl " + ifaceEmitted + " for Rc<RefCell<" + emittedName + ">> {");
		lines.push("    fn __haxe_type_name(&self) -> &'static str {");
		lines.push('        "' + module + "." + cls.name + '"');
		lines.push("    }");
		lines.push("    fn as_any(&self) -> &dyn std::any::Any {");
		lines.push("        self");
		lines.push("    }");
		if (hasString(state.sealedCloneInterfaces, ifaceModule + "::" + ifaceCls.name)) {
			lines.push("    fn clone_box(&self) -> Box<dyn " + ifaceEmitted + "> {");
			lines.push("        Box::new(self.clone())");
			lines.push("    }");
		}
		var classParamNames:Array<String> = [];
		var pi = 0;
		while (pi < cls.typeParams.length) {
			classParamNames.push(cls.typeParams[pi].name);
			pi = pi + 1;
		}
		var i = 0;
		while (i < ordinaryFuncs.length) {
			var f = ordinaryFuncs[i];
			var fn = funcOfField(f);
			if (f.name == "new" || fn == null || !interfaceHasMember(ifaceCls, f.name)) {
				i = i + 1;
				continue;
			}
			var snakeName = RustImports.toSnakeCase(f.name);
			var shape = findInterfaceMethodShape(RustEmissionState.interfaceMethodKey(ifaceModule, ifaceCls.name, f.name));
			var isMutating = shape != null ? shape.isMutating : isMethodMutating(f, fn);
			var otherParts:Array<String> = [];
			var argNames:Array<String> = [];
			var ai = 0;
			while (ai < fn.args.length) {
				var a = fn.args[ai];
				var aSnake = RustImports.toSnakeCase(a.name);
				otherParts.push(aSnake + ": " + types.of(a.ty, true));
				argNames.push(aSnake);
				ai = ai + 1;
			}
			var rcSelfParam = isMutating ? "&mut self" : "&self";
			var allArgs = otherParts.length > 0 ? rcSelfParam + ", " + otherParts.join(", ") : rcSelfParam;
			var isFallible = shape != null ? shape.isFallible : funcIsFallible(cls, f, fn);
			var errOwner:Null<ErrorOwnerInfo> = if (isFallible && shape != null && shape.errorName != null) {
				{name: shape.errorName, module: shape.errorModule != null ? shape.errorModule : module, hasOverflow: false};
			} else if (isFallible) {
				resolveErrorOwner(cls, f, fn);
			} else {
				null;
			};
			if (isFallible && errOwner != null) {
				imports.requireType(errOwner.module, errOwner.name);
			}
			var rawRetType = methodReturnType(fn.retTy, f.name);
			var retType = (isFallible && errOwner != null) ? "Result<" + rawRetType + ", " + errOwner.name + ">" : rawRetType;
			var ret = retType == "()" ? "" : " -> " + retType;
			var methodParams = collectMethodTypeParams(fn, classParamNames);
			var methodGenericStr = methodParams.length > 0 ? "<" + methodParams.join(", ") + ">" : "";
			var borrow = isMutating ? "self.borrow_mut()" : "self.borrow()";
			lines.push("    fn " + snakeName + methodGenericStr + "(" + allArgs + ")" + ret + " {");
			var delegatedCall = borrow + "." + snakeName + "(" + argNames.join(", ") + ")";
			var concreteFallible = funcIsFallible(cls, f, fn);
			var body = (isFallible && errOwner != null)
				? (concreteFallible ? delegatedCall + ".map_err(" + errOwner.name + "::from)" : "Ok(" + delegatedCall + ")")
				: delegatedCall;
			lines.push("        " + body);
			lines.push("    }");
			i = i + 1;
		}
		lines.push("}");
		return lines;
	}

	function collectMethodTypeParams(fn:IrFunc, classParamNames:Array<String>):Array<String> {
		var out:Array<String> = [];
		var i = 0;
		while (i < fn.args.length) {
			collectTypeParamsFromType(fn.args[i].ty, classParamNames, out);
			i = i + 1;
		}
		collectTypeParamsFromType(fn.retTy, classParamNames, out);
		return out;
	}

	function typeMentionsParam(t:Null<IrType>, mp:String):Bool {
		if (t == null) return false;
		return switch (t) {
			case TParam(info): info.name == mp;
			case TNull(inner): typeMentionsParam(inner, mp);
			case TClass(_, params) | TInterface(_, params) | TEnum(_, params) | TAbstract(_, params, _):
				var found = false;
				for (p in params) {
					if (typeMentionsParam(p, mp)) { found = true; break; }
				}
				found;
			case _: false;
		};
	}

	function inferMethodTypeParamBounds(fn:IrFunc, mp:String):String {
		var needsEq = false;
		var needsDisplay = false;
		function isStrTy(t:Null<IrType>):Bool {
			if (t == null) return false;
			return switch (IrQueries.follow(t, view.symtab)) {
				case TString: true;
				case TNull(inner): isStrTy(inner);
				case _: false;
			};
		}
		function scan(e:Null<IrExpr>):Void {
			if (e == null || (needsEq && needsDisplay)) return;
			switch (e.kind) {
				case EBinOp(op, l, r):
					if ((op == BOEq || op == BONotEq) && (typeMentionsParam(l.ty, mp) || typeMentionsParam(r.ty, mp))) {
						needsEq = true;
					}
					if (op == BOAdd && ((isStrTy(l.ty) && typeMentionsParam(r.ty, mp)) || (isStrTy(r.ty) && typeMentionsParam(l.ty, mp)))) {
						needsDisplay = true;
					}
					scan(l);
					scan(r);
				case ECall(callee, args):
					switch (callee.kind) {
						case EField(target, "string", true) if (args.length == 1):
							switch (target.kind) {
								case ETypeExpr("Std") if (typeMentionsParam(args[0].ty, mp)):
									needsDisplay = true;
								case _:
							}
						case ETypeExpr("Std.string") if (args.length == 1 && typeMentionsParam(args[0].ty, mp)):
							needsDisplay = true;
						case _:
					}
					scan(callee);
					for (a in args) scan(a);
				case EBlock(stmts):
					for (s in stmts) scan(s);
				case EVar(_, init):
					scan(init);
				case EIf(c, t, el):
					scan(c); scan(t); scan(el);
				case EWhile(c, b, _):
					scan(c); scan(b);
				case ERangeFor(_, s, en, b):
					scan(s); scan(en); scan(b);
				case EReturn(v):
					scan(v);
				case EThrow(v):
					scan(v);
				case EField(t, _, _):
					scan(t);
				case EArray(t, idx):
					scan(t); scan(idx);
				case EArrayDecl(els):
					for (el in els) scan(el);
				case EObjectDecl(_, fields):
					for (f in fields) scan(f.expr);
				case ENew(_, _, args):
					for (a in args) scan(a);
				case ECast(inner, _, _) | EMeta(_, inner) | EUnOp(_, _, inner):
					scan(inner);
				case ESwitch(subj, cases, def, _):
					scan(subj);
					for (c in cases) {
						for (v in c.values) scan(v);
						scan(c.body);
					}
					scan(def);
				case ETry(body, catches):
					scan(body);
					for (c in catches) scan(c.body);
				case _:
			}
		}
		scan(fn.body);
		var bounds = ["Clone"];
		if (needsEq) bounds.push("PartialEq");
		if (needsDisplay) bounds.push("std::fmt::Display");
		return mp + ": " + bounds.join(" + ");
	}

	function collectTypeParamsFromType(t:Null<IrType>, classParamNames:Array<String>, out:Array<String>):Void {
		if (t == null) {
			return;
		}
		switch (t) {
			case TParam(info):
				if (!hasString(classParamNames, info.name) && !hasString(out, info.name)) {
					out.push(info.name);
				}
			case TNull(inner):
				collectTypeParamsFromType(inner, classParamNames, out);
			case TClass(_, params) | TInterface(_, params) | TEnum(_, params):
				var i = 0;
				while (i < params.length) {
					collectTypeParamsFromType(params[i], classParamNames, out);
					i = i + 1;
				}
			case TAbstract(_, params, _):
				var i = 0;
				while (i < params.length) {
					collectTypeParamsFromType(params[i], classParamNames, out);
					i = i + 1;
				}
			case TTypedef(_, _, params, _):
				var i = 0;
				while (i < params.length) {
					collectTypeParamsFromType(params[i], classParamNames, out);
					i = i + 1;
				}
			case TFn(args, ret):
				var i = 0;
				while (i < args.length) {
					collectTypeParamsFromType(args[i].ty, classParamNames, out);
					i = i + 1;
				}
				collectTypeParamsFromType(ret, classParamNames, out);
			default:
		}
	}

	function methodReturnType(ret:IrType, funcName:String):String {
		return types.of(ret, false);
	}

	public function methodMutatesSelf(fn:IrFunc):Bool {
		return ownership != null && ownership.bodyMutatesSelf(fn.body);
	}

	function isMethodMutating(f:IrField, fn:IrFunc):Bool {
		return ownership != null && ownership.bodyMutatesSelf(fn.body);
	}

	function funcIsFallible(cls:IrClassDecl, f:IrField, fn:IrFunc):Bool {
		var key = RustEmissionState.funcKey(classModuleOf(cls), f.name, f.isStatic);
		if (RustEmissionState.getSymbolRef(state.funcErrorEnums, key) != null) {
			return true;
		}
		if (fn.body != null && collectThrownPayloadEnums(fn.body).length > 0) {
			return true;
		}
		return false;
	}

	function resolveErrorOwner(cls:IrClassDecl, f:IrField, fn:IrFunc):ErrorOwnerInfo {
		var key = RustEmissionState.funcKey(classModuleOf(cls), f.name, f.isStatic);
		var syntheticType = RustEmissionState.getSymbolRef(state.funcErrorTypes, key);
		if (syntheticType != null && state.isSyntheticErrorType(syntheticType.name)) {
			return {name: syntheticType.name, module: syntheticType.module, hasOverflow: false};
		}
		var known = RustEmissionState.getSymbolRef(state.funcErrorEnums, key);
		if (known != null) {
			return {
				name: known.name,
				module: known.module,
				hasOverflow: hasString(state.countOverflowEnums, known.module + "::" + known.name)
			};
		}
		if (state.errorName != null && state.errorModule != null) {
			return {
				name: state.errorName,
				module: state.errorModule,
				hasOverflow: state.overflowVariant != null
			};
		}
		return {name: "Exception", module: "haxe.Exception", hasOverflow: false};
	}

	function collectThrownPayloadEnums(e:IrExpr):Array<SymbolRef> {
		var found:Array<SymbolRef> = [];
		walkThrows(e, found);
		return found;
	}

	function walkThrows(e:IrExpr, out:Array<SymbolRef>):Void {
		switch (e.kind) {
			case EThrow(expr):
				switch (view.follow(expr.ty)) {
					case TEnum(fullName, _):
						var mod = moduleOfFullName(fullName);
						var name = shortNameOf(fullName);
						var key = mod + "::" + name;
						var exists = false;
						var i = 0;
						while (i < out.length) {
							if (out[i].module + "::" + out[i].name == key) {
								exists = true;
								break;
							}
							i = i + 1;
						}
						if (!exists) {
							out.push({module: mod, name: name});
						}
					default:
				}
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					walkThrows(stmts[i], out);
					i = i + 1;
				}
			case EIf(cond, thenExpr, elseExpr):
				walkThrows(cond, out);
				walkThrows(thenExpr, out);
				if (elseExpr != null) walkThrows(elseExpr, out);
			case EWhile(cond, body, _):
				walkThrows(cond, out);
				walkThrows(body, out);
			case ERangeFor(_, start, end, body):
				walkThrows(start, out);
				walkThrows(end, out);
				walkThrows(body, out);
			case ESwitch(subj, cases, def, _):
				walkThrows(subj, out);
				var i = 0;
				while (i < cases.length) {
					walkThrows(cases[i].body, out);
					i = i + 1;
				}
				if (def != null) walkThrows(def, out);
			case EVar(_, init):
				if (init != null) walkThrows(init, out);
			case EReturn(v):
				if (v != null) walkThrows(v, out);
			case ECall(callee, args):
				walkThrows(callee, out);
				var i = 0;
				while (i < args.length) {
					walkThrows(args[i], out);
					i = i + 1;
				}
			case EBinOp(_, l, r):
				walkThrows(l, out);
				walkThrows(r, out);
			case EUnOp(_, _, inner):
				walkThrows(inner, out);
			case ECast(inner, _, _) | EMeta(_, inner):
				walkThrows(inner, out);
			default:
		}
	}

	static function isBareThisExpr(e:IrExpr):Bool {
		return switch (e.kind) {
			case EConst(ICThis): true;
			case ECast(inner, _, _) | EMeta(_, inner): isBareThisExpr(inner);
			default: false;
		};
	}

	static function exprPassesThisAsArg(e:IrExpr):Bool {
		if (e == null) {
			return false;
		}
		return switch (e.kind) {
			case ECall(callee, args):
				switch (callee.kind) {
					case EField(base, _, _) if (isBareThisExpr(base)):
						return true;
					default:
				}
				var i = 0;
				while (i < args.length) {
					if (isBareThisExpr(args[i]) || exprPassesThisAsArg(args[i])) {
						return true;
					}
					i = i + 1;
				}
				exprPassesThisAsArg(callee);
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprPassesThisAsArg(stmts[i])) return true;
					i = i + 1;
				}
				false;
			case EIf(cond, thenB, elseB):
				exprPassesThisAsArg(cond) || exprPassesThisAsArg(thenB) || (elseB != null && exprPassesThisAsArg(elseB));
			case EWhile(cond, body, _):
				exprPassesThisAsArg(cond) || exprPassesThisAsArg(body);
			case ERangeFor(_, start, end, body):
				exprPassesThisAsArg(start) || exprPassesThisAsArg(end) || exprPassesThisAsArg(body);
			case ESwitch(subj, cases, def, _):
				if (exprPassesThisAsArg(subj)) return true;
				var i = 0;
				while (i < cases.length) {
					if (exprPassesThisAsArg(cases[i].body)) return true;
					i = i + 1;
				}
				def != null && exprPassesThisAsArg(def);
			case EVar(_, init):
				init != null && exprPassesThisAsArg(init);
			case EReturn(v):
				v != null && exprPassesThisAsArg(v);
			case EBinOp(_, l, r):
				exprPassesThisAsArg(l) || exprPassesThisAsArg(r);
			case EUnOp(_, _, inner):
				exprPassesThisAsArg(inner);
			case ECast(inner, _, _) | EMeta(_, inner):
				exprPassesThisAsArg(inner);
			case EField(base, _, _):
				exprPassesThisAsArg(base);
			case EArray(base, idx):
				exprPassesThisAsArg(base) || exprPassesThisAsArg(idx);
			case ENew(_, _, args):
				var i = 0;
				while (i < args.length) {
					if (isBareThisExpr(args[i]) || exprPassesThisAsArg(args[i])) return true;
					i = i + 1;
				}
				false;
			case EThrow(inner):
				exprPassesThisAsArg(inner);
			case EEnumIndex(inner):
				exprPassesThisAsArg(inner);
			case EEnumParameter(inner, _):
				exprPassesThisAsArg(inner);
			case EArrayDecl(els):
				var i = 0;
				while (i < els.length) {
					if (exprPassesThisAsArg(els[i])) return true;
					i = i + 1;
				}
				false;
			case EObjectDecl(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (exprPassesThisAsArg(fields[i].expr)) return true;
					i = i + 1;
				}
				false;
			case ETry(body, catches):
				if (exprPassesThisAsArg(body)) return true;
				var i = 0;
				while (i < catches.length) {
					if (exprPassesThisAsArg(catches[i].body)) return true;
					i = i + 1;
				}
				false;
			default:
				false;
		};
	}

	static function funcPassesThisAsArg(f:IrField):Bool {
		var fn = funcOfField(f);
		return fn != null && fn.body != null && exprPassesThisAsArg(fn.body);
	}

	// ------------------------------------------------------------------
	// Test function emission
	// ------------------------------------------------------------------

	public function testFuncDecl(cls:IrClassDecl, f:IrField):Array<String> {
		var fn = funcOfField(f);
		if (fn == null) {
			return [];
		}
		var module = classModuleOf(cls);
		var id = module + "." + f.name;
		var desc = testDescription(f);
		var runnerName = desc != null ? id + ": " + desc : id;
		var snake = RustImports.toSnakeCase(f.name);
		var testExterns = RustTestBinding.externModules();
		if (testExterns.length > 0) {
			RustEmissionState.addUniqueString(state.shimsUsed, testExterns[0]);
		}
		imports.require("crate::runtime::test as testlib");
		if (isTestExcludedForRust(f)) {
			return [
				"#[test]",
				"fn " + snake + "() {",
				'    testlib::record_not_applicable("' + escapeRustString(id) + '", "' + escapeRustString(runnerName) + '");',
				"}"
			];
		}
		var resultRet = switch (view.follow(fn.retTy)) {
			case TEnum(fullName, params) if (params.length == 2 && RustType.isStdResultEnum(fullName)):
				{ok: params[0], err: params[1]};
			default:
				null;
		};
		if (resultRet != null) {
			var okTy = types.of(resultRet.ok);
			var errTy = types.of(resultRet.err);
			if (exprHooks != null) {
				exprHooks.setFallible(false, null, null, null);
				exprHooks.setReturnTypeName("Result<" + okTy + ", " + errTy + ">");
				exprHooks.setReturnType(fn.retTy);
			}
			var body = requireFunctionBody(cls, f, fn);
			var out:Array<String> = [
				"#[test]",
				"fn " + snake + "() {",
				'    testlib::run("' + escapeRustString(id) + '", "' + escapeRustString(runnerName) + '", || {',
				"        let __boring_test_result: Result<" + okTy + ", " + errTy + "> = (|| {"
			];
			var i = 0;
			while (i < body.length) {
				out.push("            " + body[i]);
				i = i + 1;
			}
			out.push("        })();");
			out.push("        if let Err(__boring_test_err) = __boring_test_result {");
			out.push('            panic!("{:?}", __boring_test_err);');
			out.push("        }");
			out.push("    });");
			out.push("}");
			return out;
		}
		if (exprHooks != null) {
			exprHooks.setFallible(false, null, null, null);
			exprHooks.setReturnTypeName("()");
		}
		var body = requireFunctionBody(cls, f, fn);
		var out:Array<String> = [
			"#[test]",
			"fn " + snake + "() {",
			'    testlib::run("' + escapeRustString(id) + '", "' + escapeRustString(runnerName) + '", || {'
		];
		var i = 0;
		while (i < body.length) {
			out.push("    " + body[i]);
			i = i + 1;
		}
		out.push("    });");
		out.push("}");
		return out;
	}

	// ------------------------------------------------------------------
	// Enum lowering
	// ------------------------------------------------------------------

	public function enumDecl(en:IrEnumDecl):String {
		var sorted = en.ctors.copy();
		sorted.sort(function(a:IrEnumCtor, b:IrEnumCtor):Int {
			if (a.index < b.index) return -1;
			if (a.index > b.index) return 1;
			return 0;
		});
		var allPlain = true;
		var allEnumEq = true;
		var allEnumHash = true;
		var hasEnumFloat = false;
		var i = 0;
		while (i < sorted.length) {
			var o = sorted[i];
			if (o.args.length > 0) {
				allPlain = false;
			}
			var j = 0;
			while (j < o.args.length) {
				var argTy = o.args[j].ty;
				if (!types.isEqType(argTy)) allEnumEq = false;
				if (!types.isHashType(argTy)) allEnumHash = false;
				if (RustType.isDirectFloatType(argTy)) hasEnumFloat = true;
				j = j + 1;
			}
			i = i + 1;
		}
		var deriveDefault = allPlain && sorted.length > 0;
		var deriveAttr = allPlain
			? "#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash" + (deriveDefault ? ", Default" : "") + ")]"
			: "#[derive(Debug, Clone, PartialEq" + (allEnumEq ? ", Eq" : "") + (allEnumHash ? ", Hash" : "") + ")]";
		var isCyclic = types.hasDirectEnumCycle(en);
		var enumTypeParams:Array<String> = [];
		for (tp in en.typeParams) {
			enumTypeParams.push(tp.name);
		}
		var enumHeaderParams = enumTypeParams.length > 0 ? "<" + enumTypeParams.join(", ") + ">" : "";
		var lines:Array<String> = [deriveAttr, "pub enum " + en.name + enumHeaderParams + " {"];
		i = 0;
		while (i < sorted.length) {
			var o = sorted[i];
			if (o.args.length == 0) {
				if (deriveDefault && i == 0) {
					lines.push("    #[default]");
				}
				lines.push("    " + RustImports.toUpperCamelCase(o.name) + ",");
			} else {
				var params:Array<String> = [];
				var j = 0;
				while (j < o.args.length) {
					var arg = o.args[j];
					var fTy = isCyclic ? types.recursiveEnumField(arg.ty, en) : types.of(arg.ty);
					params.push(RustImports.toSnakeCase(arg.name) + ": " + fTy);
					j = j + 1;
				}
				lines.push("    " + RustImports.toUpperCamelCase(o.name) + " { " + params.join(", ") + " },");
			}
			i = i + 1;
		}
		var enModule = moduleOfFullName(en.fullName);
		var growth = state.enumGrowthFor(en.name, enModule);
		var maxIndex = sorted.length > 0 ? sorted[sorted.length - 1].index + 1 : 0;
		if (growth != null) {
			i = 0;
			while (i < growth.length) {
				lines.push("    " + growth[i].variant + "(Box<" + growth[i].calleePath + ">),");
				i = i + 1;
			}
		}
		lines.push("}");

		if (allPlain) {
			var allVariants:Array<String> = [];
			var vi = 0;
			while (vi < sorted.length) {
				allVariants.push("Self::" + RustImports.toUpperCamelCase(sorted[vi].name));
				vi = vi + 1;
			}
			lines.push("impl" + enumHeaderParams + " " + en.name + enumHeaderParams + " {");
			lines.push("    pub fn all_variants() -> &'static [Self] {");
			lines.push("        &[" + allVariants.join(", ") + "]");
			lines.push("    }");
			lines.push("}");
		}

		if (hasEnumFloat) {
			lines.push("impl core::hash::Hash for " + en.name + " {");
			lines.push("    fn hash<H: core::hash::Hasher>(&self, state: &mut H) {");
			lines.push("        match self {");
			i = 0;
			while (i < sorted.length) {
				var o = sorted[i];
				var variant = RustImports.toUpperCamelCase(o.name);
				if (o.args.length == 0) {
					lines.push("            " + en.name + "::" + variant + " => {},");
				} else {
					var pNames:Array<String> = [];
					var j = 0;
					while (j < o.args.length) {
						pNames.push(RustImports.toSnakeCase(o.args[j].name));
						j = j + 1;
					}
					lines.push("            " + en.name + "::" + variant + " { " + pNames.join(", ") + " } => {");
					j = 0;
					while (j < o.args.length) {
						var fn = pNames[j];
						var at = o.args[j].ty;
						var stmt = if (RustType.isDirectFloatType(at)) {
							"core::hash::Hash::hash(&" + RustType.canonicalFloatHashBits(fn, true) + ", state)";
						} else if (RustType.isNullableFloatType(at)) {
							nullableFloatHash(fn);
						} else {
							fn + ".hash(state)";
						};
						lines.push("                " + stmt + ";");
						j = j + 1;
					}
					lines.push("            }");
				}
				i = i + 1;
			}
			if (growth != null) {
				lines.push("            _ => {},");
			}
			lines.push("        }");
			lines.push("    }");
			lines.push("}");
		}

		var cmpBounds:Array<String> = [];
		for (tp in enumTypeParams) {
			cmpBounds.push(tp + ": PartialEq");
		}
		var cmpFnParams = cmpBounds.length > 0 ? "<" + cmpBounds.join(", ") + ">" : "";
		var cmpArgType = "&" + en.name + enumHeaderParams;
		if (allPlain) {
			lines.push("");
			lines.push("pub fn compare_" + RustImports.toSnakeCase(en.name) + cmpFnParams + "(a: " + cmpArgType + ", b: " + cmpArgType + ") -> i32 {");
			lines.push("    if a == b { return 0; }");
			lines.push("    fn rank" + enumHeaderParams + "(v: " + cmpArgType + ") -> i32 {");
			lines.push(sorted.length == 0 && (growth == null || growth.length == 0) ? "        match *v {" : "        match v {");
			i = 0;
			while (i < sorted.length) {
				var o = sorted[i];
				lines.push("            " + en.name + "::" + RustImports.toUpperCamelCase(o.name) + " => " + o.index + ",");
				i = i + 1;
			}
			if (growth != null) {
				i = 0;
				while (i < growth.length) {
					lines.push("            " + en.name + "::" + growth[i].variant + "(_) => " + maxIndex + ",");
					i = i + 1;
				}
			}
			lines.push("        }");
			lines.push("    }");
			lines.push("    rank(a) - rank(b)");
			lines.push("}");
		} else {
			lines.push("");
			lines.push("pub fn compare_" + RustImports.toSnakeCase(en.name) + cmpFnParams + "(a: " + cmpArgType + ", b: " + cmpArgType + ") -> i32 {");
			lines.push("    if a == b { return 0; }");
			lines.push("    fn rank" + enumHeaderParams + "(v: " + cmpArgType + ") -> i32 {");
			lines.push("        match v {");
			i = 0;
			while (i < sorted.length) {
				var o = sorted[i];
				var variant = RustImports.toUpperCamelCase(o.name);
				if (o.args.length == 0) {
					lines.push("            " + en.name + "::" + variant + " => " + o.index + ",");
				} else {
					lines.push("            " + en.name + "::" + variant + " { .. } => " + o.index + ",");
				}
				i = i + 1;
			}
			if (growth != null) {
				i = 0;
				while (i < growth.length) {
					lines.push("            " + en.name + "::" + growth[i].variant + "(_) => " + maxIndex + ",");
					i = i + 1;
				}
			}
			lines.push("        }");
			lines.push("    }");
			lines.push("    let r = rank(a) - rank(b);");
			lines.push("    if r != 0 { return r; }");
			lines.push("    match (a, b) {");
			i = 0;
			while (i < sorted.length) {
				var o = sorted[i];
				if (o.args.length > 0) {
					var variant = RustImports.toUpperCamelCase(o.name);
					var aNames:Array<String> = [];
					var bNames:Array<String> = [];
					var j = 0;
					while (j < o.args.length) {
						var fn = RustImports.toSnakeCase(o.args[j].name);
						aNames.push(fn + ": __a" + j);
						bNames.push(fn + ": __b" + j);
						j = j + 1;
					}
					lines.push("        (" + en.name + "::" + variant + " { " + aNames.join(", ") + " }, " + en.name + "::" + variant + " { " + bNames.join(", ") + " }) => {");
					j = 0;
					while (j < o.args.length) {
						var cmpExpr = scalarCompareExpr(o.args[j].ty, "__a" + j, "__b" + j);
						if (cmpExpr != null) {
							lines.push("            let __c = " + cmpExpr + ";");
							lines.push("            if __c != 0 { return __c; }");
						}
						j = j + 1;
					}
					lines.push("            0");
					lines.push("        }");
				}
				i = i + 1;
			}
			if (sorted.length > 1 || (growth != null && growth.length > 0)) {
				lines.push("        _ => 0,");
			}
			lines.push("    }");
			lines.push("}");
		}

		lines.push("");
		var displayBounds:Array<String> = [];
		for (tp in enumTypeParams) {
			displayBounds.push(tp + ": core::fmt::Display + core::fmt::Debug");
		}
		var implHeader = enumTypeParams.length > 0
			? "impl<" + displayBounds.join(", ") + "> " + en.name + enumHeaderParams + " {"
			: "impl " + en.name + " {";
		lines.push(implHeader);
		lines.push("    pub fn to_string(&self) -> String {");
		lines.push(sorted.length == 0 ? "        match *self {" : "        match self {");
		i = 0;
		while (i < sorted.length) {
			var o = sorted[i];
			var variant = RustImports.toUpperCamelCase(o.name);
			if (o.args.length == 0) {
				lines.push("            " + en.name + "::" + variant + ' => "' + o.name + '".to_string(),');
			} else {
				var params:Array<String> = [];
				var fmtPairs:Array<String> = [];
				var values:Array<String> = [];
				var j = 0;
				while (j < o.args.length) {
					var p = RustImports.toSnakeCase(o.args[j].name);
					params.push(p);
					fmtPairs.push(p + "={}");
					values.push(enumOperand(o.args[j].ty, p, 0, true));
					j = j + 1;
				}
				lines.push("            " + en.name + "::" + variant + " { " + params.join(", ") + ' } => format!("'
					+ o.name + "(" + fmtPairs.join(", ") + ')", ' + values.join(", ") + "),");
			}
			i = i + 1;
		}
		if (growth != null) {
			i = 0;
			while (i < growth.length) {
				lines.push("            " + en.name + "::" + growth[i].variant + '(inner) => format!("{:?}", inner),');
				i = i + 1;
			}
		}
		lines.push("        }");
		lines.push("    }");
		lines.push("}");

		var dispHeader = enumTypeParams.length > 0
			? "impl<" + displayBounds.join(", ") + "> std::fmt::Display for " + en.name + enumHeaderParams + " {"
			: "impl std::fmt::Display for " + en.name + " {";
		lines.push(dispHeader);
		lines.push("    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {");
		lines.push('        write!(f, "{}", Self::to_string(self))');
		lines.push("    }");
		lines.push("}");

		if (enModule == "std.FsError" && en.name == "FsError") {
			RustEmissionState.addUniqueString(state.shimsUsed, "std.Fs");
			var hostError = "crate::runtime::fs::FsError";
			var hostKind = "crate::runtime::fs::FsErrorKind";
			var kinds = ["NotFound", "PermissionDenied", "NotDirectory", "IsDirectory", "AlreadyExists", "InvalidInput", "Unavailable", "Other"];
			lines.push("");
			lines.push("impl From<" + hostError + "> for " + en.name + " {");
			lines.push("    fn from(error: " + hostError + ") -> Self {");
			lines.push("        match error.kind {");
			i = 0;
			while (i < kinds.length) {
				var kind = kinds[i];
				var opt = optionNamed(sorted, kind);
				if (opt != null) {
					var flds:Array<String> = [];
					var j = 0;
					while (j < opt.args.length) {
						var sn = RustImports.toSnakeCase(opt.args[j].name);
						flds.push(sn + ": error." + sn);
						j = j + 1;
					}
					lines.push("            " + hostKind + "::" + kind + " => " + en.name + "::" + RustImports.toUpperCamelCase(opt.name) + " { " + flds.join(", ") + " },");
				}
				i = i + 1;
			}
			lines.push("        }");
			lines.push("    }");
			lines.push("}");
		}

		return lines.join("\n");
	}

	// ------------------------------------------------------------------
	// Typedef lowering
	// ------------------------------------------------------------------

	public function typedefDecl(def:IrTypedefDecl):Null<String> {
		var defTypeParams:Array<String> = [];
		for (tp in def.typeParams) {
			defTypeParams.push(tp.name);
		}
		var defHeaderParams = defTypeParams.length > 0 ? "<" + defTypeParams.join(", ") + ">" : "";
		return switch (def.target) {
			case TAnon(_, anonFields):
				var fields = PolicyQueries.sortedAnonFields(anonFields);
				var fieldLines:Array<String> = [];
				var fieldsHash = true;
				var fieldsEq = true;
				var fieldsPartialEq = true;
				var fieldsDebug = true;
				var hasRecordFloat = false;
				var allRecordHashWithFloat = true;
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					fieldLines.push("    pub " + RustImports.toSnakeCase(f.name) + ": " + types.of(f.ty) + ",");
					if (!types.isHashType(f.ty)) fieldsHash = false;
					if (!types.isEqType(f.ty)) fieldsEq = false;
					if (!types.isPartialEqType(f.ty)) fieldsPartialEq = false;
					if (!isDebugTypeDepth(f.ty, 0, null)) fieldsDebug = false;
					if (RustType.isDirectFloatType(f.ty) || RustType.isNullableFloatType(f.ty)) hasRecordFloat = true;
					if (!types.isHashTypeWithFloat(f.ty)) allRecordHashWithFloat = false;
					i = i + 1;
				}
				var deriveTraits:Array<String> = fieldsDebug ? ["Debug", "Clone"] : ["Clone"];
				if (isAllCopy(fields)) deriveTraits.push("Copy");
				if (isAllDefaultAnon(fields)) deriveTraits.push("Default");
				if (fieldsPartialEq) deriveTraits.push("PartialEq");
				if (fieldsPartialEq && fieldsEq) deriveTraits.push("Eq");
				if (fieldsPartialEq && fieldsHash) deriveTraits.push("Hash");
				var structStr = "#[derive(" + deriveTraits.join(", ") + ")]\npub struct " + def.name + defHeaderParams + " {\n" + fieldLines.join("\n") + "\n}";

				var recordHashImpl = "";
				if (!fieldsHash && (hasRecordFloat || allRecordHashWithFloat) && allRecordHashWithFloat && fieldsPartialEq) {
					var eqBounds:Array<String> = [];
					var hashBounds:Array<String> = [];
					for (tp in defTypeParams) {
						eqBounds.push(tp + ": Eq");
						hashBounds.push(tp + ": core::hash::Hash");
					}
					var eqImplHeader = eqBounds.length > 0
						? "impl<" + eqBounds.join(", ") + "> Eq for " + def.name + defHeaderParams + " {}"
						: "impl Eq for " + def.name + " {}";
					var hashImplHeader = hashBounds.length > 0
						? "impl<" + hashBounds.join(", ") + "> core::hash::Hash for " + def.name + defHeaderParams + " {"
						: "impl core::hash::Hash for " + def.name + " {";
					var rLines:Array<String> = [
						"",
						"",
						eqImplHeader,
						hashImplHeader,
						"    fn hash<H: core::hash::Hasher>(&self, state: &mut H) {"
					];
					i = 0;
					while (i < fields.length) {
						var rf = fields[i];
						var rfname = RustImports.toSnakeCase(rf.name);
						var stmt = if (RustType.isDirectFloatType(rf.ty)) {
							"core::hash::Hash::hash(&" + RustType.canonicalFloatHashBits("self." + rfname, false) + ", state)";
						} else if (RustType.isNullableFloatType(rf.ty)) {
							nullableFloatHash("self." + rfname);
						} else {
							"self." + rfname + ".hash(state)";
						};
						rLines.push("        " + stmt + ";");
						i = i + 1;
					}
					rLines.push("    }");
					rLines.push("}");
					recordHashImpl = rLines.join("\n");
				}

				if (isStructKeyCandidate(fields)) {
					var fnName = "compare_" + RustImports.toSnakeCase(def.name);
					var cmpBounds:Array<String> = [];
					for (tp in defTypeParams) {
						cmpBounds.push(tp + ": PartialEq");
					}
					var cmpFnParams = cmpBounds.length > 0 ? "<" + cmpBounds.join(", ") + ">" : "";
					var cmpArgType = "&" + def.name + defHeaderParams;
					var cmpLines:Array<String> = ["pub fn " + fnName + cmpFnParams + "(a: " + cmpArgType + ", b: " + cmpArgType + ") -> i32 {"];
					i = 0;
					while (i < fields.length) {
						var f = fields[i];
						var fSnake = RustImports.toSnakeCase(f.name);
						var cmpFs = StringTools.startsWith(fSnake, "r#") ? fSnake.substr(2) : fSnake;
						var expr = scalarCompareExpr(f.ty, "a." + fSnake, "b." + fSnake);
						if (expr != null) {
							cmpLines.push("    let cmp_" + cmpFs + " = " + expr + ";");
							cmpLines.push("    if cmp_" + cmpFs + " != 0 { return cmp_" + cmpFs + "; }");
						}
						i = i + 1;
					}
					cmpLines.push("    0");
					cmpLines.push("}");
					return structStr + recordHashImpl + "\n\n" + cmpLines.join("\n");
				}
				structStr + recordHashImpl;
			case TTypedef(_, _, _, _):
				"pub type " + def.name + defHeaderParams + " = " + types.of(def.target) + ";";
			case TFn(_, _):
				"pub type " + def.name + defHeaderParams + " = " + types.of(def.target) + ";";
			default:
				null;
		};
	}

	// ------------------------------------------------------------------
	// Derive eligibility queries (Clone, Debug, Default, Copy, Key)
	// ------------------------------------------------------------------

	public function isRecordModule(module:String):Bool {
		return types.isRecordModule(module);
	}

	function isAllClone(fields:Array<IrField>, root:Null<IrClassDecl> = null):Bool {
		var i = 0;
		while (i < fields.length) {
			if (!isCloneTypeDepth(fields[i].ty, 0, root)) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	function isAllDebug(fields:Array<IrField>, root:Null<IrClassDecl> = null):Bool {
		var i = 0;
		while (i < fields.length) {
			if (!isDebugTypeDepth(fields[i].ty, 0, root)) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	function isAllDefault(fields:Array<IrField>, root:Null<IrClassDecl> = null):Bool {
		var i = 0;
		while (i < fields.length) {
			if (!isDefaultRustType(types.of(fields[i].ty))) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	function isAllDefaultAnon(fields:Array<bir.IrTypes.IrAnonField>):Bool {
		var i = 0;
		while (i < fields.length) {
			if (!isDefaultRustType(types.of(fields[i].ty))) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	static function isIdentChar(ch:Int):Bool {
		return (ch >= 48 && ch <= 57) || (ch >= 65 && ch <= 90) || (ch >= 97 && ch <= 122) || ch == 95;
	}

	static function isLowerBareIdent(s:String):Bool {
		if (s.length == 0) return false;
		var first = s.charCodeAt(0);
		if (first == null || !((first >= 97 && first <= 122) || first == 95)) return false;
		var i = 1;
		while (i < s.length) {
			var ch = s.charCodeAt(i);
			if (ch == null || !isIdentChar(ch)) return false;
			i = i + 1;
		}
		return true;
	}

	static function containsWord(haystack:String, word:String):Bool {
		var start = 0;
		while (start <= haystack.length - word.length) {
			var idx = haystack.indexOf(word, start);
			if (idx < 0) return false;
			var beforeOk = idx == 0 || !isIdentChar(haystack.charCodeAt(idx - 1));
			var afterIdx = idx + word.length;
			var afterOk = afterIdx >= haystack.length || !isIdentChar(haystack.charCodeAt(afterIdx));
			if (beforeOk && afterOk) return true;
			start = idx + 1;
		}
		return false;
	}

	static function replaceWordDot(haystack:String, word:String, replacement:String):String {
		var needle = word + ".";
		var buf = new StringBuf();
		var pos = 0;
		while (pos < haystack.length) {
			var idx = haystack.indexOf(needle, pos);
			if (idx < 0) {
				buf.add(haystack.substr(pos));
				break;
			}
			var beforeOk = idx == 0 || !isIdentChar(haystack.charCodeAt(idx - 1));
			if (beforeOk) {
				buf.add(haystack.substr(pos, idx - pos));
				buf.add(replacement + ".");
				pos = idx + needle.length;
			} else {
				buf.add(haystack.substr(pos, idx - pos + 1));
				pos = idx + 1;
			}
		}
		return buf.toString();
	}

	static function isDefaultRustType(rt:String):Bool {
		return rt == "i32" || rt == "u32" || rt == "i64" || rt == "u64" || rt == "f32" || rt == "f64"
			|| rt == "bool" || rt == "String" || rt == "UString" || rt == "crate::TiqianFloat"
			|| StringTools.startsWith(rt, "Vec<") || StringTools.startsWith(rt, "Option<")
			|| StringTools.startsWith(rt, "HashMap<") || StringTools.startsWith(rt, "SharedSlice<")
			|| StringTools.startsWith(rt, "SortedMapTable<") || StringTools.startsWith(rt, "SortedSetTable<");
	}

	function isDebugTypeDepth(t:Null<IrType>, depth:Int, root:Null<IrClassDecl>):Bool {
		if (t == null || depth > 8) {
			return false;
		}
		return switch (view.follow(t)) {
			case TBool | TInt(_) | TFloat(_) | TString | TVoid | TParam(_): true;
			case TNull(inner): isDebugTypeDepth(inner, depth + 1, root);
			case TClass(fullName, params):
				if (fullName == "Array" || fullName == "haxe.ds.Map" || fullName == "Map") {
					var i = 0;
					while (i < params.length) {
						if (!isDebugTypeDepth(params[i], depth + 1, root)) return false;
						i = i + 1;
					}
					return true;
				}
				var cls = view.getClass(fullName);
				if (cls == null) {
					return false;
				}
				if (isInterfaceClass(cls)) {
					return isSharedInterface(cls) || hasString(state.sealedCloneInterfaces, classModuleOf(cls) + "::" + cls.name);
				}
				if (isDataClass(cls)) {
					if (root != null && cls.fullName == root.fullName) {
						return true;
					}
					var i = 0;
					while (i < cls.fields.length) {
						if (funcOfField(cls.fields[i]) == null && !isDebugTypeDepth(cls.fields[i].ty, depth + 1, root)) {
							return false;
						}
						i = i + 1;
					}
					return true;
				}
				false;
			case TEnum(_, params):
				var i = 0;
				while (i < params.length) {
					if (!isDebugTypeDepth(params[i], depth + 1, root)) return false;
					i = i + 1;
				}
				true;
			case TTypedef(_, _, _, target):
				isDebugTypeDepth(target, depth + 1, root);
			case TAnon(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (!isDebugTypeDepth(fields[i].ty, depth + 1, root)) return false;
					i = i + 1;
				}
				true;
			case TAbstract(_, params, underlying):
				if (params.length > 0) {
					var i = 0;
					while (i < params.length) {
						if (!isDebugTypeDepth(params[i], depth + 1, root)) return false;
						i = i + 1;
					}
				}
				isDebugTypeDepth(underlying, depth + 1, root);
			default:
				false;
		};
	}

	public function isCloneableClass(cls:IrClassDecl):Bool {
		var key = "C:" + classModuleOf(cls) + "::" + cls.name;
		var cached = getBoolFlag(cloneClassCache, key);
		if (cached != null) {
			return cached;
		}
		if (getBoolFlag(cloneClassVisiting, key) == true) {
			cloneHitCycle = true;
			return true;
		}
		setBoolFlag(cloneClassVisiting, key, true);
		var result = true;
		if (isInterfaceClass(cls)) {
			result = hasString(state.sealedCloneInterfaces, classModuleOf(cls) + "::" + cls.name) || isSharedInterface(cls);
		} else {
			var i = 0;
			while (i < cls.fields.length) {
				var f = cls.fields[i];
				if (funcOfField(f) == null && !isCloneTypeDepth(f.ty, 0, cls)) {
					result = false;
					break;
				}
				i = i + 1;
			}
		}
		setBoolFlag(cloneClassVisiting, key, false);
		setBoolFlag(cloneClassCache, key, result);
		return result;
	}

	function isCloneTypeDepth(t:Null<IrType>, depth:Int, root:Null<IrClassDecl>):Bool {
		if (t == null) {
			return false;
		}
		if (depth > 8) {
			cloneHitDepthCap = true;
			return false;
		}
		return switch (view.follow(t)) {
			case TBool | TInt(_) | TFloat(_) | TString | TVoid | TParam(_): true;
			case TInterface(_, _): true;
			case TNull(inner): isCloneTypeDepth(inner, depth + 1, root);
			case TClass(fullName, params):
				if (fullName == "Array" || fullName == "haxe.ds.Map" || fullName == "Map" || fullName == "StringBuf" || fullName == "haxe.io.Bytes") {
					var i = 0;
					while (i < params.length) {
						if (!isCloneTypeDepth(params[i], depth + 1, root)) return false;
						i = i + 1;
					}
					return true;
				}
				var cls = view.getClass(fullName);
				if (cls == null) {
					return false;
				}
				if (usesHandleIdentity(cls)) {
					return true;
				}
				if (root != null && cls.fullName == root.fullName) {
					return true;
				}
				if (isInterfaceClass(cls)) {
					return true;
				}
				var i = 0;
				while (i < cls.fields.length) {
					var f = cls.fields[i];
					if (funcOfField(f) == null && !isCloneTypeDepth(f.ty, depth + 1, root)) {
						return false;
					}
					i = i + 1;
				}
				true;
			case TEnum(_, params):
				var i = 0;
				while (i < params.length) {
					if (!isCloneTypeDepth(params[i], depth + 1, root)) return false;
					i = i + 1;
				}
				true;
			case TTypedef(_, _, _, target):
				isCloneTypeDepth(target, depth + 1, root);
			case TAnon(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (!isCloneTypeDepth(fields[i].ty, depth + 1, root)) return false;
					i = i + 1;
				}
				true;
			case TAbstract(_, params, underlying):
				var i = 0;
				while (i < params.length) {
					if (!isCloneTypeDepth(params[i], depth + 1, root)) return false;
					i = i + 1;
				}
				isCloneTypeDepth(underlying, depth + 1, root);
			default:
				false;
		};
	}

	function isAllCopy(fields:Array<IrAnonField>):Bool {
		var i = 0;
		while (i < fields.length) {
			if (!isTypeCopy(fields[i].ty)) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	function isTypeCopy(t:IrType):Bool {
		return switch (view.follow(t)) {
			case TBool | TInt(_) | TFloat(_): true;
			case TNull(inner): isTypeCopy(inner);
			case TTypedef(_, _, _, target):
				switch (view.follow(target)) {
					case TAnon(_, fields): isAllCopy(fields);
					default: false;
				}
			case TAnon(_, fields): isAllCopy(fields);
			default: false;
		};
	}

	function isStructKeyCandidate(fields:Array<IrAnonField>):Bool {
		if (fields.length == 0) {
			return false;
		}
		var i = 0;
		while (i < fields.length) {
			if (!isFieldKeyCandidate(fields[i].ty)) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	function isFieldKeyCandidate(t:IrType):Bool {
		return switch (view.follow(t)) {
			case TInt(_) | TBool | TString: true;
			case TTypedef(_, _, _, target):
				switch (view.follow(target)) {
					case TAnon(_, innerFields): isStructKeyCandidate(innerFields);
					default: false;
				}
			default: false;
		};
	}

	public function argIsMutated(body:Null<IrExpr>, name:String):Bool {
		return ownership != null && ownership.argIsMutated(body, name);
	}
}
