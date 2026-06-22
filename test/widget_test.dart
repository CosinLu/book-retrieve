import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:book_retrieve/app/app.dart';
import 'package:book_retrieve/features/import/import_task_service.dart';

void main() {
  testWidgets('App launches', (WidgetTester tester) async {
    addTearDown(() async {
      // App 启动后会初始化 ImportTaskService 看门狗 timer，
      // 测试结束前清理，避免 pending timer 导致测试框架断言失败。
      await ImportTaskService().resetForTests();
    });

    await tester.pumpWidget(const BookRetrieveApp());
    expect(find.byType(MaterialApp), findsOneWidget);
  });
}
