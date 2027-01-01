package brbr.targets.ts;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrMetaEntry;
import bir.IrAst.IrSpan;
import bir.IrAst.IrVar;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.CapFlags;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import bir.IrTypes.ReprRole;
import bir.IrTypes.UseMode;
import brbr.host.HostIo;
import brbr.passes.CommonPasses;
import brbr.pipeline.CompileContext;
import brbr.pipeline.EmitSink;
import brbr.pipeline.Pipeline;

/**
 * Targeted unit tests for `TsCompiler` `package-shell=none` gating and
 * `-D ts-test-output=<dir>` routing.
 */
class TsBackendTests {
	static var passed:Int = 0;
	static var failed:Int = 0;

	public static function main():Void {
		testPackageShellGating();
		testTsTestOutputSiblingDir();
		testTsTestOutputNestedAndUnset();
		testTsTestOutputMethodLevelTestMeta();
		testUninitializedLocalBeforeCoalescingParam();

		HostIo.printLine("TsBackendTests: " + Std.string(passed) + " passed, " + Std.string(failed) + " failed");
		if (failed > 0) {
			#if sys
			Sys.exit(1);
			#else
			throw "TsBackendTests failed: " + Std.string(failed);
			#end
		}
	}

	static function assert(cond:Bool, label:String):Void {
		if (cond) {
			passed = passed + 1;
		} else {
			failed = failed + 1;
			HostIo.printLine("FAIL: " + label);
		}
	}

	static function contains(haystack:String, needle:String):Bool {
		return haystack.indexOf(needle) >= 0;
	}

	static function sp(line:Int = 1):IrSpan {
		return {
			fileIdx: 0,
			start: line * 10,
			end: line * 10 + 5,
			line: line,
			col: 1
		};
	}

	static function mkExpr(kind:IrExprKind, ty:IrType):IrExpr {
		return {
			kind: kind,
			ty: ty,
			span: sp(1),
			floatRole: FRNone,
			useMode: UMRead
		};
	}

	static function mkMeta(name:String):IrMetaEntry {
		return {
			name: name,
			params: []
		};
	}

	static function mkStaticMethod(name:String, retTy:IrType, body:IrExpr, ?meta:Array<IrMetaEntry>):IrField {
		var args:Array<IrVar> = [];
		return {
			name: name,
			meta: meta != null ? meta : [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([], retTy),
			kind: IFKMethod({args: args, retTy: retTy, body: body, span: sp(2)}),
			init: null,
			declOrder: 0,
			span: sp(2)
		};
	}

	static function mkModule(modName:String, cls:IrClassDecl):IrModule {
		return {
			name: modName,
			fileIdx: 0,
			filePath: "src/" + modName.split(".").join("/") + ".hx",
			imports: [],
			decls: [IDClass(cls)],
			dataTables: [],
			span: sp(1)
		};
	}

	static function mkLibAndTestProgram(classLevelTestMeta:Bool):IrProgram {
		var libCls:IrClassDecl = {
			typeId: 100,
			fullName: "sample.Lib",
			pack: ["sample"],
			name: "Lib",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [mkStaticMethod("answer", TInt(32), mkExpr(EReturn(mkExpr(EConst(ICInt(42)), TInt(32))), TVoid))],
			declOrder: 0,
			span: sp(1)
		};

		var callLib = mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("sample.Lib"), TClass("sample.Lib", [])), "answer", false), TFn([], TInt(32))), []), TInt(32));
		var testBody = classLevelTestMeta
			? mkExpr(EReturn(callLib), TVoid)
			: mkExpr(EBlock([callLib]), TVoid);
		var testMethod = mkStaticMethod("checkAnswer", classLevelTestMeta ? TInt(32) : TVoid, testBody, classLevelTestMeta ? [] : [mkMeta(":test")]);

		var testCls:IrClassDecl = {
			typeId: 101,
			fullName: "sample.LibTest",
			pack: ["sample"],
			name: "LibTest",
			meta: classLevelTestMeta ? [mkMeta(":test")] : [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [testMethod],
			declOrder: 1,
			span: sp(1)
		};

		return {
			formatVersion: 1,
			modules: [mkModule("sample.Lib", libCls), mkModule("sample.LibTest", testCls)],
			mainModule: "sample.Lib",
			mainType: null
		};
	}

	static function emit(prog:IrProgram, outDir:String, defines:Array<brbr.pipeline.CompileContext.DefineEntry>):{res:PipelineResult, sink:EmitSink} {
		var ctx = new CompileContext(
			{
				targetName: "ts",
				outDir: outDir,
				sourceRoots: ["src"]
			},
			defines
		);
		var sink = new EmitSink();
		var res = Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), TsCompiler.backend(), sink);
		return {res: res, sink: sink};
	}

	static function testPackageShellGating():Void {
		var prog = mkLibAndTestProgram(true);

		var defaultOut = emit(prog, "out/gen", [
			{key: "runtime-import", value: "./runtime"},
			{key: "runtime-emit", value: "."}
		]);
		assert(defaultOut.res.ok, "default package-shell emits cleanly: " + defaultOut.res.failureReason);
		assert(defaultOut.sink.get("package.json") != null, "unset package-shell emits package.json");

		var emitOut = emit(prog, "out/gen", [
			{key: "runtime-import", value: "./runtime"},
			{key: "runtime-emit", value: "."},
			{key: "package-shell", value: "emit"}
		]);
		assert(emitOut.res.ok, "package-shell=emit succeeds: " + emitOut.res.failureReason);
		assert(emitOut.sink.get("package.json") != null, "package-shell=emit emits package.json");

		var noneOut = emit(prog, "out/gen", [
			{key: "runtime-import", value: "./runtime"},
			{key: "package-shell", value: "none"}
		]);
		assert(noneOut.res.ok, "package-shell=none succeeds: " + noneOut.res.failureReason);
		assert(noneOut.sink.get("package.json") == null, "package-shell=none omits package.json");
		assert(noneOut.sink.get("sample/Lib.ts") != null, "package-shell=none still emits library source");
		assert(noneOut.sink.get("sample/LibTest.ts") != null, "package-shell=none still emits test source");
	}

	static function testTsTestOutputSiblingDir():Void {
		var prog = mkLibAndTestProgram(true);
		var out = emit(prog, "out/gen", [
			{key: "runtime-import", value: "./runtime"},
			{key: "runtime-emit", value: "."},
			{key: "ts-test-output", value: "../gen-tests"}
		]);
		assert(out.res.ok, "sibling ts-test-output succeeds: " + out.res.failureReason);
		assert(out.sink.get("sample/Lib.ts") != null, "library stays in main outDir");
		assert(out.sink.get("sample/LibTest.ts") == null, "test module is not emitted in main outDir");
		var testTs = out.sink.get("../gen-tests/sample/LibTest.ts");
		assert(testTs != null, "test module emitted under ../gen-tests/");
		if (testTs != null) {
			assert(contains(testTs, "../../gen/sample/Lib.ts"), "test module uses valid relative import to main gen/: " + testTs);
		}
		var pkgJson = out.sink.get("package.json");
		assert(pkgJson != null, "package.json still emitted with default package-shell");
		if (pkgJson != null) {
			assert(contains(pkgJson, '"./sample/*": "./sample/*.ts"'), "package.json exports main sample/*");
			assert(!contains(pkgJson, "gen-tests"), "package.json excludes ../gen-tests paths");
		}
	}

	static function testTsTestOutputNestedAndUnset():Void {
		var prog = mkLibAndTestProgram(true);

		var nestedOut = emit(prog, "out/gen", [
			{key: "runtime-import", value: "./runtime"},
			{key: "runtime-emit", value: "."},
			{key: "ts-test-output", value: "gen-tests"}
		]);
		assert(nestedOut.res.ok, "nested ts-test-output succeeds: " + nestedOut.res.failureReason);
		assert(nestedOut.sink.get("sample/Lib.ts") != null, "library stays in main outDir for nested test output");
		var nestedTestTs = nestedOut.sink.get("gen-tests/sample/LibTest.ts");
		assert(nestedTestTs != null, "test module emitted under gen-tests/");
		if (nestedTestTs != null) {
			assert(contains(nestedTestTs, "../../sample/Lib.ts"), "nested test module uses valid relative import: " + nestedTestTs);
		}

		var unsetOut = emit(prog, "out/gen", [
			{key: "runtime-import", value: "./runtime"},
			{key: "runtime-emit", value: "."}
		]);
		assert(unsetOut.res.ok, "unset ts-test-output succeeds: " + unsetOut.res.failureReason);
		assert(unsetOut.sink.get("sample/LibTest.ts") != null, "unset ts-test-output keeps test module in main outDir");
	}

	static function testTsTestOutputMethodLevelTestMeta():Void {
		var prog = mkLibAndTestProgram(false);
		var out = emit(prog, "/tmp/proj/gen", [
			{key: "runtime-import", value: "./runtime"},
			{key: "runtime-emit", value: "."},
			{key: "ts-test-output", value: "/tmp/proj/gen-tests"},
			{key: "package-shell", value: "none"}
		]);
		assert(out.res.ok, "method-level @:test routing succeeds: " + out.res.failureReason);
		assert(out.sink.get("sample/Lib.ts") != null, "library stays in /tmp/proj/gen");
		assert(out.sink.get("sample/LibTest.ts") == null, "method-level test module removed from main outDir");
		var testTs = out.sink.get("../gen-tests/sample/LibTest.ts");
		assert(testTs != null, "method-level test module emitted under ../gen-tests/");
		if (testTs != null) {
			assert(contains(testTs, "../../gen/sample/Lib.ts"), "method-level test module imports ../../gen/sample/Lib.ts: " + testTs);
		}
		assert(out.sink.get("package.json") == null, "package-shell=none omits package.json with ts-test-output");
	}

	static function testUninitializedLocalBeforeCoalescingParam():Void {
		var i32Ty = TInt(32);
		var nullI32Ty = TNull(i32Ty);
		var vA:IrVar = {id: 1, name: "a", ty: nullI32Ty, isMutable: false, isCaptured: false, isInout: false, floatRole: FRNone, useMode: UMRead, span: sp(2)};
		var vX:IrVar = {id: 2, name: "x", ty: i32Ty, isMutable: true, isCaptured: false, isInout: false, floatRole: FRNone, useMode: UMRead, span: sp(2)};
		var nullLit = mkExpr(EConst(ICNull), nullI32Ty);
		var aRef = mkExpr(ELocal(vA), nullI32Ty);
		var xRef = mkExpr(ELocal(vX), i32Ty);
		var cond = mkExpr(EBinOp(BOEq, aRef, nullLit), TBool);
		var initRhs = mkExpr(EIf(cond, mkExpr(EConst(ICInt(1)), i32Ty), mkExpr(ELocal(vA), i32Ty)), i32Ty);
		var body = mkExpr(EBlock([
			mkExpr(EVar(vX, null), TVoid),
			mkExpr(EBinOp(BOAssign, xRef, initRhs), i32Ty),
			mkExpr(EReturn(xRef), i32Ty)
		]), i32Ty);
		var cls:IrClassDecl = {
			typeId: 200,
			fullName: "sample.UninitLocal",
			pack: ["sample"],
			name: "UninitLocal",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [{
				name: "f",
				meta: [],
				isPublic: true,
				isStatic: true,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn([{name: "a", ty: nullI32Ty, isOptional: false}], i32Ty),
				kind: IFKMethod({
					args: [vA],
					retTy: i32Ty,
					body: body,
					span: sp(2)
				}),
				init: null,
				declOrder: 0,
				span: sp(2)
			}],
			declOrder: 0,
			span: sp(1)
		};
		var mod = mkModule("sample.UninitLocal", cls);
		var prog:IrProgram = {
			formatVersion: 1,
			modules: [mod],
			mainModule: "sample.UninitLocal",
			mainType: "sample.UninitLocal"
		};
		var out = emit(prog, "out/gen", [
			{key: "runtime-import", value: "./runtime"},
			{key: "runtime-emit", value: "."},
			{key: "package-shell", value: "none"}
		]);
		assert(out.res.ok, "uninitialized local before coalescing param lowers cleanly: " + out.res.failureReason);
		var ts = out.sink.get("sample/UninitLocal.ts");
		assert(ts != null, "emits sample/UninitLocal.ts");
		if (ts != null) {
			assert(contains(ts, "let x"), "emits uninitialized local x: " + ts);
		}
	}
}
