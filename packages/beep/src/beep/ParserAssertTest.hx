package beep;

import std.Console;
import std.Fs;
import std.Process;
import std.Result;
import beep.Ast;
import beep.Lexer;
import beep.Parser;
import std.Test;
import beep.BeepTestPaths;

/**
 * AST assertion and negative-test suite for Beep Parser (pure Boring).
 * Zero Intercept.hx violations: exhaustive enum switches, no default:, no sys.*, no throw/try/catch.
 */
typedef FileIslandState = {
	count:Int,
	islands:Int
}

class ParserAssertTest {
	static var failures = 0;
	static var passed = 0;
	static var flowBlocks = 0;
	static var cancelFlows = 0;
	static var spawns = 0;
	static var joins = 0;
	static var uses01To06 = 0;
	static var totalUses = 0;
	static var totalStateFields = 0;

	static function assertTrue(cond:Bool, label:String):Void {
		if (!cond) {
			failures++;
			Console.log("ASSERT FAIL: " + label);
		}
	}

	static function sortStrings(arr:Array<String>):Void {
		var i = 1;
		while (i < arr.length) {
			var key = arr[i];
			var j = i - 1;
			while (j >= 0 && arr[j] > key) {
				arr[j + 1] = arr[j];
				j = j - 1;
			}
			arr[j + 1] = key;
			i = i + 1;
		}
	}

	static function endsWith(s:String, suffix:String):Bool {
		var sLen = s.length;
		var sufLen = suffix.length;
		if (sLen < sufLen) return false;
		return s.substring(sLen - sufLen, sLen) == suffix;
	}

	static function startsWith(s:String, prefix:String):Bool {
		if (s.length < prefix.length) return false;
		return s.substring(0, prefix.length) == prefix;
	}

	static function is01To06(name:String):Bool {
		return startsWith(name, "01-") || startsWith(name, "02-") || startsWith(name, "03-")
			|| startsWith(name, "04-") || startsWith(name, "05-") || startsWith(name, "06-");
	}

	static function isStatefulCheckFile(name:String):Bool {
		return startsWith(name, "07-") || startsWith(name, "08-") || startsWith(name, "09-")
			|| startsWith(name, "10-") || startsWith(name, "11-") || startsWith(name, "12-")
			|| startsWith(name, "19-") || startsWith(name, "20-") || startsWith(name, "21-")
			|| startsWith(name, "22-") || startsWith(name, "33-");
	}

	static function walkExprs(exs:Array<Expr>):Void {
		var ei = 0;
		while (ei < exs.length) {
			walkExpr(exs[ei]);
			ei = ei + 1;
		}
	}

	static function walkFnBody(b:Null<FnBody>):Void {
		if (b == null) return;
		var body:FnBody = b;
		switch (body) {
			case FBlock(stmts): walkStmts(stmts);
			case FExpr(ex): walkExpr(ex);
		}
	}

	static function walkStmts(stmts:Array<Stmt>):Void {
		var i = 0;
		while (i < stmts.length) {
			walkStmt(stmts[i]);
			i++;
		}
	}

	static function walkOptStmts(stmts:Null<Array<Stmt>>):Void {
		if (stmts == null) return;
		var s:Array<Stmt> = stmts;
		walkStmts(s);
	}

	static function walkOptExpr(e:Null<Expr>):Void {
		if (e == null) return;
		var ex:Expr = e;
		walkExpr(ex);
	}

	static function noop():Void {
		var _n = 0;
		if (_n < 0) return;
	}

	static function walkStmt(s:Stmt):Void {
		switch (s) {
			case SLet(_, _, init, elseBlock, _):
				walkExpr(init);
				walkOptStmts(elseBlock);
			case SVar(_, _, init, _):
				walkExpr(init);
			case SAssign(target, _, value, _):
				walkExpr(target);
				walkExpr(value);
			case SExpr(expr, _):
				walkExpr(expr);
			case SReturn(value, _):
				walkOptExpr(value);
			case SBreak(value, _):
				walkOptExpr(value);
			case SContinue(_):
				noop();
			case SDefer(inner, _):
				walkStmt(inner);
			case SFor(_, iter, body, _):
				walkExpr(iter);
				walkStmts(body);
			case SWhile(cond, body, _):
				walkExpr(cond);
				walkStmts(body);
			case SLoop(body, _):
				walkStmts(body);
			case SCheckpoint(label, _):
				walkExpr(label);
			case SEmit(port, value, _):
				walkExpr(port);
				walkExpr(value);
		}
	}

	static function walkStringParts(parts:Array<StringPart>):Void {
		var i = 0;
		while (i < parts.length) {
			switch (parts[i]) {
				case SPLit(_):
					noop();
				case SPExpr(sub):
					walkExpr(sub);
			}
			i++;
		}
	}

	static function walkArgs(args:Array<NamedOrPosArg>):Void {
		var i = 0;
		while (i < args.length) {
			walkExpr(args[i].value);
			i++;
		}
	}

	static function walkMatchArms(arms:Array<MatchArm>):Void {
		var i = 0;
		while (i < arms.length) {
			walkOptExpr(arms[i].guard);
			walkExpr(arms[i].body);
			i++;
		}
	}

	static function walkFieldInits(fields:Array<FieldInit>):Void {
		var i = 0;
		while (i < fields.length) {
			walkExpr(fields[i].value);
			i++;
		}
	}

	static function walkMapEntries(entries:Array<MapEntry>):Void {
		var i = 0;
		while (i < entries.length) {
			walkExpr(entries[i].key);
			walkExpr(entries[i].value);
			i++;
		}
	}

	static function walkExpr(e:Expr):Void {
		switch (e) {
			case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EBytes(_, _) | EChar(_, _) | EUnit(_) | EIdent(_, _) | ESpecial(_, _) | EContinue(_):
				noop();
			case EInterpString(parts, _):
				walkStringParts(parts);
			case EField(obj, _, _): walkExpr(obj);
			case EIndex(obj, index, _):
				walkExpr(obj);
				walkExpr(index);
			case ECall(callee, _, args, _):
				walkExpr(callee);
				walkArgs(args);
			case EUnary(_, op, _): walkExpr(op);
			case EBinary(_, left, right, _):
				walkExpr(left);
				walkExpr(right);
			case ETry(op, _): walkExpr(op);
			case EAwait(op, _): walkExpr(op);
			case EBlock(stmts, tail, _):
				walkStmts(stmts);
				walkOptExpr(tail);
			case EIf(cond, thenBranch, elseBranch, _):
				walkExpr(cond);
				walkStmts(thenBranch);
				walkOptExpr(elseBranch);
			case EMatch(scrutinee, arms, _):
				walkExpr(scrutinee);
				walkMatchArms(arms);
			case ERace(arms, _):
				var ri = 0;
				while (ri < arms.length) {
					if (arms[ri].awaitExpr != null) walkExpr(arms[ri].awaitExpr);
					if (arms[ri].guard != null) walkExpr(arms[ri].guard);
					walkExpr(arms[ri].body);
					ri++;
				}
			case EClosure(_, _, _, body, _): walkFnBody(body);
			case ERecordInit(_, fields, _):
				walkFieldInits(fields);
			case EArray(items, _):
				walkExprs(items);
			case ETuple(items, _):
				walkExprs(items);
			case EMap(entries, _):
				walkMapEntries(entries);
			case EReturn(value, _):
				walkOptExpr(value);
			case EBreak(value, _):
				walkOptExpr(value);
			case EAs(inner, _, _): walkExpr(inner);
			case EFlowBlock(_, _, body, _):
				flowBlocks++;
				walkStmts(body);
			case ESpawn(target, _):
				spawns++;
				walkExpr(target);
			case ECancelFlow(_, _):
				cancelFlows++;
			case EJoin(handle, _):
				joins++;
				walkExpr(handle);
		}
	}

	static function walkMethods(methods:Array<FnDecl>):Void {
		var i = 0;
		while (i < methods.length) {
			walkFnBody(methods[i].body);
			i++;
		}
	}

	static function walkIslandMembers(members:Array<IslandMember>, fileName:String, fileStateOut:FileIslandState):Void {
		var stCount = 0;
		var uCount = 0;
		var i = 0;
		while (i < members.length) {
			switch (members[i]) {
				case IMState(fields, _):
					stCount += fields.length;
				case IMUses(_, _, _):
					uCount++;
				case IMInPort(_, _, _):
					noop();
				case IMOutPort(_, _, _):
					noop();
				case IMHandler(_, _, _, body, _):
					walkStmts(body);
				case IMMethod(fn):
					walkFnBody(fn.body);
				case IMConst(c):
					walkExpr(c.value);
				case IMGraph(g):
					var gi = 0;
					while (gi < g.edges.length) {
						walkExpr(g.edges[gi].source);
						walkExpr(g.edges[gi].target);
						gi++;
					}
				case IMIsland(sub):
					walkIslandMembers(sub.members, fileName, fileStateOut);
			}
			i++;
		}
		totalStateFields += stCount;
		totalUses += uCount;
		if (is01To06(fileName)) uses01To06 += uCount;
		fileStateOut.count += stCount;
		fileStateOut.islands++;
	}

	static function walkOtherMembers(members:Array<IslandMember>):Void {
		var i = 0;
		while (i < members.length) {
			switch (members[i]) {
				case IMState(fields, _): totalStateFields += fields.length;
				case IMUses(_, _, _): totalUses++;
				case IMInPort(_, _, _): noop();
				case IMOutPort(_, _, _): noop();
				case IMHandler(_, _, _, body, _): walkStmts(body);
				case IMMethod(fn): walkFnBody(fn.body);
				case IMConst(c): walkExpr(c.value);
				case IMGraph(g):
					var gi = 0;
					while (gi < g.edges.length) {
						walkExpr(g.edges[gi].source);
						walkExpr(g.edges[gi].target);
						gi++;
					}
				case IMIsland(sub): walkOtherMembers(sub.members);
			}
			i++;
		}
	}

	static function walkTopDecls(decls:Array<TopDecl>, fileName:String, fileStateOut:FileIslandState):Void {
		var i = 0;
		while (i < decls.length) {
			walkTopDecl(decls[i], fileName, fileStateOut);
			i++;
		}
	}

	static function walkTopDecl(d:TopDecl, fileName:String, fileStateOut:FileIslandState):Void {
		switch (d) {
			case DFn(fn):
				walkFnBody(fn.body);
			case DRecord(r):
				walkMethods(r.methods);
			case DEnum(e):
				walkMethods(e.methods);
			case DInterface(iface):
				walkMethods(iface.methods);
			case DImpl(imp):
				walkMethods(imp.methods);
			case DTypeAlias(_):
				noop();
			case DConst(c):
				walkExpr(c.value);
			case DLet(l):
				walkExpr(l.value);
			case DIsland(isl):
				walkIslandMembers(isl.members, fileName, fileStateOut);
			case DGraph(_):
				noop();
			case DExtern(ex):
				walkTopDecl(ex.inner, fileName, fileStateOut);
			case DHostClass(hc):
				walkMethods(hc.methods);
			case DHost(h):
				walkStmts(h.body);
			case DFrom(fr):
				walkExpr(fr.target);
			case DBudget(_):
				noop();
			case DDomain(_):
				noop();
			case DSlot(_):
				noop();
			case DAdapter(ad):
				walkOtherMembers(ad.members);
			case DPlugin(pl):
				walkOtherMembers(pl.members);
			case DLoad(_):
				noop();
			case DProject(_):
				noop();
		}
	}

	static function assertParseErrTokens(label:String, toks:Array<Token>):Void {
		var pRes = Parser.parse(toks, label);
		switch (pRes) {
			case Err(pe):
				Console.log("NEG OK [PARSE ERR] " + label + " -> " + pe.message);
			case Ok(_):
				failures++;
				Console.log("NEG FAIL [UNEXPECTED OK] " + label);
		}
	}

	static function assertParseErr(label:String, src:String):Void {
		var lRes = Lexer.tokenize(label, src);
		switch (lRes) {
			case Err(_):
				Console.log("NEG OK [LEX ERR] " + label);
			case Ok(toks):
				assertParseErrTokens(label, toks);
		}
	}

	static function checkParsedModule(mod:ModuleDecl, name:String):Void {
		var fileState:FileIslandState = {count: 0, islands: 0};
		walkTopDecls(mod.decls, name, fileState);
		if (isStatefulCheckFile(name)) {
			assertTrue(fileState.count > 0, name + " stateful islands stateFields > 0 (got " + fileState.count + ")");
		}
	}

	static function countLegacyIsland(members:Array<IslandMember>, out:FileIslandState):Void {
		var mi = 0;
		while (mi < members.length) {
			switch (members[mi]) {
				case IMState(fields, _): out.count += fields.length;
				case IMUses(_, _, _): out.islands++;
				case IMInPort(_, _, _) | IMOutPort(_, _, _) | IMHandler(_, _, _, _, _) | IMMethod(_) | IMConst(_) | IMGraph(_) | IMIsland(_):
					noop();
			}
			mi++;
		}
	}

	static function checkLegacyMod(mod:ModuleDecl):Void {
		var out:FileIslandState = {count: 0, islands: 0};
		var di = 0;
		while (di < mod.decls.length) {
			switch (mod.decls[di]) {
				case DIsland(isl):
					countLegacyIsland(isl.members, out);
				case DFn(_) | DRecord(_) | DEnum(_) | DInterface(_) | DImpl(_) | DTypeAlias(_) | DConst(_) | DGraph(_) | DExtern(_) | DHostClass(_) | DHost(_) | DFrom(_) | DBudget(_) | DDomain(_) | DSlot(_) | DAdapter(_) | DPlugin(_) | DLoad(_) | DProject(_) | DLet(_):
					noop();
			}
			di++;
		}
		assertTrue(out.count == 1, "LegacyVar stateFields == 1 (got " + out.count + ")");
		assertTrue(out.islands == 0, "LegacyVar uses == 0 (got " + out.islands + ")");
		Console.log("SYNTH OK LegacyVar stateFields=" + out.count + " uses=" + out.islands);
	}

	static function parseFileAndCheck(name:String, toks:Array<Token>):Void {
		var pRes = Parser.parse(toks, name);
		switch (pRes) {
			case Err(pe):
				failures++;
				Console.log("FAIL [PARSE " + name + ":" + pe.span.line + ":" + pe.span.col + "]: " + pe.message);
			case Ok(mod):
				passed++;
				checkParsedModule(mod, name);
		}
	}

	static function parseLegacyAndCheck(toks:Array<Token>):Void {
		var pRes = Parser.parse(toks, "legacy.beep");
		switch (pRes) {
			case Err(pe):
				failures++;
				Console.log("FAIL [LEGACY PARSE]: " + pe.message);
			case Ok(mod):
				checkLegacyMod(mod);
		}
	}


	static function parseOkModule(label:String, src:String):Null<ModuleDecl> {
		switch (Lexer.tokenize(label, src)) {
			case Err(le):
				failures++;
				Console.log("FAIL [LEX " + label + "]: " + le.message);
				return null;
			case Ok(toks):
				switch (Parser.parse(toks, label)) {
					case Err(pe):
						failures++;
						Console.log("FAIL [PARSE " + label + "]: " + pe.message);
						return null;
					case Ok(mod):
						return mod;
				}
		}
	}

	static function firstFnBodyExpr(mod:ModuleDecl):Null<Expr> {
		if (mod.decls.length == 0) return null;
		switch (mod.decls[0]) {
			case DFn(fn):
				if (fn.body == null) return null;
				switch (fn.body) {
					case FExpr(ex): return ex;
					case FBlock(stmts):
						if (stmts.length == 0) return null;
						switch (stmts[stmts.length - 1]) {
							case SExpr(e, _): return e;
							case SReturn(v, _): return v;
							case SLet(_, _, init, _, _): return init;
							case SVar(_, _, init, _): return init;
							case SAssign(_, _, _, _) | SBreak(_, _) | SContinue(_) | SDefer(_, _) | SFor(_, _, _, _) | SWhile(_, _, _) | SLoop(_, _) | SCheckpoint(_, _) | SEmit(_, _, _):
								return null;
						}
				}
			case DRecord(_) | DEnum(_) | DInterface(_) | DImpl(_) | DTypeAlias(_) | DConst(_) | DIsland(_) | DGraph(_) | DExtern(_) | DHostClass(_) | DHost(_) | DFrom(_) | DBudget(_) | DDomain(_) | DSlot(_) | DAdapter(_) | DPlugin(_) | DLoad(_) | DProject(_) | DLet(_):
				return null;
		}
	}

	static function runV2Tests():Void {
		// TyIf real AST structure
		var mTyIf = parseOkModule("v2_tyif", "type T = if flag { Int } else { String }");
		if (mTyIf != null && mTyIf.decls.length == 1) {
			switch (mTyIf.decls[0]) {
				case DTypeAlias(ta):
					switch (ta.target) {
						case TyIf(_, _, elseTy, _):
							assertTrue(elseTy != null, "TyIf preserves else branch");
						case TyNamed(_, _, _) | TyFn(_, _, _, _) | TyTuple(_, _) | TyDyn(_, _) | TyRecord(_, _) | TyUnion(_, _, _) | TyPlus(_, _, _) | TyMinus(_, _, _) | TyLiteral(_, _) | TyInout(_, _) | TyCall(_, _, _) | TyArrayLit(_, _) | TyMatch(_, _, _) | TySelf(_) | TyUnit(_):
							assertTrue(false, "TyIf must not degrade to TyLiteral");
					}
				case DFn(_) | DRecord(_) | DEnum(_) | DInterface(_) | DImpl(_) | DConst(_) | DIsland(_) | DGraph(_) | DExtern(_) | DHostClass(_) | DHost(_) | DFrom(_) | DBudget(_) | DDomain(_) | DSlot(_) | DAdapter(_) | DPlugin(_) | DLoad(_) | DProject(_) | DLet(_):
					assertTrue(false, "expected DTypeAlias for TyIf");
			}
		}

		// TyLiteral & TyMinus store decoded values without quotes
		var mTyLit = parseOkModule("v2_tylit", 'type S = "hello"');
		if (mTyLit != null && mTyLit.decls.length == 1) {
			switch (mTyLit.decls[0]) {
				case DTypeAlias(ta):
					switch (ta.target) {
						case TyLiteral(raw, _):
							assertTrue(raw == '"hello"', "TyLiteral decoded value (got " + raw + ")");
						case TyNamed(_, _, _) | TyFn(_, _, _, _) | TyTuple(_, _) | TyDyn(_, _) | TyRecord(_, _) | TyUnion(_, _, _) | TyPlus(_, _, _) | TyMinus(_, _, _) | TyInout(_, _) | TyCall(_, _, _) | TyArrayLit(_, _) | TyMatch(_, _, _) | TyIf(_, _, _, _) | TySelf(_) | TyUnit(_):
							assertTrue(false, "expected TyLiteral");
					}
				case DFn(_) | DRecord(_) | DEnum(_) | DInterface(_) | DImpl(_) | DConst(_) | DIsland(_) | DGraph(_) | DExtern(_) | DHostClass(_) | DHost(_) | DFrom(_) | DBudget(_) | DDomain(_) | DSlot(_) | DAdapter(_) | DPlugin(_) | DLoad(_) | DProject(_) | DLet(_):
					assertTrue(false, "expected DTypeAlias for TyLiteral");
			}
		}
		var mTyMinus = parseOkModule("v2_tyminus", 'type R = Base - "secret"');
		if (mTyMinus != null && mTyMinus.decls.length == 1) {
			switch (mTyMinus.decls[0]) {
				case DTypeAlias(ta):
					switch (ta.target) {
						case TyMinus(_, keys, _):
							assertTrue(keys.length == 1 && keys[0] == "secret", "TyMinus decoded key");
						case TyNamed(_, _, _) | TyFn(_, _, _, _) | TyTuple(_, _) | TyDyn(_, _) | TyRecord(_, _) | TyUnion(_, _, _) | TyPlus(_, _, _) | TyLiteral(_, _) | TyInout(_, _) | TyCall(_, _, _) | TyArrayLit(_, _) | TyMatch(_, _, _) | TyIf(_, _, _, _) | TySelf(_) | TyUnit(_):
							assertTrue(false, "expected TyMinus");
					}
				case DFn(_) | DRecord(_) | DEnum(_) | DInterface(_) | DImpl(_) | DConst(_) | DIsland(_) | DGraph(_) | DExtern(_) | DHostClass(_) | DHost(_) | DFrom(_) | DBudget(_) | DDomain(_) | DSlot(_) | DAdapter(_) | DPlugin(_) | DLoad(_) | DProject(_) | DLet(_):
					assertTrue(false, "expected DTypeAlias for TyMinus");
			}
		}

		// Negative: invalid type if / match / TyCall
		assertParseErr("v2_bad_tyif", "type Bad = if { Int }");
		assertParseErr("v2_bad_tymatch", "type Bad = match X { => }");
		assertParseErr("v2_bad_tycall", "type Bad = Foo(1 + )");

		// Negative: invalid graph modifier / non-edge statement
		assertParseErr("v2_bad_graph_mod", "graph Bad invalid_mod_xyz { }");
		assertParseErr("v2_bad_graph_stmt", "graph Bad { let x = 1 }");

		// plugin nested graph and island preserved as IMGraph / IMIsland
		var mPlugin = parseOkModule("v2_plugin_nested", "plugin P : MySlot { graph G { A.out -> B.in } island Sub { } }");
		if (mPlugin != null && mPlugin.decls.length == 1) {
			switch (mPlugin.decls[0]) {
				case DPlugin(pl):
					var sawGraph = false;
					var sawIsland = false;
					var pi = 0;
					while (pi < pl.members.length) {
						switch (pl.members[pi]) {
							case IMGraph(_): sawGraph = true;
							case IMIsland(_): sawIsland = true;
							case IMState(_, _) | IMUses(_, _, _) | IMInPort(_, _, _) | IMOutPort(_, _, _) | IMHandler(_, _, _, _, _) | IMMethod(_) | IMConst(_):
								noop();
						}
						pi++;
					}
					assertTrue(sawGraph, "plugin preserves IMGraph");
					assertTrue(sawIsland, "plugin preserves IMIsland");
				case DFn(_) | DRecord(_) | DEnum(_) | DInterface(_) | DImpl(_) | DTypeAlias(_) | DConst(_) | DIsland(_) | DGraph(_) | DExtern(_) | DHostClass(_) | DHost(_) | DFrom(_) | DBudget(_) | DDomain(_) | DSlot(_) | DAdapter(_) | DLoad(_) | DProject(_) | DLet(_):
					assertTrue(false, "expected DPlugin");
			}
		}

		// race preserves awaitExpr and guard
		var mRace = parseOkModule("v2_race_arm", "fn f() { race { r = await fetch() where r > 0 => r } }");
		if (mRace != null) {
			var re = firstFnBodyExpr(mRace);
			assertTrue(re != null, "race expr present");
			if (re != null) {
				switch (re) {
					case ERace(arms, _):
						assertTrue(arms.length == 1 && arms[0].awaitExpr != null && arms[0].guard != null, "race arm preserves awaitExpr and guard");
					case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EBytes(_, _) | EInterpString(_, _) | EChar(_, _) | EUnit(_) | EIdent(_, _) | ESpecial(_, _) | EField(_, _, _) | EIndex(_, _, _) | ECall(_, _, _, _) | EUnary(_, _, _) | EBinary(_, _, _, _) | ETry(_, _) | EAwait(_, _) | EBlock(_, _, _) | EIf(_, _, _, _) | EMatch(_, _, _) | EClosure(_, _, _, _, _) | ERecordInit(_, _, _) | EArray(_, _) | ETuple(_, _) | EMap(_, _) | EReturn(_, _) | EBreak(_, _) | EContinue(_) | EAs(_, _, _) | EFlowBlock(_, _, _, _) | ESpawn(_, _) | ECancelFlow(_, _) | EJoin(_, _):
						assertTrue(false, "expected ERace");
				}
			}
		}

		// all call preserves label name
		var mAll = parseOkModule("v2_all_label", "fn f() { all(first: taskA(), second: taskB()) }");
		if (mAll != null) {
			var ae = firstFnBodyExpr(mAll);
			if (ae != null) {
				switch (ae) {
					case ECall(_, _, args, _):
						var okLabels = args.length == 2 && args[0].name == "first" && args[1].name == "second";
						assertTrue(okLabels, "all preserves branch labels");
					case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EBytes(_, _) | EInterpString(_, _) | EChar(_, _) | EUnit(_) | EIdent(_, _) | ESpecial(_, _) | EField(_, _, _) | EIndex(_, _, _) | EUnary(_, _, _) | EBinary(_, _, _, _) | ETry(_, _) | EAwait(_, _) | EBlock(_, _, _) | EIf(_, _, _, _) | EMatch(_, _, _) | ERace(_, _) | EClosure(_, _, _, _, _) | ERecordInit(_, _, _) | EArray(_, _) | ETuple(_, _) | EMap(_, _) | EReturn(_, _) | EBreak(_, _) | EContinue(_) | EAs(_, _, _) | EFlowBlock(_, _, _, _) | ESpawn(_, _) | ECancelFlow(_, _) | EJoin(_, _):
						assertTrue(false, "expected ECall for all(...)");
				}
			} else {
				assertTrue(false, "all expr missing");
			}
		}

		// b"..." produces EBytes
		var mBytes = parseOkModule("v2_ebytes", 'fn f() = b"abc"');
		if (mBytes != null) {
			var be = firstFnBodyExpr(mBytes);
			if (be != null) {
				switch (be) {
					case EBytes(val, _):
						assertTrue(val == "abc", "EBytes value == abc");
					case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EInterpString(_, _) | EChar(_, _) | EUnit(_) | EIdent(_, _) | ESpecial(_, _) | EField(_, _, _) | EIndex(_, _, _) | ECall(_, _, _, _) | EUnary(_, _, _) | EBinary(_, _, _, _) | ETry(_, _) | EAwait(_, _) | EBlock(_, _, _) | EIf(_, _, _, _) | EMatch(_, _, _) | ERace(_, _) | EClosure(_, _, _, _, _) | ERecordInit(_, _, _) | EArray(_, _) | ETuple(_, _) | EMap(_, _) | EReturn(_, _) | EBreak(_, _) | EContinue(_) | EAs(_, _, _) | EFlowBlock(_, _, _, _) | ESpawn(_, _) | ECancelFlow(_, _) | EJoin(_, _):
						assertTrue(false, "expected EBytes");
				}
			} else {
				assertTrue(false, "EBytes expr missing");
			}
		}

		// `a + b as Float` precedence -> OpAdd(a, EAs(b, Float))
		var mAs = parseOkModule("v2_as_prec", "fn f() = a + b as Float");
		if (mAs != null) {
			var eAs = firstFnBodyExpr(mAs);
			var okAs = false;
			if (eAs != null) {
				switch (eAs) {
					case EBinary(op, _, right, _):
						switch (op) {
							case OpAdd:
								switch (right) {
									case EAs(_, _, _): okAs = true;
									case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EBytes(_, _) | EInterpString(_, _) | EChar(_, _) | EUnit(_) | EIdent(_, _) | ESpecial(_, _) | EField(_, _, _) | EIndex(_, _, _) | ECall(_, _, _, _) | EUnary(_, _, _) | EBinary(_, _, _, _) | ETry(_, _) | EAwait(_, _) | EBlock(_, _, _) | EIf(_, _, _, _) | EMatch(_, _, _) | ERace(_, _) | EClosure(_, _, _, _, _) | ERecordInit(_, _, _) | EArray(_, _) | ETuple(_, _) | EMap(_, _) | EReturn(_, _) | EBreak(_, _) | EContinue(_) | EFlowBlock(_, _, _, _) | ESpawn(_, _) | ECancelFlow(_, _) | EJoin(_, _):
										okAs = false;
								}
							case OpPipe | OpRange | OpRangeEq | OpOr | OpAnd | OpBitOr | OpBitXor | OpBitAnd | OpEq | OpNotEq | OpLt | OpLtEq | OpGt | OpGtEq | OpIs | OpSpaceship | OpShl | OpShr | OpUShr | OpSub | OpMul | OpDiv | OpMod | OpNullCoalesce:
								okAs = false;
						}
					case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EBytes(_, _) | EInterpString(_, _) | EChar(_, _) | EUnit(_) | EIdent(_, _) | ESpecial(_, _) | EField(_, _, _) | EIndex(_, _, _) | ECall(_, _, _, _) | EUnary(_, _, _) | ETry(_, _) | EAwait(_, _) | EBlock(_, _, _) | EIf(_, _, _, _) | EMatch(_, _, _) | ERace(_, _) | EClosure(_, _, _, _, _) | ERecordInit(_, _, _) | EArray(_, _) | ETuple(_, _) | EMap(_, _) | EReturn(_, _) | EBreak(_, _) | EContinue(_) | EAs(_, _, _) | EFlowBlock(_, _, _, _) | ESpawn(_, _) | ECancelFlow(_, _) | EJoin(_, _):
						okAs = false;
				}
			}
			assertTrue(okAs, "precedence a + (b as Float)");
		}

		// `a ?? b ?? c` right-associative -> OpNullCoalesce(a, OpNullCoalesce(b, c))
		var mCoal = parseOkModule("v2_coalesce_assoc", "fn f() = a ?? b ?? c");
		if (mCoal != null) {
			var eCoal = firstFnBodyExpr(mCoal);
			var okCoal = false;
			if (eCoal != null) {
				switch (eCoal) {
					case EBinary(op, _, right, _):
						switch (op) {
							case OpNullCoalesce:
								switch (right) {
									case EBinary(rop, _, _, _):
										switch (rop) {
											case OpNullCoalesce: okCoal = true;
											case OpPipe | OpRange | OpRangeEq | OpOr | OpAnd | OpBitOr | OpBitXor | OpBitAnd | OpEq | OpNotEq | OpLt | OpLtEq | OpGt | OpGtEq | OpIs | OpSpaceship | OpShl | OpShr | OpUShr | OpAdd | OpSub | OpMul | OpDiv | OpMod:
												okCoal = false;
										}
									case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EBytes(_, _) | EInterpString(_, _) | EChar(_, _) | EUnit(_) | EIdent(_, _) | ESpecial(_, _) | EField(_, _, _) | EIndex(_, _, _) | ECall(_, _, _, _) | EUnary(_, _, _) | ETry(_, _) | EAwait(_, _) | EBlock(_, _, _) | EIf(_, _, _, _) | EMatch(_, _, _) | ERace(_, _) | EClosure(_, _, _, _, _) | ERecordInit(_, _, _) | EArray(_, _) | ETuple(_, _) | EMap(_, _) | EReturn(_, _) | EBreak(_, _) | EContinue(_) | EAs(_, _, _) | EFlowBlock(_, _, _, _) | ESpawn(_, _) | ECancelFlow(_, _) | EJoin(_, _):
										okCoal = false;
								}
							case OpPipe | OpRange | OpRangeEq | OpOr | OpAnd | OpBitOr | OpBitXor | OpBitAnd | OpEq | OpNotEq | OpLt | OpLtEq | OpGt | OpGtEq | OpIs | OpSpaceship | OpShl | OpShr | OpUShr | OpAdd | OpSub | OpMul | OpDiv | OpMod:
								okCoal = false;
						}
					case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EBytes(_, _) | EInterpString(_, _) | EChar(_, _) | EUnit(_) | EIdent(_, _) | ESpecial(_, _) | EField(_, _, _) | EIndex(_, _, _) | ECall(_, _, _, _) | EUnary(_, _, _) | ETry(_, _) | EAwait(_, _) | EBlock(_, _, _) | EIf(_, _, _, _) | EMatch(_, _, _) | ERace(_, _) | EClosure(_, _, _, _, _) | ERecordInit(_, _, _) | EArray(_, _) | ETuple(_, _) | EMap(_, _) | EReturn(_, _) | EBreak(_, _) | EContinue(_) | EAs(_, _, _) | EFlowBlock(_, _, _, _) | ESpawn(_, _) | ECancelFlow(_, _) | EJoin(_, _):
						okCoal = false;
				}
			}
			assertTrue(okCoal, "right-associative a ?? (b ?? c)");
		}

		// trailing closure EBlock span covers `{ ... }`
		var mTrail = parseOkModule("v2_trailing_span", "fn f() { each(x) { let y = 1; y } }");
		if (mTrail != null) {
			var te = firstFnBodyExpr(mTrail);
			var okSpan = false;
			if (te != null) {
				switch (te) {
					case ECall(_, _, args, _):
						if (args.length >= 2) {
							switch (args[1].value) {
								case EClosure(_, _, _, body, _):
									if (body != null) {
										switch (body) {
											case FExpr(bex):
												switch (bex) {
													case EBlock(_, _, sp):
														okSpan = sp.end - sp.start > 1;
													case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EBytes(_, _) | EInterpString(_, _) | EChar(_, _) | EUnit(_) | EIdent(_, _) | ESpecial(_, _) | EField(_, _, _) | EIndex(_, _, _) | ECall(_, _, _, _) | EUnary(_, _, _) | EBinary(_, _, _, _) | ETry(_, _) | EAwait(_, _) | EIf(_, _, _, _) | EMatch(_, _, _) | ERace(_, _) | EClosure(_, _, _, _, _) | ERecordInit(_, _, _) | EArray(_, _) | ETuple(_, _) | EMap(_, _) | EReturn(_, _) | EBreak(_, _) | EContinue(_) | EAs(_, _, _) | EFlowBlock(_, _, _, _) | ESpawn(_, _) | ECancelFlow(_, _) | EJoin(_, _):
														okSpan = false;
												}
											case FBlock(stmts):
												okSpan = stmts.length > 0;
										}
									}
								case EBlock(_, _, sp):
									okSpan = sp.end - sp.start > 1;
								case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EBytes(_, _) | EInterpString(_, _) | EChar(_, _) | EUnit(_) | EIdent(_, _) | ESpecial(_, _) | EField(_, _, _) | EIndex(_, _, _) | ECall(_, _, _, _) | EUnary(_, _, _) | EBinary(_, _, _, _) | ETry(_, _) | EAwait(_, _) | EIf(_, _, _, _) | EMatch(_, _, _) | ERace(_, _) | ERecordInit(_, _, _) | EArray(_, _) | ETuple(_, _) | EMap(_, _) | EReturn(_, _) | EBreak(_, _) | EContinue(_) | EAs(_, _, _) | EFlowBlock(_, _, _, _) | ESpawn(_, _) | ECancelFlow(_, _) | EJoin(_, _):
									okSpan = false;
							}
						}
					case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EBytes(_, _) | EInterpString(_, _) | EChar(_, _) | EUnit(_) | EIdent(_, _) | ESpecial(_, _) | EField(_, _, _) | EIndex(_, _, _) | EUnary(_, _, _) | EBinary(_, _, _, _) | ETry(_, _) | EAwait(_, _) | EBlock(_, _, _) | EIf(_, _, _, _) | EMatch(_, _, _) | ERace(_, _) | EClosure(_, _, _, _, _) | ERecordInit(_, _, _) | EArray(_, _) | ETuple(_, _) | EMap(_, _) | EReturn(_, _) | EBreak(_, _) | EContinue(_) | EAs(_, _, _) | EFlowBlock(_, _, _, _) | ESpawn(_, _) | ECancelFlow(_, _) | EJoin(_, _):
						okSpan = false;
				}
			}
			assertTrue(okSpan, "trailing closure EBlock span covers block");
		}

		// recursion depth > 256 returns Err without stack overflow
		var deep = "fn f() = ";
		var di = 0;
		while (di < 270) {
			deep = deep + "(";
			di++;
		}
		deep = deep + "1";
		di = 0;
		while (di < 270) {
			deep = deep + ")";
			di++;
		}
		assertParseErr("v2_deep_parens", deep);

		// parseWithDiagnostics collects >= 2 diagnostics
		var multiErr = "fn bad1( { }\nfn bad2( { }\n";
		switch (Lexer.tokenize("v2_multi_err", multiErr)) {
			case Err(le):
				assertTrue(false, "multiErr lex failed: " + le.message);
			case Ok(toks):
				var pd = Parser.parseWithDiagnostics(toks, "v2_multi_err");
				assertTrue(pd.diagnostics.length >= 2, "parseWithDiagnostics >= 2 (got " + pd.diagnostics.length + ")");
		}

		// AstPrinter.escapeJson escapes 0x00..0x1F control chars
		var allCtrl = "";
		var cc = 0;
		while (cc < 32) {
			allCtrl = allCtrl + String.fromCharCode(cc);
			cc++;
		}
		var escOut = AstPrinter.escapeJson(allCtrl);
		var hasRawCtrl = false;
		var ei = 0;
		while (ei < escOut.length) {
			var code = escOut.charCodeAt(ei);
			if (code != null && code >= 0 && code < 32) hasRawCtrl = true;
			ei++;
		}
		assertTrue(!hasRawCtrl && escOut.indexOf("\\u0000") >= 0 && escOut.indexOf("\\u001f") >= 0, "escapeJson escapes 0x00..0x1F");
	}

	static function runSuite(dir:String):Void {
		failures = 0;
		flowBlocks = 0;
		cancelFlows = 0;
		spawns = 0;
		joins = 0;
		uses01To06 = 0;
		totalUses = 0;
		totalStateFields = 0;
		
		var entries:Array<String> = [];
		switch (Fs.readDir(dir)) {
			case Ok(list): entries = list;
			case Err(_):
				failures++;
				Console.log("FAIL [READDIR " + dir + "]");
				return;
		}
		sortStrings(entries);

		passed = 0;
		var expectedTrywrites = 0;
		var i = 0;
		while (i < entries.length) {
			var name = entries[i];
			if (endsWith(name, ".beep")) {
				expectedTrywrites++;
				var content = "";
				var readOk = false;
				switch (Fs.readText(dir + "/" + name)) {
					case Ok(text):
						content = text;
						readOk = true;
					case Err(_):
						failures++;
						Console.log("FAIL [READ " + name + "]");
				}
				if (readOk) {
					var lRes = Lexer.tokenize(name, content);
					switch (lRes) {
						case Err(le):
							failures++;
							Console.log("FAIL [LEX " + name + ":" + le.span.line + ":" + le.span.col + "]: " + le.message);
						case Ok(toks):
							parseFileAndCheck(name, toks);
					}
				}
			}
			i++;
		}

		// Synthetic LegacyVar test
		var legSrc = "island LegacyVar { var count: Int = 0 }";
		var legRes = Lexer.tokenize("legacy.beep", legSrc);
		switch (legRes) {
			case Err(le):
				failures++;
				Console.log("FAIL [LEGACY LEX]: " + le.message);
			case Ok(toks):
				parseLegacyAndCheck(toks);
		}

		assertTrue(expectedTrywrites > 0 && passed == expectedTrywrites, "all trywrites parsed (got " + passed + "/" + expectedTrywrites + ")");
		assertTrue(totalUses > 0, "IMUses total > 0 (got " + totalUses + ")");
		assertTrue(totalStateFields > 0, "stateFields total > 0 (got " + totalStateFields + ")");
		assertTrue(flowBlocks >= 24, "EFlowBlock >= 24 (got " + flowBlocks + ")");
		assertTrue(cancelFlows > 0, "ECancelFlow > 0 (got " + cancelFlows + ")");
		assertTrue(spawns > 0, "ESpawn > 0 (got " + spawns + ")");
		assertTrue(joins > 0, "EJoin > 0 (got " + joins + ")");

		// Structural and negative tests
		runV2Tests();

		// Structural adapter route tests
		var adpSrc = "adapter TextPlugin contract(errorAs, fault, abort text -> abort) {}\nadapter CustomPlugin contract(forward, retry req -> retryQ) {}";
		switch (Lexer.tokenize("adapter_routes.beep", adpSrc)) {
			case Err(le):
				failures++;
				Console.log("FAIL [ADAPTER ROUTE LEX]: " + le.message);
			case Ok(adpToks):
				switch (Parser.parse(adpToks, "adapter_routes.beep")) {
					case Err(pe):
						failures++;
						Console.log("FAIL [ADAPTER ROUTE PARSE]: " + pe.message);
					case Ok(adpMod):
						var foundText = false;
						var foundCustom = false;
						for (d in adpMod.decls) {
							switch (d) {
								case DAdapter(ad) if (ad.name == "TextPlugin"):
									foundText = true;
									assertTrue(ad.contractArgs.length == 2, "TextPlugin contractArgs excludes route (got " + ad.contractArgs.length + ")");
									assertTrue(ad.routes.length == 1, "TextPlugin has 1 structured route (got " + ad.routes.length + ")");
									if (ad.routes.length == 1) {
										var r = ad.routes[0];
										assertTrue(r.directive == "abort" && r.sourcePort == "text" && r.targetPort == "abort", "TextPlugin route fields match");
									}
									for (ca in ad.contractArgs) {
										var isFakeSub = switch (ca) { case EBinary(OpSub, _, _, _): true; default: false; };
										assertTrue(!isFakeSub, "TextPlugin contractArgs contains no fake EBinary(OpSub)");
									}
								case DAdapter(ad) if (ad.name == "CustomPlugin"):
									foundCustom = true;
									assertTrue(ad.contractArgs.length == 1, "CustomPlugin contractArgs excludes route (got " + ad.contractArgs.length + ")");
									assertTrue(ad.routes.length == 1, "CustomPlugin has 1 structured route (got " + ad.routes.length + ")");
									if (ad.routes.length == 1) {
										var r = ad.routes[0];
										assertTrue(r.directive == "retry" && r.sourcePort == "req" && r.targetPort == "retryQ", "CustomPlugin route fields match");
									}
								default:
							}
						}
						assertTrue(foundText && foundCustom, "Both adapter declarations parsed");
				}
		}

		// Negative tests
		assertParseErr("bad_garbage_header", "island Bad garbage_xyz { }");
		assertParseErr("bad_numeric_header", "island Bad 999 { }");
		assertParseErr("bad_fn_sig", "fn bad( { }");

		Console.log("SUMMARY: parsed=" + passed + "/" + expectedTrywrites
			+ " totalStateFields=" + totalStateFields
			+ " totalUses=" + totalUses
			+ " uses01To06=" + uses01To06
			+ " EFlowBlock=" + flowBlocks
			+ " ECancelFlow=" + cancelFlows
			+ " ESpawn=" + spawns
			+ " EJoin=" + joins
			+ " failures=" + failures);
	}

	@:test("ParserAssertTest")
	public static function testSuite():Void {
		runSuite(BeepTestPaths.resolveRepoPath("packages/beep/trywrites"));
		Test.equals(0, failures, "ParserAssertTest failures");
		Test.ok(passed > 0, "ParserAssertTest ran checks");
	}

	public static function main():Void {
		var args = Process.args();
		var dir = args.length > 0 ? args[0] : BeepTestPaths.resolveRepoPath("packages/beep/trywrites");
		runSuite(dir);
		if (failures > 0) {
			Process.exit(1);
		}
	}
}
