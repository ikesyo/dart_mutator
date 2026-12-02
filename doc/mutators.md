# Mutators and generation

[Back to README](../README.md)

How mutants are generated: the built-in mutators, resolved vs
syntactic generation, and the pre-run compile check. Custom
mutators are a separate mechanism — see [plugins.md](plugins.md).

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

### Removal and return-value mutators (v0.8.0)

Coarse, structural mutators:

- `StatementRemoval`: deletes an expression statement whose
  expression is an invocation — a call made for its side effect
  (`foo();`, `x.bar();`, `await foo();`). Only statements directly
  inside a block are removed: deleting the unbraced body of an
  `if`/`while` would silently re-bind the following statement as
  that body. Declarations, returns and assignment statements are
  never removed (an assignment is an `AssignmentExpression`, not
  an invocation, so it is excluded by construction).
- `CallRemoval`: deletes one invocation section of a cascade
  (`x..foo()..bar()` -> `x..bar()`), the span including the
  leading `..`. A cascade evaluates to its target whatever its
  sections return, so dropping a section keeps the expression's
  type and shape — the Dart analogue of dropping a call.
  Assignment sections (`..value = 5`) are not removed.
- `ReturnValue` (resolved generation only): replaces the
  expression of `return <expr>;` with a constant the enclosing
  function's *declared* return type admits — `null` (only when
  the type admits null), `0` (int/double/num), `''` (String),
  `true` and `false` (bool), `[]` (List/Iterable) or `{}`
  (Set/Map) — one mutant per (return site, constant). Async
  functions are unwrapped to their future's value type. A
  constant the expression already is, is skipped; returns of a
  boolean literal are skipped (the `BooleanLiteral` mutator
  already flips those); returns belonging to closures or
  constructors are out of scope. The pre-run compile check
  remains the safety net for any proposal that does not compile.

Removal survivors get a second listing in the text reporter, a
"Possibly unnecessary code" section: code the whole suite passes
without is a deletion candidate, not just a test gap.

### Null-aware and await mutators (v0.8.0)

Expression-level mutators over null-aware syntax. The token-level
ones are purely syntactic and fire on both generation paths; the
equivalence skips below need resolved types.

- `NullAwareAccess`: `a?.b` -> `a.b`, `a?.b()` -> `a.b()`,
  `a?[i]` -> `a[i]` (the `?.`/`?` token is replaced by the plain
  access or deleted).
- `NullCoalesce`: `a ?? b` -> `a` and `a ?? b` -> `b`, one mutant
  per kept side, spanning the whole expression.
- `AwaitRemoval`: `await e` -> `e`, spanning the whole await
  expression. Where the types do not line up the pre-run compile
  check classifies it `CompileError` — expected and fine.
- `NullAssertionRemoval`: `e!` -> `e` (the `!` token is deleted).

### Analyzer-proven equivalence skips (v0.8.0)

Some of the null-aware mutants are *provably* equivalent when
the resolved static types rule out null. Those are not executed:
they are classified `Ignored` at generation time with a
`statusReason` starting `equivalent:` (the same report status
the accept list uses, so they leave the score and the threshold
gate), are re-derived from the types on every run, and are never
written to the verdict cache. The proof basis is the receiver /
operand expression's static type: a type is provably non-nullable
when it carries no `?` suffix and is not `dynamic`, `void` or
`Null`, with `FutureOr<T>` and type parameters unwrapping to the
type that decides their nullability (a type parameter's bound).
Anything unprovable counts as nullable — a wrong skip would hide
a killable mutant, a missed skip only costs a test run.

Proven cases:

- `?.` -> `.` (and `?[]` -> `[]`) where the receiver's static
  type is non-nullable: the access can never short-circuit.
- `a ?? b` -> `a` where `a`'s static type is non-nullable: the
  right operand is never evaluated, so the expression is just
  `a`. The keep-right mutant (`a ?? b` -> `b`) is deliberately
  **not** skipped in that case: the original still evaluates to
  `a`, so keeping only `b` is a genuine, killable change
  (`x ?? 3` -> `3` dies to any test with `x != 3`).
- `e!` -> `e` where `e`'s static type is already non-nullable:
  the assertion can never fail.

Nothing else is skipped. Heuristic equivalences (for example
`return await e` outside a `try`) are treated as normal mutants,
and in syntactic-fallback mode (no resolved types) no skips
happen at all — nothing is proven there.

### Per-mode eligibility

| mutator group | classic | schemata | weak | coverage |
|---|---|---|---|---|
| operator / boolean / `MethodExpression` | yes | expression sites only | probe-eligible sites only | probe-eligible per case; others at file level |
| `ReturnValue` | yes | yes (expression span) | probe-eligible sites only (a returned side-effect-free binary expression) | as above |
| `NullAwareAccess` / `NullCoalesce` / `AwaitRemoval` / `NullAssertionRemoval` | yes | yes (expression spans) | probe-eligible sites only (in practice `??` over side-effect-free operands) | as above |
| `StatementRemoval` / `CallRemoval` | yes | no — statement-level sites take the classic path inside the run (logged) | no | no probe point: judged at file level (logged) |

Schemata and the probe modes can only represent expression
spans, so statement-level removal sites are excluded there by
construction (`Mutant.expressionSite` is false); their verdicts
come from the same classic path as in a plain run, and schemata
survivor re-verification is unaffected. Equivalence-proven
mutants are classified before any mode runs, in every mode.
On Flutter targets the typed groups degrade exactly as before:
`ReturnValue` and the equivalence skips need resolved types and
stay off when resolution is unavailable, while the syntactic
null-aware and removal mutators may fire.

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

Measured on the development machine (example run below): **27.9 ms per pre-check**
on average vs **1234 ms per selected-file test run** — about 44x
cheaper. The first resolution of a run pays a one-off context setup
cost (~4 s).

## Measured results

Batch 2 (2026-11-20, Dart SDK 3.13.3, the development machine):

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
