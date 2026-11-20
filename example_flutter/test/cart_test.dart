import 'package:cart_example/cart.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Cart', () {
    test('empty cart totals zero', () {
      final cart = Cart();
      expect(cart.hasItems, isFalse);
      expect(cart.subtotal, 0.0);
      expect(cart.total, 0.0);
      expect(cart.roundedTotal, 0);
      expect(cart.summaryLabel, 'cart is empty');
    });

    test('subtotal multiplies price by quantity', () {
      final cart = Cart()
        ..add(const CartItem('apple', 1000, 2))
        ..add(const CartItem('pear', 500, 1));
      expect(cart.hasItems, isTrue);
      expect(cart.subtotal, 2500.0);
      expect(cart.summaryLabel, '2 item(s)');
    });

    test('no discount below the threshold', () {
      final cart = Cart()..add(const CartItem('apple', 1000, 4));
      expect(cart.discountRate, 0.0);
      expect(cart.total, 4000.0);
    });

    test('discount applies above the threshold', () {
      final cart = Cart()..add(const CartItem('melon', 2000, 3));
      expect(cart.discountRate, 0.1);
      expect(cart.total, 5400.0);
      expect(cart.roundedTotal, 5400);
    });

    test('arrivesBefore compares the two instants', () {
      final cart = Cart();
      final noon = DateTime(2026, 11, 21, 12);
      final one = DateTime(2026, 11, 21, 13);
      expect(cart.arrivesBefore(noon, one), isTrue);
      expect(cart.arrivesBefore(one, noon), isFalse);
    });
  });
}
