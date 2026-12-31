package beep;

import std.Console;
import std.Fs;
import std.Process;
import std.Result;
import beep.Ast.ModuleDecl;
import beep.BbcReader;
import beep.BbcWriter;
import beep.BirToBbc;
import beep.Lexer;
import beep.Parser;
import beep.Typer;
import beep.TyperLowerSync;
import beep.TyperSymbols;

typedef CollectResult = {
	files:Array<String>,
	errors:Array<String>
}

/**
 * CLI driver for Beep verification (pure Boring):
 * Default mode (strict sync): Lexer.tokenize -> Parser.parse -> TyperSymbols
 * -> Typer -> TyperLowerSync -> BirToBbc -> BbcReader.read round-trip.
 * Explicit `--parse-only` mode: Lexer.tokenize -> Parser.parse validation only.
 */
class Main {
	public static function main():Void {
		var args = Process.args();
		var parseOnly = false;
		var files:Array<String> = [];
		var collectErrors:Array<String> = [];
		var i = 0;
		while (i < args.length) {
			if (args[i] == "--parse-only") {
				parseOnly = true;
			} else {
				var collected = collectBeepFiles(args[i]);
				var fi = 0;
				while (fi < collected.files.length) {
					files.push(collected.files[fi]);
					fi = fi + 1;
				}
				var ei = 0;
				while (ei < collected.errors.length) {
					var err = collected.errors[ei];
					Console.log("FAIL " + err);
					collectErrors.push(err);
					ei = ei + 1;
				}
			}
			i = i + 1;
		}
		if (args.length == 0) {
			Console.log("Usage: beep [--parse-only] <file-or-dir> [...]");
			Process.exit(2);
			return;
		}
		sortStrings(files);

		if (files.length == 0) {
			if (collectErrors.length > 0) {
				var failedCount = collectErrors.length;
				Console.log("SUMMARY: 0 passed, " + failedCount + " failed, " + failedCount + " total");
			} else {
				Console.log("FAIL: no .beep files found");
			}
			Process.exit(1);
			return;
		}

		var passed = 0;
		var failed = collectErrors.length;
		i = 0;
		while (i < files.length) {
			var path = files[i];
			if (processFile(path, parseOnly)) {
				passed = passed + 1;
			} else {
				failed = failed + 1;
			}
			i = i + 1;
		}

		var total = passed + failed;
		Console.log("SUMMARY: " + passed + " passed, " + failed + " failed, " + total + " total");
		if (failed > 0) {
			Process.exit(1);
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
		if (sLen < sufLen) {
			return false;
		}
		return s.substring(sLen - sufLen, sLen) == suffix;
	}

	public static function collectBeepFiles(target:String):CollectResult {
		var result:CollectResult = {files: [], errors: []};
		collectBeepFilesInto(target, result, true);
		return result;
	}

	static function collectBeepFilesInto(target:String, out:CollectResult, isTopLevel:Bool):Void {
		if (!Fs.exists(target)) {
			out.errors.push(target + ": path does not exist");
			return;
		}
		if (Fs.isDirectory(target)) {
			var entries:Array<String> = [];
			switch (Fs.readDir(target)) {
				case Ok(list): entries = list;
				case Err(_):
					out.errors.push(target + ": failed to read directory");
					return;
			}
			var i = 0;
			while (i < entries.length) {
				var sep = endsWith(target, "/") ? "" : "/";
				collectBeepFilesInto(target + sep + entries[i], out, false);
				i = i + 1;
			}
		} else if (endsWith(target, ".beep")) {
			out.files.push(target);
		} else if (isTopLevel) {
			out.errors.push(target + ": not a .beep file");
		}
	}

	static function processFile(path:String, parseOnly:Bool):Bool {
		var src = "";
		switch (Fs.readText(path)) {
			case Ok(text): src = text;
			case Err(_):
				Console.log("FAIL " + path + ": failed to read file");
				return false;
		}
		var lexRes = Lexer.tokenize(path, src);
		var tokens:Null<Array<beep.Lexer.Token>> = null;
		var lexErr:Null<beep.Ast.LexError> = null;
		switch (lexRes) {
			case Ok(t): tokens = t;
			case Err(e): lexErr = e;
		}
		if (lexErr != null) {
			Console.log("FAIL " + path + ": lex error at " + lexErr.span.line + ":" + lexErr.span.col + ": " + lexErr.message);
			return false;
		}
		if (tokens == null) return false;

		var parseRes = Parser.parse(tokens, path);
		var mod:Null<ModuleDecl> = null;
		var parseErr:Null<beep.Ast.ParseError> = null;
		switch (parseRes) {
			case Ok(m): mod = m;
			case Err(e): parseErr = e;
		}
		if (parseErr != null) {
			Console.log("FAIL " + path + ": parse error at " + parseErr.span.line + ":" + parseErr.span.col + ": " + parseErr.message);
			return false;
		}
		if (mod == null) return false;

		// Explicit `--parse-only` mode: validate Lexer -> Parser only (no AST -> .bbc bypass).
		// Default mode: strictly require TyperSymbols -> Typer -> TyperLowerSync -> BirToBbc.
		var withSmap:Null<BbcEmitResult> = null;
		var stripped:Null<BbcEmitResult> = null;
		var usedBir = false;
		var birErrMsg:String = "";

		if (parseOnly) {
			Console.log("PASS " + path + " [parse-only]: decls=" + mod.decls.length);
			return true;
		} else if (!hasAsyncDecls(mod) && mod.imports.length == 0) {
			var modName = (mod.name != null && mod.name.length > 0) ? mod.name.join(".") : deriveModuleName(path);
			var inputs:Array<ModuleInput> = [{
				file: path,
				packageName: modName,
				moduleName: modName,
				ast: mod
			}];
			switch (TyperSymbols.build(inputs)) {
				case Ok(syms):
					switch (Typer.typeCheck(syms)) {
						case Ok(typed):
							switch (TyperLowerSync.lowerProgram(syms, typed)) {
								case Ok(birProg):
									var wRes = BirToBbc.emit(birProg, {includeSmap: true});
									var sRes = BirToBbc.emit(birProg, {includeSmap: false});
									switch (wRes) {
										case Ok(wOut):
											switch (sRes) {
												case Ok(sOut):
													withSmap = wOut;
													stripped = sOut;
													usedBir = true;
												case Err(se):
													birErrMsg = "BirToBbc(stripped): " + se.message;
											}
										case Err(we):
											birErrMsg = "BirToBbc(withSmap): " + we.message;
									}
								case Err(le):
									birErrMsg = "TyperLowerSync: " + (le.length > 0 ? le[0].message : "lower error");
							}
						case Err(te):
							birErrMsg = "Typer: " + (te.length > 0 ? te[0].message : "type error");
					}
				case Err(syme):
					birErrMsg = "TyperSymbols: " + (syme.length > 0 ? syme[0].message : "symbol error");
			}
		} else {
			if (hasAsyncDecls(mod)) {
				birErrMsg = "async declarations not supported in sync single-file mode";
			} else if (mod.imports.length > 0) {
				birErrMsg = "external imports not loaded in single-file mode";
			}
		}

		if ((!parseOnly && !usedBir) || withSmap == null || stripped == null) {
			Console.log("FAIL " + path + " [parse-only]: " + (birErrMsg.length > 0 ? birErrMsg : "did not lower to BIR"));
			return false;
		}
		var withSmapNN:BbcEmitResult = withSmap;
		var strippedNN:BbcEmitResult = stripped;

		// Verify SMAP stripping invariant
		if (withSmapNN.signatureHash != strippedNN.signatureHash) {
			Console.log("FAIL " + path + ": signatureHash changed when SMAP stripped");
			return false;
		}
		if (withSmapNN.bodyHash != strippedNN.bodyHash) {
			Console.log("FAIL " + path + ": bodyHash changed when SMAP stripped");
			return false;
		}

		// Round-trip validation with BbcReader
		var readWithRes = BbcReader.read(withSmapNN.bytes);
		var modWith:Null<beep.BbcReader.BbcModule> = null;
		var readWithErr:Null<beep.BbcReader.BbcError> = null;
		switch (readWithRes) {
			case Ok(m): modWith = m;
			case Err(e): readWithErr = e;
		}
		if (readWithErr != null) {
			Console.log("FAIL " + path + ": BbcReader(withSmap) error [" + readWithErr.code + "] at " + readWithErr.offset + ": " + readWithErr.message);
			return false;
		}
		if (modWith == null) return false;

		var readStrippedRes = BbcReader.read(strippedNN.bytes);
		var modStripped:Null<beep.BbcReader.BbcModule> = null;
		var readStrippedErr:Null<beep.BbcReader.BbcError> = null;
		switch (readStrippedRes) {
			case Ok(m): modStripped = m;
			case Err(e): readStrippedErr = e;
		}
		if (readStrippedErr != null) {
			Console.log("FAIL " + path + ": BbcReader(stripped) error [" + readStrippedErr.code + "] at " + readStrippedErr.offset + ": " + readStrippedErr.message);
			return false;
		}
		if (modStripped == null) return false;

		if (modWith.signatureHash != modStripped.signatureHash || modWith.bodyHash != modStripped.bodyHash) {
			Console.log("FAIL " + path + ": round-trip hash mismatch between SMAP and stripped");
			return false;
		}

		var sig8 = modWith.signatureHash.substr(0, 8);
		var body8 = modWith.bodyHash.substr(0, 8);
		var route = parseOnly ? "parse-only" : "bir";
		Console.log("PASS " + path + " [" + route + "]: decls=" + modWith.decls.length + " fns=" + modWith.functions.length + " bytes=" + withSmapNN.bytes.length + " sig=" + sig8 + " body=" + body8);
		return true;
	}

	static function hasTypeLevelCalls(mod:Ast.ModuleDecl):Bool {
		var i = 0;
		while (i < mod.decls.length) {
			switch (mod.decls[i]) {
				case DTypeAlias(ta):
					if (typeExprHasCall(ta.target)) return true;
				case _:
			}
			i = i + 1;
		}
		return false;
	}

	static function typeExprHasCall(te:Ast.TypeExpr):Bool {
		return switch (te) {
			case TyCall(_, _, _): true;
			case TyNamed(_, args, _):
				var i = 0;
				while (i < args.length) {
					if (typeExprHasCall(args[i])) return true;
					i = i + 1;
				}
				false;
			case TyFn(params, ret, _, _):
				var i = 0;
				while (i < params.length) {
					if (typeExprHasCall(params[i])) return true;
					i = i + 1;
				}
				typeExprHasCall(ret);
			case TyTuple(items, _) | TyArrayLit(items, _):
				var i = 0;
				while (i < items.length) {
					if (typeExprHasCall(items[i])) return true;
					i = i + 1;
				}
				false;
			case TyUnion(l, r, _) | TyPlus(l, r, _):
				typeExprHasCall(l) || typeExprHasCall(r);
			case TyMinus(l, _, _) | TyInout(l, _) | TyDyn(l, _):
				typeExprHasCall(l);
			case TyIf(_, thenTy, elseTy, _):
				typeExprHasCall(thenTy) || (elseTy != null && typeExprHasCall(elseTy));
			case TyMatch(s, arms, _):
				if (typeExprHasCall(s)) return true;
				var i = 0;
				while (i < arms.length) {
					if (typeExprHasCall(arms[i].pattern) || typeExprHasCall(arms[i].body)) return true;
					i = i + 1;
				}
				false;
			case TyRecord(_) | TyLiteral(_, _) | TySelf(_) | TyUnit(_):
				false;
		};
	}

	static function hasAsyncDecls(mod:Ast.ModuleDecl):Bool {
		var i = 0;
		while (i < mod.decls.length) {
			if (topDeclHasAsync(mod.decls[i])) return true;
			i = i + 1;
		}
		return false;
	}

	static function topDeclHasAsync(d:Ast.TopDecl):Bool {
		return switch (d) {
			case DIsland(_) | DGraph(_): true;
			case DFn(fn): fnDeclHasAsync(fn);
			case DRecord(r): fnListHasAsync(r.methods);
			case DEnum(e): fnListHasAsync(e.methods);
			case DInterface(iface): fnListHasAsync(iface.methods);
			case DImpl(imp): fnListHasAsync(imp.methods);
			case DExtern(ex): topDeclHasAsync(ex.inner);
			case DConst(c): exprHasAsync(c.value);
			case DLet(l): exprHasAsync(l.value);
			case DHost(h): stmtListHasAsync(h.body);
			case DHostClass(hc): fnListHasAsync(hc.methods);
			case DTypeAlias(_) | DFrom(_) | DBudget(_) | DDomain(_) | DSlot(_) | DAdapter(_) | DPlugin(_) | DLoad(_) | DProject(_): false;
		};
	}

	static function fnListHasAsync(fns:Array<Ast.FnDecl>):Bool {
		var i = 0;
		while (i < fns.length) {
			if (fnDeclHasAsync(fns[i])) return true;
			i = i + 1;
		}
		return false;
	}

	static function fnDeclHasAsync(fn:Ast.FnDecl):Bool {
		if (fn.isFlow) return true;
		var body = fn.body;
		if (body == null) return false;
		return fnBodyHasAsync(body);
	}

	static function fnBodyHasAsync(body:Ast.FnBody):Bool {
		return switch (body) {
			case FBlock(stmts): stmtListHasAsync(stmts);
			case FExpr(expr): exprHasAsync(expr);
		};
	}

	static function stmtListHasAsync(stmts:Array<Ast.Stmt>):Bool {
		var i = 0;
		while (i < stmts.length) {
			if (stmtHasAsync(stmts[i])) return true;
			i = i + 1;
		}
		return false;
	}

	static function stmtHasAsync(s:Ast.Stmt):Bool {
		return switch (s) {
			case SEmit(_, _): true;
			case SLet(_, _, init, elseBlock, _):
				exprHasAsync(init) || (elseBlock != null && stmtListHasAsync(elseBlock));
			case SVar(_, _, init, _): exprHasAsync(init);
			case SAssign(target, _, value, _): exprHasAsync(target) || exprHasAsync(value);
			case SExpr(expr, _): exprHasAsync(expr);
			case SReturn(value, _): value != null && exprHasAsync(value);
			case SBreak(value, _): value != null && exprHasAsync(value);
			case SContinue(_): false;
			case SDefer(inner, _): stmtHasAsync(inner);
			case SFor(_, iter, body, _): exprHasAsync(iter) || stmtListHasAsync(body);
			case SWhile(cond, body, _): exprHasAsync(cond) || stmtListHasAsync(body);
			case SLoop(body, _): stmtListHasAsync(body);
			case SCheckpoint(label, _): exprHasAsync(label);
		};
	}

	static function exprHasAsync(e:Ast.Expr):Bool {
		return switch (e) {
			case EFlowBlock(_, _, _, _) | ESpawn(_, _) | EJoin(_, _) | ECancelFlow(_, _) | EAwait(_, _) | ERace(_, _): true;
			case EClosure(_, _, isFlow, body, _): isFlow || fnBodyHasAsync(body);
			case EBlock(stmts, tail, _):
				stmtListHasAsync(stmts) || (tail != null && exprHasAsync(tail));
			case EIf(cond, thenB, elseB, _):
				exprHasAsync(cond) || stmtListHasAsync(thenB) || (elseB != null && exprHasAsync(elseB));
			case EMatch(scrut, arms, _):
				if (exprHasAsync(scrut)) return true;
				var i = 0;
				while (i < arms.length) {
					var g = arms[i].guard;
					if (g != null && exprHasAsync(g)) return true;
					if (exprHasAsync(arms[i].body)) return true;
					i = i + 1;
				}
				false;
			case ECall(callee, _, args, _):
				if (exprHasAsync(callee)) return true;
				var i = 0;
				while (i < args.length) {
					if (exprHasAsync(args[i].value)) return true;
					i = i + 1;
				}
				false;
			case EField(obj, _, _): exprHasAsync(obj);
			case EIndex(obj, idx, _): exprHasAsync(obj) || exprHasAsync(idx);
			case EUnary(_, operand, _): exprHasAsync(operand);
			case EBinary(_, left, right, _): exprHasAsync(left) || exprHasAsync(right);
			case ETry(operand, _): exprHasAsync(operand);
			case EAs(inner, _, _): exprHasAsync(inner);
			case EReturn(value, _): value != null && exprHasAsync(value);
			case EBreak(value, _): value != null && exprHasAsync(value);
			case ERecordInit(_, fields, _):
				var i = 0;
				while (i < fields.length) {
					if (exprHasAsync(fields[i].value)) return true;
					i = i + 1;
				}
				false;
			case EArray(items, _) | ETuple(items, _):
				var i = 0;
				while (i < items.length) {
					if (exprHasAsync(items[i])) return true;
					i = i + 1;
				}
				false;
			case EMap(entries, _):
				var i = 0;
				while (i < entries.length) {
					if (exprHasAsync(entries[i].key) || exprHasAsync(entries[i].value)) return true;
					i = i + 1;
				}
				false;
			case EInterpString(parts, _):
				var i = 0;
				while (i < parts.length) {
					switch (parts[i]) {
						case SPExpr(sub):
							if (exprHasAsync(sub)) return true;
						case SPLit(_):
					}
					i = i + 1;
				}
				false;
			case EInt(_, _, _) | EFloat(_, _, _) | EBool(_, _) | EString(_, _, _) | EBytes(_, _) | EChar(_, _) | EUnit(_) | EIdent(_, _) | ESpecial(_, _) | EContinue(_):
				false;
		};
	}

	static function deriveModuleName(path:String):String {
		var slash = path.lastIndexOf("/");
		var base = slash >= 0 ? path.substring(slash + 1, path.length) : path;
		if (endsWith(base, ".beep")) {
			base = base.substring(0, base.length - 5);
		}
		if (base.length == 0) return "mod";
		var out = "";
		var i = 0;
		while (i < base.length) {
			var ch = base.charAt(i);
			var c = base.charCodeAt(i);
			var isAlphaNum = (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c == 95;
			out = out + (isAlphaNum ? ch : "_");
			i = i + 1;
		}
		var first = out.charCodeAt(0);
		if (first >= 48 && first <= 57) {
			out = "tw_" + out;
		}
		return out;
	}
}
