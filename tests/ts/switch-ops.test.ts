import { describe, expect, test } from "bun:test";
import { SwitchOps } from "../../reference/ts/gen-tests/boring/SwitchOps.ts";

describe("variant switch lowering", () => {
  test("supports statement and initializer positions", () => {
    expect(SwitchOps.assign({ tag: "Empty" })).toBe("empty");
    expect(SwitchOps.assign({ tag: "Text", value: "y" })).toBe("text:y");
    expect(SwitchOps.statement({ tag: "Empty" })).toBe("empty");
    expect(SwitchOps.statement({ tag: "Number", value: 3 })).toBe("number:3");
    expect(SwitchOps.initializer({ tag: "Text", value: "x" })).toBe("text:x");
  });

  test("supports default arms", () => {
    expect(SwitchOps.defaulted({ tag: "Empty" })).toBe("empty");
    expect(SwitchOps.defaulted({ tag: "Other" })).toBe("fallback");
  });

  test("supports switches inside conditional arms", () => {
    expect(SwitchOps.conditional({ tag: "Empty" }, true)).toBe("fallback");
    expect(SwitchOps.conditional({ tag: "Empty" }, false)).toBe("empty");
    expect(SwitchOps.conditional({ tag: "Number", value: 3 }, false)).toBe("number:3");
    expect(SwitchOps.conditional({ tag: "Text", value: "x" }, false)).toBe("text:x");
  });
});
