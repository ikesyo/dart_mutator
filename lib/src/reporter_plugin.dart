import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Batch 5, part 2: reporter plugins via subprocess + JSON.
///
/// After a run's report has been built, each `--reporter-plugin`
/// command is executed through the shell (`sh -c <command>`) and
/// fed the run's full JSON report — the exact document written to
/// the report file — on stdin. The process additionally inherits
/// summary values as environment variables (on top of the parent
/// environment): `DART_MUTATOR_SCORE` (percent, one decimal, or
/// `n/a`), `DART_MUTATOR_KILLED`, `DART_MUTATOR_SURVIVED` and
/// `DART_MUTATOR_TOTAL`.
///
/// Output contract: the plugin's stdout and stderr are captured and
/// relayed to the tool's stderr with a `[reporter-plugin]` prefix,
/// so machine-readable stdout (the agent reporter's JSONL) is never
/// polluted by plugin output.
///
/// Failure contract: a plugin that exits non-zero, cannot be
/// started, or exceeds [runReporterPlugins]' timeout produces a
/// `[reporter-plugin] WARNING:` line on stderr; the remaining
/// plugins still run and the tool's exit code is unaffected.

/// The result of one reporter plugin invocation.
class ReporterPluginOutcome {
  ReporterPluginOutcome(
    this.command, {
    this.exitCode,
    this.timedOut = false,
    this.spawnError,
  });

  /// The command string as given.
  final String command;

  /// The plugin's exit code, or null when it could not be started.
  final int? exitCode;

  /// Whether the plugin was killed for exceeding the timeout.
  final bool timedOut;

  /// Why the plugin could not be started, when it could not.
  final String? spawnError;

  /// Whether the plugin ran and exited with code 0.
  bool get succeeded => !timedOut && spawnError == null && exitCode == 0;
}

/// Runs each command in [commands], in order, feeding [reportJson]
/// to its stdin and relaying its output through [log] (the CLI
/// passes stderr). Never throws for a plugin failure; inspect the
/// returned outcomes for per-command results.
Future<List<ReporterPluginOutcome>> runReporterPlugins({
  required List<String> commands,
  required String reportJson,
  Map<String, String> environment = const {},
  required void Function(String message) log,
  Duration timeout = const Duration(seconds: 30),
}) async {
  final outcomes = <ReporterPluginOutcome>[];
  for (final command in commands) {
    outcomes.add(
        await _runReporterPlugin(command, reportJson, environment, log, timeout));
  }
  return outcomes;
}

Future<ReporterPluginOutcome> _runReporterPlugin(
  String command,
  String reportJson,
  Map<String, String> environment,
  void Function(String message) log,
  Duration timeout,
) async {
  final Process proc;
  try {
    proc = await Process.start('sh', ['-c', command],
        environment: environment);
  } on ProcessException catch (e) {
    log('[reporter-plugin] WARNING: could not start "$command": '
        '${e.message}');
    return ReporterPluginOutcome(command, spawnError: e.message);
  }
  final outBuf = StringBuffer();
  final errBuf = StringBuffer();
  final outDone = proc.stdout
      .transform(utf8.decoder)
      .listen(outBuf.write, onError: (_) {})
      .asFuture<void>();
  final errDone = proc.stderr
      .transform(utf8.decoder)
      .listen(errBuf.write, onError: (_) {})
      .asFuture<void>();
  // Feed the report without awaiting the flush: a plugin that never
  // reads stdin must not deadlock the run — the timeout below
  // bounds the whole invocation, and a broken pipe is expected when
  // the plugin exits early.
  proc.stdin.write(reportJson);
  unawaited(proc.stdin.close().catchError((_) {}));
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
  for (final line in const LineSplitter().convert(outBuf.toString())) {
    log('[reporter-plugin] $line');
  }
  for (final line in const LineSplitter().convert(errBuf.toString())) {
    log('[reporter-plugin] $line');
  }
  if (timedOut) {
    log('[reporter-plugin] WARNING: "$command" timed out after '
        '${timeout.inSeconds}s and was killed');
  } else if (exitCode != 0) {
    log('[reporter-plugin] WARNING: "$command" exited with code '
        '$exitCode');
  }
  return ReporterPluginOutcome(
    command,
    exitCode: exitCode,
    timedOut: timedOut,
  );
}
