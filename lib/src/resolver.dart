import 'dart:io';

import 'package:analyzer/dart/analysis/analysis_context.dart';
import 'package:analyzer/dart/analysis/analysis_context_collection.dart';
import 'package:analyzer/dart/analysis/results.dart';
import 'package:analyzer/diagnostic/diagnostic.dart';
import 'package:path/path.dart' as p;

import 'mutant.dart';
import 'session_guard.dart';

/// Error signature used for baseline-vs-mutant comparison: the error
/// code's unique name plus its message text. Offsets are deliberately
/// excluded — a mutant shifts offsets inside its function, and the
/// same pre-existing error should still match.
String errorSignature(Diagnostic diagnostic) =>
    '${diagnostic.diagnosticCode.lowerCaseUniqueName}: '
    '${diagnostic.problemMessage.messageText(includeUrl: false)}';

/// The signatures in [mutantSignatures] that are not accounted for
/// by [baselineSignatures] (multiset difference). Returns the new
/// signatures, in file order.
List<String> newErrorSignatures(
    List<String> baselineSignatures, List<String> mutantSignatures) {
  final remaining = <String, int>{};
  for (final sig in baselineSignatures) {
    remaining.update(sig, (c) => c + 1, ifAbsent: () => 1);
  }
  final fresh = <String>[];
  for (final sig in mutantSignatures) {
    final count = remaining[sig] ?? 0;
    if (count > 0) {
      remaining[sig] = count - 1;
    } else {
      fresh.add(sig);
    }
  }
  return fresh;
}

/// Resolved-unit access to a target package, via the public analyzer
/// API (`AnalysisContextCollection`). Created once per run; the first
/// resolution pays the context/SDK setup cost (seconds), later ones
/// are tens of milliseconds.
class ResolvedTarget {
  ResolvedTarget._(this.targetDir, this._collection, this._context);

  /// Absolute, normalized target package directory.
  final String targetDir;
  final AnalysisContextCollection _collection;
  final AnalysisContext _context;

  /// Creates a [ResolvedTarget] for [targetDir], or returns null when
  /// the target has not been pub-get'ed (no
  /// `.dart_tool/package_config.json`) — callers then fall back to
  /// syntactic generation and skip the pre-run compile check.
  /// [probeFile] is any target-relative Dart file inside the package,
  /// used to locate the analysis context.
  static Future<ResolvedTarget?> tryCreate(String targetDir,
      {required String probeFile}) async {
    final abs = p.normalize(p.absolute(targetDir));
    if (!await File(p.join(abs, '.dart_tool', 'package_config.json'))
        .exists()) {
      return null;
    }
    try {
      final collection = AnalysisContextCollection(includedPaths: [abs]);
      final context = collection.contextFor(p.join(abs, probeFile));
      return ResolvedTarget._(abs, collection, context);
    } on Object {
      return null;
    }
  }

  String absolutePath(String targetRelative) =>
      p.normalize(p.join(targetDir, targetRelative));

  /// Set once any resolution call throws. package:analyzer can fail
  /// *hard* (an unhandled exception, not an error result) on code
  /// using language features newer than the pinned analyzer
  /// supports: under analyzer 7.7.1, summarizing Flutter SDK
  /// sources that use dot shorthands (Dart 3.10) threw
  /// `Missing implementation of visitDotShorthandPropertyAccess`
  /// inside summary2 (batch 6). Analyzer 13 understands that
  /// syntax, but the safety net stays: when resolution fails the
  /// whole target degrades gracefully — this and all later
  /// resolutions return null, so generation falls back to
  /// syntactic per file and the pre-run compile check disables
  /// itself (its mutants are judged by test runs instead).
  bool _resolutionBroken = false;
  bool get resolutionBroken => _resolutionBroken;

  /// The resolved unit for [targetRelative], or null when the file is
  /// not part of a library in this context (part files, missing files),
  /// or when resolution failed (see [resolutionBroken]).
  Future<ResolvedUnitResult?> resolvedUnit(String targetRelative) async {
    if (_resolutionBroken) return null;
    try {
      final result = await _context.currentSession
          .getResolvedUnit(absolutePath(targetRelative));
      return result is ResolvedUnitResult ? result : null;
    } on Object {
      _resolutionBroken = true;
      return null;
    }
  }

  /// Severity-ERROR analysis errors of [targetRelative] as it
  /// currently stands on disk, or null when it cannot be resolved.
  Future<List<Diagnostic>?> errorsOf(String targetRelative) async {
    final result = await resolvedUnit(targetRelative);
    if (result == null) return null;
    return result.diagnostics
        .where((e) => e.severity == Severity.error)
        .toList();
  }

  /// Tells the context that [targetRelative] changed on disk and
  /// waits until a fresh session is available. A failure here marks
  /// resolution broken (see [resolutionBroken]); callers then treat
  /// the file as unresolvable rather than crashing the run.
  Future<void> fileChanged(String targetRelative) async {
    if (_resolutionBroken) return;
    try {
      _context.changeFile(absolutePath(targetRelative));
      await _context.applyPendingFileChanges();
    } on Object {
      _resolutionBroken = true;
    }
  }

  void dispose() => _collection.dispose();
}

/// Pre-run compile check: for each mutant, writes the mutated file in
/// place, re-resolves it, and reports whether the mutant introduces
/// NEW severity-ERROR analysis errors compared to the unmutated file.
/// The file is always restored (and the context notified again).
///
/// Measured on this VM: ~45 ms per check after the first resolution,
/// vs several seconds for a `dart test` run — see README.
class PreChecker {
  PreChecker(this._resolved);

  final ResolvedTarget _resolved;
  final _baselineErrors = <String, List<Diagnostic>?>{};

  /// Total time spent in [check] calls and how many mutants were
  /// checked, for cost reporting.
  int totalCheckMs = 0;
  int checkedCount = 0;

  Future<List<Diagnostic>?> _baseline(String file) async {
    if (!_baselineErrors.containsKey(file)) {
      _baselineErrors[file] = await _resolved.errorsOf(file);
    }
    return _baselineErrors[file];
  }

  static List<String> _signatures(List<Diagnostic> diagnostics) =>
      diagnostics.map(errorSignature).toList();

  /// Returns the first new error's message when [mutant] does not
  /// compile, or null when it compiles (or when the check is not
  /// possible for this file, e.g. it cannot be resolved — then the
  /// mutant is left for the test run to judge, as before batch 2).
  Future<String?> check(Mutant mutant, String originalSource) async {
    final baseline = await _baseline(mutant.file);
    if (baseline == null) return null;
    final sw = Stopwatch()..start();
    final file = File(_resolved.absolutePath(mutant.file));
    final guard = SessionGuard.current;
    guard?.protect(mutant.file, originalSource);
    try {
      await file.writeAsString(mutant.applyTo(originalSource));
      await _resolved.fileChanged(mutant.file);
      final errors = await _resolved.errorsOf(mutant.file);
      if (errors == null) return null;
      final fresh =
          newErrorSignatures(_signatures(baseline), _signatures(errors));
      return fresh.isEmpty ? null : fresh.first;
    } finally {
      await file.writeAsString(originalSource);
      guard?.release(mutant.file);
      await _resolved.fileChanged(mutant.file);
      sw.stop();
      totalCheckMs += sw.elapsedMilliseconds;
      checkedCount++;
    }
  }

  /// Whole-source variant of [check], used by mutation schemata to
  /// validate an instrumented file before trusting it: writes
  /// [newSource] over [file], re-resolves, and diffs the errors
  /// against the unmutated file's baseline. Returns a record
  /// `(checked, firstNewError)`: `checked` is false when the check
  /// could not be performed at all (file not resolvable) — callers
  /// that need the guarantee (schemata) must treat that as failure.
  /// The file is always restored to [originalSource].
  Future<(bool, String?)> checkSource(
      String file, String newSource, String originalSource) async {
    final baseline = await _baseline(file);
    if (baseline == null) return (false, null);
    final diskFile = File(_resolved.absolutePath(file));
    final guard = SessionGuard.current;
    guard?.protect(file, originalSource);
    try {
      await diskFile.writeAsString(newSource);
      await _resolved.fileChanged(file);
      final errors = await _resolved.errorsOf(file);
      if (errors == null) return (false, null);
      final fresh =
          newErrorSignatures(_signatures(baseline), _signatures(errors));
      return (true, fresh.isEmpty ? null : fresh.first);
    } finally {
      await diskFile.writeAsString(originalSource);
      guard?.release(file);
      await _resolved.fileChanged(file);
    }
  }
}
