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

A mutant's id starts with a scope path naming *every* enclosing
declaration from the outside in — the file, then type
declarations (class, mixin, enum, extension, extension type) and
functions — so same-named methods of two different extension
types, or same-named local functions in different outer
functions, never share an id (and with it a verdict-cache or
accept-list entry). For the common shapes this is exactly
`file::Type::method` or `file::function`.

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
  Assignment sections (`..value = 5`) are not removed. The
  first section of a null-shorting cascade (`x?..a()..b()`) is
  not removed either: its `?..` guards *every* section, so
  deleting it would drop the guard for the rest. Each section
  removal is keyed by the section's own AST path, so repeated
  identical sections (`..step()..reset()..step()`) get distinct
  mutant ids.
- `ReturnValue` (resolved generation only): replaces the
  expression of `return <expr>;` with a constant the enclosing
  function's *declared* return type admits — `null` (only when
  the literal null is *assignable* to the type: its own `?`
  suffix, or `dynamic`. A bare type parameter never qualifies,
  since a nullable bound does not make null assignable to e.g.
  `T = int`; `T?` does. An extension type over a nullable
  representation does not qualify either — its *values* can
  wrap null, but null is not assignable to it), `0`
  (int/double/num), `''` (String), `true` and `false` (bool),
  `[]` (List/Iterable) or `{}` (Set/Map) — one mutant per
  (return site, constant). Async functions are unwrapped to
  their future's value type. A constant the expression already
  is, is skipped, but the check is deliberately narrow: strings
  compare by value, so `return "";` gets no `''` mutant; a
  numeric literal suppresses the `0` mutant only when the kinds
  agree, or when a double literal meets a declared return type
  of exactly `double` (in a `num` function `return 0.0;` ->
  `return 0;` is observable — `f() is int` flips — and the
  mutant is emitted); an empty collection literal suppresses
  the `[]` / `{}` mutant only when it is non-const and carries
  no explicit type arguments (`return const <int>[];` is
  unmodifiable and typed, the bare `[]` is neither). Returns of
  a boolean literal are skipped (the `BooleanLiteral` mutator
  already flips those); returns belonging to closures or
  constructors are out of scope. The pre-run compile check
  remains the safety net for any proposal that does not compile.

Generation deduplicates byte-identical edits (same span, same
replacement) across mutators: `return x ?? 0;` yields the same
program from `ReturnValue` -> `0` and from `NullCoalesce`
keep-right, and one edit is one mutant — the first proposer's
mutant and id are kept, and the routing metadata of every
proposer is merged into it: a type-changing restriction or an
equivalence proof contributed by any proposer applies to the
edit as a whole and is never dropped with the duplicate.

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
type that decides their nullability (a type parameter's bound),
and extension types unwrapping to their representation type.
Anything unprovable counts as nullable — a wrong skip would hide
a killable mutant, a missed skip only costs a test run.

Proven cases:

- `?.` -> `.` (and `?[]` -> `[]`) where the receiver's static
  type is non-nullable: the access can never short-circuit.
- `a ?? b` -> `a` where `a`'s static type is non-nullable *and
  identical to the whole expression's static type*: the right
  operand is never evaluated, so the expression is just `a`.
  The type identity matters — `(1 ?? 2.5)` has static type
  `num` while the kept `1` has type `int`, and member lookup on
  the result (extension resolution) dispatches on that type, so
  a test can tell the two apart. The keep-right mutant
  (`a ?? b` -> `b`) is deliberately **not** skipped in that
  case: the original still evaluates to `a`, so keeping only
  `b` is a genuine, killable change (`x ?? 3` -> `3` dies to
  any test with `x != 3`).
- `e!` -> `e` where `e`'s static type is already non-nullable:
  the assertion can never fail.

Two proof subtleties:

- **Extension types** are only as non-nullable as their
  representation type: `extension type E(int? v)` carries no
  `?` suffix, yet `E(null)` wraps null and behaves nullably, so
  the proof recurses into the representation type (with the
  use's type arguments substituted) — including through a type
  parameter's bound (`T extends E`).
- A `NullCoalesce` operand replacement whose kept operand may
  not keep its type as a standalone replacement is not just
  unproven — it is also *routed differently*: only the classic
  path judges it (see the eligibility table). The routing rule
  is a whitelist, not an enumeration of dangerous shapes. A
  kept operand stays eligible for schemata and weak probing
  only when its static type is proven identical to the whole
  expression's *and* the operand — under any parentheses — is
  an intrinsically-typed shape: an identifier, a member
  access, an invocation, an index, `this` or `super`. Those
  shapes take their type from the declaration they denote, so
  the type read inside the original AST is the type the
  standalone replacement carries. Two of the shapes are
  eligible only when their generic instantiation, if any, is
  fixed by the source rather than inferred, because generic
  instantiation is context-driven too. An invocation whose
  type arguments were inferred can have received them from
  the `??` context: with `List<num>? xs` and
  `List<T> one<T>(T x)`, the fallback in `(xs ?? one(1))`
  infers `T = num` from the left operand, while the
  standalone replacement `one(1)` infers `T = int` from its
  argument, and member dispatch on the result can tell the
  two apart. Type arguments spelled in the source
  (`one<num>(1)`) and non-generic callees stay eligible.
  Only the operand's root invocation is judged this way: a
  callee-producing subexpression (`make(1)` in `make(1)()`)
  is inferred from its own structure — its position as the
  outer call's function is the same inside the `??` and in
  the standalone replacement — so with
  `int Function() make<T>(T value)` the inner inference
  cannot have come from the `??`, and the non-generic outer
  call stays eligible. An
  identifier or member access that denotes a generic
  function or method is a tear-off, and instantiating a
  generic function is likewise driven by the context it is
  used in, so tear-offs of generic functions/methods are
  type-changing as well; variables, getters and non-generic
  functions/methods stay eligible. Everything else is
  type-changing, because contextual typing cannot be
  disproven for composite operands: an integer literal the
  `??` coerced to `double` is an `int` again standalone; a
  collection literal re-infers without the `??`'s combined
  type (`(xs ?? []).runtimeType` is `List<int>` in place,
  `List<dynamic>` standalone); a conditional's branches
  inherit the other operand's type one level down
  (`(1.0 ?? (flag ? 2 : 3))` types the conditional `double`
  in place, `int` standalone). An earlier version enumerated
  the dangerous shapes — type mismatch, collection/function
  literals, coerced integer literals — and the conditional
  case slipped through it, reproducing the schemata false
  kill one expression deeper; the whitelist closes the class
  by construction. The schemata conditional is typed by its
  combined branches, so member dispatch on its result can
  differ from the classic mutant's; and a weak probe compares
  values inside the original program, where the swap is not
  faithfully observable.

  A swap is routed to the classic path for a second,
  independent reason: the operand it *discards* may change
  observable state. Schemata and weak probing evaluate the
  original expression as well — as the conditional's other
  branch, or as the probe's comparison value — so a state
  change the classic replacement drops would still happen
  there, and the kept operand can read the difference. In
  `++counter ?? counter` the kept identifier passes the
  type whitelist (its type is the whole expression's), yet
  a probe that evaluates the original first increments the
  counter and then reads the kept identifier in that
  polluted state, where the classic keep-right mutant —
  the increment gone — reads the pre-increment value. An
  assignment in the discarded operand (say
  `(probe(xs = <int>[1]) ?? xs)`, where the call reassigns
  the very variable the kept operand reads) pollutes the
  comparison the same way. So a swap stays eligible only
  when the discarded operand is side-effect-free under the
  same purity analysis the probe uses — identifiers,
  literals, getters and combinations of those — tightened
  where routing needs it: an assignment, an increment or
  decrement, or any invocation that analysis cannot prove
  pure counts as state-changing. (The purity predicate
  itself also admits prefix `++`/`--` for ordinary probe
  sites; the routing check scans for those explicitly.)
  Mutants that do stay probe-eligible
  are protected by the probe's infection test, which counts a
  runtime-type difference as infection (`1 == 1.0` is not
  observational equality — a test may assert `is int`) and,
  for doubles, a sign difference (`-0.0 == 0.0`, but
  `isNegative` can tell them apart).

Nothing else is skipped. Heuristic equivalences (for example
`return await e` outside a `try`) are treated as normal mutants,
and in syntactic-fallback mode (no resolved types) no skips
happen at all — nothing is proven there. Equivalence-proven
mutants are also kept out of coverage collection: probing one
would evaluate its replacement (running getters an extra time)
and write its id into the coverage cache for a mutant that is
never judged.

One blind spot of weak probing is documented rather than fixed:
the probe compares the original and mutated values by `==`,
runtime type, and (for doubles) sign. Two *distinct objects*
that compare equal — same value, same runtime type — are
indistinguishable to it, so when a caller observes the
difference through identity (`identical()`, identity-keyed
maps, object identity in a collection), a mutant the classic
path would kill can be decided `Survived` by weak mode. Treat
weak verdicts on sites whose values flow into identity-sensitive
code with suspicion and confirm them with a classic run.

A second known limitation of the same purity analysis: it
judges an operand by its own syntax, so a read of a
user-defined getter counts as pure even when the getter's
body changes state (`int get next => ++counter`). A
probe-based verdict — weak mode, or a schemata `??` swap
whose discarded operand is such a getter — can then diverge
from the classic verdict. Getters are expected to be
side-effect-free (the Dart style guide treats a state-changing
getter as a defect in the code under test), so this is
recorded rather than analysed away; confirm probe verdicts
near state-changing getters with a classic run.

### Per-mode eligibility

| mutator group | classic | schemata | weak | coverage |
|---|---|---|---|---|
| operator / boolean / `MethodExpression` | yes | expression sites only | probe-eligible sites only | probe-eligible per case; others at file level |
| `ReturnValue` | yes | yes (expression span) | probe-eligible sites only (a returned side-effect-free binary expression) | as above |
| `NullAwareAccess` / `NullCoalesce` / `AwaitRemoval` / `NullAssertionRemoval` | yes | yes (expression spans), except type-changing `NullCoalesce` operand replacements | probe-eligible sites only (in practice `??` over side-effect-free operands), except type-changing operand replacements | as above (type-changing operand replacements at file level) |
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

Cached verdicts carry a judging-semantics version
(`ResultCache.judgingSemanticsVersion`): a verdict is only
meaningful under the rules that produced it — mode eligibility,
the probe's infection comparison, the equivalence proofs — and
mutant ids do not change when those rules do. Whenever judging
semantics change, the version is bumped, and a cache written
under a different (or no) version has its verdicts discarded on
load (the run logs the discard) instead of silently reusing
verdicts the current rules would not have produced.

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
