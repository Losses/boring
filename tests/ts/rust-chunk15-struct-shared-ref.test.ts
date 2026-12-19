import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";

/**
 * Chunk 15 regression tests:
 * 1. Read-only non-Copy, non-Handle value struct parameters lower to `&T`
 *    and pass by reference without `.clone()` at call sites, including nested
 *    read-only helper calls.
 * 2. Struct parameters that are returned or mutated stay owned / `&mut` and
 *    keep correct semantics.
 * 3. Calling a `&mut self` method with a struct field of `self` avoids E0502
 *    borrow conflicts.
 * 4. Interface methods keep their owned parameter signature for trait
 *    compatibility.
 */

const root = path.resolve(import.meta.dir, "../..");

function makeScratch(tag: string): string {
  const dir = path.join(root, "out", "chunk15-opt", tag + "-" + randomUUID());
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

const probeHaxe = `package probe;

@:dataClass class Bag15 {
  public final values:Array<Int>;
  public var total:Int;
  public function new(values:Array<Int>, total:Int) {
    this.values = values;
    this.total = total;
  }
  public function withTotal(newTotal:Int):Bag15 {
    return Bag15.replace(this, newTotal);
  }
  public static function replace(x:Bag15, newTotal:Int):Bag15 {
    return new Bag15(x.values, newTotal);
  }
}

@:dataClass class Holder15 {
  public final bag:Bag15;
  public var lastSum:Int;
  public function new(bag:Bag15) {
    this.bag = bag;
    this.lastSum = 0;
  }
  public function record(b:Bag15):Void {
    this.lastSum = Chunk15Probe.sumBag(b);
  }
}

interface BagReader15 {
  function readTotal(b:Bag15):Int;
}

class ImplBagReader15 implements BagReader15 {
  public function new() {}
  public function readTotal(b:Bag15):Int {
    return b.total;
  }
}

@:dataClass class Solution15 {
  public final lines:std.ReadOnlyArray<Bag15>;
  public function new(lines:Array<Bag15>) {
    this.lines = lines;
  }
}

@:dataClass class Plan15 {
  public final solution:Solution15;
  public function new(solution:Solution15) {
    this.solution = solution;
  }
}

class Chunk15Probe {
  public static function sumBag(bag:Bag15):Int {
    var acc = bag.total;
    for (v in bag.values) acc += v;
    return acc;
  }

  public static function sumLineCount(plan:Plan15):Int {
    return plan.solution.lines.length + (plan.solution.lines.length > 0 ? sumBag(plan.solution.lines[0]) : 0);
  }

  public static function sumLinesSlice(lines:std.ReadOnlyArray<Bag15>):Int {
    var acc = 0;
    for (b in lines) acc += b.total;
    return acc;
  }

  public static function nestedPlanCall(plan:Plan15):Int {
    return sumLinesSlice(plan.solution.lines) + plan.solution.lines.length;
  }

  public static function nestedSum(bag:Bag15):Int {
    return sumBag(bag) + bag.values.length;
  }

  public static function returnBag(bag:Bag15):Bag15 {
    return bag;
  }

  public static function callWithOwnedField(a:Int, b:Int):Int {
    final holder = new Holder15(new Bag15([a, b], 10));
    return nestedSum(holder.bag);
  }

  public static function callMutSelfWithField(a:Int, b:Int):Int {
    final holder = new Holder15(new Bag15([a, b], 5));
    holder.record(holder.bag);
    return holder.lastSum;
  }

  public static function callInterfaceReader(a:Int, b:Int):Int {
    final r:BagReader15 = new ImplBagReader15();
    final bag = new Bag15([a, b], 42);
    return r.readTotal(bag);
  }

  public static function callReturnBag(a:Int, b:Int):Int {
    final bag = new Bag15([a, b], 7);
    final out = returnBag(bag);
    return out.total + out.values.length;
  }

  public static function passBorrowedToReturn(bag:Bag15):Bag15 {
    return returnBag(bag);
  }

  public static function sumBagFromArray(bags:Array<Bag15>, idx:Int):Int {
    return sumBag(bags[idx]);
  }
}
`;

const rustTest = `
use chunk15_probe::probe::chunk15_probe::{Bag15, Chunk15Probe};

#[test]
fn chunk15_struct_shared_ref_behavior() {
    assert_eq!(Chunk15Probe::chunk15_probe_call_with_owned_field(3, 4), 19);
    assert_eq!(Chunk15Probe::chunk15_probe_call_mut_self_with_field(3, 4), 12);
    assert_eq!(Chunk15Probe::chunk15_probe_call_interface_reader(1, 2), 42);
    assert_eq!(Chunk15Probe::chunk15_probe_call_return_bag(1, 2), 9);

    let b = Bag15::new(vec![5, 6], 8);
    let out = Chunk15Probe::chunk15_probe_pass_borrowed_to_return(b);
    assert_eq!(out.total, 8);
    assert_eq!(out.values, vec![5, 6]);

    let replaced = out.with_total(99);
    assert_eq!(replaced.total, 99);
    assert_eq!(replaced.values, vec![5, 6]);

    let bags = vec![Bag15::new(vec![1, 2], 10), Bag15::new(vec![3, 4], 20)];
    assert_eq!(Chunk15Probe::chunk15_probe_sum_bag_from_array(&bags, 1), 27);
}
`;

function compileProbe(dir: string, mainClass: string, haxeSource: string, pkgName: string): string {
  const srcDir = path.join(dir, "src", "probe");
  const outDir = path.join(dir, "gen");
  fs.mkdirSync(srcDir, { recursive: true });
  fs.mkdirSync(outDir, { recursive: true });
  fs.writeFileSync(path.join(srcDir, mainClass + ".hx"), haxeSource);

  const hxml = [
    "-cp", path.join(dir, "src"),
    "-cp", path.join(root, "samples"),
    "-lib", "reflaxe",
    "-lib", "boring",
    "-cp", path.join(root, "packages/compiler/reflaxe/rust/std-shadow"),
    "-cp", path.join(root, "packages/compiler/reflaxe/rust"),
    "--macro", "haxe.macro.Compiler.addGlobalMetadata('probe', '@:build(std.RecordMember.build())')",
    "--macro", `Intercept.run(["${path.join(dir, "src")}"])`,
    "--macro", "rustcompiler.Compiler.use()",
    "-D", "runtime-import=crate::runtime",
    "-D", "runtime-emit=runtime",
    "-D", "package-name=" + pkgName,
    "-D", "package-license=MIT",
    "-D", "rust-output=" + outDir,
    "probe." + mainClass,
  ];
  const gen = Bun.spawnSync(["haxe", ...hxml], { cwd: root, stdout: "pipe", stderr: "pipe" });
  expect(gen.exitCode, gen.stderr.toString()).toBe(0);
  return outDir;
}

test("chunk15: read-only non-Copy structs pass by SharedRef without cloning", () => {
  const dir = makeScratch("probe");
  const outDir = compileProbe(dir, "Chunk15Probe", probeHaxe, "chunk15-probe");
  const rs = fs.readFileSync(path.join(outDir, "probe", "chunk15_probe.rs"), "utf8");

  // 1. Read-only non-Copy struct params lower to &Bag15.
  expect(rs).toContain("pub fn chunk15_probe_sum_bag(bag: &Bag15)");
  expect(rs).toContain("pub fn chunk15_probe_nested_sum(bag: &Bag15)");

  // 2. Nested call forwards &Bag15 without cloning.
  const nestedStart = rs.indexOf("pub fn chunk15_probe_nested_sum(");
  const nestedEnd = rs.indexOf("pub fn chunk15_probe_return_bag(");
  const nestedFn = rs.slice(nestedStart, nestedEnd);
  expect(nestedFn).toContain("chunk15_probe_sum_bag(bag)");
  expect(nestedFn).not.toContain(".clone()");

  // 3. Returned struct stays owned.
  expect(rs).toContain("pub fn chunk15_probe_return_bag(bag: Bag15)");

  // 4. Call with field borrows &holder.bag without cloning.
  const fieldStart = rs.indexOf("pub fn chunk15_probe_call_with_owned_field(");
  const fieldEnd = rs.indexOf("pub fn chunk15_probe_call_mut_self_with_field(");
  const fieldFn = rs.slice(fieldStart, fieldEnd);
  expect(fieldFn).toContain("&holder.bag");
  expect(fieldFn).not.toContain(".clone()");

  // 5. Interface impl keeps owned Bag15 parameter.
  expect(rs).toContain("fn read_total(&self, b: Bag15)");

  // 6. Forwarding to an owned sink keeps the parameter owned (does not turn it into &Bag15).
  expect(rs).toContain("pub fn chunk15_probe_pass_borrowed_to_return(bag: Bag15)");

  // 7. Reading fields of x inside `new Bag15(...)` still lowers x to &Bag15 and passes self directly.
  expect(rs).toContain("pub fn bag15_replace(x: &Bag15,");
  const withStart = rs.indexOf("pub fn with_total(");
  const withEnd = rs.indexOf("pub fn bag15_replace(");
  const withFn = rs.slice(withStart, withEnd);
  expect(withFn).toContain("bag15_replace(self,");
  expect(withFn).not.toContain(".clone()");

  // 8. Passing Vec element to &Bag15 borrows directly without .clone().
  const arrStart = rs.indexOf("pub fn chunk15_probe_sum_bag_from_array(");
  const arrFn = rs.slice(arrStart);
  expect(arrFn).toContain("&bags[");
  expect(arrFn).not.toContain(".clone()");

  // 9. Nested field chain on &Struct param (including ReadOnlyArray .length and indexing)
  // emits zero .clone().
  expect(rs).toContain("pub fn chunk15_probe_sum_line_count(plan: &Plan15)");
  const lineStart = rs.indexOf("pub fn chunk15_probe_sum_line_count(");
  const lineEnd = rs.indexOf("pub fn chunk15_probe_sum_lines_slice(");
  const lineFn = rs.slice(lineStart, lineEnd);
  expect(lineFn).toContain("plan.solution.lines.len()");
  expect(lineFn).toContain("&plan.solution.lines[");
  expect(lineFn).not.toContain(".clone()");

  expect(rs).toContain("pub fn chunk15_probe_nested_plan_call(plan: &Plan15)");
  const nplanStart = rs.indexOf("pub fn chunk15_probe_nested_plan_call(");
  const nplanEnd = rs.indexOf("pub fn chunk15_probe_nested_sum(");
  const nplanFn = rs.slice(nplanStart, nplanEnd);
  expect(nplanFn).toContain("&plan.solution.lines");
  expect(nplanFn).toContain("plan.solution.lines.len()");
  expect(nplanFn).not.toContain(".clone()");

  const testsDir = path.join(outDir, "tests");
  fs.mkdirSync(testsDir, { recursive: true });
  fs.writeFileSync(path.join(testsDir, "chunk15.rs"), rustTest);
  fs.appendFileSync(
    path.join(outDir, "Cargo.toml"),
    `\n[[test]]\nname = "chunk15"\npath = "tests/chunk15.rs"\n`
  );

  const cargo = Bun.spawnSync(
    ["cargo", "test", "--manifest-path", path.join(outDir, "Cargo.toml"), "--test", "chunk15"],
    { cwd: root, stdout: "pipe", stderr: "pipe" }
  );
  expect(cargo.exitCode, cargo.stdout.toString() + "\n" + cargo.stderr.toString()).toBe(0);
  fs.rmSync(dir, { recursive: true, force: true });
}, 60_000);
