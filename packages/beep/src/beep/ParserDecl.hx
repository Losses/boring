package beep;

import std.Result;
import beep.Ast;
import beep.Lexer.Token;
import beep.Lexer.TokenKind;
import beep.Parser;
import beep.ParserTypes;
import beep.ParserExpr;

/**
 * Top-level declaration parsing helpers (modules, functions, records, enums, interfaces, islands, graphs, host/plugin declarations) for Beep.
 */
class ParserDecl {
	public static function parseModule(pr:Parser):Result<ModuleDecl, ParseError> {
		var startSpan = pr.peek().span;
		var modName:Null<Array<String>> = null;
		var imports:Array<ImportDecl> = [];
		var decls:Array<TopDecl> = [];

		if (pr.eatKind(KModule)) {
			var _pe0:Null<ParseError> = null;
			switch (pr.parseDottedPath()) {
				case Ok(p): modName = p;
				case Err(e): _pe0 = e;
			}
			if (_pe0 != null) return Err(_pe0);
			pr.eatStmtSep();
		}

		while (!pr.isAtEnd()) {
			pr.eatStmtSep();
			if (pr.isAtEnd()) break;

			// Peek for `import` or `pub import`
			if (Parser.kindEq(pr.peek().kind, KImport)) {
				var _pe1:Null<ParseError> = null;
				switch (parseImport(pr, VPrivate)) {
					case Ok(imp):
						imports.push(imp);
					case Err(e): _pe1 = e;
				}
				if (_pe1 != null) {
					pr.recordDiagnostic(_pe1);
					pr.syncTopLevel();
				}
				continue;
			}
			if (Parser.kindEq(pr.peek().kind, KPub) && Parser.kindEq(pr.peekAt(1).kind, KImport)) {
				pr.advance();
				var _pe2:Null<ParseError> = null;
				switch (parseImport(pr, VPublic)) {
					case Ok(imp):
						imports.push(imp);
					case Err(e): _pe2 = e;
				}
				if (_pe2 != null) {
					pr.recordDiagnostic(_pe2);
					pr.syncTopLevel();
				}
				continue;
			}

			var _pe3:Null<ParseError> = null;
			switch (parseTopDecl(pr)) {
				case Ok(d): decls.push(d);
				case Err(e): _pe3 = e;
			}
			if (_pe3 != null) {
				pr.recordDiagnostic(_pe3);
				pr.syncTopLevel();
			}
		}

		if (pr.diagnostics.length > 0) return Err(pr.diagnostics[0]);

		return Ok({
			name: modName,
			imports: imports,
			decls: decls,
			span: pr.spanFrom(startSpan, pr.prev().span)
		});
	}

	public static function parseImport(pr:Parser, vis:Visibility):Result<ImportDecl, ParseError> {
		var start = pr.advance().span; // import
		var path:Array<String> = [];
		var _pe4:Null<ParseError> = null;
		switch (pr.parseDottedPath()) {
			case Ok(p): path = p;
			case Err(e): _pe4 = e;
		}
		if (_pe4 != null) return Err(_pe4);
		var symbols:Null<Array<ImportSymbol>> = null;
		var alias:Null<String> = null;

		if (pr.eatKind(TLBrace)) {
			symbols = [];
			while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
				var sym = pr.expectIdent("imported symbol");
				var symName = "";
				var symSpan = pr.peek().span;
				var _pe5:Null<ParseError> = null;
				switch (sym) {
					case Ok(id):
						symName = id.name;
						symSpan = id.span;
					case Err(e): _pe5 = e;
				}
				if (_pe5 != null) return Err(_pe5);
				var symAlias:Null<String> = null;
				if (pr.eatKind(KAs)) {
					var _pe6:Null<ParseError> = null;
					switch (pr.expectIdent("alias")) {
						case Ok(al): symAlias = al.name;
						case Err(e): _pe6 = e;
					}
					if (_pe6 != null) return Err(_pe6);
				}
				symbols.push({name: symName, alias: symAlias, span: symSpan});
				if (!pr.eatKind(TComma)) break;
			}
			var _perr0:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
			if (_perr0 != null) return Err(_perr0);
		} else if (pr.eatKind(KAs)) {
			var _pe7:Null<ParseError> = null;
			switch (pr.expectIdent("import alias")) {
				case Ok(al): alias = al.name;
				case Err(e): _pe7 = e;
			}
			if (_pe7 != null) return Err(_pe7);
		}
		pr.eatStmtSep();
		return Ok({
			vis: vis,
			path: path,
			symbols: symbols,
			alias: alias,
			span: pr.spanFrom(start, pr.prev().span)
		});
	}

	public static function parseAttrs(pr:Parser):Result<Array<Attr>, ParseError> {
		var attrs:Array<Attr> = [];
		while (Parser.kindEq(pr.peek().kind, TAt) || Parser.kindEq(pr.peek().kind, TAtColon)) {
			var startTok = pr.advance();
			var isColonMeta = Parser.kindEq(startTok.kind, TAtColon);
			var nameRes = pr.expectIdent("attribute name");
			var name = "";
			var _pe8:Null<ParseError> = null;
			switch (nameRes) {
				case Ok(id): name = id.name;
				case Err(e): _pe8 = e;
			}
			if (_pe8 != null) return Err(_pe8);
			var args:Array<Expr> = [];
			if (pr.eatKind(TLParen)) {
				while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRParen)) {
					var argExprRes = parseAttrArg(pr);
					var _pe9:Null<ParseError> = null;
					switch (argExprRes) {
						case Ok(e): args.push(e);
						case Err(err): _pe9 = err;
					}
					if (_pe9 != null) return Err(_pe9);
					// Structured multi-word attribute clauses like `@host(expand K as "where_%(K)")`
					if (pr.matchIdentWord("expand") || (args.length > 0 && (switch (args[args.length - 1]) { case EIdent("expand", _): true; default: false; }))) {
						if (pr.getNameLike(pr.peek()) != null) {
							var keyTok = pr.advance();
							args.push(EIdent(keyTok.lexeme, keyTok.span));
						} else if (!Parser.kindEq(pr.peek().kind, TComma) && !Parser.kindEq(pr.peek().kind, TRParen)) {
							return pr.fail("Expected identifier after 'expand' in attribute, found '" + pr.peek().lexeme + "'", pr.peek().span);
						}
						if (pr.eatKind(KAs)) {
							var tmplRes = ParserExpr.parseExpr(pr);
							var _peAttrAs:Null<ParseError> = null;
							switch (tmplRes) {
								case Ok(te): args.push(te);
								case Err(e): _peAttrAs = e;
							}
							if (_peAttrAs != null) return Err(_peAttrAs);
						}
					}
					if (!Parser.kindEq(pr.peek().kind, TComma) && !Parser.kindEq(pr.peek().kind, TRParen)) {
						return pr.fail("Unexpected token '" + pr.peek().lexeme + "' in attribute argument list", pr.peek().span);
					}
					if (!pr.eatKind(TComma)) break;
				}
				var _perr1:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
				if (_perr1 != null) return Err(_perr1);
			}
			attrs.push({
				name: name,
				isColonMeta: isColonMeta,
				args: args,
				span: pr.spanFrom(startTok.span, pr.prev().span)
			});
		}
		return Ok(attrs);
	}

	public static function parseAttrArg(pr:Parser):Result<Expr, ParseError> {
		// Support `key: value` inside @codec(unknown: reject)
		var name = pr.getNameLike(pr.peek());
		if (name != null && Parser.kindEq(pr.peekAt(1).kind, TColon)) {
			var kTok = pr.advance();
			pr.advance(); // :
			var vRes = ParserExpr.parseExpr(pr);
			var _rk0:Null<Expr> = null;
			var _re0:Null<ParseError> = null;
			switch (vRes) {
				case Ok(v): _rk0 = EBinary(OpEq, EIdent(name, kTok.span), v, pr.spanFrom(kTok.span, pr.prev().span));
				case Err(e): _re0 = e;
			}
			if (_re0 != null) return Err(_re0);
			if (_rk0 != null) return Ok(_rk0);
		}
		return ParserExpr.parseExpr(pr);
	}

	public static function parseVisibility(pr:Parser):Visibility {
		if (pr.eatKind(KPub)) {
			// Handle optional pub(pkg)
			if (Parser.kindEq(pr.peek().kind, TLParen)) {
				pr.advance();
				while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRParen)) pr.advance();
				pr.eatKind(TRParen);
				return VPackage;
			}
			return VPublic;
		}
		if (pr.eatKind(KPrivate)) return VPrivate;
		return VPrivate;
	}

	public static function parseTopDecl(pr:Parser):Result<TopDecl, ParseError> {
		var attrs:Array<Attr> = [];
		var _pe10:Null<ParseError> = null;
		switch (parseAttrs(pr)) {
			case Ok(a): attrs = a;
			case Err(e): _pe10 = e;
		}
		if (_pe10 != null) return Err(_pe10);
		var vis = parseVisibility(pr);

		// Check modifiers before fn: pure, reads, writes, flow, async
		var k = pr.peek().kind;
		if (Parser.kindEq(k, KExtern)) {
			return parseExternDecl(pr, vis, attrs);
		}
		if (Parser.kindEq(k, KPure) || Parser.kindEq(k, KReads) || Parser.kindEq(k, KWrites) || Parser.kindEq(k, KFlow) || Parser.kindEq(k, KAsync) || Parser.kindEq(k, KFn)) {
			var _rk1:Null<TopDecl> = null;
			var _re1:Null<ParseError> = null;
			switch (parseFnDecl(pr, vis, attrs, false)) {
				case Ok(f): _rk1 = DFn(f);
				case Err(e): _re1 = e;
			}
			if (_re1 != null) return Err(_re1);
			if (_rk1 != null) return Ok(_rk1);
		}
		if (Parser.kindEq(k, KRecord)) return parseRecordDecl(pr, vis, attrs);
		if (Parser.kindEq(k, KEnum)) return parseEnumDecl(pr, vis, attrs);
		if (Parser.kindEq(k, KInterface)) return parseInterfaceDecl(pr, vis, attrs, false);
		if (Parser.kindEq(k, KImpl)) return parseImplDecl(pr, attrs);
		if (Parser.kindEq(k, KType)) return parseTypeAliasDecl(pr, vis, attrs);
		if (Parser.kindEq(k, KConst)) {
			var _rk2:Null<TopDecl> = null;
			var _re2:Null<ParseError> = null;
			switch (parseConstDecl(pr, vis, attrs)) {
				case Ok(c): _rk2 = DConst(c);
				case Err(e): _re2 = e;
			}
			if (_re2 != null) return Err(_re2);
			if (_rk2 != null) return Ok(_rk2);
		}
		if (Parser.kindEq(k, KLet)) return parseTopLetDecl(pr, vis);
		if (Parser.kindEq(k, KIsland)) return parseIslandDecl(pr, vis, attrs);
		if (Parser.kindEq(k, KGraph)) return parseGraphDecl(pr, vis, attrs);
		if (Parser.kindEq(k, KClass)) return parseHostClassDecl(pr, vis, attrs);
		if (Parser.kindEq(k, KHost)) return parseHostDecl(pr, vis);
		if (Parser.kindEq(k, KFrom)) return parseFromDecl(pr);
		if (Parser.kindEq(k, KBudget)) return parseBudgetDecl(pr, vis);
		if (Parser.kindEq(k, KDomain)) return parseDomainDecl(pr);
		if (Parser.kindEq(k, KSlot)) return parseSlotDecl(pr);
		if (Parser.kindEq(k, KAdapter)) return parseAdapterDecl(pr);
		if (Parser.kindEq(k, KPlugin)) return parsePluginDecl(pr);
		if (Parser.kindEq(k, KLoad)) return parseLoadDecl(pr);
		if (Parser.kindEq(k, KProject)) return parseProjectDecl(pr);

		return pr.fail("Unexpected token at top level: '" + pr.peek().lexeme + "'", pr.peek().span);
	}

	public static function parseExternDecl(pr:Parser, vis:Visibility, attrs:Array<Attr>):Result<TopDecl, ParseError> {
		var start = pr.advance().span; // extern
		var hasInnerVis = Parser.kindEq(pr.peek().kind, KPub) || Parser.kindEq(pr.peek().kind, KPrivate);
		var innerVis = parseVisibility(pr);
		var useVis = hasInnerVis ? innerVis : vis;
		var inner:Null<TopDecl> = null;
		if (Parser.kindEq(pr.peek().kind, KInterface)) {
			var _pe11:Null<ParseError> = null;
			switch (parseInterfaceDecl(pr, useVis, attrs, true)) {
				case Ok(d): inner = d;
				case Err(e): _pe11 = e;
			}
			if (_pe11 != null) return Err(_pe11);
		} else if (Parser.kindEq(pr.peek().kind, KPure) || Parser.kindEq(pr.peek().kind, KReads) || Parser.kindEq(pr.peek().kind, KWrites) || Parser.kindEq(pr.peek().kind, KFlow) || Parser.kindEq(pr.peek().kind, KAsync) || Parser.kindEq(pr.peek().kind, KFn)) {
			var _pe12:Null<ParseError> = null;
			switch (parseFnDecl(pr, useVis, attrs, true)) {
				case Ok(f): inner = DFn(f);
				case Err(e): _pe12 = e;
			}
			if (_pe12 != null) return Err(_pe12);
		} else if (Parser.kindEq(pr.peek().kind, KRecord)) {
			var _pe13:Null<ParseError> = null;
			switch (parseRecordDecl(pr, useVis, attrs)) {
				case Ok(d): inner = d;
				case Err(e): _pe13 = e;
			}
			if (_pe13 != null) return Err(_pe13);
		} else if (Parser.kindEq(pr.peek().kind, KClass)) {
			var _pe14:Null<ParseError> = null;
			switch (parseHostClassDecl(pr, useVis, attrs)) {
				case Ok(d): inner = d;
				case Err(e): _pe14 = e;
			}
			if (_pe14 != null) return Err(_pe14);
		} else if (Parser.kindEq(pr.peek().kind, KType)) {
			var _pe15:Null<ParseError> = null;
			switch (parseTypeAliasDecl(pr, useVis, attrs)) {
				case Ok(d): inner = d;
				case Err(e): _pe15 = e;
			}
			if (_pe15 != null) return Err(_pe15);
		} else {
			return pr.fail("Expected declaration after 'extern', found '" + pr.peek().lexeme + "'", pr.peek().span);
		}
		if (inner == null) return pr.fail("Expected declaration after 'extern'", pr.peek().span);
		return Ok(DExtern({
			vis: useVis,
			attrs: attrs,
			inner: inner,
			span: pr.spanFrom(start, pr.prev().span)
		}));
	}

	public static function isTopDeclStart(k:TokenKind):Bool {
		return switch (k) {
			case KPub | KPrivate | KFn | KRecord | KEnum | KInterface | KImpl | KType | KConst | KIsland | KGraph | KExtern | KClass | KHost | KFrom | KBudget | KDomain | KSlot | KAdapter | KPlugin | KLoad | KProject | KPure | KReads | KWrites | KFlow | KAsync | KLet | TAt | TAtColon: true;
			case TInt(_, _) | TFloat(_, _) | TString(_) | TRawString(_) | TChar(_) | TStringStart(_) | TStringMid(_) | TStringEnd(_) | TInterpStart | TInterpEnd | TIdent(_) | TSpecial(_) | KModule | KImport | KFor | KContract | KInto | KPolicy | KDelay | KDiscard | KWhere | KState | KIn | KOut | KAwait | KCheckpoint | KDefer | KInout | KMut | KDyn | KVar | KElse | KIf | KMatch | KWhile | KLoop | KBreak | KContinue | KReturn | KRace | KIs | KAs | KTrue | KFalse | KSelf | KSelfType | KPanic | TLParen | TRParen | TLBrace | TRBrace | TLBracket | TRBracket | TComma | TSemicolon | TColon | TColonColon | TTurbofish | TDot | TDotDot | TDotDotEq | TQuestion | TQuestionQuestion | TArrow | TFatArrow | TLeftArrow | TBidiArrow | TPipeOp | TPlus | TMinus | TStar | TSlash | TPercent | TPlusEq | TMinusEq | TStarEq | TSlashEq | TPercentEq | TEq | TEqEq | TNotEq | TLt | TLtEq | TGt | TGtEq | TSpaceship | TAndAnd | TOrOr | TBang | TAmp | TPipe | TCaret | TTilde | TShl | TShr | TUShr | TEof: false;
		};
	}

	public static function parseFnDecl(pr:Parser, vis:Visibility, attrs:Array<Attr>, isExtern:Bool):Result<FnDecl, ParseError> {
		var start = pr.peek().span;
		var effect:Null<EffectKind> = null;
		var isFlow = false;
		while (true) {
			if (pr.eatKind(KPure)) {
				effect = EPure;
			} else if (pr.eatKind(KReads)) {
				effect = EReads;
			} else if (pr.eatKind(KWrites)) {
				effect = EWrites;
			} else if (pr.eatKind(KFlow)) {
				isFlow = true;
			} else if (pr.eatKind(KAsync)) {
				isFlow = true;
			} else {
				break;
			}
		}
		var _perr3:Null<ParseError> = pr.errOf(pr.expectKind(KFn, "'fn'"));
		if (_perr3 != null) return Err(_perr3);
		var nameRes = pr.expectIdent("function name");
		var name = "";
		var _pe23:Null<ParseError> = null;
		switch (nameRes) {
			case Ok(id): name = id.name;
			case Err(e): _pe23 = e;
		}
		if (_pe23 != null) return Err(_pe23);
		var typeParams:Array<GenericParam> = [];
		var _pe24:Null<ParseError> = null;
		switch (ParserTypes.parseTypeParams(pr)) {
			case Ok(tp): typeParams = tp;
			case Err(e): _pe24 = e;
		}
		if (_pe24 != null) return Err(_pe24);
		var params:Array<Param> = [];
		var _pe25:Null<ParseError> = null;
		switch (parseParams(pr)) {
			case Ok(ps): params = ps;
			case Err(e): _pe25 = e;
		}
		if (_pe25 != null) return Err(_pe25);
		// Optional `progress Type` clause on flow functions
		var progressType:Null<TypeExpr> = null;
		if (pr.matchIdentWord("progress")) {
			pr.advance();
			var _peProg:Null<ParseError> = null;
			switch (ParserTypes.parseTypeExpr(pr)) {
				case Ok(pt): progressType = pt;
				case Err(e): _peProg = e;
			}
			if (_peProg != null) return Err(_peProg);
		}
		var retType:Null<TypeExpr> = null;
		if (pr.eatKind(TArrow)) {
			var _pe26:Null<ParseError> = null;
			switch (ParserTypes.parseTypeExpr(pr)) {
				case Ok(rt): retType = rt;
				case Err(e): _pe26 = e;
			}
			if (_pe26 != null) return Err(_pe26);
		}
		var fromParam:Null<String> = null;
		if (pr.eatKind(KFrom)) {
			var _pe27:Null<ParseError> = null;
			switch (pr.expectIdent("from parameter")) {
				case Ok(fp): fromParam = fp.name;
				case Err(e): _pe27 = e;
			}
			if (_pe27 != null) return Err(_pe27);
		}
		// Optional emits(...) clause on functions
		var emitsList:Array<String> = [];
		if (pr.matchIdentWord("emits") && Parser.kindEq(pr.peekAt(1).kind, TLParen)) {
			pr.advance(); // emits
			pr.advance(); // (
			while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRParen)) {
				var _peEm:Null<ParseError> = null;
				switch (pr.expectIdent("emitted port name")) {
					case Ok(id): emitsList.push(id.name);
					case Err(e): _peEm = e;
				}
				if (_peEm != null) return Err(_peEm);
				if (!pr.eatKind(TComma)) break;
			}
			var _perrEm:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
			if (_perrEm != null) return Err(_perrEm);
		}
		var whereBounds:Array<WhereBound> = [];
		var _pe28:Null<ParseError> = null;
		switch (ParserTypes.parseWhereBounds(pr)) {
			case Ok(wb): whereBounds = wb;
			case Err(e): _pe28 = e;
		}
		if (_pe28 != null) return Err(_pe28);
		var body:Null<FnBody> = null;
		if (Parser.kindEq(pr.peek().kind, TLBrace)) {
			var _pe29:Null<ParseError> = null;
			var _bs29:Null<Array<Stmt>> = null;
			switch (ParserExpr.parseBlockStmts(pr)) {
				case Ok(stmts): _bs29 = stmts;
				case Err(e): _pe29 = e;
			}
			if (_pe29 != null) return Err(_pe29);
			if (_bs29 != null) body = FBlock(_bs29);
		} else if (pr.eatKind(TEq)) {
			var _pe30:Null<ParseError> = null;
			switch (ParserExpr.parseExpr(pr)) {
				case Ok(ex): body = FExpr(ex);
				case Err(e): _pe30 = e;
			}
			if (_pe30 != null) return Err(_pe30);
		}
		pr.eatStmtSep();
		return Ok({
			vis: vis,
			attrs: attrs,
			effect: effect,
			isFlow: isFlow,
			isExtern: isExtern,
			name: name,
			typeParams: typeParams,
			params: params,
			progressType: progressType,
			retType: retType,
			fromParam: fromParam,
			emits: emitsList,
			whereBounds: whereBounds,
			body: body,
			span: pr.spanFrom(start, pr.prev().span)
		});
	}

	public static function parseParams(pr:Parser):Result<Array<Param>, ParseError> {
		var params:Array<Param> = [];
		var _perr5:Null<ParseError> = pr.errOf(pr.expectKind(TLParen, "'('"));
		if (_perr5 != null) return Err(_perr5);
		while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRParen)) {
			var pStart = pr.peek().span;
			var isMut = false;
			var isInout = false;
			var isSelf = false;
			if (pr.eatKind(KMut)) isMut = true;
			if (pr.eatKind(KInout)) isInout = true;
			var name = "";
			if (pr.eatKind(KSelf)) {
				isSelf = true;
				name = "self";
			} else {
				var _pe31:Null<ParseError> = null;
				switch (pr.expectIdent("parameter name")) {
					case Ok(id): name = id.name;
					case Err(e): _pe31 = e;
				}
				if (_pe31 != null) return Err(_pe31);
			}
			var ty:Null<TypeExpr> = null;
			if (pr.eatKind(TColon)) {
				var _pe32:Null<ParseError> = null;
				switch (ParserTypes.parseTypeExpr(pr)) {
					case Ok(t): ty = t;
					case Err(e): _pe32 = e;
				}
				if (_pe32 != null) return Err(_pe32);
			}
			var defaultExpr:Null<Expr> = null;
			if (pr.eatKind(TEq)) {
				var _pe33:Null<ParseError> = null;
				switch (ParserExpr.parseExpr(pr)) {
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
				span: pr.spanFrom(pStart, pr.prev().span)
			});
			if (!pr.eatKind(TComma)) break;
		}
		var _perr6:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
		if (_perr6 != null) return Err(_perr6);
		return Ok(params);
	}

	public static function parseRecordDecl(pr:Parser, vis:Visibility, attrs:Array<Attr>):Result<TopDecl, ParseError> {
		var start = pr.advance().span; // record
		var name = "";
		var _pe34:Null<ParseError> = null;
		switch (pr.expectIdent("record name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe34 = e;
		}
		if (_pe34 != null) return Err(_pe34);
		var typeParams:Array<GenericParam> = [];
		var _pe35:Null<ParseError> = null;
		switch (ParserTypes.parseTypeParams(pr)) {
			case Ok(tp): typeParams = tp;
			case Err(e): _pe35 = e;
		}
		if (_pe35 != null) return Err(_pe35);
		var recWhereBounds:Array<WhereBound> = [];
		var _peRecWb:Null<ParseError> = null;
		switch (ParserTypes.parseWhereBounds(pr)) {
			case Ok(wb): recWhereBounds = wb;
			case Err(e): _peRecWb = e;
		}
		if (_peRecWb != null) return Err(_peRecWb);
		var derives:Array<String> = [];
		if (pr.matchIdentWord("derive") && Parser.kindEq(pr.peekAt(1).kind, TLParen)) {
			pr.advance(); // derive
			pr.advance(); // (
			while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRParen)) {
				var _peDrv:Null<ParseError> = null;
				switch (pr.expectIdent("derive trait name")) {
					case Ok(id): derives.push(id.name);
					case Err(e): _peDrv = e;
				}
				if (_peDrv != null) return Err(_peDrv);
				if (!pr.eatKind(TComma)) break;
			}
			var _perrDrv:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
			if (_perrDrv != null) return Err(_perrDrv);
		}
		var fields:Array<FieldDecl> = [];
		var methods:Array<FnDecl> = [];
		if (pr.eatKind(TLBrace)) {
			var order = 0;
			while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
				pr.skipSeps();
				if (Parser.kindEq(pr.peek().kind, TRBrace)) break;
				var fAttrs:Array<Attr> = [];
				var _pe36:Null<ParseError> = null;
				switch (parseAttrs(pr)) {
					case Ok(a): fAttrs = a;
					case Err(e): _pe36 = e;
				}
				if (_pe36 != null) return Err(_pe36);
				var fVis = parseVisibility(pr);
				var fk = pr.peek().kind;
				if (Parser.kindEq(fk, KFn) || Parser.kindEq(fk, KPure) || Parser.kindEq(fk, KReads) || Parser.kindEq(fk, KWrites) || Parser.kindEq(fk, KFlow) || Parser.kindEq(fk, KAsync)) {
					var _pe37:Null<ParseError> = null;
					switch (parseFnDecl(pr, fVis, fAttrs, false)) {
						case Ok(m): methods.push(m);
						case Err(e): _pe37 = e;
					}
					if (_pe37 != null) return Err(_pe37);
				} else {
					var _pe38:Null<ParseError> = null;
					switch (parseFieldDecl(pr, fVis, fAttrs, order)) {
						case Ok(f):
							fields.push(f);
							order++;
						case Err(e): _pe38 = e;
					}
					if (_pe38 != null) return Err(_pe38);
				}
				pr.skipSeps();
			}
			var _perr8:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
			if (_perr8 != null) return Err(_perr8);
		}
		pr.eatStmtSep();
		return Ok(DRecord({
			vis: vis,
			attrs: attrs,
			name: name,
			typeParams: typeParams,
			derives: derives,
			whereBounds: recWhereBounds,
			fields: fields,
			methods: methods,
			span: pr.spanFrom(start, pr.prev().span)
		}));
	}

	public static function parseFieldDecl(pr:Parser, vis:Visibility, attrs:Array<Attr>, order:Int):Result<FieldDecl, ParseError> {
		var fStart = pr.peek().span;
		// Allow optional `var`/`let` prefix in class/record fields
		if (Parser.kindEq(pr.peek().kind, KVar) || Parser.kindEq(pr.peek().kind, KLet)) pr.advance();
		var fName = "";
		var _pe39:Null<ParseError> = null;
		switch (pr.expectIdent("field name")) {
			case Ok(id): fName = id.name;
			case Err(e): _pe39 = e;
		}
		if (_pe39 != null) return Err(_pe39);
		var _perr9:Null<ParseError> = pr.errOf(pr.expectKind(TColon, "':'"));
		if (_perr9 != null) return Err(_perr9);
		var ty:TypeExpr = TyNamed([], [], pr.eofSpan);
		var _pe40:Null<ParseError> = null;
		switch (ParserTypes.parseTypeExpr(pr)) {
			case Ok(t): ty = t;
			case Err(e): _pe40 = e;
		}
		if (_pe40 != null) return Err(_pe40);
		var defaultExpr:Null<Expr> = null;
		if (pr.eatKind(TEq)) {
			var _pe41:Null<ParseError> = null;
			switch (ParserExpr.parseExpr(pr)) {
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
			span: pr.spanFrom(fStart, pr.prev().span)
		});
	}

	public static function parseEnumDecl(pr:Parser, vis:Visibility, attrs:Array<Attr>):Result<TopDecl, ParseError> {
		var start = pr.advance().span; // enum
		var name = "";
		var _pe42:Null<ParseError> = null;
		switch (pr.expectIdent("enum name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe42 = e;
		}
		if (_pe42 != null) return Err(_pe42);
		var typeParams:Array<GenericParam> = [];
		var _pe43:Null<ParseError> = null;
		switch (ParserTypes.parseTypeParams(pr)) {
			case Ok(tp): typeParams = tp;
			case Err(e): _pe43 = e;
		}
		if (_pe43 != null) return Err(_pe43);
		// Optional `tag "field"` clause for internally-tagged enums
		var tagField:Null<String> = null;
		if (pr.matchIdentWord("tag")) {
			pr.advance();
			var tfVal = Parser.extractStringVal(pr.peek());
			if (tfVal == null) {
				return pr.fail("Expected string literal after 'tag', found '" + pr.peek().lexeme + "'", pr.peek().span);
			}
			tagField = tfVal;
			pr.advance();
		}
		var fromRules:Array<EnumFromRule> = [];
		var variants:Array<EnumVariant> = [];
		var methods:Array<FnDecl> = [];
		if (pr.eatKind(TLBrace)) {
			var order = 0;
			while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
				pr.skipSeps();
				if (Parser.kindEq(pr.peek().kind, TRBrace)) break;
				var vAttrs:Array<Attr> = [];
				var _pe44:Null<ParseError> = null;
				switch (parseAttrs(pr)) {
					case Ok(a): vAttrs = a;
					case Err(e): _pe44 = e;
				}
				if (_pe44 != null) return Err(_pe44);
				var vVis = parseVisibility(pr);
				var vk = pr.peek().kind;
				if (Parser.kindEq(vk, KFn) || Parser.kindEq(vk, KPure) || Parser.kindEq(vk, KReads) || Parser.kindEq(vk, KWrites) || Parser.kindEq(vk, KFlow) || Parser.kindEq(vk, KAsync)) {
					var _pe45:Null<ParseError> = null;
					switch (parseFnDecl(pr, vVis, vAttrs, false)) {
						case Ok(m): methods.push(m);
						case Err(e): _pe45 = e;
					}
					if (_pe45 != null) return Err(_pe45);
					continue;
				}
				// Optional `from SourceErr -> Variant` conversion mapping inside enum body
				if (pr.eatKind(KFrom)) {
					var frStart = pr.prev().span;
					var frSrc:TypeExpr = TyNamed([], [], pr.eofSpan);
					var _peFr1:Null<ParseError> = null;
					switch (ParserTypes.parseTypeExpr(pr)) {
						case Ok(t): frSrc = t;
						case Err(e): _peFr1 = e;
					}
					if (_peFr1 != null) return Err(_peFr1);
					var _perr11:Null<ParseError> = pr.errOf(pr.expectKind(TArrow, "'->'"));
					if (_perr11 != null) return Err(_perr11);
					var frVar = "";
					var _peFr2:Null<ParseError> = null;
					switch (pr.expectIdent("enum variant name")) {
						case Ok(id): frVar = id.name;
						case Err(e): _peFr2 = e;
					}
					if (_peFr2 != null) return Err(_peFr2);
					fromRules.push({source: frSrc, variant: frVar, span: pr.spanFrom(frStart, pr.prev().span)});
					pr.skipSeps();
					continue;
				}
				var vStart = pr.peek().span;
				var vName = "";
				var _pe46:Null<ParseError> = null;
				switch (pr.expectIdent("enum variant")) {
					case Ok(id): vName = id.name;
					case Err(e): _pe46 = e;
				}
				if (_pe46 != null) return Err(_pe46);
				// Optional tag string literal before payload: `Ok("ok")(items: ...)`
				var tagValue:Null<String> = null;
				var hasStringTag = Parser.extractStringVal(pr.peekAt(1)) != null;
				if (Parser.kindEq(pr.peek().kind, TLParen) && hasStringTag && Parser.kindEq(pr.peekAt(2).kind, TRParen)) {
					pr.advance(); // (
					tagValue = Parser.extractStringVal(pr.advance());
					pr.advance(); // )
				}
				var payload:EnumVariantPayload = PVUnit;
				if (pr.eatKind(TLParen)) {
					var tys:Array<TypeExpr> = [];
					var namedFields:Array<FieldDecl> = [];
					var isNamed = false;
					var fOrder = 0;
					while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRParen)) {
						if (pr.getNameLike(pr.peek()) != null && Parser.kindEq(pr.peekAt(1).kind, TColon)) {
							isNamed = true;
							var _pe47:Null<ParseError> = null;
							switch (parseFieldDecl(pr, VPrivate, [], fOrder)) {
								case Ok(fd):
									namedFields.push(fd);
									fOrder++;
								case Err(e): _pe47 = e;
							}
							if (_pe47 != null) return Err(_pe47);
						} else {
							var _pe48:Null<ParseError> = null;
							switch (ParserTypes.parseTypeExpr(pr)) {
								case Ok(t): tys.push(t);
								case Err(e): _pe48 = e;
							}
							if (_pe48 != null) return Err(_pe48);
						}
						if (!pr.eatKind(TComma)) break;
					}
					var _perr13:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
					if (_perr13 != null) return Err(_perr13);
					payload = isNamed ? PVNamed(namedFields) : PVTuple(tys);
				} else if (pr.eatKind(TLBrace)) {
					var namedFields:Array<FieldDecl> = [];
					var fOrder = 0;
					while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
						pr.skipSeps();
						if (Parser.kindEq(pr.peek().kind, TRBrace)) break;
						var _pe49:Null<ParseError> = null;
						switch (parseFieldDecl(pr, VPrivate, [], fOrder)) {
							case Ok(fd):
								namedFields.push(fd);
								fOrder++;
							case Err(e): _pe49 = e;
						}
						if (_pe49 != null) return Err(_pe49);
						pr.skipSeps();
					}
					var _perr14:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
					if (_perr14 != null) return Err(_perr14);
					payload = PVNamed(namedFields);
				}
				// Optional discriminant `= expr`
				var discriminant:Null<Expr> = null;
				if (pr.eatKind(TEq)) {
					var _peDisc:Null<ParseError> = null;
					switch (ParserExpr.parseExpr(pr)) {
						case Ok(ex): discriminant = ex;
						case Err(e): _peDisc = e;
					}
					if (_peDisc != null) return Err(_peDisc);
				}
				variants.push({
					attrs: vAttrs,
					name: vName,
					tagValue: tagValue,
					payload: payload,
					discriminant: discriminant,
					declOrder: order,
					span: pr.spanFrom(vStart, pr.prev().span)
				});
				order++;
				pr.skipSeps();
			}
			var _perr16:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
			if (_perr16 != null) return Err(_perr16);
		}
		pr.eatStmtSep();
		return Ok(DEnum({
			vis: vis,
			attrs: attrs,
			isOpen: pr.hasAttrNamed(attrs, "open"),
			name: name,
			typeParams: typeParams,
			tagField: tagField,
			fromRules: fromRules,
			variants: variants,
			methods: methods,
			span: pr.spanFrom(start, pr.prev().span)
		}));
	}

	public static function parseInterfaceDecl(pr:Parser, vis:Visibility, attrs:Array<Attr>, isExtern:Bool):Result<TopDecl, ParseError> {
		var start = pr.advance().span; // interface
		var name = "";
		var _pe50:Null<ParseError> = null;
		switch (pr.expectIdent("interface name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe50 = e;
		}
		if (_pe50 != null) return Err(_pe50);
		var typeParams:Array<GenericParam> = [];
		var _pe51:Null<ParseError> = null;
		switch (ParserTypes.parseTypeParams(pr)) {
			case Ok(tp): typeParams = tp;
			case Err(e): _pe51 = e;
		}
		if (_pe51 != null) return Err(_pe51);
		var superBounds:Array<TypeExpr> = [];
		var hasExtends = pr.matchIdentWord("extends");
		if (hasExtends || pr.eatKind(TColon)) {
			if (hasExtends) pr.advance();
			var _pe52:Null<ParseError> = null;
			switch (ParserTypes.parseTypeExpr(pr)) {
				case Ok(b): superBounds.push(b);
				case Err(e): _pe52 = e;
			}
			if (_pe52 != null) return Err(_pe52);
			while (pr.eatKind(TPlus) || pr.eatKind(TComma)) {
				if (Parser.kindEq(pr.peek().kind, TLBrace)) break;
				var _pe53:Null<ParseError> = null;
				switch (ParserTypes.parseTypeExpr(pr)) {
					case Ok(b): superBounds.push(b);
					case Err(e): _pe53 = e;
				}
				if (_pe53 != null) return Err(_pe53);
			}
		}
		var assocTypes:Array<AssocTypeDecl> = [];
		var methods:Array<FnDecl> = [];
		if (pr.eatKind(TLBrace)) {
			while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
				pr.skipSeps();
				if (Parser.kindEq(pr.peek().kind, TRBrace)) break;
				var mAttrs:Array<Attr> = [];
				var _pe54:Null<ParseError> = null;
				switch (parseAttrs(pr)) {
					case Ok(a): mAttrs = a;
					case Err(e): _pe54 = e;
				}
				if (_pe54 != null) return Err(_pe54);
				var mVis = parseVisibility(pr);
				if (pr.eatKind(KType)) {
					var aStart = pr.prev().span;
					var aName = "";
					var _pe55:Null<ParseError> = null;
					switch (pr.expectIdent("associated type")) {
						case Ok(id): aName = id.name;
						case Err(e): _pe55 = e;
					}
					if (_pe55 != null) return Err(_pe55);
					var bounds:Array<TypeExpr> = [];
					if (pr.eatKind(TColon)) {
						var _pe56:Null<ParseError> = null;
						switch (ParserTypes.parseTypeExpr(pr)) {
							case Ok(b): bounds.push(b);
							case Err(e): _pe56 = e;
						}
						if (_pe56 != null) return Err(_pe56);
						while (pr.eatKind(TPlus)) {
							var _pe57:Null<ParseError> = null;
							switch (ParserTypes.parseTypeExpr(pr)) {
								case Ok(b): bounds.push(b);
								case Err(e): _pe57 = e;
							}
							if (_pe57 != null) return Err(_pe57);
						}
					}
					var defTy:Null<TypeExpr> = null;
					if (pr.eatKind(TEq)) {
						var _pe58:Null<ParseError> = null;
						switch (ParserTypes.parseTypeExpr(pr)) {
							case Ok(dt): defTy = dt;
							case Err(e): _pe58 = e;
						}
						if (_pe58 != null) return Err(_pe58);
					}
					assocTypes.push({name: aName, bounds: bounds, defaultType: defTy, span: pr.spanFrom(aStart, pr.prev().span)});
					pr.eatStmtSep();
				} else if (pr.getNameLike(pr.peek()) != null && (Parser.kindEq(pr.peekAt(1).kind, TLParen) || Parser.kindEq(pr.peekAt(1).kind, TLt))) {
					var mStart = pr.peek().span;
					var mNameOpt = pr.getNameLike(pr.advance());
					if (mNameOpt == null) return pr.fail("Expected method name", mStart);
					var mName:String = mNameOpt;
					var mTypeParams:Array<GenericParam> = [];
					var _pe59:Null<ParseError> = null;
					switch (ParserTypes.parseTypeParams(pr)) {
						case Ok(tp): mTypeParams = tp;
						case Err(e): _pe59 = e;
					}
					if (_pe59 != null) return Err(_pe59);
					var mParams:Array<Param> = [];
					var _pe60:Null<ParseError> = null;
					switch (parseParams(pr)) {
						case Ok(ps): mParams = ps;
						case Err(e): _pe60 = e;
					}
					if (_pe60 != null) return Err(_pe60);
					var mRet:Null<TypeExpr> = null;
					if (pr.eatKind(TArrow)) {
						var _pe61:Null<ParseError> = null;
						switch (ParserTypes.parseTypeExpr(pr)) {
							case Ok(rt): mRet = rt;
							case Err(e): _pe61 = e;
						}
						if (_pe61 != null) return Err(_pe61);
					}
					var mBody:Null<FnBody> = null;
					if (Parser.kindEq(pr.peek().kind, TLBrace)) {
						var _pe62:Null<ParseError> = null;
						switch (ParserExpr.parseBlockStmts(pr)) {
							case Ok(ss): mBody = FBlock(ss);
							case Err(e): _pe62 = e;
						}
						if (_pe62 != null) return Err(_pe62);
					}
					pr.eatStmtSep();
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
						span: pr.spanFrom(mStart, pr.prev().span)
					});
				} else {
					var _pe63:Null<ParseError> = null;
					switch (parseFnDecl(pr, mVis, mAttrs, isExtern)) {
						case Ok(fn): methods.push(fn);
						case Err(e): _pe63 = e;
					}
					if (_pe63 != null) return Err(_pe63);
				}
			}
			var _perr17:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
			if (_perr17 != null) return Err(_perr17);
		}
		pr.eatStmtSep();
		return Ok(DInterface({
			vis: vis,
			attrs: attrs,
			isExtern: isExtern,
			name: name,
			typeParams: typeParams,
			superBounds: superBounds,
			assocTypes: assocTypes,
			methods: methods,
			span: pr.spanFrom(start, pr.prev().span)
		}));
	}

	public static function parseImplDecl(pr:Parser, attrs:Array<Attr>):Result<TopDecl, ParseError> {
		var start = pr.advance().span; // impl
		var typeParams:Array<GenericParam> = [];
		var _pe64:Null<ParseError> = null;
		switch (ParserTypes.parseTypeParams(pr)) {
			case Ok(tp): typeParams = tp;
			case Err(e): _pe64 = e;
		}
		if (_pe64 != null) return Err(_pe64);
		var firstTy:TypeExpr = TyNamed([], [], pr.eofSpan);
		var _pe65:Null<ParseError> = null;
		switch (ParserTypes.parseTypeExpr(pr)) {
			case Ok(t): firstTy = t;
			case Err(e): _pe65 = e;
		}
		if (_pe65 != null) return Err(_pe65);
		var iface:Null<TypeExpr> = null;
		var target:TypeExpr = firstTy;
		if (pr.eatKind(KFor)) {
			iface = firstTy;
			var _pe66:Null<ParseError> = null;
			switch (ParserTypes.parseTypeExpr(pr)) {
				case Ok(t): target = t;
				case Err(e): _pe66 = e;
			}
			if (_pe66 != null) return Err(_pe66);
		}
		var whereBounds:Array<WhereBound> = [];
		var _pe67:Null<ParseError> = null;
		switch (ParserTypes.parseWhereBounds(pr)) {
			case Ok(wb): whereBounds = wb;
			case Err(e): _pe67 = e;
		}
		if (_pe67 != null) return Err(_pe67);
		var assocBindings:Array<AssocTypeBinding> = [];
		var methods:Array<FnDecl> = [];
		if (pr.eatKind(TLBrace)) {
			while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
				pr.skipSeps();
				if (Parser.kindEq(pr.peek().kind, TRBrace)) break;
				var mAttrs:Array<Attr> = [];
				var _pe68:Null<ParseError> = null;
				switch (parseAttrs(pr)) {
					case Ok(a): mAttrs = a;
					case Err(e): _pe68 = e;
				}
				if (_pe68 != null) return Err(_pe68);
				var mVis = parseVisibility(pr);
				if (pr.eatKind(KType)) {
					var aStart = pr.prev().span;
					var aName = "";
					var _pe69:Null<ParseError> = null;
					switch (pr.expectIdent("associated type binding")) {
						case Ok(id): aName = id.name;
						case Err(e): _pe69 = e;
					}
					if (_pe69 != null) return Err(_pe69);
					var _perr18:Null<ParseError> = pr.errOf(pr.expectKind(TEq, "'='"));
					if (_perr18 != null) return Err(_perr18);
					var _pe70:Null<ParseError> = null;
					switch (ParserTypes.parseTypeExpr(pr)) {
						case Ok(t):
							assocBindings.push({name: aName, ty: t, span: pr.spanFrom(aStart, pr.prev().span)});
						case Err(e): _pe70 = e;
					}
					if (_pe70 != null) return Err(_pe70);
					pr.eatStmtSep();
				} else {
					var _pe71:Null<ParseError> = null;
					switch (parseFnDecl(pr, mVis, mAttrs, false)) {
						case Ok(fn): methods.push(fn);
						case Err(e): _pe71 = e;
					}
					if (_pe71 != null) return Err(_pe71);
				}
			}
			var _perr19:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
			if (_perr19 != null) return Err(_perr19);
		}
		pr.eatStmtSep();
		return Ok(DImpl({
			attrs: attrs,
			typeParams: typeParams,
			iface: iface,
			target: target,
			whereBounds: whereBounds,
			assocBindings: assocBindings,
			methods: methods,
			span: pr.spanFrom(start, pr.prev().span)
		}));
	}

	public static function parseTypeAliasDecl(pr:Parser, vis:Visibility, attrs:Array<Attr>):Result<TopDecl, ParseError> {
		var start = pr.advance().span; // type
		var name = "";
		var _pe72:Null<ParseError> = null;
		switch (pr.expectIdent("type alias name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe72 = e;
		}
		if (_pe72 != null) return Err(_pe72);
		var typeParams:Array<GenericParam> = [];
		var _pe73:Null<ParseError> = null;
		switch (ParserTypes.parseTypeParams(pr)) {
			case Ok(tp): typeParams = tp;
			case Err(e): _pe73 = e;
		}
		if (_pe73 != null) return Err(_pe73);
		// Optional `: KindType` annotation (e.g. type Key<By extends Dim>: { [By.name]: By } = ...)
		var kindAnnotation:Null<TypeExpr> = null;
		if (pr.eatKind(TColon)) {
			var _peKa:Null<ParseError> = null;
			switch (ParserTypes.parseTypeExpr(pr)) {
				case Ok(kt): kindAnnotation = kt;
				case Err(e): _peKa = e;
			}
			if (_peKa != null) return Err(_peKa);
		}
		var _perr21:Null<ParseError> = pr.errOf(pr.expectKind(TEq, "'='"));
		if (_perr21 != null) return Err(_perr21);
		var target:TypeExpr = TyNamed([], [], pr.eofSpan);
		var _pe74:Null<ParseError> = null;
		switch (ParserTypes.parseTypeExpr(pr)) {
			case Ok(t): target = t;
			case Err(e): _pe74 = e;
		}
		if (_pe74 != null) return Err(_pe74);
		var aliasWhereBounds:Array<WhereBound> = [];
		var _peWb:Null<ParseError> = null;
		switch (ParserTypes.parseWhereBounds(pr)) {
			case Ok(wb): aliasWhereBounds = wb;
			case Err(e): _peWb = e;
		}
		if (_peWb != null) return Err(_peWb);
		pr.eatStmtSep();
		return Ok(DTypeAlias({
			vis: vis,
			attrs: attrs,
			name: name,
			typeParams: typeParams,
			kindAnnotation: kindAnnotation,
			target: target,
			whereBounds: aliasWhereBounds,
			span: pr.spanFrom(start, pr.prev().span)
		}));
	}

	public static function parseConstDecl(pr:Parser, vis:Visibility, attrs:Array<Attr>):Result<ConstDecl, ParseError> {
		var start = pr.advance().span; // const
		var name = "";
		var _pe75:Null<ParseError> = null;
		switch (pr.expectIdent("const name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe75 = e;
		}
		if (_pe75 != null) return Err(_pe75);
		var ty:Null<TypeExpr> = null;
		if (pr.eatKind(TColon)) {
			var _pe76:Null<ParseError> = null;
			switch (ParserTypes.parseTypeExpr(pr)) {
				case Ok(t): ty = t;
				case Err(e): _pe76 = e;
			}
			if (_pe76 != null) return Err(_pe76);
		}
		var _perr23:Null<ParseError> = pr.errOf(pr.expectKind(TEq, "'='"));
		if (_perr23 != null) return Err(_perr23);
		var value:Expr = EBool(false, pr.eofSpan);
		var _pe77:Null<ParseError> = null;
		switch (ParserExpr.parseExpr(pr)) {
			case Ok(e): value = e;
			case Err(err): _pe77 = err;
		}
		if (_pe77 != null) return Err(_pe77);
		pr.eatStmtSep();
		return Ok({
			vis: vis,
			attrs: attrs,
			name: name,
			ty: ty,
			value: value,
			span: pr.spanFrom(start, pr.prev().span)
		});
	}

	public static function parseTopLetDecl(pr:Parser, vis:Visibility):Result<TopDecl, ParseError> {
		var start = pr.advance().span; // let
		var name = "";
		var _pe78:Null<ParseError> = null;
		switch (pr.expectIdent("let binding name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe78 = e;
		}
		if (_pe78 != null) return Err(_pe78);
		var ty:Null<TypeExpr> = null;
		if (pr.eatKind(TColon)) {
			var _pe79:Null<ParseError> = null;
			switch (ParserTypes.parseTypeExpr(pr)) {
				case Ok(t): ty = t;
				case Err(e): _pe79 = e;
			}
			if (_pe79 != null) return Err(_pe79);
		}
		var _perr24:Null<ParseError> = pr.errOf(pr.expectKind(TEq, "'='"));
		if (_perr24 != null) return Err(_perr24);
		var value:Expr = EBool(false, pr.eofSpan);
		var _pe80:Null<ParseError> = null;
		switch (ParserExpr.parseExpr(pr)) {
			case Ok(e): value = e;
			case Err(err): _pe80 = err;
		}
		if (_pe80 != null) return Err(_pe80);
		pr.eatStmtSep();
		return Ok(DLet({
			vis: vis,
			name: name,
			ty: ty,
			value: value,
			span: pr.spanFrom(start, pr.prev().span)
		}));
	}

	public static function parseIslandDecl(pr:Parser, vis:Visibility, attrs:Array<Attr>):Result<TopDecl, ParseError> {
		var start = pr.advance().span; // island
		var name = "";
		var _pe81:Null<ParseError> = null;
		switch (pr.expectIdent("island name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe81 = e;
		}
		if (_pe81 != null) return Err(_pe81);
		var typeParams:Array<GenericParam> = [];
		var _pe82:Null<ParseError> = null;
		switch (ParserTypes.parseTypeParams(pr)) {
			case Ok(tp): typeParams = tp;
			case Err(e): _pe82 = e;
		}
		if (_pe82 != null) return Err(_pe82);
		// Optional keyed island bracket `[key: Type]`
		var keyParam:Null<Param> = null;
		if (pr.eatKind(TLBracket)) {
			var kpStart = pr.prev().span;
			var kpName = "";
			var _peKp1:Null<ParseError> = null;
			switch (pr.expectIdent("island key parameter name")) {
				case Ok(id): kpName = id.name;
				case Err(e): _peKp1 = e;
			}
			if (_peKp1 != null) return Err(_peKp1);
			var _perrKpC:Null<ParseError> = pr.errOf(pr.expectKind(TColon, "':'"));
			if (_perrKpC != null) return Err(_perrKpC);
			var kpTy:TypeExpr = TyNamed([], [], pr.eofSpan);
			var _peKp2:Null<ParseError> = null;
			switch (ParserTypes.parseTypeExpr(pr)) {
				case Ok(t): kpTy = t;
				case Err(e): _peKp2 = e;
			}
			if (_peKp2 != null) return Err(_peKp2);
			var _perrKpR:Null<ParseError> = pr.errOf(pr.expectKind(TRBracket, "']'"));
			if (_perrKpR != null) return Err(_perrKpR);
			keyParam = {name: kpName, ty: kpTy, isInout: false, isMut: false, isSelf: false, defaultExpr: null, span: pr.spanFrom(kpStart, pr.prev().span)};
		}
		// Optional documented header modifiers (`with Budget`, `poison 2`, `lifecycle explicit`, `tombstone`, `endsWith main`, `max N [queue N [reject]] [rate N per 1s]`, `replies(...)`)
		var modifiers:Array<String> = [];
		var repliesList:Array<String> = [];
		while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TLBrace)) {
			if (Parser.kindEq(pr.peek().kind, TSemicolon)) break;
			if (pr.matchIdentWord("with")) {
				pr.advance();
				var _peWith:Null<ParseError> = null;
				switch (pr.expectIdent("budget name after 'with'")) {
					case Ok(id): modifiers.push("with:" + id.name);
					case Err(e): _peWith = e;
				}
				if (_peWith != null) return Err(_peWith);
			} else if (pr.matchIdentWord("poison")) {
				pr.advance();
				var pTok = pr.peek();
				if (!Parser.isIntTok(pTok.kind)) return pr.fail("Expected integer after 'poison', found '" + pTok.lexeme + "'", pTok.span);
				modifiers.push("poison:" + pr.advance().lexeme);
			} else if (pr.matchIdentWord("lifecycle")) {
				pr.advance();
				if (!pr.matchIdentWord("explicit")) {
					return pr.fail("Expected 'explicit' after 'lifecycle', found '" + pr.peek().lexeme + "'", pr.peek().span);
				}
				modifiers.push("lifecycle:" + pr.advance().lexeme);
			} else if (pr.matchIdentWord("tombstone")) {
				modifiers.push(pr.advance().lexeme);
			} else if (pr.matchIdentWord("endsWith")) {
				pr.advance();
				var _peEnds:Null<ParseError> = null;
				switch (pr.expectIdent("target name after 'endsWith'")) {
					case Ok(id): modifiers.push("endsWith:" + id.name);
					case Err(e): _peEnds = e;
				}
				if (_peEnds != null) return Err(_peEnds);
			} else if (pr.matchIdentWord("max")) {
				pr.advance();
				var mTok = pr.peek();
				if (!Parser.isIntTok(mTok.kind)) return pr.fail("Expected integer after 'max', found '" + mTok.lexeme + "'", mTok.span);
				modifiers.push("max:" + pr.advance().lexeme);
			} else if (pr.matchIdentWord("queue")) {
				pr.advance();
				var qTok = pr.peek();
				if (!Parser.isIntTok(qTok.kind)) return pr.fail("Expected integer after 'queue', found '" + qTok.lexeme + "'", qTok.span);
				modifiers.push("queue:" + pr.advance().lexeme);
			} else if (pr.matchIdentWord("reject")) {
				modifiers.push(pr.advance().lexeme);
			} else if (pr.matchIdentWord("rate")) {
				pr.advance();
				var rTok = pr.peek();
				if (!Parser.isIntTok(rTok.kind)) return pr.fail("Expected integer after 'rate', found '" + rTok.lexeme + "'", rTok.span);
				var rVal = pr.advance().lexeme;
				if (!pr.matchIdentWord("per")) {
					return pr.fail("Expected 'per' in 'rate' clause, found '" + pr.peek().lexeme + "'", pr.peek().span);
				}
				pr.advance();
				var dTok = pr.peek();
				if (!Parser.isIntOrIdentTok(dTok.kind)) return pr.fail("Expected duration after 'per', found '" + dTok.lexeme + "'", dTok.span);
				modifiers.push("rate:" + rVal + "/" + pr.advance().lexeme);
			} else if (pr.matchIdentWord("replies")) {
				var _perrRep:Null<ParseError> = parseRepliesClause(pr, repliesList);
				if (_perrRep != null) return Err(_perrRep);
			} else if (pr.peek().lineBreakBefore && isTopDeclStart(pr.peek().kind)) {
				break;
			} else {
				return pr.fail("Unexpected token in island header: '" + pr.peek().lexeme + "'", pr.peek().span);
			}
		}
		var members:Array<IslandMember> = [];
		if (pr.eatKind(TLBrace)) {
			var _pe83:Null<ParseError> = null;
			switch (parseIslandMembers(pr)) {
				case Ok(ms): members = ms;
				case Err(e): _pe83 = e;
			}
			if (_pe83 != null) return Err(_pe83);
			var _perr25:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
			if (_perr25 != null) return Err(_perr25);
		}
		pr.eatStmtSep();
		return Ok(DIsland({
			vis: vis,
			attrs: attrs,
			name: name,
			typeParams: typeParams,
			keyParam: keyParam,
			modifiers: modifiers,
			replies: repliesList,
			members: members,
			span: pr.spanFrom(start, pr.prev().span)
		}));
	}

	public static function parseIslandMembers(pr:Parser):Result<Array<IslandMember>, ParseError> {
		var members:Array<IslandMember> = [];
		while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
			pr.skipSeps();
			if (Parser.kindEq(pr.peek().kind, TRBrace)) break;
			var mAttrs:Array<Attr> = [];
			var _pe84:Null<ParseError> = null;
			switch (parseAttrs(pr)) {
				case Ok(a): mAttrs = a;
				case Err(e): _pe84 = e;
			}
			if (_pe84 != null) return Err(_pe84);
			var mVis = parseVisibility(pr);
			var mk = pr.peek().kind;

			if (pr.hasAttrNamed(mAttrs, "on")) {
				var hStart = pr.peek().span;
				var portName = "";
				if (Parser.kindEq(mk, KFn) || Parser.kindEq(mk, KFlow) || Parser.kindEq(mk, KPure) || Parser.kindEq(mk, KReads) || Parser.kindEq(mk, KWrites)) {
					var _pe85:Null<ParseError> = null;
					var _fn85:Null<FnDecl> = null;
					switch (parseFnDecl(pr, mVis, mAttrs, false)) {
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
						case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EBytes(_, _) | EInterpString(_, _) | EChar(_, _) | EUnit(_) | EField(_, _, _) | EIndex(_, _, _) | ECall(_, _, _, _) | EUnary(_, _, _) | EBinary(_, _, _, _) | ETry(_, _) | EAwait(_, _) | EBlock(_, _, _) | EIf(_, _, _, _) | EMatch(_, _, _) | ERace(_, _) | EClosure(_, _, _, _, _) | ERecordInit(_, _, _) | EArray(_, _) | ETuple(_, _) | EMap(_, _) | EReturn(_, _) | EBreak(_, _) | EContinue(_) | EAs(_, _, _) | EFlowBlock(_, _, _, _) | ESpawn(_, _) | ECancelFlow(_, _) | EJoin(_, _): portName = "event";
					}
				}
				var param:Null<Param> = null;
				if (pr.eatKind(TLParen)) {
					if (!Parser.kindEq(pr.peek().kind, TRParen)) {
						var pStart = pr.peek().span;
						var pName = "";
						var _pe86:Null<ParseError> = null;
						switch (pr.expectIdent("handler param")) {
							case Ok(id): pName = id.name;
							case Err(e): _pe86 = e;
						}
						if (_pe86 != null) return Err(_pe86);
						var pTy:Null<TypeExpr> = null;
						if (pr.eatKind(TColon)) {
							var _pe87:Null<ParseError> = null;
							switch (ParserTypes.parseTypeExpr(pr)) {
								case Ok(t): pTy = t;
								case Err(e): _pe87 = e;
							}
							if (_pe87 != null) return Err(_pe87);
						}
						param = {name: pName, ty: pTy, isInout: false, isMut: false, isSelf: false, defaultExpr: null, span: pr.spanFrom(pStart, pr.prev().span)};
					}
					var _perr26:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
					if (_perr26 != null) return Err(_perr26);
				} else if (pr.getNameLike(pr.peek()) != null && !Parser.kindEq(pr.peekAt(1).kind, TLBrace)) {
					var pStart = pr.peek().span;
					var pName = "";
					var _pe88:Null<ParseError> = null;
					switch (pr.expectIdent("handler param")) {
						case Ok(id): pName = id.name;
						case Err(e): _pe88 = e;
					}
					if (_pe88 != null) return Err(_pe88);
					var pTy:Null<TypeExpr> = null;
					if (pr.eatKind(TColon)) {
						var _pe89:Null<ParseError> = null;
						switch (ParserTypes.parseTypeExpr(pr)) {
							case Ok(t): pTy = t;
							case Err(e): _pe89 = e;
						}
						if (_pe89 != null) return Err(_pe89);
					}
					param = {name: pName, ty: pTy, isInout: false, isMut: false, isSelf: false, defaultExpr: null, span: pr.spanFrom(pStart, pr.prev().span)};
				}
				var body:Array<Stmt> = [];
				if (Parser.kindEq(pr.peek().kind, TLBrace)) {
					var _pe90:Null<ParseError> = null;
					switch (ParserExpr.parseBlockStmts(pr)) {
						case Ok(ss): body = ss;
						case Err(e): _pe90 = e;
					}
					if (_pe90 != null) return Err(_pe90);
				} else if (pr.eatKind(TFatArrow) || pr.eatKind(TEq)) {
					var _pe91:Null<ParseError> = null;
					switch (ParserExpr.parseExpr(pr)) {
						case Ok(ex): body.push(SExpr(ex, pr.prev().span));
						case Err(e): _pe91 = e;
					}
					if (_pe91 != null) return Err(_pe91);
				}
				members.push(IMHandler(mAttrs, portName, param, body, pr.spanFrom(hStart, pr.prev().span)));
			} else if (pr.eatKind(KState)) {
				var sStart = pr.prev().span;
				var fields:Array<FieldDecl> = [];
				if (pr.eatKind(TLBrace)) {
					var order = 0;
					while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
						pr.skipSeps();
						if (Parser.kindEq(pr.peek().kind, TRBrace)) break;
						var _pe92:Null<ParseError> = null;
						switch (parseFieldDecl(pr, VPrivate, [], order)) {
							case Ok(f):
								fields.push(f);
								order++;
							case Err(e): _pe92 = e;
						}
						if (_pe92 != null) return Err(_pe92);
						pr.skipSeps();
					}
					var _perr27:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
					if (_perr27 != null) return Err(_perr27);
				} else {
					var _pe93:Null<ParseError> = null;
					switch (parseFieldDecl(pr, VPrivate, [], 0)) {
						case Ok(f): fields.push(f);
						case Err(e): _pe93 = e;
					}
					if (_pe93 != null) return Err(_pe93);
				}
				members.push(IMState(fields, pr.spanFrom(sStart, pr.prev().span)));
			} else if (pr.eatKind(KIn)) {
				var pStart = pr.prev().span;
				var pName = "";
				var _pe94:Null<ParseError> = null;
				switch (pr.expectIdent("in port name")) {
					case Ok(id): pName = id.name;
					case Err(e): _pe94 = e;
				}
				if (_pe94 != null) return Err(_pe94);
				var _perr28:Null<ParseError> = pr.errOf(pr.expectKind(TColon, "':'"));
				if (_perr28 != null) return Err(_perr28);
				var pTy:TypeExpr = TyNamed([], [], pr.eofSpan);
				var _pe95:Null<ParseError> = null;
				switch (ParserTypes.parseTypeExpr(pr)) {
					case Ok(t): pTy = t;
					case Err(e): _pe95 = e;
				}
				if (_pe95 != null) return Err(_pe95);
				// Optional `where ...` refinement or `decode ...`
				var _perrInPs:Null<ParseError> = skipPortSuffix(pr);
				if (_perrInPs != null) return Err(_perrInPs);
				members.push(IMInPort(pName, pTy, pr.spanFrom(pStart, pr.prev().span)));
			} else if (pr.eatKind(KOut)) {
				var pStart = pr.prev().span;
				var pName = "";
				var _pe96:Null<ParseError> = null;
				switch (pr.expectIdent("out port name")) {
					case Ok(id): pName = id.name;
					case Err(e): _pe96 = e;
				}
				if (_pe96 != null) return Err(_pe96);
				var _perr29:Null<ParseError> = pr.errOf(pr.expectKind(TColon, "':'"));
				if (_perr29 != null) return Err(_perr29);
				var pTy:TypeExpr = TyNamed([], [], pr.eofSpan);
				var _pe97:Null<ParseError> = null;
				switch (ParserTypes.parseTypeExpr(pr)) {
					case Ok(t): pTy = t;
					case Err(e): _pe97 = e;
				}
				if (_pe97 != null) return Err(_pe97);
				var _perrOutPs:Null<ParseError> = skipPortSuffix(pr);
				if (_perrOutPs != null) return Err(_perrOutPs);
				members.push(IMOutPort(pName, pTy, pr.spanFrom(pStart, pr.prev().span)));
			} else if (pr.matchIdentWord("replies")) {
				var _rStart = pr.advance().span;
				var _rName = "";
				var _peRepN:Null<ParseError> = null;
				switch (pr.expectIdent("port name after 'replies'")) {
					case Ok(id): _rName = id.name;
					case Err(e): _peRepN = e;
				}
				if (_peRepN != null) return Err(_peRepN);
				while (!pr.isAtEnd() && (pr.matchIdentWord("cancelAs") || pr.matchIdentWord("errorAs"))) {
					pr.advance();
					var _perrRa:Null<ParseError> = pr.errOf(pr.expectKind(TLParen, "'('"));
					if (_perrRa != null) return Err(_perrRa);
					var _perrRe:Null<ParseError> = pr.errOf(ParserExpr.parseExpr(pr));
					if (_perrRe != null) return Err(_perrRe);
					var _perrRr:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
					if (_perrRr != null) return Err(_perrRr);
				}
			} else if (pr.matchIdentWord("call") || pr.matchIdentWord("serves") || pr.matchIdentWord("calls")) {
				var pStart = pr.advance().span;
				var pName = "";
				var _pe98:Null<ParseError> = null;
				switch (pr.expectIdent("call port name")) {
					case Ok(id): pName = id.name;
					case Err(e): _pe98 = e;
				}
				if (_pe98 != null) return Err(_pe98);
				var _perr30:Null<ParseError> = pr.errOf(pr.expectKind(TColon, "':'"));
				if (_perr30 != null) return Err(_perr30);
				var pTy:TypeExpr = TyNamed([], [], pr.eofSpan);
				var _pe99:Null<ParseError> = null;
				switch (ParserTypes.parseTypeExpr(pr)) {
					case Ok(t): pTy = t;
					case Err(e): _pe99 = e;
				}
				if (_pe99 != null) return Err(_pe99);
				if (pr.eatKind(TArrow)) {
					var _peRet:Null<ParseError> = null;
					switch (ParserTypes.parseTypeExpr(pr)) {
						case Ok(rt): pTy = TyFn([pTy], rt, false, pr.spanFrom(pStart, pr.prev().span));
						case Err(e): _peRet = e;
					}
					if (_peRet != null) return Err(_peRet);
				}
				if (pr.matchIdentWord("abort") || pr.matchIdentWord("noabort")) pr.advance();
				var _perrPs:Null<ParseError> = skipPortSuffix(pr);
				if (_perrPs != null) return Err(_perrPs);
				members.push(IMInPort(pName, pTy, pr.spanFrom(pStart, pr.prev().span)));
			} else if (Parser.kindEq(mk, KConst)) {
				var _pe100:Null<ParseError> = null;
				var _c100:Null<ConstDecl> = null;
				switch (parseConstDecl(pr, mVis, mAttrs)) {
					case Ok(c): _c100 = c;
					case Err(e): _pe100 = e;
				}
				if (_pe100 != null) return Err(_pe100);
				if (_c100 != null) members.push(IMConst(_c100));
			} else if (Parser.kindEq(mk, KFn) || Parser.kindEq(mk, KPure) || Parser.kindEq(mk, KReads) || Parser.kindEq(mk, KWrites) || Parser.kindEq(mk, KFlow) || Parser.kindEq(mk, KAsync)) {
				var _pe101:Null<ParseError> = null;
				var _fn101:Null<FnDecl> = null;
				switch (parseFnDecl(pr, mVis, mAttrs, false)) {
					case Ok(fn): _fn101 = fn;
					case Err(e): _pe101 = e;
				}
				if (_pe101 != null) return Err(_pe101);
				if (_fn101 != null) members.push(IMMethod(_fn101));
			} else if (Parser.kindEq(mk, KGraph)) {
				// Nested graph inside plugin
				var _peNg:Null<ParseError> = null;
				switch (parseGraphDecl(pr, mVis, mAttrs)) {
					case Ok(DGraph(g)): members.push(IMGraph(g));
					case Ok(_): return pr.fail("Expected graph declaration inside plugin", pr.prev().span);
					case Err(e): _peNg = e;
				}
				if (_peNg != null) return Err(_peNg);
			} else if (Parser.kindEq(mk, KIsland)) {
				// Nested island inside plugin
				var _peNi:Null<ParseError> = null;
				switch (parseIslandDecl(pr, mVis, mAttrs)) {
					case Ok(DIsland(isl)): members.push(IMIsland(isl));
					case Ok(_): return pr.fail("Expected island declaration inside plugin", pr.prev().span);
					case Err(e): _peNi = e;
				}
				if (_peNi != null) return Err(_peNi);
			} else if (pr.matchIdentWord("uses")) {
				var uStart = pr.advance().span;
				var uName = "";
				var _pe102:Null<ParseError> = null;
				switch (pr.expectIdent("uses capability name")) {
					case Ok(id): uName = id.name;
					case Err(e): _pe102 = e;
				}
				if (_pe102 != null) return Err(_pe102);
				var _perrUses:Null<ParseError> = pr.errOf(pr.expectKind(TColon, "':'"));
				if (_perrUses != null) return Err(_perrUses);
				var uTy:TypeExpr = TyNamed([], [], pr.eofSpan);
				var _pe103:Null<ParseError> = null;
				switch (ParserTypes.parseTypeExpr(pr)) {
					case Ok(t): uTy = t;
					case Err(e): _pe103 = e;
				}
				if (_pe103 != null) return Err(_pe103);
				var _perrUsePs:Null<ParseError> = skipPortSuffix(pr);
				if (_perrUsePs != null) return Err(_perrUsePs);
				members.push(IMUses(uName, uTy, pr.spanFrom(uStart, pr.prev().span)));
			} else if (Parser.kindEq(mk, KVar)) {
				var _pe104:Null<ParseError> = null;
				switch (parseFieldDecl(pr, mVis, mAttrs, members.length)) {
					case Ok(f): members.push(IMState([f], f.span));
					case Err(e): _pe104 = e;
				}
				if (_pe104 != null) return Err(_pe104);
			} else {
				// Fallback: state field or bare property inside island/adapter/plugin
				if (pr.getNameLike(pr.peek()) != null && Parser.kindEq(pr.peekAt(1).kind, TColon)) {
					var _pe105:Null<ParseError> = null;
					switch (parseFieldDecl(pr, mVis, mAttrs, members.length)) {
						case Ok(f): members.push(IMState([f], f.span));
						case Err(e): _pe105 = e;
					}
					if (_pe105 != null) return Err(_pe105);
				} else {
					var _perr34:Null<ParseError> = pr.errOf(ParserExpr.parseStmt(pr));
					if (_perr34 != null) return Err(_perr34);
				}
			}
		}
		return Ok(members);
	}

	public static function parseRepliesClause(pr:Parser, out:Array<String>):Null<ParseError> {
		pr.advance(); // replies
		var _perrOpen:Null<ParseError> = pr.errOf(pr.expectKind(TLParen, "'('"));
		if (_perrOpen != null) return _perrOpen;
		while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRParen)) {
			var tok = pr.peek();
			if (pr.getNameLike(tok) != null && Parser.kindEq(pr.peekAt(1).kind, TArrow)) {
				var srcName = pr.advance().lexeme;
				pr.advance(); // ->
				var _peTgt:Null<ParseError> = null;
				switch (pr.expectIdent("reply target port name")) {
					case Ok(id): out.push(srcName + "->" + id.name);
					case Err(e): _peTgt = e;
				}
				if (_peTgt != null) return _peTgt;
			} else if (pr.getNameLike(tok) != null && Parser.kindEq(pr.peekAt(1).kind, TColon)) {
				var keyName = pr.advance().lexeme;
				pr.advance(); // :
				// e.g. errorAs: f -> expr, id: r -> r.rid, as: (rid, x) -> expr
				if (pr.eatKind(TLParen)) {
					while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRParen)) {
						var _perrP:Null<ParseError> = pr.errOf(pr.expectIdent("parameter name in replies clause"));
						if (_perrP != null) return _perrP;
						if (!pr.eatKind(TComma)) break;
					}
					var _perrPr:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
					if (_perrPr != null) return _perrPr;
				} else {
					var _perrP1:Null<ParseError> = pr.errOf(pr.expectIdent("parameter name in replies clause"));
					if (_perrP1 != null) return _perrP1;
				}
				var _perrArr:Null<ParseError> = pr.errOf(pr.expectKind(TArrow, "'->'"));
				if (_perrArr != null) return _perrArr;
				var _perrBody:Null<ParseError> = pr.errOf(ParserExpr.parseExpr(pr));
				if (_perrBody != null) return _perrBody;
				out.push(keyName);
			} else {
				return {message: "Unexpected token in replies(...) clause: '" + tok.lexeme + "'", span: tok.span};
			}
			if (!pr.eatKind(TComma)) break;
		}
		return pr.errOf(pr.expectKind(TRParen, "')'"));
	}

	public static function skipPortSuffix(pr:Parser):Null<ParseError> {
		if (pr.matchIdentWord("decode")) {
			pr.advance();
			var _perrDec:Null<ParseError> = pr.errOf(pr.expectIdent("decoder format name"));
			if (_perrDec != null) return _perrDec;
			if (pr.eatKind(TLParen)) {
				while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRParen)) {
					var _perrDa:Null<ParseError> = pr.errOf(parseAttrArg(pr));
					if (_perrDa != null) return _perrDa;
					if (!pr.eatKind(TComma)) break;
				}
				var _perrDr:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
				if (_perrDr != null) return _perrDr;
			}
		}
		if (pr.eatKind(KWhere)) {
			var _perrW:Null<ParseError> = pr.errOf(ParserExpr.parseExpr(pr));
			if (_perrW != null) return _perrW;
		}
		return null;
	}

	public static function parseGraphDecl(pr:Parser, vis:Visibility, attrs:Array<Attr>):Result<TopDecl, ParseError> {
		var start = pr.advance().span; // graph
		var name = "";
		if (!Parser.kindEq(pr.peek().kind, TLBrace) && pr.getNameLike(pr.peek()) != null) {
			name = pr.getNameLike(pr.advance());
		}
		// Optional documented graph modifiers (`requireFault`, `ordered`)
		var modifiers:Array<String> = [];
		while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TLBrace)) {
			if (pr.matchIdentWord("requireFault") || pr.matchIdentWord("ordered")) {
				modifiers.push(pr.advance().lexeme);
			} else {
				return pr.fail("Unexpected modifier in graph header: '" + pr.peek().lexeme + "'", pr.peek().span);
			}
		}
		var groups:Array<GraphGroup> = [];
		var edges:Array<GraphEdge> = [];
		var discards:Array<Expr> = [];
		if (pr.eatKind(TLBrace)) {
			while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
				pr.skipSeps();
				if (Parser.kindEq(pr.peek().kind, TRBrace)) break;
				// Handle `thread ui { Dashboard }` or `domain work { ... }`
				if ((pr.matchIdentWord("thread") || Parser.kindEq(pr.peek().kind, KDomain)) && pr.getNameLike(pr.peekAt(1)) != null && Parser.kindEq(pr.peekAt(2).kind, TLBrace)) {
					var gStart = pr.peek().span;
					var gKind = pr.advance().lexeme;
					var gNameOpt = pr.getNameLike(pr.advance());
					if (gNameOpt == null) return pr.fail("Expected graph group name", gStart);
					var gName:String = gNameOpt;
					pr.advance(); // {
					var gItems:Array<String> = [];
					while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
						pr.skipSeps();
						if (Parser.kindEq(pr.peek().kind, TRBrace)) break;
						var _peGi:Null<ParseError> = null;
						switch (pr.expectIdent("graph group member")) {
							case Ok(id): gItems.push(id.name);
							case Err(e): _peGi = e;
						}
						if (_peGi != null) return Err(_peGi);
						pr.skipSeps();
					}
					var _perrGr:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
					if (_perrGr != null) return Err(_perrGr);
					groups.push({kind: gKind, name: gName, items: gItems, span: pr.spanFrom(gStart, pr.prev().span)});
					continue;
				}
				if (pr.eatKind(KDiscard)) {
					while (!pr.isAtEnd()) {
						var _pe106:Null<ParseError> = null;
						switch (ParserExpr.parseExpr(pr)) {
							case Ok(ex): discards.push(ex);
							case Err(e): _pe106 = e;
						}
						if (_pe106 != null) return Err(_pe106);
						if (!pr.eatKind(TComma)) break;
					}
					continue;
				}
				var eStart = pr.peek().span;
				var srcRes = parseGraphEndpoint(pr);
				var src:Expr = EBool(false, pr.eofSpan);
				var _pe107:Null<ParseError> = null;
				switch (srcRes) {
					case Ok(s): src = s;
					case Err(e): _pe107 = e;
				}
				if (_pe107 != null) return Err(_pe107);
				var bidi = false;
				// Allow trailing closure on pipe stages like `each(skipSame) { it.id }` or `keyed { it.id }`
				if (Parser.kindEq(pr.peek().kind, TLBrace)) {
					var _peTrail:Null<ParseError> = null;
					switch (ParserExpr.parseBlockStmts(pr)) {
						case Ok(_):
						case Err(e): _peTrail = e;
					}
					if (_peTrail != null) return Err(_peTrail);
				}
				if (pr.eatKind(TBidiArrow)) {
					bidi = true;
				} else if (pr.eatKind(TArrow)) {
					bidi = false;
				} else {
					return pr.fail("Expected '->' or '<->' in graph edge, found '" + pr.peek().lexeme + "'", pr.peek().span);
				}
				var tgtRes = parseGraphEndpoint(pr);
				var tgt:Expr = EBool(false, pr.eofSpan);
				var _pe108:Null<ParseError> = null;
				switch (tgtRes) {
					case Ok(t): tgt = t;
					case Err(e): _pe108 = e;
				}
				if (_pe108 != null) return Err(_pe108);
				var policy:Null<WirePolicy> = null;
				var hasDelay = false;
				while (!pr.isAtEnd() && !pr.peek().lineBreakBefore && !Parser.kindEq(pr.peek().kind, TRBrace) && !Parser.kindEq(pr.peek().kind, TSemicolon)) {
					if (pr.eatKind(KPolicy)) {
						var pStart = pr.prev().span;
						var pKind = "";
						var _pe109:Null<ParseError> = null;
						switch (pr.expectIdent("wire policy kind")) {
							case Ok(id): pKind = id.name;
							case Err(e): _pe109 = e;
						}
						if (_pe109 != null) return Err(_pe109);
						var pArg:Null<Expr> = null;
						if (pr.eatKind(TLParen)) {
							if (!Parser.kindEq(pr.peek().kind, TRParen)) {
								var _pe110:Null<ParseError> = null;
								switch (ParserExpr.parseExpr(pr)) {
									case Ok(a): pArg = a;
									case Err(e): _pe110 = e;
								}
								if (_pe110 != null) return Err(_pe110);
							}
							var _perr35:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
							if (_perr35 != null) return Err(_perr35);
						}
						policy = {kind: pKind, arg: pArg, span: pr.spanFrom(pStart, pr.prev().span)};
					} else if (pr.eatKind(KDelay)) {
						hasDelay = true;
						if (pr.eatKind(TLParen)) {
							if (!Parser.kindEq(pr.peek().kind, TRParen)) {
								var _perrDl:Null<ParseError> = pr.errOf(ParserExpr.parseExpr(pr));
								if (_perrDl != null) return Err(_perrDl);
							}
							var _perrDr:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
							if (_perrDr != null) return Err(_perrDr);
						}
					} else if (pr.matchIdentWord("onOverflow") || pr.matchIdentWord("replyTo")) {
						pr.advance();
						var _perrOv:Null<ParseError> = pr.errOf(parseGraphEndpoint(pr));
						if (_perrOv != null) return Err(_perrOv);
					} else if (pr.matchIdentWord("limit") && Parser.kindEq(pr.peekAt(1).kind, TLParen)) {
						pr.advance(); // limit
						pr.advance(); // (
						while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRParen)) {
							if (pr.getNameLike(pr.peek()) != null && Parser.kindEq(pr.peekAt(1).kind, TColon)) {
								pr.advance();
								pr.advance();
							}
							var _perrLm:Null<ParseError> = pr.errOf(ParserExpr.parseExpr(pr));
							if (_perrLm != null) return Err(_perrLm);
							if (!pr.eatKind(TComma)) break;
						}
						var _perrLr:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
						if (_perrLr != null) return Err(_perrLr);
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
					span: pr.spanFrom(eStart, pr.prev().span)
				});
				pr.eatStmtSep();
			}
			var _perr36:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
			if (_perr36 != null) return Err(_perr36);
		}
		pr.eatStmtSep();
		return Ok(DGraph({
			vis: vis,
			attrs: attrs,
			name: name,
			modifiers: modifiers,
			groups: groups,
			edges: edges,
			discards: discards,
			span: pr.spanFrom(start, pr.prev().span)
		}));
	}

	public static function parseGraphEndpoint(pr:Parser):Result<Expr, ParseError> {
		var saved = pr.noStructLit;
		pr.noStructLit = true;
		var res = ParserExpr.parseExpr(pr);
		pr.noStructLit = saved;
		return res;
	}

	public static function parseHostClassDecl(pr:Parser, vis:Visibility, attrs:Array<Attr>):Result<TopDecl, ParseError> {
		var start = pr.advance().span; // class
		var name = "";
		var _pe111:Null<ParseError> = null;
		switch (pr.expectIdent("class name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe111 = e;
		}
		if (_pe111 != null) return Err(_pe111);
		var typeParams:Array<GenericParam> = [];
		var _pe112:Null<ParseError> = null;
		switch (ParserTypes.parseTypeParams(pr)) {
			case Ok(tp): typeParams = tp;
			case Err(e): _pe112 = e;
		}
		if (_pe112 != null) return Err(_pe112);
		var fields:Array<FieldDecl> = [];
		var methods:Array<FnDecl> = [];
		if (pr.eatKind(TLBrace)) {
			var order = 0;
			while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
				pr.skipSeps();
				if (Parser.kindEq(pr.peek().kind, TRBrace)) break;
				var mAttrs:Array<Attr> = [];
				var _pe113:Null<ParseError> = null;
				switch (parseAttrs(pr)) {
					case Ok(a): mAttrs = a;
					case Err(e): _pe113 = e;
				}
				if (_pe113 != null) return Err(_pe113);
				var mVis = parseVisibility(pr);
				var mk = pr.peek().kind;
				if (Parser.kindEq(mk, KFn) || Parser.kindEq(mk, KPure) || Parser.kindEq(mk, KReads) || Parser.kindEq(mk, KWrites) || Parser.kindEq(mk, KFlow) || Parser.kindEq(mk, KAsync)) {
					var _pe114:Null<ParseError> = null;
					switch (parseFnDecl(pr, mVis, mAttrs, false)) {
						case Ok(fn): methods.push(fn);
						case Err(e): _pe114 = e;
					}
					if (_pe114 != null) return Err(_pe114);
				} else {
					var _pe115:Null<ParseError> = null;
					switch (parseFieldDecl(pr, mVis, mAttrs, order)) {
						case Ok(f):
							fields.push(f);
							order++;
						case Err(e): _pe115 = e;
					}
					if (_pe115 != null) return Err(_pe115);
				}
				pr.skipSeps();
			}
			var _perr37:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
			if (_perr37 != null) return Err(_perr37);
		}
		pr.eatStmtSep();
		return Ok(DHostClass({
			vis: vis,
			attrs: attrs,
			name: name,
			typeParams: typeParams,
			derives: null,
			whereBounds: null,
			fields: fields,
			methods: methods,
			span: pr.spanFrom(start, pr.prev().span)
		}));
	}

	public static function parseHostDecl(pr:Parser, vis:Visibility):Result<TopDecl, ParseError> {
		var start = pr.advance().span; // host
		var name = "";
		var _pe116:Null<ParseError> = null;
		switch (pr.expectIdent("host name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe116 = e;
		}
		if (_pe116 != null) return Err(_pe116);
		var args:Array<NamedOrPosArg> = [];
		if (pr.eatKind(TLParen)) {
			var _pe117:Null<ParseError> = null;
			switch (ParserExpr.parseCallArgs(pr)) {
				case Ok(as): args = as;
				case Err(e): _pe117 = e;
			}
			if (_pe117 != null) return Err(_pe117);
		}
		var body:Array<Stmt> = [];
		if (pr.eatKind(TLBrace)) {
			while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
				if (pr.eatKind(KOut) || pr.eatKind(KIn)) {
					var _perr38:Null<ParseError> = pr.errOf(pr.expectIdent("host port"));
					if (_perr38 != null) return Err(_perr38);
					pr.eatKind(TColon);
					var _perr39:Null<ParseError> = pr.errOf(ParserTypes.parseTypeExpr(pr));
					if (_perr39 != null) return Err(_perr39);
					var _perrHostPs:Null<ParseError> = skipPortSuffix(pr);
					if (_perrHostPs != null) return Err(_perrHostPs);
				} else {
					var _pe118:Null<ParseError> = null;
					switch (ParserExpr.parseStmt(pr)) {
						case Ok(s): body.push(s);
						case Err(e): _pe118 = e;
					}
					if (_pe118 != null) return Err(_pe118);
				}
				pr.skipSeps();
			}
			var _perr40:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
			if (_perr40 != null) return Err(_perr40);
		}
		pr.eatStmtSep();
		return Ok(DHost({
			vis: vis,
			name: name,
			args: args,
			body: body,
			span: pr.spanFrom(start, pr.prev().span)
		}));
	}

	public static function parseFromDecl(pr:Parser):Result<TopDecl, ParseError> {
		var start = pr.advance().span; // from
		var source:TypeExpr = TyNamed([], [], pr.eofSpan);
		var _pe119:Null<ParseError> = null;
		switch (ParserTypes.parseTypeExpr(pr)) {
			case Ok(t): source = t;
			case Err(e): _pe119 = e;
		}
		if (_pe119 != null) return Err(_pe119);
		var _perr41:Null<ParseError> = pr.errOf(pr.expectKind(TArrow, "'->'"));
		if (_perr41 != null) return Err(_perr41);
		var target:Expr = EBool(false, pr.eofSpan);
		var _pe120:Null<ParseError> = null;
		switch (ParserExpr.parseExpr(pr)) {
			case Ok(ex): target = ex;
			case Err(e): _pe120 = e;
		}
		if (_pe120 != null) return Err(_pe120);
		pr.eatStmtSep();
		return Ok(DFrom({source: source, target: target, span: pr.spanFrom(start, pr.prev().span)}));
	}

	public static function parseFieldInitBlock(pr:Parser):Result<Array<FieldInit>, ParseError> {
		var entries:Array<FieldInit> = [];
		var _perr42:Null<ParseError> = pr.errOf(pr.expectKind(TLBrace, "'{'"));
		if (_perr42 != null) return Err(_perr42);
		while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
			pr.skipSeps();
			if (Parser.kindEq(pr.peek().kind, TRBrace)) break;
			var fStart = pr.peek().span;
			var fName = "";
			var _pe121:Null<ParseError> = null;
			switch (pr.expectIdent("entry name")) {
				case Ok(id): fName = id.name;
				case Err(e): _pe121 = e;
			}
			if (_pe121 != null) return Err(_pe121);
			var val:Expr = EBool(false, pr.eofSpan);
			if (pr.eatKind(TColon) || pr.eatKind(TEq)) {
				var _pe122:Null<ParseError> = null;
				switch (ParserExpr.parseExpr(pr)) {
					case Ok(ex): val = ex;
					case Err(e): _pe122 = e;
				}
				if (_pe122 != null) return Err(_pe122);
			} else {
				val = EIdent(fName, fStart);
			}
			entries.push({name: fName, value: val, span: pr.spanFrom(fStart, pr.prev().span)});
			pr.skipSeps();
		}
		var _perr43:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
		if (_perr43 != null) return Err(_perr43);
		return Ok(entries);
	}

	public static function parseBudgetDecl(pr:Parser, vis:Visibility):Result<TopDecl, ParseError> {
		var start = pr.advance().span; // budget
		var name = "";
		var _pe123:Null<ParseError> = null;
		switch (pr.expectIdent("budget name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe123 = e;
		}
		if (_pe123 != null) return Err(_pe123);
		var entries:Array<FieldInit> = [];
		var _pe124:Null<ParseError> = null;
		switch (parseFieldInitBlock(pr)) {
			case Ok(es): entries = es;
			case Err(e): _pe124 = e;
		}
		if (_pe124 != null) return Err(_pe124);
		pr.eatStmtSep();
		return Ok(DBudget({vis: vis, name: name, entries: entries, span: pr.spanFrom(start, pr.prev().span)}));
	}

	public static function parseDomainDecl(pr:Parser):Result<TopDecl, ParseError> {
		var start = pr.advance().span; // domain
		var name = "";
		var _pe125:Null<ParseError> = null;
		switch (pr.expectIdent("domain name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe125 = e;
		}
		if (_pe125 != null) return Err(_pe125);
		var members:Array<String> = [];
		if (pr.eatKind(TLBrace)) {
			while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRBrace)) {
				var _pe126:Null<ParseError> = null;
				switch (pr.expectIdent("domain member")) {
					case Ok(id): members.push(id.name);
					case Err(e): _pe126 = e;
				}
				if (_pe126 != null) return Err(_pe126);
				pr.skipSeps();
			}
			var _perr44:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
			if (_perr44 != null) return Err(_perr44);
		}
		pr.eatStmtSep();
		return Ok(DDomain({name: name, members: members, span: pr.spanFrom(start, pr.prev().span)}));
	}

	public static function parseSlotDecl(pr:Parser):Result<TopDecl, ParseError> {
		var start = pr.advance().span; // slot
		var name = "";
		var _pe127:Null<ParseError> = null;
		switch (pr.expectIdent("slot name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe127 = e;
		}
		if (_pe127 != null) return Err(_pe127);
		var _perr45:Null<ParseError> = pr.errOf(pr.expectKind(TColon, "':'"));
		if (_perr45 != null) return Err(_perr45);
		var ty:TypeExpr = TyNamed([], [], pr.eofSpan);
		var _pe128:Null<ParseError> = null;
		switch (ParserTypes.parseTypeExpr(pr)) {
			case Ok(t): ty = t;
			case Err(e): _pe128 = e;
		}
		if (_pe128 != null) return Err(_pe128);
		pr.eatStmtSep();
		return Ok(DSlot({name: name, ty: ty, span: pr.spanFrom(start, pr.prev().span)}));
	}

	public static function parseAdapterDecl(pr:Parser):Result<TopDecl, ParseError> {
		var start = pr.advance().span; // adapter
		var name = "";
		var _pe129:Null<ParseError> = null;
		switch (pr.expectIdent("adapter name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe129 = e;
		}
		if (_pe129 != null) return Err(_pe129);
		var contractArgs:Array<Expr> = [];
		var routes:Array<AdapterRoute> = [];
		if (pr.eatKind(KContract) && pr.eatKind(TLParen)) {
			while (!pr.isAtEnd() && !Parser.kindEq(pr.peek().kind, TRParen)) {
				var dirName = pr.getNameLike(pr.peek());
				var srcPortName = pr.getNameLike(pr.peekAt(1));
				if (dirName != null && srcPortName != null && Parser.kindEq(pr.peekAt(2).kind, TArrow)) {
					var dirTok = pr.advance();
					var srcTok = pr.advance();
					pr.advance(); // ->
					var _peCt:Null<ParseError> = null;
					switch (pr.expectIdent("target port after '->' in contract")) {
						case Ok(id):
							routes.push({
								directive: dirName,
								sourcePort: srcPortName,
								targetPort: id.name,
								span: pr.spanFrom(dirTok.span, id.span)
							});
						case Err(e): _peCt = e;
					}
					if (_peCt != null) return Err(_peCt);
				} else {
					var _pe130:Null<ParseError> = null;
					switch (ParserExpr.parseExpr(pr)) {
						case Ok(ex): contractArgs.push(ex);
						case Err(e): _pe130 = e;
					}
					if (_pe130 != null) return Err(_pe130);
				}
				if (!Parser.kindEq(pr.peek().kind, TComma) && !Parser.kindEq(pr.peek().kind, TRParen)) {
					return pr.fail("Unexpected token '" + pr.peek().lexeme + "' in adapter contract(...)", pr.peek().span);
				}
				if (!pr.eatKind(TComma)) break;
			}
			var _perr46:Null<ParseError> = pr.errOf(pr.expectKind(TRParen, "')'"));
			if (_perr46 != null) return Err(_perr46);
		}
		var members:Array<IslandMember> = [];
		if (pr.eatKind(TLBrace)) {
			var _pe131:Null<ParseError> = null;
			switch (parseIslandMembers(pr)) {
				case Ok(ms): members = ms;
				case Err(e): _pe131 = e;
			}
			if (_pe131 != null) return Err(_pe131);
			var _perr47:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
			if (_perr47 != null) return Err(_perr47);
		}
		pr.eatStmtSep();
		return Ok(DAdapter({name: name, contractArgs: contractArgs, routes: routes, members: members, span: pr.spanFrom(start, pr.prev().span)}));
	}

	public static function parsePluginDecl(pr:Parser):Result<TopDecl, ParseError> {
		var start = pr.advance().span; // plugin
		var name = "";
		var _pe132:Null<ParseError> = null;
		switch (pr.expectIdent("plugin name")) {
			case Ok(id): name = id.name;
			case Err(e): _pe132 = e;
		}
		if (_pe132 != null) return Err(_pe132);
		var _perr48:Null<ParseError> = pr.errOf(pr.expectKind(TColon, "':'"));
		if (_perr48 != null) return Err(_perr48);
		var ty:TypeExpr = TyNamed([], [], pr.eofSpan);
		var _pe133:Null<ParseError> = null;
		switch (ParserTypes.parseTypeExpr(pr)) {
			case Ok(t): ty = t;
			case Err(e): _pe133 = e;
		}
		if (_pe133 != null) return Err(_pe133);
		var members:Array<IslandMember> = [];
		if (pr.eatKind(TLBrace)) {
			var _pe134:Null<ParseError> = null;
			switch (parseIslandMembers(pr)) {
				case Ok(ms): members = ms;
				case Err(e): _pe134 = e;
			}
			if (_pe134 != null) return Err(_pe134);
			var _perr49:Null<ParseError> = pr.errOf(pr.expectKind(TRBrace, "'}'"));
			if (_perr49 != null) return Err(_perr49);
		}
		pr.eatStmtSep();
		return Ok(DPlugin({name: name, ty: ty, members: members, span: pr.spanFrom(start, pr.prev().span)}));
	}

	public static function parseLoadDecl(pr:Parser):Result<TopDecl, ParseError> {
		var start = pr.advance().span; // load
		var pluginName = "";
		var _pe135:Null<ParseError> = null;
		switch (pr.expectIdent("plugin name")) {
			case Ok(id): pluginName = id.name;
			case Err(e): _pe135 = e;
		}
		if (_pe135 != null) return Err(_pe135);
		var _perr50:Null<ParseError> = pr.errOf(pr.expectKind(KInto, "'into'"));
		if (_perr50 != null) return Err(_perr50);
		var slotName = "";
		var _pe136:Null<ParseError> = null;
		switch (pr.expectIdent("slot name")) {
			case Ok(id): slotName = id.name;
			case Err(e): _pe136 = e;
		}
		if (_pe136 != null) return Err(_pe136);
		pr.eatStmtSep();
		return Ok(DLoad({pluginName: pluginName, slotName: slotName, span: pr.spanFrom(start, pr.prev().span)}));
	}

	public static function parseProjectDecl(pr:Parser):Result<TopDecl, ParseError> {
		var start = pr.advance().span; // project
		var entries:Array<FieldInit> = [];
		var _pe137:Null<ParseError> = null;
		switch (parseFieldInitBlock(pr)) {
			case Ok(es): entries = es;
			case Err(e): _pe137 = e;
		}
		if (_pe137 != null) return Err(_pe137);
		pr.eatStmtSep();
		return Ok(DProject({entries: entries, span: pr.spanFrom(start, pr.prev().span)}));
	}
}
