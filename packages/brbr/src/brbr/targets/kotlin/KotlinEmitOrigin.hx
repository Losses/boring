package brbr.targets.kotlin;

/**
 * Emission-time coercion event recorded while printing Kotlin source.
 */
typedef KotlinCoerceEvent = {
	line:Int,
	column:Int,
	role:String,
	presence:String,
	admitsAbsence:Bool,
	sourceFile:String,
	operation:String,
	genLine:Int,
	genColumn:Int
}

/**
 * Emission-time tracker for Kotlin `.emit-origin.json` sidecars.
 *
 * Printers enqueue pending coercion events at the exact moment a `!!` (or
 * `== true`) token is constructed during AST printing, and stamp them with
 * the `SourceWriter` line number when the statement/line is flushed.
 */
class KotlinEmitOrigin {
	public static var activeEvents:Null<Array<KotlinCoerceEvent>> = null;
	static var pendingEvents:Array<KotlinCoerceEvent> = [];

	public static function begin():Void {
		activeEvents = [];
		pendingEvents = [];
	}

	public static function end():Array<KotlinCoerceEvent> {
		var out = activeEvents != null ? activeEvents : [];
		activeEvents = null;
		pendingEvents = [];
		return out;
	}

	public static function recordPending(operation:String, role:String, presence:String, admitsAbsence:Bool):Void {
		if (activeEvents == null) {
			return;
		}
		pendingEvents.push({
			line: 0,
			column: 0,
			role: role,
			presence: presence,
			admitsAbsence: admitsAbsence,
			sourceFile: "",
			operation: operation,
			genLine: 0,
			genColumn: 1
		});
	}

	public static function flushPendingToLine(genLine:Int):Void {
		if (activeEvents == null || pendingEvents.length == 0) {
			return;
		}
		var i = 0;
		while (i < pendingEvents.length) {
			var ev = pendingEvents[i];
			ev.genLine = genLine;
			activeEvents.push(ev);
			i = i + 1;
		}
		pendingEvents = [];
	}

	public static function shiftAfterLine(events:Array<KotlinCoerceEvent>, afterLine:Int, delta:Int):Void {
		if (delta == 0) {
			return;
		}
		var i = 0;
		while (i < events.length) {
			if (events[i].genLine > afterLine) {
				events[i].genLine = events[i].genLine + delta;
			}
			i = i + 1;
		}
	}

	public static function toJson(events:Array<KotlinCoerceEvent>, sourceFile:String):String {
		var evJson:Array<String> = [];
		var i = 0;
		while (i < events.length) {
			var ev = events[i];
			var sf = ev.sourceFile.length > 0 ? ev.sourceFile : sourceFile;
			evJson.push(
				'{"line":' + ev.line
				+ ',"column":' + ev.column
				+ ',"role":"' + escapeJson(ev.role) + '"'
				+ ',"presence":"' + escapeJson(ev.presence) + '"'
				+ ',"admitsAbsence":' + (ev.admitsAbsence ? "true" : "false")
				+ ',"sourceFile":"' + escapeJson(sf) + '"'
				+ ',"operation":"' + escapeJson(ev.operation) + '"'
				+ ',"genLine":' + ev.genLine
				+ ',"genColumn":' + ev.genColumn
				+ '}'
			);
			i = i + 1;
		}
		return '{"v":1,"sourceFiles":["' + escapeJson(sourceFile) + '"],"frames":[],"lines":[],"coerceEvents":[' + evJson.join(",") + '],"referEvents":[],"callStackFrames":[]}\n';
	}

	static function escapeJson(s:String):String {
		var out = new StringBuf();
		var i = 0;
		while (i < s.length) {
			var c = s.charCodeAt(i);
			if (c == 92) {
				out.add("\\\\");
			} else if (c == 34) {
				out.add("\\\"");
			} else if (c == 10) {
				out.add("\\n");
			} else if (c == 13) {
				out.add("\\r");
			} else if (c == 9) {
				out.add("\\t");
			} else {
				out.add(s.charAt(i));
			}
			i = i + 1;
		}
		return out.toString();
	}
}
