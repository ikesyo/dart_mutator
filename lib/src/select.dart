import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'cache.dart';
import 'coverage.dart';
import 'differ.dart';
import 'generator.dart';
import 'graph.dart';

/// Per-case kill/cover counts for one test file (batch 4), from a
/// `--coverage` run's recorded case data.
class CaseStat {
  CaseStat(this.name, {required this.kills, required this.covers});
  final String name;
  final int kills;
  final int covers;

  Map<String, Object?> toJson() =>
      {'name': name, 'kills': kills, 'covers': covers};
}

/// One ranked test file from `select-tests`.
class RankedTestFile {
  RankedTestFile(
    this.file, {
    required this.group,
    required this.kills,
    required this.covers,
    required this.reasons,
    this.cases = const [],
  });

  final String file;

  /// 1 = killed mutants in the changed functions, 2 = covers them,
  /// 3 = changed itself / imports a changed file.
  final int group;
  final int kills;
  final int covers;
  final List<String> reasons;

  /// Case-level detail within this file, when the last run recorded
  /// case data (`--coverage`). Files remain the primary output;
  /// this only enriches `--format json`.
  final List<CaseStat> cases;

  Map<String, Object?> toJson() => {
        'file': file,
        'group': group,
        'kills': kills,
        'covers': covers,
        'reasons': reasons,
        if (cases.isNotEmpty)
          'cases': [for (final c in cases) c.toJson()],
      };
}

/// Pure ranking: group 1 by kills (desc), group 2 by covers (desc),
/// group 3 alphabetical. [stats] maps test file -> (kills, covers)
/// counted over the in-scope mutants from the last run's data.
/// [graphSelected] are test files the import graph selects for the
/// changed lib files (group 2 even without cached data).
/// [changedRelated] are changed test files and test files importing
/// a changed file (group 3).
List<RankedTestFile> rankTestFiles({
  required Map<String, ({int kills, int covers})> stats,
  required List<String> graphSelected,
  required List<String> changedRelated,
  Map<String, List<CaseStat>> caseStats = const {},
}) {
  final ranked = <RankedTestFile>[];
  final included = <String>{};

  final group1 = stats.entries.where((e) => e.value.kills > 0).toList()
    ..sort((a, b) {
      final byKills = b.value.kills.compareTo(a.value.kills);
      if (byKills != 0) return byKills;
      final byCovers = b.value.covers.compareTo(a.value.covers);
      return byCovers != 0 ? byCovers : a.key.compareTo(b.key);
    });
  for (final e in group1) {
    ranked.add(RankedTestFile(e.key,
        group: 1,
        kills: e.value.kills,
        covers: e.value.covers,
        reasons: ['killed ${e.value.kills} mutant(s) in changed functions'],
        cases: caseStats[e.key] ?? const []));
    included.add(e.key);
  }

  final group2Files = <String>{
    for (final e in stats.entries)
      if (e.value.kills == 0 && e.value.covers > 0) e.key,
    ...graphSelected,
  }.where((f) => !included.contains(f)).toList()
    ..sort((a, b) {
      final byCovers = (stats[b]?.covers ?? 0).compareTo(stats[a]?.covers ?? 0);
      return byCovers != 0 ? byCovers : a.compareTo(b);
    });
  for (final file in group2Files) {
    final covers = stats[file]?.covers ?? 0;
    ranked
        .add(RankedTestFile(file,
            group: 2,
            kills: 0,
            covers: covers,
            cases: caseStats[file] ?? const [],
            reasons: [
              if (covers > 0)
                'covers $covers mutant(s) in changed functions'
              else
                'imports a changed file (import graph, no cached data)',
            ]));
    included.add(file);
  }

  final group3 = changedRelated.where((f) => !included.contains(f)).toList()
    ..sort();
  for (final file in group3) {
    ranked.add(RankedTestFile(file,
        group: 3,
        kills: stats[file]?.kills ?? 0,
        covers: stats[file]?.covers ?? 0,
        cases: caseStats[file] ?? const [],
        reasons: ['changed in the diff or imports a changed file']));
    included.add(file);
  }
  return ranked;
}

class SelectTestsResult {
  SelectTestsResult(this.ranked, {required this.usedRunData});
  final List<RankedTestFile> ranked;

  /// False when neither a report nor a cache with data for the
  /// changed files existed and the ranking is purely static.
  final bool usedRunData;
}

/// Implements `select-tests`: ranks the test files most likely to be
/// affected by the changes in `git diff <since>` (or, without
/// [since], by the whole lib/).
///
/// Data sources, in order: the last run's JSON report (has mutant
/// lines, killedBy/coveredBy), else the result cache (no lines, so
/// in-scope = every mutant of a changed lib file), else the static
/// import graph alone.
Future<SelectTestsResult> selectTests(
  String targetDir, {
  String? since,
  void Function(String message)? log,
}) async {
  final graph = await buildImportGraph(targetDir);
  final DiffRanges? diff =
      since == null ? null : await gitDiffSince(targetDir, since);
  final changedFiles = diff?.keys.toSet() ?? <String>{};
  final changedLibFiles = diff == null
      ? (await _allLibFiles(targetDir)).toSet()
      : changedFiles.where((f) => f.startsWith('lib/')).toSet();

  // In-scope mutants: (killedBy, coveredBy) pairs from run data,
  // plus case-level pairs when the last run recorded them.
  final inScope = <({
    List<String> killedBy,
    List<String> coveredBy,
    List<TestCaseRef> killedByCases,
    List<TestCaseRef> coveredByCases,
  })>[];
  var usedRunData = false;

  final reportFile =
      File(p.join(targetDir, 'reports', 'mutation', 'mutation.json'));
  if (await reportFile.exists()) {
    try {
      final decoded = jsonDecode(await reportFile.readAsString());
      final files = (decoded as Map<String, dynamic>)['files'];
      if (files is Map<String, dynamic>) {
        for (final entry in files.entries) {
          if (!changedLibFiles.contains(entry.key)) continue;
          final mutants = (entry.value as Map<String, dynamic>)['mutants'];
          if (mutants is! List) continue;
          for (final m in mutants) {
            if (m is! Map<String, dynamic>) continue;
            if (diff != null) {
              final line = ((m['location'] as Map?)?['start'] as Map?)?['line'];
              if (line is! int || !inDiff(diff, entry.key, line)) continue;
            }
            usedRunData = true;
            inScope.add((
              killedBy: _strings(m['killedBy']),
              coveredBy: _strings(m['coveredBy']),
              killedByCases: TestCaseRef.listFromJson(m['killedByCases']),
              coveredByCases: TestCaseRef.listFromJson(m['coveredByCases']),
            ));
          }
        }
      }
    } on FormatException {
      // Corrupt report: fall through to the cache.
    }
  }
  if (!usedRunData) {
    final cache = await ResultCache.load(targetDir, log: log);
    for (final entry in cache.entries.entries) {
      final scopePath = entry.key.split('|').first;
      final file = scopePath.split('::').first;
      if (!changedLibFiles.contains(file)) continue;
      usedRunData = true;
      inScope.add((
        killedBy: entry.value.killedBy,
        coveredBy: entry.value.coveredBy,
        killedByCases: entry.value.killedByCases,
        coveredByCases: entry.value.coveredByCases,
      ));
    }
  }
  if (!usedRunData) {
    log?.call('select-tests: no previous run data, '
        'using the static import graph only');
  }

  final stats = <String, ({int kills, int covers})>{};
  void bump(String file, {bool kill = false, bool cover = false}) {
    final cur = stats[file] ?? (kills: 0, covers: 0);
    stats[file] = (
      kills: cur.kills + (kill ? 1 : 0),
      covers: cur.covers + (cover ? 1 : 0),
    );
  }

  for (final m in inScope) {
    for (final f in m.killedBy) {
      bump(f, kill: true);
    }
    for (final f in m.coveredBy) {
      bump(f, cover: true);
    }
  }

  // Case-level aggregation (batch 4): per test file, per case name.
  final caseCounts = <String, Map<String, ({int kills, int covers})>>{};
  void bumpCase(TestCaseRef ref, {bool kill = false}) {
    final perFile = caseCounts.putIfAbsent(ref.file, () => {});
    final cur = perFile[ref.name] ?? (kills: 0, covers: 0);
    perFile[ref.name] = (
      kills: cur.kills + (kill ? 1 : 0),
      covers: cur.covers + (kill ? 0 : 1),
    );
  }

  for (final m in inScope) {
    for (final c in m.killedByCases) {
      bumpCase(c, kill: true);
    }
    for (final c in m.coveredByCases) {
      bumpCase(c);
    }
  }
  final caseStats = <String, List<CaseStat>>{
    for (final e in caseCounts.entries)
      e.key: [
        for (final c in e.value.entries)
          CaseStat(c.key, kills: c.value.kills, covers: c.value.covers),
      ]..sort((a, b) {
          final byKills = b.kills.compareTo(a.kills);
          return byKills != 0 ? byKills : a.name.compareTo(b.name);
        }),
  };

  // In fallback selections selectTestsFor returns the whole suite;
  // those files carry no signal, so only keep non-fallback selections.
  final preciseSelected = <String>{
    for (final lib in changedLibFiles)
      if (!selectTestsFor(graph, lib).fallback)
        ...selectTestsFor(graph, lib).tests,
  };

  final changedRelated = <String>{
    for (final f in changedFiles)
      if (f.startsWith('test/') && f.endsWith('_test.dart')) f,
    for (final t in graph.testFiles)
      if (graph.transitiveImports(t).any((i) => changedFiles.contains(i))) t,
  };

  final ranked = rankTestFiles(
    stats: stats,
    graphSelected: preciseSelected.toList(),
    changedRelated: changedRelated.toList(),
    caseStats: caseStats,
  );
  return SelectTestsResult(ranked, usedRunData: usedRunData);
}

Future<List<String>> _allLibFiles(String targetDir) async {
  final libDir = Directory(p.join(targetDir, 'lib'));
  if (!await libDir.exists()) return const [];
  final files = await libDir
      .list(recursive: true)
      .where((e) => e is File && e.path.endsWith('.dart'))
      .cast<File>()
      .map((f) => p.relative(f.path, from: targetDir).replaceAll('\\', '/'))
      .where((rel) => !isGeneratedFile(rel))
      .toList();
  files.sort();
  return files;
}

List<String> _strings(Object? value) =>
    value is List ? value.whereType<String>().toList() : const [];
