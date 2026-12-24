package fixture;

import fixture.Types;

class FlowCases {
	public static function guardBoth(a:Null<Int>, b:Null<Int>):Int {
		if (a == null || b == null) {
			return 0;
		}
		return a + b;
	}

	public static function readTagLength(item:Null<RecordItem>):Int {
		if (item != null && item.tag != null) {
			return item.tag.length;
		}
		return 0;
	}

	public static function scoreKind(kind:EntryKind):Int {
		switch (kind) {
			case KAlpha(v):
				return VisibilityHelper.scaled(v);
			default:
				return Score.DEFAULT;
		}
	}

	public static function optionalParams(base:Int, ?scale:Int, ?offset:Float, ?note:String):Float {
		var s:Int = scale != null ? scale : 1;
		var o:Float = offset != null ? offset : 0.0;
		var noteBonus:Int = note != null ? note.length : 0;
		return widenCall(base * s + noteBonus) + o;
	}

	public static function widenCall(v:Float):Float {
		return v + Ratio.HALF;
	}

	public static function widenTernaryAndBlock(flag:Bool, count:Int, base:Float):Float {
		var picked:Float = flag ? count : base;
		var fromBlock:Float = if (count > 0) {
			var n:Int = count;
			n;
		} else {
			base;
		};
		return picked + fromBlock + widenCall(count);
	}
}
