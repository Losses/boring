package beep;

import std.HashMap;
import beep.Ast;
import beep.Typer;
import beep.TyperEffects;
import beep.TyperMono;
import beep.TyperMono.MonoProgram;
import beep.TyperOwnership;
import beep.TyperSymbols;
import beep.TypeVm;
import bir.BirMeta;
import bir.BirVerify;
import bir.analysis.LivenessMove;
import bir.IrAst.IrBinOp;
import bir.IrAst.IrCatch;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrClassKind;
import bir.IrAst.IrConst;
import bir.IrAst.IrDeferEntryDesc;
import bir.IrAst.IrDeferStackDesc;
import bir.IrAst.IrEnumCtor;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrFunc;
import bir.IrAst.IrMetaEntry;
import bir.IrAst.IrObjectField;
import bir.IrAst.IrSpan;
import bir.IrAst.IrSwitchCase;
import bir.IrAst.IrTypeDecl;
import bir.IrAst.IrTypedefDecl;
import bir.IrAst.IrUnOp;
import bir.IrAst.IrVar;
import bir.IrModule.IrDataTable;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.BirResult;
import bir.IrTypes.CapFlags;
import bir.IrTypes.CastKind;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrFnArg;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeParamInfo;
import bir.IrTypes.OwnershipKind;
import bir.IrTypes.RecordOriginTag;
import bir.IrTypes.ReprRole;
import bir.IrTypes.ResultEscapeKind;
import bir.IrTypes.UseMode;

/**
 * Deterministic error codes for sync Beep lowering to unified bir.IrProgram.
 */
enum LowerSyncErrorCode {
	LSAsyncIsland;
	LSAsyncFlow;
	LSAsyncGraph;
	LSAsyncAwait;
	LSAsyncRace;
	LSAsyncSpawn;
	LSAsyncJoin;
	LSAsyncCancel;
	LSAsyncCheckpoint;
	LSAsyncEmit;
	LSAsyncOnHandler;
	LSMissingTypedModule;
	LSBirVerifyFailed;
	LSLoweringError;
}

typedef LowerSyncError = {
	code:LowerSyncErrorCode,
	message:String,
	span:Span
}

typedef LowerSyncOptions = {
	?dataTables:Array<IrDataTable>,
	?mainModule:Null<String>,
	?mainType:Null<String>,
	?runVerify:Bool
}

private typedef ActiveDefer = {
	id:Int,
	scopeDepth:Int,
	stmt:Stmt,
	lowered:IrExpr,
	capturedVarIds:Array<Int>,
	span:IrSpan
}

private typedef LowerScope = {
	vars:HashMap<String, IrVar>,
	names:Array<String>,
	depth:Int
}

/**
 * Sync lowering pass from typed Beep (SymbolTable + TypedProgram produced by
 * Typer.typeCheck) into a verified unified bir.IrProgram.
 *
 * Strictly rejects async constructs (island, flow, graph, await, race, spawn,
 * join, cancel, checkpoint, emit, @on handlers) with explicit structured errors.
 * Zero imports of runtime execution or bytecode serialization modules.
 */
class TyperLowerSync {
	var symbols:SymbolTable;
	var typed:TypedProgram;
	var errors:Array<LowerSyncError>;
	var nextTypeId:Int;
	var nextVarId:Int;
	var nextDeferId:Int;
	var nextAnonId:Int;
	var implCounter:Int;
	var currentModName:String;
	var currentFileIdx:Int;
	var currentFnKey:String;
	var currentFnRetTy:IrType;
	var activeSelfTy:Null<IrType>;
	var scopes:Array<LowerScope>;
	var loopScopeDepths:Array<Int>;
	var activeDefers:Array<ActiveDefer>;
	var allDeferEntries:Array<IrDeferEntryDesc>;
	var scopeDepth:Int;
	var hasCowInProgram:Bool;
	var hasNonEscapingMutInProgram:Bool;
	var knownTypeNames:HashMap<String, String>;
	var knownEnumNames:HashMap<String, Bool>;
	var knownEnumRecordTypes:HashMap<String, Bool>;
	var knownInterfaceNames:HashMap<String, Bool>;
	var privateTypeNames:HashMap<String, Bool>;
	var knownEnumDecls:HashMap<String, EnumDecl>;
	var builtinEnumDeclCache:HashMap<String, IrEnumDecl>;
	var knownEnumModNames:HashMap<String, String>;
	var knownRecordFields:HashMap<String, HashMap<String, IrType>>;
	var knownRecordFieldKeys:HashMap<String, Array<String>>;
	var knownClassFieldOrder:HashMap<String, Array<String>>;
	var knownRecordTypeParams:HashMap<String, Array<IrTypeParamInfo>>;
	var knownFnTypes:HashMap<String, IrType>;
	var knownConstInits:HashMap<String, Expr>;
	var knownConstTypes:HashMap<String, IrType>;
	var referencedBuiltins:Array<String>;
	var referencedBuiltinEnums:Array<String>;
	var referencedInterfaces:Array<String>;
	var interfacesWithSelfParam:HashMap<String, Bool>;
	var primImplMethods:HashMap<String, { implFull:String, methodName:String, retTy:IrType }>;
	var activeTypeParams:HashMap<String, IrTypeParamInfo>;
	var activeTypeParamNames:Array<String>;
	var unsignedVarIds:HashMap<Int, Bool>;
	var typeVmCtx:Null<TypeVmContext>;
	var monoProgram:Null<MonoProgram>;
	var tyPlusAliasNames:HashMap<String, Bool>;
	var tyPlusAliasShortList:Array<String>;
	var tyPlusAliasDecls:HashMap<String, TypeAliasDecl>;
	var recordOfAliasFallbacks:HashMap<String, IrType>;
	var tyPlusGenericFns:HashMap<String, Bool>;
	var tyPlusGenericFnKeyList:Array<String>;
	var tyPlusGenericFnDecls:HashMap<String, FnDecl>;
	var tyPlusConcreteAliases:HashMap<String, String>;
	var tyPlusConcreteFns:HashMap<String, String>;
	var activeTyPlusAliasNames:HashMap<String, String>;
	var activeTyPlusFnNames:HashMap<String, String>;
	var activeTypeParamOverrides:HashMap<String, IrType>;
	var activeModDecls:Null<Array<IrTypeDecl>>;
	var activeModTopStatics:Null<Array<IrField>>;
	var activeModPack:Array<String>;
	var activeModHasStructDeriveCodec:Bool;
	var activeStructDeriveIfaceFq:Null<String>;
	var activeStructDeriveErrFq:Null<String>;

	function new(symbols:SymbolTable, typed:TypedProgram) {
		this.symbols = symbols;
		this.typed = typed;
		this.errors = [];
		this.typeVmCtx = null;
		this.monoProgram = null;
		this.tyPlusAliasNames = new HashMap<String, Bool>();
		this.tyPlusAliasShortList = [];
		this.tyPlusAliasDecls = new HashMap<String, TypeAliasDecl>();
		this.recordOfAliasFallbacks = new HashMap<String, IrType>();
		this.tyPlusGenericFns = new HashMap<String, Bool>();
		this.tyPlusGenericFnKeyList = [];
		this.tyPlusGenericFnDecls = new HashMap<String, FnDecl>();
		this.tyPlusConcreteAliases = new HashMap<String, String>();
		this.tyPlusConcreteFns = new HashMap<String, String>();
		this.activeTyPlusAliasNames = new HashMap<String, String>();
		this.activeTyPlusFnNames = new HashMap<String, String>();
		this.activeTypeParamOverrides = new HashMap<String, IrType>();
		this.activeModDecls = null;
		this.activeModTopStatics = null;
		this.activeModPack = [];
		this.activeModHasStructDeriveCodec = false;
		this.activeStructDeriveIfaceFq = null;
		this.activeStructDeriveErrFq = null;
		this.nextTypeId = 1;
		this.nextVarId = 1;
		this.nextDeferId = 1;
		this.nextAnonId = 1;
		this.implCounter = 0;
		this.currentModName = "";
		this.currentFileIdx = 0;
		this.currentFnKey = "";
		this.currentFnRetTy = TVoid;
		this.activeSelfTy = null;
		this.scopes = [];
		this.loopScopeDepths = [];
		this.activeDefers = [];
		this.allDeferEntries = [];
		this.scopeDepth = 0;
		this.hasCowInProgram = false;
		this.hasNonEscapingMutInProgram = false;
		this.knownTypeNames = new HashMap<String, String>();
		this.knownEnumNames = new HashMap<String, Bool>();
		this.knownEnumRecordTypes = new HashMap<String, Bool>();
		this.knownInterfaceNames = new HashMap<String, Bool>();
		this.privateTypeNames = new HashMap<String, Bool>();
		this.knownEnumDecls = new HashMap<String, EnumDecl>();
		this.knownEnumModNames = new HashMap<String, String>();
		this.knownRecordFields = new HashMap<String, HashMap<String, IrType>>();
		this.knownRecordFieldKeys = new HashMap<String, Array<String>>();
		this.knownClassFieldOrder = new HashMap<String, Array<String>>();
		this.knownRecordTypeParams = new HashMap<String, Array<IrTypeParamInfo>>();
		this.knownFnTypes = new HashMap<String, IrType>();
		this.knownConstInits = new HashMap<String, Expr>();
		this.knownConstTypes = new HashMap<String, IrType>();
		this.referencedBuiltins = [];
		this.referencedBuiltinEnums = [];
		this.referencedInterfaces = [];
		this.interfacesWithSelfParam = new HashMap<String, Bool>();
		this.primImplMethods = new HashMap<String, { implFull:String, methodName:String, retTy:IrType }>();
		this.activeTypeParams = new HashMap<String, IrTypeParamInfo>();
		this.activeTypeParamNames = [];
		this.builtinEnumDeclCache = new HashMap<String, IrEnumDecl>();
		this.unsignedVarIds = new HashMap<Int, Bool>();
	}

	function recordBuiltinIfNeeded(fullName:String):Void {
		if (fullName == "Array"
			|| fullName == "MutArray"
			|| fullName == "Map"
			|| fullName == "MutMap"
			|| fullName == "Set"
			|| fullName == "std.Tuple"
			|| fullName == "std.Map"
			|| fullName == "std.Bytes"
			|| fullName == "std.Decimal128"
			|| fullName == "std.IntOps"
			|| fullName == "UInt8"
			|| fullName == "UInt16"
			|| fullName == "UInt32"
			|| fullName == "UInt64"
			|| fullName == "std.Int64Ops"
			|| fullName == "std.EnumRecord"
			|| fullName == "std.crypto.BeepCrypto"
			|| fullName == "std.unicode.CodePoint"
			|| fullName == "std.unicode.Utf16Offset"
			|| fullName == "std.bytes.Bytes"
			|| fullName == "std.bytes.BytesView"
			|| fullName == "std.bytes.Buffer"
			|| fullName == "std.bytes.ByteReader"
			|| fullName == "std.bytes.ByteWriter"
			|| fullName == "Html"
			|| fullName == "Record"
			|| fullName == "Enum"
			|| fullName == "Union"
			|| fullName == "std.Html"
			|| fullName == "std.Record"
			|| fullName == "std.Enum"
			|| fullName == "std.time.Duration"
			|| fullName == "std.typed.Float32Array"
			|| fullName == "std.typed.Int32Array"
			|| fullName == "std.sys.Fs"
			|| fullName == "std.sys.FsError"
			|| fullName == "std.sys.Clock"
			|| fullName == "std.sys.Path"
			|| fullName == "std.sys.Instant"
			|| fullName == "std.sys.Duration"
			|| fullName == "beep.vm.BeepVm"
			|| fullName == "beep.vm.CompiledModule"
			|| fullName == "beep.vm.VmError"
			|| fullName == "beep.vm.VmFuel"
			|| fullName == "ReadOnlySlice"
			|| fullName == "Slice"
			|| fullName == "Buffer"
			|| fullName == "recordFromKeys"
			|| fullName == "extractPrefixed"
			|| fullName == "renameKeys"
			|| fullName == "filterFields"
			|| fullName == "literal"
			|| fullName == "unionOf"
			|| fullName == "Iso"
			|| fullName == "Never"
			|| fullName == "Instant"
			|| fullName == "Fs"
			|| fullName == "FsError"
			|| fullName == "Clock"
			|| fullName == "Path"
			|| fullName == "BeepVm"
			|| fullName == "CompiledModule"
			|| fullName == "VmError"
			|| fullName == "VmFuel"
			|| fullName == "Duration"
			|| fullName == "Float32Array"
			|| fullName == "Int32Array"
			|| fullName == "Decimal"
			|| fullName == "Decimal128"
			|| (fullName.length > 10 && fullName.substr(0, 10) == "SynRecord_")) {
			var i = 0;
			while (i < referencedBuiltins.length) {
				if (referencedBuiltins[i] == fullName) return;
				i = i + 1;
			}
			referencedBuiltins.push(fullName);
		} else if (fullName == "Result" || fullName == "Option" || fullName == "std.RoundingMode" || fullName == "std.bytes.ReadError" || fullName == "std.json.JsonError" || fullName == "std.arith.ArithErr") {
			var j = 0;
			while (j < referencedBuiltinEnums.length) {
				if (referencedBuiltinEnums[j] == fullName) return;
				j = j + 1;
			}
			referencedBuiltinEnums.push(fullName);
		}
	}

	function recordInterfaceIfNeeded(fullName:String):Void {
		if (fullName.length == 0) return;
		var i = 0;
		while (i < referencedInterfaces.length) {
			if (referencedInterfaces[i] == fullName) return;
			i = i + 1;
		}
		referencedInterfaces.push(fullName);
	}

	public static function errorCodeName(code:LowerSyncErrorCode):String {
		return switch (code) {
			case LSAsyncIsland: "LS_ASYNC_ISLAND";
			case LSAsyncFlow: "LS_ASYNC_FLOW";
			case LSAsyncGraph: "LS_ASYNC_GRAPH";
			case LSAsyncAwait: "LS_ASYNC_AWAIT";
			case LSAsyncRace: "LS_ASYNC_RACE";
			case LSAsyncSpawn: "LS_ASYNC_SPAWN";
			case LSAsyncJoin: "LS_ASYNC_JOIN";
			case LSAsyncCancel: "LS_ASYNC_CANCEL";
			case LSAsyncCheckpoint: "LS_ASYNC_CHECKPOINT";
			case LSAsyncEmit: "LS_ASYNC_EMIT";
			case LSAsyncOnHandler: "LS_ASYNC_ON_HANDLER";
			case LSMissingTypedModule: "LS_MISSING_TYPED_MODULE";
			case LSBirVerifyFailed: "LS_BIR_VERIFY_FAILED";
			case LSLoweringError: "LS_LOWERING_ERROR";
		};
	}

	public static function formatError(err:LowerSyncError):String {
		return errorCodeName(err.code) + ": " + err.message;
	}

	public static function lowerProgram(
		symbols:SymbolTable,
		typed:TypedProgram,
		?options:LowerSyncOptions
	):BirResult<IrProgram, Array<LowerSyncError>> {
		var lowerer = new TyperLowerSync(symbols, typed);
		return lowerer.runProgram(typed.moduleOrder, options);
	}

	public static function lowerModule(
		symbols:SymbolTable,
		typed:TypedProgram,
		moduleName:String,
		?options:LowerSyncOptions
	):BirResult<IrProgram, Array<LowerSyncError>> {
		var lowerer = new TyperLowerSync(symbols, typed);
		return lowerer.runProgram([moduleName], options);
	}

	function addError(code:LowerSyncErrorCode, message:String, span:Span):Void {
		errors.push({
			code: code,
			message: message,
			span: span
		});
	}

	function zeroSpan():Span {
		return {
			file: "",
			start: 0,
			end: 0,
			line: 1,
			col: 1
		};
	}

	function toIrSpan(span:Span):IrSpan {
		var line = span.line >= 1 ? span.line : 1;
		var col = span.col >= 1 ? span.col : 1;
		var start = span.start >= 0 ? span.start : 0;
		var end = span.end >= start ? span.end : start;
		return {
			fileIdx: currentFileIdx,
			start: start,
			end: end,
			line: line,
			col: col
		};
	}

	function makeExpr(kind:IrExprKind, ty:IrType, span:Span, ?floatRole:FloatRole, ?useMode:UseMode):IrExpr {
		return makeExprIr(kind, ty, toIrSpan(span), floatRole, useMode);
	}

	function makeExprIr(kind:IrExprKind, ty:IrType, span:IrSpan, ?floatRole:FloatRole, ?useMode:UseMode):IrExpr {
		var fr:FloatRole = floatRole != null ? floatRole : floatRoleOfIrType(ty);
		var um:UseMode = useMode != null ? useMode : UMRead;
		return {
			kind: kind,
			ty: ty,
			span: span,
			floatRole: fr,
			useMode: um
		};
	}

	static function exprSpanOf(e:Expr):Span {
		return switch (e) {
			case EInt(_, _, sp): sp;
			case EFloat(_, _, sp): sp;
			case EBool(_, sp): sp;
			case EString(_, _, sp): sp;
			case EBytes(_, sp): sp;
			case EInterpString(_, sp): sp;
			case EChar(_, sp): sp;
			case EUnit(sp): sp;
			case EIdent(_, sp): sp;
			case ESpecial(_, sp): sp;
			case EField(_, _, sp): sp;
			case EIndex(_, _, sp): sp;
			case ECall(_, _, _, sp): sp;
			case EUnary(_, _, sp): sp;
			case EBinary(_, _, _, sp): sp;
			case ETry(_, sp): sp;
			case EAwait(_, sp): sp;
			case EBlock(_, _, sp): sp;
			case EIf(_, _, _, sp): sp;
			case EMatch(_, _, sp): sp;
			case ERace(_, sp): sp;
			case EClosure(_, _, _, _, sp): sp;
			case ERecordInit(_, _, sp): sp;
			case EArray(_, sp): sp;
			case ETuple(_, sp): sp;
			case EMap(_, sp): sp;
			case EReturn(_, sp): sp;
			case EBreak(_, sp): sp;
			case EContinue(sp): sp;
			case EAs(_, _, sp): sp;
			case EFlowBlock(_, _, _, sp): sp;
			case ESpawn(_, sp): sp;
			case ECancelFlow(_, sp): sp;
			case EJoin(_, sp): sp;
		};
	}

	function floatRoleOfIrType(ty:IrType):FloatRole {
		return switch (ty) {
			case TFloat(role): role;
			default: FRNone;
		};
	}

	function packOfModule(modName:String):Array<String> {
		var parts = modName.split(".");
		if (parts.length <= 1) {
			return [];
		}
		return parts.slice(0, parts.length - 1);
	}

	function shortNameOfModule(modName:String):String {
		var parts = modName.split(".");
		if (parts.length == 0) {
			return "Main";
		}
		var last = parts[parts.length - 1];
		if (last.length == 0) {
			return "Main";
		}
		return last;
	}

	function capClassName(modName:String):String {
		var s = shortNameOfModule(modName);
		if (s.length == 0) return "Module";
		return s.charAt(0).toUpperCase() + s.substr(1);
	}

	function fullTypeName(modName:String, name:String):String {
		if (modName.length == 0) return name;
		return modName + "." + name;
	}

	function recordOwnership(modName:String, name:String):Null<RecordOwnershipInfo> {
		if (typed.ownershipReport == null) return null;
		return typed.ownershipReport.records.get(modName + "." + name);
	}

	function hostClassSummary(modName:String, name:String):Null<HostClassSummary> {
		if (typed.ownershipReport == null) return null;
		return typed.ownershipReport.hostClasses.get(modName + "." + name);
	}

	function localOwnership(fnKey:String, localName:String):Null<LocalOwnershipInfo> {
		if (typed.ownershipReport == null) return null;
		var locals = typed.ownershipReport.locals;
		var i = 0;
		while (i < locals.length) {
			var info = locals[i];
			if (info.fnKey == fnKey && info.localName == localName) {
				return info;
			}
			i = i + 1;
		}
		return null;
	}

	function registerKnownTypes(modNames:Array<String>):Void {
		var i = 0;
		while (i < modNames.length) {
			var modName = modNames[i];
			var symMod = symbols.modules.get(modName);
			if (symMod != null) {
				var di = 0;
				while (di < symMod.ast.decls.length) {
					switch (symMod.ast.decls[di]) {
						case DEnum(en):
							var fq = fullTypeName(modName, en.name);
							knownTypeNames.set(fq, fq);
							knownTypeNames.set(en.name, fq);
							knownEnumNames.set(fq, true);
							knownEnumDecls.set(fq, en);
							knownEnumModNames.set(fq, modName);
						case DInterface(iface):
							var fq = fullTypeName(modName, iface.name);
							knownTypeNames.set(fq, fq);
							knownTypeNames.set(iface.name, fq);
							knownInterfaceNames.set(fq, true);
						case DRecord(rec):
							var fq = fullTypeName(modName, rec.name);
							knownTypeNames.set(fq, fq);
							knownTypeNames.set(rec.name, fq);
						case DHostClass(hc):
							var fq = fullTypeName(modName, hc.name);
							knownTypeNames.set(fq, fq);
							knownTypeNames.set(hc.name, fq);
						case DExtern(ext):
							switch (ext.inner) {
								case DInterface(iface):
									var fq = fullTypeName(modName, iface.name);
									knownTypeNames.set(fq, fq);
									knownTypeNames.set(iface.name, fq);
									knownInterfaceNames.set(fq, true);
								case _:
							}
						case DTypeAlias(ta):
							var fq = fullTypeName(modName, ta.name);
							knownTypeNames.set(fq, fq);
							knownTypeNames.set(ta.name, fq);
							if (isEnumRecordAliasTarget(ta.target)) {
								knownEnumRecordTypes.set(fq, true);
								knownEnumRecordTypes.set(ta.name, true);
							}
							var sdiInfo = findStructuralDeriveInfo(modName, symMod.ast.decls);
							if (sdiInfo != null && sdiInfo.errFq != null) {
								var resTy = TEnum("Result", [IrType.TString, TEnum(sdiInfo.errFq, [])]);
								var ejTy = TFn([], resTy);
								knownFnTypes.set(fq + ".encodeJson", ejTy);
								knownFnTypes.set(ta.name + ".encodeJson", ejTy);
							}
						case _:
					}
					di = di + 1;
				}
			}
			i = i + 1;
		}

		i = 0;
		while (i < modNames.length) {
			var modName = modNames[i];
			var symMod = symbols.modules.get(modName);
			if (symMod != null) {
				var di = 0;
				while (di < symMod.ast.decls.length) {
					switch (symMod.ast.decls[di]) {
						case DTypeAlias(ta) if (ta.typeParams.length > 0):
							switch (ta.target) {
								case TyCall("recordOf", rcArgs, _) if (rcArgs.length == 1):
									var valIrTy:IrType = TString;
									switch (rcArgs[0]) {
										case TyCall("map", mArgs, _) if (mArgs.length == 2):
											switch (mArgs[1]) {
												case TyFn(_, body, _, _):
													var rfs:Null<Array<FieldDecl>> = switch (body) {
														case TyPlus(_, TyRecord(fs, _), _): fs;
														case TyRecord(fs, _): fs;
														case _: null;
													};
													if (rfs != null) {
														var fi = 0;
														while (fi < rfs.length) {
															if (rfs[fi].name == "ty") {
																valIrTy = lowerTypeExpr(rfs[fi].ty);
																break;
															}
															fi = fi + 1;
														}
													}
												case _:
											}
										case _:
									}
									recordOfAliasFallbacks.set(fullTypeName(modName, ta.name), TClass("std.EnumRecord", [TString, valIrTy]));
								case _:
							}
						case _:
					}
					di = di + 1;
				}
			}
			i = i + 1;
		}

		i = 0;
		while (i < modNames.length) {
			var modName = modNames[i];
			var symMod = symbols.modules.get(modName);
			var typedMod = typed.modules.get(modName);
			if (symMod != null) {
				var di = 0;
				while (di < symMod.ast.decls.length) {
					switch (symMod.ast.decls[di]) {
						case DInterface(iface):
							var fq = fullTypeName(modName, iface.name);
							registerInterfaceMethods(fq, iface.name, iface.methods);
						case DRecord(rec):
							var fq = fullTypeName(modName, rec.name);
							var fmap = new HashMap<String, IrType>();
							var fkeys:Array<String> = [];
							var ts = typedMod != null ? typedMod.typeSchemes.get(rec.name) : null;
							var fi = 0;
							while (fi < rec.fields.length) {
								var f = rec.fields[fi];
								var useTypedField = ts != null && fi < ts.fields.length && !(ts.typeParams.length > 0 && beepTypeHasVar(ts.fields[fi].ty));
								var fTy = useTypedField ? lowerBeepType(ts.fields[fi].ty) : lowerTypeExpr(f.ty);
								if (!fmap.exists(f.name)) fkeys.push(f.name);
								fmap.set(f.name, fTy);
								fi = fi + 1;
							}
							knownRecordFields.set(fq, fmap);
							knownRecordFieldKeys.set(fq, fkeys);
						case DHostClass(hc):
							var fq = fullTypeName(modName, hc.name);
							var fmap = new HashMap<String, IrType>();
							var forder:Array<String> = [];
							var ts = typedMod != null ? typedMod.typeSchemes.get(hc.name) : null;
							var fi = 0;
							while (fi < hc.fields.length) {
								var f = hc.fields[fi];
								var fTy = (ts != null && fi < ts.fields.length) ? lowerBeepType(ts.fields[fi].ty) : lowerTypeExpr(f.ty);
								fmap.set(f.name, fTy);
								forder.push(f.name);
								fi = fi + 1;
							}
							var mi = 0;
							while (mi < hc.methods.length) {
								var mm = hc.methods[mi];
								var tmf = typedMod != null ? (typedMod.fns.get(hc.name + "." + mm.name) != null ? typedMod.fns.get(hc.name + "." + mm.name) : typedMod.fns.get(mm.name)) : null;
								var mArgs:Array<IrFnArg> = [];
								var mpi = (mm.params.length > 0 && mm.params[0].name == "self") ? 1 : 0;
								while (mpi < mm.params.length) {
									var mp = mm.params[mpi];
									var mpTy = (tmf != null && mpi < tmf.scheme.params.length) ? lowerBeepType(tmf.scheme.params[mpi].ty) : lowerOptTypeExpr(mp.ty);
									mArgs.push({ name: mp.name, ty: mpTy, isOptional: mp.defaultExpr != null });
									mpi = mpi + 1;
								}
								var mrTy = if (tmf != null) {
									switch (tmf.inferredRet) {
										case BTNever: lowerBeepType(tmf.scheme.retType);
										case _: lowerBeepType(tmf.inferredRet);
									};
								} else {
									lowerOptTypeExpr(mm.retType);
								};
								fmap.set(mm.name, TFn(mArgs, mrTy));
								mi = mi + 1;
							}
							var hcKeys = forder.copy();
							for (mm in hc.methods) {
								if (hcKeys.indexOf(mm.name) < 0) hcKeys.push(mm.name);
							}
							knownRecordFields.set(fq, fmap);
							knownRecordFieldKeys.set(fq, hcKeys);
							knownClassFieldOrder.set(fq, forder);
						case DExtern(ext):
							switch (ext.inner) {
								case DInterface(iface):
									var fq = fullTypeName(modName, iface.name);
									registerInterfaceMethods(fq, iface.name, iface.methods);
								case _:
							}
						case DFn(fn):
							var typedFn = typedMod != null ? typedMod.fns.get(fn.name) : null;
							var fArgs:Array<IrFnArg> = [];
							var pi = 0;
							while (pi < fn.params.length) {
								var p = fn.params[pi];
								var pTy = (typedFn != null && pi < typedFn.scheme.params.length) ? lowerBeepType(typedFn.scheme.params[pi].ty) : lowerOptTypeExpr(p.ty);
								fArgs.push({ name: p.name, ty: pTy, isOptional: p.defaultExpr != null });
								pi = pi + 1;
							}
							var rTy = if (typedFn != null) {
								switch (typedFn.inferredRet) {
									case BTNever: lowerBeepType(typedFn.scheme.retType);
									case _: lowerBeepType(typedFn.inferredRet);
								}
							} else {
								lowerOptTypeExpr(fn.retType);
							};
							knownFnTypes.set(modName + "." + fn.name, TFn(fArgs, rTy));
						case DConst(c):
							var cTy = typedMod != null ? typedMod.constTypes.get(c.name) : null;
							var irTy = cTy != null ? lowerBeepType(cTy) : lowerOptTypeExpr(c.ty);
							if (c.ty != null) {
								var annotIrTy = lowerOptTypeExpr(c.ty);
								if (isEnumRecordType(annotIrTy)) {
									irTy = annotIrTy;
								}
							}
							knownFnTypes.set(modName + "." + c.name, irTy);
							knownConstInits.set(modName + "." + c.name, c.value);
							knownConstTypes.set(modName + "." + c.name, irTy);
						case DLet(ld):
							knownFnTypes.set(modName + "." + ld.name, lowerOptTypeExpr(ld.ty));
						case DImpl(imp):
							var tName = switch (imp.target) {
								case TyNamed(p, _, _): p.join(".");
								case _: "";
							};
							if (tName != "") {
								var mi = 0;
								while (mi < imp.methods.length) {
									var m = imp.methods[mi];
									var mArgs:Array<IrFnArg> = [];
									var pi = 0;
									while (pi < m.params.length) {
										var p = m.params[pi];
										if (p.name != "self") {
											mArgs.push({ name: p.name, ty: lowerOptTypeExpr(p.ty), isOptional: p.defaultExpr != null });
										}
										pi = pi + 1;
									}
									var mRet = lowerOptTypeExpr(m.retType);
									var mTy = TFn(mArgs, mRet);
									knownFnTypes.set(tName + "." + m.name, mTy);
									var shortT = shortNameOfModule(tName);
									if (shortT != tName) {
										knownFnTypes.set(shortT + "." + m.name, mTy);
									}
									mi = mi + 1;
								}
							}
						default:
					}
					di = di + 1;
				}
			}
			i = i + 1;
		}
	}

	function buildBuiltinEnumDecl(name:String, declOrder:Int):IrEnumDecl {
		var tid = nextTypeId;
		nextTypeId = nextTypeId + 1;
		var sp = toIrSpan(zeroSpan());
		var ctors:Array<IrEnumCtor> = [];
		if (name == "Result") {
			ctors.push({
				name: "Ok",
				index: 0,
				args: [{ id: 1, name: "_0", ty: TParam({ name: "T", ownerId: tid, constraints: [] }), isMutable: false, isInout: false, isCaptured: false, floatRole: FRNone, useMode: UMRead, span: sp, ownership: OKOwned }],
				ty: TEnum("Result", []),
				declOrder: 0,
				span: sp
			});
			ctors.push({
				name: "Err",
				index: 1,
				args: [{ id: 2, name: "_0", ty: TParam({ name: "E", ownerId: tid, constraints: [] }), isMutable: false, isInout: false, isCaptured: false, floatRole: FRNone, useMode: UMRead, span: sp, ownership: OKOwned }],
				ty: TEnum("Result", []),
				declOrder: 1,
				span: sp
			});
		} else if (name == "std.bytes.ReadError") {
			ctors.push({
				name: "Truncated",
				index: 0,
				args: [
					{ id: 1, name: "at", ty: TInt(32), isMutable: false, isInout: false, isCaptured: false, floatRole: FRNone, useMode: UMRead, span: sp, ownership: OKOwned },
					{ id: 2, name: "need", ty: TInt(32), isMutable: false, isInout: false, isCaptured: false, floatRole: FRNone, useMode: UMRead, span: sp, ownership: OKOwned }
				],
				ty: TEnum("std.bytes.ReadError", []),
				declOrder: 0,
				span: sp
			});
			ctors.push({
				name: "BadUtf8",
				index: 1,
				args: [
					{ id: 3, name: "at", ty: TInt(32), isMutable: false, isInout: false, isCaptured: false, floatRole: FRNone, useMode: UMRead, span: sp, ownership: OKOwned }
				],
				ty: TEnum("std.bytes.ReadError", []),
				declOrder: 1,
				span: sp
			});
		} else if (name == "std.json.JsonError") {
			ctors.push({
				name: "Invalid",
				index: 0,
				args: [
					{ id: 1, name: "message", ty: TString, isMutable: false, isInout: false, isCaptured: false, floatRole: FRNone, useMode: UMRead, span: sp, ownership: OKOwned }
				],
				ty: TEnum("std.json.JsonError", []),
				declOrder: 0,
				span: sp
			});
			ctors.push({
				name: "InvalidJson",
				index: 1,
				args: [
					{ id: 2, name: "message", ty: TString, isMutable: false, isInout: false, isCaptured: false, floatRole: FRNone, useMode: UMRead, span: sp, ownership: OKOwned }
				],
				ty: TEnum("std.json.JsonError", []),
				declOrder: 1,
				span: sp
			});
			ctors.push({
				name: "TypeMismatch",
				index: 2,
				args: [
					{ id: 3, name: "message", ty: TString, isMutable: false, isInout: false, isCaptured: false, floatRole: FRNone, useMode: UMRead, span: sp, ownership: OKOwned }
				],
				ty: TEnum("std.json.JsonError", []),
				declOrder: 2,
				span: sp
			});
			ctors.push({
				name: "DepthExceeded",
				index: 3,
				args: [],
				ty: TEnum("std.json.JsonError", []),
				declOrder: 3,
				span: sp
			});
		} else if (name == "std.arith.ArithErr") {
			ctors.push({
				name: "Overflow",
				index: 0,
				args: [],
				ty: TEnum("std.arith.ArithErr", []),
				declOrder: 0,
				span: sp
			});
			ctors.push({
				name: "DivByZero",
				index: 1,
				args: [],
				ty: TEnum("std.arith.ArithErr", []),
				declOrder: 1,
				span: sp
			});
		} else if (name == "std.RoundingMode") {
			var modes = ["HalfUp", "HalfEven", "HalfDown", "Floor", "Ceil", "Trunc", "Up", "Down"];
			var mi = 0;
			while (mi < modes.length) {
				ctors.push({
					name: modes[mi],
					index: mi,
					args: [],
					ty: TEnum("std.RoundingMode", []),
					declOrder: mi,
					span: sp
				});
				mi = mi + 1;
			}
		} else {
			ctors.push({
				name: "Some",
				index: 0,
				args: [{ id: 1, name: "_0", ty: TParam({ name: "T", ownerId: tid, constraints: [] }), isMutable: false, isInout: false, isCaptured: false, floatRole: FRNone, useMode: UMRead, span: sp, ownership: OKOwned }],
				ty: TEnum("Option", []),
				declOrder: 0,
				span: sp
			});
			ctors.push({
				name: "None",
				index: 1,
				args: [],
				ty: TEnum("Option", []),
				declOrder: 1,
				span: sp
			});
		}
		var shortName = shortNameOfModule(name);
		var pack:Array<String> = packOfModule(name);
		return {
			typeId: tid,
			fullName: name,
			pack: pack,
			name: shortName,
			meta: [{ name: "extern", params: [] }],
			metaFlags: DeclMetaFlags.EXTERN,
			reprRole: RREnum,
			capFlags: CapFlags.CAP_EXTERN,
			typeParams: name == "Result"
				? [{ name: "T", ownerId: tid, constraints: [] }, { name: "E", ownerId: tid, constraints: [] }]
				: ((name == "std.RoundingMode" || name == "std.bytes.ReadError" || name == "std.json.JsonError" || name == "std.arith.ArithErr") ? [] : [{ name: "T", ownerId: tid, constraints: [] }]),
			ctors: ctors,
			declOrder: declOrder,
			span: sp
		};
	}

	function runProgram(
		modNames:Array<String>,
		options:Null<LowerSyncOptions>
	):BirResult<IrProgram, Array<LowerSyncError>> {
		var monoSeeds = TyperMono.collectFromTypedProgram(typed);
		if (monoSeeds.length > 0) {
			switch (TyperMono.monomorphize(typed, monoSeeds)) {
				case Ok(mp):
					monoProgram = mp;
				case Err(monoErrs):
					var mei = 0;
					while (mei < monoErrs.length) {
						addError(LSLoweringError, "monomorphization: " + monoErrs[mei].message, monoErrs[mei].span);
						mei = mei + 1;
					}
			}
		}
		registerKnownTypes(modNames);
		var modules:Array<IrModule> = [];
		var mi = 0;
		while (mi < modNames.length) {
			var modName = modNames[mi];
			var symMod = symbols.modules.get(modName);
			var typedMod = typed.modules.get(modName);
			if (symMod == null || typedMod == null) {
				addError(LSMissingTypedModule, "missing typed module '" + modName + "'", zeroSpan());
			} else {
				currentModName = modName;
				currentFileIdx = mi;
				var irMod = lowerModuleUnit(symMod, typedMod, options != null && mi == 0 ? options.dataTables : null);
				modules.push(irMod);
			}
			mi = mi + 1;
		}

		if (errors.length > 0) {
			return Err(errors);
		}

		var hasBuiltins = referencedBuiltins.length > 0 || referencedBuiltinEnums.length > 0 || referencedInterfaces.length > 0;
		if (hasBuiltins && modules.length > 0) {
			var bDecls:Array<IrTypeDecl> = [];
			var seenBuiltins = new HashMap<String, Bool>();
			var bOrder = 0;
			var bi = 0;
			while (bi < referencedBuiltins.length) {
				var bFull = referencedBuiltins[bi];
				if (knownTypeNames.exists(bFull) || seenBuiltins.exists(bFull)) {
					bi = bi + 1;
					continue;
				}
				seenBuiltins.set(bFull, true);
				var bPack = packOfModule(bFull);
				var bName = shortNameOfModule(bFull);
				if (bFull == "UInt8" || bFull == "UInt16" || bFull == "UInt32" || bFull == "UInt64") {
					var bitW = bFull == "UInt8" ? 8 : (bFull == "UInt16" ? 16 : (bFull == "UInt64" ? 64 : 32));
					bDecls.push(IDAbstract({
						typeId: nextTypeId,
						fullName: bFull,
						implFullName: bFull,
						pack: bPack,
						name: bName,
						meta: [{ name: "extern", params: [] }],
						metaFlags: DeclMetaFlags.EXTERN,
						reprRole: RRAbstract,
						capFlags: CapFlags.CAP_EXTERN,
						typeParams: [],
						underlying: TInt(bitW),
						fromTypes: [],
						toTypes: [],
						fields: [],
						statics: [],
						declOrder: bOrder,
						span: toIrSpan(zeroSpan())
					}));
					nextTypeId = nextTypeId + 1;
					bOrder = bOrder + 1;
					bi = bi + 1;
					continue;
				}
				bDecls.push(IDClass({
					typeId: nextTypeId,
					fullName: bFull,
					pack: bPack,
					name: bName,
					meta: [{ name: "extern", params: [] }],
					metaFlags: DeclMetaFlags.EXTERN,
					reprRole: RRPlainClass,
					capFlags: CapFlags.CAP_EXTERN,
					classKind: CKNormal,
					typeParams: [],
					superClass: null,
					interfaces: [],
					ctor: null,
					fields: [],
					statics: [],
					declOrder: bOrder,
					span: toIrSpan(zeroSpan())
				}));
				nextTypeId = nextTypeId + 1;
				bOrder = bOrder + 1;
				bi = bi + 1;
			}
			var bei = 0;
			while (bei < referencedBuiltinEnums.length) {
				var beName = referencedBuiltinEnums[bei];
				if (!knownEnumNames.exists(beName)) {
					bDecls.push(IDEnum(buildBuiltinEnumDecl(beName, bOrder)));
					bOrder = bOrder + 1;
				}
				bei = bei + 1;
			}
			var rii = 0;
			while (rii < referencedInterfaces.length) {
				var riName = referencedInterfaces[rii];
				if (!knownTypeNames.exists(riName)) {
					bDecls.push(IDInterface({
						typeId: nextTypeId,
						fullName: riName,
						pack: packOfModule(riName),
						name: shortNameOfModule(riName),
						meta: [{ name: "extern", params: [] }],
						metaFlags: DeclMetaFlags.INTERFACE | DeclMetaFlags.EXTERN,
						reprRole: RRInterface,
						capFlags: CapFlags.CAP_EXTERN,
						classKind: CKNormal,
						typeParams: [],
						superClass: null,
						interfaces: [],
						ctor: null,
						fields: [],
						statics: [],
						declOrder: bOrder,
						span: toIrSpan(zeroSpan())
					}));
					nextTypeId = nextTypeId + 1;
					bOrder = bOrder + 1;
				}
				rii = rii + 1;
			}
			if (bDecls.length > 0) {
				modules.push({
					name: "__beep_builtins__",
					fileIdx: modules.length,
					filePath: "<builtins>",
					imports: [],
					decls: bDecls,
					dataTables: [],
					span: toIrSpan(zeroSpan())
				});
			}
		}

		var mainMod:Null<String> = null;
		var mainTy:Null<String> = null;
		if (options != null) {
			if (options.mainModule != null) {
				mainMod = options.mainModule;
			}
			if (options.mainType != null) {
				mainTy = options.mainType;
			}
		}

		var prog:IrProgram = {
			formatVersion: 1,
			modules: modules,
			mainModule: mainMod,
			mainType: mainTy,
			ownership: OKOwned,
			resultEscape: REValueResult,
			nonEscapingMut: hasNonEscapingMutInProgram,
			containsCowContainer: hasCowInProgram,
			originTag: RONamed
		};

		var doVerify = true;
		if (options != null && options.runVerify != null) {
			doVerify = options.runVerify;
		}
		if (doVerify) {
			switch (BirVerify.verifyProgram(prog)) {
				case Ok(_):
				case Err(msg):
					addError(LSBirVerifyFailed, msg, zeroSpan());
					return Err(errors);
			}
		}

		return Ok(prog);
	}

	function lowerModuleUnit(
		symMod:ModuleTable,
		typedMod:TypedModule,
		extraTables:Null<Array<IrDataTable>>
	):IrModule {
		var decls:Array<IrTypeDecl> = [];
		var topStatics:Array<IrField> = [];
		var topStaticOrder = 0;
		var declOrder = 0;
		var modPack = packOfModule(symMod.moduleName);
		var modImports:Array<String> = [];

		var ii = 0;
		while (ii < symMod.ast.imports.length) {
			var impPath = symMod.ast.imports[ii].path.join(".");
			var isBuiltinOnly = impPath == "std.arith"
				|| impPath == "std.decimal"
				|| impPath == "std.typed"
				|| impPath == "std.sys"
				|| impPath == "std.bytes"
				|| impPath == "std.crypto"
				|| impPath == "std.json"
				|| impPath == "std.text"
				|| impPath == "std.time"
				|| impPath == "std.unicode"
				|| impPath == "beep.vm";
			if (!isBuiltinOnly) {
				var targetSym = symbols.modules.get(impPath);
				if (targetSym != null) {
					modImports.push(impPath);
				}
			}
			ii = ii + 1;
		}

		activeModDecls = decls;
		activeModTopStatics = topStatics;
		activeModPack = modPack;
		activeModHasStructDeriveCodec = false;
		activeStructDeriveIfaceFq = null;
		activeStructDeriveErrFq = null;
		var modSdi = findStructuralDeriveInfo(symMod.moduleName, symMod.ast.decls);
		if (modSdi != null && knownInterfaceNames.exists(modSdi.ifaceFq)) {
			activeModHasStructDeriveCodec = true;
			activeStructDeriveIfaceFq = modSdi.ifaceFq;
			activeStructDeriveErrFq = modSdi.errFq;
		}
		var psi = 0;
		while (psi < symMod.ast.decls.length) {
			switch (symMod.ast.decls[psi]) {
				case DTypeAlias(ta) if (ta.typeParams.length > 0):
					if (typeExprContainsTyPlus(ta.target)) {
						var taFq = fullTypeName(symMod.moduleName, ta.name);
						if (!tyPlusAliasNames.exists(ta.name)) {
							tyPlusAliasShortList.push(ta.name);
						}
						tyPlusAliasNames.set(taFq, true);
						tyPlusAliasNames.set(ta.name, true);
						tyPlusAliasDecls.set(taFq, ta);
						tyPlusAliasDecls.set(ta.name, ta);
					}
				case _:
			}
			psi = psi + 1;
		}

		psi = 0;
		while (psi < symMod.ast.decls.length) {
			switch (symMod.ast.decls[psi]) {
				case DFn(fn) if (fn.typeParams.length > 0):
					var fnKey = symMod.moduleName + "." + fn.name;
					var refsTyPlus = fn.retType != null && typeExprRefsAnyName(fn.retType, tyPlusAliasNames);
					var ppi = 0;
					while (!refsTyPlus && ppi < fn.params.length) {
						if (fn.params[ppi].ty != null && typeExprRefsAnyName(fn.params[ppi].ty, tyPlusAliasNames)) {
							refsTyPlus = true;
						}
						ppi = ppi + 1;
					}
					if (refsTyPlus) {
						if (!tyPlusGenericFns.exists(fnKey)) {
							tyPlusGenericFnKeyList.push(fnKey);
						}
						tyPlusGenericFns.set(fnKey, true);
					}
					tyPlusGenericFnDecls.set(fnKey, fn);
				case _:
			}
			psi = psi + 1;
		}
		var fpChanged = true;
		while (fpChanged) {
			fpChanged = false;
			psi = 0;
			while (psi < symMod.ast.decls.length) {
				switch (symMod.ast.decls[psi]) {
					case DFn(fn) if (fn.typeParams.length > 0):
						var fnKey = symMod.moduleName + "." + fn.name;
						if (!tyPlusGenericFns.exists(fnKey) && fnBodyCallsAnyFn(fn.body, symMod.moduleName, tyPlusGenericFns)) {
							tyPlusGenericFnKeyList.push(fnKey);
							tyPlusGenericFns.set(fnKey, true);
							fpChanged = true;
						}
					case _:
				}
				psi = psi + 1;
			}
		}

		var di = 0;
		while (di < symMod.ast.decls.length) {
			var decl = symMod.ast.decls[di];
			switch (decl) {
				case DIsland(isl):
					addError(LSAsyncIsland, "island '" + isl.name + "' is not supported in sync lowering", isl.span);
				case DGraph(g):
					addError(LSAsyncGraph, "graph '" + g.name + "' is not supported in sync lowering", g.span);
				case DRecord(rec):
					var ts = typedMod.typeSchemes.get(rec.name);
					decls.push(IDClass(lowerRecordDecl(symMod.moduleName, modPack, rec, ts, typedMod, declOrder)));
					declOrder = declOrder + 1;
				case DHostClass(hc):
					var ts = typedMod.typeSchemes.get(hc.name);
					decls.push(IDClass(lowerHostClassDecl(symMod.moduleName, modPack, hc, ts, typedMod, declOrder)));
					declOrder = declOrder + 1;
				case DEnum(en):
					var ts = typedMod.typeSchemes.get(en.name);
					decls.push(IDEnum(lowerEnumDecl(symMod.moduleName, modPack, en, ts, declOrder)));
					declOrder = declOrder + 1;
				case DInterface(iface):
					var ts = typedMod.typeSchemes.get(iface.name);
					decls.push(IDInterface(lowerInterfaceDecl(symMod.moduleName, modPack, iface, ts, declOrder)));
					declOrder = declOrder + 1;
				case DTypeAlias(ta):
					var ts = typedMod.typeSchemes.get(ta.name);
					if (!isCompileTimeTypeAlias(ta, ts)) {
						var td = lowerTypeAliasDecl(symMod.moduleName, modPack, ta, ts, declOrder);
						var codecFq = activeStructDeriveIfaceFq != null ? activeStructDeriveIfaceFq : fullTypeName(symMod.moduleName, "Codec");
						var codecErrFq = activeStructDeriveErrFq != null ? activeStructDeriveErrFq : fullTypeName(symMod.moduleName, "CodecErr");
						var isAnonTarget = switch (td.target) {
							case TAnon(_, _): true;
							case _: false;
						};
						var hasStructDeriveCodec = isAnonTarget && activeModHasStructDeriveCodec && activeStructDeriveIfaceFq != null && knownInterfaceNames.exists(codecFq);
						if (hasStructDeriveCodec) {
							var anonFields:Array<bir.IrTypes.IrAnonField> = switch (td.target) {
								case TAnon(_, afs): afs;
								case _: [];
							};
							var baseFieldTypes:Null<HashMap<String, IrType>> = switch (ta.target) {
								case TyMinus(TyNamed(bp, _, _), _, _):
									var bName = bp.join(".");
									var bFq = knownTypeNames.get(bName);
									knownRecordFields.get(bFq != null ? bFq : bName);
								case _: null;
							};
							var clsFields:Array<IrField> = [];
							var clsFieldOrder:Array<String> = [];
							var updatedMap = new HashMap<String, IrType>();
							var afi = 0;
							while (afi < anonFields.length) {
								var af = anonFields[afi];
								var lookupTy:Null<IrType> = (baseFieldTypes != null && baseFieldTypes.exists(af.name))
									? baseFieldTypes.get(af.name)
									: null;
								var fTy:IrType = lookupTy != null ? lookupTy : af.ty;
								updatedMap.set(af.name, fTy);
								clsFieldOrder.push(af.name);
								clsFields.push({
									name: af.name,
									meta: [],
									isPublic: ta.vis != VPrivate,
									isStatic: false,
									isFinal: true,
									isInline: false,
									isOverride: false,
									isExtern: false,
									ty: fTy,
									kind: IFKVar(true, false),
									init: null,
									declOrder: afi,
									span: td.span
								});
								afi = afi + 1;
							}
							knownRecordFields.set(td.fullName, updatedMap);
							knownRecordFieldKeys.set(td.fullName, clsFieldOrder.copy());
							knownClassFieldOrder.set(td.fullName, clsFieldOrder);
							recordBuiltinIfNeeded("Result");
							var resTy = TEnum("Result", [IrType.TString, TEnum(codecErrFq, [])]);
							var okBody = makeExpr(
								EReturn(
									makeExpr(
										ECall(
											makeExpr(EField(makeExpr(ETypeExpr("Result"), TEnum("Result", []), ta.span), "Ok", true), TFn([{ name: "_0", ty: TString, isOptional: false }], resTy), ta.span),
											[makeExpr(EConst(ICString("{}")), TString, ta.span)]
										),
										resTy,
										ta.span
									)
								),
								TVoid,
								ta.span
							);
							clsFields.push({
								name: "encodeJson",
								meta: [],
								isPublic: true,
								isStatic: false,
								isFinal: false,
								isInline: false,
								isOverride: false,
								isExtern: false,
								ty: TFn([], resTy),
								kind: IFKMethod({
									args: [],
									retTy: resTy,
									body: okBody,
									span: td.span,
									resultEscape: REValueResult
								}),
								init: null,
								declOrder: clsFields.length,
								span: td.span
							});
							var synthCtorArgs:Array<IrVar> = [];
							var synthCtorBody:Array<IrExpr> = [];
							var synthCtorSig:Array<IrFnArg> = [];
							var synthTpArgs:Array<IrType> = [];
							var stpi = 0;
							while (stpi < td.typeParams.length) {
								synthTpArgs.push(TParam(td.typeParams[stpi]));
								stpi = stpi + 1;
							}
							var synthSelfTy = TClass(td.fullName, synthTpArgs);
							var scfi = 0;
							while (scfi < clsFields.length) {
								var scf = clsFields[scfi];
								if (!scf.isStatic && switch (scf.kind) { case IFKVar(_, _): true; case _: false; }) {
									var argV:IrVar = {
										id: nextVarId,
										name: scf.name,
										ty: scf.ty,
										isMutable: false,
										isInout: false,
										isCaptured: false,
										floatRole: FRNone,
										useMode: UMRead,
										span: scf.span
									};
									nextVarId = nextVarId + 1;
									synthCtorArgs.push(argV);
									synthCtorSig.push({ name: scf.name, ty: scf.ty, isOptional: false });
									synthCtorBody.push({
										kind: EBinOp(
											BOAssign,
											{ kind: EField({ kind: EConst(ICThis), ty: synthSelfTy, span: scf.span, floatRole: FRNone, useMode: UMRead }, scf.name, false), ty: scf.ty, span: scf.span, floatRole: FRNone, useMode: UMRead },
											{ kind: ELocal(argV), ty: scf.ty, span: scf.span, floatRole: FRNone, useMode: UMRead }
										),
										ty: TVoid,
										span: scf.span,
										floatRole: FRNone,
										useMode: UMRead
									});
								}
								scfi = scfi + 1;
							}
							var synthCtor:IrField = {
								name: "new",
								meta: [],
								isPublic: true,
								isStatic: false,
								isFinal: false,
								isInline: false,
								isOverride: false,
								isExtern: false,
								ty: TFn(synthCtorSig, TVoid),
								kind: IFKMethod({
									args: synthCtorArgs,
									retTy: TVoid,
									body: { kind: EBlock(synthCtorBody), ty: TVoid, span: td.span, floatRole: FRNone, useMode: UMRead },
									span: td.span,
									resultEscape: REValueResult
								}),
								init: null,
								declOrder: clsFields.length + 1,
								span: td.span
							};
							decls.push(IDClass({
								typeId: td.typeId,
								fullName: td.fullName,
								pack: modPack,
								name: td.name,
								meta: [],
								metaFlags: td.metaFlags,
								reprRole: RRDataClass,
								capFlags: CapFlags.NONE,
								classKind: CKNormal,
								typeParams: td.typeParams,
								superClass: null,
								interfaces: [TInterface(codecFq, [])],
								ctor: synthCtor,
								fields: clsFields,
								statics: [],
								declOrder: declOrder,
								span: td.span,
								originTag: RONamed
							}));
						} else {
							decls.push(IDTypedef(td));
						}
						declOrder = declOrder + 1;
					}
				case DConst(c):
					var cTy = typedMod.constTypes.get(c.name);
					var irTy = cTy != null ? lowerBeepType(cTy) : lowerOptTypeExpr(c.ty);
					if (c.ty != null) {
						var annotIrTy = lowerOptTypeExpr(c.ty);
						if (isEnumRecordType(annotIrTy)) {
							irTy = annotIrTy;
						}
					}
					resetFnState(symMod.moduleName + "::const::" + c.name);
					var initExpr = lowerExpr(c.value);
					switch [irTy, initExpr.kind] {
						case [TInt(64), EConst(ICInt(n))]:
							initExpr = makeExprIr(EConst(ICInt(n)), TInt(64), initExpr.span);
						case _:
					}
					initExpr = lowerEnumRecordObjectDecl(initExpr, irTy, exprSpanOf(c.value));
					var isBytesTy = switch (irTy) {
						case TClass("std.Bytes", _) | TClass("std.bytes.Bytes", _): true;
						case _: false;
					};
					if (isBytesTy) {
						switch (initExpr.kind) {
							case EConst(ICString(s)):
								recordBuiltinIfNeeded("std.bytes.Buffer");
								initExpr = makeExpr(
									ECall(
										makeExpr(EField(makeExpr(ETypeExpr("std.bytes.Buffer"), TClass("std.bytes.Buffer", []), c.span), "fromUtf8", true), TFn([{ name: "s", ty: TString, isOptional: false }], irTy), c.span),
										[makeExpr(EConst(ICString(s)), TString, c.span)]
									),
									irTy,
									c.span
								);
							case _:
						}
					}
					topStatics.push({
						name: c.name,
						meta: [],
						isPublic: c.vis == VPublic,
						isStatic: true,
						isFinal: true,
						isInline: true,
						isOverride: false,
						isExtern: false,
						ty: irTy,
						kind: IFKVar(true, true),
						init: initExpr,
						declOrder: topStaticOrder,
						span: toIrSpan(c.span)
					});
					topStaticOrder = topStaticOrder + 1;
				case DLet(ld):
					var irTy = lowerOptTypeExpr(ld.ty);
					resetFnState(symMod.moduleName + "::let::" + ld.name);
					var initExpr = lowerExpr(ld.value);
					initExpr = lowerEnumRecordObjectDecl(initExpr, irTy, exprSpanOf(ld.value));
					topStatics.push({
						name: ld.name,
						meta: [],
						isPublic: ld.vis == VPublic,
						isStatic: true,
						isFinal: true,
						isInline: false,
						isOverride: false,
						isExtern: false,
						ty: irTy,
						kind: IFKVar(true, false),
						init: initExpr,
						declOrder: topStaticOrder,
						span: toIrSpan(ld.span)
					});
					topStaticOrder = topStaticOrder + 1;
				case DFn(fn):
					if (fn.isFlow) {
						addError(LSAsyncFlow, "flow fn '" + fn.name + "' is not supported in sync lowering", fn.span);
					} else if (TyperEffects.isAsyncOnHandler(fn.attrs)) {
						addError(LSAsyncOnHandler, "@on handler '" + fn.name + "' is not supported in sync lowering", fn.span);
					} else if (tyPlusGenericFns.exists(symMod.moduleName + "." + fn.name)) {
						// Uninstantiated generic TyPlus template functions are specialized at concrete call sites.
					} else {
						if (topStaticOrder < topStatics.length) {
							topStaticOrder = topStatics.length;
						}
						var typedFn = typedMod.fns.get(fn.name);
						var fnField = lowerFnField(symMod.moduleName, fn, typedFn, true, topStaticOrder);
						fnField.declOrder = topStatics.length;
						topStatics.push(fnField);
						topStaticOrder = topStatics.length;
					}
				case DImpl(imp):
					var isStructuralDerive = false;
					var ai = 0;
					while (ai < imp.attrs.length) {
						if (imp.attrs[ai].name == "structuralDerive") {
							isStructuralDerive = true;
							break;
						}
						ai = ai + 1;
					}
					if (!isStructuralDerive) {
						var implDecl = lowerImplDecl(symMod.moduleName, modPack, imp, typedMod, declOrder);
						var merged = false;
						var implTargetName = switch (imp.target) {
							case TyNamed(p, _, _): p.join("_");
							case _: "";
						};
						if (implDecl.interfaces.length > 0 && implTargetName != "") {
							var ci = 0;
							while (ci < decls.length) {
								switch (decls[ci]) {
									case IDClass(targetCls) if (targetCls.name == implTargetName):
										var ii = 0;
										while (ii < implDecl.interfaces.length) {
											targetCls.interfaces.push(implDecl.interfaces[ii]);
											ii = ii + 1;
										}
										var fi = 0;
										while (fi < implDecl.fields.length) {
											var mf = implDecl.fields[fi];
											var alreadyHas = false;
											var efi = 0;
											while (efi < targetCls.fields.length) {
												if (targetCls.fields[efi].name == mf.name) {
													alreadyHas = true;
													break;
												}
												efi = efi + 1;
											}
											if (!alreadyHas) {
												targetCls.fields.push(mf);
											}
											fi = fi + 1;
										}
										merged = true;
									case _:
								}
								if (merged) break;
								ci = ci + 1;
							}
						}
						if (!merged) {
							decls.push(IDClass(implDecl));
							declOrder = declOrder + 1;
						}
					}
				case DExtern(ext):
					switch (ext.inner) {
						case DInterface(iface):
							var ts = typedMod.typeSchemes.get(iface.name);
							decls.push(IDInterface(lowerInterfaceDecl(symMod.moduleName, modPack, iface, ts, declOrder)));
							declOrder = declOrder + 1;
						case _:
					}
				case DHost(_), DFrom(_), DBudget(_), DDomain(_), DSlot(_), DAdapter(_), DPlugin(_), DLoad(_), DProject(_):
					// Checked by Typer / host metadata; no standalone sync top-level class emitted.
			}
			di = di + 1;
		}

		if (topStatics.length > 0) {
			var topName = capClassName(symMod.moduleName);
			var topFull = fullTypeName(symMod.moduleName, topName);
			var hasCollision = false;
			var ci = 0;
			while (ci < decls.length) {
				var existingFull = switch (decls[ci]) {
					case IDClass(c): c.fullName;
					case IDInterface(iface): iface.fullName;
					case IDEnum(e): e.fullName;
					case IDAbstract(a): a.fullName;
					case IDTypedef(t): t.fullName;
				};
				if (existingFull == topFull) {
					hasCollision = true;
					break;
				}
				ci = ci + 1;
			}
			if (hasCollision) {
				topName = topName + "Module";
				topFull = fullTypeName(symMod.moduleName, topName);
			}
			if (declOrder < decls.length) {
				declOrder = decls.length;
			}
			var topDecl:IrClassDecl = {
				typeId: nextTypeId,
				fullName: topFull,
				pack: modPack,
				name: topName,
				meta: [],
				metaFlags: DeclMetaFlags.NONE,
				reprRole: RRTopLevel,
				capFlags: CapFlags.NONE,
				classKind: CKTopLevel,
				typeParams: [],
				superClass: null,
				interfaces: [],
				ctor: null,
				fields: [],
				statics: topStatics,
				declOrder: declOrder,
				span: toIrSpan(symMod.ast.span)
			};
			nextTypeId = nextTypeId + 1;
			decls.push(IDClass(topDecl));
		}

		var tables:Array<IrDataTable> = [];
		if (extraTables != null) {
			var ti = 0;
			while (ti < extraTables.length) {
				tables.push(extraTables[ti]);
				ti = ti + 1;
			}
		}

		return {
			name: symMod.moduleName,
			fileIdx: currentFileIdx,
			filePath: symMod.ast.span.file,
			imports: modImports,
			decls: decls,
			dataTables: tables,
			span: toIrSpan(symMod.ast.span)
		};
	}

	function lowerTypeParams(params:Array<GenericParam>, ownerId:Int):Array<IrTypeParamInfo> {
		var out:Array<IrTypeParamInfo> = [];
		var i = 0;
		while (i < params.length) {
			var p = params[i];
			var constraints:Array<IrType> = [];
			var bi = 0;
			while (bi < p.bounds.length) {
				var ct = lowerTypeExpr(p.bounds[bi]);
				var isMetaBound = switch (ct) {
					case TClass("Record" | "std.Record" | "keys", _): true;
					case TString: true;
					case _: false;
				};
				if (!isMetaBound) {
					constraints.push(ct);
				}
				bi = bi + 1;
			}
			var info:IrTypeParamInfo = {
				name: p.name,
				ownerId: ownerId,
				constraints: constraints
			};
			out.push(info);
			if (!activeTypeParams.exists(p.name)) activeTypeParamNames.push(p.name);
			activeTypeParams.set(p.name, info);
			i = i + 1;
		}
		return out;
	}

	function registerInterfaceMethods(fq:String, shortName:String, methods:Array<FnDecl>):Void {
		var mi = 0;
		while (mi < methods.length) {
			var m = methods[mi];
			var fnArgs:Array<IrFnArg> = [];
			var pi = 0;
			while (pi < m.params.length) {
				var p = m.params[pi];
				if (p.name == "self" && p.ty == null) {
					pi = pi + 1;
					continue;
				}
				fnArgs.push({ name: p.name, ty: lowerOptTypeExpr(p.ty), isOptional: p.defaultExpr != null });
				pi = pi + 1;
			}
			var rTy = lowerOptTypeExpr(m.retType);
			var ft = TFn(fnArgs, rTy);
			knownFnTypes.set(fq + "." + m.name, ft);
			knownFnTypes.set(shortName + "." + m.name, ft);
			mi = mi + 1;
		}
	}

	function clearActiveTypeParams():Void {
		activeTypeParams = new HashMap<String, IrTypeParamInfo>();
		activeTypeParamNames = [];
	}

	function lowerImplDecl(
		modName:String,
		modPack:Array<String>,
		imp:ImplDecl,
		typedMod:TypedModule,
		declOrder:Int
	):IrClassDecl {
		var tid = nextTypeId;
		nextTypeId = nextTypeId + 1;
		var savedTps = activeTypeParams;
		clearActiveTypeParams();
		var irTypeParams = lowerTypeParams(imp.typeParams, tid);
		var ifaceFull:Null<String> = null;
		var ifaces:Array<IrType> = [];
		var targetName = switch (imp.target) {
			case TyNamed(p, _, _): p.join("_");
			default: "Target";
		};
		var targetTy = lowerTypeExpr(imp.target);
		var metaEntries:Array<IrMetaEntry> = [{ name: BirMeta.IMPL, params: [targetName] }];
		if (imp.iface != null) {
			var ifaceIr = lowerTypeExpr(imp.iface);
			switch (ifaceIr) {
				case TClass(fn, args):
					ifaceFull = fn;
					var sn = shortNameOfModule(fn);
					var isBuiltinOp = sn == "Add" || sn == "Sub" || sn == "Mul" || sn == "Div" || sn == "Rem" || sn == "CanonicalKey";
					if (!isBuiltinOp) {
						recordInterfaceIfNeeded(fn);
					}
					metaEntries.push({ name: BirMeta.IMPL_IFACE, params: [fn] });
				case TInterface(fn, args):
					ifaceFull = fn;
					var sn = shortNameOfModule(fn);
					var isBuiltinOp = sn == "Add" || sn == "Sub" || sn == "Mul" || sn == "Div" || sn == "Rem" || sn == "CanonicalKey";
					if (!isBuiltinOp) {
						recordInterfaceIfNeeded(fn);
					}
					metaEntries.push({ name: BirMeta.IMPL_IFACE, params: [fn] });
				default:
			}
		}
		var implIdx = implCounter;
		implCounter = implCounter + 1;
		var implName = "Impl_" + targetName + (ifaceFull != null ? "_" + shortNameOfModule(ifaceFull) : "") + "_" + Std.string(implIdx);
		var implIsPrivate = (ifaceFull != null && privateTypeNames.get(ifaceFull) == true);
		var fields:Array<IrField> = [];
		var needsTargetFields = false;
		var chkMi = 0;
		while (chkMi < imp.methods.length) {
			var cm = imp.methods[chkMi];
			if (cm.params.length == 0 || cm.params[0].name != "self") {
				needsTargetFields = true;
				break;
			}
			chkMi = chkMi + 1;
		}
		switch (targetTy) {
			case TClass(tfn, _):
				if (privateTypeNames.get(tfn) == true) {
					implIsPrivate = true;
				}
				var tfmap = knownRecordFields.get(tfn);
				var tfkeys = knownRecordFieldKeys.get(tfn);
				if (tfmap != null && tfkeys != null) {
					for (fk in tfkeys) {
						var ft = tfmap.get(fk);
						if (ft != null) {
							var ftPriv = switch (ft) {
								case TClass(ftn, _) | TInterface(ftn, _) | TEnum(ftn, _):
									privateTypeNames.get(ftn) == true;
								case _: false;
							};
							if (ftPriv) {
								implIsPrivate = true;
							}
							if (needsTargetFields) {
								fields.push({
									name: fk,
									meta: [],
									isPublic: !implIsPrivate,
									isStatic: false,
									isFinal: true,
									isInline: false,
									isOverride: false,
									isExtern: false,
									ty: ft,
									kind: IFKVar(true, false),
									init: null,
									declOrder: fields.length,
									span: toIrSpan(imp.span)
								});
							}
						}
					}
				}
			case _:
		}
		if (implIsPrivate) {
			var pfi = 0;
			while (pfi < fields.length) {
				fields[pfi].isPublic = false;
				pfi = pfi + 1;
			}
		}
		var primKey:Null<String> = switch (targetTy) {
			case TString: "String";
			case TBool: "Bool";
			case TInt(w): "Int" + Std.string(w);
			case TFloat(_): "Float";
			case _: null;
		};
		var isOpTrait = ifaceFull != null && {
			var sn = shortNameOfModule(ifaceFull);
			sn == "Add" || sn == "Sub" || sn == "Mul" || sn == "Div" || sn == "Rem";
		};
		var opTargetFull = switch (targetTy) {
			case TClass(tfn, _): tfn;
			case _: targetName;
		};
		var implFullName = fullTypeName(modName, implName);
		var statics:Array<IrField> = [];
		var mi = 0;
		while (mi < imp.methods.length) {
			var m = imp.methods[mi];
			if (m.isFlow) {
				addError(LSAsyncFlow, "flow method '" + implName + "." + m.name + "' is not supported in sync lowering", m.span);
			} else if (TyperEffects.isAsyncOnHandler(m.attrs)) {
				addError(LSAsyncOnHandler, "@on handler '" + implName + "." + m.name + "' is not supported in sync lowering", m.span);
			} else {
				var typedFn = typedMod.fns.get(targetName + "." + m.name);
				if (typedFn == null) {
					typedFn = typedMod.fns.get(m.name);
				}
				var isPrimStatic = primKey != null || isOpTrait;
				var loweredField = lowerFnField(modName, m, typedFn, isPrimStatic, isPrimStatic ? statics.length : fields.length, targetTy);
				if (isPrimStatic) {
					var mRetTy:IrType = switch (loweredField.ty) {
						case TFn(_, r): r;
						case _: TVoid;
					};
					var regKey = primKey != null ? primKey : opTargetFull;
					var entry = {
						implFull: implFullName,
						methodName: m.name,
						retTy: mRetTy
					};
					primImplMethods.set(regKey + "." + m.name, entry);
					if (isOpTrait && targetName != opTargetFull) {
						primImplMethods.set(targetName + "." + m.name, entry);
					}
					statics.push(loweredField);
				} else {
					fields.push(loweredField);
				}
			}
			mi = mi + 1;
		}
		activeTypeParams = savedTps;
		return {
			typeId: tid,
			fullName: implFullName,
			pack: modPack,
			name: implName,
			meta: metaEntries,
			metaFlags: implIsPrivate ? DeclMetaFlags.PRIVATE : DeclMetaFlags.NONE,
			reprRole: RRPlainClass,
			capFlags: CapFlags.NONE,
			classKind: CKExtension,
			typeParams: irTypeParams,
			superClass: null,
			interfaces: primKey != null ? [] : ifaces,
			ctor: null,
			fields: fields,
			statics: statics,
			declOrder: declOrder,
			span: toIrSpan(imp.span)
		};
	}

	function lowerRecordDecl(
		modName:String,
		modPack:Array<String>,
		rec:RecordDecl,
		ts:Null<TypeDeclScheme>,
		typedMod:TypedModule,
		declOrder:Int
	):IrClassDecl {
		var tid = nextTypeId;
		nextTypeId = nextTypeId + 1;
		var savedTps = activeTypeParams;
		clearActiveTypeParams();
		var irTypeParams = lowerTypeParams(rec.typeParams, tid);
		if (irTypeParams.length > 0) {
			knownRecordTypeParams.set(fullTypeName(modName, rec.name), irTypeParams);
		}
		var own = recordOwnership(modName, rec.name);
		var hasCow = own != null ? own.containsCowContainer : false;
		if (hasCow) {
			hasCowInProgram = true;
		}
		var cap = CapFlags.NONE;
		if (own != null && own.isSendSync) {
			cap = cap | CapFlags.CAP_SENDABLE;
		}
		var mFlags = DeclMetaFlags.DATA_CLASS;
		if (rec.vis == VPrivate) {
			mFlags = mFlags | DeclMetaFlags.PRIVATE;
			privateTypeNames.set(fullTypeName(modName, rec.name), true);
		}
		var fields:Array<IrField> = [];
		var fi = 0;
		while (fi < rec.fields.length) {
			var f = rec.fields[fi];
			var fTy:IrType = lowerTypeExpr(f.ty);
			if (ts != null && fi < ts.fields.length && !(ts.typeParams.length > 0 && beepTypeHasVar(ts.fields[fi].ty))) {
				fTy = lowerBeepType(ts.fields[fi].ty);
			}
			var initExpr:Null<IrExpr> = null;
			if (f.defaultExpr != null) {
				resetFnState(modName + "::" + rec.name + "." + f.name);
				initExpr = lowerExpr(f.defaultExpr);
			}
			fields.push({
				name: f.name,
				meta: [],
				isPublic: f.vis == VPublic,
				isStatic: false,
				isFinal: true,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: fTy,
				kind: IFKVar(true, false),
				init: initExpr,
				declOrder: f.declOrder >= 0 ? f.declOrder : fi,
				span: toIrSpan(f.span)
			});
			fi = fi + 1;
		}
		var mi = 0;
		while (mi < rec.methods.length) {
			var m = rec.methods[mi];
			if (m.isFlow) {
				addError(LSAsyncFlow, "flow method '" + rec.name + "." + m.name + "' is not supported in sync lowering", m.span);
			} else {
				var typedFn = typedMod.fns.get(rec.name + "." + m.name);
				if (typedFn == null) {
					typedFn = typedMod.fns.get(m.name);
				}
				fields.push(lowerFnField(modName, m, typedFn, false, fields.length, TClass(fullTypeName(modName, rec.name), [])));
			}
			mi = mi + 1;
		}
		activeTypeParams = savedTps;
		return {
			typeId: tid,
			fullName: fullTypeName(modName, rec.name),
			pack: modPack,
			name: rec.name,
			meta: [],
			metaFlags: mFlags,
			reprRole: RRDataClass,
			capFlags: cap,
			classKind: CKNormal,
			typeParams: irTypeParams,
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: fields,
			statics: [],
			declOrder: declOrder,
			span: toIrSpan(rec.span),
			containsCowContainer: hasCow,
			originTag: RONamed
		};
	}

	function collectSelfFieldWritesInFnBody(body:FnBody, out:HashMap<String, Bool>):Void {
		switch (body) {
			case FBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					collectSelfFieldWritesInStmt(stmts[i], out);
					i = i + 1;
				}
			case FExpr(e):
				collectSelfFieldWritesInExpr(e, out);
		}
	}

	function collectSelfFieldWritesInStmt(st:Stmt, out:HashMap<String, Bool>):Void {
		switch (st) {
			case SAssign(target, _, val, _):
				switch (target) {
					case EField(EIdent("self", _), fname, _):
						out.set(fname, true);
					case _:
				}
				collectSelfFieldWritesInExpr(val, out);
			case SExpr(e, _):
				collectSelfFieldWritesInExpr(e, out);
			case SLet(_, _, init, elseBlock, _):
				collectSelfFieldWritesInExpr(init, out);
				if (elseBlock != null) {
					var i = 0;
					while (i < elseBlock.length) {
						collectSelfFieldWritesInStmt(elseBlock[i], out);
						i = i + 1;
					}
				}
			case SVar(_, _, init, _):
				collectSelfFieldWritesInExpr(init, out);
			case SFor(_, iter, body, _):
				collectSelfFieldWritesInExpr(iter, out);
				var i = 0;
				while (i < body.length) {
					collectSelfFieldWritesInStmt(body[i], out);
					i = i + 1;
				}
			case SWhile(cond, body, _):
				collectSelfFieldWritesInExpr(cond, out);
				var i = 0;
				while (i < body.length) {
					collectSelfFieldWritesInStmt(body[i], out);
					i = i + 1;
				}
			case SLoop(body, _):
				var i = 0;
				while (i < body.length) {
					collectSelfFieldWritesInStmt(body[i], out);
					i = i + 1;
				}
			case SDefer(inner, _):
				collectSelfFieldWritesInStmt(inner, out);
			case SReturn(val, _):
				if (val != null) collectSelfFieldWritesInExpr(val, out);
			case SBreak(val, _):
				if (val != null) collectSelfFieldWritesInExpr(val, out);
			case _:
		}
	}

	function collectSelfFieldWritesInExpr(e:Expr, out:HashMap<String, Bool>):Void {
		switch (e) {
			case EBlock(stmts, tail, _):
				var i = 0;
				while (i < stmts.length) {
					collectSelfFieldWritesInStmt(stmts[i], out);
					i = i + 1;
				}
				if (tail != null) collectSelfFieldWritesInExpr(tail, out);
			case EIf(cond, thenStmts, elseE, _):
				collectSelfFieldWritesInExpr(cond, out);
				var ti = 0;
				while (ti < thenStmts.length) {
					collectSelfFieldWritesInStmt(thenStmts[ti], out);
					ti = ti + 1;
				}
				if (elseE != null) collectSelfFieldWritesInExpr(elseE, out);
			case EMatch(scrut, arms, _):
				collectSelfFieldWritesInExpr(scrut, out);
				var i = 0;
				while (i < arms.length) {
					collectSelfFieldWritesInExpr(arms[i].body, out);
					i = i + 1;
				}
			case _:
		}
	}

	function lowerHostClassDecl(
		modName:String,
		modPack:Array<String>,
		hc:HostClassDecl,
		ts:Null<TypeDeclScheme>,
		typedMod:TypedModule,
		declOrder:Int
	):IrClassDecl {
		var tid = nextTypeId;
		nextTypeId = nextTypeId + 1;
		var savedTps = activeTypeParams;
		clearActiveTypeParams();
		var irTypeParams = lowerTypeParams(hc.typeParams, tid);
		var summary = hostClassSummary(modName, hc.name);
		var cap = CapFlags.CAP_EXTERN;
		if (summary != null && summary.sendSync == HSSPureSendSync) {
			cap = cap | CapFlags.CAP_SENDABLE | CapFlags.CAP_PURE_HOST;
		}
		var hasBody = hc.fields.length > 0 || hc.methods.length > 0;
		var mFlags = DeclMetaFlags.SHARED_HANDLE | (hasBody ? 0 : DeclMetaFlags.EXTERN);
		if (hc.vis == VPrivate) {
			mFlags = mFlags | DeclMetaFlags.PRIVATE;
			privateTypeNames.set(fullTypeName(modName, hc.name), true);
		}
		var fields:Array<IrField> = [];
		var statics:Array<IrField> = [];
		var mutatedFields = new HashMap<String, Bool>();
		var msi = 0;
		while (msi < hc.methods.length) {
			var mm = hc.methods[msi];
			if (mm.body != null) {
				collectSelfFieldWritesInFnBody(mm.body, mutatedFields);
			}
			msi = msi + 1;
		}
		var fi = 0;
		while (fi < hc.fields.length) {
			var f = hc.fields[fi];
			var fTy:IrType = lowerTypeExpr(f.ty);
			if (ts != null && fi < ts.fields.length) {
				fTy = lowerBeepType(ts.fields[fi].ty);
			}
			var isMutField = mutatedFields.exists(f.name);
			fields.push({
				name: f.name,
				meta: [],
				isPublic: f.vis == VPublic,
				isStatic: false,
				isFinal: !isMutField,
				isInline: false,
				isOverride: false,
				isExtern: !hasBody,
				ty: fTy,
				kind: IFKVar(!isMutField, false),
				init: null,
				declOrder: f.declOrder >= 0 ? f.declOrder : fi,
				span: toIrSpan(f.span)
			});
			fi = fi + 1;
		}
		var mi = 0;
		while (mi < hc.methods.length) {
			var m = hc.methods[mi];
			if (m.isFlow) {
				addError(LSAsyncFlow, "flow method '" + hc.name + "." + m.name + "' is not supported in sync lowering", m.span);
			} else {
				var typedFn = typedMod.fns.get(hc.name + "." + m.name);
				if (typedFn == null) {
					typedFn = typedMod.fns.get(m.name);
				}
				var hasSelfParam = m.params.length > 0 && m.params[0].name == "self";
				if (hasSelfParam) {
					fields.push(lowerFnField(modName, m, typedFn, false, fields.length, TClass(fullTypeName(modName, hc.name), []), true));
				} else {
					statics.push(lowerFnField(modName, m, typedFn, true, statics.length, TClass(fullTypeName(modName, hc.name), [])));
				}
			}
			mi = mi + 1;
		}
		activeTypeParams = savedTps;
		return {
			typeId: tid,
			fullName: fullTypeName(modName, hc.name),
			pack: modPack,
			name: hc.name,
			meta: [{ name: "host", params: [] }],
			metaFlags: mFlags,
			reprRole: RRSharedHandle,
			capFlags: cap,
			classKind: CKNormal,
			typeParams: irTypeParams,
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: fields,
			statics: statics,
			declOrder: declOrder,
			span: toIrSpan(hc.span),
			originTag: RONamed
		};
	}

	function lowerEnumDecl(
		modName:String,
		modPack:Array<String>,
		en:EnumDecl,
		ts:Null<TypeDeclScheme>,
		declOrder:Int
	):IrEnumDecl {
		var tid = nextTypeId;
		nextTypeId = nextTypeId + 1;
		var own = recordOwnership(modName, en.name);
		var hasCow = own != null ? own.containsCowContainer : false;
		if (hasCow) {
			hasCowInProgram = true;
		}
		var cap = CapFlags.NONE;
		if (own != null && own.isSendSync) {
			cap = cap | CapFlags.CAP_SENDABLE;
		}
		var fullName = fullTypeName(modName, en.name);
		var savedTps = activeTypeParams;
		clearActiveTypeParams();
		var irTypeParams = lowerTypeParams(en.typeParams, tid);
		var ctors:Array<IrEnumCtor> = [];
		var vi = 0;
		while (vi < en.variants.length) {
			var v = en.variants[vi];
			var args:Array<IrVar> = [];
			var argId = 1;
			switch (v.payload) {
				case PVUnit:
				case PVTuple(types):
					var ti = 0;
					while (ti < types.length) {
						var at = lowerTypeExpr(types[ti]);
						args.push({
							id: argId,
							name: "_" + Std.string(ti),
							ty: at,
							isMutable: false,
							isInout: false,
							isCaptured: false,
							floatRole: floatRoleOfIrType(at),
							useMode: UMRead,
							span: toIrSpan(v.span),
							ownership: OKOwned
						});
						argId = argId + 1;
						ti = ti + 1;
					}
				case PVNamed(fields):
					var fi = 0;
					while (fi < fields.length) {
						var f = fields[fi];
						var ft = lowerTypeExpr(f.ty);
						args.push({
							id: argId,
							name: f.name,
							ty: ft,
							isMutable: false,
							isInout: false,
							isCaptured: false,
							floatRole: floatRoleOfIrType(ft),
							useMode: UMRead,
							span: toIrSpan(f.span),
							ownership: OKOwned
						});
						argId = argId + 1;
						fi = fi + 1;
					}
			}
			ctors.push({
				name: v.name,
				index: vi,
				args: args,
				ty: TEnum(fullName, []),
				declOrder: v.declOrder >= 0 ? v.declOrder : vi,
				span: toIrSpan(v.span)
			});
			vi = vi + 1;
		}
		if (TyperRecords.hasAttr(en.attrs, "open")) {
			var hasUnknown = false;
			var uvi = 0;
			while (uvi < en.variants.length) {
				if (en.variants[uvi].name == "Unknown") {
					hasUnknown = true;
					break;
				}
				uvi = uvi + 1;
			}
			if (!hasUnknown) {
				ctors.push({
					name: "Unknown",
					index: en.variants.length,
					args: [
						{
							id: 1,
							name: "tag",
							ty: TString,
							isMutable: false,
							isInout: false,
							isCaptured: false,
							floatRole: FRNone,
							useMode: UMRead,
							span: toIrSpan(en.span),
							ownership: OKOwned
						},
						{
							id: 2,
							name: "raw",
							ty: TString,
							isMutable: false,
							isInout: false,
							isCaptured: false,
							floatRole: FRNone,
							useMode: UMRead,
							span: toIrSpan(en.span),
							ownership: OKOwned
						}
					],
					ty: TEnum(fullName, []),
					declOrder: en.variants.length,
					span: toIrSpan(en.span)
				});
			}
		}
		var mFlags = DeclMetaFlags.NONE;
		if (en.vis == VPrivate) {
			mFlags = mFlags | DeclMetaFlags.PRIVATE;
			privateTypeNames.set(fullName, true);
		}
		activeTypeParams = savedTps;
		return {
			typeId: tid,
			fullName: fullName,
			pack: modPack,
			name: en.name,
			meta: [],
			metaFlags: mFlags,
			reprRole: RREnum,
			capFlags: cap,
			typeParams: irTypeParams,
			ctors: ctors,
			declOrder: declOrder,
			span: toIrSpan(en.span),
			containsCowContainer: hasCow
		};
	}

	function ifaceDeclHasUntypedSelf(fullName:String):Bool {
		var mIdx = 0;
		while (mIdx < symbols.moduleOrder.length) {
			var symMod = symbols.modules.get(symbols.moduleOrder[mIdx]);
			if (symMod == null) {
				mIdx = mIdx + 1;
				continue;
			}
			var di = 0;
			while (di < symMod.ast.decls.length) {
				switch (symMod.ast.decls[di]) {
					case DInterface(iface):
						if (fullTypeName(symMod.moduleName, iface.name) == fullName) {
							var mi = 0;
							while (mi < iface.methods.length) {
								var m = iface.methods[mi];
								var pi = 0;
								while (pi < m.params.length) {
									if (m.params[pi].name == "self" && m.params[pi].ty == null) {
										return true;
									}
									pi = pi + 1;
								}
								mi = mi + 1;
							}
							return false;
						}
					case DExtern(ext):
						switch (ext.inner) {
							case DInterface(iface):
								if (fullTypeName(symMod.moduleName, iface.name) == fullName) {
									var mi = 0;
									while (mi < iface.methods.length) {
										var m = iface.methods[mi];
										var pi = 0;
										while (pi < m.params.length) {
											if (m.params[pi].name == "self" && m.params[pi].ty == null) {
												return true;
											}
											pi = pi + 1;
										}
										mi = mi + 1;
									}
									return false;
								}
							case _:
						}
					case _:
				}
				di = di + 1;
			}
		}
		return false;
	}

	function lowerInterfaceDecl(
		modName:String,
		modPack:Array<String>,
		iface:InterfaceDecl,
		ts:Null<TypeDeclScheme>,
		declOrder:Int
	):IrClassDecl {
		var tid = nextTypeId;
		nextTypeId = nextTypeId + 1;
		var savedTps = activeTypeParams;
		clearActiveTypeParams();
		var irTypeParams = lowerTypeParams(iface.typeParams, tid);
		var mFlags = DeclMetaFlags.INTERFACE;
		if (iface.vis == VPrivate) {
			mFlags = mFlags | DeclMetaFlags.PRIVATE;
			privateTypeNames.set(fullTypeName(modName, iface.name), true);
		}
		var fields:Array<IrField> = [];
		var mi = 0;
		while (mi < iface.methods.length) {
			var m = iface.methods[mi];
			var argVars:Array<IrVar> = [];
			var fnArgs:Array<IrFnArg> = [];
			var pi = 0;
			var localId = 1;
			while (pi < m.params.length) {
				var p = m.params[pi];
				if (p.name == "self" && p.ty == null) {
					pi = pi + 1;
					continue;
				}
				var pTy = lowerOptTypeExpr(p.ty);
				argVars.push({
					id: localId,
					name: p.name,
					ty: pTy,
					isMutable: p.isMut,
					isInout: p.isInout,
					isCaptured: false,
					floatRole: floatRoleOfIrType(pTy),
					useMode: p.isInout ? UMMutBorrow : UMRead,
					span: toIrSpan(p.span),
					ownership: p.isInout ? OKInout : OKOwned
				});
				fnArgs.push({
					name: p.name,
					ty: pTy,
					isOptional: p.defaultExpr != null
				});
				localId = localId + 1;
				pi = pi + 1;
			}
			var rTy = lowerOptTypeExpr(m.retType);
			fields.push({
				name: m.name,
				meta: [],
				isPublic: m.vis == VPublic,
				isStatic: false,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn(fnArgs, rTy),
				kind: IFKMethod({
					args: argVars,
					retTy: rTy,
					body: null,
					span: toIrSpan(m.span),
					resultEscape: REValueResult
				}),
				init: null,
				declOrder: mi,
				span: toIrSpan(m.span)
			});
			mi = mi + 1;
		}
		activeTypeParams = savedTps;
		return {
			typeId: tid,
			fullName: fullTypeName(modName, iface.name),
			pack: modPack,
			name: iface.name,
			meta: [],
			metaFlags: mFlags,
			reprRole: RRInterface,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: irTypeParams,
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: fields,
			statics: [],
			declOrder: declOrder,
			span: toIrSpan(iface.span)
		};
	}

	function typeExprContainsTyPlus(te:TypeExpr):Bool {
		return switch (te) {
			case TyPlus(_, _, _): true;
			case TyMinus(left, _, _): typeExprContainsTyPlus(left);
			case TyUnion(left, right, _): typeExprContainsTyPlus(left) || typeExprContainsTyPlus(right);
			case TyInout(inner, _): typeExprContainsTyPlus(inner);
			case TyNamed(_, args, _):
				var i = 0;
				var found = false;
				while (i < args.length) {
					if (typeExprContainsTyPlus(args[i])) {
						found = true;
						break;
					}
					i = i + 1;
				}
				found;
			case TyArrayLit(items, _):
				var i = 0;
				var found = false;
				while (i < items.length) {
					if (typeExprContainsTyPlus(items[i])) {
						found = true;
						break;
					}
					i = i + 1;
				}
				found;
			case _: false;
		};
	}

	function typeExprRefsAnyName(te:TypeExpr, names:HashMap<String, Bool>):Bool {
		return switch (te) {
			case TyNamed(path, args, _):
				var fq = path.join(".");
				var last = path.length > 0 ? path[path.length - 1] : "";
				if (names.exists(fq) || names.exists(last)) {
					return true;
				}
				var i = 0;
				var found = false;
				while (i < args.length) {
					if (typeExprRefsAnyName(args[i], names)) {
						found = true;
						break;
					}
					i = i + 1;
				}
				found;
			case TyFn(params, ret, _, _):
				var found = typeExprRefsAnyName(ret, names);
				var i = 0;
				while (!found && i < params.length) {
					if (typeExprRefsAnyName(params[i], names)) {
						found = true;
					}
					i = i + 1;
				}
				found;
			case TyTuple(items, _) | TyArrayLit(items, _):
				var found = false;
				var i = 0;
				while (!found && i < items.length) {
					if (typeExprRefsAnyName(items[i], names)) {
						found = true;
					}
					i = i + 1;
				}
				found;
			case TyUnion(left, right, _) | TyPlus(left, right, _):
				typeExprRefsAnyName(left, names) || typeExprRefsAnyName(right, names);
			case TyMinus(left, _, _): typeExprRefsAnyName(left, names);
			case TyInout(inner, _) | TyDyn(inner, _): typeExprRefsAnyName(inner, names);
			case TyCall(_, args, _):
				var found = false;
				var i = 0;
				while (!found && i < args.length) {
					if (typeExprRefsAnyName(args[i], names)) {
						found = true;
					}
					i = i + 1;
				}
				found;
			case TyRecord(fields, _):
				var found = false;
				var i = 0;
				while (!found && i < fields.length) {
					if (typeExprRefsAnyName(fields[i].ty, names)) {
						found = true;
					}
					i = i + 1;
				}
				found;
			case _: false;
		};
	}

	function stmtsCallAnyFn(stmts:Null<Array<Stmt>>, modName:String, fnNames:HashMap<String, Bool>):Bool {
		if (stmts == null) return false;
		var i = 0;
		while (i < stmts.length) {
			var sHit = switch (stmts[i]) {
				case SLet(_, _, init, elseBlock, _): exprCallsAnyFn(init, modName, fnNames) || stmtsCallAnyFn(elseBlock, modName, fnNames);
				case SVar(_, _, init, _): exprCallsAnyFn(init, modName, fnNames);
				case SAssign(target, _, val, _): exprCallsAnyFn(target, modName, fnNames) || exprCallsAnyFn(val, modName, fnNames);
				case SExpr(se, _): exprCallsAnyFn(se, modName, fnNames);
				case SReturn(re, _): exprCallsAnyFn(re, modName, fnNames);
				case SBreak(be, _): exprCallsAnyFn(be, modName, fnNames);
				case SWhile(c, b, _): exprCallsAnyFn(c, modName, fnNames) || stmtsCallAnyFn(b, modName, fnNames);
				case SFor(_, iter, b, _): exprCallsAnyFn(iter, modName, fnNames) || stmtsCallAnyFn(b, modName, fnNames);
				case SLoop(b, _): stmtsCallAnyFn(b, modName, fnNames);
				case _: false;
			};
			if (sHit) return true;
			i = i + 1;
		}
		return false;
	}

	function fnBodyCallsAnyFn(body:Null<FnBody>, modName:String, fnNames:HashMap<String, Bool>):Bool {
		if (body == null) return false;
		return switch (body) {
			case FBlock(stmts): stmtsCallAnyFn(stmts, modName, fnNames);
			case FExpr(expr): exprCallsAnyFn(expr, modName, fnNames);
		};
	}

	function exprCallsAnyFn(e:Null<Expr>, modName:String, fnNames:HashMap<String, Bool>):Bool {
		if (e == null) return false;
		return switch (e) {
			case ECall(callee, _, args, _):
				var hit = switch (callee) {
					case EIdent(n, _): fnNames.exists(modName + "." + n);
					case _: exprCallsAnyFn(callee, modName, fnNames);
				};
				if (hit) return true;
				var i = 0;
				while (i < args.length) {
					if (exprCallsAnyFn(args[i].value, modName, fnNames)) return true;
					i = i + 1;
				}
				false;
			case EBlock(stmts, _): stmtsCallAnyFn(stmts, modName, fnNames);
			case EReturn(re, _): exprCallsAnyFn(re, modName, fnNames);
			case EIf(c, thenBranch, elseBranch, _):
				exprCallsAnyFn(c, modName, fnNames) || stmtsCallAnyFn(thenBranch, modName, fnNames) || exprCallsAnyFn(elseBranch, modName, fnNames);
			case EClosure(_, _, _, b, _): fnBodyCallsAnyFn(b, modName, fnNames);
			case EField(t, _, _): exprCallsAnyFn(t, modName, fnNames);
			case EBinary(_, l, r, _): exprCallsAnyFn(l, modName, fnNames) || exprCallsAnyFn(r, modName, fnNames);
			case EUnary(_, inner, _): exprCallsAnyFn(inner, modName, fnNames);
			case EMatch(s, arms, _):
				if (exprCallsAnyFn(s, modName, fnNames)) return true;
				var i = 0;
				while (i < arms.length) {
					if (exprCallsAnyFn(arms[i].body, modName, fnNames)) return true;
					i = i + 1;
				}
				false;
			case ERecordInit(_, fields, _):
				var i = 0;
				while (i < fields.length) {
					if (exprCallsAnyFn(fields[i].value, modName, fnNames)) return true;
					i = i + 1;
				}
				false;
			case _: false;
		};
	}

	function isCompileTimeTypeAlias(ta:TypeAliasDecl, ts:Null<TypeDeclScheme>):Bool {
		if (ta.typeParams.length == 0) {
			return false;
		}
		if (typeExprContainsTyPlus(ta.target)) {
			return true;
		}
		return switch (ta.target) {
			case TyMatch(_, _, _): true;
			case TyCall("recordFromKeys", callArgs, _) if (callArgs.length == 2):
				switch (callArgs[0]) {
					case TyCall("extractPrefixed", _, _): true;
					case _: false;
				}
			case TyCall(fnName, _, _) if (fnName == "extractPrefixed" || fnName == "renameKeys" || fnName == "filterFields" || fnName == "unionOf" || fnName == "literal" || fnName == "keys" || fnName == "fields" || fnName == "mapFieldTypes" || fnName == "recordOf"): true;
			case TyNamed(p, _, _) if (p.length == 1 && (p[0] == "recordFromKeys" || p[0] == "extractPrefixed" || p[0] == "renameKeys" || p[0] == "filterFields" || p[0] == "unionOf")): true;
			case _:
				if (ts != null && ts.aliasTarget != null) {
					switch (ts.aliasTarget) {
						case BTNamed(_, "recordFromKeys" | "extractPrefixed" | "renameKeys" | "filterFields" | "unionOf", _): true;
						case _: false;
					}
				} else {
					false;
				}
		};
	}

	function shortTypeName(full:String):String {
		var dot = full.lastIndexOf(".");
		return dot >= 0 ? full.substring(dot + 1) : full;
	}

	function ensureTyPlusAliasConcrete(aliasName:String, baseRecFull:String):Null<String> {
		var key = currentModName + "." + aliasName + "__" + shortTypeName(baseRecFull);
		var existing = tyPlusConcreteAliases.get(key);
		if (existing != null) {
			return existing;
		}
		var ta = tyPlusAliasDecls.get(aliasName);
		if (ta == null) {
			ta = tyPlusAliasDecls.get(fullTypeName(currentModName, aliasName));
		}
		if (ta == null) {
			return null;
		}
		var baseFields = knownRecordFields.get(baseRecFull);
		var baseKeys = knownRecordFieldKeys.get(baseRecFull);
		if (baseFields == null || baseKeys == null) {
			return null;
		}
		var extFields:Array<FieldDecl> = switch (ta.target) {
			case TyPlus(_, TyRecord(efs, _), _): efs;
			case _: [];
		};
		if (extFields.length == 0) {
			return null;
		}
		var specName = ta.name + "__" + shortTypeName(baseRecFull);
		var specFull = fullTypeName(currentModName, specName);
		tyPlusConcreteAliases.set(key, specFull);
		var decls = activeModDecls;
		if (decls == null) {
			return null;
		}
		var clsFields:Array<IrField> = [];
		var clsFieldOrder:Array<String> = [];
		var updatedMap = new HashMap<String, IrType>();
		var tid = nextTypeId;
		nextTypeId = nextTypeId + 1;
		var irSpan = toIrSpan(ta.span);
		var bi = 0;
		while (bi < baseKeys.length) {
			var bfn = baseKeys[bi];
			var bft = baseFields.get(bfn);
			if (bft != null) {
				var isMethod = switch (bft) {
					case TFn(_, _): true;
					case _: false;
				};
				if (!isMethod && !updatedMap.exists(bfn)) {
					updatedMap.set(bfn, bft);
					clsFieldOrder.push(bfn);
					clsFields.push({
						name: bfn,
						meta: [],
						isPublic: ta.vis != VPrivate,
						isStatic: false,
						isFinal: true,
						isInline: false,
						isOverride: false,
						isExtern: false,
						ty: bft,
						kind: IFKVar(true, false),
						init: null,
						declOrder: clsFields.length,
						span: irSpan
					});
				}
			}
			bi = bi + 1;
		}
		var ei = 0;
		while (ei < extFields.length) {
			var ef = extFields[ei];
			if (!updatedMap.exists(ef.name)) {
				var eft = lowerTypeExpr(ef.ty);
				updatedMap.set(ef.name, eft);
				clsFieldOrder.push(ef.name);
				clsFields.push({
					name: ef.name,
					meta: [],
					isPublic: ta.vis != VPrivate,
					isStatic: false,
					isFinal: true,
					isInline: false,
					isOverride: false,
					isExtern: false,
					ty: eft,
					kind: IFKVar(true, false),
					init: null,
					declOrder: clsFields.length,
					span: irSpan
				});
			}
			ei = ei + 1;
		}
		knownTypeNames.set(specFull, specFull);
		knownTypeNames.set(specName, specFull);
		knownRecordFields.set(specFull, updatedMap);
		knownRecordFieldKeys.set(specFull, clsFieldOrder.copy());
		knownClassFieldOrder.set(specFull, clsFieldOrder);
		var ifaces:Array<IrType> = [];
		var codecFq = activeStructDeriveIfaceFq != null ? activeStructDeriveIfaceFq : "";
		var codecErrFq = activeStructDeriveErrFq != null ? activeStructDeriveErrFq : "";
		if (activeModHasStructDeriveCodec && codecFq.length > 0 && codecErrFq.length > 0 && knownInterfaceNames.exists(codecFq)) {
			ifaces.push(TInterface(codecFq, []));
			recordBuiltinIfNeeded("Result");
			var resTy = TEnum("Result", [IrType.TString, TEnum(codecErrFq, [])]);
			var okBody = makeExpr(
				EReturn(
					makeExpr(
						ECall(
							makeExpr(EField(makeExpr(ETypeExpr("Result"), TEnum("Result", []), ta.span), "Ok", true), TFn([{ name: "_0", ty: TString, isOptional: false }], resTy), ta.span),
							[makeExpr(EConst(ICString("{}")), TString, ta.span)]
						),
						resTy,
						ta.span
					)
				),
				TVoid,
				ta.span
			);
			clsFields.push({
				name: "encodeJson",
				meta: [],
				isPublic: true,
				isStatic: false,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn([], resTy),
				kind: IFKMethod({
					args: [],
					retTy: resTy,
					body: okBody,
					span: irSpan,
					resultEscape: REValueResult
				}),
				init: null,
				declOrder: clsFields.length,
				span: irSpan
			});
			knownFnTypes.set(specFull + ".encodeJson", TFn([], resTy));
			knownFnTypes.set(specName + ".encodeJson", TFn([], resTy));
		}
		var synthCtorArgs:Array<IrVar> = [];
		var synthCtorBody:Array<IrExpr> = [];
		var synthCtorSig:Array<IrFnArg> = [];
		var synthSelfTy = TClass(specFull, []);
		var scfi = 0;
		while (scfi < clsFields.length) {
			var scf = clsFields[scfi];
			if (!scf.isStatic && switch (scf.kind) { case IFKVar(_, _): true; case _: false; }) {
				var argV:IrVar = {
					id: nextVarId,
					name: scf.name,
					ty: scf.ty,
					isMutable: false,
					isInout: false,
					isCaptured: false,
					floatRole: FRNone,
					useMode: UMRead,
					span: scf.span
				};
				nextVarId = nextVarId + 1;
				synthCtorArgs.push(argV);
				synthCtorSig.push({ name: scf.name, ty: scf.ty, isOptional: false });
				synthCtorBody.push({
					kind: EBinOp(
						BOAssign,
						{ kind: EField({ kind: EConst(ICThis), ty: synthSelfTy, span: scf.span, floatRole: FRNone, useMode: UMRead }, scf.name, false), ty: scf.ty, span: scf.span, floatRole: FRNone, useMode: UMRead },
						{ kind: ELocal(argV), ty: scf.ty, span: scf.span, floatRole: FRNone, useMode: UMRead }
					),
					ty: TVoid,
					span: scf.span,
					floatRole: FRNone,
					useMode: UMRead
				});
			}
			scfi = scfi + 1;
		}
		var synthCtor:IrField = {
			name: "new",
			meta: [],
			isPublic: true,
			isStatic: false,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: TFn(synthCtorSig, TVoid),
			kind: IFKMethod({
				args: synthCtorArgs,
				retTy: TVoid,
				body: { kind: EBlock(synthCtorBody), ty: TVoid, span: irSpan, floatRole: FRNone, useMode: UMRead },
				span: irSpan,
				resultEscape: REValueResult
			}),
			init: null,
			declOrder: clsFields.length + 1,
			span: irSpan
		};
		decls.push(IDClass({
			typeId: tid,
			fullName: specFull,
			pack: activeModPack,
			name: specName,
			meta: [],
			metaFlags: ta.vis == VPrivate ? DeclMetaFlags.PRIVATE : DeclMetaFlags.NONE,
			reprRole: RRDataClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: ifaces,
			ctor: synthCtor,
			fields: clsFields,
			statics: [],
			declOrder: decls.length,
			span: irSpan,
			originTag: RONamed
		}));
		return specFull;
	}

	function ensureTyPlusFnConcrete(fnName:String, baseRecFull:String):Null<String> {
		var fnKey = currentModName + "." + fnName;
		var baseShort = shortTypeName(baseRecFull);
		var cacheKey = fnKey + "__" + baseShort;
		var existing = tyPlusConcreteFns.get(cacheKey);
		if (existing != null) {
			return existing;
		}
		var fn = tyPlusGenericFnDecls.get(fnKey);
		var topStatics = activeModTopStatics;
		if (fn == null || fn.typeParams.length == 0 || topStatics == null) {
			return null;
		}
		var specFnName = fn.name + "__" + baseShort;
		tyPlusConcreteFns.set(cacheKey, specFnName);

		var nextAliasOv = new HashMap<String, String>();
		var ali = 0;
		while (ali < tyPlusAliasShortList.length) {
			var ak = tyPlusAliasShortList[ali];
			var specAlias = ensureTyPlusAliasConcrete(ak, baseRecFull);
			if (specAlias != null) {
				nextAliasOv.set(ak, specAlias);
			}
			ali = ali + 1;
		}
		var nextFnOv = new HashMap<String, String>();
		var fki = 0;
		while (fki < tyPlusGenericFnKeyList.length) {
			var fk = tyPlusGenericFnKeyList[fki];
			var fPrefix = currentModName + ".";
			if (fk.indexOf(fPrefix) == 0) {
				var otherName = fk.substring(fPrefix.length);
				if (otherName != fn.name) {
					var single = new HashMap<String, Bool>();
					single.set(fk, true);
					if (fnBodyCallsAnyFn(fn.body, currentModName, single)) {
						var depSpec = ensureTyPlusFnConcrete(otherName, baseRecFull);
						if (depSpec != null) {
							nextFnOv.set(otherName, depSpec);
						}
					}
				}
			}
			fki = fki + 1;
		}

		var savedAliasOv = activeTyPlusAliasNames;
		var savedFnOv = activeTyPlusFnNames;
		var savedTpOv = activeTypeParamOverrides;
		var savedFnStateKey = currentFnKey;
		var savedFnRetTy = currentFnRetTy;
		var savedScopes = scopes;
		var savedLoopDepths = loopScopeDepths;
		var savedDefers = activeDefers;
		var savedAllDefers = allDeferEntries;
		var savedScopeDepth = scopeDepth;
		var savedNextVarId = nextVarId;
		var savedNextDeferId = nextDeferId;

		var nextTpOv = new HashMap<String, IrType>();
		nextTpOv.set(fn.typeParams[0].name, TClass(baseRecFull, []));

		activeTyPlusAliasNames = nextAliasOv;
		activeTyPlusFnNames = nextFnOv;
		activeTypeParamOverrides = nextTpOv;

		var specFn:FnDecl = {
			vis: fn.vis,
			attrs: fn.attrs,
			name: specFnName,
			typeParams: [],
			params: fn.params,
			retType: fn.retType,
			whereBounds: [],
			fromParam: fn.fromParam,
			effect: fn.effect,
			isFlow: fn.isFlow,
			isExtern: fn.isExtern,
			body: fn.body,
			span: fn.span
		};
		var loweredSpec = lowerFnField(currentModName, specFn, null, true, topStatics.length);
		loweredSpec.declOrder = topStatics.length;
		knownFnTypes.set(currentModName + "." + specFnName, loweredSpec.ty);
		topStatics.push(loweredSpec);

		activeTyPlusAliasNames = savedAliasOv;
		activeTyPlusFnNames = savedFnOv;
		activeTypeParamOverrides = savedTpOv;
		currentFnKey = savedFnStateKey;
		currentFnRetTy = savedFnRetTy;
		scopes = savedScopes;
		loopScopeDepths = savedLoopDepths;
		activeDefers = savedDefers;
		allDeferEntries = savedAllDefers;
		scopeDepth = savedScopeDepth;
		nextVarId = savedNextVarId;
		nextDeferId = savedNextDeferId;
		return specFnName;
	}

	function lowerTypeAliasDecl(
		modName:String,
		modPack:Array<String>,
		ta:TypeAliasDecl,
		ts:Null<TypeDeclScheme>,
		declOrder:Int
	):IrTypedefDecl {
		var tid = nextTypeId;
		nextTypeId = nextTypeId + 1;
		var savedTps = activeTypeParams;
		clearActiveTypeParams();
		var irTypeParams = lowerTypeParams(ta.typeParams, tid);
		var targetTy = ts != null && ts.aliasTarget != null ? lowerBeepType(ts.aliasTarget) : lowerTypeExpr(ta.target);
		var fq = fullTypeName(modName, ta.name);
		switch (targetTy) {
			case TAnon(_, anonFields):
				var fmap = new HashMap<String, IrType>();
				var fkeys:Array<String> = [];
				var afi = 0;
				while (afi < anonFields.length) {
					if (!fmap.exists(anonFields[afi].name)) fkeys.push(anonFields[afi].name);
					fmap.set(anonFields[afi].name, anonFields[afi].ty);
					afi = afi + 1;
				}
				knownRecordFields.set(fq, fmap);
				knownRecordFieldKeys.set(fq, fkeys);
				if (irTypeParams.length > 0) {
					knownRecordTypeParams.set(fq, irTypeParams);
				}
			case _:
		}
		var mFlags = DeclMetaFlags.NONE;
		if (ta.vis == VPrivate) {
			mFlags = mFlags | DeclMetaFlags.PRIVATE;
		}
		activeTypeParams = savedTps;
		return {
			typeId: tid,
			fullName: fullTypeName(modName, ta.name),
			pack: modPack,
			name: ta.name,
			meta: [],
			metaFlags: mFlags,
			typeParams: irTypeParams,
			target: targetTy,
			declOrder: declOrder,
			span: toIrSpan(ta.span)
		};
	}

	function resetFnState(fnKey:String):Void {
		currentFnKey = fnKey;
		currentFnRetTy = TVoid;
		nextVarId = 1;
		nextDeferId = 1;
		scopes = [];
		loopScopeDepths = [];
		activeDefers = [];
		allDeferEntries = [];
		scopeDepth = 0;
	}

	function collectDefersDownTo(minDepth:Int):Array<IrExpr> {
		var out:Array<IrExpr> = [];
		var i = activeDefers.length - 1;
		while (i >= 0) {
			var d = activeDefers[i];
			if (d.scopeDepth >= minDepth) {
				out.push(d.lowered);
			}
			i = i - 1;
		}
		return out;
	}

	function pushScope():Void {
		scopeDepth = scopeDepth + 1;
		scopes.push({
			vars: new HashMap<String, IrVar>(),
			names: [],
			depth: scopeDepth
		});
	}

	function popScopeDefers():Array<IrExpr> {
		var out:Array<IrExpr> = [];
		var keep:Array<ActiveDefer> = [];
		var i = activeDefers.length - 1;
		while (i >= 0) {
			var d = activeDefers[i];
			if (d.scopeDepth == scopeDepth) {
				out.push(d.lowered);
			} else {
				keep.push(d);
			}
			i = i - 1;
		}
		var restored:Array<ActiveDefer> = [];
		var j = keep.length - 1;
		while (j >= 0) {
			restored.push(keep[j]);
			j = j - 1;
		}
		activeDefers = restored;
		return out;
	}

	function popScope():Void {
		if (scopes.length > 0) {
			scopes.pop();
			scopeDepth = scopeDepth - 1;
		}
	}

	function allocVar(
		name:String,
		ty:IrType,
		isMut:Bool,
		isInout:Bool,
		span:Span
	):IrVar {
		var vid = nextVarId;
		nextVarId = nextVarId + 1;
		var own = localOwnership(currentFnKey, name);
		var nonEsc = own != null ? own.nonEscapingMut : false;
		if (nonEsc) {
			hasNonEscapingMutInProgram = true;
		}
		if (own != null && own.containsCowContainer) {
			hasCowInProgram = true;
		}
		var ownershipKind:OwnershipKind = isInout ? OKInout : OKOwned;
		var v:IrVar = {
			id: vid,
			name: name,
			ty: ty,
			isMutable: isMut,
			isInout: isInout,
			isCaptured: false,
			floatRole: floatRoleOfIrType(ty),
			useMode: isInout ? UMMutBorrow : UMRead,
			span: toIrSpan(span),
			ownership: ownershipKind,
			nonEscapingMut: nonEsc
		};
		if (scopes.length > 0) {
			var top = scopes[scopes.length - 1];
			top.vars.set(name, v);
			top.names.push(name);
		}
		return v;
	}

	function lookupVar(name:String):Null<IrVar> {
		var i = scopes.length - 1;
		while (i >= 0) {
			var v = scopes[i].vars.get(name);
			if (v != null) {
				return v;
			}
			i = i - 1;
		}
		return null;
	}

	function markVarCaptured(id:Int):Void {
		var si = 0;
		while (si < scopes.length) {
			var frame = scopes[si];
			var ni = 0;
			while (ni < frame.names.length) {
				var v = frame.vars.get(frame.names[ni]);
				if (v != null && v.id == id) {
					v.isCaptured = true;
				}
				ni = ni + 1;
			}
			si = si + 1;
		}
	}

	function wrapTailReturn(expr:IrExpr):IrExpr {
		return switch (expr.kind) {
			case EReturn(_):
				expr;
			case EBlock(stmts) if (stmts.length > 0):
				var next:Array<IrExpr> = [];
				var i = 0;
				while (i < stmts.length) {
					next.push(i == stmts.length - 1 ? wrapTailReturn(stmts[i]) : stmts[i]);
					i = i + 1;
				}
				{ kind: EBlock(next), ty: expr.ty, span: expr.span, floatRole: expr.floatRole, useMode: expr.useMode };
			case EIf(cond, thenE, elseE) if (elseE != null):
				{ kind: EIf(cond, wrapTailReturn(thenE), wrapTailReturn(elseE)), ty: expr.ty, span: expr.span, floatRole: expr.floatRole, useMode: expr.useMode };
			case ESwitch(subj, cases, def, isEx):
				var nextCases:Array<IrSwitchCase> = [];
				var ci = 0;
				while (ci < cases.length) {
					var c = cases[ci];
					nextCases.push({ values: c.values, body: wrapTailReturn(c.body), span: c.span });
					ci = ci + 1;
				}
				var nextDef:Null<IrExpr> = def != null ? wrapTailReturn(def) : null;
				{ kind: ESwitch(subj, nextCases, nextDef, isEx), ty: expr.ty, span: expr.span, floatRole: expr.floatRole, useMode: expr.useMode };
			case _:
				{ kind: EReturn(expr), ty: TVoid, span: expr.span, floatRole: FRNone, useMode: UMRead };
		};
	}

	function lowerFnField(
		modName:String,
		fn:FnDecl,
		typedFn:Null<TypedFn>,
		isStatic:Bool,
		declOrder:Int,
		?selfTy:IrType,
		stripSelf:Bool = false
	):IrField {
		resetFnState(modName + "." + fn.name);
		var savedSelfTy = activeSelfTy;
		activeSelfTy = selfTy;
		var savedTps = activeTypeParams;
		var savedTpNames = activeTypeParamNames;
		if (fn.typeParams.length > 0) {
			var nextTps = new HashMap<String, IrTypeParamInfo>();
			var nextTpNames:Array<String> = [];
			for (ek in activeTypeParamNames) {
				var ev = activeTypeParams.get(ek);
				if (ev != null) {
					nextTps.set(ek, ev);
					nextTpNames.push(ek);
				}
			}
			activeTypeParams = nextTps;
			activeTypeParamNames = nextTpNames;
			lowerTypeParams(fn.typeParams, nextTypeId);
		}
		pushScope();

		var argVars:Array<IrVar> = [];
		var fnArgs:Array<IrFnArg> = [];
		var pi = 0;
		while (pi < fn.params.length) {
			var p = fn.params[pi];
			if (stripSelf && !isStatic && selfTy != null && pi == 0 && p.name == "self") {
				pi = pi + 1;
				continue;
			}
			var pTy:IrType = lowerOptTypeExpr(p.ty);
			if (typedFn != null && pi < typedFn.scheme.params.length) {
				pTy = lowerBeepType(typedFn.scheme.params[pi].ty);
			}
			if (p.name == "self" && selfTy != null && switch (pTy) { case TVoid: true; case _: false; }) {
				pTy = selfTy;
			}
			var v = allocVar(p.name, pTy, p.isMut || p.isInout, p.isInout, p.span);
			argVars.push(v);
			fnArgs.push({
				name: p.name,
				ty: pTy,
				isOptional: p.defaultExpr != null
			});
			pi = pi + 1;
		}

		var annotRetTy:IrType = lowerOptTypeExpr(fn.retType);
		var retTy:IrType = annotRetTy;
		if (typedFn != null) {
			retTy = switch (typedFn.inferredRet) {
				case BTNever: lowerBeepType(typedFn.scheme.retType);
				case _: lowerBeepType(typedFn.inferredRet);
			};
			retTy = restoreNominalReturnType(retTy, annotRetTy);
		}
		currentFnRetTy = retTy;

		var bodyExpr:Null<IrExpr> = null;
		if (fn.body != null) {
			switch (fn.body) {
				case FBlock(stmts):
					var out:Array<IrExpr> = [];
					var endsWithReturn = false;
					var si = 0;
					while (si < stmts.length) {
						var loweredSt = lowerStmt(stmts[si]);
						var hoistedSt = hoistPropagateExpr(loweredSt, out);
						out.push(hoistedSt);
						if (si == stmts.length - 1) {
							endsWithReturn = isAlwaysTerminatingIrExpr(hoistedSt);
						}
						si = si + 1;
					}
					var deferCleanup = popScopeDefers();
					if (!endsWithReturn) {
						var di = 0;
						while (di < deferCleanup.length) {
							out.push(deferCleanup[di]);
							di = di + 1;
						}
						if (!isVoidType(retTy) && out.length > 0 && deferCleanup.length == 0) {
							out[out.length - 1] = wrapTailReturn(out[out.length - 1]);
						}
					}
					bodyExpr = makeExpr(EBlock(out), retTy, fn.span);
				case FExpr(e):
					var le = lowerExpr(e);
					var deferCleanup = popScopeDefers();
					if (deferCleanup.length > 0) {
						var tmp = allocVar("__ret_" + Std.string(nextVarId), le.ty, false, false, fn.span);
						var seq:Array<IrExpr> = [];
						seq.push(makeExpr(EVar(tmp, le), TVoid, fn.span));
						var di = 0;
						while (di < deferCleanup.length) {
							seq.push(deferCleanup[di]);
							di = di + 1;
						}
						seq.push(makeExpr(ELocal(tmp), le.ty, fn.span));
						bodyExpr = makeExpr(EBlock(seq), retTy, fn.span);
					} else {
						bodyExpr = le;
					}
			}
		}

		if (bodyExpr != null) {
			var stripWrap = function(e:IrExpr):IrExpr {
				return switch (e.kind) {
					case EMeta(m, inner) if (m.name != BirMeta.MOVE_LOCAL): inner;
					default: e;
				};
			};
			var deferCapturedIds:Array<Int> = [];
			var di = 0;
			while (di < allDeferEntries.length) {
				var ent = allDeferEntries[di];
				var ci = 0;
				while (ci < ent.capturedVarIds.length) {
					if (deferCapturedIds.indexOf(ent.capturedVarIds[ci]) < 0) {
						deferCapturedIds.push(ent.capturedVarIds[ci]);
					}
					ci = ci + 1;
				}
				di = di + 1;
			}
			bodyExpr = insertPerceusInExpr(bodyExpr, [], deferCapturedIds, false, stripWrap);
			var uam = LivenessMove.detectUseAfterMove([bodyExpr], [], stripWrap);
			if (uam.length > 0) {
				addError(LSLoweringError, "use-after-move detected in '" + fn.name + "' (var id " + Std.string(uam[0]) + ")", fn.span);
			}
		}

		popScope();
		activeTypeParams = savedTps;
		activeTypeParamNames = savedTpNames;
		activeSelfTy = savedSelfTy;

		var irFunc:IrFunc = {
			args: argVars,
			retTy: retTy,
			body: bodyExpr,
			span: toIrSpan(fn.span),
			resultEscape: REValueResult
		};
		if (allDeferEntries.length > 0) {
			irFunc.deferStack = {
				entries: allDeferEntries
			};
		}

		return {
			name: fn.name,
			meta: [],
			isPublic: fn.vis == VPublic,
			isStatic: isStatic,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: fn.isExtern,
			ty: TFn(fnArgs, retTy),
			kind: IFKMethod(irFunc),
			init: null,
			declOrder: declOrder,
			span: toIrSpan(fn.span)
		};
	}

	static function anyLaterStmtMentions(stmts:Array<IrExpr>, startIdx:Int, targetId:Int):Bool {
		var idx = startIdx;
		while (idx < stmts.length) {
			if (LivenessMove.exprMentionsLocalId(stmts[idx], targetId)) return true;
			idx = idx + 1;
		}
		return false;
	}

	static function restoreNominalReturnType(inferred:IrType, annotated:IrType):IrType {
		return switch (annotated) {
			case TClass(aName, aArgs):
				switch (inferred) {
					case TAnon(_, _):
						annotated;
					case TClass(iName, iArgs) if (iName == aName && iArgs.length == aArgs.length):
						var nextArgs:Array<IrType> = [];
						var i = 0;
						while (i < iArgs.length) {
							nextArgs.push(restoreNominalReturnType(iArgs[i], aArgs[i]));
							i = i + 1;
						}
						TClass(iName, nextArgs);
					case _:
						inferred;
				}
			case TEnum(aName, aArgs):
				switch (inferred) {
					case TEnum(iName, iArgs) if (iName == aName && iArgs.length == aArgs.length):
						var nextArgs:Array<IrType> = [];
						var i = 0;
						while (i < iArgs.length) {
							nextArgs.push(restoreNominalReturnType(iArgs[i], aArgs[i]));
							i = i + 1;
						}
						TEnum(iName, nextArgs);
					case _:
						inferred;
				}
			case TInterface(aName, aArgs):
				switch (inferred) {
					case TInterface(iName, iArgs) if (iName == aName && iArgs.length == aArgs.length):
						var nextArgs:Array<IrType> = [];
						var i = 0;
						while (i < iArgs.length) {
							nextArgs.push(restoreNominalReturnType(iArgs[i], aArgs[i]));
							i = i + 1;
						}
						TInterface(iName, nextArgs);
					case _:
						inferred;
				}
			case TNull(aInner):
				switch (inferred) {
					case TNull(iInner): TNull(restoreNominalReturnType(iInner, aInner));
					case _: inferred;
				}
			case TAbstract(aName, aArgs, aUnder):
				switch (inferred) {
					case TAbstract(iName, iArgs, iUnder) if (iName == aName && iArgs.length == aArgs.length):
						var nextArgs:Array<IrType> = [];
						var i = 0;
						while (i < iArgs.length) {
							nextArgs.push(restoreNominalReturnType(iArgs[i], aArgs[i]));
							i = i + 1;
						}
						TAbstract(iName, nextArgs, restoreNominalReturnType(iUnder, aUnder));
					case _:
						inferred;
				}
			case _:
				inferred;
		};
	}

	static function isCopyIrType(ty:IrType):Bool {
		return switch (ty) {
			case TVoid | TBool | TInt(_) | TFloat(_) | TParam(_) | TTypeRef(_) | TFn(_, _): true;
			case TAbstract(_, _, underlying): isCopyIrType(underlying);
			case _: false;
		};
	}

	static function hasInt(arr:Array<Int>, val:Int):Bool {
		var i = 0;
		while (i < arr.length) {
			if (arr[i] == val) return true;
			i = i + 1;
		}
		return false;
	}

	static function findIrVarById(vars:Array<IrVar>, id:Int):Null<IrVar> {
		var i = 0;
		while (i < vars.length) {
			if (vars[i].id == id) return vars[i];
			i = i + 1;
		}
		return null;
	}

	static function isAlwaysTerminatingIrExpr(e:IrExpr):Bool {
		return switch (e.kind) {
			case EReturn(_) | EThrow(_) | EBreak | EContinue: true;
			case EMeta(_, inner): isAlwaysTerminatingIrExpr(inner);
			case EBlock(ss): ss.length > 0 && isAlwaysTerminatingIrExpr(ss[ss.length - 1]);
			case _: false;
		};
	}

	static function makeDropLocalMeta(v:IrVar, span:IrSpan):IrExpr {
		return {
			kind: EMeta({ name: BirMeta.DROP_LOCAL, params: [] }, { kind: ELocal(v), ty: v.ty, span: span, floatRole: v.floatRole, useMode: UMRead }),
			ty: TVoid,
			span: span,
			floatRole: FRNone,
			useMode: UMRead
		};
	}

	static function makeMoveLocalMeta(v:IrVar, span:IrSpan):IrExpr {
		return {
			kind: EMeta({ name: BirMeta.MOVE_LOCAL, params: [] }, { kind: ELocal(v), ty: v.ty, span: span, floatRole: v.floatRole, useMode: UMMove }),
			ty: v.ty,
			span: span,
			floatRole: v.floatRole,
			useMode: UMMove
		};
	}

	static function tryWrapMoveInStmt(stmt:IrExpr, moveVarId:Int):{ expr:IrExpr, moved:Bool } {
		return switch (stmt.kind) {
			case ELocal(v) if (v.id == moveVarId):
				{ expr: makeMoveLocalMeta(v, stmt.span), moved: true };
			case EReturn(val) if (val != null):
				switch (val.kind) {
					case ELocal(v) if (v.id == moveVarId):
						{ expr: { kind: EReturn(makeMoveLocalMeta(v, val.span)), ty: stmt.ty, span: stmt.span, floatRole: stmt.floatRole, useMode: stmt.useMode }, moved: true };
					case _:
						{ expr: stmt, moved: false };
				}
			case EVar(lhs, init) if (init != null):
				switch (init.kind) {
					case ELocal(v) if (v.id == moveVarId):
						{ expr: { kind: EVar(lhs, makeMoveLocalMeta(v, init.span)), ty: stmt.ty, span: stmt.span, floatRole: stmt.floatRole, useMode: stmt.useMode }, moved: true };
					case _:
						{ expr: stmt, moved: false };
				}
			case EBinOp(BOAssign, lhs, rhs):
				switch (rhs.kind) {
					case ELocal(v) if (v.id == moveVarId):
						{ expr: { kind: EBinOp(BOAssign, lhs, makeMoveLocalMeta(v, rhs.span)), ty: stmt.ty, span: stmt.span, floatRole: stmt.floatRole, useMode: stmt.useMode }, moved: true };
					case _:
						{ expr: stmt, moved: false };
				}
			case _:
				{ expr: stmt, moved: false };
		};
	}

	function collectClosureCapturedIdsInStmts(stmts:Array<IrExpr>, out:Array<Int>):Void {
		var i = 0;
		while (i < stmts.length) {
			collectClosureCapturedIdsInExpr(stmts[i], out);
			i = i + 1;
		}
	}

	function collectClosureCapturedIdsInExpr(e:IrExpr, out:Array<Int>):Void {
		switch (e.kind) {
			case EFunction(f):
				if (f.body != null) {
					collectCapturedVarIds(f.body, out);
				}
			case _:
				LivenessMove.iterChildren(e, function(child:IrExpr):Void {
					collectClosureCapturedIdsInExpr(child, out);
				});
		}
	}

	function insertPerceusInExpr(
		expr:IrExpr,
		outerLocals:Array<IrVar>,
		deferCapturedIds:Array<Int>,
		inLoopBody:Bool,
		stripWrap:IrExpr->IrExpr
	):IrExpr {
		return switch (expr.kind) {
			case EBlock(stmts):
				var nextStmts = insertPerceusInBlock(stmts, outerLocals, deferCapturedIds, inLoopBody, stripWrap);
				{ kind: EBlock(nextStmts), ty: expr.ty, span: expr.span, floatRole: expr.floatRole, useMode: expr.useMode };
			case _:
				if (outerLocals.length > 0) {
					var wrapped = insertPerceusInBlock([expr], outerLocals, deferCapturedIds, inLoopBody, stripWrap);
					wrapped.length == 1 ? wrapped[0] : { kind: EBlock(wrapped), ty: expr.ty, span: expr.span, floatRole: expr.floatRole, useMode: expr.useMode };
				} else {
					switch (expr.kind) {
						case EIf(cond, thenB, elseB):
							var nt = insertPerceusInExpr(thenB, [], deferCapturedIds, inLoopBody, stripWrap);
							var ne = elseB != null ? insertPerceusInExpr(elseB, [], deferCapturedIds, inLoopBody, stripWrap) : null;
							{ kind: EIf(cond, nt, ne), ty: expr.ty, span: expr.span, floatRole: expr.floatRole, useMode: expr.useMode };
						case EWhile(cond, body, isDoWhile):
							var nb = insertPerceusInExpr(body, [], deferCapturedIds, true, stripWrap);
							{ kind: EWhile(cond, nb, isDoWhile), ty: expr.ty, span: expr.span, floatRole: expr.floatRole, useMode: expr.useMode };
						case ERangeFor(v, startE, endE, body):
							var nb = insertPerceusInExpr(body, [], deferCapturedIds, true, stripWrap);
							{ kind: ERangeFor(v, startE, endE, nb), ty: expr.ty, span: expr.span, floatRole: expr.floatRole, useMode: expr.useMode };
						case ESwitch(subject, cases, defaultBody, isExhaustive):
							var newCases:Array<IrSwitchCase> = [];
							var ci = 0;
							while (ci < cases.length) {
								var c = cases[ci];
								newCases.push({
									values: c.values,
									body: insertPerceusInExpr(c.body, [], deferCapturedIds, inLoopBody, stripWrap),
									span: c.span
								});
								ci = ci + 1;
							}
							var newDefault = defaultBody != null ? insertPerceusInExpr(defaultBody, [], deferCapturedIds, inLoopBody, stripWrap) : null;
							{ kind: ESwitch(subject, newCases, newDefault, isExhaustive), ty: expr.ty, span: expr.span, floatRole: expr.floatRole, useMode: expr.useMode };
						case EFunction(fn):
							var newBody = fn.body != null ? insertPerceusInExpr(fn.body, [], [], false, stripWrap) : null;
							var nextFn:IrFunc = {
								args: fn.args,
								retTy: fn.retTy,
								body: newBody,
								span: fn.span,
								resultEscape: fn.resultEscape,
								deferStack: fn.deferStack
							};
							{ kind: EFunction(nextFn), ty: expr.ty, span: expr.span, floatRole: expr.floatRole, useMode: expr.useMode };
						case ETry(body, catches):
							var newBody = insertPerceusInExpr(body, [], deferCapturedIds, inLoopBody, stripWrap);
							var newCatches:Array<IrCatch> = [];
							var cti = 0;
							while (cti < catches.length) {
								var ct = catches[cti];
								newCatches.push({
									local: ct.local,
									body: insertPerceusInExpr(ct.body, [], deferCapturedIds, inLoopBody, stripWrap),
									span: ct.span
								});
								cti = cti + 1;
							}
							{ kind: ETry(newBody, newCatches), ty: expr.ty, span: expr.span, floatRole: expr.floatRole, useMode: expr.useMode };
						case _:
							expr;
					}
				}
		};
	}

	function insertPerceusInBlock(
		stmts:Array<IrExpr>,
		outerLocals:Array<IrVar>,
		deferCapturedIds:Array<Int>,
		inLoopBody:Bool,
		stripWrap:IrExpr->IrExpr
	):Array<IrExpr> {
		var blockLocals:Array<IrVar> = [];
		var oi = 0;
		while (oi < outerLocals.length) {
			var ov = outerLocals[oi];
			if (!isCopyIrType(ov.ty) && findIrVarById(blockLocals, ov.id) == null) {
				blockLocals.push(ov);
			}
			oi = oi + 1;
		}
		var si = 0;
		while (si < stmts.length) {
			switch (stmts[si].kind) {
				case EVar(v, _):
					if (!isCopyIrType(v.ty) && findIrVarById(blockLocals, v.id) == null) {
						blockLocals.push(v);
					}
				case _:
			}
			si = si + 1;
		}

		var closureCapturedIds:Array<Int> = [];
		collectClosureCapturedIdsInStmts(stmts, closureCapturedIds);

		var lastMention = LivenessMove.computeLastMentionMap(stmts, stripWrap);
		var movedIds:Array<Int> = [];
		var droppedIds:Array<Int> = [];
		var declaredBefore:Array<Int> = [];
		var oii = 0;
		while (oii < outerLocals.length) {
			declaredBefore.push(outerLocals[oii].id);
			oii = oii + 1;
		}

		var out:Array<IrExpr> = [];

		// Drop outer branch-owned locals that are never mentioned in this branch.
		var ui = 0;
		while (ui < outerLocals.length) {
			var ov = outerLocals[ui];
			if (!isCopyIrType(ov.ty)
				&& !lastMention.exists(ov.id)
				&& !hasInt(deferCapturedIds, ov.id)
				&& !hasInt(closureCapturedIds, ov.id)
				&& !hasInt(droppedIds, ov.id)) {
				droppedIds.push(ov.id);
				out.push(makeDropLocalMeta(ov, stmts.length > 0 ? stmts[0].span : toIrSpan(zeroSpan())));
			}
			ui = ui + 1;
		}

		var i = 0;
		while (i < stmts.length) {
			var stmt = stmts[i];
			var branchHandledIds:Array<Int> = [];

			// Branch cloning for EIf when a non-copy local ends its lifetime inside the branch.
			if (!inLoopBody) {
				switch (stmt.kind) {
					case EIf(cond, thenB, elseB):
						var branchOwned:Array<IrVar> = [];
						var bi = 0;
						while (bi < blockLocals.length) {
							var bv = blockLocals[bi];
							var lastIdx = lastMention.exists(bv.id) ? lastMention.get(bv.id) : -1;
							if (lastIdx == i
								&& hasInt(declaredBefore, bv.id)
								&& !hasInt(movedIds, bv.id)
								&& !hasInt(droppedIds, bv.id)
								&& !hasInt(deferCapturedIds, bv.id)
								&& !hasInt(closureCapturedIds, bv.id)
								&& !LivenessMove.exprMentionsLocalId(cond, bv.id)) {
								branchOwned.push(bv);
								branchHandledIds.push(bv.id);
								droppedIds.push(bv.id);
							}
							bi = bi + 1;
						}
						if (branchOwned.length > 0) {
							var newThen = insertPerceusInExpr(thenB, branchOwned, deferCapturedIds, false, stripWrap);
							var newElse = elseB != null
								? insertPerceusInExpr(elseB, branchOwned, deferCapturedIds, false, stripWrap)
								: { kind: EBlock([for (bv in branchOwned) makeDropLocalMeta(bv, stmt.span)]), ty: TVoid, span: stmt.span, floatRole: FRNone, useMode: UMRead };
							stmt = { kind: EIf(cond, newThen, newElse), ty: stmt.ty, span: stmt.span, floatRole: stmt.floatRole, useMode: stmt.useMode };
						} else {
							var newThen = insertPerceusInExpr(thenB, [], deferCapturedIds, false, stripWrap);
							var newElse = elseB != null ? insertPerceusInExpr(elseB, [], deferCapturedIds, false, stripWrap) : null;
							stmt = { kind: EIf(cond, newThen, newElse), ty: stmt.ty, span: stmt.span, floatRole: stmt.floatRole, useMode: stmt.useMode };
						}
					case EWhile(cond, body, isDoWhile):
						var newBody = insertPerceusInExpr(body, [], deferCapturedIds, true, stripWrap);
						stmt = { kind: EWhile(cond, newBody, isDoWhile), ty: stmt.ty, span: stmt.span, floatRole: stmt.floatRole, useMode: stmt.useMode };
					case ERangeFor(v, startE, endE, body):
						var newBody = insertPerceusInExpr(body, [], deferCapturedIds, true, stripWrap);
						stmt = { kind: ERangeFor(v, startE, endE, newBody), ty: stmt.ty, span: stmt.span, floatRole: stmt.floatRole, useMode: stmt.useMode };
					case EBlock(inner):
						stmt = { kind: EBlock(insertPerceusInBlock(inner, [], deferCapturedIds, inLoopBody, stripWrap)), ty: stmt.ty, span: stmt.span, floatRole: stmt.floatRole, useMode: stmt.useMode };
					case ESwitch(subject, cases, defaultBody, isExhaustive):
						var swBranchOwned:Array<IrVar> = [];
						var sbi = 0;
						while (sbi < blockLocals.length) {
							var sbv = blockLocals[sbi];
							var sbLastIdx = lastMention.exists(sbv.id) ? lastMention.get(sbv.id) : -1;
							if (sbLastIdx == i
								&& hasInt(declaredBefore, sbv.id)
								&& !hasInt(movedIds, sbv.id)
								&& !hasInt(droppedIds, sbv.id)
								&& !hasInt(deferCapturedIds, sbv.id)
								&& !hasInt(closureCapturedIds, sbv.id)
								&& !LivenessMove.exprMentionsLocalId(subject, sbv.id)) {
								swBranchOwned.push(sbv);
								branchHandledIds.push(sbv.id);
								droppedIds.push(sbv.id);
							}
							sbi = sbi + 1;
						}
						var newCases:Array<IrSwitchCase> = [];
						var sci = 0;
						while (sci < cases.length) {
							var sc = cases[sci];
							newCases.push({
								values: sc.values,
								body: insertPerceusInExpr(sc.body, swBranchOwned, deferCapturedIds, false, stripWrap),
								span: sc.span
							});
							sci = sci + 1;
						}
						var newDefault = defaultBody != null
							? insertPerceusInExpr(defaultBody, swBranchOwned, deferCapturedIds, false, stripWrap)
							: (!isExhaustive && swBranchOwned.length > 0
								? { kind: EBlock([for (bv in swBranchOwned) makeDropLocalMeta(bv, stmt.span)]), ty: TVoid, span: stmt.span, floatRole: FRNone, useMode: UMRead }
								: null);
						stmt = { kind: ESwitch(subject, newCases, newDefault, isExhaustive), ty: stmt.ty, span: stmt.span, floatRole: stmt.floatRole, useMode: stmt.useMode };
					case EFunction(fn):
						var newBody = fn.body != null ? insertPerceusInExpr(fn.body, [], [], false, stripWrap) : null;
						var nextFn:IrFunc = {
							args: fn.args,
							retTy: fn.retTy,
							body: newBody,
							span: fn.span,
							resultEscape: fn.resultEscape,
							deferStack: fn.deferStack
						};
						stmt = { kind: EFunction(nextFn), ty: stmt.ty, span: stmt.span, floatRole: stmt.floatRole, useMode: stmt.useMode };
					case ETry(body, catches):
						var newBody = insertPerceusInExpr(body, [], deferCapturedIds, false, stripWrap);
						var newCatches:Array<IrCatch> = [];
						var cti = 0;
						while (cti < catches.length) {
							var ct = catches[cti];
							newCatches.push({
								local: ct.local,
								body: insertPerceusInExpr(ct.body, [], deferCapturedIds, false, stripWrap),
								span: ct.span
							});
							cti = cti + 1;
						}
						stmt = { kind: ETry(newBody, newCatches), ty: stmt.ty, span: stmt.span, floatRole: stmt.floatRole, useMode: stmt.useMode };
					case _:
				}
			} else {
				switch (stmt.kind) {
					case EWhile(cond, body, isDoWhile):
						stmt = { kind: EWhile(cond, insertPerceusInExpr(body, [], deferCapturedIds, true, stripWrap), isDoWhile), ty: stmt.ty, span: stmt.span, floatRole: stmt.floatRole, useMode: stmt.useMode };
					case ERangeFor(v, startE, endE, body):
						stmt = { kind: ERangeFor(v, startE, endE, insertPerceusInExpr(body, [], deferCapturedIds, true, stripWrap)), ty: stmt.ty, span: stmt.span, floatRole: stmt.floatRole, useMode: stmt.useMode };
					case EIf(cond, thenB, elseB):
						var newThen = insertPerceusInExpr(thenB, [], deferCapturedIds, true, stripWrap);
						var newElse = elseB != null ? insertPerceusInExpr(elseB, [], deferCapturedIds, true, stripWrap) : null;
						stmt = { kind: EIf(cond, newThen, newElse), ty: stmt.ty, span: stmt.span, floatRole: stmt.floatRole, useMode: stmt.useMode };
					case EBlock(inner):
						stmt = { kind: EBlock(insertPerceusInBlock(inner, [], deferCapturedIds, true, stripWrap)), ty: stmt.ty, span: stmt.span, floatRole: stmt.floatRole, useMode: stmt.useMode };
					case ESwitch(subject, cases, defaultBody, isExhaustive):
						var newCases:Array<IrSwitchCase> = [];
						var sci = 0;
						while (sci < cases.length) {
							var sc = cases[sci];
							newCases.push({
								values: sc.values,
								body: insertPerceusInExpr(sc.body, [], deferCapturedIds, true, stripWrap),
								span: sc.span
							});
							sci = sci + 1;
						}
						var newDefault = defaultBody != null ? insertPerceusInExpr(defaultBody, [], deferCapturedIds, true, stripWrap) : null;
						stmt = { kind: ESwitch(subject, newCases, newDefault, isExhaustive), ty: stmt.ty, span: stmt.span, floatRole: stmt.floatRole, useMode: stmt.useMode };
					case EFunction(fn):
						var newBody = fn.body != null ? insertPerceusInExpr(fn.body, [], [], false, stripWrap) : null;
						var nextFn:IrFunc = {
							args: fn.args,
							retTy: fn.retTy,
							body: newBody,
							span: fn.span,
							resultEscape: fn.resultEscape,
							deferStack: fn.deferStack
						};
						stmt = { kind: EFunction(nextFn), ty: stmt.ty, span: stmt.span, floatRole: stmt.floatRole, useMode: stmt.useMode };
					case ETry(body, catches):
						var newBody = insertPerceusInExpr(body, [], deferCapturedIds, true, stripWrap);
						var newCatches:Array<IrCatch> = [];
						var cti = 0;
						while (cti < catches.length) {
							var ct = catches[cti];
							newCatches.push({
								local: ct.local,
								body: insertPerceusInExpr(ct.body, [], deferCapturedIds, true, stripWrap),
								span: ct.span
							});
							cti = cti + 1;
						}
						stmt = { kind: ETry(newBody, newCatches), ty: stmt.ty, span: stmt.span, floatRole: stmt.floatRole, useMode: stmt.useMode };
					case _:
				}
			}

			var actions = LivenessMove.computeLastUseActions(
				stmts,
				i,
				blockLocals,
				deferCapturedIds,
				[],
				isCopyIrType,
				stripWrap,
				movedIds,
				null,
				lastMention,
				inLoopBody
			);

			var pendingDrops:Array<IrVar> = [];
			var mi = 0;
			while (mi < actions.lastUseMoveIds.length) {
				var mid = actions.lastUseMoveIds[mi];
				if (!hasInt(branchHandledIds, mid)
					&& !hasInt(movedIds, mid)
					&& !hasInt(droppedIds, mid)
					&& !hasInt(deferCapturedIds, mid)
					&& !hasInt(closureCapturedIds, mid)
					&& !anyLaterStmtMentions(stmts, i + 1, mid)) {
					var mv = findIrVarById(blockLocals, mid);
					if (mv != null) {
						var wrapped = tryWrapMoveInStmt(stmt, mid);
						if (wrapped.moved) {
							stmt = wrapped.expr;
							movedIds.push(mid);
						} else {
							droppedIds.push(mid);
							pendingDrops.push(mv);
						}
					}
				}
				mi = mi + 1;
			}

			var di = 0;
			while (di < actions.dropLocalIds.length) {
				var did = actions.dropLocalIds[di];
				if (!hasInt(branchHandledIds, did)
					&& !hasInt(movedIds, did)
					&& !hasInt(droppedIds, did)
					&& !hasInt(deferCapturedIds, did)
					&& !hasInt(closureCapturedIds, did)
					&& !anyLaterStmtMentions(stmts, i + 1, did)) {
					var dv = findIrVarById(blockLocals, did);
					if (dv != null) {
						droppedIds.push(did);
						pendingDrops.push(dv);
					}
				}
				di = di + 1;
			}

			switch (stmt.kind) {
				case EVar(v, init):
					if (!hasInt(declaredBefore, v.id)) {
						declaredBefore.push(v.id);
					}
					if (!isCopyIrType(v.ty)
						&& init != null
						&& !lastMention.exists(v.id)
						&& !anyLaterStmtMentions(stmts, i + 1, v.id)
						&& !hasInt(movedIds, v.id)
						&& !hasInt(droppedIds, v.id)
						&& !hasInt(deferCapturedIds, v.id)
						&& !hasInt(closureCapturedIds, v.id)) {
						droppedIds.push(v.id);
						pendingDrops.push(v);
					}
				case EWhile(_, _, _) | ERangeFor(_, _, _, _):
					if (!inLoopBody) {
						var li = 0;
						while (li < blockLocals.length) {
							var lv = blockLocals[li];
							var lastIdx = lastMention.exists(lv.id) ? lastMention.get(lv.id) : -1;
							if (lastIdx == i
								&& hasInt(declaredBefore, lv.id)
								&& !hasInt(branchHandledIds, lv.id)
								&& !hasInt(movedIds, lv.id)
								&& !hasInt(droppedIds, lv.id)
								&& !hasInt(deferCapturedIds, lv.id)
								&& !hasInt(closureCapturedIds, lv.id)
								&& !anyLaterStmtMentions(stmts, i + 1, lv.id)) {
								droppedIds.push(lv.id);
								pendingDrops.push(lv);
							}
							li = li + 1;
						}
					}
				case _:
			}

			var isLast = (i == stmts.length - 1);
			if (pendingDrops.length > 0 && isLast) {
				switch (stmt.kind) {
					case EReturn(retVal) if (retVal != null && !isVoidType(retVal.ty)):
						var retTmp = allocVar("__perceus_ret_" + Std.string(nextVarId), retVal.ty, false, false, zeroSpan());
						out.push({ kind: EVar(retTmp, retVal), ty: TVoid, span: stmt.span, floatRole: FRNone, useMode: UMRead });
						for (dv in pendingDrops) {
							out.push(makeDropLocalMeta(dv, stmt.span));
						}
						out.push({ kind: EReturn(makeMoveLocalMeta(retTmp, stmt.span)), ty: stmt.ty, span: stmt.span, floatRole: stmt.floatRole, useMode: stmt.useMode });
					case EReturn(retVal) if (retVal != null):
						for (dv in pendingDrops) {
							if (!LivenessMove.exprMentionsLocalId(retVal, dv.id)) {
								out.push(makeDropLocalMeta(dv, stmt.span));
							}
						}
						out.push(stmt);
					case EReturn(_) | EThrow(_) | EBreak | EContinue:
						for (dv in pendingDrops) {
							out.push(makeDropLocalMeta(dv, stmt.span));
						}
						out.push(stmt);
					case _ if (!isVoidType(stmt.ty) && !isAlwaysTerminatingIrExpr(stmt)):
						var tailTmp = allocVar("__perceus_ret_" + Std.string(nextVarId), stmt.ty, false, false, zeroSpan());
						out.push({ kind: EVar(tailTmp, stmt), ty: TVoid, span: stmt.span, floatRole: FRNone, useMode: UMRead });
						for (dv in pendingDrops) {
							out.push(makeDropLocalMeta(dv, stmt.span));
						}
						out.push(makeMoveLocalMeta(tailTmp, stmt.span));
					case _:
						out.push(stmt);
						for (dv in pendingDrops) {
							out.push(makeDropLocalMeta(dv, stmt.span));
						}
				}
			} else if (pendingDrops.length > 0 && isAlwaysTerminatingIrExpr(stmt)) {
				switch (stmt.kind) {
					case EReturn(retVal) if (retVal != null && !isVoidType(retVal.ty)):
						var retTmp = allocVar("__perceus_ret_" + Std.string(nextVarId), retVal.ty, false, false, zeroSpan());
						out.push({ kind: EVar(retTmp, retVal), ty: TVoid, span: stmt.span, floatRole: FRNone, useMode: UMRead });
						for (dv in pendingDrops) {
							out.push(makeDropLocalMeta(dv, stmt.span));
						}
						out.push({ kind: EReturn(makeMoveLocalMeta(retTmp, stmt.span)), ty: stmt.ty, span: stmt.span, floatRole: stmt.floatRole, useMode: stmt.useMode });
					case EReturn(retVal) if (retVal != null):
						for (dv in pendingDrops) {
							if (!LivenessMove.exprMentionsLocalId(retVal, dv.id)) {
								out.push(makeDropLocalMeta(dv, stmt.span));
							}
						}
						out.push(stmt);
					case _:
						for (dv in pendingDrops) {
							out.push(makeDropLocalMeta(dv, stmt.span));
						}
						out.push(stmt);
				}
			} else {
				out.push(stmt);
				for (dv in pendingDrops) {
					out.push(makeDropLocalMeta(dv, stmt.span));
				}
			}

			i = i + 1;
		}
		return out;
	}

	function collectCapturedVarIds(expr:IrExpr, out:Array<Int>):Void {
		switch (expr.kind) {
			case ELocal(v):
				var found = false;
				var i = 0;
				while (i < out.length) {
					if (out[i] == v.id) {
						found = true;
						break;
					}
					i = i + 1;
				}
				if (!found) {
					out.push(v.id);
					markVarCaptured(v.id);
				}
			case EArray(t, idx):
				collectCapturedVarIds(t, out);
				collectCapturedVarIds(idx, out);
			case EBinOp(_, l, r):
				collectCapturedVarIds(l, out);
				collectCapturedVarIds(r, out);
			case EUnOp(_, _, op):
				collectCapturedVarIds(op, out);
			case EField(t, _, _):
				collectCapturedVarIds(t, out);
			case ECall(c, args):
				collectCapturedVarIds(c, out);
				var i = 0;
				while (i < args.length) {
					collectCapturedVarIds(args[i], out);
					i = i + 1;
				}
			case ENew(_, _, args):
				var i = 0;
				while (i < args.length) {
					collectCapturedVarIds(args[i], out);
					i = i + 1;
				}
			case EVar(_, init):
				if (init != null) collectCapturedVarIds(init, out);
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					collectCapturedVarIds(stmts[i], out);
					i = i + 1;
				}
			case EIf(c, t, el):
				collectCapturedVarIds(c, out);
				collectCapturedVarIds(t, out);
				if (el != null) collectCapturedVarIds(el, out);
			case ERangeFor(_, s, e, b):
				collectCapturedVarIds(s, out);
				collectCapturedVarIds(e, out);
				collectCapturedVarIds(b, out);
			case EWhile(c, b, _):
				collectCapturedVarIds(c, out);
				collectCapturedVarIds(b, out);
			case ESwitch(subj, cases, def, _):
				collectCapturedVarIds(subj, out);
				var i = 0;
				while (i < cases.length) {
					collectCapturedVarIds(cases[i].body, out);
					i = i + 1;
				}
				if (def != null) collectCapturedVarIds(def, out);
			case EReturn(val):
				if (val != null) collectCapturedVarIds(val, out);
			case ECast(e, _, _):
				collectCapturedVarIds(e, out);
			case EArrayDecl(els):
				var i = 0;
				while (i < els.length) {
					collectCapturedVarIds(els[i], out);
					i = i + 1;
				}
			case EObjectDecl(_, fields):
				var i = 0;
				while (i < fields.length) {
					collectCapturedVarIds(fields[i].expr, out);
					i = i + 1;
				}
			case EMeta(_, inner):
				collectCapturedVarIds(inner, out);
			case EEnumIndex(e):
				collectCapturedVarIds(e, out);
			case EEnumParameter(e, _, _, _):
				collectCapturedVarIds(e, out);
			case EFunction(fn):
				if (fn.body != null) collectCapturedVarIds(fn.body, out);
			case ETry(b, _):
				collectCapturedVarIds(b, out);
			case EThrow(v):
				collectCapturedVarIds(v, out);
			case EConst(_), ETypeExpr(_), EBreak, EContinue:
		}
	}

	function lowerReturnWithDefers(val:Null<Expr>, span:Span):IrExpr {
		if (activeDefers.length == 0) {
			var lv:Null<IrExpr> = val != null ? lowerExpr(val) : null;
			return makeExpr(EReturn(lv), TVoid, span);
		}
		var seq:Array<IrExpr> = [];
		var retVal:Null<IrExpr> = null;
		if (val != null) {
			var lv = lowerExpr(val);
			var tmp = allocVar("__ret_" + Std.string(nextVarId), lv.ty, false, false, span);
			seq.push(makeExpr(EVar(tmp, lv), TVoid, span));
			retVal = makeExpr(ELocal(tmp), lv.ty, span);
		}
		// Execute all active defers in strict LIFO order while keeping
		// defer-captured variables live (no drop_local/move_local emitted before defer).
		var i = activeDefers.length - 1;
		while (i >= 0) {
			seq.push(activeDefers[i].lowered);
			i = i - 1;
		}
		seq.push(makeExpr(EReturn(retVal), TVoid, span));
		return makeExpr(EBlock(seq), TVoid, span);
	}

	function patternBindingName(pat:Pattern):String {
		return switch (pat) {
			case PIdent(name, _): name;
			default: "_pat_" + Std.string(nextVarId);
		};
	}

	function lowerBreakWithDefers(span:Span):IrExpr {
		if (loopScopeDepths.length > 0 && activeDefers.length > 0) {
			var targetDepth = loopScopeDepths[loopScopeDepths.length - 1];
			var defers = collectDefersDownTo(targetDepth);
			if (defers.length > 0) {
				defers.push(makeExpr(EBreak, TVoid, span));
				return makeExpr(EBlock(defers), TVoid, span);
			}
		}
		return makeExpr(EBreak, TVoid, span);
	}

	function lowerContinueWithDefers(span:Span):IrExpr {
		if (loopScopeDepths.length > 0 && activeDefers.length > 0) {
			var targetDepth = loopScopeDepths[loopScopeDepths.length - 1];
			var defers = collectDefersDownTo(targetDepth);
			if (defers.length > 0) {
				defers.push(makeExpr(EContinue, TVoid, span));
				return makeExpr(EBlock(defers), TVoid, span);
			}
		}
		return makeExpr(EContinue, TVoid, span);
	}

	function isVoidType(ty:IrType):Bool {
		return switch (ty) {
			case TVoid: true;
			case TTypeRef(TVoid): true;
			default: false;
		};
	}

	function joinIrTypes(a:IrType, b:IrType):IrType {
		if (isVoidType(a)) return b;
		if (isVoidType(b)) return a;
		return a;
	}

	function resolveEnumFullName(ty:IrType):Null<String> {
		return switch (ty) {
			case TEnum(fn, _): fn;
			case TClass(fn, _) if (knownEnumNames.exists(fn) || fn == "Result" || fn == "Option"): fn;
			default: null;
		};
	}

	function resolveBuiltinIrEnumDecl(enumFull:String):Null<IrEnumDecl> {
		var canonical = knownTypeNames.get(enumFull);
		var key = canonical != null ? canonical : enumFull;
		var cached = builtinEnumDeclCache.get(key);
		if (cached != null) return cached;
		if (key == "Result" || key == "Option" || key == "std.RoundingMode" || key == "std.bytes.ReadError" || key == "std.json.JsonError" || key == "std.arith.ArithErr") {
			var decl = buildBuiltinEnumDecl(key, 0);
			builtinEnumDeclCache.set(key, decl);
			return decl;
		}
		return null;
	}

	function isEnumExhaustive(enumFull:Null<String>, seenTags:HashMap<String, Bool>):Bool {
		if (enumFull == null) return false;
		var ed = knownEnumDecls.get(enumFull);
		if (ed != null && ed.variants.length > 0) {
			var vi = 0;
			while (vi < ed.variants.length) {
				if (!seenTags.exists(ed.variants[vi].name)) return false;
				vi = vi + 1;
			}
			return true;
		}
		var bEd = resolveBuiltinIrEnumDecl(enumFull);
		if (bEd != null && bEd.ctors.length > 0) {
			var ci = 0;
			while (ci < bEd.ctors.length) {
				if (!seenTags.exists(bEd.ctors[ci].name)) return false;
				ci = ci + 1;
			}
			return true;
		}
		return false;
	}

	function isSyntheticEnumType(modName:String, name:String):Bool {
		var lookupMod = modName.length > 0 ? modName : currentModName;
		var tm = typed.modules.get(lookupMod);
		if (tm == null) return false;
		var ts = tm.typeSchemes.get(name);
		return ts != null && ts.isSyntheticEnum == true;
	}

	function resolveEnumCtorArity(enumFull:String, ctorName:String):Int {
		var en = knownEnumDecls.get(enumFull);
		if (en != null) {
			var i = 0;
			while (i < en.variants.length) {
				if (en.variants[i].name == ctorName) {
					return switch (en.variants[i].payload) {
						case PVUnit: 0;
						case PVTuple(types): types.length;
						case PVNamed(fields): fields.length;
					};
				}
				i = i + 1;
			}
			if (ctorName == "Unknown" && TyperRecords.hasAttr(en.attrs, "open")) {
				return 1;
			}
		}
		var bEd = resolveBuiltinIrEnumDecl(enumFull);
		if (bEd != null) {
			var ci = 0;
			while (ci < bEd.ctors.length) {
				if (bEd.ctors[ci].name == ctorName) {
					return bEd.ctors[ci].args.length;
				}
				ci = ci + 1;
			}
		}
		return 0;
	}

	function resolveEnumCtorIndex(enumFull:String, ctorName:String):Int {
		var en = knownEnumDecls.get(enumFull);
		if (en != null) {
			var i = 0;
			while (i < en.variants.length) {
				if (en.variants[i].name == ctorName) return i;
				i = i + 1;
			}
			if (ctorName == "Unknown" && TyperRecords.hasAttr(en.attrs, "open")) {
				return en.variants.length;
			}
		}
		var bEd = resolveBuiltinIrEnumDecl(enumFull);
		if (bEd != null) {
			var ci = 0;
			while (ci < bEd.ctors.length) {
				if (bEd.ctors[ci].name == ctorName) {
					return bEd.ctors[ci].index;
				}
				ci = ci + 1;
			}
		}
		return -1;
	}

	function resolveEnumPayloadType(enumFull:String, ctorName:String, paramIdx:Int, scrutTy:IrType):IrType {
		var scrutArgs:Array<IrType> = switch (scrutTy) {
			case TEnum(_, args): args;
			case TClass(_, args): args;
			default: [];
		};
		var en = knownEnumDecls.get(enumFull);
		if (en != null) {
			var i = 0;
			while (i < en.variants.length) {
				var v = en.variants[i];
				if (v.name == ctorName) {
					var rawTyExpr:Null<TypeExpr> = switch (v.payload) {
						case PVUnit: null;
						case PVTuple(types):
							paramIdx < types.length ? types[paramIdx] : null;
						case PVNamed(fields):
							paramIdx < fields.length ? fields[paramIdx].ty : null;
					};
					if (rawTyExpr == null) return TVoid;
					switch (rawTyExpr) {
						case TyNamed(path, args, _) if (path.length == 1 && args.length == 0):
							var tname = path[0];
							var ti = 0;
							while (ti < en.typeParams.length) {
								if (en.typeParams[ti].name == tname) {
									if (ti < scrutArgs.length) return scrutArgs[ti];
									return TParam({ name: tname, ownerId: 0, constraints: [] });
								}
								ti = ti + 1;
							}
						default:
					}
					var savedTps = activeTypeParams;
					clearActiveTypeParams();
					var tpIdx = 0;
					while (tpIdx < en.typeParams.length) {
						var tp = en.typeParams[tpIdx];
						if (!activeTypeParams.exists(tp.name)) activeTypeParamNames.push(tp.name);
						activeTypeParams.set(tp.name, { name: tp.name, ownerId: 0, constraints: [] });
						tpIdx = tpIdx + 1;
					}
					var lowered = lowerTypeExpr(rawTyExpr);
					activeTypeParams = savedTps;
					return lowered;
				}
				i = i + 1;
			}
		}
		var bEd = resolveBuiltinIrEnumDecl(enumFull);
		if (bEd != null) {
			var ci = 0;
			while (ci < bEd.ctors.length) {
				var c = bEd.ctors[ci];
				if (c.name == ctorName && paramIdx < c.args.length) {
					var argTy = c.args[paramIdx].ty;
					return switch (argTy) {
						case TParam(tp) if (tp.name == "T" && scrutArgs.length >= 1): scrutArgs[0];
						case TParam(tp) if (tp.name == "E" && scrutArgs.length >= 2): scrutArgs[1];
						default: argTy;
					};
				}
				ci = ci + 1;
			}
		}
		if (paramIdx < scrutArgs.length) return scrutArgs[paramIdx];
		return TVoid;
	}

	function resolveFieldType(objTy:IrType, fieldName:String):IrType {
		if (fieldName == "length" || fieldName == "len") {
			return TInt(32);
		}
		return switch (objTy) {
			case TClass(fullName, typeArgs):
				if (fullName == "std.Decimal128" || fullName == "Decimal128" || fullName == "Decimal") {
					if (fieldName == "fromInt") return TFn([{ name: "v", ty: TInt(32), isOptional: false }], TClass("std.Decimal128", []));
					if (fieldName == "fromString") return TFn([{ name: "s", ty: TString, isOptional: false }], TEnum("Option", [TClass("std.Decimal128", [])]));
					if (fieldName == "setScale") {
						recordBuiltinIfNeeded("std.RoundingMode");
						return TFn([{ name: "scale", ty: TInt(32), isOptional: false }, { name: "mode", ty: TEnum("std.RoundingMode", []), isOptional: false }], TClass("std.Decimal128", []));
					}
					if (fieldName == "div") {
						recordBuiltinIfNeeded("std.RoundingMode");
						return TFn([{ name: "other", ty: TClass("std.Decimal128", []), isOptional: false }, { name: "scale", ty: TInt(32), isOptional: true }, { name: "mode", ty: TEnum("std.RoundingMode", []), isOptional: true }], TClass("std.Decimal128", []));
					}
					if (fieldName == "divExact") {
						recordBuiltinIfNeeded("Result");
						return TFn([{ name: "other", ty: TClass("std.Decimal128", []), isOptional: false }], TEnum("Result", [TClass("std.Decimal128", []), TString]));
					}
					if (fieldName == "checkedAdd" || fieldName == "checkedSub" || fieldName == "checkedMul") {
						recordBuiltinIfNeeded("Result");
						recordBuiltinIfNeeded("std.arith.ArithErr");
						return TFn([{ name: "other", ty: TClass("std.Decimal128", []), isOptional: false }], TEnum("Result", [TClass("std.Decimal128", []), TEnum("std.arith.ArithErr", [])]));
					}
					if (fieldName == "toText") return TFn([{ name: "scale", ty: TInt(32), isOptional: false }], TString);
					if (fieldName == "compare") return TFn([{ name: "other", ty: TClass("std.Decimal128", []), isOptional: false }], TInt(32));
				}
				if (fullName == "std.IntOps") {
					if (fieldName == "parse") {
						recordBuiltinIfNeeded("Option");
						return TFn([{ name: "s", ty: TString, isOptional: false }], TEnum("Option", [TInt(32)]));
					}
					if (fieldName == "tryFrom") {
						recordBuiltinIfNeeded("Option");
						return TFn([{ name: "v", ty: TInt(32), isOptional: false }], TEnum("Option", [TInt(32)]));
					}
					if (fieldName == "from") {
						return TFn([{ name: "v", ty: TInt(32), isOptional: false }], TInt(32));
					}
				}
				if (fullName == "std.Int64Ops") {
					if (fieldName == "parse") {
						recordBuiltinIfNeeded("Option");
						return TFn([{ name: "s", ty: TString, isOptional: false }], TEnum("Option", [TInt(64)]));
					}
					if (fieldName == "tryFrom") {
						recordBuiltinIfNeeded("Option");
						return TFn([{ name: "v", ty: TInt(32), isOptional: false }], TEnum("Option", [TInt(64)]));
					}
					if (fieldName == "from") {
						return TFn([{ name: "v", ty: TInt(32), isOptional: false }], TInt(64));
					}
				}
				if (fullName == "std.sys.Clock" || fullName == "Clock") {
					if (fieldName == "monotonic" || fieldName == "now") {
						recordBuiltinIfNeeded("std.sys.Instant");
						return TFn([], TClass("std.sys.Instant", []));
					}
				}
				if (fullName == "beep.vm.BeepVm" || fullName == "BeepVm") {
					if (fieldName == "loadBbc") {
						recordBuiltinIfNeeded("Result");
						recordBuiltinIfNeeded("beep.vm.CompiledModule");
						recordBuiltinIfNeeded("beep.vm.VmError");
						return TFn([
							{ name: "raw", ty: TClass("std.Bytes", []), isOptional: false },
							{ name: "meta", ty: TVoid, isOptional: false },
							{ name: "pool", ty: TVoid, isOptional: false },
							{ name: "body", ty: TVoid, isOptional: false }
						], TEnum("Result", [TClass("beep.vm.CompiledModule", []), TClass("beep.vm.VmError", [])]));
					}
					if (fieldName == "instantiateSession") {
						recordBuiltinIfNeeded("Result");
						recordBuiltinIfNeeded("beep.vm.VmError");
						var sessName = knownTypeNames.get("PluginSession");
						var sessTy:IrType = sessName != null ? TClass(sessName, []) : TVoid;
						return TFn([
							{ name: "mod", ty: TClass("beep.vm.CompiledModule", []), isOptional: false },
							{ name: "fuel", ty: TClass("beep.vm.VmFuel", []), isOptional: false }
						], TEnum("Result", [sessTy, TClass("beep.vm.VmError", [])]));
					}
				}
				if (fullName == "std.sys.Fs" || fullName == "Fs") {
					if (fieldName == "read") {
						recordBuiltinIfNeeded("Result");
						recordBuiltinIfNeeded("std.Bytes");
						recordBuiltinIfNeeded("std.sys.FsError");
						return TFn([{ name: "path", ty: TClass("std.sys.Path", []), isOptional: false }], TEnum("Result", [TClass("std.Bytes", []), TEnum("std.sys.FsError", [])]));
					}
				}
				if (fullName == "std.sys.Path" || fullName == "Path") {
					if (fieldName == "toString") {
						return TFn([], TString);
					}
				}
				if (fullName == "std.bytes.Buffer") {
					if (fieldName == "writer") {
						recordBuiltinIfNeeded("std.bytes.ByteWriter");
						return TFn([{ name: "cap", ty: TInt(32), isOptional: false }], TClass("std.bytes.ByteWriter", []));
					}
					if (fieldName == "fromUtf8") {
						recordBuiltinIfNeeded("std.Bytes");
						return TFn([{ name: "s", ty: TString, isOptional: false }], TClass("std.Bytes", []));
					}
				}
				if (fullName == "std.bytes.ByteWriter") {
					if (fieldName == "writtenView") {
						recordBuiltinIfNeeded("std.bytes.BytesView");
						return TFn([], TClass("std.bytes.BytesView", []));
					}
					if (fieldName == "finish") {
						recordBuiltinIfNeeded("std.bytes.Buffer");
						return TFn([], TClass("std.bytes.Buffer", []));
					}
					return TFn([{ name: "v", ty: TVoid, isOptional: false }], TVoid);
				}
				if (fullName == "std.bytes.ByteReader") {
					if (fieldName == "fromView") {
						recordBuiltinIfNeeded("std.bytes.ReadError");
						return TFn([{ name: "v", ty: TClass("std.bytes.BytesView", []), isOptional: false }], TClass("std.bytes.ByteReader", []));
					}
					if (fieldName == "fromBytes") {
						recordBuiltinIfNeeded("std.bytes.ReadError");
						return TFn([{ name: "b", ty: TClass("std.Bytes", []), isOptional: false }], TClass("std.bytes.ByteReader", []));
					}
					if (fieldName == "bytes") {
						recordBuiltinIfNeeded("Result");
						recordBuiltinIfNeeded("std.bytes.ReadError");
						return TFn([{ name: "n", ty: TInt(32), isOptional: false }], TEnum("Result", [TClass("std.Bytes", []), TEnum("std.bytes.ReadError", [])]));
					}
					if (fieldName == "u8") {
						recordBuiltinIfNeeded("Result");
						recordBuiltinIfNeeded("UInt8");
						recordBuiltinIfNeeded("std.bytes.ReadError");
						return TFn([], TEnum("Result", [TAbstract("UInt8", [], TInt(8)), TEnum("std.bytes.ReadError", [])]));
					}
					if (fieldName == "u16le") {
						recordBuiltinIfNeeded("Result");
						recordBuiltinIfNeeded("UInt16");
						recordBuiltinIfNeeded("std.bytes.ReadError");
						return TFn([], TEnum("Result", [TAbstract("UInt16", [], TInt(16)), TEnum("std.bytes.ReadError", [])]));
					}
					if (fieldName == "u32le") {
						recordBuiltinIfNeeded("Result");
						recordBuiltinIfNeeded("UInt32");
						recordBuiltinIfNeeded("std.bytes.ReadError");
						return TFn([], TEnum("Result", [TAbstract("UInt32", [], TInt(32)), TEnum("std.bytes.ReadError", [])]));
					}
					if (fieldName == "f32le" || fieldName == "f64le") {
						recordBuiltinIfNeeded("Result");
						recordBuiltinIfNeeded("std.bytes.ReadError");
						return TFn([], TEnum("Result", [TFloat(FRAccumulator), TEnum("std.bytes.ReadError", [])]));
					}
					if (fieldName == "utf8") {
						recordBuiltinIfNeeded("Result");
						recordBuiltinIfNeeded("std.bytes.ReadError");
						return TFn([{ name: "n", ty: TInt(32), isOptional: false }], TEnum("Result", [TString, TEnum("std.bytes.ReadError", [])]));
					}
				}
				if (fullName == "std.Bytes" || fullName == "std.bytes.Bytes" || fullName == "std.bytes.BytesView") {
					if (fieldName == "sliceView") {
						recordBuiltinIfNeeded("std.bytes.BytesView");
						return TFn([{ name: "start", ty: TInt(32), isOptional: false }, { name: "end", ty: TInt(32), isOptional: false }], TClass("std.bytes.BytesView", []));
					}
					if (fieldName == "sliceCopy") {
						recordBuiltinIfNeeded("std.Bytes");
						return TFn([{ name: "start", ty: TInt(32), isOptional: false }, { name: "len", ty: TInt(32), isOptional: false }], TClass("std.Bytes", []));
					}
					if (fieldName == "u32leAt") {
						recordBuiltinIfNeeded("Result");
						recordBuiltinIfNeeded("UInt32");
						recordBuiltinIfNeeded("std.bytes.ReadError");
						return TFn([{ name: "at", ty: TInt(32), isOptional: false }], TEnum("Result", [TAbstract("UInt32", [], TInt(32)), TEnum("std.bytes.ReadError", [])]));
					}
				}
				if (fullName == "std.typed.Int32Array" || fullName == "Int32Array") {
					if (fieldName == "of") {
						recordBuiltinIfNeeded("std.typed.Int32Array");
						return TFn([], TClass("std.typed.Int32Array", []));
					}
				}
				if (fullName == "std.typed.Float32Array" || fullName == "Float32Array") {
					if (fieldName == "of") {
						recordBuiltinIfNeeded("std.typed.Float32Array");
						return TFn([], TClass("std.typed.Float32Array", []));
					}
				}
				if (fullName == "std.unicode.CodePoint") {
					if (fieldName == "tryFrom") {
						recordBuiltinIfNeeded("Option");
						return TFn([{ name: "raw", ty: TInt(32), isOptional: false }], TEnum("Option", [TClass("std.unicode.CodePoint", [])]));
					}
				}
				if ((fullName == "Map" || fullName == "MutMap" || fullName == "std.Map") && typeArgs.length >= 2 && fieldName == "get") {
					recordBuiltinIfNeeded("Option");
					return TFn([{ name: "key", ty: typeArgs[0], isOptional: false }], TEnum("Option", [typeArgs[1]]));
				}
				var fmap = knownRecordFields.get(fullName);
				if (fmap != null) {
					var ft = fmap.get(fieldName);
					if (ft != null) return ft;
				}
				var mt = knownFnTypes.get(fullName + "." + fieldName);
				if (mt != null) return mt;
				TVoid;
			case TInt(bits):
				if (fieldName == "toI32Checked") {
					recordBuiltinIfNeeded("Result");
					return TFn([], TEnum("Result", [TInt(32), TString]));
				}
				if (fieldName == "checkedAdd" || fieldName == "checkedSub" || fieldName == "checkedMul" || fieldName == "checkedDiv" || fieldName == "checkedMod" || fieldName == "checkedRem") {
					recordBuiltinIfNeeded("Result");
					recordBuiltinIfNeeded("std.arith.ArithErr");
					return TFn([{ name: "other", ty: TInt(bits), isOptional: false }], TEnum("Result", [TInt(bits), TEnum("std.arith.ArithErr", [])]));
				}
				if (fieldName == "checkedNeg") {
					recordBuiltinIfNeeded("Result");
					recordBuiltinIfNeeded("std.arith.ArithErr");
					return TFn([], TEnum("Result", [TInt(bits), TEnum("std.arith.ArithErr", [])]));
				}
				TVoid;
			case TFloat(_):
				if (fieldName == "toF64") return TFn([], TFloat(FRAccumulator));
				if (fieldName == "toF32") return TFn([], TFloat(FRValue));
				TVoid;
			case TString:
				if (fieldName == "utf8ByteLength") return TFn([], TInt(32));
				if (fieldName == "trim" || fieldName == "toLowerCase" || fieldName == "toUpperCase" || fieldName == "toLowerAscii" || fieldName == "toUpperAscii") return TFn([], TString);
				if (fieldName == "utf16ToCodePointOffset") return TFn([{ name: "at", ty: TClass("std.unicode.Utf16Offset", []), isOptional: false }], TInt(32));
				if (fieldName == "codePointAt") {
					recordBuiltinIfNeeded("Option");
					recordBuiltinIfNeeded("std.unicode.CodePoint");
					return TFn([{ name: "cpOffset", ty: TInt(32), isOptional: false }], TEnum("Option", [TClass("std.unicode.CodePoint", [])]));
				}
				var strMt = knownFnTypes.get("String." + fieldName);
				if (strMt != null) return strMt;
				TVoid;
			case TAnon(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (fields[i].name == fieldName) return fields[i].ty;
					i = i + 1;
				}
				TVoid;
			case TEnum(enFull, enArgs):
				if ((enFull == "Option" || enFull == "std.Option") && fieldName == "okOr") {
					recordBuiltinIfNeeded("Result");
					var okTy:IrType = enArgs.length > 0 ? enArgs[0] : TVoid;
					var errParam:IrType = TParam({ name: "E", constraints: [] });
					TFn([{ name: "err", ty: errParam, isOptional: false }], TEnum("Result", [okTy, errParam]));
				} else if ((enFull == "Result" || enFull == "std.Result") && fieldName == "mapErr") {
					recordBuiltinIfNeeded("Result");
					var okTy:IrType = enArgs.length > 0 ? enArgs[0] : TVoid;
					var inErrTy:IrType = enArgs.length > 1 ? enArgs[1] : TParam({ name: "E", constraints: [] });
					var outErrTy:IrType = TParam({ name: "F", constraints: [] });
					TFn([{ name: "f", ty: TFn([{ name: "e", ty: inErrTy, isOptional: false }], outErrTy), isOptional: false }], TEnum("Result", [okTy, outErrTy]));
				} else {
					TVoid;
				}
			case TInterface(ifFull, _):
				var imt = knownFnTypes.get(ifFull + "." + fieldName);
				if (imt != null) return imt;
				var isn = shortNameOfModule(ifFull);
				var imtShort = knownFnTypes.get(isn + "." + fieldName);
				if (imtShort != null) return imtShort;
				TVoid;
			case TParam(tp):
				var info = activeTypeParams.get(tp.name);
				var cList = (tp.constraints != null && tp.constraints.length > 0) ? tp.constraints : (info != null ? info.constraints : []);
				var ci = 0;
				while (ci < cList.length) {
					var resolved = resolveFieldType(cList[ci], fieldName);
					if (!isVoidType(resolved)) return resolved;
					ci = ci + 1;
				}
				TVoid;
			case TAbstract(fullName, _, underlying):
				var amt = knownFnTypes.get(fullName + "." + fieldName);
				if (amt != null) return amt;
				resolveFieldType(underlying, fieldName);
			case _:
				TVoid;
		};
	}

	function resolveIndexType(objTy:IrType):IrType {
		return switch (objTy) {
			case TClass(fullName, args) if (args.length > 0):
				if (fullName == "Array" || fullName == "MutArray" || fullName == "Set") {
					args[0];
				} else if ((fullName == "Map" || fullName == "MutMap" || fullName == "std.Map" || fullName == "std.EnumRecord" || fullName == "EnumRecord") && args.length >= 2) {
					args[1];
				} else if (fullName == "std.typed.Float32Array" || fullName == "Float32Array") {
					TFloat(FRValue);
				} else if (fullName == "std.typed.Int32Array" || fullName == "Int32Array") {
					TInt(32);
				} else {
					args[0];
				}
			case TClass(fullName, _):
				if (fullName == "std.typed.Float32Array" || fullName == "Float32Array") {
					TFloat(FRValue);
				} else if (fullName == "std.typed.Int32Array" || fullName == "Int32Array") {
					TInt(32);
				} else if (fullName == "std.bytes.Bytes" || fullName == "Bytes" || fullName == "std.bytes.BytesView" || fullName == "BytesView") {
					TInt(8);
				} else {
					TVoid;
				}
			case TAbstract(fullName, _, _):
				if (fullName == "std.bytes.Bytes" || fullName == "Bytes" || fullName == "std.bytes.BytesView" || fullName == "BytesView") {
					TInt(8);
				} else {
					TVoid;
				}
			case TString: TInt(32);
			default: TVoid;
		};
	}

	function wrapLike(e:IrExpr, k:IrExprKind):IrExpr {
		if (e.typeArgs != null && e.typeArgs.length > 0) {
			return { kind: k, ty: e.ty, span: e.span, floatRole: e.floatRole, useMode: e.useMode, typeArgs: e.typeArgs };
		}
		return { kind: k, ty: e.ty, span: e.span, floatRole: e.floatRole, useMode: e.useMode };
	}

	function hoistPropagateExpr(e:IrExpr, out:Array<IrExpr>):IrExpr {
		if (e == null) return e;
		return switch (e.kind) {
			case EBlock(blkStmts) if (blkStmts.length == 2):
				var vExpr = blkStmts[0];
				var propMeta = blkStmts[1];
				switch [vExpr.kind, propMeta.kind] {
					case [EVar(tmp, init), EMeta(m, ifExpr)] if (m.name == BirMeta.PROPAGATE):
						switch (ifExpr.kind) {
							case EIf(cond, errBranch, okVal) if (okVal != null):
								var hoistedInit = hoistPropagateExpr(init, out);
								out.push({ kind: EVar(tmp, hoistedInit), ty: TVoid, span: vExpr.span, floatRole: FRNone, useMode: UMRead });
								var guardIf:IrExpr = { kind: EIf(cond, errBranch, null), ty: TVoid, span: ifExpr.span, floatRole: FRNone, useMode: UMRead };
								out.push({ kind: EMeta(m, guardIf), ty: TVoid, span: propMeta.span, floatRole: FRNone, useMode: UMRead });
								var okEnum = m.params.length > 0 ? m.params[0] : "";
								var okCtor = (okEnum == "Option" || shortNameOfModule(okEnum) == "Option") ? "Some" : "Ok";
								var okIdx = "0";
								switch (okVal.kind) {
									case EEnumParameter(_, eName, cName, pIdx):
										okEnum = eName;
										okCtor = cName;
										okIdx = Std.string(pIdx);
									case _:
								}
								{ kind: EMeta({ name: BirMeta.MATCH_VARIANT_PARAM, params: [okEnum, okCtor, okIdx] }, okVal), ty: okVal.ty, span: okVal.span, floatRole: okVal.floatRole, useMode: okVal.useMode };
							case _: e;
						}
					case _:
						var nb:Array<IrExpr> = [];
						var bi = 0;
						while (bi < blkStmts.length) {
							nb.push(hoistPropagateExpr(blkStmts[bi], nb));
							bi = bi + 1;
						}
						wrapLike(e, EBlock(nb));
				}
			case EBlock(blkStmts):
				var nb:Array<IrExpr> = [];
				var bi = 0;
				while (bi < blkStmts.length) {
					nb.push(hoistPropagateExpr(blkStmts[bi], nb));
					bi = bi + 1;
				}
				wrapLike(e, EBlock(nb));
			case EIf(cond, thenE, elseE):
				var hc = hoistPropagateExpr(cond, out);
				var tb:Array<IrExpr> = [];
				var ht = hoistPropagateExpr(thenE, tb);
				var finalThen = if (tb.length == 0) {
					ht;
				} else {
					tb.push(ht);
					wrapLike(thenE, EBlock(tb));
				};
				var finalElse:Null<IrExpr> = if (elseE == null) {
					null;
				} else {
					var eb:Array<IrExpr> = [];
					var he = hoistPropagateExpr(elseE, eb);
					if (eb.length == 0) {
						he;
					} else {
						eb.push(he);
						wrapLike(elseE, EBlock(eb));
					}
				};
				wrapLike(e, EIf(hc, finalThen, finalElse));
			case ECall(callee, args):
				var hc = hoistPropagateExpr(callee, out);
				var ha:Array<IrExpr> = [];
				var ai = 0;
				while (ai < args.length) {
					ha.push(hoistPropagateExpr(args[ai], out));
					ai = ai + 1;
				}
				wrapLike(e, ECall(hc, ha));
			case ENew(name, targs, args):
				var ha:Array<IrExpr> = [];
				var ai = 0;
				while (ai < args.length) {
					ha.push(hoistPropagateExpr(args[ai], out));
					ai = ai + 1;
				}
				wrapLike(e, ENew(name, targs, ha));
			case EBinOp(op, l, r):
				var hl = hoistPropagateExpr(l, out);
				var hr = hoistPropagateExpr(r, out);
				wrapLike(e, EBinOp(op, hl, hr));
			case EUnOp(op, post, o):
				wrapLike(e, EUnOp(op, post, hoistPropagateExpr(o, out)));
			case EField(obj, f, isStatic):
				wrapLike(e, EField(hoistPropagateExpr(obj, out), f, isStatic));
			case EArray(arr, idx):
				var ha = hoistPropagateExpr(arr, out);
				var hi = hoistPropagateExpr(idx, out);
				wrapLike(e, EArray(ha, hi));
			case EArrayDecl(elems):
				var he:Array<IrExpr> = [];
				var ei = 0;
				while (ei < elems.length) {
					he.push(hoistPropagateExpr(elems[ei], out));
					ei = ei + 1;
				}
				wrapLike(e, EArrayDecl(he));
			case EVar(v, init) if (init != null):
				var hoistedInit = hoistPropagateExpr(init, out);
				if (exprHasPropagate(hoistedInit)) {
					switch (hoistedInit.kind) {
						case ESwitch(_, _, _, _) | EIf(_, _, _):
							var mutV:IrVar = {
								id: v.id,
								name: v.name,
								ty: v.ty,
								isMutable: true,
								isInout: v.isInout,
								isCaptured: v.isCaptured,
								floatRole: v.floatRole,
								useMode: v.useMode,
								span: v.span,
								ownership: v.ownership,
								nonEscapingMut: v.nonEscapingMut
							};
							out.push(makeExprIr(EVar(mutV, null), TVoid, e.span));
							return wrapAssignToVar(mutV, hoistedInit);
						case _:
					}
				}
				wrapLike(e, EVar(v, hoistedInit));
			case EReturn(val) if (val != null):
				wrapLike(e, EReturn(hoistPropagateExpr(val, out)));
			case ECast(inner, ty, kind):
				wrapLike(e, ECast(hoistPropagateExpr(inner, out), ty, kind));
			case EMeta(m, inner):
				wrapLike(e, EMeta(m, hoistPropagateExpr(inner, out)));
			case ESwitch(scrut, cases, def, ex):
				var hs = hoistPropagateExpr(scrut, out);
				var newCases = [];
				for (c in cases) {
					var cb:Array<IrExpr> = [];
					var hb = hoistPropagateExpr(c.body, cb);
					var finalBody = if (cb.length == 0) {
						hb;
					} else {
						cb.push(hb);
						wrapLike(c.body, EBlock(cb));
					};
					newCases.push({ values: c.values, body: finalBody, span: c.span });
				}
				var newDef:Null<IrExpr> = if (def == null) {
					null;
				} else {
					var db:Array<IrExpr> = [];
					var hd = hoistPropagateExpr(def, db);
					if (db.length == 0) {
						hd;
					} else {
						db.push(hd);
						wrapLike(def, EBlock(db));
					}
				};
				wrapLike(e, ESwitch(hs, newCases, newDef, ex));
			case _:
				e;
		};
	}

	function exprHasPropagate(e:Null<IrExpr>):Bool {
		if (e == null) return false;
		return switch (e.kind) {
			case EMeta(m, inner): m.name == BirMeta.PROPAGATE || exprHasPropagate(inner);
			case EBlock(stmts):
				var found = false;
				for (s in stmts) {
					if (exprHasPropagate(s)) {
						found = true;
						break;
					}
				}
				found;
			case EIf(cond, thenE, elseE):
				exprHasPropagate(cond) || exprHasPropagate(thenE) || exprHasPropagate(elseE);
			case ESwitch(scrut, cases, def, _):
				if (exprHasPropagate(scrut) || exprHasPropagate(def)) {
					true;
				} else {
					var found = false;
					for (c in cases) {
						if (exprHasPropagate(c.body)) {
							found = true;
							break;
						}
					}
					found;
				}
			case EVar(_, init): exprHasPropagate(init);
			case EBinOp(_, l, r): exprHasPropagate(l) || exprHasPropagate(r);
			case EUnOp(_, _, o): exprHasPropagate(o);
			case ECall(c, args):
				if (exprHasPropagate(c)) {
					true;
				} else {
					var found = false;
					for (a in args) {
						if (exprHasPropagate(a)) {
							found = true;
							break;
						}
					}
					found;
				}
			case _: false;
		};
	}

	function wrapAssignToVar(v:IrVar, e:IrExpr):IrExpr {
		return switch (e.kind) {
			case EBlock(stmts) if (stmts.length > 0):
				var nb:Array<IrExpr> = [];
				var i = 0;
				while (i < stmts.length - 1) {
					nb.push(stmts[i]);
					i = i + 1;
				}
				nb.push(wrapAssignToVar(v, stmts[stmts.length - 1]));
				makeExprIr(EBlock(nb), TVoid, e.span);
			case ESwitch(scrut, cases, def, ex):
				var newCases = [];
				for (c in cases) {
					newCases.push({ values: c.values, body: wrapAssignToVar(v, c.body), span: c.span });
				}
				var newDef = def != null ? wrapAssignToVar(v, def) : null;
				makeExprIr(ESwitch(scrut, newCases, newDef, ex), TVoid, e.span);
			case EIf(cond, thenE, elseE) if (elseE != null):
				makeExprIr(EIf(cond, wrapAssignToVar(v, thenE), wrapAssignToVar(v, elseE)), TVoid, e.span);
			case EReturn(_) | EThrow(_):
				e;
			case _:
				makeExprIr(EBinOp(BOAssign, makeExprIr(ELocal(v), v.ty, e.span), e), TVoid, e.span);
		};
	}

	function unwrapTryTarget(ty:IrType):{ enumFull:String, okCtor:String, errIndex:Int, okTy:IrType, isOption:Bool } {
		return switch (ty) {
			case TEnum(fn, args):
				var sn = shortNameOfModule(fn);
				if (sn == "Option") {
					{ enumFull: fn, okCtor: "Some", errIndex: 1, okTy: args.length >= 1 ? args[0] : TVoid, isOption: true };
				} else {
					{ enumFull: fn, okCtor: "Ok", errIndex: 1, okTy: args.length >= 1 ? args[0] : TVoid, isOption: false };
				}
			case TClass(fn, args):
				var sn = shortNameOfModule(fn);
				if (sn == "Option") {
					recordBuiltinIfNeeded("Option");
					{ enumFull: fn, okCtor: "Some", errIndex: 1, okTy: args.length >= 1 ? args[0] : TVoid, isOption: true };
				} else {
					if (fn == "Result" || sn == "Result") {
						recordBuiltinIfNeeded("Result");
					}
					{ enumFull: fn, okCtor: "Ok", errIndex: 1, okTy: args.length >= 1 ? args[0] : TVoid, isOption: false };
				}
			default:
				recordBuiltinIfNeeded("Result");
				{ enumFull: "Result", okCtor: "Ok", errIndex: 1, okTy: ty, isOption: false };
		};
	}

	function bindPatternIntoScope(
		pat:Pattern,
		valExpr:IrExpr,
		span:Span,
		bindings:Array<IrExpr>
	):Null<IrExpr> {
		return switch (pat) {
			case PWildcard(_):
				null;
			case PIdent(name, pSpan):
				var isOptionNone = name == "None" && switch (valExpr.ty) {
					case TEnum(en, _) if (shortNameOfModule(en) == "Option"): true;
					case TClass(cn, _) if (shortNameOfModule(cn) == "Option"): true;
					case _: false;
				};
				if (isOptionNone) {
					var rawTag = makeExpr(EEnumIndex(valExpr), TInt(32), pSpan);
					var tagExpr = makeExpr(EMeta({ name: BirMeta.MATCH_VARIANT, params: ["Option", "None", "0"] }, rawTag), TInt(32), pSpan);
					makeExpr(EBinOp(BOEq, tagExpr, makeExpr(EConst(ICInt(1)), TInt(32), pSpan)), TBool, pSpan);
				} else {
					var constInit = knownConstInits.get(currentModName + "." + name);
					if (constInit != null) {
						var lv = lowerExpr(constInit);
						makeExpr(EBinOp(BOEq, valExpr, lv), TBool, pSpan);
					} else {
						var v = allocVar(name, valExpr.ty, false, false, pSpan);
						bindings.push(makeExpr(EVar(v, valExpr), TVoid, pSpan));
						null;
					}
				}
			case PLit(lit, pSpan):
				var ll = lowerExpr(lit);
				makeExpr(EBinOp(BOEq, valExpr, ll), TBool, pSpan);
			case PTuple(items, pSpan):
				var cond:Null<IrExpr> = null;
				var i = 0;
				while (i < items.length) {
					var elemTy:IrType = switch (valExpr.ty) {
						case TClass("std.Tuple", args) if (i < args.length): args[i];
						default: TVoid;
					};
					var elemExpr = makeExpr(EArray(valExpr, makeExpr(EConst(ICInt(i)), TInt(32), pSpan)), elemTy, pSpan);
					var subCond = bindPatternIntoScope(items[i], elemExpr, pSpan, bindings);
					if (subCond != null) {
						cond = cond == null ? subCond : makeExpr(EBinOp(BOBoolAnd, cond, subCond), TBool, pSpan);
					}
					i = i + 1;
				}
				cond;
			case PRecord(_, fields, _, pSpan):
				var cond:Null<IrExpr> = null;
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					var fTy = resolveFieldType(valExpr.ty, f.name);
					var fExpr = makeExpr(EField(valExpr, f.name, false), fTy, f.span);
					if (f.pat != null) {
						var subCond = bindPatternIntoScope(f.pat, fExpr, f.span, bindings);
						if (subCond != null) {
							cond = cond == null ? subCond : makeExpr(EBinOp(BOBoolAnd, cond, subCond), TBool, pSpan);
						}
					} else {
						var v = allocVar(f.name, fTy, false, false, f.span);
						bindings.push(makeExpr(EVar(v, fExpr), TVoid, f.span));
					}
					i = i + 1;
				}
				cond;
			case PVariant(path, posPats, namedPats, pSpan):
				var ctorName = path.length > 0 ? path[path.length - 1] : "";
				var enumFull = resolveEnumFullName(valExpr.ty);
				if (enumFull == null && path.length >= 2) {
					var candidate = path.slice(0, path.length - 1).join(".");
					var resolved = knownTypeNames.get(candidate);
					if (resolved != null) {
						enumFull = resolved;
					} else if (candidate == "Result" || candidate == "Option") {
						recordBuiltinIfNeeded(candidate);
						enumFull = candidate;
					}
				}
				if (enumFull == null) {
					if (ctorName == "Ok" || ctorName == "Err") {
						enumFull = knownEnumNames.exists(currentModName + ".Result") ? (currentModName + ".Result") : "Result";
						if (enumFull == "Result") recordBuiltinIfNeeded("Result");
					} else if (ctorName == "Some" || ctorName == "None") {
						enumFull = knownEnumNames.exists(currentModName + ".Option") ? (currentModName + ".Option") : "Option";
						if (enumFull == "Option") recordBuiltinIfNeeded("Option");
					}
				}
				var cond:Null<IrExpr> = null;
				if (enumFull != null) {
					var idx = resolveEnumCtorIndex(enumFull, ctorName);
					if (idx >= 0) {
						var rawTag = makeExpr(EEnumIndex(valExpr), TInt(32), pSpan);
						var tagExpr = makeExpr(EMeta({ name: BirMeta.MATCH_VARIANT, params: [enumFull, ctorName, Std.string(resolveEnumCtorArity(enumFull, ctorName))] }, rawTag), TInt(32), pSpan);
						cond = makeExpr(EBinOp(BOEq, tagExpr, makeExpr(EConst(ICInt(idx)), TInt(32), pSpan)), TBool, pSpan);
					}
					var isBuiltinEnum = enumFull == "Result" || enumFull == "Option" || enumFull == "std.bytes.ReadError" || enumFull == "std.json.JsonError" || enumFull == "std.arith.ArithErr" || enumFull == "std.RoundingMode";
					if (isBuiltinEnum) recordBuiltinIfNeeded(enumFull);
					var canEmitEnumParam = knownEnumDecls.exists(enumFull) || isBuiltinEnum;
					var pi = 0;
					while (pi < posPats.length) {
						var pTy = resolveEnumPayloadType(enumFull, ctorName, pi, valExpr.ty);
						var extExpr:IrExpr = canEmitEnumParam && resolveEnumCtorIndex(enumFull, ctorName) >= 0
							? makeExpr(EMeta({ name: BirMeta.MATCH_VARIANT_PARAM, params: [enumFull, ctorName, Std.string(pi)] }, makeExpr(EEnumParameter(valExpr, enumFull, ctorName, pi), pTy, pSpan)), pTy, pSpan)
							: makeExpr(EField(valExpr, "_" + Std.string(pi), false), pTy, pSpan);
						var subCond = bindPatternIntoScope(posPats[pi], extExpr, pSpan, bindings);
						if (subCond != null) {
							cond = cond == null ? subCond : makeExpr(EBinOp(BOBoolAnd, cond, subCond), TBool, pSpan);
						}
						pi = pi + 1;
					}
					var ni = 0;
					while (ni < namedPats.length) {
						var nf = namedPats[ni];
						var nTy = resolveEnumPayloadType(enumFull, ctorName, ni, valExpr.ty);
						var extExpr:IrExpr = canEmitEnumParam && resolveEnumCtorIndex(enumFull, ctorName) >= 0
							? makeExpr(EMeta({ name: BirMeta.MATCH_VARIANT_PARAM, params: [enumFull, ctorName, Std.string(ni)] }, makeExpr(EEnumParameter(valExpr, enumFull, ctorName, ni), nTy, nf.span)), nTy, nf.span)
							: makeExpr(EField(valExpr, nf.name, false), nTy, nf.span);
						if (nf.pat != null) {
							var subCond = bindPatternIntoScope(nf.pat, extExpr, nf.span, bindings);
							if (subCond != null) {
								cond = cond == null ? subCond : makeExpr(EBinOp(BOBoolAnd, cond, subCond), TBool, pSpan);
							}
						} else {
							var nv = allocVar(nf.name, nTy, false, false, nf.span);
							bindings.push(makeExpr(EVar(nv, extExpr), TVoid, nf.span));
						}
						ni = ni + 1;
					}
				}
				cond;
			case POr(left, right, pSpan):
				var lCond = bindPatternIntoScope(left, valExpr, pSpan, bindings);
				var rCond = bindPatternIntoScope(right, valExpr, pSpan, bindings);
				if (lCond != null && rCond != null) {
					makeExpr(EBinOp(BOBoolOr, lCond, rCond), TBool, pSpan);
				} else {
					lCond != null ? lCond : rCond;
				}
		};
	}

	function parseIntLiteral(raw:String):{ val:Int, raw64:Null<String>, ok:Bool } {
		var clean = "";
		var i = 0;
		while (i < raw.length) {
			var ch = raw.charAt(i);
			if (ch != "_") {
				clean = clean + ch;
			}
			i = i + 1;
		}
		if (clean.length == 0) {
			return { val: 0, raw64: null, ok: false };
		}
		var neg = false;
		var start = 0;
		if (clean.charAt(0) == "-") {
			neg = true;
			start = 1;
		}
		if (start + 2 <= clean.length && clean.charAt(start) == "0") {
			var pfx = clean.charAt(start + 1);
			if (pfx == "x" || pfx == "X") {
				var digitsHex = clean.substr(start + 2);
				if (digitsHex.length == 0) {
					return { val: 0, raw64: null, ok: false };
				}
				var hi = 0;
				while (hi < digitsHex.length) {
					var hc = digitsHex.charCodeAt(hi);
					var isHex = hc != null && ((hc >= 48 && hc <= 57) || (hc >= 65 && hc <= 70) || (hc >= 97 && hc <= 102));
					if (!isHex) {
						return { val: 0, raw64: null, ok: false };
					}
					hi = hi + 1;
				}
				var parsedHex = Std.parseInt((neg ? "-" : "") + "0x" + digitsHex);
				var canonicalHex = (neg ? "-0x" : "0x") + digitsHex.toLowerCase();
				var exceedsHex32 = digitsHex.length > 8;
				if (parsedHex != null && !exceedsHex32) {
					return { val: parsedHex, raw64: null, ok: true };
				}
				var lowHexStr = digitsHex.length > 8 ? digitsHex.substr(digitsHex.length - 8) : digitsHex;
				var lowHexVal = 0;
				var li = 0;
				while (li < lowHexStr.length) {
					var lc = lowHexStr.charCodeAt(li);
					var d = 0;
					if (lc != null) {
						if (lc >= 48 && lc <= 57) d = lc - 48;
						else if (lc >= 65 && lc <= 70) d = lc - 55;
						else if (lc >= 97 && lc <= 102) d = lc - 87;
					}
					lowHexVal = ((lowHexVal << 4) | d) | 0;
					li = li + 1;
				}
				var low32 = neg ? -lowHexVal : lowHexVal;
				return { val: low32 | 0, raw64: exceedsHex32 ? canonicalHex : null, ok: true };
			} else if (pfx == "b" || pfx == "B") {
				var bits = clean.substr(start + 2);
				if (bits.length == 0) {
					return { val: 0, raw64: null, ok: false };
				}
				var acc = 0;
				var bi = 0;
				while (bi < bits.length) {
					var bc = bits.charAt(bi);
					if (bc == "0") {
						acc = acc * 2;
					} else if (bc == "1") {
						acc = acc * 2 + 1;
					} else {
						return { val: 0, raw64: null, ok: false };
					}
					bi = bi + 1;
				}
				var valB = neg ? -acc : acc;
				var isWideBin = bits.length > 32;
				return { val: valB | 0, raw64: isWideBin ? clean : null, ok: true };
			} else if (pfx == "o" || pfx == "O") {
				var oct = clean.substr(start + 2);
				if (oct.length == 0) {
					return { val: 0, raw64: null, ok: false };
				}
				var accO = 0;
				var oi = 0;
				while (oi < oct.length) {
					var oc = oct.charCodeAt(oi);
					if (oc != null && oc >= 48 && oc <= 55) {
						accO = accO * 8 + (oc - 48);
					} else {
						return { val: 0, raw64: null, ok: false };
					}
					oi = oi + 1;
				}
				var valO = neg ? -accO : accO;
				var isWideOct = oct.length > 11;
				return { val: valO | 0, raw64: isWideOct ? clean : null, ok: true };
			}
		}
		var digits = clean.substr(start);
		if (digits.length == 0) {
			return { val: 0, raw64: null, ok: false };
		}
		var di = 0;
		var acc64 = 0;
		while (di < digits.length) {
			var dc = digits.charCodeAt(di);
			if (dc == null || dc < 48 || dc > 57) {
				return { val: 0, raw64: null, ok: false };
			}
			acc64 = (acc64 * 10 + (dc - 48)) | 0;
			di = di + 1;
		}
		var stripped = digits;
		while (stripped.length > 1 && stripped.charAt(0) == "0") {
			stripped = stripped.substr(1);
		}
		var maxPos = "2147483647";
		var maxNeg = "2147483648";
		var limitStr = neg ? maxNeg : maxPos;
		var exceeds32 = stripped.length > limitStr.length || (stripped.length == limitStr.length && stripped > limitStr);
		if (!exceeds32) {
			var parsed = Std.parseInt(clean);
			if (parsed != null) {
				return { val: parsed, raw64: null, ok: true };
			}
		}
		var canonicalDec = (neg && stripped != "0" ? "-" : "") + stripped;
		return { val: (neg ? -acc64 : acc64) | 0, raw64: canonicalDec, ok: true };
	}

	function lowerStmt(stmt:Stmt):IrExpr {
		return switch (stmt) {
			case SCheckpoint(_, span):
				addError(LSAsyncCheckpoint, "checkpoint is not supported in sync lowering", span);
				makeExpr(EConst(ICNull), TVoid, span);
			case SEmit(_, _, span):
				addError(LSAsyncEmit, "emit is not supported in sync lowering", span);
				makeExpr(EConst(ICNull), TVoid, span);
			case SDefer(inner, span):
				var loweredInner = lowerStmt(inner);
				var captured:Array<Int> = [];
				collectCapturedVarIds(loweredInner, captured);
				var did = nextDeferId;
				nextDeferId = nextDeferId + 1;
				var irSpan = toIrSpan(span);
				var entryDesc:IrDeferEntryDesc = {
					id: did,
					scopeDepth: scopeDepth,
					capturedVarIds: captured,
					span: irSpan
				};
				allDeferEntries.push(entryDesc);
				activeDefers.push({
					id: did,
					scopeDepth: scopeDepth,
					stmt: inner,
					lowered: loweredInner,
					capturedVarIds: captured,
					span: irSpan
				});
				makeExpr(EMeta({ name: BirMeta.DEFER, params: [Std.string(did)] }, loweredInner), TVoid, span);
			case SLet(pat, ty, init, elseBlock, span):
				var initExpr = lowerExpr(init);
				var vTy = ty != null ? lowerTypeExpr(ty) : initExpr.ty;
				switch [vTy, initExpr.kind] {
					case [TClass("Map", [kTy, valTy]), ENew("Map", _, newArgs)] if (newArgs.length == 0):
						initExpr = makeExpr(ENew("Map", [kTy, valTy], []), TClass("Map", [kTy, valTy]), exprSpanOf(init));
					case _:
				}
				initExpr = lowerEnumRecordObjectDecl(initExpr, vTy, exprSpanOf(init));
				if (elseBlock != null) {
					var tmp = allocVar("__let_" + Std.string(nextVarId), vTy, false, false, span);
					var bindings:Array<IrExpr> = [];
					var tmpRef = makeExpr(ELocal(tmp), vTy, span);
					var matchCond = bindPatternIntoScope(pat, tmpRef, span, bindings);
					var eb:Array<IrExpr> = [];
					var ei = 0;
					while (ei < elseBlock.length) {
						eb.push(lowerStmt(elseBlock[ei]));
						ei = ei + 1;
					}
					var seq:Array<IrExpr> = [makeExpr(EVar(tmp, initExpr), TVoid, span)];
					var elseBody = makeExpr(EMeta({ name: BirMeta.LET_ELSE, params: [] }, makeExpr(EBlock(eb), TVoid, span)), TVoid, span);
					if (matchCond != null) {
						var negCond = makeExpr(EUnOp(UONot, false, matchCond), TBool, span);
						seq.push(makeExpr(EIf(negCond, elseBody, null), TVoid, span));
					} else {
						seq.push(elseBody);
					}
					var bi = 0;
					while (bi < bindings.length) {
						seq.push(bindings[bi]);
						bi = bi + 1;
					}
					makeExpr(EBlock(seq), TVoid, span);
				} else {
					switch (pat) {
						case PIdent(name, _):
							var v = allocVar(name, vTy, false, false, span);
							makeExpr(EVar(v, initExpr), TVoid, span);
						default:
							var tmp = allocVar("__let_" + Std.string(nextVarId), vTy, false, false, span);
							var bindings:Array<IrExpr> = [];
							bindPatternIntoScope(pat, makeExpr(ELocal(tmp), vTy, span), span, bindings);
							var seq:Array<IrExpr> = [makeExpr(EVar(tmp, initExpr), TVoid, span)];
							var bi = 0;
							while (bi < bindings.length) {
								seq.push(bindings[bi]);
								bi = bi + 1;
							}
							makeExpr(EBlock(seq), TVoid, span);
					}
				}
			case SVar(name, ty, init, span):
				var initExpr = lowerExpr(init);
				var vTy = ty != null ? lowerTypeExpr(ty) : initExpr.ty;
				switch [vTy, initExpr.kind] {
					case [TClass("Map", [kTy, valTy]), ENew("Map", _, newArgs)] if (newArgs.length == 0):
						initExpr = makeExpr(ENew("Map", [kTy, valTy], []), TClass("Map", [kTy, valTy]), exprSpanOf(init));
					case _:
				}
				var v = allocVar(name, vTy, true, false, span);
				if (isUnsignedTypeExpr(ty)) {
					unsignedVarIds.set(v.id, true);
				}
				makeExpr(EVar(v, initExpr), TVoid, span);
			case SAssign(target, op, value, span):
				var lt = lowerExpr(target);
				var lv = lowerExpr(value);
				var bop:IrBinOp = switch (op) {
					case AEq: BOAssign;
					case APlusEq: BOAssignOp(BOAdd);
					case AMinusEq: BOAssignOp(BOSub);
					case AStarEq: BOAssignOp(BOMul);
					case ASlashEq: BOAssignOp(BODiv);
					case APercentEq: BOAssignOp(BOMod);
				};
				makeExpr(EBinOp(bop, lt, lv), TVoid, span);
			case SExpr(e, _):
				lowerExpr(e);
			case SReturn(val, span):
				lowerReturnWithDefers(val, span);
			case SBreak(_, span):
				lowerBreakWithDefers(span);
			case SContinue(span):
				lowerContinueWithDefers(span);
			case SWhile(cond, body, span):
				var lc = lowerExpr(cond);
				pushScope();
				loopScopeDepths.push(scopeDepth);
				var stmts:Array<IrExpr> = [];
				var i = 0;
				while (i < body.length) {
					stmts.push(lowerStmt(body[i]));
					i = i + 1;
				}
				var ds = popScopeDefers();
				var di = 0;
				while (di < ds.length) {
					stmts.push(ds[di]);
					di = di + 1;
				}
				loopScopeDepths.pop();
				popScope();
				makeExpr(EWhile(lc, makeExpr(EBlock(stmts), TVoid, span), false), TVoid, span);
			case SLoop(body, span):
				pushScope();
				loopScopeDepths.push(scopeDepth);
				var stmts:Array<IrExpr> = [];
				var i = 0;
				while (i < body.length) {
					stmts.push(lowerStmt(body[i]));
					i = i + 1;
				}
				var ds = popScopeDefers();
				var di = 0;
				while (di < ds.length) {
					stmts.push(ds[di]);
					di = di + 1;
				}
				loopScopeDepths.pop();
				popScope();
				makeExpr(EWhile(makeExpr(EConst(ICBool(true)), TBool, span), makeExpr(EBlock(stmts), TVoid, span), false), TVoid, span);
			case SFor(pat, iter, body, span):
				pushScope();
				loopScopeDepths.push(scopeDepth);
				var iterName = patternBindingName(pat);
				var startExpr:IrExpr;
				var endExpr:IrExpr;
				var iterVar:IrVar;
				var elemBinding:Null<IrExpr> = null;
				switch (iter) {
					case EBinary(OpRange, left, right, _):
						startExpr = lowerExpr(left);
						endExpr = lowerExpr(right);
						var vTy = !isVoidType(startExpr.ty) ? startExpr.ty : TInt(32);
						iterVar = allocVar(iterName, vTy, false, false, span);
					case EBinary(OpRangeEq, left, right, _):
						startExpr = lowerExpr(left);
						var rawEnd = lowerExpr(right);
						endExpr = makeExpr(EBinOp(BOAdd, rawEnd, makeExpr(EConst(ICInt(1)), TInt(32), span)), rawEnd.ty, span);
						var vTy = !isVoidType(startExpr.ty) ? startExpr.ty : TInt(32);
						iterVar = allocVar(iterName, vTy, false, false, span);
					default:
						var collExpr = lowerExpr(iter);
						var elemTy = resolveIndexType(collExpr.ty);
						var idxVar = allocVar("__idx_" + Std.string(nextVarId), TInt(32), false, false, span);
						iterVar = idxVar;
						startExpr = makeExpr(EConst(ICInt(0)), TInt(32), span);
						endExpr = makeExpr(EField(collExpr, "length", false), TInt(32), span);
						var elemVar = allocVar(iterName, elemTy, false, false, span);
						elemBinding = makeExpr(EVar(elemVar, makeExpr(EArray(collExpr, makeExpr(ELocal(idxVar), TInt(32), span)), elemTy, span)), TVoid, span);
				}
				var stmts:Array<IrExpr> = [];
				if (elemBinding != null) {
					stmts.push(elemBinding);
				}
				var i = 0;
				while (i < body.length) {
					var loweredLoopSt = lowerStmt(body[i]);
					var hoistedLoopSt = hoistPropagateExpr(loweredLoopSt, stmts);
					stmts.push(hoistedLoopSt);
					i = i + 1;
				}
				var ds = popScopeDefers();
				var di = 0;
				while (di < ds.length) {
					stmts.push(ds[di]);
					di = di + 1;
				}
				loopScopeDepths.pop();
				popScope();
				makeExpr(ERangeFor(iterVar, startExpr, endExpr, makeExpr(EBlock(stmts), TVoid, span)), TVoid, span);
		};
	}

	function isUnsignedTypeExpr(ty:Null<TypeExpr>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TyNamed(path, _, _):
				var base = path.length > 0 ? path[path.length - 1] : "";
				base == "UInt" || base == "UInt8" || base == "UInt16" || base == "UInt32" || base == "UInt64";
			case _: false;
		};
	}

	function isUnsignedIrExpr(expr:IrExpr):Bool {
		return switch (expr.kind) {
			case ELocal(v): unsignedVarIds.exists(v.id);
			case _: false;
		};
	}

	function lowerBinOp(op:BinOp):Null<IrBinOp> {
		return switch (op) {
			case OpAdd: BOAdd;
			case OpSub: BOSub;
			case OpMul: BOMul;
			case OpDiv: BODiv;
			case OpMod: BOMod;
			case OpEq: BOEq;
			case OpNotEq: BONotEq;
			case OpLt: BOLt;
			case OpLtEq: BOLtEq;
			case OpGt: BOGt;
			case OpGtEq: BOGtEq;
			case OpAnd: BOBoolAnd;
			case OpOr: BOBoolOr;
			case OpBitAnd: BOAnd;
			case OpBitOr: BOOr;
			case OpBitXor: BOXor;
			case OpShl: BOShl;
			case OpShr: BOShr;
			case OpUShr: BOUShr;
			case OpRange, OpRangeEq: BOInterval;
			case OpPipe, OpIs, OpSpaceship, OpNullCoalesce: null;
		};
	}

	function lowerExpr(expr:Expr):IrExpr {
		return switch (expr) {
			case EAwait(_, span):
				addError(LSAsyncAwait, "await is not supported in sync lowering", span);
				makeExpr(EConst(ICNull), TVoid, span);
			case ERace(_, span):
				addError(LSAsyncRace, "race is not supported in sync lowering", span);
				makeExpr(EConst(ICNull), TVoid, span);
			case ESpawn(_, span):
				addError(LSAsyncSpawn, "spawn is not supported in sync lowering", span);
				makeExpr(EConst(ICNull), TVoid, span);
			case EJoin(_, span):
				addError(LSAsyncJoin, "join is not supported in sync lowering", span);
				makeExpr(EConst(ICNull), TVoid, span);
			case ECancelFlow(_, span):
				addError(LSAsyncCancel, "cancel is not supported in sync lowering", span);
				makeExpr(EConst(ICNull), TVoid, span);
			case EFlowBlock(_, _, _, span):
				addError(LSAsyncFlow, "flow block is not supported in sync lowering", span);
				makeExpr(EConst(ICNull), TVoid, span);
			case EClosure(params, retTy, isFlow, body, span):
				if (isFlow) {
					addError(LSAsyncFlow, "flow closure is not supported in sync lowering", span);
					makeExpr(EConst(ICNull), TVoid, span);
				} else {
					lowerClosure(params, retTy, body, span);
				}
			case EInt(raw, suffix, span):
				var parsed = parseIntLiteral(raw);
				if (!parsed.ok) {
					addError(LSLoweringError, "invalid integer literal '" + raw + "'", span);
				}
				if (parsed.raw64 != null) {
					var inner64 = makeExpr(EConst(ICInt(parsed.val)), TInt(64), span);
					makeExpr(EMeta({ name: BirMeta.INT64_LIT, params: [parsed.raw64] }, inner64), TInt(64), span);
				} else if (suffix == SDecimal) {
					recordBuiltinIfNeeded("std.Decimal128");
					var decTy = TClass("std.Decimal128", []);
					makeExpr(
						ECall(
							makeExpr(EField(makeExpr(ETypeExpr("std.Decimal128"), decTy, span), "fromInt", true), TFn([{ name: "v", ty: TInt(32), isOptional: false }], decTy), span),
							[makeExpr(EConst(ICInt(parsed.val)), TInt(32), span)]
						),
						decTy,
						span
					);
				} else if (suffix == SF32 || suffix == SF64) {
					var fr:FloatRole = suffix == SF32 ? FRValue : FRAccumulator;
					makeExpr(EConst(ICFloat(raw)), TFloat(fr), span, fr);
				} else {
					var ty:IrType = switch (suffix) {
						case SI64, SU64: TInt(64);
						default: TInt(32);
					};
					makeExpr(EConst(ICInt(parsed.val)), ty, span);
				}
			case EFloat(raw, suffix, span):
				if (suffix == SDecimal) {
					recordBuiltinIfNeeded("std.Decimal128");
					var decTy = TClass("std.Decimal128", []);
					makeExpr(
						ECall(
							makeExpr(EField(makeExpr(ETypeExpr("std.Decimal128"), decTy, span), "fromString", true), TFn([{ name: "s", ty: TString, isOptional: false }], decTy), span),
							[makeExpr(EConst(ICString(raw)), TString, span)]
						),
						decTy,
						span
					);
				} else {
					var fr:FloatRole = suffix == SF32 ? FRValue : FRAccumulator;
					makeExpr(EConst(ICFloat(raw)), TFloat(fr), span, fr);
				}
			case EBool(b, span):
				makeExpr(EConst(ICBool(b)), TBool, span);
			case EString(s, _, span):
				makeExpr(EConst(ICString(s)), TString, span);
			case EBytes(s, span):
				recordBuiltinIfNeeded("std.Bytes");
				recordBuiltinIfNeeded("std.bytes.Buffer");
				var bytesTy = TClass("std.Bytes", []);
				makeExpr(
					ECall(
						makeExpr(EField(makeExpr(ETypeExpr("std.bytes.Buffer"), TClass("std.bytes.Buffer", []), span), "fromUtf8", true), TFn([{ name: "s", ty: TString, isOptional: false }], bytesTy), span),
						[makeExpr(EConst(ICString(s)), TString, span)]
					),
					bytesTy,
					span
				);
			case EChar(c, span):
				var codeOpt = c.length > 0 ? c.charCodeAt(0) : 0;
				var code = codeOpt != null ? codeOpt : 0;
				makeExpr(EConst(ICInt(code)), TInt(32), span);
			case EUnit(span):
				makeExpr(EConst(ICNull), TVoid, span);
			case EInterpString(parts, span):
				var cur:IrExpr = makeExpr(EConst(ICString("")), TString, span);
				var i = 0;
				while (i < parts.length) {
					var partExpr:IrExpr = switch (parts[i]) {
						case SPLit(text): makeExpr(EConst(ICString(text)), TString, span);
						case SPExpr(e): lowerExpr(e);
					};
					if (i == 0) {
						cur = partExpr.ty == TString
							? partExpr
							: makeExpr(EBinOp(BOAdd, makeExpr(EConst(ICString("")), TString, span), partExpr), TString, span);
					} else {
						cur = makeExpr(EBinOp(BOAdd, cur, partExpr), TString, span);
					}
					i = i + 1;
				}
				cur;
			case EIdent(name, span):
				var v = lookupVar(name);
				if (v != null) {
					makeExpr(ELocal(v), v.ty, span);
				} else if (name.length > 1 && name.charAt(0) == ".") {
					var variant = name.substring(1, name.length);
					recordBuiltinIfNeeded("std.RoundingMode");
					makeExpr(EField(makeExpr(ETypeExpr("std.RoundingMode"), TEnum("std.RoundingMode", []), span), variant, true), TEnum("std.RoundingMode", []), span);
				} else {
					var topFull = fullTypeName(currentModName, capClassName(currentModName));
					var constInit = knownConstInits.get(currentModName + "." + name);
					var constTy = knownConstTypes.get(currentModName + "." + name);
					if (constInit != null && constTy != null) {
						var ci = lowerExpr(constInit);
						ci = lowerEnumRecordObjectDecl(ci, constTy, span);
						var isBytesConst = switch (constTy) {
							case TClass("std.Bytes", _) | TClass("std.bytes.Bytes", _): true;
							case _: false;
						};
						if (isBytesConst) {
							switch (ci.kind) {
								case EConst(ICString(s)):
									recordBuiltinIfNeeded("std.bytes.Buffer");
									ci = makeExpr(
										ECall(
											makeExpr(EField(makeExpr(ETypeExpr("std.bytes.Buffer"), TClass("std.bytes.Buffer", []), span), "fromUtf8", true), TFn([{ name: "s", ty: TString, isOptional: false }], constTy), span),
											[makeExpr(EConst(ICString(s)), TString, span)]
										),
										constTy,
										span
									);
								case _:
							}
						}
						return ci;
					}
					var fnTy = knownFnTypes.get(currentModName + "." + name);
					if (fnTy != null) {
						makeExpr(EField(makeExpr(ETypeExpr(topFull), TClass(topFull, []), span), name, true), fnTy, span);
					} else {
						var full = knownTypeNames.get(name);
						if (full != null) {
							if (knownEnumNames.exists(full)) {
								makeExpr(ETypeExpr(full), TEnum(full, []), span);
							} else {
								makeExpr(ETypeExpr(full), TClass(full, []), span);
							}
						} else if (name == "Result" || name == "Option") {
							recordBuiltinIfNeeded(name);
							makeExpr(ETypeExpr(name), TEnum(name, []), span);
						} else if (name == "Ok" || name == "Err") {
							recordBuiltinIfNeeded("Result");
							var resTy:IrType = switch (currentFnRetTy) {
								case TEnum(ef, ea) if (ef == "Result" || ef == "std.Result"): TEnum(ef, ea);
								case _: TEnum("Result", []);
							};
							makeExpr(EField(makeExpr(ETypeExpr("Result"), resTy, span), name, true), resTy, span);
						} else if (name == "Some" || name == "None") {
							recordBuiltinIfNeeded("Option");
							makeExpr(EField(makeExpr(ETypeExpr("Option"), TEnum("Option", []), span), name, true), TEnum("Option", []), span);
						} else if (name == "Decimal" || name == "Decimal128" || name == "Dec") {
							recordBuiltinIfNeeded("std.Decimal128");
							makeExpr(ETypeExpr("std.Decimal128"), TClass("std.Decimal128", []), span);
						} else if (name == "MutArray" || name == "Array") {
							recordBuiltinIfNeeded("Array");
							makeExpr(ETypeExpr("Array"), TClass("Array", []), span);
						} else if (name == "Int32Array") {
							recordBuiltinIfNeeded("std.typed.Int32Array");
							makeExpr(ETypeExpr("std.typed.Int32Array"), TClass("std.typed.Int32Array", []), span);
						} else if (name == "Float32Array") {
							recordBuiltinIfNeeded("std.typed.Float32Array");
							makeExpr(ETypeExpr("std.typed.Float32Array"), TClass("std.typed.Float32Array", []), span);
						} else if (name == "MutMap" || name == "Map") {
							recordBuiltinIfNeeded("Map");
							makeExpr(ETypeExpr("Map"), TClass("Map", []), span);
						} else if (name == "Instant" || name == "Fs" || name == "FsError" || name == "Clock" || name == "Path") {
							recordBuiltinIfNeeded("std.sys." + name);
							makeExpr(ETypeExpr("std.sys." + name), TClass("std.sys." + name, []), span);
						} else if (name == "Duration") {
							recordBuiltinIfNeeded("std.time.Duration");
							makeExpr(ETypeExpr("std.time.Duration"), TClass("std.time.Duration", []), span);
						} else if (name == "BeepVm" || name == "CompiledModule" || name == "VmError" || name == "VmFuel") {
							recordBuiltinIfNeeded("beep.vm." + name);
							makeExpr(ETypeExpr("beep.vm." + name), TClass("beep.vm." + name, []), span);
						} else if (name == "Int64" || name == "UInt64") {
							recordBuiltinIfNeeded("std.Int64Ops");
							makeExpr(ETypeExpr("std.Int64Ops"), TClass("std.Int64Ops", []), span);
						} else if (name == "Int" || name == "Int8" || name == "Int16" || name == "Int32" || name == "UInt" || name == "UInt8" || name == "UInt16" || name == "UInt32") {
							recordBuiltinIfNeeded("std.IntOps");
							makeExpr(ETypeExpr("std.IntOps"), TClass("std.IntOps", []), span);
						} else if (name == "Html") {
							recordBuiltinIfNeeded("Html");
							makeExpr(ETypeExpr("Html"), TClass("Html", []), span);
						} else if (name == "Record") {
							recordBuiltinIfNeeded("Record");
							makeExpr(ETypeExpr("Record"), TClass("Record", []), span);
						} else if (name == "Buffer" || name == "ByteWriter" || name == "ByteReader" || name == "Bytes" || name == "BytesView") {
							recordBuiltinIfNeeded("std.bytes." + name);
							makeExpr(ETypeExpr("std.bytes." + name), TClass("std.bytes." + name, []), span);
						} else if (name == "CodePoint" || name == "Utf16Offset") {
							recordBuiltinIfNeeded("std.unicode." + name);
							makeExpr(ETypeExpr("std.unicode." + name), TClass("std.unicode." + name, []), span);
						} else if (name == "ReadError") {
							recordBuiltinIfNeeded("std.bytes.ReadError");
							makeExpr(ETypeExpr("std.bytes.ReadError"), TEnum("std.bytes.ReadError", []), span);
						} else if (name == "JsonError") {
							recordBuiltinIfNeeded("std.json.JsonError");
							makeExpr(ETypeExpr("std.json.JsonError"), TEnum("std.json.JsonError", []), span);
						} else if (name == "ArithErr") {
							recordBuiltinIfNeeded("std.arith.ArithErr");
							makeExpr(ETypeExpr("std.arith.ArithErr"), TEnum("std.arith.ArithErr", []), span);
						} else if (name == "RoundingMode") {
							recordBuiltinIfNeeded("std.RoundingMode");
							makeExpr(ETypeExpr("std.RoundingMode"), TEnum("std.RoundingMode", []), span);
						} else if (name == "sha256First16" || name == "sha256First16Pair" || name == "sha256First16Triple") {
							recordBuiltinIfNeeded("std.crypto.BeepCrypto");
							recordBuiltinIfNeeded("std.bytes.Bytes");
							recordBuiltinIfNeeded("std.bytes.BytesView");
							var bvTy:IrType = TClass("std.bytes.BytesView", []);
							var fnParams:Array<IrFnArg> = if (name == "sha256First16") {
								[{ name: "a", ty: bvTy, isOptional: false }];
							} else if (name == "sha256First16Pair") {
								[{ name: "a", ty: bvTy, isOptional: false }, { name: "b", ty: bvTy, isOptional: false }];
							} else {
								[{ name: "a", ty: bvTy, isOptional: false }, { name: "b", ty: bvTy, isOptional: false }, { name: "c", ty: bvTy, isOptional: false }];
							};
							var fnTy:IrType = TFn(fnParams, TClass("std.bytes.Bytes", []));
							makeExpr(EField(makeExpr(ETypeExpr("std.crypto.BeepCrypto"), TClass("std.crypto.BeepCrypto", []), span), name, true), fnTy, span);
						} else if (name == "Set") {
							recordBuiltinIfNeeded("Set");
							makeExpr(ETypeExpr("Set"), TClass("Set", []), span);
						} else if (name == "parseJsonStrict") {
							recordBuiltinIfNeeded("std.EnumRecord");
							recordBuiltinIfNeeded("std.json.JsonError");
							recordBuiltinIfNeeded("Result");
							var resTy:IrType = TEnum("Result", [TString, TEnum("std.json.JsonError", [])]);
							var fnTy:IrType = TFn([
								{ name: "raw", ty: TString, isOptional: false },
								{ name: "maxDepth", ty: TInt(32), isOptional: false }
							], resTy);
							makeExpr(EField(makeExpr(ETypeExpr("std.EnumRecord"), TClass("std.EnumRecord", []), span), "parseJsonStrict", true), fnTy, span);
						} else if (name == "decodeAs") {
							recordBuiltinIfNeeded("std.EnumRecord");
							recordBuiltinIfNeeded("std.json.JsonError");
							recordBuiltinIfNeeded("Result");
							recordBuiltinIfNeeded("Union");
							var resTy:IrType = TEnum("Result", [TClass("Union", []), TEnum("std.json.JsonError", [])]);
							var fnTy:IrType = TFn([{ name: "doc", ty: TString, isOptional: false }], resTy);
							makeExpr(EField(makeExpr(ETypeExpr("std.EnumRecord"), TClass("std.EnumRecord", []), span), "decodeAs", true), fnTy, span);
						} else if (name == "E") {
							recordBuiltinIfNeeded("std.EnumRecord");
							makeExpr(ETypeExpr("std.EnumRecord"), TClass("std.EnumRecord", []), span);
						} else if (activeTypeParams.get(name) != null) {
							makeExpr(EConst(ICString(name)), TString, span);
						} else if (name == "T" || name == "K" || name == "V" || name == "U" || name == "R" || name == "X") {
							makeExpr(EConst(ICString(name)), TString, span);
						} else if (name == "self") {
							makeExpr(EConst(ICThis), activeSelfTy != null ? activeSelfTy : TClass(topFull, []), span);
						} else {
							makeExpr(EField(makeExpr(ETypeExpr(topFull), TClass(topFull, []), span), name, true), TVoid, span);
						}
					}
				}
			case ESpecial(name, span):
				var topFull = fullTypeName(currentModName, capClassName(currentModName));
				makeExpr(EConst(name == "self" ? ICThis : ICSuper), (name == "self" && activeSelfTy != null) ? activeSelfTy : TClass(topFull, []), span);
			case EField(obj, field, span):
				switch (obj) {
					case EIdent(enName, _) if (field == "cases" || field == "fromName"):
						var tpInfo = activeTypeParams.get(enName);
						var resolvedEn = knownTypeNames.get(enName);
						var elemTy:Null<IrType> = if (tpInfo != null) {
							TParam(tpInfo);
						} else if (resolvedEn != null && knownEnumNames.exists(resolvedEn)) {
							TEnum(resolvedEn, []);
						} else {
							null;
						};
						if (elemTy != null) {
							recordBuiltinIfNeeded("std.EnumRecord");
							var erType = makeExpr(ETypeExpr("std.EnumRecord"), TClass("std.EnumRecord", []), span);
							if (field == "cases") {
								recordBuiltinIfNeeded("Array");
								return makeExpr(
									ECall(makeExpr(EField(erType, "cases", true), TClass("std.EnumRecord", []), span), []),
									TClass("Array", [elemTy]),
									span
								);
							} else {
								return makeExpr(
									EField(erType, "fromName", true),
									TFn([{ name: "name", ty: TString, isOptional: false }], TEnum("Option", [elemTy])),
									span
								);
							}
						}
					case _:
				}
				var lo = lowerExpr(obj);
				switch (lo.kind) {
					case ETypeExpr(tn) if (field == "cases" && (tn == "std.EnumRecord" || knownEnumNames.exists(tn))):
						recordBuiltinIfNeeded("Array");
						recordBuiltinIfNeeded("std.EnumRecord");
						var casesElemTy:IrType = switch (lo.ty) {
							case TParam(tp): TParam(tp);
							case TEnum(en, ps): TEnum(en, ps);
							case _:
								var resolvedEn = knownTypeNames.get(tn);
								if (resolvedEn != null && knownEnumNames.exists(resolvedEn)) {
									TEnum(resolvedEn, []);
								} else if (activeTypeParams.exists(tn)) {
									TParam(activeTypeParams.get(tn));
								} else {
									TClass("std.EnumRecord", []);
								}
						};
						var erType = makeExpr(ETypeExpr("std.EnumRecord"), TClass("std.EnumRecord", []), span);
						return makeExpr(
							ECall(makeExpr(EField(erType, "cases", true), TClass("std.EnumRecord", []), span), []),
							TClass("Array", [casesElemTy]),
							span
						);
					case ETypeExpr(tn) if (field == "fromName" && (tn == "std.EnumRecord" || knownEnumNames.exists(tn))):
						recordBuiltinIfNeeded("std.EnumRecord");
						var enumElemTy:IrType = switch (lo.ty) {
							case TParam(tp): TParam(tp);
							case TEnum(en, ps): TEnum(en, ps);
							case _:
								var resolvedEn = knownTypeNames.get(tn);
								if (resolvedEn != null && knownEnumNames.exists(resolvedEn)) {
									TEnum(resolvedEn, []);
								} else if (activeTypeParams.exists(tn)) {
									TParam(activeTypeParams.get(tn));
								} else {
									TClass("std.EnumRecord", []);
								}
						};
						var erType = makeExpr(ETypeExpr("std.EnumRecord"), TClass("std.EnumRecord", []), span);
						return makeExpr(
							EField(erType, "fromName", true),
							TFn([{ name: "name", ty: TString, isOptional: false }], TEnum("Option", [enumElemTy])),
							span
						);
					case ETypeExpr("Record") if (field == "fromKeys"):
						recordBuiltinIfNeeded("std.EnumRecord");
						var erType = makeExpr(ETypeExpr("std.EnumRecord"), TClass("std.EnumRecord", []), span);
						return makeExpr(EField(erType, "fromKeys", true), TClass("std.EnumRecord", []), span);
					case _:
				}
				if (field == "name") {
					var isEnumVal = switch (lo.ty) {
						case TClass("std.EnumRecord", _): true;
						case TParam(tp) if (tp.name == "E"): true;
						case _: false;
					};
					if (isEnumVal) {
						recordBuiltinIfNeeded("std.EnumRecord");
						var erType = makeExpr(ETypeExpr("std.EnumRecord"), TClass("std.EnumRecord", []), span);
						return makeExpr(
							ECall(makeExpr(EField(erType, "name", true), TClass("std.EnumRecord", []), span), [lo]),
							TString,
							span
						);
					}
				}
				if (field == "message" && switch (lo.ty) {
					case TEnum("std.json.JsonError" | "JsonError", _): true;
					case TClass("std.json.JsonError" | "JsonError", _): true;
					case _: false;
				}) {
					var msgFnTy:IrType = IrType.TFn([], IrType.TString);
					return makeExpr(
						ECall(makeExpr(EField(lo, "message", false), msgFnTy, span), []),
						IrType.TString,
						span
					);
				}
				var fTy = resolveFieldType(lo.ty, field);
				if (isVoidType(fTy)) {
					switch (lo.ty) {
						case TEnum(enFull, _):
							if (resolveEnumCtorIndex(enFull, field) >= 0) {
								fTy = lo.ty;
							}
						case TAnon(_, _):
							addError(LSLoweringError, "Unknown field '" + field + "' on anonymous record type", span);
						case TClass(fullName, _) if (knownRecordFields.exists(fullName)):
							addError(LSLoweringError, "Unknown field '" + field + "' on record '" + fullName + "'", span);
						default:
					}
				}
				var isStaticField = switch (lo.kind) {
					case ETypeExpr(_): true;
					case _: false;
				};
				makeExpr(EField(lo, field, isStaticField), fTy, span);
			case EIndex(obj, index, span):
				var lo = lowerExpr(obj);
				var li = lowerExpr(index);
				var elemTy = resolveIndexType(lo.ty);
				var isGenericRec = switch (lo.ty) {
					case TParam(_): true;
					case _: false;
				};
				var isEnumRec = isEnumRecordType(lo.ty) || isGenericRec;
				if (isEnumRec) {
					recordBuiltinIfNeeded("std.EnumRecord");
					if (isGenericRec) {
						recordBuiltinIfNeeded("Union");
					}
					var retElemTy = isGenericRec ? TClass("Union", []) : elemTy;
					makeExpr(
						ECall(
							makeExpr(EField(makeExpr(ETypeExpr("std.EnumRecord"), TClass("std.EnumRecord", []), span), "get", true), TClass("std.EnumRecord", []), span),
							[lo, li]
						),
						retElemTy,
						span
					);
				} else {
					var recFields = lookupKnownRecordFields(lo.ty);
					var idxEn = resolveEnumFullName(li.ty);
					var idxEnDecl = idxEn != null ? knownEnumDecls.get(idxEn) : null;
					var canSwitchRecord = false;
					if (recFields != null && idxEnDecl != null && idxEnDecl.variants.length > 0) {
						canSwitchRecord = true;
						var vi = 0;
						while (vi < idxEnDecl.variants.length) {
							var vn = idxEnDecl.variants[vi].name;
							var fl = vn.length > 0 ? vn.charAt(0).toLowerCase() + vn.substring(1) : vn;
							if (!recFields.exists(fl) && !recFields.exists(vn)) {
								canSwitchRecord = false;
								break;
							}
							vi = vi + 1;
						}
					}
					if (canSwitchRecord) {
						var cases:Array<IrSwitchCase> = [];
						var resTy:IrType = TVoid;
						var vi = 0;
						while (vi < idxEnDecl.variants.length) {
							var vn = idxEnDecl.variants[vi].name;
							var fl = vn.length > 0 ? vn.charAt(0).toLowerCase() + vn.substring(1) : vn;
							var fieldName = recFields.exists(fl) ? fl : vn;
							var fTy = recFields.get(fieldName);
							if (fTy != null && isVoidType(resTy)) {
								resTy = fTy;
							}
							cases.push({
								values: [makeExpr(EConst(ICString(vn)), TString, span)],
								body: makeExpr(EField(lo, fieldName, false), fTy != null ? fTy : elemTy, span),
								span: toIrSpan(span)
							});
							vi = vi + 1;
						}
						if (isVoidType(resTy)) {
							resTy = elemTy;
						}
						makeExpr(ESwitch(li, cases, null, true), resTy, span);
					} else {
						makeExpr(EArray(lo, li), elemTy, span);
					}
				}
			case ECall(callee, typeArgs, args, span):
				switch (callee) {
					case EIdent("splitText", _) if (args.length == 2):
						var s = lowerExpr(args[0].value);
						var sep = lowerExpr(args[1].value);
						recordBuiltinIfNeeded("Array");
						return makeExpr(
							ECall(makeExpr(EField(s, "split", false), TFn([{ name: "sep", ty: TString, isOptional: false }], TClass("Array", [TString])), span), [sep]),
							TClass("Array", [TString]),
							span
						);
					case EIdent("isEmpty", _) if (args.length == 1):
						var s = lowerExpr(args[0].value);
						return makeExpr(
							EBinOp(BOEq, makeExpr(EField(s, "length", false), TInt(32), span), makeExpr(EConst(ICInt(0)), TInt(32), span)),
							TBool,
							span
						);
					case EIdent("stripPrefix", _) if (args.length == 2):
						var s = lowerExpr(args[0].value);
						var pfx = lowerExpr(args[1].value);
						recordBuiltinIfNeeded("Option");
						var optStr:IrType = IrType.TEnum("Option", [IrType.TString]);
						var sVar = allocVar("__sp_s_" + Std.string(nextVarId), TString, false, false, span);
						var pVar = allocVar("__sp_p_" + Std.string(nextVarId), TString, false, false, span);
						var sRef = makeExpr(ELocal(sVar), TString, span);
						var pRef = makeExpr(ELocal(pVar), TString, span);
						var starts = makeExpr(
							ECall(makeExpr(EField(sRef, "startsWith", false), TFn([{ name: "prefix", ty: TString, isOptional: false }], TBool), span), [pRef]),
							TBool,
							span
						);
						var rest = makeExpr(
							ECall(makeExpr(EField(sRef, "substring", false), TFn([{ name: "start", ty: TInt(32), isOptional: false }], TString), span), [makeExpr(EField(pRef, "length", false), TInt(32), span)]),
							TString,
							span
						);
						var someVal = makeExpr(ECall(makeExpr(EField(makeExpr(ETypeExpr("Option"), optStr, span), "Some", true), TFn([{ name: "v", ty: TString, isOptional: false }], optStr), span), [rest]), optStr, span);
						var noneVal = makeExpr(EField(makeExpr(ETypeExpr("Option"), optStr, span), "None", true), optStr, span);
						return makeExpr(EBlock([
							makeExpr(EVar(sVar, s), TVoid, span),
							makeExpr(EVar(pVar, pfx), TVoid, span),
							makeExpr(EIf(starts, someVal, noneVal), optStr, span)
						]), optStr, span);
					case EIdent("decodeAs", _) if (typeArgs.length > 0 && args.length == 1):
						recordBuiltinIfNeeded("std.EnumRecord");
						recordBuiltinIfNeeded("std.json.JsonError");
						recordBuiltinIfNeeded("Result");
						var targetTy = lowerTypeExpr(typeArgs[0]);
						var resTy:IrType = TEnum("Result", [targetTy, TEnum("std.json.JsonError", [])]);
						var fnTy:IrType = TFn([{ name: "doc", ty: TString, isOptional: false }], resTy);
						var loweredDoc = lowerExpr(args[0].value);
						return makeExpr(
							ECall(
								makeExpr(EField(makeExpr(ETypeExpr("std.EnumRecord"), TClass("std.EnumRecord", []), span), "decodeAs", true), fnTy, span),
								[loweredDoc]
							),
							resTy,
							span
						);
					case EField(EIdent("Iso", _), "new", _) if (args.length == 1):
						return lowerExpr(args[0].value);
					case EField(EIdent("MutMap", _), "new", _) if (args.length == 0):
						recordBuiltinIfNeeded("Map");
						return makeExpr(ENew("Map", [TString, TString], []), TClass("Map", [TString, TString]), span);
					case EField(ECall(EIdent("MutMap", _), ta, innerArgs, _), "new", _) if (args.length == 0 && innerArgs.length == 0):
						recordBuiltinIfNeeded("Map");
						var kTy = ta.length > 0 ? lowerTypeExpr(ta[0]) : TString;
						var vTy = ta.length > 1 ? lowerTypeExpr(ta[1]) : TString;
						return makeExpr(ENew("Map", [kTy, vTy], []), TClass("Map", [kTy, vTy]), span);
					case _:
				}
				var freezeTarget:Null<Expr> = null;
				switch (callee) {
					case EField(target, "freeze", _) if (args.length == 0):
						freezeTarget = target;
					case _:
				}
				var mutArrElemTy:Null<IrType> = null;
				switch (callee) {
					case EField(EIdent("MutArray", _), "new", _) if (args.length <= 1):
						mutArrElemTy = TVoid;
					case EField(ECall(EIdent("MutArray", _), ta, innerArgs, _), "new", _) if (args.length <= 1 && innerArgs.length == 0):
						mutArrElemTy = ta.length > 0 ? lowerTypeExpr(ta[0]) : TVoid;
					case EField(EIdent("Array", _), "new", _) if (args.length <= 1):
						mutArrElemTy = TVoid;
					case EField(ECall(EIdent("Array", _), ta, innerArgs, _), "new", _) if (args.length <= 1 && innerArgs.length == 0):
						mutArrElemTy = ta.length > 0 ? lowerTypeExpr(ta[0]) : TVoid;
					case _:
				}
				var isKeysCall = switch (callee) {
					case EIdent("keys", _) if (args.length == 1): true;
					case _: false;
				};
				switch (callee) {
					case EField(primRecv, primField, _) if (primField != "toString"):
						var lpr = lowerExpr(primRecv);
						var pk:Null<String> = switch (lpr.ty) {
							case TString: "String";
							case TBool: "Bool";
							case TInt(w): "Int" + Std.string(w);
							case TFloat(_): "Float";
							case _: null;
						};
						if (pk != null) {
							var entry = primImplMethods.get(pk + "." + primField);
							if (entry != null) {
								var callArgs:Array<IrExpr> = [lpr];
								var pai = 0;
								while (pai < args.length) {
									callArgs.push(lowerExpr(args[pai].value));
									pai = pai + 1;
								}
								return makeExpr(
									ECall(
										makeExpr(EField(makeExpr(ETypeExpr(entry.implFull), TClass(entry.implFull, []), span), entry.methodName, true), TVoid, span),
										callArgs
									),
									entry.retTy,
									span
								);
							}
						}
					case _:
				}
				var tparamToStringRecv:Null<Expr> = switch (callee) {
					case EField(target, "toString", _) if (args.length == 0): target;
					case _: null;
				};
				if (tparamToStringRecv != null) {
					var rt = lowerExpr(tparamToStringRecv);
					var isTp = switch (rt.ty) {
						case TParam(_): true;
						case _: false;
					};
					if (isTp) {
						recordBuiltinIfNeeded("std.EnumRecord");
						return makeExpr(
							ECall(
								makeExpr(EField(makeExpr(ETypeExpr("std.EnumRecord"), TClass("std.EnumRecord", []), span), "fmtCell", true), TFn([{ name: "x", ty: rt.ty, isOptional: false }], TString), span),
								[rt]
							),
							TString,
							span
						);
					}
				}
				if (freezeTarget != null) {
					var ft = lowerExpr(freezeTarget);
					switch (ft.ty) {
						case TClass("Array", _) | TClass("MutArray", _) | TClass("Map", _) | TClass("MutMap", _):
							ft;
						case _:
							makeExpr(ECall(makeExpr(EField(ft, "freeze", false), TVoid, span), []), ft.ty, span);
					}
				} else if (mutArrElemTy != null) {
					recordBuiltinIfNeeded("Array");
					makeExpr(EArrayDecl([]), TClass("Array", [mutArrElemTy]), span);
				} else if (isKeysCall) {
					recordBuiltinIfNeeded("Array");
					recordBuiltinIfNeeded("std.EnumRecord");
					var erType = makeExpr(ETypeExpr("std.EnumRecord"), TClass("std.EnumRecord", []), span);
					var targetArg:Null<IrExpr> = null;
					switch (args[0].value) {
						case EIdent(tpName, _) if (activeTypeParams.exists(tpName) || lookupVar(tpName) == null):
							var si = scopes.length - 1;
							while (si >= 0 && targetArg == null) {
								var frame = scopes[si];
								var ni = 0;
								while (ni < frame.names.length) {
									var sv = frame.vars.get(frame.names[ni]);
									if (sv != null && isEnumRecordType(sv.ty)) {
										targetArg = makeExpr(ELocal(sv), sv.ty, span);
										break;
									}
									ni = ni + 1;
								}
								si = si - 1;
							}
						case _:
							targetArg = lowerExpr(args[0].value);
					}
					if (targetArg != null) {
						var keysFn = makeExpr(EField(erType, "keys", true), TFn([{ name: "rec", ty: targetArg.ty, isOptional: false }], TClass("Array", [TString])), span);
						makeExpr(ECall(keysFn, [targetArg]), TClass("Array", [TString]), span);
					} else {
						var casesFn = makeExpr(EField(erType, "cases", true), TFn([], TClass("Array", [TString])), span);
						makeExpr(ECall(casesFn, []), TClass("Array", [TString]), span);
					}
				} else {
					var tyPlusCalleeName:Null<String> = switch (callee) {
						case EIdent(cn, _) if (activeTyPlusFnNames.exists(cn) || tyPlusGenericFns.exists(currentModName + "." + cn)): cn;
						case _: null;
					};
					if (tyPlusCalleeName != null) {
						var tla:Array<IrExpr> = [];
						var tli = 0;
						while (tli < args.length) {
							tla.push(lowerExpr(args[tli].value));
							tli = tli + 1;
						}
						var resolvedSpecName:Null<String> = activeTyPlusFnNames.get(tyPlusCalleeName);
						if (resolvedSpecName == null) {
							var baseRecFull:Null<String> = null;
							var tpi = 0;
							while (tpi < tla.length && baseRecFull == null) {
								switch (tla[tpi].ty) {
									case TClass("Array", [TClass(elemFull, [])]) | TClass("MutArray", [TClass(elemFull, [])]):
										if (knownRecordFields.exists(elemFull)) {
											baseRecFull = elemFull;
										}
									case TClass(recFull, []):
										if (knownRecordFields.exists(recFull)) {
											baseRecFull = recFull;
										}
									case _:
								}
								tpi = tpi + 1;
							}
							if (baseRecFull != null) {
								resolvedSpecName = ensureTyPlusFnConcrete(tyPlusCalleeName, baseRecFull);
							}
						}
						if (resolvedSpecName != null) {
							var specFnTy = knownFnTypes.get(currentModName + "." + resolvedSpecName);
							var specRetTy:IrType = specFnTy != null ? switch (specFnTy) {
								case TFn(_, r): r;
								case _: TVoid;
							} : TVoid;
							var specTopName = capClassName(currentModName);
							var specTopFull = fullTypeName(currentModName, specTopName);
							var specCallee = makeExpr(
								EField(makeExpr(ETypeExpr(specTopFull), TClass(specTopFull, []), span), resolvedSpecName, true),
								specFnTy != null ? specFnTy : TVoid,
								span
							);
							return makeExpr(ECall(specCallee, tla), specRetTy, span);
						}
					}
					var lc = lowerExpr(callee);
					var expectedClosureArg0:Null<Array<IrType>> = switch (lc.kind) {
						case EField(recv, "mapErr", false):
							switch (recv.ty) {
								case TEnum(_, [_, errTy]): [errTy];
								case _: null;
							}
						case EField(recv, "find" | "map" | "filter" | "forEach" | "any" | "all", false):
							switch (recv.ty) {
								case TClass("Array", [elemTy]) | TClass("MutArray", [elemTy]): [elemTy];
								case _: null;
							}
						case EField(recv, "mapWithIndex", false):
							switch (recv.ty) {
								case TClass("Array", [elemTy]) | TClass("MutArray", [elemTy]): [elemTy, TInt(32)];
								case _: null;
							}
						case EField(recv, "sortBy", false):
							switch (recv.ty) {
								case TClass("Array", [elemTy]) | TClass("MutArray", [elemTy]): [elemTy, elemTy];
								case _: null;
							}
						case _: null;
					};
					var la:Array<IrExpr> = [];
					var i = 0;
					while (i < args.length) {
						var arg = args[i];
						var ae = if (i == 0 && expectedClosureArg0 != null) {
							switch (arg.value) {
								case EClosure(params, retTy, false, body, cSpan):
									lowerClosure(params, retTy, body, cSpan, expectedClosureArg0);
								case _:
									lowerExpr(arg.value);
							}
						} else {
							lowerExpr(arg.value);
						};
						if (arg.isInout) {
							ae = {
								kind: ae.kind,
								ty: ae.ty,
								span: ae.span,
								floatRole: ae.floatRole,
								useMode: UMMutBorrow
							};
						}
						la.push(ae);
						i = i + 1;
					}
					var callRetTy:IrType = switch (lc.ty) {
						case TFn(_, r): r;
						case TEnum(enFull, enArgs): TEnum(enFull, enArgs);
						case _: TVoid;
					};
					// Refine Result<T, E> returned by Option.okOr(err) and Result.mapErr(f)
					switch (lc.kind) {
						case EField(_, "okOr", false) if (la.length == 1):
							switch (callRetTy) {
								case TEnum(rName, [okTy, TVoid | TParam(_)]):
									callRetTy = TEnum(rName, [okTy, la[0].ty]);
									lc = makeExpr(lc.kind, TFn([{ name: "err", ty: la[0].ty, isOptional: false }], callRetTy), span);
								case _:
							}
						case EField(recv, "mapErr", false) if (la.length == 1):
							switch (callRetTy) {
								case TEnum(rName, [okTy, TVoid | TParam(_)]):
									var inErrTy:IrType = switch (recv.ty) {
										case TEnum(_, [_, recvErrTy]): recvErrTy;
										case _: TParam({ name: "E", constraints: [] });
									};
									var newErrTy:IrType = switch (la[0].ty) {
										case TFn(_, r): r;
										case TEnum(enFull, enArgs): TEnum(enFull, enArgs);
										case _: TVoid;
									};
									if (!isVoidType(newErrTy)) {
										callRetTy = TEnum(rName, [okTy, newErrTy]);
										lc = makeExpr(lc.kind, TFn([{ name: "f", ty: TFn([{ name: "e", ty: inErrTy, isOptional: false }], newErrTy), isOptional: false }], callRetTy), span);
									}
								case _:
							}
						case EField(recv, "map" | "mapWithIndex", false) if (la.length == 1):
							switch (recv.ty) {
								case TClass("Array", _) | TClass("MutArray", _):
									var mappedTy:IrType = switch (la[0].ty) {
										case TFn(_, r): r;
										case _: TVoid;
									};
									if (!isVoidType(mappedTy) && (isVoidType(callRetTy) || switch (callRetTy) { case TClass("Array", [t]): isVoidType(t); case _: false; })) {
										callRetTy = TClass("Array", [mappedTy]);
									}
								case _:
							}
						case EField(recv, "filter" | "sortBy", false) if (la.length == 1):
							switch (recv.ty) {
								case TClass("Array", _) | TClass("MutArray", _):
									if (isVoidType(callRetTy)) {
										callRetTy = recv.ty;
									}
								case _:
							}
						case EField(recv, "checkedAdd" | "checkedSub" | "checkedMul" | "checkedDiv" | "checkedMod" | "checkedRem", false) if (la.length == 1):
							switch [recv.kind, recv.ty, la[0].ty] {
								case [EConst(ICInt(_)), TInt(rb), TInt(64)] if (rb < 64):
									var i64Ty:IrType = IrType.TInt(64);
									var promotedRecv = makeExprIr(recv.kind, i64Ty, recv.span);
									var newRetTy:IrType = IrType.TEnum("Result", [i64Ty, IrType.TEnum("std.arith.ArithErr", [])]);
									var newFnTy:IrType = IrType.TFn([{ name: "other", ty: i64Ty, isOptional: false }], newRetTy);
									lc = makeExprIr(EField(promotedRecv, switch (lc.kind) { case EField(_, fn, _): fn; case _: "checkedAdd"; }, false), newFnTy, lc.span);
									callRetTy = newRetTy;
								case _:
							}
						case _:
					}
					var callExpr = makeExpr(ECall(lc, la), callRetTy, span);
					if (typeArgs != null && typeArgs.length > 0) {
						var loweredTypeArgs:Array<IrType> = [];
						var tai = 0;
						while (tai < typeArgs.length) {
							loweredTypeArgs.push(lowerTypeExpr(typeArgs[tai]));
							tai = tai + 1;
						}
						callExpr.typeArgs = loweredTypeArgs;
					}
					callExpr;
				}
			case EUnary(op, operand, span):
				var lo = lowerExpr(operand);
				var uop:IrUnOp = switch (op) {
					case UNeg: UONeg;
					case UNot: UONot;
					case UBitNot: UONegBits;
				};
				makeExpr(EUnOp(uop, false, lo), lo.ty, span);
			case EBinary(op, left, right, span):
				switch (op) {
					case OpPipe:
						var ll = lowerExpr(left);
						switch (right) {
							case ECall(rCallee, _, rArgs, rSpan):
								var rc = lowerExpr(rCallee);
								var callArgs:Array<IrExpr> = [ll];
								var ai = 0;
								while (ai < rArgs.length) {
									callArgs.push(lowerExpr(rArgs[ai].value));
									ai = ai + 1;
								}
								var retTy:IrType = switch (rc.ty) {
									case TFn(_, r): r;
									default: TVoid;
								};
								makeExpr(ECall(rc, callArgs), retTy, rSpan);
							default:
								var rc = lowerExpr(right);
								var retTy:IrType = switch (rc.ty) {
									case TFn(_, r): r;
									default: TVoid;
								};
								makeExpr(ECall(rc, [ll]), retTy, span);
						}
					case OpIs:
						var ll = lowerExpr(left);
						var lr = lowerExpr(right);
						var enFull = resolveEnumFullName(ll.ty);
						if (enFull != null) {
							var ctorName = switch (right) {
								case EIdent(n, _): n;
								case EField(_, n, _): n;
								default: "";
							};
							var idx = resolveEnumCtorIndex(enFull, ctorName);
							if (idx >= 0) {
								var rawIdx = makeExpr(EEnumIndex(ll), TInt(32), span);
								var tagIdx = makeExpr(EMeta({ name: BirMeta.MATCH_VARIANT, params: [enFull, ctorName, Std.string(resolveEnumCtorArity(enFull, ctorName))] }, rawIdx), TInt(32), span);
								makeExpr(EBinOp(BOEq, tagIdx, makeExpr(EConst(ICInt(idx)), TInt(32), span)), TBool, span);
							} else {
								makeExpr(EMeta({ name: BirMeta.IS, params: [ctorName] }, makeExpr(EBlock([ll, lr]), TBool, span)), TBool, span);
							}
						} else {
							makeExpr(EMeta({ name: BirMeta.IS, params: [] }, makeExpr(EBlock([ll, lr]), TBool, span)), TBool, span);
						}
					case OpSpaceship:
						var ll = lowerExpr(left);
						var lr = lowerExpr(right);
						var tmpA = allocVar("__cmp_a_" + Std.string(nextVarId), ll.ty, false, false, span);
						var tmpB = allocVar("__cmp_b_" + Std.string(nextVarId), lr.ty, false, false, span);
						var aRef = makeExpr(ELocal(tmpA), ll.ty, span);
						var bRef = makeExpr(ELocal(tmpB), lr.ty, span);
						var gtIf = makeExpr(
							EIf(
								makeExpr(EBinOp(BOGt, aRef, bRef), TBool, span),
								makeExpr(EConst(ICInt(1)), TInt(32), span),
								makeExpr(EConst(ICInt(0)), TInt(32), span)
							),
							TInt(32),
							span
						);
						var ltIf = makeExpr(
							EIf(
								makeExpr(EBinOp(BOLt, aRef, bRef), TBool, span),
								makeExpr(EConst(ICInt(-1)), TInt(32), span),
								gtIf
							),
							TInt(32),
							span
						);
						makeExpr(EBlock([
							makeExpr(EVar(tmpA, ll), TVoid, span),
							makeExpr(EVar(tmpB, lr), TVoid, span),
							ltIf
						]), TInt(32), span);
					case OpNullCoalesce:
						var ll = lowerExpr(left);
						var lr = lowerExpr(right);
						var nonNullTy:IrType = switch (ll.ty) {
							case TNull(inner): inner;
							default: !isVoidType(lr.ty) ? lr.ty : ll.ty;
						};
						var tmp = allocVar("__coal_" + Std.string(nextVarId), ll.ty, false, false, span);
						var tmpRef = makeExpr(ELocal(tmp), ll.ty, span);
						var cond = makeExpr(EBinOp(BONotEq, tmpRef, makeExpr(EConst(ICNull), ll.ty, span)), TBool, span);
						makeExpr(EBlock([
							makeExpr(EVar(tmp, ll), TVoid, span),
							makeExpr(EIf(cond, makeExpr(ELocal(tmp), nonNullTy, span), lr), nonNullTy, span)
						]), nonNullTy, span);
					default:
						var ll = lowerExpr(left);
						var lr = lowerExpr(right);
						var bop = lowerBinOp(op);
						if (op == OpShr && isUnsignedIrExpr(ll)) {
							bop = BOUShr;
						}
						if (bop == null) {
							addError(LSLoweringError, "unsupported binary operator in sync lowering", span);
							makeExpr(EConst(ICNull), TVoid, span);
						} else {
							var resTy:IrType = switch (op) {
								case OpEq, OpNotEq, OpLt, OpLtEq, OpGt, OpGtEq, OpAnd, OpOr: TBool;
								default: !isVoidType(ll.ty) ? ll.ty : lr.ty;
							};
							var llIsParam = switch (ll.ty) { case TParam(_): true; case _: false; };
							var lrIsParam = switch (lr.ty) { case TParam(_): true; case _: false; };
							var isRelOnTp = (op == OpLt || op == OpLtEq || op == OpGt || op == OpGtEq) && (llIsParam || lrIsParam);
							var opMethodName:Null<String> = switch (op) {
								case OpAdd: "add";
								case OpSub: "sub";
								case OpMul: "mul";
								case OpDiv: "div";
								case OpMod: "rem";
								case _: null;
							};
							var opEntry:Null<{ implFull:String, methodName:String, retTy:IrType }> = null;
							if (opMethodName != null) {
								switch (ll.ty) {
									case TClass(leftFull, _) if (leftFull != "std.Decimal128" && leftFull != "String"):
										opEntry = primImplMethods.get(leftFull + "." + opMethodName);
										if (opEntry == null) {
											opEntry = primImplMethods.get(shortNameOfModule(leftFull) + "." + opMethodName);
										}
									case _:
								}
							}
							var binExpr = if (opEntry != null) {
								makeExpr(
									ECall(
										makeExpr(EField(makeExpr(ETypeExpr(opEntry.implFull), TClass(opEntry.implFull, []), span), opEntry.methodName, true), TVoid, span),
										[ll, lr]
									),
									opEntry.retTy,
									span
								);
							} else if (isRelOnTp) {
								recordBuiltinIfNeeded("std.EnumRecord");
								var cmpCall = makeExpr(
									ECall(
										makeExpr(EField(makeExpr(ETypeExpr("std.EnumRecord"), TClass("std.EnumRecord", []), span), "compareCell", true), TFn([{ name: "a", ty: ll.ty, isOptional: false }, { name: "b", ty: lr.ty, isOptional: false }], TInt(32)), span),
										[ll, lr]
									),
									TInt(32),
									span
								);
								makeExpr(EBinOp(bop, cmpCall, makeExpr(EConst(ICInt(0)), TInt(32), span)), TBool, span);
							} else if ((op == OpEq || op == OpNotEq) && (switch [ll.ty, lr.ty] { case [TString, TParam(_)]: true; case _: false; })) {
								makeExpr(EBinOp(bop, ll, makeExpr(ECast(lr, TString, CKDowncast), TString, span)), resTy, span);
							} else if ((op == OpEq || op == OpNotEq) && (switch [ll.ty, lr.ty] { case [TParam(_), TString]: true; case _: false; })) {
								makeExpr(EBinOp(bop, makeExpr(ECast(ll, TString, CKDowncast), TString, span), lr), resTy, span);
							} else {
								makeExpr(EBinOp(bop, ll, lr), resTy, span);
							};
							if (TyperEffects.isPanicArithBinOp(op)) {
								makeExpr(EMeta({ name: BirMeta.PANIC_ARITH, params: [] }, binExpr), resTy, span);
							} else {
								binExpr;
							}
						}
				}
			case ETry(operand, span):
				var lo = lowerExpr(operand);
				var target = unwrapTryTarget(lo.ty);
				var tmp = allocVar("__try_" + Std.string(nextVarId), lo.ty, false, false, span);
				var tmpRef = makeExpr(ELocal(tmp), lo.ty, span);
				var errCond = makeExpr(
					EBinOp(BOEq, makeExpr(EEnumIndex(tmpRef), TInt(32), span), makeExpr(EConst(ICInt(target.errIndex)), TInt(32), span)),
					TBool,
					span
				);
				var errSeq:Array<IrExpr> = collectDefersDownTo(0);
				if (target.isOption) {
					var noneVal = makeExpr(
						EField(makeExpr(ETypeExpr(target.enumFull), TEnum(target.enumFull, []), span), "None", true),
						currentFnRetTy,
						span
					);
					errSeq.push(makeExpr(EReturn(noneVal), TVoid, span));
				} else {
					var errTy:IrType = switch (lo.ty) {
						case TEnum(_, args) | TClass(_, args) if (args.length >= 2): args[1];
						case _: TString;
					};
					var errPayload = makeExpr(
						EMeta(
							{ name: BirMeta.MATCH_VARIANT_PARAM, params: [target.enumFull, "Err", "0"] },
							makeExpr(EEnumParameter(tmpRef, target.enumFull, "Err", 0), errTy, span)
						),
						errTy,
						span
					);
					var fnErrTy:Null<IrType> = switch (currentFnRetTy) {
						case TEnum(_, args) | TClass(_, args) if (args.length >= 2): args[1];
						case _: null;
					};
					var finalErrPayload = errPayload;
					var finalErrTy = errTy;
					if (fnErrTy != null) {
						var srcErrFq = resolveEnumFullName(errTy);
						var dstErrFq = resolveEnumFullName(fnErrTy);
						var srcErrShort:Null<String> = srcErrFq != null ? shortNameOfModule(srcErrFq) : switch (errTy) { case TClass(fn, _): shortNameOfModule(fn); case TString: "String"; case _: null; };
						if (dstErrFq != null && dstErrFq != srcErrFq && srcErrShort != null) {
							var dstEn = knownEnumDecls.get(dstErrFq);
							if (dstEn != null) {
								var di = 0;
								while (di < dstEn.variants.length) {
									var dv = dstEn.variants[di];
									var dvArgTy:Null<IrType> = switch (dv.payload) {
										case PVTuple(types) if (types.length == 1): lowerTypeExpr(types[0]);
										case PVNamed(fields) if (fields.length == 1): lowerTypeExpr(fields[0].ty);
										case _: null;
									};
									if (dvArgTy != null) {
										var dvArgShort = switch (dvArgTy) {
											case TEnum(fn, _) | TClass(fn, _): shortNameOfModule(fn);
											case TString: "String";
											case _: null;
										};
										if (dvArgShort == srcErrShort) {
											finalErrPayload = makeExpr(
												ECall(
													makeExpr(EField(makeExpr(ETypeExpr(dstErrFq), fnErrTy, span), dv.name, true), TFn([{ name: "_0", ty: errTy, isOptional: false }], fnErrTy), span),
													[errPayload]
												),
												fnErrTy,
												span
											);
											finalErrTy = fnErrTy;
											break;
										}
									}
									di = di + 1;
								}
							}
						}
					}
					var rewrappedErr = makeExpr(
						ECall(
							makeExpr(EField(makeExpr(ETypeExpr(target.enumFull), TEnum(target.enumFull, []), span), "Err", true), TFn([{ name: "e", ty: finalErrTy, isOptional: false }], currentFnRetTy), span),
							[finalErrPayload]
						),
						currentFnRetTy,
						span
					);
					errSeq.push(makeExpr(EReturn(rewrappedErr), TVoid, span));
				}
				var okVal = makeExpr(EEnumParameter(tmpRef, target.enumFull, target.okCtor, 0), target.okTy, span);
				makeExpr(EBlock([
					makeExpr(EVar(tmp, lo), TVoid, span),
					makeExpr(EMeta({ name: BirMeta.PROPAGATE, params: [target.enumFull] }, makeExpr(EIf(errCond, makeExpr(EBlock(errSeq), TVoid, span), okVal), target.okTy, span)), target.okTy, span)
				]), target.okTy, span);
			case EBlock(stmts, tail, span):
				if (stmts.length == 0 && tail == null) {
					return makeExpr(EConst(ICNull), TVoid, span);
				}
				pushScope();
				var out:Array<IrExpr> = [];
				var i = 0;
				while (i < stmts.length) {
					var loweredSt = lowerStmt(stmts[i]);
					var hoistedSt = hoistPropagateExpr(loweredSt, out);
					out.push(hoistedSt);
					i = i + 1;
				}
				var tailExpr:Null<IrExpr> = null;
				var tailTy:IrType = TVoid;
				if (tail != null) {
					var loweredTail = lowerExpr(tail);
					tailExpr = hoistPropagateExpr(loweredTail, out);
					tailTy = tailExpr.ty;
				}
				var ds = popScopeDefers();
				if (tailExpr != null) {
					if (ds.length > 0 && !isVoidType(tailTy)) {
						var blkTmp = allocVar("__blk_ret_" + Std.string(nextVarId), tailTy, false, false, span);
						out.push(makeExpr(EVar(blkTmp, tailExpr), TVoid, span));
						var di = 0;
						while (di < ds.length) {
							out.push(ds[di]);
							di = di + 1;
						}
						out.push(makeExpr(ELocal(blkTmp), tailTy, span));
					} else {
						out.push(tailExpr);
						var di = 0;
						while (di < ds.length) {
							out.push(ds[di]);
							di = di + 1;
						}
					}
				} else if (ds.length > 0 && out.length > 0 && !isVoidType(out[out.length - 1].ty)) {
					var lastIdx = out.length - 1;
					var lastExpr = out[lastIdx];
					tailTy = lastExpr.ty;
					var blkTmp = allocVar("__blk_ret_" + Std.string(nextVarId), tailTy, false, false, span);
					out[lastIdx] = makeExpr(EVar(blkTmp, lastExpr), TVoid, span);
					var di = 0;
					while (di < ds.length) {
						out.push(ds[di]);
						di = di + 1;
					}
					out.push(makeExpr(ELocal(blkTmp), tailTy, span));
				} else {
					if (out.length > 0) {
						tailTy = out[out.length - 1].ty;
					}
					var di = 0;
					while (di < ds.length) {
						out.push(ds[di]);
						di = di + 1;
					}
				}
				popScope();
				makeExpr(EBlock(out), tailTy, span);
			case EIf(cond, thenBranch, elseBranch, span):
				var lc = lowerExpr(cond);
				pushScope();
				var tb:Array<IrExpr> = [];
				var thenTy:IrType = TVoid;
				var i = 0;
				while (i < thenBranch.length) {
					var st = lowerStmt(thenBranch[i]);
					if (i == thenBranch.length - 1) {
						thenTy = st.ty;
					}
					tb.push(st);
					i = i + 1;
				}
				var tds = popScopeDefers();
				if (tds.length > 0 && tb.length > 0 && !isVoidType(thenTy)) {
					var lastIdx = tb.length - 1;
					var lastExpr = tb[lastIdx];
					var ifTmp = allocVar("__blk_ret_" + Std.string(nextVarId), thenTy, false, false, span);
					tb[lastIdx] = makeExpr(EVar(ifTmp, lastExpr), TVoid, span);
					var tdi = 0;
					while (tdi < tds.length) {
						tb.push(tds[tdi]);
						tdi = tdi + 1;
					}
					tb.push(makeExpr(ELocal(ifTmp), thenTy, span));
				} else {
					var tdi = 0;
					while (tdi < tds.length) {
						tb.push(tds[tdi]);
						tdi = tdi + 1;
					}
				}
				popScope();
				var eb:Null<IrExpr> = elseBranch != null ? lowerExpr(elseBranch) : null;
				var ifTy = eb != null ? joinIrTypes(thenTy, eb.ty) : thenTy;
				makeExpr(EIf(lc, makeExpr(EBlock(tb), thenTy, span), eb), ifTy, span);
			case EMatch(scrutinee, arms, span):
				var ls = lowerExpr(scrutinee);
				var resultTy:IrType = TVoid;
				var tmpScrut:Null<IrVar> = null;
				var scrutRef:IrExpr = ls;
				var needsScrutTmp = switch (ls.kind) {
					case ELocal(_), ETypeExpr(_): false;
					default: true;
				};
				if (needsScrutTmp) {
					tmpScrut = allocVar("__match_" + Std.string(nextVarId), ls.ty, false, false, span);
					scrutRef = makeExpr(ELocal(tmpScrut), ls.ty, span);
				}
				var loweredArms:Array<{
					pat:Pattern,
					bindings:Array<IrExpr>,
					cond:Null<IrExpr>,
					guardExpr:Null<IrExpr>,
					rawBody:IrExpr,
					span:Span,
					switchVal:Null<IrExpr>,
					isDefault:Bool
				}> = [];
				var canUseSwitch = arms.length > 0;
				var defCount = 0;
				var seenTags = new HashMap<String, Bool>();
				var seenLits = new HashMap<String, Bool>();
				var ai = 0;
				while (ai < arms.length) {
					var arm = arms[ai];
					pushScope();
					var armBindings:Array<IrExpr> = [];
					var patCond = bindPatternIntoScope(arm.pattern, scrutRef, arm.span, armBindings);
					var rawBody = lowerExpr(arm.body);
					resultTy = joinIrTypes(resultTy, rawBody.ty);
					var guardExpr:Null<IrExpr> = arm.guard != null ? lowerExpr(arm.guard) : null;
					popScope();
					if (armBindings.length > 0) {
						var usedBindings:Array<IrExpr> = [];
						var bi = armBindings.length - 1;
						while (bi >= 0) {
							var bExpr = armBindings[bi];
							var keepBinding = true;
							switch (bExpr.kind) {
								case EVar(bv, init):
									if (init != null && isPureScrutExpr(init)) {
										var isUsed = exprReferencesVar(rawBody, bv.id)
											|| (guardExpr != null && exprReferencesVar(guardExpr, bv.id))
											|| exprListReferencesVar(usedBindings, bv.id);
										if (!isUsed) {
											keepBinding = false;
										}
									}
								case EConst(_) | ELocal(_) | EArray(_, _) | EBinOp(_, _, _) | EUnOp(_, _, _)
									| EField(_, _, _) | ETypeExpr(_) | ECall(_, _) | ENew(_, _, _)
									| EFunction(_) | EBlock(_) | EIf(_, _, _) | ERangeFor(_, _, _, _)
									| EWhile(_, _, _) | ESwitch(_, _, _, _) | ETry(_, _) | EReturn(_)
									| EBreak | EContinue | EThrow(_) | ECast(_, _, _) | EArrayDecl(_)
									| EObjectDecl(_, _) | EMeta(_, _) | EEnumIndex(_)
									| EEnumParameter(_, _, _, _):
							}
							if (keepBinding) {
								usedBindings.unshift(bExpr);
							}
							bi = bi - 1;
						}
						armBindings = usedBindings;
					}
					if (guardExpr != null) {
						canUseSwitch = false;
					}
					var switchVal:Null<IrExpr> = null;
					var isDefault = false;
					switch (arm.pattern) {
						case PWildcard(_):
							isDefault = true;
							defCount = defCount + 1;
							if (patCond != null && ai == arms.length - 1) {
								patCond = null;
							}
							if (defCount > 1 || patCond != null) {
								canUseSwitch = false;
							}
						case PIdent(name, _):
							var constInit = knownConstInits.get(currentModName + "." + name);
							if (constInit != null) {
								var lv = lowerExpr(constInit);
								switchVal = lv;
								var lk = litSwitchKey(lv);
								if (lk == null || seenLits.exists(lk)) {
									canUseSwitch = false;
								} else {
									seenLits.set(lk, true);
								}
							} else {
								isDefault = true;
								defCount = defCount + 1;
								if (patCond != null && ai == arms.length - 1) {
									patCond = null;
								}
								if (defCount > 1 || patCond != null) {
									canUseSwitch = false;
								}
							}
						case PLit(lit, _):
							var lv = lowerExpr(lit);
							switchVal = lv;
							var lk = litSwitchKey(lv);
							if (lk == null || seenLits.exists(lk)) {
								canUseSwitch = false;
							} else {
								seenLits.set(lk, true);
							}
						case PVariant(path, posPats, namedPats, _):
							var tagName = path.length > 0 ? path[path.length - 1] : "";
							switchVal = makeExpr(EConst(ICString(tagName)), TString, arm.span);
							var scrutEnSw = resolveEnumFullName(scrutRef.ty);
							var hadTag = seenTags.exists(tagName);
							seenTags.set(tagName, true);
							if (hadTag || hasNestedPatternCond(posPats, namedPats)) {
								canUseSwitch = false;
							} else if (builtinEnumHasMultiArgCtor(scrutEnSw)) {
								canUseSwitch = false;
							}
						case PTuple(_, _), PRecord(_, _, _, _), POr(_, _, _):
							canUseSwitch = false;
					}
					loweredArms.push({
						pat: arm.pattern,
						bindings: armBindings,
						cond: patCond,
						guardExpr: guardExpr,
						rawBody: rawBody,
						span: arm.span,
						switchVal: switchVal,
						isDefault: isDefault
					});
					ai = ai + 1;
				}
				var matchExpr:IrExpr = if (loweredArms.length == 0) {
					makeExpr(EBlock([ls]), resultTy, span);
				} else if (canUseSwitch) {
					var cases:Array<IrSwitchCase> = [];
					var defBody:Null<IrExpr> = null;
					var si = 0;
					while (si < loweredArms.length) {
						var la = loweredArms[si];
						var bodyExpr:IrExpr = if (la.bindings.length > 0) {
							var seq:Array<IrExpr> = [];
							var bi = 0;
							while (bi < la.bindings.length) {
								seq.push(la.bindings[bi]);
								bi = bi + 1;
							}
							seq.push(la.rawBody);
							makeExpr(EBlock(seq), la.rawBody.ty, la.span);
						} else {
							la.rawBody;
						};
						if (la.isDefault) {
							defBody = bodyExpr;
						} else if (la.switchVal != null) {
							cases.push({
								values: [la.switchVal],
								body: bodyExpr,
								span: toIrSpan(la.span)
							});
						}
						si = si + 1;
					}
					if (cases.length == 0 && defBody != null) {
						defBody;
					} else {
						var isEx = defBody != null;
						if (!isEx) {
							var scrutEn = resolveEnumFullName(scrutRef.ty);
							isEx = isEnumExhaustive(scrutEn, seenTags);
						}
						makeExpr(ESwitch(scrutRef, cases, defBody, isEx), resultTy, span);
					}
				} else {
					var chain:Null<IrExpr> = null;
					var ri = loweredArms.length - 1;
					while (ri >= 0) {
						var la = loweredArms[ri];
						if (la.cond != null && la.guardExpr != null && chain != null) {
							var matchedVar = allocVar("__match_ok_" + Std.string(nextVarId), TBool, true, false, la.span);
							var matchedRef = makeExpr(ELocal(matchedVar), TBool, la.span);
							var setMatched = makeExpr(EBinOp(BOAssign, matchedRef, makeExpr(EConst(ICBool(true)), TBool, la.span)), TVoid, la.span);
							var isVoidRes = isVoidType(resultTy);
							if (isVoidRes) {
								var guardThen = makeExpr(EBlock([setMatched, la.rawBody]), TVoid, la.span);
								var guardIf = makeExpr(EIf(la.guardExpr, guardThen, null), TVoid, la.span);
								var condSeq:Array<IrExpr> = [];
								var bi = 0;
								while (bi < la.bindings.length) {
									condSeq.push(la.bindings[bi]);
									bi = bi + 1;
								}
								condSeq.push(guardIf);
								var condIf = makeExpr(EIf(la.cond, makeExpr(EBlock(condSeq), TVoid, la.span), null), TVoid, la.span);
								var fallIf = makeExpr(EIf(makeExpr(EUnOp(UONot, false, matchedRef), TBool, la.span), chain, null), TVoid, la.span);
								chain = makeExpr(EBlock([
									makeExpr(EVar(matchedVar, makeExpr(EConst(ICBool(false)), TBool, la.span)), TVoid, la.span),
									condIf,
									fallIf
								]), resultTy, la.span);
							} else {
								var resVar = allocVar("__match_res_" + Std.string(nextVarId), resultTy, true, false, la.span);
								var resRef = makeExpr(ELocal(resVar), resultTy, la.span);
								var assignRes = makeExpr(EBinOp(BOAssign, resRef, la.rawBody), TVoid, la.span);
								var guardThen = makeExpr(EBlock([setMatched, assignRes]), TVoid, la.span);
								var guardIf = makeExpr(EIf(la.guardExpr, guardThen, null), TVoid, la.span);
								var condSeq:Array<IrExpr> = [];
								var bi = 0;
								while (bi < la.bindings.length) {
									condSeq.push(la.bindings[bi]);
									bi = bi + 1;
								}
								condSeq.push(guardIf);
								var condIf = makeExpr(EIf(la.cond, makeExpr(EBlock(condSeq), TVoid, la.span), null), TVoid, la.span);
								var fallAssign = makeExpr(EBinOp(BOAssign, resRef, chain), TVoid, la.span);
								var fallIf = makeExpr(EIf(makeExpr(EUnOp(UONot, false, matchedRef), TBool, la.span), fallAssign, null), TVoid, la.span);
								chain = makeExpr(EBlock([
									makeExpr(EVar(matchedVar, makeExpr(EConst(ICBool(false)), TBool, la.span)), TVoid, la.span),
									makeExpr(EVar(resVar, null), TVoid, la.span),
									condIf,
									fallIf,
									resRef
								]), resultTy, la.span);
							}
						} else {
							var innerExpr:IrExpr = if (la.guardExpr != null) {
								makeExpr(EIf(la.guardExpr, la.rawBody, chain), resultTy, la.span);
							} else {
								la.rawBody;
							};
							var withBindings:IrExpr = if (la.bindings.length > 0) {
								var seq:Array<IrExpr> = [];
								var bi = 0;
								while (bi < la.bindings.length) {
									seq.push(la.bindings[bi]);
									bi = bi + 1;
								}
								seq.push(innerExpr);
								makeExpr(EBlock(seq), resultTy, la.span);
							} else {
								innerExpr;
							};
							var scrutEnChain = resolveEnumFullName(scrutRef.ty);
							var isExhaustiveChain = isEnumExhaustive(scrutEnChain, seenTags);
							chain = if (la.cond != null && !(chain == null && isExhaustiveChain)) {
								makeExpr(EIf(la.cond, withBindings, chain), resultTy, la.span);
							} else {
								withBindings;
							};
						}
						ri = ri - 1;
					}
					chain != null ? chain : makeExpr(EBlock([ls]), resultTy, span);
				};
				if (tmpScrut != null) {
					var scrutUsed = exprReferencesVar(matchExpr, tmpScrut.id);
					if (!scrutUsed) {
						if (isPureScrutExpr(ls)) {
							matchExpr;
						} else {
							makeExpr(EBlock([ls, matchExpr]), resultTy, span);
						}
					} else {
						makeExpr(EBlock([makeExpr(EVar(tmpScrut, ls), TVoid, span), matchExpr]), resultTy, span);
					}
				} else {
					matchExpr;
				}
			case ERecordInit(path, fields, span):
				if ((path == null || path.length == 0) && fields.length == 0) {
					return makeExpr(EConst(ICNull), TVoid, span);
				}
				var objFields:Array<IrObjectField> = [];
				var anonFields:Array<IrAnonField> = [];
				var explicitNames = new HashMap<String, Bool>();
				var fi = 0;
				while (fi < fields.length) {
					if (fields[fi].name != "..") {
						explicitNames.set(fields[fi].name, true);
					}
					fi = fi + 1;
				}
				fi = 0;
				var outIdx = 0;
				while (fi < fields.length) {
					var f = fields[fi];
					if (f.name == "..") {
						var baseExpr = lowerExpr(f.value);
						var baseFields:Array<String> = [];
						var seenBf = new HashMap<String, Bool>();
						collectRecordFieldNames(baseExpr.ty, baseFields, seenBf);
						var targetFields:Array<String> = [];
						if (path != null && path.length > 0) {
							var fqTarget = path.join(".");
							var aliasTargetOverride = activeTyPlusAliasNames.get(fqTarget);
							var resolvedTarget = aliasTargetOverride != null ? aliasTargetOverride : knownTypeNames.get(fqTarget);
							var tKey = resolvedTarget != null ? resolvedTarget : fqTarget;
							var tSeen = new HashMap<String, Bool>();
							collectRecordFieldNames(TClass(tKey, []), targetFields, tSeen);
						}
						var copyNames = targetFields.length > 0 ? targetFields : baseFields;
						var bi = 0;
						while (bi < copyNames.length) {
							var fn = copyNames[bi];
							if (!explicitNames.exists(fn)) {
								var ft = resolveFieldType(baseExpr.ty, fn);
								objFields.push({
									name: fn,
									expr: makeExpr(EField(baseExpr, fn, false), ft, f.span),
									span: toIrSpan(f.span)
								});
								anonFields.push({
									name: fn,
									ty: ft,
									isOptional: false,
									isFinal: true,
									declOrder: outIdx,
									originTag: path != null ? RONamed : ROAnonymous
								});
								outIdx = outIdx + 1;
							}
							bi = bi + 1;
						}
						fi = fi + 1;
						continue;
					}
					var fv = switch (f.value) {
						case ECall(EField(EIdent("MutMap", _), "new", _), _, mArgs, mSpan) if (mArgs.length == 0 && path != null && path.length > 0):
							var mFq = path.join(".");
							var mRes = knownTypeNames.get(mFq);
							var mKey = mRes != null ? mRes : mFq;
							var mFields = knownRecordFields.get(mKey);
							var mExpect = mFields != null ? mFields.get(f.name) : null;
							switch (mExpect) {
								case TClass("Map", mParams) | TClass("MutMap", mParams) if (mParams.length >= 2):
									recordBuiltinIfNeeded("Map");
									makeExpr(ENew("Map", [mParams[0], mParams[1]], []), TClass("Map", [mParams[0], mParams[1]]), mSpan);
								case _:
									lowerExpr(f.value);
							}
						case _:
							lowerExpr(f.value);
					};
					objFields.push({
						name: f.name,
						expr: fv,
						span: toIrSpan(f.span)
					});
					anonFields.push({
						name: f.name,
						ty: fv.ty,
						isOptional: false,
						isFinal: true,
						declOrder: outIdx,
						originTag: path != null ? RONamed : ROAnonymous
					});
					outIdx = outIdx + 1;
					fi = fi + 1;
				}
				var tid = nextAnonId;
				nextAnonId = nextAnonId + 1;
				var ty:IrType = if (path != null && path.length > 0) {
					var fq = path.join(".");
					var aliasOverride = activeTyPlusAliasNames.get(fq);
					var resolved = aliasOverride != null ? aliasOverride : knownTypeNames.get(fq);
					var rFull = resolved != null ? resolved : fq;
					var tps = knownRecordTypeParams.get(rFull);
					var targs:Array<IrType> = [];
					if (tps != null && tps.length > 0) {
						var rFields = knownRecordFields.get(rFull);
						var tpi = 0;
						while (tpi < tps.length) {
							var tpName = tps[tpi].name;
							var inferred:Null<IrType> = null;
							// Match directly from field values whose declared field type is `TParam(tpName)`.
							if (rFields != null) {
								var ofi = 0;
								while (ofi < objFields.length && inferred == null) {
									var of = objFields[ofi];
									var declFty = rFields.get(of.name);
									if (declFty != null) {
										switch (declFty) {
											case TParam(info) if (info.name == tpName):
												inferred = of.expr.ty;
											case _:
										}
									}
									ofi = ofi + 1;
								}
							}
							// Match `Array<X>` local/param in current scope for generic record type param `R`.
							if (inferred == null && (tpName == "R" || tpName == "T")) {
								var si = scopes.length - 1;
								while (si >= 0 && inferred == null) {
									var sc = scopes[si];
									var ni = 0;
									while (ni < sc.names.length && inferred == null) {
										var sv = sc.vars.get(sc.names[ni]);
										if (sv != null) {
											switch (sv.ty) {
												case TClass("Array", [elemTy]) if (!isVoidType(elemTy)):
													inferred = elemTy;
												case _:
											}
										}
										ni = ni + 1;
									}
									si = si - 1;
								}
							}
							if (inferred == null && activeTypeParams.exists(tpName)) {
								var tpInfo = activeTypeParams.get(tpName);
								if (tpInfo != null) {
									inferred = TParam(tpInfo);
								}
							}
							if (inferred == null) recordBuiltinIfNeeded("Union");
							targs.push(inferred != null ? inferred : TClass("Union", []));
							tpi = tpi + 1;
						}
						// Adapt contravariant function fields (e.g. `format: fn(Cell) -> String` given `fn(Tier) -> String`).
						if (rFields != null) {
							var ofi2 = 0;
							while (ofi2 < objFields.length) {
								var of2 = objFields[ofi2];
								var declFty2 = rFields.get(of2.name);
								if (declFty2 != null) {
									switch [declFty2, of2.expr.ty] {
										case [TFn([dArg], dRet), TFn([vArg], vRet)] if (dArg != vArg):
											var pVar = allocVar("__ov_arg_" + Std.string(nextVarId), dArg.ty, false, false, span);
											var castArg = makeExpr(ECast(makeExpr(ELocal(pVar), dArg.ty, span), vArg.ty, CKDowncast), vArg.ty, span);
											var bodyCall = makeExpr(ECall(of2.expr, [castArg]), vRet, span);
											var wrapFn = makeExpr(
												EFunction({
													args: [pVar],
													retTy: dRet,
													body: makeExpr(EReturn(bodyCall), TVoid, span),
													span: toIrSpan(span),
													resultEscape: REValueResult
												}),
												TFn([dArg], dRet),
												span
											);
											objFields[ofi2] = {
												name: of2.name,
												expr: wrapFn,
												span: of2.span
											};
										case _:
									}
								}
								ofi2 = ofi2 + 1;
							}
						}
					}
					TClass(rFull, targs);
				} else {
					TAnon(tid, anonFields);
				};
				switch (ty) {
					case TClass(cFull, cTargs) if (knownClassFieldOrder.exists(cFull)):
						var forder = knownClassFieldOrder.get(cFull);
						var byName = new HashMap<String, IrExpr>();
						var oki = 0;
						while (oki < objFields.length) {
							byName.set(objFields[oki].name, objFields[oki].expr);
							oki = oki + 1;
						}
						var ctorArgs:Array<IrExpr> = [];
						var coi = 0;
						var allPresent = true;
						while (coi < forder.length) {
							var fe = byName.get(forder[coi]);
							if (fe == null) {
								allPresent = false;
							} else {
								ctorArgs.push(fe);
							}
							coi = coi + 1;
						}
						if (allPresent) {
							return makeExpr(ENew(cFull, cTargs, ctorArgs), ty, span);
						}
					case _:
				}
				makeExpr(EObjectDecl(tid, objFields), ty, span);
			case EArray(items, span):
				var els:Array<IrExpr> = [];
				var elemTy:IrType = TVoid;
				var i = 0;
				while (i < items.length) {
					var le = lowerExpr(items[i]);
					elemTy = joinIrTypes(elemTy, le.ty);
					els.push(le);
					i = i + 1;
				}
				recordBuiltinIfNeeded("Array");
				makeExpr(EArrayDecl(els), TClass("Array", !isVoidType(elemTy) ? [elemTy] : []), span);
			case ETuple(items, span):
				var els:Array<IrExpr> = [];
				var itemTys:Array<IrType> = [];
				var i = 0;
				while (i < items.length) {
					var le = lowerExpr(items[i]);
					els.push(le);
					itemTys.push(le.ty);
					i = i + 1;
				}
				recordBuiltinIfNeeded("std.Tuple");
				makeExpr(EArrayDecl(els), TClass("std.Tuple", itemTys), span);
			case EMap(entries, span):
				var pairExprs:Array<IrExpr> = [];
				var i = 0;
				while (i < entries.length) {
					var e = entries[i];
					var lk = lowerExpr(e.key);
					var lv = lowerExpr(e.value);
					pairExprs.push(makeExpr(EArrayDecl([lk, lv]), TClass("std.Tuple", [lk.ty, lv.ty]), span));
					i = i + 1;
				}
				recordBuiltinIfNeeded("std.Tuple");
				recordBuiltinIfNeeded("std.Map");
				makeExpr(EMeta({ name: BirMeta.MAP_LITERAL, params: [] }, makeExpr(EArrayDecl(pairExprs), TClass("std.Map", []), span)), TClass("std.Map", []), span);
			case EReturn(val, span):
				lowerReturnWithDefers(val, span);
			case EBreak(_, span):
				lowerBreakWithDefers(span);
			case EContinue(span):
				lowerContinueWithDefers(span);
			case EAs(inner, ty, span):
				var li = lowerExpr(inner);
				var targetTy = lowerTypeExpr(ty);
				var ck:CastKind = switch (targetTy) {
					case TInt(_), TFloat(_): CKNumericConvert;
					default: CKTransparent;
				};
				makeExpr(ECast(li, targetTy, ck), targetTy, span);
		};
	}

	function patternNeedsCond(pat:Pattern):Bool {
		return switch (pat) {
			case PWildcard(_), PIdent(_, _): false;
			case PLit(_, _), PVariant(_, _, _, _), POr(_, _, _): true;
			case PTuple(items, _):
				var i = 0;
				while (i < items.length) {
					if (patternNeedsCond(items[i])) return true;
					i = i + 1;
				}
				false;
			case PRecord(_, fields, _, _):
				var i = 0;
				while (i < fields.length) {
					if (fields[i].pat != null && patternNeedsCond(fields[i].pat)) return true;
					i = i + 1;
				}
				false;
		};
	}

	function hasNestedPatternCond(posPats:Array<Pattern>, namedPats:Array<PatternField>):Bool {
		var i = 0;
		while (i < posPats.length) {
			if (patternNeedsCond(posPats[i])) return true;
			i = i + 1;
		}
		var j = 0;
		while (j < namedPats.length) {
			var np = namedPats[j].pat;
			if (np != null && patternNeedsCond(np)) return true;
			j = j + 1;
		}
		return false;
	}

	function litSwitchKey(e:IrExpr):Null<String> {
		return switch (e.kind) {
			case EConst(ICInt(v)): "i:" + Std.string(v);
			case EConst(ICString(s)): "s:" + s;
			case EConst(ICBool(b)): "b:" + (b ? "1" : "0");
			case EConst(ICFloat(f)): "f:" + f;
			case EConst(ICNull): "n";
			default: null;
		};
	}

	function collectRecordFieldNames(ty:IrType, out:Array<String>, seen:HashMap<String, Bool>):Void {
		switch (ty) {
			case TAnon(_, fields):
				var i = 0;
				while (i < fields.length) {
					var n = fields[i].name;
					if (!seen.exists(n)) {
						seen.set(n, true);
						out.push(n);
					}
					i = i + 1;
				}
			case TClass(fullName, _):
				var fmap = knownRecordFields.get(fullName);
				var fkeys = knownRecordFieldKeys.get(fullName);
				if (fmap != null && fkeys != null) {
					for (k in fkeys) {
						if (!seen.exists(k)) {
							seen.set(k, true);
							out.push(k);
						}
					}
				}
			default:
		}
	}

	function collectRecordFieldEntries(ty:IrType, out:Array<{name:String, ty:IrType}>, seen:HashMap<String, Bool>):Void {
		switch (ty) {
			case TAnon(_, fields):
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					if (!seen.exists(f.name)) {
						seen.set(f.name, true);
						out.push({ name: f.name, ty: f.ty });
					}
					i = i + 1;
				}
			case TClass(fullName, _):
				var fmap = knownRecordFields.get(fullName);
				var fkeys = knownRecordFieldKeys.get(fullName);
				if (fmap != null && fkeys != null) {
					for (k in fkeys) {
						if (!seen.exists(k)) {
							var ft = fmap.get(k);
							seen.set(k, true);
							out.push({ name: k, ty: ft != null ? ft : TVoid });
						}
					}
				}
			default:
		}
	}

	function irTypeCanonicalKey(ty:IrType):String {
		return switch (ty) {
			case TVoid: "V";
			case TBool: "B";
			case TInt(w): "I" + Std.string(w);
			case TFloat(FRValue): "F32";
			case TFloat(_): "F64";
			case TString: "S";
			case TNull(inner): "?" + irTypeCanonicalKey(inner);
			case TClass(name, params):
				var ps:Array<String> = [];
				for (p in params) ps.push(irTypeCanonicalKey(p));
				"C:" + name + "<" + ps.join(",") + ">";
			case TInterface(name, params):
				var ps:Array<String> = [];
				for (p in params) ps.push(irTypeCanonicalKey(p));
				"IF:" + name + "<" + ps.join(",") + ">";
			case TEnum(name, params):
				var ps:Array<String> = [];
				for (p in params) ps.push(irTypeCanonicalKey(p));
				"E:" + name + "<" + ps.join(",") + ">";
			case TAbstract(name, params, underlying):
				var ps:Array<String> = [];
				for (p in params) ps.push(irTypeCanonicalKey(p));
				"A:" + name + "<" + ps.join(",") + ">=" + irTypeCanonicalKey(underlying);
			case TTypedef(_, name, params, _):
				var ps:Array<String> = [];
				for (p in params) ps.push(irTypeCanonicalKey(p));
				"TD:" + name + "<" + ps.join(",") + ">";
			case TAnon(_, fields):
				var sorted = fields.copy();
				var i = 1;
				while (i < sorted.length) {
					var cur = sorted[i];
					var j = i - 1;
					while (j >= 0 && sorted[j].name > cur.name) {
						sorted[j + 1] = sorted[j];
						j = j - 1;
					}
					sorted[j + 1] = cur;
					i = i + 1;
				}
				var fs:Array<String> = [];
				for (f in sorted) fs.push(f.name + ":" + irTypeCanonicalKey(f.ty));
				"R{" + fs.join(",") + "}";
			case TFn(args, ret):
				var ps:Array<String> = [];
				for (a in args) ps.push(irTypeCanonicalKey(a.ty));
				"FN(" + ps.join(",") + ")->" + irTypeCanonicalKey(ret);
			case TParam(info):
				"TP:" + info.name + "#" + Std.string(info.ownerId);
			case TTypeRef(target):
				"TR:" + irTypeCanonicalKey(target);
			case TError:
				"ERR";
		};
	}

	function irTypeToTypeVmKey(ty:IrType):String {
		return switch (ty) {
			case TVoid: "P:Unit";
			case TBool: "P:Bool";
			case TInt(8): "P:Int8";
			case TInt(16): "P:Int16";
			case TInt(64): "P:Int64";
			case TInt(_): "P:Int";
			case TFloat(FRValue): "P:Float32";
			case TFloat(_): "P:Float";
			case TString: "P:String";
			case TAbstract(name, _, _) if (name == "UInt8" || name == "UInt16" || name == "UInt32" || name == "UInt64"):
				"P:" + name;
			case TClass("Union", params):
				var ps:Array<String> = [];
				for (p in params) ps.push(irTypeToTypeVmKey(p));
				"U" + Std.string(ps.length) + "(" + ps.join("|") + ")";
			case TClass(name, params) if (params.length == 0):
				var short = name;
				var dot = name.lastIndexOf(".");
				if (dot >= 0) short = name.substr(dot + 1);
				"N:" + short;
			case TClass(name, params):
				var short = name;
				var dot = name.lastIndexOf(".");
				if (dot >= 0) short = name.substr(dot + 1);
				var ps:Array<String> = [];
				for (p in params) ps.push(irTypeToTypeVmKey(p));
				"N:" + short + "<" + ps.join(",") + ">";
			case TEnum(name, params) if (params.length == 0):
				var short = name;
				var dot = name.lastIndexOf(".");
				if (dot >= 0) short = name.substr(dot + 1);
				"N:" + short;
			case TEnum(name, params):
				var short = name;
				var dot = name.lastIndexOf(".");
				if (dot >= 0) short = name.substr(dot + 1);
				var ps:Array<String> = [];
				for (p in params) ps.push(irTypeToTypeVmKey(p));
				"N:" + short + "<" + ps.join(",") + ">";
			case _:
				TypeVm.valToKey(TVNamed(irTypeCanonicalKey(ty)));
		};
	}

	function collectUnionMembers(ty:IrType, out:Array<IrType>, seen:HashMap<String, Bool>):Void {
		if (isVoidType(ty)) return;
		switch (ty) {
			case TClass("Union", members):
				var i = 0;
				while (i < members.length) {
					collectUnionMembers(members[i], out, seen);
					i = i + 1;
				}
			case _:
				var k = irTypeCanonicalKey(ty);
				if (!seen.exists(k)) {
					seen.set(k, true);
					out.push(ty);
				}
		}
	}

	function buildUnionIrType(members:Array<IrType>):IrType {
		var flat:Array<IrType> = [];
		var seen = new HashMap<String, Bool>();
		var i = 0;
		while (i < members.length) {
			collectUnionMembers(members[i], flat, seen);
			i = i + 1;
		}
		if (flat.length == 0) return TVoid;
		if (flat.length == 1) return flat[0];
		recordBuiltinIfNeeded("Union");
		return TClass("Union", flat);
	}

	function ensureTypeVmCtx():Null<TypeVmContext> {
		if (typeVmCtx != null) {
			if (currentModName.length > 0) {
				TypeVm.setActiveModule(typeVmCtx, currentModName);
			}
			return typeVmCtx;
		}
		if (symbols.moduleOrder.length == 0) {
			return null;
		}
		var firstMod = symbols.modules.get(symbols.moduleOrder[0]);
		if (firstMod == null) {
			return null;
		}
		var ctx = TypeVm.newContext(firstMod.ast, null);
		var mi = 0;
		while (mi < symbols.moduleOrder.length) {
			var mn = symbols.moduleOrder[mi];
			var m = symbols.modules.get(mn);
			if (m != null) {
				TypeVm.registerModule(ctx, m.ast, mn);
			}
			mi = mi + 1;
		}
		if (currentModName.length > 0) {
			TypeVm.setActiveModule(ctx, currentModName);
		}
		typeVmCtx = ctx;
		return ctx;
	}

	function lowerTypeValToIr(val:TypeVal, sp:Span):IrType {
		return switch (val) {
			case TVPrim(name):
				if (name == "Bool") TBool
				else if (name == "Int" || name == "Int32" || name == "Char") TInt(32)
				else if (name == "Int8") TInt(8)
				else if (name == "Int16") TInt(16)
				else if (name == "Int64") TInt(64)
				else if (name == "UInt" || name == "UInt32") { recordBuiltinIfNeeded("UInt32"); TAbstract("UInt32", [], TInt(32)); }
				else if (name == "UInt8") { recordBuiltinIfNeeded("UInt8"); TAbstract("UInt8", [], TInt(8)); }
				else if (name == "UInt16") { recordBuiltinIfNeeded("UInt16"); TAbstract("UInt16", [], TInt(16)); }
				else if (name == "UInt64") { recordBuiltinIfNeeded("UInt64"); TAbstract("UInt64", [], TInt(64)); }
				else if (name == "Float32") TFloat(FRValue)
				else if (name == "Float") TFloat(FRAccumulator)
				else if (name == "Decimal") {
					recordBuiltinIfNeeded("std.Decimal128");
					TClass("std.Decimal128", []);
				} else if (name == "String") TString
				else if (name == "Bytes") {
					recordBuiltinIfNeeded("std.Bytes");
					TClass("std.Bytes", []);
				} else TVoid;
			case TVLitStr(_): TString;
			case TVLitInt(_): TInt(32);
			case TVLitBool(_): TBool;
			case TVNever: TVoid;
			case TVKeyList(_):
				recordBuiltinIfNeeded("Array");
				TClass("Array", [TString]);
			case TVRecord(fields):
				if (fields.length == 0) {
					TVoid;
				} else {
					var af:Array<IrAnonField> = [];
					var i = 0;
					while (i < fields.length) {
						var f = fields[i];
						af.push({
							name: f.name,
							ty: lowerTypeValToIr(f.ty, sp),
							isOptional: false,
							isFinal: true,
							declOrder: f.declOrder,
							originTag: ROAnonymous
						});
						i = i + 1;
					}
					var tid = nextAnonId;
					nextAnonId = nextAnonId + 1;
					TAnon(tid, af);
				}
			case TVFieldTable(_):
				addError(LSLoweringError, "TypeVm field table cannot escape to a runtime type", sp);
				TVoid;
			case TVUnion(members):
				var la:Array<IrType> = [];
				var i = 0;
				while (i < members.length) {
					la.push(lowerTypeValToIr(members[i], sp));
					i = i + 1;
				}
				buildUnionIrType(la);
			case TVTuple(items):
				var la:Array<IrType> = [];
				var i = 0;
				while (i < items.length) {
					la.push(lowerTypeValToIr(items[i], sp));
					i = i + 1;
				}
				recordBuiltinIfNeeded("std.Tuple");
				TClass("std.Tuple", la);
			case TVFn(params, ret, _):
				var fa:Array<IrFnArg> = [];
				var i = 0;
				while (i < params.length) {
					fa.push({
						name: "_" + Std.string(i),
						ty: lowerTypeValToIr(params[i], sp),
						isOptional: false
					});
					i = i + 1;
				}
				TFn(fa, lowerTypeValToIr(ret, sp));
			case TVDyn(iface):
				switch (lowerTypeValToIr(iface, sp)) {
					case TInterface(n, ps): TInterface(n, ps);
					case TClass(n, ps): TInterface(n, ps);
					case _:
						addError(LSLoweringError, "TypeVm dyn target must resolve to an interface", sp);
						TVoid;
				}
			case TVNamed(name):
				var resolved = knownTypeNames.get(name);
				var full = resolved != null ? resolved : name;
				if (knownEnumNames.exists(full)) {
					recordBuiltinIfNeeded(full);
					TEnum(full, []);
				} else if (knownInterfaceNames.exists(full)) {
					recordInterfaceIfNeeded(full);
					TInterface(full, []);
				} else if (knownRecordFields.exists(full) || knownTypeNames.exists(name)) {
					recordBuiltinIfNeeded(full);
					TClass(full, []);
				} else {
					addError(LSLoweringError, "TypeVm evaluated unknown type: " + name, sp);
					TVoid;
				}
		};
	}

	function typeExprHasActiveParam(te:TypeExpr):Bool {
		return switch (te) {
			case TyUnit(_), TySelf(_), TyLiteral(_, _): false;
			case TyNamed(path, args, _):
				if (path.length == 1 && args.length == 0 && activeTypeParams.exists(path[0])) {
					return true;
				}
				var i = 0;
				while (i < args.length) {
					if (typeExprHasActiveParam(args[i])) return true;
					i = i + 1;
				}
				false;
			case TyFn(params, ret, _, _):
				var i = 0;
				while (i < params.length) {
					if (typeExprHasActiveParam(params[i])) return true;
					i = i + 1;
				}
				typeExprHasActiveParam(ret);
			case TyTuple(items, _) | TyArrayLit(items, _):
				var i = 0;
				while (i < items.length) {
					if (typeExprHasActiveParam(items[i])) return true;
					i = i + 1;
				}
				false;
			case TyDyn(iface, _): typeExprHasActiveParam(iface);
			case TyRecord(fields, _):
				var i = 0;
				while (i < fields.length) {
					if (typeExprHasActiveParam(fields[i].ty)) return true;
					i = i + 1;
				}
				false;
			case TyInout(inner, _): typeExprHasActiveParam(inner);
			case TyUnion(left, right, _) | TyPlus(left, right, _):
				typeExprHasActiveParam(left) || typeExprHasActiveParam(right);
			case TyMinus(left, _, _): typeExprHasActiveParam(left);
			case TyCall(_, args, _):
				var i = 0;
				while (i < args.length) {
					if (typeExprHasActiveParam(args[i])) return true;
					i = i + 1;
				}
				false;
			case TyIf(_, thenTy, elseTy, _):
				typeExprHasActiveParam(thenTy) || (elseTy != null && typeExprHasActiveParam(elseTy));
			case TyMatch(scrut, arms, _):
				if (typeExprHasActiveParam(scrut)) return true;
				var i = 0;
				while (i < arms.length) {
					if (typeExprHasActiveParam(arms[i].body)) return true;
					i = i + 1;
				}
				false;
		};
	}

	function resolveCanonicalSynRecord(entries:Array<{name:String, ty:IrType}>):Null<String> {
		var sorted = entries.copy();
		var i = 1;
		while (i < sorted.length) {
			var cur = sorted[i];
			var j = i - 1;
			while (j >= 0 && sorted[j].name > cur.name) {
				sorted[j + 1] = sorted[j];
				j = j - 1;
			}
			sorted[j + 1] = cur;
			i = i + 1;
		}
		var vmEntries:Array<{name:String, typeKey:String}> = [];
		var vi = 0;
		while (vi < sorted.length) {
			vmEntries.push({ name: sorted[vi].name, typeKey: irTypeToTypeVmKey(sorted[vi].ty) });
			vi = vi + 1;
		}
		var directCanon = TypeVm.canonicalSynRecordName(vmEntries, false, "");
		if (typed.originByCanonical.exists(directCanon)) {
			return directCanon;
		}
		var oi = 0;
		while (oi < typed.originCanonicalOrder.length) {
			var canon = typed.originCanonicalOrder[oi];
			if (canon.length == 26 && canon.substr(0, 10) == "SynRecord_" && typed.originByCanonical.exists(canon)) {
				var fmap = knownRecordFields.get(canon);
				var fkeys = knownRecordFieldKeys.get(canon);
				if (fmap != null && fkeys != null) {
					var cFields:Array<String> = fkeys.copy();
					if (cFields.length == sorted.length) {
						var fi = 1;
						while (fi < cFields.length) {
							var fc = cFields[fi];
							var fj = fi - 1;
							while (fj >= 0 && cFields[fj] > fc) {
								cFields[fj + 1] = cFields[fj];
								fj = fj - 1;
							}
							cFields[fj + 1] = fc;
							fi = fi + 1;
						}
						var same = true;
						var ci = 0;
						while (ci < sorted.length) {
							if (cFields[ci] != sorted[ci].name) {
								same = false;
								break;
							}
							var candTy = fmap.get(cFields[ci]);
							if (candTy == null || irTypeCanonicalKey(candTy) != irTypeCanonicalKey(sorted[ci].ty)) {
								same = false;
								break;
							}
							ci = ci + 1;
						}
						if (same) return canon;
					}
				}
			}
			oi = oi + 1;
		}
		return null;
	}

	function lowerClosure(params:Array<Param>, retTy:Null<TypeExpr>, body:FnBody, span:Span, ?expectedParamTypes:Array<IrType>):IrExpr {
		var savedDefers = activeDefers;
		var savedEntries = allDeferEntries;
		var savedLoopDepths = loopScopeDepths;
		activeDefers = [];
		allDeferEntries = [];
		loopScopeDepths = [];
		pushScope();
		var argVars:Array<IrVar> = [];
		var fnArgs:Array<IrFnArg> = [];
		var i = 0;
		while (i < params.length) {
			var p = params[i];
			var pt = if (p.ty != null) {
				lowerTypeExpr(p.ty);
			} else if (expectedParamTypes != null && i < expectedParamTypes.length) {
				expectedParamTypes[i];
			} else if (p.name == "_") {
				TVoid;
			} else {
				addError(LSLoweringError, "Closure parameter '" + p.name + "' requires an explicit or inferred type", p.span);
				TVoid;
			};
			var v = allocVar(p.name, pt, p.isMut || p.isInout, p.isInout, p.span);
			argVars.push(v);
			fnArgs.push({
				name: p.name,
				ty: pt,
				isOptional: p.defaultExpr != null
			});
			i = i + 1;
		}
		var rTy = lowerOptTypeExpr(retTy);
		var bodyExpr:IrExpr = switch (body) {
			case FBlock(stmts):
				var out:Array<IrExpr> = [];
				var endsWithReturn = false;
				var si = 0;
				while (si < stmts.length) {
					var loweredSt = lowerStmt(stmts[si]);
					var hoistedSt = hoistPropagateExpr(loweredSt, out);
					out.push(hoistedSt);
					if (si == stmts.length - 1) {
						endsWithReturn = isAlwaysTerminatingIrExpr(hoistedSt);
					}
					si = si + 1;
				}
				if (isVoidType(rTy) && out.length > 0) {
					rTy = out[out.length - 1].ty;
				}
				var deferCleanup = popScopeDefers();
				if (!endsWithReturn && deferCleanup.length > 0) {
					if (!isVoidType(rTy) && out.length > 0) {
						var lastIdx = out.length - 1;
						var lastE = out[lastIdx];
						switch (lastE.kind) {
							case EReturn(_) | EThrow(_) | EVar(_, _):
								var di = 0;
								while (di < deferCleanup.length) {
									out.push(deferCleanup[di]);
									di = di + 1;
								}
							case _:
								var tmp = allocVar("__ret_" + Std.string(nextVarId), lastE.ty, false, false, span);
								out[lastIdx] = makeExpr(EVar(tmp, lastE), TVoid, span);
								var di = 0;
								while (di < deferCleanup.length) {
									out.push(deferCleanup[di]);
									di = di + 1;
								}
								out.push(makeExpr(EReturn(makeExpr(ELocal(tmp), lastE.ty, span)), TVoid, span));
						}
					} else {
						var di = 0;
						while (di < deferCleanup.length) {
							out.push(deferCleanup[di]);
							di = di + 1;
						}
					}
				} else if (!isVoidType(rTy) && out.length > 0) {
					var lastIdx = out.length - 1;
					var lastE = out[lastIdx];
					switch (lastE.kind) {
						case EReturn(_) | EThrow(_) | EVar(_, _):
						case _:
							out[lastIdx] = makeExpr(EReturn(lastE), TVoid, span);
					}
				}
				makeExpr(EBlock(out), rTy, span);
			case FExpr(e):
				var le = lowerExpr(e);
				if (isVoidType(rTy)) {
					rTy = le.ty;
				}
				var deferCleanup = popScopeDefers();
				if (deferCleanup.length > 0) {
					var seq:Array<IrExpr> = [];
					var tmp = allocVar("__ret_" + Std.string(nextVarId), le.ty, false, false, span);
					seq.push(makeExpr(EVar(tmp, le), TVoid, span));
					var di = 0;
					while (di < deferCleanup.length) {
						seq.push(deferCleanup[di]);
						di = di + 1;
					}
					if (!isVoidType(rTy)) {
						seq.push(makeExpr(EReturn(makeExpr(ELocal(tmp), le.ty, span)), TVoid, span));
					} else {
						seq.push(makeExpr(ELocal(tmp), le.ty, span));
					}
					makeExpr(EBlock(seq), rTy, span);
				} else if (!isVoidType(rTy)) {
					switch (le.kind) {
						case EReturn(_) | EThrow(_): le;
						case _: makeExpr(EReturn(le), TVoid, span);
					}
				} else {
					le;
				}
		};
		var stripWrap = function(e:IrExpr):IrExpr {
			return switch (e.kind) {
				case EMeta(m, inner) if (m.name != BirMeta.MOVE_LOCAL): inner;
				default: e;
			};
		};
		var deferCapturedIds:Array<Int> = [];
		var cdi = 0;
		while (cdi < allDeferEntries.length) {
			var ent = allDeferEntries[cdi];
			var ci = 0;
			while (ci < ent.capturedVarIds.length) {
				if (deferCapturedIds.indexOf(ent.capturedVarIds[ci]) < 0) {
					deferCapturedIds.push(ent.capturedVarIds[ci]);
				}
				ci = ci + 1;
			}
			cdi = cdi + 1;
		}
		bodyExpr = insertPerceusInExpr(bodyExpr, [], deferCapturedIds, false, stripWrap);
		var hasClosureDefers = allDeferEntries.length > 0;
		var closureEntries = allDeferEntries;
		popScope();
		activeDefers = savedDefers;
		allDeferEntries = savedEntries;
		loopScopeDepths = savedLoopDepths;
		var closureFunc:IrFunc = {
			args: argVars,
			retTy: rTy,
			body: bodyExpr,
			span: toIrSpan(span),
			resultEscape: REValueResult
		};
		if (hasClosureDefers) {
			closureFunc.deferStack = { entries: closureEntries };
		}
		return makeExpr(EFunction(closureFunc), TFn(fnArgs, rTy), span);
	}

	function isEnumRecordAliasTarget(ty:TypeExpr):Bool {
		return switch (ty) {
			case TyCall("recordFromKeys", _, _): true;
			case TyCall("recordOf", _, _): true;
			case TyNamed(p, _, _):
				var n = p.join(".");
				n == "std.EnumRecord" || n == "EnumRecord" || knownEnumRecordTypes.exists(n);
			case _: false;
		};
	}

	function findStructuralDeriveInfo(modName:String, decls:Array<TopDecl>):Null<{ ifaceFq:String, errFq:Null<String> }> {
		var di = 0;
		while (di < decls.length) {
			switch (decls[di]) {
				case DImpl(imp):
					var isStructDerive = false;
					var ai = 0;
					while (ai < imp.attrs.length) {
						if (imp.attrs[ai].name == "structuralDerive") {
							isStructDerive = true;
							break;
						}
						ai = ai + 1;
					}
					if (isStructDerive && imp.iface != null) {
						var ifaceName = switch (imp.iface) {
							case TyNamed(p, _, _): p.length > 0 ? p[p.length - 1] : "";
							case _: "";
						};
						if (ifaceName.length > 0 && TyperTraits.isCanonicalStructuralTrait(ifaceName)) {
							var ifaceFq = fullTypeName(modName, ifaceName);
							var errFq:Null<String> = null;
							var ci = 0;
							while (ci < decls.length && errFq == null) {
								switch (decls[ci]) {
									case DInterface(ifc) if (ifc.name == ifaceName):
										var mi = 0;
										while (mi < ifc.methods.length && errFq == null) {
											var m = ifc.methods[mi];
											if (m.name == "encodeJson" && m.retType != null) {
												switch (m.retType) {
													case TyNamed(rp, rArgs, _) if (rp.length > 0 && rp[rp.length - 1] == "Result" && rArgs.length == 2):
														switch (rArgs[1]) {
															case TyNamed(ep, _, _) if (ep.length > 0):
																errFq = fullTypeName(modName, ep.join("."));
															case _:
														}
													case _:
												}
											}
											mi = mi + 1;
										}
									case _:
								}
								ci = ci + 1;
							}
							return { ifaceFq: ifaceFq, errFq: errFq };
						}
					}
				case _:
			}
			di = di + 1;
		}
		return null;
	}

	function builtinEnumHasMultiArgCtor(enumFull:String):Bool {
		var cached = builtinEnumDeclCache.get(enumFull);
		if (cached == null) return false;
		var decl:IrEnumDecl = cached;
		var ci = 0;
		while (ci < decl.ctors.length) {
			if (decl.ctors[ci].args.length > 1) return true;
			ci = ci + 1;
		}
		return false;
	}

	function isEnumRecordType(ty:IrType):Bool {
		return switch (ty) {
			case TClass(tn, _) if (
				tn == "std.EnumRecord"
				|| tn == "EnumRecord"
				|| knownEnumRecordTypes.exists(tn)
			): true;
			case _: false;
		};
	}

	function splitQualifiedName(fullName:String):{ modName:String, typeName:String } {
		var dot = fullName.lastIndexOf(".");
		if (dot < 0) {
			return { modName: "", typeName: fullName };
		}
		return {
			modName: fullName.substr(0, dot),
			typeName: fullName.substr(dot + 1)
		};
	}

	function irTypeToBeepType(ty:IrType):BeepType {
		return switch (ty) {
			case TVoid: BTUnit;
			case TBool: BTBool;
			case TInt(8): BTInt8;
			case TInt(16): BTInt16;
			case TInt(64): BTInt64;
			case TInt(_): BTInt;
			case TFloat(FRValue): BTFloat32;
			case TFloat(_): BTFloat;
			case TString: BTString;
			case TParam(info): BTTypeParam(info.ownerId, info.name);
			case TNull(inner):
				BTNamed("", "Option", [irTypeToBeepType(inner)]);
			case TClass("std.Decimal128", _): BTDecimal;
			case TClass("std.Bytes", _): BTBytes;
			case TClass("std.Tuple", targs):
				var items:Array<BeepType> = [];
				var i = 0;
				while (i < targs.length) {
					items.push(irTypeToBeepType(targs[i]));
					i = i + 1;
				}
				BTTuple(items);
			case TClass("Union", targs):
				var members:Array<BeepType> = [];
				var i = 0;
				while (i < targs.length) {
					members.push(irTypeToBeepType(targs[i]));
					i = i + 1;
				}
				BTUnion(members);
			case TClass(fullName, targs):
				var sp = splitQualifiedName(fullName);
				var bArgs:Array<BeepType> = [];
				var i = 0;
				while (i < targs.length) {
					bArgs.push(irTypeToBeepType(targs[i]));
					i = i + 1;
				}
				BTNamed(sp.modName, sp.typeName, bArgs);
			case TEnum(fullName, targs):
				var sp = splitQualifiedName(fullName);
				var bArgs:Array<BeepType> = [];
				var i = 0;
				while (i < targs.length) {
					bArgs.push(irTypeToBeepType(targs[i]));
					i = i + 1;
				}
				BTNamed(sp.modName, sp.typeName, bArgs);
			case TInterface(fullName, targs):
				var sp = splitQualifiedName(fullName);
				var bArgs:Array<BeepType> = [];
				var i = 0;
				while (i < targs.length) {
					bArgs.push(irTypeToBeepType(targs[i]));
					i = i + 1;
				}
				BTDyn(sp.modName, sp.typeName, bArgs);
			case TAbstract(fullName, targs, _):
				if (fullName == "UInt8") {
					BTUInt8;
				} else if (fullName == "UInt16") {
					BTUInt16;
				} else if (fullName == "UInt" || fullName == "UInt32") {
					BTUInt32;
				} else if (fullName == "UInt64") {
					BTUInt64;
				} else {
					var sp = splitQualifiedName(fullName);
					var bArgs:Array<BeepType> = [];
					var i = 0;
					while (i < targs.length) {
						bArgs.push(irTypeToBeepType(targs[i]));
						i = i + 1;
					}
					BTNamed(sp.modName, sp.typeName, bArgs);
				}
			case TFn(fnArgs, ret):
				var params:Array<BeepType> = [];
				var i = 0;
				while (i < fnArgs.length) {
					params.push(irTypeToBeepType(fnArgs[i].ty));
					i = i + 1;
				}
				BTFn(params, irTypeToBeepType(ret), false);
			case TAnon(_, anonFields):
				var fields:Array<BeepRecordField> = [];
				var i = 0;
				while (i < anonFields.length) {
					fields.push({
						name: anonFields[i].name,
						ty: irTypeToBeepType(anonFields[i].ty),
						declOrder: i
					});
					i = i + 1;
				}
				BTRecord(fields);
			case TTypeRef(_): BTUnit;
			case _: BTUnit;
		};
	}

	function lookupKnownRecordFields(ty:IrType):Null<HashMap<String, IrType>> {
		return switch (ty) {
			case TClass(tn, args):
				var direct = knownRecordFields.get(tn);
				var key = tn;
				if (direct == null) {
					var resolved = knownTypeNames.get(tn);
					if (resolved != null) {
						direct = knownRecordFields.get(resolved);
						key = resolved;
					}
				}
				if (direct != null && args.length > 0) {
					var bArgs:Array<BeepType> = [];
					var ai = 0;
					while (ai < args.length) {
						bArgs.push(irTypeToBeepType(args[ai]));
						ai = ai + 1;
					}
					var sp = splitQualifiedName(key);
					var mp = monoProgram;
					if (mp != null) {
						var mangled = TyperMono.mangleTypeName(sp.modName, sp.typeName, bArgs);
						var inst = mp.types.get(mangled);
						if (inst != null && inst.fields.length > 0) {
							var instMap = new HashMap<String, IrType>();
							var ii = 0;
							while (ii < inst.fields.length) {
								var fnName = inst.fields[ii].name;
								var fnTy = inst.fields[ii].ty;
								var fallback = direct.get(fnName);
								if (beepTypeHasVar(fnTy) && fallback != null) {
									instMap.set(fnName, fallback);
								} else {
									instMap.set(fnName, lowerBeepType(fnTy));
								}
								ii = ii + 1;
							}
							return instMap;
						}
					}
					var tps = knownRecordTypeParams.get(key);
					if (tps != null && tps.length > 0) {
						var gParams:Array<GenericParamInfo> = [];
						var pi = 0;
						while (pi < tps.length) {
							gParams.push({
								id: tps[pi].ownerId,
								name: tps[pi].name,
								bounds: [],
								defaultType: null,
								span: zeroSpan()
							});
							pi = pi + 1;
						}
						var typedMod = typed.modules.get(sp.modName);
						var tScheme = typedMod != null ? typedMod.typeSchemes.get(sp.typeName) : null;
						var substMap = new HashMap<String, IrType>();
						var dkeys = knownRecordFieldKeys.get(key);
						if (dkeys != null) {
							for (k in dkeys) {
								var schemeFieldTy:Null<BeepType> = null;
								if (tScheme != null) {
									var sfi = 0;
									while (sfi < tScheme.fields.length) {
										if (tScheme.fields[sfi].name == k) {
											schemeFieldTy = tScheme.fields[sfi].ty;
											break;
										}
										sfi = sfi + 1;
									}
								}
								var ft = direct.get(k);
								if (schemeFieldTy != null) {
									switch (TyperMono.substituteType(schemeFieldTy, tScheme.typeParams, bArgs, tScheme.span)) {
										case Ok(st):
											if (tScheme.typeParams.length > 0 && beepTypeHasVar(st) && ft != null) {
												substMap.set(k, ft);
											} else {
												substMap.set(k, lowerBeepType(st));
											}
										case Err(_): if (ft != null) substMap.set(k, ft);
									}
								} else if (ft != null) {
									switch (TyperMono.substituteType(irTypeToBeepType(ft), gParams, bArgs, zeroSpan())) {
										case Ok(st): substMap.set(k, lowerBeepType(st));
										case Err(_): substMap.set(k, ft);
									}
								}
							}
						}
						substMap;
					} else {
						direct;
					}
				} else {
					direct;
				}
			case _: null;
		};
	}

	function lowerEnumRecordObjectDecl(expr:IrExpr, targetTy:IrType, span:Span):IrExpr {
		return switch (expr.kind) {
			case EObjectDecl(tid, fields):
				if (isEnumRecordType(targetTy)) {
					recordBuiltinIfNeeded("Array");
					recordBuiltinIfNeeded("std.EnumRecord");
					recordBuiltinIfNeeded("Union");
					var siblingOptTy:Null<IrType> = null;
					switch (targetTy) {
						case TClass(_, tArgs) if (tArgs.length >= 2):
							switch (tArgs[1]) {
								case TEnum("Option", [innerTy]) if (!isVoidType(innerTy)):
									siblingOptTy = TEnum("Option", [innerTy]);
								case _:
							}
						case _:
					}
					if (siblingOptTy == null) {
						var ambiguousOpt = false;
						var siblingKey:Null<String> = null;
						var si = 0;
						while (si < fields.length) {
							var foundOpt:Null<IrType> = null;
							switch (fields[si].expr.ty) {
								case TEnum("Option", [innerTy]) if (!isVoidType(innerTy)):
									foundOpt = TEnum("Option", [innerTy]);
								case _:
							}
							if (foundOpt == null) {
								switch (fields[si].expr.kind) {
									case ECall(callee, callArgs) if (callArgs.length == 1 && !isVoidType(callArgs[0].ty)):
										switch (callee.kind) {
											case EField(t, "Some", true):
												switch (t.ty) {
													case TEnum("Option", _):
														foundOpt = TEnum("Option", [callArgs[0].ty]);
													case _:
												}
											case _:
										}
									case _:
								}
							}
							if (foundOpt != null) {
								var fk = irTypeCanonicalKey(foundOpt);
								if (siblingKey == null) {
									siblingKey = fk;
									siblingOptTy = foundOpt;
								} else if (siblingKey != fk) {
									ambiguousOpt = true;
									siblingOptTy = null;
									break;
								}
							}
							si = si + 1;
						}
						if (ambiguousOpt) {
							siblingOptTy = null;
						}
					}
					var entries:Array<IrExpr> = [];
					var i = 0;
					while (i < fields.length) {
						var f = fields[i];
						var keyExpr = makeExpr(EConst(ICString(f.name)), TString, span);
						var valExpr = f.expr;
						if (siblingOptTy != null) {
							switch (valExpr.kind) {
								case EField(_, "None", true):
									switch (valExpr.ty) {
										case TEnum("Option", []):
											valExpr = { kind: valExpr.kind, ty: siblingOptTy, span: valExpr.span, floatRole: valExpr.floatRole, useMode: valExpr.useMode };
										case _:
									}
								case _:
							}
						}
						var pair = makeExpr(EArrayDecl([keyExpr, valExpr]), TClass("Array", [TClass("Union", [])]), span);
						entries.push(pair);
						i = i + 1;
					}
					var entriesArr = makeExpr(EArrayDecl(entries), TClass("Array", [TClass("Array", [TClass("Union", [])])]), span);
					var erType = makeExpr(ETypeExpr("std.EnumRecord"), TClass("std.EnumRecord", []), span);
					var fromEntriesFn = makeExpr(EField(erType, "fromEntries", true), TFn([{ name: "entries", ty: entriesArr.ty, isOptional: false }], targetTy), span);
					makeExpr(ECall(fromEntriesFn, [entriesArr]), targetTy, span);
				} else {
					var fmap = lookupKnownRecordFields(targetTy);
					if (fmap != null) {
						var newFields:Array<IrObjectField> = [];
						var i = 0;
						while (i < fields.length) {
							var f = fields[i];
							var fTy = fmap.get(f.name);
							var valExpr = fTy != null ? lowerEnumRecordObjectDecl(f.expr, fTy, span) : f.expr;
							newFields.push({ name: f.name, expr: valExpr, span: f.span });
							i = i + 1;
						}
						makeExpr(EObjectDecl(tid, newFields), targetTy, span);
					} else {
						expr;
					}
				}
			case _:
				expr;
		};
	}

	function lowerOptTypeExpr(ty:Null<TypeExpr>):IrType {
		if (ty == null) return TVoid;
		return lowerTypeExpr(ty);
	}

	function lowerTypeExpr(ty:TypeExpr):IrType {
		return switch (ty) {
			case TyUnit(_): TVoid;
			case TySelf(_): TClass(currentModName, []);
			case TyNamed(path, args, _):
				var base = path.length > 0 ? path[path.length - 1] : "";
				var la:Array<IrType> = [];
				var i = 0;
				while (i < args.length) {
					la.push(lowerTypeExpr(args[i]));
					i = i + 1;
				}
				switch (base) {
					case "Unit", "Never": TVoid;
					case "Bool": TBool;
					case "Int", "Int32": TInt(32);
					case "Int8": TInt(8);
					case "Int16": TInt(16);
					case "Int64": TInt(64);
					case "UInt", "UInt32": recordBuiltinIfNeeded("UInt32"); TAbstract("UInt32", [], TInt(32));
					case "UInt8": recordBuiltinIfNeeded("UInt8"); TAbstract("UInt8", [], TInt(8));
					case "UInt16": recordBuiltinIfNeeded("UInt16"); TAbstract("UInt16", [], TInt(16));
					case "UInt64": recordBuiltinIfNeeded("UInt64"); TAbstract("UInt64", [], TInt(64));
					case "Float32", "F32": TFloat(FRValue);
					case "Float", "Float64", "F64": TFloat(FRAccumulator);
					case "String", "keys", "CamelCase", "SnakeCase", "PascalCase", "CaseStyle": TString;
					case "Char": TInt(32);
					default:
						if (path.length == 2 && path[1] == "cases" && args.length == 0) {
							return TClass("Array", [TString]);
						}
						if (path.length == 1 && path[0] == "__index" && args.length == 1) {
							return TVoid;
						}
						if (path.length == 1 && args.length == 0) {
							var tpOverride = activeTypeParamOverrides.get(path[0]);
							if (tpOverride != null) {
								return tpOverride;
							}
							var tp = activeTypeParams.get(path[0]);
							if (tp != null) {
								return TParam(tp);
							}
						}
						if (path.length == 1) {
							var aliasOverride = activeTyPlusAliasNames.get(path[0]);
							if (aliasOverride != null) {
								return TClass(aliasOverride, []);
							}
						}
						var full = path.join(".");
						if (full == "MutMap" || full == "std.MutMap") full = "Map";
						if (full == "Bytes") full = "std.Bytes";
						if (full == "BytesView") full = "std.bytes.BytesView";
						if (full == "Buffer") full = "std.bytes.Buffer";
						if (full == "ByteReader") full = "std.bytes.ByteReader";
						if (full == "ByteWriter") full = "std.bytes.ByteWriter";
						if (full == "ReadError") full = "std.bytes.ReadError";
						if (full == "CodePoint") full = "std.unicode.CodePoint";
						if (full == "Utf16Offset") full = "std.unicode.Utf16Offset";
						if (full == "JsonError") full = "std.json.JsonError";
						if (full == "ArithErr") full = "std.arith.ArithErr";
						if (full == "RoundingMode" || full == "std.decimal.RoundingMode") full = "std.RoundingMode";
						if (full == "Decimal") full = "std.Decimal128";
						if (full == "Html" || full == "Record" || full == "Enum" || full == "std.EnumRecord") recordBuiltinIfNeeded(full);
						var resolved = knownTypeNames.get(full);
						if (resolved != null) {
							full = resolved;
						}
						var recOfFb = recordOfAliasFallbacks.get(full);
						if (recOfFb != null) {
							recordBuiltinIfNeeded("std.EnumRecord");
							return recOfFb;
						}
						if (full == "Result" || full == "Option" || full == "std.RoundingMode" || full == "std.bytes.ReadError" || full == "std.json.JsonError" || full == "std.arith.ArithErr" || knownEnumNames.exists(full)) {
							recordBuiltinIfNeeded(full);
							TEnum(full, la);
						} else if (knownInterfaceNames.exists(full)) {
							recordInterfaceIfNeeded(full);
							TInterface(full, la);
						} else {
							recordBuiltinIfNeeded(full);
							TClass(full, la);
						}
				}
			case TyFn(params, ret, _, _):
				var fa:Array<IrFnArg> = [];
				var i = 0;
				while (i < params.length) {
					fa.push({
						name: "_" + Std.string(i),
						ty: lowerTypeExpr(params[i]),
						isOptional: false
					});
					i = i + 1;
				}
				TFn(fa, lowerTypeExpr(ret));
			case TyTuple(items, _):
				var la:Array<IrType> = [];
				var i = 0;
				while (i < items.length) {
					la.push(lowerTypeExpr(items[i]));
					i = i + 1;
				}
				recordBuiltinIfNeeded("std.Tuple");
				TClass("std.Tuple", la);
			case TyDyn(iface, _):
				TInterface(switch (iface) {
					case TyNamed(p, _, _): p.join(".");
					default: "Dyn";
				}, []);
			case TyRecord(fields, _):
				if (fields.length == 0) {
					return TVoid;
				}
				var af:Array<IrAnonField> = [];
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					af.push({
						name: f.name,
						ty: lowerTypeExpr(f.ty),
						isOptional: false,
						isFinal: true,
						declOrder: i,
						originTag: ROAnonymous
					});
					i = i + 1;
				}
				var tid = nextAnonId;
				nextAnonId = nextAnonId + 1;
				TAnon(tid, af);
			case TyInout(inner, _):
				lowerTypeExpr(inner);
			case TyLiteral(raw, _):
				if (raw == "true" || raw == "false") {
					TBool;
				} else if (raw.length > 0 && raw.charAt(0) == "\"") {
					TString;
				} else if (raw.length >= 2 && raw.charAt(0) == "'" && raw.charAt(raw.length - 1) == "'") {
					if (raw.length == 3 || (raw.length == 4 && raw.charAt(1) == "\\")) {
						TInt(32);
					} else {
						TString;
					}
				} else {
					var isNum = raw.length > 0;
					var hasDot = false;
					var hasExp = false;
					var expDigits = 0;
					var ni = 0;
					while (ni < raw.length) {
						var cc = raw.charCodeAt(ni);
						if (cc == 45 && ni == 0 && raw.length > 1) {
							// leading minus
						} else if (cc == 46 && !hasDot && !hasExp && raw.length > 1) {
							hasDot = true;
						} else if ((cc == 101 || cc == 69) && !hasExp && ni > 0 && ni < raw.length - 1) {
							hasExp = true;
							var nextCc = raw.charCodeAt(ni + 1);
							if (nextCc == 43 || nextCc == 45) {
								ni = ni + 1;
							}
						} else if (cc == null || cc < 48 || cc > 57) {
							isNum = false;
							break;
						} else if (hasExp) {
							expDigits = expDigits + 1;
						}
						ni = ni + 1;
					}
					if (isNum && (!hasExp || expDigits > 0)) {
						(hasDot || hasExp) ? TFloat(FRAccumulator) : TInt(32);
					} else {
						TString;
					}
				}
			case TyArrayLit(items, _):
				var elemTy:IrType = TVoid;
				var i = 0;
				while (i < items.length) {
					elemTy = joinIrTypes(elemTy, lowerTypeExpr(items[i]));
					i = i + 1;
				}
				recordBuiltinIfNeeded("Array");
				TClass("Array", !isVoidType(elemTy) ? [elemTy] : []);
			case TyUnion(left, right, _):
				buildUnionIrType([lowerTypeExpr(left), lowerTypeExpr(right)]);
			case TyPlus(left, right, sp):
				var lIr = lowerTypeExpr(left);
				var rIr = lowerTypeExpr(right);
				var lIsAnon = switch (lIr) { case TAnon(_, _): true; default: false; };
				var rIsAnon = switch (rIr) { case TAnon(_, _): true; default: false; };
				var canMergeAnon = (lIsAnon && rIsAnon) || (lIsAnon && isVoidType(rIr)) || (rIsAnon && isVoidType(lIr));
				var hasGenericParam = typeExprHasActiveParam(left) || typeExprHasActiveParam(right)
					|| (switch (lIr) { case TParam(_): true; default: false; })
					|| (switch (rIr) { case TParam(_): true; default: false; });
				if (canMergeAnon) {
					var merged:Array<IrAnonField> = [];
					var seen = new HashMap<String, Bool>();
					switch (lIr) {
						case TAnon(_, lfs):
							var li = 0;
							while (li < lfs.length) {
								merged.push(lfs[li]);
								seen.set(lfs[li].name, true);
								li = li + 1;
							}
						default:
					}
					switch (rIr) {
						case TAnon(_, rfs):
							var ri = 0;
							while (ri < rfs.length) {
								if (!seen.exists(rfs[ri].name)) {
									merged.push(rfs[ri]);
								}
								ri = ri + 1;
							}
						default:
					}
					var tid = nextAnonId;
					nextAnonId = nextAnonId + 1;
					TAnon(tid, merged);
				} else if (hasGenericParam) {
					addError(LSLoweringError, "Unresolved generic TyPlus must be monomorphized before lowering", sp);
					TVoid;
				} else {
					var plusEntries:Array<{name:String, ty:IrType}> = [];
					var plusSeen = new HashMap<String, Bool>();
					collectRecordFieldEntries(lIr, plusEntries, plusSeen);
					collectRecordFieldEntries(rIr, plusEntries, plusSeen);
					var synPlus = plusEntries.length > 0 ? resolveCanonicalSynRecord(plusEntries) : null;
					if (synPlus != null) {
						recordBuiltinIfNeeded(synPlus);
						TClass(synPlus, []);
					} else {
						var plusNames:Array<String> = [];
						for (pe in plusEntries) plusNames.push(pe.name);
						addError(LSLoweringError, "Missing canonical SynRecord for TyPlus: [" + plusNames.join(", ") + "]", sp);
						TVoid;
					}
				}
			case TyMinus(left, keys, sp):
				var lIr = lowerTypeExpr(left);
				var lHasGenericParam = typeExprHasActiveParam(left) || (switch (lIr) { case TParam(_): true; default: false; });
				if (lHasGenericParam) {
					addError(LSLoweringError, "Unresolved generic TyMinus must be monomorphized before lowering", sp);
					TVoid;
				} else {
					var minusSrc:Array<{name:String, ty:IrType}> = [];
					var minusSeen = new HashMap<String, Bool>();
					collectRecordFieldEntries(lIr, minusSrc, minusSeen);
					var keySet = new HashMap<String, Bool>();
					var ki = 0;
					while (ki < keys.length) {
						keySet.set(keys[ki], true);
						ki = ki + 1;
					}
					var remEntries:Array<{name:String, ty:IrType}> = [];
					var mi = 0;
					while (mi < minusSrc.length) {
						if (!keySet.exists(minusSrc[mi].name)) {
							remEntries.push(minusSrc[mi]);
						}
						mi = mi + 1;
					}
					if (remEntries.length == 0) {
						TVoid;
					} else {
						var synMinus = resolveCanonicalSynRecord(remEntries);
						if (synMinus != null) {
							recordBuiltinIfNeeded(synMinus);
							TClass(synMinus, []);
						} else {
							var remNames:Array<String> = [];
							for (re in remEntries) remNames.push(re.name);
							addError(LSLoweringError, "Missing canonical SynRecord for TyMinus: [" + remNames.join(", ") + "]", sp);
							TVoid;
						}
					}
				}
			case TyCall(name, args, sp):
				if (typeExprHasActiveParam(ty)) {
					if (name == "keys") {
						TString;
					} else {
						var argTys:Array<IrType> = [];
						var i = 0;
						while (i < args.length) {
							argTys.push(lowerTypeExpr(args[i]));
							i = i + 1;
						}
						var resolved = knownTypeNames.get(name);
						var full = resolved != null ? resolved : name;
						if (knownEnumNames.exists(full)) {
							TEnum(full, argTys);
						} else {
							recordBuiltinIfNeeded(full);
							TClass(full, argTys);
						}
					}
				} else {
					var vmCtx = ensureTypeVmCtx();
					if (vmCtx == null) {
						addError(LSLoweringError, "TypeVm context unavailable for TyCall '" + name + "'", sp);
						TVoid;
					} else {
						switch (TypeVm.evalExpr(vmCtx, ty, new HashMap<String, TypeVal>())) {
							case Ok(tv):
								lowerTypeValToIr(tv, sp);
							case Err(err):
								addError(LSLoweringError, "TypeVm evaluation failed for TyCall '" + name + "': " + TypeVm.errorCodeName(err.code) + " - " + err.message, sp);
								TVoid;
						}
					}
				}
			case TyIf(_, thenTy, elseTy, sp):
				var thenIr = lowerTypeExpr(thenTy);
				elseTy != null ? joinIrTypes(thenIr, lowerTypeExpr(elseTy)) : thenIr;
			case TyMatch(_, arms, sp):
				if (typeExprHasActiveParam(ty)) {
					addError(LSLoweringError, "Unresolved generic TyMatch must be monomorphized before lowering", sp);
					TVoid;
				} else {
					var vmCtx = ensureTypeVmCtx();
					if (vmCtx == null) {
						addError(LSLoweringError, "TypeVm context unavailable for TyMatch", sp);
						TVoid;
					} else {
						switch (TypeVm.evalExpr(vmCtx, ty, new HashMap<String, TypeVal>())) {
							case Ok(tv):
								lowerTypeValToIr(tv, sp);
							case Err(err):
								addError(LSLoweringError, "TypeVm evaluation failed for TyMatch: " + TypeVm.errorCodeName(err.code) + " - " + err.message, sp);
								TVoid;
						}
					}
				}
		};
	}

	static function beepTypeHasVar(ty:BeepType):Bool {
		return switch (ty) {
			case BTVar(_): true;
			case BTUnit, BTBool, BTInt, BTInt8, BTInt16, BTInt64,
				BTUInt8, BTUInt16, BTUInt32, BTUInt64,
				BTFloat, BTFloat32, BTDecimal, BTString, BTChar, BTBytes,
				BTNever, BTTypeParam(_, _), BTLitStr(_), BTLitInt(_), BTLitBool(_):
				false;
			case BTNamed(_, _, args) | BTDyn(_, _, args):
				var i = 0;
				while (i < args.length) {
					if (beepTypeHasVar(args[i])) return true;
					i = i + 1;
				}
				false;
			case BTFn(params, ret, _):
				var i = 0;
				while (i < params.length) {
					if (beepTypeHasVar(params[i])) return true;
					i = i + 1;
				}
				beepTypeHasVar(ret);
			case BTTuple(items) | BTUnion(items):
				var i = 0;
				while (i < items.length) {
					if (beepTypeHasVar(items[i])) return true;
					i = i + 1;
				}
				false;
			case BTInout(inner):
				beepTypeHasVar(inner);
			case BTRecord(fields):
				var i = 0;
				while (i < fields.length) {
					if (beepTypeHasVar(fields[i].ty)) return true;
					i = i + 1;
				}
				false;
		};
	}

	function lowerBeepType(ty:BeepType):IrType {
		return switch (ty) {
			case BTUnit, BTNever: TVoid;
			case BTBool: TBool;
			case BTInt, BTChar: TInt(32);
			case BTInt8: TInt(8);
			case BTInt16: TInt(16);
			case BTInt64: TInt(64);
			case BTUInt8:
				recordBuiltinIfNeeded("UInt8");
				TAbstract("UInt8", [], TInt(8));
			case BTUInt16:
				recordBuiltinIfNeeded("UInt16");
				TAbstract("UInt16", [], TInt(16));
			case BTUInt32:
				recordBuiltinIfNeeded("UInt32");
				TAbstract("UInt32", [], TInt(32));
			case BTUInt64:
				recordBuiltinIfNeeded("UInt64");
				TAbstract("UInt64", [], TInt(64));
			case BTFloat32: TFloat(FRValue);
			case BTFloat: TFloat(FRAccumulator);
			case BTDecimal:
				recordBuiltinIfNeeded("std.Decimal128");
				TClass("std.Decimal128", []);
			case BTString: TString;
			case BTBytes:
				recordBuiltinIfNeeded("std.Bytes");
				TClass("std.Bytes", []);
			case BTTypeParam(id, name):
				var active = activeTypeParams.get(name);
				active != null ? TParam(active) : TParam({ name: name, ownerId: id, constraints: [] });
			case BTVar(id):
				addError(LSLoweringError, "Unresolved type variable BTVar(" + Std.string(id) + ") cannot be lowered", zeroSpan());
				TVoid;
			case BTNamed(modName, name, args):
				var la:Array<IrType> = [];
				var i = 0;
				while (i < args.length) {
					la.push(lowerBeepType(args[i]));
					i = i + 1;
				}
				var full = modName.length > 0 ? modName + "." + name : name;
				if (full == "MutMap" || full == "std.MutMap") {
					full = "Map";
				}
				if (isSyntheticEnumType(modName, name)) {
					if (knownEnumNames.exists(full)) {
						recordBuiltinIfNeeded(full);
						return TEnum(full, la);
					}
					recordBuiltinIfNeeded("Union");
					return TClass("Union", la);
				}
				if (name == "Union") {
					recordBuiltinIfNeeded("Union");
					return TClass("Union", la);
				}
				if (name == "Enum") {
					recordBuiltinIfNeeded("Enum");
					return TClass("Enum", []);
				}
				if (full == "RoundingMode" || full == "std.decimal.RoundingMode") {
					full = "std.RoundingMode";
				}
				var resolved = knownTypeNames.get(full);
				if (resolved != null) {
					full = resolved;
				}
				var recOfFb = recordOfAliasFallbacks.get(full);
				if (recOfFb != null) {
					recordBuiltinIfNeeded("std.EnumRecord");
					return recOfFb;
				}
				if (full == "Result" || full == "Option" || full == "std.RoundingMode" || full == "std.bytes.ReadError" || full == "std.json.JsonError" || full == "std.arith.ArithErr" || knownEnumNames.exists(full)) {
					recordBuiltinIfNeeded(full);
					TEnum(full, la);
				} else if (knownInterfaceNames.exists(full)) {
					recordInterfaceIfNeeded(full);
					TInterface(full, la);
				} else {
					recordBuiltinIfNeeded(full);
					TClass(full, la);
				}
			case BTFn(params, ret, _):
				var fa:Array<IrFnArg> = [];
				var i = 0;
				while (i < params.length) {
					fa.push({
						name: "_" + Std.string(i),
						ty: lowerBeepType(params[i]),
						isOptional: false
					});
					i = i + 1;
				}
				TFn(fa, lowerBeepType(ret));
			case BTTuple(items):
				var la:Array<IrType> = [];
				var i = 0;
				while (i < items.length) {
					la.push(lowerBeepType(items[i]));
					i = i + 1;
				}
				recordBuiltinIfNeeded("std.Tuple");
				TClass("std.Tuple", la);
			case BTInout(inner):
				lowerBeepType(inner);
			case BTDyn(modName, ifaceName, args):
				var la:Array<IrType> = [];
				var i = 0;
				while (i < args.length) {
					la.push(lowerBeepType(args[i]));
					i = i + 1;
				}
				var full = modName.length > 0 ? modName + "." + ifaceName : ifaceName;
				TInterface(full, la);
			case BTRecord(fields):
				var af:Array<IrAnonField> = [];
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					af.push({
						name: f.name,
						ty: lowerBeepType(f.ty),
						isOptional: false,
						isFinal: true,
						declOrder: f.declOrder,
						originTag: ROAnonymous
					});
					i = i + 1;
				}
				var tid = nextAnonId;
				nextAnonId = nextAnonId + 1;
				TAnon(tid, af);
			case BTUnion(members):
				var la:Array<IrType> = [];
				var i = 0;
				while (i < members.length) {
					la.push(lowerBeepType(members[i]));
					i = i + 1;
				}
				buildUnionIrType(la);
			case BTLitStr(_): TString;
			case BTLitInt(_): TInt(32);
			case BTLitBool(_): TBool;
		};
	}

	static function isPureScrutExpr(e:IrExpr):Bool {
		return switch (e.kind) {
			case EConst(_) | ELocal(_) | ETypeExpr(_) | EBreak | EContinue:
				true;
			case EMeta(_, inner):
				isPureScrutExpr(inner);
			case ECast(inner, _, _):
				isPureScrutExpr(inner);
			case EArray(_)
				| EBinOp(_, _, _)
				| EUnOp(_, _, _)
				| EField(_, _, _)
				| ECall(_, _)
				| ENew(_, _, _)
				| EFunction(_)
				| EVar(_, _)
				| EBlock(_)
				| EIf(_, _, _)
				| ERangeFor(_, _, _, _)
				| EWhile(_, _, _)
				| ESwitch(_, _, _, _)
				| ETry(_, _)
				| EReturn(_)
				| EThrow(_)
				| EArrayDecl(_)
				| EObjectDecl(_, _)
				| EEnumIndex(_)
				| EEnumParameter(_, _, _, _):
				false;
		};
	}

	static function exprListReferencesVar(list:Array<IrExpr>, varId:Int):Bool {
		var i = 0;
		while (i < list.length) {
			if (exprReferencesVar(list[i], varId)) return true;
			i = i + 1;
		}
		return false;
	}

	static function exprReferencesVar(e:IrExpr, varId:Int):Bool {
		return switch (e.kind) {
			case EConst(_) | ETypeExpr(_) | EBreak | EContinue:
				false;
			case ELocal(v):
				v.id == varId;
			case EArray(t, idx):
				exprReferencesVar(t, varId) || exprReferencesVar(idx, varId);
			case EBinOp(_, l, r):
				exprReferencesVar(l, varId) || exprReferencesVar(r, varId);
			case EUnOp(_, _, o):
				exprReferencesVar(o, varId);
			case EField(t, _, _):
				exprReferencesVar(t, varId);
			case ECall(c, args):
				exprReferencesVar(c, varId) || exprListReferencesVar(args, varId);
			case ENew(_, _, args):
				exprListReferencesVar(args, varId);
			case EFunction(fn):
				fn.body != null && exprReferencesVar(fn.body, varId);
			case EVar(_, init):
				init != null && exprReferencesVar(init, varId);
			case EBlock(stmts):
				exprListReferencesVar(stmts, varId);
			case EIf(cond, tb, eb):
				exprReferencesVar(cond, varId) || exprReferencesVar(tb, varId) || (eb != null && exprReferencesVar(eb, varId));
			case ERangeFor(_, s, en, body):
				exprReferencesVar(s, varId) || exprReferencesVar(en, varId) || exprReferencesVar(body, varId);
			case EWhile(cond, body, _):
				exprReferencesVar(cond, varId) || exprReferencesVar(body, varId);
			case ESwitch(subj, cases, def, _):
				if (exprReferencesVar(subj, varId)) return true;
				var ci = 0;
				while (ci < cases.length) {
					var c = cases[ci];
					if (exprListReferencesVar(c.values, varId) || exprReferencesVar(c.body, varId)) return true;
					ci = ci + 1;
				}
				def != null && exprReferencesVar(def, varId);
			case ETry(body, catches):
				if (exprReferencesVar(body, varId)) return true;
				var ki = 0;
				while (ki < catches.length) {
					if (exprReferencesVar(catches[ki].body, varId)) return true;
					ki = ki + 1;
				}
				false;
			case EReturn(v):
				v != null && exprReferencesVar(v, varId);
			case EThrow(v):
				exprReferencesVar(v, varId);
			case ECast(inner, _, _):
				exprReferencesVar(inner, varId);
			case EArrayDecl(els):
				exprListReferencesVar(els, varId);
			case EObjectDecl(_, fields):
				var fi = 0;
				while (fi < fields.length) {
					if (exprReferencesVar(fields[fi].expr, varId)) return true;
					fi = fi + 1;
				}
				false;
			case EMeta(_, inner):
				exprReferencesVar(inner, varId);
			case EEnumIndex(inner):
				exprReferencesVar(inner, varId);
			case EEnumParameter(inner, _, _, _):
				exprReferencesVar(inner, varId);
		};
	}
}
