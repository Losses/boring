package gap;

import std.ReadOnlyArray;

enum GapChoice {
	One;
	Two;
}

enum GapFault {
	Only(tag:String);
}

class GapException extends haxe.Exception {
	public final fault:GapFault;

	public function new(fault:GapFault) {
		this.fault = fault;
		super(GapException.describe(fault));
	}

	public static function describe(f:GapFault):String {
		return switch (f) {
			case Only(tag): tag;
		};
	}
}

class Gap {
	public static function sourceFirst():Array<Int>
		return [1, 2];

	public static function sourceSecond():Array<Int>
		return [3];

	// CONTROL: ternary initializer, destination ReadOnlyArray.
	public static function controlTernary(flag:Bool):Int {
		var view:ReadOnlyArray<Int> = flag ? sourceFirst() : sourceSecond();
		return view.length;
	}

	// GAP CANDIDATE A: switch initializer, destination ReadOnlyArray.
	public static function switchLocal(choice:GapChoice):Int {
		var view:ReadOnlyArray<Int> = switch (choice) {
			case One: sourceFirst();
			case Two: sourceSecond();
		};
		return view.length;
	}

	// GAP CANDIDATE B: Result switch initializer, destination ReadOnlyArray.
	public static function tryLocal(flag:Bool):Int {
		final first:ReadOnlyArray<Int> = sourceFirst();
		final outcome:std.Result<ReadOnlyArray<Int>, GapFault> = flag ? Err(GapFault.Only("boom")) : Ok(first);
		var view:ReadOnlyArray<Int> = switch (outcome) {
			case Ok(v): v;
			case Err(_): sourceSecond();
		};
		return view.length;
	}

	// CONTRAST: switch in return position; currentReturnType is ReadOnlyArray.
	public static function switchReturnPosition(choice:GapChoice):ReadOnlyArray<Int> {
		return switch (choice) {
			case One: sourceFirst();
			case Two: sourceSecond();
		};
	}
}

class GapExtra {
	// CONTRAST 2: switch in return position, arm value is a plain local.
	public static function switchReturnLocal(choice:GapChoice, values:Array<Int>):ReadOnlyArray<Int> {
		return switch (choice) {
			case One: values;
			case Two: values;
		};
	}

	// CONTROL 2: ternary in return position.
	public static function ifReturnPosition(flag:Bool):ReadOnlyArray<Int> {
		return flag ? Gap.sourceFirst() : Gap.sourceSecond();
	}

	// GAP CANDIDATE C: switch expression as an argument (expression position).
	public static function switchArgument(choice:GapChoice):Int {
		return consume(switch (choice) {
			case One: Gap.sourceFirst();
			case Two: Gap.sourceSecond();
		});
	}

	public static function consume(view:ReadOnlyArray<Int>):Int {
		return view.length;
	}
}

class GapStatics {
	// Static read-only array field: routes through SwiftDecl's own
	// prepare/render calls.
	public static final values:ReadOnlyArray<Int> = [41];
}

class GapExplicitReturn {
	// A switch arm written with an explicit `return` statement.
	public static function switchExplicitReturn(choice:GapChoice):ReadOnlyArray<Int> {
		switch (choice) {
			case One: return Gap.sourceFirst();
			case Two: return Gap.sourceSecond();
		}
		return Gap.sourceFirst();
	}
}

class GapPaths {
	static var slot:ReadOnlyArray<Int> = [];

	// GAP CANDIDATE D: Result switch in return position.
	public static function tryReturn(flag:Bool):ReadOnlyArray<Int> {
		final first:ReadOnlyArray<Int> = Gap.sourceFirst();
		final outcome:std.Result<ReadOnlyArray<Int>, GapFault> = flag ? std.Result.Err(GapFault.Only("x")) : std.Result.Ok(first);
		return switch (outcome) {
			case Ok(v): v;
			case Err(_): Gap.sourceSecond();
		};
	}

	// GAP CANDIDATE E: assignment whose value is a switch.
	public static function switchAssignPath(choice:GapChoice):Int {
		slot = switch (choice) {
			case One: Gap.sourceFirst();
			case Two: Gap.sourceSecond();
		};
		return slot.length;
	}
}

class GapPaths2 {
	// Statement-position switch (switchStatement, call site 822).
	public static function switchStatementPath(choice:GapChoice):Int {
		var view:ReadOnlyArray<Int> = [];
		switch (choice) {
			case One: view = Gap.sourceFirst();
			case Two: view = Gap.sourceSecond();
		}
		return view.length;
	}

	// Statement-position Result switch.
	public static function tryStatementAssignPath(flag:Bool):Int {
		var view:ReadOnlyArray<Int> = [];
		final first:ReadOnlyArray<Int> = Gap.sourceFirst();
		final outcome:std.Result<ReadOnlyArray<Int>, GapFault> = flag ? std.Result.Err(GapFault.Only("y")) : std.Result.Ok(first);
		switch (outcome) {
			case Ok(v): view = v;
			case Err(_): view = Gap.sourceSecond();
		}
		return view.length;
	}
}
