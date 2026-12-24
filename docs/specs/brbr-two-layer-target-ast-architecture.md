# brbr Two-Layer Target AST Architecture Specification

> Status: Architecture design specification (not yet implemented; no `.hx` source files modified)
> Scope: `packages/bir/src/` and `packages/brbr/src/` (covering five backends: Rust, TypeScript, Dart, Kotlin, and Swift)
> Goal: Replace direct target source string concatenation and post-emission `ParenFold` text scanning with a parameterized two-layer target abstract syntax tree (Core Layer plus per-target Dialect `Ext`), paired with a centralized symbol ownership table, a unified module emission planner, and a shared precedence-aware pretty printer.

## 1. Current State Analysis and Root-Cause Inventory

### 1.1 Codebase Size Inventory (`packages/bir/src/` and `packages/brbr/src/`)

The counts below come directly from `find ... -name '*.hx' | xargs wc -l` on the current working tree.

#### `packages/bir/src/` (7 files, 4,960 lines)

| File path | Lines | Responsibility |
| :--- | ---: | :--- |
| `packages/bir/src/bir/BirCodec.hx` | 2,238 | `.bir` binary encoder and decoder |
| `packages/bir/src/bir/BirTests.hx` | 725 | BIR unit tests |
| `packages/bir/src/bir/BirVerify.hx` | 688 | IR structural verification (`BirVerify.verifyProgram`) |
| `packages/bir/src/bir/IrQueries.hx` | 427 | Type following (`follow`) and read-only queries |
| `packages/bir/src/bir/IrTypes.hx` | 350 | `ReprRole`, `FloatRole`, `UseMode`, `CastKind`, `DeclMetaFlags`, `CapFlags`, `BirResult` |
| `packages/bir/src/bir/IrAst.hx` | 284 | `IrBinOp`, `IrUnOp`, `IrClassKind`, `IrTypeDecl`, `IrSpan`, `IrMetaEntry` |
| `packages/bir/src/bir/IrModule.hx` | 248 | `IrProgram`, `IrModule`, and module containers |
| **Total** | **4,960** | |

#### `packages/brbr/src/` (121 files, 102,943 lines)

| Subdirectory / Group | Files | Lines | Share | Key files (lines) |
| :--- | ---: | ---: | ---: | :--- |
| Top-level CLI and tests | 4 | 5,817 | 5.7% | `BrbrCli.hx` (173), `BrbrTests.hx` (691), `BrbrPassesTests.hx` (1,348), `BrbrTsTests.hx` (3,605) |
| `brbr/host/` | 1 | 201 | 0.2% | `HostIo.hx` (201) |
| `brbr/ir/` | 1 | 247 | 0.2% | `IrView.hx` (247) |
| `brbr/passes/` | 11 | 5,203 | 5.1% | `ExprNorm.hx` (1,208), `AnonStructPass.hx` (657), `ResultBoundary.hx` (624), `PipelineExpandPass.hx` (621), `EnumQueryPass.hx` (459), `DeadLocalPass.hx` (428), `DefaultArgPass.hx` (392), `ReadOnlyArrayIterPass.hx` (302), `ConstantFoldPass.hx` (245), `TestCollectorPass.hx` (196), `CommonPasses.hx` (71) |
| `brbr/pipeline/` | 3 | 427 | 0.4% | `CompileContext.hx` (162), `Pipeline.hx` (154), `EmitSink.hx` (111) |
| `brbr/policy/` | 13 | 3,024 | 2.9% | `SemanticPolicy.hx` (1,063), `PolicyQueries.hx` (794), `FloatPrecisionPolicy.hx` (240), `PlaceWritePolicy.hx` (207), `AssignTargetPlan.hx` (155), `FusionPlan.hx` (140), `ValueTypePlan.hx` (90), `ComparatorPlan.hx` (86), `VarFusionPlan.hx` (83), `PlacePlan.hx` (67), `Destination.hx` (38), `LoweredValue.hx` (34), `FloatPrecision.hx` (27) |
| `brbr/targets/rust/` | 26 | 31,060 | 30.2% | `RustExpr.hx` (9,965), `RustDecl.hx` (5,842), `RustRuntime.hx` (3,540), `RustBackendTests.hx` (1,790), `RustOwnershipSummary.hx` (1,678), `RustType.hx` (1,436), `RustCompiler.hx` (1,322), `RustLivenessMove.hx` (827), `ParenFold.hx` (544), `RustEmissionState.hx` (505), `RustPlaceBorrow.hx` (500), `RustImports.hx` (494), `RustStaticCompound.hx` (478), `RustShapeParse.hx` (454), `RustSymbols.hx` (318), `DeadInitializerMatchFusion.hx` (318), `LoopCounterGuard.hx` (300), `RustConversions.hx` (137), `ErrorDomainRegistry.hx` (121), `RustStaticRealization.hx` (118), `PackageDependencies.hx` (107), `RustEmissionPlan.hx` (97), `RustTestBinding.hx` (48), `GatedValueCopy.hx` (43), `RustShape.hx` (27), `StaticRealizationMode.hx` (12) |
| `brbr/targets/swift/` | 22 | 17,786 | 17.3% | `SwiftExpr.hx` (6,068), `SwiftDecl.hx` (2,197), `SwiftBackendTests.hx` (1,981), `SwiftCompiler.hx` (1,419), `SwiftRuntime.hx` (1,170), `SwiftType.hx` (648), `SwiftFallibility.hx` (569), `SwiftHostEdges.hx` (494), `SwiftInoutParams.hx` (467), `SwiftInterop.hx` (461), `SwiftComparisonPlan.hx` (412), `SwiftTestHelper.hx` (384), `SwiftTestTypes.hx` (230), `SwiftArrayBoundary.hx` (209), `SwiftCoerce.hx` (208), `SwiftImports.hx` (188), `AccessGrants.hx` (183), `PackageDependencies.hx` (137), `SwiftParameterPlan.hx` (137), `OutputPaths.hx` (78), `SwiftNameEscape.hx` (74), `SwiftTestBinding.hx` (37) |
| `brbr/targets/kotlin/` | 16 | 14,203 | 13.8% | `KotlinExpr.hx` (4,846), `KotlinDecl.hx` (3,440), `KotlinBackendTests.hx` (1,541), `KotlinCompiler.hx` (1,420), `KotlinRuntime.hx` (923), `KotlinType.hx` (412), `KotlinImports.hx` (346), `KotlinPreparedFunction.hx` (270), `KotlinEmissionState.hx` (252), `KotlinCoerce.hx` (215), `KotlinComparisonPlan.hx` (200), `PackageDependencies.hx` (110), `KotlinAccessGrants.hx` (93), `KotlinNameEscape.hx` (44), `KotlinTestBinding.hx` (37), `KotlinTestMeta.hx` (17) |
| `brbr/targets/dart/` | 13 | 13,603 | 13.2% | `DartExpr.hx` (4,887), `DartDecl.hx` (2,315), `DartBackendTests.hx` (1,567), `DartCompiler.hx` (1,486), `DartRuntime.hx` (866), `DartTestHelper.hx` (580), `DartComparisonPlan.hx` (477), `DartType.hx` (429), `DartImports.hx` (375), `DartTestTypes.hx` (213), `DartCoerce.hx` (163), `PackageDependencies.hx` (113), `DartTestBinding.hx` (35) |
| `brbr/targets/ts/` | 11 | 11,372 | 11.0% | `TsExpr.hx` (5,148), `TsDecl.hx` (1,764), `TsCompiler.hx` (1,193), `TsRuntime.hx` (930), `TsImports.hx` (803), `TsStringBufParams.hx` (429), `TsType.hx` (391), `TsMarkedNames.hx` (215), `ExternBindings.hx` (210), `PackageDependencies.hx` (117), `TsTestBinding.hx` (39) |
| **Total** | **121** | **102,943** | **100%** | 5 backends combined: 88 files, 88,024 lines (**85.5%** of `brbr`) |

> Sibling spec alignment note: `boring/docs/specs/float-precision-policy.md`, `boring/docs/specs/target-semantic-policy.md`, and `tiqian/docs/cross-target-alignment.md` still reference legacy `packages/compiler/` paths and will be updated in Wave 0B (`WU-0B.7`).

### 1.2 Existing Data Flow

```text
Haxe/Boring Source
  -> Typer
  -> BIR (bir.IrModule.IrProgram)
  -> BirVerify.verifyProgram(program)
  -> IrView (read-only wrapper)
  -> CommonPasses.orderedPasses():
       1. enum-query          (ExprNorm.validateDeclRules + EnumQueryPass.run)
       2. default-arg         (DefaultArgPass.run)
       3. pipeline-expand     (PipelineExpandPass.run)
       4. readonly-array-iter (ReadOnlyArrayIterPass.run)
       5. constant-fold       (ConstantFoldPass.run)
       6. dead-local          (DeadLocalPass.run)
       7. test-collector      (TestCollectorPass.run)
  -> 5 Target String Emitters (Rust / TS / Dart / Kotlin / Swift)
       * Concatenate target source strings directly (*Expr.hx total 30,914 lines; *Decl.hx total 15,558 lines)
       * Rust also depends on ParenFold.hx (544 lines) to scan and remove parentheses from finished text
  -> EmitSink -> HostIo.flushToDisk
```

The core structural problem is simple: **no structured target IR exists after `IrProgram`.** Inside `expr(): String` and `decl(): String`, all five backends simultaneously perform semantic lowering, ownership and null-safety rewrites, import collection, symbol deduplication, operator-precedence parenthesization, and indentation formatting.

### 1.3 Recent Failure Cases and Root-Cause Classification (Wave 4H-T14 to T17)

Every entry below comes from actual repository commits:

| ID | Commit | Failure symptom | Affected files | Structural root-cause category |
| :--- | :--- | :--- | :--- | :--- |
| F-01 | `c0292e56d` | A Rust closure used as a call receiver had `(|| { ... })()` folded into `|| { ... }()`, causing a syntax error | `ParenFold.hx` | String post-processing has no AST node kind and strips outer parentheses around closures |
| F-02 | `46c6a3cf4` | Operator-precedence parentheses in CRC and related expressions were removed incorrectly by `ParenFold` | `ParenFold.hx` | No structured precedence comparison; relies on character scanning (`prevSignificant` and `castSuffixAt`) to guess associativity |
| F-03 | `c0292e56d` | Signed `i32` literals above `2147483647` failed to wrap to negative values and were conflated with `u32`, `u64`, and `i64` | `RustDecl.hx`, `RustExpr.hx` | Literals carry no exact bit width or signedness metadata; backends rely on `intStr.length == 10 && intStr > "2147483647"` string comparisons |
| F-04 | `c0292e56d` | Static calls to `@:topLevel` and `@:free` functions were still emitted as `Cls::fn(...)` and registered class imports | `RustExpr.hx` | Call nodes lack symbol-ownership classification, forcing duplicate metadata checks in both `fieldAccess` and `call` branches |
| F-05 | `c159f1f9b` | Swift `__extern__.swift` redeclared `std.UStringFault`, which `Runtime.swift` already provides | `SwiftCompiler.hx` | Missing ownership table for runtime builtins versus extern declarations; the initial fix checked `en.fullName == "std.UStringFault"` directly |
| F-06 | `3bbc5f556` | Swift `__extern__.swift` conflicted with guaranteed stdlib types, user types, test-resident types, and runtime types | `SwiftCompiler.hx` | Added local `RUNTIME_TYPE_NAMES` and `collectNonExternTypes` patches in Swift while the other four backends still keep separate allowlists |
| F-07 | `809faa24d` | When Dart had no explicit `dart-test-output`, `savedPath` and `filePath` had mismatched directory depths, causing `uri_does_not_exist` | `DartCompiler.hx` | Disk output path (`savedPath`) and relative-import base path (`filePath`) diverged into two separate expressions |
| F-08 | `c159f1f9b` | Without a separate test output directory, Dart ran `applyTestUnitClosure` and reclassified main modules as test-support units | `DartCompiler.hx` | Test-partitioning decisions lack a single `EmitPlan` authority |
| F-09 | `809faa24d` | The Dart backend omitted lowering for `Test.ok(...)` | `DartExpr.hx` | `std.Test` and `TestCore` bindings are spread across five `*Expr.hx` and `*TestBinding.hx` files, so new assertion methods are easy to miss |
| F-10 | `3bbc5f556` | Kotlin rejected test classes containing private helpers or `static` helpers with an emission error | `KotlinDecl.hx` | `@:test` suite structure is not modeled uniformly at IR lowering time and lacks `companion object` routing |
| F-11 | `eaa1fd200` | The TS backend lacked `std.Process.run` and `std.Process.platform` lowering and on-demand `node:child_process` import | `TsExpr.hx`, `TsImports.hx` | Platform host bindings and side-effect imports are written directly into string branches and are not collected via structured `TImport` and helper registries |
| F-12 | `eaa1fd200` | TS `Std.string` triggered validation errors on `std.ReadOnlyArray`, `TError`, `Null<T>`, and type parameters | `TsExpr.hx` | `Std.string` dispatch and type validation are coupled inside string-emission branches |
| F-13 | `eaa1fd200` | TS static fields with constant string concatenation (`a + b`) were rejected as complex runtime initializers | `TsDecl.hx` | No structured constant-initializer check; required adding `isConstConcatInit` |
| F-14 | `dc19249b0` | The TS backend emitted `node:crypto`, which fails to load in browsers; changed to emit pure JS `boringSha256` on demand | `TsCompiler.hx`, `TsExpr.hx`, `TsImports.hx`, `TsRuntime.hx` | Runtime helper collection and environment constraints are unstructured, allowing uncontrolled Node versus Web dependencies |
| F-15 | `ada9a0576` | Rust hot-loop optimizations (`const` promotion, borrow elimination, `Vec` bounded writes) were written directly into `RustExpr.hx` (now 9,965 lines) | `RustDecl.hx`, `RustExpr.hx` | No standalone IR tree-transform passes; every optimization adds mutable state fields (`knownVecMinLen`, `activeRangeBounds`) to the string emitter |

---

## 2. Core Architecture: Two-Layer Target AST (Core Layer and Dialect Layer)

### 2.1 Why Choose a Parameterized Two-Layer Structure

| Option | Advantages | Drawbacks | Decision |
| :--- | :--- | :--- | :--- |
| Pure common AST (no extension slots) | Only one printer framework | Flattens Rust borrows/`move`/`Rc<RefCell>`, Swift `guard let`/`inout`/`indirect`, Kotlin `when`/smartcast, and Dart `part of`/pattern match into fragile metadata strings | Rejected |
| Five fully separate ASTs | Full freedom per target | Duplicates 80% of common nodes (`If`, `While`, `Call`, `BinOp`, `Lit`, `Block`) and printing logic five times; every bug fix touches five places | Rejected |
| **Parameterized two-layer AST (Core + Dialect `Ext`)** | Shares one implementation for 80% of common semantics, import collection, precedence parenthesization, and indented printing; expresses the remaining 20% as strongly typed algebraic enums | Passes four generic type parameters, which Boring supports directly | **Adopted** |

This design follows the Trees That Grow pattern: the `Core` layer defines structural nodes shared across all targets and keeps four explicit extension slots: `TDeclExt`, `TStmtExt`, `TExprExt`, and `TTyExt`. Each backend defines its own enum set: `RustExt`, `TsExt`, `DartExt`, `KotlinExt`, and `SwiftExt`.

### 2.2 Boring Self-Hosting Constraints

Because `brbr` compiles through both TS and Rust self-hosting, all Target AST definitions, transform passes, and printers must satisfy these rules:

1. Zero `Dynamic`, zero `Reflect`, and zero type-erasure escapes.
2. Zero `haxe.ds.Map`; key-value lookups use `Array<{key:K, value:V}>`, sorted binary-search arrays, or ordered tables.
3. Zero `EReg`; lexing and name conversion use pure character loops and `StringTools`.
4. Zero `Array.shift()`; queues and stacks use index cursors or `push`/`pop`.
5. Zero `.unwrap()` and `.expect(...)`; every optional value and error branch uses explicit `switch` matching.
6. All AST nodes use pure algebraic `enum` types and immutable `typedef` records paired with `Array<T>`.
7. **Compiler prerequisites for generic Target ASTs (verified pre-flight; Wave 0A)**: `CoreAst` + `*Ext` introduces generic record `typedef` declarations and cross-generic-parameter indirect mutual recursion (`TExpr<S,E,T>` -> `EExt(RustExprExt)` -> `RETryOp(TExpr<S,E,T>)`). Both backend prerequisites below MUST be fixed in **Wave 0A** before `CoreAst.hx` compiles:
   - **Generic record `typedef` support in TS and Rust backends (`WU-0A.2`)**: `RustType.hx:461-476` currently calls `fail(t)` on generic `TTypedef` (except `Map`), `RustDecl.hx:5418-5447` (`typedefDecl`, `impl Eq`/`Hash`, `compare_*`) drops `def.typeParams`, and `TsDecl.hx:1535-1546` (`TAnon` interface and `compare*`) drops `def.typeParams`. Both backends must preserve and emit `def.typeParams` across type references, struct/interface declarations, trait impls, and comparator helpers.
   - **Rust generic/indirect-cycle `Box<T>` lowering (`WU-0A.3`)**: Five verified gaps currently exist in `RustType.hx:190-344` and `RustDecl.hx:5137-5157, 5432`: (a) no `TParam` traversal when checking recursive reachability; (b) `directEnumReachCache` ignores generic type arguments; (c) `recursiveEnumField` emits `std::rc::Rc<shortName>` dropping generic arguments; (d) no Tarjan SCC analysis over the combined `{enum, typedef/struct}` dependency graph; and (e) `typedef` structs at `RustDecl.hx:5432` skip recursive boxing altogether. `brbr`'s Rust backend MUST lower generic-enum and indirect-cycle fields using `Box<T>` directly in Wave 0A. Never work around Rust `E0072` (recursive type has infinite size) by wrapping recursive AST fields in `Array<T>`.

### 2.3 Complete Core Layer Type Definitions (Boring/Haxe Source)

#### 2.3.1 Program, File, and Structured Imports

```haxe
package brbr.tast;

import bir.IrAst.IrSpan;
import bir.IrTypes.FloatRole;

enum TTarget {
	TTRust;
	TTTypeScript;
	TTDart;
	TTKotlin;
	TTSwift;
}

enum TVisibility {
	TVPublic;
	TVPrivate;
	TVInternal;
	TVPackage;
}

enum TImportKind {
	TIKModule;
	TIKNamed(names:Array<TImportItem>);
	TIKWildcard(alias:String);
	TIKTypeOnly(names:Array<TImportItem>);
	TIKPrefixed(alias:String);
	TIKRuntimeHelper(helperKey:String);
	TIKHostEdge(edgeKey:String);
	TIKPart(relPath:String);
	TIKPartOf(relPath:String);
}

typedef TImportItem = {
	name:String,
	alias:Null<String>
}

typedef TImport = {
	kind:TImportKind,
	canonicalPath:String,
	sortKey:String,
	isTestOnly:Bool
}

typedef TFile<TDeclExt, TStmtExt, TExprExt, TTyExt> = {
	moduleName:String,
	outputPath:String,
	isTest:Bool,
	headerComments:Array<String>,
	imports:Array<TImport>,
	requiredHelpers:Array<String>,
	decls:Array<TDecl<TDeclExt, TStmtExt, TExprExt, TTyExt>>
}

typedef TPackageDep = {
	name:String,
	spec:String,
	isDevOnly:Bool
}

typedef TAccessGrant = {
	moduleName:String,
	targetSymbol:String,
	kind:String
}

typedef TExternBinding = {
	fullName:String,
	targetSymbol:String,
	sourceModule:String
}

typedef TProgram<TDeclExt, TStmtExt, TExprExt, TTyExt> = {
	target:TTarget,
	files:Array<TFile<TDeclExt, TStmtExt, TExprExt, TTyExt>>,
	entryPoint:Null<String>,
	testEntries:Array<String>,
	packageDeps:Array<TPackageDep>,
	accessGrants:Array<TAccessGrant>,
	externBindings:Array<TExternBinding>
}
```

Key invariant: `TFile.outputPath` is the single authoritative path for both disk output and relative-import calculation, eliminating the split between `savedPath` and `filePath`. `packageDeps`, `accessGrants`, and `externBindings` live on `TProgram` (and mirror into `EmitPlan`) rather than being re-derived ad hoc inside each target's string emitter.

#### 2.3.2 Core Type Nodes `TType<TTyExt>`

```haxe
enum TScalarType {
	TSVoid;
	TSBool;
	TSInt8;
	TSInt16;
	TSInt32;
	TSInt64;
	TSUInt8;
	TSUInt16;
	TSUInt32;
	TSUInt64;
	TSString;
	TSChar;
	TSBytes;
	TSNever;
	TSUnit;
}

typedef TTypeParam<TTyExt> = {
	name:String,
	bounds:Array<TType<TTyExt>>
}

typedef TFnParamType<TTyExt> = {
	name:Null<String>,
	ty:TType<TTyExt>,
	isOptional:Bool
}

typedef TSpannedType<TTyExt> = {
	ty:TType<TTyExt>,
	span:IrSpan
}

enum TType<TTyExt> {
	TTyScalar(scalar:TScalarType);
	TTyFloat(bits:Int, role:FloatRole);
	TTyNamed(fullName:String, localName:String, typeArgs:Array<TType<TTyExt>>);
	TTyParam(name:String);
	TTyNullable(inner:TType<TTyExt>);
	TTyArray(elem:TType<TTyExt>, isReadOnly:Bool);
	TTyTuple(elems:Array<TType<TTyExt>>);
	TTyFn(params:Array<TFnParamType<TTyExt>>, ret:TType<TTyExt>);
	TTyResult(ok:TType<TTyExt>, err:TType<TTyExt>);
	TTyExt(ext:TTyExt);
}
```

Note: `FloatRole` is attached only to `TTyFloat(bits:Int, role:FloatRole)` (not to non-float scalars), and `TTypeParam.bounds` stores structured `Array<TType<TTyExt>>` instead of raw strings.

#### 2.3.3 Core Declaration Nodes `TDecl<TDeclExt, TStmtExt, TExprExt, TTyExt>`

```haxe
enum TMutability {
	TMLet;
	TMVar;
	TMConst;
	TMFinal;
}

typedef TParam<TTyExt> = {
	name:String,
	label:Null<String>,
	ty:TType<TTyExt>,
	isMutable:Bool,
	isOptional:Bool,
	isInout:Bool,
	span:IrSpan
}

typedef TField<TStmtExt, TExprExt, TTyExt> = {
	name:String,
	ty:TType<TTyExt>,
	visibility:TVisibility,
	mutability:TMutability,
	isStatic:Bool,
	init:Null<TExpr<TStmtExt, TExprExt, TTyExt>>,
	span:IrSpan
}

typedef TFunc<TStmtExt, TExprExt, TTyExt> = {
	name:String,
	visibility:TVisibility,
	typeParams:Array<TTypeParam<TTyExt>>,
	params:Array<TParam<TTyExt>>,
	retType:TType<TTyExt>,
	body:Null<Array<TStmt<TStmtExt, TExprExt, TTyExt>>>,
	isStatic:Bool,
	isAsync:Bool,
	isOverride:Bool,
	span:IrSpan
}

typedef TEnumVariant<TTyExt> = {
	name:String,
	index:Int,
	fields:Array<{name:String, ty:TType<TTyExt>}>,
	span:IrSpan
}

typedef TStructDecl<TStmtExt, TExprExt, TTyExt> = {
	fullName:String,
	name:String,
	visibility:TVisibility,
	isValueType:Bool,
	isDataClass:Bool,
	isFinal:Bool,
	typeParams:Array<TTypeParam<TTyExt>>,
	superType:Null<TType<TTyExt>>,
	interfaces:Array<TType<TTyExt>>,
	ctor:Null<TFunc<TStmtExt, TExprExt, TTyExt>>,
	fields:Array<TField<TStmtExt, TExprExt, TTyExt>>,
	methods:Array<TFunc<TStmtExt, TExprExt, TTyExt>>,
	statics:Array<TField<TStmtExt, TExprExt, TTyExt>>,
	staticMethods:Array<TFunc<TStmtExt, TExprExt, TTyExt>>,
	span:IrSpan
}

typedef TInterfaceDecl<TStmtExt, TExprExt, TTyExt> = {
	fullName:String,
	name:String,
	visibility:TVisibility,
	typeParams:Array<TTypeParam<TTyExt>>,
	superInterfaces:Array<TType<TTyExt>>,
	fields:Array<{name:String, ty:TType<TTyExt>, isReadOnly:Bool}>,
	methods:Array<TFunc<TStmtExt, TExprExt, TTyExt>>,
	span:IrSpan
}

typedef TEnumDecl<TTyExt> = {
	fullName:String,
	name:String,
	visibility:TVisibility,
	typeParams:Array<TTypeParam<TTyExt>>,
	variants:Array<TEnumVariant<TTyExt>>,
	isSealed:Bool,
	isIndirect:Bool,
	span:IrSpan
}

typedef TTestCase<TStmtExt, TExprExt, TTyExt> = {
	suiteName:String,
	name:String,
	returnsResult:Bool,
	body:Array<TStmt<TStmtExt, TExprExt, TTyExt>>,
	span:IrSpan
}

enum TDecl<TDeclExt, TStmtExt, TExprExt, TTyExt> {
	DClass(decl:TStructDecl<TStmtExt, TExprExt, TTyExt>);
	DInterface(decl:TInterfaceDecl<TStmtExt, TExprExt, TTyExt>);
	DEnum(decl:TEnumDecl<TTyExt>);
	DFunc(fn:TFunc<TStmtExt, TExprExt, TTyExt>);
	DConst(field:TField<TStmtExt, TExprExt, TTyExt>);
	DTypeAlias(name:String, visibility:TVisibility, typeParams:Array<TTypeParam<TTyExt>>, target:TType<TTyExt>, span:IrSpan);
	DTestSuite(name:String, helpers:Array<TFunc<TStmtExt, TExprExt, TTyExt>>, staticHelpers:Array<TFunc<TStmtExt, TExprExt, TTyExt>>, cases:Array<TTestCase<TStmtExt, TExprExt, TTyExt>>, span:IrSpan);
	DExt(ext:TDeclExt);
}
```

#### 2.3.4 Core Statement Nodes `TStmt<TStmtExt, TExprExt, TTyExt>`

```haxe
typedef TSwitchArm<TStmtExt, TExprExt, TTyExt> = {
	pattern:TPattern<TStmtExt, TExprExt, TTyExt>,
	guard:Null<TExpr<TStmtExt, TExprExt, TTyExt>>,
	body:Array<TStmt<TStmtExt, TExprExt, TTyExt>>
}

enum TPattern<TStmtExt, TExprExt, TTyExt> {
	PWildcard;
	PBind(name:String, isMutable:Bool);
	PLit(expr:TExpr<TStmtExt, TExprExt, TTyExt>);
	PEnum(enumName:String, variantName:String, args:Array<TPattern<TStmtExt, TExprExt, TTyExt>>);
	PRecord(fields:Array<{name:String, pattern:TPattern<TStmtExt, TExprExt, TTyExt>}>);
	POr(patterns:Array<TPattern<TStmtExt, TExprExt, TTyExt>>);
}

enum TStmt<TStmtExt, TExprExt, TTyExt> {
	SLocal(name:String, ty:Null<TType<TTyExt>>, mutability:TMutability, init:Null<TExpr<TStmtExt, TExprExt, TTyExt>>, span:IrSpan);
	SAssign(target:TExpr<TStmtExt, TExprExt, TTyExt>, op:Null<TBinOp>, value:TExpr<TStmtExt, TExprExt, TTyExt>, span:IrSpan);
	SExpr(expr:TExpr<TStmtExt, TExprExt, TTyExt>, span:IrSpan);
	SIf(cond:TExpr<TStmtExt, TExprExt, TTyExt>, thenBranch:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, elseBranch:Null<Array<TStmt<TStmtExt, TExprExt, TTyExt>>>, span:IrSpan);
	SWhile(cond:TExpr<TStmtExt, TExprExt, TTyExt>, body:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, span:IrSpan);
	SDoWhile(body:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, cond:TExpr<TStmtExt, TExprExt, TTyExt>, span:IrSpan);
	SForIter(itemName:String, iter:TExpr<TStmtExt, TExprExt, TTyExt>, body:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, span:IrSpan);
	SForRange(itemName:String, start:TExpr<TStmtExt, TExprExt, TTyExt>, end:TExpr<TStmtExt, TExprExt, TTyExt>, inclusive:Bool, body:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, span:IrSpan);
	SSwitch(subject:TExpr<TStmtExt, TExprExt, TTyExt>, arms:Array<TSwitchArm<TStmtExt, TExprExt, TTyExt>>, defaultArm:Null<Array<TStmt<TStmtExt, TExprExt, TTyExt>>>, span:IrSpan);
	STryCatch(tryBody:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, errName:String, catchType:Null<TType<TTyExt>>, catchBody:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, finallyBody:Null<Array<TStmt<TStmtExt, TExprExt, TTyExt>>>, span:IrSpan);
	SReturn(value:Null<TExpr<TStmtExt, TExprExt, TTyExt>>, span:IrSpan);
	SThrow(value:TExpr<TStmtExt, TExprExt, TTyExt>, span:IrSpan);
	SBreak(span:IrSpan);
	SContinue(span:IrSpan);
	SBlock(stmts:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, span:IrSpan);
	SComment(text:String);
	SExt(ext:TStmtExt);
}
```

#### 2.3.5 Core Expression Nodes `TExpr<TStmtExt, TExprExt, TTyExt>`

```haxe
enum TBinOp {
	TBAdd;
	TBSub;
	TBMul;
	TBDiv;
	TBMod;
	TBEq;
	TBNotEq;
	TBLt;
	TBLtEq;
	TBGt;
	TBGtEq;
	TBBoolAnd;
	TBBoolOr;
	TBBitAnd;
	TBBitOr;
	TBBitXor;
	TBShl;
	TBShr;
	TBUShr;
}

enum TUnOp {
	TUNeg;
	TUNot;
	TUBitNot;
	TUPlus;
}

enum TCastKind {
	TCNumeric;
	TCUpcast;
	TCDowncast;
	TCSafeCast;
	TCForceCast;
	TCTypeAssert;
}

enum TLit {
	TLInt(value:String, bits:Int, isSigned:Bool);
	TLFloat(canonicalText:String, bits:Int);
	TLBool(value:Bool);
	TLString(value:String);
	TLChar(codePoint:Int);
	TLNull;
}

enum TLambdaBody<TStmtExt, TExprExt, TTyExt> {
	TLBExpr(expr:TExpr<TStmtExt, TExprExt, TTyExt>);
	TLBBlock(stmts:Array<TStmt<TStmtExt, TExprExt, TTyExt>>);
}

enum TCallTarget<TStmtExt, TExprExt, TTyExt> {
	TCTFreeFunc(name:String, moduleName:Null<String>);
	TCTMethod(recv:TExpr<TStmtExt, TExprExt, TTyExt>, name:String);
	TCTStaticMethod(typeName:String, name:String);
	TCTClosure(callee:TExpr<TStmtExt, TExprExt, TTyExt>);
	TCTNew(typeName:String, typeArgs:Array<TType<TTyExt>>);
}

typedef TExpr<TStmtExt, TExprExt, TTyExt> = {
	kind:TExprKind<TStmtExt, TExprExt, TTyExt>,
	ty:TType<TTyExt>,
	span:IrSpan
}

enum TExprKind<TStmtExt, TExprExt, TTyExt> {
	ELit(lit:TLit);
	EIdent(name:String);
	EQualifiedIdent(qualifier:String, name:String);
	EField(recv:TExpr<TStmtExt, TExprExt, TTyExt>, name:String);
	EIndex(recv:TExpr<TStmtExt, TExprExt, TTyExt>, index:TExpr<TStmtExt, TExprExt, TTyExt>);
	ECall(target:TCallTarget<TStmtExt, TExprExt, TTyExt>, args:Array<TExpr<TStmtExt, TExprExt, TTyExt>>);
	EUnary(op:TUnOp, operand:TExpr<TStmtExt, TExprExt, TTyExt>);
	EBinary(op:TBinOp, left:TExpr<TStmtExt, TExprExt, TTyExt>, right:TExpr<TStmtExt, TExprExt, TTyExt>);
	EArrayLit(elems:Array<TExpr<TStmtExt, TExprExt, TTyExt>>);
	ETupleLit(elems:Array<TExpr<TStmtExt, TExprExt, TTyExt>>);
	ERecordLit(typeName:Null<String>, fields:Array<{name:String, value:TExpr<TStmtExt, TExprExt, TTyExt>}>);
	ECond(cond:TExpr<TStmtExt, TExprExt, TTyExt>, thenExpr:TExpr<TStmtExt, TExprExt, TTyExt>, elseExpr:TExpr<TStmtExt, TExprExt, TTyExt>);
	ECast(expr:TExpr<TStmtExt, TExprExt, TTyExt>, targetType:TType<TTyExt>, castKind:TCastKind);
	ELambda(params:Array<TParam<TTyExt>>, retType:TType<TTyExt>, body:TLambdaBody<TStmtExt, TExprExt, TTyExt>);
	EBlockExpr(stmts:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, tail:Null<TExpr<TStmtExt, TExprExt, TTyExt>>);
	EExt(ext:TExprExt);
}
```

Key invariant: `TExpr` wraps `TExprKind` together with `ty` and `span` so expression-level diagnostics retain source locations without repeating `ty` and `span` on every enum constructor. `TExpr` is parameterized with `TStmtExt` so `EBlockExpr` holds true `TStmt` arrays and `ELambda` accepts either `TLBExpr` or `TLBBlock`. `TLInt(value, bits, isSigned)` carries explicit bit width (`8`, `16`, `32`, or `64`) and signedness on the AST node itself, removing every decimal string-length guess. `ECast` carries explicit `TCastKind`, eliminating duplicate `*AsCast` Dialect nodes.

---
### 2.4 Complete Five-Target Dialect Layer (`Ext`) Definitions

Each target defines four algebraic enums (`TypeExt`, `DeclExt`, `StmtExt`, and `ExprExt`). Target-specific semantics must never be pushed into `Core` nodes or string templates. Conversely, Dialect enums MUST NOT duplicate nodes already modeled in `Core`:

- `RTOption`, `RTResult`, `DTNullable`, `KTNullable`, `STOptional` -> use Core `TTyNullable` / `TTyResult`.
- `REAsCast`, `TEAsCast`, `DEAsCast`, `KEAsCast`, `SEAsCast` -> use Core `ECast(expr, targetType, castKind)`.
- `DSFinalVar`, `KSValDecl`, `KSVarDecl` -> use Core `SLocal` with `TMFinal` / `TMLet` / `TMVar` (keep `DSLateVar`).
- `DDPart`, `DDPartOf`, `DDPrefixedImport`, `SDImport`, `SDTypeAlias` -> use Core `TFile.imports` and `DTypeAlias`.
- `TSTryCatch`, `DSTryCatch`, `KSTryCatch`, `SSDoCatch` -> use Core `STryCatch` (Swift may add typed/enum catch clauses only where Core `catchType` is insufficient).
- Plain `REBlock`, `REClosure`, `TEArrowFn`, `SEClosure` -> use Core `EBlockExpr` and `ELambda` (keep only target-specific forms such as `REMoveClosure` and `SESwiftClosure`).

#### 2.4.1 Rust (`RustExt`)

```haxe
package brbr.targets.rust.ast;

import brbr.tast.CoreAst;

enum RustTyExt {
	RTRef(isMut:Bool, lifetime:Null<String>, inner:TType<RustTyExt>);
	RTBox(inner:TType<RustTyExt>);
	RTRcRefCell(inner:TType<RustTyExt>);
	RTArcMutex(inner:TType<RustTyExt>);
	RTSlice(isMut:Bool, elem:TType<RustTyExt>);
	RTNamedWithLifetime(name:String, lifetime:String, args:Array<TType<RustTyExt>>);
}

enum RustAttr {
	RAAllow(lints:Array<String>);
	RADerive(traits:Array<String>);
	RACfg(predicate:String);
	RARawPath(path:Array<String>, args:Array<String>);
}

enum RustStaticMode {
	RSMImmutableLazy;
	RSMThreadAffine;
	RSMThreadSafeShared;
}

enum RustDeclExt {
	RDAttr(attr:RustAttr, inner:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>);
	RDImplBlock(typeName:String, typeParams:Array<TTypeParam<RustTyExt>>, methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>, consts:Array<TField<RustStmtExt, RustExprExt, RustTyExt>>);
	RDTraitImpl(traitName:String, typeName:String, typeParams:Array<TTypeParam<RustTyExt>>, methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>);
	RDConstDecl(name:String, ty:TType<RustTyExt>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>, visibility:TVisibility);
	RDStaticLazyLock(name:String, ty:TType<RustTyExt>, init:TExpr<RustStmtExt, RustExprExt, RustTyExt>, mode:RustStaticMode, harnessTestThreads:Null<Int>);
	RDModDecl(name:String, isPublic:Bool);
}

enum RustStmtExt {
	RSLetElse(pattern:TPattern<RustStmtExt, RustExprExt, RustTyExt>, init:TExpr<RustStmtExt, RustExprExt, RustTyExt>, elseBody:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>);
	RSMatchArmBlock(pattern:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>);
	RSMutAssign(target:TExpr<RustStmtExt, RustExprExt, RustTyExt>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>);
	RSLoop(body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>);
	RSExprTail(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>);
}

enum RustExprExt {
	RERef(isMut:Bool, inner:TExpr<RustStmtExt, RustExprExt, RustTyExt>);
	REDeref(inner:TExpr<RustStmtExt, RustExprExt, RustTyExt>);
	REClone(inner:TExpr<RustStmtExt, RustExprExt, RustTyExt>);
	REMoveClosure(params:Array<TParam<RustTyExt>>, retType:Null<TType<RustTyExt>>, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>);
	RETryOp(inner:TExpr<RustStmtExt, RustExprExt, RustTyExt>);
	RERcRefCellNew(inner:TExpr<RustStmtExt, RustExprExt, RustTyExt>);
	REBorrowCall(recv:TExpr<RustStmtExt, RustExprExt, RustTyExt>, isMut:Bool);
	REVecMacro(elems:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>);
	REVecWithCapacity(cap:TExpr<RustStmtExt, RustExprExt, RustTyExt>);
	REFormatMacro(fmt:String, args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>);
	REMatchArm(subject:TExpr<RustStmtExt, RustExprExt, RustTyExt>, arms:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}>);
	REIfExpr(cond:TExpr<RustStmtExt, RustExprExt, RustTyExt>, thenExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, elseExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>);
	REStructLit(typeName:String, fields:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}>, spread:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>);
	REPathCall(segments:Array<String>, args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>);
	REUnsafe(body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>);
}
```

Note: `RustStaticMode` maps directly to `RustStaticRealization.hx`: `RSMImmutableLazy` emits `LazyLock<T>`, `RSMThreadAffine` emits `thread_local!` + `RefCell<T>`, and `RSMThreadSafeShared` emits `LazyLock<Arc<Mutex<T>>>`. `harnessTestThreads` captures the `-D rust-test-threads` verification metadata.

#### 2.4.2 TypeScript (`TsExt`)

```haxe
package brbr.targets.ts.ast;

import brbr.tast.CoreAst;

enum TsTyExt {
	TTUnion(members:Array<TType<TsTyExt>>);
	TTIntersection(members:Array<TType<TsTyExt>>);
	TTLiteralStr(value:String);
	TTReadonly(inner:TType<TsTyExt>);
	TTRecordType(fields:Array<{name:String, ty:TType<TsTyExt>, isOptional:Bool, isReadOnly:Bool}>);
	TTUnknown;
}

enum TsDeclExt {
	TDExportModifier(isDefault:Bool, inner:TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>);
	TDTypeAliasExport(name:String, typeParams:Array<TTypeParam<TsTyExt>>, target:TType<TsTyExt>);
	TDRuntimeHelperDecl(helperKey:String, sourceBody:String);
	TDTaggedUnionDecl(name:String, typeParams:Array<TTypeParam<TsTyExt>>, variants:Array<{tag:String, fields:Array<{name:String, ty:TType<TsTyExt>}>}>);
	TDExternBinding(moduleName:String, exportName:Null<String>, nativeName:Null<String>);
}

enum TsStmtExt {
	TSConstDestruct(names:Array<String>, init:TExpr<TsStmtExt, TsExprExt, TsTyExt>);
	TSTaggedUnionSwitch(subject:TExpr<TsStmtExt, TsExprExt, TsTyExt>, tagField:String, cases:Array<{tag:String, body:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>}>, defaultBody:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>>);
	TSForOf(itemName:String, iter:TExpr<TsStmtExt, TsExprExt, TsTyExt>, body:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>);
	TSStringBufReturnThread(varNames:Array<String>, callExpr:TExpr<TsStmtExt, TsExprExt, TsTyExt>);
}

enum TsExprExt {
	TENonNullAssert(inner:TExpr<TsStmtExt, TsExprExt, TsTyExt>);
	TETypeof(inner:TExpr<TsStmtExt, TsExprExt, TsTyExt>);
	TEInlineObjectLit(fields:Array<{name:String, value:TExpr<TsStmtExt, TsExprExt, TsTyExt>, isShorthand:Bool}>);
	TERuntimeHelperCall(helperKey:String, args:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>>);
	TEOptionalChain(recv:TExpr<TsStmtExt, TsExprExt, TsTyExt>, member:String);
	TENullishCoalesce(left:TExpr<TsStmtExt, TsExprExt, TsTyExt>, right:TExpr<TsStmtExt, TsExprExt, TsTyExt>);
	TEStrictEq(left:TExpr<TsStmtExt, TsExprExt, TsTyExt>, right:TExpr<TsStmtExt, TsExprExt, TsTyExt>, negated:Bool);
	TETemplateLit(parts:Array<String>, exprs:Array<TExpr<TsStmtExt, TsExprExt, TsTyExt>>);
	TEMathFround(inner:TExpr<TsStmtExt, TsExprExt, TsTyExt>);
}
```

`TERuntimeHelperCall("boringSha256", args)` and `TERuntimeHelperCall("processRun", args)` represent runtime helpers as first-class AST nodes. The collection pass walks `TProgram` to populate `requiredHelpers`, which automatically decides whether to emit pure JS `boringSha256` or a conditional `import { spawnSync } from "node:child_process"`. `TDExternBinding` models `@:jsRequire` / `@:native` declarations (`ExternBindings.hx`), and `TSStringBufReturnThread` models threaded `StringBuf` return-and-rebind call sequences (`TsStringBufParams.hx`).

#### 2.4.3 Dart (`DartExt`)

```haxe
package brbr.targets.dart.ast;

import brbr.tast.CoreAst;

enum DartTyExt {
	DTFutureOr(inner:TType<DartTyExt>);
	DTRecord(positional:Array<TType<DartTyExt>>, named:Array<{name:String, ty:TType<DartTyExt>}>);
	DTFunction(params:Array<TType<DartTyExt>>, named:Array<{name:String, ty:TType<DartTyExt>, required:Bool}>, ret:TType<DartTyExt>);
}

enum TDartPattern {
	DPWildcard;
	DPBind(name:String, isFinal:Bool);
	DPLit(lit:TLit);
	DPObject(prefix:Null<String>, typeName:String, fields:Array<{name:String, pattern:TDartPattern}>);
	DPOr(patterns:Array<TDartPattern>);
}

enum DartDeclExt {
	DDSealedClass(name:String, typeParams:Array<TTypeParam<DartTyExt>>, variants:Array<TStructDecl<DartStmtExt, DartExprExt, DartTyExt>>);
	DDExtensionDecl(name:Null<String>, onType:TType<DartTyExt>, methods:Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>);
	DDMixinDecl(name:String, methods:Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>);
}

enum DartStmtExt {
	DSLateVar(name:String, ty:TType<DartTyExt>, init:Null<TExpr<DartStmtExt, DartExprExt, DartTyExt>>);
	DSSwitchPattern(subject:TExpr<DartStmtExt, DartExprExt, DartTyExt>, arms:Array<{pattern:TDartPattern, guard:Null<TExpr<DartStmtExt, DartExprExt, DartTyExt>>, body:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>}>, defaultBody:Null<Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>>);
}

enum DartExprExt {
	DENullAssert(inner:TExpr<DartStmtExt, DartExprExt, DartTyExt>);
	DEIsCheck(inner:TExpr<DartStmtExt, DartExprExt, DartTyExt>, target:TType<DartTyExt>, negated:Bool);
	DEIfNull(left:TExpr<DartStmtExt, DartExprExt, DartTyExt>, right:TExpr<DartStmtExt, DartExprExt, DartTyExt>);
	DEConditionalAccess(recv:TExpr<DartStmtExt, DartExprExt, DartTyExt>, member:String);
	DECascade(recv:TExpr<DartStmtExt, DartExprExt, DartTyExt>, ops:Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>);
	DEPrefixedRef(prefix:String, name:String);
	DEConstLit(inner:TExpr<DartStmtExt, DartExprExt, DartTyExt>);
	DESwitchExpr(subject:TExpr<DartStmtExt, DartExprExt, DartTyExt>, arms:Array<{pattern:TDartPattern, value:TExpr<DartStmtExt, DartExprExt, DartTyExt>}>);
}
```

For example, `case runtime.BoringErr(:final error):` is represented by `DSSwitchPattern` with `DPObject("runtime", "BoringErr", [{name: "error", pattern: DPBind("error", true)}])`, keeping its symbol prefix genuinely structured and linked to Core `TFile.imports` (`TIKPrefixed("runtime")`).

#### 2.4.4 Kotlin (`KotlinExt`)

```haxe
package brbr.targets.kotlin.ast;

import brbr.tast.CoreAst;

enum KotlinTyExt {
	KTNonNull(inner:TType<KotlinTyExt>);
	KTStarProjection;
	KTVariance(isOut:Bool, inner:TType<KotlinTyExt>);
}

enum KotlinDeclExt {
	KDDataClass(decl:TStructDecl<KotlinStmtExt, KotlinExprExt, KotlinTyExt>);
	KDSealedInterface(name:String, typeParams:Array<TTypeParam<KotlinTyExt>>, members:Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>>);
	KDSealedClass(name:String, typeParams:Array<TTypeParam<KotlinTyExt>>, members:Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>>);
	KDCompanionObject(fields:Array<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>, methods:Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>);
	KDObjectDecl(name:String, fields:Array<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>, methods:Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>);
	KDAnnotation(name:String, args:Array<String>, inner:TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>);
	KDPackageHeader(packName:String);
	KDInternalAccessGrant(targetSymbol:String, inner:TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>);
}

enum KotlinStmtExt {
	KSSmartCastGuard(localName:String, targetType:TType<KotlinTyExt>, body:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>);
	KSDeclStorage(name:String, ty:Null<TType<KotlinTyExt>>, init:Null<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>, nullInitialized:Bool, extractsAtDecl:Bool, nullInitExtract:Bool);
}

enum KotlinWhenCond {
	KWCExpr(expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>);
	KWCIs(ty:TType<KotlinTyExt>, negated:Bool);
	KWCIn(rangeOrColl:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>, negated:Bool);
}

enum KotlinExprExt {
	KESafeCall(recv:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>, member:String);
	KEElvis(left:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>, right:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>);
	KENotNull(inner:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>);
	KEIsCheck(inner:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>, target:TType<KotlinTyExt>, negated:Bool);
	KEWhenExpr(subject:Null<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>, branches:Array<{cond:KotlinWhenCond, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}>, elseExpr:Null<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>);
	KELabeledCall(recv:Null<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>, name:String, args:Array<{label:Null<String>, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}>);
	KEClassRef(typeName:String);
	KEArrayGet(recv:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>, index:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>);
}
```

Note: `KDInternalAccessGrant` wraps declarations whose visibility is widened to `TVisibility.TVInternal` based on `TProgram.accessGrants` (`KotlinAccessGrants.hx`). `KSDeclStorage` captures prepared local storage/extraction flags (`KotlinPreparedFunction.hx`).

#### 2.4.5 Swift (`SwiftExt`)

```haxe
package brbr.targets.swift.ast;

import brbr.tast.CoreAst;

enum SwiftAccessLevel {
	SALPublic;
	SALInternal;
	SALFilePrivate;
	SALPrivate;
	SALPackage;
}

enum SwiftWhereClause {
	SWCConforms(typeName:String, protocol:TType<SwiftTyExt>);
	SWCEqual(lhs:TType<SwiftTyExt>, rhs:TType<SwiftTyExt>);
}

enum SwiftCatchClause {
	SCCPattern(pattern:TPattern<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, body:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
	SCCDefault(errName:String, body:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
}

enum SwiftTyExt {
	STImplicitUnwrap(inner:TType<SwiftTyExt>);
	STInOut(inner:TType<SwiftTyExt>);
	STEscaping(fnTy:TType<SwiftTyExt>);
	STExistential(protocolName:String);
	STArraySlice(elem:TType<SwiftTyExt>);
}

enum SwiftDeclExt {
	SDAccessControl(level:SwiftAccessLevel, inner:TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>);
	SDIndirectEnum(decl:TEnumDecl<SwiftTyExt>);
	SDExtensionDecl(targetType:String, protocols:Array<String>, whereClauses:Array<SwiftWhereClause>, methods:Array<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
	SDProtocolConformance(typeName:String, protocolName:String, methods:Array<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
	SDThrowingFunc(fn:TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, isRethrows:Bool, errorDomains:Array<String>);
	SDHostEdgeHelper(edgeKey:String, needsSystemPackage:Bool, needsFoundationEssentials:Bool);
}

enum SwiftStmtExt {
	SSGuardLet(bindings:Array<{name:String, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>, elseBody:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
	SSIfLet(bindings:Array<{name:String, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>, thenBody:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, elseBody:Null<Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>>);
	SSDoCatchTyped(doBody:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, clauses:Array<SwiftCatchClause>);
	SSDefer(body:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
}

enum SwiftExprExt {
	SELabeledCall(callee:TCallTarget<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, args:Array<{label:Null<String>, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>);
	SETryExpr(kind:SwiftTryKind, inner:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>);
	SEInOut(inner:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>);
	SEForceUnwrap(inner:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>);
	SEOptionalChain(recv:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, member:String);
	SENilCoalesce(left:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, right:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>);
	SEIsCheck(inner:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, target:TType<SwiftTyExt>);
	SESwiftClosure(params:Array<TParam<SwiftTyExt>>, retType:Null<TType<SwiftTyExt>>, isEscaping:Bool, body:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
	SEStringInterp(parts:Array<String>, exprs:Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
}

enum SwiftTryKind {
	STKTrying;
	STKOptional;
	STKForce;
}
```

Note: Declaration-site `func foo(_ x: inout T)` uses `TParam.isInout:Bool` in Core (`SwiftInoutParams.hx`), throwing/rethrowing signatures use `SDThrowingFunc` (`SwiftFallibility.hx`), and System/FoundationEssentials host-edge imports use `SDHostEdgeHelper` (`SwiftHostEdges.hx`).

---

## 3. Centralized Invariants and Pre-Emission Semantic Passes

### 3.1 Centralized Symbol Ownership Table (`SymbolOwnershipTable`)

All five backends currently maintain separate copies of `RUNTIME_TYPE_NAMES`, `RESIDENT_MODULES`, `isGuaranteedStdModule`, `isResidentModule`, and local `collectNonExternTypes` loops. After refactoring, `brbr.pipeline.SymbolOwnershipTable` serves as the single authoritative table:

```haxe
package brbr.pipeline;

enum SymbolOwner {
	SORuntimeBuiltin(targetRuntimeFile:String);
	SOStdGuaranteed(moduleName:String);
	SOUserModule(moduleName:String);
	SOTestResident(moduleName:String);
	SOExtern(moduleName:String, targetSymbol:String);
	SOTopLevelFunc(moduleName:String, fnName:String);
}

typedef SymbolOwnershipEntry = {
	fullName:String,
	shortName:String,
	owner:SymbolOwner
}
```

Entries are registered in fixed precedence order (highest first; first registration claims the name, and later declarations with the same name must consult the table to skip or report a conflict):

1. `SORuntimeBuiltin`: Declared by each target's runtime manifest (for example `Int64Halves`, `BytesBuffer`, `BoringThrownErr`, `BoringResult`, `UStringFault`, `UString`, `TestFailure`, `Test`, `BoringArray`, `ReadOnlyArray`, `SortedMap*`, and `SortedSet*`).
2. `SOStdGuaranteed`: Standard library modules that are always emitted.
3. `SOTestResident`: Resident types emitted only in test builds (such as `TestCore` and `TestAnnotations`).
4. `SOUserModule` and `SOTopLevelFunc`: User source modules and `@:topLevel` / `@:free` top-level functions.
5. `SOExtern`: Deduplication is **namespace-aware** and uses `fullName` as the primary key across all 5 targets:
   - Namespaced targets (Rust, TypeScript, Dart, Kotlin) NEVER suppress an `SOExtern` solely because another module shares its `shortName`.
   - Flat-namespace targets (Swift) detect `shortName` collisions explicitly and resolve them via deterministic qualification/mangling (or emit a targeted diagnostic) instead of silently dropping extern declarations.
   - Any `SOExtern` whose `fullName` is already registered in tiers 1 through 4 is skipped uniformly, preventing duplicate-declaration failures like Swift `__extern__.swift` (F-05 and F-06).

`TCallTarget` construction also queries `SymbolOwnershipTable` directly: any call targeting `SOTopLevelFunc` produces `TCTFreeFunc(fnName, moduleName)`, removing F-04.

### 3.2 Unified File Routing and Path Resolution (`EmitPlan` and `ModulePathResolver`)

In Dart, `savedPath` and `filePath` diverged (F-07) and `applyTestUnitClosure` ran unconditionally (F-08) because disk output location and relative-import calculation did not share one data record.

```haxe
package brbr.pipeline;

typedef ModuleRoute = {
	moduleName:String,
	isTest:Bool,
	isTestSupport:Bool,
	outputRelPath:String,
	canonicalAbsPath:String
}

typedef EmitPlan = {
	target:TTarget,
	rootOutDir:String,
	testOutDir:Null<String>,
	enableTestPartition:Bool,
	routes:Array<ModuleRoute>
}
```

Mandatory rules:

1. Each module has exactly one `ModuleRoute` in `EmitPlan`.
2. `EmitSink` writes to disk using `route.outputRelPath` directly.
3. Every relative import is computed by `ModulePathResolver.relativeImport(fromRoute, toRoute)` from `canonicalAbsPath`. Backends must not manually concatenate `dartOutput + "/test/" + libRel`.
4. Test-unit closure reclassification (`applyTestUnitClosure`) runs only when `plan.enableTestPartition == true`.

### 3.3 Unified Test Lowering

To eliminate missed `Test.ok` bindings (F-09), Kotlin test-class helper rejections (F-10), and inconsistent `@:test` `Result` return handling, introduce a cross-target `TestLoweringPass` between `BIR` and `Core AST`:

1. **Unified test assertion enum**: Normalize every `std.Test` call before target AST construction into `TTestAssertKind` (`TAOk`, `TAAssert`, `TAEquals`, `TAEqualsFloat`, `TAFail`, and related assertion kinds). Each backend performs an exhaustive `switch` on this enum, so adding a new assertion method causes a compile-time error in any backend that omits it.
2. **Unified test-class member routing**:
   - Members annotated with `@:test` go into `DTestSuite.cases`.
   - `static` helpers inside a test class go into `DTestSuite.staticHelpers` (which the Kotlin printer places inside `companion object`).
   - Non-static `private` helpers inside a test class go into `DTestSuite.helpers`.
   - Only public, non-static members without `@:test` emit a diagnostic error.
3. **`@:test` signature and `Result` wrapper rule**: When a `@:test` function returns `Result<T, E>`, `TTestCase.returnsResult` is set to `true`. The printer emits the uniform failure-propagation wrapper (`match res { Err(e) => fail(e), Ok(_) => () }`) and removes scattered backend checks.

### 3.4 Integer Literal and Floating-Point Normalization

1. **Integer literal bounds normalization**: At the `BIR -> Core AST` boundary, construct `TLInt(canonicalDecimal, bits, isSigned)` from the target type's bit width and signedness:
   - Signed `i32` values outside `[-2147483648, 2147483647]` wrap via 32-bit two's complement into a canonical decimal string.
   - Unsigned `u32`/`u64` and signed `i64` values keep their original values, removing the `intStr.length == 10 && intStr > "2147483647"` string heuristic (eliminating F-03).
2. **IEEE 754 floating-point normalization**: `TLFloat(canonicalText, bits)` follows `docs/specs/float-precision-policy.md`, preserving explicit `f32` / `f64` bit widths and `FloatRole` in Core AST (`TTyFloat(bits, role)`). Values `-0.0`, `NaN`, and `Infinity` convert uniformly into each target language's canonical literal or constant expression. Note: sibling specs `boring/docs/specs/float-precision-policy.md`, `boring/docs/specs/target-semantic-policy.md`, and `tiqian/docs/cross-target-alignment.md` still cite legacy `packages/compiler/` paths and will be updated in Wave 0B (`WU-0B.7`).

### 3.5 IR Tree-Transform Passes (Replacing String Post-Processing and Emitter Mutable State)

Using Rust as the first example, every optimization currently mixed into `RustExpr.hx` (9,965 lines) and `ParenFold.hx` (544 lines) moves into standalone `TProgram<RustExt>` tree-transform passes executed in a fixed order:

| Pass name | Signature | Responsibility | Replaces |
| :--- | :--- | :--- | :--- |
| `RustMutInferPass` | `TProgram<RustExt> -> TProgram<RustExt>` | Walks `SAssign` and `REBorrowCall(_, true)` to infer which locals require `mut` | Inline tracking in `RustExpr.hx` |
| `RustBorrowRewritePass` | `TProgram<RustExt> -> TProgram<RustExt>` | Rewrites read-only receivers and parameters to `&T` borrows to remove unnecessary copies | Mixed logic in `RustPlaceBorrow.hx` and `RustExpr.hx` |
| `RustCloneElidePass` | `TProgram<RustExt> -> TProgram<RustExt>` | Uses last-use liveness analysis to remove redundant `REClone(...)` nodes | Text assembly in `RustLivenessMove.hx` |
| `RustVecOptPass` | `TProgram<RustExt> -> TProgram<RustExt>` | Detects loop upper bounds and `knownVecMinLen`, then rewrites to `REVecWithCapacity` and direct indexed writes | Mutable emitter fields in `RustExpr.hx` (F-15) |
| `RustConstPromotePass` | `TProgram<RustExt> -> TProgram<RustExt>` | Promotes pure scalar and constant static fields to `RDConstDecl` | `isScalarConstLiteralExpr` in `RustDecl.hx` |
| **Shared printer** | `TProgram<RustExt> -> String` | Emits the minimum necessary parentheses using `PrecedenceTable` | **Deletes `ParenFold.hx` (544 lines)** |

---
## 4. Shared Precedence-Aware Pretty Printer

### 4.1 Precedence Algorithm and `printExpr(e, parentPrec, side)`

The printer does not emit redundant parentheses and scan the finished string to remove them. It traverses top-down with the parent precedence and operand side:

```haxe
package brbr.printer;

enum Assoc {
	ALeft;
	ARight;
	ANone;
}

enum PrintSide {
	PSRoot;
	PSLeft;
	PSRight;
	PSOperand;
	PSCallee;
	PSReceiver;
	PSArg;
	PSCond;
}

typedef PrecEntry = {
	prec:Int,
	assoc:Assoc
}
```

Core rule `needsParens(childPrec, childAssoc, parentPrec, side)`:

1. If `side == PSRoot` or `side == PSArg`: no outer parentheses are needed.
2. If `side == PSCond`: no outer parentheses are needed for ordinary expressions (for `if (x)` and `while (x)`, `printStmt` writes the outer statement parentheses). **Context rule (Rust):** `REStructLit` inside `PSCond` (`if`/`while`/`match` scrutinee) MUST be wrapped: `if (Foo { x: 1 }) == y`.
3. If `side == PSCallee` and the child is `ELambda`, `REMoveClosure`, `EBlockExpr`, `REIfExpr`, `REMatchArm`, or `SESwiftClosure`: always add parentheses so the output is `(|| { ... })()`, preventing F-01.
4. If `side == PSReceiver` and the child is `ECast`, `EUnary`, `EBinary`, `ECond`, `EBlockExpr`, or `ELambda`: always add parentheses so the output is `(x as i32).abs()` and not `x as i32.abs()`.
5. **Context rule (TypeScript):** `TEInlineObjectLit` or `ERecordLit` used as the direct expression body (`TLBExpr`) of `ELambda` MUST be wrapped: `() => ({ a: 1 })`.
6. **Context rule (TypeScript `TS5076`):** `??` (`TENullishCoalesce`) MUST be parenthesized whenever its immediate parent or child is `&&` (`TBBoolAnd`) or `||` (`TBBoolOr`).
7. **Lexical rule (token-merging hazard):** Adjacent unary operators that would merge into a single lexer token (such as `-(-x)` and `+(+x)`) MUST be wrapped or separated so they never lex as `--` or `++`.
8. If `childPrec < parentPrec`: always add parentheses. (This subsumes Rust's unary-over-`as` case, emitting `-(x as i32)` automatically because `14 < 15`.)
9. If `childPrec == parentPrec`:
   - If `side == PSLeft` and `assoc == ARight`: add parentheses.
   - If `side == PSRight` and `assoc == ALeft`: add parentheses.
   - If `assoc == ANone` (for example chained comparisons `a < b < c`): add parentheses.
10. In all other cases, omit parentheses.

### 4.2 Complete Five-Target Operator Precedence Table

Higher numbers bind more tightly. `1` is the lowest expression precedence (statement, block, and closure boundaries) and `100` is the highest (literals, identifiers, and atoms). All five columns share a unified `1–20 + 100` numeric scale so every relative ordering inside each language is exact.

| Semantic category / Operator | Rust | TypeScript | Dart | Kotlin | Swift | Associativity |
| :--- | :---: | :---: | :---: | :---: | :---: | :--- |
| Closure / `match` / `if` expression / block | 1 | 1 | 1 | 1 | 1 | `ANone` |
| Assignment (`=`, `+=`, and compound forms) | 2 | 2 | 2 | 2 | 2 | `ARight` |
| Ternary conditional (`?:`) | 3 (`IfExpr`) | 3 | 3 | N/A | 3 | `ARight` |
| Null coalescing (`??`) | N/A | 4 (`TS5076` w/ `&&`/`\|\|`) | 4 | N/A | **10** | `ARight` (TS, Swift), **`ALeft`** (Dart) |
| Logical OR (`\|\|`) | 5 | 5 | 5 | 5 | 5 | `ALeft` |
| Logical AND (`&&`) | 6 | 6 | 6 | 6 | 6 | `ALeft` |
| Equality (`==`, `!=`, `===`, `!==`) | 7 | 7 | 7 | **7** | **7** | `ANone` (Rust, Dart, Swift), `ALeft` (TS, Kotlin) |
| Comparison (`<`, `<=`, `>`, `>=`) | 7 | 7 | **8** | **8** | **7** | `ANone` (Rust, Dart, Swift), `ALeft` (TS, Kotlin) |
| Type check (`is`, `is!`, `in`, `instanceof`) | N/A | **8** | **8** (`is`/`is!`) | **9** (`is`/`in`) | **11** (`is`) | `ANone` |
| Elvis (`?:`, Kotlin) | N/A | N/A | N/A | **10** | N/A | `ALeft` |
| Range (`..<`, `...`, Swift) | N/A | N/A | N/A | N/A | **12** | `ANone` |
| Bitwise OR (`\|`) | 8 | 9 | 9 | **11** (`or`) | **13** (`\|`) | `ALeft` |
| Bitwise XOR (`^`) | 9 | 10 | 10 | **11** (`xor`) | **13** (`^`) | `ALeft` |
| Bitwise AND (`&`) | 10 | 11 | 11 | **11** (`and`) | **14** (`&`) | `ALeft` |
| Shift (`<<`, `>>`, `>>>`) | 11 | 12 | 12 | **11** (`shl`/`shr`/`ushr`) | **15** (`<<`/`>>`) | `ALeft` |
| Addition and subtraction (`+`, `-`) | 12 | 13 | 13 | 13 | **13** | `ALeft` |
| Multiplication, division, and remainder (`*`, `/`, `%`) | 13 | 14 | 14 | **14** | **14** | `ALeft` |
| Type cast (`as`, `as?`, `as!`) | **14** | **8** | **8** (`as`) | **15** (`as`/`as?`) | **11** (`as`/`as?`/`as!`) | `ALeft` (Rust, TS, Kotlin, Swift), `ANone` (Dart) |
| Unary prefix (`-`, `!`, `~`, `&`, `*`, `typeof`) | **15** | **16** | **16** | **16** | **16** | `ARight` |
| Postfix (`()`, `[]`, `.`, `?`, `?.`, `!`, `!!`) | 16 | 17 | 17 | 17 | 17 | `ALeft` |
| Atom (`TLit`, `EIdent`, `EArrayLit`, `ETupleLit`) | 100 | 100 | 100 | 100 | 100 | `ANone` |

Important notes:

- **Rust**: `as` (`14`) binds more loosely than unary prefix `-`, `!`, `&`, and `*` (`15`). Thus `-x as i32` parses as `(-x) as i32`, whereas `-(x as i32)` is parenthesized automatically by `14 < 15`. Comparison/equality operators are `ANone`, so `(a as i32) < b` and `a < b < c` are parenthesized automatically.
- **TypeScript**: `as` sits at relational/type-check level **`8`** (below `+`/`-` `13` and `*`/`/` `14`), NOT `15`. `(a + b) as number` and `a + (b as number)` are both disambiguated strictly. Per **`TS5076`**, `??` (`TENullishCoalesce`) MUST always be parenthesized when its immediate parent or child is `&&` or `||`.
- **Dart**: `as`, `is`, `is!`, and relational operators (`<`, `<=`, `>`, `>=`) share level **`8`** (`ANone`, strictly below bitwise `9`, shifts `12`, `+`/`-` `13`, and `*`/`/` `14`, and above equality `==`/`!=` `7`). `??` is **`ALeft`** at level `4` (below `||` `5`, above `?:` `3`).
- **Kotlin**: Equality (`==`, `!=`, `===`, `!==` at **`7`**) is strictly BELOW Comparison (`<`, `<=`, `>`, `>=` at **`8`**). `in`/`is` sit at **`9`**, Elvis `?:` sits at **`10`** (below infix bitwise and above `in`/`is`), **ALL** infix bitwise operators (`or`, `xor`, `and`, `shl`, `shr`, `ushr`) share ONE single level **`11`** (`ALeft`) so `a or (b and c)` is always parenthesized, and `as`/`as?` sit at **`15`** (above `*`/`/` `14`, below unary `16`).
- **Swift**: `<<`/`>>` (`15`) > `*`/`/`/`%`/`&` (`14`) > `+`/`-`/`|`/`^` (`13`) > `..<`/`...` (`12`) > `as`/`is` (`11`) > `??` (`10`, `ARight`) > Comparison/Equality (`7`, `ANone`) > `&&` (`6`) > `||` (`5`) > `?:` (`3`, `ARight`) > Assignment (`2`, `ARight`).

### 4.3 Structured Indentation and `SourceWriter` (0-Byte Dual-Bootstrap Diff)

```haxe
package brbr.printer;

class SourceWriter {
	final buf:StringBuf;
	var indentLevel:Int;
	var atLineStart:Bool;
	final indentUnit:String;
	final requiredHelpers:Array<String>;
	final collectedImports:Array<TImport>;

	public function write(s:String):Void;
	public function writeln(s:String):Void;
	public function newline():Void;
	public function indent():Void;
	public function dedent():Void;
	public function requireHelper(key:String):Void;
	public function requireImport(imp:TImport):Void;
	public function finish():String;
}
```

Determinism guarantees:

1. `collectedImports` is strictly sorted and deduplicated by `(isTestOnly, kindOrder, sortKey, canonicalPath)`, eliminating traversal-order differences.
2. `requiredHelpers` is sorted lexicographically and deduplicated. In TS, `boringSha256` and `node:child_process` (`spawnSync`) are emitted only when present in `requiredHelpers`, keeping browser builds clean (eliminating F-11 and F-14).
3. Printing functions must never iterate over unordered hash maps or sort by pointer identity, keeping Stage-1 and Stage-2 output strictly byte-identical (0-byte diff).

---

## 5. Wave-Based Parallel Development Schedule, Verification Gates, and Regression Protection

### 5.1 Work Unit Execution Rules (Anti-Sandbagging Protocol)

The migration is decomposed into **Waves 0–5** so that **up to 10 subagents/engineers can execute concurrently per Wave** with zero merge conflicts and zero sandbagging:

1. **Bounded unit size**: Every Atomic Work Unit (`WU-X.Y`) touches **1–3 files** and roughly **150–450 LOC** (no 3,000-line monolith rewrites).
2. **Disjoint write sets**: Two WUs running concurrently inside the same Wave MUST have strictly disjoint file-write sets. Shared interfaces (`CoreAst.hx`, `*Ext.hx`, `SymbolOwnershipTable.hx`, `EmitPlan.hx`, `PrecedenceTable.hx`, `SourceWriter.hx`) freeze at their Wave exit gate before downstream Waves begin.
3. **Zero stubs / zero workarounds**: No string-passthrough placeholders, no `.unwrap()` / `.expect(...)`, no `Array<T>` boxing hacks for recursive AST types, and no dual-track legacy emitter leftovers after cutover.
4. **Mandatory per-WU verification + Wave Exit Gate**: Every WU ships with an explicit unit test or targeted check command. Every Wave ends with a hard gate: unit tests, 0-byte TS/Rust bootstrap diff, and real downstream native compilers on `tiqian`.

### 5.2 Atomic Parallel Work Units (Waves 0–5)

#### Wave 0A Compiler Prerequisites (3 parallel WUs, disjoint files)

| WU ID | Owned files (disjoint write set) | Deliverable | Per-WU verification |
| :--- | :--- | :--- | :--- |
| `WU-0A.1` | `Typer.hx` + typer tests | Check and report return value of discarded `unify()` calls (23 call sites total; 2 already checked at lines 2285 and 6709; remaining ~21 sites checked with `DiagCode.DCTyMismatch` + any latent test fixes) | `check.sh` typer suite |
| `WU-0A.2` | `brbr/targets/ts/TsDecl.hx:1535-1546`, `brbr/targets/rust/RustType.hx:461-476`, `brbr/targets/rust/RustDecl.hx:5418-5479` | Fix generic record `typedef` emission in TS (`TAnon` interface and `compare*` preserve `def.typeParams`) and Rust (remove `fail(t)` on generic `TTypedef`, preserve `def.typeParams` in `typedefDecl`, `impl Eq`/`Hash`, `compare_*`) | `bootstrap-ts.sh` + `bootstrap-rust.sh` + generic record typedef tests |
| `WU-0A.3` | `brbr/targets/rust/RustType.hx:190-344`, `brbr/targets/rust/RustDecl.hx:5137-5157, 5432` | Fix all 5 Rust generic/indirect-cycle `Box<T>` lowering gaps: `TParam` traversal, type-arg-aware `directEnumReachCache`, generic-arg-preserving `recursiveEnumField`, Tarjan SCC over `{enum, typedef/struct}`, and recursive boxing on `typedef` structs (no `Array<T>` workaround) | `bootstrap-rust.sh` + generic recursive typedef+enum tests |

**Gate 0A**: `check.sh` + `bootstrap-ts.sh` & `bootstrap-rust.sh` 0-byte diff + new generic recursive typedef+enum regression tests passing under both TS and Rust.

#### Wave 0B Frozen Core Base (8 parallel WUs, disjoint files)

| WU ID | Owned files (disjoint write set) | Deliverable | Per-WU verification |
| :--- | :--- | :--- | :--- |
| `WU-0B.1` | `brbr/tast/CoreAst.hx` | Frozen `TProgram`, `TFile`, `TType` (`TTyFloat`), `TDecl`, `TParam` (`isInout`), `TStmt` (`STryCatch`), spanned `TExpr` + `TExprKind`, `TCastKind`, `TLambdaBody` | `check.sh` compile check |
| `WU-0B.2` | `brbr/pipeline/SymbolOwnershipTable.hx` | Namespace-aware ownership table (`fullName` primary key; Swift flat-namespace collision resolution) | `BrbrTastTests` ownership cases |
| `WU-0B.3` | `brbr/pipeline/EmitPlan.hx`, `ModulePathResolver.hx` | Single authoritative `ModuleRoute` + `relativeImport`, `enableTestPartition` guard | `BrbrTastTests` path/partition cases |
| `WU-0B.4` | `brbr/printer/PrecedenceTable.hx` | Official-spec-verified `1–20 + 100` precedence table (Dart `as` at 8 / `??` `ALeft`, Kotlin infix bitwise at 11 / Equality 7 < Comparison 8, TS `TS5076`, Swift `PrecedenceGroup`) + `needsParens` context/lexical rules | `BrbrTastTests` precedence matrix |
| `WU-0B.5` | `brbr/printer/SourceWriter.hx` | Deterministic indented writer, sorted/deduped `collectedImports` and `requiredHelpers` | `BrbrTastTests` determinism cases |
| `WU-0B.6` | `brbr/passes/TestLoweringPass.hx`, `IntLitNormPass.hx` | Unified `TTestAssertKind` + `DTestSuite` routing + `TLInt` two's-complement normalization | `BrbrTastTests` test/int-lit cases |
| `WU-0B.7` | `docs/specs/float-precision-policy.md`, `docs/specs/target-semantic-policy.md`, `tiqian/docs/cross-target-alignment.md`, `boring.json`, `ShapingEvidenceJson.hx` | Sync legacy `packages/compiler/` paths to `packages/brbr/`; clean legacy `TestCollector` entries in `boring.json` and align `ShapingEvidenceJson.hx` | Doc link audit + `check.sh` |
| `WU-0B.8` | `BrbrTastTests.hx` | Golden 5-target printer & F-01–F-15 regression harness skeleton | `check.sh` harness run |

**Gate 0B**: `check.sh` + TS/Rust 0-byte bootstrap diff + Core interfaces frozen.

#### Wave 1 Five Dialect ASTs & Split Printers (10 parallel WUs 2 per target)

| WU ID | Target | Owned files | Deliverable |
| :--- | :--- | :--- | :--- |
| `WU-1.1` | Rust | `brbr/targets/rust/ast/RustExt.hx`, `RustPrinterTypeDecl.hx` | `RustExt` (with `RustAttr`) + type/decl printer |
| `WU-1.2` | Rust | `brbr/targets/rust/ast/RustPrinterStmtExpr.hx` | stmt/expr printer (`REStructLit` in `PSCond`, `REMoveClosure` callee parens) |
| `WU-1.3` | TS | `brbr/targets/ts/ast/TsExt.hx`, `TsPrinterTypeDecl.hx` | `TsExt` + type/decl printer |
| `WU-1.4` | TS | `brbr/targets/ts/ast/TsPrinterStmtExpr.hx` | stmt/expr printer (`TEInlineObjectLit` lambda body parens, `requiredHelpers`) |
| `WU-1.5` | Dart | `brbr/targets/dart/ast/DartExt.hx`, `DartPrinterTypeDecl.hx` | `DartExt` (with `TDartPattern`) + type/decl printer |
| `WU-1.6` | Dart | `brbr/targets/dart/ast/DartPrinterStmtExpr.hx` | stmt/expr printer (`case runtime.BoringErr(:final error):`, `is` vs `as`) |
| `WU-1.7` | Kotlin | `brbr/targets/kotlin/ast/KotlinExt.hx`, `KotlinPrinterTypeDecl.hx` | `KotlinExt` (with `KotlinWhenCond`) + type/decl printer (`companion object`) |
| `WU-1.8` | Kotlin | `brbr/targets/kotlin/ast/KotlinPrinterStmtExpr.hx` | stmt/expr printer (`?:` at 10, `as`/`as?` at 15, infix bitwise at 11, Equality 7 < Comparison 8) |
| `WU-1.9` | Swift | `brbr/targets/swift/ast/SwiftExt.hx`, `SwiftPrinterTypeDecl.hx` | `SwiftExt` (with `SwiftAccessLevel`, `SwiftWhereClause`, `SwiftCatchClause`) + type/decl printer |
| `WU-1.10` | Swift | `brbr/targets/swift/ast/SwiftPrinterStmtExpr.hx` | stmt/expr printer (`<<`/`>>` 15, `&` 14, `|`/`^` 13, `..<`/`...` 12, `as`/`is` 11, `??` 10) |

**Gate 1**: All 10 printer suites pass in `BrbrTastTests.hx`, and `bootstrap-rust.sh` confirms **zero `E0072`** across `CoreAst` + all five `*Ext` modules.

#### Wave 2A Rust Lowering & AST Transform Passes (10 parallel WUs) -> Wave 2B Rust Cutover (1 WU)

- **Wave 2A** (10 disjoint WUs in `brbr/targets/rust/lower/` and `brbr/targets/rust/passes/`):
  - `WU-2.1`: `RustLowerType.hx` (types, lifetimes, `TTyFloat`, generics)
  - `WU-2.2`: `RustLowerLitAndOp.hx` (`TLInt` bounds, `TLFloat`, unary/binary/cast ops)
  - `WU-2.3`: `RustLowerCallAndHost.hx` (`TCallTarget` via `SymbolOwnershipTable`, host calls)
  - `WU-2.4`: `RustLowerControl.hx` (`if`/`while`/`for`/`match`/`STryCatch`)
  - `WU-2.5`: `RustLowerDecl.hx` (structs, enums, impls, `DTestSuite`, `RustAttr`)
  - `WU-2.6`: `RustMutInferPass.hx` (`mut` inference)
  - `WU-2.7`: `RustBorrowRewritePass.hx` (read-only `&T` borrow rewrite)
  - `WU-2.8`: `RustCloneElidePass.hx` (last-use liveness `REClone` elision)
  - `WU-2.9`: `RustVecOptPass.hx` (`REVecWithCapacity`, bounded indexed writes)
  - `WU-2.10`: `RustConstPromotePass.hx` (scalar/constant promotion to `RDConstDecl`)
- **Wave 2B** (1 cutover WU, `WU-2.11`): Wire `RustCompiler.hx` to the new lowering + pass pipeline + printer, and **atomically delete `ParenFold.hx` (544 lines)**.

**Gate 2**: `check.sh` + `bootstrap-rust.sh` 0-byte diff + `tiqian` (507 modules) `cargo check` with 0 errors.

#### Wave 3A TS & Dart Lowering (10 parallel WUs 5 TS + 5 Dart) -> Wave 3B Cutover (2 parallel WUs)

- **Wave 3A**:
  - TS (5 WUs): `WU-3.1` `TsLowerType.hx`, `WU-3.2` `TsLowerExprCore.hx`, `WU-3.3` `TsLowerCallAndHost.hx`, `WU-3.4` `TsLowerDecl.hx`, `WU-3.5` `TsExternAndImports.hx` (`boringSha256`, `spawnSync` helper gating).
  - Dart (5 WUs): `WU-3.6` `DartLowerType.hx`, `WU-3.7` `DartLowerExprCore.hx`, `WU-3.8` `DartLowerCallAndHost.hx`, `WU-3.9` `DartLowerDecl.hx` (`TDartPattern`, `DTestSuite` + `Test.ok`), `WU-3.10` `DartPathAndImports.hx` (`EmitPlan` / `ModulePathResolver`).
- **Wave 3B** (2 parallel cutover WUs): `WU-3.11` wires `TsCompiler.hx`; `WU-3.12` wires `DartCompiler.hx`.

**Gate 3**: `tsc --strict --types []` on `tiqian` (0 errors), `bootstrap-ts.sh` 0-byte diff, `dart analyze` on `tiqian` (0 errors).

#### Wave 4A Kotlin & Swift Lowering (10 parallel WUs 5 Kotlin + 5 Swift) -> Wave 4B Cutover (2 parallel WUs)

- **Wave 4A**:
  - Kotlin (5 WUs): `WU-4.1` `KotlinLowerType.hx`, `WU-4.2` `KotlinLowerExprCore.hx`, `WU-4.3` `KotlinLowerCallAndHost.hx`, `WU-4.4` `KotlinLowerDecl.hx` (`companion object` + private helpers), `WU-4.5` `KotlinImportsAndGrants.hx`.
  - Swift (5 WUs): `WU-4.6` `SwiftLowerType.hx`, `WU-4.7` `SwiftLowerExprCore.hx`, `WU-4.8` `SwiftLowerCallAndHost.hx`, `WU-4.9` `SwiftLowerDecl.hx` (`SwiftAccessLevel`, `SwiftWhereClause`), `WU-4.10` `SwiftExternAndImports.hx` (global `SymbolOwnershipTable`, removing `RUNTIME_TYPE_NAMES` / `collectNonExternTypes` patches).
- **Wave 4B** (2 parallel cutover WUs): `WU-4.11` wires `KotlinCompiler.hx`; `WU-4.12` wires `SwiftCompiler.hx`.

**Gate 4**: `kotlinc` and `swiftc -typecheck` on `tiqian` (0 errors) + `kotlin-f32` / `swift-f32` conformance baseline closed.

#### Wave 5 Dead-Code Deletion & Final Verification (5 parallel cleanup WUs + Final Gate)

- `WU-5.1`: Delete legacy Rust string-emitter code (`RustExpr.hx`, `RustDecl.hx` legacy paths).
- `WU-5.2`: Delete legacy TypeScript string-emitter code.
- `WU-5.3`: Delete legacy Dart string-emitter code.
- `WU-5.4`: Delete legacy Kotlin string-emitter code.
- `WU-5.5`: Delete legacy Swift string-emitter code.

**Final Gate**: Full 4-layer gate suite passes with 0 errors across all 5 targets on all 507 `tiqian` modules.

### 5.3 Execution Cycle & Capacity Summary

| Wave | Max concurrent WUs | Estimated wall-clock cycle (10-way parallel) | Write-set isolation | Hard exit gate |
| :--- | :---: | :---: | :--- | :--- |
| Wave 0A | 3 | 1 cycle | Disjoint `Typer.hx`, TS/Rust generic typedef, Rust `Box<T>` SCC files | `check.sh` + 0-byte TS/Rust bootstrap + generic recursive typedef+enum tests |
| Wave 0B | 8 | 1 cycle | Disjoint core/pipeline/printer/pass/doc/harness files | `check.sh` + 0-byte TS/Rust bootstrap; Core frozen |
| Wave 1 | 10 | 1 cycle | 2 disjoint AST/printer files per target | 10 printer suites pass + zero `E0072` in Rust bootstrap |
| Wave 2A / 2B | 10 / 1 | 2 cycles | 5 lower + 5 pass modules; then `RustCompiler.hx` + delete `ParenFold.hx` | `bootstrap-rust.sh` 0-byte diff + `tiqian` `cargo check` |
| Wave 3A / 3B | 10 / 2 | 2 cycles | 5 TS + 5 Dart lower modules; then 2 independent compilers | `bootstrap-ts.sh` 0-byte diff + `tsc --strict` + `dart analyze` |
| Wave 4A / 4B | 10 / 2 | 2 cycles | 5 Kotlin + 5 Swift lower modules; then 2 independent compilers | `kotlinc` + `swiftc` + `kotlin-f32`/`swift-f32` conformance |
| Wave 5 | 5 | 1 cycle | 1 legacy cleanup WU per target | Full 4-layer gate (5/5 native compilers on 507 modules) |

### 5.4 Four-Layer Verification Gates

Every Wave exit gate runs the applicable layers below, and Wave 5 runs all four:

| Layer | Command / Check | Pass criterion |
| :--- | :--- | :--- |
| Layer 1: Unit tests | `check.sh` (1,099 × 2) | 0 failures |
| Layer 2: Dual-bootstrap determinism | `bootstrap-ts.sh` and `bootstrap-rust.sh` | **0-byte diff** between Stage-1 and Stage-2 output |
| Layer 3: Cross-target parity | `cli-cross-target.ts`, `cross-target.ts`, `float-canonical-conformance.ts` | Exact parity across all 5 targets with zero floating-point canonicalization drift |
| Layer 4: Full downstream compilation | Native compilers on all 507 `tiqian` modules: `tsc --strict --types []`, `cargo check`, `dart analyze`, `kotlinc`, `swiftc` | 0 errors across 5/5 native compilers (a `driver.js gen` exit code of 0 alone does not count as passing) |

### 5.5 Current `boring` and `tiqian` Status and Remaining Open Items

Wave 4H-T18 to T20 status: **All 5 targets (Rust, TypeScript, Dart, Kotlin, and Swift) now compile the full 507-file `tiqian` project with 0 native compiler errors** (`cargo check`, `tsc --strict`, `dart analyze`, `kotlinc`, and `swiftc -typecheck`). Recent commits closing the remaining target errors: `083c7a32e` (Rust), `07d419b72` (Dart), `3aaba93b9` (TypeScript), `48e25f3e6` (Kotlin), and `abbe9c79e` (Swift).

Remaining known open items in the repository, mapped to their closing Wave:

1. `Typer.hx` silently discards the return value of `unify()` (closed in `WU-0A.1`).
2. `ShapingEvidenceJson.hx` cleanup and consistency alignment (closed in `WU-0B.7`).
3. Cleanup of legacy `TestCollector` entries in `boring.json` (closed in `WU-0B.7`).
4. Alignment and closure of `.jsonl` baseline and conformance cases for `kotlin-f32` and `swift-f32` (closed in Gate 4).
