# dart_mutator

A mutation testing tool for Dart, modelled on the feature
set of [mizchi/mutator](https://github.com/mizchi/mutator)
(diff-driven runs, mutation schemata, per-test coverage,
result reuse) but built on package:analyzer ASTs and plain
`dart test` subprocesses. It runs **in addition to** your normal
test runs: for each generated mutant it rewrites the source in
place, runs the selected tests, records killed/survived, and
restores the file byte-for-byte.

Distributed from this repository; not published to pub.dev.

## Features

- Position-independent mutant IDs and result reuse keyed by the
  enclosing function's hash — comment/whitespace edits above a
  function never invalidate its verdicts.
- Built-in mutators: binary/relational/logical operators,
  boolean literals, type-aware method-call swaps
  (`MethodExpression`, resolved types with syntactic fallback),
  removal mutators (`StatementRemoval`, `CallRemoval`),
  return-value replacement (`ReturnValue`), and null-aware /
  await mutators (`NullAwareAccess`, `NullCoalesce`,
  `AwaitRemoval`, `NullAssertionRemoval`).
- Analyzer-proven equivalence skips: null-aware mutants whose
  resolved types prove them equivalent are reported as `Ignored`
  with an `equivalent:` reason — never executed, never cached,
  excluded from the score (see doc/mutators.md for the proof
  rules).
- Removal survivors are listed twice: as survivors, and in a
  "Possibly unnecessary code" section of the text summary —
  code the tests pass without is a deletion candidate.
- Pre-run compile check: mutants that introduce new analyzer
  errors are classified `CompileError` without a test run.
- `--since <ref>`: diff-driven runs (only functions the diff
  touches).
- Baseline check (exit 4 when the unmutated tests fail) and a
  `--threshold-break` score gate.
- Import-graph test-file selection; `select-tests` subcommand
  and `--kill-matrix` for test-quality analysis.
- `--schemata`: all mutants compiled once and switched at
  runtime (~12x cheaper per mutant; apparent survivors are
  always re-verified classically).
- `--weak`: probe dry run decides mutants no test can infect.
- `--coverage`: per-test-case covering sets and case-level
  judging for probe-eligible mutants.
- Reporters: human summary, mutation-testing-elements JSON,
  `--reporter agent` JSONL with fix hints, `--reporter html`
  single-file HTML, and reporter plugins.
- Accept list: `dart_mutator accept` records known-equivalent
  mutants in a committed ledger (`dart_mutator.accepted.json`);
  they are reported as `Ignored` and leave the score and the
  threshold gate.
- `--watch`: rerun on source/test edits.
- Plugins: custom mutators by library composition, reporter
  plugins by subprocess + JSON (see Documentation).
- Flutter targets run through `flutter test` (naive; see
  limitations).

## Requirements

- Dart SDK **>= 3.11** (developed and measured with 3.13.3).
  The target package must have tests runnable by `dart test`
  (package:test); Flutter targets need `flutter` on PATH.
- `git` on PATH for `--since`.

## Quickstart

```sh
dart pub get

# classic run against a package
dart run bin/dart_mutator.dart path/to/package

# only mutants in functions changed since a ref
dart run bin/dart_mutator.dart path/to/package --since HEAD~1

# fast paths
dart run bin/dart_mutator.dart path/to/package --schemata
dart run bin/dart_mutator.dart path/to/package --coverage

# try the bundled demo (31 mutants)
cd example && dart pub get && dart run ../bin/dart_mutator.dart .
```

## CLI options

| Option | Description |
|---|---|
| `<target>` | package directory to mutate (default: current) |
| `--since <ref>` | only mutants in functions the diff vs `<ref>` touches |
| `--[no-]baseline` | run the unmutated suite first (default on; abort = exit 4) |
| `--threshold-break <n>` | fail (exit 1) when the score is below `n` percent |
| `--force` | ignore the cache, re-execute everything |
| `--reporter text\|agent\|html` | stdout format: summary or JSONL records; `html` also writes a single-file HTML report next to the JSON report |
| `--reporter-plugin <cmd>` | shell command fed the JSON report (repeatable) |
| `--output <path>` | text summary file (default `<target>/reports/mutation/report.txt`) |
| `--report <path>` | JSON report file (default `<target>/reports/mutation/mutation.json`) |
| `--cache <path>` | verdict cache (default `<target>/.dart_mutator/cache.json`) |
| `--schemata` | compile-once/switch-at-runtime execution for eligible mutants |
| `--weak` | decide uninfected mutants from a probe dry run |
| `--coverage` | per-test-case covering sets and judging |
| `--collect-only` | with `--coverage`: collect covering sets, judge nothing |
| `--jobs <n>` | parallel schemata evaluation / coverage collection (default 1; classic runs stay serial) |
| `--no-test-optimization` | disable aggregated test execution (classic runs aggregate the selected test files into one generated suite by default) |
| `--kill-matrix` | run every covering unit per mutant; print the kill matrix |
| `--watch` | rerun when sources or tests change |
| `select-tests` | subcommand: rank test files by kills/coverage (stored runs or `--since`) |
| `accept <id> --reason <text>` | subcommand: record a mutant in the accept list (`dart_mutator.accepted.json`) so runs report it as `Ignored` |

Exit codes: 0 = no survivors and gate passed, 1 = survivors or
gate failed, 2 = usage error, 4 = baseline failure.

## Headline numbers

Measured on the bundled `example/` (Dart SDK 3.13.3, shared VM —
relative, not absolute):

- 68 mutants: **64 killed / 3 survived / 1 CompileError**,
  score 95.5%; a second run reuses all 68 verdicts. (The 31
  pre-v0.8.0 mutants keep their exact verdicts — 27/3/1; the
  growth is the `ReturnValue` mutator's 37 additions, all
  killed.)
- Per-mutant cost: classic **~1,222 ms** vs `--schemata`
  **~101 ms** (apparent survivors re-verified classically;
  differential vs classic: 0 mismatches).

## Known limitations

- **Flutter support is the classic path only, verified against
  a real Flutter SDK** (Flutter 3.50.1 / Dart 3.14.0, see
  doc/verification.md): detection is pubspec-based and runs use
  `flutter test`. Since batch 7 (analyzer 13) the Flutter SDK
  sources resolve, so typed mutators and the pre-run compile
  check are active on Flutter targets too; `--schemata` /
  `--weak` / `--coverage` remain VM-only and degrade to the
  classic path there.
- The stock CLI binary cannot load mutator plugins; custom
  mutators require composing your own entrypoint (inherent to
  Dart/AOT). Reporter plugins work from the stock CLI.
- Reuse is function-granular: a real code change anywhere in a
  function re-runs that function's mutants, and text inserted
  between a doc comment and its declaration changes the hash.
- Schemata/weak/coverage cover expression-shaped mutants only;
  everything else falls back to the classic path.
- Weak verdicts are unsound if test code performs IO the probes
  cannot see (`dart:io` is excluded from probe runs).
- `--coverage` collection costs one subprocess per case and is
  slower than classic at small scale; it pays off via caching
  and on larger suites.

## Related work

The design model — position-independent mutant IDs, result
reuse by enclosing-function hash, diff-driven runs, mutation
schemata, weak mutation — comes from
[mizchi/mutator](https://github.com/mizchi/mutator); this is an
independent Dart implementation of that model, not a port. The
JSON report follows the Stryker project's
mutation-testing-elements schema. See
[doc/related-work.md](doc/related-work.md) for acknowledgements
and a comparison with the other Dart mutation testing tools
(mutation_test, dart_mutant, mutate4dart, test_gates).

## Documentation

- [doc/mutators.md](doc/mutators.md) — built-in mutators,
  resolved vs syntactic generation, the pre-run compile check.
- [doc/execution.md](doc/execution.md) — design mapping,
  mutant identity and cache rules, `--since`, test-file
  selection, baseline, thresholds/exit codes, watch,
  classification, full usage.
- [doc/schemata-and-weak.md](doc/schemata-and-weak.md) —
  schemata design and trust rule, weak-mutation probes and
  restrictions, measured results.
- [doc/coverage.md](doc/coverage.md) — per-test-case coverage:
  enumeration, collection, kill-fast judging, case kill matrix,
  cache rules, measured results.
- [doc/reporting.md](doc/reporting.md) — JSON report fields,
  agent reporter, `select-tests`, kill matrix, reporter plugin
  protocol summary.
- [doc/plugins.md](doc/plugins.md) — mutator plugin API and
  composition entrypoint, reporter plugin contract, measured
  results; walkthrough in
  [example_plugin/README.md](example_plugin/README.md).
- [doc/verification.md](doc/verification.md) — per-batch
  verification records, Flutter status, demo package, layout.
- [doc/related-work.md](doc/related-work.md) — acknowledgements
  (mizchi/mutator, Stryker), comparison with the other Dart
  mutation testing tools, positioning.
