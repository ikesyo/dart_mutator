import 'dart:convert';
import 'dart:io';

import 'package:dart_mutator/dart_mutator.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('accept ledger', () {
    late Directory dir;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('dart_mutator_b10ledger');
      addTearDown(() => dir.delete(recursive: true));
    });

    test('a missing ledger file loads as empty', () async {
      final ledger = await AcceptLedger.load(dir.path);
      expect(ledger.isEmpty, isTrue);
      expect(ledger['anything'], isNull);
    });

    test('save/load roundtrip; entries are sorted by id in the file',
        () async {
      final ledger = await AcceptLedger.load(dir.path);
      ledger.upsert('b-id', 'reason b');
      ledger.upsert('a-id', 'reason a');
      await ledger.save();
      final file = File(p.join(dir.path, AcceptLedger.fileName));
      final decoded = jsonDecode(await file.readAsString()) as List;
      expect(decoded, [
        {'id': 'a-id', 'reason': 'reason a'},
        {'id': 'b-id', 'reason': 'reason b'},
      ]);
      final reloaded = await AcceptLedger.load(dir.path);
      expect(reloaded.entries.length, 2);
      expect(reloaded['b-id']!.reason, 'reason b');
      // The atomic write leaves no temp file behind.
      expect(await File('${file.path}.tmp').exists(), isFalse);
    });

    test('upsert updates the reason instead of duplicating', () async {
      final ledger = await AcceptLedger.load(dir.path);
      ledger.upsert('x', 'first');
      ledger.upsert('x', 'second');
      expect(ledger.entries.length, 1);
      expect(ledger['x']!.reason, 'second');
    });

    test('malformed ledgers throw AcceptLedgerException', () async {
      final file = File(p.join(dir.path, AcceptLedger.fileName));
      await file.writeAsString('this is not json');
      await expectLater(AcceptLedger.load(dir.path),
          throwsA(isA<AcceptLedgerException>()));
      await file.writeAsString('{"id": "x"}');
      await expectLater(AcceptLedger.load(dir.path),
          throwsA(isA<AcceptLedgerException>()));
      await file.writeAsString('[{"reason": "no id"}]');
      await expectLater(AcceptLedger.load(dir.path),
          throwsA(isA<AcceptLedgerException>()));
    });
  });

  group('verdict checkpointing', () {
    late Directory dir;
    late File cacheFile;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('dart_mutator_b10cp');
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

  group('accept overlay (runner level)', () {
    test('accepted survivor is Ignored, out of the score; stale listed',
        () async {
      final dir = await _makeFixture();
      final before = await runMutationTesting(dir.path);
      expect(before.survived, greaterThanOrEqualTo(1));
      expect(before.ignored, 0);
      final survivor = before.results
          .firstWhere((r) => r.status == MutantStatus.survived);

      final ledger = await AcceptLedger.load(dir.path);
      ledger.upsert(survivor.mutant.id, 'equivalent: boundary not tested');
      ledger.upsert('no/such|mutant', 'leftover from a deleted function');
      await ledger.save();

      final after = await runMutationTesting(dir.path);
      expect(after.total, before.total);
      expect(after.killed, before.killed);
      expect(after.survived, before.survived - 1);
      expect(after.ignored, 1);
      expect(after.scorePercent,
          100 * after.killed / (after.killed + after.survived));
      final result =
          after.results.firstWhere((r) => r.mutant.id == survivor.mutant.id);
      expect(result.status, MutantStatus.ignored);
      expect(result.verdictStatus, MutantStatus.survived);
      expect(result.acceptedReason, 'equivalent: boundary not tested');
      // The verdict cache still holds the real verdict.
      final cache = await ResultCache.load(dir.path);
      expect(cache.entries[survivor.mutant.id]!.status,
          MutantStatus.survived);
      // Stale: only the bogus entry (whole-target run).
      expect(after.staleAcceptances.map((e) => e.id), ['no/such|mutant']);
      // Agent reporter: an ignored record with status + reason,
      // and the summary counts it.
      final records = buildAgentRecords(after);
      final ignoredRecords =
          records.where((r) => r['type'] == 'ignored').toList();
      expect(ignoredRecords.length, 1);
      expect(ignoredRecords.single['status'], 'Ignored');
      expect(ignoredRecords.single['reason'],
          'equivalent: boundary not tested');
      expect(ignoredRecords.single['verdict'], 'Survived');
      expect(buildAgentSummaryRecord(after)['ignored'], 1);
      // JSON report: status Ignored, reason as statusReason.
      final report = buildReport(dir.path, after, {
        'lib/calc.dart': _fixtureLibSource,
      });
      final mutants =
          (report['files'] as Map)['lib/calc.dart']['mutants'] as List;
      final reported =
          mutants.firstWhere((m) => m['id'] == survivor.mutant.id);
      expect(reported['status'], 'Ignored');
      expect(reported['statusReason'], 'equivalent: boundary not tested');
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('a --since run never reports stale entries', () async {
      final dir = await _makeFixture();
      await _gitInitCommit(dir.path);
      final ledger = await AcceptLedger.load(dir.path);
      ledger.upsert('no/such|mutant', 'leftover');
      await ledger.save();
      final summary = await runMutationTesting(dir.path, since: 'HEAD');
      expect(summary.staleAcceptances, isEmpty);
    }, timeout: const Timeout(Duration(minutes: 5)));
  });

  group('accept subcommand (CLI level)', () {
    test('missing --reason is a usage error; unknown id changes nothing',
        () async {
      final dir = await _makeFixture();
      expect(await runDartMutator(['accept', dir.path, 'some-id']), 2);
      expect(
          await runDartMutator(
              ['accept', dir.path, 'no/such|id', '--reason', 'x']),
          1);
      expect(
          await File(p.join(dir.path, AcceptLedger.fileName)).exists(),
          isFalse);
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('accept writes the ledger; re-accept updates the reason',
        () async {
      final dir = await _makeFixture();
      final summary = await runMutationTesting(dir.path);
      final survivor = summary.results
          .firstWhere((r) => r.status == MutantStatus.survived);
      expect(
          await runDartMutator([
            'accept',
            dir.path,
            survivor.mutant.id,
            '--reason',
            'equivalent mutant'
          ]),
          0);
      var ledger = await AcceptLedger.load(dir.path);
      expect(ledger.entries.length, 1);
      expect(ledger[survivor.mutant.id]!.reason, 'equivalent mutant');
      expect(
          await runDartMutator([
            'accept',
            dir.path,
            survivor.mutant.id,
            '--reason',
            'equivalent: >= vs > at the boundary'
          ]),
          0);
      ledger = await AcceptLedger.load(dir.path);
      expect(ledger.entries.length, 1);
      expect(ledger[survivor.mutant.id]!.reason,
          'equivalent: >= vs > at the boundary');
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('exit code: survivors fail the run until all are accepted',
        () async {
      final dir = await _makeFixture();
      expect(await runDartMutator([dir.path]), 1,
          reason: 'the fixture has a survivor');
      final summary = await runMutationTesting(dir.path);
      final ledger = await AcceptLedger.load(dir.path);
      for (final r in summary.results
          .where((r) => r.status == MutantStatus.survived)) {
        ledger.upsert(r.mutant.id, 'accepted in test');
      }
      await ledger.save();
      expect(await runDartMutator([dir.path]), 0,
          reason: 'every survivor is accepted (Ignored)');
    }, timeout: const Timeout(Duration(minutes: 5)));
  });

  group('html reporter', () {
    test('path derivation', () {
      expect(htmlReportPathFor('/x/reports/mutation/mutation.json'),
          '/x/reports/mutation/mutation.html');
      expect(htmlReportPathFor('/x/report'), '/x/report.html');
    });

    test('the page inlines the report JSON and pins the component', () {
      final report = _sampleReport();
      final html = buildHtmlReport(report, title: 'demo');
      expect(html, contains('<mutation-test-report-app'));
      expect(html, contains(mutationTestingElementsCdnUrl));
      expect(mutationTestingElementsCdnUrl,
          contains('@$mutationTestingElementsVersion/'));
      expect(_extractInlinedJson(html), report);
    });

    test('a </script> sequence in a source cannot break the page', () {
      final report = _sampleReport(
          source: 'var s = "</script><script>alert(1)</script>";\n');
      final html = buildHtmlReport(report);
      // Exactly three script closings exist: the CDN script, the
      // JSON block and the assignment script.
      expect('</script>'.allMatches(html).length, 3);
      expect(_extractInlinedJson(html), report);
    });

    test('end-to-end: --reporter html writes a browsable report',
        () async {
      final dir = await _makeFixture();
      expect(await runDartMutator(['--reporter', 'html', dir.path]), 1);
      final htmlFile = File(p.join(
          dir.path, 'reports', 'mutation', 'mutation.html'));
      expect(await htmlFile.exists(), isTrue);
      final jsonFile = File(p.join(
          dir.path, 'reports', 'mutation', 'mutation.json'));
      final fromJson = jsonDecode(await jsonFile.readAsString());
      final fromHtml = _extractInlinedJson(await htmlFile.readAsString());
      expect(fromHtml, fromJson);
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('end-to-end: an accepted mutant shows as Ignored in the HTML',
        () async {
      final dir = await _makeFixture();
      final summary = await runMutationTesting(dir.path);
      final survivor = summary.results
          .firstWhere((r) => r.status == MutantStatus.survived);
      final ledger = await AcceptLedger.load(dir.path);
      ledger.upsert(survivor.mutant.id, 'equivalent mutant');
      await ledger.save();
      expect(await runDartMutator(['--reporter', 'html', dir.path]),
          summary.survived > 1 ? 1 : 0);
      final html = await File(p.join(
              dir.path, 'reports', 'mutation', 'mutation.html'))
          .readAsString();
      final payload = _extractInlinedJson(html);
      final mutants =
          (payload['files'] as Map)['lib/calc.dart']['mutants'] as List;
      final reported =
          mutants.firstWhere((m) => m['id'] == survivor.mutant.id);
      expect(reported['status'], 'Ignored');
      expect(reported['statusReason'], 'equivalent mutant');
    }, timeout: const Timeout(Duration(minutes: 5)));
  });
}

const _fixtureLibSource = '''
int add(int a, int b) => a + b;

int mul(int a, int b) => a * b;

bool atLeast(int a, int b) => a >= b;
''';

/// Small fixture package: `add`/`mul` mutants are killed (except
/// the pre-checked `int * -> /` CompileError); the `>=` -> `>`
/// boundary mutant of `atLeast` survives because no test exercises
/// a == b.
Future<Directory> _makeFixture() async {
  final dir = await Directory.systemTemp.createTemp('dart_mutator_b10');
  addTearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });
  Future<void> write(String rel, String content) async {
    final file = File(p.join(dir.path, rel));
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
  }

  await write('pubspec.yaml', '''
name: b10_fixture
version: 0.1.0
publish_to: none
environment:
  sdk: ^3.11.0
dev_dependencies:
  test: ^1.25.8
''');
  await write('lib/calc.dart', _fixtureLibSource);
  await write('test/calc_test.dart', '''
import 'package:b10_fixture/calc.dart';
import 'package:test/test.dart';

void main() {
  test('add', () {
    expect(add(1, 2), 3);
    expect(add(2, 2), 4);
  });
  test('mul', () {
    expect(mul(3, 4), 12);
  });
  test('atLeast above', () {
    expect(atLeast(5, 3), isTrue);
  });
  test('atLeast below', () {
    expect(atLeast(2, 3), isFalse);
  });
}
''');
  final pubGet = await Process.run(
      Platform.resolvedExecutable, ['pub', 'get', '--offline'],
      workingDirectory: dir.path);
  expect(pubGet.exitCode, 0, reason: '${pubGet.stderr}');
  return dir;
}

Future<void> _gitInitCommit(String dir) async {
  Future<void> git(List<String> args) async {
    final r = await Process.run('git', args, workingDirectory: dir);
    expect(r.exitCode, 0, reason: 'git $args: ${r.stderr}');
  }

  await git(['init', '-q']);
  await git(['config', 'user.email', 'test@example.invalid']);
  await git(['config', 'user.name', 'test']);
  await git(['add', '-A']);
  await git(['commit', '-qm', 'fixture']);
}

/// A minimal schema-v2-shaped report map for HTML unit tests.
Map<String, Object?> _sampleReport({String source = 'int f() => 1;\n'}) => {
      'schemaVersion': '2',
      'thresholds': {'high': 80, 'low': 60},
      'files': {
        'lib/a.dart': {
          'language': 'dart',
          'source': source,
          'mutants': [
            {
              'id': 'lib/a.dart::f | return | x -> y',
              'mutatorName': 'X',
              'status': 'Ignored',
              'statusReason': 'equivalent',
            },
          ],
        },
      },
    };

/// Extracts and decodes the report JSON inlined in [html].
Map<String, Object?> _extractInlinedJson(String html) {
  final startMarker = 'id="mutation-report-data">\n';
  final start = html.indexOf(startMarker);
  expect(start, isNonNegative, reason: 'JSON block present');
  final from = start + startMarker.length;
  final to = html.indexOf('\n</script>', from);
  expect(to, isNonNegative);
  return jsonDecode(html.substring(from, to)) as Map<String, Object?>;
}
