import 'dart:io';

import 'package:dart_mutator/dart_mutator.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('flutter detection and test command', () {
    test('detects the sdk dependency form', () {
      const pubspec = '''
name: some_app
dependencies:
  flutter:
    sdk: flutter
  http: ^1.0.0
''';
      expect(pubspecDeclaresFlutterSdk(pubspec), isTrue);
    });

    test('hosted flutter package or no flutter at all does not count', () {
      expect(
          pubspecDeclaresFlutterSdk(
              'name: x\ndependencies:\n  flutter: ^1.0.0\n'),
          isFalse);
      expect(
          pubspecDeclaresFlutterSdk(
              'name: x\ndependencies:\n  http: ^1.0.0\n'),
          isFalse);
      // flutter_test under dev_dependencies uses sdk too, but only
      // counts when written in the same `flutter:` form.
      expect(
          pubspecDeclaresFlutterSdk(
              'name: x\ndev_dependencies:\n  flutter_test:\n    sdk: flutter\n'),
          isFalse);
    });

    test('command construction', () {
      final (exe, args) =
          testCommand(flutter: true, testFiles: ['test/a_test.dart']);
      expect(exe, 'flutter');
      expect(args, ['test', 'test/a_test.dart']);
      final (exe2, args2) =
          testCommand(flutter: false, testFiles: const []);
      expect(exe2, Platform.resolvedExecutable);
      expect(args2, ['test']);
    });
  });

  group('new error signatures (pre-check diff)', () {
    test('multiset difference keeps duplicates honest', () {
      expect(newErrorSignatures(['a', 'b'], ['a', 'b']), isEmpty);
      expect(newErrorSignatures(['a'], ['a', 'a']), ['a']);
      expect(newErrorSignatures([], ['x', 'y']), ['x', 'y']);
      expect(newErrorSignatures(['a', 'a'], ['a']), isEmpty);
    });
  });

  group('select-tests ranking', () {
    test('kills first, then covers, then change proximity', () {
      final ranked = rankTestFiles(
        stats: {
          'test/a_test.dart': (kills: 3, covers: 4),
          'test/b_test.dart': (kills: 1, covers: 9),
          'test/c_test.dart': (kills: 0, covers: 5),
        },
        graphSelected: ['test/c_test.dart', 'test/e_test.dart'],
        changedRelated: ['test/f_test.dart', 'test/a_test.dart'],
      );
      expect(ranked.map((r) => r.file), [
        'test/a_test.dart', // group 1, most kills
        'test/b_test.dart', // group 1
        'test/c_test.dart', // group 2, covers 5
        'test/e_test.dart', // group 2, graph only
        'test/f_test.dart', // group 3 (a already ranked)
      ]);
      expect(ranked.map((r) => r.group), [1, 1, 2, 2, 3]);
      expect(ranked.first.reasons.single, contains('killed 3'));
    });
  });

  group('kill matrix summary', () {
    test('detects nothing, subsumption and duplicates', () {
      final summary = computeMatrixSummary(
        {
          'test/t1.dart': {'m1', 'm2'},
          'test/t2.dart': {'m1'},
          'test/t3.dart': <String>{},
          'test/t4.dart': {'m1', 'm2'},
        },
        {'test/t1.dart', 'test/t2.dart', 'test/t3.dart', 'test/t4.dart'},
      );
      expect(summary.detectsNothing, ['test/t3.dart']);
      // t2 {m1} is a strict subset of t1 and t4 (equal size): the
      // subsuming file is t1 (largest, name tie-break).
      expect(summary.subsumed, [('test/t2.dart', 'test/t1.dart')]);
      expect(summary.duplicates, [
        ['test/t1.dart', 'test/t4.dart']
      ]);
    });

    test('empty kill sets are not subsumed or duplicates', () {
      final summary = computeMatrixSummary(
        {'test/a.dart': <String>{}, 'test/b.dart': <String>{}},
        {'test/a.dart', 'test/b.dart'},
      );
      expect(summary.detectsNothing,
          ['test/a.dart', 'test/b.dart']);
      expect(summary.subsumed, isEmpty);
      expect(summary.duplicates, isEmpty);
    });
  });

  group('cache completeness (kill-matrix interaction)', () {
    final mutant = generateMutants(
        'lib/a.dart', 'bool f(bool a, bool b) => a && b;\n').single;

    test('matrix runs do not reuse incomplete killed entries', () {
      final cache = ResultCache(File('unused.json'));
      cache.store(mutant, MutantStatus.killed, 'h',
          killedBy: ['test/a_test.dart']);
      expect(cache.reusableFor(mutant, 'h', force: false), isNotNull,
          reason: 'normal runs may reuse any entry');
      expect(
          cache.reusableFor(mutant, 'h',
              force: false, requireComplete: true),
          isNull,
          reason: 'a matrix run must re-execute to learn the full set');
      cache.store(mutant, MutantStatus.killed, 'h',
          killedBy: ['test/a_test.dart'], complete: true);
      expect(
          cache.reusableFor(mutant, 'h',
              force: false, requireComplete: true),
          isNotNull);
    });

    test('survived entries are complete by construction', () {
      final cache = ResultCache(File('unused.json'));
      cache.store(mutant, MutantStatus.survived, 'h');
      expect(
          cache.reusableFor(mutant, 'h',
              force: false, requireComplete: true),
          isNotNull);
    });
  });

  group('typed mutators (resolved example)', () {
    late ResolvedTarget resolved;
    late List<Mutant> statsMutants;

    setUpAll(() async {
      final exampleDir = p.join(Directory.current.path, 'example');
      final target =
          await ResolvedTarget.tryCreate(exampleDir, probeFile: 'lib/stats.dart');
      expect(target, isNotNull,
          reason: 'example must be pub-get\'ed for resolved tests');
      resolved = target!;
      final source =
          await File(p.join(exampleDir, 'lib', 'stats.dart')).readAsString();
      final unit = await resolved.resolvedUnit('lib/stats.dart');
      expect(unit, isNotNull);
      statsMutants =
          generateMutantsFromResolved('lib/stats.dart', source, unit!);
    });

    tearDownAll(() => resolved.dispose());

    test('typed swaps fire from static receiver types', () {
      final typed = statsMutants
          .where((m) => m.mutatorName == 'MethodExpression')
          .map((m) => '${m.functionName}:${m.original}->${m.replacement}')
          .toSet();
      expect(
          typed,
          containsAll([
            'roundedTotal:round->floor',
            'roundedTotal:round->ceil',
            'floorTotal:floor->ceil',
            'hasItems:isNotEmpty->isEmpty',
            'firstScore:first->last',
            'anyPositive:any->every',
            'knowsKey:containsKey->containsValue',
            'mapIsEmpty:isEmpty->isNotEmpty',
            'isPast:isAfter->isBefore',
            'shiftBy:add->subtract',
            'hasPrePrefix:startsWith->endsWith',
            'shout:toUpperCase->toLowerCase',
          ]));
    });

    test('abs removal replaces the whole call with the receiver', () {
      final abs = statsMutants.singleWhere((m) =>
          m.functionName == 'magnitude' &&
          m.mutatorName == 'MethodExpression');
      expect(abs.original, 'x.abs()');
      expect(abs.replacement, 'x');
    });

    test('user-defined class and dynamic receivers are left alone', () {
      final typed = statsMutants
          .where((m) => m.mutatorName == 'MethodExpression')
          .toList();
      expect(typed.where((m) => m.functionName == 'useCounter'), isEmpty,
          reason: 'Counter.first / Counter.round() are not core members');
      expect(typed.where((m) => m.functionName == 'dynFirst'), isEmpty,
          reason: 'dynamic receivers are never mutated');
    });

    test('syntactic generation produces no typed mutants', () {
      final source = File(p.join(
              Directory.current.path, 'example', 'lib', 'stats.dart'))
          .readAsStringSync();
      final syntactic = generateMutants('lib/stats.dart', source);
      expect(
          syntactic.where((m) => m.mutatorName == 'MethodExpression'),
          isEmpty);
      expect(syntactic, isNotEmpty,
          reason: 'syntactic mutators still fire');
    });

    test('syntactic mutant ids are unchanged under resolved generation',
        () async {
      final exampleDir = p.join(Directory.current.path, 'example');
      final source = await File(p.join(exampleDir, 'lib', 'pricing.dart'))
          .readAsString();
      final unit = await resolved.resolvedUnit('lib/pricing.dart');
      expect(unit, isNotNull);
      final fromResolved =
          generateMutantsFromResolved('lib/pricing.dart', source, unit!)
              .map((m) => m.id)
              .toSet();
      final fromSyntactic =
          generateMutants('lib/pricing.dart', source).map((m) => m.id).toSet();
      // Every syntactic ID survives resolved generation byte-for-
      // byte; resolved generation only ADDS mutants (typed
      // MethodExpression swaps, and ReturnValue since the mutator
      // expansion — the additions must never rewrite an old ID).
      expect(fromResolved, containsAll(fromSyntactic));
      expect(
        fromResolved.difference(fromSyntactic).every((id) =>
            id.contains('|MethodExpression|') ||
            id.contains('|ReturnValue|')),
        isTrue,
        reason: 'resolved generation added an unexpected mutant kind',
      );
    });
  });

  group('pre-run compile check (example)', () {
    test(
        'int * -> / is flagged without a test run, round -> floor is not',
        () async {
      final exampleDir = p.join(Directory.current.path, 'example');
      final resolved = await ResolvedTarget.tryCreate(exampleDir,
          probeFile: 'lib/stats.dart');
      expect(resolved, isNotNull);
      final checker = PreChecker(resolved!);
      final source =
          await File(p.join(exampleDir, 'lib', 'stats.dart')).readAsString();
      final unit = await resolved.resolvedUnit('lib/stats.dart');
      final mutants =
          generateMutantsFromResolved('lib/stats.dart', source, unit!);
      try {
        final typeError = mutants.singleWhere((m) =>
            m.functionName == 'productAsInt' && m.original == '*');
        final error = await checker.check(typeError, source);
        expect(error, isNotNull,
            reason: 'double result returned as int must not compile');
        // Analyzer 13 renamed the error model: the signature now uses
        // DiagnosticCode.lowerCaseUniqueName (the batch 2 record in
        // doc/mutators.md shows the old upper-case form).
        expect(error, contains('return_of_invalid_type_from_function'));

        final compilable = mutants.singleWhere((m) =>
            m.functionName == 'roundedTotal' &&
            m.mutatorName == 'MethodExpression' &&
            m.replacement == 'floor');
        expect(await checker.check(compilable, source), isNull,
            reason: 'round -> floor compiles and must be judged by tests');
      } finally {
        resolved.dispose();
        // The checker restores the file; verify byte equality.
        expect(
            await File(p.join(exampleDir, 'lib', 'stats.dart'))
                .readAsString(),
            source);
      }
    });
  });
}
