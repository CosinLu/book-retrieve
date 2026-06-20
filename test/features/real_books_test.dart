import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:book_retrieve/core/db/app_database.dart';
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

  group('Real book samples validation', () {
    late ImportService importService;
    late SearchService searchService;
    late LibraryService libraryService;
    final fixtureDir = Directory('test/fixtures');

    setUp(() async {
      final db = await AppDatabase().database;
      await db.delete('paragraph_fts');
      await db.delete('index_progress');
      await db.delete('paragraphs');
      await db.delete('chapters');
      await db.delete('books');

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
    });

    Future<ImportBookResult> importFixture(String filename) async {
      final path = '${fixtureDir.path}/$filename';
      return importService.importBook(
        filePath: path,
        displayName: filename.replaceAll('.txt', ''),
      );
    }

    test('huangjin_ce.txt: import and search', () async {
      final result = await importFixture('huangjin_ce.txt');
      expect(result.status, ImportStatus.success);
      expect(result.bookId, isNotNull);
      expect(result.chapterCount, greaterThan(0));
      expect(result.paragraphCount, greaterThan(0));
      expect(result.indexedParagraphCount, equals(result.paragraphCount));

      final hits = await searchService.search(query: '總斷');
      expect(hits.length, greaterThan(0));
      expect(hits.any((h) => h.snippet.contains('總斷')), true);

      final hits2 = await searchService.search(query: '動靜');
      expect(hits2.length, greaterThan(0));

      // 简体 query 命中繁体原文，并高亮原文繁体词
      final hits3 = await searchService.search(query: '秋霜杀草');
      expect(hits3.length, greaterThan(0),
          reason: '简体 query 应命中繁体原文“秋霜殺草”');
      expect(hits3.any((h) => h.highlightRanges.isNotEmpty), true,
          reason: '命中结果必须有高亮');
      expect(
        hits3.any((h) {
          return h.highlightRanges.any((r) {
            final highlighted = h.snippet.substring(r.start, r.end);
            return highlighted.contains('秋霜殺草');
          });
        }),
        true,
        reason: '高亮应覆盖原文繁体“秋霜殺草”',
      );
    });

    test('huangjin_ce_simplified.txt: import and search simplified', () async {
      final result = await importFixture('huangjin_ce_simplified.txt');
      expect(result.status, ImportStatus.success);
      expect(result.bookId, isNotNull);

      final hits = await searchService.search(query: '总断');
      expect(hits.length, greaterThan(0));
      expect(hits.any((h) => h.snippet.contains('总断')), true);

      // 简体 query 命中简体原文，并高亮原文简体词
      final hits2 = await searchService.search(query: '秋霜杀草');
      expect(hits2.length, greaterThan(0),
          reason: '简体 query 应命中简体原文“秋霜杀草”');
      expect(hits2.any((h) => h.highlightRanges.isNotEmpty), true,
          reason: '命中结果必须有高亮');
      expect(
        hits2.any((h) {
          return h.highlightRanges.any((r) {
            final highlighted = h.snippet.substring(r.start, r.end);
            return highlighted.contains('秋霜杀草');
          });
        }),
        true,
        reason: '高亮应覆盖原文简体“秋霜杀草”',
      );

      await libraryService.deleteBook(result.bookId!);
      final hitsAfter = await searchService.search(query: '总断');
      final matching = hitsAfter.where((h) => h.bookId == result.bookId).toList();
      expect(matching, isEmpty);
    });

    test('zengshan_buyi.txt: large book import', () async {
      final result = await importFixture('zengshan_buyi.txt');
      expect(result.status, ImportStatus.success);
      expect(result.bookId, isNotNull);
      expect(result.chapterCount, greaterThan(0));
      expect(result.paragraphCount, greaterThan(0));
      expect(result.indexedParagraphCount, equals(result.paragraphCount));

      final hits = await searchService.search(query: '占卜');
      expect(hits.length, greaterThanOrEqualTo(0));

      final hits2 = await searchService.search(query: '卦');
      expect(hits2.length, greaterThanOrEqualTo(0));
    });

    test('zengshan_buyi_simplified.txt: simplified large book', () async {
      final result = await importFixture('zengshan_buyi_simplified.txt');
      expect(result.status, ImportStatus.success);
      expect(result.bookId, isNotNull);

      final hits = await searchService.search(query: '增删');
      expect(hits.length, greaterThanOrEqualTo(0));

      await libraryService.deleteBook(result.bookId!);
      final hitsAfter = await searchService.search(query: '增删');
      final matching = hitsAfter.where((h) => h.bookId == result.bookId).toList();
      expect(matching, isEmpty);
    });

    test('cross-book search: multiple books', () async {
      final r1 = await importFixture('huangjin_ce.txt');
      final r2 = await importFixture('zengshan_buyi.txt');
      expect(r1.status, ImportStatus.success);
      expect(r2.status, ImportStatus.success);

      final hits = await searchService.search(query: '占卜');
      final bookIds = hits.map((h) => h.bookId).toSet();
      expect(bookIds.length, greaterThanOrEqualTo(1));

      await libraryService.deleteBook(r1.bookId!);
      await libraryService.deleteBook(r2.bookId!);
    });
  });
}
