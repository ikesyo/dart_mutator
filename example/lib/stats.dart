/// Statistics / utility logic demonstrating the type-aware
/// `MethodExpression` mutators (batch 2): every function uses a member
/// of a dart:core type (num, String, Iterable, Map, DateTime), so the
/// typed mutators fire from the receiver's static type.
///
/// Deliberate gap: [magnitude] is only tested with positive inputs,
/// so the `abs()` removal mutant (`x.abs()` -> `x`) survives.
library;

/// Rounds to the nearest integer (round -> floor / round -> ceil
/// mutants are killed by the tests using .6 and .2 fractions).
int roundedTotal(double amount) {
  return amount.round();
}

/// Always rounds down (floor -> ceil is killed by the tests).
int floorTotal(double amount) {
  return amount.floor();
}

/// Absolute value. Only positive inputs are tested, so removing
/// `abs()` survives — the one deliberate typed survivor.
double magnitude(double x) {
  return x.abs();
}

/// Whether the list has any element (isNotEmpty -> isEmpty killed).
bool hasItems(List<int> xs) {
  return xs.isNotEmpty;
}

/// The first score (first -> last killed by a two-element list).
int firstScore(List<int> xs) {
  return xs.first;
}

/// Whether any element is positive (any -> every killed; the `>`
/// boundary mutant inside the closure is killed by a [0] input).
bool anyPositive(List<int> xs) {
  return xs.any((e) => e > 0);
}

/// Whether the settings map has key 'a'
/// (containsKey -> containsValue killed).
bool knowsKey(Map<String, String> settings) {
  return settings.containsKey('a');
}

/// Whether the settings map is empty (isEmpty -> isNotEmpty killed).
bool mapIsEmpty(Map<String, String> settings) {
  return settings.isEmpty;
}

/// Whether [now] is past [deadline] (isAfter -> isBefore killed).
bool isPast(DateTime now, DateTime deadline) {
  return now.isAfter(deadline);
}

/// Shifts [t] by [d] (add -> subtract killed).
DateTime shiftBy(DateTime t, Duration d) {
  return t.add(d);
}

/// Whether [s] starts with 'pre' (startsWith -> endsWith killed).
bool hasPrePrefix(String s) {
  return s.startsWith('pre');
}

/// Uppercases [s] (toUpperCase -> toLowerCase killed).
String shout(String s) {
  return s.toUpperCase();
}

/// Integer product. The syntactic `*` -> `/` mutant does not compile
/// (`a / b` is a double, returned as int), so the pre-run analyzer
/// check classifies it CompileError without a test run.
int productAsInt(int a, int b) {
  return a * b;
}

/// A user-defined class with members whose names collide with core
/// members. Its static type is not a core type, so NO typed mutant is
/// generated for its uses (verified by the tool's unit tests).
class Counter {
  int get first => 99;
  int round() => 7;
}

/// Uses [Counter]'s same-named members: 99 + 7 = 106. Only the
/// syntactic `+` -> `-` mutant exists here, and the test kills it.
int useCounter(Counter c) {
  return c.first + c.round();
}

/// A `dynamic` receiver: no typed mutant is generated for `d.first`.
dynamic dynFirst(dynamic d) {
  return d.first;
}
