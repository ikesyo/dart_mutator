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
6. **Batch 4 additions:** per-test-case coverage (`--coverage`) —
   test cases are enumerated statically, per-case reach is collected
   with the batch 3 probes, and probed mutants are judged by running
   only the cases that reach them (or decided without a run when no
   case reaches them).
7. **Batch 5 additions:** plugins — custom mutators composed in as
   a library (`MutatorPlugin` span proposals, converted and
   validated by the core), and reporter plugins that receive the
   JSON report via a subprocess (`--reporter-plugin`).

Local prototype only; not published anywhere.

## Design mapping to mizchi/mutator

| mutator concept | this prototype |
|---|---|
| Diff-driven: `--since <ref>` runs only mutants touched by `git diff` | `--since <ref>` runs `git diff -U0 <ref> -- '*.dart'`, parses the new-side line ranges, and only runs/reports mutants on changed lines of changed `lib/` files |
| Position-independent mutant identity (`file + scope path + AST path + mutator + replacement`) | Mutant `id = scopePath \| astPath \| mutator \| original->replacement`. `scopePath` is `file::[Class::]function`; `astPath` is the sequence of AST node types + child indices from the enclosing function node down to the mutated node. No line, column, or offset is in the id |
| Result reuse keyed by the hash of the enclosing function | Each cache entry stores `functionHash` = SHA-256 (package:crypto) of the enclosing function node's source text, plus a hash of the test files *selected for that mutant* (see below). An entry is reused only if **both** match; a reused mutant never triggers a test run |
| Per-test coverage (run only the tests that can kill a mutant) | Two levels: a static import graph selects the `*_test.dart` files that transitively import the mutated lib file; with `--coverage` (batch 4), probe-eligible mutants are narrowed further to the individual test *cases* that reach them |
| Baseline (tests must pass before mutants mean anything) | Selected tests run once on the unmutated code whenever at least one mutant will be executed; failure aborts with exit code 4 (mirroring mutator) and no report is written. `--no-baseline` skips it |
| Thresholds / quality gate | `--threshold-break <n>`: gate fails when the mutation score (killed / (killed + survived), CompileError excluded) is below `n` |
| Agent reporter (`--reporter agent`) | JSONL survivor records for coding agents: mutant, enclosing function source, selected tests, and a mutator-derived fix hint |
| Type-aware mutators | Mutants are generated from *resolved* units; `MethodExpression` swaps members (e.g. `round` -> `floor`) based on the receiver's static type |
| Type-check / compile-error separation | A pre-run analyzer check classifies mutants that introduce new compile errors as `CompileError` *without* a test run (heuristic fallback below) |
| Kill matrix / select-tests | `--kill-matrix` records the complete killedBy set per mutant and summarises useless/subsumed tests; `select-tests` ranks the tests a diff can break |
| Mutation schemata (compile all mutants once, switch at runtime) | `--schemata`: each eligible site becomes `($dartMutatorActive == i ? mutated : original)`; a per-(file, test-file) driver compiled once with `dart compile jit-snapshot` is run once per mutant with the active index as its argument |
| Weak mutation (reach + infection in one dry run) | `--weak`: probes wrap side-effect-free binary-expression sites in a dry run; reached-but-never-infected and never-reached mutants are decided Survived without a mutant run |
| mutation-testing-elements report | Minimal schema v2 JSON at `reports/mutation/mutation.json` (or `--report`), now including `coveredBy` (selected test files) and `killedBy` per mutant |
| Plugins (custom mutators / reporters) | Mutators: library composition — a `MutatorPlugin` proposes source-span replacements, the core validates and converts them into full mutants (no dynamic loading; the user's own entrypoint passes plugins to `runDartMutator`). Reporters: `--reporter-plugin <command>` subprocesses fed the report JSON on stdin |

### Deliberate differences from mutator

- In `--since` mode, out-of-diff mutants are **omitted entirely** from
  the report and score. mutator keeps them as `Pending`; this prototype
  does not.
- `killedBy` is file-*set* granularity: when several selected test
  files run in one invocation for a mutant, all of them are recorded
  as the killing set. Under `--coverage` (batch 4) the report
  additionally carries `coveredByCases` / `killedByCases` for
  case-granular mutants, but the default run stays file-level.

## Known limitations

The original feature list is complete (batches 1–5). What remains
is a verification gap, not a missing feature:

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

## Per-test-case coverage (`--coverage`)

Batch 4 upgrades the granularity for probe-eligible mutants from
test *files* to test *cases*. Opt-in; VM targets only (Flutter
targets keep file-level behaviour, as for schemata/weak); ignored
in watch mode.

**Static enumeration.** Each selected test file's cases are
enumerated from its AST: `test(...)` / `testWidgets(...)` calls in
`main` whose first argument is a plain string literal, with literal
`group('...')` nesting joined by single spaces — exactly the full
names `package:test` reports and `--name` matches. Enumeration is
all-or-nothing per file: a non-literal case/group name anywhere, a
test/group call inside a loop, a conditional, or a helper function,
or a file with no `main`/no literal cases flips the whole file to
**fallback** (it then contributes whole-file units only, exactly
the pre-batch-4 behaviour). A partially known case list would
silently corrupt covering sets, so there is no partial mode.

**Collection.** Per (lib file, test file) pair, the batch 3 probe
instrumentation is written in place once and every enumerated case
is run separately — `dart test <file> --name '^<full name>$'`
(every regex metacharacter escaped, anchored at both ends) — each
with its own probe file, recording which probe sites that case
reached. The per-case runs go through `dart test` subprocesses, not
the schemata driver: the driver relies on package:test's program
bootstrap, which offers no name filter, and driving test_core's
Loader/Engine directly means re-assembling what `dart test` builds
on APIs that are not stable across test_core versions. A case run
that fails on probed-but-unmutated code, matches no test at
runtime, or hits a compile error in the instrumented file abandons
collection for that file (nothing is cached for the pair) — the
instrumentation is never trusted over the tests themselves.

**Judging.** A mutant whose covering set (union over its selected
files) is empty is decided **Survived** without a run
(`statusReason: coverage: not reached`, origin `coverage`).
Otherwise it is judged by running only its covering units —
single cases, plus whole-file units for fallback files — in
kill-fast order (stop at the first killing unit; Survived requires
every covering unit to pass). With `--kill-matrix`, every covering
unit runs and `killedByCases` is the complete case-level kill set;
the summary then also prints a case-granularity kill matrix
(detects-nothing / subsumed / duplicates over cases, reusing the
file-level computation). A case unit that matches no test at
runtime means the enumeration lied: that mutant falls back to
file-level judging. With `--schemata`, coverage contributes only
the not-reached decision; judging stays at file granularity.
Precedence with `--weak` is structural: the weak phase runs first
and decides the mutants it can, so with both flags the not-reached
decisions carry the weak reason.

**Data model and cache.** Only probe-eligible mutants (the
side-effect-free binary-expression sites) have case-level data;
all other mutants keep file-level `coveredBy`/`killedBy`, and the
report says so per mutant (`coverageGranularity: case` plus
`coveredByCases`/`killedByCases` are present only for
case-granular ones). The agent reporter includes `coveredByCases`
for case-granular survivors — those are exactly the tests to
strengthen — and `select-tests --format json` gains per-case
kill/cover counts when the last run recorded them. Coverage data
is cached in the same `cache.json` (format version 3), keyed by
lib file + test file, and is valid per mutant while the test
file's content hash and the mutant's enclosing-function hash both
match: editing a test case invalidates only that (lib, test)
pair's data, editing a lib function only that function's mutants.
A case-granular Survived verdict is keyed to a hash of its
covering unit set and is reused only while the current covering
set hashes the same; a case-granular Killed is valid generally
(its killing case is recorded). One fix fell out of this batch:
the probe helper's mutated parameter is now typed `Object?`, so a
mutant whose mutated expression has a different static type
(`int a * b` -> `a / b`) no longer makes the probe-instrumented
file fail to compile — batch 3's weak dry run never noticed
because the pre-check had already removed the one such mutant.

## Plugins

Batch 5 adds the two extension points, with deliberately different
mechanisms — chosen around Dart's lack of dynamic code loading
(mirrors is VM-only and deprecated; FFI exposes a C-shaped ABI).

### Custom mutators: library composition

A mutator plugin implements `MutatorPlugin` (exported from
`package:dart_mutator`):

```dart
class MyPlugin extends MutatorPlugin {
  @override
  String get name => 'my_plugin'; // namespaces the mutator names

  @override
  List<MutatorProposal> generate(MutatorContext context) {
    // context.file, context.source, context.unit (the analyzer
    // AST — resolved when available), context.resolved,
    // context.packageName
    return [
      MutatorProposal(
        offset: 42, end: 44, // a span of context.source
        replacement: '43',
        mutatorName: 'MyMutator', // stored as `my_plugin:MyMutator`
      ),
    ];
  }
}
```

A plugin only *proposes* `{offset, end, replacement, mutatorName}`
spans. The core validates each proposal and converts it into a
full `Mutant` with the standard machinery — enclosing function
(scope path, function hash and source), AST path of the smallest
node covering the span, and the usual position-independent id
(the namespaced mutator name keeps plugin mutants identifiable in
reports and the cache, and built-in ids untouched). Validation
failures are skipped and counted in the run log, never fatal:

- span out of bounds;
- span with no enclosing function/method/getter/constructor (e.g.
  a top-level variable initializer — the function-hash machinery
  needs an enclosing function);
- duplicate of an existing mutant (same span and replacement).

A plugin whose `generate` throws is skipped for that file
(logged). Accepted plugin mutants flow through the **entire**
existing pipeline unchanged: the pre-run compile check (a plugin
replacement that introduces type errors is a `CompileError`,
verified below), import-graph test selection, the cache,
thresholds and all reporters. Schemata may judge a plugin mutant
only when its span is exactly one expression node (the core can
then rewrite that node as a conditional); plugin mutants are never
probe-eligible — the core cannot prove a plugin replacement
side-effect-free — so weak mutation and per-case coverage treat
them at file granularity.

Composition is the honest limitation: **the stock `dart_mutator`
executable cannot load mutator plugins.** The CLI's run logic is
the library function `runDartMutator(args, {plugins})`
(`lib/src/cli.dart`; `bin/` is a thin wrapper), and a user writes
their own entrypoint that imports the core plus their plugin
packages and passes instances in — compile-time composition with
full type safety, the same model build_runner uses for builders:

```dart
Future<void> main(List<String> args) async {
  exitCode = await runDartMutator(args, plugins: [MyPlugin()]);
}
```

`example_plugin/` is a complete working example: an
integer-literal increment plugin (`5000` -> `5001`, const contexts
excluded), a composed entrypoint (`tool/run_with_plugin.dart`),
its own tests, and a README.

### Reporter plugins: subprocess + JSON

`--reporter-plugin <command>` (repeatable; commands run in order)
needs no composition, so the stock executable supports it. After
a run finishes and its report is built — including runs ending
with survivors or a gate failure, but **not** after a baseline
abort (there is no report) — each command is executed via the
shell (`sh -c <command>`) and fed the run's full JSON report on
stdin: exactly the document written to the report file. The
process also inherits four summary values as environment
variables (added to the parent environment):
`DART_MUTATOR_SCORE` (percent, one decimal, or `n/a`),
`DART_MUTATOR_KILLED`, `DART_MUTATOR_SURVIVED`, `DART_MUTATOR_TOTAL`.

Output contract: the plugin's stdout and stderr are captured and
relayed to the tool's **stderr** with a `[reporter-plugin]`
prefix, so machine-readable stdout (`--reporter agent` JSONL) is
never polluted. Failure contract: a non-zero exit, a command that
cannot be started, or a timeout (30 s, then killed) produces a
`[reporter-plugin] WARNING:` line on stderr; the remaining
plugins still run and the tool's exit code is **unaffected**.
Reporter plugins also fire on each watch-mode rerun (every rerun
is a completed run). `example_plugin/tool/survivors_reporter.dart`
is a demo: it writes a `survivors.md` (surviving mutants with
file/line/mutator and the enclosing function source) into the
current directory.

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
dart run bin/dart_mutator.dart <target-package-dir> --coverage
dart run bin/dart_mutator.dart <target-package-dir> --coverage --kill-matrix
dart run bin/dart_mutator.dart <target-package-dir> --watch
dart run bin/dart_mutator.dart <target-package-dir> --reporter-plugin 'dart /path/to/example_plugin/tool/survivors_reporter.dart'
dart run example_plugin/tool/run_with_plugin.dart <target-package-dir>
dart run bin/dart_mutator.dart --dir <target-package-dir> --report out.json
dart run bin/dart_mutator.dart select-tests <target-package-dir> --since HEAD
dart run bin/dart_mutator.dart select-tests <target-package-dir> --since HEAD --format json
```

The cache lives in `<target>/.dart_mutator/cache.json`.

## Layout

```
bin/dart_mutator.dart     thin wrapper over runDartMutator (lib/src/cli.dart)
lib/src/cli.dart          CLI (args, summaries, agent JSONL, watch mode, select-tests) as the library function runDartMutator
lib/src/plugin.dart       batch 5: MutatorPlugin / MutatorContext / MutatorProposal (custom mutators)
lib/src/reporter_plugin.dart  batch 5: reporter-plugin subprocess runner (stdin JSON, env, stderr relay, failure contract)
lib/src/mutant.dart       Mutant type, statuses, sha256 helper
lib/src/generator.dart    AST mutant generation (syntactic + type-aware), scope/AST paths, function hash + source, plugin proposal conversion
lib/src/resolver.dart     resolved units (AnalysisContextCollection) + pre-run compile check
lib/src/target.dart       Flutter detection + test command construction
lib/src/graph.dart        static import graph + test-file selection
lib/src/select.dart       select-tests ranking (pure) + data loading
lib/src/matrix.dart       kill-matrix summary computation (pure)
lib/src/gate.dart         score / threshold / baseline decision logic
lib/src/agent.dart        agent reporter records (JSONL)
lib/src/differ.dart       unified-diff (-U0) parsing + `git diff` runner
lib/src/cache.dart        result cache + selected-files hash (+ kill-set completeness, case coverage data)
lib/src/runner.dart       discovery, baseline, pre-check, execution (in-place + restore), report builder
lib/src/schemata.dart     schemata/probe instrumentation (pure text transforms), eligibility, probe parsing, driver source
lib/src/schemata_session.dart  driver compile/run machinery, safety checks, weak dry runs, per-case coverage collection
lib/src/coverage.dart     batch 4: static test-case enumeration, coverage data model, covering plans (pure)
test/generator_test.dart  unit tests: generation, identity, diff, heuristic
test/batch1_test.dart     unit tests: graph selection, gate, baseline decision, cache granularity, agent records
test/batch2_test.dart     unit tests: flutter detection/command, ranking, matrix summary, cache completeness, typed mutators + pre-check on the example
test/batch3_test.dart     unit tests: schemata/probe instrumentation shape, eligibility, probe eligibility, weak verdict logic, driver generation
test/batch4_test.dart     unit tests: case enumeration, --name patterns, coverage data model + plans, case cache fields, probe type-widening fix
test/batch5_test.dart     unit tests: proposal -> Mutant conversion + validation, reporter-plugin runner
example/                  demo target package (see below)
example_plugin/           batch 5 demos: integer-literal mutator plugin + composed entrypoint, survivors reporter plugin (own package, own tests)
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

## Measured results — batch 4 (2026-11-20, Dart SDK 3.13.3, this VM)

Tool itself:

- `dart test` — **81 tests, all passed** (54 pre-batch-4 + 27 new:
  case enumeration incl. fallback triggers, anchored `--name`
  patterns, FileCoverage validity, covering plans, cache case
  fields and covering-set reuse rules, the probe `Object?` fix)
- `dart analyze` — **No issues found**

Classic regression (no `--coverage`): example verdicts unchanged
(**27 killed / 3 survived / 1 CompileError**, score 90.0%); second
run **reused 31 / executed 0**.

Enumeration correctness: the statically enumerated names match
`dart test`'s own reported case names **exactly** (same names,
same order) for all three example test files — pricing 16, stats
25, tax 8 (49 total, 0 fallback files).

Coverage run on the example (cache cleared):

- **Per-mutant differential vs classic: 0 mismatches out of 31**
  (reproduced on a second fresh copy).
- **15 mutants judged at case granularity** (the probe-eligible
  ones), 0 not-reached skips — every probed mutant of the example
  is reached by at least one case, so the skip path is exercised
  by the unit tests and the weak batch-3 data rather than here.
- Collection cost: **49 runs** (one per case per (lib, test) pair).
  Judging cost: **23 case runs vs the 15 whole-file runs** the
  same mutants would have cost classically — *saved −8*, i.e. on
  this small example case runs outnumber the file runs they
  replace (several mutants are covered by 2–4 cases in one small
  file, and kill-fast cannot help the survivors). Wall: **122 s**
  vs **57 s** classic in the same session. Per-case coverage does
  not pay off at example scale; it pays when test files are large
  and covering sets are small relative to them, and its collection
  cost is paid once per change (see the cache numbers below).

Spot proof (probe covering sets vs classic per-case runs, all 16
pricing cases run individually against each mutant):

- bonusPoints `+` -> `-` (Killed): the classic per-case failing
  set is exactly {`bonusPoints adds a flat 10`} — identical to the
  probe-derived covering set, and to the recorded
  `killedByCases`.
- freeShipping `>=` -> `>` (Survived): the probe covering set is
  the two freeShipping cases; **all 16 cases pass** against the
  mutant classically (failing set ∅), so the probe data correctly
  bounds where a killer could exist — there is none.

Many-case fixture (scratch package, one 12-case test file: 2
shippingFee cases + 10 unrelated doubleIt cases): the
`total >= 3000` mutant's covering set came out as exactly the 2
shippingFee cases; kill-fast judged it with **1 case run**
(`killedByCases: [shippingFee free at exactly 3000]`), never
touching the other 10 cases.

Cache behaviour (example, `--coverage`):

- Second run: **reused 31 / executed 0, 0 collection runs**
  (18 s wall) — verdicts and coverage are both served from cache.
- After appending a comment to `pricing_test.dart` only: coverage
  was recollected **only for the pricing pair** (16 runs), the
  stats/tax verdicts stayed reused (**reused 20 / executed 11** —
  pricing's 11 mutants re-judged because their selected-tests hash
  changed, the pre-existing file-level verdict granularity), and
  the verdicts were unchanged (27/3/1).

## Measured results — batch 5 (2026-11-20, Dart SDK 3.13.3, this VM)

Tool itself:

- `dart test` — **95 tests, all passed** (81 pre-batch-5 + 14 new:
  proposal -> Mutant conversion incl. mutator-name namespacing and
  astPath/functionHash equality with the built-in on the same node,
  validation skip counts, the reporter-plugin runner incl. env
  vars, ordering and the timeout path)
- `dart analyze` — **No issues found** (root package and
  `example_plugin/`; the example plugin's own 4 tests pass)

Classic regression (scratch copy of `example/`): verdicts
unchanged (**27 killed / 3 survived / 1 CompileError**, score
90.0%, exit 1); second run **reused 31 / executed 0**; a
broken-expectation copy still aborts at the baseline with
**exit code 4**.

Mutator plugin run (`example_plugin/tool/run_with_plugin.dart` on
a scratch copy of `example/`):

- The integer-literal plugin produced **9 mutants from 9
  proposals, 0 skipped** (5 in pricing.dart, 3 in stats.dart, 1 in
  tax.dart). Run totals: **40 mutants, killed 34 / survived 5 /
  CompileError 1**, score 87.2%, exit 1.
- Plugin verdicts: **7 killed, 2 survived**. The survivors are
  `100 -> 101` in `applyDiscount` and `5000 -> 5001` in
  `freeShipping` — both thresholds whose exact boundary no test
  pins (the `5000` literal mutant survives for the same reason the
  `>=` operator mutant does; the plugin sees the same test gaps
  from a different angle).
- Built-in verdicts unchanged: a per-mutant comparison of the
  classic and plugin-run reports shows **0 status mismatches and
  0 missing ids** over all 31 built-in mutants.
- Second plugin run: **reused 40 / executed 0** — plugin verdicts
  are cached under their namespaced ids like built-in ones.

Pre-check on plugin mutants (scratch fixture
`int answer() => 41 + 1;` plus a scratch plugin replacing integer
literals with a string literal): both plugin mutants
(`stringify:IntToString`) were classified **CompileError by the
pre-run analyzer check** — `prechecked: 2`, and the only executed
mutant was the built-in `+` -> `-` (Killed). Totals 3 mutants,
score 100.0%, exit 0.

Reporter plugins (on the example, cached runs):

- `survivors_reporter.dart` wrote a `survivors.md` containing
  **exactly the 3 known survivors** (the two pricing gaps and the
  `abs()` removal), each with file/line/mutator and the enclosing
  function source; its confirmation line was relayed as
  `[reporter-plugin] survivors_reporter: wrote survivors.md
  (3 surviving mutant(s))`.
- Failing reporters: `--reporter-plugin 'exit 3'` produced
  `[reporter-plugin] WARNING: "exit 3" exited with code 3`, an
  unknown command produced the same warning with code 127, both
  plugins in one invocation ran, and the tool's exit code stayed
  **1** (survivors present) in every case.
- Agent stdout purity: `--reporter agent --reporter-plugin cat`
  printed **4 stdout lines, all valid JSON** (3 survivor records +
  summary), while the relayed report JSON went to stderr with the
  `[reporter-plugin]` prefix.
