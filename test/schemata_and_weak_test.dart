import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:dart_mutator/dart_mutator.dart';
import 'package:test/test.dart';

/// Fabricates a mutant with caller-chosen span/replacement for
/// instrumentation tests (same-span grouping, nesting).
Mutant fakeMutant({
  required int nodeOffset,
  required int nodeEnd,
  required String originalExpr,
  required String mutatedExpr,
  String mutatorName = 'ArithmeticOperator',
  bool inConstContext = false,
  bool probeEligible = false,
  bool typeChangingOperand = false,
}) {
  return Mutant(
    id: 'fake@$nodeOffset-$nodeEnd|$mutatorName|$originalExpr->$mutatedExpr',
    file: 'lib/fake.dart',
    line: 1,
    column: 1,
    mutatorName: mutatorName,
    original: originalExpr,
    replacement: mutatedExpr,
    offset: nodeOffset,
    length: nodeEnd - nodeOffset,
    endOffset: nodeEnd,
    scopePath: 'lib/fake.dart::f',
    astPath: 'FunctionDeclaration',
    functionHash: 'hash',
    functionName: 'f',
    functionSource: 'int f() => 0;',
    nodeOffset: nodeOffset,
    mutatedExpression: mutatedExpr,
    inConstContext: inConstContext,
    probeEligible: probeEligible,
    typeChangingOperand: typeChangingOperand,
  );
}

void main() {
  group('mutant metadata for schemata/weak', () {
    test('mutatedExpression and nodeOffset describe the whole node', () {
      final mutants = generateMutants(
          'lib/f.dart', 'int f(int a, int b) => a + b;\n');
      final m = mutants.single;
      expect(m.mutatorName, 'ArithmeticOperator');
      expect(m.mutatedExpression, 'a - b');
      expect(m.originalExpression('int f(int a, int b) => a + b;'), 'a + b');
      expect(m.inConstContext, isFalse);
      expect(m.probeEligible, isTrue);
    });

    test('const contexts are flagged: default parameter value', () {
      final mutants =
          generateMutants('lib/f.dart', 'int f({int x = 1 + 2}) => x;\n');
      expect(mutants, hasLength(1));
      expect(mutants.single.inConstContext, isTrue);
      expect(schemataEligible(mutants.single), isFalse);
      expect(weakEligible(mutants.single), isFalse);
    });

    test('const contexts are flagged: annotation argument', () {
      final mutants = generateMutants(
          'lib/f.dart', '@Foo(1 + 2)\nint f() => 0;\nclass Foo { const Foo(int x); }\n');
      final m = mutants.where((m) => m.original == '+');
      expect(m, hasLength(1));
      expect(m.single.inConstContext, isTrue);
    });

    test('const contexts are flagged: const variable inside a function', () {
      final mutants = generateMutants(
          'lib/f.dart', 'int f() { const x = 1 + 2; return x; }\n');
      expect(mutants, hasLength(1));
      expect(mutants.single.inConstContext, isTrue);
    });

    test('a normal site is schemata-eligible', () {
      final mutants =
          generateMutants('lib/f.dart', 'bool f(int a, int b) => a >= b;\n');
      expect(schemataEligible(mutants.single), isTrue);
    });

    test('a type-changing operand replacement is eligible for '
        'neither schemata nor weak', () {
      final m = fakeMutant(
          nodeOffset: 0,
          nodeEnd: 5,
          originalExpr: 'a ?? b',
          mutatedExpr: 'b',
          mutatorName: 'NullCoalesce',
          probeEligible: true,
          typeChangingOperand: true);
      expect(schemataEligible(m), isFalse,
          reason: 'the schemata conditional is typed by the '
              'combined branches, so member dispatch on its result '
              'can differ from the classic mutant');
      expect(weakEligible(m), isFalse,
          reason: 'the probe observes values through the original '
              'expression\'s static type');
    });
  });

  group('probe eligibility', () {
    bool eligibleOf(String source) {
      // Ignore BooleanLiteral mutants (e.g. from a `== true` operand):
      // the site under test is the binary-expression mutant.
      final mutants = generateMutants('lib/f.dart', source)
          .where((m) => m.mutatorName != 'BooleanLiteral')
          .toList();
      expect(mutants, hasLength(1), reason: source);
      return mutants.single.probeEligible;
    }

    test('identifiers and literals are eligible', () {
      expect(eligibleOf('bool f(int a, int b) => a > b;\n'), isTrue);
      expect(eligibleOf('bool f(int a) => a > 3;\n'), isTrue);
    });

    test('property access operands are eligible', () {
      expect(
          eligibleOf('bool f(List<int> xs, int n) => xs.length >= n;\n'),
          isTrue);
      expect(eligibleOf('bool f(String s) => s.isEmpty == true;\n'), isTrue);
    });

    test('a method invocation operand disqualifies the site', () {
      expect(
          eligibleOf('int g() => 1;\nbool f(int a) => a > g();\n'), isFalse);
      expect(
          eligibleOf('bool f(List<int> xs) => xs.first > 0;\n'), isTrue,
          reason: 'first is a property access, not an invocation');
      expect(
          eligibleOf('bool f(String s) => s.contains("x") == true;\n'),
          isFalse);
    });

    test('non-binary mutants are never probe-eligible', () {
      final mutants =
          generateMutants('lib/f.dart', 'bool f() => true;\n');
      expect(mutants.single.probeEligible, isFalse);
    });
  });

  group('schemata instrumentation', () {
    test('conditional shape and appended active variable', () {
      const source = 'int f(int a, int b) => a + b;\n';
      final m = generateMutants('lib/f.dart', source).single;
      final out = instrumentWithSchemata(source, [m], {m.id: 0});
      expect(out, contains(r'($dartMutatorActive == 0 ? a - b : a + b)'));
      expect(out.trimRight().endsWith(r'var $dartMutatorActive = -1;'),
          isTrue);
    });

    test('a mutant nested inside another is built into its original branch',
        () {
      const source = 'int f(int a, int b, int c) => a + b * c;\n';
      final mutants = generateMutants('lib/f.dart', source);
      expect(mutants, hasLength(2));
      final outer = mutants.firstWhere((m) => m.original == '+');
      final inner = mutants.firstWhere((m) => m.original == '*');
      final out = instrumentWithSchemata(
          source, mutants, {outer.id: 0, inner.id: 1});
      expect(
        out,
        contains(r'($dartMutatorActive == 0 ? a - b * c : '
            r'a + ($dartMutatorActive == 1 ? b / c : b * c))'),
      );
    });

    test('two mutants on the same node chain their conditionals', () {
      const source = 'int f(int a, int b) => a + b;\n';
      final start = source.indexOf('a + b');
      final m1 = fakeMutant(
          nodeOffset: start,
          nodeEnd: start + 5,
          originalExpr: 'a + b',
          mutatedExpr: 'a - b');
      final m2 = fakeMutant(
          nodeOffset: start,
          nodeEnd: start + 5,
          originalExpr: 'a + b',
          mutatedExpr: 'a * b');
      final out = instrumentWithSchemata(source, [m1, m2], {m1.id: 0, m2.id: 1});
      expect(
        out,
        contains(r'($dartMutatorActive == 0 ? a - b : '
            r'($dartMutatorActive == 1 ? a * b : a + b))'),
      );
    });

    test('disjoint sites are rewritten independently', () {
      const source = 'int f(int a, int b) => a + b;\nint g(int a, int b) => a * b;\n';
      final mutants = generateMutants('lib/f.dart', source);
      final out = instrumentWithSchemata(
          source, mutants, {for (final (i, m) in mutants.indexed) m.id: i});
      expect(out, contains('a - b'));
      expect(out, contains('a / b'));
      expect(out, contains(r'var $dartMutatorActive = -1;'));
    });
  });

  group('weak probes', () {
    test('probe instrumentation wraps the site and injects support code',
        () {
      const source = "import 'dart:math';\nbool f(int a, int b) => a >= b;\n";
      final m = generateMutants('lib/f.dart', source).single;
      final unit = parseString(content: source, path: 'lib/f.dart').unit;
      final out = instrumentWithProbes(source, [m], {m.id: 0},
          probeSupportOffset(source, unit.directives.last.end));
      expect(out, contains(r'$dartMutatorProbe(0, a >= b, a > b)'));
      expect(out, contains("import 'dart:io' as \$dartMutatorIo;"));
      // The support code goes after the existing directives.
      expect(out.indexOf("import 'dart:io'"),
          greaterThan(out.indexOf("import 'dart:math'")));
    });

    test('the probe counts a runtime-type difference as infection',
        () {
      // `1 == 1.0` is true for int/double, but the values are
      // observably different (a test may assert `is int`): plain
      // == would record no infection and weak mode would call a
      // killable mutant Survived.
      expect(probeSupportCode, contains('if (a != b) return true;'));
      expect(probeSupportCode,
          contains('a.runtimeType != b.runtimeType'));
    });

    test('the probe counts a signed-zero difference as infection',
        () {
      // `-0.0 == 0.0` and both are doubles, yet a test can tell
      // them apart (isNegative, 1 / x, toString): without the
      // sign check the probe records reach without infection and
      // weak mode calls a killable mutant Survived.
      expect(probeSupportCode,
          contains('a.isNegative != b.isNegative'));
    });

    test('parseProbeOutput splits reached and infected', () {
      final (reached, infected) = parseProbeOutput('R1\nI2\nR2\n\nzz\nI10\n');
      expect(reached, {1, 2, 10});
      expect(infected, {2, 10});
    });

    test('weakVerdict decision table', () {
      expect(weakVerdict(reached: false, infected: false),
          WeakVerdict.notReached);
      expect(weakVerdict(reached: true, infected: false),
          WeakVerdict.notInfected);
      expect(weakVerdict(reached: true, infected: true),
          WeakVerdict.infected);
      expect(weakVerdict(reached: false, infected: true),
          WeakVerdict.notReached,
          reason: 'infected implies reached in parseProbeOutput, but the '
              'pure function still prefers notReached');
    });
  });

  group('driver generation', () {
    test('schemata driver sets the active index and calls test main', () {
      final src = driverSource(
        libImport: 'package:example/pricing.dart',
        testImport: '../../test/pricing_test.dart',
      );
      expect(src,
          contains("import 'package:example/pricing.dart' as \$dartMutatorLib;"));
      expect(src, contains(r'$dartMutatorLib.$dartMutatorActive = active;'));
      expect(src, contains(r'$dartMutatorTest.main();'));
      expect(src, contains('int.tryParse(arg)'));
    });

    test('weak driver has no lib import or assignment', () {
      final src = driverSource(testImport: '../../test/pricing_test.dart');
      expect(src, isNot(contains('dartMutatorLib')));
      expect(src, contains(r'$dartMutatorTest.main();'));
    });
  });
}
