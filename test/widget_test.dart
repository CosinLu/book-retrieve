import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:book_retrieve/app/app.dart';

void main() {
  testWidgets('App launches', (WidgetTester tester) async {
    await tester.pumpWidget(const BookRetrieveApp());
    expect(find.byType(MaterialApp), findsOneWidget);
  });
}
