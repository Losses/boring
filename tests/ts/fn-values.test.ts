import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { installTargetTreeReport, withTargetTree, type TargetId } from "../support/target-trees";
import { compileWithBrbr } from "../support/brbr-compile";

installTargetTreeReport(import.meta.path);

/**
 * The Rust realization of a Haxe function value is the single-thread shape the
 * target policy fixes; a threaded shape is ruled out:
 *
 *   docs/specs/target-semantic-policy.md:43-56 -- "Rust must not smuggle
 *   Arc/Mutex in to prepare for a possible future threaded host", and
 *   `Rc<RefCell<dyn FnMut(..) -> R>>` = function value,
 *   `Rc<RefCell<dyn Trait>>` = interface / shared interface.
 *
 * The assertions below therefore pin the Rc<RefCell<...>> spellings. They
 * previously pinned `Arc<dyn Fn(..) + Send + Sync>`, which no policy sanctions:
 * a threaded realization is a separate target policy, never this v1 one.
 */

const root = path.resolve(__dirname, "../..");

function read(relative: string): string {
  return fs.readFileSync(path.join(root, relative), "utf8");
}

const targetTrees: ReadonlyArray<{ readonly target: TargetId; readonly file: string }> = [
  { target: "ts", file: "reference/ts/gen-tests/boring/FnValuesOps.ts" },
  { target: "kotlin", file: "reference/kotlin/gen-tests/boring/FnValuesOps.kt" },
  { target: "swift", file: "reference/swift/gen-tests/boring/FnValuesOps.swift" },
  { target: "dart", file: "reference/dart/gen-tests/boring/fn_values_ops.dart" },
  { target: "rust", file: "reference/rust/gen/src/boring/fn_values_ops.rs" },
];

describe("first-class function value generated trees", () => {
  test("all five targets emit the probe module", () => {
    for(const { target, file } of targetTrees) {
      withTargetTree(target, "fn-values: all five targets emit the probe module", () => {
        expect(read(file)).toContain("FnValuesOps");
      });
    }
  });

  test("TypeScript, Kotlin, Swift, and Dart keep static function storage", () => {
    const ts = read("reference/ts/gen-tests/boring/FnValuesOps.ts");
    expect(ts).toContain("public static defaultTag: (id: number) => string =");
    expect(ts).toContain("defaultTag");

    const kotlin = read("reference/kotlin/gen-tests/boring/FnValuesOps.kt");
    expect(kotlin).toContain("companion object");
    expect(kotlin).toContain("var defaultTag: (id: Int) -> String = { id: Int ->");
    expect(kotlin).toContain('"tag" + id.toString()');

    withTargetTree("swift", "fn-values: TypeScript, Kotlin, Swift, and Dart keep static function storage", () => {
      const swift = read("reference/swift/gen-tests/boring/FnValuesOps.swift");
      // Swift stores a Haxe String as Array<UInt16> (docs/architecture/
      // INTERFACE-REQUIREMENTS.md:235 "String <-> Array<UInt16>", restated for
      // the buffer at docs/specs/stdlib/08-string-buffer.md:132 and shown as a
      // value type at docs/specs/features/10-static-extension.md:152). The
      // closure type therefore ends in [UInt16]; the native String type is
      // unused here.
      expect(swift).toContain("static var defaultTag: (Int32) -> String =");
      expect(swift).toContain("defaultTag");
    });

    const dart = read("reference/dart/gen-tests/boring/fn_values_ops.dart");
    expect(dart).toContain("static String Function(int) defaultTag =");
    expect(dart).toContain("defaultTag");
  });

  test("Rust uses one shared-handle representation and adapts indirect lengths", () => {
    const rust = read("reference/rust/gen/src/boring/fn_values_ops.rs");
    expect(rust).toContain("pub style_at: std::rc::Rc<std::cell::RefCell<dyn FnMut(i32) -> String>>");
    expect(rust).toContain("pub resolver: std::rc::Rc<std::cell::RefCell<dyn NameResolver>>");
    expect(rust).toContain("pub fn new(style_at: std::rc::Rc<std::cell::RefCell<dyn FnMut(i32) -> String>>, resolver: std::rc::Rc<std::cell::RefCell<dyn NameResolver>>) -> Self");
    expect(rust).toContain("pub fn apply_picker(values: &Vec<String>, mut pick: std::rc::Rc<std::cell::RefCell<dyn FnMut(i32) -> String>>)");
    expect(rust).toContain("let mut __fn_guard = pick.borrow_mut();");
    expect(rust).toContain("pub fn make_prefixer(prefix: String) -> std::rc::Rc<std::cell::RefCell<dyn FnMut(String) -> String>>");
    expect(rust).toContain("std::rc::Rc::new(std::cell::RefCell::new(move |suffix: String|");
    expect(rust).toContain("pub static FN_VALUES_OPS_DEFAULT_TAG:");
    expect(rust).not.toMatch(/(?:style_at|resolver): NameResolver/);
  });

  test("Rust's f32 tree carries the same function-value lowering", () => {
    const rust = read("reference/rust-f32/gen/src/boring/fn_values_ops.rs");
    expect(rust).toContain("std::rc::Rc<std::cell::RefCell<dyn FnMut(i32) -> String>>");
    expect(rust).toContain("std::rc::Rc<std::cell::RefCell<dyn NameResolver>>");
    expect(rust).toContain("std::rc::Rc::new(std::cell::RefCell::new(move |suffix: String|");
    expect(rust).toContain("pub static FN_VALUES_OPS_DEFAULT_TAG:");
    expect(rust).toContain("i32::wrapping_sub(values.len() as i32, 1)");
  });

  test("Rust realizes every function-value position as one shared handle", () => {
    const rust = read("reference/rust/gen/src/boring/static_ref_ops.rs");
    expect(rust).toContain("pub fn take_fn(mut callback: std::rc::Rc<std::cell::RefCell<dyn FnMut(i32) -> String>>)");
    expect(rust).toContain("let mut r#fn: std::rc::Rc<std::cell::RefCell<dyn FnMut(i32) -> String>> = std::rc::Rc::new(std::cell::RefCell::new(StaticRefOps::render));");
    expect(rust).toContain("pub fn return_fn() -> std::rc::Rc<std::cell::RefCell<dyn FnMut(i32) -> String>>");
    expect(rust).toContain("StaticRefStatics::compare_strings(&__p0, &__p1)");

    const sortedTable = read("reference/rust/gen/src/runtime/sorted_table.rs");
    expect(sortedTable).toContain("pub fn sorted_table_map_builder<K: Clone, V: Clone>(compare: Rc<RefCell<dyn FnMut(&K, &K) -> i32>>)");
    expect(sortedTable).toContain("pub compare: SortedCompare<K>,");
  });

  test("Rust's f32 tree bounds the resident comparator", () => {
    const sortedTable = read("reference/rust-f32/gen/src/runtime/sorted_table.rs");
    expect(sortedTable).toContain("pub fn sorted_table_set_builder<K: Clone>(compare: Rc<RefCell<dyn FnMut(&K, &K) -> i32>>)");
    expect(sortedTable).toContain("pub compare: SortedCompare<K>,");
  });
});

describe("static function field capture validation", () => {
  test("a capturing static initializer reports the ruled Rust error", async () => {
    const mutationRoot = fs.mkdtempSync(path.join(root, ".fn-values-mutation-"));
    try {
      const sourceRoot = path.join(mutationRoot, "samples");
      const sourceFile = path.join(sourceRoot, "boring/FnValuesOps.hx");
      const output = path.join(mutationRoot, "rust");
      const hxml = path.join(mutationRoot, "capture-rust.hxml");
      const source = read("samples/boring/FnValuesOps.hx");
      const variant = source
        .replace(
          "class FnValuesOps {",
          "class FnValuesOps {\n\tpublic static var capturedPrefix:String = \"captured\";",
        )
        .replace(
          'function(id:Int) return "tag" + id',
          "function(id:Int) return capturedPrefix + id",
        );
      expect(variant).toContain("capturedPrefix + id");

      fs.mkdirSync(path.dirname(sourceFile), { recursive: true });
      fs.writeFileSync(sourceFile, variant);

      const res = compileWithBrbr({
        sourceRoots: [sourceRoot, path.join(root, "samples")],
        packages: ["boring"],
        target: "rust",
        outDir: output,
        defines: ["runtime-import=crate::runtime", "runtime-emit=runtime"],
      });
      expect(res.exitCode).not.toBe(0);
      expect(res.stdout + res.stderr).toContain("static function fields accept capture-free initializers only");
    } finally {
      fs.rmSync(mutationRoot, { recursive: true, force: true });
    }
    // One full haxe macro-compiler run (rust target) measured at 23.7 s
    // (baseline machine, quiet window); 60_000 keeps ≥2× margin. The explicit
    // timeout raises only the harness patience for that subprocess, never
    // the asserted behavior.
  }, 60_000);
});
