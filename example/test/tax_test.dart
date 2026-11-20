import 'package:pricing_example/tax.dart';
import 'package:test/test.dart';

void main() {
  group('salesTax', () {
    test('in prefecture is 10%', () {
      expect(salesTax(100, true), closeTo(10, 1e-9));
      expect(salesTax(250, true), closeTo(25, 1e-9));
    });
    test('outside prefecture is 8%', () {
      expect(salesTax(100, false), closeTo(8, 1e-9));
      expect(salesTax(250, false), closeTo(20, 1e-9));
    });
  });

  group('isTaxable', () {
    test('positive amounts are taxable', () {
      expect(isTaxable(1), isTrue);
      expect(isTaxable(0.5), isTrue);
    });
    test('zero is not taxable', () {
      expect(isTaxable(0), isFalse);
    });
  });

  group('taxExempt', () {
    test('student only', () => expect(taxExempt(true, false), isTrue));
    test('senior only', () => expect(taxExempt(false, true), isTrue));
    test('both', () => expect(taxExempt(true, true), isTrue));
    test('neither', () => expect(taxExempt(false, false), isFalse));
  });
}
