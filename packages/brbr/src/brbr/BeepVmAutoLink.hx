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
 * Demand-driven linker for the 18-module pure Boring BeepVM.
 *
 * When a user IrProgram references BeepVm, CompiledModule, VmSession, or
 * beep.vm.* and does not already include beep.VmPlugin, BrbrCli calls
 * `maybeLink` to merge the 18 pure Boring BeepVM modules from
 * `out/beep/beep_vm.bir.jsonl` (never /tmp) so all 5 native backends emit
 * real BeepVm.loadBbc / instantiateSession delegation without stubs.
 */
class BeepVmAutoLink {
	static final VM_MODULES:Array<String> = [
		"beep.Ast",
		"beep.BbcWriter",
		"beep.BbcReader",
		"beep.VmMemory",
		"beep.VmSlabHeap",
		"beep.VmArena",
		"beep.VmDefer",
		"beep.VmSandbox",
		"beep.VmDecimal",
		"beep.VmLower",
		"beep.VmExec",
		"beep.VmExecRecordArray",
		"beep.VmExecEnumTupleMap",
		"beep.VmExecCallFrame",
		"beep.VmExecClosureLoop",
		"beep.VmExecDyn",
		"beep.VmExecErr",
		"beep.VmPlugin"
	];

	static final DEFAULT_CANDIDATES:Array<String> = [
		"out/beep/beep_vm.bir.jsonl",
		"../out/beep/beep_vm.bir.jsonl",
		"../../out/beep/beep_vm.bir.jsonl"
	];

	public static function isVmModuleName(name:String):Bool {
		var i = 0;
		while (i < VM_MODULES.length) {
			if (VM_MODULES[i] == name) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	public static function hasVmPlugin(program:IrProgram):Bool {
		var i = 0;
		while (i < program.modules.length) {
			var m = program.modules[i];
			if (m != null && (m.name == "beep.VmPlugin" || m.name == "VmPlugin")) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function isVmRefName(s:Null<String>):Bool {
		if (s == null || s == "") {
			return false;
		}
		return s == "BeepVm"
			|| s == "CompiledModule"
			|| s == "VmSession"
			|| StringTools.startsWith(s, "beep.vm.")
			|| s.indexOf(".BeepVm") >= 0
			|| s.indexOf(".CompiledModule") >= 0
			|| s.indexOf(".VmSession") >= 0;
	}

	static function typeListRefsVm(params:Null<Array<IrType>>):Bool {
		if (params == null) {
			return false;
		}
		var i = 0;
		while (i < params.length) {
			if (typeRefsVm(params[i])) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function typeRefsVm(ty:Null<IrType>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TClass(name, params) | TInterface(name, params) | TEnum(name, params):
				isVmRefName(name) || typeListRefsVm(params);
			case TAbstract(name, params, underlying):
				isVmRefName(name) || typeListRefsVm(params) || typeRefsVm(underlying);
			case TTypedef(_, name, params, target):
				isVmRefName(name) || typeListRefsVm(params) || typeRefsVm(target);
			case TAnon(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (typeRefsVm(fields[i].ty)) {
						return true;
					}
					i = i + 1;
				}
				false;
			case TFn(args, ret):
				var i = 0;
				while (i < args.length) {
					if (typeRefsVm(args[i].ty)) {
						return true;
					}
					i = i + 1;
				}
				typeRefsVm(ret);
			case TNull(inner) | TTypeRef(inner):
				typeRefsVm(inner);
			case _:
				false;
		};
	}

	static function funcRefsVm(fn:Null<IrFunc>):Bool {
		if (fn == null) {
			return false;
		}
		if (typeRefsVm(fn.retTy)) {
			return true;
		}
		var i = 0;
		while (i < fn.args.length) {
			if (typeRefsVm(fn.args[i].ty)) {
				return true;
			}
			i = i + 1;
		}
		return exprRefsVm(fn.body);
	}

	static function exprListRefsVm(list:Null<Array<IrExpr>>):Bool {
		if (list == null) {
			return false;
		}
		var i = 0;
		while (i < list.length) {
			if (exprRefsVm(list[i])) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function exprRefsVm(e:Null<IrExpr>):Bool {
		if (e == null) {
			return false;
		}
		if (typeRefsVm(e.ty)) {
			return true;
		}
		return switch (e.kind) {
			case ELocal(v):
				typeRefsVm(v.ty);
			case ETypeExpr(fullName):
				isVmRefName(fullName);
			case ENew(classFullName, typeParams, args):
				isVmRefName(classFullName) || typeListRefsVm(typeParams) || exprListRefsVm(args);
			case ECall(callee, args):
				exprRefsVm(callee) || exprListRefsVm(args);
			case EField(target, fieldName, _):
				fieldName == "loadBbc" || fieldName == "instantiateSession" || exprRefsVm(target);
			case EArray(target, index):
				exprRefsVm(target) || exprRefsVm(index);
			case EBinOp(_, lhs, rhs):
				exprRefsVm(lhs) || exprRefsVm(rhs);
			case EUnOp(_, _, operand) | EMeta(_, operand) | EEnumIndex(operand):
				exprRefsVm(operand);
			case EEnumParameter(expr, enumFullName, _, _):
				isVmRefName(enumFullName) || exprRefsVm(expr);
			case EFunction(func):
				funcRefsVm(func);
			case EVar(v, init):
				typeRefsVm(v.ty) || exprRefsVm(init);
			case EBlock(stmts):
				exprListRefsVm(stmts);
			case EIf(cond, thenBranch, elseBranch):
				exprRefsVm(cond) || exprRefsVm(thenBranch) || exprRefsVm(elseBranch);
			case ERangeFor(iterVar, startExpr, endExpr, body):
				typeRefsVm(iterVar.ty) || exprRefsVm(startExpr) || exprRefsVm(endExpr) || exprRefsVm(body);
			case EWhile(cond, body, _):
				exprRefsVm(cond) || exprRefsVm(body);
			case ESwitch(subject, cases, defaultBody, _):
				if (exprRefsVm(subject) || exprRefsVm(defaultBody)) {
					return true;
				}
				var i = 0;
				while (i < cases.length) {
					if (exprListRefsVm(cases[i].values) || exprRefsVm(cases[i].body)) {
						return true;
					}
					i = i + 1;
				}
				false;
			case ETry(body, catches):
				if (exprRefsVm(body)) {
					return true;
				}
				var i = 0;
				while (i < catches.length) {
					if (typeRefsVm(catches[i].local.ty) || exprRefsVm(catches[i].body)) {
						return true;
					}
					i = i + 1;
				}
				false;
			case EReturn(value):
				exprRefsVm(value);
			case EThrow(value):
				exprRefsVm(value);
			case ECast(expr, targetTy, _):
				typeRefsVm(targetTy) || exprRefsVm(expr);
			case EArrayDecl(elements):
				exprListRefsVm(elements);
			case EObjectDecl(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (exprRefsVm(fields[i].expr)) {
						return true;
					}
					i = i + 1;
				}
				false;
			case EConst(_) | EBreak | EContinue:
				false;
		};
	}

	static function classRefsVm(cls:IrClassDecl):Bool {
		if (isVmRefName(cls.name) || isVmRefName(cls.fullName)) {
			return true;
		}
		if (typeRefsVm(cls.superClass)) {
			return true;
		}
		var fi = 0;
		while (fi < cls.fields.length) {
			var f = cls.fields[fi];
			if (typeRefsVm(f.ty) || exprRefsVm(f.init)) {
				return true;
			}
			fi = fi + 1;
		}
		return false;
	}

	public static function referencesBeepVm(program:IrProgram):Bool {
		var mi = 0;
		while (mi < program.modules.length) {
			var m = program.modules[mi];
			if (m == null) {
				mi = mi + 1;
				continue;
			}
			var ii = 0;
			while (ii < m.imports.length) {
				if (isVmRefName(m.imports[ii])) {
					return true;
				}
				ii = ii + 1;
			}
			var di = 0;
			while (di < m.decls.length) {
				var d:IrTypeDecl = m.decls[di];
				var hit = switch (d) {
					case IDClass(cls) | IDInterface(cls):
						classRefsVm(cls);
					case IDTypedef(td):
						typeRefsVm(td.target);
					case IDAbstract(ab):
						typeRefsVm(ab.underlying);
					case IDEnum(en):
						var eh = false;
						var ci = 0;
						while (ci < en.ctors.length) {
							var pi = 0;
							while (pi < en.ctors[ci].args.length) {
								if (typeRefsVm(en.ctors[ci].args[pi].ty)) {
									eh = true;
									break;
								}
								pi = pi + 1;
							}
							if (eh) {
								break;
							}
							ci = ci + 1;
						}
						eh;
				};
				if (hit) {
					return true;
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		return false;
	}

	static function resolveVmBirPath(overridePath:Null<String>):Null<String> {
		if (overridePath != null && overridePath != "") {
			return HostIo.exists(overridePath) ? overridePath : null;
		}
		var i = 0;
		while (i < DEFAULT_CANDIDATES.length) {
			var c = DEFAULT_CANDIDATES[i];
			if (HostIo.exists(c)) {
				return c;
			}
			i = i + 1;
		}
		return null;
	}

	public static function maybeLink(
		program:IrProgram,
		overridePath:Null<String>
	):BirResult<{program:IrProgram, linkedCount:Int}, String> {
		if (hasVmPlugin(program) || !referencesBeepVm(program)) {
			return Ok({program: program, linkedCount: 0});
		}
		var vmBirPath = resolveVmBirPath(overridePath);
		if (vmBirPath == null) {
			return Ok({program: program, linkedCount: 0});
		}
		var decoder = BirCodec.newProgramDecoder();
		switch (HostIo.forEachLine(vmBirPath, function(line:String) {
			return decoder.feedLine(line);
		})) {
			case Err(msg):
				return Err("BeepVmAutoLink failed to read " + vmBirPath + ": " + msg);
			case Ok(_):
		}
		var vmProg = switch (decoder.finish()) {
			case Err(msg):
				return Err("BeepVmAutoLink failed to decode " + vmBirPath + ": " + msg);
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

		var tidOffset = maxTypeId;
		var linked = 0;
		var j = 0;
		while (j < vmProg.modules.length) {
			var vm = vmProg.modules[j];
			if (vm != null && (vm.name == "__extern__" || (!existing.exists(vm.name) && (isVmModuleName(vm.name) || StringTools.startsWith(vm.name, "std.") || vm.name == "haxe.crypto.Sha256")))) {
				if (vm.name == "__extern__" && existing.exists("__extern__")) {
					var shiftedExt = tidOffset > 0 ? remapModuleTypeIds(vm, tidOffset) : vm;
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
				existing.set(vm.name, true);
				var shifted = tidOffset > 0 ? remapModuleTypeIds(vm, tidOffset) : vm;
				if (vm.name == "__extern__") {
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
				if (isVmModuleName(vm.name)) {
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
			ownership: program.ownership,
			resultEscape: program.resultEscape,
			nonEscapingMut: program.nonEscapingMut,
			containsCowContainer: program.containsCowContainer,
			originTag: program.originTag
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
			case TTypeRef(inner):
				TTypeRef(remapType(inner, offset));
			case _:
				ty;
		};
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
		var nextUseMode = switch (e.kind) {
			case ELocal(_): e.useMode == bir.IrTypes.UseMode.UMMove ? bir.IrTypes.UseMode.UMRead : e.useMode;
			case _: e.useMode;
		};
		return {
			kind: nextKind,
			ty: remapType(e.ty, offset),
			span: e.span,
			floatRole: e.floatRole,
			useMode: nextUseMode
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
			typeParams: cls.typeParams,
			superClass: remapType(cls.superClass, offset),
			interfaces: outIfs,
			ctor: cls.ctor != null ? remapField(cls.ctor, offset) : null,
			fields: outFields,
			statics: outStatics,
			declOrder: cls.declOrder,
			span: cls.span
		};
	}

	static function remapModuleTypeIds(m:IrModule, offset:Int):IrModule {
		var outDecls:Array<IrTypeDecl> = [];
		var i = 0;
		while (i < m.decls.length) {
			var d = m.decls[i];
			var nd:IrTypeDecl = switch (d) {
				case IDClass(cls): IDClass(remapClassDecl(cls, offset));
				case IDInterface(cls): IDInterface(remapClassDecl(cls, offset));
				case IDEnum(en):
					var outCtors:Array<bir.IrAst.IrEnumCtor> = [];
					var ci = 0;
					while (ci < en.ctors.length) {
						var c = en.ctors[ci];
						var outArgs:Array<bir.IrAst.IrVar> = [];
						var ai = 0;
						while (ai < c.args.length) {
							outArgs.push(remapVar(c.args[ai], offset));
							ai = ai + 1;
						}
						outCtors.push({name: c.name, index: c.index, args: outArgs, ty: remapType(c.ty, offset), declOrder: c.declOrder, span: c.span});
						ci = ci + 1;
					}
					var outTypeParams = en.typeParams;
					var shiftedTid = shiftTid(en.typeId, offset);
					if (en.fullName == "std.Result" && outCtors.length == 0) {
						var tpT:bir.IrTypes.IrTypeParamInfo = {name: "T", ownerId: shiftedTid, constraints: []};
						var tpE:bir.IrTypes.IrTypeParamInfo = {name: "E", ownerId: shiftedTid, constraints: []};
						outTypeParams = [tpT, tpE];
						var retTy = bir.IrTypes.IrType.TEnum("std.Result", [TParam(tpT), TParam(tpE)]);
						var okArg:bir.IrAst.IrVar = {
							id: 1,
							name: "value",
							ty: TParam(tpT),
							isMutable: false,
							isInout: false,
							isCaptured: false,
							floatRole: FRNone,
							useMode: UMRead,
							span: en.span,
							isOptional: false,
							defaultExpr: null,
							ownership: OKOwned,
							nonEscapingMut: false
						};
						var errArg:bir.IrAst.IrVar = {
							id: 2,
							name: "error",
							ty: TParam(tpE),
							isMutable: false,
							isInout: false,
							isCaptured: false,
							floatRole: FRNone,
							useMode: UMRead,
							span: en.span,
							isOptional: false,
							defaultExpr: null,
							ownership: OKOwned,
							nonEscapingMut: false
						};
						outCtors = [
							{name: "Ok", index: 0, args: [okArg], ty: TFn([{name: "value", ty: TParam(tpT), isOptional: false}], retTy), declOrder: 0, span: en.span},
							{name: "Err", index: 1, args: [errArg], ty: TFn([{name: "error", ty: TParam(tpE), isOptional: false}], retTy), declOrder: 1, span: en.span}
						];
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
						typeParams: td.typeParams,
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
						typeParams: ab.typeParams,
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
		return {
			name: m.name,
			fileIdx: m.fileIdx,
			filePath: m.filePath,
			imports: m.imports,
			decls: outDecls,
			dataTables: m.dataTables,
			span: m.span
		};
	}
}
