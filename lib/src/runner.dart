import 'dart:io';

import 'package:analyzer/dart/analysis/results.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/source/line_info.dart';
import 'package:path/path.dart' as p;

import 'accept.dart';
import 'aggregation.dart';
import 'cache.dart';
import 'coverage.dart';
import 'differ.dart';
import 'gate.dart';
import 'generator.dart';
import 'graph.dart';
import 'matrix.dart';
import 'mutant.dart';
import 'plugin.dart';
import 'pool.dart';
import 'resolver.dart';
import 'schemata.dart';
import 'session_guard.dart';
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
    this.coveredByCases = const [],
    this.killedByCases = const [],
    this.caseGranular = false,
    this.coveringSetHash,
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
  /// `schemata`, `weak`, `coverage`, or `equivalent` (batch 11:
  /// proven equivalent at generation time, never executed; see
  /// [Mutant.equivalentReason]). Final verdicts are reused across
  /// modes.
  final String origin;

  /// Case-level covering set (batch 4): the test cases that reach
  /// this mutant, across its selected files. Only for
  /// [caseGranular] results; [coveredBy] (files) is always present.
  final List<TestCaseRef> coveredByCases;

  /// Case-level killers: the single killing case in kill-fast mode,
  /// the complete set in `--kill-matrix` mode.
  final List<TestCaseRef> killedByCases;

  /// Whether this verdict was produced (or reused) at case
  /// granularity under `--coverage`.
  final bool caseGranular;

  /// Hash of the covering unit set for case-granular verdicts;
  /// keys Survived reuse (see [CacheEntry.coveringSetHash]).
  final String? coveringSetHash;

  /// Accept-list overlay (batch 10): when this mutant's id is in
  /// the target's ledger, the runner sets [acceptedReason] and
  /// [verdictStatus] (the verdict the run actually produced) and
  /// rewrites [status] to [MutantStatus.ignored] for reporting and
  /// scoring. The verdict cache always stores the real verdict —
  /// the overlay is applied to the in-memory results only, after
  /// the cache has been saved.
  String? acceptedReason;
  MutantStatus? verdictStatus;

  /// Whether the accept-list overlay applies to this result.
  bool get accepted => acceptedReason != null;

  /// The status that decides survivor listings: the real verdict
  /// for an accepted mutant, [status] otherwise.
  MutantStatus get effectiveStatus => verdictStatus ?? status;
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

/// One mutant's schemata-driver evaluation (batch 8): the raw
/// outcome of running the mutant's selected test files through the
/// session's drivers, before any verdict is recorded. Evaluations
/// may run concurrently under `--jobs`; the runner records
/// verdicts sequentially from these outcomes, in mutant order.
class _SchemataEvaluation {
  _SchemataEvaluation({
    required this.driverMs,
    required this.killingTests,
    required this.compileError,
    required this.driverUnavailable,
    required this.timedOut,
  });

  /// Total wall time of the mutant's driver runs.
  final int driverMs;

  /// Selected test files whose driver run failed (or timed out).
  final List<String> killingTests;

  /// A driver run reported a compile error.
  final bool compileError;

  /// No trustworthy driver exists for one of the selected test
  /// files: the mutant takes the classic path instead.
  final bool driverUnavailable;

  /// A driver run timed out (that run counts as killing).
  final bool timedOut;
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

/// Counters for a `--coverage` run, accumulated by the runner.
class CoverageStats {
  /// Selected test files whose cases were enumerated (once per
  /// file, however many lib files select it), and their case count.
  int filesEnumerated = 0;
  int casesEnumerated = 0;

  /// Selected test files that fell back to file-level behaviour
  /// (enumeration or collection failure).
  int fallbackFiles = 0;

  /// `dart test` case runs spent collecting coverage (one per
  /// enumerated case per (lib file, test file) pair that needed
  /// fresh data).
  int collectionRuns = 0;

  /// Mutants judged at case granularity (case runs, or decided
  /// not-reached).
  int mutantsWithCaseCoverage = 0;

  /// Mutants decided Survived without a run because no covering
  /// case reaches them.
  int notReachedSkips = 0;

  /// Judging runs at case granularity: single-case runs, and
  /// whole-file units mixed into case plans (fallback files).
  int caseRuns = 0;
  int fileUnitRuns = 0;

  /// Accounting for "runs saved": without `--coverage`, judging the
  /// case-granular mutants would have cost one file-run per
  /// selected test file per mutant ([classicFileRuns]); with it,
  /// judging cost [caseRuns] + [fileUnitRuns]. Saved is the
  /// difference (negative when case runs outnumber the files they
  /// replace — possible on small suites; reported honestly).
  int classicFileRuns = 0;
  int get actualRuns => caseRuns + fileUnitRuns;
  int get savedRuns => classicFileRuns - actualRuns;
}

class RunSummary {
  RunSummary(this.results,
      {this.matrixSummary,
      this.killsByTest,
      this.schemataStats,
      this.weakStats,
      this.coverageStats,
      this.caseMatrixSummary,
      this.caseKillsByTest,
      this.staleAcceptances = const []});
  final List<MutantResult> results;

  /// Ledger entries whose mutant id was not among the mutants
  /// this run generated (batch 10). Only computed for runs that
  /// cover the whole target (no `--since` filter): a subset run
  /// cannot judge an entry stale. Reported as a warning, never a
  /// failure, so users can prune dead entries.
  final List<AcceptedEntry> staleAcceptances;

  /// Schemata counters, present only for `--schemata` runs.
  final SchemataStats? schemataStats;

  /// Weak-mutation counters, present only for `--weak` runs.
  final WeakStats? weakStats;

  /// Coverage counters, present only for `--coverage` runs.
  final CoverageStats? coverageStats;

  /// Kill-matrix summary, present only for `--kill-matrix` runs.
  final MatrixSummary? matrixSummary;

  /// Test file -> mutant ids it killed (matrix runs only).
  final Map<String, Set<String>>? killsByTest;

  /// Case-level kill-matrix summary (`--kill-matrix --coverage`):
  /// detects-nothing / subsumed / duplicates over test *cases*.
  final MatrixSummary? caseMatrixSummary;

  /// Test case key (`file::name`) -> mutant ids it killed.
  final Map<String, Set<String>>? caseKillsByTest;

  int get total => results.length;
  int get killed =>
      results.where((r) => r.status == MutantStatus.killed).length;
  int get survived =>
      results.where((r) => r.status == MutantStatus.survived).length;
  int get compileError =>
      results.where((r) => r.status == MutantStatus.compileError).length;

  /// Mutants reported as Ignored by the accept-list overlay
  /// (batch 10): excluded from the score and the threshold gate.
  int get ignored =>
      results.where((r) => r.status == MutantStatus.ignored).length;
  int get reused => results.where((r) => r.reused).length;

  /// Mutants whose verdict came from the pre-run compile check; they
  /// cost no test run and do not count as executed.
  int get prechecked => results.where((r) => r.prechecked).length;

  /// Mutants decided by weak mutation (origin `weak`); they cost no
  /// mutant test run.
  int get weakDecided => results.where((r) => r.origin == 'weak').length;

  /// Mutants decided by case coverage without a run (origin
  /// `coverage`: no covering case reaches them).
  int get coverageDecided =>
      results.where((r) => r.origin == 'coverage').length;

  /// Mutants classified Ignored because resolved types proved
  /// them equivalent (origin `equivalent`, batch 11): never
  /// executed, never cached, excluded from the score.
  int get equivalentIgnored =>
      results.where((r) => r.origin == 'equivalent').length;

  /// Survivors of the removal mutators (`StatementRemoval`,
  /// `CallRemoval`): code the whole test suite passes without —
  /// the "possibly unnecessary code" list (batch 11). Accepted
  /// removal survivors count too (their underlying verdict is
  /// Survived); they stay marked as accepted in the listing.
  List<MutantResult> get removalSurvivors => results
      .where((r) =>
          r.effectiveStatus == MutantStatus.survived &&
          (r.mutant.mutatorName == 'StatementRemoval' ||
              r.mutant.mutatorName == 'CallRemoval'))
      .toList();

  /// Mutants a test run was actually spent on. Weak- and
  /// coverage-decided mutants are excluded (their dry/collection
  /// runs are not mutant runs), as are equivalence-proven mutants
  /// (no run at all); schemata mutants count, since a driver
  /// process ran for each.
  int get executed => results
      .where((r) =>
          !r.reused &&
          !r.prechecked &&
          r.origin != 'weak' &&
          r.origin != 'coverage' &&
          r.origin != 'equivalent')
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
///
/// With [coverage] (batch 4, VM targets only), probe-eligible
/// mutants get per-test-case coverage: a per-case probe collection
/// learns which cases reach each mutant, mutants no case reaches
/// are decided Survived without a run, and the rest are judged by
/// running only their covering cases (kill-fast, or per-case matrix
/// runs with [killMatrix]). Under [schemata], coverage contributes
/// only the not-reached decision; case-level judging is skipped.
///
/// [plugins] (batch 5) are custom-mutator plugins composed in by the
/// caller (see plugin.dart): each one proposes extra mutants per
/// lib file, which then flow through every phase above unchanged.
///
/// With [jobs] > 1 (batch 8), the two phases that never rewrite
/// sources — schemata driver evaluation and per-case coverage
/// collection — run up to [jobs] subprocesses concurrently.
/// Classic in-place runs (including schemata survivor
/// re-verification and case-level judging) always stay serial.
/// Outcomes are assembled and recorded in mutant order, so
/// verdicts, reports and cache contents do not depend on [jobs].
///
/// With [testOptimization] (batch 9, the default), classic test
/// invocations — mutant runs, the baseline, and schemata survivor
/// re-verification — aggregate the selected test files into one
/// generated suite (see aggregation.dart) so the runner compiles
/// them once per run instead of once per file. It is disabled
/// for [killMatrix] runs regardless of this flag.
///
/// Batch 11: mutants the generator proved equivalent from
/// resolved types ([Mutant.equivalentReason]) are classified
/// Ignored before anything runs — they take no baseline, no test
/// run and no cache entry. The removal mutators
/// (`StatementRemoval`, `CallRemoval`) are statement-level sites:
/// they are judged by the classic path in every mode (never by
/// schemata drivers or coverage probes, which only represent
/// expression sites).
Future<RunSummary> runMutationTesting(
  String targetDir, {
  String? since,
  bool force = false,
  bool noBaseline = false,
  bool killMatrix = false,
  bool schemata = false,
  bool weak = false,
  bool coverage = false,
  int jobs = 1,
  bool testOptimization = true,
  List<MutatorPlugin> plugins = const [],
  void Function(String message)? log,
}) async {
  // Kill-residue protection (batch 6): claim the target before
  // anything reads or rewrites it. A leftover session marker from
  // a killed run is recovered (its files restored) here; a live
  // owner's marker throws ConcurrentSessionException.
  final guard = await SessionGuard.begin(
    targetDir,
    warn: (m) => log?.call(m),
  );
  try {
    return await _runGuarded(
      targetDir,
      since: since,
      force: force,
      noBaseline: noBaseline,
      killMatrix: killMatrix,
      schemata: schemata,
      weak: weak,
      coverage: coverage,
      jobs: jobs,
      testOptimization: testOptimization,
      plugins: plugins,
      log: log,
    );
  } finally {
    await guard.end();
  }
}

Future<RunSummary> _runGuarded(
  String targetDir, {
  String? since,
  bool force = false,
  bool noBaseline = false,
  bool killMatrix = false,
  bool schemata = false,
  bool weak = false,
  bool coverage = false,
  int jobs = 1,
  bool testOptimization = true,
  List<MutatorPlugin> plugins = const [],
  void Function(String message)? log,
}) async {
  final libFiles = await discoverLibFiles(targetDir);
  final flutter = await isFlutterTarget(targetDir);
  if (flutter) {
    log?.call('flutter target detected: using `flutter test`');
  }
  // Test optimization (batch 9): one aggregator per run, created
  // (and its leftover check done) before the import graph is
  // built, so a generated entrypoint can never be mistaken for a
  // user test file. Kill-matrix runs get none: their per-file
  // killedBy attribution needs per-file invocations.
  final aggregator = testOptimization && !killMatrix
      ? TestAggregator(targetDir: targetDir, flutter: flutter, log: log)
      : null;
  if (testOptimization && killMatrix) {
    log?.call('test optimization is disabled for --kill-matrix '
        'runs (per-file killedBy attribution)');
  }
  if (aggregator != null) {
    await aggregator.prepare();
    if (aggregator.enabled) {
      log?.call('test optimization: selected test files are '
          'aggregated into $aggregatedEntrypointPath (disable '
          'with --no-test-optimization)');
    }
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
      aggregator: aggregator,
      since: since,
      force: force,
      noBaseline: noBaseline,
      killMatrix: killMatrix,
      schemata: schemata,
      weak: weak,
      coverage: coverage,
      jobs: jobs,
      plugins: plugins,
      log: log,
    );
  } finally {
    await aggregator?.dispose();
    resolved?.dispose();
  }
}

Future<RunSummary> _run(
  String targetDir, {
  required List<String> libFiles,
  required bool flutter,
  required ResolvedTarget? resolved,
  required TestAggregator? aggregator,
  required String? since,
  required bool force,
  required bool noBaseline,
  required bool killMatrix,
  required bool schemata,
  required bool weak,
  required bool coverage,
  required int jobs,
  required List<MutatorPlugin> plugins,
  required void Function(String message)? log,
}) async {
  final cache = await ResultCache.load(targetDir, log: log);
  // Accept list (batch 10): loaded once per run; applied as a
  // report-time overlay after all verdicts are in (see below).
  final ledger = await AcceptLedger.load(targetDir);
  final graph = await buildImportGraph(targetDir);
  final diff = since == null ? null : await gitDiffSince(targetDir, since);
  final preChecker = resolved == null ? null : PreChecker(resolved);

  // Generate, then (in --since mode) keep only mutants in changed ranges
  // of changed lib files. Out-of-diff mutants are excluded entirely
  // (mutator reports them as Pending; dart_mutator omits them).
  final all = <Mutant>[];
  final sources = <String, String>{};
  for (final rel in libFiles) {
    final source = await File(p.join(targetDir, rel)).readAsString();
    sources[rel] = source;
    var mutants = await _generateForFile(
        resolved, rel, source, plugins, graph.packageName, log);
    if (diff != null) {
      mutants = mutants.where((m) => inDiff(diff, m.file, m.line)).toList();
    }
    all.addAll(mutants);
  }
  if (resolved != null && resolved.resolutionBroken) {
    log?.call('warning: analyzer resolution failed partway (the '
        'target likely uses language features newer than the '
        'pinned analyzer supports); affected '
        'files fell back to syntactic generation, and the pre-run '
        'compile check is disabled from that point');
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

  // Case coverage (batch 4) is pure-Dart-VM only, like schemata and
  // weak mutation; Flutter targets keep file-level behaviour.
  final useCoverage = coverage && !flutter;
  if (coverage && flutter) {
    log?.call('case coverage is VM-only: flutter target keeps '
        'file-level behaviour');
  }

  // Static case enumeration and content hashes for every selected
  // test file: needed at split time to validate case-granular
  // Survived entries against their covering set, and again in the
  // per-file coverage phase.
  final enumerations = <String, CaseEnumeration>{};
  final testContentHashes = <String, String>{};
  if (useCoverage) {
    final testFiles = <String>{
      for (final s in selections.values) ...s.tests,
    };
    for (final testFile in testFiles) {
      final content = await File(p.join(targetDir, testFile)).readAsString();
      testContentHashes[testFile] = sha256Hex(content);
      enumerations[testFile] = enumerateTestCases(testFile, content);
    }
  }

  /// Coverage data usable for [mutant] in [testFile] from the cache
  /// (null when absent or stale). Fallback entries are usable on
  /// their test hash alone; data entries must also match the
  /// mutant's enclosing-function hash.
  FileCoverage? cachedCoverageFor(Mutant mutant, String testFile) {
    if (force) return null;
    final entry =
        cache.coverage[ResultCache.coverageKey(mutant.file, testFile)];
    if (entry == null) return null;
    if (entry.testHash != testContentHashes[testFile]) return null;
    if (entry.fallback) return entry;
    return entry.validFor(mutant, testContentHashes[testFile]!) ? entry : null;
  }

  /// The mutant's current covering-set hash, from cached coverage
  /// alone; null when it cannot be determined (coverage off, mutant
  /// not coverage-eligible, whole-suite fallback selection, or a
  /// selected file without usable data). Null means "no constraint"
  /// for cache reuse (see [ResultCache.reusableFor]).
  String? expectedCoveringHash(Mutant mutant) {
    if (!useCoverage || !coverageEligible(mutant)) return null;
    final selection = selections[mutant.file]!;
    if (selection.fallback) return null;
    final plan = buildCoveragePlan(mutant, selection.tests, {
      for (final t in selection.tests) t: cachedCoverageFor(mutant, t),
    });
    return plan?.coveringSetHash;
  }

  // Split into reused vs to-execute first, so the baseline decision
  // knows whether any test will run at all. A kill-matrix run does not
  // reuse Killed entries with an incomplete kill set.
  //
  // Equivalence-proven mutants (batch 11) are split out before the
  // cache is consulted: their Ignored classification is re-derived
  // from the resolved types on every run, never stored in or read
  // from the verdict cache, and they cost no baseline or test run.
  final cachedEntries = <Mutant, CacheEntry>{};
  final equivalentResults = <Mutant, MutantResult>{};
  final toExecute = <Mutant>[];
  for (final mutant in all) {
    if (mutant.equivalentReason != null) {
      equivalentResults[mutant] = MutantResult(
        mutant,
        MutantStatus.ignored,
        false,
        0,
        coveredBy: selections[mutant.file]!.tests,
        fallback: selections[mutant.file]!.fallback,
        statusReason: mutant.equivalentReason,
        completeKillSet: true,
        origin: 'equivalent',
      );
      continue;
    }
    final cached = cache.reusableFor(
      mutant,
      selectedHashes[mutant.file]!,
      force: force,
      requireComplete: killMatrix,
      coveringSetHash: expectedCoveringHash(mutant),
    );
    if (cached != null) {
      cachedEntries[mutant] = cached;
    } else {
      toExecute.add(mutant);
    }
  }
  if (equivalentResults.isNotEmpty) {
    log?.call('${equivalentResults.length} mutant(s) proven '
        'equivalent by resolved types: reported as Ignored, '
        'not executed');
  }

  /// One classic test invocation over [testFiles] (or the whole
  /// suite when [wholeSuite]): with test optimization, the files
  /// go through the aggregator — a whole-suite invocation then
  /// names every test file explicitly (the same suite, aggregated)
  /// instead of passing no paths at all.
  Future<(int, String)> runClassicTests(
    List<String> testFiles, {
    required bool wholeSuite,
  }) async {
    if (aggregator == null) {
      return _runTests(targetDir, wholeSuite ? const [] : testFiles,
          flutter: flutter);
    }
    final paths = await aggregator
        .suitePathsFor(wholeSuite ? graph.testFiles : testFiles);
    return _runTests(targetDir, paths, flutter: flutter);
  }

  if (shouldRunBaseline(
      noBaseline: noBaseline, mutantsToExecute: toExecute.length)) {
    final anyFallback = toExecute.any((m) => selections[m.file]!.fallback);
    final baselineTests = <String>{
      if (!anyFallback)
        for (final m in toExecute) ...selections[m.file]!.tests,
    }.toList()
      ..sort();
    log?.call(anyFallback
        ? 'baseline: running whole test suite on unmutated code'
        : 'baseline: running ${baselineTests.length} selected '
            'test file(s) on unmutated code');
    final baseline =
        await runClassicTests(baselineTests, wholeSuite: anyFallback);
    if (baseline.$1 != 0) {
      throw BaselineFailure(baseline.$2);
    }
    log?.call('baseline: passed');
  }

  final executedResults = <Mutant, MutantResult>{};
  final schemataStats = SchemataStats();
  final weakStats = WeakStats();
  final coverageStats = CoverageStats();
  final countedEnumFiles = <String>{};
  void slog(String m) => log?.call(m);

  // Schemata and weak mutation are pure-Dart-VM only; Flutter targets
  // keep the classic path. --kill-matrix is rejected together with
  // --schemata by the CLI; guard here too.
  final useSchemata = schemata && !flutter && !killMatrix;
  if (schemata && flutter) {
    log?.call('schemata is VM-only: flutter target uses the classic path');
  }
  if (schemata && killMatrix) {
    log?.call('schemata is not combined with --kill-matrix: '
        'using the classic path');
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

    // Covering plans for this file's mutants, filled by the coverage
    // phase (after pre-check and weak) and consulted by classicResult.
    final plans = <String, CoveragePlan>{};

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
        coveredByCases: result.coveredByCases,
        killedByCases: result.killedByCases,
        coveringSetHash: result.coveringSetHash,
      );
      executedResults[result.mutant] = result;
      // Batch 10: persist verdicts incrementally (throttled,
      // atomic), so a run killed from here on loses only the last
      // couple of seconds of verdicts, not everything it computed.
      // record() is the runner's only sequential store point, so
      // checkpoint saves never race (see ResultCache).
      cache.checkpoint(
          onError: (m) => log?.call('  cache checkpoint failed: $m'));
      log?.call('  ${result.mutant.file}:${result.mutant.line} '
          '${result.mutant.mutatorName} ${result.mutant.original} -> '
          '${result.mutant.replacement}: ${result.status.reportName}'
          '${result.origin != 'classic' ? ' [${result.origin}]' : ''}'
          '${result.fallback ? ' (fallback: whole suite)' : ''}'
          '${killMatrix && result.killedBy.isNotEmpty ? ' killedBy: ${result.killedBy.join(', ')}' : ''}');
    }

    Future<MutantResult> classicResult(Mutant mutant) async {
      // Batch 4: a covering plan replaces whole-file runs with
      // per-case runs. A null return from the case executors means a
      // covering case matched no test at runtime (the enumeration
      // lied): drop the plan and judge the mutant at file level.
      final plan = plans[mutant.id];
      if (plan != null) {
        final result = killMatrix
            ? await _executeMutantCasesMatrix(
                targetDir, mutant, source, selection, plan, coverageStats)
            : await _executeMutantCases(
                targetDir, mutant, source, selection, plan, coverageStats);
        if (result != null) {
          coverageStats.mutantsWithCaseCoverage++;
          coverageStats.classicFileRuns += selection.tests.length;
          return result;
        }
        log?.call('  ${mutant.file}:${mutant.line}: case-level '
            'judging abandoned (a covering case matched no test); '
            'falling back to file-level runs');
        plans.remove(mutant.id);
      }
      if (killMatrix && !selection.fallback) {
        return _executeMutantMatrix(
            targetDir, mutant, source, selection, flutter);
      }
      final status = await _executeMutant(
          targetDir, mutant, source, selection, flutter,
          aggregator: aggregator);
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

    // --- Case coverage (batch 4): per-case reach for this file's
    // probed mutants, cached per (lib file, test file). Mutants no
    // covering case reaches are decided Survived here; the rest get
    // a covering plan that classicResult judges by case runs.
    //
    // Precedence with weak mutation is structural: the weak phase
    // above already removed every mutant it decided, so a coverage
    // not-reached verdict can only fire for mutants weak left
    // pending — and weak only leaves *infected* (hence reached)
    // probed mutants pending. With --weak on, not-reached decisions
    // therefore always carry the weak reason, never this one.
    //
    // Under --schemata, coverage contributes only the not-reached
    // decision: no plans are built, and schemata judging (driver
    // runs over whole test files, classic re-verification) proceeds
    // exactly as without --coverage.
    if (useCoverage && pending.isNotEmpty && !selection.fallback) {
      // Mutants without a probe point (anything that is not a
      // side-effect-free binary-expression site — the removal
      // mutators, return-value and method-swap mutants among
      // them) cannot be collected or judged per case; they keep
      // the classic file-level path below, exactly like every
      // other non-probed mutant.
      final notProbed = pending.where((m) => !coverageEligible(m)).length;
      if (notProbed > 0) {
        log?.call('  $file: $notProbed mutant(s) have no coverage '
            'probe point and are judged at file level');
      }
      // Equivalence-proven mutants are excluded from the probe
      // set even though they are coverage-eligible by shape: they
      // are classified without execution, and probing one would
      // evaluate its replacement during collection (a getter's
      // side effects would run an extra time) and write its id
      // into the coverage cache for a mutant that is never judged.
      final probedAll = all
          .where((m) =>
              m.file == file &&
              coverageEligible(m) &&
              m.equivalentReason == null)
          .toList();
      if (probedAll.isNotEmpty) {
        final fresh = <String, FileCoverage>{};
        final needCollection = <String>[];
        for (final testFile in selection.tests) {
          final enumeration = enumerations[testFile]!;
          if (countedEnumFiles.add(testFile)) {
            if (enumeration.fallback) {
              coverageStats.fallbackFiles++;
            } else {
              coverageStats.filesEnumerated++;
              coverageStats.casesEnumerated += enumeration.cases.length;
            }
          }
          if (enumeration.fallback) {
            final marker = FileCoverage(
              testHash: testContentHashes[testFile]!,
              fallback: true,
              cases: const [],
              functionHashes: const {},
              reachedByCase: const {},
            );
            fresh[testFile] = marker;
            cache.coverage[ResultCache.coverageKey(file, testFile)] =
                marker;
            continue;
          }
          // Collection is needed when any probed mutant of this
          // file lacks usable cached coverage for this test file.
          if (probedAll.any((m) => cachedCoverageFor(m, testFile) == null)) {
            needCollection.add(testFile);
          }
        }
        if (needCollection.isNotEmpty) {
          final collected = await collectCaseCoverage(
            targetDir: targetDir,
            libFile: file,
            originalSource: source,
            probed: probedAll,
            testCases: {
              for (final t in needCollection) t: enumerations[t]!.cases,
            },
            dartExe: Platform.resolvedExecutable,
            log: slog,
            jobs: jobs,
          );
          coverageStats.collectionRuns += collected.runs;
          for (final testFile in needCollection) {
            final perCase = collected.byFile[testFile];
            if (perCase == null) continue; // failed: no data, no cache
            final entry = FileCoverage(
              testHash: testContentHashes[testFile]!,
              fallback: false,
              cases: enumerations[testFile]!.cases,
              functionHashes: {
                for (final m in probedAll) m.id: m.functionHash,
              },
              reachedByCase: {
                for (final e in perCase.entries)
                  e.key: [
                    for (final i in e.value.toList()..sort())
                      probedAll[i].id,
                  ],
              },
            );
            cache.coverage[ResultCache.coverageKey(file, testFile)] =
                entry;
            fresh[testFile] = entry;
            log?.call('  $file / $testFile: case coverage collected '
                '(${entry.cases.length} case(s), '
                '${collected.runs} collection run(s) total)');
          }
        }
        FileCoverage? usableFor(Mutant m, String testFile) =>
            fresh[testFile] ?? cachedCoverageFor(m, testFile);
        final remaining = <Mutant>[];
        for (final mutant in pending) {
          if (!coverageEligible(mutant)) {
            remaining.add(mutant);
            continue;
          }
          final plan = buildCoveragePlan(mutant, selection.tests, {
            for (final t in selection.tests) t: usableFor(mutant, t),
          });
          if (plan == null) {
            remaining.add(mutant);
            continue;
          }
          if (plan.notReached) {
            coverageStats.notReachedSkips++;
            coverageStats.mutantsWithCaseCoverage++;
            coverageStats.classicFileRuns += selection.tests.length;
            record(MutantResult(
              mutant,
              MutantStatus.survived,
              false,
              0,
              coveredBy: selection.tests,
              fallback: selection.fallback,
              statusReason: 'coverage: not reached',
              completeKillSet: true,
              origin: 'coverage',
              caseGranular: true,
              coveringSetHash: plan.coveringSetHash,
            ));
            continue;
          }
          if (useSchemata || plan.units.every((u) => !u.isCase)) {
            // Schemata ignores case granularity beyond not-reached;
            // a plan of whole-file units only (every selected file
            // fell back) adds nothing over the classic path.
            remaining.add(mutant);
            continue;
          }
          plans[mutant.id] = plan;
          remaining.add(mutant);
        }
        pending = remaining;
      }
    } else if (useCoverage && selection.fallback && pending.isNotEmpty) {
      log?.call('  $file: case coverage skipped (whole-suite '
          'fallback selection)');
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
            'schemata-eligible (const context, statement-level '
            'removal site, or whole-suite fallback) and take the '
            'classic path');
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
        final activeSession = session;
        final toReverify = <(Mutant, int)>[];
        final deferredClassic = <Mutant>[];
        try {
          // Batch 8: evaluations run through the bounded pool —
          // with --jobs > 1, up to [jobs] mutants are evaluated
          // concurrently. One evaluation is a queue of driver
          // processes for a single mutant (its selected test files
          // in order, with the serial loop's early exits), and
          // driver processes only ever read the instrumented file,
          // so evaluations cannot interfere; driver builds are
          // memoised per test file inside the session. Recording
          // below walks the outcomes in the original mutant order,
          // never in completion order.
          Future<_SchemataEvaluation> evaluate(Mutant mutant) async {
            final killingTests = <String>[];
            var compileErrorSeen = false;
            var driverUnavailable = false;
            var timedOut = false;
            var driverMs = 0;
            for (final testFile in selection.tests) {
              final run = await activeSession.runMutant(mutant, testFile);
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
            return _SchemataEvaluation(
              driverMs: driverMs,
              killingTests: killingTests,
              compileError: compileErrorSeen,
              driverUnavailable: driverUnavailable,
              timedOut: timedOut,
            );
          }

          final evaluations = await runPooled(
            eligible.length,
            (i) => evaluate(eligible[i]),
            limit: jobs,
          );
          for (final (i, evaluation) in evaluations.indexed) {
            final mutant = eligible[i];
            final driverMs = evaluation.driverMs;
            if (evaluation.driverUnavailable) {
              deferredClassic.add(mutant);
              schemataStats.classicFallbacks++;
            } else if (evaluation.compileError) {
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
            } else if (evaluation.killingTests.isNotEmpty) {
              schemataStats.killedByDriver++;
              record(MutantResult(
                mutant,
                MutantStatus.killed,
                false,
                driverMs,
                coveredBy: selection.tests,
                killedBy: evaluation.killingTests,
                fallback: selection.fallback,
                statusReason: evaluation.timedOut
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
          coveredByCases: cachedEntries[mutant]!.coveredByCases,
          killedByCases: cachedEntries[mutant]!.killedByCases,
          caseGranular: cachedEntries[mutant]!.caseGranular,
          coveringSetHash: cachedEntries[mutant]!.coveringSetHash,
        )
      else if (equivalentResults.containsKey(mutant))
        equivalentResults[mutant]!
      else
        executedResults[mutant]!,
  ];

  // Accept-list overlay (batch 10): accepted mutants keep the
  // verdict they executed (or reused) — the cache above already
  // stored it — but are reported as Ignored with their ledger
  // reason and drop out of the score and the threshold gate.
  // Because this is applied to the finished results only, editing
  // the ledger never invalidates a cached verdict.
  var staleAcceptances = const <AcceptedEntry>[];
  if (ledger.isNotEmpty) {
    for (final r in results) {
      // Equivalence-proven mutants are already Ignored on their
      // own proof; the accept overlay does not rewrite them (their
      // status reason stays the proof, not a ledger reason).
      if (r.status == MutantStatus.ignored) continue;
      final entry = ledger[r.mutant.id];
      if (entry != null) {
        r.verdictStatus = r.status;
        r.status = MutantStatus.ignored;
        r.acceptedReason = entry.reason;
      }
    }
    if (since == null) {
      // A whole-target run can judge staleness: any ledger id it
      // did not generate belongs to a mutant that no longer
      // exists. A --since run sees only a subset and skips this.
      final generated = all.map((m) => m.id).toSet();
      staleAcceptances = [
        for (final e in ledger.entries)
          if (!generated.contains(e.id)) e,
      ];
    }
  }

  MatrixSummary? matrixSummary;
  Map<String, Set<String>>? killsByTest;
  MatrixSummary? caseMatrixSummary;
  Map<String, Set<String>>? caseKillsByTest;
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
    // Case-level matrix over the case-granular results: the same
    // pure computation, keyed by test case (`file::name`) instead of
    // test file.
    final caseCovered = <String>{};
    caseKillsByTest = <String, Set<String>>{};
    for (final r in results) {
      if (!r.caseGranular) continue;
      for (final c in r.coveredByCases) {
        caseCovered.add(c.key);
      }
      for (final c in r.killedByCases) {
        caseKillsByTest.putIfAbsent(c.key, () => {}).add(r.mutant.id);
      }
    }
    if (caseCovered.isNotEmpty) {
      caseMatrixSummary = computeMatrixSummary(caseKillsByTest, caseCovered);
    }
  }

  return RunSummary(
    results,
    matrixSummary: matrixSummary,
    killsByTest: killsByTest,
    schemataStats: schemata ? schemataStats : null,
    weakStats: weak ? weakStats : null,
    coverageStats: useCoverage ? coverageStats : null,
    caseMatrixSummary: caseMatrixSummary,
    caseKillsByTest: caseKillsByTest,
    staleAcceptances: staleAcceptances,
  );
}

/// Generates every mutant of [targetDir] without executing
/// anything (no baseline, no test runs, no cache writes). Used by
/// the `accept` subcommand to validate that a mutant id exists
/// before recording it in the ledger. Generation mirrors a real
/// run's: resolved types when available, syntactic fallback
/// otherwise, plus any composed [plugins].
Future<List<Mutant>> generateTargetMutants(
  String targetDir, {
  List<MutatorPlugin> plugins = const [],
  void Function(String message)? log,
}) async {
  final libFiles = await discoverLibFiles(targetDir);
  final graph = await buildImportGraph(targetDir);
  ResolvedTarget? resolved;
  if (libFiles.isNotEmpty) {
    resolved =
        await ResolvedTarget.tryCreate(targetDir, probeFile: libFiles.first);
  }
  try {
    final all = <Mutant>[];
    for (final rel in libFiles) {
      final source = await File(p.join(targetDir, rel)).readAsString();
      all.addAll(await _generateForFile(
          resolved, rel, source, plugins, graph.packageName, log));
    }
    return all;
  } finally {
    resolved?.dispose();
  }
}

/// Generates mutants for one lib file, preferring the resolved unit
/// (typed mutators) and falling back to syntactic generation when the
/// file cannot be resolved. Then each plugin in [plugins] proposes
/// additional mutants for the file (batch 5): proposals are
/// validated and converted by [mutantsFromProposals], and a plugin
/// that throws is skipped for this file. Either way the plugin sees
/// the same unit the built-ins were generated from, plus whether it
/// was resolved.
Future<List<Mutant>> _generateForFile(
  ResolvedTarget? resolved,
  String rel,
  String source,
  List<MutatorPlugin> plugins,
  String? packageName,
  void Function(String message)? log,
) async {
  var mutants = <Mutant>[];
  CompilationUnit unit;
  LineInfo lineInfo;
  var isResolved = false;
  ResolvedUnitResult? resolvedUnit;
  if (resolved != null) {
    resolvedUnit = await resolved.resolvedUnit(rel);
  }
  if (resolvedUnit != null) {
    mutants = generateMutantsFromResolved(rel, source, resolvedUnit);
    unit = resolvedUnit.unit;
    lineInfo = resolvedUnit.lineInfo;
    isResolved = true;
  } else {
    final parsed = parseString(content: source, path: rel, throwIfDiagnostics: false);
    mutants = generateMutantsFromUnit(rel, source, parsed.unit, parsed.lineInfo);
    unit = parsed.unit;
    lineInfo = parsed.lineInfo;
  }
  for (final plugin in plugins) {
    if (plugin.name.isEmpty) {
      log?.call('  $rel: a mutator plugin with an empty name was skipped');
      continue;
    }
    final List<MutatorProposal> proposals;
    try {
      proposals = plugin.generate(MutatorContext(
        file: rel,
        source: source,
        unit: unit,
        resolved: isResolved,
        packageName: packageName,
      ));
    } on Object catch (e) {
      log?.call('  $rel: plugin ${plugin.name} threw and was skipped: $e');
      continue;
    }
    if (proposals.isEmpty) continue;
    final outcome = mutantsFromProposals(
      filePath: rel,
      source: source,
      unit: unit,
      lineInfo: lineInfo,
      pluginName: plugin.name,
      proposals: proposals,
      existing: mutants,
    );
    mutants = [...mutants, ...outcome.mutants];
    log?.call('  $rel: plugin ${plugin.name}: ${outcome.mutants.length} '
        'mutant(s) from ${proposals.length} proposal(s)'
        '${outcome.skipped > 0 ? ' (${outcome.outOfBounds} out of bounds, '
            '${outcome.noEnclosingFunction} outside a function, '
            '${outcome.duplicates} duplicate(s) skipped)' : ''}');
  }
  return mutants;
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
  bool flutter, {
  TestAggregator? aggregator,
}) async {
  final file = File(p.join(targetDir, mutant.file));
  final sw = Stopwatch()..start();
  final guard = SessionGuard.current;
  guard?.protect(mutant.file, originalSource);
  try {
    await file.writeAsString(mutant.applyTo(originalSource));
    // With test optimization, the selection's files are invoked
    // through the aggregator (a fallback selection aggregates
    // every test file — the whole suite, named explicitly); an
    // empty selection still means the whole-suite invocation.
    final suitePaths = aggregator != null
        ? await aggregator.suitePathsFor(selection.tests)
        : selection.fallback
            ? const <String>[]
            : selection.tests;
    final (exitCode, output) =
        await _runTests(targetDir, suitePaths, flutter: flutter);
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
    guard?.release(mutant.file);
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
  final guard = SessionGuard.current;
  guard?.protect(mutant.file, originalSource);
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
    guard?.release(mutant.file);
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

/// Runs one covering unit against a mutant already written in
/// place: a single test case (anchored `--name` pattern) or one
/// whole test file.
Future<(int, String)> _runUnit(String targetDir, CoverageUnit unit) async {
  if (unit.isCase) {
    final proc = await Process.run(
      Platform.resolvedExecutable,
      ['test', unit.ref!.file, '--name', caseNamePattern(unit.ref!.name)],
      workingDirectory: targetDir,
    );
    return (proc.exitCode, '${proc.stdout}\n${proc.stderr}');
  }
  return _runTests(targetDir, [unit.file!], flutter: false);
}

/// Case-granular judging (batch 4, kill-fast): runs [plan]'s units
/// in order against the mutant, stopping at the first killing unit.
/// Survived requires *every* covering unit to pass. Returns null
/// when a case unit matched no test at runtime (the static
/// enumeration lied) — the caller then judges the mutant at file
/// level instead. The lib file is always restored.
Future<MutantResult?> _executeMutantCases(
  String targetDir,
  Mutant mutant,
  String originalSource,
  TestSelection selection,
  CoveragePlan plan,
  CoverageStats stats,
) async {
  final file = File(p.join(targetDir, mutant.file));
  final sw = Stopwatch()..start();
  var status = MutantStatus.survived;
  List<TestCaseRef> killedByCases = const [];
  List<String> killedByFiles = const [];
  String? reason;
  final guard = SessionGuard.current;
  guard?.protect(mutant.file, originalSource);
  try {
    await file.writeAsString(mutant.applyTo(originalSource));
    for (final unit in plan.units) {
      final (exitCode, output) = await _runUnit(targetDir, unit);
      if (unit.isCase) {
        stats.caseRuns++;
      } else {
        stats.fileUnitRuns++;
      }
      if (unit.isCase && output.contains('No tests ran')) {
        return null;
      }
      if (exitCode == 0) continue;
      if (looksLikeCompileError(output)) {
        status = MutantStatus.compileError;
        reason = 'compile error';
        break;
      }
      status = MutantStatus.killed;
      if (unit.isCase) {
        killedByCases = [unit.ref!];
        killedByFiles = [unit.ref!.file];
      } else {
        killedByFiles = [unit.file!];
      }
      break; // kill-fast: one killing unit decides the mutant
    }
  } finally {
    await file.writeAsString(originalSource);
    guard?.release(mutant.file);
    sw.stop();
  }
  return MutantResult(
    mutant,
    status,
    false,
    sw.elapsedMilliseconds,
    coveredBy: selection.tests,
    killedBy: killedByFiles,
    fallback: selection.fallback,
    statusReason: reason,
    completeKillSet: status != MutantStatus.killed,
    coveredByCases: plan.coveringCases,
    killedByCases: killedByCases,
    caseGranular: true,
    coveringSetHash: plan.coveringSetHash,
  );
}

/// Case-granular kill-matrix judging (batch 4): runs *every*
/// covering unit for [mutant], so killedByCases is the complete set
/// of cases that kill it on their own. Returns null on an
/// enumeration mismatch, like [_executeMutantCases].
Future<MutantResult?> _executeMutantCasesMatrix(
  String targetDir,
  Mutant mutant,
  String originalSource,
  TestSelection selection,
  CoveragePlan plan,
  CoverageStats stats,
) async {
  final file = File(p.join(targetDir, mutant.file));
  final sw = Stopwatch()..start();
  final killedByCases = <TestCaseRef>[];
  final killedByFiles = <String>{};
  var compileError = false;
  final guard = SessionGuard.current;
  guard?.protect(mutant.file, originalSource);
  try {
    await file.writeAsString(mutant.applyTo(originalSource));
    for (final unit in plan.units) {
      final (exitCode, output) = await _runUnit(targetDir, unit);
      if (unit.isCase) {
        stats.caseRuns++;
      } else {
        stats.fileUnitRuns++;
      }
      if (unit.isCase && output.contains('No tests ran')) {
        return null;
      }
      if (exitCode == 0) continue;
      if (looksLikeCompileError(output)) {
        compileError = true;
        break;
      }
      if (unit.isCase) {
        killedByCases.add(unit.ref!);
        killedByFiles.add(unit.ref!.file);
      } else {
        killedByFiles.add(unit.file!);
      }
    }
  } finally {
    await file.writeAsString(originalSource);
    guard?.release(mutant.file);
    sw.stop();
  }
  final status = compileError
      ? MutantStatus.compileError
      : killedByFiles.isNotEmpty
          ? MutantStatus.killed
          : MutantStatus.survived;
  return MutantResult(
    mutant,
    status,
    false,
    sw.elapsedMilliseconds,
    coveredBy: selection.tests,
    killedBy: status == MutantStatus.killed ? killedByFiles.toList() : const [],
    fallback: selection.fallback,
    statusReason: compileError ? 'compile error' : null,
    completeKillSet: true,
    coveredByCases: plan.coveringCases,
    killedByCases: status == MutantStatus.killed ? killedByCases : const [],
    caseGranular: true,
    coveringSetHash: plan.coveringSetHash,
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
            // An accepted mutant reports its ledger reason as the
            // status reason (batch 10), ahead of any verdict reason.
            if (r.acceptedReason != null)
              'statusReason': r.acceptedReason
            else if (r.statusReason != null)
              'statusReason': r.statusReason
            else if (r.reused)
              'statusReason': 'reused from cache',
            'coveredBy': r.coveredBy,
            if (r.killedBy.isNotEmpty) 'killedBy': r.killedBy,
            if (r.caseGranular) ...{
              'coverageGranularity': 'case',
              'coveredByCases': [
                for (final c in r.coveredByCases) c.toJson(),
              ],
              'killedByCases': [
                for (final c in r.killedByCases) c.toJson(),
              ],
            },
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
    if (summary.caseMatrixSummary != null)
      'killMatrixCases': summary.caseMatrixSummary!.toJson(),
  };
}

Map<String, Object?> _location(String source, Mutant mutant) {
  final info = parseString(content: source, throwIfDiagnostics: false).lineInfo;
  final start = info.getLocation(mutant.offset);
  final end = info.getLocation(mutant.endOffset);
  return {
    'start': {'line': start.lineNumber, 'column': start.columnNumber},
    'end': {'line': end.lineNumber, 'column': end.columnNumber},
  };
}
