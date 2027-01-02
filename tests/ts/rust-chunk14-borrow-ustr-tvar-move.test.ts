import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";
import { compileWithBrbr } from "../support/brbr-compile";

/**
 * Chunk 14 regression tests:
 * 1. Immediate `&(...)` borrows for pure non-Handle struct/field chains pass
 *    `&plan.solution.lines` without cloning the Vec.
 * 2. Non-RefCell `UString` field chains passed to `&UStr` parameters with
 *    unrelated call siblings emit `.as_ustr()` directly without
 *    `.to_ustring().as_ustr()` round-trips.
 * 3. Dead owned `Vec` locals in `TVar` initializers and constructor arguments
 *    move directly without `.clone()` or `.to_vec()`, while live locals still
 *    clone safely.
 */

const root = path.resolve(import.meta.dir, "../..");

function makeScratch(tag: string): string {
  const dir = path.join(root, "out", "chunk14-opt", tag + "-" + randomUUID());
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

const probeHaxe = `package probe;

@:dataClass class Solution14 {
  public final lines:Array<Int>;
  public function new(lines:Array<Int>) {
    this.lines = lines;
  }
}

@:dataClass class Plan14 {
  public final solution:Solution14;
  public var lastSum:Int;
  public function new(solution:Solution14) {
    this.solution = solution;
    this.lastSum = 0;
  }
  public function updateFromLines(lines:Array<Int>):Void {
    var acc = 0;
    for (v in lines) acc += v;
    this.lastSum = acc;
  }
}

@:dataClass class Cluster14 {
  public var fontKey:String;
  public final width:Int;
  public function new(fontKey:String, width:Int) {
    this.fontKey = fontKey;
    this.width = width;
  }
  public function setFontKey(k:String):Void {
    this.fontKey = k;
  }
}

@:dataClass class Run14 {
  public final total:Int;
  public final fontKey:String;
  public function new(total:Int, fontKey:String) {
    this.total = total;
    this.fontKey = fontKey;
  }
}

@:dataClass class VecBox14 {
  public final items:Array<Int>;
  public function new(items:Array<Int>) {
    this.items = items;
  }
}

class Chunk14Probe {
  static function sumLines(lines:Array<Int>):Int {
    var acc = 0;
    for (v in lines) acc += v;
    return acc;
  }

  static function addOne(x:Int):Int {
    return x + 1;
  }

  public static function borrowFieldChainVec(a:Int, b:Int):Int {
    final plan = new Plan14(new Solution14([a, b, a + b]));
    return sumLines(plan.solution.lines) + plan.solution.lines.length;
  }

  public static function borrowClusterFontKey(fontKey:String, width:Int):Run14 {
    final clusters:Array<Cluster14> = [new Cluster14(fontKey, width)];
    final firstC = clusters[0];
    return new Run14(addOne(firstC.width), firstC.fontKey);
  }

  public static function moveDeadLocalTvar(n:Int):Int {
    final pipelineResult:Array<Int> = [];
    var i = 0;
    while (i < n) {
      pipelineResult.push(i + 1);
      i++;
    }
    var src = pipelineResult;
    if (src.length == 0) {
      src = [99];
    }
    var sum = 0;
    for (v in src) sum += v;
    return sum;
  }

  public static function cloneLiveLocalTvar(n:Int):Int {
    final pipelineResult:Array<Int> = [];
    var i = 0;
    while (i < n) {
      pipelineResult.push(i + 1);
      i++;
    }
    var src = pipelineResult;
    src.push(100);
    var sum = 0;
    for (v in src) sum += v;
    return sum + pipelineResult.length;
  }

  public static function moveDeadLocalCtor(n:Int):VecBox14 {
    final items:Array<Int> = [];
    var i = 0;
    while (i < n) {
      items.push(i + 2);
      i++;
    }
    return new VecBox14(items);
  }

  public static function selfBorrowSetFontKey(fontKey:String, width:Int):String {
    final cluster = new Cluster14(fontKey, width);
    cluster.setFontKey(cluster.fontKey);
    return cluster.fontKey;
  }

  public static function selfBorrowUpdateFromLines(a:Int, b:Int):Int {
    final plan = new Plan14(new Solution14([a, b, a + b]));
    plan.updateFromLines(plan.solution.lines);
    return plan.lastSum;
  }
}
`;

const rustTest = `
use chunk14_probe::probe::chunk14_probe::Chunk14Probe;

#[test]
fn chunk14_behavior() {
    assert_eq!(Chunk14Probe::borrow_field_chain_vec(3, 4), 17);

    let key = "NotoSans".to_string();
    let run = Chunk14Probe::borrow_cluster_font_key(key.clone(), 9);
    assert_eq!(run.total, 10);
    assert_eq!(&*run.font_key, "NotoSans");

    assert_eq!(Chunk14Probe::move_dead_local_tvar(4), 10);
    assert_eq!(Chunk14Probe::move_dead_local_tvar(0), 99);
    assert_eq!(Chunk14Probe::clone_live_local_tvar(3), 109);

    let box14 = Chunk14Probe::move_dead_local_ctor(3);
    assert_eq!(box14.items, vec![2, 3, 4]);

    let fk = Chunk14Probe::self_borrow_set_font_key(key, 9);
    assert_eq!(fk, "NotoSans");

    assert_eq!(Chunk14Probe::self_borrow_update_from_lines(5, 6), 22);
}
`;

function compileProbe(dir: string, mainClass: string, haxeSource: string, pkgName: string): string {
  const srcDir = path.join(dir, "src", "probe");
  const outDir = path.join(dir, "gen");
  fs.mkdirSync(srcDir, { recursive: true });
  fs.mkdirSync(outDir, { recursive: true });
  fs.writeFileSync(path.join(srcDir, mainClass + ".hx"), haxeSource);

  const gen = compileWithBrbr({
    sourceRoots: [path.join(dir, "src"), path.join(root, "samples")],
    packages: ["probe"],
    target: "rust",
    outDir,
    defines: [
      "runtime-import=crate::runtime",
      "runtime-emit=runtime",
      "rust-package-name=" + pkgName,
      "package-license=MIT",
    ],
  });
  expect(gen.exitCode, gen.stderr).toBe(0);
  return outDir;
}

test("chunk14: non-Handle field chain borrow, direct as_ustr view, and dead local moves", () => {
  const dir = makeScratch("probe");
  const outDir = compileProbe(dir, "Chunk14Probe", probeHaxe, "chunk14-probe");
  const rs = fs.readFileSync(path.join(outDir, "src", "probe", "chunk14_probe.rs"), "utf8");

  // 1. &plan.solution.lines passed to &Vec<T> must not clone.
  const borrowStart = rs.indexOf("pub fn borrow_field_chain_vec(");
  const borrowEnd = rs.indexOf("pub fn borrow_cluster_font_key(");
  const borrowFn = rs.slice(borrowStart, borrowEnd);
  expect(borrowFn).toContain("&plan.solution.lines");
  expect(borrowFn).not.toContain(".clone()");

  // 2. Non-RefCell string field chain omits .to_ustring().as_ustr().
  const ustrStart = rs.indexOf("pub fn borrow_cluster_font_key(");
  const ustrEnd = rs.indexOf("pub fn move_dead_local_tvar(");
  const ustrFn = rs.slice(ustrStart, ustrEnd);
  expect(ustrFn).not.toContain(".to_ustring().as_ustr()");

  // 3. Dead owned Vec local in TVar init moves without .clone().
  const tvarDeadStart = rs.indexOf("pub fn move_dead_local_tvar(");
  const tvarDeadEnd = rs.indexOf("pub fn clone_live_local_tvar(");
  const tvarDeadFn = rs.slice(tvarDeadStart, tvarDeadEnd);
  expect(tvarDeadFn).not.toContain("pipeline_result.clone()");

  // 4. Live owned Vec local in TVar init preserves ownership via slice copy.
  const tvarLiveStart = rs.indexOf("pub fn clone_live_local_tvar(");
  const tvarLiveEnd = rs.indexOf("pub fn move_dead_local_ctor(");
  const tvarLiveFn = rs.slice(tvarLiveStart, tvarLiveEnd);
  expect(tvarLiveFn).toContain("pipeline_result.as_slice()");
  expect(tvarLiveFn).toContain("pipeline_result.len() as i32");

  // 5. Dead owned Vec local in constructor call moves without .to_vec().
  const ctorStart = rs.indexOf("pub fn move_dead_local_ctor(");
  const ctorEnd = rs.indexOf("pub fn self_borrow_set_font_key(");
  const ctorFn = rs.slice(ctorStart, ctorEnd);
  expect(ctorFn).not.toContain("items.to_vec()");

  const testsDir = path.join(outDir, "tests");
  fs.mkdirSync(testsDir, { recursive: true });
  fs.writeFileSync(path.join(testsDir, "chunk14.rs"), rustTest);
  fs.appendFileSync(
    path.join(outDir, "Cargo.toml"),
    `\n[[test]]\nname = "chunk14"\npath = "tests/chunk14.rs"\n`
  );

  const cargo = Bun.spawnSync(
    ["cargo", "test", "--manifest-path", path.join(outDir, "Cargo.toml"), "--test", "chunk14"],
    { cwd: root, stdout: "pipe", stderr: "pipe" }
  );
  expect(cargo.exitCode, cargo.stdout.toString() + "\n" + cargo.stderr.toString()).toBe(0);
  fs.rmSync(dir, { recursive: true, force: true });
}, 60_000);
