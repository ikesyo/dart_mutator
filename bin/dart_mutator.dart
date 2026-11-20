import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dart_mutator/src/agent.dart';
import 'package:dart_mutator/src/gate.dart';
import 'package:dart_mutator/src/runner.dart';
import 'package:path/path.dart' as p;
import 'package:watcher/watcher.dart';

void _usage() {
  stderr.writeln('Usage: dart_mutator [options] [target-dir]');
  stderr.writeln('  --dir <dir>          target package (default: positional or .)');
  stderr.writeln('  --since <ref>        only mutants in `git diff <ref>` ranges');
  stderr.writeln('  --force              ignore cached results (still writes cache)');
  stderr.writeln('  --no-baseline        skip the baseline (unmutated) test run');
  stderr.writeln('  --threshold-break <n> fail the quality gate when the mutation '
      'score (0-100) is below <n>');
  stderr.writeln('  --reporter agent     emit survivor records as JSONL on stdout '
      '(summary/logs go to stderr)');
  stderr.writeln('  --watch              rerun on .dart changes under lib/ and test/ '
      '(debounced, cache-reusing) until SIGINT');
  stderr.writeln('  --report <path>      JSON report path '
      '(default: <target>/reports/mutation/mutation.json)');
  stderr.writeln('  -h, --help           this help');
  stderr.writeln('Exit codes: 0 = no survivors, gate ok; 1 = survivor(s) '
      'present (also set when the threshold gate fails; the summary says '
      'so explicitly); 2 = usage error; 4 = baseline failure.');
}

class _Options {
  String? dir;
  String? since;
  String? reportPath;
  double? thresholdBreak;
  var force = false;
  var noBaseline = false;
  var reporterAgent = false;
  var watch = false;
  final positional = <String>[];
}

Future<void> main(List<String> args) async {
  final opts = _Options();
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
          exitCode = 2;
          return;
        }
        opts.thresholdBreak = value;
      case '--force':
        opts.force = true;
      case '--no-baseline':
        opts.noBaseline = true;
      case '--reporter':
        final value = args[++i];
        if (value != 'agent') {
          stderr.writeln('unknown reporter: $value (supported: agent)');
          _usage();
          exitCode = 2;
          return;
        }
        opts.reporterAgent = true;
      case '--watch':
        opts.watch = true;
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
        opts.positional.add(args[i]);
    }
  }
  final target = p.absolute(
      opts.dir ?? (opts.positional.isNotEmpty ? opts.positional[0] : '.'));
  if (!await Directory(target).exists()) {
    stderr.writeln('target not found: $target');
    exitCode = 2;
    return;
  }

  if (opts.watch) {
    exitCode = await _watch(target, opts);
  } else {
    exitCode = await _runOnce(target, opts);
  }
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
      log: (m) => stderr.writeln(m),
    );
  } on BaselineFailure catch (e) {
    stderr.writeln('BASELINE FAILED: the unmutated tests do not pass, '
        'so mutation verdicts would be meaningless. Aborting without '
        'writing a report.');
    stderr.writeln(e.output);
    return 4;
  }

  // JSON report (mutation-testing-elements schema v2, minimal).
  final reportFile = File(
      opts.reportPath ?? p.join(target, 'reports', 'mutation', 'mutation.json'));
  await reportFile.parent.create(recursive: true);
  await reportFile.writeAsString(const JsonEncoder.withIndent('  ')
      .convert(buildReport(target, summary, sources)));

  final score = summary.scorePercent;
  final gateFailed = thresholdGateFailed(score, opts.thresholdBreak);

  if (opts.reporterAgent) {
    // JSONL on stdout; everything else already went to stderr.
    for (final record in buildAgentRecords(summary)) {
      print(jsonEncode(record));
    }
    print(jsonEncode(buildAgentSummaryRecord(summary)));
    stderr.writeln('Report: ${reportFile.path}');
  } else {
    print('Mutation testing: ${summary.total} mutant(s)');
    print('  killed:       ${summary.killed}');
    print('  survived:     ${summary.survived}');
    print('  compileError: ${summary.compileError}');
    print('  reused:       ${summary.reused}');
    print('  executed:     ${summary.executed}');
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
  }
  if (gateFailed) {
    stderr.writeln('QUALITY GATE FAILED: mutation score '
        '${score?.toStringAsFixed(1)}% is below --threshold-break '
        '${opts.thresholdBreak}%');
  }
  return summary.survived > 0 ? 1 : 0;
}

/// Content hashes of every .dart file under lib/ and test/, used by
/// watch mode to tell real edits apart from the tool's own mutant
/// writes (a write + restore cycle ends with identical content).
Future<Map<String, String>> _dartFileHashes(String target) async {
  final hashes = <String, String>{};
  for (final sub in ['lib', 'test']) {
    final dir = Directory(p.join(target, sub));
    if (!await dir.exists()) continue;
    await for (final e in dir.list(recursive: true)) {
      if (e is File && e.path.endsWith('.dart')) {
        hashes[e.path] = sha256
            .convert(utf8.encode(await e.readAsString()))
            .toString();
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
