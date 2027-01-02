package brbr.pipeline;

import bir.IrAst.IrConst;
import bir.IrAst.IrExpr;
import bir.IrModule.IrModule;
import brbr.ir.IrView;

typedef ExtractedAsset = {
	moduleName:String,
	className:String,
	fileName:String,
	baseName:String,
	content:String
}

/**
 * Shared `@:asset` string literal extractor used by non-Rust backends.
 *
 * Classes annotated with `@:asset` externalize large string literals (>= 128 chars)
 * from their static fields/methods into raw `.txt` resource files so generated
 * source modules contain no inline copy.
 */
class AssetExtractor {
	public static inline var MIN_ASSET_LENGTH = 128;

	public static function forModule(mod:IrModule):Array<ExtractedAsset> {
		var out:Array<ExtractedAsset> = [];
		if (mod == null) {
			return out;
		}
		for (decl in mod.decls) {
			switch (decl) {
				case IDClass(cls):
					if (IrView.hasMeta(cls.meta, ":asset")) {
						var idx = 0;
						for (sf in cls.statics) {
							if (sf.init != null) {
								idx = collectExpr(mod.name, cls.name, sf.init, idx, out);
							}
							switch (sf.kind) {
								case IFKMethod(func):
									if (func.body != null) {
										idx = collectExpr(mod.name, cls.name, func.body, idx, out);
									}
								case _:
							}
						}
					}
				case _:
			}
		}
		return out;
	}

	static function collectExpr(
		modName:String,
		clsName:String,
		expr:IrExpr,
		idx:Int,
		out:Array<ExtractedAsset>
	):Int {
		if (expr == null) {
			return idx;
		}
		switch (expr.kind) {
			case EConst(ICString(value)):
				if (value.length >= MIN_ASSET_LENGTH) {
					var base = clsName + "__asset_" + idx;
					out.push({
						moduleName: modName,
						className: clsName,
						fileName: base + ".txt",
						baseName: base,
						content: value
					});
					return idx + 1;
				}
			case EReturn(v):
				if (v != null) return collectExpr(modName, clsName, v, idx, out);
			case EBlock(exprs):
				for (e in exprs) idx = collectExpr(modName, clsName, e, idx, out);
			case EVar(_, init):
				if (init != null) return collectExpr(modName, clsName, init, idx, out);
			case EIf(cond, thenE, elseE):
				idx = collectExpr(modName, clsName, cond, idx, out);
				idx = collectExpr(modName, clsName, thenE, idx, out);
				if (elseE != null) idx = collectExpr(modName, clsName, elseE, idx, out);
			case ECall(callee, args):
				idx = collectExpr(modName, clsName, callee, idx, out);
				for (a in args) idx = collectExpr(modName, clsName, a, idx, out);
			case EBinOp(_, l, r):
				idx = collectExpr(modName, clsName, l, idx, out);
				idx = collectExpr(modName, clsName, r, idx, out);
			case EArrayDecl(elems):
				for (e in elems) idx = collectExpr(modName, clsName, e, idx, out);
			case ESwitch(subj, cases, def, _):
				idx = collectExpr(modName, clsName, subj, idx, out);
				for (cs in cases) {
					for (v in cs.values) idx = collectExpr(modName, clsName, v, idx, out);
					idx = collectExpr(modName, clsName, cs.body, idx, out);
				}
				if (def != null) idx = collectExpr(modName, clsName, def, idx, out);
			case ETry(body, catches):
				idx = collectExpr(modName, clsName, body, idx, out);
				for (ct in catches) idx = collectExpr(modName, clsName, ct.body, idx, out);
			case EWhile(cond, body, _):
				idx = collectExpr(modName, clsName, cond, idx, out);
				idx = collectExpr(modName, clsName, body, idx, out);
			case ERangeFor(_, start, end, body):
				idx = collectExpr(modName, clsName, start, idx, out);
				idx = collectExpr(modName, clsName, end, idx, out);
				idx = collectExpr(modName, clsName, body, idx, out);
			case EObjectDecl(_, fields):
				for (f in fields) idx = collectExpr(modName, clsName, f.expr, idx, out);
			case EFunction(fn):
				for (a in fn.args) {
					if (a.defaultExpr != null) idx = collectExpr(modName, clsName, a.defaultExpr, idx, out);
				}
				if (fn.body != null) idx = collectExpr(modName, clsName, fn.body, idx, out);
			case EUnOp(_, _, operand):
				return collectExpr(modName, clsName, operand, idx, out);
			case ENew(_, _, args):
				for (a in args) idx = collectExpr(modName, clsName, a, idx, out);
			case EField(subj, _, _):
				return collectExpr(modName, clsName, subj, idx, out);
			case EArray(subj, index):
				idx = collectExpr(modName, clsName, subj, idx, out);
				idx = collectExpr(modName, clsName, index, idx, out);
			case EMeta(_, inner):
				return collectExpr(modName, clsName, inner, idx, out);
			case ECast(inner, _, _):
				return collectExpr(modName, clsName, inner, idx, out);
			case EThrow(value):
				return collectExpr(modName, clsName, value, idx, out);
			case EEnumIndex(inner):
				return collectExpr(modName, clsName, inner, idx, out);
			case EEnumParameter(inner, _, _, _):
				return collectExpr(modName, clsName, inner, idx, out);
			case _:
		}
		return idx;
	}

	/** Escapes raw string content the way target printers format double-quoted literals. */
	public static function escapeForSourceLiteral(raw:String):String {
		var buf = new StringBuf();
		var i = 0;
		while (i < raw.length) {
			var c = raw.charCodeAt(i);
			if (c == null) {
				i = i + 1;
				continue;
			}
			switch (c) {
				case 92: buf.add("\\\\");
				case 34: buf.add('\\"');
				case 10: buf.add("\\n");
				case 13: buf.add("\\r");
				case 9: buf.add("\\t");
				case _ if (c >= 0 && c < 32):
					var hex = "0123456789abcdef";
					buf.add("\\u00");
					buf.add(hex.charAt((c >> 4) & 0xf));
					buf.add(hex.charAt(c & 0xf));
				case _: buf.addChar(c);
			}
			i = i + 1;
		}
		return buf.toString();
	}

	/** Replaces the first matching quoted literal (escaped or raw) in source text. */
	public static function replaceLiteral(source:String, rawContent:String, replacement:String):String {
		var quoted = '"' + escapeForSourceLiteral(rawContent) + '"';
		var pos = source.indexOf(quoted);
		if (pos >= 0) {
			return source.substr(0, pos) + replacement + source.substr(pos + quoted.length);
		}
		var rawQuoted = '"' + rawContent + '"';
		pos = source.indexOf(rawQuoted);
		if (pos >= 0) {
			return source.substr(0, pos) + replacement + source.substr(pos + rawQuoted.length);
		}
		throw "AssetExtractor: literal not found for replacement (length=" + rawContent.length + ")";
	}
}
