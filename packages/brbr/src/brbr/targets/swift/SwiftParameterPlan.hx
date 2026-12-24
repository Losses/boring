package brbr.targets.swift;

import bir.IrAst.IrClassDecl;
import bir.IrTypes.IrType;
import brbr.ir.IrView;
import brbr.passes.DefaultArgPass;
import brbr.passes.DefaultArgPass.DefaultArgValue;
import brbr.targets.swift.SwiftArrayBoundary.SwiftArrayOptionality;
import brbr.targets.swift.SwiftArrayBoundary.SwiftArrayPresenceFact;
import brbr.targets.swift.SwiftArrayBoundary.SwiftArrayStorage;

enum SwiftParameterDefaultMode {
	NoParameterDefault;
	NativeValueDefault;
	OptionalNilBodyDefault;
}

/** Text-free Swift declaration and body facts for one Haxe parameter. */
typedef SwiftParameterDecision = {
	final sourceType:IrType;
	final argumentName:String;
	final argumentIndex:Int;
	final parameterType:IrType;
	final defaultValue:Null<DefaultArgValue>;
	final defaultMode:SwiftParameterDefaultMode;
	final readsParameter:Bool;
	final throwsDefault:Bool;
	final referencesPrivateMember:Bool;
	final bodyStorage:SwiftArrayStorage;
	final bodyOptionality:SwiftArrayOptionality;
	final bodyPresenceFact:SwiftArrayPresenceFact;
}

/**
 * One Swift-owned producer for the parameter declaration mode and the
 * corresponding body binding representation. Callers render the returned
 * decision; they do not repeat the Optional/default selection rule.
 *
 * Pure Boring migration of `legacy Swift compiler/SwiftParameterPlan.hx`.
 */
class SwiftParameterPlan {
	public static function forArgument(
		cls:IrClassDecl,
		fieldName:String,
		argumentName:String,
		index:Int,
		sourceType:IrType,
		view:IrView,
		?defaultArgs:DefaultArgPass,
		allowDefaults:Bool = true
	):SwiftParameterDecision {
		var pass = defaultArgs != null ? defaultArgs : DefaultArgPass.lastPass;
		var registered:Null<DefaultArgValue> = null;
		if (allowDefaults && pass != null) {
			var defaults = pass.findDefaults(cls.fullName, fieldName);
			if (defaults != null && index >= 0 && index < defaults.length) {
				registered = defaults[index];
			}
		}
		var readsParameter = false;
		var throwsDefault = false;
		var referencesPrivate = false;
		var baseType = sourceType;
		var optionalNil = registered != null && (readsParameter || throwsDefault || referencesPrivate);
		var parameterType = optionalNil ? TNull(baseType) : baseType;
		var defaultMode = registered == null
			? NoParameterDefault
			: (optionalNil ? OptionalNilBodyDefault : NativeValueDefault);
		var bodyStorage = SwiftArrayBoundary.sourceStorage(baseType, view.symtab);
		var bodyIsOptional = SwiftArrayBoundary.isOptionalArrayType(baseType, view.symtab);
		var bodyOptionality = bodyIsOptional ? OptionalOperand : RequiredOperand;
		var bodyPresence = if (bodyIsOptional) {
			NoPresenceProof;
		} else if (defaultMode != NoParameterDefault) {
			DefaultMaterializedPresent;
		} else {
			SourceTypeRequired;
		};
		return {
			sourceType: sourceType,
			argumentName: argumentName,
			argumentIndex: index,
			parameterType: parameterType,
			defaultValue: registered,
			defaultMode: defaultMode,
			readsParameter: readsParameter,
			throwsDefault: throwsDefault,
			referencesPrivateMember: referencesPrivate,
			bodyStorage: bodyStorage,
			bodyOptionality: bodyOptionality,
			bodyPresenceFact: bodyPresence
		};
	}

	public static function defaultValueText(value:DefaultArgValue, renderType:IrType->String):String {
		return switch (value) {
			case DAVInt(v): Std.string(v);
			case DAVFloat(s): normalizeFloatLiteral(s);
			case DAVString(s): 'Array("' + escapeString(s) + '".utf16)';
			case DAVBool(b): b ? "true" : "false";
			case DAVNull: "nil";
			case DAVEnum(_, ctorName, _): "." + SwiftNameEscape.escape(lowerFirst(ctorName));
		};
	}

	static function normalizeFloatLiteral(raw:String):String {
		var s = raw;
		if (s.length == 0) {
			return "0.0";
		}
		if (s.charAt(0) == ".") {
			s = "0" + s;
		} else if (s.length > 1 && s.charAt(0) == "-" && s.charAt(1) == ".") {
			s = "-0" + s.substr(1);
		}
		if (s.charAt(s.length - 1) == ".") {
			s = s + "0";
		}
		return s;
	}

	static function lowerFirst(s:String):String {
		if (s.length == 0) {
			return s;
		}
		return s.charAt(0).toLowerCase() + s.substr(1);
	}

	static function escapeString(s:String):String {
		var b = new StringBuf();
		var i = 0;
		while (i < s.length) {
			switch (s.charCodeAt(i)) {
				case 34: b.add('\\"');
				case 92: b.add('\\\\');
				case 10: b.add('\\n');
				case 13: b.add('\\r');
				case 9: b.add('\\t');
				case 0: b.add('\\0');
				case c:
					if (c != null) {
						if (c < 32 || c == 127) {
							b.add("\\u{" + StringTools.hex(c, 2).toLowerCase() + "}");
						} else {
							b.addChar(c);
						}
					}
			}
			i = i + 1;
		}
		return b.toString();
	}
}
