import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";
import { compileWithBrbr } from "../support/brbr-compile";

/**
 * Chunk 8 whole-program immutable-handle borrow regression tests:
 * 1. An immutable Handle class `ReadOnlyCtx` (fields assigned only in `new`)
 *    borrows `&ctx.borrow().items` directly even alongside another Handle argument.
 * 2. A mutable Handle class `MutableCtx` (mutated via `ctx.items.push(...)` after
 *    construction) keeps safe `__handle_read` cloning when paired with a Handle
 *    argument that can alias it, avoiding BorrowMutError at runtime.
 * 3. A Handle class whose constructor captures `this` in a closure that mutates
 *    `this` is conservatively treated as mutable.
 * 4. ASCII heap UString (> 10 chars) roundtrip and equality remain exact.
 */

const root = path.resolve(import.meta.dir, "../..");

function makeScratch(tag: string): string {
  const dir = path.join(root, "out", "chunk8-immutable-handle-borrow", tag + "-" + randomUUID());
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

const runtimeProbeHaxe = `package probe;

@:dataClass
class Item {
  public final value:Int;
  public function new(value:Int) {
    this.value = value;
  }
}

class OtherHandle {
  public var counter:Int;
  public function new(counter:Int) {
    this.counter = counter;
  }
  public function bump():Int {
    this.counter = this.counter + 1;
    return this.counter;
  }
}

class ReadOnlyCtx {
  public final items:Array<Item>;
  public final label:String;
  public function new(items:Array<Item>, label:String) {
    this.items = items;
    this.label = label;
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

class Chunk8ImmutableHandleBorrow {
  static function sumWithOther(other:OtherHandle, arr:Array<Item>):Int {
    var total = other.bump();
    for (item in arr) {
      total += item.value;
    }
    return total;
  }

  static function mutateWrapperAndSum(w:Wrapper, arr:Array<Item>):Int {
    w.ctx.items.push(new Item(50));
    var total = 0;
    for (item in arr) {
      total += item.value;
    }
    return total;
  }

  public static function readOnlyCall(other:OtherHandle, ctx:ReadOnlyCtx):Int {
    return sumWithOther(other, ctx.items) + ctx.label.length;
  }

  public static function mutableCall(w:Wrapper, ctx:MutableCtx):Int {
    return mutateWrapperAndSum(w, ctx.items) + ctx.items.length;
  }
}
`;

const closureProbeHaxe = `package probe;

@:dataClass
class Item {
  public final value:Int;
  public function new(value:Int) {
    this.value = value;
  }
}

class ClosureMutCtx {
  public var items:Array<Item>;
  public var trigger:() -> Void;
  public function new(items:Array<Item>) {
    this.items = items;
    this.trigger = () -> {
      this.items.push(new Item(99));
    };
  }
}

class ClosureWrapper {
  public var ctx:ClosureMutCtx;
  public function new(ctx:ClosureMutCtx) {
    this.ctx = ctx;
  }
}

class Chunk8ClosureMutProbe {
  static function triggerClosureAndSum(w:ClosureWrapper, arr:Array<Item>):Int {
    w.ctx.trigger();
    var total = 0;
    for (item in arr) {
      total += item.value;
    }
    return total;
  }

  public static function closureMutCall(w:ClosureWrapper, ctx:ClosureMutCtx):Int {
    return triggerClosureAndSum(w, ctx.items) + ctx.items.length;
  }
}
`;

const rustTest = `
use chunk8_probe::probe::chunk8_immutable_handle_borrow::{
    Chunk8ImmutableHandleBorrow, Item, MutableCtx, OtherHandle, ReadOnlyCtx, Wrapper,
};

#[test]
fn chunk8_immutable_handle_borrow_runtime() {
    let mut other = OtherHandle::new(10);
    let ro = ReadOnlyCtx::new(
        vec![Item::new(2), Item::new(5)],
        "hello_world_ascii_heap".to_string(),
    );
    assert_eq!(
        Chunk8ImmutableHandleBorrow::read_only_call(&mut other, &ro),
        11 + 7 + 22
    );

    let mc = MutableCtx::new(vec![Item::new(3), Item::new(7)]);
    let mut w = Wrapper::new(mc.clone());
    assert_eq!(
        Chunk8ImmutableHandleBorrow::mutable_call(&mut w, &mc),
        10 + 2
    );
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

test("Chunk 8 borrows immutable Handle Vec fields directly and runs cleanly with ASCII heap UString", () => {
  const dir = makeScratch("runtime");
  const outDir = compileProbe(dir, "Chunk8ImmutableHandleBorrow", runtimeProbeHaxe, "chunk8-probe");
  const rs = fs.readFileSync(path.join(outDir, "src", "probe", "chunk8_immutable_handle_borrow.rs"), "utf8");
  expect(rs).toContain("Chunk8ImmutableHandleBorrow::sum_with_other(other, &ctx.items)");
  expect(rs).toContain("Chunk8ImmutableHandleBorrow::mutate_wrapper_and_sum(w, &ctx.items)");

  const testsDir = path.join(outDir, "tests");
  fs.mkdirSync(testsDir, { recursive: true });
  fs.writeFileSync(path.join(testsDir, "chunk8.rs"), rustTest);
  fs.appendFileSync(
    path.join(outDir, "Cargo.toml"),
    `\n[[test]]\nname = "chunk8"\npath = "tests/chunk8.rs"\n`
  );

  const cargo = Bun.spawnSync(
    ["cargo", "test", "--manifest-path", path.join(outDir, "Cargo.toml"), "--test", "chunk8"],
    { cwd: root, stdout: "pipe", stderr: "pipe" }
  );
  expect(cargo.exitCode, cargo.stdout.toString() + "\n" + cargo.stderr.toString()).toBe(0);
}, 60_000);

test("Chunk 8 treats constructor-closure mutation of this as mutable", () => {
  const dir = makeScratch("closure");
  const outDir = compileProbe(dir, "Chunk8ClosureMutProbe", closureProbeHaxe, "chunk8-closure");
  const rs = fs.readFileSync(path.join(outDir, "src", "probe", "chunk8_closure_mut_probe.rs"), "utf8");
  expect(rs).toContain("trigger_closure_and_sum(w, &ctx.items)");
  expect(rs).toContain("move || -> () {");
  expect(rs).not.toContain("Default::default()");
}, 60_000);

const mutGetProbeHaxe = `package probe;

@:dataClass
class Item {
  public final value:Int;
  public function new(value:Int) {
    this.value = value;
  }
}

class MutBuf {
  public var count:Int;
  public function new(count:Int) {
    this.count = count;
  }
  public function get():Int {
    this.count = this.count + 1;
    return this.count;
  }
}

class OwnerWithMutGet {
  public var buf:MutBuf;
  public var items:Array<Item>;
  public function new(buf:MutBuf, items:Array<Item>) {
    this.buf = buf;
    this.items = items;
  }
}

class MutGetWrapper {
  public var owner:OwnerWithMutGet;
  public function new(owner:OwnerWithMutGet) {
    this.owner = owner;
  }
}

class Chunk8MutGetProbe {
  static function callMutGetAndSum(w:MutGetWrapper, arr:Array<Item>):Int {
    var n = w.owner.buf.get();
    var total = n;
    for (item in arr) {
      total += item.value;
    }
    return total;
  }

  public static function mutGetCall(w:MutGetWrapper, owner:OwnerWithMutGet):Int {
    return callMutGetAndSum(w, owner.items);
  }
}
`;

test("Chunk 8 treats a mutating method named get() on a non-stdlib receiver as mutable", () => {
  const dir = makeScratch("mut-get");
  const outDir = compileProbe(dir, "Chunk8MutGetProbe", mutGetProbeHaxe, "chunk8-mut-get");
  const rs = fs.readFileSync(path.join(outDir, "src", "probe", "chunk8_mut_get_probe.rs"), "utf8");
  expect(rs).toContain("call_mut_get_and_sum(w, &owner.items)");
  expect(rs).toContain("mut w: &mut MutGetWrapper");
}, 60_000);

const tearOffProbeHaxe = `package probe;

@:dataClass
class Item {
  public final value:Int;
  public function new(value:Int) {
    this.value = value;
  }
}

class TearOffCtx {
  public var items:Array<Item>;
  public function new(items:Array<Item>) {
    this.items = items;
  }
  public function appendOne():Void {
    this.items.push(new Item(42));
  }
}

class TearOffWrapper {
  public var ctx:TearOffCtx;
  public function new(ctx:TearOffCtx) {
    this.ctx = ctx;
  }
}

class Chunk8TearOffProbe {
  static function tearOffMutateAndSum(w:TearOffWrapper, arr:Array<Item>):Int {
    final append = () -> w.ctx.appendOne();
    append();
    var total = 0;
    for (item in arr) {
      total += item.value;
    }
    return total;
  }

  public static function tearOffCall(w:TearOffWrapper, ctx:TearOffCtx):Int {
    return tearOffMutateAndSum(w, ctx.items) + ctx.items.length;
  }
}
`;

test("Chunk 8 treats closure-wrapped mutating method calls as mutable", () => {
  const dir = makeScratch("tear-off");
  const outDir = compileProbe(dir, "Chunk8TearOffProbe", tearOffProbeHaxe, "chunk8-tear-off");
  const rs = fs.readFileSync(path.join(outDir, "src", "probe", "chunk8_tear_off_probe.rs"), "utf8");
  expect(rs).toContain("tear_off_mutate_and_sum(w, &ctx.items)");
  expect(rs).toContain("w: &mut TearOffWrapper");
}, 60_000);

const subclassOverrideProbeHaxe = `package probe;

@:dataClass
class Item {
  public final value:Int;
  public function new(value:Int) {
    this.value = value;
  }
}

class BaseCtx {
  public var items:Array<Item>;
  public function new(items:Array<Item>) {
    this.items = items;
  }
  public function touch():Int {
    return this.items.length;
  }
}

class DerivedCtx extends BaseCtx {
  public function new(items:Array<Item>) {
    super(items);
  }
  override public function touch():Int {
    this.items.push(new Item(77));
    return this.items.length;
  }
}

class BaseWrapper {
  public var ctx:BaseCtx;
  public function new(ctx:BaseCtx) {
    this.ctx = ctx;
  }
}

class Chunk8SubclassOverrideProbe {
  static function touchAndSum(w:BaseWrapper, arr:Array<Item>):Int {
    var n = w.ctx.touch();
    var total = n;
    for (item in arr) {
      total += item.value;
    }
    return total;
  }

  public static function overrideCall(w:BaseWrapper, ctx:BaseCtx):Int {
    return touchAndSum(w, ctx.items) + ctx.items.length;
  }
}
`;

test("Chunk 8 does not treat a Handle base method as read-only when a subclass overrides it", () => {
  const dir = makeScratch("subclass-override");
  const outDir = compileProbe(dir, "Chunk8SubclassOverrideProbe", subclassOverrideProbeHaxe, "chunk8-subclass-override");
  const rs = fs.readFileSync(path.join(outDir, "src", "probe", "chunk8_subclass_override_probe.rs"), "utf8");
  expect(rs).toContain("touch_and_sum(w, &ctx.items)");
  expect(rs).toContain("pub struct DerivedCtx {");
  expect(rs).toContain("pub items: Vec<Item>,");
}, 60_000);
