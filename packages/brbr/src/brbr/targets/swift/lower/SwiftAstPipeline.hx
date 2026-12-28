package brbr.targets.swift.lower;

import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.pipeline.EmitPlan;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.swift.ast.SwiftExt;
import brbr.targets.swift.ast.SwiftPrinterDecl;
import brbr.targets.swift.ast.SwiftPrinterType;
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
		var grants = new Array<TAccessGrant>();
		var gmi = 0;
		while (gmi < view.program.modules.length) {
			var gmod = view.program.modules[gmi];
			var gdi = 0;
			while (gdi < gmod.decls.length) {
				switch (gmod.decls[gdi]) {
					case IDClass(gcls) | IDInterface(gcls):
						var mei = 0;
						while (mei < gcls.meta.length) {
							var entry = gcls.meta[mei];
							if (entry.name == ":access" && entry.params.length > 0) {
								var raw = StringTools.trim(entry.params[0]);
								if (raw.length > 0) {
									grants.push({moduleName: gmod.name, targetSymbol: raw, kind: "access"});
								}
							}
							mei = mei + 1;
						}
					case _:
				}
				gdi = gdi + 1;
			}
			gmi = gmi + 1;
		}
		return {
			target: TTSwift,
			files: files,
			entryPoint: null,
			testEntries: [],
			packageDeps: [],
			accessGrants: grants,
			externBindings: []
		};
	}

	public static function lowerModule(
		mod:IrModule,
		view:IrView,
		ownership:SymbolOwnershipTable,
		plan:EmitPlan
	):TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var prevBeepMode = SwiftLowerType.activeBeepFloatRoleMode;
		SwiftLowerType.activeBeepFloatRoleMode = isBeepModule(mod, view != null ? view.program : null);
		var ctx = buildCtx(view, ownership);
		var file = SwiftLowerControlAndDecl.lowerModuleWithPlan(mod, plan, ctx);
		SwiftLowerType.activeBeepFloatRoleMode = prevBeepMode;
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

	public static function isBeepModule(mod:IrModule, ?prog:IrProgram):Bool {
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

	public static function programHasBeepModules(prog:Null<IrProgram>):Bool {
		if (prog == null || prog.modules == null) return false;
		for (m in prog.modules) {
			if (isBeepModule(m, prog)) {
				return true;
			}
		}
		return false;
	}

	public static function programHasNonBeepModules(prog:Null<IrProgram>):Bool {
		if (prog == null || prog.modules == null) return false;
		for (m in prog.modules) {
			if (!isBeepModule(m, prog)) {
				return true;
			}
		}
		return false;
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
			if (f.moduleName != "__extern__") {
				out.push({
					path: f.outputPath,
					content: SwiftPrinterDecl.printFile(f)
				});
			}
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

		var throwingNames = collectThrowingMethods(view);
		var inoutMasks = collectCalleeInoutMasks(view);
		var localClosureInoutMasks = new Map<Int, Int>();
		var localVarTypes = new Map<Int, IrType>();
		collectLocalInoutAndVarTypes(view, localClosureInoutMasks, localVarTypes);

		var resolveCalleeInoutMask:IrExpr->Int = function(callee:IrExpr):Int {
			return switch (callee.kind) {
				case ELocal(v):
					var localMask = localClosureInoutMasks.get(v.id);
					if (localMask != null && localMask != 0) {
						return localMask;
					}
					var fnMask = fnTypeInoutMask(v.ty);
					if (fnMask != 0) {
						return fnMask;
					}
					var topMask = inoutMasks.get(v.name);
					topMask != null ? topMask : 0;
				case EField(target, fieldName, isStatic):
					var ownerName = switch (target.kind) {
						case ETypeExpr(fullName): fullName;
						case ELocal(v):
							var vt = localVarTypes.get(v.id);
							typeClassFullName(vt != null ? vt : target.ty);
						case _:
							typeClassFullName(target.ty);
					};
					if (ownerName != null) {
						var m = lookupInoutMaskInHierarchy(view, inoutMasks, ownerName, fieldName, isStatic);
						if (m != 0) return m;
					}
					var ftMask = fnTypeInoutMask(callee.ty);
					if (ftMask != 0) return ftMask;
					0;
				case _:
					fnTypeInoutMask(callee.ty);
			};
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
				case ESwitch(subj, cases, defBody, _):
					CoreAst.mkExpr(
						EBlockExpr([SwiftLowerControlAndDecl.lowerReturnSwitch(subj, cases, defBody, e.span, ctx)], null),
						lowerTypeNonNull(e.ty),
						e.span
					);
				case EVar(_, _) | EWhile(_, _, _) | ERangeFor(_, _, _, _) | ETry(_, _) | EReturn(_) | EBreak | EContinue | EThrow(_):
					CoreAst.mkExpr(
						EBlockExpr([SwiftLowerControlAndDecl.lowerStmt(e, ctx)], null),
						lowerTypeNonNull(e.ty),
						e.span
					);
				case ECall(callee, _):
					if (SwiftLowerExpr.isVmOnlyOpExpr(e)) {
						CoreAst.mkExpr(ETupleLit([]), CoreAst.voidType(), e.span);
					} else {
						var callExpr = SwiftLowerExpr.lower(e, lowerExprFn, lowerTypeNullable, ownership, resolveCalleeInoutMask);
						var key = callKey(callee);
						if (key != null && containsStr(throwingNames, key)) {
							SwiftLowerExpr.lowerTry(STKTrying, callExpr, callExpr.ty, e.span);
						} else {
							callExpr;
						}
					}
				case EMeta(_, inner):
					if (SwiftLowerExpr.isVmOnlyOpExpr(e)) {
						CoreAst.mkExpr(ETupleLit([]), CoreAst.voidType(), e.span);
					} else {
						lowerExprFn(inner);
					}
				case _:
					SwiftLowerExpr.lower(e, lowerExprFn, lowerTypeNullable, ownership, resolveCalleeInoutMask);
			};
		};

		return ctx;
	}

	/**
	 * Generates compact Swift runtime support for TAST-emitted programs:
	 * string/array helpers, String Error conformance, and inline enum
	 * index/parameter helpers for every enum declared in `prog`.
	 */
	public static function emitTastHelpers(prog:IrProgram, ?includeModule:String->Bool):String {
		var swiftResultTy = (programHasBeepModules(prog) && !programHasNonBeepModules(prog)) ? "Swift.Result" : "Result";
		var lines:Array<String> = [
			"// Generated by the brbr Swift Target AST pipeline. Do not edit.",
			"",
			"import Foundation",
			"",
			"extension String: @retroactive Error {}",
			"extension String { @inline(__always) public func get_length() -> Int32 { return boringStrLen(self) } }",
			"",
			"@inline(__always) public func boringSplit(_ s: String, _ sep: String) -> [String] {",
			"  if sep.isEmpty {",
			"    return s.utf16.map { String(decoding: [$0], as: UTF16.self) }",
			"  }",
			"  var out: [String] = []",
			"  var start = s.startIndex",
			"  while let r = s.range(of: sep, range: start..<s.endIndex) {",
			"    out.append(String(s[start..<r.lowerBound]))",
			"    start = r.upperBound",
			"  }",
			"  out.append(String(s[start..<s.endIndex]))",
			"  return out",
			"}",
			"",
			"@inline(__always) public func boringIndexOf(_ s: String, _ sub: String, _ startIndex: Int32 = 0) -> Int32 {",
			"  if sub.isEmpty { return startIndex }",
			"  if startIndex <= 0 {",
			"    guard let r = s.range(of: sub) else { return -1 }",
			"    return Int32(s.utf16.distance(from: s.startIndex, to: r.lowerBound))",
			"  }",
			"  let units = Array(s.utf16)",
			"  let needle = Array(sub.utf16)",
			"  let from = max(0, Int(startIndex))",
			"  if needle.count > units.count || from > units.count - needle.count { return -1 }",
			"  var i = from",
			"  let limit = units.count - needle.count",
			"  while i <= limit {",
			"    var ok = true",
			"    var j = 0",
			"    while j < needle.count {",
			"      if units[i + j] != needle[j] { ok = false; break }",
			"      j += 1",
			"    }",
			"    if ok { return Int32(i) }",
			"    i += 1",
			"  }",
			"  return -1",
			"}",
			"",
			"@inline(__always) public func boringStrLen(_ s: String) -> Int32 {",
			"  if let n = s.utf8.withContiguousStorageIfAvailable({ buf -> Int32 in",
			"    let len = buf.count",
			"    var n: Int32 = 0",
			"    var i = 0",
			"    while i < len {",
			"      let b = buf[i]",
			"      if b < 0x80 { n += 1; i += 1 }",
			"      else if b < 0xE0 { n += 1; i += 2 }",
			"      else if b < 0xF0 { n += 1; i += 3 }",
			"      else { n += 2; i += 4 }",
			"    }",
			"    return n",
			"  }) { return n }",
			"  return Int32(s.utf16.count)",
			"}",
			"",
			"@inline(__always) public func boringSubstr(_ s: String, _ pos: Int32, _ len: Int32? = nil) -> String {",
			"  if let l = len, l <= 0 { return \"\" }",
			"  if let res = s.utf8.withContiguousStorageIfAvailable({ buf -> String? in",
			"    let byteLen = buf.count",
			"    var startUnit = Int(pos)",
			"    if startUnit < 0 {",
			"      var uLen = 0",
			"      var k = 0",
			"      while k < byteLen {",
			"        let b = buf[k]",
			"        if b < 0x80 { uLen += 1; k += 1 }",
			"        else if b < 0xE0 { uLen += 1; k += 2 }",
			"        else if b < 0xF0 { uLen += 1; k += 3 }",
			"        else { uLen += 2; k += 4 }",
			"      }",
			"      startUnit = max(0, uLen + startUnit)",
			"    }",
			"    let endUnit = len.map { startUnit + Int($0) }",
			"    var u = 0",
			"    var i = 0",
			"    var startByte = -1",
			"    if startUnit == 0 { startByte = 0 }",
			"    var endByte = byteLen",
			"    while i < byteLen {",
			"      if startByte < 0 && u == startUnit { startByte = i }",
			"      if let eu = endUnit, u == eu { endByte = i; break }",
			"      let b = buf[i]",
			"      if b < 0x80 { u += 1; i += 1 }",
			"      else if b < 0xE0 { u += 1; i += 2 }",
			"      else if b < 0xF0 { u += 1; i += 3 }",
			"      else {",
			"        if (startByte < 0 && u + 1 == startUnit) || (endUnit != nil && u + 1 == endUnit!) { return nil }",
			"        u += 2; i += 4",
			"      }",
			"    }",
			"    if startByte < 0 { return \"\" }",
			"    if endByte <= startByte { return \"\" }",
			"    return String(decoding: buf[startByte..<endByte], as: UTF8.self)",
			"  }), let out = res { return out }",
			"  let units = Array(s.utf16)",
			"  var start = Int(pos)",
			"  if start < 0 { start = max(0, units.count + start) }",
			"  if start >= units.count { return \"\" }",
			"  let end = len.map { min(units.count, start + max(0, Int($0))) } ?? units.count",
			"  if end <= start { return \"\" }",
			"  return String(decoding: units[start..<end], as: UTF16.self)",
			"}",
			"",
			"@inline(__always) public func boringSubstring(_ s: String, _ startIndex: Int32, _ endIndex: Int32? = nil) -> String {",
			"  if let res = s.utf8.withContiguousStorageIfAvailable({ buf -> String? in",
			"    let byteLen = buf.count",
			"    var a = max(0, Int(startIndex))",
			"    var b = endIndex.map { max(0, Int($0)) } ?? Int.max",
			"    if a > b { let tmp = a; a = b; b = tmp }",
			"    if b <= a { return \"\" }",
			"    var u = 0",
			"    var i = 0",
			"    var startByte = -1",
			"    if a == 0 { startByte = 0 }",
			"    var endByte = byteLen",
			"    while i < byteLen {",
			"      if startByte < 0 && u == a { startByte = i }",
			"      if u == b { endByte = i; break }",
			"      let byte = buf[i]",
			"      if byte < 0x80 { u += 1; i += 1 }",
			"      else if byte < 0xE0 { u += 1; i += 2 }",
			"      else if byte < 0xF0 { u += 1; i += 3 }",
			"      else {",
			"        if (startByte < 0 && u + 1 == a) || u + 1 == b { return nil }",
			"        u += 2; i += 4",
			"      }",
			"    }",
			"    if startByte < 0 { return \"\" }",
			"    if endByte <= startByte { return \"\" }",
			"    return String(decoding: buf[startByte..<endByte], as: UTF8.self)",
			"  }), let out = res { return out }",
			"  let units = Array(s.utf16)",
			"  let len = units.count",
			"  var a = max(0, min(len, Int(startIndex)))",
			"  var b = endIndex.map { max(0, min(len, Int($0))) } ?? len",
			"  if a > b { let tmp = a; a = b; b = tmp }",
			"  if b <= a { return \"\" }",
			"  return String(decoding: units[a..<b], as: UTF16.self)",
			"}",
			"",
			"@inline(__always) public func boringLastIndexOf(_ s: String, _ sub: String, _ startIndex: Int32? = nil) -> Int32 {",
			"  let units = Array(s.utf16)",
			"  let needle = Array(sub.utf16)",
			"  let maxStart = units.count - needle.count",
			"  if maxStart < 0 { return -1 }",
			"  var from = startIndex.map { min(maxStart, Int($0)) } ?? maxStart",
			"  if from < 0 { return -1 }",
			"  if needle.isEmpty { return Int32(from) }",
			"  var i = from",
			"  while i >= 0 {",
			"    var ok = true",
			"    var j = 0",
			"    while j < needle.count {",
			"      if units[i + j] != needle[j] { ok = false; break }",
			"      j += 1",
			"    }",
			"    if ok { return Int32(i) }",
			"    i -= 1",
			"  }",
			"  return -1",
			"}",
			"",
			"@inline(__always) public func boringEnumIndex<T, E: Error>(_ v: " + swiftResultTy + "<T, E>) -> Int32 {",
			"  switch v {",
			"  case .success: return 0",
			"  case .failure: return 1",
			"  }",
			"}",
			"",
			"@inline(__always) public func boringEnumParam_Result_Ok_0<T, E: Error>(_ v: " + swiftResultTy + "<T, E>) -> T {",
			"  switch v {",
			"  case .success(let p): return p",
			"  case .failure: fatalError(\"enum param mismatch\")",
			"  }",
			"}",
			"",
			"@inline(__always) public func boringEnumParam_Result_Err_0<T, E: Error>(_ v: " + swiftResultTy + "<T, E>) -> E {",
			"  switch v {",
			"  case .failure(let p): return p",
			"  case .success: fatalError(\"enum param mismatch\")",
			"  }",
			"}",
			"",
			"@inline(__always) public func boringCharAt(_ s: String, _ idx: Int32) -> String {",
			"  return boringSubstr(s, idx, 1)",
			"}",
			"",
			"@inline(__always) public func boringCharCodeAt(_ s: String, _ idx: Int32) -> Int32 {",
			"  let target = Int(idx)",
			"  if target < 0 { return -1 }",
			"  if let code = s.utf8.withContiguousStorageIfAvailable({ buf -> Int32 in",
			"    let byteLen = buf.count",
			"    var u = 0",
			"    var i = 0",
			"    while i < byteLen {",
			"      let b0 = buf[i]",
			"      if b0 < 0x80 {",
			"        if u == target { return Int32(b0) }",
			"        u += 1; i += 1",
			"      } else if b0 < 0xE0 {",
			"        if u == target {",
			"          let b1 = buf[i + 1]",
			"          return Int32((UInt32(b0 & 0x1F) << 6) | UInt32(b1 & 0x3F))",
			"        }",
			"        u += 1; i += 2",
			"      } else if b0 < 0xF0 {",
			"        if u == target {",
			"          let b1 = buf[i + 1]",
			"          let b2 = buf[i + 2]",
			"          let unit = (UInt32(b0 & 0x0F) << 12) | (UInt32(b1 & 0x3F) << 6) | UInt32(b2 & 0x3F)",
			"          if unit >= 0xF000 && unit <= 0xF7FF { return Int32(0xD800 + (unit - 0xF000)) }",
			"          return Int32(unit)",
			"        }",
			"        u += 1; i += 3",
			"      } else {",
			"        if u == target || u + 1 == target {",
			"          let b1 = buf[i + 1]",
			"          let b2 = buf[i + 2]",
			"          let b3 = buf[i + 3]",
			"          let cp = ((UInt32(b0 & 0x07) << 18) | (UInt32(b1 & 0x3F) << 12) | (UInt32(b2 & 0x3F) << 6) | UInt32(b3 & 0x3F)) - 0x10000",
			"          return u == target ? Int32(0xD800 + (cp >> 10)) : Int32(0xDC00 + (cp & 0x3FF))",
			"        }",
			"        u += 2; i += 4",
			"      }",
			"    }",
			"    return -1",
			"  }) { return code }",
			"  var cur = 0",
			"  for unit in s.utf16 {",
			"    if cur == target {",
			"      if unit >= 0xF000 && unit <= 0xF7FF { return Int32(0xD800 + (unit - 0xF000)) }",
			"      return Int32(unit)",
			"    }",
			"    cur += 1",
			"  }",
			"  return -1",
			"}",
			"",
			"@inline(__always) public func boringToUtf16(_ s: String) -> [UInt16] {",
			"  if let units = s.utf8.withContiguousStorageIfAvailable({ buf -> [UInt16] in",
			"    let byteLen = buf.count",
			"    var out: [UInt16] = []",
			"    out.reserveCapacity(byteLen)",
			"    var i = 0",
			"    while i < byteLen {",
			"      let b0 = buf[i]",
			"      if b0 < 0x80 {",
			"        out.append(UInt16(b0))",
			"        i += 1",
			"      } else if b0 < 0xE0 {",
			"        let b1 = buf[i + 1]",
			"        out.append(UInt16((UInt32(b0 & 0x1F) << 6) | UInt32(b1 & 0x3F)))",
			"        i += 2",
			"      } else if b0 < 0xF0 {",
			"        let b1 = buf[i + 1]",
			"        let b2 = buf[i + 2]",
			"        let unit = (UInt32(b0 & 0x0F) << 12) | (UInt32(b1 & 0x3F) << 6) | UInt32(b2 & 0x3F)",
			"        if unit >= 0xF000 && unit <= 0xF7FF { out.append(UInt16(0xD800 + (unit - 0xF000))) }",
			"        else { out.append(UInt16(unit)) }",
			"        i += 3",
			"      } else {",
			"        let b1 = buf[i + 1]",
			"        let b2 = buf[i + 2]",
			"        let b3 = buf[i + 3]",
			"        let cp = ((UInt32(b0 & 0x07) << 18) | (UInt32(b1 & 0x3F) << 12) | (UInt32(b2 & 0x3F) << 6) | UInt32(b3 & 0x3F)) - 0x10000",
			"        out.append(UInt16(0xD800 + (cp >> 10)))",
			"        out.append(UInt16(0xDC00 + (cp & 0x3FF)))",
			"        i += 4",
			"      }",
			"    }",
			"    return out",
			"  }) { return units }",
			"  return Array(s.utf16)",
			"}",
			"",
			"@inline(__always) public func boringUtf16At(_ units: [UInt16], _ idx: Int32) -> Int32 {",
			"  let i = Int(idx)",
			"  return (i >= 0 && i < units.count) ? Int32(units[i]) : -1",
			"}",
			"",
			"public let boringAsciiChars: [String] = (0..<128).map { String(decoding: [UInt8($0)], as: UTF8.self) }",
			"",
			"@inline(__always) public func boringFromCharCode(_ code: Int32) -> String {",
			"  let u = UInt32(bitPattern: code)",
			"  if u < 128 { return boringAsciiChars[Int(u)] }",
			"  if u >= 0xD800 && u <= 0xDFFF {",
			"    return String(UnicodeScalar(0xF000 + (u - 0xD800))!)",
			"  }",
			"  if u <= 0xFFFF {",
			"    return String(decoding: [UInt16(u)], as: UTF16.self)",
			"  }",
			"  if let scalar = UnicodeScalar(u) {",
			"    return String(scalar)",
			"  }",
			"  return \"\"",
			"}",
			"",
			"@inline(__always) public func boringRange(_ start: Int32, _ end: Int32) -> Range<Int32> {",
			"  return start < end ? start..<end : 0..<0",
			"}",
			"",
			"@inline(__always) public func boringRange(_ start: Int64, _ end: Int64) -> Range<Int64> {",
			"  return start < end ? start..<end : 0..<0",
			"}",
			"",
			"@inline(__always) public func boringArraySet<T>(_ arr: inout [T], _ idx: Int, _ val: T) {",
			"  if idx == arr.count {",
			"    arr.append(val)",
			"  } else {",
			"    arr[idx] = val",
			"  }",
			"}",
			"",
			"@inline(__always) public func boringArraySet<T>(_ arr: inout [T?], _ idx: Int, _ val: T?) {",
			"  if idx >= arr.count {",
			"    arr.append(contentsOf: repeatElement(nil, count: idx - arr.count))",
			"    arr.append(val)",
			"  } else {",
			"    arr[idx] = val",
			"  }",
			"}",
			"",
			"@inline(__always) public func boringArrayRemove<T: Equatable>(_ arr: inout [T], _ val: T) -> Bool {",
			"  if let idx = arr.firstIndex(of: val) {",
			"    arr.remove(at: idx)",
			"    return true",
			"  }",
			"  return false",
			"}",
			"",
			"@inline(__always) public func boringArrayJoin(_ arr: [String], _ sep: String) -> String {",
			"  return arr.joined(separator: sep)",
			"}",
			"",
			"@inline(__always) public func boringArrayJoin<T>(_ arr: [T], _ sep: String) -> String {",
			"  return arr.map { String(describing: $0) }.joined(separator: sep)",
			"}",
			"",
			"@inline(__always) public func boringEnvGet(_ key: String) -> String? {",
			"  #if canImport(Glibc) || canImport(Darwin)",
			"  return key.withCString { k in",
			"    guard let value = getenv(k) else { return nil }",
			"    return String(cString: value)",
			"  }",
			"  #elseif canImport(CRT)",
			"  return key.withCString { k in",
			"    var buffer: UnsafeMutablePointer<CChar>? = nil",
			"    var count: Int = 0",
			"    if _dupenv_s(&buffer, &count, k) == 0, let buffer {",
			"      defer { free(buffer) }",
			"      return String(cString: buffer)",
			"    }",
			"    return nil",
			"  }",
			"  #else",
			"  return nil",
			"  #endif",
			"}",
			"",
			"@inline(__always) public func boringEnvSet(_ key: String, _ value: String) {",
			"  #if canImport(Glibc) || canImport(Darwin)",
			"  _ = key.withCString { k in",
			"    value.withCString { v in setenv(k, v, 1) }",
			"  }",
			"  #elseif canImport(CRT)",
			"  _ = key.withCString { k in",
			"    value.withCString { v in _putenv_s(k, v) }",
			"  }",
			"  #endif",
			"}",
			"",
			"@inline(__always) public func boringEnvRemove(_ key: String) {",
			"  #if canImport(Glibc) || canImport(Darwin)",
			"  _ = key.withCString { k in unsetenv(k) }",
			"  #elseif canImport(CRT)",
			"  let pair = key + \"=\"",
			"  _ = pair.withCString { k in _putenv(k) }",
			"  #endif",
			"}",
			"",
			"extension Array where Element: Equatable {",
			"  @inline(__always) public func indexOf(_ x: Element, _ fromIndex: Int32 = 0) -> Int32 {",
			"    let start = Swift.max(0, Int(fromIndex))",
			"    if start >= self.count { return -1 }",
			"    var i = start",
			"    while i < self.count {",
			"      if self[i] == x { return Int32(i) }",
			"      i += 1",
			"    }",
			"    return -1",
			"  }",
			"}",
			"",
			"public enum Test {",
			"  @inline(never) public static func ok(_ cond: Bool, _ msg: String? = nil) {",
			"    if !cond { fatalError(msg ?? \"Test.ok failed\") }",
			"  }",
			"  @inline(never) public static func fail(_ msg: String? = nil) {",
			"    fatalError(msg ?? \"Test.fail\")",
			"  }",
			"  @inline(never) public static func equals<T: Equatable>(_ expected: T, _ actual: T, _ msg: String? = nil) {",
			"    if expected != actual { fatalError(msg ?? \"Test.equals failed: expected \\(expected), got \\(actual)\") }",
			"  }",
			"  @inline(never) public static func equals(_ expected: Double, _ actual: Int32, _ msg: String? = nil) {",
			"    equals(expected, Double(actual), msg)",
			"  }",
			"  @inline(never) public static func equals(_ expected: Int32, _ actual: Double, _ msg: String? = nil) {",
			"    equals(Double(expected), actual, msg)",
			"  }",
			"  @inline(never) public static func equals<T>(_ expected: T, _ actual: T, _ msg: String? = nil) {",
			"    if String(describing: expected) != String(describing: actual) {",
			"      fatalError(msg ?? \"Test.equals failed: expected \\(expected), got \\(actual)\")",
			"    }",
			"  }",
			"  @inline(never) public static func equalsFloat(_ expected: Double, _ actual: Double, _ eps: Double = 1e-6, _ msg: String? = nil) {",
			"    if abs(expected - actual) > eps { fatalError(msg ?? \"Test.equalsFloat failed: expected \\(expected), got \\(actual)\") }",
			"  }",
			"  @discardableResult @inline(never) public static func expectErr<T, E: Error>(_ result: " + swiftResultTy + "<T, E>, _ msg: String? = nil) -> E {",
			"    if case .failure(let err) = result { return err }",
			"    fatalError(msg ?? \"Test.expectErr failed: expected failure, got success\")",
			"  }",
			"}",
			"",
			"public enum Type {",
			"  @inline(__always) public static func enumConstructor<T>(_ e: T) -> String {",
			"    let s = String(describing: e)",
			"    if let idx = s.firstIndex(of: \"(\") { return String(s[..<idx]) }",
			"    return s",
			"  }",
			"  @inline(__always) public static func enumConstructor<T>(_ e: T?) -> String {",
			"    guard let unwrapped = e else { return \"\" }",
			"    return enumConstructor(unwrapped)",
			"  }",
			"}",
			"",
			"public enum Std {",
			"  @inline(__always) public static func isOfType<T, U>(_ value: T, _ type: U.Type) -> Bool { return value is U }",
			"  @inline(__always) public static func int(_ x: Double) -> Int32 { return x.isFinite ? Int32(x) : 0 }",
			"  @inline(__always) public static func string(_ x: Double) -> String {",
			"    if x.isNaN { return \"NaN\" }",
			"    if x.isInfinite { return x < 0 ? \"-Infinity\" : \"Infinity\" }",
			"    return String(describing: x)",
			"  }",
			"  @inline(__always) public static func string(_ x: Float) -> String {",
			"    if x.isNaN { return \"NaN\" }",
			"    if x.isInfinite { return x < 0 ? \"-Infinity\" : \"Infinity\" }",
			"    return String(describing: x)",
			"  }",
			"  @inline(__always) public static func string(_ x: Double?) -> String { guard let v = x else { return \"null\" }; return string(v) }",
			"  @inline(__always) public static func string(_ x: Float?) -> String { guard let v = x else { return \"null\" }; return string(v) }",
			"  @inline(__always) public static func string<T>(_ x: T) -> String { return String(describing: x) }",
			"  @inline(__always) public static func string<T>(_ x: T?) -> String { guard let v = x else { return \"null\" }; return String(describing: v) }",
			"  @inline(__always) public static func parseInt(_ s: String) -> Int32? {",
			"    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)",
			"    if t.hasPrefix(\"0x\") || t.hasPrefix(\"0X\") { return Int32(t.dropFirst(2), radix: 16) }",
			"    if t.hasPrefix(\"-0x\") || t.hasPrefix(\"-0X\") { return Int32(t.dropFirst(3), radix: 16).map { -$0 } }",
			"    return Int32(t)",
			"  }",
			"  @inline(__always) public static func parseFloat(_ s: String) -> Double {",
			"    return Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) ?? .nan",
			"  }",
			"}",
			"",
			"public enum StringTools {",
			"  @inline(__always) public static func startsWith(_ s: String, _ prefix: String) -> Bool { return prefix.isEmpty || s.hasPrefix(prefix) }",
			"  @inline(__always) public static func endsWith(_ s: String, _ suffix: String) -> Bool { return suffix.isEmpty || s.hasSuffix(suffix) }",
			"  @inline(__always) public static func trim(_ s: String) -> String { return ltrim(rtrim(s)) }",
			"  @inline(__always) public static func ltrim(_ s: String) -> String {",
			"    var i = s.startIndex",
			"    while i < s.endIndex && (s[i] == \" \" || s[i] == \"\\t\" || s[i] == \"\\n\" || s[i] == \"\\r\") { i = s.index(after: i) }",
			"    return String(s[i...])",
			"  }",
			"  @inline(__always) public static func rtrim(_ s: String) -> String {",
			"    var i = s.endIndex",
			"    while i > s.startIndex {",
			"      let prev = s.index(before: i)",
			"      let c = s[prev]",
			"      if c == \" \" || c == \"\\t\" || c == \"\\n\" || c == \"\\r\" { i = prev } else { break }",
			"    }",
			"    return String(s[..<i])",
			"  }",
			"  @inline(__always) public static func replace(_ s: String, _ sub: String, _ by: String) -> String {",
			"    return sub.isEmpty ? s : s.replacingOccurrences(of: sub, with: by)",
			"  }",
			"  @inline(__always) public static func isSpace(_ s: String, _ pos: Int32) -> Bool {",
			"    let c = boringCharCodeAt(s, pos)",
			"    return (c >= 9 && c <= 13) || c == 32",
			"  }",
			"  @inline(__always) public static func fastCodeAt(_ s: String, _ pos: Int32) -> Int32 {",
			"    return boringCharCodeAt(s, pos)",
			"  }",
			"  @inline(__always) public static func hex(_ n: Int32, _ digits: Int32 = 0) -> String {",
			"    let u = UInt32(bitPattern: n)",
			"    var s = String(u, radix: 16, uppercase: true)",
			"    let d = Int(digits)",
			"    while s.count < d { s = \"0\" + s }",
			"    return s",
			"  }",
			"  @inline(__always) public static func lpad(_ s: String, _ c: String, _ l: Int32) -> String {",
			"    if c.isEmpty { return s }",
			"    var out = s",
			"    let target = Int(l)",
			"    while Int(boringStrLen(out)) < target { out = c + out }",
			"    return out",
			"  }",
			"  @inline(__always) public static func rpad(_ s: String, _ c: String, _ l: Int32) -> String {",
			"    if c.isEmpty { return s }",
			"    var out = s",
			"    let target = Int(l)",
			"    while Int(boringStrLen(out)) < target { out = out + c }",
			"    return out",
			"  }",
			"}",
			"",
			"public typealias Bytes = [UInt8]",
			"public extension Array where Element == UInt8 {",
			"  @inline(__always) static func concat(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] { return a + b }",
			"  @inline(__always) static func ofString(_ s: String) -> [UInt8] { return Array(s.utf8) }",
			"  @inline(__always) static func alloc(_ length: Int32) -> [UInt8] { return Array(repeating: 0, count: Swift.max(0, Int(length))) }",
			"  @inline(__always) static func ofData(_ d: [UInt8]) -> [UInt8] { return d }",
			"}",
			"",
			"extension Array {",
			"  @inline(__always) public func concat(_ other: [Element]) -> [Element] {",
			"    var out = self",
			"    out.append(contentsOf: other)",
			"    return out",
			"  }",
			"  @inline(__always) public mutating func unshift(_ x: Element) {",
			"    self.insert(x, at: 0)",
			"  }",
			"  @inline(__always) public mutating func shift() -> Element? {",
			"    if self.isEmpty { return nil }",
			"    return self.removeFirst()",
			"  }",
			"  @inline(__always) public func slice(_ pos: Int32, _ end: Int32? = nil) -> [Element] {",
			"    let n = self.count",
			"    var s = Int(pos)",
			"    if s < 0 { s = Swift.max(0, n + s) }",
			"    if s > n { return [] }",
			"    var e = end.map { Int($0) } ?? n",
			"    if e < 0 { e = n + e }",
			"    e = Swift.min(n, e)",
			"    if e <= s { return [] }",
			"    return Array(self[s..<e])",
			"  }",
			"  @inline(__always) public mutating func splice(_ pos: Int32, _ len: Int32) -> [Element] {",
			"    let n = self.count",
			"    if len <= 0 { return [] }",
			"    var s = Int(pos)",
			"    if s < 0 { s = Swift.max(0, n + s) }",
			"    if s >= n { return [] }",
			"    let e = Swift.min(n, s + Int(len))",
			"    let removed = Array(self[s..<e])",
			"    self.removeSubrange(s..<e)",
			"    return removed",
			"  }",
			"}",
			"",
			"public typealias Map<K: Hashable, V> = Dictionary<K, V>",
			"",
			"extension Dictionary {",
			"  @inline(__always) public static func new() -> [Key: Value] { return [:] }",
			"  @inline(__always) public mutating func set(_ key: Key, _ value: Value) { self[key] = value }",
			"  @inline(__always) public mutating func remove(_ key: Key) { self.removeValue(forKey: key) }",
			"  @inline(__always) public func insert(_ key: Key, _ value: Value) -> [Key: Value] { var next = self; next[key] = value; return next }",
			"  @inline(__always) public func get(_ key: Key) -> Value? { return self[key] }",
			"  @inline(__always) public func exists(_ key: Key) -> Bool { return self[key] != nil }",
			"  @inline(__always) public var length: Int32 { return Int32(self.count) }",
			"}",
			"",
			"extension Set {",
			"  @inline(__always) public static func new() -> Set<Element> { return Set<Element>() }",
			"  @inline(__always) public func insert(_ member: Element) -> Set<Element> { return self.union([member]) }",
			"  @inline(__always) public var length: Int32 { return Int32(self.count) }",
			"}",
			"",
			"extension Array where Element == UInt8 {",
			"  @inline(__always) public func get(_ pos: Int32) -> Int32 { return Int32(self[Int(pos)]) }",
			"  @inline(__always) public mutating func set(_ pos: Int32, _ value: Int32) { self[Int(pos)] = UInt8(value & 0xFF) }",
			"  @inline(__always) public func getString(_ pos: Int32, _ len: Int32) -> String {",
			"    let start = Int(pos)",
			"    let end = Swift.min(self.count, start + Int(len))",
			"    if end <= start { return \"\" }",
			"    return String(decoding: self[start..<end], as: UTF8.self)",
			"  }",
			"  @inline(__always) public func sub(_ pos: Int32, _ len: Int32) -> [UInt8] {",
			"    let start = Int(pos)",
			"    let end = Swift.min(self.count, start + Int(len))",
			"    if end <= start { return [] }",
			"    return Swift.Array(self[start..<end])",
			"  }",
			"  @inline(__always) public func toHex() -> String {",
			"    let hex: [Character] = Swift.Array<Character>(\"0123456789abcdef\")",
			"    var out = \"\"",
			"    out.reserveCapacity(self.count * 2)",
			"    for b in self {",
			"      out.append(hex[Int(b >> 4)])",
			"      out.append(hex[Int(b & 0x0f)])",
			"    }",
			"    return out",
			"  }",
			"  @inline(__always) public mutating func fill(_ pos: Int32, _ len: Int32, _ value: Int32) {",
			"    let start = Int(pos)",
			"    let end = Swift.min(self.count, start + Int(len))",
			"    let byte = UInt8(truncatingIfNeeded: value)",
			"    var i = start",
			"    while i < end { self[i] = byte; i += 1 }",
			"  }",
			"  @inline(__always) public mutating func blit(_ pos: Int32, _ src: [UInt8], _ srcpos: Int32, _ len: Int32) {",
			"    let n = Int(len)",
			"    if n <= 0 { return }",
			"    let dstStart = Int(pos)",
			"    let srcStart = Int(srcpos)",
			"    let copy = Swift.Array(src[srcStart..<(srcStart + n)])",
			"    for i in 0..<n { self[dstStart + i] = copy[i] }",
			"  }",
			"}",
			"",
			"extension Int64 {",
			"  @inline(__always) public static func make(_ high: Int32, _ low: Int32) -> Int64 {",
			"    return Int64(bitPattern: (UInt64(UInt32(bitPattern: high)) << 32) | UInt64(UInt32(bitPattern: low)))",
			"  }",
			"  @inline(__always) public static func get_low(_ v: Int64) -> Int32 { return Int32(truncatingIfNeeded: v) }",
			"  @inline(__always) public static func get_high(_ v: Int64) -> Int32 { return Int32(truncatingIfNeeded: v >> 32) }",
			"  @inline(__always) public static func getLow(_ v: Int64) -> Int32 { return Int32(truncatingIfNeeded: v) }",
			"  @inline(__always) public static func getHigh(_ v: Int64) -> Int32 { return Int32(truncatingIfNeeded: v >> 32) }",
			"  @inline(__always) public static func mul(_ a: Int64, _ b: Int64) -> Int64 { return a &* b }",
			"  @inline(__always) public static func and(_ a: Int64, _ b: Int64) -> Int64 { return a & b }",
			"  @inline(__always) public static func or(_ a: Int64, _ b: Int64) -> Int64 { return a | b }",
			"  @inline(__always) public static func xor(_ a: Int64, _ b: Int64) -> Int64 { return a ^ b }",
			"  @inline(__always) public static func complement(_ a: Int64) -> Int64 { return ~a }",
			"  @inline(__always) public static func neg(_ a: Int64) -> Int64 { return 0 &- a }",
			"  @inline(__always) public static func shr(_ a: Int64, _ b: Int32) -> Int64 { return a &>> Int64(b) }",
			"  @inline(__always) public static func eq(_ a: Int64, _ b: Int64) -> Bool { return a == b }",
			"  @inline(__always) public static func neq(_ a: Int64, _ b: Int64) -> Bool { return a != b }",
			"  @inline(__always) public static func lt(_ a: Int64, _ b: Int64) -> Bool { return a < b }",
			"  @inline(__always) public static func lte(_ a: Int64, _ b: Int64) -> Bool { return a <= b }",
			"  @inline(__always) public static func gt(_ a: Int64, _ b: Int64) -> Bool { return a > b }",
			"}",
			"",
			"public enum Console {",
			"  public static func log(_ message: Any) { print(message) }",
			"  public static func println(_ message: Any) { print(message) }",
			"  public static func error(_ message: Any) {",
			"    if let data = (String(describing: message) + \"\\n\").data(using: .utf8) {",
			"      FileHandle.standardError.write(data)",
			"    }",
			"  }",
			"}",
			"",
			"public struct ProcessEnv {",
			"  public let name: String",
			"  public let value: String",
			"  public init(name: String, value: String) { self.name = name; self.value = value }",
			"}",
			"",
			"public struct ProcessResult {",
			"  public let exitCode: Int32",
			"  public var code: Int32 { return exitCode }",
			"  public let stdout: String",
			"  public let stderr: String",
			"  public let ok: Bool",
			"  public init(exitCode: Int32, stdout: String, stderr: String) {",
			"    self.exitCode = exitCode; self.stdout = stdout; self.stderr = stderr; self.ok = exitCode == 0",
			"  }",
			"}",
			"",
			"public enum Process {",
			"  public static func args() -> [String] { return Array(CommandLine.arguments.dropFirst()) }",
			"  public static func exit(_ code: Int32) -> Never { Foundation.exit(code) }",
			"  public static func cwd() -> String { return FileManager.default.currentDirectoryPath }",
			"  public static func platform() -> String {",
			"    #if os(Windows)",
			"    return \"windows\"",
			"    #elseif os(macOS)",
			"    return \"macos\"",
			"    #else",
			"    return \"linux\"",
			"    #endif",
			"  }",
			"  public static func run(_ command: String, _ args: [String], _ cwd: String, _ env: [ProcessEnv]) -> ProcessResult {",
			"    let proc = Foundation.Process()",
			"    proc.executableURL = URL(fileURLWithPath: \"/usr/bin/env\")",
			"    proc.arguments = [command] + args",
			"    if !cwd.isEmpty { proc.currentDirectoryURL = URL(fileURLWithPath: cwd) }",
			"    if !env.isEmpty {",
			"      var envMap = ProcessInfo.processInfo.environment",
			"      for entry in env { envMap[entry.name] = entry.value }",
			"      proc.environment = envMap",
			"    }",
			"    let outPipe = Pipe(); let errPipe = Pipe()",
			"    proc.standardOutput = outPipe; proc.standardError = errPipe",
			"    do {",
			"      try proc.run()",
			"      let outData = outPipe.fileHandleForReading.readDataToEndOfFile()",
			"      let errData = errPipe.fileHandleForReading.readDataToEndOfFile()",
			"      proc.waitUntilExit()",
			"      let outStr = String(data: outData, encoding: .utf8) ?? \"\"",
			"      let errStr = String(data: errData, encoding: .utf8) ?? \"\"",
			"      return ProcessResult(exitCode: proc.terminationStatus, stdout: outStr, stderr: errStr)",
			"    } catch {",
			"      return ProcessResult(exitCode: -1, stdout: \"\", stderr: String(describing: error))",
			"    }",
			"  }",
			"}",
			"",
			"public enum Graphemes {",
			"  public static func count(_ text: String) -> Int32 { return Int32(text.count) }",
			"  public static func parts(_ text: String) -> [String] { return text.map { String($0) } }",
			"  public static func at(_ text: String, _ index: Int32) -> String {",
			"    let i = Int(index)",
			"    if i < 0 || i >= text.count { return \"\" }",
			"    return String(text[text.index(text.startIndex, offsetBy: i)])",
			"  }",
			"  public static func slice(_ text: String, _ from: Int32, _ to: Int32) -> String {",
			"    let len = text.count",
			"    let start = Swift.max(0, Swift.min(len, Int(from)))",
			"    let end = Swift.max(start, Swift.min(len, Int(to)))",
			"    let s = text.index(text.startIndex, offsetBy: start)",
			"    let e = text.index(text.startIndex, offsetBy: end)",
			"    return String(text[s..<e])",
			"  }",
			"  public static func boundaries(_ text: String) -> [Int32] {",
			"    var out: [Int32] = [0]",
			"    var offset: Int32 = 0",
			"    for ch in text {",
			"      offset += Int32(ch.utf16.count)",
			"      out.append(offset)",
			"    }",
			"    return out",
			"  }",
			"}",
			""
		];
		if (!hasDeclaredShortType(prog, "Fs")) {
			var fsLines:Array<String> = [
			"public enum Fs {",
			"  public static func exists(_ path: String) -> Bool {",
			"    return FileManager.default.fileExists(atPath: path)",
			"  }",
			"  public static func isDirectory(_ path: String) -> Bool {",
			"    var isDir: ObjCBool = false",
			"    return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue",
			"  }",
			hasModule(prog, "std.FsError")
				? "  private static func fsErr(_ op: String, _ path: String, _ error: Error) -> FsError {"
				: "  private static func fsErr(_ op: String, _ path: String, _ error: Error) -> BoringException {",
			hasModule(prog, "std.FsError")
				? "    let ns = error as NSError"
				: "    return BoringException(String(describing: error))",
			hasModule(prog, "std.FsError")
				? "    let detail = ns.localizedDescription"
				: "  }",
			hasModule(prog, "std.FsError")
				? "    if ns.domain == NSCocoaErrorDomain {"
				: "",
			hasModule(prog, "std.FsError")
				? "      if ns.code == NSFileReadNoSuchFileError || ns.code == NSFileNoSuchFileError { return FsError.NotFound(op, path, detail) }"
				: "",
			hasModule(prog, "std.FsError")
				? "      if ns.code == NSFileReadNoPermissionError || ns.code == NSFileWriteNoPermissionError { return FsError.PermissionDenied(op, path, detail) }"
				: "",
			hasModule(prog, "std.FsError")
				? "      if ns.code == NSFileWriteFileExistsError { return FsError.AlreadyExists(op, path, detail) }"
				: "",
			hasModule(prog, "std.FsError")
				? "    } else if ns.domain == NSPOSIXErrorDomain {"
				: "",
			hasModule(prog, "std.FsError")
				? "      if ns.code == Int(ENOENT) { return FsError.NotFound(op, path, detail) }"
				: "",
			hasModule(prog, "std.FsError")
				? "      if ns.code == Int(ENOTDIR) { return FsError.NotDirectory(op, path, detail) }"
				: "",
			hasModule(prog, "std.FsError")
				? "      if ns.code == Int(EACCES) || ns.code == Int(EPERM) { return FsError.PermissionDenied(op, path, detail) }"
				: "",
			hasModule(prog, "std.FsError")
				? "      if ns.code == Int(EEXIST) { return FsError.AlreadyExists(op, path, detail) }"
				: "",
			hasModule(prog, "std.FsError")
				? "      if ns.code == Int(EINVAL) { return FsError.InvalidInput(op, path, detail) }"
				: "",
			hasModule(prog, "std.FsError")
				? "      if ns.code == Int(EISDIR) { return FsError.IsDirectory(op, path, detail) }"
				: "",
			hasModule(prog, "std.FsError")
				? "    }"
				: "",
			hasModule(prog, "std.FsError")
				? "    return FsError.Other(op, path, detail)"
				: "",
			hasModule(prog, "std.FsError")
				? "  }"
				: "",
			hasModule(prog, "std.FsError")
				? "  public static func readDir(_ path: String) -> " + swiftResultTy + "<[String], FsError> {"
				: "  public static func readDir(_ path: String) -> " + swiftResultTy + "<[String], BoringException> {",
			"    do {",
			"      return .success(try FileManager.default.contentsOfDirectory(atPath: path).sorted())",
			"    } catch {",
			"      return .failure(fsErr(\"readDir\", path, error))",
			"    }",
			"  }",
			hasModule(prog, "std.FsError")
				? "  public static func readText(_ path: String) -> " + swiftResultTy + "<String, FsError> {"
				: "  public static func readText(_ path: String) -> " + swiftResultTy + "<String, BoringException> {",
			"    do {",
			"      return .success(try String(contentsOfFile: path, encoding: .utf8))",
			"    } catch {",
			"      return .failure(fsErr(\"readText\", path, error))",
			"    }",
			"  }",
			hasModule(prog, "std.FsError")
				? "  public static func makeDirs(_ path: String) -> " + swiftResultTy + "<Bool, FsError> {"
				: "  public static func makeDirs(_ path: String) -> " + swiftResultTy + "<Bool, BoringException> {",
			"    do {",
			"      try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)",
			"      return .success(true)",
			"    } catch {",
			"      return .failure(fsErr(\"makeDirs\", path, error))",
			"    }",
			"  }",
			hasModule(prog, "std.FsError")
				? "  public static func writeText(_ path: String, _ content: String) -> " + swiftResultTy + "<Bool, FsError> {"
				: "  public static func writeText(_ path: String, _ content: String) -> " + swiftResultTy + "<Bool, BoringException> {",
			"    do {",
			"      try content.write(toFile: path, atomically: true, encoding: .utf8)",
			"      return .success(true)",
			"    } catch {",
			"      return .failure(fsErr(\"writeText\", path, error))",
			"    }",
			"  }",
			hasModule(prog, "std.FsError")
				? "  public static func appendText(_ path: String, _ content: String) -> " + swiftResultTy + "<Bool, FsError> {"
				: "  public static func appendText(_ path: String, _ content: String) -> " + swiftResultTy + "<Bool, BoringException> {",
			"    do {",
			"      let existing = FileManager.default.fileExists(atPath: path) ? (try String(contentsOfFile: path, encoding: .utf8)) : \"\"",
			"      try (existing + content).write(toFile: path, atomically: true, encoding: .utf8)",
			"      return .success(true)",
			"    } catch {",
			"      return .failure(fsErr(\"appendText\", path, error))",
			"    }",
			"  }",
			hasModule(prog, "std.FsError")
				? "  public static func deleteFile(_ path: String) -> " + swiftResultTy + "<Bool, FsError> {"
				: "  public static func deleteFile(_ path: String) -> " + swiftResultTy + "<Bool, BoringException> {",
			"    do {",
			"      try FileManager.default.removeItem(atPath: path)",
			"      return .success(true)",
			"    } catch {",
			"      return .failure(fsErr(\"deleteFile\", path, error))",
			"    }",
			"  }",
			hasModule(prog, "std.FsError")
				? "  public static func deleteTree(_ path: String) -> " + swiftResultTy + "<Bool, FsError> {"
				: "  public static func deleteTree(_ path: String) -> " + swiftResultTy + "<Bool, BoringException> {",
			"    do {",
			"      if FileManager.default.fileExists(atPath: path) {",
			"        try FileManager.default.removeItem(atPath: path)",
			"      }",
			"      return .success(true)",
			"    } catch {",
			"      return .failure(fsErr(\"deleteTree\", path, error))",
			"    }",
			"  }",
			hasModule(prog, "std.FsError")
				? "  public static func rename(_ src: String, _ dst: String) -> " + swiftResultTy + "<Bool, FsError> {"
				: "  public static func rename(_ src: String, _ dst: String) -> " + swiftResultTy + "<Bool, BoringException> {",
			"    do {",
			"      if FileManager.default.fileExists(atPath: dst) {",
			"        try FileManager.default.removeItem(atPath: dst)",
			"      }",
			"      try FileManager.default.moveItem(atPath: src, toPath: dst)",
			"      return .success(true)",
			"    } catch {",
			"      return .failure(fsErr(\"rename\", src, error))",
			"    }",
			"  }",
			"}"
			];
			for (fl in fsLines) lines.push(fl);
		}
		var helperTailLines:Array<String> = [
			"",
			"public enum FPHelper {",
			"  @inline(__always) public static func doubleToI64(_ v: Double) -> Int64 { return Int64(bitPattern: v.bitPattern) }",
			"  @inline(__always) public static func i64ToDouble(_ low: Int32, _ high: Int32) -> Double {",
			"    let bits = (UInt64(UInt32(bitPattern: high)) << 32) | UInt64(UInt32(bitPattern: low))",
			"    return Double(bitPattern: bits)",
			"  }",
			"  @inline(__always) public static func floatToI32(_ v: Float) -> Int32 { return Int32(bitPattern: v.bitPattern) }",
			"  @inline(__always) public static func floatToI32(_ v: Double) -> Int32 { return Int32(bitPattern: Float(v).bitPattern) }",
			"  @inline(__always) public static func i32ToFloat(_ v: Int32) -> Double { return Double(Float(bitPattern: UInt32(bitPattern: v))) }",
			"}",
			"",
			"@_disfavoredOverload @inline(__always) public func floor(_ x: Double) -> Double { return Foundation.floor(x) }",
			"@inline(__always) public func floor(_ x: Double) -> Int32 { return Int32(Foundation.floor(x)) }",
			"@_disfavoredOverload @inline(__always) public func ceil(_ x: Double) -> Double { return Foundation.ceil(x) }",
			"@inline(__always) public func ceil(_ x: Double) -> Int32 { return Int32(Foundation.ceil(x)) }",
			"@inline(__always) public func sqrt(_ x: Double) -> Double { return Foundation.sqrt(x) }",
			"@inline(__always) public func pow(_ x: Double, _ y: Double) -> Double { return Foundation.pow(x, y) }",
			"@_disfavoredOverload @inline(__always) public func round(_ x: Double) -> Double { return Foundation.round(x) }",
			"@inline(__always) public func round(_ x: Double) -> Int32 { return Int32(Foundation.round(x)) }",
			""
		];
		for (hl in helperTailLines) lines.push(hl);
		if (programHasBeepModules(prog) && !programHasNonBeepModules(prog)) {
			lines.push("open class BoringException: Error, @unchecked Sendable {");
			lines.push("  public let message: String");
			lines.push("  public init(_ message: String) { self.message = message }");
			lines.push("}");
			lines.push("public protocol BoringSortedComparable {");
			lines.push("  func boringCompareTo(_ other: Any) -> Int32");
			lines.push("}");
			lines.push("");
		}
		if (!hasModule(prog, "haxe.crypto.Sha256")) {
			var shaLines:Array<String> = [
				"public enum Sha256 {",
				"  private static let k: [UInt32] = [",
				"    0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,",
				"    0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,",
				"    0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,",
				"    0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,",
				"    0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,",
				"    0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,",
				"    0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,",
				"    0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2",
				"  ]",
				"  @inline(__always) private static func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { return (x >> n) | (x << (32 - n)) }",
				"  public static func make(_ input: [UInt8]) -> [UInt8] {",
				"    var msg = input",
				"    let bitLen = UInt64(msg.count) * 8",
				"    msg.append(0x80)",
				"    while (msg.count % 64) != 56 { msg.append(0) }",
				"    for shift in stride(from: 56, through: 0, by: -8) { msg.append(UInt8(truncatingIfNeeded: bitLen >> UInt64(shift))) }",
				"    var h0: UInt32 = 0x6a09e667",
				"    var h1: UInt32 = 0xbb67ae85",
				"    var h2: UInt32 = 0x3c6ef372",
				"    var h3: UInt32 = 0xa54ff53a",
				"    var h4: UInt32 = 0x510e527f",
				"    var h5: UInt32 = 0x9b05688c",
				"    var h6: UInt32 = 0x1f83d9ab",
				"    var h7: UInt32 = 0x5be0cd19",
				"    var w = [UInt32](repeating: 0, count: 64)",
				"    var off = 0",
				"    while off < msg.count {",
				"      for i in 0..<16 {",
				"        let b = off + i * 4",
				"        w[i] = (UInt32(msg[b]) << 24) | (UInt32(msg[b + 1]) << 16) | (UInt32(msg[b + 2]) << 8) | UInt32(msg[b + 3])",
				"      }",
				"      for i in 16..<64 {",
				"        let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)",
				"        let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)",
				"        w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1",
				"      }",
				"      var a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7",
				"      for i in 0..<64 {",
				"        let S1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)",
				"        let ch = (e & f) ^ ((~e) & g)",
				"        let temp1 = h &+ S1 &+ ch &+ k[i] &+ w[i]",
				"        let S0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)",
				"        let maj = (a & b) ^ (a & c) ^ (b & c)",
				"        let temp2 = S0 &+ maj",
				"        h = g; g = f; f = e; e = d &+ temp1; d = c; c = b; b = a; a = temp1 &+ temp2",
				"      }",
				"      h0 = h0 &+ a; h1 = h1 &+ b; h2 = h2 &+ c; h3 = h3 &+ d",
				"      h4 = h4 &+ e; h5 = h5 &+ f; h6 = h6 &+ g; h7 = h7 &+ h",
				"      off += 64",
				"    }",
				"    let words = [h0, h1, h2, h3, h4, h5, h6, h7]",
				"    var out = [UInt8]()",
				"    out.reserveCapacity(32)",
				"    for word in words {",
				"      out.append(UInt8((word >> 24) & 0xff))",
				"      out.append(UInt8((word >> 16) & 0xff))",
				"      out.append(UInt8((word >> 8) & 0xff))",
				"      out.append(UInt8(word & 0xff))",
				"    }",
				"    return out",
				"  }",
				"  public static func encode(_ s: String) -> String { return make(Array(s.utf8)).toHex() }",
				"}",
				""
			];
			var shi = 0;
			while (shi < shaLines.length) {
				lines.push(shaLines[shi]);
				shi = shi + 1;
			}
		}
		var scoped = emitModuleScopedHelpers(prog, includeModule);
		var si = 0;
		while (si < scoped.length) {
			lines.push(scoped[si]);
			si = si + 1;
		}
		return lines.join("\n");
	}

	/**
	 * Generates only the module-scoped per-enum, Result error, Hashable key,
	 * and abstract static helpers for modules matching `includeModule`.
	 * Used to emit `TestTastHelpers.swift` in split-output mode without
	 * duplicating the shared prelude from `TastHelpers.swift`.
	 */
	public static function emitScopedTastHelpers(prog:IrProgram, includeModule:String->Bool):String {
		var lines = emitModuleScopedHelpers(prog, includeModule);
		if (lines.length == 0) {
			return "";
		}
		var out:Array<String> = [
			"// Generated by the brbr Swift Target AST pipeline. Do not edit.",
			""
		];
		var i = 0;
		while (i < lines.length) {
			out.push(lines[i]);
			i = i + 1;
		}
		return out.join("\n");
	}

	static function emitModuleScopedHelpers(prog:IrProgram, includeModule:Null<String->Bool>):Array<String> {
		var lines:Array<String> = [];
		var mi = 0;
		while (mi < prog.modules.length) {
			var mod = prog.modules[mi];
			if (includeModule != null && !includeModule(mod.name)) {
				mi = mi + 1;
				continue;
			}
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDEnum(en) if (en.ctors.length > 0 && !SwiftLowerType.isStdResultEnum(en.fullName)):
						var tParams = "";
						if (en.typeParams.length > 0) {
							var names:Array<String> = [];
							var ti = 0;
							while (ti < en.typeParams.length) {
								names.push(en.typeParams[ti].name);
								ti = ti + 1;
							}
							tParams = "<" + names.join(", ") + ">";
						}
						var enumAccess = IrTypeUtil.hasFlag(en.metaFlags, DeclMetaFlags.PRIVATE) ? "internal" : "public";
						var shortEnumName = en.name;
						var eDot = shortEnumName.lastIndexOf(".");
						if (eDot >= 0) shortEnumName = shortEnumName.substr(eDot + 1);
						var enumSig = shortEnumName + tParams;
						lines.push("@inline(__always) " + enumAccess + " func boringEnumIndex" + tParams + "(_ v: " + enumSig + ") -> Int32 {");
						lines.push("  switch v {");
						var ci = 0;
						while (ci < en.ctors.length) {
							var ct = en.ctors[ci];
							lines.push("  case ." + ct.name + ": return " + Std.string(ct.index));
							ci = ci + 1;
						}
						lines.push("  }");
						lines.push("}");
						var hasPayload = false;
						ci = 0;
						while (ci < en.ctors.length) {
							if (en.ctors[ci].args.length > 0) hasPayload = true;
							ci = ci + 1;
						}
						if (hasPayload) {
							var typeLower = new SwiftLowerType();
							ci = 0;
							while (ci < en.ctors.length) {
								var ct = en.ctors[ci];
								if (ct.args.length > 0) {
									var ai = 0;
									while (ai < ct.args.length) {
										var binds:Array<String> = [];
										var bi = 0;
										while (bi < ct.args.length) {
											binds.push(bi == ai ? "let p" : "_");
											bi = bi + 1;
										}
										var argTyStr = SwiftPrinterType.printType(typeLower.lowerType(ct.args[ai].ty));
										var fnName = "boringEnumParam_" + shortEnumName + "_" + ct.name + "_" + Std.string(ai);
										lines.push("@inline(__always) " + enumAccess + " func " + fnName + tParams + "(_ v: " + enumSig + ") -> " + argTyStr + " {");
										lines.push("  switch v {");
										lines.push("  case ." + ct.name + "(" + binds.join(", ") + "): return p");
										lines.push("  default: fatalError(\"enum param mismatch\")");
										lines.push("  }");
										lines.push("}");
										ai = ai + 1;
									}
								}
								ci = ci + 1;
							}
						}
						lines.push("");
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		var resultErrEnums = collectResultErrorTypes(prog, includeModule);
		var rei = 0;
		while (rei < resultErrEnums.length) {
			lines.push("extension " + resultErrEnums[rei] + ": Error {}");
			rei = rei + 1;
		}
		if (resultErrEnums.length > 0) {
			lines.push("");
		}
		var hashableExts = collectHashableKeyExtensions(prog, includeModule);
		var hei = 0;
		while (hei < hashableExts.length) {
			lines.push(hashableExts[hei]);
			hei = hei + 1;
		}
		var absStaticExts = collectAbstractStaticExtensions(prog, includeModule);
		var asi = 0;
		while (asi < absStaticExts.length) {
			lines.push(absStaticExts[asi]);
			asi = asi + 1;
		}
		return lines;
	}

	static function collectAbstractStaticExtensions(prog:IrProgram, ?includeModule:Null<String->Bool>):Array<String> {
		var absNames:Array<String> = [];
		var mi = 0;
		while (mi < prog.modules.length) {
			var mod = prog.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDAbstract(abs):
						if (!containsStr(absNames, abs.name)) absNames.push(abs.name);
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		var out:Array<String> = [];
		var typeLower = new SwiftLowerType();
		var emitted:Array<String> = [];
		mi = 0;
		while (mi < prog.modules.length) {
			var mod = prog.modules[mi];
			if (includeModule != null && !includeModule(mod.name)) {
				mi = mi + 1;
				continue;
			}
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(cls) if (cls.name.length > 6 && cls.name.substr(cls.name.length - 6) == "_Impl_"):
						var baseName = cls.name.substr(0, cls.name.length - 6);
						if (containsStr(absNames, baseName) && cls.statics.length > 0) {
							var bodyLines:Array<String> = [];
							var si = 0;
							while (si < cls.statics.length) {
								var sf = cls.statics[si];
								switch (sf.kind) {
									case IFKVar(_, _):
										var key = baseName + "." + sf.name;
										if (!containsStr(emitted, key)) {
											emitted.push(key);
											var tyStr = SwiftPrinterType.printType(typeLower.lowerType(sf.ty));
											bodyLines.push("  public static var " + sf.name + ": " + tyStr + " { return " + cls.name + "." + sf.name + " }");
										}
									case _:
								}
								si = si + 1;
							}
							if (bodyLines.length > 0) {
								out.push("extension " + baseName + " {\n" + bodyLines.join("\n") + "\n}\n");
							}
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		return out;
	}

	static function collectHashableKeyExtensions(prog:IrProgram, ?includeModule:Null<String->Bool>):Array<String> {
		var keyNames:Array<String> = [];
		function isHashableScalar(ty:IrType):Bool {
			return switch (ty) {
				case TBool | TInt(_) | TFloat(_) | TString: true;
				case _: false;
			};
		}
		function visitType(ty:Null<IrType>):Void {
			if (ty == null) return;
			switch (ty) {
				case TClass(fullName, params):
					if ((fullName == "haxe.ds.HashMap" || fullName == "HashMap" || fullName == "std.HashMap" || fullName == "Dictionary") && params.length == 2) {
						switch (params[0]) {
							case TClass(keyFull, _):
								var dot = keyFull.lastIndexOf(".");
								var shortName = dot >= 0 ? keyFull.substr(dot + 1) : keyFull;
								if (!containsStr(keyNames, shortName)) keyNames.push(shortName);
							case _:
						}
					}
					var pi = 0;
					while (pi < params.length) {
						visitType(params[pi]);
						pi = pi + 1;
					}
				case TEnum(_, params) | TInterface(_, params) | TAbstract(_, params, _) | TTypedef(_, _, params, _):
					var pi = 0;
					while (pi < params.length) {
						visitType(params[pi]);
						pi = pi + 1;
					}
				case TNull(inner):
					visitType(inner);
				case TFn(args, ret):
					var ai = 0;
					while (ai < args.length) {
						visitType(args[ai].ty);
						ai = ai + 1;
					}
					visitType(ret);
				case _:
			}
		}
		function visitExpr(expr:Null<IrExpr>):Void {
			if (expr == null) return;
			visitType(expr.ty);
			switch (expr.kind) {
				case EVar(v, init):
					visitType(v.ty);
					visitExpr(init);
				case ELocal(v):
					visitType(v.ty);
				case EBlock(exprs):
					for (e in exprs) visitExpr(e);
				case ECall(callee, args):
					visitExpr(callee);
					for (a in args) visitExpr(a);
				case ENew(_, tparams, args):
					for (tp in tparams) visitType(tp);
					for (a in args) visitExpr(a);
				case EField(target, _, _):
					visitExpr(target);
				case EArray(target, idx):
					visitExpr(target);
					visitExpr(idx);
				case EBinOp(_, l, r):
					visitExpr(l);
					visitExpr(r);
				case EUnOp(_, _, e):
					visitExpr(e);
				case EIf(c, t, e):
					visitExpr(c);
					visitExpr(t);
					visitExpr(e);
				case EWhile(c, b, _):
					visitExpr(c);
					visitExpr(b);
				case ERangeFor(iterVar, s, e, b):
					visitType(iterVar.ty);
					visitExpr(s);
					visitExpr(e);
					visitExpr(b);
				case ESwitch(subj, cases, def, _):
					visitExpr(subj);
					for (c in cases) {
						for (cv in c.values) visitExpr(cv);
						visitExpr(c.body);
					}
					visitExpr(def);
				case EReturn(v):
					visitExpr(v);
				case EThrow(v):
					visitExpr(v);
				case ETry(b, catches):
					visitExpr(b);
					for (ct in catches) {
						visitType(ct.local.ty);
						visitExpr(ct.body);
					}
				case EFunction(fn):
					visitType(fn.retTy);
					for (a in fn.args) visitType(a.ty);
					visitExpr(fn.body);
				case EArrayDecl(elems):
					for (e in elems) visitExpr(e);
				case ECast(e, ty, _):
					visitType(ty);
					visitExpr(e);
				case EObjectDecl(_, fields):
					for (f in fields) visitExpr(f.expr);
				case EMeta(_, inner):
					visitExpr(inner);
				case EEnumIndex(e) | EEnumParameter(e, _, _, _):
					visitExpr(e);
				case _:
			}
		}
		function visitField(f:IrField):Void {
			visitType(f.ty);
			switch (f.kind) {
				case IFKMethod(fn):
					visitType(fn.retTy);
					for (a in fn.args) visitType(a.ty);
					visitExpr(fn.body);
				case IFKVar(_, _):
					visitExpr(f.init);
				case _:
			}
		}
		var mi = 0;
		while (mi < prog.modules.length) {
			var mod = prog.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(cls):
						var fi = 0;
						while (fi < cls.fields.length) {
							visitField(cls.fields[fi]);
							fi = fi + 1;
						}
						fi = 0;
						while (fi < cls.statics.length) {
							visitField(cls.statics[fi]);
							fi = fi + 1;
						}
						if (cls.ctor != null) visitField(cls.ctor);
					case IDTypedef(def):
						visitType(def.target);
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		var out:Array<String> = [];
		mi = 0;
		while (mi < prog.modules.length) {
			var mod = prog.modules[mi];
			if (includeModule != null && !includeModule(mod.name)) {
				mi = mi + 1;
				continue;
			}
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(cls) if (containsStr(keyNames, cls.name)):
						var stored:Array<String> = [];
						var allOk = true;
						var fi = 0;
						while (fi < cls.fields.length) {
							var f = cls.fields[fi];
							switch (f.kind) {
								case IFKVar(_, _):
									if (isHashableScalar(f.ty)) {
										stored.push(f.name);
									} else {
										allOk = false;
									}
								case _:
							}
							fi = fi + 1;
						}
						if (allOk && stored.length > 0) {
							var eqParts:Array<String> = [];
							var hashLines:Array<String> = [];
							var si = 0;
							while (si < stored.length) {
								var fn = stored[si];
								eqParts.push("lhs." + fn + " == rhs." + fn);
								hashLines.push("    hasher.combine(" + fn + ")");
								si = si + 1;
							}
							out.push(
								"extension " + cls.name + ": Hashable {\n"
								+ "  public func hash(into hasher: inout Hasher) {\n"
								+ hashLines.join("\n") + "\n"
								+ "  }\n"
								+ "}\n"
							);
						} else if (!allOk) {
							var hasToStringMethod = false;
							var tfi = 0;
							while (tfi < cls.fields.length) {
								if (cls.fields[tfi].name == "toString") {
									hasToStringMethod = true;
									break;
								}
								tfi = tfi + 1;
							}
							var isDataCls = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS);
							var hashExpr = (isDataCls && cls.superClass == null && cls.typeParams.length == 0 && hasToStringMethod)
								? "self.toString()"
								: "ObjectIdentifier(self)";
							out.push(
								"extension " + cls.name + ": Hashable {\n"
								+ "  public func hash(into hasher: inout Hasher) {\n"
								+ "    hasher.combine(" + hashExpr + ")\n"
								+ "  }\n"
								+ "}\n"
							);
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		return out;
	}

	static function collectResultErrorTypes(prog:IrProgram, ?includeModule:Null<String->Bool>):Array<String> {
		var out:Array<String> = [];
		var declared:Array<String> = [];
		var aliasTargets = new Map<String, String>();
		var mi = 0;
		while (mi < prog.modules.length) {
			var mod = prog.modules[mi];
			if (includeModule != null && !includeModule(mod.name)) {
				mi = mi + 1;
				continue;
			}
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDEnum(en) if (!SwiftLowerType.isStdResultEnum(en.fullName)):
						if (!containsStr(declared, en.name)) declared.push(en.name);
					case IDClass(cls):
						if (!containsStr(declared, cls.name)) declared.push(cls.name);
					case IDTypedef(def):
						switch (def.target) {
							case TAnon(_):
								if (!containsStr(declared, def.name)) declared.push(def.name);
							case TTypedef(_, tgtFull, _, _) | TEnum(tgtFull, _) | TClass(tgtFull, _):
								var dot = tgtFull.lastIndexOf(".");
								aliasTargets.set(def.name, dot >= 0 ? tgtFull.substr(dot + 1) : tgtFull);
							case _:
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		function addErrType(errFull:String):Void {
			var lastDot = errFull.lastIndexOf(".");
			var shortName = lastDot >= 0 ? errFull.substr(lastDot + 1) : errFull;
			var hops = 0;
			while (aliasTargets.exists(shortName) && hops < 8) {
				shortName = aliasTargets.get(shortName);
				hops = hops + 1;
			}
			if (containsStr(declared, shortName) && !containsStr(out, shortName)) {
				out.push(shortName);
			}
		}
		function visitType(ty:Null<IrType>):Void {
			if (ty == null) return;
			switch (ty) {
				case TEnum(fullName, params):
					if (SwiftLowerType.isStdResultEnum(fullName) && params.length == 2) {
						switch (params[1]) {
							case TEnum(errFull, _) | TTypedef(_, errFull, _, _) | TClass(errFull, _):
								addErrType(errFull);
							case _:
						}
					}
					var pi = 0;
					while (pi < params.length) {
						visitType(params[pi]);
						pi = pi + 1;
					}
				case TClass(_, params) | TTypedef(_, _, params, _) | TAbstract(_, params, _) | TInterface(_, params):
					var pi = 0;
					while (pi < params.length) {
						visitType(params[pi]);
						pi = pi + 1;
					}
				case TNull(inner):
					visitType(inner);
				case TFn(args, ret):
					var ai = 0;
					while (ai < args.length) {
						visitType(args[ai].ty);
						ai = ai + 1;
					}
					visitType(ret);
				case _:
			}
		}
		mi = 0;
		while (mi < prog.modules.length) {
			var mod = prog.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(cls):
						var fi = 0;
						while (fi < cls.fields.length) {
							visitType(cls.fields[fi].ty);
							fi = fi + 1;
						}
						fi = 0;
						while (fi < cls.statics.length) {
							visitType(cls.statics[fi].ty);
							fi = fi + 1;
						}
						if (cls.ctor != null) {
							visitType(cls.ctor.ty);
						}
					case IDEnum(en):
						var ci = 0;
						while (ci < en.ctors.length) {
							visitType(en.ctors[ci].ty);
							var ai = 0;
							while (ai < en.ctors[ci].args.length) {
								visitType(en.ctors[ci].args[ai].ty);
								ai = ai + 1;
							}
							ci = ci + 1;
						}
					case IDTypedef(def):
						visitType(def.target);
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		return out;
	}

	static function isUntypedIrCatch(ty:IrType):Bool {
		return switch (ty) {
			case TError: true;
			case TClass(fullName, _): fullName == "Object" || fullName == "Exception";
			case _: false;
		};
	}

	static function containsStr(items:Array<String>, val:String):Bool {
		var i = 0;
		while (i < items.length) {
			if (items[i] == val) return true;
			i = i + 1;
		}
		return false;
	}

	static function callKey(callee:IrExpr):Null<String> {
		return switch (callee.kind) {
			case EField(target, fieldName, true):
				switch (target.kind) {
					case ETypeExpr(fullName): fullName + "." + fieldName;
					case _: null;
				}
			case EField(target, fieldName, false):
				switch (target.ty) {
					case TClass(fullName, _): fullName + "." + fieldName;
					case _: null;
				}
			case EMeta(_, inner): callKey(inner);
			case _: null;
		};
	}

	static function exprHasDirectThrow(e:IrExpr):Bool {
		return switch (e.kind) {
			case EThrow(_): true;
			case ETry(_, catches):
				var i = 0;
				while (i < catches.length) {
					if (!isUntypedIrCatch(catches[i].local.ty)) return true;
					if (exprHasDirectThrow(catches[i].body)) return true;
					i = i + 1;
				}
				false;
			case EFunction(_): false;
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprHasDirectThrow(stmts[i])) return true;
					i = i + 1;
				}
				false;
			case EIf(c, t, f): exprHasDirectThrow(c) || exprHasDirectThrow(t) || (f != null && exprHasDirectThrow(f));
			case EWhile(c, b, _): exprHasDirectThrow(c) || exprHasDirectThrow(b);
			case ERangeFor(_, s, en, b): exprHasDirectThrow(s) || exprHasDirectThrow(en) || exprHasDirectThrow(b);
			case ESwitch(subj, cases, def, _):
				if (exprHasDirectThrow(subj)) return true;
				var i = 0;
				while (i < cases.length) {
					if (exprHasDirectThrow(cases[i].body)) return true;
					i = i + 1;
				}
				def != null && exprHasDirectThrow(def);
			case EVar(_, init): init != null && exprHasDirectThrow(init);
			case EReturn(v): v != null && exprHasDirectThrow(v);
			case EBinOp(_, l, r): exprHasDirectThrow(l) || exprHasDirectThrow(r);
			case EUnOp(_, _, o): exprHasDirectThrow(o);
			case ECall(c, args):
				if (exprHasDirectThrow(c)) return true;
				var i = 0;
				while (i < args.length) {
					if (exprHasDirectThrow(args[i])) return true;
					i = i + 1;
				}
				false;
			case EMeta(_, inner): exprHasDirectThrow(inner);
			case _: false;
		};
	}

	static function exprCallsAny(e:IrExpr, targets:Array<String>):Bool {
		return switch (e.kind) {
			case ECall(callee, args):
				var k = callKey(callee);
				if (k != null && containsStr(targets, k)) return true;
				if (exprCallsAny(callee, targets)) return true;
				var i = 0;
				while (i < args.length) {
					if (exprCallsAny(args[i], targets)) return true;
					i = i + 1;
				}
				false;
			case ETry(_, catches):
				var i = 0;
				while (i < catches.length) {
					if (exprCallsAny(catches[i].body, targets)) return true;
					i = i + 1;
				}
				false;
			case EFunction(_): false;
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprCallsAny(stmts[i], targets)) return true;
					i = i + 1;
				}
				false;
			case EIf(c, t, f): exprCallsAny(c, targets) || exprCallsAny(t, targets) || (f != null && exprCallsAny(f, targets));
			case EWhile(c, b, _): exprCallsAny(c, targets) || exprCallsAny(b, targets);
			case ERangeFor(_, s, en, b): exprCallsAny(s, targets) || exprCallsAny(en, targets) || exprCallsAny(b, targets);
			case ESwitch(subj, cases, def, _):
				if (exprCallsAny(subj, targets)) return true;
				var i = 0;
				while (i < cases.length) {
					if (exprCallsAny(cases[i].body, targets)) return true;
					i = i + 1;
				}
				def != null && exprCallsAny(def, targets);
			case EVar(_, init): init != null && exprCallsAny(init, targets);
			case EReturn(v): v != null && exprCallsAny(v, targets);
			case EBinOp(_, l, r): exprCallsAny(l, targets) || exprCallsAny(r, targets);
			case EUnOp(_, _, o): exprCallsAny(o, targets);
			case EMeta(_, inner): exprCallsAny(inner, targets);
			case _: false;
		};
	}

	static function collectThrowingMethods(view:IrView):Array<String> {
		var out:Array<String> = [];
		var mi = 0;
		while (mi < view.program.modules.length) {
			var mod = view.program.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(cls):
						var si = 0;
						while (si < cls.statics.length) {
							var sf = cls.statics[si];
							switch (sf.kind) {
								case IFKMethod(func) if (func.body != null && exprHasDirectThrow(func.body)):
									var key = cls.fullName + "." + sf.name;
									if (!containsStr(out, key)) out.push(key);
								case _:
							}
							si = si + 1;
						}
						var fi = 0;
						while (fi < cls.fields.length) {
							var mf = cls.fields[fi];
							switch (mf.kind) {
								case IFKMethod(func) if (func.body != null && exprHasDirectThrow(func.body)):
									var key = cls.fullName + "." + mf.name;
									if (!containsStr(out, key)) out.push(key);
								case _:
							}
							fi = fi + 1;
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		var changed = true;
		while (changed) {
			changed = false;
			mi = 0;
			while (mi < view.program.modules.length) {
				var mod = view.program.modules[mi];
				var di = 0;
				while (di < mod.decls.length) {
					switch (mod.decls[di]) {
						case IDClass(cls):
							var si = 0;
							while (si < cls.statics.length) {
								var sf = cls.statics[si];
								switch (sf.kind) {
									case IFKMethod(func) if (func.body != null):
										var key = cls.fullName + "." + sf.name;
										if (!containsStr(out, key) && exprCallsAny(func.body, out)) {
											out.push(key);
											changed = true;
										}
									case _:
								}
								si = si + 1;
							}
							var fi = 0;
							while (fi < cls.fields.length) {
								var mf = cls.fields[fi];
								switch (mf.kind) {
									case IFKMethod(func) if (func.body != null):
										var key = cls.fullName + "." + mf.name;
										if (!containsStr(out, key) && exprCallsAny(func.body, out)) {
											out.push(key);
											changed = true;
										}
									case _:
								}
								fi = fi + 1;
							}
						case _:
					}
					di = di + 1;
				}
				mi = mi + 1;
			}
		}
		return out;
	}

	public static function moduleRelPath(moduleName:String):String {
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

	public static function emitBeepRuntimeSource(standalone:Bool = true, includeStringError:Bool = true, includeReadError:Bool = true, includeOption:Bool = false, includeJsonError:Bool = false, includeArithErr:Bool = false, includeFs:Bool = false, hasFsType:Bool = false, includeVmPlugin:Bool = false, ?program:bir.IrModule.IrProgram):String {
		var lines:Array<String> = [
			"// Generated by the brbr Swift target (Beep runtime). Do not edit.",
			"",
			"import Foundation",
			"import Dispatch",
			"",
			"public enum BeepResult<T, E> {",
			"  case ok(T)",
			"  case err(E)",
			"",
			"  public func isOk() -> Bool {",
			"    switch self {",
			"    case .ok: return true",
			"    case .err: return false",
			"    }",
			"  }",
			"",
			"  public func isErr() -> Bool {",
			"    switch self {",
			"    case .ok: return false",
			"    case .err: return true",
			"    }",
			"  }",
			"",
			"  public func okValue() -> T? {",
			"    switch self {",
			"    case .ok(let v): return v",
			"    case .err: return nil",
			"    }",
			"  }",
			"",
			"  public func errValue() -> E? {",
			"    switch self {",
			"    case .ok: return nil",
			"    case .err(let e): return e",
			"    }",
			"  }",
			"}",
			"",
			"extension BeepResult where E: Error {",
			"  public func toSwiftResult() -> Swift.Result<T, E> {",
			"    switch self {",
			"    case .ok(let v): return .success(v)",
			"    case .err(let e): return .failure(e)",
			"    }",
			"  }",
			"",
			"  public func get() throws(E) -> T {",
			"    switch self {",
			"    case .ok(let v): return v",
			"    case .err(let e): throw e",
			"    }",
			"  }",
			"}",
			""
		];
		if (standalone && includeStringError) {
			lines.push("extension String: @retroactive Error {}");
			lines.push("");
		}
		var pageAndOps:Array<String> = [
			"public final class Page {",
			"  public static let pageSize: Int = 65536",
			"  public var bytes: [UInt8]",
			"",
			"  public init(size: Int = Page.pageSize) {",
			"    let clamped = size < 0 ? 0 : size",
			"    self.bytes = [UInt8](repeating: 0, count: clamped)",
			"  }",
			"",
			"  public init(bytes: [UInt8]) {",
			"    self.bytes = bytes",
			"  }",
			"",
			"  public var count: Int32 {",
			"    return Int32(self.bytes.count)",
			"  }",
			"",
			"  public func readU8(_ offset: Int) -> UInt8? {",
			"    if offset < 0 || offset >= self.bytes.count { return nil }",
			"    return self.bytes[offset]",
			"  }",
			"",
			"  public func writeU8(_ offset: Int, _ value: UInt8) -> Bool {",
			"    if offset < 0 || offset >= self.bytes.count { return false }",
			"    self.bytes[offset] = value",
			"    return true",
			"  }",
			"",
			"  public func readU32LE(_ offset: Int) -> UInt32? {",
			"    if offset < 0 || offset > self.bytes.count - 4 { return nil }",
			"    let b0 = UInt32(self.bytes[offset])",
			"    let b1 = UInt32(self.bytes[offset + 1]) << 8",
			"    let b2 = UInt32(self.bytes[offset + 2]) << 16",
			"    let b3 = UInt32(self.bytes[offset + 3]) << 24",
			"    return b0 | b1 | b2 | b3",
			"  }",
			"",
			"  public func writeU32LE(_ offset: Int, _ value: UInt32) -> Bool {",
			"    if offset < 0 || offset > self.bytes.count - 4 { return false }",
			"    self.bytes[offset] = UInt8(value & 0xFF)",
			"    self.bytes[offset + 1] = UInt8((value >> 8) & 0xFF)",
			"    self.bytes[offset + 2] = UInt8((value >> 16) & 0xFF)",
			"    self.bytes[offset + 3] = UInt8((value >> 24) & 0xFF)",
			"    return true",
			"  }",
			"",
			"  public func readBytes(_ offset: Int, _ length: Int) -> [UInt8]? {",
			"    if offset < 0 || length < 0 || offset > self.bytes.count - length { return nil }",
			"    return Array(self.bytes[offset..<(offset + length)])",
			"  }",
			"",
			"  public func writeBytes(_ offset: Int, _ data: [UInt8]) -> Bool {",
			"    if offset < 0 || offset > self.bytes.count - data.count { return false }",
			"    var i = 0",
			"    while i < data.count {",
			"      self.bytes[offset + i] = data[i]",
			"      i += 1",
			"    }",
			"    return true",
			"  }",
			"}",
			""
		];
		for (line in pageAndOps) {
			lines.push(line);
		}
		if (standalone) {
			lines.push("@inline(__always) public func boringAdd(_ a: Int32, _ b: Int32) -> Int32 { return a &+ b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringAdd(_ a: Float, _ b: Float) -> Float { return a + b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringAdd(_ a: Double, _ b: Double) -> Double { return a + b }");
			lines.push("@inline(__always) public func boringSub(_ a: Int32, _ b: Int32) -> Int32 { return a &- b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringSub(_ a: Int64, _ b: Int64) -> Int64 { return a &- b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringSub(_ a: Float, _ b: Float) -> Float { return a - b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringSub(_ a: Double, _ b: Double) -> Double { return a - b }");
			lines.push("@inline(__always) public func boringMul(_ a: Int32, _ b: Int32) -> Int32 { return a &* b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringMul(_ a: Float, _ b: Float) -> Float { return a * b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringMul(_ a: Double, _ b: Double) -> Double { return a * b }");
			lines.push("@inline(__always) public func boringUShr(_ a: Int32, _ b: Int32) -> Int32 { return Int32(bitPattern: UInt32(bitPattern: a) >> UInt32(b & 31)) }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringUShr(_ a: Int64, _ b: Int32) -> Int64 { return Int64(bitPattern: UInt64(bitPattern: a) >> UInt64(b & 63)) }");
			lines.push("public func boringSortedCompare<K>(_ a: K, _ b: K) -> Int32 {");
			lines.push("  if let x = a as? Int32, let y = b as? Int32 { return x < y ? -1 : (x > y ? 1 : 0) }");
			lines.push("  if let x = a as? Int64, let y = b as? Int64 { return x < y ? -1 : (x > y ? 1 : 0) }");
			lines.push("  if let x = a as? String, let y = b as? String { return x < y ? -1 : (x > y ? 1 : 0) }");
			lines.push("  if let x = a as? Double, let y = b as? Double { if x.isNaN && y.isNaN { return 0 }; if x.isNaN { return 1 }; if y.isNaN { return -1 }; return x < y ? -1 : (x > y ? 1 : 0) }");
			lines.push("  if let x = a as? Bool, let y = b as? Bool { return x == y ? 0 : (x ? 1 : -1) }");
			lines.push("  if let x = a as? BoringSortedComparable { return x.boringCompareTo(b) }");
			lines.push("  return 0");
			lines.push("}");
			lines.push("public struct Decimal128: Equatable, Hashable, Comparable, CustomStringConvertible, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral {");
			lines.push("  public var value: Decimal");
			lines.push("  public var scale: Int32");
			lines.push("  public init(_ value: Decimal = 0, scale: Int32 = 0) { self.value = value; self.scale = scale }");
			lines.push("  public init(integerLiteral value: Int) { self.value = Decimal(value); self.scale = 0 }");
			lines.push("  public init(floatLiteral value: Double) { self.value = Decimal(value); self.scale = 0 }");
			lines.push("  public func hash(into hasher: inout Hasher) { hasher.combine(value) }");
			lines.push("  public static func fromInt(_ v: Int32) -> Decimal128 { return Decimal128(Decimal(v), scale: 0) }");
			lines.push("  public static func parse(_ s: String) -> Decimal128? {");
			lines.push("    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)");
			lines.push("    guard let d = Decimal(string: t) else { return nil }");
			lines.push("    let sc: Int32 = if let dot = t.firstIndex(of: \".\") { Int32(t.distance(from: t.index(after: dot), to: t.endIndex)) } else { 0 }");
			lines.push("    return Decimal128(d, scale: sc)");
			lines.push("  }");
			lines.push("  public static func fromString(_ s: String) -> Decimal128 { return parse(s) ?? Decimal128(0, scale: 0) }");
			lines.push("  public static func < (lhs: Decimal128, rhs: Decimal128) -> Bool { return lhs.value < rhs.value }");
			lines.push("  public static func == (lhs: Decimal128, rhs: Decimal128) -> Bool { return lhs.value == rhs.value }");
			lines.push("  public static func + (lhs: Decimal128, rhs: Decimal128) -> Decimal128 { return Decimal128(lhs.value + rhs.value, scale: max(lhs.scale, rhs.scale)) }");
			lines.push("  public static func - (lhs: Decimal128, rhs: Decimal128) -> Decimal128 { return Decimal128(lhs.value - rhs.value, scale: max(lhs.scale, rhs.scale)) }");
			lines.push("  public static func * (lhs: Decimal128, rhs: Decimal128) -> Decimal128 { return Decimal128(lhs.value * rhs.value, scale: lhs.scale + rhs.scale) }");
			lines.push("  public func div(_ other: Decimal128, _ target: Int32, _ mode: Any) -> Decimal128 {");
			lines.push("    if other.value == 0 { return Decimal128(0, scale: max(0, target)) }");
			lines.push("    return Decimal128(self.value / other.value, scale: max(self.scale, max(0, target))).setScale(target, mode)");
			lines.push("  }");
			lines.push("  public func divExact(_ other: Decimal128) -> BeepResult<Decimal128, String> {");
			lines.push("    if other.value == 0 { return .err(\"UnevenExactDiv\") }");
			lines.push("    let q = self.value / other.value");
			lines.push("    if q * other.value == self.value { return .ok(Decimal128(q, scale: max(0, self.scale - other.scale))) }");
			lines.push("    return .err(\"UnevenExactDiv\")");
			lines.push("  }");
			lines.push("  private static func _fitsDec34(_ d: Decimal) -> Bool {");
			lines.push("    if d.isNaN { return false }");
			lines.push("    var s = \"\\(d)\"");
			lines.push("    if s.hasPrefix(\"-\") { s.removeFirst() }");
			lines.push("    if let e = s.firstIndex(where: { $0 == \"e\" || $0 == \"E\" }) { s = String(s[..<e]) }");
			lines.push("    s = s.replacingOccurrences(of: \".\", with: \"\")");
			lines.push("    while s.hasPrefix(\"0\") { s.removeFirst() }");
			lines.push("    while s.hasSuffix(\"0\") { s.removeLast() }");
			lines.push("    return s.count <= 34");
			lines.push("  }");
			lines.push("  public func checkedAdd(_ other: Decimal128) -> BeepResult<Decimal128, ArithErr> { let r = self.value + other.value; return Self._fitsDec34(r) ? .ok(Decimal128(r, scale: max(self.scale, other.scale))) : .err(.Overflow) }");
			lines.push("  public func checkedSub(_ other: Decimal128) -> BeepResult<Decimal128, ArithErr> { let r = self.value - other.value; return Self._fitsDec34(r) ? .ok(Decimal128(r, scale: max(self.scale, other.scale))) : .err(.Overflow) }");
			lines.push("  public func checkedMul(_ other: Decimal128) -> BeepResult<Decimal128, ArithErr> { let r = self.value * other.value; return Self._fitsDec34(r) ? .ok(Decimal128(r, scale: self.scale + other.scale)) : .err(.Overflow) }");
			lines.push("  public func setScale(_ target: Int32, _ mode: Any) -> Decimal128 {");
			lines.push("    let s = max(0, Int(target))");
			lines.push("    let mName = String(describing: mode)");
			lines.push("    var raw = \"\\(value)\"");
			lines.push("    let neg = raw.hasPrefix(\"-\")");
			lines.push("    if neg { raw.removeFirst() }");
			lines.push("    let parts = raw.split(separator: \".\", maxSplits: 1, omittingEmptySubsequences: false)");
			lines.push("    let intP = String(parts[0])");
			lines.push("    let fracP = parts.count > 1 ? String(parts[1]) : \"\"");
			lines.push("    if fracP.count <= s {");
			lines.push("      let padded = fracP + String(repeating: \"0\", count: s - fracP.count)");
			lines.push("      let outStr = (neg ? \"-\" : \"\") + intP + (s > 0 ? \".\" + padded : \"\")");
			lines.push("      return Decimal128(Decimal(string: outStr) ?? 0, scale: Int32(s))");
			lines.push("    }");
			lines.push("    let kept = String(fracP.prefix(s))");
			lines.push("    let drop = String(fracP.dropFirst(s))");
			lines.push("    let hasRem = drop.contains { $0 != \"0\" }");
			lines.push("    var inc = false");
			lines.push("    if hasRem {");
			lines.push("      let first = drop.first!");
			lines.push("      let tailNonZero = drop.dropFirst().contains { $0 != \"0\" }");
			lines.push("      let cmpHalf = first > \"5\" ? 1 : (first < \"5\" ? -1 : (tailNonZero ? 1 : 0))");
			lines.push("      let lastDigit = (kept.last ?? intP.last ?? \"0\").wholeNumberValue ?? 0");
			lines.push("      if mName.contains(\"HalfEven\") || mName == \"1\" { inc = cmpHalf > 0 || (cmpHalf == 0 && (lastDigit % 2 != 0)) }");
			lines.push("      else if mName.contains(\"HalfDown\") || mName == \"2\" { inc = cmpHalf > 0 }");
			lines.push("      else if mName.contains(\"Floor\") || mName == \"3\" { inc = neg }");
			lines.push("      else if mName.contains(\"Ceil\") || mName == \"4\" { inc = !neg }");
			lines.push("      else if mName.contains(\"Trunc\") || mName.contains(\"Down\") || mName == \"5\" || mName == \"7\" { inc = false }");
			lines.push("      else if mName.contains(\"Up\") && !mName.contains(\"Half\") || mName == \"6\" { inc = true }");
			lines.push("      else { inc = cmpHalf >= 0 }");
			lines.push("    }");
			lines.push("    var digits = Array(intP + kept)");
			lines.push("    if inc {");
			lines.push("      var carry = 1; var idx = digits.count - 1");
			lines.push("      while idx >= 0 && carry > 0 { let v = (digits[idx].wholeNumberValue ?? 0) + carry; digits[idx] = Character(String(v % 10)); carry = v / 10; idx -= 1 }");
			lines.push("      if carry > 0 { digits.insert(\"1\", at: 0) }");
			lines.push("    }");
			lines.push("    let allStr = String(digits)");
			lines.push("    let splitAt = allStr.count - s");
			lines.push("    let resInt = splitAt > 0 ? String(allStr.prefix(splitAt)) : \"0\"");
			lines.push("    let resFrac = s > 0 ? String(allStr.suffix(s)) : \"\"");
			lines.push("    let isZero = resInt.allSatisfy({ $0 == \"0\" }) && resFrac.allSatisfy({ $0 == \"0\" })");
			lines.push("    let outStr = (neg && !isZero ? \"-\" : \"\") + resInt + (s > 0 ? \".\" + resFrac : \"\")");
			lines.push("    return Decimal128(Decimal(string: outStr) ?? 0, scale: Int32(s))");
			lines.push("  }");
			lines.push("  public var description: String {");
			lines.push("    let raw = \"\\(value)\"");
			lines.push("    if scale <= 0 { return raw }");
			lines.push("    let parts = raw.split(separator: \".\", maxSplits: 1, omittingEmptySubsequences: false)");
			lines.push("    let frac = parts.count > 1 ? String(parts[1]) : \"\"");
			lines.push("    let need = Int(scale) - frac.count");
			lines.push("    if need <= 0 { return raw }");
			lines.push("    return String(parts[0]) + \".\" + frac + String(repeating: \"0\", count: need)");
			lines.push("  }");
			lines.push("}");
			lines.push("public typealias BytesView = ArraySlice<UInt8>");
			lines.push("public extension ArraySlice where Element == UInt8 { var length: Int32 { return Int32(self.count) } }");
			lines.push("public final class Buffer { public var data: [UInt8]; public init(_ data: [UInt8] = []) { self.data = data }; public static func writer(_ cap: Int32 = 64) -> ByteWriter { return ByteWriter() }; public static func fromUtf8(_ s: String) -> [UInt8] { return Array(s.utf8) } }");
			lines.push("public typealias std__bytes__Buffer = Buffer");
			lines.push("public final class ByteWriter { public var data: [UInt8] = []; public init() {}; public func bytes(_ b: [UInt8]) { data.append(contentsOf: b) }; public func u8(_ v: Int32) { data.append(UInt8(truncatingIfNeeded: v)) }; public func u8(_ v: Int8) { data.append(UInt8(bitPattern: v)) }; public func u16le(_ v: Int32) { let u = UInt16(truncatingIfNeeded: v); data.append(UInt8(u & 0xFF)); data.append(UInt8((u >> 8) & 0xFF)) }; @_disfavoredOverload public func u16le(_ v: Int16) { let u = UInt16(bitPattern: v); data.append(UInt8(u & 0xFF)); data.append(UInt8((u >> 8) & 0xFF)) }; public func u32le(_ v: Int32) { let u = UInt32(bitPattern: v); data.append(UInt8(u & 0xFF)); data.append(UInt8((u >> 8) & 0xFF)); data.append(UInt8((u >> 16) & 0xFF)); data.append(UInt8((u >> 24) & 0xFF)) }; public func u32le(_ v: UInt32) { data.append(UInt8(v & 0xFF)); data.append(UInt8((v >> 8) & 0xFF)); data.append(UInt8((v >> 16) & 0xFF)); data.append(UInt8((v >> 24) & 0xFF)) }; public func f32le(_ v: Double) { u32le(Float(v).bitPattern) }; public func f64le(_ v: Double) { let b = v.bitPattern; u32le(UInt32(truncatingIfNeeded: b)); u32le(UInt32(truncatingIfNeeded: b >> 32)) }; public func utf8(_ s: String) { data.append(contentsOf: s.utf8) }; public func writtenView() -> BytesView { return data[...] }; public func finish() -> Buffer { return Buffer(data) } }");
			if (includeReadError) {
				lines.push("public final class ByteReader { public var data: [UInt8]; public var pos: Int = 0; public init(_ data: BytesView) { self.data = Array(data) }; public static func fromView(_ v: BytesView) -> ByteReader { return ByteReader(v) }; public static func fromBytes(_ b: [UInt8]) -> ByteReader { return ByteReader(b[...]) }; public func bytes(_ n: Int32) -> BeepResult<[UInt8], ReadError> { let c = max(0, Int(n)); if pos + c > data.count { return .err(.Truncated(Int32(pos), n)) }; let out = Array(data[pos..<(pos + c)]); pos += c; return .ok(out) }; public func u8() -> BeepResult<Int8, ReadError> { if pos + 1 > data.count { return .err(.Truncated(Int32(pos), 1)) }; let v = Int8(bitPattern: data[pos]); pos += 1; return .ok(v) }; public func u16le() -> BeepResult<Int16, ReadError> { if pos + 2 > data.count { return .err(.Truncated(Int32(pos), 2)) }; let v = Int16(bitPattern: UInt16(data[pos]) | (UInt16(data[pos + 1]) << 8)); pos += 2; return .ok(v) }; public func u32le() -> BeepResult<Int32, ReadError> { if pos + 4 > data.count { return .err(.Truncated(Int32(pos), 4)) }; let u = UInt32(data[pos]) | (UInt32(data[pos + 1]) << 8) | (UInt32(data[pos + 2]) << 16) | (UInt32(data[pos + 3]) << 24); pos += 4; return .ok(Int32(bitPattern: u)) }; public func f32le() -> BeepResult<Double, ReadError> { switch u32le() { case .ok(let b): return .ok(Double(Float(bitPattern: UInt32(bitPattern: b)))); case .err(let e): return .err(e) } }; public func f64le() -> BeepResult<Double, ReadError> { if pos + 8 > data.count { return .err(.Truncated(Int32(pos), 8)) }; let lo = UInt64(data[pos]) | (UInt64(data[pos + 1]) << 8) | (UInt64(data[pos + 2]) << 16) | (UInt64(data[pos + 3]) << 24); let hi = UInt64(data[pos + 4]) | (UInt64(data[pos + 5]) << 8) | (UInt64(data[pos + 6]) << 16) | (UInt64(data[pos + 7]) << 24); pos += 8; return .ok(Double(bitPattern: lo | (hi << 32))) }; public func utf8(_ n: Int32) -> BeepResult<String, ReadError> { let c = max(0, Int(n)); if pos + c > data.count { return .err(.Truncated(Int32(pos), n)) }; let at = Int32(pos); guard let s = String(bytes: data[pos..<(pos + c)], encoding: .utf8) else { return .err(.BadUtf8(at)) }; pos += c; return .ok(s) } }");
				lines.push("public extension Array where Element == UInt8 { func sliceView(_ start: Int32, _ end: Int32) -> BytesView { return self[Int(start)..<Int(end)] }; func sliceCopy(_ start: Int32, _ len: Int32) -> [UInt8] { let s = Swift.max(0, Swift.min(self.count, Int(start))); let e = Swift.max(s, Swift.min(self.count, s + Int(len))); return Array(self[s..<e]) }; func u32leAt(_ at: Int32) -> BeepResult<Int32, ReadError> { let i = Int(at); if i < 0 || i + 4 > self.count { return .err(.Truncated(at, 4)) }; let u = UInt32(self[i]) | (UInt32(self[i + 1]) << 8) | (UInt32(self[i + 2]) << 16) | (UInt32(self[i + 3]) << 24); return .ok(Int32(bitPattern: u)) } }");
			} else {
				lines.push("public extension Array where Element == UInt8 { func sliceView(_ start: Int32, _ end: Int32) -> BytesView { return self[Int(start)..<Int(end)] }; func sliceCopy(_ start: Int32, _ len: Int32) -> [UInt8] { let s = Swift.max(0, Swift.min(self.count, Int(start))); let e = Swift.max(s, Swift.min(self.count, s + Int(len))); return Array(self[s..<e]) } }");
			}
			lines.push("public extension Int32 { func toI32Checked() -> BeepResult<Int32, String> { return self >= 0 ? .ok(self) : .err(\"overflow\") }; func checkedAdd(_ other: Int32) -> BeepResult<Int32, ArithErr> { let (v, ov) = self.addingReportingOverflow(other); return ov ? .err(.Overflow) : .ok(v) }; func checkedSub(_ other: Int32) -> BeepResult<Int32, ArithErr> { let (v, ov) = self.subtractingReportingOverflow(other); return ov ? .err(.Overflow) : .ok(v) }; func checkedMul(_ other: Int32) -> BeepResult<Int32, ArithErr> { let (v, ov) = self.multipliedReportingOverflow(by: other); return ov ? .err(.Overflow) : .ok(v) }; func checkedDiv(_ other: Int32) -> BeepResult<Int32, ArithErr> { if other == 0 { return .err(.DivByZero) }; let (v, ov) = self.dividedReportingOverflow(by: other); return ov ? .err(.Overflow) : .ok(v) }; func checkedMod(_ other: Int32) -> BeepResult<Int32, ArithErr> { if other == 0 { return .err(.DivByZero) }; let (v, ov) = self.remainderReportingOverflow(dividingBy: other); return ov ? .err(.Overflow) : .ok(v) }; func checkedRem(_ other: Int32) -> BeepResult<Int32, ArithErr> { if other == 0 { return .err(.DivByZero) }; let (v, ov) = self.remainderReportingOverflow(dividingBy: other); return ov ? .err(.Overflow) : .ok(v) }; func checkedNeg() -> BeepResult<Int32, ArithErr> { let (v, ov) = (0 as Int32).subtractingReportingOverflow(self); return ov ? .err(.Overflow) : .ok(v) } }");
			if (!includeArithErr) {
				lines.push("public enum ArithErr: Error, Equatable { case Overflow; case DivByZero }");
			}
			lines.push("public typealias Int32Array = [Int32]");
			lines.push("public typealias Float32Array = [Float]");
			lines.push("public typealias std__typed__Int32Array = [Int32]");
			lines.push("public typealias std__typed__Float32Array = [Float]");
			lines.push("public extension Array { var length: Int32 { return Int32(self.count) }; static func of(_ items: Element...) -> [Element] { return items } }");
			lines.push("public extension Float { func toF64() -> Double { return Double(self) }; func toF32() -> Float { return self } }");
			lines.push("public extension Double { func toF64() -> Double { return self }; func toF32() -> Float { return Float(self) } }");
			lines.push("public typealias ReadOnlySlice<T> = [T]");
			lines.push("public typealias Iso<T> = T");
			lines.push("public typealias extern__Buffer = Buffer");
			lines.push("public extension Buffer { var length: Int32 { return Int32(self.data.count) } }");
			lines.push("public struct BeepInstant { public let ns: Int64; public init(ns: Int64 = 0) { self.ns = ns } }");
			lines.push("public struct BeepDuration { public let ns: Int64; public init(ns: Int64 = 0) { self.ns = ns } }");
			lines.push("public typealias extern__Instant = BeepInstant");
			lines.push("public typealias extern__Duration = BeepDuration");
			lines.push("public typealias std__sys__Instant = BeepInstant");
			lines.push("public typealias std__sys__Duration = BeepDuration");
			lines.push("public struct CompiledModule { public let raw: [UInt8]; public init(_ raw: [UInt8] = []) { self.raw = raw } }");
			lines.push("public typealias beep__vm__CompiledModule = CompiledModule");
			lines.push("public typealias beep__vm__VmFuel = VmFuel");
			lines.push("public typealias beep__vm__VmError = VmError");
			lines.push("public typealias std__sys__Clock = Clock");
			lines.push("public typealias std__sys__Path = Path");
			lines.push("public typealias std__sys__FsError = FsError");
			lines.push("public typealias extern__VmFuel = VmFuel");
			lines.push("public typealias extern__VmError = VmError");
			lines.push("public typealias extern__Clock = Clock");
			lines.push("public typealias extern__Path = Path");
			if (includeFs) {
				lines.push("public struct Fs { public init() {}; public func read(_ path: Path) -> BeepResult<[UInt8], FsError> { do { let data = try Data(contentsOf: URL(fileURLWithPath: path.raw)); return .ok([UInt8](data)) } catch { return .err(.notFound(operation: [], path: Array(path.raw.utf16), nativeDetail: Array(String(describing: error).utf16))) } } }");
				lines.push("public typealias extern__Fs = Fs");
				lines.push("public typealias std__sys__Fs = Fs");
			} else if (hasFsType) {
				lines.push("extension Fs { func read(_ path: Path) -> BeepResult<[UInt8], FsError> { do { let data = try Data(contentsOf: URL(fileURLWithPath: path.raw)); return .ok([UInt8](data)) } catch { return .err(.notFound(operation: [], path: Array(path.raw.utf16), nativeDetail: Array(String(describing: error).utf16))) } } }");
				lines.push("internal typealias extern__Fs = Fs");
				lines.push("internal typealias std__sys__Fs = Fs");
			}
			lines.push("public typealias std__Bytes = [UInt8]");
			lines.push("public typealias std__BytesView = [UInt8]");
			lines.push("public typealias std__bytes__Bytes = [UInt8]");
			lines.push("public typealias std__bytes__BytesView = [UInt8]");
			lines.push("public enum BeepCrypto {");
			lines.push("  private static func sha256First16Parts(_ parts: [[UInt8]]) -> [UInt8] {");
			lines.push("    var h: [UInt32] = [0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19]");
			lines.push("    let k: [UInt32] = [0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2]");
			lines.push("    var data: [UInt8] = []; for p in parts { data.append(contentsOf: p) }");
			lines.push("    let bitLen = UInt64(data.count) * 8");
			lines.push("    data.append(0x80); while data.count % 64 != 56 { data.append(0) }");
			lines.push("    for i in (0..<8).reversed() { data.append(UInt8((bitLen >> (i * 8)) & 0xFF)) }");
			lines.push("    var w = Array<UInt32>(repeating: 0, count: 64)");
			lines.push("    var off = 0; while off < data.count {");
			lines.push("      for i in 0..<16 { w[i] = (UInt32(data[off+i*4])<<24)|(UInt32(data[off+i*4+1])<<16)|(UInt32(data[off+i*4+2])<<8)|UInt32(data[off+i*4+3]) }");
			lines.push("      for i in 16..<64 { let x = w[i-15]; let y = w[i-2]; let s0 = ((x>>7)|(x<<25))^((x>>18)|(x<<14))^(x>>3); let s1 = ((y>>17)|(y<<15))^((y>>19)|(y<<13))^(y>>10); w[i] = w[i-16] &+ s0 &+ w[i-7] &+ s1 }");
			lines.push("      var a=h[0],b=h[1],c=h[2],d=h[3],e=h[4],f=h[5],g=h[6],hh=h[7]");
			lines.push("      for i in 0..<64 { let S1=((e>>6)|(e<<26))^((e>>11)|(e<<21))^((e>>25)|(e<<7)); let ch=(e&f)^(~e&g); let t1=hh&+S1&+ch&+k[i]&+w[i]; let S0=((a>>2)|(a<<30))^((a>>13)|(a<<19))^((a>>22)|(a<<10)); let maj=(a&b)^(a&c)^(b&c); let t2=S0&+maj; hh=g; g=f; f=e; e=d&+t1; d=c; c=b; b=a; a=t1&+t2 }");
			lines.push("      h[0]=h[0]&+a; h[1]=h[1]&+b; h[2]=h[2]&+c; h[3]=h[3]&+d; h[4]=h[4]&+e; h[5]=h[5]&+f; h[6]=h[6]&+g; h[7]=h[7]&+hh; off += 64");
			lines.push("    }");
			lines.push("    var out: [UInt8] = []; for i in 0..<4 { out.append(UInt8((h[i]>>24)&0xFF)); out.append(UInt8((h[i]>>16)&0xFF)); out.append(UInt8((h[i]>>8)&0xFF)); out.append(UInt8(h[i]&0xFF)) }; return out");
			lines.push("  }");
			lines.push("  public static func sha256First16(_ a: [UInt8]) -> [UInt8] { return sha256First16Parts([a]) }");
			lines.push("  public static func sha256First16(_ a: ArraySlice<UInt8>) -> [UInt8] { return sha256First16Parts([Array(a)]) }");
			lines.push("  public static func sha256First16Pair(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] { return sha256First16Parts([a, b]) }");
			lines.push("  public static func sha256First16Pair(_ a: ArraySlice<UInt8>, _ b: ArraySlice<UInt8>) -> [UInt8] { return sha256First16Parts([Array(a), Array(b)]) }");
			lines.push("  public static func sha256First16Triple(_ a: [UInt8], _ b: [UInt8], _ c: [UInt8]) -> [UInt8] { return sha256First16Parts([a, b, c]) }");
			lines.push("  public static func sha256First16Triple(_ a: ArraySlice<UInt8>, _ b: ArraySlice<UInt8>, _ c: ArraySlice<UInt8>) -> [UInt8] { return sha256First16Parts([Array(a), Array(b), Array(c)]) }");
			lines.push("}");
			lines.push("public struct VmError: Error, Equatable { public let message: String; public init(_ message: String = \"\") { self.message = message } }");
			lines.push("public extension String { func toLowerCase() -> String { return self.lowercased() }; func toLowerAscii() -> String { return self.lowercased() } }");
			if (includeOption) {
				lines.push("public extension String { func utf8ByteLength() -> Int32 { return Int32(self.utf8.count) }; func utf16ToCodePointOffset(_ at: Utf16Offset) -> Int32 { let target = max(0, min(self.utf16.count, Int(at.value))); let idx = self.utf16.index(self.utf16.startIndex, offsetBy: target); return Int32(self.unicodeScalars.distance(from: self.unicodeScalars.startIndex, to: idx.samePosition(in: self.unicodeScalars) ?? self.unicodeScalars.endIndex)) }; func codePointAt(_ cpOffset: Int32) -> Option<CodePoint> { let i = Int(cpOffset); if i < 0 || i >= self.unicodeScalars.count { return .None }; let idx = self.unicodeScalars.index(self.unicodeScalars.startIndex, offsetBy: i); return .Some(CodePoint(self.unicodeScalars[idx].value)) } }");
				lines.push("public extension Array { func find(_ pred: (Element) -> Bool) -> Option<Element> { for x in self { if pred(x) { return .Some(x) } }; return .None } }");
			} else {
				lines.push("public extension String { func utf8ByteLength() -> Int32 { return Int32(self.utf8.count) }; func utf16ToCodePointOffset(_ at: Utf16Offset) -> Int32 { let target = max(0, min(self.utf16.count, Int(at.value))); let idx = self.utf16.index(self.utf16.startIndex, offsetBy: target); return Int32(self.unicodeScalars.distance(from: self.unicodeScalars.startIndex, to: idx.samePosition(in: self.unicodeScalars) ?? self.unicodeScalars.endIndex)) }; func codePointAt(_ cpOffset: Int32) -> CodePoint? { let i = Int(cpOffset); if i < 0 || i >= self.unicodeScalars.count { return nil }; let idx = self.unicodeScalars.index(self.unicodeScalars.startIndex, offsetBy: i); return CodePoint(self.unicodeScalars[idx].value) } }");
			}
			lines.push("public struct CodePoint: Equatable, Hashable { public let value: UInt32; public init(_ value: UInt32) { self.value = value }; public static func tryFrom(_ raw: Int32) -> CodePoint? { return raw >= 0 && raw <= 0x10FFFF ? CodePoint(UInt32(raw)) : nil } }");
			lines.push("public struct Utf16Offset: Equatable, Hashable { public let value: Int32; public init(_ value: Int32) { self.value = value } }");
			lines.push("public typealias Enum = Any");
			lines.push("public var _beepEnumRegistry: [String: [Any]] = [:]");
			lines.push("public var _beepDecoderRegistry: [String: (String) -> Any] = [:]");
			lines.push("public struct EnumRecord<K, V> { public let data: [String: V]; public init(_ data: [String: V] = [:]) { self.data = data } }");
			lines.push("public extension EnumRecord where K == Any, V == Any { static func registerEnum(_ typeName: String, _ casesList: [Any]) { _beepEnumRegistry[typeName] = casesList }; static func registerDecoder(_ typeName: String, _ decoder: @escaping (String) -> Any) { _beepDecoderRegistry[typeName] = decoder }; static func cases<E>(_ typeName: String? = nil) -> [E] { let src: [Any] = typeName.flatMap { _beepEnumRegistry[$0] } ?? _beepEnumRegistry.values.flatMap { $0 }; return src.compactMap { $0 as? E } }; static func keys(_ rec: Any) -> [String] { return Mirror(reflecting: rec).children.compactMap { $0.label } }; static func name(_ e: Any) -> String { return String(describing: e) } }");
			if (includeOption) {
				lines.push("public extension EnumRecord where K == Any, V == Any { static func fromName<E>(_ name: String, _ typeName: String? = nil) -> Option<E> { let pool: [Any] = typeName.flatMap { _beepEnumRegistry[$0] } ?? _beepEnumRegistry.values.flatMap { $0 }; let low = name.lowercased(); for c in pool { let k = String(describing: c); if k == name || k.lowercased() == low, let typed = c as? E { return .Some(typed) } }; return .None } }");
			}
			if (!includeJsonError) {
				lines.push("public enum JsonError { case Invalid(String); case InvalidJson(String); case TypeMismatch(String); case DepthExceeded; public func message() -> String { switch self { case .Invalid(let m), .InvalidJson(let m), .TypeMismatch(let m): return m; case .DepthExceeded: return \"depth exceeded\" } } }");
			} else {
				lines.push("public extension JsonError { func message() -> String { switch self { case .Invalid(let m), .InvalidJson(let m), .TypeMismatch(let m): return m; case .DepthExceeded: return \"depth exceeded\" } } }");
			}
			lines.push("public func _beepErKey(_ k: Any) -> String { let s = String(describing: k); return s.isEmpty ? s : s.prefix(1).lowercased() + s.dropFirst() }");
			lines.push("public extension EnumRecord { static func keys(_ rec: EnumRecord<K, V>) -> [String] { return Array(rec.data.keys) }; static func fromKeys(_ keys: [K], _ f: (K) -> V) -> EnumRecord<K, V> { var m: [String: V] = [:]; for k in keys { m[_beepErKey(k)] = f(k) }; return EnumRecord<K, V>(m) }; static func fromEntries(_ entries: [[Any]]) -> EnumRecord<K, V> { var m: [String: V] = [:]; for e in entries where e.count >= 2 { if let v = e[1] as? V { m[_beepErKey(e[0])] = v } }; return EnumRecord<K, V>(m) }; static func get(_ rec: EnumRecord<K, V>, _ key: Any) -> V { let raw = String(describing: key); let low = _beepErKey(key); guard let v = rec.data[raw] ?? rec.data[low] ?? rec.data[raw.lowercased()] else { fatalError(\"EnumRecord missing key: \\(raw)\") }; return v } }");
			var jsonErrCase = includeJsonError ? ".Invalid" : ".InvalidJson";
			lines.push("public extension EnumRecord where K == Any, V == Any { static func get(_ rec: Any, _ key: Any) -> Any { let raw = String(describing: key); let low = _beepErKey(key); let mirror = Mirror(reflecting: rec); for child in mirror.children { if child.label == raw || child.label == low { return child.value } }; return \"\" }; static func fmtCell(_ x: Any) -> String { if let b = x as? Bool { return b ? \"Yes\" : \"No\" }; return String(describing: x) }; static func compareCell(_ a: Any, _ b: Any) -> Int32 { if let ai = a as? Int32, let bi = b as? Int32 { return ai < bi ? -1 : (ai > bi ? 1 : 0) }; if let ab = a as? Bool, let bb = b as? Bool { return ab == bb ? 0 : (!ab ? -1 : 1) }; let sa = String(describing: a); let sb = String(describing: b); return sa < sb ? -1 : (sa > sb ? 1 : 0) }; static func parseJsonStrict(_ raw: String, _ maxDepth: Int32) -> BeepResult<String, JsonError> { let b = Array(raw.utf8); var i = 0; func ws() { while i < b.count && (b[i] == 32 || b[i] == 9 || b[i] == 10 || b[i] == 13) { i += 1 } }; func isHex(_ c: UInt8) -> Bool { return (c >= 48 && c <= 57) || (c >= 65 && c <= 70) || (c >= 97 && c <= 102) }; func parseStr() -> String? { if i >= b.count || b[i] != 34 { return \"expected quote\" }; i += 1; while i < b.count { let c = b[i]; i += 1; if c == 34 { return nil }; if c < 32 { return \"unescaped control character\" }; if c == 92 { if i >= b.count { return \"unterminated escape\" }; let e = b[i]; i += 1; if e == 34 || e == 92 || e == 47 || e == 98 || e == 102 || e == 110 || e == 114 || e == 116 { continue }; if e == 117 { if i + 4 > b.count { return \"incomplete unicode escape\" }; for k in 0..<4 { if !isHex(b[i + k]) { return \"invalid unicode escape\" } }; i += 4; continue }; return \"invalid escape\" } }; return \"unterminated string\" }; func parseNum() -> String? { if i < b.count && b[i] == 45 { i += 1 }; if i >= b.count { return \"invalid number\" }; if b[i] == 48 { i += 1 } else if b[i] >= 49 && b[i] <= 57 { while i < b.count && b[i] >= 48 && b[i] <= 57 { i += 1 } } else { return \"invalid number\" }; if i < b.count && b[i] == 46 { i += 1; if i >= b.count || b[i] < 48 || b[i] > 57 { return \"invalid fraction\" }; while i < b.count && b[i] >= 48 && b[i] <= 57 { i += 1 } }; if i < b.count && (b[i] == 101 || b[i] == 69) { i += 1; if i < b.count && (b[i] == 43 || b[i] == 45) { i += 1 }; if i >= b.count || b[i] < 48 || b[i] > 57 { return \"invalid exponent\" }; while i < b.count && b[i] >= 48 && b[i] <= 57 { i += 1 } }; return nil }; func matchBytes(_ lit: [UInt8]) -> Bool { if i + lit.count > b.count { return false }; for k in 0..<lit.count { if b[i + k] != lit[k] { return false } }; i += lit.count; return true }; func parseVal(_ depth: Int32) -> JsonError? { ws(); if i >= b.count { return " + jsonErrCase + "(\"unexpected end of input\") }; let ch = b[i]; if ch == 123 { if depth >= maxDepth { return .DepthExceeded }; i += 1; ws(); if i < b.count && b[i] == 125 { i += 1; return nil }; while true { ws(); if let ke = parseStr() { return " + jsonErrCase + "(ke) }; ws(); if i >= b.count || b[i] != 58 { return " + jsonErrCase + "(\"expected colon\") }; i += 1; if let ve = parseVal(depth + 1) { return ve }; ws(); if i >= b.count { return " + jsonErrCase + "(\"unterminated object\") }; let sep = b[i]; if sep == 44 { i += 1; continue }; if sep == 125 { i += 1; return nil }; return " + jsonErrCase + "(\"expected ',' or '}'\") } }; if ch == 91 { if depth >= maxDepth { return .DepthExceeded }; i += 1; ws(); if i < b.count && b[i] == 93 { i += 1; return nil }; while true { if let ve = parseVal(depth + 1) { return ve }; ws(); if i >= b.count { return " + jsonErrCase + "(\"unterminated array\") }; let sep = b[i]; if sep == 44 { i += 1; continue }; if sep == 93 { i += 1; return nil }; return " + jsonErrCase + "(\"expected ',' or ']'\") } }; if ch == 34 { return parseStr().map { " + jsonErrCase + "($0) } }; if ch == 45 || (ch >= 48 && ch <= 57) { return parseNum().map { " + jsonErrCase + "($0) } }; if matchBytes([116,114,117,101]) || matchBytes([102,97,108,115,101]) || matchBytes([110,117,108,108]) { return nil }; return " + jsonErrCase + "(\"unexpected token\") }; if let err = parseVal(0) { return .err(err) }; ws(); if i != b.count { return .err(" + jsonErrCase + "(\"trailing characters\")) }; return .ok(raw) }; static func decodeAs<T>(_ doc: String, _ typeName: String? = nil) -> BeepResult<T, JsonError> { switch parseJsonStrict(doc, 64) { case .err(let e): return .err(e); case .ok: let key = typeName ?? String(describing: T.self); if let dec = _beepDecoderRegistry[key], let res = dec(doc) as? BeepResult<T, JsonError> { return res }; return .err(.TypeMismatch(\"schema decoder not registered\")) } } }");
			lines.push("public protocol Record {}");
			lines.push("public typealias Union = Any");
			lines.push("public struct Html: CustomStringConvertible { public let raw: String; public init(_ raw: String = \"\") { self.raw = raw }; public var description: String { return raw }; public static func option(_ value: String, _ label: String) -> Html { return Html(\"<option value=\\\"\\(value)\\\">\\(label)</option>\") }; public static func select(_ current: Any, _ args: Any...) -> Html { var ph = \"\"; var opts: [Html] = []; if args.count >= 2, let s = args[0] as? String, let arr = args[1] as? [Html] { ph = \" placeholder=\\\"\\(s)\\\"\"; opts = arr } else { for a in args { if let arr = a as? [Html] { opts = arr; break } } }; let inner = opts.map { $0.raw }.joined(); return Html(\"<select value=\\\"\\(String(describing: current))\\\"\\(ph)>\\(inner)</select>\") } }");
			lines.push("public enum IntOps { public static func from(_ v: Int32) -> Int32 { return v }; public static func from(_ v: UInt8) -> Int32 { return Int32(v) }; public static func from(_ v: Int8) -> Int32 { return Int32(UInt8(bitPattern: v)) }; public static func from(_ v: Int16) -> Int32 { return Int32(UInt16(bitPattern: v)) }; public static func tryFrom(_ v: Int32) -> Int32? { return v >= 0 ? v : nil }; public static func parse(_ s: String) -> Int32? { return Int32(s) } }");
			lines.push("public enum Int64Ops { public static func from(_ v: Int32) -> Int64 { return Int64(v) }; public static func from(_ v: UInt32) -> Int64 { return Int64(v) }; public static func from(_ v: UInt8) -> Int64 { return Int64(v) }; public static func from(_ v: Int64) -> Int64 { return v }; public static func tryFrom(_ v: Int32) -> Int64? { return v >= 0 ? Int64(v) : nil }; public static func parse(_ s: String) -> Int64? { return Int64(s) } }");
			lines.push("public struct VmFuel { public let limit: Int64; public init(_ limit: Int64 = 0) { self.limit = limit } }");
			if (includeVmPlugin) {
				var swAdapters = brbr.BeepSessionAdapters.collectAdapters(program);
				lines.push("public typealias beep__vm__BeepVm = BeepVm");
				lines.push("public typealias extern__BeepVm = BeepVm");
				lines.push("public struct BeepVm { public init() {}; public func loadBbc(_ raw: [UInt8], _ meta: Any, _ pool: Any, _ body: Any) -> BeepResult<CompiledModule, VmError> { let cfg = VmPlugin.defaultConfig(true, 100000, 16); switch VmPlugin.loadFromBbc(raw, cfg) { case .success: return .ok(CompiledModule(raw)); case .failure(let e): return .err(VmError(\"\\(e.detailCode): \\(e.message)\")) } }; public func instantiateSession<S>(_ mod: CompiledModule, _ fuel: VmFuel) -> BeepResult<S, VmError> { if fuel.limit <= 0 || fuel.limit > Int64(Int32.max) { return .err(VmError(\"INVALID_LIMIT: fuel limit must be > 0\")) }; let cfg = VmPlugin.defaultConfig(true, Int32(fuel.limit), 16); switch VmPlugin.loadFromBbc(mod.raw, cfg) { case .success: return .err(VmError(\"PLUGIN_SESSION_ADAPTER_REQUIRED: BeepVm instantiated plugin module without typed session adapter\")); case .failure(let e): return .err(VmError(\"\\(e.detailCode): \\(e.message)\")) } } }");
				for (al in brbr.BeepSessionAdapters.emitSwiftAdapterClasses(swAdapters)) lines.push(al);
				for (fl in brbr.BeepSessionAdapters.emitSwiftFactoryMethods(swAdapters)) lines.push(fl);
			}
			lines.push("public struct Clock { public init() {}; public func monotonic() -> BeepInstant { return BeepInstant(ns: Int64(bitPattern: DispatchTime.now().uptimeNanoseconds)) }; public func now() -> BeepInstant { return BeepInstant(ns: Int64(Date().timeIntervalSince1970 * 1_000_000_000.0)) } }");
			lines.push("public struct Path: CustomStringConvertible { public let raw: String; public init(_ raw: String = \"\") { self.raw = raw }; public var description: String { return raw }; public func toString() -> String { return raw } }");
			lines.push("public extension Int64 { func toI32Checked() -> BeepResult<Int32, String> { return self >= 0 && self <= Int64(Int32.max) ? .ok(Int32(self)) : .err(\"overflow\") }; func checkedAdd(_ other: Int64) -> BeepResult<Int64, ArithErr> { let (r, ov) = self.addingReportingOverflow(other); return ov ? .err(.Overflow) : .ok(r) }; func checkedMul(_ other: Int64) -> BeepResult<Int64, ArithErr> { let (r, ov) = self.multipliedReportingOverflow(by: other); return ov ? .err(.Overflow) : .ok(r) } }");
			lines.push("public extension Int { func checkedAdd(_ other: Int64) -> BeepResult<Int64, ArithErr> { return Int64(self).checkedAdd(other) }; func checkedMul(_ other: Int64) -> BeepResult<Int64, ArithErr> { return Int64(self).checkedMul(other) } }");
			lines.push("public extension UInt32 { func toI32Checked() -> BeepResult<Int32, String> { return self <= UInt32(Int32.max) ? .ok(Int32(self)) : .err(\"overflow\") } }");
			lines.push("public extension Optional { func okOr<E>(_ err: E) -> BeepResult<Wrapped, E> { switch self { case .some(let v): return .ok(v); case .none: return .err(err) } } }");
			if (includeOption) {
				lines.push("public extension Option { func okOr<E>(_ err: E) -> BeepResult<T, E> { switch self { case .Some(let v): return .ok(v); case .None: return .err(err) } } }");
			}
			lines.push("public extension BeepResult { func mapErr<F>(_ f: (E) -> F) -> BeepResult<T, F> { switch self { case .ok(let v): return .ok(v); case .err(let e): return .err(f(e)) } } }");
			lines.push("public func boringEnumIndex<T, E>(_ r: BeepResult<T, E>) -> Int32 { switch r { case .ok: return 0; case .err: return 1 } }");
			lines.push("@inline(__always) public func boringEnumParam_Result_Ok_0<T, E>(_ r: BeepResult<T, E>) -> T { switch r { case .ok(let v): return v; case .err: fatalError(\"enum param mismatch\") } }");
			lines.push("@inline(__always) public func boringEnumParam_Result_Err_0<T, E>(_ r: BeepResult<T, E>) -> E { switch r { case .err(let e): return e; case .ok: fatalError(\"enum param mismatch\") } }");
		} else {
			// Runtime.swift already declares Int32/Double overloads; supply Float and Int64 sub overloads for Beep.
			lines.push("@_disfavoredOverload @inline(__always) public func boringAdd(_ a: Float, _ b: Float) -> Float { return a + b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringSub(_ a: Int64, _ b: Int64) -> Int64 { return a &- b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringSub(_ a: Float, _ b: Float) -> Float { return a - b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringMul(_ a: Float, _ b: Float) -> Float { return a * b }");
			var emittedEnumRecord = false;
			if (programHasBeepModules(program)) {
				lines.push("public var _beepEnumRegistry: [String: [Any]] = [:]");
				lines.push("public struct EnumRecord<K, V> { public let data: [String: V]; public init(_ data: [String: V] = [:]) { self.data = data } }");
				lines.push("public extension EnumRecord where K == Any, V == Any { static func registerEnum(_ typeName: String, _ casesList: [Any]) { _beepEnumRegistry[typeName] = casesList }; static func cases<E>(_ typeName: String? = nil) -> [E] { let src: [Any] = typeName.flatMap { _beepEnumRegistry[$0] } ?? _beepEnumRegistry.values.flatMap { $0 }; return src.compactMap { $0 as? E } }; static func keys(_ rec: Any) -> [String] { return Mirror(reflecting: rec).children.compactMap { $0.label } }; static func name(_ e: Any) -> String { return String(describing: e) } }");
				if (includeOption) {
					lines.push("public extension EnumRecord where K == Any, V == Any { static func fromName<E>(_ name: String, _ typeName: String? = nil) -> Option<E> { let pool: [Any] = typeName.flatMap { _beepEnumRegistry[$0] } ?? _beepEnumRegistry.values.flatMap { $0 }; let low = name.lowercased(); for c in pool { let k = String(describing: c); if k == name || k.lowercased() == low, let typed = c as? E { return .Some(typed) } }; return .None } }");
				}
				lines.push("public func _beepErKey(_ k: Any) -> String { let s = String(describing: k); return s.isEmpty ? s : s.prefix(1).lowercased() + s.dropFirst() }");
				lines.push("public extension EnumRecord { static func keys(_ rec: EnumRecord<K, V>) -> [String] { return Array(rec.data.keys) }; static func fromKeys(_ keys: [K], _ f: (K) -> V) -> EnumRecord<K, V> { var m: [String: V] = [:]; for k in keys { m[_beepErKey(k)] = f(k) }; return EnumRecord<K, V>(m) }; static func fromEntries(_ entries: [[Any]]) -> EnumRecord<K, V> { var m: [String: V] = [:]; for e in entries where e.count >= 2 { if let v = e[1] as? V { m[_beepErKey(e[0])] = v } }; return EnumRecord<K, V>(m) }; static func get(_ rec: EnumRecord<K, V>, _ key: Any) -> V { let raw = String(describing: key); let low = _beepErKey(key); guard let v = rec.data[raw] ?? rec.data[low] ?? rec.data[raw.lowercased()] else { fatalError(\"EnumRecord missing key: \\(raw)\") }; return v } }");
				emittedEnumRecord = true;
			}
			if (includeVmPlugin) {
				lines.push("public typealias BytesView = ArraySlice<UInt8>");
				lines.push("public extension ArraySlice where Element == UInt8 { var length: Int32 { return Int32(self.count) } }");
				if (includeReadError) {
					lines.push("public final class ByteReader { public var data: [UInt8]; public var pos: Int = 0; public init(_ data: BytesView) { self.data = Array(data) }; public static func fromView(_ v: BytesView) -> ByteReader { return ByteReader(v) }; public static func fromBytes(_ b: [UInt8]) -> ByteReader { return ByteReader(b[...]) }; public func bytes(_ n: Int32) -> BeepResult<[UInt8], ReadError> { let c = max(0, Int(n)); if pos + c > data.count { return .err(.Truncated(Int32(pos), n)) }; let out = Array(data[pos..<(pos + c)]); pos += c; return .ok(out) }; public func u8() -> BeepResult<Int8, ReadError> { if pos + 1 > data.count { return .err(.Truncated(Int32(pos), 1)) }; let v = Int8(bitPattern: data[pos]); pos += 1; return .ok(v) }; public func u16le() -> BeepResult<Int16, ReadError> { if pos + 2 > data.count { return .err(.Truncated(Int32(pos), 2)) }; let v = Int16(bitPattern: UInt16(data[pos]) | (UInt16(data[pos + 1]) << 8)); pos += 2; return .ok(v) }; public func u32le() -> BeepResult<Int32, ReadError> { if pos + 4 > data.count { return .err(.Truncated(Int32(pos), 4)) }; let u = UInt32(data[pos]) | (UInt32(data[pos + 1]) << 8) | (UInt32(data[pos + 2]) << 16) | (UInt32(data[pos + 3]) << 24); pos += 4; return .ok(Int32(bitPattern: u)) }; public func f32le() -> BeepResult<Double, ReadError> { switch u32le() { case .ok(let b): return .ok(Double(Float(bitPattern: UInt32(bitPattern: b)))); case .err(let e): return .err(e) } }; public func f64le() -> BeepResult<Double, ReadError> { if pos + 8 > data.count { return .err(.Truncated(Int32(pos), 8)) }; let lo = UInt64(data[pos]) | (UInt64(data[pos + 1]) << 8) | (UInt64(data[pos + 2]) << 16) | (UInt64(data[pos + 3]) << 24); let hi = UInt64(data[pos + 4]) | (UInt64(data[pos + 5]) << 8) | (UInt64(data[pos + 6]) << 16) | (UInt64(data[pos + 7]) << 24); pos += 8; return .ok(Double(bitPattern: lo | (hi << 32))) }; public func utf8(_ n: Int32) -> BeepResult<String, ReadError> { let c = max(0, Int(n)); if pos + c > data.count { return .err(.Truncated(Int32(pos), n)) }; let at = Int32(pos); guard let s = String(bytes: data[pos..<(pos + c)], encoding: .utf8) else { return .err(.BadUtf8(at)) }; pos += c; return .ok(s) } }");
					lines.push("public extension Array where Element == UInt8 { func sliceView(_ start: Int32, _ end: Int32) -> BytesView { return self[Int(start)..<Int(end)] }; func sliceCopy(_ start: Int32, _ len: Int32) -> [UInt8] { let s = Swift.max(0, Swift.min(self.count, Int(start))); let e = Swift.max(s, Swift.min(self.count, s + Int(len))); return Array(self[s..<e]) }; func u32leAt(_ at: Int32) -> BeepResult<Int32, ReadError> { let i = Int(at); if i < 0 || i + 4 > self.count { return .err(.Truncated(at, 4)) }; let u = UInt32(self[i]) | (UInt32(self[i + 1]) << 8) | (UInt32(self[i + 2]) << 16) | (UInt32(self[i + 3]) << 24); return .ok(Int32(bitPattern: u)) } }");
				} else {
					lines.push("public extension Array where Element == UInt8 { func sliceView(_ start: Int32, _ end: Int32) -> BytesView { return self[Int(start)..<Int(end)] }; func sliceCopy(_ start: Int32, _ len: Int32) -> [UInt8] { let s = Swift.max(0, Swift.min(self.count, Int(start))); let e = Swift.max(s, Swift.min(self.count, s + Int(len))); return Array(self[s..<e]) } }");
				}
				lines.push("public extension Int32 { func toI32Checked() -> BeepResult<Int32, String> { return self >= 0 ? .ok(self) : .err(\"overflow\") }; func checkedAdd(_ other: Int32) -> BeepResult<Int32, ArithErr> { let (v, ov) = self.addingReportingOverflow(other); return ov ? .err(.Overflow) : .ok(v) }; func checkedSub(_ other: Int32) -> BeepResult<Int32, ArithErr> { let (v, ov) = self.subtractingReportingOverflow(other); return ov ? .err(.Overflow) : .ok(v) }; func checkedMul(_ other: Int32) -> BeepResult<Int32, ArithErr> { let (v, ov) = self.multipliedReportingOverflow(by: other); return ov ? .err(.Overflow) : .ok(v) }; func checkedDiv(_ other: Int32) -> BeepResult<Int32, ArithErr> { if other == 0 { return .err(.DivByZero) }; let (v, ov) = self.dividedReportingOverflow(by: other); return ov ? .err(.Overflow) : .ok(v) }; func checkedMod(_ other: Int32) -> BeepResult<Int32, ArithErr> { if other == 0 { return .err(.DivByZero) }; let (v, ov) = self.remainderReportingOverflow(dividingBy: other); return ov ? .err(.Overflow) : .ok(v) }; func checkedRem(_ other: Int32) -> BeepResult<Int32, ArithErr> { if other == 0 { return .err(.DivByZero) }; let (v, ov) = self.remainderReportingOverflow(dividingBy: other); return ov ? .err(.Overflow) : .ok(v) }; func checkedNeg() -> BeepResult<Int32, ArithErr> { let (v, ov) = (0 as Int32).subtractingReportingOverflow(self); return ov ? .err(.Overflow) : .ok(v) } }");
				if (!includeArithErr) {
					lines.push("public enum ArithErr: Error, Equatable { case Overflow; case DivByZero }");
				}
				lines.push("public extension Int64 { func toI32Checked() -> BeepResult<Int32, String> { return self >= 0 && self <= Int64(Int32.max) ? .ok(Int32(self)) : .err(\"overflow\") }; func checkedAdd(_ other: Int64) -> BeepResult<Int64, ArithErr> { let (r, ov) = self.addingReportingOverflow(other); return ov ? .err(.Overflow) : .ok(r) }; func checkedMul(_ other: Int64) -> BeepResult<Int64, ArithErr> { let (r, ov) = self.multipliedReportingOverflow(by: other); return ov ? .err(.Overflow) : .ok(r) } }");
				lines.push("public extension Int { func checkedAdd(_ other: Int64) -> BeepResult<Int64, ArithErr> { return Int64(self).checkedAdd(other) }; func checkedMul(_ other: Int64) -> BeepResult<Int64, ArithErr> { return Int64(self).checkedMul(other) } }");
				lines.push("public extension UInt32 { func toI32Checked() -> BeepResult<Int32, String> { return self <= UInt32(Int32.max) ? .ok(Int32(self)) : .err(\"overflow\") } }");
				lines.push("public extension Optional { func okOr<E>(_ err: E) -> BeepResult<Wrapped, E> { switch self { case .some(let v): return .ok(v); case .none: return .err(err) } } }");
				if (includeOption) {
					lines.push("public extension Option { func okOr<E>(_ err: E) -> BeepResult<T, E> { switch self { case .Some(let v): return .ok(v); case .None: return .err(err) } } }");
				}
				lines.push("public extension BeepResult { func mapErr<F>(_ f: (E) -> F) -> BeepResult<T, F> { switch self { case .ok(let v): return .ok(v); case .err(let e): return .err(f(e)) } } }");
				lines.push("public enum IntOps { public static func from(_ v: Int32) -> Int32 { return v }; public static func from(_ v: UInt8) -> Int32 { return Int32(v) }; public static func from(_ v: Int8) -> Int32 { return Int32(UInt8(bitPattern: v)) }; public static func from(_ v: Int16) -> Int32 { return Int32(UInt16(bitPattern: v)) }; public static func tryFrom(_ v: Int32) -> Int32? { return v >= 0 ? v : nil }; public static func parse(_ s: String) -> Int32? { return Int32(s) } }");
				lines.push("public enum Int64Ops { public static func from(_ v: Int32) -> Int64 { return Int64(v) }; public static func from(_ v: Int64) -> Int64 { return v }; public static func from(_ v: UInt8) -> Int64 { return Int64(v) }; public static func from(_ v: Int8) -> Int64 { return Int64(UInt8(bitPattern: v)) }; public static func from(_ v: Int16) -> Int64 { return Int64(UInt16(bitPattern: v)) }; public static func from(_ v: UInt32) -> Int64 { return Int64(v) }; public static func tryFrom(_ v: Int32) -> Int64? { return v >= 0 ? Int64(v) : nil }; public static func parse(_ s: String) -> Int64? { return Int64(s) } }");
				if (includeJsonError) {
					lines.push("public extension JsonError { func message() -> String { switch self { case .Invalid(let m), .InvalidJson(let m), .TypeMismatch(let m): return m; case .DepthExceeded: return \"depth exceeded\" } } }");
				} else {
					lines.push("public enum JsonError { case Invalid(String); case InvalidJson(String); case TypeMismatch(String); case DepthExceeded; public func message() -> String { switch self { case .Invalid(let m), .InvalidJson(let m), .TypeMismatch(let m): return m; case .DepthExceeded: return \"depth exceeded\" } } }");
				}
				var vmJsonErrCase = includeJsonError ? ".Invalid" : ".InvalidJson";
				lines.push("public var _beepDecoderRegistry: [String: (String) -> Any] = [:]");
				if (!emittedEnumRecord) {
					lines.push("public struct EnumRecord<K, V> { public let data: [String: V]; public init(_ data: [String: V] = [:]) { self.data = data } }");
				}
				lines.push("public extension EnumRecord where K == Any, V == Any { static func parseJsonStrict(_ raw: String, _ maxDepth: Int32) -> BeepResult<String, JsonError> { let b = Array(raw.utf8); var i = 0; func ws() { while i < b.count && (b[i] == 32 || b[i] == 9 || b[i] == 10 || b[i] == 13) { i += 1 } }; func isHex(_ c: UInt8) -> Bool { return (c >= 48 && c <= 57) || (c >= 65 && c <= 70) || (c >= 97 && c <= 102) }; func parseStr() -> String? { if i >= b.count || b[i] != 34 { return \"expected quote\" }; i += 1; while i < b.count { let c = b[i]; i += 1; if c == 34 { return nil }; if c < 32 { return \"unescaped control character\" }; if c == 92 { if i >= b.count { return \"unterminated escape\" }; let e = b[i]; i += 1; if e == 34 || e == 92 || e == 47 || e == 98 || e == 102 || e == 110 || e == 114 || e == 116 { continue }; if e == 117 { if i + 4 > b.count { return \"incomplete unicode escape\" }; for k in 0..<4 { if !isHex(b[i + k]) { return \"invalid unicode escape\" } }; i += 4; continue }; return \"invalid escape\" } }; return \"unterminated string\" }; func parseNum() -> String? { if i < b.count && b[i] == 45 { i += 1 }; if i >= b.count { return \"invalid number\" }; if b[i] == 48 { i += 1 } else if b[i] >= 49 && b[i] <= 57 { while i < b.count && b[i] >= 48 && b[i] <= 57 { i += 1 } } else { return \"invalid number\" }; if i < b.count && b[i] == 46 { i += 1; if i >= b.count || b[i] < 48 || b[i] > 57 { return \"invalid fraction\" }; while i < b.count && b[i] >= 48 && b[i] <= 57 { i += 1 } }; if i < b.count && (b[i] == 101 || b[i] == 69) { i += 1; if i < b.count && (b[i] == 43 || b[i] == 45) { i += 1 }; if i >= b.count || b[i] < 48 || b[i] > 57 { return \"invalid exponent\" }; while i < b.count && b[i] >= 48 && b[i] <= 57 { i += 1 } }; return nil }; func matchBytes(_ lit: [UInt8]) -> Bool { if i + lit.count > b.count { return false }; for k in 0..<lit.count { if b[i + k] != lit[k] { return false } }; i += lit.count; return true }; func parseVal(_ depth: Int32) -> JsonError? { ws(); if i >= b.count { return " + vmJsonErrCase + "(\"unexpected end of input\") }; let ch = b[i]; if ch == 123 { if depth >= maxDepth { return .DepthExceeded }; i += 1; ws(); if i < b.count && b[i] == 125 { i += 1; return nil }; while true { ws(); if let ke = parseStr() { return " + vmJsonErrCase + "(ke) }; ws(); if i >= b.count || b[i] != 58 { return " + vmJsonErrCase + "(\"expected colon\") }; i += 1; if let ve = parseVal(depth + 1) { return ve }; ws(); if i >= b.count { return " + vmJsonErrCase + "(\"unterminated object\") }; let sep = b[i]; if sep == 44 { i += 1; continue }; if sep == 125 { i += 1; return nil }; return " + vmJsonErrCase + "(\"expected ',' or '}'\") } }; if ch == 91 { if depth >= maxDepth { return .DepthExceeded }; i += 1; ws(); if i < b.count && b[i] == 93 { i += 1; return nil }; while true { if let ve = parseVal(depth + 1) { return ve }; ws(); if i >= b.count { return " + vmJsonErrCase + "(\"unterminated array\") }; let sep = b[i]; if sep == 44 { i += 1; continue }; if sep == 93 { i += 1; return nil }; return " + vmJsonErrCase + "(\"expected ',' or ']'\") } }; if ch == 34 { return parseStr().map { " + vmJsonErrCase + "($0) } }; if ch == 45 || (ch >= 48 && ch <= 57) { return parseNum().map { " + vmJsonErrCase + "($0) } }; if matchBytes([116,114,117,101]) || matchBytes([102,97,108,115,101]) || matchBytes([110,117,108,108]) { return nil }; return " + vmJsonErrCase + "(\"unexpected token\") }; if let err = parseVal(0) { return .err(err) }; ws(); if i != b.count { return .err(" + vmJsonErrCase + "(\"trailing characters\")) }; return .ok(raw) }; static func decodeAs<T>(_ doc: String, _ typeName: String? = nil) -> BeepResult<T, JsonError> { switch parseJsonStrict(doc, 64) { case .err(let e): return .err(e); case .ok: let key = typeName ?? String(describing: T.self); if let dec = _beepDecoderRegistry[key], let res = dec(doc) as? BeepResult<T, JsonError> { return res }; return .err(.TypeMismatch(\"schema decoder not registered\")) } } }");
				lines.push("public enum BeepCrypto {");
				lines.push("  private static func sha256First16Parts(_ parts: [[UInt8]]) -> [UInt8] {");
				lines.push("    var data: [UInt8] = []; for p in parts { data.append(contentsOf: p) }");
				lines.push("    let bitLen = UInt64(data.count) * 8");
				lines.push("    data.append(0x80)");
				lines.push("    while (data.count % 64) != 56 { data.append(0) }");
				lines.push("    for s in stride(from: 56, through: 0, by: -8) { data.append(UInt8((bitLen >> UInt64(s)) & 0xFF)) }");
				lines.push("    var h: [UInt32] = [0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19]");
				lines.push("    let k: [UInt32] = [0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2]");
				lines.push("    var off = 0");
				lines.push("    while off < data.count {");
				lines.push("      var w = [UInt32](repeating: 0, count: 64)");
				lines.push("      for i in 0..<16 { w[i] = (UInt32(data[off+i*4])<<24)|(UInt32(data[off+i*4+1])<<16)|(UInt32(data[off+i*4+2])<<8)|UInt32(data[off+i*4+3]) }");
				lines.push("      for i in 16..<64 { let s0=((w[i-15]>>7)|(w[i-15]<<25))^((w[i-15]>>18)|(w[i-15]<<14))^(w[i-15]>>3); let s1=((w[i-2]>>17)|(w[i-2]<<15))^((w[i-2]>>19)|(w[i-2]<<13))^(w[i-2]>>10); w[i]=w[i-16]&+s0&+w[i-7]&+s1 }");
				lines.push("      var a=h[0], b=h[1], c=h[2], d=h[3], e=h[4], f=h[5], g=h[6], hh=h[7]");
				lines.push("      for i in 0..<64 { let S1=((e>>6)|(e<<26))^((e>>11)|(e<<21))^((e>>25)|(e<<7)); let ch=(e&f)^(~e&g); let t1=hh&+S1&+ch&+k[i]&+w[i]; let S0=((a>>2)|(a<<30))^((a>>13)|(a<<19))^((a>>22)|(a<<10)); let maj=(a&b)^(a&c)^(b&c); let t2=S0&+maj; hh=g; g=f; f=e; e=d&+t1; d=c; c=b; b=a; a=t1&+t2 }");
				lines.push("      h[0]=h[0]&+a; h[1]=h[1]&+b; h[2]=h[2]&+c; h[3]=h[3]&+d; h[4]=h[4]&+e; h[5]=h[5]&+f; h[6]=h[6]&+g; h[7]=h[7]&+hh; off += 64");
				lines.push("    }");
				lines.push("    var out: [UInt8] = []; for i in 0..<4 { out.append(UInt8((h[i]>>24)&0xFF)); out.append(UInt8((h[i]>>16)&0xFF)); out.append(UInt8((h[i]>>8)&0xFF)); out.append(UInt8(h[i]&0xFF)) }; return out");
				lines.push("  }");
				lines.push("  public static func sha256First16(_ a: [UInt8]) -> [UInt8] { return sha256First16Parts([a]) }");
				lines.push("  public static func sha256First16(_ a: ArraySlice<UInt8>) -> [UInt8] { return sha256First16Parts([Array(a)]) }");
				lines.push("  public static func sha256First16Pair(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] { return sha256First16Parts([a, b]) }");
				lines.push("  public static func sha256First16Pair(_ a: ArraySlice<UInt8>, _ b: ArraySlice<UInt8>) -> [UInt8] { return sha256First16Parts([Array(a), Array(b)]) }");
				lines.push("  public static func sha256First16Triple(_ a: [UInt8], _ b: [UInt8], _ c: [UInt8]) -> [UInt8] { return sha256First16Parts([a, b, c]) }");
				lines.push("  public static func sha256First16Triple(_ a: ArraySlice<UInt8>, _ b: ArraySlice<UInt8>, _ c: ArraySlice<UInt8>) -> [UInt8] { return sha256First16Parts([Array(a), Array(b), Array(c)]) }");
				lines.push("}");
				lines.push("public struct BeepInstant { public let ns: Int64; public init(ns: Int64 = 0) { self.ns = ns } }");
				lines.push("public struct BeepDuration { public let ns: Int64; public init(ns: Int64 = 0) { self.ns = ns } }");
				lines.push("public typealias extern__Instant = BeepInstant");
				lines.push("public typealias extern__Duration = BeepDuration");
				lines.push("public typealias std__sys__Instant = BeepInstant");
				lines.push("public typealias std__sys__Duration = BeepDuration");
				lines.push("public typealias std__Bytes = [UInt8]");
				lines.push("public typealias std__BytesView = [UInt8]");
				lines.push("public typealias std__bytes__Bytes = [UInt8]");
				lines.push("public struct VmError: Error, Equatable { public let message: String; public init(_ message: String = \"\") { self.message = message } }");
				lines.push("public struct CompiledModule { public let raw: [UInt8]; public init(_ raw: [UInt8] = []) { self.raw = raw } }");
				lines.push("public struct VmFuel { public let limit: Int64; public init(_ limit: Int64 = 0) { self.limit = limit } }");
				lines.push("public typealias beep__vm__CompiledModule = CompiledModule");
				lines.push("public typealias beep__vm__VmFuel = VmFuel");
				lines.push("public typealias beep__vm__VmError = VmError");
				lines.push("public typealias extern__VmFuel = VmFuel");
				lines.push("public typealias extern__VmError = VmError");
				lines.push("public typealias beep__vm__BeepVm = BeepVm");
				lines.push("public typealias extern__BeepVm = BeepVm");
				lines.push("public struct Clock { public init() {}; public func monotonic() -> BeepInstant { return BeepInstant(ns: Int64(bitPattern: DispatchTime.now().uptimeNanoseconds)) }; public func now() -> BeepInstant { return BeepInstant(ns: Int64(Date().timeIntervalSince1970 * 1_000_000_000.0)) } }");
				lines.push("public struct Path: CustomStringConvertible { public let raw: String; public init(_ raw: String = \"\") { self.raw = raw }; public var description: String { return raw }; public func toString() -> String { return raw } }");
				lines.push("public typealias std__sys__Clock = Clock");
				lines.push("public typealias std__sys__Path = Path");
				lines.push("public typealias std__sys__FsError = FsError");
				lines.push("public typealias extern__Clock = Clock");
				lines.push("public typealias extern__Path = Path");
				lines.push("public struct BeepFs { public init() {}; public func read(_ path: Path) -> BeepResult<[UInt8], FsError> { do { let data = try Data(contentsOf: URL(fileURLWithPath: path.raw)); return .ok([UInt8](data)) } catch { return .err(.notFound(operation: [], path: Array(path.raw.utf16), nativeDetail: Array(String(describing: error).utf16))) } } }");
				lines.push("public typealias extern__Fs = BeepFs");
				lines.push("public typealias std__sys__Fs = BeepFs");
				lines.push("extension FsError: Error {}");
				lines.push("public extension String { func toLowerCase() -> String { return self.lowercased() }; func toLowerAscii() -> String { return self.lowercased() } }");
				lines.push("public func boringEnumIndex<T, E>(_ r: BeepResult<T, E>) -> Int32 { switch r { case .ok: return 0; case .err: return 1 } }");
				lines.push("@inline(__always) public func boringEnumParam_Result_Ok_0<T, E>(_ r: BeepResult<T, E>) -> T { switch r { case .ok(let v): return v; case .err: fatalError(\"enum param mismatch\") } }");
				lines.push("@inline(__always) public func boringEnumParam_Result_Err_0<T, E>(_ r: BeepResult<T, E>) -> E { switch r { case .err(let e): return e; case .ok: fatalError(\"enum param mismatch\") } }");
				lines.push("public struct BeepVm { public init() {}; public func loadBbc(_ raw: [UInt8], _ meta: Any? = nil, _ pool: Any? = nil, _ body: Any? = nil) -> BeepResult<CompiledModule, VmError> { let cfg = VmPlugin.defaultConfig(true, 100000, 16); switch VmPlugin.loadFromBbc(raw, cfg) { case .success: return .ok(CompiledModule(raw)); case .failure(let e): return .err(VmError(\"\\(e.detailCode): \\(e.message)\")) } }; public func instantiateSession<S>(_ mod: CompiledModule, _ fuel: VmFuel) -> BeepResult<S, VmError> { if fuel.limit <= 0 || fuel.limit > Int64(Int32.max) { return .err(VmError(\"INVALID_LIMIT: fuel limit must be > 0\")) }; let cfg = VmPlugin.defaultConfig(true, Int32(fuel.limit), 16); switch VmPlugin.loadFromBbc(mod.raw, cfg) { case .success: return .err(VmError(\"PLUGIN_SESSION_ADAPTER_REQUIRED: BeepVm instantiated plugin module without typed session adapter\")); case .failure(let e): return .err(VmError(\"\\(e.detailCode): \\(e.message)\")) } } }");
				var swAdapters2 = brbr.BeepSessionAdapters.collectAdapters(program);
				for (al in brbr.BeepSessionAdapters.emitSwiftAdapterClasses(swAdapters2)) lines.push(al);
				for (fl in brbr.BeepSessionAdapters.emitSwiftFactoryMethods(swAdapters2)) lines.push(fl);
			}
		}
		lines.push("");
		return lines.join("\n");
	}

	static function fnArgsInoutMask(args:Array<bir.IrAst.IrVar>):Int {
		var mask = 0;
		var i = 0;
		while (i < args.length && i < 31) {
			if (args[i].isInout || args[i].ownership == bir.IrTypes.OwnershipKind.OKInout) {
				mask = mask | (1 << i);
			}
			i = i + 1;
		}
		return mask;
	}

	static function fnTypeInoutMask(ty:Null<IrType>):Int {
		if (ty == null) return 0;
		return switch (ty) {
			case TFn(args, _):
				var mask = 0;
				var i = 0;
				while (i < args.length && i < 31) {
					var a:Dynamic = args[i];
					var isInoutArg = (Reflect.field(a, "isInout") == true)
						|| (Reflect.field(a, "ownership") == bir.IrTypes.OwnershipKind.OKInout);
					if (isInoutArg) {
						mask = mask | (1 << i);
					}
					i = i + 1;
				}
				mask;
			case TNull(inner):
				fnTypeInoutMask(inner);
			case _: 0;
		};
	}

	static function typeClassFullName(ty:Null<IrType>):Null<String> {
		if (ty == null) return null;
		return switch (ty) {
			case TClass(fullName, _) | TInterface(fullName, _): fullName;
			case TNull(inner) | TTypeRef(inner) | TTypedef(_, _, _, inner): typeClassFullName(inner);
			case _: null;
		};
	}

	static function collectCalleeInoutMasks(view:IrView):Map<String, Int> {
		var masks = new Map<String, Int>();
		if (view == null || view.program == null) return masks;
		for (mod in view.program.modules) {
			for (decl in mod.decls) {
				switch (decl) {
					case IDClass(cls):
						var isTop = cls.classKind == CKTopLevel;
						for (sf in cls.statics) {
							switch (sf.kind) {
								case IFKMethod(fn):
									var m = fnArgsInoutMask(fn.args);
									if (m != 0) {
										masks.set(cls.fullName + "." + sf.name, m);
										masks.set(cls.name + "." + sf.name, m);
										if (isTop) {
											masks.set(sf.name, m);
										}
									}
								case _:
							}
						}
						for (f in cls.fields) {
							switch (f.kind) {
								case IFKMethod(fn):
									var m = fnArgsInoutMask(fn.args);
									if (m != 0) {
										masks.set(cls.fullName + "#" + f.name, m);
										masks.set(cls.name + "#" + f.name, m);
									}
								case _:
							}
						}
					case IDInterface(iface):
						for (f in iface.fields) {
							switch (f.kind) {
								case IFKMethod(fn):
									var m = fnArgsInoutMask(fn.args);
									if (m != 0) {
										masks.set(iface.fullName + "#" + f.name, m);
										masks.set(iface.name + "#" + f.name, m);
									}
								case _:
							}
						}
					case _:
				}
			}
		}
		return masks;
	}

	static function lookupInoutMaskInHierarchy(
		view:IrView,
		masks:Map<String, Int>,
		ownerFullName:String,
		methodName:String,
		isStatic:Bool
	):Int {
		if (isStatic) {
			var sm = masks.get(ownerFullName + "." + methodName);
			return sm != null ? sm : 0;
		}
		var cur:Null<String> = ownerFullName;
		var depth = 0;
		while (cur != null && depth < 16) {
			var m = masks.get(cur + "#" + methodName);
			if (m != null && m != 0) {
				return m;
			}
			var cls = view != null ? view.getClass(cur) : null;
			if (cls == null) {
				break;
			}
			var nextCur:Null<String> = null;
			if (cls.superClass != null) {
				nextCur = typeClassFullName(cls.superClass);
			}
			if (nextCur == null && cls.interfaces != null) {
				for (ifaceTy in cls.interfaces) {
					var iName = typeClassFullName(ifaceTy);
					if (iName != null) {
						var im = masks.get(iName + "#" + methodName);
						if (im != null && im != 0) {
							return im;
						}
					}
				}
			}
			cur = nextCur;
			depth = depth + 1;
		}
		return 0;
	}

	static function collectLocalInoutAndVarTypes(
		view:IrView,
		closureMasks:Map<Int, Int>,
		varTypes:Map<Int, IrType>
	):Void {
		if (view == null || view.program == null) return;
		for (mod in view.program.modules) {
			for (decl in mod.decls) {
				switch (decl) {
					case IDClass(cls):
						if (cls.ctor != null) {
							switch (cls.ctor.kind) {
								case IFKMethod(fn): walkFuncInoutLocals(fn, closureMasks, varTypes);
								case _:
							}
						}
						for (f in cls.fields) {
							switch (f.kind) {
								case IFKMethod(fn): walkFuncInoutLocals(fn, closureMasks, varTypes);
								case _:
							}
						}
						for (sf in cls.statics) {
							switch (sf.kind) {
								case IFKMethod(fn): walkFuncInoutLocals(fn, closureMasks, varTypes);
								case _:
							}
						}
					case _:
				}
			}
		}
	}

	static function walkFuncInoutLocals(
		fn:bir.IrAst.IrFunc,
		closureMasks:Map<Int, Int>,
		varTypes:Map<Int, IrType>
	):Void {
		if (fn == null) return;
		for (a in fn.args) {
			if (a.ty != null) {
				varTypes.set(a.id, a.ty);
				var fm = fnTypeInoutMask(a.ty);
				if (fm != 0) {
					closureMasks.set(a.id, fm);
				}
			}
		}
		if (fn.body != null) {
			walkExprInoutLocals(fn.body, closureMasks, varTypes);
		}
	}

	static function walkExprInoutLocals(
		e:Null<IrExpr>,
		closureMasks:Map<Int, Int>,
		varTypes:Map<Int, IrType>
	):Void {
		if (e == null) return;
		switch (e.kind) {
			case EVar(v, init):
				if (v.ty != null) {
					varTypes.set(v.id, v.ty);
					var fm = fnTypeInoutMask(v.ty);
					if (fm != 0) {
						closureMasks.set(v.id, fm);
					}
				}
				if (init != null) {
					switch (init.kind) {
						case EFunction(fn):
							var im = fnArgsInoutMask(fn.args);
							if (im != 0) {
								closureMasks.set(v.id, im);
							}
						case _:
					}
					walkExprInoutLocals(init, closureMasks, varTypes);
				}
			case EBlock(stmts):
				for (s in stmts) walkExprInoutLocals(s, closureMasks, varTypes);
			case EIf(cond, thenE, elseE):
				walkExprInoutLocals(cond, closureMasks, varTypes);
				walkExprInoutLocals(thenE, closureMasks, varTypes);
				walkExprInoutLocals(elseE, closureMasks, varTypes);
			case EWhile(cond, body, _):
				walkExprInoutLocals(cond, closureMasks, varTypes);
				walkExprInoutLocals(body, closureMasks, varTypes);
			case ERangeFor(v, startE, endE, body):
				if (v.ty != null) varTypes.set(v.id, v.ty);
				walkExprInoutLocals(startE, closureMasks, varTypes);
				walkExprInoutLocals(endE, closureMasks, varTypes);
				walkExprInoutLocals(body, closureMasks, varTypes);
			case ECall(callee, args):
				walkExprInoutLocals(callee, closureMasks, varTypes);
				for (a in args) walkExprInoutLocals(a, closureMasks, varTypes);
			case EBinOp(_, l, r):
				walkExprInoutLocals(l, closureMasks, varTypes);
				walkExprInoutLocals(r, closureMasks, varTypes);
			case EUnOp(_, _, inner) | ECast(inner, _, _) | EMeta(_, inner) | EThrow(inner) | EEnumIndex(inner) | EEnumParameter(inner, _, _, _):
				walkExprInoutLocals(inner, closureMasks, varTypes);
			case EReturn(inner):
				walkExprInoutLocals(inner, closureMasks, varTypes);
			case EField(t, _, _):
				walkExprInoutLocals(t, closureMasks, varTypes);
			case EArray(t, idx):
				walkExprInoutLocals(t, closureMasks, varTypes);
				walkExprInoutLocals(idx, closureMasks, varTypes);
			case EArrayDecl(elems):
				for (el in elems) walkExprInoutLocals(el, closureMasks, varTypes);
			case ENew(_, _, args):
				for (a in args) walkExprInoutLocals(a, closureMasks, varTypes);
			case EObjectDecl(_, fields):
				for (f in fields) walkExprInoutLocals(f.expr, closureMasks, varTypes);
			case ESwitch(subj, cases, defBody, _):
				walkExprInoutLocals(subj, closureMasks, varTypes);
				for (c in cases) {
					for (val in c.values) walkExprInoutLocals(val, closureMasks, varTypes);
					walkExprInoutLocals(c.body, closureMasks, varTypes);
				}
				walkExprInoutLocals(defBody, closureMasks, varTypes);
			case ETry(body, catches):
				walkExprInoutLocals(body, closureMasks, varTypes);
				for (c in catches) walkExprInoutLocals(c.body, closureMasks, varTypes);
			case EFunction(fn):
				walkFuncInoutLocals(fn, closureMasks, varTypes);
			case _:
		}
	}

	public static function programHasEnum(prog:Null<IrProgram>, enumName:String):Bool {
		if (prog == null || prog.modules == null) return false;
		for (mod in prog.modules) {
			if (mod.decls == null) continue;
			for (d in mod.decls) {
				switch (d) {
					case IDEnum(en) if (en.name == enumName):
						return true;
					case _:
				}
			}
		}
		return false;
	}

	public static function hasDeclaredShortType(prog:IrProgram, shortName:String):Bool {
		var i = 0;
		while (i < prog.modules.length) {
			var mod = prog.modules[i];
			if (mod.name.indexOf("std.") != 0) {
				var di = 0;
				while (di < mod.decls.length) {
					var dName = switch (mod.decls[di]) {
						case IDClass(c):
							if ((c.metaFlags & DeclMetaFlags.EXTERN) != 0) "" else c.name;
						case IDInterface(iface): iface.name;
						case IDEnum(en): en.name;
						case IDTypedef(td): td.name;
						case IDAbstract(ab): ab.name;
					};
					if (dName == "") {
						di = di + 1;
						continue;
					}
					var dot = dName.lastIndexOf(".");
					var sn = dot >= 0 ? dName.substr(dot + 1) : dName;
					if (sn == shortName) {
						return true;
					}
					di = di + 1;
				}
			}
			i = i + 1;
		}
		return false;
	}

	public static function hasModule(prog:IrProgram, moduleName:String):Bool {
		var i = 0;
		while (i < prog.modules.length) {
			if (prog.modules[i].name == moduleName) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}
}
