import 'dart:convert';
import 'dart:io';

import 'mutant.dart';

class CacheEntry {
  CacheEntry(this.status, this.functionHash, this.testsHash);
  final MutantStatus status;
  final String functionHash;
  final String testsHash;

  Map<String, Object?> toJson() => {
        'status': status.reportName,
        'functionHash': functionHash,
        'testsHash': testsHash,
      };
  static CacheEntry fromJson(Map<String, dynamic> json) => CacheEntry(
        MutantStatusName.fromReportName(json['status'] as String),
        json['functionHash'] as String,
        json['testsHash'] as String,
      );
}

/// JSON cache at `<target>/.dart_mutator/cache.json`, keyed by mutant id.
///
/// An entry is reusable only when both the cached function hash and the
/// cached hash of all test files match the current ones (see runner).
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

  CacheEntry? reusableFor(Mutant mutant, String testsHash,
      {required bool force}) {
    if (force) return null;
    final entry = entries[mutant.id];
    if (entry == null) return null;
    if (entry.functionHash != mutant.functionHash) return null;
    if (entry.testsHash != testsHash) return null;
    return entry;
  }

  void store(Mutant mutant, MutantStatus status, String testsHash) {
    entries[mutant.id] = CacheEntry(status, mutant.functionHash, testsHash);
  }

  Future<void> save() async {
    await file.parent.create(recursive: true);
    final data = {
      'version': 1,
      'entries': {
        for (final e in entries.entries) e.key: e.value.toJson(),
      },
    };
    await file.writeAsString(const JsonEncoder.withIndent('  ').convert(data));
  }
}

/// Hash of every file under `<target>/test/`, sorted by relative path:
/// sha256 over `path + '\n' + sha256(content) + '\n'` for each file.
Future<String> hashTestFiles(String targetDir) async {
  final testDir = Directory('$targetDir/test');
  final buffer = StringBuffer();
  if (await testDir.exists()) {
    final files = await testDir
        .list(recursive: true)
        .where((e) => e is File)
        .cast<File>()
        .toList();
    files.sort((a, b) => a.path.compareTo(b.path));
    for (final f in files) {
      final rel = f.path.substring(targetDir.length).replaceAll('\\', '/');
      buffer.write('$rel\n${sha256Hex(await f.readAsString())}\n');
    }
  }
  return sha256Hex(buffer.toString());
}
