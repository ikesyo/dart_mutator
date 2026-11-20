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
4. **Batch 2 additions:** resolved types with type-aware
   `MethodExpression` mutators, a pre-run analyzer compile check,
   naive Flutter support (`flutter test`), a `select-tests`
   subcommand, and `--kill-matrix`.
5. **Batch 3 additions:** mutation schemata (`--schemata`) — all
   eligible mutants of a file compiled into the source once and
   judged by per-mutant driver processes — and weak mutation
   (`--weak`) — a probe dry run that decides mutants no test
   infects (or reaches) as Survived without a mutant run.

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
| Type-aware mutators | Mutants are generated from *resolved* units; `MethodExpression` swaps members (e.g. `round` -> `floor`) based on the receiver's static type |
| Type-check / compile-error separation | A pre-run analyzer check classifies mutants that introduce new compile errors as `CompileError` *without* a test run (heuristic fallback below) |
| Kill matrix / select-tests | `--kill-matrix` records the complete killedBy set per mutant and summarises useless/subsumed tests; `select-tests` ranks the tests a diff can break |
| Mutation schemata (compile all mutants once, switch at runtime) | `--schemata`: each eligible site becomes `($dartMutatorActive == i ? mutated : original)`; a per-(file, test-file) driver compiled once with `dart compile jit-snapshot` is run once per mutant with the active index as its argument |
| Weak mutation (reach + infection in one dry run) | `--weak`: probes wrap side-effect-free binary-expression sites in a dry run; reached-but-never-infected and never-reached mutants are decided Survived without a mutant run |
| mutation-testing-elements report | Minimal schema v2 JSON at `reports/mutation/mutation.json` (or `--report`), now including `coveredBy` (selected test files) and `killedBy` per mutant |

### Deliberate differences from mutator

- In `--since` mode, out-of-diff mutants are **omitted entirely** from
  the report and score. mutator keeps them as `Pending`; this prototype
  does not.
- `killedBy` is file-*set* granularity: when several selected test
  files run in one invocation for a mutant, all of them are recorded
  as the killing set. It does not identify individual test cases.

## What is intentionally NOT done

- **Per-test-case coverage** — selection is per test *file* (above),
  and the kill matrix is per test file too.
- **Plugins** (custom mutators).
- **Flutter, beyond the naive version** — a Flutter target is
  detected and its tests run with `flutter test`, but this has only
  been verified with a fake `flutter` executable (no Flutter SDK in
  the development VM; see the Flutter section), and resolved types
  for Flutter targets depend on the Flutter SDK's Dart, with the
  syntactic fallback applying when resolution fails.

## Mutators

Syntactic, on `BinaryExpression` operators and boolean literals:

- ArithmeticOperator: `+` <-> `-`, `*` -> `/`
- RelationalBoundary: `<` <-> `<=`, `>` <-> `>=`
- EqualityOperator: `==` <-> `!=`
- LogicalOperator: `&&` <-> `||`
- BooleanLiteral: `true` <-> `false`

Type-aware (`MethodExpression`), driven by the receiver's *static
type* — only the exact `dart:core` element counts, so a member with
the same name on a user-defined class is never mutated, and neither
is a `dynamic` receiver:

| receiver type | swaps |
|---|---|
| `num` / `int` / `double` | `round` -> `floor`, `round` -> `ceil`, `ceil` -> `floor`, `floor` -> `ceil`, `x.abs()` -> `x` (removal) |
| `String` | `startsWith` <-> `endsWith`, `toUpperCase` <-> `toLowerCase`, `isEmpty` <-> `isNotEmpty` |
| `Iterable` / `List` / `Set` | `first` <-> `last`, `isEmpty` <-> `isNotEmpty`, `any` <-> `every` |
| `Map` | `containsKey` <-> `containsValue`, `isEmpty` <-> `isNotEmpty` |
| `DateTime` | `isBefore` <-> `isAfter`, `add` <-> `subtract` |

Generated files (`*.g.dart`, `*.freezed.dart`, `*.gr.dart`, `*.mocks.dart`,
`*.gen.dart`) are skipped. Mutants outside any function/method are skipped.

## Resolved types and the pre-run compile check

Mutant generation for target lib files uses **resolved units**
(`AnalysisContextCollection` over the target package root,
`currentSession.getResolvedUnit`). The target must have been
pub-get'ed (`.dart_tool/package_config.json` present); if resolution
fails or the package config is missing, generation falls back to the
syntactic AST, the run logs that clearly, typed mutators do not fire,
and there is no pre-run check. Syntactic mutant IDs are identical
under both paths (same scope/AST-path scheme), so caches stay valid.

Before any test run, each mutant to be executed is **pre-checked**:
the mutated file is written in place, the file is re-resolved
(`changeFile` + `applyPendingFileChanges` on the same context — no
fresh collection per mutant), and its severity-ERROR analysis errors
are compared against the unmutated file's error set (multiset
difference over error code + message; offsets excluded because
mutants shift them). A mutant with *new* errors becomes
`CompileError`, costs **no test run**, is excluded from the score,
and the report carries the first new error as its `statusReason`.
The file is always restored. A mutant the analyzer accepts is never
flagged — it is judged by the tests, as before.

Measured on this VM (example run below): **27.9 ms per pre-check**
on average vs **1234 ms per selected-file test run** — about 44x
cheaper. The first resolution of a run pays a one-off context setup
cost (~4 s).

## Flutter (naive)

When the target's `pubspec.yaml` depends on `flutter:` from the SDK,
the test command becomes `flutter test <selected files>` instead of
`dart test <selected files>` (baseline included); mutant generation
is unchanged. For Flutter targets the resolved-unit path needs the
Flutter SDK's Dart — when it cannot resolve, the syntactic fallback
applies.

**Verification status:** there is no Flutter SDK in the development
VM, so this is verified by unit tests (detection + command
construction) and an end-to-end run against a fake `flutter`
executable on PATH that logs its arguments and delegates to
`dart test` on a dependency-stripped copy (real `dart test` refuses
an unresolvable Flutter SDK dependency outright). That run invoked
`flutter test` 31 times — 1 baseline with all 3 selected files, then
one invocation per executed mutant with exactly its selected test
file — and produced the same verdicts as the Dart run. **Real
Flutter SDK verification is still pending.**

## select-tests

```
dart_mutator select-tests <target> [--since <ref>] [--format files|json]
```

Ranks the test files a change can break, using the last run's report
(or cache) plus the import graph:

1. test files recorded as `killedBy` for mutants in the changed
   functions, most kills first;
2. other `coveredBy` test files of those mutants, then test files
   the import graph selects for the changed lib files;
3. changed test files themselves, and test files importing a
   changed file.

Without `--since`, the whole `lib/` is in scope. The default output
is one file per line, ready for
``dart test $(dart_mutator select-tests <target> --since main)``;
`--format json` emits the groups with reasons and kill/cover counts.
When no usable report/cache exists, the ranking falls back to the
static import graph alone (groups 2/3 logic) and says so on stderr.

## Kill matrix

`--kill-matrix` runs each selected test file **separately** for each
executed mutant, so `killedBy` becomes the *complete* set of files
that kill the mutant on their own (file granularity, not test-case
granularity). The text summary and the report's `killMatrix` field
add:

- **detects nothing** — test files that cover at least one mutant
  but kill none;
- **subsumed** — test files whose kill set is a strict subset of
  another single file's (the largest such file is named);
- **duplicates** — groups of test files with identical kill sets.

Cache interaction: matrix-derived entries are stored as *complete*.
A later normal run may reuse them (keeping the complete killedBy —
never silently downgraded), while a matrix run does not reuse a
normal run's Killed entries (their kill set is the combined-run set,
not the complete one) and re-executes them; Survived and
CompileError entries are complete by construction and are reused by
both.

## Mutation schemata (`--schemata`)

Opt-in; the classic in-place path stays the default. Pure Dart VM
targets only — Flutter targets keep the classic path. `--schemata`
cannot be combined with `--kill-matrix` (usage error, exit 2):
the matrix needs separate per-file verdicts, and composing the two
is not implemented. Watch mode ignores `--schemata`/`--weak` and
uses the classic path (deliberate: schemata sessions and weak dry
runs are per-invocation machinery).

For each lib file F with eligible mutants, the file is instrumented
in place for the duration of F's session (restored in a `finally`,
like the classic path):

- A top-level `var $dartMutatorActive = -1;` is appended. If the
  file already mentions that name, schemata is skipped for the file.
- Each eligible site — the expression-level mutants: binary-operator
  mutants (arithmetic/relational/equality/logical), BooleanLiteral,
  and MethodExpression swaps whose replaced node is the whole
  invocation/property access — is rewritten to
  `($dartMutatorActive == <i> ? <mutated> : <original>)`. The
  conditional keeps evaluation lazy: operand source is duplicated
  textually but only the taken branch evaluates, exactly like the
  classic rewrite. A mutant nested inside another site's expression
  is built into the outer site's *original* branch, so activating
  the outer mutant never evaluates inner conditionals — the same
  semantics as the classic path, where the outer mutant's file
  contains the original inner expression.
- **Ineligible sites fall back to classic per-mutant runs** (the
  summary counts them): sites in const contexts (const
  initializers, annotations, default parameter values, const
  literals/patterns — detected from the AST ancestor chain at
  generation time), statement-level sites (none exist yet; guarded),
  `part of` files, and files whose instrumentation fails the safety
  checks.

Safety checks before schemata is trusted for F: (a) the
instrumented file must resolve with **no new analyzer errors** vs
the original (the batch-2 error-diff machinery applied to the whole
instrumented file); (b) a baseline driver run with active = -1 must
pass for each selected test file. If either fails, schemata is
disabled for F entirely and the classic path is used (logged).

Per (F, selected test file T) a **driver** is generated under
`<target>/.dart_mutator/drivers/`: it imports F by its `package:`
URI and T by relative URI, parses the active index from its
arguments, assigns it to F's `$dartMutatorActive`, and calls T's
`main()`. The driver is compiled **once** with
`dart compile jit-snapshot --enable-asserts` (JIT + asserts keep
semantics close to `dart test`; the compile's training run uses
index -1, and the driver scans its arguments for the first
integer-looking token so the training invocation is harmless).
Each mutant is then one process: `dart <snapshot> <index>` in the
target directory. If snapshot compilation fails or is unavailable,
the driver is run with plain `dart <driver> <index>` per mutant
instead — correct, but each run pays full program compilation
(~1 s+), which erases most of the speed advantage; the summary
says when this fallback was used. Per-run timeout: 120 s; a
timed-out driver run is treated as Killed with a `statusReason`
note (a mutant that hangs the tests is detected, same spirit as a
failing run). Snapshot compile timeout: 10 min, then the plain
fallback.

**Trust rule** (mirrors dart_mutant): a driver run that *fails*
counts as Killed directly. A driver run that *passes* is **not**
trusted — every apparent survivor is re-verified with one classic
in-place `dart test` run, and the classic verdict is final. The
summary reports killed-by-driver, re-verified count, and how many
re-verifications flipped the verdict (0 on the example).

Cache: final verdicts (after re-verification where applicable) are
cached exactly like classic verdicts, with an added `origin` field
(`schemata`; also `precheck` / `weak` / `classic`). Reuse across
classic and schemata modes is allowed for final verdicts — the
verdict, not the mechanism, is what is cached.

## Weak mutation (`--weak`)

Opt-in; may be combined with `--schemata` (the dry run is separate
instrumentation; infected mutants then go through the schemata or
classic path as selected) or used alone. VM targets only.

Before the mutant runs for a file F, one **dry run** per selected
test file runs the *unmutated* code with probes: every probed site
is rewritten to `$dartMutatorProbe(<i>, <original>, <mutated>)`,
which returns the original value and records site `i` as *reached*
on every evaluation and *infected* when the two values differ
(`==`). Records are appended synchronously to a file whose path
comes from the `DART_MUTATOR_PROBE_FILE` environment variable, at
most once per kind per process (in-memory dedup set), so hot loops
cannot flood the file. Verdicts use the union across F's selected
test files:

- reached but never infected → **Survived** without any mutant
  run, `statusReason: weak: not infected`;
- never reached → **Survived** without a run,
  `statusReason: weak: not reached` (kept distinct in the text
  summary and survivor list);
- infected → no weak verdict; the mutant runs normally.

Both decided kinds are counted separately in the summary as
**weakDecided**. Weak verdicts are final for those mutants (that
is the point of weak mutation) and are cached like others
(`origin: weak`); the dry run for F is skipped when every probed
mutant of F is already cache-reused.

**Probe restrictions.** Only BinaryExpression mutants whose
operands are side-effect-free are probed: identifiers, literals,
property accesses (`.length`, `.isEmpty`, `.first`), and
parenthesised/prefix/binary combinations of those. Any method
invocation operand disqualifies the site. This matters because
probing evaluates the *mutated* expression too — with pure operands
that is unobservable, with side effects it would not be. Two
further caveats: the infection test uses `==`, so probing a site
whose values have a user-defined `==` calls that code (another
reason operands are restricted); and the probe helper needs
`dart:io`, injected as a prefixed import (`as $dartMutatorIo`) plus
support declarations after the file's directives. If the file
already imports `dart:io` unprefixed, already mentions the
injected names, or the probe-instrumented file fails the same
no-new-errors safety check, weak is skipped for that file (logged)
and its mutants run normally.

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
| MethodExpression | `member-swap` | assert which member result is used (rounding direction, first vs last, before vs after, key vs value) |

The final record is `{"type": "summary", "total": ..., "killed": ...,
"survived": ..., "compileError": ..., "reused": ..., "executed": ...,
"prechecked": ..., "weakDecided": ..., "score": ...}`.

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

Mutants are classified first by the pre-run analyzer check (above):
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
dart run bin/dart_mutator.dart <target-package-dir> --weak
dart run bin/dart_mutator.dart <target-package-dir> --watch
dart run bin/dart_mutator.dart --dir <target-package-dir> --report out.json
dart run bin/dart_mutator.dart select-tests <target-package-dir> --since HEAD
dart run bin/dart_mutator.dart select-tests <target-package-dir> --since HEAD --format json
```

The cache lives in `<target>/.dart_mutator/cache.json`.

## Layout

```
bin/dart_mutator.dart     CLI (args, summaries, agent JSONL, watch mode, select-tests)
lib/src/mutant.dart       Mutant type, statuses, sha256 helper
lib/src/generator.dart    AST mutant generation (syntactic + type-aware), scope/AST paths, function hash + source
lib/src/resolver.dart     resolved units (AnalysisContextCollection) + pre-run compile check
lib/src/target.dart       Flutter detection + test command construction
lib/src/graph.dart        static import graph + test-file selection
lib/src/select.dart       select-tests ranking (pure) + data loading
lib/src/matrix.dart       kill-matrix summary computation (pure)
lib/src/gate.dart         score / threshold / baseline decision logic
lib/src/agent.dart        agent reporter records (JSONL)
lib/src/differ.dart       unified-diff (-U0) parsing + `git diff` runner
lib/src/cache.dart        result cache + selected-files hash (+ kill-set completeness)
lib/src/runner.dart       discovery, baseline, pre-check, execution (in-place + restore), report builder
lib/src/schemata.dart     schemata/probe instrumentation (pure text transforms), eligibility, probe parsing, driver source
lib/src/schemata_session.dart  driver compile/run machinery, safety checks, weak dry runs
test/generator_test.dart  unit tests: generation, identity, diff, heuristic
test/batch1_test.dart     unit tests: graph selection, gate, baseline decision, cache granularity, agent records
test/batch2_test.dart     unit tests: flutter detection/command, ranking, matrix summary, cache completeness, typed mutators + pre-check on the example
test/batch3_test.dart     unit tests: schemata/probe instrumentation shape, eligibility, probe eligibility, weak verdict logic, driver generation
example/                  demo target package (see below)
```

## Demo: `example/`

A small pricing package whose tests (all passing on the original
code) deliberately leave two gaps: the boundary value of
`freeShipping` (`>=` -> `>` survives) and the mixed inputs of
`promoEligible` (`||` -> `&&` survives). A second lib file,
`lib/tax.dart`, has its own `test/tax_test.dart`; neither test file
imports the other lib file, so test selection is observable in the
run log (`lib/pricing.dart: selected tests: test/pricing_test.dart`,
`lib/tax.dart: selected tests: test/tax_test.dart`).

Batch 2 added `lib/stats.dart` (with `test/stats_test.dart`) for the
typed mutators: rounding, `abs()`, `first`, `any`, `containsKey`,
`isAfter`, `add`, `startsWith`, `toUpperCase` on core types. Its one
deliberate survivor is the `abs()` removal in `magnitude` (only
positive inputs are tested); its `productAsInt` (`int` `*` -> `/`)
mutant is the pre-check's demonstration — a `double` returned as
`int` does not compile. `stats.dart` also defines a user class
`Counter` with `first`/`round()` members and a `dynamic` receiver
function to prove same-named members are *not* mutated.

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

## Measured results — batch 2 (2026-11-20, Dart SDK 3.13.3, this VM)

Tool itself:

- `dart test` — **36 tests, all passed** (21 pre-batch-2 + 15 new:
  flutter detection/command, error-signature diff, select-tests
  ranking, matrix summary, cache completeness, typed generation and
  the pre-check against the example)
- `dart analyze` — **No issues found**

Demo on `example/` (31 mutants: 11 pricing, 4 tax, 16 stats — of
which 13 are `MethodExpression` typed mutants):

| run | total | killed | survived | compileError | reused | executed | prechecked | wall |
|---|---|---|---|---|---|---|---|---|
| 1st run (cold cache) | 31 | 27 | 3 | 1 | 0 | 30 | 1 | ~56 s |
| 2nd run (immediate) | 31 | 27 | 3 | 1 | **31** | **0** | 1 | ~16 s (no test runs, no baseline) |

Survivors: the two deliberate pricing gaps (unchanged from batch 1)
plus the deliberate typed survivor `lib/stats.dart:24
MethodExpression x.abs() -> x`. Score 90.0%, exit code 1.

Pre-run compile check:

- The `productAsInt` mutant (`int` `*` -> `/`) is classified
  `CompileError` by the pre-check with **0 test executions** —
  `executed` is 30, not 31, and the report's `statusReason` is
  `CompileTimeErrorCode.RETURN_OF_INVALID_TYPE_FROM_FUNCTION: ...`.
- All other 30 mutants passed the check and were judged by tests
  (including compilable typed mutants such as `round` -> `floor`).
- Cost: 31 mutants checked in 866 ms (**27.9 ms/mutant** average)
  vs an average selected-file test run of **1234 ms** in the same
  run — the check is ~44x cheaper than the test run it can replace.
- A unit test asserts no typed mutant is generated for the example's
  user-defined `Counter.first` / `Counter.round()` or for the
  `dynamic` receiver in `dynFirst`.

Batch 1 regression checks (all re-run for batch 2):

- Pricing/tax verdicts unchanged (same killed/survived counts and
  the same two survivors); second run reuses all 31.
- Baseline: a scratch copy with a broken expectation aborts with
  **exit code 4**, writes no report, and leaves all lib files
  byte-identical (md5 verified).
- Threshold: score is now 90.0%, so `--threshold-break 90` passes
  and `--threshold-break 95` fails the gate (stderr
  `QUALITY GATE FAILED`), as expected.
- Agent reporter: 3 survivor JSONL records (the new one has
  `fix: member-swap`) plus the summary record.
- Cache granularity: appending a comment to `test/tax_test.dart` in
  a scratch copy re-executes only the 4 tax mutants
  (**reused 27 / executed 4**).

Diff-driven + select-tests (git-initialised scratch copy, one-line
edit parenthesising `bonusPoints`' return):

- `dart_mutator <scratch> --since HEAD`: **1 mutant considered**,
  executed 1, killed 1, exit 0.
- `dart_mutator select-tests <scratch> --since HEAD`: outputs
  exactly `test/pricing_test.dart` (group 1, kills 1, covers 1);
  the tax and stats test files are excluded. `--format json` shows
  `usedRunData: true` with the same single group-1 entry.

Kill matrix (scratch copy of `example/` extended with two extra
pricing test files asserting the same `applyDiscount` case and one
deliberately weak tax test file that runs the code but asserts
almost nothing; `--kill-matrix --force`, ~83 s):

- Verdicts unchanged (27 killed / 3 survived / 1 compileError).
- The `applyDiscount` `*` -> `/` mutant's `killedBy` is the complete
  set `[test/pricing_test.dart, test/shared_kill_test.dart,
  test/shared_kill2_test.dart]`; the `bulkTotal` `*` mutant's is
  `[test/pricing_test.dart]` alone.
- Summary: `detects nothing: test/weak_test.dart`; both shared files
  are **subsumed** by `test/pricing_test.dart` and form a
  **duplicates** pair. The same data appears in the report's
  `killMatrix` field.
- A second `--kill-matrix` run reuses all 31 results and reproduces
  the same matrix summary from the cached complete kill sets.

Flutter (fake executable, see the Flutter section): 31 logged
invocations — `flutter test test/pricing_test.dart
test/stats_test.dart test/tax_test.dart` once for the baseline, then
`flutter test <one selected file>` per executed mutant (15 stats +
11 pricing + 4 tax; the pre-checked CompileError mutant cost no
invocation) — with the same verdicts as the Dart run (27/3/1).

## Measured results — batch 3 (2026-11-20, Dart SDK 3.13.3, this VM)

Tool itself:

- `dart test` — **54 tests, all passed** (36 pre-batch-3 + 18 new:
  mutant metadata for schemata/weak, const-context flagging, probe
  eligibility, instrumentation shape incl. nesting and same-node
  chaining, probe output parsing, weak verdict table, driver
  generation)
- `dart analyze` — **No issues found**

Classic regression (batch 1+2 behaviour, re-measured): example
verdicts unchanged (**27 killed / 3 survived / 1 CompileError**,
score 90.0%, exit 1, wall ~55 s cold); second run **reused 31 /
executed 0**; `--since HEAD` on a clean tree considers 0 mutants;
`select-tests`, `--reporter agent` and `--kill-matrix --force`
(27/3/1) all still work; a broken-expectation fixture still aborts
with **exit code 4** at the baseline.

Schemata differential (example, cache cleared, classic verdicts as
ground truth):

| mode | wall | per-mutant run cost | verdicts |
|---|---|---|---|
| classic | ~55.5 s | `dart test` avg **1222 ms** (30 runs, 36.7 s total) | 27 / 3 / 1 |
| `--schemata` | ~37.9 s (incl. 12.8 s one-time compile of 3 drivers, ~4.3 s each; ~25.1 s excluding it) | driver process avg **~101 ms** (30 runs, 3018 ms total) — ~12x cheaper | 27 / 3 / 1 |

- **Per-mutant differential: 0 mismatches out of 31.**
- 27 mutants killed by driver runs; the 3 apparent survivors were
  re-verified classically and **0 flipped** (the trust rule cost 3
  classic runs; all three are the deliberate survivors).
- `--weak --schemata` combined also gives 27/3/1 (weak decided 2
  first, schemata handled the rest; only 1 apparent survivor left
  to re-verify).
- `--schemata --kill-matrix` is rejected with a usage error
  (exit 2).

Const-context fallback (scratch fixture, one file with a
schemata-eligible body site and a `+` mutant in a default parameter
value, same `--schemata` run): the body mutant was **Killed
[schemata]** via one driver run (206 ms), the default-value mutant
was **Killed via the classic path** in the same run — the fallback
is per-site and observable in the run log and the report's
`origin` field.

Weak differential (example, cache cleared, `--weak` with classic
main runs):

- **15 probed** sites (of 30 executed-path mutants; the rest are
  BooleanLiteral / MethodExpression / non-pure-operand sites),
  **15 reached, 13 infected**.
- **weakDecided: 2**, both `weak: not infected`, both also classic
  Survivors — **0 status mismatches vs classic overall, and 0
  weak-decided mutants that classic Killed** (the hard-failure
  condition). Runs saved: 2 of 30.
- The pricing `>=` -> `>` survivor is **not infected**: no test
  ever evaluates `subtotal == 5000`, so `>=` and `>` never produce
  different values — weak mutation proves the boundary is untested
  rather than merely undetected. The `||` -> `&&` survivor is also
  not infected (no mixed true/false inputs). The `abs()` survivor
  is a MethodExpression mutant and is never probed.
- Wall ~66.5 s vs classic ~55.5 s in the same session: on this
  small example the 3 dry runs (one plain-`dart` driver run per
  test file, each costing about one classic run) cost more than
  the 2 saved runs. Weak pays off when a larger share of mutants
  is uninfected/unreached, or when test runs are slow; the
  *decision* value (proving non-infection) is already there.

Watch: `--watch --schemata --weak` prints that both flags are
ignored in watch mode and runs the classic path (verified).
