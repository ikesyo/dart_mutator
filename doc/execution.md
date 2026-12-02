# Execution model

[Back to README](../README.md)

How a run works end to end: how this tool maps to mizchi/mutator,
position-independent mutant identity and the cache, test-file
selection, the baseline, thresholds and exit codes, watch mode,
and how verdicts are classified.

## Design mapping to mizchi/mutator

| mutator concept | dart_mutator |
|---|---|
| Diff-driven: `--since <ref>` runs only mutants touched by `git diff` | `--since <ref>` runs `git diff -U0 <ref> -- '*.dart'`, parses the new-side line ranges, and only runs/reports mutants on changed lines of changed `lib/` files |
| Position-independent mutant identity (`file + scope path + AST path + mutator + replacement`) | Mutant `id = scopePath \| astPath \| mutator \| original->replacement`. `scopePath` is `file::[Class::]function`; `astPath` is the sequence of AST node types + child indices from the enclosing function node down to the mutated node. No line, column, or offset is in the id |
| Result reuse keyed by the hash of the enclosing function | Each cache entry stores `functionHash` = SHA-256 (package:crypto) of the enclosing function node's source text, plus a hash of the test files *selected for that mutant* (see below). An entry is reused only if **both** match; a reused mutant never triggers a test run |
| Per-test coverage (run only the tests that can kill a mutant) | Two levels: a static import graph selects the `*_test.dart` files that transitively import the mutated lib file; with `--coverage` (batch 4), probe-eligible mutants are narrowed further to the individual test *cases* that reach them |
| Baseline (tests must pass before mutants mean anything) | Selected tests run once on the unmutated code whenever at least one mutant will be executed; failure aborts with exit code 4 (mirroring mutator) and no report is written. `--no-baseline` skips it |
| Thresholds / quality gate | `--threshold-break <n>`: gate fails when the mutation score (killed / (killed + survived), CompileError excluded) is below `n` |
| Agent reporter (`--reporter agent`) | JSONL survivor records for coding agents: mutant, enclosing function source, selected tests, and a mutator-derived fix hint |
| Type-aware mutators | Mutants are generated from *resolved* units; `MethodExpression` swaps members (e.g. `round` -> `floor`) based on the receiver's static type |
| Type-check / compile-error separation | A pre-run analyzer check classifies mutants that introduce new compile errors as `CompileError` *without* a test run (heuristic fallback — see [mutators.md](mutators.md)) |
| Kill matrix / select-tests | `--kill-matrix` records the complete killedBy set per mutant and summarises useless/subsumed tests; `select-tests` ranks the tests a diff can break |
| Mutation schemata (compile all mutants once, switch at runtime) | `--schemata`: each eligible site becomes `($dartMutatorActive == i ? mutated : original)`; a per-(file, test-file) driver compiled once with `dart compile jit-snapshot` is run once per mutant with the active index as its argument |
| Weak mutation (reach + infection in one dry run) | `--weak`: probes wrap side-effect-free binary-expression sites in a dry run; reached-but-never-infected and never-reached mutants are decided Survived without a mutant run |
| mutation-testing-elements report | Minimal schema v2 JSON at `reports/mutation/mutation.json` (or `--report`), now including `coveredBy` (selected test files) and `killedBy` per mutant |
| Plugins (custom mutators / reporters) | Mutators: library composition — a `MutatorPlugin` proposes source-span replacements, the core validates and converts them into full mutants (no dynamic loading; the user's own entrypoint passes plugins to `runDartMutator`). Reporters: `--reporter-plugin <command>` subprocesses fed the report JSON on stdin |

### Deliberate differences from mutator

- In `--since` mode, out-of-diff mutants are **omitted entirely** from
  the report and score. mutator keeps them as `Pending`; dart_mutator
  does not.
- `killedBy` is file-*set* granularity: when several selected test
  files run in one invocation for a mutant, all of them are recorded
  as the killing set. Under `--coverage` (batch 4) the report
  additionally carries `coveredByCases` / `killedByCases` for
  case-granular mutants, but the default run stays file-level.

## Test-file selection (import graph)

For every Dart file under `lib/` and `test/`, the directives
(`import` / `export` / `part`) are collected from the syntactic AST.
Relative URIs and `package:<targetPackageName>/...` URIs (package name
read from the target's `pubspec.yaml`) resolve to target files;
`dart:` and other packages are ignored.

For a mutated lib file `F`, the selected tests are the `*_test.dart`
files under `test/` that transitively import `F` — directly, through
other lib files or barrel files, or through helpers under `test/`.
Mutants then run as `dart test <selected files...>` — with the
files aggregated into one generated suite by default (see
[Test optimization](#test-optimization-aggregated-execution)).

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
| 2 | usage error (unknown option, bad `--threshold-break` or `--jobs`, missing target) |
| 3 | another run owns the target (a live session marker exists), or a previous run's residue could not be recovered |
| 4 | baseline failure: the unmutated tests do not pass |

## Kill-residue protection

In-place rewriting is crash-safe. At startup a run claims the
target by writing `.dart_mutator/active-session.json` (pid +
liveness) and refuses to start if a live run already owns it
(exit 3). Before a lib file is rewritten, its original bytes are
backed up under `.dart_mutator/`; SIGINT/SIGTERM handlers restore
any in-place rewrite synchronously, and every rewrite is undone
in a `finally`. If the process is killed outright (SIGKILL,
power loss), the marker and backups survive: the next run detects
the dead session, restores every backed-up file with a warning
before reading anything, and only then proceeds.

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

## Classification

Mutants are classified first by the pre-run analyzer check
(see [mutators.md](mutators.md)):
new compile errors → `CompileError`, no test run spent. The mutants
that pass the check are judged by running the selected tests on the
mutated file:

- exit 0 → `Survived`
- exit non-zero and output looks like a compile error → `CompileError`.
  This heuristic remains as a fallback (no resolution available, or
  a failure the analyzer did not predict). "Looks like" means the
  output contains `Compilation failed`, `Failed to load`, or a line
  containing `Error:` — the markers the test command prints when a
  mutant does not compile. Plain assertion failures from
  package:test do not contain these.
- otherwise → `Killed`

## Parallelism (`--jobs`)

`--jobs <n>` (default 1) bounds how many subprocesses the two
phases that never rewrite sources may run at once:

- **Schemata evaluation**: up to `n` mutants are evaluated
  concurrently, each as a queue of driver processes over its
  selected test files. Driver builds are shared per test file.
- **Coverage collection**: up to `n` of the per-case
  `dart test --name ...` probe runs execute concurrently.

Everything that rewrites a lib file in place stays serial, by
construction: classic mutant runs, schemata survivor
re-verification, case-level judging, kill-matrix runs, and the
weak dry runs. Both parallel phases collect outcomes into
per-item slots and the runner assembles, records and caches them
sequentially in mutant order, so verdicts, reports and the cache
are identical for any `--jobs` value (verified by differential
tests and on the bundled example — see the measured-results
sections of [schemata-and-weak.md](schemata-and-weak.md) and
[coverage.md](coverage.md)). `--jobs` is ignored in watch mode.

## Test optimization (aggregated execution)

Batch 9 adopts the aggregated test execution technique
popularised by Very Good CLI's `very_good test` ("test
optimization") for the classic path. A classic invocation
otherwise pays per-file compilation in a fresh process for
every mutant (~1.2 s per mutant on the bundled example,
essentially all of it startup + compile). Instead, the selected
test files are aggregated into ONE generated suite so the test
runner compiles the set once per run:

- The entrypoint is `test/dart_mutator_aggregated_test.dart`
  (under `test/`, ending in `_test.dart` — the conservative
  placement both `dart test` and `flutter test` accept as an
  explicit suite path). It imports each selected file with a
  prefix and calls its `main` inside a `group` named after the
  file (its path relative to `test/`). The group-per-file
  wrapping is deliberate, as in Very Good CLI: it keeps each
  file's top-level `setUpAll` / `tearDownAll` scoped to that
  file's own tests. Without it, every file's `setUpAll` would
  register on the root group and run before all tests, leaking
  shared state across files (verified: the batch-9 fixture's
  ungrouped variant fails its baseline).
- The entrypoint content is a pure function of the selected
  set; it is regenerated only when the set changes. It is
  created on first use and deleted when the run ends, and it
  is registered with the session guard as an ephemeral file:
  a run killed mid-flight leaves it listed in the session
  marker, and the next run removes it with a warning, like any
  other residue. If a *user* file occupies the reserved path,
  optimization is disabled for the run and the file is never
  touched.
- Aggregation applies to classic mutant runs, the baseline run
  and schemata survivor re-verification (which uses the classic
  runner). A whole-suite (fallback) selection aggregates every
  test file — the same suite, named explicitly. Mutants weak
  mutation leaves behind are judged classically and aggregate
  the same way; the weak dry run itself uses driver processes
  and is untouched.

Files whose semantics aggregation would change are **opted
out** and passed to the same invocation as separate suite
paths, exactly as before:

- any `@TestOn`, `@Timeout`, `@OnPlatform` or `@Skip`
  annotation anywhere in the file (these are library-level
  configuration the runner would read from the entrypoint
  instead of the file; the scan is conservative — an annotation
  on an individual test also opts the file out);
- `part of` files (they cannot be imported standalone);
- files with no top-level `main`, a non-function `main`, or a
  `main` that cannot be called with zero arguments;
- files that cannot be read.

When every selected file opts out — or fewer than two files
aggregate — the invocation is exactly the pre-batch-9 file
list. Aggregation is **not** applied to `--kill-matrix` runs
(disabled for the whole run: per-file killedBy attribution
needs per-file invocations) or to `--coverage` collection and
judging (per-case `--name` runs). `--no-test-optimization`
disables it entirely; it is on by default, like Very Good
CLI's. Watch mode uses it too (the entrypoint is excluded from
watch's change detection, so its create/delete cycle never
looks like an edit).

Measured effect (batch 9, the development machine, cold cache — full records
in [verification.md](verification.md)): the saving is the
per-suite compile/startup overhead beyond the first suite, so
it grows with the number of selected files per mutant and
with per-suite cost, and is ~zero for single-file selections.
Per-mutant mean duration: 1,557 → 1,344 ms on a fixture whose
selections span four test files; 4,887 → 4,330 ms on
`example_flutter/` (two-file selections); unchanged on
`example/` (one test file per lib file — only its three-file
baseline aggregates, worth ~4% of wall time). Verdicts,
file-granularity killedBy and reports are identical with
optimization on and off in every differential.

## Usage

```sh
# from this package
dart run bin/dart_mutator.dart <target-package-dir>
dart run bin/dart_mutator.dart <target-package-dir> --force
dart run bin/dart_mutator.dart <target-package-dir> --since HEAD
dart run bin/dart_mutator.dart <target-package-dir> --threshold-break 80
dart run bin/dart_mutator.dart <target-package-dir> --reporter agent
dart run bin/dart_mutator.dart <target-package-dir> --kill-matrix
dart run bin/dart_mutator.dart <target-package-dir> --schemata
dart run bin/dart_mutator.dart <target-package-dir> --schemata --jobs 4
dart run bin/dart_mutator.dart <target-package-dir> --weak
dart run bin/dart_mutator.dart <target-package-dir> --coverage
dart run bin/dart_mutator.dart <target-package-dir> --coverage --jobs 4
dart run bin/dart_mutator.dart <target-package-dir> --coverage --kill-matrix
dart run bin/dart_mutator.dart <target-package-dir> --no-test-optimization
dart run bin/dart_mutator.dart <target-package-dir> --watch
dart run bin/dart_mutator.dart <target-package-dir> --reporter-plugin 'dart /path/to/example_plugin/tool/survivors_reporter.dart'
dart run example_plugin/tool/run_with_plugin.dart <target-package-dir>
dart run bin/dart_mutator.dart --dir <target-package-dir> --report out.json
dart run bin/dart_mutator.dart select-tests <target-package-dir> --since HEAD
dart run bin/dart_mutator.dart select-tests <target-package-dir> --since HEAD --format json
```

The cache lives in `<target>/.dart_mutator/cache.json`. Since
batch 10 the runner also *checkpoints* it during the run:
verdicts are persisted incrementally as they are recorded, at
most once per ~2 seconds of wall time (plus the final save).
Writes are atomic (temp file + rename) and serialised through
the cache's save queue, so a run killed mid-flight leaves a
valid cache holding every verdict recorded up to the last
checkpoint — the next run reuses them (watch the `reused`
count) instead of starting over. Checkpointing never races:
`record()` in the runner is the only store point and stays
sequential even when `--jobs` parallelises evaluation.

## Measured results

Batch 1 (2026-11-20, Dart SDK 3.13.3, the development machine):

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

Cache granularity (temporary copy of `example/`, cache carried over):

- Appending a comment to `test/tax_test.dart`: **reused 11 /
  executed 4** — only the tax mutants re-ran; the pricing mutants,
  whose selected test file was untouched, stayed cached.
- Then appending a comment to `test/pricing_test.dart`: **reused 4 /
  executed 11** — the inverse.

Baseline (temporary copy with one expectation deliberately broken):

- Run with `--force` aborts with **exit code 4** and
  `BASELINE FAILED: ...` on stderr, prints no verdicts, writes no
  report, and leaves both lib files byte-identical (md5 verified).

Thresholds (cached run on `example/`, score 86.7%):

- `--threshold-break 90`: gate **FAIL** (`QUALITY GATE FAILED` on
  stderr), exit 1.
- `--threshold-break 80`: gate **PASS**, exit 1 (survivors present).

Watch (temporary copy, scripted):

- Session 1: first run reused 15; editing `bonusPoints`
  (`return amount + 10;` -> `return (amount + 10);`) triggered a
  rerun with baseline passed and **executed 1** (that function's
  mutant, Killed), reused 14.
- Session 2 (after the content-hash filter): one edit produced
  **exactly 2 runs total** (no self-triggered rerun, checked after an
  extra 15 s). SIGINT stopped the watcher cleanly
  (`[watch] stopped`) and no mutant was left in the lib file.

Diff-driven regression (git-initialised temporary copy, one-line edit
to the `applyDiscount` return line):

- `dart_mutator <dir> --since HEAD`: **1 mutant considered**
  (`ArithmeticOperator * -> /` on the changed line), baseline ran its
  1 selected test file, executed 1, killed 1, exit 0.

Batch 2:

Diff-driven + select-tests (git-initialised temporary copy, one-line
edit parenthesising `bonusPoints`' return):

- `dart_mutator <dir> --since HEAD`: **1 mutant considered**,
  executed 1, killed 1, exit 0.

(The select-tests half of this measurement is in [reporting.md](reporting.md).)
