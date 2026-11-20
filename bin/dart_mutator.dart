import 'dart:convert';
import 'dart:io';

import 'package:dart_mutator/src/runner.dart';
import 'package:path/path.dart' as p;

void _usage() {
  stderr.writeln('Usage: dart_mutator [options] [target-dir]');
  stderr.writeln('  --dir <dir>     target package (default: positional or .)');
  stderr.writeln('  --since <ref>   only mutants in `git diff <ref>` ranges');
  stderr
      .writeln('  --force         ignore cached results (still writes cache)');
  stderr.writeln('  --report <path> JSON report path '
      '(default: <target>/reports/mutation/mutation.json)');
  stderr.writeln('  -h, --help      this help');
}

Future<void> main(List<String> args) async {
  String? dir;
  String? since;
  String? reportPath;
  var force = false;
  final positional = <String>[];

  for (var i = 0; i < args.length; i++) {
    switch (args[i]) {
      case '--dir':
        dir = args[++i];
      case '--since':
        since = args[++i];
      case '--report':
        reportPath = args[++i];
      case '--force':
        force = true;
      case '-h':
      case '--help':
        _usage();
        return;
      default:
        if (args[i].startsWith('--')) {
          stderr.writeln('unknown option: ${args[i]}');
          _usage();
          exitCode = 2;
          return;
        }
        positional.add(args[i]);
    }
  }
  final target =
      p.absolute(dir ?? (positional.isNotEmpty ? positional[0] : '.'));
  if (!await Directory(target).exists()) {
    stderr.writeln('target not found: $target');
    exitCode = 2;
    return;
  }

  final sources = <String, String>{};
  for (final rel in await discoverLibFiles(target)) {
    sources[rel] = await File(p.join(target, rel)).readAsString();
  }

  final summary = await runMutationTesting(
    target,
    since: since,
    force: force,
    log: (m) => stderr.writeln(m),
  );

  // JSON report (mutation-testing-elements schema v2, minimal).
  final reportFile = File(
      reportPath ?? p.join(target, 'reports', 'mutation', 'mutation.json'));
  await reportFile.parent.create(recursive: true);
  await reportFile.writeAsString(const JsonEncoder.withIndent('  ')
      .convert(buildReport(target, summary, sources)));

  // Human summary on stdout.
  print('Mutation testing: ${summary.total} mutant(s)');
  print('  killed:       ${summary.killed}');
  print('  survived:     ${summary.survived}');
  print('  compileError: ${summary.compileError}');
  print('  reused:       ${summary.reused}');
  print('  executed:     ${summary.executed}');
  if (summary.total > 0) {
    final detected = summary.killed + summary.compileError;
    print(
        '  score:        ${(100 * detected / summary.total).toStringAsFixed(1)}% '
        '(detected / total, compile errors count as detected)');
  }
  final survivors =
      summary.results.where((r) => r.status.name == 'survived').toList();
  if (survivors.isNotEmpty) {
    print('Survivors:');
    for (final r in survivors) {
      print('  - ${r.mutant.file}:${r.mutant.line} ${r.mutant.mutatorName} '
          '${r.mutant.original} -> ${r.mutant.replacement}'
          '${r.reused ? ' (reused)' : ''}');
    }
  }
  print('Report: ${reportFile.path}');
  if (summary.survived > 0) exitCode = 1;
}
