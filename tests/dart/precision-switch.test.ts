import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { compileWithBrbr } from "../support/brbr-compile";

/**
 * Feature spec 23: the Dart target rejects float-precision=f32 at
 * plugin registration. Dart has one storage width for reals (double)
 * with no binary32 alias in the language, so the f32 configuration has no
 * faithful lowering; the rejection must fire before any type rendering,
 * so a compile with the define fails and names the reason.
 */
describe("float precision switch on the Dart target", () => {
  test("float-precision=f32 aborts the Dart compile with the startup error", () => {
    const repoRoot = path.resolve(__dirname, "../..");
    const outRoot = path.join(repoRoot, "out/dart-precision-switch");
    const outDir = path.join(outRoot, "gen/dart");
    fs.rmSync(outRoot, { recursive: true, force: true });

    const result = compileWithBrbr({
      sourceRoots: [path.join(repoRoot, "samples"), path.join(repoRoot, "samples/haxe")],
      packages: ["boring"],
      target: "dart",
      outDir,
      defines: [
        "dart-test-runner=native",
        "runtime-import=@boring/runtime",
        "runtime-emit=.",
        "float-precision=f32",
      ],
    });

    const combined = `${result.stdout}\n${result.stderr}`;
    expect(result.exitCode).not.toBe(0);
    expect(combined).toContain("Dart target does not support -D float-precision=f32; use f64 (double)");
  }, 60_000);
});
