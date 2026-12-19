import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { installTargetTreeReport, withTargetTree } from "../support/target-trees";

installTargetTreeReport(import.meta.path);

const root = path.resolve(__dirname, "../..");

interface SelfTarget {
  compiler: string;
  define: string;
  file: string;
  id: string;
  shadow: string;
}

const selfTargets: SelfTarget[] = [
  {
    compiler: "tscompiler.Compiler.use()",
    define: "ts-output",
    file: "boring/NoneDrawKind.ts",
    id: "ts",
    shadow: "packages/compiler/reflaxe/ts/std-shadow",
  },
  {
    compiler: "kotlincompiler.Compiler.use()",
    define: "kotlin-output",
    file: "boring/NoneDrawKind.kt",
    id: "kotlin",
    shadow: "packages/compiler/reflaxe/kotlin/std-shadow",
  },
  {
    compiler: "swiftcompiler.Compiler.use()",
    define: "swift-output",
    file: "boring/NoneDrawKind.swift",
    id: "swift",
    shadow: "packages/compiler/reflaxe/swift/std-shadow",
  },
  {
    compiler: "dartcompiler.Compiler.use()",
    define: "dart-output",
    file: "lib/boring/none_draw_kind.dart",
    id: "dart",
    shadow: "packages/compiler/reflaxe/dart/std-shadow",
  },
  {
    compiler: "rustcompiler.Compiler.use()",
    define: "rust-output",
    file: "boring/none_draw_kind.rs",
    id: "rust",
    shadow: "packages/compiler/reflaxe/rust/std-shadow",
  },
];

async function generateSelfConstruction(
  mutationRoot: string,
  sourceRoot: string,
  target: SelfTarget,
): Promise<string> {
  const sourceFile = path.join(sourceRoot, "boring/NoneDrawKind.hx");
  const hxml = path.join(mutationRoot, `${target.id}.hxml`);
  const output = path.join(mutationRoot, target.id);
  fs.mkdirSync(path.dirname(sourceFile), { recursive: true });
  fs.writeFileSync(sourceFile, [
    "package boring;",
    "",
    "class NoneDrawKind {",
    "  public static final instance:NoneDrawKind = new NoneDrawKind();",
    "  private function new() {}",
    "}",
    "",
  ].join("\n"));
  fs.writeFileSync(hxml, [
    "-lib reflaxe",
    "-lib boring",
    `-cp ${path.join(root, target.shadow)}`,
    `-cp ${path.join(root, target.shadow.replace("/std-shadow", ""))}`,
    `-cp ${sourceRoot}`,
    `-cp ${path.join(root, "samples")}`,
    `--macro Intercept.run(["${sourceRoot}"])`,
    "--macro haxe.macro.Compiler.addGlobalMetadata('boring', '@:build(std.RecordMember.build())')",
    `--macro ${target.compiler}`,
    `-D ${target.define}=${output}`,
    // A consumer build that references the resident module needs the runtime
    // package identity, exactly like the rust bundle in boring.json supplies it.
    ...(target.id === "rust" ? ["-D runtime-import=crate::runtime"] : []),
    ...(target.id === "dart" ? [`-D dart-test-output=${output}-tests`] : []),
    "boring.NoneDrawKind",
    "",
  ].join("\n"));

  const proc = Bun.spawn(["haxe", hxml], {
    cwd: root,
    stdout: "pipe",
    stderr: "pipe",
  });
  const [exitCode, stdout, stderr] = await Promise.all([
    proc.exited,
    new Response(proc.stdout).text(),
    new Response(proc.stderr).text(),
  ]);
  expect({ exitCode, stdout, stderr }).toEqual({ exitCode: 0, stdout: "", stderr: "" });
  return fs.readFileSync(path.join(output, target.file), "utf8");
}

test("@:sealed on a class reports the interface-only error", async () => {
  const mutationRoot = fs.mkdtempSync(path.join(root, ".sealed-variants-mutation-"));
  try {
    const sourceRoot = path.join(mutationRoot, "samples");
    const sourceFile = path.join(sourceRoot, "boring/InvalidSealed.hx");
    const hxml = path.join(mutationRoot, "invalid-sealed.hxml");
    fs.mkdirSync(path.dirname(sourceFile), { recursive: true });
    fs.writeFileSync(sourceFile, [
      "package boring;",
      "",
      "@:sealed",
      "class InvalidSealed {}",
      "",
    ].join("\n"));
    fs.writeFileSync(hxml, [
      "-lib reflaxe",
      "-lib boring",
      `-cp ${path.join(root, "packages/compiler/reflaxe/ts/std-shadow")}`,
      `-cp ${path.join(root, "packages/compiler/reflaxe/ts")}`,
      `-cp ${path.join(root, "samples")}`,
      `-cp ${sourceRoot}`,
      `--macro Intercept.run(["${sourceRoot}"])`,
      "--macro haxe.macro.Compiler.addGlobalMetadata('boring', '@:build(std.RecordMember.build())')",
      "--macro tscompiler.Compiler.use()",
      `-D ts-output=${path.join(mutationRoot, "ts")}`,
      "boring.InvalidSealed",
      "",
    ].join("\n"));

    const proc = Bun.spawn(["haxe", hxml], {
      cwd: root,
      stdout: "pipe",
      stderr: "pipe",
    });
    const [exitCode, stdout, stderr] = await Promise.all([
      proc.exited,
      new Response(proc.stdout).text(),
      new Response(proc.stderr).text(),
    ]);
    expect(exitCode).not.toBe(0);
    expect(stdout + stderr).toContain("@:sealed applies to interfaces only");
  } finally {
    fs.rmSync(mutationRoot, { recursive: true, force: true });
  }
  // One full haxe macro-compiler run measured at 23.4 s (baseline machine,
  // quiet window); 60_000 keeps ≥2× margin. The explicit timeout raises only
  // the harness patience for that subprocess, never the asserted behavior.
}, 60_000);

test("self-construction with arguments keeps the static initializer error", async () => {
  const mutationRoot = fs.mkdtempSync(path.join(root, ".sealed-variants-static-mutation-"));
  try {
    const sourceRoot = path.join(mutationRoot, "samples");
    const sourceFile = path.join(sourceRoot, "boring/InvalidSelfConstruction.hx");
    const hxml = path.join(mutationRoot, "invalid-self-construction.hxml");
    fs.mkdirSync(path.dirname(sourceFile), { recursive: true });
    fs.writeFileSync(sourceFile, [
      "package boring;",
      "",
      "class NoneDrawKind {",
      "  public static final bad:NoneDrawKind = new NoneDrawKind(1);",
      "  private function new(?marker:Int) {}",
      "}",
      "",
    ].join("\n"));
    fs.writeFileSync(hxml, [
      "-lib reflaxe",
      "-lib boring",
      `-cp ${path.join(root, "packages/compiler/reflaxe/ts/std-shadow")}`,
      `-cp ${path.join(root, "packages/compiler/reflaxe/ts")}`,
      `-cp ${path.join(root, "samples")}`,
      `-cp ${sourceRoot}`,
      `--macro Intercept.run(["${sourceRoot}"])`,
      "--macro haxe.macro.Compiler.addGlobalMetadata('boring', '@:build(std.RecordMember.build())')",
      "--macro tscompiler.Compiler.use()",
      `-D ts-output=${path.join(mutationRoot, "ts")}`,
      "boring.InvalidSelfConstruction",
      "",
    ].join("\n"));

    const proc = Bun.spawn(["haxe", hxml], {
      cwd: root,
      stdout: "pipe",
      stderr: "pipe",
    });
    const [exitCode, stdout, stderr] = await Promise.all([
      proc.exited,
      new Response(proc.stdout).text(),
      new Response(proc.stderr).text(),
    ]);
    expect(exitCode).not.toBe(0);
    expect(stdout + stderr).toContain("static field initializers accept null, literal, and empty array forms only");
  } finally {
    fs.rmSync(mutationRoot, { recursive: true, force: true });
  }
  // One full haxe macro-compiler run measured at 23.2 s (baseline machine,
  // quiet window); 60_000 keeps ≥2× margin. The explicit timeout raises only
  // the harness patience for that subprocess, never the asserted behavior.
}, 60_000);

test("the sanctioned self-construction static uses each target lane", async () => {
  const mutationRoot = fs.mkdtempSync(path.join(root, ".sealed-variants-static-shapes-"));
  try {
    const sourceRoot = path.join(mutationRoot, "samples");
    const trees: Record<string, string> = {};
    for(const target of selfTargets) {
      trees[target.id] = await generateSelfConstruction(mutationRoot, sourceRoot, target);
    }
    expect(trees.ts).toContain("public static readonly instance: NoneDrawKind = new NoneDrawKind();");
    expect(trees.kotlin).toContain("val instance: NoneDrawKind = NoneDrawKind()");
    expect(trees.swift).toContain("static let instance: NoneDrawKind = NoneDrawKind()");
    expect(trees.dart).toContain("static final instance = NoneDrawKind();");
    expect(trees.rust).not.toContain("#[allow(non_upper_case_globals)]");
    // A class-handle static is ThreadAffine (target-semantic-policy.md
  // P-1a): the owner-thread slot holds the Rc handle itself.
  expect(trees.rust).toContain("pub static NONE_DRAW_KIND_INSTANCE: Rc<RefCell<NoneDrawKind>> = NoneDrawKind::new();");
  } finally {
    fs.rmSync(mutationRoot, { recursive: true, force: true });
  }
  // Five haxe macro-compiler runs (one per target) measured at 113.7 s
  // total (baseline machine, quiet window); 300_000 keeps ≥2× margin. The
  // explicit timeout raises only the harness patience for those subprocesses,
  // never the asserted behavior.
}, 300_000);

test("sealed variant sample trees carry the ruled declaration and printed forms", () => {
  const read = (file: string): string => fs.readFileSync(path.join(root, file), "utf8");
  const ts = read("reference/ts/gen-tests/boring/SealedVariantOps.test.ts");
  const kotlin = read("reference/kotlin/gen-tests/boring/SealedVariantOps.kt");
  const dart = read("reference/dart/gen-tests/boring/sealed_variant_ops.dart");
  const rust = read("reference/rust/gen/tests/tests/sealed_variant_tests_support/boring/sealed_variant_ops.rs");

  expect(kotlin).toContain("sealed interface DrawKind");
  expect(kotlin).toContain("val instance: NoneDrawKind = NoneDrawKind()");
  expect(kotlin).toContain("data class StripeDrawKind(val strokeWidth: Double, val gapLength: Double) : DrawKind");
  expect(kotlin).toContain("data class DotDrawKind(val dotDiameter: Double, val gapLength: Double) : DrawKind");

  expect(ts).toContain("public static readonly instance: NoneDrawKind = new NoneDrawKind();");
  expect(ts).toContain('return "NoneDrawKind";');
  expect(ts).toContain("StripeDrawKind(strokeWidth=");
  expect(ts).toContain("DotDrawKind(dotDiameter=");

  withTargetTree("swift", "sealed-variants: sealed variant sample trees carry the ruled declaration and printed forms", () => {
    const swift = read("reference/swift/gen-tests/boring/SealedVariantOps.swift");
    expect(swift).toContain("static let instance: NoneDrawKind = NoneDrawKind()");
    // A Haxe String is Array<UInt16> on Swift (INTERFACE-REQUIREMENTS.md:235),
    // so the description literal renders as a UTF-16 unit array.
    expect(swift).toContain('return Array("NoneDrawKind".utf16)');
    // The record text is concatenated from UTF-16 parts on this target, so
    // the ruled text is asserted as its class-name and field-name parts.
    expect(swift).toContain('Array("StripeDrawKind(".utf16)');
    expect(swift).toContain('Array("strokeWidth=".utf16)');
    expect(swift).toContain('Array("DotDrawKind(".utf16)');
    expect(swift).toContain('Array("dotDiameter=".utf16)');
  });

  expect(dart).toContain("abstract class DrawKind");
  expect(dart).toContain("static final instance = NoneDrawKind();");
  expect(dart).toContain('return "NoneDrawKind";');
  expect(dart).toContain("StripeDrawKind(strokeWidth=");
  expect(dart).toContain("DotDrawKind(dotDiameter=");

  expect(rust).not.toContain("#[allow(non_upper_case_globals)]");
  expect(rust).toContain("pub static NONE_DRAW_KIND_INSTANCE: Rc<RefCell<NoneDrawKind>> = NoneDrawKind::new();");
  expect(rust).toContain("return UString::from_static(&[0x004E, 0x006F, 0x006E, 0x0065, 0x0044, 0x0072, 0x0061, 0x0077, 0x004B, 0x0069, 0x006E, 0x0064]).to_ustring();");
  expect(rust).toContain("UString::from_static(&[0x0053, 0x0074, 0x0072, 0x0069, 0x0070, 0x0065, 0x0044, 0x0072, 0x0061, 0x0077, 0x004B, 0x0069, 0x006E, 0x0064, 0x0028])");
  expect(rust).toContain("UString::from_static(&[0x0044, 0x006F, 0x0074, 0x0044, 0x0072, 0x0061, 0x0077, 0x004B, 0x0069, 0x006E, 0x0064, 0x0028])");
});
