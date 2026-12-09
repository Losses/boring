package qual;

/** Library class whose name matches the CoreServices C struct `TextRange`. */
class TextRange {
    public final start:Int;
    public final end:Int;

    public function new(start:Int, end:Int) {
        this.start = start;
        this.end = end;
    }

    public function length():Int {
        return end - start;
    }
}
