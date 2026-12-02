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

  int compute() => value * 3;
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

int coalesceCall(Box box) => box.compute() ?? 3;

double coalesceConditional(bool flag) => 1.0 ?? (flag ? 2 : 3);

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

extension type NullableRep(int? v) {
  int get doubled => (v ?? 0) * 2;
}

extension type NonNullRep(int v) {
  int get doubled => v * 2;
}

int awareExtNullable(NullableRep e) => e?.doubled ?? -1;

int awareExtNonNull(NonNullRep e) => e?.doubled ?? -1;

NullableRep coalesceExtNullable(NullableRep e) => e ?? NullableRep(9);

NullableRep bangExtNullable(NullableRep e) => e!;

T coalesceBoundExt<T extends NullableRep>(T e, T fallback) =>
    e ?? fallback;

num coalesceMixed() => 1 ?? 2.5;

num pick(num? a, num b) => a ?? b;

num mixedLiteral() => 1.0 ?? 2;

extension NumTag on num {
  String get tag => 'num';
}

String coercedTag() => (1.0 ?? 2).tag;

extension NumOk on num {
  bool get ok => this == 1;
}

extension IntOk on int {
  bool get ok => true;
}

bool parenCoercedTag() => (1.0 ?? (2)).ok;

List<int> coalesceEmptyList(List<int>? xs) => xs ?? [];

int Function() coalesceClosure(int Function()? c) => c ?? () => 1;

List<T> genericList<T>(T x) => [x];

List<num> coalesceGenericCall(List<num>? xs) => xs ?? genericList(1);

List<num> coalesceGenericCallExplicit(List<num>? xs) =>
    xs ?? genericList<num>(1);

List<num> coalesceGenericLeft(List<num> fallback) =>
    genericList(1) ?? fallback;

class GenericBox {
  List<T> make<T>(T x) => [x];
}

List<num> coalesceGenericMethod(List<num>? xs) =>
    xs ?? GenericBox().make(1);

List<T> Function<T>(T) coalesceGenericTearOff(
        List<T> Function<T>(T)? f) =>
    f ?? genericList;

List<T> Function<T>(T) coalesceGenericMethodTearOff(
        List<T> Function<T>(T)? f) =>
    f ?? GenericBox().make;

int _coalesceCounter = 0;

int counted() {
  _coalesceCounter++;
  return 0;
}

int coalesceDiscardRight(int a) => a ?? counted();

List<int>? probeAssign(List<int> value) => value;

extension ListNumPromotedOk on List<num> {
  bool get promotedOk => false;
}

extension ListIntPromotedOk on List<int> {
  bool get promotedOk => true;
}

bool coalescePromoted(List<num> xs) =>
    (probeAssign(xs = <int>[1]) ?? xs).promotedOk;

int Function() makeClosure<T>(T value) => () => 0;

int coalesceCalleeCall(int? fallback) => fallback ?? makeClosure(1)();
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

  group('extension types and the equivalence proof', () {
    test('an extension type with a nullable representation is NOT '
        'proven non-nullable, whatever the operator', () {
      // `extension type NullableRep(int? v)` has no `?` suffix,
      // yet NullableRep(null) wraps null: ?. short-circuits, ??
      // falls through and ! throws, so none of these mutants is
      // equivalent.
      final aware = byKind('awareExtNullable', 'NullAwareAccess');
      expect(aware, hasLength(1));
      expect(aware.single.equivalentReason, isNull);

      final coalesce =
          byKind('coalesceExtNullable', 'NullCoalesce');
      expect(coalesce, hasLength(2));
      for (final m in coalesce) {
        expect(m.equivalentReason, isNull, reason: m.id);
      }

      final bang = byKind('bangExtNullable', 'NullAssertionRemoval');
      expect(bang, hasLength(1));
      expect(bang.single.equivalentReason, isNull);
    });

    test('an extension type with a non-nullable representation '
        'may still be proven', () {
      final aware = byKind('awareExtNonNull', 'NullAwareAccess');
      expect(aware, hasLength(1));
      expect(aware.single.equivalentReason, isNotNull);
      expect(aware.single.equivalentReason, startsWith('equivalent:'));
    });

    test('the proof follows a type parameter bound by an '
        'extension type', () {
      final mutants = byKind('coalesceBoundExt', 'NullCoalesce');
      expect(mutants, hasLength(2));
      for (final m in mutants) {
        expect(m.equivalentReason, isNull,
            reason: 'T extends NullableRep can wrap null: ${m.id}');
      }
    });
  });

  group('keep-left equivalence needs an identical static type', () {
    test('(1 ?? 2.5) is num, the kept 1 is int: NOT equivalent', () {
      final mutants = byKind('coalesceMixed', 'NullCoalesce');
      expect(mutants, hasLength(2));
      final keepLeft = mutants.singleWhere((m) => m.replacement == '1');
      expect(keepLeft.equivalentReason, isNull,
          reason: 'member lookup on the result dispatches on the '
              'static type: (1 ?? 2.5).tag uses the num extension, '
              '(1).tag the int one');
    });
  });

  group('type-changing operand replacements are classic-only', () {
    test('a kept operand with the whole type stays eligible', () {
      final mutants = byKind('pick', 'NullCoalesce');
      final keepRight = mutants.singleWhere((m) => m.replacement == 'b');
      expect(keepRight.typeChangingOperand, isFalse,
          reason: 'num kept where num stood: types are identical');
      expect(schemataEligible(keepRight), isTrue);
      expect(weakEligible(keepRight), isTrue,
          reason: 'the probe decides this one — via its '
              'runtime-type comparison, not plain ==');
    });

    test('a kept operand with a different type is excluded from '
        'schemata and weak', () {
      final pickLeft = byKind('pick', 'NullCoalesce')
          .singleWhere((m) => m.replacement == 'a');
      expect(pickLeft.typeChangingOperand, isTrue,
          reason: 'num? kept where num stood');
      expect(schemataEligible(pickLeft), isFalse);
      expect(weakEligible(pickLeft), isFalse);

      for (final m in byKind('mixedLiteral', 'NullCoalesce')) {
        expect(m.typeChangingOperand, isTrue,
            reason: 'num expression, int/double operand: ${m.id}');
        expect(schemataEligible(m), isFalse);
        expect(weakEligible(m), isFalse);
      }
    });

    test('an integer literal the ?? coerced to double still '
        'counts as type-changing on the right', () {
      // In `(1.0 ?? 2).tag` the ?? types as double and the
      // literal 2 is coerced with it, so the static types read
      // identical — yet the classic keep-right mutant `(2).tag`
      // re-reads 2 as an int. Keep-left, by contrast, is
      // genuinely equivalent here (double for double).
      final mutants = byKind('coercedTag', 'NullCoalesce');
      expect(mutants, hasLength(2));
      final keepRight = mutants.singleWhere((m) => m.replacement == '2');
      expect(keepRight.typeChangingOperand, isTrue);
      expect(schemataEligible(keepRight), isFalse);
      expect(weakEligible(keepRight), isFalse);
      final keepLeft = mutants.singleWhere((m) => m.replacement == '1.0');
      expect(keepLeft.equivalentReason, isNotNull);
      // The whitelist flags the literal anyway: a numeric
      // literal is not a context-independent operand shape, so
      // it is never schemata/weak-eligible. The flag is moot
      // here — an equivalence-proven mutant is Ignored before
      // any mode routing happens.
      expect(keepLeft.typeChangingOperand, isTrue);
    });

    test('a conditional operand counts as type-changing: its '
        'branches inherit the ?? context one level down', () {
      // In `(1.0 ?? (flag ? 2 : 3))` the conditional's static
      // type inside the ?? is double — inherited from the other
      // operand — so it reads identical to the whole
      // expression's, yet standalone the same conditional is
      // int-typed again. Enumerating dangerous shapes cannot
      // keep up with contextual typing; the whitelist keeps
      // only intrinsically-typed operands eligible, and a
      // ConditionalExpression is not one.
      final mutants = byKind('coalesceConditional', 'NullCoalesce');
      expect(mutants, hasLength(2));
      final keepRight = mutants
          .singleWhere((m) => m.replacement == '(flag ? 2 : 3)');
      expect(keepRight.typeChangingOperand, isTrue);
      expect(schemataEligible(keepRight), isFalse);
      expect(weakEligible(keepRight), isFalse);
    });

    test('identifier, property and invocation operands with '
        'the whole type stay eligible', () {
      // The kept shapes whose type is intrinsic — fixed by the
      // declaration they denote: `b` (a SimpleIdentifier, in
      // 'a kept operand with the whole type stays eligible'
      // above), `box.value` (a PrefixedIdentifier) and
      // `box.compute()` (a MethodInvocation).
      final propLeft = byKind('coalesceNonNull', 'NullCoalesce')
          .singleWhere((m) => m.replacement == 'box.value');
      expect(propLeft.typeChangingOperand, isFalse);
      expect(schemataEligible(propLeft), isTrue);
      expect(weakEligible(propLeft), isTrue);
      final callLeft = byKind('coalesceCall', 'NullCoalesce')
          .singleWhere((m) => m.replacement == 'box.compute()');
      expect(callLeft.typeChangingOperand, isFalse);
      expect(schemataEligible(callLeft), isTrue,
          reason: 'an invocation operand is intrinsically typed; '
              'weak probing stays off for it only because a call '
              'is not a side-effect-free probe operand');
    });

    test('a parenthesised coerced integer literal still counts '
        'as type-changing on the right', () {
      // `(1.0 ?? (2)).ok`: the parentheses do not stop the ??
      // from coercing 2 to double (the original dispatches .ok
      // through the num extension), but the classic keep-right
      // mutant `((2)).ok` reads 2 as an int again. A shape check
      // that does not look through parentheses misses this and
      // lets schemata report a false kill.
      final mutants = byKind('parenCoercedTag', 'NullCoalesce');
      expect(mutants, hasLength(2));
      final keepRight =
          mutants.singleWhere((m) => m.replacement == '(2)');
      expect(keepRight.typeChangingOperand, isTrue);
      expect(schemataEligible(keepRight), isFalse);
      expect(weakEligible(keepRight), isFalse);
    });

    test('a collection literal operand counts as type-changing '
        'even when the static types inside the ?? match', () {
      // In `xs ?? []` with xs a List<int>?, the [] has static
      // type List<int> *inside* the expression — the ??'s
      // combined type is its context. Standalone, the same []
      // re-infers (List<dynamic> with no context), so type
      // identity inside the original AST proves nothing.
      final mutants = byKind('coalesceEmptyList', 'NullCoalesce');
      expect(mutants, hasLength(2));
      final keepRight = mutants.singleWhere((m) => m.replacement == '[]');
      expect(keepRight.typeChangingOperand, isTrue);
      expect(schemataEligible(keepRight), isFalse);
      expect(weakEligible(keepRight), isFalse);
    });

    test('a function literal operand counts as type-changing: '
        'its type is context-derived too', () {
      final mutants = byKind('coalesceClosure', 'NullCoalesce');
      expect(mutants, hasLength(2));
      final keepRight =
          mutants.singleWhere((m) => m.replacement == '() => 1');
      expect(keepRight.typeChangingOperand, isTrue);
      expect(schemataEligible(keepRight), isFalse);
      expect(weakEligible(keepRight), isFalse);
    });

    test('a generic invocation whose type arguments are inferred '
        'from the ?? counts as type-changing', () {
      // `xs ?? genericList(1)` with xs a List<num>?: inside the
      // ?? the fallback infers T = num from the left operand, so
      // its static type reads identical to the whole
      // expression's — yet the standalone replacement
      // `genericList(1)` infers T = int from its argument, and
      // member lookup on the result dispatches differently.
      // Inference, not the expression's shape, is the channel.
      final mutants = byKind('coalesceGenericCall', 'NullCoalesce');
      expect(mutants, hasLength(2));
      final keepRight =
          mutants.singleWhere((m) => m.replacement == 'genericList(1)');
      expect(keepRight.typeChangingOperand, isTrue);
      expect(schemataEligible(keepRight), isFalse);
      expect(weakEligible(keepRight), isFalse);

      // The same channel on the left: keep-left keeps an
      // invocation whose inference the ?? combination fed.
      final leftMutants = byKind('coalesceGenericLeft', 'NullCoalesce');
      final keepLeft = leftMutants
          .singleWhere((m) => m.replacement == 'genericList(1)');
      expect(keepLeft.typeChangingOperand, isTrue);

      // A generic *method* invocation infers the same way.
      final methodMutants =
          byKind('coalesceGenericMethod', 'NullCoalesce');
      final methodKeepRight = methodMutants
          .singleWhere((m) => m.replacement == 'GenericBox().make(1)');
      expect(methodKeepRight.typeChangingOperand, isTrue);
      expect(schemataEligible(methodKeepRight), isFalse);
      expect(weakEligible(methodKeepRight), isFalse);
    });

    test('a generic invocation with spelled type arguments stays '
        'eligible', () {
      // `genericList<num>(1)` fixes the instantiation in the
      // source: nothing is inferred, from the ?? or anywhere
      // else, so the operand's type is intrinsic after all.
      final mutants =
          byKind('coalesceGenericCallExplicit', 'NullCoalesce');
      expect(mutants, hasLength(2));
      final keepRight = mutants.singleWhere(
          (m) => m.replacement == 'genericList<num>(1)');
      expect(keepRight.typeChangingOperand, isFalse);
      expect(schemataEligible(keepRight), isTrue);
    });

    test('a generic function or method tear-off counts as '
        'type-changing', () {
      // A tear-off of a generic function is instantiated by the
      // context it is used in: inside the ?? the combined type
      // is that context, standalone it is not, so the static
      // type the identifier has inside the expression (here the
      // generic function type itself, identical to the whole
      // expression's) proves nothing about the replacement.
      final mutants = byKind('coalesceGenericTearOff', 'NullCoalesce');
      expect(mutants, hasLength(2));
      final keepRight =
          mutants.singleWhere((m) => m.replacement == 'genericList');
      expect(keepRight.typeChangingOperand, isTrue);
      expect(schemataEligible(keepRight), isFalse);
      expect(weakEligible(keepRight), isFalse);

      // The same for a generic method tear-off reached through
      // a property access.
      final methodMutants =
          byKind('coalesceGenericMethodTearOff', 'NullCoalesce');
      final methodKeepRight = methodMutants
          .singleWhere((m) => m.replacement == 'GenericBox().make');
      expect(methodKeepRight.typeChangingOperand, isTrue);
      expect(schemataEligible(methodKeepRight), isFalse);
      expect(weakEligible(methodKeepRight), isFalse);
    });

    test('a swap whose discarded operand may change state '
        'counts as type-changing, in both directions', () {
      // Keep-left discards the right operand. `counted()` is an
      // invocation the purity analysis cannot prove pure, so
      // judging the swap through schemata or a probe — which
      // evaluate the original expression too — would run a call
      // the classic replacement drops.
      final discardRight = byKind('coalesceDiscardRight', 'NullCoalesce');
      expect(discardRight, hasLength(2));
      final keepLeft =
          discardRight.singleWhere((m) => m.replacement == 'a');
      expect(keepLeft.typeChangingOperand, isTrue);
      expect(schemataEligible(keepLeft), isFalse);
      expect(weakEligible(keepLeft), isFalse);
      // Keep-right in the same expression discards only the
      // identifier `a`: the kept invocation is intrinsically
      // typed and stays eligible.
      final keepRight =
          discardRight.singleWhere((m) => m.replacement == 'counted()');
      expect(keepRight.typeChangingOperand, isFalse);
      expect(schemataEligible(keepRight), isTrue);

      // The reviewer's promotion case, keep-right direction:
      // the discarded left operand is an invocation containing
      // an assignment (`xs = <int>[1]`), which the purity
      // analysis cannot prove pure, so the swap routes classic
      // whatever the type whitelist says about the kept `xs`.
      // (The assignment does not in fact promote `xs` on this
      // SDK — the ?? still reads List<num> — so the dispatch
      // divergence the review describes does not arise here;
      // the routing is pinned regardless, and the end-to-end
      // divergence is exercised through the increment variant
      // in null_coalesce_modes_test.dart, whose discarded
      // operand changes state the purity predicate admits.)
      final promoted = byKind('coalescePromoted', 'NullCoalesce');
      expect(promoted, hasLength(2));
      final promotedKeepRight =
          promoted.singleWhere((m) => m.replacement == 'xs');
      expect(promotedKeepRight.typeChangingOperand, isTrue);
      expect(schemataEligible(promotedKeepRight), isFalse);
      expect(weakEligible(promotedKeepRight), isFalse);
    });

    test('a non-generic outer call through a generic callee '
        'stays eligible: only root inference counts', () {
      // `makeClosure(1)()` — the inner call infers T = int,
      // but that inference is the inner expression's own: its
      // position as the outer call's function is identical
      // inside the ?? and in the standalone replacement, so
      // the ?? context cannot have steered it. The outer call
      // itself is not generic (its result is int for every T),
      // so the operand's type is intrinsic after all.
      final mutants = byKind('coalesceCalleeCall', 'NullCoalesce');
      expect(mutants, hasLength(2));
      final keepRight = mutants
          .singleWhere((m) => m.replacement == 'makeClosure(1)()');
      expect(keepRight.typeChangingOperand, isFalse);
      expect(schemataEligible(keepRight), isTrue);
    });

    test('syntactic generation proves no type identity either', () {
      final mutants = syntactic
          .where((m) =>
              m.mutatorName == 'NullCoalesce' &&
              m.functionName == 'coalesceNullable')
          .toList();
      expect(mutants, hasLength(2));
      for (final m in mutants) {
        expect(m.typeChangingOperand, isTrue);
        expect(schemataEligible(m), isFalse);
        expect(weakEligible(m), isFalse);
      }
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
