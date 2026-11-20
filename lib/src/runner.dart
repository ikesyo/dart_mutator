import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:path/path.dart' as p;

import 'cache.dart';
import 'differ.dart';
import 'generator.dart';
import 'mutant.dart';

class MutantResult {
  MutantResult(this.mutant, this.status, this.reused, this.durationMs);
  final Mutant mutant;
  MutantStatus status;
  final bool reused;
  final int durationMs;
}

class RunSummary {
  RunSummary(this.results);
  final List<MutantResult> results;
  int get total => results.length;
  int get killed =>
      results.where((r) => r.status == MutantStatus.killed).length;
  int get survived =>
      results.where((r) => r.status == MutantStatus.survived).length;
  int get compileError =>
      results.where((r) => r.status == MutantStatus.compileError).length;
  int get reused => results.where((r) => r.reused).length;
  int get executed => total - reused;
}

/// Heuristic for compile errors (documented in the README): `dart test`
/// reports a mutant that does not compile with a compiler `Error:` line,
/// usually together with `Failed to load` / `Compilation failed`. Plain
/// test failures (expect mismatches) do not contain `Error:`.
bool looksLikeCompileError(String output) =>
    output.contains('Compilation failed') ||
    output.contains('Failed to load') ||
    RegExp(r'(^|\n)[^\n]*Error:').hasMatch(output);

Future<List<String>> discoverLibFiles(String targetDir) async {
  final libDir = Directory(p.join(targetDir, 'lib'));
  if (!await libDir.exists()) return const [];
  final files = await libDir
      .list(recursive: true)
      .where((e) => e is File && e.path.endsWith('.dart'))
      .cast<File>()
      .map((f) => p.relative(f.path, from: targetDir).replaceAll('\\', '/'))
      .where((rel) => !isGeneratedFile(rel))
      .toList();
  files.sort();
  return files;
}

/// Runs mutation testing against [targetDir].
///
/// Execution model (deliberately simple): in-place rewrite of one file,
/// `dart test`, restore — always, via try/finally.
Future<RunSummary> runMutationTesting(
  String targetDir, {
  String? since,
  bool force = false,
  void Function(String message)? log,
}) async {
  final testsHash = await hashTestFiles(targetDir);
  final cache = await ResultCache.load(targetDir);
  final diff = since == null ? null : await gitDiffSince(targetDir, since);

  // Generate, then (in --since mode) keep only mutants in changed ranges
  // of changed lib files. Out-of-diff mutants are excluded entirely
  // (mutator reports them as Pending; this prototype omits them).
  final all = <Mutant>[];
  final sources = <String, String>{};
  for (final rel in await discoverLibFiles(targetDir)) {
    final source = await File(p.join(targetDir, rel)).readAsString();
    sources[rel] = source;
    var mutants = generateMutants(rel, source);
    if (diff != null) {
      mutants = mutants.where((m) => inDiff(diff, m.file, m.line)).toList();
    }
    all.addAll(mutants);
  }
  log?.call('${all.length} mutant(s) to consider');

  final results = <MutantResult>[];
  // Group by file so each file is backed up / restored per mutant.
  for (final mutant in all) {
    final cached = cache.reusableFor(mutant, testsHash, force: force);
    if (cached != null) {
      results.add(MutantResult(mutant, cached.status, true, 0));
      continue;
    }
    final status =
        await _executeMutant(targetDir, mutant, sources[mutant.file]!);
    cache.store(mutant, status.$1, testsHash);
    results.add(MutantResult(mutant, status.$1, false, status.$2));
    log?.call('  ${mutant.file}:${mutant.line} ${mutant.mutatorName} '
        '${mutant.original} -> ${mutant.replacement}: '
        '${status.$1.reportName}');
  }
  await cache.save();
  return RunSummary(results);
}

Future<(MutantStatus, int)> _executeMutant(
    String targetDir, Mutant mutant, String originalSource) async {
  final file = File(p.join(targetDir, mutant.file));
  final sw = Stopwatch()..start();
  try {
    await file.writeAsString(mutant.applyTo(originalSource));
    final dart = Platform.resolvedExecutable;
    final proc = await Process.run(
      dart,
      ['test'],
      workingDirectory: targetDir,
    );
    sw.stop();
    final output = '${proc.stdout}\n${proc.stderr}';
    if (proc.exitCode == 0) {
      return (MutantStatus.survived, sw.elapsedMilliseconds);
    }
    if (looksLikeCompileError(output)) {
      return (MutantStatus.compileError, sw.elapsedMilliseconds);
    }
    return (MutantStatus.killed, sw.elapsedMilliseconds);
  } finally {
    // Always restore, even if the test run or the write threw.
    await file.writeAsString(originalSource);
  }
}

/// Builds the minimal mutation-testing-elements schema v2 report.
Map<String, Object?> buildReport(
    String targetDir, RunSummary summary, Map<String, String> sources) {
  final files = <String, Object?>{};
  final byFile = <String, List<MutantResult>>{};
  for (final r in summary.results) {
    byFile.putIfAbsent(r.mutant.file, () => []).add(r);
  }
  for (final entry in byFile.entries) {
    final source = sources[entry.key] ??
        File(p.join(targetDir, entry.key)).readAsStringSync();
    files[entry.key] = {
      'language': 'dart',
      'source': source,
      'mutants': [
        for (final r in entry.value)
          {
            'id': r.mutant.id,
            'mutatorName': r.mutant.mutatorName,
            'replacement': r.mutant.replacement,
            'location': _location(source, r.mutant),
            'status': r.status.reportName,
            'duration': r.durationMs,
            if (r.reused) 'statusReason': 'reused from cache',
          },
      ],
    };
  }
  return {
    'schemaVersion': '2',
    'thresholds': {'high': 80, 'low': 60},
    'framework': {'name': 'dart_mutator', 'version': '0.1.0'},
    'files': files,
  };
}

Map<String, Object?> _location(String source, Mutant mutant) {
  final info = parseString(content: source).lineInfo;
  final start = info.getLocation(mutant.offset);
  final end = info.getLocation(mutant.endOffset);
  return {
    'start': {'line': start.lineNumber, 'column': start.columnNumber},
    'end': {'line': end.lineNumber, 'column': end.columnNumber},
  };
}
