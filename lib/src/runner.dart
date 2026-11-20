import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:path/path.dart' as p;

import 'cache.dart';
import 'differ.dart';
import 'gate.dart';
import 'generator.dart';
import 'graph.dart';
import 'mutant.dart';

class MutantResult {
  MutantResult(
    this.mutant,
    this.status,
    this.reused,
    this.durationMs, {
    this.coveredBy = const [],
    this.killedBy = const [],
    this.fallback = false,
  });
  final Mutant mutant;
  MutantStatus status;
  final bool reused;
  final int durationMs;

  /// Test files selected (run) for this mutant.
  final List<String> coveredBy;

  /// Test files credited with killing this mutant (file-set
  /// granularity: when several selected files run in one invocation,
  /// all of them are recorded).
  final List<String> killedBy;

  /// True when no test file imports the mutated file and the whole
  /// suite ran for this mutant.
  final bool fallback;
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

  /// Mutation score in percent (CompileError excluded), or null when
  /// no mutant was killed or survived.
  double? get scorePercent =>
      mutationScorePercent(killed: killed, survived: survived);
}

/// Thrown when the baseline (unmutated) test run fails. The CLI maps
/// this to exit code 4 and writes no mutation report for the run.
class BaselineFailure implements Exception {
  BaselineFailure(this.output);
  final String output;
  @override
  String toString() => 'baseline test run failed';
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
/// `dart test <selected test files>`, restore — always, via try/finally.
///
/// Baseline: when at least one mutant will be executed and
/// [noBaseline] is false, the selected tests are first run once on the
/// unmutated code; a failure throws [BaselineFailure] before any mutant
/// runs and before the cache is saved.
Future<RunSummary> runMutationTesting(
  String targetDir, {
  String? since,
  bool force = false,
  bool noBaseline = false,
  void Function(String message)? log,
}) async {
  final cache = await ResultCache.load(targetDir);
  final graph = await buildImportGraph(targetDir);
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

  // Per-file test selection and selected-tests hash (cache granularity).
  final selections = <String, TestSelection>{};
  final selectedHashes = <String, String>{};
  for (final file in all.map((m) => m.file).toSet()) {
    final selection = selectTestsFor(graph, file);
    selections[file] = selection;
    selectedHashes[file] = await hashFiles(targetDir, selection.tests);
    log?.call(selection.fallback
        ? '  $file: no importing test file found, whole suite will run '
            '(fallback)'
        : '  $file: selected tests: ${selection.tests.join(', ')}');
  }

  // Split into reused vs to-execute first, so the baseline decision
  // knows whether any test will run at all.
  final cachedEntries = <Mutant, CacheEntry>{};
  final toExecute = <Mutant>[];
  for (final mutant in all) {
    final cached =
        cache.reusableFor(mutant, selectedHashes[mutant.file]!, force: force);
    if (cached != null) {
      cachedEntries[mutant] = cached;
    } else {
      toExecute.add(mutant);
    }
  }

  if (shouldRunBaseline(
      noBaseline: noBaseline, mutantsToExecute: toExecute.length)) {
    final anyFallback =
        toExecute.any((m) => selections[m.file]!.fallback);
    final baselineTests = <String>{
      if (!anyFallback)
        for (final m in toExecute) ...selections[m.file]!.tests,
    }.toList()
      ..sort();
    final effectiveBaselineTests =
        anyFallback ? const <String>[] : baselineTests;
    log?.call(anyFallback
        ? 'baseline: running whole test suite on unmutated code'
        : 'baseline: running ${effectiveBaselineTests.length} selected '
            'test file(s) on unmutated code');
    final baseline = await _runTests(targetDir, effectiveBaselineTests);
    if (baseline.$1 != 0) {
      throw BaselineFailure(baseline.$2);
    }
    log?.call('baseline: passed');
  }

  final executedResults = <Mutant, MutantResult>{};
  for (final mutant in toExecute) {
    final selection = selections[mutant.file]!;
    final status = await _executeMutant(
        targetDir, mutant, sources[mutant.file]!, selection);
    final killedBy =
        status.$1 == MutantStatus.killed ? selection.tests : const <String>[];
    cache.store(
      mutant,
      status.$1,
      selectedHashes[mutant.file]!,
      killedBy: killedBy,
      coveredBy: selection.tests,
    );
    executedResults[mutant] = MutantResult(
      mutant,
      status.$1,
      false,
      status.$2,
      coveredBy: selection.tests,
      killedBy: killedBy,
      fallback: selection.fallback,
    );
    log?.call('  ${mutant.file}:${mutant.line} ${mutant.mutatorName} '
        '${mutant.original} -> ${mutant.replacement}: '
        '${status.$1.reportName}'
        '${selection.fallback ? ' (fallback: whole suite)' : ''}');
  }
  await cache.save();

  return RunSummary([
    for (final mutant in all)
      if (cachedEntries.containsKey(mutant))
        MutantResult(
          mutant,
          cachedEntries[mutant]!.status,
          true,
          0,
          coveredBy: cachedEntries[mutant]!.coveredBy.isNotEmpty
              ? cachedEntries[mutant]!.coveredBy
              : selections[mutant.file]!.tests,
          killedBy: cachedEntries[mutant]!.killedBy,
          fallback: selections[mutant.file]!.fallback,
        )
      else
        executedResults[mutant]!,
  ]);
}

/// Runs `dart test` in [targetDir] with [testFiles] (empty = whole
/// suite) and returns (exitCode, combined output).
Future<(int, String)> _runTests(
    String targetDir, List<String> testFiles) async {
  final dart = Platform.resolvedExecutable;
  final proc = await Process.run(
    dart,
    ['test', ...testFiles],
    workingDirectory: targetDir,
  );
  return (proc.exitCode, '${proc.stdout}\n${proc.stderr}');
}

Future<(MutantStatus, int)> _executeMutant(String targetDir, Mutant mutant,
    String originalSource, TestSelection selection) async {
  final file = File(p.join(targetDir, mutant.file));
  final sw = Stopwatch()..start();
  try {
    await file.writeAsString(mutant.applyTo(originalSource));
    final (exitCode, output) =
        await _runTests(targetDir, selection.fallback ? const [] : selection.tests);
    sw.stop();
    if (exitCode == 0) {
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
            'coveredBy': r.coveredBy,
            if (r.killedBy.isNotEmpty) 'killedBy': r.killedBy,
          },
      ],
    };
  }
  return {
    'schemaVersion': '2',
    'thresholds': {'high': 80, 'low': 60},
    'framework': {'name': 'dart_mutator', 'version': '0.2.0'},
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
