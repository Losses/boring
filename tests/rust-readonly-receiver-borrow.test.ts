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

  // lookupWithMutatingArg calls this.bumpAndKey() in its argument, so it must clone in a scoped block.
  const lookupBody = sliceFn(src, "fn lookup_with_mutating_arg", "fn lookup_with_escaped_root");
  expect(lookupBody).toMatch(/\.clone\(\); __recv \}\.get\(/);

  // Escaped root, callback arg, and aliased locals must all clone in a scoped block.
  const escapedBody = sliceFn(src, "fn lookup_with_escaped_root", "fn lookup_with_callback");
  expect(escapedBody).toMatch(/\.clone\(\); __recv \}\.get\(/);

  const cbBody = sliceFn(src, "fn lookup_with_callback", "fn nested_sub_expr_length");
  expect(cbBody).toMatch(/\.clone\(\); __recv \}\.get\(/);

  const nestedBody = sliceFn(src, "fn nested_sub_expr_length", "fn map_lookup_with_mutating_arg");
  expect(nestedBody).toMatch(/pick_array\(&\(?\{ let __handle_read = \(?this\.borrow\(\)\.record_items\)?\.clone\(\); __handle_read \}\)?\)\.len\(\)/);

  const mapLookupBody = sliceFn(src, "fn map_lookup_with_mutating_arg", "fn paren_lookup_with_mutating_arg");
  expect(mapLookupBody).toMatch(/\.clone\(\); __recv \}\.has\(/);
  expect(mapLookupBody).toMatch(/\.clone\(\); __recv \}\.get\(/);

  // Parenthesized receiver with mutating arg must clone in a scoped block.
  const parenLookupBody = sliceFn(src, "fn paren_lookup_with_mutating_arg", "fn opt_lookup_with_mutating_arg");
  expect(parenLookupBody).toMatch(/\{ let __recv = .*\.clone\(\)\)?; __recv \}\.get\(/);

  // Nullable SortedMap receiver with mutating arg must drop Ref guard before matching.
  const optLookupBody = sliceFn(src, "fn opt_lookup_with_mutating_arg", "fn opt_holder_lookup_with_mutating_arg");
  expect(optLookupBody).toMatch(/match &\(\{ let __handle_read = this\.borrow\(\)\.opt_table\.clone\(\); __handle_read \}\) \{ Some\(ref __v\) => __v\.get\(/);

  // Nullable intermediate holder with mutating arg must drop Ref guard before matching.
  const optHolderLookupBody = sliceFn(src, "fn opt_holder_lookup_with_mutating_arg", "fn nested_map_to_string");
  expect(optHolderLookupBody).toMatch(/\(match \(\{ let __handle_read = this\.borrow\(\)\.opt_holder\.clone\(\); __handle_read \}\) \{ Some\(ref __v\) => __v\.table\.clone\(\), None => unreachable!\(\) \}\)\.get\(/);

  // Nested Std.string on SortedMap<Int, SortedSet<Int>> must compile and run without shadowing.
  const nestedMapStrBody = sliceFn(src, "fn nested_map_to_string", "fn reentrant_to_string");
  expect(nestedMapStrBody).not.toMatch(/\.clone\(\)\.(size|key_at|value_at|at)\(/);
  expect(nestedMapStrBody).toMatch(/let __tbl = .*\.clone\(\);/);

  // Re-entrant Std.string on a RefCell-borrowed SortedMap must keep one clone before the loop (no & borrow across loop).
  const reentrantStrBody = sliceFn(src, "fn reentrant_to_string", "fn paren_to_string");
  expect(reentrantStrBody).not.toMatch(/\.clone\(\)\.(size|key_at|value_at|at)\(/);
  expect(reentrantStrBody).toMatch(/let __tbl = .*\.clone\(\);/);
  expect(reentrantStrBody).not.toMatch(/let __tbl = &/);

  // Parenthesized Std.string((this.table)) must also keep the single clone before the loop.
  const parenStrBody = sliceFn(src, "fn paren_to_string", "fn to_string");
  expect(parenStrBody).not.toMatch(/\.clone\(\)\.(size|key_at|value_at|at)\(/);
  expect(parenStrBody).toMatch(/let __tbl = .*\.clone\(\);/);
  expect(parenStrBody).not.toMatch(/let __tbl = &/);

  const aliasedBody = sliceFn(src, "fn lookup_with_aliased_locals", "pub(crate) fn pick_array");
  expect(aliasedBody).toMatch(/\.clone\(\); __recv \}\.get\(/);

  // Plain owned SortedMap parameter (no RefCell borrow) moves/borrows in place with zero clone.
  const ownedStrBody = sliceFn(src, "fn owned_map_to_string", "pub fn run");
  expect(ownedStrBody).toMatch(/let __tbl = (?:&|m;)/);
  expect(ownedStrBody).not.toMatch(/\.clone\(\)/);

  // Display / to_string on RefCell-borrowed SortedMap / SortedSet must not clone per call.
  const toStrBody = sliceFn(src, "fn to_string(this: &Rc<RefCell<ReadOnlyReceiverBorrow>>)", "pub struct AnonStruct_1");
  expect(toStrBody).not.toMatch(/\.clone\(\)\.(size|key_at|value_at|at)\(/);
  expect(toStrBody).toMatch(/let __tbl = .*\.clone\(\);/);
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
