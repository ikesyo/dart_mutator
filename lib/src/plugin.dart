import 'package:analyzer/dart/ast/ast.dart';

import 'mutant.dart';

/// Batch 5, part 1: custom mutators via *library composition*.
///
/// Dart has no supported dynamic code loading (mirrors is VM-only
/// and deprecated; FFI exposes a C-shaped ABI), so the stock
/// `dart_mutator` executable cannot load mutator plugins at runtime.
/// Instead, the CLI's run logic is a library function
/// ([runDartMutator] in `cli.dart`): a user writes their own small
/// `main()` that imports `package:dart_mutator` plus their plugin
/// packages and passes plugin instances in. The composition happens
/// at compile time, with full type safety — the same model
/// build_runner uses for builders.
///
/// A plugin only ever *proposes* source-span replacements. The core
/// validates every proposal and turns it into a full [Mutant] with
/// the standard position-independent identity, enclosing-function
/// hash and AST path (see `mutantsFromProposals` in
/// `generator.dart`), so plugin mutants flow through the whole
/// existing pipeline — pre-run compile check, test-file selection,
/// cache, reporters — unchanged.

/// One replacement proposed by a [MutatorPlugin]: replace the source
/// span [offset]..[end] of the file being generated for with
/// [replacement]. [mutatorName] names the kind of mutation; it is
/// stored namespaced as `<plugin name>:<mutatorName>` so plugin
/// mutants are identifiable in reports and the cache, and built-in
/// mutant ids are untouched.
class MutatorProposal {
  const MutatorProposal({
    required this.offset,
    required this.end,
    required this.replacement,
    required this.mutatorName,
  });

  /// Start offset (inclusive) of the span, in the file's source.
  final int offset;

  /// End offset (exclusive) of the span.
  final int end;

  /// Text to replace the span with.
  final String replacement;

  /// The plugin's name for this kind of mutation (e.g.
  /// `IntegerLiteralIncrement`).
  final String mutatorName;
}

/// Everything a [MutatorPlugin] is given about one lib file. This is
/// deliberately the whole surface: plugins do not see runner,
/// cache or process internals in v1.
class MutatorContext {
  const MutatorContext({
    required this.file,
    required this.source,
    required this.unit,
    required this.resolved,
    required this.packageName,
  });

  /// Target-package-relative path of the file (e.g.
  /// `lib/pricing.dart`).
  final String file;

  /// The file's full source text. Proposal offsets index into this.
  final String source;

  /// The file's compilation unit: the *resolved* unit when the
  /// target could be resolved (expression `staticType`s available),
  /// otherwise a syntactic parse of [source].
  final CompilationUnit unit;

  /// Whether [unit] is a resolved unit (see [unit]).
  final bool resolved;

  /// The target package's name (from its `pubspec.yaml`), or null
  /// when it could not be read.
  final String? packageName;
}

/// A custom-mutator plugin. Implementations propose replacements
/// for one file at a time; see the library comment above for the
/// composition model, and `example_plugin/` in this repository for
/// a complete working example.
///
/// [name] should be a short identifier-like string (e.g.
/// `integer_literals`): it namespaces every mutator name the plugin
/// produces. A plugin whose [generate] throws is skipped for that
/// file (logged), never crashing the run.
abstract class MutatorPlugin {
  /// Namespace for this plugin's mutator names.
  String get name;

  /// Proposes replacements for the file described by [context].
  /// May return an empty list. Proposals are validated by the core:
  /// out-of-bounds spans, spans with no enclosing function/method,
  /// and duplicates of an existing mutant (same span and
  /// replacement) are skipped and counted, never fatal.
  List<MutatorProposal> generate(MutatorContext context);
}
