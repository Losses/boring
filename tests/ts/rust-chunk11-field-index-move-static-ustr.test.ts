import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";

/**
 * Chunk 11 regression tests:
 * 1. Nested non-Handle struct/field Vec indexing (`plan.solution.lines[i]`)
 *    borrows the place directly without cloning intermediate structs or the
 *    outer Vec.
 * 2. Dead owned local wrapped in `Some(x)` moves `x` without `.clone()`,
 *    while a live/multi-use local still clones.
 * 3. Long string literals (> 10 UTF-16 code units) lower to
 *    `UString::from_static(&[...])` and roundtrip cleanly including `+=`.
 */

const root = path.resolve(import.meta.dir, "../..");

function makeScratch(tag: string): string {
  const dir = path.join(root, "out", "chunk11-opt", tag + "-" + randomUUID());
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

const probeHaxe = `package probe;

@:dataClass
class LineItem {
  public final value:Int;
  public final tag:String;
  public function new(value:Int, tag:String) {
    this.value = value;
    this.tag = tag;
  }
}

@:dataClass
class Solution {
  public final lines:Array<LineItem>;
  public function new(lines:Array<LineItem>) {
    this.lines = lines;
  }
}

@:dataClass
class Plan {
  public final solution:Solution;
  public function new(solution:Solution) {
    this.solution = solution;
  }
}

@:dataClass
class Payload {
  public final values:Array<Int>;
  public function new(values:Array<Int>) {
    this.values = values;
  }
}

@:dataClass
class Wrapper {
  public final primary:Null<Payload>;
  public final secondary:Null<Payload>;
  public function new(primary:Null<Payload>, secondary:Null<Payload>) {
    this.primary = primary;
    this.secondary = secondary;
  }
}

class Chunk11Probe {
  public static function sumNestedFieldIndex(plan:Plan):Int {
    var total = 0;
    for (i in 0...plan.solution.lines.length) {
      var line = plan.solution.lines[i];
      total += line.value;
    }
    return total;
  }

  public static function wrapDeadLocal(a:Int, b:Int):Wrapper {
    var dead = new Payload([a, b]);
    return new Wrapper(dead, null);
  }

  public static function wrapLiveLocal(a:Int, b:Int):Wrapper {
    var live = new Payload([a, b]);
    return new Wrapper(live, live);
  }

  public static function longStaticLiteral():String {
    return "ProgressiveTechnicalWhitespaceStretch";
  }

  public static function appendLongStaticLiteral():String {
    var s = "ProgressiveTechnicalWhitespaceStretch";
    s += "_end";
    return s;
  }
}
`;

const rustTest = `
use chunk11_probe::probe::chunk11_probe::{Chunk11Probe, LineItem, Plan, Solution};
use chunk11_probe::runtime::u_string::UString;

#[test]
fn chunk11_runtime_behavior() {
    let plan = Plan {
        solution: Solution {
            lines: vec![
                LineItem { value: 3, tag: UString::from("a") },
                LineItem { value: 7, tag: UString::from("b") },
                LineItem { value: 11, tag: UString::from("c") },
            ],
        },
    };
    assert_eq!(Chunk11Probe::chunk11_probe_sum_nested_field_index(&plan), 21);

    let wrapped_dead = Chunk11Probe::chunk11_probe_wrap_dead_local(4, 9);
    assert_eq!(wrapped_dead.primary.unwrap().values, vec![4, 9]);
    assert!(wrapped_dead.secondary.is_none());

    let wrapped_live = Chunk11Probe::chunk11_probe_wrap_live_local(5, 8);
    assert_eq!(wrapped_live.primary.unwrap().values, vec![5, 8]);
    assert_eq!(wrapped_live.secondary.unwrap().values, vec![5, 8]);

    let s = Chunk11Probe::chunk11_probe_long_static_literal();
    assert_eq!(s.to_utf8_lossy(), "ProgressiveTechnicalWhitespaceStretch");

    let appended = Chunk11Probe::chunk11_probe_append_long_static_literal();
    assert_eq!(appended.to_utf8_lossy(), "ProgressiveTechnicalWhitespaceStretch_end");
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

test("chunk11: non-Handle field Vec index borrow, Some(dead_local) move, static UString", () => {
  const dir = makeScratch("probe");
  const outDir = compileProbe(dir, "Chunk11Probe", probeHaxe, "chunk11-probe");
  const rs = fs.readFileSync(path.join(outDir, "probe", "chunk11_probe.rs"), "utf8");

  // 1. Nested non-Handle struct/field Vec indexing must not clone plan.solution or lines.
  expect(rs).not.toContain("(plan.solution).clone().lines");
  expect(rs).not.toContain("(plan.solution.lines).clone()[");
  expect(rs).toContain("plan.solution.lines[");

  // 2. Dead owned local wrapped in Some(dead) moves without .clone().
  expect(rs).toContain("Some(dead)");
  expect(rs).not.toContain("Some((dead).clone())");
  // Live local reused twice must still clone for the first slot.
  expect(rs).toContain("Some((live).clone())");

  // 3. Long literal emits UString::from_static(&[...]).
  expect(rs).toContain("UString::from_static(&[");
  expect(rs).not.toContain('UString::from("ProgressiveTechnicalWhitespaceStretch")');

  const testsDir = path.join(outDir, "tests");
  fs.mkdirSync(testsDir, { recursive: true });
  fs.writeFileSync(path.join(testsDir, "chunk11.rs"), rustTest);
  fs.appendFileSync(
    path.join(outDir, "Cargo.toml"),
    `\n[[test]]\nname = "chunk11"\npath = "tests/chunk11.rs"\n`
  );

  const cargo = Bun.spawnSync(
    ["cargo", "test", "--manifest-path", path.join(outDir, "Cargo.toml"), "--test", "chunk11"],
    { cwd: root, stdout: "pipe", stderr: "pipe" }
  );
  expect(cargo.exitCode, cargo.stdout.toString() + "\n" + cargo.stderr.toString()).toBe(0);
  fs.rmSync(dir, { recursive: true, force: true });
}, 60_000);
