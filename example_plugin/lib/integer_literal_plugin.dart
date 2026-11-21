import 'package:analyzer/dart/ast/ast.dart';
import 'package:dart_mutator/dart_mutator.dart';

/// Example [MutatorPlugin]: increments every integer literal inside
/// a function body by one (`5000` -> `5001`), mutator name
/// `IntegerLiteralIncrement` (stored by the core namespaced as
/// `integer_literals:IntegerLiteralIncrement`).
///
/// Literals in const contexts (const declarations, default parameter
/// values, annotations, ...) are excluded: incrementing a constant
/// usually just shifts the constant's meaning for every use, and
/// const sites cannot take part in schemata anyway. Literals outside
/// any function are not proposed either — the core would reject
/// them (its identity machinery needs an enclosing function), so
/// proposing them would only add noise.
///
/// This is deliberately a *demo* mutator: it shows the whole plugin
/// surface (walk the AST from [MutatorContext.unit], emit span
/// proposals) in one small file. A real plugin would typically use
/// the resolved unit's static types, like the core's own
/// `MethodExpression` mutator does.
class IntegerLiteralIncrementPlugin extends MutatorPlugin {
  @override
  String get name => 'integer_literals';

  @override
  List<MutatorProposal> generate(MutatorContext context) {
    final proposals = <MutatorProposal>[];

    void visit(AstNode node, {required bool inFunction, required bool inConst}) {
      final constHere = inConst || _startsConstContext(node);
      if (node is IntegerLiteral && inFunction && !constHere) {
        final value = node.value;
        if (value != null) {
          proposals.add(MutatorProposal(
            offset: node.offset,
            end: node.end,
            replacement: '${value + 1}',
            mutatorName: 'IntegerLiteralIncrement',
          ));
        }
      }
      final functionHere = inFunction ||
          node is FunctionDeclaration ||
          node is MethodDeclaration ||
          node is ConstructorDeclaration;
      for (final child in node.childEntities.whereType<AstNode>()) {
        visit(child, inFunction: functionHere, inConst: constHere);
      }
    }

    visit(context.unit, inFunction: false, inConst: false);
    return proposals;
  }
}

/// Whether [node] puts its subtree in a const context (mirrors the
/// core's own classification in `generator.dart`).
bool _startsConstContext(AstNode node) {
  if (node is Annotation ||
      node is FormalParameterDefaultClause ||
      node is Pattern ||
      node is EnumConstantDeclaration) {
    return true;
  }
  if (node is VariableDeclarationList && node.keyword?.lexeme == 'const') {
    return true;
  }
  if (node is InstanceCreationExpression && node.keyword?.lexeme == 'const') {
    return true;
  }
  if (node is TypedLiteral && node.constKeyword != null) {
    return true;
  }
  return false;
}
