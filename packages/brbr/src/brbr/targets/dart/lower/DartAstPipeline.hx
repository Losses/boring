package brbr.targets.dart.lower;

import bir.IrAst.IrExpr;
import bir.IrModule;
import bir.IrTypes.IrType;
import brbr.ir.IrView;
import brbr.pipeline.EmitPlan;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.dart.ast.DartExt;
import brbr.targets.dart.ast.DartPrinterDecl;
import brbr.targets.dart.lower.DartLowerControlAndDecl.DartLowerCtx;
import brbr.targets.dart.lower.DartLowerExpr.DartLowerExprCallbacks;
import brbr.targets.dart.passes.DartAstPasses;

/**
 * End-to-end Dart Target AST pipeline connecting `DartLowerType`,
 * `DartLowerExpr`, `DartLowerControlAndDecl`, `DartAstPasses`, and
 * `DartPrinterDecl.printFile`.
 */
class DartAstPipeline {
	public static function lowerProgram(
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan
	):TProgram<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt> {
		var files = new Array<TFile<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>>();
		var i = 0;
		while (i < view.program.modules.length) {
			files.push(lowerModule(view.program.modules[i], view, ownership, plan));
			i = i + 1;
		}
		return {
			target: TTDart,
			files: files,
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: [],
			externBindings: []
		};
	}

	public static function lowerModule(
		mod:IrModule,
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan
	):TFile<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt> {
		var prevBeepMode = DartLowerType.activeBeepFloatRoleMode;
		DartLowerType.activeBeepFloatRoleMode = isBeepModule(mod, view != null ? view.program : null);
		var ctx = buildCtx(view, ownership);
		var file = DartLowerControlAndDecl.lowerModuleWithPlan(mod, plan, ctx);
		DartLowerType.activeBeepFloatRoleMode = prevBeepMode;
		return file;
	}

	static function hasBeepMeta(meta:Null<Array<bir.IrAst.IrMetaEntry>>):Bool {
		if (meta == null) return false;
		for (m in meta) {
			if (m.name == "beep" || m.name == ":beep" || m.name == "beep_module" || m.name == ":beep_module" || m.name == "host" || m.name == ":host") {
				return true;
			}
		}
		return false;
	}

	public static function isBeepModule(mod:IrModule, ?prog:bir.IrModule.IrProgram):Bool {
		if (mod == null) {
			return false;
		}
		if (mod.filePath != null && StringTools.endsWith(mod.filePath.toLowerCase(), ".beep")) {
			return true;
		}
		if (mod.name == "__beep_builtins__") {
			return true;
		}
		if (mod.decls != null) {
			for (d in mod.decls) {
				var matched = switch (d) {
					case IDClass(cls): hasBeepMeta(cls.meta);
					case IDInterface(iface): hasBeepMeta(iface.meta);
					case IDEnum(en): hasBeepMeta(en.meta);
					case IDAbstract(abs): hasBeepMeta(abs.meta);
					case IDTypedef(td): hasBeepMeta(td.meta);
				};
				if (matched) {
					return true;
				}
			}
		}
		if (mod.filePath != null && StringTools.endsWith(mod.filePath.toLowerCase(), ".hx")) {
			return false;
		}
		if (prog != null && (prog.resultEscape == bir.IrTypes.ResultEscapeKind.REValueResult || prog.ownership != null)) {
			return true;
		}
		return false;
	}

	public static function programHasBeepModules(prog:Null<bir.IrModule.IrProgram>):Bool {
		if (prog == null || prog.modules == null) return false;
		for (m in prog.modules) {
			if (isBeepModule(m, prog)) {
				return true;
			}
		}
		return false;
	}

	public static function programHasNonBeepModules(prog:Null<bir.IrModule.IrProgram>):Bool {
		if (prog == null || prog.modules == null) return false;
		for (m in prog.modules) {
			if (!isBeepModule(m, prog)) {
				return true;
			}
		}
		return false;
	}

	public static function optimizeProgram(
		prog:TProgram<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>
	):TProgram<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt> {
		return DartAstPasses.run(prog);
	}

	public static function prepareStructFieldTypes(
		files:Array<TFile<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>>
	):Void {
		DartAstPasses.collectStructFieldTypesFromFiles(files);
	}

	public static function optimizeFile(
		file:TFile<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>
	):TFile<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt> {
		return DartAstPasses.runFile(file);
	}

	public static function emitModuleToString(
		mod:IrModule,
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan
	):String {
		var lowered = lowerModule(mod, view, ownership, plan);
		var optimized = optimizeFile(lowered);
		return DartPrinterDecl.printFile(optimized);
	}

	public static function buildCtx(
		view:IrView,
		ownership:SymbolOwnershipTable
	):DartLowerCtx {
		var typeLowerer = new DartLowerType(view, ownership);
		var lowerTypeNullable:Null<IrType>->TType<DartTyExt> = function(t:Null<IrType>):TType<DartTyExt> {
			return typeLowerer.lowerType(t);
		};
		var lowerTypeNonNull:IrType->TType<DartTyExt> = function(t:IrType):TType<DartTyExt> {
			return typeLowerer.lowerType(t);
		};

		var sealedNames = collectProgramSealedEnums(view);
		var isSealedEnumFn:String->Bool = function(fullName:String):Bool {
			var idx = 0;
			while (idx < sealedNames.length) {
				if (sealedNames[idx] == fullName) {
					return true;
				}
				idx = idx + 1;
			}
			return false;
		};
		var enumCtors = collectProgramEnumCtors(view);
		var lookupEnumCtorFn:String->Int->Null<{name:String, fields:Array<String>}> = function(fullName:String, ctorIndex:Int) {
			var ei = 0;
			while (ei < enumCtors.length) {
				var entry = enumCtors[ei];
				if (entry.fullName == fullName && entry.index == ctorIndex) {
					return {name: entry.ctorName, fields: entry.fields};
				}
				ei = ei + 1;
			}
			return null;
		};

		var lowerExprFn:IrExpr->TExpr<DartStmtExt, DartExprExt, DartTyExt> = null;
		var ctx:DartLowerCtx = {
			lowerType: lowerTypeNonNull,
			lowerExpr: function(e:IrExpr):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
				return lowerExprFn(e);
			},
			ownership: ownership,
			isSealedEnum: isSealedEnumFn,
			lookupEnumCtor: lookupEnumCtorFn,
			view: view
		};
		var exprCb:DartLowerExprCallbacks = {
			lowerExpr: function(e:IrExpr):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
				return lowerExprFn(e);
			},
			lowerType: lowerTypeNullable,
			ownership: ownership,
			isSealedEnum: isSealedEnumFn,
			view: view
		};

		lowerExprFn = function(e:IrExpr):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
			return switch (e.kind) {
				case EFunction(func):
					DartLowerControlAndDecl.lowerFunctionExpr(func, e.ty, e.span, ctx);
				case EBlock(stmts):
					var dTy = lowerTypeNonNull(e.ty);
					var isVoid = switch (dTy) {
						case TTyScalar(TSVoid): true;
						case _: false;
					};
					var loweredStmts = DartLowerControlAndDecl.lowerBlock(stmts, ctx);
					var tailExpr:Null<TExpr<DartStmtExt, DartExprExt, DartTyExt>> = null;
					if (loweredStmts.length > 0) {
						switch (loweredStmts[loweredStmts.length - 1]) {
							case SExpr(lastExpr, _):
								tailExpr = lastExpr;
								loweredStmts.pop();
							case SBlock(innerStmts, sp) if (!isVoid && innerStmts.length > 0):
								var inner = innerStmts.copy();
								switch (inner[inner.length - 1]) {
									case SExpr(innerLast, _):
										inner.pop();
										tailExpr = CoreAst.mkExpr(EBlockExpr(inner, innerLast), dTy, sp);
										loweredStmts.pop();
									case SIf(_, _, _, _):
										var r = returnifyTailStmt(inner[inner.length - 1]);
										if (r.changed) {
											inner[inner.length - 1] = r.stmt;
											loweredStmts[loweredStmts.length - 1] = SBlock(inner, sp);
										}
									case SBlock(_, _):
										var r = returnifyTailStmt(inner[inner.length - 1]);
										if (r.changed) {
											inner[inner.length - 1] = r.stmt;
											loweredStmts[loweredStmts.length - 1] = SBlock(inner, sp);
										}
									case SExt(DSSwitchPattern(_, _, _)):
										var r = returnifySwitchPatternStmt(inner[inner.length - 1]);
										if (r.changed) {
											inner[inner.length - 1] = r.stmt;
											loweredStmts[loweredStmts.length - 1] = SBlock(inner, sp);
										}
									case _:
								}
							case SIf(_, _, _, _) if (!isVoid):
								var r = returnifyTailStmt(loweredStmts[loweredStmts.length - 1]);
								if (r.changed) {
									loweredStmts[loweredStmts.length - 1] = r.stmt;
								}
							case SExt(DSSwitchPattern(_, _, _)) if (!isVoid):
								var r = returnifySwitchPatternStmt(loweredStmts[loweredStmts.length - 1]);
								if (r.changed) {
									loweredStmts[loweredStmts.length - 1] = r.stmt;
								}
							case _:
						}
					}
					CoreAst.mkExpr(
						EBlockExpr(loweredStmts, tailExpr),
						dTy,
						e.span
					);
				case ESwitch(swSubj, swCases, swDef, _):
					var swStmt = DartLowerControlAndDecl.lowerSwitchImpl(swSubj, swCases, swDef, e.span, ctx, true);
					swStmt = rewriteSwitchExprStmt(swStmt);
					CoreAst.mkExpr(
						EBlockExpr([swStmt], null),
						lowerTypeNonNull(e.ty),
						e.span
					);
				case EVar(_, _) | EWhile(_, _, _) | ERangeFor(_, _, _, _) | ETry(_, _) | EReturn(_) | EBreak | EContinue | EThrow(_):
					CoreAst.mkExpr(
						EBlockExpr([DartLowerControlAndDecl.lowerStmt(e, ctx)], null),
						lowerTypeNonNull(e.ty),
						e.span
					);
				case EMeta(meta, inner):
					if (DartLowerExpr.isVmMoveMeta(meta.name)) {
						lowerExprFn(inner);
					} else if (DartLowerExpr.isVmOnlyMeta(meta.name)) {
						CoreAst.mkExpr(EBlockExpr([], null), CoreAst.voidType(), e.span);
					} else {
						lowerExprFn(inner);
					}
				case _:
					DartLowerExpr.lowerExpr(e, exprCb);
			};
		};

		return ctx;
	}

	static function rewriteSwitchExprStmt(
		swStmt:TStmt<DartStmtExt, DartExprExt, DartTyExt>
	):TStmt<DartStmtExt, DartExprExt, DartTyExt> {
		return switch (swStmt) {
			case SExt(DSSwitchPattern(swSubj, swArms, swDef)):
				var newArms = [];
				var changed = false;
				for (arm in swArms) {
					var ab = arm.body.copy();
					var isErrArm = switch (arm.pattern) {
						case DPObject(_, "BoringErr", _): true;
						case _: false;
					};
					if (isErrArm) {
						for (bi in 0...ab.length) {
							switch (ab[bi]) {
								case SReturn(val, rsp) if (val != null):
									var isResRet = switch (val.ty) {
										case TTyResult(_, _): true;
										case TTyNamed(_, local, args) if ((local == "BoringResult" || local == "Result" || local == "runtime.BoringResult") && args.length == 2): true;
										case _: false;
									};
									switch (val.kind) {
										case ECall(TCTStaticMethod("runtime", "BoringErr"), rargs) if (rargs.length > 0):
											ab[bi] = SThrow(
												CoreAst.mkExpr(
													ECall(TCTStaticMethod("runtime", "BoringThrownErr"), [
														rargs[0],
														CoreAst.mkExpr(ELit(TLString("")), CoreAst.stringType(), rsp)
													]),
													CoreAst.voidType(),
													rsp
												),
												rsp
											);
											changed = true;
										case _ if (isResRet):
											var errPayload = CoreAst.mkExpr(EField(val, "err0"), val.ty, rsp);
											ab[bi] = SThrow(
												CoreAst.mkExpr(
													ECall(TCTStaticMethod("runtime", "BoringThrownErr"), [
														errPayload,
														CoreAst.mkExpr(ELit(TLString("")), CoreAst.stringType(), rsp)
													]),
													CoreAst.voidType(),
													rsp
												),
												rsp
											);
											changed = true;
										case _:
									}
								case _:
							}
						}
					}
					newArms.push({pattern: arm.pattern, guard: arm.guard, body: ab});
				}
				changed ? SExt(DSSwitchPattern(swSubj, newArms, swDef)) : swStmt;
			case _:
				swStmt;
		};
	}

	static function returnifySwitchPatternStmt(
		swStmt:TStmt<DartStmtExt, DartExprExt, DartTyExt>
	):{stmt:TStmt<DartStmtExt, DartExprExt, DartTyExt>, changed:Bool} {
		return switch (swStmt) {
			case SExt(DSSwitchPattern(swSubj, swArms, swDef)):
				function returnifySwBranch(branch:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>):Bool {
					if (branch.length == 0) return false;
					var idx = branch.length - 1;
					return switch (branch[idx]) {
						case SExpr(bLast, bSp):
							branch[idx] = SReturn(bLast, bSp);
							true;
						case SIf(iCond, iTb, iEb, iSp):
							var cTb = iTb.copy();
							var cEb = iEb != null ? iEb.copy() : null;
							var ch1 = returnifySwBranch(cTb);
							var ch2 = cEb != null ? returnifySwBranch(cEb) : false;
							if (ch1 || ch2) {
								branch[idx] = SIf(iCond, cTb, cEb, iSp);
								true;
							} else {
								false;
							}
						case SBlock(inner, bSp):
							var ci = inner.copy();
							if (returnifySwBranch(ci)) {
								branch[idx] = SBlock(ci, bSp);
								true;
							} else {
								false;
							}
						case _:
							false;
					};
				}
				function rewriteErrRetToThrow(branch:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>):Bool {
					if (branch.length == 0) return false;
					var changed = false;
					for (bi in 0...branch.length) {
						switch (branch[bi]) {
							case SReturn(val, rsp) if (val != null):
								switch (val.kind) {
									case ECall(TCTStaticMethod("runtime", "BoringErr"), rargs) if (rargs.length > 0):
										var thrown = CoreAst.mkExpr(
											ECall(TCTStaticMethod("runtime", "BoringThrownErr"), [
												rargs[0],
												CoreAst.mkExpr(ELit(TLString("")), CoreAst.stringType(), rsp)
											]),
											CoreAst.voidType(),
											rsp
										);
										branch[bi] = SThrow(thrown, rsp);
										changed = true;
									case _:
										var isResRet = switch (val.ty) {
											case TTyResult(_, _): true;
											case TTyNamed(_, local, args) if ((local == "BoringResult" || local == "Result" || local == "runtime.BoringResult") && args.length == 2): true;
											case _: false;
										};
										if (isResRet) {
											var errPayload = CoreAst.mkExpr(EField(val, "err0"), val.ty, rsp);
											var thrown = CoreAst.mkExpr(
												ECall(TCTStaticMethod("runtime", "BoringThrownErr"), [
													errPayload,
													CoreAst.mkExpr(ELit(TLString("")), CoreAst.stringType(), rsp)
												]),
												CoreAst.voidType(),
												rsp
											);
											branch[bi] = SThrow(thrown, rsp);
											changed = true;
										}
								}
							case SBlock(inner, bSp):
								var ci = inner.copy();
								if (rewriteErrRetToThrow(ci)) {
									branch[bi] = SBlock(ci, bSp);
									changed = true;
								}
							case SIf(iCond, iTb, iEb, iSp):
								var cTb = iTb.copy();
								var cEb = iEb != null ? iEb.copy() : null;
								var ch1 = rewriteErrRetToThrow(cTb);
								var ch2 = cEb != null ? rewriteErrRetToThrow(cEb) : false;
								if (ch1 || ch2) {
									branch[bi] = SIf(iCond, cTb, cEb, iSp);
									changed = true;
								}
							case _:
						}
					}
					return changed;
				}
				var newArms = [];
				var changedSw = false;
				for (arm in swArms) {
					var ab = arm.body.copy();
					var isErrArm = switch (arm.pattern) {
						case DPObject(_, "BoringErr", _): true;
						case _: false;
					};
					if (isErrArm && rewriteErrRetToThrow(ab)) {
						changedSw = true;
					}
					if (returnifySwBranch(ab)) {
						changedSw = true;
					}
					newArms.push({pattern: arm.pattern, guard: arm.guard, body: ab});
				}
				var newDef = swDef != null ? swDef.copy() : null;
				if (newDef != null && returnifySwBranch(newDef)) {
					changedSw = true;
				}
				changedSw ? {stmt: SExt(DSSwitchPattern(swSubj, newArms, newDef)), changed: true} : {stmt: swStmt, changed: false};
			case _:
				{stmt: swStmt, changed: false};
		};
	}

	static function collectProgramSealedEnums(view:IrView):Array<String> {
		var out = new Array<String>();
		var mi = 0;
		while (mi < view.program.modules.length) {
			var mod = view.program.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDEnum(en):
						var hasPayload = false;
						var ci = 0;
						while (ci < en.ctors.length) {
							if (en.ctors[ci].args.length > 0) {
								hasPayload = true;
							}
							ci = ci + 1;
						}
						if (hasPayload) {
							out.push(en.fullName);
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		return out;
	}

	static function collectProgramEnumCtors(view:IrView):Array<{fullName:String, index:Int, ctorName:String, fields:Array<String>}> {
		var out = new Array<{fullName:String, index:Int, ctorName:String, fields:Array<String>}>();
		var mi = 0;
		while (mi < view.program.modules.length) {
			var mod = view.program.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDEnum(en):
						var ci = 0;
						while (ci < en.ctors.length) {
							var ctor = en.ctors[ci];
							var fieldNames = new Array<String>();
							var ai = 0;
							while (ai < ctor.args.length) {
								fieldNames.push(ctor.args[ai].name);
								ai = ai + 1;
							}
							out.push({
								fullName: en.fullName,
								index: ctor.index,
								ctorName: ctor.name,
								fields: fieldNames
							});
							ci = ci + 1;
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		return out;
	}

	static function returnifyTailStmt(
		stmt:TStmt<DartStmtExt, DartExprExt, DartTyExt>
	):{stmt:TStmt<DartStmtExt, DartExprExt, DartTyExt>, changed:Bool} {
		return switch (stmt) {
			case SExpr(lastExpr, sp):
				{stmt: SReturn(lastExpr, sp), changed: true};
			case SBlock(innerStmts, sp) if (innerStmts.length > 0):
				var inner = innerStmts.copy();
				var r = returnifyTailStmt(inner[inner.length - 1]);
				if (r.changed) {
					inner[inner.length - 1] = r.stmt;
					{stmt: SBlock(inner, sp), changed: true};
				} else {
					{stmt: stmt, changed: false};
				}
			case SIf(cond, tb, eb, sp):
				var newTb = tb.copy();
				var newEb = eb != null ? eb.copy() : null;
				var changed = false;
				if (newTb.length > 0) {
					var rt = returnifyTailStmt(newTb[newTb.length - 1]);
					if (rt.changed) {
						newTb[newTb.length - 1] = rt.stmt;
						changed = true;
					}
				}
				if (newEb != null && newEb.length > 0) {
					var re = returnifyTailStmt(newEb[newEb.length - 1]);
					if (re.changed) {
						newEb[newEb.length - 1] = re.stmt;
						changed = true;
					}
				}
				if (changed) {
					{stmt: SIf(cond, newTb, newEb, sp), changed: true};
				} else {
					{stmt: stmt, changed: false};
				}
			case SExt(DSSwitchPattern(subj, arms, def)):
				var changed = false;
				var newArms = [];
				for (arm in arms) {
					var ab = arm.body.copy();
					if (ab.length > 0) {
						var ra = returnifyTailStmt(ab[ab.length - 1]);
						if (ra.changed) {
							ab[ab.length - 1] = ra.stmt;
							changed = true;
						}
					}
					newArms.push({pattern: arm.pattern, guard: arm.guard, body: ab});
				}
				var newDef = def != null ? def.copy() : null;
				if (newDef != null && newDef.length > 0) {
					var rd = returnifyTailStmt(newDef[newDef.length - 1]);
					if (rd.changed) {
						newDef[newDef.length - 1] = rd.stmt;
						changed = true;
					}
				}
				if (changed) {
					{stmt: SExt(DSSwitchPattern(subj, newArms, newDef)), changed: true};
				} else {
					{stmt: stmt, changed: false};
				}
			case SSwitch(subj, arms, def, sp):
				var changed = false;
				var newArms = [];
				for (arm in arms) {
					var ab = arm.body.copy();
					if (ab.length > 0) {
						var ra = returnifyTailStmt(ab[ab.length - 1]);
						if (ra.changed) {
							ab[ab.length - 1] = ra.stmt;
							changed = true;
						}
					}
					newArms.push({pattern: arm.pattern, guard: arm.guard, body: ab});
				}
				var newDef = def != null ? def.copy() : null;
				if (newDef != null && newDef.length > 0) {
					var rd = returnifyTailStmt(newDef[newDef.length - 1]);
					if (rd.changed) {
						newDef[newDef.length - 1] = rd.stmt;
						changed = true;
					}
				}
				if (changed) {
					{stmt: SSwitch(subj, newArms, newDef, sp), changed: true};
				} else {
					{stmt: stmt, changed: false};
				}
			case _:
				{stmt: stmt, changed: false};
		};
	}
}
