import { afterEach, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const entry = resolve("out/driver/driver.js");
const repoRoot = resolve(".");
const dirs: string[] = [];

type Fixture = { dir: string; file: string };
type RunResult = { code: number; stdout: string; stderr: string; output: string };

afterEach(() => {
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

function fixture(config: Record<string, unknown>): Fixture {
  const dir = mkdtempSync(join(tmpdir(), "boring-driver-t22-"));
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
  const stdout = result.stdout.toString();
  const stderr = result.stderr.toString();
  return { code: result.exitCode, stdout, stderr, output: stdout + stderr };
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

function collectFlagValues(args: string[], flag: string): string[] {
  const out: string[] = [];
  for (let i = 0; i < args.length; i++) {
    if (args[i] === flag && i + 1 < args.length) {
      out.push(args[i + 1]);
      i++;
    }
  }
  return out;
}

test("forwards structured bundle.defines in sorted key order to typer and brbr with false suppressed", () => {
  const { dir, file } = fixture({
    defaults: {
      defines: {
        zeta: "from-defaults",
        drop_me: true,
      },
    },
    bundles: [
      {
        id: "ts-defs",
        target: "ts",
        sourceSet: "demo",
        defines: {
          zeta: "override",
          alpha: true,
          beta: "val",
          drop_me: false,
        },
      },
    ],
  });
  const typerLog = join(dir, "typer.log");
  const brbrLog = join(dir, "brbr.log");
  const typerBin = writeMockTool(dir, "mock-typer", typerLog);
  const brbrBin = writeMockTool(dir, "mock-brbr", brbrLog);

  const result = run(file, ["gen", "ts-defs"], {
    BORING_TYPER_BIN: typerBin,
    BORING_BRBR_BIN: brbrBin,
  });
  expect(result.code, result.output).toBe(0);

  const typerDefs = collectDefines(readArgLines(typerLog)[0]);
  expect(typerDefs).toContain("alpha");
  expect(typerDefs).toContain("beta=val");
  expect(typerDefs).toContain("zeta=override");
  expect(typerDefs.some((d) => d.startsWith("drop_me"))).toBe(false);
  expect(typerDefs.indexOf("alpha")).toBeLessThan(typerDefs.indexOf("beta=val"));
  expect(typerDefs.indexOf("beta=val")).toBeLessThan(typerDefs.indexOf("zeta=override"));

  const brbrDefs = collectDefines(readArgLines(brbrLog)[0]);
  expect(brbrDefs).toContain("alpha");
  expect(brbrDefs).toContain("beta=val");
  expect(brbrDefs).toContain("zeta=override");
  expect(brbrDefs.some((d) => d.startsWith("drop_me"))).toBe(false);
  expect(brbrDefs.indexOf("alpha")).toBeLessThan(brbrDefs.indexOf("beta=val"));
  expect(brbrDefs.indexOf("beta=val")).toBeLessThan(brbrDefs.indexOf("zeta=override"));
});

test("forwards per-bundle sourceRoots deduplicated to both typer (--cp) and brbr (--source-root)", () => {
  const { dir, file } = fixture({
    sourceRoots: ["src", "shared"],
    bundles: [
      {
        id: "ts-roots",
        target: "ts",
        sourceSet: "demo",
        sourceRoots: ["shared", "extra"],
      },
    ],
  });
  const typerLog = join(dir, "typer.log");
  const brbrLog = join(dir, "brbr.log");
  const typerBin = writeMockTool(dir, "mock-typer", typerLog);
  const brbrBin = writeMockTool(dir, "mock-brbr", brbrLog);

  const result = run(file, ["gen", "ts-roots"], {
    BORING_TYPER_BIN: typerBin,
    BORING_BRBR_BIN: brbrBin,
  });
  expect(result.code, result.output).toBe(0);

  expect(collectFlagValues(readArgLines(typerLog)[0], "--cp")).toEqual(["src", "shared", "extra"]);
  expect(collectFlagValues(readArgLines(brbrLog)[0], "--source-root")).toEqual(["src", "shared", "extra"]);
});

test("forwards runtime, package.{mavenGroup,artifactStem,shell}, swiftTestImport, and emitOrigins in brbrEmitArgs", () => {
  const { dir, file } = fixture({
    bundles: [
      {
        id: "kt-app",
        target: "kotlin",
        sourceSet: "demo",
        runtime: { import: "com.example.rt", emit: "none" },
        package: {
          name: "my-lib",
          version: "1.2.3",
          mavenGroup: "com.example",
          artifactStem: "my-lib-jvm",
          shell: "none",
        },
        emitOrigins: true,
      },
      {
        id: "sw-app",
        target: "swift",
        sourceSet: "demo",
        swiftTestImport: "MySwiftLib",
        emitOrigins: true,
      },
    ],
  });
  const typerLog = join(dir, "typer.log");
  const brbrLog = join(dir, "brbr.log");
  const typerBin = writeMockTool(dir, "mock-typer", typerLog);
  const brbrBin = writeMockTool(dir, "mock-brbr", brbrLog);

  const result = run(file, ["gen", "kt-app", "sw-app"], {
    BORING_TYPER_BIN: typerBin,
    BORING_BRBR_BIN: brbrBin,
  });
  expect(result.code, result.output).toBe(0);

  const ktDefs = collectDefines(readArgLines(brbrLog)[0]);
  expect(ktDefs).toContain("runtime-import=com.example.rt");
  expect(ktDefs).toContain("runtime-emit=none");
  expect(ktDefs).toContain("package-group=com.example");
  expect(ktDefs).toContain("package-artifact-stem=my-lib-jvm");
  expect(ktDefs).toContain("package-shell=none");
  expect(ktDefs).toContain("kotlin_emit_origins");
  expect(ktDefs).not.toContain("swift_emit_origins");

  const swDefs = collectDefines(readArgLines(brbrLog)[1]);
  expect(swDefs).toContain("swift-test-import=MySwiftLib");
  expect(swDefs).toContain("swift_emit_origins");
  expect(swDefs).not.toContain("kotlin_emit_origins");
});

test("pack mode preserves package.shell='none' and defaults to 'emit' when unset", () => {
  const { dir, file } = fixture({
    bundles: [
      {
        id: "ts-none",
        target: "ts",
        sourceSet: "demo",
        package: { name: "pkg-none", version: "1.0.0", shell: "none" },
      },
      {
        id: "ts-default",
        target: "ts",
        sourceSet: "demo",
        package: { name: "pkg-default", version: "1.0.0" },
      },
    ],
  });
  const typerLog = join(dir, "typer.log");
  const brbrLog = join(dir, "brbr.log");
  const typerBin = writeMockTool(dir, "mock-typer", typerLog);
  const brbrBin = writeMockTool(dir, "mock-brbr", brbrLog);

  const result = run(file, ["pack", "ts-none", "ts-default", "--no-compile-check"], {
    BORING_TYPER_BIN: typerBin,
    BORING_BRBR_BIN: brbrBin,
  });
  expect(result.code, result.output).toBe(0);

  const noneDefs = collectDefines(readArgLines(brbrLog)[0]);
  expect(noneDefs.filter((d) => d.startsWith("package-shell="))).toEqual(["package-shell=none"]);

  const defaultDefs = collectDefines(readArgLines(brbrLog)[1]);
  expect(defaultDefs.filter((d) => d.startsWith("package-shell="))).toEqual(["package-shell=emit"]);
});

test("Main.swiftTestImport reads structured field without calling genArgs or writing dependencies.tsv", () => {
  const { dir, file } = fixture({
    bundles: [
      {
        id: "swift-dep",
        target: "swift",
        sourceSet: "demo",
        package: { name: "SwiftDep", version: "1.0.0" },
      },
      {
        id: "swift-app",
        target: "swift",
        sourceSet: "demo",
        dependsOn: ["swift-dep"],
        swiftTestImport: "SwiftApp",
      },
    ],
  });
  const genDir = join(dir, "out", "swift-app", "gen");
  const genTests = join(dir, "out", "swift-app", "gen-tests");
  mkdirSync(genDir, { recursive: true });
  mkdirSync(genTests, { recursive: true });
  writeFileSync(join(genDir, "App.swift"), "public struct App {}\n");
  writeFileSync(join(genTests, "TestMain.swift"), "import SwiftApp\n");

  const binDir = join(dir, "bin");
  mkdirSync(binDir, { recursive: true });
  const swiftc = join(binDir, "swiftc");
  writeFileSync(
    swiftc,
    `#!/usr/bin/env bun
import { chmodSync, mkdirSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";
const args = process.argv.slice(2);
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
  expect(existsSync(join(dir, "out", "swift-app", "dependencies.tsv"))).toBe(false);
});

test("rust precision f32 auto-injects --features f32 into test build/run and pack compile check without duplicating", () => {
  const { dir, file } = fixture({
    bundles: [
      {
        id: "rs-f32",
        target: "rust",
        precision: "f32",
        sourceSet: "demo",
        package: { name: "rs_f32_pkg", version: "1.0.0" },
      },
      {
        id: "rs-f32-dup",
        target: "rust",
        precision: "f32",
        sourceSet: "demo",
        build: { args: ["--features", "f32"] },
        run: { cargoArgs: ["--features=extra,f32"] },
      },
    ],
  });
  mkdirSync(join(dir, "out", "rs-f32", "gen"), { recursive: true });
  mkdirSync(join(dir, "out", "rs-f32-dup", "gen"), { recursive: true });
  const cargoLog = join(dir, "cargo.log");
  const cargoBin = writeMockTool(dir, "cargo", cargoLog);
  const typerBin = writeMockTool(dir, "mock-typer", join(dir, "typer.log"));
  const brbrBin = writeMockTool(dir, "mock-brbr", join(dir, "brbr.log"));

  const testRes = run(file, ["test", "rs-f32", "rs-f32-dup"], {
    PATH: `${join(dir, "bin")}:${process.env.PATH ?? ""}`,
  });
  expect(testRes.code, testRes.output).toBe(0);

  const cargoCalls = readArgLines(cargoLog);
  expect(cargoCalls.length).toBe(4);
  expect(cargoCalls[0]).toContain("--features");
  expect(cargoCalls[0]).toContain("f32");
  expect(cargoCalls[1]).toContain("--features");
  expect(cargoCalls[1]).toContain("f32");
  // No duplicate on rs-f32-dup
  expect(cargoCalls[2].filter((a) => a === "--features").length).toBe(1);
  expect(cargoCalls[3].some((a) => a.startsWith("--features="))).toBe(true);
  expect(cargoCalls[3].includes("--features")).toBe(false);

  // Pack compile check
  const packCargoLog = join(dir, "pack-cargo.log");
  const packCargo = writeMockTool(dir, "cargo-pack", packCargoLog);
  const packRes = run(file, ["pack", "rs-f32"], {
    BORING_TYPER_BIN: typerBin,
    BORING_BRBR_BIN: brbrBin,
    BORING_PACKAGE_CARGO: packCargo,
  });
  expect(packRes.code, packRes.output).toBe(0);
  const packCalls = readArgLines(packCargoLog);
  expect(packCalls.length).toBe(1);
  expect(packCalls[0]).toContain("--features");
  expect(packCalls[0]).toContain("f32");
});

test("RegistryMetadata reads structured package.artifactStem", () => {
  const { dir, file } = fixture({
    bundles: [
      {
        id: "ts-stem",
        target: "ts",
        sourceSet: "demo",
        package: { name: "base-pkg", version: "2.0.0", artifactStem: "custom-stem" },
      },
    ],
  });
  const outBundle = join(dir, "out", "ts-stem");
  mkdirSync(outBundle, { recursive: true });
  writeFileSync(join(outBundle, "custom-stem-2.0.0.tgz"), "fake-tgz-bytes");

  const typerBin = writeMockTool(dir, "mock-typer", join(dir, "typer.log"));
  const brbrBin = writeMockTool(dir, "mock-brbr", join(dir, "brbr.log"));
  const result = run(
    file,
    [
      "pack",
      "ts-stem",
      "--no-compile-check",
      "--registry-out",
      "reg",
      "--owner",
      "acme",
      "--repo",
      "demo",
      "--asset-base",
      "https://assets.example.test",
    ],
    {
      BORING_TYPER_BIN: typerBin,
      BORING_BRBR_BIN: brbrBin,
    },
  );
  expect(result.code, result.output).toBe(0);
  const metaPath = join(dir, "reg", "acme", "base-pkg", "2.0.0", "npm", "metadata.json");
  expect(existsSync(metaPath)).toBe(true);
  const meta = JSON.parse(readFileSync(metaPath, "utf8")) as { url: string };
  expect(meta.url).toBe("https://assets.example.test/custom-stem-2.0.0.tgz");
});

test("SourceSet.excludeTypes filters discover results in gen, roots, and inspect --json", () => {
  const { dir, file } = fixture({
    sourceSets: {
      eng: {
        types: ["demo.Core"],
        excludeTypes: ["demo.sub.SkipTest"],
        discover: [{ root: "src", packages: ["demo.sub"], suffix: "Test" }],
      },
    },
    bundles: [{ id: "ts-exc", target: "ts", sourceSet: "eng" }],
  });
  const subDir = join(dir, "src", "demo", "sub");
  mkdirSync(subDir, { recursive: true });
  writeFileSync(join(subDir, "KeepTest.hx"), "package demo.sub; class KeepTest {}\n");
  writeFileSync(join(subDir, "SkipTest.hx"), "package demo.sub; class SkipTest {}\n");

  const typerLog = join(dir, "typer.log");
  const brbrLog = join(dir, "brbr.log");
  const typerBin = writeMockTool(dir, "mock-typer", typerLog);
  const brbrBin = writeMockTool(dir, "mock-brbr", brbrLog);

  const genRes = run(file, ["gen", "ts-exc"], {
    BORING_TYPER_BIN: typerBin,
    BORING_BRBR_BIN: brbrBin,
  });
  expect(genRes.code, genRes.output).toBe(0);
  const typerArgs = readArgLines(typerLog)[0];
  const typesIdx = typerArgs.indexOf("--types");
  expect(typerArgs[typesIdx + 1]).toBe("demo.Core,demo.sub.KeepTest");

  const rootsPath = join(dir, "eng.hxml");
  const rootsRes = run(file, ["roots", "eng", "--output", rootsPath]);
  expect(rootsRes.code, rootsRes.output).toBe(0);
  const rootsText = readFileSync(rootsPath, "utf8");
  expect(rootsText).toContain("demo.sub.KeepTest");
  expect(rootsText).not.toContain("demo.sub.SkipTest");

  const inspectRes = run(file, ["inspect", "--json"]);
  expect(inspectRes.code, inspectRes.output).toBe(0);
  const inspected = JSON.parse(inspectRes.stdout) as {
    sourceSets: Record<string, { resolvedTypes: string[]; excludeTypes: string[] }>;
  };
  expect(inspected.sourceSets.eng.excludeTypes).toEqual(["demo.sub.SkipTest"]);
  expect(inspected.sourceSets.eng.resolvedTypes).toEqual(["demo.Core", "demo.sub.KeepTest"]);
});

test("inspect --project boring.json --json outputs valid JSON for the real project file", () => {
  const result = Bun.spawnSync(
    [process.execPath, entry, "inspect", "--project", "boring.json", "--json"],
    { cwd: repoRoot, stdout: "pipe", stderr: "pipe" },
  );
  const stdout = result.stdout.toString();
  const stderr = result.stderr.toString();
  expect(result.exitCode, stderr).toBe(0);
  const parsed = JSON.parse(stdout) as {
    name: string;
    sourceRoots: string[];
    rootsPolicy: { onlyIn: unknown[]; dormant: unknown[] };
    sourceSets: Record<string, { resolvedTypes: string[] }>;
    bundles: Array<{ id: string; target: string }>;
  };
  expect(parsed.name.length).toBeGreaterThan(0);
  expect(parsed.sourceRoots.length).toBeGreaterThan(0);
  expect(Object.keys(parsed.sourceSets).length).toBeGreaterThan(0);
  expect(parsed.bundles.length).toBeGreaterThan(0);
  expect(Array.isArray(parsed.rootsPolicy.onlyIn)).toBe(true);
  expect(Array.isArray(parsed.rootsPolicy.dormant)).toBe(true);
});

test("ensureRustF32Features inserts --features f32 before -- and handles --features other", () => {
  const { dir, file } = fixture({
    bundles: [
      {
        id: "rs-sep",
        target: "rust",
        precision: "f32",
        sourceSet: "demo",
        build: { args: ["--", "--nocapture"] },
        run: { cargoArgs: ["--", "--features", "f32"] },
      },
      {
        id: "rs-other",
        target: "rust",
        precision: "f32",
        sourceSet: "demo",
        build: { args: ["--features", "other"] },
        run: { cargoArgs: ["--features", "other", "--", "--nocapture"] },
      },
    ],
  });
  mkdirSync(join(dir, "out", "rs-sep", "gen"), { recursive: true });
  mkdirSync(join(dir, "out", "rs-other", "gen"), { recursive: true });
  const cargoLog = join(dir, "cargo-sep.log");
  writeMockTool(dir, "cargo", cargoLog);

  const testRes = run(file, ["test", "rs-sep", "rs-other"], {
    PATH: `${join(dir, "bin")}:${process.env.PATH ?? ""}`,
  });
  expect(testRes.code, testRes.output).toBe(0);

  const calls = readArgLines(cargoLog);
  expect(calls.length).toBe(4);

  // rs-sep build: ["--test"...] -> --features f32 BEFORE --
  const sepBuild = calls[0];
  const sepBuildDash = sepBuild.indexOf("--");
  const sepBuildFeat = sepBuild.indexOf("--features");
  expect(sepBuildFeat).toBeGreaterThan(-1);
  expect(sepBuildFeat).toBeLessThan(sepBuildDash);
  expect(sepBuild[sepBuildFeat + 1]).toBe("f32");

  // rs-sep run: ["--features", "f32"] after -- MUST still insert --features f32 BEFORE the first --
  const sepRun = calls[1];
  const sepRunDash = sepRun.indexOf("--");
  const sepRunFeat = sepRun.indexOf("--features");
  expect(sepRunFeat).toBeGreaterThan(-1);
  expect(sepRunFeat).toBeLessThan(sepRunDash);
  expect(sepRun[sepRunFeat + 1]).toBe("f32");

  // rs-other build: --features other -> appends --features f32
  const otherBuild = calls[2];
  expect(otherBuild).toContain("other");
  expect(otherBuild).toContain("f32");
  expect(otherBuild.filter((a) => a === "--features").length).toBe(2);

  // rs-other run: --features other -- --nocapture -> inserts --features f32 BEFORE --
  const otherRun = calls[3];
  const otherRunDash = otherRun.indexOf("--");
  const f32Idx = otherRun.indexOf("f32");
  expect(f32Idx).toBeGreaterThan(-1);
  expect(f32Idx).toBeLessThan(otherRunDash);
  expect(otherRun[f32Idx - 1]).toBe("--features");
});

test("inspect rejects unknown flags and --output with non-zero exit code, and succeeds without --json", () => {
  const { file } = fixture({
    bundles: [{ id: "demo", target: "ts", sourceSet: "demo" }],
  });

  const unknownFlagRes = run(file, ["inspect", "--jso"]);
  expect(unknownFlagRes.code).not.toBe(0);
  expect(unknownFlagRes.output).toContain("--jso");

  const outputFlagRes = run(file, ["inspect", "--output", "foo.json"]);
  expect(outputFlagRes.code).not.toBe(0);
  expect(outputFlagRes.output).toContain("--output");

  const humanRes = run(file, ["inspect"]);
  expect(humanRes.code, humanRes.output).toBe(0);
  expect(humanRes.stdout.trim().length).toBeGreaterThan(0);
});
