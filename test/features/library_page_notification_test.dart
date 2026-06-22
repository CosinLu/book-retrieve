import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:book_retrieve/app/app.dart';
import 'package:book_retrieve/core/db/app_database.dart';
import 'package:book_retrieve/features/import/import_service.dart';
import 'package:book_retrieve/features/import/import_page.dart';
import 'package:book_retrieve/features/import/import_task_service.dart';
import 'package:book_retrieve/features/library/library_page.dart';
import 'package:book_retrieve/features/search/search_page.dart';
import '../test_helper.dart';

/// 构造一个不会真实执行的导入任务，用于触发 UI 通知。
ImportTask _makeTask({int processed = 0, int total = 1000}) => ImportTask(
      taskId: 'task-1',
      bookId: 'book-1',
      fileName: '高频通知测试.txt',
      phase: ImportPhase.indexing,
      totalParagraphs: total,
      processedParagraphs: processed,
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
    );

void main() {
  late Directory tempDir;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    setupTestDatabase();

    tempDir = await Directory.systemTemp
        .createTemp('book_retrieve_library_ui_test_');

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

  Future<void> resetDb() async {
    final db = await AppDatabase().database;
    await db.delete('paragraph_fts');
    await db.delete('index_progress');
    await db.delete('paragraphs');
    await db.delete('chapters');
    await db.delete('books');
  }

  Future<void> closeDb() async {
    final db = await AppDatabase().database;
    final dbPath = db.path;
    await db.close();
    AppDatabase().reset();
    try {
      await File(dbPath).delete();
    } catch (_) {}
  }

  Future<void> disposePage(WidgetTester tester) async {
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pumpAndSettle();
  }

  group('LibraryPage 高频任务通知', () {
    setUp(() async {
      await resetDb();
      await ImportTaskService().resetForTests();
    });

    tearDown(() async {
      await closeDb();
    });

    testWidgets('高频 notify 不导致书库持续全屏 loading', (tester) async {
      addTearDown(() async {
        await disposePage(tester);
      });

      await tester.pumpWidget(const MaterialApp(home: LibraryPage()));
      await tester.pumpAndSettle();

      // 初始状态：书库为空，不应有全屏转圈
      expect(find.text('书库为空\n\n请前往「导入」页面添加书籍'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);

      final service = ImportTaskService();
      service.tasksNotifier.value = [_makeTask(processed: 100)];

      // 模拟导入任务 progress 高频刷新（服务层节流后仍可能每秒多次通知）
      for (var i = 0; i < 60; i++) {
        service.tasksNotifier.value = [_makeTask(processed: 100 + i)];
      }

      // 等待防抖计时器触发一次刷新
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();

      // 应出现顶部导入状态条，但列表区域不应再次进入全屏 loading
      expect(find.textContaining('正在导入'), findsOneWidget);
      expect(find.text('书库为空\n\n请前往「导入」页面添加书籍'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(Center),
          matching: find.byType(CircularProgressIndicator),
        ),
        findsNothing,
      );
    });

    testWidgets('高频通知下底部导航仍可切换', (tester) async {
      addTearDown(() async {
        await disposePage(tester);
      });

      await tester.pumpWidget(const MaterialApp(home: HomePage()));
      await tester.pumpAndSettle();

      expect(find.byType(LibraryPage), findsOneWidget);

      final service = ImportTaskService();
      for (var i = 0; i < 60; i++) {
        service.tasksNotifier.value = [_makeTask(processed: i * 10)];
      }

      // 立刻切换底部导航；如果 LibraryPage 每次通知都同步 setState/查库，
      // pumpAndSettle 会超时或失败。
      await tester.tap(find.text('搜索'));
      await tester.pumpAndSettle();
      expect(find.byType(SearchPage), findsOneWidget);

      await tester.tap(find.text('导入'));
      await tester.pumpAndSettle();
      expect(find.byType(ImportPage), findsOneWidget);

      await tester.tap(find.text('书库'));
      await tester.pumpAndSettle();
      expect(find.byType(LibraryPage), findsOneWidget);
    });
  });
}
