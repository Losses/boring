package tests;

import boring.ResultBasics;
import std.Result;
import std.Result.ResultTools;
import std.Test;

/**
 * Verifies native `@:test` functions returning `std.Result<Bool, E>` with
 * `ResultTools.propagate` and `ResultTools.propagateWith` across all 5 backends.
 */
class ResultTestReturnTests {
    @:test
    public static function returnsOkWithPropagate():Result<Bool, LeafError> {
        final value = ResultTools.propagate(ResultBasics.chainSameDomain(5));
        Test.equals(11, value, "chainSameDomain(5) == 11");
        return Ok(true);
    }

    @:test
    public static function returnsOkWithPropagateMap():Result<Bool, OuterError> {
        final value = ResultTools.propagateWith(ResultBasics.chainSameDomain(5), OuterError.Leaf);
        Test.equals(11, value, "propagateWith chainSameDomain(5) == 11");
        return Ok(true);
    }

    @:test
    public static function returnsOkWithNestedPropagate():Result<Bool, LeafError> {
        final sum = ResultTools.propagate(ResultBasics.sumNested(3, 4));
        Test.equals(11, sum, "sumNested(3, 4) == 11");
        return Ok(true);
    }

    @:test
    public static function equalsFloatExactAndTolerance():Void {
        Test.equalsFloat(1.5, 1.5, 0.0, "exact float match");
        Test.equalsFloat(1.0, 1.04, 0.05, "within tolerance");
    }

    @:test
    public static function expectErrDirectAndLocal():Void {
        final errLocal:Result<Int, LeafError> = ResultBasics.validatePositive(-1);
        final e1 = Test.expectErr(errLocal, "local Result Err");
        Test.ok(e1 != null, "expectErr returns non-null error from local");
        if (e1 != null) {
            Test.equals(LeafError.NegativeInput(-1), e1, "local error variant");
            switch (e1) {
                case NegativeInput(v):
                    Test.equals(-1, v, "narrowed switch on expectErr local");
                case _:
                    Test.fail("unexpected LeafError variant from expectErr local");
            }
        }
        final e2 = Test.expectErr(ResultBasics.validatePositive(-1), "direct Result-returning call");
        Test.ok(e2 != null, "expectErr returns non-null error from direct call");
        if (e2 != null) {
            Test.equals(LeafError.NegativeInput(-1), e2, "direct call error variant");
        }
        switch (e2) {
            case NegativeInput(v):
                Test.equals(-1, v, "direct switch on Null<LeafError>");
            case _:
                Test.fail("unexpected LeafError variant from direct switch");
        }
    }

    @:test
    public static function equalsNullFloat():Void {
        final a:Null<Float> = 2.5;
        final b:Null<Float> = 2.5;
        final n:Null<Float> = null;
        Test.equals(a, b, "matching Null<Float>");
        Test.equals(n, null, "matching null Null<Float>");
    }
}
