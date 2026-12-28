#!/usr/bin/env bun
/**
 * Shared-pass consumption trace for brbr.
 *
 * Compiles `brbr.BrbrCli` from this checkout, emits the authoritative consumer
 * table (`out/shared-module-consumers.json`) directly from
 * `brbr.passes.CommonPasses.consumerRows()`, then runs `brbr` for every target
 * with `-D shared-module-trace=<path>` and asserts that every expected
 * `(pass, target)` pair executed during compilation.
 *
 * Usage: bun tools/registry-guard/trace-check.ts [target ...]
 *
 * Exit status: 0 every expected (module, target) pair appears in the trace;
 * 1 a trace is missing, a compile fails, or a pass is absent; 2 setup error.
 */

import { existsSync, mkdirSync, readFileSync, rmSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { join, resolve } from "node:path";

const repoRoot = resolve(import.meta.dir, "..", "..");
const traceRoot = join(repoRoot, "out", "shared-module-trace");
const consumersPath = join(repoRoot, "out", "shared-module-consumers.json");
const brbrJsPath = join(traceRoot, "brbr.js");

const ALL_TARGETS = ["dart", "kotlin", "rust", "swift", "ts"] as const;
type Target = (typeof ALL_TARGETS)[number];

/** Standard runtime defines each target backend expects when emitting. */
const targetDefines: Record<Target, string[]> = {
    dart: [],
    kotlin: ["runtime-import=boring.runtime", "runtime-emit=runtime"],
    rust: ["runtime-import=crate::runtime", "runtime-emit=runtime"],
    swift: ["runtime-import=@boring/runtime", "runtime-emit=."],
    ts: ["runtime-import=./runtime", "runtime-emit=."],
};

type ConsumerRow = { module: string; targets: string[] };
type ConsumerTable = { modules: ConsumerRow[] };

const requested = process.argv.slice(2).filter((arg) => !arg.startsWith("-"));
const targets: Target[] = requested.length === 0 ? [...ALL_TARGETS] : (requested as Target[]);
for (const target of targets) {
    if (!ALL_TARGETS.includes(target)) {
        console.error("trace-check: unknown target " + target);
        process.exit(2);
    }
}

/** One parsed trace: module -> set of calling classes. */
type Trace = Map<string, Set<string>>;

/** One target's compile result. */
type TargetRun = { trace: Trace; status: number };

/** A registry row that did not appear in a target trace. */
type MissingRow = { module: string; target: Target };

function readTrace(path: string): Trace {
    const trace: Trace = new Map();
    if (!existsSync(path)) {
        return trace;
    }
    for (const line of readFileSync(path, "utf8").split("\n")) {
        if (line.length === 0) continue;
        const tab = line.indexOf("\t");
        if (tab < 0) continue;
        const module = line.slice(0, tab);
        const caller = line.slice(tab + 1);
        const callers = trace.get(module) ?? new Set<string>();
        callers.add(caller);
        trace.set(module, callers);
    }
    return trace;
}

function firstTargetCaller(callers: Set<string> | undefined, target: Target): string | null {
    if (callers === undefined) return null;
    const prefix = target + "compiler.";
    for (const caller of callers) {
        if (caller.startsWith(prefix)) return caller;
    }
    return null;
}

function compileBrbrCli(): void {
    mkdirSync(traceRoot, { recursive: true });
    process.stdout.write("trace-check: building brbr.BrbrCli ... ");
    const result = spawnSync(
        "haxe",
        [
            "-cp", join(repoRoot, "packages/bir/src"),
            "-cp", join(repoRoot, "packages/brbr/src"),
            "-main", "brbr.BrbrCli",
            "-js", brbrJsPath,
        ],
        { cwd: repoRoot, encoding: "utf8" },
    );
    if ((result.status ?? 1) !== 0) {
        process.stdout.write("FAILED\n");
        console.error(((result.stdout ?? "") + (result.stderr ?? "")).trim());
        process.exit(2);
    }
    process.stdout.write("ok\n");
}

function emitConsumersTable(): void {
    rmSync(consumersPath, { force: true });
    const result = spawnSync("node", [brbrJsPath, "--emit-consumers", consumersPath], {
        cwd: repoRoot,
        encoding: "utf8",
    });
    if ((result.status ?? 1) !== 0 || !existsSync(consumersPath)) {
        console.error("trace-check: failed to emit " + consumersPath);
        console.error(((result.stdout ?? "") + (result.stderr ?? "")).trim());
        process.exit(2);
    }
}

function resolveBirInput(target: Target): string | null {
    const candidates = [
        join(repoRoot, "reference", target, `${target}.bir.jsonl`),
        join(repoRoot, "reference", "ts", "ts.bir.jsonl"),
    ];
    for (const candidate of candidates) {
        if (existsSync(candidate)) return candidate;
    }
    return null;
}

function runTarget(target: Target): TargetRun {
    const dir = join(traceRoot, target);
    const outDir = join(dir, "gen");
    mkdirSync(outDir, { recursive: true });
    const tracePath = join(dir, "trace.tsv");
    rmSync(tracePath, { force: true });

    const birInput = resolveBirInput(target);
    if (birInput === null) {
        console.error("trace-check: no BIR input found for " + target + " (run gen:all first)");
        return { trace: new Map(), status: 1 };
    }

    process.stdout.write("trace-check: tracing " + target + " ... ");
    const result = spawnSync(
        "node",
        [
            brbrJsPath,
            "--bir", birInput,
            "--target", target,
            "--out-dir", outDir,
            "-D", "shared-module-trace=" + tracePath,
            "-D", "shared-module-trace-target=" + target,
            ...targetDefines[target].flatMap((d) => ["-D", d]),
        ],
        { cwd: repoRoot, encoding: "utf8" },
    );
    const status = result.status ?? 1;
    if (status !== 0) {
        process.stdout.write("FAILED (" + status + ")\n");
        const output = (result.stdout ?? "") + (result.stderr ?? "");
        const tail = output.trim().split("\n").slice(-8).join("\n");
        if (tail.length > 0) console.error(tail);
    } else {
        process.stdout.write("ok\n");
    }
    return { trace: readTrace(tracePath), status };
}

compileBrbrCli();
emitConsumersTable();

const traces = new Map<Target, Trace>();
let failed = false;
for (const target of targets) {
    const run = runTarget(target);
    traces.set(target, run.trace);
    if (run.status !== 0) failed = true;
}

let table: ConsumerTable;
try {
    table = JSON.parse(readFileSync(consumersPath, "utf8")) as ConsumerTable;
} catch (error) {
    console.error("trace-check: cannot read " + consumersPath + ": " + error);
    process.exit(2);
}

const expected = new Map<Target, Set<string>>();
for (const target of targets) expected.set(target, new Set());

const missing: MissingRow[] = [];

for (const row of table.modules) {
    for (const rawTarget of row.targets) {
        if (!targets.includes(rawTarget as Target)) continue;
        const target = rawTarget as Target;
        expected.get(target)?.add(row.module);
        const callers = traces.get(target)?.get(row.module);
        if (callers === undefined || firstTargetCaller(callers, target) === null) {
            missing.push({ module: row.module, target });
        }
    }
}

const width = 24;
const header = ["module".padEnd(width), ...targets.map((t) => t.padStart(8))].join(" ");
console.log("");
console.log(header);
console.log("-".repeat(header.length));
for (const row of table.modules) {
    const cells = targets.map((target) => {
        if (!expected.get(target)?.has(row.module)) return "-".padStart(8);
        const callers = traces.get(target)?.get(row.module);
        if (callers === undefined) return "MISSING".padStart(8);
        return (firstTargetCaller(callers, target) === null ? "MISSING" : "ok").padStart(8);
    });
    console.log([row.module.padEnd(width), ...cells].join(" "));
}
console.log("");
console.log("ok = " + targets.join("/") + " pipeline executed the shared pass");
console.log("- = the registry does not expect this pass for the target");

if (missing.length > 0 || failed) {
    console.log("");
    for (const item of missing) {
        console.error("trace-check: " + item.target + " never executed shared pass " + item.module);
    }
    process.exit(1);
}

console.log("");
console.log("trace-check: " + table.modules.length + " modules, " + targets.length + " targets, no bypass");
