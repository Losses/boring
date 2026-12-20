#!/usr/bin/env bun
/**
 * Parity checker comparing an OCaml Haxe oracle JSONL file against a
 * `packages/typer` JSONL output file.
 *
 * Usage:
 *   bun packages/typer/oracle/parity_check.ts <oracle.jsonl> <candidate.jsonl> [--max-diffs N] [--json]
 */

import { readFileSync } from "node:fs";

interface TypeParam {
  name: string;
  constraints: string[];
}

interface TypeRef {
  path: string;
  params: string[];
}

interface ArgRecord {
  name: string;
  opt: boolean;
  type: string;
}

interface LocalRecord {
  name: string;
  type: string;
}

interface ExprSummary {
  hasExpr: boolean;
  nodeCount: number;
  returnCount: number;
  returnTypes: string[];
  throwCount: number;
  throwTypes: string[];
  callCount: number;
  callTypes: string[];
  binopTypes?: string[];
  switchCount: number;
  switchSubjectTypes: string[];
  tryCount: number;
  hasDynamicExpr: boolean;
  hasCastExpr: boolean;
  kindCounts: Record<string, number>;
}

interface ClassFieldRecord {
  name: string;
  kind: "var" | "method";
  isPublic: boolean;
  isStatic: boolean;
  isFinal: boolean;
  isExtern: boolean;
  isConstructor: boolean;
  type: string;
  meta: string[];
  hasInit?: boolean;
  initType?: string;
  args?: ArgRecord[];
  ret?: string;
  locals?: LocalRecord[];
  exprSummary?: ExprSummary;
}

interface EnumCtorRecord {
  name: string;
  index: number;
  args: ArgRecord[];
}

interface TypeRecord {
  schemaVersion: number;
  module: string;
  name: string;
  path: string;
  kind: "class" | "interface" | "enum" | "typedef" | "abstract";
  isPrivate: boolean;
  typeParams: TypeParam[];
  meta: {
    flags: string[];
    all: string[];
    dataClass: boolean;
    valueType: boolean;
    extension: boolean;
    topLevel: boolean;
    sharedHandle: boolean;
    sealed: boolean;
  };
  isExtern?: boolean;
  isFinal?: boolean;
  isAbstract?: boolean;
  isAbstractImpl?: boolean;
  abstractOf?: string | null;
  superClass?: TypeRef | null;
  interfaces?: TypeRef[];
  constructor?: ClassFieldRecord | null;
  fields?: ClassFieldRecord[];
  statics?: ClassFieldRecord[];
  constructs?: EnumCtorRecord[];
  type?: string;
  underlying?: string;
  from?: string[];
  to?: string[];
  fromFieldCount?: number;
  toFieldCount?: number;
  implPath?: string | null;
}

interface Ratio {
  matched: number;
  total: number;
}

interface DiffEntry {
  category:
    | "module"
    | "type"
    | "super"
    | "field"
    | "arg"
    | "ret"
    | "local"
    | "expr"
    | "enumCtor"
    | "typedef"
    | "abstract";
  path: string;
  member?: string;
  expected: string;
  actual: string;
}

function loadJsonl(filePath: string): TypeRecord[] {
  const raw = readFileSync(filePath, "utf8");
  const records: TypeRecord[] = [];
  for (const line of raw.split("\n")) {
    const trimmed = line.trim();
    if (!trimmed) continue;
    records.push(JSON.parse(trimmed) as TypeRecord);
  }
  return records;
}

function typeKey(r: TypeRecord): string {
  return `${r.kind}:${r.path}`;
}

function pct(r: Ratio): string {
  if (r.total === 0) return "100.00% (0/0)";
  return `${((r.matched / r.total) * 100).toFixed(2)}% (${r.matched}/${r.total})`;
}

function arrEq(a: string[] | undefined, b: string[] | undefined): boolean {
  const x = a ?? [];
  const y = b ?? [];
  if (x.length !== y.length) return false;
  for (let i = 0; i < x.length; i++) {
    if (x[i] !== y[i]) return false;
  }
  return true;
}

function fmtRef(ref: TypeRef | null | undefined): string {
  if (!ref) return "null";
  return ref.params.length > 0 ? `${ref.path}<${ref.params.join(", ")}>` : ref.path;
}

function compare(oraclePath: string, candidatePath: string, maxDiffs: number) {
  const oracle = loadJsonl(oraclePath);
  const candidate = loadJsonl(candidatePath);

  const oracleModules = new Set(oracle.map((r) => r.module));
  const candModules = new Set(candidate.map((r) => r.module));

  const oracleMap = new Map<string, TypeRecord>();
  for (const r of oracle) oracleMap.set(typeKey(r), r);
  const candMap = new Map<string, TypeRecord>();
  for (const r of candidate) candMap.set(typeKey(r), r);

  const stats = {
    modules: { matched: 0, total: oracleModules.size } as Ratio,
    types: { matched: 0, total: oracle.length } as Ratio,
    supers: { matched: 0, total: 0 } as Ratio,
    fields: { matched: 0, total: 0 } as Ratio,
    fieldTypes: { matched: 0, total: 0 } as Ratio,
    args: { matched: 0, total: 0 } as Ratio,
    rets: { matched: 0, total: 0 } as Ratio,
    locals: { matched: 0, total: 0 } as Ratio,
    userLocals: { matched: 0, total: 0 } as Ratio,
    sourceLocals: { matched: 0, total: 0 } as Ratio,
    exprReturns: { matched: 0, total: 0 } as Ratio,
    exprThrows: { matched: 0, total: 0 } as Ratio,
    exprCalls: { matched: 0, total: 0 } as Ratio,
    exprBinops: { matched: 0, total: 0 } as Ratio,
    exprSwitches: { matched: 0, total: 0 } as Ratio,
    enumCtors: { matched: 0, total: 0 } as Ratio,
    typedefs: { matched: 0, total: 0 } as Ratio,
    abstracts: { matched: 0, total: 0 } as Ratio,
  };

  const diffs: DiffEntry[] = [];
  const pushDiff = (d: DiffEntry) => {
    if (diffs.length < maxDiffs) diffs.push(d);
  };

  for (const m of oracleModules) {
    if (candModules.has(m)) {
      stats.modules.matched++;
    } else {
      pushDiff({ category: "module", path: m, expected: "present", actual: "missing" });
    }
  }

  for (const [key, o] of oracleMap.entries()) {
    const c = candMap.get(key);
    if (!c) {
      pushDiff({ category: "type", path: key, expected: "present", actual: "missing" });
      continue;
    }
    stats.types.matched++;

    if (o.kind === "class" || o.kind === "interface") {
      stats.supers.total++;
      const oSup = fmtRef(o.superClass);
      const cSup = fmtRef(c.superClass);
      if (oSup === cSup) {
        stats.supers.matched++;
      } else {
        pushDiff({ category: "super", path: o.path, expected: oSup, actual: cSup });
      }

      const checkFieldList = (
        oList: ClassFieldRecord[],
        cList: ClassFieldRecord[],
        scope: string,
      ) => {
        const cByName = new Map(cList.map((f) => [f.name, f]));
        for (const ofld of oList) {
          stats.fields.total++;
          const cfld = cByName.get(ofld.name);
          if (!cfld) {
            pushDiff({
              category: "field",
              path: o.path,
              member: `${scope}.${ofld.name}`,
              expected: `${ofld.kind}: ${ofld.type}`,
              actual: "missing",
            });
            continue;
          }
          stats.fields.matched++;
          stats.fieldTypes.total++;
          if (ofld.kind === cfld.kind && ofld.type === cfld.type) {
            stats.fieldTypes.matched++;
          } else {
            pushDiff({
              category: "field",
              path: o.path,
              member: `${scope}.${ofld.name}`,
              expected: `${ofld.kind}: ${ofld.type}`,
              actual: `${cfld.kind}: ${cfld.type}`,
            });
          }

          if (ofld.kind === "method") {
            const oArgs = ofld.args ?? [];
            const cArgs = cfld.args ?? [];
            for (let i = 0; i < oArgs.length; i++) {
              stats.args.total++;
              const oa = oArgs[i];
              const ca = cArgs[i];
              if (ca && oa.name === ca.name && oa.opt === ca.opt && oa.type === ca.type) {
                stats.args.matched++;
              } else {
                pushDiff({
                  category: "arg",
                  path: o.path,
                  member: `${scope}.${ofld.name}[${i}]`,
                  expected: `${oa.opt ? "?" : ""}${oa.name}: ${oa.type}`,
                  actual: ca ? `${ca.opt ? "?" : ""}${ca.name}: ${ca.type}` : "missing",
                });
              }
            }

            stats.rets.total++;
            if (ofld.ret === cfld.ret) {
              stats.rets.matched++;
            } else {
              pushDiff({
                category: "ret",
                path: o.path,
                member: `${scope}.${ofld.name}`,
                expected: ofld.ret ?? "Void",
                actual: cfld.ret ?? "Void",
              });
            }

            const oLocals = ofld.locals ?? [];
            const cLocalBag = new Map<string, number>();
            for (const l of cfld.locals ?? []) {
              const lk = `${l.name}:${l.type}`;
              cLocalBag.set(lk, (cLocalBag.get(lk) ?? 0) + 1);
            }
            for (const l of oLocals) {
              stats.locals.total++;
              const isUser = l.name !== "`" && !l.name.startsWith("`");
              const isSource =
                isUser &&
                l.type !== "haxe.Int32" &&
                l.type !== "haxe.Int64" &&
                l.type !== "haxe._Int64.__Int64";
              if (isUser) stats.userLocals.total++;
              if (isSource) stats.sourceLocals.total++;
              const lk = `${l.name}:${l.type}`;
              const cnt = cLocalBag.get(lk) ?? 0;
              if (cnt > 0) {
                stats.locals.matched++;
                if (isUser) stats.userLocals.matched++;
                if (isSource) stats.sourceLocals.matched++;
                cLocalBag.set(lk, cnt - 1);
              } else {
                pushDiff({
                  category: "local",
                  path: o.path,
                  member: `${scope}.${ofld.name}`,
                  expected: lk,
                  actual: "missing/type-mismatch",
                });
              }
            }

            if (ofld.exprSummary && ofld.exprSummary.hasExpr) {
              const oes = ofld.exprSummary;
              const ces = cfld.exprSummary;
              stats.exprReturns.total++;
              if (ces && arrEq(oes.returnTypes, ces.returnTypes)) {
                stats.exprReturns.matched++;
              } else {
                pushDiff({
                  category: "expr",
                  path: o.path,
                  member: `${scope}.${ofld.name}.returnTypes`,
                  expected: JSON.stringify(oes.returnTypes),
                  actual: JSON.stringify(ces?.returnTypes ?? []),
                });
              }

              stats.exprThrows.total++;
              if (ces && arrEq(oes.throwTypes, ces.throwTypes)) {
                stats.exprThrows.matched++;
              } else {
                pushDiff({
                  category: "expr",
                  path: o.path,
                  member: `${scope}.${ofld.name}.throwTypes`,
                  expected: JSON.stringify(oes.throwTypes),
                  actual: JSON.stringify(ces?.throwTypes ?? []),
                });
              }

              stats.exprCalls.total++;
              if (ces && arrEq(oes.callTypes, ces.callTypes)) {
                stats.exprCalls.matched++;
              } else {
                pushDiff({
                  category: "expr",
                  path: o.path,
                  member: `${scope}.${ofld.name}.callTypes`,
                  expected: JSON.stringify(oes.callTypes),
                  actual: JSON.stringify(ces?.callTypes ?? []),
                });
              }

              if (oes.binopTypes !== undefined) {
                stats.exprBinops.total++;
                if (ces && arrEq(oes.binopTypes, ces.binopTypes)) {
                  stats.exprBinops.matched++;
                } else {
                  pushDiff({
                    category: "expr",
                    path: o.path,
                    member: `${scope}.${ofld.name}.binopTypes`,
                    expected: JSON.stringify(oes.binopTypes),
                    actual: JSON.stringify(ces?.binopTypes ?? []),
                  });
                }
              }

              stats.exprSwitches.total++;
              if (ces && arrEq(oes.switchSubjectTypes, ces.switchSubjectTypes)) {
                stats.exprSwitches.matched++;
              } else {
                pushDiff({
                  category: "expr",
                  path: o.path,
                  member: `${scope}.${ofld.name}.switchSubjectTypes`,
                  expected: JSON.stringify(oes.switchSubjectTypes),
                  actual: JSON.stringify(ces?.switchSubjectTypes ?? []),
                });
              }
            }
          }
        }
      };

      if (o.constructor) {
        checkFieldList([o.constructor], c.constructor ? [c.constructor] : [], "ctor");
      }
      checkFieldList(o.fields ?? [], c.fields ?? [], "inst");
      checkFieldList(o.statics ?? [], c.statics ?? [], "stat");
    } else if (o.kind === "enum") {
      const cByName = new Map((c.constructs ?? []).map((ct) => [ct.name, ct]));
      for (const oct of o.constructs ?? []) {
        stats.enumCtors.total++;
        const cct = cByName.get(oct.name);
        const oSig = `${oct.index}(${oct.args.map((a) => `${a.opt ? "?" : ""}${a.name}:${a.type}`).join(",")})`;
        const cSig = cct
          ? `${cct.index}(${cct.args.map((a) => `${a.opt ? "?" : ""}${a.name}:${a.type}`).join(",")})`
          : "missing";
        if (oSig === cSig) {
          stats.enumCtors.matched++;
        } else {
          pushDiff({
            category: "enumCtor",
            path: o.path,
            member: oct.name,
            expected: oSig,
            actual: cSig,
          });
        }
      }
    } else if (o.kind === "typedef") {
      stats.typedefs.total++;
      if (o.type === c.type) {
        stats.typedefs.matched++;
      } else {
        pushDiff({
          category: "typedef",
          path: o.path,
          expected: o.type ?? "",
          actual: c.type ?? "",
        });
      }
    } else if (o.kind === "abstract") {
      stats.abstracts.total++;
      const ok =
        o.underlying === c.underlying &&
        arrEq(o.from, c.from) &&
        arrEq(o.to, c.to);
      if (ok) {
        stats.abstracts.matched++;
      } else {
        pushDiff({
          category: "abstract",
          path: o.path,
          expected: `${o.underlying} from=[${(o.from ?? []).join(",")}] to=[${(o.to ?? []).join(",")}]`,
          actual: `${c.underlying} from=[${(c.from ?? []).join(",")}] to=[${(c.to ?? []).join(",")}]`,
        });
      }
    }
  }

  return {
    oraclePath,
    candidatePath,
    extraCandidateTypes: candidate.filter((r) => !oracleMap.has(typeKey(r))).length,
    stats,
    diffs,
  };
}

const args = process.argv.slice(2);
let jsonOut = false;
let maxDiffs = 50;
const positional: string[] = [];

for (let i = 0; i < args.length; i++) {
  if (args[i] === "--json") {
    jsonOut = true;
  } else if (args[i] === "--max-diffs" && args[i + 1]) {
    maxDiffs = Number(args[++i]);
  } else {
    positional.push(args[i]);
  }
}

if (positional.length < 2) {
  console.error("Usage: bun parity_check.ts <oracle.jsonl> <candidate.jsonl> [--max-diffs N] [--json]");
  process.exit(2);
}

const result = compare(positional[0], positional[1], maxDiffs);

if (jsonOut) {
  console.log(JSON.stringify(result, null, 2));
} else {
  const s = result.stats;
  console.log(`Oracle:    ${result.oraclePath}`);
  console.log(`Candidate: ${result.candidatePath}`);
  console.log(`Extra candidate types: ${result.extraCandidateTypes}`);
  console.log("--- Parity Summary ---");
  console.log(`  Modules:             ${pct(s.modules)}`);
  console.log(`  Types:               ${pct(s.types)}`);
  console.log(`  SuperClasses:        ${pct(s.supers)}`);
  console.log(`  Fields (present):    ${pct(s.fields)}`);
  console.log(`  Field types:         ${pct(s.fieldTypes)}`);
  console.log(`  Method args:         ${pct(s.args)}`);
  console.log(`  Method return types: ${pct(s.rets)}`);
  console.log(`  Locals (name:type):  ${pct(s.locals)}`);
  console.log(`  User locals:         ${pct(s.userLocals)}`);
  console.log(`  Source locals:       ${pct(s.sourceLocals)}`);
  console.log(`  Expr returnTypes:    ${pct(s.exprReturns)}`);
  console.log(`  Expr throwTypes:     ${pct(s.exprThrows)}`);
  console.log(`  Expr callTypes:      ${pct(s.exprCalls)}`);
  console.log(`  Expr binopTypes:     ${pct(s.exprBinops)}`);
  console.log(`  Expr switchSubjects: ${pct(s.exprSwitches)}`);
  console.log(`  Enum constructors:   ${pct(s.enumCtors)}`);
  console.log(`  Typedefs:            ${pct(s.typedefs)}`);
  console.log(`  Abstracts:           ${pct(s.abstracts)}`);
  if (result.diffs.length > 0) {
    console.log(`--- Sample Diffs (showing ${result.diffs.length}, cap ${maxDiffs}) ---`);
    for (const d of result.diffs) {
      const loc = d.member ? `${d.path}.${d.member}` : d.path;
      console.log(`  [${d.category}] ${loc}: expected=${d.expected} actual=${d.actual}`);
    }
  }
}

const allExact = Object.values(result.stats).every((r) => r.matched === r.total);
process.exit(allExact ? 0 : 1);
