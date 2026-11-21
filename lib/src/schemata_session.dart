import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:path/path.dart' as p;

import 'coverage.dart';
import 'mutant.dart';
import 'pool.dart';
import 'schemata.dart';
import 'session_guard.dart';
import 'target.dart';

/// Batch 3 execution layer for mutation schemata and weak-mutation
/// dry runs: driver programs, JIT snapshots, and per-mutant
/// processes. The pure text generation lives in `schemata.dart`.
///
/// A driver imports the instrumented lib file by its package URI
/// (the same library instance the tests import) and one test file by
/// relative URI, sets the injected `$dartMutatorActive` variable
/// from its first int-parsable argument, and calls the test file's
/// `main()` — running a test file as a program is how package:test
/// behaves outside the test runner, with a non-zero exit code when a
/// test fails.

/// Per-run timeout for a driver process. Classic `dart test` runs in
/// dart_mutator have no explicit timeout; driver runs get a
/// generous bound so a mutant that loops forever cannot hang the
/// session. A timed-out driver run counts as Killed (documented in
/// the README).
const driverRunTimeout = Duration(seconds: 120);

/// Timeout for a one-time `dart compile jit-snapshot` (which itself
/// performs a training run of the driver).
const driverCompileTimeout = Duration(minutes: 10);

class DriverRun {
  DriverRun(this.exitCode, this.output, this.durationMs,
      {this.timedOut = false});
  final int exitCode;
  final String output;
  final int durationMs;
  final bool timedOut;
}

Future<DriverRun> _runProcess(
  String exe,
  List<String> args, {
  required String workingDirectory,
  required Duration timeout,
  Map<String, String>? environment,
}) async {
  final sw = Stopwatch()..start();
  final proc = await Process.start(
    exe,
    args,
    workingDirectory: workingDirectory,
    environment: environment,
    includeParentEnvironment: true,
  );
  final out = StringBuffer();
  final err = StringBuffer();
  final outDone = proc.stdout.transform(utf8.decoder).listen(out.write).asFuture<void>();
  final errDone = proc.stderr.transform(utf8.decoder).listen(err.write).asFuture<void>();
  var timedOut = false;
  int exitCode;
  try {
    exitCode = await proc.exitCode.timeout(timeout);
  } on TimeoutException {
    timedOut = true;
    proc.kill(ProcessSignal.sigkill);
    exitCode = await proc.exitCode;
  }
  await Future.wait([outDone, errDone]);
  sw.stop();
  return DriverRun(exitCode, '$out\n$err', sw.elapsedMilliseconds,
      timedOut: timedOut);
}

String _sanitize(String path) => path.replaceAll(RegExp(r'[^A-Za-z0-9]'), '_');

/// The `.dart_mutator/drivers` directory of a target.
Directory driversDirOf(String targetDir) =>
    Directory(p.join(targetDir, '.dart_mutator', 'drivers'));

Future<File> _writeDriver(
    Directory dir, String name, String content) async {
  await dir.create(recursive: true);
  final file = File(p.join(dir.path, name));
  await file.writeAsString(content);
  return file;
}

/// Relative import URI from a driver in [driversDir] to [testFile]
/// (target-relative).
String _testImport(Directory driversDir, String targetDir, String testFile) {
  final rel = p.relative(p.join(targetDir, testFile), from: driversDir.path);
  return rel.replaceAll('\\', '/');
}

/// A schemata session for one lib file: the instrumented source is
/// written in place for the whole session (restored by [close]),
/// drivers are compiled lazily per test file, and each mutant is
/// judged by running the compiled driver as its own process.
class SchemataFileSession {
  SchemataFileSession._({
    required this.targetDir,
    required this.libFile,
    required this.originalSource,
    required this.indices,
    required this.packageName,
    required this.dartExe,
    required this.log,
  });

  final String targetDir;
  final String libFile;
  final String originalSource;
  final String packageName;

  /// Mutant id -> schemata index in the instrumented file.
  final Map<String, int> indices;
  final String dartExe;
  final void Function(String message) log;

  /// testFile -> the future building its driver. Memoised as a
  /// future (batch 8) so that concurrent mutant evaluations under
  /// `--jobs` share one compile + baseline run per test file
  /// instead of racing to build the same driver twice.
  final _drivers = <String, Future<_Driver?>>{};

  /// Mutant driver runs performed (excluding per-driver baseline
  /// runs and compiles), their total wall time, and total one-time
  /// compile time, for cost reporting.
  int driverRuns = 0;
  int totalDriverMs = 0;
  int totalCompileMs = 0;

  /// Whether at least one driver fell back to plain `dart <driver>`
  /// runs because its JIT snapshot could not be built.
  bool usedPlainFallback = false;

  /// Prepares a session: builds the instrumented source, validates
  /// it with [safetyCheck] (the Batch 2 error-diff machinery —
  /// `(checked, firstNewError)` for the instrumented source), and
  /// writes it in place. Returns null (logging why, with the file
  /// left untouched) when schemata cannot be trusted for this file:
  /// overlapping sites, a missing package name, a failed/unavailable
  /// safety check, or new analyzer errors in the instrumented file.
  static Future<SchemataFileSession?> prepare({
    required String targetDir,
    required String libFile,
    required String originalSource,
    required List<Mutant> mutants,
    required String packageName,
    required Future<(bool, String?)> Function(String newSource) safetyCheck,
    required String dartExe,
    required void Function(String message) log,
  }) async {
    if (packageName.isEmpty) {
      log('  $libFile: schemata skipped (target package name unknown)');
      return null;
    }
    if (originalSource.contains(activeVariable)) {
      log('  $libFile: schemata skipped (file already declares '
          '$activeVariable)');
      return null;
    }
    final unit = parseString(content: originalSource, path: libFile, throwIfDiagnostics: false).unit;
    if (unit.directives.any((d) => d is PartOfDirective)) {
      // A part file has no library of its own to import or to hang
      // the injected variable on; its mutants use the classic path.
      log('  $libFile: schemata skipped (part file)');
      return null;
    }
    final indices = <String, int>{
      for (final (i, m) in mutants.indexed) m.id: i,
    };
    final String instrumented;
    try {
      instrumented = instrumentWithSchemata(originalSource, mutants, indices);
    } on ArgumentError catch (e) {
      log('  $libFile: schemata skipped ($e)');
      return null;
    }
    final (checked, firstError) = await safetyCheck(instrumented);
    if (!checked) {
      log('  $libFile: schemata skipped (instrumented file could not '
          'be analyzer-checked)');
      return null;
    }
    if (firstError != null) {
      log('  $libFile: schemata skipped (instrumented file introduces '
          'analyzer errors: $firstError)');
      return null;
    }
    SessionGuard.current?.protect(libFile, originalSource);
    await File(p.join(targetDir, libFile)).writeAsString(instrumented);
    return SchemataFileSession._(
      targetDir: targetDir,
      libFile: libFile,
      originalSource: originalSource,
      indices: indices,
      packageName: packageName,
      dartExe: dartExe,
      log: log,
    );
  }

  String get _libImport =>
      'package:$packageName/${libFile.substring('lib/'.length)}';

  Future<_Driver?> _driverFor(String testFile) {
    return _drivers.putIfAbsent(testFile, () => _buildDriver(testFile));
  }

  Future<_Driver?> _buildDriver(String testFile) async {
    final dir = driversDirOf(targetDir);
    final name =
        'schemata_${_sanitize(libFile)}__${_sanitize(testFile)}.dart';
    final driverFile = await _writeDriver(
      dir,
      name,
      driverSource(
        libImport: _libImport,
        testImport: _testImport(dir, targetDir, testFile),
      ),
    );
    final snapshotPath = '${driverFile.path}.jit';
    final compileSw = Stopwatch()..start();
    final compile = await _runProcess(
      dartExe,
      [
        'compile',
        'jit-snapshot',
        '--enable-asserts',
        '-o',
        snapshotPath,
        driverFile.path,
        '-1',
      ],
      workingDirectory: targetDir,
      timeout: driverCompileTimeout,
    );
    compileSw.stop();
    totalCompileMs += compileSw.elapsedMilliseconds;
    final useSnapshot =
        compile.exitCode == 0 && await File(snapshotPath).exists();
    if (!useSnapshot) {
      usedPlainFallback = true;
      log('  $libFile / $testFile: jit-snapshot unavailable '
          '(exit ${compile.exitCode}); running the driver with plain '
          '`dart` per mutant instead');
    }
    final driver = _Driver(useSnapshot ? snapshotPath : driverFile.path);
    // Safety check (b): the baseline driver run (no active mutant)
    // must pass for this test file, or schemata verdicts from it
    // would be meaningless.
    final baseline = await _invoke(driver, -1);
    if (baseline.exitCode != 0 || baseline.timedOut) {
      log('  $libFile / $testFile: schemata disabled for this test '
          'file (baseline driver run failed, exit ${baseline.exitCode})');
      return null;
    }
    return driver;
  }

  Future<DriverRun> _invoke(_Driver driver, int index) {
    // Both forms are invoked the same way: `dart <snapshot>` runs a
    // JIT snapshot, `dart <file>.dart` runs the driver source (the
    // plain fallback when no snapshot could be built).
    return _runProcess(
      dartExe,
      [driver.path, '$index'],
      workingDirectory: targetDir,
      timeout: driverRunTimeout,
    );
  }

  /// Runs [mutant] against [testFile] through its driver. Returns
  /// null when no trustworthy driver exists for that test file (the
  /// caller falls back to a classic run for the mutant).
  Future<DriverRun?> runMutant(Mutant mutant, String testFile) async {
    final driver = await _driverFor(testFile);
    if (driver == null) return null;
    final run = await _invoke(driver, indices[mutant.id]!);
    driverRuns++;
    totalDriverMs += run.durationMs;
    return run;
  }

  /// Restores the original lib file. Always called (finally) by the
  /// runner at the end of the file's session.
  Future<void> close() async {
    await File(p.join(targetDir, libFile)).writeAsString(originalSource);
    SessionGuard.current?.release(libFile);
  }
}

class _Driver {
  _Driver(this.path);

  /// A JIT snapshot file, or the driver source when no snapshot
  /// could be built. Both are run as `dart <path> <index>`.
  final String path;
}

/// Result of a batch-4 per-case coverage collection for one lib
/// file: for each test file, the reached site indices per case.
class CaseCoverageResult {
  CaseCoverageResult(this.byFile, this.runs);

  /// testFile -> (caseName -> reached probe-site indices). A null
  /// value means collection failed for that file (a case run failed,
  /// matched no test, or the instrumented file did not compile):
  /// the caller keeps file-level behaviour for it and does not
  /// cache anything for the pair.
  final Map<String, Map<String, Set<int>>?> byFile;

  /// How many `dart test` case runs the collection used.
  final int runs;
}

/// Collects per-case reach for [libFile] (batch 4): writes the
/// probe-instrumented source in place once, then runs every
/// enumerated case of every test file in [testCases] separately
/// (`dart test <file> --name '^<case>$'`, mechanism (b) — see
/// coverage.dart for why no driver is used), each with its own
/// probe file, and reads back which probe sites each case reached.
///
/// A case run that fails on probed-but-unmutated code means the
/// instrumentation (or the enumeration) is lying, so collection for
/// that test file is abandoned (null) and the caller falls back to
/// file-level behaviour for it — mirroring the weak dry run's
/// trust rule. A compile error in the instrumented file poisons
/// every file at once. The lib file is always restored.
///
/// With [jobs] > 1 (batch 8) the per-case runs execute
/// concurrently through [runPooled] — they are independent
/// subprocesses against the probe-instrumented (unmutated) source,
/// each with its own probe file, and nothing is rewritten while
/// collection runs. The trust rules above are then replayed over
/// the outcomes in the original (file, case) order, so the
/// returned [CaseCoverageResult.byFile] is identical for any
/// [jobs] value; only the run count can differ (runs a serial
/// collection would have skipped after a failure have already
/// happened, and their outcomes are discarded by the replay).
Future<CaseCoverageResult> collectCaseCoverage({
  required String targetDir,
  required String libFile,
  required String originalSource,
  required List<Mutant> probed,
  required Map<String, List<String>> testCases,
  required String dartExe,
  required void Function(String message) log,
  int jobs = 1,
}) async {
  final indices = <String, int>{
    for (final (i, m) in probed.indexed) m.id: i,
  };
  final unit = parseString(content: originalSource, path: libFile, throwIfDiagnostics: false).unit;
  final directivesEnd =
      unit.directives.isEmpty ? null : unit.directives.last.end;
  final String instrumented;
  try {
    instrumented = instrumentWithProbes(originalSource, probed, indices,
        probeSupportOffset(originalSource, directivesEnd));
  } on ArgumentError catch (e) {
    log('  $libFile: case coverage collection skipped ($e)');
    return CaseCoverageResult(
        {for (final f in testCases.keys) f: null}, 0);
  }
  final dir = driversDirOf(targetDir);
  final file = File(p.join(targetDir, libFile));
  final guard = SessionGuard.current;
  guard?.protect(libFile, originalSource);
  await file.writeAsString(instrumented);
  try {
    // Every (test file, case) pair is one work item. Outcomes land
    // in per-item slots; the assembly below walks them in the
    // original order and applies the trust rules exactly as the
    // serial loop did, so the result cannot depend on [jobs].
    final items = <(String, int, String)>[
      for (final entry in testCases.entries)
        for (final (caseIndex, caseName) in entry.value.indexed)
          (entry.key, caseIndex, caseName),
    ];
    final outcomes = await runPooled(items.length, (i) async {
      final (testFile, caseIndex, caseName) = items[i];
      final probeFile = File(p.join(dir.path, 'probes', 'cases',
          '${_sanitize(libFile)}__${_sanitize(testFile)}__$caseIndex.txt'));
      await probeFile.parent.create(recursive: true);
      if (await probeFile.exists()) await probeFile.delete();
      final run = await _runProcess(
        dartExe,
        ['test', testFile, '--name', caseNamePattern(caseName)],
        workingDirectory: targetDir,
        timeout: driverRunTimeout,
        environment: {probeFileEnvVar: probeFile.path},
      );
      var reached = <int>{};
      if (await probeFile.exists()) {
        final (r, _) = parseProbeOutput(await probeFile.readAsString());
        reached = r;
      }
      return (run: run, reached: reached);
    }, limit: jobs);
    final outcomeOf = <(String, int), ({DriverRun run, Set<int> reached})>{
      for (final (i, item) in items.indexed) (item.$1, item.$2): outcomes[i],
    };

    final byFile = <String, Map<String, Set<int>>?>{};
    var poisoned = false;
    for (final entry in testCases.entries) {
      final testFile = entry.key;
      if (poisoned) {
        byFile[testFile] = null;
        continue;
      }
      final perCase = <String, Set<int>>{};
      var failed = false;
      for (final (caseIndex, caseName) in entry.value.indexed) {
        final outcome = outcomeOf[(testFile, caseIndex)]!;
        final run = outcome.run;
        if (looksLikeCompileError(run.output)) {
          log('  $libFile / $testFile: probe-instrumented file does '
              'not compile; no case coverage for this lib file');
          poisoned = true;
          failed = true;
          break;
        }
        if (run.timedOut || run.exitCode != 0) {
          log('  $libFile / $testFile: case "$caseName" failed on '
              'probed (unmutated) code (exit ${run.exitCode}'
              '${run.timedOut ? ', timed out' : ''}); abandoning '
              'case coverage for this test file');
          failed = true;
          break;
        }
        if (run.output.contains('No tests ran')) {
          log('  $libFile / $testFile: case "$caseName" matched no '
              'test at runtime (enumeration mismatch); abandoning '
              'case coverage for this test file');
          failed = true;
          break;
        }
        perCase[caseName] = outcome.reached;
      }
      byFile[testFile] = failed ? null : perCase;
    }
    return CaseCoverageResult(byFile, items.length);
  } finally {
    await file.writeAsString(originalSource);
    guard?.release(libFile);
  }
}

/// Result of a weak-mutation dry run for one lib file.
class WeakDryRunResult {
  WeakDryRunResult(this.reached, this.infected, this.runs);
  final Set<int> reached;
  final Set<int> infected;

  /// How many driver processes (one per test file) the dry run used.
  final int runs;
}

/// Runs the weak-mutation dry run for [libFile]: writes the
/// probe-instrumented source in place, runs each of [testFiles]
/// once through a test-only driver with the probe-file environment
/// variable set, and unions the recorded reach/infection sets.
/// Returns null (logging why) when the dry run cannot be trusted —
/// a driver failed or the instrumented file did not compile — in
/// which case no weak verdicts may be taken. The lib file is always
/// restored.
Future<WeakDryRunResult?> runWeakDryRun({
  required String targetDir,
  required String libFile,
  required String originalSource,
  required List<Mutant> probed,
  required List<String> testFiles,
  required String dartExe,
  required void Function(String message) log,
}) async {
  final indices = <String, int>{
    for (final (i, m) in probed.indexed) m.id: i,
  };
  final unit = parseString(content: originalSource, path: libFile, throwIfDiagnostics: false).unit;
  final directivesEnd =
      unit.directives.isEmpty ? null : unit.directives.last.end;
  final String instrumented;
  try {
    instrumented = instrumentWithProbes(originalSource, probed, indices,
        probeSupportOffset(originalSource, directivesEnd));
  } on ArgumentError catch (e) {
    log('  $libFile: weak dry run skipped ($e)');
    return null;
  }
  final dir = driversDirOf(targetDir);
  final file = File(p.join(targetDir, libFile));
  final guard = SessionGuard.current;
  guard?.protect(libFile, originalSource);
  await file.writeAsString(instrumented);
  try {
    final reached = <int>{};
    final infected = <int>{};
    var runs = 0;
    for (final testFile in testFiles) {
      final driverFile = await _writeDriver(
        dir,
        'weak_${_sanitize(libFile)}__${_sanitize(testFile)}.dart',
        driverSource(testImport: _testImport(dir, targetDir, testFile)),
      );
      final probeFile = File(p.join(
          dir.path, 'probes', '${_sanitize(libFile)}__${_sanitize(testFile)}.txt'));
      await probeFile.parent.create(recursive: true);
      if (await probeFile.exists()) await probeFile.delete();
      final run = await _runProcess(
        dartExe,
        [driverFile.path],
        workingDirectory: targetDir,
        timeout: driverRunTimeout,
        environment: {probeFileEnvVar: probeFile.path},
      );
      runs++;
      if (run.exitCode != 0 || run.timedOut) {
        log('  $libFile / $testFile: weak dry run failed '
            '(exit ${run.exitCode}'
            '${looksLikeCompileError(run.output) ? ', compile error in the probe-instrumented file' : ''}'
            '); no weak verdicts for this file');
        return null;
      }
      if (await probeFile.exists()) {
        final (r, i) = parseProbeOutput(await probeFile.readAsString());
        reached.addAll(r);
        infected.addAll(i);
      }
    }
    return WeakDryRunResult(reached, infected, runs);
  } finally {
    await file.writeAsString(originalSource);
    guard?.release(libFile);
  }
}
