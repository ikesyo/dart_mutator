import 'package:analyzer/dart/analysis/results.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';
import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/dart/element/nullability_suffix.dart';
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
  final element = type.element;
  if (element == null) return null;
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
/// language features newer than the pinned analyzer must degrade
/// to a partial unit — fewer or no mutants for that file — never
/// crash the run with a parse exception.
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
      bool expressionSite = true,
      String? equivalentReason,
      bool typeChangingOperand = false,
      AstNode? pathNode,
      List<AstNode>? pathChain,
    }) {
      final effectiveChain = pathChain ?? chain;
      final scope = _enclosingScope(effectiveChain, filePath);
      if (scope == null) return; // outside any function/method: skip
      final astPath = _astPath(
          scope.functionNode, pathNode ?? mutatedNode, effectiveChain);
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
        expressionSite: expressionSite,
        equivalentReason: equivalentReason,
        typeChangingOperand: typeChangingOperand,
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
      if (node.operator.type == TokenType.QUESTION_QUESTION) {
        _nullCoalesceMutants(node, addMutant, source);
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
      if (node.operator?.type == TokenType.QUESTION_PERIOD) {
        _nullAwareAccessMutant(
          target: node.target,
          operator: node.operator!,
          replacement: '.',
          mutatedNode: node,
          addMutant: addMutant,
        );
      }
    } else if (node is PropertyAccess) {
      _typedPropertyMutants(
          node.target, node.propertyName, node, addMutant);
      if (node.operator.type == TokenType.QUESTION_PERIOD) {
        _nullAwareAccessMutant(
          target: node.target,
          operator: node.operator,
          replacement: '.',
          mutatedNode: node,
          addMutant: addMutant,
        );
      }
    } else if (node is PrefixedIdentifier) {
      // `xs.isNotEmpty` with a simple-identifier target parses as a
      // PrefixedIdentifier, not a PropertyAccess.
      _typedPropertyMutants(node.prefix, node.identifier, node, addMutant);
    } else if (node is IndexExpression) {
      final question = node.question;
      if (question != null) {
        _nullAwareAccessMutant(
          target: node.target,
          operator: question,
          replacement: '',
          mutatedNode: node,
          addMutant: addMutant,
        );
      }
    } else if (node is ExpressionStatement) {
      _statementRemovalMutant(node, ancestors, addMutant, source);
    } else if (node is ReturnStatement) {
      _returnValueMutants(node, addMutant, source);
    } else if (node is AwaitExpression) {
      addMutant(
        mutatorName: 'AwaitRemoval',
        original: source.substring(node.offset, node.end),
        replacement: source.substring(
            node.expression.offset, node.expression.end),
        offset: node.offset,
        length: node.length,
        mutatedNode: node,
      );
    } else if (node is PostfixExpression) {
      if (node.operator.type == TokenType.BANG) {
        final operandType = node.operand.staticType;
        addMutant(
          mutatorName: 'NullAssertionRemoval',
          original: node.operator.lexeme,
          replacement: '',
          offset: node.operator.offset,
          length: node.operator.length,
          mutatedNode: node,
          equivalentReason: isProvablyNonNullable(operandType)
              ? 'equivalent: operand has non-nullable type '
                  '${operandType!.getDisplayString()}, so the ! '
                  'assertion can never fail and removing it changes '
                  'nothing'
              : null,
        );
      }
    } else if (node is CascadeExpression) {
      _callRemovalMutants(node, chain, addMutant, source);
    }

    for (final child in node.childEntities.whereType<AstNode>()) {
      visit(child, chain);
    }
  }

  visit(unit, const []);
  return _deduplicateEdits(mutants);
}

typedef _AddMutant = void Function({
  required String mutatorName,
  required String original,
  required String replacement,
  required int offset,
  required int length,
  required AstNode mutatedNode,
  bool expressionSite,
  String? equivalentReason,
  bool typeChangingOperand,
  AstNode? pathNode,
  List<AstNode>? pathChain,
});

/// Generation-level deduplication on the actual edit (offset,
/// length, replacement): two mutators can propose the
/// byte-identical program change — `return x ?? 0;` yields
/// `ReturnValue` -> `0` and `NullCoalesce` keep-right over the
/// same span — and one edit must be one mutant, or the same
/// verdict ends up weighted twice under two ids. The first
/// proposer's mutant is kept, *including its id*; the routing
/// metadata of every proposer is merged into it (see
/// [Mutant.withMergedRouting]): a `typeChangingOperand`
/// restriction or an equivalence proof contributed by any
/// proposer describes the edit as a whole, so dropping the
/// duplicate mutant must not drop its restrictions.
List<Mutant> _deduplicateEdits(List<Mutant> mutants) {
  final indexByEdit = <(int, int, String), int>{};
  final deduped = <Mutant>[];
  for (final mutant in mutants) {
    final key =
        (mutant.offset, mutant.offset + mutant.length, mutant.replacement);
    final existing = indexByEdit[key];
    if (existing == null) {
      indexByEdit[key] = deduped.length;
      deduped.add(mutant);
    } else {
      deduped[existing] = deduped[existing].withMergedRouting(mutant);
    }
  }
  return deduped;
}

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

/// Whether resolved types *prove* [type] can never hold null:
/// a non-nullable suffix on a type that is not dynamic/void/Null,
/// with `FutureOr` and type parameters unwrapped to the type whose
/// nullability decides theirs. Anything unprovable (dynamic, a
/// type parameter with a nullable bound, an unresolved type)
/// returns false — equivalence claims must be certain, because a
/// wrong one would hide a killable mutant as `Ignored`.
///
/// Extension types are the subtle case: `extension type E(int? v)`
/// carries no `?` suffix, yet `E(null)` wraps null and behaves
/// nullably at runtime (`?.` short-circuits, `??` falls through,
/// `!` throws). An extension type is therefore only as
/// non-nullable as its *representation* type, with the use's type
/// arguments substituted for the extension type's parameters —
/// and a type parameter bounded by such an extension type
/// (`T extends E`) inherits the answer through its bound.
bool isProvablyNonNullable(DartType? type) =>
    _isProvablyNonNullable(type, const {});

bool _isProvablyNonNullable(
    DartType? type, Map<TypeParameterElement, DartType> substitution) {
  if (type == null) return false;
  if (type is DynamicType ||
      type is VoidType ||
      type is InvalidType ||
      type.isDartCoreNull) {
    return false;
  }
  if (type.nullabilitySuffix != NullabilitySuffix.none) return false;
  final futureOrArgument = _futureOrValueType(type);
  if (futureOrArgument != null) {
    return _isProvablyNonNullable(futureOrArgument, substitution);
  }
  if (type is TypeParameterType) {
    final substituted = substitution[type.element];
    if (substituted != null) {
      // The substituted type is written in the caller's scope, so
      // its own type parameters are not the extension type's.
      return _isProvablyNonNullable(substituted, const {});
    }
    return _isProvablyNonNullable(type.bound, substitution);
  }
  final element = type.element;
  if (type is InterfaceType && element is ExtensionTypeElement) {
    return _isProvablyNonNullable(element.representation.type,
        _extensionSubstitution(type, element));
  }
  return true;
}

/// The substitution of an extension type use's type arguments for
/// the extension type element's own type parameters, used when
/// recursing into the representation type (which is written in
/// terms of the element's parameters).
Map<TypeParameterElement, DartType> _extensionSubstitution(
    InterfaceType type, ExtensionTypeElement element) {
  return {
    for (var i = 0; i < element.typeParameters.length; i++)
      if (i < type.typeArguments.length)
        element.typeParameters[i]: type.typeArguments[i],
  };
}

/// The value type `T` when [type] is `FutureOr<T>`, else null.
/// (The analyzer represents `FutureOr` as an [InterfaceType] over
/// the dart:async `FutureOr` element; there is no public
/// `FutureOrType` class.)
DartType? _futureOrValueType(DartType type) {
  if (type.isDartAsyncFutureOr &&
      type is InterfaceType &&
      type.typeArguments.isNotEmpty) {
    return type.typeArguments.first;
  }
  return null;
}

/// Whether resolved types prove [type] admits null as a value:
/// a `?` suffix, `dynamic`, the Null type itself, or a
/// `FutureOr`/type parameter whose deciding type admits it. An
/// extension type admits null exactly when its representation
/// type does (see [isProvablyNonNullable]).
bool typeAdmitsNull(DartType? type) => _typeAdmitsNull(type, const {});

bool _typeAdmitsNull(
    DartType? type, Map<TypeParameterElement, DartType> substitution) {
  if (type == null) return false;
  if (type is DynamicType || type.isDartCoreNull) return true;
  if (type.nullabilitySuffix == NullabilitySuffix.question) return true;
  final futureOrArgument = _futureOrValueType(type);
  if (futureOrArgument != null) {
    return _typeAdmitsNull(futureOrArgument, substitution);
  }
  if (type is TypeParameterType) {
    final substituted = substitution[type.element];
    if (substituted != null) return _typeAdmitsNull(substituted, const {});
    return _typeAdmitsNull(type.bound, substitution);
  }
  final element = type.element;
  if (type is InterfaceType && element is ExtensionTypeElement) {
    return _typeAdmitsNull(element.representation.type,
        _extensionSubstitution(type, element));
  }
  return false;
}

/// `NullAwareAccess` (batch 11): `a?.b` -> `a.b`, `a?.b()` ->
/// `a.b()`, `a?[i]` -> `a[i]` — the null-aware operator token is
/// replaced by the plain one (or deleted, for the index form).
/// Purely syntactic, so it fires on both generation paths; on the
/// resolved path a provably non-nullable receiver makes the mutant
/// provably equivalent (`?.` can never short-circuit), and it is
/// marked as such instead of being executed.
void _nullAwareAccessMutant({
  required Expression? target,
  required Token operator,
  required String replacement,
  required AstNode mutatedNode,
  required _AddMutant addMutant,
}) {
  final receiverType = target?.staticType;
  addMutant(
    mutatorName: 'NullAwareAccess',
    original: operator.lexeme,
    replacement: replacement,
    offset: operator.offset,
    length: operator.length,
    mutatedNode: mutatedNode,
    equivalentReason: isProvablyNonNullable(receiverType)
        ? 'equivalent: receiver has non-nullable type '
            '${receiverType!.getDisplayString()}, so ?. can never '
            'short-circuit and behaves exactly like the plain access'
        : null,
  );
}

/// `NullCoalesce` (batch 11): `a ?? b` -> `a` and `a ?? b` -> `b`,
/// one mutant per kept side, spanning the whole expression. When
/// the left operand's static type is provably non-nullable, the
/// keep-left mutant is provably equivalent (`a ?? b` is then just
/// `a`) and is marked as such — but only when the kept operand's
/// static type is also *identical* to the whole expression's
/// static type: `(1 ?? 2.5)` has type `num` while the kept `1`
/// has type `int`, and member lookup on the result (extension
/// resolution) dispatches on that static type, so a test can
/// distinguish the two even though the right operand is dead.
/// The keep-right mutant is *never* equivalence-skipped: with a
/// non-nullable `a` the original still evaluates to `a`, so
/// keeping only `b` is a genuine, killable change (e.g. `x ?? 3`
/// -> `3` dies to any test with `x != 3`).
///
/// Either mutant is flagged [Mutant.typeChangingOperand] —
/// judged by the classic path only — when its kept operand may
/// not keep its type as a standalone replacement (see
/// [_isTypeChangingOperand]): schemata and weak probing would
/// observe it through the original expression's type rather
/// than the operand's. The same flag covers a swap whose
/// *discarded* operand may change observable state (see
/// [_discardedOperandIsSideEffectFree]): in those modes the
/// original expression is evaluated as well (as the schemata
/// conditional's other branch, or as the probe's comparison),
/// so a state change the classic replacement drops would still
/// happen there — and can change what the kept operand reads.
void _nullCoalesceMutants(
    BinaryExpression node, _AddMutant addMutant, String source) {
  final leftType = node.leftOperand.staticType;
  final wholeType = node.staticType;
  final leftNonNullable = isProvablyNonNullable(leftType);
  final whole = source.substring(node.offset, node.end);
  addMutant(
    mutatorName: 'NullCoalesce',
    original: whole,
    replacement:
        source.substring(node.leftOperand.offset, node.leftOperand.end),
    offset: node.offset,
    length: node.length,
    mutatedNode: node,
    equivalentReason: leftNonNullable && _sameStaticType(wholeType, leftType)
        ? 'equivalent: left operand has non-nullable type '
            '${leftType!.getDisplayString()}, identical to the '
            'static type of the whole ?? expression, so ?? never '
            'evaluates its right operand and the expression is '
            'just the left operand'
        : null,
    typeChangingOperand:
        _isTypeChangingOperand(wholeType, node.leftOperand) ||
            !_discardedOperandIsSideEffectFree(node.rightOperand),
  );
  addMutant(
    mutatorName: 'NullCoalesce',
    original: whole,
    replacement:
        source.substring(node.rightOperand.offset, node.rightOperand.end),
    offset: node.offset,
    length: node.length,
    mutatedNode: node,
    typeChangingOperand:
        _isTypeChangingOperand(wholeType, node.rightOperand) ||
            !_discardedOperandIsSideEffectFree(node.leftOperand),
  );
}

/// Whether replacing the whole `??` expression by [operand] can
/// change the static type the surrounding code sees, so the swap
/// must be judged by the classic path only (see
/// [Mutant.typeChangingOperand]).
///
/// The rule is a whitelist, not an enumeration of dangerous
/// shapes. Contextual typing flows into composite operands from
/// the `??` itself — `(1.0 ?? (flag ? 2 : 3))` types its
/// conditional `double` because the other operand is `double`,
/// one level below the literals a shape enumeration can see —
/// so for any operand whose type is computed from its parts or
/// from its context, comparing static types inside the original
/// AST cannot prove the standalone replacement keeps that type.
/// Only operands whose type is intrinsic — fixed by the
/// declaration they denote, not by the expression around them —
/// are provably safe: an identifier, a member access, an
/// invocation, an index, `this` or `super`, under any
/// parentheses (parentheses are transparent to typing). For
/// those, static-type identity with the whole expression (the
/// first check) settles the question.
///
/// Two of the safe shapes carry a further condition, because
/// generic instantiation is context-driven even for them:
///
/// - An invocation whose type arguments were *inferred* can
///   have received them from the `??` context: in
///   `(xs ?? one(1))` with `List<num>? xs` and
///   `List<T> one<T>(T x)`, the fallback infers `T = num` from
///   the left operand, while the standalone replacement
///   `one(1)` infers `T = int` from its argument — the two
///   dispatch member lookups differently. Type arguments
///   spelled in the source fix the instantiation, and a
///   non-generic callee has none to infer; both stay eligible
///   (see [_infersTypeArguments]).
/// - An identifier or member access denoting a generic
///   function or method is a tear-off, and instantiating a
///   generic function is likewise driven by the context it is
///   used in (see [_declaresTypeParameters]). Variables,
///   getters and non-generic functions/methods stay eligible.
///
/// Everything else is flagged: all literals (their types are
/// context-sensitive — an integer literal the `??` coerced to
/// `double` is an `int` again standalone, a collection literal
/// re-infers without the `??`'s combined type), conditionals,
/// binary expressions, cascades, awaits, casts, prefix/postfix
/// expressions, function literals — and anything unresolved
/// (syntactic generation proves no type identity at all, so it
/// always flags).
bool _isTypeChangingOperand(DartType? wholeType, Expression operand) {
  if (!_sameStaticType(wholeType, operand.staticType)) return true;
  final unwrapped = _unwrapParentheses(operand);
  if (unwrapped is Identifier) {
    return _declaresTypeParameters(unwrapped.element);
  }
  if (unwrapped is PropertyAccess) {
    return _declaresTypeParameters(unwrapped.propertyName.element);
  }
  if (unwrapped is InvocationExpression) {
    return _infersTypeArguments(unwrapped);
  }
  return unwrapped is! IndexExpression &&
      unwrapped is! ThisExpression &&
      unwrapped is! SuperExpression;
}

/// Whether [element] declares its own type parameters — a
/// generic function or method (top-level, local, instance or
/// extension). When such an element is referenced as a value
/// (a tear-off), the context it is used in drives its
/// instantiation: inside a `??` operand the combined type can
/// fix the type arguments, while the standalone replacement is
/// instantiated from whatever context the `??` itself sat in,
/// so the type the operand has inside the original expression
/// proves nothing about the replacement. (A tear-off the
/// analyzer instantiates at the site is wrapped in a
/// FunctionReference node, which is not a whitelisted shape and
/// is flagged by shape alone; a plain identifier or member
/// tear-off is what reaches this check.) Variables, getters,
/// setters and non-generic functions/methods declare no type
/// parameters and stay eligible.
bool _declaresTypeParameters(Element? element) =>
    element is ExecutableElement && element.typeParameters.isNotEmpty;

/// Whether [invocation] can have received its type arguments
/// by inference from its context — the `??`'s combined type
/// included — rather than from the source. Type arguments
/// spelled in the source settle the question. Otherwise the
/// invocation is inference-driven when the resolved AST records
/// actual type arguments for it (they were inferred, there
/// being none spelled): that covers generic functions and
/// methods directly, and calls through a value of generic
/// function type, whose element declares no type parameters of
/// its own.
///
/// Only the invocation at the operand's root is asked. A
/// callee-producing subexpression — `make(1)` in `make(1)()` —
/// is inferred from its own structure: its position as the
/// outer call's function is the same inside the `??` and in
/// the standalone replacement, so the `??` context cannot have
/// steered its inference. Recursing into it would flag
/// operands whose root call is not generic at all: with
/// `int Function() make<T>(T value)`, the inner `make(1)`
/// infers `T = int`, but the outer call's result is `int` for
/// every `T`, so nothing about the operand's type came from
/// the context.
bool _infersTypeArguments(InvocationExpression invocation) {
  if (invocation.typeArguments != null) return false;
  final inferred = invocation.typeArgumentTypes;
  if (inferred != null && inferred.isNotEmpty) return true;
  if (invocation is MethodInvocation) {
    return _declaresTypeParameters(invocation.methodName.element);
  }
  if (invocation is FunctionExpressionInvocation) {
    final function = _unwrapParentheses(invocation.function);
    if (function is Identifier) {
      return _declaresTypeParameters(function.element);
    }
    if (function is PropertyAccess) {
      return _declaresTypeParameters(function.propertyName.element);
    }
  }
  return false;
}

/// [expression] with any parentheses around it removed:
/// parentheses are transparent to typing and evaluation, so
/// checks about an operand's shape look through them
/// (`(1.0 ?? (2))` coerces the parenthesised `2` exactly like a
/// bare one).
Expression _unwrapParentheses(Expression expression) {
  var current = expression;
  while (current is ParenthesizedExpression) {
    current = current.expression;
  }
  return current;
}

/// Whether resolved types prove [a] and [b] are the very same
/// static type. Unknown types (syntactic generation) prove
/// nothing, so this is false when either side is unresolved.
bool _sameStaticType(DartType? a, DartType? b) =>
    a != null && b != null && a == b;

/// `StatementRemoval` (batch 11): deletes an expression statement
/// whose expression is an invocation — a side-effect call made for
/// its effect, optionally awaited (`foo();`, `x.bar();`,
/// `await foo();`). Only statements directly inside a block are
/// removed: deleting the unbraced body of an `if`/`while` would
/// silently re-bind the following statement as that body, and
/// deleting a declaration, a return, or an assignment statement is
/// a different mutation family (assignments are `AssignmentExpression`,
/// never an invocation, so they are excluded by construction).
/// The span is the whole statement, semicolon included; the mutant
/// is a statement site, not an expression site, so schemata and
/// probes never see it and the classic path judges it.
void _statementRemovalMutant(ExpressionStatement node,
    List<AstNode> ancestors, _AddMutant addMutant, String source) {
  if (ancestors.isEmpty || ancestors.last is! Block) return;
  final expression = node.expression;
  final isCall = expression is MethodInvocation ||
      expression is FunctionExpressionInvocation ||
      (expression is AwaitExpression &&
          (expression.expression is MethodInvocation ||
              expression.expression is FunctionExpressionInvocation));
  if (!isCall) return;
  addMutant(
    mutatorName: 'StatementRemoval',
    original: source.substring(node.offset, node.end),
    replacement: '',
    offset: node.offset,
    length: node.length,
    mutatedNode: node,
    expressionSite: false,
  );
}

/// `CallRemoval` (batch 11): deletes one invocation section of a
/// cascade (`x..foo()..bar()` -> `x..bar()`), span including the
/// leading `..`. A cascade evaluates to its target whatever its
/// sections return, so dropping a void-style section keeps the
/// expression's type and shape — the Dart analogue of dropping a
/// call. Like [StatementRemoval] this is not an expression site:
/// the classic path judges it.
///
/// Two sections need care:
/// - The id's AST path reaches the *section*, not the cascade:
///   two identical sections of one cascade
///   (`..step()..reset()..step()`) share the cascade's path, the
///   original text and the replacement, so keying the id on the
///   cascade would give both removals a single id — one verdict
///   cache entry and one accept-list entry for two different
///   edits.
/// - The first section of a null-shorting cascade
///   (`x?..a()..b()`) is never removed: its `?..` guards *every*
///   section, so deleting it would drop the guard for the rest
///   (the remainder would run on a null target, or stop
///   compiling). Later sections are safe — the guard stays on
///   whichever section becomes first.
void _callRemovalMutants(CascadeExpression node, List<AstNode> chain,
    _AddMutant addMutant, String source) {
  for (final section in node.cascadeSections) {
    if (section is! MethodInvocation) continue;
    if (node.isNullAware &&
        identical(section, node.cascadeSections.first)) {
      continue;
    }
    addMutant(
      mutatorName: 'CallRemoval',
      original: source.substring(section.offset, section.end),
      replacement: '',
      offset: section.offset,
      length: section.length,
      mutatedNode: node,
      expressionSite: false,
      pathNode: section,
      pathChain: [...chain, section],
    );
  }
}

/// `ReturnValue` (batch 11, resolved generation only): replaces
/// the expression of `return <expr>;` with a constant the declared
/// return type admits — `null` (nullable types only), `0`, `''`,
/// `true`, `false`, or an empty collection literal — one mutant
/// per (return site, constant). The enclosing function's *declared*
/// return type drives the choice (async functions unwrap their
/// `Future`/`FutureOr`), so most proposals compile; the pre-run
/// compile check remains the net for the rest. Returns belonging
/// to closures or constructors, and returns of a boolean literal
/// (the `BooleanLiteral` mutator already flips those), produce
/// nothing, as do constants the expression already is.
void _returnValueMutants(
    ReturnStatement node, _AddMutant addMutant, String source) {
  final expression = node.expression;
  if (expression == null || expression is BooleanLiteral) return;
  // The return belongs to the nearest enclosing function. Every
  // declaration wraps its body in a FunctionExpression, so that
  // node is met first when walking up: it stands for its declaring
  // FunctionDeclaration/MethodDeclaration — unless its parent is
  // something else, in which case it is a genuine closure and the
  // return is out of scope (as are constructors' returns).
  ExecutableElement? element;
  FunctionBody? body;
  AstNode? current = node.parent;
  while (current != null) {
    if (current is FunctionExpression) {
      final parent = current.parent;
      if (parent is FunctionDeclaration) {
        element = parent.declaredFragment?.element;
        body = current.body;
      } else if (parent is MethodDeclaration) {
        element = parent.declaredFragment?.element;
        body = current.body;
      } else {
        return; // a closure's return
      }
      break;
    }
    // Getters (and setters) attach their body directly to the
    // declaration, with no FunctionExpression in between.
    if (current is MethodDeclaration) {
      element = current.declaredFragment?.element;
      body = current.body;
      break;
    }
    if (current is FunctionDeclaration) {
      element = current.declaredFragment?.element;
      body = current.functionExpression.body;
      break;
    }
    if (current is ConstructorDeclaration) return;
    current = current.parent;
  }
  if (element == null || body == null) return; // syntactic: no types
  final effective =
      _effectiveReturnType(element.returnType, body.isAsynchronous);
  final constants = _returnValueConstants(effective);
  if (constants.isEmpty) return;
  final original = source.substring(expression.offset, expression.end);
  for (final constant in constants) {
    if (constant == original) continue; // already that constant
    // Also a no-op when the expression already *is* the constant
    // under a different spelling (`return "";` vs the `''`
    // constant): comparing source text alone would emit a mutant
    // that only changes the quote style. The check is narrow by
    // design — see [_isNoOpReplacement].
    if (_isNoOpReplacement(expression, constant, effective)) continue;
    addMutant(
      mutatorName: 'ReturnValue',
      original: original,
      replacement: constant,
      offset: expression.offset,
      length: expression.length,
      mutatedNode: expression,
    );
  }
}

/// The type a returned expression must satisfy: the declared
/// [returnType], with an async function's `Future`/`FutureOr`
/// unwrapped to its value type.
DartType _effectiveReturnType(DartType returnType, bool isAsync) {
  var effective = returnType;
  if (isAsync) {
    final futureOrArgument = _futureOrValueType(effective);
    if (futureOrArgument != null) {
      effective = futureOrArgument;
    } else if (effective.isDartAsyncFuture &&
        effective is InterfaceType &&
        effective.typeArguments.isNotEmpty) {
      effective = effective.typeArguments.first;
    }
  }
  return effective;
}

/// The constants a `return` of the effective type [effective]
/// (see [_effectiveReturnType]) may be replaced with (see
/// [_returnValueMutants]). The set is deliberately minimal — one
/// representative constant per admitted kind.
List<String> _returnValueConstants(DartType effective) {
  final constants = <String>[];
  if (_returnAdmitsNullConstant(effective)) constants.add('null');
  // A type parameter admits no concrete constant in general.
  if (effective is TypeParameterType) return constants;
  if (effective.isDartCoreInt ||
      effective.isDartCoreDouble ||
      effective.isDartCoreNum) {
    constants.add('0');
  } else if (effective.isDartCoreString) {
    constants.add("''");
  } else if (effective.isDartCoreBool) {
    constants.addAll(const ['true', 'false']);
  } else if (effective.isDartCoreList || effective.isDartCoreIterable) {
    constants.add('[]');
  } else if (effective.isDartCoreSet || effective.isDartCoreMap) {
    constants.add('{}');
  }
  return constants;
}

/// Whether the literal `null` may replace a returned expression
/// of [type]: null must be *assignable* to the type. That is a
/// property of the type as written — its own `?` suffix, or
/// `dynamic` — checked *before* any `FutureOr` unwrapping:
/// `FutureOr<int>?` admits null through its own suffix, while a
/// bare `FutureOr<T>` admits it exactly when `T` does. It is
/// deliberately NOT the runtime question [typeAdmitsNull]
/// answers ("can a value of this type be null?"): an extension
/// type over a nullable representation (`extension type
/// E(int? v)`) admits null *values* (`E(null)` wraps null), yet
/// the literal `null` is not assignable to `E`, so proposing
/// `return null;` there would only manufacture a CompileError
/// mutant. Extension types therefore follow their suffix only:
/// `E` no, `E?` yes.
///
/// A bare type parameter never qualifies either —
/// `T identity<T>(T x) => x` has the implicit bound `Object?`, yet
/// `T` may be instantiated with `int`, to which null is not
/// assignable; a nullable bound permits a nullable type argument,
/// it does not make null assignable to all of them. `T?` does
/// qualify: its values are `T` values or null whatever `T` is.
bool _returnAdmitsNullConstant(DartType type) {
  // The type as written decides first: its own `?` suffix (or
  // dynamic / Null) makes the literal assignable, whatever the
  // type is built from.
  if (type is DynamicType || type.isDartCoreNull) return true;
  if (type.nullabilitySuffix == NullabilitySuffix.question) {
    return true;
  }
  // A bare type parameter never qualifies (see above); `T?` was
  // settled by the suffix check.
  if (type is TypeParameterType) return false;
  // A bare FutureOr<T> admits null exactly when T does.
  final futureOrArgument = _futureOrValueType(type);
  if (futureOrArgument != null) {
    return _returnAdmitsNullConstant(futureOrArgument);
  }
  return false;
}

/// Whether replacing [expression] by the `ReturnValue`
/// [constant] cannot change the program's behaviour, making the
/// mutant a no-op. [effectiveType] is the return's effective type
/// (see [_effectiveReturnType]). The check is deliberately
/// narrow — a wrong suppression hides a killable mutant:
///
/// - numbers: the literal values must be equal *and* the kinds
///   must agree (an int literal for the `0` constant). The one
///   cross-kind case is a double literal replaced by `0`, and
///   only when the declared return type is exactly `double`: the
///   int constant is then coerced back to the very same double.
///   Under `num` the swap is observable — `0.0` -> `0` flips
///   `f() is int` from false to true.
/// - empty collections: only an empty, non-const collection
///   literal with no explicit type arguments is interchangeable
///   with the bare `[]` / `{}` constant. A const literal is
///   canonicalised and unmodifiable (`const <int>[]` rejects
///   `add`; the bare replacement accepts it), and explicit type
///   arguments pin the literal's type where the bare constant
///   would re-infer it from context.
/// - strings compare by value, so quote style and escapes do not
///   matter (`return "";` gets no `''` mutant).
bool _isNoOpReplacement(
    Expression expression, String constant, DartType effectiveType) {
  switch (constant) {
    case '0':
      if (expression is IntegerLiteral) return expression.value == 0;
      if (expression is DoubleLiteral) {
        return expression.value == 0 && effectiveType.isDartCoreDouble;
      }
      return false;
    case '[]':
      return expression is ListLiteral &&
          expression.elements.isEmpty &&
          expression.constKeyword == null &&
          expression.typeArguments == null;
    case '{}':
      return expression is SetOrMapLiteral &&
          expression.elements.isEmpty &&
          expression.constKeyword == null &&
          expression.typeArguments == null;
    case "''":
      return expression is StringLiteral && expression.stringValue == '';
    case 'null':
      return expression is NullLiteral;
    default:
      return false;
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
        node is FormalParameterDefaultClause ||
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

/// Whether discarding [operand] — the operand a `NullCoalesce`
/// swap drops — cannot change observable state, so judging the
/// swap through schemata or a weak probe stays faithful to the
/// classic mutant. In those modes the original expression is
/// evaluated too (as the schemata conditional's other branch,
/// or as the probe's comparison value), so a discarded operand
/// that mutates state runs there but not in the classic
/// replacement, and the state it leaves behind can change what
/// the kept operand reads. In `(probe(xs = <int>[1]) ?? xs)`
/// the discarded left operand reassigns `xs` itself; a probe
/// that evaluates the left operand first then reads the
/// reassigned `xs`, where the classic keep-right mutant — the
/// assignment gone — reads the value `xs` had before it.
///
/// The test is [isSideEffectFreeOperand] plus a scan for the
/// state-changing constructs that predicate admits: it accepts
/// prefix expressions wholesale, including `++`/`--`, which do
/// change state. (The predicate itself is unchanged: it also
/// drives probe eligibility for ordinary binary-expression
/// sites, whose purity notion this check does not revisit —
/// the scan below is the conservative extension routing needs.)
bool _discardedOperandIsSideEffectFree(Expression operand) {
  if (!isSideEffectFreeOperand(operand)) return false;
  var pure = true;
  void visit(AstNode node) {
    if (node is AssignmentExpression ||
        node is PostfixExpression ||
        (node is PrefixExpression &&
            (node.operator.type == TokenType.PLUS_PLUS ||
                node.operator.type == TokenType.MINUS_MINUS))) {
      pure = false;
    }
    for (final child in node.childEntities.whereType<AstNode>()) {
      visit(child);
    }
  }

  visit(operand);
  return pure;
}

class _Scope {
  _Scope(this.scopePath, this.functionName, this.functionNode);
  final String scopePath;
  final String functionName;
  final AstNode functionNode;
}

/// Finds the enclosing scope for the innermost node in [chain]
/// (chain ends at the mutated node). The innermost function /
/// method / constructor declaration provides the function node
/// (hash, source, AST-path root); the scope path names *every*
/// enclosing declaration from the outside in — type declarations
/// (class, mixin, enum, extension, extension type) and outer
/// functions alike. Naming only the innermost type and function
/// would collide, and a collision means two different edits
/// sharing one mutant id (one verdict-cache / accept-list
/// entry): two extension types in one file can declare
/// same-named methods, and two outer functions can declare
/// same-named local functions. For the common shapes the chain
/// is exactly what it always was — `file::Type::method`,
/// `file::function` — so existing ids are unchanged.
_Scope? _enclosingScope(List<AstNode> chain, String filePath) {
  AstNode? functionNode;
  String? functionName;
  for (final node in chain.reversed) {
    if (node is MethodDeclaration) {
      functionNode = node;
      functionName = node.name.lexeme;
      break;
    } else if (node is FunctionDeclaration) {
      functionNode = node;
      functionName = node.name.lexeme;
      break;
    } else if (node is ConstructorDeclaration) {
      functionNode = node;
      functionName = node.name?.lexeme ?? '<constructor>';
      break;
    }
  }
  if (functionNode == null || functionName == null) return null;
  final segments = <String>[];
  for (final node in chain) {
    if (identical(node, functionNode)) {
      segments.add(functionName);
      break;
    }
    final segment = _scopeSegmentName(node);
    if (segment != null) segments.add(segment);
  }
  final parts = [filePath, ...segments];
  return _Scope(parts.join('::'), functionName, functionNode);
}

/// The scope-path segment contributed by an enclosing named
/// declaration (see [_enclosingScope]): a type declaration's name
/// or an outer function's name. Anything else contributes no
/// segment, as does an unnamed extension.
String? _scopeSegmentName(AstNode node) => switch (node) {
      MethodDeclaration(:final name) => name.lexeme,
      FunctionDeclaration(:final name) => name.lexeme,
      ConstructorDeclaration(:final name) =>
        name?.lexeme ?? '<constructor>',
      _ => _typeDeclarationName(node),
    };

/// The declared name of a class-like declaration node. Analyzer 13
/// removed the common `NamedCompilationUnitMember` interface: class,
/// enum and extension type declarations expose their name via
/// `namePart.typeName`, mixins keep a plain `name` token, and
/// extensions keep a nullable `name` token (an unnamed extension
/// contributes no scope segment, as before).
String? _typeDeclarationName(AstNode node) => switch (node) {
      ClassDeclaration(:final namePart) => namePart.typeName.lexeme,
      MixinDeclaration(:final name) => name.lexeme,
      EnumDeclaration(:final namePart) => namePart.typeName.lexeme,
      ExtensionDeclaration(:final name) => name?.lexeme,
      ExtensionTypeDeclaration(:final namePart) =>
        namePart.typeName.lexeme,
      _ => null,
    };

/// AST node class renames across analyzer versions, mapped back to
/// the names used when mutant ids were first defined (analyzer 7.7).
/// Mutant ids embed AST class names (see [_astPath]); without this
/// normalization, an analyzer upgrade would silently change the ids
/// — and invalidate every cached verdict — for mutants located
/// under a renamed node, even though the source did not change.
///
/// - `NamedExpression` (a named argument, or a named record field)
///   was split into `NamedArgument` and `RecordLiteralNamedField`
///   in analyzer 13. Both wrap exactly one expression at the same
///   child position as the node they replace, so the rename is
///   purely nominal.
///
/// Keys and values are *implementation* class names: [_astPath] is
/// built from `runtimeType`, which reports e.g. `BinaryExpressionImpl`.
const _astNodeNameAliases = <String, String>{
  'NamedArgumentImpl': 'NamedExpressionImpl',
  'RecordLiteralNamedFieldImpl': 'NamedExpressionImpl',
};

String _astNodeName(AstNode node) {
  final name = node.runtimeType.toString();
  return _astNodeNameAliases[name] ?? name;
}

/// Structural path from [functionNode] down to [target].
///
/// Built from the ancestor [chain]: each step after the function node is
/// `<runtimeType>[<index among parent's AST-node children>]`. No offsets,
/// lines or columns, so adding blank lines/comments *above* the function
/// does not change it.
///
/// Two analyzer-13 AST restructurings are normalized away so paths —
/// and therefore mutant ids — match the analyzer 7.7 forms (verified
/// against a 7.7.1 baseline in doc/verification.md):
///
/// - A named argument / named record field: in 7.7 the wrapper
///   (`NamedExpression`) had two AST children, the name label and the
///   value expression, so the value sat at index 1. In 13 the name
///   is a plain token, leaving the value at index 0. The value's
///   index is biased back by +1.
/// - A parameter default value: in 7.7 the chain was
///   `DefaultFormalParameter` (children: the parameter node, then
///   the default value). In 13 it is
///   `RegularFormalParameter` / `FormalParameterDefaultClause` /
///   value. The pair is collapsed into the single
///   `DefaultFormalParameter` segment (keeping the parameter's index
///   within the parameter list) and the value's index is biased by
///   +1, matching its old slot after the parameter node.
String _astPath(AstNode functionNode, AstNode target, List<AstNode> chain) {
  final start = chain.lastIndexWhere((n) => identical(n, functionNode));
  final names = <String>[_astNodeName(functionNode)];
  final indexes = <int>[-1]; // the function node itself carries no index
  var indexBias = 0;
  for (var i = start + 1; i < chain.length; i++) {
    final node = chain[i];
    final parent = chain[i - 1];
    if (node is FormalParameterDefaultClause) {
      names[names.length - 1] = 'DefaultFormalParameterImpl';
      indexBias = 1;
      continue;
    }
    final siblings = parent.childEntities.whereType<AstNode>().toList();
    var index = -1;
    for (var j = 0; j < siblings.length; j++) {
      if (identical(siblings[j], node)) {
        index = j;
        break;
      }
    }
    names.add(_astNodeName(node));
    indexes.add(index + indexBias);
    indexBias = node is NamedArgument || node is RecordLiteralNamedField
        ? 1
        : 0;
  }
  return [
    for (var i = 0; i < names.length; i++)
      i == 0 ? names[i] : '${names[i]}[${indexes[i]}]',
  ].join('/');
}
