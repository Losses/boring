package brbr.policy;

import brbr.policy.PlacePlan.AccessIntent;
import brbr.policy.PlacePlan.ProjectionKind;
import brbr.policy.SemanticPolicy.CloneRelation;
import brbr.policy.SemanticPolicy.ReprType;
import brbr.policy.SemanticPolicy.StorageKind;

/**
 * The verdict for one write destination (policy entry P-26).
 */
enum WriteLanding {
	/** Destination is a place; a write reaches the source slot/referent. */
	Writable;
	/** Write is admissible only with complete writeback evidence. */
	WritableWithWriteback;
	/** Write requires an alias proof before emission. */
	AliasCheckRequired;
	/** Write loses the mutation at this destination; refused. */
	Forbidden;
	/** No declaration covers this destination; fails closed (P-26). */
	Undeclared;
}

/** One named write-destination ruling, citing its policy entry id. */
typedef WriteTargetRuling = {
	var landing:WriteLanding;
	var needsAliasCheck:Bool;
	var policyId:String;
	var reason:String;
}

/**
 * Write-destination and alias-capability declarations for PlacePlan
 * (policy entries P-26, P-27, P-28). Zero macro or Map dependencies.
 */
class PlaceWritePolicy {
	public static final P_26:String = "P-26";
	public static final P_27:String = "P-27";
	public static final P_28:String = "P-28";

	public static function storageKindFor(repr:ReprType):StorageKind {
		return switch (repr) {
			case ReprType.Copy | ReprType.ImmutableValue | ReprType.Collection(_):
				StorageKind.Value;
			case ReprType.Handle(_, _, _):
				StorageKind.SharedReferent;
			case ReprType.Static(_):
				StorageKind.StaticSlot;
			case ReprType.Nullable(inner):
				storageKindFor(inner);
			case ReprType.Function(_, _, _, _):
				StorageKind.SharedReferent;
		};
	}

	public static function writeTargetFor(repr:ReprType, intent:AccessIntent):WriteTargetRuling {
		return switch (intent) {
			case AccessIntent.ReadValue:
				{
					landing: Undeclared,
					needsAliasCheck: false,
					policyId: P_26,
					reason: "ReadValue never writes; no write-landing ruling applies"
				};
			case AccessIntent.AssignSlot:
				switch (storageKindFor(repr)) {
					case StorageKind.Value:
						switch (repr) {
							case ReprType.Collection(_):
								{
									landing: WritableWithWriteback,
									needsAliasCheck: false,
									policyId: P_26,
									reason: "collection backing reads as DetachedCopy; AssignSlot needs writeback evidence or a place-preserving receiver"
								};
							case _:
								{
									landing: Writable,
									needsAliasCheck: false,
									policyId: P_26,
									reason: "value storage is a place (placeCapability=Place); the slot write reaches the source"
								};
						}
					case StorageKind.SharedReferent:
						{
							landing: AliasCheckRequired,
							needsAliasCheck: true,
							policyId: P_26,
							reason: "AssignSlot over a shared referent replaces the slot; every alias observes it (P-27 obligation)"
						};
					case StorageKind.StaticSlot:
						{
							landing: Undeclared,
							needsAliasCheck: false,
							policyId: P_26,
							reason: "static landing is decided by SemanticPolicy.staticStorageFor, not by this face"
						};
					case StorageKind.BorrowedView:
						{
							landing: WritableWithWriteback,
							needsAliasCheck: false,
							policyId: P_26,
							reason: "AssignSlot over a borrowed view needs writeback to reach the lender storage"
						};
					case StorageKind.Unknown:
						{
							landing: Undeclared,
							needsAliasCheck: false,
							policyId: P_26,
							reason: "storage kind undeclared; fails closed (spec 9.3)"
						};
				}
			case AccessIntent.MutateReferent:
				switch (repr) {
					case ReprType.Handle(_, _, _):
						{
							landing: Writable,
							needsAliasCheck: false,
							policyId: P_26,
							reason: "handle clone keeps the referent identity (cloneRelation=PreserveReferentIdentity); mutating the referent is correct"
						};
					case ReprType.Function(_, _, _, _):
						{
							landing: Writable,
							needsAliasCheck: false,
							policyId: P_26,
							reason: "closure environment is shared referent storage (FnMut); mutating it is correct"
						};
					case ReprType.Copy | ReprType.ImmutableValue | ReprType.Collection(_):
						{
							landing: WritableWithWriteback,
							needsAliasCheck: false,
							policyId: P_26,
							reason: "value/container read detaches the backing storage; only an operation rule with writeback reaches the original"
						};
					case ReprType.Nullable(inner):
						switch (SemanticPolicy.nullableProjectionFor(inner)) {
							case SemanticPolicy.NullableProjection.PreservePresence:
								switch (inner) {
									case ReprType.Handle(_, _, _):
										{
											landing: Writable,
											needsAliasCheck: false,
											policyId: P_26,
											reason: "nullable handle unwrap preserves presence and the referent place (NullableProjection=PreservePresence)"
										};
									case _:
										{
											landing: Forbidden,
											needsAliasCheck: false,
											policyId: P_26,
											reason: "nullable value payload loses identity on unwrap (NullableProjection=WritebackRequired/NonPlace)"
										};
								}
							case SemanticPolicy.NullableProjection.UnwrapBorrow:
								{
									landing: WritableWithWriteback,
									needsAliasCheck: false,
									policyId: P_26,
									reason: "nullable collection unwrap borrows storage (NullableProjection=UnwrapBorrow); mutation agrees with collection writeback rules"
								};
							case SemanticPolicy.NullableProjection.WritebackRequired | SemanticPolicy.NullableProjection.NonPlace:
								{
									landing: Forbidden,
									needsAliasCheck: false,
									policyId: P_26,
									reason: "nullable value payload loses identity on unwrap (NullableProjection=WritebackRequired/NonPlace)"
								};
							case SemanticPolicy.NullableProjection.Unknown:
								{
									landing: Undeclared,
									needsAliasCheck: false,
									policyId: P_26,
									reason: "nullable projection undeclared; fails closed (spec 9.3)"
								};
						}
					case ReprType.Static(_):
						{
							landing: Undeclared,
							needsAliasCheck: false,
							policyId: P_26,
							reason: "static landing is decided by SemanticPolicy.staticStorageFor, not by this face"
						};
				}
		};
	}

	public static function aliasCheckRequiredFor(repr:ReprType, intent:AccessIntent):Bool {
		return switch (intent) {
			case AccessIntent.ReadValue:
				false;
			case AccessIntent.AssignSlot:
				switch (storageKindFor(repr)) {
					case StorageKind.SharedReferent: true;
					case StorageKind.Unknown: true;
					case _: false;
				}
			case AccessIntent.MutateReferent:
				switch (SemanticPolicy.cloneRelationFor(repr)) {
					case CloneRelation.PreserveReferentIdentity: true;
					case CloneRelation.Unknown: true;
					case _: false;
				}
		};
	}

	/**
	 * Returns the first forbidden projection combination in a place plan (P-28),
	 * or null when the chain is structurally admissible.
	 */
	public static function forbiddenProjectionCombo(plan:PlacePlan):Null<String> {
		var steps = plan.projections;
		var i = 0;
		while (i < steps.length) {
			if (steps[i].kind == ProjectionKind.DetachedValueWithWriteback) {
				if (i + 1 < steps.length) {
					return P_28 + "/F1: projection " + steps[i + 1].text
						+ " follows a detached step (" + steps[i].text
						+ "); a detached value cannot regain the source location downstream";
				}
				if (plan.intent == AccessIntent.MutateReferent) {
					return P_28 + "/F2: MutateReferent ends at a detached step (" + steps[i].text
						+ "); the referent identity is lost and the mutation never reaches the source object";
				}
			}
			i = i + 1;
		}
		return null;
	}
}
