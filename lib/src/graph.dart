import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:path/path.dart' as p;

/// Static import graph over the target package's `lib/` and `test/`
/// Dart files, built from syntactic AST directives (`import`, `export`,
/// `part`). Used to select, for a mutated lib file, the test files that
/// transitively import it — file granularity, not per-test-case.
class ImportGraph {
  ImportGraph({
    required this.packageName,
    required this.edges,
    required this.testFiles,
  });

  /// Package name from the target's pubspec.yaml ('' if unreadable).
  final String packageName;

  /// file (target-relative, `/`-separated) -> files it directly
  /// imports / exports / includes as a part.
  final Map<String, Set<String>> edges;

  /// All `*_test.dart` files under `test/`, sorted.
  final List<String> testFiles;

  /// Files reachable from [from] by following [edges] (excluding [from]
  /// itself unless it is part of a cycle).
  Set<String> transitiveImports(String from) {
    final seen = <String>{};
    final stack = [...(edges[from] ?? const <String>{})];
    while (stack.isNotEmpty) {
      final next = stack.removeLast();
      if (!seen.add(next)) continue;
      stack.addAll(edges[next] ?? const <String>{});
    }
    return seen;
  }
}

/// Result of selecting test files for one mutated lib file.
class TestSelection {
  TestSelection(this.tests, {required this.fallback});

  /// Selected `*_test.dart` files (target-relative, sorted). In fallback
  /// mode this lists every test file, because the whole suite runs.
  final List<String> tests;

  /// True when no test file imports the mutated file: the whole suite
  /// runs for its mutants instead of a selected subset.
  final bool fallback;
}

/// Selects the test files covering [libFile]: every `*_test.dart` whose
/// transitive imports include [libFile] (directly, through other lib
/// files / barrels, or through helpers under `test/`).
TestSelection selectTestsFor(ImportGraph graph, String libFile) {
  final selected = graph.testFiles
      .where((t) => graph.transitiveImports(t).contains(libFile))
      .toList()
    ..sort();
  if (selected.isEmpty) {
    return TestSelection(List.of(graph.testFiles), fallback: true);
  }
  return TestSelection(selected, fallback: false);
}

/// Reads the package name from `<targetDir>/pubspec.yaml` with a simple
/// top-level `name:` scan (no YAML dependency needed for this field).
Future<String> readPackageName(String targetDir) async {
  final pubspec = File(p.join(targetDir, 'pubspec.yaml'));
  if (!await pubspec.exists()) return '';
  for (final line in await pubspec.readAsLines()) {
    final m = RegExp(r'^name:\s*(\S+)\s*$').firstMatch(line);
    if (m != null) return m.group(1)!.replaceAll(RegExp(r'''^["']|["']$'''), '');
  }
  return '';
}

/// Builds the [ImportGraph] for [targetDir].
Future<ImportGraph> buildImportGraph(String targetDir) async {
  final packageName = await readPackageName(targetDir);
  final dartFiles = <String>[];
  for (final root in ['lib', 'test']) {
    final dir = Directory(p.join(targetDir, root));
    if (!await dir.exists()) continue;
    await for (final e in dir.list(recursive: true)) {
      if (e is File && e.path.endsWith('.dart')) {
        dartFiles.add(
            p.relative(e.path, from: targetDir).replaceAll('\\', '/'));
      }
    }
  }
  dartFiles.sort();

  final edges = <String, Set<String>>{};
  for (final rel in dartFiles) {
    final source = await File(p.join(targetDir, rel)).readAsString();
    final unit = parseString(content: source, path: rel, throwIfDiagnostics: false).unit;
    final targets = <String>{};
    for (final directive in unit.directives) {
      if (directive is UriBasedDirective) {
        final uri = directive.uri.stringValue;
        if (uri == null) continue;
        final resolved = _resolveUri(uri, rel, packageName, targetDir);
        if (resolved != null) targets.add(resolved);
      }
      // `part of` carries a URI in older styles / a library name in
      // others; it points *up* to the library, which already links down
      // to the part via its `part` directive, so it adds no edge needed
      // for test selection.
    }
    edges[rel] = targets;
  }

  final testFiles = dartFiles
      .where((f) => f.startsWith('test/') && f.endsWith('_test.dart'))
      .toList()
    ..sort();
  return ImportGraph(
      packageName: packageName, edges: edges, testFiles: testFiles);
}

/// Resolves [uri] appearing in [fromFile] to a target-relative path, or
/// null for `dart:` URIs, other packages, and non-Dart targets.
String? _resolveUri(
    String uri, String fromFile, String packageName, String targetDir) {
  if (uri.isEmpty || uri.startsWith('dart:')) return null;
  String rel;
  if (uri.startsWith('package:')) {
    final rest = uri.substring('package:'.length);
    final slash = rest.indexOf('/');
    if (slash < 0) return null;
    final pkg = rest.substring(0, slash);
    if (pkg != packageName) return null; // external package: not a target file
    rel = p.posix.join('lib', rest.substring(slash + 1));
  } else {
    final fromDir = p.posix.dirname(fromFile);
    rel = p.posix.normalize(p.posix.join(fromDir, uri));
  }
  if (!rel.endsWith('.dart')) return null;
  if (rel.startsWith('../') || rel == '..') return null;
  // Only keep files that exist in the target (drops e.g. generated
  // part targets that are not on disk yet).
  if (!File(p.join(targetDir, rel)).existsSync()) return null;
  return rel;
}
