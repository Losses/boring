package brbr.policy;

import bir.IrAst.IrExpr;
import bir.IrAst.IrVar;
import brbr.pipeline.CompileContext;

/** Shared structural dispatch for assignment targets over `bir.IrAst.IrExpr`. */
enum AssignTargetFieldKind {
	Instance(fieldName:String);
	Anonymous(fieldName:String);
}

/**
 * Guards assignment targets against degraded lvalues (silent lost writes
 * caused by owned-conversion suffixes or wrapper calls at a place-path
 * terminal or mid-path position).
 */
class AssignTargetPlan {
	/**
	 * Owned-conversion suffixes a rendered assignment target must never carry.
	 */
	public static final lvalueConversionSuffixes:Array<String> = [
		".clone()", ".to_string()", ".to_vec()", ".to_owned()", ".toOwned()",
		".unwrap()", ".unwrap_or_default()", ".slice()", ".copy()",
		".toList()", ".toMutableList()", ".toUString()"
	];

	/**
	 * Wrapper calls that convert the whole referent into a fresh value.
	 */
	public static final lvalueConversionWrappers:Array<String> = [
		"Array.from(", "toMutableList(", "toList(", "List.from("
	];

	/**
	 * Interior-mutability and lock readers produce a place (a guard that
	 * deref-coerces), so they are masked before checking conversion suffixes.
	 */
	public static final placePathReaders:Array<String> = [
		"lock().unwrap()", "try_lock().unwrap()",
		"borrow().unwrap()", "borrow_mut().unwrap()",
		"as_mut().unwrap()", "as_ref().unwrap()",
		"borrow()", "borrow_mut()"
	];

	public static function assignTarget(
		e:IrExpr,
		ctx:CompileContext,
		renderArray:(IrExpr, IrExpr)->String,
		renderStatic:(IrExpr)->String,
		renderInstance:(IrExpr, AssignTargetFieldKind, IrExpr)->String,
		renderLocal:IrVar->String,
		fail:(IrExpr, String)->String
	):String {
		var text = switch (e.kind) {
			case EArray(arr, idx):
				renderArray(arr, idx);
			case EField(_, _, true):
				renderStatic(e);
			case EField(subj, fieldName, false):
				renderInstance(subj, Instance(fieldName), e);
			case ELocal(v):
				renderLocal(v);
			case ECast(inner, _, _) | EMeta(_, inner):
				assignTarget(inner, ctx, renderArray, renderStatic, renderInstance, renderLocal, fail);
			case _:
				fail(e, "assignment target has no lowering");
		};
		return assertLvalueSite(e, text, ctx);
	}

	/**
	 * Returns the conversion suffix found at a place-path terminal or
	 * mid-path position, or null when the target is a plain place.
	 */
	public static function lvalueConversionHit(text:String):Null<String> {
		var masked = text;
		var ri = 0;
		while (ri < placePathReaders.length) {
			masked = StringTools.replace(masked, placePathReaders[ri], "\x01");
			ri = ri + 1;
		}
		var derefed = StringTools.startsWith(masked, "*");
		var si = 0;
		while (si < lvalueConversionSuffixes.length) {
			var suffix = lvalueConversionSuffixes[si];
			var at = masked.indexOf(suffix);
			while (at >= 0) {
				if (at + suffix.length == masked.length) {
					if (!derefed) {
						return suffix;
					}
				} else {
					var next = masked.charCodeAt(at + suffix.length);
					if (next == ".".code || next == "[".code) {
						return suffix;
					}
				}
				var next2 = masked.indexOf(suffix, at + 1);
				if (next2 <= at) {
					break;
				}
				at = next2;
			}
			si = si + 1;
		}
		var wi = 0;
		while (wi < lvalueConversionWrappers.length) {
			var wrapper = lvalueConversionWrappers[wi];
			if (topLevelWrapped(masked, wrapper) && !derefed) {
				return wrapper;
			}
			wi = wi + 1;
		}
		return null;
	}

	/** Reports a degraded lvalue diagnostic through CompileContext. */
	public static function assertLvalueSite(e:IrExpr, text:String, ctx:CompileContext):String {
		var hit = lvalueConversionHit(text);
		if (hit != null) {
			ctx.error(
				"assignment target carries a place-terminal conversion ("
				+ hit + "); the write would land on the converted temporary and be silently dropped",
				e.span
			);
		}
		return text;
	}

	/** True when text opens with prefix and its matching close paren is the last character. */
	static function topLevelWrapped(text:String, prefix:String):Bool {
		if (!StringTools.startsWith(text, prefix) || text.length <= prefix.length) {
			return false;
		}
		if (text.charCodeAt(text.length - 1) != ")".code) {
			return false;
		}
		var depth = 0;
		var i = prefix.length - 1;
		while (i < text.length) {
			var c = text.charCodeAt(i);
			if (c == "(".code) {
				depth = depth + 1;
			} else if (c == ")".code) {
				depth = depth - 1;
				if (depth == 0) {
					return i == text.length - 1;
				}
			}
			i = i + 1;
		}
		return false;
	}
}
