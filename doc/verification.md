# Verification records

[Back to README](../README.md)

Measured results that are records of whole runs (tool test counts, example totals, regression checks), the Flutter verification status, the demo package, and the repository layout. Topic-specific measurements live in the matching topic file: [mutators.md](mutators.md), [execution.md](execution.md), [schemata-and-weak.md](schemata-and-weak.md), [coverage.md](coverage.md), [reporting.md](reporting.md), [plugins.md](plugins.md).

Timings are from a shared, throttled VM where one `dart test` invocation costs a few seconds; treat them as relative, not absolute.

## Flutter

When the target's `pubspec.yaml` depends on `flutter:` from the SDK, the test command becomes `flutter test <selected files>` instead of `dart test <selected files>` (baseline included); mutant generation is unchanged. For Flutter targets the resolved-unit path needs the Flutter SDK's Dart — when it cannot resolve, the syntactic fallback applies.

**Verification status (v0.4.0, 2026-11-21): verified against a real Flutter SDK** — Flutter 3.50.1 stable / Dart 3.14.0 — on the bundled `example_flutter/` target (pure logic class `Cart` + a widget, plain and widget tests). A full run judges 5 mutants: **4 killed / 1 survived / 0 CompileError, score 80.0%**; the survivor is the deliberate `subtotal >= 5000` -> `>` boundary gap, and manual checks agree with the tool both ways (hand-applying `>=` -> `>` leaves all tests green; hand-applying the fold `+` -> `-` fails 2 tests, matching the tool's Killed verdict).

What the real-SDK trial found (v0.4.0, 2026-11-21, analyzer 7.7.1):

- analyzer 7.7.1 cannot resolve current Flutter SDK sources (its summary2 throws on Dart 3.10 dot shorthands in the SDK). Before v0.4.0 this crashed the whole run during generation; v0.4.0 made resolution failure degrade the target to syntactic generation with a one-time warning — typed mutators and the pre-run compile check were disabled for such targets.
- `--schemata`, `--weak` and `--coverage` are VM-only: on a Flutter target each logs that fact and the run proceeds on the classic path, producing identical verdicts (4/1/0 in all three runs).

**v0.4.1 re-check (2026-11-21, analyzer 13.3.0): resolution now succeeds.** The same `example_flutter/` target, cache cleared, produces **10 mutants: 7 killed / 3 survived / 0 CompileError, score 70.0%** — with no fallback warning. The 5 mutants v0.4.0 saw under syntactic generation keep their exact verdicts (4 killed / the deliberate `>=` survivor); the 5 additional mutants are typed `MethodExpression` mutants that only exist now that resolution works (`isNotEmpty -> isEmpty` killed, `isEmpty -> isNotEmpty` killed, `isBefore -> isAfter` killed, `round -> floor` and `round -> ceil` survived — the fixture's totals are whole numbers, so floor/ceil agree with round). The pre-run compile check is active on Flutter targets too (10 mutants checked, avg 30.4 ms/mutant). `--schemata` still logs its VM-only note and proceeds classically (all 10 verdicts reused, identical totals).

Historical record (v0.2.0, fake executable, before a real SDK was available): unit tests (detection + command construction) and an end-to-end run against a fake `flutter` executable on PATH that logged its arguments and delegated to `dart test` on a dependency-stripped copy. That run invoked `flutter test` 31 times — 1 baseline with all 3 selected files, then one invocation per executed mutant with exactly its selected test file (15 stats + 11 pricing + 4 tax; the pre-checked CompileError mutant cost no invocation) — and produced the same verdicts as the Dart run (27/3/1).

## Verification records

### v0.1.0 (2026-11-20, Dart SDK 3.13.3, the development machine)

Tool itself:

- `dart test` — **21 tests, all passed** (12 earlier + 9 new)
- `dart analyze` — **No issues found**

Demo on `example/` (15 mutants: 11 in `lib/pricing.dart`, 4 in `lib/tax.dart`):

| run | total | killed | survived | compileError | reused | executed | wall |
|---|---|---|---|---|---|---|---|
| 1st run (cold cache) | 15 | 13 | 2 | 0 | 0 | 15 | ~32 s |
| 2nd run (immediate) | 15 | 13 | 2 | 0 | **15** | **0** | ~11 s (tool start-up only; no test runs, no baseline) |

Survivors, as designed: `lib/pricing.dart:27 RelationalBoundary >= -> >` and `lib/pricing.dart:40 LogicalOperator || -> &&`. Exit code 1. Score 86.7%. The report's `coveredBy` / `killedBy` list `test/pricing_test.dart` for pricing mutants and `test/tax_test.dart` for tax mutants. (The cold run took ~32 s for 15 mutants, vs ~60 s for 11 mutants before test selection: each mutant now runs one test file instead of the whole suite.)

### v0.2.0 — resolved analysis, pre-check, select-tests and kill matrix (2026-11-20)

Tool itself:

- `dart test` — **36 tests, all passed** (21 earlier + 15 new: flutter detection/command, error-signature diff, select-tests ranking, matrix summary, cache completeness, typed generation and the pre-check against the example)
- `dart analyze` — **No issues found**

Demo on `example/` (31 mutants: 11 pricing, 4 tax, 16 stats — of which 13 are `MethodExpression` typed mutants):

| run | total | killed | survived | compileError | reused | executed | prechecked | wall |
|---|---|---|---|---|---|---|---|---|
| 1st run (cold cache) | 31 | 27 | 3 | 1 | 0 | 30 | 1 | ~56 s |
| 2nd run (immediate) | 31 | 27 | 3 | 1 | **31** | **0** | 1 | ~16 s (no test runs, no baseline) |

Survivors: the two deliberate pricing gaps (unchanged from v0.1.0) plus the deliberate typed survivor `lib/stats.dart:24 MethodExpression x.abs() -> x`. Score 90.0%, exit code 1.

v0.1.0 regression checks (all re-run for v0.2.0):

- Pricing/tax verdicts unchanged (same killed/survived counts and the same two survivors); second run reuses all 31.
- Baseline: a temporary copy with a broken expectation aborts with **exit code 4**, writes no report, and leaves all lib files byte-identical (md5 verified).
- Threshold: score is now 90.0%, so `--threshold-break 90` passes and `--threshold-break 95` fails the gate (stderr `QUALITY GATE FAILED`), as expected.
- Agent reporter: 3 survivor JSONL records (the new one has `fix: member-swap`) plus the summary record.
- Cache granularity: appending a comment to `test/tax_test.dart` in a temporary copy re-executes only the 4 tax mutants (**reused 27 / executed 4**).

### v0.2.0 — mutation schemata and weak mutation (2026-11-20)

Tool itself:

- `dart test` — **54 tests, all passed** (36 earlier + 18 new: mutant metadata for schemata/weak, const-context flagging, probe eligibility, instrumentation shape incl. nesting and same-node chaining, probe output parsing, weak verdict table, driver generation)
- `dart analyze` — **No issues found**

Classic regression (earlier behaviour, re-measured): example verdicts unchanged (**27 killed / 3 survived / 1 CompileError**, score 90.0%, exit 1, wall ~55 s cold); second run **reused 31 / executed 0**; `--since HEAD` on a clean tree considers 0 mutants; `select-tests`, `--reporter agent` and `--kill-matrix --force` (27/3/1) all still work; a broken-expectation fixture still aborts with **exit code 4** at the baseline.

### v0.3.0 — per-test-case coverage (2026-11-20)

Tool itself:

- `dart test` — **81 tests, all passed** (54 earlier + 27 new: case enumeration incl. fallback triggers, anchored `--name` patterns, FileCoverage validity, covering plans, cache case fields and covering-set reuse rules, the probe `Object?` fix)
- `dart analyze` — **No issues found**

Classic regression (no `--coverage`): example verdicts unchanged (**27 killed / 3 survived / 1 CompileError**, score 90.0%); second run **reused 31 / executed 0**.

### v0.3.x era — plugins (2026-11-21)

Tool itself:

- `dart test` — **95 tests, all passed** (81 earlier + 14 new: proposal -> Mutant conversion incl. mutator-name namespacing and astPath/functionHash equality with the built-in on the same node, validation skip counts, the reporter-plugin runner incl. env vars, ordering and the timeout path)
- `dart analyze` — **No issues found** (root package and `example_plugin/`; the example plugin's own 4 tests pass)

Classic regression (temporary copy of `example/`): verdicts unchanged (**27 killed / 3 survived / 1 CompileError**, score 90.0%, exit 1); second run **reused 31 / executed 0**; a broken-expectation copy still aborts at the baseline with **exit code 4**.

### v0.4.0 (2026-11-21, release hardening)

Tool itself:

- `dart test` — **104 tests, all passed** (95 earlier + 9 new: session guard claim/recovery, residue restore, concurrent-run refusal, analyzer-degradation on unresolvable code)
- `dart analyze` — **No issues found**

Kill-residue protection (scripted e2e on a temporary copy of `example/`): a run was started, the lib file observed in its mutated state, and the launcher killed with `kill -9`. The file stayed mutated with `.dart_mutator/active-session.json` present; the next run restored `lib/pricing.dart` from the backup with a warning before doing anything else, and the final md5 matched the original byte-for-byte. A second run started while the first was live was refused with **exit code 3**.

Real-codebase trials:

- **pub_semver** (full run, cold cache): **313 mutants — 225 killed / 38 survived / 50 CompileError, score 85.6%**. 271 mutants were executed by tests; the pre-check classified 42 as CompileError without a test run (avg 55.8 ms/mutant vs an avg test-run cost of 10,150 ms on that suite, so ≈46 min of the run was test execution). No crashes; the target tree was clean afterwards (only `.dart_mutator/` and `reports/` added).
- **build_runner_accelerator** (scoped `--since` run): generation and import-graph selection worked on the real codebase (16 mutants across 3 lib files, 11 selected test files), but the baseline correctly aborted the run — that package's own test suite does not pass in the development machine (environment-dependent tests), so no verdicts were produced. Recorded as a scoped trial: the refusal path, not judging, is what it verifies.

Flutter (real SDK): see the Flutter section above — Flutter 3.50.1 / Dart 3.14.0, `example_flutter/` 4 killed / 1 survived, fast paths degrade to classic with identical verdicts, manual mutant checks agree, and the analyzer-resolution degradation found by the trial is fixed (syntactic fallback instead of a crash).

SDK floor: on **Dart 3.5.4** the package resolves (`dart pub get`), analyzes clean and passes its full test suite (103 tests at the time of that run), matching the declared `sdk: ^3.5.0`. (The dev-only `lints` constraint was loosened to `^5.0.0`: the 5.1.x line requires Dart 3.6 and blocked resolution on 3.5.4.)

Release hygiene: MIT LICENSE added, CHANGELOG.md through 0.4.0, pubspec at 0.4.0 with repository / issue tracker (`publish_to: none` kept), CI workflow under `.github/workflows/` (every step's commands re-run locally and passing). The "prototype" framing was removed from the README, the pubspec description and the docs. A publish dry-run (on a copy with `publish_to` removed) validates with a single potential issue — the plural `docs/` directory — fixed by renaming it to `doc/`; the re-run validates clean.

### v0.4.1 (2026-11-21, Dart SDK floor 3.11, analyzer 13.3.0)

Version pairing (evidence): the newest analyzer overall, 14.7.0, requires Dart `^3.13.0` — above the intended floor. **analyzer 13.3.0** is the newest stable that runs on the new floor: its pubspec declares `sdk: ^3.11.0`, it resolves under the local Dart 3.13.3, and its `_fe_analyzer_shared` 103.0.0 marks the `dot-shorthands` experiment `isEnabledByDefault` with `experimentEnabledVersion` 3.10 — i.e. Dart 3.10 syntax is fully supported by the resolved path. The floor is therefore `sdk: ^3.11.0` with `analyzer: ^13.3.0`; `lints` is restored to the current `^6.1.0`.

Migration breakage (7.7.1 -> 13.3.0), all in `generator.dart` / `resolver.dart` / the example plugin:

- `AnalysisError` -> `Diagnostic` (`result.errors` -> `result.diagnostics`, `errorCode.uniqueName` -> `diagnosticCode.lowerCaseUniqueName`). One observable consequence: pre-check `statusReason` strings now carry the lower-case code form (`return_of_invalid_type_from_function: ...` instead of `CompileTimeErrorCode.RETURN_OF_...`); one resolved-analysis test expectation was updated accordingly.
- `DefaultFormalParameter` was removed; const-context detection now keys on `FormalParameterDefaultClause`.
- `NamedCompilationUnitMember` was removed; class/enum names come from `namePart.typeName`, mixin/extension names from their `name` token. This also fixes a latent 7.7.1 crash: `ExtensionDeclaration` was not a `NamedCompilationUnitMember`, so generating mutants for a file with an extension method threw a cast exception; extensions now generate normally.

Mutant-id stability (the core promise — ids embed AST class names and child indexes, so an analyzer upgrade could silently invalidate every cached verdict):

- `example/` full run, cold cache: **all 31 mutant ids and verdicts byte-identical** to an analyzer 7.7.1 baseline run (27 killed / 3 survived / 1 CompileError, same survivors).
- Two syntactic probes diffed against 7.7.1 generation: named arguments, named record fields, parameter default values, getters/setters, mixins, enums with methods, string interpolation, cascades, index expressions, switch expressions, list literals, `await`, local functions — **all ids identical**. Two analyzer-13 restructurings are normalized in `_astPath` to achieve this: the `NamedExpression` split (`NamedArgument` / `RecordLiteralNamedField`, whose wrapped value's child index also shifted 1 -> 0 when the name became a token), and the `DefaultFormalParameter` split (collapsed back from `RegularFormalParameter` + `FormalParameterDefaultClause`, with the default value's index biased back to its old slot).

Dot shorthands: a new regression test (analyzer_id_stability_test.dart) uses the exact shape that crashed 7.7.1's summary2 — a dot shorthand in a default parameter value — in the same file as a typed mutator target. Under 13.3.0 the file resolves (`resolutionBroken` stays false), the typed `startsWith -> endsWith` mutant fires (impossible on the syntactic fallback) and is Killed end-to-end. The v0.4.0 graceful-degradation path remains as a safety net for syntax newer than the pinned analyzer and its no-crash test still passes.

Tool itself:

- `dart test` — **109 tests, all passed** (104 earlier + 5 new: 4 id-stability, 1 dot-shorthand resolved path)
- `dart analyze` — **No issues found** (root and `example_plugin/`, whose tests also pass: 4/4)

Flutter: see the Flutter section above — resolution now succeeds on the real SDK target; typed mutators and the pre-check are active there.

### v0.5.0 (2026-11-21, Dart SDK 3.13.3, the development machine)

`--jobs <n>` parallelism for the two phases that never rewrite sources: schemata driver evaluation (up to `n` mutants, each a queue of driver runs over its selected test files; driver builds memoised per test file) and per-case coverage collection (up to `n` concurrent `dart test --name` probe runs). Classic in-place runs — including schemata survivor re-verification and case-level judging — kill-matrix runs and the weak dry run stay serial. Invalid `--jobs` values (non-integer, < 1) are a usage error (exit 2); watch mode ignores `--jobs` (it runs the classic path).

Determinism (the acceptance property: both parallel phases gather outcomes into per-item slots and the runner assembles, records and caches them sequentially in mutant order, so cache writes stay single-writer):

- New differential tests (parallel_jobs_test.dart) on a fixture package: schemata jobs=1 vs jobs=2 — identical verdict sets, schemata counters (killed-by-driver, driver runs, re-verified) and report JSON modulo per-mutant durations; coverage jobs=1 vs jobs=2 — identical collection results (the cached per-case reached sets), verdicts, case-level killedBy/coveredBy, collection run counts and report JSON modulo durations. Pool unit tests pin result ordering (task order, never completion order), the concurrency bound, and strict sequentiality at limit 1.
- On `example/` (fresh copies, cold cache): schemata jobs=1 and jobs=4 both **27 killed / 3 survived / 1 CompileError**, reports identical modulo durations; coverage jobs=1 and jobs=4 likewise (49 collection runs, 23 judging case runs in both).

Measured walls on the development machine (~1.5 shared CPUs; every case/driver run is CPU-bound source compilation, so there are no spare cores for parallelism to exploit here — the parallel phases are the parts that scale with real cores elsewhere):

| run | jobs=1 | jobs=4 |
|---|---|---|
| example `--schemata` wall | 41.0 s | 40.4 s |
| example `--coverage` wall | 121.9 s | 122.0 s |
| coverage collection only (pricing pair, 16 cases, direct `collectCaseCoverage`) | 19.7 s | 22.7 s |

That the jobs=4 runs really overlapped is visible in the schemata counters: the 30 driver runs' summed durations grow from 2,939 ms (jobs=1) to 12,696 ms (jobs=4) — the same work, stretched by CPU contention.

Tool itself:

- `dart test` — **119 tests, all passed** (109 earlier + 10 new: 6 pool, 2 CLI validation, 2 E2E differentials)
- `dart analyze` — **No issues found**

### v0.6.0 (2026-11-21, Dart SDK 3.13.3, Flutter 3.50.1, the development machine)

Aggregated test execution ("test optimization", after Very Good CLI's `very_good test`) for the classic path: baseline, classic mutant runs and schemata survivor re-verification aggregate the selected test files into one generated suite, `test/dart_mutator_aggregated_test.dart`, each file's `main` called inside a `group` named after the file. Opt-outs (`@TestOn` / `@Timeout` / `@OnPlatform` / `@Skip` anywhere in the file, `part of` files, missing or non-zero-argument `main`) run as separate suites in the same invocation. `--kill-matrix` disables aggregation for the whole run; `--coverage` and the weak dry run are untouched. `--no-test-optimization` restores the old file lists.

Placement findings (scratch probes, before implementation):

- `dart test <entrypoint>`: works with the entrypoint under `test/` ending in `_test.dart`; explicit paths outside `test/` and without the suffix also worked, but the conservative placement was chosen anyway.
- `flutter test <entrypoint> <extra suite>`: the same placement works, including a widget-test suite passed alongside (6/6 passed in the probe).
- Group scoping is load-bearing: the probe fixture (two suites whose top-level `setUpAll` writes different values to a shared global) passes grouped and fails ungrouped (`a sees its setting` [E]) — the later file's `setUpAll` otherwise wins for both.

Differentials (optimization on vs off, fresh copies, cold cache; verdicts, file-granularity killedBy, scores and the JSON report modulo per-mutant durations):

- Purpose-built fixture (test_optimization_test.dart, in the test suite): alpha/beta suites with per-file `setUpAll` over shared state, duplicate test names across files, a relative-import helper, and a `@TestOn` opt-out suite — **identical** results in both modes (3 killed / 1 survived / 1 CompileError), no entrypoint left behind, lib file byte-identical; a deliberately broken baseline aborts with exit 4 in both modes.
- `example/`: **27 killed / 3 survived / 1 CompileError** in both modes, reports identical modulo durations.
- `example_flutter/`: **7 killed / 3 survived / 0 CompileError** in both modes, reports identical modulo durations, no entrypoint left behind.

Measured (cold cache; per-mutant figures are the mean of the report's per-mutant durations over executed mutants):

| run | optimization off | optimization on |
|---|---|---|
| `example/` wall | 67.0 s | 64.2 s |
| `example/` per-mutant | 1,192 ms | 1,235 ms |
| fixture (4-file selections) wall | 32.8 s | 32.4 s |
| fixture (4-file selections) per-mutant | 1,557 ms | 1,344 ms |
| `example_flutter/` wall | 99.4 s | 94.5 s |
| `example_flutter/` per-mutant | 4,887 ms | 4,330 ms |

Read honestly: the saving is the per-suite compile/startup overhead beyond the first suite — the runners already execute one multi-file invocation in a single process, so what aggregation removes is the repeated per-suite frontend work, not a whole process per file. It therefore grows with the selected files per mutant and with per-suite cost (Flutter > Dart), and is ~zero on `example/`, where every lib file has exactly one test file (only its three-file baseline aggregates — the wall-time delta above). The fixture's wall time barely moves because a 4-executed-mutant run is dominated by fixed costs (tool startup, resolution, baseline).

Kill-residue and watch:

- A fabricated dead session (marker pid 999999 listing the entrypoint under `ephemeral`) is recovered by the next invocation: the entrypoint is removed with a warning before anything reads the target. A user file at the reserved path disables optimization for the run and is never touched (unit-tested).
- Scripted watch session on the fixture (initial run, one verdict-neutral edit, SIGINT): the edit produced exactly one effective rerun (4 reused / 1 executed), the watcher stopped cleanly, no entrypoint remained, and the lib file kept the edited content. One extra all-reused rerun was also observed — and reproduced identically with `--no-test-optimization`, i.e. a pre-existing timing-dependent watch race (two directory listeners, one debounce each), not a v0.6.0 regression.

Tool itself:

- `dart test` — **141 tests, all passed** (119 earlier + 22 new: entrypoint generation, opt-out detection, aggregator behaviour, CLI flag, E2E differential, baseline failure in both modes)
- `example_plugin` — `dart test` **4 tests, all passed**
- `dart analyze` — **No issues found**

### v0.7.0 (2026-12-02, Dart SDK 3.13.3, the development machine)

Workflow features modelled on mizchi/mutator: accept list, HTML reporter, incremental verdict checkpointing.

- Accept list: ledger unit tests (roundtrip with id-sorted atomic writes, upsert updates instead of duplicating, malformed ledgers rejected) and a fixture differential — accepting the fixture's boundary survivor flips it to `Ignored` with `verdictStatus: Survived`, drops it from the score (score recomputed as killed / (killed + survived - 1)), leaves the cached verdict itself untouched, and produces the agent `ignored` record and the JSON report's `status: Ignored` + reason. A bogus ledger entry is reported stale on a whole-target run and never on a `--since` run. CLI level: missing `--reason` exits 2, an unknown id exits 1 and writes nothing, re-accepting updates the reason, and a fixture run exits 1 with a live survivor but 0 once every survivor is accepted.
- Score math on the bundled `example/` (fresh copy, cold cache): no ledger — exactly 27 killed / 3 survived / 1 CompileError, score 90.0%. After `accept`ing the `pricing.dart` `>=` survivor through the real CLI and adding a bogus entry by hand: 27 / 2 / 1 with `ignored: 1`, score **93.1%** (= 27 / (27 + 2)), the accepted survivor listed with its `[accepted: ...]` marker, and the bogus entry listed under stale entries.
- HTML reporter: the generated page pins `mutation-testing-elements@3.9.0` (unpkg), inlines the report JSON in an `application/json` block, and the payload extracted back out deep-equals the JSON reporter's document (unit and end-to-end). A source containing a literal `</script>` round-trips exactly and cannot break the page (exactly the three structural `</script>` closings remain). An accepted mutant appears in the HTML payload as `Ignored` with its reason.
- Checkpointing: unit tests cover checkpointed verdicts surviving without a final save, the ~2 s throttle, and atomic saves (valid JSON, no temp file left). End-to-end on a fresh `example/` copy: a classic run killed with `kill -9` ~18 s in (baseline + first verdicts done) left a valid `cache.json` holding the 3 verdicts recorded so far; killed again near completion, the next run recovered the session residue, reused **31/31** verdicts, reproduced 27/3/1 at 90.0%, and left the lib tree byte-identical to the pristine example.
- Regression: full tool suite 158/158 (141 earlier + 17 new), `dart analyze` clean, `example_plugin` 4/4. The schemata, coverage, parallel-jobs and test-optimization differentials are unaffected: with no ledger present the only report changes are additive (the agent summary's `ignored` count).

### 2026-12-02 (v0.8.0, Dart SDK 3.13.3, the development machine)

Mutator expansion: removal mutators (`StatementRemoval`, `CallRemoval`), `ReturnValue`, the null-aware / await mutators (`NullAwareAccess`, `NullCoalesce`, `AwaitRemoval`, `NullAssertionRemoval`), and analyzer-proven equivalence skips.

- Generation, verified on a resolved probe package and in unit tests: `StatementRemoval` removes invocation statements in blocks only (never declarations, assignments, returns, or unbraced `if`/`while` bodies); `CallRemoval` removes cascade invocation sections with the leading `..` in the span (assignment sections excluded); `ReturnValue` proposes exactly the constants the declared return type admits (async unwrapped, `dynamic` -> `null` only, a type parameter -> at most `null`, boolean-literal returns skipped, closure and constructor returns skipped — including the getter case, whose body attaches to the declaration with no `FunctionExpression` in between; that case was caught by a failing test during development and fixed).
- Equivalence proofs: on the probe package, `?.` over a non-nullable receiver, `??` keep-left over a non-nullable left operand, and `!` over a non-nullable operand are marked `equivalent:`; every nullable counter-case is unmarked, and the `??` keep-right mutant over a non-nullable left operand is deliberately unmarked (the original evaluates to the left operand, so keeping only the right one is killable — pinned by a runner-level test where it executes and dies). At runner level the proven mutants are `Ignored` with origin `equivalent`, cost no run, appear in no cache entry, leave the score, and surface as agent `ignored` records flagged `equivalent: true`. Syntactic generation marks nothing.
- Example ground truth (classic, cold cache): **68 mutants — 64 killed / 3 survived / 1 CompileError, score 95.5%**. The 31 pre-v0.8.0 mutants keep their exact verdicts (27/3/1, same three designed survivors); all 37 additions are `ReturnValue` mutants and all are killed (the example has no invocation statements, cascades, or null-aware syntax, so the other new kinds add none there). Per-file: pricing 11 -> 22, tax 4 -> 10, stats 16 -> 36.
- Differentials on `example/`, fresh copies per mode: schemata 64/3/1 and coverage 64/3/1, per-mutant comparison against classic **0 mismatches on all 68**. The removal E2E fixture (a counter-observed call, a decorative `print`) agrees across classic/schemata/coverage too, and its surviving `print` removal lands in the text report's "Possibly unnecessary code" data (`RunSummary.removalSurvivors`) while the killed removal does not.
- Flutter (`example_flutter/`, Flutter 3.50.1 / Dart 3.14.0): measured on a copy outside the repo tree — inside the tree the root package's analysis context claims the folder and resolution degrades to syntactic, which reproduces on the pre-change tree as well (an environment quirk, not a regression; inside-tree runs still complete classically). Resolved ground truth: **12 mutants — 9 killed / 3 survived / 0 CompileError, score 75.0%**. The 10 pre-v0.8.0 mutants keep their exact verdicts (7 killed; the `>=`, `round -> floor` and `round -> ceil` survivors); the 2 additions are `StatementRemoval` mutants in the widget file (`setState` call and the `cart.add` call inside it), both killed by the widget test.
- pub_semver spot check (fresh copy of pub_semver 2.2.1, classic, cold cache; the run was paused and resumed once via the checkpointed verdict cache): **429 mutants — 307 killed / 48 survived / 74 CompileError, score 86.5%**, vs the earlier trial's 313 mutants at 225/38/50, 85.6%. The growth is the new kinds: `ReturnValue` 66 (64 killed / 2 survived), `StatementRemoval` 16 (12/4), `CallRemoval` 5 (1/4), `NullCoalesce` 4 (3 killed / 1 CompileError), `NullAssertionRemoval` 21 (all CompileError via the pre-check — pub_semver's `!` operands are genuinely nullable values used where a non-nullable is required, so deleting the assertion never compiles; the expected outcome). No equivalence skips occurred (no provably non-nullable null-aware sites in that codebase) and no `?.`/`await` sites exist there. Old-kind mutants total 317 vs 313 in the earlier trial (+4; no mechanism in this change set adds old-kind mutants — the earlier trial's exact pub_semver version is not recorded, so this reads as point-release source drift). No crashes, no pathological explosion (+37% total). The "Possibly unnecessary code" section lists 8 removal survivors, all `StringBuffer` writes in `version_range.dart` string-building paths the tests do not assert. The target tree was verified byte-identical to the pristine package afterwards (also after a mid-run SIGTERM — the kill-residue protection restored the file being judged).
- Regression: full tool suite **185/185** (158 pre-existing + 27 new), `dart analyze` clean, `example_plugin` 4/4.

### 2026-12-02 (v0.8.0 review fixes, Dart SDK 3.13.3, the development machine)

Soundness fixes to the mutator expansion, from an external review of the v0.8.0 change set (5 high / 4 medium / 1 low findings, all confirmed and fixed, each with a regression test):

- Equivalence proofs: the non-nullability proof now recurses into extension types' representation types (with type-argument substitution, and through type-parameter bounds), so `extension type E(int? v)` no longer proves `?.` / `??` / `!` mutants equivalent; a non-nullable-representation extension type still proves. `??` keep-left additionally requires the left operand's static type to be identical to the whole expression's (`(1 ?? 2.5)` is `num`, the kept `1` is `int`, and extension dispatch can tell them apart).
- Mode routing: `NullCoalesce` operand replacements whose kept operand's static type is not proven identical to the whole expression's are flagged and judged by the classic path in every mode — schemata's combined conditional and weak probing both observe such a swap through the wrong static type. The flag also covers an integer literal on the right that the `??` itself coerced to double (its static type reads `double` inside the `??` but reverts to `int` standalone — found while building the reviewer's dispatch fixture, where `(1.0 ?? 2).ok` types the `??` as `double`). The weak probe's infection test now also counts a runtime-type difference (`1 == 1.0` is not observational equality). End-to-end on the reviewer's fixtures: schemata no longer false-kills `(1.0 ?? 2).ok` keep-right (Survived, origin `classic`), and weak no longer decides `pick(1, 1.0)`'s keep-right mutant Survived (infected by runtime type, killed by the classic run).
- `CallRemoval`: ids key on the cascade section's own AST path, so repeated identical sections (`..step()..reset()..step()`) get distinct ids; the first section of a null-shorting cascade is never removed (its `?..` guards the remaining sections).
- `ReturnValue`: no `null` mutant for a bare type parameter (`T identity<T>(T x) => x`; `T?` still qualifies); byte-identical edits from two mutators are generated once (`return x ?? 0;`); the already-that-constant check compares literal values (`return "";` gets no `''` mutant, `return 0.0;` no `0` mutant).
- Coverage collection no longer probes equivalence-proven mutants (their replacements were evaluated during collection and their ids written into the coverage cache). The removal mode-differential test now forces fresh verdicts and asserts the removal mutants were actually executed by the schemata / coverage paths.
- Example ground truth (classic, cold cache): **unchanged — 68 mutants, 64 killed / 3 survived / 1 CompileError, score 95.5%** (the example has no extension types, cascades, `??` or bare-type-parameter returns, so no fix touches it).
- pub_semver spot check (fresh copy of pub_semver 2.2.1, classic): **429 mutants — 307 killed / 48 survived / 74 CompileError, score 86.5%**, identical in total and in per-kind breakdown to the v0.8.0 trial (`ReturnValue` 66, `StatementRemoval` 16, `CallRemoval` 5, `NullCoalesce` 4, `NullAssertionRemoval` 21): no verdict or count moved there either. (The run's wrapper was OOM-killed after the report was written; the checkpointed cache held all 429 verdicts and the lib/test trees verified byte-identical to the pristine package.)
- Regression: full tool suite **202/202** (185 pre-existing + 17 new), `dart analyze` clean, `example_plugin` 4/4.

### 2026-12-02 (v0.8.0 re-review fixes, Dart SDK 3.13.3, the development machine)

Second-round soundness fixes, from a re-review of the review fixes above (4 high / 3 medium findings, all confirmed and fixed, each with a regression test):

- The verdict cache now carries a **judging-semantics version**: verdicts recorded under older judging rules were reused after an upgrade because mutant ids do not change when the rules do (an old weak `Survived` for `pick(1, 1.0)` could still be returned by a classic run, and reused as a complete kill set by `--kill-matrix`). Caches written under a different (or no) version load with their verdicts discarded, and the discard is logged; the bump discipline is recorded on the constant and in the mutators guide.
- **Type-changing `??` detection generalised**: a kept operand is flagged when its static type is not identical to the whole expression's, *or* when it is — under any parentheses — a collection or function literal (their types are context-derived: `(xs ?? []).runtimeType` is `List<int>` in place, `List<dynamic>` standalone), *or* when it is a coerced integer literal, now also under parentheses (`(1.0 ?? (2)).ok` routes to the classic path in schemata, asserted end-to-end on the reviewer's dispatch fixture).
- The **weak probe** counts a signed-zero difference as infection: `-0.0 == 0.0` with the same runtime type, but `pick(-0.0, 0.0)` under an `isNegative` assertion is a classic kill that weak mode decided `Survived`; it is now infected and killed by the classic run (end-to-end test). The equal-but-distinct-objects blind spot (identity observed via `identical()`) is documented as a known limitation of weak mode in the mutators guide, not fixed by redesign.
- **`ReturnValue` no-op suppression narrowed**: numeric suppression requires equal values and agreeing kinds, except a double literal under an exactly-`double` return type (`num f() { return 0.0; }` emits its `0` mutant again); empty-collection suppression requires an empty, non-const literal with no explicit type arguments (`return const <int>[];` emits its `[]` mutant again). The genuine no-ops (`return "";` in a String function, `return 0.0;` in a double function, a plain `return [];`) are still suppressed.
- **Generation dedup merges routing metadata**: the kept mutant (the first proposer's, with its id) ORs `typeChangingOperand` and keeps any equivalence proof, so `num f(double? x) { return x ?? 0; }` yields one mutant for the edit and it is flagged type-changing.
- **`ReturnValue` null** follows assignability, not runtime null-admission: `extension type E(int? v)` gets no `return null;` mutant (the literal is not assignable to `E` even though `E` can wrap null); `E?` and `int?` still do. The representation-recursing check stays with the equivalence proofs.
- **Mutant id scopes name the full declaration chain**: extension and extension type declarations and outer functions are included, so two extension types declaring a same-named method with a cascade — and same-named local functions in different outer functions — produce distinct ids. Common shapes (`file::Type::method`, `file::function`) are unchanged.
- Example ground truth (classic, cold cache): **unchanged — 68 mutants, 64 killed / 3 survived / 1 CompileError, score 95.5%**, 0 reused.
- pub_semver spot check (fresh copy of pub_semver 2.2.1, classic, cold cache): **429 mutants — 307 killed / 48 survived / 74 CompileError, score 86.5%**, identical in total and in per-kind breakdown to the previous trial (`ReturnValue` 66, `StatementRemoval` 16, `CallRemoval` 5, `NullCoalesce` 4, `NullAssertionRemoval` 21): no count moved — pub_semver has no `num`-return double literal or const empty-collection return for the narrowed no-op check to restore, and its `??` sites are unchanged in a classic run. The lib/test trees verified byte-identical to the pristine package afterwards.
- Regression: full tool suite **216/216** (202 pre-existing + 14 new), `dart analyze` clean, `example_plugin` 4/4.

### 2026-12-02 (v0.8.0 final review fixes, Dart SDK 3.13.3, the development machine)

Final confirmation fixes, from a confirmation review of the re-review fixes above (6 of 7 findings confirmed resolved; 2 items remained, both fixed, each with a regression test):

- **Type-changing `??` detection is now a whitelist.** The generalised detection still enumerated dangerous operand shapes, and a conditional operand slipped through it: `(1.0 ?? (flag ? 2 : 3))` types the conditional `double` inside the `??` — its branches inherit the other operand's context one level down — so its static type reads identical to the whole expression's, while the standalone replacement is `int`-typed again and schemata combined it with the double branch and reported a false kill. The rule is inverted: a keep-left/keep-right mutant stays eligible for schemata and weak probing only when the kept operand's static type is identical to the whole expression's *and* the operand — under any parentheses — is an intrinsically-typed shape (identifier, member access, invocation, index, `this`, `super`). Everything else is flagged type-changing and judged classically. The equivalence-proof logic is unchanged. Asserted at generation level (conditional operand flagged; identifier / property / invocation operands with identical types stay eligible) and end-to-end on the reviewer's dispatch fixture (`(1.0 ?? (flag ? 2 : 3)).ok` is Survived with origin `classic` under `--schemata`, matching the classic verdict). The judging-semantics cache version is bumped to 2: the routing change alters judging semantics, so verdicts recorded under the enumeration rules are discarded on load. One existing fixture was adjusted: the equivalence coverage test's fixture relied on a literal keep-right mutant being probed to keep coverage collection non-vacuous; it now also carries an identifier-operand `??` whose keep-right mutant stays probe-eligible.
- **`ReturnValue` null for a nullable `FutureOr`.** The assignability check now reads the declared type's own nullability before unwrapping `FutureOr`, so `FutureOr<int>? f() { return 1; }` emits its `null` mutant; a bare `FutureOr<int>` still emits none, and the extension-type behaviour is unchanged (`E(int? v)` none, `E?` and `T?` still qualify, bare `T` still does not).
- Example ground truth (classic, cold cache): **unchanged — 68 mutants, 64 killed / 3 survived / 1 CompileError, score 95.5%**, 0 reused.
- pub_semver spot check (fresh copy of pub_semver 2.2.1, classic, cold cache): **429 mutants — 307 killed / 48 survived / 74 CompileError, score 86.5%**, identical in total and in per-kind breakdown to the previous trials (`ReturnValue` 66, `StatementRemoval` 16, `CallRemoval` 5, `NullCoalesce` 4, `NullAssertionRemoval` 21): the routing change does not affect classic generation or verdicts, as required. The lib/test trees verified byte-identical to the pristine package afterwards.
- Regression: full tool suite **219/219** (216 pre-existing + 3 new), `dart analyze` clean, `example_plugin` 4/4.

### 2026-12-02 (v0.8.0 confirmation review fixes, Dart SDK 3.13.3, the development machine)

One item remained from the confirmation review of the whitelist fixes above (the nullable-`FutureOr` item was confirmed resolved; this was the other): the whitelist still admitted a generic invocation operand, whose type arguments can be inferred from the `??` context — with `List<num>? xs` and `List<T> one<T>(T x)`, the fallback in `(xs ?? one(1))` infers `T = num` from the left operand, so its static type reads identical to the whole expression's, while the classic keep-right replacement `one(1)` infers `T = int` from its argument and member dispatch on the result (`.ok` extension getters on `List<int>` vs `List<num>`) can tell the two apart — schemata could still report a false kill. The whitelist now requires inference-free operands:

- An invocation operand is type-changing when its type arguments were inferred rather than spelled in the source (the resolved AST records the actual type arguments, so an unspelled non-empty list is exactly the inferred case). That covers generic functions and methods, generic methods on any receiver, local generic functions, and calls through a value of generic function type; a callee-producing invocation (`makeFn()(1)`) is followed through. Spelled type arguments (`one<num>(1)`) and non-generic callees stay eligible — methods whose type parameters come from the enclosing class record no type arguments of their own and are unaffected.
- An identifier or member-access operand that denotes a generic function or method is a tear-off, and generic function instantiation is context-driven, so it is type-changing too. Variables, getters and non-generic functions/methods stay eligible. (A tear-off the analyzer instantiates at the site is a `FunctionReference` node, which was never a whitelisted shape.)
- Asserted at generation level (inferred generic function and method invocations flagged on both sides of the `??`; the spelled-type-argument invocation stays eligible; generic function and method tear-offs flagged) and end-to-end on a `List<T>` dispatch fixture added to the mode-routing tests: the `checkGeneric` keep-right mutant is Survived under `--schemata` with origin `classic`, matching the classic verdict.
- The judging-semantics cache version is bumped to 3: the routing change alters judging semantics, so verdicts recorded under the previous routing are discarded on load.
- Example ground truth (classic, cold cache): **unchanged — 68 mutants, 64 killed / 3 survived / 1 CompileError, score 95.5%**.
- pub_semver spot check (fresh copy of pub_semver 2.2.1, classic, cold cache): **429 mutants — 307 killed / 48 survived / 74 CompileError, score 86.5%**, identical in total and in per-kind breakdown to the previous trials (`ReturnValue` 66, `StatementRemoval` 16, `CallRemoval` 5, `NullCoalesce` 4, `NullAssertionRemoval` 21): the routing change does not affect classic generation or verdicts, as required. The verification wrapper was OOM-killed after the tool's report was written; the checkpointed cache held all 429 verdicts (judging version 3), so the totals — read from the completed report — are complete. The lib/test trees verified byte-identical to the pristine package afterwards.
- Regression: full tool suite **222/222** (219 pre-existing + 3 new), `dart analyze` clean, `example_plugin` 4/4.

### 2026-12-02 (v0.8.0 latest confirmation review fixes, Dart SDK 3.13.3, the development machine)

Two items remained from the latest confirmation review of the inference-free whitelist, both in the `??` operand-swap routing:

- A swap whose *discarded* operand may change observable state was still routed to schemata/weak. In `(probe(xs = <int>[1]) ?? xs)` the discarded call reassigns the very variable the kept operand reads; schemata and weak probing evaluate the original expression too, so the state change the classic replacement drops still happens there and the kept operand is read in the polluted state. A swap now stays eligible only when the discarded operand is side-effect-free under the probe's purity analysis, tightened for routing: an assignment, an increment or decrement, or an invocation the analysis cannot prove pure counts as state-changing. (The purity predicate itself admits prefix `++`/`--`; the routing check scans for those explicitly.) One empirical correction to the review: the assignment in its fixture does not promote `xs` on this SDK — the `??` still reads `List<num>` (shown by a forced-assignment compile error) — so the dispatch divergence the review describes does not arise. The routing is pinned at generation level on that fixture, and the end-to-end divergence is exercised through `++counter ?? counter`, whose discarded increment the purity predicate admits: its keep-right mutant is Killed with origin `classic` under both `--schemata` and `--weak`, where an unrouted probe would have decided it Survived from the incremented counter.
- The inference check recursed into a callee-producing subexpression, flagging `make(1)()` because the inner call infers `T = int`. Only the operand's root invocation can receive the `??` context — a callee subexpression is inferred from its own structure, identically in place and standalone — so the recursion is removed: with `int Function() make<T>(T value)` the non-generic outer call stays eligible, while a root-level generic invocation with inferred type arguments is still flagged (asserted at generation level both ways).
- The judging-semantics cache version is bumped to 4: the routing change alters judging semantics, so verdicts recorded under the previous routing are discarded on load.
- Example ground truth (classic, cold cache): **unchanged — 68 mutants, 64 killed / 3 survived / 1 CompileError, score 95.5%**.
- pub_semver spot check (fresh copy of pub_semver 2.2.1, classic, cold cache): **429 mutants — 307 killed / 48 survived / 74 CompileError, score 86.5%**, identical in total and in per-kind breakdown to the previous trials (`ReturnValue` 66, `StatementRemoval` 16, `CallRemoval` 5, `NullCoalesce` 4, `NullAssertionRemoval` 21). The verification wrapper was OOM-killed after the tool's report was written; the totals above are read from the completed report. The lib/test trees verified byte-identical to the pristine package afterwards.
- Regression: full tool suite **224/224** (222 pre-existing + 2 new), `dart analyze` clean, `example_plugin` 4/4.

## Layout

```
bin/dart_mutator.dart     thin wrapper over runDartMutator (lib/src/cli.dart)
lib/src/cli.dart          CLI (args, summaries, agent JSONL, watch mode, select-tests) as the library function runDartMutator
lib/src/plugin.dart       MutatorPlugin / MutatorContext / MutatorProposal (custom mutators)
lib/src/reporter_plugin.dart  reporter-plugin subprocess runner (stdin JSON, env, stderr relay, failure contract)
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
lib/src/session_guard.dart  run-session claim, per-file backups, residue recovery, liveness, ephemeral generated-file tracking
lib/src/aggregation.dart  aggregated test execution — opt-out detection, entrypoint generation, per-run TestAggregator
lib/src/runner.dart       discovery, baseline, pre-check, execution (in-place + restore), report builder
lib/src/schemata.dart     schemata/probe instrumentation (pure text transforms), eligibility, probe parsing, driver source
lib/src/schemata_session.dart  driver compile/run machinery, safety checks, weak dry runs, per-case coverage collection
lib/src/coverage.dart     static test-case enumeration, coverage data model, covering plans (pure)
test/generator_test.dart  unit tests: generation, identity, diff, heuristic
test/test_selection_and_gates_test.dart  unit tests: graph selection, gate, baseline decision, cache granularity, agent records
test/resolved_analysis_test.dart  unit tests: flutter detection/command, ranking, matrix summary, cache completeness, typed mutators + pre-check on the example
test/schemata_and_weak_test.dart  unit tests: schemata/probe instrumentation shape, eligibility, probe eligibility, weak verdict logic, driver generation
test/coverage_test.dart   unit tests: case enumeration, --name patterns, coverage data model + plans, case cache fields, probe type-widening fix
test/plugins_test.dart    unit tests: proposal -> Mutant conversion + validation, reporter-plugin runner
test/session_guard_test.dart  unit tests: session guard (claim, residue restore, concurrent refusal), analyzer degradation
test/analyzer_id_stability_test.dart  unit tests: mutant identity stability across analyzer versions
test/parallel_jobs_test.dart  unit tests: --jobs parallelism differentials
test/test_optimization_test.dart  unit tests: entrypoint generation, opt-out detection, aggregator caching/prepare, optimization on/off differential + baseline failure
test/accept_list_test.dart  unit tests: accepted-mutant ledger, report-time Ignored overlay
test/checkpointing_test.dart  unit tests: incremental verdict checkpointing, crash recovery
test/html_reporter_test.dart  unit tests: HTML reporter output
test/removal_mutators_test.dart  unit tests: statement/call removal and return-value mutators
test/null_aware_mutators_test.dart  unit tests: null-aware, null-coalesce, await and null-assertion mutators
test/null_coalesce_modes_test.dart  unit tests: ?? operand-swap routing across classic / schemata / weak / coverage modes
test/equivalence_skip_test.dart  unit tests: type-proven equivalence skips
example/                  demo target package (see below)
example_plugin/           demos: integer-literal mutator plugin + composed entrypoint, survivors reporter plugin (own package, own tests)
example_flutter/          demo: Flutter target (logic class + widget, plain + widget tests) for real-SDK verification
```

## Demo: `example/`

A small pricing package whose tests (all passing on the original code) deliberately leave two gaps: the boundary value of `freeShipping` (`>=` -> `>` survives) and the mixed inputs of `promoEligible` (`||` -> `&&` survives). A second lib file, `lib/tax.dart`, has its own `test/tax_test.dart`; neither test file imports the other lib file, so test selection is observable in the run log (`lib/pricing.dart: selected tests: test/pricing_test.dart`, `lib/tax.dart: selected tests: test/tax_test.dart`).

v0.2.0 added `lib/stats.dart` (with `test/stats_test.dart`) for the typed mutators: rounding, `abs()`, `first`, `any`, `containsKey`, `isAfter`, `add`, `startsWith`, `toUpperCase` on core types. Its one deliberate survivor is the `abs()` removal in `magnitude` (only positive inputs are tested); its `productAsInt` (`int` `*` -> `/`) mutant is the pre-check's demonstration — a `double` returned as `int` does not compile. `stats.dart` also defines a user class `Counter` with `first`/`round()` members and a `dynamic` receiver function to prove same-named members are *not* mutated.

```sh
cd example && dart pub get && cd ..
dart run bin/dart_mutator.dart example   # first run: executes everything
dart run bin/dart_mutator.dart example   # second run: reuses everything
```
