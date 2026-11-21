/// Batch 8: a tiny bounded-concurrency pool for subprocess work.
///
/// The phases that parallelise under `--jobs` (schemata driver
/// evaluation, per-case coverage collection) are made of
/// independent subprocess runs against sources that are *not*
/// being rewritten, so N of them may be in flight at once. This
/// pool is the only concurrency primitive they use: a fixed set of
/// workers claims work items from a shared counter (safe without
/// locks — Dart is single-isolate and the claim is synchronous)
/// and writes each result to its own slot, so the returned list is
/// in task order, never completion order. Callers assemble and
/// record outcomes sequentially from that list, which is what
/// keeps reports, logs and cache writes deterministic and
/// single-writer for any `--jobs` value.
///
/// If a task throws, its worker stops, the surviving workers drain
/// the remaining items, and the first error is rethrown once every
/// worker has settled — in-flight subprocesses are never abandoned
/// mid-flight.
Future<List<T>> runPooled<T>(
  int count,
  Future<T> Function(int index) task, {
  required int limit,
}) async {
  if (limit < 1) {
    throw ArgumentError.value(limit, 'limit', 'must be >= 1');
  }
  final results = List<T?>.filled(count, null);
  var next = 0;
  Future<void> worker() async {
    while (true) {
      final index = next++;
      if (index >= count) return;
      results[index] = await task(index);
    }
  }

  final workerCount = limit < count ? limit : count;
  await Future.wait([for (var i = 0; i < workerCount; i++) worker()]);
  return [for (final r in results) r as T];
}
