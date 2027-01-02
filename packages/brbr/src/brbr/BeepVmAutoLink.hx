package brbr;

import bir.BirCodec;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrFunc;
import bir.IrAst.IrTypeDecl;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.BirResult;
import bir.IrTypes.IrType;
import brbr.host.HostIo;

/**
 * Demand-driven BIR library linker driven by explicit `--link-bir` paths
 * and symbol-table reference resolution.
 *
 * When the caller passes an explicit BIR library path, `maybeLink` builds a
 * symbol-to-module index from that library, collects unresolved type and
 * module references from the input `IrProgram`, computes the transitive
 * closure of needed modules, remaps type IDs to avoid collisions, and merges
 * any new `__extern__` declarations into the program.
 */
class BeepVmAutoLink {
	static function collectTypeRefNames(ty:Null<IrType>, out:Array<String>):Void {
		if (ty == null) {
			return;
		}
		switch (ty) {
			case TClass(name, params) | TInterface(name, params) | TEnum(name, params):
				if (name != null && name != "") {
					out.push(name);
				}
				collectTypeListRefNames(params, out);
			case TAbstract(name, params, underlying):
				if (name != null && name != "") {
					out.push(name);
				}
				collectTypeListRefNames(params, out);
				collectTypeRefNames(underlying, out);
			case TTypedef(_, name, params, target):
				if (name != null && name != "") {
					out.push(name);
				}
				collectTypeListRefNames(params, out);
				collectTypeRefNames(target, out);
			case TAnon(_, fields):
				var i = 0;
				while (i < fields.length) {
					collectTypeRefNames(fields[i].ty, out);
					i = i + 1;
				}
			case TFn(args, ret):
				var i = 0;
				while (i < args.length) {
					collectTypeRefNames(args[i].ty, out);
					i = i + 1;
				}
				collectTypeRefNames(ret, out);
			case TNull(inner) | TTypeRef(inner):
				collectTypeRefNames(inner, out);
			case _:
		}
	}

	static function collectTypeListRefNames(params:Null<Array<IrType>>, out:Array<String>):Void {
		if (params == null) {
			return;
		}
		var i = 0;
		while (i < params.length) {
			collectTypeRefNames(params[i], out);
			i = i + 1;
		}
	}

	static function collectFuncRefNames(fn:Null<IrFunc>, out:Array<String>):Void {
		if (fn == null) {
			return;
		}
		collectTypeRefNames(fn.retTy, out);
		var i = 0;
		while (i < fn.args.length) {
			collectTypeRefNames(fn.args[i].ty, out);
			if (fn.args[i].defaultExpr != null) {
				collectExprRefNames(fn.args[i].defaultExpr, out);
			}
			i = i + 1;
		}
		collectExprRefNames(fn.body, out);
	}

	static function collectExprListRefNames(list:Null<Array<IrExpr>>, out:Array<String>):Void {
		if (list == null) {
			return;
		}
		var i = 0;
		while (i < list.length) {
			collectExprRefNames(list[i], out);
			i = i + 1;
		}
	}

	static function collectExprRefNames(e:Null<IrExpr>, out:Array<String>):Void {
		if (e == null) {
			return;
		}
		collectTypeRefNames(e.ty, out);
		switch (e.kind) {
			case ELocal(v):
				collectTypeRefNames(v.ty, out);
				if (v.defaultExpr != null) {
					collectExprRefNames(v.defaultExpr, out);
				}
			case ETypeExpr(fullName):
				if (fullName != null && fullName != "") {
					out.push(fullName);
				}
			case ENew(classFullName, typeParams, args):
				if (classFullName != null && classFullName != "") {
					out.push(classFullName);
				}
				collectTypeListRefNames(typeParams, out);
				collectExprListRefNames(args, out);
			case ECall(callee, args):
				collectExprRefNames(callee, out);
				collectExprListRefNames(args, out);
			case EField(target, _, _):
				collectExprRefNames(target, out);
			case EArray(target, index):
				collectExprRefNames(target, out);
				collectExprRefNames(index, out);
			case EBinOp(_, lhs, rhs):
				collectExprRefNames(lhs, out);
				collectExprRefNames(rhs, out);
			case EUnOp(_, _, operand) | EMeta(_, operand) | EEnumIndex(operand):
				collectExprRefNames(operand, out);
			case EEnumParameter(expr, enumFullName, _, _):
				if (enumFullName != null && enumFullName != "") {
					out.push(enumFullName);
				}
				collectExprRefNames(expr, out);
			case EFunction(func):
				collectFuncRefNames(func, out);
			case EVar(v, init):
				collectTypeRefNames(v.ty, out);
				if (v.defaultExpr != null) {
					collectExprRefNames(v.defaultExpr, out);
				}
				collectExprRefNames(init, out);
			case EBlock(stmts):
				collectExprListRefNames(stmts, out);
			case EIf(cond, thenBranch, elseBranch):
				collectExprRefNames(cond, out);
				collectExprRefNames(thenBranch, out);
				collectExprRefNames(elseBranch, out);
			case ERangeFor(iterVar, startExpr, endExpr, body):
				collectTypeRefNames(iterVar.ty, out);
				if (iterVar.defaultExpr != null) {
					collectExprRefNames(iterVar.defaultExpr, out);
				}
				collectExprRefNames(startExpr, out);
				collectExprRefNames(endExpr, out);
				collectExprRefNames(body, out);
			case EWhile(cond, body, _):
				collectExprRefNames(cond, out);
				collectExprRefNames(body, out);
			case ESwitch(subject, cases, defaultBody, _):
				collectExprRefNames(subject, out);
				collectExprRefNames(defaultBody, out);
				var i = 0;
				while (i < cases.length) {
					collectExprListRefNames(cases[i].values, out);
					collectExprRefNames(cases[i].body, out);
					i = i + 1;
				}
			case ETry(body, catches):
				collectExprRefNames(body, out);
				var i = 0;
				while (i < catches.length) {
					collectTypeRefNames(catches[i].local.ty, out);
					if (catches[i].local.defaultExpr != null) {
						collectExprRefNames(catches[i].local.defaultExpr, out);
					}
					collectExprRefNames(catches[i].body, out);
					i = i + 1;
				}
			case EReturn(value) | EThrow(value):
				collectExprRefNames(value, out);
			case ECast(expr, targetTy, _):
				collectTypeRefNames(targetTy, out);
				collectExprRefNames(expr, out);
			case EArrayDecl(elements):
				collectExprListRefNames(elements, out);
			case EObjectDecl(_, fields):
				var i = 0;
				while (i < fields.length) {
					collectExprRefNames(fields[i].expr, out);
					i = i + 1;
				}
			case EConst(_) | EBreak | EContinue:
		}
	}

	static function collectFieldRefNames(f:bir.IrAst.IrField, out:Array<String>):Void {
		collectTypeRefNames(f.ty, out);
		collectExprRefNames(f.init, out);
		switch (f.kind) {
			case IFKMethod(fn):
				collectFuncRefNames(fn, out);
			case _:
		}
	}

	static function collectClassRefNames(cls:IrClassDecl, out:Array<String>):Void {
		collectTypeRefNames(cls.superClass, out);
		collectTypeListRefNames(cls.interfaces, out);
		if (cls.ctor != null) {
			collectFieldRefNames(cls.ctor, out);
		}
		var fi = 0;
		while (fi < cls.fields.length) {
			collectFieldRefNames(cls.fields[fi], out);
			fi = fi + 1;
		}
		var si = 0;
		while (si < cls.statics.length) {
			collectFieldRefNames(cls.statics[si], out);
			si = si + 1;
		}
	}

	static function collectModuleRefNames(m:IrModule, out:Array<String>):Void {
		var ii = 0;
		while (ii < m.imports.length) {
			if (m.imports[ii] != null && m.imports[ii] != "") {
				out.push(m.imports[ii]);
			}
			ii = ii + 1;
		}
		var di = 0;
		while (di < m.decls.length) {
			var d:IrTypeDecl = m.decls[di];
			switch (d) {
				case IDClass(cls) | IDInterface(cls):
					collectClassRefNames(cls, out);
				case IDTypedef(td):
					collectTypeRefNames(td.target, out);
				case IDAbstract(ab):
					collectTypeRefNames(ab.underlying, out);
					collectTypeListRefNames(ab.fromTypes, out);
					collectTypeListRefNames(ab.toTypes, out);
					var afi = 0;
					while (afi < ab.fields.length) {
						collectFieldRefNames(ab.fields[afi], out);
						afi = afi + 1;
					}
					var asi = 0;
					while (asi < ab.statics.length) {
						collectFieldRefNames(ab.statics[asi], out);
						asi = asi + 1;
					}
				case IDEnum(en):
					var ci = 0;
					while (ci < en.ctors.length) {
						var pi = 0;
						while (pi < en.ctors[ci].args.length) {
							collectTypeRefNames(en.ctors[ci].args[pi].ty, out);
							pi = pi + 1;
						}
						ci = ci + 1;
					}
			}
			di = di + 1;
		}
	}

	static function addShortOwner(shortToModules:Map<String, Array<String>>, shortName:String, modName:String):Void {
		if (shortName == "") {
			return;
		}
		var owners = shortToModules.get(shortName);
		if (owners == null) {
			shortToModules.set(shortName, [modName]);
		} else if (owners.indexOf(modName) < 0) {
			owners.push(modName);
		}
	}

	static function addSymbolOwners(
		symToModule:Map<String, String>,
		shortToModules:Map<String, Array<String>>,
		mod:IrModule
	):Void {
		if (mod.name == "__extern__") {
			return;
		}
		symToModule.set(mod.name, mod.name);
		var di = 0;
		while (di < mod.decls.length) {
			switch (mod.decls[di]) {
				case IDClass(c) | IDInterface(c):
					if (c.fullName != "") symToModule.set(c.fullName, mod.name);
					addShortOwner(shortToModules, c.name, mod.name);
				case IDEnum(e):
					if (e.fullName != "") symToModule.set(e.fullName, mod.name);
					addShortOwner(shortToModules, e.name, mod.name);
				case IDTypedef(t):
					if (t.fullName != "") symToModule.set(t.fullName, mod.name);
					addShortOwner(shortToModules, t.name, mod.name);
				case IDAbstract(a):
					if (a.fullName != "") symToModule.set(a.fullName, mod.name);
					addShortOwner(shortToModules, a.name, mod.name);
			}
			di = di + 1;
		}
	}

	static function resolveOwnerModule(
		symToModule:Map<String, String>,
		shortToModules:Map<String, Array<String>>,
		refName:String
	):BirResult<Null<String>, String> {
		if (symToModule.exists(refName)) {
			return Ok(symToModule.get(refName));
		}
		var dot = refName.lastIndexOf(".");
		if (dot >= 0) {
			var prefix = refName.substr(0, dot);
			if (symToModule.exists(prefix)) {
				return Ok(symToModule.get(prefix));
			}
			var shortName = refName.substr(dot + 1);
			var owners = shortToModules.get(shortName);
			if (owners != null) {
				if (owners.length == 1) {
					return Ok(owners[0]);
				}
				if (owners.length > 1) {
					return Err("BeepVmAutoLink ambiguous short symbol '" + refName + "' matches multiple modules: " + owners.join(", "));
				}
			}
		}
		return Ok(null);
	}

	public static function maybeLink(
		program:IrProgram,
		linkBirPath:Null<String>
	):BirResult<{program:IrProgram, linkedCount:Int}, String> {
		if (linkBirPath == null || linkBirPath == "") {
			return Ok({program: program, linkedCount: 0});
		}
		if (!HostIo.exists(linkBirPath)) {
			return Err("link-bir file not found: " + linkBirPath);
		}
		var decoder = BirCodec.newProgramDecoder();
		switch (HostIo.forEachLine(linkBirPath, function(line:String) {
			return decoder.feedLine(line);
		})) {
			case Err(msg):
				return Err("BeepVmAutoLink failed to read " + linkBirPath + ": " + msg);
			case Ok(_):
		}
		var libProg = switch (decoder.finish()) {
			case Err(msg):
				return Err("BeepVmAutoLink failed to decode " + linkBirPath + ": " + msg);
			case Ok(p):
				p;
		};

		var existing:Map<String, Bool> = new Map();
		var existingDecls:Map<String, Bool> = new Map();
		var merged:Array<IrModule> = [];
		var maxTypeId = 0;
		var i = 0;
		while (i < program.modules.length) {
			var um = program.modules[i];
			if (um != null) {
				existing.set(um.name, true);
				merged.push(um);
				var udi = 0;
				while (udi < um.decls.length) {
					var dn = switch (um.decls[udi]) {
						case IDClass(c) | IDInterface(c): c.fullName;
						case IDEnum(e): e.fullName;
						case IDTypedef(t): t.fullName;
						case IDAbstract(a): a.fullName;
					};
					existingDecls.set(dn, true);
					udi = udi + 1;
				}
				var uMax = maxModuleTypeId(um);
				if (uMax > maxTypeId) {
					maxTypeId = uMax;
				}
			}
			i = i + 1;
		}

		var libByName:Map<String, IrModule> = new Map();
		var symToModule:Map<String, String> = new Map();
		var shortToModules:Map<String, Array<String>> = new Map();
		var li = 0;
		while (li < libProg.modules.length) {
			var lm = libProg.modules[li];
			if (lm != null) {
				libByName.set(lm.name, lm);
				addSymbolOwners(symToModule, shortToModules, lm);
			}
			li = li + 1;
		}

		var needed:Map<String, Bool> = new Map();
		var queue:Array<String> = [];
		var userRefs:Array<String> = [];
		var ui = 0;
		while (ui < program.modules.length) {
			var um2 = program.modules[ui];
			if (um2 != null) {
				collectModuleRefNames(um2, userRefs);
			}
			ui = ui + 1;
		}
		var ri = 0;
		while (ri < userRefs.length) {
			var rName = userRefs[ri];
			if (!existingDecls.exists(rName) && !existing.exists(rName)) {
				var owner = switch (resolveOwnerModule(symToModule, shortToModules, rName)) {
					case Err(msg): return Err(msg);
					case Ok(o): o;
				};
				if (owner != null && !existing.exists(owner) && !needed.exists(owner)) {
					needed.set(owner, true);
					queue.push(owner);
				}
			}
			ri = ri + 1;
		}

		var qi = 0;
		while (qi < queue.length) {
			var modName = queue[qi];
			qi = qi + 1;
			var modObj = libByName.get(modName);
			if (modObj == null) {
				continue;
			}
			var modRefs:Array<String> = [];
			collectModuleRefNames(modObj, modRefs);
			var mri = 0;
			while (mri < modRefs.length) {
				var mr = modRefs[mri];
				if (!existingDecls.exists(mr) && !existing.exists(mr)) {
					var depOwner = switch (resolveOwnerModule(symToModule, shortToModules, mr)) {
						case Err(msg): return Err(msg);
						case Ok(o): o;
					};
					if (depOwner != null && !existing.exists(depOwner) && !needed.exists(depOwner)) {
						needed.set(depOwner, true);
						queue.push(depOwner);
					}
				}
				mri = mri + 1;
			}
		}

		if (queue.length == 0) {
			return Ok({program: program, linkedCount: 0});
		}

		var userResultDecl = findPopulatedEnumDecl(program.modules, "std.Result");
		var libResultDecl = findPopulatedEnumDecl(libProg.modules, "std.Result");
		var tidOffset = maxTypeId;
		var linked = 0;
		var j = 0;
		while (j < libProg.modules.length) {
			var lm2 = libProg.modules[j];
			if (lm2 != null && (lm2.name == "__extern__" || (!existing.exists(lm2.name) && needed.exists(lm2.name)))) {
				if (lm2.name == "__extern__" && existing.exists("__extern__")) {
					var shiftedExt = if (tidOffset > 0) {
						switch (remapModuleTypeIds(lm2, tidOffset, userResultDecl, libResultDecl, linkBirPath)) {
							case Ok(m): m;
							case Err(msg): return Err(msg);
						}
					} else {
						lm2;
					};
					var targetIdx = -1;
					var mi = 0;
					while (mi < merged.length) {
						if (merged[mi] != null && merged[mi].name == "__extern__") {
							targetIdx = mi;
							break;
						}
						mi = mi + 1;
					}
					if (targetIdx >= 0) {
						var combinedDecls = merged[targetIdx].decls.copy();
						var nextOrder = 0;
						for (ed0 in combinedDecls) {
							var eo = switch (ed0) {
								case IDClass(c) | IDInterface(c): c.declOrder;
								case IDEnum(e): e.declOrder;
								case IDTypedef(t): t.declOrder;
								case IDAbstract(a): a.declOrder;
							};
							if (eo >= nextOrder) nextOrder = eo + 1;
						}
						var di2 = 0;
						while (di2 < shiftedExt.decls.length) {
							var d2 = shiftedExt.decls[di2];
							var dn2 = switch (d2) {
								case IDClass(c) | IDInterface(c): c.fullName;
								case IDEnum(e): e.fullName;
								case IDTypedef(t): t.fullName;
								case IDAbstract(a): a.fullName;
							};
							if (!existingDecls.exists(dn2)) {
								existingDecls.set(dn2, true);
								switch (d2) {
									case IDClass(c) | IDInterface(c): c.declOrder = nextOrder;
									case IDEnum(e): e.declOrder = nextOrder;
									case IDTypedef(t): t.declOrder = nextOrder;
									case IDAbstract(a): a.declOrder = nextOrder;
								};
								nextOrder = nextOrder + 1;
								combinedDecls.push(d2);
							}
							di2 = di2 + 1;
						}
						var prevExt = merged[targetIdx];
						merged[targetIdx] = {
							name: prevExt.name,
							fileIdx: prevExt.fileIdx,
							filePath: prevExt.filePath,
							imports: prevExt.imports,
							decls: combinedDecls,
							dataTables: prevExt.dataTables,
							span: prevExt.span
						};
					}
					j = j + 1;
					continue;
				}
				existing.set(lm2.name, true);
				var shifted = if (tidOffset > 0) {
					switch (remapModuleTypeIds(lm2, tidOffset, userResultDecl, libResultDecl, linkBirPath)) {
						case Ok(m): m;
						case Err(msg): return Err(msg);
					}
				} else {
					lm2;
				};
				if (lm2.name == "__extern__") {
					var filteredDecls:Array<IrTypeDecl> = [];
					var di = 0;
					while (di < shifted.decls.length) {
						var d = shifted.decls[di];
						var dn = switch (d) {
							case IDClass(c) | IDInterface(c): c.fullName;
							case IDEnum(e): e.fullName;
							case IDTypedef(t): t.fullName;
							case IDAbstract(a): a.fullName;
						};
						if (!existingDecls.exists(dn)) {
							existingDecls.set(dn, true);
							filteredDecls.push(d);
						}
						di = di + 1;
					}
					shifted = {
						name: shifted.name,
						fileIdx: shifted.fileIdx,
						filePath: shifted.filePath,
						imports: shifted.imports,
						decls: filteredDecls,
						dataTables: shifted.dataTables,
						span: shifted.span
					};
				}
				merged.push(shifted);
				if (lm2.name != "__extern__") {
					linked = linked + 1;
				}
			}
			j = j + 1;
		}

		if (linked == 0) {
			return Ok({program: program, linkedCount: 0});
		}

		var outProg:IrProgram = {
			formatVersion: program.formatVersion,
			modules: merged,
			mainModule: program.mainModule,
			mainType: program.mainType,
			ownership: program.ownership != null ? program.ownership : libProg.ownership,
			resultEscape: program.resultEscape != null ? program.resultEscape : libProg.resultEscape,
			nonEscapingMut: (program.nonEscapingMut == true || libProg.nonEscapingMut == true) ? true : (program.nonEscapingMut != null ? program.nonEscapingMut : libProg.nonEscapingMut),
			containsCowContainer: (program.containsCowContainer == true || libProg.containsCowContainer == true) ? true : (program.containsCowContainer != null ? program.containsCowContainer : libProg.containsCowContainer),
			originTag: program.originTag != null ? program.originTag : libProg.originTag
		};
		return Ok({program: outProg, linkedCount: linked});
	}

	static function maxModuleTypeId(m:IrModule):Int {
		var mx = 0;
		var i = 0;
		while (i < m.decls.length) {
			var tid = switch (m.decls[i]) {
				case IDClass(cls) | IDInterface(cls): cls.typeId;
				case IDEnum(en): en.typeId;
				case IDTypedef(td): td.typeId;
				case IDAbstract(ab): ab.typeId;
			};
			if (tid > mx) {
				mx = tid;
			}
			i = i + 1;
		}
		return mx;
	}

	static function shiftTid(tid:Int, offset:Int):Int {
		return tid > 0 ? tid + offset : tid;
	}

	static function remapType(ty:Null<IrType>, offset:Int):Null<IrType> {
		if (ty == null) {
			return null;
		}
		return switch (ty) {
			case TClass(name, params):
				TClass(name, remapTypeArray(params, offset));
			case TInterface(name, params):
				TInterface(name, remapTypeArray(params, offset));
			case TEnum(name, params):
				TEnum(name, remapTypeArray(params, offset));
			case TAbstract(name, params, underlying):
				TAbstract(name, remapTypeArray(params, offset), remapType(underlying, offset));
			case TTypedef(tid, name, params, target):
				TTypedef(shiftTid(tid, offset), name, remapTypeArray(params, offset), remapType(target, offset));
			case TAnon(tid, fields):
				var outFields:Array<bir.IrTypes.IrAnonField> = [];
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					outFields.push({
						name: f.name,
						ty: remapType(f.ty, offset),
						isOptional: f.isOptional,
						isFinal: f.isFinal,
						declOrder: f.declOrder,
						originTag: f.originTag
					});
					i = i + 1;
				}
				TAnon(shiftTid(tid, offset), outFields);
			case TFn(args, ret):
				var outArgs:Array<bir.IrTypes.IrFnArg> = [];
				var i = 0;
				while (i < args.length) {
					var a = args[i];
					outArgs.push({name: a.name, ty: remapType(a.ty, offset), isOptional: a.isOptional});
					i = i + 1;
				}
				TFn(outArgs, remapType(ret, offset));
			case TNull(inner):
				TNull(remapType(inner, offset));
			case TParam(info):
				TParam(remapTypeParamInfo(info, offset));
			case TTypeRef(inner):
				TTypeRef(remapType(inner, offset));
			case _:
				ty;
		};
	}

	static function remapTypeParamInfo(info:bir.IrTypes.IrTypeParamInfo, offset:Int):bir.IrTypes.IrTypeParamInfo {
		return {
			name: info.name,
			ownerId: shiftTid(info.ownerId, offset),
			constraints: remapTypeArray(info.constraints, offset)
		};
	}

	static function remapTypeParamInfoArray(list:Null<Array<bir.IrTypes.IrTypeParamInfo>>, offset:Int):Null<Array<bir.IrTypes.IrTypeParamInfo>> {
		if (list == null) {
			return null;
		}
		var out:Array<bir.IrTypes.IrTypeParamInfo> = [];
		var i = 0;
		while (i < list.length) {
			out.push(remapTypeParamInfo(list[i], offset));
			i = i + 1;
		}
		return out;
	}

	static function remapTypeArray(list:Null<Array<IrType>>, offset:Int):Null<Array<IrType>> {
		if (list == null) {
			return null;
		}
		var out:Array<IrType> = [];
		var i = 0;
		while (i < list.length) {
			out.push(remapType(list[i], offset));
			i = i + 1;
		}
		return out;
	}

	static function remapVar(v:bir.IrAst.IrVar, offset:Int):bir.IrAst.IrVar {
		return {
			id: v.id,
			name: v.name,
			ty: remapType(v.ty, offset),
			isMutable: v.isMutable,
			isInout: v.isInout,
			isCaptured: v.isCaptured,
			floatRole: v.floatRole,
			useMode: v.useMode,
			span: v.span,
			isOptional: v.isOptional,
			defaultExpr: remapExpr(v.defaultExpr, offset),
			ownership: v.ownership,
			nonEscapingMut: v.nonEscapingMut
		};
	}

	static function remapExpr(e:Null<IrExpr>, offset:Int):Null<IrExpr> {
		if (e == null) {
			return null;
		}
		var nextKind = switch (e.kind) {
			case ELocal(v):
				ELocal(remapVar(v, offset));
			case ENew(classFullName, typeParams, args):
				ENew(classFullName, remapTypeArray(typeParams, offset), remapExprArray(args, offset));
			case ECall(callee, args):
				ECall(remapExpr(callee, offset), remapExprArray(args, offset));
			case EField(target, fieldName, kind):
				EField(remapExpr(target, offset), fieldName, kind);
			case EArray(target, index):
				EArray(remapExpr(target, offset), remapExpr(index, offset));
			case EBinOp(op, lhs, rhs):
				EBinOp(op, remapExpr(lhs, offset), remapExpr(rhs, offset));
			case EUnOp(op, postFix, operand):
				EUnOp(op, postFix, remapExpr(operand, offset));
			case EMeta(m, operand):
				EMeta(m, remapExpr(operand, offset));
			case EEnumIndex(operand):
				EEnumIndex(remapExpr(operand, offset));
			case EEnumParameter(expr, enumFullName, ctorName, paramIndex):
				EEnumParameter(remapExpr(expr, offset), enumFullName, ctorName, paramIndex);
			case EFunction(func):
				EFunction(remapFunc(func, offset));
			case EVar(v, init):
				EVar(remapVar(v, offset), remapExpr(init, offset));
			case EBlock(stmts):
				EBlock(remapExprArray(stmts, offset));
			case EIf(cond, thenBranch, elseBranch):
				EIf(remapExpr(cond, offset), remapExpr(thenBranch, offset), remapExpr(elseBranch, offset));
			case ERangeFor(iterVar, startExpr, endExpr, body):
				ERangeFor(remapVar(iterVar, offset), remapExpr(startExpr, offset), remapExpr(endExpr, offset), remapExpr(body, offset));
			case EWhile(cond, body, normalWhile):
				EWhile(remapExpr(cond, offset), remapExpr(body, offset), normalWhile);
			case ESwitch(subject, cases, defaultBody, exhaust):
				var outCases:Array<bir.IrAst.IrSwitchCase> = [];
				var i = 0;
				while (i < cases.length) {
					var c = cases[i];
					outCases.push({values: remapExprArray(c.values, offset), body: remapExpr(c.body, offset), span: c.span});
					i = i + 1;
				}
				ESwitch(remapExpr(subject, offset), outCases, remapExpr(defaultBody, offset), exhaust);
			case ETry(body, catches):
				var outCatches:Array<bir.IrAst.IrCatch> = [];
				var i = 0;
				while (i < catches.length) {
					var ct = catches[i];
					outCatches.push({
						local: remapVar(ct.local, offset),
						body: remapExpr(ct.body, offset),
						span: ct.span
					});
					i = i + 1;
				}
				ETry(remapExpr(body, offset), outCatches);
			case EReturn(value):
				EReturn(remapExpr(value, offset));
			case EThrow(value):
				EThrow(remapExpr(value, offset));
			case ECast(expr, targetTy, isSafe):
				ECast(remapExpr(expr, offset), remapType(targetTy, offset), isSafe);
			case EArrayDecl(elements):
				EArrayDecl(remapExprArray(elements, offset));
			case EObjectDecl(tid, fields):
				var outFields:Array<bir.IrAst.IrObjectField> = [];
				var i = 0;
				while (i < fields.length) {
					var fl = fields[i];
					outFields.push({name: fl.name, expr: remapExpr(fl.expr, offset), span: fl.span});
					i = i + 1;
				}
				EObjectDecl(shiftTid(tid, offset), outFields);
			case _:
				e.kind;
		};
		return {
			kind: nextKind,
			ty: remapType(e.ty, offset),
			span: e.span,
			floatRole: e.floatRole,
			useMode: e.useMode
		};
	}

	static function remapExprArray(list:Null<Array<IrExpr>>, offset:Int):Null<Array<IrExpr>> {
		if (list == null) {
			return null;
		}
		var out:Array<IrExpr> = [];
		var i = 0;
		while (i < list.length) {
			out.push(remapExpr(list[i], offset));
			i = i + 1;
		}
		return out;
	}

	static function remapFunc(fn:Null<IrFunc>, offset:Int):Null<IrFunc> {
		if (fn == null) {
			return null;
		}
		var outArgs:Array<bir.IrAst.IrVar> = [];
		var i = 0;
		while (i < fn.args.length) {
			outArgs.push(remapVar(fn.args[i], offset));
			i = i + 1;
		}
		return {
			args: outArgs,
			retTy: remapType(fn.retTy, offset),
			body: remapExpr(fn.body, offset),
			span: fn.span,
			resultEscape: fn.resultEscape,
			flowFrame: fn.flowFrame,
			deferStack: fn.deferStack
		};
	}

	static function remapField(f:bir.IrAst.IrField, offset:Int):bir.IrAst.IrField {
		var nextKind = switch (f.kind) {
			case IFKMethod(fn): bir.IrAst.IrFieldKind.IFKMethod(remapFunc(fn, offset));
			case _: f.kind;
		};
		return {
			name: f.name,
			meta: f.meta,
			isPublic: f.isPublic,
			isStatic: f.isStatic,
			isFinal: f.isFinal,
			isInline: f.isInline,
			isOverride: f.isOverride,
			isExtern: f.isExtern,
			ty: remapType(f.ty, offset),
			kind: nextKind,
			init: remapExpr(f.init, offset),
			declOrder: f.declOrder,
			span: f.span
		};
	}

	static function remapClassDecl(cls:IrClassDecl, offset:Int):IrClassDecl {
		var outIfs:Array<IrType> = [];
		var ii = 0;
		while (ii < cls.interfaces.length) {
			outIfs.push(remapType(cls.interfaces[ii], offset));
			ii = ii + 1;
		}
		var outFields:Array<bir.IrAst.IrField> = [];
		var fi = 0;
		while (fi < cls.fields.length) {
			outFields.push(remapField(cls.fields[fi], offset));
			fi = fi + 1;
		}
		var outStatics:Array<bir.IrAst.IrField> = [];
		var si = 0;
		while (si < cls.statics.length) {
			outStatics.push(remapField(cls.statics[si], offset));
			si = si + 1;
		}
		return {
			typeId: shiftTid(cls.typeId, offset),
			fullName: cls.fullName,
			pack: cls.pack,
			name: cls.name,
			meta: cls.meta,
			metaFlags: cls.metaFlags,
			reprRole: cls.reprRole,
			capFlags: cls.capFlags,
			classKind: cls.classKind,
			typeParams: remapTypeParamInfoArray(cls.typeParams, offset),
			superClass: remapType(cls.superClass, offset),
			interfaces: outIfs,
			ctor: cls.ctor != null ? remapField(cls.ctor, offset) : null,
			fields: outFields,
			statics: outStatics,
			declOrder: cls.declOrder,
			span: cls.span,
			containsCowContainer: cls.containsCowContainer,
			originTag: cls.originTag
		};
	}

	static function findPopulatedEnumDecl(modules:Array<IrModule>, fullName:String):Null<bir.IrAst.IrEnumDecl> {
		var i = 0;
		while (i < modules.length) {
			var m = modules[i];
			if (m != null) {
				var di = 0;
				while (di < m.decls.length) {
					switch (m.decls[di]) {
						case IDEnum(en) if (en.fullName == fullName && en.ctors.length > 0):
							return en;
						case _:
					}
					di = di + 1;
				}
			}
			i = i + 1;
		}
		return null;
	}

	static function remapEnumCtors(ctors:Array<bir.IrAst.IrEnumCtor>, offset:Int):Array<bir.IrAst.IrEnumCtor> {
		var outCtors:Array<bir.IrAst.IrEnumCtor> = [];
		var ci = 0;
		while (ci < ctors.length) {
			var c = ctors[ci];
			var outArgs:Array<bir.IrAst.IrVar> = [];
			var ai = 0;
			while (ai < c.args.length) {
				outArgs.push(remapVar(c.args[ai], offset));
				ai = ai + 1;
			}
			outCtors.push({name: c.name, index: c.index, args: outArgs, ty: remapType(c.ty, offset), declOrder: c.declOrder, span: c.span});
			ci = ci + 1;
		}
		return outCtors;
	}

	static function remapModuleTypeIds(
		m:IrModule,
		offset:Int,
		userResultDecl:Null<bir.IrAst.IrEnumDecl>,
		libResultDecl:Null<bir.IrAst.IrEnumDecl>,
		linkBirPath:String
	):BirResult<IrModule, String> {
		var outDecls:Array<IrTypeDecl> = [];
		var i = 0;
		while (i < m.decls.length) {
			var d = m.decls[i];
			var nd:IrTypeDecl = switch (d) {
				case IDClass(cls): IDClass(remapClassDecl(cls, offset));
				case IDInterface(cls): IDInterface(remapClassDecl(cls, offset));
				case IDEnum(en):
					var outCtors = remapEnumCtors(en.ctors, offset);
					var outTypeParams = remapTypeParamInfoArray(en.typeParams, offset);
					var shiftedTid = shiftTid(en.typeId, offset);
					if (en.fullName == "std.Result" && outCtors.length == 0) {
						if (userResultDecl != null) {
							outTypeParams = userResultDecl.typeParams;
							outCtors = userResultDecl.ctors.copy();
						} else if (libResultDecl != null) {
							outTypeParams = remapTypeParamInfoArray(libResultDecl.typeParams, offset);
							outCtors = remapEnumCtors(libResultDecl.ctors, offset);
						} else {
							return Err("BeepVmAutoLink: enum std.Result in module " + m.name + " has no constructors and no populated std.Result declaration was found in program or " + linkBirPath);
						}
					}
					IDEnum({
						typeId: shiftedTid,
						fullName: en.fullName,
						pack: en.pack,
						name: en.name,
						meta: en.meta,
						metaFlags: en.metaFlags,
						reprRole: en.reprRole,
						capFlags: en.capFlags,
						typeParams: outTypeParams,
						ctors: outCtors,
						declOrder: en.declOrder,
						span: en.span,
						containsCowContainer: en.containsCowContainer
					});
				case IDTypedef(td):
					IDTypedef({
						typeId: shiftTid(td.typeId, offset),
						fullName: td.fullName,
						pack: td.pack,
						name: td.name,
						meta: td.meta,
						metaFlags: td.metaFlags,
						typeParams: remapTypeParamInfoArray(td.typeParams, offset),
						target: remapType(td.target, offset),
						declOrder: td.declOrder,
						span: td.span
					});
				case IDAbstract(ab):
					var outFields:Array<bir.IrAst.IrField> = [];
					var fi = 0;
					while (fi < ab.fields.length) {
						outFields.push(remapField(ab.fields[fi], offset));
						fi = fi + 1;
					}
					var outStatics:Array<bir.IrAst.IrField> = [];
					var si = 0;
					while (si < ab.statics.length) {
						outStatics.push(remapField(ab.statics[si], offset));
						si = si + 1;
					}
					IDAbstract({
						typeId: shiftTid(ab.typeId, offset),
						fullName: ab.fullName,
						implFullName: ab.implFullName,
						pack: ab.pack,
						name: ab.name,
						meta: ab.meta,
						metaFlags: ab.metaFlags,
						reprRole: ab.reprRole,
						capFlags: ab.capFlags,
						typeParams: remapTypeParamInfoArray(ab.typeParams, offset),
						underlying: remapType(ab.underlying, offset),
						fromTypes: remapTypeArray(ab.fromTypes, offset),
						toTypes: remapTypeArray(ab.toTypes, offset),
						fields: outFields,
						statics: outStatics,
						declOrder: ab.declOrder,
						span: ab.span
					});
			};
			outDecls.push(nd);
			i = i + 1;
		}
		return Ok({
			name: m.name,
			fileIdx: m.fileIdx,
			filePath: m.filePath,
			imports: m.imports,
			decls: outDecls,
			dataTables: m.dataTables,
			span: m.span
		});
	}
}
