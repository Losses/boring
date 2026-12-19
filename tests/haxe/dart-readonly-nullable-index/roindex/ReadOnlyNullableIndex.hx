package roindex;

import std.ReadOnlyArray;

/**
	Regression fixture for initializing a non-null Haxe `Int` local from a
	mutable `Null<Int>` local inside `if (next != null)` when indexing a
	`std.ReadOnlyArray<Int>` (which inlines a local binding `index = next`).
	Dart does not promote mutable locals captured in closures/IIFEs, so the
	initializer must unwrap `next!` so Dart infers `int`.
**/
class ReadOnlyNullableIndex {
    public static function pickMutable(items:ReadOnlyArray<Int>, initial:Null<Int>):Int {
        var next:Null<Int> = initial;
        if (next != null && next < 0) {
            next = null;
        }
        if (next != null) {
            final value = items[next];
            return value;
        }
        return -1;
    }

    public static function pickViaLocal(items:ReadOnlyArray<Int>, initial:Null<Int>):Int {
        var next:Null<Int> = initial;
        if (next != null && next < 0) {
            next = null;
        }
        if (next != null) {
            final index:Int = next;
            return items[index];
        }
        return -1;
    }

    public static function pickReassignedAfter(items:ReadOnlyArray<Int>, initial:Null<Int>):Int {
        var next:Null<Int> = initial;
        var out = -1;
        if (next != null) {
            final index:Int = next;
            out = items[index];
            next = null;
        }
        return out;
    }
}
