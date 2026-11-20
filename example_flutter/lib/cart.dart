/// Pure cart logic for the Flutter demo target. Deliberately
/// mirrors `example/`'s pricing gaps: the free-discount boundary
/// (subtotal exactly 5000) is not exercised by the tests, so the
/// `>=` -> `>` mutant is expected to survive.
class CartItem {
  const CartItem(this.name, this.price, this.quantity);

  final String name;
  final double price;
  final int quantity;
}

class Cart {
  final List<CartItem> items = [];

  void add(CartItem item) => items.add(item);

  bool get hasItems => items.isNotEmpty;

  double get subtotal =>
      items.fold(0.0, (sum, item) => sum + item.price * item.quantity);

  /// 10% off at 5000 or more, nothing below.
  double get discountRate => subtotal >= 5000 ? 0.1 : 0.0;

  double get total => subtotal * (1 - discountRate);

  /// The total rounded to whole yen, as shown on the checkout
  /// button.
  int get roundedTotal => total.round();

  String get summaryLabel =>
      items.isEmpty ? 'cart is empty' : '${items.length} item(s)';

  bool arrivesBefore(DateTime arrival, DateTime deadline) =>
      arrival.isBefore(deadline);
}
