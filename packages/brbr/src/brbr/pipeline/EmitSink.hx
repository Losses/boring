package brbr.pipeline;

import bir.IrTypes.BirResult;
import brbr.host.HostIo;

/**
 * One emitted artifact mapping an output relative/absolute path to its text content.
 */
typedef EmittedFile = {
	path:String,
	content:String
}

/**
 * Deterministic in-memory output sink collecting `(path -> content)` entries
 * before flushing them to disk via `brbr.host.HostIo`.
 *
 * Uses plain Arrays so `packages/brbr` stays free of `haxe.ds.Map`.
 */
class EmitSink {
	public final files:Array<EmittedFile>;

	public function new() {
		this.files = [];
	}

	/** Records or replaces the emitted text for `path`. */
	public function write(path:String, content:String):Void {
		var i = 0;
		while (i < files.length) {
			if (files[i].path == path) {
				files[i].content = content;
				return;
			}
			i = i + 1;
		}
		files.push({path: path, content: content});
	}

	/** Retrieves emitted content for `path`, or null if absent. */
	public function get(path:String):Null<String> {
		var i = 0;
		while (i < files.length) {
			if (files[i].path == path) {
				return files[i].content;
			}
			i = i + 1;
		}
		return null;
	}

	/** Returns true if `path` has been written into this sink. */
	public function contains(path:String):Bool {
		return get(path) != null;
	}

	/** Returns all emitted file paths sorted lexicographically. */
	public function sortedPaths():Array<String> {
		var out:Array<String> = [];
		var i = 0;
		while (i < files.length) {
			out.push(files[i].path);
			i = i + 1;
		}
		var a = 1;
		while (a < out.length) {
			var cur = out[a];
			var b = a - 1;
			while (b >= 0 && out[b] > cur) {
				out[b + 1] = out[b];
				b = b - 1;
			}
			out[b + 1] = cur;
			a = a + 1;
		}
		return out;
	}

	/** Returns the number of distinct files queued in this sink. */
	public function count():Int {
		return files.length;
	}

	/** Flushes every emitted file to disk via HostIo under `outDir`. */
	public function flushToDisk(outDir:String):BirResult<Int, String> {
		var written = 0;
		var i = 0;
		while (i < files.length) {
			var f = files[i];
			var fullPath = joinPath(outDir, f.path);
			switch (HostIo.writeFile(fullPath, f.content)) {
				case Err(msg):
					return Err(msg);
				case Ok(_):
					written = written + 1;
			}
			i = i + 1;
		}
		return Ok(written);
	}

	static function joinPath(base:String, rel:String):String {
		if (base.length == 0) {
			return rel;
		}
		if (StringTools.endsWith(base, "/")) {
			return base + rel;
		}
		return base + "/" + rel;
	}
}
