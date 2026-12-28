import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";

export type BrbrTarget = "ts" | "dart" | "kotlin" | "swift" | "rust";

export interface BrbrCompileOptions {
  sourceRoots: string[];
  packages?: string[];
  types?: string[];
  excludes?: string[];
  target: BrbrTarget;
  outDir: string;
  defines?: string[];
}

export interface BrbrCompileResult {
  ok: boolean;
  birPath: string;
  outDir: string;
  stdout: string;
  stderr: string;
  exitCode: number;
}

interface ToolchainCache {
  cacheDir: string;
  typerRunner: string;
  brbrJs: string;
}

const repoRoot = resolve(import.meta.dir, "../..");

let cachedToolchain: ToolchainCache | null = null;
let exitHookRegistered = false;

function cleanupCache(): void {
  if (cachedToolchain === null) return;
  const dir = cachedToolchain.cacheDir;
  cachedToolchain = null;
  try {
    rmSync(dir, { recursive: true, force: true });
  } catch {
    // Best-effort cleanup on process exit.
  }
}

function writeTyperRunner(runnerPath: string, typerJsPath: string): void {
  const source = `import * as fs from "node:fs";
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
  addChar(c: number) {
    this.parts.push(c >= 0 && c <= 0x10ffff ? String.fromCodePoint(c) : String.fromCharCode(c));
  }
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

await import(${JSON.stringify(typerJsPath)});
`;
  writeFileSync(runnerPath, source, "utf8");
}

function ensureToolchain(): ToolchainCache {
  if (cachedToolchain !== null) return cachedToolchain;

  const cacheDir = mkdtempSync(join(tmpdir(), "boring-brbr-toolchain-"));
  const typerJs = join(cacheDir, "typer.js");
  const brbrJs = join(cacheDir, "brbr.js");
  const typerRunner = join(cacheDir, "run-typer.ts");

  try {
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
    if (buildTyper.exitCode !== 0) {
      throw new Error(
        `failed to compile typer.js (exit ${buildTyper.exitCode}): ${buildTyper.stdout.toString()}${buildTyper.stderr.toString()}`,
      );
    }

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
    if (buildBrbr.exitCode !== 0) {
      throw new Error(
        `failed to compile brbr.js (exit ${buildBrbr.exitCode}): ${buildBrbr.stdout.toString()}${buildBrbr.stderr.toString()}`,
      );
    }

    writeTyperRunner(typerRunner, typerJs);

    cachedToolchain = { cacheDir, typerRunner, brbrJs };
    if (!exitHookRegistered) {
      exitHookRegistered = true;
      process.once("exit", cleanupCache);
    }
    return cachedToolchain;
  } catch (err) {
    rmSync(cacheDir, { recursive: true, force: true });
    throw err;
  }
}

export function compileWithBrbr(opts: BrbrCompileOptions): BrbrCompileResult {
  const outDir = resolve(opts.outDir);
  const sourceRoots = opts.sourceRoots.map((root) => resolve(root));
  const birPath = join(dirname(outDir), `${opts.target}.bir.jsonl`);
  mkdirSync(dirname(birPath), { recursive: true });
  mkdirSync(outDir, { recursive: true });

  if (existsSync(birPath)) {
    rmSync(birPath, { force: true });
  }

  const toolchain = ensureToolchain();

  const typerArgs: string[] = [];
  for (const root of sourceRoots) {
    typerArgs.push("--cp", root);
  }
  if (opts.packages !== undefined && opts.packages.length > 0) {
    typerArgs.push("--packages", opts.packages.join(","));
  }
  if (opts.types !== undefined && opts.types.length > 0) {
    typerArgs.push("--types", opts.types.join(","));
  }
  const defaultRepoSamplesProbes = [
    "StaticStateInvalidProbe",
    "StdNullStringProbes",
    "StdStringProbes",
    "StringConvProbes",
  ];
  const samplesRoot = resolve(repoRoot, "samples");
  const excludes = opts.excludes !== undefined
    ? opts.excludes
    : (sourceRoots.includes(samplesRoot) ? defaultRepoSamplesProbes : []);
  for (const ex of excludes) {
    typerArgs.push("--exclude", ex);
  }
  if (opts.defines !== undefined) {
    for (const define of opts.defines) {
      typerArgs.push("-D", define);
    }
  }
  typerArgs.push("--emit-bir-jsonl", birPath);

  const typerRun = Bun.spawnSync([process.execPath, toolchain.typerRunner, ...typerArgs], {
    cwd: repoRoot,
    stdout: "pipe",
    stderr: "pipe",
  });
  const typerStdout = typerRun.stdout.toString();
  const typerStderr = typerRun.stderr.toString();
  if (typerRun.exitCode !== 0) {
    return {
      ok: false,
      birPath,
      outDir,
      stdout: typerStdout,
      stderr: typerStderr,
      exitCode: typerRun.exitCode,
    };
  }

  const brbrArgs: string[] = [
    "--bir", birPath,
    "--target", opts.target,
    "--out-dir", outDir,
  ];
  for (const root of sourceRoots) {
    brbrArgs.push("--source-root", root);
  }
  if (opts.defines !== undefined) {
    for (const define of opts.defines) {
      brbrArgs.push("-D", define);
    }
  }

  const brbrRun = Bun.spawnSync([process.execPath, toolchain.brbrJs, ...brbrArgs], {
    cwd: repoRoot,
    stdout: "pipe",
    stderr: "pipe",
  });
  const stdout = typerStdout + brbrRun.stdout.toString();
  const stderr = typerStderr + brbrRun.stderr.toString();
  return {
    ok: brbrRun.exitCode === 0,
    birPath,
    outDir,
    stdout,
    stderr,
    exitCode: brbrRun.exitCode,
  };
}
