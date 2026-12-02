import 'dart:io';

import 'package:dart_mutator/dart_mutator.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Batch 9: aggregated test execution ("test optimization", the
/// Very Good CLI technique) for the classic path. The pinned
/// properties: the generated entrypoint's shape, the opt-out
/// detection, set-identity caching of the entrypoint, and —
/// end to end — verdicts, file-granularity killedBy and the
/// report (modulo durations) identical with optimization on and
/// off, on a fixture that would break under naive aggregation
/// (per-file setUpAll over shared state).

void main() {
  group('entrypoint generation', () {
    test('imports each file with a prefix and groups by file name', () {
      final content = buildAggregatedEntrypoint(
        ['test/pricing_test.dart', 'test/stats_test.dart'],
        flutter: false,
      );
      expect(content.split('\n').first, aggregatedEntrypointHeader);
      expect(content, contains("import 'package:test/test.dart';"));
      expect(content, contains("import 'pricing_test.dart' as _t0;"));
      expect(content, contains("import 'stats_test.dart' as _t1;"));
      expect(content, contains("group('pricing_test.dart', _t0.main);"));
      expect(content, contains("group('stats_test.dart', _t1.main);"));
    });

    test('nested files keep their test/-relative path', () {
      final content = buildAggregatedEntrypoint(
        ['test/sub/c_test.dart'],
        flutter: false,
      );
      expect(content, contains("import 'sub/c_test.dart' as _t0;"));
      expect(content, contains("group('sub/c_test.dart', _t0.main);"));
    });

    test('output is a pure function of the set (order-stable)', () {
      final a = buildAggregatedEntrypoint(
        ['test/b_test.dart', 'test/a_test.dart', 'test/a_test.dart'],
        flutter: false,
      );
      final b = buildAggregatedEntrypoint(
        ['test/a_test.dart', 'test/b_test.dart'],
        flutter: false,
      );
      expect(a, b);
    });

    test('flutter targets import flutter_test', () {
      final content = buildAggregatedEntrypoint(
        ['test/cart_test.dart'],
        flutter: true,
      );
      expect(
          content, contains("import 'package:flutter_test/flutter_test.dart';"));
      expect(content, isNot(contains("package:test/test.dart'")));
    });
  });

  group('opt-out detection', () {
    String? reason(String source) => aggregationOptOutReason(source);

    test('a plain suite aggregates', () {
      expect(
          reason('''
import 'package:test/test.dart';

void main() {
  test('x', () {});
}
'''),
          isNull);
    });

    test('library annotations opt out', () {
      for (final annotation in ['TestOn', 'Timeout', 'OnPlatform', 'Skip']) {
        expect(
          reason('''
@$annotation('reason')
import 'package:test/test.dart';

void main() {}
'''),
          contains(annotation),
          reason: '@$annotation must opt the file out',
        );
      }
    });

    test('a prefixed annotation opts out', () {
      expect(
        reason('''
@test.Timeout(Duration(seconds: 5))
import 'package:test/test.dart' as test;

void main() {}
'''),
        contains('Timeout'),
      );
    });

    test('an annotation anywhere in the file opts out (conservative)', () {
      expect(
        reason('''
import 'package:test/test.dart';

@Skip('flaky')
void helper() {}

void main() {}
'''),
        contains('Skip'),
      );
    });

    test('part-of files opt out', () {
      expect(
        reason('''
part of 'other.dart';

void main() {}
'''),
        contains('part of'),
      );
    });

    test('main with required arguments opts out', () {
      expect(reason('void main(List<String> args) {}'), isNotNull);
      expect(reason('void main({required int x}) {}'), isNotNull);
    });

    test('main with only optional arguments aggregates', () {
      expect(reason('void main([List<String>? args]) {}'), isNull);
      expect(reason('Future<void> main() async {}'), isNull);
    });

    test('missing or non-function main opts out', () {
      expect(reason("import 'package:test/test.dart';\n"), isNotNull);
      expect(reason('final main = () {};'), isNotNull);
      expect(reason('int get main => 0;'), isNotNull);
    });
  });

  group('TestAggregator', () {
    late Directory dir;
    late TestAggregator aggregator;
    late File entrypoint;

    Future<void> write(String rel, String content) async {
      final file = File(p.join(dir.path, rel));
      await file.parent.create(recursive: true);
      await file.writeAsString(content);
    }

    const suite = '''
import 'package:test/test.dart';

void main() {
  test('x', () {});
}
''';

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('dart_mutator_b9agg');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      aggregator = TestAggregator(targetDir: dir.path, flutter: false);
      entrypoint = File(p.join(dir.path, aggregatedEntrypointPath));
      await write('test/a_test.dart', suite);
      await write('test/b_test.dart', suite);
      await write(
          'test/annotated_test.dart',
          "@TestOn('vm')\nimport 'package:test/test.dart';\n\n"
          'void main() {}\n');
    });

    test('aggregates two or more files into the entrypoint', () async {
      final paths = await aggregator
          .suitePathsFor(['test/b_test.dart', 'test/a_test.dart']);
      expect(paths, [aggregatedEntrypointPath]);
      expect(await entrypoint.readAsString(),
          buildAggregatedEntrypoint(['test/a_test.dart', 'test/b_test.dart'], flutter: false));
    });

    test('opted-out files ride along as separate suites', () async {
      final paths = await aggregator.suitePathsFor(
          ['test/a_test.dart', 'test/annotated_test.dart', 'test/b_test.dart']);
      expect(paths, [aggregatedEntrypointPath, 'test/annotated_test.dart']);
    });

    test('fewer than two aggregatable files: no entrypoint', () async {
      final paths = await aggregator
          .suitePathsFor(['test/a_test.dart', 'test/annotated_test.dart']);
      expect(paths, ['test/a_test.dart', 'test/annotated_test.dart']);
      expect(await entrypoint.exists(), isFalse);
      expect(await aggregator.suitePathsFor(const []), isEmpty);
    });

    test('the entrypoint is rewritten only when the set changes', () async {
      await aggregator.suitePathsFor(['test/a_test.dart', 'test/b_test.dart']);
      // Corrupt the file: a cached set must not be rewritten.
      await entrypoint.writeAsString('sentinel');
      await aggregator.suitePathsFor(['test/b_test.dart', 'test/a_test.dart']);
      expect(await entrypoint.readAsString(), 'sentinel');
      // A different set regenerates it.
      await write('test/c_test.dart', suite);
      await aggregator.suitePathsFor(
          ['test/a_test.dart', 'test/b_test.dart', 'test/c_test.dart']);
      expect(await entrypoint.readAsString(), isNot('sentinel'));
      expect(await entrypoint.readAsString(),
          contains("import 'c_test.dart' as _t2;"));
    });

    test('dispose deletes the entrypoint', () async {
      await aggregator.suitePathsFor(['test/a_test.dart', 'test/b_test.dart']);
      expect(await entrypoint.exists(), isTrue);
      await aggregator.dispose();
      expect(await entrypoint.exists(), isFalse);
    });

    test('prepare removes a leftover generated entrypoint', () async {
      await write(aggregatedEntrypointPath,
          '$aggregatedEntrypointHeader\nvoid main() {}\n');
      await aggregator.prepare();
      expect(aggregator.enabled, isTrue);
      expect(await entrypoint.exists(), isFalse);
    });

    test('prepare never touches a user file at the reserved path', () async {
      await write(aggregatedEntrypointPath,
          "import 'package:test/test.dart';\n\nvoid main() {}\n");
      await aggregator.prepare();
      expect(aggregator.enabled, isFalse);
      expect(await entrypoint.exists(), isTrue);
      // Disabled aggregation passes file lists through unchanged.
      expect(await aggregator.suitePathsFor(['test/a_test.dart', 'test/b_test.dart']),
          ['test/a_test.dart', 'test/b_test.dart']);
    });
  });

  group('--no-test-optimization CLI flag', () {
    test('the flag is accepted', () async {
      final dir = await Directory.systemTemp.createTemp('dart_mutator_b9cli');
      addTearDown(() => dir.delete(recursive: true));
      await File(p.join(dir.path, 'pubspec.yaml'))
          .writeAsString('name: empty_pkg\n');
      expect(await runDartMutator(['--no-test-optimization', dir.path]), 0);
    });
  });

  group('end-to-end differential (optimization on vs off)', () {
    test('identical verdicts, killedBy and report; entrypoint cleaned up',
        () async {
      final onDir = await _makeAggFixture();
      final on = await runMutationTesting(onDir.path);
      final offDir = await _makeAggFixture();
      final off =
          await runMutationTesting(offDir.path, testOptimization: false);

      Map<String, Object?> snapshot(RunSummary s) => {
            for (final r in s.results)
              r.mutant.id: {
                'status': r.status.name,
                'killedBy': [...r.killedBy]..sort(),
                'coveredBy': [...r.coveredBy]..sort(),
                'fallback': r.fallback,
              },
          };
      expect(snapshot(on), snapshot(off));
      expect(on.scorePercent, off.scorePercent);
      // The fixture exercises a driver of each outcome: kills, the
      // untested-equality survivor, and the pre-checked
      // CompileError (`int * -> /`).
      expect(on.killed, greaterThan(0));
      expect(on.survived, 1);
      expect(on.compileError, 1);
      // killedBy is the whole selected set (all four files import
      // the mutated lib file) in both modes.
      for (final r in on.results) {
        if (r.status == MutantStatus.killed) {
          expect(r.killedBy, hasLength(4));
        }
      }
      expect(_reportOf(onDir, on), _reportOf(offDir, off));
      // No generated file is left behind, and the lib file is
      // byte-identical after both runs.
      for (final dir in [onDir, offDir]) {
        expect(
            await File(p.join(dir.path, aggregatedEntrypointPath)).exists(),
            isFalse);
        expect(await File(p.join(dir.path, 'lib/calc.dart')).readAsString(),
            _aggLibSource);
      }
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('a failing baseline still aborts with exit 4 in both modes',
        () async {
      for (final extra in [<String>[], ['--no-test-optimization']]) {
        final dir = await _makeAggFixture(brokenBaseline: true);
        expect(await runDartMutator([...extra, dir.path]), 4,
            reason: 'extra args: $extra');
        expect(
            await File(p.join(dir.path, aggregatedEntrypointPath)).exists(),
            isFalse);
      }
    }, timeout: const Timeout(Duration(minutes: 5)));
  });
}

const _aggLibSource = '''
int sharedSetting = 0;

int add(int a, int b) => a + b;

int sub(int a, int b) => a - b;

int mul(int a, int b) => a * b;

bool atLeast(int a, int b) => a >= b;

int settingPlus(int x) => sharedSetting + x;
''';

/// Fixture package for the batch-9 differential:
/// - alpha/beta each set a shared global in a top-level setUpAll
///   and assert their own value: only group-scoped aggregation
///   keeps both suites green (ungrouped, the later setUpAll wins
///   for both);
/// - alpha and beta declare the same test name ('shared name');
/// - gamma imports a helper via a relative import;
/// - annotated carries @TestOn and must take the opt-out path.
Future<Directory> _makeAggFixture({bool brokenBaseline = false}) async {
  final dir = await Directory.systemTemp.createTemp('dart_mutator_b9');
  addTearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });
  Future<void> write(String rel, String content) async {
    final file = File(p.join(dir.path, rel));
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
  }

  await write('pubspec.yaml', '''
name: agg_fixture
version: 0.1.0
publish_to: none
environment:
  sdk: ^3.11.0
dev_dependencies:
  test: ^1.25.8
''');
  await write('lib/calc.dart', _aggLibSource);
  await write('test/helper.dart', '''
int triple(int x) => x * 3;
''');
  await write('test/alpha_test.dart', '''
import 'package:agg_fixture/calc.dart';
import 'package:test/test.dart';

void main() {
  setUpAll(() {
    sharedSetting = 1;
  });
  test('setting is one', () {
    expect(settingPlus(10), 11);
  });
  test('shared name', () {
    expect(add(1, 2), ${brokenBaseline ? 99 : 3});
  });
  test('sub works', () {
    expect(sub(5, 3), 2);
  });
}
''');
  await write('test/beta_test.dart', '''
import 'package:agg_fixture/calc.dart';
import 'package:test/test.dart';

void main() {
  setUpAll(() {
    sharedSetting = 2;
  });
  test('setting is two', () {
    expect(settingPlus(10), 12);
  });
  test('shared name', () {
    expect(add(2, 2), 4);
  });
  test('mul works', () {
    expect(mul(3, 4), 12);
  });
}
''');
  await write('test/gamma_test.dart', '''
import 'package:agg_fixture/calc.dart';
import 'package:test/test.dart';

import 'helper.dart';

void main() {
  test('triple via relative helper', () {
    expect(triple(2), 6);
  });
  test('atLeast above', () {
    expect(atLeast(5, 3), isTrue);
  });
  test('atLeast below', () {
    expect(atLeast(2, 3), isFalse);
  });
}
''');
  await write('test/annotated_test.dart', '''
@TestOn('vm')
import 'package:agg_fixture/calc.dart';
import 'package:test/test.dart';

void main() {
  test('annotated suite runs', () {
    expect(add(10, 5), 15);
  });
}
''');
  final pubGet = await Process.run(
      Platform.resolvedExecutable, ['pub', 'get', '--offline'],
      workingDirectory: dir.path);
  expect(pubGet.exitCode, 0, reason: '${pubGet.stderr}');
  return dir;
}

/// The report with every `duration` value zeroed (the only field
/// allowed to differ between an optimized and an unoptimized run).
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
  final report =
      buildReport(dir.path, summary, {'lib/calc.dart': _aggLibSource});
  return _stripDurations(report) as Map<String, Object?>;
}
