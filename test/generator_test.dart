import 'package:dart_mutator/dart_mutator.dart';
import 'package:test/test.dart';

const source = '''
int calc(int a, int b) {
  var sum = a + b;
  var diff = a - b;
  var prod = a * b;
  if (a < b && a == b) {
    return sum;
  }
  if (a > b || a != b) {
    return diff;
  }
  return prod;
}

bool flag() {
  return true;
}

class Gate {
  bool check(int x) {
    return x <= 10 || x >= 20;
  }
}
''';

void main() {
  group('mutant generation', () {
    final mutants = generateMutants('lib/sample.dart', source);

    test('finds arithmetic mutators', () {
      final arith =
          mutants.where((m) => m.mutatorName == 'ArithmeticOperator').toList();
      // + -> -, - -> +, * -> /
      expect(arith.map((m) => '${m.original}->${m.replacement}'),
          containsAll(['+->-', '-->+', '*->/']));
      expect(arith, hasLength(3));
    });

    test('finds relational boundary mutators', () {
      final rel =
          mutants.where((m) => m.mutatorName == 'RelationalBoundary').toList();
      expect(rel.map((m) => '${m.original}->${m.replacement}'),
          containsAll(['<-><=', '>->>=', '<=-><', '>=->>']));
    });

    test('finds equality and logical mutators', () {
      expect(
          mutants
              .where((m) => m.mutatorName == 'EqualityOperator')
              .map((m) => '${m.original}->${m.replacement}'),
          containsAll(['==->!=', '!=->==']));
      expect(
          mutants
              .where((m) => m.mutatorName == 'LogicalOperator')
              .map((m) => '${m.original}->${m.replacement}'),
          containsAll(['&&->||', '||->&&']));
    });

    test('finds boolean literal mutator', () {
      final bools =
          mutants.where((m) => m.mutatorName == 'BooleanLiteral').toList();
      expect(bools, hasLength(1));
      expect(bools.single.original, 'true');
      expect(bools.single.replacement, 'false');
    });

    test('scope path includes class and method', () {
      final inClass = mutants.where((m) => m.functionName == 'check').toList();
      expect(inClass, isNotEmpty);
      expect(inClass.first.scopePath, 'lib/sample.dart::Gate::check');
    });

    test('skips generated files', () {
      expect(generateMutants('lib/x.g.dart', source), isEmpty);
      expect(generateMutants('lib/x.freezed.dart', source), isEmpty);
    });

    test('mutated source differs only at the operator', () {
      final plus = mutants.firstWhere(
          (m) => m.mutatorName == 'ArithmeticOperator' && m.original == '+');
      expect(plus.applyTo(source), contains('a - b'));
    });
  });

  group('position-independent identity', () {
    const body = '''
int target(int a, int b) {
  return a + b;
}

int other(int x) {
  return x * 2;
}
''';

    test(
        'id is unchanged when blank lines/comments are added above, '
        'while the line number changes', () {
      final before = generateMutants('lib/a.dart', body)
          .where((m) => m.functionName == 'target')
          .single;
      final shifted = '\n\n// a new comment\n\n$body';
      final after = generateMutants('lib/a.dart', shifted)
          .where((m) => m.functionName == 'target')
          .single;
      expect(after.line, greaterThan(before.line));
      expect(after.id, before.id);
      expect(after.functionHash, before.functionHash);
    });

    test('functionHash changes when the function body changes', () {
      final before = generateMutants('lib/a.dart', body)
          .where((m) => m.functionName == 'target')
          .single;
      // Parenthesising changes the function's source text (and therefore
      // its hash) without changing the number of mutants in it.
      final edited = body.replaceAll('return a + b;', 'return (a + b);');
      final after = generateMutants('lib/a.dart', edited)
          .where((m) => m.functionName == 'target')
          .single;
      expect(after.functionHash, isNot(before.functionHash));
    });

    test('functionHash does not change when a different function changes', () {
      final before = generateMutants('lib/a.dart', body)
          .where((m) => m.functionName == 'target')
          .single;
      final edited = body.replaceAll('return x * 2;', 'return x * 3;');
      final after = generateMutants('lib/a.dart', edited)
          .where((m) => m.functionName == 'target')
          .single;
      expect(after.functionHash, before.functionHash);
      // And the other function's hash did change.
      final otherBefore = generateMutants('lib/a.dart', body)
          .where((m) => m.functionName == 'other')
          .single;
      final otherAfter = generateMutants('lib/a.dart', edited)
          .where((m) => m.functionName == 'other')
          .single;
      expect(otherAfter.functionHash, isNot(otherBefore.functionHash));
    });
  });

  group('diff parsing', () {
    test('parses -U0 hunks into new-side ranges', () {
      const diff = '''
diff --git a/lib/a.dart b/lib/a.dart
--- a/lib/a.dart
+++ b/lib/a.dart
@@ -3,0 +4,2 @@
+line
+line
@@ -10 +10 @@
-line
+line
''';
      final ranges = parseUnifiedDiff(diff);
      expect(ranges.keys, contains('lib/a.dart'));
      expect(ranges['lib/a.dart']!.any((r) => r.contains(4)), isTrue);
      expect(ranges['lib/a.dart']!.any((r) => r.contains(5)), isTrue);
      expect(ranges['lib/a.dart']!.any((r) => r.contains(6)), isFalse);
      expect(ranges['lib/a.dart']!.any((r) => r.contains(10)), isTrue);
    });
  });

  group('compile-error heuristic', () {
    test('recognises compiler output, not plain test failures', () {
      expect(looksLikeCompileError('lib/a.dart:3:5: Error: bad'), isTrue);
      expect(
          looksLikeCompileError('Failed to load "test/x_test.dart"'), isTrue);
      expect(looksLikeCompileError('Expected: <50> Actual: <40>'), isFalse);
    });
  });
}
