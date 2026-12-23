package probe;

import std.SortedMap;

@:dataClass
class RangeBox {
    public var start:Int;
    public var end:Int;
    public function new(start:Int, end:Int) {
        this.start = start;
        this.end = end;
    }
}

@:dataClass
class PaintStyle {
    public var background:String;
    public function new(background:String) {
        this.background = background;
    }
}

@:dataClass
class TextSpan {
    public var paint:PaintStyle;
    public function new(paint:PaintStyle) {
        this.paint = paint;
    }
}

@:dataClass
class Segment {
    public var span:TextSpan;
    public function new(span:TextSpan) {
        this.span = span;
    }
}

@:dataClass
class Decision {
    public var range:RangeBox;
    public function new(range:RangeBox) {
        this.range = range;
    }
}

@:dataClass
class NestedHolder {
    public var range:RangeBox;
    public function new(range:RangeBox) {
        this.range = range;
    }
}

@:dataClass
class LeafMid {
    public var items1:Array<Int>;
    public var items2:Array<Int>;
    public var mapLeaf:SortedMap<Int, Array<Int>>;
    public var optItems:Null<Array<Int>>;
    public function new(items1:Array<Int>, items2:Array<Int>, mapLeaf:SortedMap<Int, Array<Int>>, optItems:Null<Array<Int>>) {
        this.items1 = items1;
        this.items2 = items2;
        this.mapLeaf = mapLeaf;
        this.optItems = optItems;
    }
}

@:dataClass
class LeafOuter {
    public var mid:LeafMid;
    public function new(mid:LeafMid) {
        this.mid = mid;
    }
}

@:dataClass
class LeafPair {
    public var first:Array<Int>;
    public var second:Array<Int>;
    public var mapped:SortedMap<Int, Array<Int>>;
    public function new(first:Array<Int>, second:Array<Int>, mapped:SortedMap<Int, Array<Int>>) {
        this.first = first;
        this.second = second;
        this.mapped = mapped;
    }
}

class HandleLeaf {
    public var nonCopyLeaf:Array<Int>;
    public function new(nonCopyLeaf:Array<Int>) {
        this.nonCopyLeaf = nonCopyLeaf;
    }
}

class HandleMid {
    public var handle:HandleLeaf;
    public function new(handle:HandleLeaf) {
        this.handle = handle;
    }
}

class PolicyACloneElision {
    public static final DEFAULT_PAINT:PaintStyle = new PaintStyle("#fff");
    public static final DEFAULT_RANGE:RangeBox = new RangeBox(10, 20);

    public var nested:NestedHolder;
    public var items:Array<Int>;
    public var counter:Int;
    public var midHandle:HandleMid;

    public function new(nested:NestedHolder, items:Array<Int>, midHandle:HandleMid) {
        this.nested = nested;
        this.items = items;
        this.counter = 0;
        this.midHandle = midHandle;
    }

    public static function segmentBackground(segment:Segment):String {
        return segment.span.paint.background;
    }

    public static function decisionStart(decision:Decision):Int {
        return decision.range.start;
    }

    public function nestedRangeStart():Int {
        return this.nested.range.start;
    }

    public static function ownedArrayToString(items:Array<Int>):String {
        return Std.string(items);
    }

    public function reentrantArrayToString():String {
        this.counter += 1;
        return Std.string(this.items);
    }

    public static function staticPaint():PaintStyle {
        return DEFAULT_PAINT;
    }

    public static function staticRangeStart():Int {
        return DEFAULT_RANGE.start;
    }

    static function consumePair(a:Array<Int>, b:Array<Int>, m:SortedMap<Int, Array<Int>>):Int {
        var extra = m.get(1);
        return a.length + b.length + (extra != null ? extra.length : 0);
    }

    /**
        Adversarial Blocker 1 test: owned local nested projection reading
        two non-Copy, non-null Array leaves plus a SortedMap leaf into calls and
        a struct literal (must not trigger E0382 partial move).
    **/
    public static function multiLevelNonCopyLeaves():Int {
        var builder:SortedMapBuilder<Int, Array<Int>> = SortedMap.builder();
        builder.put(1, [7, 8]);
        var x = new LeafOuter(new LeafMid([1, 2], [3, 4, 5], builder.build(), [9]));
        var c = consumePair(x.mid.items1, x.mid.items2, x.mid.mapLeaf);
        var pair = new LeafPair(x.mid.items1, x.mid.items2, x.mid.mapLeaf);
        return c + pair.first.length + pair.second.length + pair.mapped.size() + x.mid.items1.length;
    }

    /**
        Adversarial nullable non-Copy leaf on nested projection.
    **/
    public static function multiLevelNullableNonCopyLeaf():Int {
        var builder:SortedMapBuilder<Int, Array<Int>> = SortedMap.builder();
        var x = new LeafOuter(new LeafMid([1], [2], builder.build(), [10, 20]));
        var first:Null<Array<Int>> = x.mid.optItems;
        var second:Null<Array<Int>> = x.mid.optItems;
        return (first != null ? first.length : 0) + (second != null ? second.length : 0);
    }

    /**
        Adversarial Rc<RefCell<...>> nested chain reading a non-Copy leaf.
    **/
    public function nestedRcNonCopyLeaf():Int {
        var a = this.midHandle.handle.nonCopyLeaf;
        var b = this.midHandle.handle.nonCopyLeaf;
        return a.length + b.length;
    }

    /**
        Adversarial nested Array<Array<Int>> and SortedMap<Int, Array<Int>> Std.string.
    **/
    public static function nestedContainersToString():String {
        var matrix:Array<Array<Int>> = [[1, 2], [3, 4]];
        var builder:SortedMapBuilder<Int, Array<Int>> = SortedMap.builder();
        builder.put(1, [5, 6]);
        var m = builder.build();
        return Std.string(matrix) + "|" + Std.string(m);
    }

    /**
        Adversarial Blocker 2 test: array-literal element read of a non-Copy
        vec/struct must still clone cleanly even though the rendered string
        starts with `vec![`.
    **/
    public static function literalElementNonCopyRead(idx:Int):Int {
        var a = [1, 2, 3];
        var b = [4, 5];
        var first:Array<Int> = [a, b][idx];
        var p1 = new RangeBox(10, 20);
        var p2 = new RangeBox(30, 40);
        var picked:RangeBox = [p1, p2][idx];
        return first.length + picked.start;
    }

    public static function run():Bool {
        var seg = new Segment(new TextSpan(new PaintStyle("#123")));
        if (segmentBackground(seg) != "#123") return false;

        var dec = new Decision(new RangeBox(7, 14));
        if (decisionStart(dec) != 7) return false;

        var holder = new PolicyACloneElision(
            new NestedHolder(new RangeBox(42, 99)),
            [1, 2, 3],
            new HandleMid(new HandleLeaf([100, 200, 300]))
        );
        if (holder.nestedRangeStart() != 42) return false;

        if (ownedArrayToString([4, 5, 6]) != "[4, 5, 6]") return false;
        if (holder.reentrantArrayToString() != "[1, 2, 3]") return false;
        if (holder.counter != 1) return false;

        if (staticPaint().background != "#fff") return false;
        if (staticRangeStart() != 10) return false;

        if (multiLevelNonCopyLeaves() != 15) return false;
        if (multiLevelNullableNonCopyLeaf() != 4) return false;
        if (holder.nestedRcNonCopyLeaf() != 6) return false;
        if (nestedContainersToString() != "[[1, 2], [3, 4]]|{1=[5, 6]}") return false;
        if (literalElementNonCopyRead(0) != 13) return false;

        return true;
    }
}
