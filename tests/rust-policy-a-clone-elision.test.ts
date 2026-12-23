import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";
import { compileWithBrbr } from "./support/brbr-compile";

/**
 * Policy Block A regression tests:
 * 1. Projection-chain ReadBorrow: nested projections skip intermediate `.clone()`.
 * 2. Array `Std.string` borrow: owned Vec borrows in place (`let arr = &`), RefCell-backed keeps single clone.
 * 3. Double-clone dedupe: no `.clone().clone()` or `.to_ustring().clone()`.
 */

const root = path.resolve(import.meta.dir, "..");
const fixtureRoot = path.join(root, "tests/fixtures/rust-policy-a-clone-elision");
const samplesRoot = path.join(root, "samples");

function makeScratch(tag: string): string {
  const dir = path.join(root, "out", "policy-a-clone-elision", tag + "-" + randomUUID());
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

test("Policy Block A eliminates intermediate projection clones, array to_string clones, and double clones", () => {
  const out = makeScratch("shape");
  generate(out);
  const src = fs.readFileSync(path.join(out, "src", "probe", "policy_a_clone_elision.rs"), "utf8");

  // 1. No intermediate `.clone().field` anywhere in generated probe.
  expect(src).not.toMatch(/\.clone\(\)\.\w+/);

  // 2. No double-clone `.clone().clone()` or `.to_ustring().clone()` anywhere.
  expect(src).not.toMatch(/\.clone\(\)\)?\.clone\(/);
  expect(src).not.toMatch(/\.to_ustring\(\)\)?\.clone\(/);
  expect(src).not.toMatch(/\.to_vec\(\)\)?\.clone\(/);

  // 3. Nested projections on @:dataClass and Rc<RefCell> handle.
  const segBody = sliceFn(src, "fn policy_a_clone_elision_segment_background", "pub fn policy_a_clone_elision_decision_start");
  expect(segBody).toContain("segment.span.paint.background");

  const decBody = sliceFn(src, "fn policy_a_clone_elision_decision_start", "pub fn policy_a_clone_elision_owned_array_to_string");
  expect(decBody).toContain("decision.range.start");
  expect(decBody).not.toContain(".clone()");

  const nestedBody = sliceFn(src, "fn nested_range_start", "pub fn reentrant_array_to_string");
  expect(nestedBody).toContain("this.borrow().nested.range.start");
  expect(nestedBody).not.toContain(".clone()");

  // 4. Owned array Std.string borrows in place; RefCell array keeps single clone.
  const ownedArrBody = sliceFn(src, "fn policy_a_clone_elision_owned_array_to_string", "pub fn policy_a_clone_elision_static_paint");
  expect(ownedArrBody).toMatch(/let arr = &/);
  expect(ownedArrBody).not.toContain(".clone()");

  const reentrantArrBody = sliceFn(src, "fn reentrant_array_to_string", "pub fn policy_a_clone_elision_segment_background");
  expect(reentrantArrBody).toMatch(/let arr = .*\.clone\(\);/);
  expect(reentrantArrBody).not.toMatch(/let arr = &/);

  // 5. Static LazyLock read does not double-clone.
  const staticPaintBody = sliceFn(src, "fn policy_a_clone_elision_static_paint", "pub fn policy_a_clone_elision_static_range_start");
  expect(staticPaintBody).not.toMatch(/\.clone\(\)\)?\.clone\(/);

  const staticRangeBody = sliceFn(src, "fn policy_a_clone_elision_static_range_start", "pub fn policy_a_clone_elision_consume_pair");
  expect(staticRangeBody).not.toContain(".clone()");

  // 6. Adversarial nested non-Copy & nullable leaves clone at the leaf (no E0382).
  const multiLeafBody = sliceFn(src, "fn policy_a_clone_elision_multi_level_non_copy_leaves", "pub fn policy_a_clone_elision_multi_level_nullable_non_copy_leaf");
  expect(multiLeafBody).toContain("(x.mid.map_leaf).clone()");
  expect(multiLeafBody).toContain("(x.mid.items1).to_vec()");
  expect(multiLeafBody).toContain("(x.mid.items2).to_vec()");

  const optLeafBody = sliceFn(src, "fn policy_a_clone_elision_multi_level_nullable_non_copy_leaf", "pub fn policy_a_clone_elision_nested_containers_to_string");
  expect(optLeafBody).toContain("let first = (x.mid.opt_items).clone();");
  expect(optLeafBody).toContain("let second = (x.mid.opt_items).clone();");

  // 7. Adversarial nested containers Std.string borrow in place.
  const nestedStrBody = sliceFn(src, "fn policy_a_clone_elision_nested_containers_to_string", "pub fn policy_a_clone_elision_literal_element_non_copy_read");
  expect(nestedStrBody).toContain("let arr = &matrix;");
  expect(nestedStrBody).toContain("let arr = &arr[i];");
  expect(nestedStrBody).toContain("let __tbl = &m;");
  expect(nestedStrBody).toContain("let arr = &__tbl.value_at(i);");

  // 8. Adversarial nested Rc<RefCell<...>> chain clones the leaf.
  const nestedRcBody = sliceFn(src, "fn nested_rc_non_copy_leaf", "pub fn reentrant_array_to_string");
  expect(nestedRcBody).toContain(".non_copy_leaf).clone()");

  // 9. Adversarial array-literal element read still clones non-Copy element.
  const litElemBody = sliceFn(src, "fn policy_a_clone_elision_literal_element_non_copy_read", "pub fn policy_a_clone_elision_run");
  expect(litElemBody).toContain("vec![");
  expect(litElemBody).toContain(".clone()");
}, 180000);

test("Policy Block A generated crate compiles and passes runtime checks", () => {
  const out = makeScratch("runtime");
  generate(out);
  appendTestTarget(
    out,
    "policy_a_clone_elision_runtime",
    `use generated::probe::policy_a_clone_elision::PolicyACloneElision;

#[test]
fn policy_a_runtime_ok() {
    assert!(PolicyACloneElision::run());
}
`,
  );
  const run = cargoTest(out);
  expect(run.status, run.output).toBe(0);
}, 180000);
