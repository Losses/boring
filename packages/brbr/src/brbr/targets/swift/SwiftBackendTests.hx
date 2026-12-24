package brbr.targets.swift;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrCatch;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrClassKind;
import bir.IrAst.IrConst;
import bir.IrAst.IrEnumCtor;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrFunc;
import bir.IrAst.IrObjectField;
import bir.IrAst.IrSpan;
import bir.IrAst.IrSwitchCase;
import bir.IrAst.IrTypedefDecl;
import bir.IrAst.IrUnOp;
import bir.IrAst.IrVar;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrQueries;
import bir.IrTypes.CapFlags;
import bir.IrTypes.CastKind;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrType;
import bir.IrTypes.ReprRole;
import bir.IrTypes.UseMode;
import brbr.host.HostIo;
import brbr.ir.IrView;
import brbr.passes.CommonPasses;
import brbr.pipeline.CompileContext;
import brbr.pipeline.EmitSink;
import brbr.pipeline.Pipeline;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.swift.SwiftArrayBoundary.SwiftArrayOptionality;
import brbr.targets.swift.SwiftArrayBoundary.SwiftArrayPresenceFact;
import brbr.targets.swift.ast.SwiftExt;
import brbr.targets.swift.ast.SwiftPrinterDecl;
import brbr.targets.swift.lower.SwiftAstPipeline;
import brbr.targets.swift.passes.SwiftAstPasses;

/**
 * Comprehensive unit and end-to-end test suite for the pure Boring Swift
 * backend (`SwiftNameEscape`, `SwiftType`, `SwiftDecl`, `SwiftExpr`,
 * `SwiftCoerce`, `SwiftArrayBoundary`, `IrQueries` cast classification, and
 * `SwiftCompiler.backend()`).
 */
class SwiftBackendTests {
	static var passed:Int = 0;
	static var failed:Int = 0;

	static function readPassed():Int {
		return passed;
	}

	static function readFailed():Int {
		return failed;
	}


	public static function main():Void {
		testNameEscape();
		testTypes();
		testIrQueriesCastClassification();
		testArrayBoundaryAndCoerce();
		testExprLiteralsAndEscaping();
		testExprOperatorsAndConversions();
		testExprControlFlowAndSwitch();
		testExprFallibilityAndTryCatch();
		testExprArraysObjectsAndClosures();
		testExprHostEdgesAndStd();
		testSwiftCompilerBackendE2E();
		testSwiftCompilerDemandDrivenRuntime();
		testSwiftCompilerInoutAndThrows();
		testSwiftQCFixes();
		testSwiftCoercionAndEdgeCases();
		testValueTypeAbstractLowering();
		testThrowingResultClosureHeaderUnwrapping();
		testSuperConstructorInitCall();
		testExplicitGenericArrayAllocation();
		testPrivateReturnTypeVisibility();
		testLocalThrowingClosureCallMarkedTry();
		testDataClassReadOnlyArrayEquatableHashable();
		testSortedMapAndSetRuntimeBuilders();
		testProtocolAnyObjectAndTypeEnumHelpers();
		testUStringFaultEnumSynthesizesInvalidCodePoint();
		testLayoutConstraintsInitEmitsDefaults();
		testBytesSetTracksLocalMutationAsVar();
		testNonOptionalReturnTernaryFatalErrorTyped();
		testStringBackedEnumConformsToCustomStringConvertible();
		testNullCheckedSortedMapGetLocalStaysOptional();
		testNullableArgToDefaultParamCoalesces();
		testOptionalBlockIifeReturnPreservesOptionality();
		testOptionalSortedMapTableFieldAssignmentCoalesces();
		testClassWithToStringConformsToCustomStringConvertible();
		testStringSplitEmptySeparatorSplitsUtf16Units();
		testSortedMapBuilderWithDataClassKeyPassesRecordComparator();
		testOptionalSwitchIifeReturnPreservesOptionality();
		testInt32ArithmeticUsesWrappingOperators();
		testMathMinMaxUseNaNPropagatingHelpers();
		testStdStringFormatsSpecialFloatsWithHaxeNames();
		testCollectionTypesConformToCustomStringConvertibleAndUtf16Join();
		testExpectErrAndEqualsFloat();
		testNarrowedResultOkReturn();
		testSwiftAstPipeline();

		HostIo.printLine("SwiftBackendTests: " + Std.string(passed) + " passed, " + Std.string(failed) + " failed");
		if (failed > 0) {
			#if sys
			Sys.exit(1);
			#else
			throw "SwiftBackendTests failed: " + Std.string(failed);
			#end
		}
	}

	static function assert(cond:Bool, label:String):Void {
		if (cond) {
			passed = readPassed() + 1;
		} else {
			failed = readFailed() + 1;
			HostIo.printLine("FAIL: " + label);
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

	static function mkClass(fullName:String, name:String, fields:Array<IrField>, statics:Array<IrField>, ?ctor:IrField, ?superClass:IrType):IrClassDecl {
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
			ctor: ctor,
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

	static function mkEnv(?modules:Array<IrModule>):{view:IrView, ctx:CompileContext, imports:SwiftImports, types:SwiftType, expr:SwiftExpr} {
		var mods = modules != null ? modules : [];
		var prog = mkProgram(mods);
		var view = new IrView(prog);
		var ctx = mkCtx();
		var imports = new SwiftImports("app.Main", ctx);
		var types = new SwiftType(imports, view, ctx);
		var se = new SwiftExpr(imports, types, view, ctx);
		return {view: view, ctx: ctx, imports: imports, types: types, expr: se};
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
	// 2. SwiftType
	// ------------------------------------------------------------------
	static function testTypes():Void {
		var env = mkEnv();
		assert(env.types.of(TVoid) == "Void", "TVoid -> Void");
		assert(env.types.of(TBool) == "Bool", "TBool -> Bool");
		assert(env.types.of(TInt(32)) == "Int32", "TInt(32) -> Int32");
		assert(env.types.of(TFloat(FRNone)) == "Double", "TFloat(FRNone) -> Double");
		assert(env.types.of(TString) == "[UInt16]", "TString -> [UInt16]");
		assert(env.types.of(TNull(TInt(32))) == "Int32?", "TNull(Int) -> Int32?");
		assert(env.types.of(TClass("Array", [TString])) == "BoringArray<[UInt16]>", "Array<String> -> BoringArray<[UInt16]>");
		assert(contains(env.types.of(TEnum("std.Result.Result", [TInt(32), TString])), "Result"), "std.Result -> Result");
	}

	// ------------------------------------------------------------------
	// 3. IrQueries cast classification (replacing all 4 legacy unify sites)
	// ------------------------------------------------------------------
	static function testIrQueriesCastClassification():Void {
		var baseCls = mkClass("app.Animal", "Animal", [], []);
		var subCls = mkClass("app.Dog", "Dog", [], [], null, TClass("app.Animal", []));
		var mod = mkMod("app.Animal", [IDClass(baseCls), IDClass(subCls)]);
		var env = mkEnv([mod]);
		var sym = env.view.symtab;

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
	// 4. SwiftArrayBoundary & SwiftCoerce
	// ------------------------------------------------------------------
	static function testArrayBoundaryAndCoerce():Void {
		var env = mkEnv();
		var sym = env.view.symtab;
		var mutArr = TClass("Array", [TInt(32)]);
		var roArr = TClass("std.ReadOnlyArray", [TInt(32)]);
		assert(SwiftArrayBoundary.isMutableArray(mutArr, sym), "isMutableArray detects Array<Int>");
		assert(SwiftArrayBoundary.isReadOnlyArray(roArr, sym), "isReadOnlyArray detects ReadOnlyArray<Int>");
		assert(SwiftArrayBoundary.isBoundary(mutArr, roArr, sym), "Array -> ReadOnlyArray is a boundary");

		var castNode = mkExpr(ECast(mkExpr(ELocal(mkVar(1, "xs", mutArr)), mutArr), roArr, CKArrayBoundary), roArr);
		var rendered = env.expr.rawExpression(castNode);
		assert(contains(rendered, "ReadOnlyArray") || contains(rendered, "xs"), "array boundary cast renders cleanly: " + rendered);
	}

	// ------------------------------------------------------------------
	// 5. SwiftExpr literals and escaping
	// ------------------------------------------------------------------
	static function testExprLiteralsAndEscaping():Void {
		var env = mkEnv();
		assert(env.expr.rawExpression(mkExpr(EConst(ICInt(42)), TInt(32))) == "42", "int literal");
		assert(env.expr.rawExpression(mkExpr(EConst(ICInt(7)), TFloat(FRNone), FRValue)) == "7.0", "float-leaf int literal");
		assert(env.expr.rawExpression(mkExpr(EConst(ICFloat("3.14")), TFloat(FRNone))) == "3.14", "float literal");
		assert(env.expr.rawExpression(mkExpr(EConst(ICBool(true)), TBool)) == "true", "bool true literal");
		assert(env.expr.rawExpression(mkExpr(EConst(ICNull), TNull(TInt(32)))) == "nil", "null literal -> nil");
		assert(env.expr.rawExpression(mkExpr(EConst(ICThis), TClass("app.Main", []))) == "self", "this -> self");
		assert(SwiftExpr.quoteSwiftString("a\"b\nc\\d") == '"a\\"b\\nc\\\\d"', "string escaping");
	}

	// ------------------------------------------------------------------
	// 6. SwiftExpr operators & conversions
	// ------------------------------------------------------------------
	static function testExprOperatorsAndConversions():Void {
		var env = mkEnv();
		var i1 = mkExpr(EConst(ICInt(10)), TInt(32));
		var i2 = mkExpr(EConst(ICInt(3)), TInt(32));
		var div = env.expr.rawExpression(mkExpr(EBinOp(BODiv, i1, i2), TFloat(FRNone)));
		assert(div == "(Double(10) / Double(3))", "BODiv promotes Int operands to Double: " + div);

		var ushr = env.expr.rawExpression(mkExpr(EBinOp(BOUShr, i1, i2), TInt(32)));
		assert(contains(ushr, "UInt32(bitPattern:"), "BOUShr emits bitPattern unsigned shift: " + ushr);

		var concat = env.expr.rawExpression(mkExpr(EBinOp(BOAdd, mkExpr(EConst(ICString("n=")), TString), i1), TString));
		assert(concat == 'Array("n=".utf16) + Array(String(describing: 10).utf16)', "string concat converts Int: " + concat);

		var fCast = env.expr.rawExpression(mkExpr(ECast(i1, TFloat(FRNone), CKNumericConvert), TFloat(FRNone)));
		assert(fCast == "Double(10)", "ECast CKNumericConvert -> Double(10)");

		var objA = mkExpr(ELocal(mkVar(1, "a", TClass("app.Node", []))), TClass("app.Node", []));
		var objB = mkExpr(ELocal(mkVar(2, "b", TClass("app.Node", []))), TClass("app.Node", []));
		var idEq = env.expr.rawExpression(mkExpr(EBinOp(BOEq, objA, objB), TBool));
		assert(contains(idEq, "==="), "class equality uses ===: " + idEq);
	}

	// ------------------------------------------------------------------
	// 7. Control flow & switch/pattern matching
	// ------------------------------------------------------------------
	static function testExprControlFlowAndSwitch():Void {
		var env = mkEnv();
		var iVar = mkVar(10, "i", TInt(32));
		var rfor = env.expr.topLevelStatements(mkExpr(
			ERangeFor(iVar, mkExpr(EConst(ICInt(0)), TInt(32)), mkExpr(EConst(ICInt(5)), TInt(32)), mkExpr(EBlock([]), TVoid)),
			TVoid
		));
		assert(contains(rfor, "for i in stride(from: Int32(0), to: 5, by: 1) {"), "ERangeFor emits Swift Int32 stride range: " + rfor);

		var cond = mkExpr(EConst(ICBool(true)), TBool);
		var repeatLoop = env.expr.topLevelStatements(mkExpr(EWhile(cond, mkExpr(EBlock([]), TVoid), true), TVoid));
		assert(contains(repeatLoop, "repeat {") && contains(repeatLoop, "} while true"), "do-while emits repeat..while");

		var xVar = mkVar(11, "x", TInt(32));
		var sw = env.expr.topLevelStatements(mkExpr(
			ESwitch(
				mkExpr(ELocal(xVar), TInt(32)),
				[
					{
						values: [mkExpr(EConst(ICInt(1)), TInt(32))],
						body: mkExpr(EReturn(mkExpr(EConst(ICString("one")), TString)), TVoid),
						span: sp()
					}
				],
				mkExpr(EReturn(mkExpr(EConst(ICString("other")), TString)), TVoid),
				true
			),
			TVoid
		));
		assert(contains(sw, "switch x {") && contains(sw, "case 1:") && contains(sw, "default:"), "ESwitch emits Swift switch");
	}

	// ------------------------------------------------------------------
	// 8. Fallibility & try/catch
	// ------------------------------------------------------------------
	static function testExprFallibilityAndTryCatch():Void {
		var env = mkEnv();
		var errVar = mkVar(20, "e", TClass("haxe.Exception", []));
		var tryNode = mkExpr(
			ETry(
				mkExpr(EThrow(mkExpr(EConst(ICString("boom")), TString)), TVoid),
				[{local: errVar, body: mkExpr(EBlock([]), TVoid), span: sp()}]
			),
			TVoid
		);
		var rendered = env.expr.topLevelStatements(tryNode);
		assert(contains(rendered, "do {") && contains(rendered, "throw BoringThrownErr(payload: Array(\"boom\".utf16)") && contains(rendered, "} catch let e {"), "ETry emits Swift do/catch with BoringThrownErr: " + rendered);
	}

	// ------------------------------------------------------------------
	// 9. Arrays, objects, closures
	// ------------------------------------------------------------------
	static function testExprArraysObjectsAndClosures():Void {
		var env = mkEnv();
		var arr = env.expr.rawExpression(mkExpr(EArrayDecl([mkExpr(EConst(ICInt(1)), TInt(32)), mkExpr(EConst(ICInt(2)), TInt(32))]), TClass("Array", [TInt(32)])));
		assert(arr == "BoringArray([1, 2])", "EArrayDecl emits BoringArray: " + arr);
		assert(env.imports.usesRuntime(), "EArrayDecl records runtime usage");

		var aVar = mkVar(30, "a", TInt(32));
		var fn = env.expr.rawExpression(mkExpr(EFunction({
			args: [aVar],
			retTy: TInt(32),
			body: mkExpr(EBinOp(BOAdd, mkExpr(ELocal(aVar), TInt(32)), mkExpr(EConst(ICInt(1)), TInt(32))), TInt(32)),
			span: sp()
		}), TFn([{name: "a", ty: TInt(32), isOptional: false}], TInt(32))));
		assert(contains(fn, "{ (a: Int32) -> Int32 in return boringAdd(a, 1) }"), "EFunction emits Swift closure: " + fn);
	}

	// ------------------------------------------------------------------
	// 10. Host edges & Std lowerings
	// ------------------------------------------------------------------
	static function testExprHostEdgesAndStd():Void {
		var env = mkEnv();
		var stdStr = env.expr.rawExpression(mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("Std"), TVoid), "string", true), TFn([{name: "v", ty: TInt(32), isOptional: false}], TString)),
				[mkExpr(EConst(ICInt(5)), TInt(32))]
			),
			TString
		));
		assert(stdStr == "Array(String(describing: 5).utf16)", "Std.string -> Array(String(describing:).utf16): " + stdStr);

		var fsRead = env.expr.rawExpression(mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("std.Fs"), TVoid), "readText", true), TFn([{name: "p", ty: TString, isOptional: false}], TString)),
				[mkExpr(EConst(ICString("a.txt")), TString)]
			),
			TString
		));
		assert(contains(fsRead, "try "), "throwing std.Fs.readText emits try prefix: " + fsRead);
		assert(env.imports.hostEdgeNames().indexOf("Fs.readText") >= 0, "std.Fs.readText registers hostEdge key");
	}

	// ------------------------------------------------------------------
	// 11. SwiftCompiler.backend() E2E emission
	// ------------------------------------------------------------------
	static function testSwiftCompilerBackendE2E():Void {
		var greetFn:IrFunc = {
			args: [mkVar(1, "name", TString)],
			retTy: TString,
			body: mkExpr(EBinOp(BOAdd, mkExpr(EConst(ICString("Hello, ")), TString), mkExpr(ELocal(mkVar(1, "name", TString)), TString)), TString),
			span: sp()
		};
		var cls = mkClass("app.Greeter", "Greeter", [], [
			mkField("greet", TFn([{name: "name", ty: TString, isOptional: false}], TString), IFKMethod(greetFn), true)
		]);
		var colorEnum:IrEnumDecl = {
			typeId: 2,
			fullName: "app.Color",
			pack: ["app"],
			name: "Color",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "Red", index: 0, args: [], ty: TEnum("app.Color", []), declOrder: 0, span: sp()},
				{name: "Rgb", index: 1, args: [mkVar(10, "r", TInt(32)), mkVar(11, "g", TInt(32)), mkVar(12, "b", TInt(32))], ty: TEnum("app.Color", []), declOrder: 1, span: sp()}
			],
			declOrder: 0,
			span: sp()
		};

		var modA = mkMod("app.Greeter", [IDClass(cls)]);
		var modB = mkMod("app.Color", [IDEnum(colorEnum)]);
		var prog = mkProgram([modA, modB]);
		var ctx = mkCtx();
		var sink = new EmitSink();
		var backend = SwiftCompiler.backend();

		assert(backend.name == "swift", "SwiftCompiler.backend().name == 'swift'");
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), backend, sink);

		assert(!ctx.hasErrors(), "SwiftCompiler E2E emits with 0 errors");
		assert(sink.contains("app/Color.swift"), "emits app/Color.swift");
		assert(sink.contains("app/Greeter.swift"), "emits app/Greeter.swift");
		var colorCode = sink.get("app/Color.swift");
		var greeterCode = sink.get("app/Greeter.swift");
		assert(colorCode != null && contains(colorCode, "enum Color"), "Color.swift defines enum Color");
		assert(greeterCode != null && contains(greeterCode, "func greet"), "Greeter.swift defines func greet");
	}

	static function mkExternArrayMod():IrModule {
		var arrCls = mkClass("Array", "Array", [], []);
		arrCls.typeId = 99;
		arrCls.metaFlags = DeclMetaFlags.EXTERN;
		arrCls.typeParams = [{name: "T", ownerId: 99, constraints: []}];
		return mkMod("Array", [IDClass(arrCls)]);
	}

	// ------------------------------------------------------------------
	// 12. Demand-driven Runtime.swift emission
	// ------------------------------------------------------------------
	static function testSwiftCompilerDemandDrivenRuntime():Void {
		var makeArrFn:IrFunc = {
			args: [],
			retTy: TClass("Array", [TInt(32)]),
			body: mkExpr(EArrayDecl([mkExpr(EConst(ICInt(1)), TInt(32)), mkExpr(EConst(ICInt(2)), TInt(32))]), TClass("Array", [TInt(32)])),
			span: sp()
		};
		var cls = mkClass("app.ArrMod", "ArrMod", [], [
			mkField("make", TFn([], TClass("Array", [TInt(32)])), IFKMethod(makeArrFn), true)
		]);
		var prog = mkProgram([mkExternArrayMod(), mkMod("app.ArrMod", [IDClass(cls)])]);
		var ctx = mkCtx([{key: "runtime-emit", value: "."}]);
		var sink = new EmitSink();
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);

		assert(sink.contains("app/ArrMod.swift"), "emits app/ArrMod.swift");
		assert(sink.contains("Runtime.swift"), "demand-driven Runtime.swift emitted when BoringArray used");
		var rt = sink.get("Runtime.swift");
		assert(rt != null && contains(rt, "public final class BoringArray"), "Runtime.swift contains BoringArray");
	}

	// ------------------------------------------------------------------
	// 13. inout & throws wiring
	// ------------------------------------------------------------------
	static function testSwiftCompilerInoutAndThrows():Void {
		var p = mkVar(1, "xs", TClass("Array", [TInt(32)]), false, true);
		var pushCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ELocal(p), p.ty), "push", false), TFn([{name: "v", ty: TInt(32), isOptional: false}], TInt(32))),
				[mkExpr(EConst(ICInt(9)), TInt(32))]
			),
			TInt(32)
		);
		var fn:IrFunc = {
			args: [p],
			retTy: TVoid,
			body: mkExpr(EBlock([pushCall]), TVoid),
			span: sp()
		};
		var cls = mkClass("app.MutMod", "MutMod", [], [
			mkField("appendNine", TFn([{name: "xs", ty: p.ty, isOptional: false}], TVoid), IFKMethod(fn), true)
		]);
		var prog = mkProgram([mkExternArrayMod(), mkMod("app.MutMod", [IDClass(cls)])]);
		var ctx = mkCtx();
		var sink = new EmitSink();
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);

		assert(sink.contains("app/MutMod.swift"), "emits app/MutMod.swift");
		var code = sink.get("app/MutMod.swift");
		assert(code != null && contains(code, "xs.push(9)"), "push call lowered to xs.push(9): " + (code != null ? code : ""));
	}

	// ------------------------------------------------------------------
	// 14. Wave 3C QC regressions
	// ------------------------------------------------------------------
	static function testSwiftQCFixes():Void {
		var env = mkEnv();

		// 1. Trailing decimal point float literal normalization.
		assert(env.expr.rawExpression(mkExpr(EConst(ICFloat("0.")), TFloat(FRNone))) == "0.0", "trailing dot float 0. -> 0.0");
		assert(SwiftExpr.normalizeFloatLiteral("1.") == "1.0", "normalizeFloatLiteral 1. -> 1.0");
		assert(SwiftExpr.normalizeFloatLiteral("3.14") == "3.14", "normalizeFloatLiteral preserves 3.14");

		// 2. String literal & concat consistency with [UInt16].
		assert(env.expr.rawExpression(mkExpr(EConst(ICString("before")), TString)) == 'Array("before".utf16)', "string literal lowers to Array(...utf16)");
		assert(SwiftExpr.stringLiteralExpr("after") == 'Array("after".utf16)', "stringLiteralExpr wraps in UTF-16 array");

		// 3. String.fromCharCode lowering.
		var fromChar = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("String"), TString), "fromCharCode", true), TFn([{name: "code", ty: TInt(32), isOptional: false}], TString)),
				[mkExpr(EConst(ICInt(8)), TInt(32))]
			),
			TString
		);
		assert(env.expr.rawExpression(fromChar) == "({ let _cp = 8; return _cp <= 0xFFFF ? [UInt16(truncatingIfNeeded: _cp)] : [UInt16(truncatingIfNeeded: 0xD800 + ((_cp - 0x10000) >> 10)), UInt16(truncatingIfNeeded: 0xDC00 + ((_cp - 0x10000) & 0x3FF))] }())", "String.fromCharCode(8) encodes BMP and surrogate pairs");

		// 4. Null-check ternary narrowing unwrap.
		var styleVar = mkVar(77, "style", TNull(TInt(32)));
		var cond = mkExpr(EBinOp(BOEq, mkExpr(ELocal(styleVar), styleVar.ty), mkExpr(EConst(ICNull), TNull(TInt(32)))), TBool);
		var narrowed = env.expr.rawExpression(mkExpr(EIf(cond, mkExpr(EConst(ICInt(0)), TInt(32)), mkExpr(ELocal(styleVar), styleVar.ty)), TInt(32)));
		assert(narrowed == "(style == nil ? 0 : style!)", "null-check ternary unwraps local in else branch: " + narrowed);

		// 5. @:valueType static constants (typed + wrapped) and Comparable conformance.
		var unitTy = TAbstract("app.Unit", [], TInt(32));
		var unitAbs:bir.IrAst.IrAbstractDecl = {
			typeId: 201,
			fullName: "app.Unit",
			pack: ["app"],
			name: "Unit",
			meta: [{name: ":valueType", params: []}],
			metaFlags: DeclMetaFlags.VALUE_TYPE,
			reprRole: ReprRole.RRValueType,
			capFlags: 0,
			typeParams: [],
			underlying: TInt(32),
			implFullName: "app.Unit_Impl_",
			fromTypes: [TInt(32)],
			toTypes: [],
			fields: [],
			statics: [],
			declOrder: 0,
			span: sp()
		};
		var newFn:IrFunc = {
			args: [mkVar(1, "value", TInt(32))],
			retTy: unitTy,
			body: null,
			span: sp()
		};
		var unitImpl = mkClass("app.Unit_Impl_", "Unit_Impl_", [], [
			mkField("_new", TFn([{name: "value", ty: TInt(32), isOptional: false}], unitTy), IFKMethod(newFn), true),
			mkField("ZERO", unitTy, IFKVar(false, true), true, true, mkExpr(EConst(ICInt(0)), TInt(32))),
			mkField("ZERO_INT", TInt(32), IFKVar(false, true), true, true, mkExpr(EConst(ICInt(0)), TInt(32)))
		]);
		unitImpl.typeId = 202;
		unitImpl.declOrder = 1;
		var optCtor:IrFunc = {
			args: [mkVar(2, "u", TNull(unitTy))],
			retTy: TVoid,
			body: null,
			span: sp()
		};
		var holder = mkClass("app.Holder", "Holder", [], []);
		holder.typeId = 203;
		holder.ctor = mkField("new", TFn([{name: "u", ty: TNull(unitTy), isOptional: true}], TVoid), IFKMethod(optCtor), false);
		var prog = mkProgram([mkMod("app.Unit", [IDAbstract(unitAbs), IDClass(unitImpl)]), mkMod("app.Holder", [IDClass(holder)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var unitCode = sink.get("app/Unit.swift");
		var holderCode = sink.get("app/Holder.swift");
		assert(unitCode != null && contains(unitCode, "Comparable"), "value type conforms to Comparable");
		assert(unitCode != null && contains(unitCode, "public static func < (lhs: Unit, rhs: Unit) -> Bool"), "value type emits < operator");
		assert(unitCode != null && contains(unitCode, "public static let ZERO: Unit = Unit(0)"), "value type wraps ZERO with Unit(0)");
		assert(unitCode != null && contains(unitCode, "public static let ZERO_INT: Int32 = 0"), "value type preserves ZERO_INT: Int32 = 0");
		assert(holderCode != null && contains(holderCode, "public init(_ u: Unit? = nil)"), "optional nullable param defaults to = nil");

		// 6. Impure EEnumIndex switch subject is evaluated once into _eswN and reused.
		var tokEnumTy = TEnum("app.Tok", []);
		var tokEnum:bir.IrAst.IrEnumDecl = {
			typeId: 204,
			fullName: "app.Tok",
			pack: ["app"],
			name: "Tok",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{
					name: "Lit",
					index: 0,
					args: [mkVar(89, "v", TInt(32))],
					ty: TFn([{name: "v", ty: TInt(32), isOptional: false}], tokEnumTy),
					declOrder: 0,
					span: sp()
				},
				{
					name: "Eof",
					index: 1,
					args: [],
					ty: tokEnumTy,
					declOrder: 1,
					span: sp()
				}
			],
			declOrder: 0,
			span: sp()
		};
		var nextTokFn:IrFunc = {
			args: [],
			retTy: tokEnumTy,
			body: mkExpr(EReturn(mkExpr(EField(mkExpr(ETypeExpr("app.Tok"), tokEnumTy), "Eof", true), tokEnumTy)), tokEnumTy),
			span: sp()
		};
		var nextTokCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("app.TokUser"), TClass("app.TokUser", [])), "nextTok", true), TFn([], tokEnumTy)),
				[]
			),
			tokEnumTy
		);
		var outVar = mkVar(88, "out", TInt(32), true);
		var swExpr = mkExpr(
			ESwitch(
				mkExpr(EEnumIndex(nextTokCall), TInt(32)),
				[
					{
						values: [mkExpr(EConst(ICInt(0)), TInt(32))],
						body: mkExpr(
							EBinOp(
								BOAssign,
								mkExpr(ELocal(outVar), TInt(32)),
								mkExpr(EEnumParameter(nextTokCall, "app.Tok", "Lit", 0), TInt(32))
							),
							TInt(32)
						),
						span: sp()
					}
				],
				null,
				true
			),
			TVoid
		);
		var readTokFn:IrFunc = {
			args: [],
			retTy: TInt(32),
			body: mkExpr(
				EBlock([
					mkExpr(EVar(outVar, mkExpr(EConst(ICInt(0)), TInt(32))), TVoid),
					swExpr,
					mkExpr(EReturn(mkExpr(ELocal(outVar), TInt(32))), TInt(32))
				]),
				TInt(32)
			),
			span: sp()
		};
		var tokUser = mkClass("app.TokUser", "TokUser", [], [
			mkField("nextTok", TFn([], tokEnumTy), IFKMethod(nextTokFn), true),
			mkField("readTok", TFn([], TInt(32)), IFKMethod(readTokFn), true)
		]);
		tokUser.typeId = 205;
		tokUser.declOrder = 1;
		var tokProg = mkProgram([mkMod("app.Tok", [IDEnum(tokEnum)]), mkMod("app.TokUser", [IDClass(tokUser)])]);
		var tokSink = new EmitSink();
		var tokCtx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(tokProg, tokCtx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), tokSink);
		var tokCode = tokSink.get("app/TokUser.swift");
		assert(tokCode != null && contains(tokCode, "let _esw"), "impure EEnumIndex binds _esw temp: " + (tokCode != null ? tokCode : ""));
		assert(tokCode != null && contains(tokCode, "switch _esw"), "impure EEnumIndex switches on _esw temp: " + (tokCode != null ? tokCode : ""));
		var firstCallIdx = tokCode != null ? tokCode.indexOf("TokUser.nextTok()") : -1;
		var secondCallIdx = (tokCode != null && firstCallIdx >= 0) ? tokCode.indexOf("TokUser.nextTok()", firstCallIdx + 1) : -1;
		assert(firstCallIdx >= 0 && secondCallIdx < 0, "impure EEnumIndex calls nextTok() exactly once: " + (tokCode != null ? tokCode : ""));
	}

	static function testSwiftCoercionAndEdgeCases():Void {
		// 1. Empty value enum omits String raw type and CaseIterable.
		var emptyEnum:IrEnumDecl = {
			typeId: 301,
			fullName: "app.EmptyTag",
			pack: ["app"],
			name: "EmptyTag",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [],
			declOrder: 0,
			span: sp()
		};
		var emptyProg = mkProgram([mkMod("app.EmptyTag", [IDEnum(emptyEnum)])]);
		var emptySink = new EmitSink();
		var emptyCtx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(emptyProg, emptyCtx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), emptySink);
		var emptyCode = emptySink.get("app/EmptyTag.swift");
		assert(emptyCode != null && contains(emptyCode, "public enum EmptyTag: Equatable {"), "empty enum conforms only to Equatable");
		assert(emptyCode != null && !contains(emptyCode, "CaseIterable"), "empty enum omits CaseIterable");
		assert(emptyCode != null && contains(emptyCode, "public func compareEmptyTag("), "empty enum emits compare helper");

		// 2. Non-optional EIf branch coercion avoids double force-unwrap )!)!
		var condVar = mkVar(310, "cond", TBool);
		var optIntVar = mkVar(311, "optVal", TNull(TInt(32)));
		var ifExprNode = mkExpr(
			EIf(
				mkExpr(ELocal(condVar), TBool),
				mkExpr(ELocal(optIntVar), TNull(TInt(32))),
				mkExpr(EConst(ICInt(0)), TInt(32))
			),
			TInt(32)
		);
		var localDst = mkVar(312, "dst", TInt(32));
		var ifFn:IrFunc = {
			args: [condVar, optIntVar],
			retTy: TInt(32),
			body: mkExpr(EBlock([
				mkExpr(EVar(localDst, ifExprNode), TVoid),
				mkExpr(EReturn(mkExpr(ELocal(localDst), TInt(32))), TInt(32))
			]), TInt(32)),
			span: sp()
		};

		// 3. Optional numeric binop unwraps String.charCodeAt result.
		var strVar = mkVar(313, "s", TString);
		var charCodeCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ELocal(strVar), TString), "charCodeAt", false), TFn([{name: "index", ty: TInt(32), isOptional: false}], TNull(TInt(32)))),
				[mkExpr(EConst(ICInt(0)), TInt(32))]
			),
			TInt(32)
		);
		var charCodeAddFn:IrFunc = {
			args: [strVar],
			retTy: TInt(32),
			body: mkExpr(EReturn(mkExpr(EBinOp(BOAdd, charCodeCall, mkExpr(EConst(ICInt(1)), TInt(32))), TInt(32))), TInt(32)),
			span: sp()
		};

		// 4. Expression-position ESwitch emits return in value branches.
		var swSubj = mkVar(314, "k", TInt(32));
		var swVal = mkExpr(
			ESwitch(
				mkExpr(ELocal(swSubj), TInt(32)),
				[
					{
						values: [mkExpr(EConst(ICInt(1)), TInt(32))],
						body: mkExpr(EConst(ICInt(10)), TInt(32)),
						span: sp()
					}
				],
				mkExpr(EConst(ICInt(20)), TInt(32)),
				true
			),
			TInt(32)
		);
		var swRetFn:IrFunc = {
			args: [swSubj],
			retTy: TInt(32),
			body: mkExpr(EReturn(swVal), TInt(32)),
			span: sp()
		};

		// 5. Throwing Result propagation inside value-position ESwitch/EReturn.
		var resTy = TEnum("std.Result", [TInt(32), TString]);
		var errCtorCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("std.Result"), resTy), "err", true), TFn([{name: "e", ty: TString, isOptional: false}], resTy)),
				[mkExpr(EConst(ICString("bad")), TString)]
			),
			resTy
		);
		var okCtorCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("std.Result"), resTy), "ok", true), TFn([{name: "v", ty: TInt(32), isOptional: false}], resTy)),
				[mkExpr(EConst(ICInt(1)), TInt(32))]
			),
			resTy
		);
		var resFlag = mkVar(315, "flag", TBool);
		var resThrowFn:IrFunc = {
			args: [resFlag],
			retTy: resTy,
			body: mkExpr(
				EIf(
					mkExpr(ELocal(resFlag), TBool),
					mkExpr(EReturn(errCtorCall), TVoid),
					mkExpr(EReturn(okCtorCall), TVoid)
				),
				TVoid
			),
			span: sp()
		};

		// 6. Array boundary cast does not emit !! on already-unwrapped operand.
		var optArrTy = TNull(TClass("Array", [TInt(32)]));
		var arrTy = TClass("Array", [TInt(32)]);
		var optArrVar = mkVar(316, "xs", optArrTy);
		var castArrVar = mkVar(317, "arr", arrTy);
		var arrCastFn:IrFunc = {
			args: [optArrVar],
			retTy: TInt(32),
			body: mkExpr(EBlock([
				mkExpr(EVar(castArrVar, mkExpr(ECast(mkExpr(ELocal(optArrVar), optArrTy), arrTy, CastKind.CKArrayBoundary), arrTy)), TVoid),
				mkExpr(EReturn(mkExpr(EField(mkExpr(ELocal(castArrVar), arrTy), "length", false), TInt(32))), TInt(32))
			]), TInt(32)),
			span: sp()
		};

		// 7. Non-optional local initialized with force-unwrapped expression stays non-optional.
		var optSrc = mkVar(318, "src", TNull(TInt(32)));
		var nonOptLocal = mkVar(319, "val", TInt(32));
		var nonOptInitFn:IrFunc = {
			args: [optSrc],
			retTy: TInt(32),
			body: mkExpr(EBlock([
				mkExpr(EVar(nonOptLocal, mkExpr(ECast(mkExpr(ELocal(optSrc), TNull(TInt(32))), TInt(32), CastKind.CKDowncast), TInt(32))), TVoid),
				mkExpr(EReturn(mkExpr(ELocal(nonOptLocal), TInt(32))), TInt(32))
			]), TInt(32)),
			span: sp()
		};

		// 8. Ternary EIf inside numeric binop does not emit extra ! after narrowed branch.
		var optExisting = mkVar(322, "existing", TNull(TInt(32)));
		var ternaryBinopIf = mkExpr(
			EIf(
				mkExpr(EBinOp(BOEq, mkExpr(ELocal(optExisting), TNull(TInt(32))), mkExpr(EConst(ICNull), TNull(TInt(32)))), TBool),
				mkExpr(EConst(ICInt(0)), TInt(32)),
				mkExpr(ELocal(optExisting), TNull(TInt(32)))
			),
			TNull(TInt(32))
		);
		var ternaryBinopFn:IrFunc = {
			args: [optExisting],
			retTy: TInt(32),
			body: mkExpr(
				EReturn(mkExpr(EBinOp(BOAdd, ternaryBinopIf, mkExpr(EConst(ICInt(1)), TInt(32))), TInt(32))),
				TInt(32)
			),
			span: sp()
		};

		// 9. Math infinity and NaN constants emit Double.infinity / (-Double.infinity) / Double.nan.
		var mathPosInf = mkExpr(EField(mkExpr(ETypeExpr("Math"), TFloat(FRNone)), "POSITIVE_INFINITY", true), TFloat(FRNone));
		var mathNegInf = mkExpr(EField(mkExpr(ETypeExpr("Math"), TFloat(FRNone)), "NEGATIVE_INFINITY", true), TFloat(FRNone));
		var mathNaN = mkExpr(EField(mkExpr(ETypeExpr("Math"), TFloat(FRNone)), "NaN", true), TFloat(FRNone));
		var mathConstsFn:IrFunc = {
			args: [],
			retTy: TFloat(FRNone),
			body: mkExpr(
				EReturn(mkExpr(EBinOp(BOAdd, mkExpr(EBinOp(BOAdd, mathPosInf, mathNegInf), TFloat(FRNone)), mathNaN), TFloat(FRNone))),
				TFloat(FRNone)
			),
			span: sp()
		};

		var helperCls = mkClass("app.EdgeHelper", "EdgeHelper", [], [
			mkField("ifCoerce", TFn([{name: "cond", ty: TBool, isOptional: false}, {name: "optVal", ty: TNull(TInt(32)), isOptional: false}], TInt(32)), IFKMethod(ifFn), true),
			mkField("charCodeAdd", TFn([{name: "s", ty: TString, isOptional: false}], TInt(32)), IFKMethod(charCodeAddFn), true),
			mkField("switchValue", TFn([{name: "k", ty: TInt(32), isOptional: false}], TInt(32)), IFKMethod(swRetFn), true),
			mkField("resultReturn", TFn([{name: "flag", ty: TBool, isOptional: false}], resTy), IFKMethod(resThrowFn), true),
			mkField("arrayCast", TFn([{name: "xs", ty: optArrTy, isOptional: false}], TInt(32)), IFKMethod(arrCastFn), true),
			mkField("nonOptInit", TFn([{name: "src", ty: TNull(TInt(32)), isOptional: false}], TInt(32)), IFKMethod(nonOptInitFn), true),
			mkField("ternaryBinop", TFn([{name: "existing", ty: TNull(TInt(32)), isOptional: false}], TInt(32)), IFKMethod(ternaryBinopFn), true),
			mkField("mathConsts", TFn([], TFloat(FRNone)), IFKMethod(mathConstsFn), true)
		]);
		var resEnum:IrEnumDecl = {
			typeId: 303,
			fullName: "std.Result",
			pack: ["std"],
			name: "Result",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{
					name: "ok",
					index: 0,
					args: [mkVar(320, "v", TInt(32))],
					ty: TFn([{name: "v", ty: TInt(32), isOptional: false}], resTy),
					declOrder: 0,
					span: sp()
				},
				{
					name: "err",
					index: 1,
					args: [mkVar(321, "e", TString)],
					ty: TFn([{name: "e", ty: TString, isOptional: false}], resTy),
					declOrder: 1,
					span: sp()
				}
			],
			declOrder: 0,
			span: sp()
		};
		var arrCls = mkClass("Array", "Array", [], []);
		arrCls.typeId = 304;
		arrCls.typeParams = [{name: "T", ownerId: 304, constraints: []}];
		arrCls.declOrder = 0;
		var mathCls = mkClass("Math", "Math", [], []);
		mathCls.typeId = 305;
		mathCls.declOrder = 1;
		helperCls.typeId = 302;
		helperCls.declOrder = 2;
		var edgeProg = mkProgram([
			mkMod("Array", [IDClass(arrCls)]),
			mkMod("Math", [IDClass(mathCls)]),
			mkMod("std.Result", [IDEnum(resEnum)]),
			mkMod("app.EdgeHelper", [IDClass(helperCls)])
		]);
		var edgeSink = new EmitSink();
		var edgeCtx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(edgeProg, edgeCtx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), edgeSink);
		var edgeCode = edgeSink.get("app/EdgeHelper.swift");
		assert(edgeCode != null && !contains(edgeCode, "!)!"), "non-optional EIf coercion omits double force-unwrap )!)!");
		assert(edgeCode != null && contains(edgeCode, "Int32(_s[_i]) : nil") && contains(edgeCode, "boringAdd(") && contains(edgeCode, "}())!, 1)"), "optional numeric binop unwraps charCodeAt result");
		assert(edgeCode != null && contains(edgeCode, "case 1:") && contains(edgeCode, "return 10"), "value-position ESwitch emits return in case branch");
		assert(edgeCode != null && contains(edgeCode, "return 20"), "value-position ESwitch emits return in default branch");
		assert((edgeCode != null && contains(edgeCode, "Result.err")) || (edgeCode != null && contains(edgeCode, "throw ")), "Result error return emits Result.err or throw");
		assert(edgeCode != null && !contains(edgeCode, "!!"), "array boundary cast and non-opt init never emit !!");
		assert(edgeCode != null && !contains(edgeCode, "let val: Int32?"), "non-optional local with force-unwrapped init is not typed Int32?");
		assert(edgeCode != null && contains(edgeCode, "existing == nil ? 0 : existing!) + 1"), "ternary EIf inside numeric binop does not emit extra !");
		assert(edgeCode != null && contains(edgeCode, "Double.infinity"), "Math.POSITIVE_INFINITY emits Double.infinity");
		assert(edgeCode != null && contains(edgeCode, "(-Double.infinity)"), "Math.NEGATIVE_INFINITY emits (-Double.infinity)");
		assert(edgeCode != null && contains(edgeCode, "Double.nan"), "Math.NaN emits Double.nan");
	}

	static function testValueTypeAbstractLowering():Void {
		var measureTy = TAbstract("app.Measure", [], TFloat(FloatRole.FRNone));
		var measureAbs:bir.IrAst.IrAbstractDecl = {
			typeId: 401,
			fullName: "app.Measure",
			pack: ["app"],
			name: "Measure",
			meta: [{name: ":valueType", params: []}],
			metaFlags: DeclMetaFlags.VALUE_TYPE,
			reprRole: ReprRole.RRValueType,
			capFlags: 0,
			typeParams: [],
			underlying: TFloat(FloatRole.FRNone),
			implFullName: "app._Measure.Measure_Impl_",
			fromTypes: [TFloat(FloatRole.FRNone)],
			toTypes: [],
			fields: [],
			statics: [],
			declOrder: 0,
			span: sp()
		};
		var newFn:IrFunc = {
			args: [mkVar(410, "amount", TFloat(FloatRole.FRNone))],
			retTy: measureTy,
			body: null,
			span: sp()
		};
		var scaleFn:IrFunc = {
			args: [mkVar(411, "this", TFloat(FloatRole.FRNone)), mkVar(412, "factor", TFloat(FloatRole.FRNone))],
			retTy: TFloat(FloatRole.FRNone),
			body: mkExpr(EReturn(mkExpr(EBinOp(BOMul, mkExpr(EConst(ICThis), TFloat(FloatRole.FRNone)), mkExpr(ELocal(mkVar(412, "factor", TFloat(FloatRole.FRNone))), TFloat(FloatRole.FRNone))), TFloat(FloatRole.FRNone))), TVoid),
			span: sp()
		};
		var toStrFn:IrFunc = {
			args: [mkVar(413, "this", TFloat(FloatRole.FRNone))],
			retTy: TString,
			body: mkExpr(EReturn(mkExpr(EConst(ICString("m")), TString)), TVoid),
			span: sp()
		};
		var aVar = mkVar(414, "a", measureTy);
		var bVar = mkVar(415, "b", measureTy);
		var thisLocal = mkVar(416, "this", TFloat(FloatRole.FRNone));
		var tmpLocal = mkVar(417, "amount", TFloat(FloatRole.FRNone));
		var inlineCtorBlock = mkExpr(EBlock([
			mkExpr(EVar(thisLocal, null), TVoid),
			mkExpr(EVar(tmpLocal, mkExpr(EBinOp(BOAdd, mkExpr(ELocal(aVar), TFloat(FloatRole.FRNone)), mkExpr(ELocal(bVar), TFloat(FloatRole.FRNone))), TFloat(FloatRole.FRNone))), TVoid),
			mkExpr(EBinOp(BOAssign, mkExpr(ELocal(thisLocal), TFloat(FloatRole.FRNone)), mkExpr(ELocal(tmpLocal), TFloat(FloatRole.FRNone))), TFloat(FloatRole.FRNone)),
			mkExpr(ELocal(thisLocal), measureTy)
		]), measureTy);
		var addFn:IrFunc = {
			args: [aVar, bVar],
			retTy: measureTy,
			body: mkExpr(EReturn(inlineCtorBlock), TVoid),
			span: sp()
		};
		var measureImpl = mkClass("app._Measure.Measure_Impl_", "Measure_Impl_", [], [
			mkField("_new", TFn([{name: "amount", ty: TFloat(FloatRole.FRNone), isOptional: false}], measureTy), IFKMethod(newFn), true),
			mkField("scale", TFn([{name: "this", ty: TFloat(FloatRole.FRNone), isOptional: false}, {name: "factor", ty: TFloat(FloatRole.FRNone), isOptional: false}], TFloat(FloatRole.FRNone)), IFKMethod(scaleFn), true),
			mkField("toString", TFn([{name: "this", ty: TFloat(FloatRole.FRNone), isOptional: false}], TString), IFKMethod(toStrFn), true),
			mkField("add", TFn([{name: "a", ty: measureTy, isOptional: false}, {name: "b", ty: measureTy, isOptional: false}], measureTy), IFKMethod(addFn), true)
		]);
		measureImpl.typeId = 402;
		measureImpl.classKind = bir.IrAst.IrClassKind.CKAbstractImpl("app.Measure");
		measureImpl.declOrder = 1;

		var callerParam = mkVar(418, "m", measureTy);
		var callScale = mkExpr(ECall(
			mkExpr(EField(mkExpr(ETypeExpr("app._Measure.Measure_Impl_"), TClass("app._Measure.Measure_Impl_", [])), "scale", true), TFn([], TFloat(FloatRole.FRNone))),
			[mkExpr(ELocal(callerParam), measureTy), mkExpr(EConst(ICFloat("2.0")), TFloat(FloatRole.FRNone))]
		), TFloat(FloatRole.FRNone));
		var callToStr = mkExpr(ECall(
			mkExpr(EField(mkExpr(ETypeExpr("app._Measure.Measure_Impl_"), TClass("app._Measure.Measure_Impl_", [])), "toString", true), TFn([], TString)),
			[mkExpr(ELocal(callerParam), measureTy)]
		), TString);
		var callerCls = mkClass("app.MeasureCaller", "MeasureCaller", [], [
			mkField("scaled", TFn([{name: "m", ty: measureTy, isOptional: false}], TFloat(FloatRole.FRNone)), IFKMethod({
				args: [callerParam],
				retTy: TFloat(FloatRole.FRNone),
				body: mkExpr(EReturn(callScale), TVoid),
				span: sp()
			}), true),
			mkField("label", TFn([{name: "m", ty: measureTy, isOptional: false}], TString), IFKMethod({
				args: [callerParam],
				retTy: TString,
				body: mkExpr(EReturn(callToStr), TVoid),
				span: sp()
			}), true)
		]);
		callerCls.typeId = 403;
		callerCls.declOrder = 0;

		var prog = mkProgram([
			mkMod("app.Measure", [IDAbstract(measureAbs), IDClass(measureImpl)]),
			mkMod("app.MeasureCaller", [IDClass(callerCls)])
		]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var measureCode = sink.get("app/Measure.swift");
		var callerCode = sink.get("app/MeasureCaller.swift");
		assert(measureCode != null && contains(measureCode, "public func scale(_ factor: Double) -> Double"), "valueType abstract _Impl_ method with leading this emits as instance method");
		assert(measureCode != null && contains(measureCode, "Measure((a.amount + b.amount))"), "inline valueType constructor block folds to Measure(...) and unboxes abstract locals");
		assert(callerCode != null && !contains(callerCode, "Measure_Impl_"), "abstract _Impl_ type name is never leaked into emitted Swift");
		assert(callerCode != null && contains(callerCode, "m.scale(2.0)"), "static call on abstract _Impl_ lowers to instance method call");
		assert(callerCode != null && contains(callerCode, "m.description"), "static toString call on valueType abstract _Impl_ lowers to .description");
	}

	static function testThrowingResultClosureHeaderUnwrapping():Void {
		var resTy = TEnum("std.Result", [TInt(32), TString]);
		var resEnum:bir.IrAst.IrEnumDecl = {
			typeId: 420,
			fullName: "std.Result",
			pack: ["std"],
			name: "Result",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [
				{name: "T", ownerId: 420, constraints: []},
				{name: "E", ownerId: 420, constraints: []}
			],
			ctors: [
				{
					name: "Ok",
					index: 0,
					args: [mkVar(421, "v", TInt(32))],
					ty: TFn([{name: "v", ty: TInt(32), isOptional: false}], resTy),
					declOrder: 0,
					span: sp()
				},
				{
					name: "Err",
					index: 1,
					args: [mkVar(422, "e", TString)],
					ty: TFn([{name: "e", ty: TString, isOptional: false}], resTy),
					declOrder: 1,
					span: sp()
				}
			],
			declOrder: 0,
			span: sp()
		};
		var fn = mkExpr(EFunction({
			args: [],
			retTy: resTy,
			body: mkExpr(EReturn(mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("std.Result"), resTy), "Ok", true), TFn([], resTy)), [mkExpr(EConst(ICInt(42)), TInt(32))]), resTy)), TVoid),
			span: sp()
		}), TFn([], resTy));
		var holder = mkClass("app.ClosureHolder", "ClosureHolder", [], [
			mkField("make", TFn([], TFn([], resTy)), IFKMethod({
				args: [],
				retTy: TFn([], resTy),
				body: mkExpr(EReturn(fn), TVoid),
				span: sp()
			}), true)
		]);
		holder.typeId = 423;
		var prog = mkProgram([mkMod("std.Result", [IDEnum(resEnum)]), mkMod("app.ClosureHolder", [IDClass(holder)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("app/ClosureHolder.swift");
		assert(code != null && contains(code, "() throws -> Int32 in"), "closure returning Result<Int, String> emits throws -> Int32");
		assert(code != null && !contains(code, "{ () throws -> BoringResult<") && !contains(code, "{ () -> BoringResult<"), "closure returning Result<Int, String> does not declare BoringResult return type");
	}

	static function testSuperConstructorInitCall():Void {
		var baseCls = mkClass("app.BaseError", "BaseError", [], []);
		baseCls.typeId = 430;
		baseCls.ctor = mkField("new", TFn([{name: "msg", ty: TString, isOptional: false}], TVoid), IFKMethod({
			args: [mkVar(431, "msg", TString)],
			retTy: TVoid,
			body: null,
			span: sp()
		}), false);
		var subCls = mkClass("app.SubError", "SubError", [], []);
		subCls.typeId = 432;
		subCls.superClass = TClass("app.BaseError", []);
		subCls.ctor = mkField("new", TFn([{name: "msg", ty: TString, isOptional: false}], TVoid), IFKMethod({
			args: [mkVar(433, "msg", TString)],
			retTy: TVoid,
			body: mkExpr(ECall(mkExpr(EConst(ICSuper), TClass("app.BaseError", [])), [mkExpr(ELocal(mkVar(433, "msg", TString)), TString)]), TVoid),
			span: sp()
		}), false);
		var prog = mkProgram([mkMod("app.BaseError", [IDClass(baseCls)]), mkMod("app.SubError", [IDClass(subCls)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("app/SubError.swift");
		assert(code != null && contains(code, "super.init(msg)"), "super constructor call lowers to super.init(...)");
		assert(code != null && !contains(code, "super(msg)"), "super constructor call does not emit bare super(...)");
	}

	static function testExplicitGenericArrayAllocation():Void {
		var arrCls = mkClass("Array", "Array", [], []);
		arrCls.typeId = 440;
		arrCls.typeParams = [{name: "T", ownerId: 440, constraints: []}];
		var cls = mkClass("app.ArrayAlloc", "ArrayAlloc", [], [
			mkField("makeInts", TFn([], TClass("Array", [TInt(32)])), IFKMethod({
				args: [],
				retTy: TClass("Array", [TInt(32)]),
				body: mkExpr(EReturn(mkExpr(ENew("Array", [TInt(32)], []), TClass("Array", [TInt(32)]))), TVoid),
				span: sp()
			}), true),
			mkField("makeStrings", TFn([], TClass("Array", [TString])), IFKMethod({
				args: [],
				retTy: TClass("Array", [TString]),
				body: mkExpr(EReturn(mkExpr(ENew("Array", [], []), TClass("Array", [TString]))), TVoid),
				span: sp()
			}), true)
		]);
		cls.typeId = 441;
		var prog = mkProgram([mkMod("Array", [IDClass(arrCls)]), mkMod("app.ArrayAlloc", [IDClass(cls)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("app/ArrayAlloc.swift");
		assert(code != null && contains(code, "BoringArray<Int32>()"), "new Array<Int>() emits BoringArray<Int32>()");
		assert(code != null && contains(code, "BoringArray<[UInt16]>()"), "new Array() with typed whole.ty emits BoringArray<[UInt16]>()");
	}

	static function testPrivateReturnTypeVisibility():Void {
		var privCls = mkClass("app.Secret", "Secret", [], []);
		privCls.typeId = 450;
		privCls.metaFlags = DeclMetaFlags.PRIVATE;
		var owner = mkClass("app.Holder", "Holder", [], [
			mkField("getSecret", TFn([], TNull(TClass("app.Secret", []))), IFKMethod({
				args: [],
				retTy: TNull(TClass("app.Secret", [])),
				body: mkExpr(EReturn(mkExpr(EConst(ICNull), TNull(TClass("app.Secret", [])))), TVoid),
				span: sp()
			}), true)
		]);
		owner.typeId = 451;
		owner.declOrder = 1;
		owner.statics[0].isPublic = false;
		var prog = mkProgram([mkMod("app.Secret", [IDClass(privCls), IDClass(owner)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("app/Secret.swift");
		assert(code != null && (contains(code, "fileprivate static func getSecret()") || contains(code, "fileprivate func getSecret()")), "nullable private return type emits fileprivate: " + (code != null ? code : "null"));
		assert(code != null && !contains(code, "internal static func getSecret()") && !contains(code, "internal func getSecret()"), "nullable private return type does not emit internal");
	}

	static function testLocalThrowingClosureCallMarkedTry():Void {
		var resTy = TEnum("std.Result", [TInt(32), TString]);
		var resEnum:IrEnumDecl = {
			fullName: "std.Result",
			pack: ["std"],
			name: "Result",
			typeId: 470,
			typeParams: [],
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			ctors: [
				{
					name: "Ok",
					index: 0,
					args: [mkVar(471, "v", TInt(32))],
					ty: TFn([{name: "v", ty: TInt(32), isOptional: false}], resTy),
					declOrder: 0,
					span: sp()
				},
				{
					name: "Err",
					index: 1,
					args: [mkVar(472, "e", TString)],
					ty: TFn([{name: "e", ty: TString, isOptional: false}], resTy),
					declOrder: 1,
					span: sp()
				}
			],
			declOrder: 0,
			span: sp()
		};
		var fnVar = mkVar(473, "finish", TFn([], TInt(32)));
		var fnBody = mkExpr(EFunction({
			args: [],
			retTy: resTy,
			body: mkExpr(EReturn(mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("std.Result"), resTy), "Ok", true), TFn([], resTy)), [mkExpr(EConst(ICInt(1)), TInt(32))]), resTy)), TVoid),
			span: sp()
		}), TFn([], resTy));
		var holder = mkClass("app.LocalThrow", "LocalThrow", [], [
			mkField("work", TFn([], TInt(32)), IFKMethod({
				args: [],
				retTy: TInt(32),
				body: mkExpr(EBlock([
					mkExpr(EVar(fnVar, fnBody), TVoid),
					mkExpr(EReturn(mkExpr(ECall(mkExpr(ELocal(fnVar), TFn([], TInt(32))), []), TInt(32))), TVoid)
				]), TVoid),
				span: sp()
			}), true)
		]);
		holder.typeId = 474;
		var prog = mkProgram([mkMod("std.Result", [IDEnum(resEnum)]), mkMod("app.LocalThrow", [IDClass(holder)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("app/LocalThrow.swift");
		assert(code != null && contains(code, "return try finish()"), "call to local throwing closure is marked with try: " + (code != null ? code : "null"));
	}

	static function testDataClassReadOnlyArrayEquatableHashable():Void {
		var roCls = mkClass("std.ReadOnlyArray", "ReadOnlyArray", [], []);
		roCls.typeId = 479;
		roCls.typeParams = [{name: "T", ownerId: 479, constraints: []}];
		var roStr = TClass("std.ReadOnlyArray", [TString]);
		var dc = mkClass("app.StyleKey", "StyleKey", [
			mkField("families", roStr, IFKVar(false, true), false, true)
		], []);
		dc.typeId = 480;
		dc.metaFlags = DeclMetaFlags.DATA_CLASS;
		dc.ctor = mkField("new", TFn([{name: "families", ty: roStr, isOptional: false}], TVoid), IFKMethod({
			args: [mkVar(481, "families", roStr)],
			retTy: TVoid,
			body: null,
			span: sp()
		}), false);
		var prog = mkProgram([mkMod("std.ReadOnlyArray", [IDClass(roCls)]), mkMod("app.StyleKey", [IDClass(dc)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("app/StyleKey.swift");
		assert(code != null && contains(code, "public final class StyleKey: Equatable, Hashable"), "data class with ReadOnlyArray field conforms to Equatable, Hashable: " + (code != null ? code : "null"));
		assert(code != null && contains(code, "public func hash(into hasher: inout Hasher)"), "data class with ReadOnlyArray field emits hash(into:)");
	}

	static function testSortedMapAndSetRuntimeBuilders():Void {
		var rt = SwiftRuntime.arraySource();
		assert(contains(rt, "public final class SortedMapTableBuilder<K, V>"), "runtime emits SortedMapTableBuilder<K, V>");
		assert(contains(rt, "public final class SortedSetTableBuilder<K: Equatable>"), "runtime emits SortedSetTableBuilder<K: Equatable>");
		assert(contains(rt, "public final class SortedMapTable<K, V>"), "runtime emits SortedMapTable<K, V>");
		assert(contains(rt, "public final class SortedSetTable<K: Equatable>"), "runtime emits SortedSetTable<K: Equatable>");
	}

	static function testProtocolAnyObjectAndTypeEnumHelpers():Void {
		var iface = mkClass("app.Renderer", "Renderer", [], []);
		iface.typeId = 490;
		iface.metaFlags = DeclMetaFlags.INTERFACE;
		var prog = mkProgram([mkMod("app.Renderer", [IDInterface(iface)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("app/Renderer.swift");
		assert(code != null && contains(code, "public protocol Renderer: AnyObject"), "Swift interface emits : AnyObject: " + (code != null ? code : "null"));
		assert(code != null && !contains(code, "protocol Renderer {"), "Swift interface does not omit AnyObject constraint");
	}

	static function testUStringFaultEnumSynthesizesInvalidCodePoint():Void {
		var en:bir.IrEnumDecl = {
			typeId: 800,
			fullName: "std.UStringFault",
			pack: ["std"],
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
		var prog = mkProgram([mkMod("std.UStringFault", [IDEnum(en)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("std/UStringFault.swift");
		assert(code != null && contains(code, "case invalidCodePoint(Int32)"), "std.UStringFault synthesizes invalidCodePoint(Int32): " + (code != null ? code : "null"));
	}

	static function testLayoutConstraintsInitEmitsDefaults():Void {
		var mwArg = mkVar(801, "maxWidth", TFloat(FRValue));
		var mhArg = mkVar(802, "maxHeight", TFloat(FRValue));
		var mlArg = mkVar(803, "maxLines", TInt(32));
		var ctorBody = mkExpr(EBlock([]), TVoid);
		var ctor = mkField("new", TFn([
			{name: "maxWidth", ty: TFloat(FRValue), isOptional: false},
			{name: "maxHeight", ty: TFloat(FRValue), isOptional: false},
			{name: "maxLines", ty: TInt(32), isOptional: false}
		], TVoid), IFKMethod({
			args: [mwArg, mhArg, mlArg],
			retTy: TVoid,
			body: ctorBody,
			span: sp()
		}), false);
		var fMw = mkVar(805, "maxWidth", TFloat(FRValue));
		var fMh = mkVar(806, "maxHeight", TNull(TFloat(FRValue)));
		var fMl = mkVar(807, "maxLines", TNull(TInt(32)));
		var hLocal = mkVar(808, "h", TFloat(FRValue));
		var lLocal = mkVar(809, "l", TInt(32));
		var hInit = mkExpr(EIf(
			mkExpr(EBinOp(BOEq, mkExpr(ELocal(fMh), fMh.ty), mkExpr(EConst(ICNull), fMh.ty)), TBool),
			mkExpr(EField(mkExpr(ETypeExpr("Math"), TClass("Math", [])), "POSITIVE_INFINITY", true), TFloat(FRValue)),
			mkExpr(ELocal(fMh), fMh.ty)
		), TFloat(FRValue));
		var lInit = mkExpr(EIf(
			mkExpr(EBinOp(BOEq, mkExpr(ELocal(fMl), fMl.ty), mkExpr(EConst(ICNull), fMl.ty)), TBool),
			mkExpr(EConst(ICInt(2147483647)), TInt(32)),
			mkExpr(ELocal(fMl), fMl.ty)
		), TInt(32));
		var boxTy = TClass("app.BoxConstraints", []);
		var factoryBody = mkExpr(EBlock([
			mkExpr(EVar(hLocal, hInit), TVoid),
			mkExpr(EVar(lLocal, lInit), TVoid),
			mkExpr(EReturn(mkExpr(ENew("app.BoxConstraints", [], [
				mkExpr(ELocal(fMw), fMw.ty),
				mkExpr(ELocal(hLocal), hLocal.ty),
				mkExpr(ELocal(lLocal), lLocal.ty)
			]), boxTy)), TVoid)
		]), TVoid);
		var createFactory = mkField("create", TFn([
			{name: "maxWidth", ty: TFloat(FRValue), isOptional: false},
			{name: "maxHeight", ty: TNull(TFloat(FRValue)), isOptional: true},
			{name: "maxLines", ty: TNull(TInt(32)), isOptional: true}
		], boxTy), IFKMethod({
			args: [fMw, fMh, fMl],
			retTy: boxTy,
			body: factoryBody,
			span: sp()
		}), true);
		var mathCls = mkClass("Math", "Math", [], []);
		mathCls.typeId = 800;
		var cls = mkClass("app.BoxConstraints", "BoxConstraints", [], [createFactory]);
		cls.typeId = 804;
		cls.ctor = ctor;
		var prog = mkProgram([mkMod("Math", [IDClass(mathCls)]), mkMod("app.BoxConstraints", [IDClass(cls)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("app/BoxConstraints.swift");
		assert(code != null && contains(code, "public init(_ maxWidth: Double, _ maxHeight: Double = Double.infinity, _ maxLines: Int32 = 2147483647)"), "BoxConstraints.init emits factory-inferred default args: " + (code != null ? code : "null"));
	}

	static function testBytesSetTracksLocalMutationAsVar():Void {
		var bytesTy = TClass("haxe.io.Bytes", []);
		var bufVar = mkVar(810, "corrupted", bytesTy);
		var initCall = mkExpr(ENew("haxe.io.Bytes", [], []), bytesTy);
		var setField = mkExpr(EField(mkExpr(ELocal(bufVar), bytesTy), "set", false), TFn([
			{name: "pos", ty: TInt(32), isOptional: false},
			{name: "v", ty: TInt(32), isOptional: false}
		], TVoid));
		var setCall = mkExpr(ECall(setField, [mkExpr(EConst(ICInt(3)), TInt(32)), mkExpr(EConst(ICInt(88)), TInt(32))]), TVoid);
		var body = mkExpr(EBlock([
			mkExpr(EVar(bufVar, initCall), TVoid),
			setCall
		]), TVoid);
		var fn = mkField("mutateBytes", TFn([], TVoid), IFKMethod({
			args: [],
			retTy: TVoid,
			body: body,
			span: sp()
		}), true);
		var bytesCls = mkClass("haxe.io.Bytes", "Bytes", [], []);
		bytesCls.typeId = 812;
		var cls = mkClass("app.BytesMut", "BytesMut", [], [fn]);
		cls.typeId = 811;
		var prog = mkProgram([mkMod("haxe.io.Bytes", [IDClass(bytesCls)]), mkMod("app.BytesMut", [IDClass(cls)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("app/BytesMut.swift");
		assert(code != null && contains(code, "var corrupted ="), "Bytes.set marks local as var: " + (code != null ? code : "null"));
	}

	static function testNonOptionalReturnTernaryFatalErrorTyped():Void {
		var itemTy = TClass("app.Item", []);
		var itemVar = mkVar(820, "f", TNull(itemTy));
		var nVar = mkVar(821, "n", TInt(32));
		var cond = mkExpr(EBinOp(BOEq, mkExpr(ELocal(nVar), TInt(32)), mkExpr(EConst(ICInt(1)), TInt(32))), TBool);
		var tern = mkExpr(EIf(cond, mkExpr(ELocal(itemVar), TNull(itemTy)), mkExpr(EConst(ICNull), TNull(itemTy))), itemTy);
		var body = mkExpr(EReturn(tern), TVoid);
		var fn = mkField("pickOne", TFn([
			{name: "n", ty: TInt(32), isOptional: false},
			{name: "f", ty: TNull(itemTy), isOptional: false}
		], itemTy), IFKMethod({
			args: [nVar, itemVar],
			retTy: itemTy,
			body: body,
			span: sp()
		}), true);
		var itemCls = mkClass("app.Item", "Item", [], []);
		itemCls.typeId = 822;
		var cls = mkClass("app.Picker", "Picker", [], [fn]);
		cls.typeId = 823;
		var prog = mkProgram([mkMod("app.Item", [IDClass(itemCls)]), mkMod("app.Picker", [IDClass(cls)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("app/Picker.swift");
		assert(code != null && contains(code, "() -> Item in Swift.fatalError(\"unreachable nil\")"), "non-optional return ternary types fatalError closure: " + (code != null ? code : "null"));
	}

	static function testStringBackedEnumConformsToCustomStringConvertible():Void {
		var enumTy = TEnum("app.Color", []);
		var en:IrEnumDecl = {
			typeId: 830,
			fullName: "app.Color",
			pack: ["app"],
			name: "Color",
			meta: [],
			metaFlags: 0,
			reprRole: ReprRole.RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "Red", index: 0, args: [], ty: enumTy, declOrder: 0, span: sp()},
				{name: "Blue", index: 1, args: [], ty: enumTy, declOrder: 1, span: sp()}
			],
			declOrder: 0,
			span: sp()
		};
		var prog = mkProgram([mkMod("app.Color", [IDEnum(en)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("app/Color.swift");
		assert(code != null && contains(code, "CustomStringConvertible"), "string-backed enum conforms to CustomStringConvertible: " + (code != null ? code : "null"));
		assert(code != null && contains(code, "public var description: String { return self.rawValue }"), "string-backed enum returns rawValue description: " + (code != null ? code : "null"));
	}

	static function testNullCheckedSortedMapGetLocalStaysOptional():Void {
		var mapTy = TClass("runtime.SortedMapTable", [TString, TInt(32)]);
		var mapVar = mkVar(840, "tbl", mapTy);
		var hitVar = mkVar(841, "hit", TInt(32));
		var getCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ELocal(mapVar), mapTy), "get", false), TFn([{name: "k", ty: TString, isOptional: false}], TNull(TInt(32)))),
				[mkExpr(EConst(ICString("a")), TString)]
			),
			TNull(TInt(32))
		);
		var check = mkExpr(EBinOp(BONotEq, mkExpr(ELocal(hitVar), TInt(32)), mkExpr(EConst(ICNull), TNull(TInt(32)))), TBool);
		var body = mkExpr(EBlock([
			mkExpr(EVar(hitVar, getCall), TVoid),
			mkExpr(EIf(check, mkExpr(EReturn(mkExpr(ELocal(hitVar), TInt(32))), TVoid), null), TVoid),
			mkExpr(EReturn(mkExpr(EConst(ICInt(0)), TInt(32))), TVoid)
		]), TVoid);
		var fn = mkField("lookup", TFn([{name: "tbl", ty: mapTy, isOptional: false}], TInt(32)), IFKMethod({
			args: [mapVar],
			retTy: TInt(32),
			body: body,
			span: sp()
		}), true);
		var tblCls = mkClass("runtime.SortedMapTable", "SortedMapTable", [], []);
		tblCls.typeId = 842;
		var cls = mkClass("app.LookupMod", "LookupMod", [], [fn]);
		cls.typeId = 843;
		var prog = mkProgram([mkMod("runtime.SortedMapTable", [IDClass(tblCls)]), mkMod("app.LookupMod", [IDClass(cls)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("app/LookupMod.swift");
		assert(code != null && contains(code, "let hit = tbl.get(") && (contains(code, "if let hit = hit {") && !contains(code, "hit!")), "null-checked SortedMap.get local stays optional and shadows cleanly: " + (code != null ? code : "null"));
	}

	static function testNullableArgToDefaultParamCoalesces():Void {
		var calleeVar = mkVar(850, "limit", TInt(32));
		var calleeFn:IrFunc = {
			args: [calleeVar],
			retTy: TInt(32),
			body: mkExpr(EReturn(mkExpr(ELocal(calleeVar), TInt(32))), TVoid),
			span: sp()
		};
		var calleeField = mkField("take", TFn([{name: "limit", ty: TInt(32), isOptional: true}], TInt(32)), IFKMethod(calleeFn), true);
		calleeField.meta = [{name: ":default", params: ["7"]}];
		var optVar = mkVar(851, "maybeLimit", TNull(TInt(32)));
		var callExpr = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("app.DefCallee"), TClass("app.DefCallee", [])), "take", true), calleeField.ty),
				[mkExpr(ELocal(optVar), TNull(TInt(32)))]
			),
			TInt(32)
		);
		var callerField = mkField("forward", TFn([{name: "maybeLimit", ty: TNull(TInt(32)), isOptional: false}], TInt(32)), IFKMethod({
			args: [optVar],
			retTy: TInt(32),
			body: mkExpr(EReturn(callExpr), TVoid),
			span: sp()
		}), true);
		var cls = mkClass("app.DefCallee", "DefCallee", [], [calleeField, callerField]);
		cls.typeId = 852;
		var prog = mkProgram([mkMod("app.DefCallee", [IDClass(cls)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("app/DefCallee.swift");
		assert(code != null && contains(code, "DefCallee.take("), "emits call to DefCallee.take: " + (code != null ? code : "null"));
		assert(code != null && (contains(code, "maybeLimit ?? 7") || contains(code, "maybeLimit!")), "nullable arg passed to default param handles optionality: " + (code != null ? code : "null"));
	}

	static function testOptionalBlockIifeReturnPreservesOptionality():Void {
		var itemTy = TClass("app.Node", []);
		var firstVar = mkVar(860, "_pipe_first", TNull(itemTy));
		var blockIife = mkExpr(EBlock([
			mkExpr(EVar(firstVar, mkExpr(EConst(ICNull), TNull(itemTy))), TVoid),
			mkExpr(ELocal(firstVar), TNull(itemTy))
		]), TNull(itemTy));
		var matchVar = mkVar(861, "match", TNull(itemTy));
		var isNilCheck = mkExpr(EBinOp(BOEq, mkExpr(ELocal(matchVar), TNull(itemTy)), mkExpr(EConst(ICNull), TNull(itemTy))), TBool);
		var body = mkExpr(EBlock([
			mkExpr(EVar(matchVar, blockIife), TVoid),
			mkExpr(EIf(isNilCheck, mkExpr(EReturn(mkExpr(EConst(ICInt(0)), TInt(32))), TVoid), null), TVoid),
			mkExpr(EReturn(mkExpr(EConst(ICInt(1)), TInt(32))), TVoid)
		]), TVoid);
		var fn = mkField("findFirst", TFn([], TInt(32)), IFKMethod({
			args: [],
			retTy: TInt(32),
			body: body,
			span: sp()
		}), true);
		var nodeCls = mkClass("app.Node", "Node", [], []);
		nodeCls.typeId = 862;
		var cls = mkClass("app.Finder", "Finder", [], [fn]);
		cls.typeId = 863;
		var prog = mkProgram([mkMod("app.Node", [IDClass(nodeCls)]), mkMod("app.Finder", [IDClass(cls)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("app/Finder.swift");
		assert(code != null && contains(code, "return _pipe_first") && !contains(code, "return _pipe_first!"), "optional block IIFE does not force-unwrap return: " + (code != null ? code : "null"));
	}

	static function testOptionalSortedMapTableFieldAssignmentCoalesces():Void {
		var mapTy = TClass("runtime.SortedMapTable", [TString, TInt(32)]);
		var fld = mkField("exceptions", mapTy, IFKVar(false, true), false);
		var paramVar = mkVar(870, "exceptions", TNull(mapTy));
		var assign = mkExpr(
			EBinOp(
				BOAssign,
				mkExpr(EField(mkExpr(EConst(ICThis), TClass("app.DictOwner", [])), "exceptions", false), mapTy),
				mkExpr(ELocal(paramVar), TNull(mapTy))
			),
			mapTy
		);
		var ctor = mkField("new", TFn([{name: "exceptions", ty: TNull(mapTy), isOptional: true}], TVoid), IFKMethod({
			args: [paramVar],
			retTy: TVoid,
			body: mkExpr(EBlock([assign]), TVoid),
			span: sp()
		}), true);
		var tblCls = mkClass("runtime.SortedMapTable", "SortedMapTable", [], []);
		tblCls.typeId = 871;
		var cls = mkClass("app.DictOwner", "DictOwner", [], [fld]);
		cls.typeId = 872;
		cls.ctor = ctor;
		var prog = mkProgram([mkMod("runtime.SortedMapTable", [IDClass(tblCls)]), mkMod("app.DictOwner", [IDClass(cls)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("app/DictOwner.swift");
		assert(code != null && contains(code, "self.exceptions = (exceptions ?? SortedMapTable())"), "optional SortedMapTable field assignment coalesces to empty table: " + (code != null ? code : "null"));
		assert(code != null && !contains(code, "self.exceptions = exceptions!"), "optional SortedMapTable field assignment avoids force unwrap: " + (code != null ? code : "null"));
	}

	static function testClassWithToStringConformsToCustomStringConvertible():Void {
		var tsFn = mkField("toString", TFn([], TString), IFKMethod({
			args: [],
			retTy: TString,
			body: mkExpr(EReturn(mkExpr(EConst(ICString("span")), TString)), TVoid),
			span: sp()
		}), false);
		var cls = mkClass("app.SpanBox", "SpanBox", [tsFn], []);
		cls.typeId = 880;
		var prog = mkProgram([mkMod("app.SpanBox", [IDClass(cls)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("app/SpanBox.swift");
		assert(code != null && contains(code, "CustomStringConvertible"), "class with toString conforms to CustomStringConvertible: " + (code != null ? code : "null"));
		assert(code != null && contains(code, "public var description: String"), "class with toString emits description property: " + (code != null ? code : "null"));
		assert(code != null && contains(code, "String(decoding: toString(), as: UTF16.self)"), "resident description decodes UTF-16 toString: " + (code != null ? code : "null"));
	}

	static function testStringSplitEmptySeparatorSplitsUtf16Units():Void {
		var sVar = mkVar(890, "s", TString);
		var splitCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ELocal(sVar), TString), "split", false), TFn([{name: "delimiter", ty: TString, isOptional: false}], TClass("Array", [TString]))),
				[mkExpr(EConst(ICString("")), TString)]
			),
			TClass("Array", [TString])
		);
		var fn = mkField("chars", TFn([{name: "s", ty: TString, isOptional: false}], TClass("Array", [TString])), IFKMethod({
			args: [sVar],
			retTy: TClass("Array", [TString]),
			body: mkExpr(EReturn(splitCall), TVoid),
			span: sp()
		}), true);
		var arrCls = mkClass("Array", "Array", [], []);
		arrCls.typeId = 889;
		var cls = mkClass("app.Splitter", "Splitter", [], [fn]);
		cls.typeId = 891;
		var prog = mkProgram([mkMod("Array", [IDClass(arrCls)]), mkMod("app.Splitter", [IDClass(cls)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("app/Splitter.swift");
		assert(code != null && contains(code, "if _sep.isEmpty { return BoringArray(_s.map { [$0] }) }"), "empty-delimiter split emits UTF-16 unit split: " + (code != null ? code : "null"));
		assert(code != null && !contains(code, "components(separatedBy:"), "string split avoids Foundation components(separatedBy:): " + (code != null ? code : "null"));
	}

	static function testSortedMapBuilderWithDataClassKeyPassesRecordComparator():Void {
		var startFld = mkField("start", TInt(32), IFKVar(false, true), false);
		var endFld = mkField("end", TInt(32), IFKVar(false, true), false);
		var keyCls = mkClass("app.KeyRange", "KeyRange", [startFld, endFld], []);
		keyCls.typeId = 892;
		keyCls.metaFlags = DeclMetaFlags.DATA_CLASS;
		var smtbCls = mkClass("runtime.SortedMapTableBuilder", "SortedMapTableBuilder", [], []);
		smtbCls.typeId = 894;
		var stCls = mkClass("runtime.SortedTable", "SortedTable", [], []);
		stCls.typeId = 895;
		var keyTy = TClass("app.KeyRange", []);
		var builderTy = TClass("runtime.SortedMapTableBuilder", [keyTy, TInt(32)]);
		var builderCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("runtime.SortedTable"), TClass("runtime.SortedTable", [])), "mapBuilder", true), TFn([], builderTy)),
				[]
			),
			builderTy
		);
		var fn = mkField("makeBuilder", TFn([], builderTy), IFKMethod({
			args: [],
			retTy: builderTy,
			body: mkExpr(EReturn(builderCall), TVoid),
			span: sp()
		}), true);
		var ownerCls = mkClass("app.RangeIndex", "RangeIndex", [], [fn]);
		ownerCls.typeId = 893;
		var prog = mkProgram([
			mkMod("runtime.SortedMapTableBuilder", [IDClass(smtbCls)]),
			mkMod("runtime.SortedTable", [IDClass(stCls)]),
			mkMod("app.KeyRange", [IDClass(keyCls)]),
			mkMod("app.RangeIndex", [IDClass(ownerCls)])
		]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("app/RangeIndex.swift");
		assert(code != null && contains(code, "SortedMapTableBuilder<KeyRange, Int32>(compareRecord_3_app_8_KeyRange)"), "data class key passes generated compareRecord comparator: " + (code != null ? code : "null"));
	}

	static function testOptionalSwitchIifeReturnPreservesOptionality():Void {
		var optStr = TNull(TString);
		var v = mkVar(700, "maybeVal", optStr);
		var sw = mkExpr(
			ESwitch(
				mkExpr(EConst(ICInt(0)), TInt(32)),
				[{values: [mkExpr(EConst(ICInt(0)), TInt(32))], body: mkExpr(EBlock([
					mkExpr(EVar(v, mkExpr(EConst(ICNull), optStr)), TVoid),
					mkExpr(ELocal(v), optStr)
				]), optStr), span: sp()}],
				mkExpr(EConst(ICNull), optStr),
				true
			),
			optStr
		);
		var consumer = mkField("consume", TFn([{name: "s", ty: optStr, isOptional: false}], TBool), IFKMethod({
			args: [mkVar(701, "s", optStr)],
			retTy: TBool,
			body: mkExpr(EReturn(mkExpr(EConst(ICBool(true)), TBool)), TVoid),
			span: sp()
		}), true);
		var caller = mkField("run", TFn([], TBool), IFKMethod({
			args: [],
			retTy: TBool,
			body: mkExpr(EBlock([
				mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("app.OptSwitch"), TClass("app.OptSwitch", [])), "consume", true), TFn([{name: "s", ty: optStr, isOptional: false}], TBool)), [sw]), TBool),
				mkExpr(EReturn(mkExpr(EConst(ICBool(true)), TBool)), TVoid)
			]), TVoid),
			span: sp()
		}), true);
		var cls = mkClass("app.OptSwitch", "OptSwitch", [], [consumer, caller]);
		cls.typeId = 896;
		var prog = mkProgram([mkMod("app.OptSwitch", [IDClass(cls)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("app/OptSwitch.swift");
		assert(code != null && contains(code, "return maybeVal\n") && !contains(code, "return maybeVal!"), "optional switch IIFE preserves optional return without force-unwrap: " + (code != null ? code : "null"));
	}

	static function testInt32ArithmeticUsesWrappingOperators():Void {
		var a = mkVar(710, "a", TInt(32));
		var b = mkVar(711, "b", TInt(32));
		var sum = mkExpr(EBinOp(BOAdd, mkExpr(ELocal(a), TInt(32)), mkExpr(EBinOp(BOMul, mkExpr(ELocal(b), TInt(32)), mkExpr(EConst(ICInt(16777216)), TInt(32))), TInt(32))), TInt(32));
		var diff = mkExpr(EBinOp(BOSub, mkExpr(ELocal(a), TInt(32)), mkExpr(ELocal(b), TInt(32))), TInt(32));
		var fn1 = mkField("pack", TFn([{name: "a", ty: TInt(32), isOptional: false}, {name: "b", ty: TInt(32), isOptional: false}], TInt(32)), IFKMethod({
			args: [a, b],
			retTy: TInt(32),
			body: mkExpr(EReturn(sum), TVoid),
			span: sp()
		}), true);
		var fn2 = mkField("sub", TFn([{name: "a", ty: TInt(32), isOptional: false}, {name: "b", ty: TInt(32), isOptional: false}], TInt(32)), IFKMethod({
			args: [a, b],
			retTy: TInt(32),
			body: mkExpr(EReturn(diff), TVoid),
			span: sp()
		}), true);
		var cls = mkClass("app.WrapMath", "WrapMath", [], [fn1, fn2]);
		cls.typeId = 897;
		var prog = mkProgram([mkMod("app.WrapMath", [IDClass(cls)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("app/WrapMath.swift");
		assert(code != null && contains(code, "boringAdd(") && contains(code, "boringMul(") && contains(code, "boringSub("), "Int32 add/sub/mul emit wrapping helpers: " + (code != null ? code : "null"));
		assert(contains(SwiftRuntime.arraySource(), "return a &+ b") && contains(SwiftRuntime.arraySource(), "return a &- b") && contains(SwiftRuntime.arraySource(), "return a &* b"), "SwiftRuntime defines wrapping Int32 operators");
	}

	static function testMathMinMaxUseNaNPropagatingHelpers():Void {
		var a = mkVar(720, "a", TFloat(FRNone));
		var b = mkVar(721, "b", TFloat(FRNone));
		var minCall = mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("Math"), TClass("Math", [])), "min", true), TFn([{name: "a", ty: TFloat(FRNone), isOptional: false}, {name: "b", ty: TFloat(FRNone), isOptional: false}], TFloat(FRNone))), [mkExpr(ELocal(a), TFloat(FRNone)), mkExpr(ELocal(b), TFloat(FRNone))]), TFloat(FRNone));
		var maxCall = mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("Math"), TClass("Math", [])), "max", true), TFn([{name: "a", ty: TFloat(FRNone), isOptional: false}, {name: "b", ty: TFloat(FRNone), isOptional: false}], TFloat(FRNone))), [mkExpr(ELocal(a), TFloat(FRNone)), mkExpr(ELocal(b), TFloat(FRNone))]), TFloat(FRNone));
		var fn1 = mkField("lo", TFn([{name: "a", ty: TFloat(FRNone), isOptional: false}, {name: "b", ty: TFloat(FRNone), isOptional: false}], TFloat(FRNone)), IFKMethod({
			args: [a, b],
			retTy: TFloat(FRNone),
			body: mkExpr(EReturn(minCall), TVoid),
			span: sp()
		}), true);
		var fn2 = mkField("hi", TFn([{name: "a", ty: TFloat(FRNone), isOptional: false}, {name: "b", ty: TFloat(FRNone), isOptional: false}], TFloat(FRNone)), IFKMethod({
			args: [a, b],
			retTy: TFloat(FRNone),
			body: mkExpr(EReturn(maxCall), TVoid),
			span: sp()
		}), true);
		var mathCls = mkClass("Math", "Math", [], []);
		mathCls.typeId = 898;
		var cls = mkClass("app.Bounds", "Bounds", [], [fn1, fn2]);
		cls.typeId = 899;
		var prog = mkProgram([mkMod("Math", [IDClass(mathCls)]), mkMod("app.Bounds", [IDClass(cls)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("app/Bounds.swift");
		assert(code != null && contains(code, "boringMathMin(") && contains(code, "boringMathMax("), "Math.min/max emit NaN-propagating helpers: " + (code != null ? code : "null"));
		assert(contains(SwiftRuntime.arraySource(), "public func boringMathMin(") && contains(SwiftRuntime.arraySource(), "public func boringMathMax("), "SwiftRuntime defines boringMathMin/boringMathMax");
	}

	static function testStdStringFormatsSpecialFloatsWithHaxeNames():Void {
		var v = mkVar(730, "v", TFloat(FRNone));
		var call = mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("Std"), TClass("Std", [])), "string", true), TFn([{name: "v", ty: TFloat(FRNone), isOptional: false}], TString)), [mkExpr(ELocal(v), TFloat(FRNone))]), TString);
		var fn = mkField("fmt", TFn([{name: "v", ty: TFloat(FRNone), isOptional: false}], TString), IFKMethod({
			args: [v],
			retTy: TString,
			body: mkExpr(EReturn(call), TVoid),
			span: sp()
		}), true);
		var stdCls = mkClass("Std", "Std", [], []);
		stdCls.typeId = 900;
		var cls = mkClass("app.FloatFmt", "FloatFmt", [], [fn]);
		cls.typeId = 901;
		var prog = mkProgram([mkMod("Std", [IDClass(stdCls)]), mkMod("app.FloatFmt", [IDClass(cls)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("app/FloatFmt.swift");
		assert(code != null && contains(code, "boringFormatFloat(Double(v))"), "Std.string on Float uses boringFormatFloat: " + (code != null ? code : "null"));
		assert(contains(SwiftRuntime.arraySource(), "return \"NaN\"") && contains(SwiftRuntime.arraySource(), "\"Infinity\"") && contains(SwiftRuntime.arraySource(), "\"-Infinity\""), "SwiftRuntime boringFormatFloat returns Haxe NaN/Infinity strings");
	}

	static function testCollectionTypesConformToCustomStringConvertibleAndUtf16Join():Void {
		assert(contains(SwiftRuntime.arraySource(), "extension BoringArray: CustomStringConvertible"), "BoringArray conforms to CustomStringConvertible");
		assert(contains(SwiftRuntime.arraySource(), "extension SortedSetTable: CustomStringConvertible"), "SortedSetTable conforms to CustomStringConvertible");
		assert(contains(SwiftRuntime.arraySource(), "public func boringJoinUtf16("), "SwiftRuntime defines boringJoinUtf16");
		var arrTy = TClass("Array", [TString]);
		var parts = mkVar(740, "parts", arrTy);
		var sep = mkVar(741, "sep", TString);
		var joinCall = mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(parts), arrTy), "join", false), TFn([{name: "sep", ty: TString, isOptional: false}], TString)), [mkExpr(ELocal(sep), TString)]), TString);
		var fn = mkField("joinAll", TFn([{name: "parts", ty: arrTy, isOptional: false}, {name: "sep", ty: TString, isOptional: false}], TString), IFKMethod({
			args: [parts, sep],
			retTy: TString,
			body: mkExpr(EReturn(joinCall), TVoid),
			span: sp()
		}), true);
		var arrCls = mkClass("Array", "Array", [], []);
		arrCls.typeId = 902;
		var cls = mkClass("app.Joiner", "Joiner", [], [fn]);
		cls.typeId = 903;
		var prog = mkProgram([mkMod("Array", [IDClass(arrCls)]), mkMod("app.Joiner", [IDClass(cls)])]);
		var sink = new EmitSink();
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		Pipeline.runToSink(prog, ctx, CommonPasses.orderedPasses(), SwiftCompiler.backend(), sink);
		var code = sink.get("app/Joiner.swift");
		assert(code != null && contains(code, "boringJoinUtf16(parts, sep)"), "string array join emits boringJoinUtf16: " + (code != null ? code : "null"));
	}

	static function testExpectErrAndEqualsFloat():Void {
		assert(SwiftTestBinding.isTestExternModule("std.Test", "expectErr"), "std.Test.expectErr recognized");
		assert(contains(SwiftRuntime.TEST_SOURCE, "public static func expectErr<T, E>(_ res: BoringResult<T, E>, _ message: [UInt16]) throws -> E?"), "SwiftRuntime defines Test.expectErr");
		assert(contains(SwiftRuntime.TEST_SOURCE, "try TestCore.fail(Array(\"expected Err, got Ok\".utf16))"), "SwiftRuntime Test.expectErr uses TestCore.fail on Ok");

		var resTy = TEnum("std.Result", [TInt(32), TString]);
		var resVar = mkVar(750, "res", resTy);
		var msgVar = mkVar(751, "msg", TString);
		var expectCall = mkExpr(ECall(
			mkExpr(ETypeExpr("Test.expectErr"), TFn([
				{name: "res", ty: resTy, isOptional: false},
				{name: "message", ty: TString, isOptional: true}
			], TNull(TString))),
			[mkExpr(ELocal(resVar), resTy), mkExpr(ELocal(msgVar), TString)]
		), TNull(TString));
		var eqFloatCall = mkExpr(ECall(
			mkExpr(ETypeExpr("Test.equalsFloat"), TFn([
				{name: "expected", ty: TFloat(FRNone), isOptional: false},
				{name: "actual", ty: TFloat(FRNone), isOptional: false},
				{name: "tolerance", ty: TFloat(FRNone), isOptional: false}
			], TVoid)),
			[
				mkExpr(EConst(ICFloat("1.0")), TFloat(FRNone)),
				mkExpr(EConst(ICFloat("1.01")), TFloat(FRNone)),
				mkExpr(EConst(ICFloat("0.1")), TFloat(FRNone))
			]
		), TVoid);
		var fn = mkField("checkWave4R3", TFn([
			{name: "res", ty: resTy, isOptional: false},
			{name: "msg", ty: TString, isOptional: false}
		], TNull(TString)), IFKMethod({
			args: [resVar, msgVar],
			retTy: TNull(TString),
			body: mkExpr(EBlock([eqFloatCall, mkExpr(EReturn(expectCall), TVoid)]), TVoid),
			span: sp()
		}), true);
		var cls = mkClass("app.Wave4R3Test", "Wave4R3Test", [], [fn]);
		cls.typeId = 904;
		var prog = mkProgram([mkMod("app.Wave4R3Test", [IDClass(cls)])]);
		var view = new IrView(prog);
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		var imports = new SwiftImports("app.Wave4R3Test", ctx);
		var types = new SwiftType(imports, view, ctx);
		var expr = new SwiftExpr(imports, types, view, ctx);
		var code = expr.rawExpression(expectCall);
		var eqCode = expr.rawExpression(eqFloatCall);
		assert(contains(eqCode, "try TestCore.equalsFloatTolerance(1.0, 1.01, 0.1, [])"), "Test.equalsFloat lowers to try TestCore.equalsFloatTolerance: " + eqCode);
		assert(contains(code, "try Test.expectErr(res, msg)"), "Test.expectErr lowers to try Test.expectErr: " + code);
	}

	static function testNarrowedResultOkReturn():Void {
		var resTy = TEnum("std.Result", [TInt(32), TString]);
		var optVar = mkVar(760, "maybe", TNull(TInt(32)));
		var cond = mkExpr(EBinOp(BONotEq, mkExpr(ELocal(optVar), TNull(TInt(32))), mkExpr(EConst(ICNull), TNull(TInt(32)))), TBool);
		var okCall = mkExpr(ECall(
			mkExpr(ETypeExpr("Ok"), TFn([{name: "value", ty: TInt(32), isOptional: false}], resTy)),
			[mkExpr(ELocal(optVar), TNull(TInt(32)))]
		), resTy);
		var errCall = mkExpr(ECall(
			mkExpr(ETypeExpr("Err"), TFn([{name: "err", ty: TString, isOptional: false}], resTy)),
			[mkExpr(EConst(ICString("missing")), TString)]
		), resTy);
		var body = mkExpr(EBlock([
			mkExpr(EIf(cond, mkExpr(EReturn(okCall), TVoid), null), TVoid),
			mkExpr(EReturn(errCall), TVoid)
		]), TVoid);
		var fn = mkField("unwrapOrErr", TFn([{name: "maybe", ty: TNull(TInt(32)), isOptional: false}], resTy), IFKMethod({
			args: [optVar],
			retTy: resTy,
			body: body,
			span: sp()
		}), true);
		var cls = mkClass("app.Wave4R3Ok", "Wave4R3Ok", [], [fn]);
		cls.typeId = 905;
		var prog = mkProgram([mkMod("app.Wave4R3Ok", [IDClass(cls)])]);
		var view = new IrView(prog);
		var ctx = new CompileContext({targetName: "swift", outDir: "out/swift", sourceRoots: []}, []);
		var imports = new SwiftImports("app.Wave4R3Ok", ctx);
		var types = new SwiftType(imports, view, ctx);
		var expr = new SwiftExpr(imports, types, view, ctx);
		var lines = expr.functionBody(cls, fn, {args: [optVar], retTy: resTy, body: body, span: sp()}, 1);
		var code = lines.join("\n");
		assert(contains(code, "if let maybe = maybe {"), "narrowed Ok(maybe) binds via if let shadowing: " + code);
		assert(contains(code, "return maybe"), "narrowed Ok(maybe) returns shadowed maybe: " + code);
		assert(!contains(code, "return maybe!"), "narrowed Ok(maybe) does not force-unwrap shadowed maybe: " + code);
		assert(contains(code, "throw BoringThrownErr("), "Err returns throw BoringThrownErr: " + code);
	}

	static function testSwiftAstPipeline():Void {
		// 1. SymbolOwnershipTable TTSwift extern-vs-extern shortName collision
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

		// 2. End-to-end BIR -> SwiftAstPipeline.emitModule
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

		// Verify SwiftCompiler entrypoints match
		var viaCompiler = SwiftCompiler.emitModuleViaTast(mod, view);
		assert(viaCompiler == emitted, "SwiftCompiler.emitModuleViaTast matches SwiftAstPipeline.emitModule");
		var progFiles = SwiftCompiler.emitProgramViaTast(prog, view);
		assert(progFiles.length == 1 && progFiles[0].path == "demo/PipelineDemo.swift", "SwiftCompiler.emitProgramViaTast emits expected path");

		// 3. Direct SwiftAstPasses checks: inout var preservation + double SEForceUnwrap deduplication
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
}
