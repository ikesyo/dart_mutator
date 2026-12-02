import 'dart:io';

import 'package:dart_mutator/dart_mutator.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Tests for the null-aware / await mutators (`NullAwareAccess`,
/// `NullCoalesce`, `AwaitRemoval`, `NullAssertionRemoval`) and
/// the analyzer-proven equivalence marking: mutants whose
/// resolved types prove they cannot change behaviour carry an
/// `equivalent:` reason; nullable counter-cases must NOT be
/// marked.
void main() {
  const libSource = '''
class Box {
  int value = 0;
  void inc() {
    value++;
  }

  int get doubled => value * 2;
}

int? maybeInt(bool b) => b ? 7 : null;
Box? maybeBox(bool b) => b ? Box() : null;
List<int>? maybeList(bool b) => b ? [1] : null;

int awareOnNonNull(Box box) {
  final a = box?.doubled;
  final b = box?.value;
  return (a ?? 0) + (b ?? 0);
}

int awareOnNullable(Box? box) {
  final a = box?.doubled;
  return a ?? -1;
}

void awareCallNullable(Box? box) {
  box?.inc();
}

int awareIndexNullable(List<int>? xs) {
  return xs?[0] ?? -1;
}

int awareIndexNonNull(List<int> xs) {
  return xs?[0] ?? -1;
}

int coalesceNonNull(Box box) {
  return box.value ?? 3;
}

int coalesceNullable(bool b) {
  return maybeInt(b) ?? -1;
}

int bangNullable(bool b) {
  return maybeInt(b)!;
}

int bangNonNull(Box box) {
  return box.value!;
}

Future<int> fetch() async => 7;

Future<int> useAwait() async {
  final v = await fetch();
  return v;
}
''';

  late List<Mutant> resolved;
  late List<Mutant> syntactic;

  setUpAll(() async {
    final dir =
        await Directory.systemTemp.createTemp('dart_mutator_nullaware_');
    addTearDown(() => dir.delete(recursive: true));
    Future<void> write(String rel, String content) async {
      final file = File(p.join(dir.path, rel));
      await file.parent.create(recursive: true);
      await file.writeAsString(content);
    }

    await write('pubspec.yaml',
        'name: nullaware_fixture\nenvironment:\n  sdk: ^3.11.0\n');
    await write('lib/nulls.dart', libSource);
    final pubGet = await Process.run(
        Platform.resolvedExecutable, ['pub', 'get', '--offline'],
        workingDirectory: dir.path);
    expect(pubGet.exitCode, 0, reason: '${pubGet.stderr}');
    final target = await ResolvedTarget.tryCreate(dir.path,
        probeFile: 'lib/nulls.dart');
    expect(target, isNotNull);
    final unit = await target!.resolvedUnit('lib/nulls.dart');
    expect(unit, isNotNull);
    resolved =
        generateMutantsFromResolved('lib/nulls.dart', libSource, unit!);
    target.dispose();
    syntactic = generateMutants('lib/nulls.dart', libSource);
  });

  List<Mutant> byKind(String functionName, String kind) => resolved
      .where((m) => m.functionName == functionName && m.mutatorName == kind)
      .toList();

  group('NullAwareAccess', () {
    test('?. -> . on property and method call and index', () {
      final prop = byKind('awareOnNullable', 'NullAwareAccess');
      expect(prop, hasLength(1));
      expect(prop.single.original, '?.');
      expect(prop.single.replacement, '.');

      final call = byKind('awareCallNullable', 'NullAwareAccess');
      expect(call, hasLength(1));
      expect(call.single.replacement, '.');

      final index = byKind('awareIndexNullable', 'NullAwareAccess');
      expect(index, hasLength(1));
      expect(index.single.original, '?');
      expect(index.single.replacement, isEmpty);
    });

    test('a provably non-nullable receiver makes it equivalent', () {
      final mutants = byKind('awareOnNonNull', 'NullAwareAccess');
      expect(mutants, hasLength(2));
      for (final m in mutants) {
        expect(m.equivalentReason, isNotNull);
        expect(m.equivalentReason, startsWith('equivalent:'));
        expect(m.equivalentReason, contains('Box'));
      }
      final index = byKind('awareIndexNonNull', 'NullAwareAccess');
      expect(index, hasLength(1));
      expect(index.single.equivalentReason, isNotNull);
    });

    test('a nullable receiver is NOT equivalence-marked', () {
      for (final m in [
        ...byKind('awareOnNullable', 'NullAwareAccess'),
        ...byKind('awareCallNullable', 'NullAwareAccess'),
        ...byKind('awareIndexNullable', 'NullAwareAccess'),
      ]) {
        expect(m.equivalentReason, isNull,
            reason: '${m.id} must stay executable');
      }
    });
  });

  group('NullCoalesce', () {
    test('two mutants, one per kept side, spanning the expression', () {
      final mutants = byKind('coalesceNullable', 'NullCoalesce');
      expect(mutants, hasLength(2));
      expect(mutants.map((m) => m.replacement),
          containsAll(['maybeInt(b)', '-1']));
      for (final m in mutants) {
        expect(m.original, 'maybeInt(b) ?? -1');
        expect(m.equivalentReason, isNull,
            reason: 'nullable left operand: nothing is proven');
      }
    });

    test('non-nullable left: keep-left is equivalent, keep-right '
        'is NOT (it discards the real value)', () {
      final mutants = byKind('coalesceNonNull', 'NullCoalesce');
      expect(mutants, hasLength(2));
      final keepLeft =
          mutants.singleWhere((m) => m.replacement == 'box.value');
      expect(keepLeft.equivalentReason, isNotNull);
      expect(keepLeft.equivalentReason, startsWith('equivalent:'));
      final keepRight = mutants.singleWhere((m) => m.replacement == '3');
      expect(keepRight.equivalentReason, isNull,
          reason: 'box.value ?? 3 -> 3 changes the result whenever '
              'value != 3, so it must stay executable');
    });
  });

  group('NullAssertionRemoval', () {
    test('deletes the ! token', () {
      final mutants = byKind('bangNullable', 'NullAssertionRemoval');
      expect(mutants, hasLength(1));
      expect(mutants.single.original, '!');
      expect(mutants.single.replacement, isEmpty);
      expect(mutants.single.equivalentReason, isNull,
          reason: 'operand is int?: the assertion can fail');
    });

    test('a non-nullable operand makes it equivalent', () {
      final mutants = byKind('bangNonNull', 'NullAssertionRemoval');
      expect(mutants, hasLength(1));
      expect(mutants.single.equivalentReason, isNotNull);
      expect(mutants.single.equivalentReason,
          startsWith('equivalent:'));
    });
  });

  group('AwaitRemoval', () {
    test('replaces the whole await expression with its operand', () {
      final mutants = byKind('useAwait', 'AwaitRemoval');
      expect(mutants, hasLength(1));
      expect(mutants.single.original, 'await fetch()');
      expect(mutants.single.replacement, 'fetch()');
      expect(mutants.single.equivalentReason, isNull,
          reason: 'await removal is never equivalence-proven');
    });
  });

  group('syntactic fallback', () {
    test('group B mutators fire, but nothing is equivalence-marked '
        'and ReturnValue stays off', () {
      for (final kind in [
        'NullAwareAccess',
        'NullCoalesce',
        'AwaitRemoval',
        'NullAssertionRemoval',
      ]) {
        expect(syntactic.where((m) => m.mutatorName == kind),
            isNotEmpty,
            reason: '$kind should fire syntactically');
      }
      expect(syntactic.where((m) => m.equivalentReason != null),
          isEmpty);
      expect(syntactic.where((m) => m.mutatorName == 'ReturnValue'),
          isEmpty);
    });
  });
}
