import 'dart:io';

import 'package:dart_mutator/dart_mutator.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Runner-level tests for `NullCoalesce` operand replacements
/// that are not proven type-preserving (the kept operand's
/// static type differs from the whole expression's, the operand
/// is not an intrinsically-typed shape — a literal, a
/// conditional, any composite whose type contextual typing can
/// rewrite — or its generic instantiation was inferred, as a
/// generic invocation's type arguments can be) and for swaps
/// whose discarded operand may change observable state (an
/// increment, an assignment, an invocation the purity analysis
/// cannot prove pure): schemata and
/// weak probing observe values through
/// the original expression's static type, so these mutants are
/// judged by the classic path in every mode — a schemata
/// conditional or a probe comparison would otherwise produce
/// verdicts the classic path disagrees with (in both directions:
/// false kills from extension dispatch, false survivals from
/// `1 == 1.0`).
void main() {
  group('NullCoalesce mode routing (end-to-end)', () {
    late Directory dir;

    setUpAll(() async {
      dir = await Directory.systemTemp
          .createTemp('dart_mutator_coalesce_modes_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      Future<void> write(String rel, String content) async {
        final file = File(p.join(dir.path, rel));
        await file.parent.create(recursive: true);
        await file.writeAsString(content);
      }

      await write('pubspec.yaml', '''
name: coalesce_modes
version: 0.1.0
publish_to: none
environment:
  sdk: ^3.11.0
dev_dependencies:
  test: ^1.25.8
''');
      await write('lib/dispatch.dart', '''
extension NumOk on num {
  bool get ok => this == 1;
}

extension IntOk on int {
  bool get ok => true;
}

bool check() => (1.0 ?? 2).ok;

bool checkParen() => (1.0 ?? (2)).ok;

bool checkConditional(bool flag) => (1.0 ?? (flag ? 2 : 3)).ok;

List<T> oneList<T>(T x) => [x];

extension ListNumOk on List<num> {
  bool get ok => length == 1 && first == 9;
}

extension ListIntOk on List<int> {
  bool get ok => true;
}

bool checkGeneric(List<num>? xs) => (xs ?? oneList(1)).ok;

int _counter = 0;

void resetCounter() {
  _counter = 0;
}

int checkIncrement() => ++_counter ?? _counter;

num pick(num? a, num b) => a ?? b;
''');
      await write('test/dispatch_test.dart', '''
import 'package:coalesce_modes/dispatch.dart';
import 'package:test/test.dart';

void main() {
  test('check is true', () {
    expect(check(), isTrue);
  });
  test('checkParen is true', () {
    expect(checkParen(), isTrue);
  });
  test('checkConditional is true', () {
    expect(checkConditional(true), isTrue);
    expect(checkConditional(false), isTrue);
  });
  test('checkGeneric is true', () {
    expect(checkGeneric([9]), isTrue);
  });
  test('checkIncrement counts once', () {
    resetCounter();
    expect(checkIncrement(), 1);
  });
  test('pick keeps the left operand\\'s runtime type', () {
    expect(pick(1, 1.0), isA<int>());
    expect(pick(null, 2.0), 2.0);
  });
}
''');
      final pubGet = await Process.run(
          Platform.resolvedExecutable, ['pub', 'get', '--offline'],
          workingDirectory: dir.path);
      expect(pubGet.exitCode, 0, reason: '${pubGet.stderr}');
    });

    test('schemata routes type-changing ?? mutants to classic; '
        'weak detects the int/double infection',
        timeout: const Timeout(Duration(minutes: 10)), () async {
      final classic = await runMutationTesting(dir.path);

      MutantResult coalesce(RunSummary run, String function,
              String replacement) =>
          run.results.singleWhere((r) =>
              r.mutant.mutatorName == 'NullCoalesce' &&
              r.mutant.functionName == function &&
              r.mutant.replacement == replacement);

      // Classic ground truth for the dispatch fixture. In
      // `(1.0 ?? 2).ok` the ?? is typed double (the literal 2 is
      // coerced by the double left operand), so the original
      // dispatches .ok through the num extension and answers
      // true; keep-left is genuinely equivalent (double kept for
      // double) and is Ignored. The classic keep-right mutant
      // `(2).ok` re-reads 2 as an int and dispatches through the
      // int extension — also true, so it survives. A schemata
      // conditional would have kept the double typing for the
      // int branch (conditionals coerce int literals the same
      // way), dispatched through num, and reported a kill that
      // does not exist.
      expect(coalesce(classic, 'check', '2').status,
          MutantStatus.survived);
      final classicKeepLeft = coalesce(classic, 'check', '1.0');
      expect(classicKeepLeft.status, MutantStatus.ignored);
      expect(classicKeepLeft.origin, 'equivalent');
      expect(coalesce(classic, 'pick', 'b').status,
          MutantStatus.killed,
          reason: 'pick(1, 1.0) must stay an int');

      final schemata = await runMutationTesting(dir.path,
          schemata: true, force: true);
      final schemataKeepRight = coalesce(schemata, 'check', '2');
      expect(schemataKeepRight.status, MutantStatus.survived,
          reason: 'schemata must not false-kill keep-right');
      expect(schemataKeepRight.origin, 'classic',
          reason: 'type-changing operand swaps are classic-only');
      expect(schemataKeepRight.reused, isFalse);
      // The parenthesised form routes the same way: parentheses
      // do not stop the coercion, so keep-right is type-changing
      // and classic judges it (Survived) — a schemata conditional
      // would dispatch ((2)) through num and false-kill it.
      final parenKeepRight = coalesce(schemata, 'checkParen', '(2)');
      expect(parenKeepRight.status, MutantStatus.survived,
          reason: 'schemata must not false-kill the parenthesised '
              'keep-right either');
      expect(parenKeepRight.origin, 'classic');
      expect(parenKeepRight.reused, isFalse);
      // The conditional form routes the same way: the kept
      // conditional's branches inherit the double context from
      // the ?? one level down, so static-type identity inside
      // the original AST proves nothing about the standalone
      // replacement — the whitelist keeps only
      // intrinsically-typed operands eligible, and a
      // ConditionalExpression is not one. Classic judges it
      // Survived (standalone, the conditional is int-typed and
      // dispatches through the int extension); a schemata
      // conditional would combine it with the double branch,
      // dispatch through num, and false-kill it.
      expect(
          coalesce(classic, 'checkConditional', '(flag ? 2 : 3)')
              .status,
          MutantStatus.survived);
      final condKeepRight =
          coalesce(schemata, 'checkConditional', '(flag ? 2 : 3)');
      expect(condKeepRight.status, MutantStatus.survived,
          reason: 'schemata must not false-kill the conditional '
              'keep-right either');
      expect(condKeepRight.origin, 'classic');
      expect(condKeepRight.reused, isFalse);
      // The generic-invocation form routes the same way: inside
      // `(xs ?? oneList(1))` the fallback infers T = num from
      // the left operand, so its static type reads identical to
      // the whole expression's — but the classic keep-right
      // replacement `(oneList(1)).ok` infers T = int from the
      // argument and dispatches .ok through the List<int>
      // extension (constant true: the mutant survives). A
      // schemata conditional would keep the List<num> typing
      // for the mutant branch and dispatch through the
      // List<num> extension, whose answer depends on the value
      // ([9], not [1]) — a kill that does not exist.
      expect(coalesce(classic, 'checkGeneric', 'oneList(1)').status,
          MutantStatus.survived);
      final genericKeepRight =
          coalesce(schemata, 'checkGeneric', 'oneList(1)');
      expect(genericKeepRight.status, MutantStatus.survived,
          reason: 'schemata must not false-kill the generic '
              'keep-right either');
      expect(genericKeepRight.origin, 'classic',
          reason: 'a generic invocation with inferred type '
              'arguments is classic-only');
      expect(genericKeepRight.reused, isFalse);
      // The discarded-operand form routes the same way:
      // keep-right for `++_counter ?? _counter` keeps an
      // identifier whose static type is the whole
      // expression's, so the type whitelist passes it — but
      // the discarded `++_counter` changes the very state the
      // kept identifier reads. The classic mutant never
      // increments: after the test's reset it reads 0, not 1,
      // and is Killed. A weak probe evaluates the original
      // first — the increment runs — and then reads the kept
      // identifier in that polluted state, calls the values
      // equal, and would decide the mutant Survived without a
      // run; the purity predicate admits prefix expressions,
      // so only the routing scan for ++/-- catches this. (The
      // reviewer's assignment-shaped variant,
      // `(probe(xs = <int>[1]) ?? xs)`, is pinned at
      // generation level in null_aware_mutators_test.dart.)
      expect(coalesce(classic, 'checkIncrement', '_counter').status,
          MutantStatus.killed);
      final incrementKeepRight =
          coalesce(schemata, 'checkIncrement', '_counter');
      expect(incrementKeepRight.status, MutantStatus.killed,
          reason: 'schemata must agree with classic on the '
              'increment keep-right');
      expect(incrementKeepRight.origin, 'classic',
          reason: 'a swap discarding a state-changing operand '
              'is classic-only');
      expect(incrementKeepRight.reused, isFalse);
      final classicById = {
        for (final r in classic.results) r.mutant.id: r.status
      };
      for (final r in schemata.results) {
        expect(r.status, classicById[r.mutant.id],
            reason: 'schemata disagrees on ${r.mutant.id}');
      }

      // Weak mode: the probe compares the original `a ?? b`
      // (an int 1 for pick(1, 1.0)) with the keep-right mutant
      // (a double 1.0). Plain == calls them equal; the runtime
      // types differ, so the site is infected and the classic
      // run kills the mutant. Without the runtime-type check
      // this was decided Survived by the probe.
      final weak =
          await runMutationTesting(dir.path, weak: true, force: true);
      final keepRight = coalesce(weak, 'pick', 'b');
      expect(keepRight.status, MutantStatus.killed);
      expect(keepRight.origin, 'classic',
          reason: 'infected by runtime type: judged by a real run, '
              'not decided by the probe');
      // The increment keep-right is never probed at all: its
      // discarded operand increments the state its kept
      // operand reads, so the probe's comparison would run in
      // state the classic mutant never creates. Classic
      // judges it — Killed, as above — where an unrouted
      // probe would have decided it Survived from the
      // incremented counter.
      final incrementWeak =
          coalesce(weak, 'checkIncrement', '_counter');
      expect(incrementWeak.status, MutantStatus.killed);
      expect(incrementWeak.origin, 'classic',
          reason: 'a swap discarding a state-changing operand '
              'is classic-only in weak mode too');
    });
  });

  group('weak probing and signed zero (end-to-end)', () {
    late Directory dir;

    setUpAll(() async {
      dir = await Directory.systemTemp
          .createTemp('dart_mutator_signed_zero_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      Future<void> write(String rel, String content) async {
        final file = File(p.join(dir.path, rel));
        await file.parent.create(recursive: true);
        await file.writeAsString(content);
      }

      await write('pubspec.yaml', '''
name: signed_zero
version: 0.1.0
publish_to: none
environment:
  sdk: ^3.11.0
dev_dependencies:
  test: ^1.25.8
''');
      await write('lib/pick.dart', '''
double pickSign(double? a, double b) => a ?? b;
''');
      await write('test/pick_test.dart', '''
import 'package:signed_zero/pick.dart';
import 'package:test/test.dart';

void main() {
  test('pickSign keeps the sign of a zero left operand', () {
    expect(pickSign(-0.0, 0.0).isNegative, isTrue);
    expect(pickSign(null, 0.0).isNegative, isFalse);
  });
}
''');
      final pubGet = await Process.run(
          Platform.resolvedExecutable, ['pub', 'get', '--offline'],
          workingDirectory: dir.path);
      expect(pubGet.exitCode, 0, reason: '${pubGet.stderr}');
    });

    test('weak mode does not decide the -0.0 keep-right mutant '
        'Survived: -0.0 and 0.0 differ observably',
        timeout: const Timeout(Duration(minutes: 10)), () async {
      MutantResult keepRight(RunSummary run) =>
          run.results.singleWhere((r) =>
              r.mutant.mutatorName == 'NullCoalesce' &&
              r.mutant.functionName == 'pickSign' &&
              r.mutant.replacement == 'b');

      // Classic ground truth: keeping only b turns
      // pickSign(-0.0, 0.0) from -0.0 into 0.0, and the test's
      // isNegative assertion kills it.
      final classic = await runMutationTesting(dir.path);
      expect(keepRight(classic).status, MutantStatus.killed);

      // The probe compares the original -0.0 with the mutated
      // 0.0: == calls them equal and the runtime types match, so
      // only the sign check records the infection. Without it
      // weak mode decided this mutant Survived without a run.
      final weak =
          await runMutationTesting(dir.path, weak: true, force: true);
      final result = keepRight(weak);
      expect(result.status, MutantStatus.killed);
      expect(result.origin, 'classic',
          reason: 'infected by the sign of zero: judged by a real '
              'run, not decided by the probe');
    });
  });
}
