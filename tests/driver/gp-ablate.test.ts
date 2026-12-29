import { afterEach, expect, test } from "bun:test";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const entry = resolve("out/driver/driver.js");
const dirs: string[] = [];

afterEach(() => {
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

function makeProject() {
  const dir = mkdtempSync(join(tmpdir(), "boring-gp-ablate-"));
  dirs.push(dir);
  mkdirSync(join(dir, "src"), { recursive: true });
  writeFileSync(join(dir, "boring.json"), JSON.stringify({
    outRoot: "out",
    resultsDir: "out/results",
    baseline: "ts-app",
    sourceRoots: ["src"],
    bundles: [
      { id: "ts-app", target: "ts", haxeArgs: ["demo.Main"] },
    ],
  }));
  return dir;
}

function makeFakeBin(dir: string, name: string, script: string): string {
  const path = join(dir, name);
  writeFileSync(path, `#!/usr/bin/env bash\n${script}\n`);
  chmodSync(path, 0o755);
  return path;
}

test("gp-ablate pure helpers quote args and build brbr pipeline arms", () => {
  const out = mkdtempSync(join(tmpdir(), "boring-gp-ablate-hx-"));
  dirs.push(out);
  const hxFile = join(out, "TestGpAblate.hx");
  writeFileSync(hxFile, `
import driver.Config;
import driver.GpAblate;
class TestGpAblate {
  static function main() {
    var quoted = GpAblate.shellQuote("a'b c");
    var arm = GpAblate.buildBrbrArm(
      "/bin/boring-typer",
      ["--cp", "src", "--emit-bir-jsonl", "out/app.bir.jsonl"],
      "/bin/brbr",
      ["--bir", "out/app.bir.jsonl", "--target", "ts", "-D", "ts_coerce_ablate=Role"],
      "echo compile-ok"
    );
    var p = Config.parse('{"outRoot":"out","resultsDir":"out/results","baseline":"ts-app","sourceRoots":["src"],"bundles":[{"id":"ts-app","target":"ts"}]}', "/p/boring.json", "/p");
    var found = GpAblate.findBundle(p, "ts-app");
    var missing = GpAblate.findBundle(p, "nope");
    std.Console.log("quoted=" + quoted);
    std.Console.log("arm=" + arm);
    std.Console.log("found=" + (found != null ? found.id : "null"));
    std.Console.log("missing=" + (missing != null ? missing.id : "null"));
  }
}
`);
  const jsFile = join(out, "test-gp-ablate.js");
  const build = Bun.spawnSync(
    ["haxe", "-cp", "packages/driver/src", "-cp", "packages/registry/src", "-cp", "samples", "-cp", out, "-main", "TestGpAblate", "-js", jsFile],
    { stdout: "pipe", stderr: "pipe" },
  );
  expect(build.exitCode, build.stderr.toString()).toBe(0);
  const result = Bun.spawnSync([process.execPath, jsFile], { stdout: "pipe", stderr: "pipe" });
  const stdout = result.stdout.toString();
  const stderr = result.stderr.toString();
  expect(result.exitCode, stderr).toBe(0);
  expect(stdout).toContain("quoted='a'\\''b c'");
  expect(stdout).toContain("'/bin/boring-typer' '--cp' 'src' '--emit-bir-jsonl' 'out/app.bir.jsonl' && '/bin/brbr' '--bir' 'out/app.bir.jsonl' '--target' 'ts' '-D' 'ts_coerce_ablate=Role' && echo compile-ok");
  expect(stdout).toContain("found=ts-app");
  expect(stdout).toContain("missing=null");
});

test("gp-ablate runs two-arm brbr ablation using BORING_TYPER_BIN and BORING_BRBR_BIN", () => {
  const dir = makeProject();
  const typerBin = makeFakeBin(dir, "fake-typer", 'echo "typer:$*"; exit 0');
  const brbrBin = makeFakeBin(
    dir,
    "fake-brbr",
    'echo "brbr:$*"; if [[ "$*" == *"ts_coerce_ablate=Role"* ]]; then echo "missing coercion Role" >&2; exit 2; fi; exit 0',
  );

  const result = Bun.spawnSync(
    [
      process.execPath,
      entry,
      "gp-ablate",
      "ts-app",
      "--define",
      "ts_coerce_ablate=Role",
      "--expect",
      "missing coercion Role",
      "--project",
      join(dir, "boring.json"),
    ],
    {
      cwd: dir,
      env: { ...process.env, BORING_TYPER_BIN: typerBin, BORING_BRBR_BIN: brbrBin },
      stdout: "pipe",
      stderr: "pipe",
    },
  );
  const output = result.stdout.toString() + result.stderr.toString();
  expect(result.exitCode, output).toBe(0);
  expect(output).toContain("GP-ABLATE: pass");
  expect(output).toContain("arm A rc=0  arm B rc=2");
  expect(output).toContain(typerBin);
  expect(output).toContain(brbrBin);
  const statusTsv = readFileSync(join(dir, "out/.gp-cache/ablate-status.tsv"), "utf8");
  expect(statusTsv).toContain("gp-ablate:normal\tok\tts-app\t0\tdefine=(none)");
  expect(statusTsv).toContain("gp-ablate:ablated\tok\tts-app\t2\tdefine=ts_coerce_ablate=Role");
});
