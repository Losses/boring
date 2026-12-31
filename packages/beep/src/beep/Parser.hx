package beep;

import std.Result;
import beep.Ast;
import beep.Lexer.Token;
import beep.Lexer.TokenKind;
import beep.ParserDecl;
import beep.ParserTypes;

/**
 * Recursive-descent + Pratt expression parser for Beep.
 * Zero exceptions: returns Result<ModuleDecl, ParseError>.
 *
 * Core cursor state, diagnostics, public entrypoints, and shared token helpers.
 * Declaration, type, pattern, and expression parsing live in ParserDecl,
 * ParserTypes, ParserPattern, and ParserExpr.
 */
class Parser {
	public var tokens:Array<Token>;
	public var file:String;
	public var pos:Int;
	public var len:Int;
	public var noStructLit:Bool;
	public static inline var MAX_DEPTH:Int = 256;

	public var pendingGt:Int;
	public var depth:Int;
	public var diagnostics:Array<ParseError>;
	public var eofSpan:Span;

	public function new(tokens:Array<Token>, file:String) {
		this.tokens = tokens;
		this.file = file;
		this.pos = 0;
		this.len = tokens.length;
		this.noStructLit = false;
		this.pendingGt = 0;
		this.depth = 0;
		this.diagnostics = [];
		if (this.len > 0) {
			this.eofSpan = tokens[this.len - 1].span;
		} else {
			this.eofSpan = {file: file, start: 0, end: 0, line: 1, col: 1};
		}
	}

	public function reset():Void {
		this.pos = 0;
		this.noStructLit = false;
		this.pendingGt = 0;
		this.depth = 0;
		this.diagnostics = [];
	}

	public function saveState():{pos:Int, pendingGt:Int} {
		return {pos: pos, pendingGt: pendingGt};
	}

	public function restoreState(st:{pos:Int, pendingGt:Int}):Void {
		pos = st.pos;
		pendingGt = st.pendingGt;
	}

	public function enterDepth(sp:Span):Null<ParseError> {
		if (depth >= MAX_DEPTH) {
			return {message: "Maximum nesting depth exceeded", span: sp};
		}
		depth++;
		return null;
	}

	public function leaveDepth():Void {
		if (depth > 0) depth--;
	}

	public function recordDiagnostic(err:ParseError):Void {
		diagnostics.push(err);
	}

	public function syncTopLevel():Void {
		if (!isAtEnd()) advance();
		while (!isAtEnd()) {
			var k = peek().kind;
			if (kindEq(k, KPub) || kindEq(k, KImport) || kindEq(k, KFn) || kindEq(k, KRecord) || kindEq(k, KEnum) || kindEq(k, KInterface) || kindEq(k, KImpl) || kindEq(k, KType) || kindEq(k, KConst) || kindEq(k, KIsland) || kindEq(k, KGraph) || kindEq(k, KExtern) || kindEq(k, KClass) || kindEq(k, KHost) || kindEq(k, KFrom) || kindEq(k, KBudget) || kindEq(k, KDomain) || kindEq(k, KSlot) || kindEq(k, KAdapter) || kindEq(k, KPlugin) || kindEq(k, KLoad) || kindEq(k, KProject) || kindEq(k, TAt)) {
				break;
			}
			advance();
		}
	}

	public function syncStmt():Void {
		if (!isAtEnd()) advance();
		while (!isAtEnd()) {
			var t = peek();
			if (t.lineBreakBefore || kindEq(t.kind, TRBrace) || kindEq(t.kind, TSemicolon)) {
				break;
			}
			advance();
		}
	}

	public function getDiagnostics():Array<ParseError> {
		return diagnostics.copy();
	}

	public static function parse(tokens:Array<Token>, file:String):Result<ModuleDecl, ParseError> {
		var p = new Parser(tokens, file);
		p.reset();
		return ParserDecl.parseModule(p);
	}

	public static function parseWithDiagnostics(tokens:Array<Token>, file:String):{result:Result<ModuleDecl, ParseError>, diagnostics:Array<ParseError>} {
		var p = new Parser(tokens, file);
		p.reset();
		var res = ParserDecl.parseModule(p);
		return {result: res, diagnostics: p.getDiagnostics()};
	}

	public function errOf<T>(r:Result<T, ParseError>):Null<ParseError> {
		return switch (r) {
			case Ok(_): null;
			case Err(e): e;
		};
	}

	public function isAtEnd():Bool {
		if (pos >= len) return true;
		return kindEq(tokens[pos].kind, TEof);
	}

	public function peek():Token {
		if (pos >= len) {
			return {kind: TEof, lexeme: "", span: eofSpan, lineBreakBefore: true};
		}
		return tokens[pos];
	}

	public function peekAt(offset:Int):Token {
		var idx = pos + offset;
		if (idx < 0 || idx >= len) {
			return {kind: TEof, lexeme: "", span: eofSpan, lineBreakBefore: true};
		}
		return tokens[idx];
	}

	public function prev():Token {
		if (pos <= 0) return peek();
		return tokens[pos - 1];
	}

	public function advance():Token {
		var tok = peek();
		if (pos < len) pos++;
		return tok;
	}

	public function spanFrom(start:Span, end:Span):Span {
		return {
			file: file,
			start: start.start,
			end: end.end,
			line: start.line,
			col: start.col
		};
	}

	public function fail<T>(message:String, ?span:Span):Result<T, ParseError> {
		var sp:Span = if (span == null) peek().span else span;
		return Err({message: message, span: sp});
	}

	public function eatKind(expected:TokenKind):Bool {
		if (kindEq(peek().kind, expected)) {
			advance();
			return true;
		}
		return false;
	}

	public function expectKind(expected:TokenKind, label:String):Result<Token, ParseError> {
		var t = peek();
		if (kindEq(t.kind, expected)) {
			advance();
			return Ok(t);
		}
		return fail("Expected " + label + ", found '" + t.lexeme + "'", t.span);
	}

	public function isTypeGt():Bool {
		if (pendingGt > 0) return true;
		return switch (peek().kind) {
			case TGt | TShr | TUShr: true;
			case TInt(_, _) | TFloat(_, _) | TString(_) | TRawString(_) | TChar(_) | TStringStart(_) | TStringMid(_) | TStringEnd(_) | TInterpStart | TInterpEnd | TIdent(_) | TSpecial(_) | KModule | KImport | KPub | KPrivate | KFn | KRecord | KEnum | KInterface | KImpl | KFor | KType | KConst | KIsland | KGraph | KExtern | KClass | KHost | KFrom | KBudget | KDomain | KSlot | KAdapter | KPlugin | KLoad | KProject | KContract | KInto | KPolicy | KDelay | KDiscard | KWhere | KState | KIn | KOut | KPure | KReads | KWrites | KFlow | KAsync | KAwait | KCheckpoint | KDefer | KInout | KMut | KDyn | KLet | KVar | KElse | KIf | KMatch | KWhile | KLoop | KBreak | KContinue | KReturn | KRace | KIs | KAs | KTrue | KFalse | KSelf | KSelfType | KPanic | TLParen | TRParen | TLBrace | TRBrace | TLBracket | TRBracket | TComma | TSemicolon | TColon | TColonColon | TTurbofish | TDot | TDotDot | TDotDotEq | TQuestion | TQuestionQuestion | TAt | TAtColon | TArrow | TFatArrow | TLeftArrow | TBidiArrow | TPipeOp | TPlus | TMinus | TStar | TSlash | TPercent | TPlusEq | TMinusEq | TStarEq | TSlashEq | TPercentEq | TEq | TEqEq | TNotEq | TLt | TLtEq | TGtEq | TSpaceship | TAndAnd | TOrOr | TBang | TAmp | TPipe | TCaret | TTilde | TShl | TEof: false;
		};
	}

	public function expectTypeGt():Result<Bool, ParseError> {
		if (pendingGt > 0) {
			pendingGt--;
			return Ok(true);
		}
		var t = peek();
		return switch (t.kind) {
			case TGt:
				advance();
				Ok(true);
			case TShr:
				advance();
				pendingGt = 1;
				Ok(true);
			case TUShr:
				advance();
				pendingGt = 2;
				Ok(true);
			case TInt(_, _) | TFloat(_, _) | TString(_) | TRawString(_) | TChar(_) | TStringStart(_) | TStringMid(_) | TStringEnd(_) | TInterpStart | TInterpEnd | TIdent(_) | TSpecial(_) | KModule | KImport | KPub | KPrivate | KFn | KRecord | KEnum | KInterface | KImpl | KFor | KType | KConst | KIsland | KGraph | KExtern | KClass | KHost | KFrom | KBudget | KDomain | KSlot | KAdapter | KPlugin | KLoad | KProject | KContract | KInto | KPolicy | KDelay | KDiscard | KWhere | KState | KIn | KOut | KPure | KReads | KWrites | KFlow | KAsync | KAwait | KCheckpoint | KDefer | KInout | KMut | KDyn | KLet | KVar | KElse | KIf | KMatch | KWhile | KLoop | KBreak | KContinue | KReturn | KRace | KIs | KAs | KTrue | KFalse | KSelf | KSelfType | KPanic | TLParen | TRParen | TLBrace | TRBrace | TLBracket | TRBracket | TComma | TSemicolon | TColon | TColonColon | TTurbofish | TDot | TDotDot | TDotDotEq | TQuestion | TQuestionQuestion | TAt | TAtColon | TArrow | TFatArrow | TLeftArrow | TBidiArrow | TPipeOp | TPlus | TMinus | TStar | TSlash | TPercent | TPlusEq | TMinusEq | TStarEq | TSlashEq | TPercentEq | TEq | TEqEq | TNotEq | TLt | TLtEq | TGtEq | TSpaceship | TAndAnd | TOrOr | TBang | TAmp | TPipe | TCaret | TTilde | TShl | TEof:
				fail("Expected '>', found '" + t.lexeme + "'", t.span);
		};
	}

	static function kindName(k:TokenKind):String {
		return switch (k) {
			case TInt(_, _): "TInt";
			case TFloat(_, _): "TFloat";
			case TString(_): "TString";
			case TRawString(_): "TRawString";
			case TChar(_): "TChar";
			case TStringStart(_): "TStringStart";
			case TStringMid(_): "TStringMid";
			case TStringEnd(_): "TStringEnd";
			case TInterpStart: "TInterpStart";
			case TInterpEnd: "TInterpEnd";
			case TIdent(_): "TIdent";
			case TSpecial(_): "TSpecial";
			case KModule: "KModule";
			case KImport: "KImport";
			case KPub: "KPub";
			case KPrivate: "KPrivate";
			case KFn: "KFn";
			case KRecord: "KRecord";
			case KEnum: "KEnum";
			case KInterface: "KInterface";
			case KImpl: "KImpl";
			case KFor: "KFor";
			case KType: "KType";
			case KConst: "KConst";
			case KIsland: "KIsland";
			case KGraph: "KGraph";
			case KExtern: "KExtern";
			case KClass: "KClass";
			case KHost: "KHost";
			case KFrom: "KFrom";
			case KBudget: "KBudget";
			case KDomain: "KDomain";
			case KSlot: "KSlot";
			case KAdapter: "KAdapter";
			case KPlugin: "KPlugin";
			case KLoad: "KLoad";
			case KProject: "KProject";
			case KContract: "KContract";
			case KInto: "KInto";
			case KPolicy: "KPolicy";
			case KDelay: "KDelay";
			case KDiscard: "KDiscard";
			case KWhere: "KWhere";
			case KState: "KState";
			case KIn: "KIn";
			case KOut: "KOut";
			case KPure: "KPure";
			case KReads: "KReads";
			case KWrites: "KWrites";
			case KFlow: "KFlow";
			case KAsync: "KAsync";
			case KAwait: "KAwait";
			case KCheckpoint: "KCheckpoint";
			case KDefer: "KDefer";
			case KInout: "KInout";
			case KMut: "KMut";
			case KDyn: "KDyn";
			case KLet: "KLet";
			case KVar: "KVar";
			case KElse: "KElse";
			case KIf: "KIf";
			case KMatch: "KMatch";
			case KWhile: "KWhile";
			case KLoop: "KLoop";
			case KBreak: "KBreak";
			case KContinue: "KContinue";
			case KReturn: "KReturn";
			case KRace: "KRace";
			case KIs: "KIs";
			case KAs: "KAs";
			case KTrue: "KTrue";
			case KFalse: "KFalse";
			case KSelf: "KSelf";
			case KSelfType: "KSelfType";
			case KPanic: "KPanic";
			case TLParen: "TLParen";
			case TRParen: "TRParen";
			case TLBrace: "TLBrace";
			case TRBrace: "TRBrace";
			case TLBracket: "TLBracket";
			case TRBracket: "TRBracket";
			case TComma: "TComma";
			case TSemicolon: "TSemicolon";
			case TColon: "TColon";
			case TColonColon: "TColonColon";
			case TTurbofish: "TTurbofish";
			case TDot: "TDot";
			case TDotDot: "TDotDot";
			case TDotDotEq: "TDotDotEq";
			case TQuestion: "TQuestion";
			case TQuestionQuestion: "TQuestionQuestion";
			case TAt: "TAt";
			case TAtColon: "TAtColon";
			case TArrow: "TArrow";
			case TFatArrow: "TFatArrow";
			case TLeftArrow: "TLeftArrow";
			case TBidiArrow: "TBidiArrow";
			case TPipeOp: "TPipeOp";
			case TPlus: "TPlus";
			case TMinus: "TMinus";
			case TStar: "TStar";
			case TSlash: "TSlash";
			case TPercent: "TPercent";
			case TPlusEq: "TPlusEq";
			case TMinusEq: "TMinusEq";
			case TStarEq: "TStarEq";
			case TSlashEq: "TSlashEq";
			case TPercentEq: "TPercentEq";
			case TEq: "TEq";
			case TEqEq: "TEqEq";
			case TNotEq: "TNotEq";
			case TLt: "TLt";
			case TLtEq: "TLtEq";
			case TGt: "TGt";
			case TGtEq: "TGtEq";
			case TSpaceship: "TSpaceship";
			case TAndAnd: "TAndAnd";
			case TOrOr: "TOrOr";
			case TBang: "TBang";
			case TAmp: "TAmp";
			case TPipe: "TPipe";
			case TCaret: "TCaret";
			case TTilde: "TTilde";
			case TShl: "TShl";
			case TShr: "TShr";
			case TUShr: "TUShr";
			case TEof: "TEof";
		};
	}

	public static function isIntTok(k:TokenKind):Bool {
		return switch (k) {
			case TInt(_, _): true;
			case TFloat(_, _) | TString(_) | TRawString(_) | TChar(_) | TStringStart(_) | TStringMid(_) | TStringEnd(_) | TInterpStart | TInterpEnd | TIdent(_) | TSpecial(_) | KModule | KImport | KPub | KPrivate | KFn | KRecord | KEnum | KInterface | KImpl | KFor | KType | KConst | KIsland | KGraph | KExtern | KClass | KHost | KFrom | KBudget | KDomain | KSlot | KAdapter | KPlugin | KLoad | KProject | KContract | KInto | KPolicy | KDelay | KDiscard | KWhere | KState | KIn | KOut | KPure | KReads | KWrites | KFlow | KAsync | KAwait | KCheckpoint | KDefer | KInout | KMut | KDyn | KLet | KVar | KElse | KIf | KMatch | KWhile | KLoop | KBreak | KContinue | KReturn | KRace | KIs | KAs | KTrue | KFalse | KSelf | KSelfType | KPanic | TLParen | TRParen | TLBrace | TRBrace | TLBracket | TRBracket | TComma | TSemicolon | TColon | TColonColon | TTurbofish | TDot | TDotDot | TDotDotEq | TQuestion | TQuestionQuestion | TAt | TAtColon | TArrow | TFatArrow | TLeftArrow | TBidiArrow | TPipeOp | TPlus | TMinus | TStar | TSlash | TPercent | TPlusEq | TMinusEq | TStarEq | TSlashEq | TPercentEq | TEq | TEqEq | TNotEq | TLt | TLtEq | TGt | TGtEq | TSpaceship | TAndAnd | TOrOr | TBang | TAmp | TPipe | TCaret | TTilde | TShl | TShr | TUShr | TEof: false;
		};
	}

	public static function isStringTok(k:TokenKind):Bool {
		return switch (k) {
			case TString(_): true;
			case TInt(_, _) | TFloat(_, _) | TRawString(_) | TChar(_) | TStringStart(_) | TStringMid(_) | TStringEnd(_) | TInterpStart | TInterpEnd | TIdent(_) | TSpecial(_) | KModule | KImport | KPub | KPrivate | KFn | KRecord | KEnum | KInterface | KImpl | KFor | KType | KConst | KIsland | KGraph | KExtern | KClass | KHost | KFrom | KBudget | KDomain | KSlot | KAdapter | KPlugin | KLoad | KProject | KContract | KInto | KPolicy | KDelay | KDiscard | KWhere | KState | KIn | KOut | KPure | KReads | KWrites | KFlow | KAsync | KAwait | KCheckpoint | KDefer | KInout | KMut | KDyn | KLet | KVar | KElse | KIf | KMatch | KWhile | KLoop | KBreak | KContinue | KReturn | KRace | KIs | KAs | KTrue | KFalse | KSelf | KSelfType | KPanic | TLParen | TRParen | TLBrace | TRBrace | TLBracket | TRBracket | TComma | TSemicolon | TColon | TColonColon | TTurbofish | TDot | TDotDot | TDotDotEq | TQuestion | TQuestionQuestion | TAt | TAtColon | TArrow | TFatArrow | TLeftArrow | TBidiArrow | TPipeOp | TPlus | TMinus | TStar | TSlash | TPercent | TPlusEq | TMinusEq | TStarEq | TSlashEq | TPercentEq | TEq | TEqEq | TNotEq | TLt | TLtEq | TGt | TGtEq | TSpaceship | TAndAnd | TOrOr | TBang | TAmp | TPipe | TCaret | TTilde | TShl | TShr | TUShr | TEof: false;
		};
	}

	public static function isIdentTok(k:TokenKind):Bool {
		return switch (k) {
			case TIdent(_): true;
			case TInt(_, _) | TFloat(_, _) | TString(_) | TRawString(_) | TChar(_) | TStringStart(_) | TStringMid(_) | TStringEnd(_) | TInterpStart | TInterpEnd | TSpecial(_) | KModule | KImport | KPub | KPrivate | KFn | KRecord | KEnum | KInterface | KImpl | KFor | KType | KConst | KIsland | KGraph | KExtern | KClass | KHost | KFrom | KBudget | KDomain | KSlot | KAdapter | KPlugin | KLoad | KProject | KContract | KInto | KPolicy | KDelay | KDiscard | KWhere | KState | KIn | KOut | KPure | KReads | KWrites | KFlow | KAsync | KAwait | KCheckpoint | KDefer | KInout | KMut | KDyn | KLet | KVar | KElse | KIf | KMatch | KWhile | KLoop | KBreak | KContinue | KReturn | KRace | KIs | KAs | KTrue | KFalse | KSelf | KSelfType | KPanic | TLParen | TRParen | TLBrace | TRBrace | TLBracket | TRBracket | TComma | TSemicolon | TColon | TColonColon | TTurbofish | TDot | TDotDot | TDotDotEq | TQuestion | TQuestionQuestion | TAt | TAtColon | TArrow | TFatArrow | TLeftArrow | TBidiArrow | TPipeOp | TPlus | TMinus | TStar | TSlash | TPercent | TPlusEq | TMinusEq | TStarEq | TSlashEq | TPercentEq | TEq | TEqEq | TNotEq | TLt | TLtEq | TGt | TGtEq | TSpaceship | TAndAnd | TOrOr | TBang | TAmp | TPipe | TCaret | TTilde | TShl | TShr | TUShr | TEof: false;
		};
	}

	public static function isSpecialTok(k:TokenKind):Bool {
		return switch (k) {
			case TSpecial(_): true;
			case TInt(_, _) | TFloat(_, _) | TString(_) | TRawString(_) | TChar(_) | TStringStart(_) | TStringMid(_) | TStringEnd(_) | TInterpStart | TInterpEnd | TIdent(_) | KModule | KImport | KPub | KPrivate | KFn | KRecord | KEnum | KInterface | KImpl | KFor | KType | KConst | KIsland | KGraph | KExtern | KClass | KHost | KFrom | KBudget | KDomain | KSlot | KAdapter | KPlugin | KLoad | KProject | KContract | KInto | KPolicy | KDelay | KDiscard | KWhere | KState | KIn | KOut | KPure | KReads | KWrites | KFlow | KAsync | KAwait | KCheckpoint | KDefer | KInout | KMut | KDyn | KLet | KVar | KElse | KIf | KMatch | KWhile | KLoop | KBreak | KContinue | KReturn | KRace | KIs | KAs | KTrue | KFalse | KSelf | KSelfType | KPanic | TLParen | TRParen | TLBrace | TRBrace | TLBracket | TRBracket | TComma | TSemicolon | TColon | TColonColon | TTurbofish | TDot | TDotDot | TDotDotEq | TQuestion | TQuestionQuestion | TAt | TAtColon | TArrow | TFatArrow | TLeftArrow | TBidiArrow | TPipeOp | TPlus | TMinus | TStar | TSlash | TPercent | TPlusEq | TMinusEq | TStarEq | TSlashEq | TPercentEq | TEq | TEqEq | TNotEq | TLt | TLtEq | TGt | TGtEq | TSpaceship | TAndAnd | TOrOr | TBang | TAmp | TPipe | TCaret | TTilde | TShl | TShr | TUShr | TEof: false;
		};
	}

	public static function isIntOrIdentTok(k:TokenKind):Bool {
		return switch (k) {
			case TInt(_, _) | TIdent(_): true;
			case TFloat(_, _) | TString(_) | TRawString(_) | TChar(_) | TStringStart(_) | TStringMid(_) | TStringEnd(_) | TInterpStart | TInterpEnd | TSpecial(_) | KModule | KImport | KPub | KPrivate | KFn | KRecord | KEnum | KInterface | KImpl | KFor | KType | KConst | KIsland | KGraph | KExtern | KClass | KHost | KFrom | KBudget | KDomain | KSlot | KAdapter | KPlugin | KLoad | KProject | KContract | KInto | KPolicy | KDelay | KDiscard | KWhere | KState | KIn | KOut | KPure | KReads | KWrites | KFlow | KAsync | KAwait | KCheckpoint | KDefer | KInout | KMut | KDyn | KLet | KVar | KElse | KIf | KMatch | KWhile | KLoop | KBreak | KContinue | KReturn | KRace | KIs | KAs | KTrue | KFalse | KSelf | KSelfType | KPanic | TLParen | TRParen | TLBrace | TRBrace | TLBracket | TRBracket | TComma | TSemicolon | TColon | TColonColon | TTurbofish | TDot | TDotDot | TDotDotEq | TQuestion | TQuestionQuestion | TAt | TAtColon | TArrow | TFatArrow | TLeftArrow | TBidiArrow | TPipeOp | TPlus | TMinus | TStar | TSlash | TPercent | TPlusEq | TMinusEq | TStarEq | TSlashEq | TPercentEq | TEq | TEqEq | TNotEq | TLt | TLtEq | TGt | TGtEq | TSpaceship | TAndAnd | TOrOr | TBang | TAmp | TPipe | TCaret | TTilde | TShl | TShr | TUShr | TEof: false;
		};
	}

	public static function extractStringVal(tok:Token):Null<String> {
		return switch (tok.kind) {
			case TString(v): v;
			case TRawString(v): v;
			default: null;
		};
	}

	public static function kindEq(a:TokenKind, b:TokenKind):Bool {
		return kindName(a) == kindName(b);
	}

	public inline function isIdent(t:Token):Bool {
		return kindEq(t.kind, TIdent(""));
	}

	public function getNameLike(t:Token):Null<String> {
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

	public function expectIdent(label:String):Result<Ident, ParseError> {
		var t = peek();
		var n = getNameLike(t);
		if (n != null) {
			advance();
			return Ok({name: n, span: t.span});
		}
		return fail("Expected " + label + ", found '" + t.lexeme + "'", t.span);
	}

	public function expectStrictIdent(label:String):Result<Ident, ParseError> {
		var t = peek();
		var n = getNameLike(t);
		if (kindEq(t.kind, TIdent("")) && n != null) {
			advance();
			return Ok({name: n, span: t.span});
		}
		return fail("Expected " + label + ", found '" + t.lexeme + "'", t.span);
	}

	public function skipSeps():Void {
		while (eatKind(TSemicolon) || eatKind(TComma)) {}
	}

	public function eatStmtSep():Void {
		eatKind(TSemicolon);
	}

	public function parseDottedPath():Result<Array<String>, ParseError> {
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

	public function matchIdentWord(word:String):Bool {
		var t = peek();
		return isIdentTok(t.kind) && t.lexeme == word;
	}

	public function hasAttrNamed(attrs:Array<Attr>, name:String):Bool {
		for (i in 0...attrs.length) {
			if (attrs[i].name == name) return true;
		}
		return false;
	}

	public function skipBalancedBraces():Result<Bool, ParseError> {
		var start = prev().span;
		var bDepth = 1;
		while (!isAtEnd() && bDepth > 0) {
			if (eatKind(TLBrace)) {
				bDepth++;
			} else if (eatKind(TRBrace)) {
				bDepth--;
			} else {
				advance();
			}
		}
		if (bDepth > 0) return fail("Unclosed '{' before EOF", start);
		return Ok(true);
	}
}
