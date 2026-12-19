package probe;

import std.SortedMap;
import std.SortedSet;

class BorrowHelper {
    public static function mutate(target:ReadOnlyReceiverBorrow):Int {
        return target.bumpAndKey();
    }
}

class MutatingValue {
    final owner:ReadOnlyReceiverBorrow;
    public function new(owner:ReadOnlyReceiverBorrow) {
        this.owner = owner;
    }
    public function toString():String {
        final k = this.owner.bumpAndKey();
        return "v" + k + ":" + this.owner.calls;
    }
}

typedef TableHolder = {
    final table:SortedMap<Int, Int>;
}

class ReadOnlyReceiverBorrow {
    public final items:Array<Int>;
    public final table:SortedMap<Int, Int>;
    public var optTable:Null<SortedMap<Int, Int>>;
    public var optHolder:Null<TableHolder>;
    public var nestedMap:SortedMap<Int, SortedSet<Int>>;
    public var reentrantTable:SortedMap<Int, MutatingValue>;
    public final tags:SortedSet<Int>;
    public final indexList:Array<Int>;
    public final recordItems:Array<Int>;
    public var calls:Int;

    public function new() {
        this.items = [10, 20, 30];
        final mb:SortedMapBuilder<Int, Int> = SortedMap.builder();
        mb.put(1, 100);
        mb.put(2, 200);
        this.table = mb.build();
        this.optTable = null;
        this.optHolder = null;
        final rmb:SortedMapBuilder<Int, MutatingValue> = SortedMap.builder();
        this.reentrantTable = rmb.build();
        final sb:SortedSetBuilder<Int> = SortedSet.builder();
        sb.put(1);
        sb.put(3);
        this.tags = sb.build();
        final nsb:SortedSetBuilder<Int> = SortedSet.builder();
        nsb.put(1);
        nsb.put(3);
        final nmb:SortedMapBuilder<Int, SortedSet<Int>> = SortedMap.builder();
        nmb.put(1, nsb.build());
        this.nestedMap = nmb.build();
        this.indexList = [0, 1, 2];
        this.recordItems = [7, 8, 9];
        this.calls = 0;
    }

    public function initOptTable(m:SortedMap<Int, Int>):Void {
        this.optTable = m;
    }

    public function initOptHolder(m:SortedMap<Int, Int>):Void {
        this.optHolder = { table: m };
    }

    public function initReentrant():Void {
        final rmb:SortedMapBuilder<Int, MutatingValue> = SortedMap.builder();
        rmb.put(1, new MutatingValue(this));
        this.reentrantTable = rmb.build();
    }

    public function totalLength():Int {
        var sum = 0;
        for (i in 0...this.items.length) {
            sum += this.items[i];
        }
        return this.items.length + sum;
    }

    public function tableSummary(key:Int):Int {
        if (!this.table.has(key)) {
            return this.table.size();
        }
        final v = this.table.get(key);
        final first = this.table.keyAt(0) + this.table.valueAt(0);
        return (v != null ? v : 0) + first + (this.tags.has(key) ? 1 : 0);
    }

    public function bumpAndKey():Int {
        this.calls += 1;
        return 2;
    }

    public function lookupWithMutatingArg():Int {
        final v = this.table.get(this.bumpAndKey());
        return (v != null ? v : 0) + this.calls;
    }

    public static function lookupWithAliasedLocals(localA:ReadOnlyReceiverBorrow, localB:ReadOnlyReceiverBorrow):Int {
        final v = localA.table.get(localB.bumpAndKey());
        return (v != null ? v : 0) + localB.calls;
    }

    public function lookupWithEscapedRoot():Int {
        final v = this.table.get(BorrowHelper.mutate(this));
        return (v != null ? v : 0) + this.calls;
    }

    public function lookupWithCallback(cb:Void->Int):Int {
        final v = this.table.get(cb());
        return (v != null ? v : 0) + this.calls;
    }

    static function pickArray(a:Array<Int>):Array<Int> {
        return a;
    }

    public function nestedSubExprLength(arr:Array<Array<Int>>):Int {
        final first = arr[this.indexList[0]].length;
        final second = pickArray(this.recordItems).length;
        return first + second;
    }

    public function mapLookupWithMutatingArg():Int {
        final has = this.table.has(this.bumpAndKey());
        final v = this.table.get(this.bumpAndKey());
        return (has ? 1 : 0) + (v != null ? v : 0) + this.calls;
    }

    public function parenLookupWithMutatingArg():Int {
        final v = (this.table).get(this.bumpAndKey());
        return (v != null ? v : 0) + this.calls;
    }

    public function optLookupWithMutatingArg():Int {
        final v = this.optTable.get(this.bumpAndKey());
        return (v != null ? v : 0) + this.calls;
    }

    public function optHolderLookupWithMutatingArg():Int {
        final v = this.optHolder.table.get(this.bumpAndKey());
        return (v != null ? v : 0) + this.calls;
    }

    public function nestedMapToString():String {
        return Std.string(this.nestedMap);
    }

    public function reentrantToString():String {
        return Std.string(this.reentrantTable);
    }

    public function parenToString():String {
        return Std.string((this.table));
    }

    public static function ownedMapToString(m:SortedMap<Int, Int>):String {
        return Std.string(m);
    }

    public function toString():String {
        return Std.string(this.table) + "|" + Std.string(this.tags);
    }

    public static function run():Bool {
        final obj = new ReadOnlyReceiverBorrow();
        final aliased = new ReadOnlyReceiverBorrow();
        final aliasedOk = lookupWithAliasedLocals(aliased, aliased) == 201;
        final escaped = new ReadOnlyReceiverBorrow();
        final escapedOk = escaped.lookupWithEscapedRoot() == 201;
        final cbObj = new ReadOnlyReceiverBorrow();
        final cbOk = cbObj.lookupWithCallback(() -> cbObj.bumpAndKey()) == 201;
        final nestedOk = obj.nestedSubExprLength([[1, 2], [3]]) == 5;
        final mapObj = new ReadOnlyReceiverBorrow();
        final mapOk = mapObj.mapLookupWithMutatingArg() == 203;
        final parenObj = new ReadOnlyReceiverBorrow();
        final parenOk = parenObj.parenLookupWithMutatingArg() == 201;
        final optObj = new ReadOnlyReceiverBorrow();
        optObj.initOptTable(obj.table);
        final optOk = optObj.optLookupWithMutatingArg() == 201;
        final optHolderObj = new ReadOnlyReceiverBorrow();
        optHolderObj.initOptHolder(obj.table);
        final optHolderOk = optHolderObj.optHolderLookupWithMutatingArg() == 201;
        final nestedMapStr = obj.nestedMapToString();
        final nestedMapOk = nestedMapStr.indexOf("1=") >= 0 && nestedMapStr.indexOf("1") >= 0 && nestedMapStr.indexOf("3") >= 0;
        final reentrantObj = new ReadOnlyReceiverBorrow();
        reentrantObj.initReentrant();
        final reentrantStr = reentrantObj.reentrantToString();
        final reentrantOk = reentrantStr.indexOf("v2:1") >= 0 && reentrantObj.calls == 1;
        final parenStr = obj.parenToString();
        final parenStrOk = parenStr.indexOf("1=100") >= 0 && parenStr.indexOf("2=200") >= 0;
        final ownedStr = ownedMapToString(obj.table);
        final ownedStrOk = ownedStr.indexOf("1=100") >= 0 && ownedStr.indexOf("2=200") >= 0;
        final str = obj.toString();
        final strOk = str.indexOf("1=100") >= 0 && str.indexOf("2=200") >= 0 && str.indexOf("1") >= 0 && str.indexOf("3") >= 0;
        return obj.totalLength() == 63
            && obj.tableSummary(1) == 202
            && obj.tableSummary(9) == 2
            && obj.lookupWithMutatingArg() == 201
            && aliasedOk
            && escapedOk
            && cbOk
            && nestedOk
            && mapOk
            && parenOk
            && optOk
            && optHolderOk
            && nestedMapOk
            && reentrantOk
            && parenStrOk
            && ownedStrOk
            && strOk;
    }
}
