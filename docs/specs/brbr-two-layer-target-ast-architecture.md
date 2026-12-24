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

#### `packages/brbr/src/` (121 files, 102,382 lines)

| Subdirectory / Group | Files | Lines | Share | Key files (lines) |
| :--- | ---: | ---: | ---: | :--- |
| Top-level CLI and tests | 4 | 5,817 | 5.7% | `BrbrCli.hx` (173), `BrbrTests.hx` (691), `BrbrPassesTests.hx` (1,348), `BrbrTsTests.hx` (3,605) |
| `brbr/host/` | 1 | 201 | 0.2% | `HostIo.hx` (201) |
| `brbr/ir/` | 1 | 247 | 0.2% | `IrView.hx` (247) |
| `brbr/passes/` | 11 | 5,203 | 5.1% | `ExprNorm.hx` (1,208), `AnonStructPass.hx` (657), `ResultBoundary.hx` (624), `PipelineExpandPass.hx` (621), `EnumQueryPass.hx` (459), `DeadLocalPass.hx` (428), `DefaultArgPass.hx` (392), `ReadOnlyArrayIterPass.hx` (302), `ConstantFoldPass.hx` (245), `TestCollectorPass.hx` (196), `CommonPasses.hx` (71) |
| `brbr/pipeline/` | 3 | 427 | 0.4% | `CompileContext.hx` (162), `Pipeline.hx` (154), `EmitSink.hx` (111) |
| `brbr/policy/` | 13 | 3,024 | 3.0% | `SemanticPolicy.hx` (1,063), `PolicyQueries.hx` (794), `FloatPrecisionPolicy.hx` (240), `PlaceWritePolicy.hx` (207), `AssignTargetPlan.hx` (155), `FusionPlan.hx` (140), `ValueTypePlan.hx` (90), `ComparatorPlan.hx` (86), `VarFusionPlan.hx` (83), `PlacePlan.hx` (67), `Destination.hx` (38), `LoweredValue.hx` (34), `FloatPrecision.hx` (27) |
| `brbr/targets/rust/` | 26 | 30,942 | 30.2% | `RustExpr.hx` (9,933), `RustDecl.hx` (5,795), `RustRuntime.hx` (3,540), `RustBackendTests.hx` (1,790), `RustOwnershipSummary.hx` (1,678), `RustType.hx` (1,436), `RustCompiler.hx` (1,322), `RustLivenessMove.hx` (827), `ParenFold.hx` (544), `RustEmissionState.hx` (505), `RustPlaceBorrow.hx` (500), `RustImports.hx` (494), `RustStaticCompound.hx` (478), `RustShapeParse.hx` (454), `RustSymbols.hx` (318), `DeadInitializerMatchFusion.hx` (318), `LoopCounterGuard.hx` (300), `RustConversions.hx` (137), `ErrorDomainRegistry.hx` (121), `RustStaticRealization.hx` (118), `PackageDependencies.hx` (107), `RustEmissionPlan.hx` (97), `RustTestBinding.hx` (48), `GatedValueCopy.hx` (43), `RustShape.hx` (27), `StaticRealizationMode.hx` (12) |
| `brbr/targets/swift/` | 22 | 17,700 | 17.3% | `SwiftExpr.hx` (6,014), `SwiftDecl.hx` (2,200), `SwiftBackendTests.hx` (1,981), `SwiftCompiler.hx` (1,419), `SwiftRuntime.hx` (1,170), `SwiftType.hx` (648), `SwiftFallibility.hx` (569), `SwiftHostEdges.hx` (494), `SwiftInoutParams.hx` (467), `SwiftInterop.hx` (461), `SwiftComparisonPlan.hx` (412), `SwiftTestHelper.hx` (384), `SwiftTestTypes.hx` (230), `SwiftArrayBoundary.hx` (209), `SwiftCoerce.hx` (208), `SwiftImports.hx` (188), `AccessGrants.hx` (183), `PackageDependencies.hx` (137), `SwiftParameterPlan.hx` (137), `OutputPaths.hx` (78), `SwiftNameEscape.hx` (74), `SwiftTestBinding.hx` (37) |
| `brbr/targets/kotlin/` | 16 | 14,121 | 13.8% | `KotlinExpr.hx` (4,799), `KotlinDecl.hx` (3,442), `KotlinBackendTests.hx` (1,541), `KotlinCompiler.hx` (1,420), `KotlinRuntime.hx` (923), `KotlinType.hx` (412), `KotlinImports.hx` (346), `KotlinPreparedFunction.hx` (270), `KotlinEmissionState.hx` (252), `KotlinCoerce.hx` (215), `KotlinComparisonPlan.hx` (200), `PackageDependencies.hx` (110), `KotlinAccessGrants.hx` (93), `KotlinNameEscape.hx` (44), `KotlinTestBinding.hx` (37), `KotlinTestMeta.hx` (17) |
| `brbr/targets/dart/` | 13 | 13,494 | 13.2% | `DartExpr.hx` (4,876), `DartDecl.hx` (2,314), `DartBackendTests.hx` (1,567), `DartCompiler.hx` (1,486), `DartRuntime.hx` (866), `DartTestHelper.hx` (580), `DartComparisonPlan.hx` (477), `DartType.hx` (429), `DartImports.hx` (375), `DartTestTypes.hx` (213), `DartCoerce.hx` (163), `PackageDependencies.hx` (113), `DartTestBinding.hx` (35) |
| `brbr/targets/ts/` | 11 | 11,206 | 10.9% | `TsExpr.hx` (5,115), `TsDecl.hx` (1,764), `TsCompiler.hx` (1,193), `TsRuntime.hx` (930), `TsImports.hx` (803), `TsStringBufParams.hx` (429), `TsType.hx` (391), `TsMarkedNames.hx` (215), `ExternBindings.hx` (210), `PackageDependencies.hx` (117), `TsTestBinding.hx` (39) |
| **Total** | **121** | **102,382** | **100%** | 5 backends total 88 files, 87,463 lines (**85.4%** of `brbr`) |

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
       * Concatenate target source strings directly (*Expr.hx total 30,737 lines; *Decl.hx total 15,515 lines)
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
| F-15 | `ada9a0576` | Rust hot-loop optimizations (`const` promotion, borrow elimination, `Vec` bounded writes) were written directly into `RustExpr.hx` (now 9,933 lines) | `RustDecl.hx`, `RustExpr.hx` | No standalone IR tree-transform passes; every optimization adds mutable state fields (`knownVecMinLen`, `activeRangeBounds`) to the string emitter |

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

typedef TProgram<TDeclExt, TStmtExt, TExprExt, TTyExt> = {
	target:TTarget,
	files:Array<TFile<TDeclExt, TStmtExt, TExprExt, TTyExt>>,
	entryPoint:Null<String>,
	testEntries:Array<String>
}
```

Key invariant: `TFile.outputPath` is the single authoritative path for both disk output and relative-import calculation, eliminating the split between `savedPath` and `filePath`.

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
	TSFloat32;
	TSFloat64;
	TSString;
	TSChar;
	TSBytes;
	TSNever;
	TSUnit;
}

typedef TTypeParam = {
	name:String,
	bounds:Array<String>
}

typedef TFnParamType<TTyExt> = {
	name:Null<String>,
	ty:TType<TTyExt>,
	isOptional:Bool
}

enum TType<TTyExt> {
	TTyScalar(scalar:TScalarType, floatRole:FloatRole);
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
	span:IrSpan
}

typedef TField<TExprExt, TTyExt> = {
	name:String,
	ty:TType<TTyExt>,
	visibility:TVisibility,
	mutability:TMutability,
	isStatic:Bool,
	init:Null<TExpr<TExprExt, TTyExt>>,
	span:IrSpan
}

typedef TFunc<TStmtExt, TExprExt, TTyExt> = {
	name:String,
	visibility:TVisibility,
	typeParams:Array<TTypeParam>,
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

typedef TStructDecl<TDeclExt, TStmtExt, TExprExt, TTyExt> = {
	fullName:String,
	name:String,
	visibility:TVisibility,
	isValueType:Bool,
	isDataClass:Bool,
	isFinal:Bool,
	typeParams:Array<TTypeParam>,
	superType:Null<TType<TTyExt>>,
	interfaces:Array<TType<TTyExt>>,
	ctor:Null<TFunc<TStmtExt, TExprExt, TTyExt>>,
	fields:Array<TField<TExprExt, TTyExt>>,
	methods:Array<TFunc<TStmtExt, TExprExt, TTyExt>>,
	statics:Array<TField<TExprExt, TTyExt>>,
	staticMethods:Array<TFunc<TStmtExt, TExprExt, TTyExt>>,
	span:IrSpan
}

typedef TInterfaceDecl<TStmtExt, TExprExt, TTyExt> = {
	fullName:String,
	name:String,
	visibility:TVisibility,
	typeParams:Array<TTypeParam>,
	superInterfaces:Array<TType<TTyExt>>,
	fields:Array<{name:String, ty:TType<TTyExt>, isReadOnly:Bool}>,
	methods:Array<TFunc<TStmtExt, TExprExt, TTyExt>>,
	span:IrSpan
}

typedef TEnumDecl<TTyExt> = {
	fullName:String,
	name:String,
	visibility:TVisibility,
	typeParams:Array<TTypeParam>,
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
	DClass(decl:TStructDecl<TDeclExt, TStmtExt, TExprExt, TTyExt>);
	DInterface(decl:TInterfaceDecl<TStmtExt, TExprExt, TTyExt>);
	DEnum(decl:TEnumDecl<TTyExt>);
	DFunc(fn:TFunc<TStmtExt, TExprExt, TTyExt>);
	DConst(field:TField<TExprExt, TTyExt>);
	DTypeAlias(name:String, visibility:TVisibility, typeParams:Array<TTypeParam>, target:TType<TTyExt>, span:IrSpan);
	DTestSuite(name:String, helpers:Array<TFunc<TStmtExt, TExprExt, TTyExt>>, staticHelpers:Array<TFunc<TStmtExt, TExprExt, TTyExt>>, cases:Array<TTestCase<TStmtExt, TExprExt, TTyExt>>, span:IrSpan);
	DExt(ext:TDeclExt);
}
```

#### 2.3.4 Core Statement Nodes `TStmt<TStmtExt, TExprExt, TTyExt>`

```haxe
typedef TSwitchArm<TStmtExt, TExprExt, TTyExt> = {
	pattern:TPattern<TExprExt, TTyExt>,
	guard:Null<TExpr<TExprExt, TTyExt>>,
	body:Array<TStmt<TStmtExt, TExprExt, TTyExt>>
}

enum TPattern<TExprExt, TTyExt> {
	PWildcard;
	PBind(name:String, isMutable:Bool);
	PLit(expr:TExpr<TExprExt, TTyExt>);
	PEnum(enumName:String, variantName:String, args:Array<TPattern<TExprExt, TTyExt>>);
	PRecord(fields:Array<{name:String, pattern:TPattern<TExprExt, TTyExt>}>);
	POr(patterns:Array<TPattern<TExprExt, TTyExt>>);
}

enum TStmt<TStmtExt, TExprExt, TTyExt> {
	SLocal(name:String, ty:Null<TType<TTyExt>>, mutability:TMutability, init:Null<TExpr<TExprExt, TTyExt>>, span:IrSpan);
	SAssign(target:TExpr<TExprExt, TTyExt>, op:Null<TBinOp>, value:TExpr<TExprExt, TTyExt>, span:IrSpan);
	SExpr(expr:TExpr<TExprExt, TTyExt>, span:IrSpan);
	SIf(cond:TExpr<TExprExt, TTyExt>, thenBranch:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, elseBranch:Null<Array<TStmt<TStmtExt, TExprExt, TTyExt>>>, span:IrSpan);
	SWhile(cond:TExpr<TExprExt, TTyExt>, body:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, span:IrSpan);
	SDoWhile(body:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, cond:TExpr<TExprExt, TTyExt>, span:IrSpan);
	SForIter(itemName:String, iter:TExpr<TExprExt, TTyExt>, body:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, span:IrSpan);
	SForRange(itemName:String, start:TExpr<TExprExt, TTyExt>, end:TExpr<TExprExt, TTyExt>, inclusive:Bool, body:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, span:IrSpan);
	SSwitch(subject:TExpr<TExprExt, TTyExt>, arms:Array<TSwitchArm<TStmtExt, TExprExt, TTyExt>>, defaultArm:Null<Array<TStmt<TStmtExt, TExprExt, TTyExt>>>, span:IrSpan);
	SReturn(value:Null<TExpr<TExprExt, TTyExt>>, span:IrSpan);
	SThrow(value:TExpr<TExprExt, TTyExt>, span:IrSpan);
	SBreak(span:IrSpan);
	SContinue(span:IrSpan);
	SBlock(stmts:Array<TStmt<TStmtExt, TExprExt, TTyExt>>, span:IrSpan);
	SComment(text:String);
	SExt(ext:TStmtExt);
}
```

#### 2.3.5 Core Expression Nodes `TExpr<TExprExt, TTyExt>`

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

enum TLit {
	TLInt(value:String, bits:Int, isSigned:Bool);
	TLFloat(canonicalText:String, bits:Int);
	TLBool(value:Bool);
	TLString(value:String);
	TLChar(codePoint:Int);
	TLNull;
}

enum TCallTarget<TExprExt, TTyExt> {
	TCTFreeFunc(name:String, moduleName:Null<String>);
	TCTMethod(recv:TExpr<TExprExt, TTyExt>, name:String);
	TCTStaticMethod(typeName:String, name:String);
	TCTClosure(callee:TExpr<TExprExt, TTyExt>);
	TCTNew(typeName:String, typeArgs:Array<TType<TTyExt>>);
}

enum TExpr<TExprExt, TTyExt> {
	ELit(lit:TLit, ty:TType<TTyExt>);
	EIdent(name:String, ty:TType<TTyExt>);
	EQualifiedIdent(qualifier:String, name:String, ty:TType<TTyExt>);
	EField(recv:TExpr<TExprExt, TTyExt>, name:String, ty:TType<TTyExt>);
	EIndex(recv:TExpr<TExprExt, TTyExt>, index:TExpr<TExprExt, TTyExt>, ty:TType<TTyExt>);
	ECall(target:TCallTarget<TExprExt, TTyExt>, args:Array<TExpr<TExprExt, TTyExt>>, ty:TType<TTyExt>);
	EUnary(op:TUnOp, operand:TExpr<TExprExt, TTyExt>, ty:TType<TTyExt>);
	EBinary(op:TBinOp, left:TExpr<TExprExt, TTyExt>, right:TExpr<TExprExt, TTyExt>, ty:TType<TTyExt>);
	EArrayLit(elems:Array<TExpr<TExprExt, TTyExt>>, ty:TType<TTyExt>);
	ETupleLit(elems:Array<TExpr<TExprExt, TTyExt>>, ty:TType<TTyExt>);
	ERecordLit(typeName:Null<String>, fields:Array<{name:String, value:TExpr<TExprExt, TTyExt>}>, ty:TType<TTyExt>);
	ECond(cond:TExpr<TExprExt, TTyExt>, thenExpr:TExpr<TExprExt, TTyExt>, elseExpr:TExpr<TExprExt, TTyExt>, ty:TType<TTyExt>);
	ECast(expr:TExpr<TExprExt, TTyExt>, targetType:TType<TTyExt>);
	ELambda(params:Array<TParam<TTyExt>>, retType:TType<TTyExt>, body:TExpr<TExprExt, TTyExt>, ty:TType<TTyExt>);
	EBlockExpr(stmts:Array<TExpr<TExprExt, TTyExt>>, tail:TExpr<TExprExt, TTyExt>, ty:TType<TTyExt>);
	EExt(ext:TExprExt, ty:TType<TTyExt>);
}
```

Key invariant: `TLInt(value, bits, isSigned)` carries explicit bit width (`8`, `16`, `32`, or `64`) and signedness on the AST node itself, removing every decimal string-length guess. `EBlockExpr` and `ELambda` are distinct node types, so the printer can determine precedence and outer parentheses directly.

---
### 2.4 Complete Five-Target Dialect Layer (`Ext`) Definitions

Each target defines four algebraic enums (`TypeExt`, `DeclExt`, `StmtExt`, and `ExprExt`). Target-specific semantics must never be pushed into `Core` nodes or string templates.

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
	RTOption(inner:TType<RustTyExt>);
	RTResult(ok:TType<RustTyExt>, err:TType<RustTyExt>);
	RTNamedWithLifetime(name:String, lifetime:String, args:Array<TType<RustTyExt>>);
}

enum RustDeclExt {
	RDAttr(attrText:String, inner:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>);
	RDImplBlock(typeName:String, typeParams:Array<TTypeParam>, methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>, consts:Array<TField<RustExprExt, RustTyExt>>);
	RDTraitImpl(traitName:String, typeName:String, typeParams:Array<TTypeParam>, methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>);
	RDConstDecl(name:String, ty:TType<RustTyExt>, value:TExpr<RustExprExt, RustTyExt>, visibility:TVisibility);
	RDStaticLazyLock(name:String, ty:TType<RustTyExt>, init:TExpr<RustExprExt, RustTyExt>, isMutex:Bool);
	RDModDecl(name:String, isPublic:Bool);
	RDDerive(traits:Array<String>, inner:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>);
}

enum RustStmtExt {
	RSLetElse(pattern:TPattern<RustExprExt, RustTyExt>, init:TExpr<RustExprExt, RustTyExt>, elseBody:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>);
	RSMatchArmBlock(pattern:TPattern<RustExprExt, RustTyExt>, guard:Null<TExpr<RustExprExt, RustTyExt>>, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>);
	RSMutAssign(target:TExpr<RustExprExt, RustTyExt>, value:TExpr<RustExprExt, RustTyExt>);
	RSLoop(body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>);
	RSExprTail(expr:TExpr<RustExprExt, RustTyExt>);
}

enum RustExprExt {
	RERef(isMut:Bool, inner:TExpr<RustExprExt, RustTyExt>);
	REDeref(inner:TExpr<RustExprExt, RustTyExt>);
	REClone(inner:TExpr<RustExprExt, RustTyExt>);
	REMoveClosure(params:Array<TParam<RustTyExt>>, retType:Null<TType<RustTyExt>>, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>);
	REClosure(params:Array<TParam<RustTyExt>>, retType:Null<TType<RustTyExt>>, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>);
	RETryOp(inner:TExpr<RustExprExt, RustTyExt>);
	REAsCast(inner:TExpr<RustExprExt, RustTyExt>, target:TType<RustTyExt>);
	RERcRefCellNew(inner:TExpr<RustExprExt, RustTyExt>);
	REBorrowCall(recv:TExpr<RustExprExt, RustTyExt>, isMut:Bool);
	REVecMacro(elems:Array<TExpr<RustExprExt, RustTyExt>>);
	REVecWithCapacity(cap:TExpr<RustExprExt, RustTyExt>);
	REFormatMacro(fmt:String, args:Array<TExpr<RustExprExt, RustTyExt>>);
	REMatchArm(subject:TExpr<RustExprExt, RustTyExt>, arms:Array<{pat:TPattern<RustExprExt, RustTyExt>, guard:Null<TExpr<RustExprExt, RustTyExt>>, value:TExpr<RustExprExt, RustTyExt>}>);
	REBlock(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, tail:Null<TExpr<RustExprExt, RustTyExt>>);
	REIfExpr(cond:TExpr<RustExprExt, RustTyExt>, thenExpr:TExpr<RustExprExt, RustTyExt>, elseExpr:TExpr<RustExprExt, RustTyExt>);
	REStructLit(typeName:String, fields:Array<{name:String, value:TExpr<RustExprExt, RustTyExt>}>, spread:Null<TExpr<RustExprExt, RustTyExt>>);
	REPathCall(segments:Array<String>, args:Array<TExpr<RustExprExt, RustTyExt>>);
	REUnsafe(body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>);
}
```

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
	TTVoid;
}

enum TsDeclExt {
	TDExportModifier(isDefault:Bool, inner:TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>);
	TDTypeAliasExport(name:String, typeParams:Array<TTypeParam>, target:TType<TsTyExt>);
	TDRuntimeHelperDecl(helperKey:String, sourceBody:String);
	TDTaggedUnionDecl(name:String, typeParams:Array<TTypeParam>, variants:Array<{tag:String, fields:Array<{name:String, ty:TType<TsTyExt>}>}>);
}

enum TsStmtExt {
	TSConstDestruct(names:Array<String>, init:TExpr<TsExprExt, TsTyExt>);
	TSTaggedUnionSwitch(subject:TExpr<TsExprExt, TsTyExt>, tagField:String, cases:Array<{tag:String, body:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>}>, defaultBody:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>>);
	TSTryCatch(tryBody:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>, errName:String, catchBody:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>);
	TSForOf(itemName:String, iter:TExpr<TsExprExt, TsTyExt>, body:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>);
}

enum TsExprExt {
	TENonNullAssert(inner:TExpr<TsExprExt, TsTyExt>);
	TEAsCast(inner:TExpr<TsExprExt, TsTyExt>, target:TType<TsTyExt>);
	TETypeof(inner:TExpr<TsExprExt, TsTyExt>);
	TEInlineObjectLit(fields:Array<{name:String, value:TExpr<TsExprExt, TsTyExt>, isShorthand:Bool}>);
	TERuntimeHelperCall(helperKey:String, args:Array<TExpr<TsExprExt, TsTyExt>>);
	TEOptionalChain(recv:TExpr<TsExprExt, TsTyExt>, member:String);
	TENullishCoalesce(left:TExpr<TsExprExt, TsTyExt>, right:TExpr<TsExprExt, TsTyExt>);
	TEStrictEq(left:TExpr<TsExprExt, TsTyExt>, right:TExpr<TsExprExt, TsTyExt>, negated:Bool);
	TETemplateLit(parts:Array<String>, exprs:Array<TExpr<TsExprExt, TsTyExt>>);
	TEArrowFn(params:Array<TParam<TsTyExt>>, retType:Null<TType<TsTyExt>>, body:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>);
	TEMathFround(inner:TExpr<TsExprExt, TsTyExt>);
}
```

`TERuntimeHelperCall("boringSha256", args)` and `TERuntimeHelperCall("processRun", args)` represent runtime helpers as first-class AST nodes. The collection pass walks `TProgram` to populate `requiredHelpers`, which automatically decides whether to emit pure JS `boringSha256` or a conditional `import { spawnSync } from "node:child_process"`.

#### 2.4.3 Dart (`DartExt`)

```haxe
package brbr.targets.dart.ast;

import brbr.tast.CoreAst;

enum DartTyExt {
	DTNullable(inner:TType<DartTyExt>);
	DTFutureOr(inner:TType<DartTyExt>);
	DTRecord(positional:Array<TType<DartTyExt>>, named:Array<{name:String, ty:TType<DartTyExt>}>);
	DTFunction(params:Array<TType<DartTyExt>>, named:Array<{name:String, ty:TType<DartTyExt>, required:Bool}>, ret:TType<DartTyExt>);
}

enum DartDeclExt {
	DDPart(relPath:String);
	DDPartOf(libraryPath:String);
	DDPrefixedImport(relPath:String, prefix:String);
	DDSealedClass(name:String, typeParams:Array<TTypeParam>, variants:Array<TStructDecl<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>>);
	DDExtensionDecl(name:Null<String>, onType:TType<DartTyExt>, methods:Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>);
	DDMixinDecl(name:String, methods:Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>);
}

enum DartStmtExt {
	DSLateVar(name:String, ty:TType<DartTyExt>, init:Null<TExpr<DartExprExt, DartTyExt>>);
	DSFinalVar(name:String, ty:Null<TType<DartTyExt>>, init:TExpr<DartExprExt, DartTyExt>);
	DSSwitchPattern(subject:TExpr<DartExprExt, DartTyExt>, arms:Array<{pattern:String, guard:Null<TExpr<DartExprExt, DartTyExt>>, body:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>}>, defaultBody:Null<Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>>);
	DSTryCatch(tryBody:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>, errName:String, catchType:Null<TType<DartTyExt>>, catchBody:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>);
}

enum DartExprExt {
	DENullAssert(inner:TExpr<DartExprExt, DartTyExt>);
	DEAsCast(inner:TExpr<DartExprExt, DartTyExt>, target:TType<DartTyExt>);
	DEIsCheck(inner:TExpr<DartExprExt, DartTyExt>, target:TType<DartTyExt>, negated:Bool);
	DEIfNull(left:TExpr<DartExprExt, DartTyExt>, right:TExpr<DartExprExt, DartTyExt>);
	DEConditionalAccess(recv:TExpr<DartExprExt, DartTyExt>, member:String);
	DECascade(recv:TExpr<DartExprExt, DartTyExt>, ops:Array<TExpr<DartExprExt, DartTyExt>>);
	DEPrefixedRef(prefix:String, name:String);
	DEConstLit(inner:TExpr<DartExprExt, DartTyExt>);
	DESwitchExpr(subject:TExpr<DartExprExt, DartTyExt>, arms:Array<{pattern:String, value:TExpr<DartExprExt, DartTyExt>}>);
}
```

For example, `case runtime.BoringErr(:final error):` is represented directly by `DSSwitchPattern`, keeping its symbol prefix aligned with `DDPrefixedImport("runtime.dart", "runtime")`.

#### 2.4.4 Kotlin (`KotlinExt`)

```haxe
package brbr.targets.kotlin.ast;

import brbr.tast.CoreAst;

enum KotlinTyExt {
	KTNullable(inner:TType<KotlinTyExt>);
	KTNonNull(inner:TType<KotlinTyExt>);
	KTStarProjection;
	KTVariance(isOut:Bool, inner:TType<KotlinTyExt>);
}

enum KotlinDeclExt {
	KDDataClass(decl:TStructDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>);
	KDSealedInterface(name:String, typeParams:Array<TTypeParam>, members:Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>>);
	KDSealedClass(name:String, typeParams:Array<TTypeParam>, members:Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>>);
	KDCompanionObject(fields:Array<TField<KotlinExprExt, KotlinTyExt>>, methods:Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>);
	KDObjectDecl(name:String, fields:Array<TField<KotlinExprExt, KotlinTyExt>>, methods:Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>);
	KDAnnotation(name:String, args:Array<String>, inner:TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>);
	KDPackageHeader(packName:String);
}

enum KotlinStmtExt {
	KSValDecl(name:String, ty:Null<TType<KotlinTyExt>>, init:TExpr<KotlinExprExt, KotlinTyExt>);
	KSVarDecl(name:String, ty:Null<TType<KotlinTyExt>>, init:Null<TExpr<KotlinExprExt, KotlinTyExt>>);
	KSSmartCastGuard(localName:String, targetType:TType<KotlinTyExt>, body:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>);
	KSTryCatch(tryBody:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>, errName:String, catchType:TType<KotlinTyExt>, catchBody:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>);
}

enum KotlinExprExt {
	KESafeCall(recv:TExpr<KotlinExprExt, KotlinTyExt>, member:String);
	KEElvis(left:TExpr<KotlinExprExt, KotlinTyExt>, right:TExpr<KotlinExprExt, KotlinTyExt>);
	KENotNull(inner:TExpr<KotlinExprExt, KotlinTyExt>);
	KEIsCheck(inner:TExpr<KotlinExprExt, KotlinTyExt>, target:TType<KotlinTyExt>, negated:Bool);
	KEAsCast(inner:TExpr<KotlinExprExt, KotlinTyExt>, target:TType<KotlinTyExt>, safe:Bool);
	KEWhenExpr(subject:Null<TExpr<KotlinExprExt, KotlinTyExt>>, branches:Array<{cond:String, value:TExpr<KotlinExprExt, KotlinTyExt>}>, elseExpr:Null<TExpr<KotlinExprExt, KotlinTyExt>>);
	KELabeledCall(recv:Null<TExpr<KotlinExprExt, KotlinTyExt>>, name:String, args:Array<{label:Null<String>, value:TExpr<KotlinExprExt, KotlinTyExt>}>);
	KEClassRef(typeName:String);
	KEArrayGet(recv:TExpr<KotlinExprExt, KotlinTyExt>, index:TExpr<KotlinExprExt, KotlinTyExt>);
}
```

#### 2.4.5 Swift (`SwiftExt`)

```haxe
package brbr.targets.swift.ast;

import brbr.tast.CoreAst;

enum SwiftTyExt {
	STOptional(inner:TType<SwiftTyExt>);
	STImplicitUnwrap(inner:TType<SwiftTyExt>);
	STInOut(inner:TType<SwiftTyExt>);
	STEscaping(fnTy:TType<SwiftTyExt>);
	STExistential(protocolName:String);
	STArraySlice(elem:TType<SwiftTyExt>);
}

enum SwiftDeclExt {
	SDAccessControl(level:String, inner:TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>);
	SDIndirectEnum(decl:TEnumDecl<SwiftTyExt>);
	SDExtensionDecl(targetType:String, protocols:Array<String>, whereClauses:Array<String>, methods:Array<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
	SDProtocolConformance(typeName:String, protocolName:String, methods:Array<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
	SDImport(moduleName:String);
	SDTypeAlias(name:String, target:TType<SwiftTyExt>, access:String);
}

enum SwiftStmtExt {
	SSGuardLet(bindings:Array<{name:String, value:TExpr<SwiftExprExt, SwiftTyExt>}>, elseBody:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
	SSIfLet(bindings:Array<{name:String, value:TExpr<SwiftExprExt, SwiftTyExt>}>, thenBody:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, elseBody:Null<Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>>);
	SSDoCatch(doBody:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, errPattern:String, catchBody:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
	SSDefer(body:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
}

enum SwiftExprExt {
	SELabeledCall(callee:TCallTarget<SwiftExprExt, SwiftTyExt>, args:Array<{label:Null<String>, value:TExpr<SwiftExprExt, SwiftTyExt>}>);
	SETryExpr(kind:SwiftTryKind, inner:TExpr<SwiftExprExt, SwiftTyExt>);
	SEInOut(inner:TExpr<SwiftExprExt, SwiftTyExt>);
	SEForceUnwrap(inner:TExpr<SwiftExprExt, SwiftTyExt>);
	SEOptionalChain(recv:TExpr<SwiftExprExt, SwiftTyExt>, member:String);
	SENilCoalesce(left:TExpr<SwiftExprExt, SwiftTyExt>, right:TExpr<SwiftExprExt, SwiftTyExt>);
	SEAsCast(inner:TExpr<SwiftExprExt, SwiftTyExt>, kind:SwiftCastKind, target:TType<SwiftTyExt>);
	SEIsCheck(inner:TExpr<SwiftExprExt, SwiftTyExt>, target:TType<SwiftTyExt>);
	SEClosure(params:Array<TParam<SwiftTyExt>>, retType:Null<TType<SwiftTyExt>>, isEscaping:Bool, body:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>);
	SEStringInterp(parts:Array<String>, exprs:Array<TExpr<SwiftExprExt, SwiftTyExt>>);
}

enum SwiftTryKind {
	STKTrying;
	STKOptional;
	STKForce;
}

enum SwiftCastKind {
	SCKPlain;
	SCKOptional;
	SCKForce;
}
```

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
5. `SOExtern`: While traversing `__extern__` modules, any entry whose `fullName` or `shortName` is already registered in tiers 1 through 4 is **skipped uniformly**, preventing duplicate-declaration failures like Swift `__extern__.swift` (F-05 and F-06).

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
2. **IEEE 754 floating-point normalization**: `TLFloat(canonicalText, bits)` follows `docs/specs/float-precision-policy.md`, preserving explicit `f32` / `f64` bit widths and `FloatRole` in Core AST. Values `-0.0`, `NaN`, and `Infinity` convert uniformly into each target language's canonical literal or constant expression.

### 3.5 IR Tree-Transform Passes (Replacing String Post-Processing and Emitter Mutable State)

Using Rust as the first example, every optimization currently mixed into `RustExpr.hx` (9,933 lines) and `ParenFold.hx` (544 lines) moves into standalone `TProgram<RustExt>` tree-transform passes executed in a fixed order:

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

1. If `side == PSRoot`, `side == PSArg`, or `side == PSCond`: no outer parentheses are needed. (For `if (x)` and `while (x)`, `printStmt` writes the outer statement parentheses.)
2. If `side == PSCallee` and the child is `ELambda`, `REClosure`, `REMoveClosure`, `REBlock`, `REIfExpr`, `REMatchArm`, `TEArrowFn`, or `SEClosure`: always add parentheses so the output is `(|| { ... })()`, preventing F-01.
3. If `side == PSReceiver` and the child is `ECast`, `REAsCast`, `TEAsCast`, `DEAsCast`, `KEAsCast`, `SEAsCast`, `EUnary`, `EBinary`, `ECond`, `EBlockExpr`, or `ELambda`: always add parentheses so the output is `(x as i32).abs()` and not `x as i32.abs()`.
4. If `side == PSOperand`, the parent is `EUnary` (for example `-`), and the child is `ECast` or `REAsCast`: add parentheses to emit `-(x as i32)`. Conversely, if the parent is an `as` cast and the child is `EUnary(-x)`, emit `(-x) as i32` or follow the target precedence entry exactly.
5. If `childPrec < parentPrec`: always add parentheses.
6. If `childPrec == parentPrec`:
   - If `side == PSLeft` and `assoc == ARight`: add parentheses.
   - If `side == PSRight` and `assoc == ALeft`: add parentheses.
   - If `assoc == ANone` (for example chained comparisons `a < b < c`): add parentheses.
7. In all other cases, omit parentheses.

### 4.2 Complete Five-Target Operator Precedence Table

Higher numbers bind more tightly. `0` is the lowest (statement, block, and closure boundaries) and `100` is the highest (literals, identifiers, and postfix calls).

| Semantic category / Operator | Rust | TypeScript | Dart | Kotlin | Swift | Associativity |
| :--- | :---: | :---: | :---: | :---: | :---: | :--- |
| Closure / `match` / `if` expression / block | 1 | 1 | 1 | 1 | 1 | `ANone` |
| Assignment (`=`, `+=`, and compound forms) | 2 | 2 | 2 | 2 | 2 | `ARight` |
| Ternary conditional (`?:`) | 3 (`IfExpr`) | 3 | 3 | 3 | 3 | `ARight` |
| Null coalescing (`??` / `?:`) | N/A | 4 | 4 | 13 (`?:`) | 4 (`??`) | `ARight` |
| Logical OR (`\|\|`) | 5 | 5 | 5 | 5 | 5 | `ALeft` |
| Logical AND (`&&`) | 6 | 6 | 6 | 6 | 6 | `ALeft` |
| Comparison (`==`, `!=`, `<`, `<=`, `>`, `>=`) | 7 | 7 | 7 | 7 | 7 | `ANone` (Rust, Dart, Swift), `ALeft` (TS, Kotlin) |
| Type check (`is`, `is!`, `in`) | N/A | 8 (`instanceof`/`in`) | 8 (`is`/`as`) | 8 (`is`/`as`) | 8 (`is`/`as`) | `ANone` |
| Bitwise OR (`\|`) | 8 | 9 | 9 | 9 (`or`) | 10 (`\|`) | `ALeft` |
| Bitwise XOR (`^`) | 9 | 10 | 10 | 10 (`xor`) | 10 (`^`) | `ALeft` |
| Bitwise AND (`&`) | 10 | 11 | 11 | 11 (`and`) | 11 (`&`) | `ALeft` |
| Shift (`<<`, `>>`, `>>>`) | 11 | 12 | 12 | 12 (`shl`/`shr`/`ushr`) | 12 (`<<`/`>>`) | `ALeft` |
| Addition and subtraction (`+`, `-`) | 12 | 13 | 13 | 13 | 13 | `ALeft` |
| Multiplication, division, and remainder (`*`, `/`, `%`) | 13 | 14 | 14 | 14 | 14 | `ALeft` |
| Type cast (`as`) | **14** | **15** | 8 | 8 | 8 | `ALeft` |
| Unary prefix (`-`, `!`, `~`, `&`, `*`, `typeof`) | **15** | **16** | **15** | **15** | **15** | `ARight` |
| Postfix (`()`, `[]`, `.`, `?`, `?.`, `!`, `!!`) | 16 | 17 | 16 | 16 | 16 | `ALeft` |
| Atom (`TLit`, `EIdent`, `EArrayLit`, `ETupleLit`) | 100 | 100 | 100 | 100 | 100 | `ANone` |

Important notes:

- In Rust, `as` (14) binds more loosely than unary prefix `-`, `!`, and `*` (15). Thus `-x as i32` parses as `(-x) as i32`, whereas omitting parentheses from `-(x as i32)` changes semantics; the printer automatically emits `-(x as i32)`.
- In Rust, comparison operators are `ANone`, so `(a as i32) < b` and `a < b < c` are parenthesized automatically by the `ANone` rule.
- In Kotlin, `or`, `xor`, `and`, `shl`, and `shr` are infix functions that share one syntactic precedence level below `==`. The table intentionally assigns conservative values `9` through `12` so parentheses prevent ambiguity.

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

## 5. Incremental Migration Plan, Verification Gates, and Regression Protection

### 5.1 Incremental Migration Order

Migration proceeds from shared infrastructure to a single-target pilot, then expands across the remaining four backends. Every step must pass the full gate suite so the tree stays clean and reversible:

1. **Step 1 (Shared foundation)**:
   - Add `packages/brbr/src/brbr/tast/CoreAst.hx` with the complete Core type definitions.
   - Add `packages/brbr/src/brbr/pipeline/SymbolOwnershipTable.hx` and `EmitPlan.hx`.
   - Add `packages/brbr/src/brbr/printer/PrecedenceTable.hx` and `SourceWriter.hx`.
   - This step does not alter existing output from any backend; it adds shared modules and unit tests only.
2. **Step 2 (Rust pilot and `ParenFold.hx` deletion)**:
   - Add `packages/brbr/src/brbr/targets/rust/ast/RustExt.hx` and `RustPrinter.hx`.
   - Convert `RustExpr.hx` and `RustDecl.hx` incrementally to build `TProgram<RustExt>` without concatenating strings.
   - Extract `RustMutInferPass`, `RustBorrowRewritePass`, `RustCloneElidePass`, `RustVecOptPass`, and `RustConstPromotePass`.
   - After Rust unit tests, self-hosting, and `tiqian` `cargo check` all pass, **delete `ParenFold.hx` (544 lines)**.
3. **Step 3 (TypeScript backend)**:
   - Adopt `TsExt`, `TsPrinter`, and `requiredHelpers` (`boringSha256`, `spawnSync`).
   - Maintain a 0-byte diff between Stage-1 and Stage-2 TS bootstrap output.
4. **Step 4 (Dart backend)**:
   - Adopt `DartExt`, `DartPrinter`, and unified `EmitPlan` / `ModulePathResolver`.
   - Remove the `savedPath`/`filePath` split and missed `Test.ok` bindings.
5. **Step 5 (Kotlin backend)**:
   - Adopt `KotlinExt`, `KotlinPrinter`, and unified `DTestSuite` (`companion object` and private helper routing).
6. **Step 6 (Swift backend)**:
   - Adopt `SwiftExt`, `SwiftPrinter`, and the global `SymbolOwnershipTable`.
   - Remove the temporary `RUNTIME_TYPE_NAMES` and `collectNonExternTypes` patches in `SwiftCompiler.hx`.

### 5.2 Four-Layer Verification Gates

Every migration step must pass all four gates before merging:

| Layer | Command / Check | Pass criterion |
| :--- | :--- | :--- |
| Layer 1: Unit tests | `check.sh` (1,099 × 2) | 0 failures |
| Layer 2: Dual-bootstrap determinism | `bootstrap-ts.sh` and `bootstrap-rust.sh` | **0-byte diff** between Stage-1 and Stage-2 output |
| Layer 3: Cross-target parity | `cli-cross-target.ts`, `cross-target.ts`, `float-canonical-conformance.ts` | Exact parity across all 5 targets with zero floating-point canonicalization drift |
| Layer 4: Full downstream compilation | Native compilers on all 507 `tiqian` modules: `tsc --strict --types []`, `cargo check`, `dart analyze`, `kotlinc`, `swiftc` | 0 errors across 5/5 native compilers (a `driver.js gen` exit code of 0 alone does not count as passing) |

### 5.3 Current `boring` and `tiqian` Status and Remaining Open Items

Wave 4H-T18 to T20 status: **All 5 targets (Rust, TypeScript, Dart, Kotlin, and Swift) now compile the full 507-file `tiqian` project with 0 native compiler errors** (`cargo check`, `tsc --strict`, `dart analyze`, `kotlinc`, and `swiftc -typecheck`). Recent commits closing the remaining target errors: `083c7a32e` (Rust), `07d419b72` (Dart), `3aaba93b9` (TypeScript), `48e25f3e6` (Kotlin), and `abbe9c79e` (Swift).

Remaining known open items in the repository, tracked separately by scope:

1. `Typer.hx` silently discards the return value of `unify()` (type mismatches may pass the frontend unchecked and need explicit diagnostics in `Typer`).
2. `ShapingEvidenceJson.hx` cleanup and consistency alignment.
3. Cleanup of legacy `TestCollector` entries in `boring.json`.
4. Alignment and closure of `.jsonl` baseline and conformance cases for `kotlin-f32` and `swift-f32`.
