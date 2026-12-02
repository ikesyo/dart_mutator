# Related work

[Back to README](../README.md)

What this tool's design is based on, and how it compares to the
other mutation testing tools in the Dart ecosystem. This page is
credits and orientation, not a benchmark: the comparison below
is drawn from each project's public documentation, not from
head-to-head runs.

## Acknowledgements

### mizchi/mutator — the design model

The primary inspiration is
[mizchi/mutator](https://github.com/mizchi/mutator), a mutation
testing tool for TypeScript/JavaScript. dart_mutator adopts its
design model as a whole:

- position-independent mutant IDs (identity from file, scope
  and AST path — never line or column);
- result reuse keyed by the enclosing function's hash, so edits
  elsewhere in a file do not invalidate verdicts;
- diff-driven runs (`--since <ref>`: only mutants in functions
  the diff touches);
- the kill matrix and the `select-tests` ranking as test-quality
  analysis, not just per-mutant verdicts;
- an agent reporter (JSONL records a coding agent can act on);
- weak mutation (probe runs that decide mutants no test can
  infect);
- mutation schemata: compile all mutants once, switch between
  them at runtime;
- the accept list (v0.7.0): a committed ledger of
  known-equivalent mutants, reported as `Ignored` and excluded
  from the score.

dart_mutator is an independent Dart implementation of that
model, written from scratch on package:analyzer; it is not a
port of mutator's code. [execution.md](execution.md) has the
concept-by-concept mapping.

### Stryker — report schema and terminology

The JSON report follows the
[mutation-testing-elements](https://github.com/stryker-mutator/mutation-testing-elements)
schema (v2), maintained by the
[Stryker](https://stryker-mutator.io/) project, so reports can
be rendered by existing viewers for that format. The standard
vocabulary (mutant, killed / survived, mutation score) is
Stryker's and the wider mutation-testing literature's.

### Dart prior art

Within the Dart ecosystem, [dart_mutant](#comparison) showed
that resolved-type generation, type-aware mutators and
pre-filtering mutants that do not compile work well on
package:analyzer, and [mutate4dart](#comparison) showed
coverage-guided test selection and diff-driven runs. Both are
prior art for the corresponding parts of this tool.

### Very Good CLI — aggregated test execution

The classic path's aggregated test execution (batch 9) is the
"test optimization" technique of
[Very Good CLI](https://github.com/VeryGoodOpenSource/very_good_cli)
(Very Good Ventures): `very_good test` generates a single
entrypoint that imports the package's test files and calls
their `main`s inside per-file groups, so the test runner
compiles the suite once instead of once per file.
dart_mutator adopts the same mechanism for its per-mutant
classic invocations (baseline, mutant runs, schemata survivor
re-verification), including the group-per-file scoping of
`setUpAll` / `tearDownAll` and the default-on /
`--no-test-optimization` opt-out shape.

## Comparison

|  | mutation_test | dart_mutant | mutate4dart | test_gates | dart_mutator |
|---|---|---|---|---|---|
| Analysis | Text replacement (regex) | Analyzer AST, resolved types | Analyzer AST, no resolved types | via dart_mutant | Analyzer AST, resolved types with syntactic fallback |
| Type-aware mutators | — | Yes | No (operator-level) | via dart_mutant | Yes (method-call swaps, return-value constants, null-aware equivalence proofs) |
| Mutation schemata | — | Yes (pure Dart) | — | via dart_mutant | Yes (VM; apparent survivors re-verified classically) |
| Per-test-case coverage | — | — | lcov-based test filtering | — | Yes (`--coverage`) |
| Diff-driven runs | — | — | Yes (`--diff`) | — | Yes (`--since`) |
| Result caching / reuse | — | — | — | — | Yes (function-hash verdict cache) |
| Score threshold | — | No | Yes | Yes (fixed 100% gate) | Yes (`--threshold-break`) |
| Config file | XML | No | YAML | — | No (CLI flags only) |
| Reporters | — | Stryker JSON | Many formats | — | Text, JSON, HTML, agent JSONL, reporter plugins |
| Accept list (equivalent mutants) | — | — | — | — | Yes (`dart_mutator.accepted.json`) |
| Proven-equivalent skips (analyzer types, no run spent) | — | — | — | — | Yes (`equivalent:` Ignored) |
| Removal / structural mutators | — | — | — | — | Yes (statement & cascade-section removal, return-value replacement) |
| Plugins | — | — | — | — | Mutator and reporter plugins |
| Flutter support | — | — | — | — | Classic path via `flutter test`; fast paths VM-only |
| Minimum Dart SDK | — | 3.11+ | — | via dart_mutant | ^3.11.0 |

"—" means the feature is not stated in the project's public
documentation as of this writing, not that it is necessarily
absent. "via dart_mutant" means test_gates delegates the
mutation engine to dart_mutant.

> Based on each project's public documentation as of November
> 2026; features evolve — check the project pages for the
> current state: [mutation_test](https://pub.dev/packages/mutation_test),
> [dart_mutant](https://pub.dev/packages/dart_mutant),
> [mutate4dart](https://pub.dev/packages/mutate4dart),
> [test_gates](https://pub.dev/packages/test_gates),
> [mizchi/mutator](https://github.com/mizchi/mutator).

Where the others are stronger, plainly:

- **dart_mutant** is the established, pub.dev-published tool
  with the same resolved-type approach, and its schemata are
  fast (its docs cite ~0.1–2 s per mutant for pure Dart). Its
  trade-offs are deliberate minimalism: no thresholds or other
  configurability, and strict expectations about test layout.
- **mutate4dart** has the workflow ergonomics dart_mutator
  lacks: a YAML config file, thresholds, many report formats,
  and parallel shadow workspaces for large codebases.
  dart_mutator has no config file, and its classic execution
  path runs mutants serially (`--jobs` parallelises only the
  schemata evaluation and coverage collection phases, whose work
  never rewrites sources; batch 9's aggregated test execution
  makes each serial classic run cheaper, but does not
  parallelise it).
  Its mutators are operator-level and, without resolved types,
  some generated mutants are invalid.
- **mutation_test** is the oldest and simplest of the set;
  regex-based replacement needs no analyzer setup at all.
- **test_gates** solves a narrower problem — holding selected
  important files at a 100% mutation score — as a gate on top
  of dart_mutant, rather than being a general-purpose runner.

## Positioning

Borrowed:

- the design model (mutant identity, reuse, diff-driven runs,
  schemata, weak mutation, kill matrix, agent reporter) from
  mizchi/mutator;
- the report schema and terminology from Stryker /
  mutation-testing-elements.

This tool's own:

- an independent Dart-native implementation on
  package:analyzer and plain `dart test` subprocesses;
- the two plugin mechanisms, shaped around Dart's lack of
  dynamic code loading (mutators by library composition,
  reporters by subprocess + JSON — see [plugins.md](plugins.md));
- mutant-ID stability across analyzer upgrades: when the
  analyzer's AST shape changed (analyzer 13), the ID path
  normalization absorbed it and all 31 example mutant IDs came
  out byte-identical to the previous analyzer's, verified
  empirically rather than assumed (see
  [verification.md](verification.md));
- kill-residue safety: a crashed or killed run cannot leave
  mutated sources behind (session marker, byte-for-byte backup,
  auto-restore on the next run).

And an honest gap: dart_mutator is distributed from this
repository only — unlike the tools above, it is not published
to pub.dev.
