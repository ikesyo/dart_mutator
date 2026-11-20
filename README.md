# dart_mutator (prototype)

A small, working prototype of a [mizchi/mutator](https://github.com/mizchi/mutator)-style
mutation testing tool for **pure Dart** packages. It exists to validate
ideas that the existing Dart tools (`dart_mutant`, `mutate4dart`) lack
or only implement coarsely:

1. **Position-independent mutant identity + result reuse by
   enclosing-function hash**
2. **Diff-driven execution (`--since <git ref>`)**
3. **Batch 1 additions:** baseline run, threshold gate, agent reporter,
   watch mode, and test-file selection via a static import graph with
   per-mutant cache granularity.

Local prototype only; not published anywhere.

## Design mapping to mizchi/mutator

| mutator concept | this prototype |
|---|---|
| Diff-driven: `--since <ref>` runs only mutants touched by `git diff` | `--since <ref>` runs `git diff -U0 <ref> -- '*.dart'`, parses the new-side line ranges, and only runs/reports mutants on changed lines of changed `lib/` files |
| Position-independent mutant identity (`file + scope path + AST path + mutator + replacement`) | Mutant `id = scopePath \| astPath \| mutator \| original->replacement`. `scopePath` is `file::[Class::]function`; `astPath` is the sequence of AST node types + child indices from the enclosing function node down to the mutated node. No line, column, or offset is in the id |
| Result reuse keyed by the hash of the enclosing function | Each cache entry stores `functionHash` = SHA-256 (package:crypto) of the enclosing function node's source text, plus a hash of the test files *selected for that mutant* (see below). An entry is reused only if **both** match; a reused mutant never triggers a test run |
| Per-test coverage (run only the tests that can kill a mutant) | File-granularity version: a static import graph selects the `*_test.dart` files that transitively import the mutated lib file, and only those are run per mutant. Per-test-*case* coverage is still not done |
| Baseline (tests must pass before mutants mean anything) | Selected tests run once on the unmutated code whenever at least one mutant will be executed; failure aborts with exit code 4 (mirroring mutator) and no report is written. `--no-baseline` skips it |
| Thresholds / quality gate | `--threshold-break <n>`: gate fails when the mutation score (killed / (killed + survived), CompileError excluded) is below `n` |
| Agent reporter (`--reporter agent`) | JSONL survivor records for coding agents: mutant, enclosing function source, selected tests, and a mutator-derived fix hint |
| Type-check / compile-error separation | Mutants whose test run fails with compiler output are classified `CompileError`, not `Killed` (heuristic below) |
| mutation-testing-elements report | Minimal schema v2 JSON at `reports/mutation/mutation.json` (or `--report`), now including `coveredBy` (selected test files) and `killedBy` per mutant |

### Deliberate differences from mutator

- In `--since` mode, out-of-diff mutants are **omitted entirely** from
  the report and score. mutator keeps them as `Pending`; this prototype
  does not.
- `killedBy` is file-*set* granularity: when several selected test
  files run in one invocation for a mutant, all of them are recorded
  as the killing set. It does not identify individual test cases.

## What is intentionally NOT done

- **Per-test-case coverage** — selection is per test *file* (above).
- **Weak mutation** (infection detection in a dry run).
- **Mutation schemata** (compiling all mutants into the source once) —
  execution is the simple, correctness-first model: back up one file,
  write the mutant in place, run the selected tests, restore the file
  in a `finally` block.
- **Flutter** — pure Dart target packages only.
- **Resolved types** — mutant generation and the import graph use the
  syntactic AST (`parseString` from package:analyzer) only.
- No plugins, no kill-matrix / select-tests commands.

## Mutators

Syntactic, on `BinaryExpression` operators and boolean literals:

- ArithmeticOperator: `+` <-> `-`, `*` -> `/`
- RelationalBoundary: `<` <-> `<=`, `>` <-> `>=`
- EqualityOperator: `==` <-> `!=`
- LogicalOperator: `&&` <-> `||`
- BooleanLiteral: `true` <-> `false`

Generated files (`*.g.dart`, `*.freezed.dart`, `*.gr.dart`, `*.mocks.dart`,
`*.gen.dart`) are skipped. Mutants outside any function/method are skipped.

## Test-file selection (import graph)

For every Dart file under `lib/` and `test/`, the directives
(`import` / `export` / `part`) are collected from the syntactic AST.
Relative URIs and `package:<targetPackageName>/...` URIs (package name
read from the target's `pubspec.yaml`) resolve to target files;
`dart:` and other packages are ignored.

For a mutated lib file `F`, the selected tests are the `*_test.dart`
files under `test/` that transitively import `F` — directly, through
other lib files or barrel files, or through helpers under `test/`.
Mutants then run as `dart test <selected files...>`.

If **no** test file imports `F`, the mutant falls back to running the
whole suite, and the run log / agent record marks it as `fallback`.
This surfaces code no test file imports at all, at the price of a
full-suite run for its mutants.

### Cache granularity

Cache reuse requires the function hash to match **and** the hash of
the mutant's *selected* test files to match (previously: a hash of the
entire `test/` tree). Consequences, verified below:

- Editing a test file that does not cover a mutant leaves its cached
  verdict reusable.
- Editing a covering test file re-executes exactly its mutants.

## Baseline

Decision (unit-tested in `gate.dart`): the baseline runs once per
invocation **whenever at least one mutant will be executed**. When
every result is reused from cache, no test runs at all, so no baseline
is needed. The baseline runs the union of the selected test files of
the mutants about to execute (the whole suite if any of them is a
fallback mutant), on the unmutated code. If it fails:

- the run aborts immediately, no mutant is executed,
- no mutation report is written or updated,
- the exit code is **4**.

`--no-baseline` skips the baseline explicitly (verdicts may then be
meaningless if the original tests were already failing).

## Thresholds and exit codes

Score = `killed / (killed + survived)` in percent; CompileError
mutants are excluded from both sides. The summary prints the score
and, when `--threshold-break <n>` is given, the gate result
(`threshold: break <n>% -> PASS/FAIL`); a failed gate also prints
`QUALITY GATE FAILED: ...` to stderr.

Exit codes (backward compatible with 0.1.0 where they existed):

| code | meaning |
|---|---|
| 0 | no mutant survived (and the gate, if set, passed) |
| 1 | at least one mutant survived. Also the code when the threshold gate fails — a failed gate implies survivors exist, and the summary/stderr say explicitly that the gate failed |
| 2 | usage error (unknown option, bad `--threshold-break`, missing target) |
| 4 | baseline failure: the unmutated tests do not pass |

## Agent reporter

`--reporter agent` writes JSON Lines to **stdout** — one record per
SURVIVED mutant, then one summary record. The human summary is not
printed in this mode; logs and the report-path note go to **stderr**.
The schema v2 JSON report file is still written as usual.

Survivor record fields: `type: "survivor"`, `id`, `file`, `line`,
`mutator`, `original`, `replacement`, `function` (enclosing function
name), `functionSource` (its source text), `tests` (selected test
files), `fallback`, `fix` (machine-readable kind) and `fixHint`:

| mutator | fix kind | hint |
|---|---|---|
| RelationalBoundary | `boundary` | add a boundary-value test case |
| LogicalOperator | `operands-differ` | add a test case where the operands differ |
| ArithmeticOperator | `exact-value` | assert the exact computed value |
| EqualityOperator | `equality-branch` | add a case for the equal/not-equal branch |
| BooleanLiteral | `both-outcomes` | assert both true and false outcomes |

The final record is `{"type": "summary", "total": ..., "killed": ...,
"survived": ..., "compileError": ..., "reused": ..., "executed": ...,
"score": ...}`.

## Watch mode

`--watch` runs once immediately, then watches `lib/` and `test/` for
`.dart` changes (package:watcher). After ~1 s of quiet it reruns;
cache reuse keeps reruns cheap. It runs until SIGINT, which lets the
current run finish first — the runner's `finally` restore means no
mutated file is ever left behind.

The tool's own mutant writes also generate file events. They are
filtered by comparing content hashes of all watched files against the
snapshot taken at the start of the last run: a write + restore cycle
leaves every hash unchanged, while a real edit changes at least one.
(Before this filter existed, one edit produced one extra all-reused
rerun; now one edit produces exactly one rerun.)

## Classification heuristic

After running the selected tests on a mutated file:

- exit 0 → `Survived`
- exit non-zero and output looks like a compile error → `CompileError`.
  "Looks like" means the output contains `Compilation failed`,
  `Failed to load`, or a line containing `Error:` — the markers `dart test`
  prints when a mutant does not compile. Plain assertion failures from
  package:test do not contain these.
- otherwise → `Killed`

## Usage

```sh
# from this package
dart run bin/dart_mutator.dart <target-package-dir>
dart run bin/dart_mutator.dart <target-package-dir> --force
dart run bin/dart_mutator.dart <target-package-dir> --since HEAD
dart run bin/dart_mutator.dart <target-package-dir> --threshold-break 80
dart run bin/dart_mutator.dart <target-package-dir> --reporter agent
dart run bin/dart_mutator.dart <target-package-dir> --watch
dart run bin/dart_mutator.dart --dir <target-package-dir> --report out.json
```

The cache lives in `<target>/.dart_mutator/cache.json`.

## Layout

```
bin/dart_mutator.dart     CLI (args, summaries, agent JSONL, watch mode)
lib/src/mutant.dart       Mutant type, statuses, sha256 helper
lib/src/generator.dart    AST mutant generation, scope/AST paths, function hash + source
lib/src/graph.dart        static import graph + test-file selection
lib/src/gate.dart         score / threshold / baseline decision logic
lib/src/agent.dart        agent reporter records (JSONL)
lib/src/differ.dart       unified-diff (-U0) parsing + `git diff` runner
lib/src/cache.dart        result cache + selected-files hash
lib/src/runner.dart       discovery, baseline, execution (in-place + restore), report builder
test/generator_test.dart  unit tests: generation, identity, diff, heuristic
test/batch1_test.dart     unit tests: graph selection, gate, baseline decision, cache granularity, agent records
example/                  demo target package (see below)
```

## Demo: `example/`

A small pricing package whose tests (24, all passing on the original
code) deliberately leave two gaps: the boundary value of
`freeShipping` (`>=` -> `>` survives) and the mixed inputs of
`promoEligible` (`||` -> `&&` survives). A second lib file,
`lib/tax.dart`, has its own `test/tax_test.dart`; neither test file
imports the other lib file, so test selection is observable in the
run log (`lib/pricing.dart: selected tests: test/pricing_test.dart`,
`lib/tax.dart: selected tests: test/tax_test.dart`).

```sh
cd example && dart pub get && cd ..
dart run bin/dart_mutator.dart example   # first run: executes everything
dart run bin/dart_mutator.dart example   # second run: reuses everything
```

## Measured results (2026-11-20, Dart SDK 3.13.3, this VM)

Tool itself:

- `dart test` — **21 tests, all passed** (12 pre-batch-1 + 9 new)
- `dart analyze` — **No issues found**

Demo on `example/` (15 mutants: 11 in `lib/pricing.dart`, 4 in
`lib/tax.dart`):

| run | total | killed | survived | compileError | reused | executed | wall |
|---|---|---|---|---|---|---|---|
| 1st run (cold cache) | 15 | 13 | 2 | 0 | 0 | 15 | ~32 s |
| 2nd run (immediate) | 15 | 13 | 2 | 0 | **15** | **0** | ~11 s (tool start-up only; no test runs, no baseline) |

Survivors, as designed: `lib/pricing.dart:27 RelationalBoundary >= -> >`
and `lib/pricing.dart:40 LogicalOperator || -> &&`. Exit code 1.
Score 86.7%. The report's `coveredBy` / `killedBy` list
`test/pricing_test.dart` for pricing mutants and `test/tax_test.dart`
for tax mutants. (The cold run took ~32 s for 15 mutants, vs ~60 s
for 11 mutants before test selection: each mutant now runs one test
file instead of the whole suite.)

Cache granularity (scratch copy of `example/`, cache carried over):

- Appending a comment to `test/tax_test.dart`: **reused 11 /
  executed 4** — only the tax mutants re-ran; the pricing mutants,
  whose selected test file was untouched, stayed cached.
- Then appending a comment to `test/pricing_test.dart`: **reused 4 /
  executed 11** — the inverse.

Baseline (scratch copy with one expectation deliberately broken):

- Run with `--force` aborts with **exit code 4** and
  `BASELINE FAILED: ...` on stderr, prints no verdicts, writes no
  report, and leaves both lib files byte-identical (md5 verified).

Thresholds (cached run on `example/`, score 86.7%):

- `--threshold-break 90`: gate **FAIL** (`QUALITY GATE FAILED` on
  stderr), exit 1.
- `--threshold-break 80`: gate **PASS**, exit 1 (survivors present).

Agent reporter (cached run on `example/`):

- Exactly **3 JSONL lines** on stdout: the 2 survivor records
  (`fix: boundary` for the `>=` mutant, `fix: operands-differ` for
  the `||` mutant, each with `functionSource` and
  `tests: ["test/pricing_test.dart"]`) plus the summary record.

Watch (scratch copy, scripted):

- Session 1: first run reused 15; editing `bonusPoints`
  (`return amount + 10;` -> `return (amount + 10);`) triggered a
  rerun with baseline passed and **executed 1** (that function's
  mutant, Killed), reused 14.
- Session 2 (after the content-hash filter): one edit produced
  **exactly 2 runs total** (no self-triggered rerun, checked after an
  extra 15 s). SIGINT stopped the watcher cleanly
  (`[watch] stopped`) and no mutant was left in the lib file.

Diff-driven regression (git-initialised scratch copy, one-line edit
to the `applyDiscount` return line):

- `dart_mutator <scratch> --since HEAD`: **1 mutant considered**
  (`ArithmeticOperator * -> /` on the changed line), baseline ran its
  1 selected test file, executed 1, killed 1, exit 0.

Position independence (from the pre-batch-1 measurements, still
covered by unit tests and the unchanged identity scheme):

- Blank lines + a comment inserted **above** the `bonusPoints`
  declaration: every line number shifted (+4), yet all results were
  reused — identity and function hashes unchanged.
- Caveat: a function declaration node's span in package:analyzer
  starts at its **doc comment**. Inserting text between the doc
  comment and the signature is *inside* the node, so that variant
  changes the function hash. Insert above the whole declaration,
  doc comment included.

Timings are from a shared, throttled VM where one `dart test`
invocation costs a few seconds; treat them as relative, not absolute.
