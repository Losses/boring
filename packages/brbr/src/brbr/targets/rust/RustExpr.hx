package brbr.targets.rust;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrConst;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrFunc;
import bir.IrAst.IrObjectField;
import bir.IrAst.IrSwitchCase;
import bir.IrAst.IrUnOp;
import bir.IrAst.IrVar;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.CastKind;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import brbr.ir.IrView;
import brbr.passes.DefaultArgPass;
import brbr.pipeline.CompileContext;
import brbr.policy.PolicyQueries;
import brbr.targets.rust.RustDecl.RustExprHooks;
import brbr.targets.rust.RustLivenessMove.LivenessMoveHost;
import brbr.targets.rust.RustPlaceBorrow.PlaceBorrowHost;

private typedef IntStringPair = {
	key:Int,
	value:String
}

private typedef StringPair = {
	key:String,
	value:String
}

private typedef VecElemAlias = {
	localId:Int,
	arrExpr:IrExpr,
	idxExpr:IrExpr
}

/**
 * Pure Boring BIR expression and statement emitter for the Rust target.
 *
 * Implements:
 * - `RustDecl.RustExprHooks`
 * - `RustPlaceBorrow.PlaceBorrowHost`
 * - `RustLivenessMove.LivenessMoveHost`
 *
 * Enforces safe idiomatic Rust output with zero `.unwrap()` / `.expect(`,
 * zero `haxe.macro.*`, zero `reflaxe.*`, zero `Dynamic`/`Reflect`/`Type.`,
 * and zero `haxe.ds.Map`.
 */
class RustExpr {
	public final imports:RustImports;
	public final types:RustType;
	public final state:RustEmissionState;
	public final view:IrView;
	public final ctx:CompileContext;
	public final symtab:IrSymtab;

	// Per-function/method context
	var isFallible:Bool;
	var countOverflowVariant:Null<String>;
	var errorTypeName:Null<String>;
	var errorTypeModuleName:Null<String>;
	var returnTypeName:Null<String>;
	var currentReturnType:Null<IrType>;
	var currentClass:Null<IrClassDecl>;
	var currentFunctionMutatesSelf:Bool;
	var currentFunctionIsStatic:Bool;
	var renderingMethodReceiver:Bool;
	var renderingReadOnlyReceiver:Bool;
	var renderingAssignTargetReceiver:Bool;
	var discardingStatementSwitch:Bool;
	var closureDepth:Int;
	var matchBindDepth:Int;
	var switchTempDepth:Int;
	final scrutineeAliasRendered:Array<String>;
	final scrutineeAliasName:Array<String>;
	final scrutineeAliasIsOpt:Array<Bool>;
	final scrutineeAliasExpr:Array<IrExpr>;
	final widenedDynLocalIds:Array<Int>;
	final widenedDynLocalIfaces:Array<String>;
	var inValueTypeMethod:Bool;
	var valueTypeReceiverName:String;
	var thisBindingName:String;
	var returnBreakLabel:Null<String> = null;
	var returnBreakType:Null<IrType> = null;

	// Local tracking tables (instance-based typed Arrays, zero haxe.ds.Map)
	final substIds:Array<Int>;
	final substNames:Array<IntStringPair>;
	final mutatedIds:Array<Int>;
	final reassignedLocals:Array<Int>;
	final paramVarIds:Array<Int>;
	final paramDefaults:Array<IntStringPair>;
	final processArgsLocalIds:Array<Int>;
	final ownedNonCopyParamIds:Array<Int>;
	final optVecRefParamIds:Array<Int>;
	final structRefParamIds:Array<Int>;
	final escapingReadOnlyArrayParamIds:Array<Int>;
	final borrowedLoopVarIds:Array<Int>;
	final borrowedVecAliasIds:Array<Int>;
	final borrowedArrayElemIds:Array<Int>;
	final vecElemAliases:Array<VecElemAlias>;
	var lastUseMoveIds:Array<Int>;
	final deadOptionLocalIds:Array<Int>;
	final sharedClosureArrays:Array<Int>;
	final sharedClosureScalars:Array<Int>;
	final captureOwnedStringCopies:Array<Int>;
	final f64AccumLocals:Array<Int>;
	final usedNames:Array<String>;
	final argTypes:Array<StringPair>;
	final borrowedByteFields:Array<String>;
	final narrowedOptionLocals:Array<IntStringPair>;
	final optionLocalIds:Array<Int>;
	final sortedMapBuilderLocalIds:Array<Int>;
	final closureBoxedIds:Array<Int>;
	final bareClosureLocalIds:Array<Int>;
	final nonEscapingClosureIds:Array<Int>;
	var emittingNonEscapingClosure:Bool;
	final hoistedStaticReadKeys:Array<String>;
	final hoistedStaticReadNames:Array<String>;
	final hoistedStaticReadCopy:Array<Bool>;
	var staticReadCounter:Int;
	var renderingBorrowOnlyStatic:Bool;
	var vecCapHintVarId:Int;
	var vecCapHintExpr:Null<String>;
	final knownVecMinLen:Array<{varId:Int, minLen:Int}>;
	final activeRangeBounds:Array<{varId:Int, start:Int, end:Int}>;
	final declRef:Array<Null<RustDecl>>;

	public function new(
		imports:RustImports,
		types:RustType,
		state:RustEmissionState,
		view:IrView,
		ctx:CompileContext,
		?decl:RustDecl
	) {
		this.imports = imports;
		this.types = types;
		this.state = state;
		this.view = view;
		this.ctx = ctx;
		this.symtab = view.symtab;
		this.declRef = [decl];

		this.isFallible = false;
		this.countOverflowVariant = null;
		this.errorTypeName = null;
		this.errorTypeModuleName = null;
		this.returnTypeName = null;
		this.currentReturnType = null;
		this.currentClass = null;
		this.currentFunctionMutatesSelf = false;
		this.currentFunctionIsStatic = false;
		this.renderingMethodReceiver = false;
		this.renderingReadOnlyReceiver = false;
		this.renderingAssignTargetReceiver = false;
		this.discardingStatementSwitch = false;
		this.closureDepth = 0;
		this.matchBindDepth = 0;
		this.switchTempDepth = 0;
		this.scrutineeAliasRendered = [];
		this.scrutineeAliasName = [];
		this.scrutineeAliasIsOpt = [];
		this.scrutineeAliasExpr = [];
		this.inValueTypeMethod = false;
		this.valueTypeReceiverName = "self";
		this.thisBindingName = "self";

		this.substIds = [];
		this.substNames = [];
		this.mutatedIds = [];
		this.reassignedLocals = [];
		this.paramVarIds = [];
		this.paramDefaults = [];
		this.processArgsLocalIds = [];
		this.ownedNonCopyParamIds = [];
		this.optVecRefParamIds = [];
		this.structRefParamIds = [];
		this.escapingReadOnlyArrayParamIds = [];
		this.borrowedLoopVarIds = [];
		this.borrowedVecAliasIds = [];
		this.borrowedArrayElemIds = [];
		this.vecElemAliases = [];
		this.lastUseMoveIds = [];
		this.deadOptionLocalIds = [];
		this.sharedClosureArrays = [];
		this.sharedClosureScalars = [];
		this.captureOwnedStringCopies = [];
		this.f64AccumLocals = [];
		this.usedNames = [];
		this.argTypes = [];
		this.borrowedByteFields = [];
		this.narrowedOptionLocals = [];
		this.optionLocalIds = [];
		this.sortedMapBuilderLocalIds = [];
		this.widenedDynLocalIds = [];
		this.widenedDynLocalIfaces = [];
		this.closureBoxedIds = [];
		this.bareClosureLocalIds = [];
		this.nonEscapingClosureIds = [];
		this.emittingNonEscapingClosure = false;
		this.hoistedStaticReadKeys = [];
		this.hoistedStaticReadNames = [];
		this.hoistedStaticReadCopy = [];
		this.staticReadCounter = 0;
		this.renderingBorrowOnlyStatic = false;
		this.vecCapHintVarId = -1;
		this.vecCapHintExpr = null;
		this.knownVecMinLen = [];
		this.activeRangeBounds = [];
	}

	public function attachDecl(decl:RustDecl):Void {
		declRef[0] = decl;
	}

	/** Implements `RustDecl.RustExprHooks`. */
	public function hooks():RustExprHooks {
		final self = this;
		return {
			rawExpression: function(e:IrExpr):String {
				return self.rawExpression(e);
			},
			rawArrayLiteral: function(e:IrExpr):String {
				return self.rawArrayLiteral(e);
			},
			topLevelStatements: function(e:IrExpr):String {
				return self.topLevelStatements(e);
			},
			functionBody: function(cls:IrClassDecl, f:IrField, fn:IrFunc):Array<String> {
				return self.functionBody(cls, f, fn);
			},
			valueTypeConstructorBody: function(cls:IrClassDecl, f:IrField, fn:IrFunc):Array<String> {
				return self.valueTypeConstructorBody(cls, f, fn);
			},
			valueTypeFunctionBody: function(cls:IrClassDecl, f:IrField, fn:IrFunc, recv:String):Array<String> {
				return self.valueTypeFunctionBody(cls, f, fn, recv);
			},
			reserveName: function(name:String):Void {
				self.reserveName(name);
			},
			setArgType: function(name:String, ty:String):Void {
				self.setArgType(name, ty);
			},
			setFallible: function(fallible:Bool, errorName:Null<String>, errorMod:Null<String>, overflow:Null<String>):Void {
				self.isFallible = fallible;
				self.errorTypeName = errorName;
				self.errorTypeModuleName = errorMod;
				self.countOverflowVariant = overflow;
			},
			setReturnTypeName: function(name:String):Void {
				self.returnTypeName = name;
			},
			setReturnType: function(ty:Null<IrType>):Void {
				self.currentReturnType = ty;
			},
			setBorrowedByteFields: function(names:Array<String>):Void {
				self.setBorrowedByteFields(names);
			},
			clearLocalState: function():Void {
				self.clearLocalState();
			}
		};
	}

	/** Implements `RustPlaceBorrow.PlaceBorrowHost`. */
	public function placeBorrowHost():PlaceBorrowHost {
		final self = this;
		return {
			symtab: self.symtab,
			thisBindingName: self.thisBindingName,
			substIds: self.substIds,
			optionNarrowingCount: self.narrowedOptionLocals.length,
			sharedClosureArrays: self.sharedClosureArrays,
			sharedClosureScalars: self.sharedClosureScalars,
			closureBoxedIds: self.closureBoxedIds,
			captureOwnedStringCopies: self.captureOwnedStringCopies,
			f64AccumLocals: self.f64AccumLocals,
			stripWrap: function(e:IrExpr):IrExpr {
				return self.stripWrap(e);
			},
			isNullType: function(ty:IrType):Bool {
				return self.isNullType(ty);
			},
			isOwnedVecType: function(ty:IrType):Bool {
				return self.isOwnedVecType(ty);
			},
			isTypeCopy: function(ty:IrType):Bool {
				return self.isTypeCopy(ty);
			},
			usesHandleIdentity: function(cls:IrClassDecl):Bool {
				return self.usesHandleIdentity(cls);
			},
			receiverNeedsRcBorrow: function(subj:IrExpr):Bool {
				return self.receiverNeedsRcBorrow(subj);
			},
			isBorrowedExpression: function(subj:IrExpr):Bool {
				return self.isBorrowedExpression(subj);
			},
			readOnlyReceiverText: function(subj:IrExpr):String {
				return self.readOnlyReceiverText(subj);
			},
			narrowedSubject: function(e:IrExpr):Null<IrExpr> {
				return self.narrowedSubject(e);
			},
			localName: function(v:IrVar):String {
				return self.localName(v);
			},
			targetMentions: function(lhs:IrExpr, localId:Int):Bool {
				return self.targetMentions(lhs, localId);
			},
			renderExpr: function(e:IrExpr):String {
				return self.rawExpression(e);
			}
		};
	}

	/** Implements `RustLivenessMove.LivenessMoveHost`. */
	public function livenessMoveHost():LivenessMoveHost {
		final self = this;
		return {
			symtab: self.symtab,
			thisBindingName: self.thisBindingName,
			substIds: self.substIds,
			optionNarrowingCount: self.narrowedOptionLocals.length,
			sharedClosureArrays: self.sharedClosureArrays,
			sharedClosureScalars: self.sharedClosureScalars,
			closureBoxedIds: self.closureBoxedIds,
			captureOwnedStringCopies: self.captureOwnedStringCopies,
			f64AccumLocals: self.f64AccumLocals,
			mutatedIds: self.mutatedIds,
			paramVarIds: self.paramVarIds,
			ownedNonCopyParamIds: self.ownedNonCopyParamIds,
			borrowedLoopVarIds: self.borrowedLoopVarIds,
			borrowedVecAliasIds: self.borrowedVecAliasIds,
			borrowedArrayElemIds: self.borrowedArrayElemIds,
			lastUseMoveIds: self.lastUseMoveIds,
			deadOptionLocalIds: self.deadOptionLocalIds,
			reassignedLocals: self.reassignedLocals,
			stripWrap: function(e:IrExpr):IrExpr {
				return self.stripWrap(e);
			},
			isNullType: function(ty:IrType):Bool {
				return self.isNullType(ty);
			},
			isOwnedVecType: function(ty:IrType):Bool {
				return self.isOwnedVecType(ty);
			},
			isTypeCopy: function(ty:IrType):Bool {
				return self.isTypeCopy(ty);
			},
			usesHandleIdentity: function(cls:IrClassDecl):Bool {
				return self.usesHandleIdentity(cls);
			},
			receiverNeedsRcBorrow: function(subj:IrExpr):Bool {
				return self.receiverNeedsRcBorrow(subj);
			},
			isBorrowedExpression: function(subj:IrExpr):Bool {
				return self.isBorrowedExpression(subj);
			},
			readOnlyReceiverText: function(subj:IrExpr):String {
				return self.readOnlyReceiverText(subj);
			},
			narrowedSubject: function(e:IrExpr):Null<IrExpr> {
				return self.narrowedSubject(e);
			},
			localName: function(v:IrVar):String {
				return self.localName(v);
			},
			targetMentions: function(lhs:IrExpr, localId:Int):Bool {
				return self.targetMentions(lhs, localId);
			},
			renderExpr: function(e:IrExpr):String {
				return self.rawExpression(e);
			},
			isBorrowedLocal: function(v:IrVar):Bool {
				return self.isBorrowedLocal(v);
			},
			isBorrowedOptVecParamLocal: function(v:IrVar):Bool {
				return self.isBorrowedOptVecParamLocal(v);
			},
			isMapBackingReceiver: function(arr:IrExpr):Bool {
				return self.isMapBackingReceiver(arr);
			},
			hasStaticGuardOfNullable: function(arr:IrExpr):Bool {
				return self.hasStaticGuardOfNullable(arr);
			},
			getNullInnerType: function(ty:IrType):IrType {
				return self.getNullInnerType(ty);
			},
			isIntType: function(ty:IrType):Bool {
				return self.isIntType(ty);
			},
			isReadOnlyArrayType: function(ty:IrType):Bool {
				return self.isReadOnlyArrayType(ty);
			},
			isArrayClass: function(fullName:String):Bool {
				return fullName == "Array" || fullName == "std.ReadOnlyArray";
			},
			isCollectionEnum: function(subj:IrExpr):Bool {
				return switch (IrQueries.follow(subj.ty, self.symtab)) {
					case TEnum(fullName, _): fullName == "std.Result";
					case _: false;
				};
			},
			rustTypeOf: function(ty:IrType):String {
				return self.types.of(ty);
			},
			matchInterval: function(stmt:IrExpr):Null<{start:IrExpr, bound:IrExpr, body:Array<IrExpr>}> {
				return self.matchInterval(stmt);
			}
		};
	}

	// ------------------------------------------------------------------
	// State management
	// ------------------------------------------------------------------

	public function clearLocalState():Void {
		clearIntArray(substIds);
		clearIntStringPairs(substNames);
		clearIntArray(mutatedIds);
		clearIntArray(reassignedLocals);
		clearIntArray(paramVarIds);
		clearIntStringPairs(paramDefaults);
		clearIntArray(processArgsLocalIds);
		clearIntArray(ownedNonCopyParamIds);
		clearIntArray(optVecRefParamIds);
		clearIntArray(structRefParamIds);
		clearIntArray(escapingReadOnlyArrayParamIds);
		clearIntArray(borrowedLoopVarIds);
		clearIntArray(borrowedVecAliasIds);
		clearIntArray(borrowedArrayElemIds);
		while (vecElemAliases.length > 0) {
			vecElemAliases.pop();
		}
		clearIntArray(lastUseMoveIds);
		clearIntArray(deadOptionLocalIds);
		clearIntArray(sharedClosureArrays);
		clearIntArray(sharedClosureScalars);
		clearIntArray(captureOwnedStringCopies);
		clearIntArray(f64AccumLocals);
		clearStringArray(usedNames);
		clearStringPairs(argTypes);
		clearStringArray(borrowedByteFields);
		clearIntStringPairs(narrowedOptionLocals);
		clearIntArray(optionLocalIds);
		clearIntArray(sortedMapBuilderLocalIds);
		clearIntArray(widenedDynLocalIds);
		clearStringArray(widenedDynLocalIfaces);
		clearIntArray(closureBoxedIds);
		clearIntArray(bareClosureLocalIds);
		clearIntArray(nonEscapingClosureIds);
		emittingNonEscapingClosure = false;
		clearStringArray(hoistedStaticReadKeys);
		clearStringArray(hoistedStaticReadNames);
		while (hoistedStaticReadCopy.length > 0) hoistedStaticReadCopy.pop();
		staticReadCounter = 0;
		renderingBorrowOnlyStatic = false;
		vecCapHintVarId = -1;
		vecCapHintExpr = null;
		while (knownVecMinLen.length > 0) knownVecMinLen.pop();
		while (activeRangeBounds.length > 0) activeRangeBounds.pop();
		thisBindingName = "self";
		inValueTypeMethod = false;
		valueTypeReceiverName = "self";
		renderingMethodReceiver = false;
		renderingReadOnlyReceiver = false;
		renderingAssignTargetReceiver = false;
		discardingStatementSwitch = false;
		matchBindDepth = 0;
		switchTempDepth = 0;
		while (scrutineeAliasRendered.length > 0) scrutineeAliasRendered.pop();
		while (scrutineeAliasName.length > 0) scrutineeAliasName.pop();
		while (scrutineeAliasIsOpt.length > 0) scrutineeAliasIsOpt.pop();
		while (scrutineeAliasExpr.length > 0) scrutineeAliasExpr.pop();
	}

	public function reserveName(name:String):Void {
		if (usedNames.indexOf(name) < 0) {
			usedNames.push(name);
		}
	}

	public function setArgType(name:String, ty:String):Void {
		var i = 0;
		while (i < argTypes.length) {
			if (argTypes[i].key == name) {
				argTypes[i].value = ty;
				return;
			}
			i = i + 1;
		}
		argTypes.push({key: name, value: ty});
	}

	function argTypeOf(name:String):Null<String> {
		var i = 0;
		while (i < argTypes.length) {
			if (argTypes[i].key == name) {
				return argTypes[i].value;
			}
			i = i + 1;
		}
		return null;
	}

	public function setBorrowedByteFields(names:Array<String>):Void {
		clearStringArray(borrowedByteFields);
		for (n in names) {
			borrowedByteFields.push(n);
		}
	}

	// ------------------------------------------------------------------
	// Entry points for RustDecl
	// ------------------------------------------------------------------

	public function functionBody(cls:IrClassDecl, f:IrField, fn:IrFunc):Array<String> {
		clearLocalState();
		currentClass = cls;
		currentReturnType = fn.retTy;
		inValueTypeMethod = false;
		var useHandle = usesHandleIdentity(cls);
		thisBindingName = if (useHandle) {
			f.name == "new" ? "__this" : "this";
		} else {
			"self";
		};
		currentFunctionMutatesSelf = !f.isStatic && isMutatingMethod(fn);
		currentFunctionIsStatic = f.isStatic;
		recordParamDefaults(f, fn);

		var decl = declRef[0];
		for (arg in fn.args) {
			paramVarIds.push(arg.id);
			reserveName(RustImports.toSnakeCase(arg.name));
			if (isNullType(arg.ty) || StringTools.startsWith(types.of(arg.ty), "Option<")) {
				if (optionLocalIds.indexOf(arg.id) < 0) {
					optionLocalIds.push(arg.id);
				}
			}
			if (!isTypeCopy(arg.ty)) {
				ownedNonCopyParamIds.push(arg.id);
			}
			if (f.isStatic && decl != null && decl.ownership != null && fn.body != null) {
				var own = decl.ownership;
				var mutated = own.argIsMutated(fn.body, arg.name);
				if (!mutated) {
					if (decl.isNullArrayParamType(arg.ty)
						&& types.of(arg.ty).indexOf("DefineEntry") < 0
						&& own.isReadOnlyNullArrayParam(cls, f, fn.body, arg.name, true, false)) {
						optVecRefParamIds.push(arg.id);
					} else if (RustOwnershipSummary.isReadOnlyArrayParamType(arg.ty)
						&& own.isEscapingReadOnlyArrayParam(cls, f, fn.body, arg.name, true, false)) {
						escapingReadOnlyArrayParamIds.push(arg.id);
					} else if (decl.isStructRefCandidateType(arg.ty)
						&& !isNullType(arg.ty)
						&& !decl.isPlainClassHandleOrNull(arg.ty)
						&& !isArrayType(arg.ty)
						&& !isStringType(arg.ty)
						&& own.isReadOnlyStructParam(cls, f, fn.body, arg.name, true, false)) {
						structRefParamIds.push(arg.id);
					}
				}
			}
		}

		if (fn.body == null) {
			return [];
		}

		scanMutations(fn.body);
		LoopCounterGuard.prepare(fn.body, symtab);
		var lines = emitBodyStatements(fn.body, true);
		return lines;
	}

	public function valueTypeConstructorBody(cls:IrClassDecl, f:IrField, fn:IrFunc):Array<String> {
		clearLocalState();
		currentClass = cls;
		currentReturnType = fn.retTy;
		inValueTypeMethod = true;
		valueTypeReceiverName = "self";
		thisBindingName = "self";
		recordParamDefaults(f, fn);
		for (arg in fn.args) {
			paramVarIds.push(arg.id);
			reserveName(RustImports.toSnakeCase(arg.name));
			if (isNullType(arg.ty) || StringTools.startsWith(types.of(arg.ty), "Option<")) {
				if (optionLocalIds.indexOf(arg.id) < 0) {
					optionLocalIds.push(arg.id);
				}
			}
		}
		if (fn.body == null) {
			return ["Self {}"];
		}
		scanMutations(fn.body);
		return emitBodyStatements(fn.body, true);
	}

	public function valueTypeFunctionBody(cls:IrClassDecl, f:IrField, fn:IrFunc, receiverName:String):Array<String> {
		clearLocalState();
		currentClass = cls;
		currentReturnType = fn.retTy;
		inValueTypeMethod = true;
		valueTypeReceiverName = receiverName;
		thisBindingName = receiverName;
		currentFunctionMutatesSelf = !f.isStatic && isMutatingMethod(fn);
		currentFunctionIsStatic = f.isStatic;
		recordParamDefaults(f, fn);
		for (arg in fn.args) {
			paramVarIds.push(arg.id);
			reserveName(RustImports.toSnakeCase(arg.name));
			if (isNullType(arg.ty) || StringTools.startsWith(types.of(arg.ty), "Option<")) {
				if (optionLocalIds.indexOf(arg.id) < 0) {
					optionLocalIds.push(arg.id);
				}
			}
		}
		if (fn.body == null) {
			return [];
		}
		scanMutations(fn.body);
		return emitBodyStatements(fn.body, true);
	}

	public function topLevelStatements(e:IrExpr):String {
		var lines = emitBodyStatements(e, false);
		return lines.join("\n");
	}

	public function rawExpression(e:IrExpr):String {
		return emitExpr(e, false);
	}

	public function rawArrayLiteral(e:IrExpr):String {
		return switch (stripWrap(e).kind) {
			case EArrayDecl(elements):
				var items:Array<String> = [];
				for (el in elements) {
					items.push(emitExpr(el, false));
				}
				"vec![" + items.join(", ") + "]";
			case _:
				rawExpression(e);
		};
	}

	// ------------------------------------------------------------------
	// Statement lowering
	// ------------------------------------------------------------------

	function emitBodyStatements(body:IrExpr, allowImplicitReturn:Bool):Array<String> {
		var rawStmts = switch (body.kind) {
			case EBlock(list): list;
			case _: [body];
		};

		// DeadInitializerMatchFusion AST pass.
		var stmts = DeadInitializerMatchFusion.fuseDeadInitializerMatch(rawStmts, stripWrap);
		var out:Array<String> = [];
		var savedKnownVecLen = knownVecMinLen.length;
		var i = 0;
		var returnsUnit = currentReturnType == null || isVoidType(currentReturnType);
		while (i < stmts.length) {
			var s = stmts[i];
			var isLast = i == stmts.length - 1;
			var savedCapId = vecCapHintVarId;
			var savedCapExpr = vecCapHintExpr;
			vecCapHintVarId = -1;
			vecCapHintExpr = null;
			if (i + 1 < stmts.length) {
				var capHint = RustLivenessMove.inferVecCapacityHint(livenessMoveHost(), stmts[i], stmts[i + 1]);
				if (capHint != null) {
					vecCapHintVarId = capHint.varId;
					vecCapHintExpr = capHint.expr;
				}
				var fillHint = matchConstantZeroFillLen(stmts[i], stmts[i + 1]);
				if (fillHint != null && !stmtsMayShrinkVec(stmts, i + 2, fillHint.varId)) {
					if (vecCapHintVarId < 0) {
						vecCapHintVarId = fillHint.varId;
						vecCapHintExpr = Std.string(fillHint.len);
					}
					knownVecMinLen.push({varId: fillHint.varId, minLen: fillHint.len});
				}
			}

			if (isLast && allowImplicitReturn && !returnsUnit) {
				var tail = emitTailExpr(s);
				if (tail.length > 0) {
					var tailTrim = StringTools.ltrim(tail);
					if ((tail.indexOf(".borrow()[") >= 0 || tail.indexOf(".borrow_mut().") >= 0)
						&& !StringTools.startsWith(tailTrim, "return ")
						&& !StringTools.startsWith(tailTrim, "if ")
						&& !StringTools.startsWith(tailTrim, "let ")
						&& !StringTools.startsWith(tailTrim, "match ")
						&& !StringTools.startsWith(tailTrim, "{")) {
						out.push("let __ret = " + tail + ";");
						out.push("__ret");
					} else {
						out.push(tail);
					}
				}
			} else {
				var stmtLines = emitStmt(s);
				for (line in stmtLines) {
					out.push(line);
				}
			}
			vecCapHintVarId = savedCapId;
			vecCapHintExpr = savedCapExpr;
			i = i + 1;
		}
		while (knownVecMinLen.length > savedKnownVecLen) knownVecMinLen.pop();

		// Wrap fallible body return in Ok(...) if not already returning early.
		if (isFallible && allowImplicitReturn && returnsUnit && !bodyAlwaysReturns(stmts)) {
			out.push("Ok(())");
		}
		return out;
	}

	function isUnwrappedStringAbstractBlock(e:IrExpr):Bool {
		return switch (stripWrap(e).kind) {
			case EBlock(stmts) if (stmts.length >= 2):
				switch (stmts[0].kind) {
					case EVar(v, init) if (v.name == "this" && init != null):
						switch (IrQueries.follow(stripWrap(init).ty, symtab)) {
							case TAbstract(fn, _, _):
								var ad = symtab.findAbstract(fn);
								ad != null && RustType.isValueTypeAbstract(ad) && isStringType(ad.underlying);
							case _: false;
						}
					case _: false;
				}
			case _: false;
		};
	}

	function emitTailExpr(e:IrExpr):String {
		return switch (e.kind) {
			case EReturn(val):
				if (returnBreakLabel != null) {
					if (val == null) {
						return "()";
					}
					var br = returnBreakType != null ? coerceExpr(val, returnBreakType) : emitExpr(val, false);
					return br;
				}
				if (val == null) {
					return isFallible ? "Ok(())" : "()";
				}
				if (currentReturnType != null && !isNullType(currentReturnType) && isNullLiteral(val)) {
					return "unreachable!()";
				}
				var retHoists = collectHoistedStaticReads(val);
				var retDecls:Array<String> = [];
				if (retHoists.length > 0) {
					retDecls = pushStaticReadHoists(retHoists);
				}
				var rendered = currentReturnType != null ? coerceExpr(val, currentReturnType) : emitExpr(val, false);
				if (retHoists.length > 0) {
					popStaticReadHoists(retHoists.length);
				}
				if (currentReturnType != null && !isNullType(currentReturnType) && (isFloatType(currentReturnType) || isIntType(currentReturnType))) {
					var valInner = stripWrap(val);
					var valTy = switch (valInner.kind) {
						case ELocal(lv): lv.ty;
						case _: valInner.ty;
					};
					switch (IrQueries.follow(valTy, symtab)) {
						case TAbstract(absFullName, _, _):
							var absDecl = symtab.findAbstract(absFullName);
							if (absDecl != null && RustType.isValueTypeAbstract(absDecl) && !StringTools.endsWith(rendered, ".0")) {
								rendered = "(" + rendered + ").0";
							}
						case _:
					}
				}
				if (!inValueTypeMethod && currentReturnType != null && !isNullType(currentReturnType) && rendered.indexOf("let mut this") >= 0) {
					switch (currentReturnType) {
						case TAbstract(absFullName, _, _):
							var absDecl = symtab.findAbstract(absFullName);
							if (absDecl != null && RustType.isValueTypeAbstract(absDecl)) {
								var absMod = types.moduleOf(absFullName);
								if (absMod.length > 0 && absMod != imports.selfModule) {
									imports.requireType(absMod, absDecl.name);
								}
								var absEmitted = RustImports.declarationName(absMod, absDecl.name);
								if (!StringTools.startsWith(rendered, absEmitted + "(")) {
									rendered = absEmitted + "(" + rendered + ")";
								}
							}
						case _:
					}
				}
				var retFinal = if (retDecls.length > 0) {
					retDecls.join("\n") + "\n" + rendered;
				} else {
					rendered;
				};
				if (isFallible) {
					var retInner = retDecls.length > 0 ? "{\n" + retFinal + "\n}" : retFinal;
					if (retInner.indexOf(".borrow()") >= 0) {
						"{\nlet __ok = " + retInner + ";\nOk(__ok)\n}";
					} else {
						"Ok(" + retInner + ")";
					}
				} else {
					retFinal;
				};
			case EVar(_, _) | EWhile(_, _, _) | ERangeFor(_, _, _, _):
				var lines = emitStmt(e);
				lines.join("\n");
			case ESwitch(subj, cases, def, _):
				var sw = emitSwitch(subj, cases, def, false, currentReturnType);
				if (isFallible) "Ok(" + sw + ")" else sw;
			case EIf(cond, thenB, elseB):
				var iff = emitIf(cond, thenB, elseB, false, currentReturnType, currentReturnType != null && !isNullType(currentReturnType));
				if (isFallible) "Ok(" + iff + ")" else iff;
			case EBlock(_):
				var blk = emitBlockLines(e, true, currentReturnType).join("\n");
				var retVal = blk;
				if (currentReturnType != null && !isNullType(currentReturnType) && blk.indexOf("let mut this") >= 0) {
					switch (currentReturnType) {
						case TAbstract(absFullName, _, _):
							var absDecl = symtab.findAbstract(absFullName);
							if (absDecl != null && RustType.isValueTypeAbstract(absDecl)) {
								var absMod = types.moduleOf(absFullName);
								if (absMod.length > 0 && absMod != imports.selfModule) {
									imports.requireType(absMod, absDecl.name);
								}
								retVal = RustImports.declarationName(absMod, absDecl.name) + "({\n" + blk + "\n})";
							}
						case _:
					}
				}
				if (isFallible) "Ok({\n" + retVal + "\n})" else retVal;
			case _:
				if (currentReturnType != null && !isNullType(currentReturnType) && isNullLiteral(e)) {
					return "unreachable!()";
				}
				var tailHoists = collectHoistedStaticReads(e);
				var tailDecls:Array<String> = [];
				if (tailHoists.length > 0) {
					tailDecls = pushStaticReadHoists(tailHoists);
				}
				var rendered = currentReturnType != null ? coerceExpr(e, currentReturnType) : emitExpr(e, false);
				if (tailHoists.length > 0) {
					popStaticReadHoists(tailHoists.length);
				}
				if (currentReturnType != null && !isNullType(currentReturnType) && (isFloatType(currentReturnType) || isIntType(currentReturnType))) {
					var eInner = stripWrap(e);
					var eTy = switch (eInner.kind) {
						case ELocal(lv): lv.ty;
						case _: eInner.ty;
					};
					switch (IrQueries.follow(eTy, symtab)) {
						case TAbstract(absFullName, _, _):
							var absDecl = symtab.findAbstract(absFullName);
							if (absDecl != null && RustType.isValueTypeAbstract(absDecl) && !StringTools.endsWith(rendered, ".0")) {
								rendered = "(" + rendered + ").0";
							}
						case _:
					}
				}
				var tailFinal = if (tailDecls.length > 0) {
					tailDecls.join("\n") + "\n" + rendered;
				} else {
					rendered;
				};
				if (isFallible) {
					var tailInner = tailDecls.length > 0 ? "{\n" + tailFinal + "\n}" : tailFinal;
					if (tailInner.indexOf(".borrow()") >= 0) {
						"{\nlet __ok = " + tailInner + ";\nOk(__ok)\n}";
					} else {
						"Ok(" + tailInner + ")";
					}
				} else {
					tailFinal;
				};
		};
	}

	function emitStmt(e:IrExpr):Array<String> {
		var node = stripWrap(e);
		var stmtHoists:Array<{ key:String, cls:IrClassDecl, sf:IrField, staticName:String, isCopy:Bool }> = switch (node.kind) {
			case EBlock(_) | EWhile(_, _, _) | ERangeFor(_, _, _, _) | EIf(_, _, _) | ESwitch(_, _, _, _) | ETry(_, _): [];
			case _: collectHoistedStaticReads(node);
		};
		if (stmtHoists.length > 0) {
			var hDecls = pushStaticReadHoists(stmtHoists);
			var body = emitStmtInner(node);
			popStaticReadHoists(stmtHoists.length);
			return hDecls.concat(body);
		}
		return emitStmtInner(node);
	}

	function emitStmtInner(node:IrExpr):Array<String> {
		var e = node;
		return switch (node.kind) {
			case EBlock(stmts):
				var lines:Array<String> = [];
				for (st in stmts) {
					for (l in emitStmt(st)) {
						lines.push(l);
					}
				}
				lines;
			case EVar(v, init):
				[emitVarDecl(v, init)];
			case EIf(cond, thenB, elseB):
				[emitIf(cond, thenB, elseB, true)];
			case EWhile(cond, body, isDoWhile):
				[emitWhile(cond, body, isDoWhile)];
			case ERangeFor(iterVar, startExpr, endExpr, body):
				[emitRangeFor(iterVar, startExpr, endExpr, body)];
			case ESwitch(subj, cases, def, _):
				var prev = discardingStatementSwitch;
				discardingStatementSwitch = true;
				var code = emitSwitch(subj, cases, def, true);
				discardingStatementSwitch = prev;
				[code];
			case EReturn(value):
				[emitReturn(value)];
			case EBreak:
				["break;"];
			case EContinue:
				["continue;"];
			case EThrow(value):
				[emitThrow(value)];
			case ETry(body, catches):
				[emitTry(body, catches)];
			case _:
				var exprText = emitExpr(e, true);
				if (exprText.length == 0 || exprText == "()") [] else [exprText + ";"];
		};
	}

	function unwrapReturnValue(e:IrExpr):IrExpr {
		return switch (stripWrap(e).kind) {
			case EReturn(rv) if (rv != null): unwrapReturnValue(rv);
			case _: e;
		};
	}

	function emitVarDecl(v:IrVar, init:Null<IrExpr>):String {
		var name = localName(v);
		reserveName(name);
		var isMut = v.isMutable || mutatedIds.indexOf(v.id) >= 0 || reassignedLocals.indexOf(v.id) >= 0;
		var mutKw = isMut ? "mut " : "";
		var tyStr = types.of(v.ty);
		var initExpr = init == null ? null : unwrapReturnValue(init);
		var initText = if (initExpr == null) {
			defaultValueForType(v.ty);
		} else if (isErrorType(v.ty) && isOptionExpr(initExpr) && !isNullLiteral(initExpr)) {
			emitExpr(initExpr, false);
		} else {
			coerceExpr(initExpr, v.ty);
		};
		if (v.id == vecCapHintVarId && vecCapHintExpr != null && (initText == "Vec::new()" || initText == "vec![]")) {
			initText = "Vec::with_capacity(" + vecCapHintExpr + ")";
		}
		if (init != null
			&& !StringTools.endsWith(initText, ".clone()")
			&& !(StringTools.startsWith(initText, "({ let __v = ") && StringTools.endsWith(initText, "; __v })"))
			&& !(StringTools.startsWith(initText, "({ let __handle_read = ") && StringTools.endsWith(initText, "; __handle_read })"))
			&& !(StringTools.startsWith(initText, "(match ") && StringTools.endsWith(initText, "unreachable!() })"))) {
			var initIsVecField = switch (stripWrap(init).kind) {
				case EField(_, _, false): isArrayType(init.ty) && !isNullType(init.ty);
				case _: false;
			};
			if (initIsVecField) {
				initText = initText + ".clone()";
			}
		}
		if (isNullType(v.ty) || StringTools.startsWith(tyStr, "Option<") || (init != null && isOptionExpr(init) && !StringTools.startsWith(initText, "(match &") && !StringTools.startsWith(initText, "match &") && !StringTools.startsWith(initText, "UString::from("))) {
			if (optionLocalIds.indexOf(v.id) < 0) {
				optionLocalIds.push(v.id);
			}
		} else {
			optionLocalIds.remove(v.id);
		}
		if (init != null) {
			switch (stripWrap(init).kind) {
				case ECall(callee, cArgs):
					if (cArgs.length == 0) {
						switch (stripWrap(callee).kind) {
							case ETypeExpr(fn) if (fn == "std.Process.args" || fn == "Process.args"):
								if (processArgsLocalIds.indexOf(v.id) < 0) {
									processArgsLocalIds.push(v.id);
								}
							case _:
						}
					}
					var isMapBldCall = switch (stripWrap(callee).kind) {
						case EField(_, mn, _): mn == "sortedTableMapBuilder" || mn == "sorted_table_map_builder" || mn == "mapBuilder" || mn == "builder";
						case ETypeExpr(fn): fn.indexOf("sortedTableMapBuilder") >= 0 || fn.indexOf("sorted_table_map_builder") >= 0 || fn.indexOf("SortedMapTable.builder") >= 0 || fn.indexOf("mapBuilder") >= 0;
						case _: false;
					};
					if (isMapBldCall && sortedMapBuilderLocalIds.indexOf(v.id) < 0) {
						sortedMapBuilderLocalIds.push(v.id);
					}
				case EArray(arrExpr, idxExpr):
					if (!isTypeCopy(v.ty) && !isStringType(v.ty) && !isBytesType(v.ty) && !isOwnedVecType(v.ty) && !isNullType(v.ty) && !isNullType(arrExpr.ty) && !isOptionExpr(arrExpr)) {
						var isValStruct = switch (view.follow(v.ty)) {
							case TClass(clsName, _):
								var aCls = symtab.findClass(clsName);
								aCls != null && !usesHandleIdentity(aCls);
							case TAnon(_): true;
							case _: false;
						};
						if (isValStruct) {
							vecElemAliases.push({localId: v.id, arrExpr: arrExpr, idxExpr: idxExpr});
						}
					}
				case _:
			}
		}
		if (init != null && nonEscapingClosureIds.indexOf(v.id) >= 0) {
			switch (stripWrap(init).kind) {
				case EFunction(stackFunc):
					var prevStack = emittingNonEscapingClosure;
					emittingNonEscapingClosure = true;
					var stackClosureText = emitClosure(stackFunc);
					emittingNonEscapingClosure = prevStack;
					return "let mut " + name + " = " + stackClosureText + ";";
				case _:
			}
		}
		if (init != null) {
			switch (stripWrap(init).kind) {
				case EFunction(func):
					if (func.body != null && exprMentionsLocal(func.body, v.id) && StringTools.startsWith(tyStr, "Rc<RefCell<")) {
						var slotName = "__" + name + "_slot";
						var selfRefName = "__" + name + "_self";
						var closureParams:Array<String> = [];
						var closureArgTys:Array<String> = [];
						var closureArgNames:Array<String> = [];
						var recArgWraps:Array<String> = [];
						var recExpArgTys = switch (view.follow(v.ty)) {
							case TFn(ea, _): ea;
							case _: null;
						};
						var boundIds:Array<Int> = [v.id];
						var rai = 0;
						for (arg in func.args) {
							var argTyStr = if (recExpArgTys != null && rai < recExpArgTys.length && isNullType(arg.ty) && !isNullType(recExpArgTys[rai].ty)) {
								recArgWraps.push("let " + localName(arg) + " = Some(" + localName(arg) + ");");
								types.of(recExpArgTys[rai].ty, true);
							} else {
								types.of(arg.ty, true);
							};
							closureParams.push(localName(arg) + ": " + argTyStr);
							closureArgTys.push(argTyStr);
							closureArgNames.push(localName(arg));
							boundIds.push(arg.id);
							rai = rai + 1;
						}
						var freeVars:Array<IrVar> = [];
						var freeIds:Array<Int> = [];
						walkExpr(func.body, function(e) {
							switch (e.kind) {
								case EVar(lv, _): if (boundIds.indexOf(lv.id) < 0) boundIds.push(lv.id);
								case ERangeFor(iv, _, _, _): if (boundIds.indexOf(iv.id) < 0) boundIds.push(iv.id);
								case ETry(_, catches): for (c in catches) if (boundIds.indexOf(c.local.id) < 0) boundIds.push(c.local.id);
								case EFunction(innerFn): for (ia in innerFn.args) if (boundIds.indexOf(ia.id) < 0) boundIds.push(ia.id);
								case _:
							}
						});
						var recCapturesThis = false;
						walkExpr(func.body, function(e) {
							switch (e.kind) {
								case EConst(ICThis):
									recCapturesThis = true;
								case ELocal(lv):
									if (boundIds.indexOf(lv.id) < 0 && freeIds.indexOf(lv.id) < 0) {
										freeIds.push(lv.id);
										freeVars.push(lv);
									}
								case _:
							}
						});
						var recMutatedIds:Array<Int> = [];
						walkExpr(func.body, function(e) {
							switch (e.kind) {
								case EBinOp(BOAssign, lhs, _) | EBinOp(BOAssignOp(_), lhs, _):
									var rid = rootLocalId(lhs);
									if (rid >= 0 && boundIds.indexOf(rid) < 0 && recMutatedIds.indexOf(rid) < 0) recMutatedIds.push(rid);
								case EUnOp(UOIncrement, _, op) | EUnOp(UODecrement, _, op):
									var rid = rootLocalId(op);
									if (rid >= 0 && boundIds.indexOf(rid) < 0 && recMutatedIds.indexOf(rid) < 0) recMutatedIds.push(rid);
								case ECall(callee, _):
									switch (stripWrap(callee).kind) {
										case EField(subj, mn, false):
											if (mn == "push" || mn == "pop" || mn == "shift" || mn == "unshift"
												|| mn == "reverse" || mn == "insert" || mn == "remove" || mn == "removeAt"
												|| mn == "sort" || mn == "resize" || mn == "splice" || mn == "add"
												|| mn == "addByte" || mn == "addChar" || mn == "addSub" || mn == "clear"
												|| mn == "set" || mn == "put" || mn == "update" || mn == "blit" || mn == "fill") {
												var rid = rootLocalId(subj);
												if (rid >= 0 && boundIds.indexOf(rid) < 0 && recMutatedIds.indexOf(rid) < 0) recMutatedIds.push(rid);
											}
										case _:
									}
								case _:
							}
						});
						var recPreamble:Array<String> = [];
						var recInnerBindings:Array<String> = [];
						var recThisCloned = false;
						var recRemovedParamIds:Array<Int> = [];
						var recTempBoxedIds:Array<Int> = [];
						for (fv in freeVars) {
							var nm = localName(fv);
							var fvCls = classOfType(fv.ty);
							var fvIsHandle = fvCls != null && usesHandleIdentity(fvCls) && !isNullType(fv.ty);
							var isParamRef = paramVarIds.indexOf(fv.id) >= 0;
							var isRecMut = recMutatedIds.indexOf(fv.id) >= 0;
							var recLet = isRecMut ? "let mut " : "let ";
							if (closureBoxedIds.indexOf(fv.id) >= 0 || fvIsHandle || (fv.name == "this" && !isNullType(fv.ty))) {
								imports.require("std::rc::Rc");
								if (fv.name == "this") {
									recThisCloned = true;
									recPreamble.push(recLet + nm + " = Rc::clone(" + (isParamRef ? "" : "&") + nm + ");");
								} else {
									recPreamble.push(recLet + nm + " = Rc::clone(&" + nm + ");");
								}
							} else if (isStringType(fv.ty) && !isNullType(fv.ty) && isParamRef) {
								imports.requireType("runtime.UString", "UString");
								recPreamble.push("let __cap_" + nm + " = " + nm + ".to_ustring();");
								recInnerBindings.push(recLet + nm + " = __cap_" + nm + ".as_ustr();");
							} else if (isArrayType(fv.ty) && !isNullType(fv.ty) && isParamRef) {
								imports.require("std::rc::Rc");
								imports.require("std::cell::RefCell");
								recPreamble.push("let " + nm + " = Rc::new(RefCell::new(" + nm + ".to_vec()));");
								if (closureBoxedIds.indexOf(fv.id) < 0) {
									closureBoxedIds.push(fv.id);
									recTempBoxedIds.push(fv.id);
								}
								recRemovedParamIds.push(fv.id);
								paramVarIds.remove(fv.id);
							} else if (!isTypeCopy(fv.ty)) {
								recPreamble.push(recLet + nm + " = " + nm + ".clone();");
							}
						}
						if (recCapturesThis && !recThisCloned) {
							imports.require("std::rc::Rc");
							var recThisName = thisBindingName;
							var recThisBorrow = (closureDepth > 0 || recThisName == "__this") ? "&" : "";
							recPreamble.push("let " + recThisName + " = Rc::clone(" + recThisBorrow + recThisName + ");");
						}
						var prevRecRet = currentReturnType;
						var savedRecSubstLen = substNames.length;
						for (fv in freeVars) {
							var nm = localName(fv);
							var fvCls = classOfType(fv.ty);
							var fvIsHandle = fvCls != null && usesHandleIdentity(fvCls) && !isNullType(fv.ty);
							var isParamRef = paramVarIds.indexOf(fv.id) >= 0;
							if (recRemovedParamIds.indexOf(fv.id) < 0 && recMutatedIds.indexOf(fv.id) < 0 && !isTypeCopy(fv.ty) && !fvIsHandle && closureBoxedIds.indexOf(fv.id) < 0 && !(isStringType(fv.ty) && !isNullType(fv.ty) && isParamRef) && !(fv.name == "this" && !isNullType(fv.ty))) {
								substNames.push({key: fv.id, value: nm + ".clone()"});
							}
						}
						currentReturnType = func.retTy;
						var savedRecParamIdsLen = paramVarIds.length;
						for (arg in func.args) {
							if (isStringType(arg.ty) && !isNullType(arg.ty) && paramVarIds.indexOf(arg.id) < 0) {
								paramVarIds.push(arg.id);
							}
							if (isNullType(arg.ty) || StringTools.startsWith(types.of(arg.ty, true), "Option<")) {
								if (optionLocalIds.indexOf(arg.id) < 0) {
									optionLocalIds.push(arg.id);
								}
							}
						}
						closureDepth = closureDepth + 1;
						var bodyLines = emitBlockLines(func.body, !isVoidType(func.retTy), !isVoidType(func.retTy) ? func.retTy : null);
						closureDepth = closureDepth - 1;
						for (tbid in recTempBoxedIds) {
							closureBoxedIds.remove(tbid);
						}
						paramVarIds.resize(savedRecParamIdsLen);
						for (rpid in recRemovedParamIds) {
							if (paramVarIds.indexOf(rpid) < 0) {
								paramVarIds.push(rpid);
							}
						}
						currentReturnType = prevRecRet;
						substNames.resize(savedRecSubstLen);
						var shadowLine = "let " + name + ": " + tyStr + " = { let __s = Rc::clone(&" + selfRefName + "); Rc::new(RefCell::new(move |" + closureParams.join(", ") + "| { if let Some(__f) = __s.get() { __f(" + closureArgNames.join(", ") + ") } else { unreachable!() } })) };";
						var allBody:Array<String> = [shadowLine];
						for (rw in recArgWraps) {
							allBody.push(rw);
						}
						for (ib in recInnerBindings) {
							allBody.push(ib);
						}
						for (bl in bodyLines) {
							allBody.push(bl);
						}
						var hasRefInTy = tyStr.indexOf("+ '_>>") >= 0 || tyStr.indexOf("+ '_>") >= 0;
						var fnLifetime = hasRefInTy ? " + '_" : " + 'static";
						var innerFnTy = "Box<dyn Fn(" + closureArgTys.join(", ") + ") -> " + types.of(func.retTy, false) + fnLifetime + ">";
						var outerRefName = "__" + name + "_outer";
						var fnBindName = "__" + name + "_fn";
						var recWrapOpen = recPreamble.length > 0 ? "{\n        " + recPreamble.join("\n        ") + "\n        " : "";
						var recWrapClose = recPreamble.length > 0 ? "\n    }" : "";
						return "let " + slotName + ": Rc<std::cell::OnceCell<" + innerFnTy + ">> = Rc::new(std::cell::OnceCell::new());\n"
							+ "    let " + selfRefName + " = Rc::clone(&" + slotName + ");\n"
							+ "    let " + outerRefName + " = Rc::clone(&" + slotName + ");\n"
							+ "    let " + fnBindName + ": " + innerFnTy + " = Box::new(" + recWrapOpen + "move |" + closureParams.join(", ") + "| -> " + types.of(func.retTy, false) + " {\n"
							+ indentLines(allBody, "        ") + "\n"
							+ "    }" + recWrapClose + ");\n"
							+ "    let _ = " + slotName + ".set(" + fnBindName + ");\n"
							+ "    let " + mutKw + name + ": " + tyStr + " = Rc::new(RefCell::new(move |" + closureParams.join(", ") + "| {\n"
							+ "        if let Some(__f) = " + outerRefName + ".get() { __f(" + closureArgNames.join(", ") + ") } else { unreachable!() }\n"
							+ "    }));";
					}
					if (!StringTools.startsWith(initText, "Rc::new(") && !StringTools.startsWith(initText, "Some(Rc::new(")) {
						if (bareClosureLocalIds.indexOf(v.id) < 0) {
							bareClosureLocalIds.push(v.id);
						}
					}
				default:
			}
		}
		if (init != null && !isTypeCopy(v.ty) && !StringTools.endsWith(initText, ".clone()")) {
			switch (stripWrap(init).kind) {
				case ELocal(lv):
					var isBorrowedStr = isStringType(lv.ty) && !isNullType(lv.ty) && paramVarIds.indexOf(lv.id) >= 0;
					var isBorrowedArr = isArrayType(lv.ty) && !isNullType(lv.ty) && paramVarIds.indexOf(lv.id) >= 0;
					if (!isBorrowedStr && !isBorrowedArr && initText == localName(lv)) {
						initText = initText + ".clone()";
					}
				case _:
			}
		}
		if (init != null) {
			var dynIface:Null<String> = null;
			switch (stripWrap(init).kind) {
				case EArrayDecl(elems) if (elems.length > 1):
					dynIface = findCommonInterfaceForElements(elems);
				case EArray(arrExpr, _):
					dynIface = widenedDynIfaceOf(arrExpr);
				case ELocal(_):
					dynIface = widenedDynIfaceOf(init);
				case EIf(_, _, elseB) if (elseB != null):
					switch (IrQueries.follow(innerNonNull(elseB.ty), symtab)) {
						case TInterface(ifFull, _): dynIface = ifFull;
						case _:
					}
				case _:
			}
			if (dynIface != null) {
				var wIdx = widenedDynLocalIds.indexOf(v.id);
				if (wIdx >= 0) {
					widenedDynLocalIfaces[wIdx] = dynIface;
				} else {
					widenedDynLocalIds.push(v.id);
					widenedDynLocalIfaces.push(dynIface);
				}
			}
		}
		if (closureBoxedIds.indexOf(v.id) >= 0) {
			imports.require("std::rc::Rc");
			imports.require("std::cell::RefCell");
			return "let " + name + ": Rc<RefCell<" + tyStr + ">> = Rc::new(RefCell::new(" + initText + "));";
		}
		if (initText == "None" && !StringTools.startsWith(tyStr, "Option<")) {
			tyStr = "Option<" + tyStr + ">";
			if (optionLocalIds.indexOf(v.id) < 0) {
				optionLocalIds.push(v.id);
			}
		}
		var needsInferAnnot = (initText == "Vec::new()" || initText == "vec![]" || StringTools.startsWith(initText, "Vec::with_capacity(") || initText == "None" || initText == "SortedMapTable::builder()" || initText == "SortedSetTable::builder()")
			&& tyStr.length > 0 && tyStr != "()" && tyStr != "_" && tyStr.indexOf("()") < 0 && tyStr.indexOf("dyn ") < 0;
		if (init == null && initText == "Default::default()" && tyStr.length > 0 && tyStr != "()" && tyStr != "_") {
			return "let " + mutKw + name + ": " + tyStr + ";";
		}
		if (init != null && (isNullType(v.ty) || optionLocalIds.indexOf(v.id) >= 0) && !StringTools.startsWith(initText, "Some(") && initText != "None") {
			var isExpectErrInit = switch (init.kind) {
				case ECall(callee, _):
					switch (callee.kind) {
						case ETypeExpr("Test.expectErr"): true;
						default: false;
					}
				default: false;
			};
			if (isExpectErrInit) {
				initText = "Some(" + initText + ")";
			}
		}
		if (init != null && (isNullType(v.ty) || optionLocalIds.indexOf(v.id) >= 0) && StringTools.startsWith(initText, "if ") && !StringTools.startsWith(initText, "Some(")) {
			var elseIdx = initText.lastIndexOf("} else {");
			if (elseIdx > 0) {
				var afterElse = StringTools.trim(initText.substr(elseIdx + 8));
				if (StringTools.startsWith(afterElse, "unreachable!()")) {
					var beforeElse = StringTools.trim(initText.substr(0, elseIdx));
					var thenBrace = beforeElse.indexOf(" {\n");
					if (thenBrace >= 0) {
						thenBrace += 2;
					} else {
						thenBrace = beforeElse.lastIndexOf(" {");
						if (thenBrace >= 0) thenBrace += 1;
					}
					var thenBody = thenBrace >= 0 ? StringTools.trim(beforeElse.substr(thenBrace + 1)) : "";
					var lastNl = beforeElse.lastIndexOf("\n");
					var thenLastLine = lastNl >= 0 ? StringTools.trim(beforeElse.substr(lastNl + 1)) : beforeElse;
					if (!StringTools.startsWith(thenBody, "Some(") && thenBody != "None" && !StringTools.startsWith(thenLastLine, "Some(") && thenLastLine != "None") {
						var optRebuilt:Null<String> = switch (stripWrap(init).kind) {
							case EIf(ifC, ifT, ifE) if (ifE != null):
								emitIf(ifC, ifT, ifE, false, isNullType(v.ty) ? v.ty : TNull(v.ty), false);
							case _: null;
						};
						if (optRebuilt != null) {
							initText = optRebuilt;
						} else {
							var newElse = "None" + afterElse.substr("unreachable!()".length);
							var head = initText.substr(0, thenBrace + 1);
							var wrappedThen = if (lastNl >= thenBrace) {
								initText.substr(thenBrace + 1, lastNl - (thenBrace + 1) + 1) + "    Some(" + thenLastLine + ")\n";
							} else {
								" Some(" + thenBody + ") ";
							};
							initText = head + wrappedThen + "} else { " + newElse;
						}
					}
				}
			}
		}
		if (init == null || needsTypeAnnotation(v.ty, init) || needsInferAnnot) {
			return "let " + mutKw + name + ": " + tyStr + " = " + initText + ";";
		}
		return "let " + mutKw + name + " = " + initText + ";";
	}

	function exprMentionsLocal(e:IrExpr, localId:Int):Bool {
		var found = false;
		walkExpr(e, function(node:IrExpr):Void {
			if (found) {
				return;
			}
			switch (node.kind) {
				case ELocal(v) if (v.id == localId):
					found = true;
				default:
			}
		});
		return found;
	}

	function ifChainHasNullBranch(thenB:IrExpr, elseB:Null<IrExpr>):Bool {
		if (isNullLiteral(thenB)) {
			return true;
		}
		if (elseB == null) {
			return false;
		}
		var elseNode = stripWrap(elseB);
		return switch (elseNode.kind) {
			case EIf(_, t2, e2): ifChainHasNullBranch(t2, e2);
			case _: isNullLiteral(elseB);
		};
	}

	function emitIf(cond:IrExpr, thenB:IrExpr, elseB:Null<IrExpr>, isStmt:Bool, expectedTy:Null<IrType> = null, nonNullReturn:Bool = false):String {
		if (!isStmt && elseB != null) {
			var nullVar = extractNullCheckLocal(cond);
			if (nullVar != null && isSameLocal(elseB, nullVar.id)) {
				var varName = localName(nullVar);
				var nullVarIsOpt = isNullType(nullVar.ty) || optionLocalIds.indexOf(nullVar.id) >= 0;
				if (isNullLiteral(thenB) || !nullVarIsOpt) {
					return varName + ".clone()";
				}
				var innerTy = innerNonNull(nullVar.ty);
				var targetTy = expectedTy != null ? innerNonNull(expectedTy) : innerTy;
				var thenText = coerceExpr(thenB, targetTy);
				var someArm = "__v.clone()";
				if (isReadOnlyArrayType(targetTy)) {
					imports.requireType("std.ReadOnlyArray", "SharedSlice");
					if (!isReadOnlyArrayType(innerTy)) {
						someArm = "SharedSlice::from_vec(__v.to_vec())";
					}
					if (StringTools.startsWith(thenText, "vec![") || StringTools.startsWith(thenText, "Vec::")) {
						thenText = "SharedSlice::from_vec(" + thenText + ")";
					} else if (!StringTools.startsWith(thenText, "SharedSlice::")) {
						switch (stripWrap(thenB).kind) {
							case EField(_, _, true):
								thenText = "SharedSlice::from_vec(" + thenText + ".to_vec())";
							case _:
						}
					}
				} else if (isArrayType(targetTy) && (isReadOnlyArrayType(innerTy) || (isOwnedVecType(innerTy) && paramVarIds.indexOf(nullVar.id) >= 0) || StringTools.startsWith(thenText, "vec![") || StringTools.startsWith(thenText, "Vec::"))) {
					someArm = "__v.to_vec()";
				}
				if (expectedTy != null && isNullType(expectedTy)) {
					var optThenText = coerceExpr(thenB, expectedTy);
					return "(match &" + varName + " {\n"
						+ "        Some(__v) => Some(" + someArm + "),\n"
						+ "        None => " + optThenText + ",\n"
						+ "    })";
				}
				var m = "(match &" + varName + " {\n"
					+ "        Some(__v) => " + someArm + ",\n"
					+ "        None => " + thenText + ",\n"
					+ "    })";
				return m;
			}
			var notNullVar = extractNullCheckLocalNeq(cond);
			if (notNullVar != null && isSameLocal(thenB, notNullVar.id)) {
				var varName = localName(notNullVar);
				var notNullVarIsOpt = isNullType(notNullVar.ty) || optionLocalIds.indexOf(notNullVar.id) >= 0;
				if (isNullLiteral(elseB) || !notNullVarIsOpt) {
					if (expectedTy != null && isNullType(expectedTy) && !notNullVarIsOpt) {
						return "Some(" + varName + ".clone())";
					}
					return varName + ".clone()";
				}
				var innerTy = innerNonNull(notNullVar.ty);
				var targetTy = expectedTy != null && !isNullType(expectedTy) ? expectedTy : innerTy;
				var elseText = coerceExpr(elseB, targetTy);
				switch (stripWrap(elseB).kind) {
					case ELocal(elv) if (!isTypeCopy(elv.ty) && !StringTools.endsWith(elseText, ".clone()") && !StringTools.startsWith(elseText, "Some(")):
						elseText = elseText + ".clone()";
					case _:
				}
				var someArm = "__v.clone()";
				if (isReadOnlyArrayType(targetTy)) {
					imports.requireType("std.ReadOnlyArray", "SharedSlice");
					if (!isReadOnlyArrayType(innerTy)) {
						someArm = "SharedSlice::from_vec(__v.to_vec())";
					}
					if (StringTools.startsWith(elseText, "vec![") || StringTools.startsWith(elseText, "Vec::")) {
						elseText = "SharedSlice::from_vec(" + elseText + ")";
					}
				} else if (isArrayType(targetTy) && (isReadOnlyArrayType(innerTy) || (isOwnedVecType(innerTy) && paramVarIds.indexOf(notNullVar.id) >= 0) || StringTools.startsWith(elseText, "vec![") || StringTools.startsWith(elseText, "Vec::"))) {
					someArm = "__v.to_vec()";
				}
				if (expectedTy != null && isNullType(expectedTy)) {
					var optElseText = coerceExpr(elseB, expectedTy);
					return "(match &" + varName + " {\n"
						+ "        Some(__v) => Some(" + someArm + "),\n"
						+ "        None => " + optElseText + ",\n"
						+ "    })";
				}
				var m = "(match &" + varName + " {\n"
					+ "        Some(__v) => " + someArm + ",\n"
					+ "        None => " + elseText + ",\n"
					+ "    })";
				return m;
			}
		}
		var condText = emitCondition(cond);
		var expectedNonNull = nonNullReturn;
		var wrapIfSome = !isStmt && elseB != null && !expectedNonNull && ((expectedTy != null && isNullType(expectedTy)) || ifChainHasNullBranch(thenB, elseB));
		var branchTy:Null<IrType> = expectedTy;
		if (branchTy == null && !isStmt && elseB != null) {
			if (!wrapIfSome) {
				if (isFloatType(thenB.ty)) {
					branchTy = thenB.ty;
				} else if (isFloatType(elseB.ty)) {
					branchTy = elseB.ty;
				}
			}
			if (branchTy == null) {
				var tInner = IrQueries.follow(isNullType(thenB.ty) ? innerNonNull(thenB.ty) : thenB.ty, symtab);
				var eInner = IrQueries.follow(isNullType(elseB.ty) ? innerNonNull(elseB.ty) : elseB.ty, symtab);
				var tIsIface = switch (tInner) { case TInterface(_, _): true; case _: false; };
				var eIsIface = switch (eInner) { case TInterface(_, _): true; case _: false; };
				if (tIsIface && !eIsIface && !isNullLiteral(elseB)) {
					branchTy = wrapIfSome ? TNull(tInner) : tInner;
				} else if (eIsIface && !tIsIface && !isNullLiteral(thenB)) {
					branchTy = wrapIfSome ? TNull(eInner) : eInner;
				}
			}
		}
		var branchAlreadyOpt = branchTy != null && isNullType(branchTy);
		if (wrapIfSome && branchTy == null) {
			// Infer Option branch wrapping via wrapIfSome flag below.
		}
		var thenLines = if (!isStmt && expectedNonNull && isNullLiteral(thenB)) {
			["unreachable!()"];
		} else {
			emitBlockLines(thenB, !isStmt, branchTy);
		};
		if (!isStmt && elseB != null && !wrapIfSome && !branchAlreadyOpt && isOptionExpr(thenB) && !isOptionExpr(elseB) && !isNullLiteral(elseB)) {
			var andNotNullVar = extractAndNullCheckLocalNeq(cond);
			if (andNotNullVar != null && isSameLocal(thenB, andNotNullVar.id)) {
				var vn = localName(andNotNullVar);
				thenLines = ["(match &" + vn + " { Some(__v) => __v.clone(), None => unreachable!() })"];
			}
		}
		if (!isStmt && thenLines.length > 0) {
			var tLast = StringTools.trim(thenLines[thenLines.length - 1]);
			var thenIsLocalNonCopy = switch (stripWrap(thenB).kind) {
				case ELocal(lv): !isTypeCopy(lv.ty) && !StringTools.endsWith(tLast, ".clone()") && !StringTools.startsWith(tLast, "Some(") && !StringTools.startsWith(tLast, "return ") && !StringTools.endsWith(tLast, ";");
				case EField(_, _, false): !isTypeCopy(thenB.ty) && !StringTools.endsWith(tLast, ".clone()") && !StringTools.startsWith(tLast, "Some(") && !StringTools.startsWith(tLast, "return ") && !StringTools.endsWith(tLast, ";");
				case _: false;
			};
			if (thenIsLocalNonCopy) {
				var thenIsStrParam = switch (stripWrap(thenB).kind) {
					case ELocal(lv): isStringType(lv.ty) && !isNullType(lv.ty) && paramVarIds.indexOf(lv.id) >= 0 && optionLocalIds.indexOf(lv.id) < 0;
					case _: false;
				};
				if (thenIsStrParam && elseB != null && isStringType(innerNonNull(elseB.ty)) && !wrapIfSome) {
					imports.requireType("runtime.UString", "UString");
					thenLines[thenLines.length - 1] = tLast + ".to_ustring()";
					tLast = tLast + ".to_ustring()";
				} else {
					thenLines[thenLines.length - 1] = tLast + ".clone()";
					tLast = tLast + ".clone()";
				}
			}
			if (wrapIfSome && !branchAlreadyOpt && !isNullLiteral(thenB) && tLast != "None" && !StringTools.startsWith(tLast, "Some(") && !StringTools.endsWith(tLast, ";") && !StringTools.startsWith(tLast, "return ") && (!isOptionExpr(thenB) || (StringTools.startsWith(tLast, "(match &") && tLast.indexOf("None => unreachable!()") >= 0))) {
				var wrappedThen = tLast;
				var thenTargetTy = elseB != null ? innerNonNull(elseB.ty) : null;
				if (thenTargetTy != null) {
					switch (IrQueries.follow(thenTargetTy, symtab)) {
						case TInterface(ifFull, _):
							var srcFollow = IrQueries.follow(innerNonNull(thenB.ty), symtab);
							var sameIface = switch (srcFollow) {
								case TInterface(sf, _): sf == ifFull;
								case _: false;
							};
							if (!sameIface && !StringTools.endsWith(wrappedThen, ">>")) {
								var ifDecl = symtab.findClass(ifFull);
								if (ifDecl != null) {
									var ifMod = types.moduleOf(ifFull);
									if (ifMod.length > 0 && ifMod != imports.selfModule) {
										imports.requireType(ifMod, ifDecl.name);
									}
									var ifRust = RustImports.declarationName(ifMod, ifDecl.name);
									wrappedThen = wrappedThen + " as Rc<RefCell<dyn " + ifRust + ">>";
								}
							}
						case _:
					}
				}
				thenLines[thenLines.length - 1] = "Some(" + wrappedThen + ")";
			} else if (StringTools.startsWith(tLast, "Some(") && StringTools.endsWith(tLast, ")") && elseB != null && isNullType(elseB.ty)) {
				switch (IrQueries.follow(innerNonNull(elseB.ty), symtab)) {
					case TInterface(ifFull2, _):
						var srcFollow2 = IrQueries.follow(innerNonNull(thenB.ty), symtab);
						var sameIface2 = switch (srcFollow2) {
							case TInterface(sf2, _): sf2 == ifFull2;
							case _: false;
						};
						var innerExpr = tLast.substr(5, tLast.length - 6);
						if (!sameIface2 && !StringTools.endsWith(innerExpr, ">>") && innerExpr != "None") {
							var ifDecl2 = symtab.findClass(ifFull2);
							if (ifDecl2 != null) {
								var ifMod2 = types.moduleOf(ifFull2);
								if (ifMod2.length > 0 && ifMod2 != imports.selfModule) {
									imports.requireType(ifMod2, ifDecl2.name);
								}
								var ifRust2 = RustImports.declarationName(ifMod2, ifDecl2.name);
								imports.require("std::rc::Rc");
								imports.require("std::cell::RefCell");
								var srcRust2 = types.of(innerNonNull(thenB.ty), false);
								if (StringTools.startsWith(srcRust2, "Rc<RefCell<")) {
									thenLines[thenLines.length - 1] = "Some(" + innerExpr + " as Rc<RefCell<dyn " + ifRust2 + ">>)";
								} else {
									thenLines[thenLines.length - 1] = "Some(Rc::new(RefCell::new(" + innerExpr + ")) as Rc<RefCell<dyn " + ifRust2 + ">>)";
								}
							}
						}
					case _:
				}
			}
		}
		var buf = "if " + condText + " {\n" + indentLines(thenLines, "    ") + "\n}";
		if (elseB != null) {
			var elseNode = stripWrap(elseB);
			switch (elseNode.kind) {
				case EIf(c2, t2, e2):
					var nextExpected:Null<IrType> = if (expectedTy != null) {
						expectedTy;
					} else if (wrapIfSome) {
						isNullType(thenB.ty) ? thenB.ty : TNull(thenB.ty);
					} else {
						null;
					};
					buf += " else " + emitIf(c2, t2, e2, isStmt, nextExpected, nonNullReturn);
				case _:
					var thenEmittedAsSome = !isStmt && thenLines.length > 0 && {
						var tl = StringTools.trim(thenLines[thenLines.length - 1]);
						StringTools.startsWith(tl, "Some(") || tl == "None";
					};
					var elseLines = if (!isStmt && !thenEmittedAsSome && (expectedNonNull || (expectedTy != null && !isNullType(expectedTy))) && isNullLiteral(elseB)) {
						["unreachable!()"];
					} else {
						emitBlockLines(elseB, !isStmt, branchTy);
					};
					if (!isStmt && elseLines.length > 0) {
						var eLast = StringTools.trim(elseLines[elseLines.length - 1]);
						var elseIsLocalNonCopy = switch (stripWrap(elseB).kind) {
							case ELocal(lv): !isTypeCopy(lv.ty) && !StringTools.endsWith(eLast, ".clone()") && !StringTools.startsWith(eLast, "Some(") && !StringTools.startsWith(eLast, "return ") && !StringTools.endsWith(eLast, ";");
							case EField(_, _, false): !isTypeCopy(elseB.ty) && !StringTools.endsWith(eLast, ".clone()") && !StringTools.startsWith(eLast, "Some(") && !StringTools.startsWith(eLast, "return ") && !StringTools.endsWith(eLast, ";");
							case _: false;
						};
						if (elseIsLocalNonCopy) {
							var elseIsStrParam = switch (stripWrap(elseB).kind) {
								case ELocal(lv): isStringType(lv.ty) && !isNullType(lv.ty) && paramVarIds.indexOf(lv.id) >= 0 && optionLocalIds.indexOf(lv.id) < 0;
								case _: false;
							};
							if (elseIsStrParam && isStringType(thenB.ty) && !wrapIfSome) {
								imports.requireType("runtime.UString", "UString");
								elseLines[elseLines.length - 1] = eLast + ".to_ustring()";
								eLast = eLast + ".to_ustring()";
							} else {
								elseLines[elseLines.length - 1] = eLast + ".clone()";
								eLast = eLast + ".clone()";
							}
						}
						if (!wrapIfSome && !branchAlreadyOpt && isOptionExpr(elseB) && !isOptionExpr(thenB) && eLast != "None" && eLast != "unreachable!()" && !StringTools.startsWith(eLast, "Some(") && !StringTools.startsWith(eLast, "return ") && !StringTools.endsWith(eLast, ";") && !StringTools.startsWith(eLast, "match &(") && !StringTools.startsWith(eLast, "match &") && !StringTools.startsWith(eLast, "(match &")) {
							elseLines[elseLines.length - 1] = "(match &(" + eLast + ") { Some(__v) => __v.clone(), None => unreachable!() })";
							eLast = elseLines[elseLines.length - 1];
						}
						if (wrapIfSome && !branchAlreadyOpt && !isNullLiteral(elseB) && eLast != "None" && !StringTools.startsWith(eLast, "Some(") && !StringTools.endsWith(eLast, ";") && !StringTools.startsWith(eLast, "return ") && !isOptionExpr(elseB)) {
							var wrappedElse = eLast;
							if (elseLines.join("\n").indexOf("let mut this") >= 0) {
								var absTy:Null<IrType> = branchTy != null ? innerNonNull(branchTy) : (elseB != null ? innerNonNull(elseB.ty) : null);
								if (absTy == null && thenB != null) absTy = innerNonNull(thenB.ty);
								if (absTy != null) {
									switch (absTy) {
										case TAbstract(absFullName, _, _):
											var absDecl = symtab.findAbstract(absFullName);
											if (absDecl != null && RustType.isValueTypeAbstract(absDecl)) {
												var absMod = types.moduleOf(absFullName);
												if (absMod.length > 0 && absMod != imports.selfModule) {
													imports.requireType(absMod, absDecl.name);
												}
												wrappedElse = RustImports.declarationName(absMod, absDecl.name) + "(" + eLast + ")";
											}
										case _:
									}
								}
							}
							elseLines[elseLines.length - 1] = "Some(" + wrappedElse + ")";
						} else if (StringTools.startsWith(eLast, "Some(") && StringTools.endsWith(eLast, ")") && elseLines.join("\n").indexOf("let mut this") >= 0) {
							var absTy2:Null<IrType> = branchTy != null ? innerNonNull(branchTy) : (elseB != null ? innerNonNull(elseB.ty) : null);
							if (absTy2 == null && thenB != null) absTy2 = innerNonNull(thenB.ty);
							if (absTy2 != null) {
								switch (absTy2) {
									case TAbstract(absFullName2, _, _):
										var absDecl2 = symtab.findAbstract(absFullName2);
										if (absDecl2 != null && RustType.isValueTypeAbstract(absDecl2)) {
											var absMod2 = types.moduleOf(absFullName2);
											if (absMod2.length > 0 && absMod2 != imports.selfModule) {
												imports.requireType(absMod2, absDecl2.name);
											}
											var innerE = eLast.substr(5, eLast.length - 6);
											var absName2 = RustImports.declarationName(absMod2, absDecl2.name);
											if (!StringTools.startsWith(innerE, absName2 + "(")) {
												elseLines[elseLines.length - 1] = "Some(" + absName2 + "(" + innerE + "))";
											}
										}
									case _:
								}
							}
						}
					}
					buf += " else {\n" + indentLines(elseLines, "    ") + "\n}";
			}
		} else if (!isStmt && expectedTy != null && !isNullType(expectedTy)) {
			switch (view.follow(expectedTy)) {
				case TVoid:
				case _:
					buf += " else {\n    unreachable!()\n}";
			}
		}
		return buf;
	}

	function extractNullCheckLocalNeq(cond:IrExpr):Null<IrVar> {
		return switch (stripWrap(cond).kind) {
			case EBinOp(BONotEq, lhs, rhs):
				if (isNullLiteral(rhs)) {
					switch (stripWrap(lhs).kind) {
						case ELocal(v): v;
						case _: null;
					}
				} else if (isNullLiteral(lhs)) {
					switch (stripWrap(rhs).kind) {
						case ELocal(v): v;
						case _: null;
					}
				} else {
					null;
				}
			case _: null;
		};
	}

	function extractAndNullCheckLocalNeq(cond:IrExpr):Null<IrVar> {
		var node = stripWrap(cond);
		var direct = extractNullCheckLocalNeq(node);
		if (direct != null) {
			return direct;
		}
		return switch (node.kind) {
			case EBinOp(BOBoolAnd, l, r):
				var lv = extractAndNullCheckLocalNeq(l);
				lv != null ? lv : extractAndNullCheckLocalNeq(r);
			case _: null;
		};
	}

	function extractNullCheckLocal(cond:IrExpr):Null<IrVar> {
		return switch (stripWrap(cond).kind) {
			case EBinOp(BOEq, lhs, rhs):
				if (isNullLiteral(rhs)) {
					switch (stripWrap(lhs).kind) {
						case ELocal(v): v;
						case _: null;
					}
				} else if (isNullLiteral(lhs)) {
					switch (stripWrap(rhs).kind) {
						case ELocal(v): v;
						case _: null;
					}
				} else {
					null;
				}
			case _: null;
		};
	}

	function isSameLocal(e:IrExpr, id:Int):Bool {
		return switch (stripWrap(e).kind) {
			case ELocal(v): v.id == id;
			case _: false;
		};
	}

	function lookupHoistedStaticRead(key:String):Null<String> {
		var i = hoistedStaticReadKeys.length - 1;
		while (i >= 0) {
			if (hoistedStaticReadKeys[i] == key) {
				var name = hoistedStaticReadNames[i];
				var needsClone = hoistedStaticReadCopy[i] && !renderingBorrowOnlyStatic && !renderingReadOnlyReceiver && !renderingMethodReceiver;
				return needsClone ? name + ".clone()" : name;
			}
			i = i - 1;
		}
		return null;
	}

	function collectHoistedStaticReads(root:IrExpr):Array<{ key:String, cls:IrClassDecl, sf:IrField, staticName:String, isCopy:Bool }> {
		var keys:Array<String> = [];
		var counts:Array<Int> = [];
		var clsList:Array<IrClassDecl> = [];
		var sfList:Array<IrField> = [];
		var staticNames:Array<String> = [];
		var copyFlags:Array<Bool> = [];
		var writtenKeys:Array<String> = [];
		function recordWrite(lhs:IrExpr):Void {
			switch (stripWrap(lhs).kind) {
				case EField(t, fn, true):
					switch (stripWrap(t).kind) {
						case ETypeExpr(fullName):
							var wk = fullName + "::" + fn;
							if (writtenKeys.indexOf(wk) < 0) writtenKeys.push(wk);
						case _:
					}
				case _:
			}
		}
		function walkRead(node:IrExpr):Void {
			var n = stripWrap(node);
			switch (n.kind) {
				case EWhile(_, _, _) | ERangeFor(_, _, _, _) | EFunction(_) | EIf(_, _, _) | ESwitch(_, _, _, _) | ETry(_, _):
					return;
				case EBinOp(BOAssign | BOAssignOp(_), lhs, rhs):
					recordWrite(lhs);
					walkRead(rhs);
					return;
				case EField(target, fieldName, true):
					var fullName:Null<String> = switch (stripWrap(target).kind) {
						case ETypeExpr(fn): fn;
						case _: null;
					};
					if (fullName == null) {
						switch (IrQueries.follow(target.ty, symtab)) {
							case TTypeRef(_):
								var trc = classOfType(target.ty);
								if (trc != null) fullName = trc.fullName;
							case _:
						}
					}
					if (fullName != null) {
						var cls = symtab.findClass(fullName);
						if (cls != null) {
							var sf = findStaticField(cls, fieldName);
							if (sf != null) {
								switch (sf.kind) {
									case IFKVar(_, isConst):
										var staticName = RustImports.toScreamingSnakeCase(cls.name + "_" + fieldName);
										var isFn = switch (view.follow(sf.ty)) {
											case TFn(_, _): true;
											default: false;
										};
										var isConstArr = switch (view.follow(sf.ty)) {
											case TClass(fn, _) if (fn == "Array" || fn == "Map" || fn == "EReg"): true;
											default: false;
										};
										if (!((isConst || sf.isInline) && sf.init != null && !isFn && !isConstArr && (declRef[0] == null || declRef[0].isRustConstSafeStaticVar(sf)))) {
											var readExpr = declRef[0] != null ? declRef[0].staticFieldReadExpr(cls, sf, staticName, false) : "";
											if (StringTools.startsWith(readExpr, staticName + ".with(") || readExpr.indexOf(staticName + ".lock()") >= 0) {
												var key = cls.fullName + "::" + fieldName;
												var idx = keys.indexOf(key);
												if (idx >= 0) {
													counts[idx] = counts[idx] + 1;
												} else {
													keys.push(key);
													counts.push(1);
													clsList.push(cls);
													sfList.push(sf);
													staticNames.push(staticName);
													copyFlags.push(isTypeCopy(sf.ty) && !RustDecl.isNullBackedPlainClassStatic(sf, types.of(sf.ty)));
												}
											}
										}
									case IFKMethod(_):
								}
							}
						}
						return;
					}
					walkRead(target);
					return;
				case ECall(callee, args):
					walkRead(callee);
					for (a in args) walkRead(a);
					return;
				case ENew(_, _, args):
					for (a in args) walkRead(a);
					return;
				case EBinOp(_, lhs, rhs):
					walkRead(lhs);
					walkRead(rhs);
					return;
				case EUnOp(_, _, op):
					walkRead(op);
					return;
				case EField(target, _, false):
					walkRead(target);
					return;
				case EArray(arr, idx):
					walkRead(arr);
					walkRead(idx);
					return;
				case ECast(inner, _, _):
					walkRead(inner);
					return;
				case EReturn(val):
					if (val != null) walkRead(val);
					return;
				case EVar(_, init):
					if (init != null) walkRead(init);
					return;
				case EArrayDecl(elems):
					for (el in elems) walkRead(el);
					return;
				case EObjectDecl(_, fields):
					for (f in fields) walkRead(f.expr);
					return;
				case _:
			}
		}
		walkRead(root);
		var result:Array<{ key:String, cls:IrClassDecl, sf:IrField, staticName:String, isCopy:Bool }> = [];
		var i = 0;
		while (i < keys.length) {
			if (counts[i] >= 2 && writtenKeys.indexOf(keys[i]) < 0 && hoistedStaticReadKeys.indexOf(keys[i]) < 0) {
				result.push({
					key: keys[i],
					cls: clsList[i],
					sf: sfList[i],
					staticName: staticNames[i],
					isCopy: copyFlags[i]
				});
			}
			i = i + 1;
		}
		return result;
	}

	function pushStaticReadHoists(hoists:Array<{ key:String, cls:IrClassDecl, sf:IrField, staticName:String, isCopy:Bool }>):Array<String> {
		var decls:Array<String> = [];
		for (h in hoists) {
			var name = staticReadCounter == 0 ? "__static_read" : "__static_read" + Std.string(staticReadCounter + 1);
			staticReadCounter = staticReadCounter + 1;
			var modName = types.moduleOf(h.cls.fullName);
			if (modName.length > 0 && modName != imports.selfModule) {
				imports.requireType(modName, h.staticName);
			}
			var readExpr = declRef[0] != null
				? declRef[0].staticFieldReadExpr(h.cls, h.sf, h.staticName, false)
				: "({ let __g = " + h.staticName + ".lock().unwrap_or_else(|e| e.into_inner()).clone(); __g })";
			decls.push("let " + name + " = { " + readExpr + " };");
			hoistedStaticReadKeys.push(h.key);
			hoistedStaticReadNames.push(name);
			hoistedStaticReadCopy.push(!h.isCopy);
		}
		return decls;
	}

	function popStaticReadHoists(count:Int):Void {
		var i = 0;
		while (i < count) {
			hoistedStaticReadKeys.pop();
			hoistedStaticReadNames.pop();
			hoistedStaticReadCopy.pop();
			i = i + 1;
		}
	}

	function emitWhile(cond:IrExpr, body:IrExpr, isDoWhile:Bool):String {
		if (!isDoWhile) {
			switch (stripWrap(cond).kind) {
				case ECall(callee, cargs) if (cargs.length == 0):
					switch (stripWrap(callee).kind) {
						case EField(recv, "iterator", _):
							switch (stripWrap(body).kind) {
								case EBlock(stmts) if (stmts.length > 0):
									switch (stripWrap(stmts[0]).kind) {
										case EVar(iterVar, init) if (init == null):
											var elemName = localName(iterVar);
											reserveName(elemName);
											var recvText = emitExpr(recv, false);
											var restStmts = stmts.slice(1);
											var restLines = emitBlockLines({kind: EBlock(restStmts), ty: body.ty, span: body.span, useMode: body.useMode, floatRole: body.floatRole}, false);
											return "for " + elemName + " in (" + recvText + ").iter().cloned() {\n" + indentLines(restLines, "    ") + "\n}";
										case _:
									}
								case _:
							}
						case _:
					}
				case _:
			}
		}
		var bodyLines = emitBlockLines(body, false);
		if (isDoWhile) {
			var condText = emitCondition(cond);
			bodyLines.push("if !(" + condText + ") { break; }");
			return "loop {\n" + indentLines(bodyLines, "    ") + "\n}";
		}
		switch (stripWrap(cond).kind) {
			case EConst(ICBool(true)):
				return "loop {\n" + indentLines(bodyLines, "    ") + "\n}";
			case _:
		}
		var condHoists = collectHoistedStaticReads(cond);
		if (condHoists.length > 0) {
			var condDecls = pushStaticReadHoists(condHoists);
			var condText = emitCondition(cond);
			popStaticReadHoists(condHoists.length);
			return "while { " + condDecls.join(" ") + " " + condText + " } {\n" + indentLines(bodyLines, "    ") + "\n}";
		}
		var condText = emitCondition(cond);
		return "while " + condText + " {\n" + indentLines(bodyLines, "    ") + "\n}";
	}

	function lookupKnownVecMinLen(varId:Int):Int {
		var i = knownVecMinLen.length - 1;
		while (i >= 0) {
			if (knownVecMinLen[i].varId == varId) return knownVecMinLen[i].minLen;
			i = i - 1;
		}
		return -1;
	}

	function isIndexProvablyInBounds(arrVarId:Int, idx:IrExpr):Bool {
		var minLen = lookupKnownVecMinLen(arrVarId);
		if (minLen <= 0) return false;
		return switch (stripWrap(idx).kind) {
			case ELocal(ilv):
				var i = activeRangeBounds.length - 1;
				while (i >= 0) {
					if (activeRangeBounds[i].varId == ilv.id) {
						return activeRangeBounds[i].start >= 0 && activeRangeBounds[i].end <= minLen;
					}
					i = i - 1;
				}
				false;
			case EConst(ICInt(n)):
				n >= 0 && n < minLen;
			case _: false;
		};
	}

	function stmtsMayShrinkVec(stmts:Array<IrExpr>, startIdx:Int, localId:Int):Bool {
		var i = startIdx;
		while (i < stmts.length) {
			var bad = false;
			walkExpr(stmts[i], function(node) {
				if (bad) return;
				switch (node.kind) {
					case ECall(callee, args):
						switch (stripWrap(callee).kind) {
							case EField(recv, mn, false):
								switch (stripWrap(recv).kind) {
									case ELocal(rv) if (rv.id == localId && (mn == "pop" || mn == "shift" || mn == "splice" || mn == "remove" || mn == "clear" || mn == "resize")):
										bad = true;
									case _:
								}
							case _:
						}
						if (!bad) {
							for (arg in args) {
								switch (stripWrap(arg).kind) {
									case ELocal(av) if (av.id == localId):
										bad = true;
									case _:
								}
								if (bad) break;
							}
						}
					case EFunction(func) if (func.body != null):
						walkExpr(func.body, function(inner) {
							if (bad) return;
							switch (inner.kind) {
								case ELocal(lv) if (lv.id == localId):
									bad = true;
								case _:
							}
						});
					case EBinOp(BOAssign, lhs, _):
						switch (stripWrap(lhs).kind) {
							case ELocal(lv) if (lv.id == localId): bad = true;
							case _:
						}
					case _:
				}
			});
			if (bad) return true;
			i = i + 1;
		}
		return false;
	}

	function matchConstantZeroFillLen(declStmt:IrExpr, nextStmt:IrExpr):Null<{varId:Int, len:Int}> {
		var v = switch (stripWrap(declStmt).kind) {
			case EVar(local, init) if (init != null && isOwnedVecType(local.ty) && !isReadOnlyArrayType(local.ty)):
				var empty = switch (stripWrap(init).kind) {
					case EArrayDecl(elems): elems.length == 0;
					case _: false;
				};
				empty ? local : null;
			case _: null;
		};
		if (v == null) return null;
		return switch (stripWrap(nextStmt).kind) {
			case ERangeFor(_, startExpr, endExpr, body):
				var isStartZero = switch (stripWrap(startExpr).kind) {
					case EConst(ICInt(0)): true;
					case _: false;
				};
				var endLen = switch (stripWrap(endExpr).kind) {
					case EConst(ICInt(n)) if (n > 0): n;
					case _: -1;
				};
				if (!isStartZero || endLen <= 0) return null;
				var bodyStmt = switch (stripWrap(body).kind) {
					case EBlock(ss) if (ss.length == 1): stripWrap(ss[0]);
					case _: stripWrap(body);
				};
				var isPushToV = switch (bodyStmt.kind) {
					case ECall(callee, cArgs) if (cArgs.length == 1):
						switch (stripWrap(callee).kind) {
							case EField(recv, "push", false):
								switch (stripWrap(recv).kind) {
									case ELocal(rv): rv.id == v.id;
									case _: false;
								}
							case _: false;
						}
					case _: false;
				};
				isPushToV ? {varId: v.id, len: endLen} : null;
			case _: null;
		};
	}

	function emitRangeFor(iterVar:IrVar, startExpr:IrExpr, endExpr:IrExpr, body:IrExpr):String {
		var name = localName(iterVar);
		reserveName(name);
		var startText = emitExpr(startExpr, false);
		var endText = emitExpr(endExpr, false);
		var sConst = switch (stripWrap(startExpr).kind) {
			case EConst(ICInt(n)): n;
			case _: -1;
		};
		var eConst = switch (stripWrap(endExpr).kind) {
			case EConst(ICInt(n)): n;
			case _: -1;
		};
		var pushedBound = sConst >= 0 && eConst >= sConst;
		if (pushedBound) {
			activeRangeBounds.push({varId: iterVar.id, start: sConst, end: eConst});
		}
		var bodyLines = emitBlockLines(body, false);
		if (pushedBound) {
			activeRangeBounds.pop();
		}
		return "for " + name + " in " + startText + ".." + endText + " {\n" + indentLines(bodyLines, "    ") + "\n}";
	}

	function switchHasNullArm(cases:Array<IrSwitchCase>, def:Null<IrExpr>):Bool {
		for (c in cases) {
			if (isNullLiteral(c.body)) {
				return true;
			}
		}
		if (def != null && isNullLiteral(def)) {
			return true;
		}
		return false;
	}

	function typeContainsTypeParam(t:IrType):Bool {
		return switch (IrQueries.follow(t, symtab)) {
			case TParam(_): true;
			case TNull(inner): typeContainsTypeParam(inner);
			case TClass(_, params) | TEnum(_, params) | TAbstract(_, params, _):
				var found = false;
				for (p in params) {
					if (typeContainsTypeParam(p)) {
						found = true;
						break;
					}
				}
				found;
			case _: false;
		};
	}

	function switchHasOptArrayElemArm(cases:Array<IrSwitchCase>, def:Null<IrExpr>):Bool {
		for (c in cases) {
			var elem = arrayElemTypeOf(c.body.ty);
			if (elem != null && isNullType(elem)) return true;
		}
		if (def != null) {
			var dElem = arrayElemTypeOf(def.ty);
			if (dElem != null && isNullType(dElem)) return true;
		}
		return false;
	}

	function emitSwitch(subj:IrExpr, cases:Array<IrSwitchCase>, def:Null<IrExpr>, isStmt:Bool, expectedTy:Null<IrType> = null):String {
		var wrapOptArrayElems = !isStmt && switchHasOptArrayElemArm(cases, def);
		var wrapSome = !isStmt && ((expectedTy != null && isNullType(expectedTy)) || switchHasNullArm(cases, def));
		var hasOptArm = !isStmt && (wrapSome || (expectedTy != null && isNullType(expectedTy)) || switchHasOptionArm(cases, def));
		var enumInner:Null<IrExpr> = null;
		var enumDecl:Null<IrEnumDecl> = null;
		var enumTypeName:String = "";
		var enumInnerIsOpt = false;
		switch (stripWrap(subj).kind) {
			case EEnumIndex(inner):
				var innerFollow = IrQueries.follow(inner.ty, symtab);
				var unwrappedInner = switch (innerFollow) {
					case TNull(t):
						enumInnerIsOpt = true;
						IrQueries.follow(t, symtab);
					case other: other;
				};
				switch (unwrappedInner) {
					case TEnum(fullName, _):
						var found = findEnumOrStdResult(fullName);
						if (found != null) {
							enumInner = inner;
							enumDecl = found;
							enumTypeName = emitTypeExpr(fullName);
						}
					case _:
				}
			case _:
		}
		if (enumInner != null && enumDecl != null) {
			if (isOptionExpr(enumInner)) {
				enumInnerIsOpt = true;
			}
			var innerText = emitExpr(enumInner, false);
			var bindScrutineeTemp = !isPureSwitchScrutinee(enumInner);
			var swName = "";
			if (bindScrutineeTemp) {
				swName = "__sw" + switchTempDepth;
				switchTempDepth = switchTempDepth + 1;
				scrutineeAliasRendered.push(innerText);
				scrutineeAliasName.push("&" + swName);
				scrutineeAliasIsOpt.push(enumInnerIsOpt);
				scrutineeAliasExpr.push(enumInner);
			}
			var directMoveArms:Null<Array<String>> = null;
			if (bindScrutineeTemp && !enumInnerIsOpt && enumDecl.ctors.length > 0) {
				var candidateArms:Array<String> = [];
				var directCovered:Array<Int> = [];
				var directHasWildcard = false;
				var allDirect = true;
				for (c in cases) {
					if (c.values.length != 1) {
						allDirect = false;
						break;
					}
					var armText = tryEmitDirectEnumSwitchArm(c.values[0], c.body, enumDecl, enumTypeName, innerText, directCovered, isStmt, wrapSome, expectedTy, wrapOptArrayElems);
					if (armText == null) {
						allDirect = false;
						break;
					}
					if (StringTools.startsWith(armText, "_ => ")) {
						directHasWildcard = true;
					}
					candidateArms.push(armText);
				}
				if (allDirect && (def == null || !exprMentionsEnumParamOf(def, enumDecl.fullName, innerText))) {
					var directAllCovered = directHasWildcard;
					if (!directHasWildcard) {
						directAllCovered = true;
						for (ctor in enumDecl.ctors) {
							if (directCovered.indexOf(ctor.index) < 0) {
								directAllCovered = false;
								break;
							}
						}
					}
					if (def != null) {
						if (!directAllCovered) {
							candidateArms.push("_ => " + emitSwitchArmBody(def, isStmt, hasOptArm, expectedTy) + ",");
						}
					} else if (!directAllCovered) {
						candidateArms.push("_ => " + switchWildcardFallback(isStmt, hasOptArm, expectedTy) + ",");
					}
					directMoveArms = candidateArms;
				}
			}
			if (directMoveArms != null) {
				scrutineeAliasRendered.pop();
				scrutineeAliasName.pop();
				scrutineeAliasIsOpt.pop();
				scrutineeAliasExpr.pop();
				return "{\n    let " + swName + " = " + innerText + ";\n    match " + swName + " {\n" + indentLines(directMoveArms, "        ") + "\n    }\n}";
			}
			var lines:Array<String> = [];
			var coveredIndices:Array<Int> = [];
			var hasWildcard = false;
			for (c in cases) {
				var pats:Array<String> = [];
				for (v in c.values) {
					var mapped = emitEnumIndexCasePattern(v, enumDecl, enumTypeName, coveredIndices);
					if (mapped == "_") {
						hasWildcard = true;
					} else if (enumInnerIsOpt && mapped != "None" && !StringTools.startsWith(mapped, "Some(")) {
						mapped = "Some(" + mapped + ")";
					}
					pats.push(mapped);
				}
				var bodyText = if (pats.length > 1) {
					emitOrPatternEnumArmBody(c.body, isStmt, wrapSome, expectedTy, enumDecl.fullName);
				} else {
					emitSwitchArmBody(c.body, isStmt, wrapSome, expectedTy);
				};
				if (wrapOptArrayElems) {
					var cElem = arrayElemTypeOf(c.body.ty);
					if (cElem != null && !isNullType(cElem)) {
						bodyText = "{\n    let __arr = " + bodyText + ";\n    __arr.into_iter().map(Some).collect::<Vec<_>>()\n}";
					}
				}
				lines.push(pats.join(" | ") + " => " + bodyText + ",");
			}
			var allCovered = hasWildcard || (!enumInnerIsOpt && enumDecl.ctors.length > 0);
			if (!hasWildcard && !enumInnerIsOpt) {
				for (ctor in enumDecl.ctors) {
					if (coveredIndices.indexOf(ctor.index) < 0) {
						allCovered = false;
						break;
					}
				}
			}
			if (def != null) {
				if (!allCovered) {
					lines.push("_ => " + emitSwitchArmBody(def, isStmt, hasOptArm, expectedTy) + ",");
				}
			} else if (!allCovered) {
				lines.push("_ => " + switchWildcardFallback(isStmt, hasOptArm, expectedTy) + ",");
			}
			if (bindScrutineeTemp) {
				scrutineeAliasRendered.pop();
				scrutineeAliasName.pop();
				scrutineeAliasIsOpt.pop();
				scrutineeAliasExpr.pop();
				return "{\n    let " + swName + " = " + innerText + ";\n    match &" + swName + " {\n" + indentLines(lines, "        ") + "\n    }\n}";
			}
			var innerNeedsClone = !isTypeCopy(enumInner.ty) && !typeContainsTypeParam(enumInner.ty) && switch (stripWrap(enumInner).kind) {
				case ELocal(lv): lastUseMoveIds.indexOf(lv.id) < 0;
				case _: false;
			};
			if (innerText.indexOf(".borrow(") < 0 && innerText.indexOf(".borrow_mut(") < 0) {
				if (StringTools.endsWith(innerText, ".clone()")) {
					return "match &" + innerText.substr(0, innerText.length - 8) + " {\n" + indentLines(lines, "    ") + "\n}";
				}
				if (innerNeedsClone) {
					return "match &" + innerText + " {\n" + indentLines(lines, "    ") + "\n}";
				}
			}
			if (innerNeedsClone && !StringTools.endsWith(innerText, ".clone()")) {
				innerText = innerText + ".clone()";
			}
			return "match " + innerText + " {\n" + indentLines(lines, "    ") + "\n}";
		}
		var subjText = emitExpr(subj, false);
		var subjIsNullString = isOptionExpr(subj) && isStringType(innerNonNull(subj.ty));
		var isStringSwitch = (isStringType(subj.ty) || subjIsNullString) && cases.length > 0;
		if (isStringSwitch) {
			for (c in cases) {
				for (v in c.values) {
					switch (stripWrap(v).kind) {
						case EConst(ICString(_)) | EConst(ICNull) | ELocal(_):
						case _:
							isStringSwitch = false;
					}
				}
			}
		}
		if (isStringSwitch) {
			var sLines:Array<String> = [];
			var hasWildcard = false;
			for (c in cases) {
				var sPats:Array<String> = [];
				var bindLocalName:Null<String> = null;
				for (v in c.values) {
					switch (stripWrap(v).kind) {
						case EConst(ICString(s)):
							var lit = emitRawStringLiteral(s);
							sPats.push(subjIsNullString ? "Some(" + lit + ")" : lit);
						case EConst(ICNull):
							if (subjIsNullString) {
								sPats.push("None");
							} else {
								hasWildcard = true;
								sPats.push("_");
							}
						case ELocal(lv):
							hasWildcard = true;
							var ln = RustImports.toSnakeCase(lv.name);
							bindLocalName = ln;
							sPats.push(subjIsNullString ? "Some(" + ln + ")" : ln);
						case _:
							sPats.push(emitPattern(v, subj.ty));
					}
				}
				var sBody = emitSwitchArmBody(c.body, isStmt, wrapSome, expectedTy);
				if (bindLocalName != null) {
					imports.requireType("runtime.UString", "UString");
					sBody = "{\n    let " + bindLocalName + " = UString::from(" + bindLocalName + ");\n    " + sBody + "\n}";
				}
				sLines.push(sPats.join(" | ") + " => " + sBody + ",");
			}
			if (!hasWildcard) {
				if (def != null) {
					sLines.push("_ => " + emitSwitchArmBody(def, isStmt, hasOptArm, expectedTy) + ",");
				} else {
					sLines.push("_ => " + switchWildcardFallback(isStmt, hasOptArm, expectedTy) + ",");
				}
			}
			if (subjIsNullString) {
				return "{\n    let __sw = " + subjText + ".as_ref().map(|__s| __s.to_utf8_lossy());\n    match __sw.as_deref() {\n" + indentLines(sLines, "        ") + "\n    }\n}";
			}
			return "match " + subjText + ".to_utf8_lossy().as_str() {\n" + indentLines(sLines, "    ") + "\n}";
		}
		var subjIsOpt = isOptionExpr(subj);
		var lines:Array<String> = [];
		var hasWildcard = false;
		var hasLocalBind = false;
		for (c in cases) {
			var pats:Array<String> = [];
			for (v in c.values) {
				if (isNullLiteral(v) && !subjIsOpt) {
					continue;
				}
				var isLocalBind = switch (stripWrap(v).kind) {
					case ELocal(_): true;
					case _: false;
				};
				if (isLocalBind) {
					hasLocalBind = true;
				}
				var p = emitPattern(v, subj.ty);
				if (p == "_") {
					hasWildcard = true;
				} else if (subjIsOpt && !isNullLiteral(v) && !StringTools.startsWith(p, "Some(")) {
					if (!isLocalBind) {
						p = "Some(" + p + ")";
					}
				}
				pats.push(p);
			}
			if (pats.length == 0) {
				continue;
			}
			var bodyText = emitSwitchArmBody(c.body, isStmt, wrapSome, expectedTy);
			lines.push(pats.join(" | ") + " => " + bodyText + ",");
		}
		if (!hasWildcard) {
			if (def != null) {
				lines.push("_ => " + emitSwitchArmBody(def, isStmt, hasOptArm, expectedTy) + ",");
			} else if (!isExhaustiveType(subj.ty)) {
				lines.push("_ => " + switchWildcardFallback(isStmt, hasOptArm, expectedTy) + ",");
			}
		}
		var isBorrowEnumMatch = !hasLocalBind && !subjIsOpt && switch (subj.ty) {
			case TEnum(_, _): true;
			case _: false;
		};
		if (isBorrowEnumMatch && subjText.indexOf(".borrow(") < 0 && subjText.indexOf(".borrow_mut(") < 0 && StringTools.endsWith(subjText, ".clone()")) {
			return "match &" + subjText.substr(0, subjText.length - 8) + " {\n" + indentLines(lines, "    ") + "\n}";
		}
		var subjNeedsClone = !isTypeCopy(subj.ty) && !typeContainsTypeParam(subj.ty) && switch (stripWrap(subj).kind) {
			case ELocal(_): true;
			case _: false;
		};
		if (isBorrowEnumMatch && subjNeedsClone && subjText.indexOf(".borrow(") < 0 && subjText.indexOf(".borrow_mut(") < 0) {
			return "match &" + subjText + " {\n" + indentLines(lines, "    ") + "\n}";
		}
		return "match " + (subjNeedsClone && !StringTools.endsWith(subjText, ".clone()") ? subjText + ".clone()" : subjText) + " {\n" + indentLines(lines, "    ") + "\n}";
	}

	function switchHasOptionArm(cases:Array<IrSwitchCase>, def:Null<IrExpr>):Bool {
		for (c in cases) {
			if (isNullType(c.body.ty) || isOptionExpr(c.body)) {
				return true;
			}
		}
		return def != null && (isNullType(def.ty) || isOptionExpr(def));
	}

	function switchWildcardFallback(isStmt:Bool, wrapSome:Bool, expectedTy:Null<IrType>):String {
		if (isStmt) {
			return "{}";
		}
		if (wrapSome || (expectedTy != null && isNullType(expectedTy))) {
			return "None";
		}
		if (expectedTy == null || isVoidType(expectedTy)) {
			return "{}";
		}
		var dv = defaultValueForType(expectedTy);
		return dv == "Default::default()" ? "unreachable!()" : dv;
	}

	function exprMentionsEnumParamOf(e:IrExpr, enumFullName:String, innerText:String):Bool {
		var found = false;
		walkExpr(e, function(node:IrExpr):Void {
			if (found) return;
			switch (node.kind) {
				case EEnumParameter(pExpr, pEn, _, _) if (pEn == enumFullName):
					var pRaw = emitExpr(pExpr, false);
					if (pRaw == innerText || findScrutineeAliasIndex(pRaw) >= 0) {
						found = true;
					}
				case _:
			}
		});
		return found;
	}

	function tryEmitDirectEnumSwitchArm(
		v:IrExpr,
		body:IrExpr,
		en:IrEnumDecl,
		enumTypeName:String,
		innerText:String,
		coveredIndices:Array<Int>,
		isStmt:Bool,
		wrapSome:Bool,
		expectedTy:Null<IrType>,
		wrapOptArrayElems:Bool
	):Null<String> {
		if (RustType.isStdResultEnum(en.fullName)) {
			return null;
		}
		var node = stripWrap(v);
		switch (node.kind) {
			case EEnumIndex(inner):
				node = stripWrap(inner);
			case _:
		}
		var matchedCtor:Null<bir.IrAst.IrEnumCtor> = null;
		switch (node.kind) {
			case EConst(ICNull):
				if (exprMentionsEnumParamOf(body, en.fullName, innerText)) return null;
				var wildBody = emitSwitchArmBody(body, isStmt, wrapSome, expectedTy);
				if (wrapOptArrayElems) {
					var cElem = arrayElemTypeOf(body.ty);
					if (cElem != null && !isNullType(cElem)) {
						wildBody = "{\n    let __arr = " + wildBody + ";\n    __arr.into_iter().map(Some).collect::<Vec<_>>()\n}";
					}
				}
				return "_ => " + wildBody + ",";
			case EConst(ICInt(idx)):
				for (ctor in en.ctors) {
					if (ctor.index == idx) {
						matchedCtor = ctor;
						break;
					}
				}
			case _:
				return null;
		}
		if (matchedCtor == null) return null;
		var vName = enumTypeName + "::" + RustImports.toUpperCamelCase(matchedCtor.name);
		var pat = vName;
		var bodyToEmit = body;
		var syntheticMovedIds:Array<Int> = [];
		var boundFieldIndices:Array<Int> = [];
		var fieldBindings:Array<String> = [];
		if (matchedCtor.args.length > 0) {
			var bodyNode = stripWrap(body);
			switch (bodyNode.kind) {
				case EBlock(stmts) if (stmts.length >= 2):
					var bindCount = 0;
					while (bindCount < stmts.length - 1) {
						var st = stripWrap(stmts[bindCount]);
						var okBind = false;
						switch (st.kind) {
							case EVar(lv, init) if (init != null && closureBoxedIds.indexOf(lv.id) < 0 && sharedClosureArrays.indexOf(lv.id) < 0 && sharedClosureScalars.indexOf(lv.id) < 0):
								switch (stripWrap(init).kind) {
									case EEnumParameter(pExpr, pEn, pCtor, pIdx)
										if (pEn == en.fullName && pCtor == matchedCtor.name && pIdx >= 0 && pIdx < matchedCtor.args.length && boundFieldIndices.indexOf(pIdx) < 0):
										var fArg = matchedCtor.args[pIdx];
										if (!types.isBoxedEnumField(fArg.ty, en) && !types.isOptionBoxedEnumField(fArg.ty, en)) {
											var pRaw = emitExpr(pExpr, false);
											if (pRaw == innerText || findScrutineeAliasIndex(pRaw) >= 0) {
												var fName = RustImports.toSnakeCase(fArg.name);
												var lName = localName(lv);
												var isMut = mutatedIds.indexOf(lv.id) >= 0 || reassignedLocals.indexOf(lv.id) >= 0;
												var patBind = (isMut ? "mut " : "") + lName;
												fieldBindings.push(fName + ": " + patBind);
												boundFieldIndices.push(pIdx);
												syntheticMovedIds.push(lv.id);
												okBind = true;
											}
										}
									case _:
								}
							case _:
						}
						if (!okBind) break;
						bindCount = bindCount + 1;
					}
					if (bindCount > 0) {
						var restStmts = stmts.slice(bindCount);
						for (rs in restStmts) {
							if (exprMentionsEnumParamOf(rs, en.fullName, innerText)) return null;
						}
						bodyToEmit = {
							kind: EBlock(restStmts),
							ty: body.ty,
							span: body.span,
							useMode: body.useMode,
							floatRole: body.floatRole
						};
					} else {
						if (exprMentionsEnumParamOf(body, en.fullName, innerText)) return null;
					}
				case _:
					if (exprMentionsEnumParamOf(body, en.fullName, innerText)) return null;
			}
			if (fieldBindings.length == 0) {
				pat = vName + " { .. }";
			} else if (fieldBindings.length < matchedCtor.args.length) {
				pat = vName + " { " + fieldBindings.join(", ") + ", .. }";
			} else {
				pat = vName + " { " + fieldBindings.join(", ") + " }";
			}
		} else {
			if (exprMentionsEnumParamOf(body, en.fullName, innerText)) return null;
		}
		if (coveredIndices.indexOf(matchedCtor.index) < 0) {
			coveredIndices.push(matchedCtor.index);
		}
		var savedMoved = lastUseMoveIds.copy();
		var bodyText = if (syntheticMovedIds.length > 0) {
			var blockNode = stripWrap(bodyToEmit);
			var blockStmts = switch (blockNode.kind) {
				case EBlock(list): list;
				case _: [bodyToEmit];
			};
			// Mark single-use non-loop synthetic bindings in this arm as movable.
			for (sid in syntheticMovedIds) {
				if (lastUseMoveIds.indexOf(sid) < 0 && countDirectLocalMentions(blockStmts, sid) == 1) {
					lastUseMoveIds.push(sid);
				}
			}
			var res = emitSwitchArmBody(bodyToEmit, isStmt, wrapSome, expectedTy);
			while (lastUseMoveIds.length > 0) lastUseMoveIds.pop();
			for (m in savedMoved) lastUseMoveIds.push(m);
			res;
		} else {
			emitSwitchArmBody(bodyToEmit, isStmt, wrapSome, expectedTy);
		};
		if (wrapOptArrayElems) {
			var cElem = arrayElemTypeOf(body.ty);
			if (cElem != null && !isNullType(cElem)) {
				bodyText = "{\n    let __arr = " + bodyText + ";\n    __arr.into_iter().map(Some).collect::<Vec<_>>()\n}";
			}
		}
		return pat + " => " + bodyText + ",";
	}

	function countDirectLocalMentions(stmts:Array<IrExpr>, targetId:Int):Int {
		var count = 0;
		var inNested = false;
		function visit(node:IrExpr):Void {
			switch (node.kind) {
				case EWhile(_, _, _) | ERangeFor(_, _, _, _) | EFunction(_):
					var prev = inNested;
					inNested = true;
					walkExprDirect(node, visit);
					inNested = prev;
					return;
				case ELocal(v) if (v.id == targetId):
					count = inNested ? count + 2 : count + 1;
					return;
				case _:
			}
			walkExprDirect(node, visit);
		}
		for (s in stmts) visit(s);
		return count;
	}

	function walkExprDirect(e:IrExpr, fn:IrExpr->Void):Void {
		switch (e.kind) {
			case EConst(_) | ELocal(_) | ETypeExpr(_) | EBreak | EContinue:
			case EArray(t, i): fn(t); fn(i);
			case EBinOp(_, l, r): fn(l); fn(r);
			case EUnOp(_, _, op): fn(op);
			case EField(t, _, _): fn(t);
			case ECall(c, args): fn(c); for (a in args) fn(a);
			case ENew(_, _, args): for (a in args) fn(a);
			case EFunction(func): if (func.body != null) fn(func.body);
			case EVar(_, init): if (init != null) fn(init);
			case EBlock(stmts): for (s in stmts) fn(s);
			case EIf(c, t, el): fn(c); fn(t); if (el != null) fn(el);
			case ERangeFor(_, s, en, b): fn(s); fn(en); fn(b);
			case EWhile(c, b, _): fn(c); fn(b);
			case ESwitch(subj, cases, def, _):
				fn(subj);
				for (c in cases) { for (v in c.values) fn(v); fn(c.body); }
				if (def != null) fn(def);
			case EReturn(v): if (v != null) fn(v);
			case EThrow(v): fn(v);
			case ETry(b, catches): fn(b); for (c in catches) fn(c.body);
			case EObjectDecl(_, fields): for (f in fields) fn(f.expr);
			case EArrayDecl(elems): for (el in elems) fn(el);
			case ECast(ex, _, _) | EMeta(_, ex) | EEnumIndex(ex) | EEnumParameter(ex, _, _, _): fn(ex);
		}
	}

	function emitEnumIndexCasePattern(v:IrExpr, en:IrEnumDecl, enumTypeName:String, coveredIndices:Array<Int>):String {
		var node = stripWrap(v);
		switch (node.kind) {
			case EEnumIndex(inner):
				node = stripWrap(inner);
			case _:
		}
		switch (node.kind) {
			case EConst(ICNull):
				return "_";
			case EConst(ICInt(idx)):
				for (ctor in en.ctors) {
					if (ctor.index == idx) {
						if (coveredIndices.indexOf(idx) < 0) {
							coveredIndices.push(idx);
						}
						var vName = enumTypeName + "::" + RustImports.toUpperCamelCase(ctor.name);
						var wild = RustType.isStdResultEnum(en.fullName) ? "(..)" : " { .. }";
						return ctor.args.length == 0 ? vName : vName + wild;
					}
				}
			case _:
		}
		return emitPattern(v, TEnum(en.fullName, []));
	}

	function emitSwitchArmBody(body:IrExpr, isStmt:Bool, wrapSome:Bool = false, expectedTy:Null<IrType> = null):String {
		if (isStmt && discardingStatementSwitch && isNullLiteral(body)) {
			return "{}";
		}
		var node = stripWrap(body);
		var alreadyOpt = !isStmt && expectedTy != null && isNullType(expectedTy);
		return switch (node.kind) {
			case EBlock(stmts):
				if (stmts.length == 0) {
					(!isStmt && (wrapSome || alreadyOpt)) ? "None" : "{}";
				} else {
					var inner = emitBlockLines(body, !isStmt, expectedTy);
					if (wrapSome && !alreadyOpt && inner.length > 0) {
						var lastIdx = inner.length - 1;
						var lastLine = inner[lastIdx];
						var lastNode = stripWrap(stmts[stmts.length - 1]);
						var trimmedLast = StringTools.trim(lastLine);
						if (!isNullLiteral(lastNode) && trimmedLast != "None" && !StringTools.startsWith(trimmedLast, "Some(") && !StringTools.endsWith(lastLine, ";") && !StringTools.startsWith(trimmedLast, "return ") && !isOptionExpr(lastNode)) {
							inner[lastIdx] = "Some(" + lastLine + ")";
						}
					}
					"{\n" + indentLines(inner, "    ") + "\n}";
				}
			case _:
				if (isStmt) {
					var stLines = emitStmt(body);
					if (stLines.length == 0) "{}" else "{ " + stLines.join(" ") + " }";
				} else {
					var exprText = if (expectedTy != null) {
						switch (node.kind) {
							case EIf(c, t, e): emitIf(c, t, e, false, expectedTy, expectedTy != null && !isNullType(expectedTy) && currentReturnType != null && !isNullType(currentReturnType));
							case ESwitch(s, cs, d, _): emitSwitch(s, cs, d, false, expectedTy);
							case EArrayDecl(elements):
								var elemTy = arrayElemTypeOf(expectedTy);
								if (elemTy != null) {
									var built = emitArrayDecl(elements, elemTy);
									isNullType(expectedTy) ? "Some(" + built + ")" : built;
								} else {
									coerceExpr(body, expectedTy);
								}
							case _: coerceExpr(body, expectedTy);
						}
					} else {
						emitExpr(body, false);
					};
					if (StringTools.endsWith(exprText, ";")) {
						"{ " + exprText + " }";
					} else if (wrapSome && !alreadyOpt && !isNullLiteral(node) && exprText != "None" && !StringTools.startsWith(exprText, "Some(") && !isOptionExpr(node)) {
						"Some(" + exprText + ")";
					} else {
						exprText;
					}
				}
		};
	}

	function emitReturn(value:Null<IrExpr>):String {
		if (value == null) {
			return isFallible ? "return Ok(());" : "return;";
		}
		var savedMoved = lastUseMoveIds.copy();
		if (closureDepth == 0) {
			var retLocals:Array<Int> = [];
			var retUnsafe:Array<Int> = [];
			var inNested = false;
			function collectRet(node:IrExpr):Void {
				switch (node.kind) {
					case EWhile(_, _, _) | ERangeFor(_, _, _, _) | EFunction(_):
						var prev = inNested;
						inNested = true;
						walkExprDirect(node, collectRet);
						inNested = prev;
						return;
					case ELocal(v):
						if (inNested) {
							if (retUnsafe.indexOf(v.id) < 0) retUnsafe.push(v.id);
						} else if (
							(paramVarIds.indexOf(v.id) < 0 || ownedNonCopyParamIds.indexOf(v.id) >= 0)
							&& !isBorrowedLocal(v)
							&& borrowedLoopVarIds.indexOf(v.id) < 0
							&& borrowedVecAliasIds.indexOf(v.id) < 0
							&& borrowedArrayElemIds.indexOf(v.id) < 0
							&& sharedClosureArrays.indexOf(v.id) < 0
							&& sharedClosureScalars.indexOf(v.id) < 0
							&& closureBoxedIds.indexOf(v.id) < 0
						) {
							retLocals.push(v.id);
						}
						return;
					case _:
				}
				walkExprDirect(node, collectRet);
			}
			collectRet(value);
			for (lid in retLocals) {
				if (retUnsafe.indexOf(lid) >= 0) continue;
				var cnt = 0;
				for (other in retLocals) {
					if (other == lid) cnt = cnt + 1;
				}
				if (cnt == 1 && lastUseMoveIds.indexOf(lid) < 0) {
					lastUseMoveIds.push(lid);
				}
			}
		}
		if (returnBreakLabel != null) {
			var brVal = value != null ? (returnBreakType != null ? coerceExpr(value, returnBreakType) : emitExpr(value, false)) : "()";
			while (lastUseMoveIds.length > 0) lastUseMoveIds.pop();
			for (m in savedMoved) lastUseMoveIds.push(m);
			return "break '" + returnBreakLabel + " " + brVal + ";";
		}
		if (currentReturnType != null && !isNullType(currentReturnType) && isNullLiteral(value)) {
			while (lastUseMoveIds.length > 0) lastUseMoveIds.pop();
			for (m in savedMoved) lastUseMoveIds.push(m);
			return "unreachable!();";
		}
		var rendered = currentReturnType != null ? coerceExpr(value, currentReturnType) : emitExpr(value, false);
		if (currentReturnType != null && !isNullType(currentReturnType) && (isFloatType(currentReturnType) || isIntType(currentReturnType))) {
			var vInner = stripWrap(value);
			var vTy = switch (vInner.kind) {
				case ELocal(lv): lv.ty;
				case _: vInner.ty;
			};
			switch (IrQueries.follow(vTy, symtab)) {
				case TAbstract(absFullName, _, _):
					var absDecl = symtab.findAbstract(absFullName);
					if (absDecl != null && RustType.isValueTypeAbstract(absDecl) && !StringTools.endsWith(rendered, ".0")) {
						rendered = "(" + rendered + ").0";
					}
				case _:
			}
		}
		while (lastUseMoveIds.length > 0) lastUseMoveIds.pop();
		for (m in savedMoved) lastUseMoveIds.push(m);
		return isFallible ? "return Ok(" + rendered + ");" : "return " + rendered + ";";
	}

	function emitThrow(value:IrExpr):String {
		var rendered = emitExpr(value, false);
		if (isFallible) {
			if (errorTypeName != null && errorTypeName.length > 0 && rendered.indexOf(errorTypeName + "::") != 0) {
				return "return Err(" + errorTypeName + "::from(" + rendered + "));";
			}
			return "return Err(" + rendered + ");";
		}
		return "std::panic::panic_any(" + rendered + ");";
	}

	function emitTry(body:IrExpr, catches:Array<{local:IrVar, body:IrExpr, span:bir.IrAst.IrSpan}>):String {
		var tryLines = emitBlockLines(body, true);
		var resultVar = "__brbr_try_res";
		var errTyStr = catches.length > 0 ? types.of(catches[0].local.ty, false) : "_";
		if (errTyStr == "Exception" || errTyStr == "haxe.Exception") {
			imports.requireType("runtime.UString", "UString");
			errTyStr = "UString";
		}
		var buf = "let " + resultVar + " = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {\n"
			+ indentLines(tryLines, "    ") + "\n}));\n";
		buf += "match " + resultVar + " {\n";
		buf += "    Ok(_) => (),\n";
		if (catches.length >= 1) {
			var c = catches[0];
			var catchName = localName(c.local);
			var cLines = emitBlockLines(c.body, true);
			buf += "    Err(__brbr_payload) => {\n";
			buf += "        let " + catchName + ": " + errTyStr + " = if let Some(__s) = __brbr_payload.downcast_ref::<" + errTyStr + ">() { __s.clone() } else if let Some(__s) = __brbr_payload.downcast_ref::<&str>() { UString::from(*__s) } else if let Some(__s) = __brbr_payload.downcast_ref::<String>() { UString::from(__s.as_str()) } else { std::panic::resume_unwind(__brbr_payload) };\n";
			buf += indentLines(cLines, "        ") + "\n";
			buf += "    },\n";
		}
		buf += "}";
		return buf;
	}

	// ------------------------------------------------------------------
	// Expression lowering
	// ------------------------------------------------------------------

	function emitExpr(e:IrExpr, isStmt:Bool):String {
		var node = stripWrap(e);
		return switch (node.kind) {
			case EConst(c):
				switch (c) {
					case ICNull:
						isStmt ? "()" : emitConst(c, node.ty);
					case _:
						emitConst(c, node.ty);
				}
			case ELocal(v):
				emitLocal(v);
			case EArray(target, index):
				emitArrayAccess(target, index);
			case EBinOp(op, lhs, rhs):
				emitBinOp(op, lhs, rhs, node.ty, isStmt);
			case EUnOp(op, isPostfix, operand):
				emitUnOp(op, isPostfix, operand, node.ty);
			case EField(target, fieldName, isStatic):
				emitField(target, fieldName, isStatic, node.ty);
			case ETypeExpr(fullName):
				emitTypeExpr(fullName);
			case ECall(callee, args):
				emitCall(callee, args, node.ty);
			case ENew(classFullName, _, args):
				emitNew(classFullName, args, node.ty);
			case EFunction(func):
				emitClosure(func);
			case EVar(v, init):
				emitVarDecl(v, init);
			case EBlock(stmts):
				emitBlockExpr(stmts);
			case EIf(cond, thenB, elseB):
				emitIf(cond, thenB, elseB, false);
			case EWhile(cond, body, isDoWhile):
				emitWhile(cond, body, isDoWhile);
			case ERangeFor(iterVar, startExpr, endExpr, body):
				emitRangeFor(iterVar, startExpr, endExpr, body);
			case ESwitch(subj, cases, def, _):
				emitSwitch(subj, cases, def, false);
			case ETry(body, catches):
				emitTry(body, catches);
			case EReturn(value):
				var retText = emitReturn(value);
				StringTools.endsWith(retText, ";") ? retText.substr(0, retText.length - 1) : retText;
			case EBreak:
				"break";
			case EContinue:
				"continue";
			case EThrow(value):
				emitThrow(value);
			case ECast(inner, targetTy, castKind):
				emitCast(inner, targetTy, castKind);
			case EArrayDecl(elements):
				emitArrayDecl(elements, arrayElemTypeOf(node.ty));
			case EObjectDecl(typeId, fields):
				emitObjectDecl(typeId, fields, node.ty);
			case EMeta(_, inner):
				emitExpr(inner, isStmt);
			case EEnumIndex(expr):
				emitEnumIndex(expr);
			case EEnumParameter(expr, enumFullName, ctorName, paramIndex):
				emitEnumParameter(expr, enumFullName, ctorName, paramIndex, node.ty);
		};
	}

	function arrayElemTypeOf(ty:IrType):Null<IrType> {
		var inner = isNullType(ty) ? innerNonNull(ty) : ty;
		return switch (IrQueries.follow(inner, symtab)) {
			case TClass(fullName, params) if ((fullName == "Array" || fullName == "std.ReadOnlyArray") && params.length == 1): params[0];
			case _: null;
		};
	}

	function emitComprehensionBody(body:IrExpr, accName:String):Null<String> {
		var b = stripWrap(body);
		return switch (b.kind) {
			case EIf(cond, thenExpr, null):
				var tPush = emitComprehensionBody(thenExpr, accName);
				if (tPush == null) null else "if " + emitCondition(cond) + " { " + tPush + " }";
			case EBlock(exprs) if (exprs.length > 0):
				var parts:Array<String> = [];
				var i = 0;
				while (i < exprs.length - 1) {
					parts.push(emitStmt(exprs[i]) + ";");
					i = i + 1;
				}
				var lastPush = emitComprehensionBody(exprs[exprs.length - 1], accName);
				if (lastPush == null) null else {
					parts.push(lastPush);
					parts.join(" ");
				};
			case ERangeFor(_, _, _, _) | EWhile(_, _, _):
				null;
			case _:
				var valText = emitExpr(b, false);
				accName + ".push(" + valText + ");";
		};
	}

	function emitComprehensionLoop(loopExpr:IrExpr):Null<String> {
		var accName = "__comp";
		return switch (loopExpr.kind) {
			case ERangeFor(iterVar, startExpr, endExpr, body):
				var pushBody = emitComprehensionBody(body, accName);
				if (pushBody == null) return null;
				var vName = localName(iterVar);
				var sText = emitExpr(startExpr, false);
				var eText = emitExpr(endExpr, false);
				"{ let mut " + accName + " = Vec::new(); for " + vName + " in " + sText + ".." + eText + " { " + pushBody + " } " + accName + " }";
			case EWhile(cond, body, false):
				var pushBody = emitComprehensionBody(body, accName);
				if (pushBody == null) return null;
				"{ let mut " + accName + " = Vec::new(); while " + emitCondition(cond) + " { " + pushBody + " } " + accName + " }";
			case _:
				null;
		};
	}

	function findCommonInterfaceForElements(elements:Array<IrExpr>):Null<String> {
		var distinctClasses:Array<String> = [];
		var common:Null<Array<String>> = null;
		for (el in elements) {
			var elNonNull = innerNonNull(el.ty);
			var clsFull:Null<String> = switch (IrQueries.follow(elNonNull, symtab)) {
				case TClass(fn, _): fn;
				case _: null;
			};
			if (clsFull == null) {
				return null;
			}
			var clsDecl = symtab.findClass(clsFull);
			if (clsDecl == null || clsDecl.interfaces.length == 0) {
				return null;
			}
			if (distinctClasses.indexOf(clsFull) < 0) {
				distinctClasses.push(clsFull);
			}
			var elIfaces:Array<String> = [];
			for (ifaceTy in clsDecl.interfaces) {
				var iCls = classOfType(ifaceTy);
				if (iCls != null && elIfaces.indexOf(iCls.fullName) < 0) {
					elIfaces.push(iCls.fullName);
				}
			}
			if (common == null) {
				common = elIfaces;
			} else {
				var next:Array<String> = [];
				for (c in common) {
					if (elIfaces.indexOf(c) >= 0) {
						next.push(c);
					}
				}
				common = next;
			}
			if (common.length == 0) {
				return null;
			}
		}
		if (distinctClasses.length < 2 || common == null || common.length != 1) {
			return null;
		}
		return common[0];
	}

	function emitArrayDecl(elements:Array<IrExpr>, elemTy:Null<IrType>):String {
		if (elements.length == 1) {
			var only = stripWrap(elements[0]);
			switch (only.kind) {
				case ERangeFor(_, _, _, _) | EWhile(_, _, _):
					var loopCode = emitComprehensionLoop(only);
					if (loopCode != null) {
						return loopCode;
					}
				case _:
			}
		}
		var items:Array<String> = [];
		for (el in elements) {
			var elNode = stripWrap(el);
			var elText = switch (elNode.kind) {
				case EObjectDecl(typeId, fields) if (elemTy != null && anonFieldsOf(elemTy) != null && types.of(elemTy).length > 0 && types.of(elemTy) != types.of(elNode.ty)):
					emitObjectDecl(typeId, fields, elemTy);
				case _:
					emitExpr(el, false);
			};
			if (elemTy != null && !isNullType(elemTy) && isOptionExpr(el) && !isNullLiteral(el) && !StringTools.startsWith(elText, "(match &") && !StringTools.startsWith(elText, "match &")) {
				elText = "(match &" + elText + " { Some(__v) => __v.clone(), None => unreachable!() })";
			}
			if (elemTy != null && isFloatType(innerNonNull(elemTy)) && isIntType(el.ty)) {
				switch (elNode.kind) {
					case EConst(ICInt(iv)):
						elText = Std.string(iv) + ".0";
					case _:
						elText = RustConversions.intToFloat(elText);
				}
			}
			var elIsLocalNonCopy = switch (elNode.kind) {
				case ELocal(_): !isTypeCopy(el.ty) && !isStringType(el.ty) && !isArrayType(el.ty);
				case _: false;
			};
			if (elIsLocalNonCopy && !StringTools.endsWith(elText, ".clone()")) {
				elText = elText + ".clone()";
			} else if (isStaticConstStringExpr(el)) {
				elText = elText + ".to_ustring()";
			} else {
				var elIsStrParam = switch (elNode.kind) {
					case ELocal(lv): paramVarIds.indexOf(lv.id) >= 0 && isStringType(lv.ty) && !isNullType(lv.ty) && optionLocalIds.indexOf(lv.id) < 0;
					case _: false;
				};
				if (elIsStrParam && !StringTools.endsWith(elText, ".to_ustring()")) {
					elText = elText + ".to_ustring()";
				} else {
					var elIsNonCopyLocal = switch (elNode.kind) {
						case ELocal(lv): !isTypeCopy(lv.ty) && !StringTools.endsWith(elText, ".clone()");
						case _: false;
					};
					if (elIsNonCopyLocal && !StringTools.endsWith(elText, ".to_ustring()")) {
						elText = elText + ".clone()";
					}
				}
			}
			if (elemTy != null && isReadOnlyArrayType(innerNonNull(elemTy)) && !StringTools.startsWith(elText, "SharedSlice::")) {
				imports.requireType("std.ReadOnlyArray", "SharedSlice");
				var elIsRo = isReadOnlyArrayType(innerNonNull(el.ty));
				if (StringTools.startsWith(elText, "vec![") || (isArrayType(innerNonNull(el.ty)) && !elIsRo)) {
					elText = "SharedSlice::from_vec(" + elText + ")";
				} else if (elIsRo) {
					elText = "SharedSlice::from_vec(" + elText + ".to_vec())";
				}
			}
			var targetIfaceFull:Null<String> = null;
			if (elemTy != null) {
				switch (IrQueries.follow(innerNonNull(elemTy), symtab)) {
					case TInterface(ifaceFull, _): targetIfaceFull = ifaceFull;
					case _:
				}
			}
			if (targetIfaceFull == null && elements.length > 1) {
				targetIfaceFull = findCommonInterfaceForElements(elements);
			}
			if (targetIfaceFull != null) {
				var elNonNull = innerNonNull(el.ty);
				var elIsSameIface = switch (IrQueries.follow(elNonNull, symtab)) {
					case TInterface(ef, _): ef == targetIfaceFull;
					case _: false;
				};
				var elInnerIsSameIface = switch (stripWrap(el).kind) {
					case ECast(innerCast, _, _):
						switch (IrQueries.follow(innerNonNull(innerCast.ty), symtab)) {
							case TInterface(ef, _): ef == targetIfaceFull;
							case _: false;
						}
					case _: elIsSameIface;
				};
				if ((!elIsSameIface || !elInnerIsSameIface) && elText != "None" && !StringTools.endsWith(elText, ">>")) {
					var ifaceDecl = symtab.findClass(targetIfaceFull);
					if (ifaceDecl != null) {
						var ifaceMod = types.moduleOf(targetIfaceFull);
						if (ifaceMod.length > 0 && ifaceMod != imports.selfModule) {
							imports.requireType(ifaceMod, ifaceDecl.name);
						}
						var ifaceRust = RustImports.declarationName(ifaceMod, ifaceDecl.name);
						var elRust = types.of(elNonNull, false);
						imports.require("std::rc::Rc");
						imports.require("std::cell::RefCell");
						if (StringTools.startsWith(elRust, "Rc<RefCell<")) {
							elText = elText + " as Rc<RefCell<dyn " + ifaceRust + ">>";
						} else {
							elText = "Rc::new(RefCell::new(" + elText + ")) as Rc<RefCell<dyn " + ifaceRust + ">>";
						}
					}
				}
			}
			if (elemTy != null && isNullType(elemTy) && !isOptionExpr(el) && !isNullLiteral(el) && !StringTools.startsWith(elText, "Some(") && elText != "None") {
				elText = "Some(" + elText + ")";
			}
			items.push(elText);
		}
		return "vec![" + items.join(", ") + "]";
	}

	function emitConst(c:IrConst, ty:IrType):String {
		return switch (c) {
			case ICInt(v):
				var intStr = Std.string(v);
				if (isFloatType(ty)) {
					intStr + ".0";
				} else {
					var targetRustTy = types.of(ty);
					if (targetRustTy == "u32" || targetRustTy == "u64" || targetRustTy == "usize" || targetRustTy == "i64" || targetRustTy == "isize") {
						intStr;
					} else {
						RustDecl.signedI32Literal(v);
					}
				}
			case ICFloat(s):
				normalizeFloatLiteral(s);
			case ICString(s):
				emitStringLiteral(s);
			case ICBool(b):
				b ? "true" : "false";
			case ICNull:
				"None";
			case ICThis:
				thisBindingName;
			case ICSuper:
				"self";
		};
	}

	function emitRawStringLiteral(s:String):String {
		var escaped = StringTools.replace(s, "\\", "\\\\");
		escaped = StringTools.replace(escaped, "\"", "\\\"");
		escaped = StringTools.replace(escaped, "\n", "\\n");
		escaped = StringTools.replace(escaped, "\r", "\\r");
		escaped = StringTools.replace(escaped, "\t", "\\t");
		return "\"" + escaped + "\"";
	}

	function emitStringLiteral(s:String):String {
		imports.requireType("runtime.UString", "UString");
		var units:Array<String> = [];
		var i = 0;
		while (i < s.length) {
			var code = s.charCodeAt(i);
			if (code == null) {
				i = i + 1;
				continue;
			}
			if (code >= 0x10000) {
				var c = code - 0x10000;
				units.push(Std.string(0xD800 + (c >> 10)) + "u16");
				units.push(Std.string(0xDC00 + (c & 0x3FF)) + "u16");
			} else {
				units.push(Std.string(code) + "u16");
			}
			i = i + 1;
		}
		if (units.length > 10) {
			return "UString::from_static(&[" + units.join(", ") + "])";
		}
		return "UString::from(" + emitRawStringLiteral(s) + ")";
	}

	function emitLocal(v:IrVar):String {
		var sub = lookupIntString(substNames, v.id);
		if (sub != null) {
			return sub;
		}
		var name = localName(v);
		if (closureBoxedIds.indexOf(v.id) >= 0 && !renderingAssignTargetReceiver) {
			return isTypeCopy(v.ty) ? "({ let __v = *" + name + ".borrow(); __v })" : "({ let __v = " + name + ".borrow().clone(); __v })";
		}
		if (borrowedLoopVarIds.indexOf(v.id) >= 0 && isTypeCopy(v.ty)) {
			return "*" + name;
		}
		return name;
	}

	function receiverChainHasOption(e:IrExpr):Bool {
		var cur = stripWrap(e);
		while (true) {
			switch (cur.kind) {
				case EField(obj, _, false):
					if (isOptionExpr(obj)) return true;
					cur = stripWrap(obj);
				case EArray(arr, _):
					if (isOptionExpr(arr)) return true;
					cur = stripWrap(arr);
				case _:
					return false;
			}
		}
	}

	static function stripBorrowCloneWrap(s:String):String {
		var prefix = "({ let __v = ";
		var suffix = ".clone(); __v })";
		if (StringTools.startsWith(s, prefix) && StringTools.endsWith(s, suffix)) {
			return s.substr(prefix.length, s.length - prefix.length - suffix.length);
		}
		var hPrefix = "({ let __handle_read = ";
		var hSuffix = ".clone(); __handle_read })";
		if (StringTools.startsWith(s, hPrefix) && StringTools.endsWith(s, hSuffix)) {
			return s.substr(hPrefix.length, s.length - hPrefix.length - hSuffix.length);
		}
		return s;
	}

	function emitArrayAccess(target:IrExpr, index:IrExpr):String {
		var targetText = emitExpr(target, false);
		var prevRecv = renderingAssignTargetReceiver;
		renderingAssignTargetReceiver = false;
		var indexText = emitNonOptionOperand(index);
		renderingAssignTargetReceiver = prevRecv;
		var idxExpr = emitArrayIndexExpr(index, indexText);
		var targetIsOptField = receiverChainHasOption(target);
		var vecPath = (targetIsOptField || renderingAssignTargetReceiver) ? null : RustPlaceBorrow.ownedVecFieldIndexPath(placeBorrowHost(), target);
		var base = vecPath != null
			? vecPath
			: ((!renderingAssignTargetReceiver && !isOptionExpr(target) && !isBorrowedHandleExpr(target))
				? stripBorrowCloneWrap(targetText)
				: targetText);
		if (isBorrowedHandleExpr(target)) {
			return base + (renderingAssignTargetReceiver ? ".borrow_mut()[" : ".borrow()[") + idxExpr + "]" + (renderingAssignTargetReceiver ? "" : ".clone()");
		}
		var isProcessArgs = switch (stripWrap(target).kind) {
			case ELocal(lv): processArgsLocalIds.indexOf(lv.id) >= 0;
			case _: false;
		};
		var elemClone = (!renderingAssignTargetReceiver && (isProcessArgs || isHandleOrNonCopyArrayElem(isNullType(target.ty) ? innerNonNull(target.ty) : target.ty))) ? ".clone()" : "";
		if (isOptionExpr(target) && !renderingAssignTargetReceiver) {
			return "(match " + base + " { Some(ref __arr) => __arr[" + idxExpr + "]" + elemClone + ", None => unreachable!() })";
		}
		return base + "[" + idxExpr + "]" + elemClone;
	}

	function isHandleOrNonCopyArrayElem(arrTy:IrType):Bool {
		return switch (IrQueries.follow(arrTy, symtab)) {
			case TClass(fullName, params) if ((fullName == "Array" || fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray") && params.length == 1):
				!isTypeCopy(params[0]);
			case TAbstract(fullName, params, _) if ((fullName == "Array" || fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray") && params.length == 1):
				!isTypeCopy(params[0]);
			case _: false;
		};
	}

	static function normalizeFloatLiteral(s:String):String {
		var out = s;
		if (StringTools.startsWith(out, ".")) {
			out = "0" + out;
		} else if (StringTools.startsWith(out, "-.")) {
			out = "-0" + out.substr(1);
		} else if (StringTools.startsWith(out, "+.")) {
			out = "+0" + out.substr(1);
		}
		if (out.indexOf(".") < 0 && out.indexOf("e") < 0 && out.indexOf("E") < 0) {
			out += ".0";
		}
		return out;
	}

	function unwrapValueAbsNumeric(e:IrExpr, text:String):String {
		var inner = isNullType(e.ty) ? innerNonNull(e.ty) : e.ty;
		var followed = IrQueries.follow(inner, symtab);
		var resolved = switch (inner) {
			case TAbstract(_, _, _): inner;
			case _: followed;
		};
		return switch (resolved) {
			case TAbstract(absFullName, _, underlying):
				var absDecl = view.getAbstract(absFullName);
				if (absDecl == null) absDecl = symtab.findAbstract(absFullName);
				if (absDecl != null && RustType.isValueTypeAbstract(absDecl)) {
					var cur = IrQueries.follow(absDecl.underlying, symtab);
					var isNum = RustType.isFloatRepresentation(absDecl);
					var depth = 0;
					while (!isNum && depth < 6) {
						depth++;
						switch (cur) {
							case TInt(_) | TFloat(_):
								isNum = true;
							case TAbstract(un, _, u2):
								if (un == "Int" || un == "Float" || un == "StdTypes.Int" || un == "StdTypes.Float" || un == "TiqianFloat" || StringTools.endsWith(un, ".TiqianFloat")) {
									isNum = true;
								} else {
									var uDecl = view.getAbstract(un);
									if (uDecl == null) uDecl = symtab.findAbstract(un);
									cur = IrQueries.follow(uDecl != null ? uDecl.underlying : u2, symtab);
								}
							case _:
								break;
						}
					}
					isNum ? text + ".0" : text;
				} else {
					text;
				}
			case _: text;
		};
	}

	function emitBinOp(op:IrBinOp, lhs:IrExpr, rhs:IrExpr, resultTy:IrType, isStmt:Bool):String {
		lhs = unwrapReturnValue(lhs);
		rhs = unwrapReturnValue(rhs);
		return switch (op) {
			case BOAssign:
				emitAssign(lhs, rhs);
			case BOAssignOp(inner):
				emitAssignOp(inner, lhs, rhs);
			case BOAdd:
				if (isStringType(resultTy) || isStringType(lhs.ty) || isStringType(rhs.ty)) {
					emitStringConcat(lhs, rhs);
				} else {
					var addIsFloat = isFloatType(lhs.ty) || isFloatType(rhs.ty) || isFloatType(resultTy);
					var addL = wrapBinOpOperand(lhs, unwrapValueAbsNumeric(lhs, emitNonOptionOperand(lhs)), 8, false, true);
					var addR = wrapBinOpOperand(rhs, unwrapValueAbsNumeric(rhs, emitNonOptionOperand(rhs)), 8, true, true);
					if (addIsFloat) {
						if ((isFloatType(lhs.ty) || isFloatType(resultTy)) && isIntType(rhs.ty)) addR = "(" + addR + ") as f64";
						if ((isFloatType(rhs.ty) || isFloatType(resultTy)) && isIntType(lhs.ty)) addL = "(" + addL + ") as f64";
						addL + " + " + addR;
					} else if (isIntType(lhs.ty) && isIntType(rhs.ty) && !isFloatType(resultTy)) {
						"i32::wrapping_add(" + addL + ", " + addR + ")";
					} else {
						addL + " + " + addR;
					}
				}
			case BOSub:
				var subIsFloat = isFloatType(lhs.ty) || isFloatType(rhs.ty) || isFloatType(resultTy);
				var subL = wrapBinOpOperand(lhs, unwrapValueAbsNumeric(lhs, emitNonOptionOperand(lhs)), 8, false, true);
				var subR = wrapBinOpOperand(rhs, unwrapValueAbsNumeric(rhs, emitNonOptionOperand(rhs)), 8, true, false);
				if (subIsFloat) {
					if ((isFloatType(lhs.ty) || isFloatType(resultTy)) && isIntType(rhs.ty)) subR = "(" + subR + ") as f64";
					if ((isFloatType(rhs.ty) || isFloatType(resultTy)) && isIntType(lhs.ty)) subL = "(" + subL + ") as f64";
					subL + " - " + subR;
				} else if (isIntType(lhs.ty) && isIntType(rhs.ty) && !isFloatType(resultTy)) {
					"i32::wrapping_sub(" + subL + ", " + subR + ")";
				} else {
					subL + " - " + subR;
				}
			case BOMul:
				var mulIsFloat = isFloatType(lhs.ty) || isFloatType(rhs.ty) || isFloatType(resultTy);
				var mulL = wrapBinOpOperand(lhs, unwrapValueAbsNumeric(lhs, emitNonOptionOperand(lhs)), 9, false, true);
				var mulR = wrapBinOpOperand(rhs, unwrapValueAbsNumeric(rhs, emitNonOptionOperand(rhs)), 9, true, true);
				if (mulIsFloat) {
					if ((isFloatType(lhs.ty) || isFloatType(resultTy)) && isIntType(rhs.ty)) mulR = "(" + mulR + ") as f64";
					if ((isFloatType(rhs.ty) || isFloatType(resultTy)) && isIntType(lhs.ty)) mulL = "(" + mulL + ") as f64";
					mulL + " * " + mulR;
				} else if (isIntType(lhs.ty) && isIntType(rhs.ty) && !isFloatType(resultTy)) {
					"i32::wrapping_mul(" + mulL + ", " + mulR + ")";
				} else {
					mulL + " * " + mulR;
				}
			case BODiv:
				if (isIntType(lhs.ty) && isIntType(rhs.ty)) {
					"((" + unwrapValueAbsNumeric(lhs, emitNonOptionOperand(lhs)) + ") as f64) / ((" + unwrapValueAbsNumeric(rhs, emitNonOptionOperand(rhs)) + ") as f64)";
				} else {
					var divL = wrapBinOpOperand(lhs, unwrapValueAbsNumeric(lhs, emitNonOptionOperand(lhs)), 9, false, true);
					var divR = wrapBinOpOperand(rhs, unwrapValueAbsNumeric(rhs, emitNonOptionOperand(rhs)), 9, true, false);
					if (isIntType(lhs.ty)) divL = "(" + divL + ") as f64";
					if (isIntType(rhs.ty)) divR = "(" + divR + ") as f64";
					divL + " / " + divR;
				}
			case BOMod:
				var modL = wrapBinOpOperand(lhs, unwrapValueAbsNumeric(lhs, emitNonOptionOperand(lhs)), 9, false, true);
				var modR = wrapBinOpOperand(rhs, unwrapValueAbsNumeric(rhs, emitNonOptionOperand(rhs)), 9, true, false);
				if ((isFloatType(lhs.ty) || isFloatType(resultTy)) && isIntType(rhs.ty)) modR = "(" + modR + ") as f64";
				if ((isFloatType(rhs.ty) || isFloatType(resultTy)) && isIntType(lhs.ty)) modL = "(" + modL + ") as f64";
				modL + " % " + modR;
			case BOEq:
				emitEq(lhs, rhs, false);
			case BONotEq:
				emitEq(lhs, rhs, true);
			case BOLt:
				var ltL = wrapCastOperand(wrapBinOpOperand(lhs, emitNonOptionOperand(lhs), 3, false, false));
				var ltR = wrapBinOpOperand(rhs, emitNonOptionOperand(rhs), 3, true, false);
				var ltLTy = isNullType(lhs.ty) ? innerNonNull(lhs.ty) : lhs.ty;
				var ltRTy = isNullType(rhs.ty) ? innerNonNull(rhs.ty) : rhs.ty;
				if (isFloatType(ltLTy) && isIntType(ltRTy)) ltR = "((" + ltR + ") as f64)";
				else if (isIntType(ltLTy) && isFloatType(ltRTy)) ltL = "((" + ltL + ") as f64)";
				ltL + " < " + ltR;
			case BOLtEq:
				var leL = wrapCastOperand(wrapBinOpOperand(lhs, emitNonOptionOperand(lhs), 3, false, false));
				var leR = wrapBinOpOperand(rhs, emitNonOptionOperand(rhs), 3, true, false);
				var leLTy = isNullType(lhs.ty) ? innerNonNull(lhs.ty) : lhs.ty;
				var leRTy = isNullType(rhs.ty) ? innerNonNull(rhs.ty) : rhs.ty;
				if (isFloatType(leLTy) && isIntType(leRTy)) leR = "((" + leR + ") as f64)";
				else if (isIntType(leLTy) && isFloatType(leRTy)) leL = "((" + leL + ") as f64)";
				leL + " <= " + leR;
			case BOGt:
				var gtL = wrapCastOperand(wrapBinOpOperand(lhs, emitNonOptionOperand(lhs), 3, false, false));
				var gtR = wrapBinOpOperand(rhs, emitNonOptionOperand(rhs), 3, true, false);
				var gtLTy = isNullType(lhs.ty) ? innerNonNull(lhs.ty) : lhs.ty;
				var gtRTy = isNullType(rhs.ty) ? innerNonNull(rhs.ty) : rhs.ty;
				if (isFloatType(gtLTy) && isIntType(gtRTy)) gtR = "((" + gtR + ") as f64)";
				else if (isIntType(gtLTy) && isFloatType(gtRTy)) gtL = "((" + gtL + ") as f64)";
				gtL + " > " + gtR;
			case BOGtEq:
				var geL = wrapCastOperand(wrapBinOpOperand(lhs, emitNonOptionOperand(lhs), 3, false, false));
				var geR = wrapBinOpOperand(rhs, emitNonOptionOperand(rhs), 3, true, false);
				var geLTy = isNullType(lhs.ty) ? innerNonNull(lhs.ty) : lhs.ty;
				var geRTy = isNullType(rhs.ty) ? innerNonNull(rhs.ty) : rhs.ty;
				if (isFloatType(geLTy) && isIntType(geRTy)) geR = "((" + geR + ") as f64)";
				else if (isIntType(geLTy) && isFloatType(geRTy)) geL = "((" + geL + ") as f64)";
				geL + " >= " + geR;
			case BOAnd:
				emitBitwiseOperand(lhs) + " & " + emitBitwiseOperand(rhs);
			case BOOr:
				emitBitwiseOperand(lhs) + " | " + emitBitwiseOperand(rhs);
			case BOXor:
				emitBitwiseOperand(lhs) + " ^ " + emitBitwiseOperand(rhs);
			case BOBoolAnd:
				var l = emitCondition(lhs);
				var r = emitCondition(rhs);
				var lIsOr = switch (stripWrap(lhs).kind) { case EBinOp(BOBoolOr, _, _): true; case _: false; };
				var rIsOr = switch (stripWrap(rhs).kind) { case EBinOp(BOBoolOr, _, _): true; case _: false; };
				var lWrap = lIsOr || StringTools.startsWith(l, "{");
				var rWrap = rIsOr || StringTools.startsWith(r, "{");
				(lWrap ? "(" + l + ")" : l) + " && " + (rWrap ? "(" + r + ")" : r);
			case BOBoolOr:
				var l = emitCondition(lhs);
				var r = emitCondition(rhs);
				var lWrap = StringTools.startsWith(l, "{");
				var rWrap = StringTools.startsWith(r, "{");
				(lWrap ? "(" + l + ")" : l) + " || " + (rWrap ? "(" + r + ")" : r);
			case BOShl:
				emitBitwiseOperand(lhs) + " << " + emitBitwiseOperand(rhs);
			case BOShr:
				emitBitwiseOperand(lhs) + " >> " + emitBitwiseOperand(rhs);
			case BOUShr:
				"((((" + emitNonOptionOperand(lhs) + ") as u32).wrapping_shr((" + emitNonOptionOperand(rhs) + ") as u32)) as i32)";
			case BOInterval:
				emitExpr(lhs, false) + ".." + emitExpr(rhs, false);
			case BOArrow:
				emitExpr(lhs, false) + " => " + emitExpr(rhs, false);
		};
	}

	function emitAssign(lhs:IrExpr, rhs:IrExpr):String {
		var lhsIsOptionLocal = switch (stripWrap(lhs).kind) {
			case ELocal(lv): optionLocalIds.indexOf(lv.id) >= 0;
			case _: false;
		};
		var rhsText = lhsIsOptionLocal && !isNullType(lhs.ty) && isOptionExpr(rhs) ? emitExpr(rhs, false) : coerceExpr(rhs, lhs.ty);
		switch (stripWrap(rhs).kind) {
			case ELocal(lv) if (!isTypeCopy(lv.ty) && !isStringType(lv.ty) && !StringTools.endsWith(rhsText, ".clone()") && !StringTools.startsWith(rhsText, "Some(") && !StringTools.startsWith(rhsText, "(match ")):
				rhsText = rhsText + ".clone()";
			case _:
		}
		switch (stripWrap(lhs).kind) {
			case ELocal(lv) if (optionLocalIds.indexOf(lv.id) >= 0 && !isNullType(lv.ty) && !isOptionExpr(rhs) && rhsText != "None" && !StringTools.startsWith(rhsText, "Some(")):
				rhsText = "Some(" + rhsText + ")";
			case _:
		}
		switch (stripWrap(lhs).kind) {
			case EField(target, fieldName, true):
				switch (stripWrap(target).kind) {
					case ETypeExpr(fullName):
						var cls = symtab.findClass(fullName);
						if (cls != null) {
							var sf = findStaticField(cls, fieldName);
							if (sf != null) {
								switch (sf.kind) {
									case IFKVar(_, isConst):
										if (!isConst) {
											var staticName = RustImports.toScreamingSnakeCase(cls.name + "_" + fieldName);
											var modName = types.moduleOf(fullName);
											if (modName.length > 0 && modName != imports.selfModule) {
												imports.requireType(modName, staticName);
											}
											var readExpr = declRef[0] != null ? declRef[0].staticFieldReadExpr(cls, sf, staticName) : staticName + ".lock().unwrap_or_else(|e| e.into_inner()).clone()";
											if (StringTools.startsWith(readExpr, staticName + ".lock()") || readExpr.indexOf(staticName + ".lock()") >= 0) {
												if (rhsText.indexOf(".lock().unwrap_or_else(") >= 0) {
													return "{ let __rhs = " + rhsText + "; *" + staticName + ".lock().unwrap_or_else(|e| e.into_inner()) = __rhs; }";
												}
												return "*" + staticName + ".lock().unwrap_or_else(|e| e.into_inner()) = " + rhsText;
											}
											if (StringTools.startsWith(readExpr, staticName + ".with(|__ta| __ta.borrow().clone())")) {
												var sfTypeStr = types.of(sf.ty);
												var isNullBacked = RustDecl.isNullBackedPlainClassStatic(sf, sfTypeStr);
												if (isNullBacked && !isOptionExpr(rhs) && !StringTools.startsWith(rhsText, "Some(") && rhsText != "None") {
													rhsText = "Some(" + rhsText + ")";
												}
												return "{ let __rhs_value = " + rhsText + "; " + staticName + ".with(|c| *c.borrow_mut() = __rhs_value); }";
											}
										}
									case IFKMethod(_):
								}
							}
						}
					case _:
				}
			case ELocal(v) if (closureBoxedIds.indexOf(v.id) >= 0):
				return "*" + localName(v) + ".borrow_mut() = " + rhsText;
			case EArray(target, index) if (isOptionExpr(target) && !isBorrowedHandleExpr(target)):
				var prevArr = renderingAssignTargetReceiver;
				renderingAssignTargetReceiver = true;
				var targetText = emitExpr(target, false);
				renderingAssignTargetReceiver = prevArr;
				var indexText = emitNonOptionOperand(index);
				var idxExpr = isUsizeText(indexText) ? indexText : RustConversions.indexUsize(indexText);
				return "if let Some(ref mut __arr) = " + targetText + " { __arr[" + idxExpr + "] = " + rhsText + "; }";
			case EField(target, fieldName, false) if (isOptionExpr(target) && !isBorrowedHandleExpr(target)):
				var prevFld = renderingAssignTargetReceiver;
				renderingAssignTargetReceiver = true;
				var targetText = emitExpr(target, false);
				renderingAssignTargetReceiver = prevFld;
				return "if let Some(ref mut __obj) = " + targetText + " { __obj." + RustImports.toSnakeCase(fieldName) + " = " + rhsText + "; }";
			case EField(target, fieldName, false) if (receiverChainHasOption(target)):
				var optSteps:Array<String> = ["." + RustImports.toSnakeCase(fieldName)];
				var optCur = stripWrap(target);
				var optRoot:Null<IrExpr> = null;
				var optValid = true;
				while (optValid && optRoot == null) {
					switch (optCur.kind) {
						case EField(obj, fn2, false):
							optSteps.push("." + RustImports.toSnakeCase(fn2));
							if (isOptionExpr(obj) && !isBorrowedHandleExpr(obj)) {
								optRoot = obj;
							} else {
								optCur = stripWrap(obj);
							}
						case EArray(arr, idx):
							var idxText = emitNonOptionOperand(idx);
							var idxExpr = isUsizeText(idxText) ? idxText : RustConversions.indexUsize(idxText);
							optSteps.push("[" + idxExpr + "]");
							if (isOptionExpr(arr) && !isBorrowedHandleExpr(arr)) {
								optRoot = arr;
							} else {
								optCur = stripWrap(arr);
							}
						case _:
							optValid = false;
					}
				}
				if (optValid && optRoot != null) {
					var prevOpt = renderingAssignTargetReceiver;
					renderingAssignTargetReceiver = true;
					var rootText = emitExpr(optRoot, false);
					renderingAssignTargetReceiver = prevOpt;
					optSteps.reverse();
					return "if let Some(ref mut __obj) = " + rootText + " { __obj" + optSteps.join("") + " = " + rhsText + "; }";
				}
			case EField(target, fieldName, false) if (switch (stripWrap(target).kind) { case ELocal(lv): closureBoxedIds.indexOf(lv.id) >= 0; case _: false; }):
				var prevFld = renderingAssignTargetReceiver;
				renderingAssignTargetReceiver = true;
				var targetText = emitExpr(target, false);
				renderingAssignTargetReceiver = prevFld;
				return targetText + ".borrow_mut()." + RustImports.toSnakeCase(fieldName) + " = " + rhsText;
			case EArray(target, index) if (switch (stripWrap(target).kind) { case ELocal(lv): closureBoxedIds.indexOf(lv.id) >= 0; case _: false; }):
				var prevArrBox = renderingAssignTargetReceiver;
				renderingAssignTargetReceiver = true;
				var targetText = emitExpr(target, false);
				renderingAssignTargetReceiver = prevArrBox;
				var idxText = emitNonOptionOperand(index);
				var idxExpr = isUsizeText(idxText) ? idxText : RustConversions.indexUsize(idxText);
				if (idxExpr.indexOf(".borrow()") >= 0 || idxExpr.indexOf(".borrow_mut()") >= 0 || rhsText.indexOf(".borrow()") >= 0 || rhsText.indexOf(".borrow_mut()") >= 0) {
					return "{ let __idx = " + idxExpr + "; let __rhs = " + rhsText + "; " + targetText + ".borrow_mut()[__idx] = __rhs; }";
				}
				return targetText + ".borrow_mut()[" + idxExpr + "] = " + rhsText;
			case _:
		}
		var prev = renderingAssignTargetReceiver;
		renderingAssignTargetReceiver = true;
		var lhsText = emitExpr(lhs, false);
		renderingAssignTargetReceiver = prev;
		switch (stripWrap(lhs).kind) {
			case EArray(arr, idx):
				var arrPrev = renderingAssignTargetReceiver;
				renderingAssignTargetReceiver = true;
				var arrText = emitExpr(arr, false);
				renderingAssignTargetReceiver = arrPrev;
				var idxText = emitNonOptionOperand(idx);
				var idxExpr = emitArrayIndexExpr(idx, idxText);
				var arrNode = stripWrap(arr);
				var arrIsLocalParam = switch (arrNode.kind) {
					case ELocal(alv): paramVarIds.indexOf(alv.id) >= 0;
					case _: false;
				};
				var arrIsField = switch (arrNode.kind) {
					case EField(_, _, false): true;
					case _: false;
				};
				var arrIsLocalInBounds = switch (arrNode.kind) {
					case ELocal(alv): isIndexProvablyInBounds(alv.id, idx);
					case _: false;
				};
				if (isOwnedVecType(arr.ty) && !isReadOnlyArrayType(arr.ty) && !isOptionExpr(arr) && !arrIsLocalParam && !arrIsField && !arrIsLocalInBounds && !StringTools.endsWith(arrText, ".clone()")) {
					var growDefault:Null<String> = if (isNullType(lhs.ty)) {
						"None";
					} else if (isIntType(lhs.ty)) {
						"0";
					} else if (isFloatType(lhs.ty)) {
						"0.0";
					} else if (switch (IrQueries.follow(lhs.ty, symtab)) { case TBool: true; case _: false; }) {
						"false";
					} else if (isStringType(lhs.ty)) {
						"UString::from(\"\")";
					} else {
						null;
					};
					if (growDefault != null) {
						return "{ let __idx = " + idxExpr + "; let __rhs = " + rhsText + "; if __idx >= " + arrText + ".len() { " + arrText + ".resize(__idx + 1, " + growDefault + "); } " + arrText + "[__idx] = __rhs; }";
					}
				}
				if (arrText.length > 0 && (idxExpr.indexOf(arrText) >= 0 || (arrText.indexOf(".borrow_mut()") >= 0 && (idxExpr.indexOf(".borrow()") >= 0 || idxExpr.indexOf(".borrow_mut()") >= 0 || rhsText.indexOf(".borrow()") >= 0 || rhsText.indexOf(".borrow_mut()") >= 0)))) {
					return "{ let __idx = " + idxExpr + "; let __rhs = " + rhsText + "; " + arrText + "[__idx] = __rhs; }";
				}
			case _:
		}
		if (lhsText.indexOf(".borrow_mut()") >= 0 && (rhsText.indexOf(".borrow()") >= 0 || rhsText.indexOf(".borrow_mut()") >= 0)) {
			return "{ let __rhs = " + rhsText + "; " + lhsText + " = __rhs; }";
		}
		if (lhsText.indexOf(".lock().unwrap_or_else(") >= 0 && rhsText.indexOf(".lock().unwrap_or_else(") >= 0) {
			return "{ let __rhs = " + rhsText + "; " + lhsText + " = __rhs; }";
		}
		switch (stripWrap(lhs).kind) {
			case ELocal(lv):
				var rIdx = vecElemAliases.length - 1;
				while (rIdx >= 0) {
					if (vecElemAliases[rIdx].localId == lv.id) {
						vecElemAliases.splice(rIdx, 1);
					}
					rIdx = rIdx - 1;
				}
			case EField(fTarget, fName, false):
				switch (stripWrap(fTarget).kind) {
					case ELocal(lv):
						var foundAlias:Null<VecElemAlias> = null;
						for (a in vecElemAliases) {
							if (a.localId == lv.id) {
								foundAlias = a;
								break;
							}
						}
						if (foundAlias != null) {
							var isImmTempArr = switch (stripWrap(foundAlias.arrExpr).kind) {
								case ELocal(av): StringTools.startsWith(av.name, "_g");
								case _: false;
							};
							if (!isImmTempArr) {
								var wbPrev = renderingAssignTargetReceiver;
								renderingAssignTargetReceiver = false;
								var wbIdxText = emitNonOptionOperand(foundAlias.idxExpr);
								var wbIdxExpr = isUsizeText(wbIdxText) ? wbIdxText : RustConversions.indexUsize(wbIdxText);
								renderingAssignTargetReceiver = true;
								var wbArrText = emitExpr(foundAlias.arrExpr, false);
								renderingAssignTargetReceiver = wbPrev;
								var wbField = RustImports.toSnakeCase(fName);
								var lvName = localName(lv);
								return "{ let __rhs = " + rhsText + "; " + lhsText + " = __rhs; let __wbi = " + wbIdxExpr + "; let __wbv = " + lvName + "." + wbField + ".clone(); " + wbArrText + "[__wbi]." + wbField + " = __wbv; }";
							}
						}
					case _:
				}
			case _:
		}
		return lhsText + " = " + rhsText;
	}

	function emitLhsTarget(lhs:IrExpr):String {
		var prev = renderingAssignTargetReceiver;
		renderingAssignTargetReceiver = true;
		var txt = emitExpr(lhs, false);
		renderingAssignTargetReceiver = prev;
		var gPrefix = "({ let __g = ";
		var gSuffix = ".lock().unwrap_or_else(|e| e.into_inner()).clone(); __g })";
		if (StringTools.startsWith(txt, gPrefix) && StringTools.endsWith(txt, gSuffix)) {
			var inner = txt.substr(gPrefix.length, txt.length - gPrefix.length - gSuffix.length);
			return "*" + inner + ".lock().unwrap_or_else(|e| e.into_inner())";
		}
		if (StringTools.endsWith(txt, ".lock().unwrap_or_else(|e| e.into_inner()).clone()")) {
			return "*" + txt.substr(0, txt.length - 8);
		}
		return txt;
	}

	function emitAssignOp(inner:IrBinOp, lhs:IrExpr, rhs:IrExpr):String {
		if (inner == BOAdd && (isStringType(lhs.ty) || isStringType(rhs.ty))) {
			var lhsTarget = emitLhsTarget(lhs);
			return lhsTarget + " = " + emitStringConcat(lhs, rhs);
		}
		var opStr = switch (inner) {
			case BOAdd: "+=";
			case BOSub: "-=";
			case BOMul: "*=";
			case BODiv: "/=";
			case BOMod: "%=";
			case BOAnd: "&=";
			case BOOr: "|=";
			case BOXor: "^=";
			case BOShl: "<<=";
			case BOShr: ">>=";
			case _: "=";
		};
		switch (stripWrap(lhs).kind) {
			case ELocal(v) if (closureBoxedIds.indexOf(v.id) >= 0):
				var boxedRhs = emitExpr(rhs, false);
				return "*" + localName(v) + ".borrow_mut() " + opStr + " " + boxedRhs;
			case _:
		}
		var lhsText = emitLhsTarget(lhs);
		var rhsText = emitExpr(rhs, false);
		if (lhsText.indexOf(".borrow_mut()") >= 0 && (rhsText.indexOf(".borrow()") >= 0 || rhsText.indexOf(".borrow_mut()") >= 0)) {
			return "{ let __rhs = " + rhsText + "; " + lhsText + " " + opStr + " __rhs; }";
		}
		if (lhsText.indexOf(".lock().unwrap_or_else(") >= 0 && rhsText.indexOf(".lock().unwrap_or_else(") >= 0) {
			return "{ let __rhs = " + rhsText + "; " + lhsText + " " + opStr + " __rhs; }";
		}
		return lhsText + " " + opStr + " " + rhsText;
	}

	function collectStringConcatParts(e:IrExpr, out:Array<IrExpr>):Void {
		var inner = stripWrap(e);
		switch (inner.kind) {
			case EBinOp(BOAdd, l, r) if (isStringType(inner.ty) || isStringType(l.ty) || isStringType(r.ty)):
				collectStringConcatParts(l, out);
				collectStringConcatParts(r, out);
			case _:
				out.push(e);
		}
	}

	function emitStringConcat(lhs:IrExpr, rhs:IrExpr):String {
		imports.requireType("runtime.UString", "UString");
		var parts:Array<IrExpr> = [];
		collectStringConcatParts(lhs, parts);
		collectStringConcatParts(rhs, parts);
		var allStrings = parts.length > 0;
		var hasNonLiteral = false;
		for (p in parts) {
			if (!isStringType(p.ty) || isOptionExpr(p)) {
				allStrings = false;
				break;
			}
			switch (stripWrap(p).kind) {
				case EConst(ICString(_)):
				case _: hasNonLiteral = true;
			}
		}
		if (allStrings && hasNonLiteral) {
			var lines:Array<String> = ["let mut __u16_out: Vec<u16> = Vec::new();"];
			for (p in parts) {
				var pTxt = emitNonOptionOperand(p);
				lines.push("__u16_out.extend_from_slice((" + pTxt + ").as_slice());");
			}
			lines.push("UString::from_utf16_vec(__u16_out)");
			return "{ " + lines.join(" ") + " }";
		}
		var fmt = "";
		var args:Array<String> = [];
		for (p in parts) {
			fmt += "{}";
			var pFollow = IrQueries.follow(isNullType(p.ty) ? innerNonNull(p.ty) : p.ty, symtab);
			var isMap = switch (pFollow) {
				case TAbstract(fn, _) | TClass(fn, _) | TInterface(fn, _):
					fn == "std.HashMap" || fn == "HashMap" || fn == "haxe.ds.Map" || fn == "Map" || fn == "std.Map"
					|| fn == "haxe.ds.StringMap" || fn == "haxe.ds.IntMap" || fn == "haxe.ds.ObjectMap" || fn == "haxe.ds.EnumValueMap"
					|| fn == "std.SortedMap" || fn == "SortedMap" || fn == "std.SortedSet" || fn == "SortedSet"
					|| fn == "SortedMapTable" || fn == "SortedSetTable";
				case _: false;
			};
			var pIsOpt = switch (stripWrap(p).kind) {
				case EIf(_, tIf, eIf): ifChainHasNullBranch(tIf, eIf);
				case _: isOptionExpr(p);
			};
			if (arrayElemTypeOf(p.ty) != null || pIsOpt || isMap) {
				var pFmtTy = (isNullType(p.ty) && !pIsOpt) ? innerNonNull(p.ty) : (pIsOpt && !isNullType(p.ty) ? IrType.TNull(p.ty) : p.ty);
				args.push(formatValueForString(emitExpr(p, false), pFmtTy));
			} else {
				args.push(emitNonOptionOperand(p));
			}
		}
		return "UString::from(format!(\"" + fmt + "\", " + args.join(", ") + ").as_str())";
	}

	function emitEq(lhs:IrExpr, rhs:IrExpr, negated:Bool):String {
		var lNode = stripWrap(lhs);
		var rNode = stripWrap(rhs);
		if (isNullLiteral(rNode)) {
			if (!isOptionExpr(lhs)) {
				return negated ? "true" : "false";
			}
			var expr = emitExpr(lhs, false);
			return negated ? expr + ".is_some()" : expr + ".is_none()";
		}
		if (isNullLiteral(lNode)) {
			if (!isOptionExpr(rhs)) {
				return negated ? "true" : "false";
			}
			var expr = emitExpr(rhs, false);
			return negated ? expr + ".is_some()" : expr + ".is_none()";
		}
		var op = negated ? " != " : " == ";
		var lOpt = isOptionExpr(lhs);
		var rOpt = isOptionExpr(rhs);
		var lText = emitExpr(lhs, false);
		var rText = emitExpr(rhs, false);
		if (lOpt && rOpt && !types.isPartialEqType(innerNonNull(lhs.ty)) && StringTools.startsWith(types.of(innerNonNull(lhs.ty)), "Rc<RefCell<")) {
			imports.require("std::rc::Rc");
			return negated
				? "(match (&(" + lText + "), &(" + rText + ")) { (Some(__a), Some(__b)) => !Rc::ptr_eq(__a, __b), (None, None) => false, _ => true })"
				: "(match (&(" + lText + "), &(" + rText + ")) { (Some(__a), Some(__b)) => Rc::ptr_eq(__a, __b), (None, None) => true, _ => false })";
		}
		if (isFloatType(lhs.ty) && isIntType(rhs.ty) && !lOpt && !rOpt) {
			rText = RustConversions.intToFloat(rText);
		} else if (isIntType(lhs.ty) && isFloatType(rhs.ty) && !lOpt && !rOpt) {
			lText = RustConversions.intToFloat(lText);
		}
		if (lOpt && !rOpt) {
			var rIsParamStr = isStringType(rhs.ty) && switch (stripWrap(rhs).kind) {
				case ELocal(v): paramVarIds.indexOf(v.id) >= 0;
				case _: false;
			};
			if (rIsParamStr) {
				imports.requireType("runtime.UString", "UString");
				rText = "UString::from(" + rText + ")";
			} else if (isStringType(rhs.ty) && isStaticConstStringExpr(rhs)) {
				imports.requireType("runtime.UString", "UString");
				rText = rText + ".to_ustring()";
			} else if (isFloatType(innerNonNull(lhs.ty)) && isIntType(rhs.ty)) {
				rText = RustConversions.intToFloat(rText);
			} else if (!isTypeCopy(rhs.ty) && !StringTools.endsWith(rText, ".clone()")) {
				rText = rText + ".clone()";
			}
			return lText + op + "Some(" + rText + ")";
		}
		if (!lOpt && rOpt) {
			var lIsParamStr = isStringType(lhs.ty) && switch (stripWrap(lhs).kind) {
				case ELocal(v): paramVarIds.indexOf(v.id) >= 0;
				case _: false;
			};
			if (lIsParamStr) {
				imports.requireType("runtime.UString", "UString");
				lText = "UString::from(" + lText + ")";
			} else if (isStringType(lhs.ty) && isStaticConstStringExpr(lhs)) {
				imports.requireType("runtime.UString", "UString");
				lText = lText + ".to_ustring()";
			} else if (!isTypeCopy(lhs.ty) && !StringTools.endsWith(lText, ".clone()")) {
				lText = lText + ".clone()";
			}
			return "Some(" + lText + ")" + op + rText;
		}
		if (!lOpt && !rOpt) {
			var lIfaceCls = classOfType(innerNonNull(lhs.ty));
			var lIsIface = (lIfaceCls != null && (lIfaceCls.metaFlags & DeclMetaFlags.INTERFACE) != 0) || switch (IrQueries.follow(innerNonNull(lhs.ty), symtab)) {
				case TInterface(_, _): true;
				case _: false;
			};
			var rIfaceCls = classOfType(innerNonNull(rhs.ty));
			var rIsIface = (rIfaceCls != null && (rIfaceCls.metaFlags & DeclMetaFlags.INTERFACE) != 0) || switch (IrQueries.follow(innerNonNull(rhs.ty), symtab)) {
				case TInterface(_, _): true;
				case _: false;
			};
			if ((lIsIface || rIsIface) && (lIsIface || (lIfaceCls != null && usesHandleIdentity(lIfaceCls))) && (rIsIface || (rIfaceCls != null && usesHandleIdentity(rIfaceCls)))) {
				imports.require("std::rc::Rc");
				var ptrOp = negated ? " != " : " == ";
				return "(Rc::as_ptr(&" + lText + ") as *const ()" + ptrOp + "Rc::as_ptr(&" + rText + ") as *const ())";
			}
			var lIsSeq = isArrayType(lhs.ty) || isReadOnlyArrayType(lhs.ty);
			var rIsSeq = isArrayType(rhs.ty) || isReadOnlyArrayType(rhs.ty);
			if (lIsSeq && rIsSeq) {
				var lIsRoParam = isReadOnlyArrayType(lhs.ty) && switch (stripWrap(lhs).kind) {
					case ELocal(v): paramVarIds.indexOf(v.id) >= 0;
					case _: false;
				};
				var rIsRoParam = isReadOnlyArrayType(rhs.ty) && switch (stripWrap(rhs).kind) {
					case ELocal(v): paramVarIds.indexOf(v.id) >= 0;
					case _: false;
				};
				var lSlice = (lIsRoParam || StringTools.endsWith(lText, ".as_slice()")) ? lText : lText + ".as_slice()";
				var rSlice = (rIsRoParam || StringTools.endsWith(rText, ".as_slice()")) ? rText : rText + ".as_slice()";
				return lSlice + op + rSlice;
			}
		}
		if (!lOpt && !rOpt && rText.indexOf("::") < 0) {
			var rRawName = switch (rNode.kind) {
				case ELocal(rv): rv.name;
				case _: rText;
			};
			switch (IrQueries.follow(lhs.ty, symtab)) {
				case TEnum(enumFullName, _):
					var enDecl = symtab.findEnum(enumFullName);
					if (enDecl != null) {
						for (ctor in enDecl.ctors) {
							if ((ctor.name == rRawName || ctor.name == rText) && ctor.args.length == 0) {
								var enMod = types.moduleOf(enumFullName);
								var enEmit = RustImports.emittedTypeName(enDecl.name);
								if (enMod.length > 0 && enMod != imports.selfModule) {
									imports.requireType(enMod, enEmit);
								}
								rText = enEmit + "::" + ctor.name;
								break;
							}
						}
					}
				case _:
			}
		}
		if (!lOpt && !rOpt && lText.indexOf("::") < 0) {
			var lRawName = switch (lNode.kind) {
				case ELocal(lv): lv.name;
				case _: lText;
			};
			switch (IrQueries.follow(rhs.ty, symtab)) {
				case TEnum(enumFullName, _):
					var enDecl = symtab.findEnum(enumFullName);
					if (enDecl != null) {
						for (ctor in enDecl.ctors) {
							if ((ctor.name == lRawName || ctor.name == lText) && ctor.args.length == 0) {
								var enMod = types.moduleOf(enumFullName);
								var enEmit = RustImports.emittedTypeName(enDecl.name);
								if (enMod.length > 0 && enMod != imports.selfModule) {
									imports.requireType(enMod, enEmit);
								}
								lText = enEmit + "::" + ctor.name;
								break;
							}
						}
					}
				case _:
			}
		}
		return lText + op + rText;
	}

	function isOptionExpr(e:IrExpr):Bool {
		var node = stripWrap(e);
		switch (node.kind) {
			case EConst(ICNull):
				return true;
			case EBlock(stmts):
				return stmts.length > 0 && isOptionExpr(stmts[stmts.length - 1]);
			case EConst(_) | ENew(_, _, _) | EObjectDecl(_, _) | EArrayDecl(_) | EFunction(_):
				return false;
			case ELocal(lv):
				return isNullType(lv.ty) || optionLocalIds.indexOf(lv.id) >= 0;
			case EField(target, fieldName, true):
				return switch (stripWrap(target).kind) {
					case ETypeExpr(fn) if (symtab.findEnum(fn) != null): false;
					case ETypeExpr(fn):
						var sCls = symtab.findClass(fn);
						if (sCls != null) {
							var sf = findStaticField(sCls, fieldName);
							if (sf != null && RustDecl.isNullBackedPlainClassStatic(sf, types.of(sf.ty))) {
								return true;
							}
						}
						isNullType(e.ty);
					case _: isNullType(e.ty);
				};
			case ECall(callee, _):
				switch (stripWrap(callee).kind) {
					case EField(target, "charCodeAt", _): return true;
					case EField(target, "get", false):
						var stGetRecv = switch (IrQueries.follow(isNullType(target.ty) ? innerNonNull(target.ty) : target.ty, symtab)) {
							case TClass(fn, _): fn;
							case TAbstract(fn, _, _): fn;
							case _: "";
						};
						if (RustType.isContentEqSortedTable(stGetRecv) || stGetRecv == "runtime.SortedMapTableBuilder" || stGetRecv == "runtime.SortedTable.SortedMapTableBuilder" || stGetRecv == "std.SortedMapBuilder" || stGetRecv == "SortedMapBuilder"
							|| stGetRecv == "std.HashMap" || stGetRecv == "HashMap" || stGetRecv == "haxe.ds.Map" || stGetRecv == "Map" || stGetRecv == "haxe.ds.StringMap" || stGetRecv == "haxe.ds.IntMap") {
							return true;
						}
					case EField(target, _, true):
						switch (stripWrap(target).kind) {
							case ETypeExpr(fn) if (symtab.findEnum(fn) != null): return false;
							case _:
						}
					case _:
				}
				var calleeFnTy = isNullType(callee.ty) ? innerNonNull(callee.ty) : callee.ty;
				switch (IrQueries.follow(calleeFnTy, symtab)) {
					case TFn(_, retTy) if (isNullType(retTy)): return true;
					case _:
				}
				return isNullType(e.ty);
			case EIf(cond, thenB, elseB):
				if (elseB != null) {
					var nullVar = extractNullCheckLocal(cond);
					if (nullVar != null && isSameLocal(elseB, nullVar.id)) return isOptionExpr(thenB);
					var notNullVar = extractNullCheckLocalNeq(cond);
					if (notNullVar != null && isSameLocal(thenB, notNullVar.id)) return isOptionExpr(elseB);
				}
				if (isNullType(e.ty)) return true;
				if (elseB == null) return isOptionExpr(thenB);
				if (isNullLiteral(thenB) || isNullLiteral(elseB) || ifChainHasNullBranch(thenB, elseB)) return true;
				return isOptionExpr(thenB) && isOptionExpr(elseB);
			case ESwitch(_, cases, def, _):
				if (isNullType(e.ty)) return true;
				if (def != null && isNullLiteral(def)) return true;
				for (c in cases) {
					if (isNullLiteral(c.body)) return true;
				}
				if (cases.length == 0) return def != null && isOptionExpr(def);
				for (c in cases) {
					if (!isOptionExpr(c.body)) return false;
				}
				return def == null || isOptionExpr(def);
			case EField(target, fieldName, false):
				var targetCls = classOfType(isNullType(target.ty) ? innerNonNull(target.ty) : target.ty);
				if (targetCls != null) {
					var mf = findMemberField(targetCls, fieldName, false);
					if (mf != null) {
						return isNullType(mf.ty);
					}
				}
				return isNullType(e.ty);
			case _:
				return isNullType(e.ty);
		}
	}

	function emitStrRefArg(e:IrExpr):String {
		var isParam = switch (stripWrap(e).kind) {
			case ELocal(v): paramVarIds.indexOf(v.id) >= 0 && !isNullType(v.ty) && optionLocalIds.indexOf(v.id) < 0;
			case _: false;
		};
		if (!isParam) {
			var chainPath = RustPlaceBorrow.nonRefCellFieldChainPath(placeBorrowHost(), e);
			if (chainPath != null && chainPath.indexOf(".") >= 0) {
				return chainPath + ".as_ustr()";
			}
		}
		var txt = emitNonOptionOperand(e);
		if (isParam) {
			return txt;
		}
		if (isStaticConstStringExpr(e)) {
			imports.requireType("runtime.UString", "UString");
			return "UString::from(" + txt + ").as_ustr()";
		}
		return "(" + txt + ").as_ustr()";
	}

	function emitNonOptionOperand(e:IrExpr):String {
		var text = emitExpr(e, false);
		var eIsOpt = switch (stripWrap(e).kind) {
			case EIf(_, tIf, eIf): ifChainHasNullBranch(tIf, eIf);
			case _: isOptionExpr(e);
		};
		if (eIsOpt) {
			return "(match &" + text + " { Some(__v) => __v.clone(), None => unreachable!() })";
		}
		return text;
	}

	function emitUnOp(op:IrUnOp, isPostfix:Bool, operand:IrExpr, ty:IrType):String {
		if (op == UOIncrement || op == UODecrement) {
			switch (stripWrap(operand).kind) {
				case ELocal(v) if (closureBoxedIds.indexOf(v.id) >= 0):
					var nm = localName(v);
					var aop = op == UOIncrement ? "+=" : "-=";
					return "{ let __prev = *" + nm + ".borrow(); *" + nm + ".borrow_mut() " + aop + " 1; " + (isPostfix ? "__prev" : "*" + nm + ".borrow()") + " }";
				case _:
			}
		}
		if (op == UONeg) {
			switch (stripWrap(operand).kind) {
				case EConst(ICInt(v)) if (!isFloatType(operand.ty) && (Std.string(v) == "2147483648" || Std.string(v) == "-2147483648")):
					return "i32::MIN";
				case _:
			}
		}
		var inner = (op == UOIncrement || op == UODecrement) ? emitLhsTarget(operand) : emitNonOptionOperand(operand);
		return switch (op) {
			case UOIncrement:
				"{ let __prev = " + inner + "; " + inner + " += 1; " + (isPostfix ? "__prev" : inner) + " }";
			case UODecrement:
				"{ let __prev = " + inner + "; " + inner + " -= 1; " + (isPostfix ? "__prev" : inner) + " }";
			case UONot:
				"!(" + inner + ")";
			case UONeg:
				"-(" + unwrapValueAbsNumeric(operand, inner) + ")";
			case UONegBits:
				"!(" + inner + ")";
			case UOSpread:
				inner;
		};
	}

	function emitField(target:IrExpr, fieldName:String, isStatic:Bool, ty:IrType):String {
		var snake = RustImports.toSnakeCase(fieldName);
		if (isStatic) {
			var targetName = switch (stripWrap(target).kind) {
				case ETypeExpr(fullName):
					if (fullName == "Math") {
						if (fieldName == "POSITIVE_INFINITY") return "f64::INFINITY";
						if (fieldName == "NEGATIVE_INFINITY") return "f64::NEG_INFINITY";
						if (fieldName == "NaN") return "f64::NAN";
						if (fieldName == "PI") return "std::f64::consts::PI";
					}
					var en = symtab.findEnum(fullName);
					if (en != null) {
						return emitTypeExpr(fullName) + "::" + RustImports.toUpperCamelCase(fieldName);
					}
					var cls = symtab.findClass(fullName);
					if (cls != null) {
						var sf = findStaticField(cls, fieldName);
						if (sf != null) {
							switch (sf.kind) {
								case IFKVar(_, isConst):
									var staticName = RustImports.toScreamingSnakeCase(cls.name + "_" + fieldName);
									var isFn = switch (view.follow(sf.ty)) {
										case TFn(_, _): true;
										default: false;
									};
									var isConstArr = switch (view.follow(sf.ty)) {
										case TClass(fn, _) if (fn == "Array" || fn == "Map" || fn == "EReg"): true;
										default: false;
									};
									if ((isConst || sf.isInline) && sf.init != null && !isFn && !isConstArr && (declRef[0] == null || declRef[0].isRustConstSafeStaticVar(sf))) {
										return emitTypeExpr(fullName) + "::" + staticName;
									}
									var modName = types.moduleOf(fullName);
									if (modName.length > 0 && modName != imports.selfModule) {
										imports.requireType(modName, staticName);
									}
									var hoistedRead = lookupHoistedStaticRead(cls.fullName + "::" + fieldName);
									if (hoistedRead != null && !renderingAssignTargetReceiver) {
										return hoistedRead;
									}
									if (declRef[0] != null) {
										return declRef[0].staticFieldReadExpr(cls, sf, staticName, renderingAssignTargetReceiver);
									}
									if (renderingAssignTargetReceiver) {
										return staticName + ".lock().unwrap_or_else(|e| e.into_inner())";
									}
									return "({ let __g = " + staticName + ".lock().unwrap_or_else(|e| e.into_inner()).clone(); __g })";
								case IFKMethod(_):
									if (IrView.hasMeta(sf.meta, ":topLevel") || IrView.hasMeta(sf.meta, ":free")) {
										var modName = types.moduleOf(fullName);
										if (modName.length > 0 && modName != imports.selfModule) {
											imports.requireType(modName, snake);
										}
										return snake;
									}
							}
						}
					}
					emitTypeExpr(fullName);
				case _:
					emitExpr(target, false);
			};
			if (fieldName == "length" && isArrayType(target.ty)) {
				return targetName + ".len()";
			}
			return targetName + "::" + snake;
		}
		var targetFollow = IrQueries.follow(target.ty, symtab);
		switch (targetFollow) {
			case TTypeRef(_):
				var trCls = classOfType(target.ty);
				if (trCls != null) {
					var trSf = findStaticField(trCls, fieldName);
					if (trSf != null) {
						switch (trSf.kind) {
							case IFKVar(_, isConst):
								var staticName = RustImports.toScreamingSnakeCase(trCls.name + "_" + fieldName);
								var isFn = switch (view.follow(trSf.ty)) {
									case TFn(_, _): true;
									default: false;
								};
								var isConstArr = switch (view.follow(trSf.ty)) {
									case TClass(fn, _) if (fn == "Array" || fn == "Map" || fn == "EReg"): true;
									default: false;
								};
								if ((isConst || trSf.isInline) && trSf.init != null && !isFn && !isConstArr && (declRef[0] == null || declRef[0].isRustConstSafeStaticVar(trSf))) {
									return emitTypeExpr(trCls.fullName) + "::" + staticName;
								}
								var modName = types.moduleOf(trCls.fullName);
								if (modName.length > 0 && modName != imports.selfModule) {
									imports.requireType(modName, staticName);
								}
								var hoistedTrRead = lookupHoistedStaticRead(trCls.fullName + "::" + fieldName);
								if (hoistedTrRead != null && !renderingAssignTargetReceiver) {
									return hoistedTrRead;
								}
								if (declRef[0] != null) {
									return declRef[0].staticFieldReadExpr(trCls, trSf, staticName, renderingAssignTargetReceiver);
								}
								if (renderingAssignTargetReceiver) {
									return staticName + ".lock().unwrap_or_else(|e| e.into_inner())";
								}
								return "({ let __g = " + staticName + ".lock().unwrap_or_else(|e| e.into_inner()).clone(); __g })";
							case IFKMethod(_):
						}
					}
				}
			case _:
		}
		var prevBorrowOnlyStatic = renderingBorrowOnlyStatic;
		if (!renderingAssignTargetReceiver) {
			renderingBorrowOnlyStatic = true;
		}
		var targetText = emitExpr(target, false);
		renderingBorrowOnlyStatic = prevBorrowOnlyStatic;
		var elemCloneStripped = false;
		var wasBorrowCloneWrapped = false;
		if (!renderingAssignTargetReceiver && !isBorrowedHandleExpr(target) && !isNullType(target.ty)) {
			switch (stripWrap(target).kind) {
				case EArray(_, _) if (StringTools.endsWith(targetText, ".clone()") && !StringTools.startsWith(targetText, "(match ")):
					targetText = targetText.substr(0, targetText.length - 8);
					elemCloneStripped = true;
				case EField(_, _, false) if (StringTools.endsWith(targetText, ".clone()") && RustPlaceBorrow.nonRefCellFieldChainPath(placeBorrowHost(), target) != null):
					targetText = targetText.substr(0, targetText.length - 8);
				case _:
					var unwrapped = stripBorrowCloneWrap(targetText);
					if (unwrapped != targetText) {
						targetText = unwrapped;
						wasBorrowCloneWrapped = true;
					}
			}
		}
		var receiverIsOption = isOptionExpr(target);
		var innerTargetTy = target.ty;
		while (isNullType(innerTargetTy)) {
			innerTargetTy = innerNonNull(innerTargetTy);
		}
		var receiverIsProcessArgs = switch (stripWrap(target).kind) {
			case ELocal(lv): processArgsLocalIds.indexOf(lv.id) >= 0;
			case _: false;
		};
		var innerRustTy = types.of(innerTargetTy);
		var innerIsError = switch (innerTargetTy) {
			case TError: true;
			case _: false;
		};
		if (fieldName == "length" && (receiverIsProcessArgs || innerIsError || isArrayType(innerTargetTy) || isBytesType(innerTargetTy) || isHashMapType(innerTargetTy) || StringTools.startsWith(innerRustTy, "Vec<") || StringTools.startsWith(innerRustTy, "SharedSlice<"))) {
			if (receiverIsOption && !renderingAssignTargetReceiver) {
				return "(match " + targetText + " { Some(ref __v) => __v.len() as i32, None => unreachable!() })";
			}
			var lenBase = stripBorrowCloneWrap(targetText);
			return wasBorrowCloneWrapped ? "({ let __v = " + lenBase + ".len() as i32; __v })" : "(" + lenBase + ".len() as i32)";
		}
		if (fieldName == "length" && isStringType(innerTargetTy)) {
			if (receiverIsOption && !renderingAssignTargetReceiver) {
				return "(match " + targetText + " { Some(ref __v) => __v.len() as i32, None => unreachable!() })";
			}
			var lenBase = stripBorrowCloneWrap(targetText);
			return wasBorrowCloneWrapped ? "({ let __v = " + lenBase + ".len() as i32; __v })" : "(" + lenBase + ".len() as i32)";
		}
		if (fieldName == "low" && (innerIsError || innerRustTy == "i64" || switch (view.follow(innerTargetTy)) {
			case TAbstract(fn, _, _) if (fn == "haxe.Int64" || fn == "Int64"): true;
			case TInt(width) if (width == 64): true;
			case _: false;
		})) {
			return "((" + targetText + ") as i32)";
		}
		if ((fieldName == "message" || fieldName == "get_message") && switch (view.follow(innerTargetTy)) {
			case TClass(fn, _) if (fn == "haxe.Exception" || fn == "Exception"): true;
			case _: false;
		}) {
			return receiverIsOption
				? "(match " + targetText + " { Some(ref __v) => __v.clone(), None => unreachable!() })"
				: (StringTools.endsWith(targetText, ".clone()") ? targetText : targetText + ".clone()");
		}
		if (fieldName == "code" && isStringType(innerTargetTy)) {
			if (receiverIsOption && !renderingAssignTargetReceiver) {
				return "(match " + targetText + " { Some(ref __v) => __v.to_utf8_lossy().chars().next().map(|c| c as i32).unwrap_or(-1), None => unreachable!() })";
			}
			return "(" + targetText + ".to_utf8_lossy().chars().next().map(|c| c as i32).unwrap_or(-1))";
		}
		if (!renderingAssignTargetReceiver && hasComputedGetter(innerTargetTy, fieldName)) {
			var getterSnake = "get_" + snake;
			var gCls = classOfType(innerTargetTy);
			var gIsHandle = gCls != null && usesHandleIdentity(gCls);
			if (receiverIsOption) {
				if (isNullType(innerTargetTy)) {
					var innerG = innerNonNull(innerTargetTy);
					var gCls2 = classOfType(innerG);
					if (gCls2 != null && usesHandleIdentity(gCls2)) {
						var gName2 = RustImports.emittedTypeName(gCls2.name);
						return "(match &(" + targetText + ") { Some(Some(ref __v)) => " + gName2 + "::" + getterSnake + "(__v), _ => unreachable!() })";
					}
					return "(match &(" + targetText + ") { Some(Some(ref __v)) => __v." + getterSnake + "(), _ => unreachable!() })";
				}
				if (gIsHandle && gCls != null) {
					var gName = RustImports.emittedTypeName(gCls.name);
					return "(match &(" + targetText + ") { Some(ref __v) => " + gName + "::" + getterSnake + "(__v), None => unreachable!() })";
				}
				return "(match &(" + targetText + ") { Some(ref __v) => __v." + getterSnake + "(), None => unreachable!() })";
			}
			if (receiverNeedsRcBorrow(target) && gCls != null) {
				var gNameH = RustImports.emittedTypeName(gCls.name);
				return gNameH + "::" + getterSnake + "(&" + targetText + ")";
			}
			return targetText + "." + getterSnake + "()";
		}
		if (receiverIsOption) {
			if (isNullType(innerTargetTy)) {
				var inner2 = innerNonNull(innerTargetTy);
				var inner2IsHandle = switch (IrQueries.follow(inner2, symtab)) {
					case TClass(fullName, _):
						var hCls2 = symtab.findClass(fullName);
						hCls2 != null && usesHandleIdentity(hCls2);
					case _: false;
				};
				if (renderingAssignTargetReceiver) {
					var optMutAccessor2 = inner2IsHandle ? ".borrow_mut()." : ".";
					return "(match &mut " + targetText + " { Some(Some(ref mut __v)) => &mut __v" + optMutAccessor2 + snake + ", _ => unreachable!() })";
				}
				var optAccessor2 = inner2IsHandle ? ".borrow()." : ".";
				return "(match " + targetText + " { Some(Some(ref __v)) => __v" + optAccessor2 + snake + ".clone(), _ => unreachable!() })";
			}
			var innerIsHandle = switch (IrQueries.follow(innerTargetTy, symtab)) {
				case TClass(fullName, _):
					var hCls = symtab.findClass(fullName);
					hCls != null && usesHandleIdentity(hCls);
				case _: false;
			};
			if (renderingAssignTargetReceiver) {
				var optMutAccessor = innerIsHandle ? ".borrow_mut()." : ".";
				return "(match &mut " + targetText + " { Some(ref mut __v) => &mut __v" + optMutAccessor + snake + ", None => unreachable!() })";
			}
			var optAccessor = innerIsHandle ? ".borrow()." : ".";
			return "(match " + targetText + " { Some(ref __v) => __v" + optAccessor + snake + ".clone(), None => unreachable!() })";
		}
		if (receiverNeedsRcBorrow(target)) {
			if (!renderingAssignTargetReceiver) {
				var mCls = classOfType(target.ty);
				if (mCls != null) {
					var mFn = findInstanceFunc(mCls, fieldName);
					if (mFn != null) {
						imports.require("std::rc::Rc");
						imports.require("std::cell::RefCell");
						var cParams:Array<String> = [];
						var cArgs:Array<String> = [];
						var ai = 0;
						var expArgTys = switch (view.follow(ty)) {
							case TFn(ea, _): ea;
							case _: null;
						};
						while (ai < mFn.args.length) {
							var a = mFn.args[ai];
							var aName = "__a" + Std.string(ai);
							if (expArgTys != null && ai < expArgTys.length && isNullType(a.ty) && !isNullType(expArgTys[ai].ty)) {
								cParams.push(aName + ": " + types.of(expArgTys[ai].ty, true));
								cArgs.push("Some(" + aName + ")");
							} else {
								cParams.push(aName + ": " + types.of(a.ty, true));
								cArgs.push(aName);
							}
							ai = ai + 1;
						}
						var clsEmitName = RustImports.emittedTypeName(mCls.name);
						imports.require("std::rc::Rc");
						imports.require("std::cell::RefCell");
						return "{ let __recv = " + targetText + ".clone(); Rc::new(RefCell::new(move |" + cParams.join(", ") + "| " + clsEmitName + "::" + snake + "(&__recv" + (cArgs.length > 0 ? ", " + cArgs.join(", ") : "") + "))) }";
					}
				}
			}
			var accessor = renderingAssignTargetReceiver ? ".borrow_mut()." : ".borrow().";
			var access = targetText + accessor + snake;
			if (!renderingAssignTargetReceiver && isTypeCopy(ty)) {
				return "({ let __handle_read = " + access + "; __handle_read })";
			}
			if (!renderingAssignTargetReceiver && !isTypeCopy(ty) && !StringTools.endsWith(access, ".clone()")) {
				return "({ let __handle_read = " + access + ".clone(); __handle_read })";
			}
			return access;
		}
		var fieldAccess = targetText + "." + snake;
		if (!renderingAssignTargetReceiver && !isTypeCopy(ty) && (!isArrayType(ty) || elemCloneStripped || wasBorrowCloneWrapped) && !StringTools.endsWith(fieldAccess, ".clone()")) {
			return wasBorrowCloneWrapped ? "({ let __v = " + fieldAccess + ".clone(); __v })" : fieldAccess + ".clone()";
		}
		if (wasBorrowCloneWrapped && !renderingAssignTargetReceiver) {
			return "({ let __v = " + fieldAccess + "; __v })";
		}
		return fieldAccess;
	}

	function hasComputedGetter(ty:IrType, fieldName:String):Bool {
		var cls = classOfType(ty);
		if (cls == null || StringTools.startsWith(fieldName, "get_") || StringTools.startsWith(fieldName, "set_")) {
			return false;
		}
		var getterFn = findInstanceFunc(cls, "get_" + fieldName);
		if (getterFn == null || getterFn.args.length != 0) {
			return false;
		}
		var hasVar = false;
		for (fld in cls.fields) {
			if (fld.name == fieldName) {
				if (IrView.findMeta(fld.meta, ":getterOnly") != null) {
					return true;
				}
				switch (fld.kind) {
					case IFKVar(_, _): hasVar = true;
					case IFKMethod(_): return false;
				}
			}
			if (fld.name == "set_" + fieldName) {
				return false;
			}
		}
		if (!hasVar) {
			return false;
		}
		if (getterFn.body != null && exprReadsThisField(getterFn.body, fieldName)) {
			return false;
		}
		if (cls.ctor != null) {
			var ctorBody = switch (cls.ctor.kind) {
				case IFKMethod(cfn): cfn.body;
				case _: null;
			};
			if (ctorBody != null && exprWritesThisField(ctorBody, fieldName)) {
				return false;
			}
		}
		return true;
	}

	static function exprReadsThisField(e:IrExpr, fieldName:String):Bool {
		if (e == null) return false;
		return switch (e.kind) {
			case EField(t, n, false) if (n == fieldName && switch (t.kind) { case EConst(ICThis): true; case _: false; }): true;
			case EBlock(stmts):
				for (s in stmts) if (exprReadsThisField(s, fieldName)) return true;
				false;
			case EReturn(v): v != null && exprReadsThisField(v, fieldName);
			case EBinOp(_, l, r): exprReadsThisField(l, fieldName) || exprReadsThisField(r, fieldName);
			case EUnOp(_, _, x): exprReadsThisField(x, fieldName);
			case ECall(c, args):
				if (exprReadsThisField(c, fieldName)) return true;
				for (a in args) if (exprReadsThisField(a, fieldName)) return true;
				false;
			case EIf(c, t, f): exprReadsThisField(c, fieldName) || exprReadsThisField(t, fieldName) || (f != null && exprReadsThisField(f, fieldName));
			case EVar(_, init): init != null && exprReadsThisField(init, fieldName);
			case EField(t, _, _): exprReadsThisField(t, fieldName);
			case _: false;
		};
	}

	static function exprWritesThisField(e:IrExpr, fieldName:String):Bool {
		if (e == null) return false;
		return switch (e.kind) {
			case EBinOp(BOAssign, l, r):
				var isWrite = switch (l.kind) {
					case EField(t, n, false) if (n == fieldName && switch (t.kind) { case EConst(ICThis): true; case _: false; }): true;
					case _: false;
				};
				isWrite || exprWritesThisField(r, fieldName);
			case EBlock(stmts):
				for (s in stmts) if (exprWritesThisField(s, fieldName)) return true;
				false;
			case EIf(c, t, f): exprWritesThisField(c, fieldName) || exprWritesThisField(t, fieldName) || (f != null && exprWritesThisField(f, fieldName));
			case _: false;
		};
	}

	function findStaticField(cls:IrClassDecl, name:String):Null<IrField> {
		for (sf in cls.statics) {
			if (sf.name == name) {
				return sf;
			}
		}
		return null;
	}

	static function isConstVarField(f:IrField):Bool {
		return switch (f.kind) {
			case IFKVar(_, isConst): isConst;
			case IFKMethod(_): false;
		};
	}

	function emitTypeExpr(fullName:String):String {
		if (StringTools.endsWith(fullName, "_Impl_")) {
			var parts = fullName.split(".");
			var implShort = parts[parts.length - 1];
			var absShortFromImpl = implShort.substr(0, implShort.length - "_Impl_".length);
			var candidate:Null<String> = null;
			if (parts.length >= 2 && StringTools.startsWith(parts[parts.length - 2], "_")) {
				var absShort = parts[parts.length - 2].substr(1);
				var copyParts = parts.copy();
				copyParts.pop();
				copyParts[copyParts.length - 1] = absShort;
				candidate = copyParts.join(".");
			} else if (absShortFromImpl.length > 0) {
				var copyParts = parts.copy();
				copyParts[copyParts.length - 1] = absShortFromImpl;
				candidate = copyParts.join(".");
			}
			var absDecl = candidate != null ? symtab.findAbstract(candidate) : null;
			if (absDecl == null && absShortFromImpl.length > 0 && parts.length >= 2) {
				var copyParts2 = parts.copy();
				copyParts2.pop();
				copyParts2[copyParts2.length - 1] = absShortFromImpl;
				var cand2 = copyParts2.join(".");
				absDecl = symtab.findAbstract(cand2);
				if (absDecl != null) {
					candidate = cand2;
				}
			}
			if (absDecl != null && candidate != null) {
				var absMod = types.moduleOf(candidate);
				if (absMod.length > 0 && absMod != imports.selfModule) {
					imports.requireType(absMod, absDecl.name);
				}
				return RustImports.declarationName(absMod, absDecl.name);
			}
		}
		if (fullName == "Math") {
			return "Math";
		}
		if (fullName == "Std") {
			return "Std";
		}
		if (fullName == "std.Result" || fullName == "Result") {
			return "Result";
		}
		if (fullName == "std.SortedMap" || fullName == "SortedMap") {
			imports.requireType("std.SortedMap", "SortedMapTable");
			return "SortedMapTable";
		}
		if (fullName == "std.SortedSet" || fullName == "SortedSet") {
			imports.requireType("std.SortedSet", "SortedSetTable");
			return "SortedSetTable";
		}
		if (fullName == "runtime.SortedTable.compareStrings" || fullName == "std.SortedTable.compareStrings" || fullName == "SortedTable.compareStrings" || fullName == "compareStrings") {
			imports.markShimUsed("runtime.SortedTable");
			imports.requireType("runtime.SortedTable", "SortedTable");
			imports.requireType("runtime.UString", "UString");
			imports.require("std::rc::Rc");
			imports.require("std::cell::RefCell");
			return "Rc::new(RefCell::new(|__a: &UString, __b: &UString| SortedTable::compare_strings(__a.as_ustr(), __b.as_ustr())))";
		}
		if (fullName == "runtime.SortedTable.compareInts" || fullName == "std.SortedTable.compareInts" || fullName == "SortedTable.compareInts" || fullName == "compareInts") {
			imports.markShimUsed("runtime.SortedTable");
			imports.requireType("runtime.SortedTable", "SortedTable");
			imports.require("std::rc::Rc");
			imports.require("std::cell::RefCell");
			return "Rc::new(RefCell::new(|__a: &i32, __b: &i32| SortedTable::sorted_table_compare_ints(*__a, *__b)))";
		}
		var shortName = RustType.shortNameOf(fullName);
		var modName = types.moduleOf(fullName);
		if (symtab.findEnum(fullName) != null && modName.length > 0 && modName != imports.selfModule) {
			if (types.hasCollidingEnumShortName(shortName)) {
				return "crate::" + RustImports.moduleToRustPath(modName) + "::" + RustImports.emittedTypeName(shortName);
			}
		}
		if (modName.length > 0 && modName != imports.selfModule) {
			imports.requireType(modName, shortName);
		}
		return RustImports.declarationName(modName, shortName);
	}

	function emitCall(callee:IrExpr, args:Array<IrExpr>, retTy:IrType):String {
		var cNode = stripWrap(callee);
		switch (cNode.kind) {
			case EConst(ICSuper):
				if (currentClass != null && currentClass.superClass != null) {
					var supName = switch (IrQueries.follow(currentClass.superClass, symtab)) {
						case TClass(fn, _):
							var sc = symtab.findClass(fn);
							sc != null ? RustImports.toUpperCamelCase(sc.name) : RustImports.toUpperCamelCase(fn);
						case _: null;
					};
					if (supName != null) {
						var supArgs:Array<String> = [];
						for (a in args) {
							supArgs.push(emitExpr(a, false));
						}
						return "let _ = " + supName + "::new(" + supArgs.join(", ") + ")";
					}
				}
				return "()";
			case EField(target, methodName, isStatic):
				var tNode = stripWrap(target);
				if (isStatic) {
					switch (tNode.kind) {
						case ETypeExpr(fullName):
							var stdLowered = tryLowerStaticCall(fullName, methodName, args, retTy);
							if (stdLowered != null) {
								return stdLowered;
							}
							var en = symtab.findEnum(fullName);
							if (en != null) {
								var ctorName = RustImports.toUpperCamelCase(methodName);
								var enTypeName = emitTypeExpr(fullName);
								for (ctor in en.ctors) {
									if (ctor.name == methodName) {
										if (ctor.args.length == 0) {
											return enTypeName + "::" + ctorName;
										}
										var fieldParts:Array<String> = [];
										var fi = 0;
										while (fi < ctor.args.length) {
											var fArg = ctor.args[fi];
											var valText = if (fi < args.length) {
												var argExpr = args[fi];
												var innerFArgTy0 = isNullType(fArg.ty) ? innerNonNull(fArg.ty) : fArg.ty;
												var rawText = switch (stripWrap(argExpr).kind) {
													case EArrayDecl(elements):
														var elemTy = arrayElemTypeOf(innerFArgTy0);
														elemTy != null ? emitArrayDecl(elements, elemTy) : emitExpr(argExpr, false);
													case _:
														emitExpr(argExpr, false);
												};
												var fFollow = IrQueries.follow(fArg.ty, symtab);
												var argIsOpt = isOptionExpr(argExpr);
												var argIsLocalParam = switch (stripWrap(argExpr).kind) {
													case ELocal(lv): paramVarIds.indexOf(lv.id) >= 0;
													case _: false;
												};
												var innerFArgTy = isNullType(fArg.ty) ? innerNonNull(fArg.ty) : fArg.ty;
												var coercedAnon = tryCoerceAnonStruct(argExpr, innerFArgTy, rawText, false);
												if (coercedAnon != null) {
													rawText = coercedAnon;
												}
												if (!isNullType(fArg.ty) && argIsOpt && !isNullLiteral(argExpr)) {
													rawText = "(match &" + rawText + " { Some(__v) => __v.clone(), None => unreachable!() })";
												}
												if (!RustType.isStdResultType(fArg.ty, symtab) && (StringTools.startsWith(rawText, "Fs::read_text(") || StringTools.startsWith(rawText, "Fs::read_dir(")) && !StringTools.endsWith(rawText, ".unwrap_or_default()")) {
													rawText = rawText + ".unwrap_or_default()";
												}
												var argIsLocalNonCopy = switch (stripWrap(argExpr).kind) {
													case ELocal(_): !isTypeCopy(fArg.ty) && !isNullType(fArg.ty);
													case _: false;
												};
												if (isStringType(fFollow) && !isNullType(fArg.ty)) {
													if (argIsLocalParam) {
														imports.requireType("runtime.UString", "UString");
														"UString::from(" + rawText + ")";
													} else if (argIsLocalNonCopy && !StringTools.endsWith(rawText, ".clone()")) {
														rawText + ".clone()";
													} else {
														rawText;
													}
												} else if (isFloatType(fFollow) && !isNullType(fArg.ty) && (isIntType(argExpr.ty) || switch (stripWrap(argExpr).kind) { case EConst(ICInt(_)): true; case _: false; })) {
													switch (stripWrap(argExpr).kind) {
														case EConst(ICInt(iv)): Std.string(iv) + ".0";
														case _: "(" + rawText + " as f64)";
													}
												} else if (isArrayType(fFollow) && !isNullType(fArg.ty) && (argIsLocalParam || argIsLocalNonCopy)) {
													StringTools.endsWith(rawText, ".clone()") ? rawText : rawText + ".clone()";
												} else if (isNullType(fArg.ty) && !argIsOpt && !isNullLiteral(argExpr) && !types.isOptionBoxedEnumField(fArg.ty, en)) {
													var argIsLocalExpr = switch (stripWrap(argExpr).kind) {
														case ELocal(_): true;
														case _: false;
													};
													var innerVal = (!isTypeCopy(innerNonNull(fArg.ty)) && argIsLocalExpr && !StringTools.endsWith(rawText, ".clone()")) ? rawText + ".clone()" : rawText;
													"Some(" + innerVal + ")";
												} else if (fi == 0 && methodName == "Ok" && currentReturnType != null) {
													var retOkIsNull = switch (IrQueries.follow(currentReturnType, symtab)) {
														case TEnum(_, rParams) if (rParams.length >= 1): isNullType(rParams[0]);
														case _: false;
													};
													if (retOkIsNull && rawText != "None" && !StringTools.startsWith(rawText, "Some(") && !argIsOpt) {
														"Some(" + rawText + ")";
													} else {
														rawText;
													}
												} else if (argIsLocalNonCopy && !StringTools.endsWith(rawText, ".clone()") && !StringTools.startsWith(rawText, "Some(") && !StringTools.startsWith(rawText, "UString::from(") && !StringTools.startsWith(rawText, "(match ")) {
													rawText + ".clone()";
												} else {
													rawText;
												}
											} else {
												defaultValueForType(fArg.ty);
											};
											if (types.isBoxedEnumField(fArg.ty, en)) {
												valText = "std::rc::Rc::new(" + valText + ")";
											} else if (types.isOptionBoxedEnumField(fArg.ty, en) && valText != "None") {
												var argIsNull = fi < args.length && isNullType(args[fi].ty);
												if (argIsNull) {
													valText = "(" + valText + ").map(std::rc::Rc::new)";
												} else {
													var argIsLocal = fi < args.length && switch (stripWrap(args[fi]).kind) {
														case ELocal(_) | EField(_, _, false): !isTypeCopy(innerNonNull(fArg.ty));
														case _: false;
													};
													var innerBoxVal = (argIsLocal && !StringTools.endsWith(valText, ".clone()") && !StringTools.startsWith(valText, "(match ")) ? valText + ".clone()" : valText;
													valText = "Some(std::rc::Rc::new(" + innerBoxVal + "))";
												}
											}
											fieldParts.push(RustImports.toSnakeCase(fArg.name) + ": " + valText);
											fi = fi + 1;
										}
										return enTypeName + "::" + ctorName + " { " + fieldParts.join(", ") + " }";
									}
								}
							}
						case _:
					}
				} else {
					var instLowered = tryLowerInstanceCall(target, methodName, args, retTy);
					if (instLowered != null) {
						return instLowered;
					}
					if (isOptionExpr(target) && !isNullLiteral(target)) {
						var innerTargetTy = innerNonNull(target.ty);
						var unwrappedTarget:IrExpr = {
							kind: ELocal({
								id: -99999,
								name: "__recv",
								ty: innerTargetTy,
								isMutable: true,
								isInout: false,
								isCaptured: false,
								floatRole: target.floatRole,
								useMode: target.useMode,
								span: target.span
							}),
							ty: innerTargetTy,
							span: target.span,
							floatRole: target.floatRole,
							useMode: target.useMode
						};
						var optRecvText = emitExpr(target, false);
						var innerInstLowered = tryLowerInstanceCall(unwrappedTarget, methodName, args, retTy);
						if (innerInstLowered != null) {
							var needsMutRecv = methodName == "push" || methodName == "pop" || methodName == "shift" || methodName == "unshift" || methodName == "reverse" || methodName == "insert" || methodName == "remove" || methodName == "sort" || methodName == "resize" || methodName == "add" || methodName == "addChar" || methodName == "addSub" || methodName == "clear";
							if (needsMutRecv) {
								return "(match &mut " + optRecvText + " { Some(_recv) => " + innerInstLowered + ", None => unreachable!() })";
							}
							return "(match &" + optRecvText + " { Some(_recv) => " + innerInstLowered + ", None => unreachable!() })";
						}
						var optInnerTypeName = switch (IrQueries.follow(innerTargetTy, symtab)) {
							case TClass(fn, _): fn;
							case _: "";
						};
						if (optInnerTypeName == "runtime.SortedSetTable" || optInnerTypeName == "std.SortedSet" || optInnerTypeName == "runtime.SortedMapTable" || optInnerTypeName == "std.SortedMap") {
							var stSnake = RustImports.toSnakeCase(methodName);
							var stArgTexts = emitCallArgs(args);
							if ((methodName == "has" || methodName == "get") && stArgTexts.length >= 1 && !StringTools.startsWith(stArgTexts[0], "&")) {
								if (args.length >= 1 && isOptionExpr(args[0]) && !StringTools.startsWith(stArgTexts[0], "match &")) {
									stArgTexts[0] = "match &(" + stArgTexts[0] + ") { Some(__v) => __v, None => unreachable!() }";
								} else {
									stArgTexts[0] = "&(" + stArgTexts[0] + ")";
								}
							}
							return "(match &" + optRecvText + " { Some(ref __v) => __v." + stSnake + "(" + stArgTexts.join(", ") + "), None => unreachable!() })";
						}
						var optWidenedIface = widenedDynIfaceOf(target);
						var optClsInfo = optWidenedIface != null ? symtab.findClass(optWidenedIface) : classOfType(innerTargetTy);
						if (optClsInfo != null) {
							var optFn = findInstanceFunc(optClsInfo, methodName);
							if (optFn != null) {
								var optSnake = RustImports.toSnakeCase(methodName);
								var optArgTexts = emitCallArgsForFunc(args, optFn, false, optClsInfo, findMemberField(optClsInfo, methodName, false));
								if (usesHandleIdentity(optClsInfo)) {
									var optMod = types.moduleOf(optClsInfo.fullName);
									if (optMod.length > 0 && optMod != imports.selfModule) {
										imports.requireType(optMod, optClsInfo.name);
									}
									var optAllArgs = ["&(match &" + optRecvText + " { Some(__v) => __v.clone(), None => unreachable!() })"].concat(optArgTexts);
									return RustImports.declarationName(optMod, optClsInfo.name) + "::" + optSnake + "(" + optAllArgs.join(", ") + ")";
								}
								if ((optClsInfo.metaFlags & DeclMetaFlags.INTERFACE) != 0) {
									var optIfaceMod = optClsInfo.pack.length > 0 ? optClsInfo.pack.join(".") + "." + optClsInfo.name : optClsInfo.name;
									var optIfaceKey = RustEmissionState.interfaceMethodKey(optIfaceMod, optClsInfo.name, methodName);
									var optIsMutIface = declRef[0] != null && declRef[0].isMutatingTraitMethod(optIfaceKey);
									var optBorrow = optIsMutIface ? ".borrow_mut()." : ".borrow().";
									return "(match &" + optRecvText + " { Some(__v) => __v.clone(), None => unreachable!() })" + optBorrow + optSnake + "(" + optArgTexts.join(", ") + ")";
								}
								return "(match &" + optRecvText + " { Some(__v) => __v.clone(), None => unreachable!() })." + optSnake + "(" + optArgTexts.join(", ") + ")";
							}
						}
					}
					var widenedIfaceName = widenedDynIfaceOf(target);
					var ifaceClsInfo = widenedIfaceName != null ? symtab.findClass(widenedIfaceName) : classOfType(target.ty);
					if (ifaceClsInfo != null && (ifaceClsInfo.metaFlags & DeclMetaFlags.INTERFACE) != 0) {
						var ifaceMod = ifaceClsInfo.pack.length > 0 ? ifaceClsInfo.pack.join(".") + "." + ifaceClsInfo.name : ifaceClsInfo.name;
						var ifaceKey = RustEmissionState.interfaceMethodKey(ifaceMod, ifaceClsInfo.name, methodName);
						var isMutIface = declRef[0] != null && declRef[0].isMutatingTraitMethod(ifaceKey);
						var ifaceRecvText = emitExpr(target, false);
						if (StringTools.endsWith(ifaceRecvText, ".clone()")) {
							ifaceRecvText = ifaceRecvText.substr(0, ifaceRecvText.length - 8);
						}
						var ifaceFn = findInstanceFunc(ifaceClsInfo, methodName);
						var ifaceArgTexts = emitCallArgsForFunc(args, ifaceFn, false, ifaceClsInfo, findMemberField(ifaceClsInfo, methodName, false));
						var ifaceBorrow = isMutIface ? ".borrow_mut()" : ".borrow()";
						return ifaceRecvText + ifaceBorrow + "." + RustImports.toSnakeCase(methodName) + "(" + ifaceArgTexts.join(", ") + ")";
					}
					if (receiverNeedsRcBorrow(target)) {
						var clsInfo = classOfType(isNullType(target.ty) ? innerNonNull(target.ty) : target.ty);
						if (clsInfo != null) {
							var clsMod = types.moduleOf(clsInfo.fullName);
							if (clsMod.length > 0 && clsMod != imports.selfModule) {
								imports.requireType(clsMod, clsInfo.name);
							}
							var recvText = emitExpr(target, false);
							var mSnake = RustImports.toSnakeCase(methodName);
							var mFn = findInstanceFunc(clsInfo, methodName);
							if (mFn != null) {
								var argTexts = emitCallArgsForFunc(args, mFn, false, clsInfo, findMemberField(clsInfo, methodName, false));
								var mutPrefix = "&mut " + recvText + ".borrow_mut().";
								var takeLines:Array<String> = [];
								var restoreLines:Array<String> = [];
								var ai = 0;
								while (ai < argTexts.length) {
									if (StringTools.startsWith(argTexts[ai], mutPrefix)) {
										var fieldExpr = recvText + ".borrow_mut()." + argTexts[ai].substr(mutPrefix.length);
										var tmpName = "__mut_arg_" + ai;
										takeLines.push("let mut " + tmpName + " = std::mem::take(&mut " + fieldExpr + ");");
										restoreLines.push(fieldExpr + " = " + tmpName + ";");
										argTexts[ai] = "&mut " + tmpName;
									}
									ai = ai + 1;
								}
								if (recvText == "self" && currentClass != null && usesHandleIdentity(currentClass) && clsInfo.fullName == currentClass.fullName && !currentFunctionIsStatic) {
									var innerCall = "self." + mSnake + "_inner(" + argTexts.join(", ") + ")";
									if (takeLines.length > 0) {
										return "{ " + takeLines.join(" ") + " let __r = " + innerCall + "; " + restoreLines.join(" ") + " __r }";
									}
									return innerCall;
								}
								var allArgs = ["&" + recvText].concat(argTexts);
								var callExpr = RustImports.declarationName(clsMod, clsInfo.name) + "::" + mSnake + "(" + allArgs.join(", ") + ")";
								if (takeLines.length > 0) {
									return "{ " + takeLines.join(" ") + " let __r = " + callExpr + "; " + restoreLines.join(" ") + " __r }";
								}
								return callExpr;
							}
						}
					}
				}
				var recvText = emitField(target, methodName, isStatic, callee.ty);
				var resolvedFn:Null<IrFunc> = null;
				var resolvedCls:Null<IrClassDecl> = null;
				var resolvedField:Null<IrField> = null;
				var resolvedStaticCls:Null<IrClassDecl> = null;
				if (isStatic) {
					switch (tNode.kind) {
						case ETypeExpr(fullName):
							var sCls = symtab.findClass(fullName);
							if (sCls == null) {
								sCls = resolveAbstractImplClass(fullName);
							}
							if (sCls != null) {
								resolvedFn = findStaticFunc(sCls, methodName);
								if (resolvedFn != null) {
									resolvedCls = sCls;
									resolvedField = findMemberField(sCls, methodName, true);
								}
							}
						case _:
					}
				} else {
					var iCls = classOfType(target.ty);
					if (iCls != null) {
						resolvedFn = findInstanceFunc(iCls, methodName);
						if (resolvedFn != null) {
							resolvedCls = iCls;
							resolvedField = findMemberField(iCls, methodName, false);
						} else {
							var sf = findStaticFunc(iCls, methodName);
							if (sf != null) {
								resolvedFn = sf;
								resolvedCls = iCls;
								resolvedField = findMemberField(iCls, methodName, true);
								resolvedStaticCls = iCls;
							}
						}
					}
				}
				if (resolvedStaticCls != null) {
					var sMod = types.moduleOf(resolvedStaticCls.fullName);
					var sSnake = RustImports.toSnakeCase(methodName);
					var isTopLevel = resolvedField != null && (IrView.hasMeta(resolvedField.meta, ":topLevel") || IrView.hasMeta(resolvedField.meta, ":free"));
					if (isTopLevel) {
						if (sMod.length > 0 && sMod != imports.selfModule) {
							imports.requireType(sMod, sSnake);
						}
						var sArgTexts = emitCallArgsForFunc(args, resolvedFn, true, resolvedCls, resolvedField);
						return sSnake + "(" + sArgTexts.join(", ") + ")";
					}
					if (sMod.length > 0 && sMod != imports.selfModule) {
						imports.requireType(sMod, resolvedStaticCls.name);
					}
					var sArgTexts = emitCallArgsForFunc(args, resolvedFn, true, resolvedCls, resolvedField);
					return RustImports.declarationName(sMod, resolvedStaticCls.name) + "::" + sSnake + "(" + sArgTexts.join(", ") + ")";
				}
				if (isStatic && methodName == "trace" && args.length >= 1) {
					var isLogRecv = switch (stripWrap(target).kind) {
						case ETypeExpr(fn) if (fn == "haxe.Log" || fn == "Log"): true;
						case _: false;
					};
					if (isLogRecv) {
						return "println!(\"{}\", " + emitExpr(args[0], false) + ")";
					}
				}
				if (!isStatic && (methodName == "get_message" || methodName == "message") && args.length == 0) {
					var excInnerTy = isNullType(target.ty) ? innerNonNull(target.ty) : target.ty;
					var isExcRecv = switch (view.follow(excInnerTy)) {
						case TClass(fn, _) if (fn == "haxe.Exception" || fn == "Exception"): true;
						case _: false;
					};
					if (isExcRecv) {
						return recvText;
					}
				}
				var argTexts = emitCallArgsForFunc(args, resolvedFn, isStatic, resolvedCls, resolvedField);
				var flattenSortedGet = false;
				if (!isStatic && (methodName == "has" || methodName == "get" || methodName == "put") && argTexts.length >= 1) {
					var stRecvName = switch (IrQueries.follow(isNullType(target.ty) ? innerNonNull(target.ty) : target.ty, symtab)) {
						case TClass(fn, _): fn;
						case TAbstract(fn, _, _): fn;
						case _: "";
					};
					var isSortedSetBuilder = stRecvName == "runtime.SortedSetTableBuilder" || stRecvName == "runtime.SortedTable.SortedSetTableBuilder" || stRecvName == "std.SortedSetBuilder" || stRecvName == "SortedSetBuilder";
					var isSortedMapBuilderByLocal = switch (stripWrap(target).kind) {
						case ELocal(lv): sortedMapBuilderLocalIds.indexOf(lv.id) >= 0;
						case _: false;
					};
					var isSortedMapBuilder = isSortedMapBuilderByLocal || stRecvName == "runtime.SortedMapTableBuilder" || stRecvName == "runtime.SortedTable.SortedMapTableBuilder" || stRecvName == "std.SortedMapBuilder" || stRecvName == "SortedMapBuilder";
					var isSortedTable = isSortedSetBuilder || isSortedMapBuilder || RustType.isContentEqSortedTable(stRecvName);
					if (isSortedTable) {
						var stParams:Array<IrType> = switch (IrQueries.follow(isNullType(target.ty) ? innerNonNull(target.ty) : target.ty, symtab)) {
							case TClass(_, ps): ps;
							case TAbstract(_, ps, _): ps;
							case _: [];
						};
						var stKeyTy:Null<IrType> = stParams.length >= 1 ? stParams[0] : null;
						var stValTy:Null<IrType> = stParams.length >= 2 ? stParams[1] : null;
						if (methodName == "get" && stValTy != null && isNullType(stValTy)) {
							flattenSortedGet = true;
						}
						var keyArgIsBorrowedStr = args.length >= 1 && switch (stripWrap(args[0]).kind) {
							case ELocal(lv):
								var rawArgTy = argTypeOf(localName(lv));
								(rawArgTy == "&UStr") || (isStringType(lv.ty) && !isNullType(lv.ty) && paramVarIds.indexOf(lv.id) >= 0 && optionLocalIds.indexOf(lv.id) < 0);
							case _: false;
						};
						if ((stKeyTy == null || !isNullType(stKeyTy)) && args.length >= 1 && isOptionExpr(args[0]) && !StringTools.startsWith(argTexts[0], "&") && !StringTools.startsWith(argTexts[0], "match &")) {
							argTexts[0] = "match &(" + argTexts[0] + ") { Some(__v) => __v, None => unreachable!() }";
						} else if (args.length >= 1 && keyArgIsBorrowedStr) {
							imports.requireType("runtime.UString", "UString");
							argTexts[0] = "&UString::from(" + argTexts[0] + ")";
						} else if (args.length >= 1 && !StringTools.startsWith(argTexts[0], "&") && argTexts[0] != "None") {
							argTexts[0] = "&(" + argTexts[0] + ")";
						}
						if (methodName == "put" && argTexts.length >= 2 && isSortedMapBuilder) {
							var valArgIsBorrowedStr = args.length >= 2 && switch (stripWrap(args[1]).kind) {
								case ELocal(lv):
									var rawArgTy = argTypeOf(localName(lv));
									(rawArgTy == "&UStr") || (isStringType(lv.ty) && !isNullType(lv.ty) && paramVarIds.indexOf(lv.id) >= 0 && optionLocalIds.indexOf(lv.id) < 0);
								case _: false;
							};
							if (stValTy != null && !isNullType(stValTy) && args.length >= 2 && isOptionExpr(args[1]) && !StringTools.startsWith(argTexts[1], "&") && !StringTools.startsWith(argTexts[1], "match &")) {
								argTexts[1] = "match &(" + argTexts[1] + ") { Some(__v) => __v, None => unreachable!() }";
							} else if (valArgIsBorrowedStr) {
								imports.requireType("runtime.UString", "UString");
								argTexts[1] = "&UString::from(" + argTexts[1] + ")";
							} else if (!StringTools.startsWith(argTexts[1], "&") && argTexts[1] != "None") {
								argTexts[1] = "&(" + argTexts[1] + ")";
							}
						}
					}
				}
				if (resolvedFn == null && !isStatic) {
					var cfTy = isNullType(callee.ty) ? innerNonNull(callee.ty) : callee.ty;
					var cfFollow = IrQueries.follow(cfTy, symtab);
					var isClosureField = switch (cfFollow) {
						case TFn(_, _): true;
						default: false;
					};
					var recvOwnerCls = classOfType(target.ty);
					var isDataField = false;
					if (recvOwnerCls != null) {
						var ownerField = findMemberField(recvOwnerCls, methodName, false);
						if (ownerField != null) {
							isDataField = switch (ownerField.kind) {
								case IFKVar(_, _): true;
								case _: false;
							};
						}
					} else {
						var recvFollowForField = IrQueries.follow(isNullType(target.ty) ? innerNonNull(target.ty) : target.ty, symtab);
						isDataField = switch (recvFollowForField) {
							case TAnon(_, _): true;
							case _: false;
						};
					}
					var mSnakeCall = RustImports.toSnakeCase(methodName);
					var isKnownInstanceMethod = !isDataField && (StringTools.endsWith(recvText, "." + mSnakeCall + ".clone()")
						|| StringTools.endsWith(recvText, "." + mSnakeCall + ".clone(); __v })")
						|| StringTools.endsWith(recvText, "." + mSnakeCall + "; __v })")
						|| StringTools.endsWith(recvText, "." + mSnakeCall + ".clone(); __handle_read })")
						|| StringTools.endsWith(recvText, "." + mSnakeCall + "; __handle_read })"));
					if (isClosureField && !isKnownInstanceMethod) {
						argTexts = emitCallArgsForFnType(args, cfFollow);
						if (isNullType(callee.ty)) {
							return "(match " + recvText + " { Some(ref __cb) => __cb.clone(), None => unreachable!() }.borrow_mut())(" + argTexts.join(", ") + ")";
						}
						return "(" + recvText + ".borrow_mut())(" + argTexts.join(", ") + ")";
					}
				}
				if (!isStatic && StringTools.endsWith(recvText, ".clone()")) {
					recvText = recvText.substr(0, recvText.length - 8);
				} else if (!isStatic && StringTools.endsWith(recvText, ".clone(); __v })")) {
					recvText = recvText.substr(0, recvText.length - ".clone(); __v })".length) + "; __v })";
				} else if (!isStatic && StringTools.endsWith(recvText, ".clone(); __handle_read })")) {
					recvText = recvText.substr(0, recvText.length - ".clone(); __handle_read })".length) + "; __handle_read })";
				}
				var flatSuffix = flattenSortedGet ? ".flatten()" : "";
				var isWrappedRecv = !isStatic && ((StringTools.startsWith(recvText, "({ let __v = ") && StringTools.endsWith(recvText, "; __v })"))
					|| (StringTools.startsWith(recvText, "({ let __handle_read = ") && StringTools.endsWith(recvText, "; __handle_read })")));
				if (isWrappedRecv) {
					var wrapPrefix = StringTools.startsWith(recvText, "({ let __handle_read = ") ? "({ let __handle_read = " : "({ let __v = ";
					var wrapSuffix = StringTools.startsWith(recvText, "({ let __handle_read = ") ? "; __handle_read })" : "; __v })";
					var innerRecv = recvText.substr(wrapPrefix.length, recvText.length - wrapPrefix.length - wrapSuffix.length);
					var hasPotentialReentrancy = false;
					var ai = 0;
					while (ai < argTexts.length) {
						var at = argTexts[ai];
						if (at.indexOf("::") >= 0 || at.indexOf(".borrow") >= 0 || at.indexOf("move |") >= 0 || at.indexOf("=>") >= 0 || at.indexOf("&this") >= 0 || at.indexOf("this.clone()") >= 0) {
							hasPotentialReentrancy = true;
							break;
						}
						ai = ai + 1;
					}
					if (hasPotentialReentrancy) {
						var lastDot = innerRecv.lastIndexOf(".");
						if (lastDot > 0) {
							var baseObj = innerRecv.substr(0, lastDot);
							var methodSuffix = innerRecv.substr(lastDot + 1);
							return "{ let __recv = " + baseObj + ".clone(); __recv }." + methodSuffix + "(" + argTexts.join(", ") + ")" + flatSuffix;
						}
					}
					return "({ let __v = " + innerRecv + "(" + argTexts.join(", ") + ")" + flatSuffix + "; __v })";
				}
				return recvText + "(" + argTexts.join(", ") + ")" + flatSuffix;
			case ETypeExpr(fullName):
				if ((fullName == "std.Process.args" || fullName == "Process.args") && args.length == 0) {
					imports.requireType("runtime.UString", "UString");
					return "std::env::args().skip(1).map(|__s| UString::from(__s.as_str())).collect::<Vec<UString>>()";
				}
				if ((fullName == "std.Console.println" || fullName == "std.Console.log" || fullName == "Console.log" || fullName == "Console.println") && args.length == 1) {
					return "println!(\"{}\", " + emitExpr(args[0], false) + ")";
				}
				if ((fullName == "std.Process.exit" || fullName == "Process.exit") && args.length == 1) {
					return "std::process::exit(" + emitExpr(args[0], false) + ")";
				}
				var testPrefix = StringTools.startsWith(fullName, "std.Test.") ? "std.Test."
					: (StringTools.startsWith(fullName, "Test.") ? "Test."
					: (StringTools.startsWith(fullName, "std.Assert.") ? "std.Assert." : null));
				if (testPrefix != null) {
					var testLowered = tryLowerTestCall(fullName.substr(testPrefix.length), args);
					if (testLowered != null) {
						return testLowered;
					}
				}
				if (fullName == "runtime.SortedTable.mapBuilder" || fullName == "runtime.SortedTable.setBuilder"
					|| fullName == "std.SortedTable.mapBuilder" || fullName == "std.SortedTable.setBuilder"
					|| fullName == "SortedTable.mapBuilder" || fullName == "SortedTable.setBuilder"
					|| fullName == "mapBuilder" || fullName == "setBuilder") {
					imports.markShimUsed("runtime.SortedTable");
					imports.requireType("runtime.SortedTable", "SortedTable");
					var argTexts = emitCallArgs(args);
					var fnName = (fullName == "runtime.SortedTable.mapBuilder" || fullName == "std.SortedTable.mapBuilder" || fullName == "SortedTable.mapBuilder" || fullName == "mapBuilder") ? "sorted_table_map_builder" : "sorted_table_set_builder";
					return "SortedTable::" + fnName + "(" + argTexts.join(", ") + ")";
				}
				var argTexts = emitCallArgs(args);
				return emitTypeExpr(fullName) + "(" + argTexts.join(", ") + ")";
			case _:
				var fnText = emitExpr(callee, false);
				var fnFollow = IrQueries.follow(isNullType(callee.ty) ? innerNonNull(callee.ty) : callee.ty, symtab);
				var isClosureValue = switch (fnFollow) {
					case TFn(_, _): true;
					default: false;
				};
				var argTexts = isClosureValue ? emitCallArgsForFnType(args, fnFollow) : emitCallArgs(args);
				var isBareClosure = switch (stripWrap(callee).kind) {
					case ELocal(lv): bareClosureLocalIds.indexOf(lv.id) >= 0;
					default: false;
				};
				if (isClosureValue && !isBareClosure) {
					if (isNullType(callee.ty) || isOptionExpr(callee)) {
						var argBinds:Array<String> = [];
						var argNames:Array<String> = [];
						var bi = 0;
						while (bi < argTexts.length) {
							argBinds.push("let __ca" + bi + " = " + argTexts[bi] + ";");
							argNames.push("__ca" + bi);
							bi = bi + 1;
						}
						var bindPrefix = argBinds.length > 0 ? argBinds.join(" ") + " " : "";
						return "{ " + bindPrefix + "let __r = (match " + fnText + " { Some(ref __cb) => __cb.clone(), None => unreachable!() }.borrow_mut())(" + argNames.join(", ") + "); __r }";
					}
					var argBinds:Array<String> = [];
					var argNames:Array<String> = [];
					var bi = 0;
					while (bi < argTexts.length) {
						argBinds.push("let __ca" + bi + " = " + argTexts[bi] + ";");
						argNames.push("__ca" + bi);
						bi = bi + 1;
					}
					var bindPrefix = argBinds.length > 0 ? argBinds.join(" ") + " " : "";
					return "{ " + bindPrefix + "let __r = (" + fnText + ".borrow_mut())(" + argNames.join(", ") + "); __r }";
				}
				return fnText + "(" + argTexts.join(", ") + ")";
		}
	}

	function emitCallArgsForFnType(args:Array<IrExpr>, fnTy:IrType):Array<String> {
		return switch (IrQueries.follow(fnTy, symtab)) {
			case TFn(paramTys, _):
				var out:Array<String> = [];
				var i = 0;
				while (i < args.length) {
					if (i < paramTys.length) {
						out.push(coerceCallArg(args[i], paramTys[i].ty, false, false, false));
					} else {
						out.push(emitExpr(args[i], false));
					}
					i = i + 1;
				}
				out;
			case _:
				emitCallArgs(args);
		};
	}

	function widenedDynIfaceOf(e:IrExpr):Null<String> {
		return switch (stripWrap(e).kind) {
			case ELocal(v):
				var idx = widenedDynLocalIds.indexOf(v.id);
				idx >= 0 ? widenedDynLocalIfaces[idx] : null;
			case EArray(arrExpr, _):
				widenedDynIfaceOf(arrExpr);
			case _:
				null;
		};
	}

	function classOfType(t:IrType):Null<IrClassDecl> {
		return switch (IrQueries.follow(t, symtab)) {
			case TClass(fullName, _) | TInterface(fullName, _): symtab.findClass(fullName);
			case TTypeRef(inner): classOfType(inner);
			case _: null;
		};
	}

	function resolveAbstractImplClass(fullName:String):Null<IrClassDecl> {
		if (StringTools.endsWith(fullName, "_Impl_")) {
			return symtab.findClass(fullName);
		}
		var absDecl = symtab.findAbstract(fullName);
		if (absDecl == null) {
			return null;
		}
		var parts = fullName.split(".");
		var absShort = parts[parts.length - 1];
		var pack = parts.slice(0, parts.length - 1);
		var modName = types.moduleOf(fullName);
		if (modName != null && modName.length > 0) {
			var modParts = modName.split(".");
			var modShort = modParts[modParts.length - 1];
			var modPack = modParts.slice(0, modParts.length - 1);
			var c1 = (modPack.length > 0 ? modPack.join(".") + "." : "") + "_" + modShort + "." + absShort + "_Impl_";
			var r1 = symtab.findClass(c1);
			if (r1 != null) {
				return r1;
			}
		}
		var c2 = (pack.length > 0 ? pack.join(".") + "." : "") + "_" + absShort + "." + absShort + "_Impl_";
		var r2 = symtab.findClass(c2);
		if (r2 != null) {
			return r2;
		}
		var c3 = (pack.length > 0 ? pack.join(".") + "." : "") + absShort + "_Impl_";
		return symtab.findClass(c3);
	}

	function findStaticFunc(cls:IrClassDecl, name:String):Null<IrFunc> {
		for (f in cls.statics) {
			if (f.name == name) {
				return switch (f.kind) {
					case IFKMethod(fn): fn;
					case _: null;
				};
			}
		}
		return null;
	}

	function findInstanceFunc(cls:IrClassDecl, name:String):Null<IrFunc> {
		if (name == "new" && cls.ctor != null) {
			return switch (cls.ctor.kind) {
				case IFKMethod(fn): fn;
				case _: null;
			};
		}
		for (f in cls.fields) {
			if (f.name == name) {
				return switch (f.kind) {
					case IFKMethod(fn): fn;
					case _: null;
				};
			}
		}
		return null;
	}

	function isStaticConstStrExpr(arg:IrExpr):Bool {
		return switch (stripWrap(arg).kind) {
			case EField(ft, fname, true):
				switch (stripWrap(ft).kind) {
					case ETypeExpr(fn):
						var fc = symtab.findClass(fn);
						var fsf = fc != null ? findStaticField(fc, fname) : null;
						fsf != null && isConstVarField(fsf) && fsf.init != null && isStringType(fsf.ty);
					case _: false;
				}
			case EIf(_, t, e) if (e != null):
				isStaticConstStrExpr(t) && isStaticConstStrExpr(e);
			case _: false;
		};
	}

	function findMemberField(cls:IrClassDecl, name:String, isStatic:Bool):Null<IrField> {
		var list = isStatic ? cls.statics : cls.fields;
		for (f in list) {
			if (f.name == name) {
				return f;
			}
		}
		return null;
	}

	function exprContainsCallOrLocal(e:IrExpr, localId:Int):Bool {
		var hit = false;
		walkExpr(e, function(node) {
			if (hit) return;
			switch (node.kind) {
				case ECall(_, _) | ENew(_, _, _): hit = true;
				case ELocal(lv) if (lv.id == localId): hit = true;
				case _:
			}
		});
		return hit;
	}

	function exprContainsCall(e:IrExpr):Bool {
		var hit = false;
		walkExpr(e, function(node) {
			if (hit) return;
			switch (node.kind) {
				case ECall(_, _) | ENew(_, _, _): hit = true;
				case _:
			}
		});
		return hit;
	}

	function exprContainsCallOrThis(e:IrExpr):Bool {
		var hit = false;
		walkExpr(e, function(node) {
			if (hit) return;
			switch (node.kind) {
				case ECall(_, _) | ENew(_, _, _): hit = true;
				case EConst(ICThis): hit = true;
				case _:
			}
		});
		return hit;
	}

	function canBorrowPlainFieldArg(arg:IrExpr, allArgs:Array<IrExpr>, argIndex:Int):Bool {
		return switch (stripWrap(arg).kind) {
			case EField(fTarget, fieldName, false) if (!receiverNeedsRcBorrow(fTarget)):
				switch (stripWrap(fTarget).kind) {
					case ELocal(v):
						var j = 0;
						while (j < allArgs.length) {
							if (j != argIndex) {
								var sib = stripWrap(allArgs[j]);
								var disjoint = switch (sib.kind) {
									case EField(st, sf, false) if (sf != fieldName):
										switch (stripWrap(st).kind) {
											case ELocal(sv): sv.id == v.id;
											case _: false;
										}
									case _: false;
								};
								if (!disjoint && exprContainsCallOrLocal(sib, v.id)) {
									return false;
								}
							}
							j = j + 1;
						}
						true;
					case EConst(ICThis):
						var j = 0;
						while (j < allArgs.length) {
							if (j != argIndex) {
								var sib = stripWrap(allArgs[j]);
								var disjoint = switch (sib.kind) {
									case EField(st, sf, false) if (sf != fieldName):
										switch (stripWrap(st).kind) {
											case EConst(ICThis): true;
											case _: false;
										}
									case _: false;
								};
								if (!disjoint && exprContainsCallOrThis(sib)) {
									return false;
								}
							}
							j = j + 1;
						}
						true;
					case _: false;
				}
			case _: false;
		};
	}

	function emitCallArgsForFunc(args:Array<IrExpr>, fn:Null<IrFunc>, isStaticCall:Bool = false, ?cls:IrClassDecl, ?cf:IrField):Array<String> {
		if (fn == null) {
			return emitCallArgs(args);
		}
		var decl = declRef[0];
		var aligned:Array<Null<IrExpr>> = null;
		if (args.length < fn.args.length) {
			var hasOptional = false;
			var oi = 0;
			while (oi < fn.args.length) {
				if (isNullType(fn.args[oi].ty)) {
					hasOptional = true;
					break;
				}
				oi = oi + 1;
			}
			if (hasOptional) {
				aligned = alignArgsToParams(args, fn.args);
			}
		}
		var out:Array<String> = [];
		var isAbsImplStatic = isStaticCall && cls != null && StringTools.endsWith(cls.fullName, "_Impl_");
		var i = 0;
		while (i < fn.args.length) {
			var p = fn.args[i];
			var argExpr:Null<IrExpr> = aligned != null ? aligned[i] : (i < args.length ? args[i] : null);
			if (argExpr != null) {
				if (isAbsImplStatic && i == 0 && p.name == "this") {
					var argAbsDecl = switch (isNullType(argExpr.ty) ? innerNonNull(argExpr.ty) : argExpr.ty) {
						case TAbstract(an, _, _): symtab.findAbstract(an);
						case _: null;
					};
					if (argAbsDecl != null && RustType.isValueTypeAbstract(argAbsDecl)) {
						var selfTxt = emitExpr(argExpr, false);
						if (isNullType(argExpr.ty) || isOptionExpr(argExpr)) {
							selfTxt = "(match &" + selfTxt + " { Some(__v) => __v.clone(), None => unreachable!() })";
						} else if (selfTxt.indexOf("let mut this") >= 0) {
							var absFullName = switch (isNullType(argExpr.ty) ? innerNonNull(argExpr.ty) : argExpr.ty) {
								case TAbstract(an, _, _): an;
								case _: "";
							};
							var absMod = types.moduleOf(absFullName);
							if (absMod.length > 0 && absMod != imports.selfModule) {
								imports.requireType(absMod, argAbsDecl.name);
							}
							var absEmitted = RustImports.declarationName(absMod, argAbsDecl.name);
							if (!StringTools.startsWith(selfTxt, absEmitted + "(")) {
								selfTxt = absEmitted + "(" + selfTxt + ")";
							}
						}
						out.push(StringTools.startsWith(selfTxt, "&") ? selfTxt : "&(" + selfTxt + ")");
						i = i + 1;
						continue;
					}
				}
				var mutated = decl != null && fn.body != null && decl.argIsMutated(fn.body, p.name);
				var isMutParam = mutated && isArrayType(p.ty) && !isReadOnlyArrayType(p.ty);
				var isStructMutParam = isStaticCall && mutated && !isArrayType(p.ty) && !isNullType(p.ty) && decl.isMutableRefParamType(p.ty) && !decl.isPlainClassHandleOrNull(p.ty);
				var isOptVecRefParam = !mutated && decl != null && decl.ownership != null && cls != null && cf != null
					&& isStaticCall
					&& decl.isNullArrayParamType(p.ty)
					&& types.of(p.ty).indexOf("DefineEntry") < 0
					&& decl.ownership.isReadOnlyNullArrayParam(cls, cf, fn.body, p.name, true, false);
				var isStructRefParam = !mutated && !isOptVecRefParam && decl != null && decl.ownership != null && cls != null && cf != null
					&& isStaticCall
					&& decl.isStructRefCandidateType(p.ty)
					&& !isNullType(p.ty)
					&& !decl.isPlainClassHandleOrNull(p.ty)
					&& !isArrayType(p.ty)
					&& !isStringType(p.ty)
					&& decl.ownership.isReadOnlyStructParam(cls, cf, fn.body, p.name, true, false);
				var isEscapingRoArrayParam = !mutated && decl != null && decl.ownership != null && cls != null && cf != null
					&& isStaticCall
					&& RustOwnershipSummary.isReadOnlyArrayParamType(p.ty)
					&& decl.ownership.isEscapingReadOnlyArrayParam(cls, cf, fn.body, p.name, true, false);
				var isNonEscapingRoArrayParam = !mutated && !isEscapingRoArrayParam && isStaticCall
					&& RustOwnershipSummary.isReadOnlyArrayParamType(p.ty);
				var argDefault = defaultArgExprForField(cf, i, p.ty);
				var argText:Null<String> = null;
				if (isOptVecRefParam) {
					switch (stripWrap(argExpr).kind) {
						case ELocal(lv) if (optVecRefParamIds.indexOf(lv.id) >= 0):
							argText = localName(lv);
						case _:
					}
				} else if (isStructRefParam) {
					switch (stripWrap(argExpr).kind) {
						case ELocal(lv) if (structRefParamIds.indexOf(lv.id) >= 0):
							argText = localName(lv);
						case _:
							var mutPos = decl.ownership.mutableParamPositions(cf, cls, isStaticCall);
							if (RustPlaceBorrow.canBorrowStructRefPlaceArg(placeBorrowHost(), argExpr, args, i, isStaticCall ? 0 : 1, mutPos)) {
								var placePath = RustPlaceBorrow.borrowStructRefPlacePath(placeBorrowHost(), argExpr);
								if (placePath != null) {
									argText = "&" + placePath;
								}
							}
					}
				} else if (isEscapingRoArrayParam) {
					switch (stripWrap(argExpr).kind) {
						case ELocal(lv) if (escapingReadOnlyArrayParamIds.indexOf(lv.id) >= 0):
							argText = localName(lv) + ".clone()";
						case _:
					}
				} else if (isNonEscapingRoArrayParam) {
					switch (stripWrap(argExpr).kind) {
						case ELocal(lv) if (escapingReadOnlyArrayParamIds.indexOf(lv.id) >= 0):
							argText = "&" + localName(lv);
						case _:
					}
				}
				if (argText == null) {
					var handleBorrowMutPos = (decl != null && decl.ownership != null && cls != null && cf != null)
						? decl.ownership.mutableParamPositions(cf, cls, isStaticCall)
						: null;
					var allowHandleFieldBorrow = !isMutParam && !isStructMutParam
						&& RustPlaceBorrow.canBorrowImmutableHandleFieldArg(placeBorrowHost(), argExpr, args, i, isStaticCall ? 0 : 1, handleBorrowMutPos);
					argText = coerceCallArg(argExpr, p.ty, isMutParam, false, isStructMutParam, argDefault, isOptVecRefParam, isStructRefParam, isEscapingRoArrayParam, allowHandleFieldBorrow);
					if (isOptVecRefParam) {
						if (StringTools.startsWith(argText, "Some(") && !StringTools.startsWith(argText, "Some(&")) {
							argText = "Some(&" + argText.substr(5);
						} else if (isOptionExpr(argExpr) && !StringTools.endsWith(argText, ".as_deref()") && argText != "None") {
							argText = argText + ".as_deref()";
						}
					} else if (isStructRefParam && !StringTools.startsWith(argText, "&")) {
						argText = "&" + (allowHandleFieldBorrow ? stripBorrowCloneWrap(argText) : argText);
					} else if (!mutated && argText == "self" && inValueTypeMethod && !isNullType(p.ty) && !isTypeCopy(p.ty)) {
						argText = "self.clone()";
					} else if (isBytesType(p.ty) && !isNullType(p.ty) && StringTools.startsWith(argText, "&(") && StringTools.endsWith(argText, ".clone())") && canBorrowPlainFieldArg(argExpr, args, i)) {
						argText = argText.substr(0, argText.length - ".clone())".length) + ")";
					}
				}
				out.push(argText);
			} else {
				var omittedDefault = defaultArgExprForField(cf, i, p.ty);
				if (omittedDefault != null) {
					out.push(isNullType(p.ty) && omittedDefault != "None" ? "Some(" + omittedDefault + ")" : omittedDefault);
				} else {
					out.push(isNullType(p.ty) ? "None" : defaultValueForType(p.ty));
				}
			}
			i = i + 1;
		}
		if (aligned == null) {
			while (i < args.length) {
				out.push(emitExpr(args[i], false));
				i = i + 1;
			}
		}
		return out;
	}

	function alignArgsToParams(args:Array<IrExpr>, params:Array<IrVar>):Null<Array<Null<IrExpr>>> {
		var n = args.length;
		var m = params.length;
		var INF = 1000000;
		var dp:Array<Array<Int>> = [];
		var choice:Array<Array<Int>> = []; // 1 = match(ai, pi), 2 = skip(pi)
		var ai = 0;
		while (ai <= n) {
			var row:Array<Int> = [];
			var crow:Array<Int> = [];
			var pi = 0;
			while (pi <= m) {
				row.push(INF);
				crow.push(0);
				pi = pi + 1;
			}
			dp.push(row);
			choice.push(crow);
			ai = ai + 1;
		}
		dp[n][m] = 0;
		var pi = m - 1;
		while (pi >= 0) {
			if (isNullType(params[pi].ty) && dp[n][pi + 1] < INF) {
				dp[n][pi] = dp[n][pi + 1] + 10;
				choice[n][pi] = 2;
			}
			pi = pi - 1;
		}
		ai = n - 1;
		while (ai >= 0) {
			pi = m - 1;
			while (pi >= 0) {
				var best = INF;
				var bestC = 0;
				var mc = argParamMatchCost(args[ai], params[pi].ty);
				if (mc < INF && dp[ai + 1][pi + 1] < INF) {
					var cand = mc + dp[ai + 1][pi + 1];
					if (cand < best) {
						best = cand;
						bestC = 1;
					}
				}
				if (isNullType(params[pi].ty) && dp[ai][pi + 1] < INF) {
					var skipCand = 10 + dp[ai][pi + 1];
					if (skipCand < best) {
						best = skipCand;
						bestC = 2;
					}
				}
				dp[ai][pi] = best;
				choice[ai][pi] = bestC;
				pi = pi - 1;
			}
			ai = ai - 1;
		}
		if (dp[0][0] >= INF) {
			return null;
		}
		var result:Array<Null<IrExpr>> = [];
		var aIdx = 0;
		var pIdx = 0;
		while (pIdx < m) {
			if (choice[aIdx][pIdx] == 1) {
				result.push(args[aIdx]);
				aIdx = aIdx + 1;
				pIdx = pIdx + 1;
			} else {
				result.push(null);
				pIdx = pIdx + 1;
			}
		}
		return result;
	}

	function argParamMatchCost(arg:IrExpr, paramTy:IrType):Int {
		var INF = 1000000;
		var stripped = stripWrap(arg);
		var pIsNull = isNullType(paramTy);
		var pInner = IrQueries.follow(pIsNull ? innerNonNull(paramTy) : paramTy, symtab);
		switch (stripped.kind) {
			case EConst(ICNull):
				return pIsNull ? 0 : INF;
			case EArrayDecl(elems) if (elems.length == 0):
				return isArrayType(pInner) ? 0 : INF;
			case EArrayDecl(elems) if (elems.length > 0):
				if (!isArrayType(pInner)) {
					return INF;
				}
				var pElemTy = switch (pInner) {
					case TClass(_, params) if (params.length == 1): IrQueries.follow(params[0], symtab);
					case _: null;
				};
				if (pElemTy != null) {
					var eIsNull = isNullType(elems[0].ty);
					var eInner = IrQueries.follow(eIsNull ? innerNonNull(elems[0].ty) : elems[0].ty, symtab);
					return alignTypeCost(eInner, pElemTy, pIsNull ? 1 : 0);
				}
				return pIsNull ? 1 : 0;
			case EConst(ICString(_)):
				return isStringType(pInner) ? (pIsNull ? 1 : 0) : INF;
			case EConst(ICBool(_)):
				return switch (pInner) { case TBool: pIsNull ? 1 : 0; case TError | TParam(_): 2; case _: INF; };
			case EConst(ICInt(_)):
				return switch (pInner) {
					case TInt(_): pIsNull ? 1 : 0;
					case TFloat(_): pIsNull ? 1 : 0;
					case TError | TParam(_): 2;
					case _: INF;
				};
			case EConst(ICFloat(_)):
				return switch (pInner) {
					case TFloat(_): pIsNull ? 1 : 0;
					case TError | TParam(_): 2;
					case _: INF;
				};
			case _:
		}
		var aIsNull = isNullType(arg.ty);
		var aInner = IrQueries.follow(aIsNull ? innerNonNull(arg.ty) : arg.ty, symtab);
		switch (stripped.kind) {
			case EField(ft, _, true):
				switch (stripWrap(ft).kind) {
					case ETypeExpr(efn) if (symtab.findEnum(efn) != null):
						aInner = TEnum(efn, []);
						aIsNull = false;
					case _:
				}
			case _:
		}
		// Reject passing null-typed value into non-null unless exact mismatch elsewhere
		if (aIsNull && !pIsNull) {
			var isEnumCtor = switch (stripped.kind) {
				case EField(t, _, true): switch (stripWrap(t).kind) { case ETypeExpr(_): true; case _: false; };
				case ECall(f, _): switch (stripWrap(f).kind) { case EField(t, _, true): switch (stripWrap(t).kind) { case ETypeExpr(_): true; case _: false; }; case _: false; };
				case _: false;
			};
			if (!isEnumCtor) {
				return INF;
			}
			return alignTypeCost(aInner, pInner, 3);
		}
		return alignTypeCost(aInner, pInner, aIsNull != pIsNull ? 1 : 0);
	}

	function alignTypeCost(a:IrType, p:IrType, nullPenalty:Int):Int {
		var INF = 1000000;
		switch (p) {
			case TError | TParam(_):
				return 2 + nullPenalty;
			case _:
		}
		switch (a) {
			case TError | TParam(_):
				return 2 + nullPenalty;
			case TString:
				return switch (p) { case TString: nullPenalty; case _: INF; };
			case TBool:
				return switch (p) { case TBool: nullPenalty; case _: INF; };
			case TInt(aw):
				return switch (p) {
					case TInt(pw): (aw == pw ? 0 : 1) + nullPenalty;
					case TFloat(_): 2 + nullPenalty;
					case _: INF;
				};
			case TFloat(aw):
				return switch (p) {
					case TFloat(pw): (aw == pw ? 0 : 1) + nullPenalty;
					case _: INF;
				};
			case TEnum(an, _):
				return switch (p) {
					case TEnum(pn, _): an == pn ? nullPenalty : INF;
					case _: INF;
				};
			case TAbstract(an, _):
				return switch (p) {
					case TAbstract(pn, _): an == pn ? nullPenalty : INF;
					case _: INF;
				};
			case TClass(an, ap):
				return switch (p) {
					case TClass(pn, pp):
						if (an == pn) {
							if (ap.length == 1 && pp.length == 1) {
								var inner = alignTypeCost(IrQueries.follow(ap[0], symtab), IrQueries.follow(pp[0], symtab), 0);
								return inner < INF ? inner + nullPenalty : INF;
							}
							return nullPenalty;
						}
						if (isArrayClassName(an) && isArrayClassName(pn)) {
							if (ap.length == 1 && pp.length == 1) {
								var inner = alignTypeCost(IrQueries.follow(ap[0], symtab), IrQueries.follow(pp[0], symtab), 0);
								return inner < INF ? 1 + inner + nullPenalty : INF;
							}
							return 1 + nullPenalty;
						}
						if (isClassSubtypeOrImplements(an, pn)) {
							return 2 + nullPenalty;
						}
						INF;
					case TInterface(pn, _):
						isClassSubtypeOrImplements(an, pn) ? 2 + nullPenalty : INF;
					case _: INF;
				};
			case TInterface(an, _):
				return switch (p) {
					case TInterface(pn, _): an == pn ? nullPenalty : (isClassSubtypeOrImplements(an, pn) ? 2 + nullPenalty : INF);
					case _: INF;
				};
			case TFn(aa, _):
				return switch (p) {
					case TFn(pa, _): aa.length == pa.length ? 1 + nullPenalty : INF;
					case _: INF;
				};
			case TAnon(_, _):
				return switch (p) {
					case TAnon(_, _): 1 + nullPenalty;
					case _: INF;
				};
			case _:
				return INF;
		}
	}

	function isClassSubtypeOrImplements(subName:String, targetName:String):Bool {
		if (subName == targetName) {
			return true;
		}
		var seen:Array<String> = [];
		var stack:Array<String> = [subName];
		while (stack.length > 0) {
			var cur = stack.pop();
			if (cur == null || seen.indexOf(cur) >= 0) {
				continue;
			}
			seen.push(cur);
			var cls = symtab.findClass(cur);
			if (cls == null) {
				continue;
			}
			if (cls.superClass != null) {
				var supName = switch (IrQueries.follow(cls.superClass, symtab)) {
					case TClass(sn, _) | TInterface(sn, _): sn;
					case _: null;
				};
				if (supName != null) {
					if (supName == targetName) {
						return true;
					}
					stack.push(supName);
				}
			}
			for (iface in cls.interfaces) {
				var iName = switch (IrQueries.follow(iface, symtab)) {
					case TClass(inm, _) | TInterface(inm, _): inm;
					case _: null;
				};
				if (iName != null) {
					if (iName == targetName) {
						return true;
					}
					stack.push(iName);
				}
			}
		}
		return false;
	}

	static function isArrayClassName(n:String):Bool {
		return n == "Array" || n == "std.ReadOnlyArray" || n == "ReadOnlyArray" || n == "std.ReadOnlyArrayImpl";
	}

	function coerceCallArg(arg:IrExpr, paramTy:IrType, isMutParam:Bool = false, isClosureArg:Bool = false, isStructMutParam:Bool = false, defaultOverride:Null<String> = null, isOptVecRefParam:Bool = false, isStructRefParam:Bool = false, isEscapingRoArrayParam:Bool = false, allowHandleFieldBorrow:Bool = false):String {
		var needsMutFieldArg = (isMutParam || isStructMutParam) && !isNullType(paramTy) && !isOptionExpr(arg) && switch (stripWrap(arg).kind) {
			case EField(_, _, false): true;
			case EArray(_, _): true;
			case _: false;
		};
		var text = switch (stripWrap(arg).kind) {
			case EIf(cond, thenB, elseB) if (elseB != null && (isNullType(paramTy) || isFloatType(paramTy))):
				emitIf(cond, thenB, elseB, false, paramTy);
			case _:
				if (needsMutFieldArg) {
					var prevAssign = renderingAssignTargetReceiver;
					renderingAssignTargetReceiver = true;
					var mutText = emitExpr(arg, false);
					renderingAssignTargetReceiver = prevAssign;
					mutText;
				} else {
					emitExpr(arg, false);
				}
		};
		var pFollow = IrQueries.follow(paramTy, symtab);
		var aFollow = IrQueries.follow(arg.ty, symtab);
		if (!isNullType(paramTy) && isNullLiteral(arg)) {
			switch (pFollow) {
				case TEnum(enumFull, _):
					var enDecl = symtab.findEnum(enumFull);
					if (enDecl != null && enDecl.ctors != null) {
						var nullCtor:Null<String> = null;
						var ci = 0;
						while (ci < enDecl.ctors.length) {
							var c = enDecl.ctors[ci];
							if ((c.args == null || c.args.length == 0) && StringTools.endsWith(c.name.toLowerCase(), "null")) {
								nullCtor = c.name;
								break;
							}
							ci = ci + 1;
						}
						if (nullCtor != null) {
							var enMod = types.moduleOf(enumFull);
							if (enMod.length > 0 && enMod != imports.selfModule) {
								imports.requireType(enMod, enDecl.name);
							}
							return RustImports.declarationName(enMod, enDecl.name) + "::" + RustImports.toUpperCamelCase(nullCtor);
						}
					}
				case _:
			}
		}
		var isFnParam = switch (pFollow) {
			case TFn(_, _): true;
			case TNull(inner): switch (IrQueries.follow(inner, symtab)) { case TFn(_, _): true; case _: false; };
			case _: false;
		};
		if (isFnParam) {
			switch (stripWrap(arg).kind) {
				case EField(t, fName, false) if (receiverNeedsRcBorrow(t)):
					var tearOff = emitField(t, fName, false, isNullType(paramTy) ? innerNonNull(paramTy) : paramTy);
					return isNullType(paramTy) ? "Some(" + tearOff + ")" : tearOff;
				case EFunction(_) | EField(_, _, true):
					if (!StringTools.startsWith(text, "Rc::new(") && !StringTools.startsWith(text, "Some(Rc::new(")) {
						imports.require("std::rc::Rc");
						imports.require("std::cell::RefCell");
						var wrapped = "Rc::new(RefCell::new(" + text + "))";
						return isNullType(paramTy) ? "Some(" + wrapped + ")" : wrapped;
					}
				case _:
			}
		}
		var innerParamTy = isNullType(paramTy) ? innerNonNull(paramTy) : paramTy;
		if (isBytesType(innerParamTy) && !isNullType(paramTy)) {
			if (isOptionExpr(arg) && !StringTools.startsWith(text, "(match ") && !StringTools.startsWith(text, "match ")) {
				return "match &" + text + " { Some(__v) => __v.as_slice(), None => unreachable!() }";
			}
			if (!StringTools.startsWith(text, "&")) {
				return "&(" + text + ")";
			}
			return text;
		}
		var coercedAnon = tryCoerceAnonStruct(arg, innerParamTy, text);
		var unwrappedRetArg = switch (stripWrap(arg).kind) {
			case EReturn(rv) if (rv != null): rv;
			case _: null;
		};
		if (unwrappedRetArg != null) {
			arg = unwrappedRetArg;
			text = emitExpr(arg, false);
			coercedAnon = tryCoerceAnonStruct(arg, innerParamTy, text);
		}
		if (coercedAnon != null) {
			text = coercedAnon;
			if (isNullType(paramTy) && !isOptionExpr(arg) && !isNullLiteral(arg)) {
				return "Some(" + text + ")";
			}
			if (isStructMutParam) {
				return "&mut " + text;
			}
			return text;
		}
		switch (stripWrap(arg).kind) {
			case EArrayDecl(elements):
				var elemTy = arrayElemTypeOf(innerParamTy);
				if (elemTy != null) {
					text = emitArrayDecl(elements, elemTy);
				}
			case _:
		}
		var unwrappedOption = false;
		if (!isNullType(paramTy) && !isErrorType(paramTy) && isOptionExpr(arg) && !isNullLiteral(arg)) {
			var noneExpr = defaultOverride;
			if (noneExpr == null) {
				switch (stripWrap(arg).kind) {
					case ELocal(lv): noneExpr = lookupParamDefault(lv.id);
					case _:
				}
			}
			if (noneExpr == "None") {
				noneExpr = null;
			}
			text = "(match &" + text + " { Some(__v) => __v.clone(), None => " + (noneExpr != null ? noneExpr : "unreachable!()") + " })";
			unwrappedOption = true;
		}
		var aInnerFollow = isNullType(arg.ty) ? view.follow(innerNonNull(arg.ty)) : aFollow;
		if (isNullType(paramTy) && isOptionExpr(arg) && !isNullLiteral(arg)) {
			var pInnerFollow = view.follow(innerNonNull(paramTy));
			var isArgLocalOptParam = switch (stripWrap(arg).kind) {
				case ELocal(v): paramVarIds.indexOf(v.id) >= 0;
				case _: false;
			};
			if (isReadOnlyArrayType(pInnerFollow) && !isReadOnlyArrayType(aInnerFollow) && isArrayType(aInnerFollow)) {
				imports.requireType("std.ReadOnlyArray", "SharedSlice");
				return text + ".as_ref().map(|__s| SharedSlice::from_vec(__s.to_vec()))";
			}
			if (isReadOnlyArrayType(pInnerFollow) && isReadOnlyArrayType(aInnerFollow) && isArgLocalOptParam) {
				imports.requireType("std.ReadOnlyArray", "SharedSlice");
				return text + ".as_ref().map(|__s| SharedSlice::from_vec(__s.to_vec()))";
			}
			if (isOptVecRefParam && isArgLocalOptParam && isArrayType(pInnerFollow) && isArrayType(aInnerFollow)) {
				var isAlreadyOptVecRef = switch (stripWrap(arg).kind) {
					case ELocal(v): optVecRefParamIds.indexOf(v.id) >= 0;
					case _: false;
				};
				if (isAlreadyOptVecRef) {
					return text;
				}
				return text + ".as_deref()";
			}
			if (isArrayType(pInnerFollow) && !isReadOnlyArrayType(pInnerFollow) && (isReadOnlyArrayType(aInnerFollow) || isArgLocalOptParam) && isArrayType(aInnerFollow)) {
				if (isOptVecRefParam) {
					return text + ".as_deref()";
				}
				return text + ".as_ref().map(|__s| __s.to_vec())";
			}
		}
		if (isStringType(pFollow) && !isNullType(paramTy) && !isClosureArg) {
			var pIsValueAbs = switch (innerParamTy) {
				case TAbstract(an, _, _):
					var ad = symtab.findAbstract(an);
					ad != null && RustType.isValueTypeAbstract(ad);
				case _: false;
			};
			if (!pIsValueAbs) {
				var isArgLocalParam = !unwrappedOption && switch (stripWrap(arg).kind) {
					case ELocal(v): paramVarIds.indexOf(v.id) >= 0;
					case _: false;
				};
				var isStaticConstStr = !unwrappedOption && isStaticConstStrExpr(arg);
				if (!isArgLocalParam && !isStaticConstStr) {
					var strBorrowed = allowHandleFieldBorrow ? stripBorrowCloneWrap(text) : text;
					return allowHandleFieldBorrow && strBorrowed != text
						? strBorrowed + ".as_ustr()"
						: "(" + text + ").as_ustr()";
				}
			}
		}
		if (isNullType(paramTy) && !isOptionExpr(arg) && !isNullLiteral(arg)) {
			switch (stripWrap(arg).kind) {
				case EIf(_, _, elseB) if (elseB != null):
					return text;
				case _:
			}
			if (isStringType(innerNonNull(paramTy))) {
				var isArgLocalParam = switch (stripWrap(arg).kind) {
					case ELocal(v): paramVarIds.indexOf(v.id) >= 0;
					case _: false;
				};
				if (isArgLocalParam) {
					imports.requireType("runtime.UString", "UString");
					return "Some(UString::from(" + text + "))";
				}
			}
			var isArgSliceParam = switch (stripWrap(arg).kind) {
				case ELocal(v): paramVarIds.indexOf(v.id) >= 0 && isReadOnlyArrayType(v.ty) && !isNullType(v.ty) && escapingReadOnlyArrayParamIds.indexOf(v.id) < 0;
				case _: false;
			};
			var isArgEscapingRoParam = switch (stripWrap(arg).kind) {
				case ELocal(v): escapingReadOnlyArrayParamIds.indexOf(v.id) >= 0;
				case _: false;
			};
			if (isReadOnlyArrayType(innerNonNull(paramTy)) && isArgEscapingRoParam) {
				return "Some(" + (StringTools.endsWith(text, ".clone()") ? text : text + ".clone()") + ")";
			}
			if (isReadOnlyArrayType(innerNonNull(paramTy)) && (isArgSliceParam || isStaticConstSliceExpr(arg) || StringTools.startsWith(text, "vec![") || (isArrayType(aInnerFollow) && !isReadOnlyArrayType(aInnerFollow)))) {
				imports.requireType("std.ReadOnlyArray", "SharedSlice");
				if (isStaticConstSliceExpr(arg)) {
					return "Some(SharedSlice::from_slice(" + text + "))";
				}
				if (isArgSliceParam) {
					return "Some(SharedSlice::from_vec(" + text + ".to_vec()))";
				}
				var isArgArrLocal = switch (stripWrap(arg).kind) {
					case ELocal(v): paramVarIds.indexOf(v.id) >= 0 || lastUseMoveIds.indexOf(v.id) < 0;
					case EField(_, _, false): true;
					case _: false;
				};
				return "Some(SharedSlice::from_vec(" + (isArgArrLocal && !StringTools.endsWith(text, ".clone()") && !StringTools.startsWith(text, "vec![") ? text + ".clone()" : text) + "))";
			}
			if (isOptVecRefParam && isArrayType(aInnerFollow)) {
				var placePath = RustPlaceBorrow.nonRefCellFieldChainPath(placeBorrowHost(), arg);
				var borrowExpr = placePath != null ? placePath : (StringTools.endsWith(text, ".clone()") ? text.substr(0, text.length - 8) : text);
				return "Some(&(" + borrowExpr + "))";
			}
			var isArgLocalNonCopy = switch (stripWrap(arg).kind) {
				case ELocal(lv): !isTypeCopy(innerNonNull(paramTy)) && (paramVarIds.indexOf(lv.id) >= 0 || lastUseMoveIds.indexOf(lv.id) < 0);
				case EField(_, _, _): !isTypeCopy(innerNonNull(paramTy));
				case _: false;
			};
			if (isArgLocalNonCopy && !StringTools.endsWith(text, ".clone()")) {
				return "Some(" + text + ".clone())";
			}
			if (isFloatType(innerNonNull(paramTy)) && isIntType(aInnerFollow)) {
				switch (stripWrap(arg).kind) {
					case EConst(ICInt(iv)):
						return "Some(" + Std.string(iv) + ".0)";
					case _:
						return "Some(" + RustConversions.intToFloat(text) + ")";
				}
			}
			var optParamInner = innerNonNull(paramTy);
			switch (optParamInner) {
				case TInterface(optIfaceFull, _):
					var isResValBlock = text.indexOf("Result::Ok") >= 0 && text.indexOf("as Rc<RefCell<dyn ") < 0;
					var optSrcFollow = IrQueries.follow(aInnerFollow, symtab);
					var optSrcIsSame = switch (optSrcFollow) {
						case TInterface(sf, _): sf == optIfaceFull;
						case _: false;
					};
					if ((!optSrcIsSame || isResValBlock) && text != "()" && text != "None" && !StringTools.endsWith(text, ">>")) {
						var optIfaceDecl = symtab.findClass(optIfaceFull);
						if (optIfaceDecl != null) {
							var optIfaceMod = types.moduleOf(optIfaceFull);
							if (optIfaceMod.length > 0 && optIfaceMod != imports.selfModule) {
								imports.requireType(optIfaceMod, optIfaceDecl.name);
							}
							var optIfaceRust = RustImports.declarationName(optIfaceMod, optIfaceDecl.name);
							var optSrcRust = types.of(aInnerFollow, false);
							imports.require("std::rc::Rc");
							imports.require("std::cell::RefCell");
							if (StringTools.startsWith(optSrcRust, "Rc<RefCell<") && !isResValBlock) {
								return "Some(" + text + " as Rc<RefCell<dyn " + optIfaceRust + ">>)";
							}
							return "Some(Rc::new(RefCell::new(" + text + ")) as Rc<RefCell<dyn " + optIfaceRust + ">>)";
						}
					}
				case TAbstract(absFullName, _, _):
					var absDecl = symtab.findAbstract(absFullName);
					if (absDecl != null && RustType.isValueTypeAbstract(absDecl) && text.indexOf("let mut this") >= 0) {
						var absMod = types.moduleOf(absFullName);
						if (absMod.length > 0 && absMod != imports.selfModule) {
							imports.requireType(absMod, absDecl.name);
						}
						return "Some(" + RustImports.declarationName(absMod, absDecl.name) + "(" + text + "))";
					}
				case _:
			}
			return "Some(" + text + ")";
		}
		if (isFloatType(pFollow) && !isNullType(paramTy) && isIntType(aInnerFollow)) {
			switch (stripWrap(arg).kind) {
				case EConst(ICInt(iv)):
					return Std.string(iv) + ".0";
				case _:
					return RustConversions.intToFloat(text);
			}
		}
		if (!isNullType(paramTy) && !isClosureArg) {
			switch (innerNonNull(paramTy)) {
				case TAbstract(absFullName, _, _):
					var absDecl = symtab.findAbstract(absFullName);
					if (absDecl != null && RustType.isValueTypeAbstract(absDecl) && text.indexOf("let mut this") >= 0) {
						var absMod = types.moduleOf(absFullName);
						if (absMod.length > 0 && absMod != imports.selfModule) {
							imports.requireType(absMod, absDecl.name);
						}
						return RustImports.declarationName(absMod, absDecl.name) + "(" + text + ")";
					}
				case _:
			}
		}
		if (isArrayType(pFollow) && !isNullType(paramTy) && isArrayType(aInnerFollow)) {
			var boxedArrVar:Null<IrVar> = !unwrappedOption ? switch (stripWrap(arg).kind) {
				case ELocal(v) if (closureBoxedIds.indexOf(v.id) >= 0): v;
				case _: null;
			} : null;
			if (boxedArrVar != null) {
				return (isMutParam ? "&mut *" : "&*") + localName(boxedArrVar) + (isMutParam ? ".borrow_mut()" : ".borrow()");
			}
			var isArgLocalArrParam = !unwrappedOption && switch (stripWrap(arg).kind) {
				case ELocal(v): paramVarIds.indexOf(v.id) >= 0;
				case _: false;
			};
			if (!isArgLocalArrParam) {
				if (unwrappedOption && !isMutParam && text.indexOf("Some(__v) => __v.clone()") >= 0) {
					return "&" + StringTools.replace(text, "Some(__v) => __v.clone()", "Some(__v) => __v.to_vec()");
				}
				var arrBorrowed = (allowHandleFieldBorrow && !isMutParam) ? stripBorrowCloneWrap(text) : text;
				return (isMutParam ? "&mut " : "&") + arrBorrowed;
			}
		}
		if (isReadOnlyArrayType(pFollow) && !isNullType(paramTy) && isArrayType(aInnerFollow)) {
			var isArgLocalArrParam = !unwrappedOption && switch (stripWrap(arg).kind) {
				case ELocal(v): paramVarIds.indexOf(v.id) >= 0;
				case _: false;
			};
			if (!isArgLocalArrParam && !StringTools.startsWith(text, "&")) {
				var roBorrowed = allowHandleFieldBorrow ? stripBorrowCloneWrap(text) : text;
				return "&" + roBorrowed;
			}
		}
		if (isReadOnlyArrayType(pFollow) && isStaticConstSliceExpr(arg)) {
			imports.requireType("std.ReadOnlyArray", "SharedSlice");
			return "SharedSlice::from_slice(" + text + ")";
		}
		if (isStructMutParam && !isNullType(paramTy)) {
			var alreadyMutRefParam = closureDepth == 0 && currentFunctionIsStatic && switch (stripWrap(arg).kind) {
				case ELocal(v): paramVarIds.indexOf(v.id) >= 0;
				case _: false;
			};
			if (!alreadyMutRefParam && !StringTools.startsWith(text, "&mut ")) {
				return "&mut " + text;
			}
			return text;
		}
		if (text == "self" && !currentFunctionIsStatic && !isNullType(paramTy) && !isTypeCopy(pFollow) && !isMutParam && !isStructMutParam) {
			return "self.clone()";
		}
		var isLocalArg = switch (stripWrap(arg).kind) {
			case ELocal(lv): lastUseMoveIds.indexOf(lv.id) < 0;
			case _: false;
		};
		if (isLocalArg && !isTypeCopy(pFollow) && !isStringType(pFollow) && !isArrayType(pFollow)) {
			if (isStructRefParam || isEscapingRoArrayParam) {
				return isEscapingRoArrayParam ? (StringTools.endsWith(text, ".clone()") ? text : text + ".clone()") : text;
			}
			return text + ".clone()";
		}
		var isRcClassParam = switch (pFollow) {
			case TClass(fullName, _):
				fullName != "String" && fullName != "std.UString" && fullName != "Array" && fullName != "std.ReadOnlyArray" && fullName != "ReadOnlyArray" && symtab.findClass(fullName) != null;
			case _: false;
		};
		if (isRcClassParam) {
			if (isLocalArg || text == "this") {
				return text + ".clone()";
			}
		}
		return text;
	}

	public function tryCoerceAnonStruct(arg:IrExpr, innerTargetTy:IrType, rawText:String, borrowVec:Bool = true):Null<String> {
		var node = stripWrap(arg);
		var tgtFields = anonFieldsOf(innerTargetTy);
		if (tgtFields == null || tgtFields.length == 0) {
			var isAlreadyArrayDecl = switch (node.kind) {
				case EArrayDecl(_): true;
				case _: false;
			};
			if (isAlreadyArrayDecl) {
				return null;
			}
			var tgtElemTy = arrayElemTypeOf(innerTargetTy);
			var srcElemTy = arrayElemTypeOf(isNullType(arg.ty) ? innerNonNull(arg.ty) : arg.ty);
			if (tgtElemTy != null && srcElemTy != null) {
				var tgtElemFields = anonFieldsOf(tgtElemTy);
				var srcElemFields = anonFieldsOf(srcElemTy);
				if (tgtElemFields != null && tgtElemFields.length > 0 && srcElemFields != null) {
					var tgtElemName = types.of(tgtElemTy);
					var srcElemName = types.of(srcElemTy);
					if (tgtElemName.length > 0 && tgtElemName != srcElemName) {
						var allElemPresent = true;
						for (tf in tgtElemFields) {
							var foundElemField = false;
							for (sf in srcElemFields) {
								if (sf.name == tf.name) {
									foundElemField = true;
									break;
								}
							}
							if (!foundElemField) {
								allElemPresent = false;
								break;
							}
						}
						if (allElemPresent) {
							var elemProjParts:Array<String> = [];
							for (tf in tgtElemFields) {
								var fSnake = RustImports.toSnakeCase(tf.name);
								var fExpr = "__o." + fSnake + (isTypeCopy(tf.ty) ? "" : ".clone()");
								elemProjParts.push(fSnake + ": " + fExpr);
							}
							var srcVecExpr = isOptionExpr(arg) && !isNullLiteral(arg) ? "(match &" + rawText + " { Some(__v) => __v.as_slice(), None => unreachable!() })" : "(" + rawText + ")";
							var collected = srcVecExpr + ".iter().map(|__o| " + tgtElemName + " { " + elemProjParts.join(", ") + " }).collect::<Vec<_>>()";
							return borrowVec ? "&" + collected : collected;
						}
					}
				}
			}
			return null;
		}
		var tgtName = types.of(innerTargetTy);
		if (tgtName.length == 0) {
			return null;
		}
		switch (node.kind) {
			case EObjectDecl(typeId, fields):
				var srcName = types.of(node.ty);
				if (tgtName != srcName) {
					return emitObjectDecl(typeId, fields, innerTargetTy);
				}
			case _:
		}
		var srcAnon = anonFieldsOf(isNullType(arg.ty) ? innerNonNull(arg.ty) : arg.ty);
		if (srcAnon != null) {
			var srcTyName = types.of(isNullType(arg.ty) ? innerNonNull(arg.ty) : arg.ty);
			if (tgtName != srcTyName) {
				var allPresent = true;
				for (tf in tgtFields) {
					var foundField = false;
					for (sf in srcAnon) {
						if (sf.name == tf.name) {
							foundField = true;
							break;
						}
					}
					if (!foundField) {
						allPresent = false;
						break;
					}
				}
				if (allPresent) {
					var projParts:Array<String> = [];
					for (tf in tgtFields) {
						var fSnake = RustImports.toSnakeCase(tf.name);
						var fExpr = "__o." + fSnake + (isTypeCopy(tf.ty) ? "" : ".clone()");
						projParts.push(fSnake + ": " + fExpr);
					}
					return "{ let __o = " + rawText + "; " + tgtName + " { " + projParts.join(", ") + " } }";
				}
			}
		}
		return null;
	}

	function innerNonNull(t:IrType):IrType {
		var cur = t;
		var guard = 0;
		while (guard < 8) {
			guard = guard + 1;
			switch (cur) {
				case TNull(inner): cur = inner;
				case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1): cur = params[0];
				case _: return cur;
			}
		}
		return cur;
	}

	function isStaticConstStringExpr(e:IrExpr):Bool {
		return switch (stripWrap(e).kind) {
			case EField(target, fieldName, true):
				switch (stripWrap(target).kind) {
					case ETypeExpr(fullName):
						var cls = symtab.findClass(fullName);
						if (cls != null) {
							var sf = findStaticField(cls, fieldName);
							sf != null && isConstVarField(sf) && sf.init != null && isStringType(sf.ty);
						} else {
							false;
						}
					case _: false;
				}
			case _: false;
		};
	}

	function isStaticConstSliceExpr(e:IrExpr):Bool {
		return switch (stripWrap(e).kind) {
			case EField(target, fieldName, true):
				switch (stripWrap(target).kind) {
					case ETypeExpr(fullName):
						var cls = symtab.findClass(fullName);
						if (cls != null) {
							var sf = findStaticField(cls, fieldName);
							sf != null && isConstVarField(sf) && isReadOnlyArrayType(sf.ty);
						} else {
							false;
						}
					case _: false;
				}
			case _: false;
		};
	}

	function emitCallArgs(args:Array<IrExpr>):Array<String> {
		var out:Array<String> = [];
		for (a in args) {
			out.push(emitExpr(a, false));
		}
		return out;
	}

	function tryLowerTestCall(methodName:String, args:Array<IrExpr>):Null<String> {
		if (methodName == "fail" && args.length >= 1) {
			var msg = emitExpr(args[0], false);
			if (isOptionExpr(args[0])) {
				msg = "match &" + msg + " { Some(__m) => __m.to_utf8_lossy(), None => String::from(\"Assertion failed.\") }";
			}
			return "panic!(\"{}\", " + msg + ")";
		}
		if ((methodName == "ok" || methodName == "isTrue") && args.length >= 1) {
			var condText = emitCondition(args[0]);
			var msgExpr = if (args.length >= 2) {
				var m = emitExpr(args[1], false);
				isOptionExpr(args[1]) ? "match &" + m + " { Some(__m) => __m.to_utf8_lossy(), None => String::from(\"Assertion failed.\") }" : m + ".to_utf8_lossy()";
			} else {
				"String::from(\"Assertion failed.\")";
			};
			return "{ if !(" + condText + ") { panic!(\"{}\", " + msgExpr + "); } }";
		}
		if (methodName == "equals" && args.length >= 2) {
			var expOpt = isOptionExpr(args[0]);
			var actOpt = isOptionExpr(args[1]);
			var expText = emitExpr(args[0], false);
			var actText = emitExpr(args[1], false);
			var expIsNum = isFloatType(args[0].ty) || isIntType(args[0].ty);
			var actIsNum = isFloatType(args[1].ty) || isIntType(args[1].ty);
			var expIsFloat = isFloatType(args[0].ty) || (expOpt && isFloatType(innerNonNull(args[0].ty)));
			var actIsFloat = isFloatType(args[1].ty) || (actOpt && isFloatType(innerNonNull(args[1].ty)));
			var msgExpr = if (args.length >= 3) {
				var m = emitExpr(args[2], false);
				isOptionExpr(args[2]) ? "match &" + m + " { Some(__m) => __m.to_utf8_lossy(), None => String::from(\"Assertion failed.\") }" : m + ".to_utf8_lossy()";
			} else {
				"String::from(\"expected equal values\")";
			};
			if (expText == "vec![]" && !actOpt) {
				return "{ let __act = " + actText + "; if !__act.is_empty() { panic!(\"{}\", " + msgExpr + "); } }";
			}
			if (actText == "vec![]" && !expOpt) {
				return "{ let __exp = " + expText + "; if !__exp.is_empty() { panic!(\"{}\", " + msgExpr + "); } }";
			}
			if (expIsNum && actIsNum && (expIsFloat || actIsFloat)) {
				expText = "(" + expText + ") as f64";
				actText = "(" + actText + ") as f64";
			} else if (!expOpt && !actOpt && isStringType(args[0].ty) && !isStringType(args[1].ty)) {
				var actAbs = switch (IrQueries.follow(stripWrap(args[1]).ty, symtab)) {
					case TAbstract(fn, _, _): symtab.findAbstract(fn);
					default: null;
				};
				if (actAbs != null && RustType.isValueTypeAbstract(actAbs) && isStringType(actAbs.underlying)) {
					expText = "(" + expText + ").clone()";
					actText = "(" + actText + ").0.clone()";
				} else {
					expText = "(" + expText + ").clone()";
					actText = "(" + actText + ").clone()";
				}
			} else if (!expOpt && !actOpt && isStringType(args[1].ty) && !isStringType(args[0].ty)) {
				var expAbs = switch (IrQueries.follow(stripWrap(args[0]).ty, symtab)) {
					case TAbstract(fn, _, _): symtab.findAbstract(fn);
					default: null;
				};
				if (expAbs != null && RustType.isValueTypeAbstract(expAbs) && isStringType(expAbs.underlying)) {
					expText = "(" + expText + ").0.clone()";
					actText = "(" + actText + ").clone()";
				} else {
					expText = "(" + expText + ").clone()";
					actText = "(" + actText + ").clone()";
				}
			} else if (!expOpt && !actOpt && isStringType(args[0].ty) && isStringType(args[1].ty) && (isUnwrappedStringAbstractBlock(args[0]) || isUnwrappedStringAbstractBlock(args[1]))) {
				expText = isUnwrappedStringAbstractBlock(args[0]) ? "(" + expText + ").0.clone()" : "(" + expText + ").clone()";
				actText = isUnwrappedStringAbstractBlock(args[1]) ? "(" + actText + ").0.clone()" : "(" + actText + ").clone()";
			} else if (expOpt && !actOpt) {
				if (expIsFloat && isIntType(args[1].ty)) {
					actText = "Some((" + actText + ") as f64)";
				} else if (isFloatType(args[1].ty) && isIntType(innerNonNull(args[0].ty))) {
					expText = "(" + expText + ").map(|__v| __v as f64)";
					actText = "Some(" + actText + ")";
				} else {
					actText = "Some((" + actText + ").clone())";
				}
			} else if (actOpt && !expOpt) {
				if (actIsFloat && isIntType(args[0].ty)) {
					expText = "Some((" + expText + ") as f64)";
				} else if (isFloatType(args[0].ty) && isIntType(innerNonNull(args[1].ty))) {
					actText = "(" + actText + ").map(|__v| __v as f64)";
					expText = "Some(" + expText + ")";
				} else {
					expText = "Some((" + expText + ").clone())";
				}
			} else if (expOpt && actOpt && expIsFloat && actIsFloat) {
				return "{ let __exp = (" + expText + ").clone(); let __act = (" + actText + ").clone(); let __eq = match (&__exp, &__act) { (Some(__a), Some(__b)) => { let __af = (*__a) as f64; let __bf = (*__b) as f64; (__af.is_nan() && __bf.is_nan()) || __af == __bf }, (None, None) => true, _ => false }; if !__eq { panic!(\"{}\", " + msgExpr + "); } }";
			} else {
				expText = "(" + expText + ").clone()";
				actText = "(" + actText + ").clone()";
			}
			return "{ let __exp = " + expText + "; let __act = " + actText + "; if __exp != __act { panic!(\"{}\", " + msgExpr + "); } }";
		}
		if (methodName == "equalsFloat" && args.length >= 2) {
			var expText = emitExpr(args[0], false);
			var actText = emitExpr(args[1], false);
			var tolText = args.length >= 3 ? emitExpr(args[2], false) : "0.0";
			if (isOptionExpr(args[0])) {
				expText = "match &" + expText + " { Some(__v) => *__v, None => f64::NAN }";
			}
			if (isOptionExpr(args[1])) {
				actText = "match &" + actText + " { Some(__v) => *__v, None => f64::NAN }";
			}
			var msgExpr = if (args.length >= 4) {
				var m = emitExpr(args[3], false);
				isOptionExpr(args[3]) ? "match &" + m + " { Some(__m) => __m.to_utf8_lossy(), None => String::from(\"Float assertion failed.\") }" : m + ".to_utf8_lossy()";
			} else {
				"format!(\"expected {} to equal {} (tol {})\", __exp, __act, __tol)";
			};
			return "{ let __exp = (" + expText + ") as f64; let __act = (" + actText + ") as f64; let __tol = (" + tolText + ") as f64; let __ok = if __exp.is_nan() && __act.is_nan() { true } else if __exp.is_infinite() || __act.is_infinite() { __exp == __act } else { (__exp - __act).abs() <= __tol }; if !__ok { panic!(\"{}\", " + msgExpr + "); } }";
		}
		if (methodName == "expectErr" && args.length >= 1) {
			var resText = emitExpr(args[0], false);
			var msgExpr = if (args.length >= 2) {
				var m = emitExpr(args[1], false);
				isOptionExpr(args[1]) ? "match &" + m + " { Some(__m) => if __m.len() > 0 { __m.to_utf8_lossy() } else { String::from(\"expected Err, got Ok\") }, None => String::from(\"expected Err, got Ok\") }" : "{ let __m = (" + m + ").to_utf8_lossy(); if __m.is_empty() { String::from(\"expected Err, got Ok\") } else { __m } }";
			} else {
				"String::from(\"expected Err, got Ok\")";
			};
			return "{ match " + resText + " { Result::Err(__e) => Some(__e), Result::Ok(_) => { panic!(\"{}\", " + msgExpr + "); None } } }";
		}
		return null;
	}

	function tryLowerStaticCall(fullName:String, methodName:String, args:Array<IrExpr>, retTy:IrType):Null<String> {
		// std.Test / Test / std.Assert lowerings
		if (fullName == "std.Test" || fullName == "Test" || fullName == "std.Assert") {
			var testLowered = tryLowerTestCall(methodName, args);
			if (testLowered != null) {
				return testLowered;
			}
		}
		// std.Result / Result constructors
		if (fullName == "std.Result" || fullName == "Result") {
			if (methodName == "Ok" && args.length == 1) {
				var okTy = switch (IrQueries.follow(retTy, symtab)) {
					case TEnum(fn, params) if (RustType.isStdResultEnum(fn) && params.length == 2): params[0];
					case _: null;
				};
				var okVal = okTy != null ? coerceExpr(args[0], okTy) : emitExpr(args[0], false);
				if (okTy == null && isOptionExpr(args[0])) {
					okVal = "match " + okVal + " { Some(__v) => __v, None => unreachable!() }";
				}
				if (okVal.indexOf(".borrow()") >= 0) {
					return "{ let __ok = " + okVal + "; Ok(__ok) }";
				}
				return "Ok(" + okVal + ")";
			}
			if (methodName == "Err" && args.length == 1) {
				var errVal = emitExpr(args[0], false);
				var expectErrOpt = switch (IrQueries.follow(retTy, symtab)) {
					case TEnum(fn, params) if (RustType.isStdResultEnum(fn) && params.length == 2): isNullType(params[1]);
					case _: true;
				};
				if (isOptionExpr(args[0]) && !expectErrOpt) {
					errVal = "match " + errVal + " { Some(__v) => __v, None => unreachable!() }";
				}
				return "Err(" + errVal + ")";
			}
		}
		// Math lowerings
		if (fullName == "Math") {
			return lowerMathCall(methodName, args, retTy);
		}
		// StringTools lowerings
		if (fullName == "StringTools") {
			return lowerStringToolsCall(methodName, args);
		}
		// Std lowerings
		if (fullName == "Std" || fullName == "std.Std") {
			return lowerStdCall(methodName, args);
		}
		// Type lowerings
		if ((fullName == "Type" || fullName == "std.Type") && methodName == "enumConstructor" && args.length == 1) {
			imports.requireType("runtime.UString", "UString");
			var enumValText = emitExpr(args[0], false);
			return "UString::from(format!(\"{:?}\", " + enumValText + ").split('(').next().unwrap_or(\"\"))";
		}
		if ((fullName == "Type" || fullName == "std.Type") && methodName == "allEnums" && args.length == 1) {
			var enumExpr = stripWrap(args[0]);
			var enumFull:Null<String> = switch (enumExpr.kind) {
				case ETypeExpr(fn): fn;
				default:
					switch (IrQueries.follow(enumExpr.ty, symtab)) {
						case TEnum(fn, _): fn;
						default: null;
					}
			};
			if (enumFull != null) {
				var enDecl = symtab.findEnum(enumFull);
				if (enDecl != null) {
					var enMod = types.moduleOf(enumFull);
					if (enMod.length > 0 && enMod != imports.selfModule) {
						imports.requireType(enMod, enDecl.name);
					}
					var enPath = RustImports.declarationName(enMod, enDecl.name);
					return enPath + "::all_variants().to_vec()";
				}
			}
		}
		if ((fullName == "Type" || fullName == "std.Type") && methodName == "createEnum" && args.length >= 2) {
			var ceEnumExpr = stripWrap(args[0]);
			var ceEnumFull:Null<String> = switch (ceEnumExpr.kind) {
				case ETypeExpr(fn): fn;
				default:
					switch (IrQueries.follow(ceEnumExpr.ty, symtab)) {
						case TEnum(fn, _): fn;
						default: null;
					}
			};
			if (ceEnumFull != null) {
				var ceDecl = symtab.findEnum(ceEnumFull);
				if (ceDecl != null && ceDecl.ctors != null) {
					var ceMod = types.moduleOf(ceEnumFull);
					if (ceMod.length > 0 && ceMod != imports.selfModule) {
						imports.requireType(ceMod, ceDecl.name);
					}
					var cePath = RustImports.declarationName(ceMod, ceDecl.name);
					var ceNameText = emitExpr(args[1], false);
					var ceArms:Array<String> = [];
					var ci = 0;
					while (ci < ceDecl.ctors.length) {
						var c = ceDecl.ctors[ci];
						if (c.args == null || c.args.length == 0) {
							ceArms.push("\"" + c.name + "\" => " + cePath + "::" + RustImports.toUpperCamelCase(c.name));
						}
						ci = ci + 1;
					}
					if (ceArms.length > 0) {
						ceArms.push("_ => unreachable!()");
						return "match format!(\"{}\", " + ceNameText + ").as_str() { " + ceArms.join(", ") + " }";
					}
				}
			}
		}
		// haxe.Int64 lowerings
		if (fullName == "haxe.Int64" || fullName == "Int64") {
			return lowerInt64Call(methodName, args);
		}
		// haxe.io.Bytes lowerings
		if (fullName == "haxe.io.Bytes" || fullName == "Bytes") {
			return lowerBytesStaticCall(methodName, args);
		}
		// haxe.crypto.Sha256 lowerings
		if (fullName == "haxe.crypto.Sha256" || fullName == "Sha256") {
			if (methodName == "make" && args.length == 1) {
				imports.markShimUsed("haxe.crypto.Sha256");
				imports.require("crate::runtime::sha256::Sha256");
				var bArg = emitExpr(args[0], false);
				if (isNullType(args[0].ty)) {
					bArg = "match &" + bArg + " { Some(__v) => __v.as_slice(), None => unreachable!() }";
				} else if (!StringTools.startsWith(bArg, "&")) {
					bArg = "&" + bArg;
				}
				return "Sha256::make(" + bArg + ")";
			}
			return null;
		}
		// std.Fs lowerings
		if (fullName == "std.Fs" || fullName == "Fs") {
			imports.markShimUsed("std.Fs");
			imports.requireType("runtime.fs", "Fs");
			var p = args.length > 0 ? emitStrRefArg(args[0]) : "UString::from(\"\").as_ustr()";
			var p2 = args.length > 1 ? emitStrRefArg(args[1]) : "UString::from(\"\").as_ustr()";
			return switch (methodName) {
				case "exists": "Fs::exists(" + p + ")";
				case "isDirectory": "Fs::is_directory(" + p + ")";
				case "readText": RustType.isStdResultType(retTy, symtab) ? "Fs::read_text(" + p + ")" : "Fs::read_text(" + p + ").unwrap_or_default()";
				case "writeText": RustType.isStdResultType(retTy, symtab) ? "Fs::write_text(" + p + ", " + p2 + ")" : "let _ = Fs::write_text(" + p + ", " + p2 + ")";
				case "appendText": RustType.isStdResultType(retTy, symtab) ? "Fs::append_text(" + p + ", " + p2 + ")" : "let _ = Fs::append_text(" + p + ", " + p2 + ")";
				case "makeDirs" | "createDirectory": RustType.isStdResultType(retTy, symtab) ? "Fs::make_dirs(" + p + ")" : "let _ = Fs::make_dirs(" + p + ")";
				case "readDir": RustType.isStdResultType(retTy, symtab) ? "Fs::read_dir(" + p + ")" : "Fs::read_dir(" + p + ").unwrap_or_default()";
				case "deleteFile": RustType.isStdResultType(retTy, symtab) ? "Fs::delete_file(" + p + ")" : "let _ = Fs::delete_file(" + p + ")";
				case "deleteTree": RustType.isStdResultType(retTy, symtab) ? "Fs::delete_tree(" + p + ")" : "let _ = Fs::delete_tree(" + p + ")";
				case "rename": RustType.isStdResultType(retTy, symtab) ? "Fs::rename(" + p + ", " + p2 + ")" : "let _ = Fs::rename(" + p + ", " + p2 + ")";
				case _: null;
			};
		}
		// std.Console lowerings
		if (fullName == "std.Console") {
			imports.markShimUsed("std.Console");
			if (methodName == "log" || methodName == "println") {
				var a = args.length > 0 ? emitExpr(args[0], false) : "String::new()";
				return "println!(\"{}\", " + a + ")";
			}
			if (methodName == "error" || methodName == "eprintln") {
				var a = args.length > 0 ? emitExpr(args[0], false) : "String::new()";
				return "eprintln!(\"{}\", " + a + ")";
			}
		}
		// std.Functional
		if (fullName == "std.Functional") {
			imports.markShimUsed("std.Functional");
		}
		// haxe.io.FPHelper
		if (fullName == "haxe.io.FPHelper") {
			imports.markShimUsed("haxe.io.FPHelper");
			imports.requireType("runtime.FPHelper", "FPHelper");
			if (methodName == "doubleToI64" && args.length == 1) {
				return "FPHelper::double_to_i64(" + emitExpr(args[0], false) + ")";
			}
			if (methodName == "i64ToDouble" && args.length == 2) {
				return "FPHelper::i64_to_double((" + emitNonOptionOperand(args[0]) + ") as u32, (" + emitNonOptionOperand(args[1]) + ") as u32)";
			}
		}
		// std.UString / std.UStringRT free functions in crate::runtime::u_string
		if ((fullName == "std.UString" || fullName == "UString" || fullName == "std.UStringRT" || fullName == "UStringRT") && methodName == "fromCodePoint" && args.length == 1) {
			return "Ok(UString::u_string_from_code_point(" + emitExpr(args[0], false) + "))";
		}
		if ((fullName == "std.UString" || fullName == "UString" || fullName == "std.UStringRT" || fullName == "UStringRT") && (methodName == "slice" || methodName == "at" || methodName == "count")) {
			var uArgs = emitCallArgs(args);
			if (args.length > 0) {
				uArgs[0] = emitStrRefArg(args[0]);
			}
			if (methodName == "at" && args.length >= 2 && isIntType(args[1].ty)) {
				uArgs[1] = "u32::try_from(" + uArgs[1] + ").unwrap_or(0)";
			}
			var uCall = "crate::runtime::u_string::" + methodName + "(" + uArgs.join(", ") + ")";
			return methodName == "count" ? "(" + uCall + " as i32)" : uCall;
		}
		// String.fromCharCode
		if (fullName == "String" && methodName == "fromCharCode" && args.length == 1) {
			imports.requireType("runtime.UString", "UString");
			var codeArg = emitExpr(args[0], false);
			if (isNullType(args[0].ty)) {
				codeArg = "match " + codeArg + " { Some(__c) => __c, None => 0 }";
			}
			return "{ let __c = (" + codeArg + ") as u32; if __c <= 0xFFFF { UString::from_slice_units(&[__c as u16]) } else if __c <= 0x10FFFF { let __u = __c - 0x10000; UString::from_slice_units(&[(0xD800 + (__u >> 10)) as u16, (0xDC00 + (__u & 0x3FF)) as u16]) } else { UString::from_slice_units(&[]) } }";
		}
		return null;
	}

	function lowerStringToolsCall(methodName:String, args:Array<IrExpr>):Null<String> {
		imports.requireType("runtime.UString", "UString");
		var a = args.length >= 1 ? emitNonOptionOperand(args[0]) : "";
		var b = args.length >= 2 ? emitNonOptionOperand(args[1]) : "";
		var c = args.length >= 3 ? emitNonOptionOperand(args[2]) : "";
		return switch (methodName) {
			case "startsWith" if (args.length == 2):
				a + ".to_utf8_lossy().starts_with(" + b + ".to_utf8_lossy().as_str())";
			case "endsWith" if (args.length == 2):
				a + ".to_utf8_lossy().ends_with(" + b + ".to_utf8_lossy().as_str())";
			case "contains" if (args.length == 2):
				a + ".to_utf8_lossy().contains(" + b + ".to_utf8_lossy().as_str())";
			case "trim" if (args.length == 1):
				"UString::from(" + a + ".to_utf8_lossy().trim())";
			case "ltrim" if (args.length == 1):
				"UString::from(" + a + ".to_utf8_lossy().trim_start())";
			case "rtrim" if (args.length == 1):
				"UString::from(" + a + ".to_utf8_lossy().trim_end())";
			case "replace" if (args.length == 3):
				"UString::from(" + a + ".to_utf8_lossy().replace(" + b + ".to_utf8_lossy().as_str(), " + c + ".to_utf8_lossy().as_str()).as_str())";
			case "hex" if (args.length == 1):
				var hexVal = (isOptionExpr(args[0]) && !StringTools.startsWith(a, "match ") && !StringTools.startsWith(a, "(match ")) ? "match " + a + " { Some(__v) => __v, None => 0 }" : a;
				"UString::from(format!(\"{:X}\", " + hexVal + ").as_str())";
			case "hex" if (args.length == 2):
				var hexVal = (isOptionExpr(args[0]) && !StringTools.startsWith(a, "match ") && !StringTools.startsWith(a, "(match ")) ? "match " + a + " { Some(__v) => __v, None => 0 }" : a;
				"UString::from(format!(\"{:0>w$X}\", " + hexVal + ", w = usize::try_from(" + b + ").unwrap_or(0)).as_str())";
			case "lpad" if (args.length == 3):
				"{ let mut __s = " + a + ".to_utf8_lossy(); let __p = " + b + ".to_utf8_lossy(); let __n = usize::try_from(" + c + ").unwrap_or(0); while __s.len() < __n && !__p.is_empty() { __s = format!(\"{}{}\", __p, __s); } UString::from(__s.as_str()) }";
			case "rpad" if (args.length == 3):
				"{ let mut __s = " + a + ".to_utf8_lossy(); let __p = " + b + ".to_utf8_lossy(); let __n = usize::try_from(" + c + ").unwrap_or(0); while __s.len() < __n && !__p.is_empty() { __s.push_str(&__p); } UString::from(__s.as_str()) }";
			case "isSpace" if (args.length == 2):
				"matches!(" + a + ".as_slice().get(usize::try_from(" + b + ").unwrap_or(usize::MAX)).copied(), Some(9..=13 | 32))";
			case _:
				null;
		};
	}

	function lowerMathCall(methodName:String, args:Array<IrExpr>, retTy:Null<IrType> = null):Null<String> {
		if (args.length == 1) {
			var a = emitExpr(args[0], false);
			var af = isIntType(args[0].ty) ? "(" + a + " as f64)" : "(" + a + ")";
			return switch (methodName) {
				case "abs": "(" + a + ").abs()";
				case "floor": "(" + RustConversions.floatToI32(af + ".floor()") + ")";
				case "ceil": "(" + RustConversions.floatToI32(af + ".ceil()") + ")";
				case "round": "(" + RustConversions.floatToI32(af + ".round()") + ")";
				case "sqrt": af + ".sqrt()";
				case "sin": af + ".sin()";
				case "cos": af + ".cos()";
				case "tan": af + ".tan()";
				case "asin": af + ".asin()";
				case "acos": af + ".acos()";
				case "atan": af + ".atan()";
				case "exp": af + ".exp()";
				case "log": af + ".ln()";
				case "isNaN": isNullType(args[0].ty) ? (af + ".map_or(false, |v| v.is_nan())") : (af + ".is_nan()");
				case "isFinite": isNullType(args[0].ty) ? (af + ".map_or(false, |v| v.is_finite())") : (af + ".is_finite()");
				case _: null;
			};
		}
		if (args.length == 2) {
			var a = emitExpr(args[0], false);
			var b = emitExpr(args[1], false);
			if (isNullType(args[0].ty) && isOptionExpr(args[0]) && !StringTools.startsWith(a, "match &") && !StringTools.startsWith(a, "(match &")) {
				a = "(match &(" + a + ") { Some(__v) => __v.clone(), None => unreachable!() })";
			}
			if (isNullType(args[1].ty) && isOptionExpr(args[1]) && !StringTools.startsWith(b, "match &") && !StringTools.startsWith(b, "(match &")) {
				b = "(match &(" + b + ") { Some(__v) => __v.clone(), None => unreachable!() })";
			}
			var aTy = isNullType(args[0].ty) ? innerNonNull(args[0].ty) : args[0].ty;
			var bTy = isNullType(args[1].ty) ? innerNonNull(args[1].ty) : args[1].ty;
			var eitherFloat = isFloatType(aTy) || isFloatType(bTy) || (retTy != null && isFloatType(retTy));
			var aF = (eitherFloat && isIntType(aTy)) ? "(" + a + ") as f64" : a;
			var bF = (eitherFloat && isIntType(bTy)) ? "(" + b + ") as f64" : b;
			return switch (methodName) {
				case "min": eitherFloat ? "{ let __a: f64 = " + aF + "; let __b: f64 = " + bF + "; if __a.is_nan() || __b.is_nan() { f64::NAN } else { f64::min(__a, __b) } }" : "(" + aF + ").min(" + bF + ")";
				case "max": eitherFloat ? "{ let __a: f64 = " + aF + "; let __b: f64 = " + bF + "; if __a.is_nan() || __b.is_nan() { f64::NAN } else { f64::max(__a, __b) } }" : "(" + aF + ").max(" + bF + ")";
				case "pow": "(" + (isIntType(aTy) ? "(" + a + ") as f64" : a) + ").powf(" + (isIntType(bTy) ? "(" + b + ") as f64" : b) + ")";
				case "atan2": "(" + (isIntType(aTy) ? "(" + a + ") as f64" : a) + ").atan2(" + (isIntType(bTy) ? "(" + b + ") as f64" : b) + ")";
				case _: null;
			};
		}
		return null;
	}

	function formatValueForString(exprText:String, ty:IrType, depth:Int = 0):String {
		if (depth > 4) {
			return "String::new()";
		}
		if (isNullType(ty)) {
			var innerFmt = formatValueForString("__ov", innerNonNull(ty), depth + 1);
			return "match &(" + exprText + ") { Some(__ov) => " + innerFmt + ", None => \"null\".to_string() }";
		}
		var inner = ty;
		var follow = IrQueries.follow(inner, symtab);
		if (isFloatType(follow)) {
			return "{ let __fv = " + exprText + "; if __fv.is_nan() { \"NaN\".to_string() } else if __fv.is_infinite() { if __fv.is_sign_negative() { \"-Infinity\".to_string() } else { \"Infinity\".to_string() } } else { format!(\"{}\", __fv) } }";
		}
		var elemTy = arrayElemTypeOf(inner);
		if (elemTy != null) {
			var elemFmt = formatValueForString("__x", elemTy, depth + 1);
			return "format!(\"[{}]\", (" + exprText + ").iter().map(|__x| " + elemFmt + ").collect::<Vec<_>>().join(\", \"))";
		}
		switch (follow) {
			case TAbstract(fn, params, _):
				if ((fn == "std.SortedMap" || fn == "SortedMap" || fn == "SortedMapTable") && params.length == 2) {
					var tblVar = depth == 0 ? "__tbl" : "__tbl_" + depth;
					var idxVar = depth == 0 ? "__i" : "__i_" + depth;
					var partsVar = depth == 0 ? "__parts" : "__parts_" + depth;
					var kFmt = formatValueForString(tblVar + ".key_at(" + idxVar + ")", params[0], depth + 1);
					var vFmt = formatValueForString(tblVar + ".value_at(" + idxVar + ")", params[1], depth + 1);
					return "{ let " + tblVar + " = " + exprText + "; let mut " + partsVar + ": Vec<String> = Vec::new(); for " + idxVar + " in 0.." + tblVar + ".size() { " + partsVar + ".push(format!(\"{}={}\", " + kFmt + ", " + vFmt + ")); } format!(\"{{{}}}\", " + partsVar + ".join(\", \")) }";
				}
				if ((fn == "std.SortedSet" || fn == "SortedSet" || fn == "SortedSetTable") && params.length == 1) {
					var tblVar = depth == 0 ? "__tbl" : "__tbl_" + depth;
					var idxVar = depth == 0 ? "__i" : "__i_" + depth;
					var partsVar = depth == 0 ? "__parts" : "__parts_" + depth;
					var kFmt = formatValueForString(tblVar + ".at(" + idxVar + ")", params[0], depth + 1);
					return "{ let " + tblVar + " = " + exprText + "; let mut " + partsVar + ": Vec<String> = Vec::new(); for " + idxVar + " in 0.." + tblVar + ".size() { " + partsVar + ".push(" + kFmt + "); } format!(\"[{}]\", " + partsVar + ".join(\", \")) }";
				}
				if (fn == "std.HashMap" || fn == "HashMap" || fn == "haxe.ds.Map" || fn == "Map" || fn == "std.Map"
					|| fn == "haxe.ds.StringMap" || fn == "haxe.ds.IntMap" || fn == "haxe.ds.ObjectMap" || fn == "haxe.ds.EnumValueMap") {
					return "format!(\"{:?}\", " + exprText + ")";
				}
			case TClass(fn, params):
				if ((fn == "std.SortedMap" || fn == "SortedMap" || fn == "SortedMapTable") && params.length == 2) {
					var tblVar = depth == 0 ? "__tbl" : "__tbl_" + depth;
					var idxVar = depth == 0 ? "__i" : "__i_" + depth;
					var partsVar = depth == 0 ? "__parts" : "__parts_" + depth;
					var kFmt = formatValueForString(tblVar + ".key_at(" + idxVar + ")", params[0], depth + 1);
					var vFmt = formatValueForString(tblVar + ".value_at(" + idxVar + ")", params[1], depth + 1);
					return "{ let " + tblVar + " = " + exprText + "; let mut " + partsVar + ": Vec<String> = Vec::new(); for " + idxVar + " in 0.." + tblVar + ".size() { " + partsVar + ".push(format!(\"{}={}\", " + kFmt + ", " + vFmt + ")); } format!(\"{{{}}}\", " + partsVar + ".join(\", \")) }";
				}
				if ((fn == "std.SortedSet" || fn == "SortedSet" || fn == "SortedSetTable") && params.length == 1) {
					var tblVar = depth == 0 ? "__tbl" : "__tbl_" + depth;
					var idxVar = depth == 0 ? "__i" : "__i_" + depth;
					var partsVar = depth == 0 ? "__parts" : "__parts_" + depth;
					var kFmt = formatValueForString(tblVar + ".at(" + idxVar + ")", params[0], depth + 1);
					return "{ let " + tblVar + " = " + exprText + "; let mut " + partsVar + ": Vec<String> = Vec::new(); for " + idxVar + " in 0.." + tblVar + ".size() { " + partsVar + ".push(" + kFmt + "); } format!(\"[{}]\", " + partsVar + ".join(\", \")) }";
				}
				if (fn == "std.HashMap" || fn == "HashMap" || fn == "haxe.ds.Map" || fn == "Map" || fn == "std.Map"
					|| fn == "haxe.ds.StringMap" || fn == "haxe.ds.IntMap" || fn == "haxe.ds.ObjectMap" || fn == "haxe.ds.EnumValueMap") {
					return "format!(\"{:?}\", " + exprText + ")";
				}
				var cls = symtab.findClass(fn);
				if (cls != null && usesHandleIdentity(cls)) {
					if (findInstanceFunc(cls, "toString") != null) {
						return "format!(\"{}\", " + RustImports.toUpperCamelCase(cls.name) + "::to_string(&(" + exprText + ")))";
					}
					return "format!(\"{:?}\", (" + exprText + ").borrow())";
				}
			case TInterface(fn, _):
				if (fn == "std.HashMap" || fn == "HashMap" || fn == "haxe.ds.Map" || fn == "Map" || fn == "std.Map"
					|| fn == "haxe.ds.StringMap" || fn == "haxe.ds.IntMap" || fn == "haxe.ds.ObjectMap" || fn == "haxe.ds.EnumValueMap") {
					return "format!(\"{:?}\", " + exprText + ")";
				}
			case _:
		}
		return "format!(\"{}\", " + exprText + ")";
	}

	function lowerStdCall(methodName:String, args:Array<IrExpr>):Null<String> {
		if (methodName == "string" && args.length == 1) {
			imports.requireType("runtime.UString", "UString");
			var argExpr = emitExpr(args[0], false);
			var elemTy = arrayElemTypeOf(args[0].ty);
			if (isOptionExpr(args[0])) {
				var innerFmt = formatValueForString("__v", innerNonNull(args[0].ty));
				return "UString::from((match &" + argExpr + " { Some(__v) => " + innerFmt + ", None => \"null\".to_string() }).as_str())";
			}
			if (elemTy != null) {
				return "UString::from(" + formatValueForString(argExpr, args[0].ty) + ".as_str())";
			}
			return "UString::from(" + formatValueForString(argExpr, args[0].ty) + ".as_str())";
		}
		if (methodName == "int" && args.length == 1) {
			return RustConversions.floatToI32(emitExpr(args[0], false));
		}
		if (methodName == "parseInt" && args.length == 1) {
			imports.requireType("runtime.UString", "UString");
			return "crate::runtime::u_string::parse_i32(" + emitStrRefArg(args[0]) + ")";
		}
		if (methodName == "parseFloat" && args.length == 1) {
			return emitExpr(args[0], false) + ".to_utf8_lossy().trim().parse::<f64>().unwrap_or(f64::NAN)";
		}
		if (methodName == "isOfType" && args.length == 2) {
			var valText = emitExpr(args[0], false);
			var targetName = emitExpr(args[1], false);
			var handleCls:Null<IrClassDecl> = switch (IrQueries.follow(isNullType(args[0].ty) ? innerNonNull(args[0].ty) : args[0].ty, symtab)) {
				case TClass(fn, _) | TInterface(fn, _): symtab.findClass(fn);
				case _: null;
			};
			var isHandle = handleCls != null && ((handleCls.metaFlags & DeclMetaFlags.INTERFACE) != 0 || usesHandleIdentity(handleCls));
			if (isHandle) {
				var hasAsAny = (handleCls.metaFlags & DeclMetaFlags.INTERFACE) != 0 || types.implementsSharedInterface(handleCls);
				if (isNullType(args[0].ty)) {
					return hasAsAny
						? "match &" + valText + " { Some(__v) => __v.borrow().as_any().is::<" + targetName + ">(), None => false }"
						: "match &" + valText + " { Some(__v) => (&*__v.borrow() as &dyn std::any::Any).is::<" + targetName + ">(), None => false }";
				}
				return hasAsAny
					? valText + ".borrow().as_any().is::<" + targetName + ">()"
					: "(&*" + valText + ".borrow() as &dyn std::any::Any).is::<" + targetName + ">()";
			}
			return "(&" + valText + " as &dyn std::any::Any).is::<" + targetName + ">()";
		}
		return null;
	}

	function lowerInt64Call(methodName:String, args:Array<IrExpr>):Null<String> {
		if (args.length == 1) {
			var a = emitExpr(args[0], false);
			var isI64 = types.of(args[0].ty) == "i64";
			return switch (methodName) {
				case "ofInt": RustConversions.ofInt(a);
				case "toInt": "(" + a + " as i32)";
				case "getHigh": "((" + a + " >> 32) as i32)";
				case "getLow": "(" + a + " as i32)";
				case "get_high": isI64 ? "((" + a + " >> 32) as i32)" : "(" + a + ".high as i32)";
				case "get_low": isI64 ? "(" + a + " as i32)" : "(" + a + ".low as i32)";
				case "neg": "(" + a + ").wrapping_neg()";
				case "isZero": "(" + a + " == 0i64)";
				case "isNeg": "(" + a + " < 0i64)";
				case _: null;
			};
		}
		if (args.length == 2) {
			var a = emitExpr(args[0], false);
			var b = emitExpr(args[1], false);
			return switch (methodName) {
				case "make": "(((" + a + " as i64).wrapping_shl(32)) | (((" + b + " as i32) as u32) as i64))";
				case "add": "(" + a + ").wrapping_add(" + b + ")";
				case "sub": "(" + a + ").wrapping_sub(" + b + ")";
				case "mul": "(" + a + ").wrapping_mul((" + b + ") as i64)";
				case "or": "((" + a + ") | (" + b + "))";
				case "xor": "((" + a + ") ^ (" + b + "))";
				case "and": "((" + a + ") & (" + b + "))";
				case "shl": "(" + a + ").wrapping_shl((" + b + ") as u32)";
				case "shr": "(" + a + ").wrapping_shr((" + b + ") as u32)";
				case "ushr": "((" + a + " as u64).wrapping_shr((" + b + ") as u32) as i64)";
				case "lt": "((" + a + ") < (" + b + "))";
				case "lte": "((" + a + ") <= (" + b + "))";
				case "gt": "((" + a + ") > (" + b + "))";
				case "gte": "((" + a + ") >= (" + b + "))";
				case "eq": "((" + a + ") == (" + b + "))";
				case "neq": "((" + a + ") != (" + b + "))";
				case _: null;
			};
		}
		return null;
	}

	function lowerBytesStaticCall(methodName:String, args:Array<IrExpr>):Null<String> {
		if (methodName == "alloc" && args.length == 1) {
			return "vec![0u8; " + RustConversions.indexUsize(emitExpr(args[0], false)) + "]";
		}
		if (methodName == "ofString" && args.length == 1) {
			return "UString::from(" + emitExpr(args[0], false) + ").as_bytes()";
		}
		return null;
	}

	function tryLowerInstanceCall(target:IrExpr, methodName:String, args:Array<IrExpr>, retTy:IrType):Null<String> {
		var isMutMethod = methodName == "push" || methodName == "pop" || methodName == "shift"
			|| methodName == "unshift" || methodName == "reverse" || methodName == "insert"
			|| methodName == "remove" || methodName == "sort" || methodName == "resize"
			|| methodName == "splice" || methodName == "add" || methodName == "addChar"
			|| methodName == "addSub" || methodName == "clear" || methodName == "set" || methodName == "blit" || methodName == "addByte";
		var tText = switch (stripWrap(target).kind) {
			case ELocal(v) if (closureBoxedIds.indexOf(v.id) >= 0):
				localName(v) + (isMutMethod ? ".borrow_mut()" : ".borrow()");
			case EArray(arrTarget, arrIdx) if (switch (stripWrap(arrTarget).kind) { case ELocal(av): closureBoxedIds.indexOf(av.id) >= 0; case _: false; }):
				switch (stripWrap(arrTarget).kind) {
					case ELocal(av):
						var idxExpr = emitNonOptionOperand(arrIdx);
						localName(av) + (isMutMethod ? ".borrow_mut()" : ".borrow()") + "[" + (isUsizeText(idxExpr) ? idxExpr : RustConversions.indexUsize(idxExpr)) + "]";
					case _:
						emitExpr(target, false);
				}
			case _:
				if (isMutMethod) {
					var prevMutRecv = renderingAssignTargetReceiver;
					renderingAssignTargetReceiver = true;
					var mutText = emitExpr(target, false);
					renderingAssignTargetReceiver = prevMutRecv;
					mutText;
				} else {
					emitExpr(target, false);
				}
		};
		var argTexts = emitCallArgs(args);

		// Array / Vec lowerings
		if (isArrayType(target.ty)) {
			var elemTy:Null<IrType> = switch (IrQueries.follow(target.ty, symtab)) {
				case TClass(_, params) if (params.length == 1): params[0];
				case TAbstract(_, params, _) if (params.length == 1): params[0];
				case _: null;
			};
			return switch (methodName) {
				case "push" if (args.length == 1):
					var pushNode = switch (stripWrap(args[0]).kind) {
						case EReturn(rv) if (rv != null): rv;
						case _: args[0];
					};
					var pushNeedsBreakLabel = false;
					switch (stripWrap(pushNode).kind) {
						case EBlock(_):
							function hasDirectReturn(n:IrExpr):Bool {
								if (n == null) return false;
								return switch (n.kind) {
									case EReturn(_): true;
									case EFunction(_): false;
									default:
										var found = false;
										walkExprDirect(n, function(c:IrExpr) {
											if (!found && hasDirectReturn(c)) found = true;
										});
										found;
								};
							}
							pushNeedsBreakLabel = hasDirectReturn(pushNode);
						case _:
					}
					var pushArg = if (pushNeedsBreakLabel) {
						var prevLabel = returnBreakLabel;
						var prevBreakTy = returnBreakType;
						returnBreakLabel = "__pipe_ret";
						returnBreakType = elemTy;
						var bodyLines = emitBlockLines(pushNode, true, elemTy);
						returnBreakLabel = prevLabel;
						returnBreakType = prevBreakTy;
						"'__pipe_ret: {\n" + indentLines(bodyLines, "    ") + "\n}";
					} else {
						elemTy != null ? coerceExpr(pushNode, elemTy) : (pushNode == args[0] ? argTexts[0] : emitExpr(pushNode, false));
					};
					var pushIsLocalNonCopy = switch (stripWrap(pushNode).kind) {
						case ELocal(lv): !isTypeCopy(pushNode.ty) && lastUseMoveIds.indexOf(lv.id) < 0;
						case _: false;
					};
					if (pushIsLocalNonCopy && !StringTools.endsWith(pushArg, ".clone()") && !StringTools.startsWith(pushArg, "UString::from(") && !StringTools.startsWith(pushArg, "Some(") && !StringTools.startsWith(pushArg, "(match ")) {
						pushArg = pushArg + ".clone()";
					}
					"{ let __push_v = " + pushArg + "; " + tText + ".push(__push_v); }";
				case "pop" if (args.length == 0): tText + ".pop()";
				case "shift" if (args.length == 0): "if " + tText + ".is_empty() { None } else { Some(" + tText + ".remove(0)) }";
				case "unshift" if (args.length == 1):
					var unshiftArg = elemTy != null ? coerceExpr(args[0], elemTy) : argTexts[0];
					tText + ".insert(0, " + unshiftArg + ")";
				case "insert" if (args.length == 2):
					var insIdx = RustConversions.indexUsize(argTexts[0]);
					var insArg = elemTy != null ? coerceExpr(args[1], elemTy) : argTexts[1];
					tText + ".insert(" + insIdx + ", " + insArg + ")";
				case "reverse" if (args.length == 0): tText + ".reverse()";
				case "indexOf" if (args.length >= 1):
					var idxArg = elemTy != null ? coerceExpr(args[0], elemTy) : argTexts[0];
					tText + ".iter().position(|__x| __x == &(" + idxArg + ")).map(|__i| __i as i32).unwrap_or(-1)";
				case "contains" if (args.length == 1):
					var cArg = elemTy != null ? coerceExpr(args[0], elemTy) : argTexts[0];
					tText + ".contains(&(" + cArg + "))";
				case "join" if (args.length == 1):
					imports.requireType("runtime.UString", "UString");
					var sepIsLiteral = switch (stripWrap(args[0]).kind) {
						case EConst(ICString(_)): true;
						case _: false;
					};
					if (!sepIsLiteral) {
						"{ let _jsep = " + argTexts[0] + ".to_utf8_lossy(); let _jtmp = " + tText + ".iter().map(|__x| format!(\"{}\", __x)).collect::<Vec<_>>(); UString::from(_jtmp.join(_jsep.as_ref()).as_str()) }";
					} else {
						"{ let __joined = UString::from(" + tText + ".iter().map(|__x| format!(\"{}\", __x)).collect::<Vec<_>>().join(" + argTexts[0] + ".to_utf8_lossy().as_ref()).as_str()); __joined }";
					}
				case "slice" if (args.length >= 1):
					var start = RustConversions.indexUsize(argTexts[0]);
					if (args.length == 2) {
						tText + "[" + start + ".." + RustConversions.indexUsize(argTexts[1]) + "].to_vec()";
					} else {
						tText + "[" + start + "..].to_vec()";
					}
				case "copy" if (args.length == 0):
					isOptionExpr(target)
						? "(match &" + tText + " { Some(__v) => __v.clone(), None => unreachable!() })"
						: tText + ".clone()";
				case "concat" if (args.length == 1):
					"{ let mut __c = " + tText + ".to_vec(); __c.extend(" + argTexts[0] + ".clone()); __c }";
				case "remove" if (args.length == 1):
					var remArg = elemTy != null ? coerceExpr(args[0], elemTy) : argTexts[0];
					"{ let __v = " + remArg + "; let __pos = " + tText + ".iter().position(|__x| __x == &__v); if let Some(__pos) = __pos { " + tText + ".remove(__pos); true } else { false } }";
				case "splice" if (args.length == 2):
					var spStart = RustConversions.indexUsize(argTexts[0]);
					var spLen = RustConversions.indexUsize(argTexts[1]);
					"{ let __s = (" + spStart + ").min(" + tText + ".len()); let __e = (__s + (" + spLen + ")).min(" + tText + ".len()); " + tText + ".drain(__s..__e).collect::<Vec<_>>() }";
				case "resize" if (args.length == 1):
					if (argTexts[0] == "0") {
						tText + ".clear()";
					} else {
						var newLen = RustConversions.indexUsize(argTexts[0]);
						var fillVal = elemTy != null ? defaultValueForType(elemTy) : "Default::default()";
						tText + ".resize(" + newLen + ", " + fillVal + ")";
					}
				case "map" if (args.length == 1):
					var cbIsClosure = switch (stripWrap(args[0]).kind) {
						case EFunction(_): true;
						case _: false;
					};
					var cbCall = cbIsClosure ? "__cb(__x.clone())" : "(__cb.borrow_mut())(__x.clone())";
					"{ let " + (cbIsClosure ? "mut " : "") + "__cb = " + argTexts[0] + "; " + tText + ".iter().map(|__x| " + cbCall + ").collect::<Vec<_>>() }";
				case "filter" if (args.length == 1):
					var cbIsClosure = switch (stripWrap(args[0]).kind) {
						case EFunction(_): true;
						case _: false;
					};
					var cbCall = cbIsClosure ? "__cb((**__x).clone())" : "(__cb.borrow_mut())((**__x).clone())";
					"{ let " + (cbIsClosure ? "mut " : "") + "__cb = " + argTexts[0] + "; " + tText + ".iter().filter(|__x| " + cbCall + ").cloned().collect::<Vec<_>>() }";
				case "forEach" if (args.length == 1):
					var cbIsClosure = switch (stripWrap(args[0]).kind) {
						case EFunction(_): true;
						case _: false;
					};
					var cbCall = cbIsClosure ? "__cb(__x.clone())" : "(__cb.borrow_mut())(__x.clone())";
					"{ let " + (cbIsClosure ? "mut " : "") + "__cb = " + argTexts[0] + "; for __x in " + tText + ".iter() { " + cbCall + "; } }";
				case "firstOrNull" if (args.length == 1):
					var cbIsClosure = switch (stripWrap(args[0]).kind) {
						case EFunction(_): true;
						case _: false;
					};
					var cbCall = cbIsClosure ? "__cb((**__x).clone())" : "(__cb.borrow_mut())((**__x).clone())";
					"{ let " + (cbIsClosure ? "mut " : "") + "__cb = " + argTexts[0] + "; " + tText + ".iter().find(|__x| " + cbCall + ").cloned() }";
				case "sort" if (args.length == 1):
					var cmpRetOpt = switch (IrQueries.follow(args[0].ty, symtab)) {
						case TFn(_, r): isNullType(r);
						case _: false;
					};
					var cmpIsClosureLiteral = switch (stripWrap(args[0]).kind) {
						case EFunction(_): true;
						case _: false;
					};
					var cmpArgIsStr = switch (IrQueries.follow(args[0].ty, symtab)) {
						case TFn(cArgs, _) if (cArgs.length >= 2): isStringType(cArgs[0].ty);
						case _: false;
					};
					var cmpArgPass = cmpIsClosureLiteral && cmpArgIsStr ? "__a.as_ustr(), __b.as_ustr()" : "__a.clone(), __b.clone()";
					var cmpCall = cmpIsClosureLiteral ? "__cmp(" + cmpArgPass + ")" : "(__cmp.borrow_mut())(" + cmpArgPass + ")";
					var cmpVal = cmpRetOpt ? cmpCall + ".unwrap_or(0)" : cmpCall;
					"{ let " + (cmpIsClosureLiteral ? "mut " : "") + "__cmp = " + argTexts[0] + "; " + tText + ".sort_by(|__a, __b| { let __r = " + cmpVal + "; if __r < 0 { std::cmp::Ordering::Less } else if __r > 0 { std::cmp::Ordering::Greater } else { std::cmp::Ordering::Equal } }); }";
				case _: null;
			};
		}

		// EReg lowerings
		var isEReg = switch (IrQueries.follow(target.ty, symtab)) {
			case TClass(fn, _): fn == "EReg";
			case _: false;
		};
		if (isEReg) {
			imports.markShimUsed("EReg");
			imports.requireType("runtime.e_reg", "EReg");
			return switch (methodName) {
				case "match" if (args.length == 1):
					tText + ".is_match(" + emitStrRefArg(args[0]) + ")";
				case "replace" if (args.length == 2):
					tText + ".replace(" + emitStrRefArg(args[0]) + ", " + emitStrRefArg(args[1]) + ")";
				case _: null;
			};
		}
		// StringBuf lowerings (represented as Vec<u16> to preserve unpaired UTF-16 surrogates)
		var isBuf = switch (IrQueries.follow(target.ty, symtab)) {
			case TClass(fn, _): fn == "StringBuf" || fn == "std.StringBuf";
			case _: false;
		};
		if (isBuf) {
			var marker = "=> &mut __v.borrow_mut().";
			var endMarker = ", None => unreachable!() })";
			var mIdx = tText.indexOf(marker);
			var isOptHandleMut = StringTools.startsWith(tText, "(match &mut ") && mIdx >= 0 && StringTools.endsWith(tText, endMarker);
			var targetBuf = isOptHandleMut
				? "__v.borrow_mut()." + tText.substr(mIdx + marker.length, tText.length - mIdx - marker.length - endMarker.length)
				: tText;
			return switch (methodName) {
				case "add" if (args.length == 1):
					var pushStmt = if (isOptionExpr(args[0])) {
						var innerTy = innerNonNull(args[0].ty);
						isStringType(innerTy)
							? "{ match &" + argTexts[0] + " { Some(__s) => " + targetBuf + ".extend_from_slice(__s.as_slice()), None => " + targetBuf + ".extend(\"null\".encode_utf16()) } }"
							: targetBuf + ".extend(match &" + argTexts[0] + " { Some(__v) => format!(\"{}\", __v), None => \"null\".to_string() }.encode_utf16())";
					} else if (isStringType(args[0].ty)) {
						targetBuf + ".extend_from_slice((" + argTexts[0] + ").as_slice())";
					} else {
						targetBuf + ".extend(format!(\"{}\", " + argTexts[0] + ").encode_utf16())";
					};
					isOptHandleMut
						? tText.substr(0, mIdx) + "=> " + pushStmt + endMarker
						: pushStmt;
				case "addChar" if (args.length == 1):
					var charArg = argTexts[0];
					if (isNullType(args[0].ty)) {
						charArg = "match " + charArg + " { Some(__c) => __c, None => 0 }";
					}
					var pushCharStmt = "{ let __cp = u32::try_from(" + charArg + ").unwrap_or(0); if __cp <= 0xFFFF { " + targetBuf + ".push(__cp as u16); } else if __cp <= 0x10FFFF { let __sv = __cp - 0x10000; " + targetBuf + ".push((0xD800 + (__sv >> 10)) as u16); " + targetBuf + ".push((0xDC00 + (__sv & 0x3FF)) as u16); } else { " + targetBuf + ".push(0xFFFD); } }";
					isOptHandleMut
						? tText.substr(0, mIdx) + "=> " + pushCharStmt + endMarker
						: pushCharStmt;
				case "toString" if (args.length == 0):
					imports.requireType("runtime.UString", "UString");
					isOptHandleMut
						? tText.substr(0, mIdx) + "=> UString::from_slice_units(&__v.borrow()." + tText.substr(mIdx + marker.length, tText.length - mIdx - marker.length - endMarker.length) + ")" + endMarker
						: "UString::from_slice_units(&" + tText + ")";
				case _: null;
			};
		}

		// String lowerings
		if (isStringType(target.ty)) {
			if (isOptionExpr(target)) {
				tText = "(match &" + tText + " { Some(__s) => __s.clone(), None => unreachable!() })";
			}
			return switch (methodName) {
				case "toUpperCase" if (args.length == 0): tText + ".to_uppercase()";
				case "toLowerCase" if (args.length == 0): tText + ".to_lowercase()";
				case "indexOf" if (args.length >= 1):
					var startIdx = args.length >= 2 ? RustConversions.indexUsize(argTexts[1]) : "0usize";
					"({ let __src = &" + tText + "; let __sl = __src.as_slice(); let __pat_s = &" + argTexts[0] + "; let __pat = __pat_s.as_slice(); let __st = (" + startIdx + ").min(__sl.len()); if __pat.is_empty() { __st as i32 } else if __pat.len() > __sl.len().saturating_sub(__st) { -1 } else { __sl[__st..].windows(__pat.len()).position(|__w| __w == __pat).map(|__p| (__st + __p) as i32).unwrap_or(-1) } })";
				case "lastIndexOf" if (args.length >= 1):
					if (args.length >= 2) {
						var maxIdx = RustConversions.indexUsize(argTexts[1]);
						"({ let __src = &" + tText + "; let __sl = __src.as_slice(); let __pat_s = &" + argTexts[0] + "; let __pat = __pat_s.as_slice(); let __lim = (" + maxIdx + ").saturating_add(__pat.len()).min(__sl.len()); if __pat.is_empty() { (" + maxIdx + ").min(__sl.len()) as i32 } else if __pat.len() > __lim { -1 } else { __sl[..__lim].windows(__pat.len()).rposition(|__w| __w == __pat).map(|__p| __p as i32).unwrap_or(-1) } })";
					} else {
						"({ let __src = &" + tText + "; let __sl = __src.as_slice(); let __pat_s = &" + argTexts[0] + "; let __pat = __pat_s.as_slice(); if __pat.is_empty() { __sl.len() as i32 } else if __pat.len() > __sl.len() { -1 } else { __sl.windows(__pat.len()).rposition(|__w| __w == __pat).map(|__p| __p as i32).unwrap_or(-1) } })";
					}
				case "charAt" if (args.length == 1):
					"({ let __src = &" + tText + "; let __sl = __src.as_slice(); let __i = " + RustConversions.indexUsize(argTexts[0]) + "; if __i < __sl.len() { UString::from_slice_units(&__sl[__i..__i + 1]) } else { UString::from(\"\") } })";
				case "charCodeAt" if (args.length == 1):
					tText + ".as_slice().get(" + RustConversions.indexUsize(argTexts[0]) + ").map(|__u| *__u as i32)";
				case "split" if (args.length == 1):
					"({ let __src = &" + tText + "; let __sl = __src.as_slice(); let __sep_s = &" + argTexts[0] + "; let __sep = __sep_s.as_slice(); if __sep.is_empty() { __sl.iter().map(|__u| UString::from_slice_units(std::slice::from_ref(__u))).collect::<Vec<UString>>() } else { let mut __out: Vec<UString> = Vec::new(); let mut __pos = 0usize; while let Some(__rel) = __sl[__pos..].windows(__sep.len()).position(|__w| __w == __sep) { __out.push(UString::from_slice_units(&__sl[__pos..__pos + __rel])); __pos += __rel + __sep.len(); } __out.push(UString::from_slice_units(&__sl[__pos..])); __out } })";
				case "substr" if (args.length >= 1):
					var s = RustConversions.indexUsize(argTexts[0]);
					if (args.length == 2) {
						"({ let __src = &" + tText + "; let __sl = __src.as_slice(); let __s = " + s + ".min(__sl.len()); let __e = (__s + " + RustConversions.indexUsize(argTexts[1]) + ").min(__sl.len()); UString::from_slice_units(&__sl[__s..__e]) })";
					} else {
						"({ let __src = &" + tText + "; let __sl = __src.as_slice(); let __s = " + s + ".min(__sl.len()); UString::from_slice_units(&__sl[__s..]) })";
					}
				case "substring" if (args.length >= 1):
					var s = RustConversions.indexUsize(argTexts[0]);
					if (args.length == 2) {
						var e = RustConversions.indexUsize(argTexts[1]);
						"({ let __src = &" + tText + "; let __sl = __src.as_slice(); let __s = " + s + ".min(__sl.len()); let __e = " + e + ".min(__sl.len()); UString::from_slice_units(&__sl[__s..__e.max(__s)]) })";
					} else {
						"({ let __src = &" + tText + "; let __sl = __src.as_slice(); let __s = " + s + ".min(__sl.len()); UString::from_slice_units(&__sl[__s..]) })";
					}
				case _: null;
			};
		}

		// haxe.io.Bytes instance helpers
		if (isBytesType(target.ty)) {
			var bBase = stripBorrowCloneWrap(tText);
			return switch (methodName) {
				case "get" if (args.length == 1):
					var getBase = bBase;
					if (StringTools.endsWith(getBase, ".clone()")) {
						switch (stripWrap(target).kind) {
							case EField(fTarget, _, false) if (!receiverNeedsRcBorrow(fTarget) && !exprContainsCall(args[0])):
								getBase = getBase.substr(0, getBase.length - ".clone()".length);
							case _:
						}
					}
					"(" + getBase + "[((" + argTexts[0] + ") as u32 as usize)] as i32)";
				case "set" if (args.length == 2):
					"{ let __bi = ((" + argTexts[0] + ") as u32 as usize); let __bv = (" + argTexts[1] + ") as u8; " + bBase + "[__bi] = __bv; }";
				case "sub" if (args.length == 2):
					"{ let __bs = " + RustConversions.indexUsize(argTexts[0]) + "; let __bl = " + RustConversions.indexUsize(argTexts[1]) + "; " + bBase + "[__bs..__bs + __bl].to_vec() }";
				case "getString" if (args.length == 2):
					"{ let __bs = " + RustConversions.indexUsize(argTexts[0]) + "; let __bl = " + RustConversions.indexUsize(argTexts[1]) + "; UString::from(String::from_utf8_lossy(&" + bBase + "[__bs..__bs + __bl]).as_ref()) }";
				case "blit" if (args.length == 4):
					var srcRef = isNullType(args[1].ty)
						? "match &" + argTexts[1] + " { Some(__v) => __v.as_slice(), None => unreachable!() }"
						: "&" + argTexts[1];
					"{ let __dp = " + RustConversions.indexUsize(argTexts[0]) + "; let __src = " + srcRef + "; let __sp = " + RustConversions.indexUsize(argTexts[2]) + "; let __bl = " + RustConversions.indexUsize(argTexts[3]) + "; " + bBase + "[__dp..__dp + __bl].copy_from_slice(&__src[__sp..__sp + __bl]); }";
				case "get_length" if (args.length == 0):
					"(" + bBase + ".len() as i32)";
				case "toString" if (args.length == 0):
					"UString::from(String::from_utf8_lossy(&" + bBase + ").as_ref())";
				case "toHex" if (args.length == 0):
					"UString::from(" + bBase + ".iter().map(|__b| format!(\"{:02x}\", __b)).collect::<String>().as_str())";
				case "compare" if (args.length == 1):
					"match " + bBase + ".as_slice().cmp(&" + argTexts[0] + ") { std::cmp::Ordering::Less => -1, std::cmp::Ordering::Equal => 0, std::cmp::Ordering::Greater => 1 }";
				case _: null;
			};
		}

		// haxe.io.BytesBuffer instance helpers
		if (isBytesBufferType(target.ty)) {
			var bbBase = stripBorrowCloneWrap(tText);
			return switch (methodName) {
				case "addByte" if (args.length == 1):
					bbBase + ".add_byte((" + argTexts[0] + ") as u8)";
				case "add" if (args.length == 1):
					var bArg = StringTools.startsWith(argTexts[0], "&") ? argTexts[0] : "&" + argTexts[0];
					bbBase + ".add(" + bArg + ")";
				case "getBytes" if (args.length == 0):
					bbBase + ".get_bytes()";
				case _: null;
			};
		}

		// std.HashMap instance helpers
		if (isHashMapType(target.ty) || (isNullType(target.ty) && isHashMapType(innerNonNull(target.ty)))) {
			var mapIsOpt = isNullType(target.ty) && isHashMapType(innerNonNull(target.ty));
			var mBase = stripBorrowCloneWrap(tText);
			if (mapIsOpt) {
				var mapInnerTy = innerNonNull(target.ty);
				var mapKeyTy:Null<IrType> = null;
				var mapValTy:Null<IrType> = null;
				switch (view.follow(mapInnerTy)) {
					case TClass(_, targs) if (targs.length >= 2):
						mapKeyTy = targs[0];
						mapValTy = targs[1];
					case TAbstract(_, targs, _) if (targs.length >= 2):
						mapKeyTy = targs[0];
						mapValTy = targs[1];
					case _:
				}
				var keyArgOpt = if (args.length >= 1) {
					if (isStringType(args[0].ty)) {
						imports.requireType("runtime.UString", "UString");
						"UString::from(" + argTexts[0] + ")";
					} else if (mapKeyTy != null && !isNullType(mapKeyTy) && isOptionExpr(args[0])) {
						"(match &(" + argTexts[0] + ") { Some(__v) => __v.clone(), None => unreachable!() })";
					} else {
						argTexts[0];
					}
				} else "";
				var keyRefOpt = if (args.length >= 1) {
					if (isStringType(args[0].ty)) {
						"&" + keyArgOpt;
					} else {
						"&(" + keyArgOpt + ")";
					}
				} else "";
				var valArgOpt = if (args.length >= 2) {
					if (isStringType(args[1].ty)) {
						imports.requireType("runtime.UString", "UString");
						"UString::from(" + argTexts[1] + ")";
					} else if (mapValTy != null && !isNullType(mapValTy) && isOptionExpr(args[1])) {
						"(match &(" + argTexts[1] + ") { Some(__v) => __v.clone(), None => unreachable!() })";
					} else if (!isTypeCopy(args[1].ty) && !StringTools.endsWith(argTexts[1], ".clone()")) {
						switch (stripWrap(args[1]).kind) {
							case ELocal(_): argTexts[1] + ".clone()";
							case _: argTexts[1];
						}
					} else {
						argTexts[1];
					}
				} else "";
				switch (methodName) {
					case "set" if (args.length == 2):
						return "{ let __mk = " + keyArgOpt + "; let __mv = " + valArgOpt + "; if let Some(ref mut __m) = " + mBase + " { __m.insert(__mk, __mv); } }";
					case "get" if (args.length == 1):
						return mBase + ".as_ref().and_then(|__m| __m.get(" + keyRefOpt + ").cloned())";
					case "exists" if (args.length == 1):
						return mBase + ".as_ref().map_or(false, |__m| __m.contains_key(" + keyRefOpt + "))";
					case "remove" if (args.length == 1):
						return mBase + ".as_mut().map_or(false, |__m| __m.remove(" + keyRefOpt + ").is_some())";
					case _:
				}
			}
			var mapKeyTy:Null<IrType> = switch (IrQueries.follow(target.ty, symtab)) {
				case TClass(_, ps) if (ps.length == 2): ps[0];
				case TAbstract(_, ps, _) if (ps.length == 2): ps[0];
				case _: null;
			};
			var keyArg = if (args.length >= 1) {
				if (isStringType(args[0].ty)) {
					imports.requireType("runtime.UString", "UString");
					"UString::from(" + argTexts[0] + ")";
				} else if (mapKeyTy != null && !isNullType(mapKeyTy) && isOptionExpr(args[0])) {
					"(match &(" + argTexts[0] + ") { Some(__v) => __v.clone(), None => unreachable!() })";
				} else {
					argTexts[0];
				}
			} else "";
			var keyRef = if (args.length >= 1) {
				if (isStringType(args[0].ty)) {
					switch (stripWrap(args[0]).kind) {
						case ELocal(lv) if (!(paramVarIds.indexOf(lv.id) >= 0 && !isNullType(lv.ty) && optionLocalIds.indexOf(lv.id) < 0)): "&" + argTexts[0];
						case _: "&" + keyArg;
					}
				} else {
					"&(" + keyArg + ")";
				}
			} else "";
			var valArg = if (args.length >= 2) {
				var mapValTy:Null<IrType> = switch (IrQueries.follow(target.ty, symtab)) {
					case TClass(_, ps) if (ps.length == 2): ps[1];
					case TAbstract(_, ps, _) if (ps.length == 2): ps[1];
					case _: null;
				};
				if (mapValTy != null && isReadOnlyArrayType(mapValTy) && isArrayType(args[1].ty) && !isReadOnlyArrayType(args[1].ty)) {
					imports.requireType("std.ReadOnlyArray", "SharedSlice");
					var rawV = argTexts[1];
					if (!StringTools.endsWith(rawV, ".clone()")) {
						rawV = switch (stripWrap(args[1]).kind) {
							case ELocal(_): rawV + ".clone()";
							case _: rawV;
						};
					}
					"SharedSlice::from_vec(" + rawV + ")";
				} else if (isStringType(args[1].ty)) {
					imports.requireType("runtime.UString", "UString");
					"UString::from(" + argTexts[1] + ")";
				} else if (mapValTy != null && !isNullType(mapValTy) && isOptionExpr(args[1])) {
					"(match &(" + argTexts[1] + ") { Some(__v) => __v.clone(), None => unreachable!() })";
				} else if (!isTypeCopy(args[1].ty) && !StringTools.endsWith(argTexts[1], ".clone()")) {
					switch (stripWrap(args[1]).kind) {
						case ELocal(_): argTexts[1] + ".clone()";
						case _: argTexts[1];
					}
				} else {
					argTexts[1];
				}
			} else "";
			return switch (methodName) {
				case "get" if (args.length == 1):
					mBase + ".get(" + keyRef + ").cloned()";
				case "set" if (args.length == 2):
					"{ let __mk = " + keyArg + "; let __mv = " + valArg + "; " + mBase + ".insert(__mk, __mv); }";
				case "exists" if (args.length == 1):
					mBase + ".contains_key(" + keyRef + ")";
				case "remove" if (args.length == 1):
					mBase + ".remove(" + keyRef + ").is_some()";
				case "keys" if (args.length == 0):
					mBase + ".keys().cloned().collect::<Vec<_>>()";
				case "values" if (args.length == 0):
					mBase + ".values().cloned().collect::<Vec<_>>()";
				case "clear" if (args.length == 0):
					mBase + ".clear()";
				case "get_length" if (args.length == 0):
					"(" + mBase + ".len() as i32)";
				case _: null;
			};
		}

		// std.Result instance helpers (map / unwrapOr / isOk / isErr)
		if (RustType.isStdResultType(target.ty, symtab)) {
			return switch (methodName) {
				case "isOk" if (args.length == 0): tText + ".is_ok()";
				case "isErr" if (args.length == 0): tText + ".is_err()";
				case "unwrapOr" if (args.length == 1): tText + ".unwrap_or(" + argTexts[0] + ")";
				case "map" if (args.length == 1): tText + ".map(" + argTexts[0] + ")";
				case "andThen" if (args.length == 1): tText + ".and_then(" + argTexts[0] + ")";
				case _: null;
			};
		}

		return null;
	}

	function emitNew(classFullName:String, args:Array<IrExpr>, ty:IrType):String {
		if (classFullName == "Array") {
			return "Vec::new()";
		}
		if (classFullName == "haxe.io.BytesBuffer") {
			imports.markShimUsed("haxe.io.BytesBuffer");
			imports.require("crate::runtime::bytes_buffer::BytesBuffer");
			return "BytesBuffer::new()";
		}
		if (classFullName == "StringBuf" || classFullName == "std.StringBuf") {
			return "Vec::<u16>::new()";
		}
		if (classFullName == "Map" || classFullName == "haxe.ds.Map" || classFullName == "std.Map"
			|| classFullName == "haxe.ds.StringMap" || classFullName == "haxe.ds.IntMap" || classFullName == "haxe.ds.HashMap") {
			imports.require("std::collections::HashMap");
			return "HashMap::new()";
		}
		if (classFullName == "EReg") {
			imports.markShimUsed("EReg");
			imports.requireType("runtime.e_reg", "EReg");
			var pat = args.length > 0 ? emitStrRefArg(args[0]) : "UString::from(\"\").as_ustr()";
			var opt = args.length > 1 ? emitStrRefArg(args[1]) : "UString::from(\"\").as_ustr()";
			return "EReg::new(" + pat + ", " + opt + ")";
		}
		var typeName = emitTypeExpr(classFullName);
		var clsInfo = symtab.findClass(classFullName);
		var ctorFn = clsInfo != null ? findInstanceFunc(clsInfo, "new") : null;
		var argTexts = emitCallArgsForFunc(args, ctorFn, false, clsInfo, clsInfo != null ? clsInfo.ctor : null);
		return typeName + "::new(" + argTexts.join(", ") + ")";
	}

	function emitClosure(func:IrFunc):String {
		var params:Array<String> = [];
		var addedParamIds:Array<Int> = [];
		var boundIds:Array<Int> = [];
		for (arg in func.args) {
			var pName = localName(arg);
			var pTy = types.of(arg.ty, true);
			params.push(pName + ": " + pTy);
			boundIds.push(arg.id);
			if (paramVarIds.indexOf(arg.id) < 0) {
				paramVarIds.push(arg.id);
				addedParamIds.push(arg.id);
			}
			if (isNullType(arg.ty) || StringTools.startsWith(pTy, "Option<")) {
				if (optionLocalIds.indexOf(arg.id) < 0) {
					optionLocalIds.push(arg.id);
				}
			}
		}
		var freeVars:Array<IrVar> = [];
		var freeIds:Array<Int> = [];
		var hasMutatedFree = false;
		var capturesThis = false;
		if (func.body != null) {
			walkExpr(func.body, function(e) {
				switch (e.kind) {
					case EVar(v, _):
						if (boundIds.indexOf(v.id) < 0) boundIds.push(v.id);
					case ERangeFor(iv, _, _, _):
						if (boundIds.indexOf(iv.id) < 0) boundIds.push(iv.id);
					case ETry(_, catches):
						for (c in catches) {
							if (boundIds.indexOf(c.local.id) < 0) boundIds.push(c.local.id);
						}
					case EFunction(innerFn):
						for (ia in innerFn.args) {
							if (boundIds.indexOf(ia.id) < 0) boundIds.push(ia.id);
						}
					case _:
				}
			});
			walkExpr(func.body, function(e) {
				switch (e.kind) {
					case EConst(ICThis):
						capturesThis = true;
					case ELocal(lv):
						if (boundIds.indexOf(lv.id) < 0 && freeIds.indexOf(lv.id) < 0) {
							freeIds.push(lv.id);
							freeVars.push(lv);
						}
					case EBinOp(BOAssign, lhs, _) | EBinOp(BOAssignOp(_), lhs, _):
						var rid = rootLocalId(lhs);
						var lhsIsHandleField = switch (stripWrap(lhs).kind) {
							case EField(obj, _, false):
								var oc = classOfType(obj.ty);
								oc != null && usesHandleIdentity(oc) && !isNullType(obj.ty);
							case _: false;
						};
						if (!lhsIsHandleField && rid >= 0 && boundIds.indexOf(rid) < 0 && closureBoxedIds.indexOf(rid) < 0) {
							hasMutatedFree = true;
						}
					case EUnOp(UOIncrement, _, op) | EUnOp(UODecrement, _, op):
						var rid = rootLocalId(op);
						if (rid >= 0 && boundIds.indexOf(rid) < 0 && closureBoxedIds.indexOf(rid) < 0) {
							hasMutatedFree = true;
						}
					case ECall(callee, _):
						switch (stripWrap(callee).kind) {
							case EField(subj, mn, false):
								if (mn == "push" || mn == "pop" || mn == "shift" || mn == "unshift"
									|| mn == "reverse" || mn == "insert" || mn == "remove" || mn == "sort"
									|| mn == "resize" || mn == "splice" || mn == "add" || mn == "addChar"
									|| mn == "addSub" || mn == "clear" || mn == "set") {
									var rid = rootLocalId(subj);
									if (rid >= 0 && boundIds.indexOf(rid) < 0 && closureBoxedIds.indexOf(rid) < 0) {
										hasMutatedFree = true;
									}
								}
							case _:
						}
					case _:
				}
			});
		}
		var useMove = !emittingNonEscapingClosure && !hasMutatedFree;
		var preamble:Array<String> = [];
		var innerBindings:Array<String> = [];
		var removedParamIds:Array<Int> = [];
		if (useMove) {
			var thisCloned = false;
			for (fv in freeVars) {
				var nm = localName(fv);
				var fvCls = classOfType(fv.ty);
				var fvHasInstanceFields = false;
				if (fvCls != null) {
					for (cf in fvCls.fields) {
						if (!cf.isStatic) {
							switch (cf.kind) {
								case IFKVar(_, _): fvHasInstanceFields = true;
								case _:
							}
						}
					}
				}
				var fvIsHandle = fvCls != null && usesHandleIdentity(fvCls) && !isNullType(fv.ty) && (fvHasInstanceFields || fvCls.superClass != null || fvCls.interfaces.length > 0);
				var isParamRef = paramVarIds.indexOf(fv.id) >= 0;
				if (closureBoxedIds.indexOf(fv.id) >= 0 || fvIsHandle || (fv.name == "this" && !isNullType(fv.ty))) {
					imports.require("std::rc::Rc");
					if (fv.name == "this") {
						thisCloned = true;
						preamble.push("let " + nm + " = Rc::clone(" + (isParamRef ? "" : "&") + nm + ");");
					} else {
						preamble.push("let " + nm + " = Rc::clone(&" + nm + ");");
					}
				} else if (isStringType(fv.ty) && !isNullType(fv.ty) && isParamRef) {
					imports.requireType("runtime.UString", "UString");
					preamble.push("let __cap_" + nm + " = " + nm + ".to_ustring();");
					innerBindings.push("let " + nm + " = __cap_" + nm + ".as_ustr();");
				} else if (isArrayType(fv.ty) && !isNullType(fv.ty) && isParamRef) {
					preamble.push("let mut " + nm + " = " + nm + ".to_vec();");
					removedParamIds.push(fv.id);
					paramVarIds.remove(fv.id);
				} else if (!isTypeCopy(fv.ty)) {
					preamble.push("let mut " + nm + " = " + nm + ".clone();");
				}
			}
			if (capturesThis && !thisCloned) {
				if (currentClass != null && !usesHandleIdentity(currentClass)) {
					preamble.push("let this = " + thisBindingName + ".clone();");
					thisCloned = true;
				} else {
					imports.require("std::rc::Rc");
					var capThisName = thisBindingName;
					var capThisBorrow = (closureDepth > 0 || capThisName == "__this") ? "&" : "";
					preamble.push("let " + capThisName + " = Rc::clone(" + capThisBorrow + capThisName + ");");
				}
			}
		}
		var prevRet = currentReturnType;
		var prevThisBinding = thisBindingName;
		if (useMove && capturesThis && currentClass != null && !usesHandleIdentity(currentClass)) {
			thisBindingName = "this";
		}
		currentReturnType = func.retTy;
		closureDepth = closureDepth + 1;
		var bodyLines = func.body != null ? emitBlockLines(func.body, !isVoidType(func.retTy), !isVoidType(func.retTy) ? func.retTy : null) : [];
		closureDepth = closureDepth - 1;
		currentReturnType = prevRet;
		thisBindingName = prevThisBinding;
		for (rpid in removedParamIds) {
			if (paramVarIds.indexOf(rpid) < 0) {
				paramVarIds.push(rpid);
			}
		}
		for (pid in addedParamIds) {
			paramVarIds.remove(pid);
		}
		if (innerBindings.length > 0) {
			bodyLines = innerBindings.concat(bodyLines);
		}
		var movePrefix = useMove ? "move " : "";
		var closureExpr = if (bodyLines.length == 0) {
			movePrefix + "|" + params.join(", ") + "| {}";
		} else if (bodyLines.length == 1) {
			var single = StringTools.trim(bodyLines[0]);
			if (!StringTools.startsWith(single, "return ")
				&& !StringTools.startsWith(single, "let ")
				&& !StringTools.endsWith(single, ";")
				&& single.indexOf("\n") < 0) {
				movePrefix + "|" + params.join(", ") + "| " + single;
			} else {
				movePrefix + "|" + params.join(", ") + "| {\n" + indentLines(bodyLines, "    ") + "\n}";
			}
		} else {
			movePrefix + "|" + params.join(", ") + "| {\n" + indentLines(bodyLines, "    ") + "\n}";
		};
		if (preamble.length > 0) {
			return "{\n" + indentLines(preamble, "    ") + "\n    " + closureExpr + "\n}";
		}
		return closureExpr;
	}

	function tryEmitPipeGroupBy(stmts:Array<IrExpr>):Null<String> {
		if (stmts.length != 4) {
			return null;
		}
		var srcVar:Null<IrVar> = null;
		var srcInit:Null<IrExpr> = null;
		switch (stripWrap(stmts[0]).kind) {
			case EVar(v, init) if (init != null):
				srcVar = v;
				srcInit = init;
			case _:
				return null;
		}
		var outVar:Null<IrVar> = null;
		switch (stripWrap(stmts[1]).kind) {
			case EVar(v, init) if (v.name == "_pipe_groups" && init != null && switch (stripWrap(init).kind) {
				case ENew(clsName, _, _): RustType.isContentEqSortedTable(clsName);
				case _: switch (IrQueries.follow(v.ty, symtab)) {
					case TClass(fn, _) | TAbstract(fn, _, _): RustType.isContentEqSortedTable(fn);
					case _: false;
				};
			}):
				outVar = v;
			case _:
				return null;
		}
		switch (stripWrap(stmts[3]).kind) {
			case ELocal(v) if (v.id == outVar.id):
			case _:
				return null;
		}
		var loopIdx:Null<IrVar> = null;
		var loopBody:Null<IrExpr> = null;
		switch (stripWrap(stmts[2]).kind) {
			case ERangeFor(idx, _, _, body):
				loopIdx = idx;
				loopBody = body;
			case _:
				return null;
		}
		var bodyStmts:Array<IrExpr> = switch (stripWrap(loopBody).kind) {
			case EBlock(bs) if (bs.length == 5): bs;
			case _: return null;
		};
		var itemVar:Null<IrVar> = null;
		var itemInit:Null<IrExpr> = null;
		switch (stripWrap(bodyStmts[0]).kind) {
			case EVar(v, init) if (init != null):
				itemVar = v;
				itemInit = init;
			case _:
				return null;
		}
		var keyVar:Null<IrVar> = null;
		var keyInit:Null<IrExpr> = null;
		switch (stripWrap(bodyStmts[1]).kind) {
			case EVar(v, init) if (init != null):
				keyVar = v;
				keyInit = init;
			case _:
				return null;
		}
		var pushVal:Null<IrExpr> = null;
		switch (stripWrap(bodyStmts[4]).kind) {
			case ECall(c, cArgs) if (cArgs.length == 1):
				switch (stripWrap(c).kind) {
					case EField(_, "push", false):
						pushVal = cArgs[0];
					case _:
						return null;
				}
			case _:
				return null;
		}
		if (srcVar == null || srcInit == null || outVar == null || loopIdx == null || itemVar == null || itemInit == null || keyVar == null || keyInit == null || pushVal == null) {
			return null;
		}
		imports.markShimUsed("runtime.SortedTable");
		imports.requireType("std.SortedMap", "SortedMapTable");
		var srcName = localName(srcVar);
		var outName = localName(outVar);
		var idxName = localName(loopIdx);
		var itemName = localName(itemVar);
		var keyName = localName(keyVar);
		var srcTxt = emitExpr(srcInit, false);
		var itemTxt = emitExpr(itemInit, false);
		var keyTxt = emitExpr(keyInit, false);
		var pushTxt = emitExpr(pushVal, false);
		return "{\n"
			+ "    let " + srcName + " = " + srcTxt + ";\n"
			+ "    let mut " + outName + " = SortedMapTable::builder();\n"
			+ "    for " + idxName + " in 0..(" + srcName + ".len() as i32) {\n"
			+ "        let " + itemName + " = " + itemTxt + ";\n"
			+ "        let " + keyName + " = " + keyTxt + ";\n"
			+ "        let mut _pipe_bucket: Vec<_> = " + outName + ".get(&(" + keyName + ")).unwrap_or_default();\n"
			+ "        _pipe_bucket.push(" + pushTxt + ");\n"
			+ "        " + outName + ".put(&(" + keyName + "), &(_pipe_bucket));\n"
			+ "    }\n"
			+ "    " + outName + ".build()\n"
			+ "}";
	}

	function emitBlockExpr(stmts:Array<IrExpr>):String {
		if (stmts.length == 0) {
			return "()";
		}
		var groupBy = tryEmitPipeGroupBy(stmts);
		if (groupBy != null) {
			return groupBy;
		}
		var lines:Array<String> = [];
		var i = 0;
		while (i < stmts.length) {
			var isLast = i == stmts.length - 1;
			if (isLast) {
				lines.push(emitExpr(stmts[i], false));
			} else {
				for (l in emitStmt(stmts[i])) {
					lines.push(l);
				}
			}
			i = i + 1;
		}
		return "{\n" + indentLines(lines, "    ") + "\n}";
	}

	function emitCast(inner:IrExpr, targetTy:IrType, castKind:CastKind):String {
		var text = emitExpr(inner, false);
		var tgtStr = types.of(targetTy);
		return switch (castKind) {
			case CKNumericConvert:
				var numText = emitNonOptionOperand(inner);
				if (tgtStr == "f64" || tgtStr == "f32" || tgtStr == "crate::TiqianFloat") {
					if (isIntType(inner.ty)) {
						RustConversions.intToFloat(numText);
					} else {
						RustConversions.widen(numText, tgtStr);
					}
				} else if (tgtStr == "i32" && isFloatType(inner.ty)) {
					RustConversions.floatToI32(numText);
				} else if (tgtStr == "u32" && isFloatType(inner.ty)) {
					RustConversions.floatToU32(numText);
				} else if (tgtStr == "usize") {
					RustConversions.indexUsize(numText);
				} else if (tgtStr == "u8" || tgtStr == "u16" || tgtStr == "u32") {
					RustConversions.truncate(numText, tgtStr);
				} else if (tgtStr == "i64" && isIntType(inner.ty)) {
					RustConversions.ofInt(numText);
				} else {
					RustConversions.widen(numText, tgtStr);
				}
			case _:
				var innerCls = classOfType(inner.ty);
				var targetCls = classOfType(targetTy);
				if (innerCls != null
					&& (innerCls.metaFlags & DeclMetaFlags.INTERFACE) != 0
					&& targetCls != null
					&& (targetCls.metaFlags & DeclMetaFlags.INTERFACE) == 0
					&& !isNullType(targetTy)) {
					var tgtMod = types.moduleOf(targetCls.fullName);
					if (tgtMod.length > 0 && tgtMod != imports.selfModule) {
						imports.requireType(tgtMod, targetCls.name);
					}
					var baseRecv = StringTools.endsWith(text, ".clone()") ? text.substr(0, text.length - 8) : text;
					return if (isNullType(inner.ty)) {
						"(match &" + baseRecv + " { Some(__v) => match __v.borrow().as_any().downcast_ref::<" + targetCls.name + ">() { Some(__d) => __d.clone(), None => unreachable!() }, None => unreachable!() })";
					} else {
						"(match " + baseRecv + ".borrow().as_any().downcast_ref::<" + targetCls.name + ">() { Some(__d) => __d.clone(), None => unreachable!() })";
					};
				}
				if (!isNullType(targetTy) && isOptionExpr(inner) && !isNullLiteral(inner) && !StringTools.startsWith(text, "(match &")) {
					return "(match &" + text + " { Some(__v) => __v.clone(), None => unreachable!() })";
				}
				text;
		};
	}

	function emitObjectDecl(typeId:Int, fields:Array<IrObjectField>, ty:IrType):String {
		var tyName = types.of(ty);
		if (fields.length == 0) {
			return tyName + " {}";
		}
		var targetFields:Null<Array<bir.IrTypes.IrAnonField>> = switch (IrQueries.follow(ty, symtab)) {
			case TAnon(_, afs): afs;
			case _:
				switch (ty) {
					case TTypedef(_, _, _, TAnon(_, afs)): afs;
					case _: null;
				}
		};
		var parts:Array<String> = [];
		for (f in fields) {
			var fTy:Null<IrType> = null;
			if (targetFields != null) {
				for (af in targetFields) {
					if (af.name == f.name) {
						fTy = af.ty;
						break;
					}
				}
			}
			var usedTargetTy = false;
			var valText = if (fTy != null) {
				switch (stripWrap(f.expr).kind) {
					case EIf(cond, thenB, elseB) if (elseB != null):
						usedTargetTy = true;
						emitIf(cond, thenB, elseB, false, fTy);
					case ESwitch(subj, cases, def, _):
						usedTargetTy = true;
						emitSwitch(subj, cases, def, false, fTy);
					case EArrayDecl(elements):
						var elemTy = arrayElemTypeOf(fTy);
						if (elemTy != null) {
							usedTargetTy = true;
							var builtArr = emitArrayDecl(elements, elemTy);
							isNullType(fTy) ? "Some(" + builtArr + ")" : builtArr;
						} else {
							emitExpr(f.expr, false);
						}
					case EObjectDecl(subTypeId, subFields):
						usedTargetTy = true;
						var subTy = isNullType(fTy) ? innerNonNull(fTy) : fTy;
						var builtObj = emitObjectDecl(subTypeId, subFields, subTy);
						isNullType(fTy) ? "Some(" + builtObj + ")" : builtObj;
					case _:
						emitExpr(f.expr, false);
				}
			} else {
				emitExpr(f.expr, false);
			};
			if (fTy != null && !usedTargetTy) {
				var fFollow = IrQueries.follow(fTy, symtab);
				var exprIsOpt = isOptionExpr(f.expr);
				var exprIsLocalParam = switch (stripWrap(f.expr).kind) {
					case ELocal(lv): paramVarIds.indexOf(lv.id) >= 0;
					case _: false;
				};
				if (!isNullType(fTy) && exprIsOpt && !isNullLiteral(f.expr)) {
					valText = "(match &" + valText + " { Some(__v) => __v.clone(), None => unreachable!() })";
				}
				var fIsFn = switch (fFollow) {
					case TFn(_, _): true;
					case TNull(inner): switch (IrQueries.follow(inner, symtab)) { case TFn(_, _): true; case _: false; };
					case _: false;
				};
				if (fIsFn && !StringTools.startsWith(valText, "Rc::new(") && !StringTools.startsWith(valText, "Some(Rc::new(")) {
					switch (stripWrap(f.expr).kind) {
						case EFunction(_) | EField(_, _, true):
							imports.require("std::rc::Rc");
							imports.require("std::cell::RefCell");
							var wrappedFn = "Rc::new(RefCell::new(" + valText + "))";
							valText = isNullType(fTy) ? "Some(" + wrappedFn + ")" : wrappedFn;
						case _:
					}
				}
				var exprIsLocalOrField = switch (stripWrap(f.expr).kind) {
					case ELocal(lv): lastUseMoveIds.indexOf(lv.id) < 0;
					case EField(_, _, false): true;
					case _: false;
				};
				if (isStringType(fFollow) && !isNullType(fTy)) {
					if (exprIsLocalParam) {
						imports.requireType("runtime.UString", "UString");
						valText = "UString::from(" + valText + ")";
					} else if (isStaticConstStringExpr(f.expr)) {
						imports.requireType("runtime.UString", "UString");
						valText = valText + ".to_ustring()";
					}
				} else if (isArrayType(fFollow) && !isNullType(fTy) && exprIsLocalParam) {
					valText = valText + ".clone()";
				} else if (isFloatType(fFollow) && !isNullType(fTy) && isIntType(IrQueries.follow(f.expr.ty, symtab))) {
					valText = "(" + valText + ") as f64";
				} else if (isNullType(fTy) && !exprIsOpt && !isNullLiteral(f.expr)) {
					if (isStringType(innerNonNull(fTy)) && exprIsLocalParam) {
						imports.requireType("runtime.UString", "UString");
						valText = "Some(UString::from(" + valText + "))";
					} else {
						var innerVal = (exprIsLocalOrField && !isTypeCopy(innerNonNull(fTy)) && !StringTools.endsWith(valText, ".clone()") && !StringTools.startsWith(valText, "UString::from(") && !StringTools.startsWith(valText, "Rc::new(") && !StringTools.startsWith(valText, "(match ")) ? valText + ".clone()" : valText;
						valText = "Some(" + innerVal + ")";
					}
				}
				if (exprIsLocalOrField && !isTypeCopy(fTy) && !StringTools.endsWith(valText, ".clone()") && !StringTools.startsWith(valText, "UString::from(") && !StringTools.startsWith(valText, "Some(") && !StringTools.startsWith(valText, "(match ")) {
					valText = valText + ".clone()";
				}
				var fIsFn = switch (fFollow) {
					case TFn(_, _): true;
					case TNull(inner): switch (IrQueries.follow(inner, symtab)) { case TFn(_, _): true; case _: false; };
					case _: false;
				};
				if (fIsFn) {
					switch (stripWrap(f.expr).kind) {
						case EFunction(_):
							if (!StringTools.startsWith(valText, "Rc::new(") && !StringTools.startsWith(valText, "Some(Rc::new(")) {
								var bare = StringTools.startsWith(valText, "Some(") && StringTools.endsWith(valText, ")") ? valText.substr(5, valText.length - 6) : valText;
								imports.require("std::rc::Rc");
								imports.require("std::cell::RefCell");
								var wrapped = "Rc::new(RefCell::new(" + bare + "))";
								valText = isNullType(fTy) ? "Some(" + wrapped + ")" : wrapped;
							}
						case _:
					}
				}
			}
			parts.push(RustImports.toSnakeCase(f.name) + ": " + valText);
		}
		return tyName + " { " + parts.join(", ") + " }";
	}

	function findEnumOrStdResult(fullName:String):Null<IrEnumDecl> {
		var en = symtab.findEnum(fullName);
		if (en != null && (!RustType.isStdResultEnum(fullName) || en.ctors.length > 0)) {
			return en;
		}
		if (RustType.isStdResultEnum(fullName)) {
			var emptySpan:bir.IrAst.IrSpan = {fileIdx: 0, start: 0, end: 0, line: 0, col: 0};
			return {
				typeId: -1,
				fullName: "std.Result",
				pack: ["std"],
				name: "Result",
				meta: [],
				metaFlags: 0,
				reprRole: bir.IrTypes.ReprRole.RREnum,
				capFlags: 0,
				typeParams: [],
				ctors: [
					{
						name: "Ok",
						index: 0,
						args: [{id: -1, name: "value", ty: TError, isMutable: false, isInout: false, isCaptured: false, floatRole: bir.IrTypes.FloatRole.FRNone, useMode: bir.IrTypes.UseMode.UMRead, span: emptySpan}],
						ty: TError,
						declOrder: 0,
						span: emptySpan
					},
					{
						name: "Err",
						index: 1,
						args: [{id: -2, name: "error", ty: TError, isMutable: false, isInout: false, isCaptured: false, floatRole: bir.IrTypes.FloatRole.FRNone, useMode: bir.IrTypes.UseMode.UMRead, span: emptySpan}],
						ty: TError,
						declOrder: 1,
						span: emptySpan
					}
				],
				declOrder: 0,
				span: emptySpan
			};
		}
		return null;
	}

	function emitEnumIndex(expr:IrExpr):String {
		var text = emitExpr(expr, false);
		var followed = IrQueries.follow(expr.ty, symtab);
		var isOpt = false;
		switch (followed) {
			case TNull(inner):
				isOpt = true;
				followed = IrQueries.follow(inner, symtab);
			case _:
		}
		if (!isOpt && isOptionExpr(expr)) {
			isOpt = true;
		}
		switch (followed) {
			case TEnum(fullName, _):
				var en = findEnumOrStdResult(fullName);
				if (en != null && en.ctors.length > 0) {
					var enumName = emitTypeExpr(fullName);
					var arms:Array<String> = [];
					var isStdRes = RustType.isStdResultEnum(fullName);
					var i = 0;
					while (i < en.ctors.length) {
						var c = en.ctors[i];
						var wild = isStdRes ? "(..)" : " { .. }";
						var pat = enumName + "::" + RustImports.toUpperCamelCase(c.name) + (c.args.length > 0 ? wild : "");
						arms.push(pat + " => " + Std.string(i));
						i = i + 1;
					}
					if (isOpt) {
						return "match &" + text + " { Some(__e) => match __e { " + arms.join(", ") + " }, None => -1 }";
					}
					return "match &" + text + " { " + arms.join(", ") + " }";
				}
			case _:
		}
		return "std::mem::discriminant(&" + text + ")";
	}

	function isPureSwitchScrutinee(e:IrExpr):Bool {
		return switch (stripWrap(e).kind) {
			case ELocal(_) | EConst(_) | ETypeExpr(_): true;
			case EField(target, _, isStatic): isStatic || isPureSwitchScrutinee(target);
			case _: false;
		};
	}

	function findScrutineeAliasIndex(rendered:String):Int {
		var i = scrutineeAliasRendered.length - 1;
		while (i >= 0) {
			if (scrutineeAliasRendered[i] == rendered) {
				return i;
			}
			i = i - 1;
		}
		return -1;
	}

	function findScrutineeAliasByExpr(expr:IrExpr):Int {
		var i = scrutineeAliasExpr.length - 1;
		while (i >= 0) {
			if (scrutineeAliasExpr[i] == expr || irExprStructSame(scrutineeAliasExpr[i], expr)) {
				return i;
			}
			i = i - 1;
		}
		return -1;
	}

	static function irConstSame(a:IrConst, b:IrConst):Bool {
		return switch [a, b] {
			case [ICInt(x), ICInt(y)]: x == y;
			case [ICFloat(x), ICFloat(y)]: x == y;
			case [ICString(x), ICString(y)]: x == y;
			case [ICBool(x), ICBool(y)]: x == y;
			case [ICNull, ICNull]: true;
			case [ICThis, ICThis]: true;
			case [ICSuper, ICSuper]: true;
			case _: false;
		};
	}

	function irExprStructSame(a:IrExpr, b:IrExpr):Bool {
		if (a == b) return true;
		var sa = stripWrap(a);
		var sb = stripWrap(b);
		if (sa == sb) return true;
		return switch [sa.kind, sb.kind] {
			case [ELocal(va), ELocal(vb)]: va.id == vb.id;
			case [ETypeExpr(na), ETypeExpr(nb)]: na == nb;
			case [EConst(ca), EConst(cb)]: irConstSame(ca, cb);
			case [EField(ta, na, saStatic), EField(tb, nb, sbStatic)]:
				saStatic == sbStatic && na == nb && irExprStructSame(ta, tb);
			case [ECall(ca, aa), ECall(cb, ab)]:
				aa.length == ab.length && irExprStructSame(ca, cb) && {
					var ok = true;
					for (k in 0...aa.length) {
						if (!irExprStructSame(aa[k], ab[k])) { ok = false; break; }
					}
					ok;
				};
			case [ENew(ca, _, aa), ENew(cb, _, ab)]:
				ca == cb && aa.length == ab.length && {
					var ok = true;
					for (k in 0...aa.length) {
						if (!irExprStructSame(aa[k], ab[k])) { ok = false; break; }
					}
					ok;
				};
			case [EArray(ta, ia), EArray(tb, ib)]:
				irExprStructSame(ta, tb) && irExprStructSame(ia, ib);
			case [EArrayDecl(ea), EArrayDecl(eb)]:
				ea.length == eb.length && {
					var ok = true;
					for (k in 0...ea.length) {
						if (!irExprStructSame(ea[k], eb[k])) { ok = false; break; }
					}
					ok;
				};
			case [EBinOp(opa, la, ra), EBinOp(opb, lb, rb)]:
				opa == opb && irExprStructSame(la, lb) && irExprStructSame(ra, rb);
			case [EUnOp(opa, _, ea), EUnOp(opb, _, eb)]:
				opa == opb && irExprStructSame(ea, eb);
			case [ECast(ea, _, _), ECast(eb, _, _)]:
				irExprStructSame(ea, eb);
			case [EBlock(sa), EBlock(sb)]:
				sa.length == sb.length && {
					var ok = true;
					for (k in 0...sa.length) {
						if (!irExprStructSame(sa[k], sb[k])) { ok = false; break; }
					}
					ok;
				};
			case [EIf(ca, ta, ea), EIf(cb, tb, eb)]:
				irExprStructSame(ca, cb) && irExprStructSame(ta, tb) && ((ea == null && eb == null) || (ea != null && eb != null && irExprStructSame(ea, eb)));
			case [ESwitch(sa, casesA, defA, _), ESwitch(sb, casesB, defB, _)]:
				casesA.length == casesB.length
				&& irExprStructSame(sa, sb)
				&& ((defA == null && defB == null) || (defA != null && defB != null && irExprStructSame(defA, defB)))
				&& {
					var ok = true;
					for (k in 0...casesA.length) {
						if (casesA[k].values.length != casesB[k].values.length || !irExprStructSame(casesA[k].body, casesB[k].body)) {
							ok = false; break;
						}
						for (vi in 0...casesA[k].values.length) {
							if (!irExprStructSame(casesA[k].values[vi], casesB[k].values[vi])) { ok = false; break; }
						}
						if (!ok) break;
					}
					ok;
				};
			case [EObjectDecl(_, fa), EObjectDecl(_, fb)]:
				fa.length == fb.length && {
					var ok = true;
					for (k in 0...fa.length) {
						if (fa[k].name != fb[k].name || !irExprStructSame(fa[k].expr, fb[k].expr)) { ok = false; break; }
					}
					ok;
				};
			case [EEnumParameter(ea, enA, cA, iA), EEnumParameter(eb, enB, cB, iB)]:
				enA == enB && cA == cB && iA == iB && irExprStructSame(ea, eb);
			case [EEnumIndex(ea), EEnumIndex(eb)]:
				irExprStructSame(ea, eb);
			case _: false;
		};
	}

	function emitOrPatternEnumArmBody(body:IrExpr, isStmt:Bool, wrapSome:Bool, expectedTy:Null<IrType>, enumFullName:String):String {
		var node = stripWrap(body);
		switch (node.kind) {
			case EBlock(stmts) if (stmts.length >= 2):
				var declLines:Array<String> = [];
				var lastCtorNames:Array<String> = [];
				var idx = 0;
				while (idx < stmts.length) {
					var extraCtors:Array<{ctor:String, idx:Int}> = [];
					var scan = idx;
					while (scan < stmts.length) {
						switch (stripWrap(stmts[scan]).kind) {
							case EEnumParameter(_, pEn, pCtor, pIdx) if (pEn == enumFullName):
								var seen = false;
								for (ec in extraCtors) {
									if (ec.ctor == pCtor) {
										seen = true;
										break;
									}
								}
								if (!seen) {
									extraCtors.push({ctor: pCtor, idx: pIdx});
								}
								scan = scan + 1;
							case _:
								break;
						}
					}
					if ((extraCtors.length == 0 && lastCtorNames.length == 0) || scan >= stmts.length) {
						break;
					}
					var matched = false;
					switch (stripWrap(stmts[scan]).kind) {
						case EVar(v, init) if (init != null):
							switch (stripWrap(init).kind) {
								case EEnumParameter(pExpr, pEn, pCtor, pIdx) if (pEn == enumFullName):
									var allCtors = if (extraCtors.length > 0) {
										extraCtors.copy();
									} else {
										var reused:Array<{ctor:String, idx:Int}> = [];
										for (cn in lastCtorNames) {
											reused.push({ctor: cn, idx: pIdx});
										}
										reused;
									};
									var seen = false;
									for (ec in allCtors) {
										if (ec.ctor == pCtor) {
											seen = true;
											break;
										}
									}
									if (!seen) {
										allCtors.push({ctor: pCtor, idx: pIdx});
									}
									lastCtorNames = [];
									for (ac in allCtors) {
										lastCtorNames.push(ac.ctor);
									}
									var vName = localName(v);
									reserveName(vName);
									var isMut = v.isMutable || mutatedIds.indexOf(v.id) >= 0 || reassignedLocals.indexOf(v.id) >= 0;
									var mutKw = isMut ? "mut " : "";
									declLines.push("let " + mutKw + vName + " = " + emitEnumParameterMulti(pExpr, pEn, allCtors) + ";");
									idx = scan + 1;
									matched = true;
								case _:
							}
						case _:
					}
					if (!matched) {
						break;
					}
				}
				if (declLines.length > 0) {
					var restStmts:Array<IrExpr> = [];
					var ri = idx;
					while (ri < stmts.length) {
						restStmts.push(stmts[ri]);
						ri = ri + 1;
					}
					var restBlock:IrExpr = {
						kind: EBlock(restStmts),
						ty: body.ty,
						span: body.span,
						useMode: body.useMode,
						floatRole: body.floatRole
					};
					var inner = emitBlockLines(restBlock, !isStmt, expectedTy);
					var combined:Array<String> = [];
					for (dl in declLines) {
						combined.push(dl);
					}
					for (ln in inner) {
						combined.push(ln);
					}
					var alreadyOpt = !isStmt && expectedTy != null && isNullType(expectedTy);
					if (wrapSome && !alreadyOpt && combined.length > 0 && restStmts.length > 0) {
						var lastIdx = combined.length - 1;
						var lastLine = combined[lastIdx];
						var lastNode = stripWrap(restStmts[restStmts.length - 1]);
						var trimmedLast = StringTools.trim(lastLine);
						if (!isNullLiteral(lastNode) && trimmedLast != "None" && !StringTools.startsWith(trimmedLast, "Some(") && !StringTools.endsWith(lastLine, ";") && !StringTools.startsWith(trimmedLast, "return ") && !isOptionExpr(lastNode)) {
							combined[lastIdx] = "Some(" + lastLine + ")";
						}
					}
					return "{\n" + indentLines(combined, "    ") + "\n}";
				}
			case _:
		}
		return emitSwitchArmBody(body, isStmt, wrapSome, expectedTy);
	}

	function emitEnumParameterMulti(expr:IrExpr, enumFullName:String, ctorEntries:Array<{ctor:String, idx:Int}>):String {
		var text = "";
		if (scrutineeAliasExpr.length > 0) {
			var aliasIdx = findScrutineeAliasByExpr(expr);
			if (aliasIdx < 0) {
				var rawText = emitExpr(expr, false);
				aliasIdx = findScrutineeAliasIndex(rawText);
			}
			if (aliasIdx >= 0) {
				var aliasName = scrutineeAliasName[aliasIdx];
				text = scrutineeAliasIsOpt[aliasIdx]
					? "(match " + aliasName + " { Some(__v) => __v.clone(), None => unreachable!() })"
					: aliasName;
			}
		}
		if (text.length == 0) {
			text = emitNonOptionOperand(expr);
		}
		var enumName = emitTypeExpr(enumFullName);
		var binder = "__p" + matchBindDepth;
		matchBindDepth = matchBindDepth + 1;
		var en = symtab.findEnum(enumFullName);
		var arms:Array<String> = [];
		for (entry in ctorEntries) {
			var ctorName = entry.ctor;
			var paramIndex = entry.idx;
			var ctor = RustImports.toUpperCamelCase(ctorName);
			var matchedCtor:Null<bir.IrAst.IrEnumCtor> = null;
			if (en != null) {
				for (c in en.ctors) {
					if (c.name == ctorName) {
						matchedCtor = c;
						break;
					}
				}
			}
			if (matchedCtor != null && paramIndex >= 0 && paramIndex < matchedCtor.args.length) {
				var fArg = matchedCtor.args[paramIndex];
				var fieldName = RustImports.toSnakeCase(fArg.name);
				var rest = matchedCtor.args.length > 1 ? ", .." : "";
				var bodyExpr = if (en != null && types.isBoxedEnumField(fArg.ty, en)) {
					"(**" + binder + ").clone()";
				} else if (en != null && types.isOptionBoxedEnumField(fArg.ty, en)) {
					if (ctorEntries.length > 1) {
						"match " + binder + " { Some(ref __b) => (**__b).clone(), None => unreachable!() }";
					} else {
						binder + ".as_ref().map(|__b| (**__b).clone())";
					}
				} else if (isTypeCopy(fArg.ty)) {
					"*" + binder;
				} else {
					binder + ".clone()";
				};
				arms.push(enumName + "::" + ctor + " { " + fieldName + ": ref " + binder + rest + " } => " + bodyExpr);
			} else {
				arms.push(enumName + "::" + ctor + "(ref " + binder + ") => " + binder + ".clone()");
			}
		}
		matchBindDepth = matchBindDepth - 1;
		arms.push("_ => unreachable!()");
		var matchText = text;
		if (StringTools.endsWith(matchText, ".clone()") && matchText.indexOf(".borrow(") < 0 && matchText.indexOf(".borrow_mut(") < 0) {
			matchText = "&" + matchText.substr(0, matchText.length - 8);
		}
		return "match " + matchText + " { " + arms.join(", ") + " }";
	}

	function emitEnumParameter(expr:IrExpr, enumFullName:String, ctorName:String, paramIndex:Int, ty:IrType):String {
		return emitEnumParameterMulti(expr, enumFullName, [{ctor: ctorName, idx: paramIndex}]);
	}

	function emitPattern(v:IrExpr, subjTy:IrType):String {
		var node = stripWrap(v);
		return switch (node.kind) {
			case EConst(ICNull): "None";
			case EConst(c): emitConst(c, node.ty);
			case EField(target, ctorName, true):
				var enumFullName:Null<String> = null;
				var enumName = switch (stripWrap(target).kind) {
					case ETypeExpr(fn):
						enumFullName = fn;
						emitTypeExpr(fn);
					case _:
						emitExpr(target, false);
				};
				if (enumName == "Result" && (ctorName == "Ok" || ctorName == "Err")) {
					ctorName + "(_)";
				} else {
					var vName = enumName + "::" + RustImports.toUpperCamelCase(ctorName);
					if (enumFullName != null) {
						var en = symtab.findEnum(enumFullName);
						if (en != null) {
							for (c in en.ctors) {
								if (c.name == ctorName && c.args.length > 0) {
									return vName + " { .. }";
								}
							}
						}
					}
					vName;
				}
			case ECall(callee, args):
				var enumFullName:Null<String> = null;
				var callCtorName:Null<String> = null;
				var head = switch (stripWrap(callee).kind) {
					case EField(target, ctorName, true):
						callCtorName = ctorName;
						var enumName = switch (stripWrap(target).kind) {
							case ETypeExpr(fn):
								enumFullName = fn;
								emitTypeExpr(fn);
							case _:
								emitExpr(target, false);
						};
						if (enumName == "Result" && (ctorName == "Ok" || ctorName == "Err")) {
							ctorName;
						} else {
							enumName + "::" + RustImports.toUpperCamelCase(ctorName);
						}
					case _:
						emitExpr(callee, false);
				};
				if (enumFullName != null && callCtorName != null && head != "Ok" && head != "Err") {
					var en = symtab.findEnum(enumFullName);
					if (en != null) {
						for (c in en.ctors) {
							if (c.name == callCtorName) {
								if (c.args.length == 0) {
									return head;
								}
								var fp:Array<String> = [];
								var ai = 0;
								while (ai < args.length && ai < c.args.length) {
									var pName = switch (stripWrap(args[ai]).kind) {
										case ELocal(lv): localName(lv);
										case _: "_";
									};
									fp.push(RustImports.toSnakeCase(c.args[ai].name) + ": " + pName);
									ai = ai + 1;
								}
								if (ai < c.args.length) {
									fp.push("..");
								}
								return head + " { " + fp.join(", ") + " }";
							}
						}
					}
				}
				var argPats:Array<String> = [];
				for (a in args) {
					argPats.push(switch (stripWrap(a).kind) {
						case ELocal(lv): localName(lv);
						case _: "_";
					});
				}
				head + "(" + argPats.join(", ") + ")";
			case ELocal(lv):
				localName(lv);
			case _:
				emitExpr(v, false);
		};
	}

	static function wrapCastOperand(text:String):String {
		if ((text.indexOf(" as ") >= 0 || StringTools.startsWith(text, "match ") || StringTools.startsWith(text, "{")) && !(StringTools.startsWith(text, "(") && StringTools.endsWith(text, ")"))) {
			return "(" + text + ")";
		}
		return text;
	}

	function emitCondition(cond:IrExpr):String {
		var text = emitExpr(cond, false);
		if (isOptionExpr(cond) && !isNullLiteral(cond)) {
			return "matches!(" + text + ", Some(true))";
		}
		if (StringTools.startsWith(text, "(") && StringTools.endsWith(text, ")")) {
			return text;
		}
		return text;
	}

	function anonFieldsOf(ty:IrType):Null<Array<bir.IrTypes.IrAnonField>> {
		return switch (IrQueries.follow(ty, symtab)) {
			case TAnon(_, afs): afs;
			case _:
				switch (ty) {
					case TTypedef(_, _, _, TAnon(_, afs)): afs;
					case _: null;
				}
		};
	}

	function coerceExpr(e:IrExpr, targetTy:IrType):String {
		var node = stripWrap(e);
		var targetIsNull = isNullType(targetTy);
		var innerTargetTy = targetIsNull ? innerNonNull(targetTy) : targetTy;
		switch (node.kind) {
			case EIf(cond, thenB, elseB) if (elseB != null):
				return emitIf(cond, thenB, elseB, false, targetTy, !targetIsNull);
			case ESwitch(subj, cases, def, _):
				return emitSwitch(subj, cases, def, false, targetTy);
			case EBlock(_):
				var blkLines = emitBlockLines(e, true, targetTy);
				return "{\n" + indentLines(blkLines, "    ") + "\n}";
			case EObjectDecl(typeId, fields):
				var tgtFields = anonFieldsOf(innerTargetTy);
				if (tgtFields != null && tgtFields.length > 0) {
					var tgtName = types.of(innerTargetTy);
					var srcName = types.of(node.ty);
					if (tgtName != srcName && tgtName.length > 0) {
						var built = emitObjectDecl(typeId, fields, innerTargetTy);
						return targetIsNull ? "Some(" + built + ")" : built;
					}
				}
			case EArrayDecl(elements):
				var elemTy = arrayElemTypeOf(innerTargetTy);
				if (elemTy != null) {
					var builtArr = emitArrayDecl(elements, elemTy);
					if (isReadOnlyArrayType(innerTargetTy)) {
						imports.requireType("std.ReadOnlyArray", "SharedSlice");
						builtArr = "SharedSlice::from_vec(" + builtArr + ")";
					}
					return targetIsNull ? "Some(" + builtArr + ")" : builtArr;
				}
			case _:
		}
		var text = emitExpr(e, false);
		var isLocalParam = switch (stripWrap(e).kind) {
			case ELocal(v): paramVarIds.indexOf(v.id) >= 0;
			case _: false;
		};
		var tFollow = IrQueries.follow(targetTy, symtab);
		var isFnTarget = switch (tFollow) {
			case TFn(_, _): true;
			case TNull(inner): switch (IrQueries.follow(inner, symtab)) { case TFn(_, _): true; case _: false; };
			case _: false;
		};
		if (isFnTarget) {
			switch (node.kind) {
				case EFunction(_) | EField(_, _, true):
					if (!StringTools.startsWith(text, "Rc::new(") && !StringTools.startsWith(text, "Some(Rc::new(")) {
						imports.require("std::rc::Rc");
						imports.require("std::cell::RefCell");
						var wrapped = "Rc::new(RefCell::new(" + text + "))";
						return isNullType(targetTy) ? "Some(" + wrapped + ")" : wrapped;
					}
				case _:
			}
		}
		if (isNullType(targetTy) && !isOptionExpr(e) && !isNullLiteral(e)) {
			var optProj = tryCoerceAnonStruct(e, innerTargetTy, text, false);
			if (optProj != null) {
				return "Some(" + optProj + ")";
			}
			if (isStringType(innerNonNull(targetTy))) {
				if (isLocalParam) {
					imports.requireType("runtime.UString", "UString");
					return "Some(UString::from(" + text + "))";
				}
				if (isStaticConstStringExpr(e)) {
					imports.requireType("runtime.UString", "UString");
					return "Some(" + text + ".to_ustring())";
				}
			}
			if (isFloatType(innerNonNull(targetTy)) && isIntType(e.ty)) {
				return "Some(" + RustConversions.intToFloat(text) + ")";
			}
			if (isReadOnlyArrayType(innerNonNull(targetTy))) {
				if (StringTools.startsWith(text, "vec![") || (isArrayType(e.ty) && !isReadOnlyArrayType(e.ty) && !isNullType(e.ty))) {
					imports.requireType("std.ReadOnlyArray", "SharedSlice");
					var optVecExpr = if (isLocalParam && !StringTools.endsWith(text, ".clone()") && !StringTools.startsWith(text, "vec![")) {
						text + ".to_vec()";
					} else {
						text;
					};
					return "Some(SharedSlice::from_vec(" + optVecExpr + "))";
				}
				if (isReadOnlyArrayType(e.ty) && !isNullType(e.ty) && !StringTools.startsWith(text, "SharedSlice::")
					&& (isLocalParam || StringTools.endsWith(text, ".as_slice()"))) {
					var isEscapingRoParam = switch (stripWrap(e).kind) {
						case ELocal(lv): escapingReadOnlyArrayParamIds.indexOf(lv.id) >= 0;
						case _: false;
					};
					if (isEscapingRoParam) {
						return "Some(" + (StringTools.endsWith(text, ".clone()") ? text : text + ".clone()") + ")";
					}
					imports.requireType("std.ReadOnlyArray", "SharedSlice");
					var sliceBase = StringTools.endsWith(text, ".clone()") ? text.substr(0, text.length - 8) : text;
					return "Some(SharedSlice::from_vec(" + sliceBase + ".to_vec()))";
				}
			}
			if (isArrayType(innerNonNull(targetTy)) && !isReadOnlyArrayType(innerNonNull(targetTy)) && !isNullType(e.ty)) {
				if (isReadOnlyArrayType(e.ty) || StringTools.endsWith(text, ".as_slice()")) {
					return "Some(" + text + ".to_vec())";
				}
			}
			switch (IrQueries.follow(innerNonNull(targetTy), symtab)) {
				case TInterface(optIfaceFull, _):
					var optSrcFollow = IrQueries.follow(isNullType(e.ty) ? innerNonNull(e.ty) : e.ty, symtab);
					var optSrcIsSame = switch (optSrcFollow) {
						case TInterface(sf, _): sf == optIfaceFull;
						case _: false;
					};
					var optSrcInnerIsSame = switch (stripWrap(e).kind) {
						case ECast(innerCast, _, _):
							switch (IrQueries.follow(innerNonNull(innerCast.ty), symtab)) {
								case TInterface(sf, _): sf == optIfaceFull;
								case _: false;
							}
						case EBlock(bStmts) if (bStmts.length > 0):
							var hasResultOk = text.indexOf("Result::Ok") >= 0 && text.indexOf("as Rc<RefCell<dyn ") < 0;
							hasResultOk ? false : optSrcIsSame;
						case _:
							var hasResultOk2 = text.indexOf("Result::Ok") >= 0 && text.indexOf("as Rc<RefCell<dyn ") < 0;
							hasResultOk2 ? false : optSrcIsSame;
					};
					if ((!optSrcIsSame || !optSrcInnerIsSame) && text != "()" && text != "None" && !StringTools.endsWith(text, ">>")) {
						var optIfaceDecl = symtab.findClass(optIfaceFull);
						if (optIfaceDecl != null) {
							var optIfaceMod = types.moduleOf(optIfaceFull);
							if (optIfaceMod.length > 0 && optIfaceMod != imports.selfModule) {
								imports.requireType(optIfaceMod, optIfaceDecl.name);
							}
							var optIfaceRust = RustImports.declarationName(optIfaceMod, optIfaceDecl.name);
							var optSrcRust = types.of(isNullType(e.ty) ? innerNonNull(e.ty) : e.ty, false);
							var isResultValueBlock = text.indexOf("Result::Ok") >= 0 && text.indexOf("as Rc<RefCell<dyn ") < 0;
							imports.require("std::rc::Rc");
							imports.require("std::cell::RefCell");
							if (StringTools.startsWith(optSrcRust, "Rc<RefCell<") && !isResultValueBlock) {
								return "Some(" + text + " as Rc<RefCell<dyn " + optIfaceRust + ">>)";
							}
							return "Some(Rc::new(RefCell::new(" + text + ")) as Rc<RefCell<dyn " + optIfaceRust + ">>)";
						}
					}
				case _:
			}
			var optTargetRust = types.of(innerNonNull(targetTy), false);
			var optSrcRustCheck = types.of(isNullType(e.ty) ? innerNonNull(e.ty) : e.ty, false);
			if (StringTools.startsWith(optTargetRust, "Rc<RefCell<") && !StringTools.startsWith(optSrcRustCheck, "Rc<RefCell<") && !StringTools.startsWith(StringTools.trim(text), "return ") && text != "()" && text != "None") {
				imports.require("std::rc::Rc");
				imports.require("std::cell::RefCell");
				return "Some(Rc::new(RefCell::new(" + text + ")))";
			}
			var isLocalNonCopy = switch (stripWrap(e).kind) {
				case ELocal(_): !isTypeCopy(innerNonNull(targetTy));
				case _: false;
			};
			if (isLocalNonCopy && !StringTools.endsWith(text, ".clone()")) {
				return "Some(" + text + ".clone())";
			}
			return "Some(" + text + ")";
		}
		if (isNullType(targetTy) && isOptionExpr(e) && !isNullLiteral(e)) {
			if (isReadOnlyArrayType(innerNonNull(targetTy)) && isArrayType(innerNonNull(e.ty)) && !isReadOnlyArrayType(innerNonNull(e.ty))) {
				imports.requireType("std.ReadOnlyArray", "SharedSlice");
				var optBase = StringTools.endsWith(text, ".clone()") ? text.substr(0, text.length - 8) : text;
				return optBase + ".as_ref().map(|__v| SharedSlice::from_vec(__v.clone()))";
			}
		}
		if (isNullType(targetTy) && isOptionExpr(e) && !isNullLiteral(e)) {
			var optInnerTarget = innerNonNull(targetTy);
			switch (optInnerTarget) {
				case TAbstract(absFullName, _, underlying):
					var absDecl = view.getAbstract(absFullName);
					if (absDecl == null) absDecl = symtab.findAbstract(absFullName);
					if (absDecl != null && RustType.isValueTypeAbstract(absDecl)) {
						var srcInner = isNullType(e.ty) ? innerNonNull(e.ty) : e.ty;
						var srcIsSameAbs = switch (srcInner) {
							case TAbstract(sn, _, _): sn == absFullName;
							case _: false;
						};
						if (!srcIsSameAbs && (isFloatType(underlying) && isFloatType(srcInner) || isIntType(underlying) && isIntType(srcInner))) {
							var absMod = types.moduleOf(absFullName);
							if (absMod.length > 0 && absMod != imports.selfModule) {
								imports.requireType(absMod, absDecl.name);
							}
							var absName = RustImports.declarationName(absMod, absDecl.name);
							return text + ".map(" + absName + ")";
						}
					}
				case _:
			}
		}
		if (!isNullType(targetTy) && isNullLiteral(e)) {
			switch (tFollow) {
				case TEnum(enumFull, _):
					var enDecl = symtab.findEnum(enumFull);
					if (enDecl != null && enDecl.ctors != null) {
						var nullCtor:Null<String> = null;
						var ci = 0;
						while (ci < enDecl.ctors.length) {
							var c = enDecl.ctors[ci];
							if ((c.args == null || c.args.length == 0) && StringTools.endsWith(c.name.toLowerCase(), "null")) {
								nullCtor = c.name;
								break;
							}
							ci = ci + 1;
						}
						if (nullCtor != null) {
							var enMod = types.moduleOf(enumFull);
							if (enMod.length > 0 && enMod != imports.selfModule) {
								imports.requireType(enMod, enDecl.name);
							}
							return RustImports.declarationName(enMod, enDecl.name) + "::" + RustImports.toUpperCamelCase(nullCtor);
						}
					}
				case _:
			}
		}
		if (!isNullType(targetTy) && !isErrorType(targetTy) && isOptionExpr(e) && !isNullLiteral(e)) {
			var noneExpr:Null<String> = null;
			switch (stripWrap(e).kind) {
				case ELocal(lv): noneExpr = lookupParamDefault(lv.id);
				case _:
			}
			if (noneExpr == "None") {
				noneExpr = null;
			}
			text = "(match &" + text + " { Some(__v) => __v.clone(), None => " + (noneExpr != null ? noneExpr : "unreachable!()") + " })";
		}
		if (!RustType.isStdResultType(targetTy, symtab) && (StringTools.startsWith(text, "Fs::read_text(") || StringTools.startsWith(text, "Fs::read_dir(")) && !StringTools.endsWith(text, ".unwrap_or_default()")) {
			text = text + ".unwrap_or_default()";
		}
		if (!isNullType(targetTy)) {
			switch (tFollow) {
				case TInterface(reqIfaceFull, _):
					var reqSrcFollow = IrQueries.follow(isNullType(e.ty) ? innerNonNull(e.ty) : e.ty, symtab);
					var reqSrcIsSame = switch (reqSrcFollow) {
						case TInterface(sf, _): sf == reqIfaceFull;
						case _: false;
					};
					var reqSrcInnerIsSame = switch (stripWrap(e).kind) {
						case ECast(innerCast, _, _):
							switch (IrQueries.follow(innerNonNull(innerCast.ty), symtab)) {
								case TInterface(sf, _): sf == reqIfaceFull;
								case _: false;
							}
						case _: reqSrcIsSame;
					};
					var trimmedText = StringTools.trim(text);
					var isReturnExpr = StringTools.startsWith(trimmedText, "return ");
					if ((!reqSrcIsSame || !reqSrcInnerIsSame) && !isReturnExpr && text != "()" && text != "None" && !StringTools.endsWith(text, ">>")) {
						var reqIfaceDecl = symtab.findClass(reqIfaceFull);
						if (reqIfaceDecl != null) {
							var reqIfaceMod = types.moduleOf(reqIfaceFull);
							if (reqIfaceMod.length > 0 && reqIfaceMod != imports.selfModule) {
								imports.requireType(reqIfaceMod, reqIfaceDecl.name);
							}
							var reqIfaceRust = RustImports.declarationName(reqIfaceMod, reqIfaceDecl.name);
							var reqSrcRust = types.of(isNullType(e.ty) ? innerNonNull(e.ty) : e.ty, false);
							imports.require("std::rc::Rc");
							imports.require("std::cell::RefCell");
							if (StringTools.startsWith(reqSrcRust, "Rc<RefCell<")) {
								return text + " as Rc<RefCell<dyn " + reqIfaceRust + ">>";
							}
							return "Rc::new(RefCell::new(" + text + ")) as Rc<RefCell<dyn " + reqIfaceRust + ">>";
						}
					}
				case _:
			}
		}
		if (isFloatType(targetTy) && isIntType(e.ty)) {
			return RustConversions.intToFloat(text);
		}
		if (!targetIsNull && isHashMapType(targetTy) && isHashMapType(e.ty)) {
			var tMapParams = switch (tFollow) {
				case TClass(_, ps) if (ps.length == 2): ps;
				case TAbstract(_, ps, _) if (ps.length == 2): ps;
				case _: null;
			};
			var sMapParams = switch (IrQueries.follow(e.ty, symtab)) {
				case TClass(_, ps) if (ps.length == 2): ps;
				case TAbstract(_, ps, _) if (ps.length == 2): ps;
				case _: null;
			};
			if (tMapParams != null && sMapParams != null && isReadOnlyArrayType(tMapParams[1]) && isArrayType(sMapParams[1]) && !isReadOnlyArrayType(sMapParams[1])) {
				imports.requireType("std.ReadOnlyArray", "SharedSlice");
				return text + ".into_iter().map(|(__k, __v)| (__k, SharedSlice::from_vec(__v))).collect()";
			}
		}
		if (!targetIsNull) {
			var absTarget = switch (innerNonNull(targetTy)) {
				case TAbstract(n, _, _): innerNonNull(targetTy);
				case _: tFollow;
			};
			switch (absTarget) {
				case TAbstract(absFullName, _, _):
					var absDecl = view.getAbstract(absFullName);
					if (absDecl == null) absDecl = symtab.findAbstract(absFullName);
					if (absDecl != null && RustType.isValueTypeAbstract(absDecl) && text.indexOf("let mut this") >= 0) {
						var absMod = types.moduleOf(absFullName);
						if (absMod.length > 0 && absMod != imports.selfModule) {
							imports.requireType(absMod, absDecl.name);
						}
						return RustImports.declarationName(absMod, absDecl.name) + "(" + text + ")";
					}
				case _:
			}
		}
		if (isStringType(tFollow) && !isNullType(targetTy)) {
			if (isLocalParam && !isNullType(e.ty)) {
				imports.requireType("runtime.UString", "UString");
				return "UString::from(" + text + ")";
			}
			if (isStaticConstStringExpr(e)) {
				imports.requireType("runtime.UString", "UString");
				return text + ".to_ustring()";
			}
		}
		if (isReadOnlyArrayType(targetTy)) {
			if (StringTools.startsWith(text, "vec![") || (isArrayType(e.ty) && !isReadOnlyArrayType(e.ty) && !isNullType(e.ty))) {
				imports.requireType("std.ReadOnlyArray", "SharedSlice");
				var isBareVecLocal = !isLocalParam && switch (stripWrap(e).kind) {
					case ELocal(lv): lastUseMoveIds.indexOf(lv.id) < 0;
					case _: false;
				};
				var vecExpr = if (isLocalParam && !StringTools.endsWith(text, ".clone()") && !StringTools.startsWith(text, "vec![")) {
					text + ".to_vec()";
				} else if (isBareVecLocal && !StringTools.endsWith(text, ".clone()") && !StringTools.startsWith(text, "vec![")) {
					text + ".clone()";
				} else {
					text;
				};
				return "SharedSlice::from_vec(" + vecExpr + ")";
			}
			if (isReadOnlyArrayType(e.ty) && !isNullType(e.ty) && !StringTools.startsWith(text, "SharedSlice::")
				&& (isLocalParam || StringTools.endsWith(text, ".as_slice()"))) {
				var isEscapingRoParam = switch (stripWrap(e).kind) {
					case ELocal(lv): escapingReadOnlyArrayParamIds.indexOf(lv.id) >= 0;
					case _: false;
				};
				if (isEscapingRoParam) {
					return StringTools.endsWith(text, ".clone()") ? text : text + ".clone()";
				}
				imports.requireType("std.ReadOnlyArray", "SharedSlice");
				return "SharedSlice::from_vec(" + text + ".to_vec())";
			}
		}
		if (isArrayType(targetTy) && !isReadOnlyArrayType(targetTy) && !isNullType(e.ty)) {
			if (isReadOnlyArrayType(e.ty) || StringTools.endsWith(text, ".as_slice()")) {
				return text + ".to_vec()";
			}
			if (isLocalParam) {
				return text + ".clone()";
			}
		}
		if (text == "self" && !currentFunctionIsStatic && !isNullType(targetTy) && !isTypeCopy(targetTy)) {
			return "self.clone()";
		}
		var isBareNonCopyLocal = switch (node.kind) {
			case ELocal(lv): !isTypeCopy(targetTy) && !isTypeCopy(e.ty) && paramVarIds.indexOf(lv.id) < 0 && lastUseMoveIds.indexOf(lv.id) < 0;
			case _: false;
		};
		if (isBareNonCopyLocal && !StringTools.endsWith(text, ".clone()") && !StringTools.startsWith(text, "UString::from(") && !StringTools.startsWith(text, "Some(") && !StringTools.startsWith(text, "(match ")) {
			return text + ".clone()";
		}
		if (!isTypeCopy(targetTy) && text.indexOf(".borrow().") >= 0 && !StringTools.endsWith(text, ".clone()")) {
			return text + ".clone()";
		}
		if (!targetIsNull) {
			var tgtAnon = anonFieldsOf(innerTargetTy);
			var srcAnon = anonFieldsOf(isNullType(e.ty) ? innerNonNull(e.ty) : e.ty);
			if (tgtAnon != null && srcAnon != null && tgtAnon.length > 0) {
				var tgtTyName = types.of(innerTargetTy);
				var srcTyName = types.of(isNullType(e.ty) ? innerNonNull(e.ty) : e.ty);
				if (tgtTyName != srcTyName && tgtTyName.length > 0) {
					var allPresent = true;
					for (tf in tgtAnon) {
						var foundField = false;
						for (sf in srcAnon) {
							if (sf.name == tf.name) {
								foundField = true;
								break;
							}
						}
						if (!foundField) {
							allPresent = false;
							break;
						}
					}
					if (allPresent) {
						var projParts:Array<String> = [];
						for (tf in tgtAnon) {
							var fSnake = RustImports.toSnakeCase(tf.name);
							var fExpr = "__o." + fSnake + (isTypeCopy(tf.ty) ? "" : ".clone()");
							projParts.push(fSnake + ": " + fExpr);
						}
						return "{ let __o = " + text + "; " + tgtTyName + " { " + projParts.join(", ") + " } }";
					}
				}
			}
		}
		return text;
	}

	// ------------------------------------------------------------------
	// DeadInitializerMatchFusion integration
	// ------------------------------------------------------------------

	function isDeadInitVar(e:IrExpr):Bool {
		return switch (stripWrap(e).kind) {
			case EVar(v, init):
				init != null && isSimpleDefaultInit(init);
			case _: false;
		};
	}

	function isSimpleDefaultInit(init:IrExpr):Bool {
		return switch (stripWrap(init).kind) {
			case EConst(ICInt(0)) | EConst(ICBool(false)) | EConst(ICNull) | EConst(ICString("")): true;
			case _: false;
		};
	}

	function tryFuseDeadInitMatch(varStmt:IrExpr, nextStmt:IrExpr):Null<String> {
		var v:Null<IrVar> = null;
		switch (stripWrap(varStmt).kind) {
			case EVar(local, _): v = local;
			case _: return null;
		}
		if (v == null) {
			return null;
		}
		switch (stripWrap(nextStmt).kind) {
			case ESwitch(subj, cases, def, _):
				if (cases.length == 0) {
					return null;
				}
				var armTexts:Array<String> = [];
				for (c in cases) {
					var assigned = extractSingleAssignTo(c.body, v.id);
					if (assigned == null) {
						return null;
					}
					armTexts.push(emitExpr(assigned, false));
				}
				var defText:Null<String> = null;
				if (def != null) {
					var dAssigned = extractSingleAssignTo(def, v.id);
					if (dAssigned == null) {
						return null;
					}
					defText = emitExpr(dAssigned, false);
				}
				var patTexts:Array<String> = [];
				for (c in cases) {
					var ps:Array<String> = [];
					for (pv in c.values) {
						ps.push(emitPattern(pv, subj.ty));
					}
					patTexts.push(ps.join(" | "));
				}
				var arms:Array<String> = [];
				var i = 0;
				while (i < cases.length) {
					arms.push("    " + patTexts[i] + " => " + armTexts[i] + ",");
					i = i + 1;
				}
				if (defText != null) {
					arms.push("    _ => " + defText + ",");
				} else if (!isExhaustiveType(subj.ty)) {
					return null;
				}
				var vName = localName(v);
				var mutKw = v.isMutable ? "mut " : "";
				var matchText = "match " + emitExpr(subj, false) + " {\n" + arms.join("\n") + "\n}";
				return "let " + mutKw + vName + " = " + matchText + ";";
			case _:
				return null;
		}
	}

	function extractSingleAssignTo(body:IrExpr, targetId:Int):Null<IrExpr> {
		var node = stripWrap(body);
		var target = switch (node.kind) {
			case EBlock(stmts) if (stmts.length == 1): stripWrap(stmts[0]);
			case _: node;
		};
		return switch (target.kind) {
			case EBinOp(BOAssign, lhs, rhs):
				switch (stripWrap(lhs).kind) {
					case ELocal(lv) if (lv.id == targetId): rhs;
					case _: null;
				}
			case _: null;
		};
	}

	// ------------------------------------------------------------------
	// Host interface & predicate helpers
	// ------------------------------------------------------------------

	public function stripWrap(e:IrExpr):IrExpr {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case EMeta(_, inner):
					cur = inner;
				case _:
					return cur;
			}
		}
	}

	public function isNullType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, symtab)) {
			case TNull(_): true;
			case _: false;
		};
	}

	public function getNullInnerType(ty:IrType):IrType {
		return switch (IrQueries.follow(ty, symtab)) {
			case TNull(inner): inner;
			case other: other;
		};
	}

	public function isOwnedVecType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, symtab)) {
			case TClass(fullName, _): fullName == "Array";
			case _: false;
		};
	}

	public function isReadOnlyArrayType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, symtab)) {
			case TClass(fullName, _): fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray";
			case TAbstract(fullName, _, _): fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray";
			case _: false;
		};
	}

	public function isArrayType(ty:IrType):Bool {
		return isOwnedVecType(ty) || isReadOnlyArrayType(ty);
	}

	public function isBytesType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, symtab)) {
			case TClass(fullName, _): fullName == "haxe.io.Bytes" || fullName == "Bytes";
			case TAbstract(fullName, _, _): fullName == "haxe.io.Bytes" || fullName == "Bytes";
			case _: false;
		};
	}

	public function isBytesBufferType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, symtab)) {
			case TClass(fullName, _): fullName == "haxe.io.BytesBuffer" || fullName == "BytesBuffer";
			case TAbstract(fullName, _, _): fullName == "haxe.io.BytesBuffer" || fullName == "BytesBuffer";
			case _: false;
		};
	}

	public function isHashMapType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, symtab)) {
			case TClass(fullName, _):
				fullName == "std.HashMap" || fullName == "HashMap"
				|| fullName == "haxe.ds.Map" || fullName == "Map" || fullName == "std.Map"
				|| fullName == "haxe.ds.IntMap" || fullName == "haxe.ds.StringMap" || fullName == "haxe.ds.ObjectMap";
			case TAbstract(fullName, _, _):
				fullName == "std.HashMap" || fullName == "HashMap"
				|| fullName == "haxe.ds.Map" || fullName == "Map" || fullName == "std.Map"
				|| fullName == "haxe.ds.IntMap" || fullName == "haxe.ds.StringMap" || fullName == "haxe.ds.ObjectMap";
			case _: false;
		};
	}

	public function isIntType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, symtab)) {
			case TInt(_): true;
			case _: false;
		};
	}

	public function isFloatType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, symtab)) {
			case TFloat(_): true;
			case _: false;
		};
	}

	public function isStringType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, symtab)) {
			case TString: true;
			case TAbstract(fullName, _, underlying):
				if (fullName == "Null" || fullName == "StdTypes.Null") {
					false;
				} else {
					var absDecl = symtab.findAbstract(fullName);
					if (absDecl != null && RustType.isValueTypeAbstract(absDecl)) {
						false;
					} else {
						isStringType(underlying);
					}
				}
			case _: false;
		};
	}

	public function isVoidType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, symtab)) {
			case TVoid: true;
			case _: false;
		};
	}

	static function binOpPrecedence(op:IrBinOp):Int {
		return switch (op) {
			case BOBoolOr: 1;
			case BOBoolAnd: 2;
			case BOEq | BONotEq | BOLt | BOLtEq | BOGt | BOGtEq: 3;
			case BOOr: 4;
			case BOXor: 5;
			case BOAnd: 6;
			case BOShl | BOShr | BOUShr: 7;
			case BOAdd | BOSub: 8;
			case BOMul | BODiv | BOMod: 9;
			case _: 0;
		};
	}

	function wrapBinOpOperand(e:IrExpr, text:String, parentPrec:Int, isRight:Bool, isAssoc:Bool):String {
		return switch (stripWrap(e).kind) {
			case EBinOp(childOp, _, _):
				var childPrec = binOpPrecedence(childOp);
				if (childPrec > 0 && (childPrec < parentPrec || (childPrec == parentPrec && isRight && !isAssoc))) {
					"(" + text + ")";
				} else {
					text;
				}
			case EIf(_, _, _) | ESwitch(_, _, _, _) | ETry(_, _) | EBlock(_):
				"(" + text + ")";
			case _ if (StringTools.startsWith(text, "if ") || StringTools.startsWith(text, "match ")):
				"(" + text + ")";
			case _: text;
		};
	}

	function emitBitwiseOperand(e:IrExpr):String {
		var text = emitNonOptionOperand(e);
		var needsWrap = text.indexOf(" as ") >= 0 || StringTools.startsWith(text, "{") || StringTools.startsWith(text, "if ") || StringTools.startsWith(text, "match ");
		return switch (stripWrap(e).kind) {
			case EBinOp(_, _, _) | EIf(_, _, _) | ESwitch(_, _, _, _) | ETry(_, _) | EBlock(_): "(" + text + ")";
			case _ if (needsWrap): "(" + text + ")";
			case _: text;
		};
	}

	public function isTypeCopy(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, symtab)) {
			case TInt(_) | TFloat(_) | TBool | TVoid: true;
			case TNull(inner): isTypeCopy(inner);
			case TTypedef(_, _, _, target):
				switch (IrQueries.follow(target, symtab)) {
					case TAnon(_, fields):
						var allCopy = true;
						for (f in fields) {
							if (!isTypeCopy(f.ty)) {
								allCopy = false;
								break;
							}
						}
						allCopy;
					case _: false;
				}
			case TAnon(_, fields):
				var allCopy = true;
				for (f in fields) {
					if (!isTypeCopy(f.ty)) {
						allCopy = false;
						break;
					}
				}
				allCopy;
			case _: false;
		};
	}

	public function usesHandleIdentity(cls:IrClassDecl):Bool {
		var decl = declRef[0];
		if (decl != null) {
			return decl.usesHandleIdentity(cls);
		}
		return (cls.metaFlags & DeclMetaFlags.SHARED_HANDLE) != 0;
	}

	public function receiverNeedsRcBorrow(subj:IrExpr):Bool {
		var effTy = isNullType(subj.ty) && !isOptionExpr(subj) ? innerNonNull(subj.ty) : subj.ty;
		if (isHashMapType(effTy)) {
			return false;
		}
		return switch (IrQueries.follow(effTy, symtab)) {
			case TClass(fullName, _):
				var decl = declRef[0];
				if (decl != null) {
					decl.usesHandleIdentityByName(fullName);
				} else {
					var cls = symtab.findClass(fullName);
					cls != null && usesHandleIdentity(cls);
				}
			case TInterface(_, _): true;
			case _: false;
		};
	}

	public function isBorrowedHandleExpr(subj:IrExpr):Bool {
		return receiverNeedsRcBorrow(subj);
	}

	public function isBorrowedExpression(subj:IrExpr):Bool {
		return switch (stripWrap(subj).kind) {
			case ELocal(v): isBorrowedLocal(v);
			case _: false;
		};
	}

	public function readOnlyReceiverText(subj:IrExpr):String {
		var prev = renderingReadOnlyReceiver;
		renderingReadOnlyReceiver = true;
		var text = emitExpr(subj, false);
		renderingReadOnlyReceiver = prev;
		return text;
	}

	public function narrowedSubject(e:IrExpr):Null<IrExpr> {
		return switch (stripWrap(e).kind) {
			case ELocal(v): lookupIntString(narrowedOptionLocals, v.id) != null ? e : null;
			case _: null;
		};
	}

	public function localName(v:IrVar):String {
		if (v.name == "this") {
			return thisBindingName;
		}
		return RustImports.toSnakeCase(v.name);
	}

	public function targetMentions(lhs:IrExpr, localId:Int):Bool {
		return switch (stripWrap(lhs).kind) {
			case ELocal(v): v.id == localId;
			case EField(base, _, _): targetMentions(base, localId);
			case EArray(base, idx): targetMentions(base, localId) || targetMentions(idx, localId);
			case _: false;
		};
	}

	public function isBorrowedLocal(v:IrVar):Bool {
		return borrowedLoopVarIds.indexOf(v.id) >= 0
			|| borrowedVecAliasIds.indexOf(v.id) >= 0
			|| borrowedArrayElemIds.indexOf(v.id) >= 0;
	}

	public function isBorrowedOptVecParamLocal(v:IrVar):Bool {
		return paramVarIds.indexOf(v.id) >= 0 && isNullType(v.ty) && isOwnedVecType(getNullInnerType(v.ty));
	}

	public function isMapBackingReceiver(arr:IrExpr):Bool {
		return false;
	}

	public function hasStaticGuardOfNullable(arr:IrExpr):Bool {
		return false;
	}

	public function matchInterval(stmt:IrExpr):Null<{start:IrExpr, bound:IrExpr, body:Array<IrExpr>}> {
		return switch (stripWrap(stmt).kind) {
			case ERangeFor(_, startExpr, endExpr, body):
				var list = switch (body.kind) {
					case EBlock(s): s;
					case _: [body];
				};
				{start: startExpr, bound: endExpr, body: list};
			case _: null;
		};
	}

	function isExhaustiveType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, symtab)) {
			case TBool | TEnum(_, _): true;
			case TNull(_): false;
			case _: false;
		};
	}

	function isNullLiteral(e:IrExpr):Bool {
		return switch (stripWrap(e).kind) {
			case EConst(ICNull): true;
			case EBlock([single]): isNullLiteral(single);
			case _: false;
		};
	}

	function isMutatingMethod(fn:IrFunc):Bool {
		if (fn.body == null) {
			return false;
		}
		var found = false;
		walkExpr(fn.body, function(n:IrExpr):Void {
			switch (n.kind) {
				case EBinOp(BOAssign, lhs, _) | EBinOp(BOAssignOp(_), lhs, _):
					if (mentionsThis(lhs)) {
						found = true;
					}
				case _:
			}
		});
		return found;
	}

	function mentionsThis(e:IrExpr):Bool {
		return switch (stripWrap(e).kind) {
			case EConst(ICThis): true;
			case EField(base, _, _): mentionsThis(base);
			case EArray(base, _): mentionsThis(base);
			case _: false;
		};
	}

	function scanMutations(body:IrExpr):Void {
		walkExpr(body, function(n:IrExpr):Void {
			switch (n.kind) {
				case EBinOp(BOAssign, lhs, _):
					switch (stripWrap(lhs).kind) {
						case ELocal(v):
							if (reassignedLocals.indexOf(v.id) < 0) {
								reassignedLocals.push(v.id);
							}
							if (mutatedIds.indexOf(v.id) < 0) {
								mutatedIds.push(v.id);
							}
						case EField(base, _, _) | EArray(base, _):
							var root = rootLocalId(base);
							if (root >= 0 && mutatedIds.indexOf(root) < 0) {
								mutatedIds.push(root);
							}
						case _:
					}
				case EBinOp(BOAssignOp(_), lhs, _):
					var root = rootLocalId(lhs);
					if (root >= 0 && mutatedIds.indexOf(root) < 0) {
						mutatedIds.push(root);
					}
				case EUnOp(UOIncrement, _, operand) | EUnOp(UODecrement, _, operand):
					var root = rootLocalId(operand);
					if (root >= 0 && mutatedIds.indexOf(root) < 0) {
						mutatedIds.push(root);
					}
				case ECall(callee, args):
					switch (stripWrap(callee).kind) {
						case EField(subj, methodName, false):
							if (methodName == "push" || methodName == "pop" || methodName == "shift"
								|| methodName == "unshift" || methodName == "reverse" || methodName == "insert"
								|| methodName == "remove" || methodName == "removeAt" || methodName == "sort"
								|| methodName == "resize" || methodName == "add" || methodName == "addByte"
								|| methodName == "addChar" || methodName == "addSub" || methodName == "clear"
								|| methodName == "set" || methodName == "put" || methodName == "update"
								|| methodName == "blit" || methodName == "fill" || methodName == "splice") {
								var root = rootLocalId(subj);
								if (root >= 0 && mutatedIds.indexOf(root) < 0) {
									mutatedIds.push(root);
								}
							}
							var iCls = classOfType(subj.ty);
							var iFn = iCls != null ? findInstanceFunc(iCls, methodName) : null;
							var declInst = declRef[0];
							if (iCls != null && !usesHandleIdentity(iCls) && iFn != null && (isMutatingMethod(iFn) || (declInst != null && declInst.methodMutatesSelf(iFn)))) {
								var recvRoot = rootLocalId(subj);
								if (recvRoot >= 0 && mutatedIds.indexOf(recvRoot) < 0) {
									mutatedIds.push(recvRoot);
								}
							}
							if (iFn != null && declInst != null) {
								var iai = 0;
								while (iai < args.length && iai < iFn.args.length) {
									if (declInst.argIsMutated(iFn.body, iFn.args[iai].name)) {
										var iaRoot = rootLocalId(args[iai]);
										if (iaRoot >= 0 && mutatedIds.indexOf(iaRoot) < 0) {
											mutatedIds.push(iaRoot);
										}
									}
									iai = iai + 1;
								}
							}
						case EField(subj, methodName, true):
							var sCls = switch (stripWrap(subj).kind) {
								case ETypeExpr(fn): symtab.findClass(fn);
								case _: null;
							};
							var sFn = sCls != null ? findStaticFunc(sCls, methodName) : null;
							var decl = declRef[0];
							if (sFn != null && decl != null) {
								var ai = 0;
								while (ai < args.length && ai < sFn.args.length) {
									if (decl.argIsMutated(sFn.body, sFn.args[ai].name)) {
										var aRoot = rootLocalId(args[ai]);
										if (aRoot >= 0 && mutatedIds.indexOf(aRoot) < 0) {
											mutatedIds.push(aRoot);
										}
									}
									ai = ai + 1;
								}
							}
						case _:
					}
				case _:
			}
		});
		collectClosureBoxedLocals(body);
	}

	function collectClosureBoxedLocals(body:IrExpr):Void {
		var declaredIds:Array<Int> = [];
		walkExpr(body, function(n:IrExpr):Void {
			switch (n.kind) {
				case EVar(v, _):
					if (paramVarIds.indexOf(v.id) < 0 && v.name != "this") {
						var vCls = classOfType(v.ty);
						var vIsHandle = vCls != null && usesHandleIdentity(vCls) && !isNullType(v.ty);
						if (!vIsHandle && !StringTools.startsWith(types.of(v.ty), "Rc<RefCell<")) {
							if (declaredIds.indexOf(v.id) < 0) declaredIds.push(v.id);
						}
					}
				case _:
			}
		});
		if (declaredIds.length == 0) return;
		walkExpr(body, function(n:IrExpr):Void {
			switch (n.kind) {
				case EFunction(fn) if (fn.body != null):
					var bound:Array<Int> = [];
					for (a in fn.args) if (bound.indexOf(a.id) < 0) bound.push(a.id);
					walkExpr(fn.body, function(inner:IrExpr):Void {
						switch (inner.kind) {
							case EVar(iv, _): if (bound.indexOf(iv.id) < 0) bound.push(iv.id);
							case ERangeFor(rv, _, _, _): if (bound.indexOf(rv.id) < 0) bound.push(rv.id);
							case ETry(_, cs): for (c in cs) if (bound.indexOf(c.local.id) < 0) bound.push(c.local.id);
							case EFunction(inf): for (ia in inf.args) if (bound.indexOf(ia.id) < 0) bound.push(ia.id);
							case _:
						}
					});
					walkExpr(fn.body, function(inner:IrExpr):Void {
						var rid = -1;
						switch (inner.kind) {
							case EBinOp(BOAssign, lhs, _) | EBinOp(BOAssignOp(_), lhs, _):
								rid = rootLocalId(lhs);
							case EUnOp(UOIncrement, _, op) | EUnOp(UODecrement, _, op):
								rid = rootLocalId(op);
							case ECall(callee, args):
								switch (stripWrap(callee).kind) {
									case EField(subj, mn, false):
										if (mn == "push" || mn == "pop" || mn == "shift" || mn == "unshift"
											|| mn == "reverse" || mn == "insert" || mn == "remove" || mn == "sort"
											|| mn == "resize" || mn == "splice" || mn == "add" || mn == "addChar"
											|| mn == "addSub" || mn == "clear" || mn == "set") {
											rid = rootLocalId(subj);
										}
									case _:
								}
								for (a in args) {
									switch (stripWrap(a).kind) {
										case ELocal(av) if (isArrayType(av.ty) && !isNullType(av.ty)):
											if (bound.indexOf(av.id) < 0 && declaredIds.indexOf(av.id) >= 0 && closureBoxedIds.indexOf(av.id) < 0) {
												closureBoxedIds.push(av.id);
											}
										case _:
									}
								}
							case _:
						}
						if (rid >= 0 && bound.indexOf(rid) < 0 && declaredIds.indexOf(rid) >= 0 && closureBoxedIds.indexOf(rid) < 0) {
							closureBoxedIds.push(rid);
						}
					});
				case _:
			}
		});
	}

	function rootLocalId(e:IrExpr):Int {
		return switch (stripWrap(e).kind) {
			case ELocal(v): v.id;
			case EField(base, _, _): rootLocalId(base);
			case EArray(base, _): rootLocalId(base);
			case _: -1;
		};
	}

	function isErrorType(ty:IrType):Bool {
		return switch (IrQueries.follow(ty, symtab)) {
			case TError: true;
			case _: false;
		};
	}

	function recordParamDefaults(f:IrField, fn:IrFunc):Void {
		if (f == null || fn == null) {
			return;
		}
		var pi = 0;
		while (pi < fn.args.length) {
			var dv = defaultArgExprForField(f, pi, fn.args[pi].ty);
			if (dv != null) {
				paramDefaults.push({key: fn.args[pi].id, value: dv});
			}
			pi = pi + 1;
		}
	}

	function lookupParamDefault(varId:Int):Null<String> {
		for (pair in paramDefaults) {
			if (pair.key == varId) {
				return pair.value;
			}
		}
		return null;
	}

	function defaultArgExprForField(cf:Null<IrField>, paramIndex:Int, ?expectedTy:IrType):Null<String> {
		if (cf == null) {
			return null;
		}
		var meta = IrView.findMeta(cf.meta, ":defaultArgs");
		if (meta == null) {
			return null;
		}
		var prefix = Std.string(paramIndex) + "=";
		for (spec in meta.params) {
			if (spec.indexOf(prefix) == 0) {
				var parsed = DefaultArgPass.parseDefaultSpec(spec.substr(prefix.length));
				if (parsed == null) {
					return null;
				}
				return switch (parsed) {
					case DAVInt(v):
						var effTy = expectedTy != null && isNullType(expectedTy) ? innerNonNull(expectedTy) : expectedTy;
						(effTy != null && isFloatType(effTy)) ? Std.string(v) + ".0" : Std.string(v);
					case DAVFloat(s):
						(s.indexOf(".") < 0 && s.indexOf("e") < 0 && s.indexOf("E") < 0) ? s + ".0" : s;
					case DAVString(s):
						imports.requireType("runtime.UString", "UString");
						"UString::from(" + emitRawStringLiteral(s) + ")";
					case DAVBool(b): b ? "true" : "false";
					case DAVNull: "None";
					case DAVEnum(enFull, ctorName, _):
						var enDecl = symtab.findEnum(enFull);
						if (enDecl != null) {
							var enMod = types.moduleOf(enFull);
							if (enMod.length > 0 && enMod != imports.selfModule) {
								imports.requireType(enMod, enDecl.name);
							}
							RustImports.declarationName(enMod, enDecl.name) + "::" + RustImports.toUpperCamelCase(ctorName);
						} else {
							null;
						}
				};
			}
		}
		return null;
	}

	function defaultValueForType(ty:IrType):String {
		return switch (IrQueries.follow(ty, symtab)) {
			case TInt(_): "0";
			case TFloat(_): "0.0";
			case TBool: "false";
			case TString:
				imports.requireType("runtime.UString", "UString");
				"UString::from(\"\")";
			case TNull(_): "None";
			case TClass("Array", _): "Vec::new()";
			case TInterface(_): "unreachable!()";
			case _: "Default::default()";
		};
	}

	function needsTypeAnnotation(ty:IrType, init:IrExpr):Bool {
		return switch (stripWrap(init).kind) {
			case EConst(ICNull): true;
			case EArrayDecl(els) if (els.length == 0): true;
			case _: false;
		};
	}

	function bodyAlwaysReturns(stmts:Array<IrExpr>):Bool {
		if (stmts.length == 0) {
			return false;
		}
		return switch (stripWrap(stmts[stmts.length - 1]).kind) {
			case EReturn(_) | EThrow(_): true;
			case _: false;
		};
	}

	function detectNonEscapingClosures(stmts:Array<IrExpr>):Array<Int> {
		var added:Array<Int> = [];
		var i = 0;
		while (i < stmts.length) {
			var st = stripWrap(stmts[i]);
			switch (st.kind) {
				case EVar(v, init) if (init != null && !isNullType(v.ty) && closureBoxedIds.indexOf(v.id) < 0 && nonEscapingClosureIds.indexOf(v.id) < 0):
					switch (stripWrap(init).kind) {
						case EFunction(func):
							if (func.body != null && exprMentionsLocal(func.body, v.id)) {
								i = i + 1;
								continue;
							}
							var escapes = false;
							var callCount = 0;
							function checkUse(node:IrExpr, inCalleePos:Bool, inNestedFn:Bool):Void {
								if (escapes) return;
								var n = stripWrap(node);
								switch (n.kind) {
									case ELocal(lv) if (lv.id == v.id):
										if (inNestedFn || !inCalleePos) {
											escapes = true;
										} else {
											callCount = callCount + 1;
										}
									case ECall(callee, cArgs):
										checkUse(callee, true, inNestedFn);
										for (ca in cArgs) checkUse(ca, false, inNestedFn);
									case EFunction(innerFn):
										if (innerFn.body != null) checkUse(innerFn.body, false, true);
									case EBinOp(_, l, r):
										checkUse(l, false, inNestedFn);
										checkUse(r, false, inNestedFn);
									case EUnOp(_, _, op):
										checkUse(op, false, inNestedFn);
									case EField(t, _, _):
										checkUse(t, false, inNestedFn);
									case EArray(a, idx):
										checkUse(a, false, inNestedFn);
										checkUse(idx, false, inNestedFn);
									case EBlock(bs):
										for (b in bs) checkUse(b, false, inNestedFn);
									case EIf(c, t, e):
										checkUse(c, false, inNestedFn);
										checkUse(t, false, inNestedFn);
										if (e != null) checkUse(e, false, inNestedFn);
									case EWhile(c, b, _):
										checkUse(c, false, inNestedFn);
										checkUse(b, false, inNestedFn);
									case ERangeFor(_, s, e, b):
										checkUse(s, false, inNestedFn);
										checkUse(e, false, inNestedFn);
										checkUse(b, false, inNestedFn);
									case ESwitch(subj, cases, def, _):
										checkUse(subj, false, inNestedFn);
										for (cs in cases) {
											for (cv in cs.values) checkUse(cv, false, inNestedFn);
											checkUse(cs.body, false, inNestedFn);
										}
										if (def != null) checkUse(def, false, inNestedFn);
									case ETry(body, catches):
										checkUse(body, false, inNestedFn);
										for (c in catches) checkUse(c.body, false, inNestedFn);
									case EReturn(rv):
										if (rv != null) checkUse(rv, false, inNestedFn);
									case EThrow(tv):
										checkUse(tv, false, inNestedFn);
									case ECast(inner, _, _):
										checkUse(inner, false, inNestedFn);
									case EVar(_, vi):
										if (vi != null) checkUse(vi, false, inNestedFn);
									case EArrayDecl(els):
										for (el in els) checkUse(el, false, inNestedFn);
									case EObjectDecl(_, flds):
										for (fl in flds) checkUse(fl.expr, false, inNestedFn);
									case ENew(_, _, nArgs):
										for (na in nArgs) checkUse(na, false, inNestedFn);
									case EEnumIndex(ei) | EEnumParameter(ei, _, _, _):
										checkUse(ei, false, inNestedFn);
									case _:
								}
							}
							var j = 0;
							while (j < stmts.length && !escapes) {
								if (j != i) {
									checkUse(stmts[j], false, false);
								}
								j = j + 1;
							}
							if (!escapes && callCount > 0) {
								var boundIds:Array<Int> = [v.id];
								for (a in func.args) boundIds.push(a.id);
								var freeIds:Array<Int> = [];
								if (func.body != null) {
									walkExpr(func.body, function(e) {
										switch (e.kind) {
											case EVar(bv, _): if (boundIds.indexOf(bv.id) < 0) boundIds.push(bv.id);
											case ERangeFor(iv, _, _, _): if (boundIds.indexOf(iv.id) < 0) boundIds.push(iv.id);
											case ETry(_, cs): for (c in cs) if (boundIds.indexOf(c.local.id) < 0) boundIds.push(c.local.id);
											case EFunction(inf): for (ia in inf.args) if (boundIds.indexOf(ia.id) < 0) boundIds.push(ia.id);
											case _:
										}
									});
									walkExpr(func.body, function(e) {
										switch (e.kind) {
											case ELocal(lv):
												if (boundIds.indexOf(lv.id) < 0 && freeIds.indexOf(lv.id) < 0) {
													freeIds.push(lv.id);
												}
											case _:
										}
									});
								}
								var freeMutatedAfter = false;
								var k = i + 1;
								while (k < stmts.length && !freeMutatedAfter) {
									walkExpr(stmts[k], function(e) {
										if (freeMutatedAfter) return;
										switch (e.kind) {
											case EBinOp(BOAssign | BOAssignOp(_), lhs, _):
												var rid = rootLocalId(lhs);
												if (rid >= 0 && freeIds.indexOf(rid) >= 0) freeMutatedAfter = true;
											case EUnOp(UOIncrement | UODecrement, _, op):
												var rid = rootLocalId(op);
												if (rid >= 0 && freeIds.indexOf(rid) >= 0) freeMutatedAfter = true;
											case ECall(callee, _):
												switch (stripWrap(callee).kind) {
													case EField(subj, mn, false):
														if (mn == "push" || mn == "pop" || mn == "shift" || mn == "unshift"
															|| mn == "reverse" || mn == "insert" || mn == "remove" || mn == "sort"
															|| mn == "resize" || mn == "splice" || mn == "add" || mn == "addChar"
															|| mn == "addSub" || mn == "clear" || mn == "set") {
															var rid = rootLocalId(subj);
															if (rid >= 0 && freeIds.indexOf(rid) >= 0) freeMutatedAfter = true;
														}
													case _:
												}
											case _:
										}
									});
									k = k + 1;
								}
								if (!freeMutatedAfter) {
									nonEscapingClosureIds.push(v.id);
									if (bareClosureLocalIds.indexOf(v.id) < 0) {
										bareClosureLocalIds.push(v.id);
									}
									added.push(v.id);
								}
							}
						case _:
					}
				case _:
			}
			i = i + 1;
		}
		return added;
	}

	function emitBlockLines(body:IrExpr, allowTailExpr:Bool, expectedTy:Null<IrType> = null):Array<String> {
		var stmts = switch (body.kind) {
			case EBlock(list): list;
			case _: [body];
		};
		var groupBy = tryEmitPipeGroupBy(stmts);
		if (groupBy != null) {
			return [groupBy];
		}
		var savedMoved = lastUseMoveIds.copy();
		var addedStackClosures = detectNonEscapingClosures(stmts);
		var blockLocalIds:Array<Int> = [];
		var lastMentionIdx:Array<brbr.targets.rust.RustLivenessMove.IntIntEntry> = [];
		var si = 0;
		while (si < stmts.length) {
			var st = stripWrap(stmts[si]);
			switch (st.kind) {
				case EVar(v, _):
					if (blockLocalIds.indexOf(v.id) < 0 && closureBoxedIds.indexOf(v.id) < 0) {
						blockLocalIds.push(v.id);
					}
				case _:
			}
			si = si + 1;
		}
		if (blockLocalIds.length > 0) {
			si = 0;
			while (si < stmts.length) {
				var wstack:Array<IrExpr> = [stmts[si]];
				while (wstack.length > 0) {
					var wn = wstack.pop();
					switch (wn.kind) {
						case ELocal(v) if (blockLocalIds.indexOf(v.id) >= 0):
							var found = false;
							var li = 0;
							while (li < lastMentionIdx.length) {
								if (lastMentionIdx[li].key == v.id) {
									lastMentionIdx[li].value = si;
									found = true;
									break;
								}
								li = li + 1;
							}
							if (!found) {
								lastMentionIdx.push({key: v.id, value: si});
							}
						case _:
					}
					var ch = brbr.passes.ExprNorm.childrenOf(wn);
					var ci = ch.length - 1;
					while (ci >= 0) {
						wstack.push(ch[ci]);
						ci = ci - 1;
					}
				}
				si = si + 1;
			}
		}
		var out:Array<String> = [];
		var savedKnownVecLen = knownVecMinLen.length;
		var i = 0;
		while (i < stmts.length) {
			if (blockLocalIds.length > 0) {
				final lmh = livenessMoveHost();
				RustLivenessMove.populateLastUseMoveIds(lmh, stmts[i], i, lastMentionIdx, blockLocalIds);
				lastUseMoveIds = lmh.lastUseMoveIds;
				for (mid in savedMoved) {
					if (lastUseMoveIds.indexOf(mid) < 0 && blockLocalIds.indexOf(mid) < 0) {
						lastUseMoveIds.push(mid);
					}
				}
			}
			var savedCapId = vecCapHintVarId;
			var savedCapExpr = vecCapHintExpr;
			vecCapHintVarId = -1;
			vecCapHintExpr = null;
			if (i + 1 < stmts.length) {
				var capHint = RustLivenessMove.inferVecCapacityHint(livenessMoveHost(), stmts[i], stmts[i + 1]);
				if (capHint != null) {
					vecCapHintVarId = capHint.varId;
					vecCapHintExpr = capHint.expr;
				}
				var fillHint = matchConstantZeroFillLen(stmts[i], stmts[i + 1]);
				if (fillHint != null && !stmtsMayShrinkVec(stmts, i + 2, fillHint.varId)) {
					if (vecCapHintVarId < 0) {
						vecCapHintVarId = fillHint.varId;
						vecCapHintExpr = Std.string(fillHint.len);
					}
					knownVecMinLen.push({varId: fillHint.varId, minLen: fillHint.len});
				}
			}
			var isLast = i == stmts.length - 1;
			if (isLast && allowTailExpr) {
				var tail = stmts[i];
				var tailNode = stripWrap(tail);
				var blkTailHoists:Array<{ key:String, cls:IrClassDecl, sf:IrField, staticName:String, isCopy:Bool }> = switch (tailNode.kind) {
					case EBlock(_) | EWhile(_, _, _) | ERangeFor(_, _, _, _) | EIf(_, _, _) | ESwitch(_, _, _, _) | ETry(_, _): [];
					case _: collectHoistedStaticReads(tailNode);
				};
				var blkTailDecls:Array<String> = [];
				if (blkTailHoists.length > 0) {
					blkTailDecls = pushStaticReadHoists(blkTailHoists);
					for (hd in blkTailDecls) out.push(hd);
				}
				var tailText = if (expectedTy != null) {
					switch (tailNode.kind) {
						case EIf(c, t, e): emitIf(c, t, e, false, expectedTy);
						case ESwitch(s, cs, d, _): emitSwitch(s, cs, d, false, expectedTy);
						case _: coerceExpr(tail, expectedTy);
					}
				} else {
					emitExpr(tail, false);
				};
				if (blkTailHoists.length > 0) {
					popStaticReadHoists(blkTailHoists.length);
				}
				out.push(tailText);
			} else {
				for (l in emitStmt(stmts[i])) {
					out.push(l);
				}
			}
			vecCapHintVarId = savedCapId;
			vecCapHintExpr = savedCapExpr;
			i = i + 1;
		}
		for (scId in addedStackClosures) {
			nonEscapingClosureIds.remove(scId);
			bareClosureLocalIds.remove(scId);
		}
		while (knownVecMinLen.length > savedKnownVecLen) knownVecMinLen.pop();
		while (lastUseMoveIds.length > 0) lastUseMoveIds.pop();
		for (m in savedMoved) lastUseMoveIds.push(m);
		return out;
	}

	function isUsizeText(text:String):Bool {
		return StringTools.startsWith(text, "usize::try_from(") || StringTools.endsWith(text, "usize");
	}

	function emitArrayIndexExpr(index:IrExpr, indexText:String):String {
		return switch (stripWrap(index).kind) {
			case EConst(ICInt(n)) if (n >= 0): Std.string(n) + "usize";
			case _: isUsizeText(indexText) ? indexText : RustConversions.indexUsize(indexText);
		};
	}

	static function indentLines(lines:Array<String>, pad:String):String {
		var out:Array<String> = [];
		for (l in lines) {
			for (sub in l.split("\n")) {
				out.push(sub.length == 0 ? "" : pad + sub);
			}
		}
		return out.join("\n");
	}

	static function walkExpr(e:IrExpr, fn:IrExpr->Void):Void {
		fn(e);
		switch (e.kind) {
			case EConst(_) | ELocal(_) | ETypeExpr(_) | EBreak | EContinue:
			case EArray(t, i):
				walkExpr(t, fn);
				walkExpr(i, fn);
			case EBinOp(_, l, r):
				walkExpr(l, fn);
				walkExpr(r, fn);
			case EUnOp(_, _, op):
				walkExpr(op, fn);
			case EField(t, _, _):
				walkExpr(t, fn);
			case ECall(c, args):
				walkExpr(c, fn);
				for (a in args) {
					walkExpr(a, fn);
				}
			case ENew(_, _, args):
				for (a in args) {
					walkExpr(a, fn);
				}
			case EFunction(func):
				if (func.body != null) {
					walkExpr(func.body, fn);
				}
			case EVar(_, init):
				if (init != null) {
					walkExpr(init, fn);
				}
			case EBlock(stmts):
				for (s in stmts) {
					walkExpr(s, fn);
				}
			case EIf(c, t, el):
				walkExpr(c, fn);
				walkExpr(t, fn);
				if (el != null) {
					walkExpr(el, fn);
				}
			case ERangeFor(_, s, en, b):
				walkExpr(s, fn);
				walkExpr(en, fn);
				walkExpr(b, fn);
			case EWhile(c, b, _):
				walkExpr(c, fn);
				walkExpr(b, fn);
			case ESwitch(subj, cases, def, _):
				walkExpr(subj, fn);
				for (c in cases) {
					for (v in c.values) {
						walkExpr(v, fn);
					}
					walkExpr(c.body, fn);
				}
				if (def != null) {
					walkExpr(def, fn);
				}
			case ETry(b, catches):
				walkExpr(b, fn);
				for (c in catches) {
					walkExpr(c.body, fn);
				}
			case EReturn(val):
				if (val != null) {
					walkExpr(val, fn);
				}
			case EThrow(val):
				walkExpr(val, fn);
			case ECast(inner, _, _):
				walkExpr(inner, fn);
			case EArrayDecl(els):
				for (el in els) {
					walkExpr(el, fn);
				}
			case EObjectDecl(_, fields):
				for (f in fields) {
					walkExpr(f.expr, fn);
				}
			case EMeta(_, inner):
				walkExpr(inner, fn);
			case EEnumIndex(ex):
				walkExpr(ex, fn);
			case EEnumParameter(ex, _, _, _):
				walkExpr(ex, fn);
		}
	}

	static function lookupIntString(table:Array<IntStringPair>, key:Int):Null<String> {
		var i = 0;
		while (i < table.length) {
			if (table[i].key == key) {
				return table[i].value;
			}
			i = i + 1;
		}
		return null;
	}

	static function clearIntArray(arr:Array<Int>):Void {
		while (arr.length > 0) {
			arr.pop();
		}
	}

	static function clearStringArray(arr:Array<String>):Void {
		while (arr.length > 0) {
			arr.pop();
		}
	}

	static function clearIntStringPairs(arr:Array<IntStringPair>):Void {
		while (arr.length > 0) {
			arr.pop();
		}
	}

	static function clearStringPairs(arr:Array<StringPair>):Void {
		while (arr.length > 0) {
			arr.pop();
		}
	}
}
