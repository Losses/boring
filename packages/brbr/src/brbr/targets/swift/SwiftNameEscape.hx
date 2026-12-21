package brbr.targets.swift;

/**
 * Identifier escaping: Swift reserved words used as Haxe names render in
 * backticks at every emission site that prints an identifier.
 *
 * Pure Boring migration of `legacy Swift compiler/SwiftNameEscape.hx`.
 */
class SwiftNameEscape {
	static final KEYWORDS:Array<String> = [
		"associatedtype",
		"class",
		"deinit",
		"enum",
		"extension",
		"fileprivate",
		"func",
		"import",
		"init",
		"inout",
		"internal",
		"let",
		"open",
		"operator",
		"private",
		"precedencegroup",
		"protocol",
		"public",
		"rethrows",
		"static",
		"struct",
		"subscript",
		"typealias",
		"var",
		"break",
		"case",
		"continue",
		"default",
		"defer",
		"do",
		"else",
		"fallthrough",
		"for",
		"guard",
		"if",
		"in",
		"repeat",
		"return",
		"switch",
		"where",
		"while",
		"as",
		"Any",
		"catch",
		"false",
		"is",
		"nil",
		"self",
		"Self",
		"super",
		"throw",
		"throws",
		"true",
		"try"
	];

	public static function escape(name:String):String {
		return isKeyword(name) ? "`" + name + "`" : name;
	}

	public static function isKeyword(name:String):Bool {
		return KEYWORDS.indexOf(name) >= 0;
	}
}
