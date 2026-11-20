import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:path/path.dart' as p;

import 'cache.dart';
import 'differ.dart';
import 'gate.dart';
import 'generator.dart';
import 'graph.dart';
import 'matrix.dart';
import 'mutant.dart';
import 'resolver.dart';
import 'target.dart';

class MutantResult {
  MutantResult(
    this.mutant,
    this.status,
    this.reused,
    this.durationMs, {
    this.coveredBy = const [],
    this.killedBy = const [],
    this.fallback = false,
    this.prechecked = false,
    this.statusReason,
    this.completeKillSet = false,
  });
  final Mutant mutant;
  MutantStatus status;
  final bool reused;
  final int durationMs;

  /// Test files selected (run) for this mutant.
  final List<String> coveredBy;

  /// Test files credited with killing this mutant. In a normal run
  /// this is file-set granularity (all selected files of the combined
  /// invocation); in a `--kill-matrix` run it is the complete set of
  /// files that kill the mutant on their own.
  final List<String> killedBy;

  /// True when no test file imports the mutated file and the whole
  /// suite ran for this mutant.
  final bool fallback;

  /// True when the verdict came from the pre-run analyzer compile
  /// check (CompileError) and no test run was spent on this mutant.
  final bool prechecked;

  /// For CompileError results: the first new analyzer error (from the
  /// pre-check) or a note about the heuristic classification.
  final String? statusReason;

  /// Whether [killedBy] is a complete kill set (matrix-derived, or
  /// trivially complete for Survived/CompileError).
  final bool completeKillSet;
}

class RunSummary {
  RunSummary(this.results, {this.matrixSummary, this.killsByTest});
  final List<MutantResult> results;

  /// Kill-matrix summary, present only for `--kill-matrix` runs.
  final MatrixSummary? matrixSummary;

  /// Test file -> mutant ids it killed (matrix runs only).
  final Map<String, Set<String>>? killsByTest;

  int get total => results.length;
  int get killed =>
      results.where((r) => r.status == MutantStatus.killed).length;
  int get survived =>
      results.where((r) => r.status == MutantStatus.survived).length;
  int get compileError =>
      results.where((r) => r.status == MutantStatus.compileError).length;
  int get reused => results.where((r) => r.reused).length;

  /// Mutants whose verdict came from the pre-run compile check; they
  /// cost no test run and do not count as executed.
  int get prechecked => results.where((r) => r.prechecked).length;

  /// Mutants a test run was actually spent on.
  int get executed => results.where((r) => !r.reused && !r.prechecked).length;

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
/// run the selected tests, restore — always, via try/finally.
///
/// Mutant generation prefers resolved units (analyzer
/// `AnalysisContextCollection` over the target) so type-aware
/// `MethodExpression` mutators fire; when the target cannot be
/// resolved (no package config), it falls back to syntactic
/// generation and logs that. Executed mutants first go through the
/// pre-run compile check (see [PreChecker]) when resolution is
/// available.
///
/// Baseline: when at least one mutant will be executed and
/// [noBaseline] is false, the selected tests are first run once on the
/// unmutated code; a failure throws [BaselineFailure] before any mutant
/// runs and before the cache is saved.
///
/// With [killMatrix], each executed mutant runs each selected test
/// file separately and records the complete killedBy set.
Future<RunSummary> runMutationTesting(
  String targetDir, {
  String? since,
  bool force = false,
  bool noBaseline = false,
  bool killMatrix = false,
  void Function(String message)? log,
}) async {
  final libFiles = await discoverLibFiles(targetDir);
  final flutter = await isFlutterTarget(targetDir);
  if (flutter) {
    log?.call('flutter target detected: using `flutter test`');
  }
  ResolvedTarget? resolved;
  if (libFiles.isNotEmpty) {
    resolved =
        await ResolvedTarget.tryCreate(targetDir, probeFile: libFiles.first);
  }
  if (resolved == null) {
    log?.call('resolved types unavailable (no package config or '
        'resolution failed): falling back to syntactic mutant '
        'generation; typed mutators and the pre-run compile check '
        'are disabled for this run');
  }
  try {
    return await _run(
      targetDir,
      libFiles: libFiles,
      flutter: flutter,
      resolved: resolved,
      since: since,
      force: force,
      noBaseline: noBaseline,
      killMatrix: killMatrix,
      log: log,
    );
  } finally {
    resolved?.dispose();
  }
}

Future<RunSummary> _run(
  String targetDir, {
  required List<String> libFiles,
  required bool flutter,
  required ResolvedTarget? resolved,
  required String? since,
  required bool force,
  required bool noBaseline,
  required bool killMatrix,
  required void Function(String message)? log,
}) async {
  final cache = await ResultCache.load(targetDir);
  final graph = await buildImportGraph(targetDir);
  final diff = since == null ? null : await gitDiffSince(targetDir, since);
  final preChecker = resolved == null ? null : PreChecker(resolved);

  // Generate, then (in --since mode) keep only mutants in changed ranges
  // of changed lib files. Out-of-diff mutants are excluded entirely
  // (mutator reports them as Pending; this prototype omits them).
  final all = <Mutant>[];
  final sources = <String, String>{};
  for (final rel in libFiles) {
    final source = await File(p.join(targetDir, rel)).readAsString();
    sources[rel] = source;
    var mutants = await _generateForFile(resolved, rel, source);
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
  // knows whether any test will run at all. A kill-matrix run does not
  // reuse Killed entries with an incomplete kill set.
  final cachedEntries = <Mutant, CacheEntry>{};
  final toExecute = <Mutant>[];
  for (final mutant in all) {
    final cached = cache.reusableFor(
      mutant,
      selectedHashes[mutant.file]!,
      force: force,
      requireComplete: killMatrix,
    );
    if (cached != null) {
      cachedEntries[mutant] = cached;
    } else {
      toExecute.add(mutant);
    }
  }

  if (shouldRunBaseline(
      noBaseline: noBaseline, mutantsToExecute: toExecute.length)) {
    final anyFallback = toExecute.any((m) => selections[m.file]!.fallback);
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
    final baseline =
        await _runTests(targetDir, effectiveBaselineTests, flutter: flutter);
    if (baseline.$1 != 0) {
      throw BaselineFailure(baseline.$2);
    }
    log?.call('baseline: passed');
  }

  final executedResults = <Mutant, MutantResult>{};
  for (final mutant in toExecute) {
    final selection = selections[mutant.file]!;
    final source = sources[mutant.file]!;

    // Pre-run compile check: a mutant that introduces new analyzer
    // errors is a CompileError and costs no test run.
    if (preChecker != null) {
      final error = await preChecker.check(mutant, source);
      if (error != null) {
        cache.store(
          mutant,
          MutantStatus.compileError,
          selectedHashes[mutant.file]!,
          coveredBy: selection.tests,
          statusReason: error,
        );
        executedResults[mutant] = MutantResult(
          mutant,
          MutantStatus.compileError,
          false,
          0,
          coveredBy: selection.tests,
          fallback: selection.fallback,
          prechecked: true,
          statusReason: error,
          completeKillSet: true,
        );
        log?.call('  ${mutant.file}:${mutant.line} ${mutant.mutatorName} '
            '${mutant.original} -> ${mutant.replacement}: CompileError '
            '(pre-check, no test run): $error');
        continue;
      }
    }

    final MutantResult result;
    if (killMatrix && !selection.fallback) {
      result = await _executeMutantMatrix(
          targetDir, mutant, source, selection, flutter);
    } else {
      final status =
          await _executeMutant(targetDir, mutant, source, selection, flutter);
      final killedBy =
          status.$1 == MutantStatus.killed ? selection.tests : const <String>[];
      result = MutantResult(
        mutant,
        status.$1,
        false,
        status.$2,
        coveredBy: selection.tests,
        killedBy: killedBy,
        fallback: selection.fallback,
        statusReason:
            status.$1 == MutantStatus.compileError ? 'compile error' : null,
        completeKillSet: status.$1 != MutantStatus.killed,
      );
    }
    cache.store(
      mutant,
      result.status,
      selectedHashes[mutant.file]!,
      killedBy: result.killedBy,
      coveredBy: selection.tests,
      // A matrix run stores complete kill sets; a normal run stores
      // its file-set killedBy as incomplete. (For non-Killed statuses
      // the flag is moot: CacheEntry.hasCompleteKillSet treats them
      // as complete by construction.)
      complete: result.completeKillSet,
      statusReason: result.statusReason,
    );
    executedResults[mutant] = result;
    log?.call('  ${mutant.file}:${mutant.line} ${mutant.mutatorName} '
        '${mutant.original} -> ${mutant.replacement}: '
        '${result.status.reportName}'
        '${selection.fallback ? ' (fallback: whole suite)' : ''}'
        '${killMatrix && result.killedBy.isNotEmpty ? ' killedBy: ${result.killedBy.join(', ')}' : ''}');
  }
  await cache.save();

  if (preChecker != null && preChecker.checkedCount > 0) {
    final testRuns =
        executedResults.values.where((r) => !r.prechecked).toList();
    final avgTest = testRuns.isEmpty
        ? 0
        : testRuns.fold<int>(0, (a, r) => a + r.durationMs) / testRuns.length;
    log?.call('pre-check: ${preChecker.checkedCount} mutant(s) checked in '
        '${preChecker.totalCheckMs} ms '
        '(avg ${(preChecker.totalCheckMs / preChecker.checkedCount).toStringAsFixed(1)} ms/mutant'
        '${testRuns.isNotEmpty ? ', avg test run ${avgTest.toStringAsFixed(0)} ms' : ''})');
  }

  final results = <MutantResult>[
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
          prechecked:
              cachedEntries[mutant]!.status == MutantStatus.compileError &&
                  cachedEntries[mutant]!.statusReason != null,
          statusReason: cachedEntries[mutant]!.statusReason,
          completeKillSet: cachedEntries[mutant]!.hasCompleteKillSet,
        )
      else
        executedResults[mutant]!,
  ];

  MatrixSummary? matrixSummary;
  Map<String, Set<String>>? killsByTest;
  if (killMatrix) {
    killsByTest = <String, Set<String>>{};
    final covered = <String>{};
    for (final r in results) {
      covered.addAll(r.coveredBy);
      for (final t in r.killedBy) {
        killsByTest.putIfAbsent(t, () => {}).add(r.mutant.id);
      }
    }
    matrixSummary = computeMatrixSummary(killsByTest, covered);
  }

  return RunSummary(results,
      matrixSummary: matrixSummary, killsByTest: killsByTest);
}

/// Generates mutants for one lib file, preferring the resolved unit
/// (typed mutators) and falling back to syntactic generation when the
/// file cannot be resolved.
Future<List<Mutant>> _generateForFile(
    ResolvedTarget? resolved, String rel, String source) async {
  if (resolved != null) {
    final unit = await resolved.resolvedUnit(rel);
    if (unit != null) {
      return generateMutantsFromResolved(rel, source, unit);
    }
  }
  return generateMutants(rel, source);
}

/// Runs the target's test command in [targetDir] with [testFiles]
/// (empty = whole suite) and returns (exitCode, combined output).
Future<(int, String)> _runTests(
  String targetDir,
  List<String> testFiles, {
  required bool flutter,
}) async {
  final (exe, args) = testCommand(flutter: flutter, testFiles: testFiles);
  final proc = await Process.run(exe, args, workingDirectory: targetDir);
  return (proc.exitCode, '${proc.stdout}\n${proc.stderr}');
}

Future<(MutantStatus, int)> _executeMutant(
  String targetDir,
  Mutant mutant,
  String originalSource,
  TestSelection selection,
  bool flutter,
) async {
  final file = File(p.join(targetDir, mutant.file));
  final sw = Stopwatch()..start();
  try {
    await file.writeAsString(mutant.applyTo(originalSource));
    final (exitCode, output) = await _runTests(
        targetDir, selection.fallback ? const [] : selection.tests,
        flutter: flutter);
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

/// Kill-matrix execution: runs each selected test file separately for
/// [mutant] and records every file that kills it on its own.
Future<MutantResult> _executeMutantMatrix(
  String targetDir,
  Mutant mutant,
  String originalSource,
  TestSelection selection,
  bool flutter,
) async {
  final file = File(p.join(targetDir, mutant.file));
  final sw = Stopwatch()..start();
  final killedBy = <String>[];
  var compileError = false;
  try {
    await file.writeAsString(mutant.applyTo(originalSource));
    for (final testFile in selection.tests) {
      final (exitCode, output) =
          await _runTests(targetDir, [testFile], flutter: flutter);
      if (exitCode == 0) continue;
      if (looksLikeCompileError(output)) {
        compileError = true;
        break;
      }
      killedBy.add(testFile);
    }
  } finally {
    await file.writeAsString(originalSource);
    sw.stop();
  }
  final status = compileError
      ? MutantStatus.compileError
      : killedBy.isNotEmpty
          ? MutantStatus.killed
          : MutantStatus.survived;
  return MutantResult(
    mutant,
    status,
    false,
    sw.elapsedMilliseconds,
    coveredBy: selection.tests,
    killedBy: status == MutantStatus.killed ? killedBy : const [],
    fallback: selection.fallback,
    statusReason: compileError ? 'compile error' : null,
    completeKillSet: true,
  );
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
            if (r.statusReason != null)
              'statusReason': r.statusReason
            else if (r.reused)
              'statusReason': 'reused from cache',
            'coveredBy': r.coveredBy,
            if (r.killedBy.isNotEmpty) 'killedBy': r.killedBy,
          },
      ],
    };
  }
  return {
    'schemaVersion': '2',
    'thresholds': {'high': 80, 'low': 60},
    'framework': {'name': 'dart_mutator', 'version': '0.3.0'},
    'files': files,
    if (summary.matrixSummary != null)
      'killMatrix': summary.matrixSummary!.toJson(),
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
