package brbr.targets.dart;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFunc;
import bir.IrAst.IrSpan;
import bir.IrAst.IrTypedefDecl;
import bir.IrAst.IrVar;
import bir.IrModule.IrDataTable;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import bir.IrTypes.ResultEscapeKind;
import brbr.host.HostIo;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.pipeline.EmitSink;
import brbr.targets.dart.lower.DartAstPipeline;
import brbr.targets.dart.lower.DartLowerType;

/**
 * Unit + emission test suite for Beep-origin BIR lowering in `brbr.targets.dart`.
 * Supports `--emit-dir <dir>` and `--mixed-emit-dir <dir>` to feed real `dart analyze`
 * and `dart run` execution gates.
 */
class DartBeepLowerTests {
	static var passed:Int = 0;
	static var failed:Int = 0;

	public static function main():Void {
		var emitDir:Null<String> = null;
		var mixedEmitDir:Null<String> = null;
		#if sys
		var args = Sys.args();
		var i = 0;
		while (i < args.length) {
			if (args[i] == "--emit-dir" && i + 1 < args.length) {
				emitDir = args[i + 1];
				i = i + 2;
			} else if (args[i] == "--mixed-emit-dir" && i + 1 < args.length) {
				mixedEmitDir = args[i + 1];
				i = i + 2;
			} else {
				i = i + 1;
			}
		}
		#elseif js
		var args:Array<String> = untyped process.argv.slice(2);
		var i = 0;
		while (i < args.length) {
			if (args[i] == "--emit-dir" && i + 1 < args.length) {
				emitDir = args[i + 1];
				i = i + 2;
			} else if (args[i] == "--mixed-emit-dir" && i + 1 < args.length) {
				mixedEmitDir = args[i + 1];
				i = i + 2;
			} else {
				i = i + 1;
			}
		}
		#end

		var mainProg = buildBeepProgram();
		var files = emitProgram(mainProg, "out");
		if (emitDir != null) {
			writeFiles(emitDir, files);
		}

		testDropAndMoveStripped(files);
		testDeclOrderAndDataTables(files);
		testBeepFloat32RoleModeAndNarrowing(files);
		testFixnumInt64Abi(files);
		testReadOnlyViews(files);
		testInoutSlotLowering(files);
		testAnonTypedefLowering(files);

		var mixedProg = buildMixedProgram();
		var mixedFiles = emitProgram(mixedProg, "mixed_out");
		if (mixedEmitDir != null) {
			writeFiles(mixedEmitDir, mixedFiles);
		}
		testMixedCoexistence(mixedFiles);

		HostIo.printLine("DartBeepLowerTests: " + Std.string(passed) + " passed, 0 failed".split("0").join(Std.string(failed)));
		if (failed > 0) {
			#if sys
			Sys.exit(1);
			#else
			throw "DartBeepLowerTests failed: " + Std.string(failed);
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

	static function span(line:Int = 1):IrSpan {
		return {
			fileIdx: 0,
			start: line * 10,
			end: line * 10 + 5,
			line: line,
			col: 1
		};
	}

	static function mkExpr(kind:IrExprKind, ty:IrType, role:FloatRole = FRNone, line:Int = 1):IrExpr {
		return {
			kind: kind,
			ty: ty,
			span: span(line),
			floatRole: role,
			useMode: UMRead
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
			floatRole: FRNone,
			useMode: UMRead,
			span: span(1)
		};
	}

	static function mkStaticMethod(name:String, args:Array<IrVar>, retTy:IrType, body:IrExpr, declOrder:Int = 0):IrField {
		var fn:IrFunc = {
			args: args,
			retTy: retTy,
			body: body,
			span: span(1)
		};
		return {
			name: name,
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn([for (a in args) {name: a.name, ty: a.ty, isOptional: false}], retTy),
			kind: IFKMethod(fn),
			init: null,
			declOrder: declOrder,
			span: span(1)
		};
	}

	static function mkInstMethod(name:String, args:Array<IrVar>, retTy:IrType, body:IrExpr, isOverride:Bool = false, declOrder:Int = 0):IrField {
		var fn:IrFunc = {
			args: args,
			retTy: retTy,
			body: body,
			span: span(1)
		};
		return {
			name: name,
			meta: [],
			isPublic: true,
			isStatic: false,
			isFinal: false,
			isInline: false,
			isOverride: isOverride,
			isExtern: false,
			ty: TFn([for (a in args) {name: a.name, ty: a.ty, isOptional: false}], retTy),
			kind: IFKMethod(fn),
			init: null,
			declOrder: declOrder,
			span: span(1)
		};
	}

	static function emitProgram(prog:IrProgram, outDir:String):Array<{path:String, content:String}> {
		var ctx = new CompileContext({
			targetName: "dart",
			outDir: outDir,
			sourceRoots: []
		});
		var sink = new EmitSink();
		DartCompiler.emit(new IrView(prog), ctx, sink);
		var out:Array<{path:String, content:String}> = [];
		for (f in sink.files) {
			out.push({path: f.path, content: f.content});
		}
		return out;
	}

	static function findFile(files:Array<{path:String, content:String}>, suffix:String):Null<String> {
		for (f in files) {
			if (StringTools.endsWith(f.path, suffix)) {
				return f.content;
			}
		}
		return null;
	}

	static function writeFiles(dir:String, files:Array<{path:String, content:String}>):Void {
		#if js
		var fs:{mkdirSync:String -> {recursive:Bool} -> Void, writeFileSync:String -> String -> String -> Void} = untyped require("node:fs");
		var pathMod:{join:String -> String -> String, dirname:String -> String} = untyped require("node:path");
		for (f in files) {
			var full = pathMod.join(dir, f.path);
			fs.mkdirSync(pathMod.dirname(full), {recursive: true});
			fs.writeFileSync(full, f.content, "utf8");
		}
		#elseif sys
		for (f in files) {
			var full = dir + "/" + f.path;
			var slash = full.lastIndexOf("/");
			if (slash > 0) {
				sys.FileSystem.createDirectory(full.substr(0, slash));
			}
			sys.io.File.saveContent(full, f.content);
		}
		#end
	}

	static function buildBeepProgram():IrProgram {
		var orderedRec:IrClassDecl = {
			typeId: 10,
			fullName: "OrderedRec",
			pack: [],
			name: "OrderedRec",
			meta: [{name: "beep", params: []}],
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
					name: "third", meta: [], isPublic: true, isStatic: false, isFinal: true,
					isInline: false, isOverride: false, isExtern: false,
					ty: TInt(32), kind: IFKVar(true, false), init: null, declOrder: 2, span: span(1)
				},
				{
					name: "first", meta: [], isPublic: true, isStatic: false, isFinal: true,
					isInline: false, isOverride: false, isExtern: false,
					ty: TInt(32), kind: IFKVar(true, false), init: null, declOrder: 0, span: span(1)
				},
				{
					name: "second", meta: [], isPublic: true, isStatic: false, isFinal: true,
					isInline: false, isOverride: false, isExtern: false,
					ty: TInt(32), kind: IFKVar(true, false), init: null, declOrder: 1, span: span(1)
				}
			],
			statics: [],
			declOrder: 0,
			span: span(1)
		};

		var anonRecDef:IrTypedefDecl = {
			typeId: 11,
			fullName: "AnonPair",
			pack: [],
			name: "AnonPair",
			meta: [{name: "beep", params: []}],
			metaFlags: 0,
			typeParams: [],
			target: TAnon(12, [
				{name: "key", ty: TString, isOptional: false, isFinal: true},
				{name: "count", ty: TInt(32), isOptional: false, isFinal: true}
			]),
			declOrder: 1,
			span: span(1)
		};

		var baseMut:IrClassDecl = {
			typeId: 13,
			fullName: "BaseMut",
			pack: [],
			name: "BaseMut",
			meta: [{name: "beep", params: []}],
			metaFlags: 0,
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [
				mkInstMethod(
					"bump",
					[mkVar(1, "acc", TInt(32), true, true), mkVar(2, "delta", TInt(32))],
					TVoid,
					mkExpr(EBlock([
						mkExpr(EBinOp(BOAssignOp(BOAdd), mkExpr(ELocal(mkVar(1, "acc", TInt(32), true, true)), TInt(32)), mkExpr(ELocal(mkVar(2, "delta", TInt(32))), TInt(32))), TVoid)
					]), TVoid),
					false,
					0
				)
			],
			statics: [],
			declOrder: 2,
			span: span(1)
		};

		var subMut:IrClassDecl = {
			typeId: 14,
			fullName: "SubMut",
			pack: [],
			name: "SubMut",
			meta: [{name: "beep", params: []}],
			metaFlags: 0,
			reprRole: RRPlainClass,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: TClass("BaseMut", []),
			interfaces: [],
			ctor: null,
			fields: [
				mkInstMethod(
					"bump",
					[mkVar(3, "acc", TInt(32), true, true), mkVar(4, "delta", TInt(32))],
					TVoid,
					mkExpr(EBlock([
						mkExpr(EBinOp(BOAssignOp(BOAdd), mkExpr(ELocal(mkVar(3, "acc", TInt(32), true, true)), TInt(32)), mkExpr(EBinOp(BOAdd, mkExpr(ELocal(mkVar(4, "delta", TInt(32))), TInt(32)), mkExpr(EConst(ICInt(2)), TInt(32))), TInt(32))), TVoid)
					]), TVoid),
					true,
					0
				)
			],
			statics: [],
			declOrder: 3,
			span: span(1)
		};

		var xVar = mkVar(10, "x", TInt(32));
		var aVar = mkVar(11, "a", TFloat(FRValue), false, false);
		var bVar = mkVar(12, "b", TFloat(FRValue), false, false);
		var i64A = mkVar(13, "a", TInt(64));
		var i64B = mkVar(14, "b", TInt(64));
		var accVar = mkVar(15, "acc", TInt(32), true, true);
		var dVar = mkVar(16, "delta", TInt(32));
		var sVar = mkVar(17, "s", TClass("ReadOnlySlice", []));
		var bvVar = mkVar(18, "bv", TClass("BytesView", []));
		var clAcc = mkVar(19, "acc", TInt(32), true, true);
		var clFn = mkVar(20, "inc", TFn([{name: "acc", ty: TInt(32), isOptional: false}], TVoid));
		var anonVar = mkVar(21, "p", TAnon(99, [{name: "x", ty: TInt(32), isOptional: false, isFinal: true}, {name: "y", ty: TString, isOptional: false, isFinal: true}]));

		var coreClass:IrClassDecl = {
			typeId: 15,
			fullName: "Core",
			pack: [],
			name: "Core",
			meta: [{name: "beep", params: []}],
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
				mkStaticMethod(
					"stripVmOps",
					[xVar],
					TInt(32),
					mkExpr(EBlock([
						mkExpr(EMeta({name: "drop_local", params: []}, mkExpr(ELocal(xVar), TInt(32))), TVoid),
						mkExpr(EMeta({name: "move_local", params: []}, mkExpr(ELocal(xVar), TInt(32))), TVoid),
						mkExpr(ECall(mkExpr(ELocal(mkVar(99, "drop_local", TFn([], TVoid))), TFn([], TVoid)), []), TVoid),
						mkExpr(ECall(mkExpr(ELocal(mkVar(98, "move_local", TFn([], TVoid))), TFn([], TVoid)), []), TVoid),
						mkExpr(EReturn(mkExpr(ELocal(xVar), TInt(32))), TVoid)
					]), TInt(32)),
					0
				),
				mkStaticMethod(
					"stripVmExprOps",
					[xVar],
					TInt(32),
					mkExpr(EBlock([
						mkExpr(EReturn(mkExpr(EBlock([
							mkExpr(EMeta({name: ":drop_local", params: []}, mkExpr(ELocal(xVar), TInt(32))), TVoid),
							mkExpr(ELocal(xVar), TInt(32))
						]), TInt(32))), TVoid)
					]), TInt(32)),
					1
				),
				mkStaticMethod(
					"f32Add",
					[aVar, bVar],
					TFloat(FRValue),
					mkExpr(EBlock([
						mkExpr(EReturn(mkExpr(EBinOp(BOAdd, mkExpr(ELocal(aVar), TFloat(FRValue), FRValue), mkExpr(ELocal(bVar), TFloat(FRValue), FRValue)), TFloat(FRValue), FRValue)), TVoid)
					]), TFloat(FRValue)),
					2
				),
				mkStaticMethod(
					"f64Add",
					[mkVar(30, "a", TFloat(FRAccumulator)), mkVar(31, "b", TFloat(FRAccumulator))],
					TFloat(FRAccumulator),
					mkExpr(EBlock([
						mkExpr(EReturn(mkExpr(EBinOp(BOAdd, mkExpr(ELocal(mkVar(30, "a", TFloat(FRAccumulator))), TFloat(FRAccumulator), FRAccumulator), mkExpr(ELocal(mkVar(31, "b", TFloat(FRAccumulator))), TFloat(FRAccumulator), FRAccumulator)), TFloat(FRAccumulator), FRAccumulator)), TVoid)
					]), TFloat(FRAccumulator)),
					3
				),
				mkStaticMethod(
					"idI64",
					[i64A, i64B],
					TInt(64),
					mkExpr(EBlock([
						mkExpr(EReturn(mkExpr(ELocal(i64A), TInt(64))), TVoid)
					]), TInt(64)),
					4
				),
				mkStaticMethod(
					"useInout",
					[accVar, dVar],
					TVoid,
					mkExpr(EBlock([
						mkExpr(EBinOp(BOAssignOp(BOAdd), mkExpr(ELocal(accVar), TInt(32)), mkExpr(ELocal(dVar), TInt(32))), TVoid)
					]), TVoid),
					5
				),
				mkStaticMethod(
					"makeClosureInout",
					[],
					TFn([{name: "acc", ty: TInt(32), isOptional: false}], TVoid),
					mkExpr(EBlock([
						mkExpr(EReturn(mkExpr(EFunction({
							args: [clAcc],
							retTy: TVoid,
							body: mkExpr(EBlock([
								mkExpr(EBinOp(BOAssignOp(BOAdd), mkExpr(ELocal(clAcc), TInt(32)), mkExpr(EConst(ICInt(5)), TInt(32))), TVoid)
							]), TVoid),
							span: span(1)
						}), TFn([{name: "acc", ty: TInt(32), isOptional: false}], TVoid))), TVoid)
					]), TVoid),
					6
				),
				mkStaticMethod(
					"readSliceFirst",
					[sVar],
					TInt(32),
					mkExpr(EBlock([
						mkExpr(EReturn(mkExpr(EArray(mkExpr(ELocal(sVar), TClass("ReadOnlySlice", [])), mkExpr(EConst(ICInt(0)), TInt(32))), TInt(32))), TVoid)
					]), TInt(32)),
					7
				),
				mkStaticMethod(
					"readBytesFirst",
					[bvVar],
					TInt(32),
					mkExpr(EBlock([
						mkExpr(EReturn(mkExpr(EArray(mkExpr(ELocal(bvVar), TClass("BytesView", [])), mkExpr(EConst(ICInt(0)), TInt(32))), TInt(32))), TVoid)
					]), TInt(32)),
					8
				),
				mkStaticMethod(
					"readAnonX",
					[anonVar],
					TInt(32),
					mkExpr(EBlock([
						mkExpr(EReturn(mkExpr(EField(mkExpr(ELocal(anonVar), anonVar.ty), "x", false), TInt(32))), TVoid)
					]), TInt(32)),
					9
				)
			],
			declOrder: 4,
			span: span(1)
		};

		var dataTables:Array<IrDataTable> = [
			{
				tableId: 2, name: "lateInts", kind: DKInts, isExported: true, declOrder: 2,
				byteValues: [], intValues: [10, 20, 30], floatValues: [], stringValues: []
			},
			{
				tableId: 0, name: "earlyBytes", kind: DKBytes, isExported: true, declOrder: 0,
				byteValues: [1, 2, 255, 0], intValues: [], floatValues: [], stringValues: []
			},
			{
				tableId: 1, name: "specialFloats", kind: DKFloats, isExported: true, declOrder: 1,
				byteValues: [], intValues: [], floatValues: ["NaN", "Infinity", "-Infinity", "1.5"], stringValues: []
			},
			{
				tableId: 3, name: "labels", kind: DKStrings, isExported: true, declOrder: 3,
				byteValues: [], intValues: [], floatValues: [], stringValues: ["alpha", "beta"]
			}
		];

		var coreMod:IrModule = {
			name: "Core",
			fileIdx: 0,
			filePath: "src/Core.beep",
			imports: [],
			decls: [IDClass(orderedRec), IDTypedef(anonRecDef), IDClass(baseMut), IDClass(subMut), IDClass(coreClass)],
			dataTables: dataTables,
			span: span(1)
		};

		var nullPathMod:IrModule = {
			name: "NullPathBeep",
			fileIdx: 1,
			filePath: null,
			imports: [],
			decls: [
				IDClass({
					typeId: 20,
					fullName: "NullPathBeep",
					pack: [],
					name: "NullPathBeep",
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
						mkStaticMethod(
							"addVal",
							[mkVar(40, "a", TFloat(FRValue)), mkVar(41, "b", TFloat(FRValue))],
							TFloat(FRValue),
							mkExpr(EBlock([
								mkExpr(EReturn(mkExpr(EBinOp(BOAdd, mkExpr(ELocal(mkVar(40, "a", TFloat(FRValue))), TFloat(FRValue), FRValue), mkExpr(ELocal(mkVar(41, "b", TFloat(FRValue))), TFloat(FRValue), FRValue)), TFloat(FRValue), FRValue)), TVoid)
							]), TFloat(FRValue)),
							0
						)
					],
					declOrder: 0,
					span: span(1)
				})
			],
			dataTables: [],
			span: span(1)
		};

		return {
			formatVersion: 1,
			modules: [coreMod, nullPathMod],
			mainModule: null,
			mainType: null,
			resultEscape: ResultEscapeKind.REValueResult
		};
	}

	static function buildMixedProgram():IrProgram {
		var beepMod:IrModule = {
			name: "BeepCore",
			fileIdx: 0,
			filePath: "src/BeepCore.beep",
			imports: [],
			decls: [
				IDClass({
					typeId: 30,
					fullName: "BeepCore",
					pack: [],
					name: "BeepCore",
					meta: [{name: "beep", params: []}],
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
						mkStaticMethod(
							"f32Add",
							[mkVar(50, "a", TFloat(FRValue)), mkVar(51, "b", TFloat(FRValue))],
							TFloat(FRValue),
							mkExpr(EBlock([
								mkExpr(EReturn(mkExpr(EBinOp(BOAdd, mkExpr(ELocal(mkVar(50, "a", TFloat(FRValue))), TFloat(FRValue), FRValue), mkExpr(ELocal(mkVar(51, "b", TFloat(FRValue))), TFloat(FRValue), FRValue)), TFloat(FRValue), FRValue)), TVoid)
							]), TFloat(FRValue)),
							0
						)
					],
					declOrder: 0,
					span: span(1)
				})
			],
			dataTables: [],
			span: span(1)
		};
		var hxMod:IrModule = {
			name: "HxMath",
			fileIdx: 1,
			filePath: "src/HxMath.hx",
			imports: [],
			decls: [
				IDClass({
					typeId: 31,
					fullName: "HxMath",
					pack: [],
					name: "HxMath",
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
						mkStaticMethod(
							"addFloat",
							[mkVar(60, "a", TFloat(FRValue)), mkVar(61, "b", TFloat(FRValue))],
							TFloat(FRValue),
							mkExpr(EBlock([
								mkExpr(EReturn(mkExpr(EBinOp(BOAdd, mkExpr(ELocal(mkVar(60, "a", TFloat(FRValue))), TFloat(FRValue), FRValue), mkExpr(ELocal(mkVar(61, "b", TFloat(FRValue))), TFloat(FRValue), FRValue)), TFloat(FRValue), FRValue)), TVoid)
							]), TFloat(FRValue)),
							0
						)
					],
					declOrder: 0,
					span: span(1)
				})
			],
			dataTables: [],
			span: span(1)
		};
		return {
			formatVersion: 1,
			modules: [beepMod, hxMod],
			mainModule: null,
			mainType: null,
			resultEscape: ResultEscapeKind.REValueResult
		};
	}

	static function testDropAndMoveStripped(files:Array<{path:String, content:String}>):Void {
		var core = findFile(files, "core.dart");
		assert(core != null, "emits core.dart");
		if (core == null) return;
		assert(!contains(core, "drop_local"), "drop_local stripped from core.dart");
		assert(!contains(core, "move_local"), "move_local stripped from core.dart");
		assert(contains(core, "int stripVmOps(int x)"), "stripVmOps emitted");
		assert(contains(core, "int stripVmExprOps(int x)"), "stripVmExprOps emitted");
	}

	static function testDeclOrderAndDataTables(files:Array<{path:String, content:String}>):Void {
		var core = findFile(files, "core.dart");
		assert(core != null, "core.dart present for declOrder/DATA");
		if (core == null) return;
		var iFirst = core.indexOf("final int first;");
		var iSecond = core.indexOf("final int second;");
		var iThird = core.indexOf("final int third;");
		assert(iFirst >= 0 && iSecond > iFirst && iThird > iSecond, "OrderedRec fields sorted by declOrder");
		var iEarly = core.indexOf("earlyBytes");
		var iSpecial = core.indexOf("specialFloats");
		var iLate = core.indexOf("lateInts");
		var iLabels = core.indexOf("labels");
		assert(iEarly >= 0 && iSpecial > iEarly && iLate > iSpecial && iLabels > iLate, "DATA tables emitted in declOrder");
		assert(contains(core, "Uint8List.fromList([1, 2, 255, 0]).asUnmodifiableView()"), "DKBytes uses Uint8List.asUnmodifiableView()");
		assert(contains(core, "double.nan"), "DKFloats emits double.nan");
		assert(contains(core, "double.infinity"), "DKFloats emits double.infinity");
		assert(contains(core, "-double.infinity"), "DKFloats emits -double.infinity");
		assert(contains(core, "List.unmodifiable("), "DKInts/DKFloats/DKStrings use List.unmodifiable");
	}

	static function testBeepFloat32RoleModeAndNarrowing(files:Array<{path:String, content:String}>):Void {
		var core = findFile(files, "core.dart");
		var nb = findFile(files, "null_path_beep.dart");
		var rt = findFile(files, "runtime.dart");
		assert(core != null && nb != null && rt != null, "core, null_path_beep, runtime emitted");
		if (core == null || nb == null || rt == null) return;
		assert(contains(core, "runtime.narrowF32(a + b)"), "Core.f32Add narrows via runtime.narrowF32");
		assert(contains(nb, "runtime.narrowF32(a + b)"), "NullPathBeep.addVal narrows via runtime.narrowF32");
		assert(contains(rt, "final Float32List _f32Buf = Float32List(1);"), "runtime reuses single isolate-local Float32List(1)");
		assert(contains(rt, "double narrowF32(double value)"), "runtime defines narrowF32");
		assert(!contains(core, "Float32List(1)"), "generated module does not allocate Float32List(1)");
		assert(!DartLowerType.activeBeepFloatRoleMode, "activeBeepFloatRoleMode restored after emission");
	}

	static function testFixnumInt64Abi(files:Array<{path:String, content:String}>):Void {
		var core = findFile(files, "core.dart");
		var pubspec = findFile(files, "pubspec.yaml");
		assert(core != null, "core.dart present for fixnum");
		if (core == null) return;
		assert(contains(core, "import 'package:fixnum/fixnum.dart' as fixnum;"), "core.dart imports package:fixnum/fixnum.dart");
		assert(contains(core, "fixnum.Int64 idI64(fixnum.Int64 a, fixnum.Int64 b)"), "idI64 uses fixnum.Int64 ABI");
		assert(pubspec != null && contains(pubspec, "fixnum:"), "pubspec.yaml declares fixnum dependency");
	}

	static function testReadOnlyViews(files:Array<{path:String, content:String}>):Void {
		var core = findFile(files, "core.dart");
		assert(core != null, "core.dart present for views");
		if (core == null) return;
		assert(contains(core, "import 'dart:typed_data';"), "core.dart imports dart:typed_data");
		assert(contains(core, "int readSliceFirst(Int32List s)"), "ReadOnlySlice lowered to Int32List (unmodifiable view)");
		assert(contains(core, "int readBytesFirst(Uint8List bv)"), "BytesView lowered to Uint8List (unmodifiable view)");
	}

	static function testInoutSlotLowering(files:Array<{path:String, content:String}>):Void {
		var core = findFile(files, "core.dart");
		var rt = findFile(files, "runtime.dart");
		assert(core != null && rt != null, "core.dart and runtime.dart present for inout");
		if (core == null || rt == null) return;
		assert(contains(rt, "class BoringSlot<T>"), "runtime defines BoringSlot<T>");
		assert(contains(core, "void useInout(BoringSlot<int> acc, int delta)"), "static useInout wraps inout in BoringSlot<int>");
		assert(contains(core, "acc.value += delta"), "useInout body rewrites inout to .value");
		assert(contains(core, "void bump(BoringSlot<int> acc, int delta)"), "virtual/override bump wraps inout in BoringSlot<int>");
		assert(contains(core, "(BoringSlot<int> acc)"), "closure parameter wraps inout in BoringSlot<int>");
	}

	static function testAnonTypedefLowering(files:Array<{path:String, content:String}>):Void {
		var core = findFile(files, "core.dart");
		assert(core != null, "core.dart present for typedef");
		if (core == null) return;
		assert(contains(core, "class AnonPair"), "TAnon typedef emits Dart class AnonPair");
		assert(contains(core, "final String key;"), "AnonPair has key field");
		assert(contains(core, "final int count;"), "AnonPair has count field");
		assert(contains(core, "int readAnonX(({int x, String y}) p)"), "inline TAnon lowers to valid Dart 3 record type");
	}

	static function testMixedCoexistence(files:Array<{path:String, content:String}>):Void {
		var beep = findFile(files, "beep_core.dart");
		var hx = findFile(files, "hx_math.dart");
		assert(beep != null && hx != null, "mixed beep_core.dart and hx_math.dart emitted");
		if (beep == null || hx == null) return;
		assert(contains(beep, "runtime.narrowF32(a + b)"), "BeepCore.f32Add uses narrowF32 in mixed program");
		assert(!contains(hx, "narrowF32"), "HxMath.addFloat not polluted by Beep Float32 mode");
	}
}
