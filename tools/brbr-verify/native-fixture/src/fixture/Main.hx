package fixture;

import fixture.Types;

class Main {
	public static function run():Summary {
		var items:Array<RecordItem> = [
			{id: 1, label: "alpha", weight: 1.5, tag: "ok"},
			{id: 2, label: "beta", weight: 2, tag: null},
		];

		var box = new StateBox("init");
		var i = 0;
		while (i < items.length) {
			box.pushItem(items[i]);
			i = i + 1;
		}

		box.increment(FlowCases.guardBoth(3, 4));
		var renamed = box.replaceLabel("ready");
		var scoreSum = FlowCases.scoreKind(EntryKind.KAlpha(Score.BASE))
			+ FlowCases.scoreKind(EntryKind.KGamma);
		var optTotal = FlowCases.optionalParams(scoreSum)
			+ FlowCases.optionalParams(2, 3, 1.25, renamed);
		var widenTotal = FlowCases.widenTernaryAndBlock(true, box.count, Ratio.ONE);

		var table = box.buildIndex();
		var found = table.get("alpha");
		var extra:Int = found != null ? found.id : 0;
		var hasBeta:Bool = table.has("beta");
		var mapSize:Int = table.size();
		var firstKey:String = mapSize > 0 ? table.keyAt(0) : "";
		var firstVal:Float = mapSize > 0 ? table.valueAt(0).weight : 0.0;
		var ownership = StateBox.multiUseOwnership(firstKey);

		var baseSummary = box.summarize();
		var finalTotal:Float = baseSummary.total + optTotal + widenTotal + extra + firstVal + (hasBeta ? 1 : 0) + ownership.length;

		return {
			count: baseSummary.count + mapSize,
			total: finalTotal,
			firstLabel: baseSummary.firstLabel,
		};
	}

	public static function main():Void {
		var s = run();
		trace(s.firstLabel);
	}
}
