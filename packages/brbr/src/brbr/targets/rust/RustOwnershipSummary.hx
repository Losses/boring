package brbr.targets.rust;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrModule.IrSymtab;
import bir.IrTypes.IrType;
import bir.analysis.OwnershipSummary;
import bir.analysis.OwnershipSummary.ForwardedArgEdge as BirForwardedArgEdge;
import bir.analysis.OwnershipSummary.FunctionOwnershipSummary;
import bir.analysis.OwnershipSummary.MethodMutationFacts as BirMethodMutationFacts;
import bir.analysis.OwnershipSummary.OwnershipSummaryHooks as BirOwnershipSummaryHooks;
import bir.analysis.OwnershipSummary.OwnershipSummaryTarget;
import bir.analysis.OwnershipSummary.ResolvedFieldTargetMeta as BirResolvedFieldTargetMeta;
import bir.analysis.OwnershipSummary.StructForwardEdge as BirStructForwardEdge;
import brbr.ir.IrView;

typedef ForwardedArgEdge = BirForwardedArgEdge;
typedef StructForwardEdge = BirStructForwardEdge;
typedef MethodMutationFacts = BirMethodMutationFacts;
typedef ResolvedFieldTargetMeta = BirResolvedFieldTargetMeta;

/**
 * Hooks supplied by the Rust declaration/emission layer
 * so `RustOwnershipSummary` stays decoupled with zero circular dependencies.
 */
typedef OwnershipSummaryHooks = {
	function isMutableRefParamType(ty:IrType):Bool;
	function isStructRefCandidateType(ty:IrType):Bool;
	function isNullArrayParamType(ty:IrType):Bool;
	function usesHandleIdentity(cls:IrClassDecl):Bool;
	function isVirtualOrInterfaceMethod(cls:IrClassDecl, cf:IrField, isStatic:Bool):Bool;
	function isMutatingTraitMethod(key:String):Bool;
}

/**
 * Thin Rust backend adapter over pure `bir.analysis.OwnershipSummary`.
 *
 * Supplies Rust-specific metadata (`IrView.hasMeta(..., ":extern")`) and
 * `RustEmissionState.interfaceMethodKey`, delegating all ownership, mutability,
 * escape, and fixed-point summary logic to `bir.analysis.OwnershipSummary`.
 */
class RustOwnershipSummary {
	final inner:OwnershipSummary;

	public function new(symtab:IrSymtab, hooks:OwnershipSummaryHooks) {
		final birHooks:BirOwnershipSummaryHooks = {
			isMutableRefParamType: hooks.isMutableRefParamType,
			isStructRefCandidateType: hooks.isStructRefCandidateType,
			isNullArrayParamType: hooks.isNullArrayParamType,
			usesHandleIdentity: hooks.usesHandleIdentity,
			isVirtualOrInterfaceMethod: hooks.isVirtualOrInterfaceMethod,
			isMutatingTraitMethod: hooks.isMutatingTraitMethod,
			isExternField: function(cf:IrField):Bool {
				return IrView.hasMeta(cf.meta, ":extern");
			},
			interfaceMethodKey: RustEmissionState.interfaceMethodKey
		};
		this.inner = new OwnershipSummary(symtab, birHooks);
	}

	public function reset():Void {
		inner.reset();
	}

	public function invalidateParamCaches():Void {
		inner.invalidateParamCaches();
	}

	public function fieldExpr(cls:Null<IrClassDecl>, cf:IrField, isStatic:Bool):Null<IrExpr> {
		return inner.fieldExpr(cls, cf, isStatic);
	}

	public function isTornOff(cls:Null<IrClassDecl>, cf:IrField, isStatic:Bool):Bool {
		return inner.isTornOff(cls, cf, isStatic);
	}

	public function scanTornOffFunctions(classes:Array<IrClassDecl>):Void {
		inner.scanTornOffFunctions(classes);
	}

	public function fieldWritesReceiver(cf:IrField, ?cls:IrClassDecl):Bool {
		return inner.fieldWritesReceiver(cf, cls);
	}

	public function bodyMutatesSelf(body:Null<IrExpr>):Bool {
		return inner.bodyMutatesSelf(body);
	}

	public function argIsMutated(
		body:Null<IrExpr>,
		name:String,
		depth:Int = 0,
		?cacheKey:String
	):Bool {
		return inner.argIsMutated(body, name, depth, cacheKey);
	}

	public function isReadOnlyNullArrayParam(
		cls:Null<IrClassDecl>,
		cf:IrField,
		body:Null<IrExpr>,
		name:String,
		isStatic:Bool,
		isTraitImpl:Bool = false
	):Bool {
		return inner.isReadOnlyNullArrayParam(cls, cf, body, name, isStatic, isTraitImpl);
	}

	public function isReadOnlyStructParam(
		cls:Null<IrClassDecl>,
		cf:IrField,
		body:Null<IrExpr>,
		name:String,
		isStatic:Bool,
		isTraitImpl:Bool = false,
		?visited:Array<String>,
		?cycleFlag:Array<Bool>
	):Bool {
		return inner.isReadOnlyStructParam(cls, cf, body, name, isStatic, isTraitImpl, visited, cycleFlag);
	}

	public function mutableParamPositions(cf:IrField, ?cls:IrClassDecl, isStatic:Bool = false):Array<Int> {
		return inner.mutableParamPositions(cf, cls, isStatic);
	}

	public function optVecRefParamPositions(cls:Null<IrClassDecl>, cf:IrField, isStatic:Bool):Array<Int> {
		return inner.optVecRefParamPositions(cls, cf, isStatic);
	}

	public function structRefParamPositions(cls:Null<IrClassDecl>, cf:IrField, isStatic:Bool):Array<Int> {
		return inner.structRefParamPositions(cls, cf, isStatic);
	}

	public static function isReadOnlyArrayParamType(t:Null<IrType>):Bool {
		return OwnershipSummary.isReadOnlyArrayParamType(t);
	}

	public function isArrayParamType(t:Null<IrType>):Bool {
		return inner.isArrayParamType(t);
	}

	public function isEscapingReadOnlyArrayParam(
		cls:Null<IrClassDecl>,
		cf:IrField,
		body:Null<IrExpr>,
		name:String,
		isStatic:Bool,
		isTraitImpl:Bool = false
	):Bool {
		return inner.isEscapingReadOnlyArrayParam(cls, cf, body, name, isStatic, isTraitImpl);
	}

	public function isReadOnlySliceArrayParam(
		cls:Null<IrClassDecl>,
		cf:IrField,
		body:Null<IrExpr>,
		name:String,
		isStatic:Bool,
		isTraitImpl:Bool = false,
		?visited:Array<String>,
		?cycleFlag:Array<Bool>,
		depth:Int = 0
	):Bool {
		return inner.isReadOnlySliceArrayParam(cls, cf, body, name, isStatic, isTraitImpl, visited, cycleFlag, depth);
	}

	public function escapingReadOnlyArrayPositions(cls:Null<IrClassDecl>, cf:IrField, isStatic:Bool):Array<Int> {
		return inner.escapingReadOnlyArrayPositions(cls, cf, isStatic);
	}

	public function containsCowContainer(ty:IrType):Bool {
		return inner.containsCowContainer(ty);
	}

	public function summarizeFunctionsFixedPoint(
		targets:Array<OwnershipSummaryTarget>,
		maxIterations:Int = 16
	):Array<FunctionOwnershipSummary> {
		return inner.summarizeFunctionsFixedPoint(targets, maxIterations);
	}
}
