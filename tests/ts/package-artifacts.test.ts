import { describe, expect, test } from "bun:test";
import * as crypto from "node:crypto";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { filesUnder, installCrate } from "../support/crate-install";
import { compileWithBrbr, type BrbrTarget } from "../support/brbr-compile";
import { readProject, projectBundle, resolveSourceSetTypes } from "../support/project-args";

/**
 * Feature spec 25: behind `package-artifacts=emit` the compiler packs
 * the recorded main-tree writes into the install artifact of the
 * target's ecosystem and writes it beside the output tree. The npm
 * tarball and the Kotlin Maven directory are build output: the pack
 * step compiles through the host tool a define names (`package-tsc`,
 * `package-kotlinc`) and forwards a failing tool's exit code and
 * output. The cargo crate, the Swift zip, and the Pub archive carry
 * source, because those registries install source.
 */

const REPO_ROOT = path.resolve(import.meta.dir, "../..");
const TSC = path.join(REPO_ROOT, "node_modules/typescript/bin/tsc");

interface CompilerOutcome {
  exitCode: number;
  stderr: string;
}

/** One package of the byte-identity check: its bundle, artifact path, and extra defines. */
type PackageIdentity = {
  bundle: string;
  file: string;
  extra: string[];
};

/**
 * Runs one bundle compilation via brbr with `package-artifacts=emit` and
 * redirected output under `root/<bundle>`. `extra` defines are appended
 * after the bundle defaults; `keepShellOptOut` preserves `package-shell=none`.
 */
function runBrbrBundle(
  bundleId: string,
  root: string,
  extra: string[] = [],
  keepShellOptOut = false,
): CompilerOutcome {
  const doc = readProject();
  const bundle = projectBundle(doc, bundleId);
  const target = bundle.target as BrbrTarget;
  const outDir = path.join(root, bundleId, "gen");
  const sourceRoots = doc.sourceRoots.map((r) => path.resolve(REPO_ROOT, r));

  const defines: string[] = [];
  const tdef = doc.targetDefaults?.[target];
  const pushKeyVal = (k: string, v: string | undefined) => {
    if (v === undefined || v === "") return;
    defines.push(`${k}=${v === "@boring/runtime" ? "./runtime" : v}`);
  };
  const rtImport = bundle.runtime?.import ?? tdef?.runtime?.import;
  const rtEmit = bundle.runtime?.emit ?? tdef?.runtime?.emit;
  pushKeyVal("runtime-import", rtImport);
  pushKeyVal("runtime-emit", rtEmit);
  const pkg = { ...(tdef?.package ?? {}), ...(bundle.package ?? {}) };
  pushKeyVal("package-name", pkg.name);
  pushKeyVal("package-artifact-stem", pkg.artifactStem);
  pushKeyVal("package-version", pkg.version);
  pushKeyVal("package-license", pkg.license);
  const mergedDefines = { ...(tdef?.defines ?? {}), ...(bundle.defines ?? {}) };
  for (const [k, v] of Object.entries(mergedDefines)) {
    if (
      k === "package-name" ||
      k === "package-artifact-stem" ||
      k === "package-version" ||
      k === "package-license" ||
      k === "runtime-emit" ||
      k === "runtime-import"
    ) {
      pushKeyVal(k, v);
    }
  }
  if (bundle.haxeArgs) {
    for (let i = 0; i < bundle.haxeArgs.length; i++) {
      const arg = bundle.haxeArgs[i];
      if (arg === "-D" && i + 1 < bundle.haxeArgs.length) {
        const kv = bundle.haxeArgs[i + 1];
        if (
          kv !== undefined &&
          (kv.startsWith("package-name=") ||
          kv.startsWith("package-artifact-stem=") ||
          kv.startsWith("package-version=") ||
          kv.startsWith("package-license=") ||
          kv.startsWith("runtime-emit=") ||
          kv.startsWith("runtime-import="))
        ) {
          defines.push(kv === "runtime-import=@boring/runtime" ? "runtime-import=./runtime" : kv);
        }
        i++;
      }
    }
  }
  if (bundle.precision === "f32") defines.push("float-precision=f32");
  if (keepShellOptOut) defines.push("package-shell=none");
  defines.push("package-artifacts=emit");
  for (const line of extra) {
    defines.push(line.startsWith("-D ") ? line.slice(3) : line);
  }
  const sourceSetTypes = bundle.sourceSet ? resolveSourceSetTypes(doc, bundle.sourceSet) : undefined;

  const result = compileWithBrbr({
    sourceRoots,
    types: sourceSetTypes,
    target,
    outDir,
    defines,
  });
  return {
    exitCode: result.exitCode,
    stderr: result.exitCode === 0 ? result.stderr : result.stdout + result.stderr,
  };
}

function tempRoot(label: string): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), `boring-artifacts-${label}-`));
}

/** Lists a tar+gzip artifact's entries in archive order. */
async function tarList(artifact: string): Promise<string[]> {
  const proc = Bun.spawn(["tar", "-tzf", artifact], { stdout: "pipe", stderr: "pipe" });
  const [exitCode, stdout, stderr] = await Promise.all([
    proc.exited,
    new Response(proc.stdout).text(),
    new Response(proc.stderr).text(),
  ]);
  expect(stderr).toBe("");
  expect(exitCode).toBe(0);
  return stdout.split("\n").filter(line => line.length > 0);
}

/** Reads one member of a tar+gzip artifact. */
function tarRead(artifact: string, member: string): string {
  const proc = Bun.spawnSync(["tar", "-xzOf", artifact, member]);
  expect(proc.stderr.toString()).toBe("");
  expect(proc.exitCode).toBe(0);
  return proc.stdout.toString();
}

/** Lists a zip artifact's entries in archive order. */
function zipList(artifact: string): string[] {
  const script = [
    "import sys, zipfile",
    "with zipfile.ZipFile(sys.argv[1]) as z:",
    "    for name in z.namelist():",
    "        print(name)",
  ].join("\n");
  const proc = Bun.spawnSync(["python3", "-c", script, artifact]);
  expect(proc.stderr.toString()).toBe("");
  expect(proc.exitCode).toBe(0);
  return proc.stdout.toString().split("\n").filter(line => line.length > 0);
}

// Every test here drives haxe/cargo/pub/tsc/kotlinc subprocess pipelines whose
// wall time scales with machine load; the explicit timeout raises only the
// harness patience for those subprocesses, never the asserted behavior.
describe("package artifact emission", () => {
  test("the npm tarball carries compiled JavaScript plus declarations and runs under plain node", async () => {
    const root = tempRoot("npm");
    try {
      const result = runBrbrBundle("ts", root, [`-D package-tsc=${TSC}`]);
      expect(result.stderr).toBe("");
      expect(result.exitCode).toBe(0);

      const artifact = path.join(root, "ts", "boring-codec-0.1.0.tgz");
      expect(fs.existsSync(artifact)).toBe(true);
      const entries = await tarList(artifact);
      // Archive order is the sorted entry order the spec fixes.
      expect(entries).toEqual([...entries].sort());
      for(const entry of entries) {
        expect(entry.startsWith("package/")).toBe(true);
      }
      expect(entries).toContain("package/package.json");
      expect(entries).toContain("package/dist/runtime.js");
      expect(entries).toContain("package/dist/runtime.d.ts");
      expect(entries).toContain("package/dist/boring/Fp32.js");
      expect(entries).toContain("package/dist/boring/Fp32.d.ts");
      // The install unit is compiled output: no TypeScript source
      // ships, and the runtime test entry (node:fs for the test
      // harness) stays out of the package.
      expect(entries.filter(entry => entry.endsWith(".ts") && !entry.endsWith(".d.ts"))).toEqual([]);
      expect(entries).not.toContain("package/dist/runtime/test.js");
      expect(entries).not.toContain("package/_GeneratedFiles.txt");
      expect(entries.some(entry => entry.includes("gen-tests"))).toBe(false);
      const manifest = tarRead(artifact, "package/package.json");
      expect(manifest).toContain('"./runtime"');
      expect(manifest).toContain('"./dist/runtime.js"');
      expect(manifest).toContain('"./dist/runtime.d.ts"');

      // A registry consumer installs the tarball with the native CLI
      // and imports through the retargeted exports map. The consumer
      // runs under plain node: the whole point of the compile step is
      // that no TypeScript runtime is needed.
      const consumerRoot = path.join(root, "consumer");
      fs.mkdirSync(consumerRoot);
      fs.writeFileSync(path.join(consumerRoot, "package.json"), '{"name":"consumer","private":true}\n');
      const install = Bun.spawn(["npm", "install", "--no-audit", "--no-fund", artifact], {
        cwd: consumerRoot,
        // An isolated cache keeps the consumer install off the host's
        // shared npm cache, which other processes may have polluted.
        // An isolated cache keeps the consumer install off the host's
        // shared npm cache, which other processes may have polluted; the
        // notifier flag keeps npm's periodic upgrade notice out of the
        // stderr the assertion inspects.
        env: { ...process.env, npm_config_cache: path.join(root, "npm-cache"), npm_config_update_notifier: "false" },
        stdout: "pipe",
        stderr: "pipe",
      });
      const [installCode, installErr] = await Promise.all([
        install.exited,
        new Response(install.stderr).text(),
      ]);
      expect(installErr).toBe("");
      expect(installCode).toBe(0);
      fs.writeFileSync(path.join(consumerRoot, "consumer.mjs"), [
        'import { Fp32 } from "boring-codec/boring/Fp32";',
        'import { doubleToI64 } from "boring-codec/runtime";',
        'if(Fp32.toBits(1.5) !== 0x3fc00000) { throw new Error("bad bits"); }',
        'if(doubleToI64(1.5).low !== 0) { throw new Error("bad runtime"); }',
        'console.log("tgz-consumer-ok");',
        "",
      ].join("\n"));
      const consumer = Bun.spawn(["node", "consumer.mjs"], {
        cwd: consumerRoot,
        stdout: "pipe",
        stderr: "pipe",
      });
      const [consumerCode, consumerOut, consumerErr] = await Promise.all([
        consumer.exited,
        new Response(consumer.stdout).text(),
        new Response(consumer.stderr).text(),
      ]);
      expect(consumerErr).toBe("");
      expect(consumerCode).toBe(0);
      expect(consumerOut.trim()).toBe("tgz-consumer-ok");
    } finally {
      fs.rmSync(root, { recursive: true, force: true });
    }
  }, 120000);

  test("the cargo crate sits under one top-level directory and the Pub archive stays at the root", async () => {
    const rustRoot = tempRoot("rust");
    const dartRoot = tempRoot("dart");
    try {
      const rustResult = runBrbrBundle("rust", rustRoot);
      expect(rustResult.stderr).toBe("");
      expect(rustResult.exitCode).toBe(0);
      const crate = path.join(rustRoot, "rust", "boring-codec-gen-0.1.0.crate");
      expect(fs.existsSync(crate)).toBe(true);
      const crateEntries = await tarList(crate);
      expect(crateEntries).toEqual([...crateEntries].sort());
      // The registry client unpacks the crate into <name>-<version>/ and
      // rejects a member outside that directory, so every member sits under
      // the one top-level directory the archive name states (feature spec 25).
      const crateTopLevel = [...new Set(crateEntries.map(entry => entry.split("/")[0]))];
      expect(crateTopLevel).toEqual(["boring-codec-gen-0.1.0"]);
      expect(crateEntries.every(entry => entry.startsWith("boring-codec-gen-0.1.0/"))).toBe(true);
      expect(crateEntries).toContain("boring-codec-gen-0.1.0/Cargo.toml");
      expect(crateEntries).toContain("boring-codec-gen-0.1.0/src/lib.rs");
      expect(crateEntries).not.toContain("_GeneratedFiles.txt");
      for(const entry of crateEntries) {
        expect(entry.startsWith("/")).toBe(false);
        expect(entry.startsWith("package/")).toBe(false);
      }

      const dartResult = runBrbrBundle("dart", dartRoot);
      expect(dartResult.stderr).toBe("");
      expect(dartResult.exitCode).toBe(0);
      const pubArchive = path.join(dartRoot, "dart", "generated-0.1.0.tar.gz");
      expect(fs.existsSync(pubArchive)).toBe(true);
      const pubEntries = await tarList(pubArchive);
      expect(pubEntries).toEqual([...pubEntries].sort());
      expect(pubEntries).toContain("pubspec.yaml");
      expect(pubEntries.some(entry => entry.startsWith("lib/"))).toBe(true);
      expect(pubEntries).not.toContain("_GeneratedFiles.txt");
    } finally {
      fs.rmSync(rustRoot, { recursive: true, force: true });
      fs.rmSync(dartRoot, { recursive: true, force: true });
    }
    // Two full haxe macro-compiler runs (rust and dart targets) plus the
    // crate/Pub packing steps measured at 79.3 s total (baseline machine,
    // quiet window); 180_000 keeps ≥2× margin. The explicit timeout raises
    // only the harness patience for those subprocesses, never the asserted
    // behavior.
  }, 180_000);

  test("every packed crate installs with the cargo CLI from a local sparse registry", async () => {
    const root = tempRoot("crate-install");
    try {
      const bundles = ["rust", "rust-f32"];
      for(const bundle of bundles) {
        const bundleRoot = path.join(root, bundle);
        fs.mkdirSync(bundleRoot, { recursive: true });
        const result = runBrbrBundle(bundle, bundleRoot);
        expect(result.stderr).toBe("");
        expect(result.exitCode).toBe(0);
      }
      // The check reads the artifacts of the run, so every crate the pack
      // step writes enters it and a new rust bundle needs no edit here.
      const crates = filesUnder(root).filter(file => file.endsWith(".crate"));
      expect(crates.length).toBe(bundles.length);
      for(const crate of crates) {
        const report = await installCrate(crate);
        const entries = await tarList(crate);
        const topLevel = [...new Set(entries.map(entry => entry.split("/")[0]))];
        expect(topLevel).toEqual([report.name + "-" + report.version]);
      }
    } finally {
      fs.rmSync(root, { recursive: true, force: true });
    }
  }, 600000);

  test("the Swift zip carries the tree under one top-level directory", async () => {
    const root = tempRoot("swift");
    try {
      const result = runBrbrBundle("swift", root);
      expect(result.stderr).toBe("");
      expect(result.exitCode).toBe(0);
      const archive = path.join(root, "swift", "generated-0.1.0.zip");
      expect(fs.existsSync(archive)).toBe(true);
      const entries = zipList(archive);
      expect(entries).toEqual([...entries].sort());
      // SwiftPM's RegistryClient calls FileSystem.stripFirstLevel after it
      // extracts a registry archive, and that function throws
      // "stripFirstLevel requires single top level directory" unless the
      // archive holds exactly one. The directory is the archive name
      // without its extension.
      const topLevel = [...new Set(entries.map(entry => entry.split("/")[0]))];
      expect(topLevel).toEqual(["generated-0.1.0"]);
      expect(entries.every(entry => entry.startsWith("generated-0.1.0/"))).toBe(true);
      expect(entries).toContain("generated-0.1.0/Package.swift");
      expect(entries).toContain("generated-0.1.0/Runtime.swift");
      expect(entries.some(entry => entry.startsWith("generated-0.1.0/boring/"))).toBe(true);
      expect(entries.some(entry => entry.endsWith("_GeneratedFiles.txt"))).toBe(false);
      expect(entries.some(entry => entry.includes("gen-tests"))).toBe(false);
    } finally {
      fs.rmSync(root, { recursive: true, force: true });
    }
  }, 60_000);

  test("the Kotlin target packs a Maven repository directory with a compiled jar", async () => {
    const root = tempRoot("kotlin");
    try {
      const result = runBrbrBundle("kotlin", root, ["-D package-kotlinc=kotlinc", "-D package-group=dev.boring"]);
      expect(result.stderr).toBe("");
      expect(result.exitCode).toBe(0);

      const versionDir = path.join(root, "kotlin", "maven", "dev", "boring", "boring-codec", "0.1.0");
      const jar = path.join(versionDir, "boring-codec-0.1.0.jar");
      const pom = path.join(versionDir, "boring-codec-0.1.0.pom");
      expect(fs.existsSync(jar)).toBe(true);
      expect(fs.existsSync(pom)).toBe(true);
      const pomText = fs.readFileSync(pom, "utf8");
      expect(pomText).toContain("<groupId>dev.boring</groupId>");
      expect(pomText).toContain("<artifactId>boring-codec</artifactId>");
      expect(pomText).toContain("<version>0.1.0</version>");
      expect(pomText).toContain("<artifactId>kotlin-stdlib</artifactId>");

      // The checksum files carry the sha1 of exactly the saved bytes.
      for(const file of [jar, pom]) {
        const expected = crypto.createHash("sha1").update(fs.readFileSync(file)).digest("hex");
        expect(fs.readFileSync(file + ".sha1", "utf8")).toBe(expected);
      }

      // The jar repacks the kotlinc classes through the fixed-date zip
      // writer, so its entry order and metadata hold the determinism
      // constants of the spec.
      const script = [
        "import sys, zipfile",
        "with zipfile.ZipFile(sys.argv[1]) as z:",
        "    names = z.namelist()",
        "    print('sorted', names == sorted(names))",
        "    print('dates', all(i.date_time == (2020, 6, 1, 12, 0, 0) for i in z.infolist()))",
        "    print('fp32', 'boring/Fp32.class' in names)",
      ].join("\n");
      const proc = Bun.spawnSync(["python3", "-c", script, jar]);
      expect(proc.stderr.toString()).toBe("");
      expect(proc.exitCode).toBe(0);
      expect(proc.stdout.toString()).toBe("sorted True\ndates True\nfp32 True\n");
      // No staging tree stays behind beside the output.
      expect(fs.existsSync(path.join(root, "kotlin", ".package-kotlinc-classes"))).toBe(false);
    } finally {
      fs.rmSync(root, { recursive: true, force: true });
    }
  }, 240000);

  // Ten generations run here (one of them through kotlinc twice), so
  // the default five-second budget does not fit.
  test("two generations of the same inputs produce byte-identical artifacts", async () => {
    const first = tempRoot("identity-a");
    const second = tempRoot("identity-b");
    try {
      const packages: PackageIdentity[] = [
        {bundle: "ts", file: "ts/boring-codec-0.1.0.tgz", extra: [`-D package-tsc=${TSC}`]},
        {bundle: "rust", file: "rust/boring-codec-gen-0.1.0.crate", extra: []},
        {bundle: "swift", file: "swift/generated-0.1.0.zip", extra: []},
        {bundle: "dart", file: "dart/generated-0.1.0.tar.gz", extra: []},
        {bundle: "kotlin", file: "kotlin/maven/boring-codec/boring-codec/0.1.0/boring-codec-0.1.0.jar", extra: ["-D package-kotlinc=kotlinc"]},
      ];
      for(const pkg of packages) {
        const a = runBrbrBundle(pkg.bundle, first, pkg.extra);
        expect(a.stderr).toBe("");
        expect(a.exitCode).toBe(0);
        const b = runBrbrBundle(pkg.bundle, second, pkg.extra);
        expect(b.stderr).toBe("");
        expect(b.exitCode).toBe(0);
        expect(fs.readFileSync(path.join(second, pkg.file))).toEqual(fs.readFileSync(path.join(first, pkg.file)));
      }
    } finally {
      fs.rmSync(first, { recursive: true, force: true });
      fs.rmSync(second, { recursive: true, force: true });
    }
  }, 600000);

  test("an invalid package-artifacts value aborts the compile", async () => {
    const root = tempRoot("invalid");
    try {
      const result = runBrbrBundle("ts", root, ["-D package-artifacts=bogus"]);
      expect(result.exitCode).not.toBe(0);
      expect(result.stderr).toContain("package-artifacts accepts emit or none");
    } finally {
      fs.rmSync(root, { recursive: true, force: true });
    }
  }, 60_000);

  test("artifacts without the package shell abort the compile", async () => {
    const root = tempRoot("conflict");
    try {
      // The ts bundle carries the shell opt-out, so shell none meets
      // artifacts emit.
      const result = runBrbrBundle("ts", root, [], true);
      expect(result.exitCode).not.toBe(0);
      expect(result.stderr).toContain("package artifacts require the package shell");
    } finally {
      fs.rmSync(root, { recursive: true, force: true });
    }
  }, 60_000);

  test("npm artifacts without package-tsc abort the compile", async () => {
    const root = tempRoot("no-tsc");
    try {
      const result = runBrbrBundle("ts", root);
      expect(result.exitCode).not.toBe(0);
      expect(result.stderr).toContain("package artifacts on the TypeScript target require the TypeScript compiler");
    } finally {
      fs.rmSync(root, { recursive: true, force: true });
    }
  }, 60_000);

  test("kotlin artifacts without package-kotlinc abort the compile", async () => {
    const root = tempRoot("no-kotlinc");
    try {
      const result = runBrbrBundle("kotlin", root);
      expect(result.exitCode).not.toBe(0);
      expect(result.stderr).toContain("package artifacts on the Kotlin target require the Kotlin compiler");
    } finally {
      fs.rmSync(root, { recursive: true, force: true });
    }
  }, 60_000);

  test("a failing package-tsc forwards the exit code and the tool output", async () => {
    const root = tempRoot("tsc-fail");
    try {
      const result = runBrbrBundle("ts", root, ["-D package-tsc=/bin/false"]);
      expect(result.exitCode).not.toBe(0);
      expect(result.stderr).toContain("package-tsc failed with exit code 1");
      expect(result.stderr).toContain("/bin/false");
    } finally {
      fs.rmSync(root, { recursive: true, force: true });
    }
  }, 60_000);

  test("a failing package-kotlinc forwards the exit code and the tool output", async () => {
    const root = tempRoot("kotlinc-fail");
    try {
      const result = runBrbrBundle("kotlin", root, ["-D package-kotlinc=/bin/false"]);
      expect(result.exitCode).not.toBe(0);
      expect(result.stderr).toContain("package-kotlinc failed with exit code 1");
      expect(result.stderr).toContain("/bin/false");
    } finally {
      fs.rmSync(root, { recursive: true, force: true });
    }
  }, 60_000);
});
