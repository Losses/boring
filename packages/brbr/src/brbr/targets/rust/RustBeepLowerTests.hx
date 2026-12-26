package brbr.targets.rust;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrEnumCtor;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrFunc;
import bir.IrAst.IrMetaEntry;
import bir.IrAst.IrSpan;
import bir.IrAst.IrVar;
import bir.IrModule.IrDataKind;
import bir.IrModule.IrDataTable;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import brbr.host.HostIo;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.pipeline.EmitSink;
import brbr.targets.rust.lower.RustAstPipeline;
import brbr.targets.rust.lower.RustLowerType;

class RustBeepLowerTests {
	static var passed:Int = 0;
	static var failed:Int = 0;

	static function check(cond:Bool, label:String):Void {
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
		return {fileIdx: 0, start: 0, end: 0, line: line, col: 0};
	}

	static function mkVar(id:Int, name:String, ty:IrType, isMutable:Bool = false, isInout:Bool = false):IrVar {
		return {
			id: id,
			name: name,
			ty: ty,
			floatRole: FRValue,
			useMode: UMRead,
			isMutable: isMutable,
			isCaptured: false,
			isInout: isInout,
			span: sp()
		};
	}

	static function mkExpr(kind:bir.IrAst.IrExprKind, ty:IrType, role:FloatRole = FRNone):IrExpr {
		return {
			kind: kind,
			ty: ty,
			floatRole: role,
			useMode: UMRead,
			span: sp()
		};
	}

	static function mkFunc(args:Array<IrVar>, retTy:IrType, body:Null<IrExpr>):IrFunc {
		return {
			args: args,
			retTy: retTy,
			body: body,
			span: sp()
		};
	}

	static function mkStaticMethod(name:String, func:IrFunc, order:Int):IrField {
		return {
			name: name,
			kind: IFKMethod(func),
			ty: TFn(func.args, func.retTy),
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isExtern: false,
			isOverride: false,
			init: null,
			meta: [],
			declOrder: order,
			span: sp()
		};
	}

	static function mkInstanceMethod(name:String, func:IrFunc, order:Int):IrField {
		return {
			name: name,
			kind: IFKMethod(func),
			ty: TFn(func.args, func.retTy),
			isPublic: true,
			isStatic: false,
			isFinal: false,
			isInline: false,
			isExtern: false,
			isOverride: false,
			init: null,
			meta: [],
			declOrder: order,
			span: sp()
		};
	}

	static function mkVarField(name:String, ty:IrType, order:Int, isFinal:Bool = false):IrField {
		return {
			name: name,
			kind: IFKVar(isFinal, false),
			ty: ty,
			isPublic: true,
			isStatic: false,
			isFinal: isFinal,
			isInline: false,
			isExtern: false,
			isOverride: false,
			init: null,
			meta: [],
			declOrder: order,
			span: sp()
		};
	}

	static function mkClass(
		id:Int,
		pack:Array<String>,
		name:String,
		fields:Array<IrField>,
		statics:Array<IrField>,
		metaFlags:Int,
		typeParams:Array<bir.IrTypes.IrTypeParamInfo>,
		superClass:Null<IrType>,
		?meta:Array<IrMetaEntry>
	):IrClassDecl {
		var full = pack.length > 0 ? pack.join(".") + "." + name : name;
		return {
			typeId: id,
			fullName: full,
			pack: pack,
			name: name,
			meta: meta != null ? meta : [],
			metaFlags: metaFlags,
			classKind: CKNormal,
			reprRole: RRPlainClass,
			capFlags: 0,
			typeParams: typeParams,
			superClass: superClass,
			interfaces: [],
			ctor: null,
			fields: fields,
			statics: statics,
			declOrder: id,
			span: sp()
		};
	}

	static function buildBeepProgram():IrProgram {
		var i32Ty = TInt(32);
		var f32ValTy = TFloat(FRValue);
		var f64AccTy = TFloat(FRAccumulator);
		var strTy = TString;
		var bytesTy = TClass("haxe.io.Bytes", []);
		var sendableI32 = TAbstract("std.Sendable", [i32Ty], i32Ty);
		var resultI32Str = TEnum("std.Result", [i32Ty, strTy]);

		// 1. Struct with out-of-order declOrder fields + keyword field `gen`
		var orderedClass = mkClass(
			1, ["beep"], "OrderedRec",
			[
				mkVarField("third", i32Ty, 2),
				mkVarField("gen", i32Ty, 0),
				mkVarField("second", i32Ty, 1)
			],
			[],
			DeclMetaFlags.VALUE_TYPE,
			[],
			null
		);

		// 2. Recursive generic struct Node<T> { value: T, next: Option<Node<T>> }
		var tParamT:IrType = TParam({name: "T", ownerId: 2, constraints: []});
		var nodeSelfTy = TClass("beep.Node", [tParamT]);
		var nodeClass = mkClass(
			2, ["beep"], "Node",
			[
				mkVarField("value", tParamT, 0),
				mkVarField("next", TNull(nodeSelfTy), 1)
			],
			[],
			0,
			[{name: "T", ownerId: 2, constraints: []}],
			null
		);

		// 3. Base/Sub class for inherited inout mask test
		var vDelta = mkVar(10, "delta", i32Ty, false, false);
		var vAcc = mkVar(11, "acc", i32Ty, true, true);
		var baseClass = mkClass(
			3, ["beep"], "BaseMut",
			[
				mkInstanceMethod("addInto", mkFunc(
					[vAcc, vDelta],
					TVoid,
					mkExpr(EBlock([
						mkExpr(EBinOp(BOAssign, mkExpr(ELocal(vAcc), i32Ty), mkExpr(EBinOp(BOAdd, mkExpr(ELocal(vAcc), i32Ty), mkExpr(ELocal(vDelta), i32Ty)), i32Ty)), TVoid)
					]), TVoid)
				), 0)
			],
			[],
			0,
			[],
			null
		);

		var subClass = mkClass(
			4, ["beep"], "SubMut",
			[],
			[],
			0,
			[],
			TClass("beep.BaseMut", [])
		);

		// 4. Core module static methods covering Float32, Result, Bytes, Sendable, drop_local/move_local, gen keyword, inout
		var pA = mkVar(1, "a", f32ValTy);
		var pB = mkVar(2, "b", f32ValTy);
		var pX = mkVar(3, "x", i32Ty);
		var pY = mkVar(4, "y", i32Ty);
		var pGen = mkVar(5, "gen", i32Ty);
		var pBuf = mkVar(6, "buf", bytesTy);
		var pSend = mkVar(7, "s", sendableI32);
		var pSub = mkVar(8, "sub", TClass("beep.SubMut", []));
		var pLocal = mkVar(9, "localVal", i32Ty, true, false);
		var pAcc = mkVar(12, "acc", i32Ty, true, true);
		var pF64A = mkVar(13, "a", f64AccTy);
		var pF64B = mkVar(14, "b", f64AccTy);

		var coreClass = mkClass(
			5, ["beep"], "Core",
			[],
			[
				mkStaticMethod("f32Add", mkFunc(
					[pA, pB],
					f32ValTy,
					mkExpr(EReturn(
						mkExpr(EBinOp(BOAdd, mkExpr(ELocal(pA), f32ValTy, FRValue), mkExpr(ELocal(pB), f32ValTy, FRValue)), f32ValTy, FRValue)
					), f32ValTy, FRValue)
				), 0),
				mkStaticMethod("f64Add", mkFunc(
					[pF64A, pF64B],
					f64AccTy,
					mkExpr(EReturn(
						mkExpr(EBinOp(BOAdd, mkExpr(ELocal(pF64A), f64AccTy, FRAccumulator), mkExpr(ELocal(pF64B), f64AccTy, FRAccumulator)), f64AccTy, FRAccumulator)
					), f64AccTy, FRAccumulator)
				), 1),
				mkStaticMethod("safeDiv", mkFunc(
					[pX, pY],
					resultI32Str,
					mkExpr(EIf(
						mkExpr(EBinOp(BOEq, mkExpr(ELocal(pY), i32Ty), mkExpr(EConst(ICInt(0)), i32Ty)), TBool),
						mkExpr(EReturn(
							mkExpr(ECall(
								mkExpr(EField(mkExpr(ETypeExpr("std.Result"), resultI32Str), "Err", true), resultI32Str),
								[mkExpr(EConst(ICString("div_by_zero")), strTy)]
							), resultI32Str)
						), resultI32Str),
						mkExpr(EReturn(
							mkExpr(ECall(
								mkExpr(EField(mkExpr(ETypeExpr("std.Result"), resultI32Str), "Ok", true), resultI32Str),
								[mkExpr(EBinOp(BODiv, mkExpr(ELocal(pX), i32Ty), mkExpr(ELocal(pY), i32Ty)), i32Ty)]
							), resultI32Str)
						), resultI32Str)
					), TVoid)
				), 2),
				mkStaticMethod("echoBytes", mkFunc(
					[pBuf],
					bytesTy,
					mkExpr(EReturn(
						mkExpr(ECall(mkExpr(EField(mkExpr(ELocal(pBuf), bytesTy), "to_vec", false), bytesTy), []), bytesTy)
					), bytesTy)
				), 3),
				mkStaticMethod("stripVmOps", mkFunc(
					[pX],
					i32Ty,
					mkExpr(EBlock([
						mkExpr(EMeta({name: "drop_local", params: ["x"]}, mkExpr(ELocal(pX), i32Ty)), TVoid),
						mkExpr(EMeta({name: ":move_local", params: ["x"]}, mkExpr(ELocal(pX), i32Ty)), TVoid),
						mkExpr(ECall(mkExpr(ELocal(mkVar(99, "drop_local", TVoid)), TVoid), [mkExpr(ELocal(pX), i32Ty)]), TVoid),
						mkExpr(ECall(mkExpr(ELocal(mkVar(98, "move_local", TVoid)), TVoid), [mkExpr(ELocal(pX), i32Ty)]), TVoid),
						mkExpr(EReturn(mkExpr(ELocal(pX), i32Ty)), i32Ty)
					]), i32Ty)
				), 4),
				mkStaticMethod("gen", mkFunc(
					[pGen],
					i32Ty,
					mkExpr(EReturn(mkExpr(ELocal(pGen), i32Ty)), i32Ty)
				), 5),
				mkStaticMethod("takeSendable", mkFunc(
					[pSend],
					sendableI32,
					mkExpr(EReturn(mkExpr(ELocal(pSend), sendableI32)), sendableI32)
				), 6),
				mkStaticMethod("useInout", mkFunc(
					[pAcc, pY],
					TVoid,
					mkExpr(EBlock([
						mkExpr(EBinOp(BOAssign, mkExpr(ELocal(pAcc), i32Ty), mkExpr(EBinOp(BOAdd, mkExpr(ELocal(pAcc), i32Ty), mkExpr(ELocal(pY), i32Ty)), i32Ty)), TVoid)
					]), TVoid)
				), 7),
				mkStaticMethod("callInheritedInout", mkFunc(
					[pSub, pX],
					i32Ty,
					mkExpr(EBlock([
						mkExpr(EVar(pLocal, mkExpr(ELocal(pX), i32Ty)), TVoid),
						mkExpr(ECall(
							mkExpr(EField(mkExpr(ELocal(pSub), TClass("beep.SubMut", [])), "addInto", false), TVoid),
							[mkExpr(ELocal(pLocal), i32Ty), mkExpr(EConst(ICInt(7)), i32Ty)]
						), TVoid),
						mkExpr(EReturn(mkExpr(ELocal(pLocal), i32Ty)), i32Ty)
					]), i32Ty)
				), 8),
				mkStaticMethod("cowUpdateRec", mkFunc(
					[
						mkVar(20, "s", TAbstract("std.Sendable", [TClass("beep.OrderedRec", [])], TClass("beep.OrderedRec", [])), true, false),
						mkVar(21, "val", i32Ty)
					],
					TAbstract("std.Sendable", [TClass("beep.OrderedRec", [])], TClass("beep.OrderedRec", [])),
					mkExpr(EBlock([
						mkExpr(EBinOp(
							BOAssign,
							mkExpr(EField(mkExpr(ELocal(mkVar(20, "s", TAbstract("std.Sendable", [TClass("beep.OrderedRec", [])], TClass("beep.OrderedRec", [])), true, false)), TAbstract("std.Sendable", [TClass("beep.OrderedRec", [])], TClass("beep.OrderedRec", []))), "second", false), i32Ty),
							mkExpr(ELocal(mkVar(21, "val", i32Ty)), i32Ty)
						), TVoid),
						mkExpr(EReturn(mkExpr(ELocal(mkVar(20, "s", TAbstract("std.Sendable", [TClass("beep.OrderedRec", [])], TClass("beep.OrderedRec", [])), true, false)), TAbstract("std.Sendable", [TClass("beep.OrderedRec", [])], TClass("beep.OrderedRec", [])))), TAbstract("std.Sendable", [TClass("beep.OrderedRec", [])], TClass("beep.OrderedRec", [])))
					]), TAbstract("std.Sendable", [TClass("beep.OrderedRec", [])], TClass("beep.OrderedRec", [])))
				), 9),
				mkStaticMethod("callLocalInout", mkFunc(
					[
						mkVar(22, "fnCb", TFn([mkVar(23, "acc", i32Ty, true, true), mkVar(24, "d", i32Ty)], TVoid)),
						mkVar(25, "initVal", i32Ty)
					],
					i32Ty,
					mkExpr(EBlock([
						mkExpr(EVar(mkVar(26, "cur", i32Ty, true, false), mkExpr(ELocal(mkVar(25, "initVal", i32Ty)), i32Ty)), TVoid),
						mkExpr(ECall(
							mkExpr(ELocal(mkVar(22, "fnCb", TFn([mkVar(23, "acc", i32Ty, true, true), mkVar(24, "d", i32Ty)], TVoid))), TFn([mkVar(23, "acc", i32Ty, true, true), mkVar(24, "d", i32Ty)], TVoid)),
							[mkExpr(ELocal(mkVar(26, "cur", i32Ty, true, false)), i32Ty), mkExpr(EConst(ICInt(5)), i32Ty)]
						), TVoid),
						mkExpr(EReturn(mkExpr(ELocal(mkVar(26, "cur", i32Ty, true, false)), i32Ty)), i32Ty)
					]), i32Ty)
				), 10),
				mkStaticMethod("mkExprAdd", mkFunc(
					[
						mkVar(27, "left", TEnum("beep.ExprTree", [])),
						mkVar(28, "right", TEnum("beep.ExprTree", []))
					],
					TEnum("beep.ExprTree", []),
					mkExpr(EReturn(
						mkExpr(ECall(
							mkExpr(EField(mkExpr(ETypeExpr("beep.ExprTree"), TEnum("beep.ExprTree", [])), "Add", true), TEnum("beep.ExprTree", [])),
							[mkExpr(ELocal(mkVar(27, "left", TEnum("beep.ExprTree", []))), TEnum("beep.ExprTree", [])), mkExpr(ELocal(mkVar(28, "right", TEnum("beep.ExprTree", []))), TEnum("beep.ExprTree", []))]
						), TEnum("beep.ExprTree", []))
					), TEnum("beep.ExprTree", []))
				), 11)
			],
			0,
			[],
			null
		);

		// 5. Mutually recursive structs NodeA <-> NodeB (dual partner fields p1, p2)
		var nodeAClass = mkClass(
			7, ["beep"], "NodeA",
			[
				mkVarField("id", i32Ty, 0),
				mkVarField("p1", TNull(TClass("beep.NodeB", [])), 1),
				mkVarField("p2", TNull(TClass("beep.NodeB", [])), 2)
			],
			[],
			DeclMetaFlags.VALUE_TYPE,
			[],
			null
		);
		var nodeBClass = mkClass(
			8, ["beep"], "NodeB",
			[
				mkVarField("tag", i32Ty, 0),
				mkVarField("back", TNull(TClass("beep.NodeA", [])), 1)
			],
			[],
			DeclMetaFlags.VALUE_TYPE,
			[],
			null
		);

		// 6. Recursive enum ExprTree { Lit(val: Int), Add(left: ExprTree, right: ExprTree) }
		var exprTreeTy = TEnum("beep.ExprTree", []);
		var litArg = mkVar(30, "val", i32Ty);
		var leftArg = mkVar(31, "left", exprTreeTy);
		var rightArg = mkVar(32, "right", exprTreeTy);
		var exprTreeEnum:IrEnumDecl = {
			typeId: 9,
			fullName: "beep.ExprTree",
			pack: ["beep"],
			name: "ExprTree",
			meta: [],
			metaFlags: 0,
			reprRole: RREnum,
			capFlags: 0,
			typeParams: [],
			ctors: [
				{name: "Lit", index: 0, args: [litArg], ty: TFn([litArg], exprTreeTy), declOrder: 0, span: sp()},
				{name: "Add", index: 1, args: [leftArg, rightArg], ty: TFn([leftArg, rightArg], exprTreeTy), declOrder: 1, span: sp()}
			],
			declOrder: 9,
			span: sp()
		};

		// 7. Read-only @host class (MUST stay Send + Sync, NO borrow_lock)
		var roHostClass = mkClass(
			10, ["beep"], "RoHostConfig",
			[mkVarField("maxItems", i32Ty, 0, true)],
			[],
			0,
			[],
			null,
			[{name: "host", params: []}]
		);

		// 8. Mutable @host class (MUST embed borrow_lock + guarded try_get/try_set)
		var mutHostClass = mkClass(
			11, ["beep"], "MutHostCounter",
			[mkVarField("count", i32Ty, 0, false)],
			[],
			0,
			[],
			null,
			[{name: "host", params: []}]
		);

		var dataTables:Array<IrDataTable> = [
			{
				name: "lateInts",
				kind: DKInts,
				intValues: [10, 20, 30],
				stringValues: [],
				floatValues: [],
				byteValues: [],
				declOrder: 2,
				isExported: true
			},
			{
				name: "earlyBytes",
				kind: DKBytes,
				intValues: [],
				stringValues: [],
				floatValues: [],
				byteValues: [1, 2, 255, 0],
				declOrder: 0,
				isExported: true
			},
			{
				name: "specialFloats",
				kind: DKFloats,
				intValues: [],
				stringValues: [],
				floatValues: ["NaN", "Infinity", "-Infinity", "1.5"],
				byteValues: [],
				declOrder: 1,
				isExported: true
			},
			{
				name: "labels",
				kind: DKStrings,
				intValues: [],
				stringValues: ["alpha", "beta"],
				floatValues: [],
				byteValues: [],
				declOrder: 3,
				isExported: true
			}
		];

		var beepMod:IrModule = {
			name: "beep.Core",
			fileIdx: 0,
			filePath: "packages/beep/trywrites/Core.beep",
			imports: [],
			decls: [
				IDClass(orderedClass),
				IDClass(nodeClass),
				IDClass(baseClass),
				IDClass(subClass),
				IDClass(nodeAClass),
				IDClass(nodeBClass),
				IDEnum(exprTreeEnum),
				IDClass(roHostClass),
				IDClass(mutHostClass),
				IDClass(coreClass)
			],
			dataTables: dataTables,
			span: sp()
		};

		// Beep module with filePath == null identified via decl meta
		var nbA = mkVar(60, "a", f32ValTy);
		var nbB = mkVar(61, "b", f32ValTy);
		var nullPathBeepClass = mkClass(
			12, ["beep"], "NullPathBeep",
			[],
			[
				mkStaticMethod("addVal", mkFunc(
					[nbA, nbB],
					f32ValTy,
					mkExpr(EReturn(
						mkExpr(EBinOp(BOAdd, mkExpr(ELocal(nbA), f32ValTy, FRValue), mkExpr(ELocal(nbB), f32ValTy, FRValue)), f32ValTy, FRValue)
					), f32ValTy, FRValue)
				), 0)
			],
			0,
			[],
			null,
			[{name: "beep", params: []}]
		);
		var nullPathBeepMod:IrModule = {
			name: "beep.NullPathBeep",
			fileIdx: 2,
			filePath: null,
			imports: [],
			decls: [IDClass(nullPathBeepClass)],
			dataTables: [],
			span: sp()
		};

		// Non-.beep Haxe module MUST keep 64-bit f64 even for FRValue
		var hA = mkVar(50, "a", f32ValTy);
		var hB = mkVar(51, "b", f32ValTy);
		var hxClass = mkClass(
			6, ["other"], "HxMath",
			[],
			[
				mkStaticMethod("addFloat", mkFunc(
					[hA, hB],
					f32ValTy,
					mkExpr(EReturn(
						mkExpr(EBinOp(BOAdd, mkExpr(ELocal(hA), f32ValTy, FRValue), mkExpr(ELocal(hB), f32ValTy, FRValue)), f32ValTy, FRValue)
					), f32ValTy, FRValue)
				), 0)
			],
			0,
			[],
			null
		);

		var hxMod:IrModule = {
			name: "other.HxMath",
			fileIdx: 1,
			filePath: "src/other/HxMath.hx",
			imports: [],
			decls: [IDClass(hxClass)],
			dataTables: [],
			span: sp()
		};

		return {
			formatVersion: 1,
			mainModule: null,
			mainType: null,
			modules: [beepMod, nullPathBeepMod, hxMod]
		};
	}

	public static function main():Void {
		var args = HostIo.args();
		var emitDir:Null<String> = null;
		var ai = 0;
		while (ai < args.length) {
			if (args[ai] == "--emit-dir" && ai + 1 < args.length) {
				emitDir = args[ai + 1];
				ai = ai + 2;
			} else {
				ai = ai + 1;
			}
		}

		var outDir = emitDir != null ? emitDir : "/tmp/wu46-rust-test";
		var prog = buildBeepProgram();
		var view = new IrView(prog);
		var ctx = new CompileContext(
			{
				targetName: "rust",
				outDir: outDir,
				sourceRoots: []
			},
			[{key: "crate-name", value: "beep_wu46_gate"}]
		);
		var sink = new EmitSink();
		RustCompiler.emitCrateViaTast(view, ctx, sink);

		var coreRs = sink.get("src/beep/core.rs");
		var hxMathRs = sink.get("src/other/hx_math.rs");
		var libRs = sink.get("src/lib.rs");
		var cargoToml = sink.get("Cargo.toml");

		check(coreRs != null && coreRs.length > 0, "emits src/beep/core.rs");
		check(hxMathRs != null && hxMathRs.length > 0, "emits src/other/hx_math.rs");
		check(libRs != null && libRs.length > 0, "emits src/lib.rs");
		check(cargoToml != null && cargoToml.length > 0, "emits Cargo.toml");

		if (coreRs != null) {
			// 1. drop_local / move_local stripped (EMeta + ECall)
			check(!contains(coreRs, "drop_local"), "strips drop_local from core.rs");
			check(!contains(coreRs, "move_local"), "strips move_local from core.rs");
			// 2. Zero unsafe / unwrap / expect / mul_add / OnceLock
			check(!contains(coreRs, "unsafe"), "zero unsafe in core.rs");
			check(!contains(coreRs, ".unwrap("), "zero .unwrap( in core.rs");
			check(!contains(coreRs, ".expect("), "zero .expect( in core.rs");
			check(!contains(coreRs, "mul_add"), "zero mul_add in core.rs");
			check(!contains(coreRs, "OnceLock"), "zero OnceLock in core.rs");

			// 3. Struct field declOrder preserved + keyword escaping `r#gen`
			var posGen = coreRs.indexOf("r#gen: i32,");
			var posSecond = coreRs.indexOf("second: i32,");
			var posThird = coreRs.indexOf("third: i32,");
			check(posGen >= 0 && posSecond > posGen && posThird > posSecond, "OrderedRec fields sorted by declOrder (r#gen, second, third)");
			check(contains(coreRs, "pub fn r#gen("), "escapes keyword gen fn name as r#gen");

			// 4. Float32 role mode in .beep module
			check(contains(coreRs, "pub fn f32_add(a: f32, b: f32) -> f32"), "f32_add uses f32 in .beep module");
			check(contains(coreRs, "pub fn f64_add(a: f64, b: f64) -> f64"), "f64_add preserves f64 for FRAccumulator in .beep module");

			// 5. Result<T, E>
			check(contains(coreRs, "Result<i32, String>"), "safe_div returns Result<i32, String>");
			check(contains(coreRs, "Ok(") && contains(coreRs, "Err("), "safe_div emits Ok and Err");

			// 6. Bytes param &[u8] and return Vec<u8>
			check(contains(coreRs, "pub fn echo_bytes(buf: &[u8]) -> Vec<u8>"), "echo_bytes maps param to &[u8] and return to Vec<u8>");

			// 7. Sendable -> Arc<T>
			check(contains(coreRs, "std::sync::Arc<i32>"), "Sendable<Int> maps to std::sync::Arc<i32>");

			// 8. Recursive generic struct wrapped in Option<Box<Node<T>>>
			check(contains(coreRs, "Option<Box<Node<T>>>"), "Node<T>.next wrapped in Option<Box<Node<T>>>");
			// 8b. Mutually recursive structs NodeA <-> NodeB break cycle with Option<Box<...>> for ALL partner fields
			check(contains(coreRs, "p1: Option<Box<NodeB>>") && contains(coreRs, "p2: Option<Box<NodeB>>"), "mutually recursive NodeA<->NodeB boxes both p1 and p2 as Option<Box<NodeB>>");
			// 8c. Recursive enum ExprTree wraps recursive fields in Box<ExprTree>
			check(contains(coreRs, "left: std::boxed::Box<ExprTree>") || contains(coreRs, "left: Box<ExprTree>"), "ExprTree::Add wraps left in Box<ExprTree>");
			check(contains(coreRs, "right: std::boxed::Box<ExprTree>") || contains(coreRs, "right: Box<ExprTree>"), "ExprTree::Add wraps right in Box<ExprTree>");
			check(contains(coreRs, "Box::new("), "ExprTree::Add constructor wraps operands in Box::new");

			// 8d. Read-only @host class has NO borrow_lock; mutable @host class embeds borrow_lock + try_get/try_set
			var roIdx = coreRs.indexOf("struct RoHostConfig");
			var roEnd = roIdx >= 0 ? coreRs.indexOf("}", roIdx) : -1;
			var roBlock = (roIdx >= 0 && roEnd > roIdx) ? coreRs.substr(roIdx, roEnd - roIdx) : "";
			check(roIdx >= 0 && !contains(roBlock, "borrow_lock"), "read-only @host RoHostConfig omits borrow_lock");
			check(contains(coreRs, "borrow_lock: crate::boring_rt::BorrowLock"), "mutable @host MutHostCounter embeds BorrowLock");
			check(contains(coreRs, "pub fn try_get_count") && contains(coreRs, "pub fn try_set_count"), "MutHostCounter emits try_get_count / try_set_count");

			// 8e. Sendable CoW write emits std::sync::Arc::make_mut
			check(contains(coreRs, "std::sync::Arc::make_mut"), "cowUpdateRec emits std::sync::Arc::make_mut");

			// 9. inout param -> &mut T and inherited + local/TFn inout call-site -> &mut
			check(contains(coreRs, "acc: &mut i32"), "inout param lowered to &mut i32");
			check(contains(coreRs, "&mut local_val"), "inherited inout call site wraps arg in &mut");
			check(contains(coreRs, "&mut cur"), "ELocal/TFn inout call site wraps arg in &mut");

			// 10. DATA tables emitted sorted by declOrder as immutable slices
			var posEarly = coreRs.indexOf("EARLY_BYTES: &[u8]");
			var posFloats = coreRs.indexOf("SPECIAL_FLOATS: &[f64]");
			var posLate = coreRs.indexOf("LATE_INTS: &[i32]");
			var posLabels = coreRs.indexOf("LABELS: &[&'static str]");
			check(posEarly >= 0 && posFloats > posEarly && posLate > posFloats && posLabels > posLate, "DATA tables sorted by declOrder as immutable slices");
			check(contains(coreRs, "f64::NAN") && contains(coreRs, "f64::INFINITY") && contains(coreRs, "f64::NEG_INFINITY"), "DKFloats emits NaN/Inf/-Inf");
		}

		var nullPathRs = sink.get("src/beep/null_path_beep.rs");
		check(nullPathRs != null && contains(nullPathRs, "pub fn add_val(a: f32, b: f32) -> f32"), "filePath==null Beep module lowers FRValue to f32");

		var bareProg:IrProgram = {
			formatVersion: 1,
			mainModule: null,
			mainType: null,
			resultEscape: bir.IrTypes.ResultEscapeKind.REValueResult,
			modules: []
		};
		var bareMod:IrModule = {
			name: "beep.Bare",
			fileIdx: 0,
			filePath: null,
			imports: [],
			decls: [],
			dataTables: [],
			span: sp()
		};
		check(RustAstPipeline.isBeepModule(bareMod, bareProg), "isBeepModule detects REValueResult program with null filePath");
		check(!RustAstPipeline.isBeepModule(bareMod, null), "isBeepModule returns false without filePath, meta, or Beep program flag");

		if (hxMathRs != null) {
			check(contains(hxMathRs, "pub fn add_float(a: f64, b: f64) -> f64"), "non-.beep module preserves f64 for FRValue");
			check(!RustLowerType.activeBeepFloatRoleMode, "activeBeepFloatRoleMode restored to false");
		}

		if (libRs != null) {
			check(contains(libRs, "pub struct Utf16Cursor"), "lib.rs emits Utf16Cursor");
			check(contains(libRs, "pub struct CowValue"), "lib.rs emits CowValue");
			check(contains(libRs, "std::sync::Arc::make_mut"), "CowValue uses Arc::make_mut");
			check(contains(libRs, "pub struct BorrowLock"), "lib.rs emits BorrowLock");
			check(contains(libRs, "read_depth") && contains(libRs, "writing"), "BorrowLock tracks read_depth and writing");
			check(!contains(libRs, "OnceLock"), "lib.rs has zero OnceLock landmark table");
			check(!contains(libRs, "unsafe"), "lib.rs has zero unsafe");
			check(!contains(libRs, ".unwrap("), "lib.rs has zero .unwrap(");
			check(!contains(libRs, ".expect("), "lib.rs has zero .expect(");
		}

		if (emitDir != null) {
			switch (sink.flushToDisk(emitDir)) {
				case Ok(_):
					check(true, "flushed emitted Rust crate to " + emitDir);
				case Err(msg):
					check(false, "failed to flush emitted Rust crate: " + msg);
			}
		}

		HostIo.printLine("RustBeepLowerTests: " + Std.string(passed) + " passed, " + Std.string(failed) + " failed");
		if (failed > 0) {
			HostIo.exit(1);
		}
	}
}
