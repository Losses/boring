interface Describable {
	function describe():String;
}

class BaseShape implements Describable {
	public var name:String;
	public static var createdCount:Int = 0;

	public function new(name:String) {
		this.name = name;
		createdCount = createdCount + 1;
	}

	public function area():Int {
		return 0;
	}

	public function describe():String {
		return name + ":" + Std.string(area());
	}
}

class Rect implements Describable {
	public var w:Int;
	public var h:Int;

	public function new(w:Int, h:Int) {
		this.w = w;
		this.h = h;
		BaseShape.createdCount = BaseShape.createdCount + 1;
	}

	public function area():Int {
		return w * h;
	}

	public function describe():String {
		return "rect:" + Std.string(area());
	}
}

class Box<T> {
	public var value:T;

	public function new(value:T) {
		this.value = value;
	}

	public function get():T {
		return value;
	}
}

enum Expr {
	Lit(v:Int);
	Neg(e:Expr);
	Add(a:Expr, b:Expr);
	Mul(a:Expr, b:Expr);
}

class ParitySuite {
	static function identity<T>(x:T):T {
		return x;
	}

	static function applyTwice(f:(Int) -> Int, x:Int):Int {
		return f(f(x));
	}

	static function evalExpr(e:Expr):Int {
		return switch (e) {
			case Lit(v): v;
			case Neg(inner): -evalExpr(inner);
			case Add(a, b): evalExpr(a) + evalExpr(b);
			case Mul(a, b): evalExpr(a) * evalExpr(b);
		};
	}

	static function checkArithmetic():String {
		var a = 2 + 3 * 4 - 5; // 9
		var b = (17 % 5) + (100 >> 2) - (3 << 2); // 2 + 25 - 12 = 15
		var c = (0xF0 & 0x3C) | (0x05 ^ 0x03); // 0x30 | 0x06 = 0x36 = 54
		return Std.string(a) + "," + Std.string(b) + "," + Std.string(c);
	}

	static function checkControlFlow():String {
		var sum = 0;
		for (i in 1...11) {
			if (i % 2 == 0) {
				sum = sum + i;
			} else if (i == 5) {
				sum = sum + 100;
			} else {
				sum = sum + 1;
			}
		}
		var j = 10;
		var w = 0;
		while (j > 0) {
			w = w + j;
			j = j - 3;
		}
		var label = switch (sum) {
			case 134: "ok";
			case _: "bad";
		};
		return Std.string(sum) + "," + Std.string(w) + "," + label;
	}

	static function checkGenerics():String {
		var bi = new Box<Int>(42);
		var bs = new Box<String>("hi");
		return Std.string(identity(bi.get())) + "," + identity(bs.get());
	}

	static function checkEnums():String {
		var tree = Add(Mul(Lit(6), Lit(7)), Neg(Add(Lit(2), Lit(3))));
		return Std.string(evalExpr(tree));
	}

	static function checkClosures():String {
		var offset = 3;
		var fn = function(x:Int):Int {
			return x * 2 + offset;
		};
		var r = applyTwice(fn, 4); // fn(4)=11, fn(11)=25
		return Std.string(r);
	}

	static function checkStrings():String {
		var s = "hello boring world";
		var sub = s.substr(6, 6);
		var idx = s.indexOf("world");
		var parts = s.split(" ");
		var utf = "hi 世界";
		var joined = sub + ":" + Std.string(idx) + ":" + Std.string(parts.length) + ":" + utf;
		return joined;
	}

	static function checkArraysAndMaps():String {
		var arr:Array<Int> = [];
		for (i in 0...5) {
			arr.push(i * i);
		}
		var total = 0;
		for (x in arr) {
			total = total + x;
		}
		var last = arr.pop();
		var lastVal = last != null ? last : -1;
		var m = new haxe.ds.StringMap<Int>();
		m.set("alpha", 10);
		m.set("beta", 20);
		var ma = m.get("alpha");
		var mb = m.get("beta");
		var mv = (ma != null ? ma : 0) + (mb != null ? mb : 0);
		return Std.string(total) + "," + Std.string(lastVal) + "," + Std.string(arr.length) + "," + Std.string(mv);
	}

	static function checkClasses():String {
		BaseShape.createdCount = 0;
		var r = new Rect(6, 7);
		var d:Describable = r;
		return d.describe() + "," + Std.string(BaseShape.createdCount);
	}

	static function throwIfNeg(x:Int):Int {
		if (x < 0) {
			throw "neg:" + Std.string(x);
		}
		return x * 2;
	}

	static function checkExceptions():String {
		var ok = 0;
		try {
			ok = throwIfNeg(5);
		} catch (e:String) {
			ok = -1;
		}
		var caught = "none";
		try {
			throwIfNeg(-3);
		} catch (e:String) {
			caught = e;
		}
		return Std.string(ok) + "," + caught;
	}

	public static function runAll():String {
		var lines:Array<String> = [];
		lines.push("PASS:arith=" + checkArithmetic());
		lines.push("PASS:ctrl=" + checkControlFlow());
		lines.push("PASS:generics=" + checkGenerics());
		lines.push("PASS:enums=" + checkEnums());
		lines.push("PASS:closures=" + checkClosures());
		lines.push("PASS:strings=" + checkStrings());
		lines.push("PASS:collections=" + checkArraysAndMaps());
		lines.push("PASS:classes=" + checkClasses());
		lines.push("PASS:exceptions=" + checkExceptions());
		return lines.join("\n");
	}

	public static function main():Void {
		trace(runAll());
	}
}
