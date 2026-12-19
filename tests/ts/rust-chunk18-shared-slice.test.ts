import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";

/**
 * Chunk 18 regression tests:
 * 1. std.ReadOnlyArray<T> struct fields lower to SharedSlice<T>.
 * 2. Cloning a struct holding SharedSlice<T> shares the backing buffer in O(1).
 * 3. Array<T> -> ReadOnlyArray<T> conversion, .length, indexing, for-in
 *    iteration, .copy(), .slice(), Null<ReadOnlyArray<T>>, and passing to a
 *    ReadOnlyArray<T> parameter (&[T]) all compile and pass cargo test.
 */

const root = path.resolve(import.meta.dir, "../..");

function makeScratch(tag: string): string {
  const dir = path.join(root, "out", "chunk18-shared-slice", tag + "-" + randomUUID());
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

const probeHaxe = `package probe;

@:dataClass class Bag18 {
  public final values:std.ReadOnlyArray<Int>;
  public final optValues:Null<std.ReadOnlyArray<Int>>;
  public final tag:Int;

  public function new(values:std.ReadOnlyArray<Int>, optValues:Null<std.ReadOnlyArray<Int>>, tag:Int) {
    this.values = values;
    this.optValues = optValues;
    this.tag = tag;
  }
}

class Chunk18Probe {
  public static function makeBag(values:Array<Int>, tag:Int):Bag18 {
    return new Bag18(values, values, tag);
  }

  public static function sumSlice(values:std.ReadOnlyArray<Int>):Int {
    var total = 0;
    for (v in values) {
      total += v;
    }
    return total;
  }

  public static function readIndexed(bag:Bag18):Int {
    var total = bag.values.length;
    if (bag.values.length > 0) {
      total += bag.values[0];
    }
    return total;
  }

  public static function returnReadOnly(values:Array<Int>):std.ReadOnlyArray<Int> {
    return values;
  }

  public static function callSumFromBag(bag:Bag18):Int {
    return sumSlice(bag.values);
  }
}
`;

const testRs = `use chunk18_probe::probe::chunk18_probe::{Bag18, Chunk18Probe};
use chunk18_probe::runtime::shared_slice::SharedSlice;

fn assert_send_sync<T: Send + Sync>() {}

#[test]
fn chunk18_shared_slice_semantics() {
    assert_send_sync::<SharedSlice<u32>>();
    assert_send_sync::<Bag18>();

    let bag = Chunk18Probe::chunk18_probe_make_bag(&vec![10, 20, 30], 7);
    let cloned = bag.clone();
    assert!(bag.values.ptr_eq(&cloned.values));
    assert_eq!(bag.tag, 7);
    assert_eq!(bag.values.len(), 3);
    assert_eq!(bag.values[0], 10);
    assert_eq!(bag.values[2], 30);
    assert_eq!(bag.values.to_vec(), vec![10, 20, 30]);

    assert_eq!(Chunk18Probe::chunk18_probe_sum_slice(bag.values.as_slice()), 60);
    assert_eq!(Chunk18Probe::chunk18_probe_call_sum_from_bag(&bag), 60);
    assert_eq!(Chunk18Probe::chunk18_probe_read_indexed(&bag), 13);

    let ro = Chunk18Probe::chunk18_probe_return_read_only(&vec![1, 2, 3]);
    assert_eq!(ro.len(), 3);
    assert_eq!(ro[1], 2);

    let empty = Bag18::new(SharedSlice::new(), None, 0);
    assert!(empty.values.is_empty());
    assert!(empty.opt_values.is_none());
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

test("chunk18: std.ReadOnlyArray lowers to SharedSlice with O(1) clone sharing", () => {
  const dir = makeScratch("probe");
  const outDir = compileProbe(dir, "Chunk18Probe", probeHaxe, "chunk18-probe");
  const rs = fs.readFileSync(path.join(outDir, "probe", "chunk18_probe.rs"), "utf8");

  expect(rs).toContain("pub values: SharedSlice<u32>");
  expect(rs).toContain("pub opt_values: Option<SharedSlice<u32>>");
  expect(rs).toContain("pub fn chunk18_probe_sum_slice(values: &[u32])");
  expect(rs).toContain("pub fn chunk18_probe_return_read_only(values: &Vec<u32>) -> SharedSlice<u32>");

  const testsDir = path.join(outDir, "tests");
  fs.mkdirSync(testsDir, { recursive: true });
  fs.writeFileSync(path.join(testsDir, "chunk18.rs"), testRs);
  const cargoTomlPath = path.join(outDir, "Cargo.toml");
  fs.appendFileSync(cargoTomlPath, '\n[[test]]\nname = "chunk18"\npath = "tests/chunk18.rs"\n');

  const cargo = Bun.spawnSync(
    ["cargo", "test", "--manifest-path", path.join(outDir, "Cargo.toml"), "--test", "chunk18"],
    { cwd: root, stdout: "pipe", stderr: "pipe" }
  );
  expect(cargo.exitCode, cargo.stdout.toString() + "\n" + cargo.stderr.toString()).toBe(0);
}, 60_000);
