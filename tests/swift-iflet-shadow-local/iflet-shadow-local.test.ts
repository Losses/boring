import { expect, test } from "bun:test";
import { compileWithBrbr } from "../support/brbr-compile";

/**
 * Regression for the if-let shadowed-local force-unwrap leak
 * (SwiftExpr.hx returnValue). An optional numeric local guarded by
 * 'if (x != null)' lowers to 'if let x = x'; the Swift binding is
 * non-optional inside the branch, so value uses must render bare or
 * through the Float conversion -- never 'x!', which would fail with
 * "cannot force unwrap value of non-optional type".
 *
 * The fixture spans the three site shapes the convergence must cover:
 * a bare return, an arithmetic operand, and a multi-use return.
 */
const root = `${import.meta.dir}/../..`;
const out = Bun.env.BORING_IFLET_SHADOW_OUT ?? `${root}/out/swift-iflet-shadow-local/test-${crypto.randomUUID()}`;
const generated = `${out}/gen`;
const moduleFile = `${generated}/shadow/IfLetShadowLocal.swift`;

test("a shadowed optional local renders bare / Float-converted, never force-unwrapped", async () => {
  await Bun.$`mkdir -p ${out}`;

  const generate = compileWithBrbr({
    sourceRoots: [`${root}/samples`, `${root}/tests/swift-iflet-shadow-local`],
    packages: ["shadow"],
    target: "swift",
    outDir: generated,
    defines: [
      `swift-output=${generated}`,
      "swift-test-runner=native",
      "runtime-import=@boring/runtime",
      "runtime-emit=.",
    ],
  });
  await Bun.write(`${out}/generate.stdout.log`, generate.stdout);
  await Bun.write(`${out}/generate.stderr.log`, generate.stderr);
  expect(
    generate.exitCode,
    `generate: ${generate.stderr || generate.stdout}`,
  ).toBe(0);

  const source = await Bun.file(moduleFile).text();

  // The shadow binding is emitted in every function.
  expect(source, "shadow binding is emitted").toContain("let x: Double = x!");

  // Return site: the shadowed local renders bare.
  expect(source, "return site renders bare").toContain("return x");

  // Operand site: the shadowed local renders bare.
  expect(source, "operand site renders bare").toContain("return x + 1.0");

  // Multi-site: the shadowed local renders bare at both operand uses.
  expect(source, "multi-site renders bare").toContain("return x + x");

  // Discriminator: no force-unwrap is applied to the non-optional shadow at value use sites.
  expect(source, "no force-unwrap on return").not.toContain("return x!");
  expect(source, "no force-unwrap on operand").not.toContain("x! +");
  expect(source, "no force-unwrap on rhs operand").not.toContain("+ x!");
  expect(source, "shadow binding emitted for next").toContain("let next: Int32 = next!");
  expect(source, "no force-unwrap on shadowed Int local next use").not.toContain("let index: Int32 = next!");

  // Generation succeeded above; this proves the generated code typechecks.
  const typecheck = Bun.spawnSync(
    ["swiftc", "-typecheck", moduleFile, `${generated}/Runtime.swift`, `${generated}/TastHelpers.swift`],
    { cwd: root, stdout: "pipe", stderr: "pipe" },
  );
  const diagnostics = typecheck.stderr.toString();
  await Bun.write(`${out}/typecheck.stdout.log`, typecheck.stdout.toString());
  await Bun.write(`${out}/typecheck.stderr.log`, diagnostics);
  await Bun.write(`${out}/typecheck.status`, `${typecheck.exitCode ?? 1}\n`);
  expect(
    diagnostics.split("\n").filter((line) => line.includes(": error:")),
    `swiftc -typecheck: ${diagnostics || "no diagnostics"}`,
  ).toEqual([]);
  expect(typecheck.exitCode, `swiftc -typecheck: ${diagnostics || "no diagnostics"}`).toBe(0);
}, 120_000);

