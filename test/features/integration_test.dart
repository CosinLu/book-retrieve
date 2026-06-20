import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:book_retrieve/core/db/app_database.dart';
import 'package:book_retrieve/core/index/index_builder.dart';
import 'package:book_retrieve/features/import/import_service.dart';
import 'package:book_retrieve/features/search/search_service.dart';
import 'package:book_retrieve/features/library/library_service.dart';
import '../test_helper.dart';

void main() {
  late Directory tempDir;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    setupTestDatabase();

    tempDir = await Directory.systemTemp.createTemp('book_retrieve_test_');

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

  group('Database initialization', () {
    setUp(() async {
      final db = await AppDatabase().database;
      await db.delete('paragraph_fts');
      await db.delete('paragraphs');
      await db.delete('chapters');
      await db.delete('books');
    });

    tearDown(() async {
      final db = await AppDatabase().database;
      final dbPath = db.path;
      await db.close();
      AppDatabase().reset();
      try { await File(dbPath).delete(); } catch (_) {}
    });

    test('database opens and FTS table is healthy', () async {
      final db = await AppDatabase().database;
      expect(db.isOpen, true);
      expect(AppDatabase().isFtsHealthy, true);
    });

    test('old database migration adds missing columns', () async {
      final db = await AppDatabase().database;
      // 验证 books 表包含所有字段
      final columns = await db.rawQuery('PRAGMA table_info(books)');
      final names = columns.map((c) => c['name'] as String).toSet();
      expect(names, contains('import_status'));
      expect(names, contains('indexed_paragraph_count'));
      expect(names, contains('import_error'));
    });
  });

  group('Empty library', () {
    late LibraryService libraryService;

    setUp(() async {
      final db = await AppDatabase().database;
      await db.delete('paragraph_fts');
      await db.delete('paragraphs');
      await db.delete('chapters');
      await db.delete('books');
      libraryService = LibraryService();
    });

    tearDown(() async {
      final db = await AppDatabase().database;
      final dbPath = db.path;
      await db.close();
      AppDatabase().reset();
      try { await File(dbPath).delete(); } catch (_) {}
    });

    test('getAllBooks returns empty list without blocking', () async {
      final books = await libraryService.getAllBooks();
      expect(books, isEmpty);
    });
  });

  group('Import to Search integration', () {
    late ImportService importService;
    late SearchService searchService;
    late LibraryService libraryService;
    late Directory testDir;

    setUp(() async {
      final db = await AppDatabase().database;
      await db.delete('paragraph_fts');
      await db.delete('index_progress');
      await db.delete('paragraphs');
      await db.delete('chapters');
      await db.delete('books');

      testDir = await Directory.systemTemp.createTemp('book_retrieve_test');
      importService = ImportService();
      searchService = SearchService();
      libraryService = LibraryService();
    });

    tearDown(() async {
      final db = await AppDatabase().database;
      final dbPath = db.path;
      await db.close();
      AppDatabase().reset();
      try { await File(dbPath).delete(); } catch (_) {}
      try { await testDir.delete(recursive: true); } catch (_) {}
    });

    Future<String> writeTestBook(String content) async {
      final file = File('${testDir.path}/test_book.txt');
      await file.writeAsString(content);
      return file.path;
    }

    test('import book then search "狮驼岭" returns chapter and snippet', () async {
      final path = await writeTestBook('''
第一回 狮驼岭遇险

话说唐僧师徒行至狮驼岭，那山中有三个魔王。

第二回 大战魔王

孙悟空与狮驼岭魔王大战三百回合。
''');
      final result = await importService.importBook(filePath: path, displayName: 'test_book');
      expect(result.status, ImportStatus.success);
      expect(result.bookId, isNotNull);
      expect(result.chapterCount, greaterThan(0));
      expect(result.paragraphCount, greaterThan(0));
      expect(result.indexedParagraphCount, equals(result.paragraphCount));

      final hits = await searchService.search(query: '狮驼岭');
      expect(hits.length, greaterThan(0));
      expect(hits.length, greaterThan(0));
      expect(hits.first.bookTitle, 'test_book');
      final hasMatch = hits.any((h) =>
        h.chapterTitle.contains('狮驼岭') || h.snippet.contains('狮驼岭'));
      expect(hasMatch, true);
    });

    test('import status is ready and indexed_paragraph_count equals paragraph_count', () async {
      final path = await writeTestBook('第一回\n\n正文段落。\n\n第二回\n\n另一段落。');
      final result = await importService.importBook(filePath: path);
      final bookId = result.bookId!;

      final book = await libraryService.getBook(bookId);
      expect(book, isNotNull);
      expect(book!.importStatus, 'ready');
      expect(book.indexedParagraphCount, equals(book.paragraphCount));
      expect(book.paragraphCount, greaterThan(0));
    });

    test('unsupported file type returns failure without writing DB', () async {
      final path = await writeTestBook('some content');
      // 模拟 epub 文件
      final epubPath = '${testDir.path}/fake.epub';
      await File(path).copy(epubPath);

      final result = await importService.importBook(filePath: epubPath);
      expect(result.status, ImportStatus.failed);
      expect(result.errorMessage, contains('不支持的文件类型'));

      // 确认数据库中没有记录
      final books = await libraryService.getAllBooks();
      expect(books.where((b) => b.title == 'fake').toList(), isEmpty);
    });

    test('delete book removes all data and index', () async {
      final path = await writeTestBook('''
第一回 狮驼岭遇险

话说唐僧师徒行至狮驼岭。
''');
      final result = await importService.importBook(filePath: path);
      final bookId = result.bookId!;

      final hitsBefore = await searchService.search(query: '狮驼岭');
      expect(hitsBefore.length, greaterThan(0));

      final deleteResult = await libraryService.deleteBook(bookId);
      expect(deleteResult.deletedBook, true);
      expect(deleteResult.deletedChapters, greaterThan(0));
      expect(deleteResult.deletedParagraphs, greaterThan(0));
      expect(deleteResult.deletedIndexRows, greaterThanOrEqualTo(0));

      final hitsAfter = await searchService.search(query: '狮驼岭');
      final matching = hitsAfter.where((h) => h.bookId == bookId).toList();
      expect(matching, isEmpty);

      // 确认 index_progress 已删除
      final db = await AppDatabase().database;
      final ipRows = await db.query('index_progress', where: 'book_id = ?', whereArgs: [bookId]);
      expect(ipRows, isEmpty);
    });
  });

  group('Resumable indexing', () {
    late ImportService importService;
    late SearchService searchService;
    late LibraryService libraryService;
    late IndexBuilder indexBuilder;
    late Directory testDir;

    setUp(() async {
      final db = await AppDatabase().database;
      await db.delete('paragraph_fts');
      await db.delete('paragraphs');
      await db.delete('chapters');
      await db.delete('books');

      testDir = await Directory.systemTemp.createTemp('book_retrieve_test');
      importService = ImportService();
      searchService = SearchService();
      libraryService = LibraryService();
      indexBuilder = IndexBuilder();
    });

    tearDown(() async {
      final db = await AppDatabase().database;
      final dbPath = db.path;
      await db.close();
      AppDatabase().reset();
      try { await File(dbPath).delete(); } catch (_) {}
      try { await testDir.delete(recursive: true); } catch (_) {}
    });

    Future<String> writeLongBook() async {
      final file = File('${testDir.path}/long_book.txt');
      // 生成足够长的内容，确保有多个段落
      final chapters = <String>[];
      for (int i = 1; i <= 10; i++) {
        chapters.add('第$i章\n');
        for (int j = 0; j < 50; j++) {
          chapters.add('这是第$i章的第$j个段落，内容包含关键词测试$i。\n');
        }
      }
      await file.writeAsString(chapters.join('\n'));
      return file.path;
    }

    test('resumeBookIndex only processes unindexed paragraphs', () async {
      final path = await writeLongBook();
      final result = await importService.importBook(filePath: path);
      final bookId = result.bookId!;

      // 模拟索引中断：删除部分 index_progress 和 paragraph_fts
      final db = await AppDatabase().database;
      final allParagraphs = await db.query('paragraphs', where: 'book_id = ?', whereArgs: [bookId]);
      expect(allParagraphs.length, greaterThan(100));

      // 删除一半的索引进度
      final half = allParagraphs.length ~/ 2;
      for (int i = 0; i < half; i++) {
        final pid = allParagraphs[i]['id'] as String;
        await db.delete('index_progress', where: 'paragraph_id = ?', whereArgs: [pid]);
        await db.delete('paragraph_fts', where: 'paragraph_id = ?', whereArgs: [pid]);
      }

      // 将书籍状态改为 indexing
      await db.update('books', {'import_status': 'indexing'}, where: 'id = ?', whereArgs: [bookId]);

      final beforeResume = await db.rawQuery(
        'SELECT COUNT(*) as cnt FROM index_progress WHERE book_id = ?',
        [bookId],
      );
      final beforeCount = (beforeResume.first['cnt'] as int?) ?? 0;
      expect(beforeCount, greaterThan(0)); // 确保续建前有部分数据

      // 调用续建
      final resumed = await indexBuilder.resumeBookIndex(bookId);
      expect(resumed, equals(half));

      // 验证最终状态
      final afterResume = await db.rawQuery(
        'SELECT COUNT(*) as cnt FROM index_progress WHERE book_id = ?',
        [bookId],
      );
      final afterCount = (afterResume.first['cnt'] as int?) ?? 0;
      expect(afterCount, equals(allParagraphs.length));

      final book = await libraryService.getBook(bookId);
      expect(book!.importStatus, 'ready');
      expect(book.indexedParagraphCount, equals(book.paragraphCount));
    });

    test('search does not return indexing or failed books', () async {
      final path = await writeLongBook();
      final result = await importService.importBook(filePath: path);
      final bookId = result.bookId!;

      // 先确认搜索能找到
      final hitsReady = await searchService.search(query: '测试');
      expect(hitsReady.where((h) => h.bookId == bookId).length, greaterThan(0));

      // 把书籍状态改为 indexing（模拟未完成的索引）
      final db = await AppDatabase().database;
      await db.update('books', {'import_status': 'indexing'}, where: 'id = ?', whereArgs: [bookId]);

      // 搜索应该不返回这本书
      final hitsIndexing = await searchService.search(query: '测试');
      expect(hitsIndexing.where((h) => h.bookId == bookId).toList(), isEmpty);

      // 改为 failed 状态
      await db.update('books', {'import_status': 'failed'}, where: 'id = ?', whereArgs: [bookId]);

      final hitsFailed = await searchService.search(query: '测试');
      expect(hitsFailed.where((h) => h.bookId == bookId).toList(), isEmpty);
    });
  });

  group('FTS special character escaping', () {
    late SearchService searchService;

    setUp(() async {
      searchService = SearchService();
    });

    test('query with quotes does not crash FTS', () async {
      final hits = await searchService.search(query: '他说"你好"');
      expect(hits.length, greaterThanOrEqualTo(0));
    });

    test('query with colon does not crash FTS', () async {
      final hits = await searchService.search(query: '第10:00章');
      expect(hits.length, greaterThanOrEqualTo(0));
    });

    test('query with star does not crash FTS', () async {
      final hits = await searchService.search(query: '悟空*');
      expect(hits.length, greaterThanOrEqualTo(0));
    });

    test('query with parentheses does not crash FTS', () async {
      final hits = await searchService.search(query: '魔王（大）');
      expect(hits.length, greaterThanOrEqualTo(0));
    });

    test('query with Chinese punctuation does not crash', () async {
      final hits = await searchService.search(query: '狮驼岭！？');
      expect(hits.length, greaterThanOrEqualTo(0));
    });
  });
}
