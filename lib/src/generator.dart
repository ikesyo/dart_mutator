import 'package:analyzer/dart/analysis/results.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';
import 'package:analyzer/dart/element/type.dart';
import 'package:analyzer/source/line_info.dart';

import 'mutant.dart';
import 'plugin.dart';

/// Files that are never mutated.
bool isGeneratedFile(String path) {
  final name = path.split('/').last;
  return name.endsWith('.g.dart') ||
      name.endsWith('.freezed.dart') ||
      name.endsWith('.gr.dart') ||
      name.endsWith('.mocks.dart') ||
      name.endsWith('.gen.dart');
}

const _operatorMutations = <TokenType, (String, String)>{
  // token type -> (mutator name, replacement lexeme)
  TokenType.PLUS: ('ArithmeticOperator', '-'),
  TokenType.MINUS: ('ArithmeticOperator', '+'),
  TokenType.STAR: ('ArithmeticOperator', '/'),
  TokenType.LT: ('RelationalBoundary', '<='),
  TokenType.LT_EQ: ('RelationalBoundary', '<'),
  TokenType.GT: ('RelationalBoundary', '>='),
  TokenType.GT_EQ: ('RelationalBoundary', '>'),
  TokenType.EQ_EQ: ('EqualityOperator', '!='),
  TokenType.BANG_EQ: ('EqualityOperator', '=='),
  TokenType.AMPERSAND_AMPERSAND: ('LogicalOperator', '||'),
  TokenType.BAR_BAR: ('LogicalOperator', '&&'),
};

/// Member swaps for the `MethodExpression` mutator, keyed by the
/// receiver's core category (see [_receiverCategory]). A member name
/// maps to the replacement member name(s). These only fire when the
/// receiver's *static type* is the matching dart:core type; a
/// user-defined class with a same-named member, and `dynamic`
/// receivers, are never mutated.
const _memberSwaps = <String, Map<String, List<String>>>{
  'num': {
    'round': ['floor', 'ceil'],
    'ceil': ['floor'],
    'floor': ['ceil'],
  },
  'string': {
    'startsWith': ['endsWith'],
    'endsWith': ['startsWith'],
    'toUpperCase': ['toLowerCase'],
    'toLowerCase': ['toUpperCase'],
    'isEmpty': ['isNotEmpty'],
    'isNotEmpty': ['isEmpty'],
  },
  'iterable': {
    'first': ['last'],
    'last': ['first'],
    'isEmpty': ['isNotEmpty'],
    'isNotEmpty': ['isEmpty'],
    'any': ['every'],
    'every': ['any'],
  },
  'map': {
    'containsKey': ['containsValue'],
    'containsValue': ['containsKey'],
    'isEmpty': ['isNotEmpty'],
    'isNotEmpty': ['isEmpty'],
  },
  'datetime': {
    'isBefore': ['isAfter'],
    'isAfter': ['isBefore'],
    'add': ['subtract'],
    'subtract': ['add'],
  },
};

/// The dart:core category of [type] for [_memberSwaps], or null when
/// the type is not one of the supported core types. Only the exact
/// core element (in `dart:core`) counts: `List`/`Set` count as
/// iterable, user classes implementing core interfaces do not (their
/// element is the user class, not the core one).
String? receiverCategory(DartType? type) {
  if (type == null) return null;
  // dart_mutator pins analyzer ^7.7.1 and uses its (deprecated but
  // functional) element model for receiver classification.
  // ignore: deprecated_member_use
  final element = type.element;
  if (element == null) return null;
  // ignore: deprecated_member_use
  final library = element.library;
  if (library == null || !library.isInSdk) return null;
  return switch (element.name) {
    'num' || 'int' || 'double' => 'num',
    'String' => 'string',
    'Iterable' || 'List' || 'Set' => 'iterable',
    'Map' => 'map',
    'DateTime' => 'datetime',
    _ => null,
  };
}

/// Generates mutants for [source] (the content of [filePath]) using
/// only the syntactic AST. Typed (`MethodExpression`) mutators need
/// static types, so they never fire on this path; the runner prefers
/// [generateMutantsFromUnit] with a resolved unit when available.
///
/// [filePath] is used verbatim in scope paths, so callers pass the
/// target-package-relative path (e.g. `lib/pricing.dart`).
///
/// All target-code parsing in dart_mutator passes
/// `throwIfDiagnostics: false` (here and in graph.dart, runner.dart,
/// schemata_session.dart, coverage.dart): target code using
/// language features newer than the pinned analyzer (e.g. dot
/// shorthands) must degrade to a partial unit — fewer or no mutants
/// for that file — never crash the run with a parse exception.
List<Mutant> generateMutants(String filePath, String source) {
  if (isGeneratedFile(filePath)) return const [];
  final result = parseString(content: source, path: filePath, throwIfDiagnostics: false);
  return generateMutantsFromUnit(
      filePath, source, result.unit, result.lineInfo);
}

/// Generates mutants from an already-parsed [unit] of [filePath].
/// When [unit] comes from a resolved unit, expression `staticType`s
/// are present and the type-aware `MethodExpression` mutators fire;
/// on a syntactic unit they silently produce nothing.
List<Mutant> generateMutantsFromUnit(
    String filePath, String source, CompilationUnit unit, LineInfo lineInfo) {
  if (isGeneratedFile(filePath)) return const [];
  final mutants = <Mutant>[];

  void visit(AstNode node, List<AstNode> ancestors) {
    final chain = [...ancestors, node];

    void addMutant({
      required String mutatorName,
      required String original,
      required String replacement,
      required int offset,
      required int length,
      required AstNode mutatedNode,
    }) {
      final scope = _enclosingScope(chain, filePath);
      if (scope == null) return; // outside any function/method: skip
      final astPath = _astPath(scope.functionNode, mutatedNode, chain);
      final id = '${scope.scopePath}|$astPath|$mutatorName|'
          '$original->$replacement';
      final loc = lineInfo.getLocation(offset);
      mutants.add(Mutant(
        id: id,
        file: filePath,
        line: loc.lineNumber,
        column: loc.columnNumber,
        mutatorName: mutatorName,
        original: original,
        replacement: replacement,
        offset: offset,
        length: length,
        endOffset: mutatedNode.end,
        scopePath: scope.scopePath,
        astPath: astPath,
        functionHash: sha256Hex(source.substring(
            scope.functionNode.offset, scope.functionNode.end)),
        functionName: scope.functionName,
        functionSource:
            source.substring(scope.functionNode.offset, scope.functionNode.end),
        nodeOffset: mutatedNode.offset,
        mutatedExpression: source.substring(mutatedNode.offset, offset) +
            replacement +
            source.substring(offset + length, mutatedNode.end),
        inConstContext: _inConstContext(chain),
        probeEligible: mutatedNode is BinaryExpression &&
            isSideEffectFreeOperand(mutatedNode.leftOperand) &&
            isSideEffectFreeOperand(mutatedNode.rightOperand),
      ));
    }

    if (node is BinaryExpression) {
      final spec = _operatorMutations[node.operator.type];
      if (spec != null) {
        addMutant(
          mutatorName: spec.$1,
          original: node.operator.lexeme,
          replacement: spec.$2,
          offset: node.operator.offset,
          length: node.operator.length,
          mutatedNode: node,
        );
      }
    } else if (node is BooleanLiteral) {
      addMutant(
        mutatorName: 'BooleanLiteral',
        original: node.value ? 'true' : 'false',
        replacement: node.value ? 'false' : 'true',
        offset: node.offset,
        length: node.length,
        mutatedNode: node,
      );
    } else if (node is MethodInvocation) {
      _typedMethodMutants(node, addMutant, source);
    } else if (node is PropertyAccess) {
      _typedPropertyMutants(
          node.target, node.propertyName, node, addMutant);
    } else if (node is PrefixedIdentifier) {
      // `xs.isNotEmpty` with a simple-identifier target parses as a
      // PrefixedIdentifier, not a PropertyAccess.
      _typedPropertyMutants(node.prefix, node.identifier, node, addMutant);
    }

    for (final child in node.childEntities.whereType<AstNode>()) {
      visit(child, chain);
    }
  }

  visit(unit, const []);
  return mutants;
}

typedef _AddMutant = void Function({
  required String mutatorName,
  required String original,
  required String replacement,
  required int offset,
  required int length,
  required AstNode mutatedNode,
});

/// Type-aware mutants on method calls: member swaps from
/// [_memberSwaps] plus `abs()` removal on num receivers
/// (`x.abs()` -> `x`).
void _typedMethodMutants(
    MethodInvocation node, _AddMutant addMutant, String source) {
  final target = node.target;
  if (target == null) return; // implicit `this`: never a core type here
  final category = receiverCategory(target.staticType);
  if (category == null) return;
  final name = node.methodName.name;
  if (category == 'num' &&
      name == 'abs' &&
      node.argumentList.arguments.isEmpty) {
    addMutant(
      mutatorName: 'MethodExpression',
      original: source.substring(node.offset, node.end),
      replacement: source.substring(target.offset, target.end),
      offset: node.offset,
      length: node.length,
      mutatedNode: node,
    );
    return;
  }
  final swaps = _memberSwaps[category]?[name];
  if (swaps == null) return;
  for (final replacement in swaps) {
    addMutant(
      mutatorName: 'MethodExpression',
      original: name,
      replacement: replacement,
      offset: node.methodName.offset,
      length: node.methodName.length,
      mutatedNode: node,
    );
  }
}

/// Type-aware mutants on property accesses (getters): `first`/`last`,
/// `isEmpty`/`isNotEmpty` swaps from [_memberSwaps]. Handles both
/// [PropertyAccess] (`(expr).first`) and [PrefixedIdentifier]
/// (`xs.first`) shapes.
void _typedPropertyMutants(Expression? target, SimpleIdentifier property,
    AstNode node, _AddMutant addMutant) {
  final category = receiverCategory(target?.staticType);
  if (category == null) return;
  final name = property.name;
  final swaps = _memberSwaps[category]?[name];
  if (swaps == null) return;
  for (final replacement in swaps) {
    addMutant(
      mutatorName: 'MethodExpression',
      original: name,
      replacement: replacement,
      offset: property.offset,
      length: property.length,
      mutatedNode: node,
    );
  }
}

/// Convenience for callers holding a [ResolvedUnitResult]: generate
/// mutants from its unit and line info.
List<Mutant> generateMutantsFromResolved(
        String filePath, String source, ResolvedUnitResult result) =>
    generateMutantsFromUnit(filePath, source, result.unit, result.lineInfo);

/// The ancestor chain (unit first, target last) of the smallest AST
/// node whose span covers [offset]..[end], or null when the unit
/// itself does not cover the span.
List<AstNode>? _chainCovering(CompilationUnit unit, int offset, int end) {
  if (offset < unit.offset || end > unit.end) return null;
  final chain = <AstNode>[unit];
  AstNode current = unit;
  while (true) {
    AstNode? next;
    for (final child in current.childEntities.whereType<AstNode>()) {
      if (child.offset >= 0 && child.offset <= offset && child.end >= end) {
        next = child;
        break;
      }
    }
    if (next == null) break;
    chain.add(next);
    current = next;
  }
  return chain;
}

/// Outcome of converting one plugin's proposals for one file: the
/// accepted [mutants] plus per-reason skip counts. Invalid proposals
/// are never fatal — they are counted here and logged by the caller.
class ProposalOutcome {
  ProposalOutcome(
    this.mutants, {
    this.outOfBounds = 0,
    this.noEnclosingFunction = 0,
    this.duplicates = 0,
  });
  final List<Mutant> mutants;
  final int outOfBounds;
  final int noEnclosingFunction;
  final int duplicates;
  int get skipped => outOfBounds + noEnclosingFunction + duplicates;
}

/// Turns a plugin's [proposals] for [filePath] into full mutants,
/// using the same machinery as the built-in mutators: the enclosing
/// function (scope path, function hash/source) comes from the AST
/// ancestor chain of the smallest node covering the span, and the
/// AST path is computed for that node. The stored mutator name is
/// namespaced as `<pluginName>:<proposal.mutatorName>`, which also
/// namespaces the mutant id; built-in ids are untouched.
///
/// Validation (each failure is counted in the returned
/// [ProposalOutcome], never thrown):
/// - span out of bounds (`offset < 0`, `end < offset`, or
///   `end > source.length`);
/// - span with no enclosing function/method/getter/constructor —
///   e.g. a top-level variable initializer: the function-hash
///   machinery needs an enclosing function, so these are rejected;
/// - duplicate: same span and replacement as an [existing] mutant
///   or an already-accepted proposal of this call.
///
/// A mutant is schemata-eligible only when the span is exactly one
/// expression node ([Mutant.expressionSite]); plugin mutants are
/// never probe-eligible (the core cannot prove their replacement
/// side-effect-free), so weak mutation and per-case coverage keep
/// treating them at file granularity.
ProposalOutcome mutantsFromProposals({
  required String filePath,
  required String source,
  required CompilationUnit unit,
  required LineInfo lineInfo,
  required String pluginName,
  required List<MutatorProposal> proposals,
  List<Mutant> existing = const [],
}) {
  final seen = <(int, int, String)>{
    for (final m in existing) (m.offset, m.offset + m.length, m.replacement),
  };
  final mutants = <Mutant>[];
  var outOfBounds = 0;
  var noEnclosingFunction = 0;
  var duplicates = 0;
  for (final proposal in proposals) {
    final offset = proposal.offset;
    final end = proposal.end;
    if (offset < 0 || end < offset || end > source.length) {
      outOfBounds++;
      continue;
    }
    final key = (offset, end, proposal.replacement);
    if (seen.contains(key)) {
      duplicates++;
      continue;
    }
    final chain = _chainCovering(unit, offset, end);
    final scope = chain == null ? null : _enclosingScope(chain, filePath);
    if (chain == null || scope == null) {
      noEnclosingFunction++;
      continue;
    }
    seen.add(key);
    final target = chain.last;
    final expressionSite =
        target is Expression && target.offset == offset && target.end == end;
    final mutatorName = '$pluginName:${proposal.mutatorName}';
    final original = source.substring(offset, end);
    final id = '${scope.scopePath}|${_astPath(scope.functionNode, target, chain)}'
        '|$mutatorName|$original->${proposal.replacement}';
    final loc = lineInfo.getLocation(offset);
    mutants.add(Mutant(
      id: id,
      file: filePath,
      line: loc.lineNumber,
      column: loc.columnNumber,
      mutatorName: mutatorName,
      original: original,
      replacement: proposal.replacement,
      offset: offset,
      length: end - offset,
      endOffset: end,
      scopePath: scope.scopePath,
      astPath: _astPath(scope.functionNode, target, chain),
      functionHash: sha256Hex(source.substring(
          scope.functionNode.offset, scope.functionNode.end)),
      functionName: scope.functionName,
      functionSource:
          source.substring(scope.functionNode.offset, scope.functionNode.end),
      nodeOffset: expressionSite ? target.offset : offset,
      mutatedExpression: proposal.replacement,
      inConstContext: _inConstContext(chain),
      probeEligible: false,
      expressionSite: expressionSite,
    ));
  }
  return ProposalOutcome(
    mutants,
    outOfBounds: outOfBounds,
    noEnclosingFunction: noEnclosingFunction,
    duplicates: duplicates,
  );
}

/// Whether any node in [chain] (the mutated node's ancestors,
/// inclusive) puts the node in a const context: an annotation, a
/// default parameter value, a constant pattern, an enum constant's
/// arguments, a `const` variable declaration list, a `const`
/// instance creation, or a `const` collection literal. Expressions
/// in those positions must be compile-time constants, so a runtime
/// conditional (schemata) or probe call (weak mutation) cannot be
/// substituted there.
bool _inConstContext(List<AstNode> chain) {
  for (final node in chain) {
    if (node is Annotation ||
        node is DefaultFormalParameter ||
        node is Pattern ||
        node is EnumConstantDeclaration) {
      return true;
    }
    if (node is VariableDeclarationList && node.keyword?.lexeme == 'const') {
      return true;
    }
    if (node is InstanceCreationExpression &&
        node.keyword?.lexeme == 'const') {
      return true;
    }
    if (node is TypedLiteral && node.constKeyword != null) {
      return true;
    }
  }
  return false;
}

/// Whether [expression] is free of side effects for weak-mutation
/// probing: identifiers, literals, property accesses (getters such
/// as `.length` / `.isEmpty` — treated as pure by dart_mutator's
/// documented restriction), parenthesised expressions, prefix
/// expressions, and binary expressions combining those. Any method
/// invocation (or index access, assignment, cascade, ...) anywhere
/// inside disqualifies the expression, because the probe evaluates
/// the mutated form as well and must not run user code twice.
bool isSideEffectFreeOperand(Expression expression) {
  return switch (expression) {
    SimpleIdentifier() => true,
    IntegerLiteral() ||
            DoubleLiteral() ||
            StringLiteral() ||
            BooleanLiteral() ||
            NullLiteral() =>
      true,
    PrefixedIdentifier() => true,
    PropertyAccess(:final target) =>
      target != null && isSideEffectFreeOperand(target),
    ParenthesizedExpression(:final expression) =>
      isSideEffectFreeOperand(expression),
    PrefixExpression(:final operand) => isSideEffectFreeOperand(operand),
    BinaryExpression(:final leftOperand, :final rightOperand) =>
      isSideEffectFreeOperand(leftOperand) &&
          isSideEffectFreeOperand(rightOperand),
    _ => false,
  };
}

class _Scope {
  _Scope(this.scopePath, this.functionName, this.functionNode);
  final String scopePath;
  final String functionName;
  final AstNode functionNode;
}

/// Finds the nearest enclosing class + function/method for the innermost
/// node in [chain] (chain ends at the mutated node).
_Scope? _enclosingScope(List<AstNode> chain, String filePath) {
  AstNode? functionNode;
  String? functionName;
  String? className;
  for (final node in chain.reversed) {
    if (functionNode == null) {
      if (node is MethodDeclaration) {
        functionNode = node;
        functionName = node.name.lexeme;
      } else if (node is FunctionDeclaration) {
        functionNode = node;
        functionName = node.name.lexeme;
      } else if (node is ConstructorDeclaration) {
        functionNode = node;
        functionName = node.name?.lexeme ?? '<constructor>';
      }
    } else if (className == null &&
        (node is ClassDeclaration ||
            node is MixinDeclaration ||
            node is ExtensionDeclaration ||
            node is EnumDeclaration)) {
      className = (node as NamedCompilationUnitMember).name.lexeme;
    }
  }
  if (functionNode == null || functionName == null) return null;
  final parts = [filePath, if (className != null) className, functionName];
  return _Scope(parts.join('::'), functionName, functionNode);
}

/// Structural path from [functionNode] down to [target].
///
/// Built from the ancestor [chain]: each step after the function node is
/// `<runtimeType>[<index among parent's AST-node children>]`. No offsets,
/// lines or columns, so adding blank lines/comments *above* the function
/// does not change it.
String _astPath(AstNode functionNode, AstNode target, List<AstNode> chain) {
  final start = chain.lastIndexWhere((n) => identical(n, functionNode));
  final segments = <String>[functionNode.runtimeType.toString()];
  for (var i = start + 1; i < chain.length; i++) {
    final node = chain[i];
    final parent = chain[i - 1];
    final siblings = parent.childEntities.whereType<AstNode>().toList();
    var index = -1;
    for (var j = 0; j < siblings.length; j++) {
      if (identical(siblings[j], node)) {
        index = j;
        break;
      }
    }
    segments.add('${node.runtimeType}[$index]');
  }
  return segments.join('/');
}
