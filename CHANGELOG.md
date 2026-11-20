# Changelog

## 0.4.0 (2026-11-21)

Release hardening.

- Kill-residue protection: runs claim the target with a session
  marker + per-file backups under `.dart_mutator/`. A run killed
  mid-mutation (SIGKILL, power loss) leaves a marker the next run
  recovers from — files are restored with a warning before anything
  reads them. A second run on a target owned by a live run is
  refused (new exit code 3). SIGINT/SIGTERM handlers restore any
  in-place rewrite synchronously (watch mode keeps its graceful
  SIGINT behaviour).
- Flutter support verified against a real Flutter SDK
  (Flutter 3.50.1 / Dart 3.14.0), with a new `example_flutter/`
  demo target (logic class + widget, plain and widget tests).
- SDK support floor verified: the package resolves, analyzes and
  passes its full test suite on Dart 3.5.4, matching the declared
  `sdk: ^3.5.0` (the dev-only `lints` constraint was loosened to
  `^5.0.0`, whose 5.1.x line required Dart 3.6).
- Real-codebase trials recorded in doc/verification.md
  (pub_semver full run; build_runner_accelerator scoped run).
- Release hygiene: MIT LICENSE, this CHANGELOG, CI workflow,
  pubspec metadata (repository, issue tracker). The word
  "prototype" was removed from the README and pubspec — the
  feature set is complete and differentially verified.

## 0.3.0 (2026-11-20)

- Per-test-case coverage (`--coverage`): static case enumeration,
  per-case probe collection, kill-fast case-level judging,
  case-level killedBy/coveredBy and case kill matrix.
- Plugins: custom mutators by library composition
  (`MutatorPlugin` + `runDartMutator(args, plugins: ...)`) and
  reporter plugins by subprocess + JSON (`--reporter-plugin`),
  with an `example_plugin/` demo package.
- Documentation split: README slimmed down, details moved to
  `doc/` (mutators, execution, schemata-and-weak, coverage,
  reporting, plugins, verification).

## 0.2.0 (2026-11-20)

- Resolved types via package:analyzer: type-aware
  `MethodExpression` mutators keyed on the receiver's static type,
  with a syntactic-generation fallback.
- Pre-run compile check: mutants introducing new analyzer errors
  are classified CompileError without a test run.
- Naive Flutter support: pubspec detection switches the test
  command to `flutter test` (verified with a fake executable).
- `select-tests` subcommand and `--kill-matrix`.
- Mutation schemata (`--schemata`): all mutants compiled once
  into a JIT snapshot and switched at runtime; apparent survivors
  are always re-verified classically.
- Weak mutation (`--weak`): a probe dry run decides mutants no
  test infects (or reaches) without a mutant run.

## 0.1.0 (2026-11-20)

- Initial release: analyzer-AST mutant generation (operators,
  boolean literals), position-independent mutant IDs
  (file + scope + AST path, no line/offset), and result reuse
  keyed by the enclosing function's hash.
- `--since <ref>` diff-driven runs.
- Baseline check (exit 4), `--threshold-break` score gate,
  import-graph test-file selection with killedBy/coveredBy,
  `--reporter agent` JSONL, `--watch` mode.
- mutation-testing-elements (Stryker schema v2) JSON report.
