package std;

#if macro
import haxe.macro.Expr;
#end

/**
 * Canonical typed result type (docs/specs/features/06-errors-and-results.md).
 *
 * `Ok` carries a success value of type `T`; `Err` carries a closed domain error
 * value of type `E`. No `.unwrap()` or `.expect()` APIs are provided: callers
 * must handle both variants explicitly via `switch` or propagate with
 * `ResultTools.propagate` / `ResultTools.propagateWith`.
 */
enum Result<T, E> {
    Ok(value:T);
    Err(error:E);
}

/**
 * Hygienic propagation macros for `std.Result<T, E>`.
 *
 * - `ResultTools.propagate(expr)` propagates an `Err` value in the same error domain.
 * - `ResultTools.propagateWith(expr, mapErr)` explicitly wraps an `Err` value into the
 *   enclosing function's error domain.
 *
 * Each macro invocation allocates fresh temporary binding names so nested calls
 * within the same function never shadow or collide.
 */
class ResultTools {
    #if macro
    static var nextTempId:Int = 0;
    #end

    public static macro function propagate(expr:Expr):Expr {
        final id = nextTempId++;
        final okName = '__boring_ok_${id}';
        final errName = '__boring_err_${id}';
        final pos = expr.pos;
        final okIdent:Expr = {expr: EConst(CIdent(okName)), pos: pos};
        final errIdent:Expr = {expr: EConst(CIdent(errName)), pos: pos};
        return macro @:pos(pos) switch ($expr) {
            case std.Result.Ok($okIdent): $okIdent;
            case std.Result.Err($errIdent): return std.Result.Err($errIdent);
        };
    }

    public static macro function propagateWith(expr:Expr, mapErr:Expr):Expr {
        final id = nextTempId++;
        final okName = '__boring_ok_${id}';
        final errName = '__boring_err_${id}';
        final pos = expr.pos;
        final okIdent:Expr = {expr: EConst(CIdent(okName)), pos: pos};
        final errIdent:Expr = {expr: EConst(CIdent(errName)), pos: pos};
        return macro @:pos(pos) switch ($expr) {
            case std.Result.Ok($okIdent): $okIdent;
            case std.Result.Err($errIdent): return std.Result.Err(($mapErr)($errIdent));
        };
    }
}
