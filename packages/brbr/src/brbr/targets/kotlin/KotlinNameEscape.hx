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
		return KEYWORDS.indexOf(name) >= 0 ? "`" + name + "`" : name;
	}
}
