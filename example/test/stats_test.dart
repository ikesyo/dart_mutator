import 'package:pricing_example/stats.dart';
import 'package:test/test.dart';

void main() {
  group('roundedTotal', () {
    test('rounds .6 up', () => expect(roundedTotal(10.6), 11));
    test('rounds .2 down', () => expect(roundedTotal(10.2), 10));
  });

  group('floorTotal', () {
    test('floors .9', () => expect(floorTotal(10.9), 10));
    test('floors .2', () => expect(floorTotal(10.2), 10));
  });

  group('magnitude', () {
    // NOTE: negative inputs are deliberately not tested, so the
    // abs-removal mutant survives.
    test('positive stays', () => expect(magnitude(3.5), 3.5));
    test('zero', () => expect(magnitude(0), 0));
  });

  group('hasItems', () {
    test('non-empty', () => expect(hasItems([1]), isTrue));
    test('empty', () => expect(hasItems([]), isFalse));
  });

  group('firstScore', () {
    test('first of two', () => expect(firstScore([3, 9]), 3));
  });

  group('anyPositive', () {
    test('one positive among negatives',
        () => expect(anyPositive([1, -1]), isTrue));
    test('zero is not positive', () => expect(anyPositive([0]), isFalse));
    test('all negative', () => expect(anyPositive([-2, -3]), isFalse));
  });

  group('knowsKey', () {
    test('key present, value different',
        () => expect(knowsKey({'a': 'b'}), isTrue));
    test('value present, key different',
        () => expect(knowsKey({'b': 'a'}), isFalse));
  });

  group('mapIsEmpty', () {
    test('empty', () => expect(mapIsEmpty({}), isTrue));
    test('non-empty', () => expect(mapIsEmpty({'a': 'b'}), isFalse));
  });

  group('isPast', () {
    final deadline = DateTime(2026, 1, 1);
    test('after deadline',
        () => expect(isPast(DateTime(2026, 6, 1), deadline), isTrue));
    test('before deadline',
        () => expect(isPast(DateTime(2025, 6, 1), deadline), isFalse));
  });

  group('shiftBy', () {
    test('adds a day', () {
      final t = DateTime(2026, 1, 1);
      expect(shiftBy(t, const Duration(days: 1)), DateTime(2026, 1, 2));
    });
  });

  group('hasPrePrefix', () {
    test('prefix at start', () => expect(hasPrePrefix('preX'), isTrue));
    test('pre at end only', () => expect(hasPrePrefix('Xpre'), isFalse));
  });

  group('shout', () {
    test('uppercases', () => expect(shout('abC'), 'ABC'));
  });

  group('productAsInt', () {
    test('multiplies', () => expect(productAsInt(3, 4), 12));
  });

  group('useCounter', () {
    test('sums the user-class members',
        () => expect(useCounter(Counter()), 106));
  });

  group('dynFirst', () {
    test('dynamic receiver still works', () => expect(dynFirst([5, 6]), 5));
  });
}
