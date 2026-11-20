import 'dart:io';

/// One changed line range on the *new* side of a diff (1-based, inclusive).
class LineRange {
  LineRange(this.start, this.count);
  final int start;
  final int count;
  bool contains(int line) => count > 0 && line >= start && line < start + count;
}

/// Result of `git diff -U0 <ref> -- '*.dart'`: file -> changed ranges.
typedef DiffRanges = Map<String, List<LineRange>>;

DiffRanges parseUnifiedDiff(String diff) {
  final ranges = <String, List<LineRange>>{};
  String? currentFile;
  final hunk = RegExp(r'^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@');
  for (final line in diff.split('\n')) {
    if (line.startsWith('+++ b/')) {
      currentFile = line.substring('+++ b/'.length).trim();
      ranges.putIfAbsent(currentFile, () => []);
    } else if (line.startsWith('+++ ')) {
      currentFile = null; // /dev/null or non-b/ prefix: ignore
    } else {
      final m = hunk.firstMatch(line);
      if (m != null && currentFile != null) {
        final start = int.parse(m.group(1)!);
        final count = m.group(2) == null ? 1 : int.parse(m.group(2)!);
        ranges[currentFile]!.add(LineRange(start, count));
      }
    }
  }
  return ranges;
}

Future<DiffRanges> gitDiffSince(String targetDir, String ref) async {
  final result = await Process.run(
    'git',
    ['diff', '-U0', ref, '--', '*.dart'],
    workingDirectory: targetDir,
  );
  if (result.exitCode != 0) {
    throw StateError(
        'git diff $ref failed (${result.exitCode}): ${result.stderr}');
  }
  return parseUnifiedDiff(result.stdout as String);
}

bool inDiff(DiffRanges diff, String file, int line) =>
    (diff[file] ?? const []).any((r) => r.contains(line));
