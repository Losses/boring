package probe;

import std.SortedMap;
import std.SortedSet;

enum ProbeErrorKind {
    Boom;
}

class ProbeException extends haxe.Exception {
    public final kind:ProbeErrorKind;

    public static function messageFor(kind:ProbeErrorKind):String {
        return switch (kind) {
            case Boom: "boom";
        };
    }

    public function new(kind:ProbeErrorKind) {
        super(messageFor(kind));
        this.kind = kind;
    }
}

class OwnedStringBox {
    public final text:String;
    public final items:Array<Int>;

    public function new(text:String, items:Array<Int>) {
        this.text = text;
        this.items = items;
    }
}

class Holder {
    public var text:String;
    public var items:Array<Int>;
    public var counter:Int;

    public function new(text:String, items:Array<Int>) {
        this.text = text;
        this.items = items;
        this.counter = 0;
    }

    public function bumpAndSuffix():String {
        counter += 1;
        text = text + "!";
        return text;
    }

    public function concatWithMutatingSibling():Int {
        return Piece2AllocElision.pairLen(text, bumpAndSuffix());
    }

    public function snapshot():OwnedStringBox {
        return new OwnedStringBox(text, items);
    }

    public function directTextLen():Int {
        return Piece2AllocElision.strLen(text);
    }

    public function mutateText(suffix:String):Int {
        counter += 1;
        text = text + ":" + suffix;
        return text.length;
    }

    public function mutateWithSelfText():Int {
        return mutateText(text);
    }
}

@:dataClass
class ValueHolder {
    public var text:String;
    public var counter:Int;

    public function new(text:String) {
        this.text = text;
        this.counter = 0;
    }

    public function bumpAndSuffix():String {
        counter += 1;
        text = text + "!";
        return text;
    }

    public function concatWithMutatingSibling():Int {
        return Piece2AllocElision.pairLen(text, bumpAndSuffix());
    }

    public function mutateText(suffix:String):Int {
        counter += 1;
        text = text + ":" + suffix;
        return text.length;
    }

    public function mutateWithSelfText():Int {
        return mutateText(text);
    }
}

class Piece2AllocElision {
    public static function strLen(s:String):Int {
        return s.length;
    }

    public static function pairLen(a:String, b:String):Int {
        return a.length + b.length;
    }

    public static function readBoxTextLen(box:OwnedStringBox):Int {
        return strLen(box.text);
    }

    public static function buildMapSingleUse():SortedMap<Int, Int> {
        final b:SortedMapBuilder<Int, Int> = SortedMap.builder();
        b.put(1, 10);
        b.put(2, 20);
        return b.build();
    }

    public static function buildSetSingleUse():SortedSet<Int> {
        final b:SortedSetBuilder<Int> = SortedSet.builder();
        b.put(3);
        b.put(4);
        return b.build();
    }

    public static function buildMapReused():Int {
        final b:SortedMapBuilder<Int, Int> = SortedMap.builder();
        b.put(1, 10);
        final first = b.build();
        b.put(2, 20);
        final second = b.build();
        return first.size() + second.size();
    }

    public static function buildSetInLoop():Int {
        final b:SortedSetBuilder<Int> = SortedSet.builder();
        var total = 0;
        var i = 0;
        while (i < 3) {
            b.put(i);
            final snap = b.build();
            total += snap.size();
            i += 1;
        }
        return total;
    }

    public static function buildSetDeclaredInsideLoop():Int {
        var total = 0;
        var i = 0;
        while (i < 3) {
            final b:SortedSetBuilder<Int> = SortedSet.builder();
            b.put(i);
            total += b.build().size();
            i += 1;
        }
        return total;
    }

    public static function buildMapPutWithOwnBuild():Int {
        final b:SortedMapBuilder<Int, Int> = SortedMap.builder();
        b.put(1, 10);
        b.put(2, b.build().size());
        return b.build().size();
    }

    public static function buildMapUseInCatch():Int {
        final b:SortedMapBuilder<Int, Int> = SortedMap.builder();
        b.put(1, 10);
        final snap = b.build();
        final outcome:std.Result<Int, ProbeErrorKind> = snap.size() == 1 ? std.Result.Err(Boom) : std.Result.Ok(snap.size());
        return switch (outcome) {
            case Ok(v): v;
            case Err(_):
                b.put(2, 20);
                b.build().size();
        };
    }

    public static function run():Bool {
        final box = new OwnedStringBox("hello", [1, 2, 3]);
        if (readBoxTextLen(box) != 5) return false;
        final h = new Holder("abc", [4, 5]);
        if (h.directTextLen() != 3) return false;
        if (h.concatWithMutatingSibling() != 7) return false;
        if (h.mutateWithSelfText() != 9) return false;
        final vh = new ValueHolder("xyz");
        if (vh.concatWithMutatingSibling() != 7) return false;
        if (vh.mutateWithSelfText() != 9) return false;
        final snap = h.snapshot();
        if (snap.items.length != 2) return false;
        final m = buildMapSingleUse();
        if (m.size() != 2 || m.get(1) != 10) return false;
        final s = buildSetSingleUse();
        if (s.size() != 2 || !s.has(3)) return false;
        if (buildMapReused() != 3) return false;
        if (buildSetInLoop() != 6) return false;
        if (buildSetDeclaredInsideLoop() != 3) return false;
        if (buildMapPutWithOwnBuild() != 2) return false;
        if (buildMapUseInCatch() != 2) return false;
        final cb = function(s:String):Int {
            h.counter += 1;
            h.text = h.text + "+" + s;
            return h.text.length;
        };
        if (cb(h.text) != 19) return false;
        return true;
    }
}
