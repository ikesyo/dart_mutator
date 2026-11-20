import 'dart:io';

import 'package:path/path.dart' as p;

/// Whether a pubspec's contents declare the Flutter SDK dependency:
///
/// ```yaml
/// dependencies:
///   flutter:
///     sdk: flutter
/// ```
///
/// Simple line scan (like the package-name scan in graph.dart): a
/// `flutter:` key whose next non-blank, more-indented line is
/// `sdk: flutter`. A hosted `flutter: ^x.y.z` package dependency does
/// not count.
bool pubspecDeclaresFlutterSdk(String pubspecContent) {
  final lines = pubspecContent.split('\n');
  for (var i = 0; i < lines.length; i++) {
    final m = RegExp(r'^(\s*)flutter:\s*$').firstMatch(lines[i]);
    if (m == null) continue;
    final indent = m.group(1)!.length;
    for (var j = i + 1; j < lines.length; j++) {
      final line = lines[j];
      if (line.trim().isEmpty) continue;
      final lineIndent = line.length - line.trimLeft().length;
      if (lineIndent <= indent) break;
      if (RegExp(r'^\s*sdk:\s*flutter\s*$').hasMatch(line)) return true;
      break; // first nested key decides
    }
  }
  return false;
}

/// True when [targetDir]'s pubspec depends on the Flutter SDK.
Future<bool> isFlutterTarget(String targetDir) async {
  final pubspec = File(p.join(targetDir, 'pubspec.yaml'));
  if (!await pubspec.exists()) return false;
  return pubspecDeclaresFlutterSdk(await pubspec.readAsString());
}

/// The test command for a target: `flutter test` for Flutter targets,
/// `dart test` (the current Dart executable) otherwise. [testFiles]
/// are appended; an empty list runs the whole suite.
///
/// Returns (executable, arguments). For Flutter the executable is the
/// bare name `flutter`, resolved through PATH by Process.run — which
/// is also what lets the batch-2 verification substitute a fake
/// `flutter` executable.
(String, List<String>) testCommand({
  required bool flutter,
  required List<String> testFiles,
}) {
  if (flutter) return ('flutter', ['test', ...testFiles]);
  return (Platform.resolvedExecutable, ['test', ...testFiles]);
}

/// Heuristic for compile errors in test-runner output (documented
/// in the README): `dart test` reports a mutant that does not
/// compile with a compiler `Error:` line, usually together with
/// `Failed to load` / `Compilation failed`. Plain test failures
/// (expect mismatches) do not contain `Error:`.
bool looksLikeCompileError(String output) =>
    output.contains('Compilation failed') ||
    output.contains('Failed to load') ||
    RegExp(r'(^|\n)[^\n]*Error:').hasMatch(output);
