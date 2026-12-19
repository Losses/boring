import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";

/**
 * Chunk 13 regression tests:
 * 1. Local `function name()` declarations (where Haxe sets `v.capture = true`)
 *    lower to stack closures when `checkRest` proves they do not escape.
 * 2. Chained non-escaping local closures: an earlier read-only helper called
 *    inside an inline callback passed to a later stack closure lowers both
 *    closures to the stack via the fixed-point pass.
 * 3. Rule A (NLL): a non-escaping closure mutating a captured local Vec that is
 *    accessed strictly after the closure's last call lowers cleanly on the
 *    stack, while reading the Vec between two calls still boxes safely.
 */

const root = path.resolve(import.meta.dir, "../..");

function makeScratch(tag: string): string {
  const dir = path.join(root, "out", "chunk13-opt", tag + "-" + randomUUID());
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

const probeHaxe = `package probe;

using std.Functional;

class Chunk13Probe {
  public static function accSum(values:Array<Float>):Float {
    function accumulate():Float {
      return values.sumOfFloat(value -> value);
    }
    return accumulate();
  }

  public static function chainedClosures(items:Array<Int>, limit:Int):Int {
    function isAllowed(i:Int):Bool {
      return items[i] < limit;
    }
    function collect(pred:(Int) -> Bool):Int {
      var total = 0;
      var i = 0;
      while (i < items.length) {
        if (pred(i)) {
          total += items[i];
        }
        i++;
      }
      return total;
    }
    return collect(function(i:Int):Bool {
      return isAllowed(i) && items[i] > 0;
    });
  }

  public static function disjointMutVec(n:Int):Int {
    final buf:Array<Int> = [];
    function pushOne(x:Int):Void {
      buf.push(x);
    }
    var i = 0;
    while (i < n) {
      pushOne(i + 1);
      i++;
    }
    var sum = 0;
    for (v in buf) {
      sum += v;
    }
    return sum;
  }

  public static function interleavedMutVec():Int {
    final buf:Array<Int> = [];
    function pushOne(x:Int):Void {
      buf.push(x);
    }
    pushOne(10);
    final mid = buf.length;
    pushOne(20);
    return mid * 100 + buf[0] + buf[1];
  }
}
`;

const rustTest = `
use chunk13_probe::probe::chunk13_probe::Chunk13Probe;

#[test]
fn chunk13_behavior() {
    let vals = vec![1.5, 2.5, 3.0];
    assert_eq!(Chunk13Probe::chunk13_probe_acc_sum(&vals), 7.0);

    let items = vec![0, 3, 10, 5, 20];
    assert_eq!(Chunk13Probe::chunk13_probe_chained_closures(&items, 10), 8);

    assert_eq!(Chunk13Probe::chunk13_probe_disjoint_mut_vec(4), 10);
    assert_eq!(Chunk13Probe::chunk13_probe_interleaved_mut_vec(), 130);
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

test("chunk13: local function declarations, chained closures, and NLL disjoint mut captures", () => {
  const dir = makeScratch("probe");
  const outDir = compileProbe(dir, "Chunk13Probe", probeHaxe, "chunk13-probe");
  const rs = fs.readFileSync(path.join(outDir, "probe", "chunk13_probe.rs"), "utf8");

  // 1. AccurateSum shape: local `function accumulate()` must not box or clone &Vec.
  const accStart = rs.indexOf("pub fn chunk13_probe_acc_sum(");
  const accEnd = rs.indexOf("pub fn chunk13_probe_chained_closures(");
  const accFn = rs.slice(accStart, accEnd);
  expect(accFn).not.toContain("Rc::new(RefCell::new(");
  expect(accFn).not.toContain(".to_vec()");
  expect(accFn).not.toContain(".borrow_mut()(");

  // 2. Chained non-escaping closures: neither helper nor callback should box.
  const chainStart = rs.indexOf("pub fn chunk13_probe_chained_closures(");
  const chainEnd = rs.indexOf("pub fn chunk13_probe_disjoint_mut_vec(");
  const chainFn = rs.slice(chainStart, chainEnd);
  expect(chainFn).not.toContain("Rc::new(RefCell::new(");
  expect(chainFn).not.toContain(".to_vec()");
  expect(chainFn).toContain("&mut dyn FnMut(");

  // 3. Disjoint mutated Vec capture: push_one lowers on the stack (not boxed as dyn FnMut).
  const disjStart = rs.indexOf("pub fn chunk13_probe_disjoint_mut_vec(");
  const disjEnd = rs.indexOf("pub fn chunk13_probe_interleaved_mut_vec(");
  const disjFn = rs.slice(disjStart, disjEnd);
  expect(disjFn).not.toContain("dyn FnMut");
  expect(disjFn).not.toContain(".borrow_mut()(");

  const testsDir = path.join(outDir, "tests");
  fs.mkdirSync(testsDir, { recursive: true });
  fs.writeFileSync(path.join(testsDir, "chunk13.rs"), rustTest);
  fs.appendFileSync(
    path.join(outDir, "Cargo.toml"),
    `\n[[test]]\nname = "chunk13"\npath = "tests/chunk13.rs"\n`
  );

  const cargo = Bun.spawnSync(
    ["cargo", "test", "--manifest-path", path.join(outDir, "Cargo.toml"), "--test", "chunk13"],
    { cwd: root, stdout: "pipe", stderr: "pipe" }
  );
  expect(cargo.exitCode, cargo.stdout.toString() + "\n" + cargo.stderr.toString()).toBe(0);
  fs.rmSync(dir, { recursive: true, force: true });
}, 60_000);
