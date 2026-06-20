import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:book_retrieve/core/db/app_database.dart';
import 'package:book_retrieve/core/index/text_normalizer.dart';
import 'package:book_retrieve/features/search/search_history_service.dart';
import 'package:book_retrieve/features/search/search_page.dart';
import '../test_helper.dart';

void main() {
  late Directory tempDir;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    setupTestDatabase();

    tempDir = await Directory.systemTemp.createTemp('book_retrieve_search_page_ui_');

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

  group('SearchPage UI', () {
    late SearchHistoryService historyService;
    late Directory testDir;

    setUp(() async {
      final db = await AppDatabase().database;
      await db.delete('paragraph_fts');
      await db.delete('index_progress');
      await db.delete('paragraphs');
      await db.delete('chapters');
      await db.delete('books');
      await db.delete('search_history');

      testDir = await Directory.systemTemp.createTemp('book_retrieve_search_page');
      historyService = SearchHistoryService();
    });

    tearDown(() async {
      final db = await AppDatabase().database;
      final dbPath = db.path;
      await db.close();
      AppDatabase().reset();
      try { await File(dbPath).delete(); } catch (_) {}
      try { await testDir.delete(recursive: true); } catch (_) {}
    });

    Future<void> pumpAndWait(WidgetTester tester) async {
      await tester.pumpAndSettle();
      // 等待异步加载历史记录完成
      await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 100)));
      await tester.pumpAndSettle();
    }

    Future<void> insertBook({
      required String bookId,
      required String title,
      required String chapterTitle,
      required String text,
    }) async {
      final db = await AppDatabase().database;
      final chapterId = '${bookId}_chapter';
      final paragraphId = '${bookId}_paragraph';
      final normalized = TextNormalizer.normalize(text);

      await db.insert('books', {
        'id': bookId,
        'title': title,
        'author': '测试作者',
        'file_type': 'txt',
        'source_path': '/tmp/$bookId.txt',
        'imported_at': DateTime.now().millisecondsSinceEpoch,
        'chapter_count': 1,
        'paragraph_count': 1,
        'indexed_paragraph_count': 1,
        'storage_bytes': 0,
        'import_status': 'ready',
        'import_error': null,
        'normalizer_version': TextNormalizer.version,
      });

      await db.insert('chapters', {
        'id': chapterId,
        'book_id': bookId,
        'title': chapterTitle,
        'order_index': 0,
      });

      await db.insert('paragraphs', {
        'id': paragraphId,
        'book_id': bookId,
        'chapter_id': chapterId,
        'order_index': 0,
        'text': text,
        'normalized_text': normalized,
      });

      await db.insert('paragraph_fts', {
        'paragraph_id': paragraphId,
        'book_id': bookId,
        'chapter_id': chapterId,
        'normalized_text': normalized,
        'ngram_text': normalized,
      });

      await db.insert('index_progress', {
        'paragraph_id': paragraphId,
        'book_id': bookId,
        'indexed_at': DateTime.now().millisecondsSinceEpoch,
      });
    }

    testWidgets('搜索范围标签可见', (WidgetTester tester) async {
      await insertBook(
        bookId: 'book_a',
        title: 'book_a',
        chapterTitle: '第一章 秋霜杀草',
        text: '今日秋霜杀草，万物凋零。',
      );

      await tester.pumpWidget(const MaterialApp(home: SearchPage()));
      await pumpAndWait(tester);

      expect(find.text('搜索范围'), findsOneWidget);
      expect(find.text('全部书籍'), findsOneWidget);
    });

    testWidgets('搜索框为空时显示搜索历史', (WidgetTester tester) async {
      await insertBook(
        bookId: 'book_a',
        title: 'book_a',
        chapterTitle: '第一章',
        text: '示例文本',
      );
      await historyService.saveQuery('秋霜杀草');
      await historyService.saveQuery('孙悟空');

      await tester.pumpWidget(const MaterialApp(home: SearchPage()));
      await pumpAndWait(tester);

      expect(find.text('搜索历史'), findsOneWidget);
      expect(find.widgetWithText(InputChip, '秋霜杀草'), findsOneWidget);
      expect(find.widgetWithText(InputChip, '孙悟空'), findsOneWidget);
    });

    testWidgets('无搜索历史时显示轻量空状态', (WidgetTester tester) async {
      await insertBook(
        bookId: 'book_a',
        title: 'book_a',
        chapterTitle: '第一章',
        text: '示例文本',
      );

      await tester.pumpWidget(const MaterialApp(home: SearchPage()));
      await pumpAndWait(tester);

      expect(find.text('暂无搜索历史'), findsOneWidget);
      expect(find.text('搜索历史'), findsNothing);
    });

    testWidgets('搜索后保存历史并显示为 Chip', (WidgetTester tester) async {
      await insertBook(
        bookId: 'book_a',
        title: 'book_a',
        chapterTitle: '第一章 秋霜杀草',
        text: '今日秋霜杀草，万物凋零。',
      );

      await tester.pumpWidget(const MaterialApp(home: SearchPage()));
      await pumpAndWait(tester);

      await tester.enterText(find.byType(TextField), '秋霜杀草');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();

      expect(find.text('《book_a》第一章 秋霜杀草'), findsOneWidget);

      // 清空搜索框，历史面板应出现并展示刚保存的记录
      await tester.tap(find.byIcon(Icons.clear));
      await tester.pumpAndSettle();
      await pumpAndWait(tester);

      expect(find.text('搜索历史'), findsOneWidget);
      expect(find.widgetWithText(InputChip, '秋霜杀草'), findsOneWidget);
    });

    testWidgets('点击历史 Chip 执行搜索', (WidgetTester tester) async {
      await insertBook(
        bookId: 'book_a',
        title: 'book_a',
        chapterTitle: '第一章 秋霜杀草',
        text: '今日秋霜杀草，万物凋零。',
      );
      await historyService.saveQuery('秋霜杀草');

      await tester.pumpWidget(const MaterialApp(home: SearchPage()));
      await pumpAndWait(tester);

      await tester.tap(find.widgetWithText(InputChip, '秋霜杀草'));
      await tester.pumpAndSettle();

      expect(find.text('《book_a》第一章 秋霜杀草'), findsOneWidget);
    });

    testWidgets('删除单条历史后 UI 立即刷新', (WidgetTester tester) async {
      await insertBook(
        bookId: 'book_a',
        title: 'book_a',
        chapterTitle: '第一章',
        text: '示例文本',
      );
      await historyService.saveQuery('秋霜杀草');
      await historyService.saveQuery('孙悟空');

      await tester.pumpWidget(const MaterialApp(home: SearchPage()));
      await pumpAndWait(tester);

      expect(find.widgetWithText(InputChip, '秋霜杀草'), findsOneWidget);
      expect(find.widgetWithText(InputChip, '孙悟空'), findsOneWidget);

      final chip = find.widgetWithText(InputChip, '秋霜杀草');
      final deleteButton = find.descendant(
        of: chip,
        matching: find.byIcon(Icons.close),
      );
      await tester.tap(deleteButton);
      await tester.pumpAndSettle();

      expect(find.widgetWithText(InputChip, '秋霜杀草'), findsNothing);
      expect(find.widgetWithText(InputChip, '孙悟空'), findsOneWidget);
    });

    testWidgets('清空历史需要二次确认', (WidgetTester tester) async {
      await insertBook(
        bookId: 'book_a',
        title: 'book_a',
        chapterTitle: '第一章',
        text: '示例文本',
      );
      await historyService.saveQuery('秋霜杀草');

      await tester.pumpWidget(const MaterialApp(home: SearchPage()));
      await pumpAndWait(tester);
      expect(find.widgetWithText(InputChip, '秋霜杀草'), findsOneWidget);

      await tester.tap(find.text('清空').first);
      await tester.pumpAndSettle();

      expect(find.text('清空搜索历史'), findsOneWidget);
      expect(find.text('确定要清空全部搜索历史吗？此操作不可撤销。'), findsOneWidget);

      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(InputChip, '秋霜杀草'), findsOneWidget);

      await tester.tap(find.text('清空').first);
      await tester.pumpAndSettle();
      final dialog = find.byType(AlertDialog);
      await tester.tap(find.descendant(of: dialog, matching: find.text('清空')));
      await tester.pumpAndSettle();

      expect(find.widgetWithText(InputChip, '秋霜杀草'), findsNothing);
      expect(find.text('暂无搜索历史'), findsOneWidget);
    });

    testWidgets('切换搜索范围后点击历史按当前范围搜索', (WidgetTester tester) async {
      await insertBook(
        bookId: 'book_a',
        title: 'book_a',
        chapterTitle: '第一章 秋霜杀草',
        text: '今日秋霜杀草，万物凋零。',
      );
      await insertBook(
        bookId: 'book_b',
        title: 'book_b',
        chapterTitle: '第一章 孙悟空',
        text: '孙悟空大闹天宫。',
      );
      await historyService.saveQuery('秋霜杀草');

      await tester.pumpWidget(const MaterialApp(home: SearchPage()));
      await pumpAndWait(tester);

      await tester.tap(find.widgetWithText(InputChip, '秋霜杀草'));
      await tester.pumpAndSettle();
      expect(find.text('《book_a》第一章 秋霜杀草'), findsOneWidget);

      await tester.tap(find.byType(DropdownButton<String?>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('book_b').last);
      await tester.pumpAndSettle();

      expect(find.text('《book_a》第一章 秋霜杀草'), findsNothing);
      expect(find.text('无结果'), findsOneWidget);

      await tester.tap(find.widgetWithText(InputChip, '秋霜杀草'));
      await tester.pumpAndSettle();
      expect(find.text('《book_a》第一章 秋霜杀草'), findsNothing);
      expect(find.text('无结果'), findsOneWidget);
    });

    testWidgets('搜索无结果时仍显示历史辅助', (WidgetTester tester) async {
      await insertBook(
        bookId: 'book_a',
        title: 'book_a',
        chapterTitle: '第一章',
        text: '今日秋霜杀草，万物凋零。',
      );
      await historyService.saveQuery('孙悟空');

      await tester.pumpWidget(const MaterialApp(home: SearchPage()));
      await pumpAndWait(tester);

      await tester.enterText(find.byType(TextField), '不存在的词');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();

      expect(find.text('无结果'), findsOneWidget);
      expect(find.text('最近搜索'), findsOneWidget);
      expect(find.widgetWithText(InputChip, '孙悟空'), findsOneWidget);
    });

    testWidgets('输入内容时显示匹配历史建议', (WidgetTester tester) async {
      await insertBook(
        bookId: 'book_a',
        title: 'book_a',
        chapterTitle: '第一章',
        text: '示例文本',
      );
      await historyService.saveQuery('秋霜杀草');
      await historyService.saveQuery('孙悟空');

      await tester.pumpWidget(const MaterialApp(home: SearchPage()));
      await pumpAndWait(tester);

      await tester.enterText(find.byType(TextField), '秋霜');
      await tester.pumpAndSettle();

      expect(find.text('历史建议'), findsOneWidget);
      expect(find.widgetWithText(InputChip, '秋霜杀草'), findsOneWidget);
      expect(find.widgetWithText(InputChip, '孙悟空'), findsNothing);
    });
  });
}
