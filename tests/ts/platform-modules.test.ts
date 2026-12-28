import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";

/**
 * Lowered shape of the platform modules (docs/specs/stdlib/17).
 *
 * The brbr TS target delegates std.Fs, std.Env, and std.Process.args to
 * runtime.ts helpers so the calling module gains no top-level `node:` import
 * and keeps host probes, error normalization, and browser fallbacks in one place.
 */

const genDir = path.resolve(__dirname, "../../reference/ts/gen");
const genTestsDir = path.resolve(__dirname, "../../reference/ts/gen-tests");

function readGeneratedTest(relative: string): string {
  const primary = path.join(genTestsDir, relative);
  return fs.readFileSync(fs.existsSync(primary) ? primary : path.join(genDir, relative), "utf8");
}

describe("std.Fs lowering", () => {
  test("node:fs loads lazily through the runtime module with no top-level node: import", () => {
    const source = readGeneratedTest("boring/PlatformOps.ts");
    expect(source).toContain('import { Env, Fs, boringArgs } from "../../gen/runtime.ts";');
    expect(source).not.toMatch(/^import .* from "node:/m);
    expect(source).not.toMatch(/from "node:fs"/);
    const runtime = readGeneratedTest("runtime.ts");
    expect(runtime).toContain("export const Fs = {");
  });

  test("a host without the module probe raises Unavailable via runtime.ts", () => {
    const source = readGeneratedTest("boring/PlatformOps.ts");
    expect(source).toContain("Fs.readText(path)");
    const runtime = readGeneratedTest("runtime.ts");
    expect(runtime).toContain("export const Fs = {");
    expect(runtime).toContain('throw new Error("node:fs is not available in this runtime")');
  });

  test("a host failure maps to the normalized FsError kind in runtime.ts", () => {
    const runtime = readGeneratedTest("runtime.ts");
    expect(runtime).toContain('code === "ENOENT" ? "NotFound"');
    expect(runtime).toContain('code === "ENOTDIR" ? "NotDirectory"');
    expect(runtime).toContain('"PermissionDenied"');
    expect(runtime).toContain('code === "EISDIR" ? "IsDirectory"');
  });

  test("isDirectory answers false for every stat failure and never raises", () => {
    const source = readGeneratedTest("boring/PlatformOps.ts");
    expect(source).toContain("return Fs.isDirectory(path);");
    const runtime = readGeneratedTest("runtime.ts");
    expect(runtime).toContain("isDirectory(path: string): boolean {");
    expect(runtime).toContain("return _getNodeFs().statSync(path).isDirectory();");
  });

  test("isDirectory reports a missing path as false instead of letting the host error escape", () => {
    const source = readGeneratedTest("boring/PlatformOps.ts");
    expect(source).toContain("return Fs.isDirectory(path);");
    const runtime = readGeneratedTest("runtime.ts");
    expect(runtime).toContain("return _getNodeFs().statSync(path).isDirectory();");
    expect(runtime).toContain("catch {");
    expect(runtime).toContain("return false;");
  });
});

describe("std.Env lowering", () => {
  test("a browser host maps to localStorage with a null missing key", () => {
    const source = readGeneratedTest("boring/PlatformOps.ts");
    expect(source).toContain("Env.get(key)");
    const runtime = readGeneratedTest("runtime.ts");
    expect(runtime).toContain('typeof localStorage !== "undefined"');
    expect(runtime).toContain("localStorage.getItem(key) ?? null");
  });

  test("a node host maps to process.env behind a presence probe", () => {
    const source = readGeneratedTest("boring/PlatformOps.ts");
    expect(source).toContain("Env.get(key)");
    const runtime = readGeneratedTest("runtime.ts");
    expect(runtime).toContain("g.process.env[key]");
  });
});

describe("std.Process.args lowering", () => {
  test("reads process.argv.slice(2) lazily behind a presence probe", () => {
    const source = readGeneratedTest("boring/PlatformOps.ts");
    expect(source).toContain("boringArgs()");
    const runtime = readGeneratedTest("runtime.ts");
    expect(runtime).toContain("export function boringArgs(): string[] {");
    expect(runtime).toContain(".slice(2)");
  });
});
