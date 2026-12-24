package brbr.passes;

/**
 * Normalized test assertion kinds across std.Test and runtime.TestCore.
 *
 * Every target backend switches exhaustively on this enum so new assertion
 * methods cannot be silently omitted during lowering.
 */
enum TTestAssertKind {
	TAOk;
	TAAssert;
	TAEquals;
	TAEqualsBool;
	TAEqualsInt;
	TAEqualsFloat;
	TAEqualsFloatTolerance;
	TAEqualsString;
	TANotEquals;
	TAExpectErr;
	TAFail;
	TARun;
	TAReportFailure;
}

/**
 * Classification of a member declared inside an @:test class.
 *
 * Matches the uniform routing rules for DTestSuite in CoreAst:
 * - @:test methods become test cases
 * - static helpers become companion/static helpers
 * - private non-static methods become instance helpers
 * - public non-static methods without @:test produce a diagnostic error
 */
enum TestMemberRole {
	TMRTestCase(returnsResult:Bool);
	TMRStaticHelper;
	TMRPrivateHelper;
	TMRInvalidPublicMember(reason:String);
}

/**
 * Cross-target test lowering helpers shared between BIR and Core AST.
 */
class TestLoweringPass {
	public static function classifyAssertMethod(methodName:String):Null<TTestAssertKind> {
		return switch (methodName) {
			case "ok": TAOk;
			case "assert": TAAssert;
			case "equals": TAEquals;
			case "equalsBool": TAEqualsBool;
			case "equalsInt": TAEqualsInt;
			case "equalsFloat": TAEqualsFloat;
			case "equalsFloatTolerance": TAEqualsFloatTolerance;
			case "equalsString": TAEqualsString;
			case "notEquals": TANotEquals;
			case "expectErr": TAExpectErr;
			case "fail": TAFail;
			case "run": TARun;
			case "reportFailure": TAReportFailure;
			case _: null;
		};
	}

	public static function classifyTestClassMember(
		isTestMeta:Bool,
		isStatic:Bool,
		isPublic:Bool,
		returnsResult:Bool
	):TestMemberRole {
		if (isTestMeta) {
			return TMRTestCase(returnsResult);
		}
		if (isStatic) {
			return TMRStaticHelper;
		}
		if (!isPublic) {
			return TMRPrivateHelper;
		}
		return TMRInvalidPublicMember("public non-static member in @:test class must be annotated with @:test or declared static/private");
	}
}
