import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:book_retrieve/features/support/support_author_page.dart';

void main() {
  group('SupportAuthor', () {
    testWidgets('SupportAuthorPage renders QR code and text', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: SupportAuthorPage()),
      );

      expect(find.text('支持作者'), findsOneWidget);
      expect(
        find.text('如果此工具对您有所帮助，您可以通过打赏表达对作品的肯定。'),
        findsOneWidget,
      );
      expect(
        find.text('打赏不会解锁额外功能，也不会影响您的正常使用，仅用于支持作者继续维护。'),
        findsOneWidget,
      );
      expect(find.byType(Image), findsOneWidget);
      expect(find.text('推荐使用微信扫码打赏'), findsOneWidget);
    });

    test('shouldShowSupportAuthor is true on Android and iOS', () {
      if (Platform.isAndroid || Platform.isIOS) {
        expect(shouldShowSupportAuthor, isTrue);
      } else {
        expect(shouldShowSupportAuthor, isFalse);
      }
    });
  });
}
