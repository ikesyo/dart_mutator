# Per-test-case coverage (`--coverage`)

[Back to README](../README.md)

Batch 4: case-level granularity for probe-eligible mutants —
which test cases reach a mutant, and judging by only those cases.
File-level selection is in [execution.md](execution.md); the
probes themselves are in
[schemata-and-weak.md](schemata-and-weak.md).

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
With `--jobs <n>` (batch 8) up to `n` case runs execute
concurrently — they are independent subprocesses against the
probe-instrumented (unmutated) source, each with its own probe
file. The trust rules are replayed over the outcomes in the
original (file, case) order, so the collected data is identical
for any `--jobs` value; only the collection run count can grow
(runs a serial collection would have skipped after a failure have
already happened, and their outcomes are discarded). Judging is
*not* parallelised: case runs against a mutant rewrite the lib
file in place, so they stay serial.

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

## Measured results

Batch 4 (2026-11-20, Dart SDK 3.13.3, the development machine):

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

Many-case fixture (temporary package, one 12-case test file: 2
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

Batch 8 (2026-11-21, the development machine): `--jobs` differential on the
example (fresh copies, cold cache) — jobs=1 and jobs=4 both give
27/3/1, 49 collection runs and 23 judging case runs, with
reports identical modulo per-mutant durations. Walls: 121.9 s
(jobs=1) vs 122.0 s (jobs=4) for the full run, and for the
collection phase alone (pricing pair, 16 cases, direct
`collectCaseCoverage`) 19.7 s vs 22.7 s. No speedup on the development machine:
it has ~1.5 shared CPUs and every case run is CPU-bound (the
test runner compiles from source, ~1.2 s of CPU per case), so
concurrent runs only contend. The collection phase is the part
that scales with real cores on development hardware; judging
stays serial regardless (it rewrites the lib file in place).
