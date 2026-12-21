package brbr.targets.rust;

import bir.IrAst.IrSpan;
import brbr.pipeline.CompileContext;
import brbr.targets.rust.RustSymbols.SymbolRef;

/**
 * Three-state resolution of a function's error domain.
 *
 * Fallible names the error enum or union the function can throw;
 * Infallible marks a function the fallibility scan proved cannot throw;
 * Unknown marks a function whose domain is not registered in this
 * compilation scope, which consumers must reject with a scope diagnostic.
 */
enum ErrorDomain {
	Fallible(ref:SymbolRef);
	Infallible;
	Unknown;
}

typedef ErrorDomainEntry = {
	funcKey:String,
	ref:SymbolRef
}

/**
 * Instance-based lookup registry for function error domains.
 *
 * Pure Boring migration of `rustcompiler/ErrorDomainRegistry.hx`
 * using typed Arrays and `CompileContext`.
 */
class ErrorDomainRegistry {
	final fallibleEntries:Array<ErrorDomainEntry>;
	final knownKeys:Array<String>;

	public function new() {
		this.fallibleEntries = [];
		this.knownKeys = [];
	}

	public function clear():Void {
		while (fallibleEntries.length > 0) {
			fallibleEntries.pop();
		}
		while (knownKeys.length > 0) {
			knownKeys.pop();
		}
	}

	public function registerFallible(funcKey:String, ref:SymbolRef):Void {
		registerKnown(funcKey);
		var i = 0;
		while (i < fallibleEntries.length) {
			if (fallibleEntries[i].funcKey == funcKey) {
				fallibleEntries[i].ref = ref;
				return;
			}
			i = i + 1;
		}
		fallibleEntries.push({funcKey: funcKey, ref: ref});
	}

	public function registerInfallible(funcKey:String):Void {
		registerKnown(funcKey);
		var i = 0;
		while (i < fallibleEntries.length) {
			if (fallibleEntries[i].funcKey == funcKey) {
				fallibleEntries.splice(i, 1);
				return;
			}
			i = i + 1;
		}
	}

	function registerKnown(funcKey:String):Void {
		if (knownKeys.indexOf(funcKey) < 0) {
			knownKeys.push(funcKey);
		}
	}

	/** Resolve a funcKey to its three-state error domain. */
	public function lookup(funcKey:String):ErrorDomain {
		var i = 0;
		while (i < fallibleEntries.length) {
			if (fallibleEntries[i].funcKey == funcKey) {
				return Fallible(fallibleEntries[i].ref);
			}
			i = i + 1;
		}
		if (knownKeys.indexOf(funcKey) >= 0) {
			return Infallible;
		}
		return Unknown;
	}

	/** True when the domain is fallible; records a scope diagnostic on Unknown. */
	public function isFallible(funcKey:String, ctx:CompileContext, ?span:IrSpan):Bool {
		return switch (lookup(funcKey)) {
			case Fallible(_): true;
			case Infallible: false;
			case Unknown:
				fault(funcKey, ctx, span);
				false;
		};
	}

	/** The error enum/union a fallible function throws, or null. */
	public function errorRef(funcKey:String, ctx:CompileContext, ?span:IrSpan):Null<SymbolRef> {
		return switch (lookup(funcKey)) {
			case Fallible(ref): ref;
			case Infallible: null;
			case Unknown:
				fault(funcKey, ctx, span);
				null;
		};
	}

	static function fault(funcKey:String, ctx:CompileContext, ?span:IrSpan):Void {
		ctx.error("`" + funcKey + "` error domain is not emitted in this compilation scope", span);
	}
}
