import { describe, expect, test } from "bun:test";
import { ResultBasics } from "../../reference/ts/gen/boring/ResultBasics.ts";
import {
  _BoringErr,
  boringCapture,
  getBoringCaptureStack,
  setBoringCaptureStack,
} from "../../reference/ts/gen/runtime.ts";

describe("std.Result zero-allocation TS lowering (ResultBasics)", () => {
  test("Ok/Err local handling and zero-allocation happy-path return", () => {
    const val = ResultBasics.validatePositive(5);
    expect(typeof val).toBe("number");
    expect(val).toBe(5);

    expect(ResultBasics.describeLeafResult(boringCapture(() => ResultBasics.validatePositive(5)))).toBe("ok:5");
    expect(ResultBasics.describeLeafResult(boringCapture(() => ResultBasics.validatePositive(-3)))).toBe("neg:-3");
    expect(ResultBasics.describeLeafResult(boringCapture(() => ResultBasics.validatePositive(101)))).toBe("big:101");
  });

  test("same-domain propagate propagation (multi-level)", () => {
    const doubled = ResultBasics.doublePositive(4);
    expect(typeof doubled).toBe("number");
    expect(doubled).toBe(8);

    const chained = ResultBasics.chainSameDomain(4);
    expect(typeof chained).toBe("number");
    expect(chained).toBe(9);

    expect(ResultBasics.describeLeafResult(boringCapture(() => ResultBasics.chainSameDomain(4)))).toBe("ok:9");
    expect(ResultBasics.describeLeafResult(boringCapture(() => ResultBasics.chainSameDomain(-2)))).toBe("neg:-2");
  });

  test("cross-domain propagateWith propagation (static, closure, ctor)", () => {
    expect(ResultBasics.outerPipeline(4)).toBe(90);
    expect(ResultBasics.outerPipelineClosure(4)).toBe(90);
    expect(ResultBasics.outerPipelineCtor(4)).toBe(90);

    expect(ResultBasics.describeOuterResult(boringCapture(() => ResultBasics.outerPipeline(0)))).toBe("zero");
    expect(ResultBasics.describeOuterResult(boringCapture(() => ResultBasics.outerPipeline(-3)))).toBe("leaf:neg:-3");
    expect(ResultBasics.describeOuterResult(boringCapture(() => ResultBasics.outerPipelineClosure(-3)))).toBe("leaf:neg:-3");
    expect(ResultBasics.describeOuterResult(boringCapture(() => ResultBasics.outerPipelineCtor(150)))).toBe("leaf:big:150");
  });

  test("nested propagate calls in one function", () => {
    expect(ResultBasics.sumNested(3, 4)).toBe(11);
    expect(ResultBasics.describeLeafResult(boringCapture(() => ResultBasics.sumNested(-1, 4)))).toBe("neg:-1");
    expect(ResultBasics.describeLeafResult(boringCapture(() => ResultBasics.sumNested(3, -5)))).toBe("neg:-5");
  });

  test("single-evaluation guarantee for propagate", () => {
    const okEval = ResultBasics.countEvalTry_(10);
    expect(okEval.count).toBe(1);
    expect(okEval.result).toEqual({ ok: true, value: 11 });

    const errEval = ResultBasics.countEvalTry_(-4);
    expect(errEval.count).toBe(1);
    expect(errEval.result).toEqual({ ok: false, error: { kind: "NegativeInput", value: -4 } });
  });

  test("stored and escaping Result materialization", () => {
    const batch = ResultBasics.collectBatch([5, -3, 120, 0]);
    expect(batch.length).toBe(4);
    expect(batch[0]).toEqual({ ok: true, value: 5 });
    expect(batch[1]).toEqual({ ok: false, error: { kind: "NegativeInput", value: -3 } });
    expect(batch[2]).toEqual({ ok: false, error: { kind: "TooLarge", value: 120 } });
    expect(batch[3]).toEqual({ ok: true, value: 0 });

    expect(ResultBasics.localStoredResult(7)).toBe(7);
    expect(ResultBasics.localStoredResult(-3)).toBe(-1);
    expect(ResultBasics.localStoredResult(150)).toBe(-2);
  });

  test("_BoringErr origin, cross-domain trail, and runtime stack capture toggle", () => {
    expect(getBoringCaptureStack()).toBe(false);

    let caughtLeaf: unknown;
    try {
      ResultBasics.validatePositive(-3);
    } catch (ex) {
      caughtLeaf = ex;
    }
    expect(caughtLeaf).toBeInstanceOf(_BoringErr);
    const leafErr = caughtLeaf as _BoringErr;
    expect(leafErr.origin).toContain("ResultBasics.hx:");
    expect(leafErr.stack).toBeUndefined();
    expect(leafErr.trail).toEqual([]);

    let caughtWithStack: unknown;
    setBoringCaptureStack(true);
    try {
      ResultBasics.validatePositive(-3);
    } catch (ex) {
      caughtWithStack = ex;
    } finally {
      setBoringCaptureStack(false);
    }
    expect(getBoringCaptureStack()).toBe(false);
    expect(caughtWithStack).toBeInstanceOf(_BoringErr);
    expect(typeof (caughtWithStack as _BoringErr).stack).toBe("string");

    let caughtOuter: unknown;
    try {
      ResultBasics.outerPipeline(-3);
    } catch (ex) {
      caughtOuter = ex;
    }
    expect(caughtOuter).toBeInstanceOf(_BoringErr);
    const outerErr = caughtOuter as _BoringErr;
    expect(outerErr.origin).toContain("ResultBasics.hx:");
    expect(outerErr.trail.length).toBeGreaterThan(0);
    expect(outerErr.trail[0]).toContain("ResultBasics.hx:");
    expect(outerErr.payload).toEqual({
      kind: "Leaf",
      cause: { kind: "NegativeInput", value: -3 },
    });
  });

  test("boringCapture rethrows non-_BoringErr bugs untouched", () => {
    expect(() =>
      boringCapture(() => {
        throw new TypeError("boom");
      }),
    ).toThrow(TypeError);
  });

  test("nested error enum switch on Result<T, E> compares kind strings", () => {
    expect(ResultBasics.classifyErrorFromResult(boringCapture(() => ResultBasics.outerPipeline(2)))).toBe("ok:50");
    expect(ResultBasics.classifyErrorFromResult(boringCapture(() => ResultBasics.outerPipeline(0)))).toBe("zero");
    expect(ResultBasics.classifyErrorFromResult(boringCapture(() => ResultBasics.outerPipeline(-3)))).toBe("neg:-3");
    expect(ResultBasics.classifyErrorFromResult(boringCapture(() => ResultBasics.outerPipeline(150)))).toBe("big:150");
  });

  test("return Err(err) inside a switch arm throws _BoringErr alongside propagate", () => {
    expect(ResultBasics.rethrowErrFromSwitchWithTry(3, 4)).toBe(7);

    expect(
      ResultBasics.describeLeafResult(
        boringCapture(() => ResultBasics.rethrowErrFromSwitchWithTry(-1, 4)),
      ),
    ).toBe("neg:-1");

    let caught: unknown;
    try {
      ResultBasics.rethrowErrFromSwitchWithTry(3, -5);
    } catch (ex) {
      caught = ex;
    }
    expect(caught).toBeInstanceOf(_BoringErr);
    expect((caught as _BoringErr).payload).toEqual({
      kind: "NegativeInput",
      value: -5,
    });
  });

  test("return switch returning Ok/Err does not double-wrap under boringCapture", () => {
    expect(ResultBasics.transformViaSwitchReturn(3)).toEqual([3, 6]);
    expect(ResultBasics.unwrapTransformOk(3)).toEqual([3, 6]);
    expect(ResultBasics.unwrapTransformOk(-2)).toEqual([]);
    expect(
      ResultBasics.describeLeafResult(
        boringCapture(() => ResultBasics.transformViaSwitchReturn(-2).length),
      ),
    ).toBe("neg:-2");

    expect(ResultBasics.transformViaSwitchReturnWithTry(3, 5)).toEqual([3, 5]);
    expect(ResultBasics.unwrapTransformWithTryOk(3, 5)).toEqual([3, 5]);
    expect(ResultBasics.unwrapTransformWithTryOk(-1, 5)).toEqual([]);
    expect(ResultBasics.unwrapTransformWithTryOk(3, -4)).toEqual([]);
  });

  test("nested switch and if inside Result switch arm do not box Ok/Err", () => {
    expect(ResultBasics.classifyPositiveViaNestedSwitch(1)).toBe("one");
    expect(ResultBasics.classifyPositiveViaNestedSwitch(2)).toBe("two");
    expect(ResultBasics.classifyPositiveViaNestedSwitch(9)).toBe("other");
    expect(
      ResultBasics.describeLeafResult(
        boringCapture(() => ResultBasics.classifyPositiveViaNestedSwitch(-4).length),
      ),
    ).toBe("neg:-4");

    expect(ResultBasics.classifyPositiveViaIfInSwitch(3)).toBe("small");
    expect(ResultBasics.classifyPositiveViaIfInSwitch(42)).toBe("large");
    expect(
      ResultBasics.describeLeafResult(
        boringCapture(() => ResultBasics.classifyPositiveViaIfInSwitch(-7).length),
      ),
    ).toBe("neg:-7");
  });
});
