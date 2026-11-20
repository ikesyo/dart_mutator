import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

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
  /// with classic re-verification for apparent survivors), or `weak`
  /// (weak-mutation dry run). Final verdicts are reused across
  /// modes; the origin is informational. Entries written before
  /// batch 3 have no origin and read back as `classic`.
  final String origin;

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
      );
  static List<String> _stringList(Object? value) =>
      value is List ? value.whereType<String>().toList() : const [];
}

/// JSON cache at `<target>/.dart_mutator/cache.json`, keyed by mutant id.
///
/// An entry is reusable only when both the cached function hash and the
/// cached hash of the mutant's selected test files match the current
/// ones (see runner).
class ResultCache {
  ResultCache(this.file);
  final File file;
  final entries = <String, CacheEntry>{};

  static Future<ResultCache> load(String targetDir) async {
    final cache = ResultCache(File('$targetDir/.dart_mutator/cache.json'));
    if (await cache.file.exists()) {
      try {
        final decoded = jsonDecode(await cache.file.readAsString());
        if (decoded is Map<String, dynamic> && decoded['entries'] is Map) {
          (decoded['entries'] as Map).forEach((k, v) {
            if (k is String && v is Map<String, dynamic>) {
              cache.entries[k] = CacheEntry.fromJson(v);
            }
          });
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
  CacheEntry? reusableFor(Mutant mutant, String testsHash,
      {required bool force, bool requireComplete = false}) {
    if (force) return null;
    final entry = entries[mutant.id];
    if (entry == null) return null;
    if (entry.functionHash != mutant.functionHash) return null;
    if (entry.testsHash != testsHash) return null;
    if (requireComplete && !entry.hasCompleteKillSet) return null;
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
    );
  }

  Future<void> save() async {
    await file.parent.create(recursive: true);
    final data = {
      'version': 2,
      'entries': {
        for (final e in entries.entries) e.key: e.value.toJson(),
      },
    };
    await file.writeAsString(const JsonEncoder.withIndent('  ').convert(data));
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
