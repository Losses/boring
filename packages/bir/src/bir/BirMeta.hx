package bir;

/**
 * Canonical metadata names shared between `TyperLowerSync`, `BirVerify`,
 * and `BirToBbc`.
 *
 * Runtime metadata entries carry lifecycle, dispatch, and fault semantics
 * through BIR. Trait registration entries remain separate so declaration
 * metadata cannot be confused with expression metadata.
 */
class BirMeta {
	// Runtime expression metadata names.
	public static inline var DROP_LOCAL:String = "drop_local";
	public static inline var MOVE_LOCAL:String = "move_local";
	public static inline var MATCH_VARIANT:String = "match_variant";
	public static inline var MATCH_VARIANT_PARAM:String = "match_variant_param";
	public static inline var PANIC_ARITH:String = "panic_arith";
	public static inline var PANIC:String = "panic";
	public static inline var FAULT_BOUNDARY:String = "fault_boundary";
	public static inline var DECIMAL128:String = "decimal128";
	public static inline var PROPAGATE:String = "propagate";
	public static inline var DEFER:String = "defer";
	public static inline var INT64_LIT:String = "int64_lit";
	public static inline var MAP_LITERAL:String = "map_literal";
	public static inline var LET_ELSE:String = "let_else";
	public static inline var IS:String = "is";

	// Trait registration metadata names on declarations.
	public static inline var IMPL:String = "beep.impl";
	public static inline var IMPL_IFACE:String = "beep.impl_iface";
}
