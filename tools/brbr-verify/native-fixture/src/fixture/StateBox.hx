package fixture;

import fixture.Types;
import std.SortedMap;

class StateBox {
	public var items:Array<RecordItem>;
	public var count:Int;
	public var label:String;

	public function new(initialLabel:String) {
		this.items = [];
		this.count = 0;
		this.label = initialLabel;
	}

	public function pushItem(item:RecordItem):Void {
		this.items.push(item);
		this.count = this.count + 1;
	}

	public function increment(delta:Int):Void {
		this.count = this.count + delta;
	}

	public function replaceLabel(next:String):String {
		var prev = this.label;
		this.label = next;
		return VisibilityHelper.combineLabels(prev, next);
	}

	public function buildIndex():SortedMap<String, RecordItem> {
		var builder = SortedMap.builder();
		var i = 0;
		while (i < this.items.length) {
			var entry = this.items[i];
			var key = entry.label;
			builder.put(key, entry);
			i = i + 1;
		}
		return builder.build();
	}

	public function summarize():Summary {
		var total:Float = 0.0;
		var firstLabel:String = this.label;
		var i = 0;
		while (i < this.items.length) {
			var entry = this.items[i];
			if (i == 0) {
				firstLabel = entry.label;
			}
			total = total + entry.weight + FlowCases.readTagLength(entry);
			i = i + 1;
		}
		return {
			count: this.count,
			total: total,
			firstLabel: firstLabel,
		};
	}

	public static function multiUseOwnership(seed:String):String {
		var first = VisibilityHelper.combineLabels(seed, "a");
		var second = VisibilityHelper.combineLabels(seed, "b");
		var parts:Array<String> = [seed, first, second];
		var acc = "";
		var i = 0;
		while (i < parts.length) {
			acc = acc + parts[i] + "|";
			i = i + 1;
		}
		return acc + seed;
	}
}
