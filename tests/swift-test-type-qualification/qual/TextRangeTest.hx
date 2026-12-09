package qual;

import std.Test;

/** Test-tree file that names library types and calls Math.pow, which imports Foundation. */
class TextRangeTest {
    @:test("library types named from the test tree resolve through the library module")
    public static function namesLibraryTypes():Void {
        final range:TextRange = new TextRange(2, 5);
        final side:Side = QualEntry.sideOf(range);
        final bounds:Bounds = QualEntry.boundsOf(range);
        final probe:TextRangeProbe = TextRangeProbe.of(range);
        final picked:TextRange = TextRangeProbe.first([probe.range, range]);
        Test.equals(3, picked.length());
        Test.equals(true, side == Trailing);
        Test.equals(5, bounds.end);
        Test.equals(8.0, Math.pow(2.0, 3.0));
    }
}
