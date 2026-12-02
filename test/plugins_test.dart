import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:dart_mutator/dart_mutator.dart';
import 'package:dart_mutator/src/reporter_plugin.dart';
import 'package:test/test.dart';

/// Converts [proposals] for [source] the way the runner does: the
/// built-in mutants are generated first and passed as `existing`.
ProposalOutcome convert(
  String source,
  List<MutatorProposal> proposals, {
  String pluginName = 'demo',
}) {
  final parsed = parseString(content: source, path: 'lib/f.dart');
  final existing =
      generateMutantsFromUnit('lib/f.dart', source, parsed.unit, parsed.lineInfo);
  return mutantsFromProposals(
    filePath: 'lib/f.dart',
    source: source,
    unit: parsed.unit,
    lineInfo: parsed.lineInfo,
    pluginName: pluginName,
    proposals: proposals,
    existing: existing,
  );
}

void main() {
  group('proposal -> Mutant conversion', () {
    const source = 'int f(int a) => a + 1;\n';

    test('a whole-expression proposal becomes a namespaced mutant', () {
      final start = source.indexOf('a + 1');
      final outcome = convert(source, [
        MutatorProposal(
          offset: start,
          end: start + 'a + 1'.length,
          replacement: 'a + 2',
          mutatorName: 'WholeExpr',
        ),
      ]);
      expect(outcome.skipped, 0);
      final mutant = outcome.mutants.single;
      expect(mutant.mutatorName, 'demo:WholeExpr');
      expect(mutant.original, 'a + 1');
      expect(mutant.replacement, 'a + 2');
      expect(mutant.mutatedExpression, 'a + 2');
      expect(mutant.scopePath, 'lib/f.dart::f');
      expect(mutant.functionName, 'f');
      // Same identity scheme as the built-ins: scope | astPath |
      // mutator | original->replacement, no offsets. The astPath
      // and enclosing-function hash are identical to those of the
      // built-in mutant on the same node.
      final parsed = parseString(content: source, path: 'lib/f.dart');
      final builtIn = generateMutantsFromUnit(
              'lib/f.dart', source, parsed.unit, parsed.lineInfo)
          .single;
      expect(mutant.astPath, builtIn.astPath);
      expect(
        mutant.id,
        'lib/f.dart::f|${builtIn.astPath}|demo:WholeExpr|a + 1->a + 2',
      );
      expect(mutant.functionHash, builtIn.functionHash);
      // The span is exactly one expression node: schemata may use
      // it, probes may not (plugin replacements are unproven).
      expect(mutant.expressionSite, isTrue);
      expect(schemataEligible(mutant), isTrue);
      expect(mutant.probeEligible, isFalse);
      expect(weakEligible(mutant), isFalse);
    });

    test('a partial-span proposal is classic-only', () {
      final start = source.indexOf('a + 1');
      final outcome = convert(source, [
        MutatorProposal(
          offset: start,
          end: start + 3, // 'a +' — not an AST node
          replacement: 'a -',
          mutatorName: 'Partial',
        ),
      ]);
      final mutant = outcome.mutants.single;
      expect(mutant.expressionSite, isFalse);
      expect(schemataEligible(mutant), isFalse);
    });

    test('two proposals on one span with different replacements coexist',
        () {
      final start = source.indexOf('a + 1');
      MutatorProposal p(String replacement) => MutatorProposal(
            offset: start,
            end: start + 5,
            replacement: replacement,
            mutatorName: 'WholeExpr',
          );
      final outcome = convert(source, [p('a + 2'), p('a + 3')]);
      expect(outcome.mutants, hasLength(2));
      expect(outcome.mutants.map((m) => m.id).toSet(), hasLength(2));
    });
  });

  group('proposal validation', () {
    const source = 'int f(int a, int b) => a + b;\n';

    test('a proposal duplicating a built-in mutant is skipped', () {
      final op = source.indexOf('+');
      final outcome = convert(source, [
        MutatorProposal(
          offset: op,
          end: op + 1,
          replacement: '-', // the built-in ArithmeticOperator mutant
          mutatorName: 'Copycat',
        ),
      ]);
      expect(outcome.mutants, isEmpty);
      expect(outcome.duplicates, 1);
    });

    test('a proposal duplicating an accepted proposal is skipped', () {
      final start = source.indexOf('a + b');
      MutatorProposal p() => MutatorProposal(
            offset: start,
            end: start + 5,
            replacement: 'a - b',
            mutatorName: 'WholeExpr',
          );
      final outcome = convert(source, [p(), p()]);
      expect(outcome.mutants, hasLength(1));
      expect(outcome.duplicates, 1);
    });

    test('out-of-bounds proposals are skipped, never thrown', () {
      final outcome = convert(source, [
        MutatorProposal(offset: -1, end: 2, replacement: 'x', mutatorName: 'M'),
        MutatorProposal(
            offset: 0, end: 10000, replacement: 'x', mutatorName: 'M'),
        MutatorProposal(offset: 5, end: 3, replacement: 'x', mutatorName: 'M'),
      ]);
      expect(outcome.mutants, isEmpty);
      expect(outcome.outOfBounds, 3);
    });

    test('a span with no enclosing function is rejected', () {
      const topSource = 'var top = 1 + 2;\nint f() => 0;\n';
      final start = topSource.indexOf('1 + 2');
      final outcome = convert(topSource, [
        MutatorProposal(
          offset: start,
          end: start + 5,
          replacement: '1 - 2',
          mutatorName: 'TopLevel',
        ),
      ]);
      expect(outcome.mutants, isEmpty);
      expect(outcome.noEnclosingFunction, 1);
    });

    test('a span inside a method gets the class scope path', () {
      const classSource = 'class C { int m(int a) => a * 2; }\n';
      final start = classSource.indexOf('a * 2');
      final outcome = convert(classSource, [
        MutatorProposal(
          offset: start,
          end: start + 5,
          replacement: 'a * 3',
          mutatorName: 'WholeExpr',
        ),
      ]);
      expect(outcome.mutants.single.scopePath, 'lib/f.dart::C::m');
    });
  });

  group('reporter plugins', () {
    Future<(List<ReporterPluginOutcome>, List<String>)> runPlugins(
      List<String> commands, {
      String reportJson = '{"files":{}}',
      Map<String, String> environment = const {},
      Duration timeout = const Duration(seconds: 30),
    }) async {
      final logs = <String>[];
      final outcomes = await runReporterPlugins(
        commands: commands,
        reportJson: reportJson,
        environment: environment,
        log: logs.add,
        timeout: timeout,
      );
      return (outcomes, logs);
    }

    test('cat receives the report JSON on stdin; output is relayed',
        () async {
      final (outcomes, logs) = await runPlugins(['cat']);
      expect(outcomes.single.succeeded, isTrue);
      expect(logs, contains('[reporter-plugin] {"files":{}}'));
    });

    test('summary values are exposed as environment variables', () async {
      final (_, logs) = await runPlugins(
        ['echo killed=\$DART_MUTATOR_KILLED score=\$DART_MUTATOR_SCORE'],
        environment: const {
          'DART_MUTATOR_KILLED': '27',
          'DART_MUTATOR_SCORE': '90.0',
        },
      );
      expect(logs, contains('[reporter-plugin] killed=27 score=90.0'));
    });

    test('a non-zero exit warns and does not throw', () async {
      final (outcomes, logs) = await runPlugins(['exit 3']);
      expect(outcomes.single.succeeded, isFalse);
      expect(outcomes.single.exitCode, 3);
      expect(
        logs,
        contains('[reporter-plugin] WARNING: "exit 3" exited with code 3'),
      );
    });

    test('an unknown command is a failure (127 via sh), not a crash',
        () async {
      final (outcomes, _) =
          await runPlugins(['dart-mutator-no-such-command-xyz']);
      expect(outcomes.single.succeeded, isFalse);
      expect(outcomes.single.exitCode, 127);
    });

    test('a plugin that outlives the timeout is killed and warned',
        () async {
      final (outcomes, logs) = await runPlugins(
        ['sleep 5'],
        timeout: const Duration(milliseconds: 300),
      );
      expect(outcomes.single.timedOut, isTrue);
      expect(outcomes.single.succeeded, isFalse);
      expect(logs.join('\n'), contains('timed out'));
    });

    test('plugins run in order; a failure does not stop the rest',
        () async {
      final (outcomes, logs) =
          await runPlugins(['echo one', 'exit 1', 'echo two']);
      expect(outcomes.map((o) => o.succeeded), [true, false, true]);
      final oneAt = logs.indexOf('[reporter-plugin] one');
      final twoAt = logs.indexOf('[reporter-plugin] two');
      expect(oneAt, greaterThanOrEqualTo(0));
      expect(twoAt, greaterThan(oneAt));
    });
  });
}
