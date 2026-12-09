package qual;

/** Only TextRangeTest calls this class, so it compiles into the test tree; its signatures name TextRange, Side and Bounds. */
class QualEntry {
    public static function sideOf(range:TextRange):Side {
        return range.length() > 0 ? Trailing : Leading;
    }

    public static function boundsOf(range:TextRange):Bounds {
        return {start: range.start, end: range.end};
    }
}
