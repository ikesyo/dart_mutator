import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';

import 'mutant.dart';
import 'schemata.dart' show weakEligible;

/// Batch 4: per-test-case coverage — the pure logic layer (static
/// case enumeration, the coverage data model, covering-unit plans).
/// Execution (per-case probe collection, per-case mutant runs) lives
/// in `schemata_session.dart` / `runner.dart`.
///
/// Mechanism: coverage is collected with the Batch 3 probe
/// instrumentation, running the probed lib file ONE CASE AT A TIME
/// via `dart test <file> --name '^<full case name>$'` subprocesses,
/// so each case's reached set is recorded separately. A driver-based
/// in-process filter (spike option (a)) was rejected: package:test's
/// program bootstrap — the thing the Batch 3 driver relies on —
/// offers no name filter, and driving test_core's Loader/Engine
/// directly means re-assembling what `dart test` itself builds, on
/// APIs that are not stable across test_core versions. The
/// subprocess cost (~1 test-runner startup per case) is paid once
/// per (lib function, test file) change and then cached (see
/// [FileCoverage]).

/// A reference to one test case: a test file plus the case's full
/// name (group names + case name joined with single spaces — the
/// convention package:test uses for `--name` matching).
class TestCaseRef {
  const TestCaseRef(this.file, this.name);
  final String file;
  final String name;

  /// Opaque key form, for maps and matrix labels.
  String get key => '$file::$name';

  @override
  bool operator ==(Object other) =>
      other is TestCaseRef && other.file == file && other.name == name;
  @override
  int get hashCode => Object.hash(file, name);
  @override
  String toString() => key;

  Map<String, Object?> toJson() => {'file': file, 'name': name};
  static TestCaseRef fromJson(Map<String, dynamic> json) =>
      TestCaseRef(json['file'] as String, json['name'] as String);
  static List<TestCaseRef> listFromJson(Object? value) => value is List
      ? [
          for (final e in value)
            if (e is Map<String, dynamic>) TestCaseRef.fromJson(e),
        ]
      : const [];
}

/// The anchored `--name` regular expression that selects exactly
/// [caseName] in a `dart test` run: every regex metacharacter is
/// escaped and the pattern is anchored at both ends, so a case whose
/// name is a prefix/substring of another's never over-matches.
String caseNamePattern(String caseName) {
  final escaped = caseName.replaceAllMapped(
      RegExp(r'[.*+?^${}()|[\]\\]'), (m) => '\\${m[0]}');
  return '^$escaped\$';
}

/// Result of statically enumerating the test cases of one test file.
class CaseEnumeration {
  CaseEnumeration(this.cases, {required this.fallback});

  /// Full case names in source order (only meaningful when
  /// [fallback] is false).
  final List<String> cases;

  /// True when the file's cases cannot be enumerated statically:
  /// a case/group name is not a plain string literal, a test/group
  /// call sits in a loop or conditional or outside `main`, there is
  /// no `main`, or no literal cases were found at all (e.g. a
  /// setUp-only file). Fallback files keep file-level behaviour.
  final bool fallback;
}

/// Statically enumerates the test cases declared in [source] (the
/// content of the test file [file], used only for error messages).
///
/// Walks the body of `main`: `test(...)` / `testWidgets(...)`
/// invocations whose first argument is a string literal become
/// cases; literal `group('...', () { ... })` nesting prefixes the
/// full name. Anything the walk cannot account for exactly — a
/// non-literal name anywhere in the file, a test/group call inside
/// a loop or `if`, calls in helper functions — flips the whole file
/// to fallback: a partially-known case list would silently corrupt
/// covering sets, so enumeration is all-or-nothing per file.
CaseEnumeration enumerateTestCases(String file, String source) {
  final unit = parseString(content: source, path: file, throwIfDiagnostics: false).unit;

  // Every test/group invocation in the file, wherever it sits. The
  // main-walk below must account for all of them; any left over
  // (helper functions, top-level closures) means fallback.
  var totalTestCalls = 0;
  var totalGroupCalls = 0;
  void count(AstNode node) {
    if (node is MethodInvocation) {
      if (node.methodName.name == 'test' ||
          node.methodName.name == 'testWidgets') {
        totalTestCalls++;
      } else if (node.methodName.name == 'group') {
        totalGroupCalls++;
      }
    }
    for (final child in node.childEntities.whereType<AstNode>()) {
      count(child);
    }
  }

  for (final decl in unit.declarations) {
    count(decl);
  }

  FunctionDeclaration? mainDecl;
  for (final decl in unit.declarations) {
    if (decl is FunctionDeclaration && decl.name.lexeme == 'main') {
      mainDecl = decl;
      break;
    }
  }
  if (mainDecl == null) {
    return CaseEnumeration(const [], fallback: true);
  }

  final cases = <String>[];
  var seenTests = 0;
  var seenGroups = 0;
  var bad = false;

  String? literalName(MethodInvocation node) {
    final args = node.argumentList.arguments;
    if (args.isEmpty) return null;
    final first = args.first;
    // stringValue is non-null only for literals without
    // interpolation (simple and adjacent literal strings qualify).
    return first is StringLiteral ? first.stringValue : null;
  }

  /// Visits [node] with the enclosing literal group-name [prefix].
  /// [dynamicContext] is true inside loops/conditionals, where a
  /// call's registration is not statically guaranteed.
  void walk(AstNode node, List<String> prefix, bool dynamicContext) {
    if (node is MethodInvocation &&
        (node.methodName.name == 'group' ||
            node.methodName.name == 'test' ||
            node.methodName.name == 'testWidgets')) {
      final isGroup = node.methodName.name == 'group';
      if (isGroup) {
        seenGroups++;
      } else {
        seenTests++;
      }
      if (dynamicContext) bad = true;
      final name = literalName(node);
      if (name == null) {
        bad = true;
        return; // cannot know this subtree's names; do not descend
      }
      if (!isGroup) {
        cases.add([...prefix, name].join(' '));
        return; // a test's closure contains no further cases
      }
      // group: descend only into its body closure, with the prefix.
      for (final arg in node.argumentList.arguments) {
        if (arg is FunctionExpression) {
          walk(arg.body, [...prefix, name], dynamicContext);
        }
      }
      return;
    }
    final childDynamic = dynamicContext ||
        node is ForStatement ||
        node is WhileStatement ||
        node is DoStatement ||
        node is IfStatement;
    for (final child in node.childEntities.whereType<AstNode>()) {
      walk(child, prefix, childDynamic);
    }
  }

  walk(mainDecl.functionExpression.body, const [], false);

  if (bad || seenTests != totalTestCalls || seenGroups != totalGroupCalls) {
    return CaseEnumeration(const [], fallback: true);
  }
  if (cases.isEmpty) return CaseEnumeration(const [], fallback: true);
  return CaseEnumeration(cases, fallback: false);
}

/// Whether [mutant] can have case-level coverage: exactly the
/// weak-eligible mutants (side-effect-free binary-expression sites
/// outside const contexts, and no type-changing operand swap),
/// because case reach is collected with the weak-mutation probes.
/// All other mutants keep file-level coveredBy/killedBy. (The
/// runner additionally keeps equivalence-proven mutants out of
/// the probe set: they are never judged, so collecting reach for
/// them would only evaluate their replacements and pollute the
/// coverage cache with their ids.)
bool coverageEligible(Mutant mutant) => weakEligible(mutant);

/// Cached per-(lib file, test file) coverage: which cases reach
/// which mutants of the lib file.
///
/// Validity is per mutant: the entry applies to a mutant when
/// [testHash] still matches the test file's current contents AND
/// [functionHashes] records the mutant's current enclosing-function
/// hash. Editing one test case invalidates the whole entry (the
/// hash is over the file), but only for this (lib, test) pair —
/// other pairs keep their data. Editing a lib function invalidates
/// only that function's mutants.
class FileCoverage {
  FileCoverage({
    required this.testHash,
    required this.fallback,
    required this.cases,
    required this.functionHashes,
    required this.reachedByCase,
  });

  /// Hash of the test file's contents when this data was collected.
  final String testHash;

  /// True when static enumeration failed for the test file: it
  /// contributes whole-file units only, and [cases]/[reachedByCase]
  /// are empty.
  final bool fallback;

  /// All enumerated case names of the test file.
  final List<String> cases;

  /// Mutant id -> enclosing-function hash at collection time, for
  /// every probed mutant of the lib file.
  final Map<String, String> functionHashes;

  /// Case name -> ids of the mutants that case reached. Cases that
  /// reached nothing map to an empty list (they are recorded too:
  /// they cover no mutant of this lib file).
  final Map<String, List<String>> reachedByCase;

  bool validFor(Mutant mutant, String currentTestHash) =>
      testHash == currentTestHash &&
      functionHashes[mutant.id] == mutant.functionHash;

  /// The cases of this file that reach [mutant] (empty when the data
  /// is stale for it — callers check [validFor] first).
  List<TestCaseRef> coveringCases(String testFile, Mutant mutant) => [
        for (final entry in reachedByCase.entries)
          if (entry.value.contains(mutant.id))
            TestCaseRef(testFile, entry.key),
      ];

  Map<String, Object?> toJson() => {
        'testHash': testHash,
        'fallback': fallback,
        'cases': cases,
        'functionHashes': functionHashes,
        'reachedByCase': reachedByCase,
      };
  static FileCoverage fromJson(Map<String, dynamic> json) => FileCoverage(
        testHash: json['testHash'] as String? ?? '',
        fallback: json['fallback'] == true,
        cases: _strings(json['cases']),
        functionHashes: _stringMap(json['functionHashes']),
        reachedByCase: {
          for (final e in _map(json['reachedByCase']).entries)
            e.key: _strings(e.value),
        },
      );
  static List<String> _strings(Object? v) =>
      v is List ? v.whereType<String>().toList() : const [];
  static Map<String, dynamic> _map(Object? v) =>
      v is Map<String, dynamic> ? v : const {};
  static Map<String, String> _stringMap(Object? v) => {
        for (final e in _map(v).entries)
          if (e.value is String) e.key: e.value as String,
      };
}

/// One unit of work for judging a case-granular mutant: either a
/// single test case (run with `--name`) or a whole test file (for
/// selected files whose cases cannot be enumerated/collected).
class CoverageUnit {
  const CoverageUnit.ofCase(this.ref) : file = null;
  const CoverageUnit.wholeFile(this.file) : ref = null;
  final TestCaseRef? ref;
  final String? file;

  bool get isCase => ref != null;

  /// Stable identity string, mixed into the covering-set hash.
  String get key => isCase ? 'case|${ref!.file}|${ref!.name}' : 'file|$file';

  @override
  bool operator ==(Object other) =>
      other is CoverageUnit && other.key == key;
  @override
  int get hashCode => key.hashCode;
}

/// The covering plan for one mutant under `--coverage`: the units to
/// run, the case-level covering set, and the hash a Survived verdict
/// from these units is keyed to.
class CoveragePlan {
  CoveragePlan(this.units, this.coveringCases);
  final List<CoverageUnit> units;
  final List<TestCaseRef> coveringCases;

  /// A plan exists only for coverage-eligible mutants with complete
  /// data, so any plan is case-granular by construction (some units
  /// may still be whole files). An empty [units] list means no
  /// selected case reaches the mutant: it is decided Survived
  /// without a run (`coverage: not reached`).
  bool get notReached => units.isEmpty;

  String get coveringSetHash =>
      sha256Hex((units.map((u) => u.key).toList()..sort()).join('\n'));
}

/// Builds the [CoveragePlan] for [mutant] from per-test-file
/// coverage data. [coverageByFile] maps each of the mutant's
/// selected test files to its [FileCoverage] (already validated for
/// this mutant), or null when no trustworthy data exists for that
/// file (enumeration fallback is represented by a [FileCoverage]
/// with `fallback: true`, not by null). Returns null when any
/// selected file has no data at all: the mutant then keeps plain
/// file-level behaviour, because a not-reached verdict would be
/// unsound with an unmeasured file in the selection.
///
/// Precedence with weak mutation is structural, not decided here:
/// the runner's weak phase runs first and removes the mutants it
/// decides from the pending set, so a coverage not-reached verdict
/// can never fire for a weak-decided mutant (and an infected mutant
/// is reached by definition). With `--weak` on, not-reached
/// decisions therefore carry the weak reason; `--coverage` alone
/// uses `coverage: not reached`.
CoveragePlan? buildCoveragePlan(
  Mutant mutant,
  List<String> selectedFiles,
  Map<String, FileCoverage?> coverageByFile,
) {
  final units = <CoverageUnit>[];
  final covering = <TestCaseRef>[];
  for (final file in selectedFiles) {
    final data = coverageByFile[file];
    if (data == null) return null;
    if (data.fallback) {
      units.add(CoverageUnit.wholeFile(file));
      continue;
    }
    final cases = data.coveringCases(file, mutant);
    covering.addAll(cases);
    units.addAll(cases.map(CoverageUnit.ofCase));
  }
  covering.sort((a, b) => a.key.compareTo(b.key));
  return CoveragePlan(units, covering);
}
