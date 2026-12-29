import { afterEach, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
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
  const dir = mkdtempSync(join(tmpdir(), "boring-driver-plan-"));
  dirs.push(dir);
  const file = join(dir, "boring.json");
  const bundles = (config.bundles as Array<{ id: string }> | undefined) ?? [
    { id: "demo", target: "ts", sourceSet: "demo" },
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

function writeMockTool(dir: string, name: string, logPath: string): string {
  const binDir = join(dir, "bin");
  mkdirSync(binDir, { recursive: true });
  const scriptPath = join(binDir, name);
  const script = `#!/usr/bin/env bun
import { appendFileSync } from "node:fs";
appendFileSync(${JSON.stringify(logPath)}, JSON.stringify(process.argv.slice(2)) + "\\n");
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

function collectDefines(args: string[]): string[] {
  const out: string[] = [];
  for (let i = 0; i < args.length; i++) {
    if (args[i] === "-D" && i + 1 < args.length) {
      out.push(args[i + 1]);
      i++;
    }
  }
  return out;
}

test("forwards structured defaults and bundle defines to typer and brbr with bundle overriding defaults and no duplicates", () => {
  const { dir, file } = fixture({
    defaults: {
      defines: {
        shared_flag: true,
        mode: "default",
        "ts-test-runner": "project-runner",
        extra: "1",
      },
    },
    bundles: [
      {
        id: "ts-app",
        target: "ts",
        sourceSet: "demo",
        precision: "f32",
        defines: {
          bundle_flag: true,
          mode: "bundle",
          "float-precision": "f64",
          "ts-test-runner": "custom-bun",
        },
      },
    ],
  });
  const typerLog = join(dir, "typer.log");
  const brbrLog = join(dir, "brbr.log");
  const typerBin = writeMockTool(dir, "mock-typer", typerLog);
  const brbrBin = writeMockTool(dir, "mock-brbr", brbrLog);

  const result = run(file, ["gen", "ts-app"], {
    BORING_TYPER_BIN: typerBin,
    BORING_BRBR_BIN: brbrBin,
  });
  expect(result.code, result.output).toBe(0);

  const genDir = join(dir, "out", "ts-app", "gen");
  const typerDefines = collectDefines(readArgLines(typerLog)[0]);
  expect(typerDefines).toEqual([
    "ts-test-runner=custom-bun",
    "bundle_flag",
    "extra=1",
    "float-precision=f32",
    "mode=bundle",
    "shared_flag",
    `ts-output=${genDir}`,
  ]);

  const genTests = join(dir, "out", "ts-app", "gen-tests");
  const modulesFile = join(dir, "out", "ts-app", "modules.txt");
  const brbrDefines = collectDefines(readArgLines(brbrLog)[0]);
  expect(brbrDefines).toEqual([
    "ts-test-runner=custom-bun",
    "bundle_flag",
    "extra=1",
    "float-precision=f32",
    "mode=bundle",
    "shared_flag",
    `ts-output=${genDir}`,
    `ts-test-output=${genTests}`,
    `package-modules-file=${modulesFile}`,
  ]);
});

for (const target of ["kotlin", "swift", "dart", "ts"] as const) {
  test(`forwards ${target}-test-output for testable ${target} bundle and respects explicit override`, () => {
    const { dir, file } = fixture({
      bundles: [
        { id: `${target}-default`, target, sourceSet: "demo" },
        { id: `${target}-notest`, target, sourceSet: "demo", test: false },
        { id: `${target}-override`, target, sourceSet: "demo", defines: { [`${target}-test-output`]: "/custom/tests" } },
      ],
    });
    const typerLog = join(dir, "typer.log");
    const brbrLog = join(dir, "brbr.log");
    const typerBin = writeMockTool(dir, "mock-typer", typerLog);
    const brbrBin = writeMockTool(dir, "mock-brbr", brbrLog);

    const result = run(file, ["gen", `${target}-default`, `${target}-notest`, `${target}-override`], {
      BORING_TYPER_BIN: typerBin,
      BORING_BRBR_BIN: brbrBin,
    });
    expect(result.code, result.output).toBe(0);

    const brbrCalls = readArgLines(brbrLog);
    expect(brbrCalls.length).toBe(3);

    const defaultDefs = collectDefines(brbrCalls[0]);
    expect(defaultDefs).toContain(`${target}-test-output=${join(dir, "out", `${target}-default`, "gen-tests")}`);

    const noTestDefs = collectDefines(brbrCalls[1]);
    expect(noTestDefs.some((d) => d.startsWith(`${target}-test-output=`))).toBe(false);

    const overrideDefs = collectDefines(brbrCalls[2]);
    expect(overrideDefs.filter((d) => d.startsWith(`${target}-test-output=`))).toEqual([
      `${target}-test-output=/custom/tests`,
    ]);
  });
}

test("rust forwards rust-package-name from package.cargoName, package.name, or -D package-name, and respects explicit override", () => {
  const { dir, file } = fixture({
    bundles: [
      { id: "rs-cargo", target: "rust", sourceSet: "demo", package: { name: "base-pkg", cargoName: "custom_crate", version: "1.0.0" } },
      { id: "rs-name", target: "rust", sourceSet: "demo", package: { name: "plain_crate", version: "1.0.0" } },
      { id: "rs-define", target: "rust", sourceSet: "demo", defines: { "package-name": "from_define" } },
      { id: "rs-explicit", target: "rust", sourceSet: "demo", package: { name: "ignored_crate", version: "1.0.0" }, defines: { "rust-package-name": "explicit_crate" } },
    ],
  });
  const typerLog = join(dir, "typer.log");
  const brbrLog = join(dir, "brbr.log");
  const typerBin = writeMockTool(dir, "mock-typer", typerLog);
  const brbrBin = writeMockTool(dir, "mock-brbr", brbrLog);

  const result = run(file, ["gen", "rs-cargo", "rs-name", "rs-define", "rs-explicit"], {
    BORING_TYPER_BIN: typerBin,
    BORING_BRBR_BIN: brbrBin,
  });
  expect(result.code, result.output).toBe(0);

  const calls = readArgLines(brbrLog);
  expect(collectDefines(calls[0])).toContain("rust-package-name=custom_crate");
  expect(collectDefines(calls[0]).some((d) => d.startsWith("rust-test-output="))).toBe(false);
  expect(collectDefines(calls[1])).toContain("rust-package-name=plain_crate");
  expect(collectDefines(calls[2])).toContain("rust-package-name=from_define");
  expect(collectDefines(calls[3]).filter((d) => d.startsWith("rust-package-name="))).toEqual([
    "rust-package-name=explicit_crate",
  ]);
});

test("ts pack forwards package-name using npmName override or fallback package.name", () => {
  const { dir, file } = fixture({
    bundles: [
      { id: "ts-scoped", target: "ts", sourceSet: "demo", package: { name: "demo-engine", npmName: "@scope/engine", version: "1.0.0" } },
      { id: "ts-plain", target: "ts", sourceSet: "demo", package: { name: "demo-shared", version: "1.0.0" } },
    ],
  });
  const binDir = join(dir, "bin");
  mkdirSync(binDir, { recursive: true });
  const tsc = join(binDir, "tsc");
  writeFileSync(tsc, "#!/bin/sh\nexit 0\n");
  chmodSync(tsc, 0o755);
  const typerLog = join(dir, "typer.log");
  const brbrLog = join(dir, "brbr.log");
  const typerBin = writeMockTool(dir, "mock-typer", typerLog);
  const brbrBin = writeMockTool(dir, "mock-brbr", brbrLog);

  const result = run(file, ["pack", "ts-scoped", "ts-plain"], {
    BORING_TYPER_BIN: typerBin,
    BORING_BRBR_BIN: brbrBin,
    BORING_PACKAGE_TSC: tsc,
  });
  expect(result.code, result.output).toBe(0);

  const calls = readArgLines(brbrLog);
  expect(collectDefines(calls[0])).toContain("package-name=@scope/engine");
  expect(collectDefines(calls[1])).toContain("package-name=demo-shared");
});

test("forwards discovered sourceSet types alongside explicit types to typer", () => {
  const { dir, file } = fixture({
    sourceSets: {
      eng: {
        types: ["demo.Core"],
        discover: [{ root: "src", packages: ["demo.sub"], suffix: "Test" }],
      },
    },
    bundles: [{ id: "ts-disc", target: "ts", sourceSet: "eng" }],
  });
  const subDir = join(dir, "src", "demo", "sub");
  mkdirSync(subDir, { recursive: true });
  writeFileSync(join(subDir, "AlphaTest.hx"), "package demo.sub; class AlphaTest {}\n");
  writeFileSync(join(subDir, "Helper.hx"), "package demo.sub; class Helper {}\n");
  writeFileSync(join(subDir, "BetaTest.hx"), "package demo.sub; class BetaTest {}\n");
  const typerLog = join(dir, "typer.log");
  const brbrLog = join(dir, "brbr.log");
  const typerBin = writeMockTool(dir, "mock-typer", typerLog);
  const brbrBin = writeMockTool(dir, "mock-brbr", brbrLog);

  const result = run(file, ["gen", "ts-disc"], {
    BORING_TYPER_BIN: typerBin,
    BORING_BRBR_BIN: brbrBin,
  });
  expect(result.code, result.output).toBe(0);

  const typerArgs = readArgLines(typerLog)[0];
  const typesIdx = typerArgs.indexOf("--types");
  expect(typesIdx).toBeGreaterThanOrEqual(0);
  expect(typerArgs[typesIdx + 1]).toBe("demo.Core,demo.sub.AlphaTest,demo.sub.BetaTest");
});

test("excludes Package.swift from swiftc library and test inputs", () => {
  const { dir, file } = fixture({
    bundles: [
      {
        id: "swift-app",
        target: "swift",
        sourceSet: "demo",
        swiftTestImport: "DemoEngine",
      },
    ],
  });
  const genDir = join(dir, "out", "swift-app", "gen");
  const genTests = join(dir, "out", "swift-app", "gen-tests");
  mkdirSync(genDir, { recursive: true });
  mkdirSync(genTests, { recursive: true });
  const fooSwift = join(genDir, "Foo.swift");
  const pkgSwift = join(genDir, "Package.swift");
  const testMain = join(genTests, "TestMain.swift");
  const testPkg = join(genTests, "Package.swift");
  writeFileSync(fooSwift, "public struct Foo {}\n");
  writeFileSync(pkgSwift, "import PackageDescription\n");
  writeFileSync(testMain, "import DemoEngine\n");
  writeFileSync(testPkg, "import PackageDescription\n");

  const binDir = join(dir, "bin");
  mkdirSync(binDir, { recursive: true });
  const swiftcLog = join(dir, "swiftc.log");
  const swiftc = join(binDir, "swiftc");
  writeFileSync(
    swiftc,
    `#!/usr/bin/env bun
import { appendFileSync, chmodSync, mkdirSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";
const args = process.argv.slice(2);
appendFileSync(${JSON.stringify(swiftcLog)}, JSON.stringify(args) + "\\n");
const outIdx = args.indexOf("-o");
if (outIdx >= 0 && outIdx + 1 < args.length) {
  const out = args[outIdx + 1];
  mkdirSync(dirname(out), { recursive: true });
  if (out.endsWith("/test-runner")) {
    writeFileSync(out, "#!/bin/sh\\nexit 0\\n");
    chmodSync(out, 0o755);
  } else {
    writeFileSync(out, "");
  }
}
`,
  );
  chmodSync(swiftc, 0o755);

  const result = run(file, ["test", "swift-app"], {
    PATH: `${binDir}:${process.env.PATH ?? ""}`,
  });
  expect(result.code, result.output).toBe(0);

  const calls = readArgLines(swiftcLog);
  expect(calls.length).toBe(2);
  expect(calls[0]).toContain(fooSwift);
  expect(calls[0].some((arg) => arg.endsWith("/Package.swift"))).toBe(false);
  expect(calls[1]).toContain(testMain);
  expect(calls[1].some((arg) => arg.endsWith("/Package.swift"))).toBe(false);
});
