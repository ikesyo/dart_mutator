# dart_mutator example plugins

Working examples for dart_mutator's two plugin mechanisms
(batch 5). See the Plugins section of the root README for the full
design; this file is the quick start.

## 1. Custom mutator: `integer_literals`

`lib/integer_literal_plugin.dart` implements a `MutatorPlugin`
that increments every integer literal inside a function body by
one (`5000` -> `5001`), skipping const contexts. The core turns
its span proposals into full mutants (namespaced mutator name
`integer_literals:IntegerLiteralIncrement`) and runs them through
the normal pipeline.

Dart has no dynamic code loading, so the stock `dart_mutator`
executable cannot load this plugin. Instead,
`tool/run_with_plugin.dart` is a *composed entrypoint* — the stock
CLI plus the plugin, wired at compile time:

```sh
dart pub get   # once, in this directory
dart tool/run_with_plugin.dart <target-package-dir> [tool options]
```

### Writing your own mutator plugin

A plugin is a small class; this is the whole surface:

```dart
import 'package:dart_mutator/dart_mutator.dart';

class MyPlugin extends MutatorPlugin {
  @override
  String get name => 'my_plugin'; // namespaces your mutator names

  @override
  List<MutatorProposal> generate(MutatorContext context) {
    // context.file / context.source / context.unit (the analyzer
    // AST, resolved when available) / context.resolved /
    // context.packageName
    return [
      MutatorProposal(
        offset: 42, end: 44,               // a span of context.source
        replacement: '43',
        mutatorName: 'MyMutator',          // stored as my_plugin:MyMutator
      ),
    ];
  }
}
```

Then compose it into your own entrypoint, exactly like
`tool/run_with_plugin.dart`:

```dart
Future<void> main(List<String> args) async {
  exitCode = await runDartMutator(args, plugins: [MyPlugin()]);
}
```

The core validates every proposal: out-of-bounds spans, spans
with no enclosing function, and duplicates of an existing mutant
are skipped and counted (logged), never fatal. A plugin whose
`generate` throws is skipped for that file.

## 2. Reporter plugin: `survivors_reporter`

Reporter plugins need no composition — they are shell commands,
so the stock executable runs them directly. After a run, the tool
feeds the command the JSON report on stdin (plus
`DART_MUTATOR_SCORE` / `DART_MUTATOR_KILLED` /
`DART_MUTATOR_SURVIVED` / `DART_MUTATOR_TOTAL` environment
variables), and relays its output to stderr.

`tool/survivors_reporter.dart` writes a `survivors.md` (markdown
list of surviving mutants with file/line/mutator and the enclosing
function source) into the current directory:

```sh
dart bin/dart_mutator.dart <target-package-dir> \
  --reporter-plugin 'dart /abs/path/to/example_plugin/tool/survivors_reporter.dart'
```

A reporter that fails or times out (30 s) only produces a warning
on stderr; the tool's exit code is unaffected.
