import 'dart:io';

import 'package:dart_mutator/dart_mutator.dart';
import 'package:dart_mutator_example_plugin/integer_literal_plugin.dart';

/// A composed entrypoint: the stock `dart_mutator` CLI, plus the
/// integer-literal mutator plugin. This is the composition model
/// for custom mutators — Dart has no dynamic code loading, so the
/// plugin is imported and passed to [runDartMutator] at compile
/// time:
///
/// ```sh
/// dart tool/run_with_plugin.dart <target-package-dir> [tool options]
/// ```
///
/// Everything else (flags, exit codes, reports) behaves exactly
/// like the stock executable.
Future<void> main(List<String> args) async {
  exitCode = await runDartMutator(
    args,
    plugins: [IntegerLiteralIncrementPlugin()],
  );
}
