package typer;

import std.HashMap;
import std.StringBuf;
import typer.Ast.MetaEntry;
import typer.TypedAst.ClassKindMarker;
import typer.TypedAst.TypedAbstractDecl;
import typer.TypedAst.TypedCatch;
import typer.TypedAst.TypedClassDecl;
import typer.TypedAst.TypedEnumDecl;
import typer.TypedAst.TypedExpr;
import typer.TypedAst.TypedExprKind;
import typer.TypedAst.TypedField;
import typer.TypedAst.TypedFieldKind;
import typer.TypedAst.TypedFunc;
import typer.TypedAst.TypedModule;
import typer.TypedAst.TypedObjectField;
import typer.TypedAst.TypedProgram;
import typer.TypedAst.TypedSwitchCase;
import typer.TypedAst.TypedTypeDecl;
import typer.TypedAst.TypedTypedefDecl;
import typer.TypedAst.TypedVar;
import typer.Types.Ty;
import typer.Types.TyUtil;
import typer.Types.TypeParamInfo;

private typedef DumpEntry = {
	sortKey:String,
	module:String,
	path:String,
	json:String
}

private typedef ExprSummaryState = {
	nodeCount:Int,
	returnCount:Int,
	throwCount:Int,
	callCount:Int,
	switchCount:Int,
	tryCount:Int,
	hasDynamicExpr:Bool,
	hasCastExpr:Bool,
	returnSet:HashMap<String, Bool>,
	returnKeys:Array<String>,
	throwSet:HashMap<String, Bool>,
	throwKeys:Array<String>,
	callSet:HashMap<String, Bool>,
	callKeys:Array<String>,
	binopSet:HashMap<String, Bool>,
	binopKeys:Array<String>,
	switchSet:HashMap<String, Bool>,
	switchKeys:Array<String>,
	kindCounts:HashMap<String, Int>,
	kindKeys:Array<String>
}

private typedef LocalCollectState = {
	seenIds:HashMap<Int, Bool>,
	locals:Array<TypedVar>
}

/**
 * Deterministic canonical JSONL dumper matching packages/typer/oracle/SCHEMA.md
 * and HaxeTyperOracle.hx key-for-key and sort-order-for-sort-order.
 */
class CanonDump {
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
		":transitive"
	];

	public static function dumpProgram(program:TypedProgram, packagePrefixes:Array<String>):String {
		var entries:Array<DumpEntry> = [];
		var seenKeys = new HashMap<String, Bool>();
		var mi = 0;
		while (mi < program.modules.length) {
			var mod = program.modules[mi];
			if (matchesPackageFilter(mod.name, packagePrefixes)) {
				var ti = 0;
				while (ti < mod.types.length) {
					var decl = mod.types[ti];
					collectDeclEntry(mod.name, decl, seenKeys, entries);
					ti = ti + 1;
				}
			}
			mi = mi + 1;
		}
		sortEntries(entries);
		var buf = new StringBuf();
		var i = 0;
		while (i < entries.length) {
			buf.add(entries[i].json);
			buf.add("\n");
			i = i + 1;
		}
		return buf.toString();
	}

	public static function dumpModule(mod:TypedModule):Array<String> {
		var entries:Array<DumpEntry> = [];
		var seenKeys = new HashMap<String, Bool>();
		var ti = 0;
		while (ti < mod.types.length) {
			collectDeclEntry(mod.name, mod.types[ti], seenKeys, entries);
			ti = ti + 1;
		}
		sortEntries(entries);
		var out:Array<String> = [];
		var i = 0;
		while (i < entries.length) {
			out.push(entries[i].json);
			i = i + 1;
		}
		return out;
	}

	static function buildClassEntry(modName:String, c:TypedClassDecl, kindStr:String):Null<DumpEntry> {
		if (c.isExtern) {
			return null;
		}
		return {
			sortKey: "class:" + modName + ":" + c.fullName,
			module: modName,
			path: c.fullName,
			json: encodeClass(modName, c, kindStr)
		};
	}

	static function buildEnumEntry(modName:String, e:TypedEnumDecl):Null<DumpEntry> {
		if (e.isExtern) {
			return null;
		}
		return {
			sortKey: "enum:" + modName + ":" + e.fullName,
			module: modName,
			path: e.fullName,
			json: encodeEnum(modName, e)
		};
	}

	static function buildTypedefEntry(modName:String, td:TypedTypedefDecl):Null<DumpEntry> {
		return {
			sortKey: "typedef:" + modName + ":" + td.fullName,
			module: modName,
			path: td.fullName,
			json: encodeTypedef(modName, td)
		};
	}

	static function buildAbstractEntry(modName:String, a:TypedAbstractDecl):Null<DumpEntry> {
		if (a.isExtern) {
			return null;
		}
		return {
			sortKey: "abstract:" + modName + ":" + a.fullName,
			module: modName,
			path: a.fullName,
			json: encodeAbstract(modName, a)
		};
	}

	static function buildDeclEntry(modName:String, decl:TypedTypeDecl):Null<DumpEntry> {
		return switch (decl) {
			case TTDClass(c):
				buildClassEntry(modName, c, "class");
			case TTDInterface(c):
				buildClassEntry(modName, c, "interface");
			case TTDEnum(e):
				buildEnumEntry(modName, e);
			case TTDTypedef(td):
				buildTypedefEntry(modName, td);
			case TTDAbstract(a):
				buildAbstractEntry(modName, a);
		};
	}

	static function collectDeclEntry(modName:String, decl:TypedTypeDecl, seenKeys:HashMap<String, Bool>, entries:Array<DumpEntry>):Void {
		var entry = buildDeclEntry(modName, decl);
		if (entry != null && !seenKeys.exists(entry.sortKey)) {
			seenKeys.set(entry.sortKey, true);
			entries.push(entry);
		}
	}

	static function abstractOfKind(kind:ClassKindMarker):Null<String> {
		var res:Null<String> = null;
		switch (kind) {
			case KAbstractImpl(name):
				res = name;
			case KNormal, KExtension, KTopLevel:
				res = null;
		}
		return res;
	}

	static function encodeClass(modName:String, c:TypedClassDecl, kindStr:String):String {
		var abstractOf:Null<String> = abstractOfKind(c.classKind);
		var isAbstractImpl = abstractOf != null;
		var buf = new StringBuf();
		buf.add("{\"schemaVersion\":1");
		buf.add(",\"module\":");
		writeJsonString(buf, modName);
		buf.add(",\"name\":");
		writeJsonString(buf, c.name);
		buf.add(",\"path\":");
		writeJsonString(buf, c.fullName);
		buf.add(",\"kind\":");
		writeJsonString(buf, kindStr);
		buf.add(",\"isExtern\":");
		buf.add(c.isExtern ? "true" : "false");
		buf.add(",\"isPrivate\":");
		buf.add(c.isPrivate ? "true" : "false");
		buf.add(",\"isFinal\":");
		buf.add(c.isFinal ? "true" : "false");
		buf.add(",\"isAbstract\":");
		buf.add(c.isAbstract ? "true" : "false");
		buf.add(",\"isAbstractImpl\":");
		buf.add(isAbstractImpl ? "true" : "false");
		buf.add(",\"abstractOf\":");
		if (abstractOf != null) {
			writeJsonString(buf, abstractOf);
		} else {
			buf.add("null");
		}
		buf.add(",\"typeParams\":");
		writeTypeParams(buf, c.typeParams);
		buf.add(",\"superClass\":");
		if (c.superClass != null) {
			writeNamedTypeRef(buf, c.superClass);
		} else {
			buf.add("null");
		}
		buf.add(",\"interfaces\":[");
		var ii = 0;
		while (ii < c.interfaces.length) {
			if (ii > 0) {
				buf.add(",");
			}
			writeNamedTypeRef(buf, c.interfaces[ii]);
			ii = ii + 1;
		}
		buf.add("],\"meta\":");
		writeMeta(buf, c.meta);
		buf.add(",\"constructor\":");
		if (c.ctor != null) {
			writeClassField(buf, c.ctor, false, true);
		} else {
			buf.add("null");
		}
		var sortedFields = copyFieldsSorted(c.fields);
		buf.add(",\"fields\":[");
		var fi = 0;
		while (fi < sortedFields.length) {
			if (fi > 0) {
				buf.add(",");
			}
			writeClassField(buf, sortedFields[fi], false, false);
			fi = fi + 1;
		}
		buf.add("]");
		var sortedStatics = copyFieldsSorted(c.statics);
		buf.add(",\"statics\":[");
		var si = 0;
		while (si < sortedStatics.length) {
			if (si > 0) {
				buf.add(",");
			}
			writeClassField(buf, sortedStatics[si], true, false);
			si = si + 1;
		}
		buf.add("]}");
		return buf.toString();
	}

	static function encodeEnum(modName:String, e:TypedEnumDecl):String {
		var sortedCtors = e.ctors.copy();
		var a = 1;
		while (a < sortedCtors.length) {
			var cur = sortedCtors[a];
			var b = a - 1;
			while (b >= 0 && sortedCtors[b].index > cur.index) {
				sortedCtors[b + 1] = sortedCtors[b];
				b = b - 1;
			}
			sortedCtors[b + 1] = cur;
			a = a + 1;
		}
		var buf = new StringBuf();
		buf.add("{\"schemaVersion\":1");
		buf.add(",\"module\":");
		writeJsonString(buf, modName);
		buf.add(",\"name\":");
		writeJsonString(buf, e.name);
		buf.add(",\"path\":");
		writeJsonString(buf, e.fullName);
		buf.add(",\"kind\":\"enum\"");
		buf.add(",\"isExtern\":");
		buf.add(e.isExtern ? "true" : "false");
		buf.add(",\"isPrivate\":");
		buf.add(e.isPrivate ? "true" : "false");
		buf.add(",\"typeParams\":");
		writeTypeParams(buf, e.typeParams);
		buf.add(",\"meta\":");
		writeMeta(buf, e.meta);
		buf.add(",\"constructs\":[");
		var ci = 0;
		while (ci < sortedCtors.length) {
			if (ci > 0) {
				buf.add(",");
			}
			var ctor = sortedCtors[ci];
			buf.add("{\"name\":");
			writeJsonString(buf, ctor.name);
			buf.add(",\"index\":");
			buf.add(Std.string(ctor.index));
			buf.add(",\"args\":[");
			var ai = 0;
			while (ai < ctor.args.length) {
				if (ai > 0) {
					buf.add(",");
				}
				var arg = ctor.args[ai];
				buf.add("{\"name\":");
				writeJsonString(buf, arg.name);
				buf.add(",\"opt\":false,\"type\":");
				writeJsonString(buf, TyUtil.formatCanonical(arg.ty));
				buf.add("}");
				ai = ai + 1;
			}
			buf.add("]}");
			ci = ci + 1;
		}
		buf.add("]}");
		return buf.toString();
	}

	static function encodeTypedef(modName:String, td:TypedTypedefDecl):String {
		var buf = new StringBuf();
		buf.add("{\"schemaVersion\":1");
		buf.add(",\"module\":");
		writeJsonString(buf, modName);
		buf.add(",\"name\":");
		writeJsonString(buf, td.name);
		buf.add(",\"path\":");
		writeJsonString(buf, td.fullName);
		buf.add(",\"kind\":\"typedef\"");
		buf.add(",\"isPrivate\":");
		buf.add(td.isPrivate ? "true" : "false");
		buf.add(",\"typeParams\":");
		writeTypeParams(buf, td.typeParams);
		buf.add(",\"meta\":");
		writeMeta(buf, td.meta);
		buf.add(",\"type\":");
		writeJsonString(buf, TyUtil.formatCanonical(td.target));
		buf.add("}");
		return buf.toString();
	}

	static function encodeAbstract(modName:String, a:TypedAbstractDecl):String {
		var buf = new StringBuf();
		buf.add("{\"schemaVersion\":1");
		buf.add(",\"module\":");
		writeJsonString(buf, modName);
		buf.add(",\"name\":");
		writeJsonString(buf, a.name);
		buf.add(",\"path\":");
		writeJsonString(buf, a.fullName);
		buf.add(",\"kind\":\"abstract\"");
		buf.add(",\"isExtern\":");
		buf.add(a.isExtern ? "true" : "false");
		buf.add(",\"isPrivate\":");
		buf.add(a.isPrivate ? "true" : "false");
		buf.add(",\"typeParams\":");
		writeTypeParams(buf, a.typeParams);
		buf.add(",\"meta\":");
		writeMeta(buf, a.meta);
		buf.add(",\"underlying\":");
		writeJsonString(buf, TyUtil.formatCanonical(a.underlying));
		buf.add(",\"from\":[");
		var fi = 0;
		while (fi < a.fromTypes.length) {
			if (fi > 0) {
				buf.add(",");
			}
			writeJsonString(buf, TyUtil.formatCanonical(a.fromTypes[fi]));
			fi = fi + 1;
		}
		buf.add("],\"to\":[");
		var ti = 0;
		while (ti < a.toTypes.length) {
			if (ti > 0) {
				buf.add(",");
			}
			writeJsonString(buf, TyUtil.formatCanonical(a.toTypes[ti]));
			ti = ti + 1;
		}
		buf.add("],\"fromFieldCount\":");
		buf.add(Std.string(a.fromFieldCount));
		buf.add(",\"toFieldCount\":");
		buf.add(Std.string(a.toFieldCount));
		buf.add(",\"implPath\":");
		if (a.implFullName.length > 0) {
			writeJsonString(buf, a.implFullName);
		} else {
			buf.add("null");
		}
		buf.add("}");
		return buf.toString();
	}

	static function isMethodKind(kind:TypedFieldKind):Bool {
		var res = false;
		switch (kind) {
			case TFKMethod(_):
				res = true;
			case TFKVar(_, _):
				res = false;
		}
		return res;
	}

	static function writeClassField(buf:StringBuf, f:TypedField, isStatic:Bool, isCtor:Bool):Void {
		var isMethod = isMethodKind(f.kind);
		buf.add("{\"name\":");
		writeJsonString(buf, f.name);
		buf.add(",\"kind\":");
		writeJsonString(buf, isMethod ? "method" : "var");
		buf.add(",\"isPublic\":");
		buf.add(f.isPublic ? "true" : "false");
		buf.add(",\"isStatic\":");
		buf.add(isStatic ? "true" : "false");
		buf.add(",\"isFinal\":");
		buf.add(f.isFinal ? "true" : "false");
		buf.add(",\"isExtern\":");
		buf.add(f.isExtern ? "true" : "false");
		buf.add(",\"isConstructor\":");
		buf.add(isCtor ? "true" : "false");
		buf.add(",\"type\":");
		writeJsonString(buf, TyUtil.formatCanonical(f.ty));
		buf.add(",\"meta\":");
		writeStringArray(buf, collectMetaNames(f.meta));
		switch (f.kind) {
			case TFKMethod(func):
				writeMethodDetails(buf, f, func);
			case TFKVar(_, _):
				writeVarDetails(buf, f);
		}
		buf.add("}");
	}

	static function extractOptionalFlags(fnArgs:Array<typer.Types.FnArg>):Array<Bool> {
		var out:Array<Bool> = [];
		var fai = 0;
		while (fai < fnArgs.length) {
			out.push(fnArgs[fai].isOptional);
			fai = fai + 1;
		}
		return out;
	}

	static function collectFnArgOptionalFlags(ty:Ty):Array<Bool> {
		var flags:Array<Bool> = [];
		switch (TyUtil.followMono(ty)) {
			case TyFn(fnArgs, _):
				flags = extractOptionalFlags(fnArgs);
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				flags = [];
		}
		return flags;
	}

	static function writeMethodDetails(buf:StringBuf, f:TypedField, func:TypedFunc):Void {
		var fnArgFlags:Array<Bool> = collectFnArgOptionalFlags(f.ty);
		buf.add(",\"args\":[");
		var ai = 0;
		while (ai < func.args.length) {
			if (ai > 0) {
				buf.add(",");
			}
			var arg = func.args[ai];
			var isOpt = ai < fnArgFlags.length ? fnArgFlags[ai] : false;
			buf.add("{\"name\":");
			writeJsonString(buf, arg.name);
			buf.add(",\"opt\":");
			buf.add(isOpt ? "true" : "false");
			buf.add(",\"type\":");
			writeJsonString(buf, TyUtil.formatCanonical(arg.ty));
			buf.add("}");
			ai = ai + 1;
		}
		buf.add("],\"ret\":");
		writeJsonString(buf, TyUtil.formatCanonical(func.retTy));
		var body = func.body;
		if (body != null) {
			var lstate:LocalCollectState = {seenIds: new HashMap<Int, Bool>(), locals: []};
			var ai2 = 0;
			while (ai2 < func.args.length) {
				lstate.seenIds.set(func.args[ai2].id, true);
				ai2 = ai2 + 1;
			}
			collectLocals(body, lstate);
			buf.add(",\"locals\":[");
			var li = 0;
			while (li < lstate.locals.length) {
				if (li > 0) {
					buf.add(",");
				}
				var lv = lstate.locals[li];
				buf.add("{\"name\":");
				writeJsonString(buf, lv.name);
				buf.add(",\"type\":");
				writeJsonString(buf, TyUtil.formatCanonical(lv.ty));
				buf.add("}");
				li = li + 1;
			}
			buf.add("],\"exprSummary\":");
			var es = newExprSummary();
			walkSummary(body, es);
			writeExprSummary(buf, es, true);
		} else {
			buf.add(",\"locals\":[],\"exprSummary\":");
			writeExprSummary(buf, newExprSummary(), false);
		}
	}

	static function writeVarDetails(buf:StringBuf, f:TypedField):Void {
		var init = f.init;
		var hasInit = init != null;
		buf.add(",\"hasInit\":");
		buf.add(hasInit ? "true" : "false");
		if (init != null) {
			buf.add(",\"initType\":");
			writeJsonString(buf, TyUtil.formatCanonical(init.ty));
		}
	}

	static function collectLocalsArr(arr:Array<TypedExpr>, st:LocalCollectState):Void {
		var i = 0;
		while (i < arr.length) {
			collectLocals(arr[i], st);
			i = i + 1;
		}
	}

	static function collectLocalsCatches(catches:Array<TypedCatch>, st:LocalCollectState):Void {
		var ci = 0;
		while (ci < catches.length) {
			recordLocal(catches[ci].local, st);
			collectLocals(catches[ci].body, st);
			ci = ci + 1;
		}
	}

	static function collectLocalsFn(func:TypedFunc, st:LocalCollectState):Void {
		var ai = 0;
		while (ai < func.args.length) {
			recordLocal(func.args[ai], st);
			ai = ai + 1;
		}
		if (func.body != null) {
			collectLocals(func.body, st);
		}
	}

	static function collectLocalsCases(cases:Array<TypedSwitchCase>, st:LocalCollectState):Void {
		var ci = 0;
		while (ci < cases.length) {
			var c = cases[ci];
			var vi = 0;
			while (vi < c.values.length) {
				collectLocals(c.values[vi], st);
				vi = vi + 1;
			}
			collectLocals(c.body, st);
			ci = ci + 1;
		}
	}

	static function collectLocalsFields(fields:Array<TypedObjectField>, st:LocalCollectState):Void {
		var i = 0;
		while (i < fields.length) {
			collectLocals(fields[i].expr, st);
			i = i + 1;
		}
	}

	static function collectLocalsOpt(e:Null<TypedExpr>, st:LocalCollectState):Void {
		if (e != null) {
			collectLocals(e, st);
		}
	}

	static function collectLocals(e:TypedExpr, st:LocalCollectState):Void {
		switch (e.kind) {
			case TVar(v, init):
				recordLocal(v, st);
				collectLocalsOpt(init, st);
			case TTry(body, catches):
				collectLocals(body, st);
				collectLocalsCatches(catches, st);
			case TFunction(func):
				collectLocalsFn(func, st);
			case TConst(_), TLocal(_), TTypeExpr(_), TBreak, TContinue:
				
			case TArray(t, idx):
				collectLocals(t, st);
				collectLocals(idx, st);
			case TBinOp(_, lhs, rhs):
				collectLocals(lhs, st);
				collectLocals(rhs, st);
			case TUnOp(_, _, opd):
				collectLocals(opd, st);
			case TField(t, _, _):
				collectLocals(t, st);
			case TCall(callee, args):
				collectLocals(callee, st);
				collectLocalsArr(args, st);
			case TNew(_, _, args):
				collectLocalsArr(args, st);
			case TBlock(stmts):
				collectLocalsArr(stmts, st);
			case TIf(cond, thenB, elseB):
				collectLocals(cond, st);
				collectLocals(thenB, st);
				collectLocalsOpt(elseB, st);
			case TWhile(cond, body, _):
				collectLocals(cond, st);
				collectLocals(body, st);
			case TSwitch(subj, cases, defB):
				collectLocals(subj, st);
				collectLocalsCases(cases, st);
				collectLocalsOpt(defB, st);
			case TReturn(v):
				collectLocalsOpt(v, st);
			case TThrow(v):
				collectLocals(v, st);
			case TCast(inner, _):
				collectLocals(inner, st);
			case TArrayDecl(elems):
				collectLocalsArr(elems, st);
			case TObjectDecl(fields):
				collectLocalsFields(fields, st);
			case TMeta(_, inner):
				collectLocals(inner, st);
			case TEnumIndex(inner):
				collectLocals(inner, st);
			case TEnumParameter(inner, _, _, _):
				collectLocals(inner, st);
		}
	}

	static function recordLocal(v:TypedVar, st:LocalCollectState):Void {
		if (!st.seenIds.exists(v.id)) {
			st.seenIds.set(v.id, true);
			st.locals.push(v);
		}
	}

	static function newExprSummary():ExprSummaryState {
		return {
			nodeCount: 0,
			returnCount: 0,
			throwCount: 0,
			callCount: 0,
			switchCount: 0,
			tryCount: 0,
			hasDynamicExpr: false,
			hasCastExpr: false,
			returnSet: new HashMap<String, Bool>(),
			returnKeys: [],
			throwSet: new HashMap<String, Bool>(),
			throwKeys: [],
			callSet: new HashMap<String, Bool>(),
			callKeys: [],
			binopSet: new HashMap<String, Bool>(),
			binopKeys: [],
			switchSet: new HashMap<String, Bool>(),
			switchKeys: [],
			kindCounts: new HashMap<String, Int>(),
			kindKeys: []
		};
	}

	static function addSetKey(set:HashMap<String, Bool>, keys:Array<String>, val:String):Void {
		if (!set.exists(val)) {
			set.set(val, true);
			keys.push(val);
		}
	}

	static function bumpKind(st:ExprSummaryState, k:String):Void {
		var cur = st.kindCounts.get(k);
		if (cur == null) {
			st.kindCounts.set(k, 1);
			st.kindKeys.push(k);
		} else {
			st.kindCounts.set(k, cur + 1);
		}
	}

	static function walkSummaryArr(arr:Array<TypedExpr>, st:ExprSummaryState):Void {
		var i = 0;
		while (i < arr.length) {
			walkSummary(arr[i], st);
			i = i + 1;
		}
	}

	static function walkSummaryCases(cases:Array<TypedSwitchCase>, st:ExprSummaryState):Void {
		var ci = 0;
		while (ci < cases.length) {
			var c = cases[ci];
			var vi = 0;
			while (vi < c.values.length) {
				walkSummary(c.values[vi], st);
				vi = vi + 1;
			}
			walkSummary(c.body, st);
			ci = ci + 1;
		}
	}

	static function walkSummaryCatches(catches:Array<TypedCatch>, st:ExprSummaryState):Void {
		var ci = 0;
		while (ci < catches.length) {
			walkSummary(catches[ci].body, st);
			ci = ci + 1;
		}
	}

	static function walkSummaryFields(fields:Array<TypedObjectField>, st:ExprSummaryState):Void {
		var i = 0;
		while (i < fields.length) {
			walkSummary(fields[i].expr, st);
			i = i + 1;
		}
	}

	static function isDynamicTy(ty:Ty):Bool {
		var res = false;
		switch (TyUtil.followMono(ty)) {
			case TyDynamic(_):
				res = true;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_),
				TyClass(_, _), TyInterface(_, _), TyEnum(_, _),
				TyAbstract(_, _, _), TyTypedef(_, _, _), TyAnon(_),
				TyFn(_, _), TyParam(_), TyMono(_), TyTypeRef(_), TyError:
				res = false;
		}
		return res;
	}

	static function walkSummaryOpt(e:Null<TypedExpr>, st:ExprSummaryState):Void {
		if (e != null) {
			walkSummary(e, st);
		}
	}

	static function walkSummary(e:TypedExpr, st:ExprSummaryState):Void {
		st.nodeCount = st.nodeCount + 1;
		if (isDynamicTy(e.ty)) {
			st.hasDynamicExpr = true;
		}
		switch (e.kind) {
			case TReturn(inner):
				bumpKind(st, "TReturn");
				st.returnCount = st.returnCount + 1;
				addSetKey(st.returnSet, st.returnKeys, inner != null ? TyUtil.formatCanonical(inner.ty) : "Void");
				walkSummaryOpt(inner, st);
			case TThrow(inner):
				bumpKind(st, "TThrow");
				st.throwCount = st.throwCount + 1;
				addSetKey(st.throwSet, st.throwKeys, TyUtil.formatCanonical(inner.ty));
				walkSummary(inner, st);
			case TCall(callee, args):
				bumpKind(st, "TCall");
				st.callCount = st.callCount + 1;
				addSetKey(st.callSet, st.callKeys, TyUtil.formatCanonical(e.ty));
				walkSummary(callee, st);
				walkSummaryArr(args, st);
			case TSwitch(subj, cases, defB):
				bumpKind(st, "TSwitch");
				st.switchCount = st.switchCount + 1;
				addSetKey(st.switchSet, st.switchKeys, TyUtil.formatCanonical(subj.ty));
				walkSummary(subj, st);
				walkSummaryCases(cases, st);
				walkSummaryOpt(defB, st);
			case TTry(body, catches):
				bumpKind(st, "TTry");
				st.tryCount = st.tryCount + 1;
				walkSummary(body, st);
				walkSummaryCatches(catches, st);
			case TCast(inner, _):
				bumpKind(st, "TCast");
				st.hasCastExpr = true;
				walkSummary(inner, st);
			case TVar(_, init):
				bumpKind(st, "TVar");
				walkSummaryOpt(init, st);
			case TIf(cond, thenB, elseB):
				bumpKind(st, "TIf");
				walkSummary(cond, st);
				walkSummary(thenB, st);
				walkSummaryOpt(elseB, st);
			case TWhile(cond, body, _):
				bumpKind(st, "TWhile");
				walkSummary(cond, st);
				walkSummary(body, st);
			case TNew(_, _, args):
				bumpKind(st, "TNew");
				walkSummaryArr(args, st);
			case TFunction(func):
				bumpKind(st, "TFunction");
				walkSummaryOpt(func.body, st);
			case TField(target, _, _):
				bumpKind(st, "TField");
				walkSummary(target, st);
			case TArray(target, idx):
				bumpKind(st, "TArray");
				walkSummary(target, st);
				walkSummary(idx, st);
			case TBinOp(_, lhs, rhs):
				bumpKind(st, "TBinop");
				addSetKey(st.binopSet, st.binopKeys, TyUtil.formatCanonical(e.ty));
				walkSummary(lhs, st);
				walkSummary(rhs, st);
			case TUnOp(_, _, opd):
				bumpKind(st, "TUnop");
				walkSummary(opd, st);
			case TBlock(stmts):
				walkSummaryArr(stmts, st);
			case TArrayDecl(elems):
				walkSummaryArr(elems, st);
			case TObjectDecl(fields):
				walkSummaryFields(fields, st);
			case TMeta(_, inner):
				walkSummary(inner, st);
			case TEnumIndex(inner):
				walkSummary(inner, st);
			case TEnumParameter(inner, _, _, _):
				walkSummary(inner, st);
			case TConst(_), TLocal(_), TTypeExpr(_), TBreak, TContinue:
				
		}
	}

	static function writeExprSummary(buf:StringBuf, st:ExprSummaryState, hasExpr:Bool):Void {
		sortStrings(st.returnKeys);
		sortStrings(st.throwKeys);
		sortStrings(st.callKeys);
		sortStrings(st.binopKeys);
		sortStrings(st.switchKeys);
		sortStrings(st.kindKeys);
		buf.add("{\"hasExpr\":");
		buf.add(hasExpr ? "true" : "false");
		buf.add(",\"nodeCount\":");
		buf.add(Std.string(st.nodeCount));
		buf.add(",\"returnCount\":");
		buf.add(Std.string(st.returnCount));
		buf.add(",\"returnTypes\":");
		writeStringArray(buf, st.returnKeys);
		buf.add(",\"throwCount\":");
		buf.add(Std.string(st.throwCount));
		buf.add(",\"throwTypes\":");
		writeStringArray(buf, st.throwKeys);
		buf.add(",\"callCount\":");
		buf.add(Std.string(st.callCount));
		buf.add(",\"callTypes\":");
		writeStringArray(buf, st.callKeys);
		buf.add(",\"binopTypes\":");
		writeStringArray(buf, st.binopKeys);
		buf.add(",\"switchCount\":");
		buf.add(Std.string(st.switchCount));
		buf.add(",\"switchSubjectTypes\":");
		writeStringArray(buf, st.switchKeys);
		buf.add(",\"tryCount\":");
		buf.add(Std.string(st.tryCount));
		buf.add(",\"hasDynamicExpr\":");
		buf.add(st.hasDynamicExpr ? "true" : "false");
		buf.add(",\"hasCastExpr\":");
		buf.add(st.hasCastExpr ? "true" : "false");
		buf.add(",\"kindCounts\":{");
		var ki = 0;
		while (ki < st.kindKeys.length) {
			if (ki > 0) {
				buf.add(",");
			}
			var k = st.kindKeys[ki];
			var v = st.kindCounts.get(k);
			var count:Int = v != null ? v : 0;
			writeJsonString(buf, k);
			buf.add(":");
			buf.add(Std.string(count));
			ki = ki + 1;
		}
		buf.add("}}");
	}

	static function writeTypeParams(buf:StringBuf, params:Array<TypeParamInfo>):Void {
		buf.add("[");
		var i = 0;
		while (i < params.length) {
			if (i > 0) {
				buf.add(",");
			}
			var p = params[i];
			buf.add("{\"name\":");
			writeJsonString(buf, p.name);
			buf.add(",\"constraints\":[");
			var ci = 0;
			while (ci < p.constraints.length) {
				if (ci > 0) {
					buf.add(",");
				}
				writeJsonString(buf, TyUtil.formatCanonical(p.constraints[ci]));
				ci = ci + 1;
			}
			buf.add("]}");
			i = i + 1;
		}
		buf.add("]");
	}

	static function writeNamedTypeRef(buf:StringBuf, ty:Ty):Void {
		var path = "";
		var params:Array<Ty> = [];
		switch (TyUtil.followMono(ty)) {
			case TyClass(fullName, ps):
				path = fullName;
				params = ps;
			case TyInterface(fullName, ps):
				path = fullName;
				params = ps;
			case TyEnum(fullName, ps):
				path = fullName;
				params = ps;
			case TyAbstract(fullName, ps, _):
				path = fullName;
				params = ps;
			case TyTypedef(fullName, ps, _):
				path = fullName;
				params = ps;
			case TyVoid, TyBool, TyInt, TyFloat, TyString, TyNull(_), TyAnon(_), TyFn(_, _), TyParam(_), TyMono(_), TyDynamic(_), TyTypeRef(_), TyError:
				path = TyUtil.formatCanonical(ty);
		}
		buf.add("{\"path\":");
		writeJsonString(buf, path);
		buf.add(",\"params\":[");
		var i = 0;
		while (i < params.length) {
			if (i > 0) {
				buf.add(",");
			}
			writeJsonString(buf, TyUtil.formatCanonical(params[i]));
			i = i + 1;
		}
		buf.add("]}");
	}

	static function writeMeta(buf:StringBuf, meta:Array<MetaEntry>):Void {
		var allNames = collectMetaNames(meta);
		var flags:Array<String> = [];
		var flagSet = new HashMap<String, Bool>();
		var i = 0;
		while (i < allNames.length) {
			var n = allNames[i];
			if (isKeyMeta(n) && !flagSet.exists(n)) {
				flagSet.set(n, true);
				flags.push(n);
			}
			i = i + 1;
		}
		sortStrings(flags);
		buf.add("{\"flags\":");
		writeStringArray(buf, flags);
		buf.add(",\"all\":");
		writeStringArray(buf, allNames);
		buf.add(",\"dataClass\":");
		buf.add(flagSet.exists(":dataClass") ? "true" : "false");
		buf.add(",\"valueType\":");
		buf.add(flagSet.exists(":valueType") ? "true" : "false");
		buf.add(",\"extension\":");
		buf.add(flagSet.exists(":extension") ? "true" : "false");
		buf.add(",\"topLevel\":");
		buf.add(flagSet.exists(":topLevel") ? "true" : "false");
		buf.add(",\"sharedHandle\":");
		buf.add(flagSet.exists(":sharedHandle") ? "true" : "false");
		buf.add(",\"sealed\":");
		buf.add(flagSet.exists(":sealed") ? "true" : "false");
		buf.add("}");
	}

	static function collectMetaNames(meta:Array<MetaEntry>):Array<String> {
		var seen = new HashMap<String, Bool>();
		var out:Array<String> = [];
		var i = 0;
		while (i < meta.length) {
			var m = meta[i];
			var nm = m.isColon ? ":" + m.name : m.name;
			if (!seen.exists(nm)) {
				seen.set(nm, true);
				out.push(nm);
			}
			i = i + 1;
		}
		sortStrings(out);
		return out;
	}

	static function isKeyMeta(name:String):Bool {
		var i = 0;
		while (i < KEY_META_NAMES.length) {
			if (KEY_META_NAMES[i] == name) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function copyFieldsSorted(fields:Array<TypedField>):Array<TypedField> {
		var out = fields.copy();
		var a = 1;
		while (a < out.length) {
			var cur = out[a];
			var b = a - 1;
			while (b >= 0 && out[b].name > cur.name) {
				out[b + 1] = out[b];
				b = b - 1;
			}
			out[b + 1] = cur;
			a = a + 1;
		}
		return out;
	}

	static function sortEntries(entries:Array<DumpEntry>):Void {
		var a = 1;
		while (a < entries.length) {
			var cur = entries[a];
			var b = a - 1;
			while (b >= 0 && cmpEntry(entries[b], cur) > 0) {
				entries[b + 1] = entries[b];
				b = b - 1;
			}
			entries[b + 1] = cur;
			a = a + 1;
		}
	}

	static function cmpEntry(a:DumpEntry, b:DumpEntry):Int {
		if (a.module != b.module) {
			return a.module < b.module ? -1 : 1;
		}
		if (a.path != b.path) {
			return a.path < b.path ? -1 : 1;
		}
		if (a.sortKey != b.sortKey) {
			return a.sortKey < b.sortKey ? -1 : 1;
		}
		return 0;
	}

	static function matchesPackageFilter(modName:String, prefixes:Array<String>):Bool {
		if (prefixes.length == 0) {
			return true;
		}
		var i = 0;
		while (i < prefixes.length) {
			var p = prefixes[i];
			if (p == "*" || modName == p || StringTools.startsWith(modName, p + ".")) {
				return true;
			}
			i = i + 1;
		}
		return false;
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

	static function writeStringArray(buf:StringBuf, items:Array<String>):Void {
		buf.add("[");
		var i = 0;
		while (i < items.length) {
			if (i > 0) {
				buf.add(",");
			}
			writeJsonString(buf, items[i]);
			i = i + 1;
		}
		buf.add("]");
	}

	public static function writeJsonString(buf:StringBuf, s:String):Void {
		buf.add("\"");
		var i = 0;
		var len = s.length;
		while (i < len) {
			var c = s.charCodeAt(i);
			if (c == 34) {
				buf.add("\\\"");
			} else if (c == 92) {
				buf.add("\\\\");
			} else if (c == 8) {
				buf.add("\\b");
			} else if (c == 12) {
				buf.add("\\f");
			} else if (c == 10) {
				buf.add("\\n");
			} else if (c == 13) {
				buf.add("\\r");
			} else if (c == 9) {
				buf.add("\\t");
			} else if (c != null && c < 32) {
				buf.add("\\u00");
				buf.add(hexByte(c));
			} else if (c != null) {
				buf.addChar(c);
			}
			i = i + 1;
		}
		buf.add("\"");
	}

	static function hexByte(v:Int):String {
		var hex = "0123456789abcdef";
		return hex.charAt((v >>> 4) & 0xF) + hex.charAt(v & 0xF);
	}
}
