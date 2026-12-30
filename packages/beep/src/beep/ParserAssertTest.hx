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
			case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EChar(_, _) | EUnit(_) | EIdent(_, _) | ESpecial(_, _) | EContinue(_):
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
				walkMatchArms(arms);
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
				case IMInPort(_, _, _) | IMOutPort(_, _, _) | IMHandler(_, _, _, _, _) | IMMethod(_) | IMConst(_):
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
		var i = 0;
		while (i < entries.length) {
			var name = entries[i];
			if (endsWith(name, ".beep")) {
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

		assertTrue(passed == 48, "48/48 trywrites parsed (got " + passed + ")");
		assertTrue(uses01To06 == 10, "IMUses across 01-06 == 10 (got " + uses01To06 + ")");
		assertTrue(flowBlocks >= 24, "EFlowBlock >= 24 (got " + flowBlocks + ")");
		assertTrue(cancelFlows > 0, "ECancelFlow > 0 (got " + cancelFlows + ")");
		assertTrue(spawns > 0, "ESpawn > 0 (got " + spawns + ")");
		assertTrue(joins > 0, "EJoin > 0 (got " + joins + ")");

		// Negative tests
		assertParseErr("bad_garbage_header", "island Bad garbage_xyz { }");
		assertParseErr("bad_numeric_header", "island Bad 999 { }");
		assertParseErr("bad_fn_sig", "fn bad( { }");

		Console.log("SUMMARY: parsed=" + passed + "/48"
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
