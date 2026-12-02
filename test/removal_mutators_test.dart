import 'dart:io';

import 'package:dart_mutator/dart_mutator.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Tests for the removal / structural mutators: `StatementRemoval`
/// (delete an invocation statement), `CallRemoval` (delete one
/// cascade section) and `ReturnValue` (replace a returned
/// expression with a type-appropriate constant), plus the
/// "possibly unnecessary code" view over removal survivors.
void main() {
  group('StatementRemoval generation (syntactic)', () {
    const source = '''
void log(String m) {}
int compute() => 1;

void run() {
  log('a');
  print(compute());
  var x = compute();
  x = 2;
  if (x > 0) log('b');
  if (x > 0) {
    log('c');
  }
  while (x > 0) {
    x--;
  }
}
''';
    final removals = generateMutants('lib/run.dart', source)
        .where((m) => m.mutatorName == 'StatementRemoval')
        .toList();

    test('removes invocation statements inside blocks only', () {
      expect(
        removals.map((m) => m.original),
        containsAll(["log('a');", 'print(compute());', "log('c');"]),
      );
      expect(removals, hasLength(3));
    });

    test('never removes declarations, assignments or unbraced bodies', () {
      final originals = removals.map((m) => m.original).toList();
      expect(originals, isNot(contains('var x = compute();')));
      expect(originals, isNot(contains('x = 2;')));
      // The unbraced if body: deleting it would re-bind the next
      // statement as the body.
      expect(originals, isNot(contains("log('b');")));
      expect(originals, isNot(contains('x--;')));
    });

    test('the span is the whole statement, replaced by nothing', () {
      for (final m in removals) {
        expect(m.replacement, isEmpty);
        expect(source.substring(m.offset, m.offset + m.length),
            m.original);
      }
    });

    test('awaited invocation statements are removed whole', () {
      final mutants = generateMutants('lib/run.dart', '''
Future<void> fetch() async {}
Future<void> run() async {
  await fetch();
}
''');
      final removal = mutants
          .where((m) => m.mutatorName == 'StatementRemoval')
          .toList();
      expect(removal, hasLength(1));
      expect(removal.single.original, 'await fetch();');
    });

    test('removal mutants are statement sites: no mode but classic '
        'judges them', () {
      for (final m in removals) {
        expect(m.expressionSite, isFalse);
        expect(schemataEligible(m), isFalse);
        expect(weakEligible(m), isFalse);
        expect(coverageEligible(m), isFalse);
      }
    });
  });

  group('CallRemoval generation (syntactic)', () {
    const source = '''
class Builder {
  Builder add(int v) => this;
  Builder tag(String t) => this;
  int value = 0;
}

Builder make() {
  return Builder()
    ..add(1)
    ..value = 5
    ..tag('x');
}
''';
    final removals = generateMutants('lib/run.dart', source)
        .where((m) => m.mutatorName == 'CallRemoval')
        .toList();

    test('removes invocation cascade sections, span includes `..`', () {
      expect(removals.map((m) => m.original),
          containsAll(['..add(1)', "..tag('x')"]));
      expect(removals, hasLength(2));
      for (final m in removals) {
        expect(m.replacement, isEmpty);
        expect(source.substring(m.offset, m.offset + m.length),
            m.original);
        expect(m.expressionSite, isFalse);
        expect(schemataEligible(m), isFalse);
      }
    });

    test('assignment cascade sections are not removed', () {
      expect(removals.map((m) => m.original),
          isNot(contains('..value = 5')));
    });
  });

  group('ReturnValue generation (resolved)', () {
    late List<Mutant> mutants;

    setUpAll(() async {
      final dir = await Directory.systemTemp
          .createTemp('dart_mutator_removal_');
      addTearDown(() => dir.delete(recursive: true));
      Future<void> write(String rel, String content) async {
        final file = File(p.join(dir.path, rel));
        await file.parent.create(recursive: true);
        await file.writeAsString(content);
      }

      await write('pubspec.yaml', 'name: removal_fixture\n'
          'environment:\n  sdk: ^3.11.0\n');
      const libSource = '''
int compute() => 1;
bool flag() => true;

int retInt() {
  return compute();
}

String retString() {
  return 'x';
}

String retEmptyString() {
  return '';
}

bool retBool() {
  return flag();
}

bool retTrueLiteral() {
  return true;
}

int? retNullableInt() {
  return compute();
}

List<int> retList() {
  return [1];
}

Map<String, int> retMap() {
  return {'a': 1};
}

Future<int> retAsync() async {
  return compute();
}

dynamic retDynamic() {
  return compute();
}

void retVoid() {
  return;
}

int outerWithClosure() {
  final f = () {
    return compute();
  };
  return f();
}

T retGeneric<T extends num>(T v) {
  return v;
}

T? retGenericNullable<T>(T v) {
  return v;
}

class Service {
  int methodRet() {
    return compute();
  }

  int get getterRet {
    return compute();
  }
}
''';
      await write('lib/values.dart', libSource);
      final pubGet = await Process.run(
          Platform.resolvedExecutable, ['pub', 'get', '--offline'],
          workingDirectory: dir.path);
      expect(pubGet.exitCode, 0, reason: '${pubGet.stderr}');
      final resolved = await ResolvedTarget.tryCreate(dir.path,
          probeFile: 'lib/values.dart');
      expect(resolved, isNotNull);
      final unit = await resolved!.resolvedUnit('lib/values.dart');
      expect(unit, isNotNull);
      mutants = generateMutantsFromResolved(
          'lib/values.dart', libSource, unit!);
      resolved.dispose();
    });

    List<String> replacementsFor(String functionName) => mutants
        .where((m) =>
            m.mutatorName == 'ReturnValue' &&
            m.functionName == functionName)
        .map((m) => m.replacement)
        .toList();

    test('one constant per admitted kind, chosen by return type', () {
      expect(replacementsFor('retInt'), ['0']);
      expect(replacementsFor('retString'), ["''"]);
      expect(replacementsFor('retBool'), ['true', 'false']);
      expect(replacementsFor('retNullableInt'),
          containsAll(['null', '0']));
      expect(replacementsFor('retList'), ['[]']);
      expect(replacementsFor('retMap'), ['{}']);
      expect(replacementsFor('retAsync'), ['0']);
      expect(replacementsFor('retDynamic'), ['null']);
      expect(replacementsFor('methodRet'), ['0']);
      expect(replacementsFor('getterRet'), ['0']);
    });

    test('skips constants the expression already is, boolean '
        'literals, void and unprovable generics', () {
      expect(replacementsFor('retEmptyString'), isEmpty);
      // The BooleanLiteral mutator already flips `return true`.
      expect(replacementsFor('retTrueLiteral'), isEmpty);
      expect(replacementsFor('retVoid'), isEmpty);
      // T extends num admits no concrete constant.
      expect(replacementsFor('retGeneric'), isEmpty);
      // T? admits null only.
      expect(replacementsFor('retGenericNullable'), ['null']);
    });

    test('a return inside a closure belongs to the closure', () {
      // Only the outer function's own `return f();` is mutated.
      expect(replacementsFor('outerWithClosure'), ['0']);
    });

    test('syntactic generation produces no ReturnValue mutants', () {
      final syntactic = generateMutants('lib/values.dart', '''
int retInt() {
  return compute();
}
int compute() => 1;
''');
      expect(
          syntactic.where((m) => m.mutatorName == 'ReturnValue'),
          isEmpty);
    });
  });

  group('removal survivors end-to-end (classic, schemata, coverage)',
      () {
    Future<Directory> makeFixture() async {
      final dir = await Directory.systemTemp
          .createTemp('dart_mutator_removal_e2e_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      Future<void> write(String rel, String content) async {
        final file = File(p.join(dir.path, rel));
        await file.parent.create(recursive: true);
        await file.writeAsString(content);
      }

      await write('pubspec.yaml', '''
name: removal_e2e
version: 0.1.0
publish_to: none
environment:
  sdk: ^3.11.0
dev_dependencies:
  test: ^1.25.8
''');
      await write('lib/effects.dart', '''
int counter = 0;

void bump() {
  counter++;
}

void touch() {
  bump();
}

void decorate() {
  print('decorative');
}

int add(int a, int b) {
  return a + b;
}
''');
      await write('test/effects_test.dart', '''
import 'package:removal_e2e/effects.dart';
import 'package:test/test.dart';

void main() {
  test('touch bumps the counter', () {
    counter = 0;
    touch();
    expect(counter, 1);
  });
  test('add', () {
    expect(add(1, 2), 3);
  });
}
''');
      final pubGet = await Process.run(
          Platform.resolvedExecutable, ['pub', 'get', '--offline'],
          workingDirectory: dir.path);
      expect(pubGet.exitCode, 0, reason: '${pubGet.stderr}');
      return dir;
    }

    test('a surviving removal lands in removalSurvivors; a killed '
        'one does not — and schemata/coverage agree',
        timeout: const Timeout(Duration(minutes: 10)), () async {
      final dir = await makeFixture();
      final classic = await runMutationTesting(dir.path);

      final bumpRemoval = classic.results.singleWhere((r) =>
          r.mutant.mutatorName == 'StatementRemoval' &&
          r.mutant.original.contains('bump();') &&
          r.mutant.functionName == 'touch');
      expect(bumpRemoval.status, MutantStatus.killed,
          reason: 'the counter test observes the call');

      final printRemoval = classic.results.singleWhere((r) =>
          r.mutant.mutatorName == 'StatementRemoval' &&
          r.mutant.original.contains('print('));
      expect(printRemoval.status, MutantStatus.survived,
          reason: 'nothing observes the decorative print');

      expect(classic.removalSurvivors.map((r) => r.mutant.id),
          contains(printRemoval.mutant.id));
      expect(classic.removalSurvivors.map((r) => r.mutant.id),
          isNot(contains(bumpRemoval.mutant.id)));

      // Schemata and coverage judge the removal mutants through
      // the classic path; verdicts must agree with classic mode.
      final byId = {
        for (final r in classic.results) r.mutant.id: r.status
      };
      final schemata =
          await runMutationTesting(dir.path, schemata: true);
      for (final r in schemata.results) {
        expect(r.status, byId[r.mutant.id],
            reason: 'schemata disagrees on ${r.mutant.id}');
      }
      final coverage =
          await runMutationTesting(dir.path, coverage: true);
      for (final r in coverage.results) {
        expect(r.status, byId[r.mutant.id],
            reason: 'coverage disagrees on ${r.mutant.id}');
      }
    });
  });
}
