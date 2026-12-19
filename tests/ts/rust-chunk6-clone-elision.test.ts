import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";

/**
 * Chunk 6 AST/SemanticPolicy-driven clone elimination regression tests:
 * 1. Non-mutating loop subject borrow (`let _g1 = &plan.lines;` / `&line.cells;`).
 * 2. Read-only array element borrow (`let x = &arr[i];`).
 * 3. Dead owned local last-use move (`.push(x)`, generic `return x`).
 * 4. Loop-carried variable safety (variable declared outside loop MUST still clone inside loop).
 * 5. No `.clone().clone()` double clones.
 */

const root = path.resolve(import.meta.dir, "../..");

function makeScratch(tag: string): string {
  const dir = path.join(root, "out", "chunk6-clone-elision", tag + "-" + randomUUID());
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

const probeHaxe = `package probe;

@:dataClass
class Cell {
  public final value:Int;
  public final label:String;
  public function new(value:Int, label:String) {
    this.value = value;
    this.label = label;
  }
}

@:dataClass
class Line {
  public final cells:Array<Cell>;
  public function new(cells:Array<Cell>) {
    this.cells = cells;
  }
}

@:dataClass
class Plan {
  public final lines:Array<Line>;
  public function new(lines:Array<Line>) {
    this.lines = lines;
  }
}

@:dataClass
class Bag {
  public final items:Array<Int>;
  public function new(items:Array<Int>) {
    this.items = items;
  }
}

class Chunk6CloneElision {
  public static function sumCells(plan:Plan):Int {
    var total = 0;
    for (line in plan.lines) {
      var i = 0;
      while (i < line.cells.length) {
        var cell = line.cells[i];
        i++;
        total += cell.value;
      }
    }
    return total;
  }

  public static function readOnlyLabels(labels:Array<String>):Int {
    var total = 0;
    var i = 0;
    while (i < labels.length) {
      var s = labels[i];
      i++;
      total += s.length;
    }
    return total;
  }

  public static function pushDeadLocal(a:String, b:String):Array<String> {
    var out:Array<String> = [];
    var tmp = a + ":" + b;
    out.push(tmp);
    return out;
  }

  public static function genericReturnLocal<T>(block:Void->T):T {
    var result = block();
    return result;
  }

  public static function loopCarriedClone(n:Int, prefix:String):Array<String> {
    var out:Array<String> = [];
    var shared = prefix + "!";
    var i = 0;
    while (i < n) {
      out.push(shared);
      i++;
    }
    return out;
  }

  public static function nestedFieldPush(arr:Array<Bag>):Int {
    var i = 0;
    var total = 0;
    while (i < arr.length) {
      var v = arr[i];
      v.items.push(1);
      total += v.items.length;
      i++;
    }
    return total;
  }

  static function mutateBagArray(arr:Array<Bag>):Void {
    arr.push(new Bag([99]));
  }

  public static function mutateRootWhileElemLive(arr:Array<Bag>):Int {
    var v = arr[0];
    mutateBagArray(arr);
    return v.items.length;
  }
}
`;

const rustTest = `
use chunk6_probe::probe::chunk6_clone_elision::{Bag, Cell, Chunk6CloneElision, Line, Plan};
use chunk6_probe::runtime::u_string::UString;
use std::cell::RefCell;
use std::rc::Rc;

#[test]
fn chunk6_runtime_behavior() {
    let plan = Plan {
        lines: vec![
            Line { cells: vec![Cell { value: 2, label: UString::from("a") }, Cell { value: 5, label: UString::from("b") }] },
            Line { cells: vec![Cell { value: 11, label: UString::from("c") }] },
        ],
    };
    assert_eq!(Chunk6CloneElision::chunk6_clone_elision_sum_cells(&plan), 18);

    let labels = vec![UString::from("hi"), UString::from("world")];
    assert_eq!(Chunk6CloneElision::chunk6_clone_elision_read_only_labels(&labels), 7);

    let pushed = Chunk6CloneElision::chunk6_clone_elision_push_dead_local(UString::from("x").as_ustr(), UString::from("y").as_ustr());
    assert_eq!(pushed.len(), 1);
    assert_eq!(pushed[0].to_string(), "x:y");

    let ret = Chunk6CloneElision::chunk6_clone_elision_generic_return_local(Rc::new(RefCell::new(|| UString::from("ok"))));
    assert_eq!(ret.to_string(), "ok");

    let carried = Chunk6CloneElision::chunk6_clone_elision_loop_carried_clone(3, UString::from("tag").as_ustr());
    assert_eq!(carried.len(), 3);
    assert_eq!(carried[0].to_string(), "tag!");
    assert_eq!(carried[2].to_string(), "tag!");

    let mut bags = vec![Bag { items: vec![1, 2] }, Bag { items: vec![3] }];
    assert_eq!(Chunk6CloneElision::chunk6_clone_elision_nested_field_push(&mut bags), 5);

    let mut bags2 = vec![Bag { items: vec![10, 20] }];
    assert_eq!(Chunk6CloneElision::chunk6_clone_elision_mutate_root_while_elem_live(&mut bags2), 2);
}
`;

test("Chunk 6 eliminates loop subject/element clones, moves dead locals, preserves loop-carried clones, and avoids double clones", () => {
  const dir = makeScratch("run");
  const srcDir = path.join(dir, "src", "probe");
  const outDir = path.join(dir, "gen");
  fs.mkdirSync(srcDir, { recursive: true });
  fs.mkdirSync(outDir, { recursive: true });
  fs.writeFileSync(path.join(srcDir, "Chunk6CloneElision.hx"), probeHaxe);

  const hxml = [
    "-cp", path.join(dir, "src"),
    "-cp", path.join(root, "samples"),
    "-lib", "reflaxe",
    "-lib", "boring",
    "-cp", path.join(root, "packages/compiler/reflaxe/rust/std-shadow"),
    "-cp", path.join(root, "packages/compiler/reflaxe/rust"),
    "--macro", "haxe.macro.Compiler.addGlobalMetadata('probe', '@:build(std.RecordMember.build())')",
    "--macro", `Intercept.run(["${path.join(dir, "src")}"])`,
    "--macro", "rustcompiler.Compiler.use()",
    "-D", "runtime-import=crate::runtime",
    "-D", "runtime-emit=runtime",
    "-D", "package-name=chunk6-probe",
    "-D", "package-license=MIT",
    "-D", "rust-output=" + outDir,
    "probe.Chunk6CloneElision",
  ];
  const gen = Bun.spawnSync(["haxe", ...hxml], { cwd: root, stdout: "pipe", stderr: "pipe" });
  expect(gen.exitCode, gen.stderr.toString()).toBe(0);

  const rs = fs.readFileSync(path.join(outDir, "probe", "chunk6_clone_elision.rs"), "utf8");
  expect(rs).not.toMatch(/\.clone\(\)\)?\.clone\(/);

  // Generic return moves the fresh owned local directly without cloning.
  const genericStart = rs.indexOf("fn chunk6_clone_elision_generic_return_local");
  expect(genericStart).toBeGreaterThanOrEqual(0);
  const genericSlice = rs.slice(genericStart, rs.indexOf("}", genericStart) + 1);
  expect(genericSlice).toContain("return result;");
  expect(genericSlice).not.toContain("result.clone()");

  // Dead local pushed into Vec moves directly without cloning.
  const pushStart = rs.indexOf("fn chunk6_clone_elision_push_dead_local");
  expect(pushStart).toBeGreaterThanOrEqual(0);
  const pushSlice = rs.slice(pushStart, rs.indexOf("return out;", pushStart) + 12);
  expect(pushSlice).toContain("out.push(tmp);");

  // Loop-carried variable declared outside the loop MUST still clone on push.
  const carriedStart = rs.indexOf("fn chunk6_clone_elision_loop_carried_clone");
  expect(carriedStart).toBeGreaterThanOrEqual(0);
  const carriedSlice = rs.slice(carriedStart, rs.indexOf("return out;", carriedStart) + 12);
  expect(carriedSlice).toContain("shared.clone()");

  // Non-mutating loop subject and read-only element borrow in place without cloning.
  const sumStart = rs.indexOf("fn chunk6_clone_elision_sum_cells");
  expect(sumStart).toBeGreaterThanOrEqual(0);
  const sumSlice = rs.slice(sumStart, rs.indexOf("return total;", sumStart) + 14);
  expect(sumSlice).toMatch(/let _g\d+ = &plan\.lines;/);
  expect(sumSlice).toContain("let cell = &line.cells[");

  // Mutating a nested field on an array element must NOT borrow it as &T.
  const nestedStart = rs.indexOf("fn chunk6_clone_elision_nested_field_push");
  expect(nestedStart).toBeGreaterThanOrEqual(0);
  const nestedSlice = rs.slice(nestedStart, rs.indexOf("return total;", nestedStart) + 14);
  expect(nestedSlice).not.toContain("let v = &arr[");
  expect(nestedSlice).not.toContain("let mut v = &arr[");

  // Passing the backing array to another call while an element is live must NOT borrow it.
  const mutRootStart = rs.indexOf("fn chunk6_clone_elision_mutate_root_while_elem_live");
  expect(mutRootStart).toBeGreaterThanOrEqual(0);
  const mutRootSlice = rs.slice(mutRootStart, rs.indexOf("}", mutRootStart) + 1);
  expect(mutRootSlice).not.toContain("let v = &arr[");

  // Compile and execute the generated Rust crate.
  fs.mkdirSync(path.join(outDir, "tests"), { recursive: true });
  fs.writeFileSync(path.join(outDir, "tests", "chunk6.rs"), rustTest);
  fs.appendFileSync(
    path.join(outDir, "Cargo.toml"),
    '\n[[test]]\nname = "chunk6"\npath = "tests/chunk6.rs"\n',
  );
  const cargo = Bun.spawnSync(["cargo", "test", "--quiet"], { cwd: outDir, stdout: "pipe", stderr: "pipe" });
  expect(cargo.exitCode, cargo.stdout.toString() + cargo.stderr.toString()).toBe(0);
}, 60_000);
