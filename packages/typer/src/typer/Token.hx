package typer;

import typer.Source.Span;

/**
 * Complete Haxe / Boring token kinds including keywords, literals,
 * interpolated strings, operators, metadata prefixes, punctuation, and EOF.
 */
enum TokenKind {
	// Literals & identifiers
	TKIdent(name:String);
	TKInt(value:String, isHex:Bool);
	TKFloat(value:String);
	TKString(value:String, isSingleQuote:Bool);
	TKInterpString(parts:Array<InterpPart>);
	TKRegex(pattern:String, flags:String);

	// Keywords
	TKPackage;
	TKImport;
	TKUsing;
	TKClass;
	TKInterface;
	TKEnum;
	TKAbstract;
	TKTypedef;
	TKExtends;
	TKImplements;
	TKPublic;
	TKPrivate;
	TKStatic;
	TKInline;
	TKOverride;
	TKFinal;
	TKVar;
	TKFunction;
	TKExtern;
	TKDynamic;
	TKMacro;
	TKFrom;
	TKTo;
	TKOverload;
	TKIf;
	TKElse;
	TKSwitch;
	TKCase;
	TKDefault;
	TKFor;
	TKIn;
	TKWhile;
	TKDo;
	TKBreak;
	TKContinue;
	TKReturn;
	TKTry;
	TKCatch;
	TKThrow;
	TKNew;
	TKCast;
	TKUntyped;
	TKThis;
	TKSuper;
	TKTrue;
	TKFalse;
	TKNull;
	TKOperator;

	// Metadata prefixes
	TKAt;       // @
	TKAtColon;  // @:

	// Arithmetic / bitwise / logical / comparison operators
	TKPlus;         // +
	TKMinus;        // -
	TKStar;         // *
	TKSlash;        // /
	TKPercent;      // %
	TKAmp;          // &
	TKPipe;         // |
	TKCaret;        // ^
	TKTilde;        // ~
	TKBang;         // !
	TKAnd;          // &&
	TKOr;           // ||
	TKEqEq;         // ==
	TKBangEq;       // !=
	TKLt;           // <
	TKLtEq;         // <=
	TKGt;           // >
	TKGtEq;         // >=
	TKShl;          // <<
	TKShr;          // >>
	TKUShr;         // >>>
	TKPlusPlus;     // ++
	TKMinusMinus;   // --
	TKNullCoalesce; // ??

	// Assignment & compound assignment operators
	TKEq;            // =
	TKPlusEq;        // +=
	TKMinusEq;       // -=
	TKStarEq;        // *=
	TKSlashEq;       // /=
	TKPercentEq;     // %=
	TKAmpEq;         // &=
	TKPipeEq;        // |=
	TKCaretEq;       // ^=
	TKShlEq;         // <<=
	TKShrEq;         // >>=
	TKUShrEq;        // >>>=
	TKNullCoalEq;    // ??=

	// Arrows, ranges, question & punctuation
	TKArrow;      // ->
	TKFatArrow;   // =>
	TKInterval;   // ...
	TKQuestion;   // ?
	TKQDot;       // ?.
	TKDot;        // .
	TKComma;      // ,
	TKColon;      // :
	TKSemicolon;  // ;
	TKLParen;     // (
	TKRParen;     // )
	TKLBracket;   // [
	TKRBracket;   // ]
	TKLBrace;     // {
	TKRBrace;     // }
	TKDollar;     // $

	// End of file
	TKEof;
}

/**
 * Segment inside a single-quoted interpolated string literal.
 */
enum InterpPart {
	IPText(text:String, span:Span);
	IPIdent(name:String, span:Span);
	IPExpr(tokens:Array<Token>, span:Span);
}

/**
 * A single lexed token with its source Span.
 */
typedef Token = {
	kind:TokenKind,
	span:Span
}

class TokenUtil {
	/**
	 * Maps a keyword string to its TokenKind, or returns null for plain identifiers.
	 */
	public static function lookupKeyword(ident:String):Null<TokenKind> {
		return switch (ident) {
			case "package": TKPackage;
			case "import": TKImport;
			case "using": TKUsing;
			case "class": TKClass;
			case "interface": TKInterface;
			case "enum": TKEnum;
			case "abstract": TKAbstract;
			case "typedef": TKTypedef;
			case "extends": TKExtends;
			case "implements": TKImplements;
			case "public": TKPublic;
			case "private": TKPrivate;
			case "static": TKStatic;
			case "inline": TKInline;
			case "override": TKOverride;
			case "final": TKFinal;
			case "var": TKVar;
			case "function": TKFunction;
			case "extern": TKExtern;
			case "dynamic": TKDynamic;
			case "macro": TKMacro;
			case "from": TKFrom;
			case "to": TKTo;
			case "overload": TKOverload;
			case "if": TKIf;
			case "else": TKElse;
			case "switch": TKSwitch;
			case "case": TKCase;
			case "default": TKDefault;
			case "for": TKFor;
			case "in": TKIn;
			case "while": TKWhile;
			case "do": TKDo;
			case "break": TKBreak;
			case "continue": TKContinue;
			case "return": TKReturn;
			case "try": TKTry;
			case "catch": TKCatch;
			case "throw": TKThrow;
			case "new": TKNew;
			case "cast": TKCast;
			case "untyped": TKUntyped;
			case "this": TKThis;
			case "super": TKSuper;
			case "true": TKTrue;
			case "false": TKFalse;
			case "null": TKNull;
			case "operator": TKOperator;
			case _: null;
		};
	}

	/**
	 * Returns a human-readable token name for diagnostics.
	 */
	public static function describe(kind:TokenKind):String {
		return switch (kind) {
			case TKIdent(name): "identifier '" + name + "'";
			case TKInt(value, _): "int '" + value + "'";
			case TKFloat(value): "float '" + value + "'";
			case TKString(_, _): "string literal";
			case TKInterpString(_): "interpolated string";
			case TKRegex(_, _): "regex literal";
			case TKPackage: "'package'";
			case TKImport: "'import'";
			case TKUsing: "'using'";
			case TKClass: "'class'";
			case TKInterface: "'interface'";
			case TKEnum: "'enum'";
			case TKAbstract: "'abstract'";
			case TKTypedef: "'typedef'";
			case TKExtends: "'extends'";
			case TKImplements: "'implements'";
			case TKPublic: "'public'";
			case TKPrivate: "'private'";
			case TKStatic: "'static'";
			case TKInline: "'inline'";
			case TKOverride: "'override'";
			case TKFinal: "'final'";
			case TKVar: "'var'";
			case TKFunction: "'function'";
			case TKExtern: "'extern'";
			case TKDynamic: "'dynamic'";
			case TKMacro: "'macro'";
			case TKFrom: "'from'";
			case TKTo: "'to'";
			case TKOverload: "'overload'";
			case TKIf: "'if'";
			case TKElse: "'else'";
			case TKSwitch: "'switch'";
			case TKCase: "'case'";
			case TKDefault: "'default'";
			case TKFor: "'for'";
			case TKIn: "'in'";
			case TKWhile: "'while'";
			case TKDo: "'do'";
			case TKBreak: "'break'";
			case TKContinue: "'continue'";
			case TKReturn: "'return'";
			case TKTry: "'try'";
			case TKCatch: "'catch'";
			case TKThrow: "'throw'";
			case TKNew: "'new'";
			case TKCast: "'cast'";
			case TKUntyped: "'untyped'";
			case TKThis: "'this'";
			case TKSuper: "'super'";
			case TKTrue: "'true'";
			case TKFalse: "'false'";
			case TKNull: "'null'";
			case TKOperator: "'operator'";
			case TKAt: "'@'";
			case TKAtColon: "'@:'";
			case TKPlus: "'+'";
			case TKMinus: "'-'";
			case TKStar: "'*'";
			case TKSlash: "'/'";
			case TKPercent: "'%'";
			case TKAmp: "'&'";
			case TKPipe: "'|'";
			case TKCaret: "'^'";
			case TKTilde: "'~'";
			case TKBang: "'!'";
			case TKAnd: "'&&'";
			case TKOr: "'||'";
			case TKEqEq: "'=='";
			case TKBangEq: "'!='";
			case TKLt: "'<'";
			case TKLtEq: "'<='";
			case TKGt: "'>'";
			case TKGtEq: "'>='";
			case TKShl: "'<<'";
			case TKShr: "'>>'";
			case TKUShr: "'>>>'";
			case TKPlusPlus: "'++'";
			case TKMinusMinus: "'--'";
			case TKNullCoalesce: "'??'";
			case TKEq: "'='";
			case TKPlusEq: "'+='";
			case TKMinusEq: "'-='";
			case TKStarEq: "'*='";
			case TKSlashEq: "'/='";
			case TKPercentEq: "'%='";
			case TKAmpEq: "'&='";
			case TKPipeEq: "'|='";
			case TKCaretEq: "'^='";
			case TKShlEq: "'<<='";
			case TKShrEq: "'>>='";
			case TKUShrEq: "'>>>='";
			case TKNullCoalEq: "'??='";
			case TKArrow: "'->'";
			case TKFatArrow: "'=>'";
			case TKInterval: "'...'";
			case TKQuestion: "'?'";
			case TKQDot: "'?.'";
			case TKDot: "'.'";
			case TKComma: "','";
			case TKColon: "':'";
			case TKSemicolon: "';'";
			case TKLParen: "'('";
			case TKRParen: "')'";
			case TKLBracket: "'['";
			case TKRBracket: "']'";
			case TKLBrace: "'{'";
			case TKRBrace: "'}'";
			case TKDollar: "'$'";
			case TKEof: "end of file";
		};
	}
}
