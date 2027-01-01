package brbr.targets.ts;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrMetaEntry;
import bir.IrAst.IrTypeDecl;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;

typedef ExternModuleEntry = {
	module:String,
	names:Array<String>
}

/**
 * Binding modules for extern declarations (docs/specs/features/
 * 13-metadata-and-reflection.md; docs/specs/stdlib/). Generated
 * business modules reference extern names through the extern's own
 * module path, so one file per referenced extern module must hold the
 * runtime bindings; without it every such import statement dangles.
 * TsImports records each cross-module value reference here while
 * expressions compile, and the file writer emits one binding line per
 * referenced extern class: a class annotated @:jsRequire("m") binds
 * the module namespace (or the named export when a second metadata
 * parameter is present), and a class annotated @:native("x") binds
 * the global `x`.
 */
class ExternBindings {
	final referenced:Array<ExternModuleEntry>;

	public function new() {
		this.referenced = [];
	}

	public function reset():Void {
		while (referenced.length > 0) {
			referenced.pop();
		}
	}

	public function note(module:String, name:String):Void {
		var i = 0;
		while (i < referenced.length) {
			if (referenced[i].module == module) {
				if (referenced[i].names.indexOf(name) < 0) {
					referenced[i].names.push(name);
				}
				return;
			}
			i = i + 1;
		}
		referenced.push({module: module, names: [name]});
	}

	/** The referenced modules in sorted order, for deterministic output. */
	public function modules():Array<String> {
		var out:Array<String> = [];
		var i = 0;
		while (i < referenced.length) {
			out.push(referenced[i].module);
			i = i + 1;
		}
		sortStrings(out);
		return out;
	}

	/**
	 * The binding lines for one module: one line group per extern class
	 * of the module whose reference name another module imported. Names
	 * bound by ordinary declarations are ignored here; those modules
	 * carry their own emitted parts.
	 */
	public function render(module:String, view:IrView, ctx:CompileContext):String {
		if (module == "__beep_builtins__") {
			return "";
		}
		var entry = findEntry(module);
		if (entry == null) {
			return "";
		}
		var decls = view.getModuleDecls(module);
		sortDeclsByName(decls);
		var lines:Array<String> = [];
		var i = 0;
		while (i < decls.length) {
			switch (decls[i]) {
				case IDClass(cls):
					var refName = referenceName(cls);
					if (IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN) && !TsTestBinding.isTestExtern(cls) && !(cls.pack.length == 1 && cls.pack[0] == "std" && (cls.name == "Process" || cls.name == "Fs" || cls.name == "Env" || cls.name == "Test")) && entry.names.indexOf(refName) >= 0) {
						lines.push(binding(cls, refName, ctx));
					}
				case IDInterface(_), IDEnum(_), IDAbstract(_), IDTypedef(_):
			}
			i = i + 1;
		}
		return lines.join("\n");
	}

	/**
	 * The binding text appended to a module file the writer already
	 * produced, or the empty string when no extern of the module was
	 * referenced.
	 */
	public function appendix(module:String, view:IrView, ctx:CompileContext):String {
		var text = render(module, view, ctx);
		return text.length == 0 ? "" : "\n" + text + "\n";
	}

	function findEntry(module:String):Null<ExternModuleEntry> {
		var i = 0;
		while (i < referenced.length) {
			if (referenced[i].module == module) {
				return referenced[i];
			}
			i = i + 1;
		}
		return null;
	}

	public static function referenceName(cls:IrClassDecl):String {
		if (metaString(cls.meta, ":jsRequire", 0) == null) {
			var native = metaString(cls.meta, ":native", 0);
			if (native != null && native.length > 0 && native.indexOf(".") < 0) {
				return native;
			}
		}
		return cls.name;
	}

	static function declName(decl:IrTypeDecl):String {
		return switch (decl) {
			case IDClass(d): d.name;
			case IDInterface(d): d.name;
			case IDEnum(d): d.name;
			case IDAbstract(d): d.name;
			case IDTypedef(d): d.name;
		};
	}

	static function binding(cls:IrClassDecl, name:String, ctx:CompileContext):String {
		var require = metaString(cls.meta, ":jsRequire", 0);
		if (require != null) {
			var global = metaString(cls.meta, ":jsRequire", 1);
			if (global != null) {
				return 'import { ${global} } from "${require}";\nexport const ${name} = ${global};';
			}
			return 'import * as ns_${name} from "${require}";\nexport const ${name} = ns_${name};';
		}
		var native = metaString(cls.meta, ":native", 0);
		if (native != null) {
			return 'export const ${name} = globalThis.${native};';
		}
		ctx.error(
			"extern class "
			+ cls.name
			+ " carries no @:native and no @:jsRequire, so the referenced name "
			+ name
			+ " has no runtime binding",
			cls.span
		);
		return "";
	}

	/** One string parameter of a metadata entry, or null. */
	static function metaString(meta:Array<IrMetaEntry>, key:String, index:Int):Null<String> {
		var entry = IrView.findMeta(meta, key);
		if (entry == null || entry.params.length <= index) {
			return null;
		}
		return stripQuotes(entry.params[index]);
	}

	static function stripQuotes(raw:String):String {
		if (raw.length >= 2) {
			var first = raw.charAt(0);
			var last = raw.charAt(raw.length - 1);
			if ((first == '"' && last == '"') || (first == "'" && last == "'")) {
				return raw.substr(1, raw.length - 2);
			}
		}
		return raw;
	}

	static function sortStrings(items:Array<String>):Void {
		var a = 1;
		while (a < items.length) {
			var cur = items[a];
			var b = a - 1;
			while (b >= 0 && items[b] > cur) {
				items[b + 1] = items[b];
				b = b - 1;
			}
			items[b + 1] = cur;
			a = a + 1;
		}
	}

	static function sortDeclsByName(decls:Array<IrTypeDecl>):Void {
		var a = 1;
		while (a < decls.length) {
			var cur = decls[a];
			var curName = declName(cur);
			var b = a - 1;
			while (b >= 0 && declName(decls[b]) > curName) {
				decls[b + 1] = decls[b];
				b = b - 1;
			}
			decls[b + 1] = cur;
			a = a + 1;
		}
	}
}
