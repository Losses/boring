package brbr.targets.rust;

import bir.IrAst.IrClassDecl;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrTypeUtil;

/**
 * Recognizes test-framework extern declarations and test platform modules
 * for the Rust backend.
 *
 * Pure Boring migration of `rustcompiler/RustTestBinding.hx`.
 */
class RustTestBinding {
	static final TEST_CORE_EXTERNS:Array<String> = [
		"std.Test",
		"std.Assert",
		"Test"
	];

	public static function isTestExtern(cls:IrClassDecl):Bool {
		if (!IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN)) {
			return false;
		}
		var dot = cls.fullName.lastIndexOf(".");
		var modName = dot < 0 ? cls.fullName : cls.fullName.substr(0, dot);
		return isTestPlatformExtern(modName);
	}

	public static function isTestPlatformExtern(module:String):Bool {
		return TEST_CORE_EXTERNS.indexOf(module) >= 0;
	}

	public static function shimModule():String {
		return TEST_CORE_EXTERNS[0];
	}

	public static function externModules():Array<String> {
		return TEST_CORE_EXTERNS.copy();
	}

	public static function externModule():String {
		return TEST_CORE_EXTERNS[0];
	}

	public static function shimPath():String {
		return "test.rs";
	}
}
