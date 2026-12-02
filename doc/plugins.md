# Plugins

[Back to README](../README.md)

The two batch-5 extension points. A complete working example
lives in [`example_plugin/`](../example_plugin/) (with its own
README).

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

## Measured results

Batch 5 (2026-11-20, Dart SDK 3.13.3, the development machine):

Mutator plugin run (`example_plugin/tool/run_with_plugin.dart` on
a temporary copy of `example/`):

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

Pre-check on plugin mutants (temporary fixture
`int answer() => 41 + 1;` plus a temporary plugin replacing integer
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
