package bir.analysis;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrConst;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrSpan;
import bir.IrAst.IrVar;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import bir.IrTypes.UseMode;

/**
 * Self-contained unit tests for `bir.analysis.LivenessMove` covering:
 *  - Branch-local last-use detection (`if` / `switch`)
 *  - Loop-carried variable preservation across iterations
 *  - 500-local performance and correctness regression with `IntMap`
 */
class LivenessMoveTest {
	static var passed:Int = 0;
	static var failed:Int = 0;

	static function assertTrue(cond:Bool, label:String):Void {
		if (cond) {
			passed = passed + 1;
		} else {
			failed = failed + 1;
			Sys.println("FAIL: " + label);
		}
	}

	static function sp():IrSpan {
		return {fileIdx: 0, start: 0, end: 0, line: 1, col: 1};
	}

	static function mkExpr(kind:IrExprKind, ty:IrType):IrExpr {
		return {
			kind: kind,
			ty: ty,
			span: sp(),
			floatRole: FRNone,
			useMode: UMNone
		};
	}

	static function mkVar(id:Int, name:String, ty:IrType):IrVar {
		return {
			id: id,
			name: name,
			ty: ty,
			isMutable: false,
			isInout: false,
			isCaptured: false,
			floatRole: FRNone,
			useMode: UMNone,
			span: sp()
		};
	}

	static function idStrip(e:IrExpr):IrExpr {
		return e;
	}

	static function isCopy(ty:IrType):Bool {
		return switch (ty) {
			case TInt(_) | TFloat(_) | TBool | TVoid: true;
			case _: false;
		};
	}

	static function testBranchLocalLastUse():Void {
		final vCond = mkVar(1, "cond", TBool);
		final vThen = mkVar(2, "thenOwned", TString);
		final vElse = mkVar(3, "elseOwned", TString);
		final vAfter = mkVar(4, "afterOwned", TString);

		final stmts:Array<IrExpr> = [
			mkExpr(EVar(vThen, mkExpr(EConst(ICString("a")), TString)), TVoid),
			mkExpr(EVar(vElse, mkExpr(EConst(ICString("b")), TString)), TVoid),
			mkExpr(EVar(vAfter, mkExpr(EConst(ICString("c")), TString)), TVoid),
			mkExpr(EIf(
				mkExpr(ELocal(vCond), TBool),
				mkExpr(ELocal(vThen), TString),
				mkExpr(ELocal(vElse), TString)
			), TString),
			mkExpr(ELocal(vAfter), TString)
		];

		final lastMap = LivenessMove.computeLastMentionMap(stmts, idStrip);
		final blockSet = new haxe.ds.IntMap<Bool>();
		blockSet.set(vThen.id, true);
		blockSet.set(vElse.id, true);
		blockSet.set(vAfter.id, true);

		final branchLast = LivenessMove.computeBranchLocalLastUseIds(
			stmts[3], 3, lastMap, blockSet, isCopy, idStrip
		);
		assertTrue(branchLast.indexOf(vThen.id) >= 0, "if-branch detects vThen last use");
		assertTrue(branchLast.indexOf(vElse.id) >= 0, "else-branch detects vElse last use");
		assertTrue(branchLast.indexOf(vAfter.id) < 0, "if-branch excludes vAfter used later");

		final switchExpr = mkExpr(ESwitch(
			mkExpr(ELocal(vCond), TBool),
			[{values: [mkExpr(EConst(ICBool(true)), TBool)], body: mkExpr(ELocal(vThen), TString), span: sp()}],
			mkExpr(ELocal(vElse), TString),
			true
		), TString);
		final switchStmts:Array<IrExpr> = [stmts[0], stmts[1], stmts[2], switchExpr, stmts[4]];
		final switchLastMap = LivenessMove.computeLastMentionMap(switchStmts, idStrip);
		final switchBranchLast = LivenessMove.computeBranchLocalLastUseIds(
			switchExpr, 3, switchLastMap, blockSet, isCopy, idStrip
		);
		assertTrue(switchBranchLast.indexOf(vThen.id) >= 0, "match arm detects vThen last use");
		assertTrue(switchBranchLast.indexOf(vElse.id) >= 0, "match default detects vElse last use");
		assertTrue(switchBranchLast.indexOf(vAfter.id) < 0, "match excludes vAfter used later");
	}

	static function testLoopCrossIterationLiveness():Void {
		final vCond = mkVar(10, "cond", TBool);
		final vCarry = mkVar(11, "carry", TString);
		final vReassign = mkVar(12, "acc", TString);
		final vInner = mkVar(13, "tmp", TString);

		final loopBody = mkExpr(EBlock([
			mkExpr(EVar(vInner, mkExpr(ELocal(vCarry), TString)), TVoid),
			mkExpr(EBinOp(BOAssign, mkExpr(ELocal(vReassign), TString), mkExpr(ELocal(vInner), TString)), TString)
		]), TVoid);

		final loopStmt = mkExpr(EWhile(
			mkExpr(ELocal(vCond), TBool),
			loopBody,
			false
		), TVoid);

		final stmts:Array<IrExpr> = [
			mkExpr(EVar(vCarry, mkExpr(EConst(ICString("init")), TString)), TVoid),
			mkExpr(EVar(vReassign, mkExpr(EConst(ICString("acc")), TString)), TVoid),
			loopStmt
		];

		final carried = LivenessMove.collectLoopCarriedIds(stmts, idStrip);
		assertTrue(carried.exists(vCarry.id), "vCarry read inside loop is loop-carried");
		assertTrue(carried.exists(vReassign.id), "vReassign updated inside loop is loop-carried");
		assertTrue(!carried.exists(vInner.id), "vInner declared inside loop is not loop-carried");

		final loopAct = LivenessMove.computeLastUseActions(
			stmts, 2, [vCarry, vReassign], [], [], isCopy, idStrip, null, null, null, true
		);
		assertTrue(loopAct.lastUseMoveIds.indexOf(vCarry.id) < 0, "vCarry is not moved prematurely inside loop");
		assertTrue(loopAct.dropLocalIds.indexOf(vCarry.id) < 0, "vCarry is not dropped prematurely inside loop");
		assertTrue(loopAct.dropLocalIds.indexOf(vReassign.id) < 0, "vReassign is not dropped prematurely inside loop");

		final useAfter = LivenessMove.detectUseAfterMove(
			[
				mkExpr(EVar(vCarry, mkExpr(EConst(ICString("x")), TString)), TVoid),
				mkExpr(EWhile(
					mkExpr(ELocal(vCond), TBool),
					mkExpr(EMeta({name: "move_local", params: []}, mkExpr(ELocal(vCarry), TString)), TString),
					false
				), TVoid)
			],
			[],
			idStrip
		);
		assertTrue(useAfter.indexOf(vCarry.id) >= 0, "cross-iteration move inside loop flagged as use-after-move");
	}

	static function testFiveHundredLocalsRegression():Void {
		final count = 500;
		final locals:Array<IrVar> = [];
		final stmts:Array<IrExpr> = [];
		var i = 0;
		while (i < count) {
			final v = mkVar(1000 + i, "v" + Std.string(i), TString);
			locals.push(v);
			stmts.push(mkExpr(EVar(v, mkExpr(EConst(ICString("s")), TString)), TVoid));
			i = i + 1;
		}
		i = 0;
		while (i < count) {
			stmts.push(mkExpr(ELocal(locals[i]), TString));
			i = i + 1;
		}

		final startMs = haxe.Timer.stamp() * 1000.0;
		final lastMap = LivenessMove.computeLastMentionMap(stmts, idStrip);
		var movedCount = 0;
		i = 0;
		while (i < count) {
			final act = LivenessMove.computeLastUseActions(
				stmts, count + i, locals, [], [], isCopy, idStrip, null, null, lastMap, false
			);
			if (act.lastUseMoveIds.indexOf(locals[i].id) >= 0) {
				movedCount = movedCount + 1;
			}
			i = i + 1;
		}
		final elapsedMs = haxe.Timer.stamp() * 1000.0 - startMs;

		assertTrue(movedCount == count, "all 500 locals identified as last-use move (got " + Std.string(movedCount) + ")");
		assertTrue(elapsedMs < 5000.0, "500-local IntMap liveness stays fast (" + Std.string(Math.round(elapsedMs)) + "ms)");
	}

	public static function main():Void {
		passed = 0;
		failed = 0;
		testBranchLocalLastUse();
		testLoopCrossIterationLiveness();
		testFiveHundredLocalsRegression();
		Sys.println("LivenessMoveTest: " + Std.string(passed) + " passed, " + Std.string(failed) + " failed");
		if (failed > 0) {
			Sys.exit(1);
		}
	}
}
