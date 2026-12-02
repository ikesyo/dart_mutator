# Reporting

[Back to README](../README.md)

What a run produces: the JSON report, the agent reporter,
`select-tests`, the kill matrix, and reporter plugins.

## JSON report

Every completed run writes a mutation-testing-elements schema v2
JSON report (default `<target>/reports/mutation/mutation.json`,
or `--report <path>`). Per mutant it records the id,
`mutatorName`, `replacement`, location, `status` (`Killed` /
`Survived` / `CompileError`), duration, `coveredBy` (the selected
test files), `killedBy` when non-empty, `statusReason` where one
exists, and `origin` when the verdict did not come from the
classic path (`precheck` / `schemata` / `weak` / `coverage`).
Case-granular mutants additionally carry
`coverageGranularity: case` with `coveredByCases` /
`killedByCases` (see [coverage.md](coverage.md)). Matrix runs add
top-level `killMatrix` (file level) and `killMatrixCases` (case
level) fields. The same document is what reporter plugins
receive on stdin (see [plugins.md](plugins.md)).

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

## Reporter plugins

`--reporter-plugin <command>` runs shell commands after a run
and feeds them the JSON report on stdin, with summary values as
environment variables; their output is relayed to stderr and
failures never change the exit code. The full protocol contract
is in [plugins.md](plugins.md#reporter-plugins-subprocess--json).

## Measured results

Batch 1 (2026-11-20, Dart SDK 3.13.3, the development machine):

Agent reporter (cached run on `example/`):

- Exactly **3 JSONL lines** on stdout: the 2 survivor records
  (`fix: boundary` for the `>=` mutant, `fix: operands-differ` for
  the `||` mutant, each with `functionSource` and
  `tests: ["test/pricing_test.dart"]`) plus the summary record.

Batch 2 (the select-tests bullet is from the same diff-driven measurement whose `--since` half is in [execution.md](execution.md)):

- `dart_mutator select-tests <dir> --since HEAD`: outputs
  exactly `test/pricing_test.dart` (group 1, kills 1, covers 1);
  the tax and stats test files are excluded. `--format json` shows
  `usedRunData: true` with the same single group-1 entry.

Kill matrix (temporary copy of `example/` extended with two extra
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
