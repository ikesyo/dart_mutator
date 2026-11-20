import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:dart_mutator/dart_mutator.dart';
import 'package:dart_mutator_example_plugin/integer_literal_plugin.dart';
import 'package:test/test.dart';

void main() {
  List<MutatorProposal> proposalsFor(String source) {
    final parsed = parseString(content: source, path: 'lib/f.dart');
    return IntegerLiteralIncrementPlugin().generate(MutatorContext(
      file: 'lib/f.dart',
      source: source,
      unit: parsed.unit,
      resolved: false,
      packageName: 'f',
    ));
  }

  test('proposes n -> n+1 for integer literals in function bodies', () {
    final proposals = proposalsFor('int f() => 41 + 1;\n');
    expect(proposals, hasLength(2));
    expect(proposals.map((p) => p.replacement), ['42', '2']);
    expect(
      proposals.every((p) => p.mutatorName == 'IntegerLiteralIncrement'),
      isTrue,
    );
    // Spans cover exactly the literal text.
    expect(proposals.first.offset, 11);
    expect('int f() => 41 + 1;\n'
        .substring(proposals.first.offset, proposals.first.end), '41');
  });

  test('excludes const contexts: default values and const locals', () {
    final proposals =
        proposalsFor('int f({int n = 7}) { const a = 5; return a + n + 3; }\n');
    // 7 (default parameter value) and 5 (const local) are excluded;
    // only the literal 3 is proposed.
    expect(proposals.map((p) => p.replacement), ['4']);
  });

  test('excludes literals outside any function', () {
    final proposals = proposalsFor('const top = 9;\nint f() => 1;\n');
    expect(proposals.map((p) => p.replacement), ['2']);
  });

  test('covers methods and getters, not field initializers', () {
    final proposals = proposalsFor(
        'class C { final x = 4; int get g => 10; int m() => 20; }\n');
    expect(proposals.map((p) => p.replacement), ['11', '21']);
  });
}
