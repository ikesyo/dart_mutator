import 'dart:convert';
import 'dart:io';

import 'package:dart_mutator/dart_mutator.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

Future<Directory> _makePackage(Map<String, String> files) async {
  final dir = await Directory.systemTemp.createTemp('dart_mutator_batch1_');
  for (final entry in files.entries) {
    final file = File(p.join(dir.path, entry.key));
    await file.parent.create(recursive: true);
    await file.writeAsString(entry.value);
  }
  addTearDown(() => dir.delete(recursive: true));
  return dir;
}

void main() {
  group('import graph test selection', () {
    Future<ImportGraph> graphFor(Map<String, String> extra) =>
        _makePackage({
          'pubspec.yaml': 'name: sample_pkg\n',
          'lib/a.dart': 'int a() => 1;\n',
          'lib/b.dart': 'int b() => 2;\n',
          'lib/barrel.dart': "export 'a.dart';\n",
          'lib/unused.dart': 'int unused() => 3;\n',
          'test/a_test.dart': "import 'package:sample_pkg/barrel.dart';\n"
              "import 'helper.dart';\n",
          'test/b_test.dart': "import '../lib/b.dart';\n",
          'test/helper.dart': "import 'package:sample_pkg/a.dart';\n",
          ...extra,
        }).then((dir) => buildImportGraph(dir.path));

    test('direct relative import selects its test file', () async {
      final graph = await graphFor({});
      final selection = selectTestsFor(graph, 'lib/b.dart');
      expect(selection.fallback, isFalse);
      expect(selection.tests, ['test/b_test.dart']);
    });

    test('transitive import via a barrel file selects the test', () async {
      final graph = await graphFor({});
      final selection = selectTestsFor(graph, 'lib/a.dart');
      expect(selection.fallback, isFalse);
      // a_test imports the barrel (which exports a.dart) and a helper
      // that imports a.dart directly.
      expect(selection.tests, ['test/a_test.dart']);
    });

    test('no importing test file falls back to the whole suite', () async {
      final graph = await graphFor({});
      final selection = selectTestsFor(graph, 'lib/unused.dart');
      expect(selection.fallback, isTrue);
      expect(selection.tests,
          containsAll(['test/a_test.dart', 'test/b_test.dart']));
    });
  });

  group('threshold gate', () {
    test('score is killed / (killed + survived), compile errors excluded',
        () {
      expect(mutationScorePercent(killed: 9, survived: 2),
          closeTo(81.81, 0.01));
      expect(mutationScorePercent(killed: 0, survived: 0), isNull);
    });

    test('gate fails only below the break point', () {
      expect(thresholdGateFailed(81.8, 90), isTrue);
      expect(thresholdGateFailed(81.8, 80), isFalse);
      expect(thresholdGateFailed(81.8, null), isFalse);
      expect(thresholdGateFailed(null, 90), isFalse);
    });
  });

  group('baseline decision', () {
    test('runs when mutants will execute, skips when all reused', () {
      expect(shouldRunBaseline(noBaseline: false, mutantsToExecute: 3),
          isTrue);
      expect(shouldRunBaseline(noBaseline: false, mutantsToExecute: 0),
          isFalse);
      expect(shouldRunBaseline(noBaseline: true, mutantsToExecute: 3),
          isFalse);
    });
  });

  group('cache granularity (selected-tests hash)', () {
    test(
        'editing an unrelated test file keeps the hash, editing a '
        'selected one changes it', () async {
      final dir = await _makePackage({
        'test/a_test.dart': 'void main() {}\n',
        'test/b_test.dart': 'void main() {}\n',
      });
      final before = await hashFiles(dir.path, ['test/a_test.dart']);
      await File(p.join(dir.path, 'test/b_test.dart'))
          .writeAsString('void main() { /* edited */ }\n');
      final afterUnrelated = await hashFiles(dir.path, ['test/a_test.dart']);
      expect(afterUnrelated, before,
          reason: 'unrelated edit must not invalidate reuse');
      await File(p.join(dir.path, 'test/a_test.dart'))
          .writeAsString('void main() { /* edited */ }\n');
      final afterCovering = await hashFiles(dir.path, ['test/a_test.dart']);
      expect(afterCovering, isNot(before),
          reason: 'covering edit must invalidate reuse');
    });

    test('cache entry reuse honours the selected-tests hash', () {
      final mutant = generateMutants(
          'lib/a.dart', 'bool f(bool a, bool b) => a && b;\n').single;
      final cache = ResultCache(File('unused.json'));
      cache.store(mutant, MutantStatus.killed, 'hash-of-a',
          killedBy: ['test/a_test.dart'], coveredBy: ['test/a_test.dart']);
      expect(cache.reusableFor(mutant, 'hash-of-a', force: false)?.status,
          MutantStatus.killed);
      expect(cache.reusableFor(mutant, 'hash-of-b', force: false), isNull);
      expect(cache.reusableFor(mutant, 'hash-of-a', force: true), isNull);
      final entry = cache.reusableFor(mutant, 'hash-of-a', force: false)!;
      expect(entry.killedBy, ['test/a_test.dart']);
    });
  });

  group('agent reporter', () {
    test('JSONL shape for the example\'s two known survivors', () async {
      final exampleLib = await File(
              p.join(Directory.current.path, 'example/lib/pricing.dart'))
          .readAsString();
      final mutants = generateMutants('lib/pricing.dart', exampleLib);
      Mutant byOp(String fn, String op) => mutants.firstWhere(
          (m) => m.functionName == fn && m.original == op);
      final results = [
        MutantResult(byOp('freeShipping', '>='), MutantStatus.survived,
            false, 0,
            coveredBy: ['test/pricing_test.dart']),
        MutantResult(byOp('promoEligible', '||'), MutantStatus.survived,
            false, 0,
            coveredBy: ['test/pricing_test.dart']),
        MutantResult(byOp('bonusPoints', '+'), MutantStatus.killed, false, 0,
            coveredBy: ['test/pricing_test.dart'],
            killedBy: ['test/pricing_test.dart']),
      ];
      final summary = RunSummary(results);
      final records = buildAgentRecords(summary);
      expect(records, hasLength(2),
          reason: 'only survivors get agent records');

      final lines = records.map(jsonEncode).toList();
      final decoded =
          lines.map((l) => jsonDecode(l) as Map<String, dynamic>).toList();

      final boundary = decoded.singleWhere((r) => r['mutator'] == 'RelationalBoundary');
      expect(boundary['type'], 'survivor');
      expect(boundary['file'], 'lib/pricing.dart');
      expect(boundary['line'], 27);
      expect(boundary['original'], '>=');
      expect(boundary['replacement'], '>');
      expect(boundary['fix'], 'boundary');
      expect(boundary['fixHint'], contains('boundary-value'));
      expect(boundary['functionSource'], contains('freeShipping'));
      expect(boundary['tests'], ['test/pricing_test.dart']);
      expect(boundary['id'], isNotEmpty);

      final logical = decoded.singleWhere((r) => r['mutator'] == 'LogicalOperator');
      expect(logical['fix'], 'operands-differ');
      expect(logical['functionSource'], contains('promoEligible'));

      final summaryRecord = buildAgentSummaryRecord(summary);
      expect(summaryRecord['type'], 'summary');
      expect(summaryRecord['survived'], 2);
      expect(summaryRecord['killed'], 1);
    });
  });
}
