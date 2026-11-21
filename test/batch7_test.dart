import 'dart:io';

import 'package:dart_mutator/dart_mutator.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Batch 7: analyzer 7.7.1 -> 13.3.0 (Dart SDK floor 3.5 -> 3.11).
///
/// Two things are pinned here:
/// - Mutant ids must not drift across the analyzer upgrade. The
///   expected ast paths below were captured from an analyzer 7.7.1
///   baseline (see doc/verification.md, batch 7 record); the
///   generator normalizes the analyzer-13 AST restructurings
///   (NamedArgument / RecordLiteralNamedField renames, the
///   DefaultFormalParameter split) back to the 7.7 forms.
/// - Dot shorthands (Dart 3.10) now go through the *resolved*
///   generation path: under 7.7.1 they crashed summary2 and the
///   whole target degraded to syntactic generation (batch 6).
void main() {
  group('mutant id stability across the analyzer upgrade', () {
    const source = '''
int g({int x = 0}) => x;

int namedArg() => g(x: 1 + 2);

int recordField() {
  final r = (count: 3 + 4, 5);
  return r.count;
}

int defaultValue({int y = 6 + 7}) => y;
''';

    String astPathOf(String functionName) => generateMutants(
          'lib/probe.dart',
          source,
        ).singleWhere((m) => m.functionName == functionName).astPath;

    test('named argument: NamedExpression segment and value index 1', () {
      expect(
        astPathOf('namedArg'),
        'FunctionDeclarationImpl/FunctionExpressionImpl[1]/'
        'ExpressionFunctionBodyImpl[1]/MethodInvocationImpl[0]/'
        'ArgumentListImpl[1]/NamedExpressionImpl[0]/BinaryExpressionImpl[1]',
      );
    });

    test('named record field: NamedExpression segment and value index 1',
        () {
      expect(
        astPathOf('recordField'),
        'FunctionDeclarationImpl/FunctionExpressionImpl[1]/'
        'BlockFunctionBodyImpl[1]/BlockImpl[0]/'
        'VariableDeclarationStatementImpl[0]/VariableDeclarationListImpl[0]/'
        'VariableDeclarationImpl[0]/RecordLiteralImpl[0]/'
        'NamedExpressionImpl[0]/BinaryExpressionImpl[1]',
      );
    });

    test('parameter default value: DefaultFormalParameter segment', () {
      expect(
        astPathOf('defaultValue'),
        'FunctionDeclarationImpl/FunctionExpressionImpl[1]/'
        'FormalParameterListImpl[0]/DefaultFormalParameterImpl[0]/'
        'BinaryExpressionImpl[1]',
      );
    });

    test('extension methods generate mutants (7.7.1 crashed on the '
        'enclosing-scope cast)', () {
      final mutants = generateMutants('lib/ext.dart', '''
extension Ext on int {
  int plus(int a) => a + 10;
}
''');
      expect(mutants, hasLength(1));
      expect(mutants.single.scopePath, 'lib/ext.dart::Ext::plus');
    });
  });

  group('dot shorthands use the resolved path', () {
    // The fixture combines the exact shape that crashed analyzer
    // 7.7.1's summary2 in batch 6 (a dot shorthand in a default
    // parameter value) with a typed-mutator target (`String.startsWith`)
    // that can only fire when static types are resolved, plus dot
    // shorthands in return position.
    const source = '''
enum Level { low, high }

Level pick({Level fallback = .low}) => fallback;

Level parseLevel(String s) => s.startsWith('a') ? .high : .low;

int add(int a, int b) => a + b;
''';

    test('resolved generation fires typed mutators, no degradation',
        () async {
      final tmp = await Directory.systemTemp.createTemp('dart_mutator_b7');
      ResolvedTarget? resolved;
      try {
        await File(p.join(tmp.path, 'pubspec.yaml')).writeAsString('''
name: dotshort7
version: 0.1.0
publish_to: none
environment:
  sdk: ^3.11.0
dev_dependencies:
  test: ^1.25.8
''');
        final libFile = File(p.join(tmp.path, 'lib', 'a.dart'));
        await libFile.parent.create(recursive: true);
        await libFile.writeAsString(source);
        final testFile = File(p.join(tmp.path, 'test', 'a_test.dart'));
        await testFile.parent.create(recursive: true);
        await testFile.writeAsString('''
import 'package:dotshort7/a.dart';
import 'package:test/test.dart';

void main() {
  test('parseLevel', () {
    expect(parseLevel('abc'), Level.high);
    expect(parseLevel('xyz'), Level.low);
    expect(pick(), Level.low);
    expect(add(1, 2), 3);
  });
}
''');
        final pubGet = await Process.run(
            Platform.resolvedExecutable, ['pub', 'get', '--offline'],
            workingDirectory: tmp.path);
        expect(pubGet.exitCode, 0, reason: '${pubGet.stderr}');

        resolved =
            await ResolvedTarget.tryCreate(tmp.path, probeFile: 'lib/a.dart');
        expect(resolved, isNotNull);
        final unit = await resolved!.resolvedUnit('lib/a.dart');
        expect(unit, isNotNull,
            reason: 'dot-shorthand file must resolve under analyzer 13');
        expect(resolved.resolutionBroken, isFalse,
            reason: 'no graceful degradation may trigger on Dart 3.10 '
                'syntax anymore');

        final resolvedMutants =
            generateMutantsFromResolved('lib/a.dart', source, unit!);
        final typed = resolvedMutants.where(
            (m) => m.mutatorName == 'MethodExpression');
        expect(
          typed.map((m) => '${m.original}->${m.replacement}'),
          contains('startsWith->endsWith'),
          reason: 'typed mutators need static types: they only fire '
              'on the resolved path',
        );

        // Contrast: the syntactic path cannot fire typed mutators.
        final syntactic = generateMutants('lib/a.dart', source);
        expect(
          syntactic.where((m) => m.mutatorName == 'MethodExpression'),
          isEmpty,
        );

        // End to end: the typed mutant is judged by the test run
        // ('abc'.endsWith('a') is false, so the mutant flips the
        // result and must be Killed).
        final summary = await runMutationTesting(tmp.path);
        final typedResult = summary.results.singleWhere(
            (r) => r.mutant.mutatorName == 'MethodExpression');
        expect(typedResult.status, MutantStatus.killed);
        expect(await libFile.readAsString(), source);
      } finally {
        resolved?.dispose();
        if (await tmp.exists()) await tmp.delete(recursive: true);
      }
    }, timeout: const Timeout(Duration(minutes: 5)));
  });
}
