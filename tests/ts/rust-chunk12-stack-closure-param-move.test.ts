import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";

/**
 * Chunk 12 regression tests:
 * 1. Non-escaping local closures borrow captured `&Vec<Item>` directly as
 *    stack closures without `Rc::new(RefCell::new(` or `.to_vec()`.
 * 2. Non-escaping local closures taking inline callback literals lower the
 *    callback parameter to `&mut dyn FnMut(...)` with zero capture clones.
 * 3. Escaping local closures (returned) still box in `Rc<RefCell<dyn FnMut`.
 * 4. Owned non-Copy function parameters move into `Some(param)` / `::new(param)`
 *    on their single last use, while multi-use parameters still clone.
 */

const root = path.resolve(import.meta.dir, "../..");

function makeScratch(tag: string): string {
  const dir = path.join(root, "out", "chunk12-opt", tag + "-" + randomUUID());
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

const probeHaxe = `package probe;

@:dataClass
class Item {
  public final value:Int;
  public final tag:String;
  public function new(value:Int, tag:String) {
    this.value = value;
    this.tag = tag;
  }
}

@:dataClass
class Outcome {
  public final primary:Null<Item>;
  public final secondary:Null<Item>;
  public function new(primary:Null<Item>, secondary:Null<Item>) {
    this.primary = primary;
    this.secondary = secondary;
  }
}

class Chunk12Probe {
  public static function sumWithStackClosure(items:Array<Item>, threshold:Int):Int {
    final matches = function(pred:(Int) -> Bool):Int {
      var total = 0;
      var i = 0;
      while (i < items.length) {
        if (pred(i)) {
          total += items[i].value;
        }
        i++;
      }
      return total;
    };
    final a = matches(function(i:Int):Bool {
      return items[i].value >= threshold;
    });
    final b = matches(function(i:Int):Bool {
      return items[i].value < threshold;
    });
    return a * 100 + b;
  }

  public static function makeEscapingAdder(base:Int):(Int) -> Int {
    final fn = function(x:Int):Int {
      return base + x;
    };
    return fn;
  }

  public static function moveOwnedParam(item:Item):Outcome {
    return new Outcome(item, null);
  }

  public static function cloneMultiUseParam(item:Item):Outcome {
    return new Outcome(item, item);
  }
}
`;

const rustTest = `
use chunk12_probe::probe::chunk12_probe::{Chunk12Probe, Item};
use chunk12_probe::runtime::u_string::UString;

#[test]
fn chunk12_behavior() {
    let items = vec![
        Item { value: 3, tag: UString::from("a") },
        Item { value: 10, tag: UString::from("b") },
        Item { value: 20, tag: UString::from("c") },
    ];
    assert_eq!(Chunk12Probe::chunk12_probe_sum_with_stack_closure(&items, 10), 3003);
    let adder = Chunk12Probe::chunk12_probe_make_escaping_adder(7);
    assert_eq!(adder.borrow_mut()(5), 12);

    let single = Item { value: 42, tag: UString::from("one") };
    let out1 = Chunk12Probe::chunk12_probe_move_owned_param(single);
    assert_eq!(out1.primary.as_ref().unwrap().value, 42);
    assert!(out1.secondary.is_none());

    let dual = Item { value: 9, tag: UString::from("two") };
    let out2 = Chunk12Probe::chunk12_probe_clone_multi_use_param(dual);
    assert_eq!(out2.primary.as_ref().unwrap().value, 9);
    assert_eq!(out2.secondary.as_ref().unwrap().value, 9);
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

test("chunk12: non-escaping stack closures and owned param last-use move", () => {
  const dir = makeScratch("probe");
  const outDir = compileProbe(dir, "Chunk12Probe", probeHaxe, "chunk12-probe");
  const rs = fs.readFileSync(path.join(outDir, "probe", "chunk12_probe.rs"), "utf8");

  // 1. Non-escaping local closure with inline callback must not box or clone &Vec.
  const sumFnStart = rs.indexOf("pub fn chunk12_probe_sum_with_stack_closure(");
  const sumFnEnd = rs.indexOf("pub fn chunk12_probe_make_escaping_adder(");
  const sumFn = rs.slice(sumFnStart, sumFnEnd);
  expect(sumFn).not.toContain("Rc::new(RefCell::new(");
  expect(sumFn).not.toContain(".to_vec()");
  expect(sumFn).not.toContain(".borrow_mut()(");
  expect(sumFn).toContain("&mut dyn FnMut(");

  // 2. Escaping local closure must still box cleanly.
  const escFnStart = rs.indexOf("pub fn chunk12_probe_make_escaping_adder(");
  const escFnEnd = rs.indexOf("pub fn chunk12_probe_move_owned_param(");
  const escFn = rs.slice(escFnStart, escFnEnd);
  expect(escFn).toContain("Rc::new(RefCell::new(");

  // 3. Single-use owned non-Copy parameter moves without .clone().
  const moveFnStart = rs.indexOf("pub fn chunk12_probe_move_owned_param(");
  const moveFnEnd = rs.indexOf("pub fn chunk12_probe_clone_multi_use_param(");
  const moveFn = rs.slice(moveFnStart, moveFnEnd);
  expect(moveFn).toContain("Some(item)");
  expect(moveFn).not.toContain("Some((item).clone())");

  // 4. Multi-use owned parameter still clones.
  const cloneFn = rs.slice(moveFnEnd);
  expect(cloneFn).toContain("Some((item).clone())");

  const testsDir = path.join(outDir, "tests");
  fs.mkdirSync(testsDir, { recursive: true });
  fs.writeFileSync(path.join(testsDir, "chunk12.rs"), rustTest);
  fs.appendFileSync(
    path.join(outDir, "Cargo.toml"),
    `\n[[test]]\nname = "chunk12"\npath = "tests/chunk12.rs"\n`
  );

  const cargo = Bun.spawnSync(
    ["cargo", "test", "--manifest-path", path.join(outDir, "Cargo.toml"), "--test", "chunk12"],
    { cwd: root, stdout: "pipe", stderr: "pipe" }
  );
  expect(cargo.exitCode, cargo.stdout.toString() + "\n" + cargo.stderr.toString()).toBe(0);
  fs.rmSync(dir, { recursive: true, force: true });
}, 60_000);
