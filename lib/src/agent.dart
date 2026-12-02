import 'mutant.dart';
import 'runner.dart';

/// Fix-hint kinds per mutator, for the agent reporter. The `fix` field
/// is a short machine-readable kind; `fixHint` is the human sentence.
(String, String) fixHintFor(String mutatorName) => switch (mutatorName) {
      'RelationalBoundary' => ('boundary', 'add a boundary-value test case'),
      'LogicalOperator' => (
          'operands-differ',
          'add a test case where the operands differ'
        ),
      'ArithmeticOperator' => (
          'exact-value',
          'assert the exact computed value'
        ),
      'EqualityOperator' => (
          'equality-branch',
          'add a case for the equal/not-equal branch'
        ),
      'BooleanLiteral' => (
          'both-outcomes',
          'assert both true and false outcomes'
        ),
      'MethodExpression' => (
          'member-swap',
          'assert which member result is used (rounding direction, '
              'first vs last, before vs after, key vs value)'
        ),
      _ => ('strengthen-assertion', 'strengthen an assertion'),
    };

/// One JSON record (for JSONL output) per SURVIVED mutant in
/// [summary], plus one `ignored` record per accepted mutant
/// (batch 10) carrying its status and ledger reason, so an agent
/// can tell a known-accepted mutant from a new survivor.
List<Map<String, Object?>> buildAgentRecords(RunSummary summary) {
  final records = <Map<String, Object?>>[];
  for (final r in summary.results) {
    if (r.accepted) {
      records.add({
        'type': 'ignored',
        'status': r.status.reportName,
        'reason': r.acceptedReason,
        'verdict': r.verdictStatus?.reportName,
        'id': r.mutant.id,
        'file': r.mutant.file,
        'line': r.mutant.line,
        'mutator': r.mutant.mutatorName,
        'original': r.mutant.original,
        'replacement': r.mutant.replacement,
        'function': r.mutant.functionName,
        'tests': r.coveredBy,
      });
      continue;
    }
    if (r.status != MutantStatus.survived) continue;
    final (fix, fixHint) = fixHintFor(r.mutant.mutatorName);
    records.add({
      'type': 'survivor',
      'id': r.mutant.id,
      'file': r.mutant.file,
      'line': r.mutant.line,
      'mutator': r.mutant.mutatorName,
      'original': r.mutant.original,
      'replacement': r.mutant.replacement,
      'function': r.mutant.functionName,
      'functionSource': r.mutant.functionSource,
      'tests': r.coveredBy,
      'fallback': r.fallback,
      'fix': fix,
      'fixHint': fixHint,
      // Batch 4: for a case-granular survivor, the covering cases
      // are exactly the tests an agent should strengthen (empty for
      // a not-reached survivor: no case reaches the mutant at all).
      if (r.caseGranular)
        'coveredByCases': [for (final c in r.coveredByCases) c.toJson()],
    });
  }
  return records;
}

/// Final JSONL record with run totals.
Map<String, Object?> buildAgentSummaryRecord(RunSummary summary) => {
      'type': 'summary',
      'total': summary.total,
      'killed': summary.killed,
      'survived': summary.survived,
      'compileError': summary.compileError,
      'ignored': summary.ignored,
      'reused': summary.reused,
      'executed': summary.executed,
      'prechecked': summary.prechecked,
      'weakDecided': summary.weakDecided,
      'coverageDecided': summary.coverageDecided,
      'score': summary.scorePercent,
    };
