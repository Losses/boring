import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";
import { compileWithBrbr } from "./support/brbr-compile";

/**
 * Piece 2 allocation elision checks:
 * 1. Direct UString field reads passed to `&UStr` params borrow via `.as_ustr()`
 *    without `.to_ustring().as_ustr()`, while keeping `.to_ustring()` when a
 *    RefCell borrow could conflict with a mutating sibling argument.
 * 2. Owned Vec fields passed to constructor/vec boundaries do not double-copy
 *    via `.clone().to_vec()`.
 * 3. Single-use local SortedMap/SortedSet builders consume via `.build()`,
 *    while reused builders and builders declared outside a loop keep
 *    `.clone().build()`.
 */

const root = path.resolve(import.meta.dir, "..");
const fixtureRoot = path.join(root, "tests/haxe/rust-piece2-alloc-elision");
const samplesRoot = path.join(root, "samples");

function makeScratch(tag: string): string {
  const dir = path.join(root, "out", "piece2-alloc-elision", tag + "-" + randomUUID());
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

function generate(out: string): void {
  const run = compileWithBrbr({
    sourceRoots: [fixtureRoot, samplesRoot],
    packages: ["probe"],
    target: "rust",
    outDir: out,
    defines: ["runtime-import=crate::runtime", "runtime-emit=runtime"],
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

test("piece 2 elides to_ustring().as_ustr(), clone().to_vec(), and provably last-use clone().build()", () => {
  const out = makeScratch("shape");
  generate(out);
  const src = fs.readFileSync(path.join(out, "probe", "piece2_alloc_elision.rs"), "utf8");

  // Direct UString field read passed to &UStr must not allocate .to_ustring().as_ustr().
  const readBoxBody = sliceFn(src, "fn piece2_alloc_elision_read_box_text_len", "fn piece2_alloc_elision_build_map_single_use");
  expect(readBoxBody).not.toContain(".to_ustring().as_ustr()");
  expect(readBoxBody).toContain(".as_ustr()");

  const directLenBody = sliceFn(src, "fn direct_text_len", "}");
  expect(directLenBody).not.toContain(".to_ustring().as_ustr()");

  // No double-copy .clone().to_vec() in Holder::snapshot.
  const snapBody = sliceFn(src, "fn snapshot", "fn direct_text_len");
  expect(snapBody).not.toContain(".clone().to_vec()");

  // Single-use local builders consume with .build() without .clone().build().
  const singleMapBody = sliceFn(src, "fn piece2_alloc_elision_build_map_single_use", "fn piece2_alloc_elision_build_set_single_use");
  expect(singleMapBody).not.toContain(".clone().build()");
  expect(singleMapBody).toContain(".build()");

  const singleSetBody = sliceFn(src, "fn piece2_alloc_elision_build_set_single_use", "fn piece2_alloc_elision_build_map_reused");
  expect(singleSetBody).not.toContain(".clone().build()");
  expect(singleSetBody).toContain(".build()");

  // Reused builder must keep .clone().build().
  const reusedMapBody = sliceFn(src, "fn piece2_alloc_elision_build_map_reused", "fn piece2_alloc_elision_build_set_in_loop");
  expect(reusedMapBody).toContain(".clone().build()");

  // Builder declared outside loop and built inside loop must keep .clone().build().
  const loopSetBody = sliceFn(src, "fn piece2_alloc_elision_build_set_in_loop", "fn piece2_alloc_elision_build_set_declared_inside_loop");
  expect(loopSetBody).toContain(".clone().build()");

  // Enclosing TCall receiver referencing builder before build arg must keep .clone().build().
  const putOwnBuildBody = sliceFn(src, "fn piece2_alloc_elision_build_map_put_with_own_build", "fn piece2_alloc_elision_build_map_use_in_catch");
  expect(putOwnBuildBody).toContain(".clone().build()");

  // Non-handle @:dataClass struct lowers without Rc<RefCell> and keeps
  // .to_ustring().as_ustr() across &mut self calls and mutating siblings.
  const valueHolderBody = sliceFn(src, "pub struct ValueHolder", "pub struct Piece2AllocElision");
  expect(valueHolderBody).not.toContain("RefCell");
  expect(valueHolderBody).toContain("pub fn mutate_text(&mut self");
  expect(valueHolderBody).toContain("(self.text).to_ustring().as_ustr()");

  // Builder used in catch after build inside try must keep .clone().build().
  const tryCatchBody = sliceFn(src, "fn piece2_alloc_elision_build_map_use_in_catch", "fn piece2_alloc_elision_run");
  expect(tryCatchBody).toContain(".clone().build()");
}, 180000);

test("piece 2 generated crate compiles and passes runtime checks including RefCell mutating sibling", () => {
  const out = makeScratch("runtime");
  generate(out);
  appendTestTarget(
    out,
    "piece2_alloc_elision_runtime",
    `use generated::probe::piece2_alloc_elision::Piece2AllocElision;

#[test]
fn piece2_alloc_elision_runs() {
    assert!(Piece2AllocElision::piece2_alloc_elision_run());
}
`,
  );
  const run = cargoTest(out);
  expect(run.status, run.output).toBe(0);
}, 180000);
