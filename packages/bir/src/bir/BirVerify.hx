package bir;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrFlowFrameDesc;
import bir.IrAst.IrFunc;
import bir.IrAst.IrSpan;
import bir.IrAst.IrTypeDecl;
import bir.IrAst.IrVar;
import bir.IrModule.IrDataTable;
import bir.IrModule.IrDataTableUtil;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.BirResult;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import bir.IrTypes.OwnershipKind;
import bir.IrTypes.RecordOriginTag;
import bir.IrTypes.ReprRole;

/**
 * ADT match_variant arm descriptor for explicit RB02 verification.
 */
typedef BirMatchArm = {
	ctorName:String,
	bindCount:Int,
	span:IrSpan
}

/**
 * Per-function verification state for RB03/RB04 and lifecycle invariants.
 */
private typedef VerifyScope = {
	symtab:IrSymtab,
	strictSpans:Bool,
	seenVarIds:Array<Int>,
	movedVarIds:Array<Int>,
	droppedVarIds:Array<Int>,
	deferCapturedVarIds:Array<Int>,
	flowFrame:Null<IrFlowFrameDesc>,
	flowFrameLiveVarIds:Array<Int>
}

/**
 * Summary returned when a .bir module or program passes verification.
 */
typedef BirVerifySummary = {
	moduleCount:Int,
	declCount:Int,
	fieldCount:Int,
	dataTableCount:Int,
	uniqueTypeIdCount:Int
}

/**
 * Structural and semantic verifier for .bir modules and programs.
 * Checks:
 * - Non-empty module/declaration names
 * - Unique and positive typeIds across declarations
 * - Distinct nominal typedef / anon typeId preservation
 * - Strictly non-negative and unique declOrder per module
 * - Valid symbol references (superClass, interfaces, ENew, ETypeExpr, EEnumParameter)
 * - DATA section integrity (non-empty unique names, payload matches IrDataKind)
 * - Structured control-flow invariants (non-empty switch cases, valid local ids, range-for var)
 */
class BirVerify {
	public static function verifyModule(mod:IrModule):BirResult<BirVerifySummary, String> {
		var prog:IrProgram = {
			formatVersion: 1,
			modules: [mod],
			mainModule: null,
			mainType: null
		};
		return verifyProgram(prog);
	}

	public static function verifyProgram(prog:IrProgram):BirResult<BirVerifySummary, String> {
		if (prog.formatVersion != 1) {
			return Err("BIR unsupported formatVersion: " + Std.string(prog.formatVersion));
		}
		var symtab = IrSymtab.fromProgram(prog);
		var seenTypeIds:Array<Int> = [];
		var seenNames:Array<String> = [];
		var declCount = 0;
		var fieldCount = 0;
		var dataTableCount = 0;

		var isBeepStrict = (prog.ownership != null || prog.resultEscape != null || prog.nonEscapingMut != null || prog.containsCowContainer != null || prog.originTag != null);

		var mi = 0;
		while (mi < prog.modules.length) {
			var mod = prog.modules[mi];
			if (mod.name.length == 0) {
				return Err("BIR empty module name at index " + Std.string(mi));
			}

			var seenDeclOrders:Array<Int> = [];
			var di = 0;
			while (di < mod.decls.length) {
				var decl = mod.decls[di];
				var res = verifyDecl(decl, symtab, seenTypeIds, seenNames, seenDeclOrders, isBeepStrict);
				switch (res) {
					case Err(msg):
						return Err("Module " + mod.name + ": " + msg);
					case Ok(fc):
						fieldCount = fieldCount + fc;
						declCount = declCount + 1;
				}
				di = di + 1;
			}

			var seenDataNames:Array<String> = [];
			var seenTableIds:Array<Int> = [];
			var dti = 0;
			while (dti < mod.dataTables.length) {
				var dt = mod.dataTables[dti];
				var dtRes = verifyDataTable(dt, seenDataNames, seenTableIds);
				switch (dtRes) {
					case Err(msg):
						return Err("Module " + mod.name + ": " + msg);
					case Ok(_):
						dataTableCount = dataTableCount + 1;
				}
				dti = dti + 1;
			}

			mi = mi + 1;
		}

		if (prog.mainType != null && !symtab.hasByName(prog.mainType)) {
			return Err("BIR mainType not found in symbol table: " + prog.mainType);
		}

		return Ok({
			moduleCount: prog.modules.length,
			declCount: declCount,
			fieldCount: fieldCount,
			dataTableCount: dataTableCount,
			uniqueTypeIdCount: seenTypeIds.length
		});
	}

	/**
	 * Public RB02 verifier for ADT match_variant arms: ensures every arm belongs
	 * to the matched enum, bind arity equals ctor.args.length, and coverage is
	 * exhaustive unless a default arm is present.
	 */
	public static function verifyMatchVariant(enumDecl:IrEnumDecl, arms:Array<BirMatchArm>, hasDefault:Bool):BirResult<Bool, String> {
		var coveredCtors:Array<String> = [];
		var i = 0;
		while (i < arms.length) {
			var arm = arms[i];
			var ctor = IrQueries.findEnumCtor(enumDecl, arm.ctorName);
			if (ctor == null) {
				return Err("RB02: unknown enum variant '" + arm.ctorName + "' on enum " + enumDecl.fullName);
			}
			if (arm.bindCount != ctor.args.length) {
				return Err("RB02: variant '" + arm.ctorName + "' on enum " + enumDecl.fullName + " expects " + Std.string(ctor.args.length) + " bindings, got " + Std.string(arm.bindCount));
			}
			if (!containsStr(coveredCtors, arm.ctorName)) {
				coveredCtors.push(arm.ctorName);
			}
			i = i + 1;
		}
		if (!hasDefault && coveredCtors.length < enumDecl.ctors.length) {
			return Err("RB02: non-exhaustive match_variant on enum " + enumDecl.fullName + ": covered " + Std.string(coveredCtors.length) + " of " + Std.string(enumDecl.ctors.length));
		}
		return Ok(true);
	}

	static function verifyDecl(
		decl:IrTypeDecl,
		symtab:IrSymtab,
		seenTypeIds:Array<Int>,
		seenNames:Array<String>,
		seenDeclOrders:Array<Int>,
		strictSpans:Bool
	):BirResult<Int, String> {
		return switch (decl) {
			case IDClass(d):
				verifyClassLike(d, symtab, seenTypeIds, seenNames, seenDeclOrders, false, strictSpans);
			case IDInterface(d):
				verifyClassLike(d, symtab, seenTypeIds, seenNames, seenDeclOrders, true, strictSpans);
			case IDEnum(d):
				verifyEnum(d, symtab, seenTypeIds, seenNames, seenDeclOrders, strictSpans);
			case IDAbstract(d):
				if (!IrQueries.isValidOriginSpan(d.span, strictSpans)) {
					return Err("RB04: missing or invalid SourceMapOriginSpan on abstract " + d.fullName);
				}
				// RB01: RRValueType abstract must not wrap multi-field TAnon
				if (d.reprRole == RRValueType || (d.metaFlags & DeclMetaFlags.VALUE_TYPE) != 0) {
					switch (IrQueries.follow(d.underlying, symtab)) {
						case TAnon(_, afs) if (afs.length > 1):
							return Err("RB01: @:valueType abstract " + d.fullName + " must wrap a single field, got " + Std.string(afs.length));
						case _:
					}
				}
				var idRes = registerDeclIdentity(d.typeId, d.fullName, d.declOrder, seenTypeIds, seenNames, seenDeclOrders);
				switch (idRes) {
					case Err(msg): Err(msg);
					case Ok(_):
						var uRes = verifyTypeRefs(d.underlying, symtab);
						switch (uRes) {
							case Err(msg): Err(msg);
							case Ok(_):
								var f1 = verifyFieldList(d.fields, symtab, strictSpans);
								switch (f1) {
									case Err(msg): Err(msg);
									case Ok(c1):
										var f2 = verifyFieldList(d.statics, symtab, strictSpans);
										switch (f2) {
											case Err(msg): Err(msg);
											case Ok(c2): Ok(c1 + c2);
										}
								}
						}
				}
			case IDTypedef(d):
				if (!IrQueries.isValidOriginSpan(d.span, strictSpans)) {
					return Err("RB04: missing or invalid SourceMapOriginSpan on typedef " + d.fullName);
				}
				var idRes = registerDeclIdentity(d.typeId, d.fullName, d.declOrder, seenTypeIds, seenNames, seenDeclOrders);
				switch (idRes) {
					case Err(msg): Err(msg);
					case Ok(_):
						var tRes = verifyTypeRefs(d.target, symtab);
						switch (tRes) {
							case Err(msg): Err(msg);
							case Ok(_): Ok(0);
						}
				}
		};
	}

	static function registerDeclIdentity(
		typeId:Int,
		fullName:String,
		declOrder:Int,
		seenTypeIds:Array<Int>,
		seenNames:Array<String>,
		seenDeclOrders:Array<Int>
	):BirResult<Bool, String> {
		if (typeId <= 0) {
			return Err("invalid non-positive typeId " + Std.string(typeId) + " on " + fullName);
		}
		if (fullName.length == 0) {
			return Err("empty declaration fullName for typeId " + Std.string(typeId));
		}
		if (declOrder < 0) {
			return Err("negative declOrder " + Std.string(declOrder) + " on " + fullName);
		}
		if (containsInt(seenTypeIds, typeId)) {
			return Err("duplicate typeId " + Std.string(typeId) + " on " + fullName);
		}
		if (containsStr(seenNames, fullName)) {
			return Err("duplicate declaration name " + fullName);
		}
		if (containsInt(seenDeclOrders, declOrder)) {
			return Err("duplicate declOrder " + Std.string(declOrder) + " on " + fullName);
		}
		seenTypeIds.push(typeId);
		seenNames.push(fullName);
		seenDeclOrders.push(declOrder);
		return Ok(true);
	}

	static function verifyClassLike(
		d:IrClassDecl,
		symtab:IrSymtab,
		seenTypeIds:Array<Int>,
		seenNames:Array<String>,
		seenDeclOrders:Array<Int>,
		isInterface:Bool,
		strictSpans:Bool
	):BirResult<Int, String> {
		if (!IrQueries.isValidOriginSpan(d.span, strictSpans)) {
			return Err("RB04: missing or invalid SourceMapOriginSpan on " + d.fullName);
		}
		var idRes = registerDeclIdentity(d.typeId, d.fullName, d.declOrder, seenTypeIds, seenNames, seenDeclOrders);
		switch (idRes) {
			case Err(msg):
				return Err(msg);
			case Ok(_):
		}
		// RB01: Only single-field newtypes carry @:valueType (RRValueType / VALUE_TYPE).
		if (!isInterface && (d.reprRole == RRValueType || (d.metaFlags & DeclMetaFlags.VALUE_TYPE) != 0)) {
			var instVarCount = IrQueries.countInstanceVarFields(d);
			if (instVarCount > 1) {
				return Err("RB01: @:valueType class " + d.fullName + " must have at most 1 instance field, got " + Std.string(instVarCount));
			}
		}
		if (isInterface && d.superClass != null) {
			return Err("interface " + d.fullName + " must not declare superClass");
		}
		if (d.superClass != null) {
			switch (verifyTypeRefs(d.superClass, symtab)) {
				case Err(msg): return Err(msg);
				case Ok(_):
			}
		}
		var ii = 0;
		while (ii < d.interfaces.length) {
			switch (verifyTypeRefs(d.interfaces[ii], symtab)) {
				case Err(msg): return Err(msg);
				case Ok(_):
			}
			ii = ii + 1;
		}
		var count = 0;
		if (d.ctor != null) {
			switch (verifyField(d.ctor, symtab, strictSpans)) {
				case Err(msg): return Err(msg);
				case Ok(_): count = count + 1;
			}
		}
		switch (verifyFieldList(d.fields, symtab, strictSpans)) {
			case Err(msg): return Err(msg);
			case Ok(c1): count = count + c1;
		}
		switch (verifyFieldList(d.statics, symtab, strictSpans)) {
			case Err(msg): return Err(msg);
			case Ok(c2): count = count + c2;
		}
		return Ok(count);
	}

	static function verifyEnum(
		d:IrEnumDecl,
		symtab:IrSymtab,
		seenTypeIds:Array<Int>,
		seenNames:Array<String>,
		seenDeclOrders:Array<Int>,
		strictSpans:Bool
	):BirResult<Int, String> {
		if (!IrQueries.isValidOriginSpan(d.span, strictSpans)) {
			return Err("RB04: missing or invalid SourceMapOriginSpan on enum " + d.fullName);
		}
		var idRes = registerDeclIdentity(d.typeId, d.fullName, d.declOrder, seenTypeIds, seenNames, seenDeclOrders);
		switch (idRes) {
			case Err(msg):
				return Err(msg);
			case Ok(_):
		}
		var seenCtorNames:Array<String> = [];
		var i = 0;
		while (i < d.ctors.length) {
			var c = d.ctors[i];
			if (!IrQueries.isValidOriginSpan(c.span, strictSpans)) {
				return Err("RB04: missing or invalid SourceMapOriginSpan on enum ctor " + d.fullName + "." + c.name);
			}
			if (c.name.length == 0) {
				return Err("enum " + d.fullName + " has empty constructor name");
			}
			if (containsStr(seenCtorNames, c.name)) {
				return Err("enum " + d.fullName + " has duplicate constructor " + c.name);
			}
			if (c.index != i) {
				return Err("enum " + d.fullName + " constructor " + c.name + " index mismatch: expected " + Std.string(i) + " got " + Std.string(c.index));
			}
			if (c.declOrder < 0) {
				return Err("negative declOrder on enum ctor " + d.fullName + "." + c.name);
			}
			seenCtorNames.push(c.name);
			switch (verifyTypeRefs(c.ty, symtab)) {
				case Err(msg): return Err(msg);
				case Ok(_):
			}
			var ai = 0;
			while (ai < c.args.length) {
				switch (verifyVarOwnership(c.args[ai])) {
					case Err(msg): return Err(msg);
					case Ok(_):
				}
				switch (verifyTypeRefs(c.args[ai].ty, symtab)) {
					case Err(msg): return Err(msg);
					case Ok(_):
				}
				ai = ai + 1;
			}
			i = i + 1;
		}
		return Ok(d.ctors.length);
	}

	static function verifyFieldList(fields:Array<IrField>, symtab:IrSymtab, strictSpans:Bool):BirResult<Int, String> {
		var seenNames:Array<String> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			if (f.name.length == 0) {
				return Err("empty field name");
			}
			if (containsStr(seenNames, f.name)) {
				return Err("duplicate field name: " + f.name);
			}
			seenNames.push(f.name);
			switch (verifyField(f, symtab, strictSpans)) {
				case Err(msg): return Err(msg);
				case Ok(_):
			}
			i = i + 1;
		}
		return Ok(fields.length);
	}

	static function verifyField(f:IrField, symtab:IrSymtab, strictSpans:Bool):BirResult<Bool, String> {
		if (!IrQueries.isValidOriginSpan(f.span, strictSpans)) {
			return Err("RB04: missing or invalid SourceMapOriginSpan on field " + f.name);
		}
		if (f.declOrder < 0) {
			return Err("negative field declOrder on " + f.name);
		}
		switch (verifyTypeRefs(f.ty, symtab)) {
			case Err(msg): return Err(msg);
			case Ok(_):
		}
		if (f.init != null) {
			var initScope = makeVerifyScope(symtab, strictSpans, null, []);
			switch (verifyExpr(f.init, initScope)) {
				case Err(msg): return Err(msg);
				case Ok(_):
			}
		}
		switch (f.kind) {
			case IFKVar(_, _):
			case IFKMethod(func):
				switch (verifyFunc(func, f.name, symtab, strictSpans)) {
					case Err(msg): return Err(msg);
					case Ok(_):
				}
		}
		return Ok(true);
	}

	static function verifyFunc(func:IrFunc, label:String, symtab:IrSymtab, strictSpans:Bool):BirResult<Bool, String> {
		var funcStrict = strictSpans || func.deferStack != null || func.flowFrame != null || func.resultEscape != null;
		if (!IrQueries.isValidOriginSpan(func.span, funcStrict)) {
			return Err("RB04: missing or invalid SourceMapOriginSpan on function " + label);
		}
		var deferCaptured:Array<Int> = [];
		if (func.deferStack != null) {
			var ei = 0;
			while (ei < func.deferStack.entries.length) {
				var entry = func.deferStack.entries[ei];
				if (!IrQueries.isValidOriginSpan(entry.span, funcStrict)) {
					return Err("RB04: missing or invalid SourceMapOriginSpan on defer entry in " + label);
				}
				if (entry.id < 0) {
					return Err("LIFECYCLE_INVALID_DEFER_STACK: negative entry id on " + label);
				}
				if (entry.scopeDepth < 0) {
					return Err("LIFECYCLE_INVALID_DEFER_STACK: negative scopeDepth on " + label);
				}
				var ci = 0;
				while (ci < entry.capturedVarIds.length) {
					var cid = entry.capturedVarIds[ci];
					if (cid < 0) {
						return Err("LIFECYCLE_INVALID_DEFER_STACK: negative capturedVarId on " + label);
					}
					if (!containsInt(deferCaptured, cid)) {
						deferCaptured.push(cid);
					}
					ci = ci + 1;
				}
				ei = ei + 1;
			}
		}
		if (func.flowFrame != null) {
			if (func.flowFrame.stateCount < 0) {
				return Err("LIFECYCLE_INVALID_FLOW_FRAME: negative stateCount on " + label);
			}
			if (func.flowFrame.liveVarIdsByState.length != func.flowFrame.stateCount) {
				return Err("LIFECYCLE_INVALID_FLOW_FRAME: liveVarIdsByState length mismatch on " + label);
			}
			var si = 0;
			while (si < func.flowFrame.liveVarIdsByState.length) {
				var liveIds = func.flowFrame.liveVarIdsByState[si];
				var li = 0;
				while (li < liveIds.length) {
					if (liveIds[li] < 0) {
						return Err("LIFECYCLE_INVALID_FLOW_FRAME: negative live var id in state " + Std.string(si) + " on " + label);
					}
					li = li + 1;
				}
				si = si + 1;
			}
		}
		var ffVal:Null<IrFlowFrameDesc> = null;
		if (func.flowFrame != null) {
			ffVal = func.flowFrame;
		}
		var scope = makeVerifyScope(symtab, funcStrict, ffVal, deferCaptured);
		var ai = 0;
		while (ai < func.args.length) {
			var arg = func.args[ai];
			if (arg.id < 0) {
				return Err("negative param id on method " + label);
			}
			if (!IrQueries.isValidOriginSpan(arg.span, funcStrict)) {
				return Err("RB04: missing or invalid SourceMapOriginSpan on param " + arg.name);
			}
			if (containsInt(scope.seenVarIds, arg.id)) {
				return Err("RB03: duplicate IrVar.id " + Std.string(arg.id) + " on param " + arg.name);
			}
			scope.seenVarIds.push(arg.id);
			switch (verifyVarOwnership(arg)) {
				case Err(msg): return Err(msg);
				case Ok(_):
			}
			switch (verifyTypeRefs(arg.ty, symtab)) {
				case Err(msg): return Err(msg);
				case Ok(_):
			}
			ai = ai + 1;
		}
		switch (verifyTypeRefs(func.retTy, symtab)) {
			case Err(msg): return Err(msg);
			case Ok(_):
		}
		if (func.body != null) {
			switch (verifyExpr(func.body, scope)) {
				case Err(msg): return Err(msg);
				case Ok(_):
			}
		}
		return Ok(true);
	}

	static function makeVerifyScope(symtab:IrSymtab, strictSpans:Bool, flowFrame:Null<IrFlowFrameDesc>, deferCaptured:Array<Int>):VerifyScope {
		return {
			symtab: symtab,
			strictSpans: strictSpans,
			seenVarIds: [],
			movedVarIds: [],
			droppedVarIds: [],
			deferCapturedVarIds: deferCaptured,
			flowFrame: flowFrame,
			flowFrameLiveVarIds: []
		};
	}

	static function cloneVerifyScope(src:VerifyScope):VerifyScope {
		return {
			symtab: src.symtab,
			strictSpans: src.strictSpans,
			seenVarIds: src.seenVarIds,
			movedVarIds: src.movedVarIds.copy(),
			droppedVarIds: src.droppedVarIds.copy(),
			deferCapturedVarIds: src.deferCapturedVarIds,
			flowFrame: src.flowFrame,
			flowFrameLiveVarIds: src.flowFrameLiveVarIds.copy()
		};
	}

	static function resolveSwitchEnum(subject:IrExpr, symtab:IrSymtab):Null<IrEnumDecl> {
		var cur = subject;
		var depth = 0;
		while (depth < 32) {
			var found = IrQueries.resolveEnumDecl(cur.ty, symtab);
			if (found != null) {
				return found;
			}
			switch (cur.kind) {
				case EEnumIndex(inner), EMeta(_, inner), ECast(inner, _, _):
					cur = inner;
				case _:
					return null;
			}
			depth = depth + 1;
		}
		return null;
	}

	static function unwrapCaseValue(val:IrExpr):IrExpr {
		var cur = val;
		var depth = 0;
		while (depth < 32) {
			switch (cur.kind) {
				case EMeta(_, inner), ECast(inner, _, _), EEnumIndex(inner):
					cur = inner;
				case _:
					return cur;
			}
			depth = depth + 1;
		}
		return cur;
	}

	static function extractEnumCtorName(expr:IrExpr, enumFullName:String):Null<String> {
		var cur = unwrapCaseValue(expr);
		return switch (cur.kind) {
			case EField(target, ctorName, _):
				switch (unwrapCaseValue(target).kind) {
					case ETypeExpr(targetName) if (targetName == enumFullName): ctorName;
					case _: null;
				}
			case ECall(callee, _):
				extractEnumCtorName(callee, enumFullName);
			case _:
				null;
		};
	}

	static function isSubjectNullable(subject:IrExpr):Bool {
		var cur = subject;
		var depth = 0;
		while (depth < 32) {
			switch (cur.ty) {
				case TNull(_):
					return true;
				case _:
			}
			switch (cur.kind) {
				case EEnumIndex(inner), EMeta(_, inner), ECast(inner, _, _):
					cur = inner;
				case _:
					return false;
			}
			depth = depth + 1;
		}
		return false;
	}

	static function isWildcardCaseValue(val:IrExpr, subject:IrExpr):Bool {
		return switch (unwrapCaseValue(val).kind) {
			case EConst(ICNull): !isSubjectNullable(subject);
			case ELocal(_): true;
			case _: false;
		};
	}

	static function resolveEnumCaseIndex(val:IrExpr, matchedEnum:IrEnumDecl):Null<Int> {
		var unwrapped = unwrapCaseValue(val);
		return switch (unwrapped.kind) {
			case EConst(ICInt(idx)):
				var ctor = IrQueries.findEnumCtorByIndex(matchedEnum, idx);
				ctor != null ? ctor.index : null;
			case EConst(ICString(ctorName)):
				var ctor = IrQueries.findEnumCtor(matchedEnum, ctorName);
				ctor != null ? ctor.index : null;
			case _:
				var ctorName = extractEnumCtorName(unwrapped, matchedEnum.fullName);
				if (ctorName != null) {
					var ctor = IrQueries.findEnumCtor(matchedEnum, ctorName);
					ctor != null ? ctor.index : null;
				} else {
					null;
				}
		};
	}

	static function exprAlwaysTerminates(e:IrExpr, ?symtab:IrSymtab):Bool {
		return switch (e.kind) {
			case EReturn(_), EThrow(_), EBreak, EContinue:
				true;
			case EBlock(stmts):
				for (s in stmts) {
					if (exprAlwaysTerminates(s, symtab)) {
						return true;
					}
				}
				false;
			case EIf(_, thenBranch, elseBranch):
				elseBranch != null && exprAlwaysTerminates(thenBranch, symtab) && exprAlwaysTerminates(elseBranch, symtab);
			case ESwitch(subject, cases, defaultBody, _):
				if (cases.length == 0 && defaultBody == null) {
					return false;
				}
				for (c in cases) {
					if (!exprAlwaysTerminates(c.body, symtab)) {
						return false;
					}
				}
				if (defaultBody != null) {
					exprAlwaysTerminates(defaultBody, symtab);
				} else if (symtab != null) {
					var matchedEnum = resolveSwitchEnum(subject, symtab);
					if (matchedEnum == null || matchedEnum.ctors.length == 0) {
						false;
					} else {
						var coveredIndices:Array<Int> = [];
						var hasWildcardCase = false;
						for (c in cases) {
							for (val in c.values) {
								if (isWildcardCaseValue(val, subject)) {
									hasWildcardCase = true;
								} else {
									var matchedCtorIdx = resolveEnumCaseIndex(val, matchedEnum);
									if (matchedCtorIdx != null && !containsInt(coveredIndices, matchedCtorIdx)) {
										coveredIndices.push(matchedCtorIdx);
									}
								}
							}
						}
						hasWildcardCase || coveredIndices.length >= matchedEnum.ctors.length;
					}
				} else {
					false;
				}
			case ETry(body, catches):
				if (!exprAlwaysTerminates(body, symtab)) {
					return false;
				}
				for (c in catches) {
					if (!exprAlwaysTerminates(c.body, symtab)) {
						return false;
					}
				}
				true;
			case EMeta(_, inner), ECast(inner, _, _):
				exprAlwaysTerminates(inner, symtab);
			case _:
				false;
		};
	}

	static function mergeIntSet(dst:Array<Int>, src:Array<Int>):Void {
		var i = 0;
		while (i < src.length) {
			if (!containsInt(dst, src[i])) {
				dst.push(src[i]);
			}
			i = i + 1;
		}
	}

	static function removeInt(items:Array<Int>, value:Int):Void {
		var i = 0;
		while (i < items.length) {
			if (items[i] == value) {
				items.splice(i, 1);
				return;
			}
			i = i + 1;
		}
	}

	static function verifyDataTable(dt:IrDataTable, seenDataNames:Array<String>, seenTableIds:Array<Int>):BirResult<Bool, String> {
		if (dt.name.length == 0) {
			return Err("DATA table has empty name");
		}
		if (containsStr(seenDataNames, dt.name)) {
			return Err("duplicate DATA table name: " + dt.name);
		}
		if (dt.declOrder < 0) {
			return Err("negative declOrder on DATA table: " + dt.name);
		}
		if (dt.tableId != null) {
			var tid:Int = dt.tableId;
			if (tid < 0) {
				return Err("negative tableId on DATA table: " + dt.name);
			}
			if (containsInt(seenTableIds, tid)) {
				return Err("duplicate tableId " + Std.string(tid) + " on DATA table: " + dt.name);
			}
			seenTableIds.push(tid);
		}
		if (dt.chunkSize != null && dt.chunkSize <= 0) {
			return Err("invalid non-positive chunkSize " + Std.string(dt.chunkSize) + " on DATA table: " + dt.name);
		}
		if (dt.sha256Prefix16 != null && dt.sha256Prefix16.length != IrDataTableUtil.SHA256_PREFIX_BYTES) {
			return Err("DATA table " + dt.name + " sha256Prefix16 must be 16 bytes, got " + Std.string(dt.sha256Prefix16.length));
		}
		seenDataNames.push(dt.name);
		switch (dt.kind) {
			case DKInts:
				if (dt.stringValues.length > 0 || dt.floatValues.length > 0 || dt.byteValues.length > 0) {
					return Err("DATA table " + dt.name + " declared DKInts but contains non-int values");
				}
			case DKStrings:
				if (dt.intValues.length > 0 || dt.floatValues.length > 0 || dt.byteValues.length > 0) {
					return Err("DATA table " + dt.name + " declared DKStrings but contains non-string values");
				}
			case DKFloats:
				if (dt.intValues.length > 0 || dt.stringValues.length > 0 || dt.byteValues.length > 0) {
					return Err("DATA table " + dt.name + " declared DKFloats but contains non-float values");
				}
			case DKBytes:
				if (dt.intValues.length > 0 || dt.stringValues.length > 0 || dt.floatValues.length > 0) {
					return Err("DATA table " + dt.name + " declared DKBytes but contains non-byte values");
				}
				var bi = 0;
				while (bi < dt.byteValues.length) {
					var bv = dt.byteValues[bi];
					if (bv < 0 || bv > 255) {
						return Err("DATA table " + dt.name + " byte out of range 0..255: " + Std.string(bv));
					}
					bi = bi + 1;
				}
		}
		if (dt.sha256Prefix16 != null) {
			var expected = IrDataTableUtil.computeSha256Prefix16(dt);
			if (!IrDataTableUtil.bytesEqual(dt.sha256Prefix16, expected)) {
				return Err("DATA table " + dt.name + " sha256Prefix16 digest mismatch");
			}
		}
		return Ok(true);
	}

	static function verifyTypeRefs(ty:IrType, symtab:IrSymtab):BirResult<Bool, String> {
		return switch (ty) {
			case TVoid, TBool, TString, TParam(_), TError:
				Ok(true);
			case TInt(width):
				if (width < 0) Err("negative Int width") else Ok(true);
			case TFloat(_):
				Ok(true);
			case TNull(inner):
				verifyTypeRefs(inner, symtab);
			case TClass(fullName, params):
				if (!symtab.hasByName(fullName)) {
					Err("unresolved class reference: " + fullName);
				} else {
					verifyTypeArray(params, symtab);
				}
			case TInterface(fullName, params):
				if (!symtab.hasByName(fullName)) {
					Err("unresolved interface reference: " + fullName);
				} else {
					verifyTypeArray(params, symtab);
				}
			case TEnum(fullName, params):
				if (!symtab.hasByName(fullName)) {
					Err("unresolved enum reference: " + fullName);
				} else {
					verifyTypeArray(params, symtab);
				}
			case TAbstract(fullName, params, underlying):
				if (!symtab.hasByName(fullName)) {
					Err("unresolved abstract reference: " + fullName);
				} else {
					switch (verifyTypeArray(params, symtab)) {
						case Err(msg): Err(msg);
						case Ok(_): verifyTypeRefs(underlying, symtab);
					}
				}
			case TTypedef(typeId, fullName, params, target):
				if (typeId <= 0) {
					Err("invalid non-positive typedef typeId on " + fullName);
				} else if (fullName.length == 0) {
					Err("empty typedef name for typeId " + Std.string(typeId));
				} else {
					switch (verifyTypeArray(params, symtab)) {
						case Err(msg): Err(msg);
						case Ok(_): verifyTypeRefs(target, symtab);
					}
				}
			case TAnon(typeId, fields):
				if (typeId <= 0) {
					Err("invalid non-positive anon struct typeId");
				} else {
					var i = 0;
					while (i < fields.length) {
						var af = fields[i];
						if (af.declOrder != null && af.declOrder < 0) {
							return Err("negative declOrder on anon field " + af.name);
						}
						if (af.originTag == RONamed || af.originTag == ROProjection) {
							if (af.declOrder == null || af.declOrder < 0) {
								return Err("missing or negative declOrder on non-anonymous record field " + af.name);
							}
						}
						switch (verifyTypeRefs(af.ty, symtab)) {
							case Err(msg): return Err(msg);
							case Ok(_):
						}
						i = i + 1;
					}
					Ok(true);
				}
			case TFn(args, ret):
				var i = 0;
				while (i < args.length) {
					switch (verifyTypeRefs(args[i].ty, symtab)) {
						case Err(msg): return Err(msg);
						case Ok(_):
					}
					i = i + 1;
				}
				verifyTypeRefs(ret, symtab);
			case TTypeRef(target):
				verifyTypeRefs(target, symtab);
		};
	}

	static function verifyTypeArray(items:Array<IrType>, symtab:IrSymtab):BirResult<Bool, String> {
		var i = 0;
		while (i < items.length) {
			switch (verifyTypeRefs(items[i], symtab)) {
				case Err(msg): return Err(msg);
				case Ok(_):
			}
			i = i + 1;
		}
		return Ok(true);
	}

	static function verifyExpr(e:IrExpr, scope:VerifyScope):BirResult<Bool, String> {
		var symtab = scope.symtab;
		if (!IrQueries.isValidOriginSpan(e.span, scope.strictSpans)) {
			return Err("RB04: missing or invalid SourceMapOriginSpan on expression");
		}
		switch (verifyTypeRefs(e.ty, symtab)) {
			case Err(msg): return Err(msg);
			case Ok(_):
		}
		return switch (e.kind) {
			case EConst(_):
				Ok(true);
			case ELocal(v):
				if (v.id < 0) {
					return Err("negative local id on " + v.name);
				}
				if (!IrQueries.isValidOriginSpan(v.span, scope.strictSpans)) {
					return Err("RB04: missing or invalid SourceMapOriginSpan on local " + v.name);
				}
				switch (verifyVarOwnership(v)) {
					case Err(msg): return Err(msg);
					case Ok(_):
				}
				switch (verifyTypeRefs(v.ty, symtab)) {
					case Err(msg): return Err(msg);
					case Ok(_):
				}
				if (containsInt(scope.movedVarIds, v.id)) {
					return Err("LIFECYCLE_USE_AFTER_MOVE: var " + v.name + " (id=" + Std.string(v.id) + ") used after move");
				}
				if (containsInt(scope.droppedVarIds, v.id)) {
					return Err("LIFECYCLE_USE_AFTER_DROP: var " + v.name + " (id=" + Std.string(v.id) + ") used after drop_local");
				}
				if (e.useMode == UMMove && scope.strictSpans) {
					if (containsInt(scope.deferCapturedVarIds, v.id)) {
						return Err("LIFECYCLE_PREMATURE_DROP_DEFER: var " + v.name + " (id=" + Std.string(v.id) + ") moved while live in active DeferStack");
					}
					if (!containsInt(scope.movedVarIds, v.id)) {
						scope.movedVarIds.push(v.id);
					}
				}
				Ok(true);
			case EArray(target, index):
				verifyPair(target, index, scope);
			case EBinOp(op, lhs, rhs):
				switch (op) {
					case BOAssign:
						switch (lhs.kind) {
							case ELocal(lv):
								if (!IrQueries.isValidOriginSpan(lhs.span, scope.strictSpans)) {
									return Err("RB04: missing or invalid SourceMapOriginSpan on assign target");
								}
								if (lv.id < 0) {
									return Err("negative local id on " + lv.name);
								}
								if (!IrQueries.isValidOriginSpan(lv.span, scope.strictSpans)) {
									return Err("RB04: missing or invalid SourceMapOriginSpan on local " + lv.name);
								}
								switch (verifyVarOwnership(lv)) {
									case Err(msg): return Err(msg);
									case Ok(_):
								}
								switch (verifyTypeRefs(lv.ty, symtab)) {
									case Err(msg): return Err(msg);
									case Ok(_):
								}
								switch (verifyExpr(rhs, scope)) {
									case Err(msg): return Err(msg);
									case Ok(_):
								}
								removeInt(scope.movedVarIds, lv.id);
								removeInt(scope.droppedVarIds, lv.id);
								Ok(true);
							case _:
								verifyPair(lhs, rhs, scope);
						}
					case _:
						verifyPair(lhs, rhs, scope);
				}
			case EUnOp(_, _, operand):
				verifyExpr(operand, scope);
			case EField(target, fieldName, _):
				if (fieldName.length == 0) Err("empty field access name") else verifyExpr(target, scope);
			case ETypeExpr(fullName):
				if (!symtab.hasByName(fullName)) Err("unresolved type expression: " + fullName) else Ok(true);
			case ECall(callee, args):
				switch (verifyExpr(callee, scope)) {
					case Err(msg): Err(msg);
					case Ok(_): verifyExprArray(args, scope);
				}
			case ENew(clsName, typeParams, args):
				if (symtab.findClass(clsName) == null) {
					Err("unresolved constructor class: " + clsName);
				} else {
					switch (verifyTypeArray(typeParams, symtab)) {
						case Err(msg): Err(msg);
						case Ok(_): verifyExprArray(args, scope);
					}
				}
			case EFunction(func):
				verifyFunc(func, "<lambda>", symtab, scope.strictSpans);
			case EVar(v, init):
				if (v.id < 0) {
					return Err("negative var id on " + v.name);
				}
				if (!IrQueries.isValidOriginSpan(v.span, scope.strictSpans)) {
					return Err("RB04: missing or invalid SourceMapOriginSpan on var " + v.name);
				}
				if (containsInt(scope.seenVarIds, v.id)) {
					return Err("RB03: duplicate IrVar.id " + Std.string(v.id) + " on var " + v.name);
				}
				scope.seenVarIds.push(v.id);
				switch (verifyVarOwnership(v)) {
					case Err(msg): return Err(msg);
					case Ok(_):
				}
				switch (verifyTypeRefs(v.ty, symtab)) {
					case Err(msg): return Err(msg);
					case Ok(_):
				}
				if (init != null) verifyExpr(init, scope) else Ok(true);
			case EBlock(stmts):
				verifyExprArray(stmts, scope);
			case EIf(cond, thenBranch, elseBranch):
				switch (verifyExpr(cond, scope)) {
					case Err(msg): return Err(msg);
					case Ok(_):
				}
				var thenScope = cloneVerifyScope(scope);
				switch (verifyExpr(thenBranch, thenScope)) {
					case Err(msg): return Err(msg);
					case Ok(_):
				}
				if (elseBranch != null) {
					var elseScope = cloneVerifyScope(scope);
					switch (verifyExpr(elseBranch, elseScope)) {
						case Err(msg): return Err(msg);
						case Ok(_):
					}
					if (!exprAlwaysTerminates(thenBranch, symtab)) {
						mergeIntSet(scope.movedVarIds, thenScope.movedVarIds);
						mergeIntSet(scope.droppedVarIds, thenScope.droppedVarIds);
						mergeIntSet(scope.flowFrameLiveVarIds, thenScope.flowFrameLiveVarIds);
					}
					if (!exprAlwaysTerminates(elseBranch, symtab)) {
						mergeIntSet(scope.movedVarIds, elseScope.movedVarIds);
						mergeIntSet(scope.droppedVarIds, elseScope.droppedVarIds);
						mergeIntSet(scope.flowFrameLiveVarIds, elseScope.flowFrameLiveVarIds);
					}
				} else {
					if (!exprAlwaysTerminates(thenBranch, symtab)) {
						mergeIntSet(scope.movedVarIds, thenScope.movedVarIds);
						mergeIntSet(scope.droppedVarIds, thenScope.droppedVarIds);
						mergeIntSet(scope.flowFrameLiveVarIds, thenScope.flowFrameLiveVarIds);
					}
				}
				Ok(true);
			case ERangeFor(iterVar, startExpr, endExpr, body):
				if (iterVar.id < 0) {
					return Err("negative range-for iterator id");
				}
				if (!IrQueries.isValidOriginSpan(iterVar.span, scope.strictSpans)) {
					return Err("RB04: missing or invalid SourceMapOriginSpan on range-for var " + iterVar.name);
				}
				if (containsInt(scope.seenVarIds, iterVar.id)) {
					return Err("RB03: duplicate IrVar.id " + Std.string(iterVar.id) + " on range-for var " + iterVar.name);
				}
				scope.seenVarIds.push(iterVar.id);
				switch (verifyVarOwnership(iterVar)) {
					case Err(msg): return Err(msg);
					case Ok(_):
				}
				switch (verifyPair(startExpr, endExpr, scope)) {
					case Err(msg): return Err(msg);
					case Ok(_):
				}
				var loopScope = cloneVerifyScope(scope);
				switch (verifyExpr(body, loopScope)) {
					case Err(msg): return Err(msg);
					case Ok(_):
				}
				mergeIntSet(scope.movedVarIds, loopScope.movedVarIds);
				mergeIntSet(scope.droppedVarIds, loopScope.droppedVarIds);
				mergeIntSet(scope.flowFrameLiveVarIds, loopScope.flowFrameLiveVarIds);
				Ok(true);
			case EWhile(cond, body, _):
				switch (verifyExpr(cond, scope)) {
					case Err(msg): return Err(msg);
					case Ok(_):
				}
				var whileScope = cloneVerifyScope(scope);
				switch (verifyExpr(body, whileScope)) {
					case Err(msg): return Err(msg);
					case Ok(_):
				}
				mergeIntSet(scope.movedVarIds, whileScope.movedVarIds);
				mergeIntSet(scope.droppedVarIds, whileScope.droppedVarIds);
				mergeIntSet(scope.flowFrameLiveVarIds, whileScope.flowFrameLiveVarIds);
				Ok(true);
			case ESwitch(subject, cases, defaultBody, isExhaustive):
				switch (verifyExpr(subject, scope)) {
					case Err(msg): return Err(msg);
					case Ok(_):
				}
				var matchedEnum = resolveSwitchEnum(subject, symtab);
				var coveredIndices:Array<Int> = [];
				var sawMatchVariantMeta = false;
				var hasWildcardCase = false;
				var mergedMoved:Array<Int> = scope.movedVarIds.copy();
				var mergedDropped:Array<Int> = scope.droppedVarIds.copy();
				var mergedFlowLive:Array<Int> = scope.flowFrameLiveVarIds.copy();
				var ci = 0;
				while (ci < cases.length) {
					var c = cases[ci];
					if (c.values.length == 0) {
						return Err("switch case has empty values list");
					}
					if (!IrQueries.isValidOriginSpan(c.span, scope.strictSpans)) {
						return Err("RB04: missing or invalid SourceMapOriginSpan on switch case");
					}
					var vi = 0;
					while (vi < c.values.length) {
						var val = c.values[vi];
						switch (verifyExpr(val, scope)) {
							case Err(msg): return Err(msg);
							case Ok(_):
						}
						if (matchedEnum != null && (matchedEnum.ctors.length > 0 || scope.strictSpans)) {
							if (isWildcardCaseValue(val, subject)) {
								hasWildcardCase = true;
							} else {
								var unwrappedVal = unwrapCaseValue(val);
								switch (unwrappedVal.kind) {
									case EConst(ICInt(idx)):
										var ctorByIdx = IrQueries.findEnumCtorByIndex(matchedEnum, idx);
										if (ctorByIdx == null) {
											return Err("RB02: enum discriminant " + Std.string(idx) + " does not belong to enum " + matchedEnum.fullName);
										}
										if (!containsInt(coveredIndices, ctorByIdx.index)) {
											coveredIndices.push(ctorByIdx.index);
										}
									case EConst(ICString(ctorName)):
										sawMatchVariantMeta = true;
										var ctorByName = IrQueries.findEnumCtor(matchedEnum, ctorName);
										if (ctorByName == null) {
											return Err("RB02: unknown enum variant '" + ctorName + "' on enum " + matchedEnum.fullName);
										}
										if (!containsInt(coveredIndices, ctorByName.index)) {
											coveredIndices.push(ctorByName.index);
										}
									case _:
										var refCtorName = extractEnumCtorName(unwrappedVal, matchedEnum.fullName);
										if (refCtorName != null) {
											var ctorByRef = IrQueries.findEnumCtor(matchedEnum, refCtorName);
											if (ctorByRef == null) {
												return Err("RB02: unknown enum variant '" + refCtorName + "' on enum " + matchedEnum.fullName);
											}
											if (!containsInt(coveredIndices, ctorByRef.index)) {
												coveredIndices.push(ctorByRef.index);
											}
										}
								}
							}
						}
						vi = vi + 1;
					}
					var caseScope = cloneVerifyScope(scope);
					switch (verifyExpr(c.body, caseScope)) {
						case Err(msg): return Err(msg);
						case Ok(_):
					}
					if (!exprAlwaysTerminates(c.body, symtab)) {
						mergeIntSet(mergedMoved, caseScope.movedVarIds);
						mergeIntSet(mergedDropped, caseScope.droppedVarIds);
						mergeIntSet(mergedFlowLive, caseScope.flowFrameLiveVarIds);
					}
					ci = ci + 1;
				}
				if (matchedEnum != null && (matchedEnum.ctors.length > 0 || scope.strictSpans) && defaultBody == null && !hasWildcardCase && (isExhaustive || sawMatchVariantMeta)) {
					if (coveredIndices.length < matchedEnum.ctors.length) {
						return Err("RB02: non-exhaustive match_variant on enum " + matchedEnum.fullName + ": covered " + Std.string(coveredIndices.length) + " of " + Std.string(matchedEnum.ctors.length));
					}
				}
				if (defaultBody != null) {
					var defScope = cloneVerifyScope(scope);
					switch (verifyExpr(defaultBody, defScope)) {
						case Err(msg): return Err(msg);
						case Ok(_):
					}
					if (!exprAlwaysTerminates(defaultBody, symtab)) {
						mergeIntSet(mergedMoved, defScope.movedVarIds);
						mergeIntSet(mergedDropped, defScope.droppedVarIds);
						mergeIntSet(mergedFlowLive, defScope.flowFrameLiveVarIds);
					}
				}
				scope.movedVarIds = mergedMoved;
				scope.droppedVarIds = mergedDropped;
				scope.flowFrameLiveVarIds = mergedFlowLive;
				Ok(true);
			case ETry(body, catches):
				var mergedMoved:Array<Int> = scope.movedVarIds.copy();
				var mergedDropped:Array<Int> = scope.droppedVarIds.copy();
				var mergedFlowLive:Array<Int> = scope.flowFrameLiveVarIds.copy();
				var bodyScope = cloneVerifyScope(scope);
				switch (verifyExpr(body, bodyScope)) {
					case Err(msg): return Err(msg);
					case Ok(_):
				}
				if (!exprAlwaysTerminates(body, symtab)) {
					mergeIntSet(mergedMoved, bodyScope.movedVarIds);
					mergeIntSet(mergedDropped, bodyScope.droppedVarIds);
					mergeIntSet(mergedFlowLive, bodyScope.flowFrameLiveVarIds);
				}
				var ci = 0;
				while (ci < catches.length) {
					var catchLocal = catches[ci].local;
					if (catchLocal.id < 0) {
						return Err("negative catch local id on " + catchLocal.name);
					}
					if (!IrQueries.isValidOriginSpan(catchLocal.span, scope.strictSpans)) {
						return Err("RB04: missing or invalid SourceMapOriginSpan on catch local " + catchLocal.name);
					}
					if (containsInt(scope.seenVarIds, catchLocal.id)) {
						return Err("RB03: duplicate IrVar.id " + Std.string(catchLocal.id) + " on catch local " + catchLocal.name);
					}
					var catchScope = cloneVerifyScope(scope);
					catchScope.seenVarIds.push(catchLocal.id);
					switch (verifyVarOwnership(catchLocal)) {
						case Err(msg): return Err(msg);
						case Ok(_):
					}
					switch (verifyTypeRefs(catchLocal.ty, symtab)) {
						case Err(msg): return Err(msg);
						case Ok(_):
					}
					switch (verifyExpr(catches[ci].body, catchScope)) {
						case Err(msg): return Err(msg);
						case Ok(_):
					}
					if (!exprAlwaysTerminates(catches[ci].body, symtab)) {
						mergeIntSet(mergedMoved, catchScope.movedVarIds);
						mergeIntSet(mergedDropped, catchScope.droppedVarIds);
						mergeIntSet(mergedFlowLive, catchScope.flowFrameLiveVarIds);
					}
					ci = ci + 1;
				}
				scope.movedVarIds = mergedMoved;
				scope.droppedVarIds = mergedDropped;
				scope.flowFrameLiveVarIds = mergedFlowLive;
				Ok(true);
			case EReturn(value):
				if (value != null) verifyExpr(value, scope) else Ok(true);
			case EBreak, EContinue:
				Ok(true);
			case EThrow(value):
				verifyExpr(value, scope);
			case ECast(inner, targetTy, _):
				switch (verifyTypeRefs(targetTy, symtab)) {
					case Err(msg): Err(msg);
					case Ok(_): verifyExpr(inner, scope);
				}
			case EArrayDecl(elements):
				verifyExprArray(elements, scope);
			case EObjectDecl(typeId, fields):
				if (typeId <= 0) {
					Err("invalid non-positive object decl typeId");
				} else {
					var i = 0;
					while (i < fields.length) {
						if (fields[i].name.length == 0) {
							return Err("empty object literal field name");
						}
						if (!IrQueries.isValidOriginSpan(fields[i].span, scope.strictSpans)) {
							return Err("RB04: missing or invalid SourceMapOriginSpan on object field " + fields[i].name);
						}
						switch (verifyExpr(fields[i].expr, scope)) {
							case Err(msg): return Err(msg);
							case Ok(_):
						}
						i = i + 1;
					}
					Ok(true);
				}
			case EMeta(meta, inner):
				verifyMetaExpr(meta.name, meta.params, inner, scope);
			case EEnumIndex(inner):
				verifyExpr(inner, scope);
			case EEnumParameter(inner, enumFullName, ctorName, paramIndex):
				var en = symtab.findEnum(enumFullName);
				if (en == null) {
					Err("RB02: unresolved enum parameter target: " + enumFullName);
				} else if (ctorName.length == 0 || paramIndex < 0) {
					Err("RB02: invalid enum parameter metadata on " + enumFullName);
				} else if (en.ctors.length == 0 && !scope.strictSpans) {
					verifyExpr(inner, scope);
				} else {
					var ctor = IrQueries.findEnumCtor(en, ctorName);
					if (ctor == null) {
						Err("RB02: unknown enum variant '" + ctorName + "' on enum " + enumFullName);
					} else if (paramIndex >= ctor.args.length) {
						Err("RB02: variant '" + ctorName + "' on enum " + enumFullName + " paramIndex " + Std.string(paramIndex) + " out of range (arity=" + Std.string(ctor.args.length) + ")");
					} else {
						verifyExpr(inner, scope);
					}
				}
		};
	}

	static function verifyMetaExpr(name:String, params:Array<String>, inner:IrExpr, scope:VerifyScope):BirResult<Bool, String> {
		if (name == BirMeta.DROP_LOCAL) {
			switch (inner.kind) {
				case ELocal(v):
					if (containsInt(scope.movedVarIds, v.id)) {
						return Err("LIFECYCLE_USE_AFTER_MOVE: drop_local on moved var " + v.name + " (id=" + Std.string(v.id) + ")");
					}
					if (containsInt(scope.droppedVarIds, v.id)) {
						return Err("LIFECYCLE_DOUBLE_DROP: var " + v.name + " (id=" + Std.string(v.id) + ") dropped twice");
					}
					if (containsInt(scope.deferCapturedVarIds, v.id)) {
						return Err("LIFECYCLE_PREMATURE_DROP_DEFER: var " + v.name + " (id=" + Std.string(v.id) + ") dropped while live in active DeferStack");
					}
					if (containsInt(scope.flowFrameLiveVarIds, v.id)) {
						return Err("LIFECYCLE_DROP_FLOW_FRAME_LIVE: var " + v.name + " (id=" + Std.string(v.id) + ") dropped while handed off to FlowFrame");
					}
					scope.droppedVarIds.push(v.id);
					return Ok(true);
				case _:
					return verifyExpr(inner, scope);
			}
		} else if (name == BirMeta.MOVE_LOCAL) {
			switch (inner.kind) {
				case ELocal(v):
					if (containsInt(scope.movedVarIds, v.id)) {
						return Err("LIFECYCLE_USE_AFTER_MOVE: move_local on already moved var " + v.name + " (id=" + Std.string(v.id) + ")");
					}
					if (containsInt(scope.droppedVarIds, v.id)) {
						return Err("LIFECYCLE_USE_AFTER_DROP: move_local on dropped var " + v.name + " (id=" + Std.string(v.id) + ")");
					}
					if (containsInt(scope.deferCapturedVarIds, v.id)) {
						return Err("LIFECYCLE_PREMATURE_DROP_DEFER: var " + v.name + " (id=" + Std.string(v.id) + ") moved while live in active DeferStack");
					}
					if (containsInt(scope.flowFrameLiveVarIds, v.id)) {
						return Err("LIFECYCLE_MOVE_FLOW_FRAME_LIVE: var " + v.name + " (id=" + Std.string(v.id) + ") moved while handed off to FlowFrame");
					}
					scope.movedVarIds.push(v.id);
					return Ok(true);
				case _:
					return verifyExpr(inner, scope);
			}
		} else if (name == BirMeta.MATCH_VARIANT) {
			// params: [enumFullName, ctorName, bindCount]
			if (params.length < 3) {
				return Err("RB02: match_variant metadata requires [enumFullName, ctorName, bindCount]");
			}
			var en = scope.symtab.findEnum(params[0]);
			if (en == null) {
				return Err("RB02: unresolved enum '" + params[0] + "' in match_variant");
			}
			var ctor = IrQueries.findEnumCtor(en, params[1]);
			if (ctor == null) {
				return Err("RB02: unknown enum variant '" + params[1] + "' on enum " + params[0]);
			}
			var bindCount = Std.parseInt(params[2]);
			if (bindCount == null || bindCount < 0) {
				return Err("RB02: invalid bindCount '" + params[2] + "' on match_variant");
			}
			if (bindCount != ctor.args.length) {
				return Err("RB02: variant '" + params[1] + "' on enum " + params[0] + " expects " + Std.string(ctor.args.length) + " bindings, got " + Std.string(bindCount));
			}
			return verifyExpr(inner, scope);
		} else if (name == BirMeta.MATCH_VARIANT_PARAM) {
			// params: [enumFullName, ctorName, paramIndex]
			if (params.length < 3) {
				return Err("RB02: match_variant_param metadata requires [enumFullName, ctorName, paramIndex]");
			}
			var en = scope.symtab.findEnum(params[0]);
			if (en == null) {
				return Err("RB02: unresolved enum '" + params[0] + "' in match_variant_param");
			}
			var ctor = IrQueries.findEnumCtor(en, params[1]);
			if (ctor == null) {
				return Err("RB02: unknown enum variant '" + params[1] + "' on enum " + params[0]);
			}
			var paramIndex = Std.parseInt(params[2]);
			if (paramIndex == null || paramIndex < 0 || paramIndex >= ctor.args.length) {
				return Err("RB02: invalid paramIndex '" + params[2] + "' on match_variant_param for " + params[0] + "." + params[1]);
			}
			return verifyExpr(inner, scope);
		} else if (name == BirMeta.PANIC_ARITH) {
			return verifyExpr(inner, scope);
		} else if (name == "suspend" || name == "await" || name == "checkpoint") {
			if (scope.flowFrame != null && params.length >= 1) {
				var stateIdx = Std.parseInt(params[0]);
				if (stateIdx == null || stateIdx < 0 || stateIdx >= scope.flowFrame.stateCount) {
					return Err("LIFECYCLE_INVALID_FLOW_FRAME: invalid suspend state index '" + params[0] + "'");
				}
				var liveVars = scope.flowFrame.liveVarIdsByState[stateIdx];
				var li = 0;
				while (li < liveVars.length) {
					var lid = liveVars[li];
					if (containsInt(scope.droppedVarIds, lid)) {
						return Err("LIFECYCLE_DROP_FLOW_FRAME_LIVE: var id=" + Std.string(lid) + " dropped before FlowFrame handoff at state " + Std.string(stateIdx));
					}
					if (!containsInt(scope.flowFrameLiveVarIds, lid)) {
						scope.flowFrameLiveVarIds.push(lid);
					}
					li = li + 1;
				}
			}
			return verifyExpr(inner, scope);
		}
		return verifyExpr(inner, scope);
	}

	static function verifyPair(a:IrExpr, b:IrExpr, scope:VerifyScope):BirResult<Bool, String> {
		switch (verifyExpr(a, scope)) {
			case Err(msg): return Err(msg);
			case Ok(_):
		}
		return verifyExpr(b, scope);
	}

	static function verifyExprArray(items:Array<IrExpr>, scope:VerifyScope):BirResult<Bool, String> {
		var i = 0;
		while (i < items.length) {
			switch (verifyExpr(items[i], scope)) {
				case Err(msg): return Err(msg);
				case Ok(_):
			}
			i = i + 1;
		}
		return Ok(true);
	}

	static function verifyVarOwnership(v:IrVar):BirResult<Bool, String> {
		if (v.ownership != null) {
			if (v.isInout && v.ownership != OKInout) {
				return Err("var " + v.name + " has isInout=true but conflicting ownership");
			}
			if (!v.isInout && v.ownership == OKInout) {
				return Err("var " + v.name + " has ownership=OKInout but isInout=false");
			}
		}
		return Ok(true);
	}

	static function containsInt(items:Array<Int>, value:Int):Bool {
		var i = 0;
		while (i < items.length) {
			if (items[i] == value) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function containsStr(items:Array<String>, value:String):Bool {
		var i = 0;
		while (i < items.length) {
			if (items[i] == value) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}
}
