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
			"@inline(__always) public func boringEnumIndex<T, E: Error>(_ v: Result<T, E>) -> Int32 {",
			"  switch v {",
			"  case .success: return 0",
			"  case .failure: return 1",
			"  }",
			"}",
			"",
			"@inline(__always) public func boringEnumParam_Result_Ok_0<T, E: Error>(_ v: Result<T, E>) -> T {",
			"  switch v {",
			"  case .success(let p): return p",
			"  case .failure: fatalError(\"enum param mismatch\")",
			"  }",
			"}",
			"",
			"@inline(__always) public func boringEnumParam_Result_Err_0<T, E: Error>(_ v: Result<T, E>) -> E {",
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
			"  @discardableResult @inline(never) public static func expectErr<T, E: Error>(_ result: Result<T, E>, _ msg: String? = nil) -> E {",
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
			"public enum Bytes {",
			"  @inline(__always) public static func concat(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] { return a + b }",
			"  @inline(__always) public static func ofString(_ s: String) -> [UInt8] { return Array(s.utf8) }",
			"  @inline(__always) public static func alloc(_ length: Int32) -> [UInt8] { return Array(repeating: 0, count: max(0, Int(length))) }",
			"  @inline(__always) public static func ofData(_ d: [UInt8]) -> [UInt8] { return d }",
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
			"extension Dictionary {",
			"  @inline(__always) public mutating func set(_ key: Key, _ value: Value) { self[key] = value }",
			"  @inline(__always) public func get(_ key: Key) -> Value? { return self[key] }",
			"  @inline(__always) public func exists(_ key: Key) -> Bool { return self[key] != nil }",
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
			"",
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
				? "  public static func readDir(_ path: String) -> Result<[String], FsError> {"
				: "  public static func readDir(_ path: String) -> Result<[String], BoringException> {",
			"    do {",
			"      return .success(try FileManager.default.contentsOfDirectory(atPath: path).sorted())",
			"    } catch {",
			"      return .failure(fsErr(\"readDir\", path, error))",
			"    }",
			"  }",
			hasModule(prog, "std.FsError")
				? "  public static func readText(_ path: String) -> Result<String, FsError> {"
				: "  public static func readText(_ path: String) -> Result<String, BoringException> {",
			"    do {",
			"      return .success(try String(contentsOfFile: path, encoding: .utf8))",
			"    } catch {",
			"      return .failure(fsErr(\"readText\", path, error))",
			"    }",
			"  }",
			hasModule(prog, "std.FsError")
				? "  public static func makeDirs(_ path: String) -> Result<Bool, FsError> {"
				: "  public static func makeDirs(_ path: String) -> Result<Bool, BoringException> {",
			"    do {",
			"      try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)",
			"      return .success(true)",
			"    } catch {",
			"      return .failure(fsErr(\"makeDirs\", path, error))",
			"    }",
			"  }",
			hasModule(prog, "std.FsError")
				? "  public static func writeText(_ path: String, _ content: String) -> Result<Bool, FsError> {"
				: "  public static func writeText(_ path: String, _ content: String) -> Result<Bool, BoringException> {",
			"    do {",
			"      try content.write(toFile: path, atomically: true, encoding: .utf8)",
			"      return .success(true)",
			"    } catch {",
			"      return .failure(fsErr(\"writeText\", path, error))",
			"    }",
			"  }",
			hasModule(prog, "std.FsError")
				? "  public static func appendText(_ path: String, _ content: String) -> Result<Bool, FsError> {"
				: "  public static func appendText(_ path: String, _ content: String) -> Result<Bool, BoringException> {",
			"    do {",
			"      let existing = FileManager.default.fileExists(atPath: path) ? (try String(contentsOfFile: path, encoding: .utf8)) : \"\"",
			"      try (existing + content).write(toFile: path, atomically: true, encoding: .utf8)",
			"      return .success(true)",
			"    } catch {",
			"      return .failure(fsErr(\"appendText\", path, error))",
			"    }",
			"  }",
			hasModule(prog, "std.FsError")
				? "  public static func deleteFile(_ path: String) -> Result<Bool, FsError> {"
				: "  public static func deleteFile(_ path: String) -> Result<Bool, BoringException> {",
			"    do {",
			"      try FileManager.default.removeItem(atPath: path)",
			"      return .success(true)",
			"    } catch {",
			"      return .failure(fsErr(\"deleteFile\", path, error))",
			"    }",
			"  }",
			hasModule(prog, "std.FsError")
				? "  public static func deleteTree(_ path: String) -> Result<Bool, FsError> {"
				: "  public static func deleteTree(_ path: String) -> Result<Bool, BoringException> {",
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
				? "  public static func rename(_ src: String, _ dst: String) -> Result<Bool, FsError> {"
				: "  public static func rename(_ src: String, _ dst: String) -> Result<Bool, BoringException> {",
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
			"}",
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
						var enumSig = en.name + tParams;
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
										var fnName = "boringEnumParam_" + en.name + "_" + ct.name + "_" + Std.string(ai);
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

	public static function emitBeepRuntimeSource(standalone:Bool = true):String {
		var lines:Array<String> = [
			"// Generated by the brbr Swift target (Beep runtime). Do not edit.",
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
		if (standalone) {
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
			lines.push("@_disfavoredOverload @inline(__always) public func boringSub(_ a: Float, _ b: Float) -> Float { return a - b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringSub(_ a: Double, _ b: Double) -> Double { return a - b }");
			lines.push("@inline(__always) public func boringMul(_ a: Int32, _ b: Int32) -> Int32 { return a &* b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringMul(_ a: Float, _ b: Float) -> Float { return a * b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringMul(_ a: Double, _ b: Double) -> Double { return a * b }");
			lines.push("@inline(__always) public func boringUShr(_ a: Int32, _ b: Int32) -> Int32 { return Int32(bitPattern: UInt32(bitPattern: a) >> UInt32(b & 31)) }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringUShr(_ a: Int64, _ b: Int32) -> Int64 { return Int64(bitPattern: UInt64(bitPattern: a) >> UInt64(b & 63)) }");
		} else {
			// Runtime.swift already declares Int32/Double/Int64 overloads; only supply Float overloads for Beep.
			lines.push("@_disfavoredOverload @inline(__always) public func boringAdd(_ a: Float, _ b: Float) -> Float { return a + b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringSub(_ a: Float, _ b: Float) -> Float { return a - b }");
			lines.push("@_disfavoredOverload @inline(__always) public func boringMul(_ a: Float, _ b: Float) -> Float { return a * b }");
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

	static function hasModule(prog:IrProgram, moduleName:String):Bool {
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
