import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { compileWithBrbr } from "../support/brbr-compile";
import { installTargetTreeReport, withTargetTree } from "../support/target-trees";

installTargetTreeReport(import.meta.path);

const root = path.resolve(import.meta.dir, "../..");

function read(relative: string): string {
  return fs.readFileSync(path.join(root, relative), "utf8");
}

test("deferred locals retain each target's sanctioned declaration form", () => {
  expect(read("reference/ts/gen-tests/boring/DeferredLocalsOps.test.ts")).toContain("let tier: number;");
  expect(read("reference/kotlin/gen-tests/boring/DeferredLocalsOps.kt")).toContain("var tier: Int");
  withTargetTree("swift", "deferred-locals: deferred locals retain each target's sanctioned declaration form", () => {
    expect(read("reference/swift/gen-tests/boring/DeferredLocalsOps.swift")).toContain("var tier: Int32");
  });
  expect(read("reference/dart/gen-tests/boring/deferred_locals_ops.dart")).toContain("int tier;");
  expect(read("reference/rust/gen/tests/tests/deferred_locals_tests_support/boring/deferred_locals_ops.rs")).toContain("let tier: u32;");
});

test("a missing deferred assignment is rejected by the Kotlin tree build", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "boring-deferred-locals-mutation-"));
  try {
    const sourceRoot = path.join(dir, "samples");
    const sourceFile = path.join(sourceRoot, "boring/InvalidDeferredLocals.hx");
    const output = path.join(dir, "kotlin");
    fs.mkdirSync(path.dirname(sourceFile), { recursive: true });
    fs.writeFileSync(sourceFile, [
      "package boring;",
      "class InvalidDeferredLocals {",
      "  public static function tierOf(value:Int):Int {",
      "    var tier:Int;",
      "    if (value > 2) tier = 2; else tier = value;",
      "    return tier;",

      "  }",
      "}",
      "",
    ].join("\n"));
    const generated = compileWithBrbr({
      sourceRoots: [sourceRoot],
      packages: ["boring"],
      target: "kotlin",
      outDir: output,
      defines: ["runtime-import=boring.runtime"],
    });
    expect({
      ok: generated.ok,
      exitCode: generated.exitCode,
      output: generated.stdout + generated.stderr,
    }).toMatchObject({ ok: true, exitCode: 0 });

    const kotlinFile = path.join(output, "boring/InvalidDeferredLocals.kt");
    fs.writeFileSync(kotlinFile, fs.readFileSync(kotlinFile, "utf8").replace("tier = value", "/* deleted assignment */"));
    const kotlin = Bun.spawn(["kotlinc", kotlinFile, "-d", path.join(dir, "invalid.jar")], {
      cwd: root, stdout: "pipe", stderr: "pipe",
    });
    const [code, stdout, stderr] = await Promise.all([
      kotlin.exited, new Response(kotlin.stdout).text(), new Response(kotlin.stderr).text(),
    ]);
    expect(code).not.toBe(0);
    expect(stdout + stderr).toMatch(/(must be initialized|variable 'tier' must be initialized)/i);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
  // One full haxe macro-compiler run (kotlin target) plus one kotlinc typecheck
  // measured at 24.7 s total (baseline machine, quiet window); 60_000 keeps
  // ≥2× margin. The explicit timeout raises only the harness patience for
  // those subprocesses, never the asserted behavior.
}, 60_000);
