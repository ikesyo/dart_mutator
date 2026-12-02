import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:watcher/watcher.dart';

import 'accept.dart';
import 'aggregation.dart';
import 'agent.dart';
import 'gate.dart';
import 'html_report.dart';
import 'mutant.dart';
import 'plugin.dart';
import 'reporter_plugin.dart';
import 'runner.dart';
import 'select.dart';
import 'session_guard.dart';

/// The CLI's run logic, as a library function (batch 5): runs the
/// tool for [args] (the same arguments the `dart_mutator` executable
/// takes) and returns the process exit code. The executable in
/// `bin/` is a thin wrapper over this.
///
/// [plugins] is the composition point for custom mutators: the
/// stock executable passes none (Dart has no dynamic code loading,
/// so it cannot acquire any at runtime), while a user's own
/// entrypoint imports their plugin packages and passes instances
/// here. See plugin.dart and `example_plugin/`.
///
/// Reporter plugins (`--reporter-plugin`) need no composition:
/// they are shell commands, so the stock executable supports them
/// directly.
Future<int> runDartMutator(
  List<String> args, {
  List<MutatorPlugin> plugins = const [],
}) async {
  if (args.isNotEmpty && args.first == 'select-tests') {
    return _selectTests(args.sublist(1));
  }
  if (args.isNotEmpty && args.first == 'accept') {
    return _accept(args.sublist(1), plugins: plugins);
  }
  final opts = _Options()..plugins = plugins;
  for (var i = 0; i < args.length; i++) {
    switch (args[i]) {
      case '--dir':
        opts.dir = args[++i];
      case '--since':
        opts.since = args[++i];
      case '--report':
        opts.reportPath = args[++i];
      case '--threshold-break':
        final raw = args[++i];
        final value = double.tryParse(raw);
        if (value == null || value < 0 || value > 100) {
          stderr.writeln(
              '--threshold-break must be a number in 0..100, got: $raw');
          _usage();
          return 2;
        }
        opts.thresholdBreak = value;
      case '--force':
        opts.force = true;
      case '--no-baseline':
        opts.noBaseline = true;
      case '--reporter':
        final value = args[++i];
        if (value == 'agent') {
          opts.reporterAgent = true;
        } else if (value == 'html') {
          opts.reporterHtml = true;
        } else {
          stderr.writeln(
              'unknown reporter: $value (supported: agent, html)');
          _usage();
          return 2;
        }
      case '--reporter-plugin':
        opts.reporterPlugins.add(args[++i]);
      case '--kill-matrix':
        opts.killMatrix = true;
      case '--schemata':
        opts.schemata = true;
      case '--weak':
        opts.weak = true;
      case '--coverage':
        opts.coverage = true;
      case '--jobs':
        final raw = args[++i];
        final value = int.tryParse(raw);
        if (value == null || value < 1) {
          stderr.writeln('--jobs must be an integer >= 1, got: $raw');
          _usage();
          return 2;
        }
        opts.jobs = value;
      case '--no-test-optimization':
        opts.testOptimization = false;
      case '--watch':
        opts.watch = true;
      case '-h':
      case '--help':
        _usage();
        return 0;
      default:
        if (args[i].startsWith('--')) {
          stderr.writeln('unknown option: ${args[i]}');
          _usage();
          return 2;
        }
        opts.positional.add(args[i]);
    }
  }
  if (opts.schemata && opts.killMatrix) {
    stderr.writeln('--schemata cannot be combined with --kill-matrix');
    _usage();
    return 2;
  }
  final target = p.absolute(
      opts.dir ?? (opts.positional.isNotEmpty ? opts.positional[0] : '.'));
  if (!await Directory(target).exists()) {
    stderr.writeln('target not found: $target');
    return 2;
  }

  // Kill-residue recovery (batch 6) runs before anything reads the
  // target's sources: if a previous run was killed mid-mutation,
  // its files are restored from the session backups here. (The run
  // itself claims the target via SessionGuard.begin and refuses to
  // start while a live run owns it.)
  await SessionGuard.recoverResidue(target,
      warn: (m) => stderr.writeln(m));

  // Signal handlers: SIGTERM always, SIGINT outside watch mode
  // (watch mode handles SIGINT gracefully by finishing the current
  // run). On a signal, any file currently rewritten in place is
  // restored synchronously before exiting — the session-marker
  // recovery above is the second line of defence for SIGKILL,
  // which no handler can catch.
  final signalSubs = <StreamSubscription<ProcessSignal>>[];
  void onSignal(ProcessSignal signal, int code) {
    SessionGuard.emergencyRestoreSync();
    stderr.writeln('dart_mutator: received $signal; restored any '
        'files that were rewritten in place.');
    exit(code);
  }

  try {
    signalSubs.add(ProcessSignal.sigterm
        .watch()
        .listen((s) => onSignal(s, 143)));
  } on Object {
    // Watching SIGTERM is unsupported on some platforms (Windows).
  }
  if (!opts.watch) {
    try {
      signalSubs.add(ProcessSignal.sigint
          .watch()
          .listen((s) => onSignal(s, 130)));
    } on Object {
      // Same platform caveat as SIGTERM.
    }
  }
  try {
    if (opts.watch) {
      return await _watch(target, opts);
    }
    return await _runOnce(target, opts);
  } finally {
    for (final sub in signalSubs) {
      await sub.cancel();
    }
  }
}

void _usage() {
  stderr.writeln('Usage: dart_mutator [options] [target-dir]');
  stderr.writeln('       dart_mutator select-tests [options] [target-dir]');
  stderr.writeln('       dart_mutator accept [target-dir] <mutant-id> '
      '--reason "<text>"');
  stderr.writeln(
      '  --dir <dir>          target package (default: positional or .)');
  stderr.writeln(
      '  --since <ref>        only mutants in `git diff <ref>` ranges');
  stderr.writeln(
      '  --force              ignore cached results (still writes cache)');
  stderr
      .writeln('  --no-baseline        skip the baseline (unmutated) test run');
  stderr.writeln(
      '  --threshold-break <n> fail the quality gate when the mutation '
      'score (0-100) is below <n>');
  stderr.writeln(
      '  --reporter agent     emit survivor records as JSONL on stdout '
      '(summary/logs go to stderr)');
  stderr.writeln(
      '  --reporter html      also write a single-file HTML report '
      'next to the JSON report (mutation-testing-elements; needs '
      'network access to view)');
  stderr.writeln(
      '  --reporter-plugin <command>  after the run, execute <command> '
      'via the shell and feed it the JSON report on stdin (may be '
      'given multiple times; plugin output is relayed to stderr; a '
      'failing plugin never changes the exit code)');
  stderr
      .writeln('  --kill-matrix        run each selected test file separately '
          'per mutant and summarise the kill matrix');
  stderr.writeln(
      '  --schemata           judge eligible mutants with per-mutant '
      'driver processes over a once-compiled JIT snapshot (VM targets '
      'only; apparent survivors are re-verified classically; cannot be '
      'combined with --kill-matrix)');
  stderr.writeln(
      '  --weak               weak mutation: a probe dry run decides '
      'probed mutants no test infects (or reaches) as Survived without '
      'a mutant run');
  stderr.writeln(
      '  --coverage           per-test-case coverage for probed '
      'mutants: collect which cases reach each mutant (cached), '
      'decide unreached mutants without a run, and judge the rest by '
      'running only their covering cases (VM targets only; with '
      '--schemata only the not-reached decision applies)');
  stderr.writeln(
      '  --jobs <n>           run up to <n> schemata driver processes '
      'and coverage collection runs in parallel (default 1; only '
      'the --schemata evaluation and --coverage collection phases '
      'parallelise — classic in-place runs always stay serial, and '
      'results are identical for any <n>)');
  stderr.writeln(
      '  --no-test-optimization  disable aggregated test execution: '
      'by default the classic path aggregates each run\'s selected '
      'test files into one generated suite '
      '($aggregatedEntrypointPath) so the test runner compiles them '
      'once per run instead of once per file; files whose semantics '
      'aggregation would change (e.g. @TestOn/@Timeout/@OnPlatform/'
      '@Skip annotations) always run as separate suites, and '
      '--kill-matrix runs are never aggregated');
  stderr.writeln(
      '  --watch              rerun on .dart changes under lib/ and test/ '
      '(debounced, cache-reusing) until SIGINT');
  stderr.writeln('  --report <path>      JSON report path '
      '(default: <target>/reports/mutation/mutation.json)');
  stderr.writeln('accept: record <mutant-id> in the target\'s accept '
      'list (${AcceptLedger.fileName}) with --reason "<text>" '
      '(required); accepted mutants still run but are reported as '
      'Ignored and excluded from the score and the threshold gate.');
  stderr.writeln('select-tests options:');
  stderr
      .writeln('  --since <ref>        rank tests for the changes since <ref> '
          '(default: whole lib/)');
  stderr.writeln('  --format files|json  output format (default: files, one '
      'test file per line)');
  stderr.writeln('  -h, --help           this help');
  stderr.writeln('Exit codes: 0 = no survivors, gate ok; 1 = survivor(s) '
      'present (also set when the threshold gate fails; the summary says '
      'so explicitly); 2 = usage error; 3 = another run is in progress '
      'on the target; 4 = baseline failure.');
}

class _Options {
  String? dir;
  String? since;
  String? reportPath;
  double? thresholdBreak;
  var force = false;
  var noBaseline = false;
  var reporterAgent = false;
  var reporterHtml = false;
  var watch = false;
  var killMatrix = false;
  var schemata = false;
  var weak = false;
  var coverage = false;
  var jobs = 1;
  var testOptimization = true;

  /// Custom-mutator plugins composed in by the caller of
  /// [runDartMutator]; never set from the command line.
  var plugins = <MutatorPlugin>[];

  /// `--reporter-plugin` commands, in the order given.
  final reporterPlugins = <String>[];
  final positional = <String>[];
}

/// One full mutation-testing run. Returns the process exit code.
Future<int> _runOnce(String target, _Options opts) async {
  final sources = <String, String>{};
  for (final rel in await discoverLibFiles(target)) {
    sources[rel] = await File(p.join(target, rel)).readAsString();
  }

  final RunSummary summary;
  try {
    summary = await runMutationTesting(
      target,
      since: opts.since,
      force: opts.force,
      noBaseline: opts.noBaseline,
      killMatrix: opts.killMatrix,
      schemata: opts.schemata,
      weak: opts.weak,
      coverage: opts.coverage,
      jobs: opts.jobs,
      testOptimization: opts.testOptimization,
      plugins: opts.plugins,
      log: (m) => stderr.writeln(m),
    );
  } on AcceptLedgerException catch (e) {
    stderr.writeln('dart_mutator: $e');
    return 2;
  } on BaselineFailure catch (e) {
    stderr.writeln('BASELINE FAILED: the unmutated tests do not pass, '
        'so mutation verdicts would be meaningless. Aborting without '
        'writing a report.');
    stderr.writeln(e.output);
    // No report exists, so reporter plugins do not run.
    return 4;
  } on ConcurrentSessionException catch (e) {
    stderr.writeln('dart_mutator: $e');
    return 3;
  }

  // JSON report (mutation-testing-elements schema v2, minimal).
  final reportFile = File(opts.reportPath ??
      p.join(target, 'reports', 'mutation', 'mutation.json'));
  await reportFile.parent.create(recursive: true);
  final report = buildReport(target, summary, sources);
  final reportJson = const JsonEncoder.withIndent('  ').convert(report);
  await reportFile.writeAsString(reportJson);

  // HTML report (batch 10): the same report document, inlined
  // into a single page rendered by mutation-testing-elements.
  File? htmlReportFile;
  if (opts.reporterHtml) {
    htmlReportFile = File(htmlReportPathFor(reportFile.path));
    await htmlReportFile.writeAsString(
        buildHtmlReport(report, title: p.basename(target)));
  }

  final score = summary.scorePercent;
  final gateFailed = thresholdGateFailed(score, opts.thresholdBreak);

  if (opts.reporterAgent) {
    // JSONL on stdout; everything else already went to stderr.
    for (final record in buildAgentRecords(summary)) {
      print(jsonEncode(record));
    }
    print(jsonEncode(buildAgentSummaryRecord(summary)));
    stderr.writeln('Report: ${reportFile.path}');
    if (htmlReportFile != null) {
      stderr.writeln('HTML report: ${htmlReportFile.path}');
    }
    for (final stale in summary.staleAcceptances) {
      stderr.writeln('stale accept-list entry (mutant no longer '
          'generated): ${stale.id}');
    }
  } else {
    print('Mutation testing: ${summary.total} mutant(s)');
    print('  killed:       ${summary.killed}');
    print('  survived:     ${summary.survived}');
    print('  compileError: ${summary.compileError}');
    final acceptedCount =
        summary.results.where((r) => r.accepted).length;
    if (acceptedCount > 0) {
      print('  ignored:      $acceptedCount (accepted via '
          '${AcceptLedger.fileName}; excluded from the score)');
    }
    if (summary.equivalentIgnored > 0) {
      print('  equivalent:   ${summary.equivalentIgnored} (proven '
          'equivalent by resolved types; reported as Ignored, '
          'excluded from the score)');
    }
    print('  reused:       ${summary.reused}');
    print('  executed:     ${summary.executed}');
    if (summary.prechecked > 0) {
      print('  prechecked:   ${summary.prechecked} (compile errors found '
          'by the analyzer, no test run spent)');
    }
    final weakStats = summary.weakStats;
    if (weakStats != null && weakStats.probed > 0) {
      print('  weak:         ${weakStats.probed} probed '
          '(${weakStats.reached} reached, ${weakStats.infected} infected), '
          '${weakStats.decided} decided without a run '
          '(not infected: ${weakStats.decidedNotInfected}, '
          'not reached: ${weakStats.decidedNotReached})');
    }
    final schemataStats = summary.schemataStats;
    if (schemataStats != null) {
      print('  schemata:     ${schemataStats.killedByDriver} killed by '
          'driver runs (${schemataStats.driverRuns} runs, '
          '${schemataStats.totalDriverMs} ms), '
          '${schemataStats.reverified} apparent survivor(s) re-verified '
          'classically (${schemataStats.flips} flipped), '
          'compile ${schemataStats.totalCompileMs} ms'
          '${schemataStats.classicFallbacks > 0 ? ', ${schemataStats.classicFallbacks} classic fallback(s)' : ''}'
          '${schemataStats.plainFallback ? ', plain-driver fallback used' : ''}');
    }
    final coverageStats = summary.coverageStats;
    if (coverageStats != null) {
      print('  coverage:     ${coverageStats.casesEnumerated} case(s) '
          'enumerated in ${coverageStats.filesEnumerated} test '
          'file(s)'
          '${coverageStats.fallbackFiles > 0 ? ', ${coverageStats.fallbackFiles} file(s) fell back to file level' : ''}'
          '; ${coverageStats.mutantsWithCaseCoverage} mutant(s) '
          'judged at case granularity '
          '(${coverageStats.notReachedSkips} not-reached skip(s)); '
          '${coverageStats.collectionRuns} collection run(s); '
          'judging runs: ${coverageStats.actualRuns} '
          '(${coverageStats.caseRuns} case + '
          '${coverageStats.fileUnitRuns} file) vs '
          '${coverageStats.classicFileRuns} whole-file run(s) '
          'without coverage -> saved ${coverageStats.savedRuns}');
    }
    final matrix = summary.matrixSummary;
    if (matrix != null) {
      print('Kill matrix (file granularity):');
      if (matrix.isEmpty) {
        print('  (nothing to report)');
      }
      for (final f in matrix.detectsNothing) {
        print('  detects nothing: $f');
      }
      for (final (file, by) in matrix.subsumed) {
        print('  subsumed: $file (kill set is a strict subset of $by)');
      }
      for (final group in matrix.duplicates) {
        print('  duplicates: ${group.join(', ')}');
      }
    }
    final caseMatrix = summary.caseMatrixSummary;
    if (caseMatrix != null) {
      print('Kill matrix (case granularity):');
      if (caseMatrix.isEmpty) {
        print('  (nothing to report)');
      }
      for (final f in caseMatrix.detectsNothing) {
        print('  detects nothing: $f');
      }
      for (final (file, by) in caseMatrix.subsumed) {
        print('  subsumed: $file (kill set is a strict subset of $by)');
      }
      for (final group in caseMatrix.duplicates) {
        print('  duplicates: ${group.join(', ')}');
      }
    }
    if (score != null) {
      print('  score:        ${score.toStringAsFixed(1)}% '
          '(killed / (killed + survived), compile errors excluded)');
    } else {
      print('  score:        n/a (no killed or survived mutants)');
    }
    if (opts.thresholdBreak != null) {
      print('  threshold:    break ${opts.thresholdBreak}% -> '
          '${gateFailed ? 'FAIL (quality gate)' : 'PASS'}');
    }
    // Accepted survivors stay listed here (marked, with their
    // ledger reason): they are the known-equivalent mutants a
    // reader most wants to be able to audit.
    final survivors = summary.results
        .where((r) => r.effectiveStatus == MutantStatus.survived)
        .toList();
    if (survivors.isNotEmpty) {
      print('Survivors:');
      for (final r in survivors) {
        print('  - ${r.mutant.file}:${r.mutant.line} ${r.mutant.mutatorName} '
            '${r.mutant.original} -> ${r.mutant.replacement}'
            '${(r.origin == 'weak' || r.origin == 'coverage') && r.statusReason != null ? ' [${r.statusReason}]' : ''}'
            '${r.accepted ? ' [accepted: ${r.acceptedReason}]' : ''}'
            '${r.reused ? ' (reused)' : ''}');
      }
    }
    // The simplify view (batch 11): removal-mutant survivors are
    // code the tests never miss — candidates for deletion rather
    // than for stronger assertions.
    final removalSurvivors = summary.removalSurvivors;
    if (removalSurvivors.isNotEmpty) {
      print('Possibly unnecessary code (removal mutants that '
          'survived — the tests pass with this code deleted):');
      for (final r in removalSurvivors) {
        print('  - ${r.mutant.file}:${r.mutant.line} ${r.mutant.mutatorName} '
            '${r.mutant.original}'
            '${r.accepted ? ' [accepted: ${r.acceptedReason}]' : ''}'
            '${r.reused ? ' (reused)' : ''}');
      }
    }
    if (summary.staleAcceptances.isNotEmpty) {
      print('Stale accept-list entries (mutant no longer generated; '
          'prune them from ${AcceptLedger.fileName}):');
      for (final stale in summary.staleAcceptances) {
        print('  - ${stale.id} (reason: ${stale.reason})');
      }
    }
    print('Report: ${reportFile.path}');
    if (htmlReportFile != null) {
      print('HTML report: ${htmlReportFile.path}');
    }
  }
  if (gateFailed) {
    stderr.writeln('QUALITY GATE FAILED: mutation score '
        '${score?.toStringAsFixed(1)}% is below --threshold-break '
        '${opts.thresholdBreak}%');
  }

  // Reporter plugins (batch 5): each command gets the exact report
  // document on stdin plus summary values as environment variables.
  // They run for every completed run — survivors and gate failure
  // included — but not after a baseline abort (handled above: no
  // report exists). Plugin failures never change the exit code.
  if (opts.reporterPlugins.isNotEmpty) {
    await runReporterPlugins(
      commands: opts.reporterPlugins,
      reportJson: reportJson,
      environment: {
        'DART_MUTATOR_SCORE': score?.toStringAsFixed(1) ?? 'n/a',
        'DART_MUTATOR_KILLED': '${summary.killed}',
        'DART_MUTATOR_SURVIVED': '${summary.survived}',
        'DART_MUTATOR_TOTAL': '${summary.total}',
      },
      log: (m) => stderr.writeln(m),
    );
  }
  return summary.survived > 0 ? 1 : 0;
}

/// Content hashes of every .dart file under lib/ and test/, used by
/// watch mode to tell real edits apart from the tool's own mutant
/// writes (a write + restore cycle ends with identical content).
/// The generated aggregated-test entrypoint is excluded: a run
/// creates and deletes it, which must not look like an edit.
Future<Map<String, String>> _dartFileHashes(String target) async {
  final hashes = <String, String>{};
  for (final sub in ['lib', 'test']) {
    final dir = Directory(p.join(target, sub));
    if (!await dir.exists()) continue;
    await for (final e in dir.list(recursive: true)) {
      if (e is File && e.path.endsWith('.dart')) {
        if (p.relative(e.path, from: target).replaceAll('\\', '/') ==
            aggregatedEntrypointPath) {
          continue;
        }
        hashes[e.path] =
            sha256.convert(utf8.encode(await e.readAsString())).toString();
      }
    }
  }
  return hashes;
}

bool _hashesEqual(Map<String, String> a, Map<String, String> b) {
  if (a.length != b.length) return false;
  for (final entry in a.entries) {
    if (b[entry.key] != entry.value) return false;
  }
  return true;
}

/// Watch mode: run once, then rerun (debounced by ~1s of quiet) whenever
/// a .dart file under lib/ or test/ changes. Cached results make reruns
/// cheap. Runs until SIGINT; a SIGINT during a run lets the current run
/// finish (its finally blocks restore any mutated file) before exiting.
///
/// The tool's own mutant writes also produce file events; they are
/// filtered out by comparing file content hashes against the snapshot
/// taken at the start of the last run — a write + restore cycle leaves
/// every hash unchanged, a real edit changes at least one.
Future<int> _watch(String target, _Options opts) async {
  if (opts.schemata || opts.weak || opts.coverage) {
    // Deliberate: watch mode always uses the classic path (schemata
    // sessions, weak dry runs and coverage collection are
    // per-invocation machinery).
    stderr.writeln('[watch] --schemata/--weak/--coverage are ignored '
        'in watch mode; watch uses the classic path');
    opts.schemata = false;
    opts.weak = false;
    opts.coverage = false;
  }
  if (opts.jobs > 1) {
    // --jobs only parallelises the schemata/coverage phases, which
    // watch mode never runs; the classic path is serial.
    stderr.writeln('[watch] --jobs is ignored in watch mode; '
        'watch uses the classic (serial) path');
    opts.jobs = 1;
  }
  var stop = false;
  var rerunRequested = false;
  var running = false;
  var lastRunHashes = <String, String>{};

  Future<void> doRun() async {
    running = true;
    lastRunHashes = await _dartFileHashes(target);
    final code = await _runOnce(target, opts);
    stderr.writeln('[watch] run finished (exit $code)');
    running = false;
  }

  await doRun();

  final subscriptions = <StreamSubscription<dynamic>>[];
  for (final sub in ['lib', 'test']) {
    final dir = Directory(p.join(target, sub));
    if (!await dir.exists()) continue;
    Timer? debounce;
    subscriptions.add(DirectoryWatcher(dir.path).events.listen((event) {
      if (!event.path.endsWith('.dart')) return;
      debounce?.cancel();
      debounce = Timer(const Duration(seconds: 1), () async {
        final current = await _dartFileHashes(target);
        if (!_hashesEqual(current, lastRunHashes)) {
          // A real edit (possibly made mid-run): queue one rerun.
          rerunRequested = true;
        }
      });
    }));
  }
  final sigint = ProcessSignal.sigint.watch().listen((_) {
    stop = true;
  });
  stderr.writeln('[watch] watching for changes (Ctrl-C to stop)');
  while (!stop) {
    await Future<void>.delayed(const Duration(milliseconds: 200));
    if (rerunRequested && !running && !stop) {
      rerunRequested = false;
      await doRun();
    }
  }
  await sigint.cancel();
  for (final s in subscriptions) {
    await s.cancel();
  }
  stderr.writeln('[watch] stopped');
  return 0;
}

/// `select-tests` subcommand: prints the test files most likely to be
/// affected by the changes since `--since <ref>` (or the whole lib/),
/// ranked by recorded kills, then coverage, then change proximity.
/// Default output is one file per line, ready for
/// `dart test $(dart_mutator select-tests --since main)`.
Future<int> _selectTests(List<String> args) async {
  String? dir;
  String? since;
  var format = 'files';
  final positional = <String>[];
  for (var i = 0; i < args.length; i++) {
    switch (args[i]) {
      case '--dir':
        dir = args[++i];
      case '--since':
        since = args[++i];
      case '--format':
        format = args[++i];
        if (format != 'files' && format != 'json') {
          stderr.writeln('--format must be files or json, got: $format');
          return 2;
        }
      case '-h':
      case '--help':
        _usage();
        return 0;
      default:
        if (args[i].startsWith('--')) {
          stderr.writeln('unknown option: ${args[i]}');
          _usage();
          return 2;
        }
        positional.add(args[i]);
    }
  }
  final target =
      p.absolute(dir ?? (positional.isNotEmpty ? positional[0] : '.'));
  if (!await Directory(target).exists()) {
    stderr.writeln('target not found: $target');
    return 2;
  }
  // select-tests never mutates, but recovering a killed run's
  // residue here too means any dart_mutator invocation heals the
  // target (a live owner's marker is left alone).
  await SessionGuard.recoverResidue(target,
      warn: (m) => stderr.writeln(m));
  final result = await selectTests(
    target,
    since: since,
    log: (m) => stderr.writeln(m),
  );
  if (format == 'json') {
    print(jsonEncode({
      'usedRunData': result.usedRunData,
      'groups': [for (final r in result.ranked) r.toJson()],
    }));
  } else {
    for (final r in result.ranked) {
      print(r.file);
    }
  }
  return 0;
}

/// `accept` subcommand (batch 10): records a mutant in the
/// target's accept list (`dart_mutator.accepted.json`) so future
/// runs report it as Ignored — excluded from the score and the
/// threshold gate — with the recorded reason.
///
/// Usage: `dart_mutator accept [target] MUTANT_ID --reason
/// "REASON"`. The id is validated against the mutants the target
/// actually generates; an unknown id is an error and leaves the
/// ledger untouched.
Future<int> _accept(List<String> args,
    {required List<MutatorPlugin> plugins}) async {
  String? dir;
  String? reason;
  final positional = <String>[];
  for (var i = 0; i < args.length; i++) {
    switch (args[i]) {
      case '--dir':
        dir = args[++i];
      case '--reason':
        reason = args[++i];
      case '-h':
      case '--help':
        _usage();
        return 0;
      default:
        if (args[i].startsWith('--')) {
          stderr.writeln('unknown option: ${args[i]}');
          _usage();
          return 2;
        }
        positional.add(args[i]);
    }
  }
  if (reason == null) {
    stderr.writeln('accept requires --reason "<text>"');
    _usage();
    return 2;
  }
  if (positional.length != 2) {
    stderr.writeln('accept requires a target directory and a mutant id');
    _usage();
    return 2;
  }
  final target = p.absolute(dir ?? positional[0]);
  final id = positional[1];
  if (!await Directory(target).exists()) {
    stderr.writeln('target not found: $target');
    return 2;
  }
  // accept never mutates sources, but recovering a killed run's
  // residue here too means any dart_mutator invocation heals the
  // target (a live owner's marker is left alone).
  await SessionGuard.recoverResidue(target,
      warn: (m) => stderr.writeln(m));
  try {
    final ledger = await AcceptLedger.load(target);
    final mutants = await generateTargetMutants(target,
        plugins: plugins, log: (m) => stderr.writeln(m));
    if (!mutants.any((m) => m.id == id)) {
      stderr.writeln('unknown mutant id: $id '
          '(not generated for target $target)');
      return 1;
    }
    final updating = ledger.contains(id);
    ledger.upsert(id, reason);
    await ledger.save();
    print('${updating ? 'updated' : 'accepted'}: $id');
    print('ledger: ${ledger.file.path} '
        '(${ledger.entries.length} entr'
        '${ledger.entries.length == 1 ? 'y' : 'ies'})');
    return 0;
  } on AcceptLedgerException catch (e) {
    stderr.writeln('dart_mutator: $e');
    return 2;
  }
}
