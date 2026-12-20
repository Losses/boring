package typer;

import haxe.io.Bytes;
import std.HashMap;
import std.StringBuf;
import typer.Ast.BinOp;
import typer.Ast.UnOp;
import typer.TypedAst.TypedConst;
import typer.TypedAst.TypedExpr;
import typer.TypedAst.TypedField;
import typer.TypedAst.TypedFieldKind;
import typer.TypedAst.TypedFunc;
import typer.TypedAst.TypedModule;
import typer.TypedAst.TypedTypeDecl;
import typer.TypedAst.TypedVar;
import typer.Types.FloatRole;
import typer.Types.ReprRole;
import typer.Types.Ty;
import typer.Types.TyUtil;

typedef BirEmitOptions = {
	includeSmap:Bool,
	untrustedPlugin:Bool
}

typedef BirEmitResult = {
	bytes:Bytes,
	signatureHash:String,
	bodyHash:String,
	contentHash:String,
	declCount:Int,
	fnCount:Int,
	poolStringCount:Int,
	bodyConstCount:Int,
	smapEntryCount:Int,
	hasSmap:Bool
}

private typedef BirMetaDecl = {
	declOrder:Int,
	declKind:Int,
	namePoolIdx:Int,
	capFlags:Int,
	isPub:Int,
	reprRole:Int
}

private typedef BirSigDesc = {
	kind:Int,
	nameIdx:Int,
	detailIdx:Int
}

private typedef BirFnRecord = {
	fnIdx:Int,
	nameIdx:Int,
	locals:Array<TypedVar>,
	body:Null<TypedExpr>,
	code:Array<Int>
}

private typedef BirSmapEntry = {
	kind:Int,
	itemIdx:Int,
	line:Int,
	col:Int
}

private typedef BirSection = {
	id:Int,
	flags:Int,
	payload:Array<Int>
}

private typedef BirState = {
	poolStrings:Array<String>,
	poolStrIndex:HashMap<String, Int>,
	sigDescs:Array<BirSigDesc>,
	typeIndex:HashMap<String, Int>,
	bodyConsts:Array<String>,
	bodyConstIndex:HashMap<String, Int>,
	metaDecls:Array<BirMetaDecl>,
	fns:Array<BirFnRecord>,
	smapEntries:Array<BirSmapEntry>,
	filePath:String
}

/**
 * Emits spec-aligned BBIR v1 sectioned binary IR (.bir) from TypedModule.
 * Follows packages/beep/docs/bir-binary.md and packages/beep/src/beep/BirWriter.hx.
 */
class BirEmitter {
	public static inline var MAGIC_0:Int = 0x42;
	public static inline var MAGIC_1:Int = 0x42;
	public static inline var MAGIC_2:Int = 0x49;
	public static inline var MAGIC_3:Int = 0x52;

	public static inline var FORMAT_VERSION:Int = 1;
	public static inline var HEADER_SIZE:Int = 12;
	public static inline var DIR_ENTRY_SIZE:Int = 16;

	public static inline var FLAG_HAS_DEBUG_SMAP:Int = 0x0001;
	public static inline var FLAG_UNTRUSTED_PLUGIN:Int = 0x0002;

	public static inline var SEC_META:Int = 0x0001;
	public static inline var SEC_POOL:Int = 0x0002;
	public static inline var SEC_BODY:Int = 0x0003;
	public static inline var SEC_SMAP:Int = 0x0004;

	public static inline var SEC_FLAG_OPTIONAL:Int = 0x0001;

	// Decl kind tags matching BirWriter
	public static inline var DK_FN:Int = 1;
	public static inline var DK_RECORD:Int = 2;
	public static inline var DK_ENUM:Int = 3;
	public static inline var DK_INTERFACE:Int = 4;
	public static inline var DK_TYPE_ALIAS:Int = 6;
	public static inline var DK_ABSTRACT:Int = 11;

	// POOL descriptor kinds
	public static inline var SIG_TYPE:Int = 1;
	public static inline var SIG_FIELD:Int = 2;
	public static inline var SIG_FN:Int = 3;

	// Typed Expr stream opcodes
	static inline var EX_CONST_UNIT:Int = 0x01;
	static inline var EX_CONST_BOOL:Int = 0x02;
	static inline var EX_CONST_I32:Int = 0x03;
	static inline var EX_CONST_F64:Int = 0x06;
	static inline var EX_CONST_STRING:Int = 0x08;
	static inline var EX_LOCAL_GET:Int = 0x0A;
	static inline var EX_LOCAL_LET:Int = 0x0B;
	static inline var EX_FIELD_GET:Int = 0x0D;
	static inline var EX_ARRAY_NEW:Int = 0x10;
	static inline var EX_INDEX_GET:Int = 0x11;
	static inline var EX_BINOP:Int = 0x13;
	static inline var EX_UNOP:Int = 0x14;
	static inline var EX_CALL:Int = 0x15;
	static inline var EX_NEW:Int = 0x16;
	static inline var EX_TYPE_EXPR:Int = 0x17;
	static inline var EX_FN:Int = 0x18;
	static inline var EX_BLOCK:Int = 0x19;
	static inline var EX_IF:Int = 0x1A;
	static inline var EX_WHILE:Int = 0x1B;
	static inline var EX_SWITCH:Int = 0x1C;
	static inline var EX_TRY:Int = 0x1D;
	static inline var EX_RETURN:Int = 0x1E;
	static inline var EX_BREAK:Int = 0x1F;
	static inline var EX_CONTINUE:Int = 0x20;
	static inline var EX_THROW:Int = 0x21;
	static inline var EX_CAST:Int = 0x22;
	static inline var EX_OBJECT:Int = 0x23;
	static inline var EX_META:Int = 0x24;
	static inline var EX_ENUM_INDEX:Int = 0x25;
	static inline var EX_ENUM_PARAM:Int = 0x26;
	static inline var EX_CONST_THIS:Int = 0x27;
	static inline var EX_CONST_SUPER:Int = 0x28;
	static inline var EX_CONST_NULL:Int = 0x29;

	public static function emitModule(mod:TypedModule, options:BirEmitOptions):BirEmitResult {
		var st:BirState = {
			poolStrings: [],
			poolStrIndex: new HashMap<String, Int>(),
			sigDescs: [],
			typeIndex: new HashMap<String, Int>(),
			bodyConsts: [],
			bodyConstIndex: new HashMap<String, Int>(),
			metaDecls: [],
			fns: [],
			smapEntries: [],
			filePath: mod.filePath
		};

		var modNameIdx = internPoolString(st, mod.name);
		var ti = 0;
		while (ti < mod.types.length) {
			collectTypeDecl(st, mod.types[ti]);
			ti = ti + 1;
		}

		// Encode POOL and BODY first to compute integrity hashes before sealing META.
		var poolBytes = encodePool(st);
		var bodyBytes = encodeBody(st);

		var metaDraft = encodeMeta(st, modNameIdx, zeroBytes16(), zeroBytes16(), zeroBytes16());
		var sigInput = concatBytes(metaDraft, poolBytes);
		var sigDigest = sha256(sigInput);
		var bodyDigest = sha256(bodyBytes);
		var contentInput = concatBytes(sigInput, bodyBytes);
		var contentDigest = sha256(contentInput);

		var sig16 = first16(sigDigest);
		var body16 = first16(bodyDigest);
		var content16 = first16(contentDigest);

		var metaBytes = encodeMeta(st, modNameIdx, sig16, body16, content16);

		var sections:Array<BirSection> = [
			{id: SEC_META, flags: 0, payload: metaBytes},
			{id: SEC_POOL, flags: 0, payload: poolBytes},
			{id: SEC_BODY, flags: 0, payload: bodyBytes}
		];
		var headerFlags = 0;
		if (options.untrustedPlugin) {
			headerFlags = headerFlags | FLAG_UNTRUSTED_PLUGIN;
		}
		if (options.includeSmap) {
			headerFlags = headerFlags | FLAG_HAS_DEBUG_SMAP;
			sections.push({id: SEC_SMAP, flags: SEC_FLAG_OPTIONAL, payload: encodeSmap(st)});
		}

		var container = assembleContainer(headerFlags, sections);
		var bytes = Bytes.alloc(container.length);
		var bi = 0;
		while (bi < container.length) {
			bytes.set(bi, container[bi]);
			bi = bi + 1;
		}

		return {
			bytes: bytes,
			signatureHash: bytesToHex(sig16),
			bodyHash: bytesToHex(body16),
			contentHash: bytesToHex(content16),
			declCount: st.metaDecls.length,
			fnCount: st.fns.length,
			poolStringCount: st.poolStrings.length,
			bodyConstCount: st.bodyConsts.length,
			smapEntryCount: st.smapEntries.length,
			hasSmap: options.includeSmap
		};
	}

	static function internPoolString(st:BirState, s:String):Int {
		var existing = st.poolStrIndex.get(s);
		if (existing != null) {
			return existing;
		}
		var idx = st.poolStrings.length;
		st.poolStrings.push(s);
		st.poolStrIndex.set(s, idx);
		return idx;
	}

	static function internType(st:BirState, ty:Ty):Int {
		var key = TyUtil.formatCanonical(ty);
		var existing = st.typeIndex.get(key);
		if (existing != null) {
			return existing;
		}
		var nameIdx = internPoolString(st, key);
		var idx = st.sigDescs.length;
		st.sigDescs.push({kind: SIG_TYPE, nameIdx: nameIdx, detailIdx: 0});
		st.typeIndex.set(key, idx);
		return idx;
	}

	static function internBodyConst(st:BirState, s:String):Int {
		var existing = st.bodyConstIndex.get(s);
		if (existing != null) {
			return existing;
		}
		var idx = st.bodyConsts.length;
		st.bodyConsts.push(s);
		st.bodyConstIndex.set(s, idx);
		return idx;
	}

	static function collectFieldOpt(st:BirState, f:Null<TypedField>):Void {
		if (f != null) {
			collectField(st, f);
		}
	}

	static function collectTypeDecl(st:BirState, decl:TypedTypeDecl):Void {
		switch (decl) {
			case TTDClass(c):
				var nameIdx = internPoolString(st, c.fullName);
				st.metaDecls.push({
					declOrder: c.declOrder,
					declKind: DK_RECORD,
					namePoolIdx: nameIdx,
					capFlags: c.capFlags,
					isPub: c.isPrivate ? 0 : 1,
					reprRole: reprRoleCode(c.reprRole)
				});
				st.smapEntries.push({kind: 1, itemIdx: st.metaDecls.length - 1, line: c.span.line, col: c.span.col});
				collectFieldOpt(st, c.ctor);
				collectFields(st, c.fields);
				collectFields(st, c.statics);
			case TTDInterface(c):
				var nameIdx = internPoolString(st, c.fullName);
				st.metaDecls.push({
					declOrder: c.declOrder,
					declKind: DK_INTERFACE,
					namePoolIdx: nameIdx,
					capFlags: c.capFlags,
					isPub: c.isPrivate ? 0 : 1,
					reprRole: reprRoleCode(c.reprRole)
				});
				st.smapEntries.push({kind: 1, itemIdx: st.metaDecls.length - 1, line: c.span.line, col: c.span.col});
				collectFields(st, c.fields);
				collectFields(st, c.statics);
			case TTDEnum(e):
				var nameIdx = internPoolString(st, e.fullName);
				st.metaDecls.push({
					declOrder: e.declOrder,
					declKind: DK_ENUM,
					namePoolIdx: nameIdx,
					capFlags: e.capFlags,
					isPub: e.isPrivate ? 0 : 1,
					reprRole: reprRoleCode(e.reprRole)
				});
				st.smapEntries.push({kind: 1, itemIdx: st.metaDecls.length - 1, line: e.span.line, col: e.span.col});
			case TTDAbstract(a):
				var nameIdx = internPoolString(st, a.fullName);
				st.metaDecls.push({
					declOrder: a.declOrder,
					declKind: DK_ABSTRACT,
					namePoolIdx: nameIdx,
					capFlags: a.capFlags,
					isPub: a.isPrivate ? 0 : 1,
					reprRole: reprRoleCode(a.reprRole)
				});
				st.smapEntries.push({kind: 1, itemIdx: st.metaDecls.length - 1, line: a.span.line, col: a.span.col});
				collectFields(st, a.fields);
				collectFields(st, a.statics);
			case TTDTypedef(td):
				var nameIdx = internPoolString(st, td.fullName);
				internType(st, td.target);
				st.metaDecls.push({
					declOrder: td.declOrder,
					declKind: DK_TYPE_ALIAS,
					namePoolIdx: nameIdx,
					capFlags: 0,
					isPub: td.isPrivate ? 0 : 1,
					reprRole: 0
				});
				st.smapEntries.push({kind: 1, itemIdx: st.metaDecls.length - 1, line: td.span.line, col: td.span.col});
		}
	}

	static function collectFields(st:BirState, fields:Array<TypedField>):Void {
		var i = 0;
		while (i < fields.length) {
			collectField(st, fields[i]);
			i = i + 1;
		}
	}

	static function collectField(st:BirState, f:TypedField):Void {
		var fNameIdx = internPoolString(st, f.name);
		var tyIdx = internType(st, f.ty);
		switch (f.kind) {
			case TFKVar(_, _):
				st.sigDescs.push({kind: SIG_FIELD, nameIdx: fNameIdx, detailIdx: tyIdx});
			case TFKMethod(func):
				st.sigDescs.push({kind: SIG_FN, nameIdx: fNameIdx, detailIdx: tyIdx});
				var fnIdx = st.fns.length;
				var code:Array<Int> = [];
				if (func.body != null) {
					encodeExpr(st, code, func.body);
				} else {
					code.push(EX_CONST_UNIT);
				}
				st.fns.push({
					fnIdx: fnIdx,
					nameIdx: fNameIdx,
					locals: func.args,
					body: func.body,
					code: code
				});
				st.smapEntries.push({kind: 2, itemIdx: fnIdx, line: f.span.line, col: f.span.col});
		}
	}

	static function encodeExprOpt(st:BirState, out:Array<Int>, e:Null<TypedExpr>):Void {
		out.push(e != null ? 1 : 0);
		if (e != null) {
			encodeExpr(st, out, e);
		}
	}

	static function encodeExprList(st:BirState, out:Array<Int>, arr:Array<TypedExpr>):Void {
		pushUleb(out, arr.length);
		var i = 0;
		while (i < arr.length) {
			encodeExpr(st, out, arr[i]);
			i = i + 1;
		}
	}

	static function encodeConst(st:BirState, out:Array<Int>, tyIdx:Int, c:TypedConst):Void {
		switch (c) {
			case TCInt(v):
				out.push(EX_CONST_I32);
				pushUleb(out, tyIdx);
				pushI32LE(out, v);
			case TCFloat(v):
				encodeFloatConst(out, tyIdx, v);
			case TCString(v):
				out.push(EX_CONST_STRING);
				pushUleb(out, tyIdx);
				var ci = internBodyConst(st, v);
				pushUleb(out, ci);
			case TCBool(v):
				out.push(EX_CONST_BOOL);
				pushUleb(out, tyIdx);
				out.push(v ? 1 : 0);
			case TCNull:
				out.push(EX_CONST_NULL);
				pushUleb(out, tyIdx);
			case TCThis:
				out.push(EX_CONST_THIS);
				pushUleb(out, tyIdx);
			case TCSuper:
				out.push(EX_CONST_SUPER);
				pushUleb(out, tyIdx);
		}
	}

	static function encodeFloatConst(out:Array<Int>, tyIdx:Int, v:String):Void {
		out.push(EX_CONST_F64);
		pushUleb(out, tyIdx);
		var fval = Std.parseFloat(v);
		var fbytes = encodeF64LE(fval);
		var bi = 0;
		while (bi < 8) {
			out.push(fbytes[bi]);
			bi = bi + 1;
		}
	}

	static function encodeSwitchCases(st:BirState, out:Array<Int>, cases:Array<typer.TypedAst.TypedSwitchCase>):Void {
		pushUleb(out, cases.length);
		var ci = 0;
		while (ci < cases.length) {
			var c = cases[ci];
			encodeExprList(st, out, c.values);
			encodeExpr(st, out, c.body);
			ci = ci + 1;
		}
	}

	static function encodeCatches(st:BirState, out:Array<Int>, catches:Array<typer.TypedAst.TypedCatch>):Void {
		pushUleb(out, catches.length);
		var ci = 0;
		while (ci < catches.length) {
			var c = catches[ci];
			pushUleb(out, c.local.id);
			pushUleb(out, internType(st, c.local.ty));
			encodeExpr(st, out, c.body);
			ci = ci + 1;
		}
	}

	static function encodeObjectFields(st:BirState, out:Array<Int>, fields:Array<typer.TypedAst.TypedObjectField>):Void {
		pushUleb(out, fields.length);
		var i = 0;
		while (i < fields.length) {
			pushUleb(out, internPoolString(st, fields[i].name));
			encodeExpr(st, out, fields[i].expr);
			i = i + 1;
		}
	}

	static function encodeExpr(st:BirState, out:Array<Int>, e:TypedExpr):Void {
		var tyIdx = internType(st, e.ty);
		switch (e.kind) {
			case TConst(c):
				encodeConst(st, out, tyIdx, c);
			case TLocal(v):
				out.push(EX_LOCAL_GET);
				pushUleb(out, tyIdx);
				pushUleb(out, v.id);
			case TArray(target, idx):
				out.push(EX_INDEX_GET);
				pushUleb(out, tyIdx);
				encodeExpr(st, out, target);
				encodeExpr(st, out, idx);
			case TBinOp(op, lhs, rhs):
				out.push(EX_BINOP);
				pushUleb(out, tyIdx);
				out.push(binOpCode(op));
				encodeExpr(st, out, lhs);
				encodeExpr(st, out, rhs);
			case TUnOp(op, isPost, operand):
				out.push(EX_UNOP);
				pushUleb(out, tyIdx);
				out.push(unOpCode(op));
				out.push(isPost ? 1 : 0);
				encodeExpr(st, out, operand);
			case TField(target, fieldName, isStatic):
				out.push(EX_FIELD_GET);
				pushUleb(out, tyIdx);
				pushUleb(out, internPoolString(st, fieldName));
				out.push(isStatic ? 1 : 0);
				encodeExpr(st, out, target);
			case TTypeExpr(fullName):
				out.push(EX_TYPE_EXPR);
				pushUleb(out, tyIdx);
				pushUleb(out, internPoolString(st, fullName));
			case TCall(callee, args):
				out.push(EX_CALL);
				pushUleb(out, tyIdx);
				encodeExpr(st, out, callee);
				encodeExprList(st, out, args);
			case TNew(clsName, _, args):
				out.push(EX_NEW);
				pushUleb(out, tyIdx);
				pushUleb(out, internPoolString(st, clsName));
				encodeExprList(st, out, args);
			case TFunction(func):
				encodeFuncNode(st, out, tyIdx, func);
			case TVar(v, init):
				out.push(EX_LOCAL_LET);
				pushUleb(out, tyIdx);
				pushUleb(out, v.id);
				pushUleb(out, internType(st, v.ty));
				out.push(floatRoleCode(v.floatRole));
				encodeExprOpt(st, out, init);
			case TBlock(stmts):
				out.push(EX_BLOCK);
				pushUleb(out, tyIdx);
				encodeExprList(st, out, stmts);
			case TIf(cond, thenB, elseB):
				out.push(EX_IF);
				pushUleb(out, tyIdx);
				encodeExpr(st, out, cond);
				encodeExpr(st, out, thenB);
				encodeExprOpt(st, out, elseB);
			case TWhile(cond, body, isDo):
				out.push(EX_WHILE);
				pushUleb(out, tyIdx);
				out.push(isDo ? 1 : 0);
				encodeExpr(st, out, cond);
				encodeExpr(st, out, body);
			case TSwitch(subj, cases, defB):
				out.push(EX_SWITCH);
				pushUleb(out, tyIdx);
				encodeExpr(st, out, subj);
				encodeSwitchCases(st, out, cases);
				encodeExprOpt(st, out, defB);
			case TTry(body, catches):
				out.push(EX_TRY);
				pushUleb(out, tyIdx);
				encodeExpr(st, out, body);
				encodeCatches(st, out, catches);
			case TReturn(v):
				out.push(EX_RETURN);
				pushUleb(out, tyIdx);
				encodeExprOpt(st, out, v);
			case TBreak:
				out.push(EX_BREAK);
				pushUleb(out, tyIdx);
			case TContinue:
				out.push(EX_CONTINUE);
				pushUleb(out, tyIdx);
			case TThrow(v):
				out.push(EX_THROW);
				pushUleb(out, tyIdx);
				encodeExpr(st, out, v);
			case TCast(inner, targetTy):
				out.push(EX_CAST);
				pushUleb(out, tyIdx);
				pushUleb(out, internType(st, targetTy));
				encodeExpr(st, out, inner);
			case TArrayDecl(elems):
				out.push(EX_ARRAY_NEW);
				pushUleb(out, tyIdx);
				encodeExprList(st, out, elems);
			case TObjectDecl(fields):
				out.push(EX_OBJECT);
				pushUleb(out, tyIdx);
				encodeObjectFields(st, out, fields);
			case TMeta(meta, inner):
				out.push(EX_META);
				pushUleb(out, tyIdx);
				pushUleb(out, internPoolString(st, meta.name));
				encodeExpr(st, out, inner);
			case TEnumIndex(inner):
				out.push(EX_ENUM_INDEX);
				pushUleb(out, tyIdx);
				encodeExpr(st, out, inner);
			case TEnumParameter(inner, enumName, ctorName, paramIdx):
				out.push(EX_ENUM_PARAM);
				pushUleb(out, tyIdx);
				pushUleb(out, internPoolString(st, enumName));
				pushUleb(out, internPoolString(st, ctorName));
				pushUleb(out, paramIdx);
				encodeExpr(st, out, inner);
		}
	}

	static function encodeFuncNode(st:BirState, out:Array<Int>, tyIdx:Int, func:TypedFunc):Void {
		out.push(EX_FN);
		pushUleb(out, tyIdx);
		pushUleb(out, func.args.length);
		var ai = 0;
		while (ai < func.args.length) {
			pushUleb(out, func.args[ai].id);
			pushUleb(out, internType(st, func.args[ai].ty));
			ai = ai + 1;
		}
		pushUleb(out, internType(st, func.retTy));
		if (func.body != null) {
			out.push(1);
			encodeExpr(st, out, func.body);
		} else {
			out.push(0);
		}
	}

	static function encodeMeta(st:BirState, modNameIdx:Int, sigHash:Array<Int>, bodyHash:Array<Int>, contentHash:Array<Int>):Array<Int> {
		var out:Array<Int> = [];
		pushUleb(out, modNameIdx);
		pushU32LE(out, st.metaDecls.length);
		var i = 0;
		while (i < st.metaDecls.length) {
			var d = st.metaDecls[i];
			pushU32LE(out, d.declOrder);
			pushU16LE(out, d.declKind);
			pushUleb(out, d.namePoolIdx);
			pushU16LE(out, d.capFlags);
			out.push(d.isPub & 0xFF);
			out.push(d.reprRole & 0xFF);
			i = i + 1;
		}
		pushRaw(out, sigHash);
		pushRaw(out, bodyHash);
		pushRaw(out, contentHash);
		return out;
	}

	static function encodePool(st:BirState):Array<Int> {
		var out:Array<Int> = [];
		pushU32LE(out, st.poolStrings.length);
		var i = 0;
		while (i < st.poolStrings.length) {
			pushUtf8(out, st.poolStrings[i]);
			i = i + 1;
		}
		pushU32LE(out, st.sigDescs.length);
		var j = 0;
		while (j < st.sigDescs.length) {
			var s = st.sigDescs[j];
			out.push(s.kind & 0xFF);
			pushUleb(out, s.nameIdx);
			pushUleb(out, s.detailIdx);
			j = j + 1;
		}
		return out;
	}

	static function encodeBody(st:BirState):Array<Int> {
		var constBuf:Array<Int> = [];
		pushU32LE(constBuf, st.bodyConsts.length);
		var ci = 0;
		while (ci < st.bodyConsts.length) {
			pushUtf8(constBuf, st.bodyConsts[ci]);
			ci = ci + 1;
		}
		var tableHeaderSize = 4 + (st.fns.length * 12);
		var fnPayloads:Array<Array<Int>> = [];
		var fnOffsets:Array<Int> = [];
		var cursor = constBuf.length + tableHeaderSize;
		var fi = 0;
		while (fi < st.fns.length) {
			var fn = st.fns[fi];
			var payload:Array<Int> = [];
			pushUleb(payload, fn.nameIdx);
			pushUleb(payload, fn.locals.length);
			var li = 0;
			while (li < fn.locals.length) {
				var lv = fn.locals[li];
				pushUleb(payload, lv.id);
				pushUleb(payload, internType(st, lv.ty));
				var flags = (lv.isMutable ? 1 : 0) | (lv.isInout ? 2 : 0) | (lv.isCaptured ? 4 : 0);
				payload.push(flags);
				payload.push(floatRoleCode(lv.floatRole));
				li = li + 1;
			}
			pushU32LE(payload, fn.code.length);
			pushRaw(payload, fn.code);
			fnOffsets.push(cursor);
			fnPayloads.push(payload);
			cursor = cursor + payload.length;
			fi = fi + 1;
		}

		var out:Array<Int> = [];
		pushRaw(out, constBuf);
		pushU32LE(out, st.fns.length);
		var ti = 0;
		while (ti < st.fns.length) {
			pushU32LE(out, st.fns[ti].fnIdx);
			pushU32LE(out, fnOffsets[ti]);
			pushU32LE(out, fnPayloads[ti].length);
			ti = ti + 1;
		}
		var pi = 0;
		while (pi < fnPayloads.length) {
			pushRaw(out, fnPayloads[pi]);
			pi = pi + 1;
		}
		return out;
	}

	static function encodeSmap(st:BirState):Array<Int> {
		var out:Array<Int> = [];
		pushUtf8(out, st.filePath);
		pushU32LE(out, st.smapEntries.length);
		var i = 0;
		while (i < st.smapEntries.length) {
			var e = st.smapEntries[i];
			out.push(e.kind & 0xFF);
			pushUleb(out, e.itemIdx);
			pushUleb(out, e.line);
			pushUleb(out, e.col);
			i = i + 1;
		}
		return out;
	}

	static function assembleContainer(headerFlags:Int, sections:Array<BirSection>):Array<Int> {
		var out:Array<Int> = [];
		// 12-byte Header
		out.push(MAGIC_0);
		out.push(MAGIC_1);
		out.push(MAGIC_2);
		out.push(MAGIC_3);
		pushU16LE(out, FORMAT_VERSION);
		pushU16LE(out, headerFlags);
		pushU16LE(out, sections.length);
		pushU16LE(out, 0);

		// Compute aligned offsets starting after header + directory
		var offset = HEADER_SIZE + (sections.length * DIR_ENTRY_SIZE);
		var offsets:Array<Int> = [];
		var i = 0;
		while (i < sections.length) {
			offsets.push(offset);
			var paddedLen = align4(sections[i].payload.length);
			offset = offset + paddedLen;
			i = i + 1;
		}

		// Write 16-byte Directory Entries
		var di = 0;
		while (di < sections.length) {
			var sec = sections[di];
			pushU16LE(out, sec.id);
			pushU16LE(out, sec.flags);
			pushU32LE(out, offsets[di]);
			pushU32LE(out, sec.payload.length);
			pushU32LE(out, 0);
			di = di + 1;
		}

		// Write aligned section payloads with zero padding
		var si = 0;
		while (si < sections.length) {
			var sec = sections[si];
			pushRaw(out, sec.payload);
			var pad = align4(sec.payload.length) - sec.payload.length;
			var p = 0;
			while (p < pad) {
				out.push(0);
				p = p + 1;
			}
			si = si + 1;
		}
		return out;
	}

	static function align4(n:Int):Int {
		return (n + 3) & (~3);
	}

	static function pushU16LE(out:Array<Int>, v:Int):Void {
		out.push(v & 0xFF);
		out.push((v >>> 8) & 0xFF);
	}

	static function pushU32LE(out:Array<Int>, v:Int):Void {
		out.push(v & 0xFF);
		out.push((v >>> 8) & 0xFF);
		out.push((v >>> 16) & 0xFF);
		out.push((v >>> 24) & 0xFF);
	}

	static function pushI32LE(out:Array<Int>, v:Int):Void {
		pushU32LE(out, v);
	}

	/**
	 * Encodes a Float as 8 little-endian IEEE 754 binary64 bytes.
	 * Handles +0.0, -0.0, NaN, +Infinity, -Infinity, normals, and subnormals.
	 */
	public static function encodeF64LE(v:Float):Array<Int> {
		if (Math.isNaN(v)) {
			// Canonical quiet NaN: 0x7FF8000000000000 LE
			return [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF8, 0x7F];
		}
		if (!Math.isFinite(v)) {
			var infHi = v < 0.0 ? 0xFF : 0x7F;
			return [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF0, infHi];
		}
		if (v == 0.0) {
			var negZero = (1.0 / v) < 0.0;
			return [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, negZero ? 0x80 : 0x00];
		}
		var sign = v < 0.0 ? 0x80 : 0x00;
		var abs = v < 0.0 ? -v : v;
		var exp = Math.floor(Math.log(abs) / 0.6931471805599453);
		var lo:Int = 0;
		var hi:Int = 0;
		if (exp < -1022) {
			// Subnormal (biased exponent = 0); scale in two steps since 2^1074 > Float max
			var scaled = (abs * Math.pow(2.0, 1022.0)) * 4503599627370496.0;
			var hiF:Float = Math.ffloor(scaled / 4294967296.0);
			var loF:Float = Math.ffloor(scaled - hiF * 4294967296.0 + 0.5);
			if (loF >= 4294967296.0) {
				loF = loF - 4294967296.0;
				hiF = hiF + 1.0;
			}
			hi = Std.int(hiF);
			lo = Std.int(loF);
		} else {
			var mant = abs * Math.pow(2.0, -exp);
			while (mant >= 2.0) {
				mant = mant * 0.5;
				exp = exp + 1;
			}
			while (mant < 1.0) {
				mant = mant * 2.0;
				exp = exp - 1;
			}
			if (exp < -1022) {
				// Borderline subnormal after exact normalization
				var scaled2 = (abs * Math.pow(2.0, 1022.0)) * 4503599627370496.0;
				var hiF2:Float = Math.ffloor(scaled2 / 4294967296.0);
				var loF2:Float = Math.ffloor(scaled2 - hiF2 * 4294967296.0 + 0.5);
				if (loF2 >= 4294967296.0) {
					loF2 = loF2 - 4294967296.0;
					hiF2 = hiF2 + 1.0;
				}
				hi = Std.int(hiF2);
				lo = Std.int(loF2);
			} else {
				var frac = (mant - 1.0) * 4503599627370496.0; // 2^52
				var hiF3:Float = Math.ffloor(frac / 4294967296.0);
				var loF3:Float = Math.ffloor(frac - hiF3 * 4294967296.0 + 0.5);
				if (loF3 >= 4294967296.0) {
					loF3 = loF3 - 4294967296.0;
					hiF3 = hiF3 + 1.0;
				}
				var biasedExp = exp + 1023;
				if (hiF3 >= 1048576.0) { // 2^20 carry into exponent
					hiF3 = 0.0;
					biasedExp = biasedExp + 1;
				}
				if (biasedExp >= 2047) {
					return [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF0, sign | 0x7F];
				}
				hi = (biasedExp << 20) | Std.int(hiF3);
				lo = Std.int(loF3);
			}
		}
		return [
			lo & 0xFF,
			(lo >>> 8) & 0xFF,
			(lo >>> 16) & 0xFF,
			(lo >>> 24) & 0xFF,
			hi & 0xFF,
			(hi >>> 8) & 0xFF,
			(hi >>> 16) & 0xFF,
			sign | ((hi >>> 24) & 0x7F)
		];
	}

	static function pushUleb(out:Array<Int>, value:Int):Void {
		var v = value < 0 ? 0 : value;
		while (true) {
			var b = v & 0x7F;
			v = v >>> 7;
			if (v != 0) {
				out.push(b | 0x80);
			} else {
				out.push(b);
				break;
			}
		}
	}

	static function pushUtf8(out:Array<Int>, s:String):Void {
		var raw:Array<Int> = [];
		var i = 0;
		var len = s.length;
		while (i < len) {
			var c = s.charCodeAt(i);
			if (c != null) {
				if (c < 0x80) {
					raw.push(c);
				} else if (c < 0x800) {
					raw.push(0xC0 | (c >>> 6));
					raw.push(0x80 | (c & 0x3F));
				} else {
					raw.push(0xE0 | (c >>> 12));
					raw.push(0x80 | ((c >>> 6) & 0x3F));
					raw.push(0x80 | (c & 0x3F));
				}
			}
			i = i + 1;
		}
		pushUleb(out, raw.length);
		pushRaw(out, raw);
	}

	static function pushRaw(out:Array<Int>, src:Array<Int>):Void {
		var i = 0;
		while (i < src.length) {
			out.push(src[i] & 0xFF);
			i = i + 1;
		}
	}

	static function concatBytes(a:Array<Int>, b:Array<Int>):Array<Int> {
		var out:Array<Int> = [];
		pushRaw(out, a);
		pushRaw(out, b);
		return out;
	}

	static function zeroBytes16():Array<Int> {
		var out:Array<Int> = [];
		var i = 0;
		while (i < 16) {
			out.push(0);
			i = i + 1;
		}
		return out;
	}

	static function first16(digest:Array<Int>):Array<Int> {
		var out:Array<Int> = [];
		var i = 0;
		while (i < 16 && i < digest.length) {
			out.push(digest[i] & 0xFF);
			i = i + 1;
		}
		return out;
	}

	static function bytesToHex(bytes:Array<Int>):String {
		var hex = "0123456789abcdef";
		var buf = new StringBuf();
		var i = 0;
		while (i < bytes.length) {
			var b = bytes[i] & 0xFF;
			buf.addChar(hex.charCodeAt((b >>> 4) & 0xF));
			buf.addChar(hex.charCodeAt(b & 0xF));
			i = i + 1;
		}
		return buf.toString();
	}

	static function reprRoleCode(r:ReprRole):Int {
		return switch (r) {
			case RRPlainClass: 0;
			case RRDataClass: 1;
			case RRValueType: 2;
			case RRInterface: 3;
			case RREnum: 4;
			case RRAbstract: 5;
			case RRSharedHandle: 6;
			case RRSealed: 7;
			case RRExtension: 8;
			case RRTopLevel: 9;
		};
	}

	static function floatRoleCode(fr:FloatRole):Int {
		return switch (fr) {
			case FRNone: 0;
			case FRValue: 1;
			case FRAccumulator: 2;
			case FRBits: 3;
			case FRWire: 4;
			case FRNumericHelper: 5;
			case FRIntToFloat: 6;
		};
	}

	static function binOpCode(op:BinOp):Int {
		return switch (op) {
			case BOAdd: 1;
			case BOSub: 2;
			case BOMul: 3;
			case BODiv: 4;
			case BOMod: 5;
			case BOAnd: 6;
			case BOOr: 7;
			case BOEq: 8;
			case BONe: 9;
			case BOLt: 10;
			case BOLe: 11;
			case BOGt: 12;
			case BOGe: 13;
			case BOBitAnd: 14;
			case BOBitOr: 15;
			case BOBitXor: 16;
			case BOShl: 17;
			case BOShr: 18;
			case BOUShr: 19;
			case BONullCoalesce: 20;
			case BOInterval: 21;
			case BOIn: 22;
			case BOAssign: 23;
			case BOAssignOp(_): 24;
		};
	}

	static function unOpCode(op:UnOp):Int {
		return switch (op) {
			case UONeg: 1;
			case UONot: 2;
			case UOBitNot: 3;
			case UOInc: 4;
			case UODec: 5;
			case UOSpread: 6;
		};
	}

	// Pure-Boring SHA-256 (FIPS 180-4) operating on 32-bit integers.
	static final SHA_K:Array<Int> = [
		0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
		0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
		0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
		0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
		0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
		0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
		0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
		0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
	];

	static function rotr(x:Int, n:Int):Int {
		return (x >>> n) | (x << (32 - n));
	}

	public static function sha256(input:Array<Int>):Array<Int> {
		var data:Array<Int> = [];
		pushRaw(data, input);
		var bitLen = input.length * 8;
		data.push(0x80);
		while ((data.length % 64) != 56) {
			data.push(0);
		}
		// 64-bit big-endian bit length
		data.push(0);
		data.push(0);
		data.push(0);
		data.push(0);
		data.push((bitLen >>> 24) & 0xFF);
		data.push((bitLen >>> 16) & 0xFF);
		data.push((bitLen >>> 8) & 0xFF);
		data.push(bitLen & 0xFF);

		var h0 = 0x6a09e667;
		var h1 = 0xbb67ae85;
		var h2 = 0x3c6ef372;
		var h3 = 0xa54ff53a;
		var h4 = 0x510e527f;
		var h5 = 0x9b05688c;
		var h6 = 0x1f83d9ab;
		var h7 = 0x5be0cd19;

		var w:Array<Int> = [];
		var wi = 0;
		while (wi < 64) {
			w.push(0);
			wi = wi + 1;
		}

		var offset = 0;
		while (offset < data.length) {
			var i = 0;
			while (i < 16) {
				var idx = offset + (i * 4);
				w[i] = ((data[idx] & 0xFF) << 24)
					| ((data[idx + 1] & 0xFF) << 16)
					| ((data[idx + 2] & 0xFF) << 8)
					| (data[idx + 3] & 0xFF);
				i = i + 1;
			}
			while (i < 64) {
				var s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
				var s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
				w[i] = (w[i - 16] + s0 + w[i - 7] + s1) | 0;
				i = i + 1;
			}
			var a = h0;
			var b = h1;
			var c = h2;
			var d = h3;
			var e = h4;
			var f = h5;
			var g = h6;
			var h = h7;
			var j = 0;
			while (j < 64) {
				var bigS1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
				var ch = (e & f) ^ ((~e) & g);
				var temp1 = (h + bigS1 + ch + SHA_K[j] + w[j]) | 0;
				var bigS0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
				var maj = (a & b) ^ (a & c) ^ (b & c);
				var temp2 = (bigS0 + maj) | 0;
				h = g;
				g = f;
				f = e;
				e = (d + temp1) | 0;
				d = c;
				c = b;
				b = a;
				a = (temp1 + temp2) | 0;
				j = j + 1;
			}
			h0 = (h0 + a) | 0;
			h1 = (h1 + b) | 0;
			h2 = (h2 + c) | 0;
			h3 = (h3 + d) | 0;
			h4 = (h4 + e) | 0;
			h5 = (h5 + f) | 0;
			h6 = (h6 + g) | 0;
			h7 = (h7 + h) | 0;
			offset = offset + 64;
		}

		var words = [h0, h1, h2, h3, h4, h5, h6, h7];
		var digest:Array<Int> = [];
		var k = 0;
		while (k < words.length) {
			var wd = words[k];
			digest.push((wd >>> 24) & 0xFF);
			digest.push((wd >>> 16) & 0xFF);
			digest.push((wd >>> 8) & 0xFF);
			digest.push(wd & 0xFF);
			k = k + 1;
		}
		return digest;
	}
}
