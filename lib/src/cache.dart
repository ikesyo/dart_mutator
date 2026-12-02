import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'coverage.dart';
import 'mutant.dart';

class CacheEntry {
  CacheEntry(
    this.status,
    this.functionHash,
    this.testsHash, {
    this.killedBy = const [],
    this.coveredBy = const [],
    this.complete = false,
    this.statusReason,
    this.origin = 'classic',
    this.coveredByCases = const [],
    this.killedByCases = const [],
    this.coveringSetHash,
  });
  final MutantStatus status;
  final String functionHash;

  /// Hash of the test files *selected for this mutant* (see graph.dart),
  /// not of the whole `test/` tree. Editing a test file that does not
  /// cover the mutant therefore does not invalidate its cached result.
  final String testsHash;

  /// Test files that killed the mutant (file-set granularity).
  final List<String> killedBy;

  /// Test files selected (run) for the mutant.
  final List<String> coveredBy;

  /// Whether [killedBy] is a *complete* kill set, from a
  /// `--kill-matrix` run (each selected file ran separately). Only
  /// meaningful for Killed entries: a Survived entry's empty kill set
  /// and a CompileError entry are complete by construction (see
  /// [hasCompleteKillSet]).
  final bool complete;

  /// For CompileError entries from the pre-run analyzer check: the
  /// first new error message.
  final String? statusReason;

  /// How the verdict was produced: `classic` (in-place + test run),
  /// `precheck` (analyzer compile check), `schemata` (driver run,
  /// with classic re-verification for apparent survivors), `weak`
  /// (weak-mutation dry run), or `coverage` (batch 4: no covering
  /// test case reaches the mutant). Final verdicts are reused across
  /// modes; the origin is informational. Entries written before
  /// batch 3 have no origin and read back as `classic`.
  final String origin;

  /// Case-level coverage/kill data (batch 4), present when the
  /// verdict came from a `--coverage` run. [coveredBy] / [killedBy]
  /// (files) are always kept alongside.
  final List<TestCaseRef> coveredByCases;
  final List<TestCaseRef> killedByCases;

  /// Hash of the covering unit set (cases + whole-file units) this
  /// verdict was judged against, or null for file-level verdicts.
  /// A case-granular **Survived** is reusable only when the current
  /// covering set hashes to the same value (see
  /// [ResultCache.reusableFor]); a case-granular **Killed** is valid
  /// generally (the killing case is recorded in [killedByCases]).
  final String? coveringSetHash;

  /// Whether this verdict was produced at case granularity.
  bool get caseGranular => coveringSetHash != null;

  /// Whether this entry's kill set can be trusted as complete.
  bool get hasCompleteKillSet => complete || status != MutantStatus.killed;

  Map<String, Object?> toJson() => {
        'status': status.reportName,
        'functionHash': functionHash,
        'testsHash': testsHash,
        'killedBy': killedBy,
        'coveredBy': coveredBy,
        'complete': complete,
        if (statusReason != null) 'statusReason': statusReason,
        'origin': origin,
        if (coveringSetHash != null) ...{
          'coveredByCases': [for (final c in coveredByCases) c.toJson()],
          'killedByCases': [for (final c in killedByCases) c.toJson()],
          'coveringSetHash': coveringSetHash,
        },
      };
  static CacheEntry fromJson(Map<String, dynamic> json) => CacheEntry(
        MutantStatusName.fromReportName(json['status'] as String),
        json['functionHash'] as String,
        json['testsHash'] as String,
        killedBy: _stringList(json['killedBy']),
        coveredBy: _stringList(json['coveredBy']),
        complete: json['complete'] == true,
        statusReason: json['statusReason'] as String?,
        origin: json['origin'] as String? ?? 'classic',
        coveredByCases: TestCaseRef.listFromJson(json['coveredByCases']),
        killedByCases: TestCaseRef.listFromJson(json['killedByCases']),
        coveringSetHash: json['coveringSetHash'] as String?,
      );
  static List<String> _stringList(Object? value) =>
      value is List ? value.whereType<String>().toList() : const [];
}

/// Writes [contents] to [file] atomically: the bytes go to a
/// sibling temp file first and are then renamed over [file], so a
/// process killed mid-write can never leave a torn file behind —
/// readers see either the old complete contents or the new ones.
Future<void> atomicWriteString(File file, String contents) async {
  await file.parent.create(recursive: true);
  final tmp = File('${file.path}.tmp');
  await tmp.writeAsString(contents, flush: true);
  await tmp.rename(file.path);
}

/// JSON cache at `<target>/.dart_mutator/cache.json`, keyed by mutant id.
///
/// An entry is reusable only when both the cached function hash and the
/// cached hash of the mutant's selected test files match the current
/// ones (see runner).
class ResultCache {
  ResultCache(this.file,
      {this.checkpointInterval = defaultCheckpointInterval})
      : _lastCheckpointAt = DateTime.now();

  /// Default minimum wall time between checkpoint saves (batch 10):
  /// verdicts recorded during a run are persisted incrementally, so
  /// a killed run loses at most a few seconds of verdicts instead
  /// of everything it computed.
  static const defaultCheckpointInterval = Duration(seconds: 2);

  /// The judging-semantics version: stamped into every saved cache
  /// and required on load. A cached verdict is only meaningful
  /// under the rules that produced it — which mutants each mode
  /// may judge (mode eligibility), how the weak probe compares
  /// values, how equivalence is proven — and mutant ids do not
  /// change when those rules do, so without this stamp a verdict
  /// recorded under older rules would be silently reused under
  /// newer ones. Any change to judging semantics MUST bump this
  /// constant; caches written under a different (or no) version
  /// have their verdicts discarded on load. This is deliberately
  /// separate from the cache *format* version (the 'version'
  /// field): a format-compatible cache can still hold verdicts
  /// the current rules would not have produced.
  static const judgingSemanticsVersion = 3;

  final File file;

  /// Minimum wall time between [checkpoint] saves.
  final Duration checkpointInterval;
  DateTime _lastCheckpointAt;

  /// Serialises saves: a checkpoint save and the final save never
  /// write concurrently (batch 8's single-writer discipline — the
  /// runner's sequential `record()` is the only store point, and
  /// saves queue up here behind one another).
  Future<void> _saveQueue = Future<void>.value();
  final entries = <String, CacheEntry>{};

  /// Batch 4 case-coverage data, keyed `'<libFile>|<testFile>'`.
  /// Missing in older cache files (loads as empty).
  final coverage = <String, FileCoverage>{};

  static String coverageKey(String libFile, String testFile) =>
      '$libFile|$testFile';

  static Future<ResultCache> load(String targetDir,
      {void Function(String message)? log}) async {
    final cache = ResultCache(File('$targetDir/.dart_mutator/cache.json'));
    if (await cache.file.exists()) {
      try {
        final decoded = jsonDecode(await cache.file.readAsString());
        if (decoded is Map<String, dynamic> && decoded['entries'] is Map) {
          // Verdicts recorded under different judging semantics
          // are not reusable (see [judgingSemanticsVersion]): the
          // stored entries are dropped, and the run re-executes
          // everything. Coverage reach data is not a verdict — it
          // records which cases reach which mutant in the
          // *original* program — so it survives the discard.
          if (decoded['judgingVersion'] == judgingSemanticsVersion) {
            (decoded['entries'] as Map).forEach((k, v) {
              if (k is String && v is Map<String, dynamic>) {
                cache.entries[k] = CacheEntry.fromJson(v);
              }
            });
          } else {
            log?.call('verdict cache discarded: it was written '
                'under different judging semantics (cache judging '
                'version ${decoded['judgingVersion']}, current '
                '$judgingSemanticsVersion); stored verdicts are '
                'ignored and mutants will be re-executed');
          }
          final cov = decoded['coverage'];
          if (cov is Map) {
            cov.forEach((k, v) {
              if (k is String && v is Map<String, dynamic>) {
                cache.coverage[k] = FileCoverage.fromJson(v);
              }
            });
          }
        }
      } on FormatException {
        // A corrupt cache is treated as empty; it is rewritten on save.
      }
    }
    return cache;
  }

  /// Returns the cached entry for [mutant] when it may be reused.
  ///
  /// With [requireComplete] (a `--kill-matrix` run), a Killed entry
  /// whose kill set is not complete is *not* reused: the matrix run
  /// must re-execute it to learn the full kill set. A normal run may
  /// reuse any entry — reusing a matrix entry keeps its complete
  /// killedBy, so matrix data is never silently downgraded.
  ///
  /// A case-granular Survived entry (batch 4) is keyed to its
  /// covering set: when the caller knows the mutant's *current*
  /// covering-set hash ([coveringSetHash], computed from still-valid
  /// cached coverage in a `--coverage` run), it must match the
  /// stored one. When the caller passes null (coverage off, or no
  /// valid coverage data yet), the entry is reused on the strength
  /// of functionHash + testsHash alone — the covering set is a
  /// deterministic function of exactly those hashed inputs. In a
  /// `--coverage` run whose fresh collection produces a different
  /// covering set, the mutant was already marked to-execute by the
  /// non-null comparison, and its fresh verdict overwrites.
  /// Case-granular Killed entries never need the hash: a recorded
  /// killing case is valid generally.
  CacheEntry? reusableFor(Mutant mutant, String testsHash,
      {required bool force,
      bool requireComplete = false,
      String? coveringSetHash}) {
    if (force) return null;
    final entry = entries[mutant.id];
    if (entry == null) return null;
    if (entry.functionHash != mutant.functionHash) return null;
    if (entry.testsHash != testsHash) return null;
    if (requireComplete && !entry.hasCompleteKillSet) return null;
    if (coveringSetHash != null &&
        entry.caseGranular &&
        entry.status == MutantStatus.survived &&
        entry.coveringSetHash != coveringSetHash) {
      return null;
    }
    return entry;
  }

  void store(
    Mutant mutant,
    MutantStatus status,
    String testsHash, {
    List<String> killedBy = const [],
    List<String> coveredBy = const [],
    bool complete = false,
    String? statusReason,
    String origin = 'classic',
    List<TestCaseRef> coveredByCases = const [],
    List<TestCaseRef> killedByCases = const [],
    String? coveringSetHash,
  }) {
    entries[mutant.id] = CacheEntry(
      status,
      mutant.functionHash,
      testsHash,
      killedBy: killedBy,
      coveredBy: coveredBy,
      complete: complete,
      statusReason: statusReason,
      origin: origin,
      coveredByCases: coveredByCases,
      killedByCases: killedByCases,
      coveringSetHash: coveringSetHash,
    );
  }

  /// Saves the cache atomically (temp file + rename). Saves are
  /// serialised through a queue, so a [checkpoint] save still in
  /// flight and the final save can never interleave writes.
  Future<void> save() {
    final queued = _saveQueue.then((_) => _saveNow());
    // A failed save must not poison the queue for later saves; the
    // caller of *this* save still sees the error.
    _saveQueue = queued.catchError((_) {});
    return queued;
  }

  Future<void> _saveNow() async {
    await file.parent.create(recursive: true);
    final data = {
      'version': 3,
      'judgingVersion': judgingSemanticsVersion,
      'entries': {
        for (final e in entries.entries) e.key: e.value.toJson(),
      },
      if (coverage.isNotEmpty)
        'coverage': {
          for (final e in coverage.entries) e.key: e.value.toJson(),
        },
    };
    await atomicWriteString(
        file, const JsonEncoder.withIndent('  ').convert(data));
  }

  /// Incremental verdict checkpointing (batch 10): persists the
  /// verdicts recorded so far, at most once per [checkpointInterval]
  /// of wall time. Fire-and-forget by design — the runner's
  /// sequential `record()` calls this after each store, and the
  /// final [save] at the end of the run flushes everything
  /// regardless. A failure is reported through [onError] and never
  /// interrupts the run.
  void checkpoint({void Function(String message)? onError}) {
    final now = DateTime.now();
    if (now.difference(_lastCheckpointAt) < checkpointInterval) return;
    _lastCheckpointAt = now;
    save().catchError((Object e) {
      onError?.call('checkpoint save failed: $e');
    });
  }
}

/// Hash of the given target-relative files, sorted by path:
/// sha256 over `path + '\n' + sha256(content) + '\n'` for each file.
/// Missing files contribute a `<missing>` marker.
Future<String> hashFiles(String targetDir, Iterable<String> relPaths) async {
  final sorted = relPaths.toSet().toList()..sort();
  final buffer = StringBuffer();
  for (final rel in sorted) {
    final file = File(p.join(targetDir, rel));
    final contentHash = await file.exists()
        ? sha256Hex(await file.readAsString())
        : '<missing>';
    buffer.write('$rel\n$contentHash\n');
  }
  return sha256Hex(buffer.toString());
}

/// Hash of every file under `<target>/test/`, sorted by relative path.
/// Kept for callers that need a whole-suite fingerprint; cache reuse no
/// longer uses it (it uses [hashFiles] over the selected test files).
Future<String> hashTestFiles(String targetDir) async {
  final testDir = Directory(p.join(targetDir, 'test'));
  final rels = <String>[];
  if (await testDir.exists()) {
    await for (final e in testDir.list(recursive: true)) {
      if (e is File) {
        rels.add(p.relative(e.path, from: targetDir).replaceAll('\\', '/'));
      }
    }
  }
  return hashFiles(targetDir, rels);
}
