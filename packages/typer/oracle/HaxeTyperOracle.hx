#if macro
import haxe.Json;
import haxe.io.Path;
import haxe.macro.Context;
import haxe.macro.Expr.Metadata;
import haxe.macro.Type;
import haxe.macro.Type.AnonType;
import haxe.macro.Type.ClassField;
import haxe.macro.Type.ClassKind;
import haxe.macro.Type.ClassType;
import haxe.macro.Type.EnumField;
import haxe.macro.Type.EnumType;
import haxe.macro.Type.FieldKind;
import haxe.macro.Type.MetaAccess;
import haxe.macro.Type.ModuleType;
import haxe.macro.Type.TypeParameter;
import haxe.macro.Type.TypedExpr;
import haxe.macro.Type.TypedExprDef;
import haxe.macro.Type.TVar;
import haxe.macro.TypedExprTools;
import sys.FileSystem;
import sys.io.File;

/**
 * Ground-truth typer oracle extracted from OCaml Haxe 4.3.7 via
 * `Context.onAfterTyping`.
 *
 * Usage:
 *   -cp packages/typer/oracle
 *   --macro HaxeTyperOracle.install()
 *   -D oracle_out=out/typer-oracle/snapshot.jsonl
 *   -D oracle_packages=boring,std,tests,runtime,registry,haxe.crypto
 *
 * If `-D oracle_packages` is omitted or empty, emits all non-extern,
 * non-Haxe-builtin modules (unless `-D oracle_packages=*` is given).
 */
class HaxeTyperOracle {
	static final KEY_META_NAMES:Array<String> = [
		":dataClass",
		":valueType",
		":extension",
		":topLevel",
		":sharedHandle",
		":sealed",
		":allow",
		":build",
		":autoBuild",
		":generic",
		":inline",
		":pure",
		":keep",
		":native",
		":enum",
		":forward",
		":from",
		":to",
		":op",
		":arrayAccess",
		":resolve",
		":using",
		":extern",
		":coreType",
		":runtimeValue",
		":multiType",
		":transitive",
	];

	static final BUILTIN_MODULES:Map<String, Bool> = [
		"Std" => true,
		"StdTypes" => true,
		"String" => true,
		"StringTools" => true,
		"StringBuf" => true,
		"Array" => true,
		"Math" => true,
		"Int" => true,
		"Float" => true,
		"Bool" => true,
		"Void" => true,
		"Dynamic" => true,
		"Class" => true,
		"Enum" => true,
		"EnumValue" => true,
		"Type" => true,
		"Reflect" => true,
		"Sys" => true,
		"EReg" => true,
		"Date" => true,
		"DateTools" => true,
		"Xml" => true,
		"Lambda" => true,
		"IntIterator" => true,
		"HxOverrides" => true,
		"UInt" => true,
		"Single" => true,
		"Any" => true,
		"Iterable" => true,
		"Iterator" => true,
		"KeyValueIterable" => true,
		"KeyValueIterator" => true,
		"ArrayAccess" => true,
		"IMap" => true,
		"List" => true,
		"Map" => true,
		"ValueType" => true,
	];

	static var installed:Bool = false;

	public static function install():Void {
		if (installed) {
			return;
		}
		installed = true;
		Context.onAfterTyping(dumpModules);
	}

	static function dumpModules(types:Array<ModuleType>):Void {
		final outPath = Context.defined("oracle_out") ? Context.definedValue("oracle_out") : "out/typer-oracle/corpus.jsonl";
		final packageFilterRaw = Context.defined("oracle_packages") ? Context.definedValue("oracle_packages") : "";
		final packagePrefixes = parsePrefixes(packageFilterRaw);

		final entries:Array<{sortKey:String, module:String, name:String, json:String}> = [];
		final seenPaths = new Map<String, Bool>();

		for (mt in types) {
			switch (mt) {
				case ModuleType.TClassDecl(cRef):
					final c = cRef.get();
					if (c.isExtern) continue;
					if (!matchesFilter(c.module, c.pack, c.name, packagePrefixes)) continue;
					final path = fullPath(c.pack, c.name);
					final key = "class:" + c.module + ":" + path;
					if (seenPaths.exists(key)) continue;
					seenPaths.set(key, true);
					final record = serializeClass(c);
					entries.push({sortKey: key, module: c.module, name: path, json: Json.stringify(record)});

				case ModuleType.TEnumDecl(eRef):
					final e = eRef.get();
					if (e.isExtern) continue;
					if (!matchesFilter(e.module, e.pack, e.name, packagePrefixes)) continue;
					final path = fullPath(e.pack, e.name);
					final key = "enum:" + e.module + ":" + path;
					if (seenPaths.exists(key)) continue;
					seenPaths.set(key, true);
					final record = serializeEnum(e);
					entries.push({sortKey: key, module: e.module, name: path, json: Json.stringify(record)});

				case ModuleType.TTypeDecl(tRef):
					final td = tRef.get();
					if (!matchesFilter(td.module, td.pack, td.name, packagePrefixes)) continue;
					final path = fullPath(td.pack, td.name);
					final key = "typedef:" + td.module + ":" + path;
					if (seenPaths.exists(key)) continue;
					seenPaths.set(key, true);
					final record = serializeTypedef(td);
					entries.push({sortKey: key, module: td.module, name: path, json: Json.stringify(record)});

				case ModuleType.TAbstract(aRef):
					final a = aRef.get();
					if (a.isExtern) continue;
					if (!matchesFilter(a.module, a.pack, a.name, packagePrefixes)) continue;
					final path = fullPath(a.pack, a.name);
					final key = "abstract:" + a.module + ":" + path;
					if (seenPaths.exists(key)) continue;
					seenPaths.set(key, true);
					final record = serializeAbstract(a);
					entries.push({sortKey: key, module: a.module, name: path, json: Json.stringify(record)});
			}
		}

		entries.sort((a, b) -> {
			if (a.module != b.module) return a.module < b.module ? -1 : 1;
			if (a.name != b.name) return a.name < b.name ? -1 : 1;
			return a.sortKey < b.sortKey ? -1 : (a.sortKey > b.sortKey ? 1 : 0);
		});

		final dir = Path.directory(outPath);
		if (dir != null && dir.length > 0 && !FileSystem.exists(dir)) {
			FileSystem.createDirectory(dir);
		}

		final buf = new StringBuf();
		for (entry in entries) {
			buf.add(entry.json);
			buf.add("\n");
		}
		File.saveContent(outPath, buf.toString());
		Sys.println('[HaxeTyperOracle] wrote ${entries.length} types to ${outPath}');
	}

	static function parsePrefixes(raw:String):Array<String> {
		if (raw == null || StringTools.trim(raw).length == 0) {
			return [];
		}
		final out:Array<String> = [];
		for (part in raw.split(",")) {
			final trimmed = StringTools.trim(part);
			if (trimmed.length > 0) {
				out.push(trimmed);
			}
		}
		return out;
	}

	static function matchesFilter(module:String, pack:Array<String>, name:String, prefixes:Array<String>):Bool {
		if (prefixes.length > 0) {
			for (prefix in prefixes) {
				if (prefix == "*") return true;
				if (module == prefix || StringTools.startsWith(module, prefix + ".")) {
					return true;
				}
			}
			return false;
		}
		// Default mode: skip Haxe builtins and standard library internals.
		if (BUILTIN_MODULES.exists(module)) return false;
		if (pack.length > 0) {
			final root = pack[0];
			if (root == "js" || root == "sys" || root == "cpp" || root == "cs" || root == "java" || root == "jvm" || root == "hl" || root == "lua"
				|| root == "neko" || root == "php" || root == "python" || root == "eval" || root == "reflaxe" || root == "haxe") {
				return false;
			}
		}
		if (StringTools.endsWith(name, "_Impl_")) {
			// Still allow abstract impl classes if their abstract is included;
			// module check above already handles package scoping.
		}
		return true;
	}

	static function fullPath(pack:Array<String>, name:String):String {
		return pack.length > 0 ? pack.join(".") + "." + name : name;
	}

	static function serializeTypeParams(params:Array<TypeParameter>):Array<Dynamic> {
		final out:Array<Dynamic> = [];
		for (p in params) {
			final constraints:Array<String> = [];
			switch (followMono(p.t)) {
				case Type.TInst(cRef, _):
					switch (cRef.get().kind) {
						case ClassKind.KTypeParameter(cs):
							for (ct in cs) {
								constraints.push(formatType(ct));
							}
						default:
					}
				default:
			}
			out.push({name: p.name, constraints: constraints});
		}
		return out;
	}

	static function serializeMeta(meta:MetaAccess):Dynamic {
		final raw:Metadata = meta != null ? meta.get() : [];
		final flags:Array<String> = [];
		final allNames:Array<String> = [];
		final seenAll = new Map<String, Bool>();
		final seenFlag = new Map<String, Bool>();
		for (entry in raw) {
			if (!seenAll.exists(entry.name)) {
				seenAll.set(entry.name, true);
				allNames.push(entry.name);
			}
			if (KEY_META_NAMES.indexOf(entry.name) >= 0 && !seenFlag.exists(entry.name)) {
				seenFlag.set(entry.name, true);
				flags.push(entry.name);
			}
		}
		allNames.sort(cmpStr);
		flags.sort(cmpStr);
		return {
			flags: flags,
			all: allNames,
			dataClass: seenFlag.exists(":dataClass"),
			valueType: seenFlag.exists(":valueType"),
			extension: seenFlag.exists(":extension"),
			topLevel: seenFlag.exists(":topLevel"),
			sharedHandle: seenFlag.exists(":sharedHandle"),
			sealed: seenFlag.exists(":sealed"),
		};
	}

	static function serializeClass(c:ClassType):Dynamic {
		final isAbstractImpl = switch (c.kind) {
			case ClassKind.KAbstractImpl(_): true;
			default: false;
		};
		final abstractOf:Null<String> = switch (c.kind) {
			case ClassKind.KAbstractImpl(aRef): fullPath(aRef.get().pack, aRef.get().name);
			default: null;
		};

		final superClass:Null<Dynamic> = if (c.superClass != null) {
			final s = c.superClass.t.get();
			{
				path: fullPath(s.pack, s.name),
				params: c.superClass.params.map(t -> formatType(t)),
			};
		} else {
			null;
		};

		final interfaces:Array<Dynamic> = [];
		for (iface in c.interfaces) {
			final ic = iface.t.get();
			interfaces.push({
				path: fullPath(ic.pack, ic.name),
				params: iface.params.map(t -> formatType(t)),
			});
		}

		final instanceFields = c.fields.get().copy();
		instanceFields.sort((a, b) -> cmpStr(a.name, b.name));
		final staticFields = c.statics.get().copy();
		staticFields.sort((a, b) -> cmpStr(a.name, b.name));

		final ctor:Null<Dynamic> = c.constructor != null ? serializeClassField(c.constructor.get(), false, true) : null;

		return {
			schemaVersion: 1,
			module: c.module,
			name: c.name,
			path: fullPath(c.pack, c.name),
			kind: c.isInterface ? "interface" : "class",
			isExtern: c.isExtern,
			isPrivate: c.isPrivate,
			isFinal: c.isFinal,
			isAbstract: c.isAbstract,
			isAbstractImpl: isAbstractImpl,
			abstractOf: abstractOf,
			typeParams: serializeTypeParams(c.params),
			superClass: superClass,
			interfaces: interfaces,
			meta: serializeMeta(c.meta),
			constructor: ctor,
			fields: instanceFields.map(f -> serializeClassField(f, false, false)),
			statics: staticFields.map(f -> serializeClassField(f, true, false)),
		};
	}

	static function serializeClassField(f:ClassField, isStatic:Bool, isCtor:Bool):Dynamic {
		final isMethod = switch (f.kind) {
			case FieldKind.FMethod(_): true;
			default: false;
		};
		final fieldKindStr = isMethod ? "method" : "var";
		final canonicalType = formatType(f.type);
		final metaNames:Array<String> = [];
		final seenMeta = new Map<String, Bool>();
		if (f.meta != null) {
			for (m in f.meta.get()) {
				if (!seenMeta.exists(m.name)) {
					seenMeta.set(m.name, true);
					metaNames.push(m.name);
				}
			}
		}
		metaNames.sort(cmpStr);

		final base:Dynamic = {
			name: f.name,
			kind: fieldKindStr,
			isPublic: f.isPublic,
			isStatic: isStatic,
			isFinal: f.isFinal,
			isExtern: f.isExtern,
			isConstructor: isCtor,
			type: canonicalType,
			meta: metaNames,
		};

		if (isMethod) {
			final args:Array<Dynamic> = [];
			var retType = "Void";
			switch (followMono(f.type)) {
				case Type.TFun(fnArgs, fnRet):
					for (a in fnArgs) {
						args.push({name: a.name, opt: a.opt, type: formatType(a.t)});
					}
					retType = formatType(fnRet);
				default:
			}
			base.args = args;
			base.ret = retType;
			final body = f.expr();
			if (body != null) {
				final locals = collectLocals(body);
				final exprSummary = summarizeExpr(body);
				base.locals = locals;
				base.exprSummary = exprSummary;
			} else {
				base.locals = [];
				base.exprSummary = emptyExprSummary(false);
			}
		} else {
			final init = f.expr();
			base.hasInit = init != null;
			if (init != null) {
				base.initType = formatType(init.t);
			}
		}
		return base;
	}

	static function collectLocals(root:TypedExpr):Array<Dynamic> {
		final out:Array<Dynamic> = [];
		final seenIds = new Map<Int, Bool>();

		function recordVar(v:TVar):Void {
			if (seenIds.exists(v.id)) return;
			seenIds.set(v.id, true);
			out.push({
				name: v.name,
				type: formatType(v.t),
			});
		}

		// For a top-level TFunction, start inside its body so method parameters
		// aren't duplicated in locals (they are already listed in `args`).
		final startExpr = switch (root.expr) {
			case TypedExprDef.TFunction(tf): tf.expr;
			default: root;
		};

		function walk(e:TypedExpr):Void {
			if (e == null) return;
			switch (e.expr) {
				case TypedExprDef.TVar(v, init):
					recordVar(v);
					if (init != null) walk(init);
				case TypedExprDef.TFor(v, subject, body):
					recordVar(v);
					walk(subject);
					walk(body);
				case TypedExprDef.TTry(body, catches):
					walk(body);
					for (c in catches) {
						recordVar(c.v);
						walk(c.expr);
					}
				case TypedExprDef.TFunction(tf):
					for (a in tf.args) {
						recordVar(a.v);
					}
					walk(tf.expr);
				default:
					TypedExprTools.iter(e, walk);
			}
		}

		walk(startExpr);
		return out;
	}

	static function emptyExprSummary(hasExpr:Bool):Dynamic {
		return {
			hasExpr: hasExpr,
			nodeCount: 0,
			returnCount: 0,
			returnTypes: [],
			throwCount: 0,
			throwTypes: [],
			callCount: 0,
			callTypes: [],
			binopTypes: [],
			switchCount: 0,
			switchSubjectTypes: [],
			tryCount: 0,
			hasDynamicExpr: false,
			hasCastExpr: false,
			kindCounts: {},
		};
	}

	static function summarizeExpr(root:TypedExpr):Dynamic {
		var nodeCount = 0;
		var returnCount = 0;
		var throwCount = 0;
		var callCount = 0;
		var switchCount = 0;
		var tryCount = 0;
		var hasDynamicExpr = false;
		var hasCastExpr = false;

		final returnSet = new Map<String, Bool>();
		final throwSet = new Map<String, Bool>();
		final callSet = new Map<String, Bool>();
		final binopSet = new Map<String, Bool>();
		final switchSet = new Map<String, Bool>();
		final kindCounts = new Map<String, Int>();

		function bump(k:String):Void {
			final cur = kindCounts.exists(k) ? kindCounts.get(k) : 0;
			kindCounts.set(k, cur + 1);
		}

		function addSet(m:Map<String, Bool>, v:String):Void {
			m.set(v, true);
		}

		function walk(e:TypedExpr):Void {
			if (e == null) return;
			nodeCount++;
			switch (followMono(e.t)) {
				case Type.TDynamic(_):
					hasDynamicExpr = true;
				default:
			}
			switch (e.expr) {
				case TypedExprDef.TReturn(inner):
					bump("TReturn");
					returnCount++;
					addSet(returnSet, inner != null ? formatType(inner.t) : "Void");
				case TypedExprDef.TThrow(inner):
					bump("TThrow");
					throwCount++;
					addSet(throwSet, formatType(inner.t));
				case TypedExprDef.TCall(_, _):
					bump("TCall");
					callCount++;
					addSet(callSet, formatType(e.t));
				case TypedExprDef.TSwitch(subject, _, _):
					bump("TSwitch");
					switchCount++;
					addSet(switchSet, formatType(subject.t));
				case TypedExprDef.TTry(_, _):
					bump("TTry");
					tryCount++;
				case TypedExprDef.TCast(_, _):
					bump("TCast");
					hasCastExpr = true;
				case TypedExprDef.TVar(_, _):
					bump("TVar");
				case TypedExprDef.TIf(_, _, _):
					bump("TIf");
				case TypedExprDef.TFor(_, _, _):
					bump("TFor");
				case TypedExprDef.TWhile(_, _, _):
					bump("TWhile");
				case TypedExprDef.TNew(_, _, _):
					bump("TNew");
				case TypedExprDef.TFunction(_):
					bump("TFunction");
				case TypedExprDef.TField(_, _):
					bump("TField");
				case TypedExprDef.TArray(_, _):
					bump("TArray");
				case TypedExprDef.TBinop(_, _, _):
					bump("TBinop");
					addSet(binopSet, formatType(e.t));
				case TypedExprDef.TUnop(_, _, _):
					bump("TUnop");
				default:
			}
			TypedExprTools.iter(e, walk);
		}

		walk(root);

		final kcObj:Dynamic = {};
		final kcKeys = [for (k in kindCounts.keys()) k];
		kcKeys.sort(cmpStr);
		for (k in kcKeys) {
			Reflect.setField(kcObj, k, kindCounts.get(k));
		}

		return {
			hasExpr: true,
			nodeCount: nodeCount,
			returnCount: returnCount,
			returnTypes: sortedKeys(returnSet),
			throwCount: throwCount,
			throwTypes: sortedKeys(throwSet),
			callCount: callCount,
			callTypes: sortedKeys(callSet),
			binopTypes: sortedKeys(binopSet),
			switchCount: switchCount,
			switchSubjectTypes: sortedKeys(switchSet),
			tryCount: tryCount,
			hasDynamicExpr: hasDynamicExpr,
			hasCastExpr: hasCastExpr,
			kindCounts: kcObj,
		};
	}

	static function serializeEnum(e:EnumType):Dynamic {
		final ctors:Array<EnumField> = [];
		for (name in e.names) {
			final f = e.constructs.get(name);
			if (f != null) {
				ctors.push(f);
			}
		}
		ctors.sort((a, b) -> a.index - b.index);

		final serializedCtors:Array<Dynamic> = [];
		for (c in ctors) {
			final args:Array<Dynamic> = [];
			switch (followMono(c.type)) {
				case Type.TFun(fnArgs, _):
					for (a in fnArgs) {
						args.push({name: a.name, opt: a.opt, type: formatType(a.t)});
					}
				default:
			}
			serializedCtors.push({
				name: c.name,
				index: c.index,
				args: args,
			});
		}

		return {
			schemaVersion: 1,
			module: e.module,
			name: e.name,
			path: fullPath(e.pack, e.name),
			kind: "enum",
			isExtern: e.isExtern,
			isPrivate: e.isPrivate,
			typeParams: serializeTypeParams(e.params),
			meta: serializeMeta(e.meta),
			constructs: serializedCtors,
		};
	}

	static function serializeTypedef(td:haxe.macro.Type.DefType):Dynamic {
		return {
			schemaVersion: 1,
			module: td.module,
			name: td.name,
			path: fullPath(td.pack, td.name),
			kind: "typedef",
			isPrivate: td.isPrivate,
			typeParams: serializeTypeParams(td.params),
			meta: serializeMeta(td.meta),
			type: formatType(td.type),
		};
	}

	static function serializeAbstract(a:haxe.macro.Type.AbstractType):Dynamic {
		return {
			schemaVersion: 1,
			module: a.module,
			name: a.name,
			path: fullPath(a.pack, a.name),
			kind: "abstract",
			isExtern: a.isExtern,
			isPrivate: a.isPrivate,
			typeParams: serializeTypeParams(a.params),
			meta: serializeMeta(a.meta),
			underlying: formatType(a.type),
			from: a.from.map(item -> formatType(item.t)),
			to: a.to.map(item -> formatType(item.t)),
			fromFieldCount: a.from.filter(item -> item.field != null).length,
			toFieldCount: a.to.filter(item -> item.field != null).length,
			implPath: a.impl != null ? fullPath(a.impl.get().pack, a.impl.get().name) : null,
		};
	}

	static function followMono(t:Type):Type {
		return switch (t) {
			case Type.TMono(r):
				final inner = r.get();
				inner != null ? followMono(inner) : t;
			case Type.TLazy(f):
				followMono(f());
			default:
				t;
		};
	}

	/**
	 * Deterministic canonical type stringifier.
	 *
	 * Rules (documented in SCHEMA.md):
	 * - Follows `TMono` (bound) and `TLazy`; unbound `TMono` -> `"Unknown"`.
	 * - Preserves `Null<T>` explicitly (both `TAbstract(StdTypes.Null, [T])`
	 *   and `TType(StdTypes.Null, [T])`); simplifies `Null<Null<T>>` to `Null<T>`.
	 * - Preserves nominal typedefs (`TType`) without expanding their underlying type.
	 * - Type parameters (`KTypeParameter`) render as their bare name (`T`).
	 * - Function types omit parameter names: `(?Int, String) -> Bool`.
	 * - Anonymous structures sort fields alphabetically by name, prefix `final`
	 *   when `isFinal`, and guard against recursive cycles with `{...}`.
	 */
	public static function formatType(t:Type, ?seen:Array<AnonType>, depth:Int = 0):String {
		if (t == null) return "Unknown";
		if (depth > 16) return "...";
		if (seen == null) seen = [];

		return switch (t) {
			case Type.TMono(r):
				final inner = r.get();
				inner != null ? formatType(inner, seen, depth + 1) : "Unknown";

			case Type.TLazy(f):
				formatType(f(), seen, depth + 1);

			case Type.TType(tRef, params):
				final td = tRef.get();
				if (td.module == "StdTypes" && td.name == "Null" && params.length == 1) {
					formatNull(params[0], seen, depth + 1);
				} else {
					formatNominal(td.pack, td.name, params, seen, depth + 1);
				}

			case Type.TInst(cRef, params):
				final c = cRef.get();
				switch (c.kind) {
					case ClassKind.KTypeParameter(_):
						c.name;
					default:
						formatNominal(c.pack, c.name, params, seen, depth + 1);
				}

			case Type.TEnum(eRef, params):
				final e = eRef.get();
				formatNominal(e.pack, e.name, params, seen, depth + 1);

			case Type.TAbstract(aRef, params):
				final a = aRef.get();
				if (a.pack.length == 0 && a.name == "Null" && params.length == 1) {
					formatNull(params[0], seen, depth + 1);
				} else {
					formatNominal(a.pack, a.name, params, seen, depth + 1);
				}

			case Type.TFun(args, ret):
				final argStrs = [for (a in args) (a.opt ? "?" : "") + formatType(a.t, seen, depth + 1)];
				"(" + argStrs.join(", ") + ") -> " + formatType(ret, seen, depth + 1);

			case Type.TDynamic(null):
				"Dynamic";

			case Type.TDynamic(inner):
				"Dynamic<" + formatType(inner, seen, depth + 1) + ">";

			case Type.TAnonymous(aRef):
				final anon = aRef.get();
				if (seen.indexOf(anon) >= 0) {
					"{...}";
				} else {
					seen.push(anon);
					final sorted = anon.fields.copy();
					sorted.sort((a, b) -> cmpStr(a.name, b.name));
					final result = if (sorted.length == 0) {
						"{}";
					} else {
						final parts = [
							for (f in sorted)
								(f.isFinal ? "final " : "") + f.name + ": " + formatType(f.type, seen, depth + 1)
						];
						"{ " + parts.join(", ") + " }";
					};
					seen.pop();
					result;
				}
		};
	}

	static function formatNull(inner:Type, seen:Array<AnonType>, depth:Int):String {
		final formatted = formatType(inner, seen, depth);
		if (StringTools.startsWith(formatted, "Null<") && StringTools.endsWith(formatted, ">")) {
			return formatted;
		}
		return "Null<" + formatted + ">";
	}

	static function formatNominal(pack:Array<String>, name:String, params:Array<Type>, seen:Array<AnonType>, depth:Int):String {
		final base = fullPath(pack, name);
		if (params.length == 0) {
			return base;
		}
		final paramStrs = [for (p in params) formatType(p, seen, depth)];
		return base + "<" + paramStrs.join(", ") + ">";
	}

	static function sortedKeys(m:Map<String, Bool>):Array<String> {
		final keys = [for (k in m.keys()) k];
		keys.sort(cmpStr);
		return keys;
	}

	static function cmpStr(a:String, b:String):Int {
		return a < b ? -1 : (a > b ? 1 : 0);
	}
}
#end
