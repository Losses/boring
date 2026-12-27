package brbr.targets.swift;

import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrMetaEntry;
import bir.IrAst.IrTypeDecl;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;

typedef SwiftBridge = {
	/** The Swift type the bridged abstract renders as. */
	var native:String;
	/** The Haxe source type name/path the bridge converts from. */
	var sourceName:String;
	/** The resolved IR type the bridge converts from. */
	var source:IrType;
	/** The value expression template ($0 is the converted argument). */
	var value:String;
	/** The lifetime bracket, or null for a plain value conversion. */
	var scope:Null<String>;
	/** The argument expression inside the bracket ($1 is the bound name). */
	var argument:Null<String>;
}

/**
 * Declaration-side interface for C interop on the Swift target.
 *
 * Handles `:swiftImport`, `:swiftNativeType`, `:swiftBridge`, `:swiftName`,
 * and `:swiftLabels` metadata as well as ARC-managed release guards and
 * target support types (`swift.Out`, `swift.Buffer`, `swift.ConstBuffer`,
 * `swift.Opaque`, `swift.RawPointer`).
 *
 * Pure Boring migration of `legacy Swift compiler/SwiftInterop.hx`:
 * instance-based `declaredSwiftConstants` registry, zero generic map APIs,
 * zero macro APIs.
 */
class SwiftInterop {
	public static final IMPORT_META = ":swiftImport";
	public static final NATIVE_TYPE_META = ":swiftNativeType";
	public static final BRIDGE_META = ":swiftBridge";
	public static final NAME_META = ":swiftName";
	public static final LABELS_META = ":swiftLabels";

	public static final OUT_MODULE = "swift.Out";
	public static final BUFFER_MODULE = "swift.Buffer";
	public static final CONST_BUFFER_MODULE = "swift.ConstBuffer";
	public static final OPAQUE_MODULE = "swift.Opaque";
	public static final RAW_POINTER_MODULE = "swift.RawPointer";

	static final ARC_MANAGED_RELEASE:Array<String> = [
		"CFRelease",
		"CFRetain",
		"CGContextRelease",
		"CGColorSpaceRelease",
		"CGPathRelease"
	];

	final declaredSwiftConstants:Array<String>;

	public function new() {
		this.declaredSwiftConstants = [];
	}

	public function reset():Void {
		while (declaredSwiftConstants.length > 0) {
			declaredSwiftConstants.pop();
		}
	}

	public function hasConstant(name:String):Bool {
		return declaredSwiftConstants.indexOf(name) >= 0;
	}

	public static function isArcManagedRelease(name:String):Bool {
		return ARC_MANAGED_RELEASE.indexOf(name) >= 0;
	}

	/** Returns deduplicated declaration-scoped @:swiftImport module names on a class. */
	public static function importNamesOfClass(cls:IrClassDecl):Array<String> {
		return stringParams(cls.meta, IMPORT_META);
	}

	static function moduleOf(fullName:String):String {
		var dot = fullName.lastIndexOf(".");
		return dot < 0 ? fullName : fullName.substr(0, dot);
	}

	static function classFullNameOf(ty:Null<IrType>, symtab:IrSymtab):Null<String> {
		if (ty == null) {
			return null;
		}
		return switch (IrQueries.follow(IrQueries.unwrapNull(ty, symtab), symtab)) {
			case TClass(fullName, _) | TInterface(fullName, _): fullName;
			case _: null;
		};
	}

	/** Whether the parameter is the Swift target's out-parameter wrapper. */
	public static function isOutParam(ty:Null<IrType>, symtab:IrSymtab):Bool {
		var name = classFullNameOf(ty, symtab);
		return name != null && (name == OUT_MODULE || moduleOf(name) == OUT_MODULE);
	}

	/** Whether the parameter is a mutable C buffer. */
	public static function isMutableBuffer(ty:Null<IrType>, symtab:IrSymtab):Bool {
		var name = classFullNameOf(ty, symtab);
		return name != null && (name == BUFFER_MODULE || moduleOf(name) == BUFFER_MODULE);
	}

	/** Whether the parameter is a read-only C buffer. */
	public static function isConstBuffer(ty:Null<IrType>, symtab:IrSymtab):Bool {
		var name = classFullNameOf(ty, symtab);
		return name != null && (name == CONST_BUFFER_MODULE || moduleOf(name) == CONST_BUFFER_MODULE);
	}

	/** Whether the declaration is a support type with no Swift declaration. */
	public static function isSupportClass(cls:IrClassDecl):Bool {
		var mod = moduleOf(cls.fullName);
		return cls.fullName == BUFFER_MODULE || mod == BUFFER_MODULE
			|| cls.fullName == CONST_BUFFER_MODULE || mod == CONST_BUFFER_MODULE
			|| cls.fullName == OPAQUE_MODULE || mod == OPAQUE_MODULE;
	}

	/** The Swift spelling an extern class declares for opaque C values. */
	public static function nativeTypeOfClass(cls:IrClassDecl, ctx:CompileContext):Null<String> {
		var params = stringParams(cls.meta, NATIVE_TYPE_META);
		if (params.length == 0) {
			return null;
		}
		if (params.length != 1 || params[0].length == 0) {
			ctx.error(NATIVE_TYPE_META + " takes exactly one non-empty Swift type spelling", cls.span);
			return null;
		}
		if (StringTools.contains(params[0], "$T") && cls.typeParams.length == 0) {
			ctx.error(NATIVE_TYPE_META + " uses $T but " + cls.name + " has no type parameter", cls.span);
			return null;
		}
		return params[0];
	}

	/** Replaces the element placeholder in a class native-type spelling. */
	public static function applyNativeType(template:String, params:Array<IrType>, render:IrType->String):String {
		if (!StringTools.contains(template, "$T") || params.length == 0) {
			return template;
		}
		return StringTools.replace(template, "$T", render(params[0]));
	}

	/** A plain local or field is addressable; a call or literal is not. */
	public static function isStableLValue(expr:IrExpr):Bool {
		return switch (expr.kind) {
			case ELocal(_): true;
			case EField(_, _, _): true;
			case _: false;
		};
	}

	/**
	 * The Swift spelling of an abstract that wraps a Haxe representation
	 * for a C boundary, or null when the abstract keeps its underlying
	 * rendering.
	 */
	public static function nativeTypeName(abs:IrAbstractDecl, ctx:CompileContext):Null<String> {
		var params = stringParams(abs.meta, NATIVE_TYPE_META);
		if (params.length == 0) {
			return null;
		}
		if (params.length != 1 || params[0].length == 0) {
			ctx.error(NATIVE_TYPE_META + " takes exactly one non-empty Swift type spelling", abs.span);
			return null;
		}
		return params[0];
	}

	/**
	 * The conversion an extern parameter's native-type abstract declares for
	 * one Haxe value type, or null when the parameter is not a bridged boundary.
	 */
	public function bridgeOf(paramType:Null<IrType>, view:IrView, ctx:CompileContext):Null<SwiftBridge> {
		if (paramType == null) {
			return null;
		}
		var unwrapped = IrQueries.unwrapNull(paramType, view.symtab);
		var absFullName:Null<String> = switch (IrQueries.follow(unwrapped, view.symtab)) {
			case TAbstract(fullName, _, _): fullName;
			case _: null;
		};
		if (absFullName == null) {
			return null;
		}
		var abs = view.getAbstract(absFullName);
		if (abs == null) {
			return null;
		}
		var native = nativeTypeName(abs, ctx);
		if (native == null) {
			return null;
		}
		var params = stringParams(abs.meta, BRIDGE_META);
		if (params.length == 0) {
			return null;
		}
		if (params.length < 2 || params.length > 4) {
			ctx.error(BRIDGE_META + " takes (sourceType, valueExpression[, scopeExpression, argumentExpression])", abs.span);
			return null;
		}
		var sourceName = params[0];
		var source = resolveSourceType(sourceName, view, ctx, abs);
		var scope = params.length >= 3 ? params[2] : null;
		var argument = params.length >= 4 ? params[3] : null;
		var valueTemplate = params[1];
		var hasValue = StringTools.contains(valueTemplate, "$0");
		var isIdentifier = ~/^[A-Za-z_][A-Za-z0-9_]*$/.match(valueTemplate);
		if (!hasValue && !isIdentifier) {
			ctx.error("value template must reference $0 or be a declared Swift constant", abs.span);
		}
		if (!hasValue && isIdentifier && !hasConstant(valueTemplate)) {
			ctx.error("no declaration for Swift constant " + valueTemplate, abs.span);
		}
		if (scope != null && (!StringTools.contains(scope, "$body") || !StringTools.contains(scope, "$1"))) {
			ctx.error(BRIDGE_META + " scope expression must contain $1 (bound value) and $body (enclosing expression)", abs.span);
		}
		if (scope != null && argument == null) {
			ctx.error(BRIDGE_META + " scope expression needs the fourth argument expression that names $1", abs.span);
		}
		return {
			native: native,
			sourceName: sourceName,
			source: source,
			value: valueTemplate,
			scope: scope,
			argument: argument
		};
	}

	/** The converted value expression: the bridge's value template with `$0` replaced. */
	public static function applyValue(bridge:SwiftBridge, text:String):String {
		return StringTools.replace(bridge.value, "$0", text);
	}

	/** The argument expression inside the bridge's bracket. */
	public static function applyArgument(bridge:SwiftBridge, bound:String):String {
		return bridge.argument == null ? bound : StringTools.replace(bridge.argument, "$1", bound);
	}

	/** The enclosing expression wrapped in the bridge's lifetime bracket. */
	public static function wrapScope(scope:String, value:String, bound:String, body:String):String {
		var scoped = StringTools.replace(StringTools.replace(scope, "$0", value), "$1", bound);
		return StringTools.replace(scoped, "$body", body);
	}

	/** Module names one declaration asks the generated file to import. */
	public static function moduleImports(cls:IrClassDecl, ctx:CompileContext):Array<String> {
		var params = stringParams(cls.meta, IMPORT_META);
		var out:Array<String> = [];
		var i = 0;
		while (i < params.length) {
			var name = params[i];
			if (name.length == 0) {
				ctx.error(IMPORT_META + " requires a non-empty module name", cls.span);
			} else if (!~/^[A-Za-z_][A-Za-z0-9_]*$/.match(name)) {
				ctx.error(IMPORT_META + " module name must be a Swift module identifier: " + name, cls.span);
			} else if (out.indexOf(name) < 0) {
				out.push(name);
			}
			i = i + 1;
		}
		return out;
	}

	/**
	 * The Swift argument labels a marked extern static declares, in
	 * declaration order, from a `|`-separated spelling.
	 */
	public static function labelNames(field:IrField, ctx:CompileContext):Array<String> {
		var params = stringParams(field.meta, LABELS_META);
		if (params.length == 0) {
			return [];
		}
		if (params.length != 1) {
			ctx.error(LABELS_META + " takes exactly one label list", field.span);
			return [];
		}
		return params[0].length == 0 ? [] : params[0].split("|");
	}

	/** The Swift spelling a marked extern static declares, or null when it keeps its Haxe name. */
	public static function externalName(field:IrField, ctx:CompileContext):Null<String> {
		var params = stringParams(field.meta, NAME_META);
		if (params.length == 0) {
			return null;
		}
		if (params.length != 1 || params[0].length == 0) {
			ctx.error(NAME_META + " takes exactly one non-empty Swift spelling", field.span);
			return null;
		}
		return params[0];
	}

	public static function isMarkedStatic(field:IrField):Bool {
		return IrView.hasMeta(field.meta, ":topLevel") || IrView.hasMeta(field.meta, ":extension");
	}

	/**
	 * Declaration-side validation across all modules in `view.program`.
	 */
	public function validate(view:IrView, ctx:CompileContext):Void {
		reset();
		var mi = 0;
		while (mi < view.program.modules.length) {
			var mod = view.program.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				var decl:IrTypeDecl = mod.decls[di];
				switch (decl) {
					case IDClass(cls) | IDInterface(cls):
						collectConstantsFromClass(cls, ctx);
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}

		mi = 0;
		while (mi < view.program.modules.length) {
			var mod = view.program.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				var decl:IrTypeDecl = mod.decls[di];
				switch (decl) {
					case IDClass(cls) | IDInterface(cls):
						validateClass(cls, view.symtab, ctx);
					case IDAbstract(abs):
						if (IrView.hasMeta(abs.meta, IMPORT_META)) {
							ctx.error(IMPORT_META + " belongs on a class in the module whose generated file needs the import, not on abstract " + abs.name, abs.span);
						}
						nativeTypeName(abs, ctx);
						bridgeOf(TAbstract(abs.fullName, [], abs.underlying), view, ctx);
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
	}

	function collectConstantsFromClass(cls:IrClassDecl, ctx:CompileContext):Void {
		var isExtern = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN);
		var fi = 0;
		while (fi < cls.fields.length) {
			collectConstantFromField(cls.fields[fi], isExtern, ctx);
			fi = fi + 1;
		}
		var si = 0;
		while (si < cls.statics.length) {
			collectConstantFromField(cls.statics[si], isExtern, ctx);
			si = si + 1;
		}
	}

	function collectConstantFromField(field:IrField, isExtern:Bool, ctx:CompileContext):Void {
		var spelled = externalName(field, ctx);
		if (spelled != null && declaredSwiftConstants.indexOf(spelled) < 0) {
			declaredSwiftConstants.push(spelled);
		}
		if (isExtern && isMarkedStatic(field) && declaredSwiftConstants.indexOf(field.name) < 0) {
			declaredSwiftConstants.push(field.name);
		}
	}

	function validateClass(cls:IrClassDecl, symtab:IrSymtab, ctx:CompileContext):Void {
		var isExtern = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN);
		if (IrView.hasMeta(cls.meta, IMPORT_META)) {
			if (isExtern) {
				ctx.error(IMPORT_META + " belongs on the declaration whose generated file needs the import, not on " + cls.name, cls.span);
			}
			moduleImports(cls, ctx);
		}
		if (IrView.hasMeta(cls.meta, BRIDGE_META) && !brbr.policy.PolicyQueries.isSyntheticImpl(cls.name)) {
			ctx.error(BRIDGE_META + " declares a representation conversion and belongs on an abstract that wraps a C boundary", cls.span);
		}
		nativeTypeOfClass(cls, ctx);
		var fi = 0;
		while (fi < cls.fields.length) {
			validateField(cls.fields[fi], isExtern, ctx);
			fi = fi + 1;
		}
		var si = 0;
		while (si < cls.statics.length) {
			validateField(cls.statics[si], isExtern, ctx);
			si = si + 1;
		}
		if (!isExtern) {
			var bi = 0;
			while (bi < cls.fields.length) {
				validateFieldBody(cls.fields[bi], symtab, ctx);
				bi = bi + 1;
			}
			var bs = 0;
			while (bs < cls.statics.length) {
				validateFieldBody(cls.statics[bs], symtab, ctx);
				bs = bs + 1;
			}
		}
	}

	static function validateFieldBody(field:IrField, symtab:IrSymtab, ctx:CompileContext):Void {
		switch (field.kind) {
			case IFKMethod(func):
				if (func.body != null) {
					validateExpr(func.body, symtab, ctx);
				}
			case IFKVar(_, _):
				if (field.init != null) {
					validateExpr(field.init, symtab, ctx);
				}
		}
	}

	static function isNullExpr(expr:IrExpr):Bool {
		var cur = expr;
		while (true) {
			switch (cur.kind) {
				case EConst(ICNull): return true;
				case ECast(inner, _, _) | EMeta(_, inner): cur = inner;
				case _: return false;
			}
		}
	}

	static function validateExpr(expr:Null<IrExpr>, symtab:IrSymtab, ctx:CompileContext):Void {
		if (expr == null) {
			return;
		}
		switch (expr.kind) {
			case ECall(callee, args):
				var unwrapped = callee;
				while (unwrapped != null) {
					switch (unwrapped.kind) {
						case ECast(inner, _, _): unwrapped = inner;
						case EMeta(_, inner): unwrapped = inner;
						case _: break;
					}
				}
				var callName:Null<String> = switch (unwrapped.kind) {
					case EField(_, fieldName, _): fieldName;
					case ELocal(v): v.name;
					case ETypeExpr(fullName):
						var dot = fullName.lastIndexOf(".");
						dot >= 0 ? fullName.substr(dot + 1) : fullName;
					case _: null;
				};
				if (callName != null) {
					if (isArcManagedRelease(callName)) {
						ctx.error(callName + " is ARC-managed in Swift", expr.span);
					}
					if (callName == "takeRetained") {
						ctx.error("takeRetainedValue is refused by default; pass an explicit ownership annotation", expr.span);
					}
				}
				if (callee.ty != null) {
					switch (IrQueries.follow(callee.ty, symtab)) {
						case TFn(fnArgs, _):
							var pi = 0;
							while (pi < fnArgs.length && pi < args.length) {
								if (isOutParam(fnArgs[pi].ty, symtab) && !isNullExpr(args[pi]) && !isStableLValue(args[pi])) {
									ctx.error("an out parameter needs a plain local or field", args[pi].span);
								}
								pi = pi + 1;
							}
						case _:
					}
				}
				validateExpr(callee, symtab, ctx);
				var ai = 0;
				while (ai < args.length) {
					validateExpr(args[ai], symtab, ctx);
					ai = ai + 1;
				}
			case EFunction(func):
				if (func.body != null) {
					validateExpr(func.body, symtab, ctx);
				}
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					validateExpr(stmts[i], symtab, ctx);
					i = i + 1;
				}
			case EVar(_, init):
				validateExpr(init, symtab, ctx);
			case EIf(cond, thenBranch, elseBranch):
				validateExpr(cond, symtab, ctx);
				validateExpr(thenBranch, symtab, ctx);
				validateExpr(elseBranch, symtab, ctx);
			case EWhile(cond, body, _):
				validateExpr(cond, symtab, ctx);
				validateExpr(body, symtab, ctx);
			case ERangeFor(_, startExpr, endExpr, body):
				validateExpr(startExpr, symtab, ctx);
				validateExpr(endExpr, symtab, ctx);
				validateExpr(body, symtab, ctx);
			case EReturn(value):
				validateExpr(value, symtab, ctx);
			case EThrow(value):
				validateExpr(value, symtab, ctx);
			case ECast(inner, _, _):
				validateExpr(inner, symtab, ctx);
			case EMeta(_, inner):
				validateExpr(inner, symtab, ctx);
			case EBinOp(_, lhs, rhs):
				validateExpr(lhs, symtab, ctx);
				validateExpr(rhs, symtab, ctx);
			case EUnOp(_, _, operand):
				validateExpr(operand, symtab, ctx);
			case EArray(target, index):
				validateExpr(target, symtab, ctx);
				validateExpr(index, symtab, ctx);
			case EArrayDecl(elements):
				var ei = 0;
				while (ei < elements.length) {
					validateExpr(elements[ei], symtab, ctx);
					ei = ei + 1;
				}
			case ENew(_, _, args):
				var ni = 0;
				while (ni < args.length) {
					validateExpr(args[ni], symtab, ctx);
					ni = ni + 1;
				}
			case EField(target, _, _):
				validateExpr(target, symtab, ctx);
			case _:
		}
	}

	function validateField(field:IrField, isExtern:Bool, ctx:CompileContext):Void {
		if (!IrView.hasMeta(field.meta, NAME_META)) {
			return;
		}
		if (!isExtern || !isMarkedStatic(field)) {
			ctx.error(NAME_META + " belongs on a @:topLevel or @:extension extern static", field.span);
		}
		if (IrView.hasMeta(field.meta, LABELS_META)) {
			var labels = labelNames(field, ctx);
			var arity = switch (field.kind) {
				case IFKMethod(func): func.args.length;
				case IFKVar(_, _):
					switch (field.ty) {
						case TFn(args, _): args.length;
						case _: -1;
					}
			};
			if (arity < 0 || labels.length != arity) {
				ctx.error(LABELS_META + " must name one label per extern argument", field.span);
			}
		}
	}

	static function resolveSourceType(path:String, view:IrView, ctx:CompileContext, abs:IrAbstractDecl):IrType {
		return switch (path) {
			case "Int": TInt(32);
			case "Float": TFloat(FRValue);
			case "Bool": TBool;
			case "String": TString;
			case "Void": TVoid;
			case _:
				var entry = view.getType(path);
				if (entry != null) {
					switch (entry.decl) {
						case IDClass(c): TClass(c.fullName, []);
						case IDInterface(c): TInterface(c.fullName, []);
						case IDEnum(e): TEnum(e.fullName, []);
						case IDAbstract(a): TAbstract(a.fullName, [], a.underlying);
						case IDTypedef(t): TTypedef(t.typeId, t.fullName, [], t.target);
					}
				} else {
					ctx.error(BRIDGE_META + " source type is not a known Haxe type: " + path, abs.span);
					TError;
				}
		};
	}

	static function stringParams(meta:Array<IrMetaEntry>, name:String):Array<String> {
		var out:Array<String> = [];
		var i = 0;
		while (i < meta.length) {
			if (meta[i].name == name) {
				var pi = 0;
				while (pi < meta[i].params.length) {
					out.push(meta[i].params[pi]);
					pi = pi + 1;
				}
			}
			i = i + 1;
		}
		return out;
	}
}
