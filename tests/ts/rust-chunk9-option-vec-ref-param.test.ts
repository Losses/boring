import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";

/**
 * Chunk 9 read-only Null<Array<T>> -> Option<&Vec<T>> regression tests:
 * 1. Read-only Null<Array<Item>> and optional ?items:Array<Item> parameters lower
 *    to Option<&Vec<Item>>.
 * 2. Forwarding items from outer(items) to inner(items) passes `items` directly
 *    with zero `.clone()`.
 * 3. Calling with null emits `None`, local Array emits `Some(&(local))`, and
 *    immutable Handle Vec field emits `Some(&ctx.borrow().items)` with zero clones.
 * 4. Calling with a mutable/aliasing Handle field wraps the read safely and does
 *    not panic with BorrowMutError at runtime.
 * 5. Returning items directly keeps the parameter owned as Option<Vec<Item>>.
 */

const root = path.resolve(import.meta.dir, "../..");

function makeScratch(tag: string): string {
  const dir = path.join(root, "out", "chunk9-option-vec-ref-param", tag + "-" + randomUUID());
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

const probeHaxe = `package probe;

@:dataClass
class Item {
  public final value:Int;
  public function new(value:Int) {
    this.value = value;
  }
}

class ReadOnlyCtx {
  public final items:Array<Item>;
  public function new(items:Array<Item>) {
    this.items = items;
  }
}

class MutableCtx {
  public var items:Array<Item>;
  public function new(items:Array<Item>) {
    this.items = items;
  }
}

class Wrapper {
  public var ctx:MutableCtx;
  public function new(ctx:MutableCtx) {
    this.ctx = ctx;
  }
}

class Chunk9OptionVecRefParam {
  static function innerSum(?items:Null<Array<Item>>, idx:Int):Int {
    if (items == null || idx < 0 || idx >= items.length) {
      return -1;
    }
    return items[idx].value;
  }

  public static function outerForward(items:Null<Array<Item>>, idx:Int):Int {
    return innerSum(items, idx);
  }

  public static function returnOwned(items:Null<Array<Item>>):Null<Array<Item>> {
    return items;
  }

  static function mutateAndRead(w:Wrapper, items:Null<Array<Item>>):Int {
    w.ctx.items.push(new Item(99));
    if (items == null) return 0;
    return items.length;
  }

  static function withSortedMap(tbl:runtime.SortedTable.SortedMapTable<Int, Int>, ?items:Null<Array<Item>>, idx:Int):Int {
    if (items == null || idx < 0 || idx >= items.length) {
      return -1;
    }
    return items[idx].value + tbl.size();
  }

  public static function callWithSortedMapAndImmutableCtx(ctx:ReadOnlyCtx, tbl:runtime.SortedTable.SortedMapTable<Int, Int>):Int {
    return withSortedMap(tbl, ctx.items, 0);
  }

  public static function callWithNull():Int {
    return outerForward(null, 0);
  }

  public static function callWithLocal():Int {
    final local = [new Item(10), new Item(25)];
    return outerForward(local, 1);
  }

  public static function callWithImmutableCtx(ctx:ReadOnlyCtx):Int {
    return outerForward(ctx.items, 0);
  }

  public static function callWithOptLocal(opt:Null<Array<Item>>):Int {
    final kept = returnOwned(opt);
    return outerForward(kept, 0);
  }

  public static function callWithMutableAlias(w:Wrapper, ctx:MutableCtx):Int {
    return mutateAndRead(w, ctx.items) + ctx.items.length;
  }
}
`;

const rustTest = `
use chunk9_probe::probe::chunk9_option_vec_ref_param::{
    Chunk9OptionVecRefParam, Item, MutableCtx, ReadOnlyCtx, Wrapper,
};

#[test]
fn chunk9_option_vec_ref_param_runtime() {
    assert_eq!(Chunk9OptionVecRefParam::chunk9_option_vec_ref_param_call_with_null(), u32::MAX);
    assert_eq!(Chunk9OptionVecRefParam::chunk9_option_vec_ref_param_call_with_local(), 25);

    let ro = ReadOnlyCtx::new(vec![Item { value: 42 }, Item { value: 7 }]);
    assert_eq!(
        Chunk9OptionVecRefParam::chunk9_option_vec_ref_param_call_with_immutable_ctx(ro),
        42
    );

    assert_eq!(
        Chunk9OptionVecRefParam::chunk9_option_vec_ref_param_call_with_opt_local(Some(&vec![Item { value: 19 }])),
        19
    );
    assert_eq!(
        Chunk9OptionVecRefParam::chunk9_option_vec_ref_param_call_with_opt_local(None),
        u32::MAX
    );

    let mc = MutableCtx::new(vec![Item { value: 1 }, Item { value: 2 }]);
    let w = Wrapper::new(mc.clone());
    assert_eq!(
        Chunk9OptionVecRefParam::chunk9_option_vec_ref_param_call_with_mutable_alias(w, mc),
        2 + 3
    );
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

test("Chunk 9 lowers read-only Null<Array<T>> params to Option<&Vec<T>> with zero-clone forwarding", () => {
  const dir = makeScratch("runtime");
  const outDir = compileProbe(dir, "Chunk9OptionVecRefParam", probeHaxe, "chunk9-probe");
  const rs = fs.readFileSync(path.join(outDir, "probe", "chunk9_option_vec_ref_param.rs"), "utf8");

  expect(rs).toContain("pub fn chunk9_option_vec_ref_param_inner_sum(items: Option<&[Item]>, idx: u32) -> u32");
  expect(rs).toContain("pub fn chunk9_option_vec_ref_param_outer_forward(items: Option<&[Item]>, idx: u32) -> u32");
  expect(rs).toMatch(/pub fn chunk9_option_vec_ref_param_return_owned\((?:mut )?items: Option<Vec<Item>>\) -> Option<Vec<Item>>/);
  expect(rs).toContain("chunk9_option_vec_ref_param_inner_sum(items, idx)");
  expect(rs).toContain("chunk9_option_vec_ref_param_outer_forward(None, 0)");
  expect(rs).toContain("chunk9_option_vec_ref_param_outer_forward(Some(&(local)), 1)");
  expect(rs).toContain("chunk9_option_vec_ref_param_outer_forward(Some(&ctx.borrow().items), 0)");
  expect(rs).toContain("Some(&ctx.borrow().items), 0");
  expect(rs).toMatch(/with_sorted_map\([^;]*Some\(&ctx\.borrow\(\)\.items\), 0\)/);
  expect(rs).toContain("chunk9_option_vec_ref_param_outer_forward((kept).as_deref(), 0)");
  expect(rs).toMatch(/mutate_and_read\(\(w\)\.clone\(\), Some\(&\{ let __handle_read\d* = \(ctx\.borrow\(\)\.items\)\.clone\(\); __handle_read\d* \}\)\)/);

  const testsDir = path.join(outDir, "tests");
  fs.mkdirSync(testsDir, { recursive: true });
  fs.writeFileSync(path.join(testsDir, "chunk9.rs"), rustTest);
  fs.appendFileSync(
    path.join(outDir, "Cargo.toml"),
    `\n[[test]]\nname = "chunk9"\npath = "tests/chunk9.rs"\n`
  );

  const cargo = Bun.spawnSync(
    ["cargo", "test", "--manifest-path", path.join(outDir, "Cargo.toml"), "--test", "chunk9"],
    { cwd: root, stdout: "pipe", stderr: "pipe" }
  );
  expect(cargo.exitCode, cargo.stdout.toString() + "\n" + cargo.stderr.toString()).toBe(0);
}, 60_000);
