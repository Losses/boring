# boring

boring is a multi-target compiler toolchain and project driver that translates a
restricted subset of Haxe into TypeScript, Kotlin, Rust, Swift, and Dart with
aligned semantics across targets. Its multi-target transpilation backend is
`brbr`, paired with the standalone `typer` frontend, the `bir` intermediate
representation, and the `driver` CLI.

## Repository layout

### Packages

| Path | Description |
| --- | --- |
| `packages/brbr/` | `brbr` multi-target transpilation backend with IR, passes, pipeline, policy, and targets for `ts`, `kotlin`, `rust`, `swift`, and `dart` |
| `packages/typer/` | Standalone frontend and type checker that emits canonical JSONL ASTs and `.bir` containers |
| `packages/bir/` | Binary intermediate representation types, codec, queries, and verifier |
| `packages/driver/` | Project driver CLI (`boring`) that reads `boring.json` and runs generation, tests, comparison, and packaging |
| `packages/registry/` | Shared registry package and tests |
| `packages/beep/` | Beep language specifications, compiler/VM sources, and sample programs |
| `packages/test/` | Test runner CLI, shared harness, fixtures, assertion wrappers, probes, CI entry points, and build stubs |

### Top-level directories

| Path | Description |
| --- | --- |
| `samples/` | Haxe capability samples for the translatable subset, including `samples/std/` |
| `reference/` | Hand-written reference translations and generated target output trees (including `ts`, `kotlin`, `rust`, `swift`, `dart`, and `f32` variants) |
| `tests/` | Language test suites, driver checks, and shared test vectors |
| `docs/` | Tutorial, translation specifications, architecture notes, and style guide |
| `tools/` | ESLint plugin, documentation style checker, verification scripts, commit tools, and git hooks |

## Quick start

The Nix flake provides the pinned toolchains: Haxe, Bun, Node.js, Rust,
Kotlin/JVM with JDK 21, Dart, Swift (Linux wrapper or host Xcode on Darwin),
and the packaged `boring`, `boring-typer`, and `brbr` binaries.

Enter the development shell, install JavaScript dependencies, and run the
verification suite:

```sh
nix develop
bun install
bun run verify
```

`bun run verify` builds the driver, runs the driver and `brbr` verification
suites, and checks documentation style and float-precision policy.

Common `boring` CLI commands:

- `boring gen <id> --project boring.json`: generate output for one target configuration
- `boring test <id> --project boring.json`: run tests for one target configuration
- `boring compare --project boring.json`: compare target outputs against the baseline
- `boring pack <id> --project boring.json`: package generated output for one target configuration
- `boring roots <sourceSet> --output <file>`: resolve source roots for a source set

See the [Project Driver Tutorial](docs/tutorial.md) for language rules,
selection guidance, and command details.

## Documentation

- [Project Driver Tutorial](docs/tutorial.md)
- [Translation Specifications](docs/specs/README.md)
- [Repository Rules and Commands](AGENT.md)

## License

MIT. See [LICENSE](LICENSE).
