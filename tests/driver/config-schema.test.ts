import { afterAll, afterEach, expect, test } from "bun:test";
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const repoRoot = resolve(".");
const driverEntry = resolve("out/driver/driver.js");
const dirs: string[] = [];

afterEach(() => {
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

type ProbeResult = { ok: true; data: any } | { ok: false; error: string };

let cachedProbeJs: string | null = null;
let probeDir: string | null = null;

afterAll(() => {
  if (probeDir) rmSync(probeDir, { recursive: true, force: true });
});

function getProbeJs(): string {
  if (cachedProbeJs !== null) return cachedProbeJs;
  const dir = mkdtempSync(join(tmpdir(), "boring-driver-t21-probe-"));
  probeDir = dir;
  const hxPath = join(dir, "ConfigProbe.hx");
  const jsPath = join(dir, "probe.js");
  const hx = `
import driver.Config;
import driver.BundleSpec.DefineValue;
import driver.DriverException;
import haxe.Json;

class ConfigProbe {
    static function defineToJson(v:DefineValue):Dynamic {
        return switch (v) {
            case Flag: { kind: "flag" };
            case Value(s): { kind: "value", value: s };
        };
    }

    static function main() {
        final path:String = js.Syntax.code("process.argv[2]");
        final text:String = js.Syntax.code("require('node:fs').readFileSync({0}, 'utf8')", path);
        try {
            final p = Config.parse(text, path, "/proj");
            final bundles:Array<Dynamic> = [];
            for (b in p.bundles) {
                final defs:Dynamic = {};
                for (k in b.defines.keys()) {
                    Reflect.setField(defs, k, defineToJson(b.defines.get(k)));
                }
                final buildEnv:Dynamic = {};
                for (e in b.build.env) Reflect.setField(buildEnv, e.key, e.value);
                final runEnv:Dynamic = {};
                for (e in b.run.env) Reflect.setField(runEnv, e.key, e.value);
                bundles.push({
                    id: b.id,
                    target: b.target,
                    precision: b.precision,
                    haxeArgs: b.haxeArgs,
                    rootsFile: b.rootsFile,
                    sourceSet: b.sourceSet,
                    sourceRoots: b.sourceRoots,
                    defines: defs,
                    runtime: b.runtime,
                    packageName: b.packageName,
                    packageVersion: b.packageVersion,
                    packageLicense: b.packageLicense,
                    packageNpmName: b.packageNpmName,
                    packageCargoName: b.packageCargoName,
                    packagePubName: b.packagePubName,
                    packageMavenName: b.packageMavenName,
                    packageSwiftUrl: b.packageSwiftUrl,
                    packageSwiftPath: b.packageSwiftPath,
                    packageMavenGroup: b.packageMavenGroup,
                    packageArtifactStem: b.packageArtifactStem,
                    packageShell: b.packageShell,
                    swiftTestImport: b.swiftTestImport,
                    emitOrigins: b.emitOrigins,
                    hasTests: b.hasTests,
                    hasComparison: b.hasComparison,
                    kmpPublication: b.kmpPublication,
                    dependencyMode: b.dependencyMode,
                    dependsOn: b.dependsOn,
                    buildArgs: b.build.args,
                    buildCargoArgs: b.build.cargoArgs,
                    buildEnv: buildEnv,
                    runArgs: b.run.args,
                    runEnv: runEnv,
                });
            }
            final sets:Array<Dynamic> = [];
            for (s in p.sourceSets) {
                sets.push({
                    name: s.name,
                    packages: s.packages,
                    types: s.types,
                    discover: s.discover,
                    extendsSets: s.extendsSets,
                    excludeTypes: s.excludeTypes,
                });
            }
            final excluded = Config.applyExcludeTypes(["a.One", "a.Two", "a.Three"], ["a.Two"]);
            final out = Json.stringify({
                ok: true,
                data: {
                    baseline: p.baseline,
                    sourceRoots: p.sourceRoots,
                    sourceSets: sets,
                    rootsPolicy: p.rootsPolicy,
                    bundles: bundles,
                    applyExcludeTypesCheck: excluded,
                }
            });
            js.Syntax.code("console.log({0})", out);
        } catch (e:DriverException) {
            final msg = switch (e.fault) {
                case InvalidConfig(m): m;
                case _: Std.string(e.fault);
            };
            final errOut = Json.stringify({ ok: false, error: msg });
            js.Syntax.code("console.log({0})", errOut);
        }
    }
}
`;
  writeFileSync(hxPath, hx);
  const build = Bun.spawnSync(
    ["haxe", "-cp", "packages/driver/src", "-cp", "packages/registry/src", "-cp", "samples", "-cp", dir, "-main", "ConfigProbe", "-js", jsPath],
    { cwd: repoRoot, stdout: "pipe", stderr: "pipe" },
  );
  if (build.exitCode !== 0) {
    throw new Error("Failed to compile ConfigProbe.hx: " + build.stdout.toString() + build.stderr.toString());
  }
  cachedProbeJs = jsPath;
  return jsPath;
}

function parseConfig(config: Record<string, unknown>): ProbeResult {
  const dir = mkdtempSync(join(tmpdir(), "boring-driver-t21-cfg-"));
  dirs.push(dir);
  const file = join(dir, "boring.json");
  writeFileSync(file, JSON.stringify(config));
  const res = Bun.spawnSync([process.execPath, getProbeJs(), file], {
    cwd: repoRoot,
    stdout: "pipe",
    stderr: "pipe",
  });
  if (res.exitCode !== 0) {
    throw new Error("Probe crashed: " + res.stdout.toString() + res.stderr.toString());
  }
  return JSON.parse(res.stdout.toString()) as ProbeResult;
}

function baseProject(overrides: Record<string, unknown>): Record<string, unknown> {
  return {
    outRoot: "out",
    resultsDir: "results",
    baseline: "ts-app",
    sourceRoots: ["src"],
    sourceSets: {
      base: { types: ["demo.Base"] },
    },
    bundles: [{ id: "ts-app", target: "ts", sourceSet: "base" }],
    ...overrides,
  };
}

test("defaults < targetDefaults < bundle precedence and shallow merges", () => {
  const res = parseConfig(baseProject({
    defaults: {
      precision: "f32",
      emitOrigins: true,
      swiftTestImport: "DefaultSwiftMod",
      defines: { shared: true, mode: "default", dropMe: "fromDefault" },
      runtime: { import: "./default-rt", emit: "runtime" },
      package: { name: "demo", version: "0.1.0", license: "MIT", shell: "emit", artifactStem: "stem-def" },
      build: { args: ["--def"], env: { A: "1", B: "2" }, cargoArgs: ["--no-default-features"] },
      run: { args: ["--rdef"], env: { R1: "def", R2: "def2" } },
      sourceRoots: ["shared-src", "src"],
      haxeArgs: ["-D", "from_def"],
    },
    targetDefaults: {
      ts: {
        defines: { mode: "ts", tsOnly: true, dropMe: false },
        runtime: { import: "./ts-rt" },
        package: { npmName: "@scope/demo", version: "0.2.0" },
        build: { env: { B: "ts2", C: "ts3" } },
        run: { env: { R2: "ts2" } },
        sourceRoots: ["ts-src", "shared-src"],
        haxeArgs: ["-D", "from_td"],
      },
      swift: {
        swiftTestImport: "SwiftTargetMod",
        sourceRoots: ["swift-src"],
        haxeArgs: ["-D", "from_swift_td"],
      },
    },
    bundles: [
      {
        id: "ts-app",
        target: "ts",
        sourceSet: "base",
        defines: { mode: "bundle", tsOnly: false, custom: "yes" },
        runtime: { emit: null },
        package: { shell: "none", artifactStem: "stem-bundle" },
        build: { args: ["--bundle"], env: { A: null, D: "4" }, cargoArgs: null },
        run: { env: { R1: null, R3: "b3" } },
        sourceRoots: ["bundle-src", "ts-src"],
        haxeArgs: ["-D", "from_bundle"],
      },
      {
        id: "swift-cleared",
        target: "swift",
        sourceSet: "base",
        swiftTestImport: null,
        emitOrigins: false,
        precision: null,
        package: { shell: null, artifactStem: null },
        defines: null,
        runtime: null,
        sourceRoots: null,
        haxeArgs: null,
      },
      {
        id: "swift-inherited",
        target: "swift",
        sourceSet: "base",
      },
    ],
  }));

  expect(res.ok).toBe(true);
  if (!res.ok) return;

  const ts = res.data.bundles[0];
  expect(ts.precision).toBe("f32");
  expect(ts.emitOrigins).toBe(true);
  expect(ts.swiftTestImport).toBe("DefaultSwiftMod");
  expect(ts.defines).toEqual({
    shared: { kind: "flag" },
    mode: { kind: "value", value: "bundle" },
    custom: { kind: "value", value: "yes" },
  });
  expect(ts.defines.dropMe).toBeUndefined();
  expect(ts.defines.tsOnly).toBeUndefined();
  expect(ts.runtime).toEqual({ importPath: "./ts-rt", emit: null });
  expect(ts.packageName).toBe("@scope/demo");
  expect(ts.packageVersion).toBe("0.2.0");
  expect(ts.packageLicense).toBe("MIT");
  expect(ts.packageShell).toBe("none");
  expect(ts.packageArtifactStem).toBe("stem-bundle");
  expect(ts.buildArgs).toEqual(["--bundle"]);
  expect(ts.buildCargoArgs).toBeNull();
  expect(ts.buildEnv).toEqual({ B: "ts2", C: "ts3", D: "4" });
  expect(ts.runArgs).toEqual(["--rdef"]);
  expect(ts.runEnv).toEqual({ R2: "ts2", R3: "b3" });
  expect(ts.sourceRoots).toEqual(["src", "shared-src", "ts-src", "bundle-src"]);
  expect(ts.haxeArgs).toEqual(["-D", "from_def", "-D", "from_td", "-D", "from_bundle"]);

  const sw = res.data.bundles[1];
  expect(sw.swiftTestImport).toBeNull();
  expect(sw.emitOrigins).toBe(false);
  expect(sw.precision).toBe("");
  expect(sw.packageShell).toBeNull();
  expect(sw.packageArtifactStem).toBeNull();
  expect(sw.defines).toEqual({});
  expect(sw.runtime).toBeNull();
  expect(sw.sourceRoots).toEqual(["src"]);
  expect(sw.haxeArgs).toEqual([]);

  const swInherited = res.data.bundles[2];
  expect(swInherited.sourceRoots).toEqual(["src", "shared-src", "swift-src"]);
  expect(swInherited.haxeArgs).toEqual(["-D", "from_def", "-D", "from_swift_td"]);
});

test("rejects invalid define value, invalid package.shell, empty artifactStem, and unknown targetDefaults key", () => {
  const badDef = parseConfig(baseProject({
    bundles: [{ id: "ts-app", target: "ts", defines: { num: 123 } }],
  }));
  expect(badDef.ok).toBe(false);
  if (!badDef.ok) expect(badDef.error).toContain('defines."num" must be a string or boolean');

  const badShell = parseConfig(baseProject({
    bundles: [{ id: "ts-app", target: "ts", package: { name: "x", version: "1.0.0", shell: "invalid" } }],
  }));
  expect(badShell.ok).toBe(false);
  if (!badShell.ok) expect(badShell.error).toContain('field "shell" must be one of none, emit');

  const badStem = parseConfig(baseProject({
    bundles: [{ id: "ts-app", target: "ts", package: { name: "x", version: "1.0.0", artifactStem: "" } }],
  }));
  expect(badStem.ok).toBe(false);
  if (!badStem.ok) expect(badStem.error).toContain('field "artifactStem" must not be empty');

  const badTd = parseConfig(baseProject({
    targetDefaults: { python: { precision: "f32" } },
  }));
  expect(badTd.ok).toBe(false);
  if (!badTd.ok) expect(badTd.error).toContain('unknown target "python"');
});

test("sourceSets supports string/array extends, multi-level & diamond inheritance, and excludeTypes", () => {
  const res = parseConfig(baseProject({
    sourceSets: {
      root: {
        packages: ["pkg.root"],
        types: ["demo.Root", "demo.DropFromRoot"],
        discover: [{ root: "src", packages: ["pkg.disc"], suffix: "Test" }],
      },
      left: {
        extends: "root",
        types: ["demo.Left"],
        excludeTypes: ["demo.DropFromRoot"],
      },
      right: {
        extends: ["root"],
        packages: ["pkg.right"],
        types: ["demo.Right", "demo.DropOwn"],
        discover: [{ root: "src", packages: ["pkg.disc", "pkg.disc2"], suffix: "Test" }],
      },
      leaf: {
        extends: ["left", "right"],
        types: ["demo.Leaf"],
        excludeTypes: ["demo.DropOwn"],
      },
    },
    bundles: [{ id: "ts-app", target: "ts", sourceSet: "leaf" }],
  }));

  expect(res.ok).toBe(true);
  if (!res.ok) return;

  expect(res.data.applyExcludeTypesCheck).toEqual(["a.One", "a.Three"]);
  const leaf = res.data.sourceSets.find((s: any) => s.name === "leaf");
  expect(leaf).toBeDefined();
  expect(leaf.packages).toEqual(["pkg.root", "pkg.right"]);
  expect(leaf.types).toEqual(["demo.Root", "demo.Left", "demo.Right", "demo.Leaf"]);
  expect(leaf.excludeTypes).toEqual(["demo.DropFromRoot", "demo.DropOwn"]);
  expect(leaf.discover).toEqual([{ root: "src", packages: ["pkg.disc", "pkg.disc2"], suffix: "Test" }]);
});

test("sourceSets detects cycles and unknown parents", () => {
  const cycle = parseConfig(baseProject({
    sourceSets: {
      a: { extends: "b", types: ["demo.A"] },
      b: { extends: "a", types: ["demo.B"] },
    },
    bundles: [{ id: "ts-app", target: "ts", sourceSet: "a" }],
  }));
  expect(cycle.ok).toBe(false);
  if (!cycle.ok) expect(cycle.error).toContain("sourceSet cycle: a -> b -> a");

  const unknownParent = parseConfig(baseProject({
    sourceSets: {
      child: { extends: "ghost" },
    },
    bundles: [{ id: "ts-app", target: "ts", sourceSet: "child" }],
  }));
  expect(unknownParent.ok).toBe(false);
  if (!unknownParent.ok) expect(unknownParent.error).toContain('unknown parent source set "ghost"');
});

test("rootsPolicy parses onlyIn and dormant and validates required fields", () => {
  const empty = parseConfig(baseProject({}));
  expect(empty.ok).toBe(true);
  if (empty.ok) expect(empty.data.rootsPolicy).toEqual({ onlyIn: [], dormant: [] });

  const valid = parseConfig(baseProject({
    rootsPolicy: {
      onlyIn: [{ scope: "ts-app", module: "demo.OnlyTs" }],
      dormant: [{ target: "swift", module: "demo.FutureSwift" }],
    },
  }));
  expect(valid.ok).toBe(true);
  if (valid.ok) {
    expect(valid.data.rootsPolicy).toEqual({
      onlyIn: [{ scope: "ts-app", module: "demo.OnlyTs" }],
      dormant: [{ target: "swift", module: "demo.FutureSwift" }],
    });
  }

  const badOnlyIn = parseConfig(baseProject({
    rootsPolicy: { onlyIn: [{ scope: "ts-app" }] },
  }));
  expect(badOnlyIn.ok).toBe(false);
  if (!badOnlyIn.ok) expect(badOnlyIn.error).toContain('missing required field "module"');

  const badDormant = parseConfig(baseProject({
    rootsPolicy: { dormant: [{ target: "cobol", module: "demo.Old" }] },
  }));
  expect(badDormant.ok).toBe(false);
  if (!badDormant.ok) expect(badDormant.error).toContain('field "target" must be one of');
});

test("driver CLI roots command honors sourceSets extends and excludeTypes", () => {
  const dir = mkdtempSync(join(tmpdir(), "boring-driver-t21-cli-"));
  dirs.push(dir);
  const file = join(dir, "boring.json");
  mkdirSync(join(dir, "src", "demo"), { recursive: true });
  writeFileSync(
    file,
    JSON.stringify({
      outRoot: "out",
      resultsDir: "results",
      baseline: "app",
      sourceRoots: ["src"],
      sourceSets: {
        base: { types: ["demo.Keep", "demo.Drop"] },
        child: { extends: "base", types: ["demo.Extra"], excludeTypes: ["demo.Drop"] },
      },
      bundles: [{ id: "app", target: "ts", sourceSet: "child" }],
    }),
  );
  const result = Bun.spawnSync([process.execPath, driverEntry, "roots", "child", "--output", "out.hxml", "--project", file], {
    cwd: repoRoot,
    stdout: "pipe",
    stderr: "pipe",
  });
  expect(result.exitCode, result.stdout.toString() + result.stderr.toString()).toBe(0);
  expect(readFileSync(join(dir, "out.hxml"), "utf8")).toBe("demo.Extra\ndemo.Keep\n");
});
