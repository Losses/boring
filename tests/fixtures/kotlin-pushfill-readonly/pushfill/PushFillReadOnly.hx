package pushfill;

import std.ReadOnlyArray;

class PushFillReadOnly {
    public static function collectEvens(count:Int):ReadOnlyArray<Int> {
        final out:Array<Int> = new Array<Int>();
        for (i in 0...count) {
            if (i % 2 == 0) {
                out.push(i);
            }
        }
        return out;
    }

    public static function collectDoubled(count:Int):ReadOnlyArray<Int> {
        final out:Array<Int> = [];
        for (i in 0...count) {
            out.push(i * 2);
        }
        return out;
    }
}
