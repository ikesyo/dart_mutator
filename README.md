# dart_mutator (prototype)

A small, working prototype of a [mizchi/mutator](https://github.com/mizchi/mutator)-style
mutation testing tool for **pure Dart** packages. It exists to validate two
ideas that the existing Dart tools (`dart_mutant`, `mutate4dart`) lack or
only implement coarsely:

1. **Position-independent mutant identity + result reuse by
   enclosing-function hash**
2. **Diff-driven execution (`--since <git ref>`)**

Local prototype only; not published anywhere.

## Design mapping to mizchi/mutator

| mutator concept | this prototype |
|---|---|
| Diff-driven: `--since <ref>` runs only mutants touched by `git diff` | `--since <ref>` runs `git diff -U0 <ref> -- '*.dart'`, parses the new-side line ranges, and only runs/reports mutants on changed lines of changed `lib/` files |
| Position-independent mutant identity (`file + scope path + AST path + mutator + replacement`) | Mutant `id = scopePath \| astPath \| mutator \| original->replacement`. `scopePath` is `file::[Class::]function`; `astPath` is the sequence of AST node types + child indices from the enclosing function node down to the mutated node. No line, column, or offset is in the id |
| Result reuse keyed by the hash of the enclosing function | Each cache entry stores `functionHash` = SHA-256 (package:crypto) of the enclosing function node's source text, plus a hash of all files under `test/`. An entry is reused only if **both** match; a reused mutant never triggers a test run |
| Type-check / compile-error separation | Mutants whose test run fails with compiler output are classified `CompileError`, not `Killed` (heuristic below) |
| mutation-testing-elements report | Minimal schema v2 JSON at `reports/mutation/mutation.json` (or `--report`) |

### Deliberate difference from mutator

In `--since` mode, out-of-diff mutants are **omitted entirely** from the
report and score. mutator keeps them as `Pending`; this prototype does not.

## What is intentionally NOT done

- **Per-test coverage** — every mutant runs the target's whole `dart test`.
- **Weak mutation** (infection detection in a dry run).
- **Mutation schemata** (compiling all mutants into the source once) —
  execution is the simple, correctness-first model: back up one file,
  write the mutant in place, run `dart test`, restore the file in a
  `finally` block.
- **Flutter** — pure Dart target packages only.
- **Resolved types** — mutant generation uses the syntactic AST
  (`parseString` from package:analyzer) only.
- No baseline run, no thresholds, no plugins, no watch mode, no
  kill-matrix / select-tests / agent reporter.

## Mutators

Syntactic, on `BinaryExpression` operators and boolean literals:

- ArithmeticOperator: `+` <-> `-`, `*` -> `/`
- RelationalBoundary: `<` <-> `<=`, `>` <-> `>=`
- EqualityOperator: `==` <-> `!=`
- LogicalOperator: `&&` <-> `||`
- BooleanLiteral: `true` <-> `false`

Generated files (`*.g.dart`, `*.freezed.dart`, `*.gr.dart`, `*.mocks.dart`,
`*.gen.dart`) are skipped. Mutants outside any function/method are skipped.

## Classification heuristic

After running `dart test` on a mutated file:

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
dart run bin/dart_mutator.dart --dir <target-package-dir> --report out.json
```

Exit code: `0` when no mutant survives, `1` when at least one survives,
`2` for usage errors. The cache lives in
`<target>/.dart_mutator/cache.json`.

## Layout

```
bin/dart_mutator.dart     CLI (args, text summary, JSON report writing)
lib/src/mutant.dart       Mutant type, statuses, sha256 helper
lib/src/generator.dart    AST mutant generation, scope/AST paths, function hash
lib/src/differ.dart       unified-diff (-U0) parsing + `git diff` runner
lib/src/cache.dart        result cache + test-files hash
lib/src/runner.dart       discovery, execution (in-place + restore), report builder
test/generator_test.dart  unit tests for the tool itself
example/                  demo target package (see below)
```

## Demo: `example/`

A small pricing package whose tests (16, all passing on the original code)
deliberately leave two gaps: the boundary value of `freeShipping`
(`>=` -> `>` survives) and the mixed inputs of `promoEligible`
(`||` -> `&&` survives).

```sh
cd example && dart pub get && cd ..
dart run bin/dart_mutator.dart example   # first run: executes everything
dart run bin/dart_mutator.dart example   # second run: reuses everything
```

## Measured results (2026-11-20, Dart SDK 3.13.3, this VM)

Tool itself:

- `dart test` — **12 tests, all passed**
- `dart analyze` — **No issues found**

Demo on `example/` (11 mutants in `lib/pricing.dart`):

| run | total | killed | survived | compileError | reused | executed | wall |
|---|---|---|---|---|---|---|---|
| 1st run (cold cache) | 11 | 9 | 2 | 0 | 0 | 11 | ~60 s |
| 2nd run (immediate) | 11 | 9 | 2 | 0 | **11** | **0** | ~13 s (tool start-up only; no test runs) |

Survivors, as designed: `lib/pricing.dart:27 RelationalBoundary >= -> >`
and `lib/pricing.dart:40 LogicalOperator || -> &&`. Exit code 1.

Position independence (scratch copy of `example/`, cache carried over):

- Blank lines + a comment inserted **above** the `bonusPoints`
  declaration: every line number in the file shifted (+4), yet
  **reused 11 / executed 0** — identity and function hashes were unchanged.
- Caveat found while measuring: a function declaration node's span in
  package:analyzer starts at its **doc comment**. Inserting text between
  the doc comment and the signature is *inside* the node, so that variant
  changed the function hash (reused 10 / executed 1). Insert above the
  whole declaration, doc comment included.

Function-hash granularity (same scratch copy, after the step above):

- Editing only the `bonusPoints` body (`return amount + 10;` ->
  `return (amount + 10);`): **reused 10 / executed 1** — only that
  function's single mutant re-ran, with the same Killed verdict.

Diff-driven (git-initialised scratch copy, one-line edit to the
`applyDiscount` return line, committed baseline):

- `dart_mutator <scratch> --since HEAD`: **1 mutant considered**
  (`ArithmeticOperator * -> /` on the changed line), executed 1, killed 1;
  the other 10 mutants do not appear in the summary or the report.
- Re-running `--since HEAD` reused that 1 result (executed 0);
  `--since HEAD --force` executed it again (reused 0).

Timings are from a shared, throttled VM where one `dart test` invocation
costs ~5 s; treat them as relative, not absolute.
