package brbr.targets.kotlin;

import bir.IrAst.IrExpr;
import bir.IrTypes.IrType;

/** Which kind of member one prepared body lowers. */
enum KotlinBodyContext {
	FunctionBody;
	ConstructorBody;
	NestedBody;
}

/** The target declaration storage one local binding was given. */
typedef KotlinDeclarationStorage = {
	final binding:Int;
	/** A null literal initialized a reference-typed binding. */
	final nullInitialized:Bool;
	/** A `Null<T>` initializer, so the declaration keeps a nullable type. */
	final declaredNullableInit:Bool;
	/** The initializer renders a nullable Kotlin value. */
	final rendersNullable:Bool;
	/** The declaration extracts the null-typed initializer once. */
	final extractsAtDecl:Bool;
	/** A non-null-typed initializer that still renders nullable. */
	final extractRenderedNullable:Bool;
	/** A null-initialized family binding that extracts at its declaration. */
	final nullInitExtract:Bool;
	/** The initializer's Haxe type is itself `Null<T>`. */
	final initNullType:Bool;
}

typedef IntStringEntry = {
	key:Int,
	value:String
}

typedef StringIntEntry = {
	key:String,
	value:Int
}

typedef StringPairMapEntry = {
	key:String,
	value:String
}

/**
 * Per-body mutable emitter state using typed Arrays.
 */
class KotlinEmitterState {
	public final usedNames:Array<String>;
	public final localNames:Array<IntStringEntry>;
	public final emittedLocalNames:Array<StringIntEntry>;
	public final nonNullFields:Array<String>;
	public final extractedLocals:Array<Int>;
	public final extractedFields:Array<String>;
	public final assignedNonNullLocals:Array<Int>;
	public final floatRenderedBinops:Array<String>;
	public final enumVariants:Array<IntStringEntry>;
	public final enumVariantExpressions:Array<StringPairMapEntry>;

	public function new() {
		this.usedNames = [];
		this.localNames = [];
		this.emittedLocalNames = [];
		this.nonNullFields = [];
		this.extractedLocals = [];
		this.extractedFields = [];
		this.assignedNonNullLocals = [];
		this.floatRenderedBinops = [];
		this.enumVariants = [];
		this.enumVariantExpressions = [];
	}

	public function setLocalName(id:Int, name:String):Void {
		var i = 0;
		while (i < localNames.length) {
			if (localNames[i].key == id) {
				localNames[i].value = name;
				return;
			}
			i = i + 1;
		}
		localNames.push({key: id, value: name});
	}

	public function getLocalName(id:Int):Null<String> {
		var i = 0;
		while (i < localNames.length) {
			if (localNames[i].key == id) {
				return localNames[i].value;
			}
			i = i + 1;
		}
		return null;
	}

	public function setEmittedLocalName(name:String, id:Int):Void {
		var i = 0;
		while (i < emittedLocalNames.length) {
			if (emittedLocalNames[i].key == name) {
				emittedLocalNames[i].value = id;
				return;
			}
			i = i + 1;
		}
		emittedLocalNames.push({key: name, value: id});
	}

	public function getEmittedLocalName(name:String):Null<Int> {
		var i = 0;
		while (i < emittedLocalNames.length) {
			if (emittedLocalNames[i].key == name) {
				return emittedLocalNames[i].value;
			}
			i = i + 1;
		}
		return null;
	}

	public function setEnumVariant(id:Int, variant:String):Void {
		var i = 0;
		while (i < enumVariants.length) {
			if (enumVariants[i].key == id) {
				enumVariants[i].value = variant;
				return;
			}
			i = i + 1;
		}
		enumVariants.push({key: id, value: variant});
	}

	public function getEnumVariant(id:Int):Null<String> {
		var i = 0;
		while (i < enumVariants.length) {
			if (enumVariants[i].key == id) {
				return enumVariants[i].value;
			}
			i = i + 1;
		}
		return null;
	}

	public function setEnumVariantExpr(key:String, variant:String):Void {
		var i = 0;
		while (i < enumVariantExpressions.length) {
			if (enumVariantExpressions[i].key == key) {
				enumVariantExpressions[i].value = variant;
				return;
			}
			i = i + 1;
		}
		enumVariantExpressions.push({key: key, value: variant});
	}

	public function getEnumVariantExpr(key:String):Null<String> {
		var i = 0;
		while (i < enumVariantExpressions.length) {
			if (enumVariantExpressions[i].key == key) {
				return enumVariantExpressions[i].value;
			}
			i = i + 1;
		}
		return null;
	}
}

/**
 * One prepared Kotlin function body: the normalized root expression,
 * write/closure-capture sets used for Kotlin smart-cast narrowing, and
 * target declaration storage selected before printing.
 *
 * Pure Boring migration of KotlinPreparedFunction: pure BIR inputs,
 * typed Array storage.
 */
class KotlinPreparedFunction {
	/** The normalized root expression this artifact owns. */
	public final root:IrExpr;

	/** Which kind of member this body lowers. */
	public final context:KotlinBodyContext;

	/** Declared return type, or null for a constructor or Void member. */
	public final declaredReturn:Null<IrType>;

	/** Whole-body write set. Conservative input for Kotlin smart-cast narrowing. */
	public final wholeFunctionWrites:Array<Int>;

	/**
	 * Bindings written from inside a nested closure. Kotlin refuses to
	 * smart-cast any local mutated by a capturing closure.
	 */
	public final closureWrites:Array<Int>;

	/** Bindings tested syntactically against null. */
	public final nullTestedBindings:Array<Int>;

	/** Target entry facts: parameters the signature lifted to non-null. */
	public final targetEntryNonNull:Array<Int>;

	/** Declaration storage, recorded by the declaration pass. */
	public final declared:Array<KotlinDeclarationStorage>;

	/** Whether the declaration storage pass has run for this artifact. */
	public var completed:Bool;

	public function new(
		root:IrExpr,
		context:KotlinBodyContext,
		declaredReturn:Null<IrType>,
		wholeFunctionWrites:Array<Int>,
		closureWrites:Array<Int>,
		?nullTestedBindings:Array<Int>
	) {
		this.root = root;
		this.context = context;
		this.declaredReturn = declaredReturn;
		this.wholeFunctionWrites = wholeFunctionWrites;
		this.closureWrites = closureWrites;
		this.nullTestedBindings = nullTestedBindings != null ? nullTestedBindings : [];
		this.targetEntryNonNull = [];
		this.declared = [];
		this.completed = false;
	}

	/**
	 * Whether Kotlin can smart-cast this binding: it must not be written
	 * anywhere in the body or captured/mutated by a nested closure.
	 */
	public function nativePromotable(binding:Int):Bool {
		return wholeFunctionWrites.indexOf(binding) < 0 && closureWrites.indexOf(binding) < 0;
	}

	public function isNullTested(binding:Int):Bool {
		return nullTestedBindings.indexOf(binding) >= 0;
	}

	public function markTargetEntryNonNull(binding:Int):Void {
		if (targetEntryNonNull.indexOf(binding) < 0) {
			targetEntryNonNull.push(binding);
		}
	}

	public function isTargetEntryNonNull(binding:Int):Bool {
		return targetEntryNonNull.indexOf(binding) >= 0;
	}

	public function declaredStorage(binding:Int):Null<KotlinDeclarationStorage> {
		var i = 0;
		while (i < declared.length) {
			if (declared[i].binding == binding) {
				return declared[i];
			}
			i = i + 1;
		}
		return null;
	}

	public function recordStorage(storage:KotlinDeclarationStorage):Void {
		var i = 0;
		while (i < declared.length) {
			if (declared[i].binding == storage.binding) {
				declared[i] = storage;
				return;
			}
			i = i + 1;
		}
		declared.push(storage);
	}
}
