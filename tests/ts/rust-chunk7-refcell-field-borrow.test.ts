import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";

/**
 * Chunk 7 RefCell field borrow regression tests:
 * 1. Indexing a Vec<Vec<Item>> field on a Handle (Rc<RefCell<T>>) class emits no `.clone()[`.
 * 2. Indexing with a mutating index expression `h.items[h.nextIndex()]` evaluates the index
 *    before borrowing `h`, so no `BorrowMutError` panic occurs at runtime.
 * 3. Read-only `.len()` on a Handle field emits no `.clone().len()`.
 * 4. Passing `&h.items` to a safe non-aliasing helper emits no `.clone()`, while passing `h`
 *    alongside `h.items` (`mutateHolder(h, h.items)`) clones safely and does not panic.
 */

const root = path.resolve(import.meta.dir, "../..");

function makeScratch(tag: string): string {
  const dir = path.join(root, "out", "chunk7-refcell-field-borrow", tag + "-" + randomUUID());
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

const probeHaxe = `package probe;

@:dataClass
class Item {
  public final value:Int;
  public final label:String;
  public function new(value:Int, label:String) {
    this.value = value;
    this.label = label;
  }
}

class Holder {
  public var items:Array<Array<Item>>;
  public var flat:Array<Item>;
  public var cursor:Int;
  public var tags:Array<String>;

  public function new(items:Array<Array<Item>>, flat:Array<Item>, tags:Array<String>) {
    this.items = items;
    this.flat = flat;
    this.cursor = 0;
    this.tags = tags;
  }

  public function nextIndex():Int {
    final idx = this.cursor;
    this.cursor = this.cursor + 1;
    return idx;
  }
}

class Wrapper {
  public var holder:Holder;

  public function new(holder:Holder) {
    this.holder = holder;
  }
}

class Chunk7RefCellFieldBorrow {
  static function sumFlat(arr:Array<Item>, tags:Array<String>):Int {
    var total = 0;
    for (item in arr) {
      total += item.value;
    }
    return total + tags.length;
  }

  static function mutateHolderAndSum(h:Holder, arr:Array<Item>):Int {
    h.flat.push(new Item(100, "added"));
    var total = 0;
    for (item in arr) {
      total += item.value;
    }
    return total;
  }

  static function mutateViaWrapper(w:Wrapper, arr:Array<Item>):Int {
    w.holder.flat.push(new Item(200, "wrapped"));
    var total = 0;
    for (item in arr) {
      total += item.value;
    }
    return total;
  }

  public static function indexNested(h:Holder, row:Int):Int {
    final group = h.items[row];
    var total = 0;
    for (item in group) {
      total += item.value;
    }
    return total;
  }

  public static function indexCopyField(h:Holder, idx:Int):Int {
    return h.flat[idx].value;
  }

  public static function indexWithMutatingCall(h:Holder):Int {
    final item = h.flat[h.nextIndex()];
    return item.value + h.cursor;
  }

  public static function readLen(h:Holder):Int {
    return h.flat.length + h.items.length;
  }

  public static function passSafeRef(h:Holder):Int {
    return sumFlat(h.flat, h.tags);
  }

  public static function passAliasingHolder(h:Holder):Int {
    return mutateHolderAndSum(h, h.flat) + h.flat.length;
  }

  public static function passTransitiveAliasing(w:Wrapper, h:Holder):Int {
    return mutateViaWrapper(w, h.flat) + h.flat.length;
  }
}
`;

const rustTest = `
use chunk7_probe::probe::chunk7_ref_cell_field_borrow::{Chunk7RefCellFieldBorrow, Holder, Item, Wrapper};
use chunk7_probe::runtime::u_string::UString;
use std::cell::RefCell;
use std::rc::Rc;

fn make_holder() -> Rc<RefCell<Holder>> {
    let items = vec![
        vec![Item { value: 2, label: UString::from("a") }, Item { value: 5, label: UString::from("b") }],
        vec![Item { value: 11, label: UString::from("c") }],
    ];
    let flat = vec![
        Item { value: 3, label: UString::from("x") },
        Item { value: 7, label: UString::from("y") },
    ];
    let tags = vec![UString::from("t1"), UString::from("t2"), UString::from("t3")];
    Holder::new(items, flat, tags)
}

#[test]
fn chunk7_refcell_field_borrow_runtime() {
    let h = make_holder();
    assert_eq!(Chunk7RefCellFieldBorrow::chunk7_ref_cell_field_borrow_index_nested(h.clone(), 0), 7);
    assert_eq!(Chunk7RefCellFieldBorrow::chunk7_ref_cell_field_borrow_index_nested(h.clone(), 1), 11);
    assert_eq!(Chunk7RefCellFieldBorrow::chunk7_ref_cell_field_borrow_index_copy_field(h.clone(), 1), 7);
    assert_eq!(Chunk7RefCellFieldBorrow::chunk7_ref_cell_field_borrow_index_with_mutating_call(h.clone()), 4);
    assert_eq!(Chunk7RefCellFieldBorrow::chunk7_ref_cell_field_borrow_read_len(h.clone()), 4);
    assert_eq!(Chunk7RefCellFieldBorrow::chunk7_ref_cell_field_borrow_pass_safe_ref(h.clone()), 13);
    assert_eq!(Chunk7RefCellFieldBorrow::chunk7_ref_cell_field_borrow_pass_aliasing_holder(h.clone()), 13);
    let h2 = make_holder();
    let w = Wrapper::new(h2.clone());
    assert_eq!(Chunk7RefCellFieldBorrow::chunk7_ref_cell_field_borrow_pass_transitive_aliasing(w, h2), 13);
}
`;

test("Chunk 7 borrows RefCell Vec fields without cloning on index/len/safe-ref and avoids BorrowMutError", () => {
  const dir = makeScratch("run");
  const srcDir = path.join(dir, "src", "probe");
  const outDir = path.join(dir, "gen");
  fs.mkdirSync(srcDir, { recursive: true });
  fs.mkdirSync(outDir, { recursive: true });
  fs.writeFileSync(path.join(srcDir, "Chunk7RefCellFieldBorrow.hx"), probeHaxe);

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
    "-D", "package-name=chunk7-probe",
    "-D", "package-license=MIT",
    "-D", "rust-output=" + outDir,
    "probe.Chunk7RefCellFieldBorrow",
  ];
  const gen = Bun.spawnSync(["haxe", ...hxml], { cwd: root, stdout: "pipe", stderr: "pipe" });
  expect(gen.exitCode, gen.stderr.toString()).toBe(0);

  const rs = fs.readFileSync(path.join(outDir, "probe", "chunk7_ref_cell_field_borrow.rs"), "utf8");
  expect(rs).not.toContain(".clone()[");
  expect(rs).not.toContain(".clone().len(");
  expect(rs).toContain("&h.borrow().flat");
  expect(rs).toContain("&h.borrow().tags");

  const testsDir = path.join(outDir, "tests");
  fs.mkdirSync(testsDir, { recursive: true });
  fs.writeFileSync(path.join(testsDir, "chunk7.rs"), rustTest);
  fs.appendFileSync(
    path.join(outDir, "Cargo.toml"),
    '\n[[test]]\nname = "chunk7"\npath = "tests/chunk7.rs"\n',
  );

  const testRun = Bun.spawnSync(
    ["cargo", "test", "--quiet", "--test", "chunk7"],
    { cwd: outDir, stdout: "pipe", stderr: "pipe" },
  );
  expect(testRun.exitCode, testRun.stdout.toString() + testRun.stderr.toString()).toBe(0);

  fs.rmSync(dir, { recursive: true, force: true });
}, 60_000);
