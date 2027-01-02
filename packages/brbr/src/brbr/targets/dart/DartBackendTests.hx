package brbr.targets.dart;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrSpan;
import bir.IrAst.IrTypedefDecl;
import bir.IrAst.IrVar;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import brbr.host.HostIo;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.pipeline.EmitPlan.EmitPlanBuilder;
import brbr.pipeline.EmitSink;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.policy.LoweredValue.Lowered;
import brbr.policy.LoweredValue.Presence;
import brbr.tast.CoreAst.TTarget;
import brbr.targets.dart.ast.DartPrinterExpr;
import brbr.targets.dart.ast.DartPrinterType;
import brbr.targets.dart.lower.DartLowerControlAndDecl;
import brbr.targets.dart.lower.DartLowerExpr;
import brbr.targets.dart.lower.DartLowerType;

/**
 * Unit + E2E emission test suite for `brbr.targets.dart` targeting the
 * two-layer Target AST pipeline (`DartAstPipeline` -> `DartAstPasses` ->
 * `DartPrinterDecl`).
 */
class DartBackendTests {
	static var passed:Int = 0;
	static var failed:Int = 0;

	public static function main():Void {
		testTypes();
		testCoerce();
		testComparisons();
		testRejectsF32();
		testClassAndLoopsEmission();
		testArithmeticAndShiftsEmission();
		testStringEscapingAndConcat();
		testNullSafetyAndTypedEmptyArrays();
		testEnumAndSwitchEmission();
		testStdResultEmission();
		testStdlibLowerings();
		testCrossModuleImports();
		testPackageDependencies();
		testSortedTableRuntime();
		testBooleanComparisonUsesTernary();
		testMemberNamingHelpers();
		testDartTestBinding();
		testNominalTypedefsEmission();
		testTopLevelMainForwarding();
		testDartAstPipeline();
		testPerfParityFixes();
		testMultiModuleTiqianFixes();
		testExternSkippedAndUnusedCatchOmitted();
		testWaveBDartFixes();
		testWaveCRuntimeFixes();
		testWaveDZeroFailures();
		testAliasAndWidenedNullableScoping();
		testCollidingPrefixUsesActiveImports();
		testCollidingUnitEnumAndExtensionReceiverPrefixes();
		testDartRuntimeAndScopingRegressionFixes();
		testDartAuditRegressionFixes();
		testDartAddSubAndSwitchScopeFixes();
		testDartAddSubImpurePosAndExtShadowing();

		HostIo.printLine("DartBackendTests: " + Std.string(passed) + " passed, " + Std.string(failed) + " failed");
		if (failed > 0) {
			#if sys
			Sys.exit(1);
			#else
			throw "DartBackendTests failed: " + Std.string(failed);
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

	static function span(fileIdx:Int, line:Int):IrSpan {
		return {
			fileIdx: fileIdx,
			start: line * 10,
			end: line * 10 + 5,
			line: line,
			col: 1
		};
	}

	static function mkExpr(kind:IrExprKind, ty:IrType, line:Int = 1):IrExpr {
		return {
			kind: kind,
			ty: ty,
			span: span(0, line),
			floatRole: FRNone,
			useMode: UMRead
		};
	}

	static function mkVar(id:Int, name:String, ty:IrType, isMutable:Bool = false):IrVar {
		return {
			id: id,
			name: name,
			ty: ty,
			isMutable: isMutable,
			isInout: false,
			isCaptured: false,
			floatRole: FRNone,
			useMode: UMRead,
			span: span(0, 1)
		};
	}

	static function mkCtx(outDir:String = "out"):CompileContext {
		return new CompileContext({
			targetName: "dart",
			outDir: outDir,
			sourceRoots: []
		});
	}

	static function mkMod(name:String, decls:Array<bir.IrAst.IrTypeDecl>):IrModule {
		return {
			name: name,
			fileIdx: 0,
			filePath: "src/" + name.split(".").join("/") + ".hx",
			imports: [],
			decls: decls,
			dataTables: [],
			span: span(0, 1)
		};
	}

	static function mkProgram(modules:Array<IrModule>):IrProgram {
		return {
			formatVersion: 1,
			modules: modules,
			mainModule: null,
			mainType: null
		};
	}

	static function mkEmptyView(modules:Array<IrModule>):IrView {
		return new IrView(mkProgram(modules));
	}

	static function mkLowered(text:String, presence:Presence):Lowered {
		return {
			text: text,
			storage: null,
			presence: presence,
			errorDomain: null,
			unit: null,
			origin: null,
			span: span(0, 1)
		};
	}

	static function testTypes():Void {
		var view = mkEmptyView([]);
		var types = new DartLowerType(view);

		assert(types.of(TVoid) == "void", "TVoid -> void");
		assert(types.of(TBool) == "bool", "TBool -> bool");
		assert(types.of(TInt(32)) == "int", "TInt(32) -> int");
		assert(types.of(TFloat(FRNone)) == "double", "TFloat(64) -> double");
		assert(types.of(TString) == "String", "TString -> String");
		assert(types.of(TNull(TInt(32))) == "int?", "TNull(Int) -> int?");
		assert(types.of(TClass("Array", [TString])) == "List<String>", "Array<String> -> List<String>");
		assert(types.of(TClass("haxe.io.Bytes", [])) == "Uint8List", "Bytes -> Uint8List");
		assert(types.of(TClass("haxe.Exception", [])) == "BoringException", "haxe.Exception -> BoringException");
		assert(types.of(TEnum("std.Result.Result", [TInt(32), TString])) == "BoringResult<int, String>", "std.Result -> BoringResult");
		assert(DartImports.snakeCase("MyWidget") == "my_widget", "snakeCase MyWidget");
		assert(DartImports.libraryPathOf("pkg.MyWidget") == "pkg/my_widget.dart", "libraryPathOf pkg.MyWidget");
		assert(DartPrinterType.printType(types.lowerType(TNull(TString))) == "String?", "DartPrinterType nullable");
	}

	static function testCoerce():Void {
		var ctx = mkCtx();
		var coerce = new DartCoerce(ctx);

		var bare = mkLowered("x", MaybeAbsent);
		var nonBare = mkLowered("a + b", MaybeAbsent);
		var alreadyUnwrapped = mkLowered("x!", MaybeAbsent);

		assert(coerce.coerce(bare, {type: TString, role: Argument("f"), admitsAbsence: false, errorSlot: null}) == "x!", "Argument bare unwrap");
		assert(coerce.coerce(nonBare, {type: TString, role: Argument("f"), admitsAbsence: false, errorSlot: null}) == "(a + b)!", "Argument expr paren unwrap");
		assert(coerce.coerce(bare, {type: TNull(TString), role: Argument("f"), admitsAbsence: true, errorSlot: null}) == "x", "Argument nullable no unwrap");
		assert(coerce.coerce(alreadyUnwrapped, {type: TString, role: Assignment("y"), admitsAbsence: false, errorSlot: null}) == "x!", "Assignment avoids double !");
		assert(coerce.coerce(bare, {type: TString, role: Receiver("len"), admitsAbsence: false, errorSlot: null}) == "x!", "Receiver bare unwrap");
		assert(coerce.coerce(nonBare, {type: TInt(32), role: ArithmeticOperand, admitsAbsence: false, errorSlot: null}) == "(a + b)!", "ArithmeticOperand paren unwrap");
		assert(coerce.events.length > 0, "DartCoerce records events");
		assert(DartCoerce.isBareLocal("foo_1"), "isBareLocal foo_1");
		assert(!DartCoerce.isBareLocal("a.b"), "isBareLocal rejects a.b");
	}

	static function testComparisons():Void {
		var view = mkEmptyView([]);
		var cls:IrClassDecl = {
			typeId: 1,
			fullName: "demo.Pair",
			pack: ["demo"],
			name: "Pair",
			meta: [{name: ":dataClass", params: []}],
			metaFlags: DeclMetaFlags.DATA_CLASS,
			reprRole: RRDataClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [
				{
					name: "a",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: true,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TInt(32),
					kind: IFKVar(true, false),
					init: null,
					declOrder: 0,
					span: span(0, 1)
				}
			],
			statics: [],
			declOrder: 0,
			span: span(0, 1)
		};
		assert(DartLowerType.canEmitDataClassComparator(cls, view), "canEmitDataClassComparator returns true");
	}

	static function testRejectsF32():Void {
		var ctx = mkCtx();
		ctx.defines.push({key: "float-precision", value: "f32"});
		assert(!DartLowerType.checkFloatPrecision(ctx), "checkFloatPrecision rejects f32");
		assert(ctx.hasErrors(), "f32 records compile error");

		var ctx2 = mkCtx();
		ctx2.defines.push({key: "float-precision", value: "f32"});
		var sink = new EmitSink();
		var view = mkEmptyView([]);
		DartCompiler.emit(view, ctx2, sink);
		assert(ctx2.hasErrors(), "DartCompiler.emit rejects f32");
		assert(sink.count() == 0, "DartCompiler emits no files on f32 error");
	}

	static function testClassAndLoopsEmission():Void {
		var intTy = TInt(32);
		var nVar = mkVar(1, "n", intTy);
		var iVar = mkVar(2, "i", intTy, true);
		var accVar = mkVar(3, "acc", intTy, true);

		var loopBody = mkExpr(
			EBinOp(BOAssignOp(BOAdd), mkExpr(ELocal(accVar), intTy), mkExpr(ELocal(iVar), intTy)),
			intTy
		);
		var rangeFor = mkExpr(
			ERangeFor(iVar, mkExpr(EConst(ICInt(0)), intTy), mkExpr(ELocal(nVar), intTy), loopBody),
			TVoid
		);
		var body = mkExpr(
			EBlock([
				mkExpr(EVar(accVar, mkExpr(EConst(ICInt(0)), intTy)), intTy),
				rangeFor,
				mkExpr(EReturn(mkExpr(ELocal(accVar), intTy)), intTy)
			]),
			intTy
		);
		var sumMethod:IrField = {
			name: "sumTo",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "n", ty: intTy, isOptional: false}], intTy),
			kind: IFKMethod({args: [nVar], retTy: intTy, body: body, span: span(0, 1)}),
			init: null,
			declOrder: 0,
			span: span(0, 1)
		};
		var cls:IrClassDecl = {
			typeId: 10,
			fullName: "demo.MathUtil",
			pack: ["demo"],
			name: "MathUtil",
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
			statics: [sumMethod],
			declOrder: 0,
			span: span(0, 1)
		};

		var mod = mkMod("demo.MathUtil", [IDClass(cls)]);
		var ctx = mkCtx("out");
		var sink = new EmitSink();
		DartCompiler.emit(new IrView(mkProgram([mod])), ctx, sink);

		assert(!ctx.hasErrors(), "ClassAndLoops emits with zero errors");
		var emitted = sink.get("lib/demo/math_util.dart");
		assert(emitted != null, "emits lib/demo/math_util.dart");
		if (emitted != null) {
			assert(contains(emitted, "static int sumTo(int n)"), "emits sumTo signature");
			assert(contains(emitted, "for (var i = 0; i < n; i++)"), "emits ERangeFor");
			assert(contains(emitted, "acc += i;"), "emits direct SAssign instead of IIFE");
			assert(!contains(emitted, "(() {"), "no IIFE closure for statement-level compound assign");
			assert(contains(emitted, "return acc;"), "emits return acc");
		}
	}

	static function testArithmeticAndShiftsEmission():Void {
		var intTy = TInt(32);
		var view = mkEmptyView([]);
		var ownership = SymbolOwnershipTable.buildFromIrView(view, TTDart);
		var types = new DartLowerType(view, ownership);
		var lType:Null<IrType>->brbr.tast.CoreAst.TType<brbr.targets.dart.ast.DartExt.DartTyExt> = function(t) return types.lowerType(t);
		var lExpr:IrExpr->brbr.tast.CoreAst.TExpr<brbr.targets.dart.ast.DartExt.DartStmtExt, brbr.targets.dart.ast.DartExt.DartExprExt, brbr.targets.dart.ast.DartExt.DartTyExt> = null;
		lExpr = function(e) return DartLowerExpr.lowerExpr(e, {lowerExpr: lExpr, lowerType: lType, ownership: ownership});

		var a = mkExpr(ELocal(mkVar(1, "a", intTy)), intTy);
		var b = mkExpr(ELocal(mkVar(2, "b", intTy)), intTy);

		assert(DartPrinterExpr.printExpr(lExpr(mkExpr(EBinOp(BOShl, a, b), intTy))) == "(a << (b & 31)).toSigned(32)", "BOShl -> (a << (b & 31)).toSigned(32)");
		assert(DartPrinterExpr.printExpr(lExpr(mkExpr(EBinOp(BOShr, a, b), intTy))) == "a.toSigned(32) >> (b & 31)", "BOShr -> a.toSigned(32) >> (b & 31)");
		assert(DartPrinterExpr.printExpr(lExpr(mkExpr(EBinOp(BOUShr, a, b), intTy))) == "((a & 4294967295) >>> (b & 31)).toSigned(32)", "BOUShr -> ((a & 4294967295) >>> (b & 31)).toSigned(32)");
		assert(DartPrinterExpr.printExpr(lExpr(mkExpr(EBinOp(BOMod, a, b), intTy))) == "a.remainder(b)", "BOMod int -> a.remainder(b)");
		assert(DartPrinterExpr.printExpr(lExpr(mkExpr(EBinOp(BOMul, a, b), intTy))) == "a * b", "BOMul -> a * b");
		assert(DartPrinterExpr.printExpr(lExpr(mkExpr(EBinOp(BOSub, a, b), intTy))) == "a - b", "BOSub -> a - b");
	}

	static function testStringEscapingAndConcat():Void {
		assert(DartPrinterExpr.escapeDartString("hi \"dart\" $x\n") == "hi \\\"dart\\\" \\$x\\n", "escapeDartString handles quote, dollar, newline");
		assert(DartPrinterExpr.escapeDartString("a\x00b\x08c\x1fd\n\r\t") == "a\\u0000b\\u0008c\\u001fd\\n\\r\\t", "escapeDartString escapes control chars below 0x20");
		var view = mkEmptyView([]);
		var ownership = SymbolOwnershipTable.buildFromIrView(view, TTDart);
		var types = new DartLowerType(view, ownership);
		var lType = function(t:Null<IrType>) return types.lowerType(t);
		var lExpr:IrExpr->brbr.tast.CoreAst.TExpr<brbr.targets.dart.ast.DartExt.DartStmtExt, brbr.targets.dart.ast.DartExt.DartExprExt, brbr.targets.dart.ast.DartExt.DartTyExt> = null;
		lExpr = function(e) return DartLowerExpr.lowerExpr(e, {lowerExpr: lExpr, lowerType: lType, ownership: ownership});

		var nameVar = mkExpr(ELocal(mkVar(1, "name", TString)), TString);
		var hello = mkExpr(EConst(ICString("hello ")), TString);
		var out = DartPrinterExpr.printExpr(lExpr(mkExpr(EBinOp(BOAdd, hello, nameVar), TString)));
		assert(out == "\"hello \" + name", "string concat prints cleanly, got: " + out);
	}

	static function testNullSafetyAndTypedEmptyArrays():Void {
		var view = mkEmptyView([]);
		var ownership = SymbolOwnershipTable.buildFromIrView(view, TTDart);
		var types = new DartLowerType(view, ownership);
		var lType = function(t:Null<IrType>) return types.lowerType(t);
		var lExpr:IrExpr->brbr.tast.CoreAst.TExpr<brbr.targets.dart.ast.DartExt.DartStmtExt, brbr.targets.dart.ast.DartExt.DartExprExt, brbr.targets.dart.ast.DartExt.DartTyExt> = null;
		lExpr = function(e) return DartLowerExpr.lowerExpr(e, {lowerExpr: lExpr, lowerType: lType, ownership: ownership});

		var emptyStrArr = mkExpr(EArrayDecl([]), TClass("Array", [TString]));
		assert(DartPrinterExpr.printExpr(lExpr(emptyStrArr)) == "<String>[]", "empty string array prints <String>[]");
		var emptyIntArr = mkExpr(EArrayDecl([]), TClass("Array", [TInt(32)]));
		assert(DartPrinterExpr.printExpr(lExpr(emptyIntArr)) == "<int>[]", "empty int array prints <int>[]");
	}

	static function testEnumAndSwitchEmission():Void {
		var colorEnum:IrEnumDecl = {
			typeId: 20,
			fullName: "demo.Color",
			pack: ["demo"],
			name: "Color",
			meta: [],
			metaFlags: 0,
			reprRole: RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "Red", index: 0, args: [], ty: TEnum("demo.Color", []), declOrder: 0, span: span(0, 1)},
				{name: "Green", index: 1, args: [], ty: TEnum("demo.Color", []), declOrder: 1, span: span(0, 2)},
				{name: "Blue", index: 2, args: [], ty: TEnum("demo.Color", []), declOrder: 2, span: span(0, 3)}
			],
			declOrder: 0,
			span: span(0, 1)
		};

		var mod = mkMod("demo.Color", [IDEnum(colorEnum)]);
		var ctx = mkCtx("out");
		var sink = new EmitSink();
		DartCompiler.emit(new IrView(mkProgram([mod])), ctx, sink);

		assert(!ctx.hasErrors(), "Enum emission zero errors");
		var emitted = sink.get("lib/demo/color.dart");
		assert(emitted != null, "emits lib/demo/color.dart");
		if (emitted != null) {
			assert(contains(emitted, "enum Color"), "parameterless enum emits Dart enum");
		}
	}

	static function testStdResultEmission():Void {
		var intTy = TInt(32);
		var view = mkEmptyView([]);
		var ownership = SymbolOwnershipTable.buildFromIrView(view, TTDart);
		var types = new DartLowerType(view, ownership);
		var lType = function(t:Null<IrType>) return types.lowerType(t);
		var lExpr:IrExpr->brbr.tast.CoreAst.TExpr<brbr.targets.dart.ast.DartExt.DartStmtExt, brbr.targets.dart.ast.DartExt.DartExprExt, brbr.targets.dart.ast.DartExt.DartTyExt> = null;
		lExpr = function(e) return DartLowerExpr.lowerExpr(e, {lowerExpr: lExpr, lowerType: lType, ownership: ownership});

		var okCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("std.Result"), TVoid), "Ok", true), TVoid),
				[mkExpr(EConst(ICInt(42)), intTy)]
			),
			TEnum("std.Result.Result", [intTy, TString])
		);
		var okText = DartPrinterExpr.printExpr(lExpr(okCall));
		assert(okText == "runtime.BoringOk<int, String>(42)", "Result.Ok lowers to runtime.BoringOk<int, String>(42), got: " + okText);
	}

	static function testStdlibLowerings():Void {
		var fltTy = TFloat(FRNone);
		var intTy = TInt(32);
		var view = mkEmptyView([]);
		var ownership = SymbolOwnershipTable.buildFromIrView(view, TTDart);
		var types = new DartLowerType(view, ownership);
		var lType = function(t:Null<IrType>) return types.lowerType(t);
		var lExpr:IrExpr->brbr.tast.CoreAst.TExpr<brbr.targets.dart.ast.DartExt.DartStmtExt, brbr.targets.dart.ast.DartExt.DartExprExt, brbr.targets.dart.ast.DartExt.DartTyExt> = null;
		lExpr = function(e) return DartLowerExpr.lowerExpr(e, {lowerExpr: lExpr, lowerType: lType, ownership: ownership});

		var sqrtCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("Math"), TVoid), "sqrt", true), fltTy),
				[mkExpr(EConst(ICFloat("9.0")), fltTy)]
			),
			fltTy
		);
		assert(DartPrinterExpr.printExpr(lExpr(sqrtCall)) == "math.sqrt(9.0)", "Math.sqrt -> math.sqrt");

		var bytesAlloc = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("haxe.io.Bytes"), TVoid), "alloc", true), TClass("haxe.io.Bytes", [])),
				[mkExpr(EConst(ICInt(16)), intTy)]
			),
			TClass("haxe.io.Bytes", [])
		);
		assert(DartPrinterExpr.printExpr(lExpr(bytesAlloc)) == "Uint8List(16)", "Bytes.alloc -> Uint8List(16)");
	}

	static function testCrossModuleImports():Void {
		var spec = DartCompiler.importSpecifier("out/lib/a/b/main.dart", "out/lib/c/helper.dart");
		assert(spec == "../../c/helper.dart", "importSpecifier walks up two dirs, got: " + spec);
		var sibling = DartCompiler.importSpecifier("out/lib/main.dart", "out/lib/helper.dart");
		assert(sibling == "helper.dart", "importSpecifier sibling, got: " + sibling);
	}

	static function testPackageDependencies():Void {
		var deps = new PackageDependencies();
		var ctx = mkCtx();
		deps.load(ctx);
		assert(deps.packageOf("nonexistent.Mod") == null, "empty package deps returns null");
		deps.reset();
	}

	static function testSortedTableRuntime():Void {
		var rt = DartRuntime.SOURCE;
		assert(contains(rt, "class SortedTable {"), "runtime emits SortedTable");
		assert(contains(rt, "class SortedMapTable<K, V> {"), "runtime emits SortedMapTable");
		assert(contains(rt, "class SortedMapTableBuilder<K, V> {"), "runtime emits SortedMapTableBuilder");
		assert(contains(rt, "class SortedSetTable<K> {"), "runtime emits SortedSetTable");
		assert(contains(rt, "class SortedSetTableBuilder<K> {"), "runtime emits SortedSetTableBuilder");
		assert(contains(rt, "V? get_(K key) => get(key);"), "SortedMapTable provides get_ alias");
		assert(contains(rt, "void put(K key) => add(key);"), "SortedSetTableBuilder provides put alias");
		assert(contains(rt, "identical(_compare, SortedTable.compareInts)"), "SortedTable specializes int compare lookup");
		assert(contains(rt, "if (strictlySorted)"), "SortedTable builders fast-path already-sorted input");
		assert(!contains(rt, "_sortedTableCompareInts"), "runtime omits unused comparator helper");
	}

	static function testBooleanComparisonUsesTernary():Void {
		var ctx = mkCtx();
		var imports = new DartImports("demo.Cmp", ctx);
		var view = mkEmptyView([]);
		var cmp = DartComparisonPlan.comparatorForType(TBool, imports, view, ctx);
		assert(cmp == "(left, right) => (left == right) ? 0 : (left ? 1 : -1)", "TBool comparator avoids compareTo, got: " + cmp);
	}

	static function testMemberNamingHelpers():Void {
		var privIfaceField:IrField = {
			name: "resolve",
			ty: TString,
			kind: IFKVar(false, false),
			init: null,
			declOrder: 0,
			isPublic: false,
			isStatic: false,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			meta: [],
			span: span(0, 1)
		};
		assert(DartLowerControlAndDecl.dartInterfaceMemberName(privIfaceField) == "resolve", "interface member names stay public");
		var allowField:IrField = {
			name: "maxFloat",
			ty: TFloat(FRNone),
			kind: IFKVar(false, false),
			init: null,
			declOrder: 0,
			isPublic: false,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			meta: [{name: "allow", params: []}],
			span: span(0, 1)
		};
		assert(DartLowerControlAndDecl.dartMemberName(allowField) == "maxFloat", "colonless allow keeps member accessible");
	}

	static function testDartTestBinding():Void {
		assert(DartTestBinding.isTestPlatformExtern("std.Test"), "std.Test is test platform extern");
		assert(!DartTestBinding.isTestPlatformExtern("demo.App"), "demo.App is not test platform extern");
	}

	static function testNominalTypedefsEmission():Void {
		var intTy = TInt(32);
		var pointTd:IrTypedefDecl = {
			typeId: 30,
			fullName: "demo.Point",
			pack: ["demo"],
			name: "Point",
			meta: [],
			metaFlags: 0,
			typeParams: [],
			target: TAnon(30, [
				{name: "x", ty: intTy, isOptional: false, isFinal: false},
				{name: "y", ty: intTy, isOptional: false, isFinal: false}
			]),
			declOrder: 0,
			span: span(0, 1)
		};

		var mod = mkMod("demo.Point", [IDTypedef(pointTd)]);
		var ctx = mkCtx("out");
		var sink = new EmitSink();
		DartCompiler.emit(new IrView(mkProgram([mod])), ctx, sink);

		assert(!ctx.hasErrors(), "Typedef emission zero errors");
		var emitted = sink.get("lib/demo/point.dart");
		assert(emitted != null, "emits lib/demo/point.dart");
		if (emitted != null) {
			assert(contains(emitted, "class Point"), "nominal typedef emits Dart class Point");
			assert(contains(emitted, "Point({required this.x, required this.y});"), "data class emits named required ctor");
		}
	}

	static function testTopLevelMainForwarding():Void {
		var cls:IrClassDecl = {
			typeId: 80,
			fullName: "demo.Entry",
			pack: ["demo"],
			name: "Entry",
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
			statics: [
				{
					name: "main",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([], TVoid),
					kind: IFKMethod({
						args: [],
						retTy: TVoid,
						body: mkExpr(EBlock([
							mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("HostIo"), TVoid), "println", true), TVoid), [mkExpr(EConst(ICString("ok")), TString)]), TVoid)
						]), TVoid),
						span: span(0, 1)
					}),
					init: null,
					declOrder: 0,
					span: span(0, 1)
				}
			],
			declOrder: 0,
			span: span(0, 1)
		};

		var mod = mkMod("demo.Entry", [IDClass(cls)]);
		var ctx = mkCtx("out");
		var sink = new EmitSink();
		DartCompiler.emit(new IrView(mkProgram([mod])), ctx, sink);

		var emitted = sink.get("lib/demo/entry.dart");
		assert(emitted != null, "emits lib/demo/entry.dart");
		if (emitted != null) {
			assert(contains(emitted, "void main() {\n  Entry.main();\n}"), "emits top-level void main() forwarding to Entry.main()");
			assert(contains(emitted, "print(\"ok\");"), "HostIo.println lowers to print()");
		}
	}

	static function testDartAstPipeline():Void {
		var sp = span(0, 1);
		var intTy = TInt(32);
		var colorTy = TEnum("demo.Color", []);
		var shapeTy = TEnum("demo.Shape", []);
		var vLimit = mkVar(1, "limit", intTy);
		var vBase = mkVar(2, "base", intTy, false);
		var vShape = mkVar(3, "s", shapeTy);
		var vArg = mkVar(4, "arg0", intTy);
		var vR = mkVar(5, "r", intTy);
		var vColor = mkVar(6, "c", colorTy);

		var computeBody = mkExpr(EBlock([
			mkExpr(EVar(vBase, mkExpr(EConst(ICInt(10)), intTy)), intTy),
			mkExpr(EReturn(mkExpr(EBinOp(BOAdd, mkExpr(ELocal(vLimit), intTy), mkExpr(ELocal(vBase), intTy)), intTy)), intTy)
		]), intTy);

		var shapeBody = mkExpr(ESwitch(
			mkExpr(ELocal(vShape), shapeTy),
			[
				{
					values: [mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("demo.Shape"), shapeTy), "Circle", true), shapeTy), [mkExpr(ELocal(vR), intTy)]), shapeTy)],
					body: mkExpr(EReturn(mkExpr(ELocal(vR), intTy)), intTy),
					span: sp
				},
				{
					values: [mkExpr(EField(mkExpr(ETypeExpr("demo.Shape"), shapeTy), "Point", true), shapeTy)],
					body: mkExpr(EReturn(mkExpr(EConst(ICInt(0)), intTy)), intTy),
					span: sp
				}
			],
			null,
			true
		), intTy);

		var colorBody = mkExpr(ESwitch(
			mkExpr(ELocal(vColor), colorTy),
			[
				{values: [mkExpr(EField(mkExpr(ETypeExpr("demo.Color"), colorTy), "Red", true), colorTy)], body: mkExpr(EReturn(mkExpr(EConst(ICInt(1)), intTy)), intTy), span: sp},
				{values: [mkExpr(EField(mkExpr(ETypeExpr("demo.Color"), colorTy), "Green", true), colorTy)], body: mkExpr(EReturn(mkExpr(EConst(ICInt(2)), intTy)), intTy), span: sp}
			],
			null,
			true
		), intTy);

		var topLevelCls:IrClassDecl = {
			typeId: 101,
			fullName: "demo.Pipeline",
			pack: ["demo"],
			name: "Pipeline",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKTopLevel,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [
				{
					name: "MAX_ITEMS",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: true,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: intTy,
					kind: IFKVar(true, false),
					init: mkExpr(EConst(ICInt(42)), intTy),
					declOrder: 0,
					span: sp
				},
				{
					name: "computeTotal",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{name: "limit", ty: intTy, isOptional: false}], intTy),
					kind: IFKMethod({args: [vLimit], retTy: intTy, body: computeBody, span: sp}),
					init: null,
					declOrder: 1,
					span: sp
				},
				{
					name: "shapeRadius",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{name: "s", ty: shapeTy, isOptional: false}], intTy),
					kind: IFKMethod({args: [vShape], retTy: intTy, body: shapeBody, span: sp}),
					init: null,
					declOrder: 2,
					span: sp
				},
				{
					name: "colorCode",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{name: "c", ty: colorTy, isOptional: false}], intTy),
					kind: IFKMethod({args: [vColor], retTy: intTy, body: colorBody, span: sp}),
					init: null,
					declOrder: 3,
					span: sp
				}
			],
			declOrder: 0,
			span: sp
		};

		var counterCls:IrClassDecl = {
			typeId: 102,
			fullName: "demo.Counter",
			pack: ["demo"],
			name: "Counter",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [
				{
					name: "value",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: true,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: intTy,
					kind: IFKVar(true, false),
					init: null,
					declOrder: 0,
					span: sp
				}
			],
			statics: [],
			declOrder: 1,
			span: sp
		};

		var unitEnum:IrEnumDecl = {
			typeId: 103,
			fullName: "demo.Color",
			pack: ["demo"],
			name: "Color",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "Red", index: 0, args: [], ty: colorTy, declOrder: 0, span: sp},
				{name: "Green", index: 1, args: [], ty: colorTy, declOrder: 1, span: sp}
			],
			declOrder: 2,
			span: sp
		};

		var adtEnum:IrEnumDecl = {
			typeId: 104,
			fullName: "demo.Shape",
			pack: ["demo"],
			name: "Shape",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRSealed,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "Circle", index: 0, args: [vArg], ty: shapeTy, declOrder: 0, span: sp},
				{name: "Point", index: 1, args: [], ty: shapeTy, declOrder: 1, span: sp}
			],
			declOrder: 3,
			span: sp
		};

		var mod = mkMod("demo.Pipeline", [
			IDClass(topLevelCls),
			IDClass(counterCls),
			IDEnum(unitEnum),
			IDEnum(adtEnum)
		]);
		var prog = mkProgram([mod]);
		var view = new IrView(prog);
		var ownership = SymbolOwnershipTable.buildFromIrView(view, TTDart);
		var planBuilder = new EmitPlanBuilder(TTDart, ".", null, false);
		planBuilder.addModule("demo.Pipeline", false, "demo/pipeline.dart");
		var plan = planBuilder.build();

		var compiler = new DartCompiler();
		var tastProg = compiler.emitProgramViaTast(view, ownership, plan);
		assert(tastProg.target == TTDart, "emitProgramViaTast sets target TTDart");
		assert(tastProg.files.length == 1, "emitProgramViaTast emits 1 file");

		var dartCode = compiler.emitModuleViaTast(mod, view, ownership, plan);
		assert(contains(dartCode, "const int MAX_ITEMS = 42;"), "DartAstPasses promotes scalar DConst to const, got:\n" + dartCode);
		assert(contains(dartCode, "final int base_ = 10;"), "DartAstPasses infers final on never-reassigned local, got:\n" + dartCode);
		assert(contains(dartCode, "class Counter"), "emitModuleViaTast emits Counter class");
		assert(contains(dartCode, "sealed class Shape"), "emitModuleViaTast emits sealed ADT enum Shape");
		assert(contains(dartCode, "case Circle(arg0: final r):"), "emitModuleViaTast emits Dart 3 object pattern for sealed ADT");
		assert(contains(dartCode, "case Point():"), "emitModuleViaTast emits Dart 3 unit variant pattern for sealed ADT");
		assert(contains(dartCode, "enum Color"), "emitModuleViaTast emits unit enum Color");
		assert(contains(dartCode, "case Color.Red:"), "emitModuleViaTast emits Color.Red without parens");
	}

	static function testPerfParityFixes():Void {
		var sp = span(0, 1);
		var intTy:IrType = TInt(32);
		var strTy:IrType = TString;
		var paramT:IrType = TParam({name: "T", ownerId: 2001, constraints: []});
		var nodeTy:IrType = TEnum("demo.BenchNode", []);
		var vName = mkVar(1, "name", strTy, false);
		var vX = mkVar(2, "x", paramT, false);
		var vNode = mkVar(3, "n", nodeTy, false);
		var vLeaf = mkVar(4, "v", intTy, false);
		var vSum = mkVar(5, "sum", intTy, false);
		var vIdx = mkVar(6, "_g", intTy, false); // intentionally immutable to test demotion

		// 1. Class with uninitialized non-nullable field and explicit ctor `this.name = name;`
		var shapeCls:IrClassDecl = {
			typeId: 201,
			fullName: "demo.BaseShape",
			pack: ["demo"],
			name: "BaseShape",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: {
				name: "new",
				meta: [],
				isPublic: true,
				isStatic: false,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn([{name: "name", ty: strTy, isOptional: false}], TVoid),
				kind: IFKMethod({
					args: [vName],
					retTy: TVoid,
					body: mkExpr(EBlock([
						mkExpr(EBinOp(BOAssign,
							mkExpr(EField(mkExpr(EConst(ICThis), TClass("demo.BaseShape", [])), "name", false), strTy),
							mkExpr(ELocal(vName), strTy)
						), strTy)
					]), TVoid),
					span: sp
				}),
				init: null,
				declOrder: 0,
				span: sp
			},
			fields: [{
				name: "name",
				meta: [],
				isPublic: true,
				isStatic: false,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: strTy,
				kind: IFKVar(false, false),
				init: null,
				declOrder: 0,
				span: sp
			}],
			statics: [],
			declOrder: 0,
			span: sp
		};

		// 2. Sealed enum BenchNode { Leaf(v:Int); Branch(left:BenchNode, right:BenchNode, op:Int); }
		var benchNodeEnum:IrEnumDecl = {
			typeId: 202,
			fullName: "demo.BenchNode",
			pack: ["demo"],
			name: "BenchNode",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRSealed,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "Leaf", index: 0, args: [vLeaf], ty: nodeTy, declOrder: 0, span: sp},
				{
					name: "Branch",
					index: 1,
					args: [
						mkVar(10, "left", nodeTy, false),
						mkVar(11, "right", nodeTy, false),
						mkVar(12, "op", intTy, false)
					],
					ty: nodeTy,
					declOrder: 1,
					span: sp
				}
			],
			declOrder: 1,
			span: sp
		};

		// 3. Static helper class with identity<T>, evalTree (EEnumIndex switch),
		//    wildcard switch, StringMap, Log.trace, and assigned final loop var.
		var evalBody = mkExpr(EBlock([
			mkExpr(EReturn(mkExpr(ESwitch(
				mkExpr(EEnumIndex(mkExpr(ELocal(vNode), nodeTy)), intTy),
				[{
					values: [mkExpr(EEnumIndex(mkExpr(EConst(ICInt(0)), intTy)), nodeTy)],
					body: mkExpr(EBlock([
						mkExpr(EVar(vLeaf, mkExpr(EEnumParameter(mkExpr(ELocal(vNode), nodeTy), "demo.BenchNode", "Leaf", 0), intTy)), intTy),
						mkExpr(ELocal(vLeaf), intTy)
					]), intTy),
					span: sp
				}],
				mkExpr(EConst(ICInt(0)), intTy),
				false
			), intTy)), TVoid)
		]), TVoid);

		var makeLeafBody = mkExpr(EBlock([
			mkExpr(EReturn(mkExpr(ECall(
				mkExpr(EField(mkExpr(ETypeExpr("demo.BenchNode"), nodeTy), "Leaf", true), TFn([{name: "v", ty: intTy, isOptional: false}], nodeTy)),
				[mkExpr(EConst(ICInt(7)), intTy)]
			), nodeTy)), TVoid)
		]), TVoid);

		var switchWildcardBody = mkExpr(EBlock([
			mkExpr(EVar(mkVar(20, "label", strTy, false), mkExpr(ESwitch(
				mkExpr(ELocal(vSum), intTy),
				[
					{values: [mkExpr(EConst(ICInt(134)), intTy)], body: mkExpr(EConst(ICString("ok")), strTy), span: sp},
					{values: [mkExpr(EConst(ICNull), intTy)], body: mkExpr(EConst(ICString("bad")), strTy), span: sp}
				],
				null,
				false
			), strTy)), strTy),
			mkExpr(EVar(vIdx, mkExpr(EConst(ICInt(0)), intTy)), intTy),
			mkExpr(EBinOp(BOAssignOp(BOAdd), mkExpr(ELocal(vIdx), intTy), mkExpr(EConst(ICInt(1)), intTy)), intTy),
			mkExpr(ECall(
				mkExpr(EField(mkExpr(ETypeExpr("haxe.Log"), TClass("haxe.Log", [])), "trace", true), TFn([{name: "v", ty: strTy, isOptional: false}], TVoid)),
				[mkExpr(EConst(ICString("hi")), strTy)]
			), TVoid),
			mkExpr(EVar(mkVar(21, "m", TClass("haxe.ds.StringMap", [intTy]), false), mkExpr(ENew("haxe.ds.StringMap", [intTy], []), TClass("haxe.ds.StringMap", [intTy]))), TClass("haxe.ds.StringMap", [intTy])),
			mkExpr(EReturn(mkExpr(EConst(ICString("ok")), strTy)), TVoid)
		]), TVoid);

		var helperCls:IrClassDecl = {
			typeId: 203,
			fullName: "demo.Fixes",
			pack: ["demo"],
			name: "Fixes",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [
				{
					name: "identity",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{name: "x", ty: paramT, isOptional: false}], paramT),
					kind: IFKMethod({
						args: [vX],
						retTy: paramT,
						body: mkExpr(EBlock([mkExpr(EReturn(mkExpr(ELocal(vX), paramT)), TVoid)]), TVoid),
						span: sp
					}),
					init: null,
					declOrder: 0,
					span: sp
				},
				{
					name: "evalTree",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{name: "n", ty: nodeTy, isOptional: false}], intTy),
					kind: IFKMethod({args: [vNode], retTy: intTy, body: evalBody, span: sp}),
					init: null,
					declOrder: 1,
					span: sp
				},
				{
					name: "makeLeaf",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([], nodeTy),
					kind: IFKMethod({args: [], retTy: nodeTy, body: makeLeafBody, span: sp}),
					init: null,
					declOrder: 2,
					span: sp
				},
				{
					name: "misc",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{name: "sum", ty: intTy, isOptional: false}], strTy),
					kind: IFKMethod({args: [vSum], retTy: strTy, body: switchWildcardBody, span: sp}),
					init: null,
					declOrder: 3,
					span: sp
				}
			],
			declOrder: 2,
			span: sp
		};

		var mod = mkMod("demo.Fixes", [IDClass(shapeCls), IDEnum(benchNodeEnum), IDClass(helperCls)]);
		var prog = mkProgram([mod]);
		var view = new IrView(prog);
		var ownership = SymbolOwnershipTable.buildFromIrView(view, TTDart);
		var planBuilder = new EmitPlanBuilder(TTDart, ".", null, false);
		planBuilder.addModule("demo.Fixes", false, "demo/fixes.dart");
		var plan = planBuilder.build();
		var code = new DartCompiler().emitModuleViaTast(mod, view, ownership, plan);

		assert(contains(code, "BaseShape(this.name);"), "ctor converts this.name = name to initializing formal, got:\n" + code);
		assert(contains(code, "static T identity<T>(T x)"), "generic static method emits <T>, got:\n" + code);
		assert(contains(code, "switch (n)") && contains(code, "case Leaf(v: final v):"), "EEnumIndex/EEnumParameter switch lowers to Dart 3 pattern match, got:\n" + code);
		assert(contains(code, "return v;"), "return switch emits direct return in arm without IIFE, got:\n" + code);
		assert(!contains(code, ".index") && !contains(code, ".arg0"), "no .index or .arg0 emitted on sealed ADT switch");
		assert(contains(code, "return Leaf(7);"), "sealed enum ctor emits Leaf(7) instead of BenchNode.Leaf(7), got:\n" + code);
		assert(contains(code, "default:") && !contains(code, "case null:"), "wildcard switch arm emits default: instead of case null:, got:\n" + code);
		assert(contains(code, "int _g = 0;"), "assigned TMFinal local demoted to mutable int _g, got:\n" + code);
		assert(contains(code, "print(\"hi\");"), "haxe.Log.trace lowers to print(), got:\n" + code);
		assert(contains(code, "Map<String, int> m = Map<String, int>();"), "StringMap<Int> lowers to Map<String, int>(), got:\n" + code);
	}

	static function testMultiModuleTiqianFixes():Void {
		var sp = span(0, 1);
		var intTy:IrType = TInt(32);
		var helperCls:IrClassDecl = {
			typeId: 301,
			fullName: "pkg.a.Helper",
			pack: ["pkg", "a"],
			name: "Helper",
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
			statics: [],
			declOrder: 0,
			span: sp
		};
		var userCls:IrClassDecl = {
			typeId: 302,
			fullName: "pkg.b.User",
			pack: ["pkg", "b"],
			name: "User",
			meta: [],
			metaFlags: 0,
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [
				{
					name: "count",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: true,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: intTy,
					kind: IFKVar(true, true),
					init: null,
					declOrder: 0,
					span: sp
				},
				{
					name: "helper",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: true,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TClass("pkg.a.Helper", []),
					kind: IFKVar(true, true),
					init: null,
					declOrder: 1,
					span: sp
				}
			],
			statics: [
				{
					name: "MAX_COUNT",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: true,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: intTy,
					kind: IFKVar(true, true),
					init: mkExpr(EConst(ICInt(10)), intTy),
					declOrder: 0,
					span: sp
				}
			],
			declOrder: 0,
			span: sp
		};
		var testCls:IrClassDecl = {
			typeId: 303,
			fullName: "pkg.b.UserTest",
			pack: ["pkg", "b"],
			name: "UserTest",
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
			statics: [
				{
					name: "checksCount",
					meta: [{name: ":test", params: []}],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([], TVoid),
					kind: IFKMethod({args: [], retTy: TVoid, body: mkExpr(EBlock([]), TVoid), span: sp}),
					init: null,
					declOrder: 0,
					span: sp
				},
				{
					name: "checksDesc",
					meta: [{name: ":test", params: ["with description"]}],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([], TVoid),
					kind: IFKMethod({args: [], retTy: TVoid, body: mkExpr(EBlock([]), TVoid), span: sp}),
					init: null,
					declOrder: 1,
					span: sp
				}
			],
			declOrder: 0,
			span: sp
		};
		var modA = mkMod("pkg.a.Helper", [IDClass(helperCls)]);
		var modB = mkMod("pkg.b.User", [IDClass(userCls)]);
		var modT = mkMod("pkg.b.UserTest", [IDClass(testCls)]);
		var ctx = mkCtx("out");
		var sink = new EmitSink();
		DartCompiler.emit(new IrView(mkProgram([modA, modB, modT])), ctx, sink);

		var userDart = sink.get("lib/pkg/b/user.dart");
		assert(userDart != null, "emits lib/pkg/b/user.dart");
		if (userDart != null) {
			assert(contains(userDart, "import '../a/helper.dart';"), "emits cross-module import for pkg.a.Helper, got:\n" + userDart);
			assert(contains(userDart, "final int count;"), "instance const field lowered to final, got:\n" + userDart);
			assert(!contains(userDart, "\n  const int count;"), "never emits const on instance field");
			assert(contains(userDart, "static const int MAX_COUNT = 10;"), "static const with init preserved");
		}
		var mainDart = sink.get("test/main.dart");
		assert(mainDart != null, "emits test/main.dart");
		if (mainDart != null) {
			assert(contains(mainDart, "user_test.UserTest.checksCount()"), "test/main.dart calls class-qualified static test method, got:\n" + mainDart);
			assert(contains(mainDart, "test_host.run('pkg.b.UserTest.checksCount', 'pkg.b.UserTest.checksCount'"), "test/main.dart emits bare id as runnerName when @:test has no description, got:\n" + mainDart);
			assert(contains(mainDart, "test_host.run('pkg.b.UserTest.checksDesc', 'pkg.b.UserTest.checksDesc: with description'"), "test/main.dart emits id + ': ' + desc as runnerName when @:test has a description, got:\n" + mainDart);
		}
	}

	static function testExternSkippedAndUnusedCatchOmitted():Void {
		var sp:IrSpan = {fileIdx: 0, start: 0, end: 1, line: 1, col: 1};
		var intTy = TInt(32);
		var strTy = TString;
		var okVar = mkVar(1, "ok", intTy, true);
		var errUnused = mkVar(2, "e", strTy, false);
		var errUsed = mkVar(3, "e", strTy, false);
		var caughtVar = mkVar(4, "caught", strTy, true);

		var tryUnused = mkExpr(ETry(
			mkExpr(EBinOp(BOAssign, mkExpr(ELocal(okVar), intTy), mkExpr(EConst(ICInt(1)), intTy)), intTy),
			[{
				local: errUnused,
				body: mkExpr(EBinOp(BOAssign, mkExpr(ELocal(okVar), intTy), mkExpr(EConst(ICInt(-1)), intTy)), intTy),
				span: sp
			}]
		), TVoid);
		var tryUsed = mkExpr(ETry(
			mkExpr(EBinOp(BOAssign, mkExpr(ELocal(caughtVar), strTy), mkExpr(EConst(ICString("ok")), strTy)), strTy),
			[{
				local: errUsed,
				body: mkExpr(EBinOp(BOAssign, mkExpr(ELocal(caughtVar), strTy), mkExpr(ELocal(errUsed), strTy)), strTy),
				span: sp
			}]
		), TVoid);
		var cls:IrClassDecl = {
			typeId: 401,
			fullName: "pkg.c.TryExtern",
			pack: ["pkg", "c"],
			name: "TryExtern",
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
			statics: [
				{
					name: "check",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([], strTy),
					kind: IFKMethod({
						args: [],
						retTy: strTy,
						body: mkExpr(EBlock([
							mkExpr(EVar(okVar, mkExpr(EConst(ICInt(0)), intTy)), TVoid),
							tryUnused,
							mkExpr(EVar(caughtVar, mkExpr(EConst(ICString("none")), strTy)), TVoid),
							tryUsed,
							mkExpr(EReturn(mkExpr(ELocal(caughtVar), strTy)), TVoid)
						]), strTy),
						span: sp
					}),
					init: null,
					declOrder: 0,
					span: sp
				}
			],
			declOrder: 0,
			span: sp
		};
		var mod:IrModule = {
			name: "pkg.c.TryExtern",
			filePath: "src/pkg/c/TryExtern.hx",
			fileIdx: 0,
			imports: ["__extern__"],
			decls: [IDClass(cls)],
			dataTables: [],
			span: sp
		};
		var ctx = mkCtx("out");
		var sink = new EmitSink();
		DartCompiler.emit(new IrView(mkProgram([mod])), ctx, sink);

		var emitted = sink.get("lib/pkg/c/try_extern.dart");
		assert(emitted != null, "emits lib/pkg/c/try_extern.dart");
		if (emitted != null) {
			assert(!contains(emitted, "__extern__"), "skips __extern__ import, got:\n" + emitted);
			assert(contains(emitted, "} on String {"), "omits unused catch variable on typed catch, got:\n" + emitted);
			assert(contains(emitted, "} on String catch (e) {"), "keeps used catch variable on typed catch, got:\n" + emitted);
		}
	}

	static function testWaveBDartFixes():Void {
		var sp = span(0, 1);
		var intTy = TInt(32);
		var nullIntTy = TNull(intTy);
		var toneTy = TEnum("pkg.w.Tone", []);
		var toneEnum:IrEnumDecl = {
			typeId: 100,
			name: "Tone",
			fullName: "pkg.w.Tone",
			pack: ["pkg", "w"],
			meta: [],
			metaFlags: 0,
			reprRole: RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "Flat", index: 0, args: [], ty: toneTy, declOrder: 0, span: sp},
				{name: "Rise", index: 1, args: [], ty: toneTy, declOrder: 1, span: sp}
			],
			declOrder: 0,
			span: sp
		};
		var vTone = mkVar(1, "t", toneTy);
		var vLimit = mkVar(2, "limit", nullIntTy);
		var clsTy = TClass("pkg.w.Cfg", []);
		var vThis = mkExpr(EConst(ICThis), clsTy);
		var limitField = mkExpr(EField(vThis, "limit", false), intTy);
		var ctorBody = mkExpr(EBlock([
			mkExpr(EBinOp(BOAssign, limitField, mkExpr(EIf(
				mkExpr(EBinOp(BOEq, mkExpr(ELocal(vLimit), nullIntTy), mkExpr(EConst(ICNull), nullIntTy)), TBool),
				mkExpr(EConst(ICInt(10)), intTy),
				mkExpr(ELocal(vLimit), intTy)
			), intTy)), intTy)
		]), TVoid);
		var tagFnBody = mkExpr(ESwitch(
			mkExpr(EEnumIndex(mkExpr(ELocal(vTone), toneTy)), intTy),
			[
				{values: [mkExpr(EEnumIndex(mkExpr(EConst(ICInt(0)), intTy)), intTy)], body: mkExpr(EReturn(mkExpr(EConst(ICInt(0)), intTy)), intTy), span: sp},
				{values: [mkExpr(EEnumIndex(mkExpr(EConst(ICInt(1)), intTy)), intTy)], body: mkExpr(EReturn(mkExpr(EConst(ICInt(1)), intTy)), intTy), span: sp}
			],
			null,
			false
		), intTy);
		var cls:IrClassDecl = {
			typeId: 101,
			name: "Cfg",
			fullName: "pkg.w.Cfg",
			pack: ["pkg", "w"],
			meta: [],
			metaFlags: 0,
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: {
				name: "new",
				meta: [],
				isPublic: true,
				isStatic: false,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn([{name: "limit", ty: nullIntTy, isOptional: true}], TVoid),
				kind: IFKMethod({args: [vLimit], retTy: TVoid, body: ctorBody, span: sp}),
				init: null,
				declOrder: 0,
				span: sp
			},
			fields: [{
				name: "limit",
				meta: [],
				isPublic: true,
				isStatic: false,
				isFinal: true,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: intTy,
				kind: IFKVar(true, false),
				init: null,
				declOrder: 0,
				span: sp
			}],
			statics: [{
				name: "tag",
				meta: [],
				isPublic: true,
				isStatic: true,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn([{name: "t", ty: toneTy, isOptional: false}], intTy),
				kind: IFKMethod({args: [vTone], retTy: intTy, body: tagFnBody, span: sp}),
				init: null,
				declOrder: 0,
				span: sp
			}],
			declOrder: 1,
			span: sp
		};
		var mod:IrModule = {
			name: "pkg.w.Cfg",
			filePath: "src/pkg/w/Cfg.hx",
			fileIdx: 0,
			imports: [],
			decls: [IDEnum(toneEnum), IDClass(cls)],
			dataTables: [],
			span: sp
		};
		var ctx = mkCtx("out");
		var sink = new EmitSink();
		DartCompiler.emit(new IrView(mkProgram([mod])), ctx, sink);

		var emitted = sink.get("lib/pkg/w/cfg.dart");
		assert(emitted != null, "emits lib/pkg/w/cfg.dart");
		if (emitted != null) {
			assert(contains(emitted, "case 0:") && !contains(emitted, "0.index"), "enum index switch emits case 0: not 0.index, got:\n" + emitted);
			assert(contains(emitted, "Cfg([int? limit])"), "trailing nullable ctor param is optional positional [int? limit], got:\n" + emitted);
			assert(!contains(emitted, "final int limit;"), "final field assigned in ctor body becomes mutable, got:\n" + emitted);
		}
	}

	static function testWaveCRuntimeFixes():Void {
		// 1. Runtime SortedMap / SortedSet default comparator uses _compareSortedKeys (no unsafe Comparable cast).
		var rt = DartRuntime.SOURCE;
		assert(contains(rt, "int _compareSortedKeys<K>(K a, K b)"), "runtime defines _compareSortedKeys");
		assert(contains(rt, "compare ?? _compareSortedKeys<K>"), "SortedMap/SortedSet default to _compareSortedKeys");
		assert(!contains(rt, "(a as Comparable<Object?>).compareTo(b)"), "runtime avoids unconditional Comparable cast");

		// 2. DartPrinterDecl overrides enum toString() => name and emits Dart getters for Haxe get_<field>() accessors.
		var sp:IrSpan = {fileIdx: 0, start: 0, end: 0, line: 0, col: 0};
		var intTy = TInt(32);
		var roleTy = TEnum("pkg.c.FontRole", []);
		var roleEnum:IrEnumDecl = {
			typeId: 200,
			name: "FontRole",
			fullName: "pkg.c.FontRole",
			pack: ["pkg", "c"],
			meta: [],
			metaFlags: 0,
			reprRole: RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "WesternText", index: 0, args: [], ty: roleTy, declOrder: 0, span: sp},
				{name: "CjkText", index: 1, args: [], ty: roleTy, declOrder: 1, span: sp}
			],
			declOrder: 0,
			span: sp
		};
		var rangeCls:IrClassDecl = {
			typeId: 201,
			name: "SpanRange",
			fullName: "pkg.c.SpanRange",
			pack: ["pkg", "c"],
			meta: [],
			metaFlags: 0,
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [
				{
					name: "start",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: true,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: intTy,
					kind: IFKVar(true, false),
					init: null,
					declOrder: 0,
					span: sp
				},
				{
					name: "length",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: intTy,
					kind: IFKVar(false, false),
					init: null,
					declOrder: 1,
					span: sp
				},
				{
					name: "get_length",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([], intTy),
					kind: IFKMethod({
						args: [],
						retTy: intTy,
						body: mkExpr(EReturn(mkExpr(EConst(ICInt(0)), intTy)), intTy),
						span: sp
					}),
					init: null,
					declOrder: 2,
					span: sp
				}
			],
			statics: [],
			declOrder: 1,
			span: sp
		};
		var mod:IrModule = {
			name: "pkg.c.SpanRange",
			filePath: "src/pkg/c/SpanRange.hx",
			fileIdx: 0,
			imports: [],
			decls: [IDEnum(roleEnum), IDClass(rangeCls)],
			dataTables: [],
			span: sp
		};
		var sink = new EmitSink();
		DartCompiler.emit(new IrView(mkProgram([mod])), mkCtx("out"), sink);
		var emitted = sink.get("lib/pkg/c/span_range.dart");
		assert(emitted != null, "emits lib/pkg/c/span_range.dart");
		if (emitted != null) {
			assert(contains(emitted, "String toString() => name;"), "unit enum overrides toString() => name, got:\n" + emitted);
			assert(contains(emitted, "int get length => get_length();"), "property with get_<field>() emits Dart getter, got:\n" + emitted);
			assert(!contains(emitted, "late int length;"), "property with get_<field>() does not emit late field, got:\n" + emitted);
		}
	}

	static function testWaveDZeroFailures():Void {
		// 1. Runtime helpers for in-place listReverse, value equality/hashing, and BoringComparable sorting.
		var rt = DartRuntime.SOURCE;
		assert(contains(rt, "void listReverse<T>(List<T> list)"), "runtime defines in-place listReverse");
		assert(contains(rt, "bool boringValueEquals(Object? a, Object? b)"), "runtime defines boringValueEquals");
		assert(contains(rt, "int boringValueHash(Object? v)"), "runtime defines boringValueHash");
		assert(contains(rt, "abstract interface class BoringComparable"), "runtime defines BoringComparable");
		assert(contains(rt, "int boringValueCompare(Object? a, Object? b)"), "runtime defines boringValueCompare");
		assert(contains(rt, "return boringValueCompare(a, b);"), "_compareSortedKeys delegates to boringValueCompare");

		// 2. @:dataClass emits operator ==, hashCode, implements runtime.BoringComparable, and boringCompareTo.
		// 3. Array.slice -> runtime.listSlice, Array.reverse -> runtime.listReverse.
		// 4. Calling a method with an optional non-null param with defaultExpr using a nullable arg emits ?? not !.
		var sp:IrSpan = {fileIdx: 0, start: 0, end: 0, line: 0, col: 0};
		var intTy = TInt(32);
		var boolTy = TBool;
		var arrIntTy = TClass("Array", [intTy]);
		var optBoolTy = TNull(boolTy);
		var dataTy = TClass("pkg.d.Pair", []);

		var vArr = mkVar(300, "xs", arrIntTy);
		var vOpt = mkVar(301, "flag", optBoolTy);
		var vFlagParam = mkVar(302, "push", boolTy);
		vFlagParam.defaultExpr = mkExpr(EConst(ICBool(false)), boolTy);

		var sliceCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ELocal(vArr), arrIntTy), "slice", false), TFn([{name: "pos", ty: intTy, isOptional: false}, {name: "end", ty: intTy, isOptional: true}], arrIntTy)),
				[mkExpr(EConst(ICInt(0)), intTy), mkExpr(EConst(ICInt(20)), intTy)]
			),
			arrIntTy
		);
		var safeSliceCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ELocal(vArr), arrIntTy), "slice", false), TNull(TFn([{name: "pos", ty: intTy, isOptional: false}, {name: "end", ty: intTy, isOptional: true}], arrIntTy))),
				[mkExpr(EConst(ICInt(1)), intTy), mkExpr(EConst(ICInt(3)), intTy)]
			),
			arrIntTy
		);
		var reverseCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ELocal(vArr), arrIntTy), "reverse", false), TFn([], arrIntTy)),
				[]
			),
			arrIntTy
		);
		var helperCall = mkExpr(
			ECall(
				mkExpr(EField(mkExpr(ETypeExpr("pkg.d.Pair"), dataTy), "helper", true), TFn([{name: "push", ty: boolTy, isOptional: true}], boolTy)),
				[mkExpr(ELocal(vOpt), optBoolTy)]
			),
			boolTy
		);

		var pairCls:IrClassDecl = {
			typeId: 300,
			name: "Pair",
			fullName: "pkg.d.Pair",
			pack: ["pkg", "d"],
			meta: [],
			metaFlags: DeclMetaFlags.DATA_CLASS,
			reprRole: RRDataClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [
				{
					name: "start",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: true,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: intTy,
					kind: IFKVar(true, false),
					init: null,
					declOrder: 0,
					span: sp
				},
				{
					name: "end",
					meta: [],
					isPublic: true,
					isStatic: false,
					isFinal: true,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: intTy,
					kind: IFKVar(true, false),
					init: null,
					declOrder: 1,
					span: sp
				}
			],
			statics: [
				{
					name: "helper",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{name: "push", ty: boolTy, isOptional: true}], boolTy),
					kind: IFKMethod({
						args: [vFlagParam],
						retTy: boolTy,
						body: mkExpr(EReturn(mkExpr(ELocal(vFlagParam), boolTy)), boolTy),
						span: sp
					}),
					init: null,
					declOrder: 0,
					span: sp
				},
				{
					name: "exercise",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{name: "xs", ty: arrIntTy, isOptional: false}, {name: "flag", ty: optBoolTy, isOptional: false}], boolTy),
					kind: IFKMethod({
						args: [vArr, vOpt],
						retTy: boolTy,
						body: mkExpr(EBlock([
							reverseCall,
							mkExpr(EVar(mkVar(303, "sub", arrIntTy), sliceCall), TVoid),
							mkExpr(EVar(mkVar(304, "safeSub", arrIntTy), safeSliceCall), TVoid),
							mkExpr(EReturn(helperCall), boolTy)
						]), boolTy),
						span: sp
					}),
					init: null,
					declOrder: 1,
					span: sp
				}
			],
			declOrder: 0,
			span: sp
		};
		var mod:IrModule = {
			name: "pkg.d.Pair",
			filePath: "src/pkg/d/Pair.hx",
			fileIdx: 0,
			imports: [],
			decls: [IDClass(pairCls)],
			dataTables: [],
			span: sp
		};
		var sink = new EmitSink();
		DartCompiler.emit(new IrView(mkProgram([mod])), mkCtx("out"), sink);
		var emitted = sink.get("lib/pkg/d/pair.dart");
		assert(emitted != null, "emits lib/pkg/d/pair.dart");
		if (emitted != null) {
			assert(contains(emitted, "implements runtime.BoringComparable"), "dataClass implements runtime.BoringComparable, got:\n" + emitted);
			assert(contains(emitted, "bool operator ==(Object other)"), "dataClass emits operator ==, got:\n" + emitted);
			assert(contains(emitted, "int get hashCode => Object.hash("), "dataClass emits Object.hash hashCode, got:\n" + emitted);
			assert(contains(emitted, "int boringCompareTo(Object? other)"), "dataClass emits boringCompareTo, got:\n" + emitted);
			assert(contains(emitted, "runtime.boringValueCompare(this.start, other.start)"), "boringCompareTo compares start field, got:\n" + emitted);
			assert(contains(emitted, "runtime.listSlice("), "Array.slice lowers to runtime.listSlice, got:\n" + emitted);
			assert(contains(emitted, "runtime.listSlice(xs, 1, 3)") && !contains(emitted, ".slice("), "Nullable safe-call Array.slice lowers to runtime.listSlice, got:\n" + emitted);
			assert(contains(emitted, "runtime.listReverse("), "Array.reverse lowers to runtime.listReverse, got:\n" + emitted);
			assert(contains(emitted, "flag ?? false"), "nullable arg for optional non-null param with default uses ??, got:\n" + emitted);
			assert(!contains(emitted, "flag!"), "nullable arg for optional non-null param with default does not emit !, got:\n" + emitted);
		}
		assert(!contains(DartRuntime.SOURCE, "toStringAsFixed(6)"), "DartRuntime.formatFloat does not round via toStringAsFixed(6)");
		assert(contains(DartRuntime.SOURCE, "var s = v.toString();") && contains(DartRuntime.SOURCE, "if (s.endsWith('.0'))"), "DartRuntime.formatFloat uses shortest round-trip v.toString() and strips .0");
		assert(!contains(DartRuntime.SOURCE, "final zwj = prev == 0x200D || cp == 0x200D;"), "DartRuntime.Graphemes does not unconditionally suppress breaks around ZWJ");
		assert(contains(DartRuntime.SOURCE, "_isExtendedPictographic(") && contains(DartRuntime.SOURCE, "emojiZwj = epState == 2 && _isExtendedPictographic(cp);"), "DartRuntime.Graphemes implements GB9 + GB11 ZWJ sequence tracking");
	}

	static function testAliasAndWidenedNullableScoping():Void {
		var sp = span(0, 1);
		var intTy = TInt(32);
		var boolTy = TBool;
		var strTy = TString;
		var nullStrTy = TNull(strTy);
		var fooTy = TClass("pkg.d.Foo", []);
		var arrIntTy = TClass("Array", [intTy]);

		var fooCls:IrClassDecl = {
			typeId: 700,
			name: "Foo",
			fullName: "pkg.d.Foo",
			pack: ["pkg", "d"],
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
			statics: [],
			declOrder: 0,
			span: sp
		};

		// Widened nullable local in one branch must not leak '!' into sibling branch
		var vFlag = mkVar(701, "flag", boolTy);
		var vX1 = mkVar(702, "x", nullStrTy);
		var vX2 = mkVar(703, "x", nullStrTy);
		var vLen1 = mkVar(704, "a", intTy);
		var vLen2 = mkVar(705, "b", intTy);
		var widenBranchFn:IrField = {
			name: "branchNull",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([{name: "flag", ty: boolTy, isOptional: false}], intTy),
			kind: IFKMethod({
				args: [vFlag],
				retTy: intTy,
				body: mkExpr(EIf(
					mkExpr(ELocal(vFlag), boolTy),
					mkExpr(EBlock([
						mkExpr(EVar(vX1, mkExpr(EConst(ICNull), nullStrTy)), TVoid),
						mkExpr(EReturn(mkExpr(EField(mkExpr(ELocal(vX1), nullStrTy), "length", false), intTy)), intTy)
					]), intTy),
					mkExpr(EBlock([
						mkExpr(EVar(vX2, mkExpr(EConst(ICString("hi")), strTy)), TVoid),
						mkExpr(EReturn(mkExpr(EField(mkExpr(ELocal(vX2), strTy), "length", false), intTy)), intTy)
					]), intTy)
				), intTy),
				span: sp
			}),
			init: null,
			declOrder: 0,
			span: sp
		};

		// Alias to mutable local Foo must NOT be inlined/deleted
		var vFooLocal = mkVar(710, "Foo", fooTy);
		var vAliasMutable = mkVar(711, "a", fooTy);
		var aliasLocalFn:IrField = {
			name: "keepMutableAlias",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([], fooTy),
			kind: IFKMethod({
				args: [],
				retTy: fooTy,
				body: mkExpr(EBlock([
					mkExpr(EVar(vFooLocal, mkExpr(ENew("pkg.d.Foo", [], []), fooTy)), TVoid),
					mkExpr(EVar(vAliasMutable, mkExpr(ELocal(vFooLocal), fooTy)), TVoid),
					mkExpr(EReturn(mkExpr(ELocal(vAliasMutable), fooTy)), fooTy)
				]), fooTy),
				span: sp
			}),
			init: null,
			declOrder: 1,
			span: sp
		};

		var mod:IrModule = {
			name: "pkg.d.ScopeAudit",
			filePath: "src/pkg/d/ScopeAudit.hx",
			fileIdx: 0,
			imports: [],
			decls: [IDClass(fooCls), IDClass({
				typeId: 701,
				name: "ScopeAudit",
				fullName: "pkg.d.ScopeAudit",
				pack: ["pkg", "d"],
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
				statics: [widenBranchFn, aliasLocalFn],
				declOrder: 1,
				span: sp
			})],
			dataTables: [],
			span: sp
		};
		var sink = new EmitSink();
		DartCompiler.emit(new IrView(mkProgram([mod])), mkCtx("out"), sink);
		var emitted = sink.get("lib/pkg/d/scope_audit.dart");
		assert(emitted != null, "emits lib/pkg/d/scope_audit.dart");
		if (emitted != null) {
			var parts = emitted.split("} else {");
			assert(parts.length >= 2, "branchNull emits if/else branches");
			if (parts.length >= 2) {
				assert(!contains(parts[1], "x!"), "sibling else branch with non-null-init local x does not get polluted with x!, got:\n" + parts[1]);
			}
			assert(contains(emitted, "final Foo a = Foo;") || contains(emitted, "var a = Foo;") || contains(emitted, "final a = Foo;"), "alias to local variable Foo is preserved, got:\n" + emitted);
		}
	}

	static function testCollidingPrefixUsesActiveImports():Void {
		var ctx = mkCtx();
		var imports = new DartImports("app.Main", ctx);
		var p1 = imports.prefixOf("a.Util");
		var p2 = imports.prefixOf("b.Util");
		assert(p1 == "util", "first module with stem Util gets prefix util, got: " + p1);
		assert(p2 == "util2", "second module with stem Util gets disambiguated prefix util2, got: " + p2);
		DartImports.setModuleCollisions("app.Main", ["Helper"], imports);
		assert(DartImports.qualifyPrefixIfColliding("a.Util", "Helper") == "util", "colliding symbol in a.Util resolves to util");
		assert(DartImports.qualifyPrefixIfColliding("b.Util", "Helper") == "util2", "colliding symbol in b.Util resolves to disambiguated util2");
		assert(DartImports.qualifyPrefixIfColliding("b.Util", "Other") == null, "non-colliding symbol returns null");
		DartImports.setModuleCollisions("", []);

		// End-to-end DartCompiler.emit verification for same-stem modules pkg1.Util and pkg2.Util
		var sp = span(0, 1);
		var intTy = IrType.TInt(32);
		var mkUtilMod = function(typeId:Int, modName:String, pack:Array<String>, val:Int):IrModule {
			var cls:IrClassDecl = {
				typeId: typeId,
				name: "Util",
				fullName: modName,
				pack: pack,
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
				statics: [{
					name: "foo",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([], intTy),
					kind: IFKMethod({
						args: [],
						retTy: intTy,
						body: mkExpr(EReturn(mkExpr(EConst(ICInt(val)), intTy)), intTy),
						span: sp
					}),
					init: null,
					declOrder: 0,
					span: sp
				}],
				declOrder: 0,
				span: sp
			};
			return {
				name: modName,
				filePath: "src/" + pack.join("/") + "/Util.hx",
				fileIdx: 0,
				imports: [],
				decls: [IDClass(cls)],
				dataTables: [],
				span: sp
			};
		};
		var m1 = mkUtilMod(901, "pkg1.Util", ["pkg1"], 1);
		var m2 = mkUtilMod(902, "pkg2.Util", ["pkg2"], 2);
		var call1 = mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("pkg1.Util"), TTypeRef(TClass("pkg1.Util", []))), "foo", true), TFn([], intTy)), []), intTy);
		var call2 = mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("pkg2.Util"), TTypeRef(TClass("pkg2.Util", []))), "foo", true), TFn([], intTy)), []), intTy);
		var mainCls:IrClassDecl = {
			typeId: 903,
			name: "Main",
			fullName: "app.Main",
			pack: ["app"],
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
			statics: [{
				name: "run",
				meta: [],
				isPublic: true,
				isStatic: true,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn([], intTy),
				kind: IFKMethod({
					args: [],
					retTy: intTy,
					body: mkExpr(EReturn(mkExpr(EBinOp(BOAdd, call1, call2), intTy)), intTy),
					span: sp
				}),
				init: null,
				declOrder: 0,
				span: sp
			}],
			declOrder: 0,
			span: sp
		};
		var mainMod:IrModule = {
			name: "app.Main",
			filePath: "src/app/Main.hx",
			fileIdx: 0,
			imports: ["pkg1.Util", "pkg2.Util"],
			decls: [IDClass(mainCls)],
			dataTables: [],
			span: sp
		};
		var sink = new EmitSink();
		DartCompiler.emit(new IrView(mkProgram([m1, m2, mainMod])), mkCtx("out"), sink);
		var emittedMain = sink.get("lib/app/main.dart");
		assert(emittedMain != null, "emits lib/app/main.dart for colliding Util modules");
		if (emittedMain != null) {
			assert(contains(emittedMain, "util.Util.foo()"), "e2e colliding import calls util.Util.foo(), got:\n" + emittedMain);
			assert(contains(emittedMain, "util2.Util.foo()"), "e2e colliding import calls util2.Util.foo(), got:\n" + emittedMain);
			assert(contains(emittedMain, "as util;"), "e2e colliding import declares alias util, got:\n" + emittedMain);
			assert(contains(emittedMain, "as util2;"), "e2e colliding import declares alias util2, got:\n" + emittedMain);
		}
	}

	static function testCollidingUnitEnumAndExtensionReceiverPrefixes():Void {
		var sp = span(0, 1);
		var intTy = IrType.TInt(32);

		// 1. Same-stem modules each declaring a unit enum registered in main()
		var mkEnumMod = function(typeId:Int, modName:String, pack:Array<String>, ctorName:String):IrModule {
			var en:IrEnumDecl = {
				typeId: typeId,
				name: "Foo",
				fullName: modName,
				pack: pack,
				metaFlags: 0,
				meta: [],
				reprRole: RREnum,
				capFlags: 0,
				typeParams: [],
				ctors: [{name: ctorName, index: 0, args: [], ty: TEnum(modName, []), declOrder: 0, span: sp}],
				declOrder: 0,
				span: sp
			};
			return {
				name: modName,
				filePath: "src/" + pack.join("/") + "/Foo.beep",
				fileIdx: 0,
				imports: [],
				decls: [IDEnum(en)],
				dataTables: [],
				span: sp
			};
		};
		var emA = mkEnumMod(911, "pkgA.Foo", ["pkgA"], "Alpha");
		var emB = mkEnumMod(912, "pkgB.Foo", ["pkgB"], "Beta");
		var mainCls:IrClassDecl = {
			typeId: 913,
			name: "Main",
			fullName: "app.Main",
			pack: ["app"],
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
			statics: [{
				name: "main",
				meta: [],
				isPublic: true,
				isStatic: true,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn([], IrType.TVoid),
				kind: IFKMethod({
					args: [],
					retTy: IrType.TVoid,
					body: mkExpr(EBlock([]), IrType.TVoid),
					span: sp
				}),
				init: null,
				declOrder: 0,
				span: sp
			}],
			declOrder: 0,
			span: sp
		};
		var mainMod:IrModule = {
			name: "app.Main",
			filePath: "src/app/Main.beep",
			fileIdx: 0,
			imports: [],
			decls: [IDClass(mainCls)],
			dataTables: [],
			span: sp
		};
		var enumSink = new EmitSink();
		DartCompiler.emit(new IrView(mkProgram([emA, emB, mainMod])), mkCtx("out"), enumSink);
		var emittedMain = enumSink.get("lib/app/main.dart");
		assert(emittedMain != null, "emits lib/app/main.dart for colliding unit enum registration");
		if (emittedMain != null) {
			assert(contains(emittedMain, "EnumRecord.registerEnum('pkgA.Foo', foo.Foo.values);"), "registers pkgA.Foo with prefix foo, got:\n" + emittedMain);
			assert(contains(emittedMain, "EnumRecord.registerEnum('pkgB.Foo', foo2.Foo.values);"), "registers pkgB.Foo with disambiguated prefix foo2, got:\n" + emittedMain);
			assert(contains(emittedMain, "as foo;"), "unit enum registration imports alias foo, got:\n" + emittedMain);
			assert(contains(emittedMain, "as foo2;"), "unit enum registration imports alias foo2, got:\n" + emittedMain);
		}

		// 2. Same-stem modules used as cross-module @:extension receiver types
		var mkEmptyClassMod = function(typeId:Int, modName:String, pack:Array<String>):IrModule {
			var cls:IrClassDecl = {
				typeId: typeId,
				name: "Foo",
				fullName: modName,
				pack: pack,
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
				statics: [],
				declOrder: 0,
				span: sp
			};
			return {
				name: modName,
				filePath: "src/" + pack.join("/") + "/Foo.hx",
				fileIdx: 0,
				imports: [],
				decls: [IDClass(cls)],
				dataTables: [],
				span: sp
			};
		};
		var rA = mkEmptyClassMod(921, "pkgA.Foo", ["pkgA"]);
		var rB = mkEmptyClassMod(922, "pkgB.Foo", ["pkgB"]);
		var tyA = IrType.TClass("pkgA.Foo", []);
		var tyB = IrType.TClass("pkgB.Foo", []);
		var extCls:IrClassDecl = {
			typeId: 923,
			name: "Exts",
			fullName: "app.Exts",
			pack: ["app"],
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
			statics: [
				{
					name: "valA",
					meta: [{name: ":extension", params: []}],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{name: "self", ty: tyA, isOptional: false}], intTy),
					kind: IFKMethod({
						args: [mkVar(1, "self", tyA)],
						retTy: intTy,
						body: mkExpr(EReturn(mkExpr(EConst(ICInt(1)), intTy)), intTy),
						span: sp
					}),
					init: null,
					declOrder: 0,
					span: sp
				},
				{
					name: "valB",
					meta: [{name: ":extension", params: []}],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([{name: "self", ty: tyB, isOptional: false}], intTy),
					kind: IFKMethod({
						args: [mkVar(2, "self", tyB)],
						retTy: intTy,
						body: mkExpr(EReturn(mkExpr(EConst(ICInt(2)), intTy)), intTy),
						span: sp
					}),
					init: null,
					declOrder: 1,
					span: sp
				}
			],
			declOrder: 0,
			span: sp
		};
		var extMod:IrModule = {
			name: "app.Exts",
			filePath: "src/app/Exts.hx",
			fileIdx: 0,
			imports: ["pkgA.Foo", "pkgB.Foo"],
			decls: [IDClass(extCls)],
			dataTables: [],
			span: sp
		};
		var extSink = new EmitSink();
		DartCompiler.emit(new IrView(mkProgram([rA, rB, extMod])), mkCtx("out"), extSink);
		var emittedExts = extSink.get("lib/app/exts.dart");
		assert(emittedExts != null, "emits lib/app/exts.dart for colliding extension receivers");
		if (emittedExts != null) {
			assert(contains(emittedExts, "on foo.Foo"), "extension receiver for pkgA.Foo uses prefix foo, got:\n" + emittedExts);
			assert(contains(emittedExts, "on foo2.Foo"), "extension receiver for pkgB.Foo uses disambiguated prefix foo2, got:\n" + emittedExts);
		}

		// 3. @:extension on std.Result must not emit empty/bogus prefix (.Result / result.Result)
		var resTy = IrType.TEnum("std.Result", [intTy, IrType.TString]);
		var resExtCls:IrClassDecl = {
			typeId: 931,
			name: "ResExts",
			fullName: "app.ResExts",
			pack: ["app"],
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
			statics: [{
				name: "tag",
				meta: [{name: ":extension", params: []}],
				isPublic: true,
				isStatic: true,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn([{name: "self", ty: resTy, isOptional: false}], intTy),
				kind: IFKMethod({
					args: [mkVar(1, "self", resTy)],
					retTy: intTy,
					body: mkExpr(EReturn(mkExpr(EConst(ICInt(0)), intTy)), intTy),
					span: sp
				}),
				init: null,
				declOrder: 0,
				span: sp
			}],
			declOrder: 0,
			span: sp
		};
		var resExtMod:IrModule = {
			name: "app.ResExts",
			filePath: "src/app/ResExts.hx",
			fileIdx: 0,
			imports: ["std.Result"],
			decls: [IDClass(resExtCls)],
			dataTables: [],
			span: sp
		};
		var resSink = new EmitSink();
		DartCompiler.emit(new IrView(mkProgram([resExtMod])), mkCtx("out"), resSink);
		var emittedResExts = resSink.get("lib/app/res_exts.dart");
		assert(emittedResExts != null, "emits lib/app/res_exts.dart for std.Result extension");
		if (emittedResExts != null) {
			assert(!contains(emittedResExts, "on ."), "std.Result extension must not emit empty dot prefix, got:\n" + emittedResExts);
			assert(!contains(emittedResExts, "on result."), "std.Result extension must not emit bogus result. prefix, got:\n" + emittedResExts);
			assert(contains(emittedResExts, "on BoringResult<"), "std.Result extension keeps bare BoringResult type, got:\n" + emittedResExts);
		}
		assert(DartImports.activePrefixOf("std.Result") == "", "activePrefixOf(std.Result) returns empty string");
	}

	static function testDartRuntimeAndScopingRegressionFixes():Void {
		var sp = span(0, 1);
		var intTy = IrType.TInt(32);
		var strTy = IrType.TString;
		var boolTy = IrType.TBool;
		var ctx = mkCtx("out");

		// 1. DartImports built-in alias reservation + read-only prefix lookup
		var imp = new DartImports("app.Main", ctx);
		imp.reserveName("runtime");
		imp.reserveName("math");
		imp.reserveName("io");
		imp.reserveName("_convert");
		imp.reserveName("fixnum");
		imp.reserveName("platform_host");
		imp.reserveName("test_host");
		imp.reserveName("test_helper");
		assert(imp.prefixOf("pkg.Runtime") == "runtime2", "reserved builtin alias 'runtime' disambiguates business module prefix");
		assert(imp.prefixOf("pkg.Math") == "math2", "reserved builtin alias 'math' disambiguates business module prefix");
		assert(imp.peekPrefixOf("unseen.Mod") == "", "peekPrefixOf returns empty without registering import");
		assert(imp.moduleList().length == 2, "peekPrefixOf does not pollute moduleList");
		DartImports.setModuleCollisions("app.Main", [], imp);
		assert(DartImports.activePrefixOfReadOnly("pkg.Runtime") == "runtime2", "activePrefixOfReadOnly returns already-registered prefix");
		assert(DartImports.activePrefixOfReadOnly("never.Seen") == "", "activePrefixOfReadOnly does not register unknown module");
		assert(imp.moduleList().length == 2, "activePrefixOfReadOnly does not mutate activeImports");
		DartImports.setModuleCollisions("", []);

		// 2-6. End-to-end Dart emission tests for:
		//   - escapeDartIdent("finally") -> finally_
		//   - String.charAt bounds check returning ''
		//   - HashMap.remove using containsKey + remove (not != null)
		//   - Bytes.sub spilling impure start offset to a single temp
		//   - DartAstPasses disambiguating duplicate same-scope SLocal even when init does not reference it
		var mapTy = TClass("haxe.ds.StringMap", [IrType.TNull(intTy)]);
		var bytesTy = TClass("haxe.io.Bytes", []);
		var objTy = TClass("app.Obj", []);
		var objVar = mkVar(1, "obj", objTy);
		var sVar = mkVar(2, "s", strTy);
		var mVar = mkVar(3, "m", mapTy);
		var bVar = mkVar(4, "b", bytesTy);
		var x1Var = mkVar(5, "x", intTy);
		var x2Var = mkVar(6, "x", intTy);

		var objCls:IrClassDecl = {
			typeId: 940,
			name: "Obj",
			fullName: "app.Obj",
			pack: ["app"],
			metaFlags: 0,
			meta: [],
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [{
				name: "finally",
				meta: [],
				isPublic: true,
				isStatic: false,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: intTy,
				kind: IFKVar(false, false),
				init: mkExpr(EConst(ICInt(0)), intTy),
				declOrder: 0,
				span: sp
			}],
			statics: [],
			declOrder: 0,
			span: sp
		};
		var mainCls:IrClassDecl = {
			typeId: 941,
			name: "Regress",
			fullName: "app.Regress",
			pack: ["app"],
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
			statics: [
				{
					name: "nextOff",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([], intTy),
					kind: IFKMethod({
						args: [],
						retTy: intTy,
						body: mkExpr(EReturn(mkExpr(EConst(ICInt(1)), intTy)), intTy),
						span: sp
					}),
					init: null,
					declOrder: 0,
					span: sp
				},
				{
					name: "check",
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: TFn([
						{name: "obj", ty: objTy, isOptional: false},
						{name: "s", ty: strTy, isOptional: false},
						{name: "m", ty: mapTy, isOptional: false},
						{name: "b", ty: bytesTy, isOptional: false}
					], intTy),
					kind: IFKMethod({
						args: [objVar, sVar, mVar, bVar],
						retTy: intTy,
						body: mkExpr(EBlock([
							mkExpr(EField(mkExpr(ELocal(objVar), objTy), "finally", false), intTy),
							mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(sVar), strTy), "charAt", false), TFn([{name: "i", ty: intTy, isOptional: false}], strTy)), [mkExpr(EConst(ICInt(1)), intTy)]), strTy),
							mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(mVar), mapTy), "remove", false), TFn([{name: "k", ty: strTy, isOptional: false}], boolTy)), [mkExpr(EConst(ICString("k")), strTy)]), boolTy),
							mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(bVar), bytesTy), "sub", false), TFn([{name: "pos", ty: intTy, isOptional: false}, {name: "len", ty: intTy, isOptional: false}], bytesTy)), [
								mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("app.Regress"), TFn([], intTy)), "nextOff", true), TFn([], intTy)), []), intTy),
								mkExpr(EConst(ICInt(4)), intTy)
							]), bytesTy),
							mkExpr(EVar(x1Var, mkExpr(EConst(ICInt(1)), intTy)), TVoid),
							mkExpr(EVar(x2Var, mkExpr(EConst(ICInt(2)), intTy)), TVoid),
							mkExpr(EReturn(mkExpr(ELocal(x2Var), intTy)), TVoid)
						]), TVoid),
						span: sp
					}),
					init: null,
					declOrder: 1,
					span: sp
				}
			],
			declOrder: 1,
			span: sp
		};
		var mod:IrModule = {
			name: "app.Regress",
			filePath: "src/app/Regress.hx",
			fileIdx: 0,
			imports: [],
			decls: [IDClass(objCls), IDClass(mainCls)],
			dataTables: [],
			span: sp
		};
		var sink = new EmitSink();
		DartCompiler.emit(new IrView(mkProgram([mod])), mkCtx("out"), sink);
		var emitted = sink.get("lib/app/regress.dart");
		assert(emitted != null, "emits lib/app/regress.dart for regression checks");
		if (emitted != null) {
			assert(contains(emitted, "int finally_ = 0;") && !contains(emitted, "int finally ="),
				"escapeDartIdent escapes Dart keyword 'finally' in field declaration, got:\n" + emitted);
			assert(contains(emitted, "obj.finally_"), "escapeDartIdent escapes Dart keyword 'finally'");
			assert(contains(emitted, "< 0") && contains(emitted, ".length") && contains(emitted, "\"\""),
				"String.charAt emits bounds-safe empty-string fallback, got:\n" + emitted);
			assert(contains(emitted, ".containsKey(") && contains(emitted, ".remove(") && !contains(emitted, "!= null"),
				"HashMap.remove checks containsKey before remove");
			var firstNextOff = emitted.indexOf("Regress.nextOff()");
			assert(firstNextOff >= 0 && emitted.indexOf("Regress.nextOff()", firstNextOff + 1) < 0,
				"Bytes.sub evaluates non-trivial start offset once, got:\n" + emitted);
			assert(contains(emitted, "x__1") || (contains(emitted, "int x = 1;") && !contains(emitted, "int x = 2;")),
				"Duplicate same-scope local does not emit duplicate Dart declaration, got:\n" + emitted);
		}
	}

	static function testDartAuditRegressionFixes():Void {
		assert(
			contains(DartRuntime.SOURCE, "T? listSetGrow<T>(List<T?> list, int index, T? value)"),
			"DartRuntime.listSetGrow uses Dart 3 sound nullable element signature"
		);
		var sp = span(0, 1);
		var intTy = IrType.TInt(32);
		var strTy = IrType.TString;
		var cls:IrClassDecl = {
			typeId: 201,
			name: "Int64Mix",
			fullName: "app.Int64Mix",
			pack: ["app"],
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			meta: [],
			metaFlags: 0,
			capFlags: 0,
			reprRole: RRPlainClass,
			ctor: null,
			fields: [],
			statics: [{
				name: "main",
				meta: [],
				isPublic: true,
				isStatic: true,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn([], TInt(32)),
				kind: IFKMethod({
					args: [],
					retTy: intTy,
					body: mkExpr(EBlock([
						mkExpr(EVar(mkVar(1, "note", strTy), mkExpr(EConst(ICString("fixnum.Int64")), strTy, 1)), TVoid),
						mkExpr(EVar(mkVar(2, "x", IrType.TInt(64)), mkExpr(ECall(
							mkExpr(EField(mkExpr(ETypeExpr("Int64"), IrType.TClass("Int64", []), 2), "make", true), TFn([{name: "h", ty: intTy, isOptional: false}, {name: "l", ty: intTy, isOptional: false}], IrType.TInt(64)), 2),
							[mkExpr(EConst(ICInt(0)), intTy, 2), mkExpr(EConst(ICInt(1)), intTy, 2)]
						), IrType.TInt(64), 2)), TVoid),
						mkExpr(EReturn(mkExpr(EConst(ICInt(0)), intTy, 3)), intTy, 3)
					]), intTy, 1),
					span: sp
				}),
				init: null,
				declOrder: 1,
				span: sp
			}],
			declOrder: 1,
			span: sp
		};
		var mod:IrModule = {
			name: "app.Int64Mix",
			filePath: "src/app/Int64Mix.hx",
			fileIdx: 0,
			imports: [],
			decls: [IDClass(cls)],
			dataTables: [],
			span: sp
		};
		var sink = new EmitSink();
		DartCompiler.emit(new IrView(mkProgram([mod])), mkCtx("out"), sink);
		var emitted = sink.get("lib/app/int64_mix.dart");
		assert(emitted != null, "emits lib/app/int64_mix.dart");
		if (emitted != null) {
			assert(
				contains(emitted, "boring_runtime.dart") || contains(emitted, "runtime.dart"),
				"unqualified Int64 still imports runtime even when 'fixnum.Int64' string appears, got:\n" + emitted
			);
		}
	}

	static function testDartAddSubAndSwitchScopeFixes():Void {
		var sp = span(0, 1);
		var intTy = IrType.TInt(32);
		var strTy = IrType.TString;
		var bufTy = IrType.TClass("std.StringBuf", []);
		var bufVar = mkVar(10, "buf", bufTy);
		var sVar = mkVar(11, "s", strTy);
		var posVar = mkVar(12, "pos", intTy);
		var lenVar = mkVar(13, "len", intTy);

		var mkAddSub = function(args:Array<IrExpr>):IrExpr {
			return mkExpr(ECall(
				mkExpr(EField(mkExpr(ELocal(bufVar), bufTy, 1), "addSub", false), TFn([], IrType.TVoid), 1),
				args
			), IrType.TVoid, 1);
		};
		var cls:IrClassDecl = {
			typeId: 202,
			name: "AddSubProbe",
			fullName: "app.AddSubProbe",
			pack: ["app"],
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			meta: [],
			metaFlags: 0,
			capFlags: 0,
			reprRole: RRPlainClass,
			ctor: null,
			fields: [],
			statics: [{
				name: "run",
				meta: [],
				isPublic: true,
				isStatic: true,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn([
					{name: "s", ty: strTy, isOptional: false},
					{name: "pos", ty: intTy, isOptional: false},
					{name: "len", ty: intTy, isOptional: false}
				], strTy),
				kind: IFKMethod({
					args: [sVar, posVar, lenVar],
					retTy: strTy,
					body: mkExpr(EBlock([
						mkExpr(EVar(bufVar, mkExpr(ENew("std.StringBuf", [], []), bufTy, 1)), IrType.TVoid, 1),
						mkAddSub([mkExpr(ELocal(sVar), strTy, 1), mkExpr(ELocal(posVar), intTy, 1), mkExpr(ELocal(lenVar), intTy, 1)]),
						mkAddSub([mkExpr(ELocal(sVar), strTy, 1), mkExpr(ELocal(posVar), intTy, 1)]),
						mkExpr(EReturn(mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(bufVar), bufTy, 1), "toString", false), TFn([], strTy), 1), []), strTy, 1)), strTy, 1)
					]), strTy, 1),
					span: sp
				}),
				init: null,
				declOrder: 1,
				span: sp
			}],
			declOrder: 1,
			span: sp
		};
		var mod:IrModule = {
			name: "app.AddSubProbe",
			filePath: "src/app/AddSubProbe.hx",
			fileIdx: 0,
			imports: [],
			decls: [IDClass(cls)],
			dataTables: [],
			span: sp
		};
		var sink = new EmitSink();
		DartCompiler.emit(new IrView(mkProgram([mod])), mkCtx("out"), sink);
		var emitted = sink.get("lib/app/add_sub_probe.dart");
		assert(emitted != null, "emits lib/app/add_sub_probe.dart");
		if (emitted != null) {
			assert(contains(emitted, ".write(") && contains(emitted, ".substring("), "StringBuf.addSub lowers to write(s.substring(...)): " + emitted);
			assert(!contains(emitted, ".write(s, pos"), "StringBuf.addSub must not pass multiple args to write(): " + emitted);
		}
	}

	static function testDartAddSubImpurePosAndExtShadowing():Void {
		var sp = span(0, 1);
		var intTy = IrType.TInt(32);
		var strTy = IrType.TString;
		var bufTy = IrType.TClass("std.StringBuf", []);
		var bufVar = mkVar(1, "buf", bufTy);
		var sVar = mkVar(2, "s", strTy);
		var nextPosCall = mkExpr(ECall(mkExpr(EField(mkExpr(ETypeExpr("app.ImpurePos"), TFn([], intTy), 1), "nextPos", true), TFn([], intTy), 1), []), intTy, 1);
		var addSubCall = mkExpr(ECall(
			mkExpr(EField(mkExpr(ELocal(bufVar), bufTy, 1), "addSub", false), TFn([{name: "s", ty: strTy, isOptional: false}, {name: "pos", ty: intTy, isOptional: false}, {name: "len", ty: intTy, isOptional: true}], IrType.TVoid), 1),
			[mkExpr(ELocal(sVar), strTy, 1), nextPosCall, mkExpr(EConst(ICInt(2)), intTy, 1)]
		), IrType.TVoid, 1);
		var cls:IrClassDecl = {
			typeId: 299,
			name: "ImpurePos",
			fullName: "app.ImpurePos",
			pack: ["app"],
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			meta: [],
			metaFlags: 0,
			capFlags: 0,
			reprRole: RRPlainClass,
			ctor: null,
			fields: [],
			statics: [
				{
					name: "nextPos",
					ty: TFn([], intTy),
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					kind: IFKMethod({args: [], retTy: intTy, body: mkExpr(EReturn(mkExpr(EConst(ICInt(1)), intTy, 1)), intTy, 1), span: sp}),
					init: null,
					declOrder: 0,
					span: sp
				},
				{
					name: "run",
					ty: TFn([{name: "s", ty: strTy, isOptional: false}], strTy),
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					kind: IFKMethod({
						args: [sVar],
						retTy: strTy,
						body: mkExpr(EBlock([
							mkExpr(EVar(bufVar, mkExpr(ENew("std.StringBuf", [], []), bufTy, 1)), IrType.TVoid, 1),
							addSubCall,
							mkExpr(EReturn(mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(bufVar), bufTy, 1), "toString", false), TFn([], strTy), 1), []), strTy, 1)), strTy, 1)
						]), strTy, 1),
						span: sp
					}),
					init: null,
					declOrder: 1,
					span: sp
				}
			],
			declOrder: 1,
			span: sp
		};
		var mod:IrModule = {
			name: "app.ImpurePos",
			filePath: "src/app/ImpurePos.hx",
			fileIdx: 0,
			imports: [],
			decls: [IDClass(cls)],
			dataTables: [],
			span: sp
		};
		var sink = new EmitSink();
		DartCompiler.emit(new IrView(mkProgram([mod])), mkCtx("out"), sink);
		var emitted = sink.get("lib/app/impure_pos.dart");
		assert(emitted != null, "emits lib/app/impure_pos.dart");
		if (emitted != null) {
			var firstIdx = emitted.indexOf("ImpurePos.nextPos()");
			var secondIdx = firstIdx >= 0 ? emitted.indexOf("ImpurePos.nextPos()", firstIdx + 1) : -1;
			assert(firstIdx >= 0 && secondIdx < 0, "StringBuf.addSub evaluates impure pos once: " + emitted);
		}
		var shadowCls:IrClassDecl = {
			typeId: 300,
			name: "ShadowProbe",
			fullName: "app.ShadowProbe",
			pack: ["app"],
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			meta: [],
			metaFlags: 0,
			capFlags: 0,
			reprRole: RRPlainClass,
			ctor: null,
			fields: [],
			statics: [
				{
					name: "run",
					ty: TFn([{name: "x", ty: intTy, isOptional: false}], intTy),
					meta: [],
					isPublic: true,
					isStatic: true,
					isFinal: false,
					isInline: false,
					isOverride: false,
					isExtern: false,
					kind: IFKMethod({
						args: [mkVar(10, "x", intTy)],
						retTy: intTy,
						body: mkExpr(EBlock([
							mkExpr(EVar(mkVar(11, "y", intTy), mkExpr(ELocal(mkVar(10, "x", intTy)), intTy, 1)), IrType.TVoid, 1),
							mkExpr(EReturn(mkExpr(ELocal(mkVar(11, "y", intTy)), intTy, 1)), intTy, 1)
						]), intTy, 1),
						span: sp
					}),
					init: null,
					declOrder: 0,
					span: sp
				}
			],
			declOrder: 1,
			span: sp
		};
		var shadowMod:IrModule = {
			name: "app.ShadowProbe",
			filePath: "src/app/ShadowProbe.hx",
			fileIdx: 1,
			imports: [],
			decls: [IDClass(shadowCls)],
			dataTables: [],
			span: sp
		};
		var shadowSink = new EmitSink();
		DartCompiler.emit(new IrView(mkProgram([shadowMod])), mkCtx("out"), shadowSink);
		var shadowEmitted = shadowSink.get("lib/app/shadow_probe.dart");
		assert(shadowEmitted != null && contains(shadowEmitted, "return y;"), "ShadowProbe emits cleanly via DartCompiler.emit");

		var bbMod:IrModule = {
			name: "__beep_builtins__",
			filePath: "src/beep_builtins.hx",
			fileIdx: 2,
			imports: [],
			decls: [],
			dataTables: [],
			span: sp
		};
		var bbSink = new EmitSink();
		DartCompiler.emit(new IrView(mkProgram([bbMod])), mkCtx("out"), bbSink);
		var bbPath = "lib/" + DartImports.libraryPathOf("__beep_builtins__");
		var bbEmitted = bbSink.get(bbPath);
		assert(bbEmitted != null, "__beep_builtins__ emits " + bbPath);
		if (bbEmitted != null) {
			assert(contains(bbEmitted, "!RegExp(r'^\\d*$').hasMatch(ip) || !RegExp(r'^\\d*$').hasMatch(fp)"), "Decimal128.parse rejects malformed double-sign strings");
			assert(contains(bbEmitted, "if (v < -2147483648 || v > 2147483647) throw RangeError('IntOps.from:"), "IntOps.from enforces Int32 bounds");
			assert(contains(bbEmitted, "if (v is fixnum.Int64)"), "IntOps handles fixnum.Int64");
			assert(contains(bbEmitted, "if (!RegExp(r'^-?\\d+$').hasMatch(t)) return null;"), "IntOps.parse validates strict decimal format");
			assert(contains(bbEmitted, "fixnum.Int64.parseInt(t)"), "Int64Ops.parse parses validated Int64 string");
			assert(contains(bbEmitted, "if (this == -2147483648 && other == -1) return runtime.BoringErr('Overflow');"), "Int32 checkedMod/checkedRem return Overflow on (MIN_VALUE, -1)");
			assert(contains(bbEmitted, "if (this == fixnum.Int64.MIN_VALUE && o == -fixnum.Int64.ONE) return runtime.BoringErr('Overflow');"), "Int64 checkedMod/checkedRem return Overflow on (MIN_VALUE, -1)");
		}
		var dartRt = brbr.targets.dart.DartRuntime.SOURCE;
		assert(contains(dartRt, "if (a is Map && b is Map)"), "DartRuntime Test._deepEquals handles Map");
		assert(contains(dartRt, "if (a is Set && b is Set)"), "DartRuntime Test._deepEquals handles Set");
	}
}
