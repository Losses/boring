package beep;

import std.Result;
import beep.Ast;
import beep.Lexer.Token;
import beep.Lexer.TokenKind;
import beep.Parser;
import beep.ParserTypes;
import beep.ParserPattern;
import beep.ParserDecl;

/**
 * Statement, block, and expression parsing helpers (binary, unary, postfix, calls, literals, closures, control flow) for Beep.
 */
class ParserExpr {
	public static function parseBlockStmts(pr:Parser):Result<Array<Stmt>, ParseError> {
		var de = pr.enterDepth(pr.peek().span);
		if (de != null) return Err(de);
		var res = parseBlockStmtsInner(pr);
		pr.leaveDepth();
		return res;
	}

	public static function parseBlockStmtsInner(pr:Parser):Result<Array<Stmt>, ParseError> {
		var stmts:Array<Stmt> = [];
		var _perr65:Null<ParseError> = pr.errOf(pr.expectKind(TLBrace, "'{'"));
		if (_perr65 != null) return Err(_perr65);
		while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
			pr.eatStmtSep();
			if (Parser.kindEq(pr.peek().kind, TRBrace)) break;
			var _pe160:Null<ParseError> = null;
			switch (parseStmt(pr)) {
				case Ok(s): stmts.push(s);
				case Err(e): _pe160 = e;
			}
			if (_pe160 != null) {
				pr.recordDiagnostic(_pe160);
				pr.syncStmt();
			}
			pr.eatStmtSep();
		}
		var _perr66:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
		if (_perr66 != null) return Err(_perr66);
		return Ok(stmts);
	}

	public static function parseStmt(pr:Parser):Result<Stmt, ParseError> {
		var k = pr.peek().kind;
		var start = pr.peek().span;

		if (pr.eatKind(KLet)) {
			var pat:Pattern = PWildcard(pr.eofSpan);
			var _pe161:Null<ParseError> = null;
			switch (ParserPattern.parsePattern(pr)) {
				case Ok(p): pat = p;
				case Err(e): _pe161 = e;
			}
			if (_pe161 != null) return Err(_pe161);
			var ty:Null<TypeExpr> = null;
			if (pr.eatKind(TColon)) {
				var _pe162:Null<ParseError> = null;
				switch (ParserTypes.parseTypeExpr(pr)) {
					case Ok(t): ty = t;
					case Err(e): _pe162 = e;
				}
				if (_pe162 != null) return Err(_pe162);
			}
			var _perr67:Null<ParseError> = pr.errOf(pr.expectKind(TEq, "'='"));
			if (_perr67 != null) return Err(_perr67);
			var init:Expr = EBool(false, pr.eofSpan);
			var _pe163:Null<ParseError> = null;
			switch (parseExpr(pr)) {
				case Ok(ex): init = ex;
				case Err(e): _pe163 = e;
			}
			if (_pe163 != null) return Err(_pe163);
			var elseBlock:Null<Array<Stmt>> = null;
			if (pr.eatKind(KElse)) {
				var _pe164:Null<ParseError> = null;
				switch (parseBlockStmts(pr)) {
					case Ok(eb): elseBlock = eb;
					case Err(e): _pe164 = e;
				}
				if (_pe164 != null) return Err(_pe164);
			}
			return Ok(SLet(pat, ty, init, elseBlock, pr.spanFrom(start, pr.prev().span)));
		}
		if (pr.eatKind(KVar)) {
			var name = "";
			var _pe165:Null<ParseError> = null;
			switch (pr.expectIdent("variable name")) {
				case Ok(id): name = id.name;
				case Err(e): _pe165 = e;
			}
			if (_pe165 != null) return Err(_pe165);
			var varTy:Null<TypeExpr> = null;
			if (pr.eatKind(TColon)) {
				var _pe166:Null<ParseError> = null;
				switch (ParserTypes.parseTypeExpr(pr)) {
					case Ok(t): varTy = t;
					case Err(e): _pe166 = e;
				}
				if (_pe166 != null) return Err(_pe166);
			}
			var _perr68:Null<ParseError> = pr.errOf(pr.expectKind(TEq, "'='"));
			if (_perr68 != null) return Err(_perr68);
			var varInit:Expr = EBool(false, pr.eofSpan);
			var _pe167:Null<ParseError> = null;
			switch (parseExpr(pr)) {
				case Ok(ex): varInit = ex;
				case Err(e): _pe167 = e;
			}
			if (_pe167 != null) return Err(_pe167);
			return Ok(SVar(name, varTy, varInit, pr.spanFrom(start, pr.prev().span)));
		}
		if (pr.eatKind(KReturn)) {
			var val:Null<Expr> = null;
			if (!pr.isAtEnd() && !pr.peek().lineBreakBefore && !Parser.kindEq(pr.peek().kind, TRBrace) && !Parser.kindEq(pr.peek().kind, TSemicolon)) {
				var _pe168:Null<ParseError> = null;
				switch (parseExpr(pr)) {
					case Ok(ex): val = ex;
					case Err(e): _pe168 = e;
				}
				if (_pe168 != null) return Err(_pe168);
			}
			return Ok(SReturn(val, pr.spanFrom(start, pr.prev().span)));
		}
		if (pr.eatKind(KBreak)) {
			var val:Null<Expr> = null;
			if (!pr.isAtEnd() && !pr.peek().lineBreakBefore && !Parser.kindEq(pr.peek().kind, TRBrace) && !Parser.kindEq(pr.peek().kind, TSemicolon)) {
				var _pe169:Null<ParseError> = null;
				switch (parseExpr(pr)) {
					case Ok(ex): val = ex;
					case Err(e): _pe169 = e;
				}
				if (_pe169 != null) return Err(_pe169);
			}
			return Ok(SBreak(val, pr.spanFrom(start, pr.prev().span)));
		}
		if (pr.eatKind(KContinue)) {
			return Ok(SContinue(start));
		}
		if (pr.eatKind(KDefer)) {
			var _rk8:Null<Stmt> = null;
			var _re8:Null<ParseError> = null;
			switch (parseStmt(pr)) {
				case Ok(inner): _rk8 = SDefer(inner, pr.spanFrom(start, pr.prev().span));
				case Err(e): _re8 = e;
			}
			if (_re8 != null) return Err(_re8);
			if (_rk8 != null) return Ok(_rk8);
		}
		if (pr.eatKind(KFor)) {
			var forPat:Pattern = PWildcard(pr.eofSpan);
			var _pe170:Null<ParseError> = null;
			switch (ParserPattern.parsePattern(pr)) {
				case Ok(p): forPat = p;
				case Err(e): _pe170 = e;
			}
			if (_pe170 != null) return Err(_pe170);
			// Support `for k, v in map`
			if (pr.eatKind(TComma)) {
				var pats:Array<Pattern> = [forPat];
				while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, KIn)) {
					var _pe171:Null<ParseError> = null;
					switch (ParserPattern.parsePattern(pr)) {
						case Ok(p2): pats.push(p2);
						case Err(e): _pe171 = e;
					}
					if (_pe171 != null) return Err(_pe171);
					if (!pr.eatKind(TComma)) break;
				}
				forPat = PTuple(pats, pr.spanFrom(start, pr.prev().span));
			}
			var _perr69:Null<ParseError> = pr.errOf(pr.expectKind(KIn, "'in'"));
			if (_perr69 != null) return Err(_perr69);
			var saved = pr.noStructLit;
			pr.noStructLit = true;
			var iterRes = parseExpr(pr);
			pr.noStructLit = saved;
			var iter:Expr = EBool(false, pr.eofSpan);
			var _pe172:Null<ParseError> = null;
			switch (iterRes) {
				case Ok(ex): iter = ex;
				case Err(e): _pe172 = e;
			}
			if (_pe172 != null) return Err(_pe172);
			var body:Array<Stmt> = [];
			var _pe173:Null<ParseError> = null;
			switch (parseBlockStmts(pr)) {
				case Ok(bs): body = bs;
				case Err(e): _pe173 = e;
			}
			if (_pe173 != null) return Err(_pe173);
			return Ok(SFor(forPat, iter, body, pr.spanFrom(start, pr.prev().span)));
		}
		if (pr.eatKind(KWhile)) {
			var saved = pr.noStructLit;
			pr.noStructLit = true;
			var condRes = parseExpr(pr);
			pr.noStructLit = saved;
			var cond:Expr = EBool(false, pr.eofSpan);
			var _pe174:Null<ParseError> = null;
			switch (condRes) {
				case Ok(ex): cond = ex;
				case Err(e): _pe174 = e;
			}
			if (_pe174 != null) return Err(_pe174);
			var whileBody:Array<Stmt> = [];
			var _pe175:Null<ParseError> = null;
			switch (parseBlockStmts(pr)) {
				case Ok(bs): whileBody = bs;
				case Err(e): _pe175 = e;
			}
			if (_pe175 != null) return Err(_pe175);
			return Ok(SWhile(cond, whileBody, pr.spanFrom(start, pr.prev().span)));
		}
		if (pr.eatKind(KLoop)) {
			var loopBody:Array<Stmt> = [];
			var _pe176:Null<ParseError> = null;
			switch (parseBlockStmts(pr)) {
				case Ok(bs): loopBody = bs;
				case Err(e): _pe176 = e;
			}
			if (_pe176 != null) return Err(_pe176);
			return Ok(SLoop(loopBody, pr.spanFrom(start, pr.prev().span)));
		}
		if (pr.eatKind(KCheckpoint)) {
			var label:Expr = EUnit(start);
			if (pr.eatKind(TLParen)) {
				if (!Parser.kindEq(pr.peek().kind, TRParen)) {
					var _pe177:Null<ParseError> = null;
					switch (parseExpr(pr)) {
						case Ok(ex): label = ex;
						case Err(e): _pe177 = e;
					}
					if (_pe177 != null) return Err(_pe177);
				}
				var _perr70:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
				if (_perr70 != null) return Err(_perr70);
			}
			return Ok(SCheckpoint(label, pr.spanFrom(start, pr.prev().span)));
		}

		// Expression, emit (`port <- val`), or assignment (`lhs = rhs`, `+=`, etc.)
		// Special statement form: `reply req, val`
		if (pr.matchIdentWord("reply") && !Parser.kindEq(pr.peekAt(1).kind, TLParen) && !Parser.kindEq(pr.peekAt(1).kind, TLeftArrow) && !Parser.kindEq(pr.peekAt(1).kind, TEq) && !Parser.kindEq(pr.peekAt(1).kind, TDot)) {
			pr.advance(); // reply
			var rArgs:Array<NamedOrPosArg> = [];
			while (!pr.isAtEnd() && !pr.peek().lineBreakBefore && !Parser.kindEq(pr.peek().kind, TRBrace) && !Parser.kindEq(pr.peek().kind, TSemicolon)) {
				var raStart = pr.peek().span;
				var _pe178:Null<ParseError> = null;
				switch (parseExpr(pr)) {
					case Ok(ex):
						rArgs.push({name: null, isInout: false, value: ex, span: pr.spanFrom(raStart, pr.prev().span)});
					case Err(e): _pe178 = e;
				}
				if (_pe178 != null) return Err(_pe178);
				if (!pr.eatKind(TComma)) break;
			}
			var rSpan = pr.spanFrom(start, pr.prev().span);
			return Ok(SExpr(ECall(EIdent("reply", start), [], rArgs, rSpan), rSpan));
		}
		var exprRes = parseExpr(pr);
		var expr:Expr = EBool(false, pr.eofSpan);
		var _pe179:Null<ParseError> = null;
		switch (exprRes) {
			case Ok(ex): expr = ex;
			case Err(e): _pe179 = e;
		}
		if (_pe179 != null) return Err(_pe179);
		if (pr.eatKind(TLeftArrow)) {
			var _rk9:Null<Stmt> = null;
			var _re9:Null<ParseError> = null;
			switch (parseExpr(pr)) {
				case Ok(val): _rk9 = SEmit(expr, val, pr.spanFrom(start, pr.prev().span));
				case Err(e): _re9 = e;
			}
			if (_re9 != null) return Err(_re9);
			if (_rk9 != null) return Ok(_rk9);
		}
		var aOp:Null<AssignOp> = matchAssignOp(pr.peek().kind);
		if (aOp != null) {
			pr.advance();
			var _rk10:Null<Stmt> = null;
			var _re10:Null<ParseError> = null;
			switch (parseExpr(pr)) {
				case Ok(val): _rk10 = SAssign(expr, aOp, val, pr.spanFrom(start, pr.prev().span));
				case Err(e): _re10 = e;
			}
			if (_re10 != null) return Err(_re10);
			if (_rk10 != null) return Ok(_rk10);
		}
		return Ok(SExpr(expr, pr.spanFrom(start, pr.prev().span)));
	}

	public static function matchAssignOp(k:TokenKind):Null<AssignOp> {
		return switch (k) {
			case TEq: AEq;
			case TPlusEq: APlusEq;
			case TMinusEq: AMinusEq;
			case TStarEq: AStarEq;
			case TSlashEq: ASlashEq;
			case TPercentEq: APercentEq;
			case TInt(_, _) | TFloat(_, _) | TString(_) | TRawString(_) | TChar(_) | TStringStart(_) | TStringMid(_) | TStringEnd(_) | TInterpStart | TInterpEnd | TIdent(_) | TSpecial(_) | KModule | KImport | KPub | KPrivate | KFn | KRecord | KEnum | KInterface | KImpl | KFor | KType | KConst | KIsland | KGraph | KExtern | KClass | KHost | KFrom | KBudget | KDomain | KSlot | KAdapter | KPlugin | KLoad | KProject | KContract | KInto | KPolicy | KDelay | KDiscard | KWhere | KState | KIn | KOut | KPure | KReads | KWrites | KFlow | KAsync | KAwait | KCheckpoint | KDefer | KInout | KMut | KDyn | KLet | KVar | KElse | KIf | KMatch | KWhile | KLoop | KBreak | KContinue | KReturn | KRace | KIs | KAs | KTrue | KFalse | KSelf | KSelfType | KPanic | TLParen | TRParen | TLBrace | TRBrace | TLBracket | TRBracket | TComma | TSemicolon | TColon | TColonColon | TTurbofish | TDot | TDotDot | TDotDotEq | TQuestion | TQuestionQuestion | TAt | TAtColon | TArrow | TFatArrow | TLeftArrow | TBidiArrow | TPipeOp | TPlus | TMinus | TStar | TSlash | TPercent | TEqEq | TNotEq | TLt | TLtEq | TGt | TGtEq | TSpaceship | TAndAnd | TOrOr | TBang | TAmp | TPipe | TCaret | TTilde | TShl | TShr | TUShr | TEof: null;
		};
	}

	public static function parseExpr(pr:Parser):Result<Expr, ParseError> {
		var de = pr.enterDepth(pr.peek().span);
		if (de != null) return Err(de);
		var res = parseBinary(pr, 1);
		pr.leaveDepth();
		return res;
	}

	public static function binPrec(k:TokenKind):Int {
		return switch (k) {
			case TPipeOp: 1;
			case TQuestionQuestion: 2;
			case TOrOr: 3;
			case TAndAnd: 4;
			case TPipe: 5;
			case TCaret: 6;
			case TAmp: 7;
			case TEqEq | TNotEq | TSpaceship: 8;
			case TLt | TLtEq | TGt | TGtEq | KIs: 9;
			case TDotDot | TDotDotEq: 10;
			case TShl | TShr | TUShr: 11;
			case TPlus | TMinus: 12;
			case TStar | TSlash | TPercent: 13;
			case KAs: 14;
			case TInt(_, _) | TFloat(_, _) | TString(_) | TRawString(_) | TChar(_) | TStringStart(_) | TStringMid(_) | TStringEnd(_) | TInterpStart | TInterpEnd | TIdent(_) | TSpecial(_) | KModule | KImport | KPub | KPrivate | KFn | KRecord | KEnum | KInterface | KImpl | KFor | KType | KConst | KIsland | KGraph | KExtern | KClass | KHost | KFrom | KBudget | KDomain | KSlot | KAdapter | KPlugin | KLoad | KProject | KContract | KInto | KPolicy | KDelay | KDiscard | KWhere | KState | KIn | KOut | KPure | KReads | KWrites | KFlow | KAsync | KAwait | KCheckpoint | KDefer | KInout | KMut | KDyn | KLet | KVar | KElse | KIf | KMatch | KWhile | KLoop | KBreak | KContinue | KReturn | KRace | KTrue | KFalse | KSelf | KSelfType | KPanic | TLParen | TRParen | TLBrace | TRBrace | TLBracket | TRBracket | TComma | TSemicolon | TColon | TColonColon | TTurbofish | TDot | TQuestion | TAt | TAtColon | TArrow | TFatArrow | TLeftArrow | TBidiArrow | TPlusEq | TMinusEq | TStarEq | TSlashEq | TPercentEq | TEq | TBang | TTilde | TEof: 0;
		};
	}

	public static function binOpOf(k:TokenKind):BinOp {
		return switch (k) {
			case TPipeOp: OpPipe;
			case TQuestionQuestion: OpNullCoalesce;
			case TOrOr: OpOr;
			case TAndAnd: OpAnd;
			case TPipe: OpBitOr;
			case TCaret: OpBitXor;
			case TAmp: OpBitAnd;
			case TEqEq: OpEq;
			case TNotEq: OpNotEq;
			case TSpaceship: OpSpaceship;
			case TLt: OpLt;
			case TLtEq: OpLtEq;
			case TGt: OpGt;
			case TGtEq: OpGtEq;
			case KIs: OpIs;
			case TDotDot: OpRange;
			case TDotDotEq: OpRangeEq;
			case TShl: OpShl;
			case TShr: OpShr;
			case TUShr: OpUShr;
			case TPlus: OpAdd;
			case TMinus: OpSub;
			case TStar: OpMul;
			case TSlash: OpDiv;
			case TPercent: OpMod;
			case TInt(_, _) | TFloat(_, _) | TString(_) | TRawString(_) | TChar(_) | TStringStart(_) | TStringMid(_) | TStringEnd(_) | TInterpStart | TInterpEnd | TIdent(_) | TSpecial(_) | KModule | KImport | KPub | KPrivate | KFn | KRecord | KEnum | KInterface | KImpl | KFor | KType | KConst | KIsland | KGraph | KExtern | KClass | KHost | KFrom | KBudget | KDomain | KSlot | KAdapter | KPlugin | KLoad | KProject | KContract | KInto | KPolicy | KDelay | KDiscard | KWhere | KState | KIn | KOut | KPure | KReads | KWrites | KFlow | KAsync | KAwait | KCheckpoint | KDefer | KInout | KMut | KDyn | KLet | KVar | KElse | KIf | KMatch | KWhile | KLoop | KBreak | KContinue | KReturn | KRace | KAs | KTrue | KFalse | KSelf | KSelfType | KPanic | TLParen | TRParen | TLBrace | TRBrace | TLBracket | TRBracket | TComma | TSemicolon | TColon | TColonColon | TTurbofish | TDot | TQuestion | TAt | TAtColon | TArrow | TFatArrow | TLeftArrow | TBidiArrow | TPlusEq | TMinusEq | TStarEq | TSlashEq | TPercentEq | TEq | TBang | TTilde | TEof: OpAdd;
		};
	}

	public static function exprSpan(e:Expr):Span {
		return switch (e) {
			case EInt(_, _, sp): sp;
			case EFloat(_, _, sp): sp;
			case EBool(_, sp): sp;
			case EString(_, _, sp): sp;
			case EBytes(_, sp): sp;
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

	public static function parseBinary(pr:Parser, minPrec:Int):Result<Expr, ParseError> {
		var de = pr.enterDepth(pr.peek().span);
		if (de != null) return Err(de);
		var res = parseBinaryInner(pr, minPrec);
		pr.leaveDepth();
		return res;
	}

	public static function parseBinaryInner(pr:Parser, minPrec:Int):Result<Expr, ParseError> {
		var leftRes = parseUnary(pr);
		var left:Expr = EBool(false, pr.eofSpan);
		var _pe180:Null<ParseError> = null;
		switch (leftRes) {
			case Ok(ex): left = ex;
			case Err(e): _pe180 = e;
		}
		if (_pe180 != null) return Err(_pe180);
		while (true) {
			var k = pr.peek().kind;
			var prec = binPrec(k);
			if (prec < minPrec) break;
			// Handle `expr as Type` obeying operator precedence
			if (pr.eatKind(KAs)) {
				var _pe181:Null<ParseError> = null;
				var _ty181:Null<TypeExpr> = null;
				switch (ParserTypes.parseTypeExpr(pr)) {
					case Ok(ty): _ty181 = ty;
					case Err(e): _pe181 = e;
				}
				if (_pe181 != null) return Err(_pe181);
				if (_ty181 != null) left = EAs(left, _ty181, pr.spanFrom(exprSpan(left), pr.prev().span));
				continue;
			}
			// Do not cross newline into a unary `-` or `|`
			if (pr.peek().lineBreakBefore && (Parser.kindEq(k, TMinus) || Parser.kindEq(k, TPipe))) break;
			pr.advance();
			var op = binOpOf(k);
			var nextMinPrec = if (Parser.kindEq(k, TQuestionQuestion)) prec else prec + 1;
			var rightRes = parseBinary(pr, nextMinPrec);
			var _pe182:Null<ParseError> = null;
			var _rt182:Null<Expr> = null;
			switch (rightRes) {
				case Ok(right): _rt182 = right;
				case Err(e): _pe182 = e;
			}
			if (_pe182 != null) return Err(_pe182);
			if (_rt182 != null) left = EBinary(op, left, _rt182, pr.spanFrom(exprSpan(left), pr.prev().span));
		}
		return Ok(left);
	}

	public static function parseUnary(pr:Parser):Result<Expr, ParseError> {
		var de = pr.enterDepth(pr.peek().span);
		if (de != null) return Err(de);
		var res = parseUnaryInner(pr);
		pr.leaveDepth();
		return res;
	}

	public static function parseUnaryInner(pr:Parser):Result<Expr, ParseError> {
		var start = pr.peek().span;
		if (pr.eatKind(TMinus)) {
			var _rk11:Null<Expr> = null;
			var _re11:Null<ParseError> = null;
			switch (parseUnary(pr)) {
				case Ok(op): _rk11 = EUnary(UNeg, op, pr.spanFrom(start, pr.prev().span));
				case Err(e): _re11 = e;
			}
			if (_re11 != null) return Err(_re11);
			if (_rk11 != null) return Ok(_rk11);
		}
		if (pr.eatKind(TBang)) {
			var _rk12:Null<Expr> = null;
			var _re12:Null<ParseError> = null;
			switch (parseUnary(pr)) {
				case Ok(op): _rk12 = EUnary(UNot, op, pr.spanFrom(start, pr.prev().span));
				case Err(e): _re12 = e;
			}
			if (_re12 != null) return Err(_re12);
			if (_rk12 != null) return Ok(_rk12);
		}
		if (pr.eatKind(TTilde)) {
			var _rk13:Null<Expr> = null;
			var _re13:Null<ParseError> = null;
			switch (parseUnary(pr)) {
				case Ok(op): _rk13 = EUnary(UBitNot, op, pr.spanFrom(start, pr.prev().span));
				case Err(e): _re13 = e;
			}
			if (_re13 != null) return Err(_re13);
			if (_rk13 != null) return Ok(_rk13);
		}
		if (pr.eatKind(KAwait)) {
			var _rk14:Null<Expr> = null;
			var _re14:Null<ParseError> = null;
			switch (parseUnary(pr)) {
				case Ok(op): _rk14 = EAwait(op, pr.spanFrom(start, pr.prev().span));
				case Err(e): _re14 = e;
			}
			if (_re14 != null) return Err(_re14);
			if (_rk14 != null) return Ok(_rk14);
		}
		if (pr.matchIdentWord("spawn") && !pr.peekAt(1).lineBreakBefore && (Parser.kindEq(pr.peekAt(1).kind, TLBrace) || pr.getNameLike(pr.peekAt(1)) != null)) {
			pr.advance(); // spawn
			var _rk15:Null<Expr> = null;
			var _re15:Null<ParseError> = null;
			switch (parseUnary(pr)) {
				case Ok(target): _rk15 = target;
				case Err(e): _re15 = e;
			}
			if (_re15 != null) return Err(_re15);
			if (_rk15 != null) return Ok(ESpawn(_rk15, pr.spanFrom(start, pr.prev().span)));
		}
		if (pr.matchIdentWord("join") && !pr.peekAt(1).lineBreakBefore && (pr.getNameLike(pr.peekAt(1)) != null || Parser.kindEq(pr.peekAt(1).kind, TLParen))) {
			pr.advance(); // join
			var _rk16:Null<Expr> = null;
			var _re16:Null<ParseError> = null;
			switch (parseUnary(pr)) {
				case Ok(handle): _rk16 = handle;
				case Err(e): _re16 = e;
			}
			if (_re16 != null) return Err(_re16);
			if (_rk16 != null) return Ok(EJoin(_rk16, pr.spanFrom(start, pr.prev().span)));
		}
		if (pr.eatKind(KInout)) {
			// Pass-through for `inout x` expression argument
			return parseUnary(pr);
		}
		return parsePostfix(pr);
	}

	public static function parsePostfix(pr:Parser):Result<Expr, ParseError> {
		var exprRes = parsePrimary(pr);
		var expr:Expr = EBool(false, pr.eofSpan);
		var _pe183:Null<ParseError> = null;
		switch (exprRes) {
			case Ok(ex): expr = ex;
			case Err(e): _pe183 = e;
		}
		if (_pe183 != null) return Err(_pe183);
		while (true) {
			var t = pr.peek();
			if (pr.eatKind(TDot)) {
				var fTok = pr.peek();
				var fName = pr.getNameLike(fTok);
				var _fIsInt = Parser.isIntTok(fTok.kind);
				if (fName != null) {
					pr.advance();
					expr = EField(expr, fName, pr.spanFrom(exprSpan(expr), fTok.span));
				} else if (_fIsInt) {
					pr.advance();
					expr = EField(expr, fTok.lexeme, pr.spanFrom(exprSpan(expr), fTok.span));
				} else {
					return pr.fail("Expected field or method name after '.', found '" + fTok.lexeme + "'", fTok.span);
				}
			} else if (pr.eatKind(TTurbofish)) {
				var typeArgs:Array<TypeExpr> = [];
				while (!pr.isAtEnd() && !pr.isTypeGt()) {
					var _pe184:Null<ParseError> = null;
					switch (ParserTypes.parseTypeExpr(pr)) {
						case Ok(ta): typeArgs.push(ta);
						case Err(e): _pe184 = e;
					}
					if (_pe184 != null) return Err(_pe184);
					if (!pr.eatKind(TComma)) break;
				}
				var _perr71:Null<ParseError> = pr.errOf(pr.expectTypeGt());
				if (_perr71 != null) return Err(_perr71);
				var args:Array<NamedOrPosArg> = [];
				if (pr.eatKind(TLParen)) {
					var _pe185:Null<ParseError> = null;
					switch (parseCallArgs(pr)) {
						case Ok(as): args = as;
						case Err(e): _pe185 = e;
					}
					if (_pe185 != null) return Err(_pe185);
				}
				expr = ECall(expr, typeArgs, args, pr.spanFrom(exprSpan(expr), pr.prev().span));
			} else if (!t.lineBreakBefore && pr.eatKind(TLParen)) {
				var callArgs:Array<NamedOrPosArg> = [];
				var _pe186:Null<ParseError> = null;
				switch (parseCallArgs(pr)) {
					case Ok(as): callArgs = as;
					case Err(e): _pe186 = e;
				}
				if (_pe186 != null) return Err(_pe186);
				expr = ECall(expr, [], callArgs, pr.spanFrom(exprSpan(expr), pr.prev().span));
			} else if (!t.lineBreakBefore && pr.eatKind(TLBracket)) {
				var idxRes = parseExpr(pr);
				var _idx187:Expr = EBool(false, pr.eofSpan);
				var _pe187a:Null<ParseError> = null;
				switch (idxRes) {
					case Ok(idx): _idx187 = idx;
					case Err(e): _pe187a = e;
				}
				if (_pe187a != null) return Err(_pe187a);
				var _pe187:Null<ParseError> = null;
				switch (pr.expectKind(TRBracket, "']'")) {
					case Ok(_):
						expr = EIndex(expr, _idx187, pr.spanFrom(exprSpan(expr), pr.prev().span));
					case Err(e): _pe187 = e;
				}
				if (_pe187 != null) return Err(_pe187);
			} else if (pr.eatKind(TQuestion)) {
				expr = ETry(expr, pr.spanFrom(exprSpan(expr), pr.prev().span));
			} else if (!pr.noStructLit && !t.lineBreakBefore && Parser.kindEq(t.kind, TLBrace)) {
				// Either record init `Foo { a: 1 }` / `A.B { x }` OR trailing closure `each(skipSame) { it.id }`
				var path = exprAsPath(expr);
				var isCall = false;
				switch (expr) {
					case ECall(_, _, _, _): isCall = true;
					case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EBytes(_, _) | EInterpString(_, _) | EChar(_, _) | EUnit(_) | EIdent(_, _) | ESpecial(_, _) | EField(_, _, _) | EIndex(_, _, _) | EUnary(_, _, _) | EBinary(_, _, _, _) | ETry(_, _) | EAwait(_, _) | EBlock(_, _, _) | EIf(_, _, _, _) | EMatch(_, _, _) | ERace(_, _) | EClosure(_, _, _, _, _) | ERecordInit(_, _, _) | EArray(_, _) | ETuple(_, _) | EMap(_, _) | EReturn(_, _) | EBreak(_, _) | EContinue(_) | EAs(_, _, _) | EFlowBlock(_, _, _, _) | ESpawn(_, _) | ECancelFlow(_, _) | EJoin(_, _): isCall = false;
				}
				if (path != null && isRecordInitLookahead(pr)) {
					var _pe188:Null<ParseError> = null;
					var _rf188:Null<Array<FieldInit>> = null;
					switch (parseRecordInitFields(pr)) {
						case Ok(fields): _rf188 = fields;
						case Err(e): _pe188 = e;
					}
					if (_pe188 != null) return Err(_pe188);
					if (_rf188 != null) expr = ERecordInit(path, _rf188, pr.spanFrom(exprSpan(expr), pr.prev().span));
				} else if (isCall || path != null) {
					// Trailing closure block after call or path (e.g. `Iso.new { ... }`)
					var _blkStart188 = t.span;
					var _stmts188:Null<Array<Stmt>> = null;
					var _pe188a:Null<ParseError> = null;
					switch (parseBlockStmts(pr)) {
						case Ok(stmts): _stmts188 = stmts;
						case Err(e): _pe188a = e;
					}
					if (_pe188a != null) return Err(_pe188a);
					if (_stmts188 != null) {
						var _blkSpan188 = pr.spanFrom(_blkStart188, pr.prev().span);
						var argExpr = EBlock(_stmts188, null, _blkSpan188);
						var trailing:NamedOrPosArg = {name: null, isInout: false, value: argExpr, span: _blkSpan188};
						switch (expr) {
							case ECall(cal, tas, args, sp):
								var copy = args.copy();
								copy.push(trailing);
								expr = ECall(cal, tas, copy, pr.spanFrom(sp, pr.prev().span));
							case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EBytes(_, _) | EInterpString(_, _) | EChar(_, _) | EUnit(_) | EIdent(_, _) | ESpecial(_, _) | EField(_, _, _) | EIndex(_, _, _) | EUnary(_, _, _) | EBinary(_, _, _, _) | ETry(_, _) | EAwait(_, _) | EBlock(_, _, _) | EIf(_, _, _, _) | EMatch(_, _, _) | ERace(_, _) | EClosure(_, _, _, _, _) | ERecordInit(_, _, _) | EArray(_, _) | ETuple(_, _) | EMap(_, _) | EReturn(_, _) | EBreak(_, _) | EContinue(_) | EAs(_, _, _) | EFlowBlock(_, _, _, _) | ESpawn(_, _) | ECancelFlow(_, _) | EJoin(_, _):
								expr = ECall(expr, [], [trailing], pr.spanFrom(exprSpan(expr), pr.prev().span));
						}
					}
				} else {
					break;
				}
			} else if (!t.lineBreakBefore && pr.matchIdentWord("limit") && Parser.kindEq(pr.peekAt(1).kind, TLParen)) {
				// Optional call modifier: `await action() limit(maxAttempts)`
				pr.advance(); // limit
				var _perrLl:Null<ParseError> = pr.errOf(pr.expectKind(TLParen, "'('"));
				if (_perrLl != null) return Err(_perrLl);
				while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRParen)) {
					var _perrLe:Null<ParseError> = pr.errOf(parseExpr(pr));
					if (_perrLe != null) return Err(_perrLe);
					if (!pr.eatKind(TComma)) break;
				}
				var _perrLr:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
				if (_perrLr != null) return Err(_perrLr);
			} else {
				break;
			}
		}
		return Ok(expr);
	}

	public static function appendPath(base:Null<Array<String>>, f:String):Null<Array<String>> {
		if (base == null) return null;
		base.push(f);
		return base;
	}

	public static function exprAsPath(e:Expr):Null<Array<String>> {
		var _res:Null<Array<String>> = null;
		switch (e) {
			case EIdent(n, _): _res = [n];
			case EField(obj, f, _): _res = appendPath(exprAsPath(obj), f);
			case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EBytes(_, _) | EInterpString(_, _) | EChar(_, _) | EUnit(_) | ESpecial(_, _) | EIndex(_, _, _) | ECall(_, _, _, _) | EUnary(_, _, _) | EBinary(_, _, _, _) | ETry(_, _) | EAwait(_, _) | EBlock(_, _, _) | EIf(_, _, _, _) | EMatch(_, _, _) | ERace(_, _) | EClosure(_, _, _, _, _) | ERecordInit(_, _, _) | EArray(_, _) | ETuple(_, _) | EMap(_, _) | EReturn(_, _) | EBreak(_, _) | EContinue(_) | EAs(_, _, _) | EFlowBlock(_, _, _, _) | ESpawn(_, _) | ECancelFlow(_, _) | EJoin(_, _): _res = null;
		}
		return _res;
	}

	public static function isRecordInitLookahead(pr:Parser):Bool {
		// `{ }` or `{ ident : ... }` or `{ ident , ... }` or `{ ..base }` or `{ state.field ... }`
		if (Parser.kindEq(pr.peekAt(1).kind, TRBrace)) return true;
		if (Parser.kindEq(pr.peekAt(1).kind, TDotDot)) return true;
		if (pr.getNameLike(pr.peekAt(1)) != null) {
			var k2 = pr.peekAt(2).kind;
			if (Parser.kindEq(k2, TColon) || Parser.kindEq(k2, TComma) || Parser.kindEq(k2, TRBrace)) return true;
			if (Parser.kindEq(pr.peekAt(1).kind, KState) && Parser.kindEq(k2, TDot) && pr.getNameLike(pr.peekAt(3)) != null) {
				var k4 = pr.peekAt(4).kind;
				if (Parser.kindEq(k4, TComma) || Parser.kindEq(k4, TRBrace)) return true;
			}
		}
		return false;
	}

	public static function parseRecordInitFields(pr:Parser):Result<Array<FieldInit>, ParseError> {
		var fields:Array<FieldInit> = [];
		var _perr72:Null<ParseError> = pr.errOf(pr.expectKind(TLBrace, "'{'"));
		if (_perr72 != null) return Err(_perr72);
		while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
			pr.skipSeps();
			if (Parser.kindEq(pr.peek().kind, TRBrace)) break;
			if (pr.eatKind(TDotDot)) {
				var sp = pr.prev().span;
				var _pe189:Null<ParseError> = null;
				switch (parseExpr(pr)) {
					case Ok(base): fields.push({name: "..", value: base, span: pr.spanFrom(sp, pr.prev().span)});
					case Err(e): _pe189 = e;
				}
				if (_pe189 != null) return Err(_pe189);
				pr.skipSeps();
				continue;
			}
			var fStart = pr.peek().span;
			var fName = "";
			var _pe190:Null<ParseError> = null;
			switch (pr.expectIdent("field name")) {
				case Ok(id): fName = id.name;
				case Err(e): _pe190 = e;
			}
			if (_pe190 != null) return Err(_pe190);
			var val:Expr = EBool(false, pr.eofSpan);
			if (pr.eatKind(TColon)) {
				var _pe191:Null<ParseError> = null;
				switch (parseExpr(pr)) {
					case Ok(ex): val = ex;
					case Err(e): _pe191 = e;
				}
				if (_pe191 != null) return Err(_pe191);
			} else if (pr.eatKind(TDot)) {
				var baseExpr = EIdent(fName, fStart);
				var _pe192:Null<ParseError> = null;
				switch (pr.expectIdent("field name after '.'")) {
					case Ok(mid):
						val = EField(baseExpr, mid.name, pr.spanFrom(fStart, mid.span));
						fName = mid.name;
					case Err(e): _pe192 = e;
				}
				if (_pe192 != null) return Err(_pe192);
			} else {
				val = EIdent(fName, fStart);
			}
			fields.push({name: fName, value: val, span: pr.spanFrom(fStart, pr.prev().span)});
			pr.skipSeps();
		}
		var _perr73:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
		if (_perr73 != null) return Err(_perr73);
		return Ok(fields);
	}

	public static function parseCallArgs(pr:Parser):Result<Array<NamedOrPosArg>, ParseError> {
		var savedNoStruct = pr.noStructLit;
		pr.noStructLit = false;
		var args:Array<NamedOrPosArg> = [];
		while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRParen)) {
			var aStart = pr.peek().span;
			var isInout = pr.eatKind(KInout);
			var aName:Null<String> = null;
			if (pr.getNameLike(pr.peek()) != null && Parser.kindEq(pr.peekAt(1).kind, TColon)) {
				aName = pr.getNameLike(pr.advance());
				pr.advance(); // :
			}
			// Short arrow lambda: `s -> s.tile`
			if (pr.getNameLike(pr.peek()) != null && Parser.kindEq(pr.peekAt(1).kind, TArrow)) {
				var pNameOpt = pr.getNameLike(pr.advance());
				if (pNameOpt == null) return pr.fail("Expected parameter name", aStart);
				var pName:String = pNameOpt;
				pr.advance(); // ->
				var lBody:Expr = EBool(false, pr.eofSpan);
				var _pe193:Null<ParseError> = null;
				switch (parseExpr(pr)) {
					case Ok(ex): lBody = ex;
					case Err(e):
						pr.noStructLit = savedNoStruct;
						_pe193 = e;
				}
				if (_pe193 != null) return Err(_pe193);
				var p:Param = {name: pName, ty: null, isInout: false, isMut: false, isSelf: false, defaultExpr: null, span: aStart};
				var lam = EClosure([p], null, false, FExpr(lBody), pr.spanFrom(aStart, pr.prev().span));
				args.push({name: aName, isInout: isInout, value: lam, span: pr.spanFrom(aStart, pr.prev().span)});
				if (!pr.eatKind(TComma)) break;
				continue;
			}
			// Generic type argument passed to type helper: `fieldNames(PivotRow<Across, By>)`
			if (pr.getNameLike(pr.peek()) != null && Parser.kindEq(pr.peekAt(1).kind, TLt) && lookaheadTypeArgList(pr, pr.pos + 1)) {
				var tName = pr.getNameLike(pr.advance());
				var tStart = aStart;
				var _peGca:Null<ParseError> = null;
				switch (ParserTypes.parseTypeArgList(pr)) {
					case Ok(_):
					case Err(e): _peGca = e;
				}
				if (_peGca != null) {
					pr.noStructLit = savedNoStruct;
					return Err(_peGca);
				}
				args.push({name: aName, isInout: isInout, value: EIdent(tName, pr.spanFrom(tStart, pr.prev().span)), span: pr.spanFrom(tStart, pr.prev().span)});
				if (!pr.eatKind(TComma)) break;
				continue;
			}
			var val:Expr = EBool(false, pr.eofSpan);
			var _pe194:Null<ParseError> = null;
			switch (parseExpr(pr)) {
				case Ok(ex): val = ex;
				case Err(e):
					pr.noStructLit = savedNoStruct;
					_pe194 = e;
			}
			if (_pe194 != null) return Err(_pe194);
			// Optional filter suffix: `loaded where it.key == "outbox"`
			if (pr.eatKind(KWhere)) {
				var _perr90:Null<ParseError> = pr.errOf(parseExpr(pr));
				if (_perr90 != null) {
					pr.noStructLit = savedNoStruct;
					return Err(_perr90);
				}
			}
			args.push({name: aName, isInout: isInout, value: val, span: pr.spanFrom(aStart, pr.prev().span)});
			if (!pr.eatKind(TComma)) break;
		}
		pr.noStructLit = savedNoStruct;
		var _perr74:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
		if (_perr74 != null) return Err(_perr74);
		return Ok(args);
	}

	public static function lookaheadTypeArgList(pr:Parser, startIdx:Int):Bool {
		var i = startIdx;
		var depth = 0;
		while (i < pr.tokens.length) {
			var k = pr.tokens[i].kind;
			if (Parser.kindEq(k, TLt)) {
				depth++;
			} else if (Parser.kindEq(k, TGt)) {
				depth--;
				if (depth == 0) {
					if (i + 1 < pr.tokens.length) {
						var nk = pr.tokens[i + 1].kind;
						return Parser.kindEq(nk, TRParen) || Parser.kindEq(nk, TComma) || Parser.kindEq(nk, TDot) || Parser.kindEq(nk, TLBrace);
					}
					return false;
				}
			} else if (Parser.kindEq(k, TShr)) {
				depth -= 2;
				if (depth <= 0) {
					if (i + 1 < pr.tokens.length) {
						var nk = pr.tokens[i + 1].kind;
						return Parser.kindEq(nk, TRParen) || Parser.kindEq(nk, TComma) || Parser.kindEq(nk, TDot) || Parser.kindEq(nk, TLBrace);
					}
					return false;
				}
			} else if (Parser.kindEq(k, TUShr)) {
				depth -= 3;
				if (depth <= 0) {
					if (i + 1 < pr.tokens.length) {
						var nk = pr.tokens[i + 1].kind;
						return Parser.kindEq(nk, TRParen) || Parser.kindEq(nk, TComma) || Parser.kindEq(nk, TDot) || Parser.kindEq(nk, TLBrace);
					}
					return false;
				}
			} else if (Parser.kindEq(k, TSemicolon) || Parser.kindEq(k, TRBrace) || Parser.kindEq(k, TLBrace)) {
				return false;
			}
			i++;
		}
		return false;
	}

	public static function parsePrimary(pr:Parser):Result<Expr, ParseError> {
		var t = pr.peek();
		var start = t.span;
		var _lit:Null<Expr> = null;
		var _interpPart:Null<String> = null;
		var _tk = t.kind;
		switch (_tk) {
			case TInt(r, suf):
				pr.advance();
				_lit = EInt(r, suf, start);
			case TFloat(r, suf):
				pr.advance();
				_lit = EFloat(r, suf, start);
			case TString(v):
				pr.advance();
				_lit = EString(v, false, start);
			case TRawString(v):
				pr.advance();
				_lit = EString(v, true, start);
			case TChar(v):
				pr.advance();
				_lit = EChar(v, start);
			case TStringStart(part):
				_interpPart = part;
			case TSpecial(nm):
				pr.advance();
				_lit = ESpecial(nm, start);
			case TStringMid(_) | TStringEnd(_) | TInterpStart | TInterpEnd | TIdent(_) | KModule | KImport | KPub | KPrivate | KFn | KRecord | KEnum | KInterface | KImpl | KFor | KType | KConst | KIsland | KGraph | KExtern | KClass | KHost | KFrom | KBudget | KDomain | KSlot | KAdapter | KPlugin | KLoad | KProject | KContract | KInto | KPolicy | KDelay | KDiscard | KWhere | KState | KIn | KOut | KPure | KReads | KWrites | KFlow | KAsync | KAwait | KCheckpoint | KDefer | KInout | KMut | KDyn | KLet | KVar | KElse | KIf | KMatch | KWhile | KLoop | KBreak | KContinue | KReturn | KRace | KIs | KAs | KTrue | KFalse | KSelf | KSelfType | KPanic | TLParen | TRParen | TLBrace | TRBrace | TLBracket | TRBracket | TComma | TSemicolon | TColon | TColonColon | TTurbofish | TDot | TDotDot | TDotDotEq | TQuestion | TQuestionQuestion | TAt | TAtColon | TArrow | TFatArrow | TLeftArrow | TBidiArrow | TPipeOp | TPlus | TMinus | TStar | TSlash | TPercent | TPlusEq | TMinusEq | TStarEq | TSlashEq | TPercentEq | TEq | TEqEq | TNotEq | TLt | TLtEq | TGt | TGtEq | TSpaceship | TAndAnd | TOrOr | TBang | TAmp | TPipe | TCaret | TTilde | TShl | TShr | TUShr | TEof:
				_lit = null;
		}
		if (_interpPart != null) return parseInterpString(pr, _interpPart, start);
		if (_lit != null) return Ok(_lit);
		if (Parser.kindEq(_tk, KTrue)) { pr.advance(); return Ok(EBool(true, start)); }
		if (Parser.kindEq(_tk, KFalse)) { pr.advance(); return Ok(EBool(false, start)); }
		if (Parser.kindEq(_tk, KSelf)) { pr.advance(); return Ok(EIdent("self", start)); }
		if (Parser.kindEq(_tk, KSelfType)) { pr.advance(); return Ok(EIdent("Self", start)); }
		if (Parser.kindEq(_tk, KIf)) return parseIfExpr(pr);
		if (Parser.kindEq(_tk, KMatch)) return parseMatchExpr(pr);
		if (Parser.kindEq(_tk, KRace)) return parseRaceExpr(pr);
		if (Parser.kindEq(_tk, KFlow)) {
			if (Parser.kindEq(pr.peekAt(1).kind, KFn)) {
				pr.advance();
				return parseClosureExpr(pr, true, start);
			} else if (Parser.kindEq(pr.peekAt(1).kind, TLParen)) {
				pr.advance(); // flow
				pr.advance(); // (
				var modeName:Null<String> = null;
				if (pr.matchIdentWord("mode")) {
					pr.advance();
					var _perrFM:Null<ParseError> = pr.errOf(pr.expectKind(TColon, "':'"));
					if (_perrFM != null) return Err(_perrFM);
					var _pe195:Null<ParseError> = null;
					switch (pr.expectIdent("flow mode")) {
						case Ok(mid): modeName = mid.name;
						case Err(e): _pe195 = e;
					}
					if (_pe195 != null) return Err(_pe195);
				} else {
					var _pe196:Null<ParseError> = null;
					switch (pr.expectIdent("flow modifier")) {
						case Ok(mid): modeName = mid.name;
						case Err(e): _pe196 = e;
					}
					if (_pe196 != null) return Err(_pe196);
				}
				var _perrFP:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
				if (_perrFP != null) return Err(_perrFP);
				var fName = "";
				var _pe197:Null<ParseError> = null;
				switch (pr.expectIdent("flow name")) {
					case Ok(fid): fName = fid.name;
					case Err(e): _pe197 = e;
				}
				if (_pe197 != null) return Err(_pe197);
				var fBody:Array<Stmt> = [];
				var _pe198:Null<ParseError> = null;
				switch (parseBlockStmts(pr)) {
					case Ok(bs): fBody = bs;
					case Err(e): _pe198 = e;
				}
				if (_pe198 != null) return Err(_pe198);
				return Ok(EFlowBlock(fName, modeName, fBody, pr.spanFrom(start, pr.prev().span)));
			} else if (pr.getNameLike(pr.peekAt(1)) != null && Parser.kindEq(pr.peekAt(2).kind, TLBrace)) {
				pr.advance(); // flow
				var fName = "";
				var _pe199:Null<ParseError> = null;
				switch (pr.expectIdent("flow name")) {
					case Ok(fid): fName = fid.name;
					case Err(e): _pe199 = e;
				}
				if (_pe199 != null) return Err(_pe199);
				var fBody:Array<Stmt> = [];
				var _pe200:Null<ParseError> = null;
				switch (parseBlockStmts(pr)) {
					case Ok(bs): fBody = bs;
					case Err(e): _pe200 = e;
				}
				if (_pe200 != null) return Err(_pe200);
				return Ok(EFlowBlock(fName, null, fBody, pr.spanFrom(start, pr.prev().span)));
			}
		}
		if (Parser.kindEq(_tk, KFn)) return parseClosureExpr(pr, false, start);
		if (Parser.kindEq(_tk, KReturn)) {
			pr.advance();
			var rv:Null<Expr> = null;
			if (!pr.isAtEnd() && !pr.peek().lineBreakBefore && !Parser.kindEq(pr.peek().kind, TRBrace) && !Parser.kindEq(pr.peek().kind, TComma)) {
				var _pe201:Null<ParseError> = null;
				switch (parseExpr(pr)) {
					case Ok(ex): rv = ex;
					case Err(e): _pe201 = e;
				}
				if (_pe201 != null) return Err(_pe201);
			}
			return Ok(EReturn(rv, pr.spanFrom(start, pr.prev().span)));
		}
		if (Parser.kindEq(_tk, KBreak)) {
			pr.advance();
			var bv:Null<Expr> = null;
			if (!pr.isAtEnd() && !pr.peek().lineBreakBefore && !Parser.kindEq(pr.peek().kind, TRBrace) && !Parser.kindEq(pr.peek().kind, TComma)) {
				var _pe202:Null<ParseError> = null;
				switch (parseExpr(pr)) {
					case Ok(ex): bv = ex;
					case Err(e): _pe202 = e;
				}
				if (_pe202 != null) return Err(_pe202);
			}
			return Ok(EBreak(bv, pr.spanFrom(start, pr.prev().span)));
		}
		if (Parser.kindEq(_tk, KContinue)) { pr.advance(); return Ok(EContinue(start)); }
		if (Parser.kindEq(_tk, TLParen)) return parseParenOrTuple(pr);
		if (Parser.kindEq(_tk, TLBracket)) return parseArrayLiteral(pr);
		if (Parser.kindEq(_tk, TLBrace)) return parseBlockOrRecordOrMap(pr);
		if (Parser.kindEq(_tk, TDot)) {
			pr.advance();
			var vTok = pr.peek();
			var vName = pr.getNameLike(vTok);
			if (vName != null) {
				pr.advance();
				return Ok(EIdent("." + vName, pr.spanFrom(start, vTok.span)));
			}
			return pr.fail("Expected identifier after '.'", vTok.span);
		}

		// `cancel flow <name>`
		if (pr.matchIdentWord("cancel") && Parser.kindEq(pr.peekAt(1).kind, KFlow)) {
			pr.advance(); // cancel
			pr.advance(); // flow
			var cName = "";
			var _pe203:Null<ParseError> = null;
			switch (pr.expectIdent("flow name after 'cancel flow'")) {
				case Ok(cid): cName = cid.name;
				case Err(e): _pe203 = e;
			}
			if (_pe203 != null) return Err(_pe203);
			return Ok(ECancelFlow(cName, pr.spanFrom(start, pr.prev().span)));
		}

		// `all { expr, expr, ... }` or `all { label => expr, ... }`
		if (pr.matchIdentWord("all") && Parser.kindEq(pr.peekAt(1).kind, TLBrace)) {
			pr.advance(); // all
			pr.advance(); // {
			var callArgs:Array<NamedOrPosArg> = [];
			while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
				pr.skipSeps();
				if (Parser.kindEq(pr.peek().kind, TRBrace)) break;
				var itemStart = pr.peek().span;
				var itemLabel:Null<String> = null;
				// Optional `label => expr` inside `all { ... }`
				if (pr.getNameLike(pr.peek()) != null && Parser.kindEq(pr.peekAt(1).kind, TFatArrow)) {
					itemLabel = pr.getNameLike(pr.advance()); // label
					pr.advance(); // =>
				}
				var _pe204:Null<ParseError> = null;
				switch (parseExpr(pr)) {
					case Ok(ex):
						callArgs.push({name: itemLabel, isInout: false, value: ex, span: pr.spanFrom(itemStart, pr.prev().span)});
					case Err(e): _pe204 = e;
				}
				if (_pe204 != null) return Err(_pe204);
				pr.skipSeps();
			}
			var _perr75:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
			if (_perr75 != null) return Err(_perr75);
			return Ok(ECall(EIdent("all", start), [], callArgs, pr.spanFrom(start, pr.prev().span)));
		}

		// Byte-string literal: `b"TQT1"`
		var nextIsString = Parser.isStringTok(pr.peekAt(1).kind);
		if (pr.matchIdentWord("b") && nextIsString) {
			pr.advance(); // b
			var sTok = pr.advance();
			var sVal = "";
			var _sk = sTok.kind;
			switch (_sk) {
				case TString(v): sVal = v;
				case TInt(_, _) | TFloat(_, _) | TRawString(_) | TChar(_) | TStringStart(_) | TStringMid(_) | TStringEnd(_) | TInterpStart | TInterpEnd | TIdent(_) | TSpecial(_) | KModule | KImport | KPub | KPrivate | KFn | KRecord | KEnum | KInterface | KImpl | KFor | KType | KConst | KIsland | KGraph | KExtern | KClass | KHost | KFrom | KBudget | KDomain | KSlot | KAdapter | KPlugin | KLoad | KProject | KContract | KInto | KPolicy | KDelay | KDiscard | KWhere | KState | KIn | KOut | KPure | KReads | KWrites | KFlow | KAsync | KAwait | KCheckpoint | KDefer | KInout | KMut | KDyn | KLet | KVar | KElse | KIf | KMatch | KWhile | KLoop | KBreak | KContinue | KReturn | KRace | KIs | KAs | KTrue | KFalse | KSelf | KSelfType | KPanic | TLParen | TRParen | TLBrace | TRBrace | TLBracket | TRBracket | TComma | TSemicolon | TColon | TColonColon | TTurbofish | TDot | TDotDot | TDotDotEq | TQuestion | TQuestionQuestion | TAt | TAtColon | TArrow | TFatArrow | TLeftArrow | TBidiArrow | TPipeOp | TPlus | TMinus | TStar | TSlash | TPercent | TPlusEq | TMinusEq | TStarEq | TSlashEq | TPercentEq | TEq | TEqEq | TNotEq | TLt | TLtEq | TGt | TGtEq | TSpaceship | TAndAnd | TOrOr | TBang | TAmp | TPipe | TCaret | TTilde | TShl | TShr | TUShr | TEof: sVal = "";
			}
			return Ok(EBytes(sVal, pr.spanFrom(start, sTok.span)));
		}

		// Identifier with generic type args: `MutArray<Task<Result<Unit, String>>>.new(...)`
		if (pr.getNameLike(t) != null && Parser.kindEq(pr.peekAt(1).kind, TLt) && lookaheadTypeArgList(pr, pr.pos + 1)) {
			var tName = pr.getNameLike(pr.advance());
			var _peGid:Null<ParseError> = null;
			switch (ParserTypes.parseTypeArgList(pr)) {
				case Ok(_):
				case Err(e): _peGid = e;
			}
			if (_peGid != null) return Err(_peGid);
			return Ok(EIdent(tName, pr.spanFrom(start, pr.prev().span)));
		}

		// Identifier or contextual keyword used as expression
		var identName = pr.getNameLike(t);
		if (identName != null) {
			pr.advance();
			return Ok(EIdent(identName, start));
		}

		return pr.fail("Unexpected token in expression: '" + t.lexeme + "'", start);
	}

	public static function parseInterpString(pr:Parser, firstPart:String, start:Span):Result<Expr, ParseError> {
		pr.advance(); // TStringStart
		var parts:Array<StringPart> = [];
		if (firstPart.length > 0) parts.push(SPLit(firstPart));
		while (!pr.isAtEnd()) {
			if (pr.eatKind(TInterpStart)) {
				var _pe205:Null<ParseError> = null;
				switch (parseExpr(pr)) {
					case Ok(ex): parts.push(SPExpr(ex));
					case Err(e): _pe205 = e;
				}
				if (_pe205 != null) return Err(_pe205);
				var _perr76:Null<ParseError> = pr.errOf(pr.expectKind(TInterpEnd, "')' closing string interpolation"));
				if (_perr76 != null) return Err(_perr76);
			}
			switch (pr.peek().kind) {
				case TStringMid(mid):
					pr.advance();
					if (mid.length > 0) parts.push(SPLit(mid));
				case TStringEnd(endText):
					pr.advance();
					if (endText.length > 0) parts.push(SPLit(endText));
					return Ok(EInterpString(parts, pr.spanFrom(start, pr.prev().span)));
				case TInt(_, _) | TFloat(_, _) | TString(_) | TRawString(_) | TChar(_) | TStringStart(_) | TInterpStart | TInterpEnd | TIdent(_) | TSpecial(_) | KModule | KImport | KPub | KPrivate | KFn | KRecord | KEnum | KInterface | KImpl | KFor | KType | KConst | KIsland | KGraph | KExtern | KClass | KHost | KFrom | KBudget | KDomain | KSlot | KAdapter | KPlugin | KLoad | KProject | KContract | KInto | KPolicy | KDelay | KDiscard | KWhere | KState | KIn | KOut | KPure | KReads | KWrites | KFlow | KAsync | KAwait | KCheckpoint | KDefer | KInout | KMut | KDyn | KLet | KVar | KElse | KIf | KMatch | KWhile | KLoop | KBreak | KContinue | KReturn | KRace | KIs | KAs | KTrue | KFalse | KSelf | KSelfType | KPanic | TLParen | TRParen | TLBrace | TRBrace | TLBracket | TRBracket | TComma | TSemicolon | TColon | TColonColon | TTurbofish | TDot | TDotDot | TDotDotEq | TQuestion | TQuestionQuestion | TAt | TAtColon | TArrow | TFatArrow | TLeftArrow | TBidiArrow | TPipeOp | TPlus | TMinus | TStar | TSlash | TPercent | TPlusEq | TMinusEq | TStarEq | TSlashEq | TPercentEq | TEq | TEqEq | TNotEq | TLt | TLtEq | TGt | TGtEq | TSpaceship | TAndAnd | TOrOr | TBang | TAmp | TPipe | TCaret | TTilde | TShl | TShr | TUShr | TEof:
					return pr.fail("Expected string continuation or end inside interpolated string", pr.peek().span);
			}
		}
		return pr.fail("Unterminated interpolated string", start);
	}

	public static function parseIfExpr(pr:Parser):Result<Expr, ParseError> {
		var start = pr.advance().span; // if
		var saved = pr.noStructLit;
		pr.noStructLit = true;
		var condRes = parseExpr(pr);
		pr.noStructLit = saved;
		var cond:Expr = EBool(false, pr.eofSpan);
		var _pe206:Null<ParseError> = null;
		switch (condRes) {
			case Ok(ex): cond = ex;
			case Err(e): _pe206 = e;
		}
		if (_pe206 != null) return Err(_pe206);
		var thenBranch:Array<Stmt> = [];
		if (Parser.kindEq(pr.peek().kind, TLBrace)) {
			var _pe207:Null<ParseError> = null;
			switch (parseBlockStmts(pr)) {
				case Ok(bs): thenBranch = bs;
				case Err(e): _pe207 = e;
			}
			if (_pe207 != null) return Err(_pe207);
		} else {
			var _pe208:Null<ParseError> = null;
			switch (parseExpr(pr)) {
				case Ok(te): thenBranch = [SExpr(te, exprSpan(te))];
				case Err(e): _pe208 = e;
			}
			if (_pe208 != null) return Err(_pe208);
		}
		var elseBranch:Null<Expr> = null;
		if (pr.eatKind(KElse)) {
			if (Parser.kindEq(pr.peek().kind, KIf)) {
				var _pe209:Null<ParseError> = null;
				switch (parseIfExpr(pr)) {
					case Ok(eif): elseBranch = eif;
					case Err(e): _pe209 = e;
				}
				if (_pe209 != null) return Err(_pe209);
			} else if (Parser.kindEq(pr.peek().kind, TLBrace)) {
				var eStart = pr.peek().span;
				var _pe210:Null<ParseError> = null;
				switch (parseBlockStmts(pr)) {
					case Ok(ebs): elseBranch = EBlock(ebs, null, pr.spanFrom(eStart, pr.prev().span));
					case Err(e): _pe210 = e;
				}
				if (_pe210 != null) return Err(_pe210);
			} else {
				var _pe211:Null<ParseError> = null;
				switch (parseExpr(pr)) {
					case Ok(ee): elseBranch = ee;
					case Err(e): _pe211 = e;
				}
				if (_pe211 != null) return Err(_pe211);
			}
		}
		return Ok(EIf(cond, thenBranch, elseBranch, pr.spanFrom(start, pr.prev().span)));
	}

	public static function parseMatchExpr(pr:Parser):Result<Expr, ParseError> {
		var start = pr.advance().span; // match
		var saved = pr.noStructLit;
		pr.noStructLit = true;
		var scRes = parseExpr(pr);
		pr.noStructLit = saved;
		var scrutinee:Expr = EBool(false, pr.eofSpan);
		var _pe212:Null<ParseError> = null;
		switch (scRes) {
			case Ok(ex): scrutinee = ex;
			case Err(e): _pe212 = e;
		}
		if (_pe212 != null) return Err(_pe212);
		var arms:Array<MatchArm> = [];
		var _perr77:Null<ParseError> = pr.errOf(pr.expectKind(TLBrace, "'{'"));
		if (_perr77 != null) return Err(_perr77);
		while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
			pr.skipSeps();
			if (Parser.kindEq(pr.peek().kind, TRBrace)) break;
			var aStart = pr.peek().span;
			var pat:Pattern = PWildcard(pr.eofSpan);
			var _pe213:Null<ParseError> = null;
			switch (ParserPattern.parsePattern(pr)) {
				case Ok(p): pat = p;
				case Err(e): _pe213 = e;
			}
			if (_pe213 != null) return Err(_pe213);
			var guard:Null<Expr> = null;
			if (pr.eatKind(KIf)) {
				var _pe214:Null<ParseError> = null;
				switch (parseExpr(pr)) {
					case Ok(g): guard = g;
					case Err(e): _pe214 = e;
				}
				if (_pe214 != null) return Err(_pe214);
			}
			var _perr78:Null<ParseError> = pr.errOf(pr.expectKind(TFatArrow, "'=>'"));
			if (_perr78 != null) return Err(_perr78);
			var body:Expr = EBool(false, pr.eofSpan);
			var _pe215:Null<ParseError> = null;
			switch (parseExpr(pr)) {
				case Ok(b): body = b;
				case Err(e): _pe215 = e;
			}
			if (_pe215 != null) return Err(_pe215);
			// Allow assignment (`pat => target = val`) or emit (`pat => port <- val`) as match arm body
			if (pr.eatKind(TLeftArrow)) {
				var _pe216:Null<ParseError> = null;
				switch (parseExpr(pr)) {
					case Ok(val):
						var sp = pr.spanFrom(exprSpan(body), pr.prev().span);
						body = EBlock([SEmit(body, val, sp)], null, sp);
					case Err(e): _pe216 = e;
				}
				if (_pe216 != null) return Err(_pe216);
			} else {
				var aOp = matchAssignOp(pr.peek().kind);
				if (aOp != null) {
					pr.advance();
					var _pe217:Null<ParseError> = null;
					switch (parseExpr(pr)) {
						case Ok(val):
							var sp = pr.spanFrom(exprSpan(body), pr.prev().span);
							body = EBlock([SAssign(body, aOp, val, sp)], null, sp);
						case Err(e): _pe217 = e;
					}
					if (_pe217 != null) return Err(_pe217);
				}
			}
			arms.push({pattern: pat, guard: guard, body: body, span: pr.spanFrom(aStart, pr.prev().span)});
			pr.skipSeps();
		}
		var _perr79:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
		if (_perr79 != null) return Err(_perr79);
		return Ok(EMatch(scrutinee, arms, pr.spanFrom(start, pr.prev().span)));
	}

	public static function parseRaceExpr(pr:Parser):Result<Expr, ParseError> {
		var start = pr.advance().span; // race
		var arms:Array<RaceArm> = [];
		var _perr80:Null<ParseError> = pr.errOf(pr.expectKind(TLBrace, "'{'"));
		if (_perr80 != null) return Err(_perr80);
		while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
			pr.skipSeps();
			if (Parser.kindEq(pr.peek().kind, TRBrace)) break;
			var aStart = pr.peek().span;
			var pat:Pattern = PWildcard(aStart);
			var awaitExpr:Null<Expr> = null;
			var guard:Null<Expr> = null;
			// Support `binder = await expr => body` OR `expr => body` OR `pat => body`
			if (pr.getNameLike(pr.peek()) != null && Parser.kindEq(pr.peekAt(1).kind, TEq)) {
				var _pe218:Null<ParseError> = null;
				switch (ParserPattern.parsePattern(pr)) {
					case Ok(p): pat = p;
					case Err(e): _pe218 = e;
				}
				if (_pe218 != null) return Err(_pe218);
				pr.advance(); // =
				var _pe218a:Null<ParseError> = null;
				switch (parseExpr(pr)) {
					case Ok(ae): awaitExpr = ae;
					case Err(e): _pe218a = e;
				}
				if (_pe218a != null) return Err(_pe218a);
			} else if (Parser.kindEq(pr.peek().kind, KAwait) || (pr.getNameLike(pr.peek()) != null && Parser.kindEq(pr.peekAt(1).kind, TLParen))) {
				var _pe218b:Null<ParseError> = null;
				switch (parseExpr(pr)) {
					case Ok(ae): awaitExpr = ae;
					case Err(e): _pe218b = e;
				}
				if (_pe218b != null) return Err(_pe218b);
			} else {
				var _pe219:Null<ParseError> = null;
				switch (ParserPattern.parsePattern(pr)) {
					case Ok(p): pat = p;
					case Err(e): _pe219 = e;
				}
				if (_pe219 != null) return Err(_pe219);
			}
			// Optional filter clause: `f = await trouble where f.requestId == req.id => { ... }`
			if (pr.eatKind(KWhere)) {
				var _pe219w:Null<ParseError> = null;
				switch (parseExpr(pr)) {
					case Ok(g): guard = g;
					case Err(e): _pe219w = e;
				}
				if (_pe219w != null) return Err(_pe219w);
			}
			var _perr84:Null<ParseError> = pr.errOf(pr.expectKind(TFatArrow, "'=>'"));
			if (_perr84 != null) return Err(_perr84);
			var body:Expr = EBool(false, pr.eofSpan);
			var _pe220:Null<ParseError> = null;
			switch (parseExpr(pr)) {
				case Ok(b): body = b;
				case Err(e): _pe220 = e;
			}
			if (_pe220 != null) return Err(_pe220);
			arms.push({pattern: pat, awaitExpr: awaitExpr, guard: guard, body: body, span: pr.spanFrom(aStart, pr.prev().span)});
			pr.skipSeps();
		}
		var _perr85:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
		if (_perr85 != null) return Err(_perr85);
		return Ok(ERace(arms, pr.spanFrom(start, pr.prev().span)));
	}

	public static function parseClosureExpr(pr:Parser, isFlow:Bool, start:Span):Result<Expr, ParseError> {
		pr.advance(); // fn
		var params:Array<Param> = [];
		var _pe221:Null<ParseError> = null;
		switch (ParserDecl.parseParams(pr)) {
			case Ok(ps): params = ps;
			case Err(e): _pe221 = e;
		}
		if (_pe221 != null) return Err(_pe221);
		var retType:Null<TypeExpr> = null;
		if (pr.eatKind(TArrow)) {
			var _pe222:Null<ParseError> = null;
			switch (ParserTypes.parseTypeExpr(pr)) {
				case Ok(rt): retType = rt;
				case Err(e): _pe222 = e;
			}
			if (_pe222 != null) return Err(_pe222);
		}
		var body:FnBody = FBlock([]);
		if (pr.eatKind(TFatArrow)) {
			var _pe223:Null<ParseError> = null;
			switch (parseExpr(pr)) {
				case Ok(ex): body = FExpr(ex);
				case Err(e): _pe223 = e;
			}
			if (_pe223 != null) return Err(_pe223);
		} else if (Parser.kindEq(pr.peek().kind, TLBrace)) {
			var _pe224:Null<ParseError> = null;
			switch (parseBlockStmts(pr)) {
				case Ok(bs): body = FBlock(bs);
				case Err(e): _pe224 = e;
			}
			if (_pe224 != null) return Err(_pe224);
		} else {
			return pr.fail("Expected '=>' or '{' in closure body", pr.peek().span);
		}
		return Ok(EClosure(params, retType, isFlow, body, pr.spanFrom(start, pr.prev().span)));
	}

	public static function parseParenOrTuple(pr:Parser):Result<Expr, ParseError> {
		var start = pr.advance().span; // (
		if (pr.eatKind(TRParen)) {
			return Ok(EUnit(pr.spanFrom(start, pr.prev().span)));
		}
		var firstRes = parseExpr(pr);
		var first:Expr = EBool(false, pr.eofSpan);
		var _pe225:Null<ParseError> = null;
		switch (firstRes) {
			case Ok(ex): first = ex;
			case Err(e): _pe225 = e;
		}
		if (_pe225 != null) return Err(_pe225);
		if (pr.eatKind(TComma)) {
			var items:Array<Expr> = [first];
			while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRParen)) {
				var _pe226:Null<ParseError> = null;
				switch (parseExpr(pr)) {
					case Ok(ex): items.push(ex);
					case Err(e): _pe226 = e;
				}
				if (_pe226 != null) return Err(_pe226);
				if (!pr.eatKind(TComma)) break;
			}
			var _perr86:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
			if (_perr86 != null) return Err(_perr86);
			return Ok(ETuple(items, pr.spanFrom(start, pr.prev().span)));
		}
		var _perr87:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
		if (_perr87 != null) return Err(_perr87);
		return Ok(first);
	}

	public static function parseArrayLiteral(pr:Parser):Result<Expr, ParseError> {
		var start = pr.advance().span; // [
		var items:Array<Expr> = [];
		while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBracket)) {
			var _pe227:Null<ParseError> = null;
			switch (parseExpr(pr)) {
				case Ok(ex): items.push(ex);
				case Err(e): _pe227 = e;
			}
			if (_pe227 != null) return Err(_pe227);
			if (!pr.eatKind(TComma)) break;
		}
		var _perr88:Null<ParseError> = pr.errOf(pr.expectKind(TRBracket, "']'"));
		if (_perr88 != null) return Err(_perr88);
		return Ok(EArray(items, pr.spanFrom(start, pr.prev().span)));
	}

	public static function parseBlockOrRecordOrMap(pr:Parser):Result<Expr, ParseError> {
		var start = pr.peek().span;
		// Anonymous record literal `{ a: 1, b: 2 }`
		if (isRecordInitLookahead(pr)) {
			var _rf17:Null<Array<FieldInit>> = null;
			var _re17:Null<ParseError> = null;
			switch (parseRecordInitFields(pr)) {
				case Ok(fields): _rf17 = fields;
				case Err(e): _re17 = e;
			}
			if (_re17 != null) return Err(_re17);
			if (_rf17 != null) return Ok(ERecordInit(null, _rf17, pr.spanFrom(start, pr.prev().span)));
		}
		// Otherwise block `{ stmt; stmt; ... }`
		var _bs18:Null<Array<Stmt>> = null;
		var _re18:Null<ParseError> = null;
		switch (parseBlockStmts(pr)) {
			case Ok(stmts): _bs18 = stmts;
			case Err(e): _re18 = e;
		}
		if (_re18 != null) return Err(_re18);
		var _rk18:Expr = _bs18 != null ? EBlock(_bs18, null, pr.spanFrom(start, pr.prev().span)) : EBool(false, pr.eofSpan);
		return Ok(_rk18);
	}
}
