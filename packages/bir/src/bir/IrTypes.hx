package bir;

/**
 * Semantic representation role derived from Boring metadata and declaration shape.
 */
enum ReprRole {
	RRPlainClass;
	RRDataClass;
	RRValueType;
	RRInterface;
	RREnum;
	RRAbstract;
	RRSharedHandle;
	RRSealed;
	RRExtension;
	RRTopLevel;
}

/**
 * Floating-point semantic role preserved across targets.
 * Mirrors docs/specs/float-precision-policy.md and typer.Types.FloatRole.
 */
enum FloatRole {
	FRNone;
	FRValue;
	FRAccumulator;
	FRBits;
	FRWire;
	FRNumericHelper;
	FRIntToFloat;
}

/**
 * Aliasing / ownership role for expressions and locals (governs Rust .clone() and &mut).
 */
enum UseMode {
	UMNone;
	UMRead;
	UMWrite;
	UMReadWrite;
	UMMove;
	UMBorrow;
	UMMutBorrow;
	UMClone;
}

/**
 * Explicit ownership mode for Beep values, parameters, and locals.
 */
enum OwnershipKind {
	OKOwned;
	OKBorrowed;
	OKShared;
	OKNonEscapingView;
	OKInout;
}

/**
 * Result escape channel classification for Beep functions and programs.
 */
enum ResultEscapeKind {
	REValueResult;
}

/**
 * Origin tag distinguishing named records, projections, and anonymous records.
 */
enum RecordOriginTag {
	ROAnonymous;
	RONamed;
	ROProjection;
}

/**
 * Precomputed cast classification replacing Context.unify checks in backends.
 */
enum CastKind {
	CKTransparent;
	CKNumericConvert;
	CKArrayBoundary;
	CKDowncast;
}

/**
 * Declaration metadata flag bitmask preserving @:valueType, @:dataClass, @:sharedHandle, etc.
 */
class DeclMetaFlags {
	public static inline var NONE:Int = 0x0000;
	public static inline var VALUE_TYPE:Int = 0x0001;
	public static inline var DATA_CLASS:Int = 0x0002;
	public static inline var SHARED_HANDLE:Int = 0x0004;
	public static inline var EXTERN:Int = 0x0008;
	public static inline var PRIVATE:Int = 0x0010;
	public static inline var FINAL:Int = 0x0020;
	public static inline var ABSTRACT:Int = 0x0040;
	public static inline var INTERFACE:Int = 0x0080;
	public static inline var RECORD_MEMBER:Int = 0x0100;
}

/**
 * Capability flags bitmask for .bir META declarations (with async slot reserved).
 */
class CapFlags {
	public static inline var NONE:Int = 0x0000;
	public static inline var CAP_EXTERN:Int = 0x0001;
	public static inline var CAP_PURE_HOST:Int = 0x0002;
	public static inline var CAP_WRITES:Int = 0x0004;
	public static inline var CAP_SENDABLE:Int = 0x0008;
	public static inline var CAP_SEALED:Int = 0x0010;
	public static inline var CAP_ASYNC:Int = 0x0020;
}

/**
 * Zero-dependency result type for .bir decoding and verification.
 */
enum BirResult<T, E> {
	Ok(value:T);
	Err(error:E);
}

/**
 * Generic type parameter definition.
 */
typedef IrTypeParamInfo = {
	name:String,
	ownerId:Int,
	constraints:Array<IrType>
}

/**
 * Anonymous structure field descriptor.
 */
typedef IrAnonField = {
	name:String,
	ty:IrType,
	isOptional:Bool,
	isFinal:Bool,
	?declOrder:Int,
	?originTag:RecordOriginTag
}

/**
 * Function type parameter descriptor.
 */
typedef IrFnArg = {
	name:String,
	ty:IrType,
	isOptional:Bool,
	?isInout:Bool,
	?ownership:OwnershipKind
}

/**
 * Read-only canonical type representation for .bir.
 * Redline 1: TTypedef and TAnon carry an explicit typeId so structurally
 * identical typedefs or anonymous structs are never merged.
 */
enum IrType {
	TVoid;
	TBool;
	TInt(width:Int);
	TFloat(role:FloatRole);
	TString;
	TNull(inner:IrType);
	TClass(fullName:String, params:Array<IrType>);
	TInterface(fullName:String, params:Array<IrType>);
	TEnum(fullName:String, params:Array<IrType>);
	TAbstract(fullName:String, params:Array<IrType>, underlying:IrType);
	TTypedef(typeId:Int, fullName:String, params:Array<IrType>, target:IrType);
	TAnon(typeId:Int, fields:Array<IrAnonField>);
	TFn(args:Array<IrFnArg>, ret:IrType);
	TParam(info:IrTypeParamInfo);
	TTypeRef(target:IrType);
	TError;
}

/**
 * Helpers for canonical type names, bitmask checks, and enum tag strings.
 */
class IrTypeUtil {
	public static function reprRoleToString(role:ReprRole):String {
		return switch (role) {
			case RRPlainClass: "plain_class";
			case RRDataClass: "data_class";
			case RRValueType: "value_type";
			case RRInterface: "interface";
			case RREnum: "enum";
			case RRAbstract: "abstract";
			case RRSharedHandle: "shared_handle";
			case RRSealed: "sealed";
			case RRExtension: "extension";
			case RRTopLevel: "top_level";
		};
	}

	public static function reprRoleFromString(s:String):Null<ReprRole> {
		return switch (s) {
			case "plain_class": RRPlainClass;
			case "data_class": RRDataClass;
			case "value_type": RRValueType;
			case "interface": RRInterface;
			case "enum": RREnum;
			case "abstract": RRAbstract;
			case "shared_handle": RRSharedHandle;
			case "sealed": RRSealed;
			case "extension": RRExtension;
			case "top_level": RRTopLevel;
			case _: null;
		};
	}

	public static function floatRoleToString(role:FloatRole):String {
		return switch (role) {
			case FRNone: "none";
			case FRValue: "value";
			case FRAccumulator: "accumulator";
			case FRBits: "bits";
			case FRWire: "wire";
			case FRNumericHelper: "numeric_helper";
			case FRIntToFloat: "int_to_float";
		};
	}

	public static function floatRoleFromString(s:String):Null<FloatRole> {
		return switch (s) {
			case "none": FRNone;
			case "value": FRValue;
			case "accumulator": FRAccumulator;
			case "bits": FRBits;
			case "wire": FRWire;
			case "numeric_helper": FRNumericHelper;
			case "int_to_float": FRIntToFloat;
			case _: null;
		};
	}

	public static function useModeToString(mode:UseMode):String {
		return switch (mode) {
			case UMNone: "none";
			case UMRead: "read";
			case UMWrite: "write";
			case UMReadWrite: "read_write";
			case UMMove: "move";
			case UMBorrow: "borrow";
			case UMMutBorrow: "mut_borrow";
			case UMClone: "clone";
		};
	}

	public static function useModeFromString(s:String):Null<UseMode> {
		return switch (s) {
			case "none": UMNone;
			case "read": UMRead;
			case "write": UMWrite;
			case "read_write": UMReadWrite;
			case "move": UMMove;
			case "borrow": UMBorrow;
			case "mut_borrow": UMMutBorrow;
			case "clone": UMClone;
			case _: null;
		};
	}

	public static function ownershipToString(mode:OwnershipKind):String {
		return switch (mode) {
			case OKOwned: "owned";
			case OKBorrowed: "borrowed";
			case OKShared: "shared";
			case OKNonEscapingView: "nonEscapingView";
			case OKInout: "inout";
		};
	}

	public static function ownershipFromString(s:String):Null<OwnershipKind> {
		return switch (s) {
			case "owned": OKOwned;
			case "borrowed": OKBorrowed;
			case "shared": OKShared;
			case "nonEscapingView": OKNonEscapingView;
			case "inout": OKInout;
			case _: null;
		};
	}

	public static function resultEscapeToString(kind:ResultEscapeKind):String {
		return switch (kind) {
			case REValueResult: "valueResult";
		};
	}

	public static function resultEscapeFromString(s:String):Null<ResultEscapeKind> {
		return switch (s) {
			case "valueResult": REValueResult;
			case _: null;
		};
	}

	public static function recordOriginTagToString(tag:RecordOriginTag):String {
		return switch (tag) {
			case ROAnonymous: "anonymous";
			case RONamed: "named";
			case ROProjection: "projection";
		};
	}

	public static function recordOriginTagFromString(s:String):Null<RecordOriginTag> {
		return switch (s) {
			case "anonymous": ROAnonymous;
			case "named": RONamed;
			case "projection": ROProjection;
			case _: null;
		};
	}

	public static function castKindToString(kind:CastKind):String {
		return switch (kind) {
			case CKTransparent: "transparent";
			case CKNumericConvert: "numeric_convert";
			case CKArrayBoundary: "array_boundary";
			case CKDowncast: "downcast";
		};
	}

	public static function castKindFromString(s:String):Null<CastKind> {
		return switch (s) {
			case "transparent": CKTransparent;
			case "numeric_convert": CKNumericConvert;
			case "array_boundary": CKArrayBoundary;
			case "downcast": CKDowncast;
			case _: null;
		};
	}

	public static function hasFlag(flags:Int, mask:Int):Bool {
		return (flags & mask) == mask;
	}

	/**
	 * Deterministic human-readable key preserving nominal typedef and anon typeIds.
	 */
	public static function formatCanonical(ty:IrType):String {
		return formatCanonicalAt(ty, 0);
	}

	static function formatCanonicalAt(ty:IrType, depth:Int):String {
		if (depth > 32) {
			return "...";
		}
		return switch (ty) {
			case TVoid: "Void";
			case TBool: "Bool";
			case TInt(width): width == 32 || width == 0 ? "Int" : "Int" + Std.string(width);
			case TFloat(role):
				role == FRNone ? "Float" : "Float<" + floatRoleToString(role) + ">";
			case TString: "String";
			case TNull(inner):
				var innerText = formatCanonicalAt(inner, depth + 1);
				if (innerText.length >= 6 && innerText.substr(0, 5) == "Null<" && innerText.substr(innerText.length - 1, 1) == ">") {
					innerText;
				} else {
					"Null<" + innerText + ">";
				}
			case TClass(fullName, params): formatNamed(fullName, params, depth + 1);
			case TInterface(fullName, params): formatNamed(fullName, params, depth + 1);
			case TEnum(fullName, params): formatNamed(fullName, params, depth + 1);
			case TAbstract(fullName, params, _): formatNamed(fullName, params, depth + 1);
			case TTypedef(typeId, fullName, params, _):
				formatNamed(fullName, params, depth + 1) + "#" + Std.string(typeId);
			case TAnon(typeId, fields):
				var sorted = sortAnonFields(fields);
				var parts:Array<String> = [];
				var i = 0;
				while (i < sorted.length) {
					var f = sorted[i];
					var prefix = f.isFinal ? "final " : "";
					var opt = f.isOptional ? "?" : "";
					parts.push(prefix + opt + f.name + ": " + formatCanonicalAt(f.ty, depth + 1));
					i = i + 1;
				}
				"{ " + parts.join(", ") + " }#" + Std.string(typeId);
			case TFn(args, ret):
				var argParts:Array<String> = [];
				var i = 0;
				while (i < args.length) {
					var a = args[i];
					var opt = a.isOptional ? "?" : "";
					argParts.push(opt + a.name + ": " + formatCanonicalAt(a.ty, depth + 1));
					i = i + 1;
				}
				"(" + argParts.join(", ") + ") -> " + formatCanonicalAt(ret, depth + 1);
			case TParam(info):
				info.name + "@" + Std.string(info.ownerId);
			case TTypeRef(target):
				"Class<" + formatCanonicalAt(target, depth + 1) + ">";
			case TError: "<error>";
		};
	}

	static function formatNamed(fullName:String, params:Array<IrType>, depth:Int):String {
		if (params.length == 0) {
			return fullName;
		}
		var parts:Array<String> = [];
		var i = 0;
		while (i < params.length) {
			parts.push(formatCanonicalAt(params[i], depth));
			i = i + 1;
		}
		return fullName + "<" + parts.join(", ") + ">";
	}

	static function sortAnonFields(fields:Array<IrAnonField>):Array<IrAnonField> {
		var out:Array<IrAnonField> = [];
		var i = 0;
		while (i < fields.length) {
			out.push(fields[i]);
			i = i + 1;
		}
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
}
