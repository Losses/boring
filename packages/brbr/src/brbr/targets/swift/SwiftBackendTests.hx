package brbr.targets.swift;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrClassKind;
import bir.IrAst.IrConst;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrFunc;
import bir.IrAst.IrSpan;
import bir.IrAst.IrVar;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrQueries;
import bir.IrTypes.CastKind;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import bir.IrTypes.ReprRole;
import bir.IrTypes.UseMode;
import brbr.host.HostIo;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.pipeline.EmitSink;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.swift.ast.SwiftExt;
import brbr.targets.swift.ast.SwiftPrinterDecl;
import brbr.targets.swift.ast.SwiftPrinterExpr;
import brbr.targets.swift.ast.SwiftPrinterType;
import brbr.targets.swift.lower.SwiftAstPipeline;
import brbr.targets.swift.lower.SwiftLowerExpr;
import brbr.targets.swift.lower.SwiftLowerType;
import brbr.targets.swift.passes.SwiftAstPasses;

/**
 * Unit and end-to-end test suite for the Swift Target AST backend
 * (`SwiftNameEscape`, `SwiftLowerType`, `SwiftPrinterType`, `SwiftArrayBoundary`,
 * `IrQueries` cast classification, `SwiftAstPipeline`, `SwiftAstPasses`, and
 * `SwiftCompiler.backend()`).
 */
class SwiftBackendTests {
	static var passed:Int = 0;
	static var failed:Int = 0;

	public static function main():Void {
		testNameEscape();
		testLowerTypes();
		testIrQueriesCastClassification();
		testArrayBoundary();
		testSwiftCompilerBackendE2E();
		testSwiftAstPipeline();
		testSwiftTastHelpersAndOptimization();
		testMultiModuleTiqianFixes();
		testWaveBSwiftCutoverFixes();
		testSpec28EnumQueries();
		testSortedTableRuntime();
		testNoRedundantForceUnwrap();
		testSilDefiniteInitAndBlockReturn();
		testRuntimeSafetyClusters();
		testClosureCapturedParamNotMarkedInout();
		testCacheLValueAndMixedFloatCoercion();
		testSwiftAstPassesAuditFixes();
		testSwiftNilIdentRangeSwitchTry();
		testSwiftCompositeIdentRangeAndAuditFixes();

		HostIo.printLine("SwiftBackendTests: " + Std.string(passed) + " passed, " + Std.string(failed) + " failed");
		if (failed > 0) {
			#if sys
			Sys.exit(1);
			#else
			throw "SwiftBackendTests failed: " + Std.string(failed);
			#end
		}
	}

	static function assert(cond:Bool, msg:String):Void {
		if (cond) {
			passed = passed + 1;
		} else {
			failed = failed + 1;
			HostIo.printLine("FAIL: " + msg);
		}
	}

	static function contains(haystack:String, needle:String):Bool {
		return haystack.indexOf(needle) >= 0;
	}

	static function sp(line:Int = 1):IrSpan {
		return {fileIdx: 0, start: 0, end: 0, line: line, col: 0};
	}

	static function mkExpr(kind:IrExprKind, ty:IrType, ?role:FloatRole):IrExpr {
		return {
			kind: kind,
			ty: ty,
			span: sp(),
			floatRole: role != null ? role : FloatRole.FRNone,
			useMode: UseMode.UMRead
		};
	}

	static function mkVar(id:Int, name:String, ty:IrType, isMutable:Bool = false, isInout:Bool = false):IrVar {
		return {
			id: id,
			name: name,
			ty: ty,
			isMutable: isMutable,
			isInout: isInout,
			isCaptured: false,
			floatRole: FloatRole.FRNone,
			useMode: UseMode.UMRead,
			span: sp()
		};
	}

	static function mkField(name:String, ty:IrType, kind:IrFieldKind, isStatic:Bool = false, isPublic:Bool = true, ?init:IrExpr):IrField {
		return {
			name: name,
			meta: [],
			isPublic: isPublic,
			isStatic: isStatic,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: ty,
			kind: kind,
			init: init,
			declOrder: 0,
			span: sp()
		};
	}

	static function mkClass(fullName:String, name:String, fields:Array<IrField>, statics:Array<IrField>, ?superClass:IrType):IrClassDecl {
		var dot = fullName.lastIndexOf(".");
		var pack = dot >= 0 ? fullName.substr(0, dot).split(".") : [];
		return {
			typeId: 1,
			fullName: fullName,
			pack: pack,
			name: name,
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RRPlainClass,
			capFlags: 0,
			classKind: IrClassKind.CKNormal,
			typeParams: [],
			superClass: superClass,
			interfaces: [],
			ctor: null,
			fields: fields,
			statics: statics,
			declOrder: 0,
			span: sp()
		};
	}

	static function mkMod(name:String, decls:Array<bir.IrAst.IrTypeDecl>):IrModule {
		return {
			name: name,
			fileIdx: 0,
			filePath: "src/" + name.split(".").join("/") + ".hx",
			imports: [],
			decls: decls,
			dataTables: [],
			span: sp()
		};
	}

	static function mkProgram(modules:Array<IrModule>):IrProgram {
		return {
			formatVersion: 1,
			modules: modules,
			mainModule: modules.length > 0 ? modules[0].name : null,
			mainType: null
		};
	}

	static function mkCtx(?defines:Array<brbr.pipeline.CompileContext.DefineEntry>):CompileContext {
		return new CompileContext(
			{
				targetName: "swift",
				outDir: "out/swift",
				sourceRoots: ["src"]
			},
			defines != null ? defines : []
		);
	}

	static function findFile(files:Array<brbr.pipeline.EmitSink.EmittedFile>, path:String):Null<String> {
		var i = 0;
		while (i < files.length) {
			if (files[i].path == path) {
				return files[i].content;
			}
			i = i + 1;
		}
		return null;
	}

	// ------------------------------------------------------------------
	// 1. SwiftNameEscape
	// ------------------------------------------------------------------
	static function testNameEscape():Void {
		assert(SwiftNameEscape.isKeyword("func"), "func is Swift keyword");
		assert(SwiftNameEscape.isKeyword("let"), "let is Swift keyword");
		assert(SwiftNameEscape.isKeyword("switch"), "switch is Swift keyword");
		assert(!SwiftNameEscape.isKeyword("hello"), "hello is not Swift keyword");
		assert(SwiftNameEscape.escape("func") == "`func`", "escape wraps keyword in backticks");
		assert(SwiftNameEscape.escape("count") == "count", "escape leaves safe identifier unchanged");
	}

	// ------------------------------------------------------------------
	// 2. SwiftLowerType + SwiftPrinterType
	// ------------------------------------------------------------------
	static function testLowerTypes():Void {
		var tl = new SwiftLowerType();
		var p = function(t:IrType):String return SwiftPrinterType.printType(tl.lowerType(t));
		assert(p(TVoid) == "Void", "TVoid -> Void");
		assert(p(TBool) == "Bool", "TBool -> Bool");
		assert(p(TInt(32)) == "Int32", "TInt(32) -> Int32");
		assert(p(TFloat(FRNone)) == "Double", "TFloat(FRNone) -> Double");
		assert(p(TString) == "String", "TString -> String");
		assert(p(TNull(TInt(32))) == "Int32?", "TNull(Int) -> Int32?");
		assert(p(TClass("Array", [TString])) == "[String]", "Array<String> -> [String]");
		assert(p(TClass("haxe.ds.StringMap", [TInt(32)])) == "Dictionary<String, Int32>", "StringMap<Int> -> Dictionary<String, Int32>");
		assert(p(TClass("haxe.ds.IntMap", [TString])) == "Dictionary<Int32, String>", "IntMap<String> -> Dictionary<Int32, String>");
		assert(contains(p(TEnum("std.Result.Result", [TInt(32), TString])), "Result"), "std.Result -> Result");
	}

	// ------------------------------------------------------------------
	// 3. IrQueries cast classification
	// ------------------------------------------------------------------
	static function testIrQueriesCastClassification():Void {
		var baseCls = mkClass("app.Animal", "Animal", [], []);
		var subCls = mkClass("app.Dog", "Dog", [], [], TClass("app.Animal", []));
		var prog = mkProgram([mkMod("app.Animal", [IDClass(baseCls), IDClass(subCls)])]);
		var view = new IrView(prog);
		var sym = view.symtab;

		var kBoundary = IrQueries.classifyCast(TClass("Array", [TInt(32)]), TClass("haxe.ds.ReadOnlyArray", [TInt(32)]), true, sym);
		assert(kBoundary == CKArrayBoundary, "classifyCast detects CKArrayBoundary");

		var kNum = IrQueries.classifyCast(TInt(32), TFloat(FRNone), false, sym);
		assert(kNum == CKNumericConvert, "classifyCast detects CKNumericConvert for Int -> Float");

		var kTrans = IrQueries.classifyCast(TClass("app.Dog", []), TClass("app.Animal", []), false, sym);
		assert(kTrans == CKTransparent, "classifyCast detects CKTransparent for subclass -> superclass");

		var kDown = IrQueries.classifyCast(TClass("app.Animal", []), TClass("app.Dog", []), false, sym);
		assert(kDown == CKDowncast, "classifyCast detects CKDowncast for superclass -> subclass");

		assert(IrQueries.matchesBridgeSource(TNull(TString), TString, sym), "matchesBridgeSource unwraps Null<String>");
		assert(!IrQueries.matchesBridgeSource(TInt(32), TString, sym), "matchesBridgeSource rejects Int for String");

		assert(IrQueries.isTransparentCast(CKTransparent, TClass("app.Dog", []), TClass("app.Animal", []), sym), "isTransparentCast accepts transparent upcast");
		assert(!IrQueries.isTransparentCast(CKDowncast, TClass("app.Animal", []), TClass("app.Dog", []), sym), "isTransparentCast rejects downcast");
		assert(!IrQueries.isTransparentCast(CKNumericConvert, TInt(32), TFloat(FRNone), sym), "isTransparentCast rejects numeric conversion");
	}

	// ------------------------------------------------------------------
	// 4. SwiftArrayBoundary
	// ------------------------------------------------------------------
	static function testArrayBoundary():Void {
		var prog = mkProgram([]);
		var view = new IrView(prog);
		var sym = view.symtab;
		var mutArr = TClass("Array", [TInt(32)]);
		var roArr = TClass("std.ReadOnlyArray", [TInt(32)]);
		assert(SwiftArrayBoundary.isMutableArray(mutArr, sym), "isMutableArray detects Array<Int>");
		assert(SwiftArrayBoundary.isReadOnlyArray(roArr, sym), "isReadOnlyArray detects ReadOnlyArray<Int>");
		assert(SwiftArrayBoundary.isBoundary(mutArr, roArr, sym), "Array -> ReadOnlyArray is a boundary");
	}

	// ------------------------------------------------------------------
	// 5. SwiftCompiler.backend() E2E via SwiftAstPipeline
	// ------------------------------------------------------------------
	static function testSwiftCompilerBackendE2E():Void {
		var mainMethod = mkField("main", TFn([], TVoid), IFKMethod({
			args: [],
			retTy: TVoid,
			body: mkExpr(EBlock([
				mkExpr(EReturn(null), TVoid)
			]), TVoid),
			span: sp()
		}), true);
		var mainCls = mkClass("app.Main", "Main", [], [mainMethod]);
		mainCls.typeId = 101;
		var prog = mkProgram([mkMod("app.Main", [IDClass(mainCls)])]);
		var view = new IrView(prog);
		var ctx = mkCtx([{key: "swift-runtime-dir", value: "out/swift"}]);
		var sink = new EmitSink();

		SwiftCompiler.backend().emit(view, ctx, sink);

		var mainMod = findFile(sink.files, "app/Main.swift");
		assert(mainMod != null && contains(mainMod, "public final class Main"), "emitProgram emits app/Main.swift as final class via TAST");
		var helpers = findFile(sink.files, "TastHelpers.swift");
		assert(helpers != null && contains(helpers, "boringIndexOf"), "emitProgram emits TastHelpers.swift");
		var entry = findFile(sink.files, "main.swift");
		assert(entry != null && contains(entry, "Main.main()"), "emitProgram emits main.swift calling Main.main()");
		var runtime = findFile(sink.files, "Runtime.swift");
		assert(runtime != null && runtime.length > 100, "emitProgram emits Runtime.swift");
	}

	// ------------------------------------------------------------------
	// 6. SwiftAstPipeline + SwiftAstPasses + SymbolOwnershipTable
	// ------------------------------------------------------------------
	static function testSwiftAstPipeline():Void {
		var sot = new SymbolOwnershipTable();
		assert(sot.registerExtern("extA.Logger", "Logger", "__extern__", "Logger"), "SOT register extA.Logger");
		assert(sot.registerExtern("extB.Logger", "Logger", "__extern__", "Logger"), "SOT register extB.Logger");
		switch (sot.shouldEmitExtern("extA.Logger", "Logger", TTSwift)) {
			case EEDEmitQualified(qName, _):
				assert(qName == "extA__Logger", "SOT Swift extern-vs-extern qualifies extA.Logger: " + qName);
			case _:
				assert(false, "SOT Swift extern-vs-extern must return EEDEmitQualified for extA.Logger");
		}
		switch (sot.shouldEmitExtern("extB.Logger", "Logger", TTSwift)) {
			case EEDEmitQualified(qName, _):
				assert(qName == "extB__Logger", "SOT Swift extern-vs-extern qualifies extB.Logger: " + qName);
			case _:
				assert(false, "SOT Swift extern-vs-extern must return EEDEmitQualified for extB.Logger");
		}
		switch (sot.shouldEmitExtern("extA.Logger", "Logger", TTRust)) {
			case EEDEmit(sym):
				assert(sym == "Logger", "SOT namespaced Rust ignores extern-vs-extern shortName collision");
			case _:
				assert(false, "SOT namespaced Rust must not qualify extA.Logger");
		}

		var exprTy = TEnum("demo.Expr", []);
		var exprEnum:IrEnumDecl = {
			typeId: 1001,
			fullName: "demo.Expr",
			pack: ["demo"],
			name: "Expr",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "Lit", index: 0, args: [mkVar(799, "v", TInt(32))], ty: exprTy, declOrder: 0, span: sp()},
				{name: "Neg", index: 1, args: [mkVar(800, "inner", exprTy)], ty: exprTy, declOrder: 1, span: sp()}
			],
			declOrder: 0,
			span: sp()
		};

		var xField = mkField("x", TInt(32), IFKVar(true, false), false);
		var yField = mkField("y", TInt(32), IFKVar(true, false), false);
		var pointCls = mkClass("demo.Point", "Point", [xField, yField], []);
		pointCls.typeId = 1002;
		pointCls.metaFlags = DeclMetaFlags.VALUE_TYPE;

		var immutVar = mkVar(801, "fixed", TInt(32), true);
		var mutVar = mkVar(802, "total", TInt(32), true);
		var itemsVar = mkVar(803, "items", TClass("Array", [TInt(32)]), true);
		var argVar = mkVar(804, "v", TInt(32));
		var lamBody = mkExpr(EBinOp(BOAdd, mkExpr(ELocal(argVar), TInt(32)), mkExpr(EConst(ICInt(1)), TInt(32))), TInt(32));
		var lamExpr = mkExpr(EFunction({
			args: [argVar],
			retTy: TInt(32),
			body: lamBody,
			span: sp()
		}), TFn([{name: "v", ty: TInt(32), isOptional: false}], TInt(32)));
		var fnVar = mkVar(805, "inc", TFn([{name: "v", ty: TInt(32), isOptional: false}], TInt(32)), true);

		var computeBody = mkExpr(EBlock([
			mkExpr(EVar(immutVar, mkExpr(EConst(ICInt(10)), TInt(32))), TVoid),
			mkExpr(EVar(mutVar, mkExpr(EConst(ICInt(0)), TInt(32))), TVoid),
			mkExpr(EBinOp(BOAssign, mkExpr(ELocal(mutVar), TInt(32)), mkExpr(EConst(ICInt(5)), TInt(32))), TInt(32)),
			mkExpr(EVar(itemsVar, mkExpr(EArrayDecl([mkExpr(EConst(ICInt(1)), TInt(32))]), TClass("Array", [TInt(32)]))), TVoid),
			mkExpr(ECall(
				mkExpr(EField(mkExpr(ELocal(itemsVar), TClass("Array", [TInt(32)])), "append", false), TFn([{name: "el", ty: TInt(32), isOptional: false}], TVoid)),
				[mkExpr(EConst(ICInt(2)), TInt(32))]
			), TVoid),
			mkExpr(EVar(fnVar, lamExpr), TVoid),
			mkExpr(EReturn(mkExpr(EBinOp(
				BOAdd,
				mkExpr(ELocal(immutVar), TInt(32)),
				mkExpr(ECall(mkExpr(ELocal(fnVar), fnVar.ty), [mkExpr(ELocal(mutVar), TInt(32))]), TInt(32))
			), TInt(32))), TVoid)
		]), TVoid);

		var computeMethod = mkField("compute", TFn([], TInt(32)), IFKMethod({
			args: [],
			retTy: TInt(32),
			body: computeBody,
			span: sp()
		}), true);
		var helperCls = mkClass("demo.Helper", "Helper", [], [computeMethod]);
		helperCls.typeId = 1003;

		var mod = mkMod("demo.PipelineDemo", [IDEnum(exprEnum), IDClass(pointCls), IDClass(helperCls)]);
		var prog = mkProgram([mod]);
		var view = new IrView(prog);

		var emitted = SwiftAstPipeline.emitModule(mod, view);
		assert(contains(emitted, "public indirect enum Expr"), "Pipeline emits indirect enum Expr: " + emitted);
		assert(contains(emitted, "public struct Point"), "Pipeline emits @:valueType struct Point: " + emitted);
		assert(contains(emitted, "public class Helper"), "Pipeline emits class Helper: " + emitted);
		assert(contains(emitted, "let fixed: Int32 = 10"), "Pipeline infers let for immutable local: " + emitted);
		assert(contains(emitted, "var total: Int32 = 0"), "Pipeline preserves var for reassigned local: " + emitted);
		assert(contains(emitted, "var items: [Int32] = [1]"), "Pipeline preserves var for append-mutated local: " + emitted);
		assert(contains(emitted, "{ (v: Int32) -> Int32 in"), "Pipeline parenthesizes typed closure params: " + emitted);

		var viaCompiler = SwiftCompiler.emitModuleViaTast(mod, view);
		assert(viaCompiler == emitted, "SwiftCompiler.emitModuleViaTast matches SwiftAstPipeline.emitModule");
		var progFiles = SwiftCompiler.emitProgramViaTast(prog, view);
		assert(progFiles.length == 1 && progFiles[0].path == "demo/PipelineDemo.swift", "SwiftCompiler.emitProgramViaTast emits expected path");

		var ioVar:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = CoreAst.mkExpr(EIdent("target"), CoreAst.int32Type(), CoreAst.emptySpan());
		var ioStmt:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = SExpr(
			CoreAst.mkExpr(
				ECall(TCTFreeFunc("mutate", null), [CoreAst.mkExpr(EExt(SEInOut(ioVar)), CoreAst.int32Type(), CoreAst.emptySpan())]),
				CoreAst.voidType(),
				CoreAst.emptySpan()
			),
			CoreAst.emptySpan()
		);
		var ioLocal:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = SLocal(
			"target",
			CoreAst.int32Type(),
			TMVar,
			CoreAst.mkExpr(ELit(TLInt("7", 32, true)), CoreAst.int32Type(), CoreAst.emptySpan()),
			CoreAst.emptySpan()
		);
		var optIdent:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = CoreAst.mkExpr(EIdent("maybe"), CoreAst.nullableType(CoreAst.int32Type()), CoreAst.emptySpan());
		var doubleUnwrap = CoreAst.mkExpr(
			EExt(SEForceUnwrap(CoreAst.mkExpr(EExt(SEForceUnwrap(optIdent)), CoreAst.int32Type(), CoreAst.emptySpan()))),
			CoreAst.int32Type(),
			CoreAst.emptySpan()
		);
		var passFile:TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
			moduleName: "demo.PassCheck",
			outputPath: "demo/PassCheck.swift",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [
				DFunc({
					name: "check",
					visibility: TVPublic,
					typeParams: [],
					params: [{name: "maybe", label: null, ty: CoreAst.nullableType(CoreAst.int32Type()), isMutable: false, isOptional: false, isInout: false, span: CoreAst.emptySpan()}],
					retType: CoreAst.int32Type(),
					body: [ioLocal, ioStmt, SReturn(doubleUnwrap, CoreAst.emptySpan())],
					isStatic: false,
					isAsync: false,
					isOverride: false,
					span: CoreAst.emptySpan()
				})
			]
		};
		var passOut = SwiftPrinterDecl.printFile(SwiftAstPasses.runFile(passFile));
		assert(contains(passOut, "var target: Int32 = 7"), "SwiftAstPasses preserves var for SEInOut: " + passOut);
		assert(contains(passOut, "return maybe!") && !contains(passOut, "maybe!!"), "SwiftAstPasses collapses double SEForceUnwrap: " + passOut);
	}

	// ------------------------------------------------------------------
	// 7. TastHelpers typed enum param accessors & Int32 wrapping
	// ------------------------------------------------------------------
	static function testSwiftTastHelpersAndOptimization():Void {
		var nodeTy = TEnum("demo.Node", []);
		var nodeEnum:IrEnumDecl = {
			typeId: 2001,
			fullName: "demo.Node",
			pack: ["demo"],
			name: "Node",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "Leaf", index: 0, args: [mkVar(901, "v", TInt(32))], ty: nodeTy, declOrder: 0, span: sp()},
				{name: "Pair", index: 1, args: [mkVar(902, "a", nodeTy), mkVar(903, "b", TInt(32))], ty: nodeTy, declOrder: 1, span: sp()}
			],
			declOrder: 0,
			span: sp()
		};
		var prog = mkProgram([mkMod("demo.Node", [IDEnum(nodeEnum)])]);
		var helpers = SwiftAstPipeline.emitTastHelpers(prog);
		assert(contains(helpers, "public func boringEnumIndex(_ v: Node) -> Int32"), "emits boringEnumIndex for Node");
		assert(contains(helpers, "public func boringEnumParam_Node_Leaf_0(_ v: Node) -> Int32"), "emits concrete typed Leaf_0 accessor");
		assert(contains(helpers, "public func boringEnumParam_Node_Pair_0(_ v: Node) -> Node"), "emits concrete typed Pair_0 accessor");
		assert(contains(helpers, "public func boringEnumParam_Node_Pair_1(_ v: Node) -> Int32"), "emits concrete typed Pair_1 accessor");
		assert(!contains(helpers, "as! __R"), "no dynamic as! __R cast in enum param accessors");
		assert(contains(helpers, "s.range(of: sub)"), "boringIndexOf uses zero-alloc fast path for startIndex <= 0");
	}

	// ------------------------------------------------------------------
	// 8. Multi-module tiqian audit fixes (__extern__ skip & ASCII escaping)
	// ------------------------------------------------------------------
	static function testMultiModuleTiqianFixes():Void {
		// 1. __extern__ module is skipped so it cannot collide with Runtime.swift
		var extEnum:IrEnumDecl = {
			typeId: 3001,
			fullName: "UStringFault",
			pack: [],
			name: "UStringFault",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [],
			declOrder: 0,
			span: sp()
		};
		var appCls = mkClass("demo.App", "App", [], []);
		appCls.typeId = 3002;
		var appMod = mkMod("demo.App", [IDClass(appCls)]);
		var extMod = mkMod("__extern__", [IDEnum(extEnum)]);
		var prog = mkProgram([extMod, appMod]);
		var view = new IrView(prog);
		var ctx = mkCtx([{key: "swift-runtime-dir", value: "out/swift"}]);
		var sink = new EmitSink();
		SwiftCompiler.backend().emit(view, ctx, sink);
		assert(findFile(sink.files, "__extern__.swift") == null, "Swift skips __extern__.swift emission");
		assert(findFile(sink.files, "demo/App.swift") != null, "Swift still emits demo/App.swift after skipping __extern__");

		// 2. Control and unprintable ASCII characters escaped as \u{XX}
		var escaped = SwiftPrinterExpr.escapeString(String.fromCharCode(1) + String.fromCharCode(30) + String.fromCharCode(31) + String.fromCharCode(127));
		assert(escaped == "\\u{01}\\u{1e}\\u{1f}\\u{7f}", "Swift escapes control/DEL ASCII as \\u{XX}, got: " + escaped);
	}

	// ------------------------------------------------------------------
	// 9. Wave B Swift cutover fixes (access levels, Result helpers,
	//    Error conformance, optional = nil, keyword escaping)
	// ------------------------------------------------------------------
	static function testWaveBSwiftCutoverFixes():Void {
		var privEnumTy = TEnum("demo.PrivKind", []);
		var errEnumTy = TEnum("demo.AppError", []);
		var privEnum:IrEnumDecl = {
			typeId: 4001,
			fullName: "demo.PrivKind",
			pack: ["demo"],
			name: "PrivKind",
			meta: [],
			metaFlags: DeclMetaFlags.PRIVATE,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "Alpha", index: 0, args: [], ty: privEnumTy, declOrder: 0, span: sp()},
				{name: "Beta", index: 1, args: [mkVar(4101, "n", TInt(32))], ty: privEnumTy, declOrder: 1, span: sp()}
			],
			declOrder: 0,
			span: sp()
		};
		var errEnum:IrEnumDecl = {
			typeId: 4002,
			fullName: "demo.AppError",
			pack: ["demo"],
			name: "AppError",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [{name: "Bad", index: 0, args: [mkVar(4102, "msg", TString)], ty: errEnumTy, declOrder: 0, span: sp()}],
			declOrder: 1,
			span: sp()
		};
		var resultTy = TEnum("Result", [TInt(32), errEnumTy]);
		var optInitCls = mkClass("demo.Policy", "Policy", [], []);
		optInitCls.typeId = 4003;
		var ctorFn:IrFunc = {
			args: [mkVar(4103, "init", TNull(TInt(32)))],
			retTy: TVoid,
			body: {kind: EBlock([]), ty: TVoid, span: sp(), floatRole: FloatRole.FRNone, useMode: UseMode.UMRead},
			span: sp()
		};
		optInitCls.ctor = mkField("new", TFn([{name: "x", ty: TNull(TInt(32)), isOptional: true}], TClass("demo.Policy", [])), IFKMethod(ctorFn), false, true, {
			kind: EFunction(ctorFn),
			ty: TFn([{name: "init", ty: TNull(TInt(32)), isOptional: true}], TVoid),
			span: sp(),
			floatRole: FloatRole.FRNone,
			useMode: UseMode.UMRead
		});
		var computeFn:IrFunc = {
			args: [],
			retTy: resultTy,
			body: {kind: EBlock([]), ty: TVoid, span: sp(), floatRole: FloatRole.FRNone, useMode: UseMode.UMRead},
			span: sp()
		};
		optInitCls.statics.push(mkField("compute", TFn([], resultTy), IFKMethod(computeFn), true, true, {
			kind: EFunction(computeFn),
			ty: TFn([], resultTy),
			span: sp(),
			floatRole: FloatRole.FRNone,
			useMode: UseMode.UMRead
		}));
		var prog = mkProgram([mkMod("demo.Policy", [IDEnum(privEnum), IDEnum(errEnum), IDClass(optInitCls)])]);
		var helpers = SwiftAstPipeline.emitTastHelpers(prog);
		assert(contains(helpers, "internal func boringEnumIndex(_ v: PrivKind) -> Int32"), "private enum gets internal boringEnumIndex");
		assert(contains(helpers, "internal func boringEnumParam_PrivKind_Beta_0(_ v: PrivKind) -> Int32"), "private enum gets internal boringEnumParam");
		assert(!contains(helpers, "public func boringEnumIndex(_ v: PrivKind)"), "private enum does not emit public boringEnumIndex");
		assert(contains(helpers, "public func boringSubstring("), "TastHelpers emits boringSubstring");
		assert(contains(helpers, "public func boringLastIndexOf("), "TastHelpers emits boringLastIndexOf");
		assert(contains(helpers, "public func boringEnumIndex<T, E: Error>(_ v: Result<T, E>) -> Int32"), "TastHelpers emits Result boringEnumIndex");
		assert(contains(helpers, "public func boringEnumParam_Result_Ok_0<T, E: Error>"), "TastHelpers emits Result Ok accessor");
		assert(contains(helpers, "public func boringEnumParam_Result_Err_0<T, E: Error>"), "TastHelpers emits Result Err accessor");
		assert(contains(helpers, "extension AppError: Error {}"), "TastHelpers emits Error conformance for Result error enum");

		var emitted = SwiftAstPipeline.emitProgram(prog);
		var policySwift = findFile(emitted, "demo/Policy.swift");
		assert(policySwift != null, "emits demo/Policy.swift");
		if (policySwift != null) {
			assert(contains(policySwift, "internal enum PrivKind"), "private enum emits as internal enum");
			assert(!contains(policySwift, "private enum PrivKind"), "private enum does not emit as private enum");
			assert(contains(policySwift, "public init(_ `init`: Int32? = nil)"), "init escapes keyword param and adds = nil for optional TNull param");
		}
	}

	static function testSpec28EnumQueries():Void {
		var simpleTy = TEnum("demo.Color", []);
		var simpleArrTy = TClass("Array", [simpleTy]);
		var simpleEnum:IrEnumDecl = {
			typeId: 5001,
			fullName: "demo.Color",
			pack: ["demo"],
			name: "Color",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "Red", index: 0, args: [], ty: simpleTy, declOrder: 0, span: sp()},
				{name: "default", index: 1, args: [], ty: simpleTy, declOrder: 1, span: sp()}
			],
			declOrder: 0,
			span: sp()
		};
		var payloadTy = TEnum("demo.Value", []);
		var payloadEnum:IrEnumDecl = {
			typeId: 5002,
			fullName: "demo.Value",
			pack: ["demo"],
			name: "Value",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "Num", index: 0, args: [mkVar(5101, "n", TInt(32))], ty: payloadTy, declOrder: 0, span: sp()}
			],
			declOrder: 1,
			span: sp()
		};
		var tParamInfo = {name: "T", ownerId: 5003, constraints: []};
		var genericTy = TEnum("demo.Wrap", [TParam(tParamInfo)]);
		var genericEnum:IrEnumDecl = {
			typeId: 5003,
			fullName: "demo.Wrap",
			pack: ["demo"],
			name: "Wrap",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [tParamInfo],
			ctors: [
				{name: "Empty", index: 0, args: [], ty: genericTy, declOrder: 0, span: sp()}
			],
			declOrder: 2,
			span: sp()
		};
		var typeExpr:IrExpr = {kind: ETypeExpr("Type"), ty: TTypeRef(TClass("Type", [])), span: sp(), floatRole: FloatRole.FRNone, useMode: UseMode.UMRead};
		var colorTypeExpr:IrExpr = {kind: ETypeExpr("demo.Color"), ty: TTypeRef(simpleTy), span: sp(), floatRole: FloatRole.FRNone, useMode: UseMode.UMRead};
		var allEnumsCall:IrExpr = {
			kind: ECall(
				{kind: EField(typeExpr, "allEnums", true), ty: TFn([{name: "e", ty: TTypeRef(simpleTy), isOptional: false}], simpleArrTy), span: sp(), floatRole: FloatRole.FRNone, useMode: UseMode.UMRead},
				[colorTypeExpr]
			),
			ty: simpleArrTy,
			span: sp(),
			floatRole: FloatRole.FRNone,
			useMode: UseMode.UMRead
		};
		var createEnumCall:IrExpr = {
			kind: ECall(
				{kind: EField(typeExpr, "createEnum", true), ty: TFn([{name: "e", ty: TTypeRef(simpleTy), isOptional: false}, {name: "constr", ty: TString, isOptional: false}], TNull(simpleTy)), span: sp(), floatRole: FloatRole.FRNone, useMode: UseMode.UMRead},
				[colorTypeExpr, {kind: EConst(ICString("Red")), ty: TString, span: sp(), floatRole: FloatRole.FRNone, useMode: UseMode.UMRead}]
			),
			ty: TNull(simpleTy),
			span: sp(),
			floatRole: FloatRole.FRNone,
			useMode: UseMode.UMRead
		};
		var helperCls = mkClass("demo.ColorUtil", "ColorUtil", [], []);
		helperCls.typeId = 5004;
		var allFn:IrFunc = {
			args: [],
			retTy: simpleArrTy,
			body: {kind: EReturn(allEnumsCall), ty: simpleArrTy, span: sp(), floatRole: FloatRole.FRNone, useMode: UseMode.UMRead},
			span: sp()
		};
		var createFn:IrFunc = {
			args: [],
			retTy: TNull(simpleTy),
			body: {kind: EReturn(createEnumCall), ty: TNull(simpleTy), span: sp(), floatRole: FloatRole.FRNone, useMode: UseMode.UMRead},
			span: sp()
		};
		helperCls.statics.push(mkField("allColors", TFn([], simpleArrTy), IFKMethod(allFn), true, true, {
			kind: EFunction(allFn),
			ty: TFn([], simpleArrTy),
			span: sp(),
			floatRole: FloatRole.FRNone,
			useMode: UseMode.UMRead
		}));
		helperCls.statics.push(mkField("parseColor", TFn([], TNull(simpleTy)), IFKMethod(createFn), true, true, {
			kind: EFunction(createFn),
			ty: TFn([], TNull(simpleTy)),
			span: sp(),
			floatRole: FloatRole.FRNone,
			useMode: UseMode.UMRead
		}));
		var prog = mkProgram([mkMod("demo.Color", [IDEnum(simpleEnum), IDEnum(payloadEnum), IDEnum(genericEnum), IDClass(helperCls)])]);
		var helpers = SwiftAstPipeline.emitTastHelpers(prog);
		assert(contains(helpers, "public static func enumConstructor<T>(_ e: T?) -> String"), "TastHelpers emits Optional overload of Type.enumConstructor");
		assert(contains(helpers, "guard let unwrapped = e else { return \"\" }"), "Optional enumConstructor unwraps before describing");

		var emitted = SwiftAstPipeline.emitProgram(prog);
		var colorSwift = findFile(emitted, "demo/Color.swift");
		assert(colorSwift != null, "emits demo/Color.swift");
		if (colorSwift != null) {
			assert(contains(colorSwift, "public enum Color: String, CaseIterable, BoringSortedComparable, CustomStringConvertible {"), "parameterless enum conforms to String, CaseIterable, BoringSortedComparable, CustomStringConvertible");
			assert(contains(colorSwift, "public func boringCompareTo(_ other: Any) -> Int32"), "parameterless enum emits boringCompareTo");
			assert(contains(colorSwift, "case `default`"), "enum case escapes Swift keyword");
			assert(contains(colorSwift, "public enum Value: Equatable, CustomStringConvertible {"), "equatable payload enum conforms to Equatable, CustomStringConvertible");
			assert(!contains(colorSwift, "public enum Value: String, CaseIterable"), "payload enum does not conform to String, CaseIterable");
			assert(contains(colorSwift, "public enum Wrap<T>: CustomStringConvertible {"), "generic enum does not conform to String, CaseIterable");
			assert(contains(colorSwift, "Color.allCases"), "Type.allEnums lowers to E.allCases");
			assert(contains(colorSwift, "Color(rawValue: \"Red\")"), "Type.createEnum lowers to E(rawValue: name)");
		}
	}

	static function testSortedTableRuntime():Void {
		var rt = SwiftRuntime.arraySource();
		assert(contains(rt, "public enum SortedTable {"), "runtime emits SortedTable enum");
		assert(contains(rt, "public static func compareInts(_ a: Int32, _ b: Int32) -> Int32"), "SortedTable emits compareInts");
		assert(contains(rt, "public static func compareStrings(_ a: String, _ b: String) -> Int32"), "SortedTable emits compareStrings");
		assert(contains(rt, "public static func mapBuilder<K, V>(_ compare: ((K, K) -> Int32)? = nil) -> SortedMapTableBuilder<K, V>"), "SortedTable emits mapBuilder");
		assert(contains(rt, "public static func setBuilder<K>(_ compare: ((K, K) -> Int32)? = nil) -> SortedSetTableBuilder<K>"), "SortedTable emits setBuilder");
		assert(contains(rt, "if let last = keys.last {"), "Swift SortedTable builders fast-path sorted append");
		assert(contains(rt, "@inline(__always)\n    public static func compareInts"), "Swift SortedTable compareInts is @inline(__always)");
	}

	static function testNoRedundantForceUnwrap():Void {
		var i32 = TInt(32);
		var nullInt = TNull(i32);
		var xVar = mkVar(910, "x", nullInt, false);
		var sVar = mkVar(911, "s", TString, false);
		var eX = mkExpr(ELocal(xVar), nullInt);
		var eS = mkExpr(ELocal(sVar), TString);
		var eZero = mkExpr(EConst(ICInt(0)), i32);
		var eNull = mkExpr(EConst(ICNull), nullInt);
		// (a) Genuine Null<Int> -> Int downcast emits `!`
		var fnUnnarrowed:IrFunc = {
			args: [xVar],
			retTy: i32,
			body: mkExpr(EReturn(mkExpr(ECast(eX, i32, CKDowncast), i32)), i32),
			span: sp()
		};
		// (b) Narrowed `if (x != null)` local cast to Int does NOT emit redundant `x!` inside body
		var fnNarrowed:IrFunc = {
			args: [xVar],
			retTy: i32,
			body: mkExpr(EBlock([
				mkExpr(EIf(
					mkExpr(EBinOp(BONotEq, eX, eNull), TBool),
					mkExpr(EReturn(mkExpr(ECast(eX, i32, CKDowncast), i32)), i32),
					null
				), TVoid),
				mkExpr(EReturn(eZero), i32)
			]), i32),
			span: sp()
		};
		// (c) `s.charCodeAt(0)` lowered to non-optional `boringCharCodeAt(s, 0)` does NOT emit `!`
		var charCodeCall = mkExpr(ECall(
			mkExpr(EField(eS, "charCodeAt", null), TFn([{name: "index", ty: i32, isOptional: false}], nullInt)),
			[eZero]
		), nullInt);
		var fnCharCode:IrFunc = {
			args: [sVar],
			retTy: i32,
			body: mkExpr(EReturn(mkExpr(ECast(charCodeCall, i32, CKDowncast), i32)), i32),
			span: sp()
		};
		var cls = mkClass("demo.UnwrapTest", "UnwrapTest", [], [
			mkField("rawUnwrap", TFn([{name: "x", ty: nullInt, isOptional: false}], i32), IFKMethod(fnUnnarrowed), true, true, mkExpr(EFunction(fnUnnarrowed), TFn([{name: "x", ty: nullInt, isOptional: false}], i32))),
			mkField("narrowedUnwrap", TFn([{name: "x", ty: nullInt, isOptional: false}], i32), IFKMethod(fnNarrowed), true, true, mkExpr(EFunction(fnNarrowed), TFn([{name: "x", ty: nullInt, isOptional: false}], i32))),
			mkField("charCodeUnwrap", TFn([{name: "s", ty: TString, isOptional: false}], i32), IFKMethod(fnCharCode), true, true, mkExpr(EFunction(fnCharCode), TFn([{name: "s", ty: TString, isOptional: false}], i32)))
		]);
		var prog = mkProgram([mkMod("demo.UnwrapTest", [IDClass(cls)])]);
		var emitted = SwiftAstPipeline.emitProgram(prog);
		var swift = findFile(emitted, "demo/UnwrapTest.swift");
		assert(swift != null, "emits demo/UnwrapTest.swift");
		if (swift != null) {
			assert(contains(swift, "rawUnwrap(_ x: Int32? = nil) -> Int32 {\n    return x!"), "genuine Null<Int> -> Int downcast preserves !");
			assert(contains(swift, "let x: Int32 = x!\n      return x\n"), "narrowed local drops redundant !");
			assert(contains(swift, "return boringCharCodeAt(s, 0)\n"), "non-optional boringCharCodeAt drops redundant !");
			assert(!contains(swift, "boringCharCodeAt(s, 0)!"), "boringCharCodeAt never emits force unwrap");
		}
	}

	static function testSilDefiniteInitAndBlockReturn():Void {
		var tF64:TType<SwiftTyExt> = TTyFloat(64, FloatRole.FRNone);
		var tI32:TType<SwiftTyExt> = CoreAst.int32Type();
		// Pattern A: value-returning EBlockExpr ending with SExpr(EBlockExpr(..., tail)) with TSVoid wrapper ty
		var innerBlock = CoreAst.mkExpr(
			EBlockExpr(
				[
					SLocal("this", tF64, TMVar, null, sp()),
					SAssign(
						CoreAst.mkExpr(EIdent("this"), tF64, sp()),
						null,
						CoreAst.mkExpr(ELit(TLFloat("3.0", 64)), tF64, sp()),
						sp()
					)
				],
				CoreAst.mkExpr(EIdent("this"), tF64, sp())
			),
			CoreAst.voidType(),
			sp()
		);
		var outerBlock = CoreAst.mkExpr(
			EBlockExpr(
				[
					SLocal("a", tF64, TMLet, CoreAst.mkExpr(ELit(TLFloat("1.0", 64)), tF64, sp()), sp()),
					SExpr(innerBlock, sp())
				],
				null
			),
			tF64,
			sp()
		);
		var printedBlock = SwiftPrinterExpr.printRootExpr(outerBlock);
		assert(contains(printedBlock, "return { () -> Double in"), "Pattern A emits return on nested EBlockExpr inside value-returning closure");
		assert(!contains(printedBlock, "do {"), "Pattern A does not fall back to do block");

		// Pattern A2: trailing SBlock inside value-returning EBlockExpr
		var outerSBlock = CoreAst.mkExpr(
			EBlockExpr(
				[
					SLocal("a", tF64, TMLet, CoreAst.mkExpr(ELit(TLFloat("1.0", 64)), tF64, sp()), sp()),
					SBlock([
						SLocal("this", tF64, TMVar, null, sp()),
						SAssign(CoreAst.mkExpr(EIdent("this"), tF64, sp()), null, CoreAst.mkExpr(ELit(TLFloat("2.0", 64)), tF64, sp()), sp()),
						SExpr(CoreAst.mkExpr(EIdent("this"), tF64, sp()), sp())
					], sp())
				],
				null
			),
			tF64,
			sp()
		);
		var printedSBlock = SwiftPrinterExpr.printRootExpr(outerSBlock);
		assert(contains(printedSBlock, "return { () -> Double in"), "Pattern A2 emits return on trailing SBlock inside value-returning closure");
		assert(!contains(printedSBlock, "do {"), "Pattern A2 does not fall back to do block");

		// Pattern B: SSwitch on boringEnumIndex(...) with no explicit defaultArm emits fatalError
		var swW = new brbr.printer.SourceWriter("  ");
		brbr.targets.swift.ast.SwiftPrinterStmt.printStmt(swW, SSwitch(
			CoreAst.mkExpr(ECall(TCTFreeFunc("boringEnumIndex", null), [CoreAst.mkExpr(EIdent("role"), tI32, sp())]), tI32, sp()),
			[
				{pattern: PLit(CoreAst.mkExpr(ELit(TLInt("0", 32, true)), tI32, sp())), guard: null, body: [SAssign(CoreAst.mkExpr(EIdent("result"), tI32, sp()), null, CoreAst.mkExpr(ELit(TLInt("1", 32, true)), tI32, sp()), sp())]}
			],
			null,
			sp()
		));
		var printedEnumSwitch = swW.finish();
		assert(contains(printedEnumSwitch, "fatalError(\"Unreachable enum index\")"), "Pattern B emits fatalError on exhaustive enum switch default");
		assert(!contains(printedEnumSwitch, "default:\n  break"), "Pattern B does not emit default: break");
		// Non-enum switch with no defaultArm keeps default: break
		var swW2 = new brbr.printer.SourceWriter("  ");
		brbr.targets.swift.ast.SwiftPrinterStmt.printStmt(swW2, SSwitch(
			CoreAst.mkExpr(EIdent("x"), tI32, sp()),
			[
				{pattern: PLit(CoreAst.mkExpr(ELit(TLInt("0", 32, true)), tI32, sp())), guard: null, body: [SBreak(sp())]}
			],
			null,
			sp()
		));
		var printedPlainSwitch = swW2.finish();
		assert(contains(printedPlainSwitch, "default:\n  break"), "non-enum switch without defaultArm preserves default: break");

		// Wrapping Int32 unary negation: -(-2147483648) lowers to boringSub(0, -2147483648)
		var negMinExpr = brbr.targets.swift.lower.SwiftLowerExpr.lowerUnOp(
			UONeg,
			false,
			{kind: EConst(ICInt(-2147483648)), ty: TInt(32), span: sp(), floatRole: FRNone, useMode: UMNone},
			TInt(32),
			FRNone,
			sp(),
			function(e) return CoreAst.mkExpr(ELit(TLInt("-2147483648", 32, true)), tI32, sp()),
			function(_) return tI32
		);
		var printedNegMin = SwiftPrinterExpr.printRootExpr(negMinExpr);
		assert(contains(printedNegMin, "boringSub(0, -2147483648)"), "Int32 UONeg emits wrapping boringSub(0, x): " + printedNegMin);

		// Early self method call in init before all stored properties are initialized
		var initSelfFile:TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
			moduleName: "InitSelfMod",
			outputPath: "InitSelfMod.swift",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [
				DClass({
					fullName: "InitSelfMod.Resolver",
					name: "Resolver",
					visibility: TVPublic,
					isValueType: false,
					isDataClass: false,
					isFinal: false,
					typeParams: [],
					superType: null,
					interfaces: [],
					fields: [
						{name: "items", ty: tI32, visibility: TVInternal, mutability: TMVar, isStatic: false, init: null, span: sp()},
						{name: "cached", ty: tI32, visibility: TVInternal, mutability: TMLet, isStatic: false, init: null, span: sp()}
					],
					ctor: {
						name: "init",
						visibility: TVPublic,
						typeParams: [],
						params: [{name: "items", label: null, ty: tI32, isOptional: false, isMutable: false, isInout: false, span: sp()}],
						retType: CoreAst.voidType(),
						body: [
							SAssign(CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("self"), TTyNamed("InitSelfMod.Resolver", "Resolver", []), sp()), "items"), tI32, sp()), null, CoreAst.mkExpr(EIdent("items"), tI32, sp()), sp()),
							SAssign(
								CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("self"), TTyNamed("InitSelfMod.Resolver", "Resolver", []), sp()), "cached"), tI32, sp()),
								null,
								CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("self"), TTyNamed("InitSelfMod.Resolver", "Resolver", []), sp()), "compute"), [CoreAst.mkExpr(ELit(TLInt("1", 32, true)), tI32, sp())]), tI32, sp()),
								sp()
							)
						],
						isStatic: false,
						isAsync: false,
						isOverride: false,
						span: sp()
					},
					methods: [
						{
							name: "compute",
							visibility: TVInternal,
							typeParams: [],
							params: [{name: "delta", label: null, ty: tI32, isOptional: false, isMutable: false, isInout: false, span: sp()}],
							retType: tI32,
							body: [
								SReturn(CoreAst.mkExpr(EBinary(TBAdd, CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("self"), TTyNamed("InitSelfMod.Resolver", "Resolver", []), sp()), "items"), tI32, sp()), CoreAst.mkExpr(EIdent("delta"), tI32, sp())), tI32, sp()), sp())
							],
							isStatic: false,
							isAsync: false,
							isOverride: false,
							span: sp()
						}
					],
					statics: [],
					staticMethods: [],
					span: sp()
				})
			]
		};
		var initSelfOut = SwiftPrinterDecl.printFile(SwiftAstPasses.runFile(initSelfFile));
		assert(contains(initSelfOut, "private static func __init_compute("), "hoistInitSelfMethodCalls emits private static helper: " + initSelfOut);
		assert(contains(initSelfOut, "Resolver.__init_compute(self.items, 1)"), "hoistInitSelfMethodCalls rewrites early self call in init: " + initSelfOut);
	}

	static function testRuntimeSafetyClusters():Void {
		var tI32:TType<SwiftTyExt> = CoreAst.int32Type();
		var tStr:TType<SwiftTyExt> = TTyScalar(TSString);
		var tArrOptI32:TType<SwiftTyExt> = TTyArray(TTyNullable(tI32), false);

		// 1. SForRange emits boringRange / stride to avoid trapping ..< / ...
		var frW = new brbr.printer.SourceWriter("  ");
		brbr.targets.swift.ast.SwiftPrinterStmt.printStmt(frW, SForRange(
			"i",
			CoreAst.mkExpr(ELit(TLInt("5", 32, true)), tI32, sp()),
			CoreAst.mkExpr(ELit(TLInt("2", 32, true)), tI32, sp()),
			false,
			[],
			sp()
		));
		var printedRange = frW.finish();
		assert(contains(printedRange, "for i: Int32 in boringRange(5, 2)"), "half-open SForRange uses boringRange: " + printedRange);

		var frW2 = new brbr.printer.SourceWriter("  ");
		brbr.targets.swift.ast.SwiftPrinterStmt.printStmt(frW2, SForRange(
			"j",
			CoreAst.mkExpr(ELit(TLInt("5", 32, true)), tI32, sp()),
			CoreAst.mkExpr(ELit(TLInt("2", 32, true)), tI32, sp()),
			true,
			[],
			sp()
		));
		var printedIncRange = frW2.finish();
		assert(contains(printedIncRange, "for j: Int32 in stride(from: 5, through: 2, by: 1)"), "inclusive SForRange uses stride: " + printedIncRange);

		// 2. String.fromCharCode lowers to boringFromCharCode (no UnicodeScalar force unwrap)
		var helpers = SwiftAstPipeline.emitTastHelpers(mkProgram([]));
		assert(contains(helpers, "public func boringFromCharCode("), "TastHelpers emits boringFromCharCode");
		assert(contains(helpers, "public let boringAsciiChars: [String]"), "TastHelpers emits boringAsciiChars ASCII table");
		assert(contains(helpers, "if u < 128 { return boringAsciiChars[Int(u)] }"), "boringFromCharCode uses ASCII table fast path");
		assert(contains(helpers, "public func get_length() -> Int32 { return boringStrLen(self) }"), "get_length routes through boringStrLen");
		var testRuntime = SwiftRuntime.testHostSource();
		assert(contains(testRuntime, "mkdir(dirPath, 0o777)"), "Swift test runtime uses octal 0o777 for mkdir");
		assert(!contains(testRuntime, "mkdir(dirPath, 0777)"), "Swift test runtime does not use decimal 0777 for mkdir");
		assert(contains(helpers, "public func boringRange("), "TastHelpers emits boringRange");
		assert(contains(helpers, "public func boringArraySet<T>("), "TastHelpers emits boringArraySet");

		// 3. Array assignment lowers to boringArraySet(&arr, idx, val)
		var arrAssignW = new brbr.printer.SourceWriter("  ");
		brbr.targets.swift.ast.SwiftPrinterStmt.printStmt(arrAssignW, SAssign(
			CoreAst.mkExpr(EIndex(CoreAst.mkExpr(EIdent("arr"), tArrOptI32, sp()), CoreAst.mkExpr(ELit(TLInt("0", 32, true)), tI32, sp())), TTyNullable(tI32), sp()),
			null,
			CoreAst.mkExpr(ELit(TLNull), TTyNullable(tI32), sp()),
			sp()
		));
		var printedArrAssign = arrAssignW.finish();
		assert(contains(printedArrAssign, "boringArraySet(&arr, 0, nil)"), "array SAssign uses boringArraySet: " + printedArrAssign);

		// 4. Class with instance 0-arg toString() -> String conforms to CustomStringConvertible
		var toStrFile:TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
			moduleName: "ToStrMod",
			outputPath: "ToStrMod.swift",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [
				DClass({
					fullName: "ToStrMod.RangeBox",
					name: "RangeBox",
					visibility: TVPublic,
					isValueType: false,
					isDataClass: false,
					isFinal: false,
					typeParams: [],
					superType: null,
					interfaces: [],
					fields: [{name: "start", ty: tI32, visibility: TVPublic, mutability: TMLet, isStatic: false, init: null, span: sp()}],
					ctor: null,
					methods: [
						{
							name: "toString",
							visibility: TVPublic,
							typeParams: [],
							params: [],
							retType: tStr,
							body: [SReturn(CoreAst.mkExpr(ELit(TLString("RangeBox")), tStr, sp()), sp())],
							isStatic: false,
							isAsync: false,
							isOverride: false,
							span: sp()
						}
					],
					statics: [],
					staticMethods: [],
					span: sp()
				})
			]
		};
		var toStrOut = SwiftPrinterDecl.printFile(toStrFile);
		assert(contains(toStrOut, "CustomStringConvertible"), "class with toString() conforms to CustomStringConvertible: " + toStrOut);
		assert(contains(toStrOut, "public var description: String { return self.toString() }"), "class with toString() emits description property: " + toStrOut);

		// 5. Data class conforms to BoringSortedComparable and emits field comparisons
		var dataClsFile:TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
			moduleName: "RangeBox",
			outputPath: "RangeBox.swift",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [
				DClass({
					fullName: "RangeBox.RangeBox",
					name: "RangeBox",
					visibility: TVPublic,
					isValueType: false,
					isDataClass: true,
					isFinal: false,
					typeParams: [],
					superType: null,
					interfaces: [],
					ctor: null,
					fields: [
						{name: "start", ty: tI32, mutability: TMLet, isStatic: false, init: null, visibility: TVPublic, span: sp()},
						{name: "end", ty: tI32, mutability: TMLet, isStatic: false, init: null, visibility: TVPublic, span: sp()},
						{name: "length", ty: tI32, mutability: TMVar, isStatic: false, init: null, visibility: TVPublic, span: sp()}
					],
					methods: [
						{
							name: "get_length",
							visibility: TVPublic,
							typeParams: [],
							params: [],
							retType: tI32,
							body: [],
							isStatic: false,
							isAsync: false,
							isOverride: false,
							span: sp()
						}
					],
					statics: [],
					staticMethods: [],
					span: sp()
				})
			]
		};
		var dataClsOut = SwiftPrinterDecl.printFile(dataClsFile);
		assert(contains(dataClsOut, "BoringSortedComparable"), "data class conforms to BoringSortedComparable: " + dataClsOut);
		assert(contains(dataClsOut, "public func boringCompareTo(_ other: Any) -> Int32"), "data class emits boringCompareTo: " + dataClsOut);
		assert(contains(dataClsOut, "boringSortedCompare(self.start, rhs.start)"), "data class compares stored field start: " + dataClsOut);
		assert(!contains(dataClsOut, "boringSortedCompare(self.length, rhs.length)"), "data class skips computed getter length: " + dataClsOut);

		// 6. Runtime defines BoringSortedComparable and dispatches in boringSortedCompare
		var rtCmp = SwiftRuntime.arraySource();
		assert(contains(rtCmp, "public protocol BoringSortedComparable"), "runtime defines BoringSortedComparable");
		assert(contains(rtCmp, "if let x = a as? BoringSortedComparable"), "boringSortedCompare dispatches to BoringSortedComparable");
		assert(contains(rtCmp, "public func boringSortedCompare<T>(_ a: [T], _ b: [T]) -> Int32"), "runtime defines array boringSortedCompare overload");
		assert(contains(rtCmp, "public func boringSortedCompare<T>(_ a: T?, _ b: T?) -> Int32"), "runtime defines optional boringSortedCompare overload");
		assert(contains(rtCmp, "private func resolveSortedCompare<K>"), "runtime defines specialized resolveSortedCompare");
		assert(contains(rtCmp, "private func binarySearch(_ key: K) -> (index: Int, found: Bool)"), "SortedMapTable/Builder use O(log N) binarySearch");

		// 7. Non-nullable String.length lowers to boringStrLen; runtime helpers use contiguous UTF-8
		var sVarLen = mkVar(912, "s", TString, false);
		var eStr = mkExpr(ELocal(sVarLen), TString);
		var loweredLen = SwiftLowerExpr.lowerField(
			eStr,
			"length",
			false,
			TInt(32),
			sp(),
			function(e) return CoreAst.mkExpr(EIdent("s"), tStr, sp()),
			function(ty) return tI32,
			null
		);
		var printedLen = SwiftPrinterExpr.printExpr(loweredLen);
		assert(printedLen == "boringStrLen(s)", "non-null String.length lowers to boringStrLen(s): " + printedLen);
		var prelude = SwiftAstPipeline.emitTastHelpers(mkProgram([]));
		assert(contains(prelude, "public func boringStrLen(_ s: String) -> Int32"), "prelude defines boringStrLen");
		assert(contains(prelude, "withContiguousStorageIfAvailable"), "prelude uses contiguous UTF-8 fast path");
		assert(contains(prelude, "0xD800 + (cp >> 10)"), "boringCharCodeAt decodes 4-byte UTF-8 high surrogate");
		assert(contains(prelude, "0xDC00 + (cp & 0x3FF)"), "boringCharCodeAt decodes 4-byte UTF-8 low surrogate");
		assert(contains(prelude, "0xF000 && unit <= 0xF7FF"), "boringCharCodeAt preserves unpaired surrogate mapping");
		assert(contains(prelude, "while Int(boringStrLen(out)) < target"), "StringTools lpad/rpad use boringStrLen");

		// 8. wrapTailWithReturn recurses into SSwitch arms and skips fatalError
		var swRes = brbr.targets.swift.lower.SwiftLowerControlAndDecl.wrapTailWithReturn([
			SSwitch(
				CoreAst.mkExpr(EIdent("idx"), tI32, sp()),
				[
					{
						pattern: PLit(CoreAst.mkExpr(ELit(TLInt("0", 32, true)), tI32, sp())),
						guard: null,
						body: [
							SLocal("ok", CoreAst.boolType(), TMLet, CoreAst.mkExpr(ELit(TLBool(true)), CoreAst.boolType(), sp()), sp()),
							SExpr(CoreAst.mkExpr(EIdent("ok"), CoreAst.boolType(), sp()), sp())
						]
					}
				],
				[
					SExpr(CoreAst.mkExpr(ECall(TCTFreeFunc("fatalError", null), [CoreAst.mkExpr(ELit(TLString("boom")), tStr, sp())]), CoreAst.voidType(), sp()), sp())
				],
				sp()
			)
		], sp());
		var swW3 = new brbr.printer.SourceWriter("  ");
		brbr.targets.swift.ast.SwiftPrinterStmt.printStmt(swW3, swRes[0]);
		var swText = swW3.finish();
		assert(contains(swText, "return ok"), "wrapTailWithReturn wraps SSwitch arm tail with return: " + swText);
		assert(!contains(swText, "return fatalError"), "wrapTailWithReturn does not wrap fatalError: " + swText);

		var labeledFatalStmt:TStmt<brbr.targets.swift.ast.SwiftExt.SwiftStmtExt, brbr.targets.swift.ast.SwiftExt.SwiftExprExt, brbr.targets.swift.ast.SwiftExt.SwiftTyExt> = SExpr(
			CoreAst.mkExpr(
				EExt(SELabeledCall(TCTFreeFunc("fatalError", ""), [{label: null, value: CoreAst.mkExpr(ELit(TLString("boom")), tStr, sp())}])),
				CoreAst.voidType(),
				sp()
			),
			sp()
		);
		var lfW = new brbr.printer.SourceWriter("  ");
		brbr.targets.swift.ast.SwiftPrinterStmt.printStmt(lfW, labeledFatalStmt, true);
		var lfText = lfW.finish();
		assert(!contains(lfText, "return fatalError"), "returnTail skips labeled fatalError: " + lfText);
		assert(contains(lfText, "fatalError(\"boom\")"), "returnTail emits labeled fatalError call: " + lfText);

		// 9. boringToUtf16 / boringUtf16At prelude helpers and FsError-typed Fs methods
		assert(contains(prelude, "public func boringToUtf16(_ s: String) -> [UInt16]"), "prelude defines boringToUtf16");
		assert(contains(prelude, "public func boringUtf16At(_ units: [UInt16], _ idx: Int32) -> Int32"), "prelude defines boringUtf16At");
		var fsPrelude = SwiftAstPipeline.emitTastHelpers(mkProgram([mkMod("std.FsError", [])]));
		assert(contains(fsPrelude, "public static func writeText(_ path: String, _ content: String) -> Result<Bool, FsError>"), "Fs.writeText returns Result<Bool, FsError> when std.FsError is present");
		assert(contains(fsPrelude, "public static func makeDirs(_ path: String) -> Result<Bool, FsError>"), "Fs.makeDirs returns Result<Bool, FsError> when std.FsError is present");
		assert(contains(fsPrelude, "public static func readText(_ path: String) -> Result<String, FsError>"), "Fs.readText returns Result<String, FsError> when std.FsError is present");
		assert(contains(fsPrelude, "public static func readDir(_ path: String) -> Result<[String], FsError>"), "Fs.readDir returns Result<[String], FsError> when std.FsError is present");

		// 10. hoistUtf16InStmts hoists immutable string loops and skips mutated strings
		var strIdent = CoreAst.mkExpr(EIdent("text"), tStr, sp());
		var idxIdent = CoreAst.mkExpr(EIdent("i"), tI32, sp());
		var lenCall = CoreAst.mkExpr(ECall(TCTFreeFunc("boringStrLen", null), [strIdent]), tI32, sp());
		var codeCall = CoreAst.mkExpr(ECall(TCTFreeFunc("boringCharCodeAt", null), [strIdent, idxIdent]), tI32, sp());
		var whileCond = CoreAst.mkExpr(EBinary(TBLt, idxIdent, lenCall), CoreAst.boolType(), sp());
		var hoisted = brbr.targets.swift.passes.SwiftAstPasses.hoistUtf16InStmts([
			SWhile(whileCond, [SLocal("c", tI32, TMLet, codeCall, sp())], sp())
		]);
		var hW = new brbr.printer.SourceWriter("  ");
		for (hs in hoisted) brbr.targets.swift.ast.SwiftPrinterStmt.printStmt(hW, hs);
		var hText = hW.finish();
		assert(contains(hText, "boringToUtf16(text)"), "hoistUtf16InStmts hoists boringToUtf16(text): " + hText);
		assert(contains(hText, "Int32(__u16_"), "hoistUtf16InStmts rewrites boringStrLen bound: " + hText);
		assert(contains(hText, "boringUtf16At(__u16_"), "hoistUtf16InStmts rewrites boringCharCodeAt lookup: " + hText);
		var notHoisted = brbr.targets.swift.passes.SwiftAstPasses.hoistUtf16InStmts([
			SWhile(whileCond, [
				SLocal("c", tI32, TMLet, codeCall, sp()),
				SAssign(strIdent, null, CoreAst.mkExpr(ELit(TLString("")), tStr, sp()), sp())
			], sp())
		]);
		var nhW = new brbr.printer.SourceWriter("  ");
		for (nhs in notHoisted) brbr.targets.swift.ast.SwiftPrinterStmt.printStmt(nhW, nhs);
		var nhText = nhW.finish();
		assert(!contains(nhText, "boringToUtf16"), "hoistUtf16InStmts skips loop that reassigns text: " + nhText);
		// Reverse while i >= 0 loop calling boringCharCodeAt(digits, i) also hoists
		var revCond = CoreAst.mkExpr(EBinary(TBGtEq, idxIdent, CoreAst.mkExpr(ELit(TLInt("0", 32, true)), tI32, sp())), CoreAst.boolType(), sp());
		var revHoisted = brbr.targets.swift.passes.SwiftAstPasses.hoistUtf16InStmts([
			SWhile(revCond, [SLocal("c", tI32, TMLet, codeCall, sp())], sp())
		]);
		var rhW = new brbr.printer.SourceWriter("  ");
		for (rhs in revHoisted) brbr.targets.swift.ast.SwiftPrinterStmt.printStmt(rhW, rhs);
		var rhText = rhW.finish();
		assert(contains(rhText, "boringToUtf16(text)"), "hoistUtf16InStmts hoists reverse while i >= 0 loop: " + rhText);
		assert(contains(rhText, "boringUtf16At(__u16_"), "hoistUtf16InStmts rewrites boringCharCodeAt in reverse loop: " + rhText);

		// 11. R96B: SEForceUnwrap around ECond with a literal nil branch is stripped
		var f64 = CoreAst.floatType(64, FloatRole.FRNone);
		var condE = CoreAst.mkExpr(EIdent("changed"), CoreAst.boolType(), sp());
		var valE = CoreAst.mkExpr(EIdent("fontSize"), f64, sp());
		var nullE = CoreAst.mkExpr(ELit(TLNull), CoreAst.nullableType(f64), sp());
		var optTern = CoreAst.mkExpr(ECond(condE, valE, nullE), CoreAst.nullableType(f64), sp());
		var forcedTern = CoreAst.mkExpr(EExt(SEForceUnwrap(optTern)), f64, sp());
		var r96File:TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
			moduleName: "demo.R96B",
			outputPath: "demo/R96B.swift",
			isTest: false,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: [
				DFunc({
					name: "f",
					visibility: TVPublic,
					typeParams: [],
					params: [
						{name: "changed", label: null, ty: CoreAst.boolType(), isMutable: false, isOptional: false, isInout: false, span: sp()},
						{name: "fontSize", label: null, ty: f64, isMutable: false, isOptional: false, isInout: false, span: sp()}
					],
					retType: CoreAst.nullableType(f64),
					body: [SReturn(forcedTern, sp())],
					isStatic: false,
					isAsync: false,
					isOverride: false,
					span: sp()
				})
			]
		};
		var swText = SwiftPrinterDecl.printFile(SwiftAstPasses.runFile(r96File));
		assert(contains(swText, "changed ? fontSize : nil") && !contains(swText, "nil)!"), "SwiftAstPasses strips SEForceUnwrap on nil-branch ternary: " + swText);

		// 12. Non-pure EIndex receiver with UOIncrement / UODecrement uses inout closure so receiver runs once
		var i32Ty = TInt(32);
		var arrI32Ty = TClass("Array", [i32Ty]);
		var getArrV = mkVar(901, "getArr", arrI32Ty);
		var getIdxV = mkVar(902, "getIdx", i32Ty);
		var getArrCall = mkExpr(ECall(mkExpr(ELocal(getArrV), arrI32Ty), []), arrI32Ty);
		var getIdxCall = mkExpr(ECall(mkExpr(ELocal(getIdxV), i32Ty), []), i32Ty);
		var indexTarget = mkExpr(EArray(getArrCall, getIdxCall), i32Ty);
		var lowerTypeFn = function(t:Null<IrType>):TType<SwiftTyExt> {
			return switch (t) {
				case null: CoreAst.voidType();
				case TClass("Array", _): TTyArray(TTyScalar(TSInt32), false);
				case _: TTyScalar(TSInt32);
			};
		};
		var lowerExprFn:IrExpr->TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = null;
		lowerExprFn = function(e:IrExpr):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
			return switch (e.kind) {
				case ECall({kind: ELocal(v)}, _):
					CoreAst.mkExpr(ECall(TCTFreeFunc(v.name, null), []), lowerTypeFn(e.ty), e.span);
				case EArray(a, i):
					CoreAst.mkExpr(EIndex(lowerExprFn(a), lowerExprFn(i)), lowerTypeFn(e.ty), e.span);
				case _:
					CoreAst.mkExpr(EIdent("unknown"), lowerTypeFn(e.ty), e.span);
			};
		};
		var postInc = SwiftLowerExpr.lowerUnOp(UOIncrement, true, indexTarget, i32Ty, FRNone, sp(), lowerExprFn, lowerTypeFn);
		var preDec = SwiftLowerExpr.lowerUnOp(UODecrement, false, indexTarget, i32Ty, FRNone, sp(), lowerExprFn, lowerTypeFn);
		var piText = brbr.targets.swift.ast.SwiftPrinterExpr.printExpr(postInc);
		var pdText = brbr.targets.swift.ast.SwiftPrinterExpr.printExpr(preDec);
		assert(contains(piText, "inout Int32") && contains(piText, "__lv_obj_") && contains(piText, "&__lv_obj_"), "Swift postfix ++ on non-pure index caches receiver and uses inout closure: " + piText);
		assert(piText.indexOf("getArr()") == piText.lastIndexOf("getArr()"), "Swift postfix ++ evaluates getArr() once: " + piText);
		assert(contains(piText, "__lv_idx_") && piText.indexOf("getIdx()") == piText.lastIndexOf("getIdx()"), "Swift postfix ++ evaluates getIdx() once: " + piText);
		assert(contains(pdText, "inout Int32") && contains(pdText, "__lv_obj_") && contains(pdText, "&__lv_obj_"), "Swift prefix -- on non-pure index caches receiver and uses inout closure: " + pdText);
		assert(pdText.indexOf("getArr()") == pdText.lastIndexOf("getArr()"), "Swift prefix -- evaluates getArr() once: " + pdText);

		var itemsV = mkVar(903, "items", arrI32Ty);
		var popExpr = SwiftLowerExpr.lowerCall(
			mkExpr(EField(mkExpr(ELocal(itemsV), arrI32Ty), "pop", false), TFn([], i32Ty)),
			[],
			i32Ty,
			sp(),
			function(e) return switch (e.kind) {
				case ELocal(v): CoreAst.mkExpr(EIdent(v.name), lowerTypeFn(e.ty), e.span);
				case _: lowerExprFn(e);
			},
			lowerTypeFn,
			new brbr.pipeline.SymbolOwnershipTable(),
			null
		);
		var popText = brbr.targets.swift.ast.SwiftPrinterExpr.printExpr(popExpr);
		assert(contains(popText, "popLast()") && !contains(popText, "!"), "Swift Array.pop emits popLast() without force unwrap: " + popText);

		var rtText = SwiftAstPipeline.emitBeepRuntimeSource(true);
		assert(contains(rtText, "public static func from(_ v: Int8) -> Int32 { return Int32(v) }"), "Swift IntOps.from(Int8) sign-extends");
		assert(contains(rtText, "public static func from(_ v: Int16) -> Int32 { return Int32(v) }"), "Swift IntOps.from(Int16) sign-extends");
		assert(!contains(rtText, "Int32(UInt8(bitPattern: v))") && !contains(rtText, "Int32(UInt16(bitPattern: v))"), "Swift IntOps.from signed overloads do not zero-extend");
		assert(contains(rtText, "private static func _expandDecimal(") && contains(rtText, "Self._expandDecimal("), "Swift Decimal128 expands scientific notation via shared helper");
		var runtimeSource = brbr.targets.swift.SwiftRuntime.arraySource();
		assert(contains(runtimeSource, "Element.self as? ExpressibleByNilLiteral.Type"), "Swift BoringArray.resize handles Optional growth in unconstrained generic method");

		// 13. Expression-position EBlock keeps non-tail EVar in the same block scope
		var ownTable = new brbr.pipeline.SymbolOwnershipTable();
		var exprLowerTypeFn = function(t:Null<IrType>):TType<SwiftTyExt> {
			return switch (t) {
				case null | TVoid: CoreAst.voidType();
				case TClass("Array", _): TTyArray(TTyScalar(TSInt32), false);
				case _: TTyScalar(TSInt32);
			};
		};
		var recLower:IrExpr->TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = null;
		recLower = function(e:IrExpr):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
			return SwiftLowerExpr.lower(e, recLower, exprLowerTypeFn, ownTable);
		};
		var yVar = mkVar(904, "y", i32Ty);
		var blockExprIr = mkExpr(
			EBlock([
				mkExpr(EVar(yVar, mkExpr(EConst(ICInt(3)), i32Ty)), TVoid),
				mkExpr(EBinOp(BOMul, mkExpr(ELocal(yVar), i32Ty), mkExpr(EConst(ICInt(2)), i32Ty)), i32Ty)
			]),
			i32Ty
		);
		var loweredBlockExpr = recLower(blockExprIr);
		var blockText = brbr.targets.swift.ast.SwiftPrinterExpr.printExpr(loweredBlockExpr);
		assert(contains(blockText, "let y: Int32 = 3") && contains(blockText, "return boringMul(y, 2)"), "Swift expression-position EBlock keeps non-tail local in scope: " + blockText);
		assert(!contains(blockText, "let y: Int32 = 3\n  }()"), "Swift expression-position EBlock does not wrap non-tail EVar in isolated closure: " + blockText);

		// 14. Expression-position EFunction with EReturn and Void return avoids double return
		var pVar = mkVar(905, "p", i32Ty);
		var retClosureIr = mkExpr(
			EFunction({
				args: [pVar],
				retTy: i32Ty,
				body: mkExpr(EBlock([
					mkExpr(EReturn(mkExpr(EBinOp(BOAdd, mkExpr(ELocal(pVar), i32Ty), mkExpr(EConst(ICInt(1)), i32Ty)), i32Ty)), TVoid)
				]), TVoid),
				span: sp()
			}),
			TFn([{name: "p", ty: i32Ty, isOptional: false}], i32Ty)
		);
		var loweredRetClosure = recLower(retClosureIr);
		var retClosureText = brbr.targets.swift.ast.SwiftPrinterExpr.printExpr(loweredRetClosure);
		assert(contains(retClosureText, "return boringAdd(p, 1)") && !contains(retClosureText, "return {"), "Swift expression-position EFunction with EReturn avoids double return: " + retClosureText);

		var voidClosureIr = mkExpr(
			EFunction({
				args: [pVar],
				retTy: TVoid,
				body: mkExpr(EBlock([
					mkExpr(EVar(yVar, mkExpr(ELocal(pVar), i32Ty)), TVoid)
				]), TVoid),
				span: sp()
			}),
			TFn([{name: "p", ty: i32Ty, isOptional: false}], TVoid)
		);
		var loweredVoidClosure = recLower(voidClosureIr);
		var voidClosureText = brbr.targets.swift.ast.SwiftPrinterExpr.printExpr(loweredVoidClosure);
		assert(contains(voidClosureText, "-> Void in") && !contains(voidClosureText, "return "), "Swift expression-position Void EFunction omits return wrapper: " + voidClosureText);
	}

	static function testClosureCapturedParamNotMarkedInout():Void {
		var i32Ty:IrType = TInt(32);
		var arrTy:IrType = TClass("Array", [i32Ty]);
		var fnTy:IrType = TFn([], TVoid);
		var pEsc = mkVar(950, "items", arrTy);
		var pDir = mkVar(951, "direct", arrTy);
		var closureBody = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ELocal(pEsc), arrTy), "push", false), TFn([{name: "x", ty: i32Ty, isOptional: false}], i32Ty)),
				[mkExpr(EConst(ICInt(1)), i32Ty)]
			),
			i32Ty
		);
		var returningClosure:IrField = {
			name: "makePusher",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "items", ty: arrTy, isOptional: false}], fnTy),
			kind: IFKMethod({
				args: [pEsc],
				retTy: fnTy,
				body: mkExpr(EReturn(mkExpr(EFunction({args: [], retTy: TVoid, body: closureBody, span: sp()}), fnTy)), fnTy),
				span: sp()
			}),
			init: null,
			declOrder: 0,
			span: sp()
		};
		var directMutate:IrField = {
			name: "pushNow",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "direct", ty: arrTy, isOptional: false}], TVoid),
			kind: IFKMethod({
				args: [pDir],
				retTy: TVoid,
				body: mkExpr(
					ECall(
						mkExpr(EField(mkExpr(ELocal(pDir), arrTy), "push", false), TFn([{name: "x", ty: i32Ty, isOptional: false}], i32Ty)),
						[mkExpr(EConst(ICInt(2)), i32Ty)]
					),
					i32Ty
				),
				span: sp()
			}),
			init: null,
			declOrder: 1,
			span: sp()
		};
		var cls:IrClassDecl = {
			typeId: 950,
			name: "ClosureInout",
			fullName: "demo.ClosureInout",
			pack: ["demo"],
			metaFlags: 0,
			meta: [],
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [returningClosure, directMutate],
			declOrder: 0,
			span: sp()
		};
		var mod:IrModule = {
			name: "demo.ClosureInout",
			filePath: "src/demo/ClosureInout.hx",
			fileIdx: 0,
			imports: [],
			decls: [IDClass(cls)],
			dataTables: [],
			span: sp()
		};
		var prog:IrProgram = {
			formatVersion: 1,
			modules: [mod],
			mainModule: null,
			mainType: null
		};
		var inout = new brbr.targets.swift.SwiftInoutParams();
		inout.collect(new IrView(prog));
		assert(!inout.isMutatingParam("demo", "ClosureInout", "makePusher", "items", 0), "parameter mutated only inside nested closure is not marked inout");
		assert(inout.isMutatingParam("demo", "ClosureInout", "pushNow", "direct", 0), "parameter mutated directly in body is still marked inout");
	}

	static function testCacheLValueAndMixedFloatCoercion():Void {
		var i32Ty:IrType = TInt(32);
		var f32Ty:IrType = TFloat(FRBits);
		var f64Ty:IrType = TFloat(FRNone);
		var arrTy:IrType = TClass("Array", [i32Ty]);
		var matTy:IrType = TClass("Array", [arrTy]);
		var objTy:IrType = TClass("demo.Box", []);

		var lowerTypeFn = function(t:Null<IrType>):TType<SwiftTyExt> {
			return switch (t) {
				case null | TVoid: CoreAst.voidType();
				case TBool: CoreAst.boolType();
				case TFloat(FRBits): TTyFloat(32, FRBits);
				case TFloat(_): TTyFloat(64, FRNone);
				case TClass("Array", [TClass("Array", _)]): TTyArray(TTyArray(TTyScalar(TSInt32), false), false);
				case TClass("Array", _): TTyArray(TTyScalar(TSInt32), false);
				case TClass("demo.Box", _): TTyNamed("demo.Box", "Box", []);
				case _: TTyScalar(TSInt32);
			};
		};
		var lowerExprFn:IrExpr->TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = null;
		lowerExprFn = function(e:IrExpr):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
			return switch (e.kind) {
				case ELocal(v):
					CoreAst.mkExpr(EIdent(v.name), lowerTypeFn(e.ty), e.span);
				case EConst(ICInt(n)):
					CoreAst.mkExpr(ELit(TLInt(Std.string(n), 32, true)), lowerTypeFn(e.ty), e.span);
				case ECall({kind: ELocal(v)}, _):
					CoreAst.mkExpr(ECall(TCTFreeFunc(v.name, null), []), lowerTypeFn(e.ty), e.span);
				case EField(recv, name, _):
					CoreAst.mkExpr(EField(lowerExprFn(recv), name), lowerTypeFn(e.ty), e.span);
				case EArray(recv, idx):
					CoreAst.mkExpr(EIndex(lowerExprFn(recv), lowerExprFn(idx)), lowerTypeFn(e.ty), e.span);
				case _:
					CoreAst.mkExpr(EIdent("unknown"), lowerTypeFn(e.ty), e.span);
			};
		};

		// 1. getObj().items[nextIdx()] = 42 caches only getObj() and nextIdx() without copying .items
		var getObjCall = mkExpr(ECall(mkExpr(ELocal(mkVar(960, "getObj", objTy)), objTy), []), objTy);
		var itemsField = mkExpr(EField(getObjCall, "items", false), arrTy);
		var nextIdxCall = mkExpr(ECall(mkExpr(ELocal(mkVar(961, "nextIdx", i32Ty)), i32Ty), []), i32Ty);
		var objIdxLhs = mkExpr(EArray(itemsField, nextIdxCall), i32Ty);
		var assignObjIdx = SwiftLowerExpr.lowerBinOp(BOAssign, objIdxLhs, mkExpr(EConst(ICInt(42)), i32Ty), i32Ty, FRNone, sp(), lowerExprFn, lowerTypeFn);
		var assignObjIdxText = SwiftPrinterExpr.printExpr(assignObjIdx);
		assert(!contains(assignObjIdxText, "= getObj().items"), "getObj().items[nextIdx()] = 42 does not copy value-type items array: " + assignObjIdxText);
		assert(contains(assignObjIdxText, "let __lv_obj_") && contains(assignObjIdxText, "= getObj()"), "getObj().items[nextIdx()] = 42 caches getObj() with let: " + assignObjIdxText);
		assert(contains(assignObjIdxText, "&__lv_obj_") && contains(assignObjIdxText, ".items, __lv_idx_"), "getObj().items[nextIdx()] = 42 mutates .items in place: " + assignObjIdxText);

		// 2. matrix[nextRow()][nextCol()] = 9 caches each index recursively without copying matrix or row
		var matVar = mkExpr(ELocal(mkVar(962, "matrix", matTy)), matTy);
		var nextRowCall = mkExpr(ECall(mkExpr(ELocal(mkVar(963, "nextRow", i32Ty)), i32Ty), []), i32Ty);
		var nextColCall = mkExpr(ECall(mkExpr(ELocal(mkVar(964, "nextCol", i32Ty)), i32Ty), []), i32Ty);
		var matRow = mkExpr(EArray(matVar, nextRowCall), arrTy);
		var matCell = mkExpr(EArray(matRow, nextColCall), i32Ty);
		var assignMat = SwiftLowerExpr.lowerBinOp(BOAssign, matCell, mkExpr(EConst(ICInt(9)), i32Ty), i32Ty, FRNone, sp(), lowerExprFn, lowerTypeFn);
		var assignMatText = SwiftPrinterExpr.printExpr(assignMat);
		assert(!contains(assignMatText, "= matrix"), "nested matrix assignment does not copy matrix or row: " + assignMatText);
		assert(contains(assignMatText, "= nextRow()") && contains(assignMatText, "= nextCol()"), "nested matrix assignment caches both indices: " + assignMatText);
		assert(contains(assignMatText, "matrix[__lv_idx_"), "nested matrix assignment writes directly to matrix: " + assignMatText);

		// 3. Mixed numeric equality, arithmetic, and compound assignment conversions
		var dExpr = mkExpr(ELocal(mkVar(965, "d", f64Ty)), f64Ty);
		var fExpr = mkExpr(ELocal(mkVar(966, "f", f32Ty)), f32Ty);
		var iExpr = mkExpr(ELocal(mkVar(967, "i", i32Ty)), i32Ty);

		var dEqI = SwiftPrinterExpr.printExpr(SwiftLowerExpr.lowerBinOp(BOEq, dExpr, iExpr, TBool, FRNone, sp(), lowerExprFn, lowerTypeFn));
		assert(dEqI == "d == Double(i)", "d == i emits Double(i): " + dEqI);

		var dNeqI = SwiftPrinterExpr.printExpr(SwiftLowerExpr.lowerBinOp(BONotEq, dExpr, iExpr, TBool, FRNone, sp(), lowerExprFn, lowerTypeFn));
		assert(dNeqI == "d != Double(i)", "d != i emits Double(i): " + dNeqI);

		var fEqD = SwiftPrinterExpr.printExpr(SwiftLowerExpr.lowerBinOp(BOEq, fExpr, dExpr, TBool, FRNone, sp(), lowerExprFn, lowerTypeFn));
		assert(fEqD == "Double(f) == d", "f == d promotes Float to Double(f): " + fEqD);

		var dAddF = SwiftPrinterExpr.printExpr(SwiftLowerExpr.lowerBinOp(BOAdd, dExpr, fExpr, f64Ty, FRNone, sp(), lowerExprFn, lowerTypeFn));
		assert(dAddF == "d + Double(f)", "d + f promotes Float to Double(f): " + dAddF);

		var dPlusEqI = SwiftPrinterExpr.printExpr(SwiftLowerExpr.lowerBinOp(BOAssignOp(BOAdd), dExpr, iExpr, f64Ty, FRNone, sp(), lowerExprFn, lowerTypeFn));
		assert(contains(dPlusEqI, "d += Double(i)"), "d += i emits Double(i): " + dPlusEqI);

		var fPlusEqI = SwiftPrinterExpr.printExpr(SwiftLowerExpr.lowerBinOp(BOAssignOp(BOAdd), fExpr, iExpr, f32Ty, FRBits, sp(), lowerExprFn, lowerTypeFn));
		assert(contains(fPlusEqI, "f += Float(i)"), "f += i emits Float(i): " + fPlusEqI);

		var dPlusEqF = SwiftPrinterExpr.printExpr(SwiftLowerExpr.lowerBinOp(BOAssignOp(BOAdd), dExpr, fExpr, f64Ty, FRNone, sp(), lowerExprFn, lowerTypeFn));
		assert(contains(dPlusEqF, "d += Double(f)"), "d += f emits Double(f): " + dPlusEqF);

		var fPlusEqD = SwiftPrinterExpr.printExpr(SwiftLowerExpr.lowerBinOp(BOAssignOp(BOAdd), fExpr, dExpr, f32Ty, FRBits, sp(), lowerExprFn, lowerTypeFn));
		assert(contains(fPlusEqD, "f += Float(d)"), "f += d emits Float(d): " + fPlusEqD);
	}

	static function testSwiftAstPassesAuditFixes():Void {
		var i32Ty:TType<SwiftTyExt> = TTyScalar(TSInt32);
		var strTy:TType<SwiftTyExt> = CoreAst.stringType();
		var boolTy:TType<SwiftTyExt> = CoreAst.boolType();
		var dictTy:TType<SwiftTyExt> = TTyNamed("Dictionary", "Dictionary", [strTy, i32Ty]);
		var arrIntTy:TType<SwiftTyExt> = TTyArray(i32Ty, false);
		var s = sp();

		var mkProg = function(files:Array<TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>>):TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
			return {
				target: TTSwift,
				files: files,
				entryPoint: null,
				testEntries: [],
				packageDeps: [],
				accessGrants: [],
				externBindings: []
			};
		};
		var mkFile = function(path:String, isTest:Bool, decls:Array<TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>>):TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
			return {
				moduleName: path,
				outputPath: path,
				isTest: isTest,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: decls
			};
		};
		var mkParam = function(name:String, ty:TType<SwiftTyExt>):TParam<SwiftTyExt> {
			return {
				name: name,
				label: null,
				ty: ty,
				isMutable: false,
				isOptional: false,
				isInout: false,
				span: s
			};
		};
		var mkFn = function(name:String, params:Array<TParam<SwiftTyExt>>, ret:TType<SwiftTyExt>, body:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>):TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
			return {
				name: name,
				visibility: TVPublic,
				typeParams: [],
				params: params,
				retType: ret,
				body: body,
				isStatic: true,
				isAsync: false,
				isOverride: false,
				span: s
			};
		};
		var mkCls = function(name:String, ifaces:Array<TType<SwiftTyExt>>, fields:Array<TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, methods:Array<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, staticMethods:Array<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, vis:TVisibility):TStructDecl<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
			return {
				fullName: name,
				name: name,
				visibility: vis,
				isValueType: false,
				isDataClass: false,
				isFinal: false,
				typeParams: [],
				superType: null,
				interfaces: ifaces,
				ctor: null,
				fields: fields,
				methods: methods,
				statics: [],
				staticMethods: staticMethods,
				span: s
			};
		};

		// 1. Generic common-protocol array widening (no project-specific class names)
		var fmtTy:TType<SwiftTyExt> = TTyNamed("Formatter", "Formatter", []);
		var alphaTy:TType<SwiftTyExt> = TTyNamed("AlphaImpl", "AlphaImpl", []);
		var betaTy:TType<SwiftTyExt> = TTyNamed("BetaImpl", "BetaImpl", []);
		var alphaCls = mkCls("AlphaImpl", [fmtTy], [], [], [], TVPublic);
		var betaCls = mkCls("BetaImpl", [fmtTy], [], [], [], TVPublic);
		var polyArrLit = CoreAst.mkExpr(EArrayLit([
			CoreAst.mkExpr(ECall(TCTNew("AlphaImpl", []), []), alphaTy, s),
			CoreAst.mkExpr(ECall(TCTNew("BetaImpl", []), []), betaTy, s)
		]), TTyArray(alphaTy, false), s);
		var polyPick = CoreAst.mkExpr(EIndex(CoreAst.mkExpr(EIdent("fmts"), TTyArray(alphaTy, false), s), CoreAst.mkExpr(ELit(TLInt("0", 32, true)), i32Ty, s)), alphaTy, s);
		var polyFn = mkFn("useFormatters", [], TTyScalar(TSVoid), [
			SLocal("fmts", TTyArray(alphaTy, false), TMLet, polyArrLit, s),
			SLocal("first", alphaTy, TMLet, polyPick, s),
			SExpr(CoreAst.mkExpr(EIdent("first"), alphaTy, s), s)
		]);
		var polyOut = SwiftAstPasses.run(mkProg([mkFile("poly.swift", false, [
			DClass(alphaCls),
			DClass(betaCls),
			DFunc(polyFn)
		])]));
		var polyBody = switch (polyOut.files[0].decls[2]) { case DFunc(f): f.body; case _: []; };
		var arrWidened = false;
		var elemWidened = false;
		for (st in polyBody) {
			switch (st) {
				case SLocal("fmts", TTyArray(TTyExt(STExistential("Formatter")), _), _, _, _):
					arrWidened = true;
				case SLocal("first", TTyExt(STExistential("Formatter")), _, _, _):
					elemWidened = true;
				case _:
			}
		}
		assert(arrWidened, "generic common-protocol array literal widens to [any Formatter]");
		assert(elemWidened, "indexing widened polymorphic array yields any Formatter");

		// 2. boxMutatedDictParams: safe local in instance method is boxed; unsafe non-local arg cancels boxing
		var mutDictClosure = CoreAst.mkExpr(ELambda([], TTyScalar(TSVoid), TLBBlock([
			SAssign(CoreAst.mkExpr(EIndex(CoreAst.mkExpr(EIdent("m"), dictTy, s), CoreAst.mkExpr(ELit(TLString("k")), strTy, s)), i32Ty, s), null, CoreAst.mkExpr(ELit(TLInt("1", 32, true)), i32Ty, s), s)
		])), TTyFn([], TTyScalar(TSVoid)), s);
		var safeMutDictFn = mkFn("safeMut", [mkParam("m", dictTy)], TTyScalar(TSVoid), [
			SExpr(mutDictClosure, s)
		]);
		var unsafeMutDictFn = mkFn("unsafeMut", [mkParam("m", dictTy)], TTyScalar(TSVoid), [
			SExpr(mutDictClosure, s)
		]);
		var dictCallerMethod = mkFn("callBoth", [mkParam("outerParam", dictTy)], TTyScalar(TSVoid), [
			SLocal("localMap", dictTy, TMVar, CoreAst.mkExpr(ECall(TCTNew("Dictionary", [strTy, i32Ty]), []), dictTy, s), s),
			STryCatch([
				SExpr(CoreAst.mkExpr(ECall(TCTStaticMethod("DictUtil", "safeMut"), [CoreAst.mkExpr(EIdent("localMap"), dictTy, s)]), TTyScalar(TSVoid), s), s)
			], "err", strTy, [], null, s),
			SExpr(CoreAst.mkExpr(ECall(TCTStaticMethod("DictUtil", "unsafeMut"), [CoreAst.mkExpr(EIdent("outerParam"), dictTy, s)]), TTyScalar(TSVoid), s), s)
		]);
		dictCallerMethod.isStatic = false;
		var dictCls = mkCls("DictUtil", [], [], [dictCallerMethod], [safeMutDictFn, unsafeMutDictFn], TVPublic);
		var dictOut = SwiftAstPasses.run(mkProg([mkFile("dict.swift", false, [DClass(dictCls)])]));
		var outDictCls = switch (dictOut.files[0].decls[0]) { case DClass(c): c; case _: null; };
		var safeParamBoxed = outDictCls != null && switch (outDictCls.staticMethods[0].params[0].ty) {
			case TTyNamed(_, "BoringDictRef", _): true;
			case _: false;
		};
		var unsafeParamNotBoxed = outDictCls != null && switch (outDictCls.staticMethods[1].params[0].ty) {
			case TTyNamed(_, "Dictionary", _): true;
			case _: false;
		};
		var localMapBoxed = false;
		if (outDictCls != null) {
			for (st in outDictCls.methods[0].body) {
				switch (st) {
					case SLocal("localMap", TTyNamed(_, "BoringDictRef", _), _, _, _): localMapBoxed = true;
					case _:
				}
			}
		}
		assert(safeParamBoxed && localMapBoxed, "boxMutatedDictParams boxes safe local passed from instance method inside STryCatch");
		assert(unsafeParamNotBoxed, "boxMutatedDictParams skips boxing when called with non-local parameter");

		// 3. boxLocalArrayClosuresInBlock: unsafe non-local arg skips boxing; safe unique direct local boxes
		var arrMutInner = CoreAst.mkExpr(ELambda([], TTyScalar(TSVoid), TLBBlock([
			SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("xs"), arrIntTy, s), "append"), [CoreAst.mkExpr(ELit(TLInt("1", 32, true)), i32Ty, s)]), TTyScalar(TSVoid), s), s)
		])), TTyFn([], TTyScalar(TSVoid)), s);
		var arrMutBody = [SExpr(arrMutInner, s)];
		var fnArrTy:TType<SwiftTyExt> = TTyFn([{name: "xs", ty: arrIntTy, isOptional: false}], TTyScalar(TSVoid));
		var unsafeClosureFn = mkFn("unsafeArrClosure", [mkParam("ext", arrIntTy)], TTyScalar(TSVoid), [
			SLocal("push", fnArrTy, TMLet, CoreAst.mkExpr(ELambda([mkParam("xs", arrIntTy)], TTyScalar(TSVoid), TLBBlock(arrMutBody)), fnArrTy, s), s),
			SExpr(CoreAst.mkExpr(ECall(TCTClosure(CoreAst.mkExpr(EIdent("push"), fnArrTy, s)), [CoreAst.mkExpr(EIdent("ext"), arrIntTy, s)]), TTyScalar(TSVoid), s), s)
		]);
		var safeClosureFn = mkFn("safeArrClosure", [], TTyScalar(TSVoid), [
			SLocal("buf", arrIntTy, TMVar, CoreAst.mkExpr(EArrayLit([]), arrIntTy, s), s),
			SLocal("push", fnArrTy, TMLet, CoreAst.mkExpr(ELambda([mkParam("xs", arrIntTy)], TTyScalar(TSVoid), TLBBlock(arrMutBody)), fnArrTy, s), s),
			SExpr(CoreAst.mkExpr(ECall(TCTClosure(CoreAst.mkExpr(EIdent("push"), fnArrTy, s)), [CoreAst.mkExpr(EIdent("buf"), arrIntTy, s)]), TTyScalar(TSVoid), s), s)
		]);
		var arrOut = SwiftAstPasses.run(mkProg([mkFile("arr.swift", false, [DFunc(unsafeClosureFn), DFunc(safeClosureFn)])]));
		var unsafeClBody = switch (arrOut.files[0].decls[0]) { case DFunc(f): f.body; case _: []; };
		var safeClBody = switch (arrOut.files[0].decls[1]) { case DFunc(f): f.body; case _: []; };
		var unsafeStayedArray = false;
		for (st in unsafeClBody) {
			switch (st) {
				case SLocal("push", _, _, {kind: ELambda(ps, _, _)}, _):
					unsafeStayedArray = switch (ps[0].ty) { case TTyArray(_, _): true; case _: false; };
				case _:
			}
		}
		var safeGotBoxed = false;
		for (st in safeClBody) {
			switch (st) {
				case SLocal("push", _, _, {kind: ELambda(ps, _, _)}, _):
					safeGotBoxed = switch (ps[0].ty) { case TTyNamed(_, "BoringArrayRef", _): true; case _: false; };
				case _:
			}
		}
		assert(unsafeStayedArray, "boxLocalArrayClosuresInBlock skips boxing when called with outer parameter");
		assert(safeGotBoxed, "boxLocalArrayClosuresInBlock boxes closure param when called only with direct local");

		// 4. collectTestFieldRefsInStmts/Expr isolates localTypes across child scopes
		var mainBoxTy:TType<SwiftTyExt> = TTyNamed("MainBox", "MainBox", []);
		var otherBoxTy:TType<SwiftTyExt> = TTyNamed("OtherBox", "OtherBox", []);
		var mkField = function(name:String):TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
			return {name: name, ty: i32Ty, visibility: TVInternal, mutability: TMVar, isStatic: false, init: null, span: s};
		};
		var mainBoxCls = mkCls("MainBox", [], [mkField("mainField"), mkField("otherField")], [], [], TVPublic);
		var otherBoxCls = mkCls("OtherBox", [], [mkField("otherField")], [], [], TVPublic);
		var testFn = mkFn("testScopeIsolation", [], TTyScalar(TSVoid), [
			SLocal("x", mainBoxTy, TMLet, null, s),
			SIf(CoreAst.mkExpr(ELit(TLBool(true)), boolTy, s), [
				SLocal("x", otherBoxTy, TMLet, null, s),
				SExpr(CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("x"), null, s), "otherField"), i32Ty, s), s)
			], [
				SExpr(CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("x"), null, s), "mainField"), i32Ty, s), s)
			], s)
		]);
		var scopeOut = SwiftAstPasses.run(mkProg([
			mkFile("models.swift", false, [DClass(mainBoxCls), DClass(otherBoxCls)]),
			mkFile("models_test.swift", true, [DFunc(testFn)])
		]));
		var outMainBox = switch (scopeOut.files[0].decls[0]) { case DClass(c): c; case _: null; };
		assert(outMainBox != null && outMainBox.fields[0].visibility == TVPublic, "MainBox.mainField promoted from sibling branch");
		assert(outMainBox != null && outMainBox.fields[1].visibility == TVInternal, "MainBox.otherField NOT polluted by shadowing child branch");

		// 5. writebackDictLoop keeps writeback inside loop when early SReturn is present
		var wbDictTy = TTyNamed("Dictionary", "Dictionary", [strTy, arrIntTy]);
		var wbParam = mkParam("counts", wbDictTy);
		wbParam.isMutable = true;
		var wbFn = mkFn("loopEarlyReturn", [wbParam], TTyScalar(TSVoid), [
			SLocal("c", arrIntTy, TMVar, CoreAst.mkExpr(EIndex(CoreAst.mkExpr(EIdent("counts"), wbDictTy, s), CoreAst.mkExpr(ELit(TLString("a")), strTy, s)), arrIntTy, s), s),
			SForRange("i", CoreAst.mkExpr(ELit(TLInt("0", 32, true)), i32Ty, s), CoreAst.mkExpr(ELit(TLInt("3", 32, true)), i32Ty, s), false, [
				SExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("c"), arrIntTy, s), "append"), [CoreAst.mkExpr(ELit(TLInt("9", 32, true)), i32Ty, s)]), TTyScalar(TSVoid), s), s),
				SReturn(null, s)
			], s)
		]);
		var wbCls = mkCls("WbHost", [], [], [], [wbFn], TVPublic);
		var wbOut = SwiftAstPasses.run(mkProg([mkFile("wb.swift", false, [DClass(wbCls)])]));
		var wbBody = switch (wbOut.files[0].decls[0]) { case DClass(c): c.staticMethods[0].body; case _: []; };
		var hasWbAfterLoop = wbBody.length >= 3 && switch (wbBody[2]) {
			case SAssign({kind: EIndex(_, _)}, _, _, _): true;
			case _: false;
		};
		var hasWbInsideLoop = switch (wbBody[1]) {
			case SForRange(_, _, _, _, inner, _):
				var found = false;
				for (ist in inner) {
					switch (ist) {
						case SAssign({kind: EIndex(_, _)}, _, _, _): found = true;
						case _:
					}
				}
				found;
			case _: false;
		};
		assert(!hasWbAfterLoop && hasWbInsideLoop, "writebackDictLoop retains in-loop writeback when body has early return");

		// 6. transformBlock skips emitting duplicate SLocal when existing != null && outInit == null
		var dupFn = mkFn("dupLocal", [], i32Ty, [
			SLocal("dup", i32Ty, TMVar, CoreAst.mkExpr(ELit(TLInt("5", 32, true)), i32Ty, s), s),
			SLocal("dup", i32Ty, TMVar, null, s),
			SReturn(CoreAst.mkExpr(EIdent("dup"), i32Ty, s), s)
		]);
		var dupOut = SwiftAstPasses.run(mkProg([mkFile("dup.swift", false, [DFunc(dupFn)])]));
		var dupBody = switch (dupOut.files[0].decls[0]) { case DFunc(f): f.body; case _: []; };
		var dupCount = 0;
		for (st in dupBody) {
			switch (st) {
				case SLocal("dup", _, _, _, _): dupCount = dupCount + 1;
				case _:
			}
		}
		assert(dupCount == 1, "transformBlock does not emit duplicate SLocal when existing != null && outInit == null");

		// 7. Public typedef aliasing a private type downgrades to TVInternal
		var privCtx:brbr.targets.swift.lower.SwiftLowerControlAndDecl.SwiftLowerCtx = {
			lowerType: function(t:IrType):TType<SwiftTyExt> {
				return switch (t) {
					case TClass(n, _): CoreAst.namedType(n, n, []);
					case _: CoreAst.int32Type();
				};
			},
			lowerExpr: function(_):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
				return CoreAst.mkExpr(ELit(TLInt("0", 32, true)), i32Ty, s);
			},
			ownership: null,
			isPrivateType: function(name:String):Bool { return name == "RawSourceSet"; }
		};
		var aliasDecl = brbr.targets.swift.lower.SwiftLowerControlAndDecl.lowerTypedef({
			typeId: 999,
			fullName: "pkg.SourceSet",
			name: "SourceSet",
			pack: ["pkg"],
			declOrder: 0,
			meta: [],
			metaFlags: 0,
			typeParams: [],
			target: TClass("RawSourceSet", []),
			span: s
		}, privCtx);
		var aliasVis = switch (aliasDecl) {
			case DTypeAlias(_, v, _, _, _): v;
			case _: null;
		};
		assert(aliasVis == TVInternal, "public typealias referencing private type downgrades to internal");

		// 8. Record literal typed by a DTypeAlias reorders fields to match the target class initializer order
		var rawFieldA:TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
			name: "extendsSets",
			visibility: TVPublic,
			isStatic: false,
			mutability: TMVar,
			ty: TTyArray(strTy, false),
			init: null,
			span: s
		};
		var rawFieldB:TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
			name: "packages",
			visibility: TVPublic,
			isStatic: false,
			mutability: TMVar,
			ty: TTyArray(strTy, false),
			init: null,
			span: s
		};
		var rawCls:TStructDecl<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
			fullName: "pkg.RawAliasTarget",
			name: "RawAliasTarget",
			visibility: TVInternal,
			typeParams: [],
			fields: [rawFieldA, rawFieldB],
			statics: [],
			ctor: null,
			methods: [],
			staticMethods: [],
			superType: null,
			interfaces: [],
			isValueType: false,
			isDataClass: false,
			isFinal: true,
			span: s
		};
		var dictTy:TType<SwiftTyExt> = TTyNamed("Dictionary", "Dictionary", [strTy, TTyArray(strTy, false)]);
		var dictParam:TParam<SwiftTyExt> = {name: "m", label: null, ty: dictTy, isMutable: false, isOptional: false, isInout: false, span: s};
		var keyParam:TParam<SwiftTyExt> = {name: "k", label: null, ty: strTy, isMutable: false, isOptional: false, isInout: false, span: s};
		var aliasRetTy:TType<SwiftTyExt> = TTyNamed("pkg.PublicAliasTarget", "PublicAliasTarget", []);
		var aliasRecordExpr = CoreAst.mkExpr(ERecordLit("PublicAliasTarget", [
			{name: "packages", value: CoreAst.mkExpr(EArrayLit([]), TTyArray(strTy, false), s)},
			{name: "extendsSets", value: CoreAst.mkExpr(EArrayLit([]), TTyArray(strTy, false), s)}
		]), aliasRetTy, s);
		var dictCondExpr = CoreAst.mkExpr(ECond(
			CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("m"), dictTy, s), "exists"), [
				CoreAst.mkExpr(EIdent("k"), strTy, s)
			]), CoreAst.boolType(), s),
			CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("m"), dictTy, s), "get"), [
				CoreAst.mkExpr(EIdent("k"), strTy, s)
			]), TTyArray(strTy, false), s),
			CoreAst.mkExpr(EArrayLit([]), TTyArray(strTy, false), s)
		), TTyArray(strTy, false), s);
		var regProg:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
			files: [{
				moduleName: "pkg.RegTest",
				outputPath: "pkg/RegTest.swift",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [
					DClass(rawCls),
					DTypeAlias("PublicAliasTarget", TVInternal, [], TTyNamed("RawAliasTarget", "RawAliasTarget", []), s),
					DFunc({
						name: "makeAlias",
						visibility: TVPublic,
						isStatic: true,
						isAsync: false,
						isOverride: false,
						typeParams: [],
						params: [],
						retType: aliasRetTy,
						body: [SReturn(aliasRecordExpr, s)],
						span: s
					}),
					DFunc({
						name: "lookupDict",
						visibility: TVPublic,
						isStatic: true,
						isAsync: false,
						isOverride: false,
						typeParams: [],
						params: [dictParam, keyParam],
						retType: TTyArray(strTy, false),
						body: [SReturn(dictCondExpr, s)],
						span: s
					})
				]
			}],
			target: TTSwift,
			entryPoint: null,
			testEntries: [],
			externBindings: [],
			packageDeps: [],
			accessGrants: []
		};
		regProg = brbr.targets.swift.passes.SwiftAstPasses.run(regProg);
		var regPrinted = brbr.targets.swift.ast.SwiftPrinterDecl.printFile(regProg.files[0]);
		assert(regPrinted.indexOf("PublicAliasTarget(extendsSets: [], packages: [])") >= 0, "alias-typed record literal reorders fields to target class order");
		assert(regPrinted.indexOf("m.exists(k) ? m.get(k)! : []") >= 0, "Dictionary.exists ternary unwraps Dictionary.get");

		// 9. Method call on a narrowed optional array never emits a trailing force-unwrap on the method name
		var optArrTy:TType<SwiftTyExt> = TTyNullable(TTyArray(i32Ty, false));
		var sliceFnTy:TType<SwiftTyExt> = TTyNullable(TTyFn([
			{name: "from", ty: i32Ty, isOptional: false},
			{name: "to", ty: i32Ty, isOptional: false}
		], TTyArray(i32Ty, false)));
		var sliceField = CoreAst.mkExpr(
			EField(CoreAst.mkExpr(EExt(SEForceUnwrap(CoreAst.mkExpr(EIdent("values"), optArrTy, s))), TTyArray(i32Ty, false), s), "slice"),
			sliceFnTy,
			s
		);
		var sliceCall = CoreAst.mkExpr(
			ECall(TCTClosure(sliceField), [
				CoreAst.mkExpr(ELit(TLInt("0", 32, true)), i32Ty, s),
				CoreAst.mkExpr(ELit(TLInt("2", 32, true)), i32Ty, s)
			]),
			TTyArray(i32Ty, false),
			s
		);
		var slicePrinted = brbr.targets.swift.ast.SwiftPrinterExpr.printRootExpr(sliceCall);
		assert(slicePrinted == "values!.slice(0, 2)", "array method call omits trailing force-unwrap on method name, got: " + slicePrinted);

		// 10. Cross-module canonical struct typedef downgrades public typealias referencing private canonical struct
		var crossModFiles:Array<TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = [
			{
				moduleName: "driver.Config",
				outputPath: "driver/Config.swift",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [
					DClass({
						name: "RawSourceSet",
						fullName: "driver.RawSourceSet",
						visibility: TVInternal,
						isValueType: false,
						isDataClass: false,
						isFinal: true,
						typeParams: [],
						superType: null,
						interfaces: [],
						fields: [],
						statics: [],
						ctor: null,
						methods: [],
						staticMethods: [],
						span: s
					})
				]
			},
			{
				moduleName: "driver.SourceSet",
				outputPath: "driver/SourceSet.swift",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [
					DTypeAlias("SourceSet", TVPublic, [], CoreAst.namedType("RawSourceSet", "RawSourceSet", []), s)
				]
			},
			{
				moduleName: "driver.Project",
				outputPath: "driver/Project.swift",
				isTest: false,
				headerComments: [],
				imports: [],
				requiredHelpers: [],
				decls: [
					DClass({
						fullName: "driver.Project",
						name: "Project",
						visibility: TVPublic,
						isValueType: false,
						isDataClass: false,
						isFinal: true,
						typeParams: [],
						superType: null,
						interfaces: [],
						fields: [
							{
								name: "sourceSets",
								ty: TTyArray(CoreAst.namedType("SourceSet", "SourceSet", []), false),
								visibility: TVPublic,
								mutability: TMVar,
								isStatic: false,
								init: null,
								span: s
							}
						],
						statics: [],
						ctor: {
							name: "init",
							visibility: TVPublic,
							typeParams: [],
							params: [
								{
									name: "sourceSets",
									label: null,
									ty: TTyArray(CoreAst.namedType("SourceSet", "SourceSet", []), false),
									isMutable: false,
									isOptional: false,
									isInout: false,
									span: s
								}
							],
							retType: CoreAst.voidType(),
							body: [],
							isStatic: false,
							isAsync: false,
							isOverride: false,
							span: s
						},
						methods: [
							{
								name: "getSets",
								visibility: TVPublic,
								typeParams: [],
								params: [],
								retType: TTyArray(CoreAst.namedType("SourceSet", "SourceSet", []), false),
								body: [],
								isStatic: false,
								isAsync: false,
								isOverride: false,
								span: s
							}
						],
						staticMethods: [
							{
								name: "parseSourceSets",
								visibility: TVPublic,
								typeParams: [],
								params: [],
								retType: TTyArray(CoreAst.namedType("SourceSet", "SourceSet", []), false),
								body: [],
								isStatic: true,
								isAsync: false,
								isOverride: false,
								span: s
							}
						],
						span: s
					})
				]
			}
		];
		brbr.targets.swift.lower.SwiftLowerControlAndDecl.downgradeCrossModulePrivateTypeAliases(crossModFiles);
		var crossAliasVis = switch (crossModFiles[1].decls[0]) {
			case DTypeAlias(_, v, _, _, _): v;
			case _: null;
		};
		assert(crossAliasVis == TVInternal, "cross-module public typealias referencing internal class downgrades to internal");
		switch (crossModFiles[2].decls[0]) {
			case DClass(proj):
				assert(proj.visibility == TVPublic, "Project class itself stays public");
				assert(proj.fields[0].visibility == TVInternal, "public field using downgraded alias becomes internal");
				assert(proj.ctor != null && proj.ctor.visibility == TVInternal, "public init using downgraded alias becomes internal");
				assert(proj.methods[0].visibility == TVInternal, "public method using downgraded alias becomes internal");
				assert(proj.staticMethods[0].visibility == TVInternal, "public static method using downgraded alias becomes internal");
			case _:
				assert(false, "expected DClass for Project");
		}
		// Verify split-package emitProgram does not re-promote downgraded members back to public.
		var rawStructFields:Array<bir.IrTypes.IrAnonField> = [{name: "name", ty: TString, isOptional: false, isFinal: false}];
		var rawTypedef:bir.IrAst.IrTypedefDecl = {
			typeId: 1001,
			pack: ["driver"],
			fullName: "driver.RawSourceSet",
			name: "RawSourceSet",
			typeParams: [],
			target: TAnon(null, rawStructFields),
			metaFlags: bir.IrTypes.DeclMetaFlags.PRIVATE,
			meta: [],
			declOrder: 0,
			span: s
		};
		var publicAliasDef:bir.IrAst.IrTypedefDecl = {
			typeId: 1002,
			pack: ["driver"],
			fullName: "driver.SourceSet",
			name: "SourceSet",
			typeParams: [],
			target: TAnon(null, rawStructFields),
			metaFlags: 0,
			meta: [],
			declOrder: 0,
			span: s
		};
		var sourceSetArrTy:IrType = TClass("Array", [TTypedef(0, "driver.SourceSet", [], TAnon(null, rawStructFields))]);
		var projCls = mkClass("driver.Project", "Project", [
			SwiftBackendTests.mkField("sourceSets", sourceSetArrTy, IFKVar(false, false), false, true)
		], [
			SwiftBackendTests.mkField("getSets", TFn([], sourceSetArrTy), IFKMethod({
				args: [],
				retTy: sourceSetArrTy,
				body: mkExpr(EReturn(mkExpr(EArrayDecl([]), sourceSetArrTy)), sourceSetArrTy),
				span: s
			}), true, true)
		]);
		projCls.ctor = SwiftBackendTests.mkField("new", TFn([{name: "sets", ty: sourceSetArrTy, isOptional: false}], TVoid), IFKMethod({
			args: [mkVar(1, "sets", sourceSetArrTy)],
			retTy: TVoid,
			body: mkExpr(EBlock([]), TVoid),
			span: s
		}), false, true);
		var testCls = mkClass("driver.DriverTests", "DriverTests", [], []);
		var splitProg = mkProgram([
			mkMod("driver.Config", [IDTypedef(rawTypedef)]),
			mkMod("driver.SourceSet", [IDTypedef(publicAliasDef)]),
			mkMod("driver.Project", [IDClass(projCls)]),
			mkMod("driver.DriverTests", [IDClass(testCls)])
		]);
		var splitEmitted = SwiftAstPipeline.emitProgram(splitProg, null, "Codec", function(m:String):Bool {
			return m == "driver.DriverTests";
		});
		var splitConfig = findFile(splitEmitted, "driver/Config.swift");
		var splitSourceSet = findFile(splitEmitted, "driver/SourceSet.swift");
		var splitProject = findFile(splitEmitted, "driver/Project.swift");
		assert(splitConfig != null && contains(splitConfig, "public struct RawSourceSet"), "split-package promotes RawSourceSet referenced by public SourceSet alias");
		assert(splitSourceSet != null && contains(splitSourceSet, "public typealias SourceSet = RawSourceSet"), "split-package SourceSet alias stays public");
		assert(splitProject != null && contains(splitProject, "public final class Project"), "split-package Project class stays public");
		assert(splitProject != null && contains(splitProject, "public var sourceSets: [SourceSet]"), "split-package promotion keeps sourceSets public");
		assert(splitProject != null && contains(splitProject, "public init("), "split-package promotion keeps Project.init public");
		assert(splitProject != null && contains(splitProject, "public static func getSets()"), "split-package promotion keeps getSets public");

		// Verify Map<String, V>.keys() and .get(key) lower to Dictionary .keys.sorted() and [key].
		var mapDefValTy:IrType = TEnum("driver.DefineValue", []);
		var mapTy:IrType = TClass("Map", [TString, mapDefValTy]);
		var mapIterTy:IrType = TClass("Iterator", [TString]);
		var mapParamVar = mkVar(77, "defines", mapTy);
		var mapRecvExpr = mkExpr(ELocal(mapParamVar), mapTy);
		var mapKeyVar = mkVar(78, "key", TString);
		var mapKeysCall = mkExpr(ECall(mkExpr(EField(mapRecvExpr, "keys", false), TFn([], mapIterTy)), []), mapIterTy);
		var mapGetCall = mkExpr(ECall(mkExpr(EField(mapRecvExpr, "get", false), TFn([{name: "k", ty: TString, isOptional: false}], TNull(mapDefValTy))), [mkExpr(ELocal(mapKeyVar), TString)]), TNull(mapDefValTy));
		var mapHelperCls = mkClass("driver.MapHelper", "MapHelper", [], [
			SwiftBackendTests.mkField("lookup", TFn([
				{name: "defines", ty: mapTy, isOptional: false},
				{name: "key", ty: TString, isOptional: false}
			], TNull(mapDefValTy)), IFKMethod({
				args: [mapParamVar, mapKeyVar],
				retTy: TNull(mapDefValTy),
				body: mkExpr(EBlock([
					mkExpr(EVar(mkVar(79, "ks", mapIterTy), mapKeysCall), TVoid),
					mkExpr(EReturn(mapGetCall), TNull(mapDefValTy))
				]), TNull(mapDefValTy)),
				span: s
			}), true, true)
		]);
		var mapProg = mkProgram([mkMod("driver.MapHelper", [IDClass(mapHelperCls)])]);
		var mapEmitted = SwiftAstPipeline.emitProgram(mapProg, null, "Codec", null);
		var mapCode = findFile(mapEmitted, "driver/MapHelper.swift");
		assert(mapCode != null && contains(mapCode, "defines.keys.sorted()"), "Map.keys() lowers to Dictionary.keys.sorted()");
		assert(mapCode != null && contains(mapCode, "defines[key]"), "Map.get(key) lowers to Dictionary subscript");
		assert(mapCode != null && !contains(mapCode, "defines.keys()"), "Map.keys() does not emit invalid Dictionary.Keys call");
		var runtimeSrc = SwiftRuntime.arraySource();
		assert(contains(runtimeSrc, "public func boringToString<K, V>(_ value: [K: V]) -> String { return \"{}\" }"), "SwiftRuntime formats Dictionary deterministically as {}");
		assert(contains(runtimeSrc, "public func boringToString<K, V>(_ value: [K: V]?) -> String { return value == nil ? \"null\" : \"{}\" }"), "SwiftRuntime formats optional Dictionary deterministically");
		assert(contains(runtimeSrc, "if mirror.displayStyle == .dictionary {\n    return \"{}\"\n  }"), "SwiftRuntime formats boxed Dictionary deterministically as {}");
		var helpers = SwiftAstPipeline.emitTastHelpers(mkProgram([]));
		assert(contains(helpers, "public struct BoringStringBuf: Equatable, CustomStringConvertible"), "TastHelpers emits BoringStringBuf UTF-16 buffer");
		assert(contains(helpers, "public func boringStringBufAddChar(_ buf: inout BoringStringBuf, _ code: Int32)"), "boringStringBufAddChar buffers raw UTF-16 code units");
		assert(contains(helpers, "public func boringFromCharCode(_ code: Double) -> String"), "TastHelpers emits boringFromCharCode Double overload");
		assert(contains(runtimeSrc, "public func boringStringBufAddSub(_ buf: inout BoringStringBuf,"), "SwiftRuntime boringStringBufAddSub accepts BoringStringBuf");
		assert(contains(SwiftRuntime.SOURCE, "guard index >= 0 && index < Int32(s.count) else { return -1 }"), "unitCodePoint guards out-of-bounds index");
		assert(contains(runtimeSrc, "let ta = String(describing: type(of: a))"), "boringSortedCompareAny orders incomparable types by type name");
	}

	static function testSwiftNilIdentRangeSwitchTry():Void {
		var s:IrSpan = {fileIdx: 0, start: 0, end: 1, line: 1, col: 1};
		var intTy = IrType.TInt(32);
		var nullIntTy = IrType.TNull(intTy);
		var p = mkVar(1, "p", intTy);
		var pRef = mkExpr(ELocal(p), nullIntTy);
		var nullLit = mkExpr(EConst(ICNull), nullIntTy);
		var startExpr = mkExpr(EIf(
			mkExpr(EBinOp(BONotEq, pRef, nullLit), IrType.TBool),
			mkExpr(EConst(ICInt(1)), intTy),
			mkExpr(EConst(ICInt(0)), intTy)
		), intTy);
		var endExpr = mkExpr(EConst(ICInt(3)), intTy);
		var iterVar = mkVar(2, "i", intTy);
		var cls = mkClass("driver.NilRangeHelper", "NilRangeHelper", [], [
			SwiftBackendTests.mkField("checkRange", TFn([{name: "p", ty: intTy, isOptional: false}], intTy), IFKMethod({
				args: [p],
				retTy: intTy,
				body: mkExpr(EBlock([
					mkExpr(ERangeFor(iterVar, startExpr, endExpr, mkExpr(EBlock([]), IrType.TVoid)), IrType.TVoid),
					mkExpr(EReturn(mkExpr(EConst(ICInt(0)), intTy)), intTy)
				]), intTy),
				span: s
			}), true, true)
		]);
		var prog = mkProgram([mkMod("driver.NilRangeHelper", [IDClass(cls)])]);
		var emitted = SwiftAstPipeline.emitProgram(prog, null, "Codec", null);
		var code = findFile(emitted, "driver/NilRangeHelper.swift");
		assert(code != null && contains(code, "func checkRange("), "emits checkRange Swift function");
		assert(code != null && contains(code, "!= nil"), "preserves nil check in range start expression");
		assert(contains(SwiftRuntime.USTRING_PRELUDE, "public static func fromCodePointUnchecked(_ code: Int32) -> String"), "Swift UString separates unchecked fromCodePointUnchecked overload");
		var helperCheck = SwiftAstPipeline.emitTastHelpers(prog);
		assert(contains(helperCheck, "public func boringEprintln("), "Swift runtime helpers define boringEprintln");
		assert(contains(helperCheck, "public func boringResultIsOk<T, E>("), "Swift runtime helpers define boringResultIsOk");
		assert(contains(helperCheck, "public func boringResultIsErr<T, E>("), "Swift runtime helpers define boringResultIsErr");
		assert(contains(helperCheck, "public func boringEnvGet(_ key: String) -> String?"), "Swift runtime helpers define boringEnvGet");
		assert(contains(helperCheck, "public func boringEnvSet(_ key: String, _ value: String)"), "Swift runtime helpers define boringEnvSet");
		assert(contains(helperCheck, "public func boringEnvRemove(_ key: String)"), "Swift runtime helpers define boringEnvRemove");
	}

	static function testSwiftCompositeIdentRangeAndAuditFixes():Void {
		// 1. Composite raw EIdent (e.g. chars[Int(i)]) keeps range loop var name and avoids emitting `_`.
		var intTy = CoreAst.int32Type();
		var rangeStmt:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = SForRange(
			"i",
			CoreAst.mkExpr(ELit(TLInt("0", 32, true)), intTy, null),
			CoreAst.mkExpr(ELit(TLInt("3", 32, true)), intTy, null),
			false,
			[SExpr(CoreAst.mkExpr(EIdent("chars[Int(i)]"), intTy, null), null)],
			null
		);
		var w = new brbr.printer.SourceWriter();
		brbr.targets.swift.ast.SwiftPrinterStmt.printStmts(w, [rangeStmt]);
		var loopOut = w.finish();
		assert(contains(loopOut, "for i: Int32 in boringRange("), "composite EIdent preserves loop var i: " + loopOut);
		assert(!contains(loopOut, "for _: Int32"), "composite EIdent must not discard loop var as _: " + loopOut);

		// 2. HashMap.keys() with non-Comparable key type emits Array(keys) without calling .sorted().
		var s:IrSpan = {fileIdx: 0, start: 0, end: 1, line: 1, col: 1};
		var keyCls = mkClass("driver.OpaqueKey", "OpaqueKey", [], []);
		var mapTy = IrType.TClass("std.HashMap", [IrType.TClass("driver.OpaqueKey", []), IrType.TInt(32)]);
		var mapParam = mkVar(1, "m", mapTy);
		var mapKeysCls = mkClass("driver.OpaqueMapHelper", "OpaqueMapHelper", [], [
			SwiftBackendTests.mkField("getKeys", TFn([{name: "m", ty: mapTy, isOptional: false}], IrType.TClass("Array", [IrType.TClass("driver.OpaqueKey", [])])), IFKMethod({
				args: [mapParam],
				retTy: IrType.TClass("Array", [IrType.TClass("driver.OpaqueKey", [])]),
				body: mkExpr(EBlock([
					mkExpr(EReturn(mkExpr(ECall(
						mkExpr(EField(mkExpr(ELocal(mapParam), mapTy), "keys", false), TFn([], IrType.TClass("Array", [IrType.TClass("driver.OpaqueKey", [])]))),
						[]
					), IrType.TClass("Array", [IrType.TClass("driver.OpaqueKey", [])]))), IrType.TClass("Array", [IrType.TClass("driver.OpaqueKey", [])]))
				]), IrType.TClass("Array", [IrType.TClass("driver.OpaqueKey", [])])),
				span: s
			}), true, true)
		]);
		var opProg = mkProgram([mkMod("driver.OpaqueKey", [IDClass(keyCls)]), mkMod("driver.OpaqueMapHelper", [IDClass(mapKeysCls)])]);
		var opEmitted = SwiftAstPipeline.emitProgram(opProg, null, "Codec", null);
		var opCode = findFile(opEmitted, "driver/OpaqueMapHelper.swift");
		assert(opCode != null && contains(opCode, "Array(m.keys)"), "non-Comparable HashMap.keys() emits Array(m.keys): " + Std.string(opCode));
		assert(opCode != null && !contains(opCode, "m.keys.sorted()"), "non-Comparable HashMap.keys() must not emit .sorted(): " + Std.string(opCode));

		// 3. Sorted comparable hash(into:) delegates to boringHashSortedValue for NaN/-0.0 and nested consistency.
		var rtSrc = SwiftRuntime.arraySource();
		assert(contains(rtSrc, "public func boringHashSortedValue(_ value: Any, into hasher: inout Hasher)"), "SwiftRuntime defines boringHashSortedValue");
		assert(contains(rtSrc, "if x.isNaN { hasher.combine(UInt8(1)) } else { hasher.combine(UInt8(0)); hasher.combine(x == 0.0 ? 0.0 : x) }"), "boringHashSortedValue canonicalizes Double NaN and -0.0");
		assert(contains(rtSrc, "if x.isNaN { hasher.combine(UInt8(1)) } else { hasher.combine(UInt8(0)); hasher.combine(x == 0.0 ? Float(0.0) : x) }"), "boringHashSortedValue canonicalizes Float NaN and -0.0");
		var pipelineSrc = SwiftAstPipeline.emitBeepRuntimeSource(true);
		assert(contains(pipelineSrc, "public func boringHashSortedValue(_ value: Any, into hasher: inout Hasher)"), "SwiftAstPipeline standalone prelude defines boringHashSortedValue");
		var declW = new brbr.printer.SourceWriter();
		brbr.targets.swift.ast.SwiftPrinterDecl.printStruct(declW, {
			name: "HashKeyProbe",
			fullName: "HashKeyProbe",
			isValueType: false,
			isFinal: true,
			isDataClass: true,
			visibility: TVPublic,
			typeParams: [],
			superType: null,
			interfaces: [],
			fields: [{name: "score", ty: TTyFloat(64, FRValue), isStatic: false, mutability: TMFinal, init: null, visibility: TVPublic, span: null}],
			statics: [],
			methods: [],
			staticMethods: [],
			ctor: null,
			span: null
		});
		var declOut = declW.finish();
		assert(contains(declOut, "boringHashSortedValue(self.score, into: &hasher)"), "addSortedComparable hash(into:) uses boringHashSortedValue: " + declOut);
	}
}
