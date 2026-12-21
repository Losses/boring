package brbr.policy;

/**
 * Float Precision Policy: executable encoding of docs/specs/float-precision-policy.md
 * (FP-1..FP-6). Sibling policy to SemanticPolicy; FP-n and P-n are disjoint namespaces.
 */

enum PrecisionLane {
	F32;
	F64;
}

enum PrecisionRole {
	RoleValue;
	RoleAccumulator;
	RoleBits;
	RoleWire;
	RoleNumericHelper;
	RoleIntToFloat;
}

enum PrecisionOperation {
	Literal;
	Arithmetic;
	Intrinsic;
	Store;
	Return;
	Parse;
	Format;
	Encode;
	Decode;
	Cast;
}

enum PrecisionContext {
	CtxValue;
	CtxAccumulator;
	CtxWire;
	CtxNumericHelper;
}

typedef PrecisionConversionEdge = {
	var from:PrecisionRole;
	var to:PrecisionRole;
	var kind:String;
	var rounding:String;
	var policyId:String;
	var provenance:String;
}

typedef PrecisionRequest = {
	var target:String;
	var precisionLane:PrecisionLane;
	var sourceType:Null<String>;
	var operation:PrecisionOperation;
	var context:PrecisionContext;
	var destination:Null<String>;
	var accumulatorId:Null<String>;
	var allowedOps:Null<Array<String>>;
	var nodeId:Null<String>;
}

typedef PrecisionPlan = {
	var role:PrecisionRole;
	var storageType:String;
	var computeType:String;
	var bitsType:String;
	var literalSuffix:String;
	var conversionEdges:Array<PrecisionConversionEdge>;
	var roundingPoint:String;
	var operationAllowance:String;
	var ruleIds:Array<String>;
	var provenance:String;
	var planKey:String;
	var failureReason:String;
}

typedef PrecisionPlanResult = {
	var ok:Bool;
	var plan:Null<PrecisionPlan>;
	var failureReason:String;
}

class FloatPrecisionPolicy {
	public static final VERSION:String = "1.0.0";
	public static final DOC_PATH:String = "docs/specs/float-precision-policy.md";

	public static final ENTRY_VALUE:String = "FP-1";
	public static final ENTRY_ACCUMULATOR:String = "FP-2";
	public static final ENTRY_BITS:String = "FP-3";
	public static final ENTRY_WIRE:String = "FP-4";
	public static final ENTRY_NUMERIC_HELPER:String = "FP-5";
	public static final ENTRY_INT_TO_FLOAT:String = "FP-6";

	public static function entryIds():Array<String> {
		return [
			ENTRY_VALUE,
			ENTRY_ACCUMULATOR,
			ENTRY_BITS,
			ENTRY_WIRE,
			ENTRY_NUMERIC_HELPER,
			ENTRY_INT_TO_FLOAT
		];
	}

	public static function decide(request:PrecisionRequest):PrecisionPlanResult {
		if (request == null || request.precisionLane == null || request.operation == null || request.context == null) {
			return fail("UnknownInput: request facts incomplete");
		}
		if (request.context == PrecisionContext.CtxAccumulator && (request.accumulatorId == null || request.accumulatorId == "")) {
			return fail("UnknownInput: accumulator context without accumulatorId (FP-2)");
		}
		var plan = basePlan();
		switch (request.context) {
			case PrecisionContext.CtxAccumulator:
				plan.role = PrecisionRole.RoleAccumulator;
				plan.storageType = "f64";
				plan.computeType = "f64";
				plan.bitsType = "u64";
				plan.ruleIds = [ENTRY_ACCUMULATOR];
				plan.operationAllowance = "binary64 accumulation only; exactly one Narrow on exit";
				plan.roundingPoint = "exit Narrow (round-to-nearest)";
			case PrecisionContext.CtxWire:
				// Protocol-declared width is supplied explicitly by the wire descriptor.
				plan.role = PrecisionRole.RoleWire;
				plan.storageType = "wire-f32";
				plan.computeType = plan.storageType;
				plan.bitsType = "u32";
				plan.ruleIds = [ENTRY_WIRE];
				plan.operationAllowance = "encode/decode at declared width only";
				plan.roundingPoint = "encode of f32 (round-to-nearest)";
			case PrecisionContext.CtxNumericHelper:
				// Helper explicit signature supplies width; never derived from caller mode.
				plan.role = PrecisionRole.RoleNumericHelper;
				plan.storageType = "";
				plan.computeType = plan.storageType;
				plan.bitsType = "";
				plan.ruleIds = [ENTRY_NUMERIC_HELPER];
				plan.operationAllowance = "declared parse/format/encode/decode only";
				plan.roundingPoint = "as declared by the helper signature";
			case PrecisionContext.CtxValue:
				var isF32 = request.precisionLane == PrecisionLane.F32;
				plan.role = PrecisionRole.RoleValue;
				plan.storageType = isF32 ? "f32" : "f64";
				plan.computeType = plan.storageType;
				plan.bitsType = isF32 ? "u32" : "u64";
				plan.ruleIds = [ENTRY_VALUE];
				plan.operationAllowance = "arithmetic/comparison/storage at storage width only";
				plan.roundingPoint = "none";
		}
		switch (request.operation) {
			case PrecisionOperation.Cast:
				if (request.sourceType == "Int") {
					plan.conversionEdges.push({
						from: PrecisionRole.RoleValue,
						to: PrecisionRole.RoleIntToFloat,
						kind: "IntToFloat",
						rounding: "none",
						policyId: ENTRY_INT_TO_FLOAT,
						provenance: provenance()
					});
					plan.role = PrecisionRole.RoleValue;
					plan.ruleIds = dedupe(plan.ruleIds.concat([ENTRY_INT_TO_FLOAT]));
				}
			case PrecisionOperation.Encode | PrecisionOperation.Decode:
				plan.ruleIds = dedupe(plan.ruleIds.concat([ENTRY_WIRE]));
			case _:
		}
		plan.planKey = "fp-plan:" + roleToString(plan.role) + ":" + plan.storageType;
		return {ok: true, plan: plan, failureReason: ""};
	}

	public static function explain(request:PrecisionRequest, plan:Null<PrecisionPlan>):String {
		if (plan == null) {
			return "no PrecisionPlan produced";
		}
		if (plan.failureReason != "") {
			return "[" + plan.ruleIds.join(",") + "] " + plan.failureReason;
		}
		var node = (request != null && request.nodeId != null) ? " node=" + request.nodeId : "";
		return "[" + plan.ruleIds.join(",") + "]" + node
			+ " role=" + roleToString(plan.role)
			+ " storage=" + plan.storageType
			+ " compute=" + plan.computeType
			+ " bits=" + plan.bitsType
			+ " edges=" + plan.conversionEdges.length
			+ " rounding=" + plan.roundingPoint;
	}

	public static function roleToString(role:PrecisionRole):String {
		return switch (role) {
			case PrecisionRole.RoleValue: "Value";
			case PrecisionRole.RoleAccumulator: "Accumulator";
			case PrecisionRole.RoleBits: "Bits";
			case PrecisionRole.RoleWire: "Wire";
			case PrecisionRole.RoleNumericHelper: "NumericHelper";
			case PrecisionRole.RoleIntToFloat: "IntToFloat";
		};
	}

	static function basePlan():PrecisionPlan {
		return {
			role: PrecisionRole.RoleValue,
			storageType: "",
			computeType: "",
			bitsType: "",
			literalSuffix: "",
			conversionEdges: [],
			roundingPoint: "none",
			operationAllowance: "",
			ruleIds: [],
			provenance: provenance(),
			planKey: "",
			failureReason: ""
		};
	}

	static function fail(reason:String):PrecisionPlanResult {
		var plan = basePlan();
		plan.failureReason = reason;
		return {ok: false, plan: plan, failureReason: reason};
	}

	static function provenance():String {
		return "FloatPrecisionPolicy.decide@" + VERSION;
	}

	static function dedupe(ids:Array<String>):Array<String> {
		var out:Array<String> = [];
		var i = 0;
		while (i < ids.length) {
			var id = ids[i];
			if (out.indexOf(id) == -1) {
				out.push(id);
			}
			i = i + 1;
		}
		return out;
	}
}
