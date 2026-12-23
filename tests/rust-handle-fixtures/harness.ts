import { existsSync, readdirSync, mkdirSync, readFileSync, writeFileSync, rmSync } from "node:fs";
import { join, resolve, dirname } from "node:path";
import { spawnSync } from "node:child_process";
import { compileWithBrbr } from "../support/brbr-compile";

const REPO_ROOT = dirname(dirname(import.meta.dir));
const FIXTURE_DIR = join(REPO_ROOT, "samples", "rusthandlefixtures");
const OUT_ROOT = join(REPO_ROOT, "out", "rust-handle-fixtures");

const CONSTRUCTS: Record<string, string> = {
  EscapingSelfForward: "escaping-self-forward",
  ChainedNewForward: "chained-new-forward",
  SelfRewrap: "self-receiver",
  NewReceiver: "new-receiver",
  OwnedParam: "owned-param",
  BorrowedParam: "borrowed-param",
  HandleFieldRead: "field-read",
  HandleFieldWrite: "field-write",
  ChainedCall: "chained-call",
  ReturnHandle: "return-handle",
  NullableHandle: "nullable",
  ClosureCapture: "closure",
  InterfaceDispatch: "interface-dispatch",
  StaticMutable: "static-mutable",
  CollectionHandle: "collection",
  AliasIdentity: "alias-identity",
  MultiFieldChain: "multi-field-chain",
  HandleParamChain: "param-chain",
  OrConditionCountdown: "or-condition-countdown",
  NonSharedEscapingForward: "non-shared-escaping-forward",
};

const GOLDEN_PATTERNS: Array<{ category: string; pattern: RegExp; desc: string }> = [
  { category: "SELF_REWRAP", pattern: /Rc::new\s*\(\s*RefCell::new\s*\(\s*self\b/, desc: "Rc::new(RefCell::new(self.clone()))" },
  { category: "SEND_SYNC", pattern: /Send\s*\+\s*Sync/, desc: "Send + Sync trait bound" },
  { category: "MUT_SELF", pattern: /&\s*mut\s+self\b/, desc: "&mut self receiver" },
  { category: "SELF_RC_RECEIVER", pattern: /self:\s*&Rc/, desc: "self: &Rc receiver" },
  { category: "IMPL_RC", pattern: /impl\s+Rc</, desc: "impl Rc< inherent impl" },
];

function fixtureNames(): string[] {
  return readdirSync(FIXTURE_DIR).filter((f) => f.endsWith(".hx")).map((f) => f.replace(/\.hx$/, "")).sort();
}

function allGeneratedRs(genDir: string): string {
  const out: string[] = [];
  const walk = (dir: string) => {
    for (const e of readdirSync(dir, { withFileTypes: true })) {
      const p = join(dir, e.name);
      if (e.isDirectory()) walk(p);
      else if (e.name.endsWith(".rs")) out.push(readFileSync(p, "utf8"));
    }
  };
  const srcDir = join(genDir, "src", "rusthandlefixtures");
  const fallbackDir = join(genDir, "rusthandlefixtures");
  if (existsSync(srcDir)) walk(srcDir);
  else if (existsSync(fallbackDir)) walk(fallbackDir);
  return out.join("\n");
}

function parseCargoErrors(stderr: string): Array<{ code: string; rule: string }> {
  const res: Array<{ code: string; rule: string }> = [];
  for (const m of stderr.matchAll(/error\[(E\d+)\]:\s*([^\n]*)/g)) {
    res.push({ code: m[1], rule: m[2].trim() });
  }
  return res;
}

function runFixture(name: string): any {
  const genDir = join(OUT_ROOT, name.toLowerCase() + "-gen");
  rmSync(genDir, { recursive: true, force: true });
  mkdirSync(genDir, { recursive: true });

  const gen = compileWithBrbr({
    sourceRoots: [
      join(REPO_ROOT, "samples"),
      join(REPO_ROOT, "samples/haxe"),
      join(REPO_ROOT, "packages/registry/src"),
      join(REPO_ROOT, "packages/driver/src"),
    ],
    packages: ["rusthandlefixtures." + name],
    target: "rust",
    outDir: genDir,
    defines: [
      "runtime-import=crate::runtime",
      "runtime-emit=runtime",
      "rust-package-name=rusthandlefixtures-" + name.toLowerCase(),
      "package-license=MIT",
    ],
  });
  if (!gen.ok || gen.exitCode !== 0) {
    return {
      fixture: name,
      construct: CONSTRUCTS[name] ?? "unknown",
      compile: "gen-error",
      cargoErrors: [],
      fingerprints: ["GEN_ERROR|brbr-exit-" + gen.exitCode + "|" + name],
      genStderr: (gen.stderr || gen.stdout).trim().slice(0, 400),
    };
  }

  const rustText = allGeneratedRs(genDir);
  const fingerprints: string[] = [];
  for (const g of GOLDEN_PATTERNS) {
    if (g.pattern.test(rustText)) fingerprints.push(g.category + "|" + g.desc + "|" + name);
  }

  const manifest = join(genDir, "Cargo.toml");
  if (!readFileSync(manifest, "utf8").includes("[workspace]")) {
    writeFileSync(manifest, readFileSync(manifest, "utf8") + "\n[workspace]\n");
  }
  const check = spawnSync("cargo", ["check", "--manifest-path", manifest], { cwd: REPO_ROOT, encoding: "utf8" });
  if (check.error) {
    throw new Error("cargo is not executable on PATH: " + check.error.message);
  }
  const cargoErrors = check.status === 0 ? [] : parseCargoErrors(check.stderr ?? "");
  for (const e of cargoErrors) fingerprints.push(e.code + "|" + e.rule + "|" + name);
  if (cargoErrors.length === 0 && fingerprints.length === 0) fingerprints.push("OK|-|" + name);

  return {
    fixture: name,
    construct: CONSTRUCTS[name] ?? "unknown",
    compile: cargoErrors.length === 0 && check.status === 0 ? "ok" : "error",
    cargoErrors: cargoErrors.map((e) => e.code),
    fingerprints,
  };
}

function runAll(): any[] {
  const records: any[] = [];
  for (const name of fixtureNames()) {
    const rec = runFixture(name);
    records.push(rec);
    const flags = rec.fingerprints.filter((f) => !f.startsWith("OK|")).join(" ; ");
    console.log(rec.fixture + "\t" + rec.construct + "\t" + rec.compile + "\t" + (flags || "-"));
  }
  return records;
}

function readRecords(path: string): any[] {
  return readFileSync(path, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l));
}

function writeJsonl(records: any[], outPath: string): void {
  mkdirSync(dirname(resolve(outPath)), { recursive: true });
  writeFileSync(outPath, records.map((r) => JSON.stringify(r)).join("\n") + "\n");
}

function fingerprintSet(records: any[]): Set<string> {
  const s = new Set<string>();
  for (const r of records) for (const f of r.fingerprints) s.add(f);
  return s;
}

function main(): void {
  const args = process.argv.slice(2);
  const mode = args[0];
  if (mode === "run" || mode === "baseline") {
    const i = args.indexOf("--out");
    const outPath = i >= 0 ? args[i + 1] : join(OUT_ROOT, "reports", "current.jsonl");
    const records = runAll();
    writeJsonl(records, outPath);
    console.log("wrote " + records.length + " records -> " + outPath);
    return;
  }
  if (mode === "diff") {
    const basePath = args[1];
    const curPath = args[2];
    if (!basePath || !curPath) { console.error("usage: harness.ts diff BASE CUR"); process.exit(2); }
    const base = fingerprintSet(readRecords(basePath));
    const cur = fingerprintSet(readRecords(curPath));
    const lines: string[] = [];
    for (const f of [...cur].sort()) lines.push((base.has(f) ? "unchanged" : "new") + "\t" + f);
    for (const f of [...base].sort()) if (!cur.has(f)) lines.push("disappeared\t" + f);
    console.log(lines.join("\n"));
    return;
  }
  console.error("usage: harness.ts run|baseline|diff");
  process.exit(2);
}

main();
