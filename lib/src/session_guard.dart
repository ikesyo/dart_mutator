import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Kill-residue protection for the tool's in-place file rewrites
/// (batch 6).
///
/// Every execution path (classic mutant runs, the pre-run compile
/// check, schemata sessions, weak/coverage probe instrumentation)
/// rewrites a target lib file in place and restores it in a
/// `finally`. That covers exceptions and ordinary failures, but not
/// the process being killed (`kill -9`, power loss) mid-mutation:
/// the mutated file would stay on disk and silently corrupt the
/// user's working tree.
///
/// [SessionGuard] closes that hole with a session marker +
/// per-file backups under `<target>/.dart_mutator/`:
///
/// - [SessionGuard.begin] runs at the start of every run. When a
///   marker from a previous session exists and its pid is dead, the
///   listed files are restored from their backups (with a warning)
///   before anything else reads them. When the pid is alive,
///   [ConcurrentSessionException] is thrown instead — two runs must
///   never rewrite the same target at once.
/// - Execution code calls [protect] before the first rewrite of a
///   file (the guard writes the backup + marker entry) and
///   [release] after the file has been restored. Protection is
///   depth-counted, so nested phases cannot drop each other's
///   safety net; the *first* content seen is the one kept as the
///   original.
/// - [SessionGuard.emergencyRestoreSync] is the signal-handler
///   path (SIGINT/SIGTERM in cli.dart): it writes the originals
///   back synchronously and removes the marker + backups.
/// - Generated files a run creates (batch 9's aggregated test
///   entrypoint) are registered with [trackEphemeral]: they are
///   listed in the marker, deleted on [end] / signal restore,
///   and removed with a warning by the next run's recovery when
///   the creating run was killed first.
///
/// The marker is replaced atomically (temp file + rename), and is
/// written *before* the first mutation of a file, so a kill at any
/// later point leaves enough state to restore. Pid liveness uses
/// `kill -0` (POSIX); pid reuse after a reboot is a theoretical
/// false-positive for the concurrency check, accepted and
/// documented.
class SessionGuard {
  SessionGuard._(this.targetDir);

  /// Absolute, normalized target package directory.
  final String targetDir;

  /// Target-relative path -> nesting depth of [protect] calls.
  final _depth = <String, int>{};

  /// Target-relative path -> original content (first seen).
  final _originals = <String, String>{};

  /// Target-relative paths of generated files the run creates and
  /// must not leave behind (batch 9: the aggregated test
  /// entrypoint). Unlike protected files they have no original
  /// content to restore — cleanup means deletion. They are listed
  /// in the session marker so a killed run's copies are removed
  /// (with a warning) by the next run's [recoverResidue], exactly
  /// like mutated files are restored.
  final _ephemeral = <String>{};

  static SessionGuard? _current;

  /// The guard of the run currently executing in this process, if
  /// any. Execution helpers (runner, pre-checker, schemata/probe
  /// sessions) protect their rewrites through this instance.
  static SessionGuard? get current => _current;

  File get markerFile =>
      File(p.join(targetDir, '.dart_mutator', 'active-session.json'));

  Directory get _backupDir =>
      Directory(p.join(targetDir, '.dart_mutator', 'session-backups'));

  File _backupFile(String rel) =>
      File(p.join(_backupDir.path, '$rel.bak'));

  static String _normalize(String dir) => p.normalize(p.absolute(dir));

  /// Whether a process with [processId] exists. Our own pid always
  /// counts as alive.
  static bool pidAliveSync(int processId) {
    if (processId == pid) return true;
    if (processId <= 0) return false;
    try {
      return Process.runSync('kill', ['-0', '$processId']).exitCode == 0;
    } on Object {
      return false;
    }
  }

  static Future<bool> pidAlive(int processId) async {
    if (processId == pid) return true;
    if (processId <= 0) return false;
    try {
      final result = await Process.run('kill', ['-0', '$processId']);
      return result.exitCode == 0;
    } on Object {
      return false;
    }
  }

  Map<String, Object?>? _readMarker() {
    try {
      if (!markerFile.existsSync()) return null;
      final decoded = jsonDecode(markerFile.readAsStringSync());
      return decoded is Map<String, Object?> ? decoded : null;
    } on Object {
      return null;
    }
  }

  void _writeMarker() {
    markerFile.parent.createSync(recursive: true);
    final content = const JsonEncoder.withIndent('  ').convert({
      'pid': pid,
      'startedAt': DateTime.now().toUtc().toIso8601String(),
      'files': [
        for (final rel in _originals.keys)
          {'file': rel, 'backup': p.relative(_backupFile(rel).path, from: targetDir)},
      ],
      'ephemeral': [..._ephemeral]..sort(),
    });
    final tmp = File('${markerFile.path}.tmp.$pid');
    tmp.writeAsStringSync(content);
    tmp.renameSync(markerFile.path);
  }

  void _deleteMarkerAndBackups() {
    try {
      if (markerFile.existsSync()) markerFile.deleteSync();
    } on Object {
      // Best effort: a leftover marker is recovered next run.
    }
    try {
      if (_backupDir.existsSync()) {
        _backupDir.deleteSync(recursive: true);
      }
    } on Object {
      // Best effort, same reasoning.
    }
  }

  /// Restores files listed in a leftover marker whose owner is
  /// dead, warning about each one, and removes marker + backups.
  /// Does nothing when no marker exists or its owner is alive
  /// (that session owns the target; [begin] will refuse to start).
  /// A corrupt marker is removed with a warning — its backups can
  /// still be found under `session-backups/` if a human needs them,
  /// but without the file list there is nothing safe to automate.
  static Future<void> recoverResidue(
    String targetDir, {
    required void Function(String message) warn,
  }) async {
    final guard = SessionGuard._(_normalize(targetDir));
    if (!guard.markerFile.existsSync()) return;
    final marker = guard._readMarker();
    if (marker == null) {
      warn('dart_mutator: found a corrupt session marker at '
          '${guard.markerFile.path}; removing it. Any files listed '
          'in ${_backupDirOf(guard)} could not be restored '
          'automatically.');
      guard._deleteMarkerAndBackups();
      return;
    }
    final ownerPid = (marker['pid'] as num?)?.toInt() ?? -1;
    if (ownerPid != pid && await pidAlive(ownerPid)) return;
    final ephemeral = marker['ephemeral'];
    if (ephemeral is List) {
      for (final rel in ephemeral) {
        if (rel is! String) continue;
        final file = File(p.join(guard.targetDir, rel));
        try {
          if (file.existsSync()) {
            file.deleteSync();
            warn('dart_mutator: removed $rel, a generated file '
                'left behind by an interrupted run (pid $ownerPid).');
          }
        } on Object catch (e) {
          warn('dart_mutator: failed to remove $rel, a generated '
              'file left behind by an interrupted run (pid '
              '$ownerPid): $e');
        }
      }
    }
    final files = marker['files'];
    if (files is List) {
      for (final entry in files) {
        if (entry is! Map) continue;
        final rel = entry['file'];
        final backup = entry['backup'];
        if (rel is! String || backup is! String) continue;
        final backupFile = File(p.join(guard.targetDir, backup));
        final targetFile = File(p.join(guard.targetDir, rel));
        try {
          if (backupFile.existsSync()) {
            await targetFile.writeAsString(
                await backupFile.readAsString());
            warn('dart_mutator: restored $rel from a backup left by '
                'an interrupted run (pid $ownerPid); the file had '
                'been left in a mutated state.');
          } else {
            warn('dart_mutator: session marker from an interrupted '
                'run (pid $ownerPid) lists $rel, but its backup is '
                'missing; the file could not be restored.');
          }
        } on Object catch (e) {
          warn('dart_mutator: failed to restore $rel from the '
              'backup of an interrupted run (pid $ownerPid): $e');
        }
      }
    }
    guard._deleteMarkerAndBackups();
  }

  static String _backupDirOf(SessionGuard guard) => guard._backupDir.path;

  /// Starts the session for [targetDir]: recovers residue from a
  /// dead previous session, refuses to start when a live session
  /// owns the target, then claims the target with a fresh marker.
  static Future<SessionGuard> begin(
    String targetDir, {
    required void Function(String message) warn,
  }) async {
    final guard = SessionGuard._(_normalize(targetDir));
    await recoverResidue(guard.targetDir, warn: warn);
    if (guard.markerFile.existsSync()) {
      // Recovery left the marker in place: a live session owns it.
      final marker = guard._readMarker();
      final ownerPid = (marker?['pid'] as num?)?.toInt() ?? -1;
      throw ConcurrentSessionException(guard.targetDir, ownerPid);
    }
    guard._writeMarker();
    _current = guard;
    return guard;
  }

  /// Registers [rel] (target-relative) as about to be rewritten,
  /// with [originalContent] the content to restore. The first call
  /// for a file writes its backup and marker entry; nested calls
  /// only bump the depth. Call [release] once per [protect] after
  /// the file has been restored.
  void protect(String rel, String originalContent) {
    final depth = _depth[rel] ?? 0;
    if (depth == 0) {
      _originals[rel] = originalContent;
      final backup = _backupFile(rel);
      backup.parent.createSync(recursive: true);
      backup.writeAsStringSync(originalContent);
      _writeMarker();
    }
    _depth[rel] = depth + 1;
  }

  /// Drops one level of protection for [rel]; at depth zero the
  /// backup and marker entry are removed.
  void release(String rel) {
    final depth = _depth[rel] ?? 0;
    if (depth <= 1) {
      _depth.remove(rel);
      if (_originals.remove(rel) != null) {
        final backup = _backupFile(rel);
        try {
          if (backup.existsSync()) backup.deleteSync();
        } on Object {
          // A leftover backup is harmless; the marker no longer
          // lists the file, and end() sweeps the directory.
        }
        _writeMarker();
      }
    } else {
      _depth[rel] = depth - 1;
    }
  }

  /// Registers [rel] (target-relative) as a generated file this
  /// run created and must not leave behind: it is added to the
  /// session marker, deleted by [restoreAllSync] (hence by [end]
  /// and by the signal handlers), and — if the process is killed
  /// first — removed with a warning by the next run's
  /// [recoverResidue]. Idempotent.
  void trackEphemeral(String rel) {
    if (_ephemeral.add(rel)) _writeMarker();
  }

  /// Synchronously restores every currently protected file,
  /// deletes every tracked generated file, and removes marker +
  /// backups. Used by signal handlers, where no async work is
  /// possible, and by [end] as a safety net.
  void restoreAllSync() {
    for (final entry in _originals.entries) {
      try {
        File(p.join(targetDir, entry.key))
            .writeAsStringSync(entry.value);
      } on Object {
        // Best effort: nothing more can be done from a signal
        // handler; the marker recovery on the next run is the
        // second line of defence — but we are about to delete the
        // marker, so this really is best effort only.
      }
    }
    for (final rel in _ephemeral) {
      try {
        final file = File(p.join(targetDir, rel));
        if (file.existsSync()) file.deleteSync();
      } on Object {
        // Best effort, same reasoning as above; the next run's
        // recovery (or the aggregator's own leftover check) is
        // the second line of defence.
      }
    }
    _depth.clear();
    _originals.clear();
    _ephemeral.clear();
    _deleteMarkerAndBackups();
  }

  /// Emergency restore for signal handlers (see cli.dart).
  static void emergencyRestoreSync() {
    _current?.restoreAllSync();
  }

  /// Ends the session: restores anything still protected (there
  /// should be nothing — every phase restores + releases its own
  /// files; this is the safety net for escaped exceptions) and
  /// removes marker + backups.
  Future<void> end() async {
    restoreAllSync();
    if (_current == this) _current = null;
  }
}

/// Thrown by [SessionGuard.begin] when another live dart_mutator
/// run owns the target. The CLI maps this to exit code 3.
class ConcurrentSessionException implements Exception {
  ConcurrentSessionException(this.targetDir, this.ownerPid);

  final String targetDir;
  final int ownerPid;

  @override
  String toString() => 'another dart_mutator run (pid $ownerPid) is '
      'already in progress on $targetDir; refusing to start. If that '
      'run is gone, its session marker will be recovered (and its '
      'files restored) on the next start.';
}
