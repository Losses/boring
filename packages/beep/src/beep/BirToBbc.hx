package beep;

import bir.BirMeta;
import bir.BirVerify;
import bir.IrAst.IrBinOp;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrConst;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrFlowFrameDesc;
import bir.IrAst.IrFunc;
import bir.IrAst.IrSpan;
import bir.IrAst.IrTypeDecl;
import bir.IrAst.IrUnOp;
import bir.IrAst.IrVar;
import bir.IrModule.IrDataTable;
import bir.IrModule.IrDataTableUtil;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.BirResult;
import bir.IrTypes.CapFlags;
import bir.IrTypes.CastKind;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import bir.IrTypes.ReprRole;
import haxe.io.Bytes;
import haxe.io.BytesBuffer;
import haxe.io.FPHelper;
import std.HashMap;
import std.Result;
import beep.BbcWriter;

typedef BirToBbcError = {
	code:String,
	message:String,
	line:Int,
	col:Int
}

typedef BirToBbcTypeFnSpec = {
	name:String,
	paramCount:Int,
	irCanonical:String,
	isExported:Bool
}

typedef BirToBbcOptions = {
	?includeSmap:Bool,
	?untrustedPlugin:Bool,
	?skipVerify:Bool,
	?moduleName:Null<String>,
	?headerFlagsOverride:Null<Int>,
	?compilerSemanticsVersion:Null<String>,
	?typeVmMaxRecursionDepth:Null<Int>,
	?typeVmMaxFuel:Null<Int>,
	?typeVmMaxCacheEntries:Null<Int>,
	?typeVmMaxKeyLength:Null<Int>,
	?typeFns:Null<Array<BirToBbcTypeFnSpec>>,
	?extraHostFns:Null<Array<String>>
}

private typedef BbMetaDecl = {
	declOrder:Int,
	declKind:Int,
	namePoolIdx:Int,
	capFlags:Int,
	isPub:Int
}

private typedef BbFnBody = {
	fnIdx:Int,
	localCount:Int,
	inoutMask:Int,
	code:Bytes
}

private typedef BbSmapEntry = {
	kind:Int,
	itemIdx:Int,
	line:Int,
	col:Int
}

private typedef BbSection = {
	id:Int,
	flags:Int,
	payload:Bytes
}

private typedef BbCodeBuf = {
	bytes:Array<Int>
}

private typedef BbLoopCtx = {
	breakPatchOffsets:Array<Int>,
	continuePatchOffsets:Array<Int>,
	useStructuredLoop:Bool
}

private typedef BbTryCtx = {
	loopDepth:Int,
	exitKindSlot:Int,
	retValSlot:Int,
	exitPatchOffsets:Array<Int>,
	hasReturnExit:Bool,
	hasBreakExit:Bool,
	hasContinueExit:Bool
}

private typedef BbFlowResumeSite = {
	stateIdx:Int,
	resumePc:Int
}

/**
 * Lowers a verified unified bir.IrProgram into a canonical BBBC (.bbc) container
 * using the 46 canonical opcodes (0x01-0x2E) defined in docs/bbc-binary.md.
 *
 * Pure Boring: zero raw AST bypass, zero VM execution imports.
 */
@:allow(beep.BirToBbcAssertTest)
class BirToBbc {
	public static function emit(
		prog:IrProgram,
		?options:BirToBbcOptions
	):Result<BbcEmitResult, BirToBbcError> {
		var includeSmap = (options != null && options.includeSmap != null) ? options.includeSmap : true;
		var untrusted = (options != null && options.untrustedPlugin != null) ? options.untrustedPlugin : false;
		var skipVerify = (options != null && options.skipVerify != null) ? options.skipVerify : false;

		if (options != null && options.headerFlagsOverride != null) {
			var ov:Int = options.headerFlagsOverride;
			var flagHasSmap = (ov & BbcWriter.FLAG_HAS_DEBUG_SMAP) != 0;
			if (flagHasSmap != includeSmap) {
				return Err({
					code: "SMAP_FLAG_MISMATCH",
					message: "header FLAG_HAS_DEBUG_SMAP does not match includeSmap option",
					line: 1,
					col: 1
				});
			}
		}

		if (prog.modules.length == 0) {
			return Err({
				code: "EMPTY_PROGRAM",
				message: "IrProgram has no modules to emit",
				line: 1,
				col: 1
			});
		}

		if (!skipVerify) {
			var verRes = BirVerify.verifyProgram(prog);
			switch (verRes) {
				case Ok(_):
				case Err(verErr):
					var firstMsg = verErr.length > 0 ? verErr : "BIR verification failed";
					return Err({
						code: "BIR_VERIFY_FAILED",
						message: firstMsg,
						line: 1,
						col: 1
					});
			}
		}

		var compilerSemVer = (options != null && options.compilerSemanticsVersion != null)
			? options.compilerSemanticsVersion
			: BbcWriter.DEFAULT_COMPILER_SEMANTICS_VERSION;
		var tvmDepth = (options != null && options.typeVmMaxRecursionDepth != null)
			? options.typeVmMaxRecursionDepth
			: BbcWriter.DEFAULT_TVM_MAX_DEPTH;
		var tvmFuel = (options != null && options.typeVmMaxFuel != null)
			? options.typeVmMaxFuel
			: BbcWriter.DEFAULT_TVM_MAX_FUEL;
		var tvmCache = (options != null && options.typeVmMaxCacheEntries != null)
			? options.typeVmMaxCacheEntries
			: BbcWriter.DEFAULT_TVM_MAX_CACHE;
		var tvmKeyLen = (options != null && options.typeVmMaxKeyLength != null)
			? options.typeVmMaxKeyLength
			: BbcWriter.DEFAULT_TVM_MAX_KEY_LEN;
		var typeFnSpecs:Array<BirToBbcTypeFnSpec> = (options != null && options.typeFns != null)
			? options.typeFns
			: [];
		var extraHosts:Array<String> = (options != null && options.extraHostFns != null)
			? options.extraHostFns
			: [];

		var emitter = new BirToBbc(includeSmap, untrusted, compilerSemVer, tvmDepth, tvmFuel, tvmCache, tvmKeyLen, typeFnSpecs, extraHosts);
		var targetModName = (options != null && options.moduleName != null) ? options.moduleName : null;
		return emitter.emitProgram(prog, targetModName);
	}

	public static function verifyLinkSignature(expectedSigHash:String, actualSigHash:String):Result<Bool, BirToBbcError> {
		if (expectedSigHash != actualSigHash) {
			return Err({
				code: "SIGNATURE_HASH_MISMATCH",
				message: "upstream signatureHash mismatch: expected " + expectedSigHash + ", got " + actualSigHash,
				line: 1,
				col: 1
			});
		}
		return Ok(true);
	}

	var includeSmap:Bool;
	var untrustedPlugin:Bool;
	var compilerSemanticsVersion:String;
	var typeVmMaxRecursionDepth:Int;
	var typeVmMaxFuel:Int;
	var typeVmMaxCacheEntries:Int;
	var typeVmMaxKeyLength:Int;
	var typeFnSpecs:Array<BirToBbcTypeFnSpec>;
	var extraHostFns:Array<String>;
	var poolStrings:Array<String>;
	var poolMap:HashMap<String, Int>;
	var sigDescs:Array<BbcSigDesc>;
	var metaDecls:Array<BbMetaDecl>;
	var bodyConsts:Array<BbcBodyConst>;
	var bodyConstMap:HashMap<String, Int>;
	var bodyBytesBuckets:HashMap<Int, Array<Int>>;
	var fnBodies:Array<BbFnBody>;
	var smapEntries:Array<BbSmapEntry>;
	var smapStmtCounter:Int;
	var smapFiles:Array<String>;
	var currentFilePath:String;
	var dataTables:Array<IrDataTable>;
	var fnIndexByName:HashMap<String, Int>;
	var fnIndexKeys:Array<String>;
	var instanceFnSet:HashMap<String, Bool>;
	var autoInoutMaskByFnIdx:HashMap<Int, Int>;
	var currentClass:Null<IrClassDecl>;
	var currentFnHasImplicitThis:Bool;
	var fnSigSlotByIdx:Array<Int>;
	var classByName:HashMap<String, IrClassDecl>;
	var ifaceByName:HashMap<String, IrClassDecl>;
	var enumCtorTagByName:HashMap<String, Int>;
	var staticFieldInitByName:HashMap<String, IrExpr>;
	var staticInitInProgress:HashMap<String, Bool>;
	var nextFnPreIdx:Int;
	var nextTempVarId:Int;
	var ifaceTypeIdxByName:HashMap<String, Int>;
	var nextIfaceTypeIdx:Int;
	var concreteTypeIdxByName:HashMap<String, Int>;
	var nextConcreteTypeIdx:Int;
	var ifaceMethodIdxByKey:HashMap<String, Int>;
	var ifaceNextMethodIdxByName:HashMap<String, Int>;
	var loopStack:Array<BbLoopCtx>;
	var tryStack:Array<BbTryCtx>;
	var lastExprPushedValue:Bool;
	var currentFnDiscardSlot:Int;
	var currentFnParamIds:HashMap<Int, Bool>;
	var currentDeferCapturedVarIds:HashMap<Int, Bool>;
	var currentFlowFrame:Null<IrFlowFrameDesc>;
	var currentFlowFrameSlot:Int;
	var currentFlowStateSlot:Int;
	var currentFlowSlotByVarId:Null<HashMap<Int, Int>>;
	var currentFlowVarIds:Array<Int>;
	var currentFlowLiveVarIds:HashMap<Int, Bool>;
	var currentFlowInitVarIds:HashMap<Int, Bool>;
	var currentFlowDispatchPatches:Array<Int>;
	var currentFlowResumeSites:Array<BbFlowResumeSite>;
	var emitErr:Null<BirToBbcError>;

	function new(
		includeSmap:Bool,
		untrustedPlugin:Bool,
		compilerSemanticsVersion:String,
		typeVmMaxRecursionDepth:Int,
		typeVmMaxFuel:Int,
		typeVmMaxCacheEntries:Int,
		typeVmMaxKeyLength:Int,
		typeFnSpecs:Array<BirToBbcTypeFnSpec>,
		extraHostFns:Array<String>
	) {
		this.includeSmap = includeSmap;
		this.untrustedPlugin = untrustedPlugin;
		this.compilerSemanticsVersion = compilerSemanticsVersion;
		this.typeVmMaxRecursionDepth = typeVmMaxRecursionDepth;
		this.typeVmMaxFuel = typeVmMaxFuel;
		this.typeVmMaxCacheEntries = typeVmMaxCacheEntries;
		this.typeVmMaxKeyLength = typeVmMaxKeyLength;
		this.typeFnSpecs = typeFnSpecs;
		this.extraHostFns = extraHostFns;
		this.poolStrings = [];
		this.poolMap = new HashMap<String, Int>();
		this.sigDescs = [];
		this.metaDecls = [];
		this.bodyConsts = [];
		this.bodyConstMap = new HashMap<String, Int>();
		this.bodyBytesBuckets = new HashMap<Int, Array<Int>>();
		this.fnBodies = [];
		this.smapEntries = [];
		this.smapStmtCounter = 0;
		this.smapFiles = [];
		this.currentFilePath = "";
		this.dataTables = [];
		this.fnIndexByName = new HashMap<String, Int>();
		this.fnIndexKeys = [];
		this.instanceFnSet = new HashMap<String, Bool>();
		this.autoInoutMaskByFnIdx = new HashMap<Int, Int>();
		this.currentClass = null;
		this.currentFnHasImplicitThis = false;
		this.fnSigSlotByIdx = [];
		this.classByName = new HashMap<String, IrClassDecl>();
		this.ifaceByName = new HashMap<String, IrClassDecl>();
		this.enumCtorTagByName = new HashMap<String, Int>();
		this.staticFieldInitByName = new HashMap<String, IrExpr>();
		this.staticInitInProgress = new HashMap<String, Bool>();
		this.nextFnPreIdx = 0;
		this.nextTempVarId = -100000;
		this.ifaceTypeIdxByName = new HashMap<String, Int>();
		this.nextIfaceTypeIdx = 0;
		this.concreteTypeIdxByName = new HashMap<String, Int>();
		this.nextConcreteTypeIdx = 0;
		this.ifaceMethodIdxByKey = new HashMap<String, Int>();
		this.ifaceNextMethodIdxByName = new HashMap<String, Int>();
		this.loopStack = [];
		this.tryStack = [];
		this.lastExprPushedValue = true;
		this.currentFnDiscardSlot = -1;
		this.currentFnParamIds = new HashMap<Int, Bool>();
		this.currentDeferCapturedVarIds = new HashMap<Int, Bool>();
		this.currentFlowFrame = null;
		this.currentFlowFrameSlot = -1;
		this.currentFlowStateSlot = -1;
		this.currentFlowSlotByVarId = null;
		this.currentFlowVarIds = [];
		this.currentFlowLiveVarIds = new HashMap<Int, Bool>();
		this.currentFlowInitVarIds = new HashMap<Int, Bool>();
		this.currentFlowDispatchPatches = [];
		this.currentFlowResumeSites = [];
		this.emitErr = null;
	}

	function internIfaceTypeIdx(name:String):Int {
		var existing = ifaceTypeIdxByName.get(name);
		if (existing != null) return existing;
		var id = nextIfaceTypeIdx;
		nextIfaceTypeIdx = nextIfaceTypeIdx + 1;
		ifaceTypeIdxByName.set(name, id);
		return id;
	}

	function internConcreteTypeIdx(name:String):Int {
		var existing = concreteTypeIdxByName.get(name);
		if (existing != null) return existing;
		var id = nextConcreteTypeIdx;
		nextConcreteTypeIdx = nextConcreteTypeIdx + 1;
		concreteTypeIdxByName.set(name, id);
		return id;
	}

	function internIfaceMethodIdx(ifaceName:String, methodName:String):Int {
		var key = ifaceName + "." + methodName;
		var existing = ifaceMethodIdxByKey.get(key);
		if (existing != null) return existing;
		var nextId = ifaceNextMethodIdxByName.get(ifaceName);
		var id = nextId != null ? nextId : 0;
		ifaceNextMethodIdxByName.set(ifaceName, id + 1);
		ifaceMethodIdxByKey.set(key, id);
		return id;
	}

	function allocTempVarId():Int {
		var id = nextTempVarId;
		nextTempVarId = nextTempVarId - 1;
		return id;
	}

	function recordSmapFile(filePath:String):Void {
		var i = 0;
		while (i < smapFiles.length) {
			if (smapFiles[i] == filePath) return;
			i = i + 1;
		}
		smapFiles.push(filePath);
	}

	function setError(code:String, message:String, span:IrSpan):Void {
		if (emitErr == null) {
			emitErr = {
				code: code,
				message: message,
				line: span.line >= 1 ? span.line : 1,
				col: span.col >= 1 ? span.col : 1
			};
		}
	}

	function internPool(s:String):Int {
		var existing = poolMap.get(s);
		if (existing != null) {
			return existing;
		}
		var idx = poolStrings.length;
		poolStrings.push(s);
		poolMap.set(s, idx);
		return idx;
	}

	function addSig(kind:Int, name:String, detail:String):Void {
		sigDescs.push({
			kind: kind,
			nameIdx: internPool(name),
			detailIdx: internPool(detail)
		});
	}

	function internBodyString(kind:Int, s:String):Int {
		var key = kind + ":" + s;
		var existing = bodyConstMap.get(key);
		if (existing != null) {
			return existing;
		}
		var idx = bodyConsts.length;
		bodyConsts.push({
			kind: kind,
			data: Bytes.ofString(s)
		});
		bodyConstMap.set(key, idx);
		return idx;
	}

	static function hashBytesFnv1a(b:Bytes):Int {
		var h:Int = -2128831035; // 0x811c9dc5
		var i = 0;
		while (i < b.length) {
			h = h ^ (b.get(i) & 0xFF);
			h = (h + (h << 1) + (h << 4) + (h << 7) + (h << 8) + (h << 24)) | 0;
			i = i + 1;
		}
		return h;
	}

	static function bytesEqual(a:Bytes, b:Bytes):Bool {
		if (a.length != b.length) return false;
		var i = 0;
		while (i < a.length) {
			if (a.get(i) != b.get(i)) return false;
			i = i + 1;
		}
		return true;
	}

	function internBodyBytes(b:Bytes):Int {
		var h = hashBytesFnv1a(b);
		var bucket = bodyBytesBuckets.get(h);
		if (bucket != null) {
			var bi = 0;
			while (bi < bucket.length) {
				var existingIdx = bucket[bi];
				if (bytesEqual(bodyConsts[existingIdx].data, b)) {
					return existingIdx;
				}
				bi = bi + 1;
			}
		}
		var idx = bodyConsts.length;
		bodyConsts.push({
			kind: BbcWriter.CONST_BYTES,
			data: b
		});
		if (bucket == null) {
			bodyBytesBuckets.set(h, [idx]);
		} else {
			bucket.push(idx);
		}
		return idx;
	}

	function recordSmap(kind:Int, itemIdx:Int, span:IrSpan):Void {
		if (!includeSmap) return;
		if (span == null || span.line < 1 || span.col < 1) return;
		smapEntries.push({
			kind: kind,
			itemIdx: itemIdx,
			line: span.line,
			col: span.col
		});
	}

	function exprMutatesLocalArray(e:Null<IrExpr>, varId:Int):Bool {
		if (e == null) return false;
		switch (e.kind) {
			case EBinOp(op, lhs, rhs):
				switch (op) {
					case BOAssign | BOAssignOp(_):
						switch (lhs.kind) {
							case EArray(target, _):
								switch (target.kind) {
									case ELocal(tv) if (tv.id == varId):
										return true;
									case _:
								}
							case _:
						}
					case _:
				}
				return exprMutatesLocalArray(lhs, varId) || exprMutatesLocalArray(rhs, varId);
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprMutatesLocalArray(stmts[i], varId)) return true;
					i = i + 1;
				}
				return false;
			case EIf(cond, t, el):
				return exprMutatesLocalArray(cond, varId) || exprMutatesLocalArray(t, varId) || exprMutatesLocalArray(el, varId);
			case EWhile(cond, body, _):
				return exprMutatesLocalArray(cond, varId) || exprMutatesLocalArray(body, varId);
			case ERangeFor(_, s, en, body):
				return exprMutatesLocalArray(s, varId) || exprMutatesLocalArray(en, varId) || exprMutatesLocalArray(body, varId);
			case EVar(_, init):
				return exprMutatesLocalArray(init, varId);
			case EReturn(val):
				return exprMutatesLocalArray(val, varId);
			case ECall(c, args):
				if (exprMutatesLocalArray(c, varId)) return true;
				var i = 0;
				while (i < args.length) {
					if (exprMutatesLocalArray(args[i], varId)) return true;
					i = i + 1;
				}
				return false;
			case _:
				return false;
		}
	}

	function computeAutoInoutMask(fn:IrFunc, hasImplicitThis:Bool):Int {
		switch (fn.retTy) {
			case TVoid:
			case _: return 0;
		}
		var mask = 0;
		var baseSlot = hasImplicitThis ? 1 : 0;
		var ai = 0;
		while (ai < fn.args.length) {
			var arg = fn.args[ai];
			var slot = baseSlot + ai;
			if (slot < 31 && !arg.isInout) {
				var isArr = switch (arg.ty) {
					case TClass(cn, _):
						cn == "Array" || cn == "std.Array" || cn == "MutArray" || cn == "std.MutArray";
					case _: false;
				};
				if (isArr && exprMutatesLocalArray(fn.body, arg.id)) {
					mask = mask | (1 << slot);
				}
			}
			ai = ai + 1;
		}
		return mask;
	}

	function preIndexModuleFunctions(mod:IrModule):Void {
		var di = 0;
		while (di < mod.decls.length) {
			switch (mod.decls[di]) {
				case IDClass(cls):
					if (!classByName.exists(cls.fullName)) {
						classByName.set(cls.fullName, cls);
					}
					if (!classByName.exists(cls.name)) {
						classByName.set(cls.name, cls);
					}
					if (cls.ctor != null) {
						var ctorField:IrField = cls.ctor;
						switch (ctorField.kind) {
							case IFKMethod(_):
								var ctorFull = cls.fullName + ".new";
								instanceFnSet.set(ctorFull, true);
								if (!fnIndexByName.exists(ctorFull)) {
									fnIndexByName.set(ctorFull, nextFnPreIdx);
									fnIndexKeys.push(ctorFull);
									nextFnPreIdx = nextFnPreIdx + 1;
								}
							case IFKVar(_, _):
						}
					}
					var fi = 0;
					while (fi < cls.fields.length) {
						var f = cls.fields[fi];
						switch (f.kind) {
							case IFKMethod(_):
								var full = cls.fullName + "." + f.name;
								instanceFnSet.set(full, true);
								if (!fnIndexByName.exists(full)) {
									fnIndexByName.set(full, nextFnPreIdx);
									fnIndexKeys.push(full);
									nextFnPreIdx = nextFnPreIdx + 1;
								}
							case IFKVar(_, _):
						}
						fi = fi + 1;
					}
					var si = 0;
					while (si < cls.statics.length) {
						var sf = cls.statics[si];
						switch (sf.kind) {
							case IFKMethod(sfn):
								var full = cls.fullName + "." + sf.name;
								var sIdx = nextFnPreIdx;
								if (!fnIndexByName.exists(full)) {
									fnIndexByName.set(full, nextFnPreIdx);
									fnIndexKeys.push(full);
									nextFnPreIdx = nextFnPreIdx + 1;
								} else {
									var existing = fnIndexByName.get(full);
									if (existing != null) sIdx = existing;
								}
								var autoMask = computeAutoInoutMask(sfn, false);
								if (autoMask != 0) {
									autoInoutMaskByFnIdx.set(sIdx, autoMask);
								}
							case IFKVar(_, _):
								if (sf.init != null) {
									var sfInit:IrExpr = sf.init;
									staticFieldInitByName.set(cls.fullName + "." + sf.name, sfInit);
								}
						}
						si = si + 1;
					}
				case IDInterface(iface):
					if (!ifaceByName.exists(iface.fullName)) {
						ifaceByName.set(iface.fullName, iface);
					}
					if (!ifaceByName.exists(iface.name)) {
						ifaceByName.set(iface.name, iface);
					}
					var fi = 0;
					while (fi < iface.fields.length) {
						var f = iface.fields[fi];
						switch (f.kind) {
							case IFKMethod(_):
								var full = iface.fullName + "." + f.name;
								if (!fnIndexByName.exists(full)) {
									fnIndexByName.set(full, nextFnPreIdx);
									fnIndexKeys.push(full);
									nextFnPreIdx = nextFnPreIdx + 1;
								}
							case IFKVar(_, _):
						}
						fi = fi + 1;
					}
				case IDEnum(en):
					var ci = 0;
					while (ci < en.ctors.length) {
						var ctor = en.ctors[ci];
						enumCtorTagByName.set(en.fullName + "." + ctor.name, ctor.index);
						ci = ci + 1;
					}
				case IDAbstract(_) | IDTypedef(_):
			}
			di = di + 1;
		}
	}

	function emitProgram(prog:IrProgram, targetModName:Null<String>):Result<BbcEmitResult, BirToBbcError> {
		var mi = 0;
		while (mi < prog.modules.length) {
			preIndexModuleFunctions(prog.modules[mi]);
			mi = mi + 1;
		}
		// Reserve slots 0..nextFnPreIdx-1 so nested lambdas appended during
		// emission never shift pre-indexed function indices.
		var pi = 0;
		while (pi < nextFnPreIdx) {
			fnBodies.push({
				fnIdx: pi,
				localCount: 0,
				inoutMask: 0,
				code: Bytes.alloc(0)
			});
			fnSigSlotByIdx.push(sigDescs.length);
			sigDescs.push({
				kind: BbcWriter.SIG_FN,
				nameIdx: internPool(""),
				detailIdx: internPool("")
			});
			pi = pi + 1;
		}

		var primaryModName = targetModName != null ? targetModName : (prog.mainModule != null ? prog.mainModule : prog.modules[0].name);
		var moduleNameIdx = internPool(primaryModName);

		mi = 0;
		while (mi < prog.modules.length) {
			var mod = prog.modules[mi];
			currentFilePath = mod.filePath;
			recordSmapFile(mod.filePath);
			emitModuleDecls(mod);
			if (emitErr != null) {
				var err:BirToBbcError = emitErr;
				return Err(err);
			}
			var ti = 0;
			while (ti < mod.dataTables.length) {
				dataTables.push(mod.dataTables[ti]);
				ti = ti + 1;
			}
			mi = mi + 1;
		}

		var smapPath = smapFiles.length > 0 ? smapFiles.join("|") : "";
		return assembleContainer(moduleNameIdx, smapPath);
	}

	function emitModuleDecls(mod:IrModule):Void {
		var di = 0;
		while (di < mod.decls.length) {
			var decl = mod.decls[di];
			if (emitErr != null) return;
			switch (decl) {
				case IDClass(cls):
					emitClassDecl(cls);
				case IDInterface(iface):
					emitInterfaceDecl(iface);
				case IDEnum(en):
					emitEnumDecl(en);
				case IDAbstract(ab):
					var isPub = (ab.capFlags & CapFlags.CAP_EXTERN) != 0 ? 1 : 0;
					var dIdx = metaDecls.length;
					metaDecls.push({
						declOrder: ab.declOrder >= 0 ? ab.declOrder : dIdx,
						declKind: BbcWriter.DK_TYPE_ALIAS,
						namePoolIdx: internPool(ab.fullName),
						capFlags: sanitizeCapFlags(ab.capFlags),
						isPub: isPub
					});
					recordSmap(BbcWriter.SMAP_DECL, dIdx, ab.span);
					addSig(BbcWriter.SIG_TYPE, ab.fullName, "abstract");
				case IDTypedef(td):
					var dIdx = metaDecls.length;
					metaDecls.push({
						declOrder: td.declOrder >= 0 ? td.declOrder : dIdx,
						declKind: BbcWriter.DK_TYPE_ALIAS,
						namePoolIdx: internPool(td.fullName),
						capFlags: 0,
						isPub: 1
					});
					recordSmap(BbcWriter.SMAP_DECL, dIdx, td.span);
					addSig(BbcWriter.SIG_TYPE, td.fullName, "typedef");
			}
			di = di + 1;
		}
	}

	function sanitizeCapFlags(raw:Int):Int {
		// BbcWriter caps exported flags at 16-bit mask covering CAP_EXTERN..CAP_ASYNC
		return raw & 0x003F;
	}

	function emitClassDecl(cls:IrClassDecl):Void {
		var dIdx = metaDecls.length;
		var dk = cls.reprRole == RRTopLevel ? BbcWriter.DK_FN : BbcWriter.DK_RECORD;
		if (cls.reprRole == RRSharedHandle) dk = BbcWriter.DK_HOST_CLASS;
		metaDecls.push({
			declOrder: cls.declOrder >= 0 ? cls.declOrder : dIdx,
			declKind: dk,
			namePoolIdx: internPool(cls.fullName),
			capFlags: sanitizeCapFlags(cls.capFlags),
			isPub: 1
		});
		recordSmap(BbcWriter.SMAP_DECL, dIdx, cls.span);
		addSig(BbcWriter.SIG_TYPE, cls.fullName, cls.reprRole == RRTopLevel ? "module" : "record");

		var prevClass = currentClass;
		currentClass = cls;
		if (cls.ctor != null) {
			var ctorField:IrField = cls.ctor;
			switch (ctorField.kind) {
				case IFKMethod(ctorFn):
					emitIrFunc(cls.fullName + ".new", ctorFn, ctorField.isPublic, null, true);
				case IFKVar(_, _):
			}
			if (emitErr != null) { currentClass = prevClass; return; }
		}
		var fi = 0;
		while (fi < cls.fields.length) {
			var f = cls.fields[fi];
			switch (f.kind) {
				case IFKVar(_, _):
					addSig(BbcWriter.SIG_FIELD, cls.fullName + "." + f.name, formatIrType(f.ty));
				case IFKMethod(fn):
					emitIrFunc(cls.fullName + "." + f.name, fn, f.isPublic, null, true);
			}
			if (emitErr != null) { currentClass = prevClass; return; }
			fi = fi + 1;
		}
		currentClass = prevClass;

		var si = 0;
		while (si < cls.statics.length) {
			var sf = cls.statics[si];
			switch (sf.kind) {
				case IFKVar(_, isConst):
					addSig(BbcWriter.SIG_FIELD, cls.fullName + "." + sf.name, isConst ? "const" : "var");
				case IFKMethod(fn):
					emitIrFunc(cls.fullName + "." + sf.name, fn, sf.isPublic);
			}
			if (emitErr != null) return;
			si = si + 1;
		}
	}

	function emitInterfaceDecl(iface:IrClassDecl):Void {
		internIfaceTypeIdx(iface.fullName);
		var dIdx = metaDecls.length;
		metaDecls.push({
			declOrder: iface.declOrder >= 0 ? iface.declOrder : dIdx,
			declKind: BbcWriter.DK_INTERFACE,
			namePoolIdx: internPool(iface.fullName),
			capFlags: sanitizeCapFlags(iface.capFlags),
			isPub: 1
		});
		recordSmap(BbcWriter.SMAP_DECL, dIdx, iface.span);
		addSig(BbcWriter.SIG_TYPE, iface.fullName, "interface");
		var fi = 0;
		while (fi < iface.fields.length) {
			var f = iface.fields[fi];
			switch (f.kind) {
				case IFKMethod(fn):
					internIfaceMethodIdx(iface.fullName, f.name);
					addSig(BbcWriter.SIG_FN, iface.fullName + "." + f.name, formatFnSig(fn));
				case IFKVar(_, _):
					addSig(BbcWriter.SIG_FIELD, iface.fullName + "." + f.name, formatIrType(f.ty));
			}
			fi = fi + 1;
		}
	}

	function emitEnumDecl(en:IrEnumDecl):Void {
		var dIdx = metaDecls.length;
		metaDecls.push({
			declOrder: en.declOrder >= 0 ? en.declOrder : dIdx,
			declKind: BbcWriter.DK_ENUM,
			namePoolIdx: internPool(en.fullName),
			capFlags: sanitizeCapFlags(en.capFlags),
			isPub: 1
		});
		recordSmap(BbcWriter.SMAP_DECL, dIdx, en.span);
		addSig(BbcWriter.SIG_TYPE, en.fullName, "enum");
		var ci = 0;
		while (ci < en.ctors.length) {
			var c = en.ctors[ci];
			addSig(BbcWriter.SIG_FIELD, en.fullName + "." + c.name, "variant:" + c.declOrder);
			ci = ci + 1;
		}
	}

	function emitIrFunc(fullName:String, fn:IrFunc, isPub:Bool, capturedVars:Null<Array<IrVar>> = null, isInstanceMethod:Bool = false):Int {
		var flowFrame:Null<IrFlowFrameDesc> = null;
		var flowSlotByVarId:Null<HashMap<Int, Int>> = null;
		var flowVarIds:Array<Int> = [];
		var flowFrameVarCount = 0;
		if (fn.flowFrame != null) {
			var ff:IrFlowFrameDesc = fn.flowFrame;
			if (ff.stateCount < 0 || ff.liveVarIdsByState.length != ff.stateCount) {
				setError("INVALID_FLOW_FRAME", "invalid FlowFrame descriptor in " + fullName, fn.span);
				return -1;
			}
			var fMap = new HashMap<Int, Int>();
			var si = 0;
			while (si < ff.liveVarIdsByState.length) {
				var liveList = ff.liveVarIdsByState[si];
				var li = 0;
				while (li < liveList.length) {
					var vid = liveList[li];
					if (vid < 0) {
						setError("INVALID_FLOW_FRAME", "negative live var id in FlowFrame for " + fullName, fn.span);
						return -1;
					}
					if (!fMap.exists(vid)) {
						flowFrameVarCount = flowFrameVarCount + 1;
						fMap.set(vid, flowFrameVarCount);
						flowVarIds.push(vid);
					}
					li = li + 1;
				}
				si = si + 1;
			}
			flowFrame = ff;
			flowSlotByVarId = fMap;
		}
		var preIdx = fnIndexByName.get(fullName);
		var fnIdx:Int;
		if (preIdx != null) {
			fnIdx = preIdx;
			sigDescs[fnSigSlotByIdx[fnIdx]] = {
				kind: BbcWriter.SIG_FN,
				nameIdx: internPool(fullName),
				detailIdx: internPool(formatFnSig(fn))
			};
		} else {
			fnIdx = fnBodies.length;
			fnBodies.push({
				fnIdx: fnIdx,
				localCount: 0,
				inoutMask: 0,
				code: Bytes.alloc(0)
			});
			addSig(BbcWriter.SIG_FN, fullName, formatFnSig(fn));
		}

		var code:BbCodeBuf = {bytes: []};
		var slotByVarId = new HashMap<Int, Int>();
		var nextSlot = 0;
		var inoutMask = 0;
		var hasExplicitThis = fn.args.length > 0 && (fn.args[0].name == "this" || fn.args[0].name == "self");
		var prevHasImplicitThis = currentFnHasImplicitThis;
		currentFnHasImplicitThis = isInstanceMethod || hasExplicitThis;
		if (isInstanceMethod && !hasExplicitThis) {
			// Reserve local slot 0 for implicit `this` receiver.
			nextSlot = 1;
		}

		if (capturedVars != null) {
			var capList:Array<IrVar> = capturedVars;
			var ci = 0;
			while (ci < capList.length) {
				var cv = capList[ci];
				var cSlot = nextSlot;
				nextSlot = nextSlot + 1;
				slotByVarId.set(cv.id, cSlot);
				ci = ci + 1;
			}
		}

		var ai = 0;
		while (ai < fn.args.length) {
			var arg = fn.args[ai];
			var slot = nextSlot;
			nextSlot = nextSlot + 1;
			slotByVarId.set(arg.id, slot);
			if (arg.isInout) {
				if (slot >= 31) {
					setError("INOUT_SLOT_OVERFLOW", "inout parameter slot exceeds 31-bit mask: " + Std.string(slot), fn.span);
					return -1;
				}
				inoutMask = inoutMask | (1 << slot);
			}
			ai = ai + 1;
		}
		var autoMaskOpt = autoInoutMaskByFnIdx.get(fnIdx);
		if (autoMaskOpt != null) {
			inoutMask = inoutMask | autoMaskOpt;
		}

		var allocSlot = function(varId:Int):Int {
			var ex = slotByVarId.get(varId);
			if (ex != null) return ex;
			var s = nextSlot;
			nextSlot = nextSlot + 1;
			slotByVarId.set(varId, s);
			return s;
		};

		var prevLoopStack = loopStack;
		var prevTryStack = tryStack;
		var prevFnDiscardSlot = currentFnDiscardSlot;
		var prevFnParamIds = currentFnParamIds;
		var prevDeferCapturedVarIds = currentDeferCapturedVarIds;
		var prevFlowFrame = currentFlowFrame;
		var prevFlowFrameSlot = currentFlowFrameSlot;
		var prevFlowStateSlot = currentFlowStateSlot;
		var prevFlowSlotByVarId = currentFlowSlotByVarId;
		var prevFlowVarIds = currentFlowVarIds;
		var prevFlowLiveVarIds = currentFlowLiveVarIds;
		var prevFlowInitVarIds = currentFlowInitVarIds;
		var prevFlowDispatchPatches = currentFlowDispatchPatches;
		var prevFlowResumeSites = currentFlowResumeSites;

		loopStack = [];
		tryStack = [];
		currentFnDiscardSlot = -1;
		currentFnParamIds = new HashMap<Int, Bool>();
		var pai = 0;
		while (pai < fn.args.length) {
			currentFnParamIds.set(fn.args[pai].id, true);
			pai = pai + 1;
		}
		currentDeferCapturedVarIds = new HashMap<Int, Bool>();
		if (fn.deferStack != null && fn.deferStack.entries != null) {
			var dei = 0;
			while (dei < fn.deferStack.entries.length) {
				var entry = fn.deferStack.entries[dei];
				if (entry.capturedVarIds != null) {
					var cvi = 0;
					while (cvi < entry.capturedVarIds.length) {
						currentDeferCapturedVarIds.set(entry.capturedVarIds[cvi], true);
						cvi = cvi + 1;
					}
				}
				dei = dei + 1;
			}
		}
		currentFlowFrame = flowFrame;
		currentFlowFrameSlot = -1;
		currentFlowStateSlot = -1;
		currentFlowSlotByVarId = flowSlotByVarId;
		currentFlowVarIds = flowVarIds;
		currentFlowLiveVarIds = new HashMap<Int, Bool>();
		currentFlowInitVarIds = new HashMap<Int, Bool>();
		currentFlowDispatchPatches = [];
		currentFlowResumeSites = [];

		if (flowFrame != null) {
			var ffFrameSlot = nextSlot;
			nextSlot = nextSlot + 1;
			var ffStateSlot = nextSlot;
			nextSlot = nextSlot + 1;
			currentFlowFrameSlot = ffFrameSlot;
			currentFlowStateSlot = ffStateSlot;

			// Slot 0 in the FlowFrame mutable array stores the active state index;
			// slots 1..flowFrameVarCount hold variables handed off across suspend sites.
			cbByte(code, BbcWriter.OP_CONST_I32);
			cbU32LE(code, 0);
			var fi = 0;
			while (fi < flowFrameVarCount) {
				cbByte(code, BbcWriter.OP_CONST_UNIT);
				fi = fi + 1;
			}
			cbByte(code, BbcWriter.OP_ARRAY_NEW);
			cbByte(code, BbcWriter.COLL_MUT_ARRAY);
			cbU32LE(code, 1 + flowFrameVarCount);
			cbByte(code, BbcWriter.OP_LOCAL_LET);
			cbU32LE(code, ffFrameSlot);
			cbByte(code, BbcWriter.OP_CONST_I32);
			cbU32LE(code, 0);
			cbByte(code, BbcWriter.OP_LOCAL_LET);
			cbU32LE(code, ffStateSlot);
		}

		var body = fn.body;
		if (body != null) {
			var bodyNN:IrExpr = body;
			lowerExpr(bodyNN, code, allocSlot, 0);
			if (!endsWithReturn(bodyNN)) {
				switch (fn.retTy) {
					case TVoid:
						cbByte(code, BbcWriter.OP_CONST_UNIT);
					case _:
				}
				emitFlowFrameCleanup(code, allocSlot);
				cbByte(code, BbcWriter.OP_RETURN_EXPR);
			}
		} else {
			cbByte(code, BbcWriter.OP_CONST_UNIT);
			emitFlowFrameCleanup(code, allocSlot);
			cbByte(code, BbcWriter.OP_RETURN_EXPR);
		}

		if (flowFrame != null && flowSlotByVarId != null && currentFlowDispatchPatches.length > 0 && emitErr == null) {
			var ffNN:IrFlowFrameDesc = flowFrame;
			var fMapNN:HashMap<Int, Int> = flowSlotByVarId;
			var dispatchPc = code.bytes.length;
			var pi = 0;
			while (pi < currentFlowDispatchPatches.length) {
				cbPatchU32LE(code, currentFlowDispatchPatches[pi], dispatchPc);
				pi = pi + 1;
			}
			var ri = 0;
			while (ri < currentFlowResumeSites.length) {
				var site = currentFlowResumeSites[ri];
				cbByte(code, BbcWriter.OP_LOCAL_GET);
				cbU32LE(code, currentFlowStateSlot);
				cbByte(code, BbcWriter.OP_CONST_I32);
				cbU32LE(code, site.stateIdx + 1);
				cbByte(code, BbcWriter.OP_BINOP);
				cbByte(code, BbcWriter.BINOP_EQ);
				var nextCheckPatch = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_BRANCH_FALSE);
				var liveIds = ffNN.liveVarIdsByState[site.stateIdx];
				var li = 0;
				while (li < liveIds.length) {
					var lid = liveIds[li];
					var arrIdx = fMapNN.get(lid);
					if (arrIdx != null) {
						cbByte(code, BbcWriter.OP_LOCAL_GET);
						cbU32LE(code, currentFlowFrameSlot);
						cbByte(code, BbcWriter.OP_CONST_I32);
						cbU32LE(code, arrIdx);
						cbByte(code, BbcWriter.OP_INDEX_GET);
						cbByte(code, BbcWriter.OP_LOCAL_SET);
						cbU32LE(code, allocSlot(lid));
						currentFlowInitVarIds.set(lid, true);
					}
					li = li + 1;
				}
				var resumeJmp = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP);
				cbPatchU32LE(code, resumeJmp, site.resumePc);
				cbPatchU32LE(code, nextCheckPatch, code.bytes.length);
				ri = ri + 1;
			}
			cbByte(code, BbcWriter.OP_CONST_UNIT);
			emitFlowFrameCleanup(code, allocSlot);
			cbByte(code, BbcWriter.OP_RETURN_EXPR);
		}

		loopStack = prevLoopStack;
		tryStack = prevTryStack;
		currentFnDiscardSlot = prevFnDiscardSlot;
		currentFnParamIds = prevFnParamIds;
		currentDeferCapturedVarIds = prevDeferCapturedVarIds;
		currentFlowFrame = prevFlowFrame;
		currentFlowFrameSlot = prevFlowFrameSlot;
		currentFlowStateSlot = prevFlowStateSlot;
		currentFlowSlotByVarId = prevFlowSlotByVarId;
		currentFlowVarIds = prevFlowVarIds;
		currentFlowLiveVarIds = prevFlowLiveVarIds;
		currentFlowInitVarIds = prevFlowInitVarIds;
		currentFlowDispatchPatches = prevFlowDispatchPatches;
		currentFlowResumeSites = prevFlowResumeSites;
		currentFnHasImplicitThis = prevHasImplicitThis;

		if (emitErr != null) return -1;

		fnBodies[fnIdx] = {
			fnIdx: fnIdx,
			localCount: nextSlot,
			inoutMask: inoutMask,
			code: cbToBytes(code)
		};
		if (isPub) {
			recordSmap(BbcWriter.SMAP_STMT, smapStmtCounter, fn.span);
			smapStmtCounter = smapStmtCounter + 1;
		}
		return fnIdx;
	}

	function allocDiscardSlot(allocSlot:Int->Int):Int {
		if (currentFnDiscardSlot < 0) {
			currentFnDiscardSlot = allocSlot(allocTempVarId());
		}
		return currentFnDiscardSlot;
	}

	function canMoveOnReturn(rv:IrVar):Bool {
		if (rv.isCaptured || rv.isInout) return false;
		if (currentFlowLiveVarIds.exists(rv.id)) return false;
		if (currentDeferCapturedVarIds.exists(rv.id)) return false;
		if (rv.useMode == UMBorrow || rv.useMode == UMMutBorrow) return false;
		if (rv.ownership != null && rv.ownership != OKOwned) return false;
		if (currentFnParamIds.exists(rv.id) && rv.ownership != OKOwned) return false;
		return true;
	}

	function emitFlowFrameCleanup(code:BbCodeBuf, allocSlot:Int->Int):Void {
		if (currentFlowFrame == null || currentFlowFrameSlot < 0) {
			return;
		}
		var retTmp = allocSlot(allocTempVarId());
		cbByte(code, BbcWriter.OP_LOCAL_LET);
		cbU32LE(code, retTmp);
		cbByte(code, BbcWriter.OP_DROP_LOCAL);
		cbU32LE(code, currentFlowFrameSlot);
		var fi = 0;
		while (fi < currentFlowVarIds.length) {
			var fvid = currentFlowVarIds[fi];
			if (currentFlowInitVarIds.exists(fvid) || currentFlowLiveVarIds.exists(fvid)) {
				cbByte(code, BbcWriter.OP_DROP_LOCAL);
				cbU32LE(code, allocSlot(fvid));
			}
			fi = fi + 1;
		}
		cbByte(code, BbcWriter.OP_MOVE_LOCAL);
		cbU32LE(code, retTmp);
	}

	function endsWithReturn(expr:IrExpr):Bool {
		return switch (expr.kind) {
			case EReturn(_): true;
			case EBlock(stmts):
				stmts.length > 0 && endsWithReturn(stmts[stmts.length - 1]);
			case EIf(_, thenB, elseB):
				if (elseB == null) {
					false;
				} else {
					var elseNN:IrExpr = elseB;
					endsWithReturn(thenB) && endsWithReturn(elseNN);
				}
			case _: false;
		};
	}

	function lowerExpr(expr:IrExpr, code:BbCodeBuf, allocSlot:Int->Int, loopDepth:Int):Void {
		if (emitErr != null) return;
		recordSmap(BbcWriter.SMAP_STMT, smapStmtCounter, expr.span);
		smapStmtCounter = smapStmtCounter + 1;
		lastExprPushedValue = true;
		switch (expr.kind) {
			case EConst(c):
				lowerConst(c, expr.floatRole, expr.ty, expr.span, code);
				lastExprPushedValue = true;
			case ELocal(v):
				var slot = allocSlot(v.id);
				cbByte(code, BbcWriter.OP_LOCAL_GET);
				cbU32LE(code, slot);
				lastExprPushedValue = true;
			case EVar(v, init):
				var slot = allocSlot(v.id);
				if (init != null) {
					var initNN:IrExpr = init;
					lowerExpr(initNN, code, allocSlot, loopDepth);
				} else {
					cbByte(code, BbcWriter.OP_CONST_UNIT);
				}
				cbByte(code, BbcWriter.OP_LOCAL_LET);
				cbU32LE(code, slot);
				if (currentFlowSlotByVarId != null && currentFlowSlotByVarId.exists(v.id)) {
					currentFlowInitVarIds.set(v.id, true);
				}
				lastExprPushedValue = false;
			case EBinOp(op, lhs, rhs):
				lowerBinOp(op, lhs, rhs, expr.span, code, allocSlot, loopDepth);
				lastExprPushedValue = switch (op) {
					case BOAssign:
						switch (lhs.kind) {
							case EField({ kind: ETypeExpr(_) }, _, _): true;
							case _: false;
						}
					case BOAssignOp(_): false;
					case _: true;
				};
			case EUnOp(op, isPostfix, operand):
				switch (op) {
					case UONeg:
						lowerExpr(operand, code, allocSlot, loopDepth);
						cbByte(code, BbcWriter.OP_UNOP);
						cbByte(code, BbcWriter.UNOP_NEG);
					case UONot:
						lowerExpr(operand, code, allocSlot, loopDepth);
						cbByte(code, BbcWriter.OP_UNOP);
						cbByte(code, BbcWriter.UNOP_NOT);
					case UONegBits:
						lowerExpr(operand, code, allocSlot, loopDepth);
						cbByte(code, BbcWriter.OP_UNOP);
						cbByte(code, BbcWriter.UNOP_BIT_NOT);
					case UOIncrement:
						lowerIncDec(true, isPostfix, operand, expr.span, code, allocSlot, loopDepth);
					case UODecrement:
						lowerIncDec(false, isPostfix, operand, expr.span, code, allocSlot, loopDepth);
					case UOSpread:
						setError("UNSUPPORTED_UNOP", "spread unary operator is not allowed in this context", expr.span);
				}
			case EField(target, fieldName, _):
				var handledUnitVariant = false;
				switch (target.kind) {
					case ETypeExpr(fullName):
						var qualName = fullName + "." + fieldName;
						if (fullName == "Option" && fieldName == "None" && !fnIndexByName.exists(qualName)) {
							cbByte(code, BbcWriter.OP_OPTION_NONE);
							cbU32LE(code, 0);
							handledUnitVariant = true;
						} else {
							var eTag = enumCtorTagByName.get(qualName);
							if (eTag != null) {
								var eTagNN:Int = eTag;
								if (eTagNN < 0 || eTagNN > 0xFFFF) {
									setError("ENUM_TAG_OVERFLOW", "enum constructor tag out of 16-bit range for " + qualName + ": " + Std.string(eTagNN), expr.span);
									return;
								}
								cbByte(code, BbcWriter.OP_ENUM_NEW);
								cbU32LE(code, eTagNN & 0xFFFF);
								handledUnitVariant = true;
							} else {
								var resolvedStatic = resolveQualifiedFn(fullName, fieldName);
								if (resolvedStatic != null) {
									var sIdx:Int = resolvedStatic.idx;
									cbByte(code, BbcWriter.OP_LAMBDA);
									cbByte(code, BbcWriter.LAMBDA_FN_REF);
									cbU32LE(code, sIdx);
									handledUnitVariant = true;
								} else {
									var staticInit = staticFieldInitByName.get(qualName);
									if (staticInit != null) {
										if (staticInitInProgress.exists(qualName)) {
											setError("CYCLIC_STATIC_INIT", "cyclic static field initialization: " + qualName, expr.span);
											return;
										}
										staticInitInProgress.set(qualName, true);
										lowerExpr(staticInit, code, allocSlot, loopDepth);
										staticInitInProgress.remove(qualName);
										handledUnitVariant = true;
									} else {
										setError("UNRESOLVED_CALLEE", "unresolved static field or variant: " + qualName, expr.span);
										return;
									}
								}
							}
						}
					case _:
				}
				if (!handledUnitVariant) {
					lowerExpr(target, code, allocSlot, loopDepth);
					var tupleIdx = parseTupleFieldIndex(target.ty, fieldName);
					if (tupleIdx >= 0) {
						cbByte(code, BbcWriter.OP_TUPLE_GET);
						cbU32LE(code, tupleIdx);
					} else {
						cbByte(code, BbcWriter.OP_FIELD_GET);
						cbU32LE(code, internPool(fieldName));
						cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, fieldName));
					}
				}
				lastExprPushedValue = true;
			case ETypeExpr(fullName):
				var resolvedTyFn = resolveTypeExprFn(fullName);
				if (resolvedTyFn != null) {
					var fnIdx:Int = resolvedTyFn;
					cbByte(code, BbcWriter.OP_LAMBDA);
					cbByte(code, BbcWriter.LAMBDA_FN_REF);
					cbU32LE(code, fnIdx);
				} else {
					setError("UNRESOLVED_CALLEE", "unresolved type expression: " + fullName, expr.span);
				}
				lastExprPushedValue = true;
			case EArray(target, index):
				lowerExpr(target, code, allocSlot, loopDepth);
				lowerExpr(index, code, allocSlot, loopDepth);
				cbByte(code, BbcWriter.OP_INDEX_GET);
				lastExprPushedValue = true;
			case EArrayDecl(elements):
				lowerArrayDecl(elements, code, allocSlot, loopDepth);
				lastExprPushedValue = true;
			case EObjectDecl(_, fields):
				var fieldNameIndices:Array<Int> = [];
				var isTuple = fields.length > 0;
				var fi = 0;
				while (fi < fields.length) {
					if (fields[fi].name != "_" + fi) {
						isTuple = false;
					}
					lowerExpr(fields[fi].expr, code, allocSlot, loopDepth);
					fieldNameIndices.push(internPool(fields[fi].name));
					fi = fi + 1;
				}
				cbByte(code, isTuple ? BbcWriter.OP_TUPLE_NEW : BbcWriter.OP_RECORD_NEW);
				cbU32LE(code, fieldNameIndices.length);
				fi = 0;
				while (fi < fieldNameIndices.length) {
					cbU32LE(code, fieldNameIndices[fi]);
					fi = fi + 1;
				}
				lastExprPushedValue = true;
			case ECall(callee, args):
				lowerCall(callee, args, expr.span, code, allocSlot, loopDepth);
				lastExprPushedValue = true;
			case ENew(className, _, args):
				var cls = classByName.get(className);
				if (cls == null) {
					if ((className == "haxe.io.BytesBuffer" || className == "BytesBuffer") && args.length == 0) {
						cbByte(code, BbcWriter.OP_ARRAY_NEW);
						cbByte(code, BbcWriter.COLL_MUT_ARRAY);
						cbU32LE(code, 0);
						return;
					}
					setError("UNRESOLVED_CONSTRUCTOR", "cannot resolve class layout for ENew: " + className, expr.span);
					return;
				}
				var clsNN:IrClassDecl = cls;
				var resolvedCtor = resolveCtorInChain(clsNN);
				if (resolvedCtor == null) {
					if ((className == "haxe.io.BytesBuffer" || className == "BytesBuffer") && args.length == 0) {
						cbByte(code, BbcWriter.OP_ARRAY_NEW);
						cbByte(code, BbcWriter.COLL_MUT_ARRAY);
						cbU32LE(code, 0);
						return;
					}
					if ((className == "Map" || className == "std.Map" || className == "haxe.ds.Map" || className == "haxe.ds.StringMap" || className == "haxe.ds.IntMap" || className == "haxe.ds.ObjectMap" || className == "HashMap" || className == "std.HashMap" || className == "MutMap" || className == "std.MutMap") && args.length == 0) {
						cbByte(code, BbcWriter.OP_MAP_NEW);
						cbU32LE(code, 0);
						return;
					}
					setError("UNRESOLVED_CONSTRUCTOR", "no constructor found for class " + className, expr.span);
					return;
				}
				var rc = resolvedCtor;
				if (rc.cls.ctor == null && clsNN.reprRole != RRTopLevel) {
					var instFieldsDirect = collectClassFieldsInChain(clsNN);
					if (args.length == instFieldsDirect.length) {
						var dai = 0;
						while (dai < args.length) {
							lowerExpr(args[dai], code, allocSlot, loopDepth);
							dai = dai + 1;
						}
						cbByte(code, BbcWriter.OP_RECORD_NEW);
						cbU32LE(code, instFieldsDirect.length);
						var dfi = 0;
						while (dfi < instFieldsDirect.length) {
							cbU32LE(code, internPool(instFieldsDirect[dfi].name));
							dfi = dfi + 1;
						}
						return;
					}
				}
				var hasImplicitThis = instanceFnSet.exists(rc.key);
				if (hasImplicitThis) {
					var instFields = collectClassFieldsInChain(clsNN);
					var useMutableClass = isExtraHostFn("__beep_class_new", "__beep_class_new");
					if (useMutableClass) {
						var classNewHostId = internPool("__beep_class_new");
						var fi = 0;
						while (fi < instFields.length) {
							var f = instFields[fi];
							cbByte(code, BbcWriter.OP_CONST_I32);
							cbU32LE(code, internPool(f.name));
							if (f.init != null) {
								var initNN:IrExpr = f.init;
								lowerExpr(initNN, code, allocSlot, loopDepth);
							} else {
								cbByte(code, BbcWriter.OP_CONST_UNIT);
							}
							fi = fi + 1;
						}
						cbByte(code, BbcWriter.OP_CONST_I32);
						cbU32LE(code, classNewHostId);
						cbByte(code, BbcWriter.OP_CALL);
						cbByte(code, BbcWriter.CALL_HOST);
						cbU32LE(code, instFields.length * 2);
						cbU32LE(code, classNewHostId);
					} else {
						var pureFieldArgs = extractPureFieldInitOrder(rc.cls.ctor, instFields, args.length);
						if (pureFieldArgs != null) {
							var pfa:Array<Int> = pureFieldArgs;
							var argTemps:Array<Int> = [];
							var ai = 0;
							while (ai < args.length) {
								var tmpArg = allocSlot(allocTempVarId());
								lowerExpr(args[ai], code, allocSlot, loopDepth);
								cbByte(code, BbcWriter.OP_LOCAL_LET);
								cbU32LE(code, tmpArg);
								argTemps.push(tmpArg);
								ai = ai + 1;
							}
							var fi = 0;
							while (fi < instFields.length) {
								var argIdx = pfa[fi];
								if (argIdx >= 0) {
									cbByte(code, BbcWriter.OP_LOCAL_GET);
									cbU32LE(code, argTemps[argIdx]);
								} else if (instFields[fi].init != null) {
									var initNN:IrExpr = instFields[fi].init;
									lowerExpr(initNN, code, allocSlot, loopDepth);
								} else {
									cbByte(code, BbcWriter.OP_CONST_UNIT);
								}
								fi = fi + 1;
							}
							cbByte(code, BbcWriter.OP_RECORD_NEW);
							cbU32LE(code, instFields.length);
							fi = 0;
							while (fi < instFields.length) {
								cbU32LE(code, internPool(instFields[fi].name));
								fi = fi + 1;
							}
							return;
						}
						var fi = 0;
						while (fi < instFields.length) {
							var f = instFields[fi];
							if (f.init != null) {
								var initNN:IrExpr = f.init;
								lowerExpr(initNN, code, allocSlot, loopDepth);
							} else {
								cbByte(code, BbcWriter.OP_CONST_UNIT);
							}
							fi = fi + 1;
						}
						cbByte(code, BbcWriter.OP_RECORD_NEW);
						cbU32LE(code, instFields.length);
						fi = 0;
						while (fi < instFields.length) {
							cbU32LE(code, internPool(instFields[fi].name));
							fi = fi + 1;
						}
					}
					var tmpObj = allocSlot(allocTempVarId());
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, tmpObj);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpObj);
					var ai = 0;
					while (ai < args.length) {
						lowerExpr(args[ai], code, allocSlot, loopDepth);
						ai = ai + 1;
					}
					cbByte(code, BbcWriter.OP_LAMBDA);
					cbByte(code, BbcWriter.LAMBDA_FN_REF);
					cbU32LE(code, rc.fnIdx);
					cbByte(code, BbcWriter.OP_CALL);
					cbByte(code, BbcWriter.CALL_DIRECT);
					cbU32LE(code, args.length + 1);
					cbU32LE(code, 0);
					var tmpIgnored = allocSlot(allocTempVarId());
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, tmpIgnored);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpObj);
				} else {
					var ai = 0;
					while (ai < args.length) {
						lowerExpr(args[ai], code, allocSlot, loopDepth);
						ai = ai + 1;
					}
					cbByte(code, BbcWriter.OP_LAMBDA);
					cbByte(code, BbcWriter.LAMBDA_FN_REF);
					cbU32LE(code, rc.fnIdx);
					cbByte(code, BbcWriter.OP_CALL);
					cbByte(code, BbcWriter.CALL_DIRECT);
					cbU32LE(code, args.length);
					cbU32LE(code, 0);
				}
				lastExprPushedValue = true;
			case EFunction(fn):
				var captures = collectClosureCaptures(fn);
				var ci = 0;
				while (ci < captures.length) {
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, allocSlot(captures[ci].id));
					ci = ci + 1;
				}
				var nestedIdx = emitIrFunc("<lambda_" + fnBodies.length + ">", fn, false, captures);
				if (nestedIdx < 0 || emitErr != null) return;
				cbByte(code, BbcWriter.OP_CONST_I32);
				cbU32LE(code, nestedIdx);
				cbByte(code, BbcWriter.OP_LAMBDA);
				cbByte(code, BbcWriter.LAMBDA_CLOSURE);
				cbU32LE(code, captures.length);
				lastExprPushedValue = true;
			case EBlock(stmts):
				if (stmts.length == 0) {
					cbByte(code, BbcWriter.OP_CONST_UNIT);
					lastExprPushedValue = true;
				} else {
					cbByte(code, BbcWriter.OP_BLOCK);
					cbU32LE(code, stmts.length);
					var si = 0;
					while (si < stmts.length) {
						lowerExpr(stmts[si], code, allocSlot, loopDepth);
						if (si < stmts.length - 1 && lastExprPushedValue) {
							var dropSlot = allocDiscardSlot(allocSlot);
							cbByte(code, BbcWriter.OP_LOCAL_LET);
							cbU32LE(code, dropSlot);
						}
						si = si + 1;
					}
				}
			case EIf(cond, thenBranch, elseBranch):
				lowerIf(cond, thenBranch, elseBranch, code, allocSlot, loopDepth);
			case EWhile(cond, body, isDoWhile):
				lowerWhile(cond, body, isDoWhile, code, allocSlot, loopDepth + 1);
				lastExprPushedValue = false;
			case ERangeFor(iterVar, startExpr, endExpr, body):
				lowerRangeFor(iterVar, startExpr, endExpr, body, code, allocSlot, loopDepth + 1);
				lastExprPushedValue = false;
			case ESwitch(subject, cases, defaultBody, _):
				lowerSwitch(subject, cases, defaultBody, code, allocSlot, loopDepth);
			case EReturn(value):
				if (value != null) {
					var valNN:IrExpr = value;
					switch (valNN.kind) {
						case ELocal(rv):
							if (canMoveOnReturn(rv)) {
								cbByte(code, BbcWriter.OP_MOVE_LOCAL);
								cbU32LE(code, allocSlot(rv.id));
							} else {
								lowerExpr(valNN, code, allocSlot, loopDepth);
							}
						case _:
							lowerExpr(valNN, code, allocSlot, loopDepth);
					}
				} else {
					cbByte(code, BbcWriter.OP_CONST_UNIT);
				}
				if (tryStack.length > 0) {
					var retTry = tryStack[tryStack.length - 1];
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, retTry.retValSlot);
					cbByte(code, BbcWriter.OP_CONST_I32);
					cbU32LE(code, 1);
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, retTry.exitKindSlot);
					retTry.hasReturnExit = true;
					var rExitPos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP);
					retTry.exitPatchOffsets.push(rExitPos);
					tryStack[tryStack.length - 1] = retTry;
				} else {
					emitFlowFrameCleanup(code, allocSlot);
					cbByte(code, BbcWriter.OP_RETURN_EXPR);
				}
				lastExprPushedValue = false;
			case EBreak:
				if (loopStack.length == 0) {
					setError("BREAK_OUTSIDE_LOOP", "break statement outside of loop", expr.span);
					return;
				}
				if (tryStack.length > 0 && tryStack[tryStack.length - 1].loopDepth >= loopStack.length) {
					var brkTry = tryStack[tryStack.length - 1];
					cbByte(code, BbcWriter.OP_CONST_I32);
					cbU32LE(code, 2);
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, brkTry.exitKindSlot);
					brkTry.hasBreakExit = true;
					var brkExitPos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP);
					brkTry.exitPatchOffsets.push(brkExitPos);
					tryStack[tryStack.length - 1] = brkTry;
				} else {
					var bCtx = loopStack[loopStack.length - 1];
					if (bCtx.useStructuredLoop) {
						cbByte(code, BbcWriter.OP_BREAK);
						cbU32LE(code, 0);
					} else {
						var bPos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP);
						bCtx.breakPatchOffsets.push(bPos);
					}
				}
				lastExprPushedValue = false;
			case EContinue:
				if (loopStack.length == 0) {
					setError("CONTINUE_OUTSIDE_LOOP", "continue statement outside of loop", expr.span);
					return;
				}
				if (tryStack.length > 0 && tryStack[tryStack.length - 1].loopDepth >= loopStack.length) {
					var cntTry = tryStack[tryStack.length - 1];
					cbByte(code, BbcWriter.OP_CONST_I32);
					cbU32LE(code, 3);
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, cntTry.exitKindSlot);
					cntTry.hasContinueExit = true;
					var cntExitPos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP);
					cntTry.exitPatchOffsets.push(cntExitPos);
					tryStack[tryStack.length - 1] = cntTry;
				} else {
					var cCtx = loopStack[loopStack.length - 1];
					if (cCtx.useStructuredLoop) {
						cbByte(code, BbcWriter.OP_CONTINUE);
						cbU32LE(code, 0);
					} else {
						var cPos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP);
						cCtx.continuePatchOffsets.push(cPos);
					}
				}
				lastExprPushedValue = false;
			case ECast(inner, targetTy, castKind):
				lowerExpr(inner, code, allocSlot, loopDepth);
				var targetIfaceName:Null<String> = switch (targetTy) {
					case TInterface(n, _): n;
					case _: null;
				};
				var innerIfaceName:Null<String> = switch (inner.ty) {
					case TInterface(n, _): n;
					case _: null;
				};
				if (targetIfaceName != null && innerIfaceName != targetIfaceName) {
					var tiName:String = targetIfaceName;
					var ifaceIdx = internIfaceTypeIdx(tiName);
					var cName = formatIrType(inner.ty);
					var concreteIdx = internConcreteTypeIdx(cName);
					cbByte(code, BbcWriter.OP_CONST_I32);
					cbU32LE(code, concreteIdx);
					cbByte(code, BbcWriter.OP_DYN_BOX);
					cbU32LE(code, ifaceIdx);
					return;
				}
				var cTag = resolveCastKindTag(castKind, targetTy, expr.span);
				if (cTag < 0 || emitErr != null) return;
				cbByte(code, BbcWriter.OP_CAST_NUMERIC);
				cbByte(code, cTag);
				lastExprPushedValue = true;
			case EMeta(meta, inner):
				lowerMetaExpr(meta.name, meta.params, inner, code, allocSlot, loopDepth);
			case EEnumIndex(inner):
				lowerExpr(inner, code, allocSlot, loopDepth);
				cbByte(code, BbcWriter.OP_MATCH_VARIANT);
				cbU32LE(code, 0);
				lastExprPushedValue = true;
			case EEnumParameter(inner, _, _, paramIdx):
				lowerExpr(inner, code, allocSlot, loopDepth);
				cbByte(code, BbcWriter.OP_TUPLE_GET);
				cbU32LE(code, paramIdx);
				lastExprPushedValue = true;
			case ETry(body, catches):
				lowerTry(body, catches, code, allocSlot, loopDepth);
			case EThrow(value):
				lowerExpr(value, code, allocSlot, loopDepth);
				cbByte(code, BbcWriter.OP_FAULT_BOUNDARY);
				cbByte(code, BbcWriter.FAULT_THROW);
				lastExprPushedValue = false;
		}
	}

	static function parseTupleFieldIndex(ty:IrType, fieldName:String):Int {
		if (fieldName.length < 2 || fieldName.charAt(0) != "_") {
			return -1;
		}
		var idx = 0;
		var i = 1;
		while (i < fieldName.length) {
			var c = fieldName.charCodeAt(i);
			if (c < 48 || c > 57) {
				return -1;
			}
			idx = idx * 10 + (c - 48);
			i = i + 1;
		}
		if (fieldName != "_" + idx) {
			return -1;
		}
		return switch (ty) {
			case TAnon(_, fields):
				if (fields.length == 0) {
					idx;
				} else {
					var allPos = true;
					var fi = 0;
					while (fi < fields.length) {
						if (fields[fi].name != "_" + fi) {
							allPos = false;
							break;
						}
						fi = fi + 1;
					}
					allPos && idx < fields.length ? idx : -1;
				}
			case _: -1;
		};
	}

	static function cloneBound(src:HashMap<Int, Bool>, keys:Array<Int>):{map:HashMap<Int, Bool>, keys:Array<Int>} {
		var dst = new HashMap<Int, Bool>();
		var dstKeys:Array<Int> = [];
		var i = 0;
		while (i < keys.length) {
			var k = keys[i];
			if (src.exists(k)) {
				dst.set(k, true);
				dstKeys.push(k);
			}
			i = i + 1;
		}
		return {map: dst, keys: dstKeys};
	}

	function collectClosureCaptures(fn:IrFunc):Array<IrVar> {
		var bound = new HashMap<Int, Bool>();
		var boundKeys:Array<Int> = [];
		var seen = new HashMap<Int, Bool>();
		var captures:Array<IrVar> = [];
		var ai = 0;
		while (ai < fn.args.length) {
			var id = fn.args[ai].id;
			if (!bound.exists(id)) {
				bound.set(id, true);
				boundKeys.push(id);
			}
			ai = ai + 1;
		}
		var body = fn.body;
		if (body != null) {
			var bodyNN:IrExpr = body;
			scanExprForCaptures(bodyNN, bound, boundKeys, seen, captures);
		}
		return captures;
	}

	function scanExprForCaptures(
		expr:IrExpr,
		bound:HashMap<Int, Bool>,
		boundKeys:Array<Int>,
		seen:HashMap<Int, Bool>,
		captures:Array<IrVar>
	):Void {
		switch (expr.kind) {
			case EConst(_):
			case ETypeExpr(_):
			case EBreak:
			case EContinue:
			case ELocal(v):
				if (!bound.exists(v.id) && !seen.exists(v.id)) {
					seen.set(v.id, true);
					captures.push(v);
				}
			case EVar(v, init):
				if (init != null) {
					var initNN:IrExpr = init;
					scanExprForCaptures(initNN, bound, boundKeys, seen, captures);
				}
				if (!bound.exists(v.id)) {
					bound.set(v.id, true);
					boundKeys.push(v.id);
				}
			case EArray(target, index):
				scanExprForCaptures(target, bound, boundKeys, seen, captures);
				scanExprForCaptures(index, bound, boundKeys, seen, captures);
			case EBinOp(_, lhs, rhs):
				scanExprForCaptures(lhs, bound, boundKeys, seen, captures);
				scanExprForCaptures(rhs, bound, boundKeys, seen, captures);
			case EUnOp(_, _, operand):
				scanExprForCaptures(operand, bound, boundKeys, seen, captures);
			case EField(target, _, _):
				scanExprForCaptures(target, bound, boundKeys, seen, captures);
			case ECall(callee, args):
				scanExprForCaptures(callee, bound, boundKeys, seen, captures);
				var ai = 0;
				while (ai < args.length) {
					scanExprForCaptures(args[ai], bound, boundKeys, seen, captures);
					ai = ai + 1;
				}
			case ENew(_, _, args):
				var ai = 0;
				while (ai < args.length) {
					scanExprForCaptures(args[ai], bound, boundKeys, seen, captures);
					ai = ai + 1;
				}
			case EFunction(innerFn):
				var innerScope = cloneBound(bound, boundKeys);
				var ai = 0;
				while (ai < innerFn.args.length) {
					var aid = innerFn.args[ai].id;
					if (!innerScope.map.exists(aid)) {
						innerScope.map.set(aid, true);
						innerScope.keys.push(aid);
					}
					ai = ai + 1;
				}
				var innerBody = innerFn.body;
				if (innerBody != null) {
					var innerNN:IrExpr = innerBody;
					scanExprForCaptures(innerNN, innerScope.map, innerScope.keys, seen, captures);
				}
			case EBlock(stmts):
				var blockScope = cloneBound(bound, boundKeys);
				var si = 0;
				while (si < stmts.length) {
					scanExprForCaptures(stmts[si], blockScope.map, blockScope.keys, seen, captures);
					si = si + 1;
				}
			case EIf(cond, thenBranch, elseBranch):
				scanExprForCaptures(cond, bound, boundKeys, seen, captures);
				var thenScope = cloneBound(bound, boundKeys);
				scanExprForCaptures(thenBranch, thenScope.map, thenScope.keys, seen, captures);
				if (elseBranch != null) {
					var elseNN:IrExpr = elseBranch;
					var elseScope = cloneBound(bound, boundKeys);
					scanExprForCaptures(elseNN, elseScope.map, elseScope.keys, seen, captures);
				}
			case ERangeFor(iterVar, startExpr, endExpr, body):
				scanExprForCaptures(startExpr, bound, boundKeys, seen, captures);
				scanExprForCaptures(endExpr, bound, boundKeys, seen, captures);
				var forScope = cloneBound(bound, boundKeys);
				if (!forScope.map.exists(iterVar.id)) {
					forScope.map.set(iterVar.id, true);
					forScope.keys.push(iterVar.id);
				}
				scanExprForCaptures(body, forScope.map, forScope.keys, seen, captures);
			case EWhile(cond, body, _):
				scanExprForCaptures(cond, bound, boundKeys, seen, captures);
				var whileScope = cloneBound(bound, boundKeys);
				scanExprForCaptures(body, whileScope.map, whileScope.keys, seen, captures);
			case ESwitch(subject, cases, defaultBody, _):
				scanExprForCaptures(subject, bound, boundKeys, seen, captures);
				var ci = 0;
				while (ci < cases.length) {
					var c = cases[ci];
					var vi = 0;
					while (vi < c.values.length) {
						scanExprForCaptures(c.values[vi], bound, boundKeys, seen, captures);
						vi = vi + 1;
					}
					var caseScope = cloneBound(bound, boundKeys);
					scanExprForCaptures(c.body, caseScope.map, caseScope.keys, seen, captures);
					ci = ci + 1;
				}
				if (defaultBody != null) {
					var defNN:IrExpr = defaultBody;
					var defScope = cloneBound(bound, boundKeys);
					scanExprForCaptures(defNN, defScope.map, defScope.keys, seen, captures);
				}
			case ETry(body, catches):
				var tryScope = cloneBound(bound, boundKeys);
				scanExprForCaptures(body, tryScope.map, tryScope.keys, seen, captures);
				var ci = 0;
				while (ci < catches.length) {
					var catchScope = cloneBound(bound, boundKeys);
					var cid = catches[ci].local.id;
					if (!catchScope.map.exists(cid)) {
						catchScope.map.set(cid, true);
						catchScope.keys.push(cid);
					}
					scanExprForCaptures(catches[ci].body, catchScope.map, catchScope.keys, seen, captures);
					ci = ci + 1;
				}
			case EReturn(value):
				if (value != null) {
					var valNN:IrExpr = value;
					scanExprForCaptures(valNN, bound, boundKeys, seen, captures);
				}
			case EThrow(value):
				scanExprForCaptures(value, bound, boundKeys, seen, captures);
			case ECast(inner, _, _):
				scanExprForCaptures(inner, bound, boundKeys, seen, captures);
			case EArrayDecl(elements):
				var ei = 0;
				while (ei < elements.length) {
					scanExprForCaptures(elements[ei], bound, boundKeys, seen, captures);
					ei = ei + 1;
				}
			case EObjectDecl(_, fields):
				var fi = 0;
				while (fi < fields.length) {
					scanExprForCaptures(fields[fi].expr, bound, boundKeys, seen, captures);
					fi = fi + 1;
				}
			case EMeta(_, inner):
				scanExprForCaptures(inner, bound, boundKeys, seen, captures);
			case EEnumIndex(inner):
				scanExprForCaptures(inner, bound, boundKeys, seen, captures);
			case EEnumParameter(inner, _, _, _):
				scanExprForCaptures(inner, bound, boundKeys, seen, captures);
		}
	}

	static function isDecimal128Type(ty:IrType):Bool {
		return switch (ty) {
			case TClass(n, _):
				n == "std.Decimal128" || n == "Decimal128" || n == "Decimal";
			case TTypeRef(inner):
				isDecimal128Type(inner);
			case _:
				false;
		};
	}

	function emitDecimal128(raw:String, code:BbCodeBuf):Void {
		switch (BbcWriter.encodeBid128(raw)) {
			case Ok(bid16):
				cbByte(code, BbcWriter.OP_CONST_DECIMAL128);
				cbByte(code, BbcWriter.DEC128_TAG_BID128);
				var bi = 0;
				while (bi < 16) {
					cbByte(code, bid16.get(bi));
					bi = bi + 1;
				}
			case Err(_):
				cbByte(code, BbcWriter.OP_CONST_DECIMAL128);
				cbByte(code, BbcWriter.DEC128_TAG_POOL_STR);
				cbU32LE(code, internBodyString(BbcWriter.CONST_DECIMAL128, raw));
		}
	}

	function emitNumericOne(ty:IrType, floatRole:FloatRole, span:IrSpan, code:BbCodeBuf):Void {
		var resolvedTy:IrType = switch (ty) {
			case TTypeRef(inner): inner;
			case _: ty;
		};
		switch (resolvedTy) {
			case TInt(width):
				if (width == 64) {
					cbByte(code, BbcWriter.OP_CONST_I64);
					cbU32LE(code, 1);
					cbU32LE(code, 0);
				} else {
					cbByte(code, BbcWriter.OP_CONST_I32);
					cbU32LE(code, 1);
				}
			case TFloat(r):
				if (r == FRValue || floatRole == FRValue) {
					cbByte(code, BbcWriter.OP_CONST_F32);
					cbF32LE(code, 1.0);
				} else {
					cbByte(code, BbcWriter.OP_CONST_F64);
					cbF64LE(code, 1.0);
				}
			case TClass(n, _) if (n == "std.Decimal128" || n == "Decimal128" || n == "Decimal"):
				emitDecimal128("1", code);
			case _:
				cbByte(code, BbcWriter.OP_CONST_I32);
				cbU32LE(code, 1);
		}
	}

	function lowerIncDec(
		isInc:Bool,
		isPostfix:Bool,
		operand:IrExpr,
		span:IrSpan,
		code:BbCodeBuf,
		allocSlot:Int->Int,
		loopDepth:Int
	):Void {
		var opTag = isInc ? BbcWriter.BINOP_ADD : BbcWriter.BINOP_SUB;
		switch (operand.kind) {
			case ELocal(v):
				var slot = allocSlot(v.id);
				if (isPostfix) {
					var tmpOld = allocSlot(allocTempVarId());
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, slot);
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, tmpOld);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpOld);
					emitNumericOne(operand.ty, operand.floatRole, span, code);
					cbByte(code, BbcWriter.OP_BINOP);
					cbByte(code, opTag);
					cbByte(code, BbcWriter.OP_LOCAL_SET);
					cbU32LE(code, slot);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpOld);
				} else {
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, slot);
					emitNumericOne(operand.ty, operand.floatRole, span, code);
					cbByte(code, BbcWriter.OP_BINOP);
					cbByte(code, opTag);
					cbByte(code, BbcWriter.OP_LOCAL_SET);
					cbU32LE(code, slot);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, slot);
				}
			case EField(target, fieldName, _):
				switch (target.kind) {
					case ETypeExpr(fullName):
						var qualName = fullName + "." + fieldName;
						var getHostId = internPool("__beep_static_get");
						var setHostId = internPool("__beep_static_set");
						var keyPoolId = internPool(qualName);
						var tmpOld = allocSlot(allocTempVarId());
						var tmpNew = allocSlot(allocTempVarId());
						cbByte(code, BbcWriter.OP_CONST_I32);
						cbU32LE(code, keyPoolId);
						cbByte(code, BbcWriter.OP_CONST_I32);
						cbU32LE(code, getHostId);
						cbByte(code, BbcWriter.OP_CALL);
						cbByte(code, BbcWriter.CALL_HOST);
						cbU32LE(code, 1);
						cbU32LE(code, getHostId);
						cbByte(code, BbcWriter.OP_LOCAL_LET);
						cbU32LE(code, tmpOld);
						cbByte(code, BbcWriter.OP_LOCAL_GET);
						cbU32LE(code, tmpOld);
						emitNumericOne(operand.ty, operand.floatRole, span, code);
						cbByte(code, BbcWriter.OP_BINOP);
						cbByte(code, opTag);
						cbByte(code, BbcWriter.OP_LOCAL_LET);
						cbU32LE(code, tmpNew);
						cbByte(code, BbcWriter.OP_CONST_I32);
						cbU32LE(code, keyPoolId);
						cbByte(code, BbcWriter.OP_LOCAL_GET);
						cbU32LE(code, tmpNew);
						cbByte(code, BbcWriter.OP_CONST_I32);
						cbU32LE(code, setHostId);
						cbByte(code, BbcWriter.OP_CALL);
						cbByte(code, BbcWriter.CALL_HOST);
						cbU32LE(code, 2);
						cbU32LE(code, setHostId);
						cbByte(code, BbcWriter.OP_LOCAL_GET);
						cbU32LE(code, isPostfix ? tmpOld : tmpNew);
					case _:
						var tmpTarget = allocSlot(allocTempVarId());
						var tmpOld = allocSlot(allocTempVarId());
						var tmpNew = allocSlot(allocTempVarId());
						lowerExpr(target, code, allocSlot, loopDepth);
						cbByte(code, BbcWriter.OP_LOCAL_LET);
						cbU32LE(code, tmpTarget);
						cbByte(code, BbcWriter.OP_LOCAL_GET);
						cbU32LE(code, tmpTarget);
						cbByte(code, BbcWriter.OP_FIELD_GET);
						cbU32LE(code, internPool(fieldName));
						cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, fieldName));
						cbByte(code, BbcWriter.OP_LOCAL_LET);
						cbU32LE(code, tmpOld);
						cbByte(code, BbcWriter.OP_LOCAL_GET);
						cbU32LE(code, tmpOld);
						emitNumericOne(operand.ty, operand.floatRole, span, code);
						cbByte(code, BbcWriter.OP_BINOP);
						cbByte(code, opTag);
						cbByte(code, BbcWriter.OP_LOCAL_LET);
						cbU32LE(code, tmpNew);
						cbByte(code, BbcWriter.OP_LOCAL_GET);
						cbU32LE(code, tmpTarget);
						cbByte(code, BbcWriter.OP_LOCAL_GET);
						cbU32LE(code, tmpNew);
						cbByte(code, BbcWriter.OP_FIELD_SET);
						cbU32LE(code, internPool(fieldName));
						cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, fieldName));
						cbByte(code, BbcWriter.OP_LOCAL_GET);
						cbU32LE(code, isPostfix ? tmpOld : tmpNew);
				}
			case EArray(target, index):
				var tmpObj = -1;
				var arrFieldName:Null<String> = null;
				var arrLocalSlot = -1;
				switch (target.kind) {
					case ELocal(tv):
						arrLocalSlot = allocSlot(tv.id);
					case EField(obj, fName, _):
						tmpObj = allocSlot(allocTempVarId());
						arrFieldName = fName;
						lowerExpr(obj, code, allocSlot, loopDepth);
						cbByte(code, BbcWriter.OP_LOCAL_LET);
						cbU32LE(code, tmpObj);
					case _:
						setError("UNSUPPORTED_UNOP", "increment/decrement array target must be a local or field", span);
						return;
				}
				var tmpArr = allocSlot(allocTempVarId());
				var tmpIdx = allocSlot(allocTempVarId());
				var tmpOld = allocSlot(allocTempVarId());
				var tmpNew = allocSlot(allocTempVarId());
				if (arrLocalSlot >= 0) {
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, arrLocalSlot);
				} else {
					var fNameNN:String = arrFieldName;
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpObj);
					cbByte(code, BbcWriter.OP_FIELD_GET);
					cbU32LE(code, internPool(fNameNN));
					cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, fNameNN));
				}
				cbByte(code, BbcWriter.OP_LOCAL_LET);
				cbU32LE(code, tmpArr);
				lowerExpr(index, code, allocSlot, loopDepth);
				cbByte(code, BbcWriter.OP_LOCAL_LET);
				cbU32LE(code, tmpIdx);
				cbByte(code, BbcWriter.OP_LOCAL_GET);
				cbU32LE(code, tmpArr);
				cbByte(code, BbcWriter.OP_LOCAL_GET);
				cbU32LE(code, tmpIdx);
				cbByte(code, BbcWriter.OP_INDEX_GET);
				cbByte(code, BbcWriter.OP_LOCAL_LET);
				cbU32LE(code, tmpOld);
				cbByte(code, BbcWriter.OP_LOCAL_GET);
				cbU32LE(code, tmpOld);
				emitNumericOne(operand.ty, operand.floatRole, span, code);
				cbByte(code, BbcWriter.OP_BINOP);
				cbByte(code, opTag);
				cbByte(code, BbcWriter.OP_LOCAL_LET);
				cbU32LE(code, tmpNew);
				cbByte(code, BbcWriter.OP_LOCAL_GET);
				cbU32LE(code, tmpArr);
				cbByte(code, BbcWriter.OP_LOCAL_GET);
				cbU32LE(code, tmpIdx);
				cbByte(code, BbcWriter.OP_LOCAL_GET);
				cbU32LE(code, tmpNew);
				cbByte(code, BbcWriter.OP_INDEX_SET);
				if (arrLocalSlot >= 0) {
					cbByte(code, BbcWriter.OP_LOCAL_SET);
					cbU32LE(code, arrLocalSlot);
				} else {
					var fNameNN:String = arrFieldName;
					var tmpNewArr = allocSlot(allocTempVarId());
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, tmpNewArr);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpObj);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpNewArr);
					cbByte(code, BbcWriter.OP_FIELD_SET);
					cbU32LE(code, internPool(fNameNN));
					cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, fNameNN));
				}
				cbByte(code, BbcWriter.OP_LOCAL_GET);
				cbU32LE(code, isPostfix ? tmpOld : tmpNew);
			case _:
				setError("UNSUPPORTED_UNOP", "increment/decrement only supported on locals, fields, and array elements", span);
		}
	}

	function lowerArrayDecl(elements:Array<IrExpr>, code:BbCodeBuf, allocSlot:Int->Int, loopDepth:Int):Void {
		var hasSpread = false;
		var allSpreadStatic = true;
		var ei = 0;
		while (ei < elements.length) {
			switch (elements[ei].kind) {
				case EUnOp(UOSpread, _, inner):
					hasSpread = true;
					switch (inner.kind) {
						case EArrayDecl(_):
						case _:
							allSpreadStatic = false;
					}
				case _:
			}
			ei = ei + 1;
		}
		if (!hasSpread) {
			ei = 0;
			while (ei < elements.length) {
				lowerExpr(elements[ei], code, allocSlot, loopDepth);
				ei = ei + 1;
			}
			cbByte(code, BbcWriter.OP_ARRAY_NEW);
			cbByte(code, BbcWriter.COLL_ARRAY);
			cbU32LE(code, elements.length);
			return;
		}
		if (allSpreadStatic) {
			var flatCount = 0;
			ei = 0;
			while (ei < elements.length) {
				switch (elements[ei].kind) {
					case EUnOp(UOSpread, _, inner):
						switch (inner.kind) {
							case EArrayDecl(subElems):
								var si = 0;
								while (si < subElems.length) {
									lowerExpr(subElems[si], code, allocSlot, loopDepth);
									flatCount = flatCount + 1;
									si = si + 1;
								}
							case _:
						}
					case _:
						lowerExpr(elements[ei], code, allocSlot, loopDepth);
						flatCount = flatCount + 1;
				}
				ei = ei + 1;
			}
			cbByte(code, BbcWriter.OP_ARRAY_NEW);
			cbByte(code, BbcWriter.COLL_ARRAY);
			cbU32LE(code, flatCount);
			return;
		}
		// Dynamic spread: allocate MutArray, push literal elements and copy each spread source element-by-element.
		var tmpOut = allocSlot(allocTempVarId());
		var pushHostId = internPool("MutArray.push");
		cbByte(code, BbcWriter.OP_ARRAY_NEW);
		cbByte(code, BbcWriter.COLL_MUT_ARRAY);
		cbU32LE(code, 0);
		cbByte(code, BbcWriter.OP_LOCAL_LET);
		cbU32LE(code, tmpOut);
		ei = 0;
		while (ei < elements.length) {
			switch (elements[ei].kind) {
				case EUnOp(UOSpread, _, inner):
					var tmpSrc = allocSlot(allocTempVarId());
					var tmpLen = allocSlot(allocTempVarId());
					var tmpIdx = allocSlot(allocTempVarId());
					lowerExpr(inner, code, allocSlot, loopDepth);
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, tmpSrc);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpSrc);
					cbByte(code, BbcWriter.OP_FIELD_GET);
					cbU32LE(code, internPool("length"));
					cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, "length"));
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, tmpLen);
					cbByte(code, BbcWriter.OP_CONST_I32);
					cbU32LE(code, 0);
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, tmpIdx);
					var loopStart = code.bytes.length;
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpIdx);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpLen);
					cbByte(code, BbcWriter.OP_BINOP);
					cbByte(code, BbcWriter.BINOP_LT);
					var exitJmp = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_BRANCH_FALSE);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpOut);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpSrc);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpIdx);
					cbByte(code, BbcWriter.OP_INDEX_GET);
					cbByte(code, BbcWriter.OP_CONST_I32);
					cbU32LE(code, pushHostId);
					cbByte(code, BbcWriter.OP_CALL);
					cbByte(code, BbcWriter.CALL_HOST);
					cbU32LE(code, 2);
					cbU32LE(code, pushHostId);
					var tmpDrop = allocSlot(allocTempVarId());
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, tmpDrop);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpIdx);
					cbByte(code, BbcWriter.OP_CONST_I32);
					cbU32LE(code, 1);
					cbByte(code, BbcWriter.OP_BINOP);
					cbByte(code, BbcWriter.BINOP_ADD);
					cbByte(code, BbcWriter.OP_LOCAL_SET);
					cbU32LE(code, tmpIdx);
					var backJmp = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP);
					cbPatchU32LE(code, backJmp, loopStart);
					cbPatchU32LE(code, exitJmp, code.bytes.length);
				case _:
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpOut);
					lowerExpr(elements[ei], code, allocSlot, loopDepth);
					cbByte(code, BbcWriter.OP_CONST_I32);
					cbU32LE(code, pushHostId);
					cbByte(code, BbcWriter.OP_CALL);
					cbByte(code, BbcWriter.CALL_HOST);
					cbU32LE(code, 2);
					cbU32LE(code, pushHostId);
					var tmpDrop2 = allocSlot(allocTempVarId());
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, tmpDrop2);
			}
			ei = ei + 1;
		}
		cbByte(code, BbcWriter.OP_LOCAL_GET);
		cbU32LE(code, tmpOut);
	}

	function extractPureFieldInitOrder(ctorField:Null<IrField>, instFields:Array<IrField>, argCount:Int):Null<Array<Int>> {
		if (ctorField == null) return null;
		var ctorNN:IrField = ctorField;
		var ctorFn:Null<IrFunc> = switch (ctorNN.kind) {
			case IFKMethod(fn): fn;
			case IFKVar(_, _): null;
		};
		if (ctorFn == null) return null;
		var fnNN:IrFunc = ctorFn;
		if (fnNN.args.length != argCount) return null;
		if (fnNN.body == null) return null;
		var bodyNN:IrExpr = fnNN.body;
		var stmts:Array<IrExpr> = switch (bodyNN.kind) {
			case EBlock(s): s;
			case _: [bodyNN];
		};
		var argIdxByVarId = new HashMap<Int, Int>();
		var pi = 0;
		while (pi < fnNN.args.length) {
			argIdxByVarId.set(fnNN.args[pi].id, pi);
			pi = pi + 1;
		}
		var fieldIdxByName = new HashMap<String, Int>();
		var out:Array<Int> = [];
		var fi = 0;
		while (fi < instFields.length) {
			fieldIdxByName.set(instFields[fi].name, fi);
			out.push(-1);
			fi = fi + 1;
		}
		var si = 0;
		while (si < stmts.length) {
			var st = stmts[si];
			var matched = false;
			switch (st.kind) {
				case EBinOp(BOAssign, lhs, rhs):
					switch (lhs.kind) {
						case EField(target, fName, _):
							switch (target.kind) {
								case EConst(ICThis):
									switch (rhs.kind) {
										case ELocal(v):
											var fIdx = fieldIdxByName.get(fName);
											var aIdx = argIdxByVarId.get(v.id);
											if (fIdx != null && aIdx != null && out[fIdx] == -1) {
												var fIdxNN:Int = fIdx;
												var aIdxNN:Int = aIdx;
												out[fIdxNN] = aIdxNN;
												matched = true;
											}
										case _:
									}
								case _:
							}
						case _:
					}
				case _:
			}
			if (!matched) return null;
			si = si + 1;
		}
		return out;
	}

	function resolveCtorInChain(cls:IrClassDecl):Null<{cls:IrClassDecl, fnIdx:Int, key:String}> {
		var cur:Null<IrClassDecl> = cls;
		var seen = new HashMap<String, Bool>();
		while (cur != null) {
			var curNN:IrClassDecl = cur;
			if (seen.exists(curNN.fullName)) return null;
			seen.set(curNN.fullName, true);
			var key = curNN.fullName + ".new";
			var idx = fnIndexByName.get(key);
			if (idx != null) {
				var idxNN:Int = idx;
				return {cls: curNN, fnIdx: idxNN, key: key};
			}
			var sup = curNN.superClass;
			if (sup == null) return null;
			var supName:Null<String> = switch (sup) {
				case TClass(n, _): n;
				case _: null;
			};
			if (supName == null) return null;
			cur = classByName.get(supName);
		}
		return null;
	}

	function collectClassFieldsInChain(cls:IrClassDecl):Array<IrField> {
		var chain:Array<IrClassDecl> = [];
		var cur:Null<IrClassDecl> = cls;
		var seen = new HashMap<String, Bool>();
		while (cur != null) {
			var curNN:IrClassDecl = cur;
			if (seen.exists(curNN.fullName)) break;
			seen.set(curNN.fullName, true);
			chain.push(curNN);
			var sup = curNN.superClass;
			if (sup == null) break;
			var supName:Null<String> = switch (sup) {
				case TClass(n, _): n;
				case _: null;
			};
			if (supName == null) break;
			cur = classByName.get(supName);
		}
		var out:Array<IrField> = [];
		var seenField = new HashMap<String, Bool>();
		var ci = chain.length - 1;
		while (ci >= 0) {
			var c = chain[ci];
			var fi = 0;
			while (fi < c.fields.length) {
				var f = c.fields[fi];
				switch (f.kind) {
					case IFKVar(_, _):
						if (!seenField.exists(f.name)) {
							seenField.set(f.name, true);
							out.push(f);
						}
					case IFKMethod(_):
				}
				fi = fi + 1;
			}
			ci = ci - 1;
		}
		return out;
	}

	function lowerConst(c:IrConst, floatRole:FloatRole, ty:IrType, span:IrSpan, code:BbCodeBuf):Void {
		switch (c) {
			case ICInt(v):
				if (isDecimal128Type(ty)) {
					emitDecimal128(Std.string(v), code);
				} else {
					cbByte(code, BbcWriter.OP_CONST_I32);
					cbU32LE(code, v);
				}
			case ICFloat(raw):
				var parsed = Std.parseFloat(raw);
				if (Math.isNaN(parsed)) {
					setError("INVALID_FLOAT_LITERAL", "invalid float literal: " + raw, span);
					return;
				}
				if (isDecimal128Type(ty)) {
					emitDecimal128(raw, code);
				} else if (floatRole == FRValue) {
					cbByte(code, BbcWriter.OP_CONST_F32);
					cbF32LE(code, parsed);
				} else {
					cbByte(code, BbcWriter.OP_CONST_F64);
					cbF64LE(code, parsed);
				}
			case ICString(s):
				if (isDecimal128Type(ty)) {
					emitDecimal128(s, code);
				} else {
					cbByte(code, BbcWriter.OP_CONST_STRING);
					cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, s));
				}
			case ICBool(b):
				cbByte(code, BbcWriter.OP_CONST_BOOL);
				cbByte(code, b ? 1 : 0);
			case ICNull:
				cbByte(code, BbcWriter.OP_CONST_UNIT);
			case ICThis:
				if (!currentFnHasImplicitThis) {
					setError("INVALID_THIS", "this referenced outside instance method", span);
					return;
				}
				cbByte(code, BbcWriter.OP_LOCAL_GET);
				cbU32LE(code, 0);
			case ICSuper:
				if (currentClass == null || currentClass.superClass == null) {
					setError("INVALID_SUPER", "super referenced without base class", span);
					return;
				}
				cbByte(code, BbcWriter.OP_LOCAL_GET);
				cbU32LE(code, 0);
		}
	}

	function lowerBinOp(op:IrBinOp, lhs:IrExpr, rhs:IrExpr, span:IrSpan, code:BbCodeBuf, allocSlot:Int->Int, loopDepth:Int):Void {
		switch (op) {
			case BOAssign:
				switch (lhs.kind) {
					case ELocal(v):
						lowerExpr(rhs, code, allocSlot, loopDepth);
						cbByte(code, BbcWriter.OP_LOCAL_SET);
						cbU32LE(code, allocSlot(v.id));
					case EField(target, fieldName, _):
						switch (target.kind) {
							case ETypeExpr(fullName):
								var qualName = fullName + "." + fieldName;
								var setHostId = internPool("__beep_static_set");
								var keyPoolId = internPool(qualName);
								cbByte(code, BbcWriter.OP_CONST_I32);
								cbU32LE(code, keyPoolId);
								lowerExpr(rhs, code, allocSlot, loopDepth);
								cbByte(code, BbcWriter.OP_CONST_I32);
								cbU32LE(code, setHostId);
								cbByte(code, BbcWriter.OP_CALL);
								cbByte(code, BbcWriter.CALL_HOST);
								cbU32LE(code, 2);
								cbU32LE(code, setHostId);
							case _:
								lowerExpr(target, code, allocSlot, loopDepth);
								lowerExpr(rhs, code, allocSlot, loopDepth);
								cbByte(code, BbcWriter.OP_FIELD_SET);
								cbU32LE(code, internPool(fieldName));
								cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, fieldName));
						}
					case EArray(target, index):
						switch (target.kind) {
							case ELocal(tv):
								lowerExpr(target, code, allocSlot, loopDepth);
								lowerExpr(index, code, allocSlot, loopDepth);
								lowerExpr(rhs, code, allocSlot, loopDepth);
								cbByte(code, BbcWriter.OP_INDEX_SET);
								cbByte(code, BbcWriter.OP_LOCAL_SET);
								cbU32LE(code, allocSlot(tv.id));
							case EField(obj, fName, _):
								var tmpObj = allocSlot(allocTempVarId());
								lowerExpr(obj, code, allocSlot, loopDepth);
								cbByte(code, BbcWriter.OP_LOCAL_LET);
								cbU32LE(code, tmpObj);
								cbByte(code, BbcWriter.OP_LOCAL_GET);
								cbU32LE(code, tmpObj);
								cbByte(code, BbcWriter.OP_FIELD_GET);
								cbU32LE(code, internPool(fName));
								cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, fName));
								lowerExpr(index, code, allocSlot, loopDepth);
								lowerExpr(rhs, code, allocSlot, loopDepth);
								cbByte(code, BbcWriter.OP_INDEX_SET);
								var tmpNewArr = allocSlot(allocTempVarId());
								cbByte(code, BbcWriter.OP_LOCAL_LET);
								cbU32LE(code, tmpNewArr);
								cbByte(code, BbcWriter.OP_LOCAL_GET);
								cbU32LE(code, tmpObj);
								cbByte(code, BbcWriter.OP_LOCAL_GET);
								cbU32LE(code, tmpNewArr);
								cbByte(code, BbcWriter.OP_FIELD_SET);
								cbU32LE(code, internPool(fName));
								cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, fName));
							case _:
								setError("UNSUPPORTED_ASSIGN_TARGET", "array assignment base must be a local or field", span);
						}
					case _:
						setError("UNSUPPORTED_ASSIGN_TARGET", "assignment target is not assignable", span);
				}
			case BOAssignOp(innerOp):
				var opTag = resolveBinopTag(innerOp, span);
				if (opTag < 0 || emitErr != null) return;
				switch (lhs.kind) {
					case ELocal(v):
						var slot = allocSlot(v.id);
						cbByte(code, BbcWriter.OP_LOCAL_GET);
						cbU32LE(code, slot);
						lowerExpr(rhs, code, allocSlot, loopDepth);
						cbByte(code, BbcWriter.OP_BINOP);
						cbByte(code, opTag);
						cbByte(code, BbcWriter.OP_LOCAL_SET);
						cbU32LE(code, slot);
					case EField(target, fieldName, _):
						var tmpTarget = allocSlot(allocTempVarId());
						lowerExpr(target, code, allocSlot, loopDepth);
						cbByte(code, BbcWriter.OP_LOCAL_LET);
						cbU32LE(code, tmpTarget);
						// Push receiver first so stack is [recv, val] for OP_FIELD_SET
						cbByte(code, BbcWriter.OP_LOCAL_GET);
						cbU32LE(code, tmpTarget);
						cbByte(code, BbcWriter.OP_LOCAL_GET);
						cbU32LE(code, tmpTarget);
						cbByte(code, BbcWriter.OP_FIELD_GET);
						cbU32LE(code, internPool(fieldName));
						cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, fieldName));
						lowerExpr(rhs, code, allocSlot, loopDepth);
						cbByte(code, BbcWriter.OP_BINOP);
						cbByte(code, opTag);
						cbByte(code, BbcWriter.OP_FIELD_SET);
						cbU32LE(code, internPool(fieldName));
						cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, fieldName));
					case EArray(target, index):
						var tmpObj = -1;
						var arrFieldName:Null<String> = null;
						var arrLocalSlot = -1;
						switch (target.kind) {
							case ELocal(tv):
								arrLocalSlot = allocSlot(tv.id);
							case EField(obj, fName, _):
								tmpObj = allocSlot(allocTempVarId());
								arrFieldName = fName;
								lowerExpr(obj, code, allocSlot, loopDepth);
								cbByte(code, BbcWriter.OP_LOCAL_LET);
								cbU32LE(code, tmpObj);
							case _:
								setError("UNSUPPORTED_ASSIGN_TARGET", "compound array assignment base must be a local or field", span);
								return;
						}
						var tmpArr = allocSlot(allocTempVarId());
						var tmpIdx = allocSlot(allocTempVarId());
						if (arrLocalSlot >= 0) {
							cbByte(code, BbcWriter.OP_LOCAL_GET);
							cbU32LE(code, arrLocalSlot);
						} else {
							var fNameNN:String = arrFieldName;
							cbByte(code, BbcWriter.OP_LOCAL_GET);
							cbU32LE(code, tmpObj);
							cbByte(code, BbcWriter.OP_FIELD_GET);
							cbU32LE(code, internPool(fNameNN));
							cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, fNameNN));
						}
						cbByte(code, BbcWriter.OP_LOCAL_LET);
						cbU32LE(code, tmpArr);
						lowerExpr(index, code, allocSlot, loopDepth);
						cbByte(code, BbcWriter.OP_LOCAL_LET);
						cbU32LE(code, tmpIdx);
						cbByte(code, BbcWriter.OP_LOCAL_GET);
						cbU32LE(code, tmpArr);
						cbByte(code, BbcWriter.OP_LOCAL_GET);
						cbU32LE(code, tmpIdx);
						cbByte(code, BbcWriter.OP_INDEX_GET);
						lowerExpr(rhs, code, allocSlot, loopDepth);
						cbByte(code, BbcWriter.OP_BINOP);
						cbByte(code, opTag);
						var tmpVal = allocSlot(allocTempVarId());
						cbByte(code, BbcWriter.OP_LOCAL_LET);
						cbU32LE(code, tmpVal);
						cbByte(code, BbcWriter.OP_LOCAL_GET);
						cbU32LE(code, tmpArr);
						cbByte(code, BbcWriter.OP_LOCAL_GET);
						cbU32LE(code, tmpIdx);
						cbByte(code, BbcWriter.OP_LOCAL_GET);
						cbU32LE(code, tmpVal);
						cbByte(code, BbcWriter.OP_INDEX_SET);
						if (arrLocalSlot >= 0) {
							cbByte(code, BbcWriter.OP_LOCAL_SET);
							cbU32LE(code, arrLocalSlot);
						} else {
							var fNameNN:String = arrFieldName;
							var tmpNewArr = allocSlot(allocTempVarId());
							cbByte(code, BbcWriter.OP_LOCAL_LET);
							cbU32LE(code, tmpNewArr);
							cbByte(code, BbcWriter.OP_LOCAL_GET);
							cbU32LE(code, tmpObj);
							cbByte(code, BbcWriter.OP_LOCAL_GET);
							cbU32LE(code, tmpNewArr);
							cbByte(code, BbcWriter.OP_FIELD_SET);
							cbU32LE(code, internPool(fNameNN));
							cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, fNameNN));
						}
					case _:
						setError("UNSUPPORTED_ASSIGN_TARGET", "compound assignment target is not assignable", span);
				}
			case BOBoolAnd:
				lowerExpr(lhs, code, allocSlot, loopDepth);
				var brPos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_BRANCH_FALSE);
				lowerExpr(rhs, code, allocSlot, loopDepth);
				var endPos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP);
				var falseStart = code.bytes.length;
				cbByte(code, BbcWriter.OP_CONST_BOOL);
				cbByte(code, 0);
				var done = code.bytes.length;
				cbPatchU32LE(code, brPos, falseStart);
				cbPatchU32LE(code, endPos, done);
			case BOBoolOr:
				lowerExpr(lhs, code, allocSlot, loopDepth);
				var brPos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_BRANCH_TRUE);
				lowerExpr(rhs, code, allocSlot, loopDepth);
				var endPos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP);
				var trueStart = code.bytes.length;
				cbByte(code, BbcWriter.OP_CONST_BOOL);
				cbByte(code, 1);
				var done = code.bytes.length;
				cbPatchU32LE(code, brPos, trueStart);
				cbPatchU32LE(code, endPos, done);
			case _:
				var opTag = resolveBinopTag(op, span);
				if (emitErr != null) return;
				lowerExpr(lhs, code, allocSlot, loopDepth);
				lowerExpr(rhs, code, allocSlot, loopDepth);
				cbByte(code, BbcWriter.OP_BINOP);
				cbByte(code, opTag);
		}
	}

	function resolveReceiverTypeName(recv:IrExpr):Null<String> {
		switch (recv.kind) {
			case ETypeExpr(fullName):
				return fullName;
			case EField(_, fname, true) if (isBuiltinHostTypeName(fname)):
				return fname;
			case _:
		}
		return switch (recv.ty) {
			case TClass(n, _): n;
			case TInterface(n, _): n;
			case TEnum(n, _): n;
			case TAbstract(n, _, _): n;
			case TTypeRef(inner):
				switch (inner) {
					case TClass(n, _): n;
					case TInterface(n, _): n;
					case TEnum(n, _): n;
					case TAbstract(n, _, _): n;
					case _: null;
				}
			case _: null;
		};
	}

	function isExtraHostFn(fieldName:String, qualName:String):Bool {
		if (StringTools.startsWith(qualName, "std.EnumRecord.")) return true;
		var i = 0;
		while (i < extraHostFns.length) {
			var h = extraHostFns[i];
			if (h == fieldName || h == qualName) return true;
			i = i + 1;
		}
		return false;
	}

	static function isBuiltinHostTypeName(n:String):Bool {
		return StringTools.startsWith(n, "std.")
			|| n == "Std" || n == "Math" || n == "StringTools"
			|| n == "haxe.io.FPHelper" || n == "FPHelper"
			|| n == "Array" || n == "MutArray" || n == "String" || n == "Bytes" || n == "BytesView" || n == "ByteWriter" || n == "ByteReader"
			|| n == "Decimal128" || n == "Decimal"
			|| n == "IntOps" || n == "Int64Ops" || n == "UIntOps" || n == "Float32Ops" || n == "Float64Ops"
			|| n == "Float" || n == "Float32" || n == "Float64" || n == "Int" || n == "Int32" || n == "Int64"
			|| n == "Int32Array" || n == "Float32Array" || n == "Map" || n == "HashMap" || n == "Set"
			|| n == "Result" || n == "Option" || n == "Fs" || n == "Clock" || n == "Path"
			|| n == "Json" || n == "Html" || n == "EnumRecord";
	}

	function isSymbolTableHostCall(recv:IrExpr, recvName:Null<String>, fieldName:String, qualName:String):Bool {
		if (isExtraHostFn(fieldName, qualName)) return true;
		if (recvName != null) {
			if (StringTools.startsWith(recvName, "std.")) return true;
			var cls = classByName.get(recvName);
			if (cls != null && (cls.metaFlags & 1) != 0) return true;
			if (ifaceByName.exists(recvName)) return false;
			if (isBuiltinHostTypeName(recvName)) return true;
		}
		var checkTy:IrType = switch (recv.ty) {
			case TTypeRef(inner): inner;
			case _: recv.ty;
		};
		return switch (checkTy) {
			case TInterface(_, _):
				false;
			case TString | TInt(_) | TFloat(_) | TBool:
				true;
			case TClass("Array", _) | TClass("haxe.io.Bytes", _):
				true;
			case TClass(n, _):
				var cls = classByName.get(n);
				if (cls != null && (cls.metaFlags & 1) != 0) return true;
				isBuiltinHostTypeName(n);
			case TEnum(_, _):
				true;
			case TAbstract(_, _, _):
				true;
			case _:
				false;
		};
	}

	function isBytesType(recv:IrExpr, recvName:Null<String>):Bool {
		if (recvName == "haxe.io.Bytes" || recvName == "Bytes") return true;
		var checkTy:IrType = switch (recv.ty) {
			case TTypeRef(inner): inner;
			case _: recv.ty;
		};
		return switch (checkTy) {
			case TClass("haxe.io.Bytes", _) | TClass("Bytes", _): true;
			case _: false;
		};
	}

	function isBytesBufferType(recv:IrExpr, recvName:Null<String>):Bool {
		if (recvName == "haxe.io.BytesBuffer" || recvName == "BytesBuffer") return true;
		var checkTy:IrType = switch (recv.ty) {
			case TTypeRef(inner): inner;
			case _: recv.ty;
		};
		return switch (checkTy) {
			case TClass("haxe.io.BytesBuffer", _) | TClass("BytesBuffer", _): true;
			case _: false;
		};
	}

	function lowerCall(callee:IrExpr, args:Array<IrExpr>, span:IrSpan, code:BbCodeBuf, allocSlot:Int->Int, loopDepth:Int):Void {
		// Handle builtin Result/Option/Enum/Collection constructors before general OP_CALL lowering
		switch (callee.kind) {
			case ETypeExpr(fullName) if (fullName == "Array" || fullName == "MutArray"):
				cbByte(code, BbcWriter.OP_ARRAY_NEW);
				cbByte(code, (fullName == "MutArray") ? BbcWriter.COLL_MUT_ARRAY : BbcWriter.COLL_ARRAY);
				cbU32LE(code, 0);
				return;
			case EField(recv, fieldName, _):
				var recvName = resolveReceiverTypeName(recv);
				var qualName = recvName != null ? (recvName + "." + fieldName) : fieldName;
				// Result/Option constructors
				var isBuiltinResult = recvName == null || recvName == "Result" || recvName == "std.Result";
				var isBuiltinOption = recvName == null || recvName == "Option" || recvName == "std.Option";
				if (isBuiltinResult && fieldName == "Ok" && args.length == 1 && !fnIndexByName.exists(qualName)) {
					lowerExpr(args[0], code, allocSlot, loopDepth);
					cbByte(code, BbcWriter.OP_RESULT_OK);
					cbU32LE(code, 0);
					return;
				}
				if (isBuiltinResult && fieldName == "Err" && args.length == 1 && !fnIndexByName.exists(qualName)) {
					lowerExpr(args[0], code, allocSlot, loopDepth);
					cbByte(code, BbcWriter.OP_RESULT_ERR);
					cbU32LE(code, 0);
					return;
				}
				if (isBuiltinOption && fieldName == "Some" && args.length == 1 && !fnIndexByName.exists(qualName)) {
					lowerExpr(args[0], code, allocSlot, loopDepth);
					cbByte(code, BbcWriter.OP_OPTION_SOME);
					cbU32LE(code, 0);
					return;
				}
				if (isBuiltinOption && fieldName == "None" && args.length == 0 && !fnIndexByName.exists(qualName)) {
					cbByte(code, BbcWriter.OP_OPTION_NONE);
					cbU32LE(code, 0);
					return;
				}
				// Declared enum variant constructor
				if (recvName != null) {
					var eTag = enumCtorTagByName.get(qualName);
					if (eTag != null) {
						var eai = 0;
						while (eai < args.length) {
							lowerExpr(args[eai], code, allocSlot, loopDepth);
							eai = eai + 1;
						}
						var eTagNN:Int = eTag;
						if (eTagNN < 0 || eTagNN > 0xFFFF) {
							setError("ENUM_TAG_OVERFLOW", "enum constructor tag out of 16-bit range for " + qualName + ": " + Std.string(eTagNN), span);
							return;
						}
						if (args.length < 0 || args.length > 0xFFFF) {
							setError("ENUM_ARITY_OVERFLOW", "enum constructor arity out of 16-bit range for " + qualName + ": " + Std.string(args.length), span);
							return;
						}
						var packed = (eTagNN & 0xFFFF) | ((args.length & 0xFFFF) << 16);
						cbByte(code, BbcWriter.OP_ENUM_NEW);
						cbU32LE(code, packed);
						return;
					}
				}
				// Builtin collection constructor/methods (MutArray/Array)
				if (fieldName == "new" && args.length == 0 && !fnIndexByName.exists(qualName)) {
					cbByte(code, BbcWriter.OP_ARRAY_NEW);
					cbByte(code, (recvName == "MutArray") ? BbcWriter.COLL_MUT_ARRAY : BbcWriter.COLL_ARRAY);
					cbU32LE(code, 0);
					return;
				}
				if (fieldName == "new" && args.length == 1 && (recvName == "MutArray" || recvName == "Array") && !fnIndexByName.exists(qualName)) {
					switch (args[0].kind) {
						case EArrayDecl(elems):
							var aei = 0;
							while (aei < elems.length) {
								lowerExpr(elems[aei], code, allocSlot, loopDepth);
								aei = aei + 1;
							}
							cbByte(code, BbcWriter.OP_ARRAY_NEW);
							cbByte(code, (recvName == "MutArray") ? BbcWriter.COLL_MUT_ARRAY : BbcWriter.COLL_ARRAY);
							cbU32LE(code, elems.length);
						case _:
							var hostId = internPool(qualName);
							switch (recv.kind) {
								case ETypeExpr(_):
									cbByte(code, BbcWriter.OP_CONST_UNIT);
								case _:
									lowerExpr(recv, code, allocSlot, loopDepth);
							}
							lowerExpr(args[0], code, allocSlot, loopDepth);
							cbByte(code, BbcWriter.OP_CONST_I32);
							cbU32LE(code, hostId);
							cbByte(code, BbcWriter.OP_CALL);
							cbByte(code, BbcWriter.CALL_HOST);
							cbU32LE(code, 2);
							cbU32LE(code, hostId);
					}
					return;
				}
				var typedArrayName:Null<String> = if (recvName == "Int32Array" || recvName == "std.typed.Int32Array") {
					"std.typed.Int32Array";
				} else if (recvName == "Float32Array" || recvName == "std.typed.Float32Array") {
					"std.typed.Float32Array";
				} else switch (recv.kind) {
					case EField(_, "Int32Array", _): "std.typed.Int32Array";
					case EField(_, "Float32Array", _): "std.typed.Float32Array";
					case _: null;
				};
				if (fieldName == "of" && typedArrayName != null && !fnIndexByName.exists(qualName)) {
					var typedHostName = typedArrayName + ".of";
					var hostId = internPool(typedHostName);
					switch (recv.kind) {
						case ETypeExpr(_):
							cbByte(code, BbcWriter.OP_CONST_UNIT);
						case _:
							lowerExpr(recv, code, allocSlot, loopDepth);
					}
					var oai = 0;
					while (oai < args.length) {
						lowerExpr(args[oai], code, allocSlot, loopDepth);
						oai = oai + 1;
					}
					cbByte(code, BbcWriter.OP_CONST_I32);
					cbU32LE(code, hostId);
					cbByte(code, BbcWriter.OP_CALL);
					cbByte(code, BbcWriter.CALL_HOST);
					cbU32LE(code, args.length + 1);
					cbU32LE(code, hostId);
					return;
				}
				var isArrayOfRecv = recvName == "Array" || switch (recv.kind) {
					case EField(_, rf, _): rf == "Array";
					case _: false;
				};
				if (fieldName == "of" && isArrayOfRecv && !fnIndexByName.exists(qualName)) {
					var oai = 0;
					while (oai < args.length) {
						lowerExpr(args[oai], code, allocSlot, loopDepth);
						oai = oai + 1;
					}
					cbByte(code, BbcWriter.OP_ARRAY_NEW);
					cbByte(code, BbcWriter.COLL_ARRAY);
					cbU32LE(code, args.length);
					return;
				}
				if (fieldName == "length" && args.length == 0 && !fnIndexByName.exists(qualName)) {
					lowerExpr(recv, code, allocSlot, loopDepth);
					cbByte(code, BbcWriter.OP_FIELD_GET);
					cbU32LE(code, internPool("length"));
					cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, "length"));
					return;
				}
				// haxe.io.Bytes / haxe.io.BytesBuffer lowered to mutable byte arrays (COLL_MUT_ARRAY)
				if (isBytesType(recv, recvName) && fieldName == "alloc" && args.length == 1 && !fnIndexByName.exists(qualName)) {
					var constLen:Int = -1;
					switch (args[0].kind) {
						case EConst(ICInt(n)) if (n >= 0 && n <= 1024):
							constLen = n;
						case _:
					}
					if (constLen >= 0) {
						var zi = 0;
						while (zi < constLen) {
							cbByte(code, BbcWriter.OP_CONST_I32);
							cbU32LE(code, 0);
							zi = zi + 1;
						}
						cbByte(code, BbcWriter.OP_ARRAY_NEW);
						cbByte(code, BbcWriter.COLL_MUT_ARRAY);
						cbU32LE(code, constLen);
						return;
					}
					var tmpArr = allocSlot(allocTempVarId());
					var tmpLen = allocSlot(allocTempVarId());
					var tmpIdx = allocSlot(allocTempVarId());
					var pushHostId = internPool("MutArray.push");
					cbByte(code, BbcWriter.OP_ARRAY_NEW);
					cbByte(code, BbcWriter.COLL_MUT_ARRAY);
					cbU32LE(code, 0);
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, tmpArr);
					lowerExpr(args[0], code, allocSlot, loopDepth);
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, tmpLen);
					cbByte(code, BbcWriter.OP_CONST_I32);
					cbU32LE(code, 0);
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, tmpIdx);
					var loopStart = code.bytes.length;
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpIdx);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpLen);
					cbByte(code, BbcWriter.OP_BINOP);
					cbByte(code, BbcWriter.BINOP_LT);
					var exitJmp = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_BRANCH_FALSE);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpArr);
					cbByte(code, BbcWriter.OP_CONST_I32);
					cbU32LE(code, 0);
					cbByte(code, BbcWriter.OP_CONST_I32);
					cbU32LE(code, pushHostId);
					cbByte(code, BbcWriter.OP_CALL);
					cbByte(code, BbcWriter.CALL_HOST);
					cbU32LE(code, 2);
					cbU32LE(code, pushHostId);
					cbByte(code, BbcWriter.OP_LOCAL_SET);
					cbU32LE(code, tmpArr);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpIdx);
					cbByte(code, BbcWriter.OP_CONST_I32);
					cbU32LE(code, 1);
					cbByte(code, BbcWriter.OP_BINOP);
					cbByte(code, BbcWriter.BINOP_ADD);
					cbByte(code, BbcWriter.OP_LOCAL_SET);
					cbU32LE(code, tmpIdx);
					var backJmp = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP);
					cbPatchU32LE(code, backJmp, loopStart);
					cbPatchU32LE(code, exitJmp, code.bytes.length);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpArr);
					return;
				}
				if (isBytesType(recv, recvName) && fieldName == "ofString" && args.length == 1 && !fnIndexByName.exists(qualName)) {
					switch (args[0].kind) {
						case EConst(ICString(s)):
							cbByte(code, BbcWriter.OP_CONST_BYTES);
							cbU32LE(code, internBodyBytes(Bytes.ofString(s)));
							return;
						case _:
					}
				}
				if (isBytesType(recv, recvName) && fieldName == "sub" && args.length == 2 && !fnIndexByName.exists(qualName)) {
					lowerExpr(recv, code, allocSlot, loopDepth);
					lowerExpr(args[0], code, allocSlot, loopDepth);
					lowerExpr(args[1], code, allocSlot, loopDepth);
					cbByte(code, BbcWriter.OP_SLICE_VIEW);
					cbU32LE(code, VmLower.SLICE_KIND_HEAP_BYTES);
					return;
				}
				if (isBytesType(recv, recvName) && fieldName == "get" && args.length == 1 && !fnIndexByName.exists(qualName)) {
					lowerExpr(recv, code, allocSlot, loopDepth);
					lowerExpr(args[0], code, allocSlot, loopDepth);
					cbByte(code, BbcWriter.OP_INDEX_GET);
					return;
				}
				if (isBytesType(recv, recvName) && fieldName == "set" && args.length == 2 && !fnIndexByName.exists(qualName)) {
					switch (recv.kind) {
						case ELocal(tv):
							lowerExpr(recv, code, allocSlot, loopDepth);
							lowerExpr(args[0], code, allocSlot, loopDepth);
							lowerExpr(args[1], code, allocSlot, loopDepth);
							cbByte(code, BbcWriter.OP_CONST_I32);
							cbU32LE(code, 0xFF);
							cbByte(code, BbcWriter.OP_BINOP);
							cbByte(code, BbcWriter.BINOP_BIT_AND);
							cbByte(code, BbcWriter.OP_INDEX_SET);
							cbByte(code, BbcWriter.OP_LOCAL_SET);
							cbU32LE(code, allocSlot(tv.id));
						case EField(obj, fName, _):
							var tmpObj = allocSlot(allocTempVarId());
							lowerExpr(obj, code, allocSlot, loopDepth);
							cbByte(code, BbcWriter.OP_LOCAL_LET);
							cbU32LE(code, tmpObj);
							cbByte(code, BbcWriter.OP_LOCAL_GET);
							cbU32LE(code, tmpObj);
							cbByte(code, BbcWriter.OP_FIELD_GET);
							cbU32LE(code, internPool(fName));
							cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, fName));
							lowerExpr(args[0], code, allocSlot, loopDepth);
							lowerExpr(args[1], code, allocSlot, loopDepth);
							cbByte(code, BbcWriter.OP_CONST_I32);
							cbU32LE(code, 0xFF);
							cbByte(code, BbcWriter.OP_BINOP);
							cbByte(code, BbcWriter.BINOP_BIT_AND);
							cbByte(code, BbcWriter.OP_INDEX_SET);
							var tmpNewArr = allocSlot(allocTempVarId());
							cbByte(code, BbcWriter.OP_LOCAL_LET);
							cbU32LE(code, tmpNewArr);
							cbByte(code, BbcWriter.OP_LOCAL_GET);
							cbU32LE(code, tmpObj);
							cbByte(code, BbcWriter.OP_LOCAL_GET);
							cbU32LE(code, tmpNewArr);
							cbByte(code, BbcWriter.OP_FIELD_SET);
							cbU32LE(code, internPool(fName));
							cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, fName));
						case _:
							lowerExpr(recv, code, allocSlot, loopDepth);
							lowerExpr(args[0], code, allocSlot, loopDepth);
							lowerExpr(args[1], code, allocSlot, loopDepth);
							cbByte(code, BbcWriter.OP_CONST_I32);
							cbU32LE(code, 0xFF);
							cbByte(code, BbcWriter.OP_BINOP);
							cbByte(code, BbcWriter.BINOP_BIT_AND);
							cbByte(code, BbcWriter.OP_INDEX_SET);
							var tmpDrop = allocSlot(allocTempVarId());
							cbByte(code, BbcWriter.OP_LOCAL_LET);
							cbU32LE(code, tmpDrop);
					}
					cbByte(code, BbcWriter.OP_CONST_UNIT);
					return;
				}
				if (isBytesBufferType(recv, recvName) && fieldName == "addByte" && args.length == 1 && !fnIndexByName.exists(qualName)) {
					var pushHostId = internPool("MutArray.push");
					switch (recv.kind) {
						case ELocal(tv):
							lowerExpr(recv, code, allocSlot, loopDepth);
							lowerExpr(args[0], code, allocSlot, loopDepth);
							cbByte(code, BbcWriter.OP_CONST_I32);
							cbU32LE(code, 0xFF);
							cbByte(code, BbcWriter.OP_BINOP);
							cbByte(code, BbcWriter.BINOP_BIT_AND);
							cbByte(code, BbcWriter.OP_CONST_I32);
							cbU32LE(code, pushHostId);
							cbByte(code, BbcWriter.OP_CALL);
							cbByte(code, BbcWriter.CALL_HOST);
							cbU32LE(code, 2);
							cbU32LE(code, pushHostId);
							cbByte(code, BbcWriter.OP_LOCAL_SET);
							cbU32LE(code, allocSlot(tv.id));
						case EField(obj, fName, _):
							var tmpObj = allocSlot(allocTempVarId());
							lowerExpr(obj, code, allocSlot, loopDepth);
							cbByte(code, BbcWriter.OP_LOCAL_LET);
							cbU32LE(code, tmpObj);
							cbByte(code, BbcWriter.OP_LOCAL_GET);
							cbU32LE(code, tmpObj);
							cbByte(code, BbcWriter.OP_FIELD_GET);
							cbU32LE(code, internPool(fName));
							cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, fName));
							lowerExpr(args[0], code, allocSlot, loopDepth);
							cbByte(code, BbcWriter.OP_CONST_I32);
							cbU32LE(code, 0xFF);
							cbByte(code, BbcWriter.OP_BINOP);
							cbByte(code, BbcWriter.BINOP_BIT_AND);
							cbByte(code, BbcWriter.OP_CONST_I32);
							cbU32LE(code, pushHostId);
							cbByte(code, BbcWriter.OP_CALL);
							cbByte(code, BbcWriter.CALL_HOST);
							cbU32LE(code, 2);
							cbU32LE(code, pushHostId);
							var tmpNewArr = allocSlot(allocTempVarId());
							cbByte(code, BbcWriter.OP_LOCAL_LET);
							cbU32LE(code, tmpNewArr);
							cbByte(code, BbcWriter.OP_LOCAL_GET);
							cbU32LE(code, tmpObj);
							cbByte(code, BbcWriter.OP_LOCAL_GET);
							cbU32LE(code, tmpNewArr);
							cbByte(code, BbcWriter.OP_FIELD_SET);
							cbU32LE(code, internPool(fName));
							cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, fName));
						case _:
							lowerExpr(recv, code, allocSlot, loopDepth);
							lowerExpr(args[0], code, allocSlot, loopDepth);
							cbByte(code, BbcWriter.OP_CONST_I32);
							cbU32LE(code, 0xFF);
							cbByte(code, BbcWriter.OP_BINOP);
							cbByte(code, BbcWriter.BINOP_BIT_AND);
							cbByte(code, BbcWriter.OP_CONST_I32);
							cbU32LE(code, pushHostId);
							cbByte(code, BbcWriter.OP_CALL);
							cbByte(code, BbcWriter.CALL_HOST);
							cbU32LE(code, 2);
							cbU32LE(code, pushHostId);
							var tmpDrop = allocSlot(allocTempVarId());
							cbByte(code, BbcWriter.OP_LOCAL_LET);
							cbU32LE(code, tmpDrop);
					}
					cbByte(code, BbcWriter.OP_CONST_UNIT);
					return;
				}
				if (isBytesBufferType(recv, recvName) && fieldName == "getBytes" && args.length == 0 && !fnIndexByName.exists(qualName)) {
					lowerExpr(recv, code, allocSlot, loopDepth);
					return;
				}
				if (fieldName == "push" && args.length == 1 && (recvName == "Array" || recvName == "MutArray") && !fnIndexByName.exists(qualName)) {
					var pushHostId = internPool("MutArray.push");
					switch (recv.kind) {
						case ELocal(tv):
							lowerExpr(recv, code, allocSlot, loopDepth);
							lowerExpr(args[0], code, allocSlot, loopDepth);
							cbByte(code, BbcWriter.OP_CONST_I32);
							cbU32LE(code, pushHostId);
							cbByte(code, BbcWriter.OP_CALL);
							cbByte(code, BbcWriter.CALL_HOST);
							cbU32LE(code, 2);
							cbU32LE(code, pushHostId);
							cbByte(code, BbcWriter.OP_LOCAL_SET);
							cbU32LE(code, allocSlot(tv.id));
						case EField(obj, fName, _):
							var tmpObj = allocSlot(allocTempVarId());
							lowerExpr(obj, code, allocSlot, loopDepth);
							cbByte(code, BbcWriter.OP_LOCAL_LET);
							cbU32LE(code, tmpObj);
							cbByte(code, BbcWriter.OP_LOCAL_GET);
							cbU32LE(code, tmpObj);
							cbByte(code, BbcWriter.OP_FIELD_GET);
							cbU32LE(code, internPool(fName));
							cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, fName));
							lowerExpr(args[0], code, allocSlot, loopDepth);
							cbByte(code, BbcWriter.OP_CONST_I32);
							cbU32LE(code, pushHostId);
							cbByte(code, BbcWriter.OP_CALL);
							cbByte(code, BbcWriter.CALL_HOST);
							cbU32LE(code, 2);
							cbU32LE(code, pushHostId);
							var tmpNewArr = allocSlot(allocTempVarId());
							cbByte(code, BbcWriter.OP_LOCAL_LET);
							cbU32LE(code, tmpNewArr);
							cbByte(code, BbcWriter.OP_LOCAL_GET);
							cbU32LE(code, tmpObj);
							cbByte(code, BbcWriter.OP_LOCAL_GET);
							cbU32LE(code, tmpNewArr);
							cbByte(code, BbcWriter.OP_FIELD_SET);
							cbU32LE(code, internPool(fName));
							cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, fName));
						case _:
							lowerExpr(recv, code, allocSlot, loopDepth);
							lowerExpr(args[0], code, allocSlot, loopDepth);
							cbByte(code, BbcWriter.OP_CONST_I32);
							cbU32LE(code, pushHostId);
							cbByte(code, BbcWriter.OP_CALL);
							cbByte(code, BbcWriter.CALL_HOST);
							cbU32LE(code, 2);
							cbU32LE(code, pushHostId);
							var tmpDrop = allocSlot(allocTempVarId());
							cbByte(code, BbcWriter.OP_LOCAL_LET);
							cbU32LE(code, tmpDrop);
					}
					cbByte(code, BbcWriter.OP_CONST_UNIT);
					return;
				}
				if (fieldName == "mapWithIndex" && args.length == 1 && (recvName == "Array" || recvName == "MutArray") && !fnIndexByName.exists(qualName)) {
					var pushHostId = internPool("MutArray.push");
					var tmpArr = allocSlot(allocTempVarId());
					var tmpFn = allocSlot(allocTempVarId());
					var tmpOut = allocSlot(allocTempVarId());
					var tmpLen = allocSlot(allocTempVarId());
					var tmpIdx = allocSlot(allocTempVarId());
					lowerExpr(recv, code, allocSlot, loopDepth);
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, tmpArr);
					lowerExpr(args[0], code, allocSlot, loopDepth);
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, tmpFn);
					var newHostId = internPool("MutArray.new");
					cbByte(code, BbcWriter.OP_CONST_UNIT);
					cbByte(code, BbcWriter.OP_CONST_I32);
					cbU32LE(code, newHostId);
					cbByte(code, BbcWriter.OP_CALL);
					cbByte(code, BbcWriter.CALL_HOST);
					cbU32LE(code, 1);
					cbU32LE(code, newHostId);
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, tmpOut);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpArr);
					cbByte(code, BbcWriter.OP_FIELD_GET);
					cbU32LE(code, internPool("length"));
					cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, "length"));
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, tmpLen);
					cbByte(code, BbcWriter.OP_CONST_I32);
					cbU32LE(code, 0);
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, tmpIdx);
					var loopStart = code.bytes.length;
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpIdx);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpLen);
					cbByte(code, BbcWriter.OP_BINOP);
					cbByte(code, BbcWriter.BINOP_LT);
					var brFalsePos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_BRANCH_FALSE);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpOut);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpArr);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpIdx);
					cbByte(code, BbcWriter.OP_INDEX_GET);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpIdx);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpFn);
					cbByte(code, BbcWriter.OP_CALL);
					cbByte(code, BbcWriter.CALL_INDIRECT);
					cbU32LE(code, 2);
					cbU32LE(code, 0);
					cbByte(code, BbcWriter.OP_CONST_I32);
					cbU32LE(code, pushHostId);
					cbByte(code, BbcWriter.OP_CALL);
					cbByte(code, BbcWriter.CALL_HOST);
					cbU32LE(code, 2);
					cbU32LE(code, pushHostId);
					cbByte(code, BbcWriter.OP_LOCAL_SET);
					cbU32LE(code, tmpOut);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpIdx);
					cbByte(code, BbcWriter.OP_CONST_I32);
					cbU32LE(code, 1);
					cbByte(code, BbcWriter.OP_BINOP);
					cbByte(code, BbcWriter.BINOP_ADD);
					cbByte(code, BbcWriter.OP_LOCAL_SET);
					cbU32LE(code, tmpIdx);
					var jmpBackPos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP);
					var loopEnd = code.bytes.length;
					cbPatchU32LE(code, brFalsePos, loopEnd);
					cbPatchU32LE(code, jmpBackPos, loopStart);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, tmpOut);
					return;
				}
				var recvIfaceDecl:Null<IrClassDecl> = recvName != null ? ifaceByName.get(recvName) : null;
				if (recvIfaceDecl == null) {
					switch (recv.ty) {
						case TParam(pInfo):
							var pci = 0;
							while (pci < pInfo.constraints.length && recvIfaceDecl == null) {
								switch (pInfo.constraints[pci]) {
									case TInterface(cn, _):
										var cand = ifaceByName.get(cn);
										if (cand != null) {
											var candNN:IrClassDecl = cand;
											var cfi = 0;
											while (cfi < candNN.fields.length) {
												switch (candNN.fields[cfi].kind) {
													case IFKMethod(_):
														if (candNN.fields[cfi].name == fieldName) {
															recvIfaceDecl = candNN;
															break;
														}
													case IFKVar(_, _):
												}
												cfi = cfi + 1;
											}
										}
									case _:
								}
								pci = pci + 1;
							}
						case _:
					}
				}
				if (recvIfaceDecl != null) {
					var riDecl:IrClassDecl = recvIfaceDecl;
					var isIfaceMethod = false;
					var ifi = 0;
					while (ifi < riDecl.fields.length) {
						switch (riDecl.fields[ifi].kind) {
							case IFKMethod(_):
								if (riDecl.fields[ifi].name == fieldName) {
									isIfaceMethod = true;
									break;
								}
							case IFKVar(_, _):
						}
						ifi = ifi + 1;
					}
					if (isIfaceMethod) {
						var hostId = internPool(riDecl.name + "." + fieldName);
						switch (recv.kind) {
							case ETypeExpr(_) | EField({ kind: ETypeExpr(_) }, _, _):
								cbByte(code, BbcWriter.OP_CONST_UNIT);
							case _:
								lowerExpr(recv, code, allocSlot, loopDepth);
						}
						var iai = 0;
						while (iai < args.length) {
							lowerExpr(args[iai], code, allocSlot, loopDepth);
							iai = iai + 1;
						}
						cbByte(code, BbcWriter.OP_CONST_I32);
						cbU32LE(code, hostId);
						cbByte(code, BbcWriter.OP_CALL);
						cbByte(code, BbcWriter.CALL_HOST);
						cbU32LE(code, args.length + 1);
						cbU32LE(code, hostId);
						return;
					}
				}
				if (isSymbolTableHostCall(recv, recvName, fieldName, qualName) && !fnIndexByName.exists(qualName)) {
					var hostId = internPool(qualName);
					switch (recv.kind) {
						case ETypeExpr(_) | EField({ kind: ETypeExpr(_) }, _, _):
							cbByte(code, BbcWriter.OP_CONST_UNIT);
						case _:
							lowerExpr(recv, code, allocSlot, loopDepth);
					}
					var bai = 0;
					while (bai < args.length) {
						lowerExpr(args[bai], code, allocSlot, loopDepth);
						bai = bai + 1;
					}
					cbByte(code, BbcWriter.OP_CONST_I32);
					cbU32LE(code, hostId);
					cbByte(code, BbcWriter.OP_CALL);
					cbByte(code, BbcWriter.CALL_HOST);
					cbU32LE(code, args.length + 1);
					cbU32LE(code, hostId);
					return;
				}
				var recvIfaceName:Null<String> = switch (recv.ty) {
					case TInterface(n, _): n;
					case _: null;
				};
				if (recvIfaceName != null && !fnIndexByName.exists(qualName)) {
					var riName:String = recvIfaceName;
					var ifaceIdx = internIfaceTypeIdx(riName);
					var methodIdx = internIfaceMethodIdx(riName, fieldName);
					var iai = 0;
					while (iai < args.length) {
						lowerExpr(args[iai], code, allocSlot, loopDepth);
						iai = iai + 1;
					}
					lowerExpr(recv, code, allocSlot, loopDepth);
					cbByte(code, BbcWriter.OP_INTERFACE_CALL);
					cbU32LE(code, ifaceIdx);
					cbU32LE(code, methodIdx);
					return;
				}
			case _:
		}

		var pushRecvFirst = false;
		var callArgCount = args.length;
		var preResolvedRecv:Null<IrExpr> = null;
		var preResolvedFnIdx:Null<Int> = null;
		var preResolvedRecvName:Null<String> = null;
		switch (callee.kind) {
			case EField(recv, fieldName, _):
				var isSuperRecv = switch (recv.kind) { case EConst(ICSuper): true; case _: false; };
				var recvName:Null<String> = null;
				if (isSuperRecv) {
					if (currentClass != null && currentClass.superClass != null) {
						recvName = switch (currentClass.superClass) {
							case TClass(sn, _): sn;
							case _: null;
						};
					} else {
						setError("INVALID_SUPER", "super method call without base class: " + fieldName, span);
						return;
					}
				} else {
					recvName = resolveReceiverTypeName(recv);
				}
				preResolvedRecvName = recvName;
				if (recvName != null) {
					var rn:String = recvName;
					var resolved = resolveQualifiedFn(rn, fieldName);
					if (resolved != null) {
						preResolvedFnIdx = resolved.idx;
						if (instanceFnSet.exists(resolved.key)) {
							pushRecvFirst = true;
							preResolvedRecv = recv;
							callArgCount = args.length + 1;
						}
					}
				}
			case _:
		}
		if (pushRecvFirst && preResolvedRecv != null) {
			switch (preResolvedRecv.kind) {
				case ETypeExpr(_):
					cbByte(code, BbcWriter.OP_CONST_UNIT);
				case _:
					lowerExpr(preResolvedRecv, code, allocSlot, loopDepth);
			}
		}
		var calleeInoutMask = 0;
		var targetInoutFnIdx:Null<Int> = preResolvedFnIdx;
		if (targetInoutFnIdx == null) {
			switch (callee.kind) {
				case ETypeExpr(fullName):
					targetInoutFnIdx = resolveTypeExprFn(fullName);
				case _:
			}
		}
		if (targetInoutFnIdx != null) {
			var tIdx:Int = targetInoutFnIdx;
			var mOpt = autoInoutMaskByFnIdx.get(tIdx);
			if (mOpt != null) calleeInoutMask = mOpt;
		}
		var inoutFieldWritebacks:Array<{ tmpObj:Int, fName:String, tmpArr:Int }> = [];
		var ai = 0;
		while (ai < args.length) {
			var paramSlot = (pushRecvFirst ? 1 : 0) + ai;
			if (calleeInoutMask != 0 && paramSlot < 31 && ((calleeInoutMask >>> paramSlot) & 1) != 0) {
				switch (args[ai].kind) {
					case ELocal(tv):
						cbByte(code, BbcWriter.OP_CONST_I32);
						cbU32LE(code, allocSlot(tv.id));
					case EField(obj, fName, _):
						var tmpObj = allocSlot(allocTempVarId());
						var tmpArr = allocSlot(allocTempVarId());
						lowerExpr(obj, code, allocSlot, loopDepth);
						cbByte(code, BbcWriter.OP_LOCAL_LET);
						cbU32LE(code, tmpObj);
						cbByte(code, BbcWriter.OP_LOCAL_GET);
						cbU32LE(code, tmpObj);
						cbByte(code, BbcWriter.OP_FIELD_GET);
						cbU32LE(code, internPool(fName));
						cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, fName));
						cbByte(code, BbcWriter.OP_LOCAL_LET);
						cbU32LE(code, tmpArr);
						cbByte(code, BbcWriter.OP_CONST_I32);
						cbU32LE(code, tmpArr);
						inoutFieldWritebacks.push({ tmpObj: tmpObj, fName: fName, tmpArr: tmpArr });
					case _:
						var tmpVal = allocSlot(allocTempVarId());
						lowerExpr(args[ai], code, allocSlot, loopDepth);
						cbByte(code, BbcWriter.OP_LOCAL_LET);
						cbU32LE(code, tmpVal);
						cbByte(code, BbcWriter.OP_CONST_I32);
						cbU32LE(code, tmpVal);
				}
			} else {
				lowerExpr(args[ai], code, allocSlot, loopDepth);
			}
			ai = ai + 1;
		}
		var callKind = BbcWriter.CALL_DIRECT;
		switch (callee.kind) {
			case EField(_, fieldName, _):
				if (preResolvedFnIdx == null) {
					switch (callee.ty) {
						case TFn(_, _) | TNull(TFn(_, _)):
							callKind = BbcWriter.CALL_INDIRECT;
							lowerExpr(callee, code, allocSlot, loopDepth);
						case _:
							setError("UNRESOLVED_CALLEE", "unresolved qualified callee: " + (preResolvedRecvName != null ? preResolvedRecvName + "." : "") + fieldName, span);
							return;
					}
				} else {
					var fnIdx:Int = preResolvedFnIdx;
					cbByte(code, BbcWriter.OP_LAMBDA);
					cbByte(code, BbcWriter.LAMBDA_FN_REF);
					cbU32LE(code, fnIdx);
				}
			case ELocal(v):
				callKind = BbcWriter.CALL_INDIRECT;
				cbByte(code, BbcWriter.OP_LOCAL_GET);
				cbU32LE(code, allocSlot(v.id));
			case ETypeExpr(fullName):
				var looked = resolveTypeExprFn(fullName);
				if (looked == null) {
					setError("UNRESOLVED_CALLEE", "unresolved callee: " + fullName, span);
					return;
				}
				var fnIdx:Int = looked;
				cbByte(code, BbcWriter.OP_LAMBDA);
				cbByte(code, BbcWriter.LAMBDA_FN_REF);
				cbU32LE(code, fnIdx);
			case _:
				callKind = BbcWriter.CALL_INDIRECT;
				lowerExpr(callee, code, allocSlot, loopDepth);
		}
		cbByte(code, BbcWriter.OP_CALL);
		cbByte(code, callKind);
		cbU32LE(code, callArgCount);
		cbU32LE(code, 0);
		if (inoutFieldWritebacks.length > 0) {
			var tmpCallRet = allocSlot(allocTempVarId());
			cbByte(code, BbcWriter.OP_LOCAL_LET);
			cbU32LE(code, tmpCallRet);
			var wi = 0;
			while (wi < inoutFieldWritebacks.length) {
				var wb = inoutFieldWritebacks[wi];
				cbByte(code, BbcWriter.OP_LOCAL_GET);
				cbU32LE(code, wb.tmpObj);
				cbByte(code, BbcWriter.OP_LOCAL_GET);
				cbU32LE(code, wb.tmpArr);
				cbByte(code, BbcWriter.OP_FIELD_SET);
				cbU32LE(code, internPool(wb.fName));
				cbU32LE(code, internBodyString(BbcWriter.CONST_STRING, wb.fName));
				wi = wi + 1;
			}
			cbByte(code, BbcWriter.OP_LOCAL_GET);
			cbU32LE(code, tmpCallRet);
		}
	}

	function resolveQualifiedFn(recvName:String, fieldName:String):Null<{ idx:Int, key:String }> {
		var visited = new HashMap<String, Bool>();
		var cur:Null<String> = recvName;
		while (cur != null && !visited.exists(cur)) {
			var curName:String = cur;
			visited.set(curName, true);
			var qualKey = curName + "." + fieldName;
			var found = fnIndexByName.get(qualKey);
			if (found != null) {
				return { idx: found, key: qualKey };
			}
			var cls = classByName.get(curName);
			if (cls != null && cls.superClass != null) {
				cur = switch (cls.superClass) {
					case TClass(sn, _): sn;
					case _: null;
				};
			} else {
				cur = null;
			}
		}
		var dotSuffix = "." + recvName + "." + fieldName;
		for (k in fnIndexKeys) {
			if (k.length > dotSuffix.length && k.substr(k.length - dotSuffix.length) == dotSuffix) {
				var fIdx = fnIndexByName.get(k);
				if (fIdx != null) {
					return { idx: fIdx, key: k };
				}
			}
		}
		return null;
	}

	function resolveTypeExprFn(fullName:String):Null<Int> {
		var looked = fnIndexByName.get(fullName);
		if (looked != null) return looked;
		var dotSuffix = "." + fullName;
		for (k in fnIndexKeys) {
			if (k.length > dotSuffix.length && k.substr(k.length - dotSuffix.length) == dotSuffix) {
				return fnIndexByName.get(k);
			}
		}
		return null;
	}

	static function exprAlwaysDiverges(expr:IrExpr):Bool {
		return switch (expr.kind) {
			case EReturn(_) | EBreak | EContinue | EThrow(_): true;
			case EBlock(stmts):
				if (stmts.length == 0) false else exprAlwaysDiverges(stmts[stmts.length - 1]);
			case EIf(_, thenBranch, elseBranch):
				if (elseBranch == null) false else exprAlwaysDiverges(thenBranch) && exprAlwaysDiverges(elseBranch);
			case EMeta(meta, inner):
				if (meta.name == BirMeta.PANIC) true else exprAlwaysDiverges(inner);
			case _: false;
		};
	}

	function lowerIf(cond:IrExpr, thenBranch:IrExpr, elseBranch:Null<IrExpr>, code:BbCodeBuf, allocSlot:Int->Int, loopDepth:Int):Void {
		lowerExpr(cond, code, allocSlot, loopDepth);
		var brFalsePos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_BRANCH_FALSE);
		lowerExpr(thenBranch, code, allocSlot, loopDepth);
		var thenPushed = lastExprPushedValue;
		var thenDiverges = exprAlwaysDiverges(thenBranch);
		var jmpEndPos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP);
		var elseStart = code.bytes.length;
		var elsePushed = false;
		var elseDiverges = false;
		if (elseBranch != null) {
			var elseNN:IrExpr = elseBranch;
			lowerExpr(elseNN, code, allocSlot, loopDepth);
			elsePushed = lastExprPushedValue;
			elseDiverges = exprAlwaysDiverges(elseNN);
			if (!thenDiverges && !elseDiverges) {
				if (thenPushed && !elsePushed) {
					cbByte(code, BbcWriter.OP_CONST_UNIT);
					elsePushed = true;
				} else if (!thenPushed && elsePushed) {
					var dropSlot = allocDiscardSlot(allocSlot);
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, dropSlot);
					elsePushed = false;
				}
			}
		} else if (!thenDiverges && thenPushed) {
			cbByte(code, BbcWriter.OP_CONST_UNIT);
			elsePushed = true;
		}
		var endPos = code.bytes.length;
		cbPatchU32LE(code, brFalsePos, elseStart);
		cbPatchU32LE(code, jmpEndPos, endPos);
		if (thenDiverges && !elseDiverges) {
			lastExprPushedValue = elsePushed;
		} else if (elseDiverges && !thenDiverges) {
			lastExprPushedValue = thenPushed;
		} else if (thenDiverges && elseDiverges) {
			lastExprPushedValue = false;
		} else {
			lastExprPushedValue = thenPushed;
		}
	}

	function lowerWhile(cond:IrExpr, body:IrExpr, isDoWhile:Bool, code:BbCodeBuf, allocSlot:Int->Int, loopDepth:Int):Void {
		var ctx:BbLoopCtx = {
			breakPatchOffsets: [],
			continuePatchOffsets: [],
			useStructuredLoop: !isDoWhile
		};
		loopStack.push(ctx);
		var loopStart = code.bytes.length;
		if (isDoWhile) {
			lowerExpr(body, code, allocSlot, loopDepth);
			if (lastExprPushedValue) {
				var dropSlot = allocDiscardSlot(allocSlot);
				cbByte(code, BbcWriter.OP_LOCAL_LET);
				cbU32LE(code, dropSlot);
			}
			var condStart = code.bytes.length;
			lowerExpr(cond, code, allocSlot, loopDepth);
			var brTruePos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_BRANCH_TRUE);
			var loopEnd = code.bytes.length;
			cbPatchU32LE(code, brTruePos, loopStart);
			var bi = 0;
			while (bi < ctx.breakPatchOffsets.length) {
				cbPatchU32LE(code, ctx.breakPatchOffsets[bi], loopEnd);
				bi = bi + 1;
			}
			var ci = 0;
			while (ci < ctx.continuePatchOffsets.length) {
				cbPatchU32LE(code, ctx.continuePatchOffsets[ci], condStart);
				ci = ci + 1;
			}
		} else {
			lowerExpr(cond, code, allocSlot, loopDepth);
			var whileEndPos = cbEmitU32Placeholder(code, BbcWriter.OP_WHILE_LOOP);
			lowerExpr(body, code, allocSlot, loopDepth);
			if (lastExprPushedValue) {
				var dropSlot = allocDiscardSlot(allocSlot);
				cbByte(code, BbcWriter.OP_LOCAL_LET);
				cbU32LE(code, dropSlot);
			}
			var jmpBackPos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP);
			var loopEnd = code.bytes.length;
			cbPatchU32LE(code, whileEndPos, loopEnd);
			cbPatchU32LE(code, jmpBackPos, loopStart);
		}
		loopStack.pop();
	}

	function lowerRangeFor(iterVar:IrVar, startExpr:IrExpr, endExpr:IrExpr, body:IrExpr, code:BbCodeBuf, allocSlot:Int->Int, loopDepth:Int):Void {
		var iterSlot = allocSlot(iterVar.id);
		lowerExpr(startExpr, code, allocSlot, loopDepth - 1);
		cbByte(code, BbcWriter.OP_LOCAL_LET);
		cbU32LE(code, iterSlot);
		if (currentFlowSlotByVarId != null && currentFlowSlotByVarId.exists(iterVar.id)) {
			currentFlowInitVarIds.set(iterVar.id, true);
		}

		// Evaluate loop upper bound once before entering the loop header.
		var endSlot = allocSlot(allocTempVarId());
		lowerExpr(endExpr, code, allocSlot, loopDepth - 1);
		cbByte(code, BbcWriter.OP_LOCAL_LET);
		cbU32LE(code, endSlot);

		var ctx:BbLoopCtx = {
			breakPatchOffsets: [],
			continuePatchOffsets: [],
			useStructuredLoop: false
		};
		loopStack.push(ctx);

		var loopStart = code.bytes.length;
		cbByte(code, BbcWriter.OP_LOCAL_GET);
		cbU32LE(code, iterSlot);
		cbByte(code, BbcWriter.OP_LOCAL_GET);
		cbU32LE(code, endSlot);
		cbByte(code, BbcWriter.OP_BINOP);
		cbByte(code, BbcWriter.BINOP_LT);
		var brFalsePos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_BRANCH_FALSE);

		lowerExpr(body, code, allocSlot, loopDepth);
		if (lastExprPushedValue) {
			var dropSlot = allocDiscardSlot(allocSlot);
			cbByte(code, BbcWriter.OP_LOCAL_LET);
			cbU32LE(code, dropSlot);
		}
		var stepStart = code.bytes.length;
		cbByte(code, BbcWriter.OP_LOCAL_GET);
		cbU32LE(code, iterSlot);
		cbByte(code, BbcWriter.OP_CONST_I32);
		cbU32LE(code, 1);
		cbByte(code, BbcWriter.OP_BINOP);
		cbByte(code, BbcWriter.BINOP_ADD);
		cbByte(code, BbcWriter.OP_LOCAL_SET);
		cbU32LE(code, iterSlot);

		var jmpBackPos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP);
		var loopEnd = code.bytes.length;
		cbPatchU32LE(code, brFalsePos, loopEnd);
		cbPatchU32LE(code, jmpBackPos, loopStart);
		var bi = 0;
		while (bi < ctx.breakPatchOffsets.length) {
			cbPatchU32LE(code, ctx.breakPatchOffsets[bi], loopEnd);
			bi = bi + 1;
		}
		var ci = 0;
		while (ci < ctx.continuePatchOffsets.length) {
			cbPatchU32LE(code, ctx.continuePatchOffsets[ci], stepStart);
			ci = ci + 1;
		}
		loopStack.pop();
	}

	function resolveSwitchEnumTag(subjectTy:IrType, valExpr:IrExpr):Null<Int> {
		var enumName:Null<String> = switch (subjectTy) {
			case TEnum(en, _): en;
			case TNull(inner):
				switch (inner) {
					case TEnum(en, _): en;
					case _: null;
				}
			case _: null;
		};
		if (enumName == null) return null;
		var tagName:Null<String> = switch (valExpr.kind) {
			case EConst(ICString(s)): s;
			case _: null;
		};
		if (tagName == null) return null;
		if (enumName == "Option" || enumName == "std.Option") {
			if (tagName == "None") return 0;
			if (tagName == "Some") return 1;
		}
		if (enumName == "Result" || enumName == "std.Result") {
			if (tagName == "Ok") return 0;
			if (tagName == "Err") return 1;
		}
		return enumCtorTagByName.get(enumName + "." + tagName);
	}

	function isScalarSwitchCaseMatch(subjectTy:IrType, valExpr:IrExpr):Bool {
		var resolved:IrType = switch (subjectTy) {
			case TTypeRef(inner): inner;
			case _: subjectTy;
		};
		return switch ([resolved, valExpr.kind]) {
			case [TInt(w), EConst(ICInt(_))] if (w != 64): true;
			case [TBool, EConst(ICBool(_))]: true;
			case [TFloat(_), EConst(ICFloat(_))]: true;
			case _: false;
		};
	}

	function lowerSwitch(
		subject:IrExpr,
		cases:Array<bir.IrAst.IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		code:BbCodeBuf,
		allocSlot:Int->Int,
		loopDepth:Int
	):Void {
		var scrutSlot = allocSlot(allocTempVarId());
		lowerExpr(subject, code, allocSlot, loopDepth);
		cbByte(code, BbcWriter.OP_LOCAL_LET);
		cbU32LE(code, scrutSlot);

		var firstFallthroughPushed:Null<Bool> = null;
		var endJumps:Array<Int> = [];
		var ci = 0;
		while (ci < cases.length) {
			var c = cases[ci];
			var matchJumps:Array<Int> = [];
			var vi = 0;
			while (vi < c.values.length) {
				var enumTag = resolveSwitchEnumTag(subject.ty, c.values[vi]);
				cbByte(code, BbcWriter.OP_LOCAL_GET);
				cbU32LE(code, scrutSlot);
				if (enumTag != null) {
					cbByte(code, BbcWriter.OP_MATCH_VARIANT);
					cbU32LE(code, 0);
					cbByte(code, BbcWriter.OP_CONST_I32);
					cbU32LE(code, enumTag);
					cbByte(code, BbcWriter.OP_BINOP);
					cbByte(code, BbcWriter.BINOP_EQ);
					matchJumps.push(cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_BRANCH_TRUE));
				} else if (isScalarSwitchCaseMatch(subject.ty, c.values[vi])) {
					lowerExpr(c.values[vi], code, allocSlot, loopDepth);
					matchJumps.push(cbEmitU32Placeholder(code, BbcWriter.OP_SWITCH_SCALAR));
					cbByte(code, BbcWriter.OP_LOCAL_SET);
					cbU32LE(code, scrutSlot);
				} else {
					lowerExpr(c.values[vi], code, allocSlot, loopDepth);
					cbByte(code, BbcWriter.OP_BINOP);
					cbByte(code, BbcWriter.BINOP_EQ);
					matchJumps.push(cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_BRANCH_TRUE));
				}
				vi = vi + 1;
			}
			var nextCaseJmp = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP);
			var caseBodyStart = code.bytes.length;
			var mi = 0;
			while (mi < matchJumps.length) {
				cbPatchU32LE(code, matchJumps[mi], caseBodyStart);
				mi = mi + 1;
			}
			lowerExpr(c.body, code, allocSlot, loopDepth);
			if (!exprAlwaysDiverges(c.body)) {
				if (firstFallthroughPushed == null) {
					firstFallthroughPushed = lastExprPushedValue;
				} else if (firstFallthroughPushed == true && !lastExprPushedValue) {
					cbByte(code, BbcWriter.OP_CONST_UNIT);
				} else if (firstFallthroughPushed == false && lastExprPushedValue) {
					var dropSlot = allocDiscardSlot(allocSlot);
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, dropSlot);
				}
			}
			endJumps.push(cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP));
			cbPatchU32LE(code, nextCaseJmp, code.bytes.length);
			ci = ci + 1;
		}
		if (defaultBody != null) {
			var defNN:IrExpr = defaultBody;
			lowerExpr(defNN, code, allocSlot, loopDepth);
			if (!exprAlwaysDiverges(defNN)) {
				if (firstFallthroughPushed == null) {
					firstFallthroughPushed = lastExprPushedValue;
				} else if (firstFallthroughPushed == true && !lastExprPushedValue) {
					cbByte(code, BbcWriter.OP_CONST_UNIT);
				} else if (firstFallthroughPushed == false && lastExprPushedValue) {
					var dropSlot = allocDiscardSlot(allocSlot);
					cbByte(code, BbcWriter.OP_LOCAL_LET);
					cbU32LE(code, dropSlot);
				}
			}
		} else if (firstFallthroughPushed == true) {
			cbByte(code, BbcWriter.OP_CONST_UNIT);
		}
		lastExprPushedValue = firstFallthroughPushed == true;
		var endPos = code.bytes.length;
		var ei = 0;
		while (ei < endJumps.length) {
			cbPatchU32LE(code, endJumps[ei], endPos);
			ei = ei + 1;
		}
	}

	function lowerMetaExpr(metaName:String, metaParams:Array<String>, inner:IrExpr, code:BbCodeBuf, allocSlot:Int->Int, loopDepth:Int):Void {
		if (metaName == BirMeta.PANIC) {
			lowerExpr(inner, code, allocSlot, loopDepth);
			cbByte(code, BbcWriter.OP_PANIC);
		} else if (metaName == BirMeta.PANIC_ARITH) {
			// Checked arithmetic fault boundary preserves trap semantics.
			cbByte(code, BbcWriter.OP_FAULT_BOUNDARY);
			cbByte(code, BbcWriter.FAULT_ENTER);
			lowerExpr(inner, code, allocSlot, loopDepth);
			cbByte(code, BbcWriter.OP_FAULT_BOUNDARY);
			cbByte(code, BbcWriter.FAULT_EXIT);
		} else if (metaName == BirMeta.DROP_LOCAL) {
			switch (inner.kind) {
				case ELocal(v):
					if (!currentFlowLiveVarIds.exists(v.id)) {
						cbByte(code, BbcWriter.OP_DROP_LOCAL);
						cbU32LE(code, allocSlot(v.id));
					}
					lastExprPushedValue = false;
				case _:
					lowerExpr(inner, code, allocSlot, loopDepth);
			}
		} else if (metaName == BirMeta.MOVE_LOCAL) {
			switch (inner.kind) {
				case ELocal(v):
					if (currentFlowLiveVarIds.exists(v.id)) {
						// Variable is live in FlowFrame: retain ownership on push and keep slot intact.
						cbByte(code, BbcWriter.OP_LOCAL_GET);
						cbU32LE(code, allocSlot(v.id));
					} else {
						cbByte(code, BbcWriter.OP_MOVE_LOCAL);
						cbU32LE(code, allocSlot(v.id));
					}
				case _:
					lowerExpr(inner, code, allocSlot, loopDepth);
			}
		} else if (metaName == "suspend" || metaName == "await" || metaName == "checkpoint") {
			if (currentFlowFrame != null && currentFlowSlotByVarId != null) {
				var ffNN:IrFlowFrameDesc = currentFlowFrame;
				var fMapNN:HashMap<Int, Int> = currentFlowSlotByVarId;
				var stateIdx = (metaParams.length >= 1) ? Std.parseInt(metaParams[0]) : 0;
				if (stateIdx == null || stateIdx < 0 || stateIdx >= ffNN.stateCount) {
					setError("INVALID_FLOW_FRAME", "invalid suspend state index in FlowFrame", inner.span);
					return;
				}
				var resSlot = allocSlot(allocTempVarId());
				lowerExpr(inner, code, allocSlot, loopDepth);
				cbByte(code, BbcWriter.OP_LOCAL_LET);
				cbU32LE(code, resSlot);

				var liveIds = ffNN.liveVarIdsByState[stateIdx];
				var li = 0;
				while (li < liveIds.length) {
					var lid = liveIds[li];
					var arrIdx = fMapNN.get(lid);
					if (arrIdx != null) {
						cbByte(code, BbcWriter.OP_MOVE_LOCAL);
						cbU32LE(code, currentFlowFrameSlot);
						cbByte(code, BbcWriter.OP_CONST_I32);
						cbU32LE(code, arrIdx);
						cbByte(code, BbcWriter.OP_LOCAL_GET);
						cbU32LE(code, allocSlot(lid));
						cbByte(code, BbcWriter.OP_INDEX_SET);
						cbByte(code, BbcWriter.OP_LOCAL_SET);
						cbU32LE(code, currentFlowFrameSlot);
						currentFlowLiveVarIds.set(lid, true);
					}
					li = li + 1;
				}

				cbByte(code, BbcWriter.OP_CONST_I32);
				cbU32LE(code, stateIdx + 1);
				cbByte(code, BbcWriter.OP_LOCAL_SET);
				cbU32LE(code, currentFlowStateSlot);
				cbByte(code, BbcWriter.OP_MOVE_LOCAL);
				cbU32LE(code, currentFlowFrameSlot);
				cbByte(code, BbcWriter.OP_CONST_I32);
				cbU32LE(code, 0);
				cbByte(code, BbcWriter.OP_LOCAL_GET);
				cbU32LE(code, currentFlowStateSlot);
				cbByte(code, BbcWriter.OP_INDEX_SET);
				cbByte(code, BbcWriter.OP_LOCAL_SET);
				cbU32LE(code, currentFlowFrameSlot);

				var dispatchPatch = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP);
				currentFlowDispatchPatches.push(dispatchPatch);
				currentFlowResumeSites.push({stateIdx: stateIdx, resumePc: code.bytes.length});

				cbByte(code, BbcWriter.OP_LOCAL_GET);
				cbU32LE(code, resSlot);
			} else {
				lowerExpr(inner, code, allocSlot, loopDepth);
			}
		} else if (metaName == BirMeta.FAULT_BOUNDARY) {
			// Flat .bbc wire protocol: u8 FAULT_ENTER, body, u8 FAULT_EXIT.
			// On recoverable fault, VM pushes i32 fault code and jumps to exitPc + 1.
			cbByte(code, BbcWriter.OP_FAULT_BOUNDARY);
			cbByte(code, BbcWriter.FAULT_ENTER);
			lowerExpr(inner, code, allocSlot, loopDepth);
			cbByte(code, BbcWriter.OP_FAULT_BOUNDARY);
			cbByte(code, BbcWriter.FAULT_EXIT);
			lastExprPushedValue = false;
		} else if (metaName == BirMeta.DECIMAL128) {
			switch (inner.kind) {
				case EConst(ICString(s)):
					emitDecimal128(s, code);
				case _:
					lowerExpr(inner, code, allocSlot, loopDepth);
			}
		} else if (metaName == BirMeta.MATCH_VARIANT || metaName == BirMeta.MATCH_VARIANT_PARAM) {
			switch (inner.kind) {
				case EEnumIndex(valExpr):
					lowerExpr(valExpr, code, allocSlot, loopDepth);
					cbByte(code, BbcWriter.OP_MATCH_VARIANT);
					cbU32LE(code, 0);
				case EEnumParameter(valExpr, _, _, paramIdx):
					lowerExpr(valExpr, code, allocSlot, loopDepth);
					cbByte(code, BbcWriter.OP_TUPLE_GET);
					cbU32LE(code, paramIdx);
				case _:
					lowerExpr(inner, code, allocSlot, loopDepth);
			}
			lastExprPushedValue = false;
		} else if (metaName == BirMeta.PROPAGATE) {
			switch (inner.kind) {
				case EIf(cond, thenB, elseB):
					lowerPropagateCond(cond, code, allocSlot, loopDepth);
					var falseJmp = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_BRANCH_FALSE);
					lowerExpr(thenB, code, allocSlot, loopDepth);
					var endJmp = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP);
					cbPatchU32LE(code, falseJmp, code.bytes.length);
					if (elseB != null) {
						var elseNN:IrExpr = elseB;
						switch (elseNN.kind) {
							case EEnumParameter(valExpr, _, _, paramIdx):
								lowerExpr(valExpr, code, allocSlot, loopDepth);
								cbByte(code, BbcWriter.OP_TUPLE_GET);
								cbU32LE(code, paramIdx);
							case _:
								lowerExpr(elseNN, code, allocSlot, loopDepth);
						}
					} else {
						cbByte(code, BbcWriter.OP_CONST_UNIT);
					}
					cbPatchU32LE(code, endJmp, code.bytes.length);
				case _:
					lowerExpr(inner, code, allocSlot, loopDepth);
			}
		} else if (metaName == BirMeta.DEFER) {
			// Defer body is already emitted in LIFO order at every exit site by TyperLowerSync.
			// Emit unit at the registration point so the body does not execute early.
			cbByte(code, BbcWriter.OP_CONST_UNIT);
		} else {
			lowerExpr(inner, code, allocSlot, loopDepth);
		}
	}

	function lowerPropagateCond(cond:IrExpr, code:BbCodeBuf, allocSlot:Int->Int, loopDepth:Int):Void {
		switch (cond.kind) {
			case EBinOp(op, lhs, rhs):
				switch (lhs.kind) {
					case EEnumIndex(valExpr):
						var opTag = resolveBinopTag(op, cond.span);
						if (emitErr != null) return;
						lowerExpr(valExpr, code, allocSlot, loopDepth);
						cbByte(code, BbcWriter.OP_MATCH_VARIANT);
						cbU32LE(code, 0);
						lowerExpr(rhs, code, allocSlot, loopDepth);
						cbByte(code, BbcWriter.OP_BINOP);
						cbByte(code, opTag);
					case _:
						lowerExpr(cond, code, allocSlot, loopDepth);
				}
			case _:
				lowerExpr(cond, code, allocSlot, loopDepth);
		}
	}

	function encodeDataSection():Bytes {
		var buf = new BytesBuffer();
		BbcWriter.writeU32LE(buf, dataTables.length);
		var i = 0;
		while (i < dataTables.length) {
			var dt = dataTables[i];
			var nameBytes = Bytes.ofString(dt.name);
			BbcWriter.writeU32LE(buf, nameBytes.length);
			buf.add(nameBytes);
			var kindTag = switch (dt.kind) {
				case DKInts: 1;
				case DKStrings: 2;
				case DKFloats: 3;
				case DKBytes: 4;
			};
			buf.addByte(kindTag);
			BbcWriter.writeU32LE(buf, dt.declOrder >= 0 ? dt.declOrder : i);
			var payload = IrDataTableUtil.payloadBytes(dt);
			BbcWriter.writeU32LE(buf, payload.length);
			buf.add(payload);
			i = i + 1;
		}
		return buf.getBytes();
	}

	function assembleContainer(moduleNameIdx:Int, smapFile:String):Result<BbcEmitResult, BirToBbcError> {
		// Encode META (0x0001)
		var metaBuf = new BytesBuffer();
		BbcWriter.writeU32LE(metaBuf, moduleNameIdx);
		BbcWriter.writeU32LE(metaBuf, metaDecls.length);
		var i = 0;
		while (i < metaDecls.length) {
			var md = metaDecls[i];
			BbcWriter.writeU32LE(metaBuf, md.declOrder);
			metaBuf.addByte(md.declKind & 0xFF);
			BbcWriter.writeU32LE(metaBuf, md.namePoolIdx);
			BbcWriter.writeU16LE(metaBuf, md.capFlags);
			metaBuf.addByte(md.isPub & 0xFF);
			i = i + 1;
		}
		var typeFnEntries:Array<BbcMetaTypeFnEntry> = [];
		i = 0;
		while (i < typeFnSpecs.length) {
			var tf = typeFnSpecs[i];
			typeFnEntries.push({
				namePoolIdx: internPool(tf.name),
				irDigest: BbcWriter.sha256Prefix16Bytes([Bytes.ofString(tf.name + ":" + tf.paramCount + ":" + tf.irCanonical)]),
				isExported: tf.isExported ? 1 : 0,
				paramCount: tf.paramCount
			});
			i = i + 1;
		}
		var dataDigestEntries:Array<BbcMetaDataDigestEntry> = [];
		i = 0;
		while (i < dataTables.length) {
			var dt = dataTables[i];
			if (dt.isExported) {
				dataDigestEntries.push({
					namePoolIdx: internPool(dt.name),
					digest: BbcWriter.sha256Prefix16Bytes([IrDataTableUtil.payloadBytes(dt)])
				});
			}
			i = i + 1;
		}
		switch (BbcWriter.writeMetaTrailer(
			metaBuf,
			BbcWriter.computeCompilerSemanticsDigest(compilerSemanticsVersion),
			BbcWriter.computeTypeVmConfigDigest(typeVmMaxRecursionDepth, typeVmMaxFuel, typeVmMaxCacheEntries, typeVmMaxKeyLength),
			typeFnEntries,
			dataDigestEntries
		)) {
			case Ok(_):
			case Err(msg):
				setError("META_TRAILER_FAILED", msg, {fileIdx: 0, start: 0, end: 0, line: 1, col: 1});
				var err:BirToBbcError = emitErr != null ? emitErr : {code: "META_TRAILER_FAILED", message: msg, line: 1, col: 1};
				return Err(err);
		}
		var metaBytes = metaBuf.getBytes();

		// Encode POOL (0x0002)
		var poolBuf = new BytesBuffer();
		BbcWriter.writeU32LE(poolBuf, poolStrings.length);
		i = 0;
		while (i < poolStrings.length) {
			var sb = Bytes.ofString(poolStrings[i]);
			BbcWriter.writeU32LE(poolBuf, sb.length);
			poolBuf.add(sb);
			i = i + 1;
		}
		BbcWriter.writeU32LE(poolBuf, sigDescs.length);
		i = 0;
		while (i < sigDescs.length) {
			var sd = sigDescs[i];
			poolBuf.addByte(sd.kind & 0xFF);
			BbcWriter.writeU32LE(poolBuf, sd.nameIdx);
			BbcWriter.writeU32LE(poolBuf, sd.detailIdx);
			i = i + 1;
		}
		var poolBytes = poolBuf.getBytes();

		// Encode BODY (0x0003)
		var bodyBuf = new BytesBuffer();
		BbcWriter.writeU32LE(bodyBuf, bodyConsts.length);
		i = 0;
		while (i < bodyConsts.length) {
			var bc = bodyConsts[i];
			bodyBuf.addByte(bc.kind & 0xFF);
			BbcWriter.writeU32LE(bodyBuf, bc.data.length);
			bodyBuf.add(bc.data);
			i = i + 1;
		}
		BbcWriter.writeU32LE(bodyBuf, fnBodies.length);
		i = 0;
		while (i < fnBodies.length) {
			var fb = fnBodies[i];
			BbcWriter.writeU32LE(bodyBuf, fb.fnIdx);
			BbcWriter.writeU32LE(bodyBuf, fb.localCount);
			BbcWriter.writeU32LE(bodyBuf, fb.inoutMask);
			BbcWriter.writeU32LE(bodyBuf, fb.code.length);
			bodyBuf.add(fb.code);
			i = i + 1;
		}
		var bodyBytes = bodyBuf.getBytes();

		// Build section list in strict order
		var sections:Array<BbSection> = [
			{id: BbcWriter.SEC_META, flags: 0, payload: metaBytes},
			{id: BbcWriter.SEC_POOL, flags: 0, payload: poolBytes},
			{id: BbcWriter.SEC_BODY, flags: 0, payload: bodyBytes}
		];

		var headerFlags = 0;
		if (untrustedPlugin) {
			headerFlags = headerFlags | BbcWriter.FLAG_UNTRUSTED_PLUGIN;
		}
		var emitSmap = includeSmap && smapEntries.length > 0;
		if (emitSmap) {
			headerFlags = headerFlags | BbcWriter.FLAG_HAS_DEBUG_SMAP;
			var smapBuf = new BytesBuffer();
			var fBytes = Bytes.ofString(smapFile);
			BbcWriter.writeU32LE(smapBuf, fBytes.length);
			smapBuf.add(fBytes);
			BbcWriter.writeU32LE(smapBuf, smapEntries.length);
			i = 0;
			while (i < smapEntries.length) {
				var se = smapEntries[i];
				smapBuf.addByte(se.kind & 0xFF);
				BbcWriter.writeU32LE(smapBuf, se.itemIdx);
				BbcWriter.writeU32LE(smapBuf, se.line);
				BbcWriter.writeU32LE(smapBuf, se.col);
				i = i + 1;
			}
			sections.push({id: BbcWriter.SEC_SMAP, flags: BbcWriter.SEC_FLAG_OPTIONAL, payload: smapBuf.getBytes()});
		}

		if (dataTables.length > 0) {
			sections.push({id: BbcWriter.SEC_DATA, flags: BbcWriter.SEC_FLAG_OPTIONAL, payload: encodeDataSection()});
		}

		var dirEnd = BbcWriter.HEADER_SIZE + BbcWriter.DIR_ENTRY_SIZE * sections.length;
		var cursor = dirEnd;
		var offsets:Array<Int> = [];
		i = 0;
		while (i < sections.length) {
			offsets.push(cursor);
			cursor = BbcWriter.align4(cursor + sections[i].payload.length);
			i = i + 1;
		}

		var out = new BytesBuffer();
		out.addByte(BbcWriter.MAGIC_0);
		out.addByte(BbcWriter.MAGIC_1);
		out.addByte(BbcWriter.MAGIC_2);
		out.addByte(BbcWriter.MAGIC_3);
		BbcWriter.writeU16LE(out, BbcWriter.FORMAT_VERSION);
		BbcWriter.writeU16LE(out, headerFlags);
		BbcWriter.writeU16LE(out, sections.length);
		BbcWriter.writeU16LE(out, 0);

		i = 0;
		while (i < sections.length) {
			var sec = sections[i];
			BbcWriter.writeU16LE(out, sec.id);
			BbcWriter.writeU16LE(out, sec.flags);
			BbcWriter.writeU32LE(out, offsets[i]);
			BbcWriter.writeU32LE(out, sec.payload.length);
			BbcWriter.writeU32LE(out, 0);
			i = i + 1;
		}

		var written = dirEnd;
		i = 0;
		while (i < sections.length) {
			var sec = sections[i];
			out.add(sec.payload);
			written = written + sec.payload.length;
			var isLast = (i == sections.length - 1);
			if (!isLast) {
				var target = offsets[i + 1];
				while (written < target) {
					out.addByte(0);
					written = written + 1;
				}
			} else {
				var finalTarget = BbcWriter.align4(written);
				while (written < finalTarget) {
					out.addByte(0);
					written = written + 1;
				}
			}
			i = i + 1;
		}

		var signatureHash = BbcWriter.sha256Prefix16Hex([metaBytes, poolBytes]);
		var bodyHash = BbcWriter.sha256Prefix16Hex([bodyBytes]);
		var contentHash = BbcWriter.sha256Prefix16Hex([metaBytes, poolBytes, bodyBytes]);

		return Ok({
			bytes: out.getBytes(),
			signatureHash: signatureHash,
			bodyHash: bodyHash,
			contentHash: contentHash,
			declCount: metaDecls.length,
			fnCount: fnBodies.length,
			poolStringCount: poolStrings.length,
			bodyConstCount: bodyConsts.length,
			smapEntryCount: smapEntries.length,
			hasSmap: emitSmap
		});
	}

	static function cbByte(code:BbCodeBuf, b:Int):Void {
		code.bytes.push(b & 0xFF);
	}

	static function cbU32LE(code:BbCodeBuf, v:Int):Void {
		code.bytes.push(v & 0xFF);
		code.bytes.push((v >>> 8) & 0xFF);
		code.bytes.push((v >>> 16) & 0xFF);
		code.bytes.push((v >>> 24) & 0xFF);
	}

	static function cbF32LE(code:BbCodeBuf, v:Float):Void {
		var bits = Math.isNaN(v) ? 0x7FC00000 : FPHelper.floatToI32(v);
		cbU32LE(code, bits);
	}

	static function cbF64LE(code:BbCodeBuf, v:Float):Void {
		if (Math.isNaN(v)) {
			cbU32LE(code, 0x00000000);
			cbU32LE(code, 0x7FF80000);
			return;
		}
		var i64 = FPHelper.doubleToI64(v);
		cbU32LE(code, i64.low);
		cbU32LE(code, i64.high);
	}

	static function cbEmitU32Placeholder(code:BbCodeBuf, op:Int):Int {
		cbByte(code, op);
		var pos = code.bytes.length;
		cbU32LE(code, 0);
		return pos;
	}

	static function cbEmitJumpPlaceholder(code:BbCodeBuf, op:Int, branchKind:Int):Int {
		cbByte(code, op);
		cbByte(code, branchKind);
		var pos = code.bytes.length;
		cbU32LE(code, 0);
		return pos;
	}

	static function cbPatchU32LE(code:BbCodeBuf, pos:Int, v:Int):Void {
		code.bytes[pos] = v & 0xFF;
		code.bytes[pos + 1] = (v >>> 8) & 0xFF;
		code.bytes[pos + 2] = (v >>> 16) & 0xFF;
		code.bytes[pos + 3] = (v >>> 24) & 0xFF;
	}

	static function cbToBytes(code:BbCodeBuf):Bytes {
		var buf = new BytesBuffer();
		var i = 0;
		while (i < code.bytes.length) {
			buf.addByte(code.bytes[i]);
			i = i + 1;
		}
		return buf.getBytes();
	}

	function resolveBinopTag(op:IrBinOp, span:IrSpan):Int {
		switch (op) {
			case BOAdd: return BbcWriter.BINOP_ADD;
			case BOSub: return BbcWriter.BINOP_SUB;
			case BOMul: return BbcWriter.BINOP_MUL;
			case BODiv: return BbcWriter.BINOP_DIV;
			case BOMod: return BbcWriter.BINOP_REM;
			case BOEq: return BbcWriter.BINOP_EQ;
			case BONotEq: return BbcWriter.BINOP_NE;
			case BOLt: return BbcWriter.BINOP_LT;
			case BOLtEq: return BbcWriter.BINOP_LE;
			case BOGt: return BbcWriter.BINOP_GT;
			case BOGtEq: return BbcWriter.BINOP_GE;
			case BOAnd: return BbcWriter.BINOP_BIT_AND;
			case BOOr: return BbcWriter.BINOP_BIT_OR;
			case BOXor: return BbcWriter.BINOP_BIT_XOR;
			case BOShl: return BbcWriter.BINOP_SHL;
			case BOShr: return BbcWriter.BINOP_SHR;
			case BOUShr: return BbcWriter.BINOP_USHR;
			case BOInterval: return BbcWriter.BINOP_RANGE;
			case BOAssign | BOAssignOp(_) | BOBoolAnd | BOBoolOr | BOArrow:
				setError("UNSUPPORTED_BINOP", "unsupported binary operator for OP_BINOP", span);
				return -1;
		}
	}

	static function isUInt64Name(name:String):Bool {
		return name == "UInt64" || name == "std.UInt64" || name == "beep.UInt64" || name == "u64";
	}

	static function isInt64Name(name:String):Bool {
		return name == "Int64" || name == "std.Int64" || name == "beep.Int64" || name == "i64";
	}

	function isCatchAllType(ty:IrType):Bool {
		return switch (ty) {
			case TError | TParam(_): true;
			case TClass(n, _): n == "Dynamic" || n == "Any" || n == "std.Any" || n == "beep.Any";
			case TTypeRef(inner): isCatchAllType(inner);
			case _: false;
		};
	}

	function lowerTry(body:IrExpr, catches:Array<bir.IrAst.IrCatch>, code:BbCodeBuf, allocSlot:Int->Int, loopDepth:Int):Void {
		if (catches.length == 0) {
			lowerExpr(body, code, allocSlot, loopDepth);
			return;
		}
		var caughtFlagSlot = allocSlot(allocTempVarId());
		var tryResultSlot = allocSlot(allocTempVarId());
		var exitKindSlot = allocSlot(allocTempVarId());
		var retValSlot = allocSlot(allocTempVarId());

		cbByte(code, BbcWriter.OP_CONST_BOOL);
		cbByte(code, 0);
		cbByte(code, BbcWriter.OP_LOCAL_LET);
		cbU32LE(code, caughtFlagSlot);

		cbByte(code, BbcWriter.OP_CONST_I32);
		cbU32LE(code, 0);
		cbByte(code, BbcWriter.OP_LOCAL_LET);
		cbU32LE(code, exitKindSlot);

		var tryCtx:BbTryCtx = {
			loopDepth: loopStack.length,
			exitKindSlot: exitKindSlot,
			retValSlot: retValSlot,
			exitPatchOffsets: [],
			hasReturnExit: false,
			hasBreakExit: false,
			hasContinueExit: false
		};
		tryStack.push(tryCtx);

		cbByte(code, BbcWriter.OP_FAULT_BOUNDARY);
		cbByte(code, BbcWriter.FAULT_ENTER);

		cbByte(code, BbcWriter.OP_CONST_BOOL);
		cbByte(code, 1);
		cbByte(code, BbcWriter.OP_LOCAL_LET);
		cbU32LE(code, caughtFlagSlot);

		lowerExpr(body, code, allocSlot, loopDepth);
		var bodyPushed = lastExprPushedValue;
		if (bodyPushed) {
			cbByte(code, BbcWriter.OP_LOCAL_LET);
			cbU32LE(code, tryResultSlot);
		}

		// Non-local exits (return/break/continue) from inside try jump here so
		// the single paired FAULT_EXIT runs before unwinding out of the try.
		var poppedTry = tryStack.pop();
		if (poppedTry != null) {
			tryCtx = poppedTry;
		}
		var exitLabel = code.bytes.length;
		var ei = 0;
		while (ei < tryCtx.exitPatchOffsets.length) {
			cbPatchU32LE(code, tryCtx.exitPatchOffsets[ei], exitLabel);
			ei = ei + 1;
		}

		cbByte(code, BbcWriter.OP_CONST_BOOL);
		cbByte(code, 0);
		cbByte(code, BbcWriter.OP_LOCAL_LET);
		cbU32LE(code, caughtFlagSlot);

		cbByte(code, BbcWriter.OP_FAULT_BOUNDARY);
		cbByte(code, BbcWriter.FAULT_EXIT);

		// Dispatch non-local exit kinds after FAULT_EXIT has balanced the fault stack.
		if (tryCtx.hasReturnExit) {
			cbByte(code, BbcWriter.OP_LOCAL_GET);
			cbU32LE(code, exitKindSlot);
			cbByte(code, BbcWriter.OP_CONST_I32);
			cbU32LE(code, 1);
			cbByte(code, BbcWriter.OP_BINOP);
			cbByte(code, BbcWriter.BINOP_EQ);
			var notRetPos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_BRANCH_FALSE);
			cbByte(code, BbcWriter.OP_LOCAL_GET);
			cbU32LE(code, retValSlot);
			if (tryStack.length > 0) {
				var outerRetTry = tryStack[tryStack.length - 1];
				cbByte(code, BbcWriter.OP_LOCAL_LET);
				cbU32LE(code, outerRetTry.retValSlot);
				cbByte(code, BbcWriter.OP_CONST_I32);
				cbU32LE(code, 1);
				cbByte(code, BbcWriter.OP_LOCAL_LET);
				cbU32LE(code, outerRetTry.exitKindSlot);
				outerRetTry.hasReturnExit = true;
				var outerRetPos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP);
				outerRetTry.exitPatchOffsets.push(outerRetPos);
				tryStack[tryStack.length - 1] = outerRetTry;
			} else {
				emitFlowFrameCleanup(code, allocSlot);
				cbByte(code, BbcWriter.OP_RETURN_EXPR);
			}
			cbPatchU32LE(code, notRetPos, code.bytes.length);
		}
		if (tryCtx.hasBreakExit && loopStack.length > 0) {
			cbByte(code, BbcWriter.OP_LOCAL_GET);
			cbU32LE(code, exitKindSlot);
			cbByte(code, BbcWriter.OP_CONST_I32);
			cbU32LE(code, 2);
			cbByte(code, BbcWriter.OP_BINOP);
			cbByte(code, BbcWriter.BINOP_EQ);
			var notBrkPos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_BRANCH_FALSE);
			if (tryStack.length > 0 && tryStack[tryStack.length - 1].loopDepth >= loopStack.length) {
				var outerBrkTry = tryStack[tryStack.length - 1];
				cbByte(code, BbcWriter.OP_CONST_I32);
				cbU32LE(code, 2);
				cbByte(code, BbcWriter.OP_LOCAL_LET);
				cbU32LE(code, outerBrkTry.exitKindSlot);
				outerBrkTry.hasBreakExit = true;
				var outerBrkPos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP);
				outerBrkTry.exitPatchOffsets.push(outerBrkPos);
				tryStack[tryStack.length - 1] = outerBrkTry;
			} else {
				var bCtx = loopStack[loopStack.length - 1];
				if (bCtx.useStructuredLoop) {
					cbByte(code, BbcWriter.OP_BREAK);
					cbU32LE(code, 0);
				} else {
					var bPos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP);
					bCtx.breakPatchOffsets.push(bPos);
				}
			}
			cbPatchU32LE(code, notBrkPos, code.bytes.length);
		}
		if (tryCtx.hasContinueExit && loopStack.length > 0) {
			cbByte(code, BbcWriter.OP_LOCAL_GET);
			cbU32LE(code, exitKindSlot);
			cbByte(code, BbcWriter.OP_CONST_I32);
			cbU32LE(code, 3);
			cbByte(code, BbcWriter.OP_BINOP);
			cbByte(code, BbcWriter.BINOP_EQ);
			var notCntPos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_BRANCH_FALSE);
			if (tryStack.length > 0 && tryStack[tryStack.length - 1].loopDepth >= loopStack.length) {
				var outerCntTry = tryStack[tryStack.length - 1];
				cbByte(code, BbcWriter.OP_CONST_I32);
				cbU32LE(code, 3);
				cbByte(code, BbcWriter.OP_LOCAL_LET);
				cbU32LE(code, outerCntTry.exitKindSlot);
				outerCntTry.hasContinueExit = true;
				var outerCntPos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP);
				outerCntTry.exitPatchOffsets.push(outerCntPos);
				tryStack[tryStack.length - 1] = outerCntTry;
			} else {
				var cCtx = loopStack[loopStack.length - 1];
				if (cCtx.useStructuredLoop) {
					cbByte(code, BbcWriter.OP_CONTINUE);
					cbU32LE(code, 0);
				} else {
					var cPos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP);
					cCtx.continuePatchOffsets.push(cPos);
				}
			}
			cbPatchU32LE(code, notCntPos, code.bytes.length);
		}

		cbByte(code, BbcWriter.OP_LOCAL_GET);
		cbU32LE(code, caughtFlagSlot);
		var brNormalPos = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_BRANCH_FALSE);

		var catchEndPatches:Array<Int> = [];
		if (catches.length == 1) {
			var firstCatch = catches[0];
			var catchSlot = allocSlot(firstCatch.local.id);
			cbByte(code, BbcWriter.OP_LOCAL_LET);
			cbU32LE(code, catchSlot);
			lowerExpr(firstCatch.body, code, allocSlot, loopDepth);
			catchEndPatches.push(cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP));
		} else {
			var thrownSlot = allocSlot(allocTempVarId());
			cbByte(code, BbcWriter.OP_LOCAL_LET);
			cbU32LE(code, thrownSlot);
			var hasCatchAll = false;
			var ci = 0;
			while (ci < catches.length) {
				var c = catches[ci];
				var isWild = isCatchAllType(c.local.ty);
				var nextCatchPatch = -1;
				if (!isWild) {
					var tyName = formatIrType(c.local.ty);
					var tyStrIdx = internBodyString(BbcWriter.CONST_STRING, tyName);
					cbByte(code, BbcWriter.OP_LOCAL_GET);
					cbU32LE(code, thrownSlot);
					cbByte(code, BbcWriter.OP_CONST_STRING);
					cbU32LE(code, tyStrIdx);
					cbByte(code, BbcWriter.OP_BINOP);
					cbByte(code, BbcWriter.BINOP_IS);
					nextCatchPatch = cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_BRANCH_FALSE);
				} else {
					hasCatchAll = true;
				}
				var catchSlot = allocSlot(c.local.id);
				cbByte(code, BbcWriter.OP_LOCAL_GET);
				cbU32LE(code, thrownSlot);
				cbByte(code, BbcWriter.OP_LOCAL_LET);
				cbU32LE(code, catchSlot);
				lowerExpr(c.body, code, allocSlot, loopDepth);
				catchEndPatches.push(cbEmitJumpPlaceholder(code, BbcWriter.OP_IF_EXPR, BbcWriter.IF_JUMP));
				if (nextCatchPatch >= 0) {
					cbPatchU32LE(code, nextCatchPatch, code.bytes.length);
				}
				if (isWild) {
					break;
				}
				ci = ci + 1;
			}
			if (!hasCatchAll) {
				cbByte(code, BbcWriter.OP_LOCAL_GET);
				cbU32LE(code, thrownSlot);
				cbByte(code, BbcWriter.OP_FAULT_BOUNDARY);
				cbByte(code, BbcWriter.FAULT_THROW);
			}
		}

		var normalStart = code.bytes.length;
		if (bodyPushed) {
			cbByte(code, BbcWriter.OP_LOCAL_GET);
			cbU32LE(code, tryResultSlot);
		} else {
			cbByte(code, BbcWriter.OP_CONST_UNIT);
		}
		var endPos = code.bytes.length;

		cbPatchU32LE(code, brNormalPos, normalStart);
		var cepi = 0;
		while (cepi < catchEndPatches.length) {
			cbPatchU32LE(code, catchEndPatches[cepi], endPos);
			cepi = cepi + 1;
		}
		lastExprPushedValue = true;
	}

	function resolveCastKindTag(k:CastKind, targetTy:IrType, span:IrSpan):Int {
		switch (k) {
			case CKTransparent | CKArrayBoundary:
				return BbcWriter.CAST_FROM;
			case CKNumericConvert:
				switch (targetTy) {
					case TInt(w):
						return w == 64 ? BbcWriter.CAST_TO_I64_CHECKED : BbcWriter.CAST_TO_I32_CHECKED;
					case TFloat(r):
						return r == FRValue ? BbcWriter.CAST_TO_F32 : BbcWriter.CAST_TO_F64;
					case TAbstract(n, _, _):
						if (isUInt64Name(n)) return BbcWriter.CAST_TO_U64_CHECKED;
						if (isInt64Name(n)) return BbcWriter.CAST_TO_I64_CHECKED;
						setError("UNSUPPORTED_CAST_TARGET", "unsupported numeric cast target: " + formatIrType(targetTy), span);
						return -1;
					case _:
						setError("UNSUPPORTED_CAST_TARGET", "unsupported numeric cast target: " + formatIrType(targetTy), span);
						return -1;
				}
			case CKDowncast:
				switch (targetTy) {
					case TInt(w):
						return w == 64 ? BbcWriter.CAST_TO_I64_CHECKED : BbcWriter.CAST_TO_I32_CHECKED;
					case TFloat(r):
						return r == FRValue ? BbcWriter.CAST_TO_F32 : BbcWriter.CAST_TO_F64;
					case TAbstract(n, _, _):
						if (isUInt64Name(n)) return BbcWriter.CAST_TO_U64_CHECKED;
						if (isInt64Name(n)) return BbcWriter.CAST_TO_I64_CHECKED;
						return BbcWriter.CAST_FROM;
					case _:
						return BbcWriter.CAST_FROM;
				}
		}
	}

	static function formatFnSig(fn:IrFunc):String {
		var parts:Array<String> = [];
		var i = 0;
		while (i < fn.args.length) {
			parts.push(formatIrType(fn.args[i].ty));
			i = i + 1;
		}
		return "fn(" + parts.join(",") + ")->" + formatIrType(fn.retTy);
	}

	static function formatIrType(ty:IrType):String {
		return switch (ty) {
			case TVoid: "Unit";
			case TBool: "Bool";
			case TInt(w): w == 64 ? "Int64" : "Int";
			case TFloat(r): r == FRValue ? "Float32" : "Float";
			case TString: "String";
			case TClass(n, _): n;
			case TInterface(n, _): n;
			case TEnum(n, _): n;
			case TAbstract(n, _, _): n;
			case TTypedef(_, n, _, _): n;
			case TAnon(_, _): "Record";
			case TFn(_, _): "Fn";
			case TParam(info): info.name;
			case TNull(inner): "Option<" + formatIrType(inner) + ">";
			case TTypeRef(inner): formatIrType(inner);
			case TError: "Error";
		};
	}
}
