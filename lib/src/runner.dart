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
import 'schemata.dart';
import 'schemata_session.dart';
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
    this.origin = 'classic',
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

  /// How the verdict was produced: `classic`, `precheck`,
  /// `schemata`, or `weak` (see [CacheEntry.origin]). Final verdicts
  /// are reused across modes.
  final String origin;
}

/// Counters for a `--schemata` run, accumulated by the runner.
class SchemataStats {
  /// Mutants killed directly by a driver run.
  int killedByDriver = 0;

  /// Apparent survivors (all driver runs passed) that were
  /// re-verified with a classic in-place run, per the trust rule.
  int reverified = 0;

  /// Of the re-verified, how many the classic run judged differently
  /// (i.e. not Survived). Expected to be 0 on healthy test suites.
  int flips = 0;

  /// Driver processes run for mutants (excluding compiles and the
  /// per-driver baseline runs), and their total wall time.
  int driverRuns = 0;
  int totalDriverMs = 0;

  /// Total one-time `dart compile jit-snapshot` time.
  int totalCompileMs = 0;

  /// Eligible mutants that still took the classic path (no session,
  /// or a driver was unavailable for one of their test files).
  int classicFallbacks = 0;

  /// At least one driver ran from source because its JIT snapshot
  /// could not be built.
  bool plainFallback = false;
}

/// Counters for a `--weak` run, accumulated by the runner.
class WeakStats {
  /// Probed mutants in files whose dry run succeeded.
  int probed = 0;

  /// Of the probed mutants, how many were reached by at least one
  /// selected test, and how many were infected.
  int reached = 0;
  int infected = 0;

  /// Mutants decided Survived by weak mutation, split by reason.
  int decidedNotInfected = 0;
  int decidedNotReached = 0;

  /// Dry-run driver processes used.
  int dryRuns = 0;

  int get decided => decidedNotInfected + decidedNotReached;
}

class RunSummary {
  RunSummary(this.results,
      {this.matrixSummary, this.killsByTest, this.schemataStats, this.weakStats});
  final List<MutantResult> results;

  /// Schemata counters, present only for `--schemata` runs.
  final SchemataStats? schemataStats;

  /// Weak-mutation counters, present only for `--weak` runs.
  final WeakStats? weakStats;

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

  /// Mutants decided by weak mutation (origin `weak`); they cost no
  /// mutant test run.
  int get weakDecided => results.where((r) => r.origin == 'weak').length;

  /// Mutants a test run was actually spent on. Weak-decided mutants
  /// are excluded (the dry run is not a mutant run); schemata
  /// mutants count, since a driver process ran for each.
  int get executed => results
      .where((r) => !r.reused && !r.prechecked && r.origin != 'weak')
      .length;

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
///
/// With [schemata] (pure Dart VM targets only), eligible mutants of
/// a file are judged by per-mutant driver processes running a
/// once-compiled JIT snapshot of an instrumented file; apparent
/// survivors are re-verified classically (see README). With [weak],
/// a probe dry run decides reached-but-uninfected and unreached
/// probed mutants as Survived without a mutant run.
Future<RunSummary> runMutationTesting(
  String targetDir, {
  String? since,
  bool force = false,
  bool noBaseline = false,
  bool killMatrix = false,
  bool schemata = false,
  bool weak = false,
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
      schemata: schemata,
      weak: weak,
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
  required bool schemata,
  required bool weak,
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
  final schemataStats = SchemataStats();
  final weakStats = WeakStats();
  void slog(String m) => log?.call(m);

  // Schemata and weak mutation are pure-Dart-VM only; Flutter targets
  // keep the classic path. --kill-matrix is rejected together with
  // --schemata by the CLI; guard here too.
  final useSchemata = schemata && !flutter && !killMatrix;
  if (schemata && flutter) {
    log?.call('schemata is VM-only: flutter target uses the classic path');
  }
  if (schemata && killMatrix) {
    log?.call('schemata is not combined with --kill-matrix in this '
        'prototype: using the classic path');
  }
  final useWeak = weak && !flutter;
  if (weak && flutter) {
    log?.call('weak mutation is VM-only: flutter target skips it');
  }

  // Group the mutants to execute by file, in first-appearance order.
  // Per file the phases are: pre-check, weak dry run, schemata
  // session, classic runs — each phase restores the file before the
  // next begins.
  final filesInOrder = <String>[];
  final byFile = <String, List<Mutant>>{};
  for (final m in toExecute) {
    byFile.putIfAbsent(m.file, () {
      filesInOrder.add(m.file);
      return <Mutant>[];
    }).add(m);
  }

  for (final file in filesInOrder) {
    final selection = selections[file]!;
    final source = sources[file]!;
    var pending = byFile[file]!;

    void record(MutantResult result) {
      cache.store(
        result.mutant,
        result.status,
        selectedHashes[file]!,
        killedBy: result.killedBy,
        coveredBy: result.coveredBy,
        // A matrix run stores complete kill sets; a normal run stores
        // its file-set killedBy as incomplete. (For non-Killed
        // statuses the flag is moot: CacheEntry.hasCompleteKillSet
        // treats them as complete by construction.)
        complete: result.completeKillSet,
        statusReason: result.statusReason,
        origin: result.origin,
      );
      executedResults[result.mutant] = result;
      log?.call('  ${result.mutant.file}:${result.mutant.line} '
          '${result.mutant.mutatorName} ${result.mutant.original} -> '
          '${result.mutant.replacement}: ${result.status.reportName}'
          '${result.origin != 'classic' ? ' [${result.origin}]' : ''}'
          '${result.fallback ? ' (fallback: whole suite)' : ''}'
          '${killMatrix && result.killedBy.isNotEmpty ? ' killedBy: ${result.killedBy.join(', ')}' : ''}');
    }

    Future<MutantResult> classicResult(Mutant mutant) async {
      if (killMatrix && !selection.fallback) {
        return _executeMutantMatrix(
            targetDir, mutant, source, selection, flutter);
      }
      final status =
          await _executeMutant(targetDir, mutant, source, selection, flutter);
      return MutantResult(
        mutant,
        status.$1,
        false,
        status.$2,
        coveredBy: selection.tests,
        killedBy:
            status.$1 == MutantStatus.killed ? selection.tests : const [],
        fallback: selection.fallback,
        statusReason:
            status.$1 == MutantStatus.compileError ? 'compile error' : null,
        completeKillSet: status.$1 != MutantStatus.killed,
      );
    }

    // --- Pre-run compile check (batch 2): a mutant that introduces
    // new analyzer errors is a CompileError and costs no test run.
    final afterPrecheck = <Mutant>[];
    for (final mutant in pending) {
      String? error;
      if (preChecker != null) {
        error = await preChecker.check(mutant, source);
      }
      if (error != null) {
        record(MutantResult(
          mutant,
          MutantStatus.compileError,
          false,
          0,
          coveredBy: selection.tests,
          fallback: selection.fallback,
          prechecked: true,
          statusReason: error,
          completeKillSet: true,
          origin: 'precheck',
        ));
        log?.call('    pre-check: $error');
      } else {
        afterPrecheck.add(mutant);
      }
    }
    pending = afterPrecheck;

    // --- Weak mutation: one probe dry run per file decides probed
    // mutants that no selected test infects (or reaches).
    if (useWeak && pending.isNotEmpty) {
      final probed = pending.where(weakEligible).toList();
      if (probed.isNotEmpty) {
        final dry = await runWeakDryRun(
          targetDir: targetDir,
          libFile: file,
          originalSource: source,
          probed: probed,
          testFiles: selection.tests,
          dartExe: Platform.resolvedExecutable,
          log: slog,
        );
        if (dry != null) {
          weakStats.dryRuns += dry.runs;
          weakStats.probed += probed.length;
          final indexOf = <String, int>{
            for (final (i, m) in probed.indexed) m.id: i,
          };
          final remaining = <Mutant>[];
          for (final mutant in pending) {
            final i = indexOf[mutant.id];
            if (i == null) {
              remaining.add(mutant);
              continue;
            }
            final reached = dry.reached.contains(i);
            final infected = dry.infected.contains(i);
            if (reached) weakStats.reached++;
            if (infected) weakStats.infected++;
            switch (weakVerdict(reached: reached, infected: infected)) {
              case WeakVerdict.infected:
                remaining.add(mutant);
              case WeakVerdict.notInfected:
                weakStats.decidedNotInfected++;
                record(MutantResult(
                  mutant,
                  MutantStatus.survived,
                  false,
                  0,
                  coveredBy: selection.tests,
                  fallback: selection.fallback,
                  statusReason: 'weak: not infected',
                  completeKillSet: true,
                  origin: 'weak',
                ));
              case WeakVerdict.notReached:
                weakStats.decidedNotReached++;
                record(MutantResult(
                  mutant,
                  MutantStatus.survived,
                  false,
                  0,
                  coveredBy: selection.tests,
                  fallback: selection.fallback,
                  statusReason: 'weak: not reached',
                  completeKillSet: true,
                  origin: 'weak',
                ));
            }
          }
          pending = remaining;
        }
      }
    }

    // --- Schemata session, then classic runs for the rest. Apparent
    // survivors and driver-less mutants are deferred until after
    // the session closes (classic runs rewrite the file, which must
    // not happen while the instrumented file is in place).
    var classicPending = pending;
    if (useSchemata && pending.isNotEmpty) {
      final eligible = pending
          .where((m) => schemataEligible(m) && !selection.fallback)
          .toList();
      final ineligible =
          pending.where((m) => !eligible.contains(m)).toList();
      if (eligible.isNotEmpty && ineligible.isNotEmpty) {
        log?.call('  $file: ${ineligible.length} mutant(s) are not '
            'schemata-eligible (const context or whole-suite '
            'fallback) and take the classic path');
      }
      SchemataFileSession? session;
      if (eligible.isNotEmpty) {
        if (preChecker == null) {
          log?.call('  $file: schemata skipped (no resolved types: '
              'the instrumented file cannot be safety-checked)');
          schemataStats.classicFallbacks += eligible.length;
        } else {
          session = await SchemataFileSession.prepare(
            targetDir: targetDir,
            libFile: file,
            originalSource: source,
            mutants: eligible,
            packageName: graph.packageName,
            safetyCheck: (newSource) =>
                preChecker.checkSource(file, newSource, source),
            dartExe: Platform.resolvedExecutable,
            log: slog,
          );
          if (session == null) {
            schemataStats.classicFallbacks += eligible.length;
          }
        }
      }
      if (session != null) {
        final toReverify = <(Mutant, int)>[];
        final deferredClassic = <Mutant>[];
        try {
          for (final mutant in eligible) {
            final killingTests = <String>[];
            var compileErrorSeen = false;
            var driverUnavailable = false;
            var timedOut = false;
            var driverMs = 0;
            for (final testFile in selection.tests) {
              final run = await session.runMutant(mutant, testFile);
              if (run == null) {
                driverUnavailable = true;
                break;
              }
              driverMs += run.durationMs;
              if (run.timedOut) {
                timedOut = true;
                killingTests.add(testFile);
                break;
              }
              if (run.exitCode != 0) {
                if (looksLikeCompileError(run.output)) {
                  compileErrorSeen = true;
                  break;
                }
                killingTests.add(testFile);
              }
            }
            if (driverUnavailable) {
              deferredClassic.add(mutant);
              schemataStats.classicFallbacks++;
            } else if (compileErrorSeen) {
              record(MutantResult(
                mutant,
                MutantStatus.compileError,
                false,
                driverMs,
                coveredBy: selection.tests,
                fallback: selection.fallback,
                statusReason:
                    'schemata: driver run reported a compile error',
                completeKillSet: true,
                origin: 'schemata',
              ));
            } else if (killingTests.isNotEmpty) {
              schemataStats.killedByDriver++;
              record(MutantResult(
                mutant,
                MutantStatus.killed,
                false,
                driverMs,
                coveredBy: selection.tests,
                killedBy: killingTests,
                fallback: selection.fallback,
                statusReason: timedOut
                    ? 'schemata: driver run timed out (treated as killed)'
                    : null,
                completeKillSet: true,
                origin: 'schemata',
              ));
            } else {
              // Trust rule: a passing driver run is NOT trusted as
              // Survived; re-verify classically after the session.
              toReverify.add((mutant, driverMs));
            }
          }
        } finally {
          schemataStats.driverRuns += session.driverRuns;
          schemataStats.totalDriverMs += session.totalDriverMs;
          schemataStats.totalCompileMs += session.totalCompileMs;
          schemataStats.plainFallback =
              schemataStats.plainFallback || session.usedPlainFallback;
          await session.close();
        }
        for (final (mutant, driverMs) in toReverify) {
          schemataStats.reverified++;
          final classic = await classicResult(mutant);
          if (classic.status != MutantStatus.survived) {
            schemataStats.flips++;
          }
          record(MutantResult(
            mutant,
            classic.status,
            false,
            driverMs + classic.durationMs,
            coveredBy: classic.coveredBy,
            killedBy: classic.killedBy,
            fallback: classic.fallback,
            statusReason: classic.statusReason,
            completeKillSet: classic.completeKillSet,
            origin: 'schemata',
          ));
        }
        classicPending = [...ineligible, ...deferredClassic];
      } else {
        classicPending = pending;
      }
    }
    for (final mutant in classicPending) {
      record(await classicResult(mutant));
    }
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
          origin: cachedEntries[mutant]!.origin,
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

  return RunSummary(
    results,
    matrixSummary: matrixSummary,
    killsByTest: killsByTest,
    schemataStats: schemata ? schemataStats : null,
    weakStats: weak ? weakStats : null,
  );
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
            if (r.origin != 'classic') 'origin': r.origin,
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
