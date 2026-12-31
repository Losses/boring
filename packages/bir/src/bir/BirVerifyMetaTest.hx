package bir;

import bir.BirMeta;
import bir.BirVerify;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrFlowFrameDesc;
import bir.IrAst.IrFunc;
import bir.IrAst.IrSpan;
import bir.IrAst.IrVar;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import bir.IrTypes.ReprRole;
import bir.IrTypes.UseMode;

/**
 * Targeted verification tests for `BirMeta`, `match_variant` /
 * `match_variant_param` schemas, `panic_arith`, `move_local` flow-frame
 * protection, and `if/else` branch-cloned `drop_local`.
 */
class BirVerifyMetaTest {
	static var passed:Int = 0;
	static var failed:Int = 0;

	static function mkSpan(line:Int = 1):IrSpan {
		return { fileIdx: 0, start: line, end: line + 1, line: line, col: 1 };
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
			span: mkSpan(id + 1)
		};
	}

	static function mkExpr(kind:bir.IrAst.IrExprKind, ty:IrType, line:Int = 1):IrExpr {
		return {
			kind: kind,
			ty: ty,
			span: mkSpan(line),
			floatRole: FRNone,
			useMode: UMNone
		};
	}

	static function mkProgramWithFn(fnName:String, fn:IrFunc, ?extraEnum:IrEnumDecl):IrProgram {
		var methodField:IrField = {
			name: fnName,
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([for (a in fn.args) { name: a.name, ty: a.ty, isOptional: false, isInout: a.isInout }], fn.retTy),
			kind: IFKMethod(fn),
			init: null,
			declOrder: 0,
			span: mkSpan(1)
		};
		var cls:IrClassDecl = {
			typeId: 1,
			fullName: "Test",
			pack: [],
			name: "Test",
			meta: [],
			metaFlags: 0,
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [methodField],
			declOrder: 0,
			span: mkSpan(1)
		};
		var decls:Array<bir.IrAst.IrTypeDecl> = [IDClass(cls)];
		if (extraEnum != null) {
			decls.push(IDEnum(extraEnum));
		}
		var mod:IrModule = {
			name: "Test",
			fileIdx: 0,
			filePath: "Test.beep",
			imports: [],
			decls: decls,
			dataTables: [],
			span: mkSpan(1)
		};
		return {
			formatVersion: 1,
			modules: [mod],
			mainModule: "Test",
			mainType: "Test"
		};
	}

	static function check(label:String, ok:Bool, detail:String):Void {
		if (ok) {
			passed = passed + 1;
		} else {
			failed = failed + 1;
			std.Console.log("FAIL " + label + ": " + detail);
		}
	}

	public static function main():Void {
		var i32 = TInt(32);

		// 1. move_local violating flowFrameLiveVarIds must be rejected.
		var v1 = mkVar(1, "x", i32);
		var ff:IrFlowFrameDesc = {
			stateCount: 1,
			liveVarIdsByState: [[1]],
			suspendSpanLines: [2]
		};
		var bodyMoveLive = mkExpr(EBlock([
			mkExpr(EVar(v1, mkExpr(EConst(ICInt(1)), i32)), TVoid),
			mkExpr(EMeta({ name: "suspend", params: ["0"] }, mkExpr(EConst(ICNull), TVoid)), TVoid),
			mkExpr(EMeta({ name: BirMeta.MOVE_LOCAL, params: [] }, mkExpr(ELocal(v1), i32)), TVoid)
		]), TVoid);
		var fnMoveLive:IrFunc = {
			args: [],
			retTy: TVoid,
			body: bodyMoveLive,
			span: mkSpan(1),
			flowFrame: ff
		};
		switch (BirVerify.verifyProgram(mkProgramWithFn("moveLive", fnMoveLive))) {
			case Ok(_): check("move_local_flow_frame_live", false, "expected error");
			case Err(msg): check("move_local_flow_frame_live", msg.indexOf("LIFECYCLE_MOVE_FLOW_FRAME_LIVE") >= 0, msg);
		}

		// 2. panic_arith metadata is accepted and preserved.
		var bodyPanicArith = mkExpr(EMeta({ name: BirMeta.PANIC_ARITH, params: [] }, mkExpr(EBinOp(BODiv, mkExpr(EConst(ICInt(10)), i32), mkExpr(EConst(ICInt(2)), i32)), i32)), i32);
		var fnPanicArith:IrFunc = {
			args: [],
			retTy: i32,
			body: bodyPanicArith,
			span: mkSpan(1)
		};
		switch (BirVerify.verifyProgram(mkProgramWithFn("panicArith", fnPanicArith))) {
			case Ok(_): check("panic_arith_preserved", true, "");
			case Err(msg): check("panic_arith_preserved", false, msg);
		}

		// 3. if/else dual branches each dropping the same var must NOT trigger LIFECYCLE_DOUBLE_DROP.
		var v2 = mkVar(2, "buf", i32);
		var condVar = mkVar(3, "cond", TBool);
		var bodyIfDrop = mkExpr(EBlock([
			mkExpr(EVar(v2, mkExpr(EConst(ICInt(42)), i32)), TVoid),
			mkExpr(EIf(
				mkExpr(ELocal(condVar), TBool),
				mkExpr(EMeta({ name: BirMeta.DROP_LOCAL, params: [] }, mkExpr(ELocal(v2), i32)), TVoid),
				mkExpr(EMeta({ name: BirMeta.DROP_LOCAL, params: [] }, mkExpr(ELocal(v2), i32)), TVoid)
			), TVoid)
		]), TVoid);
		var fnIfDrop:IrFunc = {
			args: [condVar],
			retTy: TVoid,
			body: bodyIfDrop,
			span: mkSpan(1)
		};
		switch (BirVerify.verifyProgram(mkProgramWithFn("ifDrop", fnIfDrop))) {
			case Ok(_): check("if_else_dual_drop", true, "");
			case Err(msg): check("if_else_dual_drop", false, msg);
		}

		// 4. match_variant & match_variant_param schema checks.
		var en:IrEnumDecl = {
			typeId: 2,
			fullName: "Msg",
			pack: [],
			name: "Msg",
			meta: [],
			metaFlags: 0,
			reprRole: RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{ name: "Ping", index: 0, args: [], ty: TEnum("Msg", []), declOrder: 0, span: mkSpan(1) },
				{ name: "Data", index: 1, args: [mkVar(10, "v", i32)], ty: TEnum("Msg", []), declOrder: 1, span: mkSpan(2) }
			],
			declOrder: 1,
			span: mkSpan(1)
		};
		var mVar = mkVar(4, "m", TEnum("Msg", []));
		var bodyMatchOk = mkExpr(EBlock([
			mkExpr(EMeta({ name: BirMeta.MATCH_VARIANT, params: ["Msg", "Data", "1"] }, mkExpr(EEnumIndex(mkExpr(ELocal(mVar), TEnum("Msg", []))), i32)), i32),
			mkExpr(EMeta({ name: BirMeta.MATCH_VARIANT_PARAM, params: ["Msg", "Data", "0"] }, mkExpr(EEnumParameter(mkExpr(ELocal(mVar), TEnum("Msg", [])), "Msg", "Data", 0), i32)), i32)
		]), i32);
		var fnMatchOk:IrFunc = {
			args: [mVar],
			retTy: i32,
			body: bodyMatchOk,
			span: mkSpan(1)
		};
		switch (BirVerify.verifyProgram(mkProgramWithFn("matchOk", fnMatchOk, en))) {
			case Ok(_): check("match_variant_schema_ok", true, "");
			case Err(msg): check("match_variant_schema_ok", false, msg);
		}

		var bodyMatchBad = mkExpr(EMeta({ name: BirMeta.MATCH_VARIANT, params: ["Msg", "Data"] }, mkExpr(EEnumIndex(mkExpr(ELocal(mVar), TEnum("Msg", []))), i32)), i32);
		var fnMatchBad:IrFunc = {
			args: [mVar],
			retTy: i32,
			body: bodyMatchBad,
			span: mkSpan(1)
		};
		switch (BirVerify.verifyProgram(mkProgramWithFn("matchBad", fnMatchBad, en))) {
			case Ok(_): check("match_variant_schema_rejects_short_params", false, "expected error");
			case Err(msg): check("match_variant_schema_rejects_short_params", msg.indexOf("RB02") >= 0, msg);
		}

		// 5. Cross-loop iteration UAM: moving outer local in EWhile body must fail on pass 2.
		var loopVar = mkVar(20, "item", i32);
		var loopCond = mkVar(21, "keep", TBool);
		var bodyWhileUam = mkExpr(EBlock([
			mkExpr(EVar(loopVar, mkExpr(EConst(ICInt(1)), i32)), TVoid),
			mkExpr(EWhile(
				mkExpr(ELocal(loopCond), TBool),
				mkExpr(EMeta({ name: BirMeta.MOVE_LOCAL, params: [] }, mkExpr(ELocal(loopVar), i32)), TVoid),
				false
			), TVoid)
		]), TVoid);
		var fnWhileUam:IrFunc = {
			args: [loopCond],
			retTy: TVoid,
			body: bodyWhileUam,
			span: mkSpan(1)
		};
		switch (BirVerify.verifyProgram(mkProgramWithFn("whileUam", fnWhileUam))) {
			case Ok(_): check("loop_cross_iter_uam_while", false, "expected error");
			case Err(msg): check("loop_cross_iter_uam_while", msg.indexOf("LIFECYCLE_USE_AFTER_MOVE") >= 0, msg);
		}

		// 6. Undeclared ELocal ID must be rejected.
		var ghostVar = mkVar(99, "ghost", i32);
		var fnUndeclared:IrFunc = {
			args: [],
			retTy: i32,
			body: mkExpr(ELocal(ghostVar), i32),
			span: mkSpan(1)
		};
		switch (BirVerify.verifyProgram(mkProgramWithFn("undeclaredLocal", fnUndeclared))) {
			case Ok(_): check("undeclared_local_rejected", false, "expected error");
			case Err(msg): check("undeclared_local_rejected", msg.indexOf("undeclared local var") >= 0, msg);
		}

		// 7. Dangling TTypedef must be rejected.
		var danglingTypedef = TTypedef(77, "MissingAlias", [], i32);
		var fnDanglingTd:IrFunc = {
			args: [],
			retTy: danglingTypedef,
			body: mkExpr(EConst(ICInt(0)), i32),
			span: mkSpan(1)
		};
		switch (BirVerify.verifyProgram(mkProgramWithFn("danglingTypedef", fnDanglingTd))) {
			case Ok(_): check("dangling_typedef_rejected", false, "expected error");
			case Err(msg): check("dangling_typedef_rejected", msg.indexOf("unresolved typedef reference") >= 0, msg);
		}

		// 8. DROP_LOCAL / MOVE_LOCAL with invalid inner ELocal must be rejected.
		var badDropVar = mkVar(-5, "badDrop", i32);
		var fnBadDropMeta:IrFunc = {
			args: [],
			retTy: TVoid,
			body: mkExpr(EMeta({ name: BirMeta.DROP_LOCAL, params: [] }, mkExpr(ELocal(badDropVar), i32)), TVoid),
			span: mkSpan(1)
		};
		switch (BirVerify.verifyProgram(mkProgramWithFn("badDropMeta", fnBadDropMeta))) {
			case Ok(_): check("drop_local_invalid_inner_rejected", false, "expected error");
			case Err(msg): check("drop_local_invalid_inner_rejected", msg.indexOf("negative local id") >= 0, msg);
		}

		var badMoveVar = mkVar(30, "badMove", TClass("MissingClass", []));
		var fnBadMoveMeta:IrFunc = {
			args: [],
			retTy: TVoid,
			body: mkExpr(EBlock([
				mkExpr(EVar(badMoveVar, mkExpr(EConst(ICNull), TClass("MissingClass", []))), TVoid),
				mkExpr(EMeta({ name: BirMeta.MOVE_LOCAL, params: [] }, mkExpr(ELocal(badMoveVar), TClass("MissingClass", []))), TVoid)
			]), TVoid),
			span: mkSpan(1)
		};
		switch (BirVerify.verifyProgram(mkProgramWithFn("badMoveMeta", fnBadMoveMeta))) {
			case Ok(_): check("move_local_invalid_inner_rejected", false, "expected error");
			case Err(msg): check("move_local_invalid_inner_rejected", msg.indexOf("unresolved class reference") >= 0, msg);
		}

		// 9. EWhile with isDoWhile=true respects body-before-cond order.
		var dwVar = mkVar(40, "dw", i32);
		var dwCond:IrExpr = {
			kind: ELocal(dwVar),
			ty: i32,
			span: mkSpan(2),
			floatRole: FRNone,
			useMode: UMNone
		};
		var fnDoWhileUam:IrFunc = {
			args: [],
			retTy: TVoid,
			body: mkExpr(EBlock([
				mkExpr(EVar(dwVar, mkExpr(EConst(ICInt(1)), i32)), TVoid),
				mkExpr(EWhile(
					dwCond,
					mkExpr(EMeta({ name: BirMeta.MOVE_LOCAL, params: [] }, mkExpr(ELocal(dwVar), i32)), TVoid),
					true
				), TVoid)
			]), TVoid),
			span: mkSpan(1)
		};
		switch (BirVerify.verifyProgram(mkProgramWithFn("doWhileUam", fnDoWhileUam))) {
			case Ok(_): check("dowhile_body_before_cond_uam", false, "expected error");
			case Err(msg): check("dowhile_body_before_cond_uam", msg.indexOf("LIFECYCLE_USE_AFTER_MOVE") >= 0, msg);
		}

		std.Console.log("BirVerifyMetaTest: passed=" + Std.string(passed) + " failed=" + Std.string(failed));
		if (failed > 0) std.Process.exit(1);
	}
}
