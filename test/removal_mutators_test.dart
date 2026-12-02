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

    test('repeated identical sections get distinct ids', () {
      final mutants = generateMutants('lib/run.dart', '''
class B {
  B step() => this;
  B reset() => this;
}

B make(B b) => b..step()..reset()..step();
''');
      final cascadeRemovals = mutants
          .where((m) => m.mutatorName == 'CallRemoval')
          .toList();
      expect(cascadeRemovals, hasLength(3));
      final steps = cascadeRemovals
          .where((m) => m.original == '..step()')
          .toList();
      expect(steps, hasLength(2));
      expect(steps[0].id, isNot(steps[1].id),
          reason: 'removing the first step() and the last are '
              'different edits (a reset() sits between them) and '
              'must not share a verdict-cache / accept-list id');
      expect(cascadeRemovals.map((m) => m.id).toSet(),
          hasLength(3));
    });

    test('same-named methods of two extension types get distinct '
        'ids: the scope names the extension type', () {
      final mutants = generateMutants('lib/run.dart', '''
class B {
  B step() => this;
}

extension type A(B b) {
  void run() {
    b..step();
  }
}

extension type C(B b) {
  void run() {
    b..step();
  }
}
''');
      final removals = mutants
          .where((m) => m.mutatorName == 'CallRemoval')
          .toList();
      expect(removals, hasLength(2));
      expect(removals.map((m) => m.scopePath).toSet(),
          {'lib/run.dart::A::run', 'lib/run.dart::C::run'},
          reason: 'without the extension type in the scope both '
              'ids start with lib/run.dart::run and the identical '
              'method-relative path and edit text make them equal');
      expect(removals.map((m) => m.id).toSet(), hasLength(2));
    });

    test('same-named local functions in distinct outer functions '
        'get distinct ids: the scope names the outer function', () {
      final mutants = generateMutants('lib/run.dart', '''
class B {
  B step() => this;
}

void outer1() {
  void inner() {
    B()..step();
  }

  inner();
}

void outer2() {
  void inner() {
    B()..step();
  }

  inner();
}
''');
      final removals = mutants
          .where((m) => m.mutatorName == 'CallRemoval')
          .toList();
      expect(removals, hasLength(2));
      expect(removals.map((m) => m.scopePath).toSet(), {
        'lib/run.dart::outer1::inner',
        'lib/run.dart::outer2::inner',
      });
      expect(removals.map((m) => m.id).toSet(), hasLength(2));
    });

    test('the first section of a null-shorting cascade is kept: '
        'its ?.. guards the remaining sections', () {
      final mutants = generateMutants('lib/run.dart', '''
class B {
  B first() => this;
  B second() => this;
}

void run(B? b) {
  b?..first()..second();
}

void runPlain(B b) {
  b..first()..second();
}
''');
      final shorting = mutants
          .where((m) =>
              m.mutatorName == 'CallRemoval' &&
              m.functionName == 'run')
          .toList();
      expect(shorting.map((m) => m.original), ['..second()'],
          reason: 'removing ?..first() would drop the null guard '
              'for second()');
      final plain = mutants
          .where((m) =>
              m.mutatorName == 'CallRemoval' &&
              m.functionName == 'runPlain')
          .toList();
      expect(plain.map((m) => m.original),
          containsAll(['..first()', '..second()']));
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
import 'dart:async';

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

T identityBare<T>(T x) {
  return x;
}

String retDoubleQuotedEmpty() {
  return "";
}

double retZeroDouble() {
  return 0.0;
}

num retZeroNum() {
  return 0.0;
}

List<int> retConstTypedEmpty() {
  return const <int>[];
}

List<int> retPlainEmpty() {
  return [];
}

int dedupCoalesce(int? x) {
  return x ?? 0;
}

num dedupCoalesceNum(double? x) {
  return x ?? 0;
}

T? retGenericNullable<T>(T v) {
  return v;
}

FutureOr<int>? retFutureOrNullable() {
  return compute();
}

FutureOr<int> retFutureOrPlain() {
  return compute();
}

extension type ExtNullableRep(int? v) {}

ExtNullableRep retExtNullable(ExtNullableRep x) {
  return x;
}

ExtNullableRep? retExtNullableSuffix(ExtNullableRep x) {
  return x;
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

    test('a bare type parameter gets no null mutant: a nullable '
        'bound does not make null assignable to every T', () {
      // T identity<T>(T x) has the implicit bound Object?, yet
      // T can be instantiated with int.
      expect(replacementsFor('identityBare'), isEmpty);
    });

    test('an extension type over a nullable representation gets '
        'no null mutant: null is not assignable to it', () {
      // E(int? v) *values* can wrap null, but `return null;`
      // does not compile for a declared return type of E — the
      // assignability question follows the type's own suffix,
      // not its representation type.
      expect(replacementsFor('retExtNullable'), isEmpty);
      // Written with a suffix, null is assignable again; int?
      // (retNullableInt, above) likewise keeps its null mutant.
      expect(replacementsFor('retExtNullableSuffix'), ['null']);
    });

    test('a nullable FutureOr admits null through its own '
        'suffix; a bare FutureOr only through its argument', () {
      // `FutureOr<int>?` is nullable as written: its own suffix
      // is checked before the FutureOr unwrapping, so the null
      // mutant is emitted (an earlier version recursed into
      // int first and missed it). A bare `FutureOr<int>`
      // unwraps to int, which admits no null — and no other
      // constant is proposed for a FutureOr return either.
      expect(replacementsFor('retFutureOrNullable'), ['null']);
      expect(replacementsFor('retFutureOrPlain'), isEmpty);
    });

    test('a literal with the constant\'s value is a no-op even '
        'under a different spelling', () {
      // `return "";` vs the '' constant: only the quote style
      // would change.
      expect(replacementsFor('retDoubleQuotedEmpty'), isEmpty);
      // `return 0.0;` in a double function vs the 0 constant:
      // the int is coerced back to the very same double.
      expect(replacementsFor('retZeroDouble'), isEmpty);
      // A plain empty list literal vs the [] constant.
      expect(replacementsFor('retPlainEmpty'), isEmpty);
    });

    test('a double literal in a num function is NOT a no-op for '
        'the 0 constant: the value\'s type is observable', () {
      // `num f() { return 0.0; }` -> `return 0;` flips
      // `f() is int` from false to true, so the mutant is real
      // and must be emitted.
      expect(replacementsFor('retZeroNum'), ['0']);
    });

    test('a const typed empty list is NOT a no-op for the [] '
        'constant: constness and typing are observable', () {
      // `return const <int>[];` -> `return [];` yields a mutable
      // list where the original rejects add().
      expect(replacementsFor('retConstTypedEmpty'), ['[]']);
    });

    test('byte-identical edits from two mutators are one mutant', () {
      // `return x ?? 0;`: ReturnValue -> 0 and NullCoalesce
      // keep-right replace the same span with the same text.
      final zeros = mutants
          .where((m) =>
              m.functionName == 'dedupCoalesce' &&
              m.original == 'x ?? 0' &&
              m.replacement == '0')
          .toList();
      expect(zeros, hasLength(1),
          reason: 'one edit, one mutant — the verdict must not '
              'be weighted twice');
      expect(zeros.single.mutatorName, 'ReturnValue',
          reason: 'the first proposer wins');
      // The keep-left mutant is a different edit and stays.
      expect(
          mutants.where((m) =>
              m.functionName == 'dedupCoalesce' &&
              m.mutatorName == 'NullCoalesce'),
          hasLength(1));
    });

    test('dedup merges a later proposer\'s classic-only routing '
        'restriction into the kept mutant', () {
      // `num f(double? x) { return x ?? 0; }`: ReturnValue
      // proposes 0 first; NullCoalesce keep-right proposes the
      // same edit flagged type-changing (an int kept where the
      // expression is num). The merged mutant keeps the first
      // proposer's id but must keep the restriction — otherwise
      // it stays schemata/weak-eligible and a type-changing swap
      // gets judged by a non-classic path.
      final zeros = mutants
          .where((m) =>
              m.functionName == 'dedupCoalesceNum' &&
              m.original == 'x ?? 0' &&
              m.replacement == '0')
          .toList();
      expect(zeros, hasLength(1));
      expect(zeros.single.mutatorName, 'ReturnValue',
          reason: 'the first proposer\'s id is kept');
      expect(zeros.single.typeChangingOperand, isTrue);
      expect(schemataEligible(zeros.single), isFalse);
      expect(weakEligible(zeros.single), isFalse);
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
      // force: true — without it both runs would reuse the
      // classic verdicts from the shared cache and the comparison
      // could pass without either path judging anything.
      final byId = {
        for (final r in classic.results) r.mutant.id: r.status
      };
      final schemata = await runMutationTesting(dir.path,
          schemata: true, force: true);
      for (final r in schemata.results) {
        expect(r.status, byId[r.mutant.id],
            reason: 'schemata disagrees on ${r.mutant.id}');
      }
      final coverage = await runMutationTesting(dir.path,
          coverage: true, force: true);
      for (final r in coverage.results) {
        expect(r.status, byId[r.mutant.id],
            reason: 'coverage disagrees on ${r.mutant.id}');
      }
      // Proof the two forced runs actually executed the removal
      // mutants (through their classic path) instead of answering
      // from the cache the classic run just wrote.
      for (final (mode, run) in [
        ('schemata', schemata),
        ('coverage', coverage),
      ]) {
        for (final id in [bumpRemoval.mutant.id, printRemoval.mutant.id]) {
          final r = run.results.singleWhere((r) => r.mutant.id == id);
          expect(r.reused, isFalse,
              reason: '$mode run reused the cached verdict for $id');
          expect(r.origin, 'classic',
              reason: '$mode judges removal mutants classically');
        }
      }
    });
  });
}
