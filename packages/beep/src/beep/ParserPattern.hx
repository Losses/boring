package beep;

import std.Result;
import beep.Ast;
import beep.Lexer.Token;
import beep.Lexer.TokenKind;
import beep.Parser;
import beep.ParserTypes;
import beep.ParserExpr;

/**
 * Pattern parsing helpers for match arms, let bindings, and destructuring in Beep.
 */
class ParserPattern {
	public static function parsePattern(pr:Parser):Result<Pattern, ParseError> {
		var de = pr.enterDepth(pr.peek().span);
		if (de != null) return Err(de);
		var res = parsePatternInner(pr);
		pr.leaveDepth();
		return res;
	}

	public static function parsePatternInner(pr:Parser):Result<Pattern, ParseError> {
		var leftRes = parsePatternAtom(pr);
		var left:Pattern = PWildcard(pr.eofSpan);
		var _pe150:Null<ParseError> = null;
		switch (leftRes) {
			case Ok(p): left = p;
			case Err(e): _pe150 = e;
		}
		if (_pe150 != null) return Err(_pe150);
		while (pr.eatKind(TPipe)) {
			var _pe151:Null<ParseError> = null;
			var _rt151:Null<Pattern> = null;
			switch (parsePatternAtom(pr)) {
				case Ok(right): _rt151 = right;
				case Err(e): _pe151 = e;
			}
			if (_pe151 != null) return Err(_pe151);
			if (_rt151 != null) left = POr(left, _rt151, pr.spanFrom(patSpan(left), pr.prev().span));
		}
		return Ok(left);
	}

	public static function patSpan(p:Pattern):Span {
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

	public static function parsePatternAtom(pr:Parser):Result<Pattern, ParseError> {
		var t = pr.peek();
		var start = t.span;

		var _tk = t.kind;
		if (Parser.isIdentTok(_tk) && t.lexeme == "_") {
			pr.advance();
			return Ok(PWildcard(start));
		}
		if (Parser.isSpecialTok(_tk)) {
			pr.advance();
			var sName = pr.getNameLike(t);
			return Ok(PVariant([sName != null ? sName : t.lexeme], [], [], start));
		}
		var isPatLit = switch (t.kind) {
			case TInt(_, _) | TFloat(_, _) | TString(_) | TRawString(_) | TChar(_) | KTrue | KFalse | TMinus: true;
			case TStringStart(_) | TStringMid(_) | TStringEnd(_) | TInterpStart | TInterpEnd | TIdent(_) | TSpecial(_) | KModule | KImport | KPub | KPrivate | KFn | KRecord | KEnum | KInterface | KImpl | KFor | KType | KConst | KIsland | KGraph | KExtern | KClass | KHost | KFrom | KBudget | KDomain | KSlot | KAdapter | KPlugin | KLoad | KProject | KContract | KInto | KPolicy | KDelay | KDiscard | KWhere | KState | KIn | KOut | KPure | KReads | KWrites | KFlow | KAsync | KAwait | KCheckpoint | KDefer | KInout | KMut | KDyn | KLet | KVar | KElse | KIf | KMatch | KWhile | KLoop | KBreak | KContinue | KReturn | KRace | KIs | KAs | KSelf | KSelfType | KPanic | TLParen | TRParen | TLBrace | TRBrace | TLBracket | TRBracket | TComma | TSemicolon | TColon | TColonColon | TTurbofish | TDot | TDotDot | TDotDotEq | TQuestion | TQuestionQuestion | TAt | TAtColon | TArrow | TFatArrow | TLeftArrow | TBidiArrow | TPipeOp | TPlus | TStar | TSlash | TPercent | TPlusEq | TMinusEq | TStarEq | TSlashEq | TPercentEq | TEq | TEqEq | TNotEq | TLt | TLtEq | TGt | TGtEq | TSpaceship | TAndAnd | TOrOr | TBang | TAmp | TPipe | TCaret | TTilde | TShl | TShr | TUShr | TEof: false;
		};
		if (isPatLit) {
			var litRes = ParserExpr.parsePrimary(pr);
			var _rk7:Null<Pattern> = null;
			var _re7:Null<ParseError> = null;
			switch (litRes) {
				case Ok(ex): _rk7 = PLit(ex, pr.spanFrom(start, pr.prev().span));
				case Err(e): _re7 = e;
			}
			if (_re7 != null) return Err(_re7);
			if (_rk7 != null) return Ok(_rk7);
		}
		if (pr.eatKind(TLParen)) {
			var items:Array<Pattern> = [];
			while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRParen)) {
				var _pe152:Null<ParseError> = null;
				switch (parsePattern(pr)) {
					case Ok(p): items.push(p);
					case Err(e): _pe152 = e;
				}
				if (_pe152 != null) return Err(_pe152);
				if (!pr.eatKind(TComma)) break;
			}
			var _perr61:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
			if (_perr61 != null) return Err(_perr61);
			if (items.length == 1) return Ok(items[0]);
			return Ok(PTuple(items, pr.spanFrom(start, pr.prev().span)));
		}
		if (pr.eatKind(TLBrace)) {
			var fields:Array<PatternField> = [];
			var hasRest = false;
			while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
				if (pr.eatKind(TDotDot)) {
					hasRest = true;
					pr.skipSeps();
					break;
				}
				var fStart = pr.peek().span;
				var fName = "";
				var _pe153:Null<ParseError> = null;
				switch (pr.expectIdent("pattern field")) {
					case Ok(id): fName = id.name;
					case Err(e): _pe153 = e;
				}
				if (_pe153 != null) return Err(_pe153);
				var sub:Null<Pattern> = null;
				if (pr.eatKind(TColon)) {
					var _pe154:Null<ParseError> = null;
					switch (parsePattern(pr)) {
						case Ok(p): sub = p;
						case Err(e): _pe154 = e;
					}
					if (_pe154 != null) return Err(_pe154);
				}
				fields.push({name: fName, pat: sub, span: pr.spanFrom(fStart, pr.prev().span)});
				pr.skipSeps();
			}
			var _perr62:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
			if (_perr62 != null) return Err(_perr62);
			return Ok(PRecord(null, fields, hasRest, pr.spanFrom(start, pr.prev().span)));
		}
		// Identifier / Variant path `Ok(x)` / `Foo.Bar { a, b }`
		var name = pr.getNameLike(t);
		if (name == null) {
			return pr.fail("Expected pattern, found '" + t.lexeme + "'", t.span);
		}
		pr.advance();
		var path:Array<String> = [name];
		while (pr.eatKind(TDot)) {
			var _pe155:Null<ParseError> = null;
			switch (pr.expectIdent("pattern path segment")) {
				case Ok(id): path.push(id.name);
				case Err(e): _pe155 = e;
			}
			if (_pe155 != null) return Err(_pe155);
		}
		// Optional generic type parameters on type match arm: `Option<U> => ...`
		var genericTypeArgs:Array<Pattern> = [];
		if (Parser.kindEq(pr.peek().kind, TLt)) {
			var _peGta:Null<ParseError> = null;
			switch (ParserTypes.parseTypeArgList(pr)) {
				case Ok(tas):
					for (ta in tas) {
						switch (ta) {
							case TyNamed(p, _, sp):
								if (p.length > 0) genericTypeArgs.push(PIdent(p[p.length - 1], sp));
							default:
						}
					}
				case Err(e): _peGta = e;
			}
			if (_peGta != null) return Err(_peGta);
		}
		if (pr.eatKind(TLParen)) {
			var args:Array<Pattern> = [];
			var named:Array<PatternField> = [];
			while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRParen)) {
				if (pr.getNameLike(pr.peek()) != null && Parser.kindEq(pr.peekAt(1).kind, TColon)) {
					var fStart = pr.peek().span;
					var fNameOpt = pr.getNameLike(pr.advance());
					if (fNameOpt == null) return pr.fail("Expected field name", fStart);
					var fName:String = fNameOpt;
					pr.advance(); // :
					var _pe156:Null<ParseError> = null;
					switch (parsePattern(pr)) {
						case Ok(p): named.push({name: fName, pat: p, span: pr.spanFrom(fStart, pr.prev().span)});
						case Err(e): _pe156 = e;
					}
					if (_pe156 != null) return Err(_pe156);
				} else {
					var _pe157:Null<ParseError> = null;
					switch (parsePattern(pr)) {
						case Ok(p): args.push(p);
						case Err(e): _pe157 = e;
					}
					if (_pe157 != null) return Err(_pe157);
				}
				if (!pr.eatKind(TComma)) break;
			}
			var _perr63:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
			if (_perr63 != null) return Err(_perr63);
			return Ok(PVariant(path, args, named, pr.spanFrom(start, pr.prev().span)));
		}
		if (pr.eatKind(TLBrace)) {
			var recPatFields:Array<PatternField> = [];
			var recPatHasRest = false;
			while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
				if (pr.eatKind(TDotDot)) {
					recPatHasRest = true;
					pr.skipSeps();
					break;
				}
				var fStart = pr.peek().span;
				var fName = "";
				var _pe158:Null<ParseError> = null;
				switch (pr.expectIdent("pattern field")) {
					case Ok(id): fName = id.name;
					case Err(e): _pe158 = e;
				}
				if (_pe158 != null) return Err(_pe158);
				var sub:Null<Pattern> = null;
				if (pr.eatKind(TColon)) {
					var _pe159:Null<ParseError> = null;
					switch (parsePattern(pr)) {
						case Ok(p): sub = p;
						case Err(e): _pe159 = e;
					}
					if (_pe159 != null) return Err(_pe159);
				}
				recPatFields.push({name: fName, pat: sub, span: pr.spanFrom(fStart, pr.prev().span)});
				pr.skipSeps();
			}
			var _perr64:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
			if (_perr64 != null) return Err(_perr64);
			return Ok(PRecord(path, recPatFields, recPatHasRest, pr.spanFrom(start, pr.prev().span)));
		}
		if (genericTypeArgs.length > 0) {
			return Ok(PVariant(path, genericTypeArgs, [], pr.spanFrom(start, pr.prev().span)));
		}
		if (path.length == 1) {
			return Ok(PIdent(path[0], start));
		}
		return Ok(PVariant(path, [], [], pr.spanFrom(start, pr.prev().span)));
	}
}
