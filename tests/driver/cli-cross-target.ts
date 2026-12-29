// CLI cross-target driver probe: orchestration and assertions.
//
// Boundary (packages/test/README.md): the fixture project and stub toolchain
// construction live in packages/test/fixtures/cli-driver-fixture.ts, the
// command executor in packages/test/bin/cli-command.ts. This file keeps the
// per-backend orchestration and every pass/fail decision.
import { chmodSync, existsSync, lstatSync, mkdirSync, readFileSync, readdirSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";

import { command, commandOutcome, type CommandResult } from "../../packages/test/bin/cli-command.ts";
import { createCliFixture, type CliFixture } from "../../packages/test/fixtures/cli-driver-fixture.ts";
import { compileWithBrbr, type BrbrTarget } from "../support/brbr-compile.ts";

function genDriver(target: BrbrTarget, outDir: string, defines: string[]): void {
  const result = compileWithBrbr({
    sourceRoots: ["samples", "packages/registry/src", "packages/driver/src"],
    excludes: [
      "StaticStateInvalidProbe",
      "StaticArrayWriteOps",
      "StdNullStringProbes",
      "StdStringProbes",
      "StringConvProbes",
      "GraphemeOps",
      "GraphemeTests",
      "rusthandlefixtures",
    ],
    target,
    outDir,
    defines,
  });
  if (!result.ok) {
    throw new Error(`brbr ${target} driver generation failed (exit ${result.exitCode}):\n${result.stdout}${result.stderr}`);
  }
}

const root = resolve(".");
const fx: CliFixture = createCliFixture();
const { fixture, project, verifyRoot, afterGenLog, fakeToolsEnv } = fx;

function sources(directory: string, suffix: string): string[] {
  const files: string[] = [];
  for (const entry of readdirSync(directory, { withFileTypes: true })) {
    const path = join(directory, entry.name);
    if (entry.isDirectory()) files.push(...sources(path, suffix));
    else if (entry.name.endsWith(`.${suffix}`)) files.push(path);
  }
  return files.sort();
}

function compare(program: string, args: string[]): string {
  const output = command(program, [...args, "compare", "--project", project]).output;
  const start = output.indexOf("[compare]");
  const end = output.indexOf("bundle driver: ok", start);
  if (start < 0 || end < 0) {
    throw new Error(`${program} did not complete the comparison:\n${output}`);
  }
  // Cargo may write its own warnings to stderr. Compare the driver's full
  // report, including any diagnostic between its header and success line.
  return output.slice(start, end + "bundle driver: ok".length).trim();
}

function verify(program: string, args: string[]): string {
  writeFileSync(afterGenLog, "");
  const output = command(program, [...args, "verify", "--with-pack", "--project", join(verifyRoot, "boring.json")], fakeToolsEnv).output;
  const start = output.indexOf("[gen]");
  const end = output.indexOf("bundle driver: ok", start);
  if (start < 0 || end < 0 || !output.includes("[test]") || !output.includes("[compare]") || !output.includes("[pack]")) {
    throw new Error(`${program} did not complete verification:\n${output}`);
  }
  if (readFileSync(afterGenLog, "utf8") !== "ran\nran\n") {
    throw new Error(`${program} did not run afterGen for gen and pack`);
  }
  // Keep every driver line, including failures and command plans; discard only
  // toolchain warnings emitted outside the driver's report.
  return output.slice(start, end + "bundle driver: ok".length).trim();
}

function roots(program: string, args: string[]): string {
  const outputPath = join(verifyRoot, "classes.hxml");
  writeFileSync(outputPath, "stale\n");
  const output = command(program, [...args, "roots", "core", "--project", join(verifyRoot, "boring.json"),
    "--output", outputPath]).output;
  if (!output.includes("bundle driver: ok")) throw new Error(`${program} did not complete roots generation:\n${output}`);
  const contents = readFileSync(outputPath, "utf8");
  if (contents !== "demo.ATest\ndemo.Helper\ndemo.ZTest\n") {
    throw new Error(`${program} wrote unexpected roots:\n${contents}`);
  }
  if (readdirSync(verifyRoot).some((name) => name.startsWith("classes.hxml.tmp-"))) {
    throw new Error(`${program} left a roots temporary file`);
  }
  return contents;
}

const generatedTests = join(verifyRoot, "out", "only", "gen-tests");

function genOver(program: string, args: string[], label: string): string {
  writeFileSync(afterGenLog, "");
  const output = command(program, [...args, "gen", "only", "--project", join(verifyRoot, "boring.json")], fakeToolsEnv).output;
  const start = output.indexOf("[gen]");
  const end = output.indexOf("bundle driver: ok", start);
  if (start < 0 || end < 0) throw new Error(`${program} did not complete gen over ${label}:\n${output}`);
  if (lstatSync(generatedTests).isSymbolicLink() || readdirSync(generatedTests).length !== 0) {
    throw new Error(`${program} did not replace ${label} with an empty directory`);
  }
  return output.slice(start, end + "bundle driver: ok".length).trim();
}

// gen over a gen-tests link to a directory, a gen-tests link to a missing
// directory, and a gen-tests tree whose deletion fails.
function genScenarios(program: string, args: string[]): string {
  const linkTarget = join(fixture, "linked-gen-tests");
  const missingTarget = join(fixture, "missing-gen-tests");
  rmSync(generatedTests, { recursive: true, force: true });
  rmSync(linkTarget, { recursive: true, force: true });
  mkdirSync(linkTarget);
  writeFileSync(join(linkTarget, "Kept.txt"), "kept\n");
  mkdirSync(dirname(generatedTests), { recursive: true });
  symlinkSync(linkTarget, generatedTests);
  const linked = genOver(program, args, "a linked gen-tests");
  if (readFileSync(join(linkTarget, "Kept.txt"), "utf8") !== "kept\n") {
    throw new Error(`${program} changed the target of the linked gen-tests`);
  }

  rmSync(generatedTests, { recursive: true, force: true });
  symlinkSync(missingTarget, generatedTests);
  const dangling = genOver(program, args, "a gen-tests link to a missing directory");
  if (existsSync(missingTarget)) throw new Error(`${program} created the target of the gen-tests link`);

  if (process.getuid?.() === 0) return [linked, dangling].join("\n");
  const locked = join(generatedTests, "locked");
  mkdirSync(locked);
  writeFileSync(join(locked, "Stale.test.ts"), "stale\n");
  chmodSync(locked, 0o500);
  let failure: CommandResult;
  try {
    failure = commandOutcome(program, [...args, "gen", "only", "--project", join(verifyRoot, "boring.json")], fakeToolsEnv);
  } finally {
    chmodSync(locked, 0o700);
  }
  const prefix = `Error: cannot delete ${generatedTests}: std.Fs.deleteTree: ${generatedTests}: permission denied: `;
  const reported = failure.output.split("\n").some((line) => line.startsWith(prefix));
  if (failure.code === 0 || !reported) {
    throw new Error(`${program} did not report the failed deletion of gen-tests (${failure.code}):\n${failure.output}`);
  }
  return [linked, dangling, `exit ${failure.code}: ${prefix}`].join("\n");
}

try {
  const outputs: string[] = [];
  const genRuns: string[] = [];
  const verifications: string[] = [];
  const rootFiles: string[] = [];

  command("haxe", ["packages/driver/driver.hxml"]);
  outputs.push(compare(process.execPath, ["out/driver/driver.js"]));
  verifications.push(verify(process.execPath, ["out/driver/driver.js"]));
  rootFiles.push(roots(process.execPath, ["out/driver/driver.js"]));
  genRuns.push(genScenarios(process.execPath, ["out/driver/driver.js"]));
  process.stdout.write("haxe-js: CLI comparison and verification passed\n");

  genDriver("ts", "out/driver/ts/gen", ["runtime-import=./runtime", "runtime-emit=.", "package-shell=none"]);
  outputs.push(compare(process.execPath, ["packages/driver/launchers/ts.ts"]));
  verifications.push(verify(process.execPath, ["packages/driver/launchers/ts.ts"]));
  rootFiles.push(roots(process.execPath, ["packages/driver/launchers/ts.ts"]));
  genRuns.push(genScenarios(process.execPath, ["packages/driver/launchers/ts.ts"]));
  process.stdout.write("ts: CLI comparison passed\n");

  genDriver("kotlin", "out/driver/kotlin/gen", ["runtime-import=boring.runtime", "runtime-emit=runtime"]);
  command("kotlinc", ["-nowarn", ...sources("out/driver/kotlin/gen", "kt"),
    "packages/driver/launchers/KotlinMain.kt", "-include-runtime", "-d", "out/driver/kotlin/driver.jar"]);
  outputs.push(compare("java", ["-cp", "out/driver/kotlin/driver.jar", "driver.KotlinMainKt"]));
  verifications.push(verify("java", ["-cp", "out/driver/kotlin/driver.jar", "driver.KotlinMainKt"]));
  rootFiles.push(roots("java", ["-cp", "out/driver/kotlin/driver.jar", "driver.KotlinMainKt"]));
  genRuns.push(genScenarios("java", ["-cp", "out/driver/kotlin/driver.jar", "driver.KotlinMainKt"]));
  process.stdout.write("kotlin: CLI comparison passed\n");

  genDriver("rust", "out/driver/rust/gen", ["runtime-import=crate::runtime", "runtime-emit=runtime", "package-name=boring-driver", "package-license=MIT"]);
  outputs.push(compare("cargo", ["run", "--quiet", "--manifest-path", "packages/driver/rust-launcher/Cargo.toml", "--"]));
  verifications.push(verify("cargo", ["run", "--quiet", "--manifest-path", "packages/driver/rust-launcher/Cargo.toml", "--"]));
  rootFiles.push(roots("cargo", ["run", "--quiet", "--manifest-path", "packages/driver/rust-launcher/Cargo.toml", "--"]));
  genRuns.push(genScenarios("cargo", ["run", "--quiet", "--manifest-path", "packages/driver/rust-launcher/Cargo.toml", "--"]));
  process.stdout.write("rust: CLI comparison passed\n");

  genDriver("swift", "out/driver/swift/gen", ["runtime-import=@boring/runtime", "runtime-emit=.", "package-shell=none"]);
  const swiftSources = sources("out/driver/swift/gen", "swift").filter((file) => !file.endsWith("/registry_Main.swift"));
  command("swiftc", [...swiftSources,
    "packages/driver/launchers/SwiftMain.swift", "-o", "out/driver/swift/driver"]);
  outputs.push(compare("out/driver/swift/driver", []));
  verifications.push(verify("out/driver/swift/driver", []));
  rootFiles.push(roots("out/driver/swift/driver", []));
  genRuns.push(genScenarios("out/driver/swift/driver", []));
  process.stdout.write("swift: CLI comparison passed\n");

  genDriver("dart", "out/driver/dart/gen", ["runtime-import=@boring/runtime", "runtime-emit=lib"]);
  outputs.push(compare("dart", ["run", "out/driver/dart/gen/lib/driver/main.dart"]));
  verifications.push(verify("dart", ["run", "out/driver/dart/gen/lib/driver/main.dart"]));
  rootFiles.push(roots("dart", ["run", "out/driver/dart/gen/lib/driver/main.dart"]));
  genRuns.push(genScenarios("dart", ["run", "out/driver/dart/gen/lib/driver/main.dart"]));
  process.stdout.write("dart: CLI comparison passed\n");

  for (const output of outputs) {
    if (output !== outputs[0]) throw new Error(`CLI comparison differs by target:\n${outputs.join("\n---\n")}`);
  }
  for (const output of verifications) {
    if (output !== verifications[0]) throw new Error(`CLI verification differs by target:\n${verifications.join("\n---\n")}`);
  }
  for (const contents of rootFiles) {
    if (contents !== rootFiles[0]) throw new Error(`CLI roots differ by target:\n${rootFiles.join("\n---\n")}`);
  }
  for (const output of genRuns) {
    if (output !== genRuns[0]) throw new Error(`CLI gen over gen-tests links and an undeletable gen-tests differs by target:\n${genRuns.join("\n---\n")}`);
  }
  process.stdout.write("The JS and five translated CLIs produced the same comparison, verification, roots file, and gen over gen-tests links and an undeletable gen-tests.\n");
} finally {
  rmSync(fixture, { recursive: true, force: true });
}
