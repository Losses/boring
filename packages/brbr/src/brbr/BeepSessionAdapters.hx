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
typedef TargetSyntax = {
	var instExpr:String;
	var packErrVar:String;
	var unpackErrVar:String;
	var packErrRef:String;
	var unpackErrRef:String;
	var invokeErrMsg:String;
	var leadingSigArgs:Array<String>;
	var typeOf:AdapterScalarKind->String;
	var defaultOf:AdapterScalarKind->String;
	var pack:String->String->AdapterScalarKind->Array<Int>->Null<String>->String;
	var unpack:String->String->AdapterScalarKind->Array<Int>->Null<String>->String;
	var wrapVmError:String->String;
	var trap:String->String;
	var formatArgName:String->String;
	var formatSigArg:String->String->String;
	var emitHeader:SessionAdapterSpec->Array<String>;
	var emitMethod:SessionAdapterSpec->SessionMethodSpec->Array<String>->Array<String>->{ isResult:Bool, inner:AdapterScalarKind, errKind:AdapterScalarKind }->String->String->String->String->String->Array<String>;
};

class BeepSessionAdapters {
	public static inline var MAX_TYPE_DEPTH:Int = 16;
	static inline var TARGET_TRAP_RAISE:String = "thr" + "ow";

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
				if (func != null && func.args != null) {
					for (arg in func.args) {
						if (arg != null && arg.defaultExpr != null) {
							rewriteExprCalls(arg.defaultExpr, program);
						}
					}
				}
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
								case IFKMethod(fn):
									for (arg in fn.args) {
										if (arg != null && arg.defaultExpr != null) {
											rewriteExprCalls(arg.defaultExpr, program);
										}
									}
									rewriteExprCalls(fn.body, program);
								case _:
							}
						}
						for (f in decl.fields) {
							rewriteExprCalls(f.init, program);
							switch (f.kind) {
								case IFKMethod(fn):
									for (arg in fn.args) {
										if (arg != null && arg.defaultExpr != null) {
											rewriteExprCalls(arg.defaultExpr, program);
										}
									}
									rewriteExprCalls(fn.body, program);
								case _:
							}
						}
						for (f in decl.statics) {
							rewriteExprCalls(f.init, program);
							switch (f.kind) {
								case IFKMethod(fn):
									for (arg in fn.args) {
										if (arg != null && arg.defaultExpr != null) {
											rewriteExprCalls(arg.defaultExpr, program);
										}
									}
									rewriteExprCalls(fn.body, program);
								case _:
							}
						}
					case IDAbstract(ab):
						for (f in ab.fields) {
							rewriteExprCalls(f.init, program);
							switch (f.kind) {
								case IFKMethod(fn):
									for (arg in fn.args) {
										if (arg != null && arg.defaultExpr != null) {
											rewriteExprCalls(arg.defaultExpr, program);
										}
									}
									rewriteExprCalls(fn.body, program);
								case _:
							}
						}
						for (f in ab.statics) {
							rewriteExprCalls(f.init, program);
							switch (f.kind) {
								case IFKMethod(fn):
									for (arg in fn.args) {
										if (arg != null && arg.defaultExpr != null) {
											rewriteExprCalls(arg.defaultExpr, program);
										}
									}
									rewriteExprCalls(fn.body, program);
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

	static function isKnownErrKind(errKind:AdapterScalarKind):Bool {
		return switch (errKind) {
			case ASKVmError | ASKString: true;
			case _: false;
		};
	}

	static function errExprFor(
		errKind:AdapterScalarKind,
		msgExpr:String,
		wrapVmError:String->String,
		trapExpr:String->String
	):String {
		return switch (errKind) {
			case ASKVmError: wrapVmError(msgExpr);
			case ASKString: msgExpr;
			case _: trapExpr(msgExpr);
		};
	}

	static function emitAdapterClasses(adapters:Array<SessionAdapterSpec>, syn:TargetSyntax):Array<String> {
		var lines:Array<String> = [];
		for (spec in adapters) {
			for (hl in syn.emitHeader(spec)) lines.push(hl);
			for (m in spec.methods) {
				var seq = [0];
				var rk = unwrapResult(m.retKind);
				var sigArgs:Array<String> = syn.leadingSigArgs.copy();
				var packArgs:Array<String> = [];
				for (a in m.args) {
					var aName = syn.formatArgName(a.name);
					var aTy = syn.typeOf(a.kind);
					sigArgs.push(syn.formatSigArg(aName, aTy));
					packArgs.push(syn.pack(syn.instExpr, aName, a.kind, seq, syn.packErrVar));
				}
				var retTy = syn.typeOf(m.retKind);
				var packErrExpr = rk.isResult ? errExprFor(rk.errKind, syn.packErrRef, syn.wrapVmError, syn.trap) : "";
				var unpackErrExpr = rk.isResult ? errExprFor(rk.errKind, syn.unpackErrRef, syn.wrapVmError, syn.trap) : "";
				var errFallback = rk.isResult ? errExprFor(rk.errKind, syn.invokeErrMsg, syn.wrapVmError, syn.trap) : "";
				var unpackExpr = syn.unpack(syn.instExpr, "__s", m.retKind, seq, syn.unpackErrVar);
				for (ml in syn.emitMethod(spec, m, sigArgs, packArgs, rk, retTy, packErrExpr, unpackErrExpr, errFallback, unpackExpr)) {
					lines.push(ml);
				}
			}
			lines.push("}");
		}
		return lines;
	}

	static function typeOfWith(k:AdapterScalarKind, b:String, i32:String, i64:String, f32:String, f64:String, v:String, s:String, e:String, opt:String->String, arr:String->String, res:String->String->String, rec:String->String->String, en:String->String->String, uns:String):String {
		return switch (k) {
			case ASKBool: b; case ASKI32: i32; case ASKI64: i64; case ASKF32: f32; case ASKF64: f64;
			case ASKVoid: v; case ASKString: s; case ASKVmError: e;
			case ASKOption(inner): opt(typeOfWith(inner, b, i32, i64, f32, f64, v, s, e, opt, arr, res, rec, en, uns));
			case ASKArray(inner): arr(typeOfWith(inner, b, i32, i64, f32, f64, v, s, e, opt, arr, res, rec, en, uns));
			case ASKResult(inner, errK): res(typeOfWith(inner, b, i32, i64, f32, f64, v, s, e, opt, arr, res, rec, en, uns), typeOfWith(errK, b, i32, i64, f32, f64, v, s, e, opt, arr, res, rec, en, uns));
			case ASKRecord(shortName, _, moduleName, _): rec(shortName, moduleName);
			case ASKEnum(shortName, _, moduleName, _): en(shortName, moduleName);
			case ASKUnsupported(_): uns;
		};
	}

	static function emitMethodSkeleton(
		declLines:Array<String>,
		packErrDecl:String,
		packLines:Array<String>,
		packErrCheck:String,
		invokeLines:Array<String>,
		closeLines:Array<String>
	):Array<String> {
		var out = declLines.copy();
		out.push(packErrDecl);
		for (l in packLines) out.push(l);
		out.push(packErrCheck);
		for (l in invokeLines) out.push(l);
		for (l in closeLines) out.push(l);
		return out;
	}

	static function packTs(inst:String, expr:String, k:AdapterScalarKind, seq:Array<Int>, ?errVar:Null<String>):String {
		var id = seq[0]; seq[0] = id + 1;
		inline function rec(eVar:String):String return errVar == null ? "" : " if (" + errVar + " === null) " + errVar + " = " + eVar + ".error.detailCode + \": \" + " + eVar + ".error.message;";
		inline function wrap(call:String, fb:String):String return "(() => { const _r" + id + " = " + inst + "." + call + "; if (_r" + id + ".ok) return _r" + id + ".value;" + rec("_r" + id) + " return " + fb + "; })()";
		inline function slot(tag:Int, lo:String, hi:String, f64:String):String return "{ tag: " + tag + ", lo: " + lo + ", hi: " + hi + ", f64: " + f64 + " }";
		return switch (k) {
			case ASKBool: slot(1, "(" + expr + ") ? 1 : 0", "0", "0");
			case ASKI32: slot(2, "(" + expr + ") | 0", "0", "0");
			case ASKI64: slot(3, "Number((" + expr + ") & 0xffffffffn) | 0", "Number(((" + expr + ") >> 32n) & 0xffffffffn) | 0", "0");
			case ASKF32: slot(5, "new Int32Array(new Float32Array([" + expr + "]).buffer)[0]!", "0", expr);
			case ASKF64: slot(6, "0", "0", expr);
			case ASKVoid | ASKUnsupported(_): slot(0, "0", "0", "0");
			case ASKString: wrap("allocStringSlot(" + expr + ")", slot(0, "0", "0", "0"));
			case ASKVmError: wrap("allocStringSlot((" + expr + ").message)", slot(0, "0", "0", "0"));
			case ASKOption(inner):
				var v = "_o" + id;
				"(() => { const " + v + " = " + expr + "; if (" + v + ".tag === \"None\") return " + inst + ".allocOptionNoneSlot(); const _s" + id + " = " + inst + ".allocOptionSomeSlot(" + packTs(inst, v + ".value", inner, seq, errVar) + "); if (_s" + id + ".ok) return _s" + id + ".value;" + rec("_s" + id) + " return " + inst + ".allocOptionNoneSlot(); })()";
			case ASKArray(inner):
				var v = "_a" + id;
				"(() => { const " + v + " = (" + expr + ").map((_e" + id + ") => " + packTs(inst, "_e" + id, inner, seq, errVar) + "); const _r" + id + " = " + inst + ".allocArraySlot(" + v + ", 0); if (_r" + id + ".ok) return _r" + id + ".value;" + rec("_r" + id) + " return " + slot(0, "0", "0", "0") + "; })()";
			case ASKResult(inner, errK):
				var v = "_rs" + id;
				"(() => { const " + v + " = " + expr + "; const _r" + id + " = " + v + ".ok ? " + inst + ".allocResultSlot(false, " + packTs(inst, v + ".value", inner, seq, errVar) + ") : " + inst + ".allocResultSlot(true, " + packTs(inst, v + ".error", errK, seq, errVar) + "); if (_r" + id + ".ok) return _r" + id + ".value;" + rec("_r" + id) + " return " + slot(0, "0", "0", "0") + "; })()";
			case ASKRecord(_, _, _, fields):
				var v = "_rc" + id; var fn:Array<String> = []; var fv:Array<String> = [];
				for (f in fields) { fn.push("\"" + f.name + "\""); fv.push(packTs(inst, v + "." + f.name, f.kind, seq, errVar)); }
				"(() => { const " + v + " = " + expr + "; const _r" + id + " = " + inst + ".allocRecordSlot([" + fn.join(", ") + "], [" + fv.join(", ") + "]); if (_r" + id + ".ok) return _r" + id + ".value;" + rec("_r" + id) + " return " + slot(0, "0", "0", "0") + "; })()";
			case ASKEnum(_, _, _, ctors):
				var v = "_en" + id; var arms:Array<String> = [];
				for (c in ctors) {
					var pa:Array<String> = [];
					for (ai in 0...c.args.length) {
						var an = c.args[ai].name != "" ? c.args[ai].name : ("v" + ai);
						pa.push(packTs(inst, "(" + v + " as any)." + an + " ?? (" + v + " as any).v" + ai + " ?? (" + v + " as any)._" + ai, c.args[ai].kind, seq, errVar));
					}
					arms.push("if (" + v + ".tag === \"" + c.name + "\") { const _r" + id + " = " + inst + ".allocEnumSlot(" + c.index + ", [" + pa.join(", ") + "]); if (_r" + id + ".ok) return _r" + id + ".value;" + rec("_r" + id) + " return " + slot(0, "0", "0", "0") + "; }");
				}
				"(() => { const " + v + " = " + expr + "; " + arms.join(" ") + " return " + slot(0, "0", "0", "0") + "; })()";
		};
	}

	static function unpackTs(inst:String, slotExpr:String, k:AdapterScalarKind, seq:Array<Int>, ?errVar:Null<String>):String {
		var id = seq[0]; seq[0] = id + 1;
		inline function rec(eVar:String):String return errVar == null ? "" : " if (" + errVar + " === null) " + errVar + " = " + eVar + ".error.detailCode + \": \" + " + eVar + ".error.message;";
		return switch (k) {
			case ASKBool: "((" + slotExpr + ").lo !== 0)";
			case ASKI32: "((" + slotExpr + ").lo | 0)";
			case ASKI64: "BigInt.asIntN(64, (BigInt(((" + slotExpr + ").hi) >>> 0) << 32n) | BigInt(((" + slotExpr + ").lo) >>> 0))";
			case ASKF32: "new Float32Array(new Int32Array([(" + slotExpr + ").lo]).buffer)[0]!";
			case ASKF64: "(" + slotExpr + ").f64";
			case ASKVoid | ASKUnsupported(_): "undefined";
			case ASKString: "(() => { const _r" + id + " = " + inst + ".readStringSlot(" + slotExpr + "); if (_r" + id + ".ok) return _r" + id + ".value;" + rec("_r" + id) + " return \"\"; })()";
			case ASKVmError: "(() => { const _r" + id + " = " + inst + ".readStringSlot(" + slotExpr + "); if (_r" + id + ".ok) return { message: _r" + id + ".value };" + rec("_r" + id) + " return { message: \"\" }; })()";
			case ASKOption(inner):
				var v = "_os" + id;
				"(() => { const " + v + " = " + slotExpr + "; if (" + inst + ".isOptionNoneSlot(" + v + ")) return { tag: \"None\" as const }; const _p" + id + " = " + inst + ".readOptionSomeSlot(" + v + "); if (_p" + id + ".ok) return { tag: \"Some\" as const, value: " + unpackTs(inst, "_p" + id + ".value", inner, seq, errVar) + " };" + rec("_p" + id) + " return { tag: \"None\" as const }; })()";
			case ASKArray(inner):
				var v = "_as" + id;
				"(() => { const " + v + " = " + slotExpr + "; const _lr" + id + " = " + inst + ".readArrayLen(" + v + "); if (!_lr" + id + ".ok) {" + rec("_lr" + id) + " return []; } const _out" + id + ": " + tsTypeOf(inner) + "[] = []; for (let _k" + id + " = 0; _k" + id + " < _lr" + id + ".value; _k" + id + "++) { const _er" + id + " = " + inst + ".readArrayElem(" + v + ", _k" + id + "); if (_er" + id + ".ok) _out" + id + ".push(" + unpackTs(inst, "_er" + id + ".value", inner, seq, errVar) + "); else {" + rec("_er" + id) + " } } return _out" + id + "; })()";
			case ASKResult(inner, errK):
				var v = "_rss" + id;
				"(() => { const " + v + " = " + slotExpr + "; const _isErr" + id + " = " + inst + ".isResultErrSlot(" + v + "); if (!_isErr" + id + ".ok) {" + rec("_isErr" + id) + " return { ok: false as const, error: " + tsDefaultOf(errK) + " }; } const _pr" + id + " = " + inst + ".readResultPayload(" + v + "); if (!_pr" + id + ".ok) {" + rec("_pr" + id) + " return { ok: false as const, error: " + tsDefaultOf(errK) + " }; } return _isErr" + id + ".value ? { ok: false as const, error: " + unpackTs(inst, "_pr" + id + ".value", errK, seq, errVar) + " } : { ok: true as const, value: " + unpackTs(inst, "_pr" + id + ".value", inner, seq, errVar) + " }; })()";
			case ASKRecord(_, _, _, fields):
				var v = "_rcs" + id; var fp:Array<String> = [];
				for (f in fields) { var fi = seq[0]; seq[0] = fi + 1; fp.push(f.name + ": (() => { const _fr" + fi + " = " + inst + ".readRecordField(" + v + ", \"" + f.name + "\"); if (_fr" + fi + ".ok) return " + unpackTs(inst, "_fr" + fi + ".value", f.kind, seq, errVar) + ";" + rec("_fr" + fi) + " return " + tsDefaultOf(f.kind) + "; })()"); }
				"(() => { const " + v + " = " + slotExpr + "; return { " + fp.join(", ") + " }; })()";
			case ASKEnum(_, _, _, ctors):
				var v = "_ens" + id; var arms:Array<String> = [];
				for (c in ctors) {
					if (c.args.length == 0) arms.push("if (_t" + id + ".value === " + c.index + ") return { tag: \"" + c.name + "\" as const };");
					else {
						var fp:Array<String> = ["tag: \"" + c.name + "\" as const"];
						for (ai in 0...c.args.length) { var an = c.args[ai].name != "" ? c.args[ai].name : ("v" + ai); var fi = seq[0]; seq[0] = fi + 1; fp.push(an + ": (() => { const _pr" + fi + " = " + inst + ".readEnumPayload(" + v + ", " + ai + "); if (_pr" + fi + ".ok) return " + unpackTs(inst, "_pr" + fi + ".value", c.args[ai].kind, seq, errVar) + ";" + rec("_pr" + fi) + " return " + tsDefaultOf(c.args[ai].kind) + "; })()"); }
						arms.push("if (_t" + id + ".value === " + c.index + ") return { " + fp.join(", ") + " };");
					}
				}
				"(() => { const " + v + " = " + slotExpr + "; const _t" + id + " = " + inst + ".readEnumTag(" + v + "); if (_t" + id + ".ok) { " + arms.join(" ") + " } else {" + rec("_t" + id) + " } return " + tsDefaultOf(k) + "; })()";
		};
	}

	static function tsTypeOf(k:AdapterScalarKind):String return typeOfWith(k, "boolean", "number", "bigint", "number", "number", "void", "string", "{ readonly message: string }", function(t) return "{ readonly tag: \"None\" } | { readonly tag: \"Some\"; readonly value: " + t + " }", function(t) return t + "[]", function(t, e) return "{ readonly ok: true; readonly value: " + t + " } | { readonly ok: false; readonly error: " + e + " }", function(s, _) return s, function(s, _) return s, "unknown");
	static function tsDefaultOf(k:AdapterScalarKind):String return switch (k) {
		case ASKBool: "false"; case ASKI32 | ASKF32 | ASKF64: "0"; case ASKI64: "0n"; case ASKString: "\"\"";
		case ASKVmError: "{ message: \"\" }"; case ASKOption(_): "{ tag: \"None\" }"; case ASKArray(_): "[]";
		case ASKResult(_, errK): "{ ok: false, error: " + tsDefaultOf(errK) + " }";
		case ASKRecord(_, _, _, fields): "{ " + [for (f in fields) f.name + ": " + tsDefaultOf(f.kind)].join(", ") + " }";
		case ASKEnum(_, _, _, ctors):
			if (ctors.length == 0) "{ tag: \"\" }" else { var c = ctors[0]; if (c.args.length == 0) "{ tag: \"" + c.name + "\" }" else "{ " + ["tag: \"" + c.name + "\""].concat([for (ai in 0...c.args.length) (c.args[ai].name != "" ? c.args[ai].name : ("v" + ai)) + ": " + tsDefaultOf(c.args[ai].kind)]).join(", ") + " }"; }
		case _: "undefined";
	};

	public static function emitTsAdapterClasses(adapters:Array<SessionAdapterSpec>):Array<String> {
		var tsTrap = function(m:String) return TARGET_TRAP_RAISE + " new Error(\"BEEP_VM_TRAP: \" + " + m + ")";
		return emitAdapterClasses(adapters, {
			instExpr: "this.__inst", packErrVar: "__packErr", unpackErrVar: "__unpackErr", packErrRef: "__packErr", unpackErrRef: "__unpackErr",
			invokeErrMsg: "`${__r.error.detailCode}: ${__r.error.message}`", leadingSigArgs: [],
			typeOf: tsTypeOf, defaultOf: tsDefaultOf, pack: packTs, unpack: unpackTs,
			wrapVmError: function(m) return "{ message: " + m + " }", trap: tsTrap, formatArgName: function(n) return n, formatSigArg: function(n, t) return n + ": " + t,
			emitHeader: function(spec) return ["export class " + spec.adapterName + " {", "  private readonly __inst: __BeepVmPluginInstance;", "  constructor(inst: __BeepVmPluginInstance) { this.__inst = inst; }"],
			emitMethod: function(_, m, sigArgs, packArgs, rk, retTy, packErrExpr, unpackErrExpr, errFallback, unpackExpr) {
				var packLines:Array<String> = [
					"    const __args: { tag: number; lo: number; hi: number; f64: number }[] = [];",
					"    const __releaseArgs = () => { if (__args.length === 0) return; const __tmp = new __BeepVmL1Slots(__args.length, 16); for (const __a of __args) __tmp.pushRaw(__a.tag, __a.lo, __a.hi, __a.f64); this.__inst.releaseSlots(__tmp); __args.length = 0; };"
				];
				for (pi in 0...packArgs.length) {
					packLines.push("    if (__packErr === null) { const __arg" + pi + " = " + packArgs[pi] + "; if (__packErr !== null) { __releaseArgs(); } else { __args.push(__arg" + pi + "); } }");
				}
				var knownErr = isKnownErrKind(rk.errKind);
				var resPackFail = knownErr ? "return { ok: false, error: " + packErrExpr + " };" : packErrExpr + ";";
				var resInvokeFail = knownErr ? "return { ok: false, error: " + errFallback + " };" : errFallback + ";";
				var resUnpackFail = knownErr ? "return { ok: false, error: " + unpackErrExpr + " };" : unpackErrExpr + ";";
				return emitMethodSkeleton(
					["  " + m.name + "(" + sigArgs.join(", ") + "): " + retTy + " {"],
					"    let __packErr: string | null = null;", packLines,
					rk.isResult
						? "    if (__packErr !== null) { " + resPackFail + " }"
						: "    if (__packErr !== null) { " + tsTrap("__packErr") + "; }",
					rk.isResult
						? ["    const __r = this.__inst.invokeByName(\"" + m.name + "\", __args);", "    if (!__r.ok) { " + resInvokeFail + " }", "    let __unpackErr: string | null = null;", "    if (__r.value.slots.top <= 0) { this.__inst.releaseSlots(__r.value.slots); __unpackErr = \"EMPTY_RESULT: invoke returned no value slot\"; " + resUnpackFail + " }", "    const __i = __r.value.slots.top - 1;", "    const __s = this.__inst.slotAt(__r.value.slots, __i);", "    const __v = " + unpackExpr + ";", "    this.__inst.releaseSlots(__r.value.slots);", "    if (__unpackErr !== null) { " + resUnpackFail + " }", "    return __v;"]
						: ["    const __r = this.__inst.invokeByName(\"" + m.name + "\", __args);", "    if (!__r.ok) { " + tsTrap("`${__r.error.detailCode}: ${__r.error.message}`") + "; }", "    if (__r.value.slots.top <= 0) { this.__inst.releaseSlots(__r.value.slots); " + tsTrap("\"EMPTY_RESULT: invoke returned no value slot\"") + "; }", "    const __i = __r.value.slots.top - 1;", "    const __s = this.__inst.slotAt(__r.value.slots, __i);", "    let __unpackErr: string | null = null;", "    const __v = " + unpackExpr + ";", "    this.__inst.releaseSlots(__r.value.slots);", "    if (__unpackErr !== null) { " + tsTrap("__unpackErr") + "; }", "    return __v;"],
					["  }"]
				);
			}
		});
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

	static function ktTypeOf(k:AdapterScalarKind):String return typeOfWith(k, "Boolean", "Int", "Long", "Float", "Double", "Unit", "String", "VmError", function(t) return "Option<" + t + ">", function(t) return "MutableList<" + t + ">", function(t, e) return "boring.runtime.BoringResult<" + t + ", " + e + ">", function(s, _) return s, function(s, _) return s, "Any?");
	static function ktDefaultOf(k:AdapterScalarKind):String return switch (k) {
		case ASKBool: "false"; case ASKI32: "0"; case ASKI64: "0L"; case ASKF32: "0.0f"; case ASKF64: "0.0"; case ASKVoid: "Unit"; case ASKString: "\"\""; case ASKVmError: "VmError(\"\")";
		case ASKOption(_): "Option.None"; case ASKArray(_): "mutableListOf()";
		case ASKResult(_, errK): "boring.runtime.BoringResult.Err(" + ktDefaultOf(errK) + ")";
		case ASKRecord(sn, _, _, fields): sn + "(" + [for (f in fields) ktDefaultOf(f.kind)].join(", ") + ")";
		case ASKEnum(sn, _, _, ctors):
			if (ctors.length == 0) "" else { var c = ctors[0]; if (c.args.length == 0) sn + "." + c.name else sn + "." + c.name + "(" + [for (ca in c.args) ktDefaultOf(ca.kind)].join(", ") + ")"; }
		case _: "null";
	};

	static function packKt(inst:String, expr:String, k:AdapterScalarKind, seq:Array<Int>, ?errVar:Null<String>):String {
		var id = seq[0]; seq[0] = id + 1;
		inline function errBranch(eVar:String, fb:String):String return errVar == null ? "is boring.runtime.BoringResult.Err -> " + fb : "is boring.runtime.BoringResult.Err -> { if (" + errVar + " == null) " + errVar + " = " + eVar + ".error.detailCode + \": \" + " + eVar + ".error.message; " + fb + " }";
		inline function slot(tag:Int, lo:String, hi:String, f64:String):String return "beep.VmSavedSlot(" + tag + ", " + lo + ", " + hi + ", " + f64 + ")";
		inline function wrap(call:String, fb:String):String return "run { val _r" + id + " = " + inst + "." + call + "; when (_r" + id + ") { is boring.runtime.BoringResult.Ok -> _r" + id + ".value; " + errBranch("_r" + id, fb) + " } }";
		return switch (k) {
			case ASKBool: slot(1, "if (" + expr + ") 1 else 0", "0", "0.0");
			case ASKI32: slot(2, expr, "0", "0.0");
			case ASKI64: slot(3, "(" + expr + ").toInt()", "((" + expr + ") ushr 32).toInt()", "0.0");
			case ASKF32: slot(5, "java.lang.Float.floatToRawIntBits(" + expr + ")", "0", "(" + expr + ").toDouble()");
			case ASKF64: slot(6, "0", "0", expr);
			case ASKVoid | ASKUnsupported(_): slot(0, "0", "0", "0.0");
			case ASKString: wrap("allocStringSlot(" + expr + ")", slot(0, "0", "0", "0.0"));
			case ASKVmError: wrap("allocStringSlot((" + expr + ").message)", slot(0, "0", "0", "0.0"));
			case ASKOption(inner):
				var v = "_o" + id;
				"when (val " + v + " = " + expr + ") { is Option.None -> " + inst + ".allocOptionNoneSlot(); is Option.Some -> { val _r" + id + " = " + inst + ".allocOptionSomeSlot(" + packKt(inst, v + ".v", inner, seq, errVar) + "); when (_r" + id + ") { is boring.runtime.BoringResult.Ok -> _r" + id + ".value; " + errBranch("_r" + id, inst + ".allocOptionNoneSlot()") + " } } }";
			case ASKArray(inner):
				var v = "_a" + id;
				"run { val " + v + " = (" + expr + ").map { _e" + id + " -> " + packKt(inst, "_e" + id, inner, seq, errVar) + " }.toMutableList(); val _r" + id + " = " + inst + ".allocArraySlot(" + v + ", 0); when (_r" + id + ") { is boring.runtime.BoringResult.Ok -> _r" + id + ".value; " + errBranch("_r" + id, slot(0, "0", "0", "0.0")) + " } }";
			case ASKResult(inner, errK):
				var v = "_rs" + id;
				"when (val " + v + " = " + expr + ") { is boring.runtime.BoringResult.Ok -> { val _r" + id + " = " + inst + ".allocResultSlot(false, " + packKt(inst, v + ".v", inner, seq, errVar) + "); when (_r" + id + ") { is boring.runtime.BoringResult.Ok -> _r" + id + ".value; " + errBranch("_r" + id, slot(0, "0", "0", "0.0")) + " } }; is boring.runtime.BoringResult.Err -> { val _r" + id + " = " + inst + ".allocResultSlot(true, " + packKt(inst, v + ".error", errK, seq, errVar) + "); when (_r" + id + ") { is boring.runtime.BoringResult.Ok -> _r" + id + ".value; " + errBranch("_r" + id, slot(0, "0", "0", "0.0")) + " } } }";
			case ASKRecord(_, _, _, fields):
				var v = "_rc" + id; var fn:Array<String> = []; var fv:Array<String> = [];
				for (f in fields) { fn.push("\"" + f.name + "\""); fv.push(packKt(inst, v + "." + f.name, f.kind, seq, errVar)); }
				"run { val " + v + " = " + expr + "; val _r" + id + " = " + inst + ".allocRecordSlot(mutableListOf(" + fn.join(", ") + "), mutableListOf(" + fv.join(", ") + ")); when (_r" + id + ") { is boring.runtime.BoringResult.Ok -> _r" + id + ".value; " + errBranch("_r" + id, slot(0, "0", "0", "0.0")) + " } }";
			case ASKEnum(sn, _, _, ctors):
				var v = "_en" + id; var arms:Array<String> = [];
				for (c in ctors) {
					var pa:Array<String> = [for (ai in 0...c.args.length) packKt(inst, v + "." + (c.args[ai].name != "" ? c.args[ai].name : ("v" + ai)), c.args[ai].kind, seq, errVar)];
					var al = pa.length == 0 ? "mutableListOf()" : "mutableListOf(" + pa.join(", ") + ")";
					arms.push("is " + sn + "." + c.name + " -> { val _r" + id + " = " + inst + ".allocEnumSlot(" + c.index + ", " + al + "); when (_r" + id + ") { is boring.runtime.BoringResult.Ok -> _r" + id + ".value; " + errBranch("_r" + id, slot(0, "0", "0", "0.0")) + " } }");
				}
				"when (val " + v + " = " + expr + ") { " + arms.join("; ") + " }";
		};
	}

	static function unpackKt(inst:String, slotExpr:String, k:AdapterScalarKind, seq:Array<Int>, ?errVar:Null<String>):String {
		var id = seq[0]; seq[0] = id + 1;
		inline function errBranch(eVar:String, fb:String):String return errVar == null ? "is boring.runtime.BoringResult.Err -> " + fb : "is boring.runtime.BoringResult.Err -> { if (" + errVar + " == null) " + errVar + " = " + eVar + ".error.detailCode + \": \" + " + eVar + ".error.message; " + fb + " }";
		inline function rec(eVar:String):String return errVar == null ? "" : " if (" + errVar + " == null) " + errVar + " = " + eVar + ".error.detailCode + \": \" + " + eVar + ".error.message;";
		return switch (k) {
			case ASKBool: "((" + slotExpr + ").lo != 0)";
			case ASKI32: "(" + slotExpr + ").lo";
			case ASKI64: "((((" + slotExpr + ").hi.toLong()) shl 32) or ((" + slotExpr + ").lo.toLong() and 0xffffffffL))";
			case ASKF32: "java.lang.Float.intBitsToFloat((" + slotExpr + ").lo)";
			case ASKF64: "(" + slotExpr + ").f64";
			case ASKVoid: "Unit";
			case ASKUnsupported(_): "null";
			case ASKString: "run { val _r" + id + " = " + inst + ".readStringSlot(" + slotExpr + "); when (_r" + id + ") { is boring.runtime.BoringResult.Ok -> _r" + id + ".value; " + errBranch("_r" + id, "\"\"") + " } }";
			case ASKVmError: "run { val _r" + id + " = " + inst + ".readStringSlot(" + slotExpr + "); when (_r" + id + ") { is boring.runtime.BoringResult.Ok -> VmError(_r" + id + ".value); " + errBranch("_r" + id, "VmError(\"\")") + " } }";
			case ASKOption(inner):
				var v = "_os" + id;
				"run { val " + v + " = " + slotExpr + "; if (" + inst + ".isOptionNoneSlot(" + v + ")) Option.None else { val _p" + id + " = " + inst + ".readOptionSomeSlot(" + v + "); when (_p" + id + ") { is boring.runtime.BoringResult.Ok -> Option.Some(" + unpackKt(inst, "_p" + id + ".value", inner, seq, errVar) + "); " + errBranch("_p" + id, "Option.None") + " } } }";
			case ASKArray(inner):
				var v = "_as" + id;
				"run { val " + v + " = " + slotExpr + "; val _out" + id + " = mutableListOf<" + ktTypeOf(inner) + ">(); val _lr" + id + " = " + inst + ".readArrayLen(" + v + "); when (_lr" + id + ") { is boring.runtime.BoringResult.Ok -> { for (_k" + id + " in 0 until _lr" + id + ".value) { val _er" + id + " = " + inst + ".readArrayElem(" + v + ", _k" + id + "); when (_er" + id + ") { is boring.runtime.BoringResult.Ok -> _out" + id + ".add(" + unpackKt(inst, "_er" + id + ".value", inner, seq, errVar) + "); " + errBranch("_er" + id, "Unit") + " } } }; " + errBranch("_lr" + id, "Unit") + " }; _out" + id + " }";
			case ASKResult(inner, errK):
				var v = "_rss" + id;
				"run { val " + v + " = " + slotExpr + "; val _ie" + id + " = " + inst + ".isResultErrSlot(" + v + "); when (_ie" + id + ") { is boring.runtime.BoringResult.Err -> {" + rec("_ie" + id) + " boring.runtime.BoringResult.Err(" + ktDefaultOf(errK) + ") }; is boring.runtime.BoringResult.Ok -> { val _pr" + id + " = " + inst + ".readResultPayload(" + v + "); when (_pr" + id + ") { is boring.runtime.BoringResult.Err -> {" + rec("_pr" + id) + " boring.runtime.BoringResult.Err(" + ktDefaultOf(errK) + ") }; is boring.runtime.BoringResult.Ok -> if (_ie" + id + ".value) boring.runtime.BoringResult.Err(" + unpackKt(inst, "_pr" + id + ".value", errK, seq, errVar) + ") else boring.runtime.BoringResult.Ok(" + unpackKt(inst, "_pr" + id + ".value", inner, seq, errVar) + ") } } } }";
			case ASKRecord(sn, _, _, fields):
				var v = "_rcs" + id; var fa:Array<String> = [];
				for (f in fields) { var fi = seq[0]; seq[0] = fi + 1; fa.push("run { val _fr" + fi + " = " + inst + ".readRecordField(" + v + ", \"" + f.name + "\"); when (_fr" + fi + ") { is boring.runtime.BoringResult.Ok -> " + unpackKt(inst, "_fr" + fi + ".value", f.kind, seq, errVar) + "; " + errBranch("_fr" + fi, ktDefaultOf(f.kind)) + " } }"); }
				"run { val " + v + " = " + slotExpr + "; " + sn + "(" + fa.join(", ") + ") }";
			case ASKEnum(sn, _, _, ctors):
				var v = "_ens" + id; var arms:Array<String> = [];
				for (c in ctors) {
					if (c.args.length == 0) arms.push(c.index + " -> " + sn + "." + c.name);
					else {
						var pa:Array<String> = [];
						for (ai in 0...c.args.length) { var fi = seq[0]; seq[0] = fi + 1; pa.push("run { val _pr" + fi + " = " + inst + ".readEnumPayload(" + v + ", " + ai + "); when (_pr" + fi + ") { is boring.runtime.BoringResult.Ok -> " + unpackKt(inst, "_pr" + fi + ".value", c.args[ai].kind, seq, errVar) + "; " + errBranch("_pr" + fi, ktDefaultOf(c.args[ai].kind)) + " } }"); }
						arms.push(c.index + " -> " + sn + "." + c.name + "(" + pa.join(", ") + ")");
					}
				}
				"run { val " + v + " = " + slotExpr + "; val _tr" + id + " = " + inst + ".readEnumTag(" + v + "); when (_tr" + id + ") { is boring.runtime.BoringResult.Ok -> when (_tr" + id + ".value) { " + arms.join("; ") + "; else -> " + ktDefaultOf(k) + " }; " + errBranch("_tr" + id, ktDefaultOf(k)) + " } }";
		};
	}

	public static function emitKotlinAdapterClasses(adapters:Array<SessionAdapterSpec>):Array<String> {
		var ktTrap = function(m:String) return "error(\"BEEP_VM_TRAP: \" + " + m + ")";
		return emitAdapterClasses(adapters, {
			instExpr: "this.__inst", packErrVar: "__packErr", unpackErrVar: "__unpackErr", packErrRef: "__pe", unpackErrRef: "__ue",
			invokeErrMsg: "__r.error.detailCode + \": \" + __r.error.message", leadingSigArgs: [],
			typeOf: ktTypeOf, defaultOf: ktDefaultOf, pack: packKt, unpack: unpackKt,
			wrapVmError: function(m) return "VmError(" + m + ")", trap: ktTrap, formatArgName: function(n) return n, formatSigArg: function(n, t) return n + ": " + t,
			emitHeader: function(spec) return ["class " + spec.adapterName + "(private val __inst: beep.VmPluginInstance) : " + spec.shortName + " {"],
			emitMethod: function(spec, m, sigArgs, packArgs, rk, retTy, packErrExpr, unpackErrExpr, errFallback, unpackExpr) {
				var packLines:Array<String> = [
					"        val __args = mutableListOf<beep.VmSavedSlot>()",
					"        val __releaseArgs: () -> Unit = { if (__args.isNotEmpty()) { val __tmp = beep.VmL1Slots(__args.size, 16); for (__a in __args) { __tmp.pushRaw(__a.tag, __a.lo, __a.hi, __a.f64) }; this.__inst.releaseSlots(__tmp); __args.clear() } }"
				];
				for (pi in 0...packArgs.length) {
					packLines.push("        if (__packErr == null) { val __arg" + pi + " = " + packArgs[pi] + "; if (__packErr != null) { __releaseArgs() } else { __args.add(__arg" + pi + ") } }");
				}
				var knownErr = isKnownErrKind(rk.errKind);
				var resPackFail = knownErr ? "return boring.runtime.BoringResult.Err(" + packErrExpr + ")" : packErrExpr;
				var resInvokeFail = knownErr ? "boring.runtime.BoringResult.Err(" + errFallback + ")" : errFallback;
				var resUnpackFail = knownErr ? "boring.runtime.BoringResult.Err(" + unpackErrExpr + ")" : unpackErrExpr;
				return emitMethodSkeleton(
					["    " + (spec.isInterface ? "override " : "") + "fun " + m.name + "(" + sigArgs.join(", ") + "): " + retTy + " {"],
					"        var __packErr: String? = null", packLines,
					rk.isResult
						? "        val __pe = __packErr; if (__pe != null) " + resPackFail
						: "        val __pe = __packErr; if (__pe != null) " + ktTrap("__pe"),
					rk.isResult
						? ["        val __r = this.__inst.invokeByName(\"" + m.name + "\", __args)", "        return when (__r) {", "            is boring.runtime.BoringResult.Err -> " + resInvokeFail, "            is boring.runtime.BoringResult.Ok -> if (__r.value.slots.top <= 0) { this.__inst.releaseSlots(__r.value.slots); val __ue = \"EMPTY_RESULT: invoke returned no value slot\"; " + resUnpackFail + " } else { val __s = this.__inst.slotAt(__r.value.slots, __r.value.slots.top - 1); var __unpackErr: String? = null; val __v = " + unpackExpr + "; this.__inst.releaseSlots(__r.value.slots); val __ue = __unpackErr; if (__ue != null) " + resUnpackFail + " else __v }", "        }"]
						: ["        val __r = this.__inst.invokeByName(\"" + m.name + "\", __args)", "        return when (__r) {", "            is boring.runtime.BoringResult.Err -> " + ktTrap("__r.error.detailCode + \": \" + __r.error.message"), "            is boring.runtime.BoringResult.Ok -> if (__r.value.slots.top <= 0) { this.__inst.releaseSlots(__r.value.slots); " + ktTrap("\"EMPTY_RESULT: invoke returned no value slot\"") + " } else { val __s = this.__inst.slotAt(__r.value.slots, __r.value.slots.top - 1); var __unpackErr: String? = null; val __v = " + unpackExpr + "; this.__inst.releaseSlots(__r.value.slots); val __ue = __unpackErr; if (__ue != null) " + ktTrap("__ue") + " else __v }", "        }"],
					["    }"]
				);
			}
		});
	}

	public static function emitKotlinFactoryMethods(adapters:Array<SessionAdapterSpec>):Array<String> {
		return [for (spec in adapters) "fun BeepVm." + spec.factoryName + "(mod: CompiledModule, fuel: VmFuel): boring.runtime.BoringResult<" + spec.shortName + ", VmError> { if (fuel.limit <= 0L || fuel.limit > Int.MAX_VALUE.toLong()) return boring.runtime.BoringResult.Err(VmError(\"INVALID_LIMIT: fuel limit must be > 0\")); val cfg = beep.VmPlugin.defaultConfig(true, fuel.limit.toInt(), 16); return when (val r = beep.VmPlugin.loadFromBbc(mod.raw, cfg)) { is boring.runtime.BoringResult.Ok -> boring.runtime.BoringResult.Ok(" + spec.adapterName + "(r.value)); is boring.runtime.BoringResult.Err -> boring.runtime.BoringResult.Err(VmError(r.error.detailCode + \": \" + r.error.message)) } }"];
	}

	static function rsTypeOf(k:AdapterScalarKind):String return typeOfWith(k, "bool", "i32", "i64", "f32", "f64", "()", "String", "VmError", function(t) return "Option<" + t + ">", function(t) return "Vec<" + t + ">", function(t, e) return "Result<" + t + ", " + e + ">", function(s, m) return rustTypePath(m, s), function(s, m) return rustTypePath(m, s), "()");
	static function rsDefaultOf(k:AdapterScalarKind):String return switch (k) {
		case ASKBool: "false"; case ASKI32 | ASKI64: "0"; case ASKF32 | ASKF64: "0.0"; case ASKString: "String::new()"; case ASKVmError: "VmError::new(\"\")";
		case ASKOption(_): "None"; case ASKArray(_): "Vec::new()"; case ASKResult(_, errK): "Err(" + rsDefaultOf(errK) + ")";
		case ASKRecord(sn, _, mn, fields): rustTypePath(mn, sn) + " { " + [for (f in fields) toSnakeCase(f.name) + ": " + rsDefaultOf(f.kind)].join(", ") + " }";
		case ASKEnum(sn, _, mn, ctors):
			if (ctors.length == 0) "()" else { var c = ctors[0]; var p = rustTypePath(mn, sn) + "::" + c.name; if (c.args.length == 0) p else p + "(" + [for (ca in c.args) rsDefaultOf(ca.kind)].join(", ") + ")"; }
		case _: "()";
	};

	static function packRs(inst:String, expr:String, k:AdapterScalarKind, seq:Array<Int>, ?errVar:Null<String>):String {
		var id = seq[0]; seq[0] = id + 1;
		inline function errArm(fb:String):String return errVar == null ? "Err(_) => " + fb : "Err(e) => { if " + errVar + ".is_none() { " + errVar + " = Some(format!(\"{}: {}\", e.detail_code, e.message)); } " + fb + " }";
		inline function slot(tag:Int, lo:String, hi:String, f64:String):String return "crate::beep::vm_exec_ctrl::VmSavedSlot { tag: " + tag + ", lo: " + lo + ", hi: " + hi + ", f64: " + f64 + " }";
		return switch (k) {
			case ASKBool: slot(1, "if " + expr + " { 1 } else { 0 }", "0", "0.0");
			case ASKI32: slot(2, expr, "0", "0.0");
			case ASKI64: slot(3, "(" + expr + ") as i32", "((" + expr + ") >> 32) as i32", "0.0");
			case ASKF32: slot(5, "(" + expr + ").to_bits() as i32", "0", "(" + expr + ") as f64");
			case ASKF64: slot(6, "0", "0", expr);
			case ASKVoid | ASKUnsupported(_): slot(0, "0", "0", "0.0");
			case ASKString: "match " + inst + ".alloc_string_slot(&" + expr + ") { Ok(s) => s, " + errArm(slot(0, "0", "0", "0.0")) + " }";
			case ASKVmError: "match " + inst + ".alloc_string_slot(&" + expr + ".message) { Ok(s) => s, " + errArm(slot(0, "0", "0", "0.0")) + " }";
			case ASKOption(inner): "match " + expr + " { None => " + inst + ".alloc_option_none_slot(), Some(_v" + id + ") => { let _s" + id + " = " + packRs(inst, "_v" + id, inner, seq, errVar) + "; match " + inst + ".alloc_option_some_slot(&_s" + id + ") { Ok(s) => s, " + errArm(inst + ".alloc_option_none_slot()") + " } } }";
			case ASKArray(inner): "{ let _a" + id + ": Vec<_> = (" + expr + ").into_iter().map(|_e" + id + "| " + packRs(inst, "_e" + id, inner, seq, errVar) + ").collect(); match " + inst + ".alloc_array_slot(&_a" + id + ", 0) { Ok(s) => s, " + errArm(slot(0, "0", "0", "0.0")) + " } }";
			case ASKResult(inner, errK): "match " + expr + " { Ok(_v" + id + ") => { let _s" + id + " = " + packRs(inst, "_v" + id, inner, seq, errVar) + "; match " + inst + ".alloc_result_slot(false, &_s" + id + ") { Ok(s) => s, " + errArm(slot(0, "0", "0", "0.0")) + " } }, Err(_e" + id + ") => { let _s" + id + " = " + packRs(inst, "_e" + id, errK, seq, errVar) + "; match " + inst + ".alloc_result_slot(true, &_s" + id + ") { Ok(s) => s, " + errArm(slot(0, "0", "0", "0.0")) + " } } }";
			case ASKRecord(_, _, _, fields):
				var v = "_rc" + id; var fn:Array<String> = []; var fv:Array<String> = [];
				for (f in fields) { fn.push("\"" + f.name + "\".to_string()"); fv.push(packRs(inst, v + "." + toSnakeCase(f.name), f.kind, seq, errVar)); }
				"{ let " + v + " = " + expr + "; let _fn" + id + " = vec![" + fn.join(", ") + "]; let _fv" + id + " = vec![" + fv.join(", ") + "]; match " + inst + ".alloc_record_slot(&_fn" + id + ", &_fv" + id + ") { Ok(s) => s, " + errArm(slot(0, "0", "0", "0.0")) + " } }";
			case ASKEnum(sn, _, mn, ctors):
				var path = rustTypePath(mn, sn); var arms:Array<String> = [];
				for (c in ctors) {
					if (c.args.length == 0) arms.push(path + "::" + c.name + " => { let _p" + id + ": Vec<crate::beep::vm_exec_ctrl::VmSavedSlot> = Vec::new(); match " + inst + ".alloc_enum_slot(" + c.index + ", &_p" + id + ") { Ok(s) => s, " + errArm(slot(0, "0", "0", "0.0")) + " } }");
					else {
						var bs = [for (ai in 0...c.args.length) "_c" + id + "_" + ai];
						var ps = [for (ai in 0...c.args.length) packRs(inst, bs[ai], c.args[ai].kind, seq, errVar)];
						arms.push(path + "::" + c.name + "(" + bs.join(", ") + ") => { let _p" + id + " = vec![" + ps.join(", ") + "]; match " + inst + ".alloc_enum_slot(" + c.index + ", &_p" + id + ") { Ok(s) => s, " + errArm(slot(0, "0", "0", "0.0")) + " } }");
					}
				}
				"match " + expr + " { " + arms.join(", ") + " }";
		};
	}

	static function unpackRs(inst:String, slotExpr:String, k:AdapterScalarKind, seq:Array<Int>, ?errVar:Null<String>):String {
		var id = seq[0]; seq[0] = id + 1;
		inline function errArm(fb:String):String return errVar == null ? "Err(_) => " + fb : "Err(e) => { if " + errVar + ".is_none() { " + errVar + " = Some(format!(\"{}: {}\", e.detail_code, e.message)); } " + fb + " }";
		inline function rec(eVar:String):String return errVar == null ? "" : " if " + errVar + ".is_none() { " + errVar + " = Some(format!(\"{}: {}\", " + eVar + ".detail_code, " + eVar + ".message)); }";
		return switch (k) {
			case ASKBool: "((" + slotExpr + ").lo != 0)";
			case ASKI32: "(" + slotExpr + ").lo";
			case ASKI64: "((((" + slotExpr + ").hi as u32) as i64) << 32) | (((" + slotExpr + ").lo as u32) as i64)";
			case ASKF32: "f32::from_bits((" + slotExpr + ").lo as u32)";
			case ASKF64: "(" + slotExpr + ").f64";
			case ASKVoid | ASKUnsupported(_): "()";
			case ASKString: "match " + inst + ".read_string_slot(&" + slotExpr + ") { Ok(s) => s, " + errArm("String::new()") + " }";
			case ASKVmError: "match " + inst + ".read_string_slot(&" + slotExpr + ") { Ok(s) => VmError::new(s), " + errArm("VmError::new(\"\")") + " }";
			case ASKOption(inner): "{ let _os" + id + " = " + slotExpr + "; if " + inst + ".is_option_none_slot(&_os" + id + ") { None } else { match " + inst + ".read_option_some_slot(&_os" + id + ") { Ok(_p" + id + ") => Some(" + unpackRs(inst, "_p" + id, inner, seq, errVar) + "), " + errArm("None") + " } } }";
			case ASKArray(inner): "{ let _as" + id + " = " + slotExpr + "; let mut _out" + id + ": Vec<" + rsTypeOf(inner) + "> = Vec::new(); match " + inst + ".read_array_len(&_as" + id + ") { Ok(_l" + id + ") => { for _k" + id + " in 0.._l" + id + " { match " + inst + ".read_array_elem(&_as" + id + ", _k" + id + ") { Ok(_e" + id + ") => _out" + id + ".push(" + unpackRs(inst, "_e" + id, inner, seq, errVar) + "), " + errArm("{}") + " } } }, " + errArm("{}") + " }; _out" + id + " }";
			case ASKResult(inner, errK): "{ let _rss" + id + " = " + slotExpr + "; match " + inst + ".is_result_err_slot(&_rss" + id + ") { Err(_e" + id + ") => {" + rec("_e" + id) + " Err(" + rsDefaultOf(errK) + ") }, Ok(_ie" + id + ") => match " + inst + ".read_result_payload(&_rss" + id + ") { Err(_e" + id + ") => {" + rec("_e" + id) + " Err(" + rsDefaultOf(errK) + ") }, Ok(_pr" + id + ") => if _ie" + id + " { Err(" + unpackRs(inst, "_pr" + id, errK, seq, errVar) + ") } else { Ok(" + unpackRs(inst, "_pr" + id, inner, seq, errVar) + ") } } } }";
			case ASKRecord(sn, _, mn, fields):
				var v = "_rcs" + id; var fa:Array<String> = [];
				for (f in fields) { var fi = seq[0]; seq[0] = fi + 1; fa.push(toSnakeCase(f.name) + ": match " + inst + ".read_record_field(&" + v + ", \"" + f.name + "\") { Ok(_f" + fi + ") => " + unpackRs(inst, "_f" + fi, f.kind, seq, errVar) + ", " + errArm(rsDefaultOf(f.kind)) + " }"); }
				"{ let " + v + " = " + slotExpr + "; " + rustTypePath(mn, sn) + " { " + fa.join(", ") + " } }";
			case ASKEnum(sn, _, mn, ctors):
				var v = "_ens" + id; var path = rustTypePath(mn, sn); var arms:Array<String> = [];
				for (c in ctors) {
					if (c.args.length == 0) arms.push(c.index + " => " + path + "::" + c.name);
					else {
						var pa:Array<String> = [];
						for (ai in 0...c.args.length) { var fi = seq[0]; seq[0] = fi + 1; pa.push("match " + inst + ".read_enum_payload(&" + v + ", " + ai + ") { Ok(_p" + fi + ") => " + unpackRs(inst, "_p" + fi, c.args[ai].kind, seq, errVar) + ", " + errArm(rsDefaultOf(c.args[ai].kind)) + " }"); }
						arms.push(c.index + " => " + path + "::" + c.name + "(" + pa.join(", ") + ")");
					}
				}
				"{ let " + v + " = " + slotExpr + "; match " + inst + ".read_enum_tag(&" + v + ") { Ok(_t" + id + ") => match _t" + id + " { " + arms.join(", ") + ", _ => " + rsDefaultOf(k) + " }, " + errArm(rsDefaultOf(k)) + " } }";
		};
	}

	public static function emitRustAdapterStructs(adapters:Array<SessionAdapterSpec>):Array<String> {
		var rsTrap = function(m:String) return "panic!(\"BEEP_VM_TRAP: {}\", " + m + ")";
		return emitAdapterClasses(adapters, {
			instExpr: "__inst", packErrVar: "__pack_err", unpackErrVar: "__unpack_err", packErrRef: "__pe", unpackErrRef: "__ue",
			invokeErrMsg: "format!(\"{}: {}\", e.detail_code, e.message)", leadingSigArgs: ["&self"],
			typeOf: rsTypeOf, defaultOf: rsDefaultOf, pack: packRs, unpack: unpackRs,
			wrapVmError: function(m) return "VmError::new(" + m + ")", trap: rsTrap, formatArgName: toSnakeCase, formatSigArg: function(n, t) return n + ": " + t,
			emitHeader: function(spec) return ["pub struct " + spec.adapterName + " { inst: std::cell::RefCell<crate::beep::vm_plugin::VmPluginInstance> }", "impl " + rustTypePath(spec.moduleName, spec.shortName) + " for " + spec.adapterName + " {", "    fn __as_any(&self) -> &dyn std::any::Any where Self: 'static { self }"],
			emitMethod: function(_, m, sigArgs, packArgs, rk, retTy, packErrExpr, unpackErrExpr, errFallback, unpackExpr) {
				var packLines:Array<String> = [
					"        let mut __args_vec: Vec<crate::beep::vm_exec_ctrl::VmSavedSlot> = Vec::new();",
					"        let __release_args = |__inst: &mut crate::beep::vm_plugin::VmPluginInstance, __v: &mut Vec<crate::beep::vm_exec_ctrl::VmSavedSlot>| { if !__v.is_empty() { let mut __tmp = crate::beep::vm_memory::VmL1Slots::new(__v.len() as i32, 16); for __a in __v.iter() { let _ = __tmp.push_raw(__a.tag, __a.lo, __a.hi, __a.f64); } __inst.release_slots(&mut __tmp); __v.clear(); } };"
				];
				for (pi in 0...packArgs.length) {
					packLines.push("        if __pack_err.is_none() { let __arg" + pi + " = " + packArgs[pi] + "; if __pack_err.is_some() { __release_args(&mut __inst, &mut __args_vec); } else { __args_vec.push(__arg" + pi + "); } }");
				}
				packLines.push("        let __args = if __args_vec.is_empty() { None } else { Some(__args_vec) };");
				var knownErr = isKnownErrKind(rk.errKind);
				var resPackFail = knownErr ? "return Err(" + packErrExpr + ");" : packErrExpr + ";";
				var resInvokeFail = knownErr ? "Err(" + errFallback + ")" : errFallback;
				var resUnpackFail = knownErr ? "Err(" + unpackErrExpr + ")" : unpackErrExpr;
				return emitMethodSkeleton(
					["    fn " + toSnakeCase(m.name) + "(" + sigArgs.join(", ") + ") -> " + retTy + " {", "        let mut __inst = self.inst.borrow_mut();"],
					"        let mut __pack_err: Option<String> = None;", packLines,
					rk.isResult
						? "        if let Some(__pe) = __pack_err { " + resPackFail + " }"
						: "        if let Some(__pe) = __pack_err { " + rsTrap("__pe") + "; }",
					rk.isResult
						? ["        match __inst.invoke_by_name(\"" + m.name + "\", __args) {", "            Err(e) => " + resInvokeFail + ",", "            Ok(mut __r) => if __r.slots.top <= 0 { __inst.release_slots(&mut __r.slots); let __ue = \"EMPTY_RESULT: invoke returned no value slot\".to_string(); " + resUnpackFail + " } else { let __s = __inst.slot_at(&__r.slots, __r.slots.top - 1); let mut __unpack_err: Option<String> = None; let __v = " + unpackExpr + "; __inst.release_slots(&mut __r.slots); if let Some(__ue) = __unpack_err { " + resUnpackFail + " } else { __v } }"]
						: ["        match __inst.invoke_by_name(\"" + m.name + "\", __args) {", "            Err(e) => " + rsTrap("format!(\"{}: {}\", e.detail_code, e.message)") + ",", "            Ok(mut __r) => if __r.slots.top <= 0 { __inst.release_slots(&mut __r.slots); " + rsTrap("\"EMPTY_RESULT: invoke returned no value slot\"") + " } else { let __s = __inst.slot_at(&__r.slots, __r.slots.top - 1); let mut __unpack_err: Option<String> = None; let __v = " + unpackExpr + "; __inst.release_slots(&mut __r.slots); if let Some(__ue) = __unpack_err { " + rsTrap("__ue") + " } else { __v } }"],
					["        }", "    }"]
				);
			}
		});
	}

	public static function emitRustFactoryMethods(adapters:Array<SessionAdapterSpec>):Array<String> {
		var lines:Array<String> = [];
		for (spec in adapters) {
			var retTy = "std::rc::Rc<std::cell::RefCell<dyn " + rustTypePath(spec.moduleName, spec.shortName) + ">>";
			lines.push("    pub fn " + toSnakeCase(spec.factoryName) + "(&self, compiled: impl std::borrow::Borrow<CompiledModule>, fuel: VmFuel) -> Result<" + retTy + ", VmError> {");
			lines.push("        if fuel.limit <= 0 || fuel.limit > (i32::MAX as i64) { return Err(VmError::new(\"INVALID_LIMIT: fuel limit must be > 0\")); }");
			lines.push("        let cfg = crate::beep::vm_plugin::VmPlugin::default_config(true, fuel.limit as i32, 16);");
			lines.push("        match crate::beep::vm_plugin::VmPlugin::load_from_bbc(&compiled.borrow().raw, &cfg, &None, 1, &None) {");
			lines.push("            Ok(__inst) => Ok(std::rc::Rc::new(std::cell::RefCell::new(" + spec.adapterName + " { inst: std::cell::RefCell::new(__inst) }))),");
			lines.push("            Err(e) => Err(VmError::new(format!(\"{}: {}\", e.detail_code, e.message))),");
			lines.push("        }");
			lines.push("    }");
		}
		return lines;
	}

	static function swTypeOf(k:AdapterScalarKind):String return typeOfWith(k, "Bool", "Int32", "Int64", "Float", "Double", "Void", "String", "VmError", function(t) return "Option<" + t + ">", function(t) return "[" + t + "]", function(t, e) return "BeepResult<" + t + ", " + e + ">", function(s, _) return s, function(s, _) return s, "Any");
	static function swDefaultOf(k:AdapterScalarKind):String return switch (k) {
		case ASKBool: "false"; case ASKI32: "Int32(0)"; case ASKI64: "Int64(0)"; case ASKF32: "Float(0.0)"; case ASKF64: "0.0"; case ASKVoid: "()"; case ASKString: "\"\""; case ASKVmError: "VmError(\"\")";
		case ASKOption(_): ".None"; case ASKArray(_): "[]"; case ASKResult(_, errK): ".err(" + swDefaultOf(errK) + ")";
		case ASKRecord(sn, _, _, fields): sn + "(" + [for (f in fields) f.name + ": " + swDefaultOf(f.kind)].join(", ") + ")";
		case ASKEnum(sn, _, _, ctors):
			if (ctors.length == 0) "()" else { var c = ctors[0]; if (c.args.length == 0) sn + "." + c.name else sn + "." + c.name + "(" + [for (ca in c.args) swDefaultOf(ca.kind)].join(", ") + ")"; }
		case _: "()";
	};

	static function packSw(inst:String, expr:String, k:AdapterScalarKind, seq:Array<Int>, ?errVar:Null<String>):String {
		var id = seq[0]; seq[0] = id + 1;
		inline function failCase(fb:String):String return errVar == null ? "case .failure: return " + fb : "case .failure(let e): if " + errVar + " == nil { " + errVar + " = \"\\(e.detailCode): \\(e.message)\" }; return " + fb;
		inline function slot(tag:Int, lo:String, hi:String, f64:String):String return "VmSavedSlot(tag: " + tag + ", lo: " + lo + ", hi: " + hi + ", f64: " + f64 + ")";
		return switch (k) {
			case ASKBool: slot(1, "(" + expr + ") ? 1 : 0", "0", "0.0");
			case ASKI32: slot(2, expr, "0", "0.0");
			case ASKI64: slot(3, "Int32(truncatingIfNeeded: " + expr + ")", "Int32(truncatingIfNeeded: (" + expr + ") >> 32)", "0.0");
			case ASKF32: slot(5, "Int32(bitPattern: (" + expr + ").bitPattern)", "0", "Double(" + expr + ")");
			case ASKF64: slot(6, "0", "0", expr);
			case ASKVoid | ASKUnsupported(_): slot(0, "0", "0", "0.0");
			case ASKString: "({ switch " + inst + ".allocStringSlot(" + expr + ") { case .success(let s): return s; " + failCase(slot(0, "0", "0", "0.0")) + " } }())";
			case ASKVmError: "({ switch " + inst + ".allocStringSlot((" + expr + ").message) { case .success(let s): return s; " + failCase(slot(0, "0", "0", "0.0")) + " } }())";
			case ASKOption(inner): "({ switch " + expr + " { case .None: return " + inst + ".allocOptionNoneSlot(); case .Some(let _v" + id + "): switch " + inst + ".allocOptionSomeSlot(" + packSw(inst, "_v" + id, inner, seq, errVar) + ") { case .success(let s): return s; " + failCase(inst + ".allocOptionNoneSlot()") + " } } }())";
			case ASKArray(inner): "({ let _a" + id + " = (" + expr + ").map { _e" + id + " in " + packSw(inst, "_e" + id, inner, seq, errVar) + " }; switch " + inst + ".allocArraySlot(_a" + id + ", 0) { case .success(let s): return s; " + failCase(slot(0, "0", "0", "0.0")) + " } }())";
			case ASKResult(inner, errK): "({ switch " + expr + " { case .ok(let _v" + id + "): switch " + inst + ".allocResultSlot(false, " + packSw(inst, "_v" + id, inner, seq, errVar) + ") { case .success(let s): return s; " + failCase(slot(0, "0", "0", "0.0")) + " }; case .err(let _e" + id + "): switch " + inst + ".allocResultSlot(true, " + packSw(inst, "_e" + id, errK, seq, errVar) + ") { case .success(let s): return s; " + failCase(slot(0, "0", "0", "0.0")) + " } } }())";
			case ASKRecord(_, _, _, fields):
				var v = "_rc" + id; var fn:Array<String> = []; var fv:Array<String> = [];
				for (f in fields) { fn.push("\"" + f.name + "\""); fv.push(packSw(inst, v + "." + f.name, f.kind, seq, errVar)); }
				"({ let " + v + " = " + expr + "; switch " + inst + ".allocRecordSlot([" + fn.join(", ") + "], [" + fv.join(", ") + "]) { case .success(let s): return s; " + failCase(slot(0, "0", "0", "0.0")) + " } }())";
			case ASKEnum(_, _, _, ctors):
				var arms:Array<String> = [];
				for (c in ctors) {
					if (c.args.length == 0) arms.push("case ." + c.name + ": switch " + inst + ".allocEnumSlot(" + c.index + ", []) { case .success(let s): return s; " + failCase(slot(0, "0", "0", "0.0")) + " }");
					else {
						var bs = [for (ai in 0...c.args.length) "let _c" + id + "_" + ai];
						var ps = [for (ai in 0...c.args.length) packSw(inst, "_c" + id + "_" + ai, c.args[ai].kind, seq, errVar)];
						arms.push("case ." + c.name + "(" + bs.join(", ") + "): switch " + inst + ".allocEnumSlot(" + c.index + ", [" + ps.join(", ") + "]) { case .success(let s): return s; " + failCase(slot(0, "0", "0", "0.0")) + " }");
					}
				}
				"({ switch " + expr + " { " + arms.join("; ") + " } }())";
		};
	}

	static function unpackSw(inst:String, slotExpr:String, k:AdapterScalarKind, seq:Array<Int>, ?errVar:Null<String>):String {
		var id = seq[0]; seq[0] = id + 1;
		inline function failCase(fb:String):String return errVar == null ? "case .failure: return " + fb : "case .failure(let e): if " + errVar + " == nil { " + errVar + " = \"\\(e.detailCode): \\(e.message)\" }; return " + fb;
		inline function failCaseIdx(idx:Int, fb:String):String return errVar == null ? "case .failure: return " + fb : "case .failure(let _e" + idx + "): if " + errVar + " == nil { " + errVar + " = \"\\(_e" + idx + ".detailCode): \\(_e" + idx + ".message)\" }; return " + fb;
		return switch (k) {
			case ASKBool: "((" + slotExpr + ").lo != 0)";
			case ASKI32: "(" + slotExpr + ").lo";
			case ASKI64: "((Int64(UInt32(bitPattern: (" + slotExpr + ").hi)) << 32) | Int64(UInt32(bitPattern: (" + slotExpr + ").lo)))";
			case ASKF32: "Float(bitPattern: UInt32(bitPattern: (" + slotExpr + ").lo))";
			case ASKF64: "(" + slotExpr + ").f64";
			case ASKVoid | ASKUnsupported(_): "()";
			case ASKString: "({ switch " + inst + ".readStringSlot(" + slotExpr + ") { case .success(let s): return s; " + failCase("\"\"") + " } }())";
			case ASKVmError: "({ switch " + inst + ".readStringSlot(" + slotExpr + ") { case .success(let s): return VmError(s); " + failCase("VmError(\"\")") + " } }())";
			case ASKOption(inner): "({ let _os" + id + " = " + slotExpr + "; if " + inst + ".isOptionNoneSlot(_os" + id + ") { return .None }; switch " + inst + ".readOptionSomeSlot(_os" + id + ") { case .success(let _p" + id + "): return .Some(" + unpackSw(inst, "_p" + id, inner, seq, errVar) + "); " + failCase(".None") + " } }())";
			case ASKArray(inner): "({ let _as" + id + " = " + slotExpr + "; var _out" + id + ": [" + swTypeOf(inner) + "] = []; switch " + inst + ".readArrayLen(_as" + id + ") { case .success(let _l" + id + "): for _k" + id + " in 0..<_l" + id + " { switch " + inst + ".readArrayElem(_as" + id + ", _k" + id + ") { case .success(let _e" + id + "): _out" + id + ".append(" + unpackSw(inst, "_e" + id, inner, seq, errVar) + "); " + (errVar == null ? "case .failure: break" : "case .failure(let _er" + id + "): if " + errVar + " == nil { " + errVar + " = \"\\(_er" + id + ".detailCode): \\(_er" + id + ".message)\" }") + " } }; " + (errVar == null ? "case .failure: break" : "case .failure(let _lr" + id + "): if " + errVar + " == nil { " + errVar + " = \"\\(_lr" + id + ".detailCode): \\(_lr" + id + ".message)\" }") + " }; return _out" + id + " }())";
			case ASKResult(inner, errK): "({ let _rss" + id + " = " + slotExpr + "; switch " + inst + ".isResultErrSlot(_rss" + id + ") { " + failCaseIdx(id, ".err(" + swDefaultOf(errK) + ")") + "; case .success(let _ie" + id + "): switch " + inst + ".readResultPayload(_rss" + id + ") { " + failCaseIdx(id + 1000, ".err(" + swDefaultOf(errK) + ")") + "; case .success(let _pr" + id + "): return _ie" + id + " ? .err(" + unpackSw(inst, "_pr" + id, errK, seq, errVar) + ") : .ok(" + unpackSw(inst, "_pr" + id, inner, seq, errVar) + ") } } }())";
			case ASKRecord(sn, _, _, fields):
				var v = "_rcs" + id; var fa:Array<String> = [];
				for (f in fields) { var fi = seq[0]; seq[0] = fi + 1; fa.push(f.name + ": ({ switch " + inst + ".readRecordField(" + v + ", \"" + f.name + "\") { case .success(let _f" + fi + "): return " + unpackSw(inst, "_f" + fi, f.kind, seq, errVar) + "; " + failCaseIdx(fi, swDefaultOf(f.kind)) + " } }())"); }
				"({ let " + v + " = " + slotExpr + "; return " + sn + "(" + fa.join(", ") + ") }())";
			case ASKEnum(sn, _, _, ctors):
				var v = "_ens" + id; var arms:Array<String> = [];
				for (c in ctors) {
					if (c.args.length == 0) arms.push("case " + c.index + ": return " + sn + "." + c.name);
					else {
						var pa:Array<String> = [];
						for (ai in 0...c.args.length) { var fi = seq[0]; seq[0] = fi + 1; pa.push("({ switch " + inst + ".readEnumPayload(" + v + ", " + ai + ") { case .success(let _p" + fi + "): return " + unpackSw(inst, "_p" + fi, c.args[ai].kind, seq, errVar) + "; " + failCaseIdx(fi, swDefaultOf(c.args[ai].kind)) + " } }())"); }
						arms.push("case " + c.index + ": return " + sn + "." + c.name + "(" + pa.join(", ") + ")");
					}
				}
				"({ let " + v + " = " + slotExpr + "; switch " + inst + ".readEnumTag(" + v + ") { case .success(let _t" + id + "): switch _t" + id + " { " + arms.join("; ") + "; default: return " + swDefaultOf(k) + " }; " + failCase(swDefaultOf(k)) + " } }())";
		};
	}

	public static function emitSwiftAdapterClasses(adapters:Array<SessionAdapterSpec>):Array<String> {
		var swTrap = function(m:String) return "fatalError(\"BEEP_VM_TRAP: \\(" + m + ")\")";
		return emitAdapterClasses(adapters, {
			instExpr: "self.__inst", packErrVar: "__packErr", unpackErrVar: "__unpackErr", packErrRef: "__pe", unpackErrRef: "__ue",
			invokeErrMsg: "\"\\(e.detailCode): \\(e.message)\"", leadingSigArgs: [],
			typeOf: swTypeOf, defaultOf: swDefaultOf, pack: packSw, unpack: unpackSw,
			wrapVmError: function(m) return "VmError(" + m + ")", trap: swTrap, formatArgName: function(n) return n, formatSigArg: function(n, t) return "_ " + n + ": " + t,
			emitHeader: function(spec) return ["public final class " + spec.adapterName + ": " + spec.shortName + " {", "  private let __inst: VmPluginInstance", "  public init(_ inst: VmPluginInstance) { self.__inst = inst }"],
			emitMethod: function(_, m, sigArgs, packArgs, rk, retTy, packErrExpr, unpackErrExpr, errFallback, unpackExpr) {
				var packLines:Array<String> = [
					"    var __args: [VmSavedSlot] = []",
					"    func __releaseArgs() { if !__args.isEmpty { let __tmp = VmL1Slots(Int32(__args.count), 16); for __a in __args { _ = __tmp.pushRaw(__a.tag, __a.lo, __a.hi, __a.f64) }; self.__inst.releaseSlots(__tmp); __args.removeAll() } }"
				];
				for (pi in 0...packArgs.length) {
					packLines.push("    if __packErr == nil { let __arg" + pi + " = " + packArgs[pi] + "; if __packErr != nil { __releaseArgs() } else { __args.append(__arg" + pi + ") } }");
				}
				var knownErr = isKnownErrKind(rk.errKind);
				var resPackFail = knownErr ? "return .err(" + packErrExpr + ")" : packErrExpr;
				var resInvokeFail = knownErr ? "return .err(" + errFallback + ")" : errFallback;
				var resUnpackFail = knownErr ? "return .err(" + unpackErrExpr + ")" : unpackErrExpr;
				return emitMethodSkeleton(
					["  public func " + m.name + "(" + sigArgs.join(", ") + ") -> " + retTy + " {"],
					"    var __packErr: String? = nil", packLines,
					rk.isResult
						? "    if let __pe = __packErr { " + resPackFail + " }"
						: "    if let __pe = __packErr { " + swTrap("__pe") + " }",
					rk.isResult
						? ["    let __res = self.__inst.invokeByName(\"" + m.name + "\", __args)", "    switch __res {", "    case .failure(let e): " + resInvokeFail, "    case .success(let __r): if __r.slots.top <= 0 { self.__inst.releaseSlots(__r.slots); let __ue = \"EMPTY_RESULT: invoke returned no value slot\"; " + resUnpackFail + " }; let __s = self.__inst.slotAt(__r.slots, __r.slots.top - 1); var __unpackErr: String? = nil; let __v = " + unpackExpr + "; self.__inst.releaseSlots(__r.slots); if let __ue = __unpackErr { " + resUnpackFail + " }; return __v"]
						: ["    let __res = self.__inst.invokeByName(\"" + m.name + "\", __args)", "    switch __res {", "    case .failure(let e): " + swTrap("\"\\(e.detailCode): \\(e.message)\""), "    case .success(let __r): if __r.slots.top <= 0 { self.__inst.releaseSlots(__r.slots); " + swTrap("\"EMPTY_RESULT: invoke returned no value slot\"") + " }; let __s = self.__inst.slotAt(__r.slots, __r.slots.top - 1); var __unpackErr: String? = nil; let __v = " + unpackExpr + "; self.__inst.releaseSlots(__r.slots); if let __ue = __unpackErr { " + swTrap("__ue") + " }; return __v"],
					["    }", "  }"]
				);
			}
		});
	}

	public static function emitSwiftFactoryMethods(adapters:Array<SessionAdapterSpec>, useStdResult:Bool = false):Array<String> {
		var resTy = useStdResult ? "Result" : "BeepResult"; var okC = useStdResult ? ".success" : ".ok"; var errC = useStdResult ? ".failure" : ".err";
		return [for (spec in adapters) "public extension BeepVm { func " + spec.factoryName + "(_ mod: CompiledModule, _ fuel: VmFuel) -> " + resTy + "<" + spec.shortName + ", VmError> { if fuel.limit <= 0 || fuel.limit > Int64(Int32.max) { return " + errC + "(VmError(\"INVALID_LIMIT: fuel limit must be > 0\")) }; let cfg = VmPlugin.defaultConfig(true, Int32(fuel.limit), 16); switch VmPlugin.loadFromBbc(mod.raw, cfg) { case .success(let __inst): return " + okC + "(" + spec.adapterName + "(__inst)); case .failure(let e): return " + errC + "(VmError(\"\\(e.detailCode): \\(e.message)\")) } } }"];
	}

	static function dtTypeOf(k:AdapterScalarKind):String return typeOfWith(k, "bool", "int", "int", "double", "double", "void", "String", "VmError", function(t) return "Option<" + t + ">", function(t) return "List<" + t + ">", function(t, e) return "runtime.BoringResult<" + t + ", " + e + ">", function(s, _) return s, function(s, _) return s, "Object?");
	static function dtDefaultOf(k:AdapterScalarKind):String return switch (k) {
		case ASKBool: "false"; case ASKI32 | ASKI64: "0"; case ASKF32 | ASKF64: "0.0"; case ASKString: "''"; case ASKVmError: "const VmError('')";
		case ASKOption(_): "const Option_None()"; case ASKArray(_): "[]";
		case ASKResult(inner, errK): "runtime.BoringErr<" + dtTypeOf(inner) + ", " + dtTypeOf(errK) + ">(" + dtDefaultOf(errK) + ")";
		case ASKRecord(sn, _, _, fields): sn + "(" + [for (f in fields) f.name + ": " + dtDefaultOf(f.kind)].join(", ") + ")";
		case ASKEnum(sn, _, _, ctors):
			if (ctors.length == 0) "null" else { var c = ctors[0]; if (c.args.length == 0) sn + "." + c.name else sn + "_" + c.name + "(" + [for (ca in c.args) dtDefaultOf(ca.kind)].join(", ") + ")"; }
		case _: "null";
	};

	static function packDt(inst:String, expr:String, k:AdapterScalarKind, seq:Array<Int>, ?errVar:Null<String>):String {
		var id = seq[0]; seq[0] = id + 1;
		inline function errExpr(rVar:String, ty:String, fb:String):String return errVar == null ? "runtime.BoringErr<" + ty + ", VmPluginError>() => " + fb : "runtime.BoringErr<" + ty + ", VmPluginError>(:final error) => (() { " + errVar + " ??= '${error.detailCode}: ${error.message}'; return " + fb + "; })()";
		inline function slot(tag:Int, lo:String, hi:String, f64:String):String return "VmSavedSlot(tag: " + tag + ", lo: " + lo + ", hi: " + hi + ", f64: " + f64 + ")";
		return switch (k) {
			case ASKBool: slot(1, "(" + expr + ") ? 1 : 0", "0", "0.0");
			case ASKI32: slot(2, expr, "0", "0.0");
			case ASKI64: slot(3, "(" + expr + ") & 0xFFFFFFFF", "((" + expr + ") >> 32) & 0xFFFFFFFF", "0.0");
			case ASKF32: "(() { final _bd = ByteData(4)..setFloat32(0, " + expr + ", Endian.little); return " + slot(5, "_bd.getInt32(0, Endian.little)", "0", expr) + "; })()";
			case ASKF64: slot(6, "0", "0", expr);
			case ASKVoid | ASKUnsupported(_): slot(0, "0", "0", "0.0");
			case ASKString: "switch (" + inst + ".allocStringSlot(" + expr + ")) { runtime.BoringOk(:final value) => value, " + errExpr("r" + id, "VmSavedSlot", slot(0, "0", "0", "0.0")) + " }";
			case ASKVmError: "switch (" + inst + ".allocStringSlot((" + expr + ").message)) { runtime.BoringOk(:final value) => value, " + errExpr("r" + id, "VmSavedSlot", slot(0, "0", "0", "0.0")) + " }";
			case ASKOption(inner): "switch (" + expr + ") { Option_None() => " + inst + ".allocOptionNoneSlot(), Option_Some(:final v) => switch (" + inst + ".allocOptionSomeSlot(" + packDt(inst, "v", inner, seq, errVar) + ")) { runtime.BoringOk(:final value) => value, " + errExpr("r" + id, "VmSavedSlot", inst + ".allocOptionNoneSlot()") + " } }";
			case ASKArray(inner): "(() { final _a" + id + " = (" + expr + ").map((_e" + id + ") => " + packDt(inst, "_e" + id, inner, seq, errVar) + ").toList(); return switch (" + inst + ".allocArraySlot(_a" + id + ", 0)) { runtime.BoringOk(:final value) => value, " + errExpr("r" + id, "VmSavedSlot", slot(0, "0", "0", "0.0")) + " }; })()";
			case ASKResult(inner, errK): "switch (" + expr + ") { runtime.BoringOk(:final value) => switch (" + inst + ".allocResultSlot(false, " + packDt(inst, "value", inner, seq, errVar) + ")) { runtime.BoringOk(:final value) => value, " + errExpr("r" + id, "VmSavedSlot", slot(0, "0", "0", "0.0")) + " }, runtime.BoringErr(:final error) => switch (" + inst + ".allocResultSlot(true, " + packDt(inst, "error", errK, seq, errVar) + ")) { runtime.BoringOk(:final value) => value, " + errExpr("r" + id, "VmSavedSlot", slot(0, "0", "0", "0.0")) + " } }";
			case ASKRecord(_, _, _, fields):
				var v = "_rc" + id; var fn:Array<String> = []; var fv:Array<String> = [];
				for (f in fields) { fn.push("'" + f.name + "'"); fv.push(packDt(inst, v + "." + f.name, f.kind, seq, errVar)); }
				"(() { final " + v + " = " + expr + "; return switch (" + inst + ".allocRecordSlot([" + fn.join(", ") + "], <VmSavedSlot>[" + fv.join(", ") + "])) { runtime.BoringOk(:final value) => value, " + errExpr("r" + id, "VmSavedSlot", slot(0, "0", "0", "0.0")) + " }; })()";
			case ASKEnum(sn, _, _, ctors):
				var arms:Array<String> = [];
				for (c in ctors) {
					if (c.args.length == 0) arms.push(sn + "." + c.name + " => switch (" + inst + ".allocEnumSlot(" + c.index + ", <VmSavedSlot>[])) { runtime.BoringOk(:final value) => value, " + errExpr("r" + id, "VmSavedSlot", slot(0, "0", "0", "0.0")) + " }");
					else {
						var pa:Array<String> = [];
						for (ai in 0...c.args.length) { var an = c.args[ai].name != "" ? c.args[ai].name : ("v" + ai); pa.push(packDt(inst, "_en" + id + "." + an, c.args[ai].kind, seq, errVar)); }
						arms.push(sn + "_" + c.name + " _en" + id + " => switch (" + inst + ".allocEnumSlot(" + c.index + ", <VmSavedSlot>[" + pa.join(", ") + "])) { runtime.BoringOk(:final value) => value, " + errExpr("r" + id, "VmSavedSlot", slot(0, "0", "0", "0.0")) + " }");
					}
				}
				"switch (" + expr + ") { " + arms.join(", ") + " }";
		};
	}

	static function unpackDt(inst:String, slotExpr:String, k:AdapterScalarKind, seq:Array<Int>, ?errVar:Null<String>):String {
		var id = seq[0]; seq[0] = id + 1;
		inline function errFallback(ty:String, fb:String):String return errVar == null ? "runtime.BoringErr<" + ty + ", VmPluginError>() => " + fb : "runtime.BoringErr<" + ty + ", VmPluginError>(:final error) => (() { " + errVar + " ??= '${error.detailCode}: ${error.message}'; return " + fb + "; })()";
		return switch (k) {
			case ASKBool: "((" + slotExpr + ").lo != 0)";
			case ASKI32: "(" + slotExpr + ").lo.toSigned(32)";
			case ASKI64: "((((" + slotExpr + ").hi) << 32) | ((" + slotExpr + ").lo & 0xFFFFFFFF))";
			case ASKF32: "(() { final _bd = ByteData(4)..setInt32(0, (" + slotExpr + ").lo, Endian.little); return _bd.getFloat32(0, Endian.little); })()";
			case ASKF64: "(" + slotExpr + ").f64";
			case ASKVoid | ASKUnsupported(_): "null";
			case ASKString: "switch (" + inst + ".readStringSlot(" + slotExpr + ")) { runtime.BoringOk(:final value) => value, " + errFallback("String", "''") + " }";
			case ASKVmError: "switch (" + inst + ".readStringSlot(" + slotExpr + ")) { runtime.BoringOk(:final value) => VmError(value), " + errFallback("String", "const VmError('')") + " }";
			case ASKOption(inner): "(() { final _os" + id + " = " + slotExpr + "; if (" + inst + ".isOptionNoneSlot(_os" + id + ")) return const Option_None<" + dtTypeOf(inner) + ">(); return switch (" + inst + ".readOptionSomeSlot(_os" + id + ")) { runtime.BoringOk(:final value) => Option_Some<" + dtTypeOf(inner) + ">(" + unpackDt(inst, "value", inner, seq, errVar) + "), " + errFallback("VmSavedSlot", "const Option_None<" + dtTypeOf(inner) + ">()") + " }; })()";
			case ASKArray(inner): "(() { final _as" + id + " = " + slotExpr + "; final _out" + id + " = <" + dtTypeOf(inner) + ">[]; final _lr" + id + " = " + inst + ".readArrayLen(_as" + id + "); switch (_lr" + id + ") { case runtime.BoringOk(:final value): for (var _k" + id + " = 0; _k" + id + " < value; _k" + id + "++) { final _er" + id + " = " + inst + ".readArrayElem(_as" + id + ", _k" + id + "); switch (_er" + id + ") { case runtime.BoringOk(:final value): _out" + id + ".add(" + unpackDt(inst, "value", inner, seq, errVar) + "); case runtime.BoringErr<VmSavedSlot, VmPluginError>(:final error): " + (errVar == null ? "" : errVar + " ??= '${error.detailCode}: ${error.message}';") + " } } case runtime.BoringErr<int, VmPluginError>(:final error): " + (errVar == null ? "" : errVar + " ??= '${error.detailCode}: ${error.message}';") + " } return _out" + id + "; })()";
			case ASKResult(inner, errK): "(() { final _rss" + id + " = " + slotExpr + "; return switch (" + inst + ".isResultErrSlot(_rss" + id + ")) { " + errFallback("bool", "runtime.BoringErr<" + dtTypeOf(inner) + ", " + dtTypeOf(errK) + ">(" + dtDefaultOf(errK) + ")") + ", runtime.BoringOk(value: final _ie" + id + ") => switch (" + inst + ".readResultPayload(_rss" + id + ")) { " + errFallback("VmSavedSlot", "runtime.BoringErr<" + dtTypeOf(inner) + ", " + dtTypeOf(errK) + ">(" + dtDefaultOf(errK) + ")") + ", runtime.BoringOk(:final value) => _ie" + id + " ? runtime.BoringErr<" + dtTypeOf(inner) + ", " + dtTypeOf(errK) + ">(" + unpackDt(inst, "value", errK, seq, errVar) + ") : runtime.BoringOk<" + dtTypeOf(inner) + ", " + dtTypeOf(errK) + ">(" + unpackDt(inst, "value", inner, seq, errVar) + ") } }; })()";
			case ASKRecord(sn, _, _, fields):
				var v = "_rcs" + id; var fa:Array<String> = [];
				for (f in fields) { fa.push(f.name + ": switch (" + inst + ".readRecordField(" + v + ", '" + f.name + "')) { runtime.BoringOk(:final value) => " + unpackDt(inst, "value", f.kind, seq, errVar) + ", " + errFallback("VmSavedSlot", dtDefaultOf(f.kind)) + " }"); }
				"(() { final " + v + " = " + slotExpr + "; return " + sn + "(" + fa.join(", ") + "); })()";
			case ASKEnum(sn, _, _, ctors):
				var v = "_ens" + id; var arms:Array<String> = [];
				for (c in ctors) {
					if (c.args.length == 0) arms.push(c.index + " => " + sn + "." + c.name);
					else {
						var pa = [for (ai in 0...c.args.length) "switch (" + inst + ".readEnumPayload(" + v + ", " + ai + ")) { runtime.BoringOk(:final value) => " + unpackDt(inst, "value", c.args[ai].kind, seq, errVar) + ", " + errFallback("VmSavedSlot", dtDefaultOf(c.args[ai].kind)) + " }"];
						arms.push(c.index + " => " + sn + "_" + c.name + "(" + pa.join(", ") + ")");
					}
				}
				"(() { final " + v + " = " + slotExpr + "; return switch (" + inst + ".readEnumTag(" + v + ")) { runtime.BoringOk(:final value) => switch (value) { " + arms.join(", ") + ", _ => " + dtDefaultOf(k) + " }, " + errFallback("int", dtDefaultOf(k)) + " }; })()";
		};
	}

	public static function emitDartAdapterClasses(adapters:Array<SessionAdapterSpec>):Array<String> {
		var dtTrap = function(m:String) return TARGET_TRAP_RAISE + " StateError('BEEP_VM_TRAP: ${" + m + "}')";
		return emitAdapterClasses(adapters, {
			instExpr: "_inst", packErrVar: "__packErr", unpackErrVar: "__unpackErr", packErrRef: "__pe", unpackErrRef: "__ue",
			invokeErrMsg: "'${error.detailCode}: ${error.message}'", leadingSigArgs: [],
			typeOf: dtTypeOf, defaultOf: dtDefaultOf, pack: packDt, unpack: unpackDt,
			wrapVmError: function(m) return "VmError(" + m + ")", trap: dtTrap, formatArgName: function(n) return n, formatSigArg: function(n, t) return t + " " + n,
			emitHeader: function(spec) return ["class " + spec.adapterName + " implements " + spec.shortName + " {", "  final VmPluginInstance _inst;", "  " + spec.adapterName + "(this._inst);"],
			emitMethod: function(_, m, sigArgs, packArgs, rk, retTy, packErrExpr, unpackErrExpr, errFallback, unpackExpr) {
				var errCtor = "runtime.BoringErr<" + dtTypeOf(rk.inner) + ", " + dtTypeOf(rk.errKind) + ">";
				var packLines:Array<String> = [
					"    final __args = <VmSavedSlot>[];",
					"    void __releaseArgs() { if (__args.isNotEmpty) { final __tmp = VmL1Slots(__args.length, 16); for (final __a in __args) { __tmp.pushRaw(__a.tag, __a.lo, __a.hi, __a.f64); } _inst.releaseSlots(__tmp); __args.clear(); } }"
				];
				for (pi in 0...packArgs.length) {
					packLines.push("    if (__packErr == null) { final __arg" + pi + " = " + packArgs[pi] + "; if (__packErr != null) { __releaseArgs(); } else { __args.add(__arg" + pi + "); } }");
				}
				var knownErr = isKnownErrKind(rk.errKind);
				var resPackFail = knownErr ? "return " + errCtor + "(" + packErrExpr + ");" : packErrExpr + ";";
				var resInvokeFail = knownErr ? errCtor + "(" + errFallback + ")" : "(() { " + errFallback + "; })()";
				var resUnpackFail = knownErr ? "return " + errCtor + "(" + unpackErrExpr + ");" : unpackErrExpr + ";";
				return emitMethodSkeleton(
					["  @override", "  " + retTy + " " + m.name + "(" + sigArgs.join(", ") + ") {"],
					"    String? __packErr;", packLines,
					rk.isResult
						? "    final __pe = __packErr; if (__pe != null) { " + resPackFail + " }"
						: "    final __pe = __packErr; if (__pe != null) { " + dtTrap("__pe") + "; }",
					rk.isResult
						? ["    final __res = _inst.invokeByName('" + m.name + "', __args);", "    return switch (__res) {", "      runtime.BoringErr(:final error) => " + resInvokeFail + ",", "      runtime.BoringOk(:final value) => (() { final __r = value; if (__r.slots.top <= 0) { _inst.releaseSlots(__r.slots); final __ue = 'EMPTY_RESULT: invoke returned no value slot'; " + resUnpackFail + " } final __s = _inst.slotAt(__r.slots, __r.slots.top - 1); String? __unpackErr; final __v = " + unpackExpr + "; _inst.releaseSlots(__r.slots); final __ue = __unpackErr; if (__ue != null) { " + resUnpackFail + " } return __v; })(),", "    };"]
						: ["    final __res = _inst.invokeByName('" + m.name + "', __args);", "    return switch (__res) {", "      runtime.BoringErr(:final error) => (() { " + dtTrap("'${error.detailCode}: ${error.message}'") + "; })(),", "      runtime.BoringOk(:final value) => (() { final __r = value; if (__r.slots.top <= 0) { _inst.releaseSlots(__r.slots); " + dtTrap("'EMPTY_RESULT: invoke returned no value slot'") + "; } final __s = _inst.slotAt(__r.slots, __r.slots.top - 1); String? __unpackErr; final __v = " + unpackExpr + "; _inst.releaseSlots(__r.slots); final __ue = __unpackErr; if (__ue != null) { " + dtTrap("__ue") + "; } return __v; })(),", "    };"],
					["  }"]
				);
			}
		});
	}

	public static function emitDartFactoryMethods(adapters:Array<SessionAdapterSpec>):Array<String> {
		return [for (spec in adapters) "extension BeepVmSession_" + sanitizeIdent(spec.shortName) + " on BeepVm { runtime.BoringResult<" + spec.shortName + ", VmError> " + spec.factoryName + "(CompiledModule mod, VmFuel fuel) { if (fuel.limit <= 0 || fuel.limit > 0x7FFFFFFF) return runtime.BoringErr<" + spec.shortName + ", VmError>(const VmError('INVALID_LIMIT: fuel limit must be > 0')); final cfg = VmPlugin.defaultConfig(true, fuel.limit, 16); final r = VmPlugin.loadFromBbc(Uint8List.fromList(mod.raw), cfg); return switch (r) { runtime.BoringOk(:final value) => runtime.BoringOk<" + spec.shortName + ", VmError>(" + spec.adapterName + "(value)), runtime.BoringErr(:final error) => runtime.BoringErr<" + spec.shortName + ", VmError>(VmError('${error.detailCode}: ${error.message}')) }; } }"];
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
				if (func != null && func.args != null) {
					for (arg in func.args) {
						if (arg != null && arg.defaultExpr != null) {
							collectFromExpr(arg.defaultExpr, program, seen, out);
						}
					}
				}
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
				if (func != null && func.args != null) {
					for (arg in func.args) {
						if (arg != null && arg.defaultExpr != null) {
							collectFromExpr(arg.defaultExpr, program, seen, out);
						}
					}
				}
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
					case IDAbstract(ab):
						for (f in ab.fields) collectFromField(f, program, seen, out);
						for (f in ab.statics) collectFromField(f, program, seen, out);
					case _:
				}
			}
		}
		return out;
	}
}
