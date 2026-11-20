// Score / threshold / baseline decision logic, kept separate from the
// runner so it can be unit-tested without executing tests.

/// Mutation score in percent: killed / (killed + survived) * 100.
/// CompileError mutants are excluded from both sides. Returns null when
/// there is nothing to score (no killed and no survived mutants).
double? mutationScorePercent({required int killed, required int survived}) {
  final denominator = killed + survived;
  if (denominator == 0) return null;
  return 100 * killed / denominator;
}

/// True when a `--threshold-break` gate is set and [scorePercent] is
/// strictly below it. A null score (nothing scored) never fails the gate.
bool thresholdGateFailed(double? scorePercent, double? thresholdBreak) {
  if (thresholdBreak == null || scorePercent == null) return false;
  return scorePercent < thresholdBreak;
}

/// Baseline decision: the unmutated test run happens once per invocation
/// whenever at least one mutant will actually be executed, unless the
/// user passed --no-baseline. When every result is reused from cache no
/// test runs at all, so no baseline is needed either.
bool shouldRunBaseline({
  required bool noBaseline,
  required int mutantsToExecute,
}) =>
    !noBaseline && mutantsToExecute > 0;
