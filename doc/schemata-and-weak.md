# Mutation schemata and weak mutation

[Back to README](../README.md)

The two batch-3 fast paths: `--schemata` (compile all mutants
once, switch at runtime) and `--weak` (decide uninfected mutants
from a probe dry run). Both are opt-in; the classic in-place path
in [execution.md](execution.md) stays the default.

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

**Parallel evaluation (`--jobs`, batch 8).** Driver processes
only read the instrumented file, so with `--jobs <n>` up to `n`
mutants are evaluated concurrently, each as a queue of driver
runs over its selected test files (same order and early exits as
the serial loop). Driver compilation and the per-driver baseline
run happen once per test file and are shared between concurrent
evaluations. Outcomes are recorded in the original mutant order
after the pool settles, so verdicts and the report are identical
for any `--jobs` value. What stays serial: the classic
re-verification of apparent survivors (it rewrites the file in
place) and everything outside the session. The weak dry run is
unchanged — it still runs one driver per test file, serially.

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

## Measured results

Batch 3 (2026-11-20, Dart SDK 3.13.3, the development machine):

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

Const-context fallback (temporary fixture, one file with a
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

Batch 8 (2026-11-21, the development machine): `--jobs` differential on the
example (fresh copies, cold cache) — jobs=1 and jobs=4 both
27/3/1 (27 killed by driver runs, 3 re-verified, 0 flips), with
reports identical modulo per-mutant durations; walls 41.0 s vs
40.4 s. The ~13 s of one-time driver compiles and the serial
classic re-verifications bound what evaluation parallelism can
win here, and the development machine's ~1.5 shared CPUs leave little headroom
for the rest: the 30 driver runs' summed durations grow from
2,939 ms (jobs=1) to 12,696 ms (jobs=4) — the same work,
overlapped and contending. On multi-core hardware the
evaluation phase is the part that scales.
