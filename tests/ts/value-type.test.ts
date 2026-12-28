import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { compileWithBrbr, type BrbrTarget } from "../support/brbr-compile";
import { installTargetTreeReport, withTargetTree } from "../support/target-trees";

installTargetTreeReport(import.meta.path);

const root = path.resolve(__dirname, "../..");
const markerError = "value type markers accept single-field abstracts over a primitive representation only";

function read(relativePath: string): string {
  return fs.readFileSync(path.join(root, relativePath), "utf8");
}

interface MutationTarget {
  compiler: string;
  define: string;
  id: string;
}

interface MutationResult {
  exitCode: number;
  output: string;
}

const mutationTargets: MutationTarget[] = [
  { compiler: "tscompiler.Compiler.use()", define: "ts-output", id: "ts" },
  { compiler: "kotlincompiler.Compiler.use()", define: "kotlin-output", id: "kotlin" },
  { compiler: "swiftcompiler.Compiler.use()", define: "swift-output", id: "swift" },
  { compiler: "dartcompiler.Compiler.use()", define: "dart-output", id: "dart" },
  { compiler: "rustcompiler.Compiler.use()", define: "rust-output", id: "rust" },
];

const invalidShapes = {
  "non-primitive representation": `package mutation;

@:valueType
abstract Invalid(Array<Int>) from Array<Int> {
  public function new(value:Array<Int>) this = value;
}
`,
  "generic abstract": `package mutation;

@:valueType
abstract Invalid<T>(T) from T {
  public function new(value:T) this = value;
}
`,
  "class declaration": `package mutation;

@:valueType
class Invalid {
  public function new() {}
}
`,
} as const;

function runMutation(sourceRoot: string, output: string, target: MutationTarget): MutationResult {
  const result = compileWithBrbr({
    sourceRoots: [sourceRoot],
    packages: ["mutation"],
    target: target.id as BrbrTarget,
    outDir: output,
  });
  return {
    exitCode: result.exitCode,
    output: result.stdout + result.stderr,
  };
}

// A value wrapper whose members cover the three emission shapes the Swift and
// Dart wrappers must distinguish: a plain static factory, an implicit-cast
// static factory, and an instance method that throws. The Swift factory and
// the throwing instance method both need the throws marker; the Dart
// extension type needs static on the two factories only.
const staticMemberShape = `package mutation;

import std.Result;

enum BlankFaceError {
  Blank;
  Empty;
}

@:valueType
abstract StaticFace(String) from String {
  public inline function new(value:String) this = value;

  public static function of(value:String):Result<StaticFace, BlankFaceError> {
    if(StringTools.trim(value) == "") return Err(Blank);
    return Ok(new StaticFace(value));
  }

  public static function fromString(value:String):Result<StaticFace, BlankFaceError>
    return of(value);

  public function validate():Result<StaticFace, BlankFaceError> {
    if(this.length == 0) return Err(Empty);
    return Ok(this);
  }

  public function toString():String return this;
}

class StaticFaceConsumer {
  public static function run(value:StaticFace):Result<StaticFace, BlankFaceError> return value.validate();
}
`;

function runWithBrbr(sourceRoot: string, output: string, target: MutationTarget) {
  const defines = target.id === "dart"
    ? ["runtime-import=@boring/runtime", "runtime-emit=."]
    : target.id === "kotlin"
      ? ["runtime-import=boring.runtime"]
      : undefined;
  return compileWithBrbr({
    sourceRoots: [sourceRoot],
    packages: ["mutation"],
    target: target.id as BrbrTarget,
    outDir: output,
    defines,
  });
}

describe("value wrapper generated trees", () => {
  test("renders the five target representations and member forms", () => {
    const ts = read("reference/ts/gen/boring/ValueTypeOps.ts");
    expect(ts).toContain("export type Ic = number;");
    expect(ts).toContain("export class Ic_Impl_");
    expect(ts).toContain("public static toPx(_this: number, emPx: number): number");
    expect(ts).toContain("static plus(a: Ic, b: Ic): Ic");
    expect(ts).toContain("static negate(a: Ic): Ic");
    expect(ts).toContain("public static ZERO: Ic =");
    expect(ts).toContain("export type FontFaceId = string;");
    expect(ts).toContain("public static create(value: string): BoringResult<FontFaceId, ValueError>");
    expect(ts).not.toContain("export class Ic {");

    const tsConsumer = read("reference/ts/gen-tests/boring/ValueTypeConsumer.ts");
    expect(tsConsumer).toContain("const b: Ic = Ic_Impl_.ZERO;");
    expect(tsConsumer).toContain("return FontFaceId_Impl_.toString(id);");

    const kotlin = read("reference/kotlin/gen/boring/ValueTypeOps.kt");
    expect(kotlin).toContain("@JvmInline\nvalue class Ic(val value: Double)");
    expect(kotlin).toContain("fun plus(a: Ic, b: Ic): Ic");
    expect(kotlin).toContain("fun negate(a: Ic): Ic");
    expect(kotlin).toContain("companion object");
    expect(kotlin).toContain("var ZERO: Ic = Ic(");

    withTargetTree("swift", "value-type: renders the five target representations and member forms", () => {
      const swift = read("reference/swift/gen/boring/ValueTypeOps.swift");
      expect(swift).toContain("public typealias Ic = Double");
      expect(swift).toContain("public struct Ic_Impl_");
      expect(swift).toContain("internal static func plus(_ a: Ic, _ b: Ic) -> Ic");
      expect(swift).toContain("internal static func negate(_ a: Ic) -> Ic");
      expect(swift).toContain("public typealias FontFaceId = String");
      expect(read("reference/swift/gen-tests/boring/ValueTypeConsumer.swift"))
        .toContain("let count: Double = a + b");
    });

    const dart = read("reference/dart/gen/lib/boring/value_type_ops.dart");
    expect(dart).toContain("extension type Ic(double value)");
    expect(dart).toContain("static Ic plus(Ic a, Ic b)");
    expect(dart).toContain("static Ic negate(Ic a)");
    expect(dart).toContain("static Ic ZERO = Ic(");
    expect(dart).toContain("static BoringResult<FontFaceId, ValueError> create(String value)");

    const rust = read("reference/rust/gen/src/boring/value_type_ops.rs");
    expect(rust).toContain("pub type Ic = f64;");
    expect(rust).toContain("pub struct Ic_Impl_ {}");
    expect(rust).toContain("pub(crate) fn plus(a: &Ic, b: &Ic) -> Ic");
    expect(rust).toContain("pub(crate) fn negate(a: &Ic) -> Ic");
    expect(rust).toContain("pub static IC_IMPL__ZERO:");
    expect(rust).toContain("pub type FontFaceId = String;");
    expect(rust).toContain("pub fn create(value: String) -> Result<FontFaceId, ValueError>");

    const rustF32 = read("reference/rust-f32/gen/src/boring/value_type_ops.rs");
    expect(rustF32).toContain("pub type Ic = f32;");
    expect(rustF32).toContain("pub struct Ic_Impl_ {}");
  });

  test("rejects each invalid marker shape with the ruled error on every target", () => {
    const mutationRoot = fs.mkdtempSync(path.join(root, ".value-type-mutation-"));
    try {
      for(const [name, source] of Object.entries(invalidShapes)) {
        const sourceRoot = path.join(mutationRoot, name.replaceAll(" ", "-"));
        fs.mkdirSync(path.join(sourceRoot, "mutation"), { recursive: true });
        fs.writeFileSync(path.join(sourceRoot, "mutation/Invalid.hx"), source);
        for(const target of mutationTargets) {
          const output = path.join(sourceRoot, target.id);
          const result = runMutation(sourceRoot, output, target);
          expect(result.exitCode).not.toBe(0);
          expect(result.output).toContain(markerError);
        }
      }
    } finally {
      fs.rmSync(mutationRoot, { recursive: true, force: true });
    }
    // Fifteen haxe macro-compiler runs (three invalid marker shapes across
    // the five targets, run synchronously) measured at 353.7 s total
    // (baseline machine, quiet window); 720_000 keeps ≥2× margin. The
    // explicit timeout raises only the harness patience for those
    // subprocesses, never the asserted behavior.
  }, 720_000);

  test("renders value wrapper static members as static with Swift throws", () => {
    const sourceRoot = fs.mkdtempSync(path.join(root, ".value-type-mutation-static-"));
    try {
      fs.mkdirSync(path.join(sourceRoot, "mutation"), { recursive: true });
      fs.writeFileSync(path.join(sourceRoot, "mutation/StaticFace.hx"), staticMemberShape);
      for(const target of mutationTargets) {
        if(target.id !== "swift" && target.id !== "dart") continue;
        const compile = runWithBrbr(sourceRoot, path.join(sourceRoot, target.id), target);
        expect(compile.exitCode, compile.stdout + compile.stderr).toBe(0);
      }
      const swift = fs.readFileSync(path.join(sourceRoot, "swift/mutation/StaticFace.swift"), "utf8");
      expect(swift).toContain("public static func of(_ value: String) -> Result<StaticFace, BlankFaceError> {");
      expect(swift).toContain("public static func fromString(_ value: String) -> Result<StaticFace, BlankFaceError> {");
      expect(swift).toContain("public static func validate(_ this: String) -> Result<StaticFace, BlankFaceError> {");
      const dart = fs.readFileSync(path.join(sourceRoot, "dart/lib/mutation/static_face.dart"), "utf8");
      expect(dart).toContain("static BoringResult<StaticFace, BlankFaceError> of(String value) {");
      expect(dart).toContain("static BoringResult<StaticFace, BlankFaceError> fromString(String value) {");
      expect(dart).toContain("static BoringResult<StaticFace, BlankFaceError> validate(String this_) {");
      expect(read("reference/swift/gen/boring/StaticStateOps.swift")).toContain("public static func install(_ value: String) {");
    } finally {
      fs.rmSync(sourceRoot, { recursive: true, force: true });
    }
  }, 120_000);

// An inline representation accessor returns `this` as the wrapper's stored
// representation. Haxe lowers the access to an unboxing cast, and Kotlin keeps
// a value class inline, so the emitted argument names the stored field and
// never passes the wrapper into a representation-typed slot.
const fieldAccessShape = `package mutation;

@:valueType
abstract FaceId(String) {
  public inline function new(value:String) this = value;

  public static function of(value:String):FaceId return new FaceId(value);

  public var value(get, never):String;

  inline function get_value():String
    return this;

  public function toString():String
    return this;
}

class FaceIdConsumer {
  public static function consume(value:String):Void {}

  public static function run():Void {
    var id = FaceId.of("x");
    consume(id.value);
    consume(id.toString());
  }
}
`;

test("reads an inline representation accessor as the stored field", () => {
  const sourceRoot = fs.mkdtempSync(path.join(root, ".value-type-mutation-field-"));
  try {
    fs.mkdirSync(path.join(sourceRoot, "mutation"), { recursive: true });
    // The consumer is the fixture module's main type, so the generation entry
    // can name it directly.
    fs.writeFileSync(path.join(sourceRoot, "mutation/FaceIdConsumer.hx"), fieldAccessShape);
    const kotlin = mutationTargets.find(target => target.id === "kotlin")!;
    const compile = runWithBrbr(sourceRoot, path.join(sourceRoot, "kotlin"), kotlin);
    expect(compile.exitCode, compile.stdout + compile.stderr).toBe(0);
    const generated = fs.readFileSync(path.join(sourceRoot, "kotlin/mutation/FaceIdConsumer.kt"), "utf8");
    expect(generated).toContain("value class FaceId(val value: String)");
    expect(generated).toContain("val `this`: String = id.value");
    expect(generated).toContain("FaceIdConsumer.consume(FaceId_Impl_.toString(id.value))");
    const swift = mutationTargets.find(target => target.id === "swift")!;
    const swiftCompile = runWithBrbr(sourceRoot, path.join(sourceRoot, "swift"), swift);
    expect(swiftCompile.exitCode, swiftCompile.stdout + swiftCompile.stderr).toBe(0);
    const swiftGenerated = fs.readFileSync(path.join(sourceRoot, "swift/mutation/FaceIdConsumer.swift"), "utf8");
    expect(swiftGenerated).toContain("FaceId_Impl_.toString(id)");
  } finally {
    fs.rmSync(sourceRoot, { recursive: true, force: true });
  }
}, 120_000);

  // A resident string slice inside an `@:extension` body renders a clamp whose
  // `min` calls must be module-qualified: the Swift extension inherits
  // `Sequence.min`, which wins over the global function inside the body.
  test("qualifies the global min inside an extension slice", () => {
    const sourceRoot = fs.mkdtempSync(path.join(root, ".value-type-mutation-slice-"));
    try {
      fs.mkdirSync(path.join(sourceRoot, "mutation"), { recursive: true });
      fs.writeFileSync(path.join(sourceRoot, "mutation/SliceSupport.hx"), `package mutation;

import std.ReadOnlyArray;

class SliceSupport {
  @:extension
  public static function cut(values:ReadOnlyArray<Int>, text:String, start:Int, end:Int):String
    return text.substring(start, end);
}
`);
      const swift = mutationTargets.find(target => target.id === "swift")!;
      const compile = runWithBrbr(sourceRoot, path.join(sourceRoot, "swift"), swift);
      expect(compile.exitCode, compile.stdout + compile.stderr).toBe(0);
      const generated = fs.readFileSync(path.join(sourceRoot, "swift/mutation/SliceSupport.swift"), "utf8");
      expect(generated).toContain("public static func cut(_ values: [Int32], _ text: String, _ start: Int32, _ end: Int32) -> String");
      expect(generated).toContain("boringSubstring(text, start, end)");
    } finally {
      fs.rmSync(sourceRoot, { recursive: true, force: true });
    }
  }, 120_000);
});
