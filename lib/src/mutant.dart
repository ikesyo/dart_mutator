import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Status of a mutant after a test run (mutation-testing-elements names).
enum MutantStatus { killed, survived, compileError, ignored }

extension MutantStatusName on MutantStatus {
  String get reportName => switch (this) {
        MutantStatus.killed => 'Killed',
        MutantStatus.survived => 'Survived',
        MutantStatus.compileError => 'CompileError',
        MutantStatus.ignored => 'Ignored',
      };
  static MutantStatus fromReportName(String name) => switch (name) {
        'Killed' => MutantStatus.killed,
        'Survived' => MutantStatus.survived,
        'CompileError' => MutantStatus.compileError,
        'Ignored' => MutantStatus.ignored,
        _ => throw ArgumentError('unknown status $name'),
      };
}

/// A single mutant.
class Mutant {
  Mutant({
    required this.id,
    required this.file,
    required this.line,
    required this.column,
    required this.mutatorName,
    required this.original,
    required this.replacement,
    required this.offset,
    required this.length,
    required this.endOffset,
    required this.scopePath,
    required this.astPath,
    required this.functionHash,
    required this.functionName,
    required this.functionSource,
    required this.nodeOffset,
    required this.mutatedExpression,
    required this.inConstContext,
    required this.probeEligible,
    this.expressionSite = true,
    this.equivalentReason,
    this.typeChangingOperand = false,
  });

  /// Position-independent identity:
  /// `scopePath | astPath | mutator | original -> replacement`.
  /// Contains no line, column or absolute offset.
  final String id;

  /// Target-package-relative file path, using `/`.
  final String file;
  final int line;
  final int column;
  final String mutatorName;
  final String original;
  final String replacement;

  /// Absolute (in-file) span of the text to replace. Used only to build the
  /// mutated source, never for identity.
  final int offset;
  final int length;

  /// End offset of the mutated node (for the report's end location).
  final int endOffset;

  /// e.g. `lib/pricing.dart::Pricing::discount` or
  /// `lib/pricing.dart::discount` for a top-level function.
  final String scopePath;

  /// Stable structural path from the enclosing function node to the mutated
  /// node: `FunctionDeclaration/BinaryExpression[0]/BinaryExpression[1]...`
  /// Each index is the child's index among its parent's AST-node children.
  final String astPath;

  /// SHA-256 of the enclosing function's source text.
  final String functionHash;

  final String functionName;

  /// Source text of the enclosing function/method declaration.
  /// Used by the agent reporter; never part of the mutant identity.
  final String functionSource;

  /// Start offset of the whole mutated *expression* node (the
  /// [BinaryExpression], [BooleanLiteral], [MethodInvocation] or
  /// property access whose source is [mutatedExpression] after the
  /// change). Batch 3 (schemata / weak probes) rewrites this whole
  /// span; [offset]/[length] remain the smaller span the classic
  /// in-place path replaces.
  final int nodeOffset;

  /// Source text of the mutated expression as a whole: the mutated
  /// node's source with this mutant's replacement applied inside it
  /// (e.g. `a - b` for the `+` -> `-` mutant on `a + b`).
  final String mutatedExpression;

  /// True when the mutated node sits in a const context (const
  /// variable initializer, annotation, default parameter value,
  /// constant pattern, enum constant argument, const constructor
  /// creation / collection literal). Such sites cannot be rewritten
  /// as a runtime conditional, so schemata and weak probes skip them.
  final bool inConstContext;

  /// True when this mutant is a [BinaryExpression] operator mutant
  /// whose operands are side-effect-free (identifiers, literals,
  /// property accesses, and pure combinations of those — no method
  /// invocations anywhere). Only probe-eligible mutants take part in
  /// weak mutation's infection probes.
  final bool probeEligible;

  /// True when the span [nodeOffset]..[endOffset] is exactly one
  /// expression node, so mutation schemata may rewrite that span as
  /// a runtime conditional. Most built-in mutators produce
  /// expression sites; the statement-level removal mutators
  /// (batch 11: `StatementRemoval`, `CallRemoval`) do not — their
  /// span is a statement (or a cascade section), so they are judged
  /// by the classic path only. Plugin mutants (batch 5) are
  /// expression sites only when the proposal's span is exactly one
  /// expression node.
  final bool expressionSite;

  /// Batch 11: when resolved types *prove* this mutant cannot
  /// change the program's behaviour (e.g. `?.` -> `.` on a receiver
  /// whose static type is non-nullable), the generator sets this to
  /// a human-readable proof sketch starting with `equivalent:`.
  /// The runner never executes such a mutant: it is classified
  /// [MutantStatus.ignored] with this as its status reason, is
  /// excluded from the score like an accepted mutant, and is never
  /// written to the verdict cache (the proof is re-derived from the
  /// resolved types on every run). Null for ordinary mutants. Only
  /// set on the resolved generation path — syntactic generation
  /// proves nothing.
  final String? equivalentReason;

  /// True when this mutant replaces a whole expression by one of
  /// its operands and the swap is not proven safe to observe
  /// through the original expression. Only the `NullCoalesce`
  /// operand replacements set this. Either of two reasons sets
  /// it: the kept operand's static type is not *proven identical*
  /// to the whole expression's static type (whenever resolved
  /// types cannot prove the two types equal — syntactic
  /// generation included, since it proves nothing), or the
  /// discarded operand may change observable state (an
  /// assignment, an increment, an invocation the purity analysis
  /// cannot prove pure). With the first, the swap changes the
  /// static type the surrounding code sees: schemata's runtime
  /// conditional resolves member lookup (extensions) against the
  /// combined branch type rather than the operand's. With the
  /// second, the original expression's evaluation — which
  /// schemata and weak probing perform alongside the mutant —
  /// leaves state behind that the classic replacement never
  /// produces, and the kept operand can read it. A weak probe
  /// compares values inside the original program, where neither
  /// kind of swap is faithfully observable. Both modes exclude
  /// these mutants and the classic path judges them
  /// (see `schemataEligible` / `weakEligible`).
  final bool typeChangingOperand;

  /// A copy of this mutant with [other]'s execution-routing
  /// metadata merged in: [typeChangingOperand] is OR-ed and an
  /// equivalence proof from either side is kept. Generation
  /// deduplication (see generator.dart) uses this when two
  /// mutators propose the byte-identical edit: the merged mutant
  /// keeps this mutant's identity (id, mutator name), but a
  /// routing restriction or proof contributed by another proposer
  /// describes the edit as a whole and must not be dropped with
  /// the duplicate. Returns `this` when [other] adds nothing.
  Mutant withMergedRouting(Mutant other) {
    final mergedTypeChanging =
        typeChangingOperand || other.typeChangingOperand;
    final mergedReason = equivalentReason ?? other.equivalentReason;
    if (mergedTypeChanging == typeChangingOperand &&
        mergedReason == equivalentReason) {
      return this;
    }
    return Mutant(
      id: id,
      file: file,
      line: line,
      column: column,
      mutatorName: mutatorName,
      original: original,
      replacement: replacement,
      offset: offset,
      length: length,
      endOffset: endOffset,
      scopePath: scopePath,
      astPath: astPath,
      functionHash: functionHash,
      functionName: functionName,
      functionSource: functionSource,
      nodeOffset: nodeOffset,
      mutatedExpression: mutatedExpression,
      inConstContext: inConstContext,
      probeEligible: probeEligible,
      expressionSite: expressionSite,
      equivalentReason: mergedReason,
      typeChangingOperand: mergedTypeChanging,
    );
  }

  /// The original expression node's source text within [source].
  String originalExpression(String source) =>
      source.substring(nodeOffset, endOffset);

  String applyTo(String source) =>
      source.replaceRange(offset, offset + length, replacement);

  @override
  String toString() => '$file:$line:$column $mutatorName $original -> '
      '$replacement ($id)';
}

String sha256Hex(String input) => sha256.convert(utf8.encode(input)).toString();
