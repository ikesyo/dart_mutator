import 'package:cart_example/cart_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('shows zero, then the added item total', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: CartPage()));
    expect(find.text('Total: 0'), findsOneWidget);

    await tester.tap(find.byType(FloatingActionButton));
    await tester.pump();
    expect(find.text('Total: 1000'), findsOneWidget);
  });
}
