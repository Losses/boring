package beep;

import std.Result;
import beep.Ast;
import beep.Lexer.Token;
import beep.Lexer.TokenKind;

/**
 * Recursive-descent + Pratt expression parser for Beep 1.0.
 * Zero exceptions: returns Result<ModuleDecl, ParseError>.
 */
class Parser {
	var tokens:Array<Token>;
	var file:String;
	var pos:Int;
	var len:Int;
	var noStructLit:Bool;
	var pendingGt:Int;
	var eofSpan:Span;

	function new(tokens:Array<Token>, file:String) {
		this.tokens = tokens;
		this.file = file;
		this.pos = 0;
		this.len = tokens.length;
		this.noStructLit = false;
		this.pendingGt = 0;
		if (this.len > 0) {
			this.eofSpan = tokens[this.len - 1].span;
		} else {
			this.eofSpan = {file: file, start: 0, end: 0, line: 1, col: 1};
		}
	}

	public static function parse(tokens:Array<Token>, file:String):Result<ModuleDecl, ParseError> {
		var p = new Parser(tokens, file);
		return p.parseModule();
	}

	// ---- Token navigation helpers ----

	function errOf<T>(r:Result<T, ParseError>):Null<ParseError> {
		return switch (r) {
			case Ok(_): null;
			case Err(e): e;
		};
	}

	function isAtEnd():Bool {
		if (pos >= len) return true;
		return kindEq(tokens[pos].kind, TEof);
	}

	function peek():Token {
		if (pos >= len) {
			return {kind: TEof, lexeme: "", span: eofSpan, lineBreakBefore: true};
		}
		return tokens[pos];
	}

	function peekAt(offset:Int):Token {
		var idx = pos + offset;
		if (idx < 0 || idx >= len) {
			return {kind: TEof, lexeme: "", span: eofSpan, lineBreakBefore: true};
		}
		return tokens[idx];
	}

	function prev():Token {
		if (pos <= 0) return peek();
		return tokens[pos - 1];
	}

	function advance():Token {
		var tok = peek();
		if (pos < len) pos++;
		return tok;
	}

	function spanFrom(start:Span, end:Span):Span {
		return {
			file: file,
			start: start.start,
			end: end.end,
			line: start.line,
			col: start.col
		};
	}

	function fail<T>(message:String, ?span:Span):Result<T, ParseError> {
		var sp:Span = if (span == null) peek().span else span;
		return Err({message: message, span: sp});
	}

	function eatKind(expected:TokenKind):Bool {
		if (kindEq(peek().kind, expected)) {
			advance();
			return true;
		}
		return false;
	}

	function expectKind(expected:TokenKind, label:String):Result<Token, ParseError> {
		var t = peek();
		if (kindEq(t.kind, expected)) {
			advance();
			return Ok(t);
		}
		return fail("Expected " + label + ", found '" + t.lexeme + "'", t.span);
	}

	function isTypeGt():Bool {
		if (pendingGt > 0) return true;
		var tag = kindTag(peek().kind);
		return tag == 113 || tag == 124 || tag == 125;
	}

	function expectTypeGt():Result<Bool, ParseError> {
		if (pendingGt > 0) {
			pendingGt--;
			return Ok(true);
		}
		var t = peek();
		var tag = kindTag(t.kind);
		if (tag == 113) {
			advance();
			return Ok(true);
		} else if (tag == 124) {
			advance();
			pendingGt = 1;
			return Ok(true);
		} else if (tag == 125) {
			advance();
			pendingGt = 2;
			return Ok(true);
		}
		return fail("Expected '>', found '" + t.lexeme + "'", t.span);
	}

	static function kindTag(k:TokenKind):Int {
		return switch (k) {
			case TInt(_, _): 0;
			case TFloat(_, _): 1;
			case TString(_): 2;
			case TRawString(_): 3;
			case TChar(_): 4;
			case TStringStart(_): 5;
			case TStringMid(_): 6;
			case TStringEnd(_): 7;
			case TInterpStart: 8;
			case TInterpEnd: 9;
			case TIdent(_): 10;
			case TSpecial(_): 11;
			case KModule: 12;
			case KImport: 13;
			case KPub: 14;
			case KPrivate: 15;
			case KFn: 16;
			case KRecord: 17;
			case KEnum: 18;
			case KInterface: 19;
			case KImpl: 20;
			case KFor: 21;
			case KType: 22;
			case KConst: 23;
			case KIsland: 24;
			case KGraph: 25;
			case KExtern: 26;
			case KClass: 27;
			case KHost: 28;
			case KFrom: 29;
			case KBudget: 30;
			case KDomain: 31;
			case KSlot: 32;
			case KAdapter: 33;
			case KPlugin: 34;
			case KLoad: 35;
			case KProject: 36;
			case KContract: 37;
			case KInto: 38;
			case KPolicy: 39;
			case KDelay: 40;
			case KDiscard: 41;
			case KWhere: 42;
			case KState: 43;
			case KIn: 44;
			case KOut: 45;
			case KPure: 46;
			case KReads: 47;
			case KWrites: 48;
			case KFlow: 49;
			case KAsync: 50;
			case KAwait: 51;
			case KCheckpoint: 52;
			case KDefer: 53;
			case KInout: 54;
			case KMut: 55;
			case KDyn: 56;
			case KLet: 57;
			case KVar: 58;
			case KElse: 59;
			case KIf: 60;
			case KMatch: 61;
			case KWhile: 62;
			case KLoop: 63;
			case KBreak: 64;
			case KContinue: 65;
			case KReturn: 66;
			case KRace: 67;
			case KIs: 68;
			case KAs: 69;
			case KTrue: 70;
			case KFalse: 71;
			case KSelf: 72;
			case KSelfType: 73;
			case KPanic: 74;
			case TLParen: 75;
			case TRParen: 76;
			case TLBrace: 77;
			case TRBrace: 78;
			case TLBracket: 79;
			case TRBracket: 80;
			case TComma: 81;
			case TSemicolon: 82;
			case TColon: 83;
			case TColonColon: 84;
			case TTurbofish: 85;
			case TDot: 86;
			case TDotDot: 87;
			case TDotDotEq: 88;
			case TQuestion: 89;
			case TQuestionQuestion: 90;
			case TAt: 91;
			case TAtColon: 92;
			case TArrow: 93;
			case TFatArrow: 94;
			case TLeftArrow: 95;
			case TBidiArrow: 96;
			case TPipeOp: 97;
			case TPlus: 98;
			case TMinus: 99;
			case TStar: 100;
			case TSlash: 101;
			case TPercent: 102;
			case TPlusEq: 103;
			case TMinusEq: 104;
			case TStarEq: 105;
			case TSlashEq: 106;
			case TPercentEq: 107;
			case TEq: 108;
			case TEqEq: 109;
			case TNotEq: 110;
			case TLt: 111;
			case TLtEq: 112;
			case TGt: 113;
			case TGtEq: 114;
			case TSpaceship: 115;
			case TAndAnd: 116;
			case TOrOr: 117;
			case TBang: 118;
			case TAmp: 119;
			case TPipe: 120;
			case TCaret: 121;
			case TTilde: 122;
			case TShl: 123;
			case TShr: 124;
			case TUShr: 125;
			case TEof: 126;
		};
	}

	static function kindEq(a:TokenKind, b:TokenKind):Bool {
		return kindTag(a) == kindTag(b);
	}

	inline function isIdent(t:Token):Bool {
		return kindEq(t.kind, TIdent(""));
	}

	/**
	 * Reads an identifier or a contextual keyword that can serve as a name
	 * (field name, port name, method name, variable name, etc.).
	 */
	function getNameLike(t:Token):Null<String> {
		var out:Null<String> = null;
		switch (t.kind) {
			case TIdent(n): out = n;
			case TSpecial(n): out = n;
			case KModule: out = "module";
			case KImport: out = "import";
			case KPub: out = "pub";
			case KPrivate: out = "private";
			case KRecord: out = "record";
			case KEnum: out = "enum";
			case KInterface: out = "interface";
			case KImpl: out = "impl";
			case KFor: out = "for";
			case KType: out = "type";
			case KConst: out = "const";
			case KIsland: out = "island";
			case KGraph: out = "graph";
			case KExtern: out = "extern";
			case KClass: out = "class";
			case KHost: out = "host";
			case KFrom: out = "from";
			case KBudget: out = "budget";
			case KDomain: out = "domain";
			case KSlot: out = "slot";
			case KAdapter: out = "adapter";
			case KPlugin: out = "plugin";
			case KLoad: out = "load";
			case KProject: out = "project";
			case KContract: out = "contract";
			case KInto: out = "into";
			case KPolicy: out = "policy";
			case KDelay: out = "delay";
			case KDiscard: out = "discard";
			case KWhere: out = "where";
			case KState: out = "state";
			case KIn: out = "in";
			case KOut: out = "out";
			case KPure: out = "pure";
			case KReads: out = "reads";
			case KWrites: out = "writes";
			case KFlow: out = "flow";
			case KAsync: out = "async";
			case KAwait: out = "await";
			case KCheckpoint: out = "checkpoint";
			case KDefer: out = "defer";
			case KInout: out = "inout";
			case KMut: out = "mut";
			case KDyn: out = "dyn";
			case KLet: out = "let";
			case KVar: out = "var";
			case KMatch: out = "match";
			case KRace: out = "race";
			case KIs: out = "is";
			case KAs: out = "as";
			case KSelf: out = "self";
			case KSelfType: out = "Self";
			case KPanic: out = "panic";
			case KBreak | KContinue | KElse | KFalse | KFn | KIf | KLoop | KReturn | KTrue | KWhile | TInt(_, _) | TFloat(_, _) | TString(_) | TRawString(_) | TChar(_) | TStringStart(_) | TStringMid(_) | TStringEnd(_) | TInterpStart | TInterpEnd | TLParen | TRParen | TLBrace | TRBrace | TLBracket | TRBracket | TComma | TSemicolon | TColon | TColonColon | TTurbofish | TDot | TDotDot | TDotDotEq | TQuestion | TQuestionQuestion | TAt | TAtColon | TArrow | TFatArrow | TLeftArrow | TBidiArrow | TPipeOp | TPlus | TMinus | TStar | TSlash | TPercent | TPlusEq | TMinusEq | TStarEq | TSlashEq | TPercentEq | TEq | TEqEq | TNotEq | TLt | TLtEq | TGt | TGtEq | TSpaceship | TAndAnd | TOrOr | TBang | TAmp | TPipe | TCaret | TTilde | TShl | TShr | TUShr | TEof:
				out = null;
		}
		return out;
	}

	function expectIdent(label:String):Result<Ident, ParseError> {
		var t = peek();
		var n = getNameLike(t);
		if (n != null) {
			advance();
			return Ok({name: n, span: t.span});
		}
		return fail("Expected " + label + ", found '" + t.lexeme + "'", t.span);
	}

	function expectStrictIdent(label:String):Result<Ident, ParseError> {
		var t = peek();
		var n = getNameLike(t);
		if (kindEq(t.kind, TIdent("")) && n != null) {
			advance();
			return Ok({name: n, span: t.span});
		}
		return fail("Expected " + label + ", found '" + t.lexeme + "'", t.span);
	}

	function skipSeps():Void {
		while (eatKind(TSemicolon) || eatKind(TComma)) {}
	}

	function eatStmtSep():Void {
		eatKind(TSemicolon);
	}

	function parseDottedPath():Result<Array<String>, ParseError> {
		var parts:Array<String> = [];
		var first = expectIdent("identifier");
		var err:Null<ParseError> = null;
		switch (first) {
			case Ok(id): parts.push(id.name);
			case Err(e): err = e;
		}
		if (err != null) return Err(err);
		while (eatKind(TDot)) {
			var next = expectIdent("identifier after '.'");
			switch (next) {
				case Ok(id): parts.push(id.name);
				case Err(e): err = e;
			}
			if (err != null) return Err(err);
		}
		return Ok(parts);
	}

	// ---- Module & Imports ----

	function parseModule():Result<ModuleDecl, ParseError> {
		var startSpan = peek().span;
		var modName:Null<Array<String>> = null;
		var imports:Array<ImportDecl> = [];
		var decls:Array<TopDecl> = [];

		if (eatKind(KModule)) {
			var _pe0:Null<ParseError> = null;
			switch (parseDottedPath()) {
				case Ok(p): modName = p;
				case Err(e): _pe0 = e;
			}
			if (_pe0 != null) return Err(_pe0);
			eatStmtSep();
		}

		while (!isAtEnd()) {
			eatStmtSep();
			if (isAtEnd()) break;

			// Peek for `import` or `pub import`
			var isPubImport = false;
			if (kindEq(peek().kind, KImport)) {
				var _pe1:Null<ParseError> = null;
				switch (parseImport(VPrivate)) {
					case Ok(imp):
						imports.push(imp);
					case Err(e): _pe1 = e;
				}
				if (_pe1 != null) return Err(_pe1);
				continue;
			}
			if (kindEq(peek().kind, KPub) && kindEq(peekAt(1).kind, KImport)) {
				isPubImport = true;
				advance();
				var _pe2:Null<ParseError> = null;
				switch (parseImport(VPublic)) {
					case Ok(imp):
						imports.push(imp);
					case Err(e): _pe2 = e;
				}
				if (_pe2 != null) return Err(_pe2);
				continue;
			}
			if (isPubImport) continue;

			var _pe3:Null<ParseError> = null;
			switch (parseTopDecl()) {
				case Ok(d): decls.push(d);
				case Err(e): _pe3 = e;
			}
			if (_pe3 != null) return Err(_pe3);
		}

		return Ok({
			name: modName,
			imports: imports,
			decls: decls,
			span: spanFrom(startSpan, prev().span)
		});
	}

	function parseImport(vis:Visibility):Result<ImportDecl, ParseError> {
		var start = advance().span; // import
		var path:Array<String> = [];
		var _pe4:Null<ParseError> = null;
		switch (parseDottedPath()) {
			case Ok(p): path = p;
			case Err(e): _pe4 = e;
		}
		if (_pe4 != null) return Err(_pe4);
		var symbols:Null<Array<ImportSymbol>> = null;
		var alias:Null<String> = null;

		if (eatKind(TLBrace)) {
			symbols = [];
			while (!isAtEnd() && !kindEq(peek().kind, TRBrace)) {
				var sym = expectIdent("imported symbol");
				var symName = "";
				var symSpan = peek().span;
				var _pe5:Null<ParseError> = null;
				switch (sym) {
					case Ok(id):
						symName = id.name;
						symSpan = id.span;
					case Err(e): _pe5 = e;
				}
				if (_pe5 != null) return Err(_pe5);
				var symAlias:Null<String> = null;
				if (eatKind(KAs)) {
					var _pe6:Null<ParseError> = null;
					switch (expectIdent("alias")) {
						case Ok(al): symAlias = al.name;
						case Err(e): _pe6 = e;
					}
					if (_pe6 != null) return Err(_pe6);
				}
				symbols.push({name: symName, alias: symAlias, span: symSpan});
				if (!eatKind(TComma)) break;
			}
			var _perr0:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
			if (_perr0 != null) return Err(_perr0);
		} else if (eatKind(KAs)) {
			var _pe7:Null<ParseError> = null;
			switch (expectIdent("import alias")) {
				case Ok(al): alias = al.name;
				case Err(e): _pe7 = e;
			}
			if (_pe7 != null) return Err(_pe7);
		}
		eatStmtSep();
		return Ok({
			vis: vis,
			path: path,
			symbols: symbols,
			alias: alias,
			span: spanFrom(start, prev().span)
		});
	}

	// ---- Attributes & Visibility ----

	function parseAttrs():Result<Array<Attr>, ParseError> {
		var attrs:Array<Attr> = [];
		while (kindEq(peek().kind, TAt) || kindEq(peek().kind, TAtColon)) {
			var startTok = advance();
			var isColonMeta = kindEq(startTok.kind, TAtColon);
			var nameRes = expectIdent("attribute name");
			var name = "";
			var _pe8:Null<ParseError> = null;
			switch (nameRes) {
				case Ok(id): name = id.name;
				case Err(e): _pe8 = e;
			}
			if (_pe8 != null) return Err(_pe8);
			var args:Array<Expr> = [];
			if (eatKind(TLParen)) {
				while (!isAtEnd() && !kindEq(peek().kind, TRParen)) {
					var argExprRes = parseAttrArg();
					var _pe9:Null<ParseError> = null;
					switch (argExprRes) {
						case Ok(e): args.push(e);
						case Err(err): _pe9 = err;
					}
					if (_pe9 != null) return Err(_pe9);
					// Allow multi-word attribute clauses like `@host(expand K as "where_%(K)")`
					while (!isAtEnd() && !kindEq(peek().kind, TComma) && !kindEq(peek().kind, TRParen)) {
						advance();
					}
					if (!eatKind(TComma)) break;
				}
				var _perr1:Null<ParseError> = errOf(expectKind(TRParen, "')'"));
				if (_perr1 != null) return Err(_perr1);
			}
			attrs.push({
				name: name,
				isColonMeta: isColonMeta,
				args: args,
				span: spanFrom(startTok.span, prev().span)
			});
		}
		return Ok(attrs);
	}

	function parseAttrArg():Result<Expr, ParseError> {
		// Support `key: value` inside @codec(unknown: reject)
		var name = getNameLike(peek());
		if (name != null && kindEq(peekAt(1).kind, TColon)) {
			var kTok = advance();
			advance(); // :
			var vRes = parseExpr();
			var _rk0:Null<Expr> = null;
			var _re0:Null<ParseError> = null;
			switch (vRes) {
				case Ok(v): _rk0 = EBinary(OpEq, EIdent(name, kTok.span), v, spanFrom(kTok.span, prev().span));
				case Err(e): _re0 = e;
			}
			if (_re0 != null) return Err(_re0);
			if (_rk0 != null) return Ok(_rk0);
		}
		return parseExpr();
	}

	function parseVisibility():Visibility {
		if (eatKind(KPub)) {
			// Handle optional pub(pkg)
			if (kindEq(peek().kind, TLParen)) {
				advance();
				while (!isAtEnd() && !kindEq(peek().kind, TRParen)) advance();
				eatKind(TRParen);
				return VPackage;
			}
			return VPublic;
		}
		if (eatKind(KPrivate)) return VPrivate;
		return VPrivate;
	}

	// ---- Top-level Declarations ----

	function parseTopDecl():Result<TopDecl, ParseError> {
		var attrs:Array<Attr> = [];
		var _pe10:Null<ParseError> = null;
		switch (parseAttrs()) {
			case Ok(a): attrs = a;
			case Err(e): _pe10 = e;
		}
		if (_pe10 != null) return Err(_pe10);
		var vis = parseVisibility();

		// Check modifiers before fn: pure, reads, writes, flow, async
		var k = peek().kind;
		if (kindEq(k, KExtern)) {
			return parseExternDecl(vis, attrs);
		}
		if (kindEq(k, KPure) || kindEq(k, KReads) || kindEq(k, KWrites) || kindEq(k, KFlow) || kindEq(k, KAsync) || kindEq(k, KFn)) {
			var _rk1:Null<TopDecl> = null;
			var _re1:Null<ParseError> = null;
			switch (parseFnDecl(vis, attrs, false)) {
				case Ok(f): _rk1 = DFn(f);
				case Err(e): _re1 = e;
			}
			if (_re1 != null) return Err(_re1);
			if (_rk1 != null) return Ok(_rk1);
		}
		if (kindEq(k, KRecord)) return parseRecordDecl(vis, attrs);
		if (kindEq(k, KEnum)) return parseEnumDecl(vis, attrs);
		if (kindEq(k, KInterface)) return parseInterfaceDecl(vis, attrs, false);
		if (kindEq(k, KImpl)) return parseImplDecl(attrs);
		if (kindEq(k, KType)) return parseTypeAliasDecl(vis, attrs);
		if (kindEq(k, KConst)) {
			var _rk2:Null<TopDecl> = null;
			var _re2:Null<ParseError> = null;
			switch (parseConstDecl(vis, attrs)) {
				case Ok(c): _rk2 = DConst(c);
				case Err(e): _re2 = e;
			}
			if (_re2 != null) return Err(_re2);
			if (_rk2 != null) return Ok(_rk2);
		}
		if (kindEq(k, KLet)) return parseTopLetDecl(vis);
		if (kindEq(k, KIsland)) return parseIslandDecl(vis, attrs);
		if (kindEq(k, KGraph)) return parseGraphDecl(vis, attrs);
		if (kindEq(k, KClass)) return parseHostClassDecl(vis, attrs);
		if (kindEq(k, KHost)) return parseHostDecl(vis);
		if (kindEq(k, KFrom)) return parseFromDecl();
		if (kindEq(k, KBudget)) return parseBudgetDecl(vis);
		if (kindEq(k, KDomain)) return parseDomainDecl();
		if (kindEq(k, KSlot)) return parseSlotDecl();
		if (kindEq(k, KAdapter)) return parseAdapterDecl();
		if (kindEq(k, KPlugin)) return parsePluginDecl();
		if (kindEq(k, KLoad)) return parseLoadDecl();
		if (kindEq(k, KProject)) return parseProjectDecl();

		return fail("Unexpected token at top level: '" + peek().lexeme + "'", peek().span);
	}

	function parseExternDecl(vis:Visibility, attrs:Array<Attr>):Result<TopDecl, ParseError> {
		var start = advance().span; // extern
		var hasInnerVis = kindEq(peek().kind, KPub) || kindEq(peek().kind, KPrivate);
		var innerVis = parseVisibility();
		var useVis = hasInnerVis ? innerVis : vis;
		var inner:Null<TopDecl> = null;
		if (kindEq(peek().kind, KInterface)) {
			var _pe11:Null<ParseError> = null;
			switch (parseInterfaceDecl(useVis, attrs, true)) {
				case Ok(d): inner = d;
				case Err(e): _pe11 = e;
			}
			if (_pe11 != null) return Err(_pe11);
		} else if (kindEq(peek().kind, KPure) || kindEq(peek().kind, KReads) || kindEq(peek().kind, KWrites) || kindEq(peek().kind, KFlow) || kindEq(peek().kind, KAsync) || kindEq(peek().kind, KFn)) {
			var _pe12:Null<ParseError> = null;
			switch (parseFnDecl(useVis, attrs, true)) {
				case Ok(f): inner = DFn(f);
				case Err(e): _pe12 = e;
			}
			if (_pe12 != null) return Err(_pe12);
		} else if (kindEq(peek().kind, KRecord)) {
			var _pe13:Null<ParseError> = null;
			switch (parseRecordDecl(useVis, attrs)) {
				case Ok(d): inner = d;
				case Err(e): _pe13 = e;
			}
			if (_pe13 != null) return Err(_pe13);
		} else if (kindEq(peek().kind, KClass)) {
			var _pe14:Null<ParseError> = null;
			switch (parseHostClassDecl(useVis, attrs)) {
				case Ok(d): inner = d;
				case Err(e): _pe14 = e;
			}
			if (_pe14 != null) return Err(_pe14);
		} else if (kindEq(peek().kind, KType)) {
			var _pe15:Null<ParseError> = null;
			switch (parseTypeAliasDecl(useVis, attrs)) {
				case Ok(d): inner = d;
				case Err(e): _pe15 = e;
			}
			if (_pe15 != null) return Err(_pe15);
		} else {
			return fail("Expected declaration after 'extern', found '" + peek().lexeme + "'", peek().span);
		}
		if (inner == null) return fail("Expected declaration after 'extern'", peek().span);
		return Ok(DExtern({
			vis: useVis,
			attrs: attrs,
			inner: inner,
			span: spanFrom(start, prev().span)
		}));
	}

	// ---- Generics & Where clauses ----

	function parseTypeParams():Result<Array<GenericParam>, ParseError> {
		var params:Array<GenericParam> = [];
		if (!eatKind(TLt)) return Ok(params);
		while (!isAtEnd() && !isTypeGt()) {
			var nameRes = expectIdent("type parameter");
			var name = "";
			var pSpan = peek().span;
			var _pe16:Null<ParseError> = null;
			switch (nameRes) {
				case Ok(id):
					name = id.name;
					pSpan = id.span;
				case Err(e): _pe16 = e;
			}
			if (_pe16 != null) return Err(_pe16);
			var bounds:Array<TypeExpr> = [];
			var hasExtends = kindEq(peek().kind, TIdent("")) && getNameLike(peek()) == "extends";
			if (hasExtends || eatKind(TColon)) {
				if (hasExtends) advance();
				var _pe17:Null<ParseError> = null;
				switch (parseTypeExpr()) {
					case Ok(b): bounds.push(b);
					case Err(e): _pe17 = e;
				}
				if (_pe17 != null) return Err(_pe17);
				while (eatKind(TPlus)) {
					var _pe18:Null<ParseError> = null;
					switch (parseTypeExpr()) {
						case Ok(b): bounds.push(b);
						case Err(e): _pe18 = e;
					}
					if (_pe18 != null) return Err(_pe18);
				}
			}
			var defaultType:Null<TypeExpr> = null;
			if (eatKind(TEq)) {
				var _pe19:Null<ParseError> = null;
				switch (parseTypeExpr()) {
					case Ok(dt): defaultType = dt;
					case Err(e): _pe19 = e;
				}
				if (_pe19 != null) return Err(_pe19);
			}
			params.push({
				name: name,
				bounds: bounds,
				defaultType: defaultType,
				span: spanFrom(pSpan, prev().span)
			});
			if (!eatKind(TComma)) break;
		}
		var _perr2:Null<ParseError> = errOf(expectTypeGt());
		if (_perr2 != null) return Err(_perr2);
		return Ok(params);
	}

	function parseWhereBounds():Result<Array<WhereBound>, ParseError> {
		var list:Array<WhereBound> = [];
		if (!eatKind(KWhere)) return Ok(list);
		while (!isAtEnd()) {
			var k = peek().kind;
			if (kindEq(k, TLBrace) || kindEq(k, TEq) || kindEq(k, TSemicolon)) break;
			// Stop if next line starts a new top-level decl
			if (peek().lineBreakBefore && isTopDeclStart(k)) break;
			var tStart = peek().span;
			var targetRes = parseTypeExpr();
			var target:TypeExpr = TyNamed([], [], eofSpan);
			var _pe20:Null<ParseError> = null;
			switch (targetRes) {
				case Ok(t): target = t;
				case Err(e): _pe20 = e;
			}
			if (_pe20 != null) return Err(_pe20);
			// Allow predicate-style where bounds like `allFields<R>(Codec)`
			var bounds:Array<TypeExpr> = [];
			if (!peek().lineBreakBefore && kindEq(peek().kind, TLParen)) {
				var isAllFields = switch (target) {
					case TyNamed(p, a, _) if (p.length == 1 && p[0] == "allFields" && a.length == 1): true;
					default: false;
				};
				if (isAllFields) {
					advance();
					while (!isAtEnd() && !kindEq(peek().kind, TRParen)) {
						var _peAf:Null<ParseError> = null;
						switch (parseTypeExpr()) {
							case Ok(b): bounds.push(b);
							case Err(e): _peAf = e;
						}
						if (_peAf != null) return Err(_peAf);
						if (!eatKind(TComma)) break;
					}
					var _peRp:Null<ParseError> = errOf(expectKind(TRParen, "expected ')' after allFields bound"));
					if (_peRp != null) return Err(_peRp);
				} else {
					skipBalancedParens();
				}
			}
			if (eatKind(TColon)) {
				var _pe21:Null<ParseError> = null;
				switch (parseTypeExpr()) {
					case Ok(b): bounds.push(b);
					case Err(e): _pe21 = e;
				}
				if (_pe21 != null) return Err(_pe21);
				while (eatKind(TPlus)) {
					var _pe22:Null<ParseError> = null;
					switch (parseTypeExpr()) {
						case Ok(b): bounds.push(b);
						case Err(e): _pe22 = e;
					}
					if (_pe22 != null) return Err(_pe22);
				}
			}
			list.push({target: target, bounds: bounds, span: spanFrom(tStart, prev().span)});
			if (!eatKind(TComma)) break;
		}
		return Ok(list);
	}

	function isTopDeclStart(k:TokenKind):Bool {
		var tag = kindTag(k);
		return (tag >= 14 && tag <= 20) || (tag >= 22 && tag <= 36) || (tag >= 46 && tag <= 50) || tag == 57 || tag == 91 || tag == 92;
	}

	// ---- Function declarations ----

	function parseFnDecl(vis:Visibility, attrs:Array<Attr>, isExtern:Bool):Result<FnDecl, ParseError> {
		var start = peek().span;
		var effect:Null<EffectKind> = null;
		var isFlow = false;
		while (true) {
			if (eatKind(KPure)) {
				effect = EPure;
			} else if (eatKind(KReads)) {
				effect = EReads;
			} else if (eatKind(KWrites)) {
				effect = EWrites;
			} else if (eatKind(KFlow)) {
				isFlow = true;
			} else if (eatKind(KAsync)) {
				isFlow = true;
			} else {
				break;
			}
		}
		var _perr3:Null<ParseError> = errOf(expectKind(KFn, "'fn'"));
		if (_perr3 != null) return Err(_perr3);
		var nameRes = expectIdent("function name");
		var name = "";
		var _pe23:Null<ParseError> = null;
		switch (nameRes) {
			case Ok(id): name = id.name;
			case Err(e): _pe23 = e;
		}
		if (_pe23 != null) return Err(_pe23);
		var typeParams:Array<GenericParam> = [];
		var _pe24:Null<ParseError> = null;
		switch (parseTypeParams()) {
			case Ok(tp): typeParams = tp;
			case Err(e): _pe24 = e;
		}
		if (_pe24 != null) return Err(_pe24);
		var params:Array<Param> = [];
		var _pe25:Null<ParseError> = null;
		switch (parseParams()) {
			case Ok(ps): params = ps;
			case Err(e): _pe25 = e;
		}
		if (_pe25 != null) return Err(_pe25);
		// Optional `progress Type` clause on flow functions
		if (matchIdentWord("progress")) {
			advance();
			var _perr4:Null<ParseError> = errOf(parseTypeExpr());
			if (_perr4 != null) return Err(_perr4);
		}
		var retType:Null<TypeExpr> = null;
		if (eatKind(TArrow)) {
			var _pe26:Null<ParseError> = null;
			switch (parseTypeExpr()) {
				case Ok(rt): retType = rt;
				case Err(e): _pe26 = e;
			}
			if (_pe26 != null) return Err(_pe26);
		}
		var fromParam:Null<String> = null;
		if (eatKind(KFrom)) {
			var _pe27:Null<ParseError> = null;
			switch (expectIdent("from parameter")) {
				case Ok(fp): fromParam = fp.name;
				case Err(e): _pe27 = e;
			}
			if (_pe27 != null) return Err(_pe27);
		}
		// Optional emits(...) clause on functions
		if (matchIdentWord("emits") && kindEq(peekAt(1).kind, TLParen)) {
			advance();
			skipBalancedParens();
		}
		var whereBounds:Array<WhereBound> = [];
		var _pe28:Null<ParseError> = null;
		switch (parseWhereBounds()) {
			case Ok(wb): whereBounds = wb;
			case Err(e): _pe28 = e;
		}
		if (_pe28 != null) return Err(_pe28);
		var body:Null<FnBody> = null;
		if (kindEq(peek().kind, TLBrace)) {
			var _pe29:Null<ParseError> = null;
			var _bs29:Null<Array<Stmt>> = null;
			switch (parseBlockStmts()) {
				case Ok(stmts): _bs29 = stmts;
				case Err(e): _pe29 = e;
			}
			if (_pe29 != null) return Err(_pe29);
			if (_bs29 != null) body = FBlock(_bs29);
		} else if (eatKind(TEq)) {
			var _pe30:Null<ParseError> = null;
			switch (parseExpr()) {
				case Ok(ex): body = FExpr(ex);
				case Err(e): _pe30 = e;
			}
			if (_pe30 != null) return Err(_pe30);
		}
		eatStmtSep();
		return Ok({
			vis: vis,
			attrs: attrs,
			effect: effect,
			isFlow: isFlow,
			isExtern: isExtern,
			name: name,
			typeParams: typeParams,
			params: params,
			retType: retType,
			fromParam: fromParam,
			whereBounds: whereBounds,
			body: body,
			span: spanFrom(start, prev().span)
		});
	}

	function matchIdentWord(word:String):Bool {
		var t = peek();
		return kindTag(t.kind) == 10 && t.lexeme == word;
	}

	function skipBalancedParens():Void {
		if (!eatKind(TLParen)) return;
		var depth = 1;
		while (!isAtEnd() && depth > 0) {
			if (eatKind(TLParen)) {
				depth++;
			} else if (eatKind(TRParen)) {
				depth--;
			} else {
				advance();
			}
		}
	}

	function parseParams():Result<Array<Param>, ParseError> {
		var params:Array<Param> = [];
		var _perr5:Null<ParseError> = errOf(expectKind(TLParen, "'('"));
		if (_perr5 != null) return Err(_perr5);
		while (!isAtEnd() && !kindEq(peek().kind, TRParen)) {
			var pStart = peek().span;
			var isMut = false;
			var isInout = false;
			var isSelf = false;
			if (eatKind(KMut)) isMut = true;
			if (eatKind(KInout)) isInout = true;
			var name = "";
			if (eatKind(KSelf)) {
				isSelf = true;
				name = "self";
			} else {
				var _pe31:Null<ParseError> = null;
				switch (expectIdent("parameter name")) {
					case Ok(id): name = id.name;
					case Err(e): _pe31 = e;
				}
				if (_pe31 != null) return Err(_pe31);
			}
			var ty:Null<TypeExpr> = null;
			if (eatKind(TColon)) {
				var _pe32:Null<ParseError> = null;
				switch (parseTypeExpr()) {
					case Ok(t): ty = t;
					case Err(e): _pe32 = e;
				}
				if (_pe32 != null) return Err(_pe32);
			}
			var defaultExpr:Null<Expr> = null;
			if (eatKind(TEq)) {
				var _pe33:Null<ParseError> = null;
				switch (parseExpr()) {
					case Ok(de): defaultExpr = de;
					case Err(e): _pe33 = e;
				}
				if (_pe33 != null) return Err(_pe33);
			}
			params.push({
				name: name,
				ty: ty,
				isInout: isInout,
				isMut: isMut,
				isSelf: isSelf,
				defaultExpr: defaultExpr,
				span: spanFrom(pStart, prev().span)
			});
			if (!eatKind(TComma)) break;
		}
		var _perr6:Null<ParseError> = errOf(expectKind(TRParen, "')'"));
		if (_perr6 != null) return Err(_perr6);
		return Ok(params);
	}

	// ---- Record, Enum, Interface, Impl, Type Alias, Const, Let ----

	function parseRecordDecl(vis:Visibility, attrs:Array<Attr>):Result<TopDecl, ParseError> {
		var start = advance().span; // record
		var name = "";
		var _pe34:Null<ParseError> = null;
		switch (expectIdent("record name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe34 = e;
		}
		if (_pe34 != null) return Err(_pe34);
		var typeParams:Array<GenericParam> = [];
		var _pe35:Null<ParseError> = null;
		switch (parseTypeParams()) {
			case Ok(tp): typeParams = tp;
			case Err(e): _pe35 = e;
		}
		if (_pe35 != null) return Err(_pe35);
		var _perr7:Null<ParseError> = errOf(parseWhereBounds());
		if (_perr7 != null) return Err(_perr7);
		if (matchIdentWord("derive") && kindEq(peekAt(1).kind, TLParen)) {
			advance();
			skipBalancedParens();
		}
		var fields:Array<FieldDecl> = [];
		var methods:Array<FnDecl> = [];
		if (eatKind(TLBrace)) {
			var order = 0;
			while (!isAtEnd() && !kindEq(peek().kind, TRBrace)) {
				skipSeps();
				if (kindEq(peek().kind, TRBrace)) break;
				var fAttrs:Array<Attr> = [];
				var _pe36:Null<ParseError> = null;
				switch (parseAttrs()) {
					case Ok(a): fAttrs = a;
					case Err(e): _pe36 = e;
				}
				if (_pe36 != null) return Err(_pe36);
				var fVis = parseVisibility();
				var fk = peek().kind;
				if (kindEq(fk, KFn) || kindEq(fk, KPure) || kindEq(fk, KReads) || kindEq(fk, KWrites) || kindEq(fk, KFlow) || kindEq(fk, KAsync)) {
					var _pe37:Null<ParseError> = null;
					switch (parseFnDecl(fVis, fAttrs, false)) {
						case Ok(m): methods.push(m);
						case Err(e): _pe37 = e;
					}
					if (_pe37 != null) return Err(_pe37);
				} else {
					var _pe38:Null<ParseError> = null;
					switch (parseFieldDecl(fVis, fAttrs, order)) {
						case Ok(f):
							fields.push(f);
							order++;
						case Err(e): _pe38 = e;
					}
					if (_pe38 != null) return Err(_pe38);
				}
				skipSeps();
			}
			var _perr8:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
			if (_perr8 != null) return Err(_perr8);
		}
		eatStmtSep();
		return Ok(DRecord({
			vis: vis,
			attrs: attrs,
			name: name,
			typeParams: typeParams,
			fields: fields,
			methods: methods,
			span: spanFrom(start, prev().span)
		}));
	}

	function parseFieldDecl(vis:Visibility, attrs:Array<Attr>, order:Int):Result<FieldDecl, ParseError> {
		var fStart = peek().span;
		// Allow optional `var`/`let` prefix in class/record fields
		if (kindEq(peek().kind, KVar) || kindEq(peek().kind, KLet)) advance();
		var fName = "";
		var _pe39:Null<ParseError> = null;
		switch (expectIdent("field name")) {
			case Ok(id): fName = id.name;
			case Err(e): _pe39 = e;
		}
		if (_pe39 != null) return Err(_pe39);
		var _perr9:Null<ParseError> = errOf(expectKind(TColon, "':'"));
		if (_perr9 != null) return Err(_perr9);
		var ty:TypeExpr = TyNamed([], [], eofSpan);
		var _pe40:Null<ParseError> = null;
		switch (parseTypeExpr()) {
			case Ok(t): ty = t;
			case Err(e): _pe40 = e;
		}
		if (_pe40 != null) return Err(_pe40);
		var defaultExpr:Null<Expr> = null;
		if (eatKind(TEq)) {
			var _pe41:Null<ParseError> = null;
			switch (parseExpr()) {
				case Ok(de): defaultExpr = de;
				case Err(e): _pe41 = e;
			}
			if (_pe41 != null) return Err(_pe41);
		}
		return Ok({
			vis: vis,
			attrs: attrs,
			name: fName,
			ty: ty,
			defaultExpr: defaultExpr,
			declOrder: order,
			span: spanFrom(fStart, prev().span)
		});
	}

	function hasAttrNamed(attrs:Array<Attr>, name:String):Bool {
		for (i in 0...attrs.length) {
			if (attrs[i].name == name) return true;
		}
		return false;
	}

	function parseEnumDecl(vis:Visibility, attrs:Array<Attr>):Result<TopDecl, ParseError> {
		var start = advance().span; // enum
		var name = "";
		var _pe42:Null<ParseError> = null;
		switch (expectIdent("enum name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe42 = e;
		}
		if (_pe42 != null) return Err(_pe42);
		var typeParams:Array<GenericParam> = [];
		var _pe43:Null<ParseError> = null;
		switch (parseTypeParams()) {
			case Ok(tp): typeParams = tp;
			case Err(e): _pe43 = e;
		}
		if (_pe43 != null) return Err(_pe43);
		// Optional `tag "field"` clause for internally-tagged enums
		if (matchIdentWord("tag")) {
			advance();
			if (kindTag(peek().kind) == 2) advance();
		}
		var variants:Array<EnumVariant> = [];
		var methods:Array<FnDecl> = [];
		if (eatKind(TLBrace)) {
			var order = 0;
			while (!isAtEnd() && !kindEq(peek().kind, TRBrace)) {
				skipSeps();
				if (kindEq(peek().kind, TRBrace)) break;
				var vAttrs:Array<Attr> = [];
				var _pe44:Null<ParseError> = null;
				switch (parseAttrs()) {
					case Ok(a): vAttrs = a;
					case Err(e): _pe44 = e;
				}
				if (_pe44 != null) return Err(_pe44);
				var vVis = parseVisibility();
				var vk = peek().kind;
				if (kindEq(vk, KFn) || kindEq(vk, KPure) || kindEq(vk, KReads) || kindEq(vk, KWrites) || kindEq(vk, KFlow) || kindEq(vk, KAsync)) {
					var _pe45:Null<ParseError> = null;
					switch (parseFnDecl(vVis, vAttrs, false)) {
						case Ok(m): methods.push(m);
						case Err(e): _pe45 = e;
					}
					if (_pe45 != null) return Err(_pe45);
					continue;
				}
				// Optional `from SourceErr -> Variant` conversion mapping inside enum body
				if (eatKind(KFrom)) {
					var _perr10:Null<ParseError> = errOf(parseTypeExpr());
					if (_perr10 != null) return Err(_perr10);
					var _perr11:Null<ParseError> = errOf(expectKind(TArrow, "'->'"));
					if (_perr11 != null) return Err(_perr11);
					var _perr12:Null<ParseError> = errOf(expectIdent("enum variant name"));
					if (_perr12 != null) return Err(_perr12);
					skipSeps();
					continue;
				}
				var vStart = peek().span;
				var vName = "";
				var _pe46:Null<ParseError> = null;
				switch (expectIdent("enum variant")) {
					case Ok(id): vName = id.name;
					case Err(e): _pe46 = e;
				}
				if (_pe46 != null) return Err(_pe46);
				// Optional tag string literal before payload: `Ok("ok")(items: ...)`
				var hasStringTag = kindTag(peekAt(1).kind) == 2;
				if (kindEq(peek().kind, TLParen) && hasStringTag && kindEq(peekAt(2).kind, TRParen)) {
					advance();
					advance();
					advance();
				}
				var payload:EnumVariantPayload = PVUnit;
				if (eatKind(TLParen)) {
					var tys:Array<TypeExpr> = [];
					var namedFields:Array<FieldDecl> = [];
					var isNamed = false;
					var fOrder = 0;
					while (!isAtEnd() && !kindEq(peek().kind, TRParen)) {
						if (getNameLike(peek()) != null && kindEq(peekAt(1).kind, TColon)) {
							isNamed = true;
							var _pe47:Null<ParseError> = null;
							switch (parseFieldDecl(VPrivate, [], fOrder)) {
								case Ok(fd):
									namedFields.push(fd);
									fOrder++;
								case Err(e): _pe47 = e;
							}
							if (_pe47 != null) return Err(_pe47);
						} else {
							var _pe48:Null<ParseError> = null;
							switch (parseTypeExpr()) {
								case Ok(t): tys.push(t);
								case Err(e): _pe48 = e;
							}
							if (_pe48 != null) return Err(_pe48);
						}
						if (!eatKind(TComma)) break;
					}
					var _perr13:Null<ParseError> = errOf(expectKind(TRParen, "')'"));
					if (_perr13 != null) return Err(_perr13);
					payload = isNamed ? PVNamed(namedFields) : PVTuple(tys);
				} else if (eatKind(TLBrace)) {
					var namedFields:Array<FieldDecl> = [];
					var fOrder = 0;
					while (!isAtEnd() && !kindEq(peek().kind, TRBrace)) {
						skipSeps();
						if (kindEq(peek().kind, TRBrace)) break;
						var _pe49:Null<ParseError> = null;
						switch (parseFieldDecl(VPrivate, [], fOrder)) {
							case Ok(fd):
								namedFields.push(fd);
								fOrder++;
							case Err(e): _pe49 = e;
						}
						if (_pe49 != null) return Err(_pe49);
						skipSeps();
					}
					var _perr14:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
					if (_perr14 != null) return Err(_perr14);
					payload = PVNamed(namedFields);
				}
				// Optional discriminant `= expr`
				if (eatKind(TEq)) {
					var _perr15:Null<ParseError> = errOf(parseExpr());
					if (_perr15 != null) return Err(_perr15);
				}
				variants.push({
					attrs: vAttrs,
					name: vName,
					payload: payload,
					declOrder: order,
					span: spanFrom(vStart, prev().span)
				});
				order++;
				skipSeps();
			}
			var _perr16:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
			if (_perr16 != null) return Err(_perr16);
		}
		eatStmtSep();
		return Ok(DEnum({
			vis: vis,
			attrs: attrs,
			isOpen: hasAttrNamed(attrs, "open"),
			name: name,
			typeParams: typeParams,
			variants: variants,
			methods: methods,
			span: spanFrom(start, prev().span)
		}));
	}

	function parseInterfaceDecl(vis:Visibility, attrs:Array<Attr>, isExtern:Bool):Result<TopDecl, ParseError> {
		var start = advance().span; // interface
		var name = "";
		var _pe50:Null<ParseError> = null;
		switch (expectIdent("interface name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe50 = e;
		}
		if (_pe50 != null) return Err(_pe50);
		var typeParams:Array<GenericParam> = [];
		var _pe51:Null<ParseError> = null;
		switch (parseTypeParams()) {
			case Ok(tp): typeParams = tp;
			case Err(e): _pe51 = e;
		}
		if (_pe51 != null) return Err(_pe51);
		var superBounds:Array<TypeExpr> = [];
		var hasExtends = matchIdentWord("extends");
		if (hasExtends || eatKind(TColon)) {
			if (hasExtends) advance();
			var _pe52:Null<ParseError> = null;
			switch (parseTypeExpr()) {
				case Ok(b): superBounds.push(b);
				case Err(e): _pe52 = e;
			}
			if (_pe52 != null) return Err(_pe52);
			while (eatKind(TPlus) || eatKind(TComma)) {
				if (kindEq(peek().kind, TLBrace)) break;
				var _pe53:Null<ParseError> = null;
				switch (parseTypeExpr()) {
					case Ok(b): superBounds.push(b);
					case Err(e): _pe53 = e;
				}
				if (_pe53 != null) return Err(_pe53);
			}
		}
		var assocTypes:Array<AssocTypeDecl> = [];
		var methods:Array<FnDecl> = [];
		if (eatKind(TLBrace)) {
			while (!isAtEnd() && !kindEq(peek().kind, TRBrace)) {
				skipSeps();
				if (kindEq(peek().kind, TRBrace)) break;
				var mAttrs:Array<Attr> = [];
				var _pe54:Null<ParseError> = null;
				switch (parseAttrs()) {
					case Ok(a): mAttrs = a;
					case Err(e): _pe54 = e;
				}
				if (_pe54 != null) return Err(_pe54);
				var mVis = parseVisibility();
				if (eatKind(KType)) {
					var aStart = prev().span;
					var aName = "";
					var _pe55:Null<ParseError> = null;
					switch (expectIdent("associated type")) {
						case Ok(id): aName = id.name;
						case Err(e): _pe55 = e;
					}
					if (_pe55 != null) return Err(_pe55);
					var bounds:Array<TypeExpr> = [];
					if (eatKind(TColon)) {
						var _pe56:Null<ParseError> = null;
						switch (parseTypeExpr()) {
							case Ok(b): bounds.push(b);
							case Err(e): _pe56 = e;
						}
						if (_pe56 != null) return Err(_pe56);
						while (eatKind(TPlus)) {
							var _pe57:Null<ParseError> = null;
							switch (parseTypeExpr()) {
								case Ok(b): bounds.push(b);
								case Err(e): _pe57 = e;
							}
							if (_pe57 != null) return Err(_pe57);
						}
					}
					var defTy:Null<TypeExpr> = null;
					if (eatKind(TEq)) {
						var _pe58:Null<ParseError> = null;
						switch (parseTypeExpr()) {
							case Ok(dt): defTy = dt;
							case Err(e): _pe58 = e;
						}
						if (_pe58 != null) return Err(_pe58);
					}
					assocTypes.push({name: aName, bounds: bounds, defaultType: defTy, span: spanFrom(aStart, prev().span)});
					eatStmtSep();
				} else if (getNameLike(peek()) != null && (kindEq(peekAt(1).kind, TLParen) || kindEq(peekAt(1).kind, TLt))) {
					var mStart = peek().span;
					var mName = getNameLike(advance());
					var mTypeParams:Array<GenericParam> = [];
					var _pe59:Null<ParseError> = null;
					switch (parseTypeParams()) {
						case Ok(tp): mTypeParams = tp;
						case Err(e): _pe59 = e;
					}
					if (_pe59 != null) return Err(_pe59);
					var mParams:Array<Param> = [];
					var _pe60:Null<ParseError> = null;
					switch (parseParams()) {
						case Ok(ps): mParams = ps;
						case Err(e): _pe60 = e;
					}
					if (_pe60 != null) return Err(_pe60);
					var mRet:Null<TypeExpr> = null;
					if (eatKind(TArrow)) {
						var _pe61:Null<ParseError> = null;
						switch (parseTypeExpr()) {
							case Ok(rt): mRet = rt;
							case Err(e): _pe61 = e;
						}
						if (_pe61 != null) return Err(_pe61);
					}
					var mBody:Null<FnBody> = null;
					if (kindEq(peek().kind, TLBrace)) {
						var _pe62:Null<ParseError> = null;
						switch (parseBlockStmts()) {
							case Ok(ss): mBody = FBlock(ss);
							case Err(e): _pe62 = e;
						}
						if (_pe62 != null) return Err(_pe62);
					}
					eatStmtSep();
					methods.push({
						vis: mVis,
						attrs: mAttrs,
						effect: null,
						isFlow: false,
						isExtern: isExtern,
						name: mName,
						typeParams: mTypeParams,
						params: mParams,
						retType: mRet,
						fromParam: null,
						whereBounds: [],
						body: mBody,
						span: spanFrom(mStart, prev().span)
					});
				} else {
					var _pe63:Null<ParseError> = null;
					switch (parseFnDecl(mVis, mAttrs, isExtern)) {
						case Ok(fn): methods.push(fn);
						case Err(e): _pe63 = e;
					}
					if (_pe63 != null) return Err(_pe63);
				}
			}
			var _perr17:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
			if (_perr17 != null) return Err(_perr17);
		}
		eatStmtSep();
		return Ok(DInterface({
			vis: vis,
			attrs: attrs,
			isExtern: isExtern,
			name: name,
			typeParams: typeParams,
			superBounds: superBounds,
			assocTypes: assocTypes,
			methods: methods,
			span: spanFrom(start, prev().span)
		}));
	}

	function parseImplDecl(attrs:Array<Attr>):Result<TopDecl, ParseError> {
		var start = advance().span; // impl
		var typeParams:Array<GenericParam> = [];
		var _pe64:Null<ParseError> = null;
		switch (parseTypeParams()) {
			case Ok(tp): typeParams = tp;
			case Err(e): _pe64 = e;
		}
		if (_pe64 != null) return Err(_pe64);
		var firstTy:TypeExpr = TyNamed([], [], eofSpan);
		var _pe65:Null<ParseError> = null;
		switch (parseTypeExpr()) {
			case Ok(t): firstTy = t;
			case Err(e): _pe65 = e;
		}
		if (_pe65 != null) return Err(_pe65);
		var iface:Null<TypeExpr> = null;
		var target:TypeExpr = firstTy;
		if (eatKind(KFor)) {
			iface = firstTy;
			var _pe66:Null<ParseError> = null;
			switch (parseTypeExpr()) {
				case Ok(t): target = t;
				case Err(e): _pe66 = e;
			}
			if (_pe66 != null) return Err(_pe66);
		}
		var whereBounds:Array<WhereBound> = [];
		var _pe67:Null<ParseError> = null;
		switch (parseWhereBounds()) {
			case Ok(wb): whereBounds = wb;
			case Err(e): _pe67 = e;
		}
		if (_pe67 != null) return Err(_pe67);
		var assocBindings:Array<AssocTypeBinding> = [];
		var methods:Array<FnDecl> = [];
		if (eatKind(TLBrace)) {
			while (!isAtEnd() && !kindEq(peek().kind, TRBrace)) {
				skipSeps();
				if (kindEq(peek().kind, TRBrace)) break;
				var mAttrs:Array<Attr> = [];
				var _pe68:Null<ParseError> = null;
				switch (parseAttrs()) {
					case Ok(a): mAttrs = a;
					case Err(e): _pe68 = e;
				}
				if (_pe68 != null) return Err(_pe68);
				var mVis = parseVisibility();
				if (eatKind(KType)) {
					var aStart = prev().span;
					var aName = "";
					var _pe69:Null<ParseError> = null;
					switch (expectIdent("associated type binding")) {
						case Ok(id): aName = id.name;
						case Err(e): _pe69 = e;
					}
					if (_pe69 != null) return Err(_pe69);
					var _perr18:Null<ParseError> = errOf(expectKind(TEq, "'='"));
					if (_perr18 != null) return Err(_perr18);
					var _pe70:Null<ParseError> = null;
					switch (parseTypeExpr()) {
						case Ok(t):
							assocBindings.push({name: aName, ty: t, span: spanFrom(aStart, prev().span)});
						case Err(e): _pe70 = e;
					}
					if (_pe70 != null) return Err(_pe70);
					eatStmtSep();
				} else {
					var _pe71:Null<ParseError> = null;
					switch (parseFnDecl(mVis, mAttrs, false)) {
						case Ok(fn): methods.push(fn);
						case Err(e): _pe71 = e;
					}
					if (_pe71 != null) return Err(_pe71);
				}
			}
			var _perr19:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
			if (_perr19 != null) return Err(_perr19);
		}
		eatStmtSep();
		return Ok(DImpl({
			attrs: attrs,
			typeParams: typeParams,
			iface: iface,
			target: target,
			whereBounds: whereBounds,
			assocBindings: assocBindings,
			methods: methods,
			span: spanFrom(start, prev().span)
		}));
	}

	function parseTypeAliasDecl(vis:Visibility, attrs:Array<Attr>):Result<TopDecl, ParseError> {
		var start = advance().span; // type
		var name = "";
		var _pe72:Null<ParseError> = null;
		switch (expectIdent("type alias name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe72 = e;
		}
		if (_pe72 != null) return Err(_pe72);
		var typeParams:Array<GenericParam> = [];
		var _pe73:Null<ParseError> = null;
		switch (parseTypeParams()) {
			case Ok(tp): typeParams = tp;
			case Err(e): _pe73 = e;
		}
		if (_pe73 != null) return Err(_pe73);
		// Optional `: KindType` annotation (e.g. type Key<By extends Dim>: { [By.name]: By } = ...)
		if (eatKind(TColon)) {
			var _perr20:Null<ParseError> = errOf(parseTypeExpr());
			if (_perr20 != null) return Err(_perr20);
		}
		var _perr21:Null<ParseError> = errOf(expectKind(TEq, "'='"));
		if (_perr21 != null) return Err(_perr21);
		var target:TypeExpr = TyNamed([], [], eofSpan);
		var _pe74:Null<ParseError> = null;
		switch (parseTypeExpr()) {
			case Ok(t): target = t;
			case Err(e): _pe74 = e;
		}
		if (_pe74 != null) return Err(_pe74);
		var _perr22:Null<ParseError> = errOf(parseWhereBounds());
		if (_perr22 != null) return Err(_perr22);
		eatStmtSep();
		return Ok(DTypeAlias({
			vis: vis,
			attrs: attrs,
			name: name,
			typeParams: typeParams,
			target: target,
			span: spanFrom(start, prev().span)
		}));
	}

	function parseConstDecl(vis:Visibility, attrs:Array<Attr>):Result<ConstDecl, ParseError> {
		var start = advance().span; // const
		var name = "";
		var _pe75:Null<ParseError> = null;
		switch (expectIdent("const name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe75 = e;
		}
		if (_pe75 != null) return Err(_pe75);
		var ty:Null<TypeExpr> = null;
		if (eatKind(TColon)) {
			var _pe76:Null<ParseError> = null;
			switch (parseTypeExpr()) {
				case Ok(t): ty = t;
				case Err(e): _pe76 = e;
			}
			if (_pe76 != null) return Err(_pe76);
		}
		var _perr23:Null<ParseError> = errOf(expectKind(TEq, "'='"));
		if (_perr23 != null) return Err(_perr23);
		var value:Expr = EBool(false, eofSpan);
		var _pe77:Null<ParseError> = null;
		switch (parseExpr()) {
			case Ok(e): value = e;
			case Err(err): _pe77 = err;
		}
		if (_pe77 != null) return Err(_pe77);
		eatStmtSep();
		return Ok({
			vis: vis,
			attrs: attrs,
			name: name,
			ty: ty,
			value: value,
			span: spanFrom(start, prev().span)
		});
	}

	function parseTopLetDecl(vis:Visibility):Result<TopDecl, ParseError> {
		var start = advance().span; // let
		var name = "";
		var _pe78:Null<ParseError> = null;
		switch (expectIdent("let binding name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe78 = e;
		}
		if (_pe78 != null) return Err(_pe78);
		var ty:Null<TypeExpr> = null;
		if (eatKind(TColon)) {
			var _pe79:Null<ParseError> = null;
			switch (parseTypeExpr()) {
				case Ok(t): ty = t;
				case Err(e): _pe79 = e;
			}
			if (_pe79 != null) return Err(_pe79);
		}
		var _perr24:Null<ParseError> = errOf(expectKind(TEq, "'='"));
		if (_perr24 != null) return Err(_perr24);
		var value:Expr = EBool(false, eofSpan);
		var _pe80:Null<ParseError> = null;
		switch (parseExpr()) {
			case Ok(e): value = e;
			case Err(err): _pe80 = err;
		}
		if (_pe80 != null) return Err(_pe80);
		eatStmtSep();
		return Ok(DLet({
			vis: vis,
			name: name,
			ty: ty,
			value: value,
			span: spanFrom(start, prev().span)
		}));
	}

	// ---- Island & Graph declarations ----

	function parseIslandDecl(vis:Visibility, attrs:Array<Attr>):Result<TopDecl, ParseError> {
		var start = advance().span; // island
		var name = "";
		var _pe81:Null<ParseError> = null;
		switch (expectIdent("island name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe81 = e;
		}
		if (_pe81 != null) return Err(_pe81);
		var typeParams:Array<GenericParam> = [];
		var _pe82:Null<ParseError> = null;
		switch (parseTypeParams()) {
			case Ok(tp): typeParams = tp;
			case Err(e): _pe82 = e;
		}
		if (_pe82 != null) return Err(_pe82);
		// Optional keyed island bracket `[key: Type]`
		if (eatKind(TLBracket)) {
			var bDepth = 1;
			while (!isAtEnd() && bDepth > 0) {
				if (eatKind(TLBracket)) bDepth++;
				else if (eatKind(TRBracket)) bDepth--;
				else advance();
			}
		}
		// Optional documented header modifiers (`with Budget`, `poison 2`, `lifecycle explicit`, `tombstone`, `endsWith main`, `max N [queue N [reject]] [rate N per 1s]`, `replies(...)`)
		while (!isAtEnd() && !kindEq(peek().kind, TLBrace)) {
			if (kindEq(peek().kind, TSemicolon)) break;
			if (matchIdentWord("with")) {
				advance();
				var _perrWith:Null<ParseError> = errOf(expectIdent("budget name after 'with'"));
				if (_perrWith != null) return Err(_perrWith);
			} else if (matchIdentWord("poison")) {
				advance();
				var pTok = peek();
				if (kindTag(pTok.kind) != 0) return fail("Expected integer after 'poison', found '" + pTok.lexeme + "'", pTok.span);
				advance();
			} else if (matchIdentWord("lifecycle")) {
				advance();
				if (!matchIdentWord("explicit")) {
					return fail("Expected 'explicit' after 'lifecycle', found '" + peek().lexeme + "'", peek().span);
				}
				advance();
			} else if (matchIdentWord("tombstone")) {
				advance();
			} else if (matchIdentWord("endsWith")) {
				advance();
				var _perrEnds:Null<ParseError> = errOf(expectIdent("target name after 'endsWith'"));
				if (_perrEnds != null) return Err(_perrEnds);
			} else if (matchIdentWord("max")) {
				advance();
				var mTok = peek();
				if (kindTag(mTok.kind) != 0) return fail("Expected integer after 'max', found '" + mTok.lexeme + "'", mTok.span);
				advance();
			} else if (matchIdentWord("queue")) {
				advance();
				var qTok = peek();
				if (kindTag(qTok.kind) != 0) return fail("Expected integer after 'queue', found '" + qTok.lexeme + "'", qTok.span);
				advance();
			} else if (matchIdentWord("reject")) {
				advance();
			} else if (matchIdentWord("rate")) {
				advance();
				var rTok = peek();
				if (kindTag(rTok.kind) != 0) return fail("Expected integer after 'rate', found '" + rTok.lexeme + "'", rTok.span);
				advance();
				if (!matchIdentWord("per")) {
					return fail("Expected 'per' in 'rate' clause, found '" + peek().lexeme + "'", peek().span);
				}
				advance();
				var dTok = peek();
				var dTag = kindTag(dTok.kind);
				if (dTag != 0 && dTag != 10) return fail("Expected duration after 'per', found '" + dTok.lexeme + "'", dTok.span);
				advance();
			} else if (matchIdentWord("replies")) {
				advance();
				skipBalancedParens();
			} else if (peek().lineBreakBefore && isTopDeclStart(peek().kind)) {
				break;
			} else {
				return fail("Unexpected token in island header: '" + peek().lexeme + "'", peek().span);
			}
		}
		var members:Array<IslandMember> = [];
		if (eatKind(TLBrace)) {
			var _pe83:Null<ParseError> = null;
			switch (parseIslandMembers()) {
				case Ok(ms): members = ms;
				case Err(e): _pe83 = e;
			}
			if (_pe83 != null) return Err(_pe83);
			var _perr25:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
			if (_perr25 != null) return Err(_perr25);
		}
		eatStmtSep();
		return Ok(DIsland({
			vis: vis,
			attrs: attrs,
			name: name,
			typeParams: typeParams,
			members: members,
			span: spanFrom(start, prev().span)
		}));
	}

	function parseIslandMembers():Result<Array<IslandMember>, ParseError> {
		var members:Array<IslandMember> = [];
		while (!isAtEnd() && !kindEq(peek().kind, TRBrace)) {
			skipSeps();
			if (kindEq(peek().kind, TRBrace)) break;
			var mAttrs:Array<Attr> = [];
			var _pe84:Null<ParseError> = null;
			switch (parseAttrs()) {
				case Ok(a): mAttrs = a;
				case Err(e): _pe84 = e;
			}
			if (_pe84 != null) return Err(_pe84);
			var mVis = parseVisibility();
			var mk = peek().kind;

			if (hasAttrNamed(mAttrs, "on")) {
				var hStart = peek().span;
				var portName = "";
				if (kindEq(mk, KFn) || kindEq(mk, KFlow) || kindEq(mk, KPure) || kindEq(mk, KReads) || kindEq(mk, KWrites)) {
					var _pe85:Null<ParseError> = null;
					var _fn85:Null<FnDecl> = null;
					switch (parseFnDecl(mVis, mAttrs, false)) {
						case Ok(fn): _fn85 = fn;
						case Err(e): _pe85 = e;
					}
					if (_pe85 != null) return Err(_pe85);
					if (_fn85 != null) members.push(IMMethod(_fn85));
					continue;
				}
				var onAttr = mAttrs[mAttrs.length - 1];
				if (onAttr.args.length > 0) {
					switch (onAttr.args[0]) {
						case EIdent(n, _): portName = n;
						case ESpecial(n, _): portName = n;
						case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EInterpString(_, _) | EChar(_, _) | EUnit(_) | EField(_, _, _) | EIndex(_, _, _) | ECall(_, _, _, _) | EUnary(_, _, _) | EBinary(_, _, _, _) | ETry(_, _) | EAwait(_, _) | EBlock(_, _, _) | EIf(_, _, _, _) | EMatch(_, _, _) | ERace(_, _) | EClosure(_, _, _, _, _) | ERecordInit(_, _, _) | EArray(_, _) | ETuple(_, _) | EMap(_, _) | EReturn(_, _) | EBreak(_, _) | EContinue(_) | EAs(_, _, _) | EFlowBlock(_, _, _, _) | ESpawn(_, _) | ECancelFlow(_, _) | EJoin(_, _): portName = "event";
					}
				}
				var param:Null<Param> = null;
				if (eatKind(TLParen)) {
					if (!kindEq(peek().kind, TRParen)) {
						var pStart = peek().span;
						var pName = "";
						var _pe86:Null<ParseError> = null;
						switch (expectIdent("handler param")) {
							case Ok(id): pName = id.name;
							case Err(e): _pe86 = e;
						}
						if (_pe86 != null) return Err(_pe86);
						var pTy:Null<TypeExpr> = null;
						if (eatKind(TColon)) {
							var _pe87:Null<ParseError> = null;
							switch (parseTypeExpr()) {
								case Ok(t): pTy = t;
								case Err(e): _pe87 = e;
							}
							if (_pe87 != null) return Err(_pe87);
						}
						param = {name: pName, ty: pTy, isInout: false, isMut: false, isSelf: false, defaultExpr: null, span: spanFrom(pStart, prev().span)};
					}
					var _perr26:Null<ParseError> = errOf(expectKind(TRParen, "')'"));
					if (_perr26 != null) return Err(_perr26);
				} else if (getNameLike(peek()) != null && !kindEq(peekAt(1).kind, TLBrace)) {
					var pStart = peek().span;
					var pName = "";
					var _pe88:Null<ParseError> = null;
					switch (expectIdent("handler param")) {
						case Ok(id): pName = id.name;
						case Err(e): _pe88 = e;
					}
					if (_pe88 != null) return Err(_pe88);
					var pTy:Null<TypeExpr> = null;
					if (eatKind(TColon)) {
						var _pe89:Null<ParseError> = null;
						switch (parseTypeExpr()) {
							case Ok(t): pTy = t;
							case Err(e): _pe89 = e;
						}
						if (_pe89 != null) return Err(_pe89);
					}
					param = {name: pName, ty: pTy, isInout: false, isMut: false, isSelf: false, defaultExpr: null, span: spanFrom(pStart, prev().span)};
				}
				var body:Array<Stmt> = [];
				if (kindEq(peek().kind, TLBrace)) {
					var _pe90:Null<ParseError> = null;
					switch (parseBlockStmts()) {
						case Ok(ss): body = ss;
						case Err(e): _pe90 = e;
					}
					if (_pe90 != null) return Err(_pe90);
				} else if (eatKind(TFatArrow) || eatKind(TEq)) {
					var _pe91:Null<ParseError> = null;
					switch (parseExpr()) {
						case Ok(ex): body.push(SExpr(ex, prev().span));
						case Err(e): _pe91 = e;
					}
					if (_pe91 != null) return Err(_pe91);
				}
				members.push(IMHandler(mAttrs, portName, param, body, spanFrom(hStart, prev().span)));
			} else if (eatKind(KState)) {
				var sStart = prev().span;
				var fields:Array<FieldDecl> = [];
				if (eatKind(TLBrace)) {
					var order = 0;
					while (!isAtEnd() && !kindEq(peek().kind, TRBrace)) {
						skipSeps();
						if (kindEq(peek().kind, TRBrace)) break;
						var _pe92:Null<ParseError> = null;
						switch (parseFieldDecl(VPrivate, [], order)) {
							case Ok(f):
								fields.push(f);
								order++;
							case Err(e): _pe92 = e;
						}
						if (_pe92 != null) return Err(_pe92);
						skipSeps();
					}
					var _perr27:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
					if (_perr27 != null) return Err(_perr27);
				} else {
					var _pe93:Null<ParseError> = null;
					switch (parseFieldDecl(VPrivate, [], 0)) {
						case Ok(f): fields.push(f);
						case Err(e): _pe93 = e;
					}
					if (_pe93 != null) return Err(_pe93);
				}
				members.push(IMState(fields, spanFrom(sStart, prev().span)));
			} else if (eatKind(KIn)) {
				var pStart = prev().span;
				var pName = "";
				var _pe94:Null<ParseError> = null;
				switch (expectIdent("in port name")) {
					case Ok(id): pName = id.name;
					case Err(e): _pe94 = e;
				}
				if (_pe94 != null) return Err(_pe94);
				var _perr28:Null<ParseError> = errOf(expectKind(TColon, "':'"));
				if (_perr28 != null) return Err(_perr28);
				var pTy:TypeExpr = TyNamed([], [], eofSpan);
				var _pe95:Null<ParseError> = null;
				switch (parseTypeExpr()) {
					case Ok(t): pTy = t;
					case Err(e): _pe95 = e;
				}
				if (_pe95 != null) return Err(_pe95);
				// Optional `where ...` refinement or `decode ...`
				skipPortSuffix();
				members.push(IMInPort(pName, pTy, spanFrom(pStart, prev().span)));
			} else if (eatKind(KOut)) {
				var pStart = prev().span;
				var pName = "";
				var _pe96:Null<ParseError> = null;
				switch (expectIdent("out port name")) {
					case Ok(id): pName = id.name;
					case Err(e): _pe96 = e;
				}
				if (_pe96 != null) return Err(_pe96);
				var _perr29:Null<ParseError> = errOf(expectKind(TColon, "':'"));
				if (_perr29 != null) return Err(_perr29);
				var pTy:TypeExpr = TyNamed([], [], eofSpan);
				var _pe97:Null<ParseError> = null;
				switch (parseTypeExpr()) {
					case Ok(t): pTy = t;
					case Err(e): _pe97 = e;
				}
				if (_pe97 != null) return Err(_pe97);
				skipPortSuffix();
				members.push(IMOutPort(pName, pTy, spanFrom(pStart, prev().span)));
			} else if (matchIdentWord("replies")) {
				advance();
				while (!isAtEnd() && !kindEq(peek().kind, TRBrace) && !kindEq(peek().kind, TSemicolon)) {
					if (kindEq(peek().kind, TLParen)) {
						skipBalancedParens();
					} else if (peek().lineBreakBefore && !matchIdentWord("cancelAs") && !matchIdentWord("errorAs")) {
						break;
					} else {
						advance();
					}
				}
			} else if (matchIdentWord("call") || matchIdentWord("serves") || matchIdentWord("calls")) {
				var pStart = advance().span;
				var pName = "";
				var _pe98:Null<ParseError> = null;
				switch (expectIdent("call port name")) {
					case Ok(id): pName = id.name;
					case Err(e): _pe98 = e;
				}
				if (_pe98 != null) return Err(_pe98);
				var _perr30:Null<ParseError> = errOf(expectKind(TColon, "':'"));
				if (_perr30 != null) return Err(_perr30);
				var pTy:TypeExpr = TyNamed([], [], eofSpan);
				var _pe99:Null<ParseError> = null;
				switch (parseTypeExpr()) {
					case Ok(t): pTy = t;
					case Err(e): _pe99 = e;
				}
				if (_pe99 != null) return Err(_pe99);
				if (eatKind(TArrow)) {
					var _perr31:Null<ParseError> = errOf(parseTypeExpr());
					if (_perr31 != null) return Err(_perr31);
				}
				if (matchIdentWord("abort")) advance();
				skipPortSuffix();
				members.push(IMInPort(pName, pTy, spanFrom(pStart, prev().span)));
			} else if (kindEq(mk, KConst)) {
				var _pe100:Null<ParseError> = null;
				var _c100:Null<ConstDecl> = null;
				switch (parseConstDecl(mVis, mAttrs)) {
					case Ok(c): _c100 = c;
					case Err(e): _pe100 = e;
				}
				if (_pe100 != null) return Err(_pe100);
				if (_c100 != null) members.push(IMConst(_c100));
			} else if (kindEq(mk, KFn) || kindEq(mk, KPure) || kindEq(mk, KReads) || kindEq(mk, KWrites) || kindEq(mk, KFlow) || kindEq(mk, KAsync)) {
				var _pe101:Null<ParseError> = null;
				var _fn101:Null<FnDecl> = null;
				switch (parseFnDecl(mVis, mAttrs, false)) {
					case Ok(fn): _fn101 = fn;
					case Err(e): _pe101 = e;
				}
				if (_pe101 != null) return Err(_pe101);
				if (_fn101 != null) members.push(IMMethod(_fn101));
			} else if (kindEq(mk, KGraph)) {
				// Nested graph inside plugin
				var nested = parseGraphDecl(mVis, mAttrs);
				var _perr32:Null<ParseError> = errOf(nested);
				if (_perr32 != null) return Err(_perr32);
			} else if (kindEq(mk, KIsland)) {
				// Nested island inside plugin
				var nested = parseIslandDecl(mVis, mAttrs);
				var _perr33:Null<ParseError> = errOf(nested);
				if (_perr33 != null) return Err(_perr33);
			} else if (matchIdentWord("uses")) {
				var uStart = advance().span;
				var uName = "";
				var _pe102:Null<ParseError> = null;
				switch (expectIdent("uses capability name")) {
					case Ok(id): uName = id.name;
					case Err(e): _pe102 = e;
				}
				if (_pe102 != null) return Err(_pe102);
				var _perrUses:Null<ParseError> = errOf(expectKind(TColon, "':'"));
				if (_perrUses != null) return Err(_perrUses);
				var uTy:TypeExpr = TyNamed([], [], eofSpan);
				var _pe103:Null<ParseError> = null;
				switch (parseTypeExpr()) {
					case Ok(t): uTy = t;
					case Err(e): _pe103 = e;
				}
				if (_pe103 != null) return Err(_pe103);
				skipPortSuffix();
				members.push(IMUses(uName, uTy, spanFrom(uStart, prev().span)));
			} else if (kindEq(mk, KVar)) {
				var _pe104:Null<ParseError> = null;
				switch (parseFieldDecl(mVis, mAttrs, members.length)) {
					case Ok(f): members.push(IMState([f], f.span));
					case Err(e): _pe104 = e;
				}
				if (_pe104 != null) return Err(_pe104);
			} else {
				// Fallback: state field or bare property inside island/adapter/plugin
				if (getNameLike(peek()) != null && kindEq(peekAt(1).kind, TColon)) {
					var _pe105:Null<ParseError> = null;
					switch (parseFieldDecl(mVis, mAttrs, members.length)) {
						case Ok(f): members.push(IMState([f], f.span));
						case Err(e): _pe105 = e;
					}
					if (_pe105 != null) return Err(_pe105);
				} else {
					var _perr34:Null<ParseError> = errOf(parseStmt());
					if (_perr34 != null) return Err(_perr34);
				}
			}
		}
		return Ok(members);
	}

	function skipPortSuffix():Void {
		if (matchIdentWord("decode")) {
			advance();
			if (getNameLike(peek()) != null) advance();
			if (kindEq(peek().kind, TLParen)) skipBalancedParens();
		}
		if (eatKind(KWhere)) {
			while (!isAtEnd() && !peek().lineBreakBefore && !kindEq(peek().kind, TRBrace) && !kindEq(peek().kind, TSemicolon)) {
				if (eatKind(TLBrace)) {
					skipBalancedBraces();
				} else {
					advance();
				}
			}
		}
	}

	function skipBalancedBraces():Void {
		var depth = 1;
		while (!isAtEnd() && depth > 0) {
			if (eatKind(TLBrace)) {
				depth++;
			} else if (eatKind(TRBrace)) {
				depth--;
			} else {
				advance();
			}
		}
	}

	function parseGraphDecl(vis:Visibility, attrs:Array<Attr>):Result<TopDecl, ParseError> {
		var start = advance().span; // graph
		var name = "";
		if (!kindEq(peek().kind, TLBrace) && getNameLike(peek()) != null) {
			name = getNameLike(advance());
		}
		// Optional modifier like `requireFault`
		while (!isAtEnd() && !kindEq(peek().kind, TLBrace)) {
			advance();
		}
		var edges:Array<GraphEdge> = [];
		var discards:Array<Expr> = [];
		if (eatKind(TLBrace)) {
			while (!isAtEnd() && !kindEq(peek().kind, TRBrace)) {
				skipSeps();
				if (kindEq(peek().kind, TRBrace)) break;
				// Handle `thread ui { Dashboard }` or `domain work { ... }`
				if ((matchIdentWord("thread") || kindEq(peek().kind, KDomain)) && getNameLike(peekAt(1)) != null && kindEq(peekAt(2).kind, TLBrace)) {
					advance();
					advance();
					advance();
					skipBalancedBraces();
					continue;
				}
				if (eatKind(KDiscard)) {
					var _pe106:Null<ParseError> = null;
					switch (parseExpr()) {
						case Ok(ex): discards.push(ex);
						case Err(e): _pe106 = e;
					}
					if (_pe106 != null) return Err(_pe106);
					continue;
				}
				var eStart = peek().span;
				var srcRes = parseGraphEndpoint();
				var src:Expr = EBool(false, eofSpan);
				var _pe107:Null<ParseError> = null;
				switch (srcRes) {
					case Ok(s): src = s;
					case Err(e): _pe107 = e;
				}
				if (_pe107 != null) return Err(_pe107);
				var bidi = false;
				if (eatKind(TBidiArrow)) {
					bidi = true;
				} else if (eatKind(TArrow)) {
					bidi = false;
				} else {
					// Not an edge arrow; ignore declarative line inside graph
					continue;
				}
				var tgtRes = parseGraphEndpoint();
				var tgt:Expr = EBool(false, eofSpan);
				var _pe108:Null<ParseError> = null;
				switch (tgtRes) {
					case Ok(t): tgt = t;
					case Err(e): _pe108 = e;
				}
				if (_pe108 != null) return Err(_pe108);
				var policy:Null<WirePolicy> = null;
				var hasDelay = false;
				while (!isAtEnd() && !peek().lineBreakBefore && !kindEq(peek().kind, TRBrace) && !kindEq(peek().kind, TSemicolon)) {
					if (eatKind(KPolicy)) {
						var pStart = prev().span;
						var pKind = "";
						var _pe109:Null<ParseError> = null;
						switch (expectIdent("wire policy kind")) {
							case Ok(id): pKind = id.name;
							case Err(e): _pe109 = e;
						}
						if (_pe109 != null) return Err(_pe109);
						var pArg:Null<Expr> = null;
						if (eatKind(TLParen)) {
							if (!kindEq(peek().kind, TRParen)) {
								var _pe110:Null<ParseError> = null;
								switch (parseExpr()) {
									case Ok(a): pArg = a;
									case Err(e): _pe110 = e;
								}
								if (_pe110 != null) return Err(_pe110);
							}
							var _perr35:Null<ParseError> = errOf(expectKind(TRParen, "')'"));
							if (_perr35 != null) return Err(_perr35);
						}
						policy = {kind: pKind, arg: pArg, span: spanFrom(pStart, prev().span)};
					} else if (eatKind(KDelay)) {
						hasDelay = true;
						if (kindEq(peek().kind, TLParen)) skipBalancedParens();
					} else {
						break;
					}
				}
				edges.push({
					source: src,
					bidi: bidi,
					target: tgt,
					policy: policy,
					hasDelay: hasDelay,
					span: spanFrom(eStart, prev().span)
				});
				eatStmtSep();
			}
			var _perr36:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
			if (_perr36 != null) return Err(_perr36);
		}
		eatStmtSep();
		return Ok(DGraph({
			vis: vis,
			attrs: attrs,
			name: name,
			edges: edges,
			discards: discards,
			span: spanFrom(start, prev().span)
		}));
	}

	function parseGraphEndpoint():Result<Expr, ParseError> {
		var saved = noStructLit;
		noStructLit = true;
		var res = parseExpr();
		noStructLit = saved;
		return res;
	}

	// ---- Host / Class / From / Budget / Domain / Slot / Adapter / Plugin / Load / Project ----

	function parseHostClassDecl(vis:Visibility, attrs:Array<Attr>):Result<TopDecl, ParseError> {
		var start = advance().span; // class
		var name = "";
		var _pe111:Null<ParseError> = null;
		switch (expectIdent("class name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe111 = e;
		}
		if (_pe111 != null) return Err(_pe111);
		var typeParams:Array<GenericParam> = [];
		var _pe112:Null<ParseError> = null;
		switch (parseTypeParams()) {
			case Ok(tp): typeParams = tp;
			case Err(e): _pe112 = e;
		}
		if (_pe112 != null) return Err(_pe112);
		var fields:Array<FieldDecl> = [];
		var methods:Array<FnDecl> = [];
		if (eatKind(TLBrace)) {
			var order = 0;
			while (!isAtEnd() && !kindEq(peek().kind, TRBrace)) {
				skipSeps();
				if (kindEq(peek().kind, TRBrace)) break;
				var mAttrs:Array<Attr> = [];
				var _pe113:Null<ParseError> = null;
				switch (parseAttrs()) {
					case Ok(a): mAttrs = a;
					case Err(e): _pe113 = e;
				}
				if (_pe113 != null) return Err(_pe113);
				var mVis = parseVisibility();
				var mk = peek().kind;
				if (kindEq(mk, KFn) || kindEq(mk, KPure) || kindEq(mk, KReads) || kindEq(mk, KWrites) || kindEq(mk, KFlow) || kindEq(mk, KAsync)) {
					var _pe114:Null<ParseError> = null;
					switch (parseFnDecl(mVis, mAttrs, false)) {
						case Ok(fn): methods.push(fn);
						case Err(e): _pe114 = e;
					}
					if (_pe114 != null) return Err(_pe114);
				} else {
					var _pe115:Null<ParseError> = null;
					switch (parseFieldDecl(mVis, mAttrs, order)) {
						case Ok(f):
							fields.push(f);
							order++;
						case Err(e): _pe115 = e;
					}
					if (_pe115 != null) return Err(_pe115);
				}
				skipSeps();
			}
			var _perr37:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
			if (_perr37 != null) return Err(_perr37);
		}
		eatStmtSep();
		return Ok(DHostClass({
			vis: vis,
			attrs: attrs,
			name: name,
			typeParams: typeParams,
			fields: fields,
			methods: methods,
			span: spanFrom(start, prev().span)
		}));
	}

	function parseHostDecl(vis:Visibility):Result<TopDecl, ParseError> {
		var start = advance().span; // host
		var name = "";
		var _pe116:Null<ParseError> = null;
		switch (expectIdent("host name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe116 = e;
		}
		if (_pe116 != null) return Err(_pe116);
		var args:Array<NamedOrPosArg> = [];
		if (eatKind(TLParen)) {
			var _pe117:Null<ParseError> = null;
			switch (parseCallArgs()) {
				case Ok(as): args = as;
				case Err(e): _pe117 = e;
			}
			if (_pe117 != null) return Err(_pe117);
		}
		var body:Array<Stmt> = [];
		if (eatKind(TLBrace)) {
			while (!isAtEnd() && !kindEq(peek().kind, TRBrace)) {
				if (eatKind(KOut) || eatKind(KIn)) {
					var _perr38:Null<ParseError> = errOf(expectIdent("host port"));
					if (_perr38 != null) return Err(_perr38);
					eatKind(TColon);
					var _perr39:Null<ParseError> = errOf(parseTypeExpr());
					if (_perr39 != null) return Err(_perr39);
					skipPortSuffix();
				} else {
					var _pe118:Null<ParseError> = null;
					switch (parseStmt()) {
						case Ok(s): body.push(s);
						case Err(e): _pe118 = e;
					}
					if (_pe118 != null) return Err(_pe118);
				}
				skipSeps();
			}
			var _perr40:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
			if (_perr40 != null) return Err(_perr40);
		}
		eatStmtSep();
		return Ok(DHost({
			vis: vis,
			name: name,
			args: args,
			body: body,
			span: spanFrom(start, prev().span)
		}));
	}

	function parseFromDecl():Result<TopDecl, ParseError> {
		var start = advance().span; // from
		var source:TypeExpr = TyNamed([], [], eofSpan);
		var _pe119:Null<ParseError> = null;
		switch (parseTypeExpr()) {
			case Ok(t): source = t;
			case Err(e): _pe119 = e;
		}
		if (_pe119 != null) return Err(_pe119);
		var _perr41:Null<ParseError> = errOf(expectKind(TArrow, "'->'"));
		if (_perr41 != null) return Err(_perr41);
		var target:Expr = EBool(false, eofSpan);
		var _pe120:Null<ParseError> = null;
		switch (parseExpr()) {
			case Ok(ex): target = ex;
			case Err(e): _pe120 = e;
		}
		if (_pe120 != null) return Err(_pe120);
		eatStmtSep();
		return Ok(DFrom({source: source, target: target, span: spanFrom(start, prev().span)}));
	}

	function parseFieldInitBlock():Result<Array<FieldInit>, ParseError> {
		var entries:Array<FieldInit> = [];
		var _perr42:Null<ParseError> = errOf(expectKind(TLBrace, "'{'"));
		if (_perr42 != null) return Err(_perr42);
		while (!isAtEnd() && !kindEq(peek().kind, TRBrace)) {
			skipSeps();
			if (kindEq(peek().kind, TRBrace)) break;
			var fStart = peek().span;
			var fName = "";
			var _pe121:Null<ParseError> = null;
			switch (expectIdent("entry name")) {
				case Ok(id): fName = id.name;
				case Err(e): _pe121 = e;
			}
			if (_pe121 != null) return Err(_pe121);
			var val:Expr = EBool(false, eofSpan);
			if (eatKind(TColon) || eatKind(TEq)) {
				var _pe122:Null<ParseError> = null;
				switch (parseExpr()) {
					case Ok(ex): val = ex;
					case Err(e): _pe122 = e;
				}
				if (_pe122 != null) return Err(_pe122);
			} else {
				val = EIdent(fName, fStart);
			}
			entries.push({name: fName, value: val, span: spanFrom(fStart, prev().span)});
			skipSeps();
		}
		var _perr43:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
		if (_perr43 != null) return Err(_perr43);
		return Ok(entries);
	}

	function parseBudgetDecl(vis:Visibility):Result<TopDecl, ParseError> {
		var start = advance().span; // budget
		var name = "";
		var _pe123:Null<ParseError> = null;
		switch (expectIdent("budget name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe123 = e;
		}
		if (_pe123 != null) return Err(_pe123);
		var entries:Array<FieldInit> = [];
		var _pe124:Null<ParseError> = null;
		switch (parseFieldInitBlock()) {
			case Ok(es): entries = es;
			case Err(e): _pe124 = e;
		}
		if (_pe124 != null) return Err(_pe124);
		eatStmtSep();
		return Ok(DBudget({vis: vis, name: name, entries: entries, span: spanFrom(start, prev().span)}));
	}

	function parseDomainDecl():Result<TopDecl, ParseError> {
		var start = advance().span; // domain
		var name = "";
		var _pe125:Null<ParseError> = null;
		switch (expectIdent("domain name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe125 = e;
		}
		if (_pe125 != null) return Err(_pe125);
		var members:Array<String> = [];
		if (eatKind(TLBrace)) {
			while (!isAtEnd() && !kindEq(peek().kind, TRBrace)) {
				var _pe126:Null<ParseError> = null;
				switch (expectIdent("domain member")) {
					case Ok(id): members.push(id.name);
					case Err(e): _pe126 = e;
				}
				if (_pe126 != null) return Err(_pe126);
				skipSeps();
			}
			var _perr44:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
			if (_perr44 != null) return Err(_perr44);
		}
		eatStmtSep();
		return Ok(DDomain({name: name, members: members, span: spanFrom(start, prev().span)}));
	}

	function parseSlotDecl():Result<TopDecl, ParseError> {
		var start = advance().span; // slot
		var name = "";
		var _pe127:Null<ParseError> = null;
		switch (expectIdent("slot name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe127 = e;
		}
		if (_pe127 != null) return Err(_pe127);
		var _perr45:Null<ParseError> = errOf(expectKind(TColon, "':'"));
		if (_perr45 != null) return Err(_perr45);
		var ty:TypeExpr = TyNamed([], [], eofSpan);
		var _pe128:Null<ParseError> = null;
		switch (parseTypeExpr()) {
			case Ok(t): ty = t;
			case Err(e): _pe128 = e;
		}
		if (_pe128 != null) return Err(_pe128);
		eatStmtSep();
		return Ok(DSlot({name: name, ty: ty, span: spanFrom(start, prev().span)}));
	}

	function parseAdapterDecl():Result<TopDecl, ParseError> {
		var start = advance().span; // adapter
		var name = "";
		var _pe129:Null<ParseError> = null;
		switch (expectIdent("adapter name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe129 = e;
		}
		if (_pe129 != null) return Err(_pe129);
		var contractArgs:Array<Expr> = [];
		if (eatKind(KContract) && eatKind(TLParen)) {
			while (!isAtEnd() && !kindEq(peek().kind, TRParen)) {
				var _pe130:Null<ParseError> = null;
				switch (parseExpr()) {
					case Ok(ex): contractArgs.push(ex);
					case Err(e): _pe130 = e;
				}
				if (_pe130 != null) return Err(_pe130);
				// Allow `abort text -> abort` or other modifier tokens before `,` or `)`
				while (!isAtEnd() && !kindEq(peek().kind, TComma) && !kindEq(peek().kind, TRParen)) {
					advance();
				}
				if (!eatKind(TComma)) break;
			}
			var _perr46:Null<ParseError> = errOf(expectKind(TRParen, "')'"));
			if (_perr46 != null) return Err(_perr46);
		}
		var members:Array<IslandMember> = [];
		if (eatKind(TLBrace)) {
			var _pe131:Null<ParseError> = null;
			switch (parseIslandMembers()) {
				case Ok(ms): members = ms;
				case Err(e): _pe131 = e;
			}
			if (_pe131 != null) return Err(_pe131);
			var _perr47:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
			if (_perr47 != null) return Err(_perr47);
		}
		eatStmtSep();
		return Ok(DAdapter({name: name, contractArgs: contractArgs, members: members, span: spanFrom(start, prev().span)}));
	}

	function parsePluginDecl():Result<TopDecl, ParseError> {
		var start = advance().span; // plugin
		var name = "";
		var _pe132:Null<ParseError> = null;
		switch (expectIdent("plugin name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe132 = e;
		}
		if (_pe132 != null) return Err(_pe132);
		var _perr48:Null<ParseError> = errOf(expectKind(TColon, "':'"));
		if (_perr48 != null) return Err(_perr48);
		var ty:TypeExpr = TyNamed([], [], eofSpan);
		var _pe133:Null<ParseError> = null;
		switch (parseTypeExpr()) {
			case Ok(t): ty = t;
			case Err(e): _pe133 = e;
		}
		if (_pe133 != null) return Err(_pe133);
		var members:Array<IslandMember> = [];
		if (eatKind(TLBrace)) {
			var _pe134:Null<ParseError> = null;
			switch (parseIslandMembers()) {
				case Ok(ms): members = ms;
				case Err(e): _pe134 = e;
			}
			if (_pe134 != null) return Err(_pe134);
			var _perr49:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
			if (_perr49 != null) return Err(_perr49);
		}
		eatStmtSep();
		return Ok(DPlugin({name: name, ty: ty, members: members, span: spanFrom(start, prev().span)}));
	}

	function parseLoadDecl():Result<TopDecl, ParseError> {
		var start = advance().span; // load
		var pluginName = "";
		var _pe135:Null<ParseError> = null;
		switch (expectIdent("plugin name")) {
			case Ok(id): pluginName = id.name;
			case Err(e): _pe135 = e;
		}
		if (_pe135 != null) return Err(_pe135);
		var _perr50:Null<ParseError> = errOf(expectKind(KInto, "'into'"));
		if (_perr50 != null) return Err(_perr50);
		var slotName = "";
		var _pe136:Null<ParseError> = null;
		switch (expectIdent("slot name")) {
			case Ok(id): slotName = id.name;
			case Err(e): _pe136 = e;
		}
		if (_pe136 != null) return Err(_pe136);
		eatStmtSep();
		return Ok(DLoad({pluginName: pluginName, slotName: slotName, span: spanFrom(start, prev().span)}));
	}

	function parseProjectDecl():Result<TopDecl, ParseError> {
		var start = advance().span; // project
		var entries:Array<FieldInit> = [];
		var _pe137:Null<ParseError> = null;
		switch (parseFieldInitBlock()) {
			case Ok(es): entries = es;
			case Err(e): _pe137 = e;
		}
		if (_pe137 != null) return Err(_pe137);
		eatStmtSep();
		return Ok(DProject({entries: entries, span: spanFrom(start, prev().span)}));
	}

	// ---- Type Expressions ----

	function parseTypeExpr():Result<TypeExpr, ParseError> {
		var leftRes = parseTypeAtom();
		var left:TypeExpr = TyNamed([], [], eofSpan);
		var _pe138:Null<ParseError> = null;
		switch (leftRes) {
			case Ok(t): left = t;
			case Err(e): _pe138 = e;
		}
		if (_pe138 != null) return Err(_pe138);
		// Union `A | B`, record merge `A + { ... }`, record minus `A - { k1, k2 }`
		while (true) {
			if (eatKind(TPipe)) {
				var _pe139:Null<ParseError> = null;
				var _rt139:Null<TypeExpr> = null;
				switch (parseTypeAtom()) {
					case Ok(right): _rt139 = right;
					case Err(e): _pe139 = e;
				}
				if (_pe139 != null) return Err(_pe139);
				if (_rt139 != null) left = TyUnion(left, _rt139, spanFrom(typeSpan(left), prev().span));
			} else if (kindEq(peek().kind, TMinus) && kindEq(peekAt(1).kind, TLBrace)) {
				advance(); // -
				advance(); // {
				var keys:Array<String> = [];
				while (!isAtEnd() && !kindEq(peek().kind, TRBrace)) {
					var _pe140:Null<ParseError> = null;
					switch (expectIdent("excluded field name")) {
						case Ok(id): keys.push(id.name);
						case Err(e): _pe140 = e;
					}
					if (_pe140 != null) return Err(_pe140);
					skipSeps();
				}
				var _perr51:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
				if (_perr51 != null) return Err(_perr51);
				left = TyMinus(left, keys, spanFrom(typeSpan(left), prev().span));
			} else if (kindEq(peek().kind, TMinus) && kindTag(peekAt(1).kind) == 2) {
				advance(); // -
				var strTok = advance();
				left = TyMinus(left, [strTok.lexeme], spanFrom(typeSpan(left), prev().span));
			} else if (kindEq(peek().kind, TMinus) && kindEq(peekAt(1).kind, TLBracket)) {
				advance(); // -
				advance(); // [
				var minusKeys:Array<String> = [];
				while (!isAtEnd() && !kindEq(peek().kind, TRBracket)) {
					if (kindTag(peek().kind) == 2) {
						minusKeys.push(advance().lexeme);
					} else {
						break;
					}
					if (!eatKind(TComma)) break;
				}
				var _perr51b:Null<ParseError> = errOf(expectKind(TRBracket, "']'"));
				if (_perr51b != null) return Err(_perr51b);
				left = TyMinus(left, minusKeys, spanFrom(typeSpan(left), prev().span));
			} else if (kindEq(peek().kind, TPlus) && kindEq(peekAt(1).kind, TLBrace)) {
				advance(); // +
				var _pe141:Null<ParseError> = null;
				switch (parseTypeRecord()) {
					case Ok(rec):
						left = TyPlus(left, rec, spanFrom(typeSpan(left), prev().span));
					case Err(e): _pe141 = e;
				}
				if (_pe141 != null) return Err(_pe141);
			} else {
				break;
			}
		}
		return Ok(left);
	}

	function typeSpan(t:TypeExpr):Span {
		return switch (t) {
			case TyNamed(_, _, sp): sp;
			case TyFn(_, _, _, sp): sp;
			case TyTuple(_, sp): sp;
			case TyDyn(_, sp): sp;
			case TyRecord(_, sp): sp;
			case TyUnion(_, _, sp): sp;
			case TyPlus(_, _, sp): sp;
			case TyMinus(_, _, sp): sp;
			case TyLiteral(_, sp): sp;
			case TyInout(_, sp): sp;
			case TyCall(_, _, sp): sp;
			case TyArrayLit(_, sp): sp;
			case TyMatch(_, _, sp): sp;
			case TySelf(sp): sp;
			case TyUnit(sp): sp;
		};
	}

	function parseTypeAtom():Result<TypeExpr, ParseError> {
		var t = peek();
		var start = t.span;

		// Type match expression: `match X { pat => body, ... }`
		if (kindEq(t.kind, KMatch)) {
			advance();
			var savedPos = pos;
			var savedGt = pendingGt;
			var savedNSL = noStructLit;
			noStructLit = true;
			var scOk = false;
			var scTy:TypeExpr = TyNamed([], [], eofSpan);
			switch (parseTypeExpr()) {
				case Ok(st):
					scTy = st;
					scOk = true;
				case Err(_):
					scOk = false;
			}
			noStructLit = savedNSL;
			if (scOk && eatKind(TLBrace)) {
				var bracePos = pos;
				var braceGt = pendingGt;
				var arms:Array<TypeMatchArm> = [];
				var armsOk = true;
				while (!isAtEnd() && !kindEq(peek().kind, TRBrace)) {
					skipSeps();
					if (kindEq(peek().kind, TRBrace)) break;
					var aStart = peek().span;
					var pOk = false;
					var patTy:TypeExpr = TyNamed([], [], eofSpan);
					switch (parseTypeExpr()) {
						case Ok(pt):
							patTy = pt;
							pOk = true;
						case Err(_):
							pOk = false;
					}
					if (!pOk || !eatKind(TFatArrow)) {
						armsOk = false;
						break;
					}
					var bOk = false;
					var bodyTy:TypeExpr = TyNamed([], [], eofSpan);
					switch (parseTypeExpr()) {
						case Ok(bt):
							bodyTy = bt;
							bOk = true;
						case Err(_):
							bOk = false;
					}
					if (!bOk) {
						armsOk = false;
						break;
					}
					arms.push({pattern: patTy, body: bodyTy, span: spanFrom(aStart, prev().span)});
					skipSeps();
				}
				if (armsOk && eatKind(TRBrace)) {
					return Ok(TyMatch(scTy, arms, spanFrom(start, prev().span)));
				}
				pos = bracePos;
				pendingGt = braceGt;
				skipBalancedBraces();
				return Ok(TyLiteral("match", spanFrom(start, prev().span)));
			}
			// Fallback: skip as value match expression
			pos = savedPos;
			pendingGt = savedGt;
			var saved = noStructLit;
			noStructLit = true;
			var scRes = parseExpr();
			noStructLit = saved;
			var _perr52:Null<ParseError> = errOf(scRes);
			if (_perr52 != null) return Err(_perr52);
			if (eatKind(TLBrace)) {
				skipBalancedBraces();
			}
			return Ok(TyLiteral("match", spanFrom(start, prev().span)));
		}

		// Type if expression: `if cond { T } else { U }`
		if (kindEq(t.kind, KIf)) {
			advance();
			var saved = noStructLit;
			noStructLit = true;
			var condRes = parseExpr();
			noStructLit = saved;
			var _perr53:Null<ParseError> = errOf(condRes);
			if (_perr53 != null) return Err(_perr53);
			var thenTy:Null<TypeExpr> = null;
			var elseTy:Null<TypeExpr> = null;
			if (eatKind(TLBrace)) {
				var thenStart = pos;
				switch (parseTypeExpr()) {
					case Ok(tt): thenTy = tt;
					case Err(_):
				}
				pos = thenStart;
				skipBalancedBraces();
			}
			while (eatKind(KElse)) {
				if (eatKind(KIf)) {
					var saved2 = noStructLit;
					noStructLit = true;
					var _perr89:Null<ParseError> = errOf(parseExpr());
					if (_perr89 != null) {
						noStructLit = saved2;
						return Err(_perr89);
					}
					noStructLit = saved2;
					if (eatKind(TLBrace)) skipBalancedBraces();
				} else if (eatKind(TLBrace)) {
					var elseStart = pos;
					switch (parseTypeExpr()) {
						case Ok(et): elseTy = et;
						case Err(_):
					}
					pos = elseStart;
					skipBalancedBraces();
					break;
				} else {
					break;
				}
			}
			if (elseTy != null) return Ok(elseTy);
			if (thenTy != null) return Ok(thenTy);
			return Ok(TyLiteral("if", spanFrom(start, prev().span)));
		}

		if (eatKind(KInout)) {
			var _rk3:Null<TypeExpr> = null;
			var _re3:Null<ParseError> = null;
			switch (parseTypeAtom()) {
				case Ok(inner): _rk3 = inner;
				case Err(e): _re3 = e;
			}
			if (_re3 != null) return Err(_re3);
			if (_rk3 != null) return Ok(TyInout(_rk3, spanFrom(start, prev().span)));
		}
		if (eatKind(KDyn)) {
			var _rk4:Null<TypeExpr> = null;
			var _re4:Null<ParseError> = null;
			switch (parseTypeAtom()) {
				case Ok(iface): _rk4 = iface;
				case Err(e): _re4 = e;
			}
			if (_re4 != null) return Err(_re4);
			if (_rk4 != null) return Ok(TyDyn(_rk4, spanFrom(start, prev().span)));
		}
		if (eatKind(KSelfType)) {
			if (!kindEq(peek().kind, TDot)) {
				return Ok(TySelf(start));
			}
			var selfPath = ["Self"];
			while (eatKind(TDot)) {
				var _pe142:Null<ParseError> = null;
				switch (expectIdent("associated type segment")) {
					case Ok(id): selfPath.push(id.name);
					case Err(e): _pe142 = e;
				}
				if (_pe142 != null) return Err(_pe142);
			}
			return Ok(TyNamed(selfPath, [], spanFrom(start, prev().span)));
		}
		if (kindTag(t.kind) == 2) {
			var tok = advance();
			return Ok(TyLiteral(tok.lexeme, tok.span));
		}
		if (kindEq(t.kind, KFlow) && kindEq(peekAt(1).kind, KFn)) {
			advance();
			return parseFnType(true, start);
		}
		if (kindEq(t.kind, KFn)) {
			return parseFnType(false, start);
		}
		if (eatKind(TLParen)) {
			if (eatKind(TRParen)) {
				return Ok(TyUnit(spanFrom(start, prev().span)));
			}
			var items:Array<TypeExpr> = [];
			while (!isAtEnd() && !kindEq(peek().kind, TRParen)) {
				var _pe143:Null<ParseError> = null;
				switch (parseTypeExpr()) {
					case Ok(it): items.push(it);
					case Err(e): _pe143 = e;
				}
				if (_pe143 != null) return Err(_pe143);
				if (!eatKind(TComma)) break;
			}
			var _perr54:Null<ParseError> = errOf(expectKind(TRParen, "')'"));
			if (_perr54 != null) return Err(_perr54);
			if (eatKind(TArrow)) {
				var _rk5:Null<TypeExpr> = null;
				var _re5:Null<ParseError> = null;
				switch (parseTypeExpr()) {
					case Ok(rt): _rk5 = TyFn(items, rt, false, spanFrom(start, prev().span));
					case Err(e): _re5 = e;
				}
				if (_re5 != null) return Err(_re5);
				if (_rk5 != null) return Ok(_rk5);
			}
			if (items.length == 1) return Ok(items[0]);
			return Ok(TyTuple(items, spanFrom(start, prev().span)));
		}
		if (kindEq(t.kind, TLBrace)) {
			return parseTypeRecord();
		}
		if (kindEq(t.kind, TLBracket)) {
			advance();
			if (eatKind(TRBracket)) {
				return Ok(TyArrayLit([], spanFrom(start, prev().span)));
			}
			var arrItems:Array<TypeExpr> = [];
			var firstRes = parseTypeExpr();
			var _rk6:Null<TypeExpr> = null;
			var _re6:Null<ParseError> = null;
			switch (firstRes) {
				case Ok(it): arrItems.push(it);
				case Err(e): _re6 = e;
			}
			if (_re6 != null) return Err(_re6);
			if (eatKind(TComma)) {
				while (!isAtEnd() && !kindEq(peek().kind, TRBracket)) {
					var _peArr:Null<ParseError> = null;
					switch (parseTypeExpr()) {
						case Ok(it2): arrItems.push(it2);
						case Err(e): _peArr = e;
					}
					if (_peArr != null) return Err(_peArr);
					if (!eatKind(TComma)) break;
				}
				var _perr55a:Null<ParseError> = errOf(expectKind(TRBracket, "']'"));
				if (_perr55a != null) return Err(_perr55a);
				return Ok(TyArrayLit(arrItems, spanFrom(start, prev().span)));
			}
			var _perr55:Null<ParseError> = errOf(expectKind(TRBracket, "']'"));
			if (_perr55 != null) return Err(_perr55);
			_rk6 = TyNamed(["Array"], [arrItems[0]], spanFrom(start, prev().span));
			if (_rk6 != null) return Ok(_rk6);
		}

		// Named type path `Foo.Bar<A, B>` or type function call `record(...)`
		var path:Array<String> = [];
		var name = getNameLike(t);
		if (name == null) {
			return fail("Expected type expression, found '" + t.lexeme + "'", t.span);
		}
		advance();
		path.push(name);
		while (eatKind(TDot)) {
			var _pe144:Null<ParseError> = null;
			switch (expectIdent("type path segment")) {
				case Ok(id): path.push(id.name);
				case Err(e): _pe144 = e;
			}
			if (_pe144 != null) return Err(_pe144);
		}
		if (kindEq(peek().kind, TLParen)) {
			// Type function call such as renameKeys(R, CamelCase) or unionOf([literal("GET"), ...])
			var savedPos = pos;
			var savedGt = pendingGt;
			advance(); // (
			var callArgs:Array<TypeExpr> = [];
			var callOk = true;
			while (!isAtEnd() && !kindEq(peek().kind, TRParen)) {
				var aStart = peek().span;
				var aOk = false;
				var argTy:TypeExpr = TyNamed([], [], eofSpan);
				switch (parseTypeExpr()) {
					case Ok(at):
						argTy = at;
						aOk = true;
					case Err(_):
						aOk = false;
				}
				if (!aOk) {
					callOk = false;
					break;
				}
				// Support `From -> To` arrow arg used by `mapFieldTypes(R, From -> To)`
				if (eatKind(TArrow)) {
					var rOk = false;
					var rhsTy:TypeExpr = TyNamed([], [], eofSpan);
					switch (parseTypeExpr()) {
						case Ok(rt):
							rhsTy = rt;
							rOk = true;
						case Err(_):
							rOk = false;
					}
					if (!rOk) {
						callOk = false;
						break;
					}
					argTy = TyFn([argTy], rhsTy, false, spanFrom(aStart, prev().span));
				}
				callArgs.push(argTy);
				if (!eatKind(TComma)) break;
			}
			if (callOk && eatKind(TRParen)) {
				return Ok(TyCall(path.join("."), callArgs, spanFrom(start, prev().span)));
			}
			// Fallback for non-TypeExpr call syntax in other trywrites
			pos = savedPos;
			pendingGt = savedGt;
			skipBalancedParens();
			return Ok(TyCall(path.join("."), [], spanFrom(start, prev().span)));
		}
		var args:Array<TypeExpr> = [];
		if (eatKind(TLt)) {
			while (!isAtEnd() && !isTypeGt()) {
				var _pe145:Null<ParseError> = null;
				switch (parseTypeExpr()) {
					case Ok(a): args.push(a);
					case Err(e): _pe145 = e;
				}
				if (_pe145 != null) return Err(_pe145);
				if (!eatKind(TComma)) break;
			}
			var _perr56:Null<ParseError> = errOf(expectTypeGt());
			if (_perr56 != null) return Err(_perr56);
		}
		// Optional type index `R[K]`
		var hasTypeIndex = false;
		while (!peek().lineBreakBefore && eatKind(TLBracket)) {
			hasTypeIndex = true;
			var bDepth = 1;
			while (!isAtEnd() && bDepth > 0) {
				if (eatKind(TLBracket)) bDepth++;
				else if (eatKind(TRBracket)) bDepth--;
				else advance();
			}
		}
		if (hasTypeIndex) {
			return Ok(TyNamed(["__index"], [TyNamed(path, args, spanFrom(start, prev().span))], spanFrom(start, prev().span)));
		}
		// Optional trailing `?` nullable shorthand
		if (eatKind(TQuestion)) {
			return Ok(TyNamed(["Option"], [TyNamed(path, args, spanFrom(start, prev().span))], spanFrom(start, prev().span)));
		}
		return Ok(TyNamed(path, args, spanFrom(start, prev().span)));
	}

	function parseFnType(isFlow:Bool, start:Span):Result<TypeExpr, ParseError> {
		advance(); // fn
		var _perr57:Null<ParseError> = errOf(expectKind(TLParen, "'('"));
		if (_perr57 != null) return Err(_perr57);
		var params:Array<TypeExpr> = [];
		while (!isAtEnd() && !kindEq(peek().kind, TRParen)) {
			if (eatKind(KInout) || eatKind(KMut)) {}
			if (getNameLike(peek()) != null && kindEq(peekAt(1).kind, TColon)) {
				advance();
				advance();
			}
			var _pe146:Null<ParseError> = null;
			switch (parseTypeExpr()) {
				case Ok(pt): params.push(pt);
				case Err(e): _pe146 = e;
			}
			if (_pe146 != null) return Err(_pe146);
			if (!eatKind(TComma)) break;
		}
		var _perr58:Null<ParseError> = errOf(expectKind(TRParen, "')'"));
		if (_perr58 != null) return Err(_perr58);
		var ret:TypeExpr = TyUnit(prev().span);
		if (eatKind(TArrow)) {
			var _pe147:Null<ParseError> = null;
			switch (parseTypeExpr()) {
				case Ok(rt): ret = rt;
				case Err(e): _pe147 = e;
			}
			if (_pe147 != null) return Err(_pe147);
		}
		return Ok(TyFn(params, ret, isFlow, spanFrom(start, prev().span)));
	}

	function parseTypeRecord():Result<TypeExpr, ParseError> {
		var start = advance().span; // {
		var fields:Array<FieldDecl> = [];
		var order = 0;
		while (!isAtEnd() && !kindEq(peek().kind, TRBrace)) {
			skipSeps();
			if (kindEq(peek().kind, TRBrace)) break;
			// Handle computed type key `{ [By.name]: By }`
			if (eatKind(TLBracket)) {
				var depth = 1;
				var keyParts:Array<String> = [];
				while (!isAtEnd() && depth > 0) {
					if (eatKind(TLBracket)) depth++;
					else if (eatKind(TRBracket)) depth--;
					else {
						keyParts.push(advance().lexeme);
					}
				}
				var _perr59:Null<ParseError> = errOf(expectKind(TColon, "':'"));
				if (_perr59 != null) return Err(_perr59);
				var _pe148:Null<ParseError> = null;
				var _ty148:Null<TypeExpr> = null;
				switch (parseTypeExpr()) {
					case Ok(ty): _ty148 = ty;
					case Err(e): _pe148 = e;
				}
				if (_pe148 != null) return Err(_pe148);
				if (_ty148 != null) {
					fields.push({
						vis: VPrivate,
						attrs: [],
						name: "[" + keyParts.join("") + "]",
						ty: _ty148,
						defaultExpr: null,
						declOrder: order,
						span: spanFrom(start, prev().span)
					});
					order++;
				}
			} else {
				var _pe149:Null<ParseError> = null;
				switch (parseFieldDecl(VPrivate, [], order)) {
					case Ok(fd):
						fields.push(fd);
						order++;
					case Err(e): _pe149 = e;
				}
				if (_pe149 != null) return Err(_pe149);
			}
			skipSeps();
		}
		var _perr60:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
		if (_perr60 != null) return Err(_perr60);
		return Ok(TyRecord(fields, spanFrom(start, prev().span)));
	}

	// ---- Patterns ----

	function parsePattern():Result<Pattern, ParseError> {
		var leftRes = parsePatternAtom();
		var left:Pattern = PWildcard(eofSpan);
		var _pe150:Null<ParseError> = null;
		switch (leftRes) {
			case Ok(p): left = p;
			case Err(e): _pe150 = e;
		}
		if (_pe150 != null) return Err(_pe150);
		while (eatKind(TPipe)) {
			var _pe151:Null<ParseError> = null;
			var _rt151:Null<Pattern> = null;
			switch (parsePatternAtom()) {
				case Ok(right): _rt151 = right;
				case Err(e): _pe151 = e;
			}
			if (_pe151 != null) return Err(_pe151);
			if (_rt151 != null) left = POr(left, _rt151, spanFrom(patSpan(left), prev().span));
		}
		return Ok(left);
	}

	function patSpan(p:Pattern):Span {
		return switch (p) {
			case PWildcard(sp): sp;
			case PIdent(_, sp): sp;
			case PLit(_, sp): sp;
			case PTuple(_, sp): sp;
			case PVariant(_, _, _, sp): sp;
			case PRecord(_, _, _, sp): sp;
			case POr(_, _, sp): sp;
		};
	}

	function parsePatternAtom():Result<Pattern, ParseError> {
		var t = peek();
		var start = t.span;

		var _tk = t.kind;
		if (kindTag(_tk) == 10 && t.lexeme == "_") {
			advance();
			return Ok(PWildcard(start));
		}
		if (kindTag(_tk) == 11) {
			advance();
			return Ok(PVariant([t.lexeme], [], [], start));
		}
		var ptag = kindTag(t.kind); var isPatLit = ptag == 0 || ptag == 1 || ptag == 2 || ptag == 3 || ptag == 4 || ptag == 70 || ptag == 71 || ptag == 99;
		if (isPatLit) {
			var litRes = parsePrimary();
			var _rk7:Null<Pattern> = null;
			var _re7:Null<ParseError> = null;
			switch (litRes) {
				case Ok(ex): _rk7 = PLit(ex, spanFrom(start, prev().span));
				case Err(e): _re7 = e;
			}
			if (_re7 != null) return Err(_re7);
			if (_rk7 != null) return Ok(_rk7);
		}
		if (eatKind(TLParen)) {
			var items:Array<Pattern> = [];
			while (!isAtEnd() && !kindEq(peek().kind, TRParen)) {
				var _pe152:Null<ParseError> = null;
				switch (parsePattern()) {
					case Ok(p): items.push(p);
					case Err(e): _pe152 = e;
				}
				if (_pe152 != null) return Err(_pe152);
				if (!eatKind(TComma)) break;
			}
			var _perr61:Null<ParseError> = errOf(expectKind(TRParen, "')'"));
			if (_perr61 != null) return Err(_perr61);
			if (items.length == 1) return Ok(items[0]);
			return Ok(PTuple(items, spanFrom(start, prev().span)));
		}
		if (eatKind(TLBrace)) {
			var fields:Array<PatternField> = [];
			var hasRest = false;
			while (!isAtEnd() && !kindEq(peek().kind, TRBrace)) {
				if (eatKind(TDotDot)) {
					hasRest = true;
					skipSeps();
					break;
				}
				var fStart = peek().span;
				var fName = "";
				var _pe153:Null<ParseError> = null;
				switch (expectIdent("pattern field")) {
					case Ok(id): fName = id.name;
					case Err(e): _pe153 = e;
				}
				if (_pe153 != null) return Err(_pe153);
				var sub:Null<Pattern> = null;
				if (eatKind(TColon)) {
					var _pe154:Null<ParseError> = null;
					switch (parsePattern()) {
						case Ok(p): sub = p;
						case Err(e): _pe154 = e;
					}
					if (_pe154 != null) return Err(_pe154);
				}
				fields.push({name: fName, pat: sub, span: spanFrom(fStart, prev().span)});
				skipSeps();
			}
			var _perr62:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
			if (_perr62 != null) return Err(_perr62);
			return Ok(PRecord(null, fields, hasRest, spanFrom(start, prev().span)));
		}
		// Identifier / Variant path `Ok(x)` / `Foo.Bar { a, b }`
		var name = getNameLike(t);
		if (name == null) {
			return fail("Expected pattern, found '" + t.lexeme + "'", t.span);
		}
		advance();
		var path:Array<String> = [name];
		while (eatKind(TDot)) {
			var _pe155:Null<ParseError> = null;
			switch (expectIdent("pattern path segment")) {
				case Ok(id): path.push(id.name);
				case Err(e): _pe155 = e;
			}
			if (_pe155 != null) return Err(_pe155);
		}
		// Optional generic type parameters on type match arm: `Option<U> => ...`
		var genericTypeArgs:Array<Pattern> = [];
		if (kindEq(peek().kind, TLt)) {
			var gDepth = 0;
			while (!isAtEnd()) {
				if (eatKind(TLt)) {
					gDepth++;
				} else if (eatKind(TGt)) {
					gDepth--;
					if (gDepth == 0) break;
				} else if (eatKind(TShr)) {
					gDepth -= 2;
					if (gDepth <= 0) break;
				} else if (eatKind(TUShr)) {
					gDepth -= 3;
					if (gDepth <= 0) break;
				} else {
					var gtTok = advance();
					if (gDepth == 1) {
						var gtName = getNameLike(gtTok);
						if (gtName != null) {
							genericTypeArgs.push(PIdent(gtName, gtTok.span));
						}
					}
				}
			}
		}
		if (eatKind(TLParen)) {
			var args:Array<Pattern> = [];
			var named:Array<PatternField> = [];
			while (!isAtEnd() && !kindEq(peek().kind, TRParen)) {
				if (getNameLike(peek()) != null && kindEq(peekAt(1).kind, TColon)) {
					var fStart = peek().span;
					var fName = getNameLike(advance());
					advance(); // :
					var _pe156:Null<ParseError> = null;
					switch (parsePattern()) {
						case Ok(p): named.push({name: fName, pat: p, span: spanFrom(fStart, prev().span)});
						case Err(e): _pe156 = e;
					}
					if (_pe156 != null) return Err(_pe156);
				} else {
					var _pe157:Null<ParseError> = null;
					switch (parsePattern()) {
						case Ok(p): args.push(p);
						case Err(e): _pe157 = e;
					}
					if (_pe157 != null) return Err(_pe157);
				}
				if (!eatKind(TComma)) break;
			}
			var _perr63:Null<ParseError> = errOf(expectKind(TRParen, "')'"));
			if (_perr63 != null) return Err(_perr63);
			return Ok(PVariant(path, args, named, spanFrom(start, prev().span)));
		}
		if (eatKind(TLBrace)) {
			var recPatFields:Array<PatternField> = [];
			var recPatHasRest = false;
			while (!isAtEnd() && !kindEq(peek().kind, TRBrace)) {
				if (eatKind(TDotDot)) {
					recPatHasRest = true;
					skipSeps();
					break;
				}
				var fStart = peek().span;
				var fName = "";
				var _pe158:Null<ParseError> = null;
				switch (expectIdent("pattern field")) {
					case Ok(id): fName = id.name;
					case Err(e): _pe158 = e;
				}
				if (_pe158 != null) return Err(_pe158);
				var sub:Null<Pattern> = null;
				if (eatKind(TColon)) {
					var _pe159:Null<ParseError> = null;
					switch (parsePattern()) {
						case Ok(p): sub = p;
						case Err(e): _pe159 = e;
					}
					if (_pe159 != null) return Err(_pe159);
				}
				recPatFields.push({name: fName, pat: sub, span: spanFrom(fStart, prev().span)});
				skipSeps();
			}
			var _perr64:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
			if (_perr64 != null) return Err(_perr64);
			return Ok(PRecord(path, recPatFields, recPatHasRest, spanFrom(start, prev().span)));
		}
		if (genericTypeArgs.length > 0) {
			return Ok(PVariant(path, genericTypeArgs, [], spanFrom(start, prev().span)));
		}
		if (path.length == 1) {
			return Ok(PIdent(path[0], start));
		}
		return Ok(PVariant(path, [], [], spanFrom(start, prev().span)));
	}

	// ---- Blocks & Statements ----

	function parseBlockStmts():Result<Array<Stmt>, ParseError> {
		var stmts:Array<Stmt> = [];
		var _perr65:Null<ParseError> = errOf(expectKind(TLBrace, "'{'"));
		if (_perr65 != null) return Err(_perr65);
		while (!isAtEnd() && !kindEq(peek().kind, TRBrace)) {
			eatStmtSep();
			if (kindEq(peek().kind, TRBrace)) break;
			var _pe160:Null<ParseError> = null;
			switch (parseStmt()) {
				case Ok(s): stmts.push(s);
				case Err(e): _pe160 = e;
			}
			if (_pe160 != null) return Err(_pe160);
			eatStmtSep();
		}
		var _perr66:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
		if (_perr66 != null) return Err(_perr66);
		return Ok(stmts);
	}

	function parseStmt():Result<Stmt, ParseError> {
		var k = peek().kind;
		var start = peek().span;

		if (eatKind(KLet)) {
			var pat:Pattern = PWildcard(eofSpan);
			var _pe161:Null<ParseError> = null;
			switch (parsePattern()) {
				case Ok(p): pat = p;
				case Err(e): _pe161 = e;
			}
			if (_pe161 != null) return Err(_pe161);
			var ty:Null<TypeExpr> = null;
			if (eatKind(TColon)) {
				var _pe162:Null<ParseError> = null;
				switch (parseTypeExpr()) {
					case Ok(t): ty = t;
					case Err(e): _pe162 = e;
				}
				if (_pe162 != null) return Err(_pe162);
			}
			var _perr67:Null<ParseError> = errOf(expectKind(TEq, "'='"));
			if (_perr67 != null) return Err(_perr67);
			var init:Expr = EBool(false, eofSpan);
			var _pe163:Null<ParseError> = null;
			switch (parseExpr()) {
				case Ok(ex): init = ex;
				case Err(e): _pe163 = e;
			}
			if (_pe163 != null) return Err(_pe163);
			var elseBlock:Null<Array<Stmt>> = null;
			if (eatKind(KElse)) {
				var _pe164:Null<ParseError> = null;
				switch (parseBlockStmts()) {
					case Ok(eb): elseBlock = eb;
					case Err(e): _pe164 = e;
				}
				if (_pe164 != null) return Err(_pe164);
			}
			return Ok(SLet(pat, ty, init, elseBlock, spanFrom(start, prev().span)));
		}
		if (eatKind(KVar)) {
			var name = "";
			var _pe165:Null<ParseError> = null;
			switch (expectIdent("variable name")) {
				case Ok(id): name = id.name;
				case Err(e): _pe165 = e;
			}
			if (_pe165 != null) return Err(_pe165);
			var varTy:Null<TypeExpr> = null;
			if (eatKind(TColon)) {
				var _pe166:Null<ParseError> = null;
				switch (parseTypeExpr()) {
					case Ok(t): varTy = t;
					case Err(e): _pe166 = e;
				}
				if (_pe166 != null) return Err(_pe166);
			}
			var _perr68:Null<ParseError> = errOf(expectKind(TEq, "'='"));
			if (_perr68 != null) return Err(_perr68);
			var varInit:Expr = EBool(false, eofSpan);
			var _pe167:Null<ParseError> = null;
			switch (parseExpr()) {
				case Ok(ex): varInit = ex;
				case Err(e): _pe167 = e;
			}
			if (_pe167 != null) return Err(_pe167);
			return Ok(SVar(name, varTy, varInit, spanFrom(start, prev().span)));
		}
		if (eatKind(KReturn)) {
			var val:Null<Expr> = null;
			if (!isAtEnd() && !peek().lineBreakBefore && !kindEq(peek().kind, TRBrace) && !kindEq(peek().kind, TSemicolon)) {
				var _pe168:Null<ParseError> = null;
				switch (parseExpr()) {
					case Ok(ex): val = ex;
					case Err(e): _pe168 = e;
				}
				if (_pe168 != null) return Err(_pe168);
			}
			return Ok(SReturn(val, spanFrom(start, prev().span)));
		}
		if (eatKind(KBreak)) {
			var val:Null<Expr> = null;
			if (!isAtEnd() && !peek().lineBreakBefore && !kindEq(peek().kind, TRBrace) && !kindEq(peek().kind, TSemicolon)) {
				var _pe169:Null<ParseError> = null;
				switch (parseExpr()) {
					case Ok(ex): val = ex;
					case Err(e): _pe169 = e;
				}
				if (_pe169 != null) return Err(_pe169);
			}
			return Ok(SBreak(val, spanFrom(start, prev().span)));
		}
		if (eatKind(KContinue)) {
			return Ok(SContinue(start));
		}
		if (eatKind(KDefer)) {
			var _rk8:Null<Stmt> = null;
			var _re8:Null<ParseError> = null;
			switch (parseStmt()) {
				case Ok(inner): _rk8 = SDefer(inner, spanFrom(start, prev().span));
				case Err(e): _re8 = e;
			}
			if (_re8 != null) return Err(_re8);
			if (_rk8 != null) return Ok(_rk8);
		}
		if (eatKind(KFor)) {
			var forPat:Pattern = PWildcard(eofSpan);
			var _pe170:Null<ParseError> = null;
			switch (parsePattern()) {
				case Ok(p): forPat = p;
				case Err(e): _pe170 = e;
			}
			if (_pe170 != null) return Err(_pe170);
			// Support `for k, v in map`
			if (eatKind(TComma)) {
				var pats:Array<Pattern> = [forPat];
				while (!isAtEnd() && !kindEq(peek().kind, KIn)) {
					var _pe171:Null<ParseError> = null;
					switch (parsePattern()) {
						case Ok(p2): pats.push(p2);
						case Err(e): _pe171 = e;
					}
					if (_pe171 != null) return Err(_pe171);
					if (!eatKind(TComma)) break;
				}
				forPat = PTuple(pats, spanFrom(start, prev().span));
			}
			var _perr69:Null<ParseError> = errOf(expectKind(KIn, "'in'"));
			if (_perr69 != null) return Err(_perr69);
			var saved = noStructLit;
			noStructLit = true;
			var iterRes = parseExpr();
			noStructLit = saved;
			var iter:Expr = EBool(false, eofSpan);
			var _pe172:Null<ParseError> = null;
			switch (iterRes) {
				case Ok(ex): iter = ex;
				case Err(e): _pe172 = e;
			}
			if (_pe172 != null) return Err(_pe172);
			var body:Array<Stmt> = [];
			var _pe173:Null<ParseError> = null;
			switch (parseBlockStmts()) {
				case Ok(bs): body = bs;
				case Err(e): _pe173 = e;
			}
			if (_pe173 != null) return Err(_pe173);
			return Ok(SFor(forPat, iter, body, spanFrom(start, prev().span)));
		}
		if (eatKind(KWhile)) {
			var saved = noStructLit;
			noStructLit = true;
			var condRes = parseExpr();
			noStructLit = saved;
			var cond:Expr = EBool(false, eofSpan);
			var _pe174:Null<ParseError> = null;
			switch (condRes) {
				case Ok(ex): cond = ex;
				case Err(e): _pe174 = e;
			}
			if (_pe174 != null) return Err(_pe174);
			var whileBody:Array<Stmt> = [];
			var _pe175:Null<ParseError> = null;
			switch (parseBlockStmts()) {
				case Ok(bs): whileBody = bs;
				case Err(e): _pe175 = e;
			}
			if (_pe175 != null) return Err(_pe175);
			return Ok(SWhile(cond, whileBody, spanFrom(start, prev().span)));
		}
		if (eatKind(KLoop)) {
			var loopBody:Array<Stmt> = [];
			var _pe176:Null<ParseError> = null;
			switch (parseBlockStmts()) {
				case Ok(bs): loopBody = bs;
				case Err(e): _pe176 = e;
			}
			if (_pe176 != null) return Err(_pe176);
			return Ok(SLoop(loopBody, spanFrom(start, prev().span)));
		}
		if (eatKind(KCheckpoint)) {
			var label:Expr = EUnit(start);
			if (eatKind(TLParen)) {
				if (!kindEq(peek().kind, TRParen)) {
					var _pe177:Null<ParseError> = null;
					switch (parseExpr()) {
						case Ok(ex): label = ex;
						case Err(e): _pe177 = e;
					}
					if (_pe177 != null) return Err(_pe177);
				}
				var _perr70:Null<ParseError> = errOf(expectKind(TRParen, "')'"));
				if (_perr70 != null) return Err(_perr70);
			}
			return Ok(SCheckpoint(label, spanFrom(start, prev().span)));
		}

		// Expression, emit (`port <- val`), or assignment (`lhs = rhs`, `+=`, etc.)
		// Special statement form: `reply req, val`
		if (matchIdentWord("reply") && !kindEq(peekAt(1).kind, TLParen) && !kindEq(peekAt(1).kind, TLeftArrow) && !kindEq(peekAt(1).kind, TEq) && !kindEq(peekAt(1).kind, TDot)) {
			advance(); // reply
			var rArgs:Array<NamedOrPosArg> = [];
			while (!isAtEnd() && !peek().lineBreakBefore && !kindEq(peek().kind, TRBrace) && !kindEq(peek().kind, TSemicolon)) {
				var raStart = peek().span;
				var _pe178:Null<ParseError> = null;
				switch (parseExpr()) {
					case Ok(ex):
						rArgs.push({name: null, isInout: false, value: ex, span: spanFrom(raStart, prev().span)});
					case Err(e): _pe178 = e;
				}
				if (_pe178 != null) return Err(_pe178);
				if (!eatKind(TComma)) break;
			}
			var rSpan = spanFrom(start, prev().span);
			return Ok(SExpr(ECall(EIdent("reply", start), [], rArgs, rSpan), rSpan));
		}
		var exprRes = parseExpr();
		var expr:Expr = EBool(false, eofSpan);
		var _pe179:Null<ParseError> = null;
		switch (exprRes) {
			case Ok(ex): expr = ex;
			case Err(e): _pe179 = e;
		}
		if (_pe179 != null) return Err(_pe179);
		if (eatKind(TLeftArrow)) {
			var _rk9:Null<Stmt> = null;
			var _re9:Null<ParseError> = null;
			switch (parseExpr()) {
				case Ok(val): _rk9 = SEmit(expr, val, spanFrom(start, prev().span));
				case Err(e): _re9 = e;
			}
			if (_re9 != null) return Err(_re9);
			if (_rk9 != null) return Ok(_rk9);
		}
		var aOp:Null<AssignOp> = matchAssignOp(peek().kind);
		if (aOp != null) {
			advance();
			var _rk10:Null<Stmt> = null;
			var _re10:Null<ParseError> = null;
			switch (parseExpr()) {
				case Ok(val): _rk10 = SAssign(expr, aOp, val, spanFrom(start, prev().span));
				case Err(e): _re10 = e;
			}
			if (_re10 != null) return Err(_re10);
			if (_rk10 != null) return Ok(_rk10);
		}
		return Ok(SExpr(expr, spanFrom(start, prev().span)));
	}

	function matchAssignOp(k:TokenKind):Null<AssignOp> {
		var tag = kindTag(k);
		if (tag == 108) return AEq;
		if (tag == 103) return APlusEq;
		if (tag == 104) return AMinusEq;
		if (tag == 105) return AStarEq;
		if (tag == 106) return ASlashEq;
		if (tag == 107) return APercentEq;
		return null;
	}

	// ---- Pratt Expression Parser ----

	function parseExpr():Result<Expr, ParseError> {
		return parseBinary(1);
	}

	function binPrec(k:TokenKind):Int {
		var tag = kindTag(k);
		if (tag == 97) return 1;
		if (tag == 90) return 2;
		if (tag == 117) return 3;
		if (tag == 116) return 4;
		if (tag == 120) return 5;
		if (tag == 121) return 6;
		if (tag == 119) return 7;
		if (tag == 109 || tag == 110 || tag == 115) return 8;
		if (tag == 111 || tag == 112 || tag == 113 || tag == 114 || tag == 68) return 9;
		if (tag == 87 || tag == 88) return 10;
		if (tag == 123 || tag == 124 || tag == 125) return 11;
		if (tag == 98 || tag == 99) return 12;
		if (tag == 100 || tag == 101 || tag == 102) return 13;
		return 0;
	}

	function binOpOf(k:TokenKind):BinOp {
		var tag = kindTag(k);
		if (tag == 97) return OpPipe;
		if (tag == 90) return OpNullCoalesce;
		if (tag == 117) return OpOr;
		if (tag == 116) return OpAnd;
		if (tag == 120) return OpBitOr;
		if (tag == 121) return OpBitXor;
		if (tag == 119) return OpBitAnd;
		if (tag == 109) return OpEq;
		if (tag == 110) return OpNotEq;
		if (tag == 115) return OpSpaceship;
		if (tag == 111) return OpLt;
		if (tag == 112) return OpLtEq;
		if (tag == 113) return OpGt;
		if (tag == 114) return OpGtEq;
		if (tag == 68) return OpIs;
		if (tag == 87) return OpRange;
		if (tag == 88) return OpRangeEq;
		if (tag == 123) return OpShl;
		if (tag == 124) return OpShr;
		if (tag == 125) return OpUShr;
		if (tag == 98) return OpAdd;
		if (tag == 99) return OpSub;
		if (tag == 100) return OpMul;
		if (tag == 101) return OpDiv;
		if (tag == 102) return OpMod;
		return OpAdd;
	}

	function exprSpan(e:Expr):Span {
		return switch (e) {
			case EInt(_, _, sp): sp;
			case EFloat(_, _, sp): sp;
			case EBool(_, sp): sp;
			case EString(_, _, sp): sp;
			case EInterpString(_, sp): sp;
			case EChar(_, sp): sp;
			case EUnit(sp): sp;
			case EIdent(_, sp): sp;
			case ESpecial(_, sp): sp;
			case EField(_, _, sp): sp;
			case EIndex(_, _, sp): sp;
			case ECall(_, _, _, sp): sp;
			case EUnary(_, _, sp): sp;
			case EBinary(_, _, _, sp): sp;
			case ETry(_, sp): sp;
			case EAwait(_, sp): sp;
			case EBlock(_, _, sp): sp;
			case EIf(_, _, _, sp): sp;
			case EMatch(_, _, sp): sp;
			case ERace(_, sp): sp;
			case EClosure(_, _, _, _, sp): sp;
			case ERecordInit(_, _, sp): sp;
			case EArray(_, sp): sp;
			case ETuple(_, sp): sp;
			case EMap(_, sp): sp;
			case EReturn(_, sp): sp;
			case EBreak(_, sp): sp;
			case EContinue(sp): sp;
			case EAs(_, _, sp): sp;
			case EFlowBlock(_, _, _, sp): sp;
			case ESpawn(_, sp): sp;
			case ECancelFlow(_, sp): sp;
			case EJoin(_, sp): sp;
		};
	}

	function parseBinary(minPrec:Int):Result<Expr, ParseError> {
		var leftRes = parseUnary();
		var left:Expr = EBool(false, eofSpan);
		var _pe180:Null<ParseError> = null;
		switch (leftRes) {
			case Ok(ex): left = ex;
			case Err(e): _pe180 = e;
		}
		if (_pe180 != null) return Err(_pe180);
		while (true) {
			// Handle `expr as Type`
			if (eatKind(KAs)) {
				var _pe181:Null<ParseError> = null;
				var _ty181:Null<TypeExpr> = null;
				switch (parseTypeExpr()) {
					case Ok(ty): _ty181 = ty;
					case Err(e): _pe181 = e;
				}
				if (_pe181 != null) return Err(_pe181);
				if (_ty181 != null) left = EAs(left, _ty181, spanFrom(exprSpan(left), prev().span));
				continue;
			}
			var k = peek().kind;
			var prec = binPrec(k);
			if (prec < minPrec) break;
			// Do not cross newline into a unary `-` or `|`
			if (peek().lineBreakBefore && (kindEq(k, TMinus) || kindEq(k, TPipe))) break;
			advance();
			var op = binOpOf(k);
			var rightRes = parseBinary(prec + 1);
			var _pe182:Null<ParseError> = null;
			var _rt182:Null<Expr> = null;
			switch (rightRes) {
				case Ok(right): _rt182 = right;
				case Err(e): _pe182 = e;
			}
			if (_pe182 != null) return Err(_pe182);
			if (_rt182 != null) left = EBinary(op, left, _rt182, spanFrom(exprSpan(left), prev().span));
		}
		return Ok(left);
	}

	function parseUnary():Result<Expr, ParseError> {
		var start = peek().span;
		if (eatKind(TMinus)) {
			var _rk11:Null<Expr> = null;
			var _re11:Null<ParseError> = null;
			switch (parseUnary()) {
				case Ok(op): _rk11 = EUnary(UNeg, op, spanFrom(start, prev().span));
				case Err(e): _re11 = e;
			}
			if (_re11 != null) return Err(_re11);
			if (_rk11 != null) return Ok(_rk11);
		}
		if (eatKind(TBang)) {
			var _rk12:Null<Expr> = null;
			var _re12:Null<ParseError> = null;
			switch (parseUnary()) {
				case Ok(op): _rk12 = EUnary(UNot, op, spanFrom(start, prev().span));
				case Err(e): _re12 = e;
			}
			if (_re12 != null) return Err(_re12);
			if (_rk12 != null) return Ok(_rk12);
		}
		if (eatKind(TTilde)) {
			var _rk13:Null<Expr> = null;
			var _re13:Null<ParseError> = null;
			switch (parseUnary()) {
				case Ok(op): _rk13 = EUnary(UBitNot, op, spanFrom(start, prev().span));
				case Err(e): _re13 = e;
			}
			if (_re13 != null) return Err(_re13);
			if (_rk13 != null) return Ok(_rk13);
		}
		if (eatKind(KAwait)) {
			var _rk14:Null<Expr> = null;
			var _re14:Null<ParseError> = null;
			switch (parseUnary()) {
				case Ok(op): _rk14 = EAwait(op, spanFrom(start, prev().span));
				case Err(e): _re14 = e;
			}
			if (_re14 != null) return Err(_re14);
			if (_rk14 != null) return Ok(_rk14);
		}
		if (matchIdentWord("spawn") && !peekAt(1).lineBreakBefore && (kindEq(peekAt(1).kind, TLBrace) || getNameLike(peekAt(1)) != null)) {
			advance(); // spawn
			var _rk15:Null<Expr> = null;
			var _re15:Null<ParseError> = null;
			switch (parseUnary()) {
				case Ok(target): _rk15 = target;
				case Err(e): _re15 = e;
			}
			if (_re15 != null) return Err(_re15);
			if (_rk15 != null) return Ok(ESpawn(_rk15, spanFrom(start, prev().span)));
		}
		if (matchIdentWord("join") && !peekAt(1).lineBreakBefore && (getNameLike(peekAt(1)) != null || kindEq(peekAt(1).kind, TLParen))) {
			advance(); // join
			var _rk16:Null<Expr> = null;
			var _re16:Null<ParseError> = null;
			switch (parseUnary()) {
				case Ok(handle): _rk16 = handle;
				case Err(e): _re16 = e;
			}
			if (_re16 != null) return Err(_re16);
			if (_rk16 != null) return Ok(EJoin(_rk16, spanFrom(start, prev().span)));
		}
		if (eatKind(KInout)) {
			// Pass-through for `inout x` expression argument
			return parseUnary();
		}
		return parsePostfix();
	}

	function parsePostfix():Result<Expr, ParseError> {
		var exprRes = parsePrimary();
		var expr:Expr = EBool(false, eofSpan);
		var _pe183:Null<ParseError> = null;
		switch (exprRes) {
			case Ok(ex): expr = ex;
			case Err(e): _pe183 = e;
		}
		if (_pe183 != null) return Err(_pe183);
		while (true) {
			var t = peek();
			if (eatKind(TDot)) {
				var fTok = peek();
				var fName = getNameLike(fTok);
				var _fIsInt = kindTag(fTok.kind) == 0;
				if (fName != null) {
					advance();
					expr = EField(expr, fName, spanFrom(exprSpan(expr), fTok.span));
				} else if (_fIsInt) {
					advance();
					expr = EField(expr, fTok.lexeme, spanFrom(exprSpan(expr), fTok.span));
				} else {
					return fail("Expected field or method name after '.', found '" + fTok.lexeme + "'", fTok.span);
				}
			} else if (eatKind(TTurbofish)) {
				var typeArgs:Array<TypeExpr> = [];
				while (!isAtEnd() && !isTypeGt()) {
					var _pe184:Null<ParseError> = null;
					switch (parseTypeExpr()) {
						case Ok(ta): typeArgs.push(ta);
						case Err(e): _pe184 = e;
					}
					if (_pe184 != null) return Err(_pe184);
					if (!eatKind(TComma)) break;
				}
				var _perr71:Null<ParseError> = errOf(expectTypeGt());
				if (_perr71 != null) return Err(_perr71);
				var args:Array<NamedOrPosArg> = [];
				if (eatKind(TLParen)) {
					var _pe185:Null<ParseError> = null;
					switch (parseCallArgs()) {
						case Ok(as): args = as;
						case Err(e): _pe185 = e;
					}
					if (_pe185 != null) return Err(_pe185);
				}
				expr = ECall(expr, typeArgs, args, spanFrom(exprSpan(expr), prev().span));
			} else if (!t.lineBreakBefore && eatKind(TLParen)) {
				var callArgs:Array<NamedOrPosArg> = [];
				var _pe186:Null<ParseError> = null;
				switch (parseCallArgs()) {
					case Ok(as): callArgs = as;
					case Err(e): _pe186 = e;
				}
				if (_pe186 != null) return Err(_pe186);
				expr = ECall(expr, [], callArgs, spanFrom(exprSpan(expr), prev().span));
			} else if (!t.lineBreakBefore && eatKind(TLBracket)) {
				var idxRes = parseExpr();
				var _idx187:Expr = EBool(false, eofSpan);
				var _pe187a:Null<ParseError> = null;
				switch (idxRes) {
					case Ok(idx): _idx187 = idx;
					case Err(e): _pe187a = e;
				}
				if (_pe187a != null) return Err(_pe187a);
				var _pe187:Null<ParseError> = null;
				switch (expectKind(TRBracket, "']'")) {
					case Ok(_):
						expr = EIndex(expr, _idx187, spanFrom(exprSpan(expr), prev().span));
					case Err(e): _pe187 = e;
				}
				if (_pe187 != null) return Err(_pe187);
			} else if (eatKind(TQuestion)) {
				expr = ETry(expr, spanFrom(exprSpan(expr), prev().span));
			} else if (!noStructLit && !t.lineBreakBefore && kindEq(t.kind, TLBrace)) {
				// Either record init `Foo { a: 1 }` / `A.B { x }` OR trailing closure `each(skipSame) { it.id }`
				var path = exprAsPath(expr);
				var isCall = false;
				switch (expr) {
					case ECall(_, _, _, _): isCall = true;
					case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EInterpString(_, _) | EChar(_, _) | EUnit(_) | EIdent(_, _) | ESpecial(_, _) | EField(_, _, _) | EIndex(_, _, _) | EUnary(_, _, _) | EBinary(_, _, _, _) | ETry(_, _) | EAwait(_, _) | EBlock(_, _, _) | EIf(_, _, _, _) | EMatch(_, _, _) | ERace(_, _) | EClosure(_, _, _, _, _) | ERecordInit(_, _, _) | EArray(_, _) | ETuple(_, _) | EMap(_, _) | EReturn(_, _) | EBreak(_, _) | EContinue(_) | EAs(_, _, _) | EFlowBlock(_, _, _, _) | ESpawn(_, _) | ECancelFlow(_, _) | EJoin(_, _): isCall = false;
				}
				if (path != null && isRecordInitLookahead()) {
					var _pe188:Null<ParseError> = null;
					var _rf188:Null<Array<FieldInit>> = null;
					switch (parseRecordInitFields()) {
						case Ok(fields): _rf188 = fields;
						case Err(e): _pe188 = e;
					}
					if (_pe188 != null) return Err(_pe188);
					if (_rf188 != null) expr = ERecordInit(path, _rf188, spanFrom(exprSpan(expr), prev().span));
				} else if (isCall || path != null) {
					// Trailing closure block after call or path (e.g. `Iso.new { ... }`)
					var _stmts188:Null<Array<Stmt>> = null;
					var _pe188a:Null<ParseError> = null;
					switch (parseBlockStmts()) {
						case Ok(stmts): _stmts188 = stmts;
						case Err(e): _pe188a = e;
					}
					if (_pe188a != null) return Err(_pe188a);
					if (_stmts188 != null) {
						var argExpr = EBlock(_stmts188, null, prev().span);
						var trailing:NamedOrPosArg = {name: null, isInout: false, value: argExpr, span: prev().span};
						switch (expr) {
							case ECall(cal, tas, args, sp):
								var copy = args.copy();
								copy.push(trailing);
								expr = ECall(cal, tas, copy, spanFrom(sp, prev().span));
							case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EInterpString(_, _) | EChar(_, _) | EUnit(_) | EIdent(_, _) | ESpecial(_, _) | EField(_, _, _) | EIndex(_, _, _) | EUnary(_, _, _) | EBinary(_, _, _, _) | ETry(_, _) | EAwait(_, _) | EBlock(_, _, _) | EIf(_, _, _, _) | EMatch(_, _, _) | ERace(_, _) | EClosure(_, _, _, _, _) | ERecordInit(_, _, _) | EArray(_, _) | ETuple(_, _) | EMap(_, _) | EReturn(_, _) | EBreak(_, _) | EContinue(_) | EAs(_, _, _) | EFlowBlock(_, _, _, _) | ESpawn(_, _) | ECancelFlow(_, _) | EJoin(_, _):
								expr = ECall(expr, [], [trailing], spanFrom(exprSpan(expr), prev().span));
						}
					}
				} else {
					break;
				}
			} else if (!t.lineBreakBefore && matchIdentWord("limit") && kindEq(peekAt(1).kind, TLParen)) {
				// Optional call modifier: `await action() limit(maxAttempts)`
				advance();
				skipBalancedParens();
			} else {
				break;
			}
		}
		return Ok(expr);
	}

	function appendPath(base:Null<Array<String>>, f:String):Null<Array<String>> {
		if (base == null) return null;
		base.push(f);
		return base;
	}

	function exprAsPath(e:Expr):Null<Array<String>> {
		var _res:Null<Array<String>> = null;
		switch (e) {
			case EIdent(n, _): _res = [n];
			case EField(obj, f, _): _res = appendPath(exprAsPath(obj), f);
			case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EInterpString(_, _) | EChar(_, _) | EUnit(_) | ESpecial(_, _) | EIndex(_, _, _) | ECall(_, _, _, _) | EUnary(_, _, _) | EBinary(_, _, _, _) | ETry(_, _) | EAwait(_, _) | EBlock(_, _, _) | EIf(_, _, _, _) | EMatch(_, _, _) | ERace(_, _) | EClosure(_, _, _, _, _) | ERecordInit(_, _, _) | EArray(_, _) | ETuple(_, _) | EMap(_, _) | EReturn(_, _) | EBreak(_, _) | EContinue(_) | EAs(_, _, _) | EFlowBlock(_, _, _, _) | ESpawn(_, _) | ECancelFlow(_, _) | EJoin(_, _): _res = null;
		}
		return _res;
	}

	function isRecordInitLookahead():Bool {
		// `{ }` or `{ ident : ... }` or `{ ident , ... }` or `{ ..base }` or `{ state.field ... }`
		if (kindEq(peekAt(1).kind, TRBrace)) return true;
		if (kindEq(peekAt(1).kind, TDotDot)) return true;
		if (getNameLike(peekAt(1)) != null) {
			var k2 = peekAt(2).kind;
			if (kindEq(k2, TColon) || kindEq(k2, TComma) || kindEq(k2, TRBrace)) return true;
			if (kindEq(peekAt(1).kind, KState) && kindEq(k2, TDot) && getNameLike(peekAt(3)) != null) {
				var k4 = peekAt(4).kind;
				if (kindEq(k4, TComma) || kindEq(k4, TRBrace)) return true;
			}
		}
		return false;
	}

	function parseRecordInitFields():Result<Array<FieldInit>, ParseError> {
		var fields:Array<FieldInit> = [];
		var _perr72:Null<ParseError> = errOf(expectKind(TLBrace, "'{'"));
		if (_perr72 != null) return Err(_perr72);
		while (!isAtEnd() && !kindEq(peek().kind, TRBrace)) {
			skipSeps();
			if (kindEq(peek().kind, TRBrace)) break;
			if (eatKind(TDotDot)) {
				var sp = prev().span;
				var _pe189:Null<ParseError> = null;
				switch (parseExpr()) {
					case Ok(base): fields.push({name: "..", value: base, span: spanFrom(sp, prev().span)});
					case Err(e): _pe189 = e;
				}
				if (_pe189 != null) return Err(_pe189);
				skipSeps();
				continue;
			}
			var fStart = peek().span;
			var fName = "";
			var _pe190:Null<ParseError> = null;
			switch (expectIdent("field name")) {
				case Ok(id): fName = id.name;
				case Err(e): _pe190 = e;
			}
			if (_pe190 != null) return Err(_pe190);
			var val:Expr = EBool(false, eofSpan);
			if (eatKind(TColon)) {
				var _pe191:Null<ParseError> = null;
				switch (parseExpr()) {
					case Ok(ex): val = ex;
					case Err(e): _pe191 = e;
				}
				if (_pe191 != null) return Err(_pe191);
			} else if (eatKind(TDot)) {
				var baseExpr = EIdent(fName, fStart);
				var _pe192:Null<ParseError> = null;
				switch (expectIdent("field name after '.'")) {
					case Ok(mid):
						val = EField(baseExpr, mid.name, spanFrom(fStart, mid.span));
						fName = mid.name;
					case Err(e): _pe192 = e;
				}
				if (_pe192 != null) return Err(_pe192);
			} else {
				val = EIdent(fName, fStart);
			}
			fields.push({name: fName, value: val, span: spanFrom(fStart, prev().span)});
			skipSeps();
		}
		var _perr73:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
		if (_perr73 != null) return Err(_perr73);
		return Ok(fields);
	}

	function parseCallArgs():Result<Array<NamedOrPosArg>, ParseError> {
		var savedNoStruct = noStructLit;
		noStructLit = false;
		var args:Array<NamedOrPosArg> = [];
		while (!isAtEnd() && !kindEq(peek().kind, TRParen)) {
			var aStart = peek().span;
			var isInout = eatKind(KInout);
			var aName:Null<String> = null;
			if (getNameLike(peek()) != null && kindEq(peekAt(1).kind, TColon)) {
				aName = getNameLike(advance());
				advance(); // :
			}
			// Short arrow lambda: `s -> s.tile`
			if (getNameLike(peek()) != null && kindEq(peekAt(1).kind, TArrow)) {
				var pName = getNameLike(advance());
				advance(); // ->
				var lBody:Expr = EBool(false, eofSpan);
				var _pe193:Null<ParseError> = null;
				switch (parseExpr()) {
					case Ok(ex): lBody = ex;
					case Err(e):
						noStructLit = savedNoStruct;
						_pe193 = e;
				}
				if (_pe193 != null) return Err(_pe193);
				var p:Param = {name: pName, ty: null, isInout: false, isMut: false, isSelf: false, defaultExpr: null, span: aStart};
				var lam = EClosure([p], null, false, FExpr(lBody), spanFrom(aStart, prev().span));
				args.push({name: aName, isInout: isInout, value: lam, span: spanFrom(aStart, prev().span)});
				if (!eatKind(TComma)) break;
				continue;
			}
			// Generic type argument passed to type helper: `fieldNames(PivotRow<Across, By>)`
			if (getNameLike(peek()) != null && kindEq(peekAt(1).kind, TLt) && lookaheadTypeArgList(pos + 1)) {
				var tName = getNameLike(advance());
				var tStart = aStart;
				var gDepth = 0;
				while (!isAtEnd()) {
					if (eatKind(TLt)) {
						gDepth++;
					} else if (eatKind(TGt)) {
						gDepth--;
						if (gDepth == 0) break;
					} else if (eatKind(TShr)) {
						gDepth -= 2;
						if (gDepth <= 0) break;
					} else {
						advance();
					}
				}
				args.push({name: aName, isInout: isInout, value: EIdent(tName, spanFrom(tStart, prev().span)), span: spanFrom(tStart, prev().span)});
				if (!eatKind(TComma)) break;
				continue;
			}
			var val:Expr = EBool(false, eofSpan);
			var _pe194:Null<ParseError> = null;
			switch (parseExpr()) {
				case Ok(ex): val = ex;
				case Err(e):
					noStructLit = savedNoStruct;
					_pe194 = e;
			}
			if (_pe194 != null) return Err(_pe194);
			// Optional filter suffix: `loaded where it.key == "outbox"`
			if (eatKind(KWhere)) {
				var _perr90:Null<ParseError> = errOf(parseExpr());
				if (_perr90 != null) {
					noStructLit = savedNoStruct;
					return Err(_perr90);
				}
			}
			args.push({name: aName, isInout: isInout, value: val, span: spanFrom(aStart, prev().span)});
			if (!eatKind(TComma)) break;
		}
		noStructLit = savedNoStruct;
		var _perr74:Null<ParseError> = errOf(expectKind(TRParen, "')'"));
		if (_perr74 != null) return Err(_perr74);
		return Ok(args);
	}

	function lookaheadTypeArgList(startIdx:Int):Bool {
		var i = startIdx;
		var depth = 0;
		while (i < tokens.length) {
			var k = tokens[i].kind;
			if (kindEq(k, TLt)) {
				depth++;
			} else if (kindEq(k, TGt)) {
				depth--;
				if (depth == 0) {
					if (i + 1 < tokens.length) {
						var nk = tokens[i + 1].kind;
						return kindEq(nk, TRParen) || kindEq(nk, TComma) || kindEq(nk, TDot) || kindEq(nk, TLBrace);
					}
					return false;
				}
			} else if (kindEq(k, TShr)) {
				depth -= 2;
				if (depth <= 0) {
					if (i + 1 < tokens.length) {
						var nk = tokens[i + 1].kind;
						return kindEq(nk, TRParen) || kindEq(nk, TComma) || kindEq(nk, TDot) || kindEq(nk, TLBrace);
					}
					return false;
				}
			} else if (kindEq(k, TUShr)) {
				depth -= 3;
				if (depth <= 0) {
					if (i + 1 < tokens.length) {
						var nk = tokens[i + 1].kind;
						return kindEq(nk, TRParen) || kindEq(nk, TComma) || kindEq(nk, TDot) || kindEq(nk, TLBrace);
					}
					return false;
				}
			} else if (kindEq(k, TSemicolon) || kindEq(k, TRBrace) || kindEq(k, TLBrace)) {
				return false;
			}
			i++;
		}
		return false;
	}

	function parsePrimary():Result<Expr, ParseError> {
		var t = peek();
		var start = t.span;
		var pt = kindTag(t.kind);

		var _lit:Null<Expr> = null;
		var _interpPart:Null<String> = null;
		var _tk = t.kind;
		if (pt <= 5 || pt == 11) {
			switch (_tk) {
				case TInt(r, suf):
					advance();
					_lit = EInt(r, suf, start);
				case TFloat(r, suf):
					advance();
					_lit = EFloat(r, suf, start);
				case TString(v):
					advance();
					_lit = EString(v, false, start);
				case TRawString(v):
					advance();
					_lit = EString(v, true, start);
				case TChar(v):
					advance();
					_lit = EChar(v, start);
				case TStringStart(part):
					_interpPart = part;
				case TSpecial(nm):
					advance();
					_lit = ESpecial(nm, start);
				case TStringMid(_) | TStringEnd(_) | TInterpStart | TInterpEnd | TIdent(_) | KModule | KImport | KPub | KPrivate | KFn | KRecord | KEnum | KInterface | KImpl | KFor | KType | KConst | KIsland | KGraph | KExtern | KClass | KHost | KFrom | KBudget | KDomain | KSlot | KAdapter | KPlugin | KLoad | KProject | KContract | KInto | KPolicy | KDelay | KDiscard | KWhere | KState | KIn | KOut | KPure | KReads | KWrites | KFlow | KAsync | KAwait | KCheckpoint | KDefer | KInout | KMut | KDyn | KLet | KVar | KElse | KIf | KMatch | KWhile | KLoop | KBreak | KContinue | KReturn | KRace | KIs | KAs | KTrue | KFalse | KSelf | KSelfType | KPanic | TLParen | TRParen | TLBrace | TRBrace | TLBracket | TRBracket | TComma | TSemicolon | TColon | TColonColon | TTurbofish | TDot | TDotDot | TDotDotEq | TQuestion | TQuestionQuestion | TAt | TAtColon | TArrow | TFatArrow | TLeftArrow | TBidiArrow | TPipeOp | TPlus | TMinus | TStar | TSlash | TPercent | TPlusEq | TMinusEq | TStarEq | TSlashEq | TPercentEq | TEq | TEqEq | TNotEq | TLt | TLtEq | TGt | TGtEq | TSpaceship | TAndAnd | TOrOr | TBang | TAmp | TPipe | TCaret | TTilde | TShl | TShr | TUShr | TEof:
					_lit = null;
			}
			if (_interpPart != null) return parseInterpString(_interpPart, start);
			if (_lit != null) return Ok(_lit);
		}
		if (kindEq(_tk, KTrue)) { advance(); return Ok(EBool(true, start)); }
		if (kindEq(_tk, KFalse)) { advance(); return Ok(EBool(false, start)); }
		if (kindEq(_tk, KSelf)) { advance(); return Ok(EIdent("self", start)); }
		if (kindEq(_tk, KSelfType)) { advance(); return Ok(EIdent("Self", start)); }
		if (kindEq(_tk, KIf)) return parseIfExpr();
		if (kindEq(_tk, KMatch)) return parseMatchExpr();
		if (kindEq(_tk, KRace)) return parseRaceExpr();
		if (kindEq(_tk, KFlow)) {
			if (kindEq(peekAt(1).kind, KFn)) {
				advance();
				return parseClosureExpr(true, start);
			} else if (kindEq(peekAt(1).kind, TLParen)) {
				advance(); // flow
				advance(); // (
				var modeName:Null<String> = null;
				if (matchIdentWord("mode")) {
					advance();
					var _perrFM:Null<ParseError> = errOf(expectKind(TColon, "':'"));
					if (_perrFM != null) return Err(_perrFM);
					var _pe195:Null<ParseError> = null;
					switch (expectIdent("flow mode")) {
						case Ok(mid): modeName = mid.name;
						case Err(e): _pe195 = e;
					}
					if (_pe195 != null) return Err(_pe195);
				} else {
					var _pe196:Null<ParseError> = null;
					switch (expectIdent("flow modifier")) {
						case Ok(mid): modeName = mid.name;
						case Err(e): _pe196 = e;
					}
					if (_pe196 != null) return Err(_pe196);
				}
				var _perrFP:Null<ParseError> = errOf(expectKind(TRParen, "')'"));
				if (_perrFP != null) return Err(_perrFP);
				var fName = "";
				var _pe197:Null<ParseError> = null;
				switch (expectIdent("flow name")) {
					case Ok(fid): fName = fid.name;
					case Err(e): _pe197 = e;
				}
				if (_pe197 != null) return Err(_pe197);
				var fBody:Array<Stmt> = [];
				var _pe198:Null<ParseError> = null;
				switch (parseBlockStmts()) {
					case Ok(bs): fBody = bs;
					case Err(e): _pe198 = e;
				}
				if (_pe198 != null) return Err(_pe198);
				return Ok(EFlowBlock(fName, modeName, fBody, spanFrom(start, prev().span)));
			} else if (getNameLike(peekAt(1)) != null && kindEq(peekAt(2).kind, TLBrace)) {
				advance(); // flow
				var fName = "";
				var _pe199:Null<ParseError> = null;
				switch (expectIdent("flow name")) {
					case Ok(fid): fName = fid.name;
					case Err(e): _pe199 = e;
				}
				if (_pe199 != null) return Err(_pe199);
				var fBody:Array<Stmt> = [];
				var _pe200:Null<ParseError> = null;
				switch (parseBlockStmts()) {
					case Ok(bs): fBody = bs;
					case Err(e): _pe200 = e;
				}
				if (_pe200 != null) return Err(_pe200);
				return Ok(EFlowBlock(fName, null, fBody, spanFrom(start, prev().span)));
			}
		}
		if (kindEq(_tk, KFn)) return parseClosureExpr(false, start);
		if (kindEq(_tk, KReturn)) {
			advance();
			var rv:Null<Expr> = null;
			if (!isAtEnd() && !peek().lineBreakBefore && !kindEq(peek().kind, TRBrace) && !kindEq(peek().kind, TComma)) {
				var _pe201:Null<ParseError> = null;
				switch (parseExpr()) {
					case Ok(ex): rv = ex;
					case Err(e): _pe201 = e;
				}
				if (_pe201 != null) return Err(_pe201);
			}
			return Ok(EReturn(rv, spanFrom(start, prev().span)));
		}
		if (kindEq(_tk, KBreak)) {
			advance();
			var bv:Null<Expr> = null;
			if (!isAtEnd() && !peek().lineBreakBefore && !kindEq(peek().kind, TRBrace) && !kindEq(peek().kind, TComma)) {
				var _pe202:Null<ParseError> = null;
				switch (parseExpr()) {
					case Ok(ex): bv = ex;
					case Err(e): _pe202 = e;
				}
				if (_pe202 != null) return Err(_pe202);
			}
			return Ok(EBreak(bv, spanFrom(start, prev().span)));
		}
		if (kindEq(_tk, KContinue)) { advance(); return Ok(EContinue(start)); }
		if (kindEq(_tk, TLParen)) return parseParenOrTuple();
		if (kindEq(_tk, TLBracket)) return parseArrayLiteral();
		if (kindEq(_tk, TLBrace)) return parseBlockOrRecordOrMap();
		if (kindEq(_tk, TDot)) {
			advance();
			var vTok = peek();
			var vName = getNameLike(vTok);
			if (vName != null) {
				advance();
				return Ok(EIdent("." + vName, spanFrom(start, vTok.span)));
			}
			return fail("Expected identifier after '.'", vTok.span);
		}

		// `cancel flow <name>`
		if (matchIdentWord("cancel") && kindEq(peekAt(1).kind, KFlow)) {
			advance(); // cancel
			advance(); // flow
			var cName = "";
			var _pe203:Null<ParseError> = null;
			switch (expectIdent("flow name after 'cancel flow'")) {
				case Ok(cid): cName = cid.name;
				case Err(e): _pe203 = e;
			}
			if (_pe203 != null) return Err(_pe203);
			return Ok(ECancelFlow(cName, spanFrom(start, prev().span)));
		}

		// `all { expr, expr, ... }` or `all { label => expr, ... }`
		if (matchIdentWord("all") && kindEq(peekAt(1).kind, TLBrace)) {
			advance(); // all
			advance(); // {
			var items:Array<Expr> = [];
			while (!isAtEnd() && !kindEq(peek().kind, TRBrace)) {
				skipSeps();
				if (kindEq(peek().kind, TRBrace)) break;
				// Optional `label => expr` inside `all { ... }`
				if (getNameLike(peek()) != null && kindEq(peekAt(1).kind, TFatArrow)) {
					advance(); // label
					advance(); // =>
				}
				var _pe204:Null<ParseError> = null;
				switch (parseExpr()) {
					case Ok(ex): items.push(ex);
					case Err(e): _pe204 = e;
				}
				if (_pe204 != null) return Err(_pe204);
				skipSeps();
			}
			var _perr75:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
			if (_perr75 != null) return Err(_perr75);
			var callArgs:Array<NamedOrPosArg> = [];
			var ai = 0;
			while (ai < items.length) {
				var it = items[ai];
				callArgs.push({name: null, isInout: false, value: it, span: exprSpan(it)});
				ai++;
			}
			return Ok(ECall(EIdent("all", start), [], callArgs, spanFrom(start, prev().span)));
		}

		// Byte-string literal: `b"TQT1"`
		var nextIsString = kindTag(peekAt(1).kind) == 2;
		if (matchIdentWord("b") && nextIsString) {
			advance(); // b
			var sTok = advance();
			var sVal = "";
			var _sk = sTok.kind;
			switch (_sk) {
				case TString(v): sVal = v;
				case TInt(_, _) | TFloat(_, _) | TRawString(_) | TChar(_) | TStringStart(_) | TStringMid(_) | TStringEnd(_) | TInterpStart | TInterpEnd | TIdent(_) | TSpecial(_) | KModule | KImport | KPub | KPrivate | KFn | KRecord | KEnum | KInterface | KImpl | KFor | KType | KConst | KIsland | KGraph | KExtern | KClass | KHost | KFrom | KBudget | KDomain | KSlot | KAdapter | KPlugin | KLoad | KProject | KContract | KInto | KPolicy | KDelay | KDiscard | KWhere | KState | KIn | KOut | KPure | KReads | KWrites | KFlow | KAsync | KAwait | KCheckpoint | KDefer | KInout | KMut | KDyn | KLet | KVar | KElse | KIf | KMatch | KWhile | KLoop | KBreak | KContinue | KReturn | KRace | KIs | KAs | KTrue | KFalse | KSelf | KSelfType | KPanic | TLParen | TRParen | TLBrace | TRBrace | TLBracket | TRBracket | TComma | TSemicolon | TColon | TColonColon | TTurbofish | TDot | TDotDot | TDotDotEq | TQuestion | TQuestionQuestion | TAt | TAtColon | TArrow | TFatArrow | TLeftArrow | TBidiArrow | TPipeOp | TPlus | TMinus | TStar | TSlash | TPercent | TPlusEq | TMinusEq | TStarEq | TSlashEq | TPercentEq | TEq | TEqEq | TNotEq | TLt | TLtEq | TGt | TGtEq | TSpaceship | TAndAnd | TOrOr | TBang | TAmp | TPipe | TCaret | TTilde | TShl | TShr | TUShr | TEof: sVal = "";
			}
			return Ok(EString(sVal, true, spanFrom(start, sTok.span)));
		}

		// Identifier with generic type args: `MutArray<Task<Result<Unit, String>>>.new(...)`
		if (getNameLike(t) != null && kindEq(peekAt(1).kind, TLt) && lookaheadTypeArgList(pos + 1)) {
			var tName = getNameLike(advance());
			var gDepth = 0;
			while (!isAtEnd()) {
				if (eatKind(TLt)) {
					gDepth++;
				} else if (eatKind(TGt)) {
					gDepth--;
					if (gDepth == 0) break;
				} else if (eatKind(TShr)) {
					gDepth -= 2;
					if (gDepth <= 0) break;
				} else if (eatKind(TUShr)) {
					gDepth -= 3;
					if (gDepth <= 0) break;
				} else {
					advance();
				}
			}
			return Ok(EIdent(tName, spanFrom(start, prev().span)));
		}

		// Identifier or contextual keyword used as expression
		var identName = getNameLike(t);
		if (identName != null) {
			advance();
			return Ok(EIdent(identName, start));
		}

		return fail("Unexpected token in expression: '" + t.lexeme + "'", start);
	}

	function parseInterpString(firstPart:String, start:Span):Result<Expr, ParseError> {
		advance(); // TStringStart
		var parts:Array<StringPart> = [];
		if (firstPart.length > 0) parts.push(SPLit(firstPart));
		while (!isAtEnd()) {
			if (eatKind(TInterpStart)) {
				var _pe205:Null<ParseError> = null;
				switch (parseExpr()) {
					case Ok(ex): parts.push(SPExpr(ex));
					case Err(e): _pe205 = e;
				}
				if (_pe205 != null) return Err(_pe205);
				var _perr76:Null<ParseError> = errOf(expectKind(TInterpEnd, "')' closing string interpolation"));
				if (_perr76 != null) return Err(_perr76);
			}
			var pt = kindTag(peek().kind);
			if (pt == 6) {
				var mid = "";
				var _midk = peek().kind;
				switch (_midk) {
					case TStringMid(m): mid = m;
					case TInt(_, _) | TFloat(_, _) | TString(_) | TRawString(_) | TChar(_) | TStringStart(_) | TStringEnd(_) | TInterpStart | TInterpEnd | TIdent(_) | TSpecial(_) | KModule | KImport | KPub | KPrivate | KFn | KRecord | KEnum | KInterface | KImpl | KFor | KType | KConst | KIsland | KGraph | KExtern | KClass | KHost | KFrom | KBudget | KDomain | KSlot | KAdapter | KPlugin | KLoad | KProject | KContract | KInto | KPolicy | KDelay | KDiscard | KWhere | KState | KIn | KOut | KPure | KReads | KWrites | KFlow | KAsync | KAwait | KCheckpoint | KDefer | KInout | KMut | KDyn | KLet | KVar | KElse | KIf | KMatch | KWhile | KLoop | KBreak | KContinue | KReturn | KRace | KIs | KAs | KTrue | KFalse | KSelf | KSelfType | KPanic | TLParen | TRParen | TLBrace | TRBrace | TLBracket | TRBracket | TComma | TSemicolon | TColon | TColonColon | TTurbofish | TDot | TDotDot | TDotDotEq | TQuestion | TQuestionQuestion | TAt | TAtColon | TArrow | TFatArrow | TLeftArrow | TBidiArrow | TPipeOp | TPlus | TMinus | TStar | TSlash | TPercent | TPlusEq | TMinusEq | TStarEq | TSlashEq | TPercentEq | TEq | TEqEq | TNotEq | TLt | TLtEq | TGt | TGtEq | TSpaceship | TAndAnd | TOrOr | TBang | TAmp | TPipe | TCaret | TTilde | TShl | TShr | TUShr | TEof: mid = "";
				}
				advance();
				if (mid.length > 0) parts.push(SPLit(mid));
			} else if (pt == 7) {
				var endText = "";
				var _endk = peek().kind;
				switch (_endk) {
					case TStringEnd(e): endText = e;
					case TInt(_, _) | TFloat(_, _) | TString(_) | TRawString(_) | TChar(_) | TStringStart(_) | TStringMid(_) | TInterpStart | TInterpEnd | TIdent(_) | TSpecial(_) | KModule | KImport | KPub | KPrivate | KFn | KRecord | KEnum | KInterface | KImpl | KFor | KType | KConst | KIsland | KGraph | KExtern | KClass | KHost | KFrom | KBudget | KDomain | KSlot | KAdapter | KPlugin | KLoad | KProject | KContract | KInto | KPolicy | KDelay | KDiscard | KWhere | KState | KIn | KOut | KPure | KReads | KWrites | KFlow | KAsync | KAwait | KCheckpoint | KDefer | KInout | KMut | KDyn | KLet | KVar | KElse | KIf | KMatch | KWhile | KLoop | KBreak | KContinue | KReturn | KRace | KIs | KAs | KTrue | KFalse | KSelf | KSelfType | KPanic | TLParen | TRParen | TLBrace | TRBrace | TLBracket | TRBracket | TComma | TSemicolon | TColon | TColonColon | TTurbofish | TDot | TDotDot | TDotDotEq | TQuestion | TQuestionQuestion | TAt | TAtColon | TArrow | TFatArrow | TLeftArrow | TBidiArrow | TPipeOp | TPlus | TMinus | TStar | TSlash | TPercent | TPlusEq | TMinusEq | TStarEq | TSlashEq | TPercentEq | TEq | TEqEq | TNotEq | TLt | TLtEq | TGt | TGtEq | TSpaceship | TAndAnd | TOrOr | TBang | TAmp | TPipe | TCaret | TTilde | TShl | TShr | TUShr | TEof: endText = "";
				}
				advance();
				if (endText.length > 0) parts.push(SPLit(endText));
				return Ok(EInterpString(parts, spanFrom(start, prev().span)));
			} else {
				return fail("Expected string continuation or end inside interpolated string", peek().span);
			}
		}
		return fail("Unterminated interpolated string", start);
	}

	function parseIfExpr():Result<Expr, ParseError> {
		var start = advance().span; // if
		var saved = noStructLit;
		noStructLit = true;
		var condRes = parseExpr();
		noStructLit = saved;
		var cond:Expr = EBool(false, eofSpan);
		var _pe206:Null<ParseError> = null;
		switch (condRes) {
			case Ok(ex): cond = ex;
			case Err(e): _pe206 = e;
		}
		if (_pe206 != null) return Err(_pe206);
		var thenBranch:Array<Stmt> = [];
		if (kindEq(peek().kind, TLBrace)) {
			var _pe207:Null<ParseError> = null;
			switch (parseBlockStmts()) {
				case Ok(bs): thenBranch = bs;
				case Err(e): _pe207 = e;
			}
			if (_pe207 != null) return Err(_pe207);
		} else {
			var _pe208:Null<ParseError> = null;
			switch (parseExpr()) {
				case Ok(te): thenBranch = [SExpr(te, exprSpan(te))];
				case Err(e): _pe208 = e;
			}
			if (_pe208 != null) return Err(_pe208);
		}
		var elseBranch:Null<Expr> = null;
		if (eatKind(KElse)) {
			if (kindEq(peek().kind, KIf)) {
				var _pe209:Null<ParseError> = null;
				switch (parseIfExpr()) {
					case Ok(eif): elseBranch = eif;
					case Err(e): _pe209 = e;
				}
				if (_pe209 != null) return Err(_pe209);
			} else if (kindEq(peek().kind, TLBrace)) {
				var eStart = peek().span;
				var _pe210:Null<ParseError> = null;
				switch (parseBlockStmts()) {
					case Ok(ebs): elseBranch = EBlock(ebs, null, spanFrom(eStart, prev().span));
					case Err(e): _pe210 = e;
				}
				if (_pe210 != null) return Err(_pe210);
			} else {
				var _pe211:Null<ParseError> = null;
				switch (parseExpr()) {
					case Ok(ee): elseBranch = ee;
					case Err(e): _pe211 = e;
				}
				if (_pe211 != null) return Err(_pe211);
			}
		}
		return Ok(EIf(cond, thenBranch, elseBranch, spanFrom(start, prev().span)));
	}

	function parseMatchExpr():Result<Expr, ParseError> {
		var start = advance().span; // match
		var saved = noStructLit;
		noStructLit = true;
		var scRes = parseExpr();
		noStructLit = saved;
		var scrutinee:Expr = EBool(false, eofSpan);
		var _pe212:Null<ParseError> = null;
		switch (scRes) {
			case Ok(ex): scrutinee = ex;
			case Err(e): _pe212 = e;
		}
		if (_pe212 != null) return Err(_pe212);
		var arms:Array<MatchArm> = [];
		var _perr77:Null<ParseError> = errOf(expectKind(TLBrace, "'{'"));
		if (_perr77 != null) return Err(_perr77);
		while (!isAtEnd() && !kindEq(peek().kind, TRBrace)) {
			skipSeps();
			if (kindEq(peek().kind, TRBrace)) break;
			var aStart = peek().span;
			var pat:Pattern = PWildcard(eofSpan);
			var _pe213:Null<ParseError> = null;
			switch (parsePattern()) {
				case Ok(p): pat = p;
				case Err(e): _pe213 = e;
			}
			if (_pe213 != null) return Err(_pe213);
			var guard:Null<Expr> = null;
			if (eatKind(KIf)) {
				var _pe214:Null<ParseError> = null;
				switch (parseExpr()) {
					case Ok(g): guard = g;
					case Err(e): _pe214 = e;
				}
				if (_pe214 != null) return Err(_pe214);
			}
			var _perr78:Null<ParseError> = errOf(expectKind(TFatArrow, "'=>'"));
			if (_perr78 != null) return Err(_perr78);
			var body:Expr = EBool(false, eofSpan);
			var _pe215:Null<ParseError> = null;
			switch (parseExpr()) {
				case Ok(b): body = b;
				case Err(e): _pe215 = e;
			}
			if (_pe215 != null) return Err(_pe215);
			// Allow assignment (`pat => target = val`) or emit (`pat => port <- val`) as match arm body
			if (eatKind(TLeftArrow)) {
				var _pe216:Null<ParseError> = null;
				switch (parseExpr()) {
					case Ok(val):
						var sp = spanFrom(exprSpan(body), prev().span);
						body = EBlock([SEmit(body, val, sp)], null, sp);
					case Err(e): _pe216 = e;
				}
				if (_pe216 != null) return Err(_pe216);
			} else {
				var aOp = matchAssignOp(peek().kind);
				if (aOp != null) {
					advance();
					var _pe217:Null<ParseError> = null;
					switch (parseExpr()) {
						case Ok(val):
							var sp = spanFrom(exprSpan(body), prev().span);
							body = EBlock([SAssign(body, aOp, val, sp)], null, sp);
						case Err(e): _pe217 = e;
					}
					if (_pe217 != null) return Err(_pe217);
				}
			}
			arms.push({pattern: pat, guard: guard, body: body, span: spanFrom(aStart, prev().span)});
			skipSeps();
		}
		var _perr79:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
		if (_perr79 != null) return Err(_perr79);
		return Ok(EMatch(scrutinee, arms, spanFrom(start, prev().span)));
	}

	function parseRaceExpr():Result<Expr, ParseError> {
		var start = advance().span; // race
		var arms:Array<MatchArm> = [];
		var _perr80:Null<ParseError> = errOf(expectKind(TLBrace, "'{'"));
		if (_perr80 != null) return Err(_perr80);
		while (!isAtEnd() && !kindEq(peek().kind, TRBrace)) {
			skipSeps();
			if (kindEq(peek().kind, TRBrace)) break;
			var aStart = peek().span;
			var pat:Pattern = PWildcard(aStart);
			// Support `binder = await expr => body` OR `expr => body` OR `pat => body`
			if (getNameLike(peek()) != null && kindEq(peekAt(1).kind, TEq)) {
				var _pe218:Null<ParseError> = null;
				switch (parsePattern()) {
					case Ok(p): pat = p;
					case Err(e): _pe218 = e;
				}
				if (_pe218 != null) return Err(_pe218);
				advance(); // =
				var _perr81:Null<ParseError> = errOf(parseExpr());
				if (_perr81 != null) return Err(_perr81);
			} else if (kindEq(peek().kind, KAwait) || (getNameLike(peek()) != null && kindEq(peekAt(1).kind, TLParen))) {
				var _perr82:Null<ParseError> = errOf(parseExpr());
				if (_perr82 != null) return Err(_perr82);
			} else {
				var _pe219:Null<ParseError> = null;
				switch (parsePattern()) {
					case Ok(p): pat = p;
					case Err(e): _pe219 = e;
				}
				if (_pe219 != null) return Err(_pe219);
			}
			// Optional filter clause: `f = await trouble where f.requestId == req.id => { ... }`
			if (eatKind(KWhere)) {
				var _perr83:Null<ParseError> = errOf(parseExpr());
				if (_perr83 != null) return Err(_perr83);
			}
			var _perr84:Null<ParseError> = errOf(expectKind(TFatArrow, "'=>'"));
			if (_perr84 != null) return Err(_perr84);
			var body:Expr = EBool(false, eofSpan);
			var _pe220:Null<ParseError> = null;
			switch (parseExpr()) {
				case Ok(b): body = b;
				case Err(e): _pe220 = e;
			}
			if (_pe220 != null) return Err(_pe220);
			arms.push({pattern: pat, guard: null, body: body, span: spanFrom(aStart, prev().span)});
			skipSeps();
		}
		var _perr85:Null<ParseError> = errOf(expectKind(TRBrace, "'}'"));
		if (_perr85 != null) return Err(_perr85);
		return Ok(ERace(arms, spanFrom(start, prev().span)));
	}

	function parseClosureExpr(isFlow:Bool, start:Span):Result<Expr, ParseError> {
		advance(); // fn
		var params:Array<Param> = [];
		var _pe221:Null<ParseError> = null;
		switch (parseParams()) {
			case Ok(ps): params = ps;
			case Err(e): _pe221 = e;
		}
		if (_pe221 != null) return Err(_pe221);
		var retType:Null<TypeExpr> = null;
		if (eatKind(TArrow)) {
			var _pe222:Null<ParseError> = null;
			switch (parseTypeExpr()) {
				case Ok(rt): retType = rt;
				case Err(e): _pe222 = e;
			}
			if (_pe222 != null) return Err(_pe222);
		}
		var body:FnBody = FBlock([]);
		if (eatKind(TFatArrow)) {
			var _pe223:Null<ParseError> = null;
			switch (parseExpr()) {
				case Ok(ex): body = FExpr(ex);
				case Err(e): _pe223 = e;
			}
			if (_pe223 != null) return Err(_pe223);
		} else if (kindEq(peek().kind, TLBrace)) {
			var _pe224:Null<ParseError> = null;
			switch (parseBlockStmts()) {
				case Ok(bs): body = FBlock(bs);
				case Err(e): _pe224 = e;
			}
			if (_pe224 != null) return Err(_pe224);
		} else {
			return fail("Expected '=>' or '{' in closure body", peek().span);
		}
		return Ok(EClosure(params, retType, isFlow, body, spanFrom(start, prev().span)));
	}

	function parseParenOrTuple():Result<Expr, ParseError> {
		var start = advance().span; // (
		if (eatKind(TRParen)) {
			return Ok(EUnit(spanFrom(start, prev().span)));
		}
		var firstRes = parseExpr();
		var first:Expr = EBool(false, eofSpan);
		var _pe225:Null<ParseError> = null;
		switch (firstRes) {
			case Ok(ex): first = ex;
			case Err(e): _pe225 = e;
		}
		if (_pe225 != null) return Err(_pe225);
		if (eatKind(TComma)) {
			var items:Array<Expr> = [first];
			while (!isAtEnd() && !kindEq(peek().kind, TRParen)) {
				var _pe226:Null<ParseError> = null;
				switch (parseExpr()) {
					case Ok(ex): items.push(ex);
					case Err(e): _pe226 = e;
				}
				if (_pe226 != null) return Err(_pe226);
				if (!eatKind(TComma)) break;
			}
			var _perr86:Null<ParseError> = errOf(expectKind(TRParen, "')'"));
			if (_perr86 != null) return Err(_perr86);
			return Ok(ETuple(items, spanFrom(start, prev().span)));
		}
		var _perr87:Null<ParseError> = errOf(expectKind(TRParen, "')'"));
		if (_perr87 != null) return Err(_perr87);
		return Ok(first);
	}

	function parseArrayLiteral():Result<Expr, ParseError> {
		var start = advance().span; // [
		var items:Array<Expr> = [];
		while (!isAtEnd() && !kindEq(peek().kind, TRBracket)) {
			var _pe227:Null<ParseError> = null;
			switch (parseExpr()) {
				case Ok(ex): items.push(ex);
				case Err(e): _pe227 = e;
			}
			if (_pe227 != null) return Err(_pe227);
			if (!eatKind(TComma)) break;
		}
		var _perr88:Null<ParseError> = errOf(expectKind(TRBracket, "']'"));
		if (_perr88 != null) return Err(_perr88);
		return Ok(EArray(items, spanFrom(start, prev().span)));
	}

	function parseBlockOrRecordOrMap():Result<Expr, ParseError> {
		var start = peek().span;
		// Anonymous record literal `{ a: 1, b: 2 }`
		if (isRecordInitLookahead()) {
			var _rf17:Null<Array<FieldInit>> = null;
			var _re17:Null<ParseError> = null;
			switch (parseRecordInitFields()) {
				case Ok(fields): _rf17 = fields;
				case Err(e): _re17 = e;
			}
			if (_re17 != null) return Err(_re17);
			if (_rf17 != null) return Ok(ERecordInit(null, _rf17, spanFrom(start, prev().span)));
		}
		// Otherwise block `{ stmt; stmt; ... }`
		var _bs18:Null<Array<Stmt>> = null;
		var _re18:Null<ParseError> = null;
		switch (parseBlockStmts()) {
			case Ok(stmts): _bs18 = stmts;
			case Err(e): _re18 = e;
		}
		if (_re18 != null) return Err(_re18);
		var _rk18:Expr = _bs18 != null ? EBlock(_bs18, null, spanFrom(start, prev().span)) : EBool(false, eofSpan);
		return Ok(_rk18);
	}
}
