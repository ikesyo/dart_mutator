import 'dart:convert';
import 'dart:io';

import 'cache.dart';

/// One entry of the accept list (batch 10, after mizchi/mutator's
/// accepted-mutants ledger): a mutant the user has reviewed and
/// accepted — typically an equivalent mutant no test can kill —
/// with the reason recorded for future readers.
class AcceptedEntry {
  AcceptedEntry({required this.id, required this.reason});

  /// Position-independent mutant id (see mutant.dart). IDs carry
  /// no line/offset, so an entry stays valid across unrelated
  /// edits to the target.
  final String id;

  /// Why the mutant is accepted (required by the `accept`
  /// subcommand; may be empty in a hand-edited ledger).
  final String reason;

  Map<String, Object?> toJson() => {'id': id, 'reason': reason};

  static AcceptedEntry fromJson(Map<String, dynamic> json) =>
      AcceptedEntry(
        id: json['id'] as String,
        reason: json['reason'] as String? ?? '',
      );
}

/// Thrown when the accept-list ledger exists but cannot be parsed.
/// The CLI maps this to exit code 2: a malformed ledger is a user
/// configuration error, and silently ignoring it could quietly
/// un-ignore mutants the user deliberately accepted.
class AcceptLedgerException implements Exception {
  AcceptLedgerException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// The accept list: `<target>/dart_mutator.accepted.json`, a JSON
/// list of [AcceptedEntry] objects that users commit to their
/// repository next to the code it describes.
///
/// The ledger is a report-time overlay: a run executes (or reuses)
/// accepted mutants exactly like any other, then reports them as
/// `Ignored` with their reason and excludes them from the score
/// and the `--threshold-break` gate. Editing the ledger therefore
/// never invalidates the verdict cache.
class AcceptLedger {
  AcceptLedger(this.file, this.entries);

  /// Ledger file name inside the target package root.
  static const fileName = 'dart_mutator.accepted.json';

  final File file;
  final List<AcceptedEntry> entries;

  bool get isEmpty => entries.isEmpty;
  bool get isNotEmpty => entries.isNotEmpty;

  /// The entry for [id], or null when the mutant is not accepted.
  AcceptedEntry? operator [](String id) {
    for (final entry in entries) {
      if (entry.id == id) return entry;
    }
    return null;
  }

  bool contains(String id) => this[id] != null;

  /// Loads the ledger for [targetDir]; a missing file is an empty
  /// ledger. A present but malformed file throws
  /// [AcceptLedgerException].
  static Future<AcceptLedger> load(String targetDir) async {
    final file = File('$targetDir/$fileName');
    if (!await file.exists()) return AcceptLedger(file, []);
    final String text;
    try {
      text = await file.readAsString();
    } on IOException catch (e) {
      throw AcceptLedgerException('cannot read ${file.path}: $e');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException catch (e) {
      throw AcceptLedgerException(
          '${file.path} is not valid JSON: ${e.message}');
    }
    if (decoded is! List) {
      throw AcceptLedgerException('${file.path} must be a JSON list '
          'of {"id": ..., "reason": ...} entries');
    }
    final entries = <AcceptedEntry>[];
    for (final item in decoded) {
      if (item is! Map<String, dynamic> || item['id'] is! String) {
        throw AcceptLedgerException('${file.path}: every entry must '
            'be an object with a string "id" (and a "reason")');
      }
      entries.add(AcceptedEntry.fromJson(item));
    }
    return AcceptLedger(file, entries);
  }

  /// Inserts a new entry for [id], or replaces the reason of the
  /// existing one — an id never appears twice.
  void upsert(String id, String reason) {
    final index = entries.indexWhere((e) => e.id == id);
    if (index >= 0) {
      entries[index] = AcceptedEntry(id: id, reason: reason);
    } else {
      entries.add(AcceptedEntry(id: id, reason: reason));
    }
  }

  /// Writes the ledger atomically (temp file + rename), entries
  /// sorted by id so the committed file diffs stably.
  Future<void> save() async {
    final sorted = [...entries]..sort((a, b) => a.id.compareTo(b.id));
    final data = [for (final e in sorted) e.toJson()];
    await atomicWriteString(
        file, const JsonEncoder.withIndent('  ').convert(data));
  }
}
