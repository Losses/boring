package typer;

import std.HashMap;
import typer.Ast.FileAst;
import typer.Ast.ImportMode;
import typer.Source.Span;
import typer.TypedAst.TypedClassDecl;
import typer.TypedAst.TypedVar;
import typer.Types.FloatRole;
import typer.Types.MonoVar;
import typer.Types.Ty;
import typer.Types.TypeParamInfo;

/**
 * Single lexical block scope mapping variable names to TypedVar bindings.
 */
class ScopeFrame {
	public final parent:Null<ScopeFrame>;
	public final locals:HashMap<String, TypedVar>;
	public final isFunctionBoundary:Bool;

	public function new(parent:Null<ScopeFrame>, isFunctionBoundary:Bool) {
		this.parent = parent;
		this.locals = new HashMap<String, TypedVar>();
		this.isFunctionBoundary = isFunctionBoundary;
	}
}

/**
 * Per-module import, alias, wildcard, using, and local-type resolution table.
 */
class ModuleImports {
	public final modulePath:String;
	public final pack:Array<String>;
	public final directTypes:HashMap<String, String>;
	public final wildcardPacks:Array<String>;
	public final wildcardModules:Array<String>;
	public final usings:Array<String>;
	public final localTypes:HashMap<String, String>;
	public final localEnumCtors:HashMap<String, String>;

	public function new(modulePath:String, pack:Array<String>) {
		this.modulePath = modulePath;
		this.pack = pack.copy();
		this.directTypes = new HashMap<String, String>();
		this.wildcardPacks = [];
		this.wildcardModules = [];
		this.usings = [];
		this.localTypes = new HashMap<String, String>();
		this.localEnumCtors = new HashMap<String, String>();
	}

	public function populateFromAst(ast:FileAst):Void {
		var i = 0;
		while (i < ast.imports.length) {
			var imp = ast.imports[i];
			if (imp.path.length > 0) {
				var joined = imp.path.join(".");
				switch (imp.mode) {
					case IMNormal:
						var shortName = imp.path[imp.path.length - 1];
						this.directTypes.set(shortName, joined);
					case IMAlias(alias):
						this.directTypes.set(alias, joined);
					case IMAll:
						this.wildcardPacks.push(joined);
						this.wildcardModules.push(joined);
				}
			}
			i = i + 1;
		}
		var u = 0;
		while (u < ast.usings.length) {
			var us = ast.usings[u];
			if (us.path.length > 0) {
				this.usings.push(us.path.join("."));
			}
			u = u + 1;
		}
	}
}

/**
 * Manages lexical scopes, monotonic TVar/MonoVar/TypeParam IDs,
 * module import tables, and current typing context (class, method,
 * expected return type, static flag, loop/try depth).
 */
class Scope {
	var nextVarId:Int;
	var nextMonoId:Int;
	var nextOwnerId:Int;

	var frame:Null<ScopeFrame>;
	var typeParamStack:Array<HashMap<String, Ty>>;
	var typeParamIdStack:Array<Array<Int>>;
	var returnStack:Array<Ty>;
	var classStack:Array<Null<TypedClassDecl>>;
	var staticStack:Array<Bool>;
	var loopDepth:Int;
	var tryDepth:Int;

	public var currentImports:Null<ModuleImports>;

	public function new() {
		this.nextVarId = 1;
		this.nextMonoId = 1;
		this.nextOwnerId = 1000;
		this.frame = null;
		this.typeParamStack = [];
		this.typeParamIdStack = [];
		this.returnStack = [];
		this.classStack = [];
		this.staticStack = [];
		this.loopDepth = 0;
		this.tryDepth = 0;
		this.currentImports = null;
	}

	public function allocVarId():Int {
		var id = this.nextVarId;
		this.nextVarId = this.nextVarId + 1;
		return id;
	}

	public function allocOwnerId():Int {
		var id = this.nextOwnerId;
		this.nextOwnerId = this.nextOwnerId + 1;
		return id;
	}

	public function allocMono():Ty {
		var id = this.nextMonoId;
		this.nextMonoId = this.nextMonoId + 1;
		return Ty.TyMono(new MonoVar(id));
	}

	public function allocVar(name:String, ty:Ty, isMutable:Bool, floatRole:FloatRole, span:Span):TypedVar {
		return {
			id: allocVarId(),
			name: name,
			ty: ty,
			isMutable: isMutable,
			isInout: false,
			isCaptured: false,
			floatRole: floatRole,
			span: span,
			defaultExpr: null
		};
	}

	public function pushBlock():Void {
		this.frame = new ScopeFrame(this.frame, false);
	}

	public function pushFunction():Void {
		this.frame = new ScopeFrame(this.frame, true);
	}

	public function popScope():Void {
		if (this.frame != null) {
			this.frame = this.frame.parent;
		}
	}

	public function defineLocal(v:TypedVar):Void {
		if (this.frame != null) {
			this.frame.locals.set(v.name, v);
		}
	}

	public function lookupLocal(name:String):Null<TypedVar> {
		var cur = this.frame;
		var crossedFunction = false;
		while (cur != null) {
			var found = cur.locals.get(name);
			if (found != null) {
				if (crossedFunction) {
					found.isCaptured = true;
				}
				return found;
			}
			if (cur.isFunctionBoundary) {
				crossedFunction = true;
			}
			cur = cur.parent;
		}
		return null;
	}

	public function pushTypeParams(params:Array<TypeParamInfo>):Void {
		var map = new HashMap<String, Ty>();
		var i = 0;
		while (i < params.length) {
			var p = params[i];
			map.set(p.name, Ty.TyParam(p));
			i = i + 1;
		}
		this.typeParamStack.push(map);
		var ids:Array<Int> = [];
		i = 0;
		while (i < params.length) {
			ids.push(params[i].ownerId);
			i = i + 1;
		}
		this.typeParamIdStack.push(ids);
	}

	public function popTypeParams():Void {
		if (this.typeParamStack.length > 0) {
			this.typeParamStack.pop();
		}
		if (this.typeParamIdStack.length > 0) {
			this.typeParamIdStack.pop();
		}
	}

	public function lookupTypeParam(name:String):Null<Ty> {
		var i = this.typeParamStack.length - 1;
		while (i >= 0) {
			var found = this.typeParamStack[i].get(name);
			if (found != null) {
				return found;
			}
			i = i - 1;
		}
		return null;
	}

	public function hasActiveTypeParamId(ownerId:Int):Bool {
		var i = this.typeParamIdStack.length - 1;
		while (i >= 0) {
			var ids = this.typeParamIdStack[i];
			var j = 0;
			while (j < ids.length) {
				if (ids[j] == ownerId) {
					return true;
				}
				j = j + 1;
			}
			i = i - 1;
		}
		return false;
	}

	public function pushReturnTy(ty:Ty):Void {
		this.returnStack.push(ty);
	}

	public function popReturnTy():Void {
		if (this.returnStack.length > 0) {
			this.returnStack.pop();
		}
	}

	public function currentReturnTy():Null<Ty> {
		if (this.returnStack.length == 0) {
			return null;
		}
		return this.returnStack[this.returnStack.length - 1];
	}

	public function pushClass(cls:Null<TypedClassDecl>):Void {
		this.classStack.push(cls);
	}

	public function popClass():Void {
		if (this.classStack.length > 0) {
			this.classStack.pop();
		}
	}

	public function currentClass():Null<TypedClassDecl> {
		if (this.classStack.length == 0) {
			return null;
		}
		return this.classStack[this.classStack.length - 1];
	}

	public function pushStatic(isStatic:Bool):Void {
		this.staticStack.push(isStatic);
	}

	public function popStatic():Void {
		if (this.staticStack.length > 0) {
			this.staticStack.pop();
		}
	}

	public function inStatic():Bool {
		if (this.staticStack.length == 0) {
			return true;
		}
		return this.staticStack[this.staticStack.length - 1];
	}

	public function enterLoop():Void {
		this.loopDepth = this.loopDepth + 1;
	}

	public function exitLoop():Void {
		if (this.loopDepth > 0) {
			this.loopDepth = this.loopDepth - 1;
		}
	}

	public function inLoop():Bool {
		return this.loopDepth > 0;
	}

	public function enterTry():Void {
		this.tryDepth = this.tryDepth + 1;
	}

	public function exitTry():Void {
		if (this.tryDepth > 0) {
			this.tryDepth = this.tryDepth - 1;
		}
	}

	public function inTry():Bool {
		return this.tryDepth > 0;
	}
}
