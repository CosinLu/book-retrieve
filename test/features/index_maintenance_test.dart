import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:book_retrieve/core/db/app_database.dart';
import 'package:book_retrieve/core/index/index_builder.dart';
import 'package:book_retrieve/core/index/text_normalizer.dart';
import 'package:book_retrieve/features/import/import_service.dart';
import 'package:book_retrieve/features/library/library_service.dart';
import 'package:book_retrieve/features/search/search_service.dart';
import '../test_helper.dart';

void main() {
  late Directory tempDir;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    setupTestDatabase();

    tempDir = await Directory.systemTemp.createTemp('book_retrieve_maintenance_test_');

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

  group('Index maintenance strategy', () {
    late ImportService importService;
    late LibraryService libraryService;
    late SearchService searchService;
    late Directory testDir;

    setUp(() async {
      final db = await AppDatabase().database;
      await db.delete('paragraph_fts');
      await db.delete('index_progress');
      await db.delete('paragraphs');
      await db.delete('chapters');
      await db.delete('books');

      testDir = await Directory.systemTemp.createTemp('book_retrieve_maintenance');
      importService = ImportService();
      libraryService = LibraryService();
      searchService = SearchService();
    });

    tearDown(() async {
      final db = await AppDatabase().database;
      final dbPath = db.path;
      await db.close();
      AppDatabase().reset();
      try { await File(dbPath).delete(); } catch (_) {}
      try { await testDir.delete(recursive: true); } catch (_) {}
    });

    Future<String> writeLongBook(String name, int paragraphCount) async {
      final file = File('${testDir.path}/$name');
      final buffer = StringBuffer();
      for (int i = 0; i < paragraphCount; i++) {
        buffer.writeln('第${i + 1}段，内容包含关键词维护测试。');
        buffer.writeln();
      }
      await file.writeAsString(buffer.toString());
      return file.path;
    }

    test('ready 且版本最新的书籍不会被重建', () async {
      final path = await writeLongBook('up_to_date.txt', 10);
      final result = await importService.importBook(filePath: path, displayName: 'up_to_date');
      expect(result.status, ImportStatus.success);

      final rebuilt = await libraryService.checkAndRebuildOutdatedIndexes();
      expect(rebuilt, 0);

      final book = await libraryService.getBook(result.bookId!);
      expect(book!.importStatus, 'ready');
      expect(book.normalizerVersion, TextNormalizer.version);
    });

    test('版本过期的书籍被分批重建，且会重新归一化 normalized_text', () async {
      const paragraphCount = 250;
      final path = await writeLongBook('outdated.txt', paragraphCount);
      final result = await importService.importBook(filePath: path, displayName: 'outdated');
      expect(result.status, ImportStatus.success);
      final bookId = result.bookId!;

      final db = await AppDatabase().database;
      // 模拟旧版归一化数据
      await db.update(
        'paragraphs',
        {'normalized_text': 'stale_normalized_text'},
        where: 'book_id = ?',
        whereArgs: [bookId],
      );
      await db.update(
        'books',
        {'normalizer_version': 'old'},
        where: 'id = ?',
        whereArgs: [bookId],
      );

      // 第一次维护：只处理一批（默认 200 段）
      final first = await libraryService.checkAndRebuildOutdatedIndexes();
      expect(first, 1);

      var book = await libraryService.getBook(bookId);
      expect(book!.importStatus, 'indexing');
      expect(book.indexedParagraphCount, IndexBuilder.defaultBatchSize);

      // 验证已处理的段落 normalized_text 已更新，未处理的仍是旧值
      final updatedRows = await db.rawQuery('''
        SELECT COUNT(*) as cnt FROM paragraphs
        WHERE book_id = ? AND normalized_text != 'stale_normalized_text'
      ''', [bookId]);
      expect(updatedRows.first['cnt'], IndexBuilder.defaultBatchSize);

      final staleRows = await db.rawQuery('''
        SELECT COUNT(*) as cnt FROM paragraphs
        WHERE book_id = ? AND normalized_text = 'stale_normalized_text'
      ''', [bookId]);
      expect(staleRows.first['cnt'], paragraphCount - IndexBuilder.defaultBatchSize);

      // 循环调用直到完成
      book = await libraryService.getBook(bookId);
      for (int i = 0; i < 20; i++) {
        if (book!.importStatus == 'ready') break;
        await libraryService.checkAndRebuildOutdatedIndexes();
        book = await libraryService.getBook(bookId);
      }
      expect(book!.importStatus, 'ready');
      expect(book.indexedParagraphCount, paragraphCount);
      expect(book.normalizerVersion, TextNormalizer.version);

      final remainingStale = await db.rawQuery('''
        SELECT COUNT(*) as cnt FROM paragraphs
        WHERE book_id = ? AND normalized_text = 'stale_normalized_text'
      ''', [bookId]);
      expect(remainingStale.first['cnt'], 0);

      // 重建完成后搜索应命中
      final hits = await searchService.search(query: '维护测试');
      expect(hits.where((h) => h.bookId == bookId).length, greaterThan(0));
    });

    test('indexing 状态的书籍被分批续建', () async {
      const paragraphCount = 250;
      final path = await writeLongBook('indexing.txt', paragraphCount);
      final result = await importService.importBook(filePath: path, displayName: 'indexing');
      expect(result.status, ImportStatus.success);
      final bookId = result.bookId!;

      final db = await AppDatabase().database;
      // 删除前 220 段的索引进度，模拟中断
      final paragraphs = await db.query(
        'paragraphs',
        where: 'book_id = ?',
        whereArgs: [bookId],
        orderBy: 'order_index ASC',
      );
      const deletedCount = 220;
      for (int i = 0; i < deletedCount; i++) {
        final pid = paragraphs[i]['id'] as String;
        await db.delete('index_progress', where: 'paragraph_id = ?', whereArgs: [pid]);
        await db.delete('paragraph_fts', where: 'paragraph_id = ?', whereArgs: [pid]);
      }
      await db.update(
        'books',
        {'import_status': 'indexing'},
        where: 'id = ?',
        whereArgs: [bookId],
      );

      // 第一次轻量续建：恢复一批
      final firstResumed = await libraryService.lightResumeIndexes();
      expect(firstResumed, greaterThan(0));
      expect(firstResumed, lessThanOrEqualTo(IndexBuilder.defaultBatchSize));

      var book = await libraryService.getBook(bookId);
      expect(book!.importStatus, 'indexing');

      // 搜索不应返回 indexing 状态的书籍
      var hits = await searchService.search(query: '维护测试');
      expect(hits.where((h) => h.bookId == bookId).toList(), isEmpty);

      // 循环调用直到完成
      while (book!.importStatus != 'ready') {
        await libraryService.lightResumeIndexes();
        book = await libraryService.getBook(bookId);
      }

      expect(book.importStatus, 'ready');
      expect(book.indexedParagraphCount, paragraphCount);

      hits = await searchService.search(query: '维护测试');
      expect(hits.where((h) => h.bookId == bookId).length, greaterThan(0));
    });

    test('failed 状态的书籍不会被自动重试，但手动重试有效', () async {
      final path = await writeLongBook('failed.txt', 10);
      final result = await importService.importBook(filePath: path, displayName: 'failed');
      expect(result.status, ImportStatus.success);
      final bookId = result.bookId!;

      final db = await AppDatabase().database;
      await db.update(
        'books',
        {'import_status': 'failed', 'import_error': '模拟失败'},
        where: 'id = ?',
        whereArgs: [bookId],
      );

      final rebuilt = await libraryService.checkAndRebuildOutdatedIndexes();
      expect(rebuilt, 0);

      final resumed = await libraryService.lightResumeIndexes();
      expect(resumed, 0);

      var book = await libraryService.getBook(bookId);
      expect(book!.importStatus, 'failed');

      final retried = await libraryService.retryBookIndex(bookId);
      expect(retried, greaterThanOrEqualTo(0));

      book = await libraryService.getBook(bookId);
      expect(book!.importStatus, 'ready');
      expect(book.indexedParagraphCount, book.paragraphCount);
    });

    test('SearchService 能正确识别正在维护的书籍', () async {
      final path = await writeLongBook('maintenance_status.txt', 5);
      final result = await importService.importBook(filePath: path, displayName: 'status');
      final bookId = result.bookId!;

      // 全部 ready 时不应识别为维护中
      expect(await searchService.hasUnderMaintenanceBooks(), false);

      final db = await AppDatabase().database;

      // indexing 状态
      await db.update('books', {'import_status': 'indexing'}, where: 'id = ?', whereArgs: [bookId]);
      expect(await searchService.hasUnderMaintenanceBooks(), true);
      expect(await searchService.hasUnderMaintenanceBooks(bookIds: [bookId]), true);

      // failed 状态
      await db.update('books', {'import_status': 'failed'}, where: 'id = ?', whereArgs: [bookId]);
      expect(await searchService.hasUnderMaintenanceBooks(), true);

      // 版本过期
      await db.update(
        'books',
        {'import_status': 'ready', 'normalizer_version': 'old'},
        where: 'id = ?',
        whereArgs: [bookId],
      );
      expect(await searchService.hasUnderMaintenanceBooks(), true);

      // ready 但 indexed_paragraph_count < paragraph_count 也算维护中
      await db.update(
        'books',
        {
          'import_status': 'ready',
          'normalizer_version': TextNormalizer.version,
          'paragraph_count': 100,
          'indexed_paragraph_count': 50,
        },
        where: 'id = ?',
        whereArgs: [bookId],
      );
      expect(await searchService.hasUnderMaintenanceBooks(), true);

      // 恢复为最新 ready 且完整
      await db.update(
        'books',
        {
          'import_status': 'ready',
          'normalizer_version': TextNormalizer.version,
          'paragraph_count': 100,
          'indexed_paragraph_count': 100,
        },
        where: 'id = ?',
        whereArgs: [bookId],
      );
      expect(await searchService.hasUnderMaintenanceBooks(), false);
    });

    test('ready 但索引不完整的书籍会被自动修复', () async {
      const paragraphCount = 250;
      final path = await writeLongBook('incomplete_ready.txt', paragraphCount);
      final result = await importService.importBook(filePath: path, displayName: 'incomplete_ready');
      expect(result.status, ImportStatus.success);
      final bookId = result.bookId!;

      final db = await AppDatabase().database;
      final paragraphs = await db.query(
        'paragraphs',
        where: 'book_id = ?',
        whereArgs: [bookId],
        orderBy: 'order_index ASC',
      );

      // 模拟数据不一致：删除部分 index_progress，但书仍标记为 ready
      for (int i = 0; i < 220; i++) {
        final pid = paragraphs[i]['id'] as String;
        await db.delete('index_progress', where: 'paragraph_id = ?', whereArgs: [pid]);
        await db.delete('paragraph_fts', where: 'paragraph_id = ?', whereArgs: [pid]);
      }
      await db.update(
        'books',
        {
          'import_status': 'ready',
          'indexed_paragraph_count': paragraphCount - 220,
        },
        where: 'id = ?',
        whereArgs: [bookId],
      );

      expect(await searchService.hasUnderMaintenanceBooks(), true);

      // 第一次修复：把 ready 但不完整的书标记为 indexing，并处理一批
      final first = await libraryService.repairIncompleteReadyIndexes();
      expect(first, 1);

      var book = await libraryService.getBook(bookId);
      expect(book!.importStatus, 'indexing');
      expect(book.indexedParagraphCount, greaterThan(paragraphCount - 220));

      // 循环调用直到完成
      while (book!.importStatus != 'ready') {
        await libraryService.lightResumeIndexes();
        book = await libraryService.getBook(bookId);
      }

      expect(book.importStatus, 'ready');
      expect(book.indexedParagraphCount, paragraphCount);
      expect(await searchService.hasUnderMaintenanceBooks(), false);
    });

    test('ready 且版本最新的完整书籍不会被重复建索引', () async {
      final path = await writeLongBook('no_reindex.txt', 10);
      final result = await importService.importBook(filePath: path, displayName: 'no_reindex');
      expect(result.status, ImportStatus.success);
      final bookId = result.bookId!;

      // 记录当前 index_progress 数量
      final db = await AppDatabase().database;
      final beforeRows = await db.rawQuery(
        'SELECT COUNT(*) as cnt FROM index_progress WHERE book_id = ?',
        [bookId],
      );
      final beforeCount = beforeRows.first['cnt'] as int;

      // 各种维护入口都不应动这本书
      await libraryService.checkAndRebuildOutdatedIndexes();
      await libraryService.lightResumeIndexes();
      await libraryService.repairIncompleteReadyIndexes();

      final afterRows = await db.rawQuery(
        'SELECT COUNT(*) as cnt FROM index_progress WHERE book_id = ?',
        [bookId],
      );
      final afterCount = afterRows.first['cnt'] as int;
      expect(afterCount, beforeCount);

      final book = await libraryService.getBook(bookId);
      expect(book!.importStatus, 'ready');
      expect(book.normalizerVersion, TextNormalizer.version);
    });
  });
}
