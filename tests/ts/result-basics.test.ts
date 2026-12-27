import { describe, expect, test } from "bun:test";
import { ResultBasics } from "../../reference/ts/gen/boring/ResultBasics.ts";
import {
  _BoringErr,
  boringCapture,
  getBoringCaptureStack,
  setBoringCaptureStack,
} from "../../reference/ts/gen/runtime.ts";

describe("std.Result TS lowering (ResultBasics)", () => {
  test("Ok/Err local handling and typed BoringResult return", () => {
    expect(ResultBasics.validatePositive(5)).toEqual({ ok: true, value: 5 });
    expect(ResultBasics.validatePositive(-3)).toEqual({ ok: false, error: { tag: "NegativeInput", value: -3 } });
    expect(ResultBasics.validatePositive(101)).toEqual({ ok: false, error: { tag: "TooLarge", value: 101 } });

    expect(ResultBasics.describeLeafResult(ResultBasics.validatePositive(5))).toBe("ok:5");
    expect(ResultBasics.describeLeafResult(ResultBasics.validatePositive(-3))).toBe("neg:-3");
    expect(ResultBasics.describeLeafResult(ResultBasics.validatePositive(101))).toBe("big:101");
  });

  test("same-domain propagate propagation (multi-level)", () => {
    expect(ResultBasics.doublePositive(4)).toEqual({ ok: true, value: 8 });
    expect(ResultBasics.chainSameDomain(4)).toEqual({ ok: true, value: 9 });

    expect(ResultBasics.describeLeafResult(ResultBasics.chainSameDomain(4))).toBe("ok:9");
    expect(ResultBasics.describeLeafResult(ResultBasics.chainSameDomain(-2))).toBe("neg:-2");
  });

  test("cross-domain propagateWith propagation (static, closure, ctor)", () => {
    expect(ResultBasics.outerPipeline(4)).toEqual({ ok: true, value: 90 });
    expect(ResultBasics.outerPipelineClosure(4)).toEqual({ ok: true, value: 90 });
    expect(ResultBasics.outerPipelineCtor(4)).toEqual({ ok: true, value: 90 });

    expect(ResultBasics.describeOuterResult(ResultBasics.outerPipeline(0))).toBe("zero");
    expect(ResultBasics.describeOuterResult(ResultBasics.outerPipeline(-3))).toBe("leaf:neg:-3");
    expect(ResultBasics.describeOuterResult(ResultBasics.outerPipelineClosure(-3))).toBe("leaf:neg:-3");
    expect(ResultBasics.describeOuterResult(ResultBasics.outerPipelineCtor(150))).toBe("leaf:big:150");
  });

  test("nested propagate calls in one function", () => {
    expect(ResultBasics.sumNested(3, 4)).toEqual({ ok: true, value: 11 });
    expect(ResultBasics.describeLeafResult(ResultBasics.sumNested(-1, 4))).toBe("neg:-1");
    expect(ResultBasics.describeLeafResult(ResultBasics.sumNested(3, -5))).toBe("neg:-5");
  });

  test("single-evaluation guarantee for propagate", () => {
    const okEval = ResultBasics.countEvalTry_(10);
    expect(okEval.count).toBe(1);
    expect(okEval.result).toEqual({ ok: true, value: 11 });

    const errEval = ResultBasics.countEvalTry_(-4);
    expect(errEval.count).toBe(1);
    expect(errEval.result).toEqual({ ok: false, error: { tag: "NegativeInput", value: -4 } });
  });

  test("stored and escaping Result materialization", () => {
    const batch = ResultBasics.collectBatch([5, -3, 120, 0]);
    expect(batch.length).toBe(4);
    expect(batch[0]).toEqual({ ok: true, value: 5 });
    expect(batch[1]).toEqual({ ok: false, error: { tag: "NegativeInput", value: -3 } });
    expect(batch[2]).toEqual({ ok: false, error: { tag: "TooLarge", value: 120 } });
    expect(batch[3]).toEqual({ ok: true, value: 0 });

    expect(ResultBasics.localStoredResult(7)).toBe(7);
    expect(ResultBasics.localStoredResult(-3)).toBe(-1);
    expect(ResultBasics.localStoredResult(150)).toBe(-2);
  });

  test("boringCapture captures _BoringErr and rethrows non-_BoringErr bugs untouched", () => {
    expect(getBoringCaptureStack()).toBe(false);
    setBoringCaptureStack(true);
    try {
      expect(getBoringCaptureStack()).toBe(true);
      const err = new _BoringErr({ tag: "NegativeInput", value: -3 }, "ResultBasics.hx:1");
      expect(boringCapture(() => { throw err; })).toEqual({ ok: false, error: err.payload });
    } finally {
      setBoringCaptureStack(false);
    }
    expect(getBoringCaptureStack()).toBe(false);
    expect(() =>
      boringCapture(() => {
        throw new TypeError("boom");
      }),
    ).toThrow(TypeError);
  });

  test("nested error enum switch on Result<T, E> compares tag strings", () => {
    expect(ResultBasics.classifyErrorFromResult(ResultBasics.outerPipeline(2))).toBe("ok:50");
    expect(ResultBasics.classifyErrorFromResult(ResultBasics.outerPipeline(0))).toBe("zero");
    expect(ResultBasics.classifyErrorFromResult(ResultBasics.outerPipeline(-3))).toBe("neg:-3");
    expect(ResultBasics.classifyErrorFromResult(ResultBasics.outerPipeline(150))).toBe("big:150");
  });

  test("return Err(err) inside a switch arm returns Err alongside propagate", () => {
    expect(ResultBasics.rethrowErrFromSwitchWithTry(3, 4)).toEqual({ ok: true, value: 7 });
    expect(ResultBasics.describeLeafResult(ResultBasics.rethrowErrFromSwitchWithTry(-1, 4))).toBe("neg:-1");
    expect(ResultBasics.rethrowErrFromSwitchWithTry(3, -5)).toEqual({
      ok: false,
      error: { tag: "NegativeInput", value: -5 },
    });
  });

  test("return switch returning Ok/Err does not double-wrap", () => {
    expect(ResultBasics.transformViaSwitchReturn(3)).toEqual({ ok: true, value: [3, 6] });
    expect(ResultBasics.unwrapTransformOk(3)).toEqual([3, 6]);
    expect(ResultBasics.unwrapTransformOk(-2)).toEqual([]);
    const negTransform = ResultBasics.transformViaSwitchReturn(-2);
    expect(ResultBasics.describeLeafResult(
      negTransform.ok ? { ok: true, value: negTransform.value.length } : negTransform,
    )).toBe("neg:-2");

    expect(ResultBasics.transformViaSwitchReturnWithTry(3, 5)).toEqual({ ok: true, value: [3, 5] });
    expect(ResultBasics.unwrapTransformWithTryOk(3, 5)).toEqual([3, 5]);
    expect(ResultBasics.unwrapTransformWithTryOk(-1, 5)).toEqual([]);
    expect(ResultBasics.unwrapTransformWithTryOk(3, -4)).toEqual([]);
  });

  test("nested switch and if inside Result switch arm", () => {
    expect(ResultBasics.classifyPositiveViaNestedSwitch(1)).toEqual({ ok: true, value: "one" });
    expect(ResultBasics.classifyPositiveViaNestedSwitch(2)).toEqual({ ok: true, value: "two" });
    expect(ResultBasics.classifyPositiveViaNestedSwitch(9)).toEqual({ ok: true, value: "other" });
    expect(ResultBasics.classifyPositiveViaNestedSwitch(-4)).toEqual({
      ok: false,
      error: { tag: "NegativeInput", value: -4 },
    });

    expect(ResultBasics.classifyPositiveViaIfInSwitch(3)).toEqual({ ok: true, value: "small" });
    expect(ResultBasics.classifyPositiveViaIfInSwitch(42)).toEqual({ ok: true, value: "large" });
    expect(ResultBasics.classifyPositiveViaIfInSwitch(-7)).toEqual({
      ok: false,
      error: { tag: "NegativeInput", value: -7 },
    });
  });
});
