import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:book_retrieve/app/app.dart';
import 'package:book_retrieve/core/db/app_database.dart';
import 'package:book_retrieve/features/import/import_page.dart';
import 'package:book_retrieve/features/import/import_service.dart';
import 'package:book_retrieve/features/import/import_task_service.dart';
import 'package:book_retrieve/features/library/library_page.dart';
import 'package:book_retrieve/features/search/search_page.dart';
import '../test_helper.dart';

void main() {
  late Directory tempDir;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    setupTestDatabase();

    tempDir = await Directory.systemTemp
        .createTemp('book_retrieve_import_nav_test_');

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall methodCall) async {
        if (methodCall.method == 'getApplicationDocumentsDirectory') {
          return tempDir.path;
        }
        return null;
      },
    );
  });

  tearDownAll(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      null,
    );
    await tempDir.delete(recursive: true);
  });

  testWidgets(
    '导入页活跃任务下底部导航仍可切换',
    timeout: const Timeout(Duration(minutes: 1)),
    (tester) async {
      // 在真实异步 Zone 中打开数据库并清理，避免 fake async 中 FFI 调用挂起。
      await tester.runAsync(() async {
        final db = await AppDatabase().database;
        await db.delete('paragraph_fts');
        await db.delete('index_progress');
        await db.delete('paragraphs');
        await db.delete('chapters');
        await db.delete('books');
      });

      final service = ImportTaskService();
      await service.resetForTests();

      // 预先初始化服务，让 HomePage 启动时的 PostFrameCallback 不会再次触发数据库查询。
      await tester.runAsync(() => service.initialize());

      // 注入两本处于重阶段的活跃任务，模拟“第二本正在解析/写入/索引”的场景。
      final now = DateTime.now();
      service.tasksNotifier.value = [
        ImportTask(
          taskId: 'fake-1',
          fileName: '导航书甲',
          phase: ImportPhase.indexing,
          totalParagraphs: 2000,
          processedParagraphs: 800,
          createdAt: now,
          updatedAt: now,
        ),
        ImportTask(
          taskId: 'fake-2',
          fileName: '导航书乙',
          phase: ImportPhase.parsing,
          totalParagraphs: 2000,
          processedParagraphs: 200,
          createdAt: now,
          updatedAt: now,
        ),
      ];

      addTearDown(() async {
        await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
        await tester.pump(const Duration(milliseconds: 100));
        await service.resetForTests();
        final db = await AppDatabase().database;
        final dbPath = db.path;
        await db.close();
        AppDatabase().reset();
        try {
          await File(dbPath).delete();
        } catch (_) {}
      });

      await tester.pumpWidget(const MaterialApp(home: HomePage()));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(LibraryPage), findsOneWidget);

      // 切换到导入页。
      await tester.tap(find.byType(NavigationDestination).at(2));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(ImportPage), findsOneWidget);

      // 切换到搜索页。
      await tester.tap(find.byType(NavigationDestination).at(1));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(SearchPage), findsOneWidget);

      // 切换回书库页。
      await tester.tap(find.byType(NavigationDestination).at(0));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(LibraryPage), findsOneWidget);
    },
  );
}
