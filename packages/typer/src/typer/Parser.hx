package typer;

import typer.Ast.AnonFieldDecl;
import typer.Ast.AbstractDecl;
import typer.Ast.BinOp;
import typer.Ast.CatchClause;
import typer.Ast.ClassDecl;
import typer.Ast.EnumCtorDecl;
import typer.Ast.EnumDecl;
import typer.Ast.Expr;
import typer.Ast.ExprInterpPart;
import typer.Ast.ExprKind;
import typer.Ast.FieldAccess;
import typer.Ast.FieldDecl;
import typer.Ast.FieldKind;
import typer.Ast.FileAst;
import typer.Ast.FuncParam;
import typer.Ast.ImportDecl;
import typer.Ast.ImportMode;
import typer.Ast.InterfaceDecl;
import typer.Ast.MapEntry;
import typer.Ast.MetaEntry;
import typer.Ast.ObjectField;
import typer.Ast.Pattern;
import typer.Ast.PatternField;
import typer.Ast.SwitchCase;
import typer.Ast.TypeDecl;
import typer.Ast.TypeParamDecl;
import typer.Ast.TypeRef;
import typer.Ast.TypedefDecl;
import typer.Ast.UnOp;
import typer.Ast.UsingDecl;
import typer.Source.DiagCode;
import typer.Source.Diagnostic;
import typer.Source.Diagnostics;
import typer.Source.LineIndex;
import typer.Source.Span;
import typer.Token.InterpPart;
import typer.Token.Token;
import typer.Token.TokenKind;
import typer.Token.TokenUtil;

class Parser {
	final tokens:Array<Token>;
	final len:Int;
	final lineIndex:LineIndex;
	final diagnostics:Array<Diagnostic>;
	var pos:Int;
	var pendingGt:Int;
	var eofToken:Token;

	public function new(tokens:Array<Token>, lineIndex:LineIndex, diagnostics:Array<Diagnostic>) {
		this.tokens = tokens;
		this.len = tokens.length;
		this.lineIndex = lineIndex;
		this.diagnostics = diagnostics;
		this.pos = 0;
		this.pendingGt = 0;
		this.eofToken = if (tokens.length > 0) tokens[tokens.length - 1] else {
			kind: TKEof,
			span: LineIndex.emptySpan(lineIndex.fileIdx)
		};
	}

	public static function parseFile(
		tokens:Array<Token>,
		lineIndex:LineIndex,
		diagnostics:Array<Diagnostic>
	):FileAst {
		var parser = new Parser(tokens, lineIndex, diagnostics);
		return parser.runFile();
	}

	public static function parseExprFromTokens(
		tokens:Array<Token>,
		lineIndex:LineIndex,
		diagnostics:Array<Diagnostic>
	):Expr {
		var parser = new Parser(tokens, lineIndex, diagnostics);
		return parser.parseExpr();
	}

	function runFile():FileAst {
		var fileStart = curSpan();
		var pkg:Array<String> = [];
		var imports:Array<ImportDecl> = [];
		var usings:Array<UsingDecl> = [];
		var decls:Array<TypeDecl> = [];

		// Optional package declaration
		if (matchKind(TKPackage)) {
			if (!isKind(TKSemicolon)) {
				pkg = parseDotPath();
			}
			consumeSemi();
		}

		// Imports & usings (also allowed interspersed with metadata/declarations in some files)
		while (!isAtEnd()) {
			if (isKind(TKImport)) {
				imports.push(parseImport());
			} else if (isKind(TKUsing)) {
				usings.push(parseUsing());
			} else {
				break;
			}
		}

		var moduleFields:Array<FieldDecl> = [];
		var declOrder = 0;
		while (!isAtEnd()) {
			if (matchKind(TKSemicolon)) {
				continue;
			}
			if (isKind(TKImport)) {
				imports.push(parseImport());
				continue;
			}
			if (isKind(TKUsing)) {
				usings.push(parseUsing());
				continue;
			}
			var meta = parseMetaList();
			var isExtern = false;
			var isPrivate = false;
			var isFinal = false;
			var isEnumAbstract = false;

			var sawMod = true;
			while (sawMod) {
				switch (tokenTag(peekKind())) {
					case 24:
						isExtern = true;
						advance();
					case 17:
						isPrivate = true;
						advance();
					case 16 | 18 | 19 | 20 | 26 | 25 | 29:
						advance();
					case 21:
						isFinal = true;
						advance();
					case _:
						sawMod = false;
				}
			}

			switch (tokenTag(peekKind())) {
				case 9:
					decls.push(TDClass(parseClassDecl(meta, isExtern, isPrivate, isFinal, declOrder)));
					declOrder = declOrder + 1;
				case 10:
					decls.push(TDInterface(parseInterfaceDecl(meta, isExtern, isPrivate, declOrder)));
					declOrder = declOrder + 1;
				case 11:
					var enumTok = advance();
					if (isKind(TKAbstract)) {
						isEnumAbstract = true;
						decls.push(TDAbstract(parseAbstractDecl(meta, isExtern, isPrivate, isEnumAbstract, enumTok.span, declOrder)));
					} else {
						decls.push(TDEnum(parseEnumDecl(meta, isExtern, isPrivate, enumTok.span, declOrder)));
					}
					declOrder = declOrder + 1;
				case 12:
					var absTok = advance();
					if (isKind(TKClass)) {
						decls.push(TDClass(parseClassDecl(meta, isExtern, isPrivate, isFinal, declOrder)));
					} else {
						decls.push(TDAbstract(parseAbstractDeclAfterKw(meta, isExtern, isPrivate, false, absTok.span, declOrder)));
					}
					declOrder = declOrder + 1;
				case 13:
					decls.push(TDTypedef(parseTypedefDecl(meta, isExtern, isPrivate, declOrder)));
					declOrder = declOrder + 1;
				case 22 | 23:
					var mf = parseFieldRest(meta, false, isPrivate, false, false, false, false, isExtern, isFinal, false, declOrder);
					if (mf != null) {
						moduleFields.push({
							name: mf.name,
							meta: mf.meta,
							isPublic: mf.isPublic,
							isPrivate: mf.isPrivate,
							isStatic: true,
							isInline: mf.isInline,
							isMacro: mf.isMacro,
							isOverride: mf.isOverride,
							isExtern: mf.isExtern,
							isFinal: mf.isFinal,
							isOverload: mf.isOverload,
							kind: mf.kind,
							declOrder: mf.declOrder,
							span: mf.span
						});
					}
					declOrder = declOrder + 1;
				case 109:
					break;
				case _:
					reportExpected("type declaration");
					advance();
			}
		}

		if (moduleFields.length > 0) {
			var normPath = StringTools.replace(lineIndex.filePath, "\\", "/");
			var slashIdx = normPath.lastIndexOf("/");
			var baseFile = slashIdx >= 0 ? normPath.substr(slashIdx + 1) : normPath;
			var dotIdx = baseFile.lastIndexOf(".");
			var modBase = dotIdx >= 0 ? baseFile.substr(0, dotIdx) : baseFile;
			decls.push(TDClass({
				name: modBase + "_Fields_",
				meta: [],
				isExtern: false,
				isPrivate: true,
				isFinal: false,
				typeParams: [],
				superClass: null,
				interfaces: [],
				fields: moduleFields,
				declOrder: declOrder,
				span: mergeSpan(fileStart, curSpan())
			}));
		}

		return {
			fileIdx: lineIndex.fileIdx,
			filePath: lineIndex.filePath,
			pkg: pkg,
			imports: imports,
			usings: usings,
			decls: decls,
			span: mergeSpan(fileStart, curSpan())
		};
	}

	function parseImport():ImportDecl {
		var start = advance().span;
		var path:Array<String> = [];
		var mode = IMNormal;

		if (isIdentLike()) {
			path.push(readIdentName());
			while (matchKind(TKDot)) {
				if (matchKind(TKStar)) {
					mode = IMAll;
					break;
				} else if (isIdentLike()) {
					path.push(readIdentName());
				} else {
					reportExpected("identifier or '*' in import");
					break;
				}
			}
		} else if (matchKind(TKStar)) {
			mode = IMAll;
		} else {
			reportExpected("import path");
		}

		if (mode == IMNormal) {
			if (isKind(TKIn)) {
				advance();
				mode = IMAlias(readIdentName());
			} else if (isIdentNamed("as")) {
				advance();
				mode = IMAlias(readIdentName());
			}
		}

		var end = curSpan();
		consumeSemi();
		return {
			path: path,
			mode: mode,
			span: mergeSpan(start, end)
		};
	}

	function parseUsing():UsingDecl {
		var start = advance().span;
		var path = parseDotPath();
		var end = curSpan();
		consumeSemi();
		return {
			path: path,
			span: mergeSpan(start, end)
		};
	}

	function parseDotPath():Array<String> {
		var parts:Array<String> = [];
		if (isIdentLike()) {
			parts.push(readIdentName());
			while (matchKind(TKDot)) {
				if (isIdentLike()) {
					parts.push(readIdentName());
				} else {
					reportExpected("identifier after '.'");
					break;
				}
			}
		}
		return parts;
	}

	function parseMetaList():Array<MetaEntry> {
		var metas:Array<MetaEntry> = [];
		while (isKind(TKAt) || isKind(TKAtColon)) {
			metas.push(parseMetaEntry());
		}
		return metas;
	}

	function parseMetaEntry():MetaEntry {
		var startTok = advance();
		var _tag = tokenTag(startTok.kind);
		var isColon = false;
		if (_tag == 55) { isColon = true; }
		else { isColon = false; }
		var name = "";
		if (isIdentLike()) {
			name = readIdentName();
			while (matchKind(TKDot)) {
				if (isIdentLike()) {
					name = name + "." + readIdentName();
				}
			}
		} else {
			reportExpected("metadata name");
		}
		var params:Array<Expr> = [];
		var endSpan = curSpan();
		if (matchKind(TKLParen)) {
			if (!isKind(TKRParen)) {
				params.push(parseExpr());
				while (matchKind(TKComma)) {
					if (isKind(TKRParen)) {
						break;
					}
					params.push(parseExpr());
				}
			}
			endSpan = expectKind(TKRParen, "')'").span;
		}
		return {
			name: name,
			isColon: isColon,
			params: params,
			span: mergeSpan(startTok.span, endSpan)
		};
	}

	function parseTypeParamDecls():Array<TypeParamDecl> {
		var list:Array<TypeParamDecl> = [];
		if (!matchKind(TKLt)) {
			return list;
		}
		if (!isKindGt()) {
			while (true) {
				var start = curSpan();
				var meta = parseMetaList();
				var name = readIdentName();
				var constraints:Array<TypeRef> = [];
				if (matchKind(TKColon)) {
					if (matchKind(TKLParen)) {
						if (!isKind(TKRParen)) {
							constraints.push(parseTypeRef());
							while (matchKind(TKComma)) {
								if (isKind(TKRParen)) {
									break;
								}
								constraints.push(parseTypeRef());
							}
						}
						expectKind(TKRParen, "')'");
					} else {
						constraints.push(parseTypeRef());
					}
				}
				var defaultType:Null<TypeRef> = null;
				if (matchKind(TKEq)) {
					defaultType = parseTypeRef();
				}
				list.push({
					name: name,
					constraints: constraints,
					defaultType: defaultType,
					meta: meta,
					span: mergeSpan(start, curSpan())
				});
				if (!matchKind(TKComma)) {
					break;
				}
				if (isKindGt()) {
					break;
				}
			}
		}
		expectGt();
		return list;
	}

	function parseClassDecl(
		meta:Array<MetaEntry>,
		isExtern:Bool,
		isPrivate:Bool,
		isFinal:Bool,
		declOrder:Int
	):ClassDecl {
		var start = advance().span; // 'class'
		var name = readIdentName();
		var typeParams = parseTypeParamDecls();
		var superClass:Null<TypeRef> = null;
		var interfaces:Array<TypeRef> = [];

		while (true) {
			if (matchKind(TKExtends)) {
				var ref = parseTypeRef();
				if (superClass == null) {
					superClass = ref;
				} else {
					interfaces.push(ref);
				}
				while (matchKind(TKComma)) {
					interfaces.push(parseTypeRef());
				}
			} else if (matchKind(TKImplements)) {
				interfaces.push(parseTypeRef());
				while (matchKind(TKComma)) {
					interfaces.push(parseTypeRef());
				}
			} else {
				break;
			}
		}

		var fields = parseFieldBlock();
		return {
			name: name,
			meta: meta,
			isExtern: isExtern,
			isPrivate: isPrivate,
			isFinal: isFinal,
			typeParams: typeParams,
			superClass: superClass,
			interfaces: interfaces,
			fields: fields,
			declOrder: declOrder,
			span: mergeSpan(start, curSpan())
		};
	}

	function parseInterfaceDecl(
		meta:Array<MetaEntry>,
		isExtern:Bool,
		isPrivate:Bool,
		declOrder:Int
	):InterfaceDecl {
		var start = advance().span; // 'interface'
		var name = readIdentName();
		var typeParams = parseTypeParamDecls();
		var superInterfaces:Array<TypeRef> = [];

		while (matchKind(TKExtends)) {
			superInterfaces.push(parseTypeRef());
			while (matchKind(TKComma)) {
				superInterfaces.push(parseTypeRef());
			}
		}

		var fields = parseFieldBlock();
		return {
			name: name,
			meta: meta,
			isExtern: isExtern,
			isPrivate: isPrivate,
			typeParams: typeParams,
			superInterfaces: superInterfaces,
			fields: fields,
			declOrder: declOrder,
			span: mergeSpan(start, curSpan())
		};
	}

	function parseEnumDecl(
		meta:Array<MetaEntry>,
		isExtern:Bool,
		isPrivate:Bool,
		start:Span,
		declOrder:Int
	):EnumDecl {
		var name = readIdentName();
		var typeParams = parseTypeParamDecls();
		var ctors:Array<EnumCtorDecl> = [];
		expectKind(TKLBrace, "'{'");
		var ctorOrder = 0;
		while (!isKind(TKRBrace) && !isAtEnd()) {
			if (matchKind(TKSemicolon)) {
				continue;
			}
			var cStart = curSpan();
			var cMeta = parseMetaList();
			if (isKind(TKRBrace)) {
				break;
			}
			var cName = readIdentName();
			var params:Array<FuncParam> = [];
			if (matchKind(TKLParen)) {
				params = parseFuncParams();
			}
			// Optional GADT return type annotation `: EnumType<...>`
			if (matchKind(TKColon)) {
				parseTypeRef();
			}
			consumeSemi();
			ctors.push({
				name: cName,
				meta: cMeta,
				params: params,
				declOrder: ctorOrder,
				span: mergeSpan(cStart, curSpan())
			});
			ctorOrder = ctorOrder + 1;
		}
		var end = expectKind(TKRBrace, "'}'").span;
		return {
			name: name,
			meta: meta,
			isExtern: isExtern,
			isPrivate: isPrivate,
			typeParams: typeParams,
			ctors: ctors,
			declOrder: declOrder,
			span: mergeSpan(start, end)
		};
	}

	function parseAbstractDecl(
		meta:Array<MetaEntry>,
		isExtern:Bool,
		isPrivate:Bool,
		isEnum:Bool,
		start:Span,
		declOrder:Int
	):AbstractDecl {
		advance(); // 'abstract'
		return parseAbstractDeclAfterKw(meta, isExtern, isPrivate, isEnum, start, declOrder);
	}

	function parseAbstractDeclAfterKw(
		meta:Array<MetaEntry>,
		isExtern:Bool,
		isPrivate:Bool,
		isEnum:Bool,
		start:Span,
		declOrder:Int
	):AbstractDecl {
		var name = readIdentName();
		var typeParams = parseTypeParamDecls();
		var underlying:Null<TypeRef> = null;
		if (matchKind(TKLParen)) {
			underlying = parseTypeRef();
			expectKind(TKRParen, "')'");
		}
		var fromTypes:Array<TypeRef> = [];
		var toTypes:Array<TypeRef> = [];
		while (true) {
			if (matchKind(TKFrom)) {
				fromTypes.push(parseTypeRef());
			} else if (matchKind(TKTo)) {
				toTypes.push(parseTypeRef());
			} else {
				break;
			}
		}
		var fields = parseFieldBlock();
		return {
			name: name,
			meta: meta,
			isExtern: isExtern,
			isPrivate: isPrivate,
			isEnum: isEnum,
			typeParams: typeParams,
			underlying: underlying,
			fromTypes: fromTypes,
			toTypes: toTypes,
			fields: fields,
			declOrder: declOrder,
			span: mergeSpan(start, curSpan())
		};
	}

	function parseTypedefDecl(
		meta:Array<MetaEntry>,
		isExtern:Bool,
		isPrivate:Bool,
		declOrder:Int
	):TypedefDecl {
		var start = advance().span; // 'typedef'
		var name = readIdentName();
		var typeParams = parseTypeParamDecls();
		expectKind(TKEq, "'='");
		var target = parseTypeRef();
		consumeSemi();
		return {
			name: name,
			meta: meta,
			isExtern: isExtern,
			isPrivate: isPrivate,
			typeParams: typeParams,
			target: target,
			declOrder: declOrder,
			span: mergeSpan(start, curSpan())
		};
	}

	function parseFieldBlock():Array<FieldDecl> {
		var fields:Array<FieldDecl> = [];
		expectKind(TKLBrace, "'{'");
		var order = 0;
		while (!isKind(TKRBrace) && !isAtEnd()) {
			if (matchKind(TKSemicolon)) {
				continue;
			}
			var meta = parseMetaList();
			if (isKind(TKRBrace)) {
				break;
			}
			var isPublic = false;
			var isPrivate = false;
			var isStatic = false;
			var isInline = false;
			var isMacro = false;
			var isOverride = false;
			var isExtern = false;
			var isFinal = false;
			var isOverload = false;

			var sawMod = true;
			while (sawMod) {
				switch (tokenTag(peekKind())) {
					case 16:
						isPublic = true;
						advance();
					case 17:
						isPrivate = true;
						advance();
					case 18:
						isStatic = true;
						advance();
					case 19:
						isInline = true;
						advance();
					case 20:
						isOverride = true;
						advance();
					case 24:
						isExtern = true;
						advance();
					case 21:
						// Could be modifier on var/function OR the field keyword itself (`final x:Int;`)
						if (isFinalModifierAhead()) {
							isFinal = true;
							advance();
						} else {
							sawMod = false;
						}
					case 29:
						isOverload = true;
						advance();
					case 26:
						isMacro = true;
						advance();
					case 25 | 12:
						advance();
					case _:
						sawMod = false;
				}
			}

			var field = parseFieldRest(meta, isPublic, isPrivate, isStatic, isInline, isMacro, isOverride, isExtern, isFinal, isOverload, order);
			if (field != null) {
				fields.push(field);
				order = order + 1;
			}
		}
		expectKind(TKRBrace, "'}'");
		return fields;
	}

	function isFinalModifierAhead():Bool {
		if (pos + 1 >= len) {
			return false;
		}
		return switch (tokenTag(tokens[pos + 1].kind)) {
			case 23 | 22 | 16 | 17 | 18 | 19 | 20 | 24 | 25 | 26 | 29 | 12: true;
			case _: false;
		};
	}

	function parseFieldRest(
		meta:Array<MetaEntry>,
		isPublic:Bool,
		isPrivate:Bool,
		isStatic:Bool,
		isInline:Bool,
		isMacro:Bool,
		isOverride:Bool,
		isExtern:Bool,
		isFinal:Bool,
		isOverload:Bool,
		declOrder:Int
	):Null<FieldDecl> {
		var start = curSpan();
		switch (tokenTag(peekKind())) {
			case 22:
				advance();
				var name = readIdentName();
				var getAcc = FADefault;
				var setAcc = FADefault;
				if (matchKind(TKLParen)) {
					getAcc = parseFieldAccess();
					expectKind(TKComma, "','");
					setAcc = parseFieldAccess();
					expectKind(TKRParen, "')'");
				}
				var ty:Null<TypeRef> = null;
				if (matchKind(TKColon)) {
					ty = parseTypeRef();
				}
				var init:Null<Expr> = null;
				if (matchKind(TKEq)) {
					init = parseExpr();
				}
				consumeSemi();
				return {
					name: name,
					meta: meta,
					isPublic: isPublic,
					isPrivate: isPrivate,
					isStatic: isStatic,
					isInline: isInline,
					isMacro: isMacro,
					isOverride: isOverride,
					isExtern: isExtern,
					isFinal: isFinal,
					isOverload: isOverload,
					kind: FKVar(getAcc, setAcc, ty, init),
					declOrder: declOrder,
					span: mergeSpan(start, curSpan())
				};
			case 21:
				advance();
				var name = readIdentName();
				var ty:Null<TypeRef> = null;
				if (matchKind(TKColon)) {
					ty = parseTypeRef();
				}
				var init:Null<Expr> = null;
				if (matchKind(TKEq)) {
					init = parseExpr();
				}
				consumeSemi();
				return {
					name: name,
					meta: meta,
					isPublic: isPublic,
					isPrivate: isPrivate,
					isStatic: isStatic,
					isInline: isInline,
					isMacro: isMacro,
					isOverride: isOverride,
					isExtern: isExtern,
					isFinal: true,
					isOverload: isOverload,
					kind: FKFinal(ty, init),
					declOrder: declOrder,
					span: mergeSpan(start, curSpan())
				};
			case 23:
			advance();
			var name:String;
			if (isKind(TKNew)) {
				advance();
				name = "new";
			} else {
				name = readIdentName();
			}
			var typeParams = parseTypeParamDecls();
			expectKind(TKLParen, "'('");
			var params = parseFuncParams();
			var retTy:Null<TypeRef> = null;
			if (matchKind(TKColon)) {
				retTy = parseTypeRef();
			}
			var body:Null<Expr> = null;
			if (matchKind(TKSemicolon)) {
				body = null;
			} else if (isKind(TKLBrace)) {
				body = parseBlockExpr();
			} else if (!isKind(TKRBrace) && !isAtEnd()) {
				body = parseExpr();
				consumeSemi();
			}
			return {
				name: name,
				meta: meta,
				isPublic: isPublic,
				isPrivate: isPrivate,
				isStatic: isStatic,
				isInline: isInline,
				isMacro: isMacro,
				isOverride: isOverride,
				isExtern: isExtern,
				isFinal: isFinal,
				isOverload: isOverload,
				kind: FKFunc(typeParams, params, retTy, body),
				declOrder: declOrder,
				span: mergeSpan(start, curSpan())
			};
			default:
				reportExpected("field declaration ('var', 'final', or 'function')");
				advance();
				return null;
		}
	}

	function parseFieldAccess():FieldAccess {
		if (matchKind(TKDefault)) {
			return FADefault;
		}
		if (matchKind(TKNull)) {
			return FANull;
		}
		if (matchKind(TKDynamic)) {
			return FADynamic;
		}
		var name = readIdentName();
		if (name == "get") return FAGet;
		if (name == "set") return FASet;
		if (name == "never") return FANever;
		if (name == "default") return FADefault;
		if (name == "null") return FANull;
		if (name == "dynamic") return FADynamic;
		return FADefault;
	}

	function parseFuncParams():Array<FuncParam> {
		var params:Array<FuncParam> = [];
		if (matchKind(TKRParen)) {
			return params;
		}
		while (!isKind(TKRParen) && !isAtEnd()) {
			var pStart = curSpan();
			var meta = parseMetaList();
			var hasQuestionMark = matchKind(TKQuestion);
			var isOptional = hasQuestionMark;
			var isRest = matchKind(TKInterval);
			var name = readIdentName();
			var ty:Null<TypeRef> = null;
			if (matchKind(TKColon)) {
				ty = parseTypeRef();
			}
			var defExpr:Null<Expr> = null;
			if (matchKind(TKEq)) {
				defExpr = parseExpr();
				isOptional = true;
			}
			params.push({
				name: name,
				meta: meta,
				isOptional: isOptional,
				hasQuestionMark: hasQuestionMark,
				isRest: isRest,
				ty: ty,
				defaultExpr: defExpr,
				span: mergeSpan(pStart, curSpan())
			});
			if (!matchKind(TKComma)) {
				break;
			}
		}
		expectKind(TKRParen, "')'");
		return params;
	}

	function appendFuncArrow(
		start:Span,
		args:Array<TypeRef>,
		argNames:Array<Null<String>>,
		moreArgs:Array<TypeRef>,
		moreNames:Array<Null<String>>,
		ret:TypeRef
	):TypeRef {
		var i = 0;
		while (i < moreArgs.length) {
			args.push(moreArgs[i]);
			argNames.push(moreNames[i]);
			i = i + 1;
		}
		return TRFunction(args, argNames, ret, mergeSpan(start, curSpan()));
	}

	function parseTypeRef():TypeRef {
		var start = curSpan();
		var first = parseTypeAtom();

		// Function arrow: A -> B -> C
		if (matchKind(TKArrow)) {
			var args:Array<TypeRef> = [first];
			var argNames:Array<Null<String>> = [null];
			var rhs = parseTypeRef();
			var out:TypeRef = switch (rhs) {
				case TRFunction(moreArgs, moreNames, ret, _):
					appendFuncArrow(start, args, argNames, moreArgs, moreNames, ret);
				case TRPath(_, _, _, _, _):
					TRFunction(args, argNames, rhs, mergeSpan(start, curSpan()));
				case TRAnon(_, _):
					TRFunction(args, argNames, rhs, mergeSpan(start, curSpan()));
				case TRIntersection(_, _):
					TRFunction(args, argNames, rhs, mergeSpan(start, curSpan()));
				case TROptional(_, _):
					TRFunction(args, argNames, rhs, mergeSpan(start, curSpan()));
				case TRParent(_, _):
					TRFunction(args, argNames, rhs, mergeSpan(start, curSpan()));
			};
			return out;
		}

		// Intersection: A & B & C
		if (isKind(TKAmp)) {
			var parts:Array<TypeRef> = [first];
			while (matchKind(TKAmp)) {
				parts.push(parseTypeAtom());
			}
			return TRIntersection(parts, mergeSpan(start, curSpan()));
		}

		return first;
	}

	function parseTypeAtom():TypeRef {
		var start = curSpan();

		if (matchKind(TKQuestion)) {
			var inner = parseTypeAtom();
			return TROptional(inner, mergeSpan(start, curSpan()));
		}

		// Parenthesized type OR function type `(a:Int, b:String) -> Ret` OR `() -> Ret`
		if (matchKind(TKLParen)) {
			if (matchKind(TKRParen)) {
				expectKind(TKArrow, "'->'");
				var ret = parseTypeRef();
				return TRFunction([], [], ret, mergeSpan(start, curSpan()));
			}
			if (isNamedFuncTypeArgAhead()) {
				var args:Array<TypeRef> = [];
				var argNames:Array<Null<String>> = [];
				while (!isKind(TKRParen) && !isAtEnd()) {
					var isOpt = matchKind(TKQuestion);
					var aName = readIdentName();
					expectKind(TKColon, "':'");
					var aTy = parseTypeRef();
					if (isOpt) {
						aTy = TROptional(aTy, typeRefSpan(aTy));
					}
					args.push(aTy);
					argNames.push(aName);
					if (!matchKind(TKComma)) {
						break;
					}
				}
				expectKind(TKRParen, "')'");
				expectKind(TKArrow, "'->'");
				var ret = parseTypeRef();
				return TRFunction(args, argNames, ret, mergeSpan(start, curSpan()));
			}
			var firstTy = parseTypeRef();
			if (matchKind(TKComma)) {
				var args:Array<TypeRef> = [firstTy];
				var argNames:Array<Null<String>> = [null];
				while (!isKind(TKRParen) && !isAtEnd()) {
					args.push(parseTypeRef());
					argNames.push(null);
					if (!matchKind(TKComma)) {
						break;
					}
				}
				expectKind(TKRParen, "')'");
				expectKind(TKArrow, "'->'");
				var ret = parseTypeRef();
				return TRFunction(args, argNames, ret, mergeSpan(start, curSpan()));
			}
			expectKind(TKRParen, "')'");
			if (matchKind(TKArrow)) {
				var ret = parseTypeRef();
				return TRFunction([firstTy], [null], ret, mergeSpan(start, curSpan()));
			}
			return TRParent(firstTy, mergeSpan(start, curSpan()));
		}

		// Anonymous structural type `{ ... }`
		if (matchKind(TKLBrace)) {
			var fields:Array<AnonFieldDecl> = [];
			var bases:Array<TypeRef> = [];
			while (!isKind(TKRBrace) && !isAtEnd()) {
				if (matchKind(TKSemicolon) || matchKind(TKComma)) {
					continue;
				}
				// Extension syntax `{ > BaseType, field:T }`
				if (matchKind(TKGt)) {
					bases.push(parseTypeRef());
					matchKind(TKComma);
					continue;
				}
				parseMetaList();
				while (matchKind(TKPublic) || matchKind(TKPrivate) || matchKind(TKStatic)) {
				}
				var fStart = curSpan();
				var isOpt = matchKind(TKQuestion);
				var isFinal = false;
				if (matchKind(TKFinal)) {
					isFinal = true;
				} else if (matchKind(TKVar)) {
					var fName = readIdentName();
					if (matchKind(TKLParen)) {
						parseFieldAccess();
						expectKind(TKComma, "','");
						parseFieldAccess();
						expectKind(TKRParen, "')'");
					}
					expectKind(TKColon, "':'");
					var fTy = parseTypeRef();
					fields.push({
						name: fName,
						isOptional: isOpt,
						isFinal: false,
						ty: fTy,
						span: mergeSpan(fStart, curSpan())
					});
					matchKind(TKComma);
					matchKind(TKSemicolon);
					continue;
				} else if (matchKind(TKFunction)) {
					var fName = readIdentName();
					parseTypeParamDecls();
					expectKind(TKLParen, "'('");
					var params = parseFuncParams();
					expectKind(TKColon, "':'");
					var ret = parseTypeRef();
					var fnArgs:Array<TypeRef> = [];
					var fnNames:Array<Null<String>> = [];
					var k = 0;
					while (k < params.length) {
						var p = params[k];
						var pt = if (p.ty != null) {
							p.ty;
						} else {
							reportExpected("parameter type annotation");
							makePathType("__Error__", p.span);
						};
						fnArgs.push(pt);
						fnNames.push(p.name);
						k = k + 1;
					}
					fields.push({
						name: fName,
						isOptional: isOpt,
						isFinal: false,
						ty: TRFunction(fnArgs, fnNames, ret, mergeSpan(fStart, curSpan())),
						span: mergeSpan(fStart, curSpan())
					});
					matchKind(TKComma);
					matchKind(TKSemicolon);
					continue;
				}
				var fName = readIdentName();
				if (fName == "") {
					advance();
					continue;
				}
				expectKind(TKColon, "':'");
				var fTy = parseTypeRef();
				fields.push({
					name: fName,
					isOptional: isOpt,
					isFinal: isFinal,
					ty: fTy,
					span: mergeSpan(fStart, curSpan())
				});
				matchKind(TKComma);
				matchKind(TKSemicolon);
			}
			var end = expectKind(TKRBrace, "'}'").span;
			var anon = TRAnon(fields, mergeSpan(start, end));
			if (bases.length > 0) {
				bases.push(anon);
				return TRIntersection(bases, mergeSpan(start, end));
			}
			return anon;
		}

		// Path type: `a.b.C<T1, T2>` or `Dynamic`
		if (matchKind(TKDynamic)) {
			var params = parseTypeArgs();
			return TRPath([], "Dynamic", null, params, mergeSpan(start, curSpan()));
		}

		var segments:Array<String> = [];
		if (isIdentLike()) {
			segments.push(readIdentName());
			while (matchKind(TKDot)) {
				if (isIdentLike()) {
					segments.push(readIdentName());
				} else {
					reportExpected("type name after '.'");
					break;
				}
			}
		} else {
			reportExpected("type");
			return makePathType("__Error__", start);
		}

		var pack:Array<String> = [];
		var name = "";
		var sub:Null<String> = null;
		if (segments.length == 1) {
			name = segments[0];
		} else {
			var lastIdx = segments.length - 1;
			var prevIdx = lastIdx - 1;
			var prev = segments[prevIdx];
			var hasSub = isUpperStart(prev);
			if (hasSub) {
				sub = segments[lastIdx];
				name = prev;
				var i = 0;
				while (i < prevIdx) {
					pack.push(segments[i]);
					i = i + 1;
				}
			} else {
				name = segments[lastIdx];
				var i = 0;
				while (i < lastIdx) {
					pack.push(segments[i]);
					i = i + 1;
				}
			}
		}

		var params = parseTypeArgs();
		return TRPath(pack, name, sub, params, mergeSpan(start, curSpan()));
	}

	function parseTypeArgs():Array<TypeRef> {
		var args:Array<TypeRef> = [];
		if (!matchKind(TKLt)) {
			return args;
		}
		if (!isKindGt()) {
			args.push(parseTypeArg());
			while (matchKind(TKComma)) {
				if (isKindGt()) {
					break;
				}
				args.push(parseTypeArg());
			}
		}
		expectGt();
		return args;
	}

	function parseTypeArg():TypeRef {
		// In Haxe, type args can occasionally be constant expressions (e.g. `@:const`)
		return parseTypeRef();
	}

	function isNamedFuncTypeArgAhead():Bool {
		var look = pos;
		if (look < len && tokenTag(tokens[look].kind) == 96) {
			look = look + 1;
		}
		if (look + 1 < len && isTokenIdentLike(tokens[look].kind)) {
			var _tag = tokenTag(tokens[look + 1].kind);
			if (_tag == 100) return true;
			return false;
		}
		return false;
	}

	// =========================================================================
	// Pratt Expression Parser
	// =========================================================================

	function parseExpr():Expr {
		return parseAssign();
	}

	function parseAssign():Expr {
		var lhs = parseTernary();
		var assignOp = matchAssignOp();
		if (assignOp != null) {
			var rhs = parseAssign();
			return makeExpr(EBinOp(assignOp, lhs, rhs), mergeSpan(lhs.span, rhs.span));
		}
		return lhs;
	}

	function matchAssignOp():Null<BinOp> {
		return switch (tokenTag(peekKind())) {
			case 80: advance(); BOAssign;
			case 81: advance(); BOAssignOp(BOAdd);
			case 82: advance(); BOAssignOp(BOSub);
			case 83: advance(); BOAssignOp(BOMul);
			case 84: advance(); BOAssignOp(BODiv);
			case 85: advance(); BOAssignOp(BOMod);
			case 86: advance(); BOAssignOp(BOBitAnd);
			case 87: advance(); BOAssignOp(BOBitOr);
			case 88: advance(); BOAssignOp(BOBitXor);
			case 89: advance(); BOAssignOp(BOShl);
			case 90: advance(); BOAssignOp(BOShr);
			case 91: advance(); BOAssignOp(BOUShr);
			case 92: advance(); BOAssignOp(BONullCoalesce);
			case _: null;
		};
	}

	function parseTernary():Expr {
		var cond = parseBinary(1);
		if (matchKind(TKQuestion)) {
			var thenExpr = parseExpr();
			expectKind(TKColon, "':' in ternary expression");
			var elseExpr = parseExpr();
			return makeExpr(ETernary(cond, thenExpr, elseExpr), mergeSpan(cond.span, elseExpr.span));
		}
		return cond;
	}

	function parseBinary(minPrec:Int):Expr {
		var lhs = parseUnary();
		while (true) {
			if (minPrec <= 9 && isIdentNamed("is")) {
				advance();
				var ty = parseTypeAtom();
				lhs = makeExpr(ETypeCheck(lhs, ty), mergeSpan(lhs.span, typeRefSpan(ty)));
				continue;
			}
			var prec = binPrec(peekKind());
			if (prec < minPrec) {
				break;
			}
			var op = peekBinOp();
			if (op == null) {
				break;
			}
			advance();
			var rhs = parseBinary(prec + 1);
			lhs = makeExpr(EBinOp(op, lhs, rhs), mergeSpan(lhs.span, rhs.span));
		}
		return lhs;
	}

	function binPrec(kind:TokenKind):Int {
		return switch (tokenTag(kind)) {
			case 95: 1;
			case 67: 2;
			case 66: 3;
			case 79: 4;
			case 68 | 69: 5;
			case 70 | 71 | 72 | 73 | 36: 6;
			case 62: 7;
			case 63: 8;
			case 61: 9;
			case 74 | 75 | 76: 10;
			case 56 | 57: 11;
			case 58 | 59 | 60: 12;
			case _: 0;
		};
	}

	function peekBinOp():Null<BinOp> {
		return switch (tokenTag(peekKind())) {
			case 95: BOInterval;
			case 67: BOOr;
			case 66: BOAnd;
			case 79: BONullCoalesce;
			case 62: BOBitOr;
			case 63: BOBitXor;
			case 61: BOBitAnd;
			case 68: BOEq;
			case 69: BONe;
			case 70: BOLt;
			case 71: BOLe;
			case 72: BOGt;
			case 73: BOGe;
			case 36: BOIn;
			case 74: BOShl;
			case 75: BOShr;
			case 76: BOUShr;
			case 56: BOAdd;
			case 57: BOSub;
			case 58: BOMul;
			case 59: BODiv;
			case 60: BOMod;
			case _: null;
		};
	}

	function parseUnary():Expr {
		var start = curSpan();
		switch (tokenTag(peekKind())) {
			case 57:
				advance();
				var operand = parseUnary();
				return makeExpr(EUnOp(UONeg, false, operand), mergeSpan(start, operand.span));
			case 65:
				advance();
				var operand = parseUnary();
				return makeExpr(EUnOp(UONot, false, operand), mergeSpan(start, operand.span));
			case 64:
				advance();
				var operand = parseUnary();
				return makeExpr(EUnOp(UOBitNot, false, operand), mergeSpan(start, operand.span));
			case 77:
				advance();
				var operand = parseUnary();
				return makeExpr(EUnOp(UOInc, false, operand), mergeSpan(start, operand.span));
			case 78:
				advance();
				var operand = parseUnary();
				return makeExpr(EUnOp(UODec, false, operand), mergeSpan(start, operand.span));
			case 95:
				advance();
				var operand = parseUnary();
				return makeExpr(EUnOp(UOSpread, false, operand), mergeSpan(start, operand.span));
			case 46:
				advance();
				if (matchKind(TKLParen)) {
					var inner = parseExpr();
					var ty:Null<TypeRef> = null;
					if (matchKind(TKComma)) {
						ty = parseTypeRef();
					}
					var end = expectKind(TKRParen, "')'").span;
					return parsePostfix(makeExpr(ECast(inner, ty), mergeSpan(start, end)));
				}
				var inner = parseUnary();
				return makeExpr(ECast(inner, null), mergeSpan(start, inner.span));
			case 47:
				advance();
				var inner = parseUnary();
				return makeExpr(EUntyped(inner), mergeSpan(start, inner.span));
			case 54 | 55:
				var meta = parseMetaEntry();
				var inner = parseUnary();
				return makeExpr(EMeta(meta, inner), mergeSpan(meta.span, inner.span));
			case 26:
				advance();
				var inner = parseUnary();
				return makeExpr(EMeta({
					name: "macro",
					isColon: false,
					params: [],
					span: start
				}, inner), mergeSpan(start, inner.span));
			case _:
				return parsePostfix(parsePrimary());
		}
	}

	function parsePostfix(expr:Expr):Expr {
		switch (expr.kind) {
			case EWhile(_, _, false) | EFor(_, _, _) | EBlock(_):
				return expr;
			case _:
		}
		var cur = expr;
		while (true) {
			switch (tokenTag(peekKind())) {
				case 98:
					advance();
					var name = readIdentName();
					cur = makeExpr(EField(cur, name, false), mergeSpan(cur.span, curSpan()));
				case 97:
					advance();
					var name = readIdentName();
					cur = makeExpr(EField(cur, name, true), mergeSpan(cur.span, curSpan()));
				case 104:
					advance();
					var idx = parseExpr();
					var end = expectKind(TKRBracket, "']'").span;
					cur = makeExpr(EIndex(cur, idx), mergeSpan(cur.span, end));
				case 102:
					advance();
					var args = parseCallArgs();
					cur = makeExpr(ECall(cur, args), mergeSpan(cur.span, curSpan()));
				case 77:
					var tok = advance();
					cur = makeExpr(EUnOp(UOInc, true, cur), mergeSpan(cur.span, tok.span));
				case 78:
					var tok = advance();
					cur = makeExpr(EUnOp(UODec, true, cur), mergeSpan(cur.span, tok.span));
				case _:
					break;
			}
		}
		return cur;
	}

	function parseCallArgs():Array<Expr> {
		var args:Array<Expr> = [];
		if (matchKind(TKRParen)) {
			return args;
		}
		args.push(parseExpr());
		while (matchKind(TKComma)) {
			if (isKind(TKRParen)) {
				break;
			}
			args.push(parseExpr());
		}
		expectKind(TKRParen, "')'");
		return args;
	}

	function parsePrimary():Expr {
		var tok = peek();
		var start = tok.span;
		switch (tokenTag(tok.kind)) {
			case 1:
				advance();
				return extractPrimaryInt(tok.kind, start);
			case 2:
				advance();
				return extractPrimaryFloat(tok.kind, start);
			case 3:
				advance();
				return extractPrimaryString(tok.kind, start);
			case 4:
				advance();
				return extractPrimaryInterpString(tok.kind, start);
			case 5:
				advance();
				return extractPrimaryRegex(tok.kind, start);
			case 50:
				advance();
				return makeExpr(EBool(true), start);
			case 51:
				advance();
				return makeExpr(EBool(false), start);
			case 52:
				advance();
				return makeExpr(ENull, start);
			case 48:
				advance();
				return makeExpr(EThis, start);
			case 49:
				advance();
				return makeExpr(ESuper, start);
			case 0:
				advance();
				return parsePrimaryIdent(extractIdentName(tok.kind), start);
			case 27:
				advance();
				return makeExpr(EIdent("from"), start);
			case 28:
				advance();
				return makeExpr(EIdent("to"), start);
			case 53:
				advance();
				return makeExpr(EIdent("operator"), start);
			case 29:
				advance();
				return makeExpr(EIdent("overload"), start);
			case 102:
				return parseParenOrArrow(start);
			case 106:
				return parseBlockOrObject(start);
			case 104:
				return parseArrayOrMap(start);
			case 45:
				return parseNewExpr(start);
			case 30:
				return parseIfExpr(start);
			case 32:
				return parseSwitchExpr(start);
			case 35:
				return parseForExpr(start);
			case 37:
				return parseWhileExpr(start);
			case 38:
				return parseDoWhileExpr(start);
			case 42:
				return parseTryExpr(start);
			case 44:
				advance();
				var val = parseExpr();
				return makeExpr(EThrow(val), mergeSpan(start, val.span));
			case 41:
				advance();
				if (isStmtTerminator()) {
					return makeExpr(EReturn(null), start);
				}
				var rval = parseExpr();
				return makeExpr(EReturn(rval), mergeSpan(start, rval.span));
			case 39:
				advance();
				return makeExpr(EBreak, start);
			case 40:
				advance();
				return makeExpr(EContinue, start);
			case 23:
				return parseFunctionExpr(start);
			case 22:
				return parseLocalVar(false, start);
			case 21:
				return parseLocalVar(true, start);
			case 108:
				advance();
				if (matchKind(TKLBrace)) {
					var inner = parseExpr();
					var end = expectKind(TKRBrace, "'}'").span;
					return makeExpr(EParent(inner), mergeSpan(start, end));
				}
				var spliceName = "";
				if (isIdentLike()) {
					spliceName = readIdentName();
				}
				return makeExpr(EIdent("$" + spliceName), mergeSpan(start, curSpan()));
			case _:
				reportExpected("expression");
				if (!isAtEnd()) {
					advance();
				}
				return makeExpr(ENull, start);
		}
	}

	function extractStringValue(k:TokenKind):String {
		var res = "";
		switch (k) {
			case TKString(s, _):
				res = s;
			case TKIdent(_), TKInt(_, _), TKFloat(_), TKInterpString(_), TKRegex(_, _),
				TKPackage, TKImport, TKUsing, TKClass, TKInterface, TKEnum, TKAbstract, TKTypedef,
				TKExtends, TKImplements, TKPublic, TKPrivate, TKStatic, TKInline, TKOverride, TKFinal,
				TKVar, TKFunction, TKExtern, TKDynamic, TKMacro, TKFrom, TKTo, TKOverload,
				TKIf, TKElse, TKSwitch, TKCase, TKDefault, TKFor, TKIn, TKWhile, TKDo,
				TKBreak, TKContinue, TKReturn, TKTry, TKCatch, TKThrow, TKNew, TKCast, TKUntyped,
				TKThis, TKSuper, TKTrue, TKFalse, TKNull, TKOperator, TKAt, TKAtColon,
				TKPlus, TKMinus, TKStar, TKSlash, TKPercent, TKAmp, TKPipe, TKCaret, TKTilde, TKBang,
				TKAnd, TKOr, TKEqEq, TKBangEq, TKLt, TKLtEq, TKGt, TKGtEq, TKShl, TKShr, TKUShr,
				TKPlusPlus, TKMinusMinus, TKNullCoalesce, TKEq, TKPlusEq, TKMinusEq, TKStarEq, TKSlashEq,
				TKPercentEq, TKAmpEq, TKPipeEq, TKCaretEq, TKShlEq, TKShrEq, TKUShrEq, TKNullCoalEq,
				TKArrow, TKFatArrow, TKInterval, TKQuestion, TKQDot, TKDot, TKComma, TKColon,
				TKSemicolon, TKLParen, TKRParen, TKLBracket, TKRBracket, TKLBrace, TKRBrace, TKDollar, TKEof:
				res = "";
		}
		return res;
	}

	function extractIdentName(k:TokenKind):String {
		var res = "";
		switch (k) {
			case TKIdent(n):
				res = n;
			case TKInt(_, _), TKFloat(_), TKString(_, _), TKInterpString(_), TKRegex(_, _),
				TKPackage, TKImport, TKUsing, TKClass, TKInterface, TKEnum, TKAbstract, TKTypedef,
				TKExtends, TKImplements, TKPublic, TKPrivate, TKStatic, TKInline, TKOverride, TKFinal,
				TKVar, TKFunction, TKExtern, TKDynamic, TKMacro, TKFrom, TKTo, TKOverload,
				TKIf, TKElse, TKSwitch, TKCase, TKDefault, TKFor, TKIn, TKWhile, TKDo,
				TKBreak, TKContinue, TKReturn, TKTry, TKCatch, TKThrow, TKNew, TKCast, TKUntyped,
				TKThis, TKSuper, TKTrue, TKFalse, TKNull, TKOperator, TKAt, TKAtColon,
				TKPlus, TKMinus, TKStar, TKSlash, TKPercent, TKAmp, TKPipe, TKCaret, TKTilde, TKBang,
				TKAnd, TKOr, TKEqEq, TKBangEq, TKLt, TKLtEq, TKGt, TKGtEq, TKShl, TKShr, TKUShr,
				TKPlusPlus, TKMinusMinus, TKNullCoalesce, TKEq, TKPlusEq, TKMinusEq, TKStarEq, TKSlashEq,
				TKPercentEq, TKAmpEq, TKPipeEq, TKCaretEq, TKShlEq, TKShrEq, TKUShrEq, TKNullCoalEq,
				TKArrow, TKFatArrow, TKInterval, TKQuestion, TKQDot, TKDot, TKComma, TKColon,
				TKSemicolon, TKLParen, TKRParen, TKLBracket, TKRBracket, TKLBrace, TKRBrace, TKDollar, TKEof:
				res = "";
		}
		return res;
	}

	function parsePrimaryIdent(name:String, start:Span):Expr {
		if (matchKind(TKArrow)) {
			var body = parseExpr();
			var param:FuncParam = {
				name: name,
				meta: [],
				isOptional: false,
				hasQuestionMark: false,
				isRest: false,
				ty: null,
				defaultExpr: null,
				span: start
			};
			return makeExpr(EFunction(null, [], [param], null, body), mergeSpan(start, body.span));
		}
		return makeExpr(EIdent(name), start);
	}

	function extractPrimaryInt(k:TokenKind, start:Span):Expr {
		var res = makeExpr(ENull, start);
		switch (k) {
			case TKInt(value, isHex):
				res = makeExpr(EInt(value, isHex), start);
			case TKIdent(_), TKFloat(_), TKString(_, _), TKInterpString(_), TKRegex(_, _),
				TKPackage, TKImport, TKUsing, TKClass, TKInterface, TKEnum, TKAbstract, TKTypedef,
				TKExtends, TKImplements, TKPublic, TKPrivate, TKStatic, TKInline, TKOverride, TKFinal,
				TKVar, TKFunction, TKExtern, TKDynamic, TKMacro, TKFrom, TKTo, TKOverload,
				TKIf, TKElse, TKSwitch, TKCase, TKDefault, TKFor, TKIn, TKWhile, TKDo,
				TKBreak, TKContinue, TKReturn, TKTry, TKCatch, TKThrow, TKNew, TKCast, TKUntyped,
				TKThis, TKSuper, TKTrue, TKFalse, TKNull, TKOperator, TKAt, TKAtColon,
				TKPlus, TKMinus, TKStar, TKSlash, TKPercent, TKAmp, TKPipe, TKCaret, TKTilde, TKBang,
				TKAnd, TKOr, TKEqEq, TKBangEq, TKLt, TKLtEq, TKGt, TKGtEq, TKShl, TKShr, TKUShr,
				TKPlusPlus, TKMinusMinus, TKNullCoalesce, TKEq, TKPlusEq, TKMinusEq, TKStarEq, TKSlashEq,
				TKPercentEq, TKAmpEq, TKPipeEq, TKCaretEq, TKShlEq, TKShrEq, TKUShrEq, TKNullCoalEq,
				TKArrow, TKFatArrow, TKInterval, TKQuestion, TKQDot, TKDot, TKComma, TKColon,
				TKSemicolon, TKLParen, TKRParen, TKLBracket, TKRBracket, TKLBrace, TKRBrace, TKDollar, TKEof:
				res = makeExpr(ENull, start);
		}
		return res;
	}

	function extractPrimaryFloat(k:TokenKind, start:Span):Expr {
		var res = makeExpr(ENull, start);
		switch (k) {
			case TKFloat(value):
				res = makeExpr(EFloat(value), start);
			case TKIdent(_), TKInt(_, _), TKString(_, _), TKInterpString(_), TKRegex(_, _),
				TKPackage, TKImport, TKUsing, TKClass, TKInterface, TKEnum, TKAbstract, TKTypedef,
				TKExtends, TKImplements, TKPublic, TKPrivate, TKStatic, TKInline, TKOverride, TKFinal,
				TKVar, TKFunction, TKExtern, TKDynamic, TKMacro, TKFrom, TKTo, TKOverload,
				TKIf, TKElse, TKSwitch, TKCase, TKDefault, TKFor, TKIn, TKWhile, TKDo,
				TKBreak, TKContinue, TKReturn, TKTry, TKCatch, TKThrow, TKNew, TKCast, TKUntyped,
				TKThis, TKSuper, TKTrue, TKFalse, TKNull, TKOperator, TKAt, TKAtColon,
				TKPlus, TKMinus, TKStar, TKSlash, TKPercent, TKAmp, TKPipe, TKCaret, TKTilde, TKBang,
				TKAnd, TKOr, TKEqEq, TKBangEq, TKLt, TKLtEq, TKGt, TKGtEq, TKShl, TKShr, TKUShr,
				TKPlusPlus, TKMinusMinus, TKNullCoalesce, TKEq, TKPlusEq, TKMinusEq, TKStarEq, TKSlashEq,
				TKPercentEq, TKAmpEq, TKPipeEq, TKCaretEq, TKShlEq, TKShrEq, TKUShrEq, TKNullCoalEq,
				TKArrow, TKFatArrow, TKInterval, TKQuestion, TKQDot, TKDot, TKComma, TKColon,
				TKSemicolon, TKLParen, TKRParen, TKLBracket, TKRBracket, TKLBrace, TKRBrace, TKDollar, TKEof:
				res = makeExpr(ENull, start);
		}
		return res;
	}

	function extractPrimaryString(k:TokenKind, start:Span):Expr {
		var res = makeExpr(ENull, start);
		switch (k) {
			case TKString(value, _):
				res = makeExpr(EString(value), start);
			case TKIdent(_), TKInt(_, _), TKFloat(_), TKInterpString(_), TKRegex(_, _),
				TKPackage, TKImport, TKUsing, TKClass, TKInterface, TKEnum, TKAbstract, TKTypedef,
				TKExtends, TKImplements, TKPublic, TKPrivate, TKStatic, TKInline, TKOverride, TKFinal,
				TKVar, TKFunction, TKExtern, TKDynamic, TKMacro, TKFrom, TKTo, TKOverload,
				TKIf, TKElse, TKSwitch, TKCase, TKDefault, TKFor, TKIn, TKWhile, TKDo,
				TKBreak, TKContinue, TKReturn, TKTry, TKCatch, TKThrow, TKNew, TKCast, TKUntyped,
				TKThis, TKSuper, TKTrue, TKFalse, TKNull, TKOperator, TKAt, TKAtColon,
				TKPlus, TKMinus, TKStar, TKSlash, TKPercent, TKAmp, TKPipe, TKCaret, TKTilde, TKBang,
				TKAnd, TKOr, TKEqEq, TKBangEq, TKLt, TKLtEq, TKGt, TKGtEq, TKShl, TKShr, TKUShr,
				TKPlusPlus, TKMinusMinus, TKNullCoalesce, TKEq, TKPlusEq, TKMinusEq, TKStarEq, TKSlashEq,
				TKPercentEq, TKAmpEq, TKPipeEq, TKCaretEq, TKShlEq, TKShrEq, TKUShrEq, TKNullCoalEq,
				TKArrow, TKFatArrow, TKInterval, TKQuestion, TKQDot, TKDot, TKComma, TKColon,
				TKSemicolon, TKLParen, TKRParen, TKLBracket, TKRBracket, TKLBrace, TKRBrace, TKDollar, TKEof:
				res = makeExpr(ENull, start);
		}
		return res;
	}

	function extractPrimaryRegex(k:TokenKind, start:Span):Expr {
		var res = makeExpr(ENull, start);
		switch (k) {
			case TKRegex(pattern, flags):
				res = makeExpr(ERegex(pattern, flags), start);
			case TKIdent(_), TKInt(_, _), TKFloat(_), TKString(_, _), TKInterpString(_),
				TKPackage, TKImport, TKUsing, TKClass, TKInterface, TKEnum, TKAbstract, TKTypedef,
				TKExtends, TKImplements, TKPublic, TKPrivate, TKStatic, TKInline, TKOverride, TKFinal,
				TKVar, TKFunction, TKExtern, TKDynamic, TKMacro, TKFrom, TKTo, TKOverload,
				TKIf, TKElse, TKSwitch, TKCase, TKDefault, TKFor, TKIn, TKWhile, TKDo,
				TKBreak, TKContinue, TKReturn, TKTry, TKCatch, TKThrow, TKNew, TKCast, TKUntyped,
				TKThis, TKSuper, TKTrue, TKFalse, TKNull, TKOperator, TKAt, TKAtColon,
				TKPlus, TKMinus, TKStar, TKSlash, TKPercent, TKAmp, TKPipe, TKCaret, TKTilde, TKBang,
				TKAnd, TKOr, TKEqEq, TKBangEq, TKLt, TKLtEq, TKGt, TKGtEq, TKShl, TKShr, TKUShr,
				TKPlusPlus, TKMinusMinus, TKNullCoalesce, TKEq, TKPlusEq, TKMinusEq, TKStarEq, TKSlashEq,
				TKPercentEq, TKAmpEq, TKPipeEq, TKCaretEq, TKShlEq, TKShrEq, TKUShrEq, TKNullCoalEq,
				TKArrow, TKFatArrow, TKInterval, TKQuestion, TKQDot, TKDot, TKComma, TKColon,
				TKSemicolon, TKLParen, TKRParen, TKLBracket, TKRBracket, TKLBrace, TKRBrace, TKDollar, TKEof:
				res = makeExpr(ENull, start);
		}
		return res;
	}

	function extractPrimaryInterpString(k:TokenKind, start:Span):Expr {
		var res = makeExpr(ENull, start);
		switch (k) {
			case TKInterpString(parts):
				res = buildInterpExpr(parts, start);
			case TKIdent(_), TKInt(_, _), TKFloat(_), TKString(_, _), TKRegex(_, _),
				TKPackage, TKImport, TKUsing, TKClass, TKInterface, TKEnum, TKAbstract, TKTypedef,
				TKExtends, TKImplements, TKPublic, TKPrivate, TKStatic, TKInline, TKOverride, TKFinal,
				TKVar, TKFunction, TKExtern, TKDynamic, TKMacro, TKFrom, TKTo, TKOverload,
				TKIf, TKElse, TKSwitch, TKCase, TKDefault, TKFor, TKIn, TKWhile, TKDo,
				TKBreak, TKContinue, TKReturn, TKTry, TKCatch, TKThrow, TKNew, TKCast, TKUntyped,
				TKThis, TKSuper, TKTrue, TKFalse, TKNull, TKOperator, TKAt, TKAtColon,
				TKPlus, TKMinus, TKStar, TKSlash, TKPercent, TKAmp, TKPipe, TKCaret, TKTilde, TKBang,
				TKAnd, TKOr, TKEqEq, TKBangEq, TKLt, TKLtEq, TKGt, TKGtEq, TKShl, TKShr, TKUShr,
				TKPlusPlus, TKMinusMinus, TKNullCoalesce, TKEq, TKPlusEq, TKMinusEq, TKStarEq, TKSlashEq,
				TKPercentEq, TKAmpEq, TKPipeEq, TKCaretEq, TKShlEq, TKShrEq, TKUShrEq, TKNullCoalEq,
				TKArrow, TKFatArrow, TKInterval, TKQuestion, TKQDot, TKDot, TKComma, TKColon,
				TKSemicolon, TKLParen, TKRParen, TKLBracket, TKRBracket, TKLBrace, TKRBrace, TKDollar, TKEof:
				res = makeExpr(ENull, start);
		}
		return res;
	}

	function interpPartToExprPart(part:InterpPart):ExprInterpPart {
		var res:ExprInterpPart = EIPText("");
		switch (part) {
			case IPText(text, _):
				res = EIPText(text);
			case IPIdent(name, sp):
				res = EIPExpr(makeExpr(EIdent(name), sp));
			case IPExpr(innerToks, _):
				res = EIPExpr(Parser.parseExprFromTokens(innerToks, lineIndex, diagnostics));
		}
		return res;
	}

	function buildInterpExpr(parts:Array<InterpPart>, start:Span):Expr {
		var eparts:Array<ExprInterpPart> = [];
		var i = 0;
		while (i < parts.length) {
			eparts.push(interpPartToExprPart(parts[i]));
			i = i + 1;
		}
		return makeExpr(EInterpString(eparts), start);
	}

	function parseParenOrArrow(start:Span):Expr {
		if (isArrowFuncAhead()) {
			expectKind(TKLParen, "'('");
			var params = parseFuncParams();
			var retTy:Null<TypeRef> = null;
			if (matchKind(TKColon)) {
				retTy = parseTypeRef();
			}
			expectKind(TKArrow, "'->'");
			var body = parseExpr();
			return makeExpr(EFunction(null, [], params, retTy, body), mergeSpan(start, body.span));
		}
		advance(); // '('
		var inner = parseExpr();
		if (matchKind(TKColon)) {
			var ty = parseTypeRef();
			var end = expectKind(TKRParen, "')'").span;
			return makeExpr(ETypeCheck(inner, ty), mergeSpan(start, end));
		}
		var end = expectKind(TKRParen, "')'").span;
		return makeExpr(EParent(inner), mergeSpan(start, end));
	}

	function isArrowFuncAhead():Bool {
		var depth = 0;
		var i = pos;
		while (i < len) {
			switch (tokenTag(tokens[i].kind)) {
				case 102:
					depth = depth + 1;
				case 103:
					depth = depth - 1;
					if (depth == 0) {
						var next = i + 1;
						if (next < len) {
							switch (tokenTag(tokens[next].kind)) {
								case 93:
									return true;
								case 100:
									// skip return type check conservatively: scan to '->' before ';' or '{'
									var j = next + 1;
									while (j < len) {
										switch (tokenTag(tokens[j].kind)) {
											case 93: return true;
											case 101 | 106 | 107 | 103: return false;
											default:
										}
										j = j + 1;
									}
									return false;
								default:
									return false;
							}
						}
						return false;
					}
				case 109:
					return false;
				default:
			}
			i = i + 1;
		}
		return false;
	}

	function parseBlockOrObject(start:Span):Expr {
		if (isObjectLiteralAhead()) {
			return parseObjectLiteral(start);
		}
		return parseBlockExpr();
	}

	function isObjectLiteralAhead():Bool {
		if (pos + 1 >= len) {
			return false;
		}
		var t1 = tokens[pos + 1].kind;
		// `{ "key": ... }`
		if (tokenTag(t1) == 3) {
			return pos + 2 < len && isTokenColon(tokens[pos + 2].kind);
		}
		// `{ ident: ... }` where ident is NOT followed by anything else
		if (isTokenIdentLike(t1) && pos + 2 < len && isTokenColon(tokens[pos + 2].kind)) {
			return true;
		}
		return false;
	}

	function isTokenColon(k:TokenKind):Bool {
		var _tag = tokenTag(k);
		if (_tag == 100) return true;
		return false;
	}

	function parseObjectLiteral(start:Span):Expr {
		advance(); // '{'
		var fields:Array<ObjectField> = [];
		while (!isKind(TKRBrace) && !isAtEnd()) {
			var fStart = curSpan();
			var isQuoted = false;
			var name = "";
			if (tokenTag(peekKind()) == 3) {
				name = extractStringValue(advance().kind);
				isQuoted = true;
			} else {
				name = readIdentName();
			}
			expectKind(TKColon, "':'");
			var val = parseExpr();
			fields.push({
				name: name,
				value: val,
				isQuoted: isQuoted,
				span: mergeSpan(fStart, val.span)
			});
			if (!matchKind(TKComma)) {
				break;
			}
		}
		var end = expectKind(TKRBrace, "'}'").span;
		return makeExpr(EObject(fields), mergeSpan(start, end));
	}

	function parseBlockExpr():Expr {
		var start = expectKind(TKLBrace, "'{'").span;
		var stmts:Array<Expr> = [];
		while (!isKind(TKRBrace) && !isAtEnd()) {
			if (matchKind(TKSemicolon)) {
				continue;
			}
			var tag = tokenTag(peekKind());
			if (tag == 22 || tag == 21) {
				pushLocalVarDecls(parseLocalVar(tag == 21, curSpan()), stmts);
			} else {
				stmts.push(parseExpr());
			}
			matchKind(TKSemicolon);
		}
		var end = expectKind(TKRBrace, "'}'").span;
		return makeExpr(EBlock(stmts), mergeSpan(start, end));
	}

	function pushLocalVarDecls(decl:Expr, out:Array<Expr>):Void {
		var inner:Null<Array<Expr>> = null;
		switch (decl.kind) {
			case EBlock(decls):
				inner = decls;
			case EInt(_, _), EFloat(_), EString(_), EInterpString(_), ERegex(_, _), EBool(_),
				ENull, EIdent(_), EThis, ESuper, EField(_, _, _), EIndex(_, _), EArray(_),
				EMap(_), EObject(_), ENew(_, _), ECall(_, _), EBinOp(_, _, _), EUnOp(_, _, _),
				EParent(_), EIf(_, _, _), ETernary(_, _, _), ESwitch(_, _, _), EFor(_, _, _),
				EWhile(_, _, _), EBreak, EContinue, EReturn(_), ETry(_, _), EThrow(_),
				ELocalVar(_, _, _, _), EFunction(_, _, _, _, _), ECast(_, _), ETypeCheck(_, _),
				EUntyped(_), EMeta(_, _):
				inner = null;
		}
		if (inner != null) {
			var di = 0;
			while (di < inner.length) {
				out.push(inner[di]);
				di = di + 1;
			}
		} else {
			out.push(decl);
		}
	}

	function parseStmt():Expr {
		return switch (tokenTag(peekKind())) {
			case 22: parseLocalVar(false, curSpan());
			case 21: parseLocalVar(true, curSpan());
			default: parseExpr();
		};
	}

	function parseLocalVar(isFinal:Bool, start:Span):Expr {
		advance(); // 'var' or 'final'
		var first = parseSingleLocalVar(isFinal, start);
		if (!isKind(TKComma)) {
			return first;
		}
		var decls:Array<Expr> = [first];
		while (matchKind(TKComma)) {
			decls.push(parseSingleLocalVar(isFinal, curSpan()));
		}
		return makeExpr(EBlock(decls), mergeSpan(start, curSpan()));
	}

	function parseSingleLocalVar(isFinal:Bool, start:Span):Expr {
		var name = readIdentName();
		var ty:Null<TypeRef> = null;
		if (matchKind(TKColon)) {
			ty = parseTypeRef();
		}
		var init:Null<Expr> = null;
		if (matchKind(TKEq)) {
			init = parseExpr();
		}
		return makeExpr(ELocalVar(name, isFinal, ty, init), mergeSpan(start, curSpan()));
	}

	function parseArrayOrMap(start:Span):Expr {
		advance(); // '['
		if (matchKind(TKRBracket)) {
			return makeExpr(EArray([]), mergeSpan(start, curSpan()));
		}
		// Comprehension: `[for (x in iter) expr]` or `[while (cond) expr]`
		if (isKind(TKFor) || isKind(TKWhile)) {
			var comp = parseExpr();
			var end = expectKind(TKRBracket, "']'").span;
			return makeExpr(EArray([comp]), mergeSpan(start, end));
		}
		var first = parseExpr();
		// Map literal `[k => v, ...]`
		if (matchKind(TKFatArrow)) {
			var firstVal = parseExpr();
			var entries:Array<MapEntry> = [{
				key: first,
				value: firstVal,
				span: mergeSpan(first.span, firstVal.span)
			}];
			while (matchKind(TKComma)) {
				if (isKind(TKRBracket)) {
					break;
				}
				var k = parseExpr();
				expectKind(TKFatArrow, "'=>'");
				var v = parseExpr();
				entries.push({
					key: k,
					value: v,
					span: mergeSpan(k.span, v.span)
				});
			}
			var end = expectKind(TKRBracket, "']'").span;
			return makeExpr(EMap(entries), mergeSpan(start, end));
		}
		var elems:Array<Expr> = [first];
		while (matchKind(TKComma)) {
			if (isKind(TKRBracket)) {
				break;
			}
			elems.push(parseExpr());
		}
		var end = expectKind(TKRBracket, "']'").span;
		return makeExpr(EArray(elems), mergeSpan(start, end));
	}

	function parseNewExpr(start:Span):Expr {
		advance(); // 'new'
		var ty = parseTypeAtom();
		var args:Array<Expr> = [];
		if (matchKind(TKLParen)) {
			args = parseCallArgs();
		}
		return makeExpr(ENew(ty, args), mergeSpan(start, curSpan()));
	}

	function parseIfExpr(start:Span):Expr {
		advance(); // 'if'
		expectKind(TKLParen, "'('");
		var cond = parseExpr();
		expectKind(TKRParen, "')'");
		var thenBranch = parseExpr();
		var elseBranch:Null<Expr> = null;
		// Optional semicolon before 'else' in Haxe (e.g. `if (a) b(); else c();`)
		if (isKind(TKSemicolon) && pos + 1 < len && tokenTag(tokens[pos + 1].kind) == 31) {
			advance();
		}
		if (matchKind(TKElse)) {
			elseBranch = parseExpr();
		}
		var endSpan = if (elseBranch != null) elseBranch.span else thenBranch.span;
		return makeExpr(EIf(cond, thenBranch, elseBranch), mergeSpan(start, endSpan));
	}

	function parseSwitchExpr(start:Span):Expr {
		advance(); // 'switch'
		var subject:Expr;
		if (matchKind(TKLParen)) {
			subject = parseExpr();
			expectKind(TKRParen, "')'");
		} else {
			subject = parseExpr();
		}
		expectKind(TKLBrace, "'{'");
		var cases:Array<SwitchCase> = [];
		var defaultBody:Null<Expr> = null;
		while (!isKind(TKRBrace) && !isAtEnd()) {
			if (matchKind(TKCase)) {
				var cStart = curSpan();
				var patterns:Array<Pattern> = [parsePattern()];
				while (matchKind(TKComma)) {
					patterns.push(parsePattern());
				}
				var guard:Null<Expr> = null;
				if (matchKind(TKIf)) {
					expectKind(TKLParen, "'('");
					guard = parseExpr();
					expectKind(TKRParen, "')'");
				}
				expectKind(TKColon, "':'");
				var body = parseCaseBody();
				cases.push({
					patterns: patterns,
					guard: guard,
					body: body,
					span: mergeSpan(cStart, body.span)
				});
			} else if (matchKind(TKDefault)) {
				expectKind(TKColon, "':'");
				defaultBody = parseCaseBody();
			} else if (matchKind(TKSemicolon)) {
				continue;
			} else {
				reportExpected("'case' or 'default' in switch");
				advance();
			}
		}
		var end = expectKind(TKRBrace, "'}'").span;
		return makeExpr(ESwitch(subject, cases, defaultBody), mergeSpan(start, end));
	}

	function parseCaseBody():Expr {
		var start = curSpan();
		var stmts:Array<Expr> = [];
		while (!isKind(TKCase) && !isKind(TKDefault) && !isKind(TKRBrace) && !isAtEnd()) {
			if (matchKind(TKSemicolon)) {
				continue;
			}
			stmts.push(parseStmt());
			matchKind(TKSemicolon);
		}
		if (stmts.length == 0) {
			return makeExpr(EBlock([]), start);
		}
		if (stmts.length == 1) {
			return stmts[0];
		}
		return makeExpr(EBlock(stmts), mergeSpan(start, stmts[stmts.length - 1].span));
	}

	function parsePattern():Pattern {
		var left = parsePatternAtom();
		while (matchKind(TKPipe)) {
			var right = parsePatternAtom();
			left = POr(left, right, mergeSpan(patternSpan(left), patternSpan(right)));
		}
		return left;
	}

	function parsePatternAtom():Pattern {
		var tok = peek();
		var start = tok.span;
		switch (tokenTag(tok.kind)) {
			case 0:
				advance();
				return parsePatternIdent(extractIdentName(tok.kind), start);
			case 1:
				advance();
				return PLiteral(extractPrimaryInt(tok.kind, start));
			case 2:
				advance();
				return PLiteral(extractPrimaryFloat(tok.kind, start));
			case 57:
				advance();
				var operand = parsePrimary();
				return PLiteral(makeExpr(EUnOp(UONeg, false, operand), mergeSpan(start, operand.span)));
			case 3:
				advance();
				return PLiteral(extractPrimaryString(tok.kind, start));
			case 50:
				advance();
				return PLiteral(makeExpr(EBool(true), start));
			case 51:
				advance();
				return PLiteral(makeExpr(EBool(false), start));
			case 52:
				advance();
				return PLiteral(makeExpr(ENull, start));
			case 108:
				advance();
				var spliceName = "";
				if (isIdentLike()) {
					spliceName = readIdentName();
				}
				return PVar("$" + spliceName, mergeSpan(start, curSpan()));
			case 102:
				advance();
				var inner = parsePattern();
				expectKind(TKRParen, "')'");
				return inner;
			case 104:
				return parsePatternArray(start);
			case 106:
				return parsePatternObject(start);
			default:
				reportExpected("pattern");
				return PWildcard(start);
		}
	}

	function parsePatternIdent(name:String, start:Span):Pattern {
		if (name == "_") {
			return PWildcard(start);
		}
		// Capture pattern: `name => pat`
		if (matchKind(TKFatArrow)) {
			var inner = parsePatternAtom();
			return PCapture(name, inner, mergeSpan(start, patternSpan(inner)));
		}
		// Qualified enum ctor path: `A.B.Ctor(args)`
		var path:Array<String> = [name];
		while (matchKind(TKDot)) {
			path.push(readIdentName());
		}
		if (matchKind(TKLParen)) {
			var args:Array<Pattern> = [];
			if (!isKind(TKRParen)) {
				args.push(parsePattern());
				while (matchKind(TKComma)) {
					if (isKind(TKRParen)) {
						break;
					}
					args.push(parsePattern());
				}
			}
			var end = expectKind(TKRParen, "')'").span;
			return PCtor(path, args, mergeSpan(start, end));
		}
		if (path.length > 1) {
			return PCtor(path, [], mergeSpan(start, curSpan()));
		}
		return PVar(name, start);
	}

	function parsePatternArray(start:Span):Pattern {
		advance();
		var elems:Array<Pattern> = [];
		if (!isKind(TKRBracket)) {
			elems.push(parsePattern());
			while (matchKind(TKComma)) {
				if (isKind(TKRBracket)) {
					break;
				}
				elems.push(parsePattern());
			}
		}
		var end = expectKind(TKRBracket, "']'").span;
		return PArray(elems, mergeSpan(start, end));
	}

	function parsePatternObject(start:Span):Pattern {
		advance();
		var fields:Array<PatternField> = [];
		while (!isKind(TKRBrace) && !isAtEnd()) {
			var fStart = curSpan();
			var fName = readIdentName();
			expectKind(TKColon, "':'");
			var fPat = parsePattern();
			fields.push({
				name: fName,
				pattern: fPat,
				span: mergeSpan(fStart, patternSpan(fPat))
			});
			if (!matchKind(TKComma)) {
				break;
			}
		}
		var end = expectKind(TKRBrace, "'}'").span;
		return PObject(fields, mergeSpan(start, end));
	}

	function parseForExpr(start:Span):Expr {
		advance(); // 'for'
		expectKind(TKLParen, "'('");
		var varName = readIdentName();
		// Optional key-value iteration: `for (k => v in iter)`
		if (matchKind(TKFatArrow)) {
			varName = readIdentName();
		}
		expectKind(TKIn, "'in'");
		var iter = parseExpr();
		expectKind(TKRParen, "')'");
		var body = parseExpr();
		return makeExpr(EFor(varName, iter, body), mergeSpan(start, body.span));
	}

	function parseWhileExpr(start:Span):Expr {
		advance(); // 'while'
		expectKind(TKLParen, "'('");
		var cond = parseExpr();
		expectKind(TKRParen, "')'");
		var body = parseExpr();
		return makeExpr(EWhile(cond, body, false), mergeSpan(start, body.span));
	}

	function parseDoWhileExpr(start:Span):Expr {
		advance(); // 'do'
		var body = parseExpr();
		expectKind(TKWhile, "'while'");
		expectKind(TKLParen, "'('");
		var cond = parseExpr();
		var end = expectKind(TKRParen, "')'").span;
		return makeExpr(EWhile(cond, body, true), mergeSpan(start, end));
	}

	function parseTryExpr(start:Span):Expr {
		advance(); // 'try'
		var body = parseExpr();
		var catches:Array<CatchClause> = [];
		while (matchKind(TKCatch)) {
			var cStart = curSpan();
			expectKind(TKLParen, "'('");
			var name = readIdentName();
			var ty:TypeRef;
			if (matchKind(TKColon)) {
				ty = parseTypeRef();
			} else {
				reportExpected("catch type annotation");
				ty = makePathType("__Error__", curSpan());
			}
			expectKind(TKRParen, "')'");
			var cBody = parseExpr();
			catches.push({
				name: name,
				ty: ty,
				body: cBody,
				span: mergeSpan(cStart, cBody.span)
			});
		}
		var end = if (catches.length > 0) catches[catches.length - 1].span else body.span;
		return makeExpr(ETry(body, catches), mergeSpan(start, end));
	}

	function parseFunctionExpr(start:Span):Expr {
		advance(); // 'function'
		var name:Null<String> = null;
		if (isIdentLike()) {
			name = readIdentName();
		}
		var typeParams = parseTypeParamDecls();
		expectKind(TKLParen, "'('");
		var params = parseFuncParams();
		var retTy:Null<TypeRef> = null;
		if (matchKind(TKColon)) {
			retTy = parseTypeRef();
		}
		var body = parseExpr();
		return makeExpr(EFunction(name, typeParams, params, retTy, body), mergeSpan(start, body.span));
	}

	// =========================================================================
	// Token helpers
	// =========================================================================

	function peek():Token {
		if (pos >= len) {
			return eofToken;
		}
		return tokens[pos];
	}

	function peekKind():TokenKind {
		if (pendingGt > 0) {
			return TKGt;
		}
		return peek().kind;
	}

	function curSpan():Span {
		return peek().span;
	}

	function isAtEnd():Bool {
		if (pos >= len) {
			return true;
		}
		var _tag = tokenTag(tokens[pos].kind);
		if (_tag == 109) return true;
		return false;
	}

	function advance():Token {
		var tok = peek();
		if (pos < len) {
			pos = pos + 1;
		}
		return tok;
	}

	function isKind(expected:TokenKind):Bool {
		return tokenTag(peekKind()) == tokenTag(expected);
	}

	function matchKind(expected:TokenKind):Bool {
		if (isKind(expected)) {
			advance();
			return true;
		}
		return false;
	}

	function expectKind(expected:TokenKind, desc:String):Token {
		if (isKind(expected)) {
			return advance();
		}
		reportExpected(desc);
		return peek();
	}

	function isKindGt():Bool {
		if (pendingGt > 0) {
			return true;
		}
		return switch (tokenTag(peekKind())) {
			case 72 | 75 | 76: true;
			default: false;
		};
	}

	function expectGt():Void {
		if (pendingGt > 0) {
			pendingGt = pendingGt - 1;
			return;
		}
		switch (tokenTag(peekKind())) {
			case 72:
				advance();
			case 75:
				advance();
				pendingGt = 1;
			case 76:
				advance();
				pendingGt = 2;
			default:
				reportExpected("'>'");
		}
	}

	function isIdentLike():Bool {
		return isTokenIdentLike(peekKind());
	}

	function isTokenIdentLike(kind:TokenKind):Bool {
		return switch (tokenTag(kind)) {
			case 0 | 27 | 28 | 53 | 29 | 34: true;
			default: false;
		};
	}

	function isIdentNamed(name:String):Bool {
		var k = peekKind();
		if (tokenTag(k) != 0) {
			return false;
		}
		return extractIdentName(k) == name;
	}

	function readIdentName():String {
		var tok = peek();
		return switch (tokenTag(tok.kind)) {
			case 0:
				advance();
				extractIdentName(tok.kind);
			case 27:
				advance();
				"from";
			case 28:
				advance();
				"to";
			case 53:
				advance();
				"operator";
			case 29:
				advance();
				"overload";
			case 34:
				advance();
				"default";
			default:
				reportExpected("identifier");
				"";
		};
	}

	function isStmtTerminator():Bool {
		return switch (tokenTag(peekKind())) {
			case 101 | 107 | 33 | 34 | 109: true;
			default: false;
		};
	}

	function consumeSemi():Void {
		while (matchKind(TKSemicolon)) {
		}
	}

	function reportExpected(desc:String):Void {
		var tok = peek();
		diagnostics.push(Diagnostics.error(
			DiagCode.DCParseExpected,
			"expected " + desc + ", got " + TokenUtil.describe(tok.kind),
			tok.span
		));
	}

	static function makeExpr(kind:ExprKind, span:Span):Expr {
		return {
			kind: kind,
			span: span
		};
	}

	static function makePathType(name:String, span:Span):TypeRef {
		return TRPath([], name, null, [], span);
	}

	static function mergeSpan(a:Span, b:Span):Span {
		return {
			fileIdx: a.fileIdx,
			start: a.start,
			end: if (b.end > a.start) b.end else a.end,
			line: a.line,
			col: a.col
		};
	}

	static function typeRefSpan(ty:TypeRef):Span {
		return switch (ty) {
			case TRPath(_, _, _, _, sp): sp;
			case TRFunction(_, _, _, sp): sp;
			case TRAnon(_, sp): sp;
			case TRIntersection(_, sp): sp;
			case TROptional(_, sp): sp;
			case TRParent(_, sp): sp;
		};
	}

	static function patternSpan(pat:Pattern):Span {
		return switch (pat) {
			case PWildcard(sp): sp;
			case PVar(_, sp): sp;
			case PLiteral(e): e.span;
			case POr(_, _, sp): sp;
			case PCapture(_, _, sp): sp;
			case PCtor(_, _, sp): sp;
			case PObject(_, sp): sp;
			case PArray(_, sp): sp;
		};
	}

	static function isUpperStart(s:String):Bool {
		if (s.length == 0) {
			return false;
		}
		var c = s.charCodeAt(0);
		if (c == null) {
			return false;
		}
		return c >= 65 && c <= 90;
	}

	static function tokenTag(kind:TokenKind):Int {
		return switch (kind) {
			case TKIdent(_): 0;
			case TKInt(_, _): 1;
			case TKFloat(_): 2;
			case TKString(_, _): 3;
			case TKInterpString(_): 4;
			case TKRegex(_, _): 5;
			case TKPackage: 6;
			case TKImport: 7;
			case TKUsing: 8;
			case TKClass: 9;
			case TKInterface: 10;
			case TKEnum: 11;
			case TKAbstract: 12;
			case TKTypedef: 13;
			case TKExtends: 14;
			case TKImplements: 15;
			case TKPublic: 16;
			case TKPrivate: 17;
			case TKStatic: 18;
			case TKInline: 19;
			case TKOverride: 20;
			case TKFinal: 21;
			case TKVar: 22;
			case TKFunction: 23;
			case TKExtern: 24;
			case TKDynamic: 25;
			case TKMacro: 26;
			case TKFrom: 27;
			case TKTo: 28;
			case TKOverload: 29;
			case TKIf: 30;
			case TKElse: 31;
			case TKSwitch: 32;
			case TKCase: 33;
			case TKDefault: 34;
			case TKFor: 35;
			case TKIn: 36;
			case TKWhile: 37;
			case TKDo: 38;
			case TKBreak: 39;
			case TKContinue: 40;
			case TKReturn: 41;
			case TKTry: 42;
			case TKCatch: 43;
			case TKThrow: 44;
			case TKNew: 45;
			case TKCast: 46;
			case TKUntyped: 47;
			case TKThis: 48;
			case TKSuper: 49;
			case TKTrue: 50;
			case TKFalse: 51;
			case TKNull: 52;
			case TKOperator: 53;
			case TKAt: 54;
			case TKAtColon: 55;
			case TKPlus: 56;
			case TKMinus: 57;
			case TKStar: 58;
			case TKSlash: 59;
			case TKPercent: 60;
			case TKAmp: 61;
			case TKPipe: 62;
			case TKCaret: 63;
			case TKTilde: 64;
			case TKBang: 65;
			case TKAnd: 66;
			case TKOr: 67;
			case TKEqEq: 68;
			case TKBangEq: 69;
			case TKLt: 70;
			case TKLtEq: 71;
			case TKGt: 72;
			case TKGtEq: 73;
			case TKShl: 74;
			case TKShr: 75;
			case TKUShr: 76;
			case TKPlusPlus: 77;
			case TKMinusMinus: 78;
			case TKNullCoalesce: 79;
			case TKEq: 80;
			case TKPlusEq: 81;
			case TKMinusEq: 82;
			case TKStarEq: 83;
			case TKSlashEq: 84;
			case TKPercentEq: 85;
			case TKAmpEq: 86;
			case TKPipeEq: 87;
			case TKCaretEq: 88;
			case TKShlEq: 89;
			case TKShrEq: 90;
			case TKUShrEq: 91;
			case TKNullCoalEq: 92;
			case TKArrow: 93;
			case TKFatArrow: 94;
			case TKInterval: 95;
			case TKQuestion: 96;
			case TKQDot: 97;
			case TKDot: 98;
			case TKComma: 99;
			case TKColon: 100;
			case TKSemicolon: 101;
			case TKLParen: 102;
			case TKRParen: 103;
			case TKLBracket: 104;
			case TKRBracket: 105;
			case TKLBrace: 106;
			case TKRBrace: 107;
			case TKDollar: 108;
			case TKEof: 109;
		};
	}
}
