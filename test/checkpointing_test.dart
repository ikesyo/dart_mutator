import 'dart:convert';
import 'dart:io';

import 'package:dart_mutator/dart_mutator.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('verdict checkpointing', () {
    late Directory dir;
    late File cacheFile;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('dart_mutator_checkpoint');
      addTearDown(() => dir.delete(recursive: true));
      cacheFile = File(p.join(dir.path, '.dart_mutator', 'cache.json'));
    });

    test('checkpointed verdicts survive without a final save', () async {
      final cache =
          ResultCache(cacheFile, checkpointInterval: Duration.zero);
      final mutants = generateMutants(
          'lib/a.dart', 'int f(int a, int b) => a + b * 2;\n');
      expect(mutants.length, greaterThan(1));
      for (final m in mutants) {
        cache.store(m, MutantStatus.killed, 'tests-hash',
            killedBy: ['test/a_test.dart'],
            coveredBy: ['test/a_test.dart']);
        cache.checkpoint();
      }
      // No save() call: an interruption here loses nothing that
      // was checkpointed. Reload from disk and compare.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final reloaded = await ResultCache.load(dir.path);
      expect(reloaded.entries.length, mutants.length);
      for (final m in mutants) {
        expect(reloaded.entries[m.id]!.status, MutantStatus.killed);
        expect(reloaded.entries[m.id]!.killedBy, ['test/a_test.dart']);
      }
    });

    test('checkpoint is throttled by the interval', () async {
      final cache = ResultCache(cacheFile,
          checkpointInterval: const Duration(minutes: 5));
      final mutant =
          generateMutants('lib/a.dart', 'int f(int a) => a + 1;\n').first;
      cache.store(mutant, MutantStatus.survived, 'h');
      cache.checkpoint();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(await cacheFile.exists(), isFalse,
          reason: 'within the interval no checkpoint write happens');
      await cache.save();
      expect(await cacheFile.exists(), isTrue);
      final reloaded = await ResultCache.load(dir.path);
      expect(reloaded.entries[mutant.id]!.status, MutantStatus.survived);
    });

    test('a cache written without a judging version loads as '
        'empty, and the discard is logged', () async {
      // Caches saved before judging semantics were versioned have
      // no 'judgingVersion' field: their verdicts may have been
      // produced under rules the current code no longer applies
      // (e.g. a weak Survived recorded before the operand-swap
      // routing fixes), and the mutant ids are unchanged, so the
      // entries must not be reused.
      await cacheFile.parent.create(recursive: true);
      await cacheFile.writeAsString(jsonEncode({
        'version': 3,
        'entries': {
          'lib/a.dart::f|path|ArithmeticOperator|+->-': {
            'status': 'Survived',
            'functionHash': 'fh',
            'testsHash': 'th',
            'killedBy': <String>[],
            'coveredBy': ['test/a_test.dart'],
            'complete': false,
            'origin': 'weak',
          },
        },
      }));
      final messages = <String>[];
      final reloaded =
          await ResultCache.load(dir.path, log: messages.add);
      expect(reloaded.entries, isEmpty);
      expect(messages.join('\n'), contains('verdict cache discarded'));
    });

    test('a cache written under an old judging version loads as '
        'empty', () async {
      await cacheFile.parent.create(recursive: true);
      await cacheFile.writeAsString(jsonEncode({
        'version': 3,
        'judgingVersion': ResultCache.judgingSemanticsVersion - 1,
        'entries': {
          'lib/a.dart::f|path|ArithmeticOperator|+->-': {
            'status': 'Killed',
            'functionHash': 'fh',
            'testsHash': 'th',
            'killedBy': ['test/a_test.dart'],
            'coveredBy': ['test/a_test.dart'],
            'complete': false,
            'origin': 'classic',
          },
        },
      }));
      final reloaded = await ResultCache.load(dir.path);
      expect(reloaded.entries, isEmpty);
    });

    test('save stamps the current judging version and the '
        'verdicts reload', () async {
      final cache = ResultCache(cacheFile);
      final mutant =
          generateMutants('lib/a.dart', 'int f(int a) => a + 1;\n').first;
      cache.store(mutant, MutantStatus.killed, 'h');
      await cache.save();
      final decoded = jsonDecode(await cacheFile.readAsString())
          as Map<String, dynamic>;
      expect(decoded['judgingVersion'],
          ResultCache.judgingSemanticsVersion);
      final reloaded = await ResultCache.load(dir.path);
      expect(reloaded.entries[mutant.id]!.status, MutantStatus.killed);
    });

    test('save is atomic: valid JSON, no temp file left', () async {
      final cache = ResultCache(cacheFile);
      final mutant =
          generateMutants('lib/a.dart', 'int f(int a) => a + 1;\n').first;
      cache.store(mutant, MutantStatus.killed, 'h');
      await cache.save();
      final decoded = jsonDecode(await cacheFile.readAsString());
      expect(decoded, isA<Map<String, dynamic>>());
      expect(await File('${cacheFile.path}.tmp').exists(), isFalse);
    });
  });
}
