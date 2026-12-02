import 'dart:io';

import 'package:dart_mutator/dart_mutator.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Batch 8: `--jobs` parallelism for the two phases that never
/// rewrite sources — schemata driver evaluation and per-case
/// coverage collection. The pinned property is determinism:
/// verdicts, case-level kill/cover data and the JSON report
/// (modulo per-mutant durations) are identical for jobs=1 and
/// jobs=N, because outcomes are assembled and recorded in mutant
/// order, never completion order.

const _libSource = '''
int add(int a, int b) => a + b;

int sub(int a, int b) => a - b;

int mul(int a, int b) => a * b;

bool atLeast(int a, int b) => a >= b;

bool both(bool a, bool b) => a && b;
''';

const _testSource = '''
import 'package:jobs_fixture/calc.dart';
import 'package:test/test.dart';

void main() {
  test('add sums', () {
    expect(add(1, 2), 3);
    expect(add(-1, 1), 0);
  });
  test('sub subtracts', () {
    expect(sub(5, 3), 2);
  });
  test('mul multiplies', () {
    expect(mul(3, 4), 12);
  });
  test('atLeast above', () {
    expect(atLeast(5, 3), isTrue);
  });
  test('atLeast below', () {
    expect(atLeast(2, 3), isFalse);
  });
  test('both true', () {
    expect(both(true, true), isTrue);
  });
  test('both mixed', () {
    expect(both(true, false), isFalse);
    expect(both(false, true), isFalse);
  });
}
''';

/// A fresh copy of the fixture package (own temp dir + own
/// `pub get`, so the two runs share no cache and no package
/// config).
Future<Directory> _makeFixture() async {
  final dir = await Directory.systemTemp.createTemp('dart_mutator_b8');
  addTearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });
  Future<void> write(String rel, String content) async {
    final file = File(p.join(dir.path, rel));
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
  }

  await write('pubspec.yaml', '''
name: jobs_fixture
version: 0.1.0
publish_to: none
environment:
  sdk: ^3.11.0
dev_dependencies:
  test: ^1.25.8
''');
  await write('lib/calc.dart', _libSource);
  await write('test/calc_test.dart', _testSource);
  final pubGet = await Process.run(
      Platform.resolvedExecutable, ['pub', 'get', '--offline'],
      workingDirectory: dir.path);
  expect(pubGet.exitCode, 0, reason: '${pubGet.stderr}');
  return dir;
}

Map<String, String> _verdicts(RunSummary summary) => {
      for (final r in summary.results) r.mutant.id: r.status.name,
    };

/// The report with every `duration` value zeroed: durations are
/// wall-clock measurements and the only field allowed to differ
/// between a jobs=1 and a jobs=N run.
Object? _stripDurations(Object? node) {
  if (node is Map) {
    return <String, Object?>{
      for (final e in node.entries)
        '${e.key}': e.key == 'duration' ? 0 : _stripDurations(e.value),
    };
  }
  if (node is List) return [for (final e in node) _stripDurations(e)];
  return node;
}

Map<String, Object?> _reportOf(Directory dir, RunSummary summary) {
  final report = buildReport(dir.path, summary, {'lib/calc.dart': _libSource});
  return _stripDurations(report) as Map<String, Object?>;
}

void main() {
  group('bounded pool', () {
    test('results are in task order, not completion order', () async {
      final results = await runPooled(6, (i) async {
        // Later tasks finish first.
        await Future<void>.delayed(Duration(milliseconds: (6 - i) * 10));
        return i * 10;
      }, limit: 3);
      expect(results, [0, 10, 20, 30, 40, 50]);
    });

    test('never exceeds the limit, and reaches it', () async {
      var active = 0;
      var maxActive = 0;
      await runPooled(6, (i) async {
        active++;
        if (active > maxActive) maxActive = active;
        await Future<void>.delayed(const Duration(milliseconds: 30));
        active--;
      }, limit: 2);
      expect(maxActive, 2);
    });

    test('limit 1 is strictly sequential', () async {
      final started = <int>[];
      var active = 0;
      var maxActive = 0;
      await runPooled(4, (i) async {
        started.add(i);
        active++;
        if (active > maxActive) maxActive = active;
        await Future<void>.delayed(const Duration(milliseconds: 5));
        active--;
      }, limit: 1);
      expect(started, [0, 1, 2, 3]);
      expect(maxActive, 1);
    });

    test('limit above the task count, and zero tasks', () async {
      expect(await runPooled(2, (i) async => i, limit: 8), [0, 1]);
      expect(await runPooled(0, (i) async => i, limit: 2), isEmpty);
    });

    test('a throwing task propagates after the pool settles', () async {
      final ran = <int>[];
      await expectLater(
        runPooled(4, (i) async {
          ran.add(i);
          if (i == 1) throw StateError('boom');
        }, limit: 2),
        throwsStateError,
      );
      // The surviving worker drained the remaining items.
      expect(ran, containsAll([0, 2, 3]));
    });

    test('limit below 1 is rejected', () async {
      await expectLater(
        runPooled(1, (i) async => i, limit: 0),
        throwsArgumentError,
      );
    });
  });

  group('--jobs CLI validation', () {
    test('non-integer and below-1 values are usage errors', () async {
      final dir = await Directory.systemTemp.createTemp('dart_mutator_b8cli');
      addTearDown(() => dir.delete(recursive: true));
      expect(await runDartMutator(['--jobs', '0', dir.path]), 2);
      expect(await runDartMutator(['--jobs', '-2', dir.path]), 2);
      expect(await runDartMutator(['--jobs', 'two', dir.path]), 2);
      expect(await runDartMutator(['--jobs', '1.5', dir.path]), 2);
    });

    test('a valid --jobs is accepted', () async {
      final dir = await Directory.systemTemp.createTemp('dart_mutator_b8cli');
      addTearDown(() => dir.delete(recursive: true));
      await File(p.join(dir.path, 'pubspec.yaml'))
          .writeAsString('name: empty_pkg\n');
      // No lib files: nothing to execute, the run succeeds.
      expect(await runDartMutator(['--jobs', '2', dir.path]), 0);
    });
  });

  group('schemata differential (jobs=1 vs jobs=2)', () {
    test('identical verdicts and report, modulo durations', () async {
      final dir1 = await _makeFixture();
      final summary1 =
          await runMutationTesting(dir1.path, schemata: true, jobs: 1);
      final dir2 = await _makeFixture();
      final summary2 =
          await runMutationTesting(dir2.path, schemata: true, jobs: 2);

      expect(_verdicts(summary2), _verdicts(summary1));
      // The fixture exercises all three schemata outcomes: driver
      // kills, a pre-checked CompileError (`int * -> /`), and an
      // apparent survivor (`>=` -> `>`, never tested at equality)
      // that the trust rule re-verifies classically.
      expect(summary1.killed, greaterThan(0));
      expect(summary1.survived, 1);
      expect(summary1.compileError, 1);
      expect(summary1.schemataStats!.killedByDriver,
          summary2.schemataStats!.killedByDriver);
      expect(summary1.schemataStats!.driverRuns,
          summary2.schemataStats!.driverRuns);
      expect(summary1.schemataStats!.reverified,
          summary2.schemataStats!.reverified);
      expect(_reportOf(dir2, summary2), _reportOf(dir1, summary1));
      // The instrumented file was restored in both runs.
      expect(await File(p.join(dir1.path, 'lib/calc.dart')).readAsString(),
          _libSource);
      expect(await File(p.join(dir2.path, 'lib/calc.dart')).readAsString(),
          _libSource);
    }, timeout: const Timeout(Duration(minutes: 5)));
  });

  group('coverage differential (jobs=1 vs jobs=2)', () {
    test('identical collection results, verdicts and report', () async {
      final dir1 = await _makeFixture();
      final summary1 =
          await runMutationTesting(dir1.path, coverage: true, jobs: 1);
      final dir2 = await _makeFixture();
      final summary2 =
          await runMutationTesting(dir2.path, coverage: true, jobs: 2);

      expect(_verdicts(summary2), _verdicts(summary1));
      expect(summary1.coverageStats!.collectionRuns,
          summary2.coverageStats!.collectionRuns);
      expect(summary1.coverageStats!.mutantsWithCaseCoverage, greaterThan(0));

      // Case-level kill/cover data per mutant is identical.
      List<String> caseData(RunSummary s) => [
            for (final r in s.results)
              '${r.mutant.id}|${r.coveredByCases.map((c) => c.key).join(',')}'
                  '|${r.killedByCases.map((c) => c.key).join(',')}',
          ];
      expect(caseData(summary2), caseData(summary1));
      expect(_reportOf(dir2, summary2), _reportOf(dir1, summary1));

      // The cached collection itself (the per-case reached sets)
      // is identical — that is the collection result proper.
      Map<String, Object?> collectionOf(ResultCache cache) => {
            for (final e in cache.coverage.entries)
              e.key: {
                'fallback': e.value.fallback,
                'cases': e.value.cases,
                'reachedByCase': {
                  for (final r in e.value.reachedByCase.entries)
                    r.key: ([...r.value]..sort()),
                },
              },
          };
      final cache1 = await ResultCache.load(dir1.path);
      final cache2 = await ResultCache.load(dir2.path);
      expect(collectionOf(cache2), collectionOf(cache1));
      expect(await File(p.join(dir1.path, 'lib/calc.dart')).readAsString(),
          _libSource);
      expect(await File(p.join(dir2.path, 'lib/calc.dart')).readAsString(),
          _libSource);
    }, timeout: const Timeout(Duration(minutes: 5)));
  });
}
