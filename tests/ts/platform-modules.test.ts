import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";

/**
 * Lowered shape of the platform modules (docs/specs/stdlib/17).
 *
 * The platform modules of stdlib/17 lower their statics inline at the
 * call site, so the host access sits inside the lowered body and the
 * calling file gains no top-level `node:` import. When no host loader
 * exists (a browser) the call raises the fixed unavailability message.
 * The browser arm cannot run in this suite, so these tests pin the
 * lowered branch shape by textual assertion on the generated tree.
 */

const genTestsDir = path.resolve(__dirname, "../../reference/ts/gen-tests");

function readGeneratedTest(relative: string): string {
  return fs.readFileSync(path.join(genTestsDir, relative), "utf8");
}

describe("std.Fs lowering", () => {
  test("node:fs loads lazily through the host module probe inside each call body", () => {
    const source = readGeneratedTest("boring/PlatformOps.test.ts");
    expect(source).toContain('probe("node:fs")');
    expect(source).toContain('globalThis as Record<string, unknown>');
    expect(source).toContain(".getBuiltinModule");
    // The loader probe and the fs access share one body per call; no
    // top-level node: import specifier appears.
    expect(source).not.toMatch(/^import .* from "node:/m);
    expect(source).not.toMatch(/from "node:fs"/);
  });

  test("a host without the module probe raises _BoringErr(Unavailable)", () => {
    const source = readGeneratedTest("boring/PlatformOps.test.ts");
    expect(source).toContain(
      'throw new _BoringErr({ kind: "Unavailable", operation: "readText", path: p }, "std/Fs.hx:0")',
    );
  });

  test("a host failure maps to the normalized FsError kind", () => {
    const source = readGeneratedTest("boring/PlatformOps.test.ts");
    expect(source).toContain('if (code === "ENOENT") { throw new _BoringErr({ kind: "NotFound"');
    expect(source).toContain('if (code === "ENOTDIR") { throw new _BoringErr({ kind: "NotDirectory"');
    expect(source).toContain('if (code === "EACCES" || code === "EPERM")');
    expect(source).toContain('kind: "PermissionDenied"');
    expect(source).toContain('if (code === "EISDIR") { throw new _BoringErr({ kind: "IsDirectory"');
  });

  test("isDirectory answers false for every stat failure and never raises", () => {
    const source = readGeneratedTest("boring/PlatformOps.test.ts");
    expect(source).toContain("try { return fs.statSync(p).isDirectory(); } catch { return false; }");
  });

  test("isDirectory reports a missing path as false instead of letting the host error escape", () => {
    const source = readGeneratedTest("boring/PlatformOps.test.ts");
    // The ruling (2026-10-05): a missing path is not a directory, so the
    // predicate returns false; the guard covers only the stat call, and
    // the unavailability throw above still escapes a host without node:fs.
    expect(source).toContain("try { return fs.statSync(p).isDirectory(); } catch { return false; }");
  });
});

describe("std.Env lowering", () => {
  test("a browser host maps to localStorage with a null missing key", () => {
    const source = readGeneratedTest("boring/PlatformOps.test.ts");
    expect(source).toContain('typeof localStorage !== "undefined"');
    expect(source).toContain("localStorage.getItem(k)");
    // The absent key reads as null (the direct Null<String> match).
    expect(source).toContain("?? null");
  });

  test("a node host maps to process.env behind a presence probe", () => {
    const source = readGeneratedTest("boring/PlatformOps.test.ts");
    expect(source).toContain('typeof process !== "undefined"');
    expect(source).toContain("process.env[k]");
  });
});

describe("std.Process.args lowering", () => {
  test("reads process.argv.slice(2) lazily behind a presence probe", () => {
    const source = readGeneratedTest("boring/PlatformOps.test.ts");
    expect(source).toContain("process.argv");
    expect(source).toContain(".slice(2)");
  });
});
