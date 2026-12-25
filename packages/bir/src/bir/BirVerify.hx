package bir;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrTypeDecl;
import bir.IrAst.IrVar;
import bir.IrModule.IrDataTable;
import bir.IrModule.IrDataTableUtil;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrModule.IrSymtab;
import bir.IrTypes.BirResult;
import bir.IrTypes.IrType;
import bir.IrTypes.OwnershipKind;
import bir.IrTypes.RecordOriginTag;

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
				var res = verifyDecl(decl, symtab, seenTypeIds, seenNames, seenDeclOrders);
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

	static function verifyDecl(
		decl:IrTypeDecl,
		symtab:IrSymtab,
		seenTypeIds:Array<Int>,
		seenNames:Array<String>,
		seenDeclOrders:Array<Int>
	):BirResult<Int, String> {
		return switch (decl) {
			case IDClass(d):
				verifyClassLike(d, symtab, seenTypeIds, seenNames, seenDeclOrders, false);
			case IDInterface(d):
				verifyClassLike(d, symtab, seenTypeIds, seenNames, seenDeclOrders, true);
			case IDEnum(d):
				verifyEnum(d, symtab, seenTypeIds, seenNames, seenDeclOrders);
			case IDAbstract(d):
				var idRes = registerDeclIdentity(d.typeId, d.fullName, d.declOrder, seenTypeIds, seenNames, seenDeclOrders);
				switch (idRes) {
					case Err(msg): Err(msg);
					case Ok(_):
						var uRes = verifyTypeRefs(d.underlying, symtab);
						switch (uRes) {
							case Err(msg): Err(msg);
							case Ok(_):
								var f1 = verifyFieldList(d.fields, symtab);
								switch (f1) {
									case Err(msg): Err(msg);
									case Ok(c1):
										var f2 = verifyFieldList(d.statics, symtab);
										switch (f2) {
											case Err(msg): Err(msg);
											case Ok(c2): Ok(c1 + c2);
										}
								}
						}
				}
			case IDTypedef(d):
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
		isInterface:Bool
	):BirResult<Int, String> {
		var idRes = registerDeclIdentity(d.typeId, d.fullName, d.declOrder, seenTypeIds, seenNames, seenDeclOrders);
		switch (idRes) {
			case Err(msg):
				return Err(msg);
			case Ok(_):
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
			switch (verifyField(d.ctor, symtab)) {
				case Err(msg): return Err(msg);
				case Ok(_): count = count + 1;
			}
		}
		switch (verifyFieldList(d.fields, symtab)) {
			case Err(msg): return Err(msg);
			case Ok(c1): count = count + c1;
		}
		switch (verifyFieldList(d.statics, symtab)) {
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
		seenDeclOrders:Array<Int>
	):BirResult<Int, String> {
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
			if (c.name.length == 0) {
				return Err("enum " + d.fullName + " has empty constructor name");
			}
			if (containsStr(seenCtorNames, c.name)) {
				return Err("enum " + d.fullName + " has duplicate constructor " + c.name);
			}
			if (c.index != i) {
				return Err("enum " + d.fullName + " constructor " + c.name + " index mismatch: expected " + Std.string(i) + " got " + Std.string(c.index));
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

	static function verifyFieldList(fields:Array<IrField>, symtab:IrSymtab):BirResult<Int, String> {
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
			switch (verifyField(f, symtab)) {
				case Err(msg): return Err(msg);
				case Ok(_):
			}
			i = i + 1;
		}
		return Ok(fields.length);
	}

	static function verifyField(f:IrField, symtab:IrSymtab):BirResult<Bool, String> {
		if (f.declOrder < 0) {
			return Err("negative field declOrder on " + f.name);
		}
		switch (verifyTypeRefs(f.ty, symtab)) {
			case Err(msg): return Err(msg);
			case Ok(_):
		}
		if (f.init != null) {
			switch (verifyExpr(f.init, symtab)) {
				case Err(msg): return Err(msg);
				case Ok(_):
			}
		}
		switch (f.kind) {
			case IFKVar(_, _):
			case IFKMethod(func):
				var ai = 0;
				while (ai < func.args.length) {
					if (func.args[ai].id < 0) {
						return Err("negative param id on method " + f.name);
					}
					switch (verifyVarOwnership(func.args[ai])) {
						case Err(msg): return Err(msg);
						case Ok(_):
					}
					switch (verifyTypeRefs(func.args[ai].ty, symtab)) {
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
					switch (verifyExpr(func.body, symtab)) {
						case Err(msg): return Err(msg);
						case Ok(_):
					}
				}
		}
		return Ok(true);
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

	static function verifyExpr(e:IrExpr, symtab:IrSymtab):BirResult<Bool, String> {
		switch (verifyTypeRefs(e.ty, symtab)) {
			case Err(msg): return Err(msg);
			case Ok(_):
		}
		return switch (e.kind) {
			case EConst(_):
				Ok(true);
			case ELocal(v):
				if (v.id < 0) {
					Err("negative local id on " + v.name);
				} else {
					switch (verifyVarOwnership(v)) {
						case Err(msg): Err(msg);
						case Ok(_): verifyTypeRefs(v.ty, symtab);
					}
				}
			case EArray(target, index):
				verifyPair(target, index, symtab);
			case EBinOp(_, lhs, rhs):
				verifyPair(lhs, rhs, symtab);
			case EUnOp(_, _, operand):
				verifyExpr(operand, symtab);
			case EField(target, fieldName, _):
				if (fieldName.length == 0) Err("empty field access name") else verifyExpr(target, symtab);
			case ETypeExpr(fullName):
				if (!symtab.hasByName(fullName)) Err("unresolved type expression: " + fullName) else Ok(true);
			case ECall(callee, args):
				switch (verifyExpr(callee, symtab)) {
					case Err(msg): Err(msg);
					case Ok(_): verifyExprArray(args, symtab);
				}
			case ENew(clsName, typeParams, args):
				if (symtab.findClass(clsName) == null) {
					Err("unresolved constructor class: " + clsName);
				} else {
					switch (verifyTypeArray(typeParams, symtab)) {
						case Err(msg): Err(msg);
						case Ok(_): verifyExprArray(args, symtab);
					}
				}
			case EFunction(func):
				var ai = 0;
				while (ai < func.args.length) {
					var arg = func.args[ai];
					if (arg.id < 0) {
						return Err("negative function arg id on " + arg.name);
					}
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
					case Err(msg): Err(msg);
					case Ok(_):
						if (func.body != null) verifyExpr(func.body, symtab) else Ok(true);
				}
			case EVar(v, init):
				if (v.id < 0) {
					Err("negative var id on " + v.name);
				} else {
					switch (verifyVarOwnership(v)) {
						case Err(msg): Err(msg);
						case Ok(_):
							switch (verifyTypeRefs(v.ty, symtab)) {
								case Err(msg): Err(msg);
								case Ok(_):
									if (init != null) verifyExpr(init, symtab) else Ok(true);
							}
					}
				}
			case EBlock(stmts):
				verifyExprArray(stmts, symtab);
			case EIf(cond, thenBranch, elseBranch):
				switch (verifyPair(cond, thenBranch, symtab)) {
					case Err(msg): Err(msg);
					case Ok(_):
						if (elseBranch != null) verifyExpr(elseBranch, symtab) else Ok(true);
				}
			case ERangeFor(iterVar, startExpr, endExpr, body):
				if (iterVar.id < 0) {
					Err("negative range-for iterator id");
				} else {
					switch (verifyVarOwnership(iterVar)) {
						case Err(msg): Err(msg);
						case Ok(_):
							switch (verifyPair(startExpr, endExpr, symtab)) {
								case Err(msg): Err(msg);
								case Ok(_): verifyExpr(body, symtab);
							}
					}
				}
			case EWhile(cond, body, _):
				verifyPair(cond, body, symtab);
			case ESwitch(subject, cases, defaultBody, _):
				switch (verifyExpr(subject, symtab)) {
					case Err(msg): Err(msg);
					case Ok(_):
						var ci = 0;
						while (ci < cases.length) {
							var c = cases[ci];
							if (c.values.length == 0) {
								return Err("switch case has empty values list");
							}
							switch (verifyExprArray(c.values, symtab)) {
								case Err(msg): return Err(msg);
								case Ok(_):
							}
							switch (verifyExpr(c.body, symtab)) {
								case Err(msg): return Err(msg);
								case Ok(_):
							}
							ci = ci + 1;
						}
						if (defaultBody != null) verifyExpr(defaultBody, symtab) else Ok(true);
				}
			case ETry(body, catches):
				switch (verifyExpr(body, symtab)) {
					case Err(msg): Err(msg);
					case Ok(_):
						var ci = 0;
						while (ci < catches.length) {
							var catchLocal = catches[ci].local;
							if (catchLocal.id < 0) {
								return Err("negative catch local id on " + catchLocal.name);
							}
							switch (verifyVarOwnership(catchLocal)) {
								case Err(msg): return Err(msg);
								case Ok(_):
							}
							switch (verifyTypeRefs(catchLocal.ty, symtab)) {
								case Err(msg): return Err(msg);
								case Ok(_):
							}
							switch (verifyExpr(catches[ci].body, symtab)) {
								case Err(msg): return Err(msg);
								case Ok(_):
							}
							ci = ci + 1;
						}
						Ok(true);
				}
			case EReturn(value):
				if (value != null) verifyExpr(value, symtab) else Ok(true);
			case EBreak, EContinue:
				Ok(true);
			case EThrow(value):
				verifyExpr(value, symtab);
			case ECast(inner, targetTy, _):
				switch (verifyTypeRefs(targetTy, symtab)) {
					case Err(msg): Err(msg);
					case Ok(_): verifyExpr(inner, symtab);
				}
			case EArrayDecl(elements):
				verifyExprArray(elements, symtab);
			case EObjectDecl(typeId, fields):
				if (typeId <= 0) {
					Err("invalid non-positive object decl typeId");
				} else {
					var i = 0;
					while (i < fields.length) {
						if (fields[i].name.length == 0) {
							return Err("empty object literal field name");
						}
						switch (verifyExpr(fields[i].expr, symtab)) {
							case Err(msg): return Err(msg);
							case Ok(_):
						}
						i = i + 1;
					}
					Ok(true);
				}
			case EMeta(_, inner):
				verifyExpr(inner, symtab);
			case EEnumIndex(inner):
				verifyExpr(inner, symtab);
			case EEnumParameter(inner, enumFullName, ctorName, paramIndex):
				if (symtab.findEnum(enumFullName) == null) {
					Err("unresolved enum parameter target: " + enumFullName);
				} else if (ctorName.length == 0 || paramIndex < 0) {
					Err("invalid enum parameter metadata on " + enumFullName);
				} else {
					verifyExpr(inner, symtab);
				}
		};
	}

	static function verifyPair(a:IrExpr, b:IrExpr, symtab:IrSymtab):BirResult<Bool, String> {
		switch (verifyExpr(a, symtab)) {
			case Err(msg): return Err(msg);
			case Ok(_):
		}
		return verifyExpr(b, symtab);
	}

	static function verifyExprArray(items:Array<IrExpr>, symtab:IrSymtab):BirResult<Bool, String> {
		var i = 0;
		while (i < items.length) {
			switch (verifyExpr(items[i], symtab)) {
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
