import 'dart:io';

import 'package:dart_mutator/dart_mutator.dart';

/// Thin wrapper over [runDartMutator]: all CLI logic lives in the
/// library so that a user's own entrypoint can call it with custom
/// mutator plugins composed in (see `example_plugin/`). The stock
/// executable composes in no plugins — Dart has no dynamic code
/// loading — but reporter plugins (`--reporter-plugin`) are shell
/// commands and work here directly.
Future<void> main(List<String> args) async {
  exitCode = await runDartMutator(args);
}
