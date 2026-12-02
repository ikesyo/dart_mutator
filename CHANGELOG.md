# Changelog

## Unreleased

Soundness fixes to the 0.8.0 mutator expansion, from review:

- Fixed: **equivalence proofs vs extension types**. A type is
  no longer proven non-nullable when it is an extension type
  whose representation type admits null (`extension type
  E(int? v)` wraps null despite having no `?` suffix), nor when
  it is a type parameter bounded by such a type. `?.`, `??`
  keep-left and `!` mutants on those types are executed again
  instead of being wrongly `Ignored`.
- Fixed: **`??` keep-left equivalence** additionally requires
  the left operand's static type to be identical to the whole
  expression's: `(1 ?? 2.5)` is typed `num`, the kept `1` is
  `int`, and extension dispatch on the result can tell them
  apart.
- Fixed: **type-changing `NullCoalesce` operand replacements**
  (kept operand's static type not proven identical to the
  expression's — including an integer literal on the right that
  the `??` coerced to double, which reads identical but reverts
  to `int` standalone) are judged by the classic path in every
  mode.
  Schemata's combined conditional and weak probing observe such
  a swap through the wrong static type and could report false
  kills / false survivals, which were then cached.
- Fixed: the **weak probe** counts a runtime-type difference
  as infection, so `a ?? b` with `a = 1` (int) and `b = 1.0`
  (double) no longer looks uninfected under `==`.
- Fixed: **`CallRemoval` id collisions** — repeated identical
  cascade sections (`..step()..reset()..step()`) now get
  distinct ids (the section's own AST path), so they no longer
  share a verdict-cache or accept-list entry. The first section
  of a null-shorting cascade (`x?..a()..b()`) is never removed:
  its `?..` guards the remaining sections.
- Fixed: **`ReturnValue`** no longer proposes `null` for a bare
  type parameter (`T identity<T>(T x) => x`); `T?` still
  qualifies. Byte-identical edits proposed by two mutators
  (e.g. `return x ?? 0;`) are now generated once, and the
  already-that-constant check compares literal values, so
  `return "";` gets no `''` mutant.
- Fixed: **coverage collection** no longer probes
  equivalence-proven mutants (their replacements were
  evaluated during collection and their ids written into the
  coverage cache).

Further soundness fixes from the re-review of the above:

- Fixed: **verdict caches now carry a judging-semantics
  version**. Verdicts recorded under older judging rules (for
  example a weak `Survived` from before the operand-swap fixes)
  were reused after an upgrade because mutant ids do not change
  when the rules do. A cache written under a different (or no)
  judging version now has its verdicts discarded on load, with
  the discard logged.
- Fixed: **type-changing `??` detection is general**. It now
  also flags operands whose type comes from context — a
  collection or function literal kept by a `??` swap (inside
  the expression `xs ?? []` the `[]` is a `List<int>`; standalone
  it re-infers) — and looks through parentheses, so
  `(1.0 ?? (2))` is routed to the classic path like
  `(1.0 ?? 2)`.
- Fixed: the **weak probe** counts a signed-zero difference as
  infection: `-0.0 == 0.0` with the same runtime type, but
  `pick(-0.0, 0.0)` is observably different from
  `pick(null, 0.0)` to an `isNegative` assertion. (The remaining
  blind spot — equal-but-distinct objects observed through
  identity — is documented as a known limitation of weak mode.)
- Fixed: **`ReturnValue` no-op suppression is narrower**. A
  double literal in a `num` function (`return 0.0;`) now gets
  its `0` mutant (the swap flips `f() is int`), and
  `return const <int>[];` gets its `[]` mutant (constness and
  typing are observable); only same-kind numeric literals, a
  double literal under an exactly-`double` return type, and
  plain untyped non-const empty collections are still
  suppressed.
- Fixed: **generation dedup merges routing metadata**. When
  two mutators propose the identical edit, the kept mutant (the
  first proposer's, with its id) now also keeps a
  `typeChangingOperand` restriction or equivalence proof from
  any proposer, instead of dropping the restriction with the
  duplicate.
- Fixed: **`ReturnValue`** no longer proposes `null` for an
  extension type over a nullable representation
  (`extension type E(int? v)`): its values can wrap null, but
  the literal `null` is not assignable to `E`. The proposal now
  follows the declared type's own nullability (`E?` and `int?`
  still qualify).
- Fixed: **mutant id scopes name the full declaration chain** —
  extension and extension type declarations and outer functions
  are now included, so same-named methods of two extension
  types (or same-named local functions in different outer
  functions) no longer produce colliding ids.

Further soundness fixes from the final confirmation review:

- Fixed: **type-changing `??` detection is now a whitelist**.
  The general detection still enumerated dangerous operand
  shapes, and a conditional operand slipped through it: in
  `(1.0 ?? (flag ? 2 : 3))` the conditional's branches inherit
  the double context one level down, so its static type reads
  identical to the whole expression's inside the `??` while
  the standalone replacement is `int`-typed again — schemata
  could still report a false kill for the keep-right mutant.
  A `??` operand replacement now stays eligible for schemata
  and weak probing only when the kept operand's static type is
  identical to the whole expression's *and* the operand —
  under any parentheses — is an intrinsically-typed shape: an
  identifier, a member access, an invocation, an index, `this`
  or `super`. Everything else is judged by the classic path.
  The judging-semantics cache version is bumped to 2, so
  verdicts recorded under the enumeration rules are discarded
  on load.
- Fixed: **`ReturnValue` proposes `null` for a nullable
  `FutureOr` return** (`FutureOr<int>? f() { return 1; }`):
  the declared type's own `?` suffix is now checked before
  `FutureOr` is unwrapped. A bare `FutureOr<int>` still gets
  no `null` mutant, and the extension-type behaviour above is
  unchanged.

Further soundness fixes from the confirmation review of the
whitelist:

- Fixed: **the `??` whitelist now requires inference-free
  operands**. A generic invocation whose type arguments were
  inferred could still receive them from the `??` context:
  with `List<num>? xs` and `List<T> one<T>(T x)`, the fallback
  in `(xs ?? one(1))` infers `T = num` from the left operand
  while the standalone replacement infers `T = int` from its
  argument, so schemata could still report a false kill for
  the keep-right mutant. An invocation operand now stays
  eligible only when its type arguments are spelled in the
  source or it has none to infer. A generic function or
  method tear-off operand is likewise type-changing, because
  generic function instantiation is context-driven. The
  judging-semantics cache version is bumped to 3, so verdicts
  recorded under the previous routing are discarded on load.

Further soundness fixes from the latest confirmation review:

- Fixed: **`??` swaps now require a side-effect-free
  discarded operand**. A swap whose discarded operand may
  change observable state is judged by the classic path in
  every mode: the kept operand can pass the type whitelist
  while the discarded operand changes the very state it
  reads — `++counter ?? counter`, or
  `(probe(xs = <int>[1]) ?? xs)`, whose discarded call
  reassigns `xs` itself — and schemata and weak probing
  evaluate the original expression too, so the state change
  the classic replacement drops still happens there and the
  kept operand is read in the polluted state. An assignment,
  an increment or decrement, or an invocation the purity
  analysis cannot prove pure counts as state-changing.
- Fixed: **the inference check no longer recurses into the
  callee**. `make(1)()` with `int Function() make<T>(T value)`
  was flagged type-changing because the inner call infers
  `T = int`; only the operand's root invocation can receive
  the `??` context, and a callee-producing subexpression is
  inferred from its own structure, identically in place and
  standalone. A non-generic outer call through a generic
  callee stays eligible; a root-level generic invocation
  with inferred type arguments is still flagged. The
  judging-semantics cache version is bumped to 4, so verdicts
  recorded under the previous routing are discarded on load.

## 0.8.0 (2026-12-02)

Mutator expansion: removal and return-value mutators,
null-aware / await mutators, and analyzer-proven equivalence
skips.

- Added: **removal mutators**. `StatementRemoval` deletes an
  expression statement whose expression is an invocation
  (block-level statements only; declarations, returns and
  assignments are never removed). `CallRemoval` deletes one
  invocation section of a cascade, span including the leading
  `..`. Both are statement-level sites: the classic path judges
  them in every mode (schemata and coverage log the exclusion).
  Survivors of either are additionally listed in a new
  "Possibly unnecessary code" section of the text summary.
- Added: **`ReturnValue`** (resolved generation only). Replaces
  a `return <expr>;` expression with a constant the declared
  return type admits: `null` (nullable types only), `0`, `''`,
  `true`, `false`, `[]` or `{}`, one mutant per (site,
  constant); async return types are unwrapped, boolean-literal
  returns and closure/constructor returns are skipped.
- Added: **null-aware / await mutators**. `NullAwareAccess`
  (`a?.b` -> `a.b`, `a?.b()` -> `a.b()`, `a?[i]` -> `a[i]`),
  `NullCoalesce` (`a ?? b` -> `a` and -> `b`), `AwaitRemoval`
  (`await e` -> `e`), `NullAssertionRemoval` (`e!` -> `e`).
  The token-level mutators also fire under syntactic fallback.
- Added: **analyzer-proven equivalence skips**. When resolved
  types prove a null-aware mutant equivalent — `?.`/`?[]` with
  a non-nullable receiver, `a ?? b` -> `a` with a non-nullable
  left operand, `e!` -> `e` with a non-nullable operand — it is
  classified `Ignored` at generation time with an `equivalent:`
  status reason: never executed, never cached, excluded from
  the score, and emitted as an `ignored` record (flagged
  `equivalent: true`) by the agent reporter. Deliberately not
  skipped: `a ?? b` -> `b` with a non-nullable left operand
  (the original still evaluates to `a`, so keeping only `b` is
  a real, killable change). No skips happen without resolved
  types.
- Changed: the text summary splits the old single `ignored:`
  line into an accepted count (shown when an accept ledger
  applies) and an `equivalent:` count (shown when proofs
  applied).
- Example ground truth (classic): 68 mutants — 64 killed /
  3 survived / 1 CompileError, score 95.5%. The 31 pre-0.8.0
  mutants keep their exact verdicts (27/3/1); the growth is
  `ReturnValue`'s 37 additions, all killed. Schemata and
  coverage differentials vs classic: 0 mismatches on all 68.

## 0.7.0 (2026-12-02)

Workflow features modelled on mizchi/mutator: an accept list
for equivalent mutants, an HTML reporter, and resumable runs.

- Added: **accept list**. `dart_mutator accept <target>
  <mutant-id> --reason "<text>"` records a mutant in
  `<target>/dart_mutator.accepted.json` (a JSON list of
  `{"id", "reason"}` entries, committed by the user; the id is
  validated against the mutants the target generates, and
  re-accepting updates the reason). Accepted mutants still
  execute or reuse their verdict, but are reported with the
  new status `Ignored` carrying their reason, and are excluded
  from the score denominator and from `--threshold-break`
  gating (a run whose survivors are all accepted exits 0).
  The ledger is a report-time overlay — the verdict cache
  always stores the real verdict, so editing the ledger never
  invalidates cached results. On whole-target runs, entries
  whose mutant is no longer generated are listed as stale
  (warning only; `--since` runs skip stale reporting). The
  text summary counts ignored mutants separately and marks
  accepted survivors in the survivor list; the agent reporter
  emits `ignored` records with status and reason and counts
  them in its summary record. A malformed ledger is an error
  (exit 2).
- Added: **HTML reporter** (`--reporter html`). Writes a
  single-file HTML report next to the JSON report (default
  `<target>/reports/mutation/mutation.html`) with the run's
  schema v2 JSON inlined and rendered by the
  mutation-testing-elements web component, loaded from a
  pinned CDN URL (unpkg, `mutation-testing-elements@3.9.0`);
  viewing needs network access. Inlined JSON escapes `<` so a
  `</script>` sequence in a mutated source cannot break the
  page.
- Added: **incremental verdict checkpointing**. The verdict
  cache is now saved during the run as verdicts are recorded
  (at most once per ~2 s, plus the existing final save), with
  atomic writes (temp file + rename) serialised through a
  save queue. A run killed mid-flight leaves a valid cache
  with every verdict recorded up to the last checkpoint, and
  the next run reuses them; previously an interrupted run
  lost everything it had computed.


## 0.6.0 (2026-11-21)

Aggregated test execution ("test optimization") for the classic
path, after Very Good CLI's `very_good test`.

- Added: classic invocations — mutant runs, the baseline, and
  schemata survivor re-verification — aggregate the selected
  test files into one generated suite,
  `test/dart_mutator_aggregated_test.dart`, so the test runner
  compiles them once per run instead of once per file. Each
  file's `main` runs inside a `group` named after the file,
  keeping its top-level `setUpAll`/`tearDownAll` scoped to its
  own tests. On by default; `--no-test-optimization` disables
  it. The entrypoint is regenerated when the selected set
  changes, deleted when the run ends, and tracked by the
  session guard as an ephemeral file, so a killed run's copy
  is removed (with a warning) by the next run; a user file at
  the reserved path disables optimization instead of ever
  being overwritten.
- Opt-outs: files whose semantics aggregation would change
  run as separate suites in the same invocation — files using
  `@TestOn` / `@Timeout` / `@OnPlatform` / `@Skip`, `part of`
  files, and files whose `main` is missing or not callable
  with zero arguments. When fewer than two files aggregate,
  the invocation is exactly the old file list.
- Not aggregated: `--kill-matrix` runs (disabled for the whole
  run; per-file killedBy attribution), `--coverage`
  collection/judging, and the weak dry run.
- Verified by differentials (optimization on vs off): the
  bundled `example/` (27/3/1), `example_flutter/` (7/3/0) and
  a purpose-built fixture with per-file `setUpAll` over shared
  state, duplicate test names, a relative-import helper and a
  `@TestOn` opt-out — verdicts, file-granularity killedBy and
  reports identical modulo durations in all three. Measured
  per-mutant savings scale with the selected files per mutant:
  1,557 → 1,344 ms (four-file selections), 4,887 → 4,330 ms
  (example_flutter); ~zero for single-file selections.

## 0.5.0 (2026-11-21)

Parallel fast paths.

- Added: `--jobs <n>` runs up to `n` subprocesses concurrently
  in the two phases that never rewrite sources — schemata
  driver evaluation and per-test-case coverage collection.
  Classic in-place runs (including schemata survivor
  re-verification and case-level judging), kill-matrix runs
  and the weak dry run stay serial. Invalid values
  (non-integer, < 1) are a usage error (exit 2); watch mode
  ignores `--jobs`.
- Determinism: both phases gather outcomes into per-item
  slots and the runner assembles, records and caches them
  sequentially in mutant order (cache writes stay
  single-writer), so verdicts, reports and cache contents are
  identical for any `--jobs` value — pinned by differential
  tests (jobs=1 vs jobs=2 on a fixture; jobs=1 vs jobs=4 on
  the bundled example, 27/3/1 in both modes).

## 0.4.1 (2026-11-21)

Analyzer and SDK floor upgrade.

- Changed: minimum Dart SDK raised from 3.5 to **3.11**
  (`sdk: ^3.11.0`), and the analyzer dependency from `^7.7.1`
  to **`^13.3.0`** (the newest analyzer line that runs on Dart
  3.11; 14.x requires Dart 3.13). The dev-only `lints`
  constraint is restored to the current `^6.1.0`.
- Fixed: code using Dart 3.10 **dot shorthands** is now
  analysed through the resolved path — typed mutators and the
  pre-run compile check apply, including on Flutter targets
  (whose SDK sources previously failed to resolve and silently
  degraded the whole target to syntactic generation).
- Fixed: generating mutants for a file containing an
  extension method no longer throws (analyzer 7.7.1's
  enclosing-scope cast did not cover `ExtensionDeclaration`).
- Mutant ids are unchanged: the generator normalizes the two
  analyzer-13 AST restructurings that would otherwise have
  renamed id segments (the `NamedExpression` split and the
  `DefaultFormalParameter` split). Verified byte-identical
  against an analyzer 7.7.1 baseline on the bundled example
  (31/31 ids and verdicts) and on syntactic probes.
- Note: pre-check `statusReason` strings now use the
  analyzer's lower-case diagnostic code form
  (`return_of_invalid_type_from_function: ...`).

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
