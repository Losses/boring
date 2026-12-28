package boring;

import std.Result;

@:keep
enum LeafError {
    NegativeInput(value:Int);
    TooLarge(value:Int);
}

@:keep
enum OuterError {
    Leaf(cause:LeafError);
    ZeroForbidden;
}

typedef EvalCountResult = {
    result:Result<Int, LeafError>,
    count:Int,
};

/**
 * Fixture covering canonical `std.Result<T, E>` construction, exhaustive
 * `switch` handling, same-domain `propagate` propagation, cross-domain `propagateWith`
 * wrapping, nested `propagate` calls (temp-var hygiene), and stored/escaping
 * `Result` values (docs/specs/features/06-errors-and-results.md).
 */
@:mainOnly
@:keep
class ResultBasics {
    public static function validatePositive(n:Int):Result<Int, LeafError> {
        if (n < 0) {
            return Err(NegativeInput(n));
        }
        if (n > 100) {
            return Err(TooLarge(n));
        }
        return Ok(n);
    }

    public static function doublePositive(n:Int):Result<Int, LeafError> {
        final checked = ResultTools.propagate(validatePositive(n));
        return Ok(checked * 2);
    }

    public static function chainSameDomain(n:Int):Result<Int, LeafError> {
        final doubled = ResultTools.propagate(doublePositive(n));
        return Ok(doubled + 1);
    }

    public static function sumNested(a:Int, b:Int):Result<Int, LeafError> {
        final sum = ResultTools.propagate(validatePositive(a)) + ResultTools.propagate(doublePositive(b));
        return Ok(sum);
    }

    public static function wrapLeaf(err:LeafError):OuterError {
        return Leaf(err);
    }

    public static function outerPipeline(n:Int):Result<Int, OuterError> {
        if (n == 0) {
            return Err(ZeroForbidden);
        }
        final value = ResultTools.propagateWith(chainSameDomain(n), wrapLeaf);
        return Ok(value * 10);
    }

    public static function outerPipelineClosure(n:Int):Result<Int, OuterError> {
        final value = ResultTools.propagateWith(chainSameDomain(n), (e) -> OuterError.Leaf(e));
        return Ok(value * 10);
    }

    public static function outerPipelineCtor(n:Int):Result<Int, OuterError> {
        final value = ResultTools.propagateWith(chainSameDomain(n), OuterError.Leaf);
        return Ok(value * 10);
    }

    public static function countEvalTry_(n:Int):EvalCountResult {
        var count = 0;
        final run = function():Result<Int, LeafError> {
            final v = ResultTools.propagate({
                count++;
                validatePositive(n);
            });
            return Ok(v + 1);
        };
        return {result: run(), count: count};
    }

    public static function describeLeafResult(res:Result<Int, LeafError>):String {
        return switch (res) {
            case Ok(value): 'ok:$value';
            case Err(NegativeInput(value)): 'neg:$value';
            case Err(TooLarge(value)): 'big:$value';
        };
    }

    public static function describeOuterResult(res:Result<Int, OuterError>):String {
        return switch (res) {
            case Ok(value): 'ok:$value';
            case Err(ZeroForbidden): "zero";
            case Err(Leaf(NegativeInput(value))): 'leaf:neg:$value';
            case Err(Leaf(TooLarge(value))): 'leaf:big:$value';
        };
    }

    public static function collectBatch(inputs:Array<Int>):Array<Result<Int, LeafError>> {
        final out:Array<Result<Int, LeafError>> = [];
        for (i in 0...inputs.length) {
            final item = validatePositive(inputs[i]);
            out.push(item);
        }
        return out;
    }

    public static function localStoredResult(n:Int):Int {
        final saved:Result<Int, LeafError> = validatePositive(n);
        return switch (saved) {
            case Ok(v): v;
            case Err(NegativeInput(_)): -1;
            case Err(TooLarge(_)): -2;
        };
    }

    public static function classifyErrorFromResult(res:Result<Int, OuterError>):String {
        return switch (res) {
            case Ok(v): 'ok:$v';
            case Err(err):
                switch (err) {
                    case ZeroForbidden: "zero";
                    case Leaf(NegativeInput(v)): 'neg:$v';
                    case Leaf(TooLarge(v)): 'big:$v';
                };
        };
    }

    public static function rethrowErrFromSwitchWithTry(a:Int, b:Int):Result<Int, LeafError> {
        final first = ResultTools.propagate(validatePositive(a));
        switch (validatePositive(b)) {
            case Ok(second):
                return Ok(first + second);
            case Err(err):
                return Err(err);
        }
    }

    public static function transformViaSwitchReturn(n:Int):Result<Array<Int>, LeafError> {
        return switch (validatePositive(n)) {
            case Ok(v): Ok([v, v * 2]);
            case Err(e): Err(e);
        };
    }

    public static function transformViaSwitchReturnWithTry(a:Int, b:Int):Result<Array<Int>, LeafError> {
        final first = ResultTools.propagate(validatePositive(a));
        return switch (validatePositive(b)) {
            case Ok(second): Ok([first, second]);
            case Err(e): Err(e);
        };
    }

    public static function unwrapTransformOk(n:Int):Array<Int> {
        return switch (transformViaSwitchReturn(n)) {
            case Ok(arr): arr;
            case Err(_): [];
        };
    }

    public static function unwrapTransformWithTryOk(a:Int, b:Int):Array<Int> {
        return switch (transformViaSwitchReturnWithTry(a, b)) {
            case Ok(arr): arr;
            case Err(_): [];
        };
    }

    public static function classifyPositiveViaNestedSwitch(n:Int):Result<String, LeafError> {
        return switch (validatePositive(n)) {
            case Ok(v):
                switch (v) {
                    case 1: Ok("one");
                    case 2: Ok("two");
                    case _: Ok("other");
                };
            case Err(e):
                Err(e);
        };
    }

    public static function classifyPositiveViaIfInSwitch(n:Int):Result<String, LeafError> {
        return switch (validatePositive(n)) {
            case Ok(v):
                if (v < 10) Ok("small") else Ok("large");
            case Err(e):
                Err(e);
        };
    }
}
