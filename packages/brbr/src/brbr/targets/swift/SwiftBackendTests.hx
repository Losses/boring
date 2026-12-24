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
		assert(mainMod != null && contains(mainMod, "public class Main"), "emitProgram emits app/Main.swift via TAST");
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
}
