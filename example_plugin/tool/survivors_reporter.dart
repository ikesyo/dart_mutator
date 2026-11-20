import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';

/// Example reporter plugin (batch 5, part 2). Reporter plugins are
/// shell commands the tool runs after a run, feeding them the JSON
/// report on stdin:
///
/// ```sh
/// dart_mutator <target> --reporter-plugin \
///   'dart /path/to/example_plugin/tool/survivors_reporter.dart'
/// ```
///
/// This one reads the report, and writes a `survivors.md` in the
/// *current directory* listing every surviving mutant with its
/// file/line/mutator and the source of its enclosing function
/// (recovered from the report's embedded file sources with the
/// analyzer). Its stdout confirmation is relayed by the tool to
/// stderr with a `[reporter-plugin]` prefix.
Future<void> main() async {
  final input = await stdin.transform(utf8.decoder).join();
  final report = jsonDecode(input) as Map<String, dynamic>;
  final files = report['files'] as Map<String, dynamic>? ?? const {};
  final buffer = StringBuffer()
    ..writeln('# Surviving mutants')
    ..writeln();
  var count = 0;
  final paths = files.keys.toList()..sort();
  for (final path in paths) {
    final fileData = files[path] as Map<String, dynamic>;
    final source = fileData['source'] as String? ?? '';
    final unit = parseString(content: source).unit;
    for (final raw in fileData['mutants'] as List? ?? const []) {
      final mutant = raw as Map<String, dynamic>;
      if (mutant['status'] != 'Survived') continue;
      count++;
      final location = mutant['location'] as Map<String, dynamic>;
      final start = location['start'] as Map<String, dynamic>;
      final line = start['line'] as int;
      final column = start['column'] as int;
      final functionSource =
          _enclosingFunctionSource(unit, source, _offsetOf(source, line, column));
      buffer
        ..writeln('## $path:$line — ${mutant['mutatorName']}')
        ..writeln()
        ..writeln('Replacement: `${mutant['replacement']}`')
        ..writeln()
        ..writeln('```dart')
        ..writeln(functionSource)
        ..writeln('```')
        ..writeln();
    }
  }
  if (count == 0) {
    buffer.writeln('No surviving mutants.');
  }
  await File('survivors.md').writeAsString(buffer.toString());
  print('survivors_reporter: wrote survivors.md '
      '($count surviving mutant(s))');
}

/// Converts a 1-based (line, column) report location to an offset.
int _offsetOf(String source, int line, int column) {
  var offset = 0;
  for (var i = 1; i < line; i++) {
    final nl = source.indexOf('\n', offset);
    if (nl < 0) return source.length;
    offset = nl + 1;
  }
  return offset + column - 1;
}

/// Source text of the smallest function/method/constructor node
/// enclosing [offset], or the mutant's own line when there is none.
String _enclosingFunctionSource(
    CompilationUnit unit, String source, int offset) {
  AstNode? best;
  void visit(AstNode node) {
    if (node.offset <= offset &&
        offset < node.end &&
        (node is FunctionDeclaration ||
            node is MethodDeclaration ||
            node is ConstructorDeclaration)) {
      final current = best;
      if (current == null ||
          node.end - node.offset < current.end - current.offset) {
        best = node;
      }
    }
    for (final child in node.childEntities.whereType<AstNode>()) {
      visit(child);
    }
  }

  visit(unit);
  final found = best;
  if (found == null) {
    final start = source.lastIndexOf('\n', offset) + 1;
    var end = source.indexOf('\n', offset);
    if (end < 0) end = source.length;
    return source.substring(start, end).trim();
  }
  return source.substring(found.offset, found.end);
}
