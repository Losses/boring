package brbr.targets.swift.lower;

import bir.IrAst.IrExpr;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.IrType;
import brbr.ir.IrView;
import brbr.pipeline.EmitPlan;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.swift.ast.SwiftExt;
import brbr.targets.swift.ast.SwiftPrinterDecl;
import brbr.targets.swift.lower.SwiftLowerControlAndDecl.SwiftLowerCtx;
import brbr.targets.swift.passes.SwiftAstPasses;

typedef EmittedFile = {
	path:String,
	content:String
}

/**
 * End-to-end Swift Target AST pipeline connecting `SymbolOwnershipTable`,
 * `EmitPlanBuilder`, `SwiftLowerType`, `SwiftLowerExpr`,
 * `SwiftLowerControlAndDecl`, `SwiftAstPasses`, and
 * `SwiftPrinterDecl.printFile`.
 */
class SwiftAstPipeline {
	public static function lowerProgram(
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan
	):TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var files = new Array<TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var i = 0;
		while (i < view.program.modules.length) {
			files.push(lowerModule(view.program.modules[i], view, ownership, plan));
			i = i + 1;
		}
		return {
			target: TTSwift,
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
	):TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var ctx = buildCtx(view, ownership);
		return SwiftLowerControlAndDecl.lowerModuleWithPlan(mod, plan, ctx);
	}

	public static function optimizeProgram(
		prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return SwiftAstPasses.run(prog);
	}

	public static function optimizeFile(
		file:TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return SwiftAstPasses.runFile(file);
	}

	public static function emitModuleToString(
		mod:IrModule,
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan
	):String {
		var lowered = lowerModule(mod, view, ownership, plan);
		var optimized = optimizeFile(lowered);
		return SwiftPrinterDecl.printFile(optimized);
	}

	public static function emitModule(
		mod:IrModule,
		view:IrView,
		?ownership:SymbolOwnershipTable
	):String {
		var resolvedOwnership = ownership != null ? ownership : SymbolOwnershipTable.buildFromIrView(view, TTSwift);
		var planBuilder = new EmitPlanBuilder(TTSwift, ".", null, false);
		planBuilder.addModule(mod.name, false, moduleRelPath(mod.name));
		var plan = planBuilder.build();
		return emitModuleToString(mod, view, resolvedOwnership, plan);
	}

	public static function emitProgram(
		prog:IrProgram,
		?view:IrView
	):Array<EmittedFile> {
		var resolvedView = view != null ? view : new IrView(prog);
		var ownership = SymbolOwnershipTable.buildFromIrView(resolvedView, TTSwift);
		var planBuilder = new EmitPlanBuilder(TTSwift, ".", null, false);
		var i = 0;
		while (i < prog.modules.length) {
			var mod = prog.modules[i];
			planBuilder.addModule(mod.name, false, moduleRelPath(mod.name));
			i = i + 1;
		}
		var plan = planBuilder.build();
		var lowered = lowerProgram(resolvedView, ownership, plan);
		var optimized = optimizeProgram(lowered);
		var out = new Array<EmittedFile>();
		var fi = 0;
		while (fi < optimized.files.length) {
			var f = optimized.files[fi];
			out.push({
				path: f.outputPath,
				content: SwiftPrinterDecl.printFile(f)
			});
			fi = fi + 1;
		}
		return out;
	}

	public static function buildCtx(
		view:IrView,
		ownership:SymbolOwnershipTable
	):SwiftLowerCtx {
		var typeLowerer = new SwiftLowerType(view, ownership);
		var lowerTypeNullable:Null<IrType>->TType<SwiftTyExt> = function(t:Null<IrType>):TType<SwiftTyExt> {
			return typeLowerer.lowerType(t);
		};
		var lowerTypeNonNull:IrType->TType<SwiftTyExt> = function(t:IrType):TType<SwiftTyExt> {
			return typeLowerer.lowerType(t);
		};

		var recursiveNames = collectProgramRecursiveEnums(view);
		var isRecursiveEnumFn:String->Bool = function(fullName:String):Bool {
			var idx = 0;
			while (idx < recursiveNames.length) {
				if (recursiveNames[idx] == fullName) {
					return true;
				}
				idx = idx + 1;
			}
			return false;
		};

		var lowerExprFn:IrExpr->TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = null;
		var ctx:SwiftLowerCtx = {
			lowerType: lowerTypeNonNull,
			lowerExpr: function(e:IrExpr):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
				return lowerExprFn(e);
			},
			ownership: ownership,
			isRecursiveEnum: isRecursiveEnumFn
		};

		lowerExprFn = function(e:IrExpr):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
			return switch (e.kind) {
				case EFunction(func):
					SwiftLowerControlAndDecl.lowerFunctionExpr(func, e.ty, e.span, ctx);
				case EBlock(stmts):
					CoreAst.mkExpr(
						EBlockExpr(SwiftLowerControlAndDecl.lowerBlock(stmts, ctx), null),
						lowerTypeNonNull(e.ty),
						e.span
					);
				case EVar(_, _) | EWhile(_, _, _) | ERangeFor(_, _, _, _) | ESwitch(_, _, _, _) | ETry(_, _) | EReturn(_) | EBreak | EContinue | EThrow(_):
					CoreAst.mkExpr(
						EBlockExpr([SwiftLowerControlAndDecl.lowerStmt(e, ctx)], null),
						lowerTypeNonNull(e.ty),
						e.span
					);
				case EMeta(_, inner):
					lowerExprFn(inner);
				case _:
					SwiftLowerExpr.lower(e, lowerExprFn, lowerTypeNullable, ownership);
			};
		};

		return ctx;
	}

	static function moduleRelPath(moduleName:String):String {
		var parts = moduleName.split(".");
		return parts.join("/") + ".swift";
	}

	static function collectProgramRecursiveEnums(view:IrView):Array<String> {
		var out = new Array<String>();
		var mi = 0;
		while (mi < view.program.modules.length) {
			var mod = view.program.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDEnum(en):
						if (isEnumSelfRecursive(en.fullName, en.ctors)) {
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

	static function isEnumSelfRecursive(enumFullName:String, ctors:Array<bir.IrAst.IrEnumCtor>):Bool {
		var ci = 0;
		while (ci < ctors.length) {
			var ai = 0;
			while (ai < ctors[ci].args.length) {
				if (typeMentionsEnum(ctors[ci].args[ai].ty, enumFullName)) {
					return true;
				}
				ai = ai + 1;
			}
			ci = ci + 1;
		}
		return false;
	}

	static function typeMentionsEnum(ty:Null<IrType>, enumFullName:String):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TEnum(fullName, params):
				if (fullName == enumFullName) {
					return true;
				}
				var i = 0;
				while (i < params.length) {
					if (typeMentionsEnum(params[i], enumFullName)) {
						return true;
					}
					i = i + 1;
				}
				false;
			case TNull(inner):
				typeMentionsEnum(inner, enumFullName);
			case TClass(_, params) | TInterface(_, params) | TTypedef(_, _, params, _):
				var i = 0;
				while (i < params.length) {
					if (typeMentionsEnum(params[i], enumFullName)) {
						return true;
					}
					i = i + 1;
				}
				false;
			case TAbstract(_, params, underlying):
				if (typeMentionsEnum(underlying, enumFullName)) {
					return true;
				}
				var i = 0;
				while (i < params.length) {
					if (typeMentionsEnum(params[i], enumFullName)) {
						return true;
					}
					i = i + 1;
				}
				false;
			case TTypeRef(target):
				typeMentionsEnum(target, enumFullName);
			case _:
				false;
		};
	}
}
