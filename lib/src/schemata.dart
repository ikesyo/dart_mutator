import 'mutant.dart';

/// Batch 3: mutation schemata and weak-mutation probes — the pure
/// text/logic layer. Execution (drivers, processes, file writes)
/// lives in `schemata_session.dart`; everything here is unit-testable
/// without running a test suite.

/// Name of the top-level variable injected into an instrumented lib
/// file for schemata: the index of the active mutant, or -1 for
/// "no mutant". Chosen to be collision-proof in practice; if a file
/// already mentions it, schemata is skipped for that file.
const activeVariable = r'$dartMutatorActive';

/// Name of the probe helper injected for weak mutation.
const probeFunction = r'$dartMutatorProbe';

/// Prefix for the injected `dart:io` import used by the probe helper.
const probeIoPrefix = r'$dartMutatorIo';

/// Environment variable that tells the probe helper where to append
/// reach/infection records during a weak dry run.
const probeFileEnvVar = 'DART_MUTATOR_PROBE_FILE';

/// Whether [mutant]'s site can be rewritten as a runtime conditional
/// expression for schemata: expression-level sites outside const
/// contexts. (All built-in mutators produce expression sites; a
/// plugin mutant does only when its proposal span is exactly one
/// expression node — see [Mutant.expressionSite].)
///
/// Type-changing operand replacements ([Mutant.typeChangingOperand])
/// are excluded: the conditional the site becomes is typed by the
/// *combined* branch types, so member lookup on its result —
/// extension resolution above all — can dispatch differently from
/// the classic mutant, whose result carries the operand's own
/// static type. Schemata could then report (and cache) a kill the
/// classic path would not produce. The same flag excludes swaps
/// whose discarded operand may change observable state: the
/// conditional's original branch performs that state change,
/// the classic replacement never does, and the kept operand can
/// read the difference.
bool schemataEligible(Mutant mutant) =>
    !mutant.inConstContext &&
    mutant.expressionSite &&
    !mutant.typeChangingOperand;

/// Whether [mutant] can take part in weak-mutation probing: a
/// probe-eligible binary-expression mutant (side-effect-free
/// operands, see [Mutant.probeEligible]) outside a const context.
/// Type-changing operand replacements are excluded for the same
/// reason as in [schemataEligible]: the probe compares values
/// inside the original program, whose static type at the site is
/// the original expression's, so a swap that changes that type is
/// not faithfully observable there — and a discarded operand with
/// side effects runs during that comparison, changing the state
/// the kept operand is then read in. Mutants that stay eligible
/// are still protected by the probe's runtime-type comparison
/// (see [probeSupportCode]).
bool weakEligible(Mutant mutant) =>
    mutant.probeEligible &&
    !mutant.inConstContext &&
    !mutant.typeChangingOperand;

/// One rewrite site: a source span holding one or more mutants (on
/// the same expression node) plus the sites nested inside it.
class _Site {
  _Site(this.start, this.end);
  final int start;
  final int end;
  final List<Mutant> mutants = [];
  final List<_Site> children = [];
}

/// Groups [mutants] by expression span and builds the nesting tree.
/// Throws [ArgumentError] on partially overlapping spans (cannot
/// happen for sites taken from one AST, so callers treat it as a
/// safety fallback signal).
List<_Site> _buildSites(List<Mutant> mutants) {
  final bySpan = <(int, int), _Site>{};
  for (final m in mutants) {
    bySpan
        .putIfAbsent((m.nodeOffset, m.endOffset), () => _Site(m.nodeOffset, m.endOffset))
        .mutants
        .add(m);
  }
  final sites = bySpan.values.toList()
    ..sort((a, b) {
      final byStart = a.start.compareTo(b.start);
      return byStart != 0 ? byStart : b.end.compareTo(a.end);
    });
  final roots = <_Site>[];
  final stack = <_Site>[];
  for (final site in sites) {
    while (stack.isNotEmpty) {
      final top = stack.last;
      if (site.start >= top.start && site.end <= top.end) break;
      if (site.start < top.end && site.end > top.start) {
        throw ArgumentError(
            'partially overlapping mutant sites at ${site.start}..${site.end}');
      }
      stack.removeLast();
    }
    if (stack.isEmpty) {
      roots.add(site);
    } else {
      stack.last.children.add(site);
    }
    stack.add(site);
  }
  return roots;
}

/// Renders [source] with every site in [sites] rewritten by
/// [renderSite]. Children of a site are rendered inside its
/// "original" text, so a mutant nested inside another mutant's
/// expression is built into the outer site's original branch (the
/// outer mutant's own branch keeps the inner code unmutated — only
/// one mutant is ever active at a time).
String _renderRange(String source, int start, int end, List<_Site> sites,
    String Function(_Site site, String originalRendered) renderSite) {
  final buffer = StringBuffer();
  var pos = start;
  for (final site in sites) {
    buffer.write(source.substring(pos, site.start));
    final originalRendered =
        _renderRange(source, site.start, site.end, site.children, renderSite);
    buffer.write(renderSite(site, originalRendered));
    pos = site.end;
  }
  buffer.write(source.substring(pos, end));
  return buffer.toString();
}

/// Rewrites [source] for mutation schemata: every site in [mutants]
/// becomes
/// `($dartMutatorActive == <i> ? <mutated expression> : <original>)`
/// where `<i>` is `indices[mutant.id]`, and a top-level
/// `var $dartMutatorActive = -1;` is appended. Operand source is
/// never hoisted into variables, so conditional (short-circuit)
/// evaluation of the original program is preserved: the branch not
/// taken is not evaluated.
String instrumentWithSchemata(
    String source, List<Mutant> mutants, Map<String, int> indices) {
  final roots = _buildSites(mutants);
  final body = _renderRange(source, 0, source.length, roots, (site, original) {
    var rendered = original;
    for (final mutant in site.mutants.reversed) {
      rendered = '($activeVariable == ${indices[mutant.id]} ? '
          '${mutant.mutatedExpression} : $rendered)';
    }
    return rendered;
  });
  return '$body\nvar $activeVariable = -1;\n';
}

/// The code injected after a lib file's directives for weak probing:
/// a prefixed `dart:io` import and the probe helper. The helper
/// returns the original value; when the original and mutated values
/// differ it records the site as infected, and every call records
/// the site as reached. "Differ" is `$dartMutatorValuesDiffer`:
/// `!=`, *or a different runtime type* (`1 == 1.0` holds for
/// int/double, yet the two are observably different values — a
/// test may assert `is int`), *or, for doubles, a different sign*:
/// `-0.0 == 0.0` with the same runtime type, but `isNegative`,
/// `1 / x` and `toString` tell the two apart, so plain equality
/// would let a killable mutant look uninfected. (NaN needs no
/// case of its own: it is `!=` to everything, including itself.)
/// Each of these can only over-report infection — the mutant then
/// runs classically — never hide it. Each (kind, site) pair is
/// written at most once per process (in-memory set), as
/// `R<site>` / `I<site>` lines appended synchronously to the file
/// named by the [probeFileEnvVar] environment variable.
///
/// The mutated parameter is typed `Object?`, not `T`: a mutant whose
/// mutated expression has a *different* static type than the
/// original (e.g. `int a * b` -> `a / b`, a double) must not make
/// the instrumented file fail to compile — the probe only needs to
/// evaluate the mutated value and compare it with `==`. (Batch 3's
/// weak dry run never noticed because the pre-run compile check had
/// already removed the one such mutant in the example; batch 4's
/// per-case collection probes it and would have poisoned the whole
/// file's instrumentation.)
const probeSupportCode = '''
import 'dart:io' as $probeIoPrefix;

final \$dartMutatorProbeSeen = <String>{};
final String \$dartMutatorProbePath =
    $probeIoPrefix.Platform.environment['$probeFileEnvVar'] ?? '';

bool \$dartMutatorValuesDiffer(Object? a, Object? b) {
  if (a != b) return true;
  if (a.runtimeType != b.runtimeType) return true;
  if (a is double && b is double) return a.isNegative != b.isNegative;
  return false;
}

T $probeFunction<T>(int site, T original, Object? mutated) {
  if (\$dartMutatorProbePath.isNotEmpty) {
    final kind = \$dartMutatorValuesDiffer(original, mutated)
        ? 'I\$site'
        : 'R\$site';
    if (\$dartMutatorProbeSeen.add(kind)) {
      $probeIoPrefix.File(\$dartMutatorProbePath).writeAsStringSync(
          '\$kind\\n',
          mode: $probeIoPrefix.FileMode.append);
    }
  }
  return original;
}
''';

/// Rewrites [source] for a weak-mutation dry run: every site in
/// [mutants] becomes
/// `$dartMutatorProbe(<i>, <original>, <mutated expression>)`,
/// which evaluates both forms (safe: probe sites have
/// side-effect-free operands) and returns the original, so the dry
/// run behaves exactly like the unmutated program while recording
/// reach/infection per site. [probeSupportCode] is inserted at
/// [supportOffset] (the end of the file's directive section, so a
/// `library` directive stays first).
String instrumentWithProbes(String source, List<Mutant> mutants,
    Map<String, int> indices, int supportOffset) {
  final roots = _buildSites(mutants);
  final body = _renderRange(source, 0, source.length, roots, (site, original) {
    var rendered = original;
    for (final mutant in site.mutants.reversed) {
      rendered = '$probeFunction(${indices[mutant.id]}, '
          '$rendered, ${mutant.mutatedExpression})';
    }
    return rendered;
  });
  return body.substring(0, supportOffset) +
      probeSupportCode +
      body.substring(supportOffset);
}

/// Where probe support code may be inserted into [source]: the end
/// of the directive section reported by the analyzer ([directivesEnd]
/// when the file has directives), after a `#!` first line when there
/// are no directives, else the very start of the file.
int probeSupportOffset(String source, int? directivesEnd) {
  if (directivesEnd != null && directivesEnd > 0) return directivesEnd;
  if (source.startsWith('#!')) {
    final nl = source.indexOf('\n');
    if (nl >= 0) return nl + 1;
  }
  return 0;
}

/// Parses a probe record file's contents into (reached, infected)
/// site-index sets. Infected sites count as reached.
(Set<int>, Set<int>) parseProbeOutput(String content) {
  final reached = <int>{};
  final infected = <int>{};
  for (final line in content.split('\n')) {
    if (line.length < 2) continue;
    final index = int.tryParse(line.substring(1));
    if (index == null) continue;
    if (line.startsWith('I')) {
      infected.add(index);
      reached.add(index);
    } else if (line.startsWith('R')) {
      reached.add(index);
    }
  }
  return (reached, infected);
}

/// Weak-mutation verdict for one probed mutant, from the union of
/// reach/infection over its selected test files.
enum WeakVerdict {
  /// No test reached the site: decided Survived without a run.
  notReached,

  /// Tests reached the site but never with a value the mutant
  /// changes: decided Survived without a run.
  notInfected,

  /// At least one test infected the site: no weak verdict, the
  /// mutant must be run normally.
  infected,
}

WeakVerdict weakVerdict({required bool reached, required bool infected}) {
  if (!reached) return WeakVerdict.notReached;
  if (!infected) return WeakVerdict.notInfected;
  return WeakVerdict.infected;
}

/// Source of a driver program (batch 3 design): imports the
/// instrumented lib file by its package URI (the same library
/// instance the tests see) and the test file by a relative URI,
/// sets the active mutant index, and calls the test file's `main()`.
///
/// [testImport] is the URI as written from the driver's location
/// (the runner computes the relative path). When [libImport] is null
/// (weak dry runs), no active-index assignment is emitted.
///
/// The argument scan takes the first int-parsable argument, which
/// keeps the program robust against the extra arguments a
/// `dart compile jit-snapshot` training run may pass.
String driverSource({String? libImport, required String testImport}) {
  final buffer = StringBuffer();
  if (libImport != null) {
    buffer.writeln("import '$libImport' as \$dartMutatorLib;");
  }
  buffer.writeln("import '$testImport' as \$dartMutatorTest;");
  buffer.writeln();
  buffer.writeln('void main(List<String> args) {');
  if (libImport != null) {
    buffer.writeln('  var active = -1;');
    buffer.writeln('  for (final arg in args) {');
    buffer.writeln('    final parsed = int.tryParse(arg);');
    buffer.writeln('    if (parsed != null) {');
    buffer.writeln('      active = parsed;');
    buffer.writeln('      break;');
    buffer.writeln('    }');
    buffer.writeln('  }');
    buffer.writeln('  \$dartMutatorLib.$activeVariable = active;');
  }
  buffer.writeln('  \$dartMutatorTest.main();');
  buffer.writeln('}');
  return buffer.toString();
}
