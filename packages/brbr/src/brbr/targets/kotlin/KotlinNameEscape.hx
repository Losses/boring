package brbr.targets.kotlin;

/**
 * Identifier escaping: Kotlin hard keywords used as Haxe names render in
 * backticks at every emission site that prints an identifier.
 *
 * Uses a typed Array lookup table.
 */
class KotlinNameEscape {
	static final KEYWORDS:Array<String> = [
		"as",
		"break",
		"class",
		"continue",
		"do",
		"else",
		"false",
		"for",
		"fun",
		"if",
		"in",
		"interface",
		"is",
		"null",
		"object",
		"package",
		"return",
		"super",
		"this",
		"throw",
		"true",
		"try",
		"typealias",
		"typeof",
		"val",
		"var",
		"when",
		"while"
	];

	public static function escape(name:String):String {
		if (name.length > 0 && isAllUnderscores(name)) {
			return name + "unused";
		}
		return KEYWORDS.indexOf(name) >= 0 ? "`" + name + "`" : name;
	}

	static function isAllUnderscores(name:String):Bool {
		var i = 0;
		while (i < name.length) {
			if (name.charCodeAt(i) != "_".code) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}
}
