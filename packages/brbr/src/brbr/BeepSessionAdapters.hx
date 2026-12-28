package brbr;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrFunc;
import bir.IrAst.IrTypeDecl;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.IrType;

/**
 * Value packing/unpacking classification for compile-time typed
 * `BeepVm.instantiateSession<S>` adapters across all 5 native targets.
 */
enum AdapterScalarKind {
	ASKBool;
	ASKI32;
	ASKI64;
	ASKF32;
	ASKF64;
	ASKVoid;
	ASKString;
	ASKVmError;
	ASKOption(inner:AdapterScalarKind);
	ASKArray(inner:AdapterScalarKind);
	ASKResult(inner:AdapterScalarKind, errKind:AdapterScalarKind);
	ASKRecord(shortName:String, fullName:String, moduleName:String, fields:Array<AdapterFieldSpec>);
	ASKEnum(shortName:String, fullName:String, moduleName:String, ctors:Array<AdapterCtorSpec>);
	ASKUnsupported(typeName:String);
}

typedef AdapterFieldSpec = {
	name:String,
	ty:IrType,
	kind:AdapterScalarKind
}

typedef AdapterCtorSpec = {
	name:String,
	index:Int,
	args:Array<AdapterFieldSpec>
}

typedef SessionArgSpec = {
	name:String,
	ty:IrType,
	kind:AdapterScalarKind
}

typedef SessionMethodSpec = {
	name:String,
	args:Array<SessionArgSpec>,
	retTy:IrType,
	retKind:AdapterScalarKind
}

typedef SessionAdapterSpec = {
	decl:IrClassDecl,
	moduleName:String,
	shortName:String,
	fullName:String,
	adapterName:String,
	factoryName:String,
	methods:Array<SessionMethodSpec>,
	isInterface:Bool
}

/**
 * Discovers `BeepVm.instantiateSession<S>(mod, cfg)` call sites inside an
 * IrProgram, resolves `S` to a declared interface in `program.modules`,
 * and produces typed adapter specifications for TS, Kotlin, Rust, Swift, and Dart.
 *
 * Supports scalars (Bool, Int, Int64, Float32, Float64, Void), String, Option<T>,
 * Result<T, E>, Array<T>/List<T>, user-defined Records, and user-defined Enums
 * (unit and payload variants). Unsupported types cleanly return null and fall
 * back to `PLUGIN_SESSION_ADAPTER_REQUIRED`.
 *
 * Pure Haxe with zero throw/try/catch/unwrap/expect.
 */
class BeepSessionAdapters {
	public static inline var MAX_TYPE_DEPTH:Int = 16;

	public static function isBuiltinRuntimeEnum(shortName:String):Bool {
		return shortName == "Option"
			|| shortName == "Result"
			|| shortName == "ArithErr"
			|| shortName == "JsonError"
			|| shortName == "ReadError"
			|| shortName == "FsError"
			|| shortName == "VmError";
	}

	public static function sanitizeIdent(name:String):String {
		var out = "";
		var i = 0;
		while (i < name.length) {
			var c = name.charCodeAt(i);
			if (c != null && ((c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95)) {
				out = out + name.charAt(i);
			} else {
				out = out + "_";
			}
			i = i + 1;
		}
		return out == "" ? "Session" : out;
	}

	public static function shortTypeName(fullName:String):String {
		var dot = fullName.lastIndexOf(".");
		return dot >= 0 ? fullName.substr(dot + 1) : fullName;
	}

	public static function factoryMethodName(shortName:String):String {
		return "instantiateSession_" + sanitizeIdent(shortName);
	}

	public static function rustFactoryMethodName(shortName:String):String {
		return "instantiate_session_" + sanitizeIdent(shortName);
	}

	public static function adapterTypeName(shortName:String):String {
		return "__BeepSessionAdapter_" + sanitizeIdent(shortName);
	}

	public static function extractTypeName(ty:Null<IrType>):Null<String> {
		if (ty == null) {
			return null;
		}
		return switch (ty) {
			case TInterface(fullName, _): fullName;
			case TClass(fullName, _): fullName;
			case TTypedef(_, fullName, _, target):
				var inner = extractTypeName(target);
				inner != null ? inner : fullName;
			case TNull(inner): extractTypeName(inner);
			case _: null;
		};
	}

	public static function isResultTypeName(name:String):Bool {
		return name == "Result" || name == "std.Result" || name == "BoringResult" || name == "BeepResult"
			|| StringTools.endsWith(name, ".Result");
	}

	public static function isOptionTypeName(name:String):Bool {
		return name == "Option" || name == "std.Option" || StringTools.endsWith(name, ".Option");
	}

	public static function isArrayTypeName(name:String):Bool {
		return name == "Array" || name == "MutArray" || name == "List"
			|| name == "std.List" || StringTools.endsWith(name, ".List")
			|| StringTools.endsWith(name, ".Array") || StringTools.endsWith(name, ".MutArray");
	}

	public static function isStringTypeName(name:String):Bool {
		return name == "String" || name == "std.String" || StringTools.endsWith(name, ".String");
	}

	public static function isVmErrorTypeName(name:String):Bool {
		return name == "VmError" || StringTools.endsWith(name, ".VmError");
	}

	public static function extractResultOkType(ty:Null<IrType>):Null<IrType> {
		if (ty == null) {
			return null;
		}
		return switch (ty) {
			case TEnum(name, params) if (isResultTypeName(name) && params != null && params.length >= 1):
				params[0];
			case TClass(name, params) if (isResultTypeName(name) && params != null && params.length >= 1):
				params[0];
			case TAbstract(name, params, _) if (isResultTypeName(name) && params != null && params.length >= 1):
				params[0];
			case TTypedef(_, name, params, target):
				if (isResultTypeName(name) && params != null && params.length >= 1) params[0] else extractResultOkType(target);
			case TNull(inner):
				extractResultOkType(inner);
			case _:
				null;
		};
	}

	static function findDeclByName(program:IrProgram, typeName:String):Null<{ decl:IrClassDecl, moduleName:String, isInterface:Bool }> {
		var short = shortTypeName(typeName);
		// Pass 1: exact fullName match
		var mIdx = 0;
		while (mIdx < program.modules.length) {
			var mod = program.modules[mIdx];
			if (mod != null && mod.decls != null) {
				var dIdx = 0;
				while (dIdx < mod.decls.length) {
					switch (mod.decls[dIdx]) {
						case IDInterface(decl) if (decl.fullName == typeName):
							return { decl: decl, moduleName: mod.name, isInterface: true };
						case IDClass(decl) if (decl.fullName == typeName):
							return { decl: decl, moduleName: mod.name, isInterface: false };
						case _:
					}
					dIdx = dIdx + 1;
				}
			}
			mIdx = mIdx + 1;
		}
		// Pass 2: short name fallback
		mIdx = 0;
		while (mIdx < program.modules.length) {
			var mod = program.modules[mIdx];
			if (mod != null && mod.decls != null) {
				var dIdx = 0;
				while (dIdx < mod.decls.length) {
					switch (mod.decls[dIdx]) {
						case IDInterface(decl) if (decl.name == typeName || decl.name == short):
							return { decl: decl, moduleName: mod.name, isInterface: true };
						case IDClass(decl) if (decl.name == typeName || decl.name == short):
							return { decl: decl, moduleName: mod.name, isInterface: false };
						case _:
					}
					dIdx = dIdx + 1;
				}
			}
			mIdx = mIdx + 1;
		}
		return null;
	}

	static function findEnumByName(program:IrProgram, typeName:String):Null<{ decl:IrEnumDecl, moduleName:String }> {
		var short = shortTypeName(typeName);
		// Pass 1: exact fullName match
		var mIdx = 0;
		while (mIdx < program.modules.length) {
			var mod = program.modules[mIdx];
			if (mod != null && mod.decls != null) {
				var dIdx = 0;
				while (dIdx < mod.decls.length) {
					switch (mod.decls[dIdx]) {
						case IDEnum(decl) if (decl.fullName == typeName):
							return { decl: decl, moduleName: mod.name };
						case _:
					}
					dIdx = dIdx + 1;
				}
			}
			mIdx = mIdx + 1;
		}
		// Pass 2: short name fallback
		mIdx = 0;
		while (mIdx < program.modules.length) {
			var mod = program.modules[mIdx];
			if (mod != null && mod.decls != null) {
				var dIdx = 0;
				while (dIdx < mod.decls.length) {
					switch (mod.decls[dIdx]) {
						case IDEnum(decl) if (decl.name == typeName || decl.name == short):
							return { decl: decl, moduleName: mod.name };
						case _:
					}
					dIdx = dIdx + 1;
				}
			}
			mIdx = mIdx + 1;
		}
		return null;
	}

	public static function classifyScalar(ty:Null<IrType>):AdapterScalarKind {
		return classifyValue(ty, null, 0, []);
	}

	public static function classifyValue(ty:Null<IrType>, program:Null<IrProgram>, depth:Int, visiting:Array<String>):AdapterScalarKind {
		if (ty == null) {
			return ASKVoid;
		}
		if (depth > MAX_TYPE_DEPTH) {
			return ASKUnsupported("max_depth");
		}
		return switch (ty) {
			case TVoid: ASKVoid;
			case TBool: ASKBool;
			case TInt(width): width == 64 ? ASKI64 : ASKI32;
			case TFloat(_): ASKF64;
			case TString: ASKString;
			case TAbstract(name, params, underlying):
				if (isResultTypeName(name) && params != null && params.length >= 1) {
					var errK = params.length >= 2 ? classifyValue(params[1], program, depth + 1, visiting) : ASKVmError;
					ASKResult(classifyValue(params[0], program, depth + 1, visiting), errK);
				} else if (isOptionTypeName(name) && params != null && params.length >= 1) {
					ASKOption(classifyValue(params[0], program, depth + 1, visiting));
				} else if (isArrayTypeName(name) && params != null && params.length >= 1) {
					ASKArray(classifyValue(params[0], program, depth + 1, visiting));
				} else if (isStringTypeName(name)) {
					ASKString;
				} else if (isVmErrorTypeName(name)) {
					ASKVmError;
				} else if (name == "Int64" || name == "haxe.Int64" || name == "std.Int64" || StringTools.endsWith(name, ".Int64")) {
					ASKI64;
				} else if (name == "Float32" || name == "Single" || StringTools.endsWith(name, ".Float32")) {
					ASKF32;
				} else if (name == "Float64" || name == "Double" || StringTools.endsWith(name, ".Float64")) {
					ASKF64;
				} else if (name == "Int32" || name == "i32" || StringTools.endsWith(name, ".Int32")) {
					ASKI32;
				} else if (name == "Void" || name == "Unit") {
					ASKVoid;
				} else if (underlying != null) {
					classifyValue(underlying, program, depth + 1, visiting);
				} else {
					ASKUnsupported(name);
				}
			case TEnum(name, params):
				if (isResultTypeName(name) && params != null && params.length >= 1) {
					var errK = params.length >= 2 ? classifyValue(params[1], program, depth + 1, visiting) : ASKVmError;
					ASKResult(classifyValue(params[0], program, depth + 1, visiting), errK);
				} else if (isOptionTypeName(name) && params != null && params.length >= 1) {
					ASKOption(classifyValue(params[0], program, depth + 1, visiting));
				} else if (isVmErrorTypeName(name)) {
					ASKVmError;
				} else if (program != null && visiting.indexOf(name) < 0) {
					var foundEnum = findEnumByName(program, name);
					if (foundEnum != null && foundEnum.decl.typeParams.length == 0) {
						var en = foundEnum.decl;
						var nextV = visiting.copy();
						nextV.push(en.fullName);
						nextV.push(name);
						var ctors:Array<AdapterCtorSpec> = [];
						for (ct in en.ctors) {
							var cArgs:Array<AdapterFieldSpec> = [];
							var ok = true;
							for (ca in ct.args) {
								var ck = classifyValue(ca.ty, program, depth + 1, nextV);
								if (!isKindSupported(ck)) {
									ok = false;
									break;
								}
								cArgs.push({ name: ca.name, ty: ca.ty, kind: ck });
							}
							if (!ok) {
								return ASKUnsupported(name);
							}
							ctors.push({ name: ct.name, index: ct.index, args: cArgs });
						}
						if (ctors.length == 0) {
							return ASKUnsupported(name);
						}
						var sName = en.name != "" ? en.name : shortTypeName(en.fullName);
						ASKEnum(sName, en.fullName, foundEnum.moduleName, ctors);
					} else {
						ASKUnsupported(name);
					}
				} else {
					ASKUnsupported(name);
				}
			case TClass(name, params):
				if (isResultTypeName(name) && params != null && params.length >= 1) {
					var errK = params.length >= 2 ? classifyValue(params[1], program, depth + 1, visiting) : ASKVmError;
					ASKResult(classifyValue(params[0], program, depth + 1, visiting), errK);
				} else if (isOptionTypeName(name) && params != null && params.length >= 1) {
					ASKOption(classifyValue(params[0], program, depth + 1, visiting));
				} else if (isArrayTypeName(name) && params != null && params.length >= 1) {
					ASKArray(classifyValue(params[0], program, depth + 1, visiting));
				} else if (isStringTypeName(name)) {
					ASKString;
				} else if (isVmErrorTypeName(name)) {
					ASKVmError;
				} else if (name == "Int64" || name == "haxe.Int64" || name == "std.Int64") {
					ASKI64;
				} else if (name == "Int" || name == "Int32") {
					ASKI32;
				} else if (name == "Float" || name == "Double") {
					ASKF64;
				} else if (name == "Bool") {
					ASKBool;
				} else if (program != null && visiting.indexOf(name) < 0) {
					var foundCls = findDeclByName(program, name);
					if (foundCls != null && !foundCls.isInterface && foundCls.decl.typeParams.length == 0) {
						var cd = foundCls.decl;
						var nextV = visiting.copy();
						nextV.push(cd.fullName);
						nextV.push(name);
						var recFields:Array<AdapterFieldSpec> = [];
						for (f in cd.fields) {
							if (f != null && !f.isStatic) {
								switch (f.kind) {
									case IFKVar(_, _):
										var fTy = f.ty;
										var fk = classifyValue(fTy, program, depth + 1, nextV);
										if (!isKindSupported(fk)) {
											return ASKUnsupported(name);
										}
										recFields.push({ name: f.name, ty: fTy, kind: fk });
									case _:
								}
							}
						}
						if (recFields.length == 0) {
							return ASKUnsupported(name);
						}
						var sName = cd.name != "" ? cd.name : shortTypeName(cd.fullName);
						ASKRecord(sName, cd.fullName, foundCls.moduleName, recFields);
					} else {
						ASKUnsupported(name);
					}
				} else {
					ASKUnsupported(name);
				}
			case TTypedef(_, _, _, target):
				classifyValue(target, program, depth + 1, visiting);
			case TNull(inner):
				ASKOption(classifyValue(inner, program, depth + 1, visiting));
			case _:
				ASKUnsupported("unknown");
		};
	}

	/**
	 * Resolves the target session type name S from an `ECall(EField(_, "instantiateSession", _), args)` expression.
	 */
	public static function resolveSessionTypeName(e:Null<IrExpr>):Null<String> {
		if (e == null) {
			return null;
		}
		if (e.typeArgs != null && e.typeArgs.length > 0) {
			var n = extractTypeName(e.typeArgs[0]);
			if (n != null && n != "") {
				return n;
			}
		}
		switch (e.kind) {
			case ECall(callee, _):
				if (callee != null && callee.typeArgs != null && callee.typeArgs.length > 0) {
					var cn = extractTypeName(callee.typeArgs[0]);
					if (cn != null && cn != "") {
						return cn;
					}
				}
			case _:
		}
		var okTy = extractResultOkType(e.ty);
		if (okTy != null) {
			return extractTypeName(okTy);
		}
		return null;
	}

	static function isKindSupported(kind:AdapterScalarKind):Bool {
		return switch (kind) {
			case ASKUnsupported(_): false;
			case ASKOption(inner): isKindSupported(inner);
			case ASKArray(inner): isKindSupported(inner);
			case ASKResult(inner, errK): isKindSupported(inner) && isKindSupported(errK);
			case ASKRecord(_, _, _, fields):
				var ok = true;
				for (f in fields) if (!isKindSupported(f.kind)) { ok = false; break; }
				ok;
			case ASKEnum(_, _, _, ctors):
				var ok = true;
				for (c in ctors) {
					for (a in c.args) if (!isKindSupported(a.kind)) { ok = false; break; }
					if (!ok) break;
				}
				ok;
			case _: true;
		};
	}

	public static function buildSpec(program:Null<IrProgram>, typeName:Null<String>):Null<SessionAdapterSpec> {
		if (program == null || typeName == null || typeName == "") {
			return null;
		}
		if (typeName == "S" || typeName == "T" || typeName == "Dynamic" || typeName == "Any" || typeName == "Object") {
			return null;
		}
		var found = findDeclByName(program, typeName);
		// P2-3: Only interface types can be instantiated as typed plugin sessions.
		if (found == null || !found.isInterface) {
			return null;
		}
		var decl = found.decl;
		var methods:Array<SessionMethodSpec> = [];
		var fIdx = 0;
		while (fIdx < decl.fields.length) {
			var field = decl.fields[fIdx];
			if (field != null && !field.isStatic) {
				switch (field.kind) {
					case IFKMethod(func):
						var args:Array<SessionArgSpec> = [];
						var aIdx = 0;
						while (aIdx < func.args.length) {
							var arg = func.args[aIdx];
							var argKind = classifyValue(arg.ty, program, 0, []);
							if (!isKindSupported(argKind)) {
								return null;
							}
							args.push({
								name: arg.name,
								ty: arg.ty,
								kind: argKind
							});
							aIdx = aIdx + 1;
						}
						var retKind = classifyValue(func.retTy, program, 0, []);
						if (!isKindSupported(retKind)) {
							return null;
						}
						methods.push({
							name: field.name,
							args: args,
							retTy: func.retTy,
							retKind: retKind
						});
					case _:
				}
			}
			fIdx = fIdx + 1;
		}
		var short = decl.name != "" ? decl.name : shortTypeName(decl.fullName);
		return {
			decl: decl,
			moduleName: found.moduleName,
			shortName: short,
			fullName: decl.fullName,
			adapterName: adapterTypeName(short),
			factoryName: factoryMethodName(short),
			methods: methods,
			isInterface: found.isInterface
		};
	}

	public static function isInstantiateSessionCall(e:Null<IrExpr>):Bool {
		if (e == null) {
			return false;
		}
		return switch (e.kind) {
			case ECall(callee, _):
				callee != null && switch (callee.kind) {
					case EField(_, fieldName, _):
						fieldName == "instantiateSession" || StringTools.startsWith(fieldName, "instantiateSession_");
					case _:
						false;
				};
			case _:
				false;
		};
	}

	public static function resolveCallAdapter(e:Null<IrExpr>, program:Null<IrProgram>):Null<SessionAdapterSpec> {
		if (!isInstantiateSessionCall(e)) {
			return null;
		}
		switch (e.kind) {
			case ECall(callee, _):
				switch (callee.kind) {
					case EField(_, fieldName, _) if (StringTools.startsWith(fieldName, "instantiateSession_")):
						var suffix = fieldName.substr("instantiateSession_".length);
						var bySuffix = buildSpec(program, suffix);
						if (bySuffix != null) {
							return bySuffix;
						}
					case _:
				}
			case _:
		}
		var typeName = resolveSessionTypeName(e);
		return buildSpec(program, typeName);
	}

	static function rewriteExprCalls(e:Null<IrExpr>, program:IrProgram):Void {
		if (e == null) {
			return;
		}
		switch (e.kind) {
			case ECall(callee, args):
				if (callee != null) {
					switch (callee.kind) {
						case EField(recv, fieldName, isStatic) if (fieldName == "instantiateSession"):
							var spec = resolveCallAdapter(e, program);
							if (spec != null) {
								callee.kind = EField(recv, spec.factoryName, isStatic);
							}
						case _:
					}
				}
				rewriteExprCalls(callee, program);
				for (a in args) rewriteExprCalls(a, program);
			case EField(target, _, _):
				rewriteExprCalls(target, program);
			case EArray(target, index):
				rewriteExprCalls(target, program);
				rewriteExprCalls(index, program);
			case EBinOp(_, lhs, rhs):
				rewriteExprCalls(lhs, program);
				rewriteExprCalls(rhs, program);
			case EUnOp(_, _, operand) | EMeta(_, operand) | EEnumIndex(operand) | EThrow(operand):
				rewriteExprCalls(operand, program);
			case EEnumParameter(inner, _, _, _):
				rewriteExprCalls(inner, program);
			case ECast(inner, _, _):
				rewriteExprCalls(inner, program);
			case ENew(_, _, args) | EArrayDecl(args):
				for (a in args) rewriteExprCalls(a, program);
			case EObjectDecl(_, fields):
				for (f in fields) rewriteExprCalls(f.expr, program);
			case EFunction(func):
				rewriteExprCalls(func.body, program);
			case EVar(_, init):
				rewriteExprCalls(init, program);
			case EBlock(stmts):
				for (s in stmts) rewriteExprCalls(s, program);
			case EIf(cond, thenBranch, elseBranch):
				rewriteExprCalls(cond, program);
				rewriteExprCalls(thenBranch, program);
				rewriteExprCalls(elseBranch, program);
			case ERangeFor(_, startExpr, endExpr, body):
				rewriteExprCalls(startExpr, program);
				rewriteExprCalls(endExpr, program);
				rewriteExprCalls(body, program);
			case EWhile(cond, body, _):
				rewriteExprCalls(cond, program);
				rewriteExprCalls(body, program);
			case ESwitch(subject, cases, defaultBody, _):
				rewriteExprCalls(subject, program);
				for (c in cases) {
					for (v in c.values) rewriteExprCalls(v, program);
					rewriteExprCalls(c.body, program);
				}
				rewriteExprCalls(defaultBody, program);
			case ETry(body, catches):
				rewriteExprCalls(body, program);
				for (c in catches) rewriteExprCalls(c.body, program);
			case EReturn(val):
				rewriteExprCalls(val, program);
			case _:
		}
	}

	public static function rewriteCalls(program:Null<IrProgram>):Void {
		if (program == null || program.modules == null) {
			return;
		}
		for (mod in program.modules) {
			if (mod == null || mod.decls == null) {
				continue;
			}
			for (d in mod.decls) {
				switch (d) {
					case IDClass(decl) | IDInterface(decl):
						if (decl.ctor != null) {
							rewriteExprCalls(decl.ctor.init, program);
							switch (decl.ctor.kind) {
								case IFKMethod(fn): rewriteExprCalls(fn.body, program);
								case _:
							}
						}
						for (f in decl.fields) {
							rewriteExprCalls(f.init, program);
							switch (f.kind) {
								case IFKMethod(fn): rewriteExprCalls(fn.body, program);
								case _:
							}
						}
						for (f in decl.statics) {
							rewriteExprCalls(f.init, program);
							switch (f.kind) {
								case IFKMethod(fn): rewriteExprCalls(fn.body, program);
								case _:
							}
						}
					case _:
				}
			}
		}
	}

	// =========================================================================
	// Shared helpers for emitters
	// =========================================================================

	static function unwrapResult(kind:AdapterScalarKind):{ isResult:Bool, inner:AdapterScalarKind, errKind:AdapterScalarKind } {
		return switch (kind) {
			case ASKResult(inner, errK): { isResult: true, inner: inner, errKind: errK };
			case _: { isResult: false, inner: kind, errKind: ASKVmError };
		};
	}

	static function toSnakeCase(s:String):String {
		var out = "";
		var i = 0;
		while (i < s.length) {
			var c = s.charCodeAt(i);
			if (c != null && c >= 65 && c <= 90) {
				if (i > 0) {
					var prev = s.charCodeAt(i - 1);
					if (prev != null && prev != 95 && !(prev >= 65 && prev <= 90)) {
						out = out + "_";
					}
				}
				out = out + s.charAt(i).toLowerCase();
			} else {
				out = out + s.charAt(i);
			}
			i = i + 1;
		}
		return out;
	}

	static function rustTypePath(moduleName:String, shortName:String):String {
		var segs:Array<String> = [];
		if (moduleName != null && moduleName != "") {
			for (seg in moduleName.split(".")) {
				if (seg != "") segs.push(toSnakeCase(seg));
			}
		}
		return segs.length > 0 ? "crate::" + segs.join("::") + "::" + shortName : "crate::" + shortName;
	}

	// =========================================================================
	// TypeScript adapter emitter
	// =========================================================================

	static function tsTypeOf(k:AdapterScalarKind):String {
		return switch (k) {
			case ASKBool: "boolean";
			case ASKI32 | ASKF32 | ASKF64: "number";
			case ASKI64: "bigint";
			case ASKVoid: "void";
			case ASKString: "string";
			case ASKVmError: "{ readonly message: string }";
			case ASKOption(inner): "{ readonly tag: \"None\" } | { readonly tag: \"Some\"; readonly value: " + tsTypeOf(inner) + " }";
			case ASKArray(inner): tsTypeOf(inner) + "[]";
			case ASKResult(inner, errK):
				"{ readonly ok: true; readonly value: " + tsTypeOf(inner) + " } | { readonly ok: false; readonly error: " + tsTypeOf(errK) + " }";
			case ASKRecord(shortName, _, _, _): shortName;
			case ASKEnum(shortName, _, _, _): shortName;
			case ASKUnsupported(_): "unknown";
		};
	}

	static function tsDefaultOf(k:AdapterScalarKind):String {
		return switch (k) {
			case ASKBool: "false";
			case ASKI32 | ASKF32 | ASKF64: "0";
			case ASKI64: "0n";
			case ASKString: "\"\"";
			case ASKVmError: "{ message: \"\" }";
			case ASKOption(_): "{ tag: \"None\" }";
			case ASKArray(_): "[]";
			case ASKResult(_, errK): "{ ok: false, error: " + tsDefaultOf(errK) + " }";
			case ASKRecord(_, _, _, fields):
				var ps:Array<String> = [];
				for (f in fields) ps.push(f.name + ": " + tsDefaultOf(f.kind));
				"{ " + ps.join(", ") + " }";
			case ASKEnum(_, _, _, ctors):
				if (ctors.length == 0) "{ tag: \"\" }"
				else {
					var c = ctors[0];
					if (c.args.length == 0) "{ tag: \"" + c.name + "\" }"
					else {
						var ps:Array<String> = ["tag: \"" + c.name + "\""];
						for (ai in 0...c.args.length) ps.push("v" + ai + ": " + tsDefaultOf(c.args[ai].kind));
						"{ " + ps.join(", ") + " }";
					}
				}
			case _: "undefined";
		};
	}

	static function tsPack(inst:String, expr:String, k:AdapterScalarKind, seq:Array<Int>, ?errVar:Null<String>):String {
		var id = seq[0];
		seq[0] = id + 1;
		inline function rec(eVar:String):String {
			return errVar == null ? "" : " if (" + errVar + " === null) " + errVar + " = " + eVar + ".error.detailCode + \": \" + " + eVar + ".error.message;";
		}
		return switch (k) {
			case ASKBool: "{ tag: 1, lo: (" + expr + ") ? 1 : 0, hi: 0, f64: 0 }";
			case ASKI32: "{ tag: 2, lo: (" + expr + ") | 0, hi: 0, f64: 0 }";
			case ASKI64: "{ tag: 3, lo: Number((" + expr + ") & 0xffffffffn) | 0, hi: Number(((" + expr + ") >> 32n) & 0xffffffffn) | 0, f64: 0 }";
			case ASKF32: "{ tag: 5, lo: new Int32Array(new Float32Array([" + expr + "]).buffer)[0]!, hi: 0, f64: " + expr + " }";
			case ASKF64: "{ tag: 6, lo: 0, hi: 0, f64: " + expr + " }";
			case ASKVoid: "{ tag: 0, lo: 0, hi: 0, f64: 0 }";
			case ASKString: "(() => { const _r" + id + " = " + inst + ".allocStringSlot(" + expr + "); if (_r" + id + ".ok) return _r" + id + ".value;" + rec("_r" + id) + " return { tag: 0, lo: 0, hi: 0, f64: 0 }; })()";
			case ASKVmError: "(() => { const _r" + id + " = " + inst + ".allocStringSlot((" + expr + ").message); if (_r" + id + ".ok) return _r" + id + ".value;" + rec("_r" + id) + " return { tag: 0, lo: 0, hi: 0, f64: 0 }; })()";
			case ASKOption(inner):
				var v = "_o" + id;
				"(() => { const " + v + " = " + expr + "; if (" + v + ".tag === \"None\") return " + inst + ".allocOptionNoneSlot(); const _s" + id + " = " + inst + ".allocOptionSomeSlot(" + tsPack(inst, v + ".value", inner, seq, errVar) + "); if (_s" + id + ".ok) return _s" + id + ".value;" + rec("_s" + id) + " return " + inst + ".allocOptionNoneSlot(); })()";
			case ASKArray(inner):
				var v = "_a" + id;
				"(() => { const " + v + " = (" + expr + ").map((_e" + id + ") => " + tsPack(inst, "_e" + id, inner, seq, errVar) + "); const _r" + id + " = " + inst + ".allocArraySlot(" + v + ", 0); if (_r" + id + ".ok) return _r" + id + ".value;" + rec("_r" + id) + " return { tag: 0, lo: 0, hi: 0, f64: 0 }; })()";
			case ASKResult(inner, errK):
				var v = "_rs" + id;
				"(() => { const " + v + " = " + expr + "; const _r" + id + " = " + v + ".ok ? " + inst + ".allocResultSlot(false, " + tsPack(inst, v + ".value", inner, seq, errVar) + ") : " + inst + ".allocResultSlot(true, " + tsPack(inst, v + ".error", errK, seq, errVar) + "); if (_r" + id + ".ok) return _r" + id + ".value;" + rec("_r" + id) + " return { tag: 0, lo: 0, hi: 0, f64: 0 }; })()";
			case ASKRecord(_, _, _, fields):
				var v = "_rc" + id;
				var fNames:Array<String> = [];
				var fVals:Array<String> = [];
				for (f in fields) {
					fNames.push("\"" + f.name + "\"");
					fVals.push(tsPack(inst, v + "." + f.name, f.kind, seq, errVar));
				}
				"(() => { const " + v + " = " + expr + "; const _r" + id + " = " + inst + ".allocRecordSlot([" + fNames.join(", ") + "], [" + fVals.join(", ") + "]); if (_r" + id + ".ok) return _r" + id + ".value;" + rec("_r" + id) + " return { tag: 0, lo: 0, hi: 0, f64: 0 }; })()";
			case ASKEnum(_, _, _, ctors):
				var v = "_en" + id;
				var arms:Array<String> = [];
				for (c in ctors) {
					var pArgs:Array<String> = [];
					for (ai in 0...c.args.length) {
						var aName = c.args[ai].name != "" ? c.args[ai].name : ("v" + ai);
						pArgs.push(tsPack(inst, "(" + v + " as any)." + aName + " ?? (" + v + " as any).v" + ai + " ?? (" + v + " as any)._" + ai, c.args[ai].kind, seq, errVar));
					}
					arms.push("if (" + v + ".tag === \"" + c.name + "\") { const _r" + id + " = " + inst + ".allocEnumSlot(" + c.index + ", [" + pArgs.join(", ") + "]); if (_r" + id + ".ok) return _r" + id + ".value;" + rec("_r" + id) + " return { tag: 0, lo: 0, hi: 0, f64: 0 }; }");
				}
				"(() => { const " + v + " = " + expr + "; " + arms.join(" ") + " return { tag: 0, lo: 0, hi: 0, f64: 0 }; })()";
			case ASKUnsupported(_): "{ tag: 0, lo: 0, hi: 0, f64: 0 }";
		};
	}

	static function tsUnpack(inst:String, slotExpr:String, k:AdapterScalarKind, seq:Array<Int>, ?errVar:Null<String>):String {
		var id = seq[0];
		seq[0] = id + 1;
		inline function rec(eVar:String):String {
			return errVar == null ? "" : " if (" + errVar + " === null) " + errVar + " = " + eVar + ".error.detailCode + \": \" + " + eVar + ".error.message;";
		}
		return switch (k) {
			case ASKBool: "((" + slotExpr + ").lo !== 0)";
			case ASKI32: "((" + slotExpr + ").lo | 0)";
			case ASKI64: "BigInt.asIntN(64, (BigInt(((" + slotExpr + ").hi) >>> 0) << 32n) | BigInt(((" + slotExpr + ").lo) >>> 0))";
			case ASKF32: "new Float32Array(new Int32Array([(" + slotExpr + ").lo]).buffer)[0]!";
			case ASKF64: "(" + slotExpr + ").f64";
			case ASKVoid: "undefined";
			case ASKString: "(() => { const _r" + id + " = " + inst + ".readStringSlot(" + slotExpr + "); if (_r" + id + ".ok) return _r" + id + ".value;" + rec("_r" + id) + " return \"\"; })()";
			case ASKVmError: "(() => { const _r" + id + " = " + inst + ".readStringSlot(" + slotExpr + "); if (_r" + id + ".ok) return { message: _r" + id + ".value };" + rec("_r" + id) + " return { message: \"\" }; })()";
			case ASKOption(inner):
				var v = "_os" + id;
				"(() => { const " + v + " = " + slotExpr + "; if (" + inst + ".isOptionNoneSlot(" + v + ")) return { tag: \"None\" as const }; const _p" + id + " = " + inst + ".readOptionSomeSlot(" + v + "); if (_p" + id + ".ok) return { tag: \"Some\" as const, value: " + tsUnpack(inst, "_p" + id + ".value", inner, seq, errVar) + " };" + rec("_p" + id) + " return { tag: \"None\" as const }; })()";
			case ASKArray(inner):
				var v = "_as" + id;
				"(() => { const " + v + " = " + slotExpr + "; const _lr" + id + " = " + inst + ".readArrayLen(" + v + "); if (!_lr" + id + ".ok) {" + rec("_lr" + id) + " return []; } const _out" + id + ": " + tsTypeOf(inner) + "[] = []; for (let _k" + id + " = 0; _k" + id + " < _lr" + id + ".value; _k" + id + "++) { const _er" + id + " = " + inst + ".readArrayElem(" + v + ", _k" + id + "); if (_er" + id + ".ok) _out" + id + ".push(" + tsUnpack(inst, "_er" + id + ".value", inner, seq, errVar) + "); else {" + rec("_er" + id) + " } } return _out" + id + "; })()";
			case ASKResult(inner, errK):
				var v = "_rss" + id;
				"(() => { const " + v + " = " + slotExpr + "; const _isErr" + id + " = " + inst + ".isResultErrSlot(" + v + "); if (!_isErr" + id + ".ok) {" + rec("_isErr" + id) + " return { ok: false as const, error: " + tsDefaultOf(errK) + " }; } const _pr" + id + " = " + inst + ".readResultPayload(" + v + "); if (!_pr" + id + ".ok) {" + rec("_pr" + id) + " return { ok: false as const, error: " + tsDefaultOf(errK) + " }; } return _isErr" + id + ".value ? { ok: false as const, error: " + tsUnpack(inst, "_pr" + id + ".value", errK, seq, errVar) + " } : { ok: true as const, value: " + tsUnpack(inst, "_pr" + id + ".value", inner, seq, errVar) + " }; })()";
			case ASKRecord(_, _, _, fields):
				var v = "_rcs" + id;
				var fPairs:Array<String> = [];
				for (f in fields) {
					var fi = seq[0];
					seq[0] = fi + 1;
					fPairs.push(f.name + ": (() => { const _fr" + fi + " = " + inst + ".readRecordField(" + v + ", \"" + f.name + "\"); if (_fr" + fi + ".ok) return " + tsUnpack(inst, "_fr" + fi + ".value", f.kind, seq, errVar) + ";" + rec("_fr" + fi) + " return " + tsDefaultOf(f.kind) + "; })()");
				}
				"(() => { const " + v + " = " + slotExpr + "; return { " + fPairs.join(", ") + " }; })()";
			case ASKEnum(_, _, _, ctors):
				var v = "_ens" + id;
				var arms:Array<String> = [];
				for (c in ctors) {
					if (c.args.length == 0) {
						arms.push("if (_t" + id + ".value === " + c.index + ") return { tag: \"" + c.name + "\" as const };");
					} else {
						var fPairs:Array<String> = ["tag: \"" + c.name + "\" as const"];
						for (ai in 0...c.args.length) {
							var aName = c.args[ai].name != "" ? c.args[ai].name : ("v" + ai);
							var fi = seq[0];
							seq[0] = fi + 1;
							fPairs.push(aName + ": (() => { const _pr" + fi + " = " + inst + ".readEnumPayload(" + v + ", " + ai + "); if (_pr" + fi + ".ok) return " + tsUnpack(inst, "_pr" + fi + ".value", c.args[ai].kind, seq, errVar) + ";" + rec("_pr" + fi) + " return " + tsDefaultOf(c.args[ai].kind) + "; })()");
						}
						arms.push("if (_t" + id + ".value === " + c.index + ") return { " + fPairs.join(", ") + " };");
					}
				}
				"(() => { const " + v + " = " + slotExpr + "; const _t" + id + " = " + inst + ".readEnumTag(" + v + "); if (_t" + id + ".ok) { " + arms.join(" ") + " } else {" + rec("_t" + id) + " } return " + tsDefaultOf(k) + "; })()";
			case ASKUnsupported(_): "undefined";
		};
	}

	public static function emitTsAdapterClasses(adapters:Array<SessionAdapterSpec>):Array<String> {
		var lines:Array<String> = [];
		for (spec in adapters) {
			lines.push("export class " + spec.adapterName + " {");
			lines.push("  private readonly __inst: __BeepVmPluginInstance;");
			lines.push("  constructor(inst: __BeepVmPluginInstance) { this.__inst = inst; }");
			for (m in spec.methods) {
				var seq = [0];
				var rk = unwrapResult(m.retKind);
				var sigArgs:Array<String> = [];
				var packArgs:Array<String> = [];
				var pErrVar = rk.isResult ? "__packErr" : null;
				for (a in m.args) {
					sigArgs.push(a.name + ": " + tsTypeOf(a.kind));
					packArgs.push(tsPack("this.__inst", a.name, a.kind, seq, pErrVar));
				}
				var retTsTy = tsTypeOf(m.retKind);
				lines.push("  " + m.name + "(" + sigArgs.join(", ") + "): " + retTsTy + " {");
				if (rk.isResult) {
					var packErrExpr = switch (rk.errKind) {
						case ASKVmError: "{ message: __packErr }";
						case ASKString: "__packErr";
						case _: tsDefaultOf(rk.errKind);
					};
					var unpackErrExpr = switch (rk.errKind) {
						case ASKVmError: "{ message: __unpackErr }";
						case ASKString: "__unpackErr";
						case _: tsDefaultOf(rk.errKind);
					};
					lines.push("    let __packErr: string | null = null;");
					lines.push("    const __args = [" + packArgs.join(", ") + "];");
					lines.push("    if (__packErr !== null) return { ok: false, error: " + packErrExpr + " };");
					lines.push("    const __r = this.__inst.invokeByName(\"" + m.name + "\", __args);");
					var errFallback = switch (rk.errKind) {
						case ASKVmError: "{ message: `${__r.error.detailCode}: ${__r.error.message}` }";
						case ASKString: "`${__r.error.detailCode}: ${__r.error.message}`";
						case _: tsDefaultOf(rk.errKind);
					};
					lines.push("    if (!__r.ok) return { ok: false, error: " + errFallback + " };");
					lines.push("    const __i = __r.value.slots.top - 1;");
					lines.push("    const __s = this.__inst.slotAt(__r.value.slots, __i);");
					lines.push("    let __unpackErr: string | null = null;");
					lines.push("    const __v = " + tsUnpack("this.__inst", "__s", m.retKind, seq, "__unpackErr") + ";");
					lines.push("    this.__inst.releaseSlots(__r.value.slots);");
					lines.push("    if (__unpackErr !== null) return { ok: false, error: " + unpackErrExpr + " };");
					lines.push("    return __v;");
				} else {
					lines.push("    const __r = this.__inst.invokeByName(\"" + m.name + "\", [" + packArgs.join(", ") + "]);");
					lines.push("    if (!__r.ok) return " + tsDefaultOf(m.retKind) + ";");
					lines.push("    const __i = __r.value.slots.top - 1;");
					lines.push("    const __s = this.__inst.slotAt(__r.value.slots, __i);");
					lines.push("    const __v = " + tsUnpack("this.__inst", "__s", m.retKind, seq) + ";");
					lines.push("    this.__inst.releaseSlots(__r.value.slots);");
					lines.push("    return __v;");
				}
				lines.push("  }");
			}
			lines.push("}");
		}
		return lines;
	}

	public static function emitTsFactoryMethods(adapters:Array<SessionAdapterSpec>):Array<String> {
		var lines:Array<String> = [];
		for (spec in adapters) {
			lines.push("  " + spec.factoryName + "(mod: CompiledModule, fuel: VmFuel): { readonly ok: true; readonly value: " + spec.adapterName + " } | { readonly ok: false; readonly error: { readonly message: string } } {");
			lines.push("    const limit = Number(fuel.limit);");
			lines.push("    if (!Number.isFinite(limit) || limit <= 0 || limit > 0x7fffffff) return { ok: false, error: { message: \"INVALID_LIMIT: fuel limit must be > 0\" } };");
			lines.push("    const cfg = __BeepVmPlugin.defaultConfig(true, limit, 16);");
			lines.push("    const res = __BeepVmPlugin.loadFromBbc(mod.raw, cfg);");
			lines.push("    if (res.ok) return { ok: true, value: new " + spec.adapterName + "(res.value) };");
			lines.push("    return { ok: false, error: { message: `${res.error.detailCode}: ${res.error.message}` } };");
			lines.push("  }");
		}
		return lines;
	}

	// =========================================================================
	// Kotlin adapter emitter
	// =========================================================================

	static function ktTypeOf(k:AdapterScalarKind):String {
		return switch (k) {
			case ASKBool: "Boolean";
			case ASKI32: "Int";
			case ASKI64: "Long";
			case ASKF32: "Float";
			case ASKF64: "Double";
			case ASKVoid: "Unit";
			case ASKString: "String";
			case ASKVmError: "VmError";
			case ASKOption(inner): "Option<" + ktTypeOf(inner) + ">";
			case ASKArray(inner): "MutableList<" + ktTypeOf(inner) + ">";
			case ASKResult(inner, errK): "boring.runtime.BoringResult<" + ktTypeOf(inner) + ", " + ktTypeOf(errK) + ">";
			case ASKRecord(shortName, _, _, _): shortName;
			case ASKEnum(shortName, _, _, _): shortName;
			case ASKUnsupported(_): "Any?";
		};
	}

	static function ktDefaultOf(k:AdapterScalarKind):String {
		return switch (k) {
			case ASKBool: "false";
			case ASKI32: "0";
			case ASKI64: "0L";
			case ASKF32: "0.0f";
			case ASKF64: "0.0";
			case ASKVoid: "Unit";
			case ASKString: "\"\"";
			case ASKVmError: "VmError(\"\")";
			case ASKOption(_): "Option.None";
			case ASKArray(_): "mutableListOf()";
			case ASKResult(_, errK): "boring.runtime.BoringResult.Err(" + ktDefaultOf(errK) + ")";
			case ASKRecord(shortName, _, _, fields):
				var ps:Array<String> = [];
				for (f in fields) ps.push(ktDefaultOf(f.kind));
				shortName + "(" + ps.join(", ") + ")";
			case ASKEnum(shortName, _, _, ctors):
				if (ctors.length == 0) ""
				else {
					var c = ctors[0];
					if (c.args.length == 0) shortName + "." + c.name
					else {
						var ps:Array<String> = [];
						for (ca in c.args) ps.push(ktDefaultOf(ca.kind));
						shortName + "." + c.name + "(" + ps.join(", ") + ")";
					}
				}
			case _: "null";
		};
	}

	static function ktPack(inst:String, expr:String, k:AdapterScalarKind, seq:Array<Int>, ?errVar:Null<String>):String {
		var id = seq[0];
		seq[0] = id + 1;
		inline function errBranch(eVar:String, fb:String):String {
			return errVar == null
				? "is boring.runtime.BoringResult.Err -> " + fb
				: "is boring.runtime.BoringResult.Err -> { if (" + errVar + " == null) " + errVar + " = " + eVar + ".error.detailCode + \": \" + " + eVar + ".error.message; " + fb + " }";
		}
		return switch (k) {
			case ASKBool: "beep.VmSavedSlot(1, if (" + expr + ") 1 else 0, 0, 0.0)";
			case ASKI32: "beep.VmSavedSlot(2, " + expr + ", 0, 0.0)";
			case ASKI64: "beep.VmSavedSlot(3, ((" + expr + ") and 0xFFFFFFFFL).toInt(), ((" + expr + ") ushr 32).toInt(), 0.0)";
			case ASKF32: "beep.VmSavedSlot(5, java.lang.Float.floatToRawIntBits(" + expr + "), 0, (" + expr + ").toDouble())";
			case ASKF64: "beep.VmSavedSlot(6, 0, 0, " + expr + ")";
			case ASKVoid: "beep.VmSavedSlot(0, 0, 0, 0.0)";
			case ASKString: "(when (val _r" + id + " = " + inst + ".allocStringSlot(" + expr + ")) { is boring.runtime.BoringResult.Ok -> _r" + id + ".value; " + errBranch("_r" + id, "beep.VmSavedSlot(0, 0, 0, 0.0)") + " })";
			case ASKVmError: "(when (val _r" + id + " = " + inst + ".allocStringSlot((" + expr + ").message)) { is boring.runtime.BoringResult.Ok -> _r" + id + ".value; " + errBranch("_r" + id, "beep.VmSavedSlot(0, 0, 0, 0.0)") + " })";
			case ASKOption(inner):
				"(when (val _o" + id + " = " + expr + ") { is Option.None -> " + inst + ".allocOptionNoneSlot(); is Option.Some -> when (val _s" + id + " = " + inst + ".allocOptionSomeSlot(" + ktPack(inst, "_o" + id + ".v", inner, seq, errVar) + ")) { is boring.runtime.BoringResult.Ok -> _s" + id + ".value; " + errBranch("_s" + id, inst + ".allocOptionNoneSlot()") + " } })";
			case ASKArray(inner):
				"(run { val _l" + id + " = (" + expr + ").map { _e" + id + " -> " + ktPack(inst, "_e" + id, inner, seq, errVar) + " }.toMutableList(); when (val _r" + id + " = " + inst + ".allocArraySlot(_l" + id + ", 0)) { is boring.runtime.BoringResult.Ok -> _r" + id + ".value; " + errBranch("_r" + id, "beep.VmSavedSlot(0, 0, 0, 0.0)") + " } })";
			case ASKResult(inner, errK):
				"(when (val _rs" + id + " = " + expr + ") { is boring.runtime.BoringResult.Ok -> when (val _r" + id + " = " + inst + ".allocResultSlot(false, " + ktPack(inst, "_rs" + id + ".value", inner, seq, errVar) + ")) { is boring.runtime.BoringResult.Ok -> _r" + id + ".value; " + errBranch("_r" + id, "beep.VmSavedSlot(0, 0, 0, 0.0)") + " }; is boring.runtime.BoringResult.Err -> when (val _r" + id + " = " + inst + ".allocResultSlot(true, " + ktPack(inst, "_rs" + id + ".error", errK, seq, errVar) + ")) { is boring.runtime.BoringResult.Ok -> _r" + id + ".value; " + errBranch("_r" + id, "beep.VmSavedSlot(0, 0, 0, 0.0)") + " } })";
			case ASKRecord(_, _, _, fields):
				var fNames:Array<String> = [];
				var fVals:Array<String> = [];
				for (f in fields) {
					fNames.push("\"" + f.name + "\"");
					fVals.push(ktPack(inst, "_rc" + id + "." + f.name, f.kind, seq, errVar));
				}
				"(run { val _rc" + id + " = " + expr + "; when (val _r" + id + " = " + inst + ".allocRecordSlot(mutableListOf(" + fNames.join(", ") + "), mutableListOf(" + fVals.join(", ") + "))) { is boring.runtime.BoringResult.Ok -> _r" + id + ".value; " + errBranch("_r" + id, "beep.VmSavedSlot(0, 0, 0, 0.0)") + " } })";
			case ASKEnum(shortName, _, _, ctors):
				var arms:Array<String> = [];
				for (c in ctors) {
					var pArgs:Array<String> = [];
					for (ai in 0...c.args.length) {
						var aName = c.args[ai].name != "" ? c.args[ai].name : ("p" + ai);
						pArgs.push(ktPack(inst, "_en" + id + "." + aName, c.args[ai].kind, seq, errVar));
					}
					var pList = pArgs.length == 0 ? "mutableListOf()" : "mutableListOf(" + pArgs.join(", ") + ")";
					arms.push("is " + shortName + "." + c.name + " -> when (val _r" + id + " = " + inst + ".allocEnumSlot(" + c.index + ", " + pList + ")) { is boring.runtime.BoringResult.Ok -> _r" + id + ".value; " + errBranch("_r" + id, "beep.VmSavedSlot(0, 0, 0, 0.0)") + " }");
				}
				"(when (val _en" + id + " = " + expr + ") { " + arms.join("; ") + " })";
			case ASKUnsupported(_): "beep.VmSavedSlot(0, 0, 0, 0.0)";
		};
	}

	static function ktUnpack(inst:String, slotExpr:String, k:AdapterScalarKind, seq:Array<Int>, ?errVar:Null<String>):String {
		var id = seq[0];
		seq[0] = id + 1;
		inline function errBranch(eVar:String, fb:String):String {
			return errVar == null
				? "is boring.runtime.BoringResult.Err -> " + fb
				: "is boring.runtime.BoringResult.Err -> { if (" + errVar + " == null) " + errVar + " = " + eVar + ".error.detailCode + \": \" + " + eVar + ".error.message; " + fb + " }";
		}
		inline function rec(eVar:String):String {
			return errVar == null ? "" : " if (" + errVar + " == null) " + errVar + " = " + eVar + ".error.detailCode + \": \" + " + eVar + ".error.message;";
		}
		return switch (k) {
			case ASKBool: "(" + slotExpr + ").lo != 0";
			case ASKI32: "(" + slotExpr + ").lo";
			case ASKI64: "((((" + slotExpr + ").hi.toLong() and 0xFFFFFFFFL) shl 32) or ((" + slotExpr + ").lo.toLong() and 0xFFFFFFFFL))";
			case ASKF32: "java.lang.Float.intBitsToFloat((" + slotExpr + ").lo)";
			case ASKF64: "(" + slotExpr + ").f64";
			case ASKVoid: "Unit";
			case ASKString: "(when (val _r" + id + " = " + inst + ".readStringSlot(" + slotExpr + ")) { is boring.runtime.BoringResult.Ok -> _r" + id + ".value; " + errBranch("_r" + id, "\"\"") + " })";
			case ASKVmError: "(when (val _r" + id + " = " + inst + ".readStringSlot(" + slotExpr + ")) { is boring.runtime.BoringResult.Ok -> VmError(_r" + id + ".value); " + errBranch("_r" + id, "VmError(\"\")") + " })";
			case ASKOption(inner):
				"(run { val _os" + id + " = " + slotExpr + "; if (" + inst + ".isOptionNoneSlot(_os" + id + ")) Option.None else when (val _p" + id + " = " + inst + ".readOptionSomeSlot(_os" + id + ")) { is boring.runtime.BoringResult.Ok -> Option.Some(" + ktUnpack(inst, "_p" + id + ".value", inner, seq, errVar) + "); " + errBranch("_p" + id, "Option.None") + " } })";
			case ASKArray(inner):
				"(run { val _as" + id + " = " + slotExpr + "; when (val _lr" + id + " = " + inst + ".readArrayLen(_as" + id + ")) { " + errBranch("_lr" + id, "mutableListOf<" + ktTypeOf(inner) + ">()") + "; is boring.runtime.BoringResult.Ok -> { val _out" + id + " = mutableListOf<" + ktTypeOf(inner) + ">(); var _k" + id + " = 0; while (_k" + id + " < _lr" + id + ".value) { when (val _er" + id + " = " + inst + ".readArrayElem(_as" + id + ", _k" + id + ")) { is boring.runtime.BoringResult.Ok -> _out" + id + ".add(" + ktUnpack(inst, "_er" + id + ".value", inner, seq, errVar) + "); " + errBranch("_er" + id, "{}") + " }; _k" + id + " += 1 }; _out" + id + " } } })";
			case ASKResult(inner, errK):
				"(run { val _rss" + id + " = " + slotExpr + "; val _ie" + id + " = " + inst + ".isResultErrSlot(_rss" + id + "); if (_ie" + id + " is boring.runtime.BoringResult.Err) {" + rec("_ie" + id) + " boring.runtime.BoringResult.Err(" + ktDefaultOf(errK) + ") } else { val _pr" + id + " = " + inst + ".readResultPayload(_rss" + id + "); if (_pr" + id + " is boring.runtime.BoringResult.Err) {" + rec("_pr" + id) + " boring.runtime.BoringResult.Err(" + ktDefaultOf(errK) + ") } else { val _ieOk" + id + " = _ie" + id + " as boring.runtime.BoringResult.Ok<Boolean>; val _prOk" + id + " = _pr" + id + " as boring.runtime.BoringResult.Ok<beep.VmSavedSlot>; if (_ieOk" + id + ".value) boring.runtime.BoringResult.Err(" + ktUnpack(inst, "_prOk" + id + ".value", errK, seq, errVar) + ") else boring.runtime.BoringResult.Ok(" + ktUnpack(inst, "_prOk" + id + ".value", inner, seq, errVar) + ") } } })";
			case ASKRecord(shortName, _, _, fields):
				var fArgs:Array<String> = [];
				for (f in fields) {
					var fi = seq[0];
					seq[0] = fi + 1;
					fArgs.push("(when (val _fr" + fi + " = " + inst + ".readRecordField(_rcs" + id + ", \"" + f.name + "\")) { is boring.runtime.BoringResult.Ok -> " + ktUnpack(inst, "_fr" + fi + ".value", f.kind, seq, errVar) + "; " + errBranch("_fr" + fi, ktDefaultOf(f.kind)) + " })");
				}
				"(run { val _rcs" + id + " = " + slotExpr + "; " + shortName + "(" + fArgs.join(", ") + ") })";
			case ASKEnum(shortName, _, _, ctors):
				var arms:Array<String> = [];
				for (c in ctors) {
					if (c.args.length == 0) {
						arms.push(c.index + " -> " + shortName + "." + c.name);
					} else {
						var pArgs:Array<String> = [];
						for (ai in 0...c.args.length) {
							var fi = seq[0];
							seq[0] = fi + 1;
							pArgs.push("(when (val _pr" + fi + " = " + inst + ".readEnumPayload(_ens" + id + ", " + ai + ")) { is boring.runtime.BoringResult.Ok -> " + ktUnpack(inst, "_pr" + fi + ".value", c.args[ai].kind, seq, errVar) + "; " + errBranch("_pr" + fi, ktDefaultOf(c.args[ai].kind)) + " })");
						}
						arms.push(c.index + " -> " + shortName + "." + c.name + "(" + pArgs.join(", ") + ")");
					}
				}
				"(run { val _ens" + id + " = " + slotExpr + "; when (val _t" + id + " = " + inst + ".readEnumTag(_ens" + id + ")) { " + errBranch("_t" + id, ktDefaultOf(k)) + "; is boring.runtime.BoringResult.Ok -> when (_t" + id + ".value) { " + arms.join("; ") + "; else -> " + ktDefaultOf(k) + " } } })";
			case ASKUnsupported(_): "null";
		};
	}

	public static function emitKotlinAdapterClasses(adapters:Array<SessionAdapterSpec>):Array<String> {
		var lines:Array<String> = [];
		for (spec in adapters) {
			var ifaceRef = spec.shortName;
			lines.push("class " + spec.adapterName + "(private val __inst: beep.VmPluginInstance) : " + ifaceRef + " {");
			for (m in spec.methods) {
				var seq = [0];
				var rk = unwrapResult(m.retKind);
				var sigArgs:Array<String> = [];
				var packArgs:Array<String> = [];
				var pErrVar = rk.isResult ? "__packErr" : null;
				for (a in m.args) {
					sigArgs.push(a.name + ": " + ktTypeOf(a.kind));
					packArgs.push(ktPack("this.__inst", a.name, a.kind, seq, pErrVar));
				}
				var retKtTy = ktTypeOf(m.retKind);
				var argList = packArgs.length == 0 ? "mutableListOf()" : "mutableListOf(" + packArgs.join(", ") + ")";
				var overrideKw = spec.isInterface ? "override " : "";
				lines.push("    " + overrideKw + "fun " + m.name + "(" + sigArgs.join(", ") + "): " + retKtTy + " {");
				if (rk.isResult) {
					var packErrExpr = switch (rk.errKind) {
						case ASKVmError: "VmError(__pe)";
						case ASKString: "__pe";
						case _: ktDefaultOf(rk.errKind);
					};
					var unpackErrExpr = switch (rk.errKind) {
						case ASKVmError: "VmError(__ue)";
						case ASKString: "__ue";
						case _: ktDefaultOf(rk.errKind);
					};
					lines.push("        var __packErr: String? = null");
					lines.push("        val __args = " + argList);
					lines.push("        val __pe = __packErr");
					lines.push("        if (__pe != null) return boring.runtime.BoringResult.Err(" + packErrExpr + ")");
					lines.push("        val __r = this.__inst.invokeByName(\"" + m.name + "\", __args)");
					var errFallback = switch (rk.errKind) {
						case ASKVmError: "VmError(__r.error.detailCode + \": \" + __r.error.message)";
						case ASKString: "__r.error.detailCode + \": \" + __r.error.message";
						case _: ktDefaultOf(rk.errKind);
					};
					lines.push("        return when (__r) {");
					lines.push("            is boring.runtime.BoringResult.Err -> boring.runtime.BoringResult.Err(" + errFallback + ")");
					lines.push("            is boring.runtime.BoringResult.Ok -> { val __s = this.__inst.slotAt(__r.value.slots, __r.value.slots.top - 1); var __unpackErr: String? = null; val __v = " + ktUnpack("this.__inst", "__s", m.retKind, seq, "__unpackErr") + "; this.__inst.releaseSlots(__r.value.slots); val __ue = __unpackErr; if (__ue != null) boring.runtime.BoringResult.Err(" + unpackErrExpr + ") else __v }");
					lines.push("        }");
				} else {
					lines.push("        val __r = this.__inst.invokeByName(\"" + m.name + "\", " + argList + ")");
					lines.push("        return when (__r) {");
					lines.push("            is boring.runtime.BoringResult.Err -> " + ktDefaultOf(m.retKind));
					lines.push("            is boring.runtime.BoringResult.Ok -> { val __s = this.__inst.slotAt(__r.value.slots, __r.value.slots.top - 1); val __v = " + ktUnpack("this.__inst", "__s", m.retKind, seq) + "; this.__inst.releaseSlots(__r.value.slots); __v }");
					lines.push("        }");
				}
				lines.push("    }");
			}
			lines.push("}");
		}
		return lines;
	}

	public static function emitKotlinFactoryMethods(adapters:Array<SessionAdapterSpec>):Array<String> {
		var lines:Array<String> = [];
		for (spec in adapters) {
			lines.push("fun BeepVm." + spec.factoryName + "(mod: CompiledModule, fuel: VmFuel): boring.runtime.BoringResult<" + spec.shortName + ", VmError> { if (fuel.limit <= 0L || fuel.limit > Int.MAX_VALUE.toLong()) return boring.runtime.BoringResult.Err(VmError(\"INVALID_LIMIT: fuel limit must be > 0\")); val cfg = beep.VmPlugin.defaultConfig(true, fuel.limit.toInt(), 16); return when (val r = beep.VmPlugin.loadFromBbc(mod.raw, cfg)) { is boring.runtime.BoringResult.Ok -> boring.runtime.BoringResult.Ok(" + spec.adapterName + "(r.value)); is boring.runtime.BoringResult.Err -> boring.runtime.BoringResult.Err(VmError(r.error.detailCode + \": \" + r.error.message)) } }");
		}
		return lines;
	}

	// =========================================================================
	// Rust adapter emitter
	// =========================================================================

	static function rsTypeOf(k:AdapterScalarKind):String {
		return switch (k) {
			case ASKBool: "bool";
			case ASKI32: "i32";
			case ASKI64: "i64";
			case ASKF32: "f32";
			case ASKF64: "f64";
			case ASKVoid: "()";
			case ASKString: "String";
			case ASKVmError: "VmError";
			case ASKOption(inner): "Option<" + rsTypeOf(inner) + ">";
			case ASKArray(inner): "Vec<" + rsTypeOf(inner) + ">";
			case ASKResult(inner, errK): "Result<" + rsTypeOf(inner) + ", " + rsTypeOf(errK) + ">";
			case ASKRecord(shortName, _, moduleName, _): rustTypePath(moduleName, shortName);
			case ASKEnum(shortName, _, moduleName, _): rustTypePath(moduleName, shortName);
			case ASKUnsupported(_): "()";
		};
	}

	static function rsDefaultOf(k:AdapterScalarKind):String {
		return switch (k) {
			case ASKBool: "false";
			case ASKI32 | ASKI64: "0";
			case ASKF32 | ASKF64: "0.0";
			case ASKString: "String::new()";
			case ASKVmError: "VmError::new(\"\")";
			case ASKOption(_): "None";
			case ASKArray(_): "Vec::new()";
			case ASKResult(_, errK): "Err(" + rsDefaultOf(errK) + ")";
			case ASKRecord(shortName, _, moduleName, fields):
				var ps:Array<String> = [];
				for (f in fields) ps.push(toSnakeCase(f.name) + ": " + rsDefaultOf(f.kind));
				rustTypePath(moduleName, shortName) + " { " + ps.join(", ") + " }";
			case ASKEnum(shortName, _, moduleName, ctors):
				if (ctors.length == 0) "()"
				else {
					var c = ctors[0];
					var path = rustTypePath(moduleName, shortName) + "::" + c.name;
					if (c.args.length == 0) path
					else {
						var ps:Array<String> = [];
						for (ca in c.args) ps.push(rsDefaultOf(ca.kind));
						path + "(" + ps.join(", ") + ")";
					}
				}
			case _: "()";
		};
	}

	static function rsPack(inst:String, expr:String, k:AdapterScalarKind, seq:Array<Int>, ?errVar:Null<String>):String {
		var id = seq[0];
		seq[0] = id + 1;
		inline function errArm(fb:String):String {
			return errVar == null
				? "Err(_) => " + fb
				: "Err(_pe" + id + ") => { if " + errVar + ".is_none() { " + errVar + " = Some(format!(\"{}: {}\", _pe" + id + ".detail_code, _pe" + id + ".message)); } " + fb + " }";
		}
		return switch (k) {
			case ASKBool: "crate::beep::vm_exec_ctrl::VmSavedSlot { tag: 1, lo: if " + expr + " { 1 } else { 0 }, hi: 0, f64: 0.0 }";
			case ASKI32: "crate::beep::vm_exec_ctrl::VmSavedSlot { tag: 2, lo: " + expr + ", hi: 0, f64: 0.0 }";
			case ASKI64: "crate::beep::vm_exec_ctrl::VmSavedSlot { tag: 3, lo: (" + expr + ") as i32, hi: ((" + expr + ") >> 32) as i32, f64: 0.0 }";
			case ASKF32: "crate::beep::vm_exec_ctrl::VmSavedSlot { tag: 5, lo: (" + expr + ").to_bits() as i32, hi: 0, f64: (" + expr + ") as f64 }";
			case ASKF64: "crate::beep::vm_exec_ctrl::VmSavedSlot { tag: 6, lo: 0, hi: 0, f64: " + expr + " }";
			case ASKVoid: "crate::beep::vm_exec_ctrl::VmSavedSlot { tag: 0, lo: 0, hi: 0, f64: 0.0 }";
			case ASKString: "match " + inst + ".alloc_string_slot(&" + expr + ") { Ok(_s" + id + ") => _s" + id + ", " + errArm("crate::beep::vm_exec_ctrl::VmSavedSlot { tag: 0, lo: 0, hi: 0, f64: 0.0 }") + " }";
			case ASKVmError: "match " + inst + ".alloc_string_slot(&(" + expr + ").message) { Ok(_s" + id + ") => _s" + id + ", " + errArm("crate::beep::vm_exec_ctrl::VmSavedSlot { tag: 0, lo: 0, hi: 0, f64: 0.0 }") + " }";
			case ASKOption(inner):
				"match " + expr + " { None => " + inst + ".alloc_option_none_slot(), Some(_v" + id + ") => { let _in" + id + " = " + rsPack(inst, "_v" + id, inner, seq, errVar) + "; match " + inst + ".alloc_option_some_slot(&_in" + id + ") { Ok(_s" + id + ") => _s" + id + ", " + errArm(inst + ".alloc_option_none_slot()") + " } } }";
			case ASKArray(inner):
				"{ let mut _el" + id + ": Vec<crate::beep::vm_exec_ctrl::VmSavedSlot> = Vec::new(); for _e" + id + " in " + expr + ".into_iter() { _el" + id + ".push(" + rsPack(inst, "_e" + id, inner, seq, errVar) + "); } match " + inst + ".alloc_array_slot(&_el" + id + ", 0) { Ok(_s" + id + ") => _s" + id + ", " + errArm("crate::beep::vm_exec_ctrl::VmSavedSlot { tag: 0, lo: 0, hi: 0, f64: 0.0 }") + " } }";
			case ASKResult(inner, errK):
				"match " + expr + " { Ok(_v" + id + ") => { let _in" + id + " = " + rsPack(inst, "_v" + id, inner, seq, errVar) + "; match " + inst + ".alloc_result_slot(false, &_in" + id + ") { Ok(_s" + id + ") => _s" + id + ", " + errArm("crate::beep::vm_exec_ctrl::VmSavedSlot { tag: 0, lo: 0, hi: 0, f64: 0.0 }") + " } }, Err(_e" + id + ") => { let _in" + id + " = " + rsPack(inst, "_e" + id, errK, seq, errVar) + "; match " + inst + ".alloc_result_slot(true, &_in" + id + ") { Ok(_s" + id + ") => _s" + id + ", " + errArm("crate::beep::vm_exec_ctrl::VmSavedSlot { tag: 0, lo: 0, hi: 0, f64: 0.0 }") + " } } }";
			case ASKRecord(_, _, _, fields):
				var fNames:Array<String> = [];
				var fVals:Array<String> = [];
				for (f in fields) {
					fNames.push("\"" + f.name + "\".to_string()");
					fVals.push(rsPack(inst, "_rc" + id + "." + toSnakeCase(f.name), f.kind, seq, errVar));
				}
				"{ let _rc" + id + " = " + expr + "; let _fn" + id + " = vec![" + fNames.join(", ") + "]; let _fv" + id + " = vec![" + fVals.join(", ") + "]; match " + inst + ".alloc_record_slot(&_fn" + id + ", &_fv" + id + ") { Ok(_s" + id + ") => _s" + id + ", " + errArm("crate::beep::vm_exec_ctrl::VmSavedSlot { tag: 0, lo: 0, hi: 0, f64: 0.0 }") + " } }";
			case ASKEnum(shortName, _, moduleName, ctors):
				var arms:Array<String> = [];
				var path = rustTypePath(moduleName, shortName);
				for (c in ctors) {
					if (c.args.length == 0) {
						arms.push(path + "::" + c.name + " => match " + inst + ".alloc_enum_slot(" + c.index + ", &vec![]) { Ok(_s" + id + ") => _s" + id + ", " + errArm("crate::beep::vm_exec_ctrl::VmSavedSlot { tag: 0, lo: 0, hi: 0, f64: 0.0 }") + " }");
					} else {
						var binds:Array<String> = [];
						var pArgs:Array<String> = [];
						for (ai in 0...c.args.length) {
							binds.push("_ea" + id + "_" + ai);
							pArgs.push(rsPack(inst, "_ea" + id + "_" + ai, c.args[ai].kind, seq, errVar));
						}
						arms.push(path + "::" + c.name + "(" + binds.join(", ") + ") => { let _pv" + id + " = vec![" + pArgs.join(", ") + "]; match " + inst + ".alloc_enum_slot(" + c.index + ", &_pv" + id + ") { Ok(_s" + id + ") => _s" + id + ", " + errArm("crate::beep::vm_exec_ctrl::VmSavedSlot { tag: 0, lo: 0, hi: 0, f64: 0.0 }") + " } }");
					}
				}
				"match " + expr + " { " + arms.join(", ") + " }";
			case ASKUnsupported(_): "crate::beep::vm_exec_ctrl::VmSavedSlot { tag: 0, lo: 0, hi: 0, f64: 0.0 }";
		};
	}

	static function rsUnpack(inst:String, slotExpr:String, k:AdapterScalarKind, seq:Array<Int>, ?errVar:Null<String>):String {
		var id = seq[0];
		seq[0] = id + 1;
		inline function errArm(fb:String):String {
			return errVar == null
				? "Err(_) => " + fb
				: "Err(_ue" + id + ") => { if " + errVar + ".is_none() { " + errVar + " = Some(format!(\"{}: {}\", _ue" + id + ".detail_code, _ue" + id + ".message)); } " + fb + " }";
		}
		inline function rec(eVar:String):String {
			return errVar == null ? "" : " if " + errVar + ".is_none() { " + errVar + " = Some(format!(\"{}: {}\", " + eVar + ".detail_code, " + eVar + ".message)); }";
		}
		return switch (k) {
			case ASKBool: "(" + slotExpr + ".lo != 0)";
			case ASKI32: "(" + slotExpr + ".lo)";
			case ASKI64: "(((((" + slotExpr + ".hi as u32) as u64) << 32) | ((" + slotExpr + ".lo as u32) as u64)) as i64)";
			case ASKF32: "f32::from_bits(" + slotExpr + ".lo as u32)";
			case ASKF64: "(" + slotExpr + ".f64)";
			case ASKVoid: "()";
			case ASKString: "match " + inst + ".read_string_slot(&" + slotExpr + ") { Ok(_s" + id + ") => _s" + id + ", " + errArm("String::new()") + " }";
			case ASKVmError: "match " + inst + ".read_string_slot(&" + slotExpr + ") { Ok(_s" + id + ") => VmError::new(_s" + id + "), " + errArm("VmError::new(\"\")") + " }";
			case ASKOption(inner):
				"{ let _os" + id + " = " + slotExpr + ".clone(); if " + inst + ".is_option_none_slot(&_os" + id + ") { None } else { match " + inst + ".read_option_some_slot(&_os" + id + ") { Ok(_p" + id + ") => Some(" + rsUnpack(inst, "_p" + id, inner, seq, errVar) + "), " + errArm("None") + " } } }";
			case ASKArray(inner):
				"{ let _as" + id + " = " + slotExpr + ".clone(); let mut _out" + id + ": Vec<" + rsTypeOf(inner) + "> = Vec::new(); match " + inst + ".read_array_len(&_as" + id + ") { Ok(_len" + id + ") => { for _k" + id + " in 0.._len" + id + " { match " + inst + ".read_array_elem(&_as" + id + ", _k" + id + ") { Ok(_el" + id + ") => _out" + id + ".push(" + rsUnpack(inst, "_el" + id, inner, seq, errVar) + "), " + errArm("{}") + " } } }, " + errArm("{}") + " } _out" + id + " }";
			case ASKResult(inner, errK):
				"{ let _rss" + id + " = " + slotExpr + ".clone(); match " + inst + ".is_result_err_slot(&_rss" + id + ") { Err(_ue_ie" + id + ") => {" + rec("_ue_ie" + id) + " Err(" + rsDefaultOf(errK) + ") }, Ok(_ie" + id + ") => match " + inst + ".read_result_payload(&_rss" + id + ") { Err(_ue_rp" + id + ") => {" + rec("_ue_rp" + id) + " Err(" + rsDefaultOf(errK) + ") }, Ok(_p" + id + ") => if _ie" + id + " { Err(" + rsUnpack(inst, "_p" + id, errK, seq, errVar) + ") } else { Ok(" + rsUnpack(inst, "_p" + id, inner, seq, errVar) + ") } } } }";
			case ASKRecord(shortName, _, moduleName, fields):
				var fArgs:Array<String> = [];
				for (f in fields) {
					var fi = seq[0];
					seq[0] = fi + 1;
					var fErr = errVar == null ? "Err(_) => " + rsDefaultOf(f.kind) : "Err(_ue" + fi + ") => { if " + errVar + ".is_none() { " + errVar + " = Some(format!(\"{}: {}\", _ue" + fi + ".detail_code, _ue" + fi + ".message)); } " + rsDefaultOf(f.kind) + " }";
					fArgs.push(toSnakeCase(f.name) + ": match " + inst + ".read_record_field(&_rcs" + id + ", \"" + f.name + "\") { Ok(_fr" + fi + ") => " + rsUnpack(inst, "_fr" + fi, f.kind, seq, errVar) + ", " + fErr + " }");
				}
				"{ let _rcs" + id + " = " + slotExpr + ".clone(); " + rustTypePath(moduleName, shortName) + " { " + fArgs.join(", ") + " } }";
			case ASKEnum(shortName, _, moduleName, ctors):
				var path = rustTypePath(moduleName, shortName);
				var arms:Array<String> = [];
				for (c in ctors) {
					if (c.args.length == 0) {
						arms.push(c.index + " => " + path + "::" + c.name);
					} else {
						var pArgs:Array<String> = [];
						for (ai in 0...c.args.length) {
							var fi = seq[0];
							seq[0] = fi + 1;
							var pErr = errVar == null ? "Err(_) => " + rsDefaultOf(c.args[ai].kind) : "Err(_ue" + fi + ") => { if " + errVar + ".is_none() { " + errVar + " = Some(format!(\"{}: {}\", _ue" + fi + ".detail_code, _ue" + fi + ".message)); } " + rsDefaultOf(c.args[ai].kind) + " }";
							pArgs.push("match " + inst + ".read_enum_payload(&_ens" + id + ", " + ai + ") { Ok(_pr" + fi + ") => " + rsUnpack(inst, "_pr" + fi, c.args[ai].kind, seq, errVar) + ", " + pErr + " }");
						}
						arms.push(c.index + " => " + path + "::" + c.name + "(" + pArgs.join(", ") + ")");
					}
				}
				"{ let _ens" + id + " = " + slotExpr + ".clone(); match " + inst + ".read_enum_tag(&_ens" + id + ") { Ok(_t" + id + ") => match _t" + id + " { " + arms.join(", ") + ", _ => " + rsDefaultOf(k) + " }, " + errArm(rsDefaultOf(k)) + " } }";
			case ASKUnsupported(_): "()";
		};
	}

	public static function emitRustAdapterStructs(adapters:Array<SessionAdapterSpec>):Array<String> {
		var lines:Array<String> = [];
		for (spec in adapters) {
			var traitName = rustTypePath(spec.moduleName, spec.shortName);
			lines.push("pub struct " + spec.adapterName + " { inst: std::cell::RefCell<crate::beep::vm_plugin::VmPluginInstance> }");
			lines.push("impl " + traitName + " for " + spec.adapterName + " {");
			lines.push("    fn __as_any(&self) -> &dyn std::any::Any where Self: 'static { self }");
			for (m in spec.methods) {
				var seq = [0];
				var rk = unwrapResult(m.retKind);
				var fnName = toSnakeCase(m.name);
				var sigArgs:Array<String> = ["&self"];
				var packArgs:Array<String> = [];
				var pErrVar = rk.isResult ? "__pack_err" : null;
				for (a in m.args) {
					var aName = toSnakeCase(a.name);
					sigArgs.push(aName + ": " + rsTypeOf(a.kind));
					packArgs.push(rsPack("__inst", aName, a.kind, seq, pErrVar));
				}
				var retRsTy = rsTypeOf(m.retKind);
				var vecArg = packArgs.length == 0 ? "None" : "Some(vec![" + packArgs.join(", ") + "])";
				lines.push("    fn " + fnName + "(" + sigArgs.join(", ") + ") -> " + retRsTy + " {");
				lines.push("        let mut __inst = self.inst.borrow_mut();");
				if (rk.isResult) {
					var packErrExpr = switch (rk.errKind) {
						case ASKVmError: "VmError::new(__pe)";
						case ASKString: "__pe";
						case _: rsDefaultOf(rk.errKind);
					};
					var unpackErrExpr = switch (rk.errKind) {
						case ASKVmError: "VmError::new(__ue)";
						case ASKString: "__ue";
						case _: rsDefaultOf(rk.errKind);
					};
					lines.push("        let mut __pack_err: Option<String> = None;");
					lines.push("        let __args = " + vecArg + ";");
					lines.push("        if let Some(__pe) = __pack_err { return Err(" + packErrExpr + "); }");
					lines.push("        match __inst.invoke_by_name(\"" + m.name + "\", __args) {");
					var errFallback = switch (rk.errKind) {
						case ASKVmError: "VmError::new(format!(\"{}: {}\", e.detail_code, e.message))";
						case ASKString: "format!(\"{}: {}\", e.detail_code, e.message)";
						case _: rsDefaultOf(rk.errKind);
					};
					lines.push("            Err(e) => Err(" + errFallback + "),");
					lines.push("            Ok(mut __r) => { let __s = __inst.slot_at(&__r.slots, __r.slots.top - 1); let mut __unpack_err: Option<String> = None; let __v = " + rsUnpack("__inst", "__s", m.retKind, seq, "__unpack_err") + "; __inst.release_slots(&mut __r.slots); if let Some(__ue) = __unpack_err { Err(" + unpackErrExpr + ") } else { __v } }");
				} else {
					lines.push("        let __args = " + vecArg + ";");
					lines.push("        match __inst.invoke_by_name(\"" + m.name + "\", __args) {");
					lines.push("            Err(_) => " + rsDefaultOf(m.retKind) + ",");
					lines.push("            Ok(mut __r) => { let __s = __inst.slot_at(&__r.slots, __r.slots.top - 1); let __v = " + rsUnpack("__inst", "__s", m.retKind, seq) + "; __inst.release_slots(&mut __r.slots); __v }");
				}
				lines.push("        }");
				lines.push("    }");
			}
			lines.push("}");
		}
		return lines;
	}

	public static function emitRustFactoryMethods(adapters:Array<SessionAdapterSpec>):Array<String> {
		var lines:Array<String> = [];
		for (spec in adapters) {
			var fnName = toSnakeCase(spec.factoryName);
			var traitName = rustTypePath(spec.moduleName, spec.shortName);
			var retTy = "std::rc::Rc<std::cell::RefCell<dyn " + traitName + ">>";
			var wrapOk = "std::rc::Rc::new(std::cell::RefCell::new(" + spec.adapterName + " { inst: std::cell::RefCell::new(__inst) }))";
			lines.push("    pub fn " + fnName + "(&self, compiled: impl std::borrow::Borrow<CompiledModule>, fuel: VmFuel) -> Result<" + retTy + ", VmError> {");
			lines.push("        if fuel.limit <= 0 || fuel.limit > (i32::MAX as i64) {");
			lines.push("            return Err(VmError::new(\"INVALID_LIMIT: fuel limit must be > 0\"));");
			lines.push("        }");
			lines.push("        let cfg = crate::beep::vm_plugin::VmPlugin::default_config(true, fuel.limit as i32, 16);");
			lines.push("        match crate::beep::vm_plugin::VmPlugin::load_from_bbc(&compiled.borrow().raw, &cfg, &None, 1, None) {");
			lines.push("            Ok(__inst) => Ok(" + wrapOk + "),");
			lines.push("            Err(e) => Err(VmError::new(format!(\"{}: {}\", e.detail_code, e.message))),");
			lines.push("        }");
			lines.push("    }");
		}
		return lines;
	}

	// =========================================================================
	// Swift adapter emitter
	// =========================================================================

	static function swTypeOf(k:AdapterScalarKind):String {
		return switch (k) {
			case ASKBool: "Bool";
			case ASKI32: "Int32";
			case ASKI64: "Int64";
			case ASKF32: "Float";
			case ASKF64: "Double";
			case ASKVoid: "Void";
			case ASKString: "String";
			case ASKVmError: "VmError";
			case ASKOption(inner): "Option<" + swTypeOf(inner) + ">";
			case ASKArray(inner): "[" + swTypeOf(inner) + "]";
			case ASKResult(inner, errK): "BeepResult<" + swTypeOf(inner) + ", " + swTypeOf(errK) + ">";
			case ASKRecord(shortName, _, _, _): shortName;
			case ASKEnum(shortName, _, _, _): shortName;
			case ASKUnsupported(_): "Any";
		};
	}

	static function swDefaultOf(k:AdapterScalarKind):String {
		return switch (k) {
			case ASKBool: "false";
			case ASKI32: "Int32(0)";
			case ASKI64: "Int64(0)";
			case ASKF32: "Float(0.0)";
			case ASKF64: "0.0";
			case ASKVoid: "()";
			case ASKString: "\"\"";
			case ASKVmError: "VmError(\"\")";
			case ASKOption(_): ".None";
			case ASKArray(_): "[]";
			case ASKResult(_, errK): ".err(" + swDefaultOf(errK) + ")";
			case ASKRecord(shortName, _, _, fields):
				var ps:Array<String> = [];
				for (f in fields) ps.push(f.name + ": " + swDefaultOf(f.kind));
				shortName + "(" + ps.join(", ") + ")";
			case ASKEnum(shortName, _, _, ctors):
				if (ctors.length == 0) "()"
				else {
					var c = ctors[0];
					if (c.args.length == 0) shortName + "." + c.name
					else {
						var ps:Array<String> = [];
						for (ca in c.args) ps.push(swDefaultOf(ca.kind));
						shortName + "." + c.name + "(" + ps.join(", ") + ")";
					}
				}
			case _: "()";
		};
	}

	static function swPack(inst:String, expr:String, k:AdapterScalarKind, seq:Array<Int>, ?errVar:Null<String>):String {
		var id = seq[0];
		seq[0] = id + 1;
		inline function failCase(fb:String):String {
			return errVar == null
				? "case .failure: return " + fb
				: "case .failure(let _pe" + id + "): if " + errVar + " == nil { " + errVar + " = \"\\(_pe" + id + ".detailCode): \\(_pe" + id + ".message)\" }; return " + fb;
		}
		return switch (k) {
			case ASKBool: "VmSavedSlot(tag: 1, lo: (" + expr + ") ? 1 : 0, hi: 0, f64: 0.0)";
			case ASKI32: "VmSavedSlot(tag: 2, lo: " + expr + ", hi: 0, f64: 0.0)";
			case ASKI64: "VmSavedSlot(tag: 3, lo: Int32(truncatingIfNeeded: " + expr + "), hi: Int32(truncatingIfNeeded: (" + expr + ") >> 32), f64: 0.0)";
			case ASKF32: "VmSavedSlot(tag: 5, lo: Int32(bitPattern: (" + expr + ").bitPattern), hi: 0, f64: Double(" + expr + "))";
			case ASKF64: "VmSavedSlot(tag: 6, lo: 0, hi: 0, f64: " + expr + ")";
			case ASKVoid: "VmSavedSlot(tag: 0, lo: 0, hi: 0, f64: 0.0)";
			case ASKString: "({ switch " + inst + ".allocStringSlot(" + expr + ") { case .success(let _s" + id + "): return _s" + id + "; " + failCase("VmSavedSlot(tag: 0, lo: 0, hi: 0, f64: 0.0)") + " } }())";
			case ASKVmError: "({ switch " + inst + ".allocStringSlot((" + expr + ").message) { case .success(let _s" + id + "): return _s" + id + "; " + failCase("VmSavedSlot(tag: 0, lo: 0, hi: 0, f64: 0.0)") + " } }())";
			case ASKOption(inner):
				"({ switch " + expr + " { case .None: return " + inst + ".allocOptionNoneSlot(); case .Some(let _v" + id + "): switch " + inst + ".allocOptionSomeSlot(" + swPack(inst, "_v" + id, inner, seq, errVar) + ") { case .success(let _s" + id + "): return _s" + id + "; " + failCase(inst + ".allocOptionNoneSlot()") + " } } }())";
			case ASKArray(inner):
				"({ let _el" + id + ": [VmSavedSlot] = (" + expr + ").map { _e" + id + " in " + swPack(inst, "_e" + id, inner, seq, errVar) + " }; switch " + inst + ".allocArraySlot(_el" + id + ", 0) { case .success(let _s" + id + "): return _s" + id + "; " + failCase("VmSavedSlot(tag: 0, lo: 0, hi: 0, f64: 0.0)") + " } }())";
			case ASKResult(inner, errK):
				"({ switch " + expr + " { case .ok(let _v" + id + "): switch " + inst + ".allocResultSlot(false, " + swPack(inst, "_v" + id, inner, seq, errVar) + ") { case .success(let _s" + id + "): return _s" + id + "; " + failCase("VmSavedSlot(tag: 0, lo: 0, hi: 0, f64: 0.0)") + " }; case .err(let _e" + id + "): switch " + inst + ".allocResultSlot(true, " + swPack(inst, "_e" + id, errK, seq, errVar) + ") { case .success(let _s" + id + "): return _s" + id + "; " + failCase("VmSavedSlot(tag: 0, lo: 0, hi: 0, f64: 0.0)") + " } } }())";
			case ASKRecord(_, _, _, fields):
				var fNames:Array<String> = [];
				var fVals:Array<String> = [];
				for (f in fields) {
					fNames.push("\"" + f.name + "\"");
					fVals.push(swPack(inst, "_rc" + id + "." + f.name, f.kind, seq, errVar));
				}
				"({ let _rc" + id + " = " + expr + "; switch " + inst + ".allocRecordSlot([" + fNames.join(", ") + "], [" + fVals.join(", ") + "]) { case .success(let _s" + id + "): return _s" + id + "; " + failCase("VmSavedSlot(tag: 0, lo: 0, hi: 0, f64: 0.0)") + " } }())";
			case ASKEnum(_, _, _, ctors):
				var arms:Array<String> = [];
				for (c in ctors) {
					if (c.args.length == 0) {
						arms.push("case ." + c.name + ": switch " + inst + ".allocEnumSlot(" + c.index + ", []) { case .success(let _s" + id + "): return _s" + id + "; " + failCase("VmSavedSlot(tag: 0, lo: 0, hi: 0, f64: 0.0)") + " }");
					} else {
						var binds:Array<String> = [];
						var pArgs:Array<String> = [];
						for (ai in 0...c.args.length) {
							binds.push("let _ea" + id + "_" + ai);
							pArgs.push(swPack(inst, "_ea" + id + "_" + ai, c.args[ai].kind, seq, errVar));
						}
						arms.push("case ." + c.name + "(" + binds.join(", ") + "): switch " + inst + ".allocEnumSlot(" + c.index + ", [" + pArgs.join(", ") + "]) { case .success(let _s" + id + "): return _s" + id + "; " + failCase("VmSavedSlot(tag: 0, lo: 0, hi: 0, f64: 0.0)") + " }");
					}
				}
				"({ switch " + expr + " { " + arms.join("; ") + " } }())";
			case ASKUnsupported(_): "VmSavedSlot(tag: 0, lo: 0, hi: 0, f64: 0.0)";
		};
	}

	static function swUnpack(inst:String, slotExpr:String, k:AdapterScalarKind, seq:Array<Int>, ?errVar:Null<String>):String {
		var id = seq[0];
		seq[0] = id + 1;
		inline function failCase(fb:String):String {
			return errVar == null
				? "case .failure: return " + fb
				: "case .failure(let _ue" + id + "): if " + errVar + " == nil { " + errVar + " = \"\\(_ue" + id + ".detailCode): \\(_ue" + id + ".message)\" }; return " + fb;
		}
		inline function failCaseIdx(idx:Int, fb:String):String {
			return errVar == null
				? "case .failure: return " + fb
				: "case .failure(let _ue" + idx + "): if " + errVar + " == nil { " + errVar + " = \"\\(_ue" + idx + ".detailCode): \\(_ue" + idx + ".message)\" }; return " + fb;
		}
		return switch (k) {
			case ASKBool: "((" + slotExpr + ").lo != 0)";
			case ASKI32: "((" + slotExpr + ").lo)";
			case ASKI64: "((Int64(UInt32(bitPattern: (" + slotExpr + ").hi)) << 32) | Int64(UInt32(bitPattern: (" + slotExpr + ").lo)))";
			case ASKF32: "Float(bitPattern: UInt32(bitPattern: (" + slotExpr + ").lo))";
			case ASKF64: "((" + slotExpr + ").f64)";
			case ASKVoid: "()";
			case ASKString: "({ switch " + inst + ".readStringSlot(" + slotExpr + ") { case .success(let _s" + id + "): return _s" + id + "; " + failCase("\"\"") + " } }())";
			case ASKVmError: "({ switch " + inst + ".readStringSlot(" + slotExpr + ") { case .success(let _s" + id + "): return VmError(_s" + id + "); " + failCase("VmError(\"\")") + " } }())";
			case ASKOption(inner):
				"({ let _os" + id + " = " + slotExpr + "; if " + inst + ".isOptionNoneSlot(_os" + id + ") { return .None }; switch " + inst + ".readOptionSomeSlot(_os" + id + ") { case .success(let _p" + id + "): return .Some(" + swUnpack(inst, "_p" + id, inner, seq, errVar) + "); " + failCase(".None") + " } }())";
			case ASKArray(inner):
				var errEl = errVar == null ? "" : " else if case .failure(let _uee" + id + ") = _er" + id + " { if " + errVar + " == nil { " + errVar + " = \"\\(_uee" + id + ".detailCode): \\(_uee" + id + ".message)\" } }";
				"({ let _as" + id + " = " + slotExpr + "; switch " + inst + ".readArrayLen(_as" + id + ") { " + failCase("[]") + "; case .success(let _len" + id + "): var _out" + id + ": [" + swTypeOf(inner) + "] = []; var _k" + id + ": Int32 = 0; while _k" + id + " < _len" + id + " { let _er" + id + " = " + inst + ".readArrayElem(_as" + id + ", _k" + id + "); if case .success(let _el" + id + ") = _er" + id + " { _out" + id + ".append(" + swUnpack(inst, "_el" + id, inner, seq, errVar) + ") }" + errEl + "; _k" + id + " += 1 }; return _out" + id + " } }())";
			case ASKResult(inner, errK):
				"({ let _rss" + id + " = " + slotExpr + "; switch " + inst + ".isResultErrSlot(_rss" + id + ") { " + failCase(".err(" + swDefaultOf(errK) + ")") + "; case .success(let _ie" + id + "): switch " + inst + ".readResultPayload(_rss" + id + ") { " + failCaseIdx(id, ".err(" + swDefaultOf(errK) + ")") + "; case .success(let _p" + id + "): return _ie" + id + " ? .err(" + swUnpack(inst, "_p" + id, errK, seq, errVar) + ") : .ok(" + swUnpack(inst, "_p" + id, inner, seq, errVar) + ") } } }())";
			case ASKRecord(shortName, _, _, fields):
				var fArgs:Array<String> = [];
				for (f in fields) {
					var fi = seq[0];
					seq[0] = fi + 1;
					fArgs.push(f.name + ": ({ switch " + inst + ".readRecordField(_rcs" + id + ", \"" + f.name + "\") { case .success(let _fr" + fi + "): return " + swUnpack(inst, "_fr" + fi, f.kind, seq, errVar) + "; " + failCaseIdx(fi, swDefaultOf(f.kind)) + " } }())");
				}
				"({ let _rcs" + id + " = " + slotExpr + "; return " + shortName + "(" + fArgs.join(", ") + ") }())";
			case ASKEnum(shortName, _, _, ctors):
				var arms:Array<String> = [];
				for (c in ctors) {
					if (c.args.length == 0) {
						arms.push("case " + c.index + ": return ." + c.name);
					} else {
						var pArgs:Array<String> = [];
						for (ai in 0...c.args.length) {
							var fi = seq[0];
							seq[0] = fi + 1;
							pArgs.push("({ switch " + inst + ".readEnumPayload(_ens" + id + ", " + ai + ") { case .success(let _pr" + fi + "): return " + swUnpack(inst, "_pr" + fi, c.args[ai].kind, seq, errVar) + "; " + failCaseIdx(fi, swDefaultOf(c.args[ai].kind)) + " } }())");
						}
						arms.push("case " + c.index + ": return ." + c.name + "(" + pArgs.join(", ") + ")");
					}
				}
				"({ let _ens" + id + " = " + slotExpr + "; switch " + inst + ".readEnumTag(_ens" + id + ") { " + failCase(swDefaultOf(k)) + "; case .success(let _t" + id + "): switch _t" + id + " { " + arms.join("; ") + "; default: return " + swDefaultOf(k) + " } } }())";
			case ASKUnsupported(_): "()";
		};
	}

	public static function emitSwiftAdapterClasses(adapters:Array<SessionAdapterSpec>):Array<String> {
		var lines:Array<String> = [];
		for (spec in adapters) {
			lines.push("public final class " + spec.adapterName + ": " + spec.shortName + " {");
			lines.push("  private let __inst: VmPluginInstance");
			lines.push("  public init(_ inst: VmPluginInstance) { self.__inst = inst }");
			for (m in spec.methods) {
				var seq = [0];
				var rk = unwrapResult(m.retKind);
				var sigArgs:Array<String> = [];
				var packArgs:Array<String> = [];
				var pErrVar = rk.isResult ? "__packErr" : null;
				for (a in m.args) {
					sigArgs.push("_ " + a.name + ": " + swTypeOf(a.kind));
					packArgs.push(swPack("self.__inst", a.name, a.kind, seq, pErrVar));
				}
				var retSwTy = swTypeOf(m.retKind);
				lines.push("  public func " + m.name + "(" + sigArgs.join(", ") + ") -> " + retSwTy + " {");
				if (rk.isResult) {
					var packErrExpr = switch (rk.errKind) {
						case ASKVmError: "VmError(__pe)";
						case ASKString: "__pe";
						case _: swDefaultOf(rk.errKind);
					};
					var unpackErrExpr = switch (rk.errKind) {
						case ASKVmError: "VmError(__ue)";
						case ASKString: "__ue";
						case _: swDefaultOf(rk.errKind);
					};
					lines.push("    var __packErr: String? = nil");
					lines.push("    let __args: [VmSavedSlot] = [" + packArgs.join(", ") + "]");
					lines.push("    if let __pe = __packErr { return .err(" + packErrExpr + ") }");
					lines.push("    let __res = self.__inst.invokeByName(\"" + m.name + "\", __args)");
					var errFallback = switch (rk.errKind) {
						case ASKVmError: "VmError(\"\\(e.detailCode): \\(e.message)\")";
						case ASKString: "\"\\(e.detailCode): \\(e.message)\"";
						case _: swDefaultOf(rk.errKind);
					};
					lines.push("    switch __res {");
					lines.push("    case .failure(let e): return .err(" + errFallback + ")");
					lines.push("    case .success(let __r): let __s = self.__inst.slotAt(__r.slots, __r.slots.top - 1); var __unpackErr: String? = nil; let __v = " + swUnpack("self.__inst", "__s", m.retKind, seq, "__unpackErr") + "; self.__inst.releaseSlots(__r.slots); if let __ue = __unpackErr { return .err(" + unpackErrExpr + ") }; return __v");
					lines.push("    }");
				} else {
					lines.push("    let __res = self.__inst.invokeByName(\"" + m.name + "\", [" + packArgs.join(", ") + "])");
					lines.push("    switch __res {");
					lines.push("    case .failure: return " + swDefaultOf(m.retKind));
					lines.push("    case .success(let __r): let __s = self.__inst.slotAt(__r.slots, __r.slots.top - 1); let __v = " + swUnpack("self.__inst", "__s", m.retKind, seq) + "; self.__inst.releaseSlots(__r.slots); return __v");
					lines.push("    }");
				}
				lines.push("  }");
			}
			lines.push("}");
		}
		return lines;
	}

	public static function emitSwiftFactoryMethods(adapters:Array<SessionAdapterSpec>, useStdResult:Bool = false):Array<String> {
		var lines:Array<String> = [];
		var resTy = useStdResult ? "Result" : "BeepResult";
		var okC = useStdResult ? ".success" : ".ok";
		var errC = useStdResult ? ".failure" : ".err";
		for (spec in adapters) {
			lines.push("public extension BeepVm { func " + spec.factoryName + "(_ mod: CompiledModule, _ fuel: VmFuel) -> " + resTy + "<" + spec.shortName + ", VmError> { if fuel.limit <= 0 || fuel.limit > Int64(Int32.max) { return " + errC + "(VmError(\"INVALID_LIMIT: fuel limit must be > 0\")) }; let cfg = VmPlugin.defaultConfig(true, Int32(fuel.limit), 16); switch VmPlugin.loadFromBbc(mod.raw, cfg) { case .success(let __inst): return " + okC + "(" + spec.adapterName + "(__inst)); case .failure(let e): return " + errC + "(VmError(\"\\(e.detailCode): \\(e.message)\")) } } }");
		}
		return lines;
	}

	// =========================================================================
	// Dart adapter emitter
	// =========================================================================

	static function dtTypeOf(k:AdapterScalarKind):String {
		return switch (k) {
			case ASKBool: "bool";
			case ASKI32 | ASKI64: "int";
			case ASKF32 | ASKF64: "double";
			case ASKVoid: "void";
			case ASKString: "String";
			case ASKVmError: "VmError";
			case ASKOption(inner): "Option<" + dtTypeOf(inner) + ">";
			case ASKArray(inner): "List<" + dtTypeOf(inner) + ">";
			case ASKResult(inner, errK): "runtime.BoringResult<" + dtTypeOf(inner) + ", " + dtTypeOf(errK) + ">";
			case ASKRecord(shortName, _, _, _): shortName;
			case ASKEnum(shortName, _, _, _): shortName;
			case ASKUnsupported(_): "Object?";
		};
	}

	static function dtDefaultOf(k:AdapterScalarKind):String {
		return switch (k) {
			case ASKBool: "false";
			case ASKI32 | ASKI64: "0";
			case ASKF32 | ASKF64: "0.0";
			case ASKString: "''";
			case ASKVmError: "const VmError('')";
			case ASKOption(_): "const Option_None()";
			case ASKArray(_): "[]";
			case ASKResult(inner, errK): "runtime.BoringErr<" + dtTypeOf(inner) + ", " + dtTypeOf(errK) + ">(" + dtDefaultOf(errK) + ")";
			case ASKRecord(shortName, _, _, fields):
				var ps:Array<String> = [];
				for (f in fields) ps.push(f.name + ": " + dtDefaultOf(f.kind));
				shortName + "(" + ps.join(", ") + ")";
			case ASKEnum(shortName, _, _, ctors):
				if (ctors.length == 0) "null"
				else {
					var c = ctors[0];
					if (c.args.length == 0) shortName + "." + c.name
					else {
						var ps:Array<String> = [];
						for (ca in c.args) ps.push(dtDefaultOf(ca.kind));
						shortName + "_" + c.name + "(" + ps.join(", ") + ")";
					}
				}
			case _: "null";
		};
	}

	static function dtPack(inst:String, expr:String, k:AdapterScalarKind, seq:Array<Int>, ?errVar:Null<String>):String {
		var id = seq[0];
		seq[0] = id + 1;
		inline function errExpr(rVar:String, ty:String, fb:String):String {
			return errVar == null
				? "return " + rVar + " is runtime.BoringOk<" + ty + ", VmPluginError> ? " + rVar + ".value : " + fb + ";"
				: "if (" + rVar + " is runtime.BoringOk<" + ty + ", VmPluginError>) return " + rVar + ".value; if (" + rVar + " is runtime.BoringErr<" + ty + ", VmPluginError>) { " + errVar + " ??= '${" + rVar + ".error.detailCode}: ${" + rVar + ".error.message}'; } return " + fb + ";";
		}
		return switch (k) {
			case ASKBool: "VmSavedSlot(tag: 1, lo: (" + expr + ") ? 1 : 0, hi: 0, f64: 0.0)";
			case ASKI32: "VmSavedSlot(tag: 2, lo: " + expr + ", hi: 0, f64: 0.0)";
			case ASKI64: "VmSavedSlot(tag: 3, lo: (" + expr + ") & 0xFFFFFFFF, hi: ((" + expr + ") >> 32) & 0xFFFFFFFF, f64: 0.0)";
			case ASKF32: "VmSavedSlot(tag: 5, lo: (ByteData(4)..setFloat32(0, " + expr + ", Endian.little)).getInt32(0, Endian.little), hi: 0, f64: " + expr + ")";
			case ASKF64: "VmSavedSlot(tag: 6, lo: 0, hi: 0, f64: " + expr + ")";
			case ASKVoid: "VmSavedSlot(tag: 0, lo: 0, hi: 0, f64: 0.0)";
			case ASKString: "(() { final _r" + id + " = " + inst + ".allocStringSlot(" + expr + "); " + errExpr("_r" + id, "VmSavedSlot", "VmSavedSlot(tag: 0, lo: 0, hi: 0, f64: 0.0)") + " })()";
			case ASKVmError: "(() { final _r" + id + " = " + inst + ".allocStringSlot((" + expr + ").message); " + errExpr("_r" + id, "VmSavedSlot", "VmSavedSlot(tag: 0, lo: 0, hi: 0, f64: 0.0)") + " })()";
			case ASKOption(inner):
				"(() { final _o" + id + " = " + expr + "; if (_o" + id + " is Option_Some<" + dtTypeOf(inner) + ">) { final _s" + id + " = " + inst + ".allocOptionSomeSlot(" + dtPack(inst, "_o" + id + ".v", inner, seq, errVar) + "); " + errExpr("_s" + id, "VmSavedSlot", inst + ".allocOptionNoneSlot()") + " } return " + inst + ".allocOptionNoneSlot(); })()";
			case ASKArray(inner):
				"(() { final _el" + id + " = <VmSavedSlot>[for (final _e" + id + " in " + expr + ") " + dtPack(inst, "_e" + id, inner, seq, errVar) + "]; final _r" + id + " = " + inst + ".allocArraySlot(_el" + id + ", 0); " + errExpr("_r" + id, "VmSavedSlot", "VmSavedSlot(tag: 0, lo: 0, hi: 0, f64: 0.0)") + " })()";
			case ASKResult(inner, errK):
				"(() { final _rs" + id + " = " + expr + "; final _r" + id + " = switch (_rs" + id + ") { runtime.BoringOk(:final value) => " + inst + ".allocResultSlot(false, " + dtPack(inst, "value", inner, seq, errVar) + "), runtime.BoringErr(:final error) => " + inst + ".allocResultSlot(true, " + dtPack(inst, "error", errK, seq, errVar) + ") }; " + errExpr("_r" + id, "VmSavedSlot", "VmSavedSlot(tag: 0, lo: 0, hi: 0, f64: 0.0)") + " })()";
			case ASKRecord(_, _, _, fields):
				var fNames:Array<String> = [];
				var fVals:Array<String> = [];
				for (f in fields) {
					fNames.push("'" + f.name + "'");
					fVals.push(dtPack(inst, "_rc" + id + "." + f.name, f.kind, seq, errVar));
				}
				"(() { final _rc" + id + " = " + expr + "; final _r" + id + " = " + inst + ".allocRecordSlot(<String>[" + fNames.join(", ") + "], <VmSavedSlot>[" + fVals.join(", ") + "]); " + errExpr("_r" + id, "VmSavedSlot", "VmSavedSlot(tag: 0, lo: 0, hi: 0, f64: 0.0)") + " })()";
			case ASKEnum(shortName, _, _, ctors):
				var arms:Array<String> = [];
				for (c in ctors) {
					var pArgs:Array<String> = [];
					for (ai in 0...c.args.length) {
						var aName = c.args[ai].name != "" ? c.args[ai].name : ("p" + ai);
						pArgs.push(dtPack(inst, "_en" + id + "." + aName, c.args[ai].kind, seq, errVar));
					}
					if (c.args.length == 0) {
						arms.push("if (_en" + id + " == " + shortName + "." + c.name + ") { final _r" + id + " = " + inst + ".allocEnumSlot(" + c.index + ", <VmSavedSlot>[]); " + errExpr("_r" + id, "VmSavedSlot", "VmSavedSlot(tag: 0, lo: 0, hi: 0, f64: 0.0)") + " }");
					} else {
						arms.push("if (_en" + id + " is " + shortName + "_" + c.name + ") { final _r" + id + " = " + inst + ".allocEnumSlot(" + c.index + ", <VmSavedSlot>[" + pArgs.join(", ") + "]); " + errExpr("_r" + id, "VmSavedSlot", "VmSavedSlot(tag: 0, lo: 0, hi: 0, f64: 0.0)") + " }");
					}
				}
				"(() { final _en" + id + " = " + expr + "; " + arms.join(" ") + " return VmSavedSlot(tag: 0, lo: 0, hi: 0, f64: 0.0); })()";
			case ASKUnsupported(_): "VmSavedSlot(tag: 0, lo: 0, hi: 0, f64: 0.0)";
		};
	}

	static function dtUnpack(inst:String, slotExpr:String, k:AdapterScalarKind, seq:Array<Int>, ?errVar:Null<String>):String {
		var id = seq[0];
		seq[0] = id + 1;
		inline function recErr(rVar:String, ty:String):String {
			return errVar == null ? "" : " if (" + rVar + " is runtime.BoringErr<" + ty + ", VmPluginError>) { " + errVar + " ??= '${" + rVar + ".error.detailCode}: ${" + rVar + ".error.message}'; }";
		}
		return switch (k) {
			case ASKBool: "((" + slotExpr + ").lo != 0)";
			case ASKI32: "((" + slotExpr + ").lo.toSigned(32))";
			case ASKI64: "((((" + slotExpr + ").hi & 0xFFFFFFFF) << 32) | ((" + slotExpr + ").lo & 0xFFFFFFFF))";
			case ASKF32: "(ByteData(4)..setInt32(0, (" + slotExpr + ").lo, Endian.little)).getFloat32(0, Endian.little)";
			case ASKF64: "((" + slotExpr + ").f64)";
			case ASKVoid: "null";
			case ASKString: "(() { final _r" + id + " = " + inst + ".readStringSlot(" + slotExpr + "); if (_r" + id + " is runtime.BoringOk<String, VmPluginError>) return _r" + id + ".value;" + recErr("_r" + id, "String") + " return ''; })()";
			case ASKVmError: "(() { final _r" + id + " = " + inst + ".readStringSlot(" + slotExpr + "); if (_r" + id + " is runtime.BoringOk<String, VmPluginError>) return VmError(_r" + id + ".value);" + recErr("_r" + id, "String") + " return const VmError(''); })()";
			case ASKOption(inner):
				"(() { final _os" + id + " = " + slotExpr + "; if (" + inst + ".isOptionNoneSlot(_os" + id + ")) return const Option_None(); final _p" + id + " = " + inst + ".readOptionSomeSlot(_os" + id + "); if (_p" + id + " is runtime.BoringOk<VmSavedSlot, VmPluginError>) return Option_Some<" + dtTypeOf(inner) + ">(" + dtUnpack(inst, "_p" + id + ".value", inner, seq, errVar) + ");" + recErr("_p" + id, "VmSavedSlot") + " return const Option_None(); })()";
			case ASKArray(inner):
				"(() { final _as" + id + " = " + slotExpr + "; final _lr" + id + " = " + inst + ".readArrayLen(_as" + id + "); if (_lr" + id + " is! runtime.BoringOk<int, VmPluginError>) {" + recErr("_lr" + id, "int") + " return <" + dtTypeOf(inner) + ">[]; } final _out" + id + " = <" + dtTypeOf(inner) + ">[]; for (var _k" + id + " = 0; _k" + id + " < _lr" + id + ".value; _k" + id + "++) { final _er" + id + " = " + inst + ".readArrayElem(_as" + id + ", _k" + id + "); if (_er" + id + " is runtime.BoringOk<VmSavedSlot, VmPluginError>) _out" + id + ".add(" + dtUnpack(inst, "_er" + id + ".value", inner, seq, errVar) + "); else {" + recErr("_er" + id, "VmSavedSlot") + " } } return _out" + id + "; })()";
			case ASKResult(inner, errK):
				"(() { final _rss" + id + " = " + slotExpr + "; final _ie" + id + " = " + inst + ".isResultErrSlot(_rss" + id + "); if (_ie" + id + " is! runtime.BoringOk<bool, VmPluginError>) {" + recErr("_ie" + id, "bool") + " return " + dtDefaultOf(k) + "; } final _pr" + id + " = " + inst + ".readResultPayload(_rss" + id + "); if (_pr" + id + " is! runtime.BoringOk<VmSavedSlot, VmPluginError>) {" + recErr("_pr" + id, "VmSavedSlot") + " return " + dtDefaultOf(k) + "; } return _ie" + id + ".value ? runtime.BoringErr<" + dtTypeOf(inner) + ", " + dtTypeOf(errK) + ">(" + dtUnpack(inst, "_pr" + id + ".value", errK, seq, errVar) + ") : runtime.BoringOk<" + dtTypeOf(inner) + ", " + dtTypeOf(errK) + ">(" + dtUnpack(inst, "_pr" + id + ".value", inner, seq, errVar) + "); })()";
			case ASKRecord(shortName, _, _, fields):
				var fArgs:Array<String> = [];
				for (f in fields) {
					var fi = seq[0];
					seq[0] = fi + 1;
					fArgs.push(f.name + ": (() { final _fr" + fi + " = " + inst + ".readRecordField(_rcs" + id + ", '" + f.name + "'); if (_fr" + fi + " is runtime.BoringOk<VmSavedSlot, VmPluginError>) return " + dtUnpack(inst, "_fr" + fi + ".value", f.kind, seq, errVar) + ";" + recErr("_fr" + fi, "VmSavedSlot") + " return " + dtDefaultOf(f.kind) + "; })()");
				}
				"(() { final _rcs" + id + " = " + slotExpr + "; return " + shortName + "(" + fArgs.join(", ") + "); })()";
			case ASKEnum(shortName, _, _, ctors):
				var arms:Array<String> = [];
				for (c in ctors) {
					if (c.args.length == 0) {
						arms.push(c.index + " => " + shortName + "." + c.name);
					} else {
						var pArgs:Array<String> = [];
						for (ai in 0...c.args.length) {
							var fi = seq[0];
							seq[0] = fi + 1;
							pArgs.push("(() { final _pr" + fi + " = " + inst + ".readEnumPayload(_ens" + id + ", " + ai + "); if (_pr" + fi + " is runtime.BoringOk<VmSavedSlot, VmPluginError>) return " + dtUnpack(inst, "_pr" + fi + ".value", c.args[ai].kind, seq, errVar) + ";" + recErr("_pr" + fi, "VmSavedSlot") + " return " + dtDefaultOf(c.args[ai].kind) + "; })()");
						}
						arms.push(c.index + " => " + shortName + "_" + c.name + "(" + pArgs.join(", ") + ")");
					}
				}
				"(() { final _ens" + id + " = " + slotExpr + "; final _t" + id + " = " + inst + ".readEnumTag(_ens" + id + "); if (_t" + id + " is runtime.BoringOk<int, VmPluginError>) { return switch (_t" + id + ".value) { " + arms.join(", ") + ", _ => " + dtDefaultOf(k) + " }; }" + recErr("_t" + id, "int") + " return " + dtDefaultOf(k) + "; })()";
			case ASKUnsupported(_): "null";
		};
	}

	public static function emitDartAdapterClasses(adapters:Array<SessionAdapterSpec>):Array<String> {
		var lines:Array<String> = [];
		for (spec in adapters) {
			lines.push("class " + spec.adapterName + " implements " + spec.shortName + " {");
			lines.push("  final VmPluginInstance _inst;");
			lines.push("  " + spec.adapterName + "(this._inst);");
			for (m in spec.methods) {
				var seq = [0];
				var rk = unwrapResult(m.retKind);
				var sigArgs:Array<String> = [];
				var packArgs:Array<String> = [];
				var pErrVar = rk.isResult ? "__packErr" : null;
				for (a in m.args) {
					sigArgs.push(dtTypeOf(a.kind) + " " + a.name);
					packArgs.push(dtPack("_inst", a.name, a.kind, seq, pErrVar));
				}
				var retDTy = dtTypeOf(m.retKind);
				lines.push("  @override");
				lines.push("  " + retDTy + " " + m.name + "(" + sigArgs.join(", ") + ") {");
				if (rk.isResult) {
					var packErrExpr = switch (rk.errKind) {
						case ASKVmError: "VmError(__pe)";
						case ASKString: "__pe";
						case _: dtDefaultOf(rk.errKind);
					};
					var unpackErrExpr = switch (rk.errKind) {
						case ASKVmError: "VmError(__ue)";
						case ASKString: "__ue";
						case _: dtDefaultOf(rk.errKind);
					};
					lines.push("    String? __packErr;");
					lines.push("    final __args = <VmSavedSlot>[" + packArgs.join(", ") + "];");
					lines.push("    final __pe = __packErr;");
					lines.push("    if (__pe != null) return runtime.BoringErr<" + dtTypeOf(rk.inner) + ", " + dtTypeOf(rk.errKind) + ">(" + packErrExpr + ");");
					lines.push("    final __res = _inst.invokeByName('" + m.name + "', __args);");
					var errFallback = switch (rk.errKind) {
						case ASKVmError: "VmError('${error.detailCode}: ${error.message}')";
						case ASKString: "'${error.detailCode}: ${error.message}'";
						case _: dtDefaultOf(rk.errKind);
					};
					lines.push("    return switch (__res) {");
					lines.push("      runtime.BoringErr(:final error) => runtime.BoringErr<" + dtTypeOf(rk.inner) + ", " + dtTypeOf(rk.errKind) + ">(" + errFallback + "),");
					lines.push("      runtime.BoringOk(:final value) => (() { final __r = value; final __s = _inst.slotAt(__r.slots, __r.slots.top - 1); String? __unpackErr; final __v = " + dtUnpack("_inst", "__s", m.retKind, seq, "__unpackErr") + "; _inst.releaseSlots(__r.slots); final __ue = __unpackErr; if (__ue != null) return runtime.BoringErr<" + dtTypeOf(rk.inner) + ", " + dtTypeOf(rk.errKind) + ">(" + unpackErrExpr + "); return __v; })(),");
					lines.push("    };");
				} else {
					lines.push("    final __res = _inst.invokeByName('" + m.name + "', <VmSavedSlot>[" + packArgs.join(", ") + "]);");
					lines.push("    return switch (__res) {");
					lines.push("      runtime.BoringErr() => " + dtDefaultOf(m.retKind) + ",");
					lines.push("      runtime.BoringOk(:final value) => (() { final __r = value; final __s = _inst.slotAt(__r.slots, __r.slots.top - 1); final __v = " + dtUnpack("_inst", "__s", m.retKind, seq) + "; _inst.releaseSlots(__r.slots); return __v; })(),");
					lines.push("    };");
				}
				lines.push("  }");
			}
			lines.push("}");
		}
		return lines;
	}

	public static function emitDartFactoryMethods(adapters:Array<SessionAdapterSpec>):Array<String> {
		var lines:Array<String> = [];
		for (spec in adapters) {
			lines.push("extension BeepVmSession_" + sanitizeIdent(spec.shortName) + " on BeepVm { runtime.BoringResult<" + spec.shortName + ", VmError> " + spec.factoryName + "(CompiledModule mod, VmFuel fuel) { if (fuel.limit <= 0 || fuel.limit > 0x7FFFFFFF) return runtime.BoringErr<" + spec.shortName + ", VmError>(const VmError('INVALID_LIMIT: fuel limit must be > 0')); final cfg = VmPlugin.defaultConfig(true, fuel.limit, 16); final r = VmPlugin.loadFromBbc(Uint8List.fromList(mod.raw), cfg); return switch (r) { runtime.BoringOk(:final value) => runtime.BoringOk<" + spec.shortName + ", VmError>(" + spec.adapterName + "(value)), runtime.BoringErr(:final error) => runtime.BoringErr<" + spec.shortName + ", VmError>(VmError('${error.detailCode}: ${error.message}')) }; } }");
		}
		return lines;
	}

	// =========================================================================
	// Adapter collection
	// =========================================================================

	static function collectFromExpr(e:Null<IrExpr>, program:IrProgram, seen:Array<String>, out:Array<SessionAdapterSpec>):Void {
		if (e == null) {
			return;
		}
		if (isInstantiateSessionCall(e)) {
			var spec = resolveCallAdapter(e, program);
			if (spec != null && seen.indexOf(spec.fullName) < 0) {
				seen.push(spec.fullName);
				out.push(spec);
			}
		}
		switch (e.kind) {
			case ECall(callee, args):
				collectFromExpr(callee, program, seen, out);
				for (a in args) collectFromExpr(a, program, seen, out);
			case EField(target, _, _):
				collectFromExpr(target, program, seen, out);
			case EArray(target, index):
				collectFromExpr(target, program, seen, out);
				collectFromExpr(index, program, seen, out);
			case EBinOp(_, lhs, rhs):
				collectFromExpr(lhs, program, seen, out);
				collectFromExpr(rhs, program, seen, out);
			case EUnOp(_, _, operand) | EMeta(_, operand) | EEnumIndex(operand) | EThrow(operand):
				collectFromExpr(operand, program, seen, out);
			case EEnumParameter(inner, _, _, _):
				collectFromExpr(inner, program, seen, out);
			case ECast(inner, _, _):
				collectFromExpr(inner, program, seen, out);
			case ENew(_, _, args) | EArrayDecl(args):
				for (a in args) collectFromExpr(a, program, seen, out);
			case EObjectDecl(_, fields):
				for (f in fields) collectFromExpr(f.expr, program, seen, out);
			case EFunction(func):
				collectFromExpr(func.body, program, seen, out);
			case EVar(_, init):
				collectFromExpr(init, program, seen, out);
			case EBlock(stmts):
				for (s in stmts) collectFromExpr(s, program, seen, out);
			case EIf(cond, thenBranch, elseBranch):
				collectFromExpr(cond, program, seen, out);
				collectFromExpr(thenBranch, program, seen, out);
				collectFromExpr(elseBranch, program, seen, out);
			case ERangeFor(_, startExpr, endExpr, body):
				collectFromExpr(startExpr, program, seen, out);
				collectFromExpr(endExpr, program, seen, out);
				collectFromExpr(body, program, seen, out);
			case EWhile(cond, body, _):
				collectFromExpr(cond, program, seen, out);
				collectFromExpr(body, program, seen, out);
			case ESwitch(subject, cases, defaultBody, _):
				collectFromExpr(subject, program, seen, out);
				for (c in cases) {
					for (v in c.values) collectFromExpr(v, program, seen, out);
					collectFromExpr(c.body, program, seen, out);
				}
				collectFromExpr(defaultBody, program, seen, out);
			case ETry(body, catches):
				collectFromExpr(body, program, seen, out);
				for (c in catches) collectFromExpr(c.body, program, seen, out);
			case EReturn(val):
				collectFromExpr(val, program, seen, out);
			case _:
		}
	}

	static function collectFromField(f:Null<IrField>, program:IrProgram, seen:Array<String>, out:Array<SessionAdapterSpec>):Void {
		if (f == null) {
			return;
		}
		collectFromExpr(f.init, program, seen, out);
		switch (f.kind) {
			case IFKMethod(func):
				collectFromExpr(func.body, program, seen, out);
			case _:
		}
	}

	public static function collectAdapters(program:Null<IrProgram>):Array<SessionAdapterSpec> {
		var out:Array<SessionAdapterSpec> = [];
		if (program == null || program.modules == null) {
			return out;
		}
		var seen:Array<String> = [];
		for (mod in program.modules) {
			if (mod == null || mod.decls == null) {
				continue;
			}
			for (d in mod.decls) {
				switch (d) {
					case IDClass(decl) | IDInterface(decl):
						collectFromField(decl.ctor, program, seen, out);
						for (f in decl.fields) collectFromField(f, program, seen, out);
						for (f in decl.statics) collectFromField(f, program, seen, out);
					case _:
				}
			}
		}
		return out;
	}
}
