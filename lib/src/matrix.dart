/// Kill-matrix summary computation (pure functions over kill sets,
/// file granularity — a "test" here is a test *file*).
///
/// Input: for each test file, the set of mutant ids it killed (from a
/// `--kill-matrix` run, where every selected test file ran separately
/// per mutant, so the sets are complete).
class MatrixSummary {
  MatrixSummary({
    required this.detectsNothing,
    required this.subsumed,
    required this.duplicates,
  });

  /// Test files that cover at least one mutant but kill none.
  final List<String> detectsNothing;

  /// (test file, subsuming test file) pairs: the first file's kill set
  /// is a strict subset of the second's. The subsuming file is the one
  /// with the largest kill set (ties broken by name).
  final List<(String, String)> subsumed;

  /// Groups of test files with identical, non-empty kill sets.
  final List<List<String>> duplicates;

  bool get isEmpty =>
      detectsNothing.isEmpty && subsumed.isEmpty && duplicates.isEmpty;

  Map<String, Object?> toJson() => {
        'detectsNothing': detectsNothing,
        'subsumed': [
          for (final (file, by) in subsumed) {'test': file, 'subsumedBy': by},
        ],
        'duplicates': duplicates,
      };
}

/// Computes the [MatrixSummary] from [killsByTest] (test file ->
/// killed mutant ids) and [coveredTests] (test files that covered at
/// least one mutant). Files with an empty kill set are reported as
/// "detects nothing" and are excluded from subsumption/duplicates
/// (an empty set is a subset of everything, which would be noise).
MatrixSummary computeMatrixSummary(
  Map<String, Set<String>> killsByTest,
  Set<String> coveredTests,
) {
  final detectsNothing = coveredTests
      .where((t) => (killsByTest[t] ?? const <String>{}).isEmpty)
      .toList()
    ..sort();

  final nonEmpty = killsByTest.entries.where((e) => e.value.isNotEmpty).toList()
    ..sort((a, b) => a.key.compareTo(b.key));

  final subsumed = <(String, String)>[];
  for (final entry in nonEmpty) {
    String? bestName;
    var bestSize = -1;
    for (final other in nonEmpty) {
      if (other.key == entry.key) continue;
      final isStrictSuperset = other.value.length > entry.value.length &&
          other.value.containsAll(entry.value);
      if (!isStrictSuperset) continue;
      if (bestName == null ||
          other.value.length > bestSize ||
          (other.value.length == bestSize &&
              other.key.compareTo(bestName) < 0)) {
        bestName = other.key;
        bestSize = other.value.length;
      }
    }
    if (bestName != null) subsumed.add((entry.key, bestName));
  }

  final byKillSet = <String, List<String>>{};
  for (final entry in nonEmpty) {
    final key = (entry.value.toList()..sort()).join('\n');
    byKillSet.putIfAbsent(key, () => []).add(entry.key);
  }
  final duplicates = byKillSet.values
      .where((group) => group.length > 1)
      .map((group) => group..sort())
      .toList()
    ..sort((a, b) => a.first.compareTo(b.first));

  return MatrixSummary(
    detectsNothing: detectsNothing,
    subsumed: subsumed,
    duplicates: duplicates,
  );
}
