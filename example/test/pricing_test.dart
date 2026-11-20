import 'package:pricing_example/pricing.dart';
import 'package:test/test.dart';

void main() {
  group('applyDiscount', () {
    test('member over 100 gets 10% off', () {
      expect(applyDiscount(200, true), closeTo(180, 1e-9));
    });
    test('member at exactly 100 gets no discount', () {
      expect(applyDiscount(100, true), 100);
    });
    test('non-member over 100 gets no discount', () {
      expect(applyDiscount(200, false), 200);
    });
    test('member under 100 gets no discount', () {
      expect(applyDiscount(50, true), 50);
    });
  });

  group('bonusPoints', () {
    test('adds a flat 10', () {
      expect(bonusPoints(40), 50);
      expect(bonusPoints(0), 10);
    });
  });

  group('freeShipping', () {
    // NOTE: the boundary 5000 is deliberately not tested.
    test('well above the threshold', () {
      expect(freeShipping(6000), isTrue);
    });
    test('well below the threshold', () {
      expect(freeShipping(4000), isFalse);
    });
  });

  group('canUseCoupon', () {
    test('both true', () => expect(canUseCoupon(true, true), isTrue));
    test('not logged in', () => expect(canUseCoupon(false, true), isFalse));
    test('no coupon', () => expect(canUseCoupon(true, false), isFalse));
    test('neither', () => expect(canUseCoupon(false, false), isFalse));
  });

  group('promoEligible', () {
    // NOTE: mixed inputs are deliberately not tested.
    test('both true', () => expect(promoEligible(true, true), isTrue));
    test('both false', () => expect(promoEligible(false, false), isFalse));
  });

  group('featureEnabled', () {
    test('is on', () => expect(featureEnabled(), isTrue));
  });

  group('bulkTotal', () {
    test('small quantity has no deduction', () {
      expect(bulkTotal(10, 3), closeTo(30, 1e-9));
      expect(bulkTotal(10, 4), closeTo(40, 1e-9));
    });
    test('quantity of 5 or more deducts 5', () {
      expect(bulkTotal(10, 5), closeTo(45, 1e-9));
      expect(bulkTotal(20, 6), closeTo(115, 1e-9));
    });
  });
}
