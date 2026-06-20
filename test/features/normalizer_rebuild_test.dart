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

    tempDir = await Directory.systemTemp.createTemp('book_retrieve_rebuild_test_');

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

  group('Normalizer version and rebuild', () {
    late ImportService importService;
    late LibraryService libraryService;
    late SearchService searchService;
    late IndexBuilder indexBuilder;
    late Directory testDir;

    setUp(() async {
      final db = await AppDatabase().database;
      await db.delete('paragraph_fts');
      await db.delete('index_progress');
      await db.delete('paragraphs');
      await db.delete('chapters');
      await db.delete('books');

      testDir = await Directory.systemTemp.createTemp('book_retrieve_rebuild');
      importService = ImportService();
      libraryService = LibraryService();
      searchService = SearchService();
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

    Future<String> writeFile(String name, String content) async {
      final file = File('${testDir.path}/$name');
      await file.writeAsString(content);
      return file.path;
    }

    test('新导入书籍的 normalizer_version 为当前版本', () async {
      final path = await writeFile('new_book.txt', '第一章\n\n秋霜杀草，万物凋零。');
      final result = await importService.importBook(filePath: path, displayName: 'new_book');
      expect(result.status, ImportStatus.success);

      final db = await AppDatabase().database;
      final rows = await db.query(
        'books',
        columns: ['normalizer_version'],
        where: 'id = ?',
        whereArgs: [result.bookId],
      );
      expect(rows.first['normalizer_version'], TextNormalizer.version);
    });

    test('normalizer_version 过期时会触发重建并更新 normalized_text', () async {
      final path = await writeFile('old_norm.txt', '第一章\n\n秋霜殺艸，萬物凋零。');
      final result = await importService.importBook(filePath: path, displayName: 'old_norm');
      expect(result.status, ImportStatus.success);
      final bookId = result.bookId!;

      final db = await AppDatabase().database;

      // 模拟旧版索引：把 normalized_text 改成未归一化形式，版本号改成 '1'
      await db.update(
        'paragraphs',
        {'normalized_text': '秋霜殺艸 萬物凋零'},
        where: 'book_id = ?',
        whereArgs: [bookId],
      );
      await db.update(
        'books',
        {'normalizer_version': '1'},
        where: 'id = ?',
        whereArgs: [bookId],
      );

      // 此时用简体/规范 query 应该搜不到（因为 normalized_text 是旧版未归一化文本）
      var hits = await searchService.search(query: '秋霜杀草');
      expect(hits.any((h) => h.bookTitle == 'old_norm'), false,
        reason: '旧版 normalized_text 未更新前不应命中');

      // 触发过期检测与重建
      final rebuilt = await libraryService.checkAndRebuildOutdatedIndexes();
      expect(rebuilt, greaterThan(0), reason: '应检测到过期书籍并重建');

      // 重建后应能命中
      hits = await searchService.search(query: '秋霜杀草');
      expect(hits.any((h) => h.bookTitle == 'old_norm'), true,
        reason: '重建后简体 query 应命中繁体/异体原文');

      // 版本号应已更新
      final rows = await db.query(
        'books',
        columns: ['normalizer_version', 'import_status'],
        where: 'id = ?',
        whereArgs: [bookId],
      );
      expect(rows.first['normalizer_version'], TextNormalizer.version);
      expect(rows.first['import_status'], 'ready');
    });

    test('normalizer_version 已是最新的书籍不会被重复重建', () async {
      final path = await writeFile('up_to_date.txt', '第一章\n\n秋霜杀草。');
      final result = await importService.importBook(filePath: path, displayName: 'up_to_date');
      expect(result.status, ImportStatus.success);

      // 调用检测，应该没有书籍需要重建
      final rebuilt = await libraryService.checkAndRebuildOutdatedIndexes();
      expect(rebuilt, 0);
    });

    test('IndexBuilder.rebuildBookNormalizedIndex 可直接重建单本书', () async {
      final path = await writeFile('single_rebuild.txt', '第一章\n\n秋霜殺艸。');
      final result = await importService.importBook(filePath: path, displayName: 'single_rebuild');
      expect(result.status, ImportStatus.success);
      final bookId = result.bookId!;

      final db = await AppDatabase().database;
      await db.update(
        'books',
        {'normalizer_version': '0'},
        where: 'id = ?',
        whereArgs: [bookId],
      );

      await indexBuilder.rebuildBookNormalizedIndex(bookId);

      final rows = await db.query(
        'books',
        columns: ['normalizer_version'],
        where: 'id = ?',
        whereArgs: [bookId],
      );
      expect(rows.first['normalizer_version'], TextNormalizer.version);

      final hits = await searchService.search(query: '秋霜杀草');
      expect(hits.any((h) => h.bookTitle == 'single_rebuild'), true);
    });
  });
}
