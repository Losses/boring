package brbr.targets.dart;

import bir.IrAst.IrClassDecl;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrTypeUtil;

/**
 * Recognizes test-framework extern declarations and test platform modules
 * for the Dart backend.
 */
class DartTestBinding {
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

	public static function isTestExternModule(module:String, name:String):Bool {
		return isTestPlatformExtern(module)
			&& (name == "ok" || name == "fail" || name == "expectErr" || StringTools.startsWith(name, "equals"));
	}
}
