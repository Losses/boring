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
}
