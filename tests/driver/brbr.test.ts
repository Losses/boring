import { afterEach, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdtempSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const entry = resolve("out/driver/driver.js");
const repoRoot = resolve(".");
const dirs: string[] = [];

type Fixture = { dir: string; file: string };
type RunResult = { code: number; output: string };

afterEach(() => {
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

function fixture(config: Record<string, unknown>): Fixture {
  const dir = mkdtempSync(join(tmpdir(), "boring-driver-brbr-"));
  dirs.push(dir);
  const file = join(dir, "boring.json");
  const bundles = (config.bundles as Array<{ id: string }> | undefined) ?? [
    { id: "reference", target: "ts", sourceSet: "demo" },
  ];
  writeFileSync(
    file,
    JSON.stringify({
      outRoot: "out",
      resultsDir: "results",
      baseline: bundles[0].id,
      sourceRoots: ["src"],
      sourceSets: {
        demo: { packages: ["demo"] },
      },
      bundles,
      ...config,
    }),
  );
  return { dir, file };
}

function run(file: string, args: string[], env: Record<string, string | undefined> = {}): RunResult {
  const merged: Record<string, string> = {};
  for (const [k, v] of Object.entries(process.env)) {
    if (v !== undefined) merged[k] = v;
  }
  for (const [k, v] of Object.entries(env)) {
    if (v === undefined) delete merged[k];
    else merged[k] = v;
  }
  const result = Bun.spawnSync([process.execPath, entry, ...args, "--project", file], {
    cwd: repoRoot,
    env: merged,
    stdout: "pipe",
    stderr: "pipe",
  });
  return { code: result.exitCode, output: result.stdout.toString() + result.stderr.toString() };
}

function writeMockTool(dir: string, name: string, logPath: string, extraBody = ""): string {
  const binDir = join(dir, "bin");
  mkdirSync(binDir, { recursive: true });
  const scriptPath = join(binDir, name);
  const script = `#!/usr/bin/env bun
import { appendFileSync } from "node:fs";
appendFileSync(${JSON.stringify(logPath)}, JSON.stringify(process.argv.slice(2)) + "\\n");
${extraBody}
`;
  writeFileSync(scriptPath, script);
  chmodSync(scriptPath, 0o755);
  return scriptPath;
}

function readArgLines(logPath: string): string[][] {
  if (!existsSync(logPath)) return [];
  return readFileSync(logPath, "utf8")
    .trim()
    .split("\n")
    .filter((line) => line.length > 0)
    .map((line) => JSON.parse(line) as string[]);
}

const brbrTargets = [
  { target: "ts", defaultDefine: "ts-test-runner=bun", hasTestOutput: true },
  { target: "dart", defaultDefine: "dart-test-runner=native", hasTestOutput: true },
  { target: "kotlin", defaultDefine: null, hasTestOutput: true },
  { target: "swift", defaultDefine: "swift-test-runner=native", hasTestOutput: true },
  { target: "rust", defaultDefine: null, hasTestOutput: false },
] as const;

for (const { target, defaultDefine, hasTestOutput } of brbrTargets) {
  test(`BORING_BACKEND=brbr passes exact two-stage args for ${target}`, () => {
    const { dir, file } = fixture({
      bundles: [{ id: target, target, sourceSet: "demo" }],
    });
    const typerLog = join(dir, "typer.log");
    const brbrLog = join(dir, "brbr.log");
    const typerBin = writeMockTool(dir, "mock-typer", typerLog);
    const brbrBin = writeMockTool(dir, "mock-brbr", brbrLog);

    const result = run(file, ["gen", target], {
      BORING_BACKEND: "brbr",
      BORING_TYPER_BIN: typerBin,
      BORING_BRBR_BIN: brbrBin,
    });
    expect(result.code, result.output).toBe(0);

    const birPath = join(dir, "out", target, `${target}.bir.jsonl`);
    const genDir = join(dir, "out", target, "gen");
    const genTestsDir = join(dir, "out", target, "gen-tests");
    const modulesFile = join(dir, "out", target, "modules.txt");

    const expectedTyperArgs = ["--cp", "src", "--packages", "demo"];
    if (defaultDefine !== null) expectedTyperArgs.push("-D", defaultDefine);
    expectedTyperArgs.push("-D", `${target}-output=${genDir}`);
    expectedTyperArgs.push("--emit-bir-jsonl", birPath);

    const expectedBrbrArgs = ["--bir", birPath, "--target", target, "--out-dir", genDir, "--source-root", "src"];
    if (defaultDefine !== null) expectedBrbrArgs.push("-D", defaultDefine);
    expectedBrbrArgs.push("-D", `${target}-output=${genDir}`);
    if (hasTestOutput) expectedBrbrArgs.push("-D", `${target}-test-output=${genTestsDir}`);
    expectedBrbrArgs.push("-D", `package-modules-file=${modulesFile}`);

    expect(readArgLines(typerLog)).toEqual([expectedTyperArgs]);
    expect(readArgLines(brbrLog)).toEqual([expectedBrbrArgs]);
  });
}

test("BORING_BACKEND=brbr forwards precision f32 to typer and brbr", () => {
  const { dir, file } = fixture({
    bundles: [{ id: "ts-f32", target: "ts", sourceSet: "demo", precision: "f32" }],
  });
  const typerLog = join(dir, "typer.log");
  const brbrLog = join(dir, "brbr.log");
  const typerBin = writeMockTool(dir, "mock-typer", typerLog);
  const brbrBin = writeMockTool(dir, "mock-brbr", brbrLog);

  const result = run(file, ["gen", "ts-f32"], {
    BORING_BACKEND: "brbr",
    BORING_TYPER_BIN: typerBin,
    BORING_BRBR_BIN: brbrBin,
  });
  expect(result.code, result.output).toBe(0);

  const birPath = join(dir, "out", "ts-f32", "ts-f32.bir.jsonl");
  const genDir = join(dir, "out", "ts-f32", "gen");
  const genTestsDir = join(dir, "out", "ts-f32", "gen-tests");
  const modulesFile = join(dir, "out", "ts-f32", "modules.txt");

  expect(readArgLines(typerLog)).toEqual([
    ["--cp", "src", "--packages", "demo", "-D", "ts-test-runner=bun", "-D", `ts-output=${genDir}`, "-D", "float-precision=f32", "--emit-bir-jsonl", birPath],
  ]);
  expect(readArgLines(brbrLog)).toEqual([
    ["--bir", birPath, "--target", "ts", "--out-dir", genDir, "--source-root", "src", "-D", "ts-test-runner=bun", "-D", `ts-output=${genDir}`, "-D", `ts-test-output=${genTestsDir}`, "-D", "float-precision=f32", "-D", `package-modules-file=${modulesFile}`],
  ]);
});

test("unset BORING_BACKEND defaults to brbr two-stage pipeline", () => {
  const { dir, file } = fixture({
    bundles: [{ id: "ts", target: "ts", sourceSet: "demo" }],
  });
  const typerLog = join(dir, "typer.log");
  const brbrLog = join(dir, "brbr.log");
  const typerBin = writeMockTool(dir, "mock-typer", typerLog);
  const brbrBin = writeMockTool(dir, "mock-brbr", brbrLog);

  const result = run(file, ["gen", "ts"], {
    BORING_BACKEND: undefined,
    BORING_TYPER_BIN: typerBin,
    BORING_BRBR_BIN: brbrBin,
  });
  expect(result.code, result.output).toBe(0);

  const birPath = join(dir, "out", "ts", "ts.bir.jsonl");
  const genDir = join(dir, "out", "ts", "gen");
  const genTestsDir = join(dir, "out", "ts", "gen-tests");
  const modulesFile = join(dir, "out", "ts", "modules.txt");
  expect(readArgLines(typerLog)).toEqual([
    ["--cp", "src", "--packages", "demo", "-D", "ts-test-runner=bun", "-D", `ts-output=${genDir}`, "--emit-bir-jsonl", birPath],
  ]);
  expect(readArgLines(brbrLog)).toEqual([
    ["--bir", birPath, "--target", "ts", "--out-dir", genDir, "--source-root", "src", "-D", "ts-test-runner=bun", "-D", `ts-output=${genDir}`, "-D", `ts-test-output=${genTestsDir}`, "-D", `package-modules-file=${modulesFile}`],
  ]);
});

test("BORING_BACKEND=legacy fails fast because packages/compiler is retired", () => {
  const { dir, file } = fixture({});
  const result = run(file, ["gen", "reference"], { BORING_BACKEND: "legacy" });
  expect(result.code).toBe(1);
  expect(result.output).toContain('BORING_BACKEND="legacy" is no longer supported');
  expect(result.output).toContain("packages/compiler has been retired");
  expect(existsSync(join(dir, "out", "reference", "gen"))).toBe(false);
});

test("unknown BORING_BACKEND fails fast without falling back", () => {
  const { dir, file } = fixture({});
  const result = run(file, ["gen", "reference"], { BORING_BACKEND: "brbr-typo" });
  expect(result.code).toBe(1);
  expect(result.output).toContain('unknown BORING_BACKEND "brbr-typo"');
  expect(existsSync(join(dir, "out", "reference", "gen"))).toBe(false);
});

test("BORING_BACKEND=brbr removes stale .bir.jsonl before running typer", () => {
  const { dir, file } = fixture({});
  const bundleDir = join(dir, "out", "reference");
  mkdirSync(bundleDir, { recursive: true });
  const birPath = join(bundleDir, "reference.bir.jsonl");
  writeFileSync(birPath, '{"stale":true}\n');

  const typerLog = join(dir, "typer.log");
  const brbrLog = join(dir, "brbr.log");
  const seenExisted = join(dir, "bir-existed.txt");
  const typerBin = writeMockTool(
    dir,
    "mock-typer",
    typerLog,
    `import { existsSync, writeFileSync } from "node:fs";
writeFileSync(${JSON.stringify(seenExisted)}, String(existsSync(${JSON.stringify(birPath)})));`,
  );
  const brbrBin = writeMockTool(dir, "mock-brbr", brbrLog);

  const result = run(file, ["gen", "reference"], {
    BORING_BACKEND: "brbr",
    BORING_TYPER_BIN: typerBin,
    BORING_BRBR_BIN: brbrBin,
  });
  expect(result.code, result.output).toBe(0);
  expect(readFileSync(seenExisted, "utf8")).toBe("false");
});

test("explicit missing BORING_TYPER_BIN path fails with variable name and path", () => {
  const { dir, file } = fixture({});
  const missingTyper = join(dir, "missing", "boring-typer");
  const brbrBin = writeMockTool(dir, "mock-brbr", join(dir, "brbr.log"));
  const result = run(file, ["gen", "reference"], {
    BORING_BACKEND: "brbr",
    BORING_TYPER_BIN: missingTyper,
    BORING_BRBR_BIN: brbrBin,
  });
  expect(result.code).toBe(1);
  expect(result.output).toContain("BORING_TYPER_BIN");
  expect(result.output).toContain(missingTyper);
});

test("explicit missing BORING_BRBR_BIN path fails with variable name and path", () => {
  const { dir, file } = fixture({});
  const typerBin = writeMockTool(dir, "mock-typer", join(dir, "typer.log"));
  const missingBrbr = join(dir, "missing", "brbr");
  const result = run(file, ["gen", "reference"], {
    BORING_BACKEND: "brbr",
    BORING_TYPER_BIN: typerBin,
    BORING_BRBR_BIN: missingBrbr,
  });
  expect(result.code).toBe(1);
  expect(result.output).toContain("BORING_BRBR_BIN");
  expect(result.output).toContain(missingBrbr);
});

test("typer non-zero exit stops pipeline before brbr runs", () => {
  const { dir, file } = fixture({});
  const typerLog = join(dir, "typer.log");
  const brbrLog = join(dir, "brbr.log");
  const typerBin = writeMockTool(dir, "mock-typer", typerLog, 'process.exit(7);');
  const brbrBin = writeMockTool(dir, "mock-brbr", brbrLog);

  const result = run(file, ["gen", "reference"], {
    BORING_BACKEND: "brbr",
    BORING_TYPER_BIN: typerBin,
    BORING_BRBR_BIN: brbrBin,
  });
  expect(result.code).toBe(1);
  expect(result.output).toContain('step "typer" failed with exit code 7');
  expect(readArgLines(brbrLog)).toEqual([]);
});

test("brbr non-zero exit fails the gen run", () => {
  const { dir, file } = fixture({});
  const typerLog = join(dir, "typer.log");
  const brbrLog = join(dir, "brbr.log");
  const typerBin = writeMockTool(dir, "mock-typer", typerLog);
  const brbrBin = writeMockTool(dir, "mock-brbr", brbrLog, 'process.exit(9);');

  const result = run(file, ["gen", "reference"], {
    BORING_BACKEND: "brbr",
    BORING_TYPER_BIN: typerBin,
    BORING_BRBR_BIN: brbrBin,
  });
  expect(result.code).toBe(1);
  expect(result.output).toContain('step "brbr" failed with exit code 9');
});

test("BORING_BACKEND=brbr real end-to-end gen emits non-empty TypeScript", () => {
  const { dir, file } = fixture({
    sourceRoots: ["src"],
    sourceSets: {
      demo: { packages: ["demo"] },
    },
    bundles: [{ id: "e2e-ts", target: "ts", sourceSet: "demo" }],
  });

  const demoDir = join(dir, "src", "demo");
  mkdirSync(demoDir, { recursive: true });
  writeFileSync(
    join(demoDir, "MathUtil.hx"),
    `package demo;
class MathUtil {
  public static function add(a:Int, b:Int):Int {
    return a + b;
  }
}
`,
  );

  const typerJs = join(dir, "typer.js");
  const brbrJs = join(dir, "brbr.js");

  const buildTyper = Bun.spawnSync(
    [
      "haxe",
      "-cp", join(repoRoot, "packages/typer/src"),
      "-cp", join(repoRoot, "packages/bir/src"),
      "-cp", join(repoRoot, "samples"),
      "-main", "typer.Main",
      "-js", typerJs,
    ],
    { cwd: repoRoot, stdout: "pipe", stderr: "pipe" },
  );
  expect(buildTyper.exitCode, buildTyper.stdout.toString() + buildTyper.stderr.toString()).toBe(0);

  const buildBrbr = Bun.spawnSync(
    [
      "haxe",
      "-cp", join(repoRoot, "packages/brbr/src"),
      "-cp", join(repoRoot, "packages/bir/src"),
      "-main", "brbr.BrbrCli",
      "-js", brbrJs,
    ],
    { cwd: repoRoot, stdout: "pipe", stderr: "pipe" },
  );
  expect(buildBrbr.exitCode, buildBrbr.stdout.toString() + buildBrbr.stderr.toString()).toBe(0);

  const binDir = join(dir, "bin");
  mkdirSync(binDir, { recursive: true });
  const typerRunner = join(dir, "run-typer.ts");
  writeFileSync(
    typerRunner,
    `import * as fs from "node:fs";
import * as path from "node:path";

const cliArgs = process.argv.slice(2);
(process as { args?: () => string[] }).args = () => cliArgs;

class HashMapShim {
  private map = new Map<unknown, unknown>();
  get(k: unknown) { return this.map.has(k) ? this.map.get(k) : null; }
  set(k: unknown, v: unknown) { this.map.set(k, v); }
  exists(k: unknown) { return this.map.has(k); }
  remove(k: unknown) { return this.map.delete(k); }
  keys() { return Array.from(this.map.keys()); }
  iterator() { return Array.from(this.map.values())[Symbol.iterator](); }
  clear() { this.map.clear(); }
  get length() { return this.map.size; }
}

class StringBufShim {
  private parts: string[] = [];
  add(x: unknown) { this.parts.push(String(x)); }
  addChar(c: number) { this.parts.push(c >= 0 && c <= 0x10ffff ? String.fromCodePoint(c) : String.fromCharCode(c)); }
  addSub(s: string, pos: number, len?: number) {
    this.parts.push(len === undefined ? s.substr(pos) : s.substr(pos, len));
  }
  toString() { return this.parts.join(""); }
  get length() { return this.toString().length; }
  get_length() { return this.toString().length; }
}

(globalThis as Record<string, unknown>).std = {
  HashMap: HashMapShim,
  StringBuf: StringBufShim,
  Console: { log: (...a: unknown[]) => console.log(...a) },
  Fs: {
    exists: (p: string) => fs.existsSync(p),
    isDirectory: (p: string) => fs.statSync(p).isDirectory(),
    readDir: (p: string) => {
      try { return { _hx_index: 0, value: fs.readdirSync(p), __enum__: "std.Result" }; }
      catch (e: unknown) { return { _hx_index: 1, error: String(e), __enum__: "std.Result" }; }
    },
    readText: (p: string) => {
      try { return { _hx_index: 0, value: fs.readFileSync(p, "utf8"), __enum__: "std.Result" }; }
      catch (e: unknown) { return { _hx_index: 1, error: String(e), __enum__: "std.Result" }; }
    },
    writeText: (p: string, data: string) => fs.writeFileSync(p, data, "utf8"),
    appendText: (p: string, data: string) => fs.appendFileSync(p, data, "utf8"),
    makeDirs: (p: string) => fs.mkdirSync(p, { recursive: true }),
    deleteFile: (p: string) => fs.unlinkSync(p),
    deleteTree: (p: string) => fs.rmSync(p, { recursive: true, force: true }),
    rename: (a: string, b: string) => fs.renameSync(a, b),
  },
  Path: {
    join: (a: string, b: string) => path.join(a, b),
    normalize: (p: string) => path.normalize(p),
    dirname: (p: string) => path.dirname(p),
    basename: (p: string) => path.basename(p),
    extname: (p: string) => path.extname(p),
    isAbsolute: (p: string) => path.isAbsolute(p),
  },
  Process: {
    args: () => cliArgs,
    exit: (code: number) => process.exit(code),
  },
};

await import(${JSON.stringify(typerJs)});
`,
  );
  const typerWrap = join(binDir, "boring-typer");
  const brbrWrap = join(binDir, "brbr");
  writeFileSync(typerWrap, `#!/bin/sh\nexec ${JSON.stringify(process.execPath)} ${JSON.stringify(typerRunner)} "$@"\n`);
  writeFileSync(brbrWrap, `#!/bin/sh\nexec ${JSON.stringify(process.execPath)} ${JSON.stringify(brbrJs)} "$@"\n`);
  chmodSync(typerWrap, 0o755);
  chmodSync(brbrWrap, 0o755);

  const result = run(file, ["gen", "e2e-ts"], {
    BORING_BACKEND: "brbr",
    BORING_TYPER_BIN: typerWrap,
    BORING_BRBR_BIN: brbrWrap,
  });
  expect(result.code, result.output).toBe(0);

  const birPath = join(dir, "out", "e2e-ts", "e2e-ts.bir.jsonl");
  expect(existsSync(birPath)).toBe(true);
  expect(readFileSync(birPath, "utf8").trim().length).toBeGreaterThan(0);

  const genDir = join(dir, "out", "e2e-ts", "gen");
  const emittedFiles = readdirSync(genDir, { recursive: true }).map(String).filter((f) => f.endsWith(".ts"));
  expect(emittedFiles.length).toBeGreaterThan(0);
  const firstTs = readFileSync(join(genDir, emittedFiles[0]), "utf8");
  expect(firstTs.trim().length).toBeGreaterThan(0);
}, 60000);
