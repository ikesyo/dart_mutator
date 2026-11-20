import 'package:flutter/material.dart';

import 'cart.dart';

/// Tiny widget over [Cart]: an "add" button and the running total.
class CartPage extends StatefulWidget {
  const CartPage({super.key});

  @override
  State<CartPage> createState() => _CartPageState();
}

class _CartPageState extends State<CartPage> {
  final cart = Cart();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Text('Total: ${cart.roundedTotal}'),
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: () {
          setState(() {
            cart.add(const CartItem('apple', 1000, 1));
          });
        },
        child: const Icon(Icons.add),
      ),
    );
  }
}
