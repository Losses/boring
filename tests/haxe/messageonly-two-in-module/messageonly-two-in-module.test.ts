import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";

/**
 * Legacy pre-V04/V20 fixture: two message-only exceptions in one Haxe module.
 *
 * Boring now forbids `throw` (V04 BannedThrow) and `try/catch` (V20
 * BannedTryCatch) in user code in favor of `std.Result<T, E>`.
 */

const root = path.resolve(import.meta.dir, "../../..");
const hxml = "tests/haxe/messageonly-two-in-module/gen/rust.hxml";

function makeScratch(tag: string): string {
  const dir = path.join(root, "out", "messageonly-two-in-module", tag + "-" + randomUUID());
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

function runCompile(out: string): { exitCode: number | null; diagnostics: string } {
  const run = Bun.spawnSync(["haxe", hxml, "-D", "rust-output=" + out], {
    cwd: root,
    stdout: "pipe",
    stderr: "pipe",
  });
  return {
    exitCode: run.exitCode,
    diagnostics: run.stderr.toString() + run.stdout.toString(),
  };
}

test("legacy try/catch and throw fixture is rejected by V20 and V04", () => {
  const out = makeScratch("reject");
  const result = runCompile(out);
  expect(result.exitCode).not.toBe(0);
  expect(result.diagnostics).toContain("V20 BannedTryCatch");
  expect(result.diagnostics).toContain("V04 BannedThrow");
}, 180_000);
