import 'dart:io';

import 'package:dart_mutator/dart_mutator.dart';
import 'package:test/test.dart';

Mutant fakeMutant({
  String id = 'lib/f.dart::f|path|ArithmeticOperator|+->-',
  String functionHash = 'hash1',
  bool probeEligible = true,
  bool inConstContext = false,
}) {
  return Mutant(
    id: id,
    file: 'lib/f.dart',
    line: 1,
    column: 1,
    mutatorName: 'ArithmeticOperator',
    original: '+',
    replacement: '-',
    offset: 0,
    length: 1,
    endOffset: 5,
    scopePath: 'lib/f.dart::f',
    astPath: 'FunctionDeclaration',
    functionHash: functionHash,
    functionName: 'f',
    functionSource: 'int f() => 0;',
    nodeOffset: 0,
    mutatedExpression: 'a - b',
    inConstContext: inConstContext,
    probeEligible: probeEligible,
  );
}

FileCoverage coverageData({
  String testHash = 'th',
  Map<String, String> functionHashes = const {},
  Map<String, List<String>> reachedByCase = const {},
  List<String> cases = const [],
}) {
  return FileCoverage(
    testHash: testHash,
    fallback: false,
    cases: cases,
    functionHashes: functionHashes,
    reachedByCase: reachedByCase,
  );
}

void main() {
  group('case enumeration', () {
    test('group nesting joins names with single spaces, in order', () {
      final result = enumerateTestCases('test/x_test.dart', '''
import 'package:test/test.dart';
void main() {
  group('outer', () {
    test('one', () {});
    group('inner', () {
      test('two', () {});
    });
    test('three', () => expect(1, 1));
  });
  test('top level', () {});
}
''');
      expect(result.fallback, isFalse);
      expect(result.cases, [
        'outer one',
        'outer inner two',
        'outer three',
        'top level',
      ]);
    });

    test('testWidgets is enumerated like test', () {
      final result = enumerateTestCases('test/x_test.dart', '''
void main() {
  testWidgets('renders', (tester) async {});
}
''');
      expect(result.fallback, isFalse);
      expect(result.cases, ['renders']);
    });

    test('adjacent literal strings count as a literal name', () {
      final result = enumerateTestCases('test/x_test.dart', '''
void main() {
  test('adj' 'acent', () {});
}
''');
      expect(result.fallback, isFalse);
      expect(result.cases, ['adjacent']);
    });

    test('an interpolated case name makes the file fallback', () {
      final result = enumerateTestCases('test/x_test.dart', r'''
void main() {
  final kind = 'fast';
  test('runs $kind mode', () {});
  test('plain', () {});
}
''');
      expect(result.fallback, isTrue);
    });

    test('a variable case name makes the file fallback', () {
      final result = enumerateTestCases('test/x_test.dart', '''
void main() {
  const name = 'x';
  test(name, () {});
}
''');
      expect(result.fallback, isTrue);
    });

    test('an interpolated group name makes the file fallback', () {
      final result = enumerateTestCases('test/x_test.dart', r'''
void main() {
  group('g${1}', () {
    test('x', () {});
  });
}
''');
      expect(result.fallback, isTrue);
    });

    test('a test inside a loop makes the file fallback', () {
      final result = enumerateTestCases('test/x_test.dart', '''
void main() {
  for (var i = 0; i < 3; i++) {
    test('case', () {});
  }
}
''');
      expect(result.fallback, isTrue);
    });

    test('a test in a helper function makes the file fallback', () {
      final result = enumerateTestCases('test/x_test.dart', '''
void register() {
  test('hidden', () {});
}
void main() {
  register();
  test('visible', () {});
}
''');
      expect(result.fallback, isTrue);
    });

    test('a setUp-only file finds no cases and falls back', () {
      final result = enumerateTestCases('test/x_test.dart', '''
void main() {
  setUp(() {});
}
''');
      expect(result.fallback, isTrue);
      expect(result.cases, isEmpty);
    });

    test('no main means fallback', () {
      final result = enumerateTestCases('test/x_test.dart', '''
void notMain() {
  test('x', () {});
}
''');
      expect(result.fallback, isTrue);
    });

    test('setUp/tearDown inside main do not disturb enumeration', () {
      final result = enumerateTestCases('test/x_test.dart', '''
void main() {
  setUp(() {});
  group('g', () {
    tearDown(() {});
    test('x', () {});
  });
}
''');
      expect(result.fallback, isFalse);
      expect(result.cases, ['g x']);
    });
  });

  group('caseNamePattern', () {
    test('anchors and escapes, matching exactly one name', () {
      final name = 'group case (a+b) [v2] \$pecial';
      final re = RegExp(caseNamePattern(name));
      expect(re.hasMatch(name), isTrue);
      expect(re.hasMatch('${name}2'), isFalse);
      expect(re.hasMatch('x$name'), isFalse);
      expect(re.hasMatch('group case (a+b) [v2] special'), isFalse);
    });
  });

  group('coverage data model', () {
    test('FileCoverage JSON round-trips', () {
      final data = coverageData(
        functionHashes: {'m1': 'h1'},
        cases: ['a', 'b'],
        reachedByCase: {
          'a': ['m1'],
          'b': [],
        },
      );
      final back = FileCoverage.fromJson(data.toJson());
      expect(back.testHash, 'th');
      expect(back.fallback, isFalse);
      expect(back.cases, ['a', 'b']);
      expect(back.functionHashes, {'m1': 'h1'});
      expect(back.reachedByCase['a'], ['m1']);
      expect(back.reachedByCase['b'], isEmpty);
    });

    test('validFor requires both the test hash and the function hash',
        () {
      final data = coverageData(functionHashes: {'m1': 'h1'});
      // fakeMutant's id is not m1: use a mutant whose id is m1.
      final m = fakeMutant(id: 'm1', functionHash: 'h1');
      expect(data.validFor(m, 'th'), isTrue);
      expect(data.validFor(m, 'other'), isFalse);
      expect(data.validFor(fakeMutant(id: 'm1', functionHash: 'h2'), 'th'),
          isFalse);
      expect(data.validFor(fakeMutant(id: 'm2', functionHash: 'h1'), 'th'),
          isFalse);
    });

    test('coveringCases returns refs for the reaching cases only', () {
      final data = coverageData(reachedByCase: {
        'a': ['m1', 'm2'],
        'b': ['m2'],
        'c': [],
      });
      expect(data.coveringCases('test/x_test.dart', fakeMutant(id: 'm1')),
          [const TestCaseRef('test/x_test.dart', 'a')]);
      expect(
          data.coveringCases('test/x_test.dart', fakeMutant(id: 'm2')),
          [
            const TestCaseRef('test/x_test.dart', 'a'),
            const TestCaseRef('test/x_test.dart', 'b'),
          ]);
    });
  });

  group('covering plans', () {
    final m = fakeMutant(id: 'm1', functionHash: 'h1');

    test('missing data for any selected file means no plan', () {
      final plan = buildCoveragePlan(m, ['test/a_test.dart', 'test/b_test.dart'],
          {'test/a_test.dart': coverageData(), 'test/b_test.dart': null});
      expect(plan, isNull);
    });

    test('a fallback file contributes a whole-file unit', () {
      final fallback = FileCoverage(
        testHash: 'th',
        fallback: true,
        cases: const [],
        functionHashes: const {},
        reachedByCase: const {},
      );
      final plan = buildCoveragePlan(m, ['test/a_test.dart'], {
        'test/a_test.dart': fallback,
      });
      expect(plan, isNotNull);
      expect(plan!.units, [const CoverageUnit.wholeFile('test/a_test.dart')]);
      expect(plan.notReached, isFalse);
    });

    test('no reaching case anywhere means notReached', () {
      final plan = buildCoveragePlan(m, ['test/a_test.dart'], {
        'test/a_test.dart': coverageData(reachedByCase: {
          'a': ['other'],
          'b': [],
        }),
      });
      expect(plan, isNotNull);
      expect(plan!.notReached, isTrue);
      expect(plan.units, isEmpty);
      expect(plan.coveringSetHash, sha256Hex(''));
    });

    test('covering-set hash is order-independent and change-sensitive',
        () {
      FileCoverage data(List<String> reaching) => coverageData(
            reachedByCase: {for (final c in reaching) c: ['m1']},
          );
      final h1 = buildCoveragePlan(m, ['test/a_test.dart'], {
        'test/a_test.dart': data(['a', 'b']),
      })!.coveringSetHash;
      final h2 = buildCoveragePlan(m, ['test/a_test.dart'], {
        'test/a_test.dart': data(['b', 'a']),
      })!.coveringSetHash;
      final h3 = buildCoveragePlan(m, ['test/a_test.dart'], {
        'test/a_test.dart': data(['a']),
      })!.coveringSetHash;
      expect(h1, h2);
      expect(h1, isNot(h3));
    });

    test('coverage eligibility is the probe eligibility rule', () {
      expect(coverageEligible(fakeMutant()), isTrue);
      expect(coverageEligible(fakeMutant(probeEligible: false)), isFalse);
      expect(coverageEligible(fakeMutant(inConstContext: true)), isFalse);
    });
  });

  group('cache entries with case data', () {
    test('JSON round-trips the case fields', () {
      final entry = CacheEntry(
        MutantStatus.survived,
        'fh',
        'th',
        coveredBy: ['test/a_test.dart'],
        coveredByCases: const [TestCaseRef('test/a_test.dart', 'g x')],
        coveringSetHash: 'csh',
      );
      final back = CacheEntry.fromJson(entry.toJson());
      expect(back.caseGranular, isTrue);
      expect(back.coveringSetHash, 'csh');
      expect(back.coveredByCases,
          [const TestCaseRef('test/a_test.dart', 'g x')]);
    });

    test('pre-batch-4 JSON (no case fields) loads as file-level', () {
      final back = CacheEntry.fromJson({
        'status': 'Killed',
        'functionHash': 'fh',
        'testsHash': 'th',
        'killedBy': ['test/a_test.dart'],
        'coveredBy': ['test/a_test.dart'],
        'complete': false,
        'origin': 'classic',
      });
      expect(back.caseGranular, isFalse);
      expect(back.coveringSetHash, isNull);
      expect(back.coveredByCases, isEmpty);
    });

    test('a case-granular Survived needs its covering-set hash to match',
        () {
      final cache = ResultCache(File('unused.json'));
      final m = fakeMutant();
      cache.store(m, MutantStatus.survived, 'th',
          coveringSetHash: 'csh', coveredByCases: const []);
      expect(
          cache.reusableFor(m, 'th', force: false, coveringSetHash: 'csh'),
          isNotNull);
      expect(
          cache.reusableFor(m, 'th', force: false, coveringSetHash: 'zzz'),
          isNull);
      // Unknown current set (coverage off / no data): reused on the
      // strength of functionHash + testsHash.
      expect(cache.reusableFor(m, 'th', force: false), isNotNull);
    });

    test('a case-granular Killed is reusable regardless of the hash', () {
      final cache = ResultCache(File('unused.json'));
      final m = fakeMutant();
      cache.store(m, MutantStatus.killed, 'th',
          coveringSetHash: 'csh',
          killedByCases: const [TestCaseRef('test/a_test.dart', 'g x')]);
      expect(
          cache.reusableFor(m, 'th', force: false, coveringSetHash: 'zzz'),
          isNotNull);
    });

    test('the coverage section round-trips through save/load JSON', () {
      final data = coverageData(
        functionHashes: {'m1': 'h1'},
        cases: ['a'],
        reachedByCase: {
          'a': ['m1'],
        },
      );
      final back = FileCoverage.fromJson(data.toJson());
      expect(back.reachedByCase['a'], ['m1']);
      expect(ResultCache.coverageKey('lib/f.dart', 'test/a_test.dart'),
          'lib/f.dart|test/a_test.dart');
    });
  });

  group('probe helper typing', () {
    test('the mutated parameter is Object? so type-changing mutants '
        'cannot break the instrumented file', () {
      const source = 'int f(int a, int b) => a * b;\n';
      final m = generateMutants('lib/f.dart', source).single;
      final out = instrumentWithProbes(
          source, [m], {m.id: 0}, probeSupportOffset(source, null));
      expect(out, contains(r'T $dartMutatorProbe<T>(int site, T original, '
          r'Object? mutated)'));
      expect(out, contains(r'$dartMutatorProbe(0, a * b, a / b)'));
    });
  });

  group('case-level matrix computation', () {
    test('detects-nothing, subsumed and duplicates work over case keys',
        () {
      final kills = <String, Set<String>>{
        'test/a_test.dart::g x': {'m1', 'm2'},
        'test/a_test.dart::g y': {'m1'},
        'test/b_test.dart::h z': {'m1'},
        'test/b_test.dart::h w': <String>{},
      };
      final covered = kills.keys.toSet();
      final summary = computeMatrixSummary(kills, covered);
      expect(summary.detectsNothing, ['test/b_test.dart::h w']);
      expect(summary.subsumed, contains(('test/a_test.dart::g y',
          'test/a_test.dart::g x')));
      expect(summary.subsumed, contains(
          ('test/b_test.dart::h z', 'test/a_test.dart::g x')));
      expect(summary.duplicates, [
        ['test/a_test.dart::g y', 'test/b_test.dart::h z'],
      ]);
    });
  });
}
