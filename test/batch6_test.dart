import 'dart:convert';
import 'dart:io';

import 'package:dart_mutator/dart_mutator.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Batch 6: SessionGuard (kill-residue protection).
void main() {
  group('SessionGuard', () {
    late Directory tmp;
    late File libFile;
    const original = 'int f() => 1;\n';
    const mutated = 'int f() => 2;\n';

    File markerOf(Directory dir) =>
        File(p.join(dir.path, '.dart_mutator', 'active-session.json'));
    File backupOf(Directory dir) => File(p.join(
        dir.path, '.dart_mutator', 'session-backups', 'lib', 'a.dart.bak'));

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('dart_mutator_b6');
      libFile = File(p.join(tmp.path, 'lib', 'a.dart'));
      await libFile.parent.create(recursive: true);
      await libFile.writeAsString(original);
    });

    tearDown(() async {
      // Never leak a process-wide guard into other tests.
      await SessionGuard.current?.end();
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    test('begin claims the target with a marker naming our pid', () async {
      final guard = await SessionGuard.begin(tmp.path, warn: (_) {});
      expect(markerOf(tmp).existsSync(), isTrue);
      final marker =
          jsonDecode(await markerOf(tmp).readAsString()) as Map;
      expect(marker['pid'], pid);
      expect(marker['files'], isEmpty);
      await guard.end();
      expect(markerOf(tmp).existsSync(), isFalse);
    });

    test('protect writes a backup + marker entry; release removes both',
        () async {
      final guard = await SessionGuard.begin(tmp.path, warn: (_) {});
      guard.protect('lib/a.dart', original);
      expect(backupOf(tmp).existsSync(), isTrue);
      expect(await backupOf(tmp).readAsString(), original);
      var marker = jsonDecode(await markerOf(tmp).readAsString()) as Map;
      expect((marker['files'] as List).single['file'], 'lib/a.dart');

      await libFile.writeAsString(mutated);
      await libFile.writeAsString(original); // the phase restores
      guard.release('lib/a.dart');
      expect(backupOf(tmp).existsSync(), isFalse);
      marker = jsonDecode(await markerOf(tmp).readAsString()) as Map;
      expect(marker['files'], isEmpty);
      await guard.end();
    });

    test('nested protect keeps the first original; depth-counted release',
        () async {
      final guard = await SessionGuard.begin(tmp.path, warn: (_) {});
      guard.protect('lib/a.dart', original);
      guard.protect('lib/a.dart', mutated); // must NOT overwrite
      expect(await backupOf(tmp).readAsString(), original);
      guard.release('lib/a.dart');
      expect(backupOf(tmp).existsSync(), isTrue,
          reason: 'one release only drops one nesting level');
      guard.release('lib/a.dart');
      expect(backupOf(tmp).existsSync(), isFalse);
      await guard.end();
    });

    test('restoreAllSync writes originals back and cleans up', () async {
      final guard = await SessionGuard.begin(tmp.path, warn: (_) {});
      guard.protect('lib/a.dart', original);
      await libFile.writeAsString(mutated);
      guard.restoreAllSync();
      expect(await libFile.readAsString(), original);
      expect(markerOf(tmp).existsSync(), isFalse);
      expect(backupOf(tmp).existsSync(), isFalse);
      await guard.end();
    });

    /// Writes a session marker + backup as a previous (now dead or
    /// alive) run would have left them, with the lib file mutated.
    Future<void> plantResidue(int ownerPid) async {
      await backupOf(tmp).parent.create(recursive: true);
      await backupOf(tmp).writeAsString(original);
      await markerOf(tmp).writeAsString(jsonEncode({
        'pid': ownerPid,
        'startedAt': '2026-11-21T00:00:00.000Z',
        'files': [
          {
            'file': 'lib/a.dart',
            'backup': '.dart_mutator/session-backups/lib/a.dart.bak',
          },
        ],
      }));
      await libFile.writeAsString(mutated);
    }

    Future<int> deadPid() async {
      final proc = await Process.start('sleep', ['0.05']);
      final dead = proc.pid;
      await proc.exitCode;
      expect(SessionGuard.pidAliveSync(dead), isFalse);
      return dead;
    }

    test('begin restores files left mutated by a killed run', () async {
      await plantResidue(await deadPid());
      final warnings = <String>[];
      final guard = await SessionGuard.begin(tmp.path, warn: warnings.add);
      expect(await libFile.readAsString(), original);
      expect(warnings.single, contains('restored lib/a.dart'));
      expect(warnings.single, contains('interrupted run'));
      // Our own session has replaced the stale marker.
      final marker =
          jsonDecode(await markerOf(tmp).readAsString()) as Map;
      expect(marker['pid'], pid);
      await guard.end();
    });

    test('recoverResidue alone heals the target without claiming it',
        () async {
      await plantResidue(await deadPid());
      final warnings = <String>[];
      await SessionGuard.recoverResidue(tmp.path, warn: warnings.add);
      expect(await libFile.readAsString(), original);
      expect(markerOf(tmp).existsSync(), isFalse);
      expect(warnings, hasLength(1));
    });

    test('begin refuses to start while a live run owns the target',
        () async {
      final sleeper = await Process.start('sleep', ['30']);
      try {
        await plantResidue(sleeper.pid);
        expect(
          () => SessionGuard.begin(tmp.path, warn: (_) {}),
          throwsA(isA<ConcurrentSessionException>()),
        );
        // And recovery must not touch a live owner's files either.
        await SessionGuard.recoverResidue(tmp.path, warn: (_) {});
        expect(await libFile.readAsString(), mutated);
        expect(markerOf(tmp).existsSync(), isTrue);
      } finally {
        sleeper.kill(ProcessSignal.sigkill);
        await sleeper.exitCode;
      }
    });

    test('pidAliveSync: own pid alive, bogus pid not', () {
      expect(SessionGuard.pidAliveSync(pid), isTrue);
      expect(SessionGuard.pidAliveSync(-1), isFalse);
    });
  });
}
