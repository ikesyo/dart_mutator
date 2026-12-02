import 'dart:convert';
import 'dart:io';

import 'package:dart_mutator/dart_mutator.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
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
  final dir = await Directory.systemTemp.createTemp('dart_mutator_accept');
  addTearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });
  Future<void> write(String rel, String content) async {
    final file = File(p.join(dir.path, rel));
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
  }

  await write('pubspec.yaml', '''
name: accept_fixture
version: 0.1.0
publish_to: none
environment:
  sdk: ^3.11.0
dev_dependencies:
  test: ^1.25.8
''');
  await write('lib/calc.dart', _fixtureLibSource);
  await write('test/calc_test.dart', '''
import 'package:accept_fixture/calc.dart';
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
