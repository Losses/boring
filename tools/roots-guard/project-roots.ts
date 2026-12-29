import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { join, resolve } from "node:path";

/**
 * The generation lines of one bundle of a project file, as HXML text.
 *
 * Boring's own entry point is boring.json: each bundle takes its module roots
 * from a named source set and the remaining arguments from its haxeArgs. The
 * preferred canonical source is `bun out/driver/driver.js inspect --project
 * <project.json> --json`, which expands `extends`, `excludeTypes`, `defaults`,
 * `targetDefaults`, and structured `rootsPolicy`.
 */

export const REPO_ROOT = resolve(import.meta.dir, "..", "..");

export interface RootsPolicyOnlyIn {
    scope: string;
    module: string;
}

export interface RootsPolicyDormant {
    target: string;
    module: string;
}

export interface RootsPolicy {
    onlyIn?: RootsPolicyOnlyIn[];
    dormant?: RootsPolicyDormant[];
}

export interface ProjectSourceSet {
    packages?: string[];
    types?: string[];
    excludeTypes?: string[];
    resolvedTypes?: string[];
}

export interface ProjectBundle {
    id: string;
    target: string;
    precision?: string;
    sourceSet?: string;
    sourceRoots?: string[];
    haxeArgs?: string[];
    rootsFile?: string;
    resolvedRoots?: string[];
}

export interface ProjectDoc {
    name?: string;
    outRoot?: string;
    sourceRoots: string[];
    haxeArgs?: string[];
    rootsPolicy?: RootsPolicy;
    sourceSets?: Record<string, ProjectSourceSet>;
    bundles: ProjectBundle[];
}

/**
 * Run `bun out/driver/driver.js inspect --project <path> --json` and return
 * the resolved project structure (including `sourceSets.*.resolvedTypes`,
 * `bundles.*.resolvedRoots`, and `rootsPolicy.{onlyIn,dormant}`).
 */
export function inspectProject(path: string = join(REPO_ROOT, "boring.json")): ProjectDoc {
    const driverJs = join(REPO_ROOT, "out", "driver", "driver.js");
    const result = spawnSync("bun", [driverJs, "inspect", "--project", path, "--json"], {
        cwd: REPO_ROOT,
        encoding: "utf8",
        maxBuffer: 64 * 1024 * 1024,
    });
    if(result.error !== undefined) {
        throw new Error("failed to run driver inspect: " + result.error.message);
    }
    if(result.status !== 0) {
        const stderr = (result.stderr ?? "").trim();
        throw new Error("driver inspect exited with code " + String(result.status) + (stderr ? ": " + stderr : ""));
    }
    try {
        return JSON.parse(result.stdout) as ProjectDoc;
    } catch(error) {
        const message = error instanceof Error ? error.message : String(error);
        throw new Error("driver inspect produced invalid JSON: " + message);
    }
}

/** JSONC: legacy fallback when reading raw boring.json directly. */
export function readProject(path: string = join(REPO_ROOT, "boring.json")): ProjectDoc {
    try {
        return inspectProject(path);
    } catch {
        const raw = readFileSync(path, "utf8");
        const json = raw
            .split("\n")
            .filter((line) => !/^\s*\/\//.test(line))
            .join("\n");
        return JSON.parse(json) as ProjectDoc;
    }
}

export function projectBundle(doc: ProjectDoc, id: string): ProjectBundle {
    const bundle = doc.bundles.find((entry) => entry.id === id);
    if(bundle === undefined) {
        throw new Error("boring.json declares no bundle " + JSON.stringify(id));
    }
    return bundle;
}

/**
 * One HXML line per argument pair: a flag followed by a non-flag token is
 * joined, every other token (a module root) stands alone. No value in this
 * project starts with "-", so the mapping is exact.
 */
export function renderArguments(args: string[]): string[] {
    const lines: string[] = [];
    for(let index = 0; index < args.length; index++) {
        const token = args[index] ?? "";
        const next = args[index + 1];
        if(token.startsWith("-") && next !== undefined && next !== "" && !next.startsWith("-")) {
            lines.push(token + " " + next);
            index++;
        } else {
            lines.push(token);
        }
    }
    return lines;
}

export interface RootsLinesOptions {
    /** Output tree; defaults to <outRoot>/<id>/gen. */
    output?: string;
    /** Generated-test tree; defaults to <outRoot>/<id>/gen-tests. */
    testOutput?: string;
}

/** The HXML lines a direct haxe invocation of one bundle needs. */
export function projectRootsLines(id: string, options: RootsLinesOptions = {}, doc: ProjectDoc = inspectProject()): string[] {
    const bundle = projectBundle(doc, id);
    const lines: string[] = [];
    const sourceRoots = bundle.sourceRoots !== undefined && bundle.sourceRoots.length > 0 ? bundle.sourceRoots : doc.sourceRoots;
    for(const root of sourceRoots) lines.push("-cp " + root);
    // Plan.genArgs holds these at their documented defaults before the
    // project's arguments; a direct haxe invocation needs them spelled out.
    if(bundle.target === "ts") lines.push("-D ts-test-runner=bun");
    if(bundle.target === "dart") lines.push("-D dart-test-runner=native");
    if(bundle.target === "swift") lines.push("-D swift-test-runner=native");
    if(doc.haxeArgs !== undefined) lines.push(...renderArguments(doc.haxeArgs));
    if(bundle.haxeArgs !== undefined) lines.push(...renderArguments(bundle.haxeArgs));
    if(bundle.target !== "haxe") {
        const outRoot = doc.outRoot ?? "reference";
        const genDir = options.output ?? join(REPO_ROOT, outRoot, bundle.id, "gen");
        const genTestsDir = options.testOutput ?? join(REPO_ROOT, outRoot, bundle.id, "gen-tests");
        lines.push("-D " + bundle.target + "-output=" + genDir);
        lines.push("-D " + bundle.target + "-test-output=" + genTestsDir);
    }
    if(bundle.precision === "f32") lines.push("-D float-precision=f32");
    if(bundle.resolvedRoots !== undefined && bundle.resolvedRoots.length > 0) {
        for(const type of bundle.resolvedRoots) lines.push(type);
    } else if(bundle.sourceSet !== undefined && bundle.sourceSet !== "") {
        const set = doc.sourceSets === undefined ? undefined : doc.sourceSets[bundle.sourceSet];
        for(const type of set?.resolvedTypes ?? set?.types ?? []) lines.push(type);
    }
    return lines;
}
