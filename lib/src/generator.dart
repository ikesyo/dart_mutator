import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';

import 'mutant.dart';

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

/// Generates mutants for [source] (the content of [filePath]).
///
/// [filePath] is used verbatim in scope paths, so callers pass the
/// target-package-relative path (e.g. `lib/pricing.dart`).
List<Mutant> generateMutants(String filePath, String source) {
  if (isGeneratedFile(filePath)) return const [];
  final result = parseString(content: source, path: filePath);
  if (result.errors.isNotEmpty) {
    // Still walk what parsed; a broken file yields whatever mutants parse.
  }
  final unit = result.unit;
  final lineInfo = result.lineInfo;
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
    }

    for (final child in node.childEntities.whereType<AstNode>()) {
      visit(child, chain);
    }
  }

  visit(unit, const []);
  return mutants;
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
