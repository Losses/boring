import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { compileWithBrbr } from "../support/brbr-compile";

/**
 * Feature spec 23: the TypeScript target rejects float-precision=f32 at
 * plugin registration. number is binary64 with no binary32 alias in the
 * language, so the f32 configuration has no faithful lowering; the rejection must
 * fire before any type rendering, so a compile with the define fails and
 * names the reason.
 */
describe("float precision switch on the TypeScript target", () => {
  test("float-precision=f32 aborts the TS compile with the startup error", async () => {
    const repoRoot = path.resolve(__dirname, "../..");
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "ts-precision-switch-"));
    try {
      const result = compileWithBrbr({
        sourceRoots: [path.join(repoRoot, "samples")],
        target: "ts",
        outDir: path.join(dir, "out"),
        defines: ["float-precision=f32"],
      });

      const output = result.stdout + result.stderr;
      expect(result.exitCode).not.toBe(0);
      expect(output).toContain("float-precision=f32 is not available on the TypeScript target");
      expect(output).toContain("number is binary64");
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
    // One full haxe macro-compiler run measured at 27.0 s (baseline machine,
    // quiet window); 60_000 keeps ≥2× margin. The explicit timeout raises
    // only the harness patience for that subprocess, never the asserted
    // behavior.
  }, 60_000);
});
