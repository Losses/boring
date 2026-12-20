/**
 * A class record (feature spec 27): public constructor-parameter fields,
 * a validating constructor body, and a getter-only property. The
 * `@:dataClass` marker renders the Kotlin tree as a data class; record
 * behavior on stage 1 and the other trees comes from the std record
 * macros (std.RecordCopy, std.RecordEq, std.RecordStr).
 */

package boring;

import std.Result;

@:dataClass
class ValueRecord {
    public final start:Int;
    public final end:Int;
    public final label:String;

    public var length(get, never):Int;

    public function new(start:Int, end:Int, label:String) {
        this.start = start;
        this.end = end;
        this.label = label;
    }

    public static function create(start:Int, end:Int, label:String):Result<ValueRecord, ValueError> {
        if (start > end) {
            return Err(StartAfterEnd);
        }
        if (start < 0) {
            return Err(NegativeStart);
        }
        return Ok(new ValueRecord(start, end, label));
    }

    public function get_length():Int {
        return end - start;
    }
}
