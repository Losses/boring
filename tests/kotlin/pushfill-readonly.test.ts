import * as fs from "node:fs";
import * as path from "node:path";
import { compileWithBrbr } from "../support/brbr-compile";

/**
 * Kotlin pushFill returning std.ReadOnlyArray<T>.
 *
 * When a function returns ReadOnlyArray<T>, KotlinDecl enables decodeBoundary
 * so Array(n) { ... } fills can return via .asList(). A push fill emits
 * mutableListOf<T>(), which already implements List<T> and has no .asList()
 * method. Emitting .asList() on a MutableList fails kotlinc compilation.
 */

const root = path.resolve(import.meta.dir, "../..");
const scratch =
  Bun.env.BORING_PUSHFILL_READONLY_OUT ??
  path.join(root, "out", "kotlin-pushfill-readonly", `test-${crypto.randomUUID()}`);

type Observed = { code: number | null; stdout: string; stderr: string };

function observe(command: string[], cwd: string, label: string, out: string): Observed {
  const result = Bun.spawnSync(command, { cwd, stdout: "pipe", stderr: "pipe" });
  const stdout = result.stdout.toString();
  const stderr = result.stderr.toString();
  fs.writeFileSync(path.join(out, `${label}.argv`), `${cwd}\n${command.join(" ")}\n`);
  fs.writeFileSync(path.join(out, `${label}.status`), `${result.exitCode ?? -1}\n`);
  fs.writeFileSync(path.join(out, `${label}.stdout`), stdout);
  fs.writeFileSync(path.join(out, `${label}.stderr`), stderr);
  return { code: result.exitCode, stdout, stderr };
}

function diagnostics(stream: string, kind: "error" | "warning"): string[] {
  return stream.split("\n").filter((line) => line.includes(`: ${kind}:`));
}

test("Kotlin pushFill returning ReadOnlyArray omits .asList() and compiles cleanly", async () => {
  fs.mkdirSync(scratch, { recursive: true });
  const generated = path.join(scratch, "gen");

  const haxe = compileWithBrbr({
    sourceRoots: [
      path.join(root, "tests/fixtures/kotlin-pushfill-readonly"),
      path.join(root, "samples"),
    ],
    packages: ["pushfill"],
    target: "kotlin",
    outDir: generated,
    defines: [`kotlin-output=${generated}`, "runtime-import=boring.runtime", "runtime-emit=runtime"],
  });
  expect(haxe.exitCode, `brbr generation failed: ${haxe.stderr || haxe.stdout}`).toBe(0);

  const files = (await Array.fromAsync(new Bun.Glob("**/*.kt").scan({ cwd: generated }))).sort();
  expect(files.length).toBeGreaterThan(0);

  const source = fs.readFileSync(path.join(generated, "pushfill", "PushFillReadOnly.kt"), "utf8");
  expect(source).toMatch(/val out: MutableList<Int> = mutableListOf\(\)|mutableListOf<Int>\(\)/);
  expect(source).not.toContain("out.asList()");
  expect(source).not.toMatch(/mutableListOf[\s\S]*\.asList\(\)/);

  const kotlinc = observe(
    ["kotlinc", ...files.map((file) => path.join(generated, file)), "-d", path.join(scratch, "probe.jar")],
    root,
    "kotlinc",
    scratch,
  );
  expect(diagnostics(kotlinc.stderr, "error"), `kotlinc errors:\n${kotlinc.stderr}`).toEqual([]);
  expect(diagnostics(kotlinc.stderr, "warning"), `kotlinc warnings:\n${kotlinc.stderr}`).toEqual([]);
  expect(kotlinc.code, `kotlinc failed: ${kotlinc.stderr}`).toBe(0);
}, 60_000);
