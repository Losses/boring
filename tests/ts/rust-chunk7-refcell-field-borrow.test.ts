import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";
import { compileWithBrbr } from "../support/brbr-compile";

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

fn make_holder() -> Holder {
    let items = vec![
        vec![Item::new(2, "a".to_string()), Item::new(5, "b".to_string())],
        vec![Item::new(11, "c".to_string())],
    ];
    let flat = vec![
        Item::new(3, "x".to_string()),
        Item::new(7, "y".to_string()),
    ];
    let tags = vec!["t1".to_string(), "t2".to_string(), "t3".to_string()];
    Holder::new(items, flat, tags)
}

#[test]
fn chunk7_refcell_field_borrow_runtime() {
    let mut h = make_holder();
    assert_eq!(Chunk7RefCellFieldBorrow::index_nested(&h, 0), 7);
    assert_eq!(Chunk7RefCellFieldBorrow::index_nested(&h, 1), 11);
    assert_eq!(Chunk7RefCellFieldBorrow::index_copy_field(&h, 1), 7);
    assert_eq!(Chunk7RefCellFieldBorrow::index_with_mutating_call(&mut h), 4);
    assert_eq!(Chunk7RefCellFieldBorrow::read_len(&h), 4);
    assert_eq!(Chunk7RefCellFieldBorrow::pass_safe_ref(&h), 13);
    assert_eq!(Chunk7RefCellFieldBorrow::pass_aliasing_holder(&mut h), 13);
    let h2 = make_holder();
    let mut w = Wrapper::new(h2.clone());
    assert_eq!(Chunk7RefCellFieldBorrow::pass_transitive_aliasing(&mut w, &h2), 12);
}
`;

test("Chunk 7 borrows RefCell Vec fields without cloning on index/len/safe-ref and avoids BorrowMutError", () => {
  const dir = makeScratch("run");
  const srcDir = path.join(dir, "src", "probe");
  const outDir = path.join(dir, "gen");
  fs.mkdirSync(srcDir, { recursive: true });
  fs.mkdirSync(outDir, { recursive: true });
  fs.writeFileSync(path.join(srcDir, "Chunk7RefCellFieldBorrow.hx"), probeHaxe);

  const gen = compileWithBrbr({
    sourceRoots: [path.join(dir, "src"), path.join(root, "samples")],
    packages: ["probe"],
    target: "rust",
    outDir,
    defines: [
      "runtime-import=crate::runtime",
      "runtime-emit=runtime",
      "rust-package-name=chunk7-probe",
      "package-license=MIT",
    ],
  });
  expect(gen.exitCode, gen.stderr).toBe(0);

  const rs = fs.readFileSync(path.join(outDir, "src", "probe", "chunk7_ref_cell_field_borrow.rs"), "utf8");
  expect(rs).not.toContain(".clone()[");
  expect(rs).not.toContain(".clone().len(");
  expect(rs).toContain("&h.flat");
  expect(rs).toContain("&h.tags");
  expect(rs).toContain("{ let __idx_hoist = h.next_index() as usize; &h.flat[__idx_hoist] }");
  expect(rs).toContain("{ let __arg_hoist_1 = (h.flat).clone(); Chunk7RefCellFieldBorrow::mutate_holder_and_sum(h, &__arg_hoist_1) }");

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
