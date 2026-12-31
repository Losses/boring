package beep;

import std.Result;
import beep.Ast;
import beep.Lexer.Token;
import beep.Lexer.TokenKind;
import beep.Parser;
import beep.ParserExpr;

/**
 * Type expression, type argument, generic parameter, and where-bound parsing helpers for Beep.
 */
class ParserTypes {
	public static function parseTypeArgList(pr:Parser):Result<Array<TypeExpr>, ParseError> {
		var _perrLt:Null<ParseError> = pr.errOf(pr.expectKind(TLt, "'<'"));
		if (_perrLt != null) return Err(_perrLt);
		var typeArgs:Array<TypeExpr> = [];
		while (!pr.isAtEnd() && !pr.isTypeGt()) {
			var _peTa:Null<ParseError> = null;
			switch (parseTypeExpr(pr)) {
				case Ok(ta): typeArgs.push(ta);
				case Err(e): _peTa = e;
			}
			if (_peTa != null) return Err(_peTa);
			if (!pr.eatKind(TComma)) break;
		}
		var _perrGt:Null<ParseError> = pr.errOf(pr.expectTypeGt());
		if (_perrGt != null) return Err(_perrGt);
		return Ok(typeArgs);
	}

	public static function parseTypeParams(pr:Parser):Result<Array<GenericParam>, ParseError> {
		var params:Array<GenericParam> = [];
		if (!pr.eatKind(TLt)) return Ok(params);
		while (!pr.isAtEnd() && !pr.isTypeGt()) {
			var nameRes = pr.expectIdent("type parameter");
			var name = "";
			var pSpan = pr.peek().span;
			var _pe16:Null<ParseError> = null;
			switch (nameRes) {
				case Ok(id):
					name = id.name;
					pSpan = id.span;
				case Err(e): _pe16 = e;
			}
			if (_pe16 != null) return Err(_pe16);
			var bounds:Array<TypeExpr> = [];
			var hasExtends = Parser.kindEq(pr.peek().kind, TIdent("")) && pr.getNameLike(pr.peek()) == "extends";
			if (hasExtends || pr.eatKind(TColon)) {
				if (hasExtends) pr.advance();
				var _pe17:Null<ParseError> = null;
				switch (parseTypeExpr(pr)) {
					case Ok(b): bounds.push(b);
					case Err(e): _pe17 = e;
				}
				if (_pe17 != null) return Err(_pe17);
				while (pr.eatKind(TPlus)) {
					var _pe18:Null<ParseError> = null;
					switch (parseTypeExpr(pr)) {
						case Ok(b): bounds.push(b);
						case Err(e): _pe18 = e;
					}
					if (_pe18 != null) return Err(_pe18);
				}
			}
			var defaultType:Null<TypeExpr> = null;
			if (pr.eatKind(TEq)) {
				var _pe19:Null<ParseError> = null;
				switch (parseTypeExpr(pr)) {
					case Ok(dt): defaultType = dt;
					case Err(e): _pe19 = e;
				}
				if (_pe19 != null) return Err(_pe19);
			}
			params.push({
				name: name,
				bounds: bounds,
				defaultType: defaultType,
				span: pr.spanFrom(pSpan, pr.prev().span)
			});
			if (!pr.eatKind(TComma)) break;
		}
		var _perr2:Null<ParseError> = pr.errOf(pr.expectTypeGt());
		if (_perr2 != null) return Err(_perr2);
		return Ok(params);
	}

	public static function parseWhereBounds(pr:Parser):Result<Array<WhereBound>, ParseError> {
		var list:Array<WhereBound> = [];
		if (!pr.eatKind(KWhere)) return Ok(list);
		while (!pr.isAtEnd()) {
			var k = pr.peek().kind;
			if (Parser.kindEq(k, TLBrace) || Parser.kindEq(k, TEq) || Parser.kindEq(k, TSemicolon)) break;
			// Stop if next line starts a new top-level decl
			if (pr.peek().lineBreakBefore && ParserDecl.isTopDeclStart(k)) break;
			var tStart = pr.peek().span;
			var targetRes = parseTypeExpr(pr);
			var target:TypeExpr = TyNamed([], [], pr.eofSpan);
			var _pe20:Null<ParseError> = null;
			switch (targetRes) {
				case Ok(t): target = t;
				case Err(e): _pe20 = e;
			}
			if (_pe20 != null) return Err(_pe20);
			// Allow predicate-style where bounds like `allFields<R>(Codec)`
			var bounds:Array<TypeExpr> = [];
			if (!pr.peek().lineBreakBefore && Parser.kindEq(pr.peek().kind, TLParen)) {
				var isAllFields = switch (target) {
					case TyNamed(p, a, _) if (p.length == 1 && p[0] == "allFields" && a.length == 1): true;
					default: false;
				};
				if (isAllFields) {
					pr.advance();
					while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRParen)) {
						var _peAf:Null<ParseError> = null;
						switch (parseTypeExpr(pr)) {
							case Ok(b): bounds.push(b);
							case Err(e): _peAf = e;
						}
						if (_peAf != null) return Err(_peAf);
						if (!pr.eatKind(TComma)) break;
					}
					var _peRp:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "expected ')' after allFields bound"));
					if (_peRp != null) return Err(_peRp);
				} else {
					return pr.fail("Unexpected '(' in where bound; expected 'allFields<T>(Bound...)' or ':' after bound target", pr.peek().span);
				}
			}
			if (pr.eatKind(TColon)) {
				var _pe21:Null<ParseError> = null;
				switch (parseTypeExpr(pr)) {
					case Ok(b): bounds.push(b);
					case Err(e): _pe21 = e;
				}
				if (_pe21 != null) return Err(_pe21);
				while (pr.eatKind(TPlus)) {
					var _pe22:Null<ParseError> = null;
					switch (parseTypeExpr(pr)) {
						case Ok(b): bounds.push(b);
						case Err(e): _pe22 = e;
					}
					if (_pe22 != null) return Err(_pe22);
				}
			}
			list.push({target: target, bounds: bounds, span: pr.spanFrom(tStart, pr.prev().span)});
			if (!pr.eatKind(TComma)) break;
		}
		return Ok(list);
	}

	public static function parseTypeExpr(pr:Parser):Result<TypeExpr, ParseError> {
		var de = pr.enterDepth(pr.peek().span);
		if (de != null) return Err(de);
		var res = parseTypeExprInner(pr);
		pr.leaveDepth();
		return res;
	}

	public static function parseTypeExprInner(pr:Parser):Result<TypeExpr, ParseError> {
		var leftRes = parseTypeAtom(pr);
		var left:TypeExpr = TyNamed([], [], pr.eofSpan);
		var _pe138:Null<ParseError> = null;
		switch (leftRes) {
			case Ok(t): left = t;
			case Err(e): _pe138 = e;
		}
		if (_pe138 != null) return Err(_pe138);
		// Union `A | B`, record merge `A + { ... }`, record minus `A - { k1, k2 }`
		while (true) {
			if (pr.eatKind(TPipe)) {
				var _pe139:Null<ParseError> = null;
				var _rt139:Null<TypeExpr> = null;
				switch (parseTypeAtom(pr)) {
					case Ok(right): _rt139 = right;
					case Err(e): _pe139 = e;
				}
				if (_pe139 != null) return Err(_pe139);
				if (_rt139 != null) left = TyUnion(left, _rt139, pr.spanFrom(typeSpan(left), pr.prev().span));
			} else if (Parser.kindEq(pr.peek().kind, TMinus) && Parser.kindEq(pr.peekAt(1).kind, TLBrace)) {
				pr.advance(); // -
				pr.advance(); // {
				var keys:Array<String> = [];
				while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
					var _pe140:Null<ParseError> = null;
					switch (pr.expectIdent("excluded field name")) {
						case Ok(id): keys.push(id.name);
						case Err(e): _pe140 = e;
					}
					if (_pe140 != null) return Err(_pe140);
					pr.skipSeps();
				}
				var _perr51:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
				if (_perr51 != null) return Err(_perr51);
				left = TyMinus(left, keys, pr.spanFrom(typeSpan(left), pr.prev().span));
			} else if (Parser.kindEq(pr.peek().kind, TMinus) && Parser.extractStringVal(pr.peekAt(1)) != null) {
				pr.advance(); // -
				var strTok = pr.advance();
				var strVal = Parser.extractStringVal(strTok);
				left = TyMinus(left, [strVal != null ? strVal : strTok.lexeme], pr.spanFrom(typeSpan(left), pr.prev().span));
			} else if (Parser.kindEq(pr.peek().kind, TMinus) && Parser.kindEq(pr.peekAt(1).kind, TLBracket)) {
				pr.advance(); // -
				pr.advance(); // [
				var minusKeys:Array<String> = [];
				while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBracket)) {
					var mv = Parser.extractStringVal(pr.peek());
					if (mv != null) {
						minusKeys.push(mv);
						pr.advance();
					} else {
						return pr.fail("Expected string literal key in type minus list, found '" + pr.peek().lexeme + "'", pr.peek().span);
					}
					if (!pr.eatKind(TComma)) break;
				}
				var _perr51b:Null<ParseError> = pr.errOf(pr.expectKind(TRBracket, "']'"));
				if (_perr51b != null) return Err(_perr51b);
				left = TyMinus(left, minusKeys, pr.spanFrom(typeSpan(left), pr.prev().span));
			} else if (Parser.kindEq(pr.peek().kind, TPlus)) {
				pr.advance(); // +
				var _pe141:Null<ParseError> = null;
				var rhsRes = if (Parser.kindEq(pr.peek().kind, TLBrace)) parseTypeRecord(pr) else parseTypeAtom(pr);
				switch (rhsRes) {
					case Ok(rhs):
						left = TyPlus(left, rhs, pr.spanFrom(typeSpan(left), pr.prev().span));
					case Err(e): _pe141 = e;
				}
				if (_pe141 != null) return Err(_pe141);
			} else {
				break;
			}
		}
		return Ok(left);
	}

	public static function parseTypeIf(pr:Parser):Result<TypeExpr, ParseError> {
		var start = pr.advance().span; // if
		var saved = pr.noStructLit;
		pr.noStructLit = true;
		var cond:Expr = EBool(false, pr.eofSpan);
		var _peCond:Null<ParseError> = null;
		switch (ParserExpr.parseExpr(pr)) {
			case Ok(c): cond = c;
			case Err(e): _peCond = e;
		}
		pr.noStructLit = saved;
		if (_peCond != null) return Err(_peCond);
		var _perrLb:Null<ParseError> = pr.errOf(pr.expectKind(TLBrace, "'{'"));
		if (_perrLb != null) return Err(_perrLb);
		var thenTy:TypeExpr = TyNamed([], [], pr.eofSpan);
		var _peThen:Null<ParseError> = null;
		switch (parseTypeExpr(pr)) {
			case Ok(tt): thenTy = tt;
			case Err(e): _peThen = e;
		}
		if (_peThen != null) return Err(_peThen);
		var _perrRb:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
		if (_perrRb != null) return Err(_perrRb);
		var elseTy:Null<TypeExpr> = null;
		if (pr.eatKind(KElse)) {
			if (Parser.kindEq(pr.peek().kind, KIf)) {
				var _peElIf:Null<ParseError> = null;
				switch (parseTypeIf(pr)) {
					case Ok(ei): elseTy = ei;
					case Err(e): _peElIf = e;
				}
				if (_peElIf != null) return Err(_peElIf);
			} else {
				var _perrElb:Null<ParseError> = pr.errOf(pr.expectKind(TLBrace, "'{'"));
				if (_perrElb != null) return Err(_perrElb);
				var _peElse:Null<ParseError> = null;
				switch (parseTypeExpr(pr)) {
					case Ok(et): elseTy = et;
					case Err(e): _peElse = e;
				}
				if (_peElse != null) return Err(_peElse);
				var _perrErb:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
				if (_perrErb != null) return Err(_perrErb);
			}
		}
		return Ok(TyIf(cond, thenTy, elseTy, pr.spanFrom(start, pr.prev().span)));
	}

	public static function typeSpan(t:TypeExpr):Span {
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
			case TyIf(_, _, _, sp): sp;
			case TySelf(sp): sp;
			case TyUnit(sp): sp;
		};
	}

	public static function parseTypeAtom(pr:Parser):Result<TypeExpr, ParseError> {
		var t = pr.peek();
		var start = t.span;

		// Type match expression: `match X { pat => body, ... }`
		if (Parser.kindEq(t.kind, KMatch)) {
			pr.advance();
			var savedNSL = pr.noStructLit;
			pr.noStructLit = true;
			var scTy:TypeExpr = TyNamed([], [], pr.eofSpan);
			var _peSc:Null<ParseError> = null;
			switch (parseTypeExpr(pr)) {
				case Ok(st): scTy = st;
				case Err(e): _peSc = e;
			}
			pr.noStructLit = savedNSL;
			if (_peSc != null) return Err(_peSc);
			var _perrLb:Null<ParseError> = pr.errOf(pr.expectKind(TLBrace, "'{'"));
			if (_perrLb != null) return Err(_perrLb);
			var arms:Array<TypeMatchArm> = [];
			while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
				pr.skipSeps();
				if (Parser.kindEq(pr.peek().kind, TRBrace)) break;
				var aStart = pr.peek().span;
				var patTy:TypeExpr = TyNamed([], [], pr.eofSpan);
				var _pePat:Null<ParseError> = null;
				switch (parseTypeExpr(pr)) {
					case Ok(pt): patTy = pt;
					case Err(e): _pePat = e;
				}
				if (_pePat != null) return Err(_pePat);
				var _perrArr:Null<ParseError> = pr.errOf(pr.expectKind(TFatArrow, "'=>'"));
				if (_perrArr != null) return Err(_perrArr);
				var bodyTy:TypeExpr = TyNamed([], [], pr.eofSpan);
				var _peBody:Null<ParseError> = null;
				switch (parseTypeExpr(pr)) {
					case Ok(bt): bodyTy = bt;
					case Err(e): _peBody = e;
				}
				if (_peBody != null) return Err(_peBody);
				arms.push({pattern: patTy, body: bodyTy, span: pr.spanFrom(aStart, pr.prev().span)});
				pr.skipSeps();
			}
			var _perrRb:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
			if (_perrRb != null) return Err(_perrRb);
			return Ok(TyMatch(scTy, arms, pr.spanFrom(start, pr.prev().span)));
		}

		// Type if expression: `if cond { T } else { U }`
		if (Parser.kindEq(t.kind, KIf)) {
			return parseTypeIf(pr);
		}

		if (pr.eatKind(KInout)) {
			var _rk3:Null<TypeExpr> = null;
			var _re3:Null<ParseError> = null;
			switch (parseTypeAtom(pr)) {
				case Ok(inner): _rk3 = inner;
				case Err(e): _re3 = e;
			}
			if (_re3 != null) return Err(_re3);
			if (_rk3 != null) return Ok(TyInout(_rk3, pr.spanFrom(start, pr.prev().span)));
		}
		if (pr.eatKind(KDyn)) {
			var _rk4:Null<TypeExpr> = null;
			var _re4:Null<ParseError> = null;
			switch (parseTypeAtom(pr)) {
				case Ok(iface): _rk4 = iface;
				case Err(e): _re4 = e;
			}
			if (_re4 != null) return Err(_re4);
			if (_rk4 != null) return Ok(TyDyn(_rk4, pr.spanFrom(start, pr.prev().span)));
		}
		if (pr.eatKind(KSelfType)) {
			if (!Parser.kindEq(pr.peek().kind, TDot)) {
				return Ok(TySelf(start));
			}
			var selfPath = ["Self"];
			while (pr.eatKind(TDot)) {
				var _pe142:Null<ParseError> = null;
				switch (pr.expectIdent("associated type segment")) {
					case Ok(id): selfPath.push(id.name);
					case Err(e): _pe142 = e;
				}
				if (_pe142 != null) return Err(_pe142);
			}
			return Ok(TyNamed(selfPath, [], pr.spanFrom(start, pr.prev().span)));
		}
		if (Parser.extractStringVal(t) != null) {
			var tok = pr.advance();
			var strVal = Parser.extractStringVal(tok);
			return Ok(TyLiteral(strVal != null ? strVal : tok.lexeme, tok.span));
		}
		if (Parser.kindEq(t.kind, KFlow) && Parser.kindEq(pr.peekAt(1).kind, KFn)) {
			pr.advance();
			return parseFnType(pr, true, start);
		}
		if (Parser.kindEq(t.kind, KFn)) {
			return parseFnType(pr, false, start);
		}
		if (pr.eatKind(TLParen)) {
			if (pr.eatKind(TRParen)) {
				return Ok(TyUnit(pr.spanFrom(start, pr.prev().span)));
			}
			var items:Array<TypeExpr> = [];
			while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRParen)) {
				var _pe143:Null<ParseError> = null;
				switch (parseTypeExpr(pr)) {
					case Ok(it): items.push(it);
					case Err(e): _pe143 = e;
				}
				if (_pe143 != null) return Err(_pe143);
				if (!pr.eatKind(TComma)) break;
			}
			var _perr54:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
			if (_perr54 != null) return Err(_perr54);
			if (pr.eatKind(TArrow)) {
				var _rk5:Null<TypeExpr> = null;
				var _re5:Null<ParseError> = null;
				switch (parseTypeExpr(pr)) {
					case Ok(rt): _rk5 = TyFn(items, rt, false, pr.spanFrom(start, pr.prev().span));
					case Err(e): _re5 = e;
				}
				if (_re5 != null) return Err(_re5);
				if (_rk5 != null) return Ok(_rk5);
			}
			if (items.length == 1) return Ok(items[0]);
			return Ok(TyTuple(items, pr.spanFrom(start, pr.prev().span)));
		}
		if (Parser.kindEq(t.kind, TLBrace)) {
			return parseTypeRecord(pr);
		}
		if (Parser.kindEq(t.kind, TLBracket)) {
			pr.advance();
			if (pr.eatKind(TRBracket)) {
				return Ok(TyArrayLit([], pr.spanFrom(start, pr.prev().span)));
			}
			var arrItems:Array<TypeExpr> = [];
			var firstRes = parseTypeExpr(pr);
			var _rk6:Null<TypeExpr> = null;
			var _re6:Null<ParseError> = null;
			switch (firstRes) {
				case Ok(it): arrItems.push(it);
				case Err(e): _re6 = e;
			}
			if (_re6 != null) return Err(_re6);
			if (pr.eatKind(TComma)) {
				while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBracket)) {
					var _peArr:Null<ParseError> = null;
					switch (parseTypeExpr(pr)) {
						case Ok(it2): arrItems.push(it2);
						case Err(e): _peArr = e;
					}
					if (_peArr != null) return Err(_peArr);
					if (!pr.eatKind(TComma)) break;
				}
				var _perr55a:Null<ParseError> = pr.errOf(pr.expectKind(TRBracket, "']'"));
				if (_perr55a != null) return Err(_perr55a);
				return Ok(TyArrayLit(arrItems, pr.spanFrom(start, pr.prev().span)));
			}
			var _perr55:Null<ParseError> = pr.errOf(pr.expectKind(TRBracket, "']'"));
			if (_perr55 != null) return Err(_perr55);
			_rk6 = TyNamed(["Array"], [arrItems[0]], pr.spanFrom(start, pr.prev().span));
			if (_rk6 != null) return Ok(_rk6);
		}

		// Named type path `Foo.Bar<A, B>` or type function call `record(...)`
		var path:Array<String> = [];
		var name = pr.getNameLike(t);
		if (name == null) {
			return pr.fail("Expected type expression, found '" + t.lexeme + "'", t.span);
		}
		pr.advance();
		path.push(name);
		while (pr.eatKind(TDot)) {
			var _pe144:Null<ParseError> = null;
			switch (pr.expectIdent("type path segment")) {
				case Ok(id): path.push(id.name);
				case Err(e): _pe144 = e;
			}
			if (_pe144 != null) return Err(_pe144);
		}
		if (Parser.kindEq(pr.peek().kind, TLParen)) {
			// Type function call such as renameKeys(R, CamelCase) or unionOf([literal("GET"), ...])
			pr.advance(); // (
			var callArgs:Array<TypeExpr> = [];
			while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRParen)) {
				var aStart = pr.peek().span;
				var argTy:TypeExpr = TyNamed([], [], pr.eofSpan);
				var _peArg:Null<ParseError> = null;
				switch (parseTypeExpr(pr)) {
					case Ok(at): argTy = at;
					case Err(e): _peArg = e;
				}
				if (_peArg != null) return Err(_peArg);
				// Support method-call chains on type args like `fields(R).map(fn(f) -> ...)`
				while (pr.eatKind(TDot)) {
					var mName = "";
					var _peMn:Null<ParseError> = null;
					switch (pr.expectIdent("method name in type call")) {
						case Ok(id): mName = id.name;
						case Err(e): _peMn = e;
					}
					if (_peMn != null) return Err(_peMn);
					var mArgs:Array<TypeExpr> = [argTy];
					if (pr.eatKind(TLParen)) {
						while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRParen)) {
							var _peMa:Null<ParseError> = null;
							if (Parser.kindEq(pr.peek().kind, KFn)) {
								var fnStart = pr.advance().span; // fn
								var fnParams:Array<TypeExpr> = [];
								var _perrFp:Null<ParseError> = pr.errOf(pr.expectKind(TLParen, "'('"));
								if (_perrFp != null) return Err(_perrFp);
								while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRParen)) {
									var _peP:Null<ParseError> = null;
									switch (parseTypeExpr(pr)) {
										case Ok(pt): fnParams.push(pt);
										case Err(e): _peP = e;
									}
									if (_peP != null) return Err(_peP);
									if (!pr.eatKind(TComma)) break;
								}
								var _perrFpr:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
								if (_perrFpr != null) return Err(_perrFpr);
								var _perrFa:Null<ParseError> = pr.errOf(pr.expectKind(TArrow, "'->'"));
								if (_perrFa != null) return Err(_perrFa);
								var fnBodyTy:TypeExpr = TyNamed([], [], pr.eofSpan);
								var _peFb:Null<ParseError> = null;
								switch (parseTypeExpr(pr)) {
									case Ok(bt): fnBodyTy = bt;
									case Err(e): _peFb = e;
								}
								if (_peFb != null) return Err(_peFb);
								if (Parser.kindEq(pr.peek().kind, TLBrace)) {
									var _peRec:Null<ParseError> = null;
									switch (parseTypeRecord(pr)) {
										case Ok(rec): fnBodyTy = TyPlus(fnBodyTy, rec, pr.spanFrom(typeSpan(fnBodyTy), pr.prev().span));
										case Err(e): _peRec = e;
									}
									if (_peRec != null) return Err(_peRec);
								}
								mArgs.push(TyFn(fnParams, fnBodyTy, false, pr.spanFrom(fnStart, pr.prev().span)));
							} else {
								switch (parseTypeExpr(pr)) {
									case Ok(mt): mArgs.push(mt);
									case Err(_):
										switch (ParserExpr.parseExpr(pr)) {
											case Ok(ex): mArgs.push(TyLiteral(AstPrinter.printExpr(ex), ParserExpr.exprSpan(ex)));
											case Err(e2): _peMa = e2;
										}
								}
							}
							if (_peMa != null) return Err(_peMa);
							if (!pr.eatKind(TComma)) break;
						}
						var _perrMr:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
						if (_perrMr != null) return Err(_perrMr);
					}
					argTy = TyCall(mName, mArgs, pr.spanFrom(aStart, pr.prev().span));
				}
				// Support `From -> To` arrow arg used by `mapFieldTypes(R, From -> To)`
				if (pr.eatKind(TArrow)) {
					var rhsTy:TypeExpr = TyNamed([], [], pr.eofSpan);
					var _peRhs:Null<ParseError> = null;
					switch (parseTypeExpr(pr)) {
						case Ok(rt): rhsTy = rt;
						case Err(e): _peRhs = e;
					}
					if (_peRhs != null) return Err(_peRhs);
					argTy = TyFn([argTy], rhsTy, false, pr.spanFrom(aStart, pr.prev().span));
				}
				callArgs.push(argTy);
				if (!pr.eatKind(TComma)) break;
			}
			var _perrCr:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
			if (_perrCr != null) return Err(_perrCr);
			return Ok(TyCall(path.join("."), callArgs, pr.spanFrom(start, pr.prev().span)));
		}
		var args:Array<TypeExpr> = [];
		if (pr.eatKind(TLt)) {
			while (!pr.isAtEnd() && !pr.isTypeGt()) {
				var _pe145:Null<ParseError> = null;
				switch (parseTypeExpr(pr)) {
					case Ok(a): args.push(a);
					case Err(e): _pe145 = e;
				}
				if (_pe145 != null) return Err(_pe145);
				if (!pr.eatKind(TComma)) break;
			}
			var _perr56:Null<ParseError> = pr.errOf(pr.expectTypeGt());
			if (_perr56 != null) return Err(_perr56);
		}
		// Optional type index `R[K]`
		var hasTypeIndex = false;
		while (!pr.peek().lineBreakBefore && pr.eatKind(TLBracket)) {
			hasTypeIndex = true;
			var bDepth = 1;
			while (!pr.isAtEnd() && bDepth > 0) {
				if (pr.eatKind(TLBracket)) bDepth++;
				else if (pr.eatKind(TRBracket)) bDepth--;
				else pr.advance();
			}
		}
		if (hasTypeIndex) {
			return Ok(TyNamed(["__index"], [TyNamed(path, args, pr.spanFrom(start, pr.prev().span))], pr.spanFrom(start, pr.prev().span)));
		}
		// Optional trailing `?` nullable shorthand
		if (pr.eatKind(TQuestion)) {
			return Ok(TyNamed(["Option"], [TyNamed(path, args, pr.spanFrom(start, pr.prev().span))], pr.spanFrom(start, pr.prev().span)));
		}
		return Ok(TyNamed(path, args, pr.spanFrom(start, pr.prev().span)));
	}

	public static function parseFnType(pr:Parser, isFlow:Bool, start:Span):Result<TypeExpr, ParseError> {
		pr.advance(); // fn
		var _perr57:Null<ParseError> = pr.errOf(pr.expectKind(TLParen, "'('"));
		if (_perr57 != null) return Err(_perr57);
		var params:Array<TypeExpr> = [];
		while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRParen)) {
			if (pr.eatKind(KInout) || pr.eatKind(KMut)) {}
			if (pr.getNameLike(pr.peek()) != null && Parser.kindEq(pr.peekAt(1).kind, TColon)) {
				pr.advance();
				pr.advance();
			}
			var _pe146:Null<ParseError> = null;
			switch (parseTypeExpr(pr)) {
				case Ok(pt): params.push(pt);
				case Err(e): _pe146 = e;
			}
			if (_pe146 != null) return Err(_pe146);
			if (!pr.eatKind(TComma)) break;
		}
		var _perr58:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
		if (_perr58 != null) return Err(_perr58);
		var ret:TypeExpr = TyUnit(pr.prev().span);
		if (pr.eatKind(TArrow)) {
			var _pe147:Null<ParseError> = null;
			switch (parseTypeExpr(pr)) {
				case Ok(rt): ret = rt;
				case Err(e): _pe147 = e;
			}
			if (_pe147 != null) return Err(_pe147);
		}
		return Ok(TyFn(params, ret, isFlow, pr.spanFrom(start, pr.prev().span)));
	}

	public static function parseTypeRecord(pr:Parser):Result<TypeExpr, ParseError> {
		var start = pr.advance().span; // {
		var fields:Array<FieldDecl> = [];
		var order = 0;
		while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
			pr.skipSeps();
			if (Parser.kindEq(pr.peek().kind, TRBrace)) break;
			// Handle computed type key `{ [By.name]: By }`
			if (pr.eatKind(TLBracket)) {
				var depth = 1;
				var keyParts:Array<String> = [];
				while (!pr.isAtEnd() && depth > 0) {
					if (pr.eatKind(TLBracket)) depth++;
					else if (pr.eatKind(TRBracket)) depth--;
					else {
						keyParts.push(pr.advance().lexeme);
					}
				}
				var _perr59:Null<ParseError> = pr.errOf(pr.expectKind(TColon, "':'"));
				if (_perr59 != null) return Err(_perr59);
				var _pe148:Null<ParseError> = null;
				var _ty148:Null<TypeExpr> = null;
				switch (parseTypeExpr(pr)) {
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
						span: pr.spanFrom(start, pr.prev().span)
					});
					order++;
				}
			} else {
				var _pe149:Null<ParseError> = null;
				switch (ParserDecl.parseFieldDecl(pr, VPrivate, [], order)) {
					case Ok(fd):
						fields.push(fd);
						order++;
					case Err(e): _pe149 = e;
				}
				if (_pe149 != null) return Err(_pe149);
			}
			pr.skipSeps();
		}
		var _perr60:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
		if (_perr60 != null) return Err(_perr60);
		return Ok(TyRecord(fields, pr.spanFrom(start, pr.prev().span)));
	}
}
