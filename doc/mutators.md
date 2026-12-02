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
