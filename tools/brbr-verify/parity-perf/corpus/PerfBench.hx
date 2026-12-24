enum BenchNode {
	Leaf(v:Int);
	Branch(left:BenchNode, right:BenchNode, op:Int);
}

class PerfBench {
	// (a) Tight integer / arithmetic loop (LCG + bitwise mixing checksum)
	public static function benchIntLoop():Int {
		var x = 1234567;
		var acc = 0;
		var i = 0;
		while (i < 500000) {
			x = (x * 1664525 + 1013904223) & 0x7FFFFFFF;
			acc = (acc + (x ^ (i * 31))) & 0x3FFFFFFF;
			i = i + 1;
		}
		return acc;
	}

	// (b) Array push / iterate / transform loop
	public static function benchArrayLoop():Int {
		var arr:Array<Int> = [];
		var i = 0;
		while (i < 40000) {
			arr.push((i * 17 + 3) & 0xFFFF);
			i = i + 1;
		}
		var j = 0;
		while (j < arr.length) {
			var v = arr[j];
			arr[j] = (v * 3 + (j & 7)) & 0xFFFF;
			j = j + 1;
		}
		var sum = 0;
		var k = 0;
		while (k < arr.length) {
			sum = (sum + arr[k]) & 0x3FFFFFFF;
			k = k + 1;
		}
		return sum;
	}

	// (c) String building / scanning / splitting workload
	public static function benchStringWork():Int {
		var sb = "";
		var i = 0;
		while (i < 1500) {
			sb = sb + "item" + Std.string(i % 97) + ",";
			i = i + 1;
		}
		var parts = sb.split(",");
		var acc = 0;
		var p = 0;
		while (p < parts.length) {
			var s = parts[p];
			acc = (acc + s.length) & 0x3FFFFFFF;
			if (s.indexOf("4") >= 0) {
				acc = (acc + 1) & 0x3FFFFFFF;
			}
			p = p + 1;
		}
		return acc;
	}

	// (d) Enum/ADT dispatch & recursive tree traversal
	static function buildTree(depth:Int, seed:Int):BenchNode {
		if (depth <= 0) {
			return Leaf((seed * 13 + 7) & 0xFF);
		}
		return Branch(
			buildTree(depth - 1, seed * 2 + 1),
			buildTree(depth - 1, seed * 2 + 2),
			depth & 1
		);
	}

	static function evalTree(n:BenchNode):Int {
		return switch (n) {
			case Leaf(v): v;
			case Branch(left, right, op):
				var lv = evalTree(left);
				var rv = evalTree(right);
				if (op == 0) {
					(lv + rv) & 0x3FFFFFFF;
				} else {
					(lv ^ (rv + 1)) & 0x3FFFFFFF;
				}
		};
	}

	public static function benchAdtTree():Int {
		var root = buildTree(12, 1);
		var acc = 0;
		var i = 0;
		while (i < 40) {
			acc = (acc + evalTree(root)) & 0x3FFFFFFF;
			i = i + 1;
		}
		return acc;
	}

	public static function runChecksums():String {
		var lines:Array<String> = [];
		lines.push("CHECKSUM:int_loop=" + Std.string(benchIntLoop()));
		lines.push("CHECKSUM:array_loop=" + Std.string(benchArrayLoop()));
		lines.push("CHECKSUM:string_work=" + Std.string(benchStringWork()));
		lines.push("CHECKSUM:adt_tree=" + Std.string(benchAdtTree()));
		return lines.join("\n");
	}

	public static function main():Void {
		trace(runChecksums());
	}
}
