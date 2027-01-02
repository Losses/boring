package brbr.targets.ts.lower;

import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrCatch;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrClassKind;
import bir.IrAst.IrConst;
import bir.IrAst.IrEnumCtor;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrFunc;
import bir.IrAst.IrMetaEntry;
import bir.IrAst.IrSpan;
import bir.IrAst.IrSwitchCase;
import bir.IrAst.IrTypeDecl;
import bir.IrAst.IrTypedefDecl;
import bir.IrAst.IrVar;
import bir.IrModule;
import brbr.ir.IrView;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeParamInfo;
import bir.IrTypes.IrTypeUtil;
import brbr.passes.TestLoweringPass;
import brbr.pipeline.EmitPlan;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.passes.DefaultArgPass;
import brbr.passes.DefaultArgPass.DefaultArgValue;
import brbr.targets.ts.ast.TsExt.TsDeclExt;
import brbr.targets.ts.ast.TsExt.TsExprExt;
import brbr.targets.ts.ast.TsExt.TsStmtExt;
import brbr.targets.ts.ast.TsExt.TsTyExt;
import brbr.targets.ts.ast.TsPrinterDecl;

/**
 * Decoupled callback bundle for lowering BIR control flow and declarations
 * into the TypeScript two-layer Target AST without circular imports on
 * TsLowerType or TsLowerExpr.
 */
typedef TsLowerCtx = {
	lowerType:IrType->TType<TsTyExt>,
	lowerExpr:IrExpr->TExpr<TsStmtExt, TsExprExt, TsTyExt>,
	lowerBlockStmts:IrExpr->Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
	ownership:SymbolOwnershipTable,
	view:IrView
}

typedef TsNameRename = {
	oldName:String,
	newName:String
}

/**
 * Lowers structured BIR control-flow nodes and module declarations into the
 * TypeScript two-layer Target AST (`TFile`, `TDecl`, `TStmt`, `ELambda`).
 */
class TsLowerControlAndDecl {
	public static function lowerModule(
		mod:IrModule,
		outputPath:String,
		isTest:Bool,
		ctx:TsLowerCtx
	):TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		var prevBeepF32 = TsLowerExpr.setBeepFloatRoleMode(mod.filePath != null && StringTools.endsWith(mod.filePath, ".beep"));
		var decls:Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> = [];
		var tIdx = 0;
		while (tIdx < mod.dataTables.length) {
			var dt = mod.dataTables[tIdx];
			var tableDecl = lowerDataTable(dt);
			if (tableDecl != null) {
				decls.push(tableDecl);
			}
			tIdx = tIdx + 1;
		}
		var i = 0;
		while (i < mod.decls.length) {
			var lowered = lowerTypeDecl(mod.decls[i], ctx);
			var j = 0;
			while (j < lowered.length) {
				decls.push(lowered[j]);
				j = j + 1;
			}
			i = i + 1;
		}
		TsLowerExpr.setBeepFloatRoleMode(prevBeepF32);
		return {
			moduleName: mod.name,
			outputPath: outputPath,
			isTest: isTest,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: decls
		};
	}

	static function escapeTsStringLiteral(value:String):String {
		var buf = new StringBuf();
		var i = 0;
		while (i < value.length) {
			var code = value.charCodeAt(i);
			if (code == 92) {
				buf.add("\\\\");
			} else if (code == 34) {
				buf.add('\\"');
			} else if (code == 10) {
				buf.add("\\n");
			} else if (code == 13) {
				buf.add("\\r");
			} else if (code == 9) {
				buf.add("\\t");
			} else if (code != null && (code < 0x20 || code == 0x2028 || code == 0x2029)) {
				buf.add("\\u" + StringTools.hex(code, 4).toLowerCase());
			} else if (code != null) {
				buf.addChar(code);
			}
			i = i + 1;
		}
		return buf.toString();
	}

	static function lowerDataTable(dt:bir.IrModule.IrDataTable):Null<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> {
		return switch (dt.kind) {
			case DKInts:
				var parts:Array<String> = [];
				var i = 0;
				while (i < dt.intValues.length) {
					var v = dt.intValues[i];
					if (v >= 16) {
						parts.push("0x" + StringTools.hex(v).toLowerCase());
					} else {
						parts.push(Std.string(v));
					}
					i = i + 1;
				}
				var src = "const " + dt.name + " = new Int32Array([" + parts.join(", ") + "]);";
				DExt(TDRuntimeHelperDecl("dataTable:" + dt.name, src));
			case DKStrings:
				var parts:Array<String> = [];
				var i = 0;
				while (i < dt.stringValues.length) {
					parts.push('"' + escapeTsStringLiteral(dt.stringValues[i]) + '"');
					i = i + 1;
				}
				var src = "const " + dt.name + ": readonly string[] = [" + parts.join(", ") + "];";
				DExt(TDRuntimeHelperDecl("dataTable:" + dt.name, src));
			case DKFloats:
				var parts:Array<String> = [];
				var i = 0;
				while (i < dt.floatValues.length) {
					parts.push(dt.floatValues[i]);
					i = i + 1;
				}
				var src = "const " + dt.name + " = new Float64Array([" + parts.join(", ") + "]);";
				DExt(TDRuntimeHelperDecl("dataTable:" + dt.name, src));
			case DKBytes:
				var parts:Array<String> = [];
				var i = 0;
				while (i < dt.byteValues.length) {
					var v = dt.byteValues[i];
					if (v >= 16) {
						parts.push("0x" + StringTools.hex(v).toLowerCase());
					} else {
						parts.push(Std.string(v));
					}
					i = i + 1;
				}
				var src = "const " + dt.name + " = new Uint8Array([" + parts.join(", ") + "]);";
				DExt(TDRuntimeHelperDecl("dataTable:" + dt.name, src));
		};
	}

	public static function lowerModuleWithPlan(
		mod:IrModule,
		plan:EmitPlan,
		ctx:TsLowerCtx
	):TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		var route = EmitPlanBuilder.routeFor(plan, mod.name);
		var outPath = route != null ? route.outputRelPath : mod.name + ".ts";
		var isTest = route != null ? route.isTest : false;
		return lowerModule(mod, outPath, isTest, ctx);
	}

	public static function lowerTypeDecl(
		decl:IrTypeDecl,
		ctx:TsLowerCtx
	):Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> {
		return switch (decl) {
			case IDClass(cls):
				lowerClass(cls, ctx);
			case IDInterface(iface):
				lowerInterface(iface, ctx);
			case IDEnum(en):
				lowerEnum(en, ctx);
			case IDTypedef(def):
				lowerTypedef(def, ctx);
			case IDAbstract(abs):
				lowerAbstract(abs, ctx);
		};
	}

	public static function lowerClass(
		cls:IrClassDecl,
		ctx:TsLowerCtx
	):Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> {
		if (IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN)) {
			return [];
		}
		if (hasMeta(cls.meta, ":test")) {
			return [lowerTestSuite(cls, ctx)];
		}
		if (cls.classKind == CKTopLevel) {
			return lowerTopLevelClass(cls, ctx);
		}

		var fields:Array<TField<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var methods:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var fi = 0;
		while (fi < cls.fields.length) {
			var f = cls.fields[fi];
			if (!f.isExtern) {
				switch (f.kind) {
					case IFKVar(_, _):
						fields.push(lowerField(f, false, ctx));
					case IFKMethod(func):
						methods.push(lowerFunc(f.name, func, fieldVisibility(f), false, f.isOverride, ctx, cls.typeParams));
						registerFieldMetaDefaults(cls.fullName, f.name, f.meta, func.args.length);
				}
			}
			fi = fi + 1;
		}

		var isFieldsHelper = StringTools.endsWith(cls.name, "_Fields_");
		var statics:Array<TField<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var staticMethods:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var si = 0;
		while (si < cls.statics.length) {
			var sf = cls.statics[si];
			if (!sf.isExtern) {
				switch (sf.kind) {
					case IFKVar(_, _):
						statics.push(lowerField(sf, true, ctx));
					case IFKMethod(func):
						var vis = isFieldsHelper ? TVPublic : fieldVisibility(sf);
						staticMethods.push(lowerFunc(sf.name, func, vis, true, false, ctx));
						registerFieldMetaDefaults(cls.fullName, sf.name, sf.meta, func.args.length);
				}
			}
			si = si + 1;
		}

		var loweredCtor:Null<TFunc<TsStmtExt, TsExprExt, TsTyExt>> = null;
		if (cls.ctor != null && !cls.ctor.isExtern) {
			switch (cls.ctor.kind) {
				case IFKMethod(ctorFunc):
					loweredCtor = lowerFunc("constructor", ctorFunc, TVPublic, false, false, ctx);
					registerFieldMetaDefaults(cls.fullName, "new", cls.ctor.meta, ctorFunc.args.length);
				case IFKVar(_, _):
			}
		}

		var superType:Null<TType<TsTyExt>> = cls.superClass != null ? ctx.lowerType(cls.superClass) : null;
		var interfaces:Array<TType<TsTyExt>> = [];
		var ii = 0;
		while (ii < cls.interfaces.length) {
			interfaces.push(ctx.lowerType(cls.interfaces[ii]));
			ii = ii + 1;
		}

		var structDecl:TStructDecl<TsStmtExt, TsExprExt, TsTyExt> = {
			fullName: cls.fullName,
			name: cls.name,
			visibility: declVisibility(cls.metaFlags),
			isValueType: IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.VALUE_TYPE),
			isDataClass: IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS),
			isFinal: IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.FINAL),
			typeParams: lowerTypeParams(cls.typeParams, ctx),
			superType: superType,
			interfaces: interfaces,
			ctor: loweredCtor,
			fields: fields,
			methods: methods,
			statics: statics,
			staticMethods: staticMethods,
			span: cls.span
		};
		var out:Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> = [
			DExt(TDExportModifier(false, DClass(structDecl)))
		];
		if (structDecl.isDataClass && isDataClassComparable(cls, ctx.view)) {
			var cmpDecl = buildDataClassComparator(cls.name, cls.fields, ctx.view, cls.typeParams.length);
			if (cmpDecl != null) {
				out.push(cmpDecl);
			}
		}
		return out;
	}

	static function isDataClassComparable(cls:IrClassDecl, view:IrView):Bool {
		var i = 0;
		while (i < cls.fields.length) {
			var f = cls.fields[i];
			if (!f.isExtern && !f.isStatic) {
				switch (f.kind) {
					case IFKVar(_, _):
						if (!isIrTypeComparable(f.ty, view, [cls.fullName])) {
							return false;
						}
					case IFKMethod(_):
				}
			}
			i = i + 1;
		}
		return true;
	}

	static function isIrTypeComparable(ty:IrType, view:IrView, visited:Array<String>):Bool {
		return switch (ty) {
			case TInt(_) | TFloat(_) | TBool | TString:
				true;
			case TNull(inner):
				isIrTypeComparable(inner, view, visited);
			case TTypedef(_, _, _, target):
				isIrTypeComparable(target, view, visited);
			case TAbstract(fn, params, underlying):
				if (fn == "String" || fn == "Int" || fn == "Float" || fn == "Bool" || fn == "UInt") {
					true;
				} else if ((fn == "haxe.ds.ReadOnlyArray" || fn == "std.ReadOnlyArray" || fn == "ReadOnlyArray" || fn == "std.ReadOnlySlice" || fn == "ReadOnlySlice") && params.length == 1) {
					isIrTypeComparable(params[0], view, visited);
				} else if (fn == "std.ReadOnlyInt32View" || fn == "ReadOnlyInt32View") {
					true;
				} else {
					isIrTypeComparable(underlying, view, visited);
				}
			case TClass(fn, params):
				if (fn == "String" || fn == "std.String") {
					true;
				} else if ((fn == "Array" || fn == "std.Array" || fn == "haxe.ds.ReadOnlyArray" || fn == "std.ReadOnlyArray" || fn == "ReadOnlyArray" || fn == "std.ReadOnlySlice" || fn == "ReadOnlySlice") && params.length == 1) {
					isIrTypeComparable(params[0], view, visited);
				} else if (fn == "std.ReadOnlyInt32View" || fn == "ReadOnlyInt32View") {
					true;
				} else if (containsString(visited, fn)) {
					false;
				} else {
					var cls = view.getClass(fn);
					if (cls == null || !IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)) {
						false;
					} else {
						var nextVisited = visited.copy();
						nextVisited.push(fn);
						var ok = true;
						var i = 0;
						while (i < cls.fields.length) {
							var f = cls.fields[i];
							if (!f.isExtern && !f.isStatic) {
								switch (f.kind) {
									case IFKVar(_, _):
										if (!isIrTypeComparable(f.ty, view, nextVisited)) {
											ok = false;
											break;
										}
									case IFKMethod(_):
								}
							}
							i = i + 1;
						}
						ok;
					}
				}
			case TAnon(_, anonFields):
				var allOk = true;
				var ai = 0;
				while (ai < anonFields.length) {
					if (!isIrTypeComparable(anonFields[ai].ty, view, visited)) {
						allOk = false;
						break;
					}
					ai = ai + 1;
				}
				allOk;
			case TEnum(fn, params) if (fn == "std.Result" || fn == "Result"):
				if (params.length == 2) {
					isIrTypeComparable(params[0], view, visited) && isIrTypeComparable(params[1], view, visited);
				} else {
					true;
				}
			case TEnum(fn, _):
				var en = view.getEnum(fn);
				if (en == null || containsString(visited, fn)) {
					false;
				} else {
					var nextVisited = visited.copy();
					nextVisited.push(fn);
					var allOk = true;
					var i = 0;
					while (i < en.ctors.length && allOk) {
						var ctor = en.ctors[i];
						var ai = 0;
						while (ai < ctor.args.length) {
							if (!isIrTypeComparable(ctor.args[ai].ty, view, nextVisited)) {
								allOk = false;
								break;
							}
							ai = ai + 1;
						}
						i = i + 1;
					}
					allOk;
				}
			case _:
				false;
		};
	}


	static function rewriteChainedCoalescingParams(
		bodyStmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		paramNames:Array<String>
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		var resolvedMap:Map<String, TExpr<TsStmtExt, TsExprExt, TsTyExt>> = new Map();
		var out:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var i = 0;
		var inPrologue = true;
		while (i < bodyStmts.length) {
			var st = bodyStmts[i];
			if (inPrologue) {
				switch (st) {
					case SLocal(localName, localTy, mut, init, sp):
						if (init == null) {
							inPrologue = false;
							out.push(st);
						} else {
							switch (init.kind) {
								case EExt(TENullishCoalesce({kind: EIdent(pName)}, rhs)) if (paramNames.indexOf(pName) >= 0):
									var rewrittenRhs = switch (rhs.kind) {
										case EIdent(rName) if (resolvedMap.exists(rName)):
											resolvedMap.get(rName);
										case _:
											rhs;
									};
									var newInit = if (rewrittenRhs != rhs) {
										CoreAst.mkExpr(EExt(TENullishCoalesce(CoreAst.mkExpr(EIdent(pName), init.ty, init.span), rewrittenRhs)), init.ty, init.span);
									} else {
										init;
									};
									var newTy = if (rewrittenRhs != rhs) {
										switch (rewrittenRhs.ty) {
											case TTyNullable(_): localTy;
											case _: rewrittenRhs.ty;
										}
									} else {
										localTy;
									};
									resolvedMap.set(pName, CoreAst.mkExpr(EIdent(localName), newTy, sp));
									out.push(SLocal(localName, newTy, mut, newInit, sp));
								case _:
									inPrologue = false;
									out.push(st);
							}
						}
					case SAssign(lhs, null, rhs, sp):
						var isNonNullWrapped = false;
						var coreRhs = switch (rhs.kind) {
							case EExt(TENonNullAssert(inner)):
								isNonNullWrapped = true;
								inner;
							case _:
								rhs;
						};
						switch (coreRhs.kind) {
							case EExt(TENullishCoalesce({kind: EIdent(pName)}, fb)) if (paramNames.indexOf(pName) >= 0):
								var rewrittenFb = switch (fb.kind) {
									case EIdent(rName) if (resolvedMap.exists(rName)):
										resolvedMap.get(rName);
									case _:
										fb;
								};
								var newCore = if (rewrittenFb != fb) {
									CoreAst.mkExpr(EExt(TENullishCoalesce(CoreAst.mkExpr(EIdent(pName), coreRhs.ty, coreRhs.span), rewrittenFb)), coreRhs.ty, coreRhs.span);
								} else {
									coreRhs;
								};
								var newRhs = isNonNullWrapped
									? CoreAst.mkExpr(EExt(TENonNullAssert(newCore)), rhs.ty, rhs.span)
									: newCore;
								resolvedMap.set(pName, lhs);
								out.push(SAssign(lhs, null, newRhs, sp));
							case _:
								inPrologue = false;
								out.push(st);
						}
					case _:
						inPrologue = false;
						out.push(st);
				}
			} else {
				out.push(st);
			}
			i = i + 1;
		}
		return out;
	}

	static function buildDataClassComparator(
		className:String,
		fields:Array<IrField>,
		view:IrView,
		typeParamCount:Int = 0
	):Null<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> {
		var lines:Array<String> = [];
		var nanCounter = {n: 0};
		var auxCounter = {n: 0};
		var typeRef = className;
		if (typeParamCount > 0) {
			var anyArgs:Array<String> = [];
			var ti = 0;
			while (ti < typeParamCount) {
				anyArgs.push("any");
				ti = ti + 1;
			}
			typeRef = className + "<" + anyArgs.join(", ") + ">";
		}
		lines.push("export function compare" + className + "(a: " + typeRef + ", b: " + typeRef + "): number {");
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			if (f.isExtern || f.isStatic) {
				i = i + 1;
				continue;
			}
			switch (f.kind) {
				case IFKVar(_, _):
					var cmpLines = comparatorLinesForField("a." + f.name, "b." + f.name, f.ty, view, nanCounter, [], auxCounter);
					for (l in cmpLines) {
						lines.push("  " + l);
					}
				case IFKMethod(_):
			}
			i = i + 1;
		}
		lines.push("  return 0;");
		lines.push("}");
		return DExt(TDRuntimeHelperDecl("compare:" + className, lines.join("\n")));
	}

	static function comparatorLinesForField(
		aF:String,
		bF:String,
		ty:IrType,
		view:IrView,
		nanCounter:{n:Int},
		visited:Array<String>,
		?auxCounter:Null<{n:Int}>
	):Array<String> {
		var aux = auxCounter != null ? auxCounter : nanCounter;
		return switch (ty) {
			case TInt(_):
				["if (" + aF + " !== " + bF + ") return " + aF + " < " + bF + " ? -1 : 1;"];
			case TBool:
				["if (" + aF + " !== " + bF + ") return " + aF + " ? 1 : -1;"];
			case TFloat(_):
				var na = "_na" + nanCounter.n;
				var nb = "_nb" + nanCounter.n;
				nanCounter.n = nanCounter.n + 1;
				[
					"const " + na + " = Number.isNaN(" + aF + "), " + nb + " = Number.isNaN(" + bF + ");",
					"if (" + na + " !== " + nb + ") return " + na + " ? 1 : -1;",
					"if (!" + na + " && " + aF + " !== " + bF + ") return " + aF + " < " + bF + " ? -1 : 1;"
				];
			case TString:
				["if (" + aF + " !== " + bF + ") return " + aF + " < " + bF + " ? -1 : 1;"];
			case TClass(fn, _) if (fn == "String" || fn == "std.String"):
				["if (" + aF + " !== " + bF + ") return " + aF + " < " + bF + " ? -1 : 1;"];
			case TEnum(fn, params) if (fn == "std.Result" || fn == "Result"):
				var out:Array<String> = ["if (" + aF + ".ok !== " + bF + ".ok) return " + aF + ".ok ? -1 : 1;"];
				if (params.length == 2) {
					var okLines = comparatorLinesForField("(" + aF + " as any).value", "(" + bF + " as any).value", params[0], view, nanCounter, visited, aux);
					var errLines = comparatorLinesForField("(" + aF + " as any).error", "(" + bF + " as any).error", params[1], view, nanCounter, visited, aux);
					if (okLines.length > 0 || errLines.length > 0) {
						out.push("if (" + aF + ".ok) {");
						for (l in okLines) {
							out.push("  " + l);
						}
						if (errLines.length > 0) {
							out.push("} else {");
							for (l in errLines) {
								out.push("  " + l);
							}
						}
						out.push("}");
					}
				}
				out;
			case TEnum(fn, _):
				var en = view.getEnum(fn);
				if (en != null && en.ctors.length > 0) {
					var ordName = "_eo" + aux.n;
					aux.n = aux.n + 1;
					var entries:Array<String> = [];
					var ci = 0;
					while (ci < en.ctors.length) {
						entries.push('"' + en.ctors[ci].name + '": ' + ci);
						ci = ci + 1;
					}
					var out:Array<String> = [
						"if (" + aF + ".tag !== " + bF + ".tag) {",
						"  const " + ordName + ": Record<string, number> = { " + entries.join(", ") + " };",
						"  return (" + ordName + "[" + aF + ".tag] ?? 0) - (" + ordName + "[" + bF + ".tag] ?? 0);",
						"}"
					];
					var hasPayload = false;
					for (c in en.ctors) {
						if (c.args.length > 0) {
							hasPayload = true;
							break;
						}
					}
					if (hasPayload && !containsString(visited, fn)) {
						var nextVisited = visited.copy();
						nextVisited.push(fn);
						var swLines:Array<String> = [];
						for (c in en.ctors) {
							if (c.args.length == 0) continue;
							var caseLines:Array<String> = [];
							for (arg in c.args) {
								var fieldName = escapeEnumPayloadFieldName(arg.name);
								var argLines = comparatorLinesForField(
									"(" + aF + " as any)." + fieldName,
									"(" + bF + " as any)." + fieldName,
									arg.ty,
									view,
									nanCounter,
									nextVisited,
									aux
								);
								for (l in argLines) {
									caseLines.push(l);
								}
							}
							if (caseLines.length > 0) {
								swLines.push('  case "' + c.name + '": {');
								for (l in caseLines) {
									swLines.push("    " + l);
								}
								swLines.push("    break;");
								swLines.push("  }");
							}
						}
						if (swLines.length > 0) {
							out.push("switch (" + aF + ".tag) {");
							for (l in swLines) {
								out.push(l);
							}
							out.push("}");
						}
					}
					out;
				} else {
					["if (" + aF + ".tag !== " + bF + ".tag) return " + aF + ".tag < " + bF + ".tag ? -1 : 1;"];
				}
			case TClass(fn, params) if ((fn == "Array" || fn == "std.Array" || fn == "haxe.ds.ReadOnlyArray" || fn == "std.ReadOnlyArray" || fn == "ReadOnlyArray") && params.length == 1):
				var idx = "_i" + aux.n;
				var len = "_l" + aux.n;
				aux.n = aux.n + 1;
				var elemTy = params[0];
				var elemIsNull = switch (elemTy) {
					case TNull(_): true;
					case TAbstract(afn, _, _) if (afn == "Null" || afn == "StdTypes.Null"): true;
					case _: false;
				};
				var bang = elemIsNull ? "" : "!";
				var elemLines = comparatorLinesForField(aF + "[" + idx + "]" + bang, bF + "[" + idx + "]" + bang, elemTy, view, nanCounter, visited, aux);
				var out:Array<String> = [
					"const " + len + " = Math.min(" + aF + ".length, " + bF + ".length);",
					"for (let " + idx + " = 0; " + idx + " < " + len + "; " + idx + " += 1) {"
				];
				for (l in elemLines) {
					out.push("  " + l);
				}
				out.push("}");
				out.push("if (" + aF + ".length !== " + bF + ".length) return " + aF + ".length - " + bF + ".length;");
				out;
			case TClass(fn, _) if (!containsString(visited, fn)):
				var nested = view.getClass(fn);
				if (nested != null && IrTypeUtil.hasFlag(nested.metaFlags, DeclMetaFlags.DATA_CLASS)) {
					var nextVisited = visited.copy();
					nextVisited.push(fn);
					var out:Array<String> = [];
					var ni = 0;
					while (ni < nested.fields.length) {
						var nf = nested.fields[ni];
						if (!nf.isExtern && !nf.isStatic) {
							switch (nf.kind) {
								case IFKVar(_, _):
									var nestedLines = comparatorLinesForField(aF + "." + nf.name, bF + "." + nf.name, nf.ty, view, nanCounter, nextVisited, aux);
									for (l in nestedLines) {
										out.push(l);
									}
								case IFKMethod(_):
							}
						}
						ni = ni + 1;
					}
					out;
				} else {
					["if (" + aF + " !== " + bF + ") return " + aF + " < " + bF + " ? -1 : 1;"];
				}
			case TAbstract(afn, aparams, _) if ((afn == "Array" || afn == "std.Array" || afn == "haxe.ds.ReadOnlyArray" || afn == "std.ReadOnlyArray" || afn == "ReadOnlyArray") && aparams.length == 1):
				comparatorLinesForField(aF, bF, TClass("Array", [aparams[0]]), view, nanCounter, visited, aux);
			case TAbstract(_, _, underlying):
				comparatorLinesForField(aF, bF, underlying, view, nanCounter, visited, aux);
			case TAnon(_, anonFields):
				var out:Array<String> = [];
				var ai = 0;
				while (ai < anonFields.length) {
					var af = anonFields[ai];
					var afTy = af.isOptional ? (switch (af.ty) {
						case TNull(_): af.ty;
						case _: TNull(af.ty);
					}) : af.ty;
					var afLines = comparatorLinesForField(aF + "." + af.name, bF + "." + af.name, afTy, view, nanCounter, visited, aux);
					for (l in afLines) {
						out.push(l);
					}
					ai = ai + 1;
				}
				out;
			case TNull(inner):
				var isScalarInner = switch (inner) {
					case TInt(_) | TFloat(_) | TBool | TString: true;
					case TClass(fn, _) if (fn == "String" || fn == "std.String"): true;
					case _: false;
				};
				if (isScalarInner && aF.indexOf("[") < 0) {
					var innerLines = comparatorLinesForField(aF, bF, inner, view, nanCounter, visited, aux);
					var out:Array<String> = [
						"if (" + aF + " !== " + bF + ") {",
						"  if (" + aF + " == null) return -1;",
						"  if (" + bF + " == null) return 1;"
					];
					for (l in innerLines) {
						out.push("  " + l);
					}
					out.push("}");
					out;
				} else {
					var va = "_va" + aux.n;
					var vb = "_vb" + aux.n;
					aux.n = aux.n + 1;
					var innerLines = comparatorLinesForField(va, vb, inner, view, nanCounter, visited, aux);
					var out:Array<String> = [
						"const " + va + " = " + aF + ", " + vb + " = " + bF + ";",
						"if (" + va + " !== " + vb + ") {",
						"  if (" + va + " == null) return -1;",
						"  if (" + vb + " == null) return 1;"
					];
					for (l in innerLines) {
						out.push("  " + l);
					}
					out.push("}");
					out;
				}
			case TTypedef(_, _, _, target):
				comparatorLinesForField(aF, bF, target, view, nanCounter, visited, aux);
			case _:
				["if (" + aF + " !== " + bF + ") return " + aF + " < " + bF + " ? -1 : 1;"];
		};
	}

	static function lowerTopLevelClass(
		cls:IrClassDecl,
		ctx:TsLowerCtx
	):Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> {
		var out:Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> = [];
		var si = 0;
		while (si < cls.statics.length) {
			var sf = cls.statics[si];
			if (!sf.isExtern) {
				switch (sf.kind) {
					case IFKMethod(func):
						var fn = lowerFunc(sf.name, func, TVPublic, false, false, ctx);
						out.push(DExt(TDExportModifier(false, DFunc(fn))));
					case IFKVar(_, _):
						var field = lowerField(sf, false, ctx);
						out.push(DExt(TDExportModifier(false, DConst(field))));
				}
			}
			si = si + 1;
		}
		return out;
	}

	public static function lowerInterface(
		iface:IrClassDecl,
		ctx:TsLowerCtx
	):Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> {
		if (IrTypeUtil.hasFlag(iface.metaFlags, DeclMetaFlags.EXTERN)) {
			return [];
		}
		var fields:Array<{name:String, ty:TType<TsTyExt>, isReadOnly:Bool}> = [];
		var methods:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var fi = 0;
		while (fi < iface.fields.length) {
			var f = iface.fields[fi];
			if (!f.isExtern) {
				switch (f.kind) {
					case IFKVar(isFinal, isConst):
						fields.push({
							name: f.name,
							ty: ctx.lowerType(f.ty),
							isReadOnly: isFinal || isConst || f.isFinal
						});
					case IFKMethod(func):
						methods.push(lowerFunc(f.name, func, fieldVisibility(f), false, false, ctx, iface.typeParams));
				}
			}
			fi = fi + 1;
		}
		var superInterfaces:Array<TType<TsTyExt>> = [];
		var ii = 0;
		while (ii < iface.interfaces.length) {
			superInterfaces.push(ctx.lowerType(iface.interfaces[ii]));
			ii = ii + 1;
		}
		var decl:TInterfaceDecl<TsStmtExt, TsExprExt, TsTyExt> = {
			fullName: iface.fullName,
			name: iface.name,
			visibility: declVisibility(iface.metaFlags),
			typeParams: lowerTypeParams(iface.typeParams, ctx),
			superInterfaces: superInterfaces,
			fields: fields,
			methods: methods,
			span: iface.span
		};
		return [DExt(TDExportModifier(false, DInterface(decl)))];
	}

	public static function lowerEnum(
		en:IrEnumDecl,
		ctx:TsLowerCtx
	):Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> {
		if (IrTypeUtil.hasFlag(en.metaFlags, DeclMetaFlags.EXTERN)) {
			return [];
		}

		var reserved:Array<String> = [en.name];
		var ci = 0;
		while (ci < en.ctors.length) {
			reserved.push(en.ctors[ci].name);
			ci = ci + 1;
		}

		var renames:Array<TsNameRename> = [];
		var usedTypeParams:Array<String> = [];
		var typeParams:Array<TTypeParam<TsTyExt>> = [];
		var tpi = 0;
		while (tpi < en.typeParams.length) {
			var tp = en.typeParams[tpi];
			var safeName = makeUniqueTypeParamName(tp.name, reserved, usedTypeParams);
			if (safeName != tp.name) {
				renames.push({oldName: tp.name, newName: safeName});
			}
			usedTypeParams.push(safeName);
			var bounds:Array<TType<TsTyExt>> = [];
			var bi = 0;
			while (bi < tp.constraints.length) {
				bounds.push(renameTypeParamsInType(ctx.lowerType(tp.constraints[bi]), renames));
				bi = bi + 1;
			}
			typeParams.push({name: safeName, bounds: bounds});
			tpi = tpi + 1;
		}

		var variants:Array<{tag:String, fields:Array<{name:String, ty:TType<TsTyExt>}>}> = [];
		var vi = 0;
		while (vi < en.ctors.length) {
			var ctor = en.ctors[vi];
			var vFields:Array<{name:String, ty:TType<TsTyExt>}> = [];
			var ai = 0;
			while (ai < ctor.args.length) {
				var arg = ctor.args[ai];
				var escapedName = escapeEnumPayloadFieldName(arg.name);
				var loweredTy = renameTypeParamsInType(ctx.lowerType(arg.ty), renames);
				vFields.push({name: escapedName, ty: loweredTy});
				ai = ai + 1;
			}
			variants.push({tag: ctor.name, fields: vFields});
			vi = vi + 1;
		}

		var out:Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> = [
			DExt(TDTaggedUnionDecl(en.name, typeParams, variants))
		];
		if (variants.length > 0 && typeParams.length > 0) {
			out.push(DExt(TDGenericEnumCompanion(en.name, typeParams, variants)));
		} else if (variants.length > 0) {
			var retTy:TType<TsTyExt> = TTyNamed(en.fullName, en.name, []);
			var objFields:Array<{name:String, value:TExpr<TsStmtExt, TsExprExt, TsTyExt>, isShorthand:Bool}> = [];
			var typeFields:Array<{name:String, ty:TType<TsTyExt>, isOptional:Bool, isReadOnly:Bool}> = [];
			var fi = 0;
			while (fi < variants.length) {
				var v = variants[fi];
				var litFields:Array<{name:String, value:TExpr<TsStmtExt, TsExprExt, TsTyExt>, isShorthand:Bool}> = [
					{name: "tag", value: CoreAst.mkExpr(ELit(TLString(v.tag)), CoreAst.stringType(), en.span), isShorthand: false}
				];
				if (v.fields.length == 0) {
					var valLit = CoreAst.mkExpr(EExt(TEInlineObjectLit(litFields)), retTy, en.span);
					objFields.push({name: v.tag, value: valLit, isShorthand: false});
					typeFields.push({name: v.tag, ty: retTy, isOptional: false, isReadOnly: true});
				} else {
					var ctorParams:Array<TParam<TsTyExt>> = [];
					var fnParams:Array<TFnParamType<TsTyExt>> = [];
					var ai = 0;
					while (ai < v.fields.length) {
						var vf = v.fields[ai];
						ctorParams.push({
							name: vf.name,
							label: null,
							ty: vf.ty,
							isMutable: false,
							isOptional: false,
							isInout: false,
							span: en.span
						});
						fnParams.push({name: vf.name, ty: vf.ty, isOptional: false});
						litFields.push({
							name: vf.name,
							value: CoreAst.mkExpr(EIdent(vf.name), vf.ty, en.span),
							isShorthand: true
						});
						ai = ai + 1;
					}
					var retLit = CoreAst.mkExpr(EExt(TEInlineObjectLit(litFields)), retTy, en.span);
					var ctorFn = CoreAst.mkExpr(ELambda(ctorParams, retTy, TLBExpr(retLit)), retTy, en.span);
					objFields.push({name: v.tag, value: ctorFn, isShorthand: false});
					typeFields.push({name: v.tag, ty: TTyFn(fnParams, retTy), isOptional: false, isReadOnly: true});
				}
				fi = fi + 1;
			}
			var companionField:TField<TsStmtExt, TsExprExt, TsTyExt> = {
				name: en.name,
				ty: TTyExt(TTRecordType(typeFields)),
				visibility: declVisibility(en.metaFlags),
				mutability: TMConst,
				isStatic: false,
				init: CoreAst.mkExpr(EExt(TEInlineObjectLit(objFields)), retTy, en.span),
				span: en.span
			};
			out.push(DExt(TDExportModifier(false, DConst(companionField))));
		}
		// Emit comparator for parameterless enums.
		if (variants.length > 0 && typeParams.length == 0) {
			var allParamless = true;
			var pci = 0;
			while (pci < variants.length) {
				if (variants[pci].fields.length > 0) {
					allParamless = false;
					break;
				}
				pci = pci + 1;
			}
			if (allParamless) {
				var lines:Array<String> = [];
				lines.push("export function compare" + en.name + "(a: " + en.name + ", b: " + en.name + "): number {");
				lines.push("  const tag = (v: " + en.name + "): number => {");
				lines.push("    switch (v.tag) {");
				var ti = 0;
				while (ti < variants.length) {
					lines.push('      case "' + variants[ti].tag + '": return ' + Std.string(ti) + ";");
					ti = ti + 1;
				}
				lines.push("    }");
				lines.push("  };");
				lines.push("  return tag(a) - tag(b);");
				lines.push("}");
				out.push(DExt(TDRuntimeHelperDecl("compare:" + en.name, lines.join("\n"))));
			}
		}
		return out;
	}

	public static function lowerTypedef(
		def:IrTypedefDecl,
		ctx:TsLowerCtx
	):Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> {
		if (IrTypeUtil.hasFlag(def.metaFlags, DeclMetaFlags.EXTERN)) {
			return [];
		}
		var typeParams = lowerTypeParams(def.typeParams, ctx);
		switch (def.target) {
			case TAnon(_, fields):
				var hasOptional = false;
				var oi = 0;
				while (oi < fields.length) {
					if (fields[oi].isOptional) {
						hasOptional = true;
						break;
					}
					oi = oi + 1;
				}
				var out:Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> = if (hasOptional) {
					var recFields:Array<{name:String, ty:TType<TsTyExt>, isOptional:Bool, isReadOnly:Bool}> = [];
					var ri = 0;
					while (ri < fields.length) {
						var rf = fields[ri];
						var rfTy = ctx.lowerType(rf.ty);
						if (rf.isOptional) {
							rfTy = switch (rfTy) {
								case TTyNullable(_): rfTy;
								case _: TTyNullable(rfTy);
							};
						}
						recFields.push({
							name: rf.name,
							ty: rfTy,
							isOptional: rf.isOptional,
							isReadOnly: rf.isFinal
						});
						ri = ri + 1;
					}
					[DExt(TDTypeAliasExport(def.name, typeParams, TTyExt(TTRecordType(recFields))))];
				} else {
					var ifaceFields:Array<{name:String, ty:TType<TsTyExt>, isReadOnly:Bool}> = [];
					var i = 0;
					while (i < fields.length) {
						var f = fields[i];
						ifaceFields.push({
							name: f.name,
							ty: ctx.lowerType(f.ty),
							isReadOnly: f.isFinal
						});
						i = i + 1;
					}
					var ifaceDecl:TInterfaceDecl<TsStmtExt, TsExprExt, TsTyExt> = {
						fullName: def.fullName,
						name: def.name,
						visibility: declVisibility(def.metaFlags),
						typeParams: typeParams,
						superInterfaces: [],
						fields: ifaceFields,
						methods: [],
						span: def.span
					};
					[DExt(TDExportModifier(false, DInterface(ifaceDecl)))];
				};
				var allComparable = true;
				var fci = 0;
				while (fci < fields.length) {
					if (!isIrTypeComparable(fields[fci].ty, ctx.view, [def.name])) {
						allComparable = false;
						break;
					}
					fci = fci + 1;
				}
				if (typeParams.length == 0 && fields.length > 0 && allComparable) {
					var lines:Array<String> = [];
					var nanCounter = {n: 0};
					var auxCounter = {n: 0};
					lines.push("export function compare" + def.name + "(a: " + def.name + ", b: " + def.name + "): number {");
					var fi = 0;
					while (fi < fields.length) {
						var fl = fields[fi];
						var cmpLines = comparatorLinesForField("a." + fl.name, "b." + fl.name, fl.ty, ctx.view, nanCounter, [], auxCounter);
						if (fl.isOptional) {
							lines.push("  if (a." + fl.name + " != null && b." + fl.name + " != null) {");
							for (l in cmpLines) {
								lines.push("    " + l);
							}
							lines.push("  } else if (a." + fl.name + " != b." + fl.name + ") {");
							lines.push("    return a." + fl.name + " == null ? -1 : 1;");
							lines.push("  }");
						} else {
							for (l in cmpLines) {
								lines.push("  " + l);
							}
						}
						fi = fi + 1;
					}
					lines.push("  return 0;");
					lines.push("}");
					out.push(DExt(TDRuntimeHelperDecl("compare:" + def.name, lines.join("\n"))));
				}
				return out;
			case _:
		}
		var target = ctx.lowerType(def.target);
		return [DExt(TDTypeAliasExport(def.name, typeParams, target))];
	}

	public static function lowerAbstract(
		abs:IrAbstractDecl,
		ctx:TsLowerCtx
	):Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> {
		if (IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.EXTERN)) {
			return [];
		}
		var typeParams = lowerTypeParams(abs.typeParams, ctx);
		var target = ctx.lowerType(abs.underlying);
		return [DExt(TDTypeAliasExport(abs.name, typeParams, target))];
	}

	public static function lowerTestSuite(
		cls:IrClassDecl,
		ctx:TsLowerCtx
	):TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		var helpers:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var staticHelpers:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var cases:Array<TTestCase<TsStmtExt, TsExprExt, TsTyExt>> = [];

		collectTestMembers(cls.name, cls.statics, true, helpers, staticHelpers, cases, ctx);
		collectTestMembers(cls.name, cls.fields, false, helpers, staticHelpers, cases, ctx);

		return DTestSuite(cls.name, helpers, staticHelpers, cases, cls.span);
	}

	static function collectTestMembers(
		suiteName:String,
		fields:Array<IrField>,
		fromStatics:Bool,
		helpers:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>>,
		staticHelpers:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>>,
		cases:Array<TTestCase<TsStmtExt, TsExprExt, TsTyExt>>,
		ctx:TsLowerCtx
	):Void {
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			if (!f.isExtern) {
				switch (f.kind) {
					case IFKMethod(func):
						var isTestMeta = hasMeta(f.meta, ":test");
						var returnsResult = isResultType(func.retTy);
						var role = TestLoweringPass.classifyTestClassMember(
							isTestMeta,
							fromStatics || f.isStatic,
							f.isPublic,
							returnsResult
						);
						switch (role) {
							case TMRTestCase(retRes):
								var bodyStmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = func.body != null
									? lowerBlockStmts(func.body, ctx)
									: [];
								cases.push({
									suiteName: suiteName,
									name: f.name,
									returnsResult: retRes,
									body: bodyStmts,
									span: f.span
								});
							case TMRStaticHelper:
								var helperVis = (fromStatics && f.isPublic && f.name == "flushTestTrace") ? TVPublic : TVPrivate;
								staticHelpers.push(lowerFunc(f.name, func, helperVis, true, false, ctx));
							case TMRPrivateHelper:
								helpers.push(lowerFunc(f.name, func, TVPrivate, false, false, ctx));
							case TMRInvalidPublicMember(_):
								helpers.push(lowerFunc(f.name, func, TVPrivate, false, false, ctx));
						}
					case IFKVar(_, _):
				}
			}
			i = i + 1;
		}
	}

	public static function lowerStmt(
		expr:IrExpr,
		ctx:TsLowerCtx
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
		return switch (expr.kind) {
			case EBlock(stmts):
				SBlock(lowerBlock(stmts, ctx), expr.span);
			case EVar(v, init):
				lowerVar(v, init, expr.span, ctx);
			case EIf(cond, thenBranch, elseBranch):
				lowerIf(cond, thenBranch, elseBranch, expr.span, ctx);
			case EWhile(cond, body, isDoWhile):
				lowerWhile(cond, body, isDoWhile, expr.span, ctx);
			case ERangeFor(iterVar, startExpr, endExpr, body):
				lowerRangeFor(iterVar, startExpr, endExpr, body, expr.span, ctx);
			case ESwitch(subject, cases, defaultBody, isExhaustive):
				lowerSwitch(subject, cases, defaultBody, isExhaustive, expr.span, ctx);
			case ETry(body, catches):
				lowerTry(body, catches, expr.span, ctx);
			case EThrow(value):
				SThrow(ctx.lowerExpr(value), expr.span);
			case EReturn(value):
				if (value != null) {
					var lowered = ctx.lowerExpr(value);
					switch (lowered.kind) {
						case EBlockExpr(stmts, null) if (stmts.length == 1):
							switch (stmts[0]) {
								case SSwitch(_, _, _, _) | SIf(_, _, _, _):
									return stmts[0];
								case _:
							}
						case _:
					}
					var retNonNull = activeRetType != null && switch (activeRetType) {
						case TTyNullable(_) | TTyScalar(TSVoid) | TTyExt(TTVoid) | TTyExt(TTUnknown): false;
						case _: true;
					};
					if (retNonNull) {
						var mayBeNull = isIrExprNullable(value) || switch (value.kind) {
							case EIf(_, tb, eb):
								exprCanBeNull(tb) || (eb != null && exprCanBeNull(eb)) || isIrExprNullable(tb) || (eb != null && isIrExprNullable(eb));
							case ELocal(lv):
								TsLowerExpr.isWidenedLocal(lv.name);
							case _: false;
						};
						if (mayBeNull) {
							lowered = CoreAst.mkExpr(EExt(TENonNullAssert(lowered)), activeRetType, value.span);
						}
					}
					if (activeRetIrType != null && TsLowerExpr.isFloat32(activeRetIrType, FRNone)) {
						lowered = TsLowerExpr.maybeWrapFround(lowered, lowered.ty, value.span);
					}
					SReturn(lowered, expr.span);
				} else {
					SReturn(null, expr.span);
				}
			case EBreak:
				SBreak(expr.span);
			case EContinue:
				SContinue(expr.span);
			case EMeta(_, inner):
				lowerStmt(inner, ctx);
			case ECall(callee, _) if (TsLowerExpr.isVmOnlyIntrinsicCall(callee) != null):
				SBlock([], expr.span);
			case EBinOp(BOAssign, lhs, rhs):
				var loweredLhs = ctx.lowerExpr(lhs);
				var loweredRhs = ctx.lowerExpr(rhs);
				if (!isIrExprNullable(lhs) && isIrExprNullable(rhs)) {
					var lhsNonNullTy = ctx.lowerType(lhs.ty);
					loweredRhs = switch (loweredRhs.kind) {
						case EExt(TENonNullAssert(_)): loweredRhs;
						case _: CoreAst.mkExpr(EExt(TENonNullAssert(loweredRhs)), lhsNonNullTy, rhs.span);
					};
				}
				if (TsLowerExpr.isFloat32(lhs.ty, expr.floatRole)) {
					loweredRhs = TsLowerExpr.maybeWrapFround(loweredRhs, loweredLhs.ty, expr.span);
				}
				SAssign(loweredLhs, null, loweredRhs, expr.span);
			case EBinOp(BOAssignOp(innerOp), lhs, rhs):
				var mapped = switch (innerOp) {
					case BOAdd: TBAdd;
					case BOSub: TBSub;
					case BOMul: TBMul;
					case BODiv: TBDiv;
					case BOMod: TBMod;
					case BOAnd: TBBitAnd;
					case BOOr: TBBitOr;
					case BOXor: TBBitXor;
					case BOShl: TBShl;
					case BOShr: TBShr;
					case BOUShr: TBUShr;
					case _: null;
				};
				var lExpr = ctx.lowerExpr(lhs);
				var rExpr = ctx.lowerExpr(rhs);
				var isArith = switch (innerOp) {
					case BOAdd | BOSub | BOMul | BODiv | BOMod: true;
					case _: false;
				};
				var isBigInt64Lhs = switch (lExpr.ty) {
					case TTyScalar(TSInt64 | TSUInt64): true;
					case _: false;
				};
				if (innerOp == BOUShr && isBigInt64Lhs) {
					var cachePre:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
					var cachedLhs = TsLowerExpr.cacheLvalueOnce(lExpr, cachePre, expr.span);
					var callExpr = CoreAst.mkExpr(ECall(TCTStaticMethod("Int64", "ushr"), [cachedLhs, rExpr]), cachedLhs.ty, expr.span);
					var assignStmt = SAssign(cachedLhs, null, callExpr, expr.span);
					if (cachePre.length > 0) {
						cachePre.push(assignStmt);
						SBlock(cachePre, expr.span);
					} else {
						assignStmt;
					}
				} else if (isArith && mapped != null && (TsLowerExpr.isFloat32(lhs.ty, expr.floatRole) || TsLowerExpr.isFloat32(expr.ty, expr.floatRole))) {
					var cachePre:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
					var cachedLhs = TsLowerExpr.cacheLvalueOnce(lExpr, cachePre, expr.span);
					var wrapped = TsLowerExpr.maybeWrapFround(CoreAst.mkExpr(EBinary(mapped, cachedLhs, rExpr), cachedLhs.ty, expr.span), cachedLhs.ty, expr.span);
					var assignStmt = SAssign(cachedLhs, null, wrapped, expr.span);
					if (cachePre.length > 0) {
						cachePre.push(assignStmt);
						SBlock(cachePre, expr.span);
					} else {
						assignStmt;
					}
				} else {
					SAssign(lExpr, mapped, rExpr, expr.span);
				}
			case EUnOp(UOIncrement, _, operand):
				var opExpr = ctx.lowerExpr(operand);
				if (TsLowerExpr.isFloat32(expr.ty, expr.floatRole) || TsLowerExpr.isFloat32(operand.ty, operand.floatRole)) {
					var cachePre:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
					var cachedOp = TsLowerExpr.cacheLvalueOnce(opExpr, cachePre, expr.span);
					var one = CoreAst.mkExpr(ELit(TLFloat("1", 32)), cachedOp.ty, expr.span);
					var next = TsLowerExpr.maybeWrapFround(CoreAst.mkExpr(EBinary(TBAdd, cachedOp, one), cachedOp.ty, expr.span), cachedOp.ty, expr.span);
					var assignStmt = SAssign(cachedOp, null, next, expr.span);
					if (cachePre.length > 0) {
						cachePre.push(assignStmt);
						SBlock(cachePre, expr.span);
					} else {
						assignStmt;
					}
				} else if (isInt64Ty(operand.ty) || isInt64Ty(expr.ty) || (opExpr.ty != null && switch (opExpr.ty) { case TTyScalar(TSInt64 | TSUInt64): true; case _: false; })) {
					SAssign(opExpr, TBAdd, CoreAst.mkExpr(ELit(TLInt("1", 64, true)), TTyScalar(TSInt64), expr.span), expr.span);
				} else {
					SAssign(opExpr, TBAdd, CoreAst.mkExpr(ELit(TLInt("1", 32, true)), TTyScalar(TSInt32), expr.span), expr.span);
				}
			case EUnOp(UODecrement, _, operand):
				var opExpr = ctx.lowerExpr(operand);
				if (TsLowerExpr.isFloat32(expr.ty, expr.floatRole) || TsLowerExpr.isFloat32(operand.ty, operand.floatRole)) {
					var cachePre:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
					var cachedOp = TsLowerExpr.cacheLvalueOnce(opExpr, cachePre, expr.span);
					var one = CoreAst.mkExpr(ELit(TLFloat("1", 32)), cachedOp.ty, expr.span);
					var next = TsLowerExpr.maybeWrapFround(CoreAst.mkExpr(EBinary(TBSub, cachedOp, one), cachedOp.ty, expr.span), cachedOp.ty, expr.span);
					var assignStmt = SAssign(cachedOp, null, next, expr.span);
					if (cachePre.length > 0) {
						cachePre.push(assignStmt);
						SBlock(cachePre, expr.span);
					} else {
						assignStmt;
					}
				} else if (isInt64Ty(operand.ty) || isInt64Ty(expr.ty) || (opExpr.ty != null && switch (opExpr.ty) { case TTyScalar(TSInt64 | TSUInt64): true; case _: false; })) {
					SAssign(opExpr, TBSub, CoreAst.mkExpr(ELit(TLInt("1", 64, true)), TTyScalar(TSInt64), expr.span), expr.span);
				} else {
					SAssign(opExpr, TBSub, CoreAst.mkExpr(ELit(TLInt("1", 32, true)), TTyScalar(TSInt32), expr.span), expr.span);
				}
			case _:
				SExpr(ctx.lowerExpr(expr), expr.span);
		};
	}

	static function isInt64Ty(t:Null<IrType>):Bool {
		if (t == null) return false;
		return switch (t) {
			case TInt(width): width == 64;
			case TAbstract(fullName, _, underlying):
				fullName == "Int64" || fullName == "std.Int64" || fullName == "haxe.Int64"
				|| fullName == "UInt64" || fullName == "std.UInt64" || fullName == "haxe.UInt64"
				|| isInt64Ty(underlying);
			case TClass(fullName, _):
				fullName == "Int64" || fullName == "std.Int64" || fullName == "haxe.Int64"
				|| fullName == "UInt64" || fullName == "std.UInt64" || fullName == "haxe.UInt64";
			case TTypedef(_, _, _, target): isInt64Ty(target);
			case TTypeRef(target): isInt64Ty(target);
			case _: false;
		};
	}

	public static function lowerBlockStmts(
		expr:IrExpr,
		ctx:TsLowerCtx
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		return switch (expr.kind) {
			case EBlock(stmts):
				lowerBlock(stmts, ctx);
			case EMeta(_, inner):
				lowerBlockStmts(inner, ctx);
			case _:
				var varSw = tryLowerVarSwitch(expr, ctx);
				if (varSw != null) varSw else [lowerStmt(expr, ctx)];
		};
	}

	public static function lowerBlock(
		stmts:Array<IrExpr>,
		ctx:TsLowerCtx
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		var escapeThis = TsLowerExpr.blockDeclaresThisLocal(stmts);
		var prevEscapeThis = TsLowerExpr.getEscapeThis();
		var prevShadowedInout = TsLowerExpr.getShadowedInoutNames().copy();
		if (escapeThis) {
			TsLowerExpr.setEscapeThis(true);
		}
		var out:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var declaredNames:Array<String> = [];
		var i = 0;
		while (i < stmts.length) {
			var s = stmts[i];
			var unwrappedS = s;
			while (true) {
				switch (unwrappedS.kind) {
					case EMeta(_, inner): unwrappedS = inner;
					case _: break;
				}
			}
			var isVmOnlyCall = switch (unwrappedS.kind) {
				case ECall(callee, _): TsLowerExpr.isVmOnlyIntrinsicCall(callee) != null;
				case _: false;
			};
			if (isVmOnlyCall) {
				i = i + 1;
				continue;
			}
			var lowered = tryLowerVarSwitch(s, ctx);
			if (lowered != null) {
				var li = 0;
				while (li < lowered.length) {
					var st = lowered[li];
					switch (st) {
						case SLocal(nm, ty, _, init, sp) if (containsString(declaredNames, nm)):
							if (init != null) {
								out.push(SAssign(CoreAst.mkExpr(EIdent(nm), ty, sp), null, init, sp));
							}
						case SLocal(nm, _, _, _, _):
							declaredNames.push(nm);
							out.push(st);
						case _:
							out.push(st);
					}
					li = li + 1;
				}
			} else {
				var st = lowerStmt(s, ctx);
				switch (st) {
					case SLocal(nm, ty, _, init, sp) if (containsString(declaredNames, nm)):
						if (init != null) {
							out.push(SAssign(CoreAst.mkExpr(EIdent(nm), ty, sp), null, init, sp));
						}
					case SLocal(nm, _, _, _, _):
						declaredNames.push(nm);
						out.push(st);
					case _:
						out.push(st);
				}
			}
			i = i + 1;
		}
		TsLowerExpr.setShadowedInoutNames(prevShadowedInout);
		if (escapeThis) {
			TsLowerExpr.setEscapeThis(prevEscapeThis);
		}
		return out;
	}

	static function inferTailIrType(expr:IrExpr):Null<IrType> {
		var u = expr;
		while (true) {
			switch (u.kind) {
				case EMeta(_, inner): u = inner;
				case _: break;
			}
		}
		return switch (u.kind) {
			case EReturn(_) | EThrow(_) | EBreak | EContinue: null;
			case EBlock(items) if (items.length > 0):
				inferTailIrType(items[items.length - 1]);
			case EBlock(_): null;
			case _:
				switch (u.ty) {
					case TVoid | TError: null;
					case _: u.ty;
				}
		};
	}

	static function inferSwitchVarType(
		vDecl:IrVar,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		ctx:TsLowerCtx
	):Null<TType<TsTyExt>> {
		switch (vDecl.ty) {
			case TVoid | TError:
			case _:
				return ctx.lowerType(vDecl.ty);
		}
		var ci = 0;
		while (ci < cases.length) {
			var t = inferTailIrType(cases[ci].body);
			if (t != null) {
				return ctx.lowerType(t);
			}
			ci = ci + 1;
		}
		if (defaultBody != null) {
			var dt = inferTailIrType(defaultBody);
			if (dt != null) {
				return ctx.lowerType(dt);
			}
		}
		return ctx.lowerType(vDecl.ty);
	}

	static function lowerRangeForCompBody(
		arrIdent:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		body:IrExpr,
		ctx:TsLowerCtx
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		var u = body;
		while (true) {
			switch (u.kind) {
				case EMeta(_, inner): u = inner;
				case _: break;
			}
		}
		return switch (u.kind) {
			case EIf(cond, thenBranch, null):
				[SIf(ctx.lowerExpr(cond), lowerRangeForCompBody(arrIdent, thenBranch, ctx), null, u.span)];
			case EIf(cond, thenBranch, elseBranch):
				[SIf(ctx.lowerExpr(cond), lowerRangeForCompBody(arrIdent, thenBranch, ctx), lowerRangeForCompBody(arrIdent, elseBranch, ctx), u.span)];
			case _:
				var pushCall = CoreAst.mkExpr(ECall(TCTMethod(arrIdent, "push"), [ctx.lowerExpr(body)]), CoreAst.int32Type(), body.span);
				[SExpr(pushCall, body.span)];
		};
	}

	static function tryLowerVarSwitch(
		expr:IrExpr,
		ctx:TsLowerCtx
	):Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> {
		var vDecl:Null<IrVar> = null;
		var origLhs:Null<IrExpr> = null;
		var lhsExpr:Null<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = null;
		var init:Null<IrExpr> = null;
		switch (expr.kind) {
			case EVar(v, vi) if (vi != null):
				vDecl = v;
				init = vi;
			case EBinOp(BOAssign, lhs, rhs):
				origLhs = lhs;
				lhsExpr = ctx.lowerExpr(lhs);
				init = rhs;
			case EArrayDecl(elems) if (elems.length == 1):
				switch (elems[0].kind) {
					case ERangeFor(iterVar, startExpr, endExpr, body):
						var arrTy = ctx.lowerType(expr.ty);
						var tmpName = "_comp_" + Std.string(loopLabelCounter); loopLabelCounter = loopLabelCounter + 1;
						var arrIdent = CoreAst.mkExpr(EIdent(tmpName), arrTy, expr.span);
						var loopBody = lowerRangeForCompBody(arrIdent, body, ctx);
						var forLoop = SForRange(iterVar.name, ctx.lowerExpr(startExpr), ctx.lowerExpr(endExpr), false, loopBody, elems[0].span);
						return [
							SLocal(tmpName, arrTy, TMConst, CoreAst.mkExpr(EArrayLit([]), arrTy, expr.span), expr.span),
							forLoop
						];
					case _:
						return null;
				}
			case _:
				return null;
		}
		var prefixStmts:Array<IrExpr> = [];
		var cur = init;
		while (true) {
			switch (cur.kind) {
				case EMeta(_, inner):
					cur = inner;
				case EBlock(items) if (items.length > 0):
					var pi = 0;
					while (pi < items.length - 1) {
						prefixStmts.push(items[pi]);
						pi = pi + 1;
					}
					cur = items[items.length - 1];
				case _:
					break;
			}
		}
		var withPrefix = function(result:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>>):Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> {
			if (result == null || prefixStmts.length == 0) {
				return result;
			}
			var out:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
			var pi = 0;
			while (pi < prefixStmts.length) {
				var psub = lowerBlockStmts(prefixStmts[pi], ctx);
				for (ps in psub) {
					out.push(ps);
				}
				pi = pi + 1;
			}
			for (rs in result) {
				out.push(rs);
			}
			return out;
		};
		var isRangeForComp = switch (cur.kind) {
			case EArrayDecl(elems) if (elems.length == 1):
				switch (elems[0].kind) {
					case ERangeFor(_, _, _, _): true;
					case _: false;
				}
			case _: false;
		};
		if (isRangeForComp && vDecl != null) {
			switch (cur.kind) {
				case EArrayDecl(elems):
					switch (elems[0].kind) {
						case ERangeFor(iterVar, startExpr, endExpr, body):
							var arrTy = ctx.lowerType(vDecl.ty);
							var arrIdent = CoreAst.mkExpr(EIdent(vDecl.name), arrTy, expr.span);
							var loopBody = lowerRangeForCompBody(arrIdent, body, ctx);
							var forLoop = SForRange(iterVar.name, ctx.lowerExpr(startExpr), ctx.lowerExpr(endExpr), false, loopBody, elems[0].span);
							return withPrefix([
								SLocal(vDecl.name, arrTy, TMConst, CoreAst.mkExpr(EArrayLit([]), arrTy, cur.span), expr.span),
								forLoop
							]);
						case _:
					}
				case _:
			}
		} else if (isRangeForComp && lhsExpr != null) {
			switch (cur.kind) {
				case EArrayDecl(elems):
					switch (elems[0].kind) {
						case ERangeFor(iterVar, startExpr, endExpr, body):
							var arrTy = ctx.lowerType(cur.ty);
							var tmpName = "_comp_" + Std.string(loopLabelCounter); loopLabelCounter = loopLabelCounter + 1;
							var arrIdent = CoreAst.mkExpr(EIdent(tmpName), arrTy, cur.span);
							var loopBody = lowerRangeForCompBody(arrIdent, body, ctx);
							var forLoop = SForRange(iterVar.name, ctx.lowerExpr(startExpr), ctx.lowerExpr(endExpr), false, loopBody, elems[0].span);
							return withPrefix([
								SLocal(tmpName, arrTy, TMConst, CoreAst.mkExpr(EArrayLit([]), arrTy, cur.span), cur.span),
								forLoop,
								SAssign(lhsExpr, null, arrIdent, expr.span)
							]);
						case _:
					}
				case _:
			}
		}
		var isSwitchLike = function(e:IrExpr):Bool {
			var u = e;
			while (true) {
				switch (u.kind) {
					case EMeta(_, inner): u = inner;
					case EBlock(items) if (items.length > 0): u = items[items.length - 1];
					case _: break;
				}
			}
			return switch (u.kind) {
				case ESwitch(_, _, _, _): true;
				case _: false;
			};
		};
		switch (cur.kind) {
			case EIf(cond, thenB, elseB) if (elseB != null && (isSwitchLike(thenB) || isSwitchLike(elseB))):
				var vTy = vDecl != null ? ctx.lowerType(vDecl.ty) : null;
				var targetLhs:IrExpr = origLhs != null ? origLhs : {
					kind: ELocal(vDecl),
					ty: cur.ty,
					floatRole: FRNone,
					useMode: UMNone,
					span: cur.span
				};
				var mkBranch = function(branch:IrExpr):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
					var assignExpr:IrExpr = {
						kind: EBinOp(BOAssign, targetLhs, branch),
						ty: branch.ty,
						floatRole: FRNone,
						useMode: UMNone,
						span: branch.span
					};
					var lifted = tryLowerVarSwitch(assignExpr, ctx);
					if (lifted != null) {
						return lifted;
					}
					return [lowerStmt(assignExpr, ctx)];
				};
				var ifStmt = SIf(ctx.lowerExpr(cond), mkBranch(thenB), mkBranch(elseB), cur.span);
				return withPrefix(vDecl != null
					? [SLocal(vDecl.name, vTy, TMVar, null, expr.span), ifStmt]
					: [ifStmt]);
			case _:
		}
		return switch (cur.kind) {
			case ESwitch(subj, cases, defaultBody, _):
				var vTy = vDecl != null ? inferSwitchVarType(vDecl, cases, defaultBody, ctx) : null;
				var targetExpr = vDecl != null
					? CoreAst.mkExpr(EIdent(vDecl.name), vTy, expr.span)
					: lhsExpr;
				var assignBody:IrExpr->Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = null;
				assignBody = function(body:IrExpr):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
					var b = body;
					while (true) {
						switch (b.kind) {
							case EMeta(_, inner): b = inner;
							case _: break;
						}
					}
					var stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
					switch (b.kind) {
						case EBlock(items) if (items.length > 0):
							var k = 0;
							while (k < items.length - 1) {
								var sub = lowerBlockStmts(items[k], ctx);
								for (ss in sub) stmts.push(ss);
								k = k + 1;
							}
							var last = items[items.length - 1];
							var tailStmts = assignBody(last);
							for (ts in tailStmts) stmts.push(ts);
						case EReturn(_) | EThrow(_) | EBreak | EContinue:
							stmts.push(lowerStmt(b, ctx));
						case ESwitch(_, _, _, _):
							var nestedLhs:IrExpr = origLhs != null ? origLhs : {
								kind: ELocal(vDecl),
								ty: b.ty,
								floatRole: FRNone,
								useMode: UMNone,
								span: b.span
							};
							var nestedAssign:IrExpr = {
								kind: EBinOp(BOAssign, nestedLhs, b),
								ty: b.ty,
								floatRole: FRNone,
								useMode: UMNone,
								span: b.span
							};
							var nested = tryLowerVarSwitch(nestedAssign, ctx);
							if (nested != null) {
								var ni = 0;
								while (ni < nested.length) {
									switch (nested[ni]) {
										case SLocal(name, _, _, _, _) if (vDecl != null && name == vDecl.name):
										case _: stmts.push(nested[ni]);
									}
									ni = ni + 1;
								}
							} else {
								stmts.push(SAssign(targetExpr, null, ctx.lowerExpr(b), b.span));
							}
						case _:
							stmts.push(SAssign(targetExpr, null, ctx.lowerExpr(b), b.span));
					}
					return stmts;
				};
				var loweredSubj = ctx.lowerExpr(subj);
				var defaultStmts:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = defaultBody != null
					? assignBody(defaultBody)
					: null;
				var isEnumIdx = switch (subj.kind) {
					case EEnumIndex(_): true;
					case _: false;
				};
				var enumTargetTy:Null<IrType> = switch (subj.kind) {
					case EEnumIndex(inner): inner.ty;
					case _: null;
				};
				var checkedEnumTy = enumTargetTy != null ? enumTargetTy : subj.ty;
				var isLoweredResult = switch (ctx.lowerType(checkedEnumTy)) {
					case TTyResult(_, _): true;
					case _: isStdResultIrType(checkedEnumTy);
				};
				var swStmt:TStmt<TsStmtExt, TsExprExt, TsTyExt> = if (isLoweredResult) {
					var okBody:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = null;
					var errBody:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = null;
					var rci = 0;
					while (rci < cases.length) {
						var c = cases[rci];
						var bs = assignBody(c.body);
						if (c.values.length == 0) {
							defaultStmts = bs;
						} else {
							var rvi = 0;
							while (rvi < c.values.length) {
								var v = c.values[rvi];
								var iv = switch (v.kind) {
									case EEnumIndex(ev): ev;
									case _: v;
								};
								var isOk:Null<Bool> = switch (iv.kind) {
									case EConst(ICInt(0)): true;
									case EConst(ICInt(1)): false;
									case _:
										var tg = extractEnumTag(iv);
										if (tg == "Ok") true else if (tg == "Err") false else null;
								};
								if (isOk == true) {
									okBody = bs;
								} else if (isOk == false) {
									errBody = bs;
								} else {
									defaultStmts = bs;
								}
								rvi = rvi + 1;
							}
						}
						rci = rci + 1;
					}
					var resSubj = switch (subj.kind) {
						case EEnumIndex(inner): ctx.lowerExpr(inner);
						case _: loweredSubj;
					};
					var okCheck = CoreAst.mkExpr(EField(resSubj, "ok"), CoreAst.boolType(), cur.span);
					if (okBody != null && errBody != null) {
						SIf(okCheck, okBody, errBody, cur.span);
					} else if (okBody != null) {
						SIf(okCheck, okBody, defaultStmts, cur.span);
					} else if (errBody != null) {
						var notOk = CoreAst.mkExpr(EUnary(TUNot, okCheck), CoreAst.boolType(), cur.span);
						SIf(notOk, errBody, defaultStmts, cur.span);
					} else if (defaultStmts != null) {
						SBlock(defaultStmts, cur.span);
					} else {
						SBlock([], cur.span);
					}
				} else if (isEnumSubject(subj.ty) || isEnumIdx) {
					var tagCases:Array<{tag:String, body:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>}> = [];
					var nullCaseStmts:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = null;
					var ci = 0;
					while (ci < cases.length) {
						var c = cases[ci];
						var bs = assignBody(c.body);
						if (c.values.length == 0) {
							defaultStmts = bs;
						} else {
							var vi = 0;
							while (vi < c.values.length) {
								var val = c.values[vi];
								var innerVal = switch (val.kind) {
									case EEnumIndex(ev): ev;
									case _: val;
								};
								var isNullCase = switch (innerVal.kind) {
									case EConst(ICNull): true;
									case _: false;
								};
								var isWild = switch (innerVal.kind) {
									case ELocal(lv): lv.name == "_" || (enumTargetTy != null && !isEnumCtorName(ctx.view, enumTargetTy, lv.name));
									case _: false;
								};
								if (isNullCase) {
									nullCaseStmts = bs;
								} else if (isWild) {
									defaultStmts = bs;
								} else {
									var resolvedTy = enumTargetTy != null ? enumTargetTy : subj.ty;
									var tag:String = switch (innerVal.kind) {
										case EConst(ICInt(idx)):
											var cn = resolveEnumCtorNameByIndex(ctx.view, resolvedTy, idx);
											cn != null ? cn : Std.string(idx);
										case _:
											extractEnumTag(innerVal);
									};
									if (tag == "") {
										defaultStmts = bs;
									} else {
										var armBs = c.values.length > 1
											? assignBody(rewriteOrCaseBodyForTag(c.body, tag, null, null, extractSwitchSubjectId(subj)))
											: bs;
										tagCases.push({tag: tag, body: armBs});
									}
								}
								vi = vi + 1;
							}
						}
						ci = ci + 1;
					}
					var tagSubj = switch (subj.kind) {
						case EEnumIndex(inner): ctx.lowerExpr(inner);
						case _: loweredSubj;
					};
					var optTy = switch (subj.kind) {
						case EEnumIndex(inner): inner.ty;
						case _: subj.ty;
					};
					var isOptTag = switch (optTy) {
						case TEnum(en, _): en == "Option" || en == "std.Option";
						case TNull(TEnum(en, _)): en == "Option" || en == "std.Option";
						case _: false;
					};
					if (isOptTag) {
						var someB:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = null;
						var noneB:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = null;
						for (tc in tagCases) {
							if (tc.tag == "Some" || tc.tag == "0") someB = tc.body;
							else if (tc.tag == "None" || tc.tag == "1") noneB = tc.body;
						}
						if (noneB == null && nullCaseStmts != null) {
							noneB = nullCaseStmts;
						}
						var optSpan = subj.span;
						var someChk = CoreAst.mkExpr(EBinary(TBNotEq, tagSubj, CoreAst.mkExpr(ELit(TLNull), TTyExt(TTUnknown), optSpan)), CoreAst.boolType(), optSpan);
						if (someB != null && noneB != null) {
							SIf(someChk, someB, noneB, optSpan);
						} else if (someB != null) {
							SIf(someChk, someB, defaultStmts, optSpan);
						} else if (noneB != null) {
							var noneChk = CoreAst.mkExpr(EBinary(TBEq, tagSubj, CoreAst.mkExpr(ELit(TLNull), TTyExt(TTUnknown), optSpan)), CoreAst.boolType(), optSpan);
							SIf(noneChk, noneB, defaultStmts, optSpan);
						} else if (defaultStmts != null) {
							SBlock(defaultStmts, optSpan);
						} else {
							SBlock([], optSpan);
						}
					} else {
						var isNullableEnum = switch (optTy) {
							case TNull(_): true;
							case TAbstract("Null" | "StdTypes.Null", _, _): true;
							case _: false;
						};
						var swNode = SExt(TSTaggedUnionSwitch(tagSubj, "tag", tagCases, defaultStmts));
						if (isNullableEnum || nullCaseStmts != null) {
							var notNullChk = CoreAst.mkExpr(
								EBinary(TBNotEq, tagSubj, CoreAst.mkExpr(ELit(TLNull), TTyExt(TTUnknown), subj.span)),
								CoreAst.boolType(),
								subj.span
							);
							SIf(notNullChk, [swNode], nullCaseStmts != null ? nullCaseStmts : defaultStmts, subj.span);
						} else {
							swNode;
						}
					}
				} else {
					var arms:Array<TSwitchArm<TsStmtExt, TsExprExt, TsTyExt>> = [];
					var ai = 0;
					while (ai < cases.length) {
						var c = cases[ai];
						var bs = assignBody(c.body);
						if (c.values.length == 0) {
							defaultStmts = bs;
						} else {
							var vi = 0;
							while (vi < c.values.length) {
								var v = c.values[vi];
								var isWild = switch (v.kind) {
									case ELocal(lv): lv.name == "_";
									case _: false;
								};
								if (isWild) {
									defaultStmts = bs;
								} else {
									arms.push({pattern: PLit(ctx.lowerExpr(v)), guard: null, body: bs});
								}
								vi = vi + 1;
							}
						}
						ai = ai + 1;
					}
					SSwitch(loweredSubj, arms, defaultStmts, cur.span);
				};
				if (vDecl != null) {
					withPrefix([SLocal(vDecl.name, vTy, TMVar, null, expr.span), swStmt]);
				} else {
					withPrefix([swStmt]);
				}
			case _:
				null;
		};
	}

	static function containsAnyTypeParam(ty:TType<TsTyExt>):Bool {
		return switch (ty) {
			case TTyParam(_): true;
			case TTyNullable(inner) | TTyArray(inner, _): containsAnyTypeParam(inner);
			case TTyNamed(_, _, args) | TTyTuple(args):
				var i = 0;
				while (i < args.length) {
					if (containsAnyTypeParam(args[i])) return true;
					i = i + 1;
				}
				false;
			case TTyFn(params, ret):
				var i = 0;
				while (i < params.length) {
					if (containsAnyTypeParam(params[i].ty)) return true;
					i = i + 1;
				}
				containsAnyTypeParam(ret);
			case TTyResult(ok, err):
				containsAnyTypeParam(ok) || containsAnyTypeParam(err);
			case TTyExt(et):
				switch (et) {
					case TTUnion(members):
						var i = 0;
						while (i < members.length) {
							if (containsAnyTypeParam(members[i])) return true;
							i = i + 1;
						}
						false;
					case _: false;
				}
			case _: false;
		};
	}

	static var widenedArrayLocals:haxe.ds.StringMap<Bool> = new haxe.ds.StringMap<Bool>();

	static function findCommonElemInterface(
		elems:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>>,
		declaredShort:String,
		ctx:TsLowerCtx
	):Null<TType<TsTyExt>> {
		var hasDifferent = false;
		var commonFullNames:Null<Array<String>> = null;
		var commonTypes:haxe.ds.StringMap<TType<TsTyExt>> = new haxe.ds.StringMap<TType<TsTyExt>>();
		for (el in elems) {
			var fullName = switch (el.ty) {
				case TTyNamed(fn, sn, _):
					if (sn != declaredShort) hasDifferent = true;
					fn;
				case _:
					return null;
			};
			var cls = ctx.view.getClass(fullName);
			if (cls == null) return null;
			var ifaces:Array<String> = [];
			for (ifaceTy in cls.interfaces) {
				var lt = ctx.lowerType(ifaceTy);
				switch (lt) {
					case TTyNamed(ifn, _, _):
						ifaces.push(ifn);
						if (!commonTypes.exists(ifn)) commonTypes.set(ifn, lt);
					case _:
				}
			}
			if (commonFullNames == null) {
				commonFullNames = ifaces;
			} else {
				var next:Array<String> = [];
				for (c in commonFullNames) {
					if (ifaces.indexOf(c) >= 0) next.push(c);
				}
				commonFullNames = next;
			}
		}
		if (!hasDifferent || commonFullNames == null || commonFullNames.length == 0) {
			return null;
		}
		return commonTypes.get(commonFullNames[0]);
	}

	static function exprCanBeNull(expr:IrExpr):Bool {
		return switch (expr.kind) {
			case EConst(ICNull): true;
			case EMeta(_, inner): exprCanBeNull(inner);
			case EIf(_, thenB, elseB):
				exprCanBeNull(thenB) || (elseB != null && exprCanBeNull(elseB));
			case _: false;
		};
	}

	public static function lowerVar(
		v:IrVar,
		init:Null<IrExpr>,
		span:IrSpan,
		ctx:TsLowerCtx
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
		var loweredTy:Null<TType<TsTyExt>> = ctx.lowerType(v.ty);
		var loweredInit:Null<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = init != null ? ctx.lowerExpr(init) : null;
		if (loweredInit != null && TsLowerExpr.isFloat32(v.ty, v.floatRole)) {
			loweredInit = TsLowerExpr.maybeWrapFround(loweredInit, loweredInit.ty, span);
		}
		if (!v.isInout && TsLowerExpr.isInoutLocal(v.name)) {
			TsLowerExpr.shadowInoutName(v.name);
		}
		if (loweredTy != null && loweredInit != null) {
			var keepForEmptyArr = switch (init.kind) {
				case EArrayDecl(elems) if (elems.length == 0): true;
				case _: false;
			};
			if (containsAnyTypeParam(loweredTy) && !keepForEmptyArr) {
				loweredTy = null;
			} else if (!containsAnyTypeParam(loweredTy)) switch (loweredTy) {
				case TTyExt(TTUnknown):
					switch (loweredInit.kind) {
						case ECall(TCTFreeFunc("boringArgs", _), _):
							loweredTy = TTyArray(CoreAst.stringType(), false);
						case ECall(TCTMethod(_, "split"), _):
							loweredTy = TTyArray(CoreAst.stringType(), false);
						case ECall(TCTMethod(_, "indexOf" | "lastIndexOf"), _):
							loweredTy = CoreAst.int32Type();
						case _:
							loweredTy = null;
					}
				case TTyScalar(TSVoid) | TTyExt(TTVoid):
					loweredTy = null;
				case _:
			}
		}
		var varName = (v.name == "this" && TsLowerExpr.getEscapeThis()) ? "_this" : v.name;
		if (loweredTy != null) {
			switch (loweredTy) {
				case TTyNullable(TTyFn(_, _)):
					TsLowerExpr.markWidenedLocal(varName);
				case _:
			}
		}
		if (loweredTy != null && init != null) {
			var unwrappedInit = init;
			while (true) {
				switch (unwrappedInit.kind) {
					case EMeta(_, inner): unwrappedInit = inner;
					case _: break;
				}
			}
			switch (unwrappedInit.kind) {
				case ETypeExpr(_):
					loweredTy = null;
				case _:
			}
		}
		if (loweredTy != null && init != null) {
			if (exprCanBeNull(init) || isIrExprNullable(init)) {
				switch (loweredTy) {
					case TTyNullable(_) | TTyExt(TTUnknown) | TTyScalar(TSVoid):
					case _:
						loweredTy = CoreAst.nullableType(loweredTy);
						TsLowerExpr.markWidenedLocal(varName);
				}
			}
		}
		if (loweredTy != null && loweredInit != null) {
			switch (loweredTy) {
				case TTyNamed(fullName, "SortedMapTable", params):
					switch (loweredInit.kind) {
						case ECall(TCTNew("SortedMap", _), _):
							loweredTy = TTyNamed(fullName, "SortedMap", params);
						case _:
					}
				case TTyArray(TTyNamed(_, elemShort, _), ro):
					switch (loweredInit.kind) {
						case EArrayLit(elems) if (elems.length >= 2):
							var commonIface = findCommonElemInterface(elems, elemShort, ctx);
							if (commonIface != null) {
								loweredTy = TTyArray(commonIface, ro);
								widenedArrayLocals.set(varName, true);
							}
						case _:
					}
				case _:
			}
		}
		if (loweredTy != null && loweredInit != null) {
			var unwrappedInit = switch (loweredInit.kind) {
				case EExt(TENonNullAssert(inner)): inner;
				case EExt(TENullishCoalesce(inner, {kind: ELit(TLNull)})): inner;
				case _: loweredInit;
			};
			switch (unwrappedInit.kind) {
				case EIndex(recv, _):
					switch (recv.kind) {
						case EIdent(an) if (widenedArrayLocals.exists(an)):
							loweredTy = null;
						case _:
					}
				case _:
			}
		}
		if (loweredTy != null && loweredInit != null && init != null) {
			switch (loweredTy) {
				case TTyArray(_, true):
					var srcIsMutableArr = switch (init.ty) {
						case TClass(fn, _): fn == "Array" || fn == "std.Array";
						case TAbstract(fn, _, _): fn == "Array" || fn == "std.Array";
						case _: false;
					};
					if (srcIsMutableArr) {
						loweredInit = CoreAst.mkExpr(ECall(TCTFreeFunc("boringDeepFreeze", null), [loweredInit]), loweredTy, span);
					}
				case _:
			}
		}
		// Emit as `let` (`TMVar`) so TsAstPasses.inferConstStmts promotes only
		// never-reassigned initialized locals to `const`.
		return SLocal(varName, loweredTy, TMVar, loweredInit, span);
	}

	public static function lowerIf(
		cond:IrExpr,
		thenBranch:IrExpr,
		elseBranch:Null<IrExpr>,
		span:IrSpan,
		ctx:TsLowerCtx
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
		var loweredCond = ctx.lowerExpr(cond);
		var thenStmts = lowerBlockStmts(thenBranch, ctx);
		var elseStmts:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = elseBranch != null
			? lowerBlockStmts(elseBranch, ctx)
			: null;
		return SIf(loweredCond, thenStmts, elseStmts, span);
	}

	static var loopLabelCounter:Int = 0;

	static function hasSwitchBreak(stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>, inSwitch:Bool):Bool {
		var i = 0;
		while (i < stmts.length) {
			switch (stmts[i]) {
				case SBreak(_):
					if (inSwitch) return true;
				case SBlock(inner, _):
					if (hasSwitchBreak(inner, inSwitch)) return true;
				case SIf(_, t, e, _):
					if (hasSwitchBreak(t, inSwitch)) return true;
					if (e != null && hasSwitchBreak(e, inSwitch)) return true;
				case SSwitch(_, arms, def, _):
					for (a in arms) {
						if (hasSwitchBreak(a.body, true)) return true;
					}
					if (def != null && hasSwitchBreak(def, true)) return true;
				case SExt(TSTaggedUnionSwitch(_, _, cases, def)):
					for (c in cases) {
						if (hasSwitchBreak(c.body, true)) return true;
					}
					if (def != null && hasSwitchBreak(def, true)) return true;
				case STryCatch(tb, _, _, cb, fb, _):
					if (hasSwitchBreak(tb, inSwitch)) return true;
					if (hasSwitchBreak(cb, inSwitch)) return true;
					if (fb != null && hasSwitchBreak(fb, inSwitch)) return true;
				case _:
			}
			i = i + 1;
		}
		return false;
	}

	static function rewriteSwitchBreaks(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		label:String,
		inSwitch:Bool
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		var out:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var i = 0;
		while (i < stmts.length) {
			var s = stmts[i];
			switch (s) {
				case SBreak(_):
					out.push(inSwitch ? SExt(TSLabeledBreak(label)) : s);
				case SBlock(inner, sp):
					out.push(SBlock(rewriteSwitchBreaks(inner, label, inSwitch), sp));
				case SIf(cond, t, e, sp):
					out.push(SIf(
						cond,
						rewriteSwitchBreaks(t, label, inSwitch),
						e != null ? rewriteSwitchBreaks(e, label, inSwitch) : null,
						sp
					));
				case SSwitch(subj, arms, def, sp):
					var newArms:Array<TSwitchArm<TsStmtExt, TsExprExt, TsTyExt>> = [];
					for (a in arms) {
						newArms.push({pattern: a.pattern, guard: a.guard, body: rewriteSwitchBreaks(a.body, label, true)});
					}
					out.push(SSwitch(subj, newArms, def != null ? rewriteSwitchBreaks(def, label, true) : null, sp));
				case SExt(TSTaggedUnionSwitch(subj, tagField, cases, def)):
					var newCases:Array<{tag:String, body:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>}> = [];
					for (c in cases) {
						newCases.push({tag: c.tag, body: rewriteSwitchBreaks(c.body, label, true)});
					}
					out.push(SExt(TSTaggedUnionSwitch(subj, tagField, newCases, def != null ? rewriteSwitchBreaks(def, label, true) : null)));
				case STryCatch(tb, en, et, cb, fb, sp):
					out.push(STryCatch(
						rewriteSwitchBreaks(tb, label, inSwitch),
						en,
						et,
						rewriteSwitchBreaks(cb, label, inSwitch),
						fb != null ? rewriteSwitchBreaks(fb, label, inSwitch) : null,
						sp
					));
				case _:
					out.push(s);
			}
			i = i + 1;
		}
		return out;
	}

	public static function lowerWhile(
		cond:IrExpr,
		body:IrExpr,
		isDoWhile:Bool,
		span:IrSpan,
		ctx:TsLowerCtx
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
		if (!isDoWhile) {
			var iterTarget:Null<IrExpr> = unwrapIteratorCallTarget(cond);
			if (iterTarget != null) {
				var forOfParts = unwrapIteratorForOfBody(body);
				if (forOfParts != null) {
					var loweredIter = ctx.lowerExpr(iterTarget);
					var restStmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
					var ri = 0;
					while (ri < forOfParts.rest.length) {
						if (ri == 0 && forOfParts.rest.length == 1) {
							for (s in lowerBlockStmts(forOfParts.rest[ri], ctx)) {
								restStmts.push(s);
							}
						} else {
							restStmts.push(lowerStmt(forOfParts.rest[ri], ctx));
						}
						ri = ri + 1;
					}
					if (hasSwitchBreak(restStmts, false)) {
						var label = "_loop_" + Std.string(loopLabelCounter);
						loopLabelCounter = loopLabelCounter + 1;
						var rewritten = rewriteSwitchBreaks(restStmts, label, false);
						return SExt(TSLabeledLoop(label, SExt(TSForOf(forOfParts.varName, loweredIter, rewritten))));
					}
					return SExt(TSForOf(forOfParts.varName, loweredIter, restStmts));
				}
			}
		}
		var loweredCond = ctx.lowerExpr(cond);
		var bodyStmts = lowerBlockStmts(body, ctx);
		if (hasSwitchBreak(bodyStmts, false)) {
			var label = "_loop_" + Std.string(loopLabelCounter);
			loopLabelCounter = loopLabelCounter + 1;
			var rewritten = rewriteSwitchBreaks(bodyStmts, label, false);
			var loop = isDoWhile ? SDoWhile(rewritten, loweredCond, span) : SWhile(loweredCond, rewritten, span);
			return SExt(TSLabeledLoop(label, loop));
		}
		if (isDoWhile) {
			return SDoWhile(bodyStmts, loweredCond, span);
		}
		return SWhile(loweredCond, bodyStmts, span);
	}

	static function unwrapIteratorCallTarget(expr:IrExpr):Null<IrExpr> {
		return switch (expr.kind) {
			case EMeta(_, inner):
				unwrapIteratorCallTarget(inner);
			case ECall(callee, args) if (args.length == 0):
				var innerCallee = callee;
				while (true) {
					switch (innerCallee.kind) {
						case EMeta(_, inner): innerCallee = inner;
						case _: break;
					}
				}
				switch (innerCallee.kind) {
					case EField(target, "iterator", false): target;
					case EField(_, "keys" | "values", false): expr;
					case _:
						switch (expr.ty) {
							case TClass("Iterator", _): expr;
							case _: null;
						}
				}
			case ELocal(_):
				switch (expr.ty) {
					case TClass("Iterator", _): expr;
					case _: null;
				}
			case _: null;
		};
	}

	static function unwrapIteratorForOfBody(body:IrExpr):Null<{varName:String, rest:Array<IrExpr>}> {
		return switch (body.kind) {
			case EMeta(_, inner):
				unwrapIteratorForOfBody(inner);
			case EBlock(stmts) if (stmts.length >= 2):
				switch (stmts[0].kind) {
					case EVar(v, null):
						var rest:Array<IrExpr> = [];
						var i = 1;
						while (i < stmts.length) {
							rest.push(stmts[i]);
							i = i + 1;
						}
						{varName: v.name, rest: rest};
					case _: null;
				}
			case _: null;
		};
	}

	public static function lowerRangeFor(
		iterVar:IrVar,
		startExpr:IrExpr,
		endExpr:IrExpr,
		body:IrExpr,
		span:IrSpan,
		ctx:TsLowerCtx
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
		var start = ctx.lowerExpr(startExpr);
		var end = ctx.lowerExpr(endExpr);
		var bodyStmts = lowerBlockStmts(body, ctx);
		if (hasSwitchBreak(bodyStmts, false)) {
			var label = "_loop_" + Std.string(loopLabelCounter);
			loopLabelCounter = loopLabelCounter + 1;
			var rewritten = rewriteSwitchBreaks(bodyStmts, label, false);
			return SExt(TSLabeledLoop(label, SForRange(iterVar.name, start, end, false, rewritten, span)));
		}
		return SForRange(iterVar.name, start, end, false, bodyStmts, span);
	}

	public static function lowerForOf(
		itemName:String,
		iter:IrExpr,
		body:IrExpr,
		useExt:Bool,
		span:IrSpan,
		ctx:TsLowerCtx
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
		var loweredIter = ctx.lowerExpr(iter);
		var bodyStmts = lowerBlockStmts(body, ctx);
		if (useExt) {
			return SExt(TSForOf(itemName, loweredIter, bodyStmts));
		}
		return SForIter(itemName, loweredIter, bodyStmts, span);
	}

	public static function lowerSwitch(
		subject:IrExpr,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		isExhaustive:Bool,
		span:IrSpan,
		ctx:TsLowerCtx
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
		var loweredSubject = ctx.lowerExpr(subject);
		var defaultStmts:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = defaultBody != null
			? lowerBlockStmts(defaultBody, ctx)
			: null;

		var isEnumIndexSubj = switch (subject.kind) {
			case EEnumIndex(_): true;
			case _: false;
		};
		var enumTargetTy:Null<IrType> = switch (subject.kind) {
			case EEnumIndex(inner): inner.ty;
			case _: null;
		};
		var checkedEnumTy = enumTargetTy != null ? enumTargetTy : subject.ty;
		var isLoweredResult = switch (ctx.lowerType(checkedEnumTy)) {
			case TTyResult(_, _): true;
			case TTyNamed(_, ln, _): ln == "BoringResult" || ln == "Result";
			case _: isStdResultIrType(checkedEnumTy);
		};
		if (isLoweredResult) {
			var okBody:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = null;
			var errBody:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = null;
			var rci = 0;
			while (rci < cases.length) {
				var c = cases[rci];
				var b = lowerBlockStmts(c.body, ctx);
				if (c.values.length == 0) {
					defaultStmts = b;
				} else {
					var rvi = 0;
					while (rvi < c.values.length) {
						var v = c.values[rvi];
						var innerVal = switch (v.kind) {
							case EEnumIndex(ev): ev;
							case _: v;
						};
						var isOk:Null<Bool> = switch (innerVal.kind) {
							case EConst(ICInt(0)): true;
							case EConst(ICInt(1)): false;
							case _:
								var tg = extractEnumTag(innerVal);
								if (tg == "Ok") true else if (tg == "Err") false else null;
						};
						if (isOk == true) {
							okBody = b;
						} else if (isOk == false) {
							errBody = b;
						} else {
							defaultStmts = b;
						}
						rvi = rvi + 1;
					}
				}
				rci = rci + 1;
			}
			var resSubj = switch (subject.kind) {
				case EEnumIndex(inner): ctx.lowerExpr(inner);
				case _: loweredSubject;
			};
			var okCheck = CoreAst.mkExpr(EField(resSubj, "ok"), CoreAst.boolType(), span);
			if (okBody != null && errBody != null) {
				return SIf(okCheck, okBody, errBody, span);
			}
			if (okBody != null) {
				return SIf(okCheck, okBody, defaultStmts, span);
			}
			if (errBody != null) {
				var notOk = CoreAst.mkExpr(EUnary(TUNot, okCheck), CoreAst.boolType(), span);
				return SIf(notOk, errBody, defaultStmts, span);
			}
			if (defaultStmts != null) {
				return SBlock(defaultStmts, span);
			}
		}
		if (isEnumSubject(subject.ty) || isEnumIndexSubj) {
			var tagCases:Array<{tag:String, body:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>}> = [];
			var nullCaseStmts:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = null;
			var ci = 0;
			while (ci < cases.length) {
				var c = cases[ci];
				var bodyStmts = lowerBlockStmts(c.body, ctx);
				if (c.values.length == 0) {
					defaultStmts = bodyStmts;
				} else {
					var vi = 0;
					while (vi < c.values.length) {
						var v = c.values[vi];
						var innerVal = switch (v.kind) {
							case EEnumIndex(ev): ev;
							case _: v;
						};
						var isNullCase = switch (innerVal.kind) {
							case EConst(ICNull): true;
							case _: false;
						};
						var isWildcard = switch (innerVal.kind) {
							case ELocal(lv): lv.name == "_" || (enumTargetTy != null && !isEnumCtorName(ctx.view, enumTargetTy, lv.name));
							case _: false;
						};
						if (isNullCase) {
							nullCaseStmts = bodyStmts;
						} else if (isWildcard) {
							defaultStmts = bodyStmts;
						} else {
							var tag:String = if (isEnumIndexSubj && enumTargetTy != null) {
								switch (innerVal.kind) {
									case EConst(ICInt(idx)):
										var ctorName = resolveEnumCtorNameByIndex(ctx.view, enumTargetTy, idx);
										ctorName != null ? ctorName : Std.string(idx);
									case _:
										extractEnumTag(innerVal);
								}
							} else {
								extractEnumTag(innerVal);
							};
							if (tag == "") {
								defaultStmts = bodyStmts;
							} else {
								var armStmts = c.values.length > 1
									? lowerBlockStmts(rewriteOrCaseBodyForTag(c.body, tag, null, null, extractSwitchSubjectId(subject)), ctx)
									: bodyStmts;
								tagCases.push({tag: tag, body: armStmts});
							}
						}
						vi = vi + 1;
					}
				}
				ci = ci + 1;
			}
			var tagSubj = switch (subject.kind) {
				case EEnumIndex(inner): ctx.lowerExpr(inner);
				case _: loweredSubject;
			};
			var optTy = switch (subject.kind) {
				case EEnumIndex(inner): inner.ty;
				case _: subject.ty;
			};
			var isOptTag = switch (optTy) {
				case TEnum(en, _): en == "Option" || en == "std.Option";
				case TNull(TEnum(en, _)): en == "Option" || en == "std.Option";
				case _: false;
			};
			if (isOptTag) {
				var someB:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = null;
				var noneB:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = null;
				for (tc in tagCases) {
					if (tc.tag == "Some" || tc.tag == "0") someB = tc.body;
					else if (tc.tag == "None" || tc.tag == "1") noneB = tc.body;
				}
				if (noneB == null && nullCaseStmts != null) {
					noneB = nullCaseStmts;
				}
				var someChk = CoreAst.mkExpr(EBinary(TBNotEq, tagSubj, CoreAst.mkExpr(ELit(TLNull), TTyExt(TTUnknown), span)), CoreAst.boolType(), span);
				if (someB != null && noneB != null) {
					return SIf(someChk, someB, noneB, span);
				} else if (someB != null) {
					return SIf(someChk, someB, defaultStmts, span);
				} else if (noneB != null) {
					var noneChk = CoreAst.mkExpr(EBinary(TBEq, tagSubj, CoreAst.mkExpr(ELit(TLNull), TTyExt(TTUnknown), span)), CoreAst.boolType(), span);
					return SIf(noneChk, noneB, defaultStmts, span);
				} else if (defaultStmts != null) {
					return SBlock(defaultStmts, span);
				} else {
					return SBlock([], span);
				}
			}
			var isNullEnum = switch (subject.kind) {
				case EEnumIndex(inner):
					switch (inner.ty) {
						case TNull(_): true;
						case _: false;
					}
				case _:
					switch (subject.ty) {
						case TNull(_): true;
						case _: false;
					}
			};
			if (isNullEnum) {
				if (nullCaseStmts != null) {
					var notNullChk = CoreAst.mkExpr(
						EBinary(TBNotEq, tagSubj, CoreAst.mkExpr(ELit(TLNull), TTyExt(TTUnknown), span)),
						CoreAst.boolType(),
						span
					);
					var swNode = SExt(TSTaggedUnionSwitch(tagSubj, "tag", tagCases, defaultStmts));
					return SIf(notNullChk, [swNode], nullCaseStmts, span);
				}
				var optSubj = CoreAst.mkExpr(EExt(TEOptionalChain(tagSubj, "tag")), TTyExt(TTUnknown), span);
				var nullArms:Array<TSwitchArm<TsStmtExt, TsExprExt, TsTyExt>> = [];
				var nci = 0;
				while (nci < tagCases.length) {
					nullArms.push({
						pattern: PLit(CoreAst.mkExpr(ELit(TLString(tagCases[nci].tag)), CoreAst.stringType(), span)),
						guard: null,
						body: tagCases[nci].body
					});
					nci = nci + 1;
				}
				return SSwitch(optSubj, nullArms, defaultStmts, span);
			}
			var swNode = SExt(TSTaggedUnionSwitch(tagSubj, "tag", tagCases, defaultStmts));
			if (nullCaseStmts != null) {
				var notNullChk = CoreAst.mkExpr(
					EBinary(TBNotEq, tagSubj, CoreAst.mkExpr(ELit(TLNull), TTyExt(TTUnknown), span)),
					CoreAst.boolType(),
					span
				);
				return SIf(notNullChk, [swNode], nullCaseStmts, span);
			}
			return swNode;
		}

		var arms:Array<TSwitchArm<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var ai = 0;
		while (ai < cases.length) {
			var c = cases[ai];
			var bodyStmts = lowerBlockStmts(c.body, ctx);
			if (c.values.length == 0) {
				defaultStmts = bodyStmts;
			} else {
				var vi = 0;
				while (vi < c.values.length) {
					var v = c.values[vi];
					var isWild = switch (v.kind) {
						case ELocal(lv): lv.name == "_";
						case _: false;
					};
					if (isWild) {
						defaultStmts = bodyStmts;
					} else {
						var valExpr = ctx.lowerExpr(v);
						arms.push({pattern: PLit(valExpr), guard: null, body: bodyStmts});
					}
					vi = vi + 1;
				}
			}
			ai = ai + 1;
		}
		return SSwitch(loweredSubject, arms, defaultStmts, span);
	}

	public static function lowerTry(
		body:IrExpr,
		catches:Array<IrCatch>,
		span:IrSpan,
		ctx:TsLowerCtx
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
		var tryStmts = lowerBlockStmts(body, ctx);
		if (catches.length == 0) {
			return SBlock(tryStmts, span);
		}
		if (catches.length == 1) {
			var firstCatch = catches[0];
			var catchStmts = lowerBlockStmts(firstCatch.body, ctx);
			var catchVar = firstCatch.local;
			var isStringCatch = switch (catchVar.ty) {
				case TString: true;
				case TClass(fn, _): fn == "String";
				case _: false;
			};
			if (isStringCatch) {
				var rawName = "__raw_" + catchVar.name;
				var rawIdent = CoreAst.mkExpr(EIdent(rawName), TTyExt(TTUnknown), span);
				var coerced = CoreAst.mkExpr(ECall(TCTFreeFunc("String", null), [rawIdent]), CoreAst.stringType(), span);
				catchStmts.unshift(SLocal(catchVar.name, CoreAst.stringType(), TMConst, coerced, span));
				return STryCatch(tryStmts, rawName, null, catchStmts, null, span);
			}
			return STryCatch(tryStmts, catchVar.name, null, catchStmts, null, span);
		}
		var errName = "__catch_err";
		var errIdent = CoreAst.mkExpr(EIdent(errName), TTyExt(TTUnknown), span);
		var tail:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [SThrow(errIdent, span)];
		var ci = catches.length - 1;
		while (ci >= 0) {
			var c = catches[ci];
			var cVar = c.local;
			var cStmts = lowerBlockStmts(c.body, ctx);
			var cond:Null<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = switch (cVar.ty) {
				case TString:
					var typeofE = CoreAst.mkExpr(EExt(TETypeof(errIdent)), CoreAst.stringType(), span);
					cStmts.unshift(SLocal(cVar.name, CoreAst.stringType(), TMConst, CoreAst.mkExpr(ECall(TCTFreeFunc("String", null), [errIdent]), CoreAst.stringType(), span), span));
					CoreAst.mkExpr(EExt(TEStrictEq(typeofE, CoreAst.mkExpr(ELit(TLString("string")), CoreAst.stringType(), span), false)), CoreAst.boolType(), span);
				case TClass(fn, _) if (fn == "String"):
					var typeofE = CoreAst.mkExpr(EExt(TETypeof(errIdent)), CoreAst.stringType(), span);
					cStmts.unshift(SLocal(cVar.name, CoreAst.stringType(), TMConst, CoreAst.mkExpr(ECall(TCTFreeFunc("String", null), [errIdent]), CoreAst.stringType(), span), span));
					CoreAst.mkExpr(EExt(TEStrictEq(typeofE, CoreAst.mkExpr(ELit(TLString("string")), CoreAst.stringType(), span), false)), CoreAst.boolType(), span);
				case TClass(fn, _):
					var shortName = fn.indexOf(".") >= 0 ? fn.substr(fn.lastIndexOf(".") + 1) : fn;
					cStmts.unshift(SLocal(cVar.name, ctx.lowerType(cVar.ty), TMConst, errIdent, span));
					if (shortName == "Dynamic" || shortName == "Any" || shortName == "Exception") {
						null;
					} else {
						CoreAst.mkExpr(EExt(TEInstanceOf(errIdent, CoreAst.mkExpr(EIdent(shortName), TTyExt(TTUnknown), span))), CoreAst.boolType(), span);
					}
				case _:
					cStmts.unshift(SLocal(cVar.name, ctx.lowerType(cVar.ty), TMConst, errIdent, span));
					null;
			};
			if (cond == null) {
				tail = cStmts;
			} else {
				tail = [SIf(cond, cStmts, tail, span)];
			}
			ci = ci - 1;
		}
		return STryCatch(tryStmts, errName, null, tail, null, span);
	}

	public static function lowerFunctionExpr(
		func:IrFunc,
		ty:IrType,
		span:IrSpan,
		ctx:TsLowerCtx
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		var params = lowerParams(func.args, ctx);
		var retType = ctx.lowerType(func.retTy);
		var prevRetType = activeRetType;
		var prevRetIrType = activeRetIrType;
		var prevInoutNames = TsLowerExpr.getInoutLocals();
		var prevInoutIds = TsLowerExpr.getInoutIds();
		var prevShadowed = TsLowerExpr.getShadowedInoutNames();
		var paramNames:Array<String> = [];
		var nextInoutNames:Array<String> = [];
		var nextInoutIds:Array<Int> = prevInoutIds.copy();
		var nextShadowed:Array<String> = prevShadowed.copy();
		var pi = 0;
		while (pi < func.args.length) {
			paramNames.push(func.args[pi].name);
			pi = pi + 1;
		}
		var ki = 0;
		while (ki < prevInoutNames.length) {
			if (paramNames.indexOf(prevInoutNames[ki]) < 0) {
				nextInoutNames.push(prevInoutNames[ki]);
			}
			ki = ki + 1;
		}
		var si = 0;
		while (si < func.args.length) {
			var fa = func.args[si];
			if (fa.isInout) {
				nextInoutNames.push(fa.name);
				nextInoutIds.push(fa.id);
				nextShadowed.remove(fa.name);
			} else if (nextShadowed.indexOf(fa.name) < 0) {
				nextShadowed.push(fa.name);
			}
			si = si + 1;
		}
		activeRetType = retType;
		activeRetIrType = func.retTy;
		TsLowerExpr.setInoutLocals(nextInoutNames);
		TsLowerExpr.setInoutIds(nextInoutIds);
		TsLowerExpr.setShadowedInoutNames(nextShadowed);
		var bodyStmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = func.body != null
			? lowerBlockStmts(func.body, ctx)
			: [];
		if (bodyStmts.length >= 2 && func.args.length > 0) {
			var pNames:Array<String> = [for (fa in func.args) fa.name];
			bodyStmts = rewriteChainedCoalescingParams(bodyStmts, pNames);
		}
		activeRetType = prevRetType;
		activeRetIrType = prevRetIrType;
		TsLowerExpr.setInoutLocals(prevInoutNames);
		TsLowerExpr.setInoutIds(prevInoutIds);
		TsLowerExpr.setShadowedInoutNames(prevShadowed);
		var loweredTy = ctx.lowerType(ty);
		return CoreAst.mkExpr(ELambda(params, retType, TLBBlock(bodyStmts)), loweredTy, span);
	}

	static function lowerField(
		field:IrField,
		isStatic:Bool,
		ctx:TsLowerCtx
	):TField<TsStmtExt, TsExprExt, TsTyExt> {
		var mutability:TMutability = switch (field.kind) {
			case IFKVar(isFinal, isConst):
				(isConst || isFinal || field.isFinal) ? TMConst : TMVar;
			case IFKMethod(_):
				TMConst;
		};
		var init:Null<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = field.init != null
			? ctx.lowerExpr(field.init)
			: null;
		return {
			name: field.name,
			ty: ctx.lowerType(field.ty),
			visibility: fieldVisibility(field),
			mutability: mutability,
			isStatic: isStatic || field.isStatic,
			init: init,
			span: field.span
		};
	}

	static var activeRetType:Null<TType<TsTyExt>> = null;
	static var activeRetIrType:Null<IrType> = null;

	public static function getActiveRetIrType():Null<IrType> {
		return activeRetIrType;
	}

	public static function setActiveRetIrType(ty:Null<IrType>):Void {
		activeRetIrType = ty;
	}

	static function isIrExprNullable(expr:IrExpr):Bool {
		return switch (expr.ty) {
			case TNull(_): true;
			case _: false;
		};
	}

	static function unwrapNonNullAssert(
		e:TExpr<TsStmtExt, TsExprExt, TsTyExt>
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		return switch (e.kind) {
			case EExt(TENonNullAssert(inner)): unwrapNonNullAssert(inner);
			case _: e;
		};
	}

	static function rewrapNonNullAssert(
		orig:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		updated:TExpr<TsStmtExt, TsExprExt, TsTyExt>
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		return switch (orig.kind) {
			case EExt(TENonNullAssert(inner)):
				CoreAst.mkExpr(EExt(TENonNullAssert(rewrapNonNullAssert(inner, updated))), orig.ty, orig.span);
			case _: updated;
		};
	}

	static function propagateCoalescedParams(
		body:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		params:Array<TParam<TsTyExt>>
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		if (body.length < 2 || params.length == 0) {
			return body;
		}
		var paramSet = new Map<String, Bool>();
		for (p in params) {
			switch (p.ty) {
				case TTyNullable(_): paramSet.set(p.name, true);
				case _:
			}
		}
		if (!paramSet.keys().hasNext()) {
			return body;
		}
		var resolved = new Map<String, TExpr<TsStmtExt, TsExprExt, TsTyExt>>();
		var out:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var i = 0;
		while (i < body.length) {
			var st = body[i];
			switch (st) {
				case SLocal(lName, lTy, lMut, lInit, lSpan) if (lInit != null):
					var core = unwrapNonNullAssert(lInit);
					switch (core.kind) {
						case EExt(TENullishCoalesce(left, right)):
							var newRight = switch (right.kind) {
								case EIdent(rn) if (resolved.exists(rn)): resolved.get(rn);
								case _: right;
							};
							var updatedCore = newRight != right
								? CoreAst.mkExpr(EExt(TENullishCoalesce(left, newRight)), core.ty, core.span)
								: core;
							var newInit = newRight != right ? rewrapNonNullAssert(lInit, updatedCore) : lInit;
							var newTy = (newRight != right && newRight.ty != null) ? (switch (lTy) {
								case TTyNullable(inner): inner;
								case _: lTy;
							}) : lTy;
							out.push(SLocal(lName, newTy, lMut, newInit, lSpan));
							switch (left.kind) {
								case EIdent(ln) if (paramSet.exists(ln) && !resolved.exists(ln)):
									var refTy = newTy != null ? newTy : lInit.ty;
									resolved.set(ln, CoreAst.mkExpr(EIdent(lName), refTy, lSpan));
								case _:
							}
						case _:
							out.push(st);
					}
				case SAssign(lhs, null, rhs, aSpan):
					var core = unwrapNonNullAssert(rhs);
					switch (core.kind) {
						case EExt(TENullishCoalesce(left, right)):
							var newRight = switch (right.kind) {
								case EIdent(rn) if (resolved.exists(rn)): resolved.get(rn);
								case _: right;
							};
							var updatedCore = newRight != right
								? CoreAst.mkExpr(EExt(TENullishCoalesce(left, newRight)), core.ty, core.span)
								: core;
							var newRhs = newRight != right ? rewrapNonNullAssert(rhs, updatedCore) : rhs;
							out.push(SAssign(lhs, null, newRhs, aSpan));
							switch (left.kind) {
								case EIdent(ln) if (paramSet.exists(ln) && !resolved.exists(ln)):
									switch (lhs.kind) {
										case EField({kind: EIdent("this")}, _):
											resolved.set(ln, lhs);
										case _:
									}
								case _:
							}
						case _:
							out.push(st);
					}
				case _:
					out.push(st);
			}
			i = i + 1;
		}
		return out;
	}

	static function lowerFunc(
		name:String,
		func:IrFunc,
		visibility:TVisibility,
		isStatic:Bool,
		isOverride:Bool,
		ctx:TsLowerCtx,
		?enclosingTypeParams:Array<IrTypeParamInfo>
	):TFunc<TsStmtExt, TsExprExt, TsTyExt> {
		var hasThisArg = false;
		var hi = 0;
		while (hi < func.args.length) {
			if (func.args[hi].name == "this") {
				hasThisArg = true;
				break;
			}
			hi = hi + 1;
		}
		var shouldEscapeThis = isStatic && (hasThisArg || (func.body != null && exprDeclaresThisLocal(func.body)));
		var prevEscapeThis = TsLowerExpr.getEscapeThis();
		if (shouldEscapeThis) {
			TsLowerExpr.setEscapeThis(true);
		}
		var params = lowerParams(func.args, ctx, shouldEscapeThis);
		var retType = ctx.lowerType(func.retTy);
		var prevRetType = activeRetType;
		var prevRetIrType = activeRetIrType;
		var prevWidened = TsLowerExpr.getWidenedLocals();
		var prevWidenedArrays = widenedArrayLocals;
		widenedArrayLocals = new haxe.ds.StringMap<Bool>();
		var prevInout = TsLowerExpr.getInoutLocals();
		var prevInoutIds = TsLowerExpr.getInoutIds();
		var prevShadowed = TsLowerExpr.getShadowedInoutNames();
		var nextInout:Array<String> = [];
		var nextInoutIds:Array<Int> = [];
		var ioi = 0;
		while (ioi < func.args.length) {
			if (func.args[ioi].isInout) {
				nextInout.push(func.args[ioi].name);
				nextInoutIds.push(func.args[ioi].id);
			}
			ioi = ioi + 1;
		}
		activeRetType = retType;
		activeRetIrType = func.retTy;
		TsLowerExpr.setWidenedLocals([]);
		TsLowerExpr.setInoutLocals(nextInout);
		TsLowerExpr.setInoutIds(nextInoutIds);
		TsLowerExpr.setShadowedInoutNames([]);
		var body:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = func.body != null
			? propagateCoalescedParams(lowerBlockStmts(func.body, ctx), params)
			: null;
		if (body != null && body.length > 0 && func.retTy != null && func.retTy != TVoid) {
			var isVoidRet = switch (retType) {
				case TTyScalar(TSVoid): true;
				default: false;
			};
			if (!isVoidRet) {
				var lastIdx = body.length - 1;
				switch (body[lastIdx]) {
					case SExpr(tailExpr, tailSpan):
						var retExpr = TsLowerExpr.isFloat32(func.retTy, FRNone)
							? TsLowerExpr.maybeWrapFround(tailExpr, retType, tailSpan)
							: tailExpr;
						body[lastIdx] = SReturn(retExpr, tailSpan);
					case _:
				}
			}
		}
		activeRetType = prevRetType;
		activeRetIrType = prevRetIrType;
		TsLowerExpr.setWidenedLocals(prevWidened);
		widenedArrayLocals = prevWidenedArrays;
		TsLowerExpr.setInoutLocals(prevInout);
		TsLowerExpr.setInoutIds(prevInoutIds);
		TsLowerExpr.setShadowedInoutNames(prevShadowed);
		if (shouldEscapeThis) {
			TsLowerExpr.setEscapeThis(prevEscapeThis);
		}
		if (name == "constructor" && body != null && body.length > 1) {
			body = hoistSuperCallInCtor(body);
		}
		var known:Array<String> = [];
		if (enclosingTypeParams != null) {
			var ki = 0;
			while (ki < enclosingTypeParams.length) {
				known.push(enclosingTypeParams[ki].name);
				ki = ki + 1;
			}
		}
		var inferredNames:Array<String> = [];
		var pi = 0;
		while (pi < params.length) {
			collectTypeParamNames(params[pi].ty, known, inferredNames);
			pi = pi + 1;
		}
		collectTypeParamNames(retType, known, inferredNames);
		var boundsByName = new Map<String, Array<TType<TsTyExt>>>();
		var bpi = 0;
		while (bpi < func.args.length) {
			collectIrTypeParamBounds(func.args[bpi].ty, ctx, boundsByName);
			bpi = bpi + 1;
		}
		collectIrTypeParamBounds(func.retTy, ctx, boundsByName);
		var typeParams:Array<TTypeParam<TsTyExt>> = [];
		var ti = 0;
		while (ti < inferredNames.length) {
			var tName = inferredNames[ti];
			var b = boundsByName.get(tName);
			typeParams.push({name: tName, bounds: b != null ? b : []});
			ti = ti + 1;
		}
		return {
			name: name,
			visibility: visibility,
			typeParams: typeParams,
			params: params,
			retType: retType,
			body: body,
			isStatic: isStatic,
			isAsync: false,
			isOverride: isOverride,
			span: func.span
		};
	}

	static function collectIrTypeParamBounds(
		ty:IrType,
		ctx:TsLowerCtx,
		boundsByName:Map<String, Array<TType<TsTyExt>>>
	):Void {
		switch (ty) {
			case TParam(info):
				if (info.constraints.length > 0 && !boundsByName.exists(info.name)) {
					var bs:Array<TType<TsTyExt>> = [];
					var ci = 0;
					while (ci < info.constraints.length) {
						bs.push(ctx.lowerType(info.constraints[ci]));
						ci = ci + 1;
					}
					boundsByName.set(info.name, bs);
				}
			case TNull(inner):
				collectIrTypeParamBounds(inner, ctx, boundsByName);
			case TClass(_, args) | TInterface(_, args) | TEnum(_, args) | TAbstract(_, args, _):
				var i = 0;
				while (i < args.length) {
					collectIrTypeParamBounds(args[i], ctx, boundsByName);
					i = i + 1;
				}
			case TFn(params, ret):
				var i = 0;
				while (i < params.length) {
					collectIrTypeParamBounds(params[i].ty, ctx, boundsByName);
					i = i + 1;
				}
				collectIrTypeParamBounds(ret, ctx, boundsByName);
			case _:
		}
	}

	static function collectTypeParamNames(ty:TType<TsTyExt>, known:Array<String>, out:Array<String>):Void {
		switch (ty) {
			case TTyParam(name):
				if (!containsString(known, name) && !containsString(out, name)) {
					out.push(name);
				}
			case TTyNullable(inner) | TTyArray(inner, _):
				collectTypeParamNames(inner, known, out);
			case TTyNamed(_, _, args) | TTyTuple(args):
				var i = 0;
				while (i < args.length) {
					collectTypeParamNames(args[i], known, out);
					i = i + 1;
				}
			case TTyFn(params, ret):
				var i = 0;
				while (i < params.length) {
					collectTypeParamNames(params[i].ty, known, out);
					i = i + 1;
				}
				collectTypeParamNames(ret, known, out);
			case TTyResult(ok, err):
				collectTypeParamNames(ok, known, out);
				collectTypeParamNames(err, known, out);
			case TTyScalar(_) | TTyFloat(_, _) | TTyExt(_):
		}
	}

	static function lowerParams(
		args:Array<IrVar>,
		ctx:TsLowerCtx,
		?escapeThis:Bool = false
	):Array<TParam<TsTyExt>> {
		var out:Array<TParam<TsTyExt>> = [];
		var i = 0;
		while (i < args.length) {
			var a = args[i];
			var paramName = (escapeThis && a.name == "this") ? "_this" : a.name;
			var loweredTy = ctx.lowerType(a.ty);
			out.push({
				name: paramName,
				label: null,
				ty: a.isInout ? TTyTuple([loweredTy]) : loweredTy,
				isMutable: a.isMutable,
				isOptional: false,
				isInout: a.isInout,
				span: a.span
			});
			i = i + 1;
		}
		var firstOptional = out.length;
		var oi = out.length - 1;
		while (oi >= 0) {
			switch (out[oi].ty) {
				case TTyNullable(_):
					firstOptional = oi;
				case _:
					break;
			}
			oi = oi - 1;
		}
		var ui = firstOptional;
		while (ui < out.length) {
			var p = out[ui];
			out[ui] = {
				name: p.name,
				label: p.label,
				ty: p.ty,
				isMutable: p.isMutable,
				isOptional: true,
				isInout: p.isInout,
				span: p.span
			};
			ui = ui + 1;
		}
		return out;
	}

	static function exprDeclaresThisLocal(expr:IrExpr):Bool {
		return switch (expr.kind) {
			case EVar(v, _): v.name == "this";
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprDeclaresThisLocal(stmts[i])) {
						return true;
					}
					i = i + 1;
				}
				false;
			case EMeta(_, inner): exprDeclaresThisLocal(inner);
			case EIf(_, t, e): exprDeclaresThisLocal(t) || (e != null && exprDeclaresThisLocal(e));
			case _: false;
		};
	}

	static function hoistSuperCallInCtor(
		body:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		var superIdx = -1;
		var i = 0;
		while (i < body.length) {
			var isSuper = switch (body[i]) {
				case SExpr(e, _):
					switch (e.kind) {
						case ECall(TCTClosure(callee), _):
							switch (callee.kind) {
								case EIdent("super"): true;
								case _: false;
							}
						case ECall(TCTFreeFunc("super", _), _): true;
						case _: false;
					}
				case _: false;
			};
			if (isSuper) {
				superIdx = i;
				break;
			}
			i = i + 1;
		}
		if (superIdx <= 0) {
			return body;
		}
		var definedBefore = new haxe.ds.StringMap<Bool>();
		var bi = 0;
		while (bi < superIdx) {
			switch (body[bi]) {
				case SLocal(n, _, _, _, _):
					definedBefore.set(n, true);
				case SExt(TSConstDestruct(names, _)):
					for (dn in names) definedBefore.set(dn, true);
				case _:
			}
			bi = bi + 1;
		}
		var superArgs:Null<Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>>> = switch (body[superIdx]) {
			case SExpr(e, _):
				switch (e.kind) {
					case ECall(_, a): a;
					case _: null;
				}
			case _: null;
		};
		if (superArgs != null) {
			for (sa in superArgs) {
				if (exprReferencesAny(sa, definedBefore)) {
					return body;
				}
			}
		}
		var out:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [body[superIdx]];
		var j = 0;
		while (j < body.length) {
			if (j != superIdx) {
				out.push(body[j]);
			}
			j = j + 1;
		}
		return out;
	}

	static function exprReferencesAny(
		e:TExpr<TsStmtExt, TsExprExt, TsTyExt>,
		names:haxe.ds.StringMap<Bool>
	):Bool {
		return switch (e.kind) {
			case EIdent(n): names.exists(n);
			case EField(r, _): exprReferencesAny(r, names);
			case EIndex(r, ix): exprReferencesAny(r, names) || exprReferencesAny(ix, names);
			case EBinary(_, l, r): exprReferencesAny(l, names) || exprReferencesAny(r, names);
			case EUnary(_, inner): exprReferencesAny(inner, names);
			case ECast(inner, _, _): exprReferencesAny(inner, names);
			case ECond(c, t, el): exprReferencesAny(c, names) || exprReferencesAny(t, names) || exprReferencesAny(el, names);
			case EArrayLit(elems) | ETupleLit(elems):
				var hit = false;
				for (el in elems) if (exprReferencesAny(el, names)) { hit = true; break; }
				hit;
			case ERecordLit(_, fields):
				var hit = false;
				for (f in fields) if (exprReferencesAny(f.value, names)) { hit = true; break; }
				hit;
			case ECall(target, args):
				var hit = switch (target) {
					case TCTMethod(r, _): exprReferencesAny(r, names);
					case TCTClosure(c): exprReferencesAny(c, names);
					case _: false;
				};
				if (!hit) for (a in args) if (exprReferencesAny(a, names)) { hit = true; break; }
				hit;
			case EExt(ext):
				switch (ext) {
					case TENonNullAssert(i) | TETypeof(i) | TEMathFround(i) | TEIncDec(i, _, _) | TERelNullEq(i, _) | TEOptionalChain(i, _):
						exprReferencesAny(i, names);
					case TENullishCoalesce(l, r) | TEStrictEq(l, r, _) | TEInstanceOf(l, r):
						exprReferencesAny(l, names) || exprReferencesAny(r, names);
					case TEInlineObjectLit(fields):
						var hit = false;
						for (f in fields) if (exprReferencesAny(f.value, names)) { hit = true; break; }
						hit;
					case TERuntimeHelperCall(_, args) | TETemplateLit(_, args):
						var hit = false;
						for (a in args) if (exprReferencesAny(a, names)) { hit = true; break; }
						hit;
				}
			case _: false;
		};
	}

	static function lowerTypeParams(
		params:Array<IrTypeParamInfo>,
		ctx:TsLowerCtx
	):Array<TTypeParam<TsTyExt>> {
		var out:Array<TTypeParam<TsTyExt>> = [];
		var i = 0;
		while (i < params.length) {
			var p = params[i];
			var bounds:Array<TType<TsTyExt>> = [];
			var bi = 0;
			while (bi < p.constraints.length) {
				bounds.push(ctx.lowerType(p.constraints[bi]));
				bi = bi + 1;
			}
			out.push({name: p.name, bounds: bounds});
			i = i + 1;
		}
		return out;
	}

	static function declVisibility(metaFlags:Int):TVisibility {
		return IrTypeUtil.hasFlag(metaFlags, DeclMetaFlags.PRIVATE) ? TVPrivate : TVPublic;
	}

	static function fieldVisibility(field:IrField):TVisibility {
		return field.isPublic ? TVPublic : TVPrivate;
	}

	static function registerFieldMetaDefaults(
		ownerFullName:String,
		fieldName:String,
		meta:Array<IrMetaEntry>,
		argCount:Int
	):Void {
		var defaults:Array<Null<DefaultArgValue>> = [];
		var i = 0;
		while (i < argCount) {
			defaults.push(null);
			i = i + 1;
		}
		var found = false;
		var mi = 0;
		while (mi < meta.length) {
			var m = meta[mi];
			if (m.name == ":defaultArgs" || m.name == "defaultArgs") {
				var pi = 0;
				while (pi < m.params.length) {
					var raw = m.params[pi];
					var eq = raw.indexOf("=");
					if (eq > 0) {
						var idx = Std.parseInt(StringTools.trim(raw.substr(0, eq)));
						var spec = StringTools.trim(raw.substr(eq + 1));
						if (idx != null && idx >= 0 && idx < defaults.length) {
							var parsed = DefaultArgPass.parseDefaultSpec(spec);
							if (parsed != null) {
								defaults[idx] = parsed;
								found = true;
							}
						}
					}
					pi = pi + 1;
				}
			}
			mi = mi + 1;
		}
		if (found) {
			TsPrinterDecl.registerMetaDefaults(ownerFullName, fieldName, defaults);
		}
	}

	static function hasMeta(meta:Array<IrMetaEntry>, name:String):Bool {
		var i = 0;
		while (i < meta.length) {
			if (meta[i].name == name) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function isResultType(ty:IrType):Bool {
		return switch (ty) {
			case TAbstract(fullName, _, _):
				fullName == "Result" || fullName == "std.Result" || fullName == "BoringResult";
			case TEnum(fullName, _):
				fullName == "Result" || fullName == "std.Result" || fullName == "BoringResult";
			case TTypedef(_, _, _, target):
				isResultType(target);
			case _:
				false;
		};
	}

	static function isStdResultIrType(ty:IrType):Bool {
		return switch (ty) {
			case TNull(inner):
				isStdResultIrType(inner);
			case TTypedef(_, _, _, target):
				isStdResultIrType(target);
			case TEnum(fullName, _):
				fullName == "std.Result.Result" || fullName == "std.Result" || fullName == "Result";
			case TAbstract(fullName, _, _):
				fullName == "std.Result.Result" || fullName == "std.Result" || fullName == "Result" || fullName == "BoringResult";
			case _:
				false;
		};
	}

	static function isEnumSubject(ty:IrType):Bool {
		return switch (ty) {
			case TEnum(_, _):
				true;
			case TNull(inner):
				isEnumSubject(inner);
			case TTypedef(_, _, _, target):
				isEnumSubject(target);
			case _:
				false;
		};
	}

	static function isEnumCtorName(view:IrView, enumTy:IrType, name:String):Bool {
		var enumName:Null<String> = switch (enumTy) {
			case TEnum(fn, _): fn;
			case TNull(inner):
				switch (inner) {
					case TEnum(fn, _): fn;
					case _: null;
				}
			case _: null;
		};
		if (enumName == null) {
			return false;
		}
		var en = view.getEnum(enumName);
		if (en == null) {
			return true;
		}
		for (ctor in en.ctors) {
			if (ctor.name == name) {
				return true;
			}
		}
		return false;
	}

	static function resolveEnumCtorNameByIndex(view:IrView, enumTy:IrType, idx:Int):Null<String> {
		var enumName:Null<String> = switch (enumTy) {
			case TEnum(fn, _): fn;
			case TNull(inner):
				switch (inner) {
					case TEnum(fn, _): fn;
					case _: null;
				}
			case _: null;
		};
		if (enumName == null) {
			return null;
		}
		var en = view.getEnum(enumName);
		if (en != null && idx >= 0 && idx < en.ctors.length) {
			return en.ctors[idx].name;
		}
		return null;
	}

	static function extractEnumTag(expr:IrExpr):String {
		return switch (expr.kind) {
			case EConst(ICString(value)):
				value;
			case EField(_, fieldName, _):
				fieldName;
			case ECall(callee, _):
				extractEnumTag(callee);
			case ELocal(v):
				v.name;
			case EMeta(_, inner):
				extractEnumTag(inner);
			case _:
				"";
		};
	}

	public static function escapeEnumPayloadFieldName(name:String):String {
		if (name == "kind") {
			return "kind_";
		}
		if (name == "tag") {
			return "tag_";
		}
		return name;
	}

	static function makeUniqueTypeParamName(
		rawName:String,
		reserved:Array<String>,
		used:Array<String>
	):String {
		var candidate = rawName;
		while (containsString(reserved, candidate) || containsString(used, candidate)) {
			candidate = candidate + "_";
		}
		return candidate;
	}

	static function renameTypeParamsInType(
		ty:TType<TsTyExt>,
		renames:Array<TsNameRename>
	):TType<TsTyExt> {
		if (renames.length == 0) {
			return ty;
		}
		return switch (ty) {
			case TTyParam(name):
				TTyParam(lookupRename(name, renames));
			case TTyScalar(_), TTyFloat(_, _):
				ty;
			case TTyNamed(fullName, localName, typeArgs):
				var nextArgs:Array<TType<TsTyExt>> = [];
				var i = 0;
				while (i < typeArgs.length) {
					nextArgs.push(renameTypeParamsInType(typeArgs[i], renames));
					i = i + 1;
				}
				TTyNamed(fullName, localName, nextArgs);
			case TTyNullable(inner):
				TTyNullable(renameTypeParamsInType(inner, renames));
			case TTyArray(elem, isReadOnly):
				TTyArray(renameTypeParamsInType(elem, renames), isReadOnly);
			case TTyTuple(elems):
				var nextElems:Array<TType<TsTyExt>> = [];
				var i = 0;
				while (i < elems.length) {
					nextElems.push(renameTypeParamsInType(elems[i], renames));
					i = i + 1;
				}
				TTyTuple(nextElems);
			case TTyFn(params, ret):
				var nextParams:Array<TFnParamType<TsTyExt>> = [];
				var i = 0;
				while (i < params.length) {
					var p = params[i];
					nextParams.push({
						name: p.name,
						ty: renameTypeParamsInType(p.ty, renames),
						isOptional: p.isOptional
					});
					i = i + 1;
				}
				TTyFn(nextParams, renameTypeParamsInType(ret, renames));
			case TTyResult(ok, err):
				TTyResult(renameTypeParamsInType(ok, renames), renameTypeParamsInType(err, renames));
			case TTyExt(ext):
				TTyExt(renameTypeParamsInExt(ext, renames));
		};
	}

	static function renameTypeParamsInExt(
		ext:TsTyExt,
		renames:Array<TsNameRename>
	):TsTyExt {
		return switch (ext) {
			case TTUnion(members):
				var out:Array<TType<TsTyExt>> = [];
				var i = 0;
				while (i < members.length) {
					out.push(renameTypeParamsInType(members[i], renames));
					i = i + 1;
				}
				TTUnion(out);
			case TTIntersection(members):
				var out:Array<TType<TsTyExt>> = [];
				var i = 0;
				while (i < members.length) {
					out.push(renameTypeParamsInType(members[i], renames));
					i = i + 1;
				}
				TTIntersection(out);
			case TTReadonly(inner):
				TTReadonly(renameTypeParamsInType(inner, renames));
			case TTRecordType(fields):
				var out:Array<{name:String, ty:TType<TsTyExt>, isOptional:Bool, isReadOnly:Bool}> = [];
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					out.push({
						name: f.name,
						ty: renameTypeParamsInType(f.ty, renames),
						isOptional: f.isOptional,
						isReadOnly: f.isReadOnly
					});
					i = i + 1;
				}
				TTRecordType(out);
			case TTLiteralStr(_), TTUnknown, TTVoid:
				ext;
		};
	}

	static function lookupRename(name:String, renames:Array<TsNameRename>):String {
		var i = 0;
		while (i < renames.length) {
			if (renames[i].oldName == name) {
				return renames[i].newName;
			}
			i = i + 1;
		}
		return name;
	}

	static function irTypeShapeKey(ty:IrType):String {
		return switch (ty) {
			case TVoid: "V";
			case TBool: "B";
			case TInt(w): "I:" + Std.string(w);
			case TFloat(r): "F:" + Std.string(r);
			case TString: "S";
			case TNull(inner): "N:" + irTypeShapeKey(inner);
			case TClass(n, p): "C:" + n + "<" + [for (x in p) irTypeShapeKey(x)].join(",") + ">";
			case TInterface(n, p): "IF:" + n + "<" + [for (x in p) irTypeShapeKey(x)].join(",") + ">";
			case TEnum(n, p): "E:" + n + "<" + [for (x in p) irTypeShapeKey(x)].join(",") + ">";
			case TAbstract(n, p, _): "A:" + n + "<" + [for (x in p) irTypeShapeKey(x)].join(",") + ">";
			case TTypedef(_, n, p, _): "TD:" + n + "<" + [for (x in p) irTypeShapeKey(x)].join(",") + ">";
			case TAnon(_, fields): "AN:{" + [for (f in fields) f.name + ":" + irTypeShapeKey(f.ty)].join(",") + "}";
			case TFn(args, ret): "FN:(" + [for (a in args) irTypeShapeKey(a.ty)].join(",") + ")->" + irTypeShapeKey(ret);
			case TParam(info): "TP:" + info.name;
			case TTypeRef(target): "TR:" + irTypeShapeKey(target);
			case TError: "ERR";
		};
	}

	static function enumParamTargetId(target:IrExpr):Int {
		var cur = target;
		var depth = 0;
		while (depth < 16) {
			switch (cur.kind) {
				case ELocal(v):
					return v.id;
				case EMeta(_, inner) | ECast(inner, _, _):
					cur = inner;
				case _:
					return -1;
			}
			depth = depth + 1;
		}
		return -1;
	}

	public static function extractSwitchSubjectId(subject:IrExpr):Int {
		var cur = subject;
		var depth = 0;
		while (depth < 16) {
			switch (cur.kind) {
				case ELocal(v):
					return v.id;
				case EEnumIndex(inner) | EMeta(_, inner) | ECast(inner, _, _):
					cur = inner;
				case _:
					return -1;
			}
			depth = depth + 1;
		}
		return -1;
	}

	public static function rewriteOrCaseBodyForTag(
		expr:IrExpr,
		activeTag:String,
		?preferredParams:Array<{targetId:Int, enumFullName:String, paramIndex:Int, tyKey:String, ordinal:Int}>,
		?seenOtherOrdinals:Array<{targetId:Int, enumFullName:String, ctorName:String, tyKey:String, paramIndex:Int, ordinal:Int}>,
		?outerSubjectId:Int = -1
	):IrExpr {
		var newKind:IrExprKind = switch (expr.kind) {
			case EBlock(stmts):
				var localPreferred:Array<{targetId:Int, enumFullName:String, paramIndex:Int, tyKey:String, ordinal:Int}> =
					preferredParams != null ? preferredParams.copy() : [];
				var localSeenOther:Array<{targetId:Int, enumFullName:String, ctorName:String, tyKey:String, paramIndex:Int, ordinal:Int}> =
					seenOtherOrdinals != null ? seenOtherOrdinals.copy() : [];
				var pi = 0;
				while (pi < stmts.length) {
					var cand:Null<IrExpr> = switch (stmts[pi].kind) {
						case EVar(_, init): init;
						case _: stmts[pi];
					};
					while (cand != null) {
						switch (cand.kind) {
							case EMeta(_, inner) | ECast(inner, _, _):
								cand = inner;
							case _:
								break;
						}
					}
					if (cand != null) {
						switch (cand.kind) {
							case EEnumParameter(target, enumFullName, ctorName, paramIndex) if (ctorName == activeTag):
								var tId = enumParamTargetId(target);
								var tk = irTypeShapeKey(cand.ty);
								var exists = false;
								var ord = 0;
								for (pp in localPreferred) {
									if (pp.targetId == tId && pp.enumFullName == enumFullName && pp.tyKey == tk) {
										if (pp.paramIndex == paramIndex) {
											exists = true;
											break;
										}
										ord = ord + 1;
									}
								}
								if (!exists) {
									localPreferred.push({targetId: tId, enumFullName: enumFullName, paramIndex: paramIndex, tyKey: tk, ordinal: ord});
								}
							case _:
						}
					}
					pi = pi + 1;
				}
				var out:Array<IrExpr> = [];
				var i = 0;
				while (i < stmts.length) {
					var s = stmts[i];
					var isDeadEnumParam = switch (s.kind) {
						case EEnumParameter(_, _, _, _): true;
						case _: false;
					};
					if (!isDeadEnumParam || i == stmts.length - 1) {
						out.push(rewriteOrCaseBodyForTag(s, activeTag, localPreferred, localSeenOther, outerSubjectId));
					}
					i = i + 1;
				}
				EBlock(out);
			case EVar(v, init):
				EVar(v, init == null ? null : rewriteOrCaseBodyForTag(init, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId));
			case EMeta(m, inner):
				EMeta(m, rewriteOrCaseBodyForTag(inner, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId));
			case ECast(inner, t, isSafe):
				ECast(rewriteOrCaseBodyForTag(inner, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId), t, isSafe);
			case EReturn(inner):
				EReturn(inner == null ? null : rewriteOrCaseBodyForTag(inner, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId));
			case EThrow(inner):
				EThrow(rewriteOrCaseBodyForTag(inner, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId));
			case ECall(fn, args):
				ECall(
					rewriteOrCaseBodyForTag(fn, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId),
					args.map(a -> rewriteOrCaseBodyForTag(a, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId))
				);
			case EIf(cond, thenBranch, elseBranch):
				EIf(
					rewriteOrCaseBodyForTag(cond, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId),
					rewriteOrCaseBodyForTag(thenBranch, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId),
					elseBranch == null ? null : rewriteOrCaseBodyForTag(elseBranch, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId)
				);
			case EBinOp(op, lhs, rhs):
				EBinOp(
					op,
					rewriteOrCaseBodyForTag(lhs, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId),
					rewriteOrCaseBodyForTag(rhs, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId)
				);
			case EUnOp(op, postFix, inner):
				EUnOp(op, postFix, rewriteOrCaseBodyForTag(inner, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId));
			case ESwitch(subj, cases, def, isExhaustive):
				var nextSubj = rewriteOrCaseBodyForTag(subj, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId);
				var innerSubjId = extractSwitchSubjectId(subj);
				var isDifferentNestedSwitch = innerSubjId >= 0 && innerSubjId != outerSubjectId;
				var nextCases:Array<IrSwitchCase> = [];
				for (c in cases) {
					nextCases.push({
						values: c.values.map(v -> rewriteOrCaseBodyForTag(v, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId)),
						body: isDifferentNestedSwitch ? c.body : rewriteOrCaseBodyForTag(c.body, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId),
						span: c.span
					});
				}
				var nextDef = (def == null || isDifferentNestedSwitch) ? def : rewriteOrCaseBodyForTag(def, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId);
				ESwitch(nextSubj, nextCases, nextDef, isExhaustive);
			case EField(target, fieldName, isStatic):
				EField(rewriteOrCaseBodyForTag(target, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId), fieldName, isStatic);
			case EArray(arr, idx):
				EArray(
					rewriteOrCaseBodyForTag(arr, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId),
					rewriteOrCaseBodyForTag(idx, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId)
				);
			case EArrayDecl(elems):
				EArrayDecl(elems.map(el -> rewriteOrCaseBodyForTag(el, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId)));
			case EObjectDecl(objTy, fields):
				EObjectDecl(objTy, fields.map(f -> {
					name: f.name,
					expr: rewriteOrCaseBodyForTag(f.expr, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId),
					span: f.span
				}));
			case ENew(fullName, tyArgs, args):
				ENew(fullName, tyArgs, args.map(a -> rewriteOrCaseBodyForTag(a, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId)));
			case EWhile(cond, body, normalWhile):
				EWhile(
					rewriteOrCaseBodyForTag(cond, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId),
					rewriteOrCaseBodyForTag(body, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId),
					normalWhile
				);
			case ERangeFor(iterVar, startExpr, endExpr, body):
				ERangeFor(
					iterVar,
					rewriteOrCaseBodyForTag(startExpr, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId),
					rewriteOrCaseBodyForTag(endExpr, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId),
					rewriteOrCaseBodyForTag(body, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId)
				);
			case ETry(body, catches):
				var nextCatches:Array<IrCatch> = [];
				for (c in catches) {
					nextCatches.push({
						local: c.local,
						body: rewriteOrCaseBodyForTag(c.body, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId),
						span: c.span
					});
				}
				ETry(
					rewriteOrCaseBodyForTag(body, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId),
					nextCatches
				);
			case EFunction(fn):
				EFunction({
					args: fn.args,
					retTy: fn.retTy,
					body: fn.body == null ? null : rewriteOrCaseBodyForTag(fn.body, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId),
					span: fn.span,
					resultEscape: fn.resultEscape,
					flowFrame: fn.flowFrame,
					deferStack: fn.deferStack
				});
			case EEnumIndex(target):
				EEnumIndex(rewriteOrCaseBodyForTag(target, activeTag, preferredParams, seenOtherOrdinals, outerSubjectId));
			case EEnumParameter(target, enumFullName, ctorName, paramIndex):
				if (ctorName != "" && ctorName != activeTag) {
					var tId = enumParamTargetId(target);
					if (outerSubjectId >= 0 && tId != outerSubjectId) {
						// Belongs to a different nested switch scrutinee; leave untouched.
						expr.kind;
					} else {
						var targetParamIdx = paramIndex;
						if (preferredParams != null) {
							var tk = irTypeShapeKey(expr.ty);
							var ord = -1;
							if (seenOtherOrdinals != null) {
								for (so in seenOtherOrdinals) {
									if (so.targetId == tId && so.enumFullName == enumFullName && so.ctorName == ctorName && so.tyKey == tk && so.paramIndex == paramIndex) {
										ord = so.ordinal;
										break;
									}
								}
								if (ord < 0) {
									var nextOrd = 0;
									for (so in seenOtherOrdinals) {
										if (so.targetId == tId && so.enumFullName == enumFullName && so.ctorName == ctorName && so.tyKey == tk) {
											nextOrd = nextOrd + 1;
										}
									}
									ord = nextOrd;
									seenOtherOrdinals.push({
										targetId: tId,
										enumFullName: enumFullName,
										ctorName: ctorName,
										tyKey: tk,
										paramIndex: paramIndex,
										ordinal: ord
									});
								}
							} else {
								ord = 0;
							}
							var matched = false;
							for (pp in preferredParams) {
								if (pp.targetId == tId && pp.enumFullName == enumFullName && pp.tyKey == tk && pp.ordinal == ord) {
									targetParamIdx = pp.paramIndex;
									matched = true;
									break;
								}
							}
							if (!matched) {
								// Keep original paramIndex if this target/enum has no preferred mapping for this ordinal.
								targetParamIdx = paramIndex;
							}
						}
						var hasTargetMatch = false;
						if (preferredParams != null) {
							for (pp in preferredParams) {
								if (pp.targetId == tId && pp.enumFullName == enumFullName) {
									hasTargetMatch = true;
									break;
								}
							}
						}
						if (preferredParams != null && preferredParams.length > 0 && !hasTargetMatch) {
							// Belongs to a different nested switch scrutinee; leave untouched.
							expr.kind;
						} else {
							EEnumParameter(target, enumFullName, activeTag, targetParamIdx);
						}
					}
				} else {
					expr.kind;
				}
			case _:
				expr.kind;
		};
		return {
			kind: newKind,
			ty: expr.ty,
			span: expr.span,
			floatRole: expr.floatRole,
			useMode: expr.useMode
		};
	}

	static function containsString(items:Array<String>, value:String):Bool {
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
