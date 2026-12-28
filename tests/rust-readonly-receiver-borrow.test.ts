import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";
import { compileWithBrbr } from "./support/brbr-compile";

/**
 * Read-only place receivers (`.length` and `&self` methods such as
 * SortedMap/SortedSet `has`/`get`/`size`/`keyAt`/`valueAt`) must borrow
 * the field in place without cloning the whole container, while still
 * preserving the clone in a scoped block when an argument expression can
 * mutate or re-enter a RefCell-borrowed receiver. (ReadOnlyReceiverBorrow)
 */

const root = path.resolve(import.meta.dir, "..");
const fixtureRoot = path.join(root, "tests/fixtures/rust-readonly-receiver-borrow");
const samplesRoot = path.join(root, "samples");

function makeScratch(tag: string): string {
  const dir = path.join(root, "out", "readonly-receiver-borrow", tag + "-" + randomUUID());
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

function generate(out: string): void {
  const run = compileWithBrbr({
    sourceRoots: [fixtureRoot, samplesRoot],
    packages: ["probe"],
    target: "rust",
    outDir: out,
    defines: ["runtime-import=crate::runtime", "runtime-emit=runtime", "rust-package-name=generated"],
  });
  expect(run.exitCode, run.stderr + run.stdout).toBe(0);
}

function appendTestTarget(out: string, name: string, source: string): void {
  fs.mkdirSync(path.join(out, "tests"), { recursive: true });
  fs.writeFileSync(path.join(out, "tests", name + ".rs"), source);
  fs.appendFileSync(
    path.join(out, "Cargo.toml"),
    '\n[[test]]\nname = "' + name + '"\npath = "tests/' + name + '.rs"\n',
  );
}

function cargoTest(out: string): { status: number; output: string } {
  const run = Bun.spawnSync(["cargo", "test", "--quiet"], { cwd: out, stdout: "pipe", stderr: "pipe" });
  return { status: run.exitCode, output: run.stdout.toString() + run.stderr.toString() };
}

function sliceFn(src: string, startMarker: string, endMarker?: string): string {
  const start = src.indexOf(startMarker);
  expect(start, "missing marker: " + startMarker).toBeGreaterThanOrEqual(0);
  if (!endMarker) return src.slice(start);
  const end = src.indexOf(endMarker, start + startMarker.length);
  return end >= 0 ? src.slice(start, end) : src.slice(start);
}

test("owned field .length, read-only sorted table methods, and Display do not clone receiver", () => {
  const out = makeScratch("shape");
  generate(out);
  const src = fs.readFileSync(path.join(out, "src", "probe", "read_only_receiver_borrow.rs"), "utf8");
  const totalBody = sliceFn(src, "fn total_length", "fn table_summary");
  expect(totalBody).not.toMatch(/\.clone\(\)\.len\(/);
  expect(src).not.toMatch(/\.clone\(\)\.(has|size|key_at|value_at)\(/);

  // tableSummary's get(key) must not clone `table`.
  const summaryBody = sliceFn(src, "fn table_summary", "fn bump_and_key");
  expect(summaryBody).not.toMatch(/\.clone\(\)\.get\(/);

  // lookupWithMutatingArg hoists the mutating argument before borrowing self.table.
  const lookupBody = sliceFn(src, "fn lookup_with_mutating_arg", "fn lookup_with_escaped_root");
  expect(lookupBody).toContain("{ let __arg_hoist_0 = self.bump_and_key(); self.table.get(&__arg_hoist_0) }");

  // Escaped root hoists the mutating call; callback borrows cb mutably inside the call.
  const escapedBody = sliceFn(src, "fn lookup_with_escaped_root", "fn lookup_with_callback");
  expect(escapedBody).toContain("{ let __arg_hoist_0 = BorrowHelper::mutate(self); self.table.get(&__arg_hoist_0) }");

  const cbBody = sliceFn(src, "fn lookup_with_callback", "fn nested_sub_expr_length");
  expect(cbBody).toContain("self.table.get(&({");

  const nestedBody = sliceFn(src, "fn nested_sub_expr_length", "fn map_lookup_with_mutating_arg");
  expect(nestedBody).toContain("ReadOnlyReceiverBorrow::pick_array(self.record_items.clone()).len() as i32");

  const mapLookupBody = sliceFn(src, "fn map_lookup_with_mutating_arg", "fn paren_lookup_with_mutating_arg");
  expect(mapLookupBody).toContain("{ let __arg_hoist_0 = self.bump_and_key(); self.table.has(&__arg_hoist_0) }");
  expect(mapLookupBody).toContain("{ let __arg_hoist_0 = self.bump_and_key(); self.table.get(&__arg_hoist_0) }");

  // Parenthesized receiver with mutating arg also hoists the argument before borrowing self.table.
  const parenLookupBody = sliceFn(src, "fn paren_lookup_with_mutating_arg", "fn opt_lookup_with_mutating_arg");
  expect(parenLookupBody).toContain("{ let __arg_hoist_0 = self.bump_and_key(); self.table.get(&__arg_hoist_0) }");

  // Nullable SortedMap receiver with mutating arg clones the Option before calling .get().
  const optLookupBody = sliceFn(src, "fn opt_lookup_with_mutating_arg", "fn opt_holder_lookup_with_mutating_arg");
  expect(optLookupBody).toContain("(match self.opt_table.clone() { Some(v) => v, None => unreachable!() }).get(&self.bump_and_key())");

  // Nullable intermediate holder with mutating arg clones the inner table before calling .get().
  const optHolderLookupBody = sliceFn(src, "fn opt_holder_lookup_with_mutating_arg", "fn nested_map_to_string");
  expect(optHolderLookupBody).toContain("(match self.opt_holder.clone() { Some(v) => v, None => unreachable!() }).table.clone().get(&self.bump_and_key())");

  // to_string delegates directly to the SortedMap/SortedSet Display impl without cloning per call.
  const nestedMapStrBody = sliceFn(src, "fn nested_map_to_string", "fn reentrant_to_string");
  expect(nestedMapStrBody).toContain("return self.nested_map.to_string();");

  const reentrantStrBody = sliceFn(src, "fn reentrant_to_string", "fn paren_to_string");
  expect(reentrantStrBody).toContain("return self.reentrant_table.to_string();");

  const parenStrBody = sliceFn(src, "fn paren_to_string", "fn to_string");
  expect(parenStrBody).toContain("return self.table.to_string();");

  const toStrBody = sliceFn(src, "fn to_string(&self)", "pub struct AnonStruct_1");
  expect(toStrBody).toContain('return format!("{}{}{}", self.table.to_string(), "|", self.tags.to_string());');
}, 180000);

test("the generated crate with all 6 borrow-safety cases compiles and runs", () => {
  const out = makeScratch("runtime");
  generate(out);
  appendTestTarget(
    out,
    "readonly_receiver_borrow_runtime",
    `use generated::probe::read_only_receiver_borrow::ReadOnlyReceiverBorrow;

#[test]
fn readonly_receivers_and_mutating_arg_work() {
    assert!(ReadOnlyReceiverBorrow::run());
}
`,
  );
  const run = cargoTest(out);
  expect(run.status, run.output).toBe(0);
}, 180000);
