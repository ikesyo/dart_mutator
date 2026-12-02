import 'dart:io';

import 'package:dart_mutator/dart_mutator.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Runner-level tests for analyzer-proven equivalence skips:
/// mutants whose resolved types prove them equivalent are
/// classified Ignored at generation time — never executed, never
/// written to the verdict cache, excluded from the score — while
/// a merely-similar but killable mutant (the keep-right side of
/// `??` over a non-nullable left operand) still runs and dies.
void main() {
  group('equivalence-proven mutants', () {
    late Directory dir;
    late RunSummary summary;

    setUpAll(() async {
      dir = await Directory.systemTemp
          .createTemp('dart_mutator_equivalence_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      Future<void> write(String rel, String content) async {
        final file = File(p.join(dir.path, rel));
        await file.parent.create(recursive: true);
        await file.writeAsString(content);
      }

      await write('pubspec.yaml', '''
name: equivalence_fixture
version: 0.1.0
publish_to: none
environment:
  sdk: ^3.11.0
dev_dependencies:
  test: ^1.25.8
''');
      await write('lib/nulls.dart', '''
class Box {
  int value;
  Box(this.value);
}

int? maybeInt(bool b) => b ? 7 : null;

int coalesceNonNull(Box box) => box.value ?? 3;

int bangNonNull(Box box) => box.value!;

int useMaybe(bool b) => maybeInt(b) ?? -1;

int coalesceIds(int? a, int b) => a ?? b;
''');
      await write('test/nulls_test.dart', '''
import 'package:equivalence_fixture/nulls.dart';
import 'package:test/test.dart';

void main() {
  test('coalesce keeps the left value', () {
    expect(coalesceNonNull(Box(5)), 5);
    expect(coalesceNonNull(Box(3)), 3);
  });
  test('bang returns the value', () {
    expect(bangNonNull(Box(4)), 4);
  });
  test('useMaybe falls back only on null', () {
    expect(useMaybe(true), 7);
    expect(useMaybe(false), -1);
  });
  test('coalesceIds falls back only on null', () {
    expect(coalesceIds(4, 9), 4);
    expect(coalesceIds(null, 9), 9);
  });
}
''');
      final pubGet = await Process.run(
          Platform.resolvedExecutable, ['pub', 'get', '--offline'],
          workingDirectory: dir.path);
      expect(pubGet.exitCode, 0, reason: '${pubGet.stderr}');
      summary = await runMutationTesting(dir.path);
    });

    MutantResult resultFor(bool Function(MutantResult) test) =>
        summary.results.singleWhere(test);

    test('the proven mutants are Ignored with an equivalent: '
        'reason and the equivalent origin', () {
      final keepLeft = resultFor((r) =>
          r.mutant.mutatorName == 'NullCoalesce' &&
          r.mutant.replacement == 'box.value');
      expect(keepLeft.status, MutantStatus.ignored);
      expect(keepLeft.origin, 'equivalent');
      expect(keepLeft.statusReason, startsWith('equivalent:'));
      expect(keepLeft.reused, isFalse);
      expect(keepLeft.durationMs, 0,
          reason: 'no test run was spent on a proven mutant');

      final bang = resultFor(
          (r) => r.mutant.mutatorName == 'NullAssertionRemoval');
      expect(bang.status, MutantStatus.ignored);
      expect(bang.origin, 'equivalent');
      expect(bang.statusReason, startsWith('equivalent:'));

      expect(summary.equivalentIgnored, 2);
      expect(summary.ignored, 2);
    });

    test('the keep-right ?? mutant is NOT skipped: it runs and '
        'is killed', () {
      final keepRight = resultFor((r) =>
          r.mutant.mutatorName == 'NullCoalesce' &&
          r.mutant.replacement == '3');
      expect(keepRight.status, MutantStatus.killed,
          reason: 'Box(5) distinguishes 5 from 3');
      expect(keepRight.origin, isNot('equivalent'));
    });

    test('nullable ?? mutants execute normally (no skip)', () {
      final useMaybeMutants = summary.results
          .where((r) =>
              r.mutant.mutatorName == 'NullCoalesce' &&
              r.mutant.functionName == 'useMaybe')
          .toList();
      expect(useMaybeMutants, hasLength(2));
      for (final r in useMaybeMutants) {
        expect(r.origin, isNot('equivalent'));
        expect(r.status, isNot(MutantStatus.ignored));
      }
    });

    test('equivalence verdicts are excluded from the score and '
        'never written to the verdict cache', () async {
      final scored = summary.killed + summary.survived;
      expect(summary.scorePercent, 100 * summary.killed / scored);
      final cache = await ResultCache.load(dir.path);
      final equivalentIds = summary.results
          .where((r) => r.origin == 'equivalent')
          .map((r) => r.mutant.id);
      for (final id in equivalentIds) {
        expect(cache.entries.containsKey(id), isFalse,
            reason: 'proofs are re-derived per run, not cached');
      }
    });

    test('the agent reporter carries the proven mutants as '
        'ignored records with the proof as reason', () {
      final records = buildAgentRecords(summary)
          .where((r) => r['type'] == 'ignored')
          .toList();
      expect(records, hasLength(2));
      for (final record in records) {
        expect(record['equivalent'], isTrue);
        expect(record['status'], 'Ignored');
        expect(record['reason'], startsWith('equivalent:'));
      }
    });

    test('coverage collection never probes the proven mutants',
        timeout: const Timeout(Duration(minutes: 5)), () async {
      // force: with a warm verdict cache nothing would be
      // pending, the coverage phase would not run at all, and
      // the cache assertions below would be vacuous.
      final covered =
          await runMutationTesting(dir.path, coverage: true, force: true);
      final keepLeft = covered.results.singleWhere((r) =>
          r.mutant.mutatorName == 'NullCoalesce' &&
          r.mutant.replacement == 'box.value');
      expect(keepLeft.status, MutantStatus.ignored);
      expect(keepLeft.origin, 'equivalent');
      // The keep-left mutant is probe-eligible by shape (a
      // property read and a literal), so collection would have
      // evaluated its replacement — running the `value` getter an
      // extra time — and written its id into the coverage cache,
      // for a mutant that is never judged. It must be filtered
      // out before the probe set is built. Collection is not
      // vacuous here: coalesceIds' keep-right mutant (an
      // identifier kept for an identical type) stays
      // probe-eligible and is collected. (The fixture's other
      // ?? keep-right, the literal `3`, is type-changing under
      // the operand whitelist and no longer probed.)
      final cache = await ResultCache.load(dir.path);
      expect(cache.coverage, isNotEmpty,
          reason: 'collection did run for the other probed mutants');
      for (final entry in cache.coverage.values) {
        expect(entry.functionHashes.keys,
            isNot(contains(keepLeft.mutant.id)));
        for (final ids in entry.reachedByCase.values) {
          expect(ids, isNot(contains(keepLeft.mutant.id)));
        }
      }
    });

    test('a second run re-derives the same classification',
        timeout: const Timeout(Duration(minutes: 5)), () async {
      final again = await runMutationTesting(dir.path);
      expect(again.equivalentIgnored, 2);
      final keepLeft = again.results.singleWhere((r) =>
          r.mutant.mutatorName == 'NullCoalesce' &&
          r.mutant.replacement == 'box.value');
      expect(keepLeft.status, MutantStatus.ignored);
      expect(keepLeft.reused, isFalse,
          reason: 'equivalence results never come from the cache');
    });
  });
}
