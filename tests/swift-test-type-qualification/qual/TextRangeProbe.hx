package qual;

/** Test-tree class: only TextRangeTest references it. */
class TextRangeProbe {
    public final range:TextRange;

    public function new(range:TextRange) {
        this.range = range;
    }

    public static function of(range:TextRange):TextRangeProbe {
        return new TextRangeProbe(range);
    }

    public static function first<T>(items:Array<T>):T {
        return items[0];
    }
}
