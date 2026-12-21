package brbr.policy;

/**
 * The single access-intent record for a mutation or value read.
 *
 * The three axes of a write are kept separate: storage representation
 * (RepresentationPlan), receiver ABI, and place/access intent. PlacePlan is
 * orthogonal to RepresentationPlan; it never introduces a role that
 * conflicts with ClassHandle.
 *
 * AccessIntent distinguishes a value read from a slot assignment from a
 * referent mutation, so a planner can pass the target intent down the
 * projection chain with no re-derivation from rendered text.
 */
enum AccessIntent {
	/** Reads the value at the place; the final projection may clone a non-Copy value. */
	ReadValue;
	/** Writes a new value into the storage slot at the place; every intermediate step must stay a place. */
	AssignSlot;
	/** Mutates the object the place refers to (a method call); referent identity must be preserved. */
	MutateReferent;
}

/**
 * The classification of one projection step in a place chain.
 *
 * - PreserveLocation: keeps the storage location (field slot, array element).
 * - PreserveReferentIdentity: keeps the identity of the referred object (Rc::clone, borrow()).
 * - DetachedValueWithWriteback: produced a detached value; valid only with complete writeback evidence.
 */
enum ProjectionKind {
	PreserveLocation;
	PreserveReferentIdentity;
	DetachedValueWithWriteback;
}

/** One projection step of a place chain, with its rendered text. */
typedef PlaceProjection = {
	var kind:ProjectionKind;
	var text:String;
}

/**
 * A resolved place: a storage location (root plus projections) or an object
 * identity, with the access intent and the evidence that every projection
 * preserves the required relationship.
 */
typedef PlacePlan = {
	var root:String;
	var projections:Array<PlaceProjection>;
	var intent:AccessIntent;
	var isPlace:Bool;
	var writeback:Null<String>;
	var verified:Bool;
}

/**
 * A mutation plan: the target place plus the intent and any writeback.
 * Valid only when the target is a place (or carries complete writeback)
 * and the intent matches the source semantics.
 */
typedef MutationPlan = {
	var target:PlacePlan;
	var intent:AccessIntent;
	var writeback:Null<String>;
	var verified:Bool;
}
