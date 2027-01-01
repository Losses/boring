package brbr.pipeline;

import bir.IrAst.IrSpan;
import brbr.tast.CoreAst.TTarget;

/**
 * Diagnostic severity levels emitted by CompileContext.
 */
enum DiagnosticLevel {
	DLWarning;
	DLError;
	DLFatal;
}

/**
 * One structured compiler diagnostic with optional source span.
 */
typedef Diagnostic = {
	level:DiagnosticLevel,
	message:String,
	span:Null<IrSpan>
}

/**
 * One key/value define entry replacing Haxe's untyped define maps.
 */
typedef DefineEntry = {
	key:String,
	value:String
}

/**
 * Target configuration carried by CompileContext.
 */
typedef TargetConfig = {
	targetName:String,
	outDir:String,
	sourceRoots:Array<String>,
	?requiresAnonStruct:Bool,
	?usesIifeTailReturn:Bool,
	?requiresFloatPrecisionCheck:Bool
}

/**
 * Standalone diagnostics, defines, and target configuration context.
 *
 * Replaces macro-time `Context.error`, `Context.fatalError`,
 * `Context.warning`, `Context.defined`, and `Context.definedValue`
 * using plain Arrays (zero `haxe.macro.*`, zero `haxe.ds.Map`).
 */
class CompileContext {
	public final target:TargetConfig;
	public final diagnostics:Array<Diagnostic>;
	public final defines:Array<DefineEntry>;
	public var hasFatal:Bool;

	public function new(target:TargetConfig, ?initialDefines:Array<DefineEntry>) {
		this.target = target;
		this.diagnostics = [];
		this.defines = initialDefines != null ? initialDefines.copy() : [];
		this.hasFatal = false;
	}

	/** Records a warning diagnostic (replaces Context.warning). */
	public function warning(message:String, ?span:IrSpan):Void {
		diagnostics.push({
			level: DLWarning,
			message: message,
			span: span != null ? span : null
		});
	}

	/** Records an error diagnostic (replaces Context.error). */
	public function error(message:String, ?span:IrSpan):Void {
		diagnostics.push({
			level: DLError,
			message: message,
			span: span != null ? span : null
		});
	}

	/** Records a fatal error diagnostic and marks hasFatal = true (replaces Context.fatalError). */
	public function fatalError(message:String, ?span:IrSpan):Void {
		hasFatal = true;
		diagnostics.push({
			level: DLFatal,
			message: message,
			span: span != null ? span : null
		});
	}

	/** True when any error or fatal error has been recorded. */
	public function hasErrors():Bool {
		var i = 0;
		while (i < diagnostics.length) {
			switch (diagnostics[i].level) {
				case DLError, DLFatal:
					return true;
				case DLWarning:
			}
			i = i + 1;
		}
		return false;
	}

	/** Returns the count of diagnostics with the given severity. */
	public function countLevel(level:DiagnosticLevel):Int {
		var count = 0;
		var i = 0;
		while (i < diagnostics.length) {
			if (diagnostics[i].level == level) {
				count = count + 1;
			}
			i = i + 1;
		}
		return count;
	}

	/** Sets or replaces a compiler define value. */
	public function setDefine(key:String, value:String):Void {
		var i = 0;
		while (i < defines.length) {
			if (defines[i].key == key) {
				defines[i].value = value;
				return;
			}
			i = i + 1;
		}
		defines.push({key: key, value: value});
	}

	/** Returns true when a define key is present (replaces Context.defined). */
	public function defined(key:String):Bool {
		var i = 0;
		while (i < defines.length) {
			if (defines[i].key == key) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	/** Returns the define value for key, or null if absent (replaces Context.definedValue). */
	public function definedValue(key:String):Null<String> {
		var i = defines.length - 1;
		while (i >= 0) {
			if (defines[i].key == key) {
				return defines[i].value;
			}
			i = i - 1;
		}
		return null;
	}

	/** Maps a target name string to its canonical TTarget enum value. */
	public static function resolveTarget(targetName:String):TTarget {
		var key = StringTools.trim(targetName).toLowerCase();
		if (StringTools.startsWith(key, "rust")) return TTRust;
		if (StringTools.startsWith(key, "dart")) return TTDart;
		if (StringTools.startsWith(key, "kotlin")) return TTKotlin;
		if (StringTools.startsWith(key, "swift")) return TTSwift;
		return TTTypeScript;
	}

	/** Builds a TargetConfig with explicit target capability flags. */
	public static function forTarget(targetName:String, outDir:String, sourceRoots:Array<String>):TargetConfig {
		return switch (targetName) {
			case "ts":
				{
					targetName: targetName,
					outDir: outDir,
					sourceRoots: sourceRoots,
					requiresAnonStruct: false,
					usesIifeTailReturn: false,
					requiresFloatPrecisionCheck: false
				};
			case "dart":
				{
					targetName: targetName,
					outDir: outDir,
					sourceRoots: sourceRoots,
					requiresAnonStruct: true,
					usesIifeTailReturn: true,
					requiresFloatPrecisionCheck: true
				};
			case _:
				{
					targetName: targetName,
					outDir: outDir,
					sourceRoots: sourceRoots,
					requiresAnonStruct: true,
					usesIifeTailReturn: false,
					requiresFloatPrecisionCheck: false
				};
		};
	}

	/** Whether this target requires anonymous struct lowering into named typedefs. */
	public function needsAnonStruct():Bool {
		if (target.requiresAnonStruct != null) {
			return target.requiresAnonStruct;
		}
		return forTarget(target.targetName, target.outDir, target.sourceRoots).requiresAnonStruct == true;
	}

	/** Whether this target wraps value-yielding nested blocks/switches as IIFEs. */
	public function usesIifeTailReturn():Bool {
		if (target.usesIifeTailReturn != null) {
			return target.usesIifeTailReturn;
		}
		return forTarget(target.targetName, target.outDir, target.sourceRoots).usesIifeTailReturn == true;
	}

	/** Whether this target requires the float precision preflight check. */
	public function needsFloatPrecisionCheck():Bool {
		if (target.requiresFloatPrecisionCheck != null) {
			return target.requiresFloatPrecisionCheck;
		}
		return forTarget(target.targetName, target.outDir, target.sourceRoots).requiresFloatPrecisionCheck == true;
	}

	/** Zero span helper for diagnostics with no specific source site. */
	public static function emptySpan():IrSpan {
		return {
			fileIdx: -1,
			start: 0,
			end: 0,
			line: 0,
			col: 0
		};
	}
}
