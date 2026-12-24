package fixture;

typedef RecordItem = {
	id:Int,
	label:String,
	weight:Float,
	tag:Null<String>,
};

typedef Summary = {
	count:Int,
	total:Float,
	firstLabel:String,
};

@:valueType abstract Score(Int) from Int to Int {
	public static inline var BASE:Int = 10;
	public static var DEFAULT:Int = 0;

	public inline function new(v:Int) {
		this = v;
	}

	public inline function value():Int {
		return this;
	}
}

@:valueType abstract Ratio(Float) from Float to Float {
	public static inline var HALF:Float = 0.5;
	public static var ONE:Float = 1.0;

	public inline function new(v:Float) {
		this = v;
	}

	public inline function value():Float {
		return this;
	}
}

enum EntryKind {
	KAlpha(value:Int);
	KBeta(name:String);
	KGamma;
}

class VisibilityHelper {
	private static function secretScale(x:Int):Int {
		return x * 2 + 1;
	}

	public static function scaled(x:Int):Int {
		return secretScale(x);
	}

	public static function combineLabels(a:String, b:String):String {
		return a + ":" + b;
	}
}
